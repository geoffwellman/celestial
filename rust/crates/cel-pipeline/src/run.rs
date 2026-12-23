//! RUN RECORDS (factory plan P5; docs/pipelines.md "Runs"): one record per
//! run of a product's pipeline, at `<ws>/.cel/runs/<product>/<id>/`.
//!
//! The record is one append-only log, `events.jsonl`: the run's creation (the
//! pipeline it runs, as it was when the run started, and the run's input),
//! then every step started, returned (with the typed fields it handed over),
//! failed or skipped, every verdict, every cost and every move. Nothing in it
//! is ever edited: the run's state - where it is, each step's state, rounds,
//! handover, verdicts and costs - is derived by reading the log from the top
//! ([`Run::state`]), so the log is the whole truth and its history stays.
//!
//! ONE LOCK PER RUN. A writer takes an exclusive `flock` on the run's
//! `events.jsonl` (a Rust holder and a shell `flock` exclude each other),
//! reads the log, decides what to write from the state it derives, checks
//! each event against that state in turn, appends them all in one write and
//! lets go ([`Run::update`]; [`Run::append`] is one event). Two writers on
//! one run take turns, so neither interleaves a write nor appends against a
//! state the other has moved on; writers on two runs never wait for each
//! other.
//!
//! A NEW RUN IS MADE UNDER ITS PRODUCT'S LOCK ([`Creating`]), one at a
//! time, so whoever holds that lock knows no run of the product appears
//! until it lets go: `cel pipeline adopt` looks for a PR's run under it
//! before it makes the PR one.
//!
//! The run engine ([`crate::engine`], run by the steward) moves runs by
//! their pipeline's rules and parks them at its limits through
//! [`Run::update`]; what a write checks here is what the engine may do.
//!
//! A HALTED RUN IS NOT WRITTEN TO. A run whose log has a problem - a line
//! that is not its next event - or that waits on the owner's card about one
//! (its `halt.json`, beside the log) refuses every append ([`RunError::Halted`]).

use std::collections::BTreeMap;
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use cel_format::{lock, time};
use serde_json::{Map, Value};

use crate::check::{check, Problem};
use crate::model::{
    cond, Decision, Field, Kind, Lifespan, Pipeline, Rule, Step, Target, Unmatched, SCOPE_DRIFT,
};
use crate::ty::{is_word, Ty, NAMED};

/// The least of its budget a run must have left for a step that runs in a
/// sandbox to start: a sandbox capped at nothing would have no cap at all,
/// and an agent's sandbox has no USD cap (its model use is capped by
/// requests and tokens), so this is what keeps one from starting on the
/// last cents.
pub const SPEND_FLOOR_USD: f64 = 0.5;

/// The log's file name, in the run's folder.
pub const EVENTS: &str = "events.jsonl";

/// The halt marker's file name, in the run's folder: the owner's card about
/// a record with problems ([`Halt`]).
pub const HALT: &str = "halt.json";

/// How long a writer waits for another writer on the same run, or for the
/// lock its product's new runs are made under.
const LOCK_WAIT: Duration = Duration::from_secs(30);

/// The lock a product's new runs are made under ([`Creating`]): an empty
/// file beside its runs' folders.
const CREATE_LOCK: &str = ".create.lock";

/// A workspace's run records: `<ws>/.cel/runs/`.
pub fn runs_dir(ws: &Path) -> PathBuf {
    ws.join(".cel/runs")
}

/// A run id: `<yymmdd>-<hhmmss>-<4 hex>`, from the local clock when the run
/// was created, so ids sort by time.
pub fn is_run_id(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 18
        && b[6] == b'-'
        && b[13] == b'-'
        && b[..6].iter().chain(&b[7..13]).all(u8::is_ascii_digit)
        && b[14..]
            .iter()
            .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(c))
}

#[derive(Debug)]
pub enum RunError {
    /// The pipeline the run was to follow is not valid. Nothing was written.
    Pipeline(Vec<Problem>),
    /// The start or the event does not fit the run, and why. Nothing was
    /// written.
    Refused(String),
    /// There is no such run, or its record cannot be read, and why.
    Unreadable(String),
    /// Another writer held the run's lock, or the lock its product's new
    /// runs are made under, for the whole wait.
    Busy(String),
    /// The run is halted: its record has problems, or it waits on the
    /// owner's card about them. Nothing was written.
    Halted(String),
    Io(String),
}

impl fmt::Display for RunError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            RunError::Pipeline(ps) => {
                let ps: Vec<String> = ps.iter().map(ToString::to_string).collect();
                write!(f, "the pipeline is not valid: {}", ps.join("; "))
            }
            RunError::Refused(s)
            | RunError::Unreadable(s)
            | RunError::Busy(s)
            | RunError::Halted(s)
            | RunError::Io(s) => f.write_str(s),
        }
    }
}

impl std::error::Error for RunError {}

fn io_err(what: &str, path: &Path, e: &io::Error) -> RunError {
    RunError::Io(format!("cannot {what} {}: {e}", path.display()))
}

/// What a writer appends to a run. The log holds each as one line, its
/// `event` field naming it: `step_queued`, `step_started`, `step_returned`,
/// `step_failed`, `step_skipped`, `verdict`, `cost`, `moved`, `decided` and
/// `card`.
#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    /// The step the run is at, owned by a shared agent (`agent`,
    /// `shared:<name>`), waits for that agent's job: queued in its
    /// product's record of the agent, for the box's dispatcher to launch.
    /// The job reads and signs as `inbox`, the PR's review (or QA) alias.
    /// Written only by the run engine, before the round's `step_started`.
    Queued {
        step: String,
        agent: String,
        inbox: String,
    },
    /// The step the run is at starts a round - from its product's image,
    /// when it starts from one.
    Started {
        step: String,
        image: Option<StepImage>,
    },
    /// The running step ended and handed over every field it returns, each
    /// of its declared type.
    Returned {
        step: String,
        handover: Map<String, Value>,
    },
    /// The running step ended without returning its fields (the pipeline's
    /// `unmatched` says where the run goes next).
    Failed { step: String, reason: String },
    /// The step the run is at does not run (its `when` paths were not
    /// touched).
    Skipped { step: String, reason: String },
    /// A verdict on a step's work: a review's, QA's, the checkpoint's call.
    /// A review's may say how far the change has drifted from its handover
    /// (`scope_drift`, one of [`crate::model::DRIFTS`]).
    Verdict {
        step: String,
        verdict: String,
        head: Option<String>,
        note: Option<String>,
        scope_drift: Option<String>,
    },
    /// Money spent, in US dollars: by a step, or by the run as a whole.
    Cost {
        step: Option<String>,
        usd: f64,
        note: Option<String>,
    },
    /// The run moves: to a step (by its id), `ask` (waits on the owner's
    /// decision card), `park` (parked with the product agent) or `done`.
    ///
    /// From a step that returned, `rule` is the index of the first of its
    /// `next` rules that holds for what it returned, `cond` that rule's `if`
    /// as the pipeline says it (a move by a rule names it), and the run goes
    /// where that rule says - unless it is a back-edge whose limit is used
    /// up. With none that holds, the run goes on to the next step in file
    /// order (or `done` after the last), with no `rule`. From a skipped
    /// step, it goes on to the next step the same way. From a failed step,
    /// it goes to the step's `unmatched` (`park` or `ask`), with no `rule`.
    /// A move to a step is refused while the run is at its budget or its
    /// active-time cap. Apart from those, the engine may move the run from a
    /// step that is not running to `ask` or `park` for its own reason, said
    /// in `reason`, with no `rule`; when that reason is a reached limit,
    /// `limit` names it as the pipeline file does (`limits.budget_usd`,
    /// `steps.implement.max_rounds`, ...) and `then` says where the run was
    /// going, and the move goes to `ask`.
    ///
    /// From `ask` or `park` the run moves only where the owner's decision
    /// taken since it got there ([`Event::Decided`]) sends it.
    Moved {
        to: String,
        rule: Option<usize>,
        cond: Option<String>,
        reason: Option<String>,
        limit: Option<String>,
        then: Option<String>,
    },
    /// The owner's answer on the card a run waits on at `ask`: where it
    /// goes next, a step (by its id) or `done`. Written by `owner`, and
    /// only by the run engine, from his answer: it names the card it
    /// answers (the one the run waits on) and how he gave it (`via`, a
    /// person's way: [`PERSON_VIAS`]). The run then moves there with a
    /// `moved`; a later decision, before that move, replaces it.
    Decided {
        to: String,
        note: Option<String>,
        card: Option<String>,
        via: Option<String>,
    },
    /// The owner's decision card filed for a run waiting at `ask`, by its
    /// id (`cel decide`'s). The latest one filed since the run got there is
    /// the one the run waits on.
    Card { card: String },
    /// THE OWNER ENDED THE RUN (docs/pipelines.md "Ending a run"): his
    /// answer on a card that asked him whether to end it - another app
    /// asking to stop the run it asked for, or a run whose task that app
    /// canceled - by any of the run's positions but done. Written by
    /// `owner`, and only by the run engine ([`crate::engine::end`]): it
    /// names the card and how he answered it (`via`, a person's way:
    /// [`PERSON_VIAS`]) and, in `note`, why he was asked. From then the
    /// run starts no step and moves only to `done`; a step running then is
    /// stopped first, as one past its timeout is.
    Stopped {
        card: String,
        via: Option<String>,
        note: Option<String>,
    },
    /// THE OWNER ACCEPTED A RECORD WITH PROBLEMS, as it is (docs/pipelines.md
    /// "Halted runs"): from the seq `from` on, the problem lines the log holds
    /// before this line are acknowledged, not repaired - none is changed or
    /// removed. Written by `owner`, only by [`crate::engine::acknowledge`], and
    /// only as a person's act (`via`: [`PERSON_VIAS`]). A problem line after
    /// this one is a new problem and halts the run again.
    Acknowledged {
        from: u64,
        via: Option<String>,
        note: Option<String>,
    },
    /// A bill for a step's round that has already ended, arriving while
    /// the run waits (`ask`, `park`) or is done: it counts toward the
    /// run's cost and never moves the run.
    LateCost {
        step: String,
        usd: f64,
        note: Option<String>,
    },
    /// The log's last line was torn by a crash, every line before it
    /// whole: cel dropped those `bytes` and wrote this in their place.
    /// Written by cel itself, never by a caller.
    Truncated { bytes: u64 },
}

/// The product image a step's round started from (docs/agent-images.md
/// "Steps start from it"): its product's current image of the step's
/// variant when it started, as `cel image build` promoted it - the image's
/// tag and digest, the repo and commit its lockfiles were read at, and the
/// sha256 of the setup scripts every image is built with. Its sandbox is
/// made from that digest, and refused when its provider says it runs
/// another. A snapshot or image on Daytona has the same fields, and `api`
/// names the Daytona API it is on (`v0`, `v2`).
///
/// Where the commit or the setup hash is not known it is null (None), never
/// empty text: null is how unknown is said, so an empty one is refused.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StepImage {
    pub tag: String,
    pub digest: String,
    pub repo: String,
    /// The commit its recipe was read at; None when it is not known.
    pub commit: Option<String>,
    /// The hash of its setup files; None when it is not known.
    pub setup_sha256: Option<String>,
    /// The Daytona API its snapshot or image is on; None for an image in this
    /// host's Docker.
    pub api: Option<String>,
}

impl StepImage {
    pub fn to_json(&self) -> Value {
        let known = |t: &Option<String>| t.clone().map_or(Value::Null, Value::String);
        let mut m = Map::new();
        m.insert("tag".into(), Value::String(self.tag.clone()));
        m.insert("digest".into(), Value::String(self.digest.clone()));
        m.insert("repo".into(), Value::String(self.repo.clone()));
        m.insert("commit".into(), known(&self.commit));
        m.insert("setup_sha256".into(), known(&self.setup_sha256));
        if let Some(a) = &self.api {
            m.insert("api".into(), Value::String(a.clone()));
        }
        Value::Object(m)
    }

    /// Its JSON: `tag`, `digest` and `repo` as text; `commit` and
    /// `setup_sha256` as text or null; `api` where it is Daytona's. Its tag is
    /// not empty and its digest an image id (`sha256:` and 64 hex digits), the
    /// only form a sandbox is made from.
    pub fn from_json(v: &Value) -> Result<StepImage, String> {
        let s = |k: &str| -> Result<String, String> {
            match v.get(k) {
                Some(Value::String(t)) => Ok(t.clone()),
                _ => Err(format!("has no {k} as text")),
            }
        };
        let known = |k: &str| -> Result<Option<String>, String> {
            match v.get(k) {
                Some(Value::Null) => Ok(None),
                Some(Value::String(t)) if !t.is_empty() => Ok(Some(t.clone())),
                Some(Value::String(_)) => Err(format!("has an empty {k}: unknown is null")),
                _ => Err(format!("has no {k} as text or null")),
            }
        };
        let api = match v.get("api") {
            None => None,
            Some(Value::String(a)) if a == "v0" || a == "v2" => Some(a.clone()),
            Some(a) => return Err(format!("has api {a}, not v0 or v2")),
        };
        let i = StepImage {
            tag: s("tag")?,
            digest: s("digest")?,
            repo: s("repo")?,
            commit: known("commit")?,
            setup_sha256: known("setup_sha256")?,
            api,
        };
        if i.tag.is_empty() {
            return Err("names no tag".into());
        }
        let hex = i.digest.strip_prefix("sha256:").unwrap_or("");
        if hex.len() != 64
            || !hex
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(format!(
                "has digest {:?}, not sha256: and 64 hex digits",
                i.digest
            ));
        }
        Ok(i)
    }
}

/// How an answer reaches a card when a person gives it (lib/decide.sh's
/// `via`): his shell, the dashboard, Focus Flow, his voice. An answer any
/// other way (`core`, or none said) is not the owner's decision.
pub const PERSON_VIAS: &[&str] = &["shell", "dashboard", "focus_flow", "voice"];

