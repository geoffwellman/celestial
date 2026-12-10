//! A SHARED AGENT'S JOBS (docs/shared-agents.md "How a job runs"): one job
//! is one round of one run's step that a shared agent owns, for one
//! product, in a fresh session made for it alone.
//!
//! - EACH PRODUCT KEEPS ITS OWN RECORD of each shared agent,
//!   `<ws>/.cel/shared/<name>/<product>/events.jsonl` (recurring.rs's
//!   [`Record`], appended under its lock): its FIFO of `queued` jobs, and
//!   what became of each - `cancelled`, `launching` (with the job's `seq`),
//!   `started`, `failed`, `done`, `ended`. The run engine queues a job when
//!   a run reaches the step (and writes `step_queued` in the run), writes
//!   `started` once the job's session is up, and `done` or `ended` when the
//!   step ends ([`crate::steps`]); the box's dispatcher writes `launching`.
//! - THE BOX'S DISPATCHER ([`dispatch`], `cel shared tick`, each steward
//!   tick) chooses which job each agent launches next, from the records
//!   alone, under the agent's `dispatch.lock`: AMONG PRODUCTS WITH A JOB
//!   WAITING, THE ONE LAUNCHED LEAST RECENTLY GOES FIRST (never launched
//!   counts as oldest), a tie to the oldest waiting job ([`order`]); a
//!   product is (workspace, product). With P products waiting, a job waits
//!   behind at most P-1 launches of other products. One job of a product
//!   runs at a time - its memory file has one writer - and no more than the
//!   agent's `concurrency` at once, box-wide; each launch is admitted
//!   through the box's agent budget and memory floor first. A refusal, or
//!   the owner's stop, writes nothing to a product's record, keeps its
//!   turn, and is said once until its reason changes (the agent's box
//!   record, `${XDG_DATA_HOME:-~/.local/share}/cel/shared/<name>/events.jsonl`).
//!   A job's `seq` - its session is `<name>-j<seq>` - is the box's: one
//!   more than any the agent has launched.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

use cel_format::lock;
use cel_format::time;
use serde_json::{json, Value};

use crate::recurring::{peek, screen, Events, Record, Review, MEMORY, MEMORY_BEFORE};
use crate::run::{Position, Run};
use crate::shared::{Declared, SharedAgent, SharedKind};
use crate::steps::{Hands, LAUNCH_SECS};

/// A product's record of a shared agent, and the agent's box record.
pub const EVENTS: &str = "events.jsonl";
/// In a job's folder (`<seq>/`): its launch's folder.
pub const LAUNCH: &str = "launch";
/// In its launch's folder: when it was asked for.
const AT: &str = "at";
/// The agent's box folder's lock, held while it chooses and launches.
const DISPATCH_LOCK: &str = "dispatch.lock";
const LOCK_WAIT: Duration = Duration::from_secs(30);

/// `<ws>/.cel/shared/<name>/<product>/`: a product's record of agent
/// `name`, its memory file, and each job's folder.
pub fn product_dir(ws: &Path, name: &str, product: &str) -> PathBuf {
    ws.join(".cel").join("shared").join(name).join(product)
}

/// The product's memory of agent `name`, `<product_dir>/MEMORY.md`: the
/// one memory its jobs keep, above every job's folder, so it outlives each.
pub fn memory_file(ws: &Path, name: &str, product: &str) -> PathBuf {
    product_dir(ws, name, product).join(MEMORY)
}

/// Job `seq`'s folder in its product's: its launch, its session's folder
/// (`job`), what the memory file held as it started.
pub fn job_dir(ws: &Path, name: &str, product: &str, seq: u32) -> PathBuf {
    product_dir(ws, name, product).join(seq.to_string())
}

/// The agent's box folder, beside the box's shared agents file `file`
/// (`${XDG_DATA_HOME:-~/.local/share}/cel/shared/<name>/`): its dispatch
/// lock and its box record.
pub fn box_dir(file: &Path, name: &str) -> PathBuf {
    file.parent()
        .map_or_else(PathBuf::new, Path::to_path_buf)
        .join(name)
}

/// A job's session: `<name>-j<seq>`.
pub fn label(name: &str, seq: u32) -> String {
    format!("{name}-j{seq}")
}

/// The mailbox a job of `a` for `<repo>#<n>` reads and signs as: the PR's
/// review alias, or a QA agent's (`<repo>-pr-<n>-qa-<focus>`).
pub fn inbox(a: &SharedAgent, repo: &str, n: u64) -> String {
    match (a.kind, &a.focus) {
        (SharedKind::Qa, Some(f)) => cel_inbox::alias_norm(&format!("{repo}/pr-{n}-qa-{f}")),
        _ => cel_inbox::alias_norm(&format!("{repo}/pr-{n}-review")),
    }
}

/// Which job: round `round` of step `step` of run `run`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JobId {
    pub run: String,
    pub step: String,
    pub round: u32,
}

impl JobId {
    fn of(e: &Value) -> JobId {
        JobId {
            run: s(e, "run"),
            step: s(e, "step"),
            round: e
                .get("round")
                .and_then(Value::as_u64)
                .and_then(|n| u32::try_from(n).ok())
                .unwrap_or(0),
        }
    }

    fn json(&self) -> Value {
        json!({"run": self.run, "step": self.step, "round": self.round})
    }

    /// `review (round 2) of run <id>`.
    pub fn said(&self) -> String {
        format!("{} (round {}) of run {}", self.step, self.round, self.run)
    }
}

