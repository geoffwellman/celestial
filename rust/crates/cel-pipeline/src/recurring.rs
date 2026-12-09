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
//! Each job's record is `<ws>/.cel/recurring/<product>/<job>/events.jsonl`,
//! one JSON event a line, appended under its lock; what it is now is read
//! from it alone.

use std::collections::BTreeSet;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::Duration;

use cel_format::{lock, time};
use serde_json::{json, Map, Value};

use crate::check::check;
use crate::load;
use crate::model::{Job, RunsOn, Trigger};
use crate::run::dur;
use crate::steps::{exit_of, last_words, Exit, LAUNCH_SECS};

/// A recurring job's lane of the product's agent is `job-<id>` (lib/rex.sh
/// CEL_JOB_LANE_PREFIX: `cel agent list` calls such an agent long-lived).
pub const JOB_LANE_PREFIX: &str = "job-";
/// The job agent's memory file, in its folder.
pub const MEMORY: &str = "MEMORY.md";
const EVENTS: &str = "events.jsonl";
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
    /// Every open PR of `product`'s repos that is ready for review, with its
    /// head: (`<repo>#<n>`, sha).
    fn heads(&mut self, product: &str) -> Result<Vec<(String, String)>, String>;
    /// Every open issue of `product`'s repos: (`<repo>#<n>`, title).
    fn issues(&mut self, product: &str) -> Result<Vec<(String, String)>, String>;
    /// How the job's agent is now; `last` is the pid and start time of the
    /// runtime its last job started, by which a runtime no longer running
    /// is told stopped from dead.
    fn agent(&mut self, a: &JobAgent, last: Option<&(i64, String)>) -> AgentNow;
    /// The pid and start time of the job's agent's running runtime.
    fn runtime(&mut self, a: &JobAgent) -> Option<(i64, String)>;
    /// Has agent `to` read the mail of condition key `fp`? None when that
    /// cannot be told.
    fn read(&mut self, to: &str, fp: &str) -> Option<bool>;
    /// Starts a fresh session of the job's agent, detached from the tick
    /// as a one-time agent's launch is: its pid, its output and its exit
    /// code go into `s.dir`.
    fn start(&mut self, s: &JobStart) -> Result<(), String>;
    /// Mails agent `to` its job `text`, from the steward, with condition key
    /// `fp`.
    fn task(&mut self, to: &str, fp: &str, text: &str) -> Result<(), String>;
    /// Tells agent `to` something, by mail from the steward.
    fn tell(&mut self, to: &str, text: &str) -> Result<(), String>;
    /// Is this tick's time spent? No job starts then.
    fn late(&mut self) -> bool;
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
/// older one of, what it is in words, and a schedule's minute.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Fired {
    key: String,
    subject: String,
    what: String,
    slot: Option<i64>,
}

/// A key waiting for its job.
#[derive(Clone, Debug)]
struct Queued {
    key: String,
    what: String,
}

/// The job running now: started (detached) at `at`, its session up once
/// `runtime` is known.
#[derive(Clone, Debug)]
struct Current {
    key: String,
    what: String,
    seq: u32,
    at: i64,
    runtime: Option<(i64, String)>,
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
}

fn s(v: &Value, k: &str) -> String {
    v.get(k)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

impl State {
    fn apply(&mut self, e: &Value) {
        let key = s(e, "key");
        let at = e
            .get("at")
            .and_then(Value::as_str)
            .and_then(time::parse_iso)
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
                });
            }
            "superseded" | "skipped" => self.queue.retain(|q| q.key != key),
            "launching" => {
                let what = self
                    .queue
                    .iter()
                    .find(|q| q.key == key)
                    .map_or_else(|| s(e, "what"), |q| q.what.clone());
                self.queue.retain(|q| q.key != key);
                let seq = e
                    .get("seq")
                    .and_then(Value::as_u64)
                    .and_then(|n| u32::try_from(n).ok())
                    .unwrap_or(0);
                self.seq = self.seq.max(seq);
                self.current = Some(Current {
                    key,
                    what,
                    seq,
                    at,
                    runtime: None,
                });
            }
            "started" => {
                let rt = (
                    e.get("pid").and_then(Value::as_i64).unwrap_or(0),
                    s(e, "pid_start"),
                );
                if let Some(c) = self.current.as_mut() {
                    c.runtime = Some(rt.clone());
                }
                self.last = Some(rt);
                self.said = false;
            }
            "failed" | "done" | "ended" => {
                self.queue.retain(|q| q.key != key);
                if self.current.as_ref().is_some_and(|c| c.key == key) {
                    self.current = None;
                }
            }
            "said" => self.said = true,
            "live" => self.said = false,
            "unreadable" => self.unreadable = Some(s(e, "why")),
            "readable" => self.unreadable = None,
            _ => {}
        }
    }
}

/// A job's record, open and locked, and the state it says.
struct Record {
    file: fs::File,
    path: PathBuf,
    st: State,
    now: i64,
}

