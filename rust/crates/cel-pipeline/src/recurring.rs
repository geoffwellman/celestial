//! RECURRING JOBS (docs/pipelines.md "Recurring jobs"): a pipeline's
//! `recurring:` block, run by the steward's pipeline tick (`cel pipeline
//! tick`, after the runs). Each job is a LONG-LIVED AGENT - lane `job-<id>`
//! of the product's agent, named `<product>-job-<id>` - whose role, folder
//! (a warm checkout) and memory file (`MEMORY.md` in that folder) outlive
//! its jobs, with A FRESH SESSION FOR EACH JOB: every job starts it with
//! `cel agent start solo --lane job-<id> --restart --fresh`, so no job ever
//! resumes the last one's conversation.
//!
//! A TRIGGER FIRES ONE JOB PER KEY, however many ticks see it:
//! - `pr_head`: a new head of an open PR of the product's repos that is
//!   ready for review, keyed `<repo>#<n>@<head>`;
//! - `issue_opened`: a new open issue of its repos, keyed `<repo>#<n>`;
//! - `cron <five fields>`: the latest minute of its schedule, in local time,
//!   after the last one it fired, keyed `cron:<YYYY-MM-DDTHH:MM>`.
//!
//! The first time a job is seen, what is already there is its BASELINE and
//! fires nothing: only what comes after it does. A key still waiting when a
//! newer one of the same PR (or the schedule's next minute) comes is
//! superseded by it: only the latest of a subject runs.
//!
//! ONE JOB AT A TIME PER AGENT. A job is mailed to the agent once its fresh
//! session is up, and has ended once the agent has read that mail and is
//! idle again; the next waits until then, and while the agent is busy. The
//! agent is never shut down between jobs.
//!
//! AN AGENT THE OWNER STOPPED STAYS STOPPED: one closed from its own
//! terminal, whose Rex receipt is gone (`cel ws down`, a retirement), or -
//! in a sandbox - whose sandbox he stopped. A trigger while it is stopped is
//! recorded as skipped and nothing starts it; that is said once, to the
//! product's agent, until the agent is running again (the owner starts it).
//! An agent that died - killed, crashed - was not stopped: the next job
//! starts it in a fresh session.
//!
//! THE REPO REVIEWER (docs/pipelines.md "The repo reviewer"): a `pr_head`
//! job with `role: reviewer`. Each job is one review of one PR at one head,
//! in a fresh REVIEWER session of the same agent: `cel agent start reviewer
//! --repo <repo> --pr <n> --job <id>`, which signs and reads mail as that
//! PR's review alias (`<repo>-pr-<n>-review`) and nothing else. Its handover
//! is that PR's alone - its number, head, base and title, and its own
//! earlier verdicts from this record - and its memory file, which carries
//! the repo's conventions and recurring findings across PRs and NEVER a
//! PR's text: when a review ends, however it ends, every line it added that
//! copies a line of the PR's diff, its title, its verdict's note or the
//! findings its review alias mailed is taken out ([`screen_review`]). A head
//! asked for by hand (`cel agent start reviewer`, through [`ask`]) is a job
//! too.
//!
//! Each job's record is `<ws>/.cel/recurring/<product>/<job>/events.jsonl`,
//! one JSON event a line, appended under its lock; what it is now is read
//! from it alone. A job that ends records the session it ran in, and one
//! whose session an earlier job ran in was resumed, not fresh: it ends so.

use std::collections::BTreeSet;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::Duration;

use cel_format::{lock, time};
use serde_json::{json, Map, Value};

use crate::check::check;
use crate::load;
use crate::model::{Job, JobRole, RunsOn, Trigger};
use crate::run::dur;
use crate::steps::{exit_of, last_words, Exit, LAUNCH_SECS};

/// A recurring job's lane of the product's agent is `job-<id>` (lib/rex.sh
/// CEL_JOB_LANE_PREFIX: `cel agent list` calls such an agent long-lived).
pub const JOB_LANE_PREFIX: &str = "job-";
/// The job agent's memory file, in its folder.
pub const MEMORY: &str = "MEMORY.md";
pub(crate) const EVENTS: &str = "events.jsonl";
const LOCK_WAIT: Duration = Duration::from_secs(30);
/// How far back a schedule's missed minute is still fired: a month and a
/// day, so a monthly one missed while the box was down still runs once.
const CRON_LOOKBACK_SECS: i64 = 32 * 86_400;
/// The longest name an agent may have (cel_alias_norm cuts there).
const AGENT_NAME_MAX: usize = 32;

/// Where a workspace's recurring jobs keep their records.
pub fn jobs_dir(ws: &Path) -> PathBuf {
    ws.join(".cel").join("recurring")
}

/// The lane of the product's agent a job runs as.
pub fn lane(job: &str) -> String {
    format!("{JOB_LANE_PREFIX}{job}")
}

/// The name of a job's agent.
pub fn agent_name(product: &str, job: &str) -> String {
    format!("{product}-{}", lane(job))
}

/// The condition key of the mail that gives a job's agent its job.
pub fn job_key(product: &str, job: &str, seq: u32) -> String {
    format!("recurring:{product}:{job}:{seq}")
}

/// What the run engine does outside a job's record, through cel's own
/// commands ([`crate::hands::Host`]), or a test's.
pub trait Jobs {
    /// Every open PR of `product`'s repos that is ready for review, at its
    /// head.
    fn heads(&mut self, product: &str) -> Result<Vec<Head>, String>;
    /// Every open issue of `product`'s repos: (`<repo>#<n>`, title).
    fn issues(&mut self, product: &str) -> Result<Vec<(String, String)>, String>;
    /// How the job's agent is now; `last` is the pid and start time of the
    /// runtime its last job started, by which a runtime no longer running
    /// is told stopped from dead.
    fn agent(&mut self, a: &JobAgent, last: Option<&(i64, String)>) -> AgentNow;
    /// The job's agent's running runtime, from its Rex record.
    fn runtime(&mut self, a: &JobAgent) -> Option<Runtime>;
    /// Has mailbox `to` read the mail of condition key `fp`? None when that
    /// cannot be told.
    fn read(&mut self, to: &str, fp: &str) -> Option<bool>;
    /// Starts a fresh session of the job's agent, detached from the tick
    /// as a one-time agent's launch is: its pid, its output and its exit
    /// code go into `s.dir`.
    fn start(&mut self, s: &JobStart) -> Result<(), String>;
    /// Mails mailbox `to` its job `text`, from the steward, with condition
    /// key `fp`.
    fn task(&mut self, to: &str, fp: &str, text: &str) -> Result<(), String>;
    /// Tells agent `to` something, by mail from the steward.
    fn tell(&mut self, to: &str, text: &str) -> Result<(), String>;
    /// What a repo reviewer's job `r`, started at `since`, left: the verdict
    /// recorded for its PR since then, and the PR's own text against `base`.
    fn reviewed(&mut self, r: &Review, base: &str, since: i64) -> Result<Reviewed, String>;
    /// Is this tick's time spent? No job starts then.
    fn late(&mut self) -> bool;
}

