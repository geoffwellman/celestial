//! THE DOCUMENTED EXAMPLE WALKS TO ITS END (docs/pipelines.md "An example").
//! Its YAML is read the way the page shows it and checked against a box that
//! declares the reviewer and QA agent the example names. A run of it is then
//! driven through the run engine and the box's dispatcher with stand-in
//! agents: each agent hands over what its step returns, the shared reviewer
//! and QA agent each get a job from the dispatcher, the checkpoint and land
//! commands answer. Nothing starts a real agent or command.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use cel_pipeline::engine::{tick, Answer, CardAsk, Cards};
use cel_pipeline::jobs::{self, Dispatch, JobLaunch};
use cel_pipeline::recurring::{AgentNow, Review, Reviewed, Runtime};
use cel_pipeline::shared::{Declared, SharedAgent, SharedKind};
use cel_pipeline::steps::{
    handover_key, BringOut, BroughtOut, Hands, JobEnd, KeyAt, Launch, Mail, Shutdown, Spawn, Spent,
    StepKey,
};
use cel_pipeline::{check_declared, yaml_json, Position, Run};
use serde_json::{json, Map, Value};

/// The head the implement step's branch is brought out at.
const HEAD: &str = "4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182";
const PRODUCT: &str = "celestial";

fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

/// The example's YAML, as docs/pipelines.md shows it: the first yaml block
/// after the example's heading.
fn documented_example() -> String {
    let page = std::fs::read_to_string(root().join("docs/pipelines.md")).unwrap();
    let at = page
        .find("## An example: Celestial's own pipeline")
        .expect("the example's heading");
    let rest = &page[at..];
    let open = rest.find("```yaml\n").expect("the example's yaml") + "```yaml\n".len();
    let body = &rest[open..];
    let close = body.find("\n```").expect("the example's end");
    body[..close + 1].to_string()
}

/// The example as the file reads: its YAML as JSON, through the same reader
/// cel uses (lib/yaml.sh).
fn example_doc(dir: &Path) -> Value {
    std::env::set_var("CEL_ROOT", root().canonicalize().unwrap());
    let file = dir.join(format!("{PRODUCT}.yaml"));
    std::fs::write(&file, documented_example()).unwrap();
    yaml_json(&file).unwrap_or_else(|e| panic!("{e}"))
}

/// The box's declaration the example is checked against: a reviewer and a
/// QA agent, as docs/shared-agents.md declares them.
fn the_box(data: &Path) -> Declared {
    Declared {
        file: data.join("cel/shared/agents.yaml"),
        agents: Ok(vec![
            SharedAgent {
                name: "reviewer".into(),
                kind: SharedKind::Reviewer,
                focus: None,
                about: None,
                concurrency: 1,
            },
            SharedAgent {
                name: "qa".into(),
                kind: SharedKind::Qa,
                focus: Some("browser".into()),
                about: None,
                concurrency: 1,
            },
        ]),
    }
}

/// `cel decide`, faked: nothing is asked of anyone.
struct NoCards;

impl Cards for NoCards {
    fn ask(&mut self, _: &CardAsk) -> Result<String, String> {
        Ok("card-1".into())
    }
    fn answer(&mut self, _: &str) -> Result<Answer, String> {
        Ok(Answer::Open)
    }
    fn tell(&mut self, _: &str, _: &str) -> Result<(), String> {
        Ok(())
    }
}

/// A value of a field's type, as a stand-in agent returns it: a choice its
/// first word, a branch the run's own, a list empty (or holding one
/// criterion where the step takes criteria).
fn sample(field: &str, ty: &str, run: &str) -> Value {
    if let Some(list) = ty.strip_suffix("[]") {
        return match list {
            "criterion" => json!([{"id": "a1", "text": "the criterion holds"}]),
            "glob" => json!(["tools/dash/**"]),
            _ => json!([]),
        };
    }
    if ty.contains('|') {
        return json!(ty.split('|').next().unwrap());
    }
    match ty {
        "number" => json!(1),
        "pr" => json!("celestial#12"),
        "sha" => json!(HEAD),
        "ref" if field == "branch" => json!(format!("pipeline/{run}")),
        "ref" => json!("main"),
        _ => json!("stand-in"),
    }
}

/// The box's hands, as stand-in agents: every step's agent hands over what
/// its step returns, its job's session is up at once, and the commands end
/// at once with the answers a checkpoint and land give.
struct StandIns {
    /// Each step's returns, by step id, from the example.
    returns: HashMap<String, Map<String, Value>>,
    declared: Declared,
    wss: Vec<(String, PathBuf)>,
    launched: Vec<JobLaunch>,
    mailbox: Vec<(String, Mail)>,
    /// The agent each step key was kept for, by (run, step, round).
    agent_of: HashMap<(String, String, u32), String>,
    keys: HashMap<(String, String, u32), String>,
}

