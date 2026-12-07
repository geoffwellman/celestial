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
//! Nothing creates or moves runs yet: the run engine (the steward, later P5
//! work) is to call [`Run::create`], [`Run::update`] and [`Run::state`].

use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use cel_format::{lock, time};
use serde_json::{Map, Value};

use crate::check::{check, Problem};
use crate::model::{Decision, Field, Kind, Pipeline, Rule, Target, Unmatched};
use crate::ty::{is_word, Ty, NAMED};

/// The log's file name, in the run's folder.
pub const EVENTS: &str = "events.jsonl";

/// How long a writer waits for another writer on the same run.
const LOCK_WAIT: Duration = Duration::from_secs(30);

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
    /// Another writer held the run's lock for the whole wait.
    Busy(String),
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
            | RunError::Io(s) => f.write_str(s),
        }
    }
}

impl std::error::Error for RunError {}

fn io_err(what: &str, path: &Path, e: &io::Error) -> RunError {
    RunError::Io(format!("cannot {what} {}: {e}", path.display()))
}

/// What a writer appends to a run. The log holds each as one line, its
/// `event` field naming it: `step_started`, `step_returned`, `step_failed`,
/// `step_skipped`, `verdict`, `cost`, `moved` and `decided`.
#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    /// The step the run is at starts a round.
    Started { step: String },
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
    Verdict {
        step: String,
        verdict: String,
        head: Option<String>,
        note: Option<String>,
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
    /// `next` rules that holds for what it returned, and the run goes where
    /// that rule says. With none that holds, the run goes on to the next
    /// step in file order (or `done` after the last), with no `rule`.
    /// From a skipped step, it goes on to the next step the same way. From
    /// a failed step, it goes to the step's `unmatched` (`park` or `ask`),
    /// with no `rule`. Apart from those, the engine may move the run from a
    /// step that returned or was skipped to `ask` or `park` for its own
    /// reason (a limit), said in `reason`, with no `rule`.
    ///
    /// From `ask` or `park` the run moves only where the owner's decision
    /// taken since it got there ([`Event::Decided`]) sends it.
    Moved {
        to: String,
        rule: Option<usize>,
        reason: Option<String>,
    },
    /// The owner's decision on a run that waits on the owner's card (`ask`)
    /// or is parked (`park`): where it goes next, a step (by its id) or
    /// `done`. Written by `owner`. The run then moves there with a `moved`;
    /// a later decision, before that move, replaces it.
    Decided { to: String, note: Option<String> },
}

