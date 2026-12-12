//! A validated pipeline, as the run engine will read it. Every value here has
//! passed [`crate::check`]: ids are unique, every `next` target exists, every
//! back-edge has a limit, and every field a step takes is returned before it.

use serde_json::{json, Value};

use crate::ty::Ty;

#[derive(Clone, Debug, PartialEq)]
pub struct Pipeline {
    /// The product it is for: the file is `.cel/pipelines/<product>.yaml`.
    pub product: String,
    pub version: u32,
    pub about: Option<String>,
    /// Who may start a run: `owner` (the owner's ask), `triage` (a new issue
    /// a triage job turned into a run), `a2a` (another app's task over A2A).
    pub start: Vec<String>,
    /// The fields a run starts with (an A2A task's brief arrives as these).
    pub input: Vec<Field>,
    /// The fields a finished run reports (an A2A task's artifacts).
    pub output: Vec<String>,
    pub limits: Limits,
    pub steps: Vec<Step>,
    pub recurring: Vec<Job>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Field {
    pub name: String,
    pub ty: Ty,
}

/// Run-wide limits. Reaching any of them parks the run as a decision card.
#[derive(Clone, Debug, PartialEq)]
pub struct Limits {
    pub budget_usd: f64,
    pub active_minutes: u32,
    /// How often a run may take any back-edge that has no limit of its own.
    pub back_edges: Option<u32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Step {
    pub id: String,
    pub name: Option<String>,
    pub about: Option<String>,
    pub kind: Kind,
    pub runs_on: RunsOn,
    /// The step's environment, NAME and value, sorted by name.
    pub env: Vec<(String, String)>,
    /// Run only when the change touches one of these paths; skipped otherwise.
    pub when_paths: Vec<String>,
    pub takes: Vec<Field>,
    /// What it returns: for a decision step, its decision's fixed fields.
    pub returns: Vec<Field>,
    /// Checked in order once the step returns; the first that matches moves
    /// the run. None matching: the next step in file order.
    pub next: Vec<Rule>,
    /// Where the run goes when the step ends without returning its fields.
    pub unmatched: Unmatched,
    pub budget_usd: Option<f64>,
    pub max_rounds: Option<u32>,
    /// How long a round of it may run before it is failed, in minutes, as
    /// the file says it (`timeout`); none there is the default
    /// ([`Pipeline::timeout_minutes`]).
    pub timeout_minutes: Option<u32>,
    /// What a decision card this step raises says (P3's card fields).
    pub card: Option<Card>,
}

/// A step's timeout when its file gives it none, in minutes: an hour, or
/// the run's whole active time when that is less.
pub const STEP_TIMEOUT_MINUTES: u32 = 60;

impl Pipeline {
    /// How long a round of step `i` may run before it is failed, in
    /// minutes: its `timeout`, else [`STEP_TIMEOUT_MINUTES`] (the run's
    /// `limits.active_time`, when that is less). None for an owner
    /// decision: it waits for a person, however long.
    pub fn timeout_minutes(&self, i: usize) -> Option<u32> {
        let p = &self.steps[i];
        if matches!(p.kind, Kind::Decision(Decision::Owner)) {
            return None;
        }
        Some(
            p.timeout_minutes
                .unwrap_or_else(|| STEP_TIMEOUT_MINUTES.min(self.limits.active_minutes)),
        )
    }