/// An open PR ready for review, as a `pr_head` trigger reads it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Head {
    /// `<repo>#<n>`.
    pub pr: String,
    pub head: String,
    /// The branch it would merge into.
    pub base: String,
    /// Its title, as its author wrote it.
    pub title: String,
}

/// A job agent's running runtime: its pid and start time, the mailbox it
/// reads, and the session its runtime said it runs once it has said one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Runtime {
    pub pid: i64,
    pub start: String,
    pub inbox: String,
    pub session: Option<String>,
}

/// What a repo reviewer's job reviews: one PR at one head.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Review {
    pub repo: String,
    pub pr: u64,
    pub head: String,
}

impl Review {
    /// The review a `pr_head` key `<repo>#<n>@<head>` names.
    pub fn of(key: &str) -> Option<Review> {
        let (pr, head) = key.split_once('@')?;
        let (repo, n) = pr.rsplit_once('#')?;
        Some(Review {
            repo: repo.to_string(),
            pr: n.parse().ok()?,
            head: head.to_string(),
        })
    }
}

/// What a review job left: the verdict its PR's reviewer recorded since the
/// job started (word, the head it judged, its note), and the PR's own text -
/// the lines of its diff and of the mail its review alias sent since then
/// (its findings) - that its memory file may not copy.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Reviewed {
    pub verdict: Option<String>,
    pub head: Option<String>,
    pub note: String,
    pub text: Vec<String>,
}

/// A job's agent: lane `lane` of `product`'s agent, named `agent`, in a
/// sandbox of `sandbox` when the job runs in one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JobAgent {
    pub product: String,
    pub lane: String,
    pub agent: String,
    pub sandbox: Option<String>,
}

/// A fresh session of a job's agent to start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JobStart {
    pub product: String,
    pub lane: String,
    pub agent: String,
    pub profile: Option<String>,
    pub sandbox: Option<String>,
    /// The size its sandbox is made at (`runs_on.size`); none for the box's
    /// default.
    pub size: Option<String>,
    /// A repo reviewer's job: the PR and head its session reviews.
    pub review: Option<Review>,
    /// Where its launch writes its pid, output and exit code.
    pub dir: PathBuf,
    /// A name for its launch alone (its user unit's).
    pub unit: String,
}

/// How a job's agent is.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentNow {
    /// Running, its turn over.
    Idle,
    /// Running, in a turn (or waiting on a person).
    Working,
    /// Not running and never started by a job: a fresh session may start.
    Absent,
    /// Not running: it died (why). A fresh session may start.
    Died(String),
    /// The owner stopped it (why): nothing starts it.
    Stopped(String),
    /// It cannot be told now (why): asked again next tick.
    Unknown(String),
}

/// A minute of local time, as a schedule reads it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Local {
    pub year: i64,
    pub month: u32,
    pub day: u32,
    pub hour: u32,
    pub minute: u32,
    /// 0 is Sunday.
    pub weekday: u32,
}

impl Local {
    fn stamp(&self) -> String {
        format!(
            "{:04}-{:02}-{:02}T{:02}:{:02}",
            self.year, self.month, self.day, self.hour, self.minute
        )
    }
}

/// `secs` in this host's local time zone (TZ, else /etc/localtime).
pub fn local_time(secs: i64) -> Option<Local> {
    let s = time::iso_local(secs);
    let n = |a: usize, b: usize| s.get(a..b)?.parse::<i64>().ok();
    let (year, month, day) = (n(0, 4)?, n(5, 7)?, n(8, 10)?);
    Some(Local {
        year,
        month: u32::try_from(month).ok()?,
        day: u32::try_from(day).ok()?,
        hour: u32::try_from(n(11, 13)?).ok()?,
        minute: u32::try_from(n(14, 16)?).ok()?,
        weekday: weekday(year, month, day),
    })
}

/// The day of the week of a date, 0 for Sunday.
fn weekday(y: i64, m: i64, d: i64) -> u32 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    // 1970-01-01 was a Thursday
    u32::try_from((days + 4).rem_euclid(7)).unwrap_or(0)
}

/// A cron schedule: the values each of its five fields allows.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Cron {
    minute: Vec<bool>,
    hour: Vec<bool>,
    day: Vec<bool>,
    month: Vec<bool>,
    weekday: Vec<bool>,
    day_any: bool,
    weekday_any: bool,
}

impl Cron {
    /// `minute hour day month weekday`, each `*`, a number, a range `a-b`,
    /// any of them `/step`, or a list of those; a weekday of 7 is Sunday.
    /// None for anything else.
    pub fn parse(spec: &str) -> Option<Cron> {
        let f: Vec<&str> = spec.split_whitespace().collect();
        let [mi, h, d, mo, wd] = f.as_slice() else {
            return None;
        };
        let mut weekday = field(wd, 0, 7)?;
        if weekday[7] {
            weekday[0] = true;
        }
        Some(Cron {
            minute: field(mi, 0, 59)?,
            hour: field(h, 0, 23)?,
            day: field(d, 1, 31)?,
            month: field(mo, 1, 12)?,
            weekday,
            day_any: d.starts_with('*'),
            weekday_any: wd.starts_with('*'),
        })
    }

    /// Does the schedule run at this minute? As cron reads a day: when both
    /// the day of the month and the weekday are restricted, either will do.
    pub fn at(&self, t: &Local) -> bool {
        let on = |v: &[bool], i: u32| v.get(i as usize).copied().unwrap_or(false);
        let day = if self.day_any || self.weekday_any {
            on(&self.day, t.day) && on(&self.weekday, t.weekday)
        } else {
            on(&self.day, t.day) || on(&self.weekday, t.weekday)
        };
        day && on(&self.minute, t.minute) && on(&self.hour, t.hour) && on(&self.month, t.month)
    }

    /// The latest minute of the schedule after `since` and at or before
    /// `now` (no further back than [`CRON_LOOKBACK_SECS`]), as epoch
    /// seconds and in local time.
    pub fn last(
        &self,
        since: i64,
        now: i64,
        local: &dyn Fn(i64) -> Option<Local>,
    ) -> Option<(i64, Local)> {
        let floor = (since + 1).max(now - CRON_LOOKBACK_SECS);
        let mut t = now - now.rem_euclid(60);
        let mut f = local(t)?;
        while t >= floor {
            if self.at(&f) {
                return Some((t, f));
            }
            t -= 60;
            // within the hour, a minute back is a minute back; at its top
            // the zone is asked again (a daylight-saving change)
            if f.minute > 0 {
                f.minute -= 1;
            } else {
                f = local(t)?;
            }
        }
        None
    }
}

/// One cron field's allowed values, `lo..=hi`.
fn field(s: &str, lo: u32, hi: u32) -> Option<Vec<bool>> {
    let mut on = vec![false; hi as usize + 1];
    for item in s.split(',') {
        let (range, step) = match item.split_once('/') {
            Some((r, st)) => (r, st.parse::<u32>().ok().filter(|n| *n > 0)?),
            None => (item, 1),
        };
        let (a, b) = if range == "*" {
            (lo, hi)
        } else if let Some((a, b)) = range.split_once('-') {
            (a.parse().ok()?, b.parse().ok()?)
        } else {
            let a: u32 = range.parse().ok()?;
            (a, if item.contains('/') { hi } else { a })
        };
        if a < lo || b > hi || a > b {
            return None;
        }
        let mut v = a;
        while v <= b {
            on[v as usize] = true;
            v += step;
        }
    }
    Some(on)
}