/// What became of a job, as its product's record says.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Now {
    /// Waiting for the dispatcher.
    Queued,
    /// Never to be launched: its run left the step (why).
    Cancelled(String),
    /// The dispatcher started its launch (at), as job `seq`.
    Launching { seq: u32, at: i64 },
    /// Its session is up: its runtime (pid, start) reads `inbox`.
    Started {
        seq: u32,
        at: i64,
        pid: i64,
        start: String,
    },
    /// It could not be launched or started (why).
    Failed { seq: Option<u32>, why: String },
    /// Its step returned.
    Done { seq: u32 },
    /// Its step failed, timed out or was ended, or its run left it (why).
    Ended { seq: u32, why: String },
}

/// One job of a product's record.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Job {
    pub id: JobId,
    /// `<repo>#<n>`, and the head it judges.
    pub pr: String,
    pub head: String,
    /// The mailbox its session reads and signs as: the PR's review alias,
    /// or its QA agent's.
    pub inbox: String,
    pub queued_at: i64,
    pub now: Now,
}

impl Job {
    /// `<repo>#<n>@<head>`, as `cel agent start reviewer --shared` reads it.
    pub fn key(&self) -> String {
        format!("{}@{}", self.pr, self.head)
    }

    /// Its job number, once it was launched.
    pub fn seq(&self) -> Option<u32> {
        match &self.now {
            Now::Launching { seq, .. }
            | Now::Started { seq, .. }
            | Now::Done { seq }
            | Now::Ended { seq, .. } => Some(*seq),
            Now::Failed { seq, .. } => *seq,
            Now::Queued | Now::Cancelled(_) => None,
        }
    }

    /// Launched and not ended: it holds one of its agent's places.
    pub fn live(&self) -> bool {
        matches!(self.now, Now::Launching { .. } | Now::Started { .. })
    }

    /// When the dispatcher launched it.
    fn launched_at(&self) -> Option<i64> {
        match &self.now {
            Now::Launching { at, .. } | Now::Started { at, .. } => Some(*at),
            _ => None,
        }
    }
}

/// A verdict a job's PR was given, kept for that PR's next jobs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Judged {
    pub pr: String,
    pub verdict: String,
    pub head: String,
    pub note: String,
}

/// A job that has ended, for `cel shared list`'s recent jobs: how
/// (`done`, `ended`, `failed`, `cancelled`), why, the verdict its PR was
/// given while it ran, when it was launched and when it ended.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Ended {
    pub id: JobId,
    pub pr: String,
    pub head: String,
    pub seq: Option<u32>,
    pub outcome: String,
    pub why: Option<String>,
    pub verdict: Option<String>,
    pub launched: Option<i64>,
    pub at: i64,
}

/// A product's record of a shared agent, as its events say.
#[derive(Clone, Debug, Default)]
pub struct Jobs {
    /// Every job, in the order it was queued.
    pub jobs: Vec<Job>,
    /// When the dispatcher last launched one of its jobs.
    pub last_launch: Option<i64>,
    pub max_seq: u32,
    /// Each verdict its jobs' PRs were given, oldest first.
    pub judged: Vec<Judged>,
    /// The seq of the last job that ended with the memory file not
    /// screened: the next launch drops every line it added first.
    unscreened: Option<u32>,
    /// The owner's stop (its time) the product's agent was last told of.
    pub told: Option<String>,
    /// Each job that has ended, in the order it ended.
    pub ended: Vec<Ended>,
}

fn s(v: &Value, k: &str) -> String {
    v.get(k)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

fn seq_of(e: &Value) -> Option<u32> {
    e.get("seq")
        .and_then(Value::as_u64)
        .and_then(|n| u32::try_from(n).ok())
}

fn at_of(e: &Value) -> i64 {
    e.get("at")
        .and_then(Value::as_str)
        .and_then(time::parse_iso)
        .unwrap_or(0)
}

impl Events for Jobs {
    fn apply(&mut self, e: &Value) {
        let id = JobId::of(e);
        let at = at_of(e);
        let seq = seq_of(e);
        let event = e.get("event").and_then(Value::as_str).unwrap_or_default();
        if event == "queued" {
            if self.job(&id).is_none() {
                self.jobs.push(Job {
                    id,
                    pr: s(e, "pr"),
                    head: s(e, "head"),
                    inbox: s(e, "inbox"),
                    queued_at: at,
                    now: Now::Queued,
                });
            }
            return;
        }
        if event == "screened" {
            self.unscreened = None;
            return;
        }
        if event == "told" {
            self.told = Some(s(e, "stopped"));
            return;
        }
        if let Some(n) = seq {
            self.max_seq = self.max_seq.max(n);
        }
        let unscreened = e.get("screened").is_none();
        let Some(j) = self.jobs.iter_mut().find(|j| j.id == id) else {
            return;
        };
        let was = j.seq();
        let launched = j.launched_at();
        match event {
            "cancelled" => j.now = Now::Cancelled(s(e, "why")),
            "launching" => {
                j.now = Now::Launching {
                    seq: seq.unwrap_or(0),
                    at,
                };
                self.last_launch = Some(self.last_launch.map_or(at, |l| l.max(at)));
            }
            "started" => {
                j.now = Now::Started {
                    seq: seq.or(was).unwrap_or(0),
                    at: j.launched_at().unwrap_or(at),
                    pid: e.get("pid").and_then(Value::as_i64).unwrap_or(0),
                    start: s(e, "pid_start"),
                }
            }
            "failed" | "done" | "ended" => {
                let n = seq.or(was);
                j.now = match (event, n) {
                    ("done", Some(n)) => Now::Done { seq: n },
                    ("ended", Some(n)) => Now::Ended {
                        seq: n,
                        why: s(e, "why"),
                    },
                    _ => Now::Failed {
                        seq: n,
                        why: s(e, "why"),
                    },
                };
                if let (Some(n), true) = (n, unscreened) {
                    self.unscreened = Some(n);
                }
                if let Some(v) = e.get("verdict").and_then(Value::as_str) {
                    let pr = j.pr.clone();
                    self.judged.push(Judged {
                        pr,
                        verdict: v.to_string(),
                        head: s(e, "head"),
                        note: s(e, "note"),
                    });
                }
            }
            _ => {}
        }
        if matches!(event, "cancelled" | "failed" | "done" | "ended") {
            self.ended.push(Ended {
                id: j.id.clone(),
                pr: j.pr.clone(),
                head: j.head.clone(),
                seq: j.seq(),
                outcome: event.to_string(),
                why: e
                    .get("why")
                    .and_then(Value::as_str)
                    .filter(|w| !w.is_empty())
                    .map(String::from),
                verdict: e.get("verdict").and_then(Value::as_str).map(String::from),
                launched,
                at,
            });
        }
    }
}

impl Jobs {
    pub fn job(&self, id: &JobId) -> Option<&Job> {
        self.jobs.iter().find(|j| &j.id == id)
    }

    /// Its job that is launched and not ended, if any.
    pub fn live(&self) -> Option<&Job> {
        self.jobs.iter().find(|j| j.live())
    }

    /// Its waiting jobs, oldest first.
    pub fn waiting(&self) -> impl Iterator<Item = &Job> {
        self.jobs.iter().filter(|j| j.now == Now::Queued)
    }
}

/// The owner's stop of a shared agent, as its box record says: when, and
/// the note he gave.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Stop {
    pub at: String,
    pub note: Option<String>,
}

