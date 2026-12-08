//! `cel steward`: one proactive tick over everything the plane supervises
//! (docs/background-services.md). Run by `cel-steward.timer`'s one-shot
//! service, unchanged: the timer runs `bin/cel steward`, which hands it here.
//!
//! THE TICK RUNNER. The steps run in [`STEPS`] order - the bash tick's order -
//! each either native or a bash function from lib/steward.sh reached through
//! the tick's bridge shell (cel-proc's bridge: one bash for the tick, with
//! lib/common.sh and lib/steward.sh sourced once, so the steps share the
//! shell state they shared in the bash tick - the YAML memo yaml_warm fills,
//! the one PR listing per repo the review and solo sweeps share, the held
//! decisions). Each step is timed and says so on stderr, which the journal
//! keeps under the timer: `steward step <name> <ms>ms`; a stamp-gated step
//! inside its interval says `steward step <name> skipped (runs every Ns)`.
//!
//! A FAILING STEP ENDS THE TICK, as it did: the bash tick ran under bin/cel's
//! `set -e`, so a step that returned non-zero (or hit an unguarded failure
//! inside) ended it there, with that status, and no later step ran. A bridged
//! step still runs under that errexit; its line now says
//! `steward step <name> <ms>ms failed (exit N)` before the tick ends with N.
//!
//! THE NATIVE STEPS (src/steps/) are the bash step functions they replaced,
//! decision for decision and message for message. Where a step depends on a
//! rule other bash still holds (the registry and workspace YAML, the forge's
//! PR listing, roster and quota helpers) it asks that bash function through
//! the bridge rather than keep a second copy of the rule; mail goes through
//! the Rust inbox in-process (src/say.rs) and the steward's state file is
//! edited under the bash edits' own lock (src/state.rs).
//!
//! `--no-gc` skips the gc and box steps; `--install [--interval MIN]
//! [--remove]` runs lib/steward.sh's _steward_install through the bridge;
//! `--step <name>` runs that one step now, ungated and unstamped, under the
//! tick's claim (after the roster and PR-listing loads it reads), to run or
//! time it by hand.

pub mod claim;
mod forge;
mod say;
mod state;
mod steps;

use cel_format::json::{self, Value};
use cel_proc::bridge::{Bridge, Error as BridgeError};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::Instant;

