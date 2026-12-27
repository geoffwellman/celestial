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
//! WHAT EACH STEP TOUCHES IS DECLARED beside its entry (`.uses(reads,
//! writes)`, src/uses.rs). A step marked to run beside the
//! one before it (`.beside()`) runs at the same time as it, on a thread
//! of its own, and the table is refused as it is built when two steps that
//! run together share anything one of them writes ([`uses::refusal`]). What
//! a step beside another says is held and said after the steps before it,
//! with its own step line, so the tick's output reads as it did when every
//! step ran one after another. Few steps can: nearly all of them write the
//! one state file or root's mailbox, or ask the tick's one bash shell, and
//! those keep their order. `CEL_STEWARD_SERIAL=1` runs every step one after
//! another, as before.
//!
//! A FAILING STEP ENDS THE TICK, as it did: the bash tick ran under bin/cel's
//! `set -e`, so a step that returned non-zero (or hit an unguarded failure
//! inside) ended it there, with that status, and no later step ran. A bridged
//! step still runs under that errexit; its line now says
//! `steward step <name> <ms>ms failed (exit N)` before the tick ends with N.
//! A step that ran beside the failing one has run, and its lines are said
//! too, in their place.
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
//! time it by hand; with `--wait` it waits for a steward run holding the
//! claim to finish instead of exiting 75 (see [`claim`]).
//!
//! GC AND THE RISK CHECKPOINT'S LABELS RUN ON THEIR OWN TIMERS: `cel-steward-gc.timer` runs
//! `--step gc --wait` at the tick's interval, two minutes out of phase with it, and
//! `cel-steward-labels.timer` runs `--step checkpoint_labels --wait` at
//! CEL_STEWARD_CHECKPOINT_LABELS_SECS. While a step's timer is active the tick passes that step
//! by ([`Step::own_timer`]). Without it - not installed yet, stopped, a box with no systemd - the
//! tick runs the step as it always did. Either way it runs under the tick's claim: no step of a
//! tick ever runs at the same moment as it, and a tick that finds it running waits for it.

pub mod claim;
mod forge;
mod say;
mod state;
mod steps;
pub mod uses;

use cel_format::json::{self, Value};
use cel_proc::bridge::{Bridge, Error as BridgeError};
use std::cell::RefCell;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::Instant;
use uses::{Res, Uses};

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
    /// A lib/steward.sh function, through the bridge, with no argument.
    Bridge {
        f: &'static str,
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
    SoloSweep,
    MailSweep,
    ReadyTickets,
    CiRunners,
    Quota,
    InboxHooks,
    OldWatchers,
    Stores,
    UnledgeredReport,
    RexGeneration,
    RexSweepNotice,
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
    GatewayCatalog,
    GatewayCallers,
    TailnetBinds,
    Loops,
}

/// A step's own timer (lib/steward_timer.sh): `cond` is the bridge check that it is
/// installed and active, `unit` the unit's name.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OwnTimer {
    pub cond: &'static str,
    pub unit: &'static str,
}

#[derive(Clone, Copy, Debug)]
pub struct Step {
    pub name: &'static str,
    pub kind: Kind,
    pub gate: Gate,
    /// What it reads and writes; None, until declared, shares everything.
    pub uses: Option<Uses>,
    /// It runs beside the step before it, at the same time, on a thread of
    /// its own (src/uses.rs).
    pub beside: bool,
    /// It has a timer of its own: while it is installed and active the tick passes the step
    /// by, and the timer's own run (`--step <name> --wait`) runs it.
    pub own_timer: Option<OwnTimer>,
}

impl Step {
    /// Its declaration: what it reads, and what it writes (and so reads).
    pub const fn uses(self, reads: &'static [Res], writes: &'static [Res]) -> Step {
        Step {
            uses: Some(Uses { reads, writes }),
            ..self
        }
    }
    /// It runs beside the step before it.
    pub const fn beside(self) -> Step {
        Step {
            beside: true,
            ..self
        }
    }
    /// It has a timer of its own (see [`Step::own_timer`]).
    pub const fn own_timer(self, t: OwnTimer) -> Step {
        Step {
            own_timer: Some(t),
            ..self
        }
    }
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
        kind: Kind::Bridge { f },
        gate: Gate::Always,
        uses: None,
        beside: false,
        own_timer: None,
    }
}
const fn n(name: &'static str, x: Native) -> Step {
    Step {
        name,
        kind: Kind::Native(x),
        gate: Gate::Always,
        uses: None,
        beside: false,
        own_timer: None,
    }
}
const fn gated(s: Step, gate: Gate) -> Step {
    Step { gate, ..s }
}

