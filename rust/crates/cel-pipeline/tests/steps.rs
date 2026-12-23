//! Running steps (docs/pipelines.md "Running steps"), through the run
//! engine's tick on a fixed clock, with a fake `cel decide` and fake hands
//! (no agent, command or sandbox is started): each step kind runs - an
//! agent's, a script's, a decision's - and hands over its fields, checked
//! against what it declares; one missing fails the step naming it; a run a
//! failed step or a rule sends to ask or park gets one card, and only a
//! person's answer moves it; a sandbox step is started with no host key,
//! a script with only its declared environment; a handover is its agent's
//! only with its step key; a value is never code in a command; a step
//! that spends is capped at what the run has left, its spend parking the
//! run, and never ends without its spend; a step that passes its timeout,
//! or whose one-time agent is gone, fails to its unmatched with one card;
//! a one-time agent's launch holds no tick, and it is shut down when its
//! round ends - a long-lived agent never.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use cel_pipeline::engine::{end, tick, Answer, CardAsk, Cards};
use cel_pipeline::steps::{
    handover_key, lane, round_dir, BringOut, BroughtOut, Hands, KeyAt, Launch, Mail, Place,
    Shutdown, Spawn, Spent, StepKey,
};
use cel_pipeline::{Event, Position, Run, StepImage, StepStatus};
use serde_json::{json, Map, Value};

/// The commit a sandboxed step's branch is brought out at, in these tests.
const BROUGHT_HEAD: &str = "4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182";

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
    /// How many filings fail before one is taken (a crash, or `cel decide`
    /// down, between a run's move to wait and its card).
    fail_asks: u32,
}

impl Decide {
    fn answer_last(&mut self, a: Answer) {
        let id = self.asked.last().unwrap().0.clone();
        self.answers.insert(id, a);
    }
}

impl Cards for Decide {
    fn ask(&mut self, c: &CardAsk) -> Result<String, String> {
        if self.fail_asks > 0 {
            self.fail_asks -= 1;
            return Err("cel decide ask: the mailbox is locked".into());
        }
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

/// The steward's hands, faked: what is started, stopped, shut down and
/// mailed is recorded, and so are the step keys kept and forgotten; the
/// mailbox, a PR's files, sandboxes' spend and which agents are gone are
/// what the test says. A launch and a shutdown end at once, well, unless
/// the test holds them.
#[derive(Default)]
struct Fake {
    launched: Vec<Launch>,
    /// A launch stays running until the test ends it ([`ends`]).
    launch_holds: bool,
    /// The agents that are gone, and why.
    gone: HashMap<String, String>,
    shut: Vec<Shutdown>,
    /// A shutdown stays running until the test ends it ([`ends`]).
    shutdown_holds: bool,
    /// A shutdown cannot be started.
    shutdown_fails: bool,
    stopped: Vec<(String, PathBuf)>,
    mailed: Vec<(String, String)>,
    spawned: Vec<Spawn>,
    /// The mailbox: (to, mail), oldest first.
    mailbox: Vec<(String, Mail)>,
    /// The step keys kept, by (step, round).
    keys: HashMap<(String, u32), String>,
    forgotten: Vec<StepKey>,
    touches: Option<(String, String)>,
    spent: HashMap<String, f64>,
    /// `cel sandbox cost` cannot be read.
    spent_fails: bool,
    out_of_time: bool,
    /// Each product's current image, by (product, variant).
    images: HashMap<(String, String), StepImage>,
    /// The image records asked for, and whether reading them fails.
    images_asked: Vec<(String, String)>,
    images_fail: bool,
    /// The agent snapshot Daytona boots, and whether reading it fails.
    daytona: Option<StepImage>,
    daytona_asked: u32,
    daytona_fail: bool,
    /// The branches brought out of sandboxes, and what bringing one out
    /// answers (by default the PR `widget#12` at [`BROUGHT_HEAD`]).
    brought_out: Vec<BringOut>,
    bring_out_answer: Option<Result<BroughtOut, String>>,
}

/// What was started detached into `dir` - a launch, a shutdown - ended
/// with exit code `code`, its last words `said` on stderr.
fn ends(dir: &Path, code: i32, said: &str) {
    std::fs::write(dir.join("stderr"), said).unwrap();
    std::fs::write(dir.join("exit"), format!("{code}\n")).unwrap();
}

impl Fake {
    /// The key kept for round `round` of `step`.
    fn key(&self, step: &str, round: u32) -> String {
        self.keys
            .get(&(step.to_string(), round))
            .cloned()
            .unwrap_or_else(|| panic!("no key kept for {step}.{round}"))
    }

    /// Mail to widget-orch from `from` with condition key `fp`.
    fn send(&mut self, from: &str, fp: &str, text: &str) {
        let id = format!("m{}", self.mailbox.len() + 1);
        self.mailbox.push((
            "widget-orch".into(),
            Mail {
                id,
                fp: fp.into(),
                from: from.into(),
                message: text.into(),
            },
        ));
    }

    /// A handover from `from` for round `round` of `step` of `run`, with
    /// that round's step key.
    fn hand_over(&mut self, run: &Run, step: &str, round: u32, from: &str, text: &str) {
        let fp = format!("{}:{}", key(run, step, round), self.key(step, round));
        self.send(from, &fp, text);
    }
}

impl Hands for Fake {
    fn launch(&mut self, l: &Launch) -> Result<(), String> {
        assert!(l.dir.is_dir(), "no folder for the launch to write into");
        self.launched.push(l.clone());
        if !self.launch_holds {
            ends(&l.dir, 0, "");
        }
        Ok(())
    }
    fn image(&mut self, product: &str, variant: &str) -> Result<Option<StepImage>, String> {
        self.images_asked.push((product.into(), variant.into()));
        if self.images_fail {
            return Err("the image record /x/widget/code.json cannot be read".into());
        }
        Ok(self
            .images
            .get(&(product.to_string(), variant.to_string()))
            .cloned())
    }
    fn daytona_image(&mut self) -> Result<Option<StepImage>, String> {
        self.daytona_asked += 1;
        if self.daytona_fail {
            return Err("cel sandbox image status failed".into());
        }
        Ok(self.daytona.clone())
    }
    fn gone(&mut self, k: &StepKey) -> Option<String> {
        self.gone.get(&k.agent).cloned()
    }
    fn shut_down(&mut self, s: &Shutdown) -> Result<(), String> {
        if self.shutdown_fails {
            return Err("systemd-run could not start it".into());
        }
        self.shut.push(s.clone());
        if !self.shutdown_holds {
            ends(&s.dir, 0, "");
        }
        Ok(())
    }
    fn stop(&mut self, unit: &str, dir: &Path) -> Result<(), String> {
        self.stopped.push((unit.into(), dir.to_path_buf()));
        Ok(())
    }
    fn mail(&mut self, to: &str, text: &str) -> Result<(), String> {
        self.mailed.push((to.into(), text.into()));
        Ok(())
    }
    fn keep_key(&mut self, k: &StepKey, key: &str) -> Result<KeyAt, String> {
        self.keys.insert((k.step.clone(), k.round), key.into());
        Ok(match k.sandbox {
            Some(_) => KeyAt::Sandbox(format!("/cel/state/step-key.{}.{}", k.step, k.round)),
            None => KeyAt::Host,
        })
    }
    fn kept_key(&mut self, k: &StepKey) -> Result<Option<String>, String> {
        Ok(self.keys.get(&(k.step.clone(), k.round)).cloned())
    }
    fn forget_key(&mut self, k: &StepKey) {
        self.keys.remove(&(k.step.clone(), k.round));
        self.forgotten.push(k.clone());
    }
    fn handovers(&mut self, prefix: &str, to: &str) -> Result<Vec<Mail>, String> {
        Ok(self
            .mailbox
            .iter()
            .filter(|(t, m)| t == to && m.fp.starts_with(prefix))
            .map(|(_, m)| m.clone())
            .collect())
    }
    fn spawn(&mut self, s: &Spawn) -> Result<(), String> {
        std::fs::create_dir_all(&s.dir).unwrap();
        // a command that runs until the test ends it ([`exits`]): its pid
        // is a process that is there (this one)
        std::fs::write(s.dir.join("pid"), format!("{}\n", std::process::id())).unwrap();
        self.spawned.push(s.clone());
        Ok(())
    }
    fn bring_out(&mut self, b: &BringOut) -> Result<BroughtOut, String> {
        self.brought_out.push(b.clone());
        self.bring_out_answer.clone().unwrap_or_else(|| {
            Ok(BroughtOut {
                pr: "widget#12".into(),
                head: BROUGHT_HEAD.into(),
            })
        })
    }
    fn touches(
        &mut self,
        _pr: &str,
        _globs: &[String],
    ) -> Result<Option<(String, String)>, String> {
        Ok(self.touches.clone())
    }
    fn spent(&mut self, s: &Spent) -> Result<f64, String> {
        if self.spent_fails {
            return Err("cel sandbox cost: the ledger is locked".into());
        }
        let k = match s {
            Spent::Owner(o) => o,
            Spent::Id(i) => i,
        };
        Ok(self.spent.get(k).copied().unwrap_or(0.0))
    }
    fn out_of_time(&mut self) -> bool {
        self.out_of_time
    }
    // the box declares no shared agent here (tests/shared.rs runs their jobs)
    fn declared(&mut self) -> cel_pipeline::shared::Declared {
        cel_pipeline::shared::Declared {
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

    // intake, the product agent's: given its step key, and mailed its task,
    // with how to hand over - the key's place, never the key
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did,
        ["started intake (round 1): gave widget-orch its step key and mailed it its task"]
    );
    let (to, task) = &hands.mailed[0];
    assert_eq!(to, "widget-orch");
    assert!(task.contains(r#"{"request":"Add a widget"}"#), "{task}");
    // cel inbox send takes <to> <message> and then its flags: --fp goes after the message
    assert!(
        task.contains(&format!(
            "cel inbox send widget-orch '{{\"task\":\"<text>\"}}' --fp \"{}:$(cel pipeline key widget {} intake)\"",
            key(&run, "intake", 1),
            run.id()
        )),
        "{task}"
    );
    let cmd = task
        .lines()
        .find(|l| l.trim_start().starts_with("cel inbox send "))
        .unwrap();
    let after_to = cmd
        .trim_start()
        .strip_prefix("cel inbox send widget-orch ")
        .unwrap();
    assert!(
        !after_to.starts_with("--"),
        "a flag before the message: {cmd}"
    );
    let k = hands.key("intake", 1);
    assert_eq!(k.len(), 32);
    assert!(!task.contains(&k), "the key was mailed: {task}");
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
    hands.hand_over(
        &run,
        "intake",
        1,
        "widget-orch",
        r#"{"task": "Make it blue"}"#,
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    let agent = format!("widget-{}", lane(run.id(), "implement", 1));
    assert_eq!(
        did,
        [
            "intake returned its fields".to_string(),
            "moved intake > implement, the next step in the file".into(),
            format!("started implement (round 1): its agent {agent} is starting"),
            format!("implement: its agent {agent} is up, given its step key and mailed its task"),
        ]
    );
    let l = &hands.launched[0];
    assert_eq!(
        (
            l.product.as_str(),
            &l.lane,
            &l.agent,
            l.profile.as_deref(),
            &l.sandbox
        ),
        (
            "widget",
            &lane(run.id(), "implement", 1),
            &agent,
            Some("opus"),
            &None
        )
    );
    assert_eq!(l.dir, round_dir(&run, "implement", 1).join("launch"));
    let (to, task) = hands.mailed.last().unwrap();
    assert_eq!(to, &agent);
    assert!(
        task.contains("head (sha), pr (pr)") && task.contains("JOBS=4"),
        "{task}"
    );
    // intake's key is forgotten once it ended; implement's differs
    assert_eq!(hands.forgotten.len(), 1);
    assert!(!hands.keys.contains_key(&("intake".into(), 1)));
    assert_ne!(hands.key("implement", 1), k);
    // mail with the step's condition key but not its key is not its
    // handover, whoever it is from: ignored, and said once
    hands.send(
        "widget-orch",
        &format!("{}:{k}", key(&run, "implement", 1)),
        r#"{"pr": "widget#1", "head": "abc1234"}"#,
    );
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now),
        ["implement: ignored mail m2 from widget-orch: its condition key does not carry the step's key, so it is not its agent's handover"]
    );
    assert!(pass(&ws.0, &mut cards, &mut hands, now).is_empty());

    // the script: its command, each field quoted, with exactly its environment
    hands.hand_over(
        &run,
        "implement",
        1,
        &agent,
        r#"{"pr": "widget#7", "head": "9b7d3e0"}"#,
    );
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
    hands.hand_over(&run, "intake", 1, "widget-orch", r#"{"task": "x"}"#);
    pass(&ws.0, &mut cards, &mut hands, now);

    // an agent's handover with a field missing, and one of the wrong type
    let agent = format!("widget-{}", lane(run.id(), "implement", 1));
    hands.hand_over(&run, "implement", 1, &agent, r#"{"pr": 7}"#);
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
            {"id": "review", "kind": "script", "run": "review",
             "returns": {"verdict": "approved|changes", "scope_drift": "none|scope"},
             "next": [{"if": "scope_drift!=none", "to": "ask"}],
             "card": {"choice": "The change drifted from its handover - go on, review again, or stop?",
                      "group_key": "widget-scope-drift", "urgent": true}},
            {"id": "land", "kind": "script", "run": "cel pr land x"}
        ]
    });
    let run = new_run(&ws.0, &p, "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    exits(
        &hands.spawned[0],
        0,
        Some(json!({"verdict": "approved", "scope_drift": "scope"})),
    );
    cards.log = Some(run.events_path());
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(did[1], "review's verdict, approved, is in the run's record");
    assert_eq!(did[2], "moved review > ask by next[0] (scope_drift!=none)");
    assert_eq!(did[3], "filed card card-1 for its wait at ask");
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

/// implement (the product agent makes the PR) > review > qa (each the
/// product agent's) > land.
fn judged(review_returns: Value) -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h", "back_edges": 3},
        "steps": [
            {"id": "implement", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"}, "returns": {"pr": "pr", "head": "sha"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"pr": "pr", "head": "sha"}, "returns": review_returns,
             "next": [{"if": "verdict=changes", "to": "implement"}]},
            {"id": "qa", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"head": "sha"}, "returns": {"outcome": "pass|fail|untraceable"}},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}", "takes": {"pr": "pr"}}
        ]
    })
}