impl Event {
    fn name(&self) -> &'static str {
        match self {
            Event::Queued { .. } => "step_queued",
            Event::Started { .. } => "step_started",
            Event::Returned { .. } => "step_returned",
            Event::Failed { .. } => "step_failed",
            Event::Skipped { .. } => "step_skipped",
            Event::Verdict { .. } => "verdict",
            Event::Cost { .. } => "cost",
            Event::Moved { .. } => "moved",
            Event::Decided { .. } => "decided",
            Event::Card { .. } => "card",
            Event::Stopped { .. } => "stopped",
            Event::Acknowledged { .. } => "acknowledged",
            Event::LateCost { .. } => "late_cost",
            Event::Truncated { .. } => "truncated",
        }
    }

    /// The event's own fields, as its line holds them.
    fn body(&self) -> Map<String, Value> {
        let mut m = Map::new();
        let mut put = |k: &str, v: Value| {
            m.insert(k.to_string(), v);
        };
        let opt = |s: &Option<String>| s.clone().map_or(Value::Null, Value::String);
        match self {
            Event::Queued { step, agent, inbox } => {
                put("step", step.clone().into());
                put("agent", agent.clone().into());
                put("inbox", inbox.clone().into());
            }
            Event::Started { step, image } => {
                put("step", step.clone().into());
                put(
                    "image",
                    image.as_ref().map_or(Value::Null, StepImage::to_json),
                );
            }
            Event::Returned { step, handover } => {
                put("step", step.clone().into());
                put("handover", Value::Object(handover.clone()));
            }
            Event::Failed { step, reason } | Event::Skipped { step, reason } => {
                put("step", step.clone().into());
                put("reason", reason.clone().into());
            }
            Event::Verdict {
                step,
                verdict,
                head,
                note,
                scope_drift,
            } => {
                put("step", step.clone().into());
                put("verdict", verdict.clone().into());
                put("head", opt(head));
                put("note", opt(note));
                put("scope_drift", opt(scope_drift));
            }
            Event::Cost { step, usd, note } => {
                put("step", opt(step));
                put("usd", Value::from(*usd));
                put("note", opt(note));
            }
            Event::Moved {
                to,
                rule,
                cond,
                reason,
                limit,
                then,
            } => {
                put("to", to.clone().into());
                put("rule", rule.map_or(Value::Null, Value::from));
                put("if", opt(cond));
                put("reason", opt(reason));
                put("limit", opt(limit));
                put("then", opt(then));
            }
            Event::Decided {
                to,
                note,
                card,
                via,
            } => {
                put("to", to.clone().into());
                put("note", opt(note));
                put("card", opt(card));
                put("via", opt(via));
            }
            Event::Card { card } => put("card", card.clone().into()),
            Event::Stopped { card, via, note } => {
                put("card", card.clone().into());
                put("via", opt(via));
                put("note", opt(note));
            }
            Event::Acknowledged { from, via, note } => {
                put("from", Value::from(*from));
                put("via", opt(via));
                put("note", opt(note));
            }
            Event::LateCost { step, usd, note } => {
                put("step", step.clone().into());
                put("usd", Value::from(*usd));
                put("note", opt(note));
            }
            Event::Truncated { bytes } => put("bytes", Value::from(*bytes)),
        }
        m.retain(|_, v| !v.is_null());
        m
    }

    fn parse(kind: &str, o: &Map<String, Value>) -> Result<Event, String> {
        let s = |k: &str| -> Result<String, String> {
            match o.get(k) {
                Some(Value::String(v)) if !v.trim().is_empty() => Ok(v.clone()),
                _ => Err(format!("a {kind} event has no {k}")),
            }
        };
        let opt = |k: &str| o.get(k).and_then(Value::as_str).map(String::from);
        Ok(match kind {
            "step_queued" => Event::Queued {
                step: s("step")?,
                agent: s("agent")?,
                inbox: s("inbox")?,
            },
            "step_started" => Event::Started {
                step: s("step")?,
                image: match o.get("image") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(
                        StepImage::from_json(v)
                            .map_err(|e| format!("a step_started event's image {e}"))?,
                    ),
                },
            },
            "step_returned" => Event::Returned {
                step: s("step")?,
                handover: match o.get("handover") {
                    Some(Value::Object(h)) => h.clone(),
                    _ => return Err("a step_returned event has no handover".into()),
                },
            },
            "step_failed" => Event::Failed {
                step: s("step")?,
                reason: s("reason")?,
            },
            "step_skipped" => Event::Skipped {
                step: s("step")?,
                reason: s("reason")?,
            },
            "verdict" => Event::Verdict {
                step: s("step")?,
                verdict: s("verdict")?,
                head: opt("head"),
                note: opt("note"),
                scope_drift: opt("scope_drift"),
            },
            "cost" => Event::Cost {
                step: opt("step"),
                usd: o
                    .get("usd")
                    .and_then(Value::as_f64)
                    .ok_or("a cost event has no usd")?,
                note: opt("note"),
            },
            "moved" => Event::Moved {
                to: s("to")?,
                rule: match o.get("rule") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(
                        v.as_u64()
                            .and_then(|n| usize::try_from(n).ok())
                            .ok_or("a moved event's rule is not an index")?,
                    ),
                },
                cond: opt("if"),
                reason: opt("reason"),
                limit: opt("limit"),
                then: opt("then"),
            },
            "decided" => Event::Decided {
                to: s("to")?,
                note: opt("note"),
                card: opt("card"),
                via: opt("via"),
            },
            "card" => Event::Card { card: s("card")? },
            "stopped" => {
                // the dashboard's stop answers no card, so its record names none;
                // a card's answer still names the card it was given on
                let card = if opt("via").as_deref() == Some("dashboard") {
                    opt("card").unwrap_or_default()
                } else {
                    s("card")?
                };
                Event::Stopped {
                    card,
                    via: opt("via"),
                    note: opt("note"),
                }
            }
            "acknowledged" => Event::Acknowledged {
                from: o
                    .get("from")
                    .and_then(Value::as_u64)
                    .filter(|n| *n >= 1)
                    .ok_or("an acknowledged event has no from (a seq, 1 or more)")?,
                via: opt("via"),
                note: opt("note"),
            },
            "late_cost" => Event::LateCost {
                step: s("step")?,
                usd: o
                    .get("usd")
                    .and_then(Value::as_f64)
                    .ok_or("a late_cost event has no usd")?,
                note: opt("note"),
            },
            "truncated" => Event::Truncated {
                bytes: o
                    .get("bytes")
                    .and_then(Value::as_u64)
                    .ok_or("a truncated event has no bytes")?,
            },
            "run_created" => return Err("a second run_created: a run is created once".into()),
            other => return Err(format!("\"{other}\" is not an event")),
        })
    }
}

/// Where a run is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Position {
    /// At a step, by its index in the pipeline's steps: about to run it,
    /// running it, or just done with it and about to move.
    Step(usize),
    /// Waiting on the owner's decision card.
    Ask,
    /// Parked with the product agent.
    Park,
    /// Ended.
    Done,
}

/// A step's state: that of its latest round.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StepStatus {
    /// Never started nor skipped.
    Pending,
    Running,
    /// Ended and handed over its fields.
    Returned,
    /// Ended without returning its fields.
    Failed,
    Skipped,
}

impl StepStatus {
    pub fn word(self) -> &'static str {
        match self {
            StepStatus::Pending => "pending",
            StepStatus::Running => "running",
            StepStatus::Returned => "returned",
            StepStatus::Failed => "failed",
            StepStatus::Skipped => "skipped",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Verdict {
    pub verdict: String,
    /// The head it was given at, when it was given at one.
    pub head: Option<String>,
    pub note: Option<String>,
    /// A review's word on how far the change has drifted from its handover.
    pub scope_drift: Option<String>,
    pub by: String,
    pub at: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CostEntry {
    /// The step that spent it; none for the run as a whole.
    pub step: Option<String>,
    pub usd: f64,
    pub note: Option<String>,
    /// A late bill (`late_cost`), for a round that had already ended.
    pub late: bool,
    pub by: String,
    pub at: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Move {
    pub from: Position,
    pub to: Position,
    /// The index of the `next` rule of the step left that moved the run.
    pub rule: Option<usize>,
    /// That rule's `if`.
    pub cond: Option<String>,
    pub reason: Option<String>,
    /// The limit that parked the run, as the pipeline file names it.
    pub limit: Option<String>,
    /// Where the run was going when that limit parked it.
    pub then: Option<Position>,
    pub by: String,
    pub at: String,
}

/// The owner's decision on a waiting or parked run.
#[derive(Clone, Debug, PartialEq)]
pub struct OwnerDecision {
    /// Where the run was when it was taken: `ask`.
    pub taken_at: Position,
    /// Where it sends the run: a step or `done`.
    pub to: Position,
    pub note: Option<String>,
    /// The card it answers, and how the owner answered it.
    pub card: Option<String>,
    pub via: Option<String>,
    pub by: String,
    pub at: String,
}

/// The owner's end of a run ([`Event::Stopped`]): the card he answered, how,
/// why he was asked, and who wrote it, when.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Stop {
    pub card: String,
    pub via: Option<String>,
    pub note: Option<String>,
    pub by: String,
    pub at: String,
}

/// A limit that parks a run when it is reached ([`RunState::limit_key`]
/// names it as the pipeline file does).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Limit {
    /// `limits.budget_usd`.
    Budget,
    /// `limits.active_time`.
    ActiveTime,
    /// `limits.back_edges`: back-edges with no limit of their own.
    BackEdges,
    /// `steps.<id>.next[<n>].limit`: a rule's own limit.
    Rule { step: usize, rule: usize },
    /// `steps.<id>.max_rounds`: the step a back-edge goes to.
    Rounds { step: usize },
}

/// Why a run waits at `ask`, when a limit parked it there.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Parked {
    pub limit: Limit,
    /// Where it was going: the step "go on" sends it to.
    pub then: Position,
}

/// A halted run's marker, `halt.json`: the owner's card about its record.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Halt {
    /// The card's id, once it is filed.
    pub card: Option<String>,
    /// When the run was halted, or its card last filed.
    pub at: String,
    /// The owner ended the run: it stays halted for good.
    pub ended: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct StepState {
    pub id: String,
    pub status: StepStatus,
    /// How many times the step has started.
    pub rounds: u32,
    /// The fields its latest return handed over.
    pub handover: Option<Map<String, Value>>,
    /// Why it failed, or was skipped.
    pub reason: Option<String>,
    pub verdicts: Vec<Verdict>,
    pub cost_usd: f64,
    /// When its latest round started and ended.
    pub started_at: Option<String>,
    pub ended_at: Option<String>,
    /// Its active time, in seconds: the time between each of its rounds'
    /// `step_started` and that round's `step_returned` or `step_failed`,
    /// summed over its rounds; a round still running counts up to when the
    /// record was read. Only running rounds count - those of a decision
    /// step too, an owner decision's while the owner has not answered.
    /// Nothing else does: not a skipped step, not the time between one step
    /// ending and the next starting, and not the time the run waits at
    /// `ask` or is parked.
    pub active_secs: i64,
    running_since: Option<i64>,
    /// A step a shared agent owns, while it waits for that agent's job
    /// (its `step_queued`, until its round's `step_started` or the run
    /// leaves it): queue time is not active time.
    pub queued: Option<QueuedFor>,
    /// The mailbox of the shared agent's job of its latest queued round,
    /// the PR's review (or QA) alias: the agent that round's step key is
    /// given to, and its verdict's writer.
    pub inbox: Option<String>,
}

/// A step's wait for a shared agent's job ([`Event::Queued`]): the agent,
/// the job's mailbox, and when it was queued.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QueuedFor {
    pub agent: String,
    pub inbox: String,
    pub at: String,
}

impl StepState {
    /// Its state in a word: its status's, or `queued` while it waits for a
    /// shared agent's job.
    pub fn state_word(&self) -> &'static str {
        if self.queued.is_some() && self.status != StepStatus::Running {
            "queued"
        } else {
            self.status.word()
        }
    }
}

/// How a run began when `cel pipeline adopt` made it from an open PR
/// (docs/pipelines.md "Adopting open PRs"; [`crate::adopt`]): the PR, its
/// head, and what its review and its checks said then. Its `run_created`
/// says so (`start` is [`ADOPT`], and `adopted` holds these), and every
/// event adopt wrote after it is marked `adopted` in the log: no step of
/// the run ran for them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Adopted {
    /// The PR, `<repo>#<n>`.
    pub pr: String,
    /// Its head when it was adopted.
    pub head: String,
    /// What was on record for that head: `none`, `older head`, `changes`
    /// or `approved`.
    pub review: String,
    /// What its checks said (`none`, `green` or `running`), when they were
    /// read: they are for a PR approved at its head only.
    pub checks: Option<String>,
    /// How many of the log's first events adopt wrote, its `run_created`
    /// included.
    pub events: u64,
}

/// Who starts an adopted run: its `run_created`'s `start`.
pub const ADOPT: &str = "adopt";

/// Who starts a run for another app's task over A2A: its `run_created`'s
/// `start`, one of the pipeline's.
pub const A2A: &str = "a2a";

/// Who starts a run from the owner's own ask (`cel pipeline run start`, the
/// dashboard's Start run): its `run_created`'s `start`, one of the
/// pipeline's, and who writes that line.
pub const OWNER: &str = "owner";

/// THE A2A TASK A RUN WAS STARTED FOR (docs/a2a.md "A task for a product
/// is a run"): the peer that asked - another app, on the owner's behalf -
/// and its task's id and context. Its `run_created` says so (`start` is
/// [`A2A`], `a2a` holds these); the task store keeps the link the other
/// way, and reads the task's state from the run.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct A2aTask {
    pub peer: String,
    pub task: String,
    pub context: String,
}

impl A2aTask {
    fn to_json(&self) -> Value {
        serde_json::json!({"peer": self.peer, "task": self.task, "context": self.context})
    }
}

/// A run, as its log says it is now.
#[derive(Clone, Debug, PartialEq)]
pub struct RunState {
    pub product: String,
    pub id: String,
    /// The pipeline as it was when the run was created: a later edit of the
    /// file does not change a run already under way.
    pub pipeline: Pipeline,
    /// Who started it: one of the pipeline's `start` (owner, triage, a2a), or
    /// [`ADOPT`] for a run made from an open PR.
    pub start: String,
    pub input: Map<String, Value>,
    pub created_at: String,
    pub created_by: String,
    pub updated_at: String,
    /// The events the state is derived from, its creation included.
    pub events: u64,
    /// The seq of the last of those events: each event's seq is one more
    /// than the one before it, so it is `events`.
    pub last_seq: u64,
    pub at: Position,
    /// One per pipeline step, in its order.
    pub steps: Vec<StepState>,
    pub moves: Vec<Move>,
    pub decisions: Vec<OwnerDecision>,
    pub costs: Vec<CostEntry>,
    /// Lines of the log that are not events of this run, each with why;
    /// the state is derived from the rest. While there is one, the run is
    /// halted.
    pub problems: Vec<String>,
    /// The seq each problem sits at: the one its line should have had ("its seq should be
    /// N"), whatever seq the line claims - the seq to give `cel pipeline run acknowledge --from`.
    pub problem_seqs: Vec<u64>,
    /// How often the owner has let the run go on past each limit, by its
    /// key: each time grants the run that limit once more.
    pub grants: BTreeMap<String, u32>,
    /// The decision card the run waits on: at `ask` or `park`, or at an
    /// owner decision step while it runs, once filed.
    pub card: Option<String>,
    /// The limit that parked the run at `ask`, while it waits there.
    pub parked: Option<Parked>,
    /// Its halt marker, when it has one (read with the record, not from it).
    pub halt: Option<Halt>,
    /// Each event the state is derived from, in order, without its bodies
    /// (a step's handover, the run's pipeline and input): its `seq`, `at`,
    /// `by` and `event`, and its own short fields; a move also names where
    /// it left (`from`). What `cel pipeline run show --json` lists as `log`.
    pub log: Vec<Value>,
    /// How it began, when `cel pipeline adopt` made it from an open PR.
    pub adopted: Option<Adopted>,
    /// The A2A task it was started for, when another app asked for it.
    pub a2a: Option<A2aTask>,
    /// The owner's end of it, once he has ended it: it starts no step and
    /// goes only to done.
    pub stopped: Option<Stop>,
    /// The step the run is at has ended (returned, failed or been skipped)
    /// since the run got to it.
    ended_here: bool,
    /// The owner's decision taken since the run got to `ask` or `park`.
    decided: Option<Position>,
}

/// A sum of dollars to the micro-dollar, so 0.08 + 1.12 + 0.64 + 0.2 is 2.04
/// and not 2.0400000000000005 - and a sum of nothing is 0, not the -0 an
/// empty sum of floats is (a run with no cost would show `USD -0.00`).
fn micro(usd: f64) -> f64 {
    (usd * 1e6).round() / 1e6 + 0.0
}

