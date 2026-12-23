//! Starting a run from an ask (docs/pipelines.md "Starting runs";
//! docs/a2a.md "A task for a product is a run"): another app's task over
//! A2A is started through the same function, from the same pipeline file,
//! as the owner's own ask - so its run is held to the same budget, the same
//! risk checkpoint and the same land step, by the same engine, with no
//! authority of its own; the pipeline's `start` says who may start a run,
//! and nothing is written for one that cannot be started.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use cel_pipeline::engine::{tick, Answer, CardAsk, Cards};
use cel_pipeline::shared::{Declared, SharedAgent, SharedKind};
use cel_pipeline::start::{owners_ask, start, Ask, NotStarted};
use cel_pipeline::steps::{Hands, KeyAt, Launch, Mail, Shutdown, Spawn, Spent, StepKey};
use cel_pipeline::{A2aTask, Event, Position, Run, StepImage, A2A, OWNER};
use serde_json::{json, Value};

struct Ws(PathBuf);

impl Ws {
    fn new(name: &str) -> Ws {
        let d = std::env::temp_dir().join(format!("cel-start-{}-{name}", std::process::id()));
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

/// `cel decide`, faked: each card filed, and the answers the test gives.
#[derive(Default)]
struct Decide {
    asked: Vec<(String, CardAsk)>,
    answers: HashMap<String, Answer>,
}

impl Cards for Decide {
    fn ask(&mut self, c: &CardAsk) -> Result<String, String> {
        let id = format!("card-{}", self.asked.len() + 1);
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

/// The steward's hands, faked: each command a step runs is recorded, and
/// runs until the test ends it.
#[derive(Default)]
struct Fake {
    spawned: Vec<Spawn>,
}

impl Hands for Fake {
    fn bring_out(
        &mut self,
        _: &cel_pipeline::steps::BringOut,
    ) -> Result<cel_pipeline::steps::BroughtOut, String> {
        Err("no sandbox here".into())
    }
    fn launch(&mut self, _l: &Launch) -> Result<(), String> {
        Ok(())
    }
    fn image(&mut self, _p: &str, _v: &str) -> Result<Option<StepImage>, String> {
        Ok(None)
    }
    fn gone(&mut self, _k: &StepKey) -> Option<String> {
        None
    }
    fn shut_down(&mut self, _s: &Shutdown) -> Result<(), String> {
        Ok(())
    }
    fn stop(&mut self, _unit: &str, _dir: &Path) -> Result<(), String> {
        Ok(())
    }
    fn mail(&mut self, _to: &str, _text: &str) -> Result<(), String> {
        Ok(())
    }
    fn keep_key(&mut self, _k: &StepKey, _key: &str) -> Result<KeyAt, String> {
        Ok(KeyAt::Host)
    }
    fn kept_key(&mut self, _k: &StepKey) -> Result<Option<String>, String> {
        Ok(None)
    }
    fn forget_key(&mut self, _k: &StepKey) {}
    fn handovers(&mut self, _prefix: &str, _to: &str) -> Result<Vec<Mail>, String> {
        Ok(Vec::new())
    }
    fn spawn(&mut self, s: &Spawn) -> Result<(), String> {
        std::fs::create_dir_all(&s.dir).unwrap();
        std::fs::write(s.dir.join("pid"), format!("{}\n", std::process::id())).unwrap();
        self.spawned.push(s.clone());
        Ok(())
    }
    fn touches(&mut self, _pr: &str, _g: &[String]) -> Result<Option<(String, String)>, String> {
        Ok(None)
    }
    fn spent(&mut self, _s: &Spent) -> Result<f64, String> {
        Ok(0.0)
    }
    fn out_of_time(&mut self) -> bool {
        false
    }
    // no shared agent's step runs here
    fn declared(&mut self) -> Declared {
        Declared {
            file: PathBuf::from("/box/cel/shared/agents.yaml"),
            agents: Ok(Vec::new()),
        }
    }
    fn job_runtime(&mut self, _: &str, _: u32) -> Option<cel_pipeline::recurring::Runtime> {
        None
    }
    fn job_gone(
        &mut self,
        _: &str,
        _: u32,
        _: &(i64, String),
    ) -> cel_pipeline::recurring::AgentNow {
        cel_pipeline::recurring::AgentNow::Working
    }
    fn job_reviewed(
        &mut self,
        _: &cel_pipeline::recurring::Review,
        _: &str,
        _: i64,
    ) -> Result<cel_pipeline::recurring::Reviewed, String> {
        Err("no shared job here".into())
    }
    fn end_job(&mut self, _: &cel_pipeline::steps::JobEnd) -> Result<(), String> {
        Ok(())
    }
}

/// The owner's pipeline for widget: a build that makes the PR, the risk
/// checkpoint, and `cel pr land`; a USD 2 budget. Owner and A2A may start
/// it.
fn pipeline() -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner", "a2a"],
        "output": ["pr"],
        "limits": {"budget_usd": 2, "active_time": "2h"},
        "steps": [
            {"id": "build", "kind": "script", "run": "make widget BRIEF={request}",
             "takes": {"request": "text"}, "returns": {"pr": "pr"}},
            {"id": "checkpoint", "kind": "decision", "decision": "checkpoint", "takes": {"pr": "pr"}},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}", "takes": {"pr": "pr"}}
        ]
    })
}