/// What a trigger fired: its key, the subject a newer key supersedes an
/// older one of, what it is in words, a schedule's minute, and - for a PR's
/// head - the branch it merges into and its title.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Fired {
    key: String,
    subject: String,
    what: String,
    slot: Option<i64>,
    base: String,
    title: String,
}

/// A key waiting for its job.
#[derive(Clone, Debug)]
struct Queued {
    key: String,
    what: String,
    base: String,
    title: String,
}

/// The job running now: started (detached) at `at`, its session up once
/// `runtime` is known, mailed at `inbox`.
#[derive(Clone, Debug)]
struct Current {
    key: String,
    what: String,
    base: String,
    title: String,
    seq: u32,
    at: i64,
    runtime: Option<(i64, String)>,
    inbox: String,
}

/// A job that ended done: its key and the session it ran in, and - for a
/// review - the verdict its PR's reviewer recorded, at its head, with its
/// note.
#[derive(Clone, Debug)]
struct Done {
    key: String,
    verdict: Option<String>,
    head: Option<String>,
    note: String,
}

/// A job's record, as its events say.
#[derive(Clone, Debug, Default)]
struct State {
    seen: bool,
    known: BTreeSet<String>,
    queue: Vec<Queued>,
    current: Option<Current>,
    /// The runtime its last job started.
    last: Option<(i64, String)>,
    /// The owner's stop has been said, and the agent not seen running since.
    said: bool,
    /// The last minute of its schedule it fired, or when it was first seen.
    since: i64,
    seq: u32,
    /// Why its triggers could not be read, as last said: said again only
    /// once it changes, or after they were read.
    unreadable: Option<String>,
    /// The jobs done, oldest first.
    done: Vec<Done>,
    /// Each session a job ran in: (its job's seq, the session, its key).
    ran: Vec<(u32, String, String)>,
    /// The seq of the last job that ended with its memory file not screened
    /// (its end says no `screened`): a repo reviewer's next launch drops
    /// every line that review added before it takes its baseline.
    unscreened: Option<u32>,
}

fn s(v: &Value, k: &str) -> String {
    v.get(k)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

fn opt_s(v: &Value, k: &str) -> Option<String> {
    v.get(k)
        .and_then(Value::as_str)
        .filter(|x| !x.is_empty())
        .map(String::from)
}

/// What a record's events say, taken in one at a time: a recurring job's
/// ([`State`]), a product's record of a shared agent and that agent's box
/// record (crate::jobs).
pub(crate) trait Events: Default {
    fn apply(&mut self, e: &Value);
}

impl Events for State {
    fn apply(&mut self, e: &Value) {
        let key = s(e, "key");
        let at = e
            .get("at")
            .and_then(Value::as_str)
            .and_then(time::parse_iso)
            .unwrap_or(0);
        let seq = e
            .get("seq")
            .and_then(Value::as_u64)
            .and_then(|n| u32::try_from(n).ok())
            .unwrap_or(0);
        match e.get("event").and_then(Value::as_str).unwrap_or_default() {
            "baseline" => {
                self.seen = true;
                self.since = e.get("since").and_then(Value::as_i64).unwrap_or(at);
                for k in e
                    .get("keys")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                {
                    if let Some(k) = k.as_str() {
                        self.known.insert(k.to_string());
                    }
                }
            }
            "queued" => {
                self.known.insert(key.clone());
                if let Some(t) = e.get("slot").and_then(Value::as_i64) {
                    self.since = self.since.max(t);
                }
                self.queue.push(Queued {
                    key,
                    what: s(e, "what"),
                    base: s(e, "base"),
                    title: s(e, "title"),
                });
            }
            "superseded" | "skipped" => self.queue.retain(|q| q.key != key),
            "launching" => {
                let q = self
                    .queue
                    .iter()
                    .find(|q| q.key == key)
                    .cloned()
                    .unwrap_or_else(|| Queued {
                        key: key.clone(),
                        what: s(e, "what"),
                        base: String::new(),
                        title: String::new(),
                    });
                self.queue.retain(|q| q.key != key);
                self.seq = self.seq.max(seq);
                self.current = Some(Current {
                    key,
                    what: q.what,
                    base: q.base,
                    title: q.title,
                    seq,
                    at,
                    runtime: None,
                    inbox: String::new(),
                });
            }
            "started" => {
                let rt = (
                    e.get("pid").and_then(Value::as_i64).unwrap_or(0),
                    s(e, "pid_start"),
                );
                if let Some(c) = self.current.as_mut() {
                    c.runtime = Some(rt.clone());
                    c.inbox = s(e, "inbox");
                }
                if let Some(session) = opt_s(e, "session") {
                    self.ran.push((seq, session, key));
                }
                self.last = Some(rt);
                self.said = false;
            }
            "done" => {
                if let Some(session) = opt_s(e, "session") {
                    if !self.ran.iter().any(|(n, x, _)| *n == seq && *x == session) {
                        self.ran.push((seq, session, key.clone()));
                    }
                }
                self.done.push(Done {
                    key: key.clone(),
                    verdict: opt_s(e, "verdict"),
                    head: opt_s(e, "head"),
                    note: s(e, "note"),
                });
                self.unscreened = e.get("screened").is_none().then_some(seq);
                self.ended(&key);
            }
            "failed" | "ended" => {
                if let Some(n) = self
                    .current
                    .as_ref()
                    .filter(|c| c.key == key)
                    .map(|c| c.seq)
                {
                    self.unscreened = e.get("screened").is_none().then_some(n);
                }
                self.ended(&key);
            }
            "screened" => self.unscreened = None,
            "said" => self.said = true,
            "live" => self.said = false,
            // the owner starts a stopped agent's jobs again: its next job
            // starts it, in a fresh session
            "resumed" => {
                self.last = None;
                self.said = false;
            }
            "unreadable" => self.unreadable = Some(s(e, "why")),
            "readable" => self.unreadable = None,
            _ => {}
        }
    }
}

impl State {
    fn ended(&mut self, key: &str) {
        self.queue.retain(|q| q.key != key);
        if self.current.as_ref().is_some_and(|c| c.key == key) {
            self.current = None;
        }
    }

    /// The key of an earlier job (not `seq`) that ran in `session`.
    fn ran_in(&self, session: &str, seq: u32) -> Option<&str> {
        self.ran
            .iter()
            .find(|(n, x, _)| *n != seq && x == session)
            .map(|(_, _, k)| k.as_str())
    }
}

/// A record, open and locked, and the state it says: one JSON event a line,
/// appended under its lock.
pub(crate) struct Record<S> {
    file: fs::File,
    path: PathBuf,
    pub(crate) st: S,
    now: i64,
}

impl<S: Events> Record<S> {
    pub(crate) fn open(path: PathBuf, now: i64) -> Result<Record<S>, String> {
        Self::open_within(path, now, LOCK_WAIT)
    }

    /// [`Record::open`], waiting no longer than `wait` for its lock.
    pub(crate) fn open_within(
        path: PathBuf,
        now: i64,
        wait: Duration,
    ) -> Result<Record<S>, String> {
        if let Some(d) = path.parent() {
            fs::create_dir_all(d).map_err(|e| format!("cannot make {}: {e}", d.display()))?;
        }
        let file =
            lock::open_append(&path).map_err(|e| format!("cannot open {}: {e}", path.display()))?;
        if !lock::lock_within(&file, wait)
            .map_err(|e| format!("cannot lock {}: {e}", path.display()))?
        {
            return Err(format!(
                "another writer has held {} for {}s",
                path.display(),
                wait.as_secs()
            ));
        }
        let text = fs::read_to_string(&path)
            .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
        let mut st = S::default();
        for (n, l) in text
            .lines()
            .enumerate()
            .filter(|(_, l)| !l.trim().is_empty())
        {
            let v: Value = serde_json::from_str(l)
                .map_err(|e| format!("{} line {} is not an event: {e}", path.display(), n + 1))?;
            st.apply(&v);
        }
        Ok(Record {
            file,
            path,
            st,
            now,
        })
    }

    /// Appends event `name` with `fields`, and takes it in.
    pub(crate) fn put(&mut self, name: &str, fields: Value) -> Result<(), String> {
        let mut e = Map::new();
        e.insert("at".into(), time::iso_local(self.now).into());
        e.insert("event".into(), name.into());
        if let Value::Object(f) = fields {
            e.extend(f);
        }
        let v = Value::Object(e);
        writeln!(self.file, "{v}")
            .map_err(|e| format!("cannot write {}: {e}", self.path.display()))?;
        self.st.apply(&v);
        Ok(())
    }
}

/// What the record at `path` says, read without its lock (a reader's look):
/// a last line still being written is left out; nothing when there is none.
pub(crate) fn peek<S: Events>(path: &Path) -> Result<S, String> {
    let text = match fs::read_to_string(path) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(S::default()),
        Err(e) => return Err(format!("cannot read {}: {e}", path.display())),
    };
    let mut st = S::default();
    let n = text.lines().count();
    for (i, l) in text.lines().enumerate() {
        if l.trim().is_empty() {
            continue;
        }
        match serde_json::from_str::<Value>(l) {
            Ok(v) => st.apply(&v),
            Err(_) if i + 1 == n && !text.ends_with('\n') => {}
            Err(e) => {
                return Err(format!(
                    "{} line {} is not an event: {e}",
                    path.display(),
                    i + 1
                ))
            }
        }
    }
    Ok(st)
}

