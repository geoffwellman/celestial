//! Running steps (docs/pipelines.md "Running steps"), through the run
//! engine's tick on a fixed clock, with a fake `cel decide` and fake hands
//! (no agent, command or sandbox is started): each step kind runs - an
//! agent's, a script's, a decision's - and hands over its fields, checked
//! against what it declares; one missing fails the step naming it; a run a
//! failed step or a rule sends to ask or park gets one card, and only a
//! person's answer moves it; a sandbox step is started with no host key,
//! a script with only its declared environment; and a step that spends is
//! capped at what the run has left, its spend parking the run.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use cel_pipeline::engine::{tick, Answer, CardAsk, Cards};
use cel_pipeline::steps::{handover_key, lane, round_dir, Hands, Launch, Place, Spawn, Spent};
use cel_pipeline::{Event, Position, Run, StepStatus};
use serde_json::{json, Map, Value};

struct Ws(PathBuf);

impl Ws {
    fn new(name: &str) -> Ws {
        let d = std::env::temp_dir().join(format!("cel-steps-{}-{name}", std::process::id()));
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

/// `cel decide`, faked. `log`, when set, is the run whose log is checked
/// at each filing: a waiting run's card is filed only once its move there
/// is written.
#[derive(Default)]
struct Decide {
    asked: Vec<(String, CardAsk)>,
    answers: HashMap<String, Answer>,
    told: Vec<(String, String)>,
    log: Option<PathBuf>,
}

impl Decide {
    fn answer_last(&mut self, a: Answer) {
        let id = self.asked.last().unwrap().0.clone();
        self.answers.insert(id, a);
    }
}

impl Cards for Decide {
    fn ask(&mut self, c: &CardAsk) -> Result<String, String> {
        if let Some(log) = &self.log {
            let text = std::fs::read_to_string(log).unwrap();
            let last: Value = serde_json::from_str(text.lines().last().unwrap()).unwrap();
            assert!(
                last["event"] == "moved" && matches!(last["to"].as_str(), Some("ask" | "park")),
                "a card was filed before the run's move to wait was written: {last}"
            );
        }
        let id = format!("card-{}", self.asked.len() + 1);
        self.asked.push((id.clone(), c.clone()));
        Ok(id)
    }
    fn answer(&mut self, id: &str) -> Result<Answer, String> {
        Ok(self.answers.get(id).cloned().unwrap_or(Answer::Open))
    }
    fn tell(&mut self, to: &str, text: &str) -> Result<(), String> {
        self.told.push((to.into(), text.into()));
        Ok(())
    }
}

fn by_hand(a: &str) -> Answer {
    Answer::Chose {
        answer: a.into(),
        via: Some("shell".into()),
    }
}

/// The steward's hands, faked: what is started and mailed is recorded;
/// handovers, a PR's files and sandboxes' spend are what the test says.
#[derive(Default)]
struct Fake {
    launched: Vec<Launch>,
    mailed: Vec<(String, String)>,
    spawned: Vec<Spawn>,
    /// (fp, from, text)
    handovers: Vec<(String, String, String)>,
    touches: Option<(String, String)>,
    spent: HashMap<String, f64>,
}

impl Hands for Fake {
    fn launch(&mut self, l: &Launch) -> Result<(), String> {
        self.launched.push(l.clone());
        Ok(())
    }
    fn mail(&mut self, to: &str, text: &str) -> Result<(), String> {
        self.mailed.push((to.into(), text.into()));
        Ok(())
    }
    fn handover(&mut self, fp: &str, from: &str) -> Result<Option<String>, String> {
        Ok(self
            .handovers
            .iter()
            .find(|(f, by, _)| f == fp && by == from)
            .map(|(_, _, t)| t.clone()))
    }
    fn spawn(&mut self, s: &Spawn) -> Result<(), String> {
        std::fs::create_dir_all(&s.dir).unwrap();
        self.spawned.push(s.clone());
        Ok(())
    }
    fn touches(
        &mut self,
        _pr: &str,
        _globs: &[String],
    ) -> Result<Option<(String, String)>, String> {
        Ok(self.touches.clone())
    }
    fn spent(&mut self, s: &Spent) -> Result<f64, String> {
        let k = match s {
            Spent::Owner(o) => o,
            Spent::Id(i) => i,
        };
        Ok(self.spent.get(k).copied().unwrap_or(0.0))
    }
}

/// A command that ended: its exit code, and what it wrote to
/// `$CEL_HANDOVER` (none when `None`).
fn exits(s: &Spawn, code: i32, out: Option<Value>) {
    if let Some(o) = out {
        std::fs::write(s.dir.join("out.json"), o.to_string()).unwrap();
    }
    std::fs::write(s.dir.join("exit"), format!("{code}\n")).unwrap();
}

fn pass(ws: &Path, cards: &mut Decide, hands: &mut Fake, now: i64) -> Vec<String> {
    let r = tick(ws, Some("widget"), cards, hands, &mut || now, 20).unwrap();
    r.runs
        .into_iter()
        .flat_map(|(_, _, d)| d.unwrap_or_else(|e| panic!("{e}")))
        .collect()
}

fn lines(run: &Run) -> Vec<Value> {
    std::fs::read_to_string(run.events_path())
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect()
}

/// intake (the product agent) > implement (a one-time agent) > check (a
/// script) > approve (the owner) > land (a script).
fn kinds() -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "intake", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"}, "returns": {"task": "text"}},
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "profile": "opus",
             "env": {"JOBS": "4"},
             "takes": {"task": "text"}, "returns": {"pr": "pr", "head": "sha"}},
            {"id": "check", "kind": "script", "run": "make check PR={pr} TASK={task}",
             "env": {"CI": "1"}, "unmatched": "park",
             "takes": {"pr": "pr", "task": "text"}, "returns": {"report": "text"}},
            {"id": "approve", "kind": "decision", "decision": "owner", "takes": {"report": "text"},
             "card": {"choice": "Ship the widget?", "recommend": "ship",
                      "options": [{"name": "ship", "effect": "The run goes on to land."},
                                  {"name": "hold", "effect": "The run is parked with widget-orch."}]},
             "next": [{"if": "answer=hold", "to": "park"}]},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}",
             "takes": {"pr": "pr"}, "returns": {"merged_sha": "sha"}}
        ]
    })
}