const H1: &str = "4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182";
const H2: &str = "9b7d3e0f1a2c4b6d8e0f1a3c5b7d9e1f2a4c6b8d";

// A REVIEW AND A QA STEP PUT THEIR VERDICT IN THE RUN'S RECORD through the
// handover their agent sends with its step key: with the step's return, a
// verdict by that agent at the head the step was handed - the review's
// with its scope_drift, QA's its outcome - which is what the run says of
// the PR at that head (cel_pipeline::verdicts::at_head, the checkpoint's
// read), and nothing at any other head.
#[test]
fn a_review_and_a_qa_step_record_their_verdict_at_the_head_they_judged() {
    let ws = Ws::new("judged");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(
        &ws.0,
        &judged(
            json!({"verdict": "approved|changes", "findings": "finding[]",
                       "scope_drift": "none|scope|size|non_convergence"}),
        ),
        "Add a widget",
    );
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(
        &run,
        "implement",
        1,
        "widget-orch",
        &json!({"pr": "widget#7", "head": H1}).to_string(),
    );
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(
        &run,
        "review",
        1,
        "widget-orch",
        r#"{"verdict": "approved", "findings": [], "scope_drift": "size"}"#,
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert!(
        did.iter()
            .any(|d| d == "review's verdict, approved at 4f2a9c1e0b7d, is in the run's record"),
        "{did:?}"
    );
    hands.hand_over(&run, "qa", 1, "widget-orch", r#"{"outcome": "fail"}"#);
    pass(&ws.0, &mut cards, &mut hands, now);

    let log = lines(&run);
    let after = |step: &str| {
        let i = log
            .iter()
            .position(|l| l["event"] == "step_returned" && l["step"] == step)
            .unwrap_or_else(|| panic!("{step} did not return: {log:#?}"));
        log[i + 1].clone()
    };
    let rv = after("review");
    assert_eq!(
        (
            &rv["event"],
            &rv["by"],
            &rv["verdict"],
            &rv["head"],
            &rv["scope_drift"]
        ),
        (
            &json!("verdict"),
            &json!("widget-orch"),
            &json!("approved"),
            &json!(H1),
            &json!("size")
        )
    );
    let qa = after("qa");
    assert_eq!(
        (
            &qa["event"],
            &qa["verdict"],
            &qa["head"],
            qa.get("scope_drift")
        ),
        (&json!("verdict"), &json!("fail"), &json!(H1), None)
    );
    let st = run.state().unwrap();
    assert!(st.problems.is_empty(), "{:?}", st.problems);

    let said = cel_pipeline::verdicts::at_head(&ws.0, "widget", "widget#7", H1).unwrap();
    assert_eq!(said["runs"], json!([run.id()]));
    assert_eq!(
        (
            &said["review"]["verdict"],
            &said["review"]["scope_drift"],
            &said["review"]["by"]
        ),
        (&json!("approved"), &json!("size"), &json!("widget-orch"))
    );
    assert_eq!(said["qa"]["outcome"], "fail");
    let other = cel_pipeline::verdicts::at_head(&ws.0, "widget", "widget#7", H2).unwrap();
    assert_eq!(
        (&other["review"], &other["qa"]),
        (&Value::Null, &Value::Null)
    );
    let none = cel_pipeline::verdicts::at_head(&ws.0, "widget", "widget#8", H1).unwrap();
    assert_eq!(none["runs"], json!([]));
}

// A review step that returns the head it judged has its verdict at that
// head - and one that judged another head than the run's current one
// fails: nothing of its handover is taken, and the run goes to its
// unmatched, the reason saying why.
#[test]
fn a_step_that_judged_another_head_than_the_runs_fails() {
    let ws = Ws::new("judged-other");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(
        &ws.0,
        &judged(json!({"verdict": "approved|changes", "head": "sha"})),
        "Add a widget",
    );
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(
        &run,
        "implement",
        1,
        "widget-orch",
        &json!({"pr": "widget#7", "head": H1}).to_string(),
    );
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(
        &run,
        "review",
        1,
        "widget-orch",
        &json!({"verdict": "approved", "head": H2}).to_string(),
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert!(
        did.iter().any(|d| d.starts_with("review failed: its verdict cannot be recorded: a verdict on review is at the run's current head, 4f2a9c1e0b7d")),
        "{did:?}"
    );
    let st = run.state().unwrap();
    assert_eq!(st.steps[1].status, StepStatus::Failed);
    assert!(st.steps[1].verdicts.is_empty());
    assert_eq!(st.at, Position::Park);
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
    // its key is put into its sandbox, and its task says where - never what
    let (_, task) = hands.mailed.last().unwrap();
    assert!(
        task.contains(&format!(
            "--fp \"{}:$(cat /cel/state/step-key.implement.1)\"",
            key(&run, "implement", 1)
        )),
        "{task}"
    );
    let kv = hands.key("implement", 1);
    assert!(!task.contains(&kv));
    hands.hand_over(&run, "implement", 1, &agent, r#"{"head": "9b7d3e0"}"#);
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
            // its sandbox stops it at the step's timeout: the default, 1h
            timeout_secs: 3600,
        }
    );
    // the key is nowhere in the run's record, and is forgotten once it ended
    let log = std::fs::read_to_string(run.events_path()).unwrap();
    assert!(!log.contains(&kv), "{log}");
    assert_eq!(hands.forgotten[0].agent, agent);
    assert!(hands.keys.is_empty());
}

// A SANDBOXED STEP'S LAUNCH NAMES ITS REPO AND THE BASE THE RUN NAMES - the
// base_ref its intake handed over - and a step on the host names neither:
// cel agent start finds the product's own folder there.
#[test]
fn a_sandboxed_step_launches_in_its_repo_from_the_base_the_run_names() {
    let ws = Ws::new("repo-base");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "input": {"request": "text", "base_ref": "ref"},
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "profile": "opus",
             "runs_on": {"sandbox": "daytona"}, "repo": "gizmo",
             "takes": {"request": "text"}, "returns": {"head": "sha"}}
        ]
    });
    Run::create(
        &ws.0,
        &p,
        "owner",
        obj(json!({"request": "x", "base_ref": "feature"})),
        "owner",
    )
    .unwrap();
    pass(&ws.0, &mut cards, &mut hands, now);
    let l = &hands.launched[0];
    assert_eq!(
        (l.repo.as_deref(), l.base_ref.as_deref()),
        (Some("gizmo"), Some("feature"))
    );
}

