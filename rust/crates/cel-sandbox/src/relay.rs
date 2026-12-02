//! THE MAIL RELAY (docs/sandboxes.md "Mail"): how an agent inside a sandbox
//! gets its mail and sends its own, with the sandbox never connecting to the
//! host. The lifecycle unit runs one task per live agent sandbox ([`run`]);
//! each pass of a task:
//!
//! 1. DOWN: the host's mailbox for the sandbox's workspace is read from the
//!    relay's own id cursor; every record addressed to the agent (or to
//!    `all`) is put into the sandbox as one batch file, and `cel-agent
//!    relay-in` appends each record the sandbox's inbox does not hold yet.
//!    Only then does the cursor move: a relay that dies in between puts the
//!    same batch again, and nothing lands twice.
//! 2. UP: the sandbox's outbox (`/cel/outbox/<ws>.jsonl`, where its `cel inbox
//!    send` writes) is fetched; each record past the up cursor is appended to
//!    the host's mailbox AS THE AGENT - the sender is stamped from the
//!    receipt, never read from the record - with `via: <sandbox>/<id>` on it,
//!    so a relay that dies after appending finds it there and does not append
//!    it again. The outbox is then cut up to the cursor (`relay-ack`).
//! 3. The agent's last `cel sessions note` is brought up into the receipt.
//!
//! Before its first pass (and after any failure) a task checks the
//! sandbox's `cel-agent` with `cel version --json`: a mailbox protocol this
//! host does not speak, or no working binary at all, gets the host's current
//! `cel-agent` put in again (sha256-checked); if that fails too, the relay
//! refuses that sandbox with the reason in its receipt's note. A failure in
//! one sandbox's task touches no other: each has its own cursor file, its own
//! back-off, and returns errors rather than panicking on anything a sandbox
//! wrote.

use serde::{Deserialize, Serialize};
use std::cmp::Ordering;
use std::path::PathBuf;
use std::time::Duration;

use cel_format::json::Value;
use cel_format::mailbox;
use cel_inbox::send::{self as inbox, Message, Sent};

use crate::provider::{Any, ExecOut};
use crate::receipt::{self, Receipt, SessionNote, State};
use crate::{bail, paths, util, Error, Result};

/// The mailbox protocols this host relays for.
pub const SUPPORTED: &[u32] = &[cel_format::build::MAILBOX_PROTOCOL];
/// Where `cel-agent` lives in a sandbox: `$CEL_ROOT/bin/cel`.
pub const AGENT_PATH: &str = "/cel/bin/cel";
/// The most records carried down in one batch; the rest go next pass.
const BATCH_MAX: usize = 200;
/// The largest outbox fetched; an agent past it is told so in its note.
const OUTBOX_MAX: u64 = 4 << 20;
const NOTE_MAX: u64 = 64 << 10;
/// A message carried up is cut to this many bytes.
const MESSAGE_MAX: usize = 64 << 10;
/// The time allowed each relay step run inside the sandbox.
const STEP: Duration = Duration::from_secs(30);
/// The longest back-off after failures.
const BACKOFF_MAX: Duration = Duration::from_secs(60);

/// Does this sandbox get a relay? A running agent sandbox with an agent name.
pub fn relayable(r: &Receipt) -> bool {
    r.state == State::Running && r.purpose == "agent" && r.agent.is_some()
}