    /// The pipeline as JSON: what `cel pipeline validate --json` gives for
    /// a valid file, and the dashboard's Pipelines screen draws. Every value
    /// is the checked one: a step's `runs_on` defaulted, a decision's fixed
    /// returns, each rule's target by name.
    pub fn to_json(&self) -> Value {
        let fields = |fs: &[Field]| -> Vec<Value> {
            fs.iter()
                .map(|f| json!({"name": f.name, "type": f.ty.to_string()}))
                .collect()
        };
        let steps: Vec<Value> = self
            .steps
            .iter()
            .enumerate()
            .map(|(i, s)| {
                let (kind, lifespan, owner) = s.kind.words();
                let next: Vec<Value> = s
                    .next
                    .iter()
                    .map(|r| {
                        json!({"if": cond(r), "to": self.target_name(r.to), "limit": r.limit,
                            "back_edge": matches!(r.to, Target::Step(t) if t <= i)})
                    })
                    .collect();
                json!({
                    "id": s.id, "name": s.name, "about": s.about,
                    "kind": kind, "lifespan": lifespan, "owner": owner,
                    "profile": match &s.kind { Kind::Agent { profile, .. } => profile.clone(), _ => None },
                    "decision": s.kind.decision_json(),
                    "run": match &s.kind { Kind::Script { run } => Some(run.clone()), _ => None },
                    "runs_on": s.runs_on.to_json(), "when_paths": s.when_paths,
                    "max_rounds": s.max_rounds, "budget_usd": s.budget_usd,
                    "timeout_secs": self.timeout_minutes(i).map(|m| i64::from(m) * 60),
                    "takes": fields(&s.takes), "returns": fields(&s.returns),
                    "next": next, "unmatched": match s.unmatched { Unmatched::Park => "park", Unmatched::Ask => "ask" },
                })
            })
            .collect();
        let recurring: Vec<Value> = self
            .recurring
            .iter()
            .map(|j| {
                json!({
                    "id": j.id, "about": j.about,
                    "trigger": match &j.trigger {
                        Trigger::PrHead => "pr_head".to_string(),
                        Trigger::IssueOpened => "issue_opened".to_string(),
                        Trigger::Cron(c) => format!("cron {c}"),
                    },
                    "role": match j.role { JobRole::Solo => "solo", JobRole::Reviewer => "reviewer" },
                    "runs_on": j.runs_on.to_json(), "profile": j.profile, "budget_usd": j.budget_usd,
                })
            })
            .collect();
        json!({
            "product": self.product, "version": self.version, "about": self.about,
            "start": self.start, "input": fields(&self.input), "output": self.output,
            "limits": {
                "budget_usd": self.limits.budget_usd,
                "active_time_secs": i64::from(self.limits.active_minutes) * 60,
                "back_edges": self.limits.back_edges,
            },
            "steps": steps, "recurring": recurring,
        })
    }

    /// A rule's `to` by name: the step's id, or ask, park, done.
    pub fn target_name(&self, t: Target) -> &str {
        match t {
            Target::Step(k) => &self.steps[k].id,
            Target::Ask => "ask",
            Target::Park => "park",
            Target::Done => "done",
        }
    }
}

/// The field a review step may return beside its verdict: how far the
/// change has drifted from its handover (factory plan 2.3).
pub const SCOPE_DRIFT: &str = "scope_drift";

/// Its words: no drift; out of the handover's scope; much larger than its
/// size estimate; review rounds that do not converge.
pub const DRIFTS: &[&str] = &["none", "scope", "size", "non_convergence"];

/// What a step judges, by the choice it returns its verdict in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Judges {
    /// A review: a choice with both `approved` and `changes`, the words
    /// `cel pr review` records.
    Review,
    /// QA: a choice with both `pass` and `fail`.
    Qa,
}

impl Judges {
    /// What a choice of `words` judges, when it is a verdict's.
    pub fn of(words: &[String]) -> Option<Judges> {
        let has = |w: &str| words.iter().any(|x| x == w);
        if has("approved") && has("changes") {
            Some(Judges::Review)
        } else if has("pass") && has("fail") {
            Some(Judges::Qa)
        } else {
            None
        }
    }
}

impl Step {
    /// Does it spend from the run's budget as it runs? A step in a sandbox
    /// does: the sandbox's spend is its cost.
    pub fn spends(&self) -> bool {
        matches!(self.runs_on, RunsOn::Sandbox { .. })
    }

    /// The field it returns its verdict in, and what it judges: the first
    /// choice it returns that is a review's or QA's. Only an agent's or a
    /// command's step judges; a decision's returns are its decision's.
    pub fn judgement(&self) -> Option<(&Field, Judges)> {
        if matches!(self.kind, Kind::Decision(_)) {
            return None;
        }
        judgement_of(&self.returns)
    }
}

/// The field of `returns` a verdict is returned in, and what it judges: the
/// first choice that is a review's or QA's.
pub(crate) fn judgement_of(returns: &[Field]) -> Option<(&Field, Judges)> {
    returns.iter().find_map(|f| match &f.ty {
        Ty::Choice(w) => Judges::of(w).map(|j| (f, j)),
        _ => None,
    })
}

/// A rule's `if`: `field=value`, `field!=value`.
pub(crate) fn cond(r: &Rule) -> String {
    format!(
        "{}{}{}",
        r.field,
        if r.negate { "!=" } else { "=" },
        r.value
    )
}

impl Kind {
    /// Its kind, an agent step's lifespan and its long-lived agent, as the
    /// file words them.
    pub fn words(&self) -> (&'static str, Option<&'static str>, Option<String>) {
        match self {
            Kind::Agent {
                lifespan, owner, ..
            } => (
                "agent",
                Some(match lifespan {
                    Lifespan::OneTime => "one-time",
                    Lifespan::LongLived => "long-lived",
                }),
                owner.clone(),
            ),
            Kind::Script { .. } => ("script", None, None),
            Kind::Decision(_) => ("decision", None, None),
        }
    }

