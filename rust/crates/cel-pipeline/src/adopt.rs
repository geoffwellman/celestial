//! ADOPTING OPEN PRS (docs/pipelines.md "Adopting open PRs"): `cel pipeline
//! adopt` makes a run record for a PR that was opened before its product
//! had runs, so work in flight enters the pipeline without being redone.
//!
//! WHERE A PR ENTERS is read from the pipeline itself, never from a step's
//! name. The step that makes the PR is the first that returns a field of
//! type `pr`; the review step is the first after it, an agent's or a
//! command's, that returns a choice with both `approved` and `changes`.
//! Everything up to the step that makes the PR is behind an open PR, so
//! those steps are adopted as returned, handing over what the PR gives
//! ([`give`]). A verdict on record for the PR's current head adopts the
//! review step too, and the run then moves by that step's own `next` rules,
//! exactly as the run engine would move it. Nothing after that is adopted:
//! what is left is the pipeline's to run.
//!
//! THE RECORD is the run engine's own events - a step started, returned or
//! skipped, a verdict, a move - each checked as any write to a run is and
//! marked `adopted` ([`Adopting`]), written whole or not at all.
//!
//! ONE RUN A PR. A PR that has a run is left as it is. The runs are looked
//! through once before the forge is read, and again for each PR just
//! before its run is filed, under the lock every new run of the product is
//! made under ([`Creating`]): a run made, or written, for the PR while its
//! forge was being read is found then, and the PR is said to have one. The
//! lock is never held while the forge is read.
//!
//! ADOPT ONLY READS AND RECORDS. It reads a PR from its forge and the
//! verdict recorded for it ([`Reads`]) and writes a run record; it starts
//! no agent, reviewer or command, mails nothing, and does not touch the PR.
//! The run engine's next pass takes an adopted run on as it does any other.

use std::collections::btree_map::Entry;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use cel_format::time;
use serde_json::{json, Map, Value};

use crate::check::check;
use crate::hands::Host;
use crate::load::{self, READ_SECS};
use crate::model::{Kind, Pipeline, Step};
use crate::run::{Adopted, Adopting, Creating, Event, Position, Run, RunState};
use crate::ty::Ty;

/// An open PR, as its forge gives it (lib/forge.sh's PR object).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pr {
    pub repo: String,
    pub number: u64,
    pub title: String,
    /// Its head commit.
    pub head: String,
    /// Its own branch, and the branch it is to merge into.
    pub branch: Option<String>,
    pub base: Option<String>,
    pub url: Option<String>,
    /// None when its forge does not say.
    pub draft: Option<bool>,
    /// Its forge says it conflicts with its base branch.
    pub conflicting: bool,
}

fn short(sha: &str) -> String {
    sha.chars().take(7).collect()
}

impl Pr {
    /// `<repo>#<n>`, as a field of type `pr` holds it.
    pub fn name(&self) -> String {
        format!("{}#{}", self.repo, self.number)
    }

    /// The PR in `repo` that `v` (its forge's answer) describes; else its
    /// name, as far as it has one, and why it is not a PR to adopt.
    pub fn read(repo: &str, v: &Value) -> Result<Pr, (String, String)> {
        let Some(number) = v.get("number").and_then(Value::as_u64).filter(|n| *n > 0) else {
            return Err((
                format!("{repo}#?"),
                "its forge's answer names no pull request number".into(),
            ));
        };
        let name = format!("{repo}#{number}");
        let text = |k: &str| {
            v.get(k)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        };
        match text("state") {
            Some("open") => {}
            s => {
                return Err((
                    name,
                    format!(
                        "it is {}, not open: only an open PR is adopted",
                        s.unwrap_or("in no state its forge names")
                    ),
                ))
            }
        }
        let Some(head) = text("head_sha")
            .filter(|s| (7..=64).contains(&s.len()) && s.bytes().all(|c| c.is_ascii_hexdigit()))
        else {
            return Err((
                name,
                "its forge names no head commit for it, which a forge gives for every open PR: nothing can be said of a PR with no head".into(),
            ));
        };
        let word = |k: &str| {
            text(k)
                .filter(|s| !s.contains(char::is_whitespace) && !s.starts_with('-'))
                .map(String::from)
        };
        Ok(Pr {
            repo: repo.to_string(),
            number,
            title: text("title").unwrap_or_default().to_string(),
            head: head.to_string(),
            branch: word("head_ref"),
            base: word("base_ref"),
            url: word("url").filter(|u| u.contains("://")),
            draft: v.get("draft").and_then(Value::as_bool),
            conflicting: text("mergeable") == Some("conflicting"),
        })
    }
}

/// Whose verdict, and its note.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Word {
    pub by: String,
    pub note: Option<String>,
}

/// What is on record of a PR's review, for its current head.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Review {
    /// No verdict.
    None,
    /// A verdict for this other head: it counts as none.
    Older(String),
    Changes(Word),
    Approved(Word),
}

impl Review {
    pub fn word(&self) -> &'static str {
        match self {
            Review::None => "none",
            Review::Older(_) => "older head",
            Review::Changes(_) => "changes",
            Review::Approved(_) => "approved",
        }
    }
}

