//! Adopting open PRs (docs/pipelines.md "Adopting open PRs"), with a fake
//! forge and fake verdict records: each open PR becomes a run at the step
//! its pipeline and its review and checks imply, and none is passed over;
//! the record is the run engine's own events, each marked adopted, which
//! the engine reads without a problem and takes on as any run's; a PR with
//! a run is left byte for byte as it is; a dry run writes nothing; what
//! cannot be placed says why; and adopt itself starts nothing.

use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::rc::Rc;

use cel_pipeline::adopt::{adopt, checks_of, review_of, Ask, Checks, Outcome, Reads, Review};
use cel_pipeline::engine::{tick, Answer, CardAsk, Cards};
use cel_pipeline::shared::{Declared, SharedAgent, SharedKind};
use cel_pipeline::steps::{Hands, KeyAt, Launch, Mail, Shutdown, Spawn, Spent, StepKey};
use cel_pipeline::{Event, Position, Run, RunState, StepStatus, EVENTS};
use serde_json::{json, Map, Value};

struct Ws(PathBuf);

impl Ws {
    fn new(name: &str) -> Ws {
        let d = std::env::temp_dir().join(format!("cel-adopt-{}-{name}", std::process::id()));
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

/// intake (the product agent) > implement (a one-time agent, which makes
/// the PR) > review (back to implement on changes) > check (a script) >
/// land.
fn pipeline() -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h", "back_edges": 3},
        "steps": [
            {"id": "intake", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"},
             "returns": {"task": "text", "acceptance_criteria": "criterion[]",
                         "base_ref": "ref", "size_estimate": "number"}},
            {"id": "implement", "kind": "agent", "lifespan": "one-time", "max_rounds": 3,
             "takes": {"task": "text", "acceptance_criteria": "criterion[]"},
             "returns": {"pr": "pr", "branch": "ref", "head": "sha", "summary": "text"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"pr": "pr", "head": "sha", "acceptance_criteria": "criterion[]"},
             "returns": {"verdict": "approved|changes", "findings": "finding[]",
                         "scope_drift": "none|scope|size"},
             "next": [{"if": "verdict=changes", "to": "implement"},
                      {"if": "scope_drift!=none", "to": "ask"}]},
            {"id": "check", "kind": "script", "run": "make check PR={pr}",
             "takes": {"pr": "pr"}, "returns": {"report": "text"}},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}", "takes": {"pr": "pr"}}
        ]
    })
}

/// The pipeline with step `id` changed by `f`.
fn with(id: &str, f: impl FnOnce(&mut Value)) -> Value {
    let mut p = pipeline();
    let step = p["steps"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|s| s["id"] == id)
        .unwrap();
    f(step);
    p
}

fn head(n: u64) -> String {
    format!("{:040x}", 0x00ab_c000 + n)
}

/// An open PR of widget, ready for review, as lib/forge.sh gives one.
fn pr(n: u64) -> Value {
    json!({
        "number": n, "title": format!("Change {n}"), "state": "open",
        "head_sha": head(n), "head_ref": format!("change-{n}"), "base_ref": "main",
        "author": "octo-bot", "draft": false, "mergeable": "clean",
        "url": format!("https://forge.example/acme/widget/pulls/{n}"),
    })
}

/// A verdict as `cel pr review` records it.
fn verdict(v: &str, n: u64, head: &str) -> Value {
    json!({"verdict": v, "by": format!("widget-pr-{n}-review"), "note": format!("note on {n}"),
           "head": head, "at": "2026-12-09T01:00:00Z"})
}

fn checks(n: u64, list: &[(&str, &str, Option<&str>)]) -> Value {
    let checks: Vec<Value> = list
        .iter()
        .map(|(name, status, conclusion)| json!({"name": name, "status": status, "conclusion": conclusion}))
        .collect();
    json!({"head_sha": head(n), "base_ref": "main", "checks": checks,
           "required": [], "protection": "unprotected"})
}

/// The forge and the verdict records, faked: what a test says they hold,
/// and every read made of them.
#[derive(Default)]
struct Forge {
    open: Vec<Value>,
    recorded: HashMap<u64, Value>,
    decision: HashMap<u64, String>,
    checks: HashMap<u64, Value>,
    /// The list of open PRs cannot be read.
    list_fails: bool,
    read: Vec<String>,
    /// What another writer does while PR `n`'s review is being read: work
    /// on the product's runs in the middle of an adoption.
    meanwhile: HashMap<u64, Box<dyn FnOnce()>>,
}

impl Reads for Forge {
    fn open_prs(&mut self, repo: &str) -> Result<Vec<Value>, String> {
        self.read.push(format!("open {repo}"));
        if self.list_fails {
            return Err("gh: Bad Gateway (HTTP 502)".into());
        }
        Ok(self.open.clone())
    }
    fn pr(&mut self, repo: &str, number: u64) -> Result<Value, String> {
        self.read.push(format!("pr {repo}#{number}"));
        self.open
            .iter()
            .find(|p| p["number"] == number)
            .cloned()
            .ok_or_else(|| "no such pull request".into())
    }
    fn review(
        &mut self,
        repo: &str,
        number: u64,
        _head: &str,
    ) -> Result<(Option<Value>, Option<String>), String> {
        self.read.push(format!("review {repo}#{number}"));
        if let Some(f) = self.meanwhile.remove(&number) {
            f();
        }
        Ok((
            self.recorded.get(&number).cloned(),
            Some(
                self.decision
                    .get(&number)
                    .cloned()
                    .unwrap_or_else(|| "none".into()),
            ),
        ))
    }
    fn checks(&mut self, repo: &str, number: u64) -> Result<Value, String> {
        self.read.push(format!("checks {repo}#{number}"));
        self.checks
            .get(&number)
            .cloned()
            .ok_or_else(|| "no checks answer".into())
    }
}

/// `cel pipeline adopt widget` (or one PR of it), by the owner, at `now`.
fn go(
    ws: &Path,
    forge: &mut Forge,
    doc: &Value,
    only: Option<u64>,
    now: i64,
    dry_run: bool,
) -> BTreeMap<String, Outcome> {
    go_with(ws, forge, Ok(doc), only, now, dry_run)
}