/// When a step runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Gate {
    Always,
    /// Only without --no-gc.
    Gc,
    /// `_STEWARD_WINDOW=<secs> _steward_due <key>` says it is due.
    Due(&'static str, &'static str),
    /// `_steward_every_due` (lib/steward.sh): at most every
    /// CEL_STEWARD_HYGIENE_SECS - or every <env var> seconds (default) when
    /// one is named.
    Every(Option<(&'static str, &'static str)>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// A lib/steward.sh function, through the bridge, with the tick's agent
    /// roster as its argument when `agents` is set.
    Bridge {
        f: &'static str,
        agents: bool,
        env: &'static [(&'static str, &'static str)],
    },
    Native(Native),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Native {
    /// Under memory pressure the reap window collapses to 2h (no step line).
    ReapWindow,
    Gc,
    AgentList,
    DeadAgents,
    HeldPrsLoad,
    BlockedAgents,
    PageFeedback,
    ReviewSweep,
    MailSweep,
    ReadyTickets,
    CiRunners,
    Quota,
    InboxHooks,
    UnledgeredReport,
    RexGeneration,
    RexUpgrade,
    RexAgentsDown,
    OrchPool,
    Orchestrators,
    StaleOrchestrators,
    MemRestart,
    Memory,
    Orphans,
    Services,
    SuiteLock,
    Servers,
    OrphanServers,
    ServeSweep,
    PreviewSweep,
    BuildDaemons,
    YamlWarm,
    Box,
    Sample,
    ClearDeadPanes,
    RootUnread,
    AfkSweep,
    UpdateCheck,
    Subscriptions,
    UsagePace,
    SessionsNoteRoster,
    FleetCacheWarm,
}

#[derive(Clone, Copy, Debug)]
pub struct Step {
    pub name: &'static str,
    pub kind: Kind,
    pub gate: Gate,
}

/// The environment the review and solo sweeps run under: the tick's one PR
/// listing per repo and one read of the held decisions are reused.
pub(crate) const REUSE: &[(&str, &str)] =
    &[("_SOLO_OWNED_REUSE", "1"), ("_STEWARD_HELD_REUSE", "1")];

/// The libraries the bridge shell sources: lib/steward.sh, and what the
/// native steps ask that it sourced only inside the bash steps they replaced.
pub const LIBS: &[&str] = &[
    "steward", "solo", "decide", "quota", "profiles", "version", "preview", "afk",
];

const fn b(name: &'static str, f: &'static str) -> Step {
    Step {
        name,
        kind: Kind::Bridge {
            f,
            agents: false,
            env: &[],
        },
        gate: Gate::Always,
    }
}
const fn n(name: &'static str, x: Native) -> Step {
    Step {
        name,
        kind: Kind::Native(x),
        gate: Gate::Always,
    }
}
const fn gated(s: Step, gate: Gate) -> Step {
    Step { gate, ..s }
}

/// The tick, in order.
pub const STEPS: &[Step] = &[
    n("yaml_warm", Native::YamlWarm),
    // FIRST: a Rex server that restarted took its agents with it, and every
    // sweep below would read their absence as the truth. Then, at most every
    // 30 minutes, the managed rex upgrade (skipped while any Rex agent is busy).
    n("rex_generation", Native::RexGeneration),
    gated(
        n("rex_upgrade", Native::RexUpgrade),
        Gate::Due("1800", "rex-upgrade"),
    ),
    // Then what neither brought back, and any agent running twice.
    n("rex_agents_down", Native::RexAgentsDown),
    b("lane_duplicates", "_steward_lane_duplicates"),
    n("reap_window", Native::ReapWindow),
    gated(n("gc", Native::Gc), Gate::Gc),
    gated(n("box", Native::Box), Gate::Gc),
    n("agent_list", Native::AgentList),
    // Who was on that roster last tick and is not now: a product's agent or
    // core that died is said to root once, and an `orchestrator: auto`
    // product's is restarted in its saved session, at most once an hour
    // (steps/dead.rs).
    n("dead_agents", Native::DeadAgents),
    n("sample", Native::Sample),
    // one listing of our open PRs per repo for the whole tick: the review
    // sweep reads it first, the solo sweep reuses it; and one read of the open
    // owner decisions, whose linked PRs no sweep nudges
    n("held_prs_load", Native::HeldPrsLoad),
    n("review_sweep", Native::ReviewSweep),
    Step {
        name: "solo_sweep",
        kind: Kind::Bridge {
            f: "_steward_solo_sweep",
            agents: true,
            env: REUSE,
        },
        gate: Gate::Always,
    },
    // feature teams: reservations nobody confirmed, verdicts a newer candidate
    // outdated - the lead is told; nothing is retired
    b("team_sweep", "_steward_team_sweep"),
    // An item naming a pane that no longer exists cannot be acted on by anyone.
    n("clear_dead_panes", Native::ClearDeadPanes),
    // And the mailbox itself: unread escalations with nobody alive to read them.
    n("root_unread", Native::RootUnread),
    n("afk_sweep", Native::AfkSweep),
    // blocked agents are the human's queue - named every tick, no dedup
    n("blocked_agents", Native::BlockedAgents),
    // STALE ACTIONABLE MAIL GETS A RATE-LIMITED INBOX REMINDER.
    n("mail_sweep", Native::MailSweep),
    // page feedback whose publishing pane is gone queues here
    n("page_feedback", Native::PageFeedback),
    // the risk checkpoint's labels: outcomes, the owner's answers, and once a
    // day per product the labelling card (the card itself is once a day; the
    // step runs hourly so an answer becomes labels within the hour)
    gated(
        b("checkpoint_labels", "_steward_checkpoint_labels"),
        Gate::Every(Some(("CEL_STEWARD_CHECKPOINT_LABELS_SECS", "3600"))),
    ),
    // pipeline runs: moved by their rules, parked at their limits, halted
    // when their record has problems - each as one card (cel pipeline tick)
    b("pipeline_runs", "_steward_pipeline_runs"),
    // Once a day: is the plane itself behind its latest release?
    gated(
        n("update_check", Native::UpdateCheck),
        Gate::Due("86400", "cel-update-check"),
    ),
    // The Linear board's trigger state, at most every 15 minutes.
    gated(
        n("ready_tickets", Native::ReadyTickets),
        Gate::Every(Some(("CEL_STEWARD_READY_SECS", "900"))),
    ),
    // CI jobs that no online runner can take, told to the builder and root:
    // at most every 10 minutes, one read of each repo's in-flight runs, and
    // its runners only when a job has waited 30 minutes.
    gated(
        n("ci_runners", Native::CiRunners),
        Gate::Every(Some(("CEL_STEWARD_RUNNERS_SECS", "600"))),
    ),
    n("quota", Native::Quota),
    n("subscriptions", Native::Subscriptions),
    n("orch_pool", Native::OrchPool),
    n("usage_pace", Native::UsagePace),
    // Before the server sweeps: a box at 5% available is why the next thing
    // in this tick fails to start.
    n("memory", Native::Memory),
    // A long-running agent past the box's memory limit, restarted in place
    // in its saved session while it is idle (steps/mem_restart.rs).
    n("mem_restart", Native::MemRestart),
    // AND WHAT HAS NO PANE AT ALL.
    n("orphans", Native::Orphans),
    n("services", Native::Services),
    // one suite runs at a time: a queued gate is not a stuck one, if said
    n("suite_lock", Native::SuiteLock),
    n("servers", Native::Servers),
    n("orphan_servers", Native::OrphanServers),
    n("orchestrators", Native::Orchestrators),
    n("inbox_hooks", Native::InboxHooks),
    n("sessions_note_roster", Native::SessionsNoteRoster),
    // HYGIENE THAT NEED NOT BE FIVE MINUTES FRESH: launch lines older than
    // the installed build, previews of PRs that closed, long-lived servers
    // nobody ledgered. Each reports a change once.
    gated(
        n("stale_orchestrators", Native::StaleOrchestrators),
        Gate::Every(None),
    ),
    n("serve_sweep", Native::ServeSweep),
    gated(n("preview_sweep", Native::PreviewSweep), Gate::Every(None)),
    gated(
        n("unledgered_report", Native::UnledgeredReport),
        Gate::Every(None),
    ),
    n("build_daemons", Native::BuildDaemons),
    n("fleet_cache_warm", Native::FleetCacheWarm),
];

/// The steward's state file (`_STEWARD_STATE`): CEL_STEWARD_STATE, else
/// `$XDG_DATA_HOME/cel/steward-state`.
pub fn state_file() -> PathBuf {
    if let Some(s) = std::env::var_os("CEL_STEWARD_STATE").filter(|s| !s.is_empty()) {
        return PathBuf::from(s);
    }
    let data = std::env::var_os("XDG_DATA_HOME")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".local/share")
        });
    data.join("cel/steward-state")
}

