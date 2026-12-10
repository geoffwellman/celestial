//! A TASK FOR A PRODUCT IS A RUN (docs/a2a.md "A task for a product is a
//! run"). A peer that names a product (`metadata.product`) asks for a run
//! of that product's pipeline, with its brief as the run's ask: the task is
//! recorded and the steward starts the run (`cel a2a start-runs`, before
//! its pass over the runs), through the one way an ask becomes a run
//! (`cel_pipeline::start`) - so the run is held to the product's pipeline,
//! its budget, its risk checkpoint and its land step exactly as a run the
//! owner starts. The run names the task (its `run_created`'s `a2a`), and
//! the task names the run (`Task::run`): there is no second record of the
//! run here. Every read of the task - GetTask, the stream, ListTasks, `cel
//! a2a show|list` - reads the run first ([`observed`]) and maps its state
//! through [`status_of`], the one table, recording a change as the task's
//! next event, so the stream carries each state in order.

use std::path::{Path, PathBuf};

use cel_pipeline::start::NotStarted;
use cel_pipeline::{engine, A2aTask, Position, Run, RunError, RunState, StepStatus};
use serde_json::{json, Value};

use crate::store::{self, RunLink, Task};

/// What a task says while its run is as it is: its state, its status
/// message, the owner's card it waits on, and - once the run is done - its
/// artifacts.
#[derive(Clone, Debug, PartialEq)]
pub struct Followed {
    pub state: &'static str,
    pub text: String,
    pub card: String,
    pub artifacts: Vec<Value>,
}

impl Followed {
    fn new(state: &'static str, text: String) -> Followed {
        Followed {
            state,
            text,
            card: String::new(),
            artifacts: Vec::new(),
        }
    }
}

/// THE TABLE (docs/a2a.md): a run's state as its task's.
///
/// | run (`cel pipeline run show`) | task |
/// |---|---|
/// | `new`: made, its first step not started | SUBMITTED |
/// | `running` | WORKING, the step it is at |
/// | `running` at an owner decision, its card filed | INPUT_REQUIRED, the card's question |
/// | `waiting` or `parked` on the owner's card | INPUT_REQUIRED, the card's question |
/// | `waiting` or `parked`, its card not yet filed | WORKING |
/// | `halted`, waiting on the owner's card about its record | INPUT_REQUIRED, the card's question |
/// | `halted`, its card not yet filed | WORKING |
/// | `halted` for good (the owner ended it) | FAILED |
/// | `done`, by the owner's `stop` on a card | CANCELED |
/// | `done` | COMPLETED, its output and verdicts as artifacts |
pub fn status_of(st: &RunState) -> Followed {
    let name = format!("{} run {}", st.product, st.id);
    let asks = |card: String, question: String| Followed {
        text: format!(
            "{question} (the owner's decision card {card}: {name} goes on when he answers it)"
        ),
        card,
        ..Followed::new(store::INPUT_REQUIRED, String::new())
    };
    if let Some(why) = st.halted_why() {
        if st.halt.as_ref().is_some_and(|h| h.ended) {
            return Followed::new(store::FAILED, format!("{name} is halted for good: {why}"));
        }
        // only the card about its record holds a halted run (waits_on
        // reads that one once the run has its halt marker)
        return match st.halt.as_ref().and_then(|_| engine::waits_on(st)) {
            Some((card, q)) => asks(card, q),
            None => Followed::new(
                store::WORKING,
                format!("{name} is halted - {why}; the owner's card about it is being filed"),
            ),
        };
    }
    match st.at {
        Position::Done => match engine::stopped_on(st) {
            Some(card) => Followed::new(
                store::CANCELED,
                format!("The owner stopped {name} on his decision card {card}."),
            ),
            None => Followed {
                artifacts: artifacts(st),
                ..Followed::new(store::COMPLETED, format!("{name} is done."))
            },
        },
        Position::Ask | Position::Park => match engine::waits_on(st) {
            Some((card, q)) => asks(card, q),
            None => Followed::new(
                store::WORKING,
                format!("{name} waits on the owner: its decision card is being filed"),
            ),
        },
        Position::Step(i) => {
            if let Some((card, q)) = engine::waits_on(st) {
                return asks(card, q);
            }
            let step = &st.pipeline.steps[i].id;
            if st.status() == "new" {
                return Followed::new(
                    store::SUBMITTED,
                    format!("{name} is started: its first step, {step}, begins on the steward's next pass"),
                );
            }
            let s = &st.steps[i];
            let at = match s.status {
                StepStatus::Running => format!("{step} is running (round {})", s.rounds),
                _ => format!("it is at {step}"),
            };
            Followed::new(store::WORKING, format!("{name}: {at}"))
        }
    }
}

