//! WHAT EACH STEP READS AND WRITES, and so which steps may run side by side.
//!
//! Every step in [`crate::STEPS`] declares, beside its entry, the things it
//! reads and the things it writes ([`Res`]). A step marked to run beside the
//! one before it (its `beside` field) runs at the same time as it, on a
//! thread of its own, and [`refusal`] refuses the table - at build time, for
//! the tick's own - when two steps that run together could see each other's
//! work: one writes what the other reads or writes. A step that declares
//! nothing shares everything.
//!
//! THE SHARED THINGS ARE COARSE ON PURPOSE. One state file is rewritten by
//! many steps, every mailbox file holds root's mail and the owner's decisions
//! beside every agent's, and the tick's one bash shell keeps memos one step
//! fills for the next: each is a single resource, so the steps that touch it
//! keep their order, their mail its order and the state file its lines. What
//! is left to run beside another step is what touches none of them.

use crate::{detachable, Gate, Step};

/// A thing a step reads or writes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Res {
    /// The tick's one bash shell and what it keeps between calls: the YAML
    /// memo, the PR listing and the held decisions the review and solo sweeps
    /// reuse. Every call into it can change it, so a step that asks bash
    /// writes it.
    Shell,
    /// The plane's configuration: the registry, each workspace's YAML and
    /// local overlay, the manifest, the box config and AFK mode.
    Config,
    /// The steward's state file and the files beside it (`.every`,
    /// `.agents`, `.services`, `.build-daemons`, ...): nudge windows,
    /// first-seen and once-per-change records, the stamp-gated steps' stamps.
    State,
    /// Every mailbox: mail to root and to agents, and the owner's decisions
    /// filed there (`cel decide`).
    Mail,
    /// The tick's roster: the agent list `agent_list` reads, read again by
    /// `dead_agents` once it has restarted an agent.
    Roster,
    /// Live agents: their terminals (herdr panes, Rex sessions), their Rex
    /// receipts and their saved sessions - started, restarted, stopped.
    Agents,
    /// The Rex server and its package.
    Rex,
    /// The reap window `gc` runs with.
    Reap,
    /// Worktrees and what records them: the delegation ledger, reviewers,
    /// review checkouts, solo review verdicts and preview checkouts.
    Worktrees,
    /// The box's processes, as /proc shows them (orphans and test servers
    /// are killed).
    Procs,
    /// The box's servers: the dashboard, pages (their shares and feedback),
    /// declared services, the serve registry and previews.
    Servers,
    /// The forge (GitHub, Forgejo) and git remotes: PRs, branches, runs,
    /// runners, release tags.
    Forge,
    /// The ticket board (Linear).
    Tickets,
    /// Provider balances, subscription windows and their caches.
    Accounts,
    /// The dashboard's samples ring.
    Samples,
    /// Feature teams' records.
    Teams,
    /// Pipeline runs and the risk checkpoint's records.
    Runs,
    /// The box's caches: docker, toolchain and build caches, the fleet cache.
    Caches,
    /// The update folder: the marker the dashboard's build chip reads and
    /// the record of stale launch lines already said.
    Update,
    /// Whatever else a step's code may reach: shared with everything.
    Unknown,
}

/// A step's declaration: what it reads, and what it writes (and so reads
/// too).
#[derive(Clone, Copy, Debug)]
pub struct Uses {
    pub reads: &'static [Res],
    pub writes: &'static [Res],
}

/// Why steps in the table cannot run side by side.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The step at this index runs together with another but declares
    /// nothing.
    Undeclared(usize),
    /// The step at this index runs beside another but needs the tick's
    /// shell, for itself or for its gate: only a step that reads the roster
    /// alone can run on a thread of its own.
    NeedsShell(usize),
    /// Two steps that run together share `res`, which one of them writes.
    Shared {
        earlier: usize,
        later: usize,
        res: Res,
    },
}

/// The first reason the table's side-by-side steps cannot run together, or
/// None when every step marked beside the one before it can. A group is a
/// step and the steps marked beside it that follow; the first runs on the
/// tick's own thread, with its shell, the others each on a thread of their
/// own.
pub const fn refusal(steps: &[Step]) -> Option<Refusal> {
    let mut first = 0;
    let mut i = 0;
    while i < steps.len() {
        if !steps[i].beside {
            first = i;
            i += 1;
            continue;
        }
        let Some(b) = steps[i].uses else {
            return Some(Refusal::Undeclared(i));
        };
        if !detachable(steps[i].kind) || !matches!(steps[i].gate, Gate::Always) {
            return Some(Refusal::NeedsShell(i));
        }
        let mut j = first;
        while j < i {
            let Some(a) = steps[j].uses else {
                return Some(Refusal::Undeclared(j));
            };
            let res = match shared(a.writes, b.writes) {
                Some(r) => Some(r),
                None => match shared(a.writes, b.reads) {
                    Some(r) => Some(r),
                    None => shared(b.writes, a.reads),
                },
            };
            if let Some(res) = res {
                return Some(Refusal::Shared {
                    earlier: j,
                    later: i,
                    res,
                });
            }
            j += 1;
        }
        i += 1;
    }
    None
}

/// The first of `writes` that `other` holds too (Unknown holds anything).
const fn shared(writes: &[Res], other: &[Res]) -> Option<Res> {
    let mut i = 0;
    while i < writes.len() {
        let mut j = 0;
        while j < other.len() {
            let (w, o) = (writes[i], other[j]);
            if w as u8 == o as u8 || matches!(w, Res::Unknown) {
                return Some(w);
            }
            if matches!(o, Res::Unknown) {
                return Some(o);
            }
            j += 1;
        }
        i += 1;
    }
    None
}