impl Record {
    fn open(path: PathBuf, now: i64) -> Result<Record, String> {
        let file =
            lock::open_append(&path).map_err(|e| format!("cannot open {}: {e}", path.display()))?;
        if !lock::lock_within(&file, LOCK_WAIT)
            .map_err(|e| format!("cannot lock {}: {e}", path.display()))?
        {
            return Err(format!(
                "another writer has held {} for {}s",
                path.display(),
                LOCK_WAIT.as_secs()
            ));
        }
        let text = fs::read_to_string(&path)
            .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
        let mut st = State::default();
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
    fn put(&mut self, name: &str, fields: Value) -> Result<(), String> {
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
    let mut rec = Record::open(dir.join(EVENTS), now)?;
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
                        Some((pid, start)) => {
                            match hands.task(&a.agent, &fp, &task(ws, product, job, &c)) {
                                Err(e) => format!(
                                    "its agent {} was started, but its job could not be mailed to it: {e}",
                                    a.agent
                                ),
                                Ok(()) => {
                                    rec.put(
                                        "started",
                                        json!({"key": c.key, "seq": c.seq, "pid": pid, "pid_start": start}),
                                    )?;
                                    said.push(format!(
                                        "{}: its agent {} is up in a fresh session, and mailed its job",
                                        c.key, a.agent
                                    ));
                                    return Ok(said);
                                }
                            }
                        }
                    },
                    Exit::Code(n) => {
                        failed(format!("cel agent start exited {n}{}", last_words(&ldir)))
                    }
                };
                rec.put("failed", json!({"key": c.key, "why": why}))?;
                said.push(format!("{} failed: {why}", c.key));
            }
            Some(rt) => {
                let ended = match hands.agent(&a, Some(rt)) {
                    AgentNow::Idle => match hands.read(&a.agent, &fp) {
                        Some(true) => {
                            rec.put("done", json!({"key": c.key}))?;
                            said.push(format!(
                                "{} is done: its agent read its job and is idle",
                                c.key
                            ));
                            None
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
                    rec.put("ended", json!({"key": c.key, "why": why}))?;
                    said.push(format!("{} ended before it was done: {why}", c.key));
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

/// In a job's round folder: its launch's folder.
const LAUNCH: &str = "launch";
const AT: &str = "at";

/// Starts the job of key `q` in a fresh session of its agent: recorded
/// first, so a crash between cannot start it twice unseen.
#[allow(clippy::too_many_arguments)]
fn launch(
    ws: &Path,
    rec: &mut Record,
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
    let fail = |rec: &mut Record, why: String| -> Result<Option<String>, String> {
        rec.put("failed", json!({"key": q.key, "why": why}))?;
        Ok(Some(format!("{} failed: {why}", q.key)))
    };
    if a.agent.len() > AGENT_NAME_MAX {
        return fail(rec, format!(
            "its agent would be named {}, longer than the {AGENT_NAME_MAX} characters an agent's name may have: give the job a shorter id",
            a.agent
        ));
    }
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

/// Its memory file, made when it has none; never written over.
fn memory(ws: &Path, product: &str, job: &Job) -> Result<(), String> {
    let d = job_dir(ws, product, &job.id);
    let f = d.join(MEMORY);
    if f.exists() {
        return Ok(());
    }
    let text = format!(
        "# Memory of {}\n\nKept across its jobs, each a fresh session. Keep it short.\n\n## Decisions\n\n## Conventions\n\n## Known flakes\n",
        agent_name(product, &job.id)
    );
    fs::create_dir_all(&d)
        .and_then(|()| fs::write(&f, text))
        .map_err(|e| format!("its memory file {} could not be made: {e}", f.display()))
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
            .map(|(pr, head)| Fired {
                key: format!("{pr}@{head}"),
                subject: pr.clone(),
                what: format!(
                    "a new head {} of {pr}",
                    head.chars().take(12).collect::<String>()
                ),
                slot: None,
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
                })
                .into_iter()
                .collect()
        }
    })
}

/// The job, as its agent is mailed it.
fn task(ws: &Path, product: &str, job: &Job, c: &Current) -> String {
    let mem = job_dir(ws, product, &job.id).join(MEMORY);
    format!(
        "Recurring job {id} of {product} ({key}): {what}.{about}\n\nThis is a fresh session for this job alone: no conversation of an earlier job carries over. Your memory file does: {mem}. Read it first, and before you finish keep it short and current - decisions, conventions, known flakes - so your next session starts from it. Do this job, then stop and wait: the next job starts a new session.",
        id = job.id,
        key = c.key,
        what = c.what,
        about = job
            .about
            .as_ref()
            .map(|t| format!(" Your job: {t}"))
            .unwrap_or_default(),
        mem = mem.display()
    )
}

/// What the product's agent is told, once, when a stopped agent's trigger
/// is skipped.
fn stopped_note(job: &Job, a: &JobAgent, q: &Queued, why: &str) -> String {
    format!(
        "{agent}, the agent of {product}'s recurring job {id}, was stopped by the owner ({why}), so its triggers are skipped and nothing starts it - the first was {key} ({what}). Each one skipped is in its record, .cel/recurring/{product}/{id}/events.jsonl. It stays stopped until the owner starts it again: cel agent start solo --product {product} --lane {lane} --session-backend rex",
        agent = a.agent,
        product = a.product,
        id = job.id,
        key = q.key,
        what = q.what,
        lane = a.lane
    )
}

fn plural(n: usize, what: &str) -> String {
    format!("{n} {what}{}", if n == 1 { "" } else { "s" })
}
