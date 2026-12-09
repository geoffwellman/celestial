//! A PR's verdicts in its run (docs/pipelines.md "Review and QA in a run"):
//! the plain reviewer's verdict (`cel pr review`, through `cel pipeline
//! verdict`) reaches each run of the PR at a review step, only at the run's
//! current head, and nothing when the PR has no run there.

use std::path::{Path, PathBuf};

use cel_pipeline::verdicts::{at_head, record};
use cel_pipeline::{Event, Run, Verdict};
use serde_json::{json, Map, Value};

struct Ws(PathBuf);

impl Ws {
    fn new(name: &str) -> Ws {
        let d = std::env::temp_dir().join(format!("cel-verdicts-{}-{name}", std::process::id()));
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

const H1: &str = "4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182";
const H2: &str = "9b7d3e0f1a2c4b6d8e0f1a3c5b7d9e1f2a4c6b8d";

fn pipeline() -> Value {
    json!({
        "pipeline": "widget", "version": 1, "start": ["owner"],
        "limits": {"budget_usd": 5, "active_time": "2h", "back_edges": 3},
        "steps": [
            {"id": "implement", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"request": "text"}, "returns": {"pr": "pr", "head": "sha"}},
            {"id": "review", "kind": "agent", "lifespan": "long-lived", "owner": "product-agent",
             "takes": {"pr": "pr", "head": "sha"},
             "returns": {"verdict": "approved|changes", "scope_drift": "none|scope|size|non_convergence"},
             "next": [{"if": "verdict=changes", "to": "implement"}]},
            {"id": "land", "kind": "script", "run": "cel pr land {pr}", "takes": {"pr": "pr"}}
        ]
    })
}

/// A run of `pr`, at review (implement handed over `pr` at `head`).
fn at_review(ws: &Path, pr: &str, head: &str) -> Run {
    let input: Map<String, Value> = [("request".to_string(), Value::from("x"))]
        .into_iter()
        .collect();
    let run = Run::create(ws, &pipeline(), "owner", input, "owner").unwrap();
    let handover = match json!({"pr": pr, "head": head}) {
        Value::Object(o) => o,
        _ => unreachable!(),
    };
    for ev in [
        Event::Started {
            step: "implement".into(),
            image: None,
        },
        Event::Returned {
            step: "implement".into(),
            handover,
        },
        Event::Moved {
            to: "review".into(),
            rule: None,
            cond: None,
            reason: None,
            limit: None,
            then: None,
        },
    ] {
        run.append("steward", &ev).unwrap();
    }
    run
}

fn reviewer(word: &str, head: &str, drift: Option<&str>) -> Verdict {
    Verdict {
        verdict: word.into(),
        head: Some(head.into()),
        note: Some("looked at it".into()),
        scope_drift: drift.map(String::from),
        by: "widget-pr-7-review".into(),
        at: String::new(),
    }
}

#[test]
fn the_plain_reviewers_verdict_reaches_the_prs_run_at_review_only_at_its_head() {
    let ws = Ws::new("record");
    let seven = at_review(&ws.0, "widget#7", H1);
    let eight = at_review(&ws.0, "widget#8", H2);
    let eight_before = std::fs::read(eight.events_path()).unwrap();
    let now = 1_800_000_000;

    // at the run's current head: written on its review step, scope drift
    // and all; another PR's run is untouched
    let ran = record(
        &ws.0,
        "widget",
        "widget#7",
        &reviewer("approved", H1, Some("size")),
        now,
    )
    .unwrap();
    assert_eq!(ran, [seven.id().to_string()]);
    let st = seven.state().unwrap();
    let v = &st.steps[1].verdicts[0];
    assert_eq!(
        (
            v.verdict.as_str(),
            v.head.as_deref(),
            v.scope_drift.as_deref(),
            v.by.as_str()
        ),
        ("approved", Some(H1), Some("size"), "widget-pr-7-review")
    );
    assert_eq!(std::fs::read(eight.events_path()).unwrap(), eight_before);
    let said = at_head(&ws.0, "widget", "widget#7", H1).unwrap();
    assert_eq!(said["review"]["scope_drift"], "size");

    // at another head: refused, and nothing written
    let before = std::fs::read(seven.events_path()).unwrap();
    let why = record(
        &ws.0,
        "widget",
        "widget#7",
        &reviewer("changes", H2, None),
        now,
    )
    .unwrap_err();
    assert!(
        why.contains(&format!("run {} of widget#7 refuses it: a verdict on review is at the run's current head, 4f2a9c1e0b7d", seven.id())),
        "{why}"
    );
    assert_eq!(std::fs::read(seven.events_path()).unwrap(), before);

    // a scope drift the step has no word for: refused too
    let why = record(
        &ws.0,
        "widget",
        "widget#7",
        &reviewer("approved", H1, Some("huge")),
        now,
    )
    .unwrap_err();
    assert!(
        why.contains(
            "review's scope_drift is one of none|scope|size|non_convergence, not \"huge\""
        ),
        "{why}"
    );

    // a PR with no run, or whose run is not at a review step: nothing to write
    assert!(record(
        &ws.0,
        "widget",
        "widget#9",
        &reviewer("approved", H1, None),
        now
    )
    .unwrap()
    .is_empty());
    seven
        .append(
            "steward",
            &Event::Started {
                step: "review".into(),
                image: None,
            },
        )
        .unwrap();
    seven
        .append(
            "steward",
            &Event::Returned {
                step: "review".into(),
                handover: match json!({"verdict": "approved", "scope_drift": "none"}) {
                    Value::Object(o) => o,
                    _ => unreachable!(),
                },
            },
        )
        .unwrap();
    seven
        .append(
            "steward",
            &Event::Moved {
                to: "land".into(),
                rule: None,
                cond: None,
                reason: None,
                limit: None,
                then: None,
            },
        )
        .unwrap();
    let before = std::fs::read(seven.events_path()).unwrap();
    assert!(record(
        &ws.0,
        "widget",
        "widget#7",
        &reviewer("changes", H1, None),
        now
    )
    .unwrap()
    .is_empty());
    assert_eq!(std::fs::read(seven.events_path()).unwrap(), before);
}