/// The environment an agent sandbox is made with: `cel-agent`'s identity,
/// workspace and folders, and `$CEL_ROOT/bin` first on PATH so the agent's
/// own hooks find it as `cel`.
pub fn sandbox_env(id: &str, agent: &str, ws: &str) -> Vec<(String, String)> {
    [
        ("CEL_ROOT", "/cel"),
        ("CEL_INBOX_DIR", "/cel/inbox"),
        ("CEL_OUTBOX_DIR", "/cel/outbox"),
        ("CEL_INBOX_ME", agent),
        ("CEL_INBOX_WS", ws),
        ("CEL_SANDBOX_ID", id),
        (
            "PATH",
            "/cel/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        ),
    ]
    .iter()
    .map(|(k, v)| (k.to_string(), v.to_string()))
    .collect()
}

/// How often a relay task passes (`CEL_SANDBOX_RELAY_SECS`, default 5).
pub fn every() -> Duration {
    std::env::var("CEL_SANDBOX_RELAY_SECS")
        .ok()
        .and_then(|v| v.parse::<f64>().ok())
        .filter(|s| *s > 0.0)
        .map(Duration::from_secs_f64)
        .unwrap_or(Duration::from_secs(5))
}

/// The host's `cel-agent`: `CEL_SANDBOX_AGENT_BIN`, else the one beside the
/// running `cel` in `~/.local/share/cel/bin/current/`.
pub fn agent_binary() -> PathBuf {
    if let Some(p) = std::env::var_os("CEL_SANDBOX_AGENT_BIN").filter(|v| !v.is_empty()) {
        return PathBuf::from(p);
    }
    paths::root()
        .parent()
        .map(|cel| cel.join("bin/current/cel-agent"))
        .unwrap_or_default()
}

/// The relay's place in each stream, by id: the last host record carried
/// down and the last outbox record carried up.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
struct Cursors {
    down: String,
    up: String,
}

fn load_cursors(r: &Receipt) -> Result<Cursors> {
    match std::fs::read_to_string(paths::relay(&r.id)) {
        Ok(t) => serde_json::from_str(&t).map_err(|e| Error(format!("relay cursor {}: {e}", r.id))),
        // A new sandbox gets the mail sent from the second it was recorded
        // (ids are `<seconds><nanoseconds>`), not the agent name's history.
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Cursors {
            down: format!("{}000000000", r.created_at),
            up: String::new(),
        }),
        Err(e) => Err(e.into()),
    }
}

fn save_cursors(id: &str, c: &Cursors) -> Result<()> {
    let f = paths::relay(id);
    let dir = f.parent().map(PathBuf::from).unwrap_or_default();
    std::fs::create_dir_all(&dir)?;
    let tmp = dir.join(format!(".{id}.{}.tmp", std::process::id()));
    let res =
        std::fs::write(&tmp, serde_json::to_string(c)?).and_then(|_| std::fs::rename(&tmp, &f));
    if res.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    Ok(res?)
}

/// The tests' crash point: with the fake provider only, exits right after
/// `step` and before its cursor is saved.
fn die_after(step: &str) {
    if std::env::var_os("CEL_SANDBOX_FAKE_DIR").is_some()
        && std::env::var("CEL_SANDBOX_RELAY_DIE_AFTER").as_deref() == Ok(step)
    {
        eprintln!("cel sandbox-lifecycle: dying after {step} (CEL_SANDBOX_RELAY_DIE_AFTER)");
        std::process::exit(99);
    }
}

async fn agent(p: &Any, pid: &str, args: &[&str]) -> Result<ExecOut> {
    let mut argv = vec!["./bin/cel".to_string()];
    argv.extend(args.iter().map(|a| a.to_string()));
    p.exec(pid, &argv, "/cel", STEP).await
}

fn failed(what: &str, o: &ExecOut) -> Error {
    let why = if o.stderr.trim().is_empty() {
        o.stdout.trim()
    } else {
        o.stderr.trim()
    };
    let why: String = why.chars().take(300).collect();
    Error(format!("{what} exited {}: {why}", o.exit))
}

/// The mailbox protocol of the sandbox's `cel-agent`.
async fn version(p: &Any, pid: &str) -> Result<u32> {
    let o = agent(p, pid, &["version", "--json"]).await?;
    if o.exit != 0 {
        return Err(failed("cel version --json", &o));
    }
    let v: serde_json::Value = serde_json::from_str(o.stdout.trim())
        .map_err(|_| Error::new("cel version --json did not print a JSON object"))?;
    v["mailbox_protocol"]
        .as_u64()
        .and_then(|n| u32::try_from(n).ok())
        .ok_or_else(|| Error::new("cel version --json names no mailbox_protocol"))
}