impl Stop {
    /// `at <time> ("<note>")`.
    fn when(&self) -> String {
        match &self.note {
            Some(n) => format!("at {} (\"{n}\")", self.at),
            None => format!("at {}", self.at),
        }
    }

    /// `shared:<name> was stopped by the owner at <time> ("<note>")`: what
    /// a running job's step fails with.
    pub fn said(&self, name: &str) -> String {
        format!("shared:{name} was stopped by the owner {}", self.when())
    }

    /// What a step queued for agent `name` says it waits for.
    pub fn waiting(&self, name: &str) -> String {
        format!(
            "waiting for shared:{name}, which the owner stopped {}: it takes no job from any product until he starts it again (cel shared start {name})",
            self.when()
        )
    }
}

/// An agent's box record, as its events say: the owner's stop (`cel shared
/// stop` and `start` write it), the dispatcher's launches, and the reason
/// it launches nothing, said once.
#[derive(Clone, Debug, Default)]
pub struct BoxRecord {
    /// The owner's stop, while it is stopped.
    pub stop: Option<Stop>,
    /// Why it launches nothing now, as last said.
    pub held: Option<String>,
    pub max_seq: u32,
}

impl Events for BoxRecord {
    fn apply(&mut self, e: &Value) {
        match e.get("event").and_then(Value::as_str).unwrap_or_default() {
            "stopped" => {
                self.stop = Some(Stop {
                    at: s(e, "at"),
                    note: e
                        .get("note")
                        .and_then(Value::as_str)
                        .filter(|n| !n.is_empty())
                        .map(String::from),
                });
            }
            // what held it is said again, once, if it still holds
            "started" => {
                self.stop = None;
                self.held = None;
            }
            "held" => self.held = Some(s(e, "why")),
            "admitted" => self.held = None,
            "launched" => {
                if let Some(n) = seq_of(e) {
                    self.max_seq = self.max_seq.max(n);
                }
            }
            _ => {}
        }
    }
}

/// The owner's stop of agent `name` (declared in `file`), while it is
/// stopped: none when it is not, or its box record cannot be read.
pub fn stopped(file: &Path, name: &str) -> Option<Stop> {
    peek::<BoxRecord>(&box_dir(file, name).join(EVENTS))
        .ok()?
        .stop
}

/// THE OWNER STOPS AGENT `name` (declared in `file`): `stopped` - by the
/// owner, when, his `note` - in its box record, under its lock. From then
/// the dispatcher launches nothing of it for any product, and each run's
/// next pass ends its running job and tells its product's agent, once
/// ([`crate::steps`]). An agent stopped already is left as it is. What it
/// did, in a line.
pub fn stop(file: &Path, name: &str, note: Option<&str>, now: i64) -> Result<String, String> {
    let mut b: Record<BoxRecord> = Record::open(box_dir(file, name).join(EVENTS), now)?;
    if let Some(s) = &b.st.stop {
        return Ok(format!(
            "{} - it is stopped already: nothing written",
            s.said(name)
        ));
    }
    let mut ev = json!({"by": "owner"});
    if let Some(n) = note.filter(|n| !n.is_empty()) {
        ev["note"] = n.into();
    }
    b.put("stopped", ev)?;
    Ok(format!(
        "stopped shared:{name}: it takes no job from any product until you start it again (cel shared start {name}) - its running jobs are ended on their runs' next pass, each step failing to its run's card, and its queued jobs wait"
    ))
}