#[test]
fn a_step_on_the_host_launches_with_no_repo_or_base_named() {
    let ws = Ws::new("host-base");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "input": {"request": "text", "base_ref": "ref"},
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "profile": "opus",
             "takes": {"request": "text"}, "returns": {"head": "sha"}}
        ]
    });
    Run::create(
        &ws.0,
        &p,
        "owner",
        obj(json!({"request": "x", "base_ref": "feature"})),
        "owner",
    )
    .unwrap();
    pass(&ws.0, &mut cards, &mut hands, now);
    let l = &hands.launched[0];
    assert_eq!((l.repo.as_deref(), l.base_ref.as_deref()), (None, None));
}

/// widget's current code image, as `cel image build` promoted it.
fn widget_image() -> StepImage {
    StepImage {
        tag: "cel/widget-code:1a2b3c4d-5e6f7a8b".into(),
        digest: format!("sha256:{}", "c".repeat(64)),
        repo: "widget".into(),
        commit: Some(format!("0f1e2d3c4b5a{}", "7".repeat(28))),
        setup_sha256: Some("9".repeat(64)),
        api: None,
    }
}

/// An image's record is read back only with a tag and a digest a sandbox can
/// be made from; anything else is refused when it is read, not later at the
/// sandbox.
#[test]
fn an_image_record_with_no_tag_or_a_digest_that_is_not_an_image_id_is_refused() {
    let good = widget_image().to_json();
    assert_eq!(
        StepImage::from_json(&good).unwrap().digest,
        widget_image().digest
    );
    let with = |k: &str, v: &str| {
        let mut j = good.clone();
        j[k] = json!(v);
        StepImage::from_json(&j)
    };
    assert_eq!(with("tag", "").unwrap_err(), "names no tag");
    let bad = [
        String::new(),
        "c".repeat(64),
        format!("sha256:{}", "c".repeat(63)),
        format!("sha256:{}", "C".repeat(64)),
        format!("sha256:{}g", "c".repeat(63)),
    ];
    for d in &bad {
        let e = with("digest", d).unwrap_err();
        assert!(e.contains("not sha256: and 64 hex digits"), "{d}: {e}");
    }
}

/// One one-time implement step, in a sandbox of `provider` with the code image.
fn image_pipeline(provider: &str) -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "profile": "opus",
             "runs_on": {"sandbox": provider, "image": "code"},
             "takes": {"request": "text"}, "returns": {"head": "sha"}}
        ]
    })
}

/// Its round's step_started lines.
fn started(run: &Run) -> Vec<Value> {
    lines(run)
        .into_iter()
        .filter(|e| e["event"] == "step_started")
        .collect()
}

#[test]
fn a_step_in_host_docker_starts_from_its_products_image_and_records_it() {
    let ws = Ws::new("image");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    hands
        .images
        .insert(("widget".into(), "code".into()), widget_image());
    hands.launch_holds = true;
    let run = new_run(&ws.0, &image_pipeline("local-docker"), "x");
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    // its sandbox is made from the image's digest, which its launch is given
    let l = hands.launched[0].clone();
    assert_eq!(hands.images_asked, [("widget".into(), "code".into())]);
    assert_eq!(
        (l.sandbox.as_deref(), l.image.as_ref()),
        (Some("local-docker"), Some(&widget_image()))
    );
    assert!(
        did.contains(&format!(
            "started implement (round 1): its agent {} is starting in a local-docker sandbox from its code image cel/widget-code:1a2b3c4d-5e6f7a8b (cccccccccccc), built from widget 0f1e2d3c4b5a",
            l.agent
        )),
        "{did:?}"
    );
    // the run's record says what it started from: the image's tag and
    // digest, the repo SHA it was built from and the setup scripts' hash
    assert_eq!(
        started(&run)[0]["image"],
        json!({
            "tag": "cel/widget-code:1a2b3c4d-5e6f7a8b",
            "digest": format!("sha256:{}", "c".repeat(64)),
            "repo": "widget",
            "commit": format!("0f1e2d3c4b5a{}", "7".repeat(28)),
            "setup_sha256": "9".repeat(64),
        })
    );
    // once its launch has ended, the line that says it is up says how long
    // the launch took, by its wrapper's own files: pid as it began, exit as
    // it ended
    let t = std::time::SystemTime::now();
    std::fs::write(l.dir.join("pid"), "1\n").unwrap();
    ends(&l.dir, 0, "");
    let touch = |f: &str, at: std::time::SystemTime| {
        std::fs::File::options()
            .write(true)
            .open(l.dir.join(f))
            .unwrap()
            .set_modified(at)
            .unwrap();
    };
    touch("pid", t);
    touch("exit", t + std::time::Duration::from_millis(12_300));
    let did = pass(&ws.0, &mut cards, &mut hands, now + 20);
    assert_eq!(
        did,
        [format!(
            "implement: its agent {} is up in a local-docker sandbox, given its step key and mailed its task (it started in 12.3s)",
            l.agent
        )]
    );
}

#[test]
fn a_step_with_no_current_image_starts_from_the_general_one_and_daytona_asks_for_no_product_image()
{
    let ws = Ws::new("noimage");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &image_pipeline("local-docker"), "x");
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(hands.launched[0].image, None);
    assert!(
        did.iter().any(|d| d.ends_with(
            "is starting in a local-docker sandbox from the general image: widget has no current code image (cel image build widget --variant code)"
        )),
        "{did:?}"
    );
    assert!(started(&run)[0].get("image").is_none());
    // a product image is never asked for on Daytona
    let ws = Ws::new("daytona-image");
    let mut hands = Fake::default();
    hands
        .images
        .insert(("widget".into(), "code".into()), widget_image());
    new_run(&ws.0, &image_pipeline("daytona"), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    assert!(hands.images_asked.is_empty());
}

/// Daytona's agent snapshot, as `cel sandbox image push` registered it: its
/// name, and the sha256 of its recipe the name carries.
fn daytona_snapshot() -> StepImage {
    StepImage {
        tag: format!("cel-agent-{}", "d".repeat(64)),
        digest: format!("sha256:{}", "d".repeat(64)),
        repo: "celestial".into(),
        commit: Some(format!("5a4b3c2d1e0f{}", "6".repeat(28))),
        setup_sha256: Some("8".repeat(64)),
        api: Some("v0".into()),
    }
}

/// Unknown is null: a record whose commit or setup hash is null reads back as
/// unknown and round-trips. Empty text is refused in their place, and so is an
/// API that is not Daytona's.
#[test]
fn an_image_record_says_unknown_as_null_and_refuses_empty_text_and_other_apis() {
    let known = daytona_snapshot().to_json();
    let mut unknown = known.clone();
    unknown["commit"] = Value::Null;
    unknown["setup_sha256"] = Value::Null;
    let read = StepImage::from_json(&unknown).unwrap();
    assert!(read.commit.is_none() && read.setup_sha256.is_none());
    assert_eq!(read.to_json(), unknown);
    let with = |k: &str, v: Value| {
        let mut j = known.clone();
        j[k] = v;
        StepImage::from_json(&j)
    };
    assert_eq!(
        with("commit", json!("")).unwrap_err(),
        "has an empty commit: unknown is null"
    );
    assert_eq!(
        with("setup_sha256", json!("")).unwrap_err(),
        "has an empty setup_sha256: unknown is null"
    );
    assert_eq!(
        with("api", json!("v9")).unwrap_err(),
        "has api \"v9\", not v0 or v2"
    );
    // An image in this host's Docker has no api, and is read as having none.
    let mut host = known;
    host.as_object_mut().unwrap().remove("api");
    assert_eq!(StepImage::from_json(&host).unwrap().api, None);
}

/// A Daytona step names the API its image is on (an image on v2, a snapshot
/// on v0), and says a commit or setup hash its default does not record as not
/// recorded, never as empty text.
#[test]
fn a_step_on_daytona_names_its_api_and_says_what_its_default_does_not_record() {
    // (api, commit recorded, setup hash recorded, how the step line ends)
    let cases = [
        (
            "v2",
            false,
            true,
            "from Daytona's agent image cel-agent-DIGEST (dddddddddddd), its recipe's commit not recorded",
        ),
        (
            "v0",
            false,
            false,
            "from Daytona's agent snapshot cel-agent-DIGEST (dddddddddddd), its recipe's commit and setup not recorded",
        ),
        (
            "v0",
            true,
            false,
            "from Daytona's agent snapshot cel-agent-DIGEST (dddddddddddd), its recipe read at celestial 5a4b3c2d1e0f, its setup not recorded",
        ),
    ];
    for (i, (api, commit, setup, line)) in cases.into_iter().enumerate() {
        let ws = Ws::new(&format!("daytona-line-{i}"));
        let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
        let mut img = daytona_snapshot();
        img.api = Some(api.into());
        if !commit {
            img.commit = None;
        }
        if !setup {
            img.setup_sha256 = None;
        }
        hands.daytona = Some(img);
        hands.launch_holds = true;
        let _ = new_run(&ws.0, &image_pipeline("daytona"), "x");
        let did = pass(&ws.0, &mut cards, &mut hands, now);
        let want = line.replace("DIGEST", &"d".repeat(64));
        assert!(did.iter().any(|d| d.ends_with(&want)), "{did:?}");
    }
}