impl Record<State> {
    /// Its triggers could not be read, for `why`: said (`line`) and
    /// recorded once, not every tick while the reason stays the same.
    fn unreadable(
        &mut self,
        why: &str,
        line: String,
        said: &mut Vec<String>,
    ) -> Result<(), String> {
        if self.st.unreadable.as_deref() != Some(why) {
            self.put("unreadable", json!({"why": why}))?;
            said.push(line);
        }
        Ok(())
    }

    /// Its triggers were read: after a read that failed, that is said once.
    fn readable(&mut self, said: &mut Vec<String>) -> Result<(), String> {
        if self.st.unreadable.is_some() {
            self.put("readable", json!({}))?;
            said.push("its triggers can be read again".to_string());
        }
        Ok(())
    }
}

/// One pass of the recurring jobs of the workspace `ws` (of `product` only,
/// when named): every job of every valid pipeline file, each under its own
/// lock. Each: (product, job, what it did) - or why it could not be passed
/// over. A pipeline file that is not valid runs no job (`cel pipeline
/// validate` says why).
pub fn tick(
    ws: &Path,
    product: Option<&str>,
    hands: &mut dyn Jobs,
    now: i64,
) -> Vec<(String, String, Result<Vec<String>, String>)> {
    let mut out = Vec::new();
    for file in load::files_in(ws) {
        let Some(stem) = file.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        if product.is_some_and(|p| p != stem) {
            continue;
        }
        let Ok(doc) = load::yaml_json(&file) else {
            continue;
        };
        let Ok(p) = check(&doc, Some(stem)) else {
            continue;
        };
        for job in &p.recurring {
            let did = pass(ws, &p.product, job, hands, now, &local_time);
            if did.as_ref().map_or(true, |d| !d.is_empty()) {
                out.push((p.product.clone(), job.id.clone(), did));
            }
        }
    }
    out
}

