//! A validated pipeline, as the run engine will read it. Every value here has
//! passed [`crate::check`]: ids are unique, every `next` target exists, every
//! back-edge has a limit, and every field a step takes is returned before it.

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
}

impl Step {
    /// Does it spend from the run's budget as it runs? A step in a sandbox
    /// does: the sandbox's spend is its cost.
    pub fn spends(&self) -> bool {
        matches!(self.runs_on, RunsOn::Sandbox { .. })
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Kind {
    /// An agent's judgement.
    Agent {
        lifespan: Lifespan,
        /// A long-lived step's agent: `product-agent` or a recurring job's id.
        owner: Option<String>,
        /// A one-time step's profile (workspace.yaml's profiles).
        profile: Option<String>,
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
    pub runs_on: RunsOn,
    pub profile: Option<String>,
    pub env: Vec<(String, String)>,
    pub budget_usd: Option<f64>,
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
