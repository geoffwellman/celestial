//! A task for a product is a run (docs/a2a.md "A task for a product is a
//! run"): the task's state is read from its run through one table, each
//! change recorded as the task's next event, in order; while the run waits
//! on the owner's decision card the task asks for input with the card's
//! question, and only a person's answer on that card moves the run - and
//! with it the task, the same task in the same context.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use cel_a2a::runs::{self, status_of};
use cel_a2a::store::{self, Task};
use cel_pipeline::engine::{advance, owners_stop, Answer, CardAsk, Cards};
use cel_pipeline::shared::Declared;
use cel_pipeline::start::{start, Ask};
use cel_pipeline::{A2aTask, Event, Run, A2A};
use serde_json::{json, Map, Value};

struct Ws(PathBuf);

impl Ws {
    fn new(name: &str) -> Ws {
        let d = std::env::temp_dir().join(format!("cel-a2a-runs-{}-{name}", std::process::id()));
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

fn t0() -> i64 {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    i64::try_from(now).unwrap() + 60
}

fn obj(v: Value) -> Map<String, Value> {
    match v {
        Value::Object(o) => o,
        _ => panic!("not an object"),
    }
}

/// `cel decide`, faked.
#[derive(Default)]
struct Decide {
    asked: Vec<(String, CardAsk)>,
    answers: HashMap<String, Answer>,
}

impl Decide {
    fn answer_last(&mut self, answer: &str, via: &str) {
        let id = self.asked.last().unwrap().0.clone();
        self.answers.insert(
            id,
            Answer::Chose {
                answer: answer.into(),
                via: Some(via.into()),
            },
        );
    }
}

impl Cards for Decide {
    fn ask(&mut self, c: &CardAsk) -> Result<String, String> {
        let id = format!("D-{}", self.asked.len() + 1);
        self.asked.push((id.clone(), c.clone()));
        Ok(id)
    }
    fn answer(&mut self, id: &str) -> Result<Answer, String> {
        Ok(self.answers.get(id).cloned().unwrap_or(Answer::Open))
    }
    fn tell(&mut self, _to: &str, _text: &str) -> Result<(), String> {
        Ok(())
    }
}

/// build (makes the PR) > review (judges it) > approve (the owner's
/// decision); widget's output is its PR and summary.
fn pipeline() -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner", "a2a"],
        "output": ["pr", "summary"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "build", "kind": "agent", "lifespan": "one-time", "unmatched": "ask",
             "takes": {"request": "text"}, "returns": {"pr": "pr", "head": "sha", "summary": "text"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"pr": "pr", "head": "sha"}, "returns": {"verdict": "approved|changes"}},
            {"id": "approve", "kind": "decision", "decision": "owner", "takes": {"pr": "pr"},
             "card": {"choice": "Land widget#7 as it is?",
                      "options": [{"name": "land", "effect": "The run ends as done."},
                                  {"name": "hold", "effect": "The run is parked with widget-orch."}]}}
        ]
    })
}

const HEAD: &str = "4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182";

/// A task of the ff app for widget, and its run, linked: as `cel a2a
/// start-runs` leaves them.
fn task_and_run(ws: &Path) -> (Task, Run) {
    let mut t = Task::new(
        "0b9c4d2e-1f3a-4b5c-8d6e-7f8091a2b3c4",
        "ctx-1",
        "ff",
        "handoff",
    );
    t.product = "widget".into();
    t.workspace = "demo".into();
    t.add_user_message(
        json!({"role": "ROLE_USER", "messageId": "m-1", "parts": [{"text": "Add a widget"}]}),
    );
    t.set_status(store::SUBMITTED, "");
    let doc = pipeline();
    let products = ["widget".to_string()];
    let a2a: A2aTask = runs::a2a_of(&t);
    assert!(runs::existing_run(ws, &t).unwrap().is_none());
    let none = Declared {
        file: "/box/cel/shared/agents.yaml".into(),
        agents: Ok(Vec::new()),
    };
    let run = start(
        ws,
        &Ask {
            product: "widget",
            products: &products,
            pipeline: Ok(Some(&doc)),
            shared: &none,
            start: A2A,
            request: &runs::brief(&t),
            a2a: Some(&a2a),
            by: "steward",
        },
    )
    .unwrap();
    assert_eq!(run.state().unwrap().a2a, Some(a2a));
    // a later pass finds the run made for the task: never a second run
    let again = runs::existing_run(ws, &t)
        .unwrap()
        .expect("its run was not found");
    assert_eq!(again.id(), run.id());
    runs::link(&mut t, ws, &run);
    (t, run)
}

fn write(run: &Run, now: i64, evs: &[Event]) {
    for ev in evs {
        run.append_at("steward", now, ev)
            .unwrap_or_else(|e| panic!("{ev:?}: {e}"));
    }
}