fn go_with(
    ws: &Path,
    forge: &mut Forge,
    pipeline: Result<&Value, String>,
    only: Option<u64>,
    now: i64,
    dry_run: bool,
) -> BTreeMap<String, Outcome> {
    go_declared(ws, forge, pipeline, only, now, dry_run, &box_of(&[]))
}

/// The box's shared agents file, declaring the reviewers named.
fn box_of(reviewers: &[&str]) -> Declared {
    Declared {
        file: "/box/cel/shared/agents.yaml".into(),
        agents: Ok(reviewers
            .iter()
            .map(|n| SharedAgent {
                name: (*n).into(),
                kind: SharedKind::Reviewer,
                focus: None,
                about: None,
                concurrency: 1,
            })
            .collect()),
    }
}

fn go_declared(
    ws: &Path,
    forge: &mut Forge,
    pipeline: Result<&Value, String>,
    only: Option<u64>,
    now: i64,
    dry_run: bool,
    shared: &Declared,
) -> BTreeMap<String, Outcome> {
    let repos = ["widget".to_string()];
    let ask = Ask {
        product: "widget",
        repos: &repos,
        only: only.map(|n| ("widget", n)),
        pipeline,
        by: "owner",
        now,
        dry_run,
        shared,
    };
    let done = adopt(ws, &ask, forge);
    assert_eq!(done.errors, Vec::<String>::new());
    done.prs.into_iter().map(|r| (r.pr, r.outcome)).collect()
}

/// The run a PR was adopted as, where it is, and why.
fn adopted(out: &BTreeMap<String, Outcome>, pr: &str) -> (String, String, String) {
    match &out[pr] {
        Outcome::Adopted {
            run: Some(id),
            at,
            said,
        } => (id.clone(), at.clone(), said.clone()),
        other => panic!("{pr} was not adopted: {other:?}"),
    }
}

fn why_not(out: &BTreeMap<String, Outcome>, pr: &str) -> String {
    match &out[pr] {
        Outcome::NotAdopted { why } => why.clone(),
        other => panic!("{pr}: {other:?}"),
    }
}

fn state(ws: &Path, id: &str) -> RunState {
    Run::open(ws, "widget", id).unwrap().state().unwrap()
}

fn lines(ws: &Path, id: &str) -> Vec<Value> {
    std::fs::read_to_string(ws.join(".cel/runs/widget").join(id).join(EVENTS))
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect()
}

fn step<'a>(st: &'a RunState, id: &str) -> &'a cel_pipeline::StepState {
    st.steps.iter().find(|s| s.id == id).unwrap()
}

/// Every file under `dir`, with its bytes.
fn tree(dir: &Path) -> BTreeMap<PathBuf, Vec<u8>> {
    let mut out = BTreeMap::new();
    let mut todo = vec![dir.to_path_buf()];
    while let Some(d) = todo.pop() {
        for e in std::fs::read_dir(&d).into_iter().flatten().flatten() {
            let p = e.path();
            if p.is_dir() {
                out.insert(p.clone(), Vec::new());
                todo.push(p);
            } else {
                out.insert(p.clone(), std::fs::read(&p).unwrap());
            }
        }
    }
    out
}

/// One open PR in each state: 1 with no verdict, 2 with changes asked for
/// at its head, 3 approved with green checks, 4 approved with a check
/// still running, 5 approved with a failed check, 6 with a verdict for an
/// older head, 7 a draft, 8 approved by the forge's own review decision.
fn every_state() -> Forge {
    let mut f = Forge {
        open: (1..=8).map(pr).collect(),
        ..Forge::default()
    };
    f.open[6]["draft"] = json!(true);
    f.recorded.insert(2, verdict("changes", 2, &head(2)));
    f.recorded.insert(3, verdict("approved", 3, &head(3)));
    f.recorded.insert(4, verdict("approved", 4, &head(4)));
    f.recorded.insert(5, verdict("approved", 5, &head(5)));
    f.recorded.insert(6, verdict("approved", 6, &head(99)));
    f.decision.insert(8, "approved".into());
    f.checks.insert(
        3,
        checks(
            3,
            &[
                ("tests", "completed", Some("success")),
                ("lint", "completed", Some("skipped")),
            ],
        ),
    );
    f.checks.insert(
        4,
        checks(
            4,
            &[
                ("tests", "in_progress", None),
                ("lint", "completed", Some("success")),
            ],
        ),
    );
    f.checks.insert(
        5,
        checks(
            5,
            &[
                ("tests", "completed", Some("failure")),
                ("lint", "completed", Some("success")),
            ],
        ),
    );
    f.checks.insert(8, checks(8, &[]));
    f
}