/// Who a verdict is by when it is the forge's own review decision.
pub const FORGE: &str = "forge";

/// The plain reviewer's word on `head`, by the rule `cel pr land` reads it
/// by (lib/solo.sh `solo_plain_approval`): approved when the verdict
/// `recorded` (`cel pr review`'s record) approves exactly that head, or the
/// forge's own review `decision` is an approval; else changes, when the
/// forge's decision asks for them or the recorded verdict does at that
/// head. A recorded verdict for another head is none.
pub fn review_of(recorded: Option<&Value>, decision: Option<&str>, head: &str) -> Review {
    let rec = recorded.filter(|v| v.is_object());
    let s = |v: &Value, k: &str| {
        v.get(k)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
    };
    let word = |v: &Value| Word {
        by: s(v, "by").map_or_else(|| "reviewer".into(), |b| b.replace('\n', " ")),
        note: s(v, "note"),
    };
    let forge = || Word {
        by: FORGE.into(),
        note: Some("the forge's own review decision".into()),
    };
    let at_head = |v: &Value| s(v, "head").as_deref() == Some(head);
    let said = |v: &Value, verdict: &str| s(v, "verdict").as_deref() == Some(verdict);
    if let Some(v) = rec.filter(|v| at_head(v) && said(v, "approved")) {
        return Review::Approved(word(v));
    }
    match decision {
        Some("approved") => return Review::Approved(forge()),
        Some("changes_requested") => return Review::Changes(forge()),
        _ => {}
    }
    match rec {
        None => Review::None,
        Some(v) if !at_head(v) => Review::Older(s(v, "head").unwrap_or_default()),
        Some(v) if said(v, "changes") => Review::Changes(word(v)),
        Some(_) => Review::None,
    }
}

/// What a PR's checks say, the latest run of each.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Checks {
    /// It has none.
    None,
    /// Every one has ended, none failed.
    Green,
    /// These are still running, and none has failed.
    Running(Vec<String>),
    /// These failed.
    Failed(Vec<String>),
}

impl Checks {
    pub fn word(&self) -> &'static str {
        match self {
            Checks::None => "none",
            Checks::Green => "green",
            Checks::Running(_) => "running",
            Checks::Failed(_) => "failed",
        }
    }
}

/// What the forge's answer `v` (lib/forge.sh `forge_pr_checks`) says of the
/// checks of a PR whose head is `head`, by `cel pr land`'s own words: a
/// check that concluded `failure` or `error` failed, and one not yet
/// `completed` is running.
pub fn checks_of(v: &Value, head: &str) -> Result<Checks, String> {
    if let Some(h) = v.get("head_sha").and_then(Value::as_str) {
        if h != head {
            return Err(format!(
                "its head moved while it was being read (from {} to {}): adopt it again",
                short(head),
                short(h)
            ));
        }
    }
    let Some(list) = v.get("checks").and_then(Value::as_array) else {
        return Err("its forge's answer lists no checks".into());
    };
    let name = |c: &Value| {
        c.get("name")
            .and_then(Value::as_str)
            .unwrap_or("?")
            .to_string()
    };
    let is = |c: &Value, k: &str, words: &[&str]| {
        c.get(k)
            .and_then(Value::as_str)
            .is_some_and(|s| words.contains(&s))
    };
    let failed: Vec<String> = list
        .iter()
        .filter(|c| is(c, "conclusion", &["failure", "error"]))
        .map(name)
        .collect();
    let running: Vec<String> = list
        .iter()
        .filter(|c| !is(c, "status", &["completed"]))
        .map(name)
        .collect();
    Ok(if !failed.is_empty() {
        Checks::Failed(failed)
    } else if !running.is_empty() {
        Checks::Running(running)
    } else if list.is_empty() {
        Checks::None
    } else {
        Checks::Green
    })
}

/// What adopt reads, and all it reads: a product's PRs from their forge
/// (through lib/forge.sh, [`HostReads`]) and the verdicts recorded for
/// them - or a test's. Nothing here writes.
pub trait Reads {
    /// Every open PR of `repo`, as its forge lists them.
    fn open_prs(&mut self, repo: &str) -> Result<Vec<Value>, String>;
    /// PR `number` of `repo`, whatever its state.
    fn pr(&mut self, repo: &str, number: u64) -> Result<Value, String>;
    /// What is on record of the PR's review: the plain reviewer's recorded
    /// verdict (`cel pr review`'s), when there is one, and the forge's own
    /// review decision - not asked for when the recorded verdict already
    /// approves `head`.
    fn review(
        &mut self,
        repo: &str,
        number: u64,
        head: &str,
    ) -> Result<(Option<Value>, Option<String>), String>;
    /// The PR's checks (lib/forge.sh `forge_pr_checks`).
    fn checks(&mut self, repo: &str, number: u64) -> Result<Value, String>;
}