fn new_run(ws: &Path, p: &Value, request: &str) -> Run {
    Run::create(ws, p, "owner", obj(json!({"request": request})), "owner").unwrap()
}

fn key(run: &Run, step: &str, round: u32) -> String {
    handover_key("widget", run.id(), step, round)
}

#[test]
fn each_step_kind_runs_through_the_tick_and_hands_over_its_fields() {
    let ws = Ws::new("kinds");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &kinds(), "Add a widget");

    // intake, the product agent's: its task is mailed to it, with how to hand over
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did,
        ["started intake (round 1): mailed its task to widget-orch"]
    );
    let (to, task) = &hands.mailed[0];
    assert_eq!(to, "widget-orch");
    assert!(task.contains(r#"{"request":"Add a widget"}"#), "{task}");
    assert!(
        task.contains(&format!(
            "cel inbox send widget-orch --fp {}",
            key(&run, "intake", 1)
        )),
        "{task}"
    );
    let input: Value = serde_json::from_str(
        &std::fs::read_to_string(round_dir(&run, "intake", 1).join("in.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(input["takes"], json!({"request": "Add a widget"}));
    assert_eq!(input["returns"], json!({"task": "text"}));
    // nothing handed over yet: it waits, and a second pass does nothing
    assert!(pass(&ws.0, &mut cards, &mut hands, now).is_empty());

    // it hands over: returned, the run moves on and implement starts - a
    // one-time agent, a lane of the product's agent, mailed its task
    hands.handovers.push((
        key(&run, "intake", 1),
        "widget-orch".into(),
        r#"{"task": "Make it blue"}"#.into(),
    ));
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    let agent = format!("widget-{}", lane(run.id(), "implement", 1));
    assert_eq!(
        did,
        [
            "intake returned its fields".to_string(),
            "moved intake > implement, the next step in the file".into(),
            format!("started implement (round 1): its agent {agent}, mailed its task"),
        ]
    );
    assert_eq!(
        hands.launched,
        [Launch {
            product: "widget".into(),
            lane: lane(run.id(), "implement", 1),
            agent: agent.clone(),
            profile: Some("opus".into()),
            sandbox: None,
        }]
    );
    let (to, task) = hands.mailed.last().unwrap();
    assert_eq!(to, &agent);
    assert!(
        task.contains("head (sha), pr (pr)") && task.contains("JOBS=4"),
        "{task}"
    );
    // a handover from anyone but its agent is not its handover
    hands.handovers.push((
        key(&run, "implement", 1),
        "widget-orch".into(),
        r#"{"pr": "widget#1", "head": "abc1234"}"#.into(),
    ));
    assert!(pass(&ws.0, &mut cards, &mut hands, now).is_empty());

    // the script: its command, each field quoted, with exactly its environment
    hands.handovers.push((
        key(&run, "implement", 1),
        agent.clone(),
        r#"{"pr": "widget#7", "head": "9b7d3e0"}"#.into(),
    ));
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did.last().unwrap(),
        "started check (round 1): its command runs"
    );
    let s = hands.spawned[0].clone();
    assert_eq!(s.cmd, "make check PR='widget#7' TASK='Make it blue'");
    let Place::Host { env } = &s.place else {
        panic!("{:?}", s.place)
    };
    let names: Vec<&str> = env.iter().map(|(k, _)| k.as_str()).collect();
    assert_eq!(names, ["PATH", "HOME", "CEL_HANDOVER", "CI"]);
    assert_eq!(env[2].1, s.dir.join("out.json").display().to_string());
    assert!(
        pass(&ws.0, &mut cards, &mut hands, now).is_empty(),
        "a running command"
    );

    // it ends: its fields are taken in, and the owner's decision files its card
    exits(&s, 0, Some(json!({"report": "all green"})));
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert!(
        did.contains(&"check returned its fields".to_string()),
        "{did:?}"
    );
    assert_eq!(cards.asked.len(), 1);
    let c = &cards.asked[0].1;
    assert_eq!(
        (c.choice.as_str(), c.recommend.as_deref(), c.asker.as_str()),
        ("Ship the widget?", Some("ship"), "widget-orch")
    );
    assert_eq!(
        c.options
            .iter()
            .map(|(n, _)| n.as_str())
            .collect::<Vec<_>>(),
        ["ship", "hold"]
    );
    assert!(c.happened.contains("report: all green"), "{c:?}");
    assert_eq!(run.state().unwrap().card.as_deref(), Some("card-1"));
    assert!(
        pass(&ws.0, &mut cards, &mut hands, now).is_empty(),
        "an open card"
    );

    // a person answers: that is what it returns, written as the owner's
    cards.answer_last(by_hand("Ship"));
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did[0],
        "the owner answered card card-1 \"ship\": approve returned it"
    );
    let st = run.state().unwrap();
    assert_eq!(st.steps[3].handover, Some(obj(json!({"answer": "ship"}))));
    let ret = lines(&run)
        .into_iter()
        .find(|l| l["event"] == "step_returned" && l["step"] == "approve")
        .unwrap();
    assert_eq!(ret["by"], "owner");

    // land runs and hands over: the run is done
    let s = hands.spawned[1].clone();
    assert_eq!(s.cmd, "cel pr land 'widget#7'");
    exits(&s, 0, Some(json!({"merged_sha": "deadbeef"})));
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did,
        [
            "land returned its fields",
            "moved land > done, the next step in the file"
        ]
    );
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Done);
    assert!(
        st.steps.iter().all(|s| s.status == StepStatus::Returned),
        "{:?}",
        st.steps
    );
}