#[test]
fn every_open_pr_becomes_a_run_at_the_step_its_review_and_checks_imply() {
    let ws = Ws::new("states");
    let mut forge = every_state();
    let out = go(&ws.0, &mut forge, &pipeline(), None, t0(), false);

    // none is passed over: every open PR is in the answer
    let all: Vec<String> = (1..=8).map(|n| format!("widget#{n}")).collect();
    assert_eq!(out.keys().cloned().collect::<Vec<_>>(), all);

    // no verdict for its head, or one for an older head: at review, which
    // has not started
    for (pr, why) in [
        ("widget#1", "no review verdict is on record for its head"),
        ("widget#6", "the verdict on record is for an older head"),
    ] {
        let (id, at, said) = adopted(&out, pr);
        assert_eq!(at, "review");
        assert!(said.contains(why), "{said}");
        let st = state(&ws.0, &id);
        assert_eq!((st.status(), st.at), ("running", Position::Step(2)), "{pr}");
        assert_eq!(step(&st, "review").status, StepStatus::Pending);
        assert_eq!(step(&st, "review").rounds, 0);
        assert!(step(&st, "review").verdicts.is_empty());
    }

    // changes asked for at its head: back at implement by review's own
    // rule, the round the PR was built in counted
    let (id, at, said) = adopted(&out, "widget#2");
    assert_eq!(at, "implement");
    assert!(
        said.contains("widget-pr-2-review asked for changes at its head")
            && said.contains("review's rule next[0] (verdict=changes) sends it back for round 2"),
        "{said}"
    );
    let st = state(&ws.0, &id);
    assert_eq!(st.at, Position::Step(1));
    assert_eq!(step(&st, "implement").rounds, 1);
    assert_eq!(step(&st, "review").status, StepStatus::Returned);
    assert_eq!(
        step(&st, "review").handover.as_ref().unwrap()["verdict"],
        "changes"
    );
    let last = st.moves.last().unwrap();
    assert_eq!(
        (last.from, last.to, last.rule, last.cond.as_deref()),
        (
            Position::Step(2),
            Position::Step(1),
            Some(0),
            Some("verdict=changes")
        )
    );

    // approved at its head, no check failed: at the step after review,
    // which has not started - whether its checks are green, still running
    // or none, and whether the approval is recorded or the forge's own
    for (pr, checks, by) in [
        ("widget#3", "green", "widget-pr-3-review"),
        ("widget#4", "running", "widget-pr-4-review"),
        ("widget#8", "none", "forge"),
    ] {
        let (id, at, said) = adopted(&out, pr);
        assert_eq!(at, "check", "{pr}");
        assert!(
            said.contains(&format!("{by} approved it at its head")),
            "{said}"
        );
        let st = state(&ws.0, &id);
        assert_eq!(st.at, Position::Step(3));
        assert_eq!(step(&st, "check").status, StepStatus::Pending);
        assert_eq!(step(&st, "land").status, StepStatus::Pending);
        let a = st.adopted.as_ref().unwrap();
        assert_eq!(
            (a.review.as_str(), a.checks.as_deref()),
            ("approved", Some(checks))
        );
        let v = &step(&st, "review").verdicts;
        assert_eq!(v.len(), 1);
        assert_eq!((v[0].verdict.as_str(), v[0].by.as_str()), ("approved", by));
        assert_eq!(v[0].head.as_deref(), Some(a.head.as_str()));
    }

    // approved, but a check failed there: it fits no step, and says why
    let why = why_not(&out, "widget#5");
    assert!(
        why.contains("a check failed there (tests)") && why.contains("fits no step"),
        "{why}"
    );
    // a draft is not adopted
    assert!(why_not(&out, "widget#7").contains("it is a draft"));

    // six runs, and each one's record has no problem
    let runs = Run::all(&ws.0, Some("widget")).unwrap();
    assert_eq!(runs.len(), 6);
    for r in &runs {
        let st = r.state().unwrap();
        assert_eq!(st.problems, Vec::<String>::new());
        assert_eq!(st.halted_why(), None);
        assert_eq!(st.start, "adopt");
        // no step ran for it: it has cost nothing and been active no time
        assert_eq!(format!("USD {:.2}", st.cost_usd()), "USD 0.00");
        assert_eq!(st.active_secs(), 0);
    }

    // checks are read only for a PR approved at its head
    let checked: Vec<&String> = forge
        .read
        .iter()
        .filter(|r| r.starts_with("checks"))
        .collect();
    assert_eq!(
        checked,
        [
            "checks widget#3",
            "checks widget#4",
            "checks widget#5",
            "checks widget#8"
        ]
    );
}

#[test]
fn an_adopted_step_hands_over_what_the_pr_and_its_review_give() {
    let ws = Ws::new("handover");
    let mut forge = every_state();
    let out = go(&ws.0, &mut forge, &pipeline(), Some(3), t0(), false);
    let st = state(&ws.0, &adopted(&out, "widget#3").0);
    assert_eq!(st.input, obj(json!({"request": "Change 3"})));
    assert_eq!(
        step(&st, "intake").handover,
        Some(obj(json!({"task": "Change 3", "acceptance_criteria": [],
                        "base_ref": "main", "size_estimate": 0})))
    );
    assert_eq!(
        step(&st, "implement").handover,
        Some(obj(
            json!({"pr": "widget#3", "branch": "change-3", "head": head(3),
                        "summary": "Change 3"})
        ))
    );
    assert_eq!(
        step(&st, "review").handover,
        Some(obj(
            json!({"verdict": "approved", "findings": [], "scope_drift": "none"})
        ))
    );
}

