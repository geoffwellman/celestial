//! Run records (docs/pipelines.md "Runs"): a run's log is append-only, the
//! state is derived from it, an event that does not fit is refused with
//! nothing written, and two writers on one run - real processes - never
//! interleave a write.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;

use cel_pipeline::{Event, Position, Run, RunError, StepStatus, EVENTS};
use serde_json::{json, Map, Value};

/// How often a writer's name is repeated in each of its notes: lines long
/// enough that one written in pieces would show.
const PAD: usize = 1500;

/// intake > implement > review (back to implement on changes) > land.
fn pipeline() -> Value {
    json!({
        "pipeline": "widget",
        "version": 1,
        "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h", "back_edges": 3},
        "steps": [
            {"id": "intake", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"},
             "returns": {"task": "text", "acceptance_criteria": "criterion[]"}},
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "max_rounds": 3,
             "takes": {"task": "text", "acceptance_criteria": "criterion[]"},
             "returns": {"pr": "pr", "head": "sha"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"pr": "pr", "head": "sha"},
             "returns": {"verdict": "approved|changes"},
             "next": [{"if": "verdict=changes", "to": "implement"}]},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}",
             "takes": {"pr": "pr"}, "returns": {"merged_sha": "sha"}}
        ]
    })
}

fn obj(v: Value) -> Map<String, Value> {
    match v {
        Value::Object(o) => o,
        _ => panic!("not an object"),
    }
}

/// A fresh folder standing for a workspace, removed when dropped.
struct Ws(PathBuf);