/// Do two commit ids name the same commit? The same hex digits, or one the
/// start of the other: a `sha` is 7 to 64 of them, so one handed over may
/// be the short form of the other.
pub(crate) fn same_commit(a: &str, b: &str) -> bool {
    let (a, b) = (a.to_ascii_lowercase(), b.to_ascii_lowercase());
    a.len() >= 7 && b.len() >= 7 && (a.starts_with(&b) || b.starts_with(&a))
}

impl RunState {
    /// Everything the run has spent, in US dollars.
    pub fn cost_usd(&self) -> f64 {
        micro(self.costs.iter().map(|c| c.usd).sum())
    }

    /// The run's active time, in seconds: the sum of its steps'
    /// ([`StepState::active_secs`]), the time its steps spent running. This
    /// is what the pipeline's `limits.active_time` caps.
    pub fn active_secs(&self) -> i64 {
        self.steps.iter().map(|s| s.active_secs).sum()
    }

    /// `new`, `running`, `waiting` (on the owner's card), `parked` (with
    /// the product agent), `done`, or `halted` ([`RunState::halted_why`]).
    pub fn status(&self) -> &'static str {
        if self.halted_why().is_some() {
            return "halted";
        }
        match self.at {
            Position::Done => "done",
            Position::Ask => "waiting",
            Position::Park => "parked",
            Position::Step(_) if self.events == 1 => "new",
            Position::Step(_) => "running",
        }
    }

    /// Why the run is halted, when it is: its record has problems, or it
    /// waits on the owner's card about them, or the owner ended it while it
    /// was halted. Nothing is written to a halted run.
    pub fn halted_why(&self) -> Option<String> {
        if self.halt.as_ref().is_some_and(|h| h.ended) {
            return Some(
                "the owner ended it while its record had problems: nothing more is written to it"
                    .into(),
            );
        }
        if let Some(first) = self.problems.first() {
            let n = self.problems.len();
            return Some(format!(
                "its record has {n} problem{} ({first}): nothing is written to it until the record is repaired and the owner has answered the card about it",
                if n == 1 { "" } else { "s" }
            ));
        }
        self.halt.as_ref().map(|h| match &h.card {
            Some(c) => format!(
                "it waits on the owner's card {c} about its record: nothing is written to it until the owner answers"
            ),
            None => "it waits on the owner's card about its record: nothing is written to it until the owner answers".into(),
        })
    }

    /// The step the run is at has ended (returned, failed or been skipped)
    /// since the run got to it.
    pub fn ended_here(&self) -> bool {
        self.ended_here
    }

    /// Where the run goes from step `j`, which has ended since the run got
    /// there, as its pipeline says: by the first of its `next` rules that
    /// holds for what it returned (with that rule's index), else on to the
    /// next step in the file (`done` after the last); a failed step to its
    /// `unmatched`.
    pub fn would_go(&self, j: usize) -> (Position, Option<usize>) {
        let p = &self.pipeline.steps[j];
        let next = if j + 1 < self.steps.len() {
            Position::Step(j + 1)
        } else {
            Position::Done
        };
        match self.steps[j].status {
            StepStatus::Failed => (
                match p.unmatched {
                    Unmatched::Park => Position::Park,
                    Unmatched::Ask => Position::Ask,
                },
                None,
            ),
            StepStatus::Returned => match self.rule_that_holds(j) {
                Some(r) => (place(p.next[r].to), Some(r)),
                None => (next, None),
            },
            _ => (next, None),
        }
    }

    /// Step `j`'s rule `r`'s `if`, as the pipeline says it: `verdict=changes`.
    pub fn cond_of(&self, j: usize, r: usize) -> String {
        cond(&self.pipeline.steps[j].next[r])
    }

    /// A limit's name: the field of the pipeline file that sets it.
    pub fn limit_key(&self, l: Limit) -> String {
        let id = |i: usize| &self.pipeline.steps[i].id;
        match l {
            Limit::Budget => "limits.budget_usd".into(),
            Limit::ActiveTime => "limits.active_time".into(),
            Limit::BackEdges => "limits.back_edges".into(),
            Limit::Rule { step, rule } => format!("steps.{}.next[{rule}].limit", id(step)),
            Limit::Rounds { step } => format!("steps.{}.max_rounds", id(step)),
        }
    }

    /// The limit `key` names, when it is one this run's pipeline sets.
    fn limit_named(&self, key: &str) -> Option<Limit> {
        let p = &self.pipeline;
        let l = match key {
            "limits.budget_usd" => Limit::Budget,
            "limits.active_time" => Limit::ActiveTime,
            "limits.back_edges" if p.limits.back_edges.is_some() => Limit::BackEdges,
            _ => {
                let rest = key.strip_prefix("steps.")?;
                if let Some(id) = rest.strip_suffix(".max_rounds") {
                    let step = self.step_index(id).ok()?;
                    p.steps[step].max_rounds?;
                    Limit::Rounds { step }
                } else {
                    let (id, n) = rest.strip_suffix("].limit")?.rsplit_once(".next[")?;
                    let step = self.step_index(id).ok()?;
                    let rule: usize = n.parse().ok()?;
                    p.steps[step].next.get(rule)?.limit?;
                    Limit::Rule { step, rule }
                }
            }
        };
        Some(l)
    }

    /// How often the owner has let the run go on past `l`.
    pub fn granted(&self, l: Limit) -> u32 {
        self.grants.get(&self.limit_key(l)).copied().unwrap_or(0)
    }

    /// The run's budget now: `limits.budget_usd`, once more for each time
    /// the owner let the run go on past it.
    pub fn budget_now(&self) -> f64 {
        micro(self.pipeline.limits.budget_usd * f64::from(1 + self.granted(Limit::Budget)))
    }

    /// Its active-time cap now, in seconds: `limits.active_time`, once more
    /// for each time the owner let the run go on past it.
    pub fn active_cap_now(&self) -> i64 {
        i64::from(self.pipeline.limits.active_minutes)
            * 60
            * i64::from(1 + self.granted(Limit::ActiveTime))
    }

    /// The USD left of the run's budget now.
    pub fn left_usd(&self) -> f64 {
        micro(self.budget_now() - self.cost_usd())
    }

    /// The run-wide limit that keeps step `i` from starting, if any: its
    /// budget - all of it spent, or, for a step that runs in a sandbox,
    /// less than [`SPEND_FLOOR_USD`] of it left - else its active-time cap.
    pub fn limit_before(&self, i: usize) -> Option<Limit> {
        [Limit::Budget, Limit::ActiveTime]
            .into_iter()
            .find(|&l| self.reached(l, i))
    }

    /// The limit on step `j`'s rule `r` when it is a back-edge (it goes to
    /// `j` or a step before it), and its count in the pipeline: the rule's
    /// own `limit`, else the target step's `max_rounds`, else
    /// `limits.back_edges`.
    fn back_edge_limit(&self, j: usize, r: usize) -> Option<(Limit, u32)> {
        let rule = self.pipeline.steps.get(j)?.next.get(r)?;
        let Target::Step(t) = rule.to else {
            return None;
        };
        if t > j {
            return None;
        }
        if let Some(n) = rule.limit {
            return Some((Limit::Rule { step: j, rule: r }, n));
        }
        if let Some(n) = self.pipeline.steps[t].max_rounds {
            return Some((Limit::Rounds { step: t }, n));
        }
        self.pipeline
            .limits
            .back_edges
            .map(|n| (Limit::BackEdges, n))
    }

    /// How much of back-edge limit `l` the run has used, and how much it
    /// may use now (its count, once more for each time the owner let the
    /// run go on past it): the moves by that rule; the target's rounds; the
    /// moves by back-edges with no limit of their own.
    pub(crate) fn back_edge_use(&self, l: Limit) -> Option<(u32, u32)> {
        let base = match l {
            Limit::Rule { step, rule } => self.pipeline.steps[step].next[rule].limit?,
            Limit::Rounds { step } => self.pipeline.steps[step].max_rounds?,
            Limit::BackEdges => self.pipeline.limits.back_edges?,
            Limit::Budget | Limit::ActiveTime => return None,
        };
        let used = match l {
            Limit::Rounds { step } => self.steps[step].rounds,
            _ => {
                let n = self
                    .moves
                    .iter()
                    .filter(|m| match (m.from, m.rule) {
                        (Position::Step(k), Some(q)) => {
                            self.back_edge_limit(k, q).is_some_and(|(x, _)| x == l)
                        }
                        _ => false,
                    })
                    .count();
                u32::try_from(n).unwrap_or(u32::MAX)
            }
        };
        Some((used, base.saturating_mul(1 + self.granted(l))))
    }

    /// When step `j`'s rule `r` is a back-edge: its limit, how much of it
    /// the run has used, and how much it may use now. The rule is used up
    /// when the first is not below the second.
    pub fn back_edge(&self, j: usize, r: usize) -> Option<(Limit, u32, u32)> {
        let (l, _) = self.back_edge_limit(j, r)?;
        let (used, may) = self.back_edge_use(l)?;
        Some((l, used, may))
    }

    /// What reaching `l` means for this run, in words, with its numbers:
    /// `it has spent USD 6.10 of its USD 6.00 budget`.
    pub fn limit_said(&self, l: Limit) -> String {
        let times = |n: u32| {
            if n == 1 {
                "time".to_string()
            } else {
                "times".into()
            }
        };
        let rounds = |n: u32| if n == 1 { "round" } else { "rounds" };
        let (used, may) = self.back_edge_use(l).unwrap_or((0, 0));
        let mut s = match l {
            Limit::Budget if self.cost_usd() < self.budget_now() => format!(
                "it has USD {:.2} left of its USD {:.2} budget, less than the USD {SPEND_FLOOR_USD:.2} a step that runs in a sandbox starts with",
                self.left_usd(),
                self.budget_now()
            ),
            Limit::Budget => format!(
                "it has spent USD {:.2} of its USD {:.2} budget",
                self.cost_usd(),
                self.budget_now()
            ),
            Limit::ActiveTime => format!(
                "it has been active {} of its {} cap (the time its steps spent running)",
                dur(self.active_secs()),
                dur(self.active_cap_now())
            ),
            Limit::Rule { step, rule } => {
                let t = match self.pipeline.steps[step].next[rule].to {
                    Target::Step(t) => self.pipeline.steps[t].id.as_str(),
                    _ => "?",
                };
                format!(
                    "{}'s rule next[{rule}] ({}) has sent it back to {t} {used} {}, all its limit allows ({may})",
                    self.pipeline.steps[step].id,
                    self.cond_of(step, rule),
                    times(used)
                )
            }
            Limit::Rounds { step } => format!(
                "{} has had {used} {}, all its max_rounds allows ({may})",
                self.pipeline.steps[step].id,
                rounds(used)
            ),
            Limit::BackEdges => format!(
                "it has gone back {used} {}, all limits.back_edges allows ({may})",
                times(used)
            ),
        };
        match self.granted(l) {
            0 => {}
            n => s += &format!(", after the owner let it go on past it {n} {}", times(n)),
        }
        s
    }

    /// Is run-wide limit `l` reached for step `t`, the step the run would
    /// go into ([`RunState::limit_before`])?
    fn reached(&self, l: Limit, t: usize) -> bool {
        let spends = self.pipeline.steps.get(t).is_some_and(Step::spends);
        match l {
            Limit::Budget => {
                self.cost_usd() >= self.budget_now()
                    || (spends && self.left_usd() < SPEND_FLOOR_USD)
            }
            Limit::ActiveTime => self.active_secs() >= self.active_cap_now(),
            _ => false,
        }
    }

    /// A position's name: the step's id, or ask, park, done.
    pub fn name_of(&self, p: Position) -> &str {
        match p {
            Position::Step(i) => &self.pipeline.steps[i].id,
            Position::Ask => "ask",
            Position::Park => "park",
            Position::Done => "done",
        }
    }

    /// Is step `i` an owner decision (a card the owner answers)?
    pub fn owner_decision(&self, i: usize) -> bool {
        matches!(self.pipeline.steps[i].kind, Kind::Decision(Decision::Owner))
    }

    /// What step `i` is handed for its field `name`: the latest round's
    /// handover of the nearest step before it that handed it over, else the
    /// run's input - with that step's index, none for the input.
    pub fn given(&self, i: usize, name: &str) -> Option<(Value, Option<usize>)> {
        (0..i)
            .rev()
            .find_map(|j| Some((self.steps[j].handover.as_ref()?.get(name)?.clone(), Some(j))))
            .or_else(|| self.input.get(name).map(|v| (v.clone(), None)))
    }

    /// The latest handed-over value of a field of named type `ty` before
    /// step `i` (the nearest step first, its latest round), else the run's
    /// input's.
    pub(crate) fn latest_of_type(&self, i: usize, ty: &str) -> Option<String> {
        let named = |t: &Ty| matches!(t, Ty::Named(n) if n == ty);
        for j in (0..i).rev() {
            let Some(h) = &self.steps[j].handover else {
                continue;
            };
            for f in self.pipeline.steps[j]
                .returns
                .iter()
                .filter(|f| named(&f.ty))
            {
                if let Some(v) = h.get(&f.name).and_then(Value::as_str) {
                    return Some(v.to_string());
                }
            }
        }
        self.pipeline
            .input
            .iter()
            .filter(|f| named(&f.ty))
            .find_map(|f| self.input.get(&f.name).and_then(Value::as_str))
            .map(String::from)
    }

    /// THE HEAD STEP `i` JUDGES, the run's current head as that step sees
    /// it: the latest commit (a field of type `sha`) handed over before it,
    /// else the run's input's. None when nothing has handed one over.
    pub fn head_at(&self, i: usize) -> Option<String> {
        self.latest_of_type(i, "sha")
    }

    /// The PRs the run is of: the one it was adopted from, and every value
    /// of type `pr` in its input and in what its steps handed over.
    pub fn prs(&self) -> Vec<String> {
        let is_pr = |t: &Ty| matches!(t, Ty::Named(n) if n == "pr");
        let mut out: Vec<String> = self.adopted.iter().map(|a| a.pr.clone()).collect();
        let fields = self
            .pipeline
            .input
            .iter()
            .map(|f| (f, Some(&self.input)))
            .chain(
                self.pipeline
                    .steps
                    .iter()
                    .zip(&self.steps)
                    .flat_map(|(p, s)| p.returns.iter().map(move |f| (f, s.handover.as_ref()))),
            );
        for (f, held) in fields {
            if !is_pr(&f.ty) {
                continue;
            }
            if let Some(v) = held.and_then(|h| h.get(&f.name)).and_then(Value::as_str) {
                out.push(v.to_string());
            }
        }
        out
    }

    /// Would `events`, each with its writer, fit as the run's next events,
    /// in turn? Why not, when one does not. Nothing changes either way.
    pub(crate) fn fits_after(&self, events: &[(String, Event)]) -> Result<(), String> {
        let mut st = self.clone();
        let at = st.updated_at.clone();
        for (by, ev) in events {
            st.take(ev, by, &at)?;
        }
        Ok(())
    }

    /// A VERDICT ON STEP `i` IS AT THE RUN'S CURRENT HEAD: when anything has
    /// handed a commit over before the step ([`RunState::head_at`]), the
    /// verdict names exactly that head - one at another head (the change
    /// moved on, or it was never this run's) is refused, and so is one that
    /// names none. A step that returns its verdict in a choice (a review's
    /// approved|changes, QA's pass|fail) takes one of those words, and a
    /// `scope_drift` only on a step that returns one, as one of its words.
    fn verdict_fits(
        &self,
        i: usize,
        verdict: &str,
        head: Option<&str>,
        drift: Option<&str>,
    ) -> Result<(), String> {
        let p = &self.pipeline.steps[i];
        let id = &p.id;
        let h12 = |h: &str| h.chars().take(12).collect::<String>();
        if let Some(cur) = self.head_at(i) {
            match head {
                Some(h) if same_commit(h, &cur) => {}
                Some(h) => {
                    return Err(format!(
                        "a verdict on {id} is at the run's current head, {} (the latest commit handed over before {id}), not at {}: the change has moved on from that head, or it is not this run's - judge the current head",
                        h12(&cur),
                        h12(h)
                    ))
                }
                None => {
                    return Err(format!(
                        "a verdict on {id} names the head it judged: the run's current head is {}",
                        h12(&cur)
                    ))
                }
            }
        }
        if let Some((f, _)) = p.judgement() {
            fits(&f.ty, &Value::from(verdict)).map_err(|_| {
                format!(
                    "{id} returns its verdict in {} ({}), so a verdict on it is one of those, not \"{verdict}\"",
                    f.name, f.ty
                )
            })?;
        }
        if let Some(d) = drift {
            let Some(f) = p.returns.iter().find(|f| f.name == SCOPE_DRIFT) else {
                return Err(format!(
                    "{id} returns no {SCOPE_DRIFT}, so a verdict on it says nothing of one (\"{d}\")"
                ));
            };
            fits(&f.ty, &Value::from(d))
                .map_err(|_| format!("{id}'s {SCOPE_DRIFT} is one of {}, not \"{d}\"", f.ty))?;
        }
        Ok(())
    }

    /// The agent that does step `i`, as the run engine names it: a
    /// one-time step's lane for its latest round, once it has started; the
    /// product's agent for a long-lived step it owns; and, for a step a
    /// shared agent owns, its job's mailbox (the PR's review or QA alias),
    /// once its round is queued. None for any other step: a script, a
    /// decision, or one a recurring job owns (it has no agent of the run's
    /// yet).
    pub fn step_agent(&self, i: usize) -> Option<String> {
        let Kind::Agent {
            lifespan, owner, ..
        } = &self.pipeline.steps[i].kind
        else {
            return None;
        };
        let round = self.steps[i].rounds;
        let owner = owner.as_deref().unwrap_or_default();
        match lifespan {
            Lifespan::OneTime if round == 0 => None,
            Lifespan::LongLived
                if matches!(
                    crate::steps::long_lived_owner(owner),
                    crate::steps::LongLivedOwner::RecurringJob(_)
                ) =>
            {
                None
            }
            _ => crate::steps::step_key(self, i, round.max(1)).map(|k| k.agent),
        }
    }

    fn step_index(&self, id: &str) -> Result<usize, String> {
        self.pipeline
            .steps
            .iter()
            .position(|s| s.id == id)
            .ok_or_else(|| {
                let ids: Vec<&str> = self.pipeline.steps.iter().map(|s| s.id.as_str()).collect();
                format!(
                    "\"{id}\" is not a step of this run's pipeline (its steps: {})",
                    ids.join(", ")
                )
            })
    }

    /// The step the run is at, when it is at `i`; why not otherwise.
    fn must_be_at(&self, i: usize, what: &str) -> Result<(), String> {
        let id = &self.pipeline.steps[i].id;
        match self.at {
            Position::Step(j) if j == i => Ok(()),
            Position::Step(j) => Err(format!(
                "the run is at {}, not {id}: a step {what} only where the run is (it moves there first)",
                self.pipeline.steps[j].id
            )),
            Position::Ask => Err(format!(
                "the run waits on the owner's decision card: a step {what} once the run has moved back to it"
            )),
            Position::Park => Err(format!(
                "the run is parked with the product agent: a step {what} once the run has moved back to it"
            )),
            Position::Done => Err("the run is done".into()),
        }
    }

    /// Takes `ev` as the run's next event (seq `last_seq + 1`), written by
    /// `by` at `at`, when it fits; changes nothing otherwise.
    fn take(&mut self, ev: &Event, by: &str, at: &str) -> Result<(), String> {
        self.apply(ev, by, at)?;
        self.events += 1;
        self.last_seq += 1;
        self.updated_at = at.to_string();
        Ok(())
    }

    /// Checks `ev` against the state and, when it fits, applies it; changes
    /// nothing when it does not.
    fn apply(&mut self, ev: &Event, by: &str, at: &str) -> Result<(), String> {
        let when = time::parse_iso(at);
        if self.at == Position::Done
            && !matches!(
                ev,
                Event::Verdict { .. }
                    | Event::Cost { .. }
                    | Event::LateCost { .. }
                    | Event::Truncated { .. }
            )
        {
            return Err(format!(
                "the run is done: only a verdict or a cost can still be recorded, not {}",
                ev.name()
            ));
        }
        // A waiting or parked run spends nothing and is judged on nothing
        // new: a bill for a round that already ended is a late_cost.
        if matches!(self.at, Position::Ask | Position::Park)
            && matches!(ev, Event::Verdict { .. } | Event::Cost { .. })
        {
            return Err(format!(
                "{}: no {} is recorded while it waits; a bill for a step's round that has already ended is a late_cost",
                self.waiting(),
                ev.name()
            ));
        }
        match ev {
            Event::Queued { step, agent, inbox } => {
                let i = self.step_index(step)?;
                if by != crate::engine::ENGINE {
                    return Err(format!(
                        "a step is queued for a shared agent's job by the run engine ({}) alone, not {by}",
                        crate::engine::ENGINE
                    ));
                }
                self.must_be_at(i, "is queued")?;
                if let Some(s) = &self.stopped {
                    return Err(format!(
                        "the owner ended the run{}: no step is queued",
                        crate::engine::on_card(&s.card)
                    ));
                }
                let owner = match &self.pipeline.steps[i].kind {
                    Kind::Agent {
                        lifespan: Lifespan::LongLived,
                        owner: Some(o),
                        ..
                    } if o.starts_with(crate::shared::PREFIX) => o,
                    _ => {
                        return Err(format!(
                            "{step} is not owned by a shared agent: only a shared agent's step is queued for its job"
                        ))
                    }
                };
                if agent != owner {
                    return Err(format!("{step} is owned by {owner}, not {agent}"));
                }
                let s = &self.steps[i];
                if s.status == StepStatus::Running {
                    return Err(format!(
                        "{step} is running (round {}): a step is queued before it starts, not after",
                        s.rounds
                    ));
                }
                if self.ended_here {
                    return Err(format!(
                        "{step} has {} here: the run moves - back to it, by a rule - before it is queued again",
                        s.status.word()
                    ));
                }
                if let Some(q) = &s.queued {
                    return Err(format!(
                        "{step} is queued for {} already, since {}: its job starts it",
                        q.agent, q.at
                    ));
                }
                if let Some(l) = self.limit_before(i) {
                    return Err(format!(
                        "the run is at a limit ({}) - {}: no step is queued until the owner lets it go on, and the run parks at that limit",
                        self.limit_key(l),
                        self.limit_said(l)
                    ));
                }
                let s = &mut self.steps[i];
                s.queued = Some(QueuedFor {
                    agent: agent.clone(),
                    inbox: inbox.clone(),
                    at: at.to_string(),
                });
                s.inbox = Some(inbox.clone());
            }
            Event::Started { step, .. } => {
                let i = self.step_index(step)?;
                self.must_be_at(i, "starts")?;
                if let Some(s) = &self.stopped {
                    return Err(format!(
                        "the owner ended the run{}: no step starts",
                        crate::engine::on_card(&s.card)
                    ));
                }
                let s = &mut self.steps[i];
                if s.status == StepStatus::Running {
                    return Err(format!("{step} is already running (round {})", s.rounds));
                }
                if self.ended_here {
                    return Err(format!(
                        "{step} has {} here: the run moves - back to it, by a rule - before it runs again",
                        s.status.word()
                    ));
                }
                if let Some(l) = self.limit_before(i) {
                    return Err(format!(
                        "the run is at a limit ({}) - {}: no step starts until the owner lets it go on, and the run parks at that limit",
                        self.limit_key(l),
                        self.limit_said(l)
                    ));
                }
                let s = &mut self.steps[i];
                s.status = StepStatus::Running;
                s.rounds += 1;
                s.started_at = Some(at.to_string());
                s.ended_at = None;
                s.reason = None;
                s.running_since = when;
                s.queued = None;
            }
            Event::Returned { step, handover } => {
                let i = self.running(step, "returns")?;
                if self.owner_decision(i) && by != "owner" {
                    return Err(format!(
                        "{step} is the owner's decision: what it returns is his answer, written by owner, not {by}"
                    ));
                }
                let declared = &self.pipeline.steps[i].returns;
                let bad = fields_problems(step, "returns", declared, handover);
                if !bad.is_empty() {
                    return Err(bad.join("; "));
                }
                let s = &mut self.steps[i];
                s.end(StepStatus::Returned, at, when);
                s.handover = Some(handover.clone());
                self.ended_here = true;
            }
            Event::Failed { step, reason } => {
                let i = self.running(step, "fails")?;
                let s = &mut self.steps[i];
                s.end(StepStatus::Failed, at, when);
                s.reason = Some(reason.clone());
                self.ended_here = true;
            }
            Event::Skipped { step, reason } => {
                let i = self.step_index(step)?;
                self.must_be_at(i, "is skipped")?;
                let s = &mut self.steps[i];
                if s.status == StepStatus::Running {
                    return Err(format!(
                        "{step} is running: a running step returns or fails, it is not skipped"
                    ));
                }
                if self.ended_here {
                    return Err(format!(
                        "{step} has {} here: the run moves on from it",
                        s.status.word()
                    ));
                }
                s.status = StepStatus::Skipped;
                s.reason = Some(reason.clone());
                s.ended_at = Some(at.to_string());
                self.ended_here = true;
            }
            Event::Verdict {
                step,
                verdict,
                head,
                note,
                scope_drift,
            } => {
                let i = self.step_index(step)?;
                self.verdict_fits(i, verdict, head.as_deref(), scope_drift.as_deref())?;
                self.steps[i].verdicts.push(Verdict {
                    verdict: verdict.clone(),
                    head: head.clone(),
                    note: note.clone(),
                    scope_drift: scope_drift.clone(),
                    by: by.to_string(),
                    at: at.to_string(),
                });
            }
            Event::Cost { step, usd, note } => {
                if !usd.is_finite() || *usd < 0.0 {
                    return Err(format!("a cost is US dollars, 0 or more, not {usd}"));
                }
                if let Some(step) = step {
                    let i = self.step_index(step)?;
                    self.steps[i].cost_usd = micro(self.steps[i].cost_usd + usd);
                }
                self.costs.push(CostEntry {
                    step: step.clone(),
                    usd: *usd,
                    note: note.clone(),
                    late: false,
                    by: by.to_string(),
                    at: at.to_string(),
                });
            }
            Event::Acknowledged { via, .. } => {
                if by != "owner" {
                    return Err(format!(
                        "acknowledging a record is the owner's: it is written by owner, not {by}"
                    ));
                }
                if !via.as_deref().is_some_and(|v| PERSON_VIAS.contains(&v)) {
                    return Err(format!(
                        "acknowledging a record is a person's act (via {}), not via {}",
                        PERSON_VIAS.join(", "),
                        via.as_deref().unwrap_or("nothing said")
                    ));
                }
            }
            Event::LateCost { step, usd, note } => {
                if !usd.is_finite() || *usd < 0.0 {
                    return Err(format!("a cost is US dollars, 0 or more, not {usd}"));
                }
                let i = self.step_index(step)?;
                if self.steps[i].status == StepStatus::Running {
                    return Err(format!(
                        "{step} is running: a bill for a running round is a cost, not a late_cost"
                    ));
                }
                if self.steps[i].rounds == 0 {
                    return Err(format!(
                        "{step} has not run: a late_cost is a bill for a round that ended"
                    ));
                }
                self.steps[i].cost_usd = micro(self.steps[i].cost_usd + usd);
                self.costs.push(CostEntry {
                    step: Some(step.clone()),
                    usd: *usd,
                    note: note.clone(),
                    late: true,
                    by: by.to_string(),
                    at: at.to_string(),
                });
            }
            Event::Truncated { .. } => {}
            Event::Moved {
                to,
                rule,
                cond,
                reason,
                limit,
                then,
            } => {
                let target = self.position(to)?;
                let from = self.at;
                if let Some(s) = &self.stopped {
                    if target != Position::Done {
                        return Err(format!(
                            "the owner ended the run{}: it goes only to done, not {to}",
                            crate::engine::on_card(&s.card)
                        ));
                    }
                    if let Position::Step(j) = from {
                        if self.steps[j].status == StepStatus::Running {
                            return Err(format!(
                                "{} is still running: it is stopped before the run ends",
                                self.pipeline.steps[j].id
                            ));
                        }
                    }
                    if rule.is_some() || limit.is_some() {
                        return Err(
                            "the owner ended the run: it goes to done by no rule and at no limit"
                                .into(),
                        );
                    }
                    self.moves.push(Move {
                        from,
                        to: target,
                        rule: None,
                        cond: None,
                        reason: reason.clone(),
                        limit: None,
                        then: None,
                        by: by.to_string(),
                        at: at.to_string(),
                    });
                    self.leave(from);
                    self.at = target;
                    self.ended_here = false;
                    self.decided = None;
                    self.card = None;
                    self.parked = None;
                    return Ok(());
                }
                if cond.is_some() && rule.is_none() {
                    return Err(
                        "if names the rule that moved the run: a move with no rule has no if"
                            .into(),
                    );
                }
                if (limit.is_some() || then.is_some())
                    && (limit.is_none() || then.is_none() || reason.is_none())
                {
                    return Err("a move to a limit says why (reason), which limit (limit) and where the run was going (then)".into());
                }
                let parked = match from {
                    Position::Step(j) => self.may_leave(
                        j,
                        target,
                        &Leave {
                            rule: *rule,
                            cond: cond.as_deref(),
                            for_reason: reason.is_some(),
                            limit: limit.as_deref(),
                            then: then.as_deref(),
                        },
                    )?,
                    Position::Ask | Position::Park => {
                        if rule.is_some() {
                            return Err(format!(
                                "the run is at {}, which has no next rules",
                                self.name_of(from)
                            ));
                        }
                        if limit.is_some() {
                            return Err(format!(
                                "the run is at {}: a limit parks a run on its way from a step",
                                self.name_of(from)
                            ));
                        }
                        match self.decided {
                            None => {
                                return Err(format!(
                                    "{}: it moves on only where the owner's decision (a decided event) sends it, and the owner has not decided",
                                    self.waiting()
                                ))
                            }
                            Some(d) if d != target => {
                                return Err(format!(
                                    "the owner decided {}, not {to}",
                                    self.name_of(d)
                                ))
                            }
                            Some(_) => {}
                        }
                        None
                    }
                    Position::Done => return Err("the run is done".into()),
                };
                // The owner let a run a limit parked go on: that limit
                // counts once more.
                if let (Some(p), Position::Step(_)) = (self.parked, target) {
                    let key = self.limit_key(p.limit);
                    *self.grants.entry(key).or_default() += 1;
                }
                self.moves.push(Move {
                    from,
                    to: target,
                    rule: *rule,
                    cond: cond.clone(),
                    reason: reason.clone(),
                    limit: limit.clone(),
                    then: parked.map(|p| p.then),
                    by: by.to_string(),
                    at: at.to_string(),
                });
                self.leave(from);
                self.at = target;
                self.ended_here = false;
                self.decided = None;
                self.card = None;
                self.parked = parked;
            }
            Event::Decided {
                to,
                note,
                card,
                via,
            } => {
                let taken_at = self.at;
                if !matches!(taken_at, Position::Ask | Position::Park) {
                    return Err(format!(
                        "the run is at {}: the owner decides where a run goes while it waits on the owner's card (ask) or is parked (park)",
                        self.name_of(taken_at)
                    ));
                }
                if by != "owner" {
                    return Err(format!(
                        "a decision is the owner's: it is written by owner, not {by}"
                    ));
                }
                let Some(waits_on) = &self.card else {
                    return Err(format!(
                        "{} and waits on no card: a decision is the owner's answer on the card the run waits on",
                        self.waiting()
                    ));
                };
                if card.as_deref() != Some(waits_on.as_str()) {
                    return Err(format!(
                        "the run waits on card {waits_on}: a decision answers it, not {}",
                        card.as_deref().unwrap_or("no card")
                    ));
                }
                if !via.as_deref().is_some_and(|v| PERSON_VIAS.contains(&v)) {
                    return Err(format!(
                        "a decision is a person's answer (via {}), not via {}",
                        PERSON_VIAS.join(", "),
                        via.as_deref().unwrap_or("nothing said")
                    ));
                }
                let target = self.position(to)?;
                if matches!(target, Position::Ask | Position::Park) {
                    return Err(format!(
                        "a decision sends the run to a step or done, not {to}"
                    ));
                }
                self.decided = Some(target);
                self.decisions.push(OwnerDecision {
                    taken_at,
                    to: target,
                    note: note.clone(),
                    card: card.clone(),
                    via: via.clone(),
                    by: by.to_string(),
                    at: at.to_string(),
                });
            }
            Event::Card { card } => {
                let waits = match self.at {
                    Position::Ask | Position::Park => true,
                    Position::Step(i) => {
                        self.owner_decision(i) && self.steps[i].status == StepStatus::Running
                    }
                    Position::Done => false,
                };
                if !waits {
                    return Err(format!(
                        "the run is at {}: a decision card is filed for a run that waits on the owner (at ask or park) or for an owner decision step while it runs",
                        self.name_of(self.at)
                    ));
                }
                self.card = Some(card.clone());
            }
            Event::Stopped { card, via, note } => {
                if by != "owner" {
                    return Err(format!(
                        "ending a run is the owner's: it is written by owner, not {by}"
                    ));
                }
                if !via.as_deref().is_some_and(|v| PERSON_VIAS.contains(&v)) {
                    return Err(format!(
                        "ending a run is a person's answer (via {}), not via {}",
                        PERSON_VIAS.join(", "),
                        via.as_deref().unwrap_or("nothing said")
                    ));
                }
                if let Some(s) = &self.stopped {
                    return Err(format!(
                        "the owner ended the run already{}",
                        crate::engine::card_comma(&s.card)
                    ));
                }
                self.stopped = Some(Stop {
                    card: card.clone(),
                    via: via.clone(),
                    note: note.clone(),
                    by: by.to_string(),
                    at: at.to_string(),
                });
            }
        }
        Ok(())
    }

    /// The running step `step`, the one the run is at.
    fn running(&self, step: &str, what: &str) -> Result<usize, String> {
        let i = self.step_index(step)?;
        self.must_be_at(i, what)?;
        if self.steps[i].status != StepStatus::Running {
            return Err(format!(
                "{step} is not running: a step {what} after it starts"
            ));
        }
        Ok(i)
    }

    /// The run leaves `from`: a step that waited there for a shared agent's
    /// job waits no more (its job is cancelled by the run engine's sweep).
    fn leave(&mut self, from: Position) {
        if let Position::Step(j) = from {
            self.steps[j].queued = None;
        }
    }

    /// Where `to` names: a step (by its id), ask, park or done.
    fn position(&self, to: &str) -> Result<Position, String> {
        Ok(match to {
            "ask" => Position::Ask,
            "park" => Position::Park,
            "done" => Position::Done,
            id => Position::Step(
                self.step_index(id)
                    .map_err(|e| format!("{e}; a run moves to a step, ask, park or done"))?,
            ),
        })
    }

    /// How the run waits, at ask or park.
    fn waiting(&self) -> &'static str {
        if self.at == Position::Park {
            "the run is parked with the product agent"
        } else {
            "the run waits on the owner's decision card"
        }
    }

    /// The first of step `j`'s `next` rules that holds for what it returned
    /// in the round that just ended; none when none does, or when its rules
    /// do not count yet (a checkpoint that only records).
    fn rule_that_holds(&self, j: usize) -> Option<usize> {
        let p = &self.pipeline.steps[j];
        if !rules_count(&p.kind) {
            return None;
        }
        let h = self.steps[j].handover.as_ref()?;
        p.next.iter().position(|r| holds(r, h))
    }

    /// Whether the run may move from step `j` to `target`, as `mv` says it
    /// moves (by a rule, for the engine's own reason, at a limit); why not
    /// otherwise. When a limit parks it, the limit and where it was going.
    fn may_leave(&self, j: usize, target: Position, mv: &Leave) -> Result<Option<Parked>, String> {
        let p = &self.pipeline.steps[j];
        let id = &p.id;
        let status = self.steps[j].status;
        let to = self.name_of(target);
        if !self.ended_here {
            if status == StepStatus::Running {
                return Err(format!("{id} is still running: it returns, fails or is skipped before the run moves on"));
            }
            if !mv.for_reason || mv.rule.is_some() {
                return Err(format!("{id} has not run since the run got to it: it starts, or is skipped, before the run moves on"));
            }
            // not started here: the engine may still park it (a limit
            // reached since the run got here)
            return self.engine_move(j, target, mv, Position::Step(j));
        }
        let next = if j + 1 < self.steps.len() {
            Position::Step(j + 1)
        } else {
            Position::Done
        };
        if status == StepStatus::Failed {
            let goes = match p.unmatched {
                Unmatched::Park => Position::Park,
                Unmatched::Ask => Position::Ask,
            };
            if mv.rule.is_some() {
                return Err(format!(
                    "{id} failed: next rules apply to what a step returned, and the run goes to its unmatched, {}",
                    self.name_of(goes)
                ));
            }
            if target != goes {
                return Err(format!(
                    "{id} failed, so the run goes to its unmatched, {}, not {to}",
                    self.name_of(goes)
                ));
            }
            if mv.limit.is_some() {
                return Err(format!("{id} failed: a limit parks a run on its way to a step, and the run goes to its unmatched"));
            }
            return Ok(None);
        }
        let first = if status == StepStatus::Returned {
            self.rule_that_holds(j)
        } else {
            None
        };
        if let Some(r) = mv.rule {
            if status == StepStatus::Skipped {
                return Err(format!(
                    "{id} was skipped: next rules apply to what a step returned, and the run goes on to {}",
                    self.name_of(next)
                ));
            }
            let Some(found) = p.next.get(r) else {
                return Err(format!(
                    "{id} has {} next rule{}: there is no next[{r}]",
                    p.next.len(),
                    if p.next.len() == 1 { "" } else { "s" }
                ));
            };
            let goes = place(found.to);
            if goes != target {
                return Err(format!(
                    "{id}'s next[{r}] goes to {}, not {to}",
                    self.name_of(goes)
                ));
            }
            match mv.cond {
                None => {
                    return Err(format!(
                        "a move by a rule names it: {id}'s next[{r}] is if {}",
                        cond(found)
                    ))
                }
                Some(c) if c != cond(found) => {
                    return Err(format!(
                        "{id}'s next[{r}] is if {}, not if {c}",
                        cond(found)
                    ))
                }
                Some(_) => {}
            }
            if !rules_count(&p.kind) {
                return Err(format!(
                    "{id} only records its call: its next rules do not count yet, and the run goes on to {}",
                    self.name_of(next)
                ));
            }
            match first {
                Some(k) if k == r => {}
                Some(k) if k < r => {
                    return Err(format!(
                    "{id}'s next[{k}] ({}) holds first: the first rule that holds moves the run",
                    cond(&p.next[k])
                ))
                }
                _ => {
                    let got = self.steps[j]
                        .handover
                        .as_ref()
                        .and_then(|h| h.get(&found.field))
                        .map_or_else(|| "nothing".to_string(), shown);
                    return Err(format!(
                        "{id}'s next[{r}] ({}) does not hold: {id} returned {}: {got}",
                        cond(found),
                        found.field
                    ));
                }
            }
            self.may_enter(j, Some(r), target)?;
            return Ok(None);
        }
        if mv.for_reason {
            return self.engine_move(j, target, mv, self.would_go(j).0);
        }
        if let Some(k) = first {
            return Err(format!(
                "{id}'s next[{k}] ({}) holds for what {id} returned: the run moves by it, to {}",
                cond(&p.next[k]),
                self.name_of(place(p.next[k].to))
            ));
        }
        if target != next {
            return Err(format!(
                "{id} goes on to {}, the next step in the file (done after the last), not {to}: the run moves elsewhere only by one of {id}'s next rules, or for the engine's own reason (a limit) to ask or park",
                self.name_of(next)
            ));
        }
        self.may_enter(j, None, target)?;
        Ok(None)
    }

    /// A move from step `j` into step `target` (by rule `rule`, or in file
    /// order) is refused at a limit: a back-edge whose limit is used up, or
    /// a run at its budget or active-time cap. The run parks there instead.
    fn may_enter(&self, j: usize, rule: Option<usize>, target: Position) -> Result<(), String> {
        let Position::Step(t) = target else {
            return Ok(());
        };
        let to = self.name_of(target);
        if let Some(r) = rule {
            if let Some((l, used, may)) = self.back_edge(j, r) {
                if used >= may {
                    return Err(format!(
                        "{}'s next[{r}] ({}) goes back to {to}, but {}: the run parks at that limit ({}) until the owner lets it go on",
                        self.pipeline.steps[j].id,
                        self.cond_of(j, r),
                        self.limit_said(l),
                        self.limit_key(l)
                    ));
                }
            }
        }
        if let Some(l) = self.limit_before(t) {
            return Err(format!(
                "the run is at a limit ({}) - {}: it does not move on to {to}, it parks at that limit until the owner lets it go on",
                self.limit_key(l),
                self.limit_said(l)
            ));
        }
        Ok(())
    }

    /// A move from step `j` to ask or park for the engine's own reason,
    /// the run on its way to `going`. When that reason is a limit, it goes
    /// to ask, the limit is reached, and `then` is `going`, a step.
    fn engine_move(
        &self,
        j: usize,
        target: Position,
        mv: &Leave,
        going: Position,
    ) -> Result<Option<Parked>, String> {
        let to = self.name_of(target);
        if !matches!(target, Position::Ask | Position::Park) {
            return Err(format!(
                "a move for the engine's own reason goes to ask or park, not {to}"
            ));
        }
        let (Some(key), Some(then)) = (mv.limit, mv.then) else {
            return Ok(None);
        };
        let Some(l) = self.limit_named(key) else {
            return Err(format!(
                "\"{key}\" is not a limit this run's pipeline sets (limits.budget_usd, limits.active_time, limits.back_edges, steps.<id>.max_rounds, steps.<id>.next[<n>].limit)"
            ));
        };
        if target != Position::Ask {
            return Err(format!(
                "a limit parks the run at ask, on the owner's card, not {to}"
            ));
        }
        let then = self.position(then)?;
        if !matches!(going, Position::Step(_)) {
            return Err(format!(
                "{} goes to {}, which spends nothing: a limit parks a run on its way to a step",
                self.pipeline.steps[j].id,
                self.name_of(going)
            ));
        }
        if then != going {
            return Err(format!(
                "the run is on its way to {}, not {}: then says where it was going",
                self.name_of(going),
                self.name_of(then)
            ));
        }
        let reached = match l {
            Limit::Budget | Limit::ActiveTime => match then {
                Position::Step(t) => self.reached(l, t),
                _ => false,
            },
            _ => {
                self.ended_here
                    && self
                        .would_go(j)
                        .1
                        .and_then(|r| self.back_edge(j, r))
                        .is_some_and(|(x, used, may)| x == l && used >= may)
            }
        };
        if !reached {
            return Err(format!(
                "the run has not reached {key}: {}",
                self.limit_said(l)
            ));
        }
        Ok(Some(Parked { limit: l, then }))
    }

    /// The state as JSON: what `cel pipeline run show --json` prints.
    pub fn to_json(&self) -> Value {
        let opt = |s: &Option<String>| s.clone().map_or(Value::Null, Value::String);
        let steps: Vec<Value> = self
            .pipeline
            .steps
            .iter()
            .zip(&self.steps)
            .enumerate()
            .map(|(i, (p, s))| {
                let verdicts: Vec<Value> = s
                    .verdicts
                    .iter()
                    .map(|v| {
                        serde_json::json!({"verdict": v.verdict, "head": opt(&v.head),
                            "note": opt(&v.note), "scope_drift": opt(&v.scope_drift),
                            "by": v.by, "at": v.at})
                    })
                    .collect();
                let (kind, lifespan, owner) = p.kind.words();
                let takes: Vec<Value> = p
                    .takes
                    .iter()
                    .map(|f| {
                        let given = self.given(i, &f.name);
                        serde_json::json!({
                            "name": f.name, "type": f.ty.to_string(),
                            "value": given.as_ref().map_or(Value::Null, |(v, _)| v.clone()),
                            "from": given.map(|(_, from)| from.map_or("input", |j| self.pipeline.steps[j].id.as_str()).to_string()),
                        })
                    })
                    .collect();
                let returns: Vec<Value> = p
                    .returns
                    .iter()
                    .map(|f| serde_json::json!({"name": f.name, "type": f.ty.to_string()}))
                    .collect();
                let next: Vec<Value> = p
                    .next
                    .iter()
                    .enumerate()
                    .map(|(r, rule)| {
                        let back = self.back_edge(i, r);
                        serde_json::json!({
                            "if": cond(rule), "to": self.name_of(place(rule.to)), "limit": rule.limit,
                            "back_edge": matches!(rule.to, Target::Step(t) if t <= i),
                            "limit_key": back.map(|(l, _, _)| self.limit_key(l)),
                            "used": back.map(|(_, used, _)| used), "may": back.map(|(_, _, may)| may),
                        })
                    })
                    .collect();
                serde_json::json!({
                    "id": s.id, "name": opt(&p.name), "about": opt(&p.about), "state": s.state_word(),
                    "kind": kind, "lifespan": lifespan, "owner": owner, "agent": self.step_agent(i),
                    "decision": p.kind.decision_json(),
                    "run": match &p.kind { Kind::Script { run } => Value::from(run.clone()), _ => Value::Null },
                    "runs_on": p.runs_on.to_json(), "when_paths": p.when_paths,
                    "rounds": s.rounds, "max_rounds": p.max_rounds, "budget_usd": p.budget_usd,
                    "timeout_secs": self.pipeline.timeout_minutes(i).map(|m| i64::from(m) * 60),
                    "cost_usd": s.cost_usd, "active_secs": s.active_secs,
                    "started_at": opt(&s.started_at), "ended_at": opt(&s.ended_at),
                    "queued": s.queued.as_ref().map(|q| serde_json::json!({"agent": q.agent, "inbox": q.inbox, "since": q.at})),
                    "reason": opt(&s.reason),
                    "takes": takes, "returns": returns,
                    "handover": s.handover.clone().map_or(Value::Null, Value::Object),
                    "verdicts": verdicts,
                    "next": next,
                    "unmatched": match p.unmatched { Unmatched::Park => "park", Unmatched::Ask => "ask" },
                })
            })
            .collect();
        let moves: Vec<Value> = self
            .moves
            .iter()
            .map(|m| {
                serde_json::json!({"from": self.name_of(m.from), "to": self.name_of(m.to),
                    "rule": m.rule, "if": opt(&m.cond), "reason": opt(&m.reason),
                    "limit": opt(&m.limit), "then": m.then.map(|p| self.name_of(p).to_string()),
                    "by": m.by, "at": m.at})
            })
            .collect();
        let decisions: Vec<Value> = self
            .decisions
            .iter()
            .map(|d| {
                serde_json::json!({"taken_at": self.name_of(d.taken_at), "to": self.name_of(d.to),
                    "note": opt(&d.note), "by": d.by, "at": d.at})
            })
            .collect();
        let costs: Vec<Value> = self
            .costs
            .iter()
            .map(|c| {
                serde_json::json!({"step": opt(&c.step), "usd": c.usd, "note": opt(&c.note),
                    "late": c.late, "by": c.by, "at": c.at})
            })
            .collect();
        serde_json::json!({
            "product": self.product, "id": self.id, "status": self.status(),
            "at": match self.at { Position::Step(i) => Value::from(self.pipeline.steps[i].id.clone()), _ => Value::Null },
            "start": self.start, "input": self.input,
            "adopted": self.adopted.as_ref().map(|a| serde_json::json!({
                "pr": a.pr, "head": a.head, "review": a.review, "checks": a.checks, "events": a.events,
            })),
            "a2a": self.a2a.as_ref().map(A2aTask::to_json),
            "created_at": self.created_at, "created_by": self.created_by,
            "updated_at": self.updated_at, "events": self.events,
            "cost_usd": self.cost_usd(), "budget_usd": self.pipeline.limits.budget_usd,
            "active_secs": self.active_secs(),
            "active_time_secs": i64::from(self.pipeline.limits.active_minutes) * 60,
            "limits": {
                "budget_usd": self.budget_now(),
                "active_time_secs": self.active_cap_now(),
                "back_edges": self.back_edge_use(Limit::BackEdges).map(|(used, may)| serde_json::json!({"used": used, "may": may})),
            },
            "steps": steps, "moves": moves, "decisions": decisions, "costs": costs,
            "problems": self.problems,
            "halted": self.halted_why(),
            "halt_card": self.halt.as_ref().and_then(|h| h.card.clone()),
            "card": self.card,
            "parked_at": self.parked.map(|p| self.limit_key(p.limit)),
            "grants": self.grants,
            "log": self.log,
        })
    }

    /// Counts each running round's active time up to `now` (epoch seconds),
    /// for the state as read then. Nothing is applied to a settled state.
    fn settle(&mut self, now: i64) {
        for s in &mut self.steps {
            if let Some(a) = s.running_since.take() {
                s.active_secs += (now - a).max(0);
            }
        }
    }
}