#[test]
fn the_record_is_the_run_engines_own_events_each_marked_adopted() {
    let ws = Ws::new("record");
    let mut forge = every_state();
    let now = t0();
    let out = go(&ws.0, &mut forge, &pipeline(), Some(2), now, false);
    let (id, _, _) = adopted(&out, "widget#2");
    let log = lines(&ws.0, &id);
    let got: Vec<Value> = log
        .iter()
        .map(|l| {
            json!([
                l["seq"],
                l["by"],
                l["event"],
                l.get("step").or(l.get("to")),
                l["adopted"].is_object() || l["adopted"] == true
            ])
        })
        .collect();
    assert_eq!(
        Value::Array(got),
        json!([
            [1, "owner", "run_created", null, true],
            [2, "owner", "step_started", "intake", true],
            [3, "owner", "step_returned", "intake", true],
            [4, "owner", "moved", "implement", true],
            [5, "owner", "step_started", "implement", true],
            [6, "owner", "step_returned", "implement", true],
            [7, "owner", "moved", "review", true],
            [8, "owner", "step_started", "review", true],
            [9, "owner", "step_returned", "review", true],
            [10, "widget-pr-2-review", "verdict", "review", true],
            [11, "owner", "moved", "implement", true],
        ])
    );
    // how the run began is its first line's to say
    assert_eq!(log[0]["start"], "adopt");
    assert_eq!(
        log[0]["adopted"],
        json!({"pr": "widget#2", "head": head(2), "review": "changes", "checks": null})
    );
    assert_eq!(log[0]["pipeline"], pipeline());
    // the verdict is the recorded one, at its head; the move names its rule
    assert_eq!(
        (&log[9]["verdict"], &log[9]["head"], &log[9]["note"]),
        (&json!("changes"), &json!(head(2)), &json!("note on 2"))
    );
    assert_eq!(
        (&log[10]["from"], &log[10]["rule"], &log[10]["if"]),
        (&json!("review"), &json!(0), &json!("verdict=changes"))
    );
    // every line was written at the one time: no step ran, none was active
    assert!(log.iter().all(|l| l["at"] == log[0]["at"]));

    // what the engine writes next is not adopted, and the record still has
    // no problem
    let run = Run::open(&ws.0, "widget", &id).unwrap();
    run.append_at(
        "steward",
        now + 5,
        &Event::Started {
            step: "implement".into(),
            image: None,
        },
    )
    .unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.adopted.as_ref().unwrap().events, 11);
    assert_eq!((st.events, st.problems.len()), (12, 0));
    assert_eq!(step(&st, "implement").rounds, 2);
    assert!(lines(&ws.0, &id)[11].get("adopted").is_none());

    // a later line that claims to be adopted is a problem: the run halts
    let at = lines(&ws.0, &id)[11]["at"].clone();
    let forged = json!({"seq": 13, "at": at, "by": "widget-a1b2-implement-r2", "event": "step_returned",
        "step": "implement", "adopted": true,
        "handover": {"pr": "widget#2", "branch": "change-2", "head": head(2), "summary": "done"}});
    let mut text = std::fs::read_to_string(run.events_path()).unwrap();
    text.push_str(&format!("{forged}\n"));
    std::fs::write(run.events_path(), text).unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.status(), "halted");
    assert!(st.problems[0].contains("line 13 (seq 13): it is marked adopted, but only the first events of a run that cel pipeline adopt made are"), "{:?}", st.problems);
    assert_eq!(step(&st, "implement").status, StepStatus::Running);
}

#[test]
fn an_event_marked_adopted_in_a_run_started_another_way_is_a_problem() {
    let ws = Ws::new("forged");
    let run = Run::create(
        &ws.0,
        &pipeline(),
        "owner",
        obj(json!({"request": "Add a widget"})),
        "owner",
    )
    .unwrap();
    let at = lines(&ws.0, run.id())[0]["at"].clone();
    let forged = json!({"seq": 2, "at": at, "by": "owner", "event": "step_started", "step": "intake", "adopted": true});
    let mut text = std::fs::read_to_string(run.events_path()).unwrap();
    text.push_str(&format!("{forged}\n"));
    std::fs::write(run.events_path(), text).unwrap();
    let st = run.state().unwrap();
    assert_eq!(st.adopted, None);
    assert!(
        st.problems[0].contains("it is marked adopted"),
        "{:?}",
        st.problems
    );
    assert_eq!(step(&st, "intake").status, StepStatus::Pending);
}

/// A run of widget started the usual way: at implement, started, its PR
/// not made yet.
fn at_implement(ws: &Path) -> Run {
    let run = Run::create(
        ws,
        &pipeline(),
        "owner",
        obj(json!({"request": "Add a widget"})),
        "owner",
    )
    .unwrap();
    for ev in [
        Event::Started {
            step: "intake".into(),
            image: None,
        },
        Event::Returned {
            step: "intake".into(),
            handover: obj(
                json!({"task": "Add a widget", "acceptance_criteria": [], "base_ref": "main", "size_estimate": 1}),
            ),
        },
        Event::Moved {
            to: "implement".into(),
            rule: None,
            cond: None,
            reason: None,
            limit: None,
            then: None,
        },
        Event::Started {
            step: "implement".into(),
            image: None,
        },
    ] {
        run.append("steward", &ev).unwrap();
    }
    run
}

/// The run's implement step returns, having made widget#`n`.
fn makes_pr(run: &Run, n: u64) {
    let handover = json!({"pr": format!("widget#{n}"), "branch": format!("change-{n}"), "head": head(n), "summary": "Added"});
    run.append(
        "steward",
        &Event::Returned {
            step: "implement".into(),
            handover: obj(handover),
        },
    )
    .unwrap();
}

#[test]
fn adopting_again_changes_no_byte_and_a_pr_with_a_run_is_left_as_it_is() {
    let ws = Ws::new("twice");
    // widget#9 has a run started the usual way, which has made its PR
    let own = at_implement(&ws.0);
    makes_pr(&own, 9);
    let mut forge = every_state();
    forge.open.push(pr(9));
    let now = t0();
    let first = go(&ws.0, &mut forge, &pipeline(), None, now, false);
    assert_eq!(
        first["widget#9"],
        Outcome::Already {
            run: own.id().to_string()
        }
    );
    let runs = ws.0.join(".cel/runs");
    let before = tree(&runs);
    assert_eq!(Run::all(&ws.0, Some("widget")).unwrap().len(), 7);

    // again, later: every PR that became a run is found by its repo and
    // number and left as it is; what was not adopted still is not
    forge.read.clear();
    let second = go(&ws.0, &mut forge, &pipeline(), None, now + 3600, false);
    for n in [1, 2, 3, 4, 6, 8] {
        let pr = format!("widget#{n}");
        assert_eq!(
            second[&pr],
            Outcome::Already {
                run: adopted(&first, &pr).0
            },
            "{pr}"
        );
    }
    assert_eq!(second["widget#9"], first["widget#9"]);
    assert_eq!(second["widget#5"], first["widget#5"]);
    assert_eq!(second["widget#7"], first["widget#7"]);
    assert_eq!(tree(&runs), before);
    // a PR with a run is not read again, past the list it is in
    assert!(
        !forge.read.iter().any(|r| r.ends_with("widget#2")),
        "{:?}",
        forge.read
    );

    // the same, one PR at a time
    let one = go(&ws.0, &mut forge, &pipeline(), Some(2), now + 7200, false);
    assert_eq!(one["widget#2"], second["widget#2"]);
    assert_eq!(tree(&runs), before);
}