/// What became of a PR.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// It is a run now (`run`, its id; none in a dry run, which writes
    /// nothing), at `at` - a step's id - for the reason `said`.
    Adopted {
        run: Option<String>,
        at: String,
        said: String,
    },
    /// It had a run already, which is left exactly as it is.
    Already {
        run: String,
    },
    NotAdopted {
        why: String,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Report {
    /// `<repo>#<n>`.
    pub pr: String,
    pub outcome: Outcome,
}

/// What to adopt, and how.
pub struct Ask<'a> {
    pub product: &'a str,
    /// The product's repos (workspace.yaml).
    pub repos: &'a [String],
    /// One PR only, `<repo>` and `<n>`; none for every open PR of the
    /// product.
    pub only: Option<(&'a str, u64)>,
    /// The product's pipeline file as JSON, or why there is none to read.
    pub pipeline: Result<&'a Value, String>,
    /// Who adopts: `owner`, or the product's own agent.
    pub by: &'a str,
    /// When, in epoch seconds.
    pub now: i64,
    /// Say what would be adopted, and write nothing.
    pub dry_run: bool,
}

/// What an adoption did: every PR it read, each with what became of it,
/// and what it could not read at all.
#[derive(Debug, Default)]
pub struct Adoption {
    pub prs: Vec<Report>,
    pub errors: Vec<String>,
}

/// Adopts what `ask` names in the workspace `ws`: each open PR becomes a
/// run at the step its review and checks imply, unless it has a run
/// already (it is left as it is) or cannot be placed (it is reported, with
/// why). Every PR read is in the answer: none is passed over in silence.
pub fn adopt(ws: &Path, ask: &Ask, reads: &mut dyn Reads) -> Adoption {
    let mut out = Adoption::default();
    let mut prs: Vec<(&str, Value)> = Vec::new();
    match ask.only {
        Some((repo, n)) => match reads.pr(repo, n) {
            Ok(v) => prs.push((repo, v)),
            Err(e) => out
                .errors
                .push(format!("{repo}#{n} cannot be read from its forge: {e}")),
        },
        None => {
            for repo in ask.repos {
                match reads.open_prs(repo) {
                    Ok(mut list) => {
                        list.sort_by_key(|v| v.get("number").and_then(Value::as_u64));
                        prs.extend(list.into_iter().map(|v| (repo.as_str(), v)));
                    }
                    Err(e) => out.errors.push(format!(
                        "{repo}'s open PRs cannot be read from its forge, so none of them is adopted: {e}"
                    )),
                }
            }
        }
    }
    if prs.is_empty() {
        return out;
    }
    let pipeline = ask.pipeline.clone().and_then(|doc| {
        check(doc, Some(ask.product))
            .map(|p| (doc, p))
            .map_err(|ps| {
                format!(
                    "{}'s pipeline file is not valid ({} problem{}, the first: {}): see cel pipeline validate {}",
                    ask.product,
                    ps.len(),
                    if ps.len() == 1 { "" } else { "s" },
                    ps.first().map(ToString::to_string).unwrap_or_default(),
                    ask.product
                )
            })
    });
    let mut runs = Runs::default();
    let mut runs = runs.read(ws, ask.product).map(|()| runs);
    for (repo, v) in &prs {
        out.prs
            .push(one(ws, ask, &pipeline, &mut runs, reads, repo, v));
    }
    out
}

/// The PRs a run is of: the one it was adopted from, and every value of
/// type `pr` in its input and in what its steps handed over.
fn prs_of(st: &RunState) -> Vec<String> {
    let is_pr = |t: &Ty| matches!(t, Ty::Named(n) if n == "pr");
    let mut out: Vec<String> = st.adopted.iter().map(|a| a.pr.clone()).collect();
    let fields = st
        .pipeline
        .input
        .iter()
        .map(|f| (f, Some(&st.input)))
        .chain(
            st.pipeline
                .steps
                .iter()
                .zip(&st.steps)
                .flat_map(|(p, s)| p.returns.iter().map(move |f| (f, s.handover.as_ref()))),
        );
    for (f, held) in fields {
        if !is_pr(&f.ty) {
            continue;
        }
        if let Some(v) = held.and_then(|h| h.get(&f.name)).and_then(Value::as_str) {
            out.push(v.to_string());
        }
    }
    out
}

/// WHAT ADOPT KNOWS OF A PRODUCT'S RUNS: every PR that has a run, with that
/// run's id (the oldest, when it has several), from each run's log as long
/// as it was when it was read.
#[derive(Default)]
struct Runs {
    by_pr: BTreeMap<String, String>,
    /// Each run read, and how long its log was then.
    read: BTreeMap<String, u64>,
}

impl Runs {
    /// Reads each run of `product` not read yet, or written since it was. A
    /// run that cannot be read fails the whole answer: it may be any PR's.
    fn read(&mut self, ws: &Path, product: &str) -> Result<(), String> {
        for r in Run::all(ws, Some(product)).map_err(|e| e.to_string())? {
            let cannot = |e: &dyn std::fmt::Display| {
                format!("run {} of {product} cannot be read ({e})", r.id())
            };
            let len = fs::metadata(r.events_path()).map_err(|e| cannot(&e))?.len();
            if self.read.get(r.id()) == Some(&len) {
                continue;
            }
            let st = r.state().map_err(|e| cannot(&e))?;
            for pr in prs_of(&st) {
                match self.by_pr.entry(pr) {
                    Entry::Vacant(e) => {
                        e.insert(r.id().to_string());
                    }
                    Entry::Occupied(mut e) if r.id() < e.get().as_str() => {
                        e.insert(r.id().to_string());
                    }
                    Entry::Occupied(_) => {}
                }
            }
            self.read.insert(r.id().to_string(), len);
        }
        Ok(())
    }
}

/// One PR: what becomes of it.
fn one(
    ws: &Path,
    ask: &Ask,
    pipeline: &Result<(&Value, Pipeline), String>,
    runs: &mut Result<Runs, String>,
    reads: &mut dyn Reads,
    repo: &str,
    v: &Value,
) -> Report {
    let not = |pr: String, why: String| Report {
        pr,
        outcome: Outcome::NotAdopted { why },
    };
    let pr = match Pr::read(repo, v) {
        Ok(p) => p,
        Err((name, why)) => return not(name, why),
    };
    let name = pr.name();
    let known = match runs {
        Ok(k) => k,
        Err(e) => {
            return not(
                name,
                format!("whether it already has a run cannot be told: {e}"),
            )
        }
    };
    let already = |run: &String| Report {
        pr: name.clone(),
        outcome: Outcome::Already { run: run.clone() },
    };
    if let Some(run) = known.by_pr.get(&name) {
        return already(run);
    }
    let (doc, p) = match pipeline {
        Ok(x) => x,
        Err(why) => return not(name, why.clone()),
    };
    match pr.draft {
        Some(false) => {}
        Some(true) => {
            return not(
                name.clone(),
                format!("it is a draft: its author has not said it is ready for review. Mark it ready (cel pr ready {name}), then adopt it"),
            )
        }
        None => {
            return not(
                name,
                "its forge does not say whether it is a draft or ready for review".into(),
            )
        }
    }
    let review = match reads.review(repo, pr.number, &pr.head) {
        Ok((recorded, decision)) => review_of(recorded.as_ref(), decision.as_deref(), &pr.head),
        Err(e) => return not(name, format!("its review cannot be read: {e}")),
    };
    let mut checks = || {
        reads
            .checks(repo, pr.number)
            .and_then(|c| checks_of(&c, &pr.head))
    };
    let placed = match place(doc, p, &pr, &review, &mut checks, ask.by, ask.now) {
        Ok(x) => x,
        Err(why) => return not(name, why),
    };
    if ask.dry_run {
        return Report {
            pr: name,
            outcome: Outcome::Adopted {
                run: None,
                at: placed.at,
                said: placed.said,
            },
        };
    }
    // look again, under the lock no other run of the product is made
    // without, and file only if no run of the PR has appeared meanwhile
    let written = |e: &dyn std::fmt::Display| format!("its run record could not be written: {e}");
    let held = match Creating::take(ws, ask.product) {
        Ok(h) => h,
        Err(e) => return not(name, written(&e)),
    };
    if let Err(e) = known.read(ws, ask.product) {
        return not(
            name,
            format!("whether it already has a run cannot be told: {e}"),
        );
    }
    if let Some(run) = known.by_pr.get(&name) {
        return already(run);
    }
    match placed.record.file(&held) {
        Ok((run, _)) => Report {
            pr: name,
            outcome: Outcome::Adopted {
                run: Some(run.id().to_string()),
                at: placed.at,
                said: placed.said,
            },
        },
        Err(e) => not(name, written(&e)),
    }
}

/// Where in the pipeline an adopted step is: before the step that makes
/// the PR, that step, or the review step with the verdict on record.
enum Stage<'a> {
    Before,
    Build,
    Review { verdict: &'a str, note: &'a str },
}