impl Ws {
    fn new(name: &str) -> Ws {
        let d = std::env::temp_dir().join(format!("cel-run-{}-{name}", std::process::id()));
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

fn new_run(ws: &Path) -> Run {
    Run::create(
        ws,
        &pipeline(),
        "owner",
        obj(json!({"request": "Add a widget"})),
        "owner",
    )
    .unwrap()
}

fn started(step: &str) -> Event {
    Event::Started {
        step: step.into(),
        image: None,
    }
}

fn returned(step: &str, h: Value) -> Event {
    Event::Returned {
        step: step.into(),
        handover: obj(h),
    }
}

/// A move; by a rule, named by its `if` (the only rule here is review's
/// next[0]).
fn moved(to: &str, rule: Option<usize>) -> Event {
    Event::Moved {
        to: to.into(),
        rule,
        cond: rule.map(|_| "verdict=changes".into()),
        reason: None,
        limit: None,
        then: None,
    }
}

fn cost(step: Option<&str>, usd: f64) -> Event {
    Event::Cost {
        step: step.map(String::from),
        usd,
        note: None,
    }
}

const HEAD1: &str = "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567";
const HEAD2: &str = "1111111111222222222233333333334444444444";

#[test]
fn a_run_record_holds_steps_handover_verdicts_and_costs_in_an_append_only_log() {
    let ws = Ws::new("record");
    let run = new_run(&ws.0);
    assert_eq!(
        run.dir(),
        ws.0.join(".cel/runs/widget").join(run.id()).as_path()
    );
    let st = run.state().unwrap();
    assert_eq!(st.status(), "new");
    assert_eq!(st.at, Position::Step(0));
    assert_eq!(st.input["request"], "Add a widget");

    let events = [
        started("intake"),
        returned(
            "intake",
            json!({"task": "Add a widget", "acceptance_criteria": [{"id": "a1", "text": "It is added"}]}),
        ),
        cost(Some("intake"), 0.25),
        moved("implement", None),
        started("implement"),
        returned("implement", json!({"pr": "widget#7", "head": HEAD1})),
        cost(Some("implement"), 1.5),
        moved("review", None),
        started("review"),
        returned("review", json!({"verdict": "changes"})),
        Event::Verdict {
            step: "review".into(),
            verdict: "changes".into(),
            head: Some(HEAD1.into()),
            note: Some("a test is missing".into()),
            scope_drift: None,
        },
        moved("implement", Some(0)),
        started("implement"),
        returned("implement", json!({"pr": "widget#7", "head": HEAD2})),
        cost(Some("implement"), 0.75),
        cost(None, 0.5),
        moved("review", None),
        started("review"),
    ];
    let mut before = std::fs::read(run.events_path()).unwrap();
    for (n, ev) in events.iter().enumerate() {
        let seq = run.append("steward", ev).unwrap();
        assert_eq!(seq, n as u64 + 2);
        let after = std::fs::read(run.events_path()).unwrap();
        // append-only: what was there is still there, byte for byte, and
        // one whole line follows it
        assert!(after.starts_with(&before), "event {n} rewrote the log");
        let added = &after[before.len()..];
        assert_eq!(added.iter().filter(|b| **b == b'\n').count(), 1);
        assert_eq!(added.last(), Some(&b'\n'));
        before = after;
    }

    let st = run.state().unwrap();
    assert!(st.problems.is_empty(), "{:?}", st.problems);
    assert_eq!(st.events, events.len() as u64 + 1);
    assert_eq!(st.status(), "running");
    assert_eq!(st.at, Position::Step(2));
    let [intake, implement, review, land] = &st.steps[..] else {
        panic!("four steps")
    };
    assert_eq!((intake.status, intake.rounds), (StepStatus::Returned, 1));
    assert_eq!(
        (implement.status, implement.rounds),
        (StepStatus::Returned, 2)
    );
    assert_eq!((review.status, review.rounds), (StepStatus::Running, 2));
    assert_eq!((land.status, land.rounds), (StepStatus::Pending, 0));
    // the handover is the latest round's
    assert_eq!(implement.handover.as_ref().unwrap()["head"], HEAD2);
    assert_eq!(
        intake.handover.as_ref().unwrap()["acceptance_criteria"][0]["id"],
        "a1"
    );
    assert_eq!(review.verdicts.len(), 1);
    assert_eq!(review.verdicts[0].verdict, "changes");
    assert_eq!(review.verdicts[0].head.as_deref(), Some(HEAD1));
    assert_eq!(implement.cost_usd, 2.25);
    assert_eq!(st.cost_usd(), 3.0);
    let rule_moves: Vec<_> = st
        .moves
        .iter()
        .filter(|m| m.rule.is_some())
        .map(|m| (m.from, m.to))
        .collect();
    assert_eq!(rule_moves, [(Position::Step(2), Position::Step(1))]);

    // the JSON form the show command prints
    let j = st.to_json();
    assert_eq!(j["status"], "running");
    assert_eq!(j["at"], "review");
    assert_eq!(j["steps"][1]["rounds"], 2);
    assert_eq!(j["steps"][2]["state"], "running");
    assert_eq!(j["moves"][2]["rule"], 0);
    assert_eq!(j["moves"][2]["from"], "review");
    assert_eq!(j["cost_usd"], 3.0);
}

// What the dashboard's run view reads: each step as the run's pipeline
// declares it (kind, lifespan, owner, its agent, where it runs, its rules
// with which go back and how much of their limit is used), each field it
// takes with the value it is handed and who gave it, the run's limits as
// they stand, and its log without the bodies.
#[test]
fn show_json_gives_each_steps_definition_its_handover_in_and_the_log() {
    let ws = Ws::new("show-json");
    let run = new_run(&ws.0);
    let events = [
        started("intake"),
        returned(
            "intake",
            json!({"task": "Add a widget", "acceptance_criteria": []}),
        ),
        moved("implement", None),
        started("implement"),
        returned("implement", json!({"pr": "widget#7", "head": HEAD1})),
        moved("review", None),
        started("review"),
        returned("review", json!({"verdict": "changes"})),
        moved("implement", Some(0)),
        started("implement"),
    ];
    for ev in &events {
        run.append("steward", ev).unwrap();
    }
    let j = run.state().unwrap().to_json();
    let salt = run.id().rsplit('-').next().unwrap().to_string();
    let step = |id: &str| {
        j["steps"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"] == id)
            .unwrap()
            .clone()
    };

    let intake = step("intake");
    assert_eq!(
        (
            intake["kind"].as_str(),
            intake["lifespan"].as_str(),
            intake["owner"].as_str()
        ),
        (Some("agent"), Some("long-lived"), Some("product-agent"))
    );
    assert_eq!(intake["agent"], "widget-orch");
    assert_eq!(
        intake["takes"],
        json!([{"name": "request", "type": "text", "value": "Add a widget", "from": "input"}])
    );
    assert_eq!(
        intake["returns"][0],
        json!({"name": "acceptance_criteria", "type": "criterion[]"})
    );

    let implement = step("implement");
    assert_eq!(implement["lifespan"], "one-time");
    assert_eq!(implement["agent"], format!("widget-{salt}-implement-r2"));
    assert_eq!(implement["runs_on"], "host");
    assert_eq!(implement["timeout_secs"], 3600);
    assert_eq!(
        implement["takes"][0],
        json!({"name": "acceptance_criteria", "type": "criterion[]", "value": [], "from": "intake"})
    );

    let review = step("review");
    assert_eq!(
        review["takes"][1],
        json!({"name": "pr", "type": "pr", "value": "widget#7", "from": "implement"})
    );
    // the back-edge, with the target's max_rounds as its limit, two used
    assert_eq!(
        review["next"],
        json!([{"if": "verdict=changes", "to": "implement", "limit": null, "back_edge": true,
        "limit_key": "steps.implement.max_rounds", "used": 2, "may": 3}])
    );

    let land = step("land");
    assert_eq!(
        (
            land["kind"].as_str(),
            land["run"].as_str(),
            land["agent"].as_str()
        ),
        (Some("script"), Some("cel pr land {pr}"), None)
    );
    assert_eq!(land["takes"][0]["value"], "widget#7");

    assert_eq!(
        j["limits"],
        json!({"budget_usd": 5.0, "active_time_secs": 7200, "back_edges": {"used": 0, "may": 3}})
    );
    assert_eq!(j["halt_card"], Value::Null);
    let log = j["log"].as_array().unwrap();
    assert_eq!(log.len(), events.len() + 1);
    assert_eq!(
        log[0],
        json!({"seq": 1, "at": log[0]["at"], "by": "owner", "event": "run_created", "start": "owner"})
    );
    assert!(log.iter().all(|e| e.get("handover").is_none()
        && e.get("pipeline").is_none()
        && e.get("input").is_none()));
    assert_eq!(
        log[9],
        json!({"seq": 10, "at": log[9]["at"], "by": "steward", "event": "moved", "from": "review", "to": "implement", "rule": 0, "if": "verdict=changes"})
    );
}

#[test]
fn an_event_that_does_not_fit_the_run_is_refused_and_nothing_is_written() {
    let ws = Ws::new("refused");
    let run = new_run(&ws.0);
    let refused = |ev: Event, needle: &str| {
        let before = std::fs::read(run.events_path()).unwrap();
        match run.append("steward", &ev) {
            Err(RunError::Refused(why)) => assert!(why.contains(needle), "{why}"),
            other => panic!("{ev:?} was not refused: {other:?}"),
        }
        assert_eq!(std::fs::read(run.events_path()).unwrap(), before);
    };
    refused(started("review"), "the run is at intake, not review");
    refused(
        returned("intake", json!({"task": "x", "acceptance_criteria": []})),
        "intake is not running",
    );
    refused(moved("implement", None), "intake has not run");
    run.append("steward", &started("intake")).unwrap();
    refused(started("intake"), "intake is already running (round 1)");
    refused(moved("implement", None), "intake is still running");
    refused(
        returned("intake", json!({"task": "x"})),
        "intake returns acceptance_criteria (criterion[]), and it is missing",
    );
    refused(
        returned(
            "intake",
            json!({"task": "x", "acceptance_criteria": [{"id": "a1"}], "colour": "blue"}),
        ),
        "intake returns acceptance_criteria as a list whose [0] should be a criterion",
    );
    refused(
        returned(
            "intake",
            json!({"task": "x", "acceptance_criteria": [], "colour": "blue"}),
        ),
        "colour is not a field intake returns",
    );
    run.append(
        "steward",
        &returned("intake", json!({"task": "x", "acceptance_criteria": []})),
    )
    .unwrap();
    run.append("steward", &moved("implement", None)).unwrap();
    run.append("steward", &started("implement")).unwrap();
    refused(
        returned("implement", json!({"pr": "widget#7", "head": "main"})),
        "implement returns head as a sha (a commit id), not \"main\"",
    );
    run.append(
        "steward",
        &returned("implement", json!({"pr": "widget#7", "head": HEAD1})),
    )
    .unwrap();
    refused(moved("land", Some(0)), "implement has 0 next rules");
    refused(moved("nowhere", None), "\"nowhere\" is not a step");
    refused(cost(Some("implement"), -1.0), "0 or more");
    run.append("steward", &moved("review", None)).unwrap();
    run.append("steward", &started("review")).unwrap();
    run.append(
        "steward",
        &returned("review", json!({"verdict": "approved"})),
    )
    .unwrap();
    refused(
        moved("land", Some(0)),
        "review's next[0] goes to implement, not land",
    );
    drive(
        &run,
        &[
            moved("land", None),
            started("land"),
            returned("land", json!({"merged_sha": HEAD2})),
            moved("done", None),
        ],
    );
    refused(
        started("land"),
        "the run is done: only a verdict or a cost can still be recorded",
    );
    // a late cost or verdict is still recorded
    run.append("steward", &cost(Some("review"), 0.1)).unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.status(), "done");
    assert!(st.problems.is_empty(), "{:?}", st.problems);
}

/// Appends each of `events`, as the steward.
fn drive(run: &Run, events: &[Event]) {
    for ev in events {
        run.append("steward", ev)
            .unwrap_or_else(|e| panic!("{ev:?}: {e}"));
    }
}

/// `ev`, written by `by`, is refused with a reason holding `needle`, and
/// the log is as it was.
fn refused_by(run: &Run, by: &str, ev: Event, needle: &str) {
    let before = std::fs::read(run.events_path()).unwrap();
    match run.append(by, &ev) {
        Err(RunError::Refused(why)) => assert!(why.contains(needle), "{why}"),
        other => panic!("{ev:?} was not refused: {other:?}"),
    }
    assert_eq!(std::fs::read(run.events_path()).unwrap(), before);
}

fn moved_for(to: &str, reason: &str) -> Event {
    Event::Moved {
        to: to.into(),
        rule: None,
        cond: None,
        reason: Some(reason.into()),
        limit: None,
        then: None,
    }
}

fn decided(to: &str) -> Event {
    Event::Decided {
        to: to.into(),
        note: Some("go on".into()),
        card: Some("card-1".into()),
        via: Some("shell".into()),
    }
}

/// A run at review, which has just returned `verdict`.
fn at_review(ws: &Path, verdict: &str) -> Run {
    let run = new_run(ws);
    drive(
        &run,
        &[
            started("intake"),
            returned("intake", json!({"task": "x", "acceptance_criteria": []})),
            moved("implement", None),
            started("implement"),
            returned("implement", json!({"pr": "widget#7", "head": HEAD1})),
            moved("review", None),
            started("review"),
            returned("review", json!({"verdict": verdict})),
        ],
    );
    run
}

fn verdict(word: &str, head: Option<&str>, drift: Option<&str>) -> Event {
    Event::Verdict {
        step: "review".into(),
        verdict: word.into(),
        head: head.map(String::from),
        note: None,
        scope_drift: drift.map(String::from),
    }
}

// A VERDICT IS AT THE RUN'S CURRENT HEAD: the latest commit handed over
// before its step. One at another head (the change moved on: implement's
// round 2 handed over HEAD2), one that names no head, a word the step does
// not judge in, or a scope drift on a step that returns none is refused,
// the log as it was; the current head is taken whole or in its short form.
#[test]
fn a_verdict_is_taken_only_at_the_runs_current_head_and_in_its_steps_words() {
    let ws = Ws::new("verdict-head");
    let run = at_review(&ws.0, "changes");
    drive(
        &run,
        &[
            moved("implement", Some(0)),
            started("implement"),
            returned("implement", json!({"pr": "widget#7", "head": HEAD2})),
            moved("review", None),
            started("review"),
        ],
    );
    refused_by(
        &run,
        "widget-pr-7-review",
        verdict("approved", Some(HEAD1), None),
        "a verdict on review is at the run's current head, 111111111122 (the latest commit handed over before review), not at 0a1b2c3d4e5f",
    );
    refused_by(
        &run,
        "widget-pr-7-review",
        verdict("approved", None, None),
        "a verdict on review names the head it judged: the run's current head is 111111111122",
    );
    refused_by(
        &run,
        "widget-pr-7-review",
        verdict("pass", Some(HEAD2), None),
        "review returns its verdict in verdict (approved|changes), so a verdict on it is one of those, not \"pass\"",
    );
    refused_by(
        &run,
        "widget-pr-7-review",
        verdict("approved", Some(HEAD2), Some("size")),
        "review returns no scope_drift",
    );
    run.append(
        "widget-pr-7-review",
        &verdict("approved", Some(&HEAD2[..12]), None),
    )
    .unwrap();
    let st = run.state().unwrap();
    assert!(st.problems.is_empty(), "{:?}", st.problems);
    let v = st.steps[2].verdicts.last().unwrap();
    assert_eq!(
        (v.verdict.as_str(), v.head.as_deref(), v.by.as_str()),
        ("approved", Some(&HEAD2[..12]), "widget-pr-7-review")
    );
}

#[test]
fn a_run_moves_by_the_first_rule_that_holds_else_to_the_next_step_in_the_file() {
    let ws = Ws::new("moves");
    // review approved: no rule holds, so the run goes on to land, and only there
    let run = at_review(&ws.0, "approved");
    let r = |ev, needle| refused_by(&run, "steward", ev, needle);
    r(
        moved("done", None),
        "review goes on to land, the next step in the file (done after the last), not done",
    );
    r(moved("intake", None), "review goes on to land");
    r(
        moved("implement", Some(0)),
        "review's next[0] (verdict=changes) does not hold: review returned verdict: \"approved\"",
    );
    r(
        moved_for("land", "a limit"),
        "a move for the engine's own reason goes to ask or park, not land",
    );
    // a step runs again only once the run has moved back to it
    r(
        started("review"),
        "review has returned here: the run moves - back to it, by a rule - before it runs again",
    );
    r(
        Event::Skipped {
            step: "review".into(),
            reason: "x".into(),
        },
        "review has returned here",
    );
    run.append("steward", &moved("land", None)).unwrap();

    // review asked for changes: next[0] holds, so the run goes back by it
    let run = at_review(&ws.0, "changes");
    let r = |ev, needle| refused_by(&run, "steward", ev, needle);
    r(
        moved("land", None),
        "review's next[0] (verdict=changes) holds for what review returned: the run moves by it, to implement",
    );
    run.append("steward", &moved("implement", Some(0))).unwrap();
    // back at implement, whose last round returned: it has not run since
    r(
        moved("review", None),
        "implement has not run since the run got to it",
    );
    drive(&run, &[started("implement")]);
    r(moved("review", None), "implement is still running");

    // the engine's own reason (a limit) moves the run to ask or park, rule or not
    let run = at_review(&ws.0, "changes");
    run.append(
        "steward",
        &moved_for("ask", "implement has had its 3 rounds"),
    )
    .unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.status(), "waiting");
    assert_eq!(
        st.moves.last().unwrap().reason.as_deref(),
        Some("implement has had its 3 rounds")
    );
}

#[test]
fn a_failed_step_moves_the_run_only_to_its_unmatched() {
    let ws = Ws::new("failed");
    let run = new_run(&ws.0);
    drive(
        &run,
        &[
            started("intake"),
            Event::Failed {
                step: "intake".into(),
                reason: "the ask is not clear".into(),
            },
        ],
    );
    let r = |ev, needle| refused_by(&run, "steward", ev, needle);
    // intake's unmatched is the default, park
    r(
        moved("implement", None),
        "intake failed, so the run goes to its unmatched, park, not implement",
    );
    r(
        moved_for("ask", "a limit"),
        "intake failed, so the run goes to its unmatched, park, not ask",
    );
    r(moved("done", None), "its unmatched, park, not done");
    run.append("steward", &moved("park", None)).unwrap();
    assert_eq!(run.state().unwrap().status(), "parked");
}

#[test]
fn only_the_engine_moves_a_waiting_run_and_a_waiting_run_records_no_new_cost() {
    let ws = Ws::new("decide");
    let run = at_review(&ws.0, "changes");
    refused_by(
        &run,
        "owner",
        decided("implement"),
        "the owner's decision is the run engine's to write",
    );
    run.append(
        "steward",
        &moved_for("park", "implement has had its 3 rounds"),
    )
    .unwrap();
    let r = |by, ev, needle| refused_by(&run, by, ev, needle);
    // through Run::update, no one moves a waiting run or decides for it
    r(
        "steward",
        moved("implement", None),
        "a move out of ask or park is the run engine's to write",
    );
    r(
        "owner",
        decided("implement"),
        "the owner's decision is the run engine's to write",
    );
    r(
        "steward",
        Event::Truncated { bytes: 3 },
        "cel writes truncated itself",
    );
    // a waiting run spends nothing and is judged on nothing new
    r(
        "steward",
        cost(Some("review"), 1.0),
        "the run is parked with the product agent: no cost is recorded while it waits; a bill for a step's round that has already ended is a late_cost",
    );
    r(
        "reviewer",
        Event::Verdict {
            step: "review".into(),
            verdict: "approved".into(),
            head: None,
            note: None,
            scope_drift: None,
        },
        "no verdict is recorded while it waits",
    );
    // a late bill for a round that ended is kept, and moves nothing
    let late = |step: &str| Event::LateCost {
        step: step.into(),
        usd: 0.4,
        note: Some("the review's tokens, billed late".into()),
    };
    r(
        "steward",
        late("land"),
        "land has not run: a late_cost is a bill for a round that ended",
    );
    run.append("steward", &late("review")).unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.status(), "parked");
    assert_eq!(st.cost_usd(), 0.4);
    assert!(st.costs[0].late);
    assert_eq!(st.to_json()["costs"][0]["late"], true);