/// THE OWNER STARTS AGENT `name` AGAIN: `started` (by the owner) in its box
/// record, under its lock; the dispatcher's next pass launches its waiting
/// jobs, the product served least recently first. One not stopped is left
/// as it is. What it did, in a line.
pub fn start(file: &Path, name: &str, now: i64) -> Result<String, String> {
    let mut b: Record<BoxRecord> = Record::open(box_dir(file, name).join(EVENTS), now)?;
    let Some(s) = b.st.stop.clone() else {
        return Ok(format!(
            "shared:{name} is not stopped: it takes jobs - nothing written"
        ));
    };
    b.put("started", json!({"by": "owner"}))?;
    Ok(format!(
        "started shared:{name} again (stopped since {}): the dispatcher's next pass launches its waiting jobs, the product served least recently first",
        s.at
    ))
}

/// WHAT A PRODUCT'S AGENT IS TOLD, ONCE, of the owner's stop of agent
/// `name`, through its open record `rec`: by mail from the steward, and
/// `told` written so that the same stop is not told again - each later
/// pass of each of its runs says nothing. One the mail could not reach is
/// told next time. What was said.
pub(crate) fn tell(
    rec: &mut Record<Jobs>,
    name: &str,
    product: &str,
    stop: &Stop,
    hands: &mut dyn Hands,
) -> Vec<String> {
    if rec.st.told.as_deref() == Some(stop.at.as_str()) {
        return Vec::new();
    }
    let to = format!("{product}-orch");
    let text = format!(
        "shared:{name}, a shared agent of this box, was stopped by the owner {}: it takes no job from any product until he starts it again (cel shared start {name}). {product}'s steps it owns wait for it: a job of it still queued stays queued, and one that was running is ended - its step fails to its run's card. Each is in {product}'s record of it, .cel/shared/{name}/{product}/events.jsonl.",
        stop.when()
    );
    if let Err(e) = hands.mail(&to, &text) {
        return vec![format!(
            "could not tell {to} that shared:{name} is stopped: {e} - told next time"
        )];
    }
    match rec.put("told", json!({ "stopped": stop.at })) {
        Ok(()) => vec![format!(
            "told {to}, once, that the owner stopped shared:{name}"
        )],
        Err(e) => vec![format!(
            "told {to} that shared:{name} is stopped, but that could not be written ({e}): it may be told again"
        )],
    }
}

/// A product's record of agent `name`, open and locked.
pub(crate) fn open(ws: &Path, name: &str, product: &str, now: i64) -> Result<Record<Jobs>, String> {
    Record::open(product_dir(ws, name, product).join(EVENTS), now)
}

/// What a product's record of `name` says now, read without its lock.
pub fn read(ws: &Path, name: &str, product: &str) -> Result<Jobs, String> {
    peek(&product_dir(ws, name, product).join(EVENTS))
}

/// Queues job `id` of `pr` at `head` in its product's record, once: a job
/// the record holds already is left as it is.
pub(crate) fn queue(
    rec: &mut Record<Jobs>,
    id: &JobId,
    pr: &str,
    head: &str,
    inbox: &str,
) -> Result<(), String> {
    if rec.st.job(id).is_some() {
        return Ok(());
    }
    let mut ev = id.json();
    ev["pr"] = pr.into();
    ev["head"] = head.into();
    ev["inbox"] = inbox.into();
    rec.put("queued", ev)
}

/// THE MEMORY FILE HOLDS NO PR'S TEXT: when job `j` of `name` for
/// `product` ends, however it ends, each line it added to the product's
/// memory file that copies a line of its PR's text - its diff, the
/// findings its alias (the PR's review or QA alias) mailed, its verdict's
/// note - is taken out
/// (recurring.rs's screen; with no text, every line it added). `ev` says
/// how many went (`screened`) once the screen is done, and gets the PR's
/// verdict when one was recorded since the job started. What it said.
pub(crate) fn screen_job(
    ws: &Path,
    name: &str,
    product: &str,
    j: &Job,
    hands: &mut dyn Hands,
    ev: &mut Value,
) -> Vec<String> {
    let Some(seq) = j.seq() else {
        return Vec::new();
    };
    let since = match &j.now {
        Now::Launching { at, .. } | Now::Started { at, .. } => *at,
        _ => j.queued_at,
    };
    let mem = memory_file(ws, name, product);
    let before = job_dir(ws, name, product, seq).join(MEMORY_BEFORE);
    let mut said = Vec::new();
    let r = Review::of(&j.key()).ok_or_else(|| format!("{} is not a PR's head", j.key()));
    let text = match r.and_then(|r| hands.job_reviewed(&r, &j.inbox, since)) {
        Ok(mut rv) => {
            if let Some(v) = rv.verdict.take() {
                ev["verdict"] = v.into();
                ev["head"] = rv.head.take().unwrap_or_default().into();
                ev["note"] = rv.note.clone().into();
            }
            let mut t = std::mem::take(&mut rv.text);
            t.push(rv.note);
            Ok(t)
        }
        Err(e) => Err(e),
    };
    match screen(&mem, &before, text.as_ref().ok().map(Vec::as_slice)) {
        Ok(n) => {
            ev["screened"] = n.into();
            match &text {
                Ok(_) if n > 0 => said.push(format!(
                    "took {n} line{} out of {product}'s memory of shared:{name}: {} copied {}'s text, which no other job may read",
                    if n == 1 { "" } else { "s" },
                    if n == 1 { "it" } else { "they" },
                    j.key()
                )),
                Ok(_) => {}
                Err(e) => said.push(format!(
                    "its PR's text could not be read ({e}), so the {n} line{} its job added to {product}'s memory of shared:{name} {} taken out",
                    if n == 1 { "" } else { "s" },
                    if n == 1 { "was" } else { "were" }
                )),
            }
        }
        Err(e) => said.push(format!(
            "{product}'s memory of shared:{name} could not be screened ({e}): its next job drops every line this one added"
        )),
    }
    said
}