#[test]
fn a_run_made_or_written_for_a_pr_while_adopt_reads_the_forge_is_found_before_adopt_files() {
    let ws = Ws::new("meanwhile");
    // a run started the usual way is still making its PR when adopt begins
    let own = at_implement(&ws.0);
    let mut forge = Forge {
        open: vec![pr(1), pr(2), pr(3)],
        ..Forge::default()
    };
    // after adopt has looked through the runs, and before it files: while
    // it reads widget#1's review a run is started for widget#1, and while
    // it reads widget#2's the run already there makes widget#2
    let started = Rc::new(RefCell::new(None));
    let (dir, into) = (ws.0.clone(), Rc::clone(&started));
    forge.meanwhile.insert(
        1,
        Box::new(move || {
            let run = at_implement(&dir);
            makes_pr(&run, 1);
            *into.borrow_mut() = Some(run.id().to_string());
        }),
    );
    let making = own.clone();
    forge
        .meanwhile
        .insert(2, Box::new(move || makes_pr(&making, 2)));
    let out = go(&ws.0, &mut forge, &pipeline(), None, t0(), false);
    assert!(forge.meanwhile.is_empty());

    // each is found just before adopt would file its run, and said to
    // have one: no PR is given a second run
    let started = started.borrow().clone().unwrap();
    assert_eq!(
        out["widget#1"],
        Outcome::Already {
            run: started.clone()
        }
    );
    assert_eq!(
        out["widget#2"],
        Outcome::Already {
            run: own.id().to_string()
        }
    );
    // a PR nothing else took is adopted as ever
    let (third, at, _) = adopted(&out, "widget#3");
    assert_eq!(at, "review");
    let runs: Vec<String> = Run::all(&ws.0, Some("widget"))
        .unwrap()
        .iter()
        .map(|r| r.id().to_string())
        .collect();
    let mut want = vec![own.id().to_string(), started, third];
    want.sort();
    assert_eq!(runs, want);
}

#[test]
fn a_dry_run_says_what_would_be_adopted_and_writes_nothing() {
    let ws = Ws::new("dry");
    let mut forge = every_state();
    let out = go(&ws.0, &mut forge, &pipeline(), None, t0(), true);
    let said: Vec<(&str, Option<&str>)> = out
        .iter()
        .map(|(pr, o)| {
            (
                pr.as_str(),
                match o {
                    Outcome::Adopted { run: None, at, .. } => Some(at.as_str()),
                    Outcome::NotAdopted { .. } => None,
                    other => panic!("{pr}: {other:?}"),
                },
            )
        })
        .collect();
    assert_eq!(
        said,
        [
            ("widget#1", Some("review")),
            ("widget#2", Some("implement")),
            ("widget#3", Some("check")),
            ("widget#4", Some("check")),
            ("widget#5", None),
            ("widget#6", Some("review")),
            ("widget#7", None),
            ("widget#8", Some("check")),
        ]
    );
    assert_eq!(tree(&ws.0), BTreeMap::new());
}

// AN ADOPTED PR IS A RUN AS ONE `run start` MAKES: a step a shared agent owns
// is checked against the box's shared agents, so a pipeline naming one the
// box does not declare adopts nothing and writes nothing.
#[test]
fn adopt_refuses_a_pipeline_naming_a_shared_agent_the_box_does_not_declare() {
    let ws = Ws::new("shared");
    let mut forge = Forge {
        open: vec![pr(1)],
        ..Forge::default()
    };
    let doc = with("review", |s| s["owner"] = json!("shared:reviewer"));
    let out = go(&ws.0, &mut forge, &doc, None, t0(), false);
    assert_eq!(
        why_not(&out, "widget#1"),
        "widget's pipeline file is not valid (1 problem, the first: steps.review.owner: \"shared:reviewer\" is not a shared agent of this box (declared in /box/cel/shared/agents.yaml: none): declare it in that file (docs/shared-agents.md), or use owner: product-agent): see cel pipeline validate widget"
    );
    assert_eq!(tree(&ws.0), BTreeMap::new());
    let out = go_declared(
        &ws.0,
        &mut forge,
        Ok(&doc),
        None,
        t0(),
        true,
        &box_of(&["reviewer"]),
    );
    assert!(
        matches!(&out["widget#1"], Outcome::Adopted { at, .. } if at == "review"),
        "{out:?}"
    );
}

#[test]
fn a_pr_that_cannot_be_placed_says_why_and_nothing_is_written_for_it() {
    let ws = Ws::new("unplaced");
    let mut forge = Forge {
        open: vec![pr(1), pr(2)],
        ..Forge::default()
    };
    forge.recorded.insert(2, verdict("changes", 2, &head(2)));
    let both = |out: &BTreeMap<String, Outcome>, want: &str| {
        for pr in ["widget#1", "widget#2"] {
            let why = why_not(out, pr);
            assert!(why.contains(want), "{pr}: {why}");
        }
    };

    // the product has no pipeline file, or one that is not valid
    let out = go_with(
        &ws.0,
        &mut forge,
        Err("widget has no pipeline file (.cel/pipelines/widget.yaml)".into()),
        None,
        t0(),
        false,
    );
    both(&out, "widget has no pipeline file");
    let mut bad = pipeline();
    bad["limits"] = json!({});
    let out = go(&ws.0, &mut forge, &bad, None, t0(), false);
    both(
        &out,
        "widget's pipeline file is not valid (2 problems, the first: limits.budget_usd: missing",
    );

    // no step of the pipeline makes a PR
    let no_pr = json!({
        "pipeline": "widget", "version": 1, "limits": {"budget_usd": 5, "active_time": "2h"},
        "steps": [{"id": "note", "kind": "script", "run": "true", "takes": {"request": "text"}}]
    });
    let out = go(&ws.0, &mut forge, &no_pr, None, t0(), false);
    both(&out, "no step of widget's pipeline returns a pull request (a field of type pr), so an open PR fits no step");

    // a step before the PR is made returns what an open PR does not give
    let risky = with("intake", |s| s["returns"]["risk"] = json!("low|high"));
    let out = go(&ws.0, &mut forge, &risky, None, t0(), false);
    both(&out, "intake comes before the pull request is made and returns risk (low|high), which an open PR does not give");

    // changes were asked for, and review has no rule that sends a change
    // back: that PR fits no step, the one with no verdict still does
    let no_way_back = with("review", |s| {
        s["next"] = json!([{"if": "scope_drift!=none", "to": "ask"}])
    });
    let out = go(&ws.0, &mut forge, &no_way_back, None, t0(), true);
    assert!(matches!(&out["widget#1"], Outcome::Adopted { at, .. } if at == "review"));
    let why = why_not(&out, "widget#2");
    assert!(why.contains("review has no rule that sends a change back for that: by widget's pipeline the run would go on to check as if the change were approved, so it fits no step"), "{why}");

    // one PR, by its number: merged since
    forge.open[0]["state"] = json!("merged");
    let out = go(&ws.0, &mut forge, &pipeline(), Some(1), t0(), false);
    assert_eq!(
        why_not(&out, "widget#1"),
        "it is merged, not open: only an open PR is adopted"
    );
    // a forge that names no head for it
    forge.open[0] = pr(1);
    forge.open[0]["head_sha"] = Value::Null;
    let out = go(&ws.0, &mut forge, &pipeline(), Some(1), t0(), false);
    assert!(why_not(&out, "widget#1").contains("its forge names no head commit for it"));

    // no run was made, and nothing at all was written: not even the lock
    // new runs are made under is taken for a PR that fits no step
    assert!(Run::all(&ws.0, Some("widget")).unwrap().is_empty());
    let files: Vec<(PathBuf, Vec<u8>)> = tree(&ws.0)
        .into_iter()
        .filter(|(p, _)| p.is_file())
        .collect();
    assert!(files.is_empty(), "{files:?}");
}