pub(crate) fn out(s: &str) {
    let mut o = std::io::stdout().lock();
    if o.write_all(s.as_bytes()).and_then(|_| o.flush()).is_err() {
        std::process::exit(141);
    }
}

pub(crate) fn have(name: &str) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::env::var_os("PATH").is_some_and(|p| {
        std::env::split_paths(&p).any(|d| {
            d.join(name)
                .metadata()
                .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        })
    })
}

fn die(msg: &str) -> i32 {
    out(&cel_format::term::err(msg));
    1
}

/// `cel steward <args>`: the exit status.
pub fn main(args: &[String]) -> i32 {
    let Some(root) = std::env::var_os("CEL_ROOT").filter(|r| !r.is_empty()) else {
        return die("cel steward: CEL_ROOT is not set - run it as cel steward");
    };
    let root = PathBuf::from(root);
    if args.first().map(String::as_str) == Some("--install") {
        let rest: Vec<&str> = std::iter::once("_steward_install")
            .chain(args[1..].iter().map(String::as_str))
            .collect();
        return match Bridge::spawn(&root, LIBS) {
            Ok(mut b) => match b.run(&rest) {
                Ok(()) => {
                    b.close();
                    0
                }
                Err(BridgeError::Died(c)) => c,
                Err(e) => die(&format!("cel steward: {e}")),
            },
            Err(e) => die(&format!("cel steward: cannot start bash: {e}")),
        };
    }
    let mut gc = true;
    let mut only: Option<&'static Step> = None;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--no-gc" => gc = false,
            "--step" => {
                let Some(name) = it.next() else {
                    return die("cel steward: --step needs a step name");
                };
                match STEPS.iter().find(|s| s.name == name.as_str()) {
                    Some(s) if s.kind != Kind::Native(Native::ReapWindow) => only = Some(s),
                    _ => {
                        return die(&format!(
                            "cel steward: no step '{name}' (one of: {})",
                            STEPS
                                .iter()
                                .filter(|s| s.kind != Kind::Native(Native::ReapWindow))
                                .map(|s| s.name)
                                .collect::<Vec<_>>()
                                .join(" ")
                        ))
                    }
                }
            }
            _ => {
                return die(&format!(
                    "cel steward: unknown argument '{a}' (want --no-gc, --step <name> or --install)"
                ))
            }
        }
    }
    let _held = match claim::take(&claim::path(), std::time::Duration::from_secs(5)) {
        claim::Claim::Held(h) => {
            h.release_on_signal();
            Some(h)
        }
        claim::Claim::Unclaimed => None,
        claim::Claim::Refused(m) => {
            out(&m);
            // A step asked for by hand that did not run says so in its
            // status too (EX_TEMPFAIL): `cel agent rex-upgrade` refused by a
            // running tick did nothing. A timer's tick refused is no failure.
            return if only.is_some() { 75 } else { 0 };
        }
    };
    for (t, msg) in [("herdr", "herdr"), ("jq", "jq"), ("gh", "gh")] {
        if !have(t) {
            return die(&format!("cel steward: {msg} is not on PATH"));
        }
    }
    if only.is_none() {
        let now = cel_format::time::iso_now();
        out(&cel_format::term::hd(&format!(
            "steward tick {} {}",
            &now[..10],
            &now[11..19]
        )));
    }
    let bridge = match Bridge::spawn(&root, LIBS) {
        Ok(b) => b,
        Err(e) => return die(&format!("cel steward: cannot start bash: {e}")),
    };
    let mut tick = Tick::new(bridge, gc);
    let code = match only {
        Some(s) => tick.one(s),
        None => tick.run(STEPS),
    };
    if code == 0 {
        if only.is_none() {
            out(&cel_format::term::ok("tick complete"));
        }
        tick.b.close();
    }
    code
}