/// A done run's artifacts: each field of its pipeline's `output`, as the
/// latest step that handed it over gave it (or its input), and every
/// verdict on its steps.
fn artifacts(st: &RunState) -> Vec<Value> {
    let text = |v: &Value| match v {
        Value::String(s) => s.clone(),
        v => v.to_string(),
    };
    let mut out: Vec<Value> = st
        .pipeline
        .output
        .iter()
        .filter_map(|f| {
            let (v, _) = st.given(st.steps.len(), f)?;
            Some(json!({"artifactId": format!("output-{f}"), "name": f, "parts": [{"text": text(&v)}]}))
        })
        .collect();
    let verdicts: Vec<String> = st
        .steps
        .iter()
        .flat_map(|s| {
            s.verdicts.iter().map(move |v| {
                let head = v
                    .head
                    .as_deref()
                    .map(|h| format!(" at {}", h.chars().take(12).collect::<String>()))
                    .unwrap_or_default();
                let note = v
                    .note
                    .as_deref()
                    .map(|n| format!(": {n}"))
                    .unwrap_or_default();
                format!("{}: {}{head} by {}{note}", s.id, v.verdict, v.by)
            })
        })
        .collect();
    if !verdicts.is_empty() {
        out.push(json!({"artifactId": "verdicts", "name": "verdicts", "parts": [{"text": verdicts.join("\n")}]}));
    }
    out
}

impl Task {
    /// Takes what its run says now as the task's state: one more status
    /// event when it changed (artifacts before COMPLETED). A finished task
    /// is left as it is. True when it changed.
    pub fn follow(&mut self, f: &Followed) -> bool {
        if store::terminal(&self.state)
            || (self.state == f.state && self.status_text == f.text && self.card == f.card)
        {
            return false;
        }
        if f.state == store::COMPLETED {
            for a in &f.artifacts {
                self.push_artifact(a.clone());
            }
        }
        self.card.clone_from(&f.card);
        self.set_status(f.state, &f.text);
        true
    }
}

/// The task's run as it is now; None when its record is gone or cannot be
/// read as a run. Err when it could not be read this time (busy, a read
/// that failed): try again.
fn run_state(l: &RunLink) -> Result<Option<RunState>, String> {
    match Run::open(Path::new(&l.ws), &l.product, &l.id).and_then(|r| r.state()) {
        Ok(st) => Ok(Some(st)),
        Err(RunError::Unreadable(_)) => Ok(None),
        Err(e) => Err(e.to_string()),
    }
}

/// Reads a task's run and follows it ([`Task::follow`]). True when the task
/// changed; false for a task with no run.
pub fn observe(t: &mut Task) -> Result<bool, String> {
    let Some(l) = t.run.clone() else {
        return Ok(false);
    };
    if store::terminal(&t.state) {
        return Ok(false);
    }
    let f = match run_state(&l)? {
        Some(st) => status_of(&st),
        None => Followed::new(
            store::FAILED,
            format!(
                "Its run, {} run {}, cannot be read any more (cel pipeline run show {} {}).",
                l.product, l.id, l.product, l.id
            ),
        ),
    };
    Ok(t.follow(&f))
}

