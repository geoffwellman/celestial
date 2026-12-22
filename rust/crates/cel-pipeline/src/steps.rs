//! RUNNING A STEP (docs/pipelines.md "Running steps"): what the run engine
//! does at the step a run is at, by the step's kind, each pass
//! ([`crate::engine::pass`]), under the run's lock.
//!
//! A step not started since the run got there is started - skipped first
//! when its `when` paths are not touched - and the fields it takes are
//! handed to it (its handover in, `steps/<step>.<round>/in.json` beside
//! the log):
//!
//! - AN AGENT STEP. A one-time step's agent is a lane of the product's
//!   agent, started through `cel agent start solo --lane` - on this host, or
//!   in a sandbox with `--sandbox`, where it holds no host key and reaches
//!   models through its sandbox's model link. A step in this host's Docker
//!   (`local-docker`) STARTS FROM ITS PRODUCT'S IMAGE: the current image of
//!   its `image` variant (`cel image build`'s), whose warm stores hold its
//!   dependencies - recorded on its `step_started` (tag, digest, repo,
//!   commit, setup scripts' hash), its sandbox made from that digest and
//!   refused when its provider says it runs another. ITS LAUNCH RUNS DETACHED
//!   FROM THE TICK, as a step's command does, so a slow one holds up
//!   nothing: a later tick reads how it ended - and how long it took - and
//!   gives a launched agent its step key and mails it its task, or fails the
//!   step with the launch's reason. A
//!   long-lived step owned by the product agent is mailed to it. Each round
//!   has a STEP KEY, a secret made for it and given to its agent alone -
//!   put into its sandbox, or kept in a host-only folder from which `cel
//!   pipeline key` gives it to that agent only - and never mailed or
//!   logged. The agent hands over by mail: one JSON object of the step's
//!   fields, sent to `<product>-orch` with the step's condition key and its
//!   step key after it. Mail without the key, or from another agent, is
//!   not its handover: it is ignored, and said once. So a sender's name,
//!   which anyone can give, is never what makes a handover the agent's.
//! - A SCRIPT STEP. Its command, `{field}`s filled (each quoted, in one
//!   pass over the command, so no value is read for another `{field}`),
//!   runs detached from the steward's tick with exactly the environment its
//!   pipeline gives it - `PATH`, `HOME`, `CEL_HANDOVER` (the file it writes
//!   its fields to) and its `env` - and nothing else of the steward's; in a
//!   sandbox, through `cel sandbox dispatch`, capped at what the run has
//!   left to spend.
//! - A DECISION STEP. `owner`: a card for the owner (the step's `card`),
//!   and only a person's answer, one of its options, is what it returns.
//!   `checkpoint`: `cel checkpoint record` on the run's PR; its call, score
//!   and reasons are what it returns.
//!
//! A running step that has ended - its agent handed over, its command
//! exited, the owner answered - ends here: WHAT IT HANDED OVER IS CHECKED
//! AGAINST THE FIELDS IT DECLARES before the run moves on. All of them,
//! each of its type, and no other: it returned; otherwise it failed, the
//! reason naming each field that is missing or wrong, and the run goes to
//! its `unmatched` (a card, [`crate::engine`]). What a sandbox spent on it
//! is recorded as its cost, so the run's budget sees it before its next
//! step; a step whose spend cannot be read stays running, read again next
//! tick, and ends only once it is. A step that runs in a sandbox starts
//! only with [`SPEND_FLOOR_USD`] of the run's budget left (the run parks
//! at its budget otherwise), and no step starts once the tick's time is
//! spent: the next tick starts it.
//!
//! A RUNNING STEP DOES NOT RUN FOR EVER. Each has a timeout (its
//! `timeout`, else an hour or the run's active time when that is less;
//! an owner decision has none): a round that passes it without handing
//! over fails, the reason naming the step and the timeout, and its command
//! is stopped. A one-time agent whose process is gone - none of it on this
//! host, no sandbox of it left, and nothing of cel's bringing it back -
//! fails the same way at the next tick, without waiting for the timeout.
//! Either way the run goes to the step's `unmatched`, and waits there on
//! its one card.
//!
//! A ONE-TIME STEP'S AGENT GOES WHEN ITS ROUND ENDS ([`sweep`]) - returned,
//! failed or timed out: its session is closed, its sandbox destroyed once
//! its work is saved to the host (`cel sandbox destroy`'s own rule), and
//! its folder and the worktrees in it removed, what was uncommitted kept
//! in the repo as a commit. That runs detached too, once the round's end
//! is written AND ITS LAUNCH HAS ENDED - a launch still running may yet
//! make the agent, which a shutdown before it would miss - and again on a
//! later pass when a crash came between, or when the shutdown was lost. A
//! long-lived agent is never shut down.

use std::fs;
use std::path::{Path, PathBuf};

use cel_format::time;
use serde_json::{json, Map, Value};

use crate::engine::{heard, is, not_a_person, CardAsk, Cards, Heard, ENGINE};
use crate::jobs::{self, JobId, Now};
use crate::model::{Decision, Kind, Lifespan, RunsOn, Step, SCOPE_DRIFT};
use crate::recurring::{AgentNow, Review, Reviewed, Runtime};
use crate::run::{
    dur, fields_problems, Event, Position, Run, RunError, RunState, StepImage, StepStatus,
    SPEND_FLOOR_USD,
};
use crate::shared::{self, Declared};
use crate::ty::Ty;

/// What the run engine does outside the run's record to run a step,
/// through cel's own commands ([`crate::hands::Host`]), or a test's.
pub trait Hands {
    /// Starts a one-time step's agent (`cel agent start solo --lane`),
    /// detached from the steward's tick as a step's command is: its launch
    /// writes its pid, its output and, when it ends, its exit code into
    /// `l.dir`, stopped when it has run [`LAUNCH_SECS`].
    fn launch(&mut self, l: &Launch) -> Result<(), String>;
    /// The current image of `product`'s `variant`, as `cel image build`
    /// promoted it: none when it has none.
    fn image(&mut self, product: &str, variant: &str) -> Result<Option<StepImage>, String>;
    /// The agent snapshot a step on Daytona starts from, as `cel sandbox
    /// image push --provider daytona` registered it: none when it has none.
    /// Daytona reports a snapshot by its name, which carries the sha256 of
    /// its recipe: that is its digest here.
    fn daytona_image(&mut self) -> Result<Option<StepImage>, String> {
        Ok(None)
    }
    /// Why the one-time agent of `k`'s round is gone: no process of it
    /// runs on this host, or it has no sandbox left - and nothing of cel's
    /// is bringing it back. None while it runs, and when that cannot be
    /// told.
    fn gone(&mut self, k: &StepKey) -> Option<String>;
    /// Shuts a one-time step's agent down, detached as its launch was: its
    /// session closed, its sandbox destroyed once its work is saved to the
    /// host, its folder and the worktrees in it removed. It writes its
    /// pid, its output and, when it ends, its exit code into `s.dir`.
    fn shut_down(&mut self, s: &Shutdown) -> Result<(), String>;
    /// Stops a step's command, started as `unit` with its round's folder
    /// `dir`, and everything it started: its timeout has passed.
    fn stop(&mut self, unit: &str, dir: &Path) -> Result<(), String>;
    /// Mails `text` to agent `to`, from the steward.
    fn mail(&mut self, to: &str, text: &str) -> Result<(), String>;
    /// Keeps `key` as the step key of `k`'s round, in a host-only folder,
    /// and gives it to its agent alone: into the agent's sandbox when it
    /// has one (the step's, or the long-lived agent's own), else for `cel
    /// pipeline key`. Where the agent finds it.
    fn keep_key(&mut self, k: &StepKey, key: &str) -> Result<KeyAt, String>;
    /// The step key kept for `k`'s round: none when none is kept.
    fn kept_key(&mut self, k: &StepKey) -> Result<Option<String>, String>;
    /// Forgets the step key of `k`'s round: its step has ended.
    fn forget_key(&mut self, k: &StepKey);
    /// Every handover mail to agent `to` whose condition key starts with
    /// `prefix`, oldest first.
    fn handovers(&mut self, prefix: &str, to: &str) -> Result<Vec<Mail>, String>;
    /// Starts a step's command, detached from the steward's tick: it writes
    /// its pid, stdout, stderr and, when it ends, its exit code into `dir`.
    fn spawn(&mut self, s: &Spawn) -> Result<(), String>;
    /// The first of `globs` a PR touches, with the file (`forge_pr_files`):
    /// none when it touches none of them.
    fn touches(&mut self, pr: &str, globs: &[String]) -> Result<Option<(String, String)>, String>;
    /// What a sandbox (or every sandbox of an owner) has spent, in USD.
    fn spent(&mut self, s: &Spent) -> Result<f64, String>;
    /// Is this tick's time spent? No step starts then: the next tick
    /// starts it.
    fn out_of_time(&mut self) -> bool;
    /// The box's shared agents, as the owner declares them now: a step one
    /// owns is checked against them when it is queued.
    fn declared(&mut self) -> Declared;
    /// The running runtime of shared agent `name`'s job `seq` - its
    /// session `<name>-j<seq>`, from its Rex record: its pid and start
    /// time and the mailbox it reads. None while none runs.
    fn job_runtime(&mut self, name: &str, seq: u32) -> Option<Runtime>;
    /// How the session of shared agent `name`'s job `seq`, whose runtime
    /// was `rt` (pid, start), is now: running; closed by the owner from its
    /// own terminal (`Stopped`); died; its record gone (`Absent`); or it
    /// cannot be told.
    fn job_gone(&mut self, name: &str, seq: u32, rt: &(i64, String)) -> AgentNow;
    /// What a shared job's PR left since `since`: the verdict recorded for
    /// it, and its text (its diff, and the findings its mailbox `inbox` -
    /// the PR's review or QA alias - mailed), which the product's memory
    /// file may not copy.
    fn job_reviewed(&mut self, r: &Review, inbox: &str, since: i64) -> Result<Reviewed, String>;
    /// Shuts a shared job down, detached as its launch was: its session
    /// closed and its job's folder removed; the product's memory file
    /// stays. It writes its pid, its output and, when it ends, its exit
    /// code into `e.dir`.
    fn end_job(&mut self, e: &JobEnd) -> Result<(), String>;
    /// Brings a sandboxed step's run branch out of its agent's sandbox: the
    /// bundle of that branch, checked against the allow-list and the base,
    /// pushed, and its PR opened or updated (`cel sandbox collect --pr`), so
    /// a later round updates the same PR. Bounded; a refusal says why, in
    /// cel's words.
    fn bring_out(&mut self, b: &BringOut) -> Result<BroughtOut, String>;
}

/// Whose step key: round `round` of step `step` of run `run`, its agent
/// `agent` - in a sandbox of `sandbox` when the step runs in one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StepKey {
    pub product: String,
    pub run: String,
    pub step: String,
    pub round: u32,
    pub agent: String,
    pub sandbox: Option<String>,
}

/// Where an agent finds its step key.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum KeyAt {
    /// This file in its sandbox.
    Sandbox(String),
    /// On this host, from `cel pipeline key`.
    Host,
}

/// A mail in the mailbox.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Mail {
    pub id: String,
    pub fp: String,
    pub from: String,
    pub message: String,
}

/// A one-time step's agent: lane `lane` of `product`'s agent, named `agent`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Launch {
    pub product: String,
    pub lane: String,
    pub agent: String,
    pub profile: Option<String>,
    /// The sandbox provider it runs in; none on this host.
    pub sandbox: Option<String>,
    /// The product image its sandbox is made from; none for the general one.
    pub image: Option<StepImage>,
    /// The size its sandbox is made at (`runs_on.size`); none for the box's
    /// default. Only a provider that sets one at create applies it.
    pub size: Option<String>,
    /// Where its launch writes its pid, output and exit code.
    pub dir: PathBuf,
    /// A name for its launch alone (its user unit's).
    pub unit: String,
    /// The repo of its product a sandboxed agent works in (the step's
    /// `repo`); none when the product has one, which `cel agent start` finds.
    pub repo: Option<String>,
    /// The branch of that repo its checkout starts from: the run's base_ref
    /// as its intake handed it over, else the repo's default branch. Only
    /// a sandboxed step's; none on this host.
    pub base_ref: Option<String>,
    /// The run's branch a sandboxed step's sandbox is launched on, with the
    /// base it starts from; none on this host ([`run_branch`]).
    pub sandbox_branch: Option<String>,
}

/// A sandboxed step's run branch, to bring out of its agent's sandbox
/// ([`Hands::bring_out`]): from `base` (the run's base, else the repo's
/// default), with the PR's `title` and `body` (a file), and the `allow`
/// paths the change may touch.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BringOut {
    pub product: String,
    /// The step's agent, whose sandbox the branch is in.
    pub agent: String,
    /// The product's repo the sandbox works in; none when the product has one.
    pub repo: Option<String>,
    pub branch: String,
    pub base: Option<String>,
    pub title: String,
    pub body: PathBuf,
    pub allow: Vec<String>,
}

/// What bringing a branch out came to: the PR it is on (`<repo>#<n>`), and
/// the commit it was brought out at.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BroughtOut {
    pub pr: String,
    pub head: String,
}