#[test]
fn a_step_on_daytona_starts_from_its_agent_snapshot_and_records_it() {
    let ws = Ws::new("daytona-snap");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    hands.daytona = Some(daytona_snapshot());
    hands.launch_holds = true;
    let run = new_run(&ws.0, &image_pipeline("daytona"), "x");
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    // its sandbox is checked against the snapshot, which its launch is given
    let l = hands.launched[0].clone();
    assert_eq!(hands.daytona_asked, 1);
    assert_eq!(
        (l.sandbox.as_deref(), l.image.as_ref()),
        (Some("daytona"), Some(&daytona_snapshot()))
    );
    assert!(
        did.iter().any(|d| d.ends_with(&format!(
            "is starting in a daytona sandbox from Daytona's agent snapshot cel-agent-{} (dddddddddddd), its recipe read at celestial 5a4b3c2d1e0f",
            "d".repeat(64)
        ))),
        "{did:?}"
    );
    // the run's record: the snapshot's name and digest, the repo SHA and
    // the setup scripts' hash, as a host Docker step records its image
    assert_eq!(
        started(&run)[0]["image"],
        json!({
            "tag": format!("cel-agent-{}", "d".repeat(64)),
            "digest": format!("sha256:{}", "d".repeat(64)),
            "repo": "celestial",
            "commit": format!("5a4b3c2d1e0f{}", "6".repeat(28)),
            "setup_sha256": "8".repeat(64),
            "api": "v0",
        })
    );
}

#[test]
fn a_step_on_daytona_with_no_snapshot_registered_says_so_and_one_whose_snapshot_cannot_be_read_fails(
) {
    let ws = Ws::new("daytona-none");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &image_pipeline("daytona"), "x");
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(hands.launched[0].image, None);
    assert!(
        did.iter()
            .any(|d| d.contains("from Daytona's default agent image: none is registered")),
        "{did:?}"
    );
    assert!(started(&run)[0].get("image").is_none());
    let ws = Ws::new("daytona-bad");
    let mut hands = Fake {
        daytona_fail: true,
        ..Default::default()
    };
    let run = new_run(&ws.0, &image_pipeline("daytona"), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    assert!(hands.launched.is_empty());
    let failed: Vec<Value> = lines(&run)
        .into_iter()
        .filter(|e| e["event"] == "step_failed")
        .collect();
    assert_eq!(
        failed[0]["reason"],
        "its Daytona agent snapshot could not be read: cel sandbox image status failed"
    );
}

/// A step's `runs_on.size` is the size its sandbox is made at (Daytona v2
/// sets one at create); a step that names none is made at the box's default.
#[test]
fn a_step_in_a_sandbox_is_made_at_the_size_its_runs_on_names() {
    let (mut cards, now) = (Decide::default(), t0());
    let ws = Ws::new("sized");
    let mut hands = Fake::default();
    let mut p = image_pipeline("daytona");
    p["steps"][0]["runs_on"]["size"] = json!("large");
    new_run(&ws.0, &p, "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(hands.launched[0].size.as_deref(), Some("large"));
    let ws = Ws::new("unsized");
    let mut hands = Fake::default();
    new_run(&ws.0, &image_pipeline("daytona"), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(hands.launched[0].size, None);
}

#[test]
fn a_step_whose_image_record_cannot_be_read_fails_and_starts_nothing() {
    let ws = Ws::new("badimage");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    hands.images_fail = true;
    let run = new_run(&ws.0, &image_pipeline("local-docker"), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    assert!(hands.launched.is_empty());
    let failed: Vec<Value> = lines(&run)
        .into_iter()
        .filter(|e| e["event"] == "step_failed")
        .collect();
    assert_eq!(
        failed[0]["reason"],
        "its code image could not be read: the image record /x/widget/code.json cannot be read"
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
            "\"$CEL_ROOT/bin/cel\" checkpoint record --json -- 'widget#7'",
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

/// plan (the product agent) > build (a one-time agent).
fn two_agents() -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "plan", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"}, "returns": {"task": "text"}},
            {"id": "build", "kind": "agent", "lifespan": "one-time",
             "takes": {"task": "text"}, "returns": {"head": "sha"}}
        ]
    })
}

#[test]
fn a_handover_is_its_agents_only_with_its_step_key_whoever_sends_first() {
    let ws = Ws::new("keys");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &two_agents(), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    let plan_key = hands.key("plan", 1);

    // a forger sends first, as widget-orch (a sender's name is anyone's),
    // with no key and then a wrong one; the agent's own handover is still
    // taken, and each forgery is said once
    let plan = key(&run, "plan", 1);
    hands.send("widget-orch", &plan, r#"{"task": "forged"}"#);
    hands.send(
        "widget-orch",
        &format!("{plan}:a-guessed-key"),
        r#"{"task": "forged"}"#,
    );
    hands.hand_over(
        &run,
        "plan",
        1,
        "widget-orch",
        r#"{"task": "the real one"}"#,
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    let builder = format!("widget-{}", lane(run.id(), "build", 1));
    assert_eq!(
        did,
        [
            "plan: ignored mail m1 from widget-orch: its condition key does not carry the step's key, so it is not its agent's handover".to_string(),
            "plan: ignored mail m2 from widget-orch: its condition key does not carry the step's key, so it is not its agent's handover".into(),
            "plan returned its fields".into(),
            "moved plan > build, the next step in the file".into(),
            format!("started build (round 1): its agent {builder} is starting"),
            format!("build: its agent {builder} is up, given its step key and mailed its task"),
        ]
    );
    let st = run.state().unwrap();
    assert_eq!(
        st.steps[0].handover,
        Some(obj(json!({"task": "the real one"})))
    );

    // plan's key, now plain in the mailbox, is no key for build (a replay
    // from another step); build's key from anyone but its agent is not its
    // handover either
    let build = key(&run, "build", 1);
    hands.send(
        &builder,
        &format!("{build}:{plan_key}"),
        r#"{"head": "abc1234"}"#,
    );
    let build_key = hands.key("build", 1);
    hands.send(
        "widget-orch",
        &format!("{build}:{build_key}"),
        r#"{"head": "abc1234"}"#,
    );
    hands.hand_over(&run, "build", 1, &builder, r#"{"head": "9b7d3e0"}"#);
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did,
        [
            format!("build: ignored mail m4 from {builder}: its condition key does not carry the step's key, so it is not its agent's handover"),
            format!("build: ignored mail m5 from widget-orch: it carries the step's key, but its agent is {builder}"),
            "build returned its fields".into(),
            format!("build: its round 1 has ended, so its agent {builder} is shut down"),
            "moved build > done, the next step in the file".into(),
        ]
    );
    let st = run.state().unwrap();
    assert_eq!(st.steps[1].handover, Some(obj(json!({"head": "9b7d3e0"}))));
    assert!(pass(&ws.0, &mut cards, &mut hands, now).is_empty());
    assert!(hands.keys.is_empty(), "a key outlived its step");
}

#[test]
fn a_step_whose_key_is_lost_fails_rather_than_take_anyones_mail() {
    let ws = Ws::new("key-lost");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &two_agents(), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.keys.clear();
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did[0],
        "plan failed: its step key is not kept on this host any more, so no mail can be taken as its agent's handover"
    );
    assert_eq!(run.state().unwrap().at, Position::Park);
}

#[test]
fn a_value_is_one_word_of_a_command_and_never_code() {
    let ws = Ws::new("quoting");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "input": {"a": "text", "b": "text", "c": "text", "d": "text", "e": "text"},
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [{"id": "echo", "kind": "script", "run": "printf '%s\\0' {a} {b} {c} {d} {e}",
                   "takes": {"a": "text", "b": "text", "c": "text", "d": "text", "e": "text"}}]
    });
    // a value naming another field is that text, not that field's value
    // filled in again; quotes, substitutions, a newline and a glob are text
    let values = [
        "{b}",
        "x; touch INJECTED; echo y",
        "it's \"quoted\" '{c}'",
        "$(touch PWNED) `touch TICKED` ${HOME}",
        "two\nlines *",
    ];
    let input = obj(
        json!({"a": values[0], "b": values[1], "c": values[2], "d": values[3], "e": values[4]}),
    );
    Run::create(&ws.0, &p, "owner", input, "owner").unwrap();
    pass(&ws.0, &mut cards, &mut hands, now);
    let cmd = hands.spawned[0].cmd.clone();
    let dir = ws.0.join("sh");
    std::fs::create_dir_all(&dir).unwrap();
    let out = std::process::Command::new("bash")
        .arg("-c")
        .arg(&cmd)
        .current_dir(&dir)
        .output()
        .unwrap();
    assert!(out.status.success(), "{cmd}");
    let got: Vec<String> = String::from_utf8(out.stdout)
        .unwrap()
        .split_terminator('\0')
        .map(String::from)
        .collect();
    assert_eq!(got, values, "{cmd}");
    assert_eq!(
        std::fs::read_dir(&dir).unwrap().count(),
        0,
        "a value ran as code: {cmd}"
    );
}

#[test]
fn a_value_a_command_would_read_as_an_option_is_refused() {
    let ws = Ws::new("dash");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &kinds(), "Add a widget");
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(&run, "intake", 1, "widget-orch", r#"{"task": "x"}"#);
    pass(&ws.0, &mut cards, &mut hands, now);
    let agent = format!("widget-{}", lane(run.id(), "implement", 1));
    hands.hand_over(
        &run,
        "implement",
        1,
        &agent,
        r#"{"pr": "--upload-pack=touch#1", "head": "abc1234"}"#,
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert!(
        did[0].contains("implement returns pr as a pr that does not start with - (a command would read it as an option)"),
        "{did:?}"
    );
    assert!(hands.spawned.is_empty());
    // nor does a run start with one
    let ws2 = Ws::new("dash-input");
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"], "input": {"base": "ref"},
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [{"id": "land", "kind": "script", "run": "git push origin {base}", "takes": {"base": "ref"}}]
    });
    let e = Run::create(&ws2.0, &p, "owner", obj(json!({"base": "-f"})), "owner").unwrap_err();
    assert!(e.to_string().contains("does not start with -"), "{e}");
}