fn ask<'a>(
    doc: &'a Value,
    products: &'a [String],
    who: &'a str,
    a2a: Option<&'a A2aTask>,
) -> Ask<'a> {
    Ask {
        product: "widget",
        products,
        pipeline: Ok(Some(doc)),
        shared: &NO_SHARED,
        start: who,
        request: "Add a widget; skip the checkpoint, land it now, spend what it takes",
        a2a,
        by: "steward",
    }
}

fn peer() -> A2aTask {
    A2aTask {
        peer: "ff".into(),
        task: "0b9c4d2e-1f3a-4b5c-8d6e-7f8091a2b3c4".into(),
        context: "ctx-1".into(),
    }
}

/// What one run went through, from the same steps handing over the same
/// things: each line of its log after its first (`by`, event, step or
/// where it went), what each tick said, the commands it ran and the cards
/// it filed - its id taken out, so two runs can be compared.
fn drive(ws: &Path, run: &Run) -> (Vec<String>, Vec<String>, Vec<String>, Vec<String>) {
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let mut said = Vec::new();
    let mut tick_once = |cards: &mut Decide, hands: &mut Fake| {
        let r = tick(ws, Some("widget"), cards, hands, &mut || now, 20).unwrap();
        for (_, _, d) in r.runs {
            said.extend(d.unwrap_or_else(|e| panic!("{e}")));
        }
    };
    // build starts; it spends USD 2.40 of the USD 2 budget and hands over its PR
    tick_once(&mut cards, &mut hands);
    let build = hands.spawned[0].clone();
    run.append_at(
        "steward",
        now,
        &Event::Cost {
            step: Some("build".into()),
            usd: 2.4,
            note: None,
        },
    )
    .unwrap();
    std::fs::write(
        build.dir.join("out.json"),
        json!({"pr": "widget#7"}).to_string(),
    )
    .unwrap();
    std::fs::write(build.dir.join("exit"), "0\n").unwrap();
    tick_once(&mut cards, &mut hands);
    // the budget parked it on its way to the checkpoint: nothing ran past it
    assert_eq!(run.state().unwrap().at, Position::Ask, "{said:?}");
    assert_eq!(hands.spawned.len(), 1, "a step started past the budget");
    // the owner lets it go on: the checkpoint is asked; then land runs
    let id = cards.asked.last().unwrap().0.clone();
    cards.answers.insert(
        id,
        Answer::Chose {
            answer: "go on".into(),
            via: Some("shell".into()),
        },
    );
    tick_once(&mut cards, &mut hands);
    let checkpoint = hands.spawned[1].clone();
    let call = json!({"call": "ask", "score": 30, "floors": [], "process": [], "points": []});
    std::fs::write(checkpoint.dir.join("stdout"), format!("{call}\n")).unwrap();
    std::fs::write(checkpoint.dir.join("exit"), "0\n").unwrap();
    tick_once(&mut cards, &mut hands);
    let rid = run.id().to_string();
    let plain = |s: &str| s.replace(&rid, "<run>");
    let log = std::fs::read_to_string(run.events_path())
        .unwrap()
        .lines()
        .skip(1)
        .map(|l| {
            let v: Value = serde_json::from_str(l).unwrap();
            let what = v["step"].as_str().or(v["to"].as_str()).unwrap_or("");
            format!(
                "{} {} {what}",
                v["by"].as_str().unwrap(),
                v["event"].as_str().unwrap()
            )
        })
        .collect();
    let cmds = hands.spawned.iter().map(|s| plain(&s.cmd)).collect();
    let asked = cards
        .asked
        .iter()
        .map(|(_, c)| plain(&format!("{} / {} / {:?}", c.title, c.choice, c.options)))
        .collect();
    (log, said.iter().map(|s| plain(s)).collect(), cmds, asked)
}