impl StandIns {
    fn new(doc: &Value, declared: Declared, ws: PathBuf) -> StandIns {
        let returns = doc["steps"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| {
                let r = s["returns"].as_object().cloned().unwrap_or_default();
                (s["id"].as_str().unwrap().to_string(), r)
            })
            .collect();
        StandIns {
            returns,
            declared,
            wss: vec![(PRODUCT.into(), ws)],
            launched: Vec::new(),
            mailbox: Vec::new(),
            agent_of: HashMap::new(),
            keys: HashMap::new(),
        }
    }

    /// The step's handover, mailed to the product's orchestrator from the
    /// agent the step's key was kept for.
    fn hand_over(&mut self, run: &str, step: &str, round: u32) {
        let at = (run.to_string(), step.to_string(), round);
        let (Some(key), Some(from)) = (self.keys.get(&at), self.agent_of.get(&at)) else {
            return;
        };
        let fp = format!("{}:{key}", handover_key(PRODUCT, run, step, round));
        let mut msg = Map::new();
        for (field, ty) in &self.returns[step] {
            msg.insert(field.clone(), sample(field, ty.as_str().unwrap(), run));
        }
        let id = format!("m{}", self.mailbox.len() + 1);
        self.mailbox.push((
            format!("{PRODUCT}-orch"),
            Mail {
                id,
                fp,
                from: from.clone(),
                message: Value::Object(msg).to_string(),
            },
        ));
    }
}

impl Hands for StandIns {
    fn bring_out(&mut self, _: &BringOut) -> Result<BroughtOut, String> {
        Ok(BroughtOut {
            pr: "celestial#12".into(),
            head: HEAD.into(),
        })
    }
    fn launch(&mut self, l: &Launch) -> Result<(), String> {
        std::fs::create_dir_all(&l.dir).unwrap();
        std::fs::write(l.dir.join("exit"), "0\n").unwrap();
        Ok(())
    }
    fn image(&mut self, _: &str, _: &str) -> Result<Option<cel_pipeline::StepImage>, String> {
        Ok(None)
    }
    fn gone(&mut self, _: &StepKey) -> Option<String> {
        None
    }
    fn shut_down(&mut self, s: &Shutdown) -> Result<(), String> {
        std::fs::create_dir_all(&s.dir).unwrap();
        std::fs::write(s.dir.join("exit"), "0\n").unwrap();
        Ok(())
    }
    fn stop(&mut self, _: &str, _: &Path) -> Result<(), String> {
        Ok(())
    }
    fn mail(&mut self, _: &str, _: &str) -> Result<(), String> {
        Ok(())
    }
    fn keep_key(&mut self, k: &StepKey, key: &str) -> Result<KeyAt, String> {
        let at = (k.run.clone(), k.step.clone(), k.round);
        self.agent_of.insert(at.clone(), k.agent.clone());
        self.keys.insert(at, key.to_string());
        let answer = match k.sandbox {
            Some(_) => KeyAt::Sandbox(format!("/cel/state/step-key.{}.{}", k.step, k.round)),
            None => KeyAt::Host,
        };
        // the stand-in agent hands over at once, as its step's agent would
        self.hand_over(&k.run.clone(), &k.step.clone(), k.round);
        Ok(answer)
    }
    fn kept_key(&mut self, k: &StepKey) -> Result<Option<String>, String> {
        Ok(self
            .keys
            .get(&(k.run.clone(), k.step.clone(), k.round))
            .cloned())
    }
    fn forget_key(&mut self, k: &StepKey) {
        self.keys.remove(&(k.run.clone(), k.step.clone(), k.round));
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
        if s.cmd.contains("checkpoint record") {
            let call =
                json!({"call": "land", "score": 3, "floors": [], "process": [], "points": []});
            std::fs::write(s.dir.join("stdout"), format!("{call}\n")).unwrap();
        }
        std::fs::write(s.dir.join("exit"), "0\n").unwrap();
        Ok(())
    }
    fn touches(&mut self, _: &str, _: &[String]) -> Result<Option<(String, String)>, String> {
        // the change touches the dashboard, so QA runs
        Ok(Some(("tools/dash/**".into(), "tools/dash/app.tsx".into())))
    }
    fn spent(&mut self, _: &Spent) -> Result<f64, String> {
        Ok(0.0)
    }
    fn out_of_time(&mut self) -> bool {
        false
    }
    fn declared(&mut self) -> Declared {
        self.declared.clone()
    }
    fn job_runtime(&mut self, _: &str, seq: u32) -> Option<Runtime> {
        let l = self.launched.iter().find(|l| l.seq == seq)?;
        let alias = match &l.focus {
            Some(f) => format!("{}-pr-{}-qa-{f}", l.repo, l.pr),
            None => format!("{}-pr-{}-review", l.repo, l.pr),
        };
        Some(Runtime {
            pid: 4242,
            start: "1001".into(),
            inbox: alias,
            session: None,
        })
    }
    fn job_gone(&mut self, _: &str, _: u32, _: &(i64, String)) -> AgentNow {
        AgentNow::Working
    }
    fn job_reviewed(&mut self, _: &Review, _: &str, _: i64) -> Result<Reviewed, String> {
        Err("no PR text is read here".into())
    }
    fn end_job(&mut self, e: &JobEnd) -> Result<(), String> {
        let l = self
            .launched
            .iter()
            .find(|l| l.seq == e.seq && l.product == e.product)
            .unwrap();
        let _ = std::fs::remove_dir_all(jobs::job_dir(&l.ws, &e.name, &e.product, e.seq));
        std::fs::create_dir_all(&e.dir).unwrap();
        std::fs::write(e.dir.join("exit"), "0\n").unwrap();
        Ok(())
    }
}