#[test]
fn a_step_whose_spend_cannot_be_read_stays_running_until_it_is() {
    let ws = Ws::new("cost-unread");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "build", "kind": "agent", "lifespan": "one-time",
             "runs_on": {"sandbox": "daytona"}, "returns": {"head": "sha"}},
            {"id": "test", "kind": "script", "run": "cargo test", "runs_on": {"sandbox": "daytona"}}
        ]
    });
    let run = new_run(&ws.0, &p, "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    let agent = hands.launched[0].agent.clone();
    hands.hand_over(&run, "build", 1, &agent, r#"{"head": "9b7d3e0"}"#);
    // an agent's: handed over, but its sandbox's spend unread - it waits
    hands.spent_fails = true;
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did,
        [format!("build has ended, but what the sandbox of {agent} spent could not be read (cel sandbox cost: the ledger is locked): it ends once that is read, tried again next tick")]
    );
    assert_eq!(run.state().unwrap().steps[0].status, StepStatus::Running);
    hands.spent_fails = false;
    hands.spent.insert(agent.clone(), 0.25);
    pass(&ws.0, &mut cards, &mut hands, now);
    let st = run.state().unwrap();
    assert_eq!(st.steps[0].status, StepStatus::Returned);
    assert!((st.steps[0].cost_usd - 0.25).abs() < 1e-9);

    // a script's: the same
    let s = hands.spawned[0].clone();
    std::fs::write(
        s.dir.join("stdout"),
        json!({"id": "sbx-1", "exit": 0, "files": []}).to_string(),
    )
    .unwrap();
    std::fs::write(s.dir.join("exit"), "0\n").unwrap();
    hands.spent_fails = true;
    pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(run.state().unwrap().steps[1].status, StepStatus::Running);
    hands.spent_fails = false;
    hands.spent.insert("sbx-1".into(), 0.5);
    pass(&ws.0, &mut cards, &mut hands, now);
    let st = run.state().unwrap();
    assert!((st.steps[1].cost_usd - 0.5).abs() < 1e-9);
    assert_eq!(st.at, Position::Done);
}

#[test]
fn a_step_in_a_sandbox_starts_only_with_the_floor_left_of_the_budget() {
    let ws = Ws::new("floor");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "prep", "kind": "script", "run": "make prep"},
            {"id": "test", "kind": "script", "run": "cargo test", "runs_on": {"sandbox": "daytona"}}
        ]
    });
    let run = new_run(&ws.0, &p, "x");
    run.append_at(
        "steward",
        now,
        &Event::Cost {
            step: None,
            usd: 4.6,
            note: None,
        },
    )
    .unwrap();
    // a step on the host spends nothing from the run: it starts
    pass(&ws.0, &mut cards, &mut hands, now);
    exits(&hands.spawned[0], 0, None);
    // USD 0.40 left: the sandbox step does not start, the run parks at its budget
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert!(
        did.contains(&"parked at limits.budget_usd on its way from prep to test: it has USD 0.40 left of its USD 5.00 budget, less than the USD 0.50 a step that runs in a sandbox starts with".to_string()),
        "{did:?}"
    );
    assert_eq!(hands.spawned.len(), 1);
    // the owner lets it go on: it starts, capped at what is left now
    cards.answer_last(by_hand("go on"));
    pass(&ws.0, &mut cards, &mut hands, now);
    assert!(
        matches!(hands.spawned[1].place, Place::Sandbox { max_usd, .. } if (max_usd - 5.4).abs() < 1e-9),
        "{:?}",
        hands.spawned[1].place
    );
}

#[test]
fn no_step_starts_once_the_ticks_time_is_spent() {
    let ws = Ws::new("time");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &two_agents(), "x");
    hands.out_of_time = true;
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now),
        ["plan starts next tick: this tick's time is spent"]
    );
    assert!(hands.mailed.is_empty());
    assert_eq!(run.state().unwrap().steps[0].status, StepStatus::Pending);
    hands.out_of_time = false;
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now),
        ["started plan (round 1): gave widget-orch its step key and mailed it its task"]
    );
}

/// plan (the product agent; 30m, then to ask) > check (a script, with the
/// default timeout).
fn timed() -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "plan", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "timeout": "30m", "unmatched": "ask",
             "takes": {"request": "text"}, "returns": {"task": "text"}},
            {"id": "check", "kind": "script", "run": "make check", "takes": {"task": "text"}}
        ]
    })
}

#[test]
fn a_step_past_its_timeout_fails_naming_it_and_the_run_waits_on_one_card() {
    let ws = Ws::new("timeout");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &timed(), "x");
    cards.log = Some(run.events_path());
    pass(&ws.0, &mut cards, &mut hands, now);
    let started = run.state().unwrap().steps[0].started_at.clone().unwrap();
    let plan_key = hands.key("plan", 1);
    // what it is handed says its timeout
    let input: Value = serde_json::from_str(
        &std::fs::read_to_string(round_dir(&run, "plan", 1).join("in.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(input["timeout"], "30m");
    assert!(
        hands.mailed[0]
            .1
            .contains("The step has a timeout of 30m from when it started"),
        "{}",
        hands.mailed[0].1
    );
    // within its timeout it runs on, however often the tick passes
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 29 * 60 + 59).is_empty());

    // past it with nothing handed over: failed, the reason naming the step
    // and its timeout, and the run goes to its unmatched. Its card cannot
    // be filed just now (a crash between the two is the same): none is
    let why = format!("plan did not hand over within its timeout of 30m (steps.plan.timeout): it started at {started}, 30m ago; its agent widget-orch is long-lived and is left running, and a handover it sends now is not taken");
    cards.fail_asks = 99;
    let did = pass(&ws.0, &mut cards, &mut hands, now + 30 * 60);
    assert_eq!(did[0], format!("plan failed: {why}"));
    assert_eq!(
        did[1],
        "moved plan > ask: plan failed, and goes to its unmatched"
    );
    assert!(
        did[2..].iter().all(|d| d == "waiting at ask; could not file its card: cel decide ask: the mailbox is locked - filed next time"),
        "{did:?}"
    );
    let st = run.state().unwrap();
    assert_eq!(
        (st.at, st.steps[0].status, st.card.as_deref()),
        (Position::Ask, StepStatus::Failed, None)
    );
    assert_eq!(st.steps[0].reason.as_deref(), Some(why.as_str()));
    assert!(cards.asked.is_empty());
    // the next pass files it: once, after the move, as a limit's card is
    cards.fail_asks = 0;
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now + 31 * 60),
        ["filed card card-1 for its wait at ask"]
    );
    for later in [32, 60, 600] {
        assert!(pass(&ws.0, &mut cards, &mut hands, now + later * 60).is_empty());
    }
    assert_eq!(cards.asked.len(), 1);
    let c = &cards.asked[0].1;
    assert!(c.happened.contains(&why), "{c:?}");
    assert_eq!(
        c.options
            .iter()
            .map(|(n, _)| n.as_str())
            .collect::<Vec<_>>(),
        ["go on", "retry", "stop"]
    );
    // its active time stopped counting when it failed: the 30m it ran
    assert_eq!(run.state().unwrap().active_secs(), 30 * 60);
    // its key went with it, and a handover it sends now is not taken
    assert!(!hands.keys.contains_key(&("plan".into(), 1)));
    hands.send(
        "widget-orch",
        &format!("{}:{plan_key}", key(&run, "plan", 1)),
        r#"{"task": "too late"}"#,
    );
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 601 * 60).is_empty());
    assert_eq!(run.state().unwrap().steps[0].status, StepStatus::Failed);

    // a person answers retry: its next round has its whole timeout again
    cards.answer_last(by_hand("retry"));
    let t2 = now + 610 * 60;
    let did = pass(&ws.0, &mut cards, &mut hands, t2);
    assert!(
        did.contains(
            &"started plan (round 2): gave widget-orch its step key and mailed it its task"
                .to_string()
        ),
        "{did:?}"
    );
    assert!(pass(&ws.0, &mut cards, &mut hands, t2 + 29 * 60).is_empty());
    hands.hand_over(&run, "plan", 2, "widget-orch", r#"{"task": "t"}"#);
    let t3 = t2 + 29 * 60;
    let did = pass(&ws.0, &mut cards, &mut hands, t3);
    assert_eq!(
        did.last().unwrap(),
        "started check (round 1): its command runs"
    );

    // a command: the default timeout, an hour; past it, it is stopped
    let s = hands.spawned[0].clone();
    let started = run.state().unwrap().steps[1].started_at.clone().unwrap();
    assert!(pass(&ws.0, &mut cards, &mut hands, t3 + 3599).is_empty());
    assert!(hands.stopped.is_empty());
    let did = pass(&ws.0, &mut cards, &mut hands, t3 + 3600);
    assert_eq!(
        did[0],
        format!("check failed: check did not end within its timeout of 1h (the default, as its pipeline sets none): it started at {started}, 1h ago; its command was stopped")
    );
    assert_eq!(hands.stopped, [(s.unit.clone(), s.dir.clone())]);
    let st = run.state().unwrap();
    assert_eq!(
        (st.at, st.steps[1].status),
        (Position::Park, StepStatus::Failed)
    );
    assert_eq!(cards.asked.len(), 2);
    assert!(pass(&ws.0, &mut cards, &mut hands, t3 + 7200).is_empty());
    assert_eq!((cards.asked.len(), hands.stopped.len()), (2, 1));
}

#[test]
fn an_owner_decision_has_no_timeout() {
    let ws = Ws::new("owner-waits");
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
    // a month on, it still waits for a person, on its one card
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 30 * 86400).is_empty());
    assert_eq!(run.state().unwrap().steps[0].status, StepStatus::Running);
    assert_eq!(cards.asked.len(), 1);
}

#[test]
fn a_sandbox_stops_its_own_command_at_the_timeout_and_the_engine_only_after() {
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "test", "kind": "script", "run": "cargo test", "timeout": "20m",
             "runs_on": {"sandbox": "daytona"}}
        ]
    });
    // its sandbox stops it at 20m, and answers: failed for its timeout,
    // with what the sandbox spent
    let ws = Ws::new("sandbox-timeout");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &p, "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    let s = hands.spawned[0].clone();
    assert!(
        matches!(
            s.place,
            Place::Sandbox {
                timeout_secs: 1200,
                ..
            }
        ),
        "{:?}",
        s.place
    );
    let started = run.state().unwrap().steps[0].started_at.clone().unwrap();
    // past its timeout, its sandbox has a while to stop it and answer
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 1260).is_empty());
    assert!(hands.stopped.is_empty());
    std::fs::write(
        s.dir.join("stdout"),
        json!({"id": "sbx-1", "error": "the command ran longer than 1200s"}).to_string(),
    )
    .unwrap();
    std::fs::write(s.dir.join("exit"), "1\n").unwrap();
    hands.spent.insert("sbx-1".into(), 0.3);
    let did = pass(&ws.0, &mut cards, &mut hands, now + 1300);
    assert_eq!(
        did[0],
        format!("test failed: test did not end within its timeout of 20m (steps.test.timeout): it started at {started}, 21m ago; its sandbox could not run it: the command ran longer than 1200s")
    );
    let st = run.state().unwrap();
    assert!((st.steps[0].cost_usd - 0.3).abs() < 1e-9);
    assert!(hands.stopped.is_empty());

    // a sandbox that never answers: stopped from here, 5m past the timeout
    let ws = Ws::new("sandbox-silent");
    let (mut cards, mut hands) = (Decide::default(), Fake::default());
    let run = new_run(&ws.0, &p, "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    let started = run.state().unwrap().steps[0].started_at.clone().unwrap();
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 1499).is_empty());
    let did = pass(&ws.0, &mut cards, &mut hands, now + 1500);
    assert_eq!(
        did[0],
        format!("test failed: test did not end within its timeout of 20m (steps.test.timeout): it started at {started}, 25m ago; its command was stopped, and what its sandbox spent could not be read")
    );
    assert_eq!(hands.stopped.len(), 1);
}