/// How a move leaves a step: by a rule (and that rule's `if`), for the
/// engine's own reason, at a limit (and where the run was going).
struct Leave<'a> {
    rule: Option<usize>,
    cond: Option<&'a str>,
    for_reason: bool,
    limit: Option<&'a str>,
    then: Option<&'a str>,
}

/// `42m`, `1h05m`, `3h`; under a minute, seconds.
pub(crate) fn dur(secs: i64) -> String {
    if secs < 60 {
        return format!("{secs}s");
    }
    let (h, m) = (secs / 3600, secs % 3600 / 60);
    match (h, m) {
        (0, m) => format!("{m}m"),
        (h, 0) => format!("{h}h"),
        (h, m) => format!("{h}h{m:02}m"),
    }
}

/// Where a `next` rule's `to` sends the run.
fn place(t: Target) -> Position {
    match t {
        Target::Step(k) => Position::Step(k),
        Target::Ask => Position::Ask,
        Target::Park => Position::Park,
        Target::Done => Position::Done,
    }
}

/// Does `rule`'s `if` hold for what a step handed over? A text value is
/// compared as it is; a number or true/false as the value it writes.
fn holds(rule: &Rule, handover: &Map<String, Value>) -> bool {
    let equal = handover.get(&rule.field).is_some_and(|v| match v {
        Value::String(s) => *s == rule.value,
        v => serde_json::from_str::<Value>(&rule.value).is_ok_and(|w| w == *v),
    });
    equal != rule.negate
}