/// A JOB THAT ENDS FOR ITS RUN - its step returned (`done`), or failed,
/// timed out or was ended, or its run left it (`ended`, why) - is written
/// so in its product's record, its memory file screened ([`screen_job`]).
/// A job its record has ended already is left as it is. What was said.
pub(crate) fn finish(
    ws: &Path,
    name: &str,
    product: &str,
    id: &JobId,
    ended: Result<(), &str>,
    hands: &mut dyn Hands,
    now: i64,
) -> Result<Vec<String>, String> {
    let mut rec = open(ws, name, product, now)?;
    let Some(j) = rec.st.job(id).cloned() else {
        return Ok(Vec::new());
    };
    if !j.live() {
        return Ok(Vec::new());
    }
    let mut ev = id.json();
    ev["key"] = j.key().into();
    ev["seq"] = j.seq().unwrap_or(0).into();
    if let Err(why) = ended {
        ev["why"] = why.into();
    }
    let said = screen_job(ws, name, product, &j, hands, &mut ev);
    rec.put(if ended.is_ok() { "done" } else { "ended" }, ev)?;
    Ok(said)
}

/// A shared job's session, to start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JobLaunch {
    /// The product's workspace, which it starts in.
    pub ws: PathBuf,
    pub product: String,
    /// The shared agent's name, and a QA agent's focus.
    pub name: String,
    pub focus: Option<String>,
    pub repo: String,
    pub pr: u64,
    pub seq: u32,
    /// Where its launch writes its pid, output and exit code.
    pub dir: PathBuf,
    /// A name for its launch alone (its user unit's).
    pub unit: String,
}

/// What the dispatcher does outside the records: the box's registered
/// workspaces, the box's agent budget, a job's launch - through cel's own
/// commands ([`crate::hands::BoxHost`]), or a test's.
pub trait Dispatch {
    /// Every registered workspace: its name and folder.
    fn workspaces(&mut self) -> Result<Vec<(String, PathBuf)>, String>;
    /// May one more job session start now: the box's agent budget (a
    /// reviewer) and its memory floor. Why not, when not.
    fn admit(&mut self) -> Result<(), String>;
    /// Starts a job's session, detached from the tick (`cel agent start
    /// reviewer --shared` in its workspace): its pid, its output and its
    /// exit code go into `l.dir`, and it is stopped at [`LAUNCH_SECS`].
    fn launch(&mut self, l: &JobLaunch) -> Result<(), String>;
    /// Makes the product's memory of agent `name` in the workspace `ws`
    /// (`<ws>/.cel/shared/<name>/<product>/MEMORY.md`) when it has none -
    /// the launch's own template (lib/run.sh `_run_shared_memory`) - and
    /// never writes over one.
    fn memory(&mut self, ws: &Path, name: &str, product: &str) -> Result<(), String>;
    /// What is left of the dispatcher's time in this tick: none once it is
    /// spent, when nothing more launches - and no lock is waited for
    /// longer than this.
    fn left(&mut self) -> Duration;
}

/// One product's record of an agent, as the dispatcher reads it.
#[derive(Clone, Debug)]
pub struct Product {
    pub ws: String,
    pub dir: PathBuf,
    pub product: String,
    pub jobs: Jobs,
}

/// Every product's record of agent `name` in the workspaces `wss`
/// (name, folder), in their order, products by name. A record, or a
/// workspace's folder of them, that cannot be read is said, and left out.
pub fn products(name: &str, wss: &[(String, PathBuf)], said: &mut Vec<String>) -> Vec<Product> {
    let mut out = Vec::new();
    for (ws, dir) in wss {
        let root = dir.join(".cel").join("shared").join(name);
        let entries = match fs::read_dir(&root) {
            Ok(d) => d,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => {
                said.push(format!(
                    "{ws}'s records of shared:{name} could not be read, so its jobs wait: cannot read {}: {e}",
                    root.display()
                ));
                continue;
            }
        };
        let mut names: Vec<String> = entries
            .flatten()
            .filter(|e| e.path().join(EVENTS).is_file())
            .filter_map(|e| e.file_name().into_string().ok())
            .collect();
        names.sort();
        for product in names {
            match read(dir, name, &product) {
                Ok(jobs) => out.push(Product {
                    ws: ws.clone(),
                    dir: dir.clone(),
                    product,
                    jobs,
                }),
                Err(e) => said.push(format!(
                    "{ws}'s record of {product} could not be read, so its jobs wait: {e}"
                )),
            }
        }
    }
    out
}

/// THE ORDER JOBS LAUNCH IN, as the dispatcher would launch them one by
/// one: among products with a job waiting, the one launched least recently
/// first (never launched is oldest), a tie to the oldest waiting job; once
/// a product launches it goes behind every other. Each entry: (index into
/// `ps`, the job).
pub fn order(ps: &[Product]) -> Vec<(usize, JobId)> {
    // (last launch, its waiting jobs) per product; a launch puts it last
    let mut q: Vec<(Option<i64>, usize, Vec<&Job>)> = ps
        .iter()
        .enumerate()
        .map(|(i, p)| {
            (
                p.jobs.last_launch,
                i,
                p.jobs.waiting().collect::<Vec<&Job>>(),
            )
        })
        .filter(|(_, _, w)| !w.is_empty())
        .collect();
    let mut out = Vec::new();
    let mut tick = q.iter().filter_map(|(l, _, _)| *l).max().unwrap_or(0);
    loop {
        q.retain(|(_, _, w)| !w.is_empty());
        let Some(n) = (0..q.len()).min_by_key(|&n| {
            let (last, i, w) = &q[n];
            (*last, w[0].queued_at, *i)
        }) else {
            break;
        };
        let (_, i, w) = &mut q[n];
        out.push((*i, w.remove(0).id.clone()));
        tick += 1;
        q[n].0 = Some(tick);
    }
    out
}

