//! THE MONTH'S SPEND, SAID ONCE: notices to the owner and the paid-sandbox
//! ceiling (docs/sandboxes.md "Spend").
//!
//! * Each time month-to-date spend crosses another USD 50 the owner gets a
//!   ROUTINE NOTICE (`cel inbox notice spend`, in the box's first
//!   workspace): the total, the top spenders and the one command that stops
//!   every paid sandbox. It asks him nothing, so it never counts as needing
//!   him; the month's notices share a group key and read as one entry. Once
//!   it reaches the monthly ceiling - new paid sandboxes refused - root gets
//!   an escalation (`cel inbox send root … --kind escalation`: mail to root
//!   is read when it is an escalation, decision or blocker, never as
//!   status). Each is its own item, so a later one never rolls into an
//!   earlier one left unread. Nothing else routine is sent. What was said
//!   this month is kept in `spend-notices.json`, under a lock, so each
//!   crossing is said exactly once however many processes book spend; a
//!   jump across several steps is one notice for the highest.
//! * The ceiling (`sandbox.monthly_ceiling_usd` in the box config, default
//!   100): at or above it, a new paid sandbox, or the resume of one, is
//!   refused. Running sandboxes are not touched. A ceiling that cannot be read
//!   refuses too.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;

use crate::provider::Any;
use crate::{bail, boxconfig, ledger, paths, receipt, util, Error, Result};

pub const STEP_USD: f64 = 50.0;
pub const CEILING_DEFAULT_USD: f64 = 100.0;
/// The one command that stops every running paid sandbox.
pub const STOP_ALL: &str = "cel sandbox stop --all";

/// `sandbox.monthly_ceiling_usd`, or the default; an error when the file or
/// the value cannot be read.
pub fn ceiling() -> Result<f64> {
    match boxconfig::get("sandbox", "monthly_ceiling_usd")? {
        None => Ok(CEILING_DEFAULT_USD),
        Some(v) => match v.parse::<f64>() {
            Ok(n) if n.is_finite() && n >= 0.0 => Ok(n),
            _ => bail!(
                "sandbox.monthly_ceiling_usd in {} is not a number of dollars: {v:?}",
                boxconfig::path().display()
            ),
        },
    }
}

/// This month's key and everything booked in it.
pub fn month_to_date() -> Result<(String, f64)> {
    let month = util::month_of(util::now());
    let mtd = ledger::month_to_date(&month)?;
    Ok((month, mtd))
}

/// The month's three largest spenders by owner, largest first.
pub fn top_spenders(month: &str) -> Result<Vec<(String, f64)>> {
    let mut by: BTreeMap<String, f64> = BTreeMap::new();
    for e in ledger::read_all()?.into_iter().filter(|e| e.month == month) {
        *by.entry(e.owner).or_default() += e.usd;
    }
    let mut v: Vec<(String, f64)> = by.into_iter().filter(|(_, u)| *u > 0.0).collect();
    v.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    v.truncate(3);
    Ok(v)
}

/// A paid provider may make (or resume) a sandbox only below the ceiling.
pub fn admit(p: &Any, what: &str) -> Result<()> {
    if !p.capabilities().billed {
        return Ok(());
    }
    let ceil = ceiling().map_err(|e| {
        Error(format!(
            "{what} refused: paid sandboxes stop at a monthly ceiling, and it cannot be read: {e}"
        ))
    })?;
    let (_, mtd) = month_to_date()?;
    if mtd >= ceil {
        if let Err(e) = notify() {
            eprintln!("cel sandbox: the ceiling notice was not sent: {e}");
        }
        bail!(
            "{what} refused: month-to-date sandbox spend is USD {mtd:.2}, at the USD {ceil:.2} monthly ceiling. Running sandboxes keep running. To change the ceiling, set sandbox.monthly_ceiling_usd in {}",
            boxconfig::path().display()
        );
    }
    Ok(())
}

