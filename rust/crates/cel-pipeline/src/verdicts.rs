//! A PR'S VERDICTS IN ITS RUN (docs/pipelines.md "Review and QA in a
//! run"): what the rest of cel reads and writes of a PR through the run it
//! is in - the run whose PRs ([`RunState::prs`]) name it.
//!
//! - `cel pr review` records the plain reviewer's verdict on a PR. When the
//!   PR has a run at a review step ([`Judges::Review`]), the same command
//!   writes that verdict into the run's record too ([`record`]), first: the
//!   record takes it only at the run's current head, so a verdict the run
//!   refuses is recorded nowhere, and the two never disagree. The run's
//!   record keeps the verdict as the review step's, beside what the step's
//!   own agent hands over (steps.rs, `with_verdict`); `cel pr land` still
//!   proves the head by `cel pr review`'s record.
//! - The risk checkpoint reads what a PR's run says of the head it calls
//!   ([`at_head`]): the review's `scope_drift`, and QA's outcome.

use std::path::Path;

use cel_format::time;
use serde_json::{json, Value};

use crate::model::Judges;
use crate::run::{same_commit, Event, Position, Run, RunState, Verdict};

/// The runs of `product` that `pr` (`<repo>#<n>`) is in, oldest first,
/// each with its state. A run that cannot be read fails the answer: it
/// may be this PR's.
pub fn runs_of(ws: &Path, product: &str, pr: &str) -> Result<Vec<(Run, RunState)>, String> {
    let mut out = Vec::new();
    for r in Run::all(ws, Some(product)).map_err(|e| e.to_string())? {
        let st = r
            .state()
            .map_err(|e| format!("run {} of {product} cannot be read ({e})", r.id()))?;
        if st.prs().iter().any(|p| p == pr) {
            out.push((r, st));
        }
    }
    Ok(out)
}

/// The review step a run is at, when it is at one: a step whose verdict is
/// a review's (approved|changes).
fn at_review(st: &RunState) -> Option<usize> {
    match st.at {
        Position::Step(i) => st.pipeline.steps[i]
            .judgement()
            .filter(|(_, j)| *j == Judges::Review)
            .map(|_| i),
        _ => None,
    }
}

/// THE PLAIN REVIEWER'S VERDICT ON `pr`, INTO EACH RUN OF IT AT A REVIEW
/// STEP: a `verdict` on that step, by `by`, at `head`, under the run's
/// lock and its checks - at the run's current head, one of the step's
/// words, a `scope_drift` only where the step returns one. Every run is
/// checked before any is written, so one that refuses leaves the others
/// as they were. The runs written, or why not; none when the PR has no
/// run at a review step.
pub fn record(
    ws: &Path,
    product: &str,
    pr: &str,
    v: &Verdict,
    now: i64,
) -> Result<Vec<String>, String> {
    let ev = |st: &RunState, i: usize| Event::Verdict {
        step: st.pipeline.steps[i].id.clone(),
        verdict: v.verdict.clone(),
        head: v.head.clone(),
        note: v.note.clone(),
        scope_drift: v.scope_drift.clone(),
    };
    let mut at: Vec<(Run, usize)> = Vec::new();
    for (run, st) in runs_of(ws, product, pr)? {
        let Some(i) = at_review(&st) else {
            continue;
        };
        if let Some(why) = st.halted_why() {
            return Err(format!("run {} of {pr} is halted: {why}", run.id()));
        }
        st.fits_after(&[(v.by.clone(), ev(&st, i))])
            .map_err(|why| format!("run {} of {pr} refuses it: {why}", run.id()))?;
        at.push((run, i));
    }
    let mut done = Vec::new();
    for (run, i) in at {
        run.update_at(&v.by, now, |st: &RunState| {
            // the run may have moved since it was looked at: written only
            // while it is still at that review step
            if at_review(st) != Some(i) {
                return Err(crate::run::RunError::Refused(format!(
                    "run {} of {pr} has moved on from its review step since it was read",
                    run.id()
                )));
            }
            Ok(vec![ev(st, i)])
        })
        .map_err(|e| format!("run {} of {pr} refuses it: {e}", run.id()))?;
        done.push(run.id().to_string());
    }
    Ok(done)
}

/// WHAT `pr`'S RUNS SAY OF `head`: `runs`, the ids of its runs (empty when
/// it has none); `review`, the latest verdict on a review step at that
/// head (`verdict`, `scope_drift`, `by`, `at`, `run`, `step`), and `qa`,
/// the latest on a QA step (`outcome` its pass, fail or untraceable), each
/// null when there is none.
pub fn at_head(ws: &Path, product: &str, pr: &str, head: &str) -> Result<Value, String> {
    let runs = runs_of(ws, product, pr)?;
    let mut review: Option<(i64, Value)> = None;
    let mut qa: Option<(i64, Value)> = None;
    for (run, st) in &runs {
        for (p, s) in st.pipeline.steps.iter().zip(&st.steps) {
            let Some((_, judges)) = p.judgement() else {
                continue;
            };
            for v in &s.verdicts {
                if !v.head.as_deref().is_some_and(|h| same_commit(h, head)) {
                    continue;
                }
                let when = time::parse_iso(&v.at).unwrap_or(i64::MIN);
                let (slot, row) = match judges {
                    Judges::Review => (
                        &mut review,
                        json!({"verdict": v.verdict, "scope_drift": v.scope_drift}),
                    ),
                    Judges::Qa => (&mut qa, json!({"outcome": v.verdict})),
                };
                let mut row = row;
                for (k, x) in [
                    ("by", Value::from(v.by.clone())),
                    ("at", v.at.clone().into()),
                    ("run", run.id().into()),
                    ("step", p.id.clone().into()),
                ] {
                    row[k] = x;
                }
                if slot.as_ref().is_none_or(|(t, _)| when >= *t) {
                    *slot = Some((when, row));
                }
            }
        }
    }
    Ok(json!({
        "pr": pr,
        "head": head,
        "runs": runs.iter().map(|(r, _)| r.id()).collect::<Vec<_>>(),
        "review": review.map(|(_, v)| v),
        "qa": qa.map(|(_, v)| v),
    }))
}