/// A choice that is a review's verdict: it has both of the words `cel pr
/// review` records.
fn is_verdict(words: &[String]) -> bool {
    ["approved", "changes"]
        .iter()
        .all(|w| words.iter().any(|x| x == w))
}

/// WHAT AN ADOPTED STEP HANDS OVER for a field of type `ty`: what the PR
/// and its review give, else the type's empty value - nothing was recorded.
/// None when the type has no empty value: a step that returns such a field
/// cannot be adopted.
///
/// - `pr`: the PR; `sha`: its head; `url`: its URL
/// - `ref`: its branch - its base branch for a step before the PR is made
/// - `text`: its title - the verdict's note in the review step
/// - a list: empty; `number`, `usd`: 0; `bool`: false
/// - the review's verdict (a choice with `approved` and `changes`), in the
///   review step: the verdict on record
/// - any other choice that has `none`: `none`
fn give(ty: &Ty, pr: &Pr, stage: &Stage) -> Option<Value> {
    match ty {
        Ty::List(_) => Some(json!([])),
        Ty::Choice(words) => match stage {
            Stage::Review { verdict, .. } if is_verdict(words) => Some((*verdict).into()),
            _ if words.iter().any(|w| w == "none") => Some("none".into()),
            _ => None,
        },
        Ty::Named(n) => match n.as_str() {
            "pr" => Some(pr.name().into()),
            "sha" => Some(pr.head.clone().into()),
            "url" => pr.url.clone().map(Value::from),
            "ref" => match stage {
                Stage::Before => pr.base.clone(),
                _ => pr.branch.clone(),
            }
            .map(Value::from),
            "text" => Some(match stage {
                Stage::Review { note, .. } => (*note).into(),
                _ => pr.title.clone().into(),
            }),
            "number" | "usd" => Some(json!(0)),
            "bool" => Some(json!(false)),
            _ => None,
        },
    }
}