    // a decision written by hand, not answering the card the run waits
    // on, is a problem, and the run does not move
    let st = run.state().unwrap();
    raw(
        &run,
        json!({"seq": st.last_seq + 1, "at": st.updated_at, "by": "owner", "event": "decided",
               "to": "implement", "card": "card-9", "via": "shell"}),
    );
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Park);
    assert!(
        st.problems[0].contains(
            "waits on no card: a decision is the owner's answer on the card the run waits on"
        ),
        "{:?}",
        st.problems
    );
}

/// Appends `line` to the run's log as it is, one line, by hand.
fn raw(run: &Run, line: Value) {
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(&mut f, format!("{line}\n").as_bytes()).unwrap();
}

fn raw_cost(seq: u64, at: &str, usd: f64) -> Value {
    json!({"seq": seq, "at": at, "by": "someone", "event": "cost", "usd": usd})
}

#[test]
fn a_line_whose_seq_is_not_the_next_is_a_problem_and_is_not_applied() {
    let ws = Ws::new("seq");
    let run = new_run(&ws.0);
    let at = run.state().unwrap().created_at;
    drive(&run, &[started("intake")]);
    // a duplicate of seq 2, a gap to 5, then 4 and 3 out of order
    raw(&run, raw_cost(2, &at, 1.0));
    raw(&run, raw_cost(5, &at, 2.0));
    raw(&run, raw_cost(4, &at, 4.0));
    raw(&run, raw_cost(3, &at, 8.0));
    let st = run.state().unwrap();
    assert_eq!(
        st.problems,
        [
            "line 3 (seq 2): its seq should be 3, one more than the event before it",
            "line 4 (seq 5): its seq should be 3, one more than the event before it",
            "line 5 (seq 4): its seq should be 3, one more than the event before it",
        ]
    );
    // only seq 3, the next event, is applied
    assert_eq!(st.cost_usd(), 8.0);
    assert_eq!((st.events, st.last_seq), (3, 3));
    // and the run is halted: nothing more is written to it
    let before = std::fs::read(run.events_path()).unwrap();
    match run.append("steward", &cost(None, 0.5)) {
        Err(RunError::Halted(why)) => assert!(
            why.contains(
                "is halted: its record has 3 problems (line 3 (seq 2): its seq should be 3"
            ),
            "{why}"
        ),
        other => panic!("not refused: {other:?}"),
    }
    assert_eq!(std::fs::read(run.events_path()).unwrap(), before);
    assert_eq!(run.state().unwrap().status(), "halted");
}