/// Puts the host's `cel-agent` in as `$CEL_ROOT/bin/cel` and reads it back:
/// its sha256 must be the host copy's. Returns that sha256.
pub async fn install_agent(p: &Any, pid: &str) -> Result<String> {
    let bin = agent_binary();
    let data = std::fs::read(&bin)
        .map_err(|e| Error(format!("{}: {e} (run cel update)", bin.display())))?;
    let want = util::sha256_hex(&data);
    p.put(pid, AGENT_PATH, &data, 0o755).await?;
    let back = p.get(pid, AGENT_PATH, data.len() as u64).await?;
    let got = util::sha256_hex(&back);
    if got != want {
        bail!("{AGENT_PATH} in the sandbox has sha256 {got}, not the host's {want}");
    }
    Ok(want)
}

/// The version handshake, and the sandbox's relay folders made. A protocol
/// this host does not speak, or no working `cel-agent`, gets the current
/// one put in; one that still does not answer is refused.
pub async fn handshake(p: &Any, pid: &str, ws: &str) -> Result<u32> {
    let v = match version(p, pid).await {
        Ok(v) if SUPPORTED.contains(&v) => v,
        other => {
            let why = match other {
                Ok(v) => format!("it speaks mailbox protocol {v}"),
                Err(e) => e.0,
            };
            install_agent(p, pid).await.map_err(|e| {
                Error(format!(
                    "cel-agent in the sandbox is not usable ({why}), and putting the current one in failed: {e}"
                ))
            })?;
            let v = version(p, pid).await.map_err(|e| {
                Error(format!(
                    "the current cel-agent was put in and does not answer: {e}"
                ))
            })?;
            if !SUPPORTED.contains(&v) {
                bail!(
                    "cel-agent in the sandbox speaks mailbox protocol {v}; this host relays {SUPPORTED:?}: run cel update"
                );
            }
            v
        }
    };
    let prep = p
        .exec(
            pid,
            &[
                "sh".into(),
                "-c".into(),
                "mkdir -p inbox/.relay outbox state && touch \"outbox/$1.jsonl\"".into(),
                "cel-relay".into(),
                ws.into(),
            ],
            "/cel",
            STEP,
        )
        .await?;
    if prep.exit != 0 {
        return Err(failed("making the relay folders", &prep));
    }
    Ok(v)
}

/// What one pass moved.
#[derive(Debug, Default, Serialize, PartialEq)]
pub struct Moved {
    pub down: usize,
    pub up: usize,
}

fn after(id: &Value, cursor: &str) -> bool {
    id.cmp_str(cursor) == Ordering::Greater
}

fn text(v: &Value, k: &str) -> String {
    v.get(k)
        .filter(|x| x.truthy())
        .map(Value::interp)
        .unwrap_or_default()
}