/// The tick, in order, each step with what it reads and writes.
pub const STEPS: &[Step] = {
    use Res::*;
    &[
        n("yaml_warm", Native::YamlWarm).uses(&[Config], &[Shell]),
        // FIRST: a Rex server that restarted took its agents with it, and every
        // sweep below would read their absence as the truth. Then, at most every
        // 30 minutes, the managed rex upgrade (skipped while any Rex agent is busy).
        n("rex_generation", Native::RexGeneration).uses(&[Config], &[Shell, Rex, Agents, Mail]),
        // The owner hears, once, of each empty product session its sweep closed.
        n("rex_sweep_notice", Native::RexSweepNotice)
            .uses(&[Config, Agents], &[Shell, Agents, Mail]),
        gated(
            n("rex_upgrade", Native::RexUpgrade),
            Gate::Due("1800", "rex-upgrade"),
        )
        .uses(&[Config], &[Shell, State, Rex, Agents, Mail]),
        // Then what neither brought back, and any agent running twice.
        n("rex_agents_down", Native::RexAgentsDown).uses(&[Config, Rex, Agents], &[Shell, Mail]),
        b("lane_duplicates", "_steward_lane_duplicates")
            .uses(&[Config, Rex, Agents, Procs], &[Shell, Mail]),
        n("reap_window", Native::ReapWindow).uses(&[], &[Reap]),
        // gc asks a bash shell of its own, not the tick's. On its own timer
        // (cel-steward-gc.timer) while that is active.
        gated(n("gc", Native::Gc), Gate::Gc)
            .own_timer(OwnTimer {
                cond: "steward_gc_timer_active",
                unit: "cel-steward-gc",
            })
            .uses(
                &[Reap, Config, Forge, Procs],
                &[Worktrees, Agents, Mail, Caches],
            ),
        gated(n("box", Native::Box), Gate::Gc).uses(&[Config], &[Shell, State, Caches]),
        n("agent_list", Native::AgentList).uses(&[Agents], &[Shell, Roster]),
        // Who was on that roster last tick and is not now: a product's agent or
        // core that died is said to root once, and an `orchestrator: auto`
        // product's is restarted in its saved session, at most once an hour
        // (steps/dead.rs) - and the roster read again after a restart.
        n("dead_agents", Native::DeadAgents)
            .uses(&[Config, Rex, Procs], &[Shell, State, Roster, Agents, Mail]),
        // one listing of our open PRs per repo for the whole tick: the review
        // sweep reads it first, the solo sweep reuses it; and one read of the open
        // owner decisions, whose linked PRs no sweep nudges
        n("held_prs_load", Native::HeldPrsLoad).uses(&[Config, Mail], &[Shell]),
        n("review_sweep", Native::ReviewSweep)
            .uses(&[Config, Roster, Agents, Forge], &[Shell, State, Mail]),
        n("solo_sweep", Native::SoloSweep).uses(
            &[Config, Roster, Agents, Forge, Worktrees],
            &[Shell, State, Mail],
        ),
        // Two limits of the look (steps/small.rs take_look). A pass that dies in the
        // sweeps above writes no sample, so no look either. And a box whose pass
        // reaches this step within ten seconds of the tick's top never has the look
        // done: its sample has no watch, and the service rule never fires there.
        // The samples ring reads the roster alone, and the sweeps above leave the
        // roster as it is, so the ring is written after them: the ten-second look
        // begun at the tick's top has its time by then (the sweeps end 15 seconds
        // or more into a tick on every tick of the 660 the journal holds for b268).
        n("sample", Native::Sample).uses(&[Roster], &[Samples]),
        // feature teams: reservations nobody confirmed, verdicts a newer candidate
        // outdated - the lead is told; nothing is retired
        b("team_sweep", "_steward_team_sweep").uses(&[Config, Teams], &[Shell, State, Mail]),
        // An item naming a pane that no longer exists cannot be acted on by anyone.
        n("clear_dead_panes", Native::ClearDeadPanes).uses(&[Config, Agents], &[Shell, Mail]),
        // And the mailbox itself: unread escalations with nobody alive to read them.
        n("root_unread", Native::RootUnread).uses(&[Config, Agents], &[Shell, Mail]),
        n("afk_sweep", Native::AfkSweep).uses(&[Config], &[Shell, Mail]),
        // blocked agents are the human's queue - named every tick, no dedup;
        // read from the roster alone, beside the AFK sweep
        n("blocked_agents", Native::BlockedAgents)
            .uses(&[Roster], &[])
            .beside(),
        // STALE ACTIONABLE MAIL GETS A RATE-LIMITED INBOX REMINDER.
        n("mail_sweep", Native::MailSweep).uses(&[Config, Roster], &[Shell, State, Mail]),
        // THE OWNER'S LOOPS (steps/loops.rs, b290): an omp agent's /loop that repeats a message it was not asked to
        // repeat is told to root once, and a loop turned on with its request is the owner's, so he hears of its start
        // and its end. Read from omp's history and session files, which only this step reads.
        n("loops", Native::Loops).uses(&[Roster], &[Mail, State]),
        // a mailbox kept in the store: late lines taken in, and its hourly copy
        n("stores", Native::Stores).uses(&[Config], &[Shell, State, Mail]),
        // DEFERRED OWNER CARDS (cel decide defer): each one whose time has come, or
        // whose PR has landed or closed, goes back to the queue as new, and its
        // asker is told (lib/decide.sh _decide_return_due)
        b("decide_return", "_steward_decide_return").uses(&[Config, Forge], &[Shell, Mail]),
        // page feedback whose publishing pane is gone queues here
        n("page_feedback", Native::PageFeedback).uses(&[Servers], &[Shell]),
        // the risk checkpoint's labels: outcomes, the owner's answers, and once a
        // day per product the labelling card (the card itself is once a day; the
        // step runs hourly so an answer becomes labels within the hour). On its
        // own timer (cel-steward-labels.timer) while that is active.
        gated(
            b("checkpoint_labels", "_steward_checkpoint_labels"),
            Gate::Every(Some(("CEL_STEWARD_CHECKPOINT_LABELS_SECS", "3600"))),
        )
        .own_timer(OwnTimer {
            cond: "steward_labels_timer_active",
            unit: "cel-steward-labels",
        })
        .uses(&[Config, Forge], &[Shell, State, Runs, Mail]),
        // pipeline runs: moved by their rules, parked at their limits, halted
        // when their record has problems - each as one card (cel pipeline tick);
        // a run's step may be of any kind
        b("pipeline_runs", "_steward_pipeline_runs").uses(&[Unknown], &[Shell, Unknown]),
        // product images whose lockfiles or recipe changed on the default
        // branch: fetched, compared, and one rebuild each started detached
        // (lib/image.sh image_steward_tick; the build is the slot's)
        b("images", "_steward_images").uses(&[Config, Caches], &[Shell, Forge, Caches]),
        // QA RECORDINGS (lib/qa-record.sh qa_record_tick): each open UI PR's head gets its before and after shots and a
        // short video, once, detached from the tick and one at a time box-wide; at most every
        // CEL_STEWARD_QA_RECORD_SECS (default 600). A PR that changes no UI is marked checked and left.
        gated(
            b("qa_record", "_steward_qa_record"),
            Gate::Every(Some(("CEL_STEWARD_QA_RECORD_SECS", "600"))),
        )
        .uses(&[Config, Forge], &[Shell, State]),
        // Once a day: is the plane itself behind its latest release?
        gated(
            n("update_check", Native::UpdateCheck),
            Gate::Due("86400", "cel-update-check"),
        )
        .uses(&[Config, Forge], &[Shell, State, Mail, Update]),
        // The update hold's end (lib/update-hold.sh _update_hold_sweep, b293): a hold past its end is taken down and told
        // once to each agent that may update. A box with no hold has no file to read, and spends nothing on it.
        b("update_hold", "_steward_update_hold").uses(&[Update], &[Shell, Mail, Update]),
        // The Linear board's trigger state, at most every 15 minutes.
        gated(
            n("ready_tickets", Native::ReadyTickets),
            Gate::Every(Some(("CEL_STEWARD_READY_SECS", "900"))),
        )
        .uses(
            &[Config, Roster, Agents, Tickets, Forge, Worktrees],
            &[Shell, State, Mail],
        ),
        // CI jobs that no online runner can take, told to the builder and root:
        // at most every 10 minutes, one read of each repo's in-flight runs, and
        // its runners only when a job has waited 30 minutes.
        gated(
            n("ci_runners", Native::CiRunners),
            Gate::Every(Some(("CEL_STEWARD_RUNNERS_SECS", "600"))),
        )
        .uses(&[Config, Forge], &[Shell, State, Mail]),
        n("quota", Native::Quota).uses(&[Config], &[Shell, State, Mail, Accounts]),
        n("subscriptions", Native::Subscriptions).uses(&[Config], &[Shell, State, Mail, Accounts]),
        n("orch_pool", Native::OrchPool).uses(&[Config, Accounts], &[Shell, State, Mail]),
        n("usage_pace", Native::UsagePace).uses(&[Config, Accounts], &[Shell, State, Mail]),
        // Before the server sweeps: a box at 5% available is why the next thing
        // in this tick fails to start.
        n("memory", Native::Memory).uses(&[Config, Procs, Servers, Worktrees], &[Shell, Mail]),
        // A long-running agent past the box's memory limit, restarted in place
        // in its saved session while it is idle (steps/mem_restart.rs).
        n("mem_restart", Native::MemRestart)
            .uses(&[Config, Roster, Rex, Procs], &[Shell, State, Agents, Mail]),
        // AND WHAT HAS NO PANE AT ALL.
        n("orphans", Native::Orphans).uses(&[Config], &[Shell, Procs, Mail]),
        n("services", Native::Services).uses(&[Config], &[Shell, State, Servers, Mail]),
        // one suite runs at a time: a queued gate is not a stuck one, if said
        n("suite_lock", Native::SuiteLock).uses(&[Config, Procs], &[Shell, State, Mail]),
        n("servers", Native::Servers).uses(&[Config], &[Shell, State, Servers]),
        // AFTER A BOOT (steps/boot.rs): a gateway serving fewer models than it
        // did is restarted once when DNS answers, and the owner told; a box
        // with no tailnet address past the bound is told once, naming what is
        // on loopback (the servers step above moves dash and pages onto it).
        n("gateway_catalog", Native::GatewayCatalog).uses(&[Config], &[Shell, Servers, Mail]),
        // AFTER THE APPLY (steps/boot.rs): the programs cel did not start that send Claude requests to the gateway, and the refusals
        // before an account was picked since the apply, mailed to core once per apply. Nothing is read before the apply.
        n("gateway_callers", Native::GatewayCallers)
            .uses(&[Config, Procs, Rex], &[Shell, State, Mail]),
        n("tailnet_binds", Native::TailnetBinds).uses(&[Config, Servers], &[Shell, State, Mail]),
        n("orphan_servers", Native::OrphanServers)
            .uses(&[Config, Roster, Servers], &[Shell, Procs, Mail]),
        n("orchestrators", Native::Orchestrators)
            .uses(&[Config, Roster], &[Shell, State, Agents, Mail]),
        n("inbox_hooks", Native::InboxHooks).uses(&[Config, Rex], &[Shell, State, Agents, Mail]),
        // A mail watcher started before the last install still runs that build.
        // After the look above, which would find its agent without one.
        n("old_watchers", Native::OldWatchers).uses(&[], &[Procs]),
        n("sessions_note_roster", Native::SessionsNoteRoster).uses(&[Roster], &[Shell, Agents]),
        // HYGIENE THAT NEED NOT BE FIVE MINUTES FRESH: launch lines older than
        // the installed build, previews of PRs that closed, long-lived servers
        // nobody ledgered. Each reports a change once.
        gated(
            n("stale_orchestrators", Native::StaleOrchestrators),
            Gate::Every(None),
        )
        .uses(&[Config, Agents], &[Shell, State, Update, Mail]),
        n("serve_sweep", Native::ServeSweep).uses(&[Config], &[Shell, Servers, Procs, Mail]),
        gated(n("preview_sweep", Native::PreviewSweep), Gate::Every(None)).uses(
            &[Config, Forge, Agents],
            &[Shell, State, Servers, Worktrees],
        ),
        gated(
            n("unledgered_report", Native::UnledgeredReport),
            Gate::Every(None),
        )
        .uses(&[Config, Servers, Procs], &[Shell, State, Mail]),
        n("build_daemons", Native::BuildDaemons).uses(&[Config, Procs], &[Shell, State, Mail]),
        n("fleet_cache_warm", Native::FleetCacheWarm).uses(&[Config], &[Shell, Caches]),
    ]
};