fn started(step: &str) -> Event {
    Event::Started {
        step: step.into(),
        image: None,
    }
}

fn moved(to: &str) -> Event {
    Event::Moved {
        to: to.into(),
        rule: None,
        cond: None,
        reason: None,
        limit: None,
        then: None,
    }
}

/// From a build round that has started to the owner's decision, approve:
/// build hands over its PR, review approves it at its head.
fn to_approve() -> Vec<Event> {
    vec![
        Event::Returned {
            step: "build".into(),
            handover: obj(json!({"pr": "widget#7", "head": HEAD, "summary": "Adds the widget"})),
        },
        moved("review"),
        started("review"),
        Event::Returned {
            step: "review".into(),
            handover: obj(json!({"verdict": "approved"})),
        },
        Event::Verdict {
            step: "review".into(),
            verdict: "approved".into(),
            head: Some(HEAD.into()),
            note: Some("tests cover it".into()),
            scope_drift: None,
        },
        moved("approve"),
    ]
}

/// The task's states, one per status event, in order.
fn states(t: &Task) -> Vec<String> {
    t.events
        .iter()
        .filter_map(|e| {
            e.pointer("/statusUpdate/status/state")
                .and_then(Value::as_str)
        })
        .map(|s| s.trim_start_matches("TASK_STATE_").to_string())
        .collect()
}

#[test]
fn a_runs_state_is_its_tasks_through_one_table_and_the_stream_carries_each_in_order() {
    let ws = Ws::new("table");
    let now = t0();
    let (mut t, run) = task_and_run(&ws.0);
    let name = format!("widget run {}", run.id());
    // made, its first step not started: still submitted
    assert_eq!(t.state, store::SUBMITTED);
    assert!(
        t.status_text
            .contains(&format!("{name} is started: its first step, build")),
        "{}",
        t.status_text
    );
    assert_eq!(t.run.as_ref().map(|r| r.id.as_str()), Some(run.id()));
    assert!(
        !runs::observe(&mut t).unwrap(),
        "nothing changed, yet the task did"
    );

    // running a step: working, saying which
    write(&run, now, &[started("build")]);
    assert!(runs::observe(&mut t).unwrap());
    assert_eq!(
        (t.state.as_str(), t.status_text.as_str()),
        (
            store::WORKING,
            &*format!("{name}: build is running (round 1)")
        )
    );
    write(&run, now, &to_approve());
    // at the owner's decision, which has not started: working, at approve
    runs::observe(&mut t).unwrap();
    assert_eq!(
        (t.state.as_str(), t.status_text.as_str()),
        (store::WORKING, &*format!("{name}: it is at approve"))
    );
    write(&run, now, &[started("approve")]);
    // an owner decision running, its card not filed yet: working
    runs::observe(&mut t).unwrap();
    assert_eq!(
        (t.state.as_str(), t.status_text.as_str()),
        (
            store::WORKING,
            &*format!("{name}: approve is running (round 1)")
        )
    );
    // its card filed: the task asks for input, with the card's own question
    write(&run, now, &[Event::Card { card: "D-9".into() }]);
    runs::observe(&mut t).unwrap();
    assert_eq!(t.state, store::INPUT_REQUIRED);
    assert!(
        t.status_text
            .starts_with("Land widget#7 as it is? (the owner's decision card D-9"),
        "{}",
        t.status_text
    );
    assert_eq!(t.card, "D-9");
    let wire = t.wire(None);
    assert_eq!(wire["metadata"]["card"], "D-9");
    assert_eq!(wire["metadata"]["product"], "widget");
    assert_eq!(wire["contextId"], "ctx-1");

    // done: completed, the run's output and verdicts its artifacts. (The
    // owner's answer on approve is the run engine's to write - the next
    // test's; here a second run of the pipeline skips approve to its end.)
    let w = Ws::new("table-done");
    let (_, r2) = task_and_run(&w.0);
    write(&r2, now, &[started("build")]);
    write(&r2, now, &to_approve());
    write(
        &r2,
        now,
        &[
            Event::Skipped {
                step: "approve".into(),
                reason: "not asked in this test".into(),
            },
            moved("done"),
        ],
    );
    let done = status_of(&r2.state().unwrap());
    assert_eq!(done.state, store::COMPLETED);
    let texts: Vec<(String, String)> = done
        .artifacts
        .iter()
        .map(|a| {
            (
                a["name"].as_str().unwrap().to_string(),
                a["parts"][0]["text"].as_str().unwrap().to_string(),
            )
        })
        .collect();
    assert_eq!(
        texts,
        [
            ("pr".to_string(), "widget#7".to_string()),
            ("summary".into(), "Adds the widget".into()),
            (
                "verdicts".into(),
                "review: approved at 4f2a9c1e0b7d by steward: tests cover it".into()
            ),
        ]
    );
    assert!(t.follow(&done));
    assert_eq!(t.state, store::COMPLETED);
    // the stream: each state in order, the artifacts before the end
    assert_eq!(
        states(&t),
        [
            "SUBMITTED",
            "SUBMITTED",
            "WORKING",
            "WORKING",
            "WORKING",
            "INPUT_REQUIRED",
            "COMPLETED"
        ]
    );
    let kinds: Vec<&str> = t
        .events
        .iter()
        .rev()
        .take(4)
        .map(|e| {
            if e.get("artifactUpdate").is_some() {
                "artifact"
            } else {
                "status"
            }
        })
        .collect();
    assert_eq!(kinds, ["status", "artifact", "artifact", "artifact"]);
    // a finished task follows nothing more
    assert!(!t.follow(&status_of(&run.state().unwrap())));
}