/// Every field `step` returns, as an adopted step hands it over; else the
/// first one that cannot be given, as `<field> (<type>)`.
fn handover(step: &Step, pr: &Pr, stage: &Stage) -> Result<Map<String, Value>, String> {
    let mut out = Map::new();
    for f in &step.returns {
        match give(&f.ty, pr, stage) {
            Some(v) => out.insert(f.name.clone(), v),
            None => return Err(format!("{} ({})", f.name, f.ty)),
        };
    }
    Ok(out)
}

/// A run's record for a PR, not yet filed, and where the run is.
struct Placed {
    record: Adopting,
    /// The step the run is at.
    at: String,
    /// Why there, in words.
    said: String,
}

fn goes(to: &str, rule: Option<usize>, cond: Option<String>) -> Event {
    Event::Moved {
        to: to.into(),
        rule,
        cond,
        reason: None,
        limit: None,
        then: None,
    }
}

fn refused(why: String) -> String {
    format!("its record would not be one the run engine takes: {why}")
}

/// THE MAPPING (docs/pipelines.md "Adopting open PRs"): the record of a
/// run of the pipeline `p` (`doc`, its JSON) for the open PR `pr`, whose
/// review is `review`; `checks` reads its checks, asked only for a PR
/// approved at its head. Else why the PR fits no step.
#[allow(clippy::too_many_lines)]
fn place(
    doc: &Value,
    p: &Pipeline,
    pr: &Pr,
    review: &Review,
    checks: &mut dyn FnMut() -> Result<Checks, String>,
    by: &str,
    now: i64,
) -> Result<Placed, String> {
    let product = &p.product;
    let name = pr.name();
    let h7 = short(&pr.head);
    let no_step = format!("so an open PR fits no step of {product}'s pipeline");

    let makes_pr = |s: &Step| {
        s.returns
            .iter()
            .any(|f| matches!(&f.ty, Ty::Named(n) if n == "pr"))
    };
    let Some(b) = p.steps.iter().position(makes_pr) else {
        return Err(format!(
            "no step of {product}'s pipeline returns a pull request (a field of type pr), {no_step}"
        ));
    };
    let build = &p.steps[b].id;
    if b + 1 == p.steps.len() {
        return Err(format!(
            "{build} makes the pull request and is the last step of {product}'s pipeline: no step comes after it, {no_step}"
        ));
    }
    let judges = |s: &Step| {
        !matches!(s.kind, Kind::Decision(_))
            && s.returns
                .iter()
                .any(|f| matches!(&f.ty, Ty::Choice(w) if is_verdict(w)))
    };
    let v = (b + 1..p.steps.len()).find(|&i| judges(&p.steps[i]));
    let word = match review {
        Review::Changes(w) => Some(("changes", w)),
        Review::Approved(w) => Some(("approved", w)),
        Review::None | Review::Older(_) => None,
    };
    // The review step is adopted when there is one, a verdict is on record
    // for the head, and the record gives every field the step returns.
    let judged = v.zip(word).map(|(vi, (verdict, w))| {
        let stage = Stage::Review {
            verdict,
            note: w.note.as_deref().unwrap_or(""),
        };
        (vi, verdict, w, handover(&p.steps[vi], pr, &stage))
    });

    // An approval takes the run past review, where nothing takes a change
    // back. So a PR approved at a head that cannot land as it is - a check
    // failed there, or it conflicts with its base, the two things `cel pr
    // land` refuses a head for - fits no step: what fixes it makes a new
    // head, and a new head is reviewed again.
    let mut seen = None;
    if let Some((vi, _, _, Ok(_))) = judged.as_ref().filter(|j| j.1 == "approved") {
        let stuck = |what: String, fix: &str, fixed: &str| {
            format!(
                "it is approved at its head {h7}, but {what}: {fix} makes a new head, which is reviewed again, and no step of {product}'s pipeline takes an approved change back for that, so it fits no step. Adopt it once it is {fixed}: it then enters at {}",
                p.steps[*vi].id
            )
        };
        if pr.conflicting {
            return Err(stuck(
                "it conflicts with its base branch".into(),
                "resolving that",
                "rebased",
            ));
        }
        let c = checks().map_err(|e| {
            format!("it is approved at its head {h7}, and its checks cannot be read from its forge: {e}")
        })?;
        if let Checks::Failed(names) = &c {
            let n = if names.len() == 1 {
                "a check failed".to_string()
            } else {
                format!("{} checks failed", names.len())
            };
            return Err(stuck(
                format!("{n} there ({})", names.join(", ")),
                "the fix",
                "fixed",
            ));
        }
        seen = Some(c);
    }

    let mut input = Map::new();
    for f in &p.input {
        let Some(x) = give(&f.ty, pr, &Stage::Before) else {
            return Err(format!(
                "a run of {product}'s pipeline starts with {} ({}), which an open PR does not give, {no_step}",
                f.name, f.ty
            ));
        };
        input.insert(f.name.clone(), x);
    }
    let from = Adopted {
        pr: name.clone(),
        head: pr.head.clone(),
        review: review.word().into(),
        checks: seen.as_ref().map(|c| c.word().to_string()),
        events: 1,
    };
    let mut a = Adopting::begin(doc, input, &from, by, now).map_err(|e| e.to_string())?;

    // Up to the step that makes the PR: behind an open PR.
    for i in 0..=b {
        let s = &p.steps[i];
        let place = if i < b {
            "comes before the pull request is made"
        } else {
            "makes the pull request"
        };
        if matches!(s.kind, Kind::Decision(_)) {
            return Err(format!(
                "{}, a decision, {place}: a decision is the owner's or the checkpoint's to take and is never adopted, {no_step}",
                s.id
            ));
        }
        let stage = if i < b { Stage::Before } else { Stage::Build };
        let h = handover(s, pr, &stage).map_err(|f| {
            format!(
                "{} {place} and returns {f}, which an open PR does not give, {no_step}",
                s.id
            )
        })?;
        a.take(by, &Event::Started { step: s.id.clone() })
            .map_err(refused)?;
        a.take(
            by,
            &Event::Returned {
                step: s.id.clone(),
                handover: h,
            },
        )
        .map_err(refused)?;
        match a.state().would_go(i) {
            (Position::Step(t), None) if t == i + 1 => {
                a.take(by, &goes(&p.steps[t].id, None, None))
                    .map_err(refused)?;
            }
            (to, rule) => {
                let st = a.state();
                return Err(format!(
                    "for what an open PR gives, {}{} sends the run to {}, not on to {}, {no_step}",
                    s.id,
                    rule.map(|r| format!("'s rule next[{r}] ({})", st.cond_of(i, r)))
                        .unwrap_or_default(),
                    st.name_of(to),
                    p.steps[i + 1].id
                ));
            }
        }
    }
    let next = &p.steps[b + 1].id;

    let Some((vi, verdict, w, given)) = judged else {
        let said = match (review, v) {
            (Review::Older(h), _) => format!(
                "the verdict on record is for an older head ({}), which counts as none for its head {h7}",
                short(h)
            ),
            (Review::Changes(w) | Review::Approved(w), None) => format!(
                "{product}'s pipeline has no review step (no step after {build} returns a choice with approved and changes), so its verdict ({} by {}) is not read",
                review.word(),
                w.by
            ),
            _ => format!("no review verdict is on record for its head {h7}"),
        };
        return Ok(Placed {
            record: a,
            at: next.clone(),
            said,
        });
    };
    let rv = &p.steps[vi];
    let its_verdict = Event::Verdict {
        step: rv.id.clone(),
        verdict: verdict.into(),
        head: Some(pr.head.clone()),
        note: w.note.clone(),
    };
    let h = match given {
        Ok(h) => h,
        Err(f) => {
            // The verdict is kept, on the step it is a verdict on; the
            // step itself runs, as nothing on record gives all it returns.
            a.take(&w.by, &its_verdict).map_err(refused)?;
            return Ok(Placed {
                record: a,
                at: next.clone(),
                said: format!(
                    "its verdict ({verdict} at {h7}, by {}) is kept on {}, but {} also returns {f}, which no record of its review gives, so {} runs in the pipeline",
                    w.by, rv.id, rv.id, rv.id
                ),
            });
        }
    };
    // The steps between: reviewed at this head, the PR is past them, and
    // nothing is on record of them - they did not run in this run.
    for j in b + 1..vi {
        let s = &p.steps[j];
        a.take(
            by,
            &Event::Skipped {
                step: s.id.clone(),
                reason: format!(
                    "adopted: {name} was reviewed at its head before this run began, and nothing is on record of {} for it",
                    s.id
                ),
            },
        )
        .map_err(refused)?;
        a.take(by, &goes(&p.steps[j + 1].id, None, None))
            .map_err(refused)?;
    }
    a.take(
        by,
        &Event::Started {
            step: rv.id.clone(),
        },
    )
    .map_err(refused)?;
    a.take(
        by,
        &Event::Returned {
            step: rv.id.clone(),
            handover: h,
        },
    )
    .map_err(refused)?;
    a.take(&w.by, &its_verdict).map_err(refused)?;

    // From the review step the run goes where its own rules send it for
    // that verdict, as the run engine would move it.
    let st = a.state();
    let (to, rule) = st.would_go(vi);
    let cond = rule.map(|r| st.cond_of(vi, r));
    let to_name = st.name_of(to).to_string();
    let by_rule = match (rule, &cond) {
        (Some(r), Some(c)) => format!("{}'s rule next[{r}] ({c})", rv.id),
        _ => format!("{product}'s pipeline"),
    };
    let judged_said = if verdict == "changes" {
        format!("{} asked for changes at its head {h7}", w.by)
    } else {
        format!(
            "{} approved it at its head {h7}; its checks: {}",
            w.by,
            match &seen {
                Some(Checks::Running(names)) => format!("still running ({})", names.join(", ")),
                Some(c) => c.word().to_string(),
                None => "not read".to_string(),
            }
        )
    };
    let into = match (verdict, to) {
        ("changes", Position::Step(t)) if rule.is_some() && t <= vi => Some(t),
        ("approved", Position::Step(t)) if t > vi => Some(t),
        ("changes", Position::Ask | Position::Park) if rule.is_some() => None,
        ("changes", _) => {
            return Err(format!(
                "{} asked for changes at its head {h7}, but {} has no rule that sends a change back for that: by {product}'s pipeline the run would go on to {to_name} as if the change were approved, so it fits no step",
                w.by, rv.id
            ))
        }
        _ => None,
    };
    let Some(t) = into else {
        return Ok(Placed {
            record: a,
            at: rv.id.clone(),
            said: format!(
                "{judged_said}; the run engine moves it to {to_name} on its next pass, as {by_rule} says"
            ),
        });
    };
    // A limit in the way is the run engine's to park the run at.
    let limit = rule
        .and_then(|r| st.back_edge(vi, r))
        .filter(|(_, used, may)| used >= may)
        .map(|(l, _, _)| l)
        .or_else(|| st.limit_before(t));
    if let Some(l) = limit {
        let said = format!(
            "{judged_said}; {by_rule} sends it to {to_name}, but {}: the run engine parks it at that limit ({}) on its next pass",
            st.limit_said(l),
            st.limit_key(l)
        );
        return Ok(Placed {
            record: a,
            at: rv.id.clone(),
            said,
        });
    }
    a.take(by, &goes(&to_name, rule, cond)).map_err(refused)?;
    let said = if verdict == "changes" {
        format!(
            "{judged_said}, and {by_rule} sends it back for round {}",
            a.state().steps[t].rounds + 1
        )
    } else {
        judged_said
    };
    Ok(Placed {
        record: a,
        at: to_name,
        said,
    })
}