/// Whether a step's `next` rules move the run: not a checkpoint's while it
/// only records its call (docs/pipelines.md).
fn rules_count(kind: &Kind) -> bool {
    !matches!(kind, Kind::Decision(Decision::Checkpoint { mode, .. }) if mode == "record-only")
}

impl StepState {
    fn end(&mut self, status: StepStatus, at: &str, when: Option<i64>) {
        if let (Some(a), Some(b)) = (self.running_since.take(), when) {
            self.active_secs += (b - a).max(0);
        }
        self.status = status;
        self.ended_at = Some(at.to_string());
    }
}

/// Every way `given` differs from the fields `step` declares: one missing,
/// one it does not declare, one of the wrong type.
pub(crate) fn fields_problems(
    step: &str,
    verb: &str,
    declared: &[Field],
    given: &Map<String, Value>,
) -> Vec<String> {
    let mut out = Vec::new();
    for f in declared {
        match given.get(&f.name) {
            None => out.push(format!(
                "{step} {verb} {} ({}), and it is missing",
                f.name, f.ty
            )),
            Some(v) => {
                if let Err(why) = fits(&f.ty, v) {
                    out.push(format!("{step} {verb} {} as {why}", f.name));
                }
            }
        }
    }
    for k in given.keys() {
        if !declared.iter().any(|f| &f.name == k) {
            let names: Vec<&str> = declared.iter().map(|f| f.name.as_str()).collect();
            out.push(format!(
                "{k} is not a field {step} {verb} (it {verb}: {})",
                if names.is_empty() {
                    "none".to_string()
                } else {
                    names.join(", ")
                }
            ));
        }
    }
    out
}