#[test]
fn a_line_whose_at_goes_back_is_a_problem_and_is_not_applied() {
    let ws = Ws::new("at");
    let run = new_run(&ws.0);
    raw(&run, raw_cost(2, "2026-01-01T00:00:00+00:00", 1.0));
    let st = run.state().unwrap();
    assert_eq!(st.problems.len(), 1, "{:?}", st.problems);
    assert!(
        st.problems[0].starts_with(
            "line 2 (seq 2): its at, 2026-01-01T00:00:00+00:00, is before the event before it"
        ),
        "{:?}",
        st.problems
    );
    assert_eq!(st.cost_usd(), 0.0);
    assert!(matches!(
        run.append("steward", &cost(None, 2.0)),
        Err(RunError::Halted(_))
    ));

    // a writer's own times never go back: a clock behind the log's last
    // event writes that event's time
    let run = new_run(&ws.0);
    let created = run.state().unwrap().created_at;
    run.append_at("steward", 0, &cost(None, 2.0)).unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.costs[0].at, created);
    assert!(st.problems.is_empty(), "{:?}", st.problems);
}

#[test]
fn an_update_writes_all_its_events_in_one_write_or_none() {
    let ws = Ws::new("update");
    let run = new_run(&ws.0);
    let before = std::fs::read(run.events_path()).unwrap();
    // the second event does not fit the state the first leaves: nothing is written
    match run.update("steward", |st| {
        assert_eq!(st.at, Position::Step(0));
        Ok::<_, RunError>(vec![started("intake"), started("review")])
    }) {
        Err(RunError::Refused(why)) => assert_eq!(
            why,
            "event 2 of 2 (step_started): the run is at intake, not review: a step starts only where the run is (it moves there first)"
        ),
        other => panic!("{other:?}"),
    }
    assert_eq!(std::fs::read(run.events_path()).unwrap(), before);
    // what decide refuses is its own error, and nothing is written
    let mine = run.update("steward", |_| Err(RunError::Busy("not now".into())));
    assert!(matches!(mine, Err(RunError::Busy(s)) if s == "not now"));
    assert_eq!(std::fs::read(run.events_path()).unwrap(), before);

    let (st, seq) = run
        .update("steward", |_| {
            Ok::<_, RunError>(vec![
                started("intake"),
                returned("intake", json!({"task": "x", "acceptance_criteria": []})),
                moved("implement", None),
            ])
        })
        .unwrap();
    assert_eq!(seq, 4);
    assert_eq!(st.at, Position::Step(1));
    let after = std::fs::read(run.events_path()).unwrap();
    assert!(after.starts_with(&before));
    assert_eq!(
        after[before.len()..]
            .iter()
            .filter(|b| **b == b'\n')
            .count(),
        3
    );
    assert_eq!(run.state().unwrap().at, Position::Step(1));
    // nothing to write writes nothing
    let (_, seq) = run
        .update("steward", |_| Ok::<_, RunError>(Vec::new()))
        .unwrap();
    assert_eq!(seq, 4);
    assert_eq!(std::fs::read(run.events_path()).unwrap(), after);
}