#[test]
fn a_step_missing_a_declared_field_fails_naming_it() {
    let ws = Ws::new("missing");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &kinds(), "Add a widget");
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.handovers.push((
        key(&run, "intake", 1),
        "widget-orch".into(),
        r#"{"task": "x"}"#.into(),
    ));
    pass(&ws.0, &mut cards, &mut hands, now);

    // an agent's handover with a field missing, and one of the wrong type
    let agent = format!("widget-{}", lane(run.id(), "implement", 1));
    hands
        .handovers
        .push((key(&run, "implement", 1), agent, r#"{"pr": 7}"#.into()));
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    let failed = lines(&run)
        .into_iter()
        .find(|l| l["event"] == "step_failed")
        .unwrap();
    let reason = failed["reason"].as_str().unwrap();
    assert!(
        reason.contains("implement returns head (sha), and it is missing"),
        "{reason}"
    );
    assert!(reason.contains("implement returns pr as a pr"), "{reason}");
    assert!(
        did[0].starts_with("implement failed: its handover does not fit"),
        "{did:?}"
    );
    // not handed over: the run does not move on to check, it goes to the
    // step's unmatched (park, by default) and waits on one card
    let st = run.state().unwrap();
    assert_eq!(st.at, Position::Park);
    assert_eq!(st.steps[2].status, StepStatus::Pending);
    assert!(hands.spawned.is_empty(), "check started without its fields");
    assert_eq!(cards.asked.len(), 1);
    assert!(cards.asked[0]
        .1
        .happened
        .contains("implement returns head (sha), and it is missing"));

    // a script whose command wrote no field it returns fails the same way
    let ws2 = Ws::new("missing-script");
    let (mut cards, mut hands) = (Decide::default(), Fake::default());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [{"id": "land", "kind": "script", "run": "cel pr land x",
                   "returns": {"merged_sha": "sha"}}]
    });
    let run = new_run(&ws2.0, &p, "x");
    pass(&ws2.0, &mut cards, &mut hands, now);
    exits(&hands.spawned[0], 0, None);
    let did = pass(&ws2.0, &mut cards, &mut hands, now);
    assert_eq!(
        did[0],
        "land failed: its handover does not fit: land returns merged_sha (sha), and it is missing"
    );
    assert_eq!(run.state().unwrap().at, Position::Park);
}

