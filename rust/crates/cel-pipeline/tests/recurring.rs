//! Recurring jobs (docs/pipelines.md "Recurring jobs"), one pass at a time
//! on a fixed clock with fake hands (no forge is read, no agent started):
//! each trigger - a PR's new head, a new issue, a minute of a schedule -
//! fires one job, however many passes see it, and each job starts a fresh
//! session of the job's long-lived agent once the last one is done; what is
//! there when a job is first seen fires nothing; a newer head of a PR
//! supersedes one still waiting; an agent the owner stopped is never
//! started (its triggers are skipped, and that is said once), while one
//! that died starts fresh on the next trigger.

use std::path::{Path, PathBuf};

use cel_pipeline::recurring::{
    agent_name, job_dir, job_key, pass, AgentNow, Cron, JobAgent, JobStart, Jobs, Local, MEMORY,
};
use cel_pipeline::{check, Job};
use serde_json::{json, Value};

struct Ws(PathBuf);

impl Ws {
    fn new(name: &str) -> Ws {
        let d = std::env::temp_dir().join(format!("cel-recurring-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        Ws(d)
    }
}

impl Drop for Ws {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A fixed clock: a minute after now.
fn t0() -> i64 {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    i64::try_from(now).unwrap() + 60
}

/// Local time as UTC: the test's own zone, whatever the host's.
fn utc(secs: i64) -> Option<Local> {
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    // civil from days (Howard Hinnant)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    Some(Local {
        year: y,
        month: u32::try_from(m).ok()?,
        day: u32::try_from(d).ok()?,
        hour: u32::try_from(rem / 3600).ok()?,
        minute: u32::try_from(rem % 3600 / 60).ok()?,
        weekday: u32::try_from((days + 4).rem_euclid(7)).ok()?,
    })
}

/// The pipeline of product widget with one recurring job, its trigger `t`.
fn job(t: &str) -> Job {
    let p = check(
        &json!({
            "pipeline": "widget",
            "version": 1,
            "limits": {"budget_usd": 5, "active_time": "2h"},
            "steps": [{"id": "land", "kind": "script", "run": "true"}],
            "recurring": [{"id": "reviewer", "about": "Reviews each PR at its head.", "trigger": t}]
        }),
        Some("widget"),
    )
    .unwrap_or_else(|e| panic!("{e:?}"));
    p.recurring[0].clone()
}

/// The hands, faked: the forge's answers, how the agent is, and what was
/// started and mailed. A start ends at once, with `exit`.
struct Fake {
    heads: Result<Vec<(String, String)>, String>,
    issues: Vec<(String, String)>,
    now: AgentNow,
    /// What each ask of the agent was told of its last job's runtime.
    asked: Vec<Option<(i64, String)>>,
    runtime: Option<(i64, String)>,
    read: Option<bool>,
    exit: i32,
    starts: Vec<JobStart>,
    tasks: Vec<(String, String, String)>,
    told: Vec<(String, String)>,
}

impl Fake {
    fn new() -> Fake {
        Fake {
            heads: Ok(Vec::new()),
            issues: Vec::new(),
            now: AgentNow::Absent,
            asked: Vec::new(),
            runtime: Some((4242, "start-1".into())),
            read: Some(false),
            exit: 0,
            starts: Vec::new(),
            tasks: Vec::new(),
            told: Vec::new(),
        }
    }
    fn heads(&mut self, h: &[(&str, &str)]) {
        self.heads = Ok(h.iter().map(|(p, s)| ((*p).into(), (*s).into())).collect());
    }
}

impl Jobs for Fake {
    fn heads(&mut self, product: &str) -> Result<Vec<(String, String)>, String> {
        assert_eq!(product, "widget");
        self.heads.clone()
    }
    fn issues(&mut self, _product: &str) -> Result<Vec<(String, String)>, String> {
        Ok(self.issues.clone())
    }
    fn agent(&mut self, a: &JobAgent, last: Option<&(i64, String)>) -> AgentNow {
        assert_eq!(a.agent, "widget-job-reviewer");
        assert_eq!(a.lane, "job-reviewer");
        self.asked.push(last.cloned());
        self.now.clone()
    }
    fn runtime(&mut self, _a: &JobAgent) -> Option<(i64, String)> {
        self.runtime.clone()
    }
    fn read(&mut self, _to: &str, _fp: &str) -> Option<bool> {
        self.read
    }
    fn start(&mut self, s: &JobStart) -> Result<(), String> {
        std::fs::write(s.dir.join("exit"), self.exit.to_string()).unwrap();
        self.starts.push(s.clone());
        Ok(())
    }
    fn task(&mut self, to: &str, fp: &str, text: &str) -> Result<(), String> {
        self.tasks.push((to.into(), fp.into(), text.into()));
        Ok(())
    }
    fn tell(&mut self, to: &str, text: &str) -> Result<(), String> {
        self.told.push((to.into(), text.into()));
        Ok(())
    }
    fn late(&mut self) -> bool {
        false
    }
}

fn go(ws: &Path, j: &Job, f: &mut Fake, now: i64) -> Vec<String> {
    pass(ws, "widget", j, f, now, &utc).unwrap_or_else(|e| panic!("{e}"))
}

fn events(ws: &Path) -> Vec<Value> {
    std::fs::read_to_string(ws.join(".cel/recurring/widget/reviewer/events.jsonl"))
        .unwrap_or_default()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect()
}

fn named(ws: &Path, e: &str) -> Vec<String> {
    events(ws)
        .into_iter()
        .filter(|v| v["event"] == e)
        .map(|v| v["key"].as_str().unwrap_or_default().to_string())
        .collect()
}

/// Its agent comes up in the session it was started in, and the job is
/// mailed: a pass after the start.
fn up(ws: &Path, j: &Job, f: &mut Fake, now: i64) {
    let said = go(ws, j, f, now);
    assert!(
        said.iter()
            .any(|l| l.contains("is up in a fresh session, and mailed its job")),
        "{said:?}"
    );
}

#[test]
fn each_new_head_is_one_job_in_a_fresh_session_however_many_passes_see_it() {
    let ws = Ws::new("heads");
    let (j, t) = (job("pr_head"), t0());
    let mut f = Fake::new();

    // first seen: the open PR already there is its baseline, and fires nothing
    f.heads(&[("widget#1", "aaa111")]);
    let said = go(&ws.0, &j, &mut f, t);
    assert_eq!(
        said,
        vec!["first seen: 1 trigger already there fires nothing; what comes after does"]
    );
    assert_eq!(go(&ws.0, &j, &mut f, t + 60), Vec::<String>::new());
    assert!(f.starts.is_empty());

    // a new PR's head: one job, its agent started in a fresh session
    f.heads(&[("widget#1", "aaa111"), ("widget#2", "bbb222")]);
    let said = go(&ws.0, &j, &mut f, t + 120);
    assert!(
        said.iter()
            .any(|l| l == "queued widget#2@bbb222: a new head bbb222 of widget#2"),
        "{said:?}"
    );
    assert!(
        said.iter()
            .any(|l| l.starts_with("started widget#2@bbb222")),
        "{said:?}"
    );
    assert_eq!(f.starts.len(), 1);
    let s = &f.starts[0];
    assert_eq!(
        (s.lane.as_str(), s.agent.as_str()),
        ("job-reviewer", "widget-job-reviewer")
    );
    assert!(
        s.dir.ends_with(".cel/recurring/widget/reviewer/1/launch"),
        "{}",
        s.dir.display()
    );
    // its memory file is there, in its own folder, for every session to keep
    let mem = job_dir(&ws.0, "widget", "reviewer").join(MEMORY);
    assert!(std::fs::read_to_string(&mem)
        .unwrap()
        .contains("# Memory of widget-job-reviewer"));
    std::fs::write(
        &mem,
        "# Memory of widget-job-reviewer\n- flaky: the clock test\n",
    )
    .unwrap();

    // its launch ends well: the job is mailed to it, by its key
    up(&ws.0, &j, &mut f, t + 180);
    assert_eq!(f.tasks.len(), 1);
    let (to, fp, text) = &f.tasks[0];
    assert_eq!(
        (to.as_str(), fp.as_str()),
        (
            "widget-job-reviewer",
            job_key("widget", "reviewer", 1).as_str()
        )
    );
    assert!(
        text.contains("widget#2@bbb222") && text.contains("Reviews each PR at its head."),
        "{text}"
    );
    assert!(
        text.contains("This is a fresh session for this job alone"),
        "{text}"
    );
    assert!(text.contains(&mem.display().to_string()), "{text}");

    // the same head, pass after pass: no second job
    f.now = AgentNow::Working;
    for n in 4..8 {
        assert_eq!(go(&ws.0, &j, &mut f, t + 60 * n), Vec::<String>::new());
    }
    // idle, but its job not read yet: still its job
    f.now = AgentNow::Idle;
    assert_eq!(go(&ws.0, &j, &mut f, t + 600), Vec::<String>::new());
    f.read = Some(true);
    let said = go(&ws.0, &j, &mut f, t + 660);
    assert_eq!(
        said,
        vec!["widget#2@bbb222 is done: its agent read its job and is idle"]
    );
    assert_eq!(f.starts.len(), 1);

    // PR 2's next head: a second job, in a second fresh session (its own
    // launch), and the memory file kept as the agent left it
    f.heads(&[("widget#1", "aaa111"), ("widget#2", "ccc333")]);
    f.read = Some(false);
    f.runtime = Some((4343, "start-2".into()));
    let said = go(&ws.0, &j, &mut f, t + 720);
    assert!(
        said.iter()
            .any(|l| l.starts_with("started widget#2@ccc333")),
        "{said:?}"
    );
    assert_eq!(f.starts.len(), 2);
    assert!(f.starts[1]
        .dir
        .ends_with(".cel/recurring/widget/reviewer/2/launch"));
    assert_ne!(f.starts[0].unit, f.starts[1].unit);
    assert_eq!(
        std::fs::read_to_string(&mem).unwrap(),
        "# Memory of widget-job-reviewer\n- flaky: the clock test\n"
    );
    up(&ws.0, &j, &mut f, t + 780);
    assert_eq!(f.tasks[1].1, job_key("widget", "reviewer", 2));
    assert_eq!(
        named(&ws.0, "queued"),
        vec!["widget#2@bbb222", "widget#2@ccc333"]
    );
    assert_eq!(named(&ws.0, "started").len(), 2);
}

#[test]
fn one_job_runs_at_a_time_and_a_newer_head_supersedes_a_waiting_one() {
    let ws = Ws::new("supersede");
    let (j, t) = (job("pr_head"), t0());
    let mut f = Fake::new();
    go(&ws.0, &j, &mut f, t);
    f.heads(&[("widget#3", "a1")]);
    go(&ws.0, &j, &mut f, t + 60);
    up(&ws.0, &j, &mut f, t + 120);
    f.now = AgentNow::Working;

    // two heads of PR 4 while the first job runs: the older waits, then is
    // superseded by the newer
    f.heads(&[("widget#3", "a1"), ("widget#4", "b1")]);
    go(&ws.0, &j, &mut f, t + 180);
    f.heads(&[("widget#3", "a1"), ("widget#4", "b2")]);
    let said = go(&ws.0, &j, &mut f, t + 240);
    assert!(
        said.iter()
            .any(|l| l == "widget#4@b1 is superseded by widget#4@b2"),
        "{said:?}"
    );
    assert_eq!(f.starts.len(), 1);

    // the first is done: only the newest head runs, at once
    f.now = AgentNow::Idle;
    f.read = Some(true);
    let said = go(&ws.0, &j, &mut f, t + 300);
    assert!(
        said.iter()
            .any(|l| l == "widget#3@a1 is done: its agent read its job and is idle"),
        "{said:?}"
    );
    assert!(
        said.iter().any(|l| l.starts_with("started widget#4@b2")),
        "{said:?}"
    );
    assert_eq!(f.starts.len(), 2);
    assert_eq!(
        named(&ws.0, "launching"),
        vec!["widget#3@a1", "widget#4@b2"]
    );
}

#[test]
fn an_agent_the_owner_stopped_is_not_started_its_triggers_skipped_and_said_once() {
    let ws = Ws::new("stopped");
    let (j, t) = (job("pr_head"), t0());
    let mut f = Fake::new();
    go(&ws.0, &j, &mut f, t);
    f.heads(&[("widget#5", "c1")]);
    go(&ws.0, &j, &mut f, t + 60);
    up(&ws.0, &j, &mut f, t + 120);

    // the owner closes it from its own terminal, mid-job: its job ended
    f.now = AgentNow::Stopped(
        "its runtime exited cleanly (exit status 0): it was closed from its own terminal".into(),
    );
    let said = go(&ws.0, &j, &mut f, t + 180);
    assert!(
        said.iter().any(|l| l.starts_with(
            "widget#5@c1 ended before it was done: its agent was stopped by the owner"
        )),
        "{said:?}"
    );
    // and it was asked by the runtime its job started
    assert_eq!(
        f.asked.last().unwrap(),
        &Some((4242, "start-1".to_string()))
    );

    // a new head while it is stopped: skipped, nothing starts it, said once
    f.heads(&[("widget#5", "c1"), ("widget#6", "d1")]);
    let said = go(&ws.0, &j, &mut f, t + 240);
    assert!(
        said.iter().any(|l| l.starts_with("skipped widget#6@d1")),
        "{said:?}"
    );
    assert_eq!(f.starts.len(), 1);
    assert_eq!(f.told.len(), 1);
    assert_eq!(f.told[0].0, "widget-orch");
    assert!(
        f.told[0].1.contains("was stopped by the owner") && f.told[0].1.contains("widget#6@d1"),
        "{}",
        f.told[0].1
    );
    // more triggers, more passes: each skipped, none said again, none started
    f.heads(&[("widget#5", "c1"), ("widget#6", "d1"), ("widget#7", "e1")]);
    for n in 5..9 {
        go(&ws.0, &j, &mut f, t + 60 * n);
    }
    assert_eq!(named(&ws.0, "skipped"), vec!["widget#6@d1", "widget#7@e1"]);
    assert_eq!(f.told.len(), 1);
    assert_eq!(f.starts.len(), 1);

    // the owner starts it again: the next trigger is a job again
    f.now = AgentNow::Idle;
    f.heads(&[
        ("widget#5", "c1"),
        ("widget#6", "d1"),
        ("widget#7", "e1"),
        ("widget#8", "f1"),
    ]);
    let said = go(&ws.0, &j, &mut f, t + 600);
    assert!(
        said.iter().any(|l| l.starts_with("started widget#8@f1")),
        "{said:?}"
    );
    up(&ws.0, &j, &mut f, t + 660);
    f.read = Some(true);
    go(&ws.0, &j, &mut f, t + 720);

    // and stopped again later, that stop is said again - once
    f.now = AgentNow::Stopped("its Rex terminal was closed".into());
    f.heads(&[
        ("widget#5", "c1"),
        ("widget#6", "d1"),
        ("widget#7", "e1"),
        ("widget#8", "f1"),
        ("widget#9", "g1"),
    ]);
    go(&ws.0, &j, &mut f, t + 780);
    go(&ws.0, &j, &mut f, t + 840);
    assert_eq!(f.told.len(), 2);
    assert_eq!(f.starts.len(), 2);
}

#[test]
fn an_agent_that_died_starts_fresh_on_the_next_trigger() {
    let ws = Ws::new("died");
    let (j, t) = (job("pr_head"), t0());
    let mut f = Fake::new();
    go(&ws.0, &j, &mut f, t);
    f.heads(&[("widget#1", "a")]);
    go(&ws.0, &j, &mut f, t + 60);
    up(&ws.0, &j, &mut f, t + 120);
    f.now = AgentNow::Died("its runtime was killed by signal 9".into());
    let said = go(&ws.0, &j, &mut f, t + 180);
    assert!(
        said.iter()
            .any(|l| l.contains("ended before it was done: its agent died")),
        "{said:?}"
    );
    f.heads(&[("widget#1", "a"), ("widget#1", "b")]);
    let said = go(&ws.0, &j, &mut f, t + 240);
    assert!(
        said.iter().any(|l| l.starts_with("started widget#1@b")),
        "{said:?}"
    );
    assert!(f.told.is_empty());
}

#[test]
fn a_start_that_fails_fails_its_job_and_the_next_trigger_starts_again() {
    let ws = Ws::new("failed");
    let (j, t) = (job("pr_head"), t0());
    let mut f = Fake::new();
    go(&ws.0, &j, &mut f, t);
    f.exit = 1;
    f.heads(&[("widget#1", "a")]);
    go(&ws.0, &j, &mut f, t + 60);
    let said = go(&ws.0, &j, &mut f, t + 120);
    assert!(said.iter().any(|l| l.starts_with("widget#1@a failed: its agent widget-job-reviewer could not be started: cel agent start exited 1")), "{said:?}");
    assert!(f.tasks.is_empty());
    f.exit = 0;
    f.heads(&[("widget#1", "a"), ("widget#2", "b")]);
    let said = go(&ws.0, &j, &mut f, t + 180);
    assert!(
        said.iter().any(|l| l.starts_with("started widget#2@b")),
        "{said:?}"
    );
}

#[test]
fn a_trigger_that_cannot_be_read_takes_no_baseline_queues_nothing_and_is_said_once() {
    let ws = Ws::new("unread");
    let (j, t) = (job("pr_head"), t0());
    let mut f = Fake::new();
    f.heads = Err("cannot read widget's open PRs from its forge".into());
    let said = go(&ws.0, &j, &mut f, t);
    assert!(
        said[0].starts_with(
            "its triggers could not be read, so its baseline is taken once they can be"
        ),
        "{said:?}"
    );
    // the same reason, tick after tick: said once
    assert_eq!(go(&ws.0, &j, &mut f, t + 60), Vec::<String>::new());
    f.heads = Err("its forge did not answer".into());
    assert_eq!(go(&ws.0, &j, &mut f, t + 90).len(), 1);
    assert!(named(&ws.0, "baseline").is_empty());
    f.heads(&[("widget#1", "a")]);
    let said = go(&ws.0, &j, &mut f, t + 120);
    assert_eq!(said[0], "its triggers can be read again");
    let base: Vec<Value> = events(&ws.0)
        .into_iter()
        .filter(|e| e["event"] == "baseline")
        .collect();
    assert_eq!(base[0]["keys"], json!(["widget#1@a"]));
    // once read, a later failure is said again, once
    f.heads = Err("cannot read widget's open PRs from its forge".into());
    assert_eq!(go(&ws.0, &j, &mut f, t + 180).len(), 1);
    assert_eq!(go(&ws.0, &j, &mut f, t + 240), Vec::<String>::new());
}

#[test]
fn each_new_issue_is_one_job() {
    let ws = Ws::new("issues");
    let (j, t) = (job("issue_opened"), t0());
    let mut f = Fake::new();
    f.issues = vec![("widget#10".into(), "Old".into())];
    go(&ws.0, &j, &mut f, t);
    f.issues.push(("widget#11".into(), "It breaks".into()));
    let said = go(&ws.0, &j, &mut f, t + 60);
    assert!(
        said.iter()
            .any(|l| l == "queued widget#11: a new issue widget#11: It breaks"),
        "{said:?}"
    );
    assert_eq!(f.starts.len(), 1);
    go(&ws.0, &j, &mut f, t + 120);
    assert_eq!(named(&ws.0, "queued"), vec!["widget#11"]);
}

#[test]
fn a_schedule_fires_its_latest_minute_once() {
    let ws = Ws::new("cron");
    let j = job("cron 0 2 * * *");
    let mut f = Fake::new();
    // 2026-12-09 01:00 UTC
    let day = 1_796_781_600 - 3_600;
    assert_eq!(
        utc(day + 3_600).map(|l| (l.year, l.month, l.day, l.hour)),
        Some((2026, 12, 9, 2))
    );
    go(&ws.0, &j, &mut f, day);
    assert!(f.starts.is_empty());
    // 01:59: not yet
    assert_eq!(go(&ws.0, &j, &mut f, day + 59 * 60), Vec::<String>::new());
    // 02:00:30: once, however many passes
    let said = go(&ws.0, &j, &mut f, day + 3_630);
    assert!(
        said.iter().any(|l| l
            == "queued cron:2026-12-09T02:00: its schedule, cron 0 2 * * *, at 2026-12-09 02:00"),
        "{said:?}"
    );
    up(&ws.0, &j, &mut f, day + 3_690);
    f.now = AgentNow::Idle;
    f.read = Some(true);
    for n in 0..5 {
        go(&ws.0, &j, &mut f, day + 3_750 + 300 * n);
    }
    assert_eq!(f.starts.len(), 1);
    // the box off for two days: only the latest minute missed runs
    f.read = Some(false);
    let said = go(&ws.0, &j, &mut f, day + 3 * 86_400 + 3_600 * 5);
    assert!(
        said.iter()
            .any(|l| l.starts_with("queued cron:2026-12-12T02:00")),
        "{said:?}"
    );
    assert_eq!(
        named(&ws.0, "queued"),
        vec!["cron:2026-12-09T02:00", "cron:2026-12-12T02:00"]
    );
    assert_eq!(f.starts.len(), 2);
}

#[test]
fn a_schedule_reads_as_cron_does() {
    let at = |y, mo, d, h, mi, wd| Local {
        year: y,
        month: mo,
        day: d,
        hour: h,
        minute: mi,
        weekday: wd,
    };
    let c = Cron::parse("*/15 9-17 * * 1-5").unwrap();
    assert!(c.at(&at(2026, 12, 9, 9, 45, 3)));
    assert!(!c.at(&at(2026, 12, 9, 9, 46, 3)));
    assert!(!c.at(&at(2026, 12, 13, 10, 0, 0)));
    // both day fields restricted: either day will do
    let c = Cron::parse("0 0 1 * 0").unwrap();
    assert!(c.at(&at(2026, 12, 1, 0, 0, 2)));
    assert!(c.at(&at(2026, 12, 13, 0, 0, 0)));
    assert!(!c.at(&at(2026, 12, 14, 0, 0, 1)));
    // 7 is Sunday too; out of range is no schedule
    assert!(Cron::parse("0 0 * * 7")
        .unwrap()
        .at(&at(2026, 12, 13, 0, 0, 0)));
    for bad in [
        "60 * * * *",
        "* * 0 * *",
        "* * * 13 *",
        "5-1 * * * *",
        "* * * *",
    ] {
        assert!(Cron::parse(bad).is_none(), "{bad}");
    }
}

#[test]
fn the_agent_is_named_by_its_lane() {
    assert_eq!(agent_name("widget", "nightly-qa"), "widget-job-nightly-qa");
}