#[test]
fn a_pr_approved_at_a_head_that_conflicts_with_its_base_fits_no_step() {
    let ws = Ws::new("conflict");
    let mut forge = Forge {
        open: vec![pr(1), pr(2), pr(3)],
        ..Forge::default()
    };
    for p in &mut forge.open {
        p["mergeable"] = json!("conflicting");
    }
    forge.recorded.insert(2, verdict("changes", 2, &head(2)));
    forge.recorded.insert(3, verdict("approved", 3, &head(3)));
    forge
        .checks
        .insert(3, checks(3, &[("tests", "completed", Some("success"))]));
    let out = go(&ws.0, &mut forge, &pipeline(), None, t0(), true);
    // before an approval a conflict is the review's to see and the next
    // round's to resolve: those PRs enter as any other
    assert!(matches!(&out["widget#1"], Outcome::Adopted { at, .. } if at == "review"));
    assert!(matches!(&out["widget#2"], Outcome::Adopted { at, .. } if at == "implement"));
    // approved, it cannot land as it is, and nothing after review takes it
    // back
    let why = why_not(&out, "widget#3");
    assert!(
        why.contains("it conflicts with its base branch: resolving that makes a new head, which is reviewed again")
            && why.contains("so it fits no step. Adopt it once it is rebased: it then enters at review"),
        "{why}"
    );
}

#[test]
fn a_list_that_cannot_be_read_and_a_run_that_cannot_be_read_adopt_nothing() {
    let ws = Ws::new("unread");
    let repos = ["widget".to_string()];
    let doc = pipeline();
    let none = box_of(&[]);
    let ask = |dry_run| Ask {
        product: "widget",
        repos: &repos,
        only: None,
        pipeline: Ok(&doc),
        by: "owner",
        now: t0(),
        dry_run,
        shared: &none,
    };
    let mut forge = Forge {
        open: vec![pr(1)],
        list_fails: true,
        ..Forge::default()
    };
    let done = adopt(&ws.0, &ask(false), &mut forge);
    assert!(done.prs.is_empty());
    assert_eq!(done.errors, ["widget's open PRs cannot be read from its forge, so none of them is adopted: gh: Bad Gateway (HTTP 502)"]);
    assert_eq!(tree(&ws.0), BTreeMap::new());

    // a run whose record cannot be read may be any PR's: nothing is
    // adopted beside it
    forge.list_fails = false;
    let dir = ws.0.join(".cel/runs/widget/261209-101010-aaaa");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join(EVENTS), "{\"seq\":1,\"at\":\"2026-12-09T10:10:10+00:00\",\"by\":\"owner\",\"event\":\"step_started\",\"step\":\"intake\"}\n").unwrap();
    let done = adopt(&ws.0, &ask(true), &mut forge);
    assert_eq!(done.prs.len(), 1);
    match &done.prs[0].outcome {
        Outcome::NotAdopted { why } => assert!(
            why.contains("whether it already has a run cannot be told: run 261209-101010-aaaa of widget cannot be read"),
            "{why}"
        ),
        other => panic!("{other:?}"),
    }
}

#[test]
fn steps_between_the_pr_and_its_review_are_skipped_for_a_reviewed_pr_and_run_for_another() {
    let ws = Ws::new("between");
    let mut p = pipeline();
    p["steps"].as_array_mut().unwrap().insert(
        2,
        json!({"id": "tests", "kind": "script", "run": "make test", "takes": {"head": "sha"},
               "returns": {"log": "text"}}),
    );
    let mut forge = Forge {
        open: vec![pr(1), pr(2)],
        ..Forge::default()
    };
    forge.recorded.insert(2, verdict("changes", 2, &head(2)));
    let out = go(&ws.0, &mut forge, &p, None, t0(), false);

    // no verdict: nothing says tests ran for it, so the run is there
    let (id, at, _) = adopted(&out, "widget#1");
    assert_eq!(at, "tests");
    assert_eq!(
        step(&state(&ws.0, &id), "tests").status,
        StepStatus::Pending
    );

    // reviewed at its head: it is past tests, which did not run in this run
    let (id, at, _) = adopted(&out, "widget#2");
    assert_eq!(at, "implement");
    let st = state(&ws.0, &id);
    let tests = step(&st, "tests");
    assert_eq!((tests.status, tests.rounds), (StepStatus::Skipped, 0));
    assert!(tests
        .reason
        .as_deref()
        .unwrap()
        .starts_with("adopted: widget#2 was reviewed at its head before this run began"));
    assert_eq!(st.problems, Vec::<String>::new());
}