/// The provider whose sandboxes are containers of this host's Docker, where
/// `cel image build` keeps a product's images: a step there starts from its
/// product's image. Elsewhere (Daytona) a step boots its provider's agent
/// image: product images are not pushed to providers yet.
const HOST_DOCKER: &str = "local-docker";

/// The provider whose sandboxes boot cel's agent snapshot: a step there
/// records that snapshot and is refused a sandbox made from another.
pub(crate) const DAYTONA: &str = "daytona";

/// Does a step in a sandbox of `provider` start from its product's image:
/// one in this host's Docker - and, only under the test suite, one in
/// cel-sandbox's fake, which stands in for it there (as check.rs lets it).
fn from_host_image(provider: &str) -> bool {
    provider == HOST_DOCKER || (provider == "fake" && cel_inbox::under_suite())
}

/// A one-time step's agent to shut down: lane `lane` of `product`'s agent,
/// named `agent`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Shutdown {
    pub product: String,
    pub lane: String,
    pub agent: String,
    /// Where its shutdown writes its pid, output and exit code.
    pub dir: PathBuf,
    /// A name for its shutdown alone (its user unit's).
    pub unit: String,
    /// Whether its sandbox is kept, with its work, rather than destroyed:
    /// its step's branch could not be brought out.
    pub keep_sandbox: bool,
}

/// A shared agent's job to shut down: job `seq` of agent `name` for
/// `product` (its session `<name>-j<seq>`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JobEnd {
    pub product: String,
    pub name: String,
    pub seq: u32,
    /// Where its shutdown writes its pid, output and exit code.
    pub dir: PathBuf,
    /// A name for its shutdown alone (its user unit's).
    pub unit: String,
}

/// Where a step's command runs, and with what environment.
#[derive(Clone, Debug, PartialEq)]
pub enum Place {
    /// On this host, with exactly `env` and nothing else.
    Host { env: Vec<(String, String)> },
    /// cel's own command (the checkpoint's), with the steward's environment.
    Cel,
    /// In a fresh sandbox (`cel sandbox dispatch`), capped at `max_usd`,
    /// the command run there with exactly `env`, and stopped there after
    /// `timeout_secs`; `git_ref` is the commit put in (the run's latest
    /// handed-over sha), else the checkout's HEAD.
    Sandbox {
        provider: String,
        max_usd: f64,
        git_ref: Option<String>,
        env: Vec<(String, String)>,
        timeout_secs: i64,
    },
}

/// A step's command to start.
#[derive(Clone, Debug, PartialEq)]
pub struct Spawn {
    pub product: String,
    /// The round's folder: its stdout, stderr, pid and exit go there.
    pub dir: PathBuf,
    /// A name for it alone (its user unit's).
    pub unit: String,
    pub cmd: String,
    pub place: Place,
}

/// Whose spend to read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Spent {
    /// Every sandbox of this owner (an agent).
    Owner(String),
    /// This sandbox.
    Id(String),
}

/// The file a script writes the fields it returns to (`$CEL_HANDOVER`).
pub const OUT: &str = "out.json";
/// The handover in: what the step takes, and what it must return.
pub const IN: &str = "in.json";
/// How long a started command may go without its pid before it counts as
/// one that never started.
const START_GRACE_SECS: i64 = 120;
/// How long `cel agent start` may take before its launch is stopped: a
/// sandbox is made, the agent's files put in and its runtime started.
pub const LAUNCH_SECS: u64 = 180;
/// How long shutting an agent down may take before it is stopped: a
/// sandbox's work is saved to the host first.
pub const SHUTDOWN_SECS: u64 = 600;
/// How long past its timeout a sandbox's command has to end by itself: its
/// sandbox stops it there (`cel sandbox dispatch --timeout`), brings back
/// what it wrote and says what it spent. Only after this is it stopped
/// from here.
const SANDBOX_GRACE_SECS: i64 = 300;
/// In a one-time agent's round folder: its launch's folder; the mark that
/// it was given its step key and mailed its task; its shutdown's folder,
/// with which start of it this is and the mark that its end was read. In
/// the launch's and the shutdown's: when it was asked for.
pub const LAUNCH: &str = "launch";
const TASKED: &str = "tasked";
pub const END: &str = "end";
const AT: &str = "at";
const END_TRIES: &str = "tries";
const END_READ: &str = "read";
/// In a one-time sandboxed step's round folder: the mark that its branch
/// could not be brought out, so its sandbox is kept with its work when its
/// agent is shut down, not destroyed.
const KEPT_MARK: &str = "kept";
/// In a sandboxed step's round folder: the body of the PR its branch is
/// brought out for.
const PR_BODY: &str = "pr-body.md";
/// How long after it was asked for a launch can still be running: it may
/// take [`START_GRACE_SECS`] to start, is stopped at [`LAUNCH_SECS`], and
/// killed 10 seconds on when it has not ended. Past this, a pid in its
/// folder is another process's (the box restarted).
const LAUNCH_WAIT_SECS: i64 = START_GRACE_SECS + 180 + 30;
/// How often a shutdown is started when it was lost (it never started, or
/// ended without saying how).
pub const SHUTDOWN_TRIES: u32 = 3;
/// In a run's folder: the mark that every one-time agent of a finished run
/// is shut down, so a later tick looks no further.
const AGENTS_ENDED: &str = "agents-ended";
/// In a shared step's round folder: the shared agent its job is queued
/// for, from when it is queued; and, once its job has ended for the run,
/// `<name>` and its job's seq (`-` when none was launched), which the
/// sweep shuts down.
const SHARED_MARK: &str = "shared";
const JOB_MARK: &str = "job";

/// The folder of round `round` of step `step` of `run`.
pub fn round_dir(run: &Run, step: &str, round: u32) -> PathBuf {
    run.dir().join("steps").join(format!("{step}.{round}"))
}

/// The branch a run's sandboxed steps work on: the one their sandboxes are
/// launched on, and whose PR is opened ([`bring_out_step`]). One per run,
/// named from the run's id, which is fixed when the run is created - so
/// every round of every sandboxed step of a run commits to the same branch,
/// and a later round updates its PR, never a second one.
pub fn run_branch(run_id: &str) -> String {
    format!("pipeline/{run_id}")
}

/// The condition key a step's handover mail carries, before its step key
/// (`<this>:<key>`).
pub fn handover_key(product: &str, id: &str, step: &str, round: u32) -> String {
    format!("pipeline:{product}:{id}:{step}:{round}")
}

/// The agent step `i` of `st` is done by, at round `round`: a one-time
/// step's lane of the product's agent, the product's agent itself, or -
/// for a step a shared agent owns - its job's mailbox, the PR's review (or
/// QA) alias it was queued for; none for any other step.
pub fn step_key(st: &RunState, i: usize, round: u32) -> Option<StepKey> {
    let p = &st.pipeline.steps[i];
    let Kind::Agent {
        lifespan, owner, ..
    } = &p.kind
    else {
        return None;
    };
    let (agent, sandbox) = match lifespan {
        Lifespan::OneTime => (
            format!("{}-{}", st.product, lane(&st.id, &p.id, round)),
            match &p.runs_on {
                RunsOn::Sandbox { provider, .. } => Some(provider.clone()),
                RunsOn::Host => None,
            },
        ),
        Lifespan::LongLived if shared_owner(owner.as_deref()).is_some() => {
            (st.steps[i].inbox.clone()?, None)
        }
        Lifespan::LongLived => (format!("{}-orch", st.product), None),
    };
    Some(StepKey {
        product: st.product.clone(),
        run: st.id.clone(),
        step: p.id.clone(),
        round,
        agent,
        sandbox,
    })
}

/// The shared agent a step's owner names (`shared:<name>`): its name.
fn shared_owner(owner: Option<&str>) -> Option<&str> {
    owner?.strip_prefix(shared::PREFIX)
}

/// What the run engine does with a long-lived step's owner: the one place
/// that says it. The product agent is given the step; a shared agent's job
/// queues it; any other name is a recurring job's, and the engine does not
/// run a step one owns yet (its agent runs on its own triggers only). The
/// pipeline check refuses that last case by this same classification.
pub enum LongLivedOwner<'a> {
    ProductAgent,
    Shared(&'a str),
    RecurringJob(&'a str),
}

pub fn long_lived_owner(owner: &str) -> LongLivedOwner<'_> {
    if owner == "product-agent" {
        LongLivedOwner::ProductAgent
    } else if let Some(name) = owner.strip_prefix(shared::PREFIX) {
        LongLivedOwner::Shared(name)
    } else {
        LongLivedOwner::RecurringJob(owner)
    }
}

/// A new step key: 32 hex digits from the system's random source.
fn new_key() -> Result<String, String> {
    use std::io::Read;
    let mut b = [0u8; 16];
    fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut b))
        .map_err(|e| format!("no random bytes for its step key: {e}"))?;
    Ok(b.iter().map(|x| format!("{x:02x}")).collect())
}

/// A one-time step's lane: the run id's last four hex digits, the step,
/// the round (`a1b2-implement-r1`), as a lane name may be.
pub fn lane(run_id: &str, step: &str, round: u32) -> String {
    let salt = run_id.rsplit('-').next().unwrap_or(run_id);
    let words: Vec<&str> = step
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    format!("{salt}-{}-r{round}", words.join("-").to_ascii_lowercase())
}

/// The longest name an agent may have (cel_alias_norm cuts there).
const AGENT_NAME_MAX: usize = 32;

/// One pass over the step `run` is at: started, or taken in when it has
/// ended; what it did, one line each. An agent step that ended has its
/// step key forgotten once that is written, and a one-time agent whose
/// round has ended is shut down ([`sweep`]).
pub fn work(
    run: &Run,
    now: i64,
    cards: &mut dyn Cards,
    hands: &mut dyn Hands,
) -> Result<Vec<String>, RunError> {
    let mut said = Vec::new();
    let mut ended: Option<StepKey> = None;
    match run.write_as(now, true, |st| {
        Ok::<_, RunError>(at(run, st, now, cards, hands, &mut said, &mut ended))
    }) {
        Ok((st, _)) => {
            if let Some(k) = ended {
                hands.forget_key(&k);
            }
            sweep(run, &st, now, hands, &mut said);
            Ok(said)
        }
        // a halted run is the halt's to handle (engine::advance), and what
        // its steps launched is ended here: the halt stops the run
        Err(RunError::Halted(_)) => {
            said.extend(sweep_halted(run, now, hands));
            Ok(said)
        }
        Err(e) => Err(e),
    }
}

/// A ONE-TIME AGENT GOES WHEN ITS ROUND ENDS, AND SO DOES A SHARED JOB.
/// Every round of a one-time agent step of `st` that was launched and has
/// ended - returned, failed or timed out - has its agent shut down
/// ([`Hands::shut_down`], detached), and every round of a step a shared
/// agent owns has its job's session and folder shut down
/// ([`Hands::end_job`]): only now its end is in the run's record, so a
/// crash between the two shuts it down on the next pass - and ONLY ONCE
/// ITS LAUNCH HAS ENDED, as a launch still running (a round may time out
/// or fail under it) would make the agent after a shutdown that found
/// nothing. A shared round the run left while its job waited has that job
/// cancelled, or ended when it was launched already. How a shutdown ended
/// is read on a later pass: one that was lost is started again
/// ([`SHUTDOWN_TRIES`] starts in all), and one that left something of the
/// agent behind is said, and mailed to the product's agent, once. A round
/// still running, or still waiting for its job, is left alone, and so is
/// the product's long-lived agent. True once nothing of this is left to
/// do.
pub fn sweep(
    run: &Run,
    st: &RunState,
    now: i64,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
) -> bool {
    let mut settled = true;
    for (p, s) in st.pipeline.steps.iter().zip(&st.steps) {
        let Kind::Agent {
            lifespan, owner, ..
        } = &p.kind
        else {
            continue;
        };
        let shared = shared_owner(owner.as_deref()).is_some();
        if *lifespan != Lifespan::OneTime && !shared {
            continue;
        }
        // a shared step's round past its last started one: one whose job
        // it waited for, and left
        let last = if shared && s.queued.is_none() {
            s.rounds + 1
        } else {
            s.rounds
        };
        for round in 1..=last {
            if round == s.rounds && s.status == StepStatus::Running {
                settled = false;
                continue;
            }
            // how the round ended, for its shared job's record
            let outcome = if round != s.rounds {
                Err(format!("its run left {} (round {round})", p.id))
            } else if s.status == StepStatus::Returned {
                Ok(())
            } else {
                Err(s
                    .reason
                    .clone()
                    .unwrap_or_else(|| format!("{} {} (round {round})", p.id, s.status.word())))
            };
            settled &= sweep_round(run, &p.id, round, outcome, now, hands, said);
        }
    }
    settled
}