/// [`Reads`] on this host: the forge through lib/forge.sh and the recorded
/// verdicts through lib/solo.sh, by lib/pipeline.sh's `pipeline_adopt_*`.
pub struct HostReads {
    host: Host,
    ws: String,
}

impl HostReads {
    pub fn new(ws: &Path) -> HostReads {
        HostReads {
            host: Host::new(ws),
            ws: ws.display().to_string(),
        }
    }

    /// `pipeline_adopt_<what> <ws> <args...>`: its answer, as JSON.
    fn read(&self, what: &str, args: &[&str]) -> Result<Value, String> {
        let mut all = vec![self.ws.as_str()];
        all.extend(args);
        let out = self
            .host
            .lib(READ_SECS, &format!("pipeline_adopt_{what}"), &all)?;
        serde_json::from_str(out.trim()).map_err(|e| format!("its answer does not parse: {e}"))
    }
}

impl Reads for HostReads {
    fn open_prs(&mut self, repo: &str) -> Result<Vec<Value>, String> {
        match self.read("open", &[repo])? {
            Value::Array(a) => Ok(a),
            _ => Err("its forge's answer is not a list of PRs".into()),
        }
    }

    fn pr(&mut self, repo: &str, number: u64) -> Result<Value, String> {
        self.read("pr", &[repo, &number.to_string()])
    }

