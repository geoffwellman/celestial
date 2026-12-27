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
//! 3. The agent's last `cel agent note` is brought up into the receipt.
//! 4. So is its inbox wake's last `cel agent wake` (`wake`, with when the
//!    relay first saw that report), and that the pass happened (`relayed_at`,
//!    at most once a minute): the steward reads both to tell a live wake
//!    from a missing one without calling the provider. A wake.json that
//!    could not be read keeps the last report (it goes stale only if the
//!    reads keep failing); only one that is not there clears it.
//! 5. After a resume, the pass that first sees the agent ready (a heartbeat
//!    from its new runtime, its model link up) records when
//!    (`life.resume.ready_ms`); until then passes come every quarter second.
//!
//! Mail to a stopped agent sandbox's agent is looked for here too
//! ([`mail_waiting`]): the lifecycle unit resumes the sandbox for it
//! (agentlife::wake_on_mail) - after the owner's stop, no mail does.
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
use crate::receipt::{self, Receipt, SessionNote, State, Wake};
use crate::{bail, paths, util, Error, Result};

/// The mailbox protocols this host relays for.
pub const SUPPORTED: &[u32] = &[cel_format::build::MAILBOX_PROTOCOL];
/// Where `cel-agent` lives in a sandbox: `$CEL_ROOT/bin/cel`.
pub const AGENT_PATH: &str = "/cel/bin/cel";
/// The most records carried in one pass, each way; the rest go next pass.
const BATCH_MAX: usize = 200;
/// The most of the outbox read in one pass (`CEL_SANDBOX_RELAY_OUTBOX_MAX`):
/// a larger outbox is read in pieces, never refused whole.
const OUTBOX_MAX: u64 = 1 << 20;
const NOTE_MAX: u64 = 64 << 10;
/// A message carried up is cut to this many bytes.
const MESSAGE_MAX: usize = 64 << 10;
/// Messages one sandbox may send up in an hour
/// (`CEL_SANDBOX_RELAY_UP_PER_HOUR`); past it the relay stops and alerts once.
const UP_PER_HOUR: u64 = 300;
/// How far behind the down cursor each pass looks again (ids are
/// nanoseconds): a bash writer takes its id before the lock, and a clock can
/// step back, so an older id can land after a newer one.
const WINDOW_NS: u128 = 60_000_000_000;
/// The down cursor never passes a record younger than this.
const LAG_NS: u128 = 5_000_000_000;
/// The sent vias kept, newest last.
const SENT_MAX: usize = 2000;
/// The time allowed each relay step run inside the sandbox.
const STEP: Duration = Duration::from_secs(30);
/// The longest back-off after failures.
const BACKOFF_MAX: Duration = Duration::from_secs(60);