/// One pass of one job of `product`, at `now`, with `local` the local time
/// of an instant: what it did, one line each.
pub fn pass(
    ws: &Path,
    product: &str,
    job: &Job,
    hands: &mut dyn Jobs,
    now: i64,
    local: &dyn Fn(i64) -> Option<Local>,
) -> Result<Vec<String>, String> {
    let dir = jobs_dir(ws).join(product).join(&job.id);
    let mut rec = Record::<State>::open(dir.join(EVENTS), now)?;
    let a = JobAgent {
        product: product.to_string(),
        lane: lane(&job.id),
        agent: agent_name(product, &job.id),
        sandbox: match &job.runs_on {
            RunsOn::Sandbox { provider, .. } => Some(provider.clone()),
            RunsOn::Host => None,
        },
    };
    let mut said = Vec::new();

    // first sight: what is there now is its baseline, and fires nothing
    if !rec.st.seen {
        let keys = match &job.trigger {
            Trigger::Cron(_) => Vec::new(),
            _ => match fired(product, job, &rec.st, hands, now, local) {
                Ok(f) => {
                    rec.readable(&mut said)?;
                    f.into_iter().map(|f| f.key).collect()
                }
                Err(e) => {
                    let line =
                        format!("its triggers could not be read, so its baseline is taken once they can be: {e}");
                    rec.unreadable(&e, line, &mut said)?;
                    return Ok(said);
                }
            },
        };
        rec.put("baseline", json!({"keys": keys, "since": now}))?;
        said.push(format!(
            "first seen: {} already there fire{} nothing; what comes after does",
            plural(keys.len(), "trigger"),
            if keys.len() == 1 { "s" } else { "" }
        ));
        return Ok(said);
    }

    // its triggers: each new key queued once, superseding an older waiting
    // one of its subject
    match fired(product, job, &rec.st, hands, now, local) {
        Ok(f) => {
            rec.readable(&mut said)?;
            let new: Vec<Fired> = f
                .into_iter()
                .filter(|f| !rec.st.known.contains(&f.key))
                .collect();
            for f in new {
                let older: Vec<String> = rec
                    .st
                    .queue
                    .iter()
                    .filter(|q| subject(&job.trigger, &q.key) == f.subject)
                    .map(|q| q.key.clone())
                    .collect();
                for k in older {
                    rec.put("superseded", json!({"key": k, "by": f.key}))?;
                    said.push(format!("{k} is superseded by {}", f.key));
                }
                let mut ev = json!({"key": f.key, "what": f.what});
                if let Some(t) = f.slot {
                    ev["slot"] = t.into();
                }
                if !f.base.is_empty() {
                    ev["base"] = f.base.clone().into();
                }
                if !f.title.is_empty() {
                    ev["title"] = f.title.clone().into();
                }
                rec.put("queued", ev)?;
                said.push(format!("queued {}: {}", f.key, f.what));
            }
        }
        Err(e) => {
            let line = format!("its triggers could not be read: {e} - read again each tick, and said again if that changes");
            rec.unreadable(&e, line, &mut said)?;
        }
    }

    // the job running now
    if let Some(c) = rec.st.current.clone() {
        let fp = job_key(product, &job.id, c.seq);
        match &c.runtime {
            None => {
                let ldir = dir.join(c.seq.to_string()).join(LAUNCH);
                let failed =
                    |why: String| format!("its agent {} could not be started: {why}", a.agent);
                let why = match exit_of(&ldir, Some(c.at), now, "launch") {
                    Exit::Running => return Ok(said),
                    Exit::Lost(why) => failed(why),
                    Exit::Code(124 | 137) => failed(format!(
                        "cel agent start gave no answer in {}, so it was stopped",
                        dur(i64::try_from(LAUNCH_SECS).unwrap_or(i64::MAX))
                    )),
                    Exit::Code(0) => match hands.runtime(&a) {
                        None => format!(
                            "its agent {} was started, but no runtime of it is running",
                            a.agent
                        ),
                        Some(rt) => match resumed(&rec.st, rt.session.as_deref(), c.seq) {
                            Some(why) => format!("its agent {} came up, but {why}", a.agent),
                            None => {
                                let to = rt.inbox.clone();
                                match hands.task(&to, &fp, &task(ws, product, job, &c, &to, &rec.st)) {
                                    Err(e) => format!(
                                        "its agent {} was started, but its job could not be mailed to it: {e}",
                                        a.agent
                                    ),
                                    Ok(()) => {
                                        let mut ev = json!({"key": c.key, "seq": c.seq, "pid": rt.pid, "pid_start": rt.start, "inbox": to});
                                        if let Some(x) = &rt.session {
                                            ev["session"] = x.clone().into();
                                        }
                                        rec.put("started", ev)?;
                                        said.push(format!(
                                            "{}: its agent {} is up in a fresh session, and mailed its job",
                                            c.key, a.agent
                                        ));
                                        return Ok(said);
                                    }
                                }
                            }
                        },
                    },
                    Exit::Code(n) => {
                        failed(format!("cel agent start exited {n}{}", last_words(&ldir)))
                    }
                };
                let mut ev = json!({"key": c.key, "why": why});
                let mut more = Vec::new();
                if job.role == JobRole::Reviewer {
                    screen_review(ws, &dir, product, job, &c, hands, &mut ev, &mut more);
                }
                rec.put("failed", ev)?;
                said.push(format!("{} failed: {why}", c.key));
                said.extend(more);
            }
            Some(rt) => {
                // a job a cel before the record named its mailbox started was mailed at its agent's own
                let inbox = if c.inbox.is_empty() {
                    a.agent.clone()
                } else {
                    c.inbox.clone()
                };
                let ended = match hands.agent(&a, Some(rt)) {
                    AgentNow::Idle => match hands.read(&inbox, &fp) {
                        Some(true) => {
                            finish(ws, &mut rec, &dir, product, job, &a, &c, hands, &mut said)?
                        }
                        _ => return Ok(said),
                    },
                    AgentNow::Working | AgentNow::Unknown(_) => return Ok(said),
                    AgentNow::Absent => Some("its agent is not running".to_string()),
                    AgentNow::Died(why) => Some(format!("its agent died: {why}")),
                    AgentNow::Stopped(why) => {
                        Some(format!("its agent was stopped by the owner: {why}"))
                    }
                };
                if let Some(why) = ended {
                    let mut ev = json!({"key": c.key, "why": why});
                    let mut more = Vec::new();
                    if job.role == JobRole::Reviewer {
                        screen_review(ws, &dir, product, job, &c, hands, &mut ev, &mut more);
                    }
                    rec.put("ended", ev)?;
                    said.push(format!("{} ended before it was done: {why}", c.key));
                    said.extend(more);
                }
            }
        }
    }

    // the next job, when nothing runs; and a stop said once is said again
    // only after the agent ran again since
    if rec.st.current.is_none() && (!rec.st.queue.is_empty() || rec.st.said) {
        match hands.agent(&a, rec.st.last.as_ref()) {
            AgentNow::Unknown(_) => {}
            AgentNow::Working => {
                if rec.st.said {
                    rec.put("live", json!({}))?;
                }
            }
            AgentNow::Stopped(why) => {
                let skipped = rec.st.queue.clone();
                for q in &skipped {
                    rec.put("skipped", json!({"key": q.key, "why": why}))?;
                    said.push(format!(
                        "skipped {} ({}): its agent {} was stopped by the owner, so nothing starts it",
                        q.key, q.what, a.agent
                    ));
                }
                if let (Some(q), false) = (skipped.first(), rec.st.said) {
                    let msg = stopped_note(job, &a, q, &why);
                    match hands.tell(&format!("{product}-orch"), &msg) {
                        Ok(()) => {
                            rec.put("said", json!({"why": why}))?;
                            said.push(format!("told {product}-orch, once, that its triggers are skipped while its agent is stopped"));
                        }
                        Err(e) => said.push(format!(
                            "could not tell {product}-orch that its agent is stopped: {e} - told next time"
                        )),
                    }
                }
            }
            AgentNow::Idle | AgentNow::Absent | AgentNow::Died(_) => {
                if rec.st.said {
                    rec.put("live", json!({}))?;
                }
                if let Some(q) = rec.st.queue.first().cloned() {
                    if let Some(line) = launch(ws, &mut rec, &dir, product, job, &a, &q, hands)? {
                        said.push(line);
                    }
                }
            }
        }
    }
    Ok(said)
}

/// Why a job's session `session` is not a fresh one: the job of another
/// seq ran in it. None while it is its own (or not said yet).
fn resumed(st: &State, session: Option<&str>, seq: u32) -> Option<String> {
    let s = session?;
    st.ran_in(s, seq).map(|k| {
        format!("its session {s} is the one job {k} ran in: it was resumed, not started fresh")
    })
}

/// The job `c` is done - its agent read its job and is idle: recorded with
/// the session it ran in, and, for a review, the verdict recorded for its PR
/// and its memory file screened ([`screen_review`]). Why it ended instead,
/// when its session is one an earlier job ran in.
#[allow(clippy::too_many_arguments)]
fn finish(
    ws: &Path,
    rec: &mut Record<State>,
    dir: &Path,
    product: &str,
    job: &Job,
    a: &JobAgent,
    c: &Current,
    hands: &mut dyn Jobs,
    said: &mut Vec<String>,
) -> Result<Option<String>, String> {
    let session = hands.runtime(a).and_then(|r| r.session);
    if let Some(why) = resumed(&rec.st, session.as_deref(), c.seq) {
        return Ok(Some(why));
    }
    let mut ev = json!({"key": c.key, "seq": c.seq});
    if let Some(x) = &session {
        ev["session"] = x.clone().into();
    }
    let mut more = Vec::new();
    if job.role == JobRole::Reviewer {
        if let Some(rv) = screen_review(ws, dir, product, job, c, hands, &mut ev, &mut more) {
            if let Some(v) = rv.verdict {
                ev["verdict"] = v.into();
                ev["head"] = rv.head.unwrap_or_default().into();
                ev["note"] = rv.note.into();
            }
        }
    }
    rec.put("done", ev)?;
    said.push(format!(
        "{} is done: its agent read its job and is idle",
        c.key
    ));
    said.extend(more);
    Ok(None)
}