    fn review(
        &mut self,
        repo: &str,
        number: u64,
        head: &str,
    ) -> Result<(Option<Value>, Option<String>), String> {
        let v = self.read("review", &[repo, &number.to_string(), head])?;
        Ok((
            v.get("recorded").filter(|r| !r.is_null()).cloned(),
            v.get("decision").and_then(Value::as_str).map(String::from),
        ))
    }

    fn checks(&mut self, repo: &str, number: u64) -> Result<Value, String> {
        self.read("checks", &[repo, &number.to_string()])
    }
}

/// A product's pipeline file as JSON, or why there is none to read.
fn pipeline_doc(ws: &Path, product: &str) -> Result<Value, String> {
    let path: PathBuf = ws.join(".cel/pipelines").join(format!("{product}.yaml"));
    if !path.is_file() {
        return Err(format!(
            "{product} has no pipeline file ({}), so there is no step to adopt it at",
            path.display()
        ));
    }
    load::yaml_json(&path).map_err(|e| {
        format!(
            "{product}'s pipeline file ({}) is not YAML that can be read: {e}",
            path.display()
        )
    })
}

/// `cel pipeline adopt <repo>#<n> | <product> [--dry-run] [--json]`.
pub(crate) fn main(args: &[String], usage: &str) -> i32 {
    let (mut json_out, mut dry_run) = (false, false);
    let mut words: Vec<&str> = Vec::new();
    for a in args {
        match a.as_str() {
            "--json" => json_out = true,
            "--dry-run" => dry_run = true,
            "-h" | "--help" => {
                print!("{usage}");
                return 0;
            }
            s if s.starts_with('-') => {
                eprint!("cel pipeline adopt: unknown argument '{s}'\n\n{usage}");
                return 2;
            }
            s => words.push(s),
        }
    }
    let [target] = words.as_slice() else {
        eprint!("cel pipeline adopt: it takes one PR (<repo>#<n>) or one product\n\n{usage}");
        return 2;
    };
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let Some(ws) = load::ws_current(&cwd) else {
        eprintln!(
            "cel pipeline adopt: not in a workspace - runs are kept in a workspace's .cel/runs/"
        );
        return 2;
    };
    let mut reads = HostReads::new(&ws);
    let products: BTreeMap<String, Vec<String>> = match reads
        .read("products", &[])
        .and_then(|v| serde_json::from_value(v).map_err(|e| e.to_string()))
    {
        Ok(p) => p,
        Err(e) => {
            eprintln!("cel pipeline adopt: this workspace's products cannot be read: {e}");
            return 1;
        }
    };
    let (product, only) = match target.rsplit_once('#') {
        Some((repo, n)) => {
            let Some(number) = n.parse::<u64>().ok().filter(|n| *n > 0) else {
                eprint!("cel pipeline adopt: '{target}' is not <repo>#<pr-number>\n\n{usage}");
                return 2;
            };
            let Some((product, _)) = products.iter().find(|(_, rs)| rs.iter().any(|r| r == repo))
            else {
                eprintln!(
                    "cel pipeline adopt: '{repo}' is not a repo of this workspace (its repos: {})",
                    products
                        .values()
                        .flatten()
                        .cloned()
                        .collect::<Vec<_>>()
                        .join(", ")
                );
                return 1;
            };
            (product.as_str(), Some((repo, number)))
        }
        None => {
            if !products.contains_key(*target) {
                eprintln!(
                    "cel pipeline adopt: \"{target}\" is not a product of this workspace (its products: {}) - name a product, or one PR as <repo>#<n>",
                    products.keys().cloned().collect::<Vec<_>>().join(", ")
                );
                return 1;
            }
            (*target, None)
        }
    };
    // A product's PRs are adopted by its own agent, or by a person: an
    // agent is known by the rule it reads only its own mail by.
    let by = match cel_inbox::agent_mailbox() {
        None => "owner".to_string(),
        Some(own) if own == format!("{product}-orch") => own,
        Some(own) => {
            eprintln!(
                "cel pipeline adopt: {product}'s open PRs are adopted by {product}'s own agent ({product}-orch) or by a person, not by {own} - no PR was read and nothing was written. Ask {product}-orch: cel inbox send {product}-orch \"<the PRs to adopt>\""
            );
            return 1;
        }
    };
    let doc = pipeline_doc(&ws, product);
    let ask = Ask {
        product,
        repos: &products[product],
        only,
        pipeline: doc.as_ref().map_err(Clone::clone),
        by: &by,
        now: time::epoch_secs(),
        dry_run,
    };
    let done = adopt(&ws, &ask, &mut reads);

    let (mut adopted, mut already, mut not) = (0, 0, 0);
    let mut rows = Vec::new();
    for r in &done.prs {
        let (line, row) = match &r.outcome {
            Outcome::Adopted { run, at, said } => {
                adopted += 1;
                (
                    match run {
                        Some(id) => format!("{}: adopted as run {id}, at {at}: {said}", r.pr),
                        None => format!("{}: would be adopted at {at}: {said}", r.pr),
                    },
                    json!({"pr": r.pr, "outcome": "adopted", "run": run, "at": at, "said": said}),
                )
            }
            Outcome::Already { run } => {
                already += 1;
                (
                    format!("{}: already a run ({run})", r.pr),
                    json!({"pr": r.pr, "outcome": "already_a_run", "run": run}),
                )
            }
            Outcome::NotAdopted { why } => {
                not += 1;
                (
                    format!("{}: not adopted: {why}", r.pr),
                    json!({"pr": r.pr, "outcome": "not_adopted", "why": why}),
                )
            }
        };
        if !json_out {
            println!("{line}");
        }
        rows.push(row);
    }
    for e in &done.errors {
        eprintln!("cel pipeline adopt: {e}");
    }
    if json_out {
        println!(
            "{}",
            json!({"product": product, "dry_run": dry_run, "prs": rows, "errors": done.errors})
        );
    } else if done.prs.is_empty() && done.errors.is_empty() {
        println!("{product}: no open PRs");
    } else {
        println!(
            "{product}: {adopted} {}, {already} already a run, {not} not adopted{}",
            if dry_run {
                "would be adopted"
            } else {
                "adopted"
            },
            if dry_run {
                " (a dry run: nothing was written)"
            } else {
                ""
            }
        );
    }
    i32::from(not > 0 || !done.errors.is_empty())
}