/// A run whose script `check` exits 3: it fails, and goes to park.
fn failed_check(ws: &Path, cards: &mut Decide, hands: &mut Fake, now: i64) -> Run {
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "check", "kind": "script", "run": "make check", "returns": {"report": "text"}},
            {"id": "land", "kind": "script", "run": "cel pr land x"}
        ]
    });
    let run = new_run(ws, &p, "x");
    pass(ws, cards, hands, now);
    let s = hands.spawned[0].clone();
    std::fs::write(s.dir.join("stderr"), "compiling\nboom: the widget is red\n").unwrap();
    exits(&s, 3, None);
    cards.log = Some(run.events_path());
    run
}

#[test]
fn a_run_a_failed_step_parks_gets_one_card_and_only_a_persons_answer_moves_it() {
    let ws = Ws::new("park");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = failed_check(&ws.0, &mut cards, &mut hands, now);
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did,
        [
            "check failed: its command exited 3: boom: the widget is red",
            "moved check > park: check failed, and goes to its unmatched",
            "filed card card-1 for its wait at park",
            "told widget-orch it is parked with it",
        ]
    );
    // one plain-English card: what happened, the choice, each option's
    // effect, what happens if nobody answers, a group key
    let c = &cards.asked[0].1;
    assert_eq!(c.asker, "widget-orch");
    assert!(
        c.happened
            .contains("its step check failed: its command exited 3: boom: the widget is red"),
        "{c:?}"
    );
    assert!(
        c.happened
            .contains("parked with widget's agent (widget-orch)"),
        "{c:?}"
    );
    assert_eq!(
        c.choice,
        format!(
            "Let widget run {} go on to land, run check again, or stop it here?",
            run.id()
        )
    );
    assert_eq!(
        c.options
            .iter()
            .map(|(n, _)| n.as_str())
            .collect::<Vec<_>>(),
        ["go on", "retry", "stop"]
    );
    assert!(c.options.iter().all(|(_, e)| e.len() > 30), "{c:?}");
    assert!(c.if_ignored.contains("stays parked"), "{c:?}");
    assert_eq!(c.group_key, "widget-run-parks");
    assert!(c.context().contains("retry: check runs again"));
    assert_eq!(cards.told.len(), 1);
    assert!(cards.told[0].1.contains("is parked with you"));

    // waiting: the next passes file nothing, start nothing, write nothing
    let n = lines(&run).len();
    for _ in 0..3 {
        assert!(pass(&ws.0, &mut cards, &mut hands, now).is_empty());
    }
    assert_eq!(
        (lines(&run).len(), cards.asked.len(), hands.spawned.len()),
        (n, 1, 1)
    );

    // an answer relayed by core is no answer: a new card says a person must
    cards.answer_last(Answer::Chose {
        answer: "retry".into(),
        via: Some("core".into()),
    });
    cards.log = None;
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(did, ["filed card card-2 for its wait at park"]);
    assert!(cards.asked[1]
        .1
        .happened
        .starts_with("Card card-1 was answered via core, not by a person"));
    assert_eq!(run.state().unwrap().at, Position::Park);
    assert_eq!(cards.told.len(), 1, "the agent is told once");

    // a person's: his decision, the move, and the step runs again
    cards.answer_last(by_hand("retry"));
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did[0],
        "the owner answered card card-2 \"retry\": moved park > check"
    );
    assert!(did[1].starts_with("started check (round 2)"), "{did:?}");
    let decided = lines(&run)
        .into_iter()
        .find(|l| l["event"] == "decided")
        .unwrap();
    assert_eq!(
        (
            decided["by"].as_str(),
            decided["card"].as_str(),
            decided["via"].as_str()
        ),
        (Some("owner"), Some("card-2"), Some("shell"))
    );
    assert_eq!(hands.spawned.len(), 2);
}