impl Dispatch for StandIns {
    fn workspaces(&mut self) -> Result<Vec<(String, PathBuf)>, String> {
        Ok(self.wss.clone())
    }
    fn admit(&mut self) -> Result<(), String> {
        Ok(())
    }
    fn launch(&mut self, l: &JobLaunch) -> Result<(), String> {
        std::fs::create_dir_all(l.dir.parent().unwrap().join("job/review")).unwrap();
        std::fs::create_dir_all(&l.dir).unwrap();
        std::fs::write(l.dir.join("exit"), "0\n").unwrap();
        self.launched.push(l.clone());
        Ok(())
    }
    fn memory(&mut self, ws: &Path, name: &str, product: &str) -> Result<(), String> {
        let f = jobs::memory_file(ws, name, product);
        if !f.exists() {
            std::fs::write(
                f,
                format!("# Memory of shared:{name} for {product}\n\n## Conventions\n"),
            )
            .unwrap();
        }
        Ok(())
    }
    fn left(&mut self) -> std::time::Duration {
        std::time::Duration::MAX
    }
}

/// One pass of the run engine on the example's runs.
fn pass(ws: &Path, h: &mut StandIns, now: i64) {
    let r = tick(ws, Some(PRODUCT), &mut NoCards, h, &mut || now, 20).unwrap();
    for (_, _, d) in r.runs {
        d.unwrap_or_else(|e| panic!("{e}"));
    }
}

/// One pass of the box's dispatcher: each shared job it can launch.
fn dispatch(h: &mut StandIns, now: i64) {
    let d = h.declared.clone();
    for (_, did) in jobs::tick(&d, h, now).unwrap() {
        did.unwrap_or_else(|e| panic!("{e}"));
    }
}

#[test]
fn the_documented_example_is_valid_against_the_box_and_walks_to_its_end() {
    let dir = std::env::temp_dir().join(format!("cel-example-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let ws = dir.join("workspace");
    std::fs::create_dir_all(ws.join(".cel/pipelines")).unwrap();

    let doc = example_doc(&dir);
    check_declared(&doc, Some(PRODUCT), &the_box(&dir))
        .unwrap_or_else(|ps| panic!("the example is refused: {ps:#?}"));

    let mut h = StandIns::new(&doc, the_box(&dir), ws.clone());
    let run = Run::create(
        &ws,
        &doc,
        "owner",
        json!({"request": "Add a dark mode to the dashboard"})
            .as_object()
            .unwrap()
            .clone(),
        "owner",
    )
    .unwrap();

    let mut now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64
        + 60;
    for _ in 0..60 {
        pass(&ws, &mut h, now);
        dispatch(&mut h, now);
        now += 1;
        if run.state().unwrap().at == Position::Done {
            break;
        }
    }
    assert_eq!(
        run.state().unwrap().at,
        Position::Done,
        "the example's run did not reach done:\n{}",
        std::fs::read_to_string(run.events_path()).unwrap()
    );

    let returned: Vec<String> = std::fs::read_to_string(run.events_path())
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str::<Value>(l).unwrap())
        .filter(|e| e["event"] == "step_returned")
        .map(|e| e["step"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(
        returned,
        ["intake", "implement", "review", "qa", "checkpoint", "land"]
    );
    let jobs_of: Vec<&str> = h.launched.iter().map(|l| l.name.as_str()).collect();
    assert_eq!(
        jobs_of,
        ["reviewer", "qa"],
        "the box's agents took one job each"
    );

    let _ = std::fs::remove_dir_all(&dir);
}
