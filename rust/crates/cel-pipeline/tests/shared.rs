//! The box's shared agents (docs/shared-agents.md). Their file, on its JSON
//! form (the YAML path is tests/pipeline.test.sh): the owner's declaration
//! of a reviewer and a QA agent is read with every default filled in, and
//! each refusal names its field and says why. And their jobs, one pass at
//! a time on a fixed clock with fake hands (no session is started, no forge
//! is read): a run queues its shared step's job in its product's record,
//! the box's dispatcher launches each in its product's turn, the run engine
//! starts the step once the job's session is up and ends it through the
//! paths every step takes - and nothing of one product's reaches another's
//! job.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use cel_pipeline::engine::{end, tick, Answer, CardAsk, Cards};
use cel_pipeline::jobs::{self, Dispatch, Job, JobId, JobLaunch, Jobs, Now, Product};
use cel_pipeline::recurring::{AgentNow, Review, Reviewed, Runtime};
use cel_pipeline::shared::{check, Declared, SharedAgent, SharedKind};
use cel_pipeline::steps::{
    handover_key, Hands, JobEnd, KeyAt, Launch, Mail, Shutdown, Spawn, Spent, StepKey,
};
use cel_pipeline::{Position, Run, StepStatus};
use serde_json::{json, Map, Value};

fn packs() -> Vec<String> {
    ["browser", "exploratory", "mobile-device"]
        .map(String::from)
        .to_vec()
}

/// The declaration docs/shared-agents.md shows.
fn the_box() -> Value {
    json!({
        "version": 1,
        "agents": [
            {"name": "reviewer", "kind": "reviewer",
             "about": "Reviews a run's PR at its exact head, for any product.", "concurrency": 1},
            {"name": "qa", "kind": "qa", "focus": "browser",
             "about": "Uses the change at its head in a browser and checks each criterion."}
        ]
    })
}

/// The one problem at `field`, whose reason says each of `says`.
fn refused(doc: &Value, field: &str, says: &[&str]) {
    let ps = check(doc, &packs()).expect_err("the file should have been refused");
    let at: Vec<_> = ps.iter().filter(|p| p.field == field).collect();
    assert!(!at.is_empty(), "no problem at {field}; got {ps:#?}");
    for s in says {
        assert!(
            at.iter().any(|p| p.reason.contains(s)),
            "no problem at {field} says {s:?}; got {at:#?}"
        );
    }
}

#[test]
fn the_box_declares_a_reviewer_and_a_qa_agent_with_defaults_filled_in() {
    let agents = check(&the_box(), &packs()).unwrap_or_else(|e| panic!("{e:#?}"));
    assert_eq!(
        agents,
        [
            SharedAgent {
                name: "reviewer".into(),
                kind: SharedKind::Reviewer,
                focus: None,
                about: Some("Reviews a run's PR at its exact head, for any product.".into()),
                concurrency: 1,
            },
            SharedAgent {
                name: "qa".into(),
                kind: SharedKind::Qa,
                focus: Some("browser".into()),
                about: Some(
                    "Uses the change at its head in a browser and checks each criterion.".into()
                ),
                concurrency: 1,
            },
        ]
    );
    assert_eq!(
        agents[1].to_json(),
        json!({"name": "qa", "kind": "qa", "focus": "browser",
               "about": "Uses the change at its head in a browser and checks each criterion.", "concurrency": 1})
    );
    // a box with no shared agents is a valid file too
    assert_eq!(
        check(&json!({"version": 1, "agents": []}), &packs()),
        Ok(Vec::new())
    );
}

#[test]
fn each_problem_with_the_box_file_names_its_field_and_says_why() {
    assert!(check(&Value::Null, &packs()).unwrap_err()[0]
        .reason
        .starts_with("is empty"));
    assert!(check(&json!([1]), &packs()).unwrap_err()[0]
        .reason
        .contains("holds a list"));
    let mut d = the_box();
    d.as_object_mut().unwrap().remove("version");
    refused(&d, "version", &["missing: this cel reads version 1"]);
    refused(&json!({"version": 1}), "agents", &["missing"]);
    refused(
        &json!({"version": 1, "agents": {"reviewer": {}}}),
        "agents",
        &["must be a list of shared agents"],
    );
    let mut d = the_box();
    d["agent"] = json!([]);
    refused(
        &d,
        "agent",
        &["unknown key \"agent\"", "did you mean agents?"],
    );

    let mut d = the_box();
    d["agents"][0]["model"] = json!("opus");
    refused(
        &d,
        "agents.reviewer.model",
        &[
            "unknown key \"model\"",
            "name, kind, focus, about, concurrency",
        ],
    );
    let mut d = the_box();
    d["agents"][0]["kind"] = json!("lead");
    refused(
        &d,
        "agents.reviewer.kind",
        &["\"lead\" is not a shared agent's kind: reviewer or qa"],
    );
    let mut d = the_box();
    d["agents"][1].as_object_mut().unwrap().remove("kind");
    refused(&d, "agents.qa.kind", &["missing: reviewer", "or qa"]);

    // a QA agent has one focus pack; a reviewer none
    let mut d = the_box();
    d["agents"][1].as_object_mut().unwrap().remove("focus");
    refused(
        &d,
        "agents.qa.focus",
        &["missing", "browser, exploratory, mobile-device"],
    );
    let mut d = the_box();
    d["agents"][1]["focus"] = json!("tablet");
    refused(
        &d,
        "agents.qa.focus",
        &["\"tablet\" is not a QA focus pack", "mobile-device"],
    );
    let mut d = the_box();
    d["agents"][0]["focus"] = json!("browser");
    refused(&d, "agents.reviewer.focus", &["a reviewer takes no focus"]);

    // a name a step's owner can name, once
    let mut d = the_box();
    d["agents"][1]["name"] = json!("reviewer");
    refused(
        &d,
        "agents[1].name",
        &["\"reviewer\" is the name of another shared agent too"],
    );
    let mut d = the_box();
    d["agents"][0]["name"] = json!("a-reviewer-for-every-product");
    refused(
        &d,
        "agents[0].name",
        &["is not a name", "at most 20 characters"],
    );
    let mut d = the_box();
    d["agents"][0]["name"] = json!("Reviewer");
    refused(&d, "agents[0].name", &["\"Reviewer\" is not a name"]);
    let mut d = the_box();
    d["agents"][0].as_object_mut().unwrap().remove("name");
    refused(
        &d,
        "agents[0].name",
        &["missing: every shared agent has a name"],
    );

    // one to four jobs at once
    let mut d = the_box();
    d["agents"][0]["concurrency"] = json!(5);
    refused(
        &d,
        "agents.reviewer.concurrency",
        &["5 is more than 4, the most jobs one shared agent runs at once"],
    );
    let mut d = the_box();
    d["agents"][0]["concurrency"] = json!(0);
    refused(
        &d,
        "agents.reviewer.concurrency",
        &["a whole number from 1"],
    );
}