pub(crate) struct Tick {
    pub(crate) b: Bridge,
    gc: bool,
    reap: String,
    pub(crate) agents: String,
    pub(crate) state: state::State,
    pub(crate) inbox: say::Inbox,
}

/// How a step ended.
pub(crate) enum End {
    Ok,
    /// The tick ends with this status.
    Fail(i32),
}

fn step_line(name: &str, t0: Instant, end: &End) {
    let ms = t0.elapsed().as_micros() / 1000;
    let line = match end {
        End::Ok => format!("steward step {name} {ms}ms\n"),
        End::Fail(c) => format!("steward step {name} {ms}ms failed (exit {c})\n"),
    };
    let _ = std::io::stdout().flush();
    let _ = std::io::stderr().write_all(line.as_bytes());
}

pub(crate) fn bridged(r: Result<(), BridgeError>) -> End {
    match r {
        Ok(()) => End::Ok,
        Err(BridgeError::Died(c)) => End::Fail(c),
        Err(BridgeError::Io(e)) => {
            out(&cel_format::term::err(&format!(
                "steward: the bash bridge failed: {e}"
            )));
            End::Fail(1)
        }
    }
}

impl Tick {
    pub(crate) fn new(b: Bridge, gc: bool) -> Tick {
        Tick {
            b,
            gc,
            reap: String::new(),
            agents: String::new(),
            state: state::State::new(state_file()),
            inbox: say::Inbox::default(),
        }
    }