#[test]
fn a_run_a_rule_sends_to_ask_gets_the_steps_card() {
    let ws = Ws::new("rule");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "review", "kind": "script", "run": "review", "returns": {"scope_drift": "none|scope"},
             "next": [{"if": "scope_drift!=none", "to": "ask"}],
             "card": {"choice": "The change drifted from its handover - go on, review again, or stop?",
                      "group_key": "widget-scope-drift", "urgent": true}},
            {"id": "land", "kind": "script", "run": "cel pr land x"}
        ]
    });
    let run = new_run(&ws.0, &p, "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    exits(&hands.spawned[0], 0, Some(json!({"scope_drift": "scope"})));
    cards.log = Some(run.events_path());
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(did[1], "moved review > ask by next[0] (scope_drift!=none)");
    assert_eq!(did[2], "filed card card-1 for its wait at ask");
    let c = &cards.asked[0].1;
    assert_eq!(
        c.choice,
        "The change drifted from its handover - go on, review again, or stop?"
    );
    assert_eq!(
        (c.group_key.as_str(), c.urgent),
        ("widget-scope-drift", true)
    );
    assert!(
        c.happened.contains(
            "review returned, and its rule next[0] (scope_drift!=none) sends the run to ask"
        ),
        "{c:?}"
    );
    assert!(cards.told.is_empty(), "nobody to tell at ask");
    // go on: on to land, the step after review
    cards.answer_last(by_hand("go on"));
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did[0],
        "the owner answered card card-1 \"go on\": moved ask > land"
    );
    assert_eq!(hands.spawned.len(), 2);
    assert_eq!(run.state().unwrap().at, Position::Step(1));
}

#[test]
fn the_owner_decision_takes_only_a_persons_answer_that_is_one_of_its_options() {
    let ws = Ws::new("owner");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "approve", "kind": "decision", "decision": "owner",
             "card": {"choice": "Ship it?", "options": [{"name": "ship", "effect": "It ships."},
                                                       {"name": "hold", "effect": "It waits."}]}}
        ]
    });
    let run = new_run(&ws.0, &p, "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    cards.answer_last(Answer::Chose {
        answer: "ship".into(),
        via: Some("core".into()),
    });
    pass(&ws.0, &mut cards, &mut hands, now);
    cards.answer_last(by_hand("maybe"));
    pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(cards.asked.len(), 3);
    assert!(cards.asked[1].1.happened.contains("not by a person"));
    assert!(cards.asked[2]
        .1
        .happened
        .contains("\"maybe\", is not one of its options (ship, hold)"));
    assert_eq!(run.state().unwrap().steps[0].status, StepStatus::Running);
    // only the run engine writes its answer, as the owner
    let ans = Event::Returned {
        step: "approve".into(),
        handover: obj(json!({"answer": "ship"})),
    };
    assert!(run.append_at("owner", now, &ans).is_err());
    cards.answer_last(by_hand("hold"));
    pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(run.state().unwrap().at, Position::Done);
}