#[test]
fn a_review_step_that_returns_what_no_record_gives_runs_in_the_pipeline() {
    let ws = Ws::new("rerun");
    let p = with("review", |s| s["returns"]["risk"] = json!("low|high"));
    let mut forge = Forge {
        open: vec![pr(3)],
        ..Forge::default()
    };
    forge.recorded.insert(3, verdict("approved", 3, &head(3)));
    let out = go(&ws.0, &mut forge, &p, None, t0(), false);
    let (id, at, said) = adopted(&out, "widget#3");
    assert_eq!(at, "review");
    assert!(said.contains("its verdict (approved at") && said.contains("review also returns risk (low|high), which no record of its review gives, so review runs in the pipeline"), "{said}");
    let st = state(&ws.0, &id);
    let review = step(&st, "review");
    assert_eq!(
        (review.status, review.rounds, review.verdicts.len()),
        (StepStatus::Pending, 0, 1)
    );
    assert_eq!(st.problems, Vec::<String>::new());
    // its checks decide nothing here, and are not read
    assert!(!forge.read.iter().any(|r| r.starts_with("checks")));
}

/// `cel decide`, faked: the cards asked.
#[derive(Default)]
struct Decide {
    asked: Vec<CardAsk>,
}

impl Cards for Decide {
    fn ask(&mut self, c: &CardAsk) -> Result<String, String> {
        self.asked.push(c.clone());
        Ok(format!("card-{}", self.asked.len()))
    }
    fn answer(&mut self, _id: &str) -> Result<Answer, String> {
        Ok(Answer::Open)
    }
    fn tell(&mut self, _to: &str, _text: &str) -> Result<(), String> {
        Ok(())
    }
}

/// The steward's hands, faked: what the run engine starts and mails.
#[derive(Default)]
struct Hand {
    launched: Vec<Launch>,
    shut: Vec<Shutdown>,
    spawned: Vec<Spawn>,
    mailed: Vec<(String, String)>,
    keys: HashMap<(String, String, u32), String>,
}