#[test]
fn two_updates_at_once_each_see_the_others_events() {
    const EACH: usize = 15;
    let ws = Ws::new("lost");
    let run = new_run(&ws.0);
    let go = std::sync::Arc::new(std::sync::Barrier::new(2));
    let threads: Vec<_> = (0..2)
        .map(|w| {
            let (run, go) = (run.clone(), go.clone());
            std::thread::spawn(move || {
                go.wait();
                for _ in 0..EACH {
                    run.update(&format!("w{w}"), |st| {
                        // decide slowly, so an update that did not hold the
                        // lock across deciding and writing would lose one
                        let seen = st.costs.len();
                        std::thread::sleep(Duration::from_millis(3));
                        Ok::<_, RunError>(vec![Event::Cost {
                            step: None,
                            usd: 1.0,
                            note: Some(seen.to_string()),
                        }])
                    })
                    .unwrap();
                }
            })
        })
        .collect();
    for t in threads {
        t.join().unwrap();
    }
    let st = run.state().unwrap();
    assert!(st.problems.is_empty(), "{:?}", st.problems);
    // each update saw every cost written before it, the other writer's too
    let seen: Vec<usize> = st
        .costs
        .iter()
        .map(|c| c.note.as_deref().unwrap().parse().unwrap())
        .collect();
    assert_eq!(seen, (0..2 * EACH).collect::<Vec<_>>());
    assert!(st.costs.iter().any(|c| c.by == "w0") && st.costs.iter().any(|c| c.by == "w1"));
}

