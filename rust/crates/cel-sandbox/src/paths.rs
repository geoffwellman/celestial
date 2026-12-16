//! Where sandbox state lives: `${XDG_DATA_HOME:-~/.local/share}/cel/sandbox/`.
//! Host-only: the guard refuses agent writes under it (lib/guard.sh).

use std::path::PathBuf;

/// `${XDG_DATA_HOME:-~/.local/share}`.
pub fn data_home() -> PathBuf {
    std::env::var_os("XDG_DATA_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".local/share")
        })
}

pub fn root() -> PathBuf {
    data_home().join("cel/sandbox")
}

/// What the spend notices have said this month (spend.rs).
pub fn notices() -> PathBuf {
    root().join("spend-notices.json")
}
/// Per-sandbox running-time meters of the daytona adapter (daytona.rs).
pub fn meters() -> PathBuf {
    root().join("meters")
}
/// Short-lived request bodies, 0600 in a 0700 folder, removed after use.
pub fn tmp() -> PathBuf {
    root().join("tmp")
}

pub fn receipts() -> PathBuf {
    root().join("receipts")
}

/// Written once the first pass of this build has put right the receipts the
/// race wrote over (reaper.rs), so no later pass repairs anything.
pub fn race_repair_done() -> PathBuf {
    root().join("race-repair.done")
}
/// The spend ledger, append-only under `flock`.
pub fn spend() -> PathBuf {
    root().join("spend.jsonl")
}
/// The proxy's audit rows, one before every upstream call (and one per refusal).
pub fn audit() -> PathBuf {
    root().join("audit.jsonl")
}
/// Keep-and-alert records from the reaper.
pub fn alerts() -> PathBuf {
    root().join("alerts.jsonl")
}
/// Files a dispatched job brought back.
pub fn results(id: &str) -> PathBuf {
    root().join("results").join(id)
}
/// `<unit>.heartbeat`, touched by each persistent unit's loop; `cel doctor`
/// reads its age.
pub fn heartbeat(unit: &str) -> PathBuf {
    root().join(format!("{unit}.heartbeat"))
}
/// The mail relay's cursors for one sandbox (relay.rs).
pub fn relay(id: &str) -> PathBuf {
    root().join("relay").join(format!("{id}.json"))
}
/// The model link's state for one sandbox (link.rs), read by `cel sandbox
/// status`.
pub fn link(id: &str) -> PathBuf {
    root().join("link").join(format!("{id}.json"))
}
/// Bundles of an agent sandbox's branches that no host checkout took
/// (agentlife.rs).
pub fn saved(id: &str) -> PathBuf {
    root().join("saved").join(id)
}
/// The units' key files (EnvironmentFile=), one per unit.
pub fn keys() -> PathBuf {
    root().join("keys")
}

/// lib/rex.sh `_rex_state`: where the Rex receipts of the box's agents are.
pub fn rex_state() -> PathBuf {
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    if let Some(d) = env("CEL_REX_STATE") {
        return d.into();
    }
    if env("CEL_TESTING").is_some() {
        return PathBuf::from(env("TMPDIR").unwrap_or_else(|| "/tmp".into())).join("cel-rex");
    }
    env("XDG_STATE_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(env("HOME").unwrap_or_default()).join(".local/state"))
        .join("cel/rex")
}