#[test]
fn a_one_time_agent_that_is_gone_fails_at_the_next_tick_without_waiting_for_its_timeout() {
    let ws = Ws::new("gone");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &two_agents(), "x");
    cards.log = Some(run.events_path());
    // the product's agent not running fails nothing: it is long-lived, its
    // mail waits for it, and its step's timeout is what ends the step
    hands.gone.insert(
        "widget-orch".into(),
        "no process of it runs on this host any more".into(),
    );
    pass(&ws.0, &mut cards, &mut hands, now);
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 60).is_empty());
    assert_eq!(run.state().unwrap().steps[0].status, StepStatus::Running);
    hands.hand_over(&run, "plan", 1, "widget-orch", r#"{"task": "t"}"#);
    pass(&ws.0, &mut cards, &mut hands, now + 60);
    let builder = format!("widget-{}", lane(run.id(), "build", 1));
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 120).is_empty());

    // build's agent is gone: failed at the next tick, an hour before its
    // timeout, to its unmatched; what is left of it goes. Its card cannot
    // be filed just now (a crash between the two is the same): none is
    let why =
        "no process of it runs on this host any more (its runtime ended, or the box restarted)";
    hands.gone.insert(builder.clone(), why.into());
    cards.fail_asks = 99;
    let did = pass(&ws.0, &mut cards, &mut hands, now + 180);
    assert_eq!(
        did[..3],
        [
            format!("build failed: its agent {builder} is gone, and it has not handed over: {why}"),
            format!("build: its round 1 has ended, so its agent {builder} is shut down"),
            "moved build > park: build failed, and goes to its unmatched".to_string(),
        ],
        "{did:?}"
    );
    let st = run.state().unwrap();
    assert_eq!(
        (st.at, st.steps[1].status, st.card.as_deref()),
        (Position::Park, StepStatus::Failed, None)
    );
    assert!(cards.asked.is_empty());
    // the next pass files it: once, and no pass after files another
    cards.fail_asks = 0;
    let did = pass(&ws.0, &mut cards, &mut hands, now + 240);
    assert_eq!(did[0], "filed card card-1 for its wait at park", "{did:?}");
    for later in [300, 3600, 36000] {
        assert!(pass(&ws.0, &mut cards, &mut hands, now + later).is_empty());
    }
    assert_eq!(cards.asked.len(), 1);
    assert!(
        cards.asked[0].1.happened.contains(&format!(
            "its step build failed: its agent {builder} is gone, and it has not handed over: {why}"
        )),
        "{:?}",
        cards.asked[0].1
    );
    // its active time stopped when it failed: plan's minute, build's two
    assert_eq!(run.state().unwrap().active_secs(), 180);

    // an agent that handed over before it went has returned: its handover
    // is what counts
    let ws = Ws::new("gone-after");
    let (mut cards, mut hands) = (Decide::default(), Fake::default());
    let run = new_run(&ws.0, &two_agents(), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(&run, "plan", 1, "widget-orch", r#"{"task": "t"}"#);
    pass(&ws.0, &mut cards, &mut hands, now);
    let builder = format!("widget-{}", lane(run.id(), "build", 1));
    hands.hand_over(&run, "build", 1, &builder, r#"{"head": "9b7d3e0"}"#);
    hands.gone.insert(builder, why.into());
    pass(&ws.0, &mut cards, &mut hands, now + 60);
    let st = run.state().unwrap();
    assert_eq!(
        (st.at, st.steps[1].status),
        (Position::Done, StepStatus::Returned)
    );
}

#[test]
fn a_one_time_agent_is_shut_down_when_its_round_ends_and_a_long_lived_one_never() {
    let ws = Ws::new("shutdown");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &two_agents(), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(&run, "plan", 1, "widget-orch", r#"{"task": "t"}"#);
    pass(&ws.0, &mut cards, &mut hands, now);
    // plan's round ended, and its agent is the product's: nothing is shut
    // down, while build's own agent is still at work
    assert!(hands.shut.is_empty());
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 30).is_empty());
    assert!(hands.shut.is_empty());

    // build hands over and the run is done - and its shutdown cannot be
    // started just now (a crash between the two is the same)
    let builder = format!("widget-{}", lane(run.id(), "build", 1));
    hands.hand_over(&run, "build", 1, &builder, r#"{"head": "9b7d3e0"}"#);
    hands.shutdown_fails = true;
    let did = pass(&ws.0, &mut cards, &mut hands, now + 60);
    assert!(
        did.contains(&format!("build: its agent {builder} could not be shut down (systemd-run could not start it) - tried again next time")),
        "{did:?}"
    );
    assert_eq!(run.state().unwrap().at, Position::Done);
    assert!(hands.shut.is_empty());
    // the next tick shuts it down, though the run is finished - once
    hands.shutdown_fails = false;
    hands.shutdown_holds = true;
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now + 120),
        [format!(
            "build: its round 1 has ended, so its agent {builder} is shut down"
        )]
    );
    assert_eq!(
        hands.shut,
        [Shutdown {
            product: "widget".into(),
            lane: lane(run.id(), "build", 1),
            agent: builder.clone(),
            dir: round_dir(&run, "build", 1).join("end"),
            unit: hands.shut[0].unit.clone(),
            keep_sandbox: false,
        }]
    );
    assert!(
        hands.shut[0].unit.ends_with("-build-1-end"),
        "{}",
        hands.shut[0].unit
    );
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 180).is_empty());
    // it left something behind: said once, and the product's agent told
    ends(
        &hands.shut[0].dir,
        1,
        "its sandbox sbx-1 is kept: its work is not all saved\n",
    );
    let left = format!("its agent {builder} was not shut down completely: its sandbox sbx-1 is kept: its work is not all saved");
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now + 200),
        [format!("build: {left}")]
    );
    let (to, text) = hands.mailed.last().unwrap();
    assert_eq!(to, "widget-orch");
    assert!(
        text.contains(&format!("build's agent {builder} (round 1) was not shut down completely when its step ended: its sandbox sbx-1 is kept")),
        "{text}"
    );
    let mails = hands.mailed.len();
    for later in [260, 600, 6000] {
        assert!(pass(&ws.0, &mut cards, &mut hands, now + later).is_empty());
    }
    assert_eq!((hands.shut.len(), hands.mailed.len()), (1, mails));
    assert!(run.dir().join("agents-ended").is_file());

    // a one-time agent whose step timed out is shut down too
    let ws = Ws::new("shutdown-timeout");
    let (mut cards, mut hands) = (Decide::default(), Fake::default());
    let run = new_run(&ws.0, &two_agents(), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(&run, "plan", 1, "widget-orch", r#"{"task": "t"}"#);
    pass(&ws.0, &mut cards, &mut hands, now);
    let builder = format!("widget-{}", lane(run.id(), "build", 1));
    let started = run.state().unwrap().steps[1].started_at.clone().unwrap();
    let did = pass(&ws.0, &mut cards, &mut hands, now + 3600);
    assert_eq!(
        did[..2],
        [
            format!("build failed: build did not hand over within its timeout of 1h (the default, as its pipeline sets none): it started at {started}, 1h ago; its agent {builder} is shut down"),
            format!("build: its round 1 has ended, so its agent {builder} is shut down"),
        ]
    );
    assert_eq!(hands.shut.len(), 1);
    assert_eq!(hands.shut[0].agent, builder);
    assert_eq!(run.state().unwrap().at, Position::Park);
    // a retry is a new agent, shut down on its own when its round ends
    cards.answer_last(by_hand("retry"));
    pass(&ws.0, &mut cards, &mut hands, now + 3700);
    let second = format!("widget-{}", lane(run.id(), "build", 2));
    assert_eq!(hands.launched.last().unwrap().agent, second);
    assert_eq!(hands.shut.len(), 1, "a running round's agent was shut down");
}

#[test]
fn a_one_time_agents_launch_holds_no_tick_and_a_later_tick_takes_its_result() {
    let ws = Ws::new("launch");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &two_agents(), "x");
    hands.launch_holds = true;
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(&run, "plan", 1, "widget-orch", r#"{"task": "t"}"#);
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    let builder = format!("widget-{}", lane(run.id(), "build", 1));
    // its launch is started, and the pass is over: the step runs, its
    // agent not yet given a key or a task
    assert_eq!(
        did.last().unwrap(),
        &format!("started build (round 1): its agent {builder} is starting")
    );
    assert_eq!(run.state().unwrap().steps[1].status, StepStatus::Running);
    assert_eq!(hands.launched.len(), 1);
    assert!(hands.launched[0].unit.ends_with("-build-1-launch"));
    assert!(!hands.keys.contains_key(&("build".into(), 1)));
    assert!(hands.mailed.iter().all(|(to, _)| to != &builder));
    // while it starts, a tick has nothing to do - and does not take it for
    // gone, whatever the roster says of an agent not yet up
    hands
        .gone
        .insert(builder.clone(), "no process of it runs".into());
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 30).is_empty());
    hands.gone.clear();
    // it is up: the next tick gives it its step key and mails it its task
    ends(&hands.launched[0].dir, 0, "");
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now + 60),
        [format!(
            "build: its agent {builder} is up, given its step key and mailed its task"
        )]
    );
    assert_eq!(hands.key("build", 1).len(), 32);
    let (to, task) = hands.mailed.last().unwrap();
    assert_eq!(to, &builder);
    assert!(
        task.contains("The step has a timeout of 1h from when it started")
            && task.contains("You are made for this step alone")
            && task.contains(
                "Any other file in that folder, in no git worktree, is deleted and kept nowhere"
            )
            && task.contains(&format!("refs/cel-step/{builder}/")),
        "{task}"
    );
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 90).is_empty());
    assert_eq!(hands.launched.len(), 1, "it was launched again");
    hands.hand_over(&run, "build", 1, &builder, r#"{"head": "9b7d3e0"}"#);
    pass(&ws.0, &mut cards, &mut hands, now + 120);
    assert_eq!(run.state().unwrap().at, Position::Done);
}