/// Each agent the dispatcher passed over: what it did, or why it could not
/// be passed over.
pub type Passed = Vec<(String, Result<Vec<String>, String>)>;

/// THE BOX'S DISPATCHER, ONE PASS FOR EVERY DECLARED AGENT ([`dispatch`]),
/// within its time in the tick: once that is spent, the agents it has not
/// reached are passed over next tick, said once. Each: (agent, what it
/// did, or why it could not be passed over).
pub fn tick(d: &Declared, hands: &mut dyn Dispatch, now: i64) -> Result<Passed, String> {
    let agents = d.agents.as_ref().map_err(|why| {
        format!(
            "the box's shared agents file ({}) {why} - see cel shared validate: no job is launched",
            d.file.display()
        )
    })?;
    let mut out = Vec::new();
    if agents.is_empty() {
        return Ok(out);
    }
    let wss = hands.workspaces()?;
    for (n, a) in agents.iter().enumerate() {
        if hands.left().is_zero() {
            let rest: Vec<String> = agents[n..]
                .iter()
                .map(|a| format!("shared:{}", a.name))
                .collect();
            out.push((
                a.name.clone(),
                Ok(vec![format!(
                    "the dispatcher's time in this tick was spent before it reached {}: passed over next tick",
                    rest.join(", ")
                )]),
            ));
            break;
        }
        out.push((a.name.clone(), dispatch(a, &d.file, &wss, hands, now)));
    }
    Ok(out)
}

/// Said once: why `a` launches nothing now, in its box record - said
/// again only when the reason changes.
fn hold(b: &mut Record<BoxRecord>, why: &str, said: &mut Vec<String>) -> Result<(), String> {
    if b.st.held.as_deref() != Some(why) {
        b.put("held", json!({"why": why}))?;
        said.push(format!("launches no job now: {why}"));
    }
    Ok(())
}