#[test]
fn input_required_is_the_owners_card_and_only_his_answer_resumes_the_task_in_its_context() {
    let ws = Ws::new("ask");
    let now = t0();
    let mut cards = Decide::default();
    let (mut t, run) = task_and_run(&ws.0);
    let (id, ctx) = (t.id.clone(), t.context_id.clone());

    // build fails; its unmatched sends the run to ask, and the engine files
    // the owner's card
    write(
        &run,
        now,
        &[
            started("build"),
            Event::Failed {
                step: "build".into(),
                reason: "the build broke".into(),
            },
        ],
    );
    advance(&run, now, &mut cards).unwrap();
    assert_eq!(cards.asked.len(), 1, "no card was filed");
    runs::observe(&mut t).unwrap();
    assert_eq!(t.state, store::INPUT_REQUIRED);
    assert_eq!(t.card, "D-1");
    let question = cards.asked[0].1.choice.clone();
    assert!(
        question.starts_with(&format!(
            "Let widget run {} go on to review, run build again, or stop it here?",
            run.id()
        )),
        "{question}"
    );
    assert!(t.status_text.starts_with(&question), "{}", t.status_text);

    // an answer relayed by core is no answer: a new card, and the task asks on it
    cards.answer_last("retry", "core");
    advance(&run, now, &mut cards).unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(
        (t.state.as_str(), t.card.as_str()),
        (store::INPUT_REQUIRED, "D-2")
    );

    // the owner's own answer resumes the run, and the task with it: the
    // same task, the same context
    cards.answer_last("retry", "focus_flow");
    advance(&run, now, &mut cards).unwrap();
    assert!(runs::observe(&mut t).unwrap());
    assert_eq!(
        (t.id.as_str(), t.context_id.as_str()),
        (id.as_str(), ctx.as_str())
    );
    assert_eq!(t.state, store::WORKING);
    assert_eq!(t.card, "", "the card it answered is still on the task");
    assert_eq!(
        states(&t),
        [
            "SUBMITTED",
            "SUBMITTED",
            "INPUT_REQUIRED",
            "INPUT_REQUIRED",
            "WORKING"
        ]
    );
    let wire = t.wire(None);
    assert_eq!(wire["status"]["state"], store::WORKING);
    assert!(wire["metadata"].get("card").is_none());

    // build fails again; the owner stops the run on his card: canceled
    write(
        &run,
        now,
        &[
            started("build"),
            Event::Failed {
                step: "build".into(),
                reason: "broke again".into(),
            },
        ],
    );
    advance(&run, now, &mut cards).unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(t.state, store::INPUT_REQUIRED);
    cards.answer_last("stop", "shell");
    advance(&run, now, &mut cards).unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(t.state, store::CANCELED);
    assert_eq!(
        t.status_text,
        format!(
            "The owner stopped widget run {} on his decision card D-3.",
            run.id()
        )
    );
}