/// Short words for a JSON value, for saying what it is not.
fn shown(v: &Value) -> String {
    match v {
        Value::Null => "nothing".into(),
        Value::Bool(b) => b.to_string(),
        Value::Number(n) => n.to_string(),
        Value::String(s) if s.chars().count() > 40 => {
            format!("\"{}...\"", s.chars().take(40).collect::<String>())
        }
        Value::String(s) => format!("\"{s}\""),
        Value::Array(_) => "a list".into(),
        Value::Object(_) => "a mapping".into(),
    }
}

fn has_text(v: &Value, keys: &[&str]) -> bool {
    keys.iter().all(|k| {
        v.get(*k)
            .and_then(Value::as_str)
            .is_some_and(|s| !s.trim().is_empty())
    })
}

/// Does `v` hold what a field of type `ty` holds? Err says what it should
/// be, and what it is.
pub(crate) fn fits(ty: &Ty, v: &Value) -> Result<(), String> {
    match ty {
        Ty::List(inner) => match v {
            Value::Array(a) => {
                for (i, x) in a.iter().enumerate() {
                    fits(inner, x).map_err(|e| format!("a list whose [{i}] should be {e}"))?;
                }
                Ok(())
            }
            _ => Err(format!("a list of {inner}, not {}", shown(v))),
        },
        Ty::Choice(words) => match v.as_str() {
            Some(s) if words.iter().any(|w| w == s) => Ok(()),
            _ => Err(format!("one of {}, not {}", words.join("|"), shown(v))),
        },
        Ty::Named(n) => {
            let text = v.as_str();
            let word = text.filter(|s| !s.trim().is_empty() && !s.contains(char::is_whitespace));
            // A value a command is given as an argument never starts with
            // `-`, which a command would read as an option of its own.
            if matches!(n.as_str(), "ref" | "path" | "pr" | "url")
                && word.is_some_and(|s| s.starts_with('-'))
            {
                return Err(format!(
                    "a {n} that does not start with - (a command would read it as an option), not {}",
                    shown(v)
                ));
            }
            let ok = match n.as_str() {
                "text" => text.is_some(),
                "number" => v.is_number(),
                "usd" => v.as_f64().is_some_and(|x| x >= 0.0),
                "bool" => v.is_boolean(),
                "sha" => word.is_some_and(|s| {
                    (7..=64).contains(&s.len()) && s.bytes().all(|c| c.is_ascii_hexdigit())
                }),
                "ref" | "path" => word.is_some(),
                "glob" => text.is_some_and(|s| !s.trim().is_empty() && !s.contains('\n')),
                "url" => word.is_some_and(|s| s.contains("://")),
                "pr" => word
                    .and_then(|s| s.rsplit_once('#'))
                    .is_some_and(|(r, num)| {
                        !r.is_empty() && !num.is_empty() && num.bytes().all(|c| c.is_ascii_digit())
                    }),
                "criterion" => has_text(v, &["id", "text"]),
                "finding" => has_text(v, &["severity", "text"]),
                "result" => {
                    has_text(v, &["id"])
                        && matches!(
                            v.get("outcome").and_then(Value::as_str),
                            Some("pass" | "fail" | "untraceable")
                        )
                }
                _ => false,
            };
            if ok {
                return Ok(());
            }
            let held = NAMED.iter().find(|(k, _)| k == n).map_or("", |(_, d)| d);
            let shape = match n.as_str() {
                "criterion" => ": a mapping with id and text",
                "finding" => ": a mapping with severity and text (and place)",
                "result" => ": a mapping with id and outcome (pass, fail or untraceable)",
                _ => "",
            };
            let article = if n.starts_with(['a', 'e', 'i', 'o', 'u']) {
                "an"
            } else {
                "a"
            };
            Err(format!("{article} {n} ({held}{shape}), not {}", shown(v)))
        }
    }
}

/// A product's name as a folder name: a word, so it can name no other
/// place.
fn check_product(product: &str) -> Result<(), RunError> {
    if is_word(product) {
        Ok(())
    } else {
        Err(RunError::Unreadable(format!(
            "\"{product}\" is not a product name"
        )))
    }
}

/// `"..."`: a JSON string.
fn js(s: &str) -> String {
    Value::String(s.to_string()).to_string()
}

/// One log line: the envelope (seq, at, by, event) first, then the
/// event's own fields.
fn line(seq: u64, at: &str, by: &str, event: &str, body: &Map<String, Value>) -> String {
    let mut s = format!(
        "{{\"seq\":{seq},\"at\":{},\"by\":{},\"event\":{}",
        js(at),
        js(by),
        js(event)
    );
    for (k, v) in body {
        s.push(',');
        s.push_str(&js(k));
        s.push(':');
        s.push_str(&v.to_string());
    }
    s.push_str("}\n");
    s
}

fn check_by(by: &str) -> Result<(), RunError> {
    if by.trim().is_empty() || by.contains('\n') {
        Err(RunError::Refused(
            "who writes it is one line, not empty (an agent's alias, steward, owner)".into(),
        ))
    } else {
        Ok(())
    }
}

/// Two random bytes as hex, for a run id.
fn salt() -> String {
    let mut b = [0u8; 2];
    let read = fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b));
    if read.is_err() {
        let n = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos())
            .unwrap_or(0)
            ^ std::process::id();
        b = [(n >> 8) as u8, n as u8];
    }
    format!("{:02x}{:02x}", b[0], b[1])
}

/// A run of a product's pipeline: a handle on its record.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Run {
    dir: PathBuf,
    product: String,
    id: String,
}

impl Run {
    pub fn product(&self) -> &str {
        &self.product
    }

    pub fn id(&self) -> &str {
        &self.id
    }

    /// The run's folder: `<ws>/.cel/runs/<product>/<id>/`.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// The workspace the run is in (`<ws>` of `<ws>/.cel/runs/<product>/<id>/`).
    pub fn ws(&self) -> PathBuf {
        self.dir
            .ancestors()
            .nth(4)
            .map(Path::to_path_buf)
            .unwrap_or_default()
    }

    pub fn events_path(&self) -> PathBuf {
        self.dir.join(EVENTS)
    }

    /// Creates a run of the pipeline `doc` (a pipeline file's JSON form) in
    /// the workspace `ws`, started by `start` (one of the pipeline's
    /// `start`) with `input` (exactly the pipeline's `input` fields, each of
    /// its type); `by` is who writes it. The pipeline must be valid: the run
    /// keeps it as it is now. The run is at its first step, not started.
    /// It is made under its product's lock ([`Creating`]). A run another
    /// app asks for over A2A names its task: [`Run::create_for`].
    pub fn create(
        ws: &Path,
        doc: &Value,
        start: &str,
        input: Map<String, Value>,
        by: &str,
    ) -> Result<Run, RunError> {
        Run::create_for(ws, doc, start, input, by, None)
    }

    /// [`Run::create`], naming the A2A task it is started for: a run
    /// started by [`A2A`] names one, and no other run does.
    pub fn create_for(
        ws: &Path,
        doc: &Value,
        start: &str,
        input: Map<String, Value>,
        by: &str,
        a2a: Option<&A2aTask>,
    ) -> Result<Run, RunError> {
        check_by(by)?;
        let p = check(doc, None).map_err(RunError::Pipeline)?;
        if !p.start.iter().any(|s| s == start) {
            return Err(RunError::Refused(format!(
                "{}'s pipeline is started by {}, not {start}",
                p.product,
                p.start.join(" or ")
            )));
        }
        match (start == A2A, a2a) {
            (true, None) => {
                return Err(RunError::Refused(
                    "a run started by a2a names the A2A task it is started for".into(),
                ))
            }
            (false, Some(_)) => {
                return Err(RunError::Refused(format!(
                "only a run started by a2a names an A2A task, and this one is started by {start}"
            )))
            }
            _ => {}
        }
        let bad = fields_problems("the run", "takes", &p.input, &input);
        if !bad.is_empty() {
            return Err(RunError::Refused(format!("its input: {}", bad.join("; "))));
        }
        let mut body = Map::new();
        body.insert("pipeline".into(), doc.clone());
        body.insert("start".into(), start.into());
        body.insert("input".into(), Value::Object(input));
        if let Some(t) = a2a {
            body.insert("a2a".into(), t.to_json());
        }
        let held = Creating::take(ws, &p.product)?;
        let at = time::iso_now();
        held.file(&at, &line(1, &at, by, "run_created", &body))
    }

    /// The run `id` of `product` in the workspace `ws`.
    pub fn open(ws: &Path, product: &str, id: &str) -> Result<Run, RunError> {
        check_product(product)?;
        if !is_run_id(id) {
            return Err(RunError::Unreadable(format!(
                "\"{id}\" is not a run id (<yymmdd>-<hhmmss>-<4 hex>, as cel pipeline run list shows them)"
            )));
        }
        let dir = runs_dir(ws).join(product).join(id);
        if !dir.join(EVENTS).is_file() {
            return Err(RunError::Unreadable(format!(
                "{product} has no run {id} (no {})",
                dir.join(EVENTS).display()
            )));
        }
        Ok(Run {
            dir,
            product: product.to_string(),
            id: id.to_string(),
        })
    }

    /// Every run in the workspace `ws` - of `product` only, when given -
    /// by product, then oldest first. A run still being made is not one.
    pub fn all(ws: &Path, product: Option<&str>) -> Result<Vec<Run>, RunError> {
        let root = runs_dir(ws);
        let products: Vec<String> = match product {
            Some(p) => {
                check_product(p)?;
                vec![p.to_string()]
            }
            None => {
                let mut v: Vec<String> = fs::read_dir(&root)
                    .into_iter()
                    .flatten()
                    .flatten()
                    .filter_map(|e| e.file_name().into_string().ok())
                    .filter(|n| is_word(n))
                    .collect();
                v.sort();
                v
            }
        };
        let mut out = Vec::new();
        for p in products {
            let mut ids: Vec<String> = fs::read_dir(root.join(&p))
                .into_iter()
                .flatten()
                .flatten()
                .filter_map(|e| e.file_name().into_string().ok())
                .filter(|n| is_run_id(n) && root.join(&p).join(n).join(EVENTS).is_file())
                .collect();
            ids.sort();
            out.extend(ids.into_iter().map(|id| Run {
                dir: root.join(&p).join(&id),
                product: p.clone(),
                id,
            }));
        }
        Ok(out)
    }