#[test]
fn a_run_is_created_only_against_a_valid_pipeline_by_who_may_start_it() {
    let ws = Ws::new("create");
    let mut bad = pipeline();
    bad["limits"].as_object_mut().unwrap().remove("budget_usd");
    match Run::create(&ws.0, &bad, "owner", obj(json!({"request": "x"})), "owner") {
        Err(RunError::Pipeline(ps)) => assert!(ps.iter().any(|p| p.field == "limits.budget_usd")),
        other => panic!("{other:?}"),
    }
    match Run::create(
        &ws.0,
        &pipeline(),
        "a2a",
        obj(json!({"request": "x"})),
        "owner",
    ) {
        Err(RunError::Refused(why)) => {
            assert!(
                why.contains("widget's pipeline is started by owner, not a2a"),
                "{why}"
            )
        }
        other => panic!("{other:?}"),
    }
    match Run::create(
        &ws.0,
        &pipeline(),
        "owner",
        obj(json!({"request": 4})),
        "owner",
    ) {
        Err(RunError::Refused(why)) => assert!(
            why.contains("the run takes request as a text (free text), not 4"),
            "{why}"
        ),
        other => panic!("{other:?}"),
    }
    assert!(
        !ws.0.join(".cel/runs").exists(),
        "a refused run left something behind"
    );
    // two runs, two ids, listed oldest first
    let a = new_run(&ws.0);
    let b = new_run(&ws.0);
    assert_ne!(a.id(), b.id());
    let all: Vec<String> = Run::all(&ws.0, None)
        .unwrap()
        .iter()
        .map(|r| r.id().to_string())
        .collect();
    let mut want = vec![a.id().to_string(), b.id().to_string()];
    want.sort();
    assert_eq!(all, want);
    assert!(Run::open(&ws.0, "widget", "../../etc").is_err());
}