/// Task `id` as its run says it is now, written back when that changed it:
/// what every read of a task goes through.
pub fn observed(id: &str) -> Result<Option<Task>, String> {
    let Some(t) = store::load_task(id)? else {
        return Ok(None);
    };
    if t.run.is_none() || store::terminal(&t.state) {
        return Ok(Some(t));
    }
    let _l = store::lock().map_err(|e| format!("cannot lock {}: {e}", store::root().display()))?;
    let Some(mut t) = store::load_task(id)? else {
        return Ok(None);
    };
    match observe(&mut t) {
        Ok(true) => store::save_task(&t)?,
        Ok(false) => {}
        Err(e) => eprintln!("cel a2a: task {id}: its run could not be read now: {e}"),
    }
    Ok(Some(t))
}

/// Every task, oldest first, each that is a run as its run says it is now.
pub fn all_observed() -> Vec<Task> {
    store::all_tasks()
        .into_iter()
        .map(|t| {
            if t.run.is_none() || store::terminal(&t.state) {
                return t;
            }
            match observed(&t.id) {
                Ok(Some(n)) => n,
                _ => t,
            }
        })
        .collect()
}

/// A task waiting for its run: it names a product, has no run yet, and has
/// not ended.
pub fn wants_run(t: &Task) -> bool {
    !t.product.is_empty() && t.run.is_none() && !store::terminal(&t.state)
}

/// The A2A task a run of `t` names.
pub fn a2a_of(t: &Task) -> A2aTask {
    A2aTask {
        peer: t.peer.clone(),
        task: t.id.clone(),
        context: t.context_id.clone(),
    }
}

/// The brief a task asks a run with: its first message's text.
pub fn brief(t: &Task) -> String {
    t.history
        .iter()
        .find(|m| m.get("role").and_then(Value::as_str) != Some("ROLE_AGENT"))
        .map(store::text_of)
        .unwrap_or_default()
}

/// The run task `t` has in the workspace `ws` already: one started for it
/// before its link was recorded (a stop in between), found by the task its
/// record names. A run whose record cannot be read as a run counts when
/// its first line names the task: never a second run for one task. Err
/// when the product's runs, or one of them, cannot be read now.
pub fn existing_run(ws: &Path, t: &Task) -> Result<Option<Run>, String> {
    for r in Run::all(ws, Some(&t.product)).map_err(|e| e.to_string())? {
        let names = match r.state() {
            Ok(st) => st.a2a.is_some_and(|a| a.task == t.id),
            Err(e @ (RunError::Busy(_) | RunError::Io(_))) => return Err(e.to_string()),
            Err(_) => created_for(&r, &t.id),
        };
        if names {
            return Ok(Some(r));
        }
    }
    Ok(None)
}

/// The run's first line, read as JSON alone, names task `id` (`a2a.task`).
fn created_for(r: &Run, id: &str) -> bool {
    use std::io::BufRead;
    let mut first = String::new();
    std::fs::File::open(r.events_path())
        .and_then(|f| std::io::BufReader::new(f).read_line(&mut first))
        .is_ok()
        && serde_json::from_str::<Value>(&first)
            .is_ok_and(|v| v.pointer("/a2a/task").and_then(Value::as_str) == Some(id))
}

/// Links task `t` to `run` in workspace `ws`, and follows it.
pub fn link(t: &mut Task, ws: &Path, run: &Run) {
    t.run = Some(RunLink {
        ws: ws.to_string_lossy().into_owned(),
        product: run.product().to_string(),
        id: run.id().to_string(),
    });
    if let Err(e) = observe(t) {
        eprintln!("cel a2a: task {}: its run could not be read now: {e}", t.id);
    }
}

/// ONE AT A TIME: another unfinished task of `t`'s peer for `t`'s product,
/// as its run says it is now - one with a run, or one recorded before `t`
/// (any, for a task not recorded yet: `new`). A peer has at most one: each
/// run has the product's whole budget, and the owner's own ask never starts
/// a second while his first runs. Read under the store's lock.
pub fn open_sibling(t: &Task, new: bool) -> Option<Task> {
    store::all_tasks().into_iter().find_map(|mut o| {
        let first = new || o.run.is_some() || (&o.created, &o.id) < (&t.created, &t.id);
        if o.id == t.id || o.peer != t.peer || o.product != t.product || !first {
            return None;
        }
        if store::terminal(&o.state) {
            return None;
        }
        if let Ok(true) = observe(&mut o) {
            if let Err(e) = store::save_task(&o) {
                eprintln!("cel a2a: task {}: {e}", o.id);
            }
        }
        (!store::terminal(&o.state)).then_some(o)
    })
}