#[test]
fn a_launch_that_fails_fails_its_step_with_the_launchs_reason() {
    let now = t0();
    // how its launch ended: its exit code and last words; or a pid that is
    // no process any more; or nothing at all, two minutes on
    enum How {
        Exit(i32, &'static str),
        Gone,
        Never,
    }
    for (n, how, why) in [
        (
            1,
            How::Exit(
                1,
                "cel agent start --sandbox: no sandbox was made on daytona\n",
            ),
            "cel agent start exited 1: cel agent start --sandbox: no sandbox was made on daytona",
        ),
        (
            2,
            How::Exit(124, ""),
            "cel agent start gave no answer in 3m, so it was stopped",
        ),
        (
            3,
            How::Gone,
            "its launch ended without saying how (the box restarted, or it was killed)",
        ),
        (
            4,
            How::Never,
            "its launch never started (120s after it was asked for)",
        ),
    ] {
        let ws = Ws::new(&format!("launch-fails-{n}"));
        let (mut cards, mut hands) = (Decide::default(), Fake::default());
        let run = new_run(&ws.0, &two_agents(), "x");
        cards.log = Some(run.events_path());
        hands.launch_holds = true;
        pass(&ws.0, &mut cards, &mut hands, now);
        hands.hand_over(&run, "plan", 1, "widget-orch", r#"{"task": "t"}"#);
        pass(&ws.0, &mut cards, &mut hands, now);
        let builder = format!("widget-{}", lane(run.id(), "build", 1));
        let dir = hands.launched[0].dir.clone();
        let mut at = now + 60;
        match how {
            How::Exit(code, said) => ends(&dir, code, said),
            // above any pid the box gives out
            How::Gone => std::fs::write(dir.join("pid"), "4999999\n").unwrap(),
            How::Never => {
                assert!(pass(&ws.0, &mut cards, &mut hands, now + 120).is_empty());
                at = now + 121;
            }
        }
        let did = pass(&ws.0, &mut cards, &mut hands, at);
        // failed with the launch's reason, to its unmatched, with one card;
        // whatever the launch left behind is shut down
        let reason = format!("its agent {builder} could not be started: {why}");
        assert_eq!(did[0], format!("build failed: {reason}"), "{did:?}");
        let st = run.state().unwrap();
        assert_eq!(
            (st.at, st.steps[1].status),
            (Position::Park, StepStatus::Failed)
        );
        assert_eq!(cards.asked.len(), 1);
        assert!(
            cards.asked[0].1.happened.contains(&reason),
            "{:?}",
            cards.asked[0].1
        );
        assert_eq!(hands.shut.len(), 1);
        assert!(hands.mailed.iter().all(|(to, _)| to != &builder));
        assert!(pass(&ws.0, &mut cards, &mut hands, at + 60).is_empty());
        assert_eq!(cards.asked.len(), 1);
    }
}

/// plan > build, a one-time agent with the shortest timeout there is, its
/// launch still running when the first pass of `run` is over -> (the run,
/// build's agent, its launch's folder).
fn slow_launch(
    ws: &Path,
    cards: &mut Decide,
    hands: &mut Fake,
    now: i64,
) -> (Run, String, PathBuf) {
    let mut p = two_agents();
    p["steps"][1]["timeout"] = json!("1m");
    let run = new_run(ws, &p, "x");
    hands.launch_holds = true;
    pass(ws, cards, hands, now);
    hands.hand_over(&run, "plan", 1, "widget-orch", r#"{"task": "t"}"#);
    pass(ws, cards, hands, now);
    let builder = format!("widget-{}", lane(run.id(), "build", 1));
    let ldir = hands.launched[0].dir.clone();
    // `cel agent start` is a process that is there (this one)
    std::fs::write(ldir.join("pid"), format!("{}\n", std::process::id())).unwrap();
    (run, builder, ldir)
}

#[test]
fn a_one_time_agent_is_shut_down_only_once_its_launch_has_ended() {
    let ws = Ws::new("shutdown-launching");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let (run, builder, ldir) = slow_launch(&ws.0, &mut cards, &mut hands, now);
    // its timeout passes under its launch: the step fails, and nothing is
    // shut down - `cel agent start` may yet make the agent
    let did = pass(&ws.0, &mut cards, &mut hands, now + 60);
    assert!(
        did[0].starts_with(
            "build failed: build did not hand over within its timeout of 1m (steps.build.timeout)"
        ),
        "{did:?}"
    );
    assert_eq!(run.state().unwrap().at, Position::Park);
    assert!(hands.shut.is_empty(), "shut down under its launch: {did:?}");
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 120).is_empty());
    assert!(hands.shut.is_empty(), "shut down under its launch");
    assert!(!round_dir(&run, "build", 1).join("end").exists());
    // the launch ends, the agent made: now it is shut down, never tasked
    ends(&ldir, 0, "");
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now + 150),
        [format!(
            "build: its round 1 has ended, so its agent {builder} is shut down"
        )]
    );
    assert_eq!(hands.shut.len(), 1);
    assert_eq!(hands.shut[0].agent, builder);
    assert!(hands.mailed.iter().all(|(to, _)| to != &builder));
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 210).is_empty());
    assert_eq!(hands.shut.len(), 1);

    // a pid still there longer than a launch can run is another process's
    // (the box restarted): the shutdown waits on it no longer
    let ws = Ws::new("shutdown-launch-pid");
    let (mut cards, mut hands) = (Decide::default(), Fake::default());
    let (_run, builder, _ldir) = slow_launch(&ws.0, &mut cards, &mut hands, now);
    pass(&ws.0, &mut cards, &mut hands, now + 60);
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 330).is_empty());
    assert!(hands.shut.is_empty());
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now + 331),
        [format!(
            "build: its round 1 has ended, so its agent {builder} is shut down"
        )]
    );
    assert_eq!(hands.shut.len(), 1);
}

#[test]
fn a_shutdown_that_is_lost_is_started_again_and_one_that_ran_is_not() {
    let ws = Ws::new("shutdown-lost");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = new_run(&ws.0, &two_agents(), "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(&run, "plan", 1, "widget-orch", r#"{"task": "t"}"#);
    pass(&ws.0, &mut cards, &mut hands, now);
    let builder = format!("widget-{}", lane(run.id(), "build", 1));
    hands.hand_over(&run, "build", 1, &builder, r#"{"head": "9b7d3e0"}"#);
    hands.shutdown_holds = true;
    pass(&ws.0, &mut cards, &mut hands, now + 60);
    assert_eq!(hands.shut.len(), 1);
    let end = hands.shut[0].dir.clone();
    // it never started (a crash came before it was): started again, and
    // nobody is told yet
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 180).is_empty());
    let never = "its shutdown never started (120s after it was asked for)";
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now + 181),
        [format!(
            "build: {never}, so its agent {builder} is shut down again"
        )]
    );
    assert_eq!(hands.shut.len(), 2);
    // the box restarted under the second: started a third time, the last
    let killed = "its shutdown ended without saying how (the box restarted, or it was killed)";
    std::fs::write(end.join("pid"), "4999999\n").unwrap();
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now + 240),
        [format!(
            "build: {killed}, so its agent {builder} is shut down again"
        )]
    );
    assert_eq!(hands.shut.len(), 3);
    assert!(
        !end.join("pid").exists(),
        "the lost shutdown's pid was left"
    );
    assert!(hands
        .mailed
        .iter()
        .all(|(_, t)| !t.contains("not shut down completely")));
    // lost again: said once, the product's agent told, and no fourth
    std::fs::write(end.join("pid"), "4999999\n").unwrap();
    let left = format!("{killed} - at the last of its 3 starts");
    assert_eq!(
        pass(&ws.0, &mut cards, &mut hands, now + 300),
        [format!(
            "build: its agent {builder} was not shut down completely: {left}"
        )]
    );
    let (to, text) = hands.mailed.last().unwrap();
    assert_eq!(to, "widget-orch");
    assert!(text.contains(&left), "{text}");
    let mails = hands.mailed.len();
    for later in [360, 600, 6000] {
        assert!(pass(&ws.0, &mut cards, &mut hands, now + later).is_empty());
    }
    assert_eq!((hands.shut.len(), hands.mailed.len()), (3, mails));
}

/// THE OWNER'S END NEVER LOSES SPEND: a sandbox script running when he ends
/// the run is not stopped from the host (that would lose what its sandbox
/// spent): its sandbox ends it, at its timeout at the latest, and its spend
/// is read and recorded as for any round, before the run goes to done.
#[test]
fn an_owner_ended_run_keeps_what_its_running_sandbox_script_spent() {
    let ws = Ws::new("end-spend");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "test", "kind": "script", "run": "cargo test", "runs_on": {"sandbox": "daytona"}},
            {"id": "land", "kind": "script", "run": "cel pr land x"}
        ]
    });
    let run = new_run(&ws.0, &p, "x");
    pass(&ws.0, &mut cards, &mut hands, now);
    let s = hands.spawned[0].clone();
    end(&run, now, "card-9", "shell", "the ff app asked to stop it").unwrap();
    // still running, and not stopped from the host
    pass(&ws.0, &mut cards, &mut hands, now);
    assert!(hands.stopped.is_empty(), "{:?}", hands.stopped);
    assert_eq!(run.state().unwrap().steps[0].status, StepStatus::Running);
    // its sandbox ends it, having spent USD 0.40: recorded, then done
    std::fs::write(
        s.dir.join("stdout"),
        json!({"id": "sbx-1", "exit": 137, "files": []}).to_string(),
    )
    .unwrap();
    std::fs::write(s.dir.join("exit"), "0\n").unwrap();
    hands.spent.insert("sbx-1".into(), 0.4);
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    let st = run.state().unwrap();
    assert!((st.steps[0].cost_usd - 0.4).abs() < 1e-9, "{did:?}");
    assert_eq!(st.at, Position::Done);
    assert_eq!(hands.spawned.len(), 1, "land started after the owner's end");
}