#[derive(Debug, Default, Serialize, Deserialize, PartialEq)]
struct Said {
    month: String,
    /// The highest USD 50 step said this month.
    step: u64,
    /// Whether the ceiling notice went.
    ceiling: bool,
}

/// Sends the notice this month's spend now calls for, if any, and returns
/// it. Called whenever spend is booked, and when the ceiling refuses.
pub fn notify() -> Result<Option<String>> {
    fs::create_dir_all(paths::root())?;
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(paths::root().join("spend-notices.lock"))?;
    lock.lock()?;
    let (month, mtd) = month_to_date()?;
    let mut said: Said = fs::read_to_string(paths::notices())
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_default();
    if said.month != month {
        said = Said {
            month: month.clone(),
            ..Said::default()
        };
    }
    let step = (mtd / STEP_USD).floor() as u64;
    let top = top_spenders(&month)?
        .iter()
        .map(|(o, u)| format!("{o} USD {u:.2}"))
        .collect::<Vec<_>>()
        .join(", ");
    let ceil = ceiling().ok();
    let msg = match ceil {
        Some(c) if mtd >= c && !said.ceiling => {
            said.ceiling = true;
            said.step = said.step.max(step);
            let msg = format!(
                "Sandbox spend this month ({month}) reached the USD {c:.0} ceiling: USD {mtd:.2} so far. New paid sandboxes and resumes are refused; running ones keep running. Top spenders: {top}. To stop every running paid sandbox: {STOP_ALL}. To change the ceiling: sandbox.monthly_ceiling_usd in {}.",
                boxconfig::path().display()
            );
            send(&msg, &format!("sandbox-spend-{month}-ceiling"))?;
            msg
        }
        _ if step > said.step => {
            said.step = step;
            let at = step as f64 * STEP_USD;
            let msg = format!(
                "Sandbox spend this month ({month}) passed USD {at:.0}: USD {mtd:.2} so far. Top spenders: {top}. To stop every running paid sandbox: {STOP_ALL}."
            );
            notice(
                &format!("Sandbox spend passed USD {at:.0} this month ({month})"),
                &msg,
                &format!("sandbox-spend-{month}"),
            )?;
            msg
        }
        _ => return Ok(None),
    };
    let tmp = paths::root().join(format!(".spend-notices.{}.tmp", std::process::id()));
    fs::write(&tmp, serde_json::to_string(&said)?)?;
    fs::rename(&tmp, paths::notices())?;
    Ok(Some(msg))
}

/// The owner's mailbox: `root`, in the box's first registered workspace (as
/// the steward addresses it), else `default`.
fn owner_ws() -> String {
    let reg = std::env::var_os("CEL_REGISTRY")
        .filter(|v| !v.is_empty())
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| paths::data_home().join("cel/registry.yaml"));
    let text = fs::read_to_string(reg).unwrap_or_default();
    let mut inside = false;
    for l in text.lines() {
        if !l.starts_with(' ') {
            inside = l.trim_end() == "workspaces:";
            continue;
        }
        if inside && l.starts_with("  ") && !l.starts_with("   ") {
            if let Some((name, _)) = l.trim().split_once(':') {
                let name = name.trim().trim_matches(['"', '\'']);
                if !name.is_empty() {
                    return name.to_string();
                }
            }
        }
    }
    "default".into()
}

/// `cel inbox send root <msg> --kind escalation --fp <fp>`, by this same binary.
pub(crate) fn send(msg: &str, fp: &str) -> Result<()> {
    send_to("root", &owner_ws(), msg, fp)
}

/// A `spend` notice for the owner of the box's first workspace, filed
/// in-process as `cel-sandbox` (cel_inbox::notice): this code path is the
/// sender's proof - the command line takes no sender at all.
fn notice(title: &str, msg: &str, group: &str) -> Result<()> {
    let cwd = std::env::current_dir()
        .map(|p| p.display().to_string())
        .unwrap_or_default();
    let n = cel_inbox::notice::Notice {
        asker: "cel-sandbox",
        kind: "spend",
        title,
        happened: msg,
        group_key: group,
        cwd: &cwd,
    };
    let dir = cel_format::mailbox::inbox_dir();
    fs::create_dir_all(&dir)?;
    if let Err(e) = cel_inbox::notice::file(&dir, &owner_ws(), &n) {
        bail!("cel inbox notice: {e}");
    }
    Ok(())
}