/// What a peer is told when a task's run cannot be started as asked: no
/// more. The product list, the workspace, its paths and its pipeline's
/// problems are the owner's (audit.jsonl, the steward's line).
pub const NOT_TAKEN: &str =
    "Its run could not be started: no such product, or it does not take tasks from other apps.";

/// What a peer is told of a further task for a product while its first runs.
pub fn one_at_a_time(open: &Task) -> String {
    format!(
        "you already have a task running for this product (task {}): send more to that task, or wait until it ends",
        open.id
    )
}

/// The card that tells the owner of a run no task follows: made for a task
/// that ended (the peer canceled it) before its run was linked.
fn orphan_card(t: &Task, run: &Run) -> engine::CardAsk {
    let name = format!("{} run {}", run.product(), run.id());
    engine::CardAsk {
        asker: format!("{}-orch", run.product()),
        title: format!("{name} was started for a task the {} app canceled", t.peer),
        happened: format!(
            "The {} app asked for {name} over A2A (task {}) and canceled the task before its run was linked to it. The run goes on as any run: by its pipeline, held to its budget, checkpoint and land step.",
            t.peer, t.id
        ),
        choice: format!("Keep {name}, or end it?"),
        options: vec![
            ("keep".into(), "nothing changes: the run goes on".into()),
            (
                "end it".into(),
                format!("{}-orch ends it at its next decision card", run.product()),
            ),
        ],
        if_ignored: "the run goes on, as any run".into(),
        group_key: format!("a2a-orphan-{}", run.id()),
        recommend: None,
        urgent: false,
    }
}