// Steps that run together share nothing one of them writes: the tick's own
// table is checked as it is built, so a table that breaks it never ships.
const _: () = assert!(
    uses::refusal(STEPS).is_none(),
    "two steps that run together share what one of them writes (uses::refusal)"
);

/// The steward's state file (`_STEWARD_STATE`): CEL_STEWARD_STATE, else
/// `$XDG_DATA_HOME/cel/steward-state`.
pub fn state_file() -> PathBuf {
    if let Some(s) = std::env::var_os("CEL_STEWARD_STATE").filter(|s| !s.is_empty()) {
        return PathBuf::from(s);
    }
    data_dir().join("cel/steward-state")
}

/// `${XDG_DATA_HOME:-$HOME/.local/share}`.
pub(crate) fn data_dir() -> PathBuf {
    std::env::var_os("XDG_DATA_HOME")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".local/share")
        })
}

thread_local! {
    /// What a step running beside another says, held on its own thread until
    /// the steps before it have said theirs ([`Tick::group`]).
    static HELD: RefCell<Option<String>> = const { RefCell::new(None) };
}

pub(crate) fn out(s: &str) {
    if HELD.with(|h| h.borrow_mut().as_mut().map(|o| o.push_str(s)).is_some()) {
        return;
    }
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
    let root = std::env::var_os("CEL_ROOT")
        .filter(|r| !r.is_empty())
        .map(PathBuf::from);
    if args.first().map(String::as_str) == Some("--install") {
        let Some(root) = root else {
            return die("cel steward: CEL_ROOT is not set - run it as cel steward");
        };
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
    let mut wait = false;
    let mut only: Option<&'static Step> = None;
    let mut replay: Option<i64> = None;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--no-gc" => gc = false,
            "--wait" => wait = true,
            "--replay-days" => {
                match it.next().and_then(|d| d.parse::<i64>().ok()) {
                    Some(d) if (1..=30).contains(&d) => replay = Some(d),
                    _ => return die("cel steward: --replay-days wants a number of days from 1 to 30"),
                }
            }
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
                    "cel steward: unknown argument '{a}' (want --no-gc, --step <name> [--wait], --step loops --replay-days <n> or --install)"
                ))
            }
        }
    }
    if wait && only.is_none() {
        return die("cel steward: --wait goes with --step <name>");
    }
    // A replay reads omp's history and sessions and changes nothing: it needs no claim, no bridge and no root.
    if let Some(days) = replay {
        if only.map(|s| s.name) != Some("loops") {
            return die("cel steward: --replay-days goes with --step loops, and nothing else");
        }
        steps::loops::replay(days, cel_format::time::epoch_secs());
        return 0;
    }
    let Some(root) = root else {
        return die("cel steward: CEL_ROOT is not set - run it as cel steward");
    };
    // Who a run waits for, rather than exiting: a tick waits for a run of
    // one step (gc on its own timer), never for another tick; `--step
    // --wait` waits for whatever holds the claim; a plain `--step` for none.
    let tick_run = only.is_none();
    let _held = match claim::take_waiting(
        &claim::path(),
        std::time::Duration::from_secs(5),
        claim_wait(),
        |h| wait || (tick_run && matches!(h, claim::Holder::Step(_))),
        &mut |m| out(m),
    ) {
        claim::Claim::Held(h) => {
            h.release_on_signal();
            Some(h)
        }
        claim::Claim::Unclaimed => None,
        claim::Claim::Refused(m) => {
            out(&m);
            // A step asked for that did not run says so in its status too
            // (EX_TEMPFAIL): `cel agent rex-upgrade` refused by a running
            // tick did nothing. A timer's tick refused is no failure.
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
    if only.is_none() {
        tick.look = Some(steps::small::begin_look());
    }
    // CEL_STEWARD_TEST_SKIP (suites only): the names of steps a test's fixture
    // must not run, space-separated. Unset, the tick runs every step.
    let skip: Vec<String> = std::env::var("CEL_STEWARD_TEST_SKIP")
        .unwrap_or_default()
        .split_whitespace()
        .map(str::to_string)
        .collect();
    let steps: Vec<Step> = STEPS
        .iter()
        .copied()
        .filter(|s| !skip.iter().any(|k| k == s.name))
        .collect();
    let code = match only {
        Some(s) => tick.one(s),
        None => tick.run(
            &steps,
            std::env::var("CEL_STEWARD_SERIAL").is_ok_and(|v| v == "1"),
        ),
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
    /// The dashboard's samples ring.
    samples: PathBuf,
    /// The look at the box's starts, begun at the tick's top, for the sample.
    look: Option<steps::small::LookHandle>,
    /// The answers of the workspace readers (steps/mod.rs `ask`), by call: the
    /// bytes of the workspace file each was asked of, then its status and output.
    pub(crate) reads: std::collections::HashMap<String, (Vec<u8>, i32, String)>,
    /// The workspace files read as JSON this pass (steps/wsyaml.rs `workspace_json`), by path:
    /// the bytes read, then the parse.
    pub(crate) ws_json:
        std::collections::HashMap<String, (Vec<u8>, std::rc::Rc<cel_format::json::Value>)>,
    /// The listing each repo's PRs were cut to (forge.rs `cut_of`, handed to
    /// `solo_owned_prs_put`), by `<wsdir>\x1f<repo>`: the bytes the sweeps' stamps
    /// read (steps/review.rs).
    pub(crate) listed: std::collections::HashMap<String, String>,
    /// Whether this tick has asked for the PR listings (forge::prefetch_all).
    pub(crate) prefetched: bool,
}

/// How a step ended.
pub(crate) enum End {
    Ok,
    /// The tick ends with this status.
    Fail(i32),
}

fn step_line(name: &str, ms: u128, end: &End) {
    step_said(&match end {
        End::Ok => format!("steward step {name} {ms}ms\n"),
        End::Fail(c) => format!("steward step {name} {ms}ms failed (exit {c})\n"),
    });
}

/// A step its gate passed by, said where its timing would have been.
fn skip_line(name: &str, why: &str) {
    step_said(&format!("steward step {name} skipped ({why})\n"));
}

/// A step's line, on stderr after what the tick said before it on stdout.
fn step_said(line: &str) {
    let _ = std::io::stdout().flush();
    let _ = std::io::stderr().write_all(line.as_bytes());
}

fn ms(t0: Instant) -> u128 {
    t0.elapsed().as_micros() / 1000
}

/// What a step that ran beside another said, and how it ended, kept for its
/// turn.
struct Held {
    name: &'static str,
    ms: u128,
    said: String,
    end: End,
}

/// A step for a thread of its own.
type Side<'a> = (&'static str, Box<dyn FnOnce() -> End + Send + 'a>);

/// Runs each side step on a thread of its own, holding what it says, while
/// `here` runs on this one; then what `here` gave, and each side step's
/// held words and end, in order.
fn together<T>(sides: Vec<Side<'_>>, here: impl FnOnce() -> T) -> (T, Vec<Held>) {
    std::thread::scope(|sc| {
        let running: Vec<_> = sides
            .into_iter()
            .map(|(name, f)| {
                sc.spawn(move || {
                    let t0 = Instant::now();
                    HELD.with(|h| *h.borrow_mut() = Some(String::new()));
                    let end = f();
                    let said = HELD.with(|h| h.borrow_mut().take()).unwrap_or_default();
                    Held {
                        name,
                        ms: ms(t0),
                        said,
                        end,
                    }
                })
            })
            .collect();
        let t = here();
        let held = running
            .into_iter()
            .map(|r| r.join().unwrap_or_else(|p| std::panic::resume_unwind(p)))
            .collect();
        (t, held)
    })
}

/// Whether a step can run off the tick's shell, beside another: it reads
/// the roster (and the samples step writes its ring) and says what it says
/// through [`out`].
pub(crate) const fn detachable(k: Kind) -> bool {
    matches!(k, Kind::Native(Native::Sample | Native::BlockedAgents))
}

/// A [`detachable`] step, over the tick's roster.
fn side(k: Kind, roster: &str, samples: &Path, look: Option<steps::small::LookHandle>) -> End {
    match k {
        Kind::Native(Native::Sample) => steps::small::sample(roster, samples, look),
        Kind::Native(Native::BlockedAgents) => blocked_agents(roster),
        _ => unreachable!(
            "uses::refusal keeps a step that needs the tick's shell off a thread of its own"
        ),
    }
}

fn blocked_agents(roster: &str) -> End {
    let (lines, end) = match blocked(roster) {
        Ok(lines) => (lines, End::Ok),
        Err((lines, c)) => (lines, End::Fail(c)),
    };
    for l in lines {
        out(&cel_format::term::warn(&l));
    }
    end
}

/// How long a steward run that waits for the claim waits for it:
/// CEL_STEWARD_CLAIM_WAIT seconds, default 300. gc on its own timer takes
/// seconds to a couple of minutes; a tick at most its unit's 600s.
fn claim_wait() -> std::time::Duration {
    std::time::Duration::from_secs(
        std::env::var("CEL_STEWARD_CLAIM_WAIT")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(300),
    )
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
            samples: steps::small::samples_file(),
            look: None,
            reads: std::collections::HashMap::new(),
            ws_json: std::collections::HashMap::new(),
            listed: std::collections::HashMap::new(),
            prefetched: false,
        }
    }

    /// `--step <name>`: the loads the step reads (the roster; for the
    /// review and solo sweeps the PR listings and held decisions; for gc
    /// the reap window), then the step itself, ungated and unstamped.
    fn one(&mut self, s: &Step) -> i32 {
        let roster = matches!(
            s.kind,
            Kind::Native(
                Native::ReviewSweep
                    | Native::SoloSweep
                    | Native::MailSweep
                    | Native::ReadyTickets
                    | Native::BlockedAgents
                    | Native::Orchestrators
                    | Native::MemRestart
                    | Native::DeadAgents
                    | Native::OrphanServers
                    | Native::Sample
                    | Native::SessionsNoteRoster
                    | Native::Loops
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
        step_line(s.name, ms(t0), &end);
        match end {
            End::Ok => 0,
            End::Fail(c) => c,
        }
    }

    /// Runs the steps, each with those marked beside it - or, `serial`
    /// (`CEL_STEWARD_SERIAL=1`), every step one after another; the tick's
    /// exit status.
    fn run(&mut self, steps: &[Step], serial: bool) -> i32 {
        let mut i = 0;
        while i < steps.len() {
            let n = if serial {
                1
            } else {
                1 + steps[i + 1..].iter().take_while(|s| s.beside).count()
            };
            let code = self.group(&steps[i], &steps[i + 1..i + n]);
            if code != 0 {
                return code;
            }
            i += n;
        }
        0
    }

    /// A step, and the steps beside it each on a thread of its own at the
    /// same time; their held words and step lines are said after its own, in
    /// order. 0, or the status of the first of them in order that failed.
    fn group(&mut self, s: &Step, beside: &[Step]) -> i32 {
        let runs = match self.gate(s) {
            Ok(r) => r,
            Err(c) => return c,
        };
        if beside.is_empty() {
            return if runs { self.body(s) } else { 0 };
        }
        let (roster, samples) = (self.agents.clone(), self.samples.clone());
        // a sample beside this step takes the look begun at the tick's top
        let mut look = beside
            .iter()
            .any(|b| b.kind == Kind::Native(Native::Sample))
            .then(|| self.look.take())
            .flatten();
        let sides: Vec<Side> = beside
            .iter()
            .map(|b| -> Side<'_> {
                let (k, r, f) = (b.kind, roster.as_str(), samples.as_path());
                let l = if k == Kind::Native(Native::Sample) {
                    look.take()
                } else {
                    None
                };
                (b.name, Box::new(move || side(k, r, f, l)))
            })
            .collect();
        let (mut code, held) = together(sides, || if runs { self.body(s) } else { 0 });
        for h in held {
            out(&h.said);
            step_line(h.name, h.ms, &h.end);
            if let (0, End::Fail(c)) = (code, h.end) {
                code = c;
            }
        }
        code
    }

    /// One step past its gate: run, timed and said, and stamped when a
    /// stamp-gated step succeeded. 0, or the status the tick ends with.
    fn body(&mut self, s: &Step) -> i32 {
        if s.kind == Kind::Native(Native::ReapWindow) {
            self.reap_window();
            return 0;
        }
        let t0 = Instant::now();
        let end = self.step(s);
        step_line(s.name, ms(t0), &end);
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
                0
            }
            End::Fail(c) => c,
        }
    }

    /// Whether the step runs this tick; Err ends the tick. A step with its own timer is
    /// passed by while that timer is active, and says so.
    fn gate(&mut self, s: &Step) -> Result<bool, i32> {
        let due = match s.gate {
            Gate::Always => true,
            Gate::Gc => self.gc,
            Gate::Due(window, key) => {
                let r = self
                    .b
                    .cond_env(&[("_STEWARD_WINDOW", window)], &["_steward_due", key]);
                r.map(|c| c == 0).map_err(died)?
            }
            Gate::Every(_) => {
                let env = every_env(s.gate);
                let envr: Vec<(&str, &str)> = env.iter().map(|(k, v)| (*k, v.as_str())).collect();
                let r = self.b.cond_env(&envr, &["_steward_every_due", s.name]);
                r.map(|c| c == 0).map_err(died)?
            }
        };
        match s.own_timer {
            Some(t) if due => match self.b.cond(&[t.cond]) {
                Ok(0) => {
                    skip_line(s.name, &format!("{}.timer runs it", t.unit));
                    Ok(false)
                }
                Ok(_) => Ok(true),
                Err(e) => Err(died(e)),
            },
            _ => Ok(due),
        }
    }

    fn step(&mut self, s: &Step) -> End {
        match s.kind {
            Kind::Bridge { f } => {
                // a stamp-gated step runs inside its interval's setting, as
                // `_STEWARD_HYGIENE_SECS=... _steward_every` ran it
                let every = every_env(s.gate);
                let env: Vec<(&str, &str)> = every.iter().map(|(k, v)| (*k, v.as_str())).collect();
                bridged(self.b.run_env(&env, &[f]))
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
            Kind::Native(Native::Sample) => {
                side(s.kind, &self.agents, &self.samples, self.look.take())
            }
            Kind::Native(Native::BlockedAgents) => side(s.kind, &self.agents, &self.samples, None),
            Kind::Native(Native::PageFeedback) => self.page_feedback(),
            Kind::Native(Native::ReviewSweep) => steps::review::run(self),
            Kind::Native(Native::SoloSweep) => steps::solo::run(self),
            Kind::Native(Native::MailSweep) => steps::mail_sweep::run(self),
            Kind::Native(Native::ReadyTickets) => steps::ready::run(self),
            Kind::Native(Native::CiRunners) => steps::runners::run(self),
            Kind::Native(Native::Quota) => steps::quota::run(self),
            Kind::Native(Native::InboxHooks) => steps::hooks::run(self),
            Kind::Native(Native::OldWatchers) => steps::old_watchers::run(),
            Kind::Native(Native::Stores) => steps::stores::run(self),
            Kind::Native(Native::UnledgeredReport) => steps::unledgered::run(self),
            Kind::Native(Native::RexGeneration) => steps::rex::generation(self),
            Kind::Native(Native::RexSweepNotice) => steps::rex::sweep_notices(self),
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
            Kind::Native(Native::GatewayCatalog) => steps::boot::gateway_catalog(self),
            Kind::Native(Native::GatewayCallers) => steps::boot::gateway_callers(self),
            Kind::Native(Native::TailnetBinds) => steps::boot::tailnet_binds(self),
            Kind::Native(Native::OrphanServers) => steps::procs::orphan_servers(self),
            Kind::Native(Native::ServeSweep) => steps::servers::serve_sweep(self),
            Kind::Native(Native::PreviewSweep) => steps::servers::preview_sweep(self),
            Kind::Native(Native::BuildDaemons) => steps::procs::build_daemons(self),
            Kind::Native(Native::YamlWarm) => steps::small::yaml_warm(self),
            Kind::Native(Native::Box) => steps::small::box_sweep(self),
            Kind::Native(Native::ClearDeadPanes) => steps::mailbox::clear_dead_panes(self),
            Kind::Native(Native::RootUnread) => steps::mailbox::root_unread(self),
            Kind::Native(Native::AfkSweep) => steps::mailbox::afk_sweep(self),
            Kind::Native(Native::UpdateCheck) => steps::small::update_check(self),
            Kind::Native(Native::Subscriptions) => steps::subs::subscriptions(self),
            Kind::Native(Native::UsagePace) => steps::subs::usage_pace(self),
            Kind::Native(Native::SessionsNoteRoster) => steps::small::sessions_note_roster(self),
            Kind::Native(Native::Loops) => steps::loops::run(self),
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