#[test]
fn a_sandbox_step_gets_no_host_key_and_a_script_only_its_declared_environment() {
    let ws = Ws::new("sandbox");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "profile": "opus",
             "runs_on": {"sandbox": "daytona"}, "env": {"CARGO_BUILD_JOBS": "4"},
             "takes": {"request": "text"}, "returns": {"head": "sha"}},
            {"id": "test", "kind": "script", "run": "cargo test", "budget_usd": 1.5,
             "runs_on": {"sandbox": "daytona"}, "env": {"RUST_LOG": "info"}}
        ]
    });
    let run = new_run(&ws.0, &p, "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    // the agent starts in its sandbox through the launcher, which keeps
    // every host key out and gives it a capped model token for its profile
    let l = &hands.launched[0];
    assert_eq!(
        (l.sandbox.as_deref(), l.profile.as_deref()),
        (Some("daytona"), Some("opus"))
    );
    let agent = l.agent.clone();
    hands.handovers.push((
        key(&run, "implement", 1),
        agent,
        r#"{"head": "9b7d3e0"}"#.into(),
    ));
    pass(&ws.0, &mut cards, &mut hands, now);
    // a sandbox script: run in its sandbox with only its own environment,
    // on the run's latest head, capped at its budget
    let s = &hands.spawned[0];
    assert_eq!(
        s.place,
        Place::Sandbox {
            provider: "daytona".into(),
            max_usd: 1.5,
            git_ref: Some("9b7d3e0".into()),
            env: vec![("RUST_LOG".into(), "info".into())],
        }
    );
}

#[test]
fn a_step_that_spends_is_capped_at_what_the_run_has_left_and_its_spend_parks_the_run() {
    let ws = Ws::new("spend");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "test", "kind": "script", "run": "cargo test", "budget_usd": 2,
             "runs_on": {"sandbox": "daytona"}},
            {"id": "land", "kind": "script", "run": "cel pr land x"}
        ]
    });
    let run = new_run(&ws.0, &p, "x");
    // USD 4.50 spent already: the sandbox is capped at the 0.50 left, not its 2
    run.append_at(
        "steward",
        now,
        &Event::Cost {
            step: None,
            usd: 4.5,
            note: None,
        },
    )
    .unwrap();
    pass(&ws.0, &mut cards, &mut hands, now);
    let s = hands.spawned[0].clone();
    assert!(
        matches!(s.place, Place::Sandbox { max_usd, .. } if (max_usd - 0.5).abs() < 1e-9),
        "{:?}",
        s.place
    );
    // it ends, having spent USD 0.70: that is the step's cost, and the run,
    // past its budget, parks before land starts
    std::fs::write(
        s.dir.join("stdout"),
        json!({"id": "sbx-1", "exit": 0, "files": []}).to_string(),
    )
    .unwrap();
    std::fs::write(s.dir.join("exit"), "0\n").unwrap();
    hands.spent.insert("sbx-1".into(), 0.7);
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    let st = run.state().unwrap();
    assert!((st.steps[0].cost_usd - 0.7).abs() < 1e-9, "{did:?}");
    assert_eq!(st.at, Position::Ask);
    assert_eq!(
        st.parked.map(|p| st.limit_key(p.limit)),
        Some("limits.budget_usd".into())
    );
    assert_eq!(hands.spawned.len(), 1, "land started past the budget");
    assert_eq!(cards.asked[0].1.group_key, "widget-run-limits");
}

#[test]
fn the_checkpoint_step_returns_its_call_and_a_when_step_untouched_is_skipped() {
    let ws = Ws::new("checkpoint");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "input": {"pr": "pr"},
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "qa", "kind": "script", "run": "qa", "when": {"paths": ["tools/dash/**"]}},
            {"id": "checkpoint", "kind": "decision", "decision": "checkpoint", "takes": {"pr": "pr"}}
        ]
    });
    let run = Run::create(&ws.0, &p, "owner", obj(json!({"pr": "widget#7"})), "owner").unwrap();
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did[0],
        "skipped qa: the change (widget#7) touches no path under tools/dash/**"
    );
    let s = hands.spawned[0].clone();
    assert_eq!(
        (s.cmd.as_str(), &s.place),
        (
            "\"$CEL_ROOT/bin/cel\" checkpoint record 'widget#7' --json",
            &Place::Cel
        )
    );
    let call = json!({"call": "ask", "score": 42, "floors": [{"floor": "ask", "case": "M3", "title": "money moves"}],
                      "process": [], "points": [{"points": 15, "signal": "size", "detail": "large"}]});
    std::fs::write(s.dir.join("stdout"), format!("{call}\n")).unwrap();
    std::fs::write(s.dir.join("exit"), "0\n").unwrap();
    pass(&ws.0, &mut cards, &mut hands, now);
    let st = run.state().unwrap();
    assert_eq!(
        st.steps[1].handover,
        Some(obj(
            json!({"call": "ask", "score": 42, "reasons": ["floor ask M3 - money moves", "+15 size - large"]})
        ))
    );
    assert_eq!(st.at, Position::Done, "a record-only call moves nothing");
}