    /// The run's state, derived from its whole log, with its halt marker.
    pub fn state(&self) -> Result<RunState, RunError> {
        let path = self.events_path();
        let bytes = fs::read(&path).map_err(|e| match e.kind() {
            io::ErrorKind::NotFound => {
                RunError::Unreadable(format!("{} has no run {}", self.product, self.id))
            }
            _ => io_err("read", &path, &e),
        })?;
        let mut st = replay(&self.product, &self.id, &bytes, false)?;
        st.halt = self.halt()?;
        st.settle(time::epoch_secs());
        Ok(st)
    }

    /// The run's halt marker, `halt.json`, when it has one.
    pub fn halt(&self) -> Result<Option<Halt>, RunError> {
        let path = self.dir.join(HALT);
        let text = match fs::read_to_string(&path) {
            Ok(t) => t,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(io_err("read", &path, &e)),
        };
        // a marker that cannot be read still halts the run: it is there
        let v: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
        let s = |k: &str| v.get(k).and_then(Value::as_str).map(String::from);
        Ok(Some(Halt {
            card: s("card"),
            at: s("at").unwrap_or_default(),
            ended: v.get("ended").and_then(Value::as_bool).unwrap_or(false),
        }))
    }

    /// Writes the run's halt marker whole (`problems` are the ones it was
    /// halted for, kept beside it), or removes it with `None`.
    pub(crate) fn set_halt(&self, h: Option<&Halt>, problems: &[String]) -> Result<(), RunError> {
        let path = self.dir.join(HALT);
        let Some(h) = h else {
            return match fs::remove_file(&path) {
                Err(e) if e.kind() != io::ErrorKind::NotFound => Err(io_err("remove", &path, &e)),
                _ => Ok(()),
            };
        };
        let v =
            serde_json::json!({"card": h.card, "at": h.at, "ended": h.ended, "problems": problems});
        let tmp = self.dir.join(format!(".{HALT}.tmp"));
        fs::write(&tmp, format!("{v}\n")).map_err(|e| io_err("write", &tmp, &e))?;
        fs::rename(&tmp, &path).map_err(|e| io_err("write", &path, &e))
    }

    /// Appends `ev`, written by `by` (an agent's alias, steward, owner):
    /// [`Run::update`] with that one event. Returns its seq.
    pub fn append(&self, by: &str, ev: &Event) -> Result<u64, RunError> {
        self.append_at(by, time::epoch_secs(), ev)
    }

    /// [`Run::append`] at the time `now` (epoch seconds).
    pub fn append_at(&self, by: &str, now: i64, ev: &Event) -> Result<u64, RunError> {
        self.update_at(by, now, |_| Ok::<_, RunError>(vec![ev.clone()]))
            .map(|(_, seq)| seq)
    }

    /// Decides and writes under the run's lock, so no other writer moves
    /// the run in between: takes the lock, derives the state from the whole
    /// log, asks `decide` what to write given it, checks each event in turn
    /// against the state the ones before it leave, and appends them all, in
    /// one write, written by `by`. When any does not fit, nothing is written
    /// and the error says which; when `decide` fails, nothing is written and
    /// its error is returned. A crash in the middle of the write leaves the
    /// events before the torn line, each whole and in order, and the rest
    /// is dropped. Returns the state after them and the last event's seq.
    ///
    /// A HALTED RUN IS NOT WRITTEN TO: while its log has a problem, or it
    /// has a halt marker, this refuses ([`RunError::Halted`]) before
    /// `decide` is asked.
    pub fn update<E, F>(&self, by: &str, decide: F) -> Result<(RunState, u64), E>
    where
        E: From<RunError>,
        F: FnOnce(&RunState) -> Result<Vec<Event>, E>,
    {
        self.update_at(by, time::epoch_secs(), decide)
    }

    /// [`Run::update`] at the time `now` (epoch seconds): the run engine
    /// keeps its own clock, so a test can fix it.
    pub fn update_at<E, F>(&self, by: &str, now: i64, decide: F) -> Result<(RunState, u64), E>
    where
        E: From<RunError>,
        F: FnOnce(&RunState) -> Result<Vec<Event>, E>,
    {
        check_by(by)?;
        self.write_as(now, false, |st| {
            Ok(decide(st)?
                .into_iter()
                .map(|ev| (by.to_string(), ev))
                .collect())
        })
    }

    /// Takes the run's lock and hands `f` the log as it is then; lets go
    /// when `f` returns.
    pub(crate) fn with_lock<T, E, F>(&self, f: F) -> Result<T, E>
    where
        E: From<RunError>,
        F: FnOnce(&mut fs::File, Vec<u8>) -> Result<T, E>,
    {
        let path = self.events_path();
        let mut file = OpenOptions::new()
            .append(true)
            .open(&path)
            .map_err(|e| match e.kind() {
                io::ErrorKind::NotFound => {
                    RunError::Unreadable(format!("{} has no run {}", self.product, self.id))
                }
                _ => io_err("open", &path, &e),
            })?;
        if !lock::lock_within(&file, LOCK_WAIT).map_err(|e| io_err("lock", &path, &e))? {
            return Err(RunError::Busy(format!(
                "another writer has held run {} of {} for {}s",
                self.id,
                self.product,
                LOCK_WAIT.as_secs()
            ))
            .into());
        }
        let bytes = fs::read(&path).map_err(|e| io_err("read", &path, &e))?;
        f(&mut file, bytes)
    }

    /// Is the run done, as the end of its log says? Reads only the log's
    /// last lines: nothing moves a run out of `done`, and after the move
    /// there only bills, verdicts and truncations follow. False when the
    /// tail does not say (then the whole log is read).
    pub fn looks_done(&self) -> bool {
        const TAIL: u64 = 64 * 1024;
        let Ok(mut f) = fs::File::open(self.events_path()) else {
            return false;
        };
        let len = f.metadata().map(|m| m.len()).unwrap_or(0);
        if io::Seek::seek(&mut f, io::SeekFrom::Start(len.saturating_sub(TAIL))).is_err() {
            return false;
        }
        let mut tail = Vec::new();
        if f.read_to_end(&mut tail).is_err() {
            return false;
        }
        let text = String::from_utf8_lossy(&tail);
        for l in text.lines().rev() {
            let Ok(v) = serde_json::from_str::<Value>(l) else {
                continue;
            };
            match v.get("event").and_then(Value::as_str) {
                Some("moved") => return v.get("to").and_then(Value::as_str) == Some("done"),
                Some("cost" | "late_cost" | "verdict" | "truncated") => {}
                _ => return false,
            }
        }
        false
    }

    /// A LAST LINE TORN BY A CRASH, every line before it whole, is dropped
    /// (the file cut back to the end of the line before it) and a
    /// `truncated` event is written in its place, so the run goes on.
    /// Anything else is left as it is. Called under the run's lock, where
    /// no writer is halfway through a line. Returns the log as it is now.
    pub(crate) fn heal(
        &self,
        f: &mut fs::File,
        bytes: Vec<u8>,
        now: i64,
    ) -> Result<Vec<u8>, RunError> {
        if bytes.is_empty() || bytes.last() == Some(&b'\n') {
            return Ok(bytes);
        }
        let start = bytes.iter().rposition(|b| *b == b'\n').map_or(0, |i| i + 1);
        let torn = String::from_utf8_lossy(&bytes[start..]);
        if torn.trim().is_empty() || envelope(&torn).is_ok() || start == 0 {
            return Ok(bytes);
        }
        let mut st = replay(&self.product, &self.id, &bytes[..start], true)?;
        if !st.problems.is_empty() {
            return Ok(bytes);
        }
        let path = self.events_path();
        f.set_len(start as u64)
            .map_err(|e| io_err("truncate", &path, &e))?;
        let ev = Event::Truncated {
            bytes: (bytes.len() - start) as u64,
        };
        let at = not_before(now, &st.updated_at);
        st.take(&ev, "cel", &at).map_err(RunError::Refused)?;
        let l = line(st.last_seq, &at, "cel", ev.name(), &ev.body());
        f.write_all(l.as_bytes())
            .map_err(|e| io_err("append to", &path, &e))?;
        let mut out = bytes[..start].to_vec();
        out.extend_from_slice(l.as_bytes());
        Ok(out)
    }

    /// THE OWNER'S END OF A HALTED RUN ([`crate::engine::end`]): his
    /// `stopped` event, by owner, written as the run's next event after its
    /// good lines, under the run's lock (`f`, its healed `bytes`), though
    /// the record has problems - the one line written to a halted run, so
    /// its record names who ended it. Checked as any event is (a person's
    /// answer, once); the problem lines stay as they are.
    pub(crate) fn write_halted_end(
        &self,
        f: &mut fs::File,
        bytes: &[u8],
        now: i64,
        ev: &Event,
    ) -> Result<(), RunError> {
        if !matches!(ev, Event::Stopped { .. } | Event::Acknowledged { .. }) {
            return Err(RunError::Refused(format!(
                "a halted run is written to only for the owner's end of it or his acknowledgement of its record, not {}",
                ev.name()
            )));
        }
        let mut st = replay(&self.product, &self.id, bytes, true)?;
        let at = not_before(now, &st.updated_at);
        st.take(ev, "owner", &at).map_err(RunError::Refused)?;
        let mut out = String::new();
        if bytes.last().is_some_and(|b| *b != b'\n') {
            out.push('\n');
        }
        out.push_str(&line(st.last_seq, &at, "owner", ev.name(), &ev.body()));
        f.write_all(out.as_bytes())
            .map_err(|e| io_err("append to", &self.events_path(), &e))
    }

    /// [`Run::update_at`], each event with its own writer. Only the run
    /// engine (`engine`) writes the owner's decision (read from his answer
    /// on the run's card) and the move out of `ask` or `park` it makes;
    /// any other writer is refused them.
    pub(crate) fn write_as<E, F>(
        &self,
        now: i64,
        engine: bool,
        decide: F,
    ) -> Result<(RunState, u64), E>
    where
        E: From<RunError>,
        F: FnOnce(&RunState) -> Result<Vec<(String, Event)>, E>,
    {
        let path = self.events_path();
        self.with_lock(|f, bytes| {
            let bytes = self.heal(f, bytes, now)?;
            let mut st = replay(&self.product, &self.id, &bytes, true)?;
            st.halt = self.halt()?;
            if let Some(why) = st.halted_why() {
                return Err(RunError::Halted(format!(
                    "run {} of {} is halted: {why}",
                    self.id, self.product
                ))
                .into());
            }
            let at = not_before(now, &st.updated_at);
            let now = time::parse_iso(&at).unwrap_or(now);
            let mut view = st.clone();
            view.settle(now);
            let events = decide(&view)?;
            let mut out = String::new();
            if !events.is_empty() && bytes.last().is_some_and(|b| *b != b'\n') {
                // the last line is whole but has no newline: the first one
                // written here starts a line of its own
                out.push('\n');
            }
            let n = events.len();
            for (i, (by, ev)) in events.iter().enumerate() {
                check_by(by)?;
                let refuse = |why: String| {
                    RunError::Refused(if n == 1 {
                        why
                    } else {
                        format!("event {} of {n} ({}): {why}", i + 1, ev.name())
                    })
                };
                if matches!(ev, Event::Truncated { .. }) {
                    return Err(refuse("cel writes truncated itself, when it drops a line torn by a crash".into()).into());
                }
                let leaves_wait = matches!(ev, Event::Moved { .. })
                    && matches!(st.at, Position::Ask | Position::Park);
                let answers = match ev {
                    Event::Returned { step, .. } => st
                        .step_index(step)
                        .is_ok_and(|i| st.owner_decision(i)),
                    _ => false,
                };
                let owners = matches!(
                    ev,
                    Event::Decided { .. } | Event::Stopped { .. } | Event::Acknowledged { .. }
                );
                if !engine && (owners || leaves_wait || answers) {
                    return Err(refuse(format!(
                        "{} is the run engine's to write, from the owner's answer on the card the run waits on (cel pipeline tick)",
                        if leaves_wait {
                            "a move out of ask or park"
                        } else if answers {
                            "an owner decision's answer"
                        } else if matches!(ev, Event::Stopped { .. }) {
                            "the owner's end of the run"
                        } else if matches!(ev, Event::Acknowledged { .. }) {
                            "the owner's acknowledgement of a record (cel pipeline run acknowledge)"
                        } else {
                            "the owner's decision"
                        }
                    ))
                    .into());
                }
                let from = st.at;
                st.take(ev, by, &at).map_err(refuse)?;
                let mut body = ev.body();
                if let Event::Moved { .. } = ev {
                    body.insert("from".into(), st.name_of(from).into());
                }
                out.push_str(&line(st.last_seq, &at, by, ev.name(), &body));
            }
            if n > 0 {
                f.write_all(out.as_bytes())
                    .map_err(|e| io_err("append to", &path, &e))?;
            }
            st.settle(now);
            let seq = st.last_seq;
            Ok((st, seq))
        })
    }
}

/// The time `now` as the log writes it, never before `last` (the log's last
/// event): a clock behind the log writes that event's time, so a log's
/// times never go back.
fn not_before(now: i64, last: &str) -> String {
    match time::parse_iso(last) {
        Some(l) if now < l => last.to_string(),
        _ => time::iso_local(now),
    }
}

/// One line of the log: its envelope and the event's own fields.
struct Line {
    seq: u64,
    at: String,
    by: String,
    event: String,
    body: Map<String, Value>,
}

fn envelope(l: &str) -> Result<Line, String> {
    let mut o = match serde_json::from_str::<Value>(l) {
        Ok(Value::Object(o)) => o,
        Ok(_) => return Err("not a JSON object".into()),
        Err(e) => return Err(format!("not JSON ({e})")),
    };
    let seq = o
        .remove("seq")
        .and_then(|v| v.as_u64())
        .ok_or("it has no seq")?;
    let mut text = |k: &str| match o.remove(k) {
        Some(Value::String(s)) if !s.trim().is_empty() => Ok(s),
        _ => Err(format!("it has no {k}")),
    };
    let at = text("at")?;
    let by = text("by")?;
    let event = text("event")?;
    if time::parse_iso(&at).is_none() {
        return Err(format!("its at, \"{at}\", is not a time"));
    }
    Ok(Line {
        seq,
        at,
        by,
        event,
        body: o,
    })
}