/// [`sweep`] over a finished run, every round of which has ended, from its
/// folder alone (a tick does not read a finished run's record): each round
/// that was launched. Once every one of them is shut down and that has
/// been read, a mark in the run's folder says so, and a later tick looks
/// no further.
pub fn sweep_done(run: &Run, now: i64, hands: &mut dyn Hands) -> Vec<String> {
    let mark = run.dir().join(AGENTS_ENDED);
    let mut said = Vec::new();
    if mark.exists() {
        return said;
    }
    if sweep_folder(
        run,
        &format!("its run {} is done", run.id()),
        now,
        hands,
        &mut said,
    ) {
        let _ = fs::write(mark, "");
    }
    said
}

/// [`sweep`] over a halted run, from its folder alone: its record refuses
/// every write, so its state is not read. A halt is a stop - its record has
/// problems and nothing moves on - so each round that was launched is ended
/// as a finished run's is ([`sweep_folder`]): its agent shut down, once its
/// launch has ended, and a shutdown already read left alone. Without this a
/// halted run's one-time agent keeps running, and nothing ever shuts it down.
pub fn sweep_halted(run: &Run, now: i64, hands: &mut dyn Hands) -> Vec<String> {
    let mut said = Vec::new();
    sweep_folder(
        run,
        &format!("its run {} is halted", run.id()),
        now,
        hands,
        &mut said,
    );
    said
}

/// Every round folder of `run`, each ended with the outcome `why` - shut
/// down by [`sweep_round`]. True once nothing of them is left to do.
fn sweep_folder(
    run: &Run,
    why: &str,
    now: i64,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
) -> bool {
    let mut rounds: Vec<(String, u32)> = fs::read_dir(run.dir().join("steps"))
        .map(|d| {
            d.flatten()
                .filter_map(|e| {
                    let name = e.file_name().to_string_lossy().into_owned();
                    let (step, round) = name.rsplit_once('.')?;
                    Some((step.to_string(), round.parse().ok()?))
                })
                .collect()
        })
        .unwrap_or_default();
    rounds.sort();
    let mut settled = true;
    for (step, round) in rounds {
        settled &= sweep_round(run, &step, round, Err(why.to_string()), now, hands, said);
    }
    settled
}

/// When what was started detached into `dir` (a launch, a shutdown) was
/// asked for.
fn asked_at(dir: &Path) -> Option<i64> {
    fs::read_to_string(dir.join(AT))
        .ok()
        .and_then(|t| t.trim().parse().ok())
}

/// Is the launch in `ldir` still running at `now`: started or about to be,
/// with no exit code yet, and no longer ago than a launch can run.
fn launching(ldir: &Path, now: i64) -> bool {
    match asked_at(ldir) {
        Some(since) if now - since <= LAUNCH_WAIT_SECS => {
            matches!(exit_of(ldir, Some(since), now, "launch"), Exit::Running)
        }
        _ => false,
    }
}

/// What a round's end shuts down: a one-time step's agent, or a shared
/// agent's job.
enum Ending {
    Lane(Shutdown),
    Job(JobEnd),
}

impl Ending {
    fn dir(&self) -> &Path {
        match self {
            Ending::Lane(s) => &s.dir,
            Ending::Job(e) => &e.dir,
        }
    }
}

/// Starts shutdown `s`, its `nth` start, in a folder of its own that says
/// when and which; nothing of it is left when it could not be started.
fn shut(s: &Ending, now: i64, nth: u32, hands: &mut dyn Hands) -> Result<(), String> {
    let dir = s.dir();
    let _ = fs::remove_dir_all(dir);
    let started = fs::create_dir_all(dir)
        .and_then(|()| fs::write(dir.join(AT), now.to_string()))
        .and_then(|()| fs::write(dir.join(END_TRIES), nth.to_string()))
        .map_err(|e| format!("cannot write {}: {e}", dir.display()))
        .and_then(|()| match s {
            Ending::Lane(s) => hands.shut_down(s),
            Ending::Job(e) => hands.end_job(e),
        });
    if started.is_err() {
        let _ = fs::remove_dir_all(dir);
    }
    started
}

/// What a round of a shared agent's step launched, as its round folder
/// says once its job has ended for the run.
enum RoundJob {
    /// Not a shared step's round.
    NotShared,
    /// Nothing was launched for it: nothing to shut down.
    Nothing,
    /// Job `seq` of the shared agent `name`.
    Job(String, u32),
    /// Its job's record could not be read now (said): read again later.
    Unread,
}

/// Marks a shared step's round folder with the job its round ended with
/// (none, when nothing was launched).
fn mark_job(dir: &Path, name: &str, seq: Option<u32>) {
    let _ = fs::write(
        dir.join(JOB_MARK),
        format!("{name}\t{}", seq.map_or("-".into(), |n| n.to_string())),
    );
}

/// The job of an ended round of a shared agent's step. One the run left
/// still waiting is cancelled in its product's record now; one launched is
/// written done or ended there, as `outcome` says ([`jobs::finish`]).
#[allow(clippy::too_many_arguments)]
fn ended_job(
    run: &Run,
    dir: &Path,
    step: &str,
    round: u32,
    outcome: Result<(), String>,
    now: i64,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
) -> RoundJob {
    if let Ok(t) = fs::read_to_string(dir.join(JOB_MARK)) {
        let (name, seq) = t.trim().split_once('\t').unwrap_or((t.trim(), "-"));
        return match seq.parse::<u32>() {
            Ok(n) => RoundJob::Job(name.to_string(), n),
            Err(_) => RoundJob::Nothing,
        };
    }
    let Ok(name) = fs::read_to_string(dir.join(SHARED_MARK)) else {
        return RoundJob::NotShared;
    };
    let name = name.trim().to_string();
    let (ws, product) = (run.ws(), run.product().to_string());
    let id = JobId {
        run: run.id().to_string(),
        step: step.to_string(),
        round,
    };
    let unread = |e: String, said: &mut Vec<String>| {
        said.push(format!(
            "{step}: {product}'s record of shared:{name} could not be read ({e}) - read again next time"
        ));
        RoundJob::Unread
    };
    let j = {
        let mut rec = match jobs::open(&ws, &name, &product, now) {
            Ok(r) => r,
            Err(e) => return unread(e, said),
        };
        let j = rec.st.job(&id).cloned();
        if j.as_ref().is_some_and(|j| j.now == Now::Queued) {
            let mut ev = json!({"run": id.run, "step": id.step, "round": id.round});
            ev["why"] =
                format!("its run left {step} (round {round}) before its job was launched").into();
            if let Err(e) = rec.put("cancelled", ev) {
                return unread(e, said);
            }
            said.push(format!(
                "{step}: its job of shared:{name} (round {round}) is cancelled - its run left it before it was launched, and it never is"
            ));
        }
        j
    };
    let seq = match &j {
        Some(j) if j.live() => {
            let ended = outcome.as_ref().map_err(String::as_str).copied();
            match jobs::finish(&ws, &name, &product, &id, ended, hands, now) {
                Ok(more) => said.extend(more.into_iter().map(|l| format!("{step}: {l}"))),
                Err(e) => return unread(e, said),
            }
            j.seq()
        }
        Some(j) => j.seq(),
        None => None,
    };
    mark_job(dir, &name, seq);
    seq.map_or(RoundJob::Nothing, |n| RoundJob::Job(name, n))
}

/// One ended round of a one-time agent step, or of a shared agent's step:
/// its agent's (or job's) shutdown started, when the round was launched,
/// that launch has ended and it has not been done; or how that shutdown
/// ended read, once it has - and started again when it was lost. True when
/// nothing of it is left to do.
fn sweep_round(
    run: &Run,
    step: &str,
    round: u32,
    outcome: Result<(), String>,
    now: i64,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
) -> bool {
    let dir = round_dir(run, step, round);
    let end = dir.join(END);
    if end.join(END_READ).exists() {
        return true;
    }
    let (product, id) = (run.product(), run.id());
    let unit = format!("{}-end", unit(product, id, step, round));
    let (s, ldir, who) = match ended_job(run, &dir, step, round, outcome, now, hands, said) {
        RoundJob::Unread => return false,
        RoundJob::Nothing => return true,
        RoundJob::Job(name, seq) => (
            Ending::Job(JobEnd {
                product: product.to_string(),
                name: name.clone(),
                seq,
                dir: end.clone(),
                unit,
            }),
            jobs::job_dir(&run.ws(), &name, product, seq).join(jobs::LAUNCH),
            format!("shared:{name}'s job {}", jobs::label(&name, seq)),
        ),
        RoundJob::NotShared if !dir.join(LAUNCH).is_dir() => return true,
        RoundJob::NotShared => {
            let lane = lane(id, step, round);
            let agent = format!("{product}-{lane}");
            (
                Ending::Lane(Shutdown {
                    product: product.to_string(),
                    lane,
                    agent: agent.clone(),
                    dir: end.clone(),
                    unit,
                    keep_sandbox: dir.join(KEPT_MARK).exists(),
                }),
                dir.join(LAUNCH),
                format!("its agent {agent}"),
            )
        }
    };
    let not_started =
        |e: String| format!("{step}: {who} could not be shut down ({e}) - tried again next time");
    if !end.is_dir() {
        // `cel agent start` may yet make the agent: a shutdown now would
        // find nothing, and leave what the launch makes after it
        if launching(&ldir, now) {
            return false;
        }
        said.push(match shut(&s, now, 1, hands) {
            Ok(()) => format!("{step}: its round {round} has ended, so {who} is shut down"),
            Err(e) => not_started(e),
        });
        return false;
    }
    let nth = fs::read_to_string(end.join(END_TRIES))
        .ok()
        .and_then(|t| t.trim().parse::<u32>().ok())
        .unwrap_or(1);
    let left = match exit_of(&end, asked_at(&end), now, "shutdown") {
        Exit::Running => return false,
        Exit::Code(0) => None,
        Exit::Code(124 | 137) => Some(format!(
            "its shutdown gave no answer in {}, so it was stopped",
            dur(i64::try_from(SHUTDOWN_SECS).unwrap_or(i64::MAX))
        )),
        Exit::Code(c) => {
            Some(last_line(&end, 1000).unwrap_or_else(|| format!("its shutdown exited {c}")))
        }
        // nothing says what it did: it is safe to run again, so it is
        Exit::Lost(why) if nth < SHUTDOWN_TRIES => {
            said.push(match shut(&s, now, nth + 1, hands) {
                Ok(()) => format!("{step}: {why}, so {who} is shut down again"),
                Err(e) => not_started(e),
            });
            return false;
        }
        Exit::Lost(why) => Some(format!(
            "{why} - at the last of its {SHUTDOWN_TRIES} starts"
        )),
    };
    if let Some(left) = left {
        said.push(format!(
            "{step}: {who} was not shut down completely: {left}"
        ));
        let text = format!(
            "{product} run {id}: {step}'s {} (round {round}) was not shut down completely when its step ended: {left}",
            who.strip_prefix("its ").unwrap_or(&who)
        );
        if let Err(e) = hands.mail(&format!("{product}-orch"), &text) {
            said.push(format!("could not tell {product}-orch: {e}"));
        }
    }
    let _ = fs::write(end.join(END_READ), "");
    true
}

fn eng(ev: Event) -> (String, Event) {
    (ENGINE.to_string(), ev)
}

fn at(
    run: &Run,
    st: &RunState,
    now: i64,
    cards: &mut dyn Cards,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
    ended: &mut Option<StepKey>,
) -> Vec<(String, Event)> {
    let Position::Step(i) = st.at else {
        return Vec::new();
    };
    if st.ended_here() {
        return Vec::new();
    }
    if st.steps[i].status == StepStatus::Running {
        return collect(run, st, i, now, cards, hands, said, ended);
    }
    // a run the owner ended starts nothing: the engine ends it
    if st.stopped.is_some() {
        return Vec::new();
    }
    // a run at a limit starts nothing: the engine parks it there
    if st.limit_before(i).is_some() {
        return Vec::new();
    }
    // a step waiting for its shared agent's job starts once that is up
    if st.steps[i].queued.is_some() {
        return waiting(run, st, i, now, hands, said);
    }
    if hands.out_of_time() {
        said.push(format!(
            "{} starts next tick: this tick's time is spent",
            st.pipeline.steps[i].id
        ));
        return Vec::new();
    }
    start(run, st, i, now, cards, hands, said)
}

/// What step `i` takes, from the steps before it (the nearest first, its
/// latest round's handover) and the run's input; why not, naming the
/// field, when one has not been handed over.
fn takes(st: &RunState, i: usize) -> Result<Map<String, Value>, String> {
    let p = &st.pipeline.steps[i];
    let mut out = Map::new();
    for f in &p.takes {
        let given = st.given(i, &f.name).map(|(v, _)| v);
        match given {
            Some(v) => {
                out.insert(f.name.clone(), v);
            }
            None => {
                let giver = (0..i).rev().find(|&j| {
                    st.pipeline.steps[j]
                        .returns
                        .iter()
                        .any(|r| r.name == f.name)
                });
                let why = match giver {
                    Some(j) => {
                        let g = &st.steps[j];
                        format!(
                            "{} (which returns it) has not handed it over: it {}{}",
                            g.id,
                            g.status.word(),
                            g.reason
                                .as_deref()
                                .map(|r| format!(" ({r})"))
                                .unwrap_or_default()
                        )
                    }
                    None => "the run's input has none".to_string(),
                };
                return Err(format!("{} takes {} ({}), and {why}", p.id, f.name, f.ty));
            }
        }
    }
    Ok(out)
}