/// A REVIEW'S MEMORY FILE IS SCREENED AT EVERY END - done, ended before it
/// was done (its agent died, the owner stopped it, its session was a
/// resumed one) or failed - with what its PR holds ([`screen`]: its diff,
/// its title, its verdict's note and the findings its review alias sent),
/// or, when that cannot be read, with nothing: every line the review added
/// goes. `ev`, the end's event, says how many went (`screened`) once the
/// screen is done; when the screen itself fails it says nothing, and the
/// next review's launch drops every line this one added ([`launch`]). What
/// the PR's reviewer recorded, when its text could be read.
#[allow(clippy::too_many_arguments)]
fn screen_review(
    ws: &Path,
    dir: &Path,
    product: &str,
    job: &Job,
    c: &Current,
    hands: &mut dyn Jobs,
    ev: &mut Value,
    more: &mut Vec<String>,
) -> Option<Reviewed> {
    let mem = job_dir(ws, product, &job.id).join(MEMORY);
    let before = dir.join(c.seq.to_string()).join(MEMORY_BEFORE);
    let r = Review::of(&c.key).ok_or_else(|| format!("{} is not a PR's head", c.key));
    match r.and_then(|r| hands.reviewed(&r, &c.base, c.at)) {
        Ok(mut rv) => {
            let mut text = std::mem::take(&mut rv.text);
            text.extend([c.title.clone(), rv.note.clone()]);
            match screen(&mem, &before, Some(&text)) {
                Ok(n) => {
                    ev["screened"] = n.into();
                    if n > 0 {
                        more.push(format!(
                            "took {} out of its memory file: {} copied {}'s text, which no other review may read",
                            plural(n, "line"),
                            if n == 1 { "it" } else { "they" },
                            c.key
                        ));
                    }
                }
                Err(e) => more.push(format!(
                    "its memory file could not be screened ({e}): the next review drops every line this one added"
                )),
            }
            Some(rv)
        }
        Err(e) => {
            match screen(&mem, &before, None) {
                Ok(n) => {
                    ev["screened"] = n.into();
                    more.push(format!(
                        "its PR's text could not be read ({e}), so the {} the job added to its memory file {} taken out",
                        plural(n, "line"),
                        if n == 1 { "was" } else { "were" }
                    ));
                }
                Err(e2) => more.push(format!(
                    "its PR's text could not be read ({e}), and its memory file could not be screened ({e2}): the next review drops every line this one added"
                )),
            }
            None
        }
    }
}

/// In a job's round folder: its launch's folder.
const LAUNCH: &str = "launch";
const AT: &str = "at";

/// Starts the job of key `q` in a fresh session of its agent: recorded
/// first, so a crash between cannot start it twice unseen.
#[allow(clippy::too_many_arguments)]
fn launch(
    ws: &Path,
    rec: &mut Record<State>,
    dir: &Path,
    product: &str,
    job: &Job,
    a: &JobAgent,
    q: &Queued,
    hands: &mut dyn Jobs,
) -> Result<Option<String>, String> {
    if hands.late() {
        return Ok(None);
    }
    let fail = |rec: &mut Record<State>, why: String| -> Result<Option<String>, String> {
        rec.put("failed", json!({"key": q.key, "why": why}))?;
        Ok(Some(format!("{} failed: {why}", q.key)))
    };
    if a.agent.len() > AGENT_NAME_MAX {
        return fail(rec, format!(
            "its agent would be named {}, longer than the {AGENT_NAME_MAX} characters an agent's name may have: give the job a shorter id",
            a.agent
        ));
    }
    let review = match job.role {
        JobRole::Solo => None,
        JobRole::Reviewer => match Review::of(&q.key) {
            Some(r) => Some(r),
            None => {
                return fail(
                    rec,
                    format!(
                        "{} is not a PR's head, which a reviewer's job reviews",
                        q.key
                    ),
                )
            }
        },
    };
    let seq = rec.st.seq + 1;
    let ldir = dir.join(seq.to_string()).join(LAUNCH);
    if let Err(e) =
        fs::create_dir_all(&ldir).and_then(|()| fs::write(ldir.join(AT), rec.now.to_string()))
    {
        return fail(rec, format!("cannot make {}: {e}", ldir.display()));
    }
    if let Err(e) = memory(ws, product, job) {
        return fail(rec, e);
    }
    // what the memory file holds as a review starts: the screen keeps it.
    // A review before that ended unscreened has every line it added taken
    // out first, so no baseline holds a review's unscreened lines.
    if review.is_some() {
        let mem = job_dir(ws, product, &job.id).join(MEMORY);
        if let Some(prev) = rec.st.unscreened {
            let pb = dir.join(prev.to_string()).join(MEMORY_BEFORE);
            if pb.exists() {
                match screen(&mem, &pb, None) {
                    Ok(n) => rec.put("screened", json!({"seq": prev, "screened": n}))?,
                    Err(e) => {
                        return fail(
                            rec,
                            format!("the review before it left its memory file unscreened, and it cannot be screened now: {e}"),
                        )
                    }
                }
            }
        }
        let before = dir.join(seq.to_string()).join(MEMORY_BEFORE);
        if let Err(e) = fs::copy(&mem, &before) {
            return fail(
                rec,
                format!(
                    "cannot keep what its memory file holds in {}: {e}",
                    before.display()
                ),
            );
        }
    }
    rec.put(
        "launching",
        json!({"key": q.key, "seq": seq, "what": q.what}),
    )?;
    let s = JobStart {
        product: product.to_string(),
        lane: a.lane.clone(),
        agent: a.agent.clone(),
        profile: job.profile.clone(),
        sandbox: a.sandbox.clone(),
        size: match &job.runs_on {
            RunsOn::Sandbox { size, .. } => size.clone(),
            RunsOn::Host => None,
        },
        review,
        dir: ldir,
        unit: unit(product, &job.id, seq, rec.now),
    };
    if let Err(e) = hands.start(&s) {
        rec.put("failed", json!({"key": q.key, "why": e}))?;
        return Ok(Some(format!(
            "{} failed: its agent {} could not be started: {e}",
            q.key, a.agent
        )));
    }
    Ok(Some(format!(
        "started {} ({}): its agent {} is starting a fresh session{}",
        q.key,
        q.what,
        a.agent,
        a.sandbox
            .as_ref()
            .map(|s| format!(" in a {s} sandbox"))
            .unwrap_or_default()
    )))
}

/// The job agent's folder.
pub fn job_dir(ws: &Path, product: &str, job: &str) -> PathBuf {
    ws.join(".cel")
        .join("solo")
        .join(product)
        .join(format!("lane-{}", lane(job)))
}