/// One pass of the dispatcher for agent `a` (declared in `file`) over the
/// workspaces `wss`, under its `dispatch.lock`: each job it launches, while
/// it has places (its `concurrency`, one job of a product at a time) and the
/// box admits one. What it did, one line each.
pub fn dispatch(
    a: &SharedAgent,
    file: &Path,
    wss: &[(String, PathBuf)],
    hands: &mut dyn Dispatch,
    now: i64,
) -> Result<Vec<String>, String> {
    let bd = box_dir(file, &a.name);
    fs::create_dir_all(&bd).map_err(|e| format!("cannot make {}: {e}", bd.display()))?;
    let lf = bd.join(DISPATCH_LOCK);
    let held = lock::open_append(&lf).map_err(|e| format!("cannot open {}: {e}", lf.display()))?;
    // never waited for past the tick's time
    let wait = LOCK_WAIT.min(hands.left());
    if !lock::lock_within(&held, wait).map_err(|e| format!("cannot lock {}: {e}", lf.display()))? {
        if wait < LOCK_WAIT {
            return Ok(vec![format!(
                "its time in this tick ran out waiting for {}, which another dispatcher holds: it goes on next tick",
                lf.display()
            )]);
        }
        return Err(format!(
            "another dispatcher has held {} for {}s",
            lf.display(),
            LOCK_WAIT.as_secs()
        ));
    }
    let mut b: Record<BoxRecord> =
        Record::open_within(bd.join(EVENTS), now, LOCK_WAIT.min(hands.left()))?;
    let mut said = Vec::new();
    if let Some(s) = b.st.stop.clone() {
        hold(
            &mut b,
            &format!(
                "the owner stopped it {}: it takes no job from any product until he starts it again",
                s.when()
            ),
            &mut said,
        )?;
        return Ok(said);
    }
    let mut ps = products(&a.name, wss, &mut said);
    let mut seq = ps
        .iter()
        .map(|p| p.jobs.max_seq)
        .fold(b.st.max_seq, u32::max);
    let mut live = ps.iter().filter(|p| p.jobs.live().is_some()).count();
    // products passed over this pass: the chosen job was no longer waiting
    let mut skip: Vec<usize> = Vec::new();
    while live < a.concurrency as usize {
        let next = order(&ps)
            .into_iter()
            .find(|(i, _)| ps[*i].jobs.live().is_none() && !skip.contains(i));
        let Some((i, id)) = next else {
            break;
        };
        if hands.left().is_zero() {
            said.push("its time in this tick is spent: it goes on next tick".into());
            break;
        }
        if let Err(why) = hands.admit() {
            hold(&mut b, &why, &mut said)?;
            break;
        }
        let p = ps[i].clone();
        let (who, ws) = (format!("{}'s {}", p.ws, p.product), p.dir.clone());
        // the job is read again, under its record's lock: still waiting,
        // and its run still waiting for it
        let mut rec: Record<Jobs> = Record::open_within(
            product_dir(&ws, &a.name, &p.product).join(EVENTS),
            now,
            LOCK_WAIT.min(hands.left()),
        )?;
        let still = rec
            .st
            .job(&id)
            .filter(|j| j.now == Now::Queued && rec.st.live().is_none())
            .cloned();
        let Some(j) = still else {
            ps[i].jobs = rec.st.clone();
            skip.push(i);
            continue;
        };
        if let Some(why) = run_left(&ws, &p.product, &id) {
            let mut ev = id.json();
            ev["why"] = why.clone().into();
            rec.put("cancelled", ev)?;
            said.push(format!(
                "{who}: cancelled {} ({}): {why} - it is never launched",
                id.said(),
                j.key()
            ));
            ps[i].jobs = rec.st.clone();
            continue;
        }
        // a job before it that ended with the memory file unscreened has
        // every line it added taken out first
        if let Some(prev) = rec.st.unscreened {
            let mem = memory_file(&ws, &a.name, &p.product);
            let pb = job_dir(&ws, &a.name, &p.product, prev).join(MEMORY_BEFORE);
            if pb.exists() {
                match screen(&mem, &pb, None) {
                    Ok(n) => rec.put("screened", json!({"seq": prev, "screened": n}))?,
                    Err(e) => {
                        said.push(format!("{who}: its memory file was left unscreened by job {prev}, and cannot be screened now ({e}): nothing launches for it"));
                        skip.push(i);
                        continue;
                    }
                }
            }
        }
        let Some(r) = Review::of(&j.key()) else {
            let mut ev = id.json();
            ev["why"] = format!(
                "{} is not a PR's head, which a shared agent's job takes",
                j.key()
            )
            .into();
            rec.put("failed", ev)?;
            ps[i].jobs = rec.st.clone();
            continue;
        };
        seq += 1;
        let jd = job_dir(&ws, &a.name, &p.product, seq);
        let ldir = jd.join(LAUNCH);
        let _ = fs::remove_dir_all(&ldir);
        fs::create_dir_all(&ldir)
            .and_then(|()| fs::write(ldir.join(AT), now.to_string()))
            .map_err(|e| format!("cannot make {}: {e}", ldir.display()))?;
        // what the product's memory file holds as the job starts - made
        // first when it has none - is what the screen keeps when it ends
        let mem = memory_file(&ws, &a.name, &p.product);
        if let Err(e) = hands.memory(&ws, &a.name, &p.product).and_then(|()| {
            fs::copy(&mem, jd.join(MEMORY_BEFORE))
                .map(|_| ())
                .map_err(|e| format!("cannot keep what {} holds: {e}", mem.display()))
        }) {
            let mut ev = id.json();
            ev["why"] = format!("its memory of {}: {e}", p.product).into();
            rec.put("failed", ev)?;
            said.push(format!(
                "{who}: {} ({}) is not launched: its memory of {} could not be made ready: {e}",
                id.said(),
                j.key(),
                p.product
            ));
            ps[i].jobs = rec.st.clone();
            continue;
        }
        let mut ev = id.json();
        ev["key"] = j.key().into();
        ev["seq"] = seq.into();
        rec.put("launching", ev)?;
        b.put(
            "launched",
            json!({"seq": seq, "ws": p.ws, "product": p.product, "key": j.key()}),
        )?;
        let l = JobLaunch {
            ws: ws.clone(),
            product: p.product.clone(),
            name: a.name.clone(),
            focus: match a.kind {
                SharedKind::Qa => a.focus.clone(),
                SharedKind::Reviewer => None,
            },
            repo: r.repo.clone(),
            pr: r.pr,
            seq,
            dir: ldir,
            unit: unit(&p.ws, &a.name, seq, now),
        };
        if let Err(e) = hands.launch(&l) {
            let mut ev = id.json();
            ev["key"] = j.key().into();
            ev["seq"] = seq.into();
            ev["why"] = format!("its launch could not be started: {e}").into();
            rec.put("failed", ev)?;
            said.push(format!(
                "{who}: job {} ({}) could not be launched: {e}",
                label(&a.name, seq),
                j.key()
            ));
            ps[i].jobs = rec.st.clone();
            continue;
        }
        if b.st.held.is_some() {
            b.put("admitted", json!({}))?;
        }
        said.push(format!(
            "{who}: launched job {} for {} ({}, {}s at most to start)",
            label(&a.name, seq),
            id.said(),
            j.key(),
            LAUNCH_SECS
        ));
        ps[i].jobs = rec.st.clone();
        live += 1;
    }
    Ok(said)
}

/// Why job `id` of `product` in the workspace `ws` is no longer waited for
/// by its run: the run is gone or done, or it is no longer at that step
/// waiting for that round's job. None while it waits.
fn run_left(ws: &Path, product: &str, id: &JobId) -> Option<String> {
    let st = match Run::open(ws, product, &id.run).and_then(|r| r.state()) {
        Ok(st) => st,
        Err(e) => return Some(format!("its run cannot be read ({e})")),
    };
    match st.at {
        Position::Step(i)
            if st.pipeline.steps[i].id == id.step
                && st.steps[i].queued.is_some()
                && st.steps[i].rounds + 1 == id.round =>
        {
            None
        }
        Position::Done => Some("its run is done".into()),
        _ => Some(format!(
            "its run is no longer waiting for it at {} (round {}): it is {}",
            id.step,
            id.round,
            st.status()
        )),
    }
}