/// `'...'`, for the shell.
fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// A value as a command gets it: text as it is, anything else as JSON.
fn plain(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        v => v.to_string(),
    }
}

/// A script's command with each `{field}` it takes filled, quoted, so a
/// handed-over value is one word of the command and never code. One pass
/// over the command, left to right: each `{field}` is replaced once, and
/// what a value holds is never read again - a value with `{other}` in it
/// stays that text. Any other `{` is left as it is.
fn fill(cmd: &str, takes: &Map<String, Value>) -> String {
    let mut out = String::with_capacity(cmd.len());
    let mut rest = cmd;
    while let Some(open) = rest.find('{') {
        out.push_str(&rest[..open]);
        let after = &rest[open + 1..];
        let field = after
            .find('}')
            .map(|close| (&after[..close], close))
            .and_then(|(name, close)| takes.get(name).map(|v| (v, close)));
        match field {
            Some((v, close)) => {
                out.push_str(&quote(&plain(v)));
                rest = &after[close + 1..];
            }
            None => {
                out.push('{');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out
}

/// What the run has left to spend, as a step's cap: its own `budget_usd`
/// when that is less. A step that runs in a sandbox starts only when this
/// is at least [`SPEND_FLOOR_USD`], so a cap is never 0 (which a sandbox
/// reads as none).
fn cap(st: &RunState, p: &Step) -> f64 {
    let left = st.left_usd();
    p.budget_usd.map_or(left, |b| b.min(left)).max(0.0)
}

/// The environment of a script step on this host: `PATH` (cel's own bin,
/// then the system's), `HOME`, `CEL_HANDOVER`, then its pipeline `env`.
/// Nothing else: no variable of the steward's is passed on.
pub fn script_env(p: &Step, dir: &Path) -> Vec<(String, String)> {
    let root = std::env::var("CEL_ROOT").unwrap_or_default();
    let mut env = vec![
        (
            "PATH".to_string(),
            format!("{root}/bin:/usr/local/bin:/usr/bin:/bin"),
        ),
        (
            "HOME".to_string(),
            std::env::var("HOME").unwrap_or_else(|_| "/".into()),
        ),
        (
            "CEL_HANDOVER".to_string(),
            dir.join(OUT).display().to_string(),
        ),
    ];
    env.extend(p.env.iter().cloned());
    env
}

/// The fields a step returns, `name (type)`, for words.
fn returns_said(p: &Step) -> String {
    if p.returns.is_empty() {
        return "none".into();
    }
    p.returns
        .iter()
        .map(|f| format!("{} ({})", f.name, f.ty))
        .collect::<Vec<_>>()
        .join(", ")
}

/// The handover in, written for the step and its agent to read.
fn write_in(
    dir: &Path,
    st: &RunState,
    i: usize,
    round: u32,
    takes: &Map<String, Value>,
) -> Result<(), String> {
    let p = &st.pipeline.steps[i];
    let returns: Map<String, Value> = p
        .returns
        .iter()
        .map(|f| (f.name.clone(), Value::String(f.ty.to_string())))
        .collect();
    let env: Map<String, Value> = p
        .env
        .iter()
        .map(|(k, v)| (k.clone(), Value::String(v.clone())))
        .collect();
    let v = json!({
        "product": st.product, "run": st.id, "step": p.id, "name": p.name, "about": p.about,
        "round": round, "takes": takes, "returns": returns, "env": env,
        "budget_usd": cap(st, p), "max_rounds": p.max_rounds,
        "timeout": st.pipeline.timeout_minutes(i).map(|m| dur(i64::from(m) * 60)),
    });
    fs::create_dir_all(dir).map_err(|e| format!("cannot make {}: {e}", dir.display()))?;
    let tmp = dir.join(format!(".{IN}.tmp"));
    fs::write(&tmp, format!("{v:#}\n"))
        .map_err(|e| format!("cannot write {}: {e}", tmp.display()))?;
    fs::rename(&tmp, dir.join(IN)).map_err(|e| format!("cannot write {}: {e}", dir.display()))
}

/// An agent's task, in words: the step, what it takes, what it returns and
/// how to hand over - with its step key, from where `at` says it is. The
/// key itself is not in it.
fn task(
    st: &RunState,
    i: usize,
    round: u32,
    takes: &Map<String, Value>,
    fp: &str,
    at: &KeyAt,
) -> String {
    let p = &st.pipeline.steps[i];
    let mut t = format!(
        "{} run {}: your step is {}{} (round {round}).",
        st.product,
        st.id,
        p.id,
        p.name
            .as_deref()
            .map(|n| format!(", {n}"))
            .unwrap_or_default()
    );
    if let Some(a) = &p.about {
        t += &format!(" {a}");
    }
    t += &format!(
        "\n\nWhat it takes (JSON): {}\n\nWhat you hand over: {}.",
        Value::Object(takes.clone()),
        returns_said(p)
    );
    if !p.env.is_empty() {
        let env: Vec<String> = p.env.iter().map(|(k, v)| format!("{k}={v}")).collect();
        t += &format!(
            "\nThe environment its commands run with: {}.",
            env.join(" ")
        );
    }
    let example: Map<String, Value> = p
        .returns
        .iter()
        .map(|f| (f.name.clone(), Value::String(format!("<{}>", f.ty))))
        .collect();
    let (key, where_) = match at {
        KeyAt::Sandbox(f) => (format!("$(cat {f})"), format!("in {f}, in your sandbox")),
        KeyAt::Host => (
            format!("$(cel pipeline key {} {} {})", st.product, st.id, p.id),
            format!(
                "printed by cel pipeline key {} {} {}, for you alone",
                st.product, st.id, p.id
            ),
        ),
    };
    t += &format!(
        "\n\nWhen you are done, hand over once, with one message that is a JSON object of exactly those fields, each of its type, its condition key followed by this step's key:\n  cel inbox send {}-orch '{}' --fp \"{fp}:{key}\"\nThe step's key is {where_}: it is yours alone, and goes nowhere but into that condition key. Mail without it is not taken as your handover. A field missing, of the wrong type or not one of them fails the step, the reason naming it.",
        st.product,
        Value::Object(example)
    );
    if let Some(m) = st.pipeline.timeout_minutes(i) {
        t += &format!(
            "\n\nThe step has a timeout of {} from when it started: hand over before it passes, or the step fails and a later handover is not taken.",
            dur(i64::from(m) * 60)
        );
    }
    if matches!(
        p.kind,
        Kind::Agent {
            lifespan: Lifespan::OneTime,
            ..
        }
    ) {
        t += &match &p.runs_on {
            RunsOn::Sandbox { .. } => format!(
                "\n\nYou are made for this step alone: when it ends - handed over, failed or timed out - you are shut down. You have no push and no forge: your work leaves your sandbox only as commits on your run's branch {}, in /cel/work. Commit all of it there before you hand over; the engine brings that branch out and opens its PR.",
                run_branch(&st.id)
            ),
            RunsOn::Host => format!(
                "\n\nYou are made for this step alone: when it ends - handed over, failed or timed out - you are shut down, and the folder you started in goes, with every git worktree in it. So make the worktrees you work in under that folder (git -C <repo> worktree add \"$PWD/<name>\" ...). Commits on a branch stay in the repo; what you leave uncommitted in a worktree is kept there as a commit under refs/cel-step/{}-{}/. Any other file in that folder, in no git worktree, is deleted and kept nowhere. Commit and push what the next step needs before you hand over.",
                st.product,
                lane(&st.id, &p.id, round)
            ),
        };
    }
    t
}

fn start(
    run: &Run,
    st: &RunState,
    i: usize,
    now: i64,
    cards: &mut dyn Cards,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
) -> Vec<(String, Event)> {
    let p = &st.pipeline.steps[i];
    let id = p.id.clone();
    let round = st.steps[i].rounds + 1;
    if !p.when_paths.is_empty() {
        let globs = p.when_paths.join(", ");
        match st.latest_of_type(i, "pr") {
            Some(pr) => match hands.touches(&pr, &p.when_paths) {
                Ok(None) => {
                    let reason = format!("the change ({pr}) touches no path under {globs}");
                    said.push(format!("skipped {id}: {reason}"));
                    return vec![eng(Event::Skipped { step: id, reason })];
                }
                Ok(Some((g, f))) => said.push(format!("{id} runs: the change ({pr}) touches {f} ({g})")),
                Err(e) => said.push(format!(
                    "{id} runs: the paths the change ({pr}) touches could not be read ({e}), so its when paths ({globs}) cannot skip it"
                )),
            },
            None => said.push(format!(
                "{id} runs: no PR has been handed over, so its when paths ({globs}) cannot skip it"
            )),
        }
    }
    let started = eng(Event::Started {
        step: id.clone(),
        image: None,
    });
    let fail = |said: &mut Vec<String>, why: String| {
        said.push(format!(
            "started {id} (round {round}), and it failed: {why}"
        ));
        vec![
            started.clone(),
            eng(Event::Failed {
                step: id.clone(),
                reason: why,
            }),
        ]
    };
    // the run's budget left is the engine's (it parks there); a step's own
    // budget_usd under the floor validate refuses - so this is a backstop
    if p.spends() && cap(st, p) < SPEND_FLOOR_USD {
        return fail(said, format!(
            "it may spend USD {:.2}, less than the USD {SPEND_FLOOR_USD:.2} a step that runs in a sandbox starts with",
            cap(st, p)
        ));
    }
    let takes = match takes(st, i) {
        Ok(t) => t,
        Err(why) => return fail(said, why),
    };
    let dir = round_dir(run, &id, round);
    if let Err(e) = write_in(&dir, st, i, round, &takes) {
        return fail(said, format!("its handover in could not be written: {e}"));
    }
    let product = st.product.clone();
    let fp = handover_key(&product, &st.id, &id, round);
    match &p.kind {
        Kind::Agent {
            lifespan: Lifespan::OneTime,
            profile,
            repo,
            ..
        } => {
            let Some(k) = step_key(st, i, round) else {
                return fail(said, "it is not an agent's step".into());
            };
            let agent = k.agent.clone();
            if agent.len() > AGENT_NAME_MAX {
                return fail(said, format!(
                    "its agent would be named {agent}, longer than the {AGENT_NAME_MAX} characters an agent's name may have: give the step a shorter id"
                ));
            }
            // In this host's Docker it starts from its product's current
            // image of its variant, recorded on its step_started: what its
            // sandbox is made from, and checked against.
            let (image, from) = match &p.runs_on {
                RunsOn::Sandbox {
                    provider,
                    image: variant,
                    ..
                } if from_host_image(provider) => match hands.image(&product, variant) {
                    Ok(Some(img)) => {
                        let from = format!(
                            " from its {variant} image {} ({}), built from {} {}",
                            img.tag,
                            short_digest(&img.digest),
                            img.repo,
                            short_commit(img.commit.as_deref().unwrap_or("unrecorded"))
                        );
                        (Some(img), from)
                    }
                    Ok(None) => (None, format!(
                        " from the general image: {product} has no current {variant} image (cel image build {product} --variant {variant})"
                    )),
                    Err(e) => {
                        return fail(said, format!("its {variant} image could not be read: {e}"))
                    }
                },
                RunsOn::Sandbox { provider, .. } if provider == DAYTONA => {
                    match hands.daytona_image() {
                        Ok(Some(img)) => {
                            let what = if img.api.as_deref() == Some("v2") { "image" } else { "snapshot" };
                            let from = format!(
                                " from Daytona's agent {what} {} ({}), {}",
                                img.tag,
                                short_digest(&img.digest),
                                recipe_read(&img)
                            );
                            (Some(img), from)
                        }
                        Ok(None) => (None, " from Daytona's default agent image: none is registered (cel sandbox image push --provider daytona)".to_string()),
                        Err(e) => {
                            return fail(said, format!("its Daytona agent snapshot could not be read: {e}"))
                        }
                    }
                }
                _ => (None, String::new()),
            };
            let ldir = dir.join(LAUNCH);
            if let Err(e) =
                fs::create_dir_all(&ldir).and_then(|()| fs::write(ldir.join(AT), now.to_string()))
            {
                return fail(
                    said,
                    format!(
                        "its agent {agent} could not be started: cannot make {}: {e}",
                        ldir.display()
                    ),
                );
            }
            let base_ref = k
                .sandbox
                .as_ref()
                .and_then(|_| st.given(i, "base_ref"))
                .and_then(|(v, _)| v.as_str().map(String::from));
            let l = Launch {
                product,
                lane: lane(&st.id, &id, round),
                agent: agent.clone(),
                profile: profile.clone(),
                sandbox: k.sandbox.clone(),
                image: image.clone(),
                size: match &p.runs_on {
                    RunsOn::Sandbox { size, .. } => size.clone(),
                    RunsOn::Host => None,
                },
                dir: ldir.clone(),
                unit: format!("{}-launch", unit(&st.product, &st.id, &id, round)),
                repo: repo.clone(),
                base_ref,
                sandbox_branch: k.sandbox.as_ref().map(|_| run_branch(&st.id)),
            };
            if let Err(e) = hands.launch(&l) {
                // nothing of it was started: there is no agent to shut down
                let _ = fs::remove_dir_all(&ldir);
                return fail(said, format!("its agent {agent} could not be started: {e}"));
            }
            said.push(format!(
                "started {id} (round {round}): its agent {agent} is starting{}{from}",
                k.sandbox
                    .map(|s| format!(" in a {s} sandbox"))
                    .unwrap_or_default()
            ));
            vec![eng(Event::Started {
                step: id.clone(),
                image,
            })]
        }
        Kind::Agent { owner, .. } => {
            let owner = owner.as_deref().unwrap_or("product-agent");
            // A shared agent's step is queued for its job: the box's
            // dispatcher launches it, and the step starts once it is up
            if let Some(name) = shared_owner(Some(owner)) {
                return match queue_job(run, st, i, round, name, &takes, &dir, now, hands) {
                    Ok((ev, line)) => {
                        said.push(line);
                        vec![eng(ev)]
                    }
                    Err(why) => fail(said, why),
                };
            }
            if let LongLivedOwner::RecurringJob(job) = long_lived_owner(owner) {
                return fail(said, format!(
                    "its owner is the recurring job {job}, whose agent runs on its own triggers only: a run's step a recurring job owns does not run yet (factory plan P6 PR 3)"
                ));
            }
            let Some(k) = step_key(st, i, round) else {
                return fail(said, "it is not an agent's step".into());
            };
            let agent = k.agent.clone();
            let key = match new_key() {
                Ok(key) => key,
                Err(e) => return fail(said, e),
            };
            let at = match hands.keep_key(&k, &key) {
                Ok(at) => at,
                Err(e) => {
                    return fail(
                        said,
                        format!("its step key could not be given to {agent}: {e}"),
                    )
                }
            };
            if let Err(e) = hands.mail(&agent, &task(st, i, round, &takes, &fp, &at)) {
                hands.forget_key(&k);
                return fail(
                    said,
                    format!("its task could not be mailed to {agent}: {e}"),
                );
            }
            said.push(format!(
                "started {id} (round {round}): gave {agent} its step key and mailed it its task"
            ));
            vec![started]
        }
        Kind::Script { run: cmd } => {
            let cmd = fill(cmd, &takes);
            let place = match &p.runs_on {
                RunsOn::Host => Place::Host {
                    env: script_env(p, &dir),
                },
                RunsOn::Sandbox { provider, .. } => Place::Sandbox {
                    provider: provider.clone(),
                    max_usd: cap(st, p),
                    git_ref: st.latest_of_type(i, "sha"),
                    env: p.env.clone(),
                    timeout_secs: i64::from(st.pipeline.timeout_minutes(i).unwrap_or(0)) * 60,
                },
            };
            let where_ = match &place {
                Place::Sandbox {
                    provider, max_usd, ..
                } => format!(" in a {provider} sandbox, capped at USD {max_usd:.2}"),
                _ => String::new(),
            };
            let s = Spawn {
                product,
                unit: unit(&st.product, &st.id, &id, round),
                dir,
                cmd,
                place,
            };
            if let Err(e) = hands.spawn(&s) {
                return fail(said, format!("its command could not be started: {e}"));
            }
            said.push(format!(
                "started {id} (round {round}): its command runs{where_}"
            ));
            vec![started]
        }
        Kind::Decision(Decision::Checkpoint { .. }) => {
            let Some(pr) = p
                .takes
                .iter()
                .find(|f| matches!(&f.ty, Ty::Named(n) if n == "pr"))
                .and_then(|f| takes.get(&f.name))
                .and_then(Value::as_str)
            else {
                return fail(said, "it takes no PR, and the checkpoint calls a PR".into());
            };
            let s = Spawn {
                product,
                unit: unit(&st.product, &st.id, &id, round),
                dir,
                // `--`: whatever the PR's name, it is never read as an option
                cmd: format!(
                    "\"$CEL_ROOT/bin/cel\" checkpoint record --json -- {}",
                    quote(pr)
                ),
                place: Place::Cel,
            };
            if let Err(e) = hands.spawn(&s) {
                return fail(said, format!("the checkpoint could not be asked: {e}"));
            }
            said.push(format!(
                "started {id} (round {round}): the checkpoint calls {pr}"
            ));
            vec![started]
        }
        Kind::Decision(Decision::Owner) => {
            said.push(format!(
                "started {id} (round {round}): a decision for the owner"
            ));
            let mut out = vec![started];
            out.extend(owner_card(st, i, &takes, cards, said, None));
            out
        }
    }
}

/// A SHARED AGENT'S STEP IS QUEUED FOR ITS JOB (docs/shared-agents.md "How
/// a job runs"): the agent as the box declares it now, the PR and head it
/// takes, the job queued in its product's record of the agent and its
/// round's folder marked with the agent's name - and `step_queued`, naming
/// the mailbox its job reads (the PR's review alias, or its QA agent's).
/// The box's dispatcher launches it in the product's turn. Why not, when
/// it cannot be queued: the step fails.
#[allow(clippy::too_many_arguments)]
fn queue_job(
    run: &Run,
    st: &RunState,
    i: usize,
    round: u32,
    name: &str,
    takes: &Map<String, Value>,
    dir: &Path,
    now: i64,
    hands: &mut dyn Hands,
) -> Result<(Event, String), String> {
    let p = &st.pipeline.steps[i];
    let d = hands.declared();
    let a = shared::find(&d, name)?;
    let field = |ty: &str| {
        p.takes
            .iter()
            .find(|f| matches!(&f.ty, Ty::Named(n) if n == ty))
            .and_then(|f| takes.get(&f.name))
            .and_then(Value::as_str)
    };
    let (Some(pr), Some(head)) = (field("pr"), field("sha")) else {
        return Err(format!(
            "shared:{name}'s job judges a PR at a head, and {} was handed no pr and sha",
            p.id
        ));
    };
    let key = format!("{pr}@{head}");
    let r = Review::of(&key)
        .ok_or_else(|| format!("{key} is not a PR's head, which shared:{name}'s job judges"))?;
    let inbox = jobs::inbox(a, &r.repo, r.pr);
    fs::write(dir.join(SHARED_MARK), name)
        .map_err(|e| format!("cannot write {}: {e}", dir.display()))?;
    let id = JobId {
        run: st.id.clone(),
        step: p.id.clone(),
        round,
    };
    let mut rec = jobs::open(&run.ws(), name, &st.product, now)?;
    jobs::queue(&mut rec, &id, pr, head, &inbox)?;
    let waiting = rec.st.waiting().count();
    Ok((
        Event::Queued {
            step: p.id.clone(),
            agent: format!("{}{name}", shared::PREFIX),
            inbox: inbox.clone(),
        },
        format!(
            "queued {} (round {round}) for shared:{name}: its job judges {key} as {inbox}, launched by the box's dispatcher in {}'s turn ({} of its job{} waiting)",
            p.id,
            st.product,
            waiting,
            if waiting == 1 { "" } else { "s" }
        ),
    ))
}

/// A STEP WAITING FOR ITS SHARED AGENT'S JOB, as its product's record says:
/// still waiting, or launching, it waits on; once its launch has ended well
/// and its session's runtime runs, that is written `started` in the record
/// and the step starts - its step key given to the job's mailbox and its
/// task mailed there ([`start_job`]). A job cancelled, one that could not
/// be launched, and one whose session is not up fail the step, saying why.
/// While the owner has stopped the agent, a job still queued stays queued,
/// one launched is ended - the step fails, naming the stop - and the
/// product's agent is told, once ([`jobs::tell`]). Queue time is not
/// active time: the step's time counts from its start.
fn waiting(
    run: &Run,
    st: &RunState,
    i: usize,
    now: i64,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
) -> Vec<(String, Event)> {
    let p = &st.pipeline.steps[i];
    let Kind::Agent { owner, .. } = &p.kind else {
        return Vec::new();
    };
    let Some(name) = shared_owner(owner.as_deref()) else {
        return Vec::new();
    };
    let (step, round, product) = (p.id.clone(), st.steps[i].rounds + 1, &st.product);
    let ws = run.ws();
    let id = JobId {
        run: st.id.clone(),
        step: step.clone(),
        round,
    };
    let fail = |said: &mut Vec<String>, why: String| {
        said.push(format!(
            "started {step} (round {round}), and it failed: {why}"
        ));
        vec![
            eng(Event::Started {
                step: step.clone(),
                image: None,
            }),
            eng(Event::Failed {
                step: step.clone(),
                reason: why,
            }),
        ]
    };
    let unwritten = |said: &mut Vec<String>, e: String| {
        said.push(format!(
            "{step}: {product}'s record of shared:{name} could not be read or written ({e}) - tried again next time"
        ));
        Vec::new()
    };
    let mut rec = match jobs::open(&ws, name, product, now) {
        Ok(r) => r,
        Err(e) => return unwritten(said, e),
    };
    let Some(j) = rec.st.job(&id).cloned() else {
        return fail(
            said,
            format!("its job is not in {product}'s record of shared:{name}, so nothing starts it"),
        );
    };
    if let Some(stop) = jobs::stopped(&hands.declared().file, name) {
        said.extend(
            jobs::tell(&mut rec, name, product, &stop, hands)
                .into_iter()
                .map(|l| format!("{step}: {l}")),
        );
        if let Some(seq) = j.seq().filter(|_| j.live()) {
            return fail(
                said,
                format!(
                    "{}; its job's session {} is shut down",
                    stop.said(name),
                    jobs::label(name, seq)
                ),
            );
        }
    }
    let ev = |seq: u32| json!({"run": id.run, "step": id.step, "round": id.round, "key": j.key(), "seq": seq});
    match &j.now {
        Now::Queued => Vec::new(),
        Now::Cancelled(why) => fail(
            said,
            format!("its job of shared:{name} was cancelled: {why}"),
        ),
        Now::Failed { why, .. } => fail(
            said,
            format!("its job of shared:{name} could not be started: {why}"),
        ),
        Now::Done { .. } | Now::Ended { .. } => fail(
            said,
            format!("its job of shared:{name} ended before the step started"),
        ),
        Now::Started { seq, .. } => {
            start_job(st, i, round, name, *seq, &rec.st, &j, &ws, hands, said)
        }
        Now::Launching { seq, at } => {
            let seq = *seq;
            let label = jobs::label(name, seq);
            let ldir = jobs::job_dir(&ws, name, product, seq).join(jobs::LAUNCH);
            let not =
                |why: String| format!("its job's session {label} could not be started: {why}");
            let why = match exit_of(&ldir, asked_at(&ldir).or(Some(*at)), now, "launch") {
                Exit::Running => return Vec::new(),
                Exit::Lost(why) => not(why),
                Exit::Code(124 | 137) => not(format!(
                    "cel agent start reviewer gave no answer in {}, so it was stopped",
                    dur(i64::try_from(LAUNCH_SECS).unwrap_or(i64::MAX))
                )),
                Exit::Code(0) => match hands.job_runtime(name, seq) {
                    Some(rt) => {
                        let mut e = ev(seq);
                        e["pid"] = rt.pid.into();
                        e["pid_start"] = rt.start.into();
                        if let Err(e) = rec.put("started", e) {
                            return unwritten(said, e);
                        }
                        return start_job(st, i, round, name, seq, &rec.st, &j, &ws, hands, said);
                    }
                    None => format!("its job's session {label} was started, but it is not running"),
                },
                Exit::Code(c) => not(format!(
                    "cel agent start reviewer exited {c}{}",
                    last_words(&ldir)
                )),
            };
            let mut e = ev(seq);
            e["why"] = why.clone().into();
            if let Err(e) = rec.put("failed", e) {
                return unwritten(said, e);
            }
            fail(said, why)
        }
    }
}

/// A shared job whose session is up starts its step: the step key given to
/// the job's mailbox, and its task mailed there, from the steward
/// ([`shared_task`]).
#[allow(clippy::too_many_arguments)]
fn start_job(
    st: &RunState,
    i: usize,
    round: u32,
    name: &str,
    seq: u32,
    rec: &jobs::Jobs,
    j: &jobs::Job,
    ws: &Path,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
) -> Vec<(String, Event)> {
    let step = st.pipeline.steps[i].id.clone();
    let label = jobs::label(name, seq);
    let started = eng(Event::Started {
        step: step.clone(),
        image: None,
    });
    let fail = |said: &mut Vec<String>, why: String| {
        said.push(format!(
            "started {step} (round {round}), and it failed: {why}"
        ));
        vec![
            started.clone(),
            eng(Event::Failed {
                step: step.clone(),
                reason: why,
            }),
        ]
    };
    let Some(k) = step_key(st, i, round) else {
        return fail(said, "it names no mailbox for its job".into());
    };
    let takes = match takes(st, i) {
        Ok(t) => t,
        Err(why) => return fail(said, why),
    };
    let key = match new_key() {
        Ok(key) => key,
        Err(e) => return fail(said, e),
    };
    let inbox = k.agent.clone();
    let at = match hands.keep_key(&k, &key) {
        Ok(at) => at,
        Err(e) => {
            return fail(
                said,
                format!("its step key could not be given to its job {label} ({inbox}): {e}"),
            )
        }
    };
    let fp = handover_key(&st.product, &st.id, &step, round);
    let about = shared::find(&hands.declared(), name)
        .ok()
        .and_then(|a| a.about.clone());
    let memory = jobs::memory_file(ws, name, &st.product);
    let text = shared_task(
        st,
        i,
        round,
        &takes,
        &fp,
        &at,
        name,
        about.as_deref(),
        &memory,
        &rec.judged,
        &j.pr,
    );
    if let Err(e) = hands.mail(&inbox, &text) {
        hands.forget_key(&k);
        return fail(
            said,
            format!("its task could not be mailed to its job {label} ({inbox}): {e}"),
        );
    }
    said.push(format!(
        "started {step} (round {round}): its job {label} of shared:{name} is up, reading {inbox} - gave it its step key and mailed it its task"
    ));
    vec![started]
}

/// A shared job's task: the step's own ([`task`]), and what is the
/// product's alone - whose job it is, the agent's `about`, its memory file
/// of the product, and the verdicts its PR was given before, from this
/// product's record only.
#[allow(clippy::too_many_arguments)]
fn shared_task(
    st: &RunState,
    i: usize,
    round: u32,
    takes: &Map<String, Value>,
    fp: &str,
    at: &KeyAt,
    name: &str,
    about: Option<&str>,
    memory: &Path,
    judged: &[jobs::Judged],
    pr: &str,
) -> String {
    let product = &st.product;
    let mut t = task(st, i, round, takes, fp, at);
    t += &format!(
        "\n\nYou are a job of the shared agent shared:{name}, for {product} alone, in a session made for this round and shut down when it ends{}.",
        about.map(|a| format!(" - {}", a.trim_end_matches('.'))).unwrap_or_default()
    );
    t += &format!(
        "\n\nYour memory of {product} is {}: read it first. Keep there only what holds for {product}'s repos beyond any one PR, in your own words - never a PR's diff, title, findings or its author's mail.",
        memory.display()
    );
    let earlier: Vec<String> = judged
        .iter()
        .filter(|v| v.pr == pr)
        .map(|v| {
            format!(
                "- {} at {}{}",
                v.verdict,
                v.head.get(..12).unwrap_or(&v.head),
                if v.note.is_empty() {
                    String::new()
                } else {
                    format!(": {}", v.note)
                }
            )
        })
        .collect();
    t += &if earlier.is_empty() {
        format!("\n\nNo earlier verdict on {pr} is in {product}'s record.")
    } else {
        format!(
            "\n\nEarlier verdicts on {pr}, oldest first:\n{}",
            earlier.join("\n")
        )
    };
    t
}

/// THE OWNER STOPPED SHARED AGENT `name`, whose job a running round of `st`
/// is: his stop as its step fails with it, its product's agent told once
/// ([`jobs::tell`]). None while the agent takes jobs.
fn shared_stop(
    run: &Run,
    st: &RunState,
    name: &str,
    now: i64,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
) -> Option<String> {
    let stop = jobs::stopped(&hands.declared().file, name)?;
    match jobs::open(&run.ws(), name, &st.product, now) {
        Ok(mut rec) => said.extend(jobs::tell(&mut rec, name, &st.product, &stop, hands)),
        Err(e) => said.push(format!(
            "{}'s record of shared:{name} could not be read ({e}): {}-orch is told of its stop next time",
            st.product, st.product
        )),
    }
    Some(stop.said(name))
}

/// Why the running round of shared step `i`, owned by `name`, has no
/// session left: its job's session is gone (the owner closed it, it died,
/// its record went), or its product's record has ended the job. None while
/// it runs, and when that cannot be told.
fn job_gone(
    run: &Run,
    st: &RunState,
    i: usize,
    name: &str,
    hands: &mut dyn Hands,
) -> Option<String> {
    let id = JobId {
        run: st.id.clone(),
        step: st.pipeline.steps[i].id.clone(),
        round: st.steps[i].rounds,
    };
    let j = jobs::read(&run.ws(), name, &st.product)
        .ok()?
        .job(&id)
        .cloned()?;
    match j.now {
        Now::Started {
            seq, pid, start, ..
        } => {
            let label = jobs::label(name, seq);
            let gone = |why: &str| {
                format!("its job's session {label} is gone, and it has not handed over: {why}")
            };
            match hands.job_gone(name, seq, &(pid, start)) {
                // closing one job's terminal ends that job only: the agent
                // goes on taking others
                AgentNow::Stopped(why) => Some(format!(
                    "its session was closed by the owner ({label}: {why}) before it handed over: this job is not started again, and shared:{name} goes on taking other jobs"
                )),
                AgentNow::Died(why) => Some(gone(&why)),
                AgentNow::Absent => Some(gone("no session of it runs")),
                AgentNow::Idle | AgentNow::Working | AgentNow::Unknown(_) => None,
            }
        }
        Now::Ended { why, .. } | Now::Failed { why, .. } => Some(format!(
            "{}'s record of shared:{name} ended its job: {why}",
            st.product
        )),
        _ => None,
    }
}

/// A step's command's unit name, its own on this host.
fn unit(product: &str, run: &str, step: &str, round: u32) -> String {
    format!("cel-step-{product}-{run}-{step}-{round}")
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '-'
            }
        })
        .collect()
}