#[test]
fn a_last_line_torn_by_a_crash_is_dropped_and_said_elsewhere_it_halts_the_run() {
    let ws = Ws::new("torn");
    let run = new_run(&ws.0);
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(&mut f, br#"{"seq":2,"at":"2026-12-0"#).unwrap();
    // read without the lock, a line still being written is not a problem
    assert!(run.state().unwrap().problems.is_empty());
    // under the lock no writer is halfway through a line: it is a crash's,
    // and with every line before it whole it is dropped, and said
    run.append("steward", &started("intake")).unwrap();
    let text = std::fs::read_to_string(run.events_path()).unwrap();
    let lines: Vec<Value> = text
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(lines.len(), 3, "{text}");
    assert_eq!(
        (
            lines[1]["event"].as_str(),
            lines[1]["by"].as_str(),
            lines[1]["bytes"].as_u64()
        ),
        (Some("truncated"), Some("cel"), Some(24))
    );
    assert_eq!(
        (lines[2]["seq"].as_u64(), lines[2]["event"].as_str()),
        (Some(3), Some("step_started"))
    );
    let st = run.state().unwrap();
    assert!(st.problems.is_empty(), "{:?}", st.problems);
    assert_eq!(st.steps[0].status, StepStatus::Running);

    // a torn last line after another problem is not dropped: the run halts
    let run = new_run(&ws.0);
    let at = run.state().unwrap().created_at;
    raw(&run, raw_cost(5, &at, 1.0));
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(&mut f, br#"{"seq":2,"at":"2026-12-0"#).unwrap();
    let before = std::fs::read(run.events_path()).unwrap();
    match run.append("steward", &started("intake")) {
        Err(RunError::Halted(why)) => assert!(why.contains("its record has 2 problems"), "{why}"),
        other => panic!("not refused: {other:?}"),
    }
    assert_eq!(std::fs::read(run.events_path()).unwrap(), before);

    // a whole last line that only lacks its newline is applied, and the
    // next write starts a line of its own
    let run = new_run(&ws.0);
    run.append("steward", &started("intake")).unwrap();
    let log = std::fs::read(run.events_path()).unwrap();
    std::fs::write(run.events_path(), &log[..log.len() - 1]).unwrap();
    run.append("steward", &cost(Some("intake"), 1.0)).unwrap();
    let st = run.state().unwrap();
    assert!(st.problems.is_empty(), "{:?}", st.problems);
    assert_eq!((st.events, st.cost_usd()), (3, 1.0));
}

/// A `stopped` line by the owner, at `at`, with the card and the way given
/// (each left out when None).
fn stopped_line(at: &str, card: Option<&str>, via: Option<&str>) -> Value {
    let mut line = json!({"seq": 2, "at": at, "by": "owner", "event": "stopped"});
    if let Some(c) = card {
        line["card"] = json!(c);
    }
    if let Some(v) = via {
        line["via"] = json!(v);
    }
    line
}

/// A stop names the card the owner answered on, and only the dashboard's
/// stop has none: a stop with no card is refused unless the dashboard made
/// it, and the dashboard's is taken with its card empty or left out.
#[test]
fn a_stop_with_no_card_is_refused_unless_the_dashboard_made_it() {
    let ws = Ws::new("stop-card");
    let refused = [
        (Some(""), Some("shell")),
        (None, Some("shell")),
        (Some(""), None),
        (None, None),
        (Some(""), Some("focus_flow")),
        (None, Some("voice")),
    ];
    for (card, via) in refused {
        let run = new_run(&ws.0);
        let at = run.state().unwrap().created_at;
        raw(&run, stopped_line(&at, card, via));
        let st = run.state().unwrap();
        assert!(st.stopped.is_none(), "{card:?} {via:?}: {:?}", st.stopped);
        assert_eq!(st.problems.len(), 1, "{card:?} {via:?}: {:?}", st.problems);
        assert!(
            st.problems[0].ends_with("a stopped event has no card"),
            "{card:?} {via:?}: {:?}",
            st.problems
        );
    }
    for (card, via) in [(Some(""), Some("dashboard")), (None, Some("dashboard"))] {
        let run = new_run(&ws.0);
        let at = run.state().unwrap().created_at;
        raw(&run, stopped_line(&at, card, via));
        let st = run.state().unwrap();
        assert!(st.problems.is_empty(), "{card:?}: {:?}", st.problems);
        let s = st
            .stopped
            .as_ref()
            .expect("the dashboard's stop was not taken");
        assert_eq!(
            (s.card.as_str(), s.via.as_deref(), s.by.as_str()),
            ("", Some("dashboard"), "owner")
        );
    }
}

/// A run the owner ended says so in each refusal, by its card when it has one:
/// a stop from the dashboard names none, so its refusals read as no card does.
#[test]
fn a_refusal_for_an_ended_run_names_the_card_only_when_there_is_one() {
    let ws = Ws::new("ended-refusal");
    let run = new_run(&ws.0);
    let at = run.state().unwrap().created_at;
    raw(&run, stopped_line(&at, Some(""), Some("dashboard")));
    refused_by(
        &run,
        "steward",
        started("intake"),
        "the owner ended the run: no step starts",
    );

    let run = new_run(&ws.0);
    let at = run.state().unwrap().created_at;
    raw(&run, stopped_line(&at, Some("D-1"), Some("shell")));
    refused_by(
        &run,
        "steward",
        started("intake"),
        "the owner ended the run on card D-1: no step starts",
    );
}

/// A writer, as its own process: appends `CEL_RUN_TEST_COUNT` costs to the
/// run named in its environment. Does nothing unless the test below runs it.
#[test]
fn writer_process() {
    let Ok(ws) = std::env::var("CEL_RUN_TEST_WS") else {
        return;
    };
    let id = std::env::var("CEL_RUN_TEST_ID").unwrap();
    let me = std::env::var("CEL_RUN_TEST_WRITER").unwrap();
    let count: usize = std::env::var("CEL_RUN_TEST_COUNT")
        .unwrap()
        .parse()
        .unwrap();
    let run = Run::open(Path::new(&ws), "widget", &id).unwrap();
    // long notes, so a line written in pieces would show
    let pad = me.repeat(PAD);
    for i in 0..count {
        run.append(
            &me,
            &Event::Cost {
                step: None,
                usd: 1.0,
                note: Some(format!("{me} {i} {pad}")),
            },
        )
        .unwrap();
    }
}

#[test]
fn two_writers_on_one_run_never_interleave_a_write() {
    const WRITERS: usize = 6;
    const EACH: usize = 40;
    let ws = Ws::new("writers");
    let run = new_run(&ws.0);
    let exe = std::env::current_exe().unwrap();
    let children: Vec<_> = (0..WRITERS)
        .map(|w| {
            Command::new(&exe)
                .args([
                    "--exact",
                    "writer_process",
                    "--nocapture",
                    "--test-threads",
                    "1",
                ])
                .env("CEL_RUN_TEST_WS", &ws.0)
                .env("CEL_RUN_TEST_ID", run.id())
                .env("CEL_RUN_TEST_WRITER", format!("w{w}"))
                .env("CEL_RUN_TEST_COUNT", EACH.to_string())
                .stdout(Stdio::null())
                .spawn()
                .unwrap()
        })
        .collect();
    for mut c in children {
        assert!(c.wait().unwrap().success(), "a writer failed");
    }

    let log = std::fs::read_to_string(run.events_path()).unwrap();
    let lines: Vec<Value> = log
        .lines()
        .map(|l| serde_json::from_str(l).expect("every line is one whole event"))
        .collect();
    assert_eq!(lines.len(), 1 + WRITERS * EACH);
    // every writer read the log and appended under the one lock: the seqs
    // run 1, 2, 3 ... in file order, none taken twice, none skipped
    for (n, l) in lines.iter().enumerate() {
        assert_eq!(l["seq"], n as u64 + 1, "line {}", n + 1);
    }
    // and each writer's own events are in its own order
    for w in 0..WRITERS {
        let me = format!("w{w}");
        let mine: Vec<usize> = lines
            .iter()
            .filter(|l| l["by"] == me.as_str())
            .map(|l| {
                let note = l["note"].as_str().unwrap();
                assert!(note.ends_with(&me.repeat(PAD)), "a note was cut");
                note.split(' ').nth(1).unwrap().parse().unwrap()
            })
            .collect();
        assert_eq!(mine, (0..EACH).collect::<Vec<_>>());
    }
    let st = run.state().unwrap();
    assert!(st.problems.is_empty(), "{:?}", st.problems);
    assert_eq!(st.cost_usd(), (WRITERS * EACH) as f64);
}

#[test]
fn each_run_has_its_own_lock() {
    let ws = Ws::new("locks");
    let a = new_run(&ws.0);
    let b = new_run(&ws.0);
    // another writer holds a's lock
    let held = std::fs::OpenOptions::new()
        .append(true)
        .open(a.events_path())
        .unwrap();
    held.lock().unwrap();

    let (tx, rx) = mpsc::channel();
    let a2 = a.clone();
    let waiter = std::thread::spawn(move || {
        let r = a2.append("steward", &started("intake"));
        tx.send(()).unwrap();
        r
    });
    // b's writer does not wait for a's
    b.append("steward", &started("intake")).unwrap();
    assert!(
        rx.recv_timeout(Duration::from_millis(300)).is_err(),
        "a's writer did not wait for a's lock"
    );
    drop(held);
    rx.recv_timeout(Duration::from_secs(10)).unwrap();
    waiter.join().unwrap().unwrap();
    assert_eq!(a.state().unwrap().steps[0].status, StepStatus::Running);
    assert!(a.events_path().ends_with(EVENTS));
}

/// review (shared:reviewer) > land, from a PR at a head given as input.
fn shared_pipeline() -> Value {
    json!({
        "pipeline": "widget",
        "version": 1,
        "start": ["owner"],
        "input": {"pr": "pr", "head": "sha"},
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "shared:reviewer",
             "takes": {"pr": "pr", "head": "sha"}, "returns": {"verdict": "approved|changes"}},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}", "takes": {"pr": "pr"}}
        ]
    })
}