/// A job's launch's unit name, its own on this host.
fn unit(ws: &str, name: &str, seq: u32, now: i64) -> String {
    format!("cel-shared-{ws}-{name}-{seq}-{now}")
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

/// `1st`, `2nd`, `3rd`, `4th`, `11th`, `21st`.
pub fn nth(n: usize) -> String {
    let suffix = match (n % 10, n % 100) {
        (1, x) if x != 11 => "st",
        (2, x) if x != 12 => "nd",
        (3, x) if x != 13 => "rd",
        _ => "th",
    };
    format!("{n}{suffix}")
}

/// WHERE A QUEUED JOB STANDS: its place in the order the dispatcher would
/// launch every waiting job of agent `name` (declared in `file`) in
/// ([`order`]), of how many wait (the product's own workspace being the one
/// at `ws`), and, while the agent launches nothing, what it waits for: the
/// owner's stop ([`Stop::waiting`]), or why the dispatcher said it launches
/// no job now. None when the job is not waiting.
pub fn standing(
    name: &str,
    file: &Path,
    ws: &Path,
    product: &str,
    id: &JobId,
    hands: &mut dyn Dispatch,
) -> Option<(usize, usize, Option<String>)> {
    let wss = hands.workspaces().ok()?;
    let mut said = Vec::new();
    let ps = products(name, &wss, &mut said);
    let same = |d: &Path| fs::canonicalize(d).ok() == fs::canonicalize(ws).ok() || d == ws;
    let o = order(&ps);
    let place = o
        .iter()
        .position(|(i, j)| same(&ps[*i].dir) && ps[*i].product == product && j == id)?;
    let held = peek::<BoxRecord>(&box_dir(file, name).join(EVENTS))
        .ok()
        .and_then(|b| match b.stop {
            Some(s) => Some(s.waiting(name)),
            None => b
                .held
                .map(|h| format!("shared:{name} launches no job now: {h}")),
        });
    Some((place + 1, o.len(), held))
}

/// How many of an agent's ended jobs [`list`] gives, the latest first.
pub const RECENT: usize = 10;

/// WHAT EACH SHARED AGENT IS DOING, BOX-WIDE (`cel shared list`,
/// docs/shared-agents.md "Listing"), read only: each agent the box
/// declares in `d`, as declared; its `state` from its box record (`taking
/// jobs`, or `stopped by the owner at ...`); and from every registered
/// workspace's records of it - never a handover's text - its live `jobs`,
/// its `queue` by product, and its `recent` ended jobs ([`RECENT`], the
/// latest first). A workspace or record that cannot be read is named in
/// the agent's `unread`, and the rest is given. Err when the box's file is
/// not valid.
pub fn list(d: &Declared, hands: &mut dyn Dispatch) -> Result<Value, String> {
    let agents = d.agents.as_ref().map_err(|why| {
        format!(
            "the box's shared agents file ({}) {why} - see cel shared validate",
            d.file.display()
        )
    })?;
    let wss = if agents.is_empty() {
        Ok(Vec::new())
    } else {
        hands.workspaces()
    };
    let iso = |t: i64| Value::from(time::iso_local(t));
    let mut out = Vec::new();
    for a in agents {
        let mut unread = Vec::new();
        let ps = match &wss {
            Ok(w) => products(&a.name, w, &mut unread),
            Err(e) => {
                unread.push(e.clone());
                Vec::new()
            }
        };
        let (state, stopped) = match peek::<BoxRecord>(&box_dir(&d.file, &a.name).join(EVENTS)) {
            Ok(BoxRecord { stop: Some(s), .. }) => (
                format!("stopped by the owner {}", s.when()),
                json!({"at": s.at, "note": s.note}),
            ),
            Ok(_) => ("taking jobs".to_string(), Value::Null),
            Err(e) => {
                unread.push(format!("its box record could not be read: {e}"));
                (
                    "unknown: its box record could not be read".to_string(),
                    Value::Null,
                )
            }
        };
        let (mut jobs, mut queue, mut recent) = (Vec::new(), Vec::new(), Vec::new());
        for p in &ps {
            for j in &p.jobs.jobs {
                let (word, since) = match j.now {
                    Now::Launching { at, .. } => ("launching", at),
                    Now::Started { at, .. } => ("started", at),
                    _ => continue,
                };
                jobs.push(json!({"ws": p.ws, "product": p.product, "run": j.id.run,
                    "step": j.id.step, "round": j.id.round, "pr": j.pr, "head": j.head,
                    "job": j.seq().map(|n| label(&a.name, n)), "state": word, "since": iso(since)}));
            }
            let waiting: Vec<i64> = p.jobs.waiting().map(|j| j.queued_at).collect();
            if let Some(oldest) = waiting.iter().min() {
                queue.push(json!({"ws": p.ws, "product": p.product,
                    "waiting": waiting.len(), "oldest": iso(*oldest)}));
            }
            for e in &p.jobs.ended {
                recent.push((
                    e.at,
                    json!({"ws": p.ws, "product": p.product, "run": e.id.run, "step": e.id.step,
                        "round": e.id.round, "pr": e.pr, "head": e.head,
                        "job": e.seq.map(|n| label(&a.name, n)), "outcome": e.outcome,
                        "why": e.why, "verdict": e.verdict, "ended": iso(e.at),
                        "took_secs": e.launched.map(|l| e.at - l)}),
                ));
            }
        }
        recent.sort_by_key(|(at, _)| std::cmp::Reverse(*at));
        recent.truncate(RECENT);
        let mut v = a.to_json();
        v["state"] = state.into();
        v["stopped"] = stopped;
        v["jobs"] = jobs.into();
        v["queue"] = queue.into();
        v["recent"] = recent
            .into_iter()
            .map(|(_, v)| v)
            .collect::<Vec<_>>()
            .into();
        v["unread"] = unread.into();
        out.push(v);
    }
    Ok(json!({"file": d.file.display().to_string(), "agents": out}))
}