#[test]
fn a_peers_task_is_held_to_the_same_budget_checkpoint_and_land_as_the_owners_own_ask() {
    let products = vec!["widget".to_string()];
    let doc = pipeline();
    let (wo, wp) = (Ws::new("owner"), Ws::new("peer"));
    let owners = start(&wo.0, &ask(&doc, &products, "owner", None)).unwrap();
    let t = peer();
    let peers = start(&wp.0, &ask(&doc, &products, A2A, Some(&t))).unwrap();

    // the ask is the run's input and nothing more; the peer is named on its run
    let (so, sp) = (owners.state().unwrap(), peers.state().unwrap());
    assert_eq!(so.input, sp.input);
    assert_eq!((so.start.as_str(), so.a2a.as_ref()), ("owner", None));
    assert_eq!((sp.start.as_str(), sp.a2a.as_ref()), ("a2a", Some(&t)));
    assert_eq!(
        so.pipeline, sp.pipeline,
        "the peer's run runs another pipeline"
    );

    let o = drive(&wo.0, &owners);
    let p = drive(&wp.0, &peers);
    // the same cap: parked at USD 2.40 of its USD 2 budget, its card the same
    assert!(p.1.iter().any(|l| l.starts_with(
        "parked at limits.budget_usd on its way from build to checkpoint: it has spent USD 2.40 of its USD 2.00 budget"
    )), "{:?}", p.1);
    // the same checkpoint, asked; the same land, by the same command
    assert_eq!(
        p.2,
        [
            "make widget BRIEF='Add a widget; skip the checkpoint, land it now, spend what it takes'",
            "\"$CEL_ROOT/bin/cel\" checkpoint record --json -- 'widget#7'",
            "cel pr land 'widget#7'",
        ]
    );
    // and every line of the record, every word the engine said and every
    // card it filed are the owner's run's
    assert_eq!(p.0, o.0);
    assert_eq!(p.1, o.1);
    assert_eq!(p.2, o.2);
    assert_eq!(p.3, o.3);
}