/// One pass of the relay for one sandbox (see the module comment).
pub async fn pass(p: &Any, r: &Receipt, pid: &str) -> Result<Moved> {
    let agent = r
        .agent
        .clone()
        .ok_or_else(|| Error(format!("sandbox {} has no agent to relay for", r.id)))?;
    let ws = r.workspace.clone();
    let dir = mailbox::inbox_dir();
    let mut cur = load_cursors(r)?;
    let mut moved = Moved::default();

    // 1. DOWN.
    let host = mailbox::mailbox_path(&dir, &ws);
    let scan = tokio::task::spawn_blocking(move || mailbox::load(&host, false))
        .await
        .map_err(|e| Error(e.to_string()))??;
    let mine = format!("{}/", r.id);
    let batch: Vec<(String, String)> = scan
        .map(|s| s.entries)
        .unwrap_or_default()
        .into_iter()
        .map(|e| e.value)
        .filter(|v| v.get("id").is_some_and(|i| after(i, &cur.down)))
        .filter(|v| matches!(v.get_str("to"), Some(t) if t == agent || t == "all"))
        .filter(|v| v.get_str("kind") != Some("resolution"))
        .filter(|v| !v.get_str("via").is_some_and(|w| w.starts_with(&mine)))
        .take(BATCH_MAX)
        .map(|v| (text(&v, "id"), v.compact()))
        .collect();
    if let Some((last, _)) = batch.last() {
        let mut body = String::new();
        for (_, l) in &batch {
            body.push_str(l);
            body.push('\n');
        }
        // Ids are digits (docs/mailbox-contract.md); anything else is not a
        // file name to trust.
        let tag = if !last.is_empty() && last.bytes().all(|b| b.is_ascii_digit()) {
            last.as_str()
        } else {
            "batch"
        };
        let name = format!("inbox/.relay/{tag}.jsonl");
        p.put(pid, &format!("/cel/{name}"), body.as_bytes(), 0o644)
            .await?;
        let o = agent_relay(p, pid, &["relay-in", "--dir", "inbox", "--ws", &ws, &name]).await?;
        die_after("down");
        cur.down = last.clone();
        save_cursors(&r.id, &cur)?;
        moved.down = parse_count(&o, "appended");
    }

    // 2. UP.
    let out = p
        .get(pid, &format!("/cel/outbox/{ws}.jsonl"), OUTBOX_MAX)
        .await?;
    let scan = mailbox::scan(&out, 0, 1);
    let start_up = cur.up.clone();
    for e in &scan.entries {
        let v = &e.value;
        let Some(id) = v.get("id").filter(|i| after(i, &cur.up)) else {
            continue;
        };
        let sid = id.interp();
        // An update carries the condition of the item it rolled into.
        let item = if v.get_str("kind") == Some("update") {
            scan.entries
                .iter()
                .map(|o| &o.value)
                .find(|o| o.get("id").is_some() && o.get("id") == v.get("ref"))
        } else {
            Some(v)
        };
        let kind = item.map(|o| text(o, "kind")).unwrap_or_default();
        let kind = if kind.is_empty() || kind == "update" {
            "status".to_string()
        } else {
            kind
        };
        let fp = item.map(|o| text(o, "fp")).unwrap_or_default();
        let to = inbox::recipient(&text(v, "to"));
        if to.is_empty() || !inbox::kind_ok(&kind) {
            eprintln!(
                "cel sandbox-lifecycle: {}: outbox record {sid} skipped (to {:?}, kind {kind:?})",
                r.id,
                text(v, "to")
            );
        } else {
            let mut message = text(v, "message");
            if message.len() > MESSAGE_MAX {
                let mut cut = MESSAGE_MAX;
                while !message.is_char_boundary(cut) {
                    cut -= 1;
                }
                message.truncate(cut);
                message.push_str(" … (cut by the relay)");
            }
            let (from, cwd, via) = (
                agent.clone(),
                format!("sandbox:{}", r.id),
                format!("{}{sid}", mine),
            );
            let (d, w) = (dir.clone(), ws.clone());
            let sent = tokio::task::spawn_blocking(move || {
                inbox::append(
                    &d,
                    &w,
                    &Message {
                        to: &to,
                        from: &from,
                        kind: &kind,
                        message: &message,
                        fp: &fp,
                        cwd: &cwd,
                        pane: "",
                        via: Some(&via),
                    },
                )
            })
            .await
            .map_err(|e| Error(e.to_string()))?
            .map_err(|e| Error(e.trim_end().to_string()))?;
            if !matches!(sent, Sent::Already(_)) {
                moved.up += 1;
            }
            die_after("up");
        }
        cur.up = sid;
        save_cursors(&r.id, &cur)?;
    }
    if cur.up != start_up {
        agent_relay(
            p,
            pid,
            &[
                "relay-ack",
                "--dir",
                "outbox",
                "--ws",
                &ws,
                "--upto",
                &cur.up,
            ],
        )
        .await?;
    }
    if let Some(c) = &scan.corrupt {
        bail!(
            "the outbox has a line that is not a message ({}): nothing after it is carried up",
            mailbox::corrupt_reason(c)
        );
    }

    // 3. The agent's last turn state.
    if let Some(note) = session_note(p, pid).await {
        if r.session.as_ref() != Some(&note) {
            receipt::update(&r.id, |x| {
                x.session = Some(note);
                Ok(())
            })?;
        }
    }
    if moved.down + moved.up > 0 {
        receipt::update(&r.id, |x| {
            x.last_active_at = util::now();
            Ok(())
        })?;
    }
    Ok(moved)
}