/// The one line owner decision step `i`'s card asks: the step's own
/// `card.choice`.
pub(crate) fn owner_choice(st: &RunState, i: usize) -> String {
    let p = &st.pipeline.steps[i];
    p.card
        .as_ref()
        .and_then(|c| c.choice.clone())
        .unwrap_or_else(|| format!("What should {} run {} do at {}?", st.product, st.id, p.id))
}

/// Files the card of owner decision step `i` (the step's `card`): a new
/// card event, or nothing when it could not be filed (filed next pass).
fn owner_card(
    st: &RunState,
    i: usize,
    takes: &Map<String, Value>,
    cards: &mut dyn Cards,
    said: &mut Vec<String>,
    note: Option<&str>,
) -> Vec<(String, Event)> {
    let p = &st.pipeline.steps[i];
    let c = p.card.clone().unwrap_or_default();
    let (prod, id, sid) = (&st.product, &st.id, &p.id);
    let given = if takes.is_empty() {
        String::new()
    } else {
        let parts: Vec<String> = takes
            .iter()
            .map(|(k, v)| format!("{k}: {}", plain(v)))
            .collect();
        format!(" It has handed over: {}.", parts.join("; "))
    };
    let card = CardAsk {
        asker: format!("{prod}-orch"),
        title: format!("{prod} run {id}: {}", p.name.as_deref().unwrap_or(sid)),
        happened: format!(
            "{}{prod}'s run {id} is at {sid}, a decision its pipeline leaves to you{}.{given} No step of it runs until you answer.",
            note.map(|w| format!("{w} ")).unwrap_or_default(),
            p.about
                .as_deref()
                .map(|a| format!(" ({})", a.trim_end_matches('.')))
                .unwrap_or_default()
        ),
        choice: owner_choice(st, i),
        options: c.options.clone(),
        if_ignored: c.if_ignored.unwrap_or_else(|| {
            format!("The run waits at {sid}: no step of it runs and it spends nothing until you answer.")
        }),
        group_key: c
            .group_key
            .unwrap_or_else(|| format!("{prod}-run-decisions")),
        recommend: c.recommend,
        urgent: c.urgent,
    };
    match cards.ask(&card) {
        Ok(card) => {
            said.push(format!("filed card {card} for {sid}"));
            vec![eng(Event::Card { card })]
        }
        Err(e) => {
            said.push(format!(
                "{sid}: could not file its card: {e} - filed next time"
            ));
            Vec::new()
        }
    }
}