/// A cap warning (receipt::cap_warnings) to the agent in the sandbox, whose
/// mail the relay carries in, and to root.
///
/// Detached: the sends run on a thread of their own, which waits for each
/// `cel inbox send` (so none is left a zombie), and the caller - a model
/// request in the proxy - never waits for them, however slow they are.
pub fn warn_cap(r: &receipt::Receipt, msgs: Vec<String>) {
    if msgs.is_empty() {
        return;
    }
    let (id, agent, ws) = (r.id.clone(), r.agent.clone(), r.workspace.clone());
    let _ = std::thread::Builder::new()
        .name("cap-warning".into())
        .spawn(move || {
            for msg in msgs {
                let fp = format!("sandbox-cap:{id}:{msg}");
                if let Some(a) = &agent {
                    let _ = send_to(a, &ws, &msg, &fp);
                }
                let _ = send(&msg, &fp);
            }
        });
}

fn send_to(to: &str, ws: &str, msg: &str, fp: &str) -> Result<()> {
    let me = std::env::current_exe()?;
    let o = std::process::Command::new(me)
        .args([
            "inbox",
            "send",
            to,
            msg,
            "--from",
            "cel-sandbox",
            "--kind",
            "escalation",
        ])
        .args(["--workspace", ws, "--fp", fp])
        .stdin(std::process::Stdio::null())
        .output()?;
    if !o.status.success() {
        bail!(
            "cel inbox send {to}: {}",
            // `cel inbox` says a refusal on stdout.
            String::from_utf8_lossy(if o.stderr.is_empty() {
                &o.stdout
            } else {
                &o.stderr
            })
            .trim()
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{tmp_home, ENV};

    #[test]
    fn ceiling_defaults_reads_and_fails_closed() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        std::env::remove_var("CEL_CONFIG_FILE");
        assert_eq!(ceiling().unwrap(), CEILING_DEFAULT_USD);
        let f = d.join("cel/config.yaml");
        fs::create_dir_all(f.parent().unwrap()).unwrap();
        fs::write(&f, "sandbox:\n  monthly_ceiling_usd: 250\n").unwrap();
        assert_eq!(ceiling().unwrap(), 250.0);
        fs::write(&f, "sandbox:\n  monthly_ceiling_usd: lots\n").unwrap();
        assert!(ceiling().is_err());
        fs::remove_file(&f).unwrap();
        fs::create_dir(&f).unwrap(); // a folder where the file should be: unreadable
        assert!(ceiling().is_err());
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn top_spenders_by_owner() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        for (o, u) in [("a", 1.0), ("b", 5.0), ("a", 5.0), ("c", 0.5), ("d", 0.1)] {
            ledger::append(&ledger::Entry::new("sbx-x", o, "fake", "compute", u)).unwrap();
        }
        let m = util::month_of(util::now());
        assert_eq!(
            top_spenders(&m).unwrap(),
            vec![("a".into(), 6.0), ("b".into(), 5.0), ("c".into(), 0.5)]
        );
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn owner_mailbox_is_the_first_registered_workspace() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        std::env::remove_var("CEL_REGISTRY");
        assert_eq!(owner_ws(), "default");
        fs::create_dir_all(d.join("cel")).unwrap();
        fs::write(
            d.join("cel/registry.yaml"),
            "workspaces:\n  first:\n    path: /x\n    remote: null\n  second:\n    path: /y\n",
        )
        .unwrap();
        assert_eq!(owner_ws(), "first");
        fs::remove_dir_all(d).unwrap();
    }
}