// ---- jobs ----

/// A fresh folder standing for the box: its workspaces `alpha` (product
/// widget) and `beta` (product gadget), and its data folder.
struct Place(PathBuf);

impl Place {
    fn new(name: &str) -> Place {
        let d = std::env::temp_dir().join(format!("cel-shared-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        for w in ["alpha", "beta", "gamma", "data/cel/shared"] {
            std::fs::create_dir_all(d.join(w)).unwrap();
        }
        Place(d)
    }

    fn ws(&self, product: &str) -> PathBuf {
        self.0.join(match product {
            "widget" => "alpha",
            "gadget" => "beta",
            _ => "gamma",
        })
    }

    /// The box's file declares `reviewer`, of `concurrency`.
    fn declared(&self, concurrency: u32) -> Declared {
        Declared {
            file: self.0.join("data/cel/shared/agents.yaml"),
            agents: Ok(vec![SharedAgent {
                name: "reviewer".into(),
                kind: SharedKind::Reviewer,
                focus: None,
                about: Some("Reviews a run's PR at its exact head, for any product.".into()),
                concurrency,
            }]),
        }
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// `cel decide`, faked: no card is answered.
#[derive(Default)]
struct NoCards(Vec<CardAsk>);

impl Cards for NoCards {
    fn ask(&mut self, c: &CardAsk) -> Result<String, String> {
        self.0.push(c.clone());
        Ok(format!("card-{}", self.0.len()))
    }
    fn answer(&mut self, _: &str) -> Result<Answer, String> {
        Ok(Answer::Open)
    }
    fn tell(&mut self, _: &str, _: &str) -> Result<(), String> {
        Ok(())
    }
}

/// The box's hands, faked, for the run engine and the dispatcher alike: a
/// job's launch ends well at once and its session is then up (unless the
/// test says it is gone); what is mailed, kept and launched is recorded,
/// and a PR's text and verdict are what the test says.
#[derive(Default)]
struct Fake {
    declared: Option<Declared>,
    wss: Vec<(String, PathBuf)>,
    /// Why the box admits no job now; and why it admits none on the next
    /// ask alone (its memory floor, between one ask and the next).
    refuse: Option<String>,
    refuse_once: Option<String>,
    launched: Vec<JobLaunch>,
    mailed: Vec<(String, String)>,
    keys: HashMap<(String, String, u32), String>,
    /// Whom each step key was given to.
    key_to: HashMap<(String, String, u32), String>,
    mailbox: Vec<(String, Mail)>,
    /// The jobs whose sessions are gone, and why.
    gone: HashMap<u32, AgentNow>,
    ended: Vec<JobEnd>,
    /// What each PR (`<repo>#<n>`) left.
    reviewed: HashMap<String, Reviewed>,
    /// When the dispatcher's time in this tick is spent; none: never.
    until: Option<std::time::Instant>,
}

impl Hands for Fake {
    fn bring_out(
        &mut self,
        _: &cel_pipeline::steps::BringOut,
    ) -> Result<cel_pipeline::steps::BroughtOut, String> {
        Err("no sandbox here".into())
    }
    fn launch(&mut self, _: &Launch) -> Result<(), String> {
        Err("no one-time step here".into())
    }
    fn image(&mut self, _: &str, _: &str) -> Result<Option<cel_pipeline::StepImage>, String> {
        Ok(None)
    }
    fn gone(&mut self, _: &StepKey) -> Option<String> {
        None
    }
    fn shut_down(&mut self, _: &Shutdown) -> Result<(), String> {
        Err("no one-time step here".into())
    }
    fn stop(&mut self, _: &str, _: &Path) -> Result<(), String> {
        Ok(())
    }
    fn mail(&mut self, to: &str, text: &str) -> Result<(), String> {
        self.mailed.push((to.into(), text.into()));
        Ok(())
    }
    fn keep_key(&mut self, k: &StepKey, key: &str) -> Result<KeyAt, String> {
        let at = (k.run.clone(), k.step.clone(), k.round);
        self.key_to.insert(at.clone(), k.agent.clone());
        self.keys.insert(at, key.into());
        Ok(KeyAt::Host)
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
    fn spawn(&mut self, _: &Spawn) -> Result<(), String> {
        Err("no command here".into())
    }
    fn touches(&mut self, _: &str, _: &[String]) -> Result<Option<(String, String)>, String> {
        Ok(None)
    }
    fn spent(&mut self, _: &Spent) -> Result<f64, String> {
        Ok(0.0)
    }
    fn out_of_time(&mut self) -> bool {
        false
    }
    fn declared(&mut self) -> Declared {
        self.declared.clone().unwrap()
    }
    fn job_runtime(&mut self, _: &str, seq: u32) -> Option<Runtime> {
        let l = self.launched.iter().find(|l| l.seq == seq)?;
        (!self.gone.contains_key(&seq)).then(|| Runtime {
            pid: 4242,
            start: "1001".into(),
            inbox: format!("{}-pr-{}-review", l.repo, l.pr),
            session: None,
        })
    }
    fn job_gone(&mut self, _: &str, seq: u32, _: &(i64, String)) -> AgentNow {
        self.gone.get(&seq).cloned().unwrap_or(AgentNow::Working)
    }
    fn job_reviewed(&mut self, r: &Review, _: &str, _: i64) -> Result<Reviewed, String> {
        self.reviewed
            .get(&format!("{}#{}", r.repo, r.pr))
            .cloned()
            .ok_or_else(|| "no PR text".into())
    }
    fn end_job(&mut self, e: &JobEnd) -> Result<(), String> {
        // as pipeline_end_job: the job's folder goes, its memory file stays
        let l = self
            .launched
            .iter()
            .find(|l| l.seq == e.seq && l.product == e.product)
            .unwrap();
        std::fs::remove_dir_all(jobs::job_dir(&l.ws, &e.name, &e.product, e.seq)).unwrap();
        std::fs::create_dir_all(&e.dir).unwrap();
        std::fs::write(e.dir.join("exit"), "0\n").unwrap();
        self.ended.push(e.clone());
        Ok(())
    }
}

impl Dispatch for Fake {
    fn workspaces(&mut self) -> Result<Vec<(String, PathBuf)>, String> {
        Ok(self.wss.clone())
    }
    fn admit(&mut self) -> Result<(), String> {
        if let Some(why) = self.refuse_once.take() {
            return Err(why);
        }
        self.refuse.clone().map_or(Ok(()), Err)
    }
    fn launch(&mut self, l: &JobLaunch) -> Result<(), String> {
        // its session's folder, and a launch that ended well
        std::fs::create_dir_all(l.dir.parent().unwrap().join("job/review")).unwrap();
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
        self.until.map_or(std::time::Duration::MAX, |u| {
            u.saturating_duration_since(std::time::Instant::now())
        })
    }
}

fn obj(v: Value) -> Map<String, Value> {
    match v {
        Value::Object(o) => o,
        _ => panic!("not an object"),
    }
}

fn t0() -> i64 {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    i64::try_from(now).unwrap() + 60
}

fn head(n: usize) -> String {
    format!("{n:x}").repeat(40).chars().take(40).collect()
}

/// One step, the shared reviewer's review of a PR at a head, with the
/// run's plan.
fn pipeline(product: &str) -> Value {
    json!({
        "pipeline": product, "version": 1, "start": ["owner"],
        "input": {"pr": "pr", "head": "sha", "plan": "text"},
        "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "shared:reviewer",
             "takes": {"pr": "pr", "head": "sha", "plan": "text"},
             "returns": {"verdict": "approved|changes"}}
        ]
    })
}

fn new_run(place: &Place, product: &str, pr: &str, head: &str, plan: &str) -> Run {
    Run::create(
        &place.ws(product),
        &pipeline(product),
        "owner",
        obj(json!({"pr": pr, "head": head, "plan": plan})),
        "owner",
    )
    .unwrap()
}

/// One pass of `product`'s run engine.
fn pass(place: &Place, product: &str, f: &mut Fake, now: i64) -> Vec<String> {
    let r = tick(
        &place.ws(product),
        Some(product),
        &mut NoCards::default(),
        f,
        &mut || now,
        20,
    )
    .unwrap();
    r.runs
        .into_iter()
        .flat_map(|(_, _, d)| d.unwrap_or_else(|e| panic!("{e}")))
        .collect()
}

/// One pass of the box's dispatcher.
fn dispatch(f: &mut Fake, now: i64) -> Vec<String> {
    let d = f.declared.clone().unwrap();
    jobs::tick(&d, f, now)
        .unwrap()
        .into_iter()
        .flat_map(|(_, did)| did.unwrap_or_else(|e| panic!("{e}")))
        .collect()
}

fn fake(place: &Place, concurrency: u32) -> Fake {
    Fake {
        declared: Some(place.declared(concurrency)),
        wss: vec![
            ("alpha".into(), place.ws("widget")),
            ("beta".into(), place.ws("gadget")),
            ("gamma".into(), place.ws("doohickey")),
        ],
        ..Fake::default()
    }
}

/// The review alias's handover of `verdict` for `run`'s review, with its
/// step key.
fn hand_over(f: &mut Fake, run: &Run, inbox: &str, verdict: &str) {
    let key = f.keys[&(run.id().to_string(), "review".to_string(), 1)].clone();
    let fp = format!(
        "{}:{key}",
        handover_key(run.product(), run.id(), "review", 1)
    );
    let id = format!("m{}", f.mailbox.len() + 1);
    f.mailbox.push((
        format!("{}-orch", run.product()),
        Mail {
            id,
            fp,
            from: inbox.into(),
            message: json!({ "verdict": verdict }).to_string(),
        },
    ));
}

/// The job of `run` the dispatcher launched last, started and judged: the
/// run engine starts its step, its session hands over `approved`, and the
/// run engine ends it.
fn complete(place: &Place, f: &mut Fake, run: &Run, now: i64) {
    let product = run.product().to_string();
    pass(place, &product, f, now);
    let l = f.launched.last().unwrap().clone();
    let inbox = format!("{}-pr-{}-review", l.repo, l.pr);
    hand_over(f, run, &inbox, "approved");
    pass(place, &product, f, now + 1);
    assert_eq!(run.state().unwrap().at, Position::Done);
}

fn record(place: &Place, product: &str) -> Jobs {
    jobs::read(&place.ws(product), "reviewer", product).unwrap()
}

/// What a product's planted strings are: in its PR's diff and mail, its
/// run's plan, a convention its session keeps, its verdict's note.
fn planted(product: &str, what: &str, k: usize) -> String {
    format!("{}-{what}-{k}", product.to_uppercase())
}

/// Nothing of `other`'s - its planted strings, its name, its workspace's
/// folder - is in `text`.
fn none_of(other: &str, text: &str, what: &str) {
    let folder = if other == "widget" { "alpha" } else { "beta" };
    for s in [other.to_uppercase().as_str(), other, folder] {
        assert!(
            !text.contains(s),
            "{what} holds {s:?}, which is {other}'s:\n{text}"
        );
    }
}

// A SHARED AGENT'S JOBS KEEP EACH PRODUCT TO ITSELF (docs/shared-agents.md
// "What a job may read"): two workspaces, alpha (product widget) and beta
// (product gadget), share one reviewer; six jobs alternate widget, gadget,
// widget... Each product plants a string in each place one could leak
// from - its PR's diff and its alias's mail, its run's plan, a convention
// its session keeps, its verdict's note. Each job's launch, handover in,
// task, memory and earlier verdicts hold its own product's and never the
// other's; the job before it has no folder left; a convention widget's
// session kept reaches widget's next job and never gadget's, and a line
// copying its PR's diff reaches neither.
#[test]
fn each_job_of_a_shared_agent_holds_its_own_products_strings_and_never_the_others() {
    let place = Place::new("planted");
    let mut f = fake(&place, 1);
    let now = t0();
    let mut seqs = Vec::new();
    for k in 0..6 {
        let (product, other) = if k % 2 == 0 {
            ("widget", "gadget")
        } else {
            ("gadget", "widget")
        };
        let ws = place.ws(product);
        let t = now + 100 * i64::try_from(k).unwrap();
        let (pr, h) = (format!("{product}#7"), head(k + 1));
        let run = new_run(&place, product, &pr, &h, &planted(product, "PLAN", k));
        let did = pass(&place, product, &mut f, t);
        assert!(
            did.iter().any(|d| d.starts_with(&format!(
                "queued review (round 1) for shared:reviewer: its job judges {pr}@{h} as {product}-pr-7-review"
            ))),
            "{did:?}"
        );
        let before = f.launched.last().cloned();
        let did = dispatch(&mut f, t + 1);
        assert_eq!(did.len(), 1, "{did:?}");
        let l = f.launched.last().unwrap().clone();
        seqs.push(l.seq);
        // its launch: its own workspace, product, repo and folder
        let shown = format!("{l:?}");
        assert!(
            shown.contains(product) && l.ws == ws && l.repo == product,
            "{shown}"
        );
        none_of(other, &shown, "its launch");
        // the job before it is gone, folder and all
        if let Some(b) = before {
            assert!(!jobs::job_dir(&b.ws, "reviewer", &b.product, b.seq).exists());
        }
        // its memory as it starts: its product's own, with its convention
        // from the job before it of that product
        let jd = jobs::job_dir(&ws, "reviewer", product, l.seq);
        let mem = std::fs::read_to_string(jd.join("memory.before")).unwrap();
        none_of(other, &mem, "its memory");
        assert_eq!(
            mem.contains(&planted(product, "CONV", 0)),
            k >= 2,
            "{product}'s convention line, job {k}:\n{mem}"
        );
        assert!(!mem.contains("DIFF"), "a PR's diff was kept:\n{mem}");

        let did = pass(&place, product, &mut f, t + 2);
        let inbox = format!("{product}-pr-7-review");
        assert!(
            did.contains(&format!(
                "started review (round 1): its job reviewer-j{} of shared:reviewer is up, reading {inbox} - gave it its step key and mailed it its task",
                l.seq
            )),
            "{did:?}"
        );
        // its task, mailed to the PR's alias: its own plan, memory and
        // earlier verdicts
        let (to, task) = f.mailed.last().unwrap().clone();
        assert_eq!(to, inbox);
        assert!(task.contains(&planted(product, "PLAN", k)), "{task}");
        assert!(
            task.contains(&format!(
                "{}/.cel/shared/reviewer/{product}/MEMORY.md",
                ws.display()
            )),
            "{task}"
        );
        assert!(
            task.contains("Reviews a run's PR at its exact head"),
            "{task}"
        );
        if k >= 2 {
            assert!(task.contains(&planted(product, "NOTE", k - 2)), "{task}");
        } else {
            assert!(
                task.contains(&format!("No earlier verdict on {pr}")),
                "{task}"
            );
        }
        none_of(other, &task, "its task");
        let st = run.state().unwrap();
        let input = std::fs::read_to_string(
            run.dir()
                .join("steps/review.1")
                .join(cel_pipeline::steps::IN),
        )
        .unwrap();
        assert!(input.contains(&planted(product, "PLAN", k)));
        none_of(other, &input, "its handover in");
        assert_eq!(st.steps[0].status, StepStatus::Running);

        // its session keeps a convention, and copies a line of its diff
        let memf = jobs::memory_file(&ws, "reviewer", product);
        let diff = format!(
            "{} adds a retry to the fetch loop",
            planted(product, "DIFF", k)
        );
        let mut m = std::fs::read_to_string(&memf).unwrap();
        if k < 2 {
            m += &format!("- {}: tests run per crate\n", planted(product, "CONV", 0));
        }
        m += &format!("- {diff}\n");
        std::fs::write(&memf, m).unwrap();
        f.reviewed.insert(
            pr.clone(),
            Reviewed {
                verdict: Some("approved".into()),
                head: Some(h.clone()),
                note: planted(product, "NOTE", k),
                text: vec![
                    diff.clone(),
                    format!("{} findings mailed", planted(product, "MAIL", k)),
                ],
            },
        );
        hand_over(&mut f, &run, &inbox, "approved");
        let did = pass(&place, product, &mut f, t + 3);
        let st = run.state().unwrap();
        assert_eq!(
            (st.at, st.steps[0].status),
            (Position::Done, StepStatus::Returned),
            "{did:?}"
        );
        // its verdict, through the run's own path: by the PR's alias
        assert_eq!(st.steps[0].verdicts[0].verdict, "approved");
        assert_eq!(st.steps[0].verdicts[0].by, inbox);
        // its job is done in its record, and shut down
        let j = record(&place, product);
        let j = j.jobs.last().unwrap();
        assert_eq!(j.now, Now::Done { seq: l.seq });
        assert_eq!(f.ended.last().unwrap().seq, l.seq);
        let m = std::fs::read_to_string(&memf).unwrap();
        assert!(
            !m.contains(&diff),
            "its PR's diff stayed in its memory:\n{m}"
        );
        assert!(m.contains(&planted(product, "CONV", 0)), "{m}");
        none_of(other, &m, "its memory");
    }
    // each job's number is the box's, never a product's
    assert_eq!(seqs, [1, 2, 3, 4, 5, 6]);
}

// FAIR TURNS (docs/shared-agents.md "Fair turns"): widget queues six runs
// at t0 and gadget one at t0+1; with one job at a time, gadget's waits
// behind one of widget's, not all six - among products with a job waiting,
// the one launched least recently goes first. A launch the box refuses
// (its budget, its memory floor) writes nothing, is said once, and keeps
// gadget's turn: no other product's job launches in its place that pass.
#[test]
fn the_product_launched_least_recently_goes_first_and_a_refusal_keeps_its_turn() {
    let place = Place::new("fair");
    let mut f = fake(&place, 1);
    let t = t0();
    let mut runs = HashMap::new();
    for n in 1..=6 {
        let r = new_run(&place, "widget", &format!("widget#{n}"), &head(n), "plan");
        runs.insert(r.id().to_string(), r);
    }
    pass(&place, "widget", &mut f, t);
    let g = new_run(&place, "gadget", "gadget#1", &head(9), "plan");
    runs.insert(g.id().to_string(), g);
    pass(&place, "gadget", &mut f, t + 1);
    let mut order = Vec::new();
    let mut now = t + 10;
    for n in 0..7 {
        if n == 1 {
            // gadget is next, and the box admits no job
            f.refuse = Some("box agent budget: 8 helper agents live, the limit is 8".into());
            let gadget_before = std::fs::read(
                jobs::product_dir(&place.ws("gadget"), "reviewer", "gadget").join("events.jsonl"),
            )
            .unwrap();
            assert_eq!(
                dispatch(&mut f, now),
                ["launches no job now: box agent budget: 8 helper agents live, the limit is 8"]
            );
            assert!(dispatch(&mut f, now + 1).is_empty(), "said twice");
            assert_eq!(f.launched.len(), 1);
            assert_eq!(
                std::fs::read(
                    jobs::product_dir(&place.ws("gadget"), "reviewer", "gadget")
                        .join("events.jsonl")
                )
                .unwrap(),
                gadget_before
            );
            // a refusal that would pass on the box's next ask still ends
            // the pass: no other product's job launches in gadget's turn
            f.refuse = None;
            f.refuse_once = Some("box memory: 900 MiB available, the floor is 1024 MiB".into());
            assert_eq!(
                dispatch(&mut f, now + 2),
                ["launches no job now: box memory: 900 MiB available, the floor is 1024 MiB"]
            );
            assert_eq!(f.launched.len(), 1, "a job launched in gadget's turn");
        }
        let did = dispatch(&mut f, now);
        assert_eq!(did.len(), 1, "{did:?}");
        let l = f.launched.last().unwrap().clone();
        order.push(l.product.clone());
        let rec = record(&place, &l.product);
        let id = &rec
            .jobs
            .iter()
            .find(|j| j.now != Now::Queued && j.live())
            .unwrap()
            .id;
        f.reviewed.insert(
            format!("{}#{}", l.repo, l.pr),
            Reviewed {
                verdict: Some("approved".into()),
                head: None,
                note: String::new(),
                text: Vec::new(),
            },
        );
        complete(&place, &mut f, &runs[&id.run], now + 1);
        now += 10;
    }
    assert_eq!(
        order,
        ["widget", "gadget", "widget", "widget", "widget", "widget", "widget"]
    );
}

// THE BOUND (docs/shared-agents.md "Fair turns"): with P products waiting,
// a product's next job waits behind at most P-1 launches of other products,
// whatever their queues and launch history - here three products, over
// many seeded draws of how many each queued, when, and when each last
// launched.
#[test]
fn a_waiting_product_waits_behind_at_most_p_minus_1_launches_of_others() {
    let mut seed: u64 = 0x05ee_db84;
    let mut next = |n: u64| {
        seed = seed
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        (seed >> 33) % n
    };
    for _ in 0..500 {
        let ps: Vec<Product> = ["widget", "gadget", "doohickey"]
            .iter()
            .map(|p| {
                let mut jobs = Jobs::default();
                jobs.last_launch = match next(3) {
                    0 => None,
                    _ => Some(i64::try_from(next(1000)).unwrap()),
                };
                for n in 0..=next(8) {
                    jobs.jobs.push(Job {
                        id: JobId {
                            run: format!("{p}-{n}"),
                            step: "review".into(),
                            round: 1,
                        },
                        pr: format!("{p}#{n}"),
                        head: head(1),
                        inbox: format!("{p}-pr-{n}-review"),
                        queued_at: i64::try_from(next(1000)).unwrap(),
                        now: Now::Queued,
                    });
                }
                jobs.jobs.sort_by_key(|j| j.queued_at);
                Product {
                    ws: "ws".into(),
                    dir: PathBuf::from("/ws"),
                    product: (*p).to_string(),
                    jobs,
                }
            })
            .collect();
        let order: Vec<usize> = jobs::order(&ps).into_iter().map(|(i, _)| i).collect();
        assert_eq!(
            order.len(),
            ps.iter().map(|p| p.jobs.jobs.len()).sum::<usize>()
        );
        for (i, p) in ps.iter().enumerate() {
            let mut behind = 0;
            let mut left = p.jobs.jobs.len();
            for &o in &order {
                if left == 0 {
                    break;
                }
                if o == i {
                    behind = 0;
                    left -= 1;
                } else {
                    behind += 1;
                    assert!(
                        behind < ps.len(),
                        "{} waited behind {behind} launches of others: {order:?}",
                        p.product
                    );
                }
            }
        }
    }
}

// A QUEUED JOB WHOSE RUN THE OWNER ENDS IS CANCELLED, AND NEVER LAUNCHED:
// the run is done, its product's record says why its job never ran, and the
// dispatcher launches nothing for it - nor for one whose run the owner ends
// after its last pass and before the dispatcher's.
#[test]
fn a_queued_job_whose_run_the_owner_ends_is_cancelled_and_never_launched() {
    let place = Place::new("cancelled");
    let mut f = fake(&place, 1);
    let t = t0();
    let run = new_run(&place, "widget", "widget#7", &head(1), "plan");
    pass(&place, "widget", &mut f, t);
    assert_eq!(run.state().unwrap().steps[0].state_word(), "queued");
    end(&run, t + 1, "card-9", "shell", "not wanted any more").unwrap();
    let did = pass(&place, "widget", &mut f, t + 2);
    assert_eq!(run.state().unwrap().at, Position::Done, "{did:?}");
    assert!(
        did.iter().any(|d| d.contains(
            "its job of shared:reviewer (round 1) is cancelled - its run left it before it was launched"
        )),
        "{did:?}"
    );
    assert!(matches!(
        &record(&place, "widget").jobs[0].now,
        Now::Cancelled(_)
    ));
    assert!(dispatch(&mut f, t + 3).is_empty());
    assert!(f.launched.is_empty());
    // ended between the run engine's pass and the dispatcher's
    let run = new_run(&place, "widget", "widget#8", &head(2), "plan");
    pass(&place, "widget", &mut f, t + 4);
    end(&run, t + 5, "card-10", "shell", "not wanted any more").unwrap();
    let did = dispatch(&mut f, t + 6);
    assert!(
        did.len() == 1
            && did[0].contains("cancelled review (round 1) of run")
            && did[0].contains("it is never launched"),
        "{did:?}"
    );
    assert!(f.launched.is_empty());
    assert!(matches!(
        &record(&place, "widget").jobs[1].now,
        Now::Cancelled(_)
    ));
}

// CLOSING ONE JOB'S OWN TERMINAL ENDS THAT JOB ONLY (docs/shared-agents.md
// "Stop and start"): its session closed by the owner before it handed over,
// the step fails saying so, its record ends the job and it is shut down -
// nothing launches that job again, and the agent goes on taking other jobs:
// gadget's, waiting behind it, launches on the next pass. A session that
// died is said as gone, not as the owner's doing.
#[test]
fn a_job_whose_session_the_owner_closed_ends_that_job_only() {
    let place = Place::new("gone");
    let mut f = fake(&place, 1);
    let t = t0();
    let run = new_run(&place, "widget", "widget#7", &head(1), "plan");
    pass(&place, "widget", &mut f, t);
    let g = new_run(&place, "gadget", "gadget#7", &head(2), "plan");
    pass(&place, "gadget", &mut f, t + 1);
    dispatch(&mut f, t + 1);
    assert_eq!(f.launched.len(), 1);
    pass(&place, "widget", &mut f, t + 2);
    assert_eq!(run.state().unwrap().steps[0].status, StepStatus::Running);
    f.gone
        .insert(1, AgentNow::Stopped("its Rex terminal was closed".into()));
    for p in ["widget#7", "gadget#7"] {
        f.reviewed.insert(
            p.into(),
            Reviewed {
                verdict: None,
                head: None,
                note: String::new(),
                text: Vec::new(),
            },
        );
    }
    pass(&place, "widget", &mut f, t + 3);
    let st = run.state().unwrap();
    assert_eq!(st.steps[0].status, StepStatus::Failed);
    assert_eq!(
        st.steps[0].reason.as_deref(),
        Some("its session was closed by the owner (reviewer-j1: its Rex terminal was closed) before it handed over: this job is not started again, and shared:reviewer goes on taking other jobs")
    );
    assert!(matches!(
        &record(&place, "widget").jobs[0].now,
        Now::Ended { seq: 1, .. }
    ));
    assert_eq!(f.ended.len(), 1);
    // the agent goes on: gadget's job launches, widget's is never again
    let did = dispatch(&mut f, t + 4);
    assert_eq!(f.launched.len(), 2, "{did:?}");
    assert_eq!(f.launched[1].product, "gadget");
    pass(&place, "gadget", &mut f, t + 5);
    assert_eq!(g.state().unwrap().steps[0].status, StepStatus::Running);
    // a session that died is gone, not closed by the owner
    f.gone.insert(
        2,
        AgentNow::Died("its runtime was killed by signal 9".into()),
    );
    pass(&place, "gadget", &mut f, t + 6);
    assert_eq!(
        g.state().unwrap().steps[0].reason.as_deref(),
        Some("its job's session reviewer-j2 is gone, and it has not handed over: its runtime was killed by signal 9")
    );
    assert!(dispatch(&mut f, t + 7).is_empty());
    assert_eq!(f.launched.len(), 2);
}

/// The mail the steward sent `to`.
fn mail_to(f: &Fake, to: &str) -> Vec<String> {
    f.mailed
        .iter()
        .filter(|(t, _)| t == to)
        .map(|(_, m)| m.clone())
        .collect()
}

// THE OWNER'S STOP (docs/shared-agents.md "Stop and start"): once he stops
// the reviewer, the dispatcher launches nothing for widget or gadget, pass
// after pass, and says so once; widget's running job is ended - its step
// fails to its card, naming the stop, and its session is shut down -
// while the steps still queued (widget's second run, gadget's) stay queued
// and say what they wait for; each product's agent is told once, not each
// pass. A second stop writes nothing. Once he starts it again, the product
// served least recently - gadget, never launched - launches first.
#[test]
fn the_owners_stop_ends_running_jobs_keeps_queued_ones_and_tells_each_product_once() {
    let place = Place::new("stop");
    let mut f = fake(&place, 1);
    let file = f.declared.clone().unwrap().file;
    let t = t0();
    let w1 = new_run(&place, "widget", "widget#7", &head(1), "plan");
    pass(&place, "widget", &mut f, t);
    dispatch(&mut f, t + 1);
    pass(&place, "widget", &mut f, t + 2);
    assert_eq!(w1.state().unwrap().steps[0].status, StepStatus::Running);
    let w2 = new_run(&place, "widget", "widget#8", &head(2), "plan");
    let g1 = new_run(&place, "gadget", "gadget#7", &head(3), "plan");
    pass(&place, "widget", &mut f, t + 3);
    pass(&place, "gadget", &mut f, t + 3);
    f.reviewed.insert(
        "widget#7".into(),
        Reviewed {
            verdict: None,
            head: None,
            note: String::new(),
            text: Vec::new(),
        },
    );
    f.mailed.clear();

    let said = jobs::stop(&file, "reviewer", Some("box maintenance"), t + 4).unwrap();
    assert!(said.starts_with("stopped shared:reviewer"), "{said}");
    let rec = jobs::box_dir(&file, "reviewer").join("events.jsonl");
    let last: Value = serde_json::from_str(
        std::fs::read_to_string(&rec)
            .unwrap()
            .lines()
            .last()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(
        (&last["event"], &last["by"], &last["note"]),
        (
            &json!("stopped"),
            &json!("owner"),
            &json!("box maintenance")
        )
    );
    let at = last["at"].as_str().unwrap().to_string();
    // a second stop writes nothing
    let before = std::fs::read(&rec).unwrap();
    assert!(jobs::stop(&file, "reviewer", None, t + 5)
        .unwrap()
        .contains("stopped already"));
    assert_eq!(std::fs::read(&rec).unwrap(), before);

    // ticks launch nothing, for either product, said once
    let did = dispatch(&mut f, t + 6);
    assert_eq!(did.len(), 1, "{did:?}");
    assert!(did[0].contains("the owner stopped it at"), "{did:?}");
    for n in 7..10 {
        assert!(dispatch(&mut f, t + n).is_empty());
    }
    assert_eq!(f.launched.len(), 1);

    // each product's runs, over several passes
    for n in 10..13 {
        pass(&place, "widget", &mut f, t + n);
        pass(&place, "gadget", &mut f, t + n);
    }
    let st = w1.state().unwrap();
    assert_eq!(st.steps[0].status, StepStatus::Failed);
    assert_eq!(
        st.steps[0].reason.as_deref(),
        Some(format!("shared:reviewer was stopped by the owner at {at} (\"box maintenance\"); its job's session, which reads widget-pr-7-review, is shut down").as_str())
    );
    assert_eq!(st.at, Position::Park, "its run goes to its unmatched, park");
    assert!(matches!(
        &record(&place, "widget").jobs[0].now,
        Now::Ended { seq: 1, .. }
    ));
    assert_eq!(f.ended.len(), 1, "its session is shut down");
    for (run, product) in [(&w2, "widget"), (&g1, "gadget")] {
        assert_eq!(run.state().unwrap().steps[0].state_word(), "queued");
        let id = JobId {
            run: run.id().to_string(),
            step: "review".into(),
            round: 1,
        };
        let (_, _, why) =
            jobs::standing("reviewer", &file, &place.ws(product), product, &id, &mut f).unwrap();
        assert_eq!(
            why.as_deref(),
            Some(format!("waiting for shared:reviewer, which the owner stopped at {at} (\"box maintenance\"): it takes no job from any product until he starts it again (cel shared start reviewer)").as_str()),
        );
    }
    for product in ["widget", "gadget"] {
        let told = mail_to(&f, &format!("{product}-orch"));
        assert_eq!(told.len(), 1, "{product}: {told:?}");
        assert!(
            told[0]
                .contains("shared:reviewer, a shared agent of this box, was stopped by the owner")
                && told[0].contains("cel shared start reviewer"),
            "{told:?}"
        );
    }

    // started again: gadget, never launched, goes before widget
    let said = jobs::start(&file, "reviewer", t + 20).unwrap();
    assert!(said.starts_with("started shared:reviewer"), "{said}");
    assert!(jobs::start(&file, "reviewer", t + 21)
        .unwrap()
        .contains("is not stopped"));
    let did = dispatch(&mut f, t + 22);
    assert_eq!(f.launched.len(), 2, "{did:?}");
    assert_eq!(f.launched[1].product, "gadget");
}

// WHAT EACH AGENT IS DOING, BOX-WIDE (docs/shared-agents.md "Listing"): the
// reviewer takes jobs, with widget's job running, gadget's waiting and
// widget's earlier one ended approved; the QA agent the owner stopped,
// with his note. A workspace's record that cannot be read is named in
// the agent's unread, and the rest is still given.
#[test]
fn the_list_says_each_agents_state_jobs_queue_and_recent_box_wide() {
    let place = Place::new("list");
    let mut f = fake(&place, 1);
    let mut d = place.declared(1);
    if let Ok(a) = d.agents.as_mut() {
        a.push(SharedAgent {
            name: "qa".into(),
            kind: SharedKind::Qa,
            focus: Some("browser".into()),
            about: None,
            concurrency: 2,
        });
    }
    f.declared = Some(d.clone());
    let t = t0();
    let iso = cel_format::time::iso_local;
    // widget#6: launched, approved and done
    let w0 = new_run(&place, "widget", "widget#6", &head(6), "plan");
    pass(&place, "widget", &mut f, t);
    dispatch(&mut f, t + 1);
    f.reviewed.insert(
        "widget#6".into(),
        Reviewed {
            verdict: Some("approved".into()),
            head: Some(head(6)),
            note: String::new(),
            text: Vec::new(),
        },
    );
    complete(&place, &mut f, &w0, t + 2);
    // widget#7 running, gadget#7 waiting
    let w1 = new_run(&place, "widget", "widget#7", &head(7), "plan");
    pass(&place, "widget", &mut f, t + 10);
    dispatch(&mut f, t + 11);
    pass(&place, "widget", &mut f, t + 12);
    new_run(&place, "gadget", "gadget#7", &head(8), "plan");
    pass(&place, "gadget", &mut f, t + 13);
    // a record in gamma that cannot be read
    let bad = jobs::product_dir(&place.ws("doohickey"), "reviewer", "doohickey");
    std::fs::create_dir_all(&bad).unwrap();
    std::fs::write(bad.join("events.jsonl"), "not an event\n{}\n").unwrap();
    jobs::stop(&d.file, "qa", Some("not wanted yet"), t + 14).unwrap();

    let v = jobs::list(&d, &mut f).unwrap();
    let r = &v["agents"][0];
    assert_eq!(
        (
            &r["name"],
            &r["kind"],
            &r["concurrency"],
            &r["state"],
            &r["stopped"]
        ),
        (
            &json!("reviewer"),
            &json!("reviewer"),
            &json!(1),
            &json!("taking jobs"),
            &Value::Null
        )
    );
    assert_eq!(
        r["jobs"],
        json!([{"ws": "alpha", "product": "widget", "run": w1.id(), "step": "review", "round": 1,
            "pr": "widget#7", "head": head(7), "job": "reviewer-j2", "state": "started",
            "since": iso(t + 11)}])
    );
    assert_eq!(
        r["queue"],
        json!([{"ws": "beta", "product": "gadget", "waiting": 1, "oldest": iso(t + 13)}])
    );
    assert_eq!(
        r["recent"],
        json!([{"ws": "alpha", "product": "widget", "run": w0.id(), "step": "review", "round": 1,
            "pr": "widget#6", "head": head(6), "job": "reviewer-j1", "outcome": "done",
            "why": null, "verdict": "approved", "ended": iso(t + 3), "took_secs": 2}])
    );
    let unread: Vec<&str> = r["unread"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .collect();
    assert!(
        unread.len() == 1 && unread[0].starts_with("gamma's record of doohickey could not be read"),
        "{unread:?}"
    );
    let q = &v["agents"][1];
    assert_eq!(q["name"], "qa");
    assert_eq!(q["focus"], "browser");
    assert!(
        q["state"]
            .as_str()
            .unwrap()
            .starts_with("stopped by the owner at "),
        "{q}"
    );
    assert_eq!(q["stopped"]["note"], "not wanted yet");
    for k in ["jobs", "queue", "recent", "unread"] {
        assert_eq!(q[k], json!([]), "{k}");
    }
}

// A JOB'S NUMBER IS THE BOX'S (docs/shared-agents.md "How a job runs"): two
// products' jobs launched in one pass are reviewer-j1 and reviewer-j2, never
// two sessions of one name; and the next is reviewer-j3 even once neither
// product's record is there to count from - the agent's box record keeps it.
#[test]
fn a_jobs_number_is_unique_box_wide_across_products() {
    let place = Place::new("seq");
    let mut f = fake(&place, 2);
    let t = t0();
    let w = new_run(&place, "widget", "widget#7", &head(1), "plan");
    let g = new_run(&place, "gadget", "gadget#7", &head(2), "plan");
    pass(&place, "widget", &mut f, t);
    pass(&place, "gadget", &mut f, t);
    let did = dispatch(&mut f, t + 1);
    assert_eq!(did.len(), 2, "{did:?}");
    let by: Vec<(String, u32)> = f
        .launched
        .iter()
        .map(|l| (l.product.clone(), l.seq))
        .collect();
    assert_eq!(by, [("widget".into(), 1), ("gadget".into(), 2)]);
    for (run, product, n) in [(&w, "widget", 1), (&g, "gadget", 2)] {
        assert!(
            did.iter().any(
                |d| d.contains(&format!("launched job {}", jobs::label("reviewer", n)))
                    && d.contains(product)
            ),
            "{did:?}"
        );
        f.reviewed.insert(
            format!("{product}#7"),
            Reviewed {
                verdict: None,
                head: None,
                note: String::new(),
                text: Vec::new(),
            },
        );
        pass(&place, product, &mut f, t + 2);
        hand_over(&mut f, run, &format!("{product}-pr-7-review"), "approved");
        pass(&place, product, &mut f, t + 3);
        assert_eq!(run.state().unwrap().at, Position::Done);
    }
    // neither product's record is left, and beta is no longer the box's
    for p in ["widget", "gadget"] {
        std::fs::remove_dir_all(jobs::product_dir(&place.ws(p), "reviewer", p)).unwrap();
    }
    f.wss.retain(|(ws, _)| ws != "beta");
    new_run(&place, "widget", "widget#8", &head(3), "plan");
    pass(&place, "widget", &mut f, t + 10);
    dispatch(&mut f, t + 11);
    assert_eq!(f.launched.last().unwrap().seq, 3);
    assert_eq!(f.launched.last().unwrap().product, "widget");
}

// THE DISPATCHER'S PASS KEEPS TO ITS TIME (docs/shared-agents.md "How a job
// runs"): an agent whose dispatch lock another holds is waited for only as
// long as the tick has left, never the lock's own 30 seconds, so a tick
// returns within its time - launching the other agent's job when it comes
// first, and saying the agent it could not reach is passed over next tick.
#[test]
fn a_held_dispatch_lock_keeps_the_dispatcher_to_its_time() {
    let place = Place::new("cap");
    let mut f = fake(&place, 1);
    let mut d = place.declared(1);
    if let Ok(a) = d.agents.as_mut() {
        a.push(SharedAgent {
            name: "qa".into(),
            kind: SharedKind::Qa,
            focus: Some("browser".into()),
            about: None,
            concurrency: 1,
        });
    }
    f.declared = Some(d.clone());
    let t = t0();
    new_run(&place, "widget", "widget#7", &head(1), "plan");
    pass(&place, "widget", &mut f, t);
    let hold = |name: &str| {
        let lf = jobs::box_dir(&d.file, name).join("dispatch.lock");
        let held = cel_format::lock::open_append(&lf).unwrap();
        assert!(cel_format::lock::try_lock(&held).unwrap());
        held
    };
    let pass_within = |f: &mut Fake, secs: u64| {
        let began = std::time::Instant::now();
        f.until = Some(began + std::time::Duration::from_secs(secs));
        let did = jobs::tick(&d, f, t + 1).unwrap();
        let took = began.elapsed();
        assert!(
            took < std::time::Duration::from_secs(secs + 3),
            "the tick took {took:?}: {did:?}"
        );
        did
    };
    let said = |r: &Result<Vec<String>, String>| match r {
        Ok(v) => v.join(" / "),
        Err(e) => e.clone(),
    };
    // the agent it reaches first is held: it waits out the tick's time,
    // and the one after it is passed over next tick
    let held = hold("reviewer");
    let did = pass_within(&mut f, 1);
    assert_eq!(did.len(), 2, "{did:?}");
    assert!(
        said(&did[0].1).contains("its time in this tick ran out waiting for"),
        "{did:?}"
    );
    assert_eq!(did[1].0, "qa");
    assert!(said(&did[1].1).contains("passed over next tick"), "{did:?}");
    assert!(f.launched.is_empty());
    drop(held);
    // the one after it is held: the first launches its job, and the tick
    // still returns within its time
    let held = hold("qa");
    let did = pass_within(&mut f, 1);
    assert_eq!(f.launched.len(), 1, "{did:?}");
    assert_eq!(f.launched[0].product, "widget");
    assert!(
        said(&did[1].1).contains("its time in this tick ran out waiting for"),
        "{did:?}"
    );
    drop(held);
}

// A JOB HANDS OVER AND IS JUDGED THROUGH THE PATHS EVERY STEP TAKES
// (docs/shared-agents.md "How a job runs"): its step key is given to the
// PR's review alias, not widget-orch; `cel pr review`'s verdict reaches the
// run through `cel pipeline verdict`'s own check (at the run's head, by the
// alias); a handover to widget-orch without the round's key is not taken,
// and the one with it returns the step.
#[test]
fn a_jobs_verdict_and_handover_go_through_the_paths_every_step_takes() {
    let place = Place::new("paths");
    let mut f = fake(&place, 1);
    let t = t0();
    let h = head(1);
    let run = new_run(&place, "widget", "widget#7", &h, "plan");
    pass(&place, "widget", &mut f, t);
    dispatch(&mut f, t + 1);
    pass(&place, "widget", &mut f, t + 2);
    let at = (run.id().to_string(), "review".to_string(), 1);
    assert_eq!(f.key_to[&at], "widget-pr-7-review");
    // the verdict, as `cel pr review` records it: at the run's head only
    let verdict = |head: &str| cel_pipeline::Verdict {
        verdict: "changes".into(),
        head: Some(head.into()),
        note: Some("one finding".into()),
        scope_drift: None,
        by: "widget-pr-7-review".into(),
        at: String::new(),
    };
    let ws = place.ws("widget");
    assert!(
        cel_pipeline::verdicts::record(&ws, "widget", "widget#7", &verdict(&head(2)), t + 3)
            .unwrap_err()
            .contains("is at the run's current head")
    );
    assert_eq!(
        cel_pipeline::verdicts::record(&ws, "widget", "widget#7", &verdict(&h), t + 3).unwrap(),
        [run.id().to_string()]
    );
    let st = run.state().unwrap();
    assert_eq!(
        (
            st.steps[0].verdicts[0].verdict.as_str(),
            st.steps[0].verdicts[0].by.as_str()
        ),
        ("changes", "widget-pr-7-review")
    );
    // a handover with another key is not taken
    f.mailbox.push((
        "widget-orch".into(),
        Mail {
            id: "forged".into(),
            fp: format!(
                "{}:{}",
                handover_key("widget", run.id(), "review", 1),
                "0".repeat(32)
            ),
            from: "widget-pr-7-review".into(),
            message: json!({"verdict": "approved"}).to_string(),
        },
    ));
    f.reviewed.insert(
        "widget#7".into(),
        Reviewed {
            verdict: Some("changes".into()),
            head: Some(h.clone()),
            note: "one finding".into(),
            text: Vec::new(),
        },
    );
    pass(&place, "widget", &mut f, t + 4);
    assert_eq!(run.state().unwrap().steps[0].status, StepStatus::Running);
    // the one with its key returns it, through the alias's own mail
    hand_over(&mut f, &run, "widget-pr-7-review", "changes");
    pass(&place, "widget", &mut f, t + 5);
    let st = run.state().unwrap();
    assert_eq!(
        (st.at, st.steps[0].status),
        (Position::Done, StepStatus::Returned)
    );
    assert_eq!(st.steps[0].handover.as_ref().unwrap()["verdict"], "changes");
    assert_eq!(
        f.mailed
            .iter()
            .filter(|(to, _)| to == "widget-orch")
            .count(),
        0
    );
}