/// Its memory file, made when it has none; never written over (a repo
/// reviewer's is screened when each review ends: [`screen`]).
fn memory(ws: &Path, product: &str, job: &Job) -> Result<(), String> {
    let d = job_dir(ws, product, &job.id);
    let f = d.join(MEMORY);
    if f.exists() {
        return Ok(());
    }
    let text = match job.role {
        JobRole::Solo => format!(
            "# Memory of {}\n\nKept across its jobs, each a fresh session. Keep it short.\n\n## Decisions\n\n## Conventions\n\n## Known flakes\n",
            agent_name(product, &job.id)
        ),
        JobRole::Reviewer => format!(
            "# Memory of {}\n\nThe repo reviewer's, kept across its reviews, each a fresh session for one PR. Only what holds for the repo beyond any one PR, in your own words: never a PR's diff, title, findings or its author's mail. When a review ends, cel takes out each line it added that copies a line of that PR's diff, its title, its verdict's note or the findings it mailed. Keep it short.\n\n## Conventions\n\n## Recurring findings\n\n## Known flakes\n",
            agent_name(product, &job.id)
        ),
    };
    fs::create_dir_all(&d)
        .and_then(|()| fs::write(&f, text))
        .map_err(|e| format!("its memory file {} could not be made: {e}", f.display()))
}

/// In a review's round folder: what its memory file held as it started.
pub(crate) const MEMORY_BEFORE: &str = "memory.before";
/// The fewest characters a line of a PR's text holds for a memory line to
/// copy it: a shorter one (a brace, `use std::fs;`) is every PR's.
pub const COPY_MIN: usize = 20;

fn norm(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// THE MEMORY FILE HOLDS NO PR'S TEXT. Of the lines a review added to its
/// memory file `mem` - those not in `before`, what it held as the review
/// started, counted line by line - each that copies a line of `text` (holds
/// one of at least [`COPY_MIN`] characters, or is one that long held in it,
/// whitespace aside) is taken out; with no `text` (the PR's could not be
/// read), every line it added is. A line the review took out stays out. The
/// file is written whole, beside it and renamed over it. How many went.
pub(crate) fn screen(mem: &Path, before: &Path, text: Option<&[String]>) -> Result<usize, String> {
    let now = match fs::read_to_string(mem) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(0),
        Err(e) => return Err(format!("cannot read {}: {e}", mem.display())),
    };
    let was = match fs::read_to_string(before) {
        Ok(t) => t,
        Err(_) if text.is_some() => String::new(),
        Err(e) => {
            return Err(format!(
                "what it held when the review started ({}) cannot be read: {e}",
                before.display()
            ))
        }
    };
    let mut left: std::collections::HashMap<&str, usize> = std::collections::HashMap::new();
    for l in was.lines() {
        *left.entry(l).or_default() += 1;
    }
    let pats: Option<Vec<String>> = text.map(|t| {
        t.iter()
            .map(|l| norm(l))
            .filter(|l| l.chars().count() >= COPY_MIN)
            .collect()
    });
    let (mut kept, mut gone) = (Vec::new(), 0usize);
    for l in now.lines() {
        if let Some(n) = left.get_mut(l).filter(|n| **n > 0) {
            *n -= 1;
            kept.push(l);
            continue;
        }
        let copies = pats.as_ref().is_none_or(|p| {
            let x = norm(l);
            p.iter().any(|t| {
                x.contains(t.as_str()) || (x.chars().count() >= COPY_MIN && t.contains(x.as_str()))
            })
        });
        if copies {
            gone += 1;
        } else {
            kept.push(l);
        }
    }
    if gone > 0 {
        let mut out = kept.join("\n");
        if now.ends_with('\n') {
            out.push('\n');
        }
        let tmp = mem.with_extension("md.screen");
        fs::write(&tmp, out)
            .and_then(|()| fs::rename(&tmp, mem))
            .map_err(|e| format!("cannot write {}: {e}", mem.display()))?;
    }
    Ok(gone)
}

/// A job's launch's unit name, its own on this host.
fn unit(product: &str, job: &str, seq: u32, now: i64) -> String {
    format!("cel-job-{product}-{job}-{seq}-{now}")
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '-'
            }
        })
        .collect()
}

/// What a key's subject is: its PR, for a head; the schedule, for a minute.
fn subject(t: &Trigger, key: &str) -> String {
    match t {
        Trigger::PrHead => key.split_once('@').map_or(key, |(p, _)| p).to_string(),
        Trigger::Cron(_) => "cron".into(),
        Trigger::IssueOpened => key.to_string(),
    }
}

/// What a job of `product` fires now.
fn fired(
    product: &str,
    job: &Job,
    st: &State,
    hands: &mut dyn Jobs,
    now: i64,
    local: &dyn Fn(i64) -> Option<Local>,
) -> Result<Vec<Fired>, String> {
    Ok(match &job.trigger {
        Trigger::PrHead => hands
            .heads(product)?
            .into_iter()
            .map(|h| Fired {
                key: format!("{}@{}", h.pr, h.head),
                subject: h.pr.clone(),
                what: format!(
                    "a new head {} of {}",
                    h.head.chars().take(12).collect::<String>(),
                    h.pr
                ),
                slot: None,
                base: h.base,
                title: h.title,
            })
            .collect(),
        Trigger::IssueOpened => hands
            .issues(product)?
            .into_iter()
            .map(|(issue, title)| Fired {
                key: issue.clone(),
                subject: issue.clone(),
                what: format!("a new issue {issue}: {title}"),
                slot: None,
                base: String::new(),
                title: String::new(),
            })
            .collect(),
        Trigger::Cron(spec) => {
            let c = Cron::parse(spec).ok_or_else(|| format!("\"{spec}\" is not a schedule"))?;
            c.last(st.since, now, local)
                .map(|(t, f)| Fired {
                    key: format!("cron:{}", f.stamp()),
                    subject: "cron".into(),
                    what: format!(
                        "its schedule, cron {spec}, at {}",
                        f.stamp().replace('T', " ")
                    ),
                    slot: Some(t),
                    base: String::new(),
                    title: String::new(),
                })
                .into_iter()
                .collect()
        }
    })
}