impl Event {
    fn name(&self) -> &'static str {
        match self {
            Event::Started { .. } => "step_started",
            Event::Returned { .. } => "step_returned",
            Event::Failed { .. } => "step_failed",
            Event::Skipped { .. } => "step_skipped",
            Event::Verdict { .. } => "verdict",
            Event::Cost { .. } => "cost",
            Event::Moved { .. } => "moved",
            Event::Decided { .. } => "decided",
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
            Event::Started { step } => put("step", step.clone().into()),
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
            } => {
                put("step", step.clone().into());
                put("verdict", verdict.clone().into());
                put("head", opt(head));
                put("note", opt(note));
            }
            Event::Cost { step, usd, note } => {
                put("step", opt(step));
                put("usd", Value::from(*usd));
                put("note", opt(note));
            }
            Event::Moved { to, rule, reason } => {
                put("to", to.clone().into());
                put("rule", rule.map_or(Value::Null, Value::from));
                put("reason", opt(reason));
            }
            Event::Decided { to, note } => {
                put("to", to.clone().into());
                put("note", opt(note));
            }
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
            "step_started" => Event::Started { step: s("step")? },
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
                reason: opt("reason"),
            },
            "decided" => Event::Decided {
                to: s("to")?,
                note: opt("note"),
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
    pub by: String,
    pub at: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct CostEntry {
    /// The step that spent it; none for the run as a whole.
    pub step: Option<String>,
    pub usd: f64,
    pub note: Option<String>,
    pub by: String,
    pub at: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Move {
    pub from: Position,
    pub to: Position,
    /// The index of the `next` rule of the step left that moved the run.
    pub rule: Option<usize>,
    pub reason: Option<String>,
    pub by: String,
    pub at: String,
}

/// The owner's decision on a waiting or parked run.
#[derive(Clone, Debug, PartialEq)]
pub struct OwnerDecision {
    /// Where the run was when it was taken: `ask` or `park`.
    pub taken_at: Position,
    /// Where it sends the run: a step or `done`.
    pub to: Position,
    pub note: Option<String>,
    pub by: String,
    pub at: String,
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
}

/// A run, as its log says it is now.
#[derive(Clone, Debug, PartialEq)]
pub struct RunState {
    pub product: String,
    pub id: String,
    /// The pipeline as it was when the run was created: a later edit of the
    /// file does not change a run already under way.
    pub pipeline: Pipeline,
    /// Who started it: one of the pipeline's `start` (owner, triage, a2a).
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
    /// the state is derived from the rest.
    pub problems: Vec<String>,
    /// The step the run is at has ended (returned, failed or been skipped)
    /// since the run got to it.
    ended_here: bool,
    /// The owner's decision taken since the run got to `ask` or `park`.
    decided: Option<Position>,
}

/// A sum of dollars to the micro-dollar, so 0.08 + 1.12 + 0.64 + 0.2 is 2.04
/// and not 2.0400000000000005.
fn micro(usd: f64) -> f64 {
    (usd * 1e6).round() / 1e6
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

    /// `new`, `running`, `waiting` (on the owner's card), `parked` or `done`.
    pub fn status(&self) -> &'static str {
        match self.at {
            Position::Done => "done",
            Position::Ask => "waiting",
            Position::Park => "parked",
            Position::Step(_) if self.events == 1 => "new",
            Position::Step(_) => "running",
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
        if self.at == Position::Done && !matches!(ev, Event::Verdict { .. } | Event::Cost { .. }) {
            return Err(format!(
                "the run is done: only a verdict or a cost can still be recorded, not {}",
                ev.name()
            ));
        }
        match ev {
            Event::Started { step } => {
                let i = self.step_index(step)?;
                self.must_be_at(i, "starts")?;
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
                s.status = StepStatus::Running;
                s.rounds += 1;
                s.started_at = Some(at.to_string());
                s.ended_at = None;
                s.reason = None;
                s.running_since = when;
            }
            Event::Returned { step, handover } => {
                let i = self.running(step, "returns")?;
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
            } => {
                let i = self.step_index(step)?;
                self.steps[i].verdicts.push(Verdict {
                    verdict: verdict.clone(),
                    head: head.clone(),
                    note: note.clone(),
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
                    by: by.to_string(),
                    at: at.to_string(),
                });
            }
            Event::Moved { to, rule, reason } => {
                let target = self.position(to)?;
                let from = self.at;
                match from {
                    Position::Step(j) => self.may_leave(j, target, *rule, reason.is_some())?,
                    Position::Ask | Position::Park => {
                        if rule.is_some() {
                            return Err(format!(
                                "the run is at {}, which has no next rules",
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
                    }
                    Position::Done => return Err("the run is done".into()),
                }
                self.moves.push(Move {
                    from,
                    to: target,
                    rule: *rule,
                    reason: reason.clone(),
                    by: by.to_string(),
                    at: at.to_string(),
                });
                self.at = target;
                self.ended_here = false;
                self.decided = None;
            }
            Event::Decided { to, note } => {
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

    /// Whether the run may move from step `j` to `target`: by its `next`
    /// rule `rule`, or for the engine's own reason (`for_reason`); why not
    /// otherwise.
    fn may_leave(
        &self,
        j: usize,
        target: Position,
        rule: Option<usize>,
        for_reason: bool,
    ) -> Result<(), String> {
        let p = &self.pipeline.steps[j];
        let id = &p.id;
        let status = self.steps[j].status;
        if !self.ended_here {
            return Err(if status == StepStatus::Running {
                format!("{id} is still running: it returns, fails or is skipped before the run moves on")
            } else {
                format!("{id} has not run since the run got to it: it starts, or is skipped, before the run moves on")
            });
        }
        let to = self.name_of(target);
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
            if rule.is_some() {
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
            return Ok(());
        }
        let first = if status == StepStatus::Returned {
            self.rule_that_holds(j)
        } else {
            None
        };
        if let Some(r) = rule {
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
            if !rules_count(&p.kind) {
                return Err(format!(
                    "{id} only records its call: its next rules do not count yet, and the run goes on to {}",
                    self.name_of(next)
                ));
            }
            return match first {
                Some(k) if k == r => Ok(()),
                Some(k) if k < r => Err(format!(
                    "{id}'s next[{k}] ({}) holds first: the first rule that holds moves the run",
                    cond(&p.next[k])
                )),
                _ => {
                    let got = self.steps[j]
                        .handover
                        .as_ref()
                        .and_then(|h| h.get(&found.field))
                        .map_or_else(|| "nothing".to_string(), shown);
                    Err(format!(
                        "{id}'s next[{r}] ({}) does not hold: {id} returned {}: {got}",
                        cond(found),
                        found.field
                    ))
                }
            };
        }
        if for_reason {
            return if matches!(target, Position::Ask | Position::Park) {
                Ok(())
            } else {
                Err(format!(
                    "a move for the engine's own reason goes to ask or park, not {to}"
                ))
            };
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
        Ok(())
    }

    /// The state as JSON: what `cel pipeline run show --json` prints.
    pub fn to_json(&self) -> Value {
        let opt = |s: &Option<String>| s.clone().map_or(Value::Null, Value::String);
        let steps: Vec<Value> = self
            .pipeline
            .steps
            .iter()
            .zip(&self.steps)
            .map(|(p, s)| {
                let verdicts: Vec<Value> = s
                    .verdicts
                    .iter()
                    .map(|v| {
                        serde_json::json!({"verdict": v.verdict, "head": opt(&v.head),
                            "note": opt(&v.note), "by": v.by, "at": v.at})
                    })
                    .collect();
                serde_json::json!({
                    "id": s.id, "name": opt(&p.name), "state": s.status.word(),
                    "rounds": s.rounds, "cost_usd": s.cost_usd, "active_secs": s.active_secs,
                    "started_at": opt(&s.started_at), "ended_at": opt(&s.ended_at),
                    "reason": opt(&s.reason),
                    "handover": s.handover.clone().map_or(Value::Null, Value::Object),
                    "verdicts": verdicts,
                })
            })
            .collect();
        let moves: Vec<Value> = self
            .moves
            .iter()
            .map(|m| {
                serde_json::json!({"from": self.name_of(m.from), "to": self.name_of(m.to),
                    "rule": m.rule, "reason": opt(&m.reason), "by": m.by, "at": m.at})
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
                    "by": c.by, "at": c.at})
            })
            .collect();
        serde_json::json!({
            "product": self.product, "id": self.id, "status": self.status(),
            "at": match self.at { Position::Step(i) => Value::from(self.pipeline.steps[i].id.clone()), _ => Value::Null },
            "start": self.start, "input": self.input,
            "created_at": self.created_at, "created_by": self.created_by,
            "updated_at": self.updated_at, "events": self.events,
            "cost_usd": self.cost_usd(), "budget_usd": self.pipeline.limits.budget_usd,
            "active_secs": self.active_secs(),
            "active_time_secs": i64::from(self.pipeline.limits.active_minutes) * 60,
            "steps": steps, "moves": moves, "decisions": decisions, "costs": costs,
            "problems": self.problems,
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

/// Where a `next` rule's `to` sends the run.
fn place(t: Target) -> Position {
    match t {
        Target::Step(k) => Position::Step(k),
        Target::Ask => Position::Ask,
        Target::Park => Position::Park,
        Target::Done => Position::Done,
    }
}

/// A rule's `if`: `field=value`, `field!=value`.
fn cond(r: &Rule) -> String {
    format!(
        "{}{}{}",
        r.field,
        if r.negate { "!=" } else { "=" },
        r.value
    )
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
fn fields_problems(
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

    pub fn events_path(&self) -> PathBuf {
        self.dir.join(EVENTS)
    }

    /// Creates a run of the pipeline `doc` (a pipeline file's JSON form) in
    /// the workspace `ws`, started by `start` (one of the pipeline's
    /// `start`) with `input` (exactly the pipeline's `input` fields, each of
    /// its type); `by` is who writes it. The pipeline must be valid: the run
    /// keeps it as it is now. The run is at its first step, not started.
    pub fn create(
        ws: &Path,
        doc: &Value,
        start: &str,
        input: Map<String, Value>,
        by: &str,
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
        let bad = fields_problems("the run", "takes", &p.input, &input);
        if !bad.is_empty() {
            return Err(RunError::Refused(format!("its input: {}", bad.join("; "))));
        }
        let base = runs_dir(ws).join(&p.product);
        fs::create_dir_all(&base).map_err(|e| io_err("create", &base, &e))?;
        let at = time::iso_now();
        let (dir, id) = {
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
            loop {
                let id = format!("{stamp}-{}", salt());
                let dir = base.join(&id);
                match fs::create_dir(&dir) {
                    Ok(()) => break (dir, id),
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists && tries < 64 => tries += 1,
                    Err(e) => return Err(io_err("create", &dir, &e)),
                }
            }
        };
        let mut body = Map::new();
        body.insert("pipeline".into(), doc.clone());
        body.insert("start".into(), start.into());
        body.insert("input".into(), Value::Object(input));
        let first = line(1, &at, by, "run_created", &body);
        // Written whole and renamed in: a reader or writer finds the log
        // complete, or no log (a run still being made, which none counts).
        let tmp = dir.join(format!(".{EVENTS}.tmp"));
        fs::write(&tmp, first).map_err(|e| io_err("write", &tmp, &e))?;
        let log = dir.join(EVENTS);
        fs::rename(&tmp, &log).map_err(|e| io_err("write", &log, &e))?;
        Ok(Run {
            dir,
            product: p.product,
            id,
        })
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

    /// The run's state, derived from its whole log.
    pub fn state(&self) -> Result<RunState, RunError> {
        let path = self.events_path();
        let bytes = fs::read(&path).map_err(|e| match e.kind() {
            io::ErrorKind::NotFound => {
                RunError::Unreadable(format!("{} has no run {}", self.product, self.id))
            }
            _ => io_err("read", &path, &e),
        })?;
        let mut st = replay(&self.product, &self.id, &bytes)?;
        st.settle(time::epoch_secs());
        Ok(st)
    }

    /// Appends `ev`, written by `by` (an agent's alias, steward, owner):
    /// [`Run::update`] with that one event. Returns its seq.
    pub fn append(&self, by: &str, ev: &Event) -> Result<u64, RunError> {
        self.update(by, |_| Ok::<_, RunError>(vec![ev.clone()]))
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
    pub fn update<E, F>(&self, by: &str, decide: F) -> Result<(RunState, u64), E>
    where
        E: From<RunError>,
        F: FnOnce(&RunState) -> Result<Vec<Event>, E>,
    {
        check_by(by)?;
        let path = self.events_path();
        let mut f = OpenOptions::new()
            .append(true)
            .open(&path)
            .map_err(|e| match e.kind() {
                io::ErrorKind::NotFound => {
                    RunError::Unreadable(format!("{} has no run {}", self.product, self.id))
                }
                _ => io_err("open", &path, &e),
            })?;
        if !lock::lock_within(&f, LOCK_WAIT).map_err(|e| io_err("lock", &path, &e))? {
            return Err(RunError::Busy(format!(
                "another writer has held run {} of {} for {}s",
                self.id,
                self.product,
                LOCK_WAIT.as_secs()
            ))
            .into());
        }
        let bytes = fs::read(&path).map_err(|e| io_err("read", &path, &e))?;
        let mut st = replay(&self.product, &self.id, &bytes)?;
        // The log's times never go back: a clock behind the log's last
        // event writes that event's time.
        let mut at = time::iso_now();
        if let (Some(now), Some(last)) = (time::parse_iso(&at), time::parse_iso(&st.updated_at)) {
            if now < last {
                at.clone_from(&st.updated_at);
            }
        }
        let now = time::parse_iso(&at).unwrap_or_else(time::epoch_secs);
        let mut view = st.clone();
        view.settle(now);
        let events = decide(&view)?;
        let mut out = String::new();
        if !events.is_empty() && bytes.last().is_some_and(|b| *b != b'\n') {
            // a line torn by a crash ends here, so the first one starts whole
            out.push('\n');
        }
        let n = events.len();
        for (i, ev) in events.iter().enumerate() {
            let from = st.at;
            st.take(ev, by, &at).map_err(|why| {
                RunError::Refused(if n == 1 {
                    why
                } else {
                    format!("event {} of {n} ({}): {why}", i + 1, ev.name())
                })
            })?;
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
/// being written, and is left out. Any other line is applied only when it
/// is the next event: its seq one more than the last event's, its `at` not
/// before that event's, and the event fitting the state. Every line that is
/// not is a problem, and the state is derived from the rest.
fn replay(product: &str, id: &str, bytes: &[u8]) -> Result<RunState, RunError> {
    let text = String::from_utf8_lossy(bytes);
    let complete = text.ends_with('\n');
    let lines: Vec<&str> = text.lines().collect();
    let mut st: Option<RunState> = None;
    let mut problems = Vec::new();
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
            Err(_) if last && !complete => continue,
            Err(why) => {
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
            problems.push(format!(
                "{place}: its seq should be {}, one more than the event before it",
                s.last_seq + 1
            ));
            continue;
        }
        if let (Some(t), Some(before)) = (time::parse_iso(&at), time::parse_iso(&s.updated_at)) {
            if t < before {
                problems.push(format!(
                    "{place}: its at, {at}, is before the event before it ({}): a log's times never go back",
                    s.updated_at
                ));
                continue;
            }
        }
        if let Err(why) = Event::parse(&event, &body).and_then(|ev| s.take(&ev, &by, &at)) {
            problems.push(format!("{place}: {why}"));
        }
    }
    let mut st = st.ok_or_else(|| {
        RunError::Unreadable(format!("run {id} of {product}: its log holds no event"))
    })?;
    st.problems = problems;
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
        })
        .collect();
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
        ended_here: false,
        decided: None,
    })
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