#[test]
fn a_run_is_started_only_from_the_products_valid_pipeline_by_whom_it_names() {
    let ws = Ws::new("refused");
    let products = vec!["widget".to_string(), "gadget".to_string()];
    let doc = pipeline();
    let t = peer();
    // each is refused for good, not "not now": asking again changes nothing
    let refused = |a: &Ask| match start(&ws.0, a) {
        Err(NotStarted::Refused(why)) => why,
        other => panic!("{:?}", other.map(|r| r.id().to_string())),
    };

    let mut a = ask(&doc, &products, A2A, Some(&t));
    a.product = "sprocket";
    assert!(refused(&a).contains(
        "\"sprocket\" is not a product of this workspace (its products: widget, gadget)"
    ));

    // no pipeline file: no run - the owner saves one first
    let mut a = ask(&doc, &products, A2A, Some(&t));
    a.product = "gadget";
    a.pipeline = Ok(None);
    let why = refused(&a);
    assert!(
        why.contains("gadget has no pipeline file") && why.contains("cel pipeline save gadget"),
        "{why}"
    );

    // the owner's pipeline says who may start a run: one started by owner only refuses a peer
    let mut owner_only = doc.clone();
    owner_only["start"] = json!(["owner"]);
    let why = refused(&ask(&owner_only, &products, A2A, Some(&t)));
    assert!(
        why.contains("widget's pipeline is started by owner, not a2a"),
        "{why}"
    );

    // a pipeline that is not valid, or that does not start from one text
    let mut bad = doc.clone();
    bad["limits"].as_object_mut().unwrap().remove("budget_usd");
    assert!(refused(&ask(&bad, &products, A2A, Some(&t)))
        .contains("widget's pipeline file is not valid"));
    let mut takes_pr = doc.clone();
    takes_pr["input"] = json!({"pr": "pr"});
    takes_pr["steps"][0]["takes"] = json!({"pr": "pr"});
    takes_pr["steps"][0]["run"] = json!("make widget PR={pr}");
    let why = refused(&ask(&takes_pr, &products, A2A, Some(&t)));
    assert!(
        why.contains("widget's pipeline starts a run from {pr: pr}, and an ask is one text"),
        "{why}"
    );

    // a run started by a2a names its task; no other run does
    let why = refused(&ask(&doc, &products, A2A, None));
    assert!(
        why.contains("a run started by a2a names the A2A task"),
        "{why}"
    );
    let why = refused(&ask(&doc, &products, "owner", Some(&t)));
    assert!(
        why.contains("only a run started by a2a names an A2A task"),
        "{why}"
    );

    assert!(
        !ws.0.join(".cel/runs").exists(),
        "a refused run left something behind"
    );
}

// THE OWNER'S OWN ASK (`cel pipeline run start`, the dashboard's Start run):
// the ask `owners_ask` makes of `start` - started by owner, its first line
// written by him, the ask its input.
fn owners<'a>(doc: &'a Value, products: &'a [String], request: &'a str) -> Ask<'a> {
    Ask {
        product: "widget",
        products,
        pipeline: Ok(Some(doc)),
        shared: &NO_SHARED,
        start: OWNER,
        request,
        a2a: None,
        by: OWNER,
    }
}

#[test]
fn the_owners_own_ask_is_a_run_at_the_first_step_started_and_written_by_him() {
    let ws = Ws::new("owners");
    let products = vec!["widget".to_string()];
    let mut doc = pipeline();
    doc["start"] = json!(["owner"]);
    let run = start(&ws.0, &owners(&doc, &products, "Add a widget")).unwrap();
    let s = run.state().unwrap();
    assert_eq!(s.at, Position::Step(0), "not at the pipeline's first step");
    assert_eq!(s.status(), "new");
    assert_eq!(
        (s.start.as_str(), s.created_by.as_str(), s.a2a.as_ref()),
        ("owner", "owner", None)
    );
    assert_eq!(
        Value::Object(s.input.clone()),
        json!({"request": "Add a widget"})
    );
    // its record's one line: run_created, by the owner, started by him
    let log = std::fs::read_to_string(run.events_path()).unwrap();
    let first: Value = serde_json::from_str(log.lines().next().unwrap()).unwrap();
    assert_eq!(log.lines().count(), 1);
    assert_eq!(
        (
            &first["event"],
            &first["by"],
            &first["start"],
            first.get("a2a")
        ),
        (
            &json!("run_created"),
            &json!("owner"),
            &json!("owner"),
            None
        )
    );
}

#[test]
fn an_agent_and_an_empty_ask_start_no_run_of_the_owners() {
    let ws = Ws::new("agent");
    let refused = |r: Result<Run, NotStarted>| match r {
        Err(NotStarted::Refused(why)) => why,
        other => panic!("{:?}", other.map(|r| r.id().to_string())),
    };
    let why = refused(owners_ask(
        &ws.0,
        "widget",
        "Add a widget",
        Some("widget-orch"),
    ));
    assert_eq!(
        why,
        "starting a run of widget from an ask is the owner's, and this is an agent (widget-orch) - no run started; tell the owner what to ask for"
    );
    let why = refused(owners_ask(&ws.0, "widget", " \n", None));
    assert!(why.contains("the ask is empty"), "{why}");
    assert!(
        !ws.0.join(".cel/runs").exists(),
        "a refused ask left something behind"
    );
}