/// Does this sandbox get a relay? A running agent sandbox with an agent
/// name - not one started at its provider by someone this host cannot put
/// to the owner (`life.provider_start`): its agent was not started.
pub fn relayable(r: &Receipt) -> bool {
    r.state == State::Running
        && r.purpose == "agent"
        && r.agent.is_some()
        && r.life.provider_start.is_none()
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
        // The image's own PATH (docker/sandbox-base/Dockerfile) behind /cel/bin: Daytona
        // starts the agent with this environment, not the image's, so cargo and the
        // agent's pip scripts are named here too, with the Rust homes beside them.
        (
            "PATH",
            "/cel/bin:/home/agent/.local/bin:/home/daytona/.local/bin:/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        ),
        ("RUSTUP_HOME", "/usr/local/rustup"),
        ("CARGO_HOME", "/usr/local/cargo"),
        ("LANG", "C.UTF-8"),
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
    /// Ids carried down within the window behind `down`.
    #[serde(default)]
    down_seen: Vec<String>,
    up: String,
    /// The vias appended to the host's mailbox, newest last (at most
    /// SENT_MAX): a host prune that removed one never lets it be sent again.
    #[serde(default)]
    up_sent: Vec<String>,
    /// The hour (unix hours) `hour_sent` counts in.
    #[serde(default)]
    hour: u64,
    #[serde(default)]
    hour_sent: u64,
}

fn load_cursors(r: &Receipt) -> Result<Cursors> {
    match std::fs::read_to_string(paths::relay(&r.id)) {
        Ok(t) => serde_json::from_str(&t).map_err(|e| Error(format!("relay cursor {}: {e}", r.id))),
        // A new sandbox gets the mail sent from the second it was recorded
        // (ids are `<seconds><nanoseconds>`), not the agent name's history.
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Cursors {
            down: format!("{}000000000", r.created_at),
            ..Cursors::default()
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

fn env_num(k: &str, default: u64) -> u64 {
    std::env::var(k)
        .ok()
        .and_then(|v| v.parse().ok())
        .filter(|n| *n > 0)
        .unwrap_or(default)
}

/// An id as a number (`<seconds><nanoseconds>`); None for anything else.
fn id_num(s: &str) -> Option<u128> {
    (!s.is_empty() && s.len() <= 30 && s.bytes().all(|b| b.is_ascii_digit()))
        .then(|| s.parse().ok())
        .flatten()
}

/// Where the down cursor goes after a pass that carried every candidate:
/// up to the newest id carried, never back, and never within LAG_NS of now.
fn next_down(cur: u128, newest: u128, now_ns: u128) -> u128 {
    cur.max(newest.min(now_ns.saturating_sub(LAG_NS)))
}

/// The lowest id a pass looks at, exclusive: WINDOW_NS behind the cursor,
/// but never before the second the sandbox was recorded - mail sent before
/// it existed is not its own.
fn down_floor(cur: u128, created_at: u64) -> u128 {
    cur.saturating_sub(WINDOW_NS)
        .max(u128::from(created_at) * 1_000_000_000)
}

fn alert_once(r: &Receipt, pid: &str, kind: &str, msg: &str) {
    let _ = crate::alert::raise(kind, &r.provider, pid, Some(&r.id), msg);
}

/// The host's mail the next pass would carry down: to the agent (and to
/// `all` when `everyone`), not a resolution, not the sandbox's own, past
/// the window behind the cursor and not carried yet; `(id, line)`.
fn down_candidates(
    entries: Vec<Value>,
    r: &Receipt,
    cur: &Cursors,
    agent: &str,
    everyone: bool,
) -> Vec<(String, String)> {
    let mine = format!("{}/", r.id);
    let cur_num = id_num(&cur.down);
    let floor = cur_num.map(|c| down_floor(c, r.created_at));
    let fresh = |id: &str| match (id_num(id), floor) {
        (Some(n), Some(f)) => n > f,
        _ => after(&Value::str(id), &cur.down),
    };
    entries
        .into_iter()
        .filter(|v| matches!(v.get_str("to"), Some(t) if t == agent || (everyone && t == "all")))
        .filter(|v| v.get_str("kind") != Some("resolution"))
        .filter(|v| !v.get_str("via").is_some_and(|w| w.starts_with(&mine)))
        .map(|v| (text(&v, "id"), v.compact()))
        .filter(|(id, _)| !id.is_empty() && fresh(id) && !cur.down_seen.contains(id))
        .collect()
}

/// The newest mail to this agent, by name, waiting on the host for its
/// relay to carry down (its id), or None (agentlife::wake_on_mail; mail to
/// `all` waits for the next resume).
pub async fn mail_waiting(r: &Receipt) -> Result<Option<String>> {
    let agent = r
        .agent
        .clone()
        .ok_or_else(|| Error(format!("sandbox {} has no agent", r.id)))?;
    let cur = load_cursors(r)?;
    let (mail, ws) = (host_mailboxes(), r.workspace.clone());
    let scan = tokio::task::spawn_blocking(move || mail.look(&ws))
        .await
        .map_err(|e| Error(e.to_string()))??;
    let entries = scan
        .map(|s| s.entries.into_iter().map(|e| e.value).collect())
        .unwrap_or_default();
    Ok(down_candidates(entries, r, &cur, &agent, false)
        .pop()
        .map(|(id, _)| id))
}

/// When the host's mailbox for `ws` last changed; None when it has none.
pub fn mailbox_mtime(ws: &str) -> Option<std::time::SystemTime> {
    host_mailboxes().changed(ws)
}

/// The host's mailboxes: its inbox.
fn host_mailboxes() -> Box<dyn cel_format::mailboxes::Mailboxes> {
    cel_format::mailboxes::open(&mailbox::inbox_dir())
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
    let now_ns = u128::from(util::now()) * 1_000_000_000;

    // 1. DOWN: everything after the window behind the cursor that was not
    // carried yet; the sandbox's own inbox skips an id it holds.
    let (mail, host_ws) = (host_mailboxes(), ws.clone());
    let scan = tokio::task::spawn_blocking(move || mail.look(&host_ws))
        .await
        .map_err(|e| Error(e.to_string()))??;
    let mine = format!("{}/", r.id);
    let cur_num = id_num(&cur.down);
    let entries = scan
        .map(|s| s.entries.into_iter().map(|e| e.value).collect())
        .unwrap_or_default();
    let candidates = down_candidates(entries, r, &cur, &agent, true);
    let whole = candidates.len() <= BATCH_MAX;
    let batch = &candidates[..candidates.len().min(BATCH_MAX)];
    if let Some((last, _)) = batch.last() {
        let mut body = String::new();
        for (_, l) in batch {
            body.push_str(l);
            body.push('\n');
        }
        // Ids are digits (docs/mailbox-contract.md); anything else is not a
        // file name to trust.
        let tag = if id_num(last).is_some() {
            last.as_str()
        } else {
            "batch"
        };
        let name = format!("inbox/.relay/{tag}.jsonl");
        p.put(pid, &format!("/cel/{name}"), body.as_bytes(), 0o644)
            .await?;
        let o = agent_relay(p, pid, &["relay-in", "--dir", "inbox", "--ws", &ws, &name]).await?;
        die_after("down");
        moved.down = parse_count(&o, "appended");
        cur.down_seen.extend(batch.iter().map(|(id, _)| id.clone()));
    }
    // A pass that carried every candidate moves the cursor (never within
    // LAG_NS of now); one cut short by BATCH_MAX leaves it for the next.
    if whole {
        let newest = batch.iter().filter_map(|(id, _)| id_num(id)).max();
        if let (Some(c), Some(n)) = (cur_num, newest) {
            cur.down = next_down(c, n, now_ns).to_string();
        }
    }
    if let Some(c) = id_num(&cur.down) {
        let f = down_floor(c, r.created_at);
        cur.down_seen.retain(|id| id_num(id).is_none_or(|n| n > f));
    }
    save_cursors(&r.id, &cur)?;

    // 2. UP: the outbox, read in pieces of at most OUTBOX_MAX.
    let max = env_num("CEL_SANDBOX_RELAY_OUTBOX_MAX", OUTBOX_MAX);
    let o = p
        .exec(
            pid,
            &[
                "sh".into(),
                "-c".into(),
                r#"f="outbox/$1.jsonl"; [ -f "$f" ] || : >"$f"; wc -c <"$f"; head -c "$2" "$f""#
                    .into(),
                "cel-relay".into(),
                ws.clone(),
                max.to_string(),
            ],
            "/cel",
            STEP,
        )
        .await?;
    if o.exit != 0 {
        return Err(failed("reading the outbox", &o));
    }
    let (size, out) = o.stdout.split_once('\n').unwrap_or(("0", ""));
    let oversize = size.trim().parse::<u64>().unwrap_or(0) > max;
    if oversize {
        alert_once(r, pid, "outbox_over_limit", &format!(
            "sandbox {} (agent {agent}) has an outbox of {} bytes, over {max}: it is carried up in pieces and lines over the relay's limit are cut",
            r.id, size.trim()
        ));
    }
    let scan = mailbox::scan(out.as_bytes(), 0, 1);
    let start_up = cur.up.clone();
    let per_hour = env_num("CEL_SANDBOX_RELAY_UP_PER_HOUR", UP_PER_HOUR);
    let hour = util::now() / 3600;
    if cur.hour != hour {
        cur.hour = hour;
        cur.hour_sent = 0;
    }
    let mut taken = 0;
    for e in &scan.entries {
        let v = &e.value;
        let Some(id) = v.get("id").filter(|i| after(i, &cur.up)) else {
            continue;
        };
        if taken >= BATCH_MAX {
            break;
        }
        taken += 1;
        let sid = id.interp();
        let via = format!("{mine}{sid}");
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
        if cur.up_sent.contains(&via) {
            // already on the host (a pass that stopped before its cursor moved)
        } else {
            if cur.hour_sent >= per_hour {
                alert_once(r, pid, "relay_budget", &format!(
                    "sandbox {} (agent {agent}) sent {per_hour} messages this hour: the rest wait for the next hour",
                    r.id
                ));
                break;
            }
            let mut message = text(v, "message");
            if message.len() > MESSAGE_MAX {
                let mut cut = MESSAGE_MAX;
                while !message.is_char_boundary(cut) {
                    cut -= 1;
                }
                message.truncate(cut);
                message.push_str(" … (cut by the relay)");
            }
            let (from, cwd, via2) = (agent.clone(), format!("sandbox:{}", r.id), via.clone());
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
                        via: Some(&via2),
                    },
                )
            })
            .await
            .map_err(|e| Error(e.to_string()))?
            .map_err(|e| Error(e.trim_end().to_string()))?;
            if !matches!(sent, Sent::Already(_)) {
                moved.up += 1;
                cur.hour_sent += 1;
            }
            die_after("up");
            cur.up_sent.push(via);
            let n = cur.up_sent.len();
            if n > SENT_MAX {
                cur.up_sent.drain(..n - SENT_MAX);
            }
        }
        cur.up = sid;
        save_cursors(&r.id, &cur)?;
    }
    if cur.up != start_up || oversize {
        let upto = if cur.up.is_empty() {
            "0".to_string()
        } else {
            cur.up.clone()
        };
        agent_relay(
            p,
            pid,
            &["relay-ack", "--dir", "outbox", "--ws", &ws, "--upto", &upto],
        )
        .await?;
    }
    if let Some(c) = &scan.corrupt {
        bail!(
            "the outbox has a line that is not a message ({}): nothing after it is carried up",
            mailbox::corrupt_reason(c)
        );
    }

    // 3. The agent's last turn state, when this host first saw it, and its
    // lost-link wake (agentlife::note_turn).
    let note = session_note(p, pid).await;
    crate::agentlife::note_turn(
        &r.id,
        note,
        util::now(),
        crate::link::is_up(&r.id),
        crate::agentlife::send_mail,
    )
    .await?;
    // 4. The inbox wake, and this pass. A wake that could not be read this
    // pass keeps the last one: only a wake.json that is not there clears it.
    let now = util::now();
    let wake = next_wake(r.wake.as_ref(), wake_note(p, pid).await, now);
    if wake.is_some() || now.saturating_sub(r.relayed_at) >= RELAYED_EVERY {
        receipt::update(&r.id, |x| {
            x.relayed_at = now;
            if let Some(w) = &wake {
                x.wake = w.clone();
            }
            Ok(())
        })?;
    }
    // 5. After a resume, the moment the agent is ready (agentlife::ready).
    if resume_pending(r) {
        let cur = receipt::load(&r.id)?;
        if crate::agentlife::ready(&cur) {
            let at = crate::agentlife::now_ms();
            receipt::update(&r.id, |x| {
                if let Some(res) = x.life.resume.as_mut().filter(|res| res.ready_ms == 0) {
                    res.ready_ms = at;
                }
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

/// How often a pass that changes nothing still says it happened (seconds).
const RELAYED_EVERY: u64 = 60;

/// `$CEL_ROOT/state/wake.json`, as `cel agent wake` wrote it: its state
/// and the sandbox's time. None only when there is no such file; a read that
/// failed, or a file that is not a report (`cel agent wake` writes only
/// these three states), is an error.
async fn wake_note(p: &Any, pid: &str) -> Result<Option<(String, u64)>> {
    let Some(b) = p.get_if_any(pid, "/cel/state/wake.json", NOTE_MAX).await? else {
        return Ok(None);
    };
    let v: serde_json::Value = serde_json::from_slice(&b)?;
    let state = v["state"].as_str().unwrap_or("");
    if !matches!(state, "watching" | "deaf" | "off") {
        bail!("state/wake.json is not an inbox wake's report");
    }
    Ok(Some((state.into(), v["ts"].as_u64().unwrap_or(0))))
}

/// What a pass makes of the receipt's `wake`: None to leave it as it is,
/// else its new value. A read error leaves it (one failed read must not read
/// as a wake that stopped reporting; a lasting one shows as a report that
/// goes stale); a definite absence clears it; a new report replaces it,
/// seen `now`.
fn next_wake(
    last: Option<&Wake>,
    read: Result<Option<(String, u64)>>,
    now: u64,
) -> Option<Option<Wake>> {
    match read {
        Err(_) => None,
        Ok(None) => last.map(|_| None),
        Ok(Some((state, ts))) => {
            if last.is_some_and(|w| w.state == state && w.ts == ts) {
                None
            } else {
                Some(Some(Wake {
                    state,
                    ts,
                    seen_at: now,
                }))
            }
        }
    }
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

/// The longest error message a relay keeps (cel-agent cuts it the same way).
const ERROR_KEEP: usize = 300;

/// `$CEL_ROOT/state/session.json`, as `cel agent note` wrote it; None
/// when there is none or it is not one. An error turn keeps its message.
async fn session_note(p: &Any, pid: &str) -> Option<SessionNote> {
    let b = p.get(pid, "/cel/state/session.json", NOTE_MAX).await.ok()?;
    let v: serde_json::Value = serde_json::from_slice(&b).ok()?;
    let status = v["agent_status"].as_str()?;
    if !matches!(status, "idle" | "working" | "blocked" | "error") {
        return None;
    }
    Some(SessionNote {
        agent_status: status.into(),
        agent_session: v["agent_session"]
            .as_str()
            .map(|s| s.chars().take(1024).collect()),
        ts: v["ts"].as_u64().unwrap_or(0),
        error: v["agent_error"]
            .as_str()
            .filter(|_| status == "error")
            .map(|s| s.chars().take(ERROR_KEEP).collect()),
        seen_at: 0,
    })
}

async fn one(r: &Receipt, ready: &mut bool) -> Result<Moved> {
    let p = Any::of(r)?;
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
/// running agent sandbox, and ends when it is not. A failed pass asks the
/// provider whether the sandbox is stopped (reaper::check_stopped): if so
/// it is recorded so and the task ends. Otherwise the failure is said in
/// the unit's journal and the receipt's note, and the next pass waits
/// longer (doubling, at most a minute), with the handshake done again first.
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
                // Stopped at its provider: recorded, and left alone until
                // it runs again (its supervisor starts a relay then).
                if crate::reaper::check_stopped(&r).await {
                    return;
                }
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
        // Waiting for a resumed agent to be ready: passes come quicker, so
        // its time to ready is measured to a quarter second.
        let nap = if resume_pending(&r) && wait == every {
            wait.min(Duration::from_millis(250))
        } else {
            wait
        };
        tokio::time::sleep(nap).await;
    }
}

/// A resume whose agent is not ready yet, asked for in the last two minutes.
fn resume_pending(r: &Receipt) -> bool {
    r.life.resume.as_ref().is_some_and(|x| {
        x.ready_ms == 0 && crate::agentlife::now_ms().saturating_sub(x.started_ms) < 120_000
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A lane's shell finds cargo and rustc with no export: PATH names the cargo folder and
    /// the Rust homes are set (b161).
    #[test]
    fn an_agent_sandbox_finds_cargo_and_has_the_rust_homes() {
        let env: std::collections::HashMap<_, _> =
            sandbox_env("id", "agent", "ws").into_iter().collect();
        let path = &env["PATH"];
        assert!(path.starts_with("/cel/bin:"), "{path}");
        assert!(
            path.split(':').any(|d| d == "/usr/local/cargo/bin"),
            "{path}"
        );
        assert_eq!(env["RUSTUP_HOME"], "/usr/local/rustup");
        assert_eq!(env["LANG"], "C.UTF-8");
        assert_eq!(env["CARGO_HOME"], "/usr/local/cargo");
    }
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
            up_sent: vec!["sbx-r/7".into()],
            ..Cursors::default()
        };
        save_cursors(&r.id, &c2).unwrap();
        assert_eq!(load_cursors(&r).unwrap(), c2);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn the_down_cursor_lags_and_never_moves_back() {
        let now = 1_000_000_000_000_000_000u128;
        // a record within LAG_NS of now holds the cursor below it
        assert_eq!(next_down(10, now - 1, now), now - LAG_NS);
        assert_eq!(next_down(10, 50, now), 50);
        assert_eq!(next_down(70, 50, now), 70);
        assert_eq!(
            id_num("1700000000123456789"),
            Some(1_700_000_000_123_456_789)
        );
        assert_eq!(id_num("../x"), None);
    }

    #[test]
    fn the_down_window_never_reaches_before_the_sandbox() {
        let made = 1_700_000_000u64;
        let made_ns = u128::from(made) * 1_000_000_000;
        // a new sandbox: the window stops at its creation, not 60 s before
        assert_eq!(down_floor(made_ns, made), made_ns);
        assert_eq!(down_floor(made_ns + 5, made), made_ns);
        // later on, the window is the full WINDOW_NS behind the cursor
        let later = made_ns + 2 * WINDOW_NS;
        assert_eq!(down_floor(later, made), later - WINDOW_NS);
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

    fn w(state: &str, ts: u64, seen_at: u64) -> Wake {
        Wake {
            state: state.into(),
            ts,
            seen_at,
        }
    }

    #[test]
    fn a_wake_that_cannot_be_read_keeps_the_last_and_only_an_absent_one_clears_it() {
        let last = w("watching", 100, 1_000);
        // A read that failed: the last report stays as it was, first seen
        // when it was - one bad pass never reads as "deaf".
        assert_eq!(
            next_wake(Some(&last), Err(Error::new("get failed (injected)")), 2_000),
            None
        );
        // No wake.json at all: cleared.
        assert_eq!(next_wake(Some(&last), Ok(None), 2_000), Some(None));
        assert_eq!(next_wake(None, Ok(None), 2_000), None);
        // A new report replaces it, seen now.
        assert_eq!(
            next_wake(Some(&last), Ok(Some(("deaf".into(), 160))), 2_000),
            Some(Some(w("deaf", 160, 2_000)))
        );
        assert_eq!(
            next_wake(None, Ok(Some(("watching".into(), 160))), 2_000),
            Some(Some(w("watching", 160, 2_000)))
        );
        // The same report again: unchanged, still first seen at 1_000.
        assert_eq!(
            next_wake(Some(&last), Ok(Some(("watching".into(), 100))), 2_000),
            None
        );
    }

    #[test]
    fn the_wake_read_tells_a_failed_read_from_an_absent_file() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let fake = d.join("fake");
        let pid = "fake-sbx-wake";
        let state = fake.join(pid).join("root/cel/state");
        std::fs::create_dir_all(&state).unwrap();
        std::fs::write(
            fake.join(pid).join("meta.json"),
            r#"{"labels":{},"state":"running"}"#,
        )
        .unwrap();
        std::env::set_var("CEL_SANDBOX_FAKE_DIR", &fake);
        let p = Any::open("fake").unwrap();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let read = || rt.block_on(wake_note(&p, pid));
        // No file: a definite absence.
        assert!(matches!(read(), Ok(None)));
        std::fs::write(state.join("wake.json"), r#"{"state":"watching","ts":7}"#).unwrap();
        assert_eq!(read().unwrap(), Some(("watching".to_string(), 7)));
        // A read that fails is an error, never an absent file.
        std::env::set_var("CEL_SANDBOX_FAKE_FAIL", "get");
        assert!(read().is_err());
        std::env::remove_var("CEL_SANDBOX_FAKE_FAIL");
        // Nor is a report that is not one (torn, or a state it never writes).
        std::fs::write(state.join("wake.json"), r#"{"state":"watch"#).unwrap();
        assert!(read().is_err());
        std::fs::write(state.join("wake.json"), r#"{"state":"asleep","ts":8}"#).unwrap();
        assert!(read().is_err());
        std::env::remove_var("CEL_SANDBOX_FAKE_DIR");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_turn_that_ended_on_an_error_keeps_its_message_and_only_that_one() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let fake = d.join("fake");
        let pid = "fake-sbx-turn";
        let state = fake.join(pid).join("root/cel/state");
        std::fs::create_dir_all(&state).unwrap();
        std::fs::write(
            fake.join(pid).join("meta.json"),
            r#"{"labels":{},"state":"running"}"#,
        )
        .unwrap();
        std::env::set_var("CEL_SANDBOX_FAKE_DIR", &fake);
        let p = Any::open("fake").unwrap();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let read = || rt.block_on(session_note(&p, pid));
        let write = |s: String| std::fs::write(state.join("session.json"), s).unwrap();
        write(r#"{"agent_status":"error","agent_error":"Connection error.","ts":9}"#.into());
        let n = read().unwrap();
        assert_eq!(n.agent_status, "error");
        assert_eq!(n.error.as_deref(), Some("Connection error."));
        assert_eq!(n.ts, 9);
        // A message on a turn that did not end on an error is not kept.
        write(r#"{"agent_status":"idle","agent_error":"Connection error.","ts":10}"#.into());
        assert_eq!(read().unwrap().error, None);
        // A long message is cut to what the receipt keeps.
        write(format!(
            r#"{{"agent_status":"error","agent_error":"{}","ts":11}}"#,
            "x".repeat(400)
        ));
        assert_eq!(read().unwrap().error.unwrap().chars().count(), ERROR_KEEP);
        // Not a turn state at all: no note.
        write(r#"{"agent_status":"asleep","ts":12}"#.into());
        assert!(read().is_none());
        // The same turn seen again is the same turn: what this host first saw is kept.
        write(r#"{"agent_status":"error","agent_error":"Connection error.","ts":9}"#.into());
        let a = read().unwrap();
        assert!(a.same_turn(&SessionNote {
            seen_at: 500,
            ..a.clone()
        }));
        assert!(!a.same_turn(&SessionNote {
            ts: 10,
            ..a.clone()
        }));
        std::env::remove_var("CEL_SANDBOX_FAKE_DIR");
        std::fs::remove_dir_all(d).unwrap();
    }
}