    /// `--step <name>`: the loads the step reads (the roster; for the
    /// review and solo sweeps the PR listings and held decisions; for gc
    /// the reap window), then the step itself, ungated and unstamped.
    fn one(&mut self, s: &Step) -> i32 {
        let roster = matches!(
            s.kind,
            Kind::Bridge { agents: true, .. }
                | Kind::Native(
                    Native::ReviewSweep
                        | Native::MailSweep
                        | Native::ReadyTickets
                        | Native::BlockedAgents
                        | Native::Orchestrators
                        | Native::MemRestart
                        | Native::DeadAgents
                        | Native::OrphanServers
                        | Native::Sample
                        | Native::SessionsNoteRoster
                )
        );
        if roster {
            if let End::Fail(c) = self.step(&n("agent_list", Native::AgentList)) {
                return c;
            }
        }
        let listing = s.name == "review_sweep" || s.name == "solo_sweep";
        if listing {
            if let End::Fail(c) = self.step(&n("held_prs_load", Native::HeldPrsLoad)) {
                return c;
            }
        }
        if s.kind == Kind::Native(Native::Gc) {
            self.reap_window();
        }
        let t0 = Instant::now();
        let end = self.step(s);
        step_line(s.name, t0, &end);
        match end {
            End::Ok => 0,
            End::Fail(c) => c,
        }
    }

    /// Runs the steps; the tick's exit status.
    fn run(&mut self, steps: &[Step]) -> i32 {
        for s in steps {
            match self.gate(s) {
                Ok(true) => {}
                Ok(false) => continue,
                Err(c) => return c,
            }
            if s.kind == Kind::Native(Native::ReapWindow) {
                self.reap_window();
                continue;
            }
            let t0 = Instant::now();
            let end = self.step(s);
            step_line(s.name, t0, &end);
            match end {
                End::Ok => {
                    if matches!(s.gate, Gate::Every(_)) {
                        let env = every_env(s.gate);
                        let envr: Vec<(&str, &str)> =
                            env.iter().map(|(k, v)| (*k, v.as_str())).collect();
                        if let Err(e) = self.b.cond_env(&envr, &["_steward_every_done", s.name]) {
                            return died(e);
                        }
                    }
                }
                End::Fail(c) => return c,
            }
        }
        0
    }

    /// Whether the step runs this tick; Err ends the tick.
    fn gate(&mut self, s: &Step) -> Result<bool, i32> {
        let r = match s.gate {
            Gate::Always => return Ok(true),
            Gate::Gc => return Ok(self.gc),
            Gate::Due(window, key) => self
                .b
                .cond_env(&[("_STEWARD_WINDOW", window)], &["_steward_due", key]),
            Gate::Every(_) => {
                let env = every_env(s.gate);
                let envr: Vec<(&str, &str)> = env.iter().map(|(k, v)| (*k, v.as_str())).collect();
                self.b.cond_env(&envr, &["_steward_every_due", s.name])
            }
        };
        r.map(|c| c == 0).map_err(died)
    }