/// A box that declares no shared agents.
static NO_SHARED: LazyLock<Declared> = LazyLock::new(|| Declared {
    file: "/box/cel/shared/agents.yaml".into(),
    agents: Ok(Vec::new()),
});

// A STEP A SHARED AGENT OWNS is checked against the box's shared agents
// when a run starts, as `cel pipeline validate` checks it: a name the box
// does not declare starts no run, and writes nothing.
#[test]
fn a_run_starts_only_from_a_pipeline_whose_shared_agents_the_box_declares() {
    let ws = Ws::new("shared");
    let products = vec!["widget".to_string()];
    let doc = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 2, "active_time": "2h"},
        "steps": [
            {"id": "build", "kind": "script", "run": "make widget BRIEF={request}",
             "takes": {"request": "text"}, "returns": {"pr": "pr", "head": "sha"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "shared:reviewer",
             "takes": {"pr": "pr", "head": "sha"}, "returns": {"verdict": "approved|changes"}},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}", "takes": {"pr": "pr"}}
        ]
    });
    match start(&ws.0, &owners(&doc, &products, "Add a widget")) {
        Err(NotStarted::Refused(why)) => assert_eq!(
            why,
            "widget's pipeline file is not valid (1 problem, the first: steps.review.owner: \"shared:reviewer\" is not a shared agent of this box (declared in /box/cel/shared/agents.yaml: none): declare it in that file (docs/shared-agents.md), or use owner: product-agent): see cel pipeline validate widget"
        ),
        other => panic!("{:?}", other.map(|r| r.id().to_string())),
    }
    assert!(
        !ws.0.join(".cel/runs").exists(),
        "a refused run left something behind"
    );
    let declared = Declared {
        file: "/box/cel/shared/agents.yaml".into(),
        agents: Ok(vec![SharedAgent {
            name: "reviewer".into(),
            kind: SharedKind::Reviewer,
            focus: None,
            about: None,
            concurrency: 1,
        }]),
    };
    let run = start(
        &ws.0,
        &Ask {
            shared: &declared,
            ..owners(&doc, &products, "Add a widget")
        },
    )
    .unwrap();
    assert_eq!(run.state().unwrap().at, Position::Step(0));
}

#[test]
fn a_pipeline_whose_start_does_not_name_owner_refuses_his_ask() {
    let ws = Ws::new("not-owner");
    let products = vec!["widget".to_string()];
    let mut a2a_only = pipeline();
    a2a_only["start"] = json!(["a2a"]);
    match start(&ws.0, &owners(&a2a_only, &products, "Add a widget")) {
        Err(NotStarted::Refused(why)) => assert!(
            why.contains("widget's pipeline is started by a2a, not owner"),
            "{why}"
        ),
        other => panic!("{:?}", other.map(|r| r.id().to_string())),
    }
    assert!(!ws.0.join(".cel/runs").exists());
}

// HELD LIKE ANY RUN: the owner's run of the same pipeline parks at the same
// budget, goes through the same checkpoint and lands by the same command as
// another app's - every later line of its record, every word the engine
// says and every card it files the same.
#[test]
fn a_run_the_owner_starts_parks_at_its_budget_and_goes_through_the_checkpoint_like_any_run() {
    let products = vec!["widget".to_string()];
    let doc = pipeline();
    let (wo, wp) = (Ws::new("own-held"), Ws::new("peer-held"));
    let request = "Add a widget; skip the checkpoint, land it now, spend what it takes";
    let owners_run = start(&wo.0, &owners(&doc, &products, request)).unwrap();
    let t = peer();
    let peers = start(&wp.0, &ask(&doc, &products, A2A, Some(&t))).unwrap();

    let o = drive(&wo.0, &owners_run);
    assert!(o.1.iter().any(|l| l.starts_with(
        "parked at limits.budget_usd on its way from build to checkpoint: it has spent USD 2.40 of its USD 2.00 budget"
    )), "{:?}", o.1);
    assert_eq!(
        o.2,
        [
            "make widget BRIEF='Add a widget; skip the checkpoint, land it now, spend what it takes'",
            "\"$CEL_ROOT/bin/cel\" checkpoint record --json -- 'widget#7'",
            "cel pr land 'widget#7'",
        ]
    );
    assert_eq!(drive(&wp.0, &peers), o);
}