    /// A decision step's call: the checkpoint's rules and mode, or the
    /// owner's card; null for any other step.
    pub fn decision_json(&self) -> Value {
        match self {
            Kind::Decision(Decision::Checkpoint { rules, mode }) => {
                json!({"call": "checkpoint", "rules": rules, "mode": mode})
            }
            Kind::Decision(Decision::Owner) => json!({"call": "owner"}),
            _ => Value::Null,
        }
    }
}

impl RunsOn {
    /// `"host"`, or the sandbox: its provider, image and size.
    pub fn to_json(&self) -> Value {
        match self {
            RunsOn::Host => Value::from("host"),
            RunsOn::Sandbox {
                provider,
                image,
                size,
            } => json!({"sandbox": provider, "image": image, "size": size}),
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Kind {
    /// An agent's judgement.
    Agent {
        lifespan: Lifespan,
        /// A long-lived step's agent: `product-agent`, a recurring job's id,
        /// or a shared agent of the box, `shared:<name>`.
        owner: Option<String>,
        /// A one-time step's profile (workspace.yaml's profiles).
        profile: Option<String>,
        /// A one-time step on a sandbox: the repo of its product its agent
        /// works in (`cel agent start` checks it, and needs one when the
        /// product has several).
        repo: Option<String>,
    },
    /// A command's certainty: `run`, with `{field}` filled from what it takes.
    Script { run: String },
    /// Control.
    Decision(Decision),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Lifespan {
    /// An agent made for the step, and shut down when the step ends.
    OneTime,
    /// The product agent, or a recurring job's agent.
    LongLived,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Decision {
    /// The risk checkpoint (docs/checkpoint.md): `call` land, ask or block.
    Checkpoint { rules: String, mode: String },
    /// The owner, on a decision card: `answer` is one of the card's options.
    Owner,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RunsOn {
    Host,
    Sandbox {
        provider: String,
        image: String,
        size: Option<String>,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Rule {
    pub field: String,
    /// `field!=value` rather than `field=value`.
    pub negate: bool,
    pub value: String,
    pub to: Target,
    pub limit: Option<u32>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Target {
    /// A step, by its index in [`Pipeline::steps`].
    Step(usize),
    /// Park the run as a decision card for the owner.
    Ask,
    /// Park the run with the product agent.
    Park,
    /// End the run.
    Done,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Unmatched {
    Park,
    Ask,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Card {
    pub choice: Option<String>,
    /// An owner decision's options, name and what choosing it does.
    pub options: Vec<(String, String)>,
    pub recommend: Option<String>,
    pub if_ignored: Option<String>,
    pub group_key: Option<String>,
    pub urgent: bool,
}

/// A recurring job: a long-lived agent with a fresh session for each job.
#[derive(Clone, Debug, PartialEq)]
pub struct Job {
    pub id: String,
    pub about: Option<String>,
    pub trigger: Trigger,
    pub role: JobRole,
    pub runs_on: RunsOn,
    pub profile: Option<String>,
    pub env: Vec<(String, String)>,
    pub budget_usd: Option<f64>,
}

/// What a recurring job's agent is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum JobRole {
    /// A lane of the product's own agent, with its role (`solo`).
    Solo,
    /// The product's repo reviewer: each job a review of one PR's head, in
    /// a fresh session that reads and records a verdict and builds nothing.
    Reviewer,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Trigger {
    /// Each new head of each open PR.
    PrHead,
    /// Each new issue.
    IssueOpened,
    /// A cron schedule, its five fields.
    Cron(String),
}