    fn step(&mut self, s: &Step) -> End {
        match s.kind {
            Kind::Bridge { f, agents, env } => {
                let mut argv = vec![f];
                if agents {
                    argv.push(self.agents.as_str());
                }
                // a stamp-gated step runs inside its interval's setting, as
                // `_STEWARD_HYGIENE_SECS=... _steward_every` ran it
                let every = every_env(s.gate);
                let mut env: Vec<(&str, &str)> = env.to_vec();
                env.extend(every.iter().map(|(k, v)| (*k, v.as_str())));
                let (b, argv) = (&mut self.b, argv);
                bridged(b.run_env(&env, &argv))
            }
            Kind::Native(Native::Gc) => {
                match cel_gc::main(&["--reap".to_string(), self.reap.clone()]) {
                    0 => End::Ok,
                    c => End::Fail(c),
                }
            }
            Kind::Native(Native::AgentList) => match self.b.call_quiet(&["cel_agent_list"]) {
                Ok(r) if r.ok() => {
                    self.agents = r.out;
                    End::Ok
                }
                Ok(_) => {
                    self.agents.clear();
                    out(&cel_format::term::warn(
                        "agent discovery unavailable - liveness observations skipped",
                    ));
                    End::Ok
                }
                Err(e) => End::Fail(died(e)),
            },
            Kind::Native(Native::HeldPrsLoad) => {
                match bridged(self.b.run(&["solo_owned_prs_reset"])) {
                    End::Ok => bridged(self.b.run(&["_steward_held_prs_load"])),
                    f => f,
                }
            }
            Kind::Native(Native::BlockedAgents) => match blocked(&self.agents) {
                Ok(lines) => {
                    for l in lines {
                        out(&cel_format::term::warn(&l));
                    }
                    End::Ok
                }
                Err((lines, c)) => {
                    for l in lines {
                        out(&cel_format::term::warn(&l));
                    }
                    End::Fail(c)
                }
            },
            Kind::Native(Native::PageFeedback) => self.page_feedback(),
            Kind::Native(Native::ReviewSweep) => steps::review::run(self),
            Kind::Native(Native::MailSweep) => steps::mail_sweep::run(self),
            Kind::Native(Native::ReadyTickets) => steps::ready::run(self),
            Kind::Native(Native::CiRunners) => steps::runners::run(self),
            Kind::Native(Native::Quota) => steps::quota::run(self),
            Kind::Native(Native::InboxHooks) => steps::hooks::run(self),
            Kind::Native(Native::UnledgeredReport) => steps::unledgered::run(self),
            Kind::Native(Native::RexGeneration) => steps::rex::generation(self),
            Kind::Native(Native::RexUpgrade) => steps::rex::upgrade(self),
            Kind::Native(Native::RexAgentsDown) => steps::rex::agents_down(self),
            Kind::Native(Native::OrchPool) => steps::orch::pool(self),
            Kind::Native(Native::Orchestrators) => steps::orch::orchestrators(self),
            Kind::Native(Native::StaleOrchestrators) => steps::orch::stale(self),
            Kind::Native(Native::MemRestart) => steps::mem_restart::run(self),
            Kind::Native(Native::DeadAgents) => steps::dead::run(self),
            Kind::Native(Native::Memory) => steps::memory::run(self),
            Kind::Native(Native::Orphans) => steps::procs::orphans(self),
            Kind::Native(Native::Services) => steps::servers::services(self),
            Kind::Native(Native::SuiteLock) => steps::procs::suite_lock(self),
            Kind::Native(Native::Servers) => steps::servers::servers(self),
            Kind::Native(Native::OrphanServers) => steps::procs::orphan_servers(self),
            Kind::Native(Native::ServeSweep) => steps::servers::serve_sweep(self),
            Kind::Native(Native::PreviewSweep) => steps::servers::preview_sweep(self),
            Kind::Native(Native::BuildDaemons) => steps::procs::build_daemons(self),
            Kind::Native(Native::YamlWarm) => steps::small::yaml_warm(self),
            Kind::Native(Native::Box) => steps::small::box_sweep(self),
            Kind::Native(Native::Sample) => steps::small::sample(self),
            Kind::Native(Native::ClearDeadPanes) => steps::mailbox::clear_dead_panes(self),
            Kind::Native(Native::RootUnread) => steps::mailbox::root_unread(self),
            Kind::Native(Native::AfkSweep) => steps::mailbox::afk_sweep(self),
            Kind::Native(Native::UpdateCheck) => steps::small::update_check(self),
            Kind::Native(Native::Subscriptions) => steps::subs::subscriptions(self),
            Kind::Native(Native::UsagePace) => steps::subs::usage_pace(self),
            Kind::Native(Native::SessionsNoteRoster) => steps::small::sessions_note_roster(self),
            Kind::Native(Native::FleetCacheWarm) => steps::small::fleet_cache_warm(self),
            Kind::Native(Native::ReapWindow) => End::Ok,
        }
    }