/// How something started detached - a step's command, an agent's launch or
/// its shutdown - ended, as its folder says.
pub(crate) enum Exit {
    /// Still running (or not yet said so).
    Running,
    /// Ended with this code.
    Code(i32),
    /// It is gone and never said how it ended: why.
    Lost(String),
}

/// How the `what` (a command, a launch, a shutdown) whose pid, output and
/// exit code go into `dir` ended; `started` is when it was started.
pub(crate) fn exit_of(dir: &Path, started: Option<i64>, now: i64, what: &str) -> Exit {
    if let Ok(t) = fs::read_to_string(dir.join("exit")) {
        return match t.trim().parse() {
            Ok(c) => Exit::Code(c),
            Err(_) => Exit::Lost(format!(
                "its {what}'s exit code, \"{}\", is not a number",
                t.trim()
            )),
        };
    }
    match fs::read_to_string(dir.join("pid"))
        .ok()
        .and_then(|t| t.trim().parse::<u32>().ok())
    {
        Some(pid) if Path::new(&format!("/proc/{pid}")).exists() => Exit::Running,
        Some(_) => Exit::Lost(format!(
            "its {what} ended without saying how (the box restarted, or it was killed)"
        )),
        None if started.is_some_and(|s| now - s > START_GRACE_SECS) => Exit::Lost(format!(
            "its {what} never started ({START_GRACE_SECS}s after it was asked for)"
        )),
        None => Exit::Running,
    }
}

/// Why the running round of step `i` is over at `now`: the run the owner
/// ended ([`timed_out`] otherwise). A round of a run the owner ended is
/// stopped as one past its timeout is - all but a sandbox's command, which
/// its sandbox ends ([`timed_out`] alone): stopping it from here would lose
/// what the sandbox spent.
fn overdue(st: &RunState, i: usize, now: i64, grace: i64) -> Option<String> {
    if let Some(s) = &st.stopped {
        return Some(format!("the owner ended the run on card {}", s.card));
    }
    timed_out(st, i, now, grace)
}

/// Why the running round of step `i` is past its timeout at `now` (by
/// `grace` seconds or more): the step, its timeout and where the file sets
/// it, and when the round started. None while it is within it, and for an
/// owner decision, which has none.
fn timed_out(st: &RunState, i: usize, now: i64, grace: i64) -> Option<String> {
    let p = &st.pipeline.steps[i];
    let limit = i64::from(st.pipeline.timeout_minutes(i)?) * 60;
    let started = st.steps[i].started_at.as_deref()?;
    let since = time::parse_iso(started)?;
    if now - since < limit + grace {
        return None;
    }
    Some(format!(
        "{} did not {} within its timeout of {} ({}): it started at {started}, {} ago",
        p.id,
        if matches!(p.kind, Kind::Agent { .. }) {
            "hand over"
        } else {
            "end"
        },
        dur(limit),
        match p.timeout_minutes {
            Some(_) => format!("steps.{}.timeout", p.id),
            None => "the default, as its pipeline sets none".to_string(),
        },
        dur(now - since)
    ))
}

/// How a sandbox script's failure starts when `cel sandbox dispatch` could
/// not run its command to its end (its timeout there, among others).
const NOT_RUN: &str = "its sandbox could not run it";

/// The last line something started detached wrote into `dir` (stderr
/// first), cut at `max` characters.
fn last_line(dir: &Path, max: usize) -> Option<String> {
    ["stderr", "stdout"].iter().find_map(|f| {
        let t = fs::read_to_string(dir.join(f)).ok()?;
        let l = t.lines().rev().find(|l| !l.trim().is_empty())?;
        Some(l.trim().chars().take(max).collect())
    })
}

/// The last line a command wrote (stderr first), cut short, for a reason.
pub(crate) fn last_words(dir: &Path) -> String {
    last_line(dir, 200)
        .map(|l| format!(": {l}"))
        .unwrap_or_default()
}

/// A JSON object, or why the text is not one.
fn object(text: &str, what: &str) -> Result<Map<String, Value>, String> {
    match serde_json::from_str::<Value>(text.trim()) {
        Ok(Value::Object(o)) => Ok(o),
        _ => {
            let shown: String = text.trim().chars().take(80).collect();
            Err(format!(
                "{what} is not a JSON object of its fields (it was \"{shown}\")"
            ))
        }
    }
}

/// Whether a one-time step in a sandbox hands its branch out: it returns a
/// `pr`, which the engine makes by bringing its run's branch out of the
/// sandbox ([`bring_out_step`]).
fn brings_out(p: &Step) -> bool {
    matches!(p.runs_on, RunsOn::Sandbox { .. })
        && p.returns
            .iter()
            .any(|f| matches!(&f.ty, Ty::Named(n) if n == "pr"))
}