/// `cel a2a start-runs`, the steward's: starts the run each task that
/// names a product is waiting for, in the workspace it was asked in
/// (`ws_of`: its folder, None when no workspace has that name), through
/// `start` - the run made for it already, when there is one, and never a
/// second. One pass at a time ([`store::start_runs_lock`]); each task is
/// read again, its run made and linked under the store's lock, so a task
/// canceled meanwhile never gets one. A task whose run cannot be started as
/// asked is FAILED with [`NOT_TAKEN`] (why goes to the audit and the line
/// said); one whose workspace or runs cannot be read now waits for the next
/// pass; a second for a peer's product while its first runs is FAILED. A
/// canceled task a run was made for all the same (a stop between making it
/// and linking it) is linked to it, and the owner is told on a card
/// (`card`). What it did, a line each.
pub fn start_runs(
    ws_of: &dyn Fn(&str) -> Result<Option<PathBuf>, String>,
    start: &dyn Fn(&Path, &Task, &A2aTask) -> Result<Run, NotStarted>,
    card: &dyn Fn(&Path, &engine::CardAsk) -> Result<String, String>,
) -> Result<Vec<String>, String> {
    store::check_store()?;
    let lock_err = |e: std::io::Error| format!("cannot lock {}: {e}", store::root().display());
    let Some(_pass) = store::start_runs_lock().map_err(lock_err)? else {
        return Ok(vec![
            "another start-runs pass is running - this one starts nothing".into(),
        ]);
    };
    let mut said = Vec::new();
    let unsought = |t: &Task| {
        !t.product.is_empty() && t.run.is_none() && t.state == store::CANCELED && !t.run_sought
    };
    for t in store::all_tasks()
        .into_iter()
        .filter(|t| wants_run(t) || unsought(t))
    {
        let ws = match ws_of(&t.workspace) {
            Ok(ws) => ws,
            Err(e) => {
                said.push(format!(
                    "task {}: workspace {} cannot be read now ({e}) - its run is started on a later pass",
                    t.id, t.workspace
                ));
                continue;
            }
        };
        let _l = store::lock().map_err(lock_err)?;
        let Some(mut x) = store::load_task(&t.id)? else {
            continue;
        };
        if unsought(&x) {
            if let Some(line) = sought(&mut x, ws.as_deref(), card) {
                said.push(line);
            }
            continue;
        }
        if !wants_run(&x) {
            continue;
        }
        let sibling = open_sibling(&x, false);
        let started = match (&ws, &sibling) {
            (_, Some(o)) => Err(NotStarted::Refused(one_at_a_time(o))),
            (None, _) => Err(NotStarted::Refused(format!(
                "\"{}\" is not a registered workspace (cel ws list)",
                x.workspace
            ))),
            (Some(ws), None) => match existing_run(ws, &x) {
                Ok(Some(r)) => Ok(r),
                Ok(None) => start(ws, &x, &a2a_of(&x)),
                Err(e) => Err(NotStarted::NotNow(e)),
            },
        };
        let line = match &started {
            Err(NotStarted::NotNow(why)) => {
                said.push(format!(
                    "task {}: {why} - its run is started on a later pass",
                    x.id
                ));
                continue;
            }
            Ok(run) => {
                link(&mut x, ws.as_deref().unwrap_or(Path::new("")), run);
                format!(
                    "task {} (from the {} app): started {} run {}",
                    x.id,
                    x.peer,
                    run.product(),
                    run.id()
                )
            }
            Err(NotStarted::Refused(why)) => {
                // the peer's own task running is theirs to know; the rest is
                // the owner's
                let told = match &sibling {
                    Some(o) => format!("Its run was not started: {}.", one_at_a_time(o)),
                    None => NOT_TAKEN.to_string(),
                };
                x.set_status(store::FAILED, &told);
                format!(
                    "task {} (from the {} app): its run could not be started: {why}",
                    x.id, x.peer
                )
            }
        };
        if let Err(e) = store::save_task(&x) {
            said.push(format!("task {}: {e}", x.id));
            continue;
        }
        store::audit(json!({"by": "steward", "verb": "start-runs", "task": x.id,
            "run": started.as_ref().ok().map(|r| r.id().to_string()),
            "reason": started.as_ref().err().map(ToString::to_string)}));
        said.push(line);
    }
    Ok(said)
}

/// A canceled task's run, made for it all the same and never linked: the
/// task is linked to it (so it is looked for once), the audit says so, and
/// the owner is told on a card. Under the store's lock. The line said, if
/// any.
fn sought(
    x: &mut Task,
    ws: Option<&Path>,
    card: &dyn Fn(&Path, &engine::CardAsk) -> Result<String, String>,
) -> Option<String> {
    let ws = ws?;
    let run = match existing_run(ws, x) {
        Ok(r) => r,
        Err(e) => {
            return Some(format!(
                "task {}: its runs cannot be read now ({e}) - looked for on a later pass",
                x.id
            ))
        }
    };
    x.run_sought = true;
    let line = run.as_ref().map(|run| {
        x.run = Some(RunLink {
            ws: ws.to_string_lossy().into_owned(),
            product: run.product().to_string(),
            id: run.id().to_string(),
        });
        let filed = card(ws, &orphan_card(x, run));
        store::audit(json!({"by": "steward", "verb": "start-runs", "task": x.id,
            "run": run.id(), "decision": "orphan",
            "card": filed.as_ref().ok(), "reason": filed.as_ref().err()}));
        match filed {
            Ok(c) => format!(
                "task {} (from the {} app) was canceled, but {} run {} was made for it: the owner is told on card {c}",
                x.id, x.peer, run.product(), run.id()
            ),
            Err(e) => format!(
                "task {} (from the {} app) was canceled, but {} run {} was made for it, and the owner's card could not be filed: {e}",
                x.id, x.peer, run.product(), run.id()
            ),
        }
    });
    if let Err(e) = store::save_task(x) {
        return Some(format!("task {}: {e}", x.id));
    }
    line
}