    /// CEL_STEWARD_REAP_HOURS (default 12), or 2 when under 2 GiB is available.
    fn reap_window(&mut self) {
        self.reap = std::env::var("CEL_STEWARD_REAP_HOURS")
            .ok()
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| "12".into());
        let avail = mem_available(Path::new("/proc/meminfo"));
        if let Some(a) = avail.filter(|a| *a < 2_097_152) {
            out(&cel_format::term::warn(&format!(
                "memory pressure: {}MB available - reap window drops to 2h",
                a / 1024
            )));
            self.reap = "2".into();
        }
    }

    fn page_feedback(&mut self) -> End {
        let mut logs = Vec::new();
        for f in ["_pages_root", "_pages_public_root"] {
            match self.b.call(&[f]) {
                Ok(r) => logs.push(format!("{}/.meta/feedback.log", r.out)),
                Err(e) => return End::Fail(died(e)),
            }
        }
        for log in logs {
            if !std::fs::metadata(&log).is_ok_and(|m| m.len() > 0) {
                continue;
            }
            let Ok(b) = std::fs::read(&log) else {
                return End::Fail(1);
            };
            let n = b.iter().filter(|c| **c == b'\n').count();
            out(&cel_format::term::warn(&format!(
                "{n} undelivered page feedback item(s) in {log} - deliver or clear"
            )));
        }
        End::Ok
    }
}

pub(crate) fn died(e: BridgeError) -> i32 {
    match e {
        BridgeError::Died(c) => c,
        BridgeError::Io(e) => {
            out(&cel_format::term::err(&format!(
                "steward: the bash bridge failed: {e}"
            )));
            1
        }
    }
}

/// The variable a stamp-gated step runs under: `_STEWARD_HYGIENE_SECS`, set
/// from its own variable when it names one.
fn every_env(g: Gate) -> Vec<(&'static str, String)> {
    match g {
        Gate::Every(Some((var, default))) => {
            let v = std::env::var(var)
                .ok()
                .filter(|v| !v.is_empty())
                .unwrap_or_else(|| default.into());
            vec![("_STEWARD_HYGIENE_SECS", v)]
        }
        _ => Vec::new(),
    }
}

/// MemAvailable in KiB, None when it cannot be read as a number.
pub fn mem_available(meminfo: &Path) -> Option<u64> {
    let s = std::fs::read_to_string(meminfo).ok()?;
    let line = s.lines().find(|l| l.contains("MemAvailable"))?;
    line.split_whitespace().nth(1)?.parse().ok()
}

/// The blocked agents, as `jq -r '.result.agents[] | select(.agent_status ==
/// "blocked") | "\(.pane_id) \(.cwd)"' | while read -r pane cwd` named them:
/// "BLOCKED agent in <pane> (<cwd>) - needs input". Err carries the lines
/// before jq would have failed, and jq's status (2: not JSON; 5: not an
/// agent list), which ended the bash tick under pipefail.
pub fn blocked(agents: &str) -> Result<Vec<String>, (Vec<String>, i32)> {
    if agents.trim().is_empty() {
        return Ok(Vec::new());
    }
    let v = json::parse(agents).map_err(|_| (Vec::new(), 2))?;
    let result = match &v {
        Value::Obj(_) => v.get("result").cloned().unwrap_or(Value::Null),
        Value::Null => Value::Null,
        _ => return Err((Vec::new(), 5)),
    };
    let list = match &result {
        Value::Obj(_) => result.get("agents").cloned().unwrap_or(Value::Null),
        Value::Null => Value::Null,
        _ => return Err((Vec::new(), 5)),
    };
    let items: Vec<Value> = match list {
        Value::Arr(a) => a,
        Value::Obj(o) => o.into_iter().map(|(_, x)| x).collect(),
        _ => return Err((Vec::new(), 5)),
    };
    let mut lines = Vec::new();
    for a in items {
        match &a {
            Value::Obj(_) | Value::Null => {}
            _ => return Err((lines, 5)),
        }
        if a.get_str("agent_status") != Some("blocked") {
            continue;
        }
        let pane = a.get("pane_id").cloned().unwrap_or(Value::Null).interp();
        let cwd = a.get("cwd").cloned().unwrap_or(Value::Null).interp();
        for l in format!("{pane} {cwd}").split('\n') {
            // read -r pane cwd: the first word, then the rest
            let t = l.trim_matches([' ', '\t']);
            let (p, c) = match t.find([' ', '\t']) {
                Some(i) => (&t[..i], t[i..].trim_start_matches([' ', '\t'])),
                None => (t, ""),
            };
            lines.push(format!("BLOCKED agent in {p} ({c}) - needs input"));
        }
    }
    Ok(lines)
}

#[cfg(test)]
mod tests;