/// Brings a sandboxed step's run branch out of its agent's sandbox, for the
/// handover `h` (docs/pipelines.md "Taking a step's handover in"): the
/// handover names that branch or none; the allow-list is the `owned_files`
/// the step takes (what the product's intake declared the change may
/// touch); the PR's title is the task's first line and its body says which
/// run and what the step summarised. `h` gets the PR the engine made as its
/// `pr`, and the commit brought out as its `head` and `branch` where the
/// step returns them. Any refusal fails the step with its reason, and keeps
/// the sandbox with its work ([`KEPT_MARK`]).
fn bring_out_step(
    st: &RunState,
    i: usize,
    dir: &Path,
    k: &StepKey,
    h: &mut Map<String, Value>,
    hands: &mut dyn Hands,
) -> Result<(), String> {
    let p = &st.pipeline.steps[i];
    let Kind::Agent { repo, .. } = &p.kind else {
        return Ok(());
    };
    let branch = run_branch(&st.id);
    let refuse = |why: String| {
        let _ = fs::write(dir.join(KEPT_MARK), "");
        format!("its branch could not be brought out: {why}")
    };
    if let Some(named) = h.get("branch").and_then(Value::as_str) {
        if named != branch {
            return Err(refuse(format!(
                "wrong branch: its handover names {named}, but the run's branch is {branch}"
            )));
        }
    }
    let takes = takes(st, i).map_err(&refuse)?;
    let allow: Vec<String> = takes
        .get("owned_files")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(Value::as_str)
                .map(String::from)
                .collect()
        })
        .unwrap_or_default();
    if allow.is_empty() {
        return Err(refuse(
            "no allow-list: its takes name no owned_files, so the paths its change may touch are not named".into(),
        ));
    }
    let task = takes
        .get("task")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let title: String = task
        .lines()
        .next()
        .unwrap_or_default()
        .trim()
        .chars()
        .take(72)
        .collect();
    let title = if title.is_empty() {
        format!("{} run {}", st.product, st.id)
    } else {
        title
    };
    let body = dir.join(PR_BODY);
    let summary = h.get("summary").and_then(Value::as_str).unwrap_or_default();
    fs::write(
        &body,
        format!(
            "Run {} of {}: step {} (round {}).\n\n{summary}\n",
            st.id, st.product, p.id, k.round
        ),
    )
    .map_err(|e| refuse(format!("its PR's body could not be written: {e}")))?;
    let out = hands
        .bring_out(&BringOut {
            product: st.product.clone(),
            agent: k.agent.clone(),
            repo: repo.clone(),
            branch: branch.clone(),
            base: takes
                .get("base_ref")
                .and_then(Value::as_str)
                .map(String::from),
            title,
            body,
            allow,
        })
        .map_err(refuse)?;
    h.insert("pr".into(), Value::String(out.pr));
    if p.returns.iter().any(|f| f.name == "branch") {
        h.insert("branch".into(), Value::String(branch));
    }
    if p.returns.iter().any(|f| f.name == "head") {
        h.insert("head".into(), Value::String(out.head));
    }
    Ok(())
}

/// The step's end, from what it handed over: returned when that is every
/// field it declares, each of its type, and no other; failed otherwise,
/// the reason naming each field that is missing or wrong.
fn end(st: &RunState, i: usize, handover: Result<Map<String, Value>, String>) -> Event {
    let p = &st.pipeline.steps[i];
    let step = p.id.clone();
    match handover {
        Err(reason) => Event::Failed { step, reason },
        Ok(h) => {
            let bad = fields_problems(&p.id, "returns", &p.returns, &h);
            if bad.is_empty() {
                Event::Returned { step, handover: h }
            } else {
                Event::Failed {
                    step,
                    reason: format!("its handover does not fit: {}", bad.join("; ")),
                }
            }
        }
    }
}

fn ended_said(ev: &Event) -> String {
    match ev {
        Event::Returned { step, .. } => format!("{step} returned its fields"),
        Event::Failed { step, reason } => format!("{step} failed: {reason}"),
        Event::Verdict {
            step,
            verdict,
            head,
            ..
        } => format!(
            "{step}'s verdict, {verdict}{}, is in the run's record",
            head.as_deref()
                .map(|h| format!(" at {}", h.chars().take(12).collect::<String>()))
                .unwrap_or_default()
        ),
        _ => String::new(),
    }
}

/// A STEP THAT JUDGES - a review's verdict, QA's outcome
/// ([`Step::judgement`]) - writes that verdict into the run's record with
/// its return, through the handover its agent sent with its step key: a
/// `verdict` on the step, by its agent (or the steward, for a command), at
/// the head it judged - the commit it returns when it returns one, else
/// the one it was handed - with its `scope_drift` when it returns one. The
/// record takes a verdict only at the run's current head
/// ([`RunState::head_at`]): one at another head fails the step, the reason
/// saying so, and nothing of its handover is taken. Any other end is as it
/// was. `before` are the events written ahead of it (its cost).
fn with_verdict(
    st: &RunState,
    i: usize,
    before: &[(String, Event)],
    ended: Event,
) -> Vec<(String, Event)> {
    let p = &st.pipeline.steps[i];
    let (Event::Returned { handover, .. }, Some((f, _))) = (&ended, p.judgement()) else {
        return vec![eng(ended)];
    };
    let word = |name: &str| handover.get(name).and_then(Value::as_str).map(String::from);
    let head = p
        .returns
        .iter()
        .find(|r| matches!(&r.ty, Ty::Named(n) if n == "sha"))
        .and_then(|r| word(&r.name))
        .or_else(|| st.head_at(i));
    let verdict = Event::Verdict {
        step: p.id.clone(),
        verdict: word(&f.name).unwrap_or_default(),
        head,
        note: None,
        scope_drift: word(SCOPE_DRIFT),
    };
    let by = st.step_agent(i).unwrap_or_else(|| ENGINE.to_string());
    let out = vec![eng(ended), (by, verdict)];
    let all: Vec<(String, Event)> = before.iter().cloned().chain(out.iter().cloned()).collect();
    match st.fits_after(&all) {
        Ok(()) => out,
        Err(why) => vec![eng(Event::Failed {
            step: p.id.clone(),
            reason: format!("its verdict cannot be recorded: {why}"),
        })],
    }
}

/// A sandbox's spend, as the step's cost: none when it spent nothing. Err
/// when it cannot be read (said): the step then stays running, and ends
/// next tick, once it is - it never ends without its cost.
fn spent_cost(
    hands: &mut dyn Hands,
    step: &str,
    s: Spent,
    said: &mut Vec<String>,
) -> Result<Option<(String, Event)>, ()> {
    let (what, r) = match &s {
        Spent::Owner(o) => (format!("the sandbox of {o}"), hands.spent(&s)),
        Spent::Id(id) => (format!("sandbox {id}"), hands.spent(&s)),
    };
    match r {
        Ok(usd) if usd > 0.0 => Ok(Some(eng(Event::Cost {
            step: Some(step.to_string()),
            usd,
            note: Some(format!("what {what} spent")),
        }))),
        Ok(_) => Ok(None),
        Err(e) => {
            said.push(format!(
                "{step} has ended, but what {what} spent could not be read ({e}): it ends once that is read, tried again next tick"
            ));
            Err(())
        }
    }
}

/// The file in a round's folder listing the mail ids already said to be
/// ignored, one per line, so each is said once.
const IGNORED: &str = "ignored";

/// What the mailbox holds of an agent step's handover.
enum Handed {
    /// Its agent's handover.
    Mail(String),
    /// None yet.
    NotYet,
    /// The mailbox (or its key) could not be read, said: read again next
    /// time, and nothing is made of its absence meanwhile.
    Unread,
    /// None can ever be taken: why. The step fails.
    Never(String),
}

/// An agent step's handover: the first mail to `<product>-orch` whose
/// condition key is the step's followed by its step key, and that is from
/// its agent. Every other mail with the step's condition key is ignored -
/// said once, by id, never with what its key was.
fn keyed_handover(
    dir: &Path,
    k: &StepKey,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
) -> Handed {
    let id = &k.step;
    let key = match hands.kept_key(k) {
        Ok(Some(key)) => key,
        Ok(None) => {
            return Handed::Never(
                "its step key is not kept on this host any more, so no mail can be taken as its agent's handover"
                    .into(),
            )
        }
        Err(e) => {
            said.push(format!(
                "{id}: its step key could not be read ({e}) - read again next time"
            ));
            return Handed::Unread;
        }
    };
    let base = handover_key(&k.product, &k.run, &k.step, k.round);
    let mails = match hands.handovers(&base, &format!("{}-orch", k.product)) {
        Ok(m) => m,
        Err(e) => {
            said.push(format!(
                "{id}: its handover could not be read ({e}) - read again next time"
            ));
            return Handed::Unread;
        }
    };
    let seen = fs::read_to_string(dir.join(IGNORED)).unwrap_or_default();
    let mut seen: Vec<String> = seen.lines().map(String::from).collect();
    let mut found = None;
    // the step's condition key alone, or with something after a `:` (not
    // round 1's key matching round 10's)
    for m in mails.into_iter().filter(|m| {
        m.fp.strip_prefix(&base)
            .is_some_and(|r| r.is_empty() || r.starts_with(':'))
    }) {
        let keyed =
            m.fp.strip_prefix(&base).and_then(|r| r.strip_prefix(':')) == Some(key.as_str());
        if keyed && m.from == k.agent {
            found = Some(m.message);
            break;
        }
        if seen.contains(&m.id) {
            continue;
        }
        said.push(if keyed {
            format!(
                "{id}: ignored mail {} from {}: it carries the step's key, but its agent is {}",
                m.id, m.from, k.agent
            )
        } else {
            format!(
                "{id}: ignored mail {} from {}: its condition key does not carry the step's key, so it is not its agent's handover",
                m.id, m.from
            )
        });
        seen.push(m.id);
        let _ = fs::write(dir.join(IGNORED), seen.join("\n") + "\n");
    }
    found.map_or(Handed::NotYet, Handed::Mail)
}

/// What became of a one-time agent's launch.
enum Launched {
    /// Still starting.
    Starting,
    /// It is up, and has now been given its step key and mailed its task:
    /// what to say of it.
    Tasked(String),
    /// It is not up, or could not be given its task: why. The step fails.
    Failed(String),
}

/// A one-time agent's launch, read from its folder: once `cel agent start`
/// has ended well the agent is given its step key and mailed its task -
/// once, marked in its round's folder - and one that ended badly, was
/// stopped at [`LAUNCH_SECS`] or is gone fails the step, with its reason.
fn launched(
    st: &RunState,
    i: usize,
    round: u32,
    dir: &Path,
    k: &StepKey,
    now: i64,
    hands: &mut dyn Hands,
) -> Launched {
    let agent = &k.agent;
    let ldir = dir.join(LAUNCH);
    let since = st.steps[i].started_at.as_deref().and_then(time::parse_iso);
    let not =
        |why: String| Launched::Failed(format!("its agent {agent} could not be started: {why}"));
    match exit_of(&ldir, since, now, "launch") {
        Exit::Running => return Launched::Starting,
        Exit::Lost(why) => return not(why),
        Exit::Code(0) => {}
        Exit::Code(124 | 137) => {
            return not(format!(
                "cel agent start gave no answer in {}, so it was stopped",
                dur(i64::try_from(LAUNCH_SECS).unwrap_or(i64::MAX))
            ))
        }
        Exit::Code(c) => return not(format!("cel agent start exited {c}{}", last_words(&ldir))),
    }
    let but = |why: String| Launched::Failed(format!("its agent {agent} was started, but {why}"));
    let takes = match takes(st, i) {
        Ok(t) => t,
        Err(why) => return Launched::Failed(why),
    };
    let key = match new_key() {
        Ok(key) => key,
        Err(e) => return Launched::Failed(e),
    };
    let at = match hands.keep_key(k, &key) {
        Ok(at) => at,
        Err(e) => return but(format!("its step key could not be given to it: {e}")),
    };
    let fp = handover_key(&st.product, &st.id, &k.step, round);
    if let Err(e) = hands.mail(agent, &task(st, i, round, &takes, &fp, &at)) {
        hands.forget_key(k);
        return but(format!("its task could not be mailed to it: {e}"));
    }
    if let Err(e) = fs::write(dir.join(TASKED), "") {
        hands.forget_key(k);
        return but(format!("that could not be noted in {}: {e}", dir.display()));
    }
    Launched::Tasked(format!(
        "{}: its agent {agent} is up{}, given its step key and mailed its task{}",
        k.step,
        k.sandbox
            .as_ref()
            .map(|s| format!(" in a {s} sandbox"))
            .unwrap_or_default(),
        launch_secs(&ldir)
            .map(|s| format!(" (it started in {s:.1}s)"))
            .unwrap_or_default()
    ))
}

/// HOW LONG A ONE-TIME AGENT TOOK TO START (docs/agent-images.md "How long
/// a step takes to start"): its launch's wrapper wrote its pid as it began
/// and its exit code once `cel agent start` had made its sandbox, put the
/// checkout in and started its runtime - the seconds between the two, by
/// the files' own times. None when either is missing.
fn launch_secs(ldir: &Path) -> Option<f64> {
    let at = |f: &str| fs::metadata(ldir.join(f)).and_then(|m| m.modified()).ok();
    at("exit")?
        .duration_since(at("pid")?)
        .ok()
        .map(|d| d.as_secs_f64())
}

/// An image's digest as it is said: its first 12 hex digits.
fn short_digest(d: &str) -> &str {
    let h = d.strip_prefix("sha256:").unwrap_or(d);
    h.get(..12).unwrap_or(h)
}

/// A commit as it is said: its first 12 hex digits.
fn short_commit(c: &str) -> &str {
    c.get(..12).unwrap_or(c)
}