/// The job, as its agent is mailed it at `inbox`. A review's is its PR's
/// alone: the PR, its head, base and title, and this reviewer's own earlier
/// verdicts on it (from `st`) - never another PR's.
fn task(ws: &Path, product: &str, job: &Job, c: &Current, inbox: &str, st: &State) -> String {
    let mem = job_dir(ws, product, &job.id).join(MEMORY);
    let about = job
        .about
        .as_ref()
        .map(|t| format!(" Your job: {t}"))
        .unwrap_or_default();
    let Some(r) = Review::of(&c.key).filter(|_| job.role == JobRole::Reviewer) else {
        return format!(
            "Recurring job {id} of {product} ({key}): {what}.{about}\n\nThis is a fresh session for this job alone: no conversation of an earlier job carries over. Your memory file does: {mem}. Read it first, and before you finish keep it short and current - decisions, conventions, known flakes - so your next session starts from it. Do this job, then stop and wait: the next job starts a new session.",
            id = job.id,
            key = c.key,
            what = c.what,
            mem = mem.display()
        );
    };
    let pr = format!("{}#{}", r.repo, r.pr);
    let earlier: Vec<String> = st
        .done
        .iter()
        .filter(|d| Review::of(&d.key).is_some_and(|o| o.repo == r.repo && o.pr == r.pr))
        .filter_map(|d| {
            let v = d.verdict.as_deref()?;
            let h = d
                .head
                .as_deref()
                .filter(|h| !h.is_empty())
                .unwrap_or(&d.key[d.key.find('@').map_or(0, |i| i + 1)..]);
            Some(format!(
                "{} at {}{}",
                v,
                h.chars().take(12).collect::<String>(),
                if d.note.is_empty() {
                    String::new()
                } else {
                    format!(" ({})", d.note)
                }
            ))
        })
        .collect();
    format!(
        "Review job {id} of {product} ({key}): {pr} at {head}{against}.{about}\n{title}{history}\n\nThis is a fresh session for {pr} alone, and nothing of another PR's review reaches it - no conversation, checkout or mail: your mailbox, {inbox}, is this PR's, and what its author sends there waits for this PR's reviews alone. A newer head of {pr} is a job of its own, in a session of its own.\n\nYour memory file carries over: {mem}. Read it first. Keep in it only what holds for the repo beyond any one PR - its conventions, the kinds of finding that recur, known flakes - in your own words; never this PR's diff, title, findings or its author's mail. When this review ends, however it ends, each line you added to it that copies a line of this PR's diff, its title, your verdict's note or the findings you mailed from {inbox} is taken out.\n\nRecord your verdict with `cel pr review {pr} <approved|changes> --head <the sha you read> --by {inbox} --note \"<one line>\"`, send your findings to its author by `cel inbox send`, then stop and wait.",
        id = job.id,
        key = c.key,
        head = r.head,
        against = if c.base.is_empty() { String::new() } else { format!(", against origin/{}", c.base) },
        title = if c.title.is_empty() { String::new() } else { format!("Its title, as its author wrote it: {}\n", c.title) },
        history = if earlier.is_empty() {
            format!("You have not reviewed {pr} before.")
        } else {
            format!("Your earlier reviews of {pr}, each in a session of its own: {}.", earlier.join("; "))
        },
        mem = mem.display()
    )
}

/// What the product's agent is told, once, when a stopped agent's trigger
/// is skipped.
fn stopped_note(job: &Job, a: &JobAgent, q: &Queued, why: &str) -> String {
    let again = match job.role {
        JobRole::Solo => format!(
            "cel agent start solo --product {} --lane {} --session-backend rex",
            a.product, a.lane
        ),
        JobRole::Reviewer => format!(
            "cel pipeline resume {} {} - its next job then starts it, in a fresh session",
            a.product, job.id
        ),
    };
    format!(
        "{agent}, the agent of {product}'s recurring job {id}, was stopped by the owner ({why}), so its triggers are skipped and nothing starts it - the first was {key} ({what}). Each one skipped is in its record, .cel/recurring/{product}/{id}/events.jsonl. It stays stopped until the owner starts it again: {again}",
        agent = a.agent,
        product = a.product,
        id = job.id,
        key = q.key,
        what = q.what,
    )
}

/// The recurring jobs of `product`'s pipeline file, valid. Err says why it
/// has none to run.
pub fn jobs_of(ws: &Path, product: &str) -> Result<Vec<Job>, String> {
    let file = ws
        .join(".cel")
        .join("pipelines")
        .join(format!("{product}.yaml"));
    if !file.exists() {
        return Err(format!(
            "{product} has no pipeline file ({})",
            file.display()
        ));
    }
    let doc = load::yaml_json(&file)?;
    check(&doc, Some(product))
        .map(|p| p.recurring)
        .map_err(|ps| {
            format!(
                "{product}'s pipeline file is not valid, so it runs no job ({}; cel pipeline validate {product} says the rest)",
                ps.first().map(ToString::to_string).unwrap_or_default()
            )
        })
}

/// A product's repo reviewer: the `role: reviewer` job of its pipeline
/// file, valid. Err says why it has none.
pub fn reviewer_job(ws: &Path, product: &str) -> Result<Job, String> {
    jobs_of(ws, product)?
        .into_iter()
        .find(|j| j.role == JobRole::Reviewer)
        .ok_or_else(|| {
            format!(
                "{product}'s pipeline has no repo reviewer (a recurring job with role: reviewer)"
            )
        })
}

/// `cel pipeline review`: `pr` at `head` asked of the repo reviewer `job`,
/// as its trigger queues a new head - superseding an older one of the PR
/// still waiting - so one asked before the job first saw it, or already
/// reviewed, is reviewed (again) in a fresh session. One being reviewed now
/// or waiting is left as it is. `author` is the agent whose PR it is, when
/// that agent asked: its findings go there (`cel agent start reviewer
/// --job` reads it). What was done, in one line.
#[allow(clippy::too_many_arguments)]
pub fn ask(
    ws: &Path,
    product: &str,
    job: &Job,
    pr: &str,
    head: &str,
    base: &str,
    title: &str,
    author: &str,
    now: i64,
) -> Result<String, String> {
    let dir = jobs_dir(ws).join(product).join(&job.id);
    let mut rec = Record::<State>::open(dir.join(EVENTS), now)?;
    let agent = agent_name(product, &job.id);
    let key = format!("{pr}@{head}");
    if rec.st.current.as_ref().is_some_and(|c| c.key == key) {
        return Ok(format!("{agent} is reviewing {key} now"));
    }
    if rec.st.queue.iter().any(|q| q.key == key) {
        return Ok(format!("{key} is waiting for {agent} already"));
    }
    let older: Vec<String> = rec
        .st
        .queue
        .iter()
        .filter(|q| subject(&Trigger::PrHead, &q.key) == pr)
        .map(|q| q.key.clone())
        .collect();
    for k in older {
        rec.put("superseded", json!({"key": k, "by": key}))?;
    }
    let what = format!(
        "a review of {pr} at {}, asked for",
        head.chars().take(12).collect::<String>()
    );
    let mut ev = json!({"key": key, "what": what, "base": base, "title": title, "asked": true});
    if !author.is_empty() {
        ev["author"] = author.into();
    }
    rec.put("queued", ev)?;
    Ok(format!(
        "queued {key} for {agent}: its next job, in a fresh session - its findings come by inbox from {pr}'s review alias"
    ))
}

/// `cel pipeline resume`: the owner starts a recurring job whose agent he
/// stopped again - its next job starts it, in a fresh session. What was
/// done, in one line.
pub fn resume(ws: &Path, product: &str, job: &Job, now: i64) -> Result<String, String> {
    let dir = jobs_dir(ws).join(product).join(&job.id);
    let mut rec = Record::<State>::open(dir.join(EVENTS), now)?;
    rec.put("resumed", json!({}))?;
    Ok(format!(
        "{}'s jobs run again: the next starts it, in a fresh session",
        agent_name(product, &job.id)
    ))
}

fn plural(n: usize, what: &str) -> String {
    format!("{n} {what}{}", if n == 1 { "" } else { "s" })
}