/// The state a run's log gives, before a running round's time is counted
/// ([`RunState::settle`]). A last line with no newline is a line still
/// being written, and is left out - unless the log is read under its lock
/// (`locked`), where no writer is halfway through a line, so a torn last
/// line is a crash's and is a problem. Any other line is applied only when
/// it is the next event: its seq one more than the last event's, its `at`
/// not before that event's, and the event fitting the state. Every line
/// that is not is a problem, and the state is derived from the rest.
pub(crate) fn replay(
    product: &str,
    id: &str,
    bytes: &[u8],
    locked: bool,
) -> Result<RunState, RunError> {
    let text = String::from_utf8_lossy(bytes);
    let complete = text.ends_with('\n');
    let lines: Vec<&str> = text.lines().collect();
    let mut st: Option<RunState> = None;
    let mut problems: Vec<String> = Vec::new();
    // the seq each problem sits at: the one its line should have had (the last
    // event's, plus one), whatever it claims. An acknowledgement from seq N accepts
    // the problems at N and after, the ones before it stay
    let mut keys: Vec<u64> = Vec::new();
    for (n, l) in lines.iter().enumerate() {
        if l.trim().is_empty() {
            continue;
        }
        let last = n + 1 == lines.len();
        let Line {
            seq,
            at,
            by,
            event,
            body,
        } = match envelope(l) {
            Ok(e) => e,
            Err(_) if last && !complete && !locked => continue,
            Err(why) if last && !complete => {
                keys.push(st.as_ref().map_or(1, |s| s.last_seq + 1));
                problems.push(format!(
                    "line {}: the log ends partway through it ({why}): its writer stopped before finishing it, as in a crash",
                    n + 1
                ));
                continue;
            }
            Err(why) => {
                keys.push(st.as_ref().map_or(1, |s| s.last_seq + 1));
                problems.push(format!("line {}: {why}", n + 1));
                continue;
            }
        };
        let Some(s) = st.as_mut() else {
            if event != "run_created" {
                return Err(RunError::Unreadable(format!(
                    "run {id} of {product}: its first event is {event}, not run_created"
                )));
            }
            if seq != 1 {
                return Err(RunError::Unreadable(format!(
                    "run {id} of {product}: its run_created is seq {seq}, not 1"
                )));
            }
            st = Some(created(product, id, &at, &by, &body)?);
            continue;
        };
        let place = format!("line {} (seq {seq})", n + 1);
        if seq != s.last_seq + 1 {
            keys.push(s.last_seq + 1);
            problems.push(format!(
                "{place}: its seq should be {}, one more than the event before it",
                s.last_seq + 1
            ));
            continue;
        }
        if let (Some(t), Some(before)) = (time::parse_iso(&at), time::parse_iso(&s.updated_at)) {
            if t < before {
                keys.push(s.last_seq + 1);
                problems.push(format!(
                    "{place}: its at, {at}, is before the event before it ({}): a log's times never go back",
                    s.updated_at
                ));
                continue;
            }
        }
        // Only the first events of a run adopt made are marked adopted:
        // each of them, up to the first event that is not.
        let marked = body.get("adopted").is_some_and(|v| !v.is_null());
        let adopting = s.adopted.as_ref().is_some_and(|a| a.events == s.events);
        if marked && !adopting {
            keys.push(s.last_seq + 1);
            problems.push(format!(
                "{place}: it is marked adopted, but only the first events of a run that cel pipeline adopt made are: none after an event that is not, and none of a run started another way"
            ));
            continue;
        }
        let from = s.name_of(s.at).to_string();
        match Event::parse(&event, &body).and_then(|ev| s.take(&ev, &by, &at).map(|()| ev)) {
            Ok(ev) => {
                // the owner's acknowledgement: the problems before this line, from its
                // seq on, are accepted as they are; no line is changed (docs/pipelines.md)
                if let Event::Acknowledged { from, .. } = &ev {
                    let mut k = keys.iter();
                    problems.retain(|_| k.next().is_some_and(|key| key < from));
                    keys.retain(|key| key < from);
                }
                if marked {
                    if let Some(a) = s.adopted.as_mut() {
                        a.events += 1;
                    }
                }
                s.log.push(logged(seq, &at, &by, &event, &body, &from));
            }
            Err(why) => {
                keys.push(s.last_seq + 1);
                problems.push(format!("{place}: {why}"));
            }
        }
    }
    let mut st = st.ok_or_else(|| {
        RunError::Unreadable(format!("run {id} of {product}: its log holds no event"))
    })?;
    st.problems = problems;
    st.problem_seqs = keys;
    Ok(st)
}

/// The state a run_created event starts a run in.
fn created(
    product: &str,
    id: &str,
    at: &str,
    by: &str,
    body: &Map<String, Value>,
) -> Result<RunState, RunError> {
    let bad = |why: String| RunError::Unreadable(format!("run {id} of {product}: {why}"));
    let doc = body
        .get("pipeline")
        .ok_or_else(|| bad("its run_created has no pipeline".into()))?;
    let pipeline = check(doc, None).map_err(|ps| {
        let ps: Vec<String> = ps.iter().map(ToString::to_string).collect();
        bad(format!(
            "the pipeline it was created with does not validate now: {}",
            ps.join("; ")
        ))
    })?;
    if pipeline.product != product {
        return Err(bad(format!(
            "its pipeline is {}'s, but the run is filed under {product}",
            pipeline.product
        )));
    }
    let start = body
        .get("start")
        .and_then(Value::as_str)
        .ok_or_else(|| bad("its run_created has no start".into()))?
        .to_string();
    let input = match body.get("input") {
        Some(Value::Object(i)) => i.clone(),
        _ => return Err(bad("its run_created has no input".into())),
    };
    let steps = pipeline
        .steps
        .iter()
        .map(|s| StepState {
            id: s.id.clone(),
            status: StepStatus::Pending,
            rounds: 0,
            handover: None,
            reason: None,
            verdicts: Vec::new(),
            cost_usd: 0.0,
            started_at: None,
            ended_at: None,
            active_secs: 0,
            running_since: None,
            queued: None,
            inbox: None,
        })
        .collect();
    let adopted = match body.get("adopted") {
        None | Some(Value::Null) => None,
        Some(a) => {
            let s = |k: &str| a.get(k).and_then(Value::as_str).map(String::from);
            match (s("pr"), s("head")) {
                (Some(pr), Some(head)) => Some(Adopted {
                    pr,
                    head,
                    review: s("review").unwrap_or_default(),
                    checks: s("checks"),
                    events: 1,
                }),
                _ => {
                    return Err(bad(
                        "its run_created says it was adopted, but names no pr and head".into(),
                    ))
                }
            }
        }
    };
    let a2a = match body.get("a2a") {
        None | Some(Value::Null) => None,
        Some(a) => {
            let s = |k: &str| {
                a.get(k)
                    .and_then(Value::as_str)
                    .filter(|v| !v.trim().is_empty())
                    .map(String::from)
            };
            match (s("peer"), s("task"), s("context")) {
                (Some(peer), Some(task), Some(context)) if start == A2A => {
                    Some(A2aTask {
                        peer,
                        task,
                        context,
                    })
                }
                _ => return Err(bad(format!(
                    "its run_created names an A2A task, but not its peer, task and context, or the run is started by {start}, not a2a"
                ))),
            }
        }
    };
    Ok(RunState {
        product: product.to_string(),
        id: id.to_string(),
        pipeline,
        start,
        input,
        created_at: at.to_string(),
        created_by: by.to_string(),
        updated_at: at.to_string(),
        events: 1,
        last_seq: 1,
        at: Position::Step(0),
        steps,
        moves: Vec::new(),
        decisions: Vec::new(),
        costs: Vec::new(),
        problems: Vec::new(),
        problem_seqs: Vec::new(),
        grants: BTreeMap::new(),
        card: None,
        parked: None,
        halt: None,
        stopped: None,
        log: vec![logged(1, at, by, "run_created", body, "")],
        adopted,
        a2a,
        ended_here: false,
        decided: None,
    })
}

/// One event as the run's `log` lists it: its envelope and its own short
/// fields, never a body (a handover, the pipeline, the input); a move with
/// where it left (`from`).
fn logged(
    seq: u64,
    at: &str,
    by: &str,
    event: &str,
    body: &Map<String, Value>,
    from: &str,
) -> Value {
    const SHORT: &[&str] = &[
        "step",
        "to",
        "rule",
        "if",
        "reason",
        "limit",
        "then",
        "usd",
        "note",
        "verdict",
        "head",
        "scope_drift",
        "agent",
        "inbox",
        "card",
        "via",
        "start",
        "bytes",
    ];
    let mut o = Map::new();
    o.insert("seq".into(), seq.into());
    o.insert("at".into(), at.into());
    o.insert("by".into(), by.into());
    o.insert("event".into(), event.into());
    if event == "moved" {
        o.insert("from".into(), from.into());
    }
    for k in SHORT {
        if let Some(v) = body.get(*k) {
            o.insert((*k).into(), v.clone());
        }
    }
    Value::Object(o)
}

/// THE LOCK A PRODUCT'S NEW RUNS ARE MADE UNDER: an exclusive `flock` on
/// `<ws>/.cel/runs/<product>/.create.lock`, an empty file. A run's record is
/// filed only by its holder ([`Run::create`], [`Adopting::file`]), so a
/// product's runs are made one at a time, and while it is held no run of
/// the product appears. A write to a run that is there already takes that
/// run's own lock, not this one.
pub(crate) struct Creating {
    base: PathBuf,
    product: String,
    _held: fs::File,
}

impl Creating {
    /// Takes the lock `product`'s new runs are made under, waiting for
    /// whoever holds it as a writer waits for a run's lock.
    pub(crate) fn take(ws: &Path, product: &str) -> Result<Creating, RunError> {
        check_product(product)?;
        let base = runs_dir(ws).join(product);
        let path = base.join(CREATE_LOCK);
        let f = lock::open_append(&path).map_err(|e| io_err("open", &path, &e))?;
        if !lock::lock_within(&f, LOCK_WAIT).map_err(|e| io_err("lock", &path, &e))? {
            return Err(RunError::Busy(format!(
                "another writer has been making a run of {product} for {}s",
                LOCK_WAIT.as_secs()
            )));
        }
        Ok(Creating {
            base,
            product: product.to_string(),
            _held: f,
        })
    }

    /// Makes a new run's folder under the product's, its id from `at` (the
    /// time on its first line), and writes `log` there as its record.
    /// Written whole and renamed in: a reader or writer finds the log
    /// complete, or no log (a run still being made, which none counts).
    fn file(&self, at: &str, log: &str) -> Result<Run, RunError> {
        let stamp: String = format!(
            "{}{}{}-{}{}{}",
            &at[2..4],
            &at[5..7],
            &at[8..10],
            &at[11..13],
            &at[14..16],
            &at[17..19]
        );
        let mut tries = 0;
        let (dir, id) = loop {
            let id = format!("{stamp}-{}", salt());
            let dir = self.base.join(&id);
            match fs::create_dir(&dir) {
                Ok(()) => break (dir, id),
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists && tries < 64 => tries += 1,
                Err(e) => return Err(io_err("create", &dir, &e)),
            }
        };
        let tmp = dir.join(format!(".{EVENTS}.tmp"));
        fs::write(&tmp, log).map_err(|e| io_err("write", &tmp, &e))?;
        let path = dir.join(EVENTS);
        fs::rename(&tmp, &path).map_err(|e| io_err("write", &path, &e))?;
        Ok(Run {
            dir,
            product: self.product.clone(),
            id,
        })
    }
}

/// A RUN BEING ADOPTED from an open PR (`cel pipeline adopt`,
/// [`crate::adopt`]): its record, built in memory. Each event is checked
/// against the state the ones before it leave, exactly as a write to a run
/// is ([`RunState::take`]), and its line is marked `adopted`; nothing is on
/// disk until [`Adopting::file`] writes the whole record at once, so a run
/// is adopted whole or not at all, and a dry run is the same record never
/// filed.
pub(crate) struct Adopting {
    st: RunState,
    at: String,
    log: String,
}

impl Adopting {
    /// Begins the record of a run of the pipeline `doc`, adopted from
    /// `from` with `input`, written by `by` at `now` (epoch seconds): its
    /// `run_created`. The pipeline must be valid and the input its own, as
    /// for [`Run::create`].
    pub(crate) fn begin(
        doc: &Value,
        input: Map<String, Value>,
        from: &Adopted,
        by: &str,
        now: i64,
    ) -> Result<Adopting, RunError> {
        check_by(by)?;
        let p = check(doc, None).map_err(RunError::Pipeline)?;
        let bad = fields_problems("the run", "takes", &p.input, &input);
        if !bad.is_empty() {
            return Err(RunError::Refused(format!("its input: {}", bad.join("; "))));
        }
        let at = time::iso_local(now);
        let mut body = Map::new();
        body.insert("pipeline".into(), doc.clone());
        body.insert("start".into(), ADOPT.into());
        body.insert("input".into(), Value::Object(input));
        body.insert(
            "adopted".into(),
            serde_json::json!({
                "pr": from.pr, "head": from.head, "review": from.review, "checks": from.checks,
            }),
        );
        let st = created(&p.product, "", &at, by, &body)?;
        let log = line(1, &at, by, "run_created", &body);
        Ok(Adopting { st, at, log })
    }

    /// The run as the events taken so far leave it.
    pub(crate) fn state(&self) -> &RunState {
        &self.st
    }

    /// Takes `ev`, written by `by`, as the run's next event, marked
    /// adopted, when it fits; changes nothing, and says why, otherwise.
    pub(crate) fn take(&mut self, by: &str, ev: &Event) -> Result<(), String> {
        check_by(by).map_err(|e| e.to_string())?;
        let from = self.st.at;
        let left = self.st.name_of(from).to_string();
        self.st.take(ev, by, &self.at)?;
        if let Some(a) = self.st.adopted.as_mut() {
            a.events += 1;
        }
        let mut body = ev.body();
        if let Event::Moved { .. } = ev {
            body.insert("from".into(), left.as_str().into());
        }
        body.insert("adopted".into(), true.into());
        self.st.log.push(logged(
            self.st.last_seq,
            &self.at,
            by,
            ev.name(),
            &body,
            &left,
        ));
        self.log
            .push_str(&line(self.st.last_seq, &self.at, by, ev.name(), &body));
        Ok(())
    }

    /// Files the record as a new run, under `held`, the lock its product's
    /// new runs are made under: the run, and its state.
    pub(crate) fn file(mut self, held: &Creating) -> Result<(Run, RunState), RunError> {
        let run = held.file(&self.at, &self.log)?;
        self.st.id.clone_from(&run.id);
        Ok((run, self.st))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_run_id_is_date_time_and_four_hex() {
        assert!(is_run_id("261207-013055-a3f9"));
        for bad in [
            "261207-013055-A3F9",
            "261207-013055-a3f",
            "../etc-013055-a3f9",
            "2612070130550a3f9",
        ] {
            assert!(!is_run_id(bad), "{bad}");
        }
    }

    #[test]
    fn handover_values_are_checked_against_their_types() {
        let t = |s: &str| Ty::parse(s).unwrap();
        assert!(fits(&t("sha"), &"0123abc".into()).is_ok());
        assert!(fits(&t("sha"), &"main".into())
            .unwrap_err()
            .contains("a sha (a commit id), not \"main\""));
        assert!(fits(&t("pr"), &"celestial#12".into()).is_ok());
        assert!(fits(&t("pr"), &"celestial".into()).is_err());
        assert!(fits(&t("approved|changes"), &"approved".into()).is_ok());
        assert!(fits(&t("approved|changes"), &"maybe".into())
            .unwrap_err()
            .contains("one of approved|changes"));
        assert!(fits(
            &t("criterion[]"),
            &serde_json::json!([{"id": "a1", "text": "x"}])
        )
        .is_ok());
        assert!(fits(&t("criterion[]"), &serde_json::json!([{"id": "a1"}]))
            .unwrap_err()
            .contains("[0] should be a criterion"));
        assert!(fits(&t("usd"), &serde_json::json!(-1)).is_err());
        assert!(fits(
            &t("result"),
            &serde_json::json!({"id": "a1", "outcome": "pass"})
        )
        .is_ok());
    }
}