#[test]
fn a_parked_or_halted_run_asks_on_the_owners_card_and_one_he_ends_is_canceled() {
    let ws = Ws::new("parked");
    let now = t0();
    let mut cards = Decide::default();
    let (mut t, run) = task_and_run(&ws.0);

    // a bill past its budget parks it on its way to review: the limit's card
    write(
        &run,
        now,
        &[
            started("build"),
            Event::Cost {
                step: Some("build".into()),
                usd: 6.0,
                note: None,
            },
            Event::Returned {
                step: "build".into(),
                handover: obj(
                    json!({"pr": "widget#7", "head": HEAD, "summary": "Adds the widget"}),
                ),
            },
        ],
    );
    advance(&run, now, &mut cards).unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(t.state, store::INPUT_REQUIRED);
    assert!(
        t.status_text.starts_with(&format!(
            "Let widget run {} go on to review, or stop it here?",
            run.id()
        )),
        "{}",
        t.status_text
    );

    // a line that is not its next event halts it: working until the card
    // about its record is filed, then asking on it; his end on that card,
    // named in its record, cancels it
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(&mut f, b"{\"seq\":99,\"at\":\"2026-12-07T11:21:00+11:00\",\"by\":\"x\",\"event\":\"cost\",\"usd\":1}\n").unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(t.state, store::WORKING);
    assert!(
        t.status_text
            .contains("is halted - its record has 1 problem"),
        "{}",
        t.status_text
    );
    advance(&run, now, &mut cards).unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(t.state, store::INPUT_REQUIRED);
    assert!(t.status_text.starts_with(&format!(
        "Repair the record of widget run {} so it goes on, or end the run?",
        run.id()
    )));
    cards.answer_last("end", "shell");
    advance(&run, now, &mut cards).unwrap();
    let card = cards.asked.last().unwrap().0.clone();
    let st = run.state().unwrap();
    assert_eq!(
        st.stopped
            .as_ref()
            .map(|s| (s.by.as_str(), s.card.as_str())),
        Some(("owner", card.as_str()))
    );
    let mut old = t.clone();
    runs::observe(&mut t).unwrap();
    assert_eq!(
        (t.state.as_str(), t.status_text.as_str()),
        (
            store::CANCELED,
            format!(
                "The owner stopped widget run {} on his decision card {card}; its record had problems, and is kept as it was.",
                run.id()
            )
            .as_str()
        )
    );
    // a record ended so before its end was named in it reads as it did:
    // halted for good, failed
    let lines: Vec<String> = std::fs::read_to_string(run.events_path())
        .unwrap()
        .lines()
        .filter(|l| !l.contains("\"stopped\""))
        .map(|l| format!("{l}\n"))
        .collect();
    std::fs::write(run.events_path(), lines.concat()).unwrap();
    runs::observe(&mut old).unwrap();
    assert_eq!(old.state, store::FAILED);
    assert!(
        old.status_text.contains("is halted for good"),
        "{}",
        old.status_text
    );
}

/// A halted run the owner ends on a card that asked him whether to - the
/// peer's stop card, say - is canceled, not failed: its record names him.
#[test]
fn a_halted_run_the_owner_ends_on_a_stop_card_is_canceled() {
    let ws = Ws::new("halted-end");
    let now = t0();
    let mut cards = Decide::default();
    let (mut t, run) = task_and_run(&ws.0);
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(&mut f, b"{\"seq\":99,\"at\":\"2026-12-07T11:21:00+11:00\",\"by\":\"x\",\"event\":\"cost\",\"usd\":1}\n").unwrap();
    advance(&run, now, &mut cards).unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(t.state, store::INPUT_REQUIRED);
    cel_pipeline::engine::end(&run, now, "D-9", "shell", "the ff app asked to stop it").unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(
        (t.state.as_str(), t.status_text.as_str()),
        (
            store::CANCELED,
            format!(
                "The owner stopped widget run {} on his decision card D-9; its record had problems, and is kept as it was.",
                run.id()
            )
            .as_str()
        )
    );
}

/// The owner stops a run from the dashboard, which names no card: the task
/// says so in each state the stop can leave the run in - done, a step still
/// being stopped, and halted over its record - never "on his decision card ".
#[test]
fn a_run_the_owner_stops_from_the_dashboard_names_no_card() {
    let now = t0();
    let mut cards = Decide::default();

    let ws = Ws::new("dashboard-stop-done");
    let (mut t, run) = task_and_run(&ws.0);
    owners_stop(&run, now, None, &mut cards).unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(
        (t.state.as_str(), t.status_text.as_str()),
        (
            store::CANCELED,
            format!(
                "The owner stopped widget run {} from the dashboard.",
                run.id()
            )
            .as_str()
        )
    );

    let ws = Ws::new("dashboard-stop-step");
    let (mut t, run) = task_and_run(&ws.0);
    write(&run, now, &[started("build")]);
    owners_stop(&run, now, None, &mut cards).unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(
        (t.state.as_str(), t.status_text.as_str()),
        (
            store::WORKING,
            format!(
                "The owner ended widget run {} from the dashboard: build, the step it is at, is being stopped.",
                run.id()
            )
            .as_str()
        )
    );

    let ws = Ws::new("dashboard-stop-halted");
    let (mut t, run) = task_and_run(&ws.0);
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(&mut f, b"{\"seq\":99,\"at\":\"2026-12-07T11:21:00+11:00\",\"by\":\"x\",\"event\":\"cost\",\"usd\":1}\n").unwrap();
    owners_stop(&run, now, None, &mut cards).unwrap();
    runs::observe(&mut t).unwrap();
    assert_eq!(
        (t.state.as_str(), t.status_text.as_str()),
        (
            store::CANCELED,
            format!(
                "The owner stopped widget run {} from the dashboard; its record had problems, and is kept as it was.",
                run.id()
            )
            .as_str()
        )
    );
}