/// A STEP WHOSE SHARED AGENT THE BOX DOES NOT DECLARE QUEUES NO JOB
/// (docs/shared-agents.md): a run that reaches it - the box's file dropped
/// the agent after the run was made - gives no one a step key, mails no
/// task, queues nothing for a dispatcher and launches nothing; the step
/// fails saying why, and the run waits at its unmatched on one card that
/// says it too.
#[test]
fn a_step_whose_shared_agent_the_box_does_not_declare_queues_nothing_and_its_run_waits_on_one_card()
{
    let ws = Ws::new("shared");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "implement", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"}, "returns": {"pr": "pr", "head": "sha"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "shared:reviewer",
             "takes": {"pr": "pr", "head": "sha"}, "returns": {"verdict": "approved|changes"}},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}", "takes": {"pr": "pr"}}
        ]
    });
    let run = new_run(&ws.0, &p, "Add a widget");
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.hand_over(
        &run,
        "implement",
        1,
        "widget-orch",
        &json!({"pr": "widget#7", "head": H1}).to_string(),
    );
    cards.log = Some(run.events_path());
    let why = "\"shared:reviewer\" is not a shared agent of this box (declared in /box/cel/shared/agents.yaml: none): declare it in that file (docs/shared-agents.md), or use owner: product-agent";
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did,
        [
            "implement returned its fields".to_string(),
            "moved implement > review, the next step in the file".into(),
            format!("started review (round 1), and it failed: {why}"),
            "moved review > park: review failed, and goes to its unmatched".into(),
            "filed card card-1 for its wait at park".into(),
            "told widget-orch it is parked with it".into(),
        ]
    );
    assert!(hands.launched.is_empty() && hands.spawned.is_empty());
    assert!(
        !ws.0.join(".cel/shared").exists(),
        "a job was queued for an agent the box does not declare"
    );
    assert!(lines(&run).iter().all(|e| e["event"] != "step_queued"));
    assert_eq!(
        hands.mailed.len(),
        1,
        "only implement's task: {:?}",
        hands.mailed
    );
    assert!(!hands.keys.contains_key(&("review".into(), 1)));
    let st = run.state().unwrap();
    assert_eq!(
        (st.at, st.steps[1].status),
        (Position::Park, StepStatus::Failed)
    );
    assert!(
        cards.asked[0]
            .1
            .happened
            .contains(&format!("its step review failed: {why}")),
        "{:?}",
        cards.asked[0].1
    );
    assert!(pass(&ws.0, &mut cards, &mut hands, now + 60).is_empty());
    assert_eq!((cards.asked.len(), hands.launched.len()), (1, 0));
}

/// A run of one sandboxed implement step: its intake named the task, the
/// base the run starts from and - when `owned` - the files the change may
/// touch. The step takes those and returns `returns`.
fn sandboxed_run(ws: &Path, owned: bool, returns: Value) -> Run {
    let mut input = json!({"task": "text", "base_ref": "ref"});
    let mut takes = json!({"task": "text", "base_ref": "ref"});
    let mut given = json!({"task": "Add a widget", "base_ref": "main"});
    if owned {
        input["owned_files"] = json!("glob[]");
        takes["owned_files"] = json!("glob[]");
        given["owned_files"] = json!(["src/widget/**"]);
    }
    let p = json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "input": input,
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "profile": "opus",
             "runs_on": {"sandbox": "daytona", "image": "code"},
             "takes": takes, "returns": returns}
        ]
    });
    Run::create(ws, &p, "owner", obj(given), "owner").unwrap()
}

fn implement_returns() -> Value {
    json!({"pr": "pr", "branch": "ref", "head": "sha", "summary": "text"})
}

/// Hands implement's round 1 over from its agent, which is `lane`'s agent.
fn hand_implement_over(hands: &mut Fake, run: &Run, handed: &Value) -> String {
    let agent = format!("widget-{}", lane(run.id(), "implement", 1));
    hands.hand_over(run, "implement", 1, &agent, &handed.to_string());
    agent
}

#[test]
fn a_sandboxed_step_is_launched_on_its_runs_branch_from_the_base_its_run_names() {
    let ws = Ws::new("run-branch");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = sandboxed_run(&ws.0, true, implement_returns());
    pass(&ws.0, &mut cards, &mut hands, now);
    let l = &hands.launched[0];
    assert_eq!(
        l.sandbox_branch.as_deref(),
        Some("pipeline/".to_string() + run.id()).as_deref()
    );
    assert_eq!(l.base_ref.as_deref(), Some("main"));
}

#[test]
fn a_sandboxed_step_that_hands_over_has_its_branch_brought_out_and_its_pr_is_the_engines() {
    let ws = Ws::new("bring-out");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = sandboxed_run(&ws.0, true, implement_returns());
    pass(&ws.0, &mut cards, &mut hands, now);
    let branch = format!("pipeline/{}", run.id());
    let agent = hand_implement_over(
        &mut hands,
        &run,
        &json!({"pr": "widget#99", "branch": branch, "head": "1".repeat(40), "summary": "Add the widget"}),
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(did[0], "implement returned its fields", "{did:?}");
    // the PR is the one the engine brought out, not the agent's
    let ret = lines(&run)
        .into_iter()
        .find(|l| l["event"] == "step_returned")
        .unwrap();
    assert_eq!(ret["handover"]["pr"], "widget#12");
    assert_eq!(ret["handover"]["head"], BROUGHT_HEAD);
    assert_eq!(ret["handover"]["branch"], branch.as_str());
    assert_eq!(hands.brought_out.len(), 1);
    let b = &hands.brought_out[0];
    assert_eq!(b.branch, branch);
    assert_eq!(b.agent, agent);
    assert_eq!(b.base.as_deref(), Some("main"));
    assert_eq!(b.allow, ["src/widget/**"]);
    assert_eq!(b.title, "Add a widget");
    assert!(std::fs::read_to_string(&b.body)
        .unwrap()
        .contains("Add the widget"));
}

#[test]
fn a_sandboxed_handover_naming_another_branch_fails_as_the_wrong_branch_and_brings_nothing_out() {
    let ws = Ws::new("wrong-branch");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = sandboxed_run(&ws.0, true, implement_returns());
    pass(&ws.0, &mut cards, &mut hands, now);
    hand_implement_over(
        &mut hands,
        &run,
        &json!({"pr": "widget#99", "branch": "main", "head": "1".repeat(40), "summary": "x"}),
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    let branch = format!("pipeline/{}", run.id());
    assert_eq!(
        did[0],
        format!("implement failed: its branch could not be brought out: wrong branch: its handover names main, but the run's branch is {branch}")
    );
    assert!(hands.brought_out.is_empty(), "a branch was brought out");
}

#[test]
fn a_branch_with_no_commits_fails_the_step_naming_it_and_keeps_its_sandbox() {
    let ws = Ws::new("no-commits");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = sandboxed_run(&ws.0, true, implement_returns());
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.bring_out_answer = Some(Err(
        "no commits: pipeline/x has none beyond origin/main in sandbox sbx-1".into(),
    ));
    hand_implement_over(
        &mut hands,
        &run,
        &json!({"pr": "widget#99", "branch": format!("pipeline/{}", run.id()), "head": "1".repeat(40), "summary": "x"}),
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did[0],
        "implement failed: its branch could not be brought out: no commits: pipeline/x has none beyond origin/main in sandbox sbx-1"
    );
    assert_eq!(run.state().unwrap().at, Position::Park);
    // its sandbox is kept, not destroyed with its agent: the work stays in it
    pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(hands.shut.len(), 1);
    assert!(hands.shut[0].keep_sandbox, "the sandbox would be destroyed");
}

#[test]
fn a_bring_out_that_collect_refuses_fails_the_step_in_its_words_and_keeps_its_sandbox() {
    let ws = Ws::new("refused");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = sandboxed_run(&ws.0, true, implement_returns());
    pass(&ws.0, &mut cards, &mut hands, now);
    hands.bring_out_answer = Some(Err(
        "refused: paths outside the allowed set (src/widget/**): docs/a.md (not allowed)".into(),
    ));
    hand_implement_over(
        &mut hands,
        &run,
        &json!({"pr": "widget#99", "branch": format!("pipeline/{}", run.id()), "head": "1".repeat(40), "summary": "x"}),
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did[0],
        "implement failed: its branch could not be brought out: refused: paths outside the allowed set (src/widget/**): docs/a.md (not allowed)"
    );
    pass(&ws.0, &mut cards, &mut hands, now);
    assert!(hands.shut[0].keep_sandbox, "the sandbox would be destroyed");
}

#[test]
fn a_sandboxed_step_whose_run_names_no_owned_files_brings_nothing_out_and_says_so() {
    let ws = Ws::new("no-allow");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = sandboxed_run(&ws.0, false, implement_returns());
    pass(&ws.0, &mut cards, &mut hands, now);
    hand_implement_over(
        &mut hands,
        &run,
        &json!({"pr": "widget#99", "branch": format!("pipeline/{}", run.id()), "head": "1".repeat(40), "summary": "x"}),
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(
        did[0],
        "implement failed: its branch could not be brought out: no allow-list: its takes name no owned_files, so the paths its change may touch are not named"
    );
    assert!(hands.brought_out.is_empty(), "a branch was brought out");
}

#[test]
fn a_sandboxed_step_that_returns_no_pr_brings_no_branch_out() {
    let ws = Ws::new("no-pr");
    let (mut cards, mut hands, now) = (Decide::default(), Fake::default(), t0());
    let run = sandboxed_run(&ws.0, true, json!({"summary": "text"}));
    pass(&ws.0, &mut cards, &mut hands, now);
    hand_implement_over(
        &mut hands,
        &run,
        &json!({"summary": "Checked the dashboard"}),
    );
    let did = pass(&ws.0, &mut cards, &mut hands, now);
    assert_eq!(did[0], "implement returned its fields", "{did:?}");
    assert!(hands.brought_out.is_empty(), "a branch was brought out");
}