async fn agent_relay(p: &Any, pid: &str, args: &[&str]) -> Result<ExecOut> {
    let o = agent(p, pid, args).await?;
    if o.exit != 0 {
        return Err(failed(&format!("cel {}", args[0]), &o));
    }
    Ok(o)
}

fn parse_count(o: &ExecOut, k: &str) -> usize {
    serde_json::from_str::<serde_json::Value>(o.stdout.trim())
        .ok()
        .and_then(|v| v[k].as_u64())
        .unwrap_or(0) as usize
}

/// `$CEL_ROOT/state/session.json`, as `cel sessions note` wrote it; None
/// when there is none or it is not one.
async fn session_note(p: &Any, pid: &str) -> Option<SessionNote> {
    let b = p.get(pid, "/cel/state/session.json", NOTE_MAX).await.ok()?;
    let v: serde_json::Value = serde_json::from_slice(&b).ok()?;
    let status = v["agent_status"].as_str()?;
    if !matches!(status, "idle" | "working" | "blocked") {
        return None;
    }
    Some(SessionNote {
        agent_status: status.into(),
        agent_session: v["agent_session"]
            .as_str()
            .map(|s| s.chars().take(1024).collect()),
        ts: v["ts"].as_u64().unwrap_or(0),
    })
}

async fn one(r: &Receipt, ready: &mut bool) -> Result<Moved> {
    let p = Any::open(&r.provider)?;
    let Some(pid) = r.provider_id.clone() else {
        bail!("sandbox {} has no provider id yet", r.id);
    };
    if !*ready {
        handshake(&p, &pid, &r.workspace).await?;
        *ready = true;
    }
    pass(&p, r, &pid).await
}

/// One sandbox's relay task: passes every [`every`] while the sandbox is a
/// running agent sandbox, and ends when it is not. A failed pass is said in
/// the unit's journal and the receipt's note, and the next waits longer
/// (doubling, at most a minute), with the handshake done again first.
pub async fn run(id: String) {
    let every = every();
    let mut wait = every;
    let mut ready = false;
    loop {
        let r = match receipt::load(&id) {
            Ok(r) if relayable(&r) => r,
            _ => return,
        };
        match one(&r, &mut ready).await {
            Ok(_) => {
                wait = every;
                if r.note.as_deref().is_some_and(|n| n.starts_with("relay: ")) {
                    let _ = receipt::update(&id, |x| {
                        x.note = None;
                        Ok(())
                    });
                }
            }
            Err(e) => {
                ready = false;
                let msg = format!("relay: {e}");
                eprintln!("cel sandbox-lifecycle: {id} {msg}");
                if r.note.as_deref() != Some(msg.as_str()) {
                    let _ = receipt::update(&id, |x| {
                        x.note = Some(msg);
                        Ok(())
                    });
                }
                wait = (wait * 2).min(BACKOFF_MAX);
            }
        }
        tokio::time::sleep(wait).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{sample, tmp_home, ENV};

    #[test]
    fn a_new_sandbox_starts_at_its_own_creation_and_cursors_survive() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let mut r = sample("sbx-r");
        r.created_at = 1_700_000_000;
        let c = load_cursors(&r).unwrap();
        assert_eq!(c.down, "1700000000000000000");
        assert!(after(&Value::str("1700000000000000001"), &c.down));
        assert!(!after(&Value::str("1699999999999999999"), &c.down));
        let c2 = Cursors {
            down: "5".into(),
            up: "7".into(),
        };
        save_cursors(&r.id, &c2).unwrap();
        assert_eq!(load_cursors(&r).unwrap(), c2);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn only_running_agent_sandboxes_are_relayed() {
        let mut r = sample("sbx-a");
        r.state = State::Running;
        assert!(!relayable(&r));
        r.purpose = "agent".into();
        assert!(!relayable(&r));
        r.agent = Some("w1".into());
        assert!(relayable(&r));
        r.state = State::Stopped;
        assert!(!relayable(&r));
    }
}