impl Hands for Hand {
    fn bring_out(
        &mut self,
        _: &cel_pipeline::steps::BringOut,
    ) -> Result<cel_pipeline::steps::BroughtOut, String> {
        Err("no sandbox here".into())
    }
    fn launch(&mut self, l: &Launch) -> Result<(), String> {
        self.launched.push(l.clone());
        Ok(())
    }
    fn image(
        &mut self,
        _product: &str,
        _variant: &str,
    ) -> Result<Option<cel_pipeline::StepImage>, String> {
        Ok(None)
    }
    fn gone(&mut self, _k: &StepKey) -> Option<String> {
        None
    }
    fn shut_down(&mut self, s: &Shutdown) -> Result<(), String> {
        self.shut.push(s.clone());
        Ok(())
    }
    fn stop(&mut self, _unit: &str, _dir: &Path) -> Result<(), String> {
        Ok(())
    }
    fn mail(&mut self, to: &str, text: &str) -> Result<(), String> {
        self.mailed.push((to.into(), text.into()));
        Ok(())
    }
    fn keep_key(&mut self, k: &StepKey, key: &str) -> Result<KeyAt, String> {
        self.keys
            .insert((k.run.clone(), k.step.clone(), k.round), key.into());
        Ok(KeyAt::Host)
    }
    fn kept_key(&mut self, k: &StepKey) -> Result<Option<String>, String> {
        Ok(self
            .keys
            .get(&(k.run.clone(), k.step.clone(), k.round))
            .cloned())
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
    fn touches(
        &mut self,
        _pr: &str,
        _globs: &[String],
    ) -> Result<Option<(String, String)>, String> {
        Ok(None)
    }
    fn spent(&mut self, _s: &Spent) -> Result<f64, String> {
        Ok(0.0)
    }
    fn out_of_time(&mut self) -> bool {
        false
    }
    // no shared agent's step is adopted here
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

/// One tick of the run engine over widget's runs: what it did, by run.
fn pass(
    ws: &Path,
    cards: &mut Decide,
    hands: &mut Hand,
    now: i64,
) -> BTreeMap<String, Vec<String>> {
    tick(ws, Some("widget"), cards, hands, &mut || now, 60)
        .unwrap()
        .runs
        .into_iter()
        .map(|(_, id, did)| (id, did.unwrap_or_else(|e| panic!("{e}"))))
        .collect()
}

#[test]
fn adopt_starts_nothing_and_the_run_engine_takes_an_adopted_run_on_as_any_other() {
    let ws = Ws::new("engine");
    let mut forge = every_state();
    let now = t0();
    let out = go(&ws.0, &mut forge, &pipeline(), None, now, false);
    // adopt read the forge and wrote run records, and that is all: no
    // step's folder, handover or key is there, as none has started
    let made = tree(&ws.0.join(".cel/runs/widget"));
    let names: Vec<String> = made
        .keys()
        .filter(|p| p.is_file())
        .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
        .collect();
    assert_eq!(names.iter().filter(|n| *n == EVENTS).count(), 6);
    assert!(
        names.iter().all(|n| n == EVENTS || n == ".create.lock"),
        "{names:?}"
    );

    // the engine's next pass starts the step each run is at, by its kind
    let (mut cards, mut hands) = (Decide::default(), Hand::default());
    let did = pass(&ws.0, &mut cards, &mut hands, now + 10);
    let said = |pr: &str| did[&adopted(&out, pr).0].join("\n");

    // at review, the product agent's: given its step key and mailed its task
    let review = adopted(&out, "widget#1").0;
    assert!(
        said("widget#1").contains("started review (round 1)"),
        "{}",
        said("widget#1")
    );
    assert!(hands
        .keys
        .contains_key(&(review.clone(), "review".into(), 1)));
    // back at implement: a one-time agent for round 2, as after any review
    // that asked for changes
    let back = adopted(&out, "widget#2").0;
    assert!(
        said("widget#2").contains("started implement (round 2)"),
        "{}",
        said("widget#2")
    );
    let lane = format!("{}-implement-r2", back.rsplit('-').next().unwrap());
    assert_eq!(
        hands
            .launched
            .iter()
            .map(|l| l.lane.as_str())
            .collect::<Vec<_>>(),
        [lane.as_str()]
    );
    // past review: the pipeline's next step, a command on the PR
    assert!(
        said("widget#3").contains("started check (round 1)"),
        "{}",
        said("widget#3")
    );
    assert_eq!(hands.spawned.len(), 3);
    assert!(
        hands
            .spawned
            .iter()
            .any(|s| s.cmd == "make check PR='widget#3'"),
        "{:?}",
        hands.spawned
    );
    assert!(cards.asked.is_empty());
    // an adopted round is not one the engine ran: it shuts down no agent
    // for the round the PR was built in, and mails nobody but a step's agent
    assert!(hands.shut.is_empty(), "{:?}", hands.shut);
    assert!(
        hands.mailed.iter().all(|(to, _)| to == "widget-orch"),
        "{:?}",
        hands.mailed
    );

    // what the engine wrote is not marked adopted, and no record has a
    // problem
    for r in Run::all(&ws.0, Some("widget")).unwrap() {
        let st = r.state().unwrap();
        assert_eq!(st.problems, Vec::<String>::new());
        let log = lines(&ws.0, r.id());
        let marked = log
            .iter()
            .take_while(|l| l.get("adopted").is_some())
            .count();
        assert_eq!(marked as u64, st.adopted.as_ref().unwrap().events);
        assert!(log[marked..]
            .iter()
            .all(|l| l.get("adopted").is_none() && l["by"] == "steward"));
        assert_eq!(log.len(), marked + 1);
    }
}

#[test]
fn a_limit_in_the_way_of_an_adopted_run_is_the_run_engines_to_park_it_at() {
    let ws = Ws::new("limit");
    let p = with("implement", |s| s["max_rounds"] = json!(1));
    let mut forge = Forge {
        open: vec![pr(2)],
        ..Forge::default()
    };
    forge.recorded.insert(2, verdict("changes", 2, &head(2)));
    let now = t0();
    let out = go(&ws.0, &mut forge, &p, None, now, false);
    let (id, at, said) = adopted(&out, "widget#2");
    assert_eq!(at, "review");
    assert!(said.contains("implement has had 1 round, all its max_rounds allows (1): the run engine parks it at that limit (steps.implement.max_rounds) on its next pass"), "{said}");
    let st = state(&ws.0, &id);
    assert_eq!((st.at, st.ended_here()), (Position::Step(2), true));

    let (mut cards, mut hands) = (Decide::default(), Hand::default());
    let did = pass(&ws.0, &mut cards, &mut hands, now + 10);
    assert!(
        did[&id]
            .join("\n")
            .contains("parked at steps.implement.max_rounds on its way from review to implement"),
        "{did:?}"
    );
    let st = state(&ws.0, &id);
    assert_eq!(st.at, Position::Ask);
    assert_eq!(cards.asked.len(), 1);
    assert!(hands.launched.is_empty());
}

#[test]
fn the_reviewers_word_on_a_head_is_read_as_landing_reads_it() {
    let h = head(1);
    let rec = |v: &str, at: &str| verdict(v, 1, at);
    let by = |r: &Review| match r {
        Review::Approved(w) | Review::Changes(w) => w.by.clone(),
        _ => String::new(),
    };
    // approved at this head: approved, whatever the forge says
    let r = review_of(Some(&rec("approved", &h)), Some("changes_requested"), &h);
    assert_eq!(
        (r.word(), by(&r).as_str()),
        ("approved", "widget-pr-1-review")
    );
    // the forge's own decision counts, over a recorded change request
    let r = review_of(Some(&rec("changes", &h)), Some("approved"), &h);
    assert_eq!((r.word(), by(&r).as_str()), ("approved", "forge"));
    let r = review_of(None, Some("changes_requested"), &h);
    assert_eq!((r.word(), by(&r).as_str()), ("changes", "forge"));
    // changes at this head
    let r = review_of(Some(&rec("changes", &h)), Some("none"), &h);
    assert_eq!(
        (r.word(), by(&r).as_str()),
        ("changes", "widget-pr-1-review")
    );
    // a verdict for another head counts as none, and says which head
    assert_eq!(
        review_of(
            Some(&rec("approved", &head(7))),
            Some("review_required"),
            &h
        ),
        Review::Older(head(7))
    );
    // a verdict that is neither (a QA agent's blocked), and none at all
    assert_eq!(review_of(Some(&rec("blocked", &h)), None, &h), Review::None);
    assert_eq!(review_of(None, Some("none"), &h), Review::None);
}

#[test]
fn a_prs_checks_are_read_as_landing_reads_them() {
    let h = head(4);
    let of = |list: &[(&str, &str, Option<&str>)]| checks_of(&checks(4, list), &h).unwrap();
    assert_eq!(of(&[]), Checks::None);
    assert_eq!(
        of(&[
            ("a", "completed", Some("success")),
            ("b", "completed", Some("neutral"))
        ]),
        Checks::Green
    );
    assert_eq!(
        of(&[("a", "completed", Some("success")), ("b", "queued", None)]),
        Checks::Running(vec!["b".into()])
    );
    // one failed check is failed, whatever else still runs
    assert_eq!(
        of(&[
            ("a", "in_progress", None),
            ("b", "completed", Some("failure")),
            ("c", "completed", Some("error"))
        ]),
        Checks::Failed(vec!["b".into(), "c".into()])
    );
    // a cancelled check is not a failed one: landing does not call it red
    assert_eq!(of(&[("a", "completed", Some("cancelled"))]), Checks::Green);
    // checks of another head are not this head's
    let err = checks_of(&checks(5, &[]), &h).unwrap_err();
    assert!(
        err.contains("its head moved while it was being read"),
        "{err}"
    );
}