fn queued(step: &str, agent: &str) -> Event {
    Event::Queued {
        step: step.into(),
        agent: agent.into(),
        inbox: "widget-pr-7-review".into(),
    }
}

// STEP_QUEUED (docs/pipelines.md "The log"): a step a shared agent owns is
// queued for its agent's job by the run engine alone, at the step the run is
// at, once, and before that step starts; the run then says it is queued, and
// the time it waits is not active time - its step's time counts from its
// start.
#[test]
fn a_shared_step_is_queued_by_the_engine_alone_once_before_it_starts_and_queue_time_is_not_active()
{
    let ws = Ws::new("queued");
    let run = Run::create(
        &ws.0,
        &shared_pipeline(),
        "owner",
        obj(json!({"pr": "widget#7", "head": HEAD1})),
        "owner",
    )
    .unwrap();
    refused_by(
        &run,
        "widget-orch",
        queued("review", "shared:reviewer"),
        "by the run engine (steward) alone, not widget-orch",
    );
    refused_by(
        &run,
        "steward",
        queued("land", "shared:reviewer"),
        "the run is at review, not land",
    );
    refused_by(
        &run,
        "steward",
        queued("review", "shared:qa"),
        "review is owned by shared:reviewer, not shared:qa",
    );
    let t = cel_format::time::epoch_secs();
    run.append_at("steward", t, &queued("review", "shared:reviewer"))
        .unwrap();
    let st = run.state().unwrap();
    let s = &st.steps[0];
    assert_eq!(
        (s.state_word(), s.status, s.rounds),
        ("queued", StepStatus::Pending, 0)
    );
    assert_eq!(s.queued.as_ref().unwrap().agent, "shared:reviewer");
    assert_eq!(st.to_json()["steps"][0]["state"], "queued");
    refused_by(
        &run,
        "steward",
        queued("review", "shared:reviewer"),
        "review is queued for shared:reviewer already",
    );
    // it waits ten minutes, starts, and hands over a minute later
    run.append_at("steward", t + 600, &started("review"))
        .unwrap();
    refused_by(
        &run,
        "steward",
        queued("review", "shared:reviewer"),
        "review is running (round 1)",
    );
    run.append_at(
        "widget-pr-7-review",
        t + 660,
        &returned("review", json!({"verdict": "approved"})),
    )
    .unwrap();
    let st = run.state().unwrap();
    let s = &st.steps[0];
    assert_eq!((s.state_word(), s.active_secs), ("returned", 60));
    assert!(s.queued.is_none());
}