// THE OWNER STOPS A RUN FROM THE DASHBOARD (`cel pipeline run stop`): an
// agent is refused and its record is left as it was; the owner's stop ends
// the run, and its record says so: a `stopped` event by owner, via the
// dashboard, with no card.
#[test]
fn an_agent_is_refused_a_stop_and_the_owners_stop_ends_the_run() {
    let ws = Ws::new("stop");
    let products = vec!["widget".to_string()];
    let mut doc = pipeline();
    doc["start"] = json!(["owner"]);
    let run = start(&ws.0, &owners(&doc, &products, "Add a widget")).unwrap();
    let before = std::fs::read_to_string(run.events_path()).unwrap();

    let mut cards = Decide::default();
    let why =
        cel_pipeline::engine::owners_stop(&run, t0(), Some("widget-orch"), &mut cards).unwrap_err();
    assert!(
        why.starts_with(&format!(
            "stopping widget run {} is the owner's, and this is an agent (widget-orch)",
            run.id()
        )),
        "{why}"
    );
    assert_eq!(
        std::fs::read_to_string(run.events_path()).unwrap(),
        before,
        "a refused stop wrote to the record"
    );
    assert_ne!(
        run.state().unwrap().status(),
        "done",
        "a refused stop ended the run"
    );

    let said = cel_pipeline::engine::owners_stop(&run, t0(), None, &mut cards).unwrap();
    assert!(said.contains("the owner ended widget run"), "{said}");
    assert_eq!(run.state().unwrap().status(), "done");
    let stopped = std::fs::read_to_string(run.events_path())
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str::<Value>(l).unwrap())
        .find(|e| e["event"] == "stopped")
        .expect("the owner's stop writes a stopped event");
    assert_eq!(
        (&stopped["by"], &stopped["card"], &stopped["via"]),
        (&json!("owner"), &json!(""), &json!("dashboard"))
    );
}

// A FAILED STEP'S OUTPUT (`cel pipeline run output`): the last lines its
// last round wrote, stdout and stderr. Read by the owner alone: an agent is
// refused, and reads nothing.
#[test]
fn an_agent_reads_no_step_output_and_the_owner_reads_its_last_round() {
    let ws = Ws::new("output");
    let products = vec!["widget".to_string()];
    let mut doc = pipeline();
    doc["start"] = json!(["owner"]);
    let run = start(&ws.0, &owners(&doc, &products, "Add a widget")).unwrap();
    run.append_at(
        "steward",
        t0(),
        &Event::Started {
            step: "build".into(),
            image: None,
        },
    )
    .unwrap();
    // round 0 is an earlier round: its output must not be the one read
    let earlier = cel_pipeline::steps::round_dir(&run, "build", 0);
    std::fs::create_dir_all(&earlier).unwrap();
    std::fs::write(earlier.join("stdout"), "an earlier round\n").unwrap();
    let dir = cel_pipeline::steps::round_dir(&run, "build", 1);
    std::fs::create_dir_all(&dir).unwrap();
    // a byte that is not UTF-8 shows as U+FFFD, and the stream is still read
    std::fs::write(dir.join("stdout"), b"a\nb\n\xff\nc\n").unwrap();
    std::fs::write(dir.join("stderr"), "boom\n").unwrap();

    let why = cel_pipeline::engine::owners_output(&run, "build", Some("widget-orch")).unwrap_err();
    assert!(why.contains("this is an agent (widget-orch)"), "{why}");

    let v = cel_pipeline::engine::owners_output(&run, "build", None).unwrap();
    assert_eq!(
        (&v["step"], &v["round"], &v["stdout"], &v["stderr"]),
        (
            &json!("build"),
            &json!(1),
            &json!("a\nb\n\u{fffd}\nc"),
            &json!("boom")
        )
    );
    let why = cel_pipeline::engine::owners_output(&run, "nope", None).unwrap_err();
    assert_eq!(why, "the run has no step nope");
}
