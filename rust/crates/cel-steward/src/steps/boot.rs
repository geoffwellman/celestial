//! `gateway_catalog` and `tailnet_binds`: what a boot can leave half-settled.
//!
//! lib/gateway.sh `gateway_catalog_tick` (the model gateway serving fewer
//! models than it did: CLIProxyAPI fetches its catalog only when it starts,
//! so one started before DNS keeps the catalog built into the binary) and
//! lib/steward.sh `tailnet_binds_tick` (no tailnet address, so the services
//! that bind it are on loopback or waiting) decide and act, and keep the
//! record that makes each thing said once; these say it. Each prints one
//! record a line, tab-separated:
//!
//! ```text
//! say <ok|warn|err> <line>        a line for the journal
//! notice <title> <what happened>  the owner's routine `restart` notice
//! mail <title> <text>             the same news for core, in root's mailbox
//! ```
//!
//! A notice is filed in-process as the steward (cel_inbox::notice), in the
//! box's first registered workspace: these are the box's, as a box service's
//! blocker is. The same title while the owner's card is open updates it, so
//! one loss reads as one card. A notice that could not be filed goes to root.

use super::{done, Step};
use crate::say::{err, ok, warn};
use crate::{End, Tick};
use std::path::{Path, PathBuf};

pub(crate) fn gateway_catalog(t: &mut Tick) -> End {
    done(relay(t, "gateway_catalog_tick", "gateway-catalog"))
}

pub(crate) fn tailnet_binds(t: &mut Tick) -> End {
    done(relay(t, "tailnet_binds_tick", "tailnet"))
}

/// THE GATEWAY'S OTHER CALLERS (lib/gateway.sh gateway_callers_tick): once pools are applied, a look an hour, and its mail to core once
/// per apply. A cut apply (pools-applying.json) is looked at on every pass instead, so its mail goes at the next one. Before any apply
/// nothing is started: the records are checked here, so a box that has not applied pays for no bash. The shell decides whether an apply
/// is cut off (nothing holds its lock) or still running, and says nothing for a running one.
pub(crate) fn gateway_callers(t: &mut Tick) -> End {
    let dir = gateway_state_dir();
    if !gateway_pools_applied_in(&dir) && !gateway_pools_applying_in(&dir) {
        return done(Ok(()));
    }
    if !gateway_pools_applying_in(&dir) && !t.state.due("gateway-callers", 3600) {
        return done(Ok(()));
    }
    done(gateway_callers_run(t))
}

/// The look and its mail. The mail is core's: root's mailbox in the first registered workspace, as the other steps mail core. The record
/// that it was sent (gateway_callers_mailed) is written only once the mailbox took it, so a mail that failed is tried again.
pub(crate) fn gateway_callers_run(t: &mut Tick) -> Step<()> {
    let r = t.ask(&["gateway_callers_tick"])?;
    if r.status != 0 {
        warn(&format!(
            "gateway_callers_tick failed (exit {}) - nothing was checked",
            r.status
        ));
    }
    for l in r.out.split('\n') {
        let mut p = l.splitn(4, '\t');
        match (p.next(), p.next(), p.next(), p.next()) {
            (Some("say"), Some("ok"), Some(s), None) => ok(s),
            (Some("say"), Some("warn"), Some(s), None) => warn(s),
            (Some("say"), Some("err"), Some(s), None) => err(s),
            (Some("mail"), Some(applied), Some(title), Some(text)) => {
                let ws = t.first_ws()?;
                if ws.is_empty() {
                    continue;
                }
                let fp = format!("gateway-callers {applied}");
                if t.inbox
                    .send(&ws, "root", "escalation", &fp, &format!("{title}: {text}"))
                {
                    t.ask_quiet(&["gateway_callers_mailed", applied])?;
                }
            }
            _ => {}
        }
    }
    Ok(())
}

/// The gateway's state directory (lib/gateway.sh gateway_state_dir): CEL_GATEWAY_STATE, else $XDG_DATA_HOME/cel/gateway.
fn gateway_state_dir() -> PathBuf {
    match std::env::var_os("CEL_GATEWAY_STATE").filter(|s| !s.is_empty()) {
        Some(s) => PathBuf::from(s),
        None => crate::data_dir().join("cel/gateway"),
    }
}

/// True when the apply has written its record in `dir` (lib/gateway.sh gateway_pools_applied_file). Only the file is stat'ed.
pub(crate) fn gateway_pools_applied_in(dir: &Path) -> bool {
    dir.join("pools-applied.json").is_file()
}

/// True when an apply has written its record and has not finished it (lib/gateway.sh gateway_pools_applying_file): cut off, or still
/// running. Only the file is stat'ed.
pub(crate) fn gateway_pools_applying_in(dir: &Path) -> bool {
    dir.join("pools-applying.json").is_file()
}

fn relay(t: &mut Tick, f: &str, group: &str) -> Step<()> {
    let r = t.ask(&[f])?;
    if r.status != 0 {
        warn(&format!(
            "{f} failed (exit {}) - nothing was checked",
            r.status
        ));
    }
    let mut ws: Option<String> = None;
    for l in r.out.split('\n') {
        let mut p = l.splitn(3, '\t');
        match (p.next(), p.next(), p.next()) {
            (Some("say"), Some("ok"), Some(s)) => ok(s),
            (Some("say"), Some("warn"), Some(s)) => warn(s),
            (Some("say"), Some("err"), Some(s)) => err(s),
            (Some(what @ ("notice" | "mail")), Some(title), Some(happened)) => {
                if ws.is_none() {
                    let names = t.ask_quiet(&["registry_names"])?.out;
                    ws = Some(names.split('\n').next().unwrap_or("").to_string());
                }
                let w = ws.as_deref().unwrap_or("");
                if w.is_empty() {
                    continue;
                }
                if what == "mail" || !notice(t, w, title, happened, group) {
                    t.inbox.send(
                        w,
                        "root",
                        "escalation",
                        "",
                        &format!("steward: {title} - {happened}"),
                    );
                }
            }
            _ => {}
        }
    }
    Ok(())
}

/// The routine `restart` notice, filed in-process as the steward: this code
/// path is the sender's proof, the command line takes no sender. False when
/// it could not be filed.
fn notice(t: &Tick, ws: &str, title: &str, happened: &str, group: &str) -> bool {
    let n = cel_inbox::notice::Notice {
        asker: "steward",
        kind: "restart",
        title,
        happened,
        group_key: group,
        cwd: &cel_inbox::pwd(),
    };
    cel_inbox::notice::file(&t.inbox.dir, ws, &n).is_ok()
}