/// What a Daytona step's image says of its recipe: the commit it was read at,
/// and which of the commit and setup hash are not recorded (an image made
/// before cel recorded them).
fn recipe_read(img: &StepImage) -> String {
    match (img.commit.as_deref(), img.setup_sha256.is_some()) {
        (Some(c), true) => format!("its recipe read at {} {}", img.repo, short_commit(c)),
        (Some(c), false) => format!(
            "its recipe read at {} {}, its setup not recorded",
            img.repo,
            short_commit(c)
        ),
        (None, true) => "its recipe's commit not recorded".into(),
        (None, false) => "its recipe's commit and setup not recorded".into(),
    }
}

/// A running step: taken in when it has ended.
#[allow(clippy::too_many_arguments)]
fn collect(
    run: &Run,
    st: &RunState,
    i: usize,
    now: i64,
    cards: &mut dyn Cards,
    hands: &mut dyn Hands,
    said: &mut Vec<String>,
    ended_key: &mut Option<StepKey>,
) -> Vec<(String, Event)> {
    let p = &st.pipeline.steps[i];
    let id = p.id.clone();
    let round = st.steps[i].rounds;
    let dir = round_dir(run, &id, round);
    let mut out = Vec::new();
    let ended = match &p.kind {
        Kind::Agent {
            lifespan, owner, ..
        } => {
            let Some(k) = step_key(st, i, round) else {
                return Vec::new();
            };
            let one_time = *lifespan == Lifespan::OneTime;
            let shared = shared_owner(owner.as_deref());
            let agent = k.agent.clone();
            // a one-time agent is mailed its task once its launch has ended
            let tasked = !one_time || dir.join(TASKED).exists();
            let handed = if tasked {
                match keyed_handover(&dir, &k, hands, said) {
                    Handed::Mail(t) => Ok(Some(t)),
                    Handed::NotYet => Ok(None),
                    Handed::Unread => return Vec::new(),
                    Handed::Never(why) => Err(why),
                }
            } else {
                match launched(st, i, round, &dir, &k, now, hands) {
                    Launched::Starting => Ok(None),
                    Launched::Tasked(line) => {
                        said.push(line);
                        return Vec::new();
                    }
                    Launched::Failed(why) => Err(why),
                }
            };
            // nothing handed over: it goes on, unless its timeout has
            // passed or - a one-time agent once up, a shared job - it is
            // gone, or the owner stopped its shared agent
            let text = match handed {
                Ok(Some(t)) => Ok(t),
                Err(why) => Err(why),
                Ok(None) => match overdue(st, i, now, 0) {
                    Some(why) if one_time => {
                        Err(format!("{why}; its agent {agent} is shut down"))
                    }
                    Some(why) if shared.is_some() => Err(format!(
                        "{why}; its job's session, which reads {agent}, is shut down"
                    )),
                    Some(why) => Err(format!(
                        "{why}; its agent {agent} is long-lived and is left running, and a handover it sends now is not taken"
                    )),
                    None if one_time && tasked => match hands.gone(&k) {
                        Some(why) => Err(format!(
                            "its agent {agent} is gone, and it has not handed over: {why}"
                        )),
                        None => return Vec::new(),
                    },
                    None => match shared {
                        Some(name) => match shared_stop(run, st, name, now, hands, said) {
                            Some(why) => Err(format!(
                                "{why}; its job's session, which reads {agent}, is shut down"
                            )),
                            None => match job_gone(run, st, i, name, hands) {
                                Some(why) => Err(why),
                                None => return Vec::new(),
                            },
                        },
                        None => return Vec::new(),
                    },
                },
            };
            let mut handed = text.and_then(|t| object(&t, &format!("{agent}'s handover")));
            // A sandboxed step that returns a PR hands its run's branch out of
            // its sandbox first: the PR it returns is the one that brings it out.
            if one_time && brings_out(p) {
                if let Ok(h) = handed.as_mut() {
                    if hands.out_of_time() {
                        return Vec::new();
                    }
                    if let Err(why) = bring_out_step(st, i, &dir, &k, h, hands) {
                        handed = Err(why);
                    }
                }
            }
            if one_time && p.spends() {
                match spent_cost(hands, &id, Spent::Owner(agent.clone()), said) {
                    Ok(c) => out.extend(c),
                    Err(()) => return Vec::new(),
                }
            }
            *ended_key = Some(k);
            end(st, i, handed)
        }
        Kind::Script { .. } | Kind::Decision(Decision::Checkpoint { .. }) => {
            let since = st.steps[i].started_at.as_deref().and_then(time::parse_iso);
            let in_sandbox = matches!(p.kind, Kind::Script { .. }) && p.spends();
            let code = match exit_of(&dir, since, now, "command") {
                Exit::Running => {
                    // a sandbox stops its own command at the timeout, and
                    // then says what it spent: it has until the grace to -
                    // a run the owner ended too, so its spend is kept
                    let why = if in_sandbox {
                        timed_out(st, i, now, SANDBOX_GRACE_SECS)
                    } else {
                        overdue(st, i, now, 0)
                    };
                    let Some(why) = why else {
                        return Vec::new();
                    };
                    let stopped = match hands.stop(&unit(&st.product, &st.id, &id, round), &dir) {
                        Ok(()) if in_sandbox => {
                            "its command was stopped, and what its sandbox spent could not be read"
                                .to_string()
                        }
                        Ok(()) => "its command was stopped".to_string(),
                        Err(e) => format!("its command could not be stopped ({e})"),
                    };
                    let ev = eng(Event::Failed {
                        step: id.clone(),
                        reason: format!("{why}; {stopped}"),
                    });
                    said.push(ended_said(&ev.1));
                    return vec![ev];
                }
                Exit::Lost(why) => {
                    let ev = eng(Event::Failed {
                        step: id.clone(),
                        reason: why,
                    });
                    said.push(ended_said(&ev.1));
                    return vec![ev];
                }
                Exit::Code(c) => c,
            };
            match &p.kind {
                Kind::Decision(_) => end(st, i, checkpoint_call(&dir, code)),
                _ => match &p.runs_on {
                    RunsOn::Host => end(st, i, script_out(&dir, code)),
                    RunsOn::Sandbox { .. } => {
                        let (h, sbx) = dispatched(&dir);
                        if let Some(sbx) = sbx {
                            match spent_cost(hands, &id, Spent::Id(sbx), said) {
                                Ok(c) => out.extend(c),
                                Err(()) => return Vec::new(),
                            }
                        }
                        // its sandbox stopped it at its timeout
                        let h = match (h, overdue(st, i, now, 0)) {
                            (Err(e), Some(why)) if e.starts_with(NOT_RUN) => {
                                Err(format!("{why}; {e}"))
                            }
                            (h, _) => h,
                        };
                        end(st, i, h)
                    }
                },
            }
        }
        Kind::Decision(Decision::Owner) => return owner_answer(st, i, cards, said),
    };
    let ended = with_verdict(st, i, &out, ended);
    said.extend(ended.iter().map(|(_, ev)| ended_said(ev)));
    out.extend(ended);
    out
}

/// A host script's handover: what it wrote to `$CEL_HANDOVER`, when its
/// command exited 0. None written is no fields: all a step that returns
/// none hands over, and each field missing for one that returns some.
fn script_out(dir: &Path, code: i32) -> Result<Map<String, Value>, String> {
    if code != 0 {
        return Err(format!("its command exited {code}{}", last_words(dir)));
    }
    match fs::read_to_string(dir.join(OUT)) {
        Ok(t) => object(&t, "what its command wrote to $CEL_HANDOVER"),
        Err(_) => Ok(Map::new()),
    }
}

/// A sandbox script's handover, from `cel sandbox dispatch`'s answer: the
/// command's exit and the file it wrote, brought back; and the sandbox's
/// id, for its spend.
fn dispatched(dir: &Path) -> (Result<Map<String, Value>, String>, Option<String>) {
    let out = fs::read_to_string(dir.join("stdout")).unwrap_or_default();
    let Some(v) = out
        .lines()
        .rev()
        .find_map(|l| serde_json::from_str::<Value>(l).ok())
        .filter(Value::is_object)
    else {
        return (
            Err(format!(
                "cel sandbox dispatch gave no answer{}",
                last_words(dir)
            )),
            None,
        );
    };
    let sbx = v.get("id").and_then(Value::as_str).map(String::from);
    if let Some(e) = v.get("error").and_then(Value::as_str) {
        return (Err(format!("{NOT_RUN}: {e}")), sbx);
    }
    let code = v.get("exit").and_then(Value::as_i64).unwrap_or(-1);
    if code != 0 {
        let last = v
            .get("stderr")
            .and_then(Value::as_str)
            .and_then(|s| s.lines().rev().find(|l| !l.trim().is_empty()))
            .map(|l| format!(": {}", l.trim().chars().take(200).collect::<String>()))
            .unwrap_or_default();
        return (
            Err(format!("its command exited {code} in its sandbox{last}")),
            sbx,
        );
    }
    let file = v
        .get("files")
        .and_then(Value::as_array)
        .and_then(|a| a.first())
        .and_then(|f| f.get("file"))
        .and_then(Value::as_str);
    let h = match file {
        Some(f) => fs::read_to_string(f)
            .map_err(|e| format!("its handover file {f} could not be read: {e}"))
            .and_then(|t| object(&t, "what its command wrote to $CEL_HANDOVER")),
        None => Ok(Map::new()),
    };
    (h, sbx)
}

/// The checkpoint's call, from `cel checkpoint record --json`: `call`,
/// `score` and `reasons` (its floors, process signals and points, in
/// words).
fn checkpoint_call(dir: &Path, code: i32) -> Result<Map<String, Value>, String> {
    if code != 0 {
        return Err(format!(
            "the checkpoint made no call: it exited {code}{}",
            last_words(dir)
        ));
    }
    let out = fs::read_to_string(dir.join("stdout")).unwrap_or_default();
    let Some(r) = out
        .lines()
        .rev()
        .find_map(|l| serde_json::from_str::<Value>(l).ok())
        .filter(Value::is_object)
    else {
        return Err(format!(
            "the checkpoint's answer is not its call{}",
            last_words(dir)
        ));
    };
    let list = |k: &str| {
        r.get(k)
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default()
    };
    let s = |v: &Value, k: &str| v.get(k).map(plain).unwrap_or_default();
    let mut reasons: Vec<Value> = Vec::new();
    for f in list("floors") {
        reasons.push(
            format!(
                "floor {} {} - {}",
                s(&f, "floor"),
                s(&f, "case"),
                s(&f, "title")
            )
            .into(),
        );
    }
    for x in list("process") {
        reasons.push(format!("{} - {}", s(&x, "signal"), s(&x, "detail")).into());
    }
    for x in list("points") {
        reasons.push(
            format!(
                "+{} {} - {}",
                s(&x, "points"),
                s(&x, "signal"),
                s(&x, "detail")
            )
            .into(),
        );
    }
    let mut h = Map::new();
    h.insert("call".into(), r.get("call").cloned().unwrap_or(Value::Null));
    h.insert(
        "score".into(),
        r.get("score").cloned().unwrap_or(Value::Null),
    );
    h.insert("reasons".into(), Value::Array(reasons));
    Ok(h)
}

/// An owner decision step while it runs: its card read, and a person's
/// answer - one of its options - written as what it returns, by the owner.
fn owner_answer(
    st: &RunState,
    i: usize,
    cards: &mut dyn Cards,
    said: &mut Vec<String>,
) -> Vec<(String, Event)> {
    let p = &st.pipeline.steps[i];
    let refile = |cards: &mut dyn Cards, said: &mut Vec<String>, note: Option<&str>| {
        let takes = takes(st, i).unwrap_or_default();
        owner_card(st, i, &takes, cards, said, note)
    };
    let Some(card) = st.card.clone() else {
        return refile(cards, said, None);
    };
    let answer = match cards.answer(&card) {
        Ok(a) => heard(a),
        Err(e) => {
            said.push(format!(
                "could not read card {card}: {e} - read again next time"
            ));
            return Vec::new();
        }
    };
    let options: Vec<&str> = p
        .card
        .as_ref()
        .map(|c| c.options.iter().map(|(n, _)| n.as_str()).collect())
        .unwrap_or_default();
    match answer {
        Heard::Open => Vec::new(),
        Heard::NotAPerson(via) => refile(cards, said, Some(&not_a_person(&card, &via))),
        Heard::Chose(a, _) => match options.iter().find(|n| is(&a, n)) {
            Some(name) => {
                let mut h = Map::new();
                h.insert("answer".into(), Value::String((*name).to_string()));
                said.push(format!(
                    "the owner answered card {card} \"{name}\": {} returned it",
                    p.id
                ));
                vec![(
                    "owner".to_string(),
                    Event::Returned {
                        step: p.id.clone(),
                        handover: h,
                    },
                )]
            }
            None => refile(
                cards,
                said,
                Some(&format!(
                    "Your answer on card {card}, \"{a}\", is not one of its options ({}).",
                    options.join(", ")
                )),
            ),
        },
        Heard::Closed(w) => refile(
            cards,
            said,
            Some(&format!("Card {card} was closed with no answer ({w}).")),
        ),
    }
}
