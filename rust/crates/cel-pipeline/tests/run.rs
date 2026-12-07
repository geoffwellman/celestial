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
    Event::Started { step: step.into() }
}

fn returned(step: &str, h: Value) -> Event {
    Event::Returned {
        step: step.into(),
        handover: obj(h),
    }
}

fn moved(to: &str, rule: Option<usize>) -> Event {
    Event::Moved {
        to: to.into(),
        rule,
        reason: None,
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
    run.append("steward", &moved("done", None)).unwrap();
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
fn a_line_torn_by_a_crash_is_left_out_and_the_next_append_starts_whole() {
    let ws = Ws::new("torn");
    let run = new_run(&ws.0);
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(run.events_path())
        .unwrap();
    std::io::Write::write_all(&mut f, br#"{"seq":2,"at":"2026-12-0"#).unwrap();
    // a line still being written is not a problem yet
    assert!(run.state().unwrap().problems.is_empty());
    run.append("steward", &started("intake")).unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.steps[0].status, StepStatus::Running);
    assert_eq!(st.problems.len(), 1, "{:?}", st.problems);
    assert!(st.problems[0].starts_with("line 2: not JSON"));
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
