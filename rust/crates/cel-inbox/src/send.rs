//! `cel inbox send`.

use crate::ident::{alias_norm, env, Ctx};
use crate::mail;
use crate::{die, ok_line, sys, warn_line, Arg, Args};
use cel_format::json::Value;
use cel_format::mailbox::{self, Scan};
use cel_format::time::{id_now, iso_now};
use std::path::Path;

/// The ids of every OPEN item carrying condition key `fp` (from `from` to
/// `to` when given), oldest first. Resolved items do not count: a condition
/// that came back is news again.
pub fn open_fp_ids(scan: &Scan, fp: &str, from: &str, to: &str) -> Vec<String> {
    if fp.is_empty() {
        return Vec::new();
    }
    let done: Vec<&Value> = scan
        .entries
        .iter()
        .filter(|e| e.value.get_str("kind") == Some("resolution"))
        .filter_map(|e| e.value.get("ref"))
        .collect();
    scan.entries
        .iter()
        .map(|e| &e.value)
        .filter(|m| {
            m.get("fp").map_or(Value::str(""), |v| {
                if v.truthy() {
                    v.clone()
                } else {
                    Value::str("")
                }
            }) == Value::str(fp)
        })
        .filter(|m| !matches!(m.get_str("kind"), Some("update" | "resolution")))
        .filter(|m| from.is_empty() || m.get_str("from") == Some(from))
        .filter(|m| to.is_empty() || m.get_str("to") == Some(to))
        .filter(|m| !done.iter().any(|d| Some(*d) == m.get("id")))
        .filter_map(|m| m.get("id").filter(|v| v.truthy()).map(Value::interp))
        .collect()
}

/// THE RECIPIENT IS NORMALISED THE SAME WAY IT NORMALISES ITSELF.
pub fn recipient(t: &str) -> String {
    match t {
        "all" => "all".to_string(),
        // Core's pane is named core but its mailbox is root.
        "core" => "root".to_string(),
        t => alias_norm(t),
    }
}

/// The kinds a sender may give.
pub fn kind_ok(kind: &str) -> bool {
    matches!(
        kind,
        "status" | "escalation" | "decision" | "blocked" | "owner"
    )
}

/// One message to append.
pub struct Message<'a> {
    pub to: &'a str,
    pub from: &'a str,
    pub kind: &'a str,
    pub message: &'a str,
    pub fp: &'a str,
    pub cwd: &'a str,
    pub pane: &'a str,
    /// Set by the host's sandbox relay: `<sandbox>/<the outbox record's id>`,
    /// carried on the record so a relay that restarts after appending finds
    /// it there and never appends the same message twice.
    pub via: Option<&'a str>,
}

/// What became of a message.
pub enum Sent {
    /// A new item, with its id.
    New(String),
    /// An update rolled into the open item with this id.
    RolledUp(String),
    /// Its `via` was already there: nothing was written (the record's id).
    Already(String),
}

/// Appends one message to `<dir>/<ws>.jsonl` under the mailbox lock (and,
/// for mail that can roll into a `cel decide` question, decide's lock
/// first): an update of the open item carrying the same condition key, or a
/// new item. Err is the line for stderr. Reports about the mailbox (corrupt,
/// unreadable) are said on stderr, as `cel inbox send` says them.
pub fn append(dir: &Path, ws: &str, m: &Message) -> Result<Sent, String> {
    append_as(dir, ws, m, true)
}

/// [`append`] saying nothing about the mailbox: `cel inbox send ...
/// >/dev/null 2>&1`, as the steward sent.
pub fn append_quiet(dir: &Path, ws: &str, m: &Message) -> Result<Sent, String> {
    append_as(dir, ws, m, false)
}

fn append_as(dir: &Path, ws: &str, m: &Message, report: bool) -> Result<Sent, String> {
    // ONE OPEN ITEM PER CONDITION: the lookup and the append hold one lock.
    // Mail to the owner (and any decision) can roll into a `cel decide`
    // question, which decide checks under <ws>.decide.lock: take it first.
    let _decide = (m.to == "owner" || m.kind == "decision").then(|| mail::decide_lock(dir, ws));
    let mail = cel_format::mailboxes::open(dir);
    let path = mail.path(ws);
    let mb = mail
        .hold(ws)
        .map_err(|e| format!("cel inbox send: {}: {e}\n", path.display()))?;
    let id = id_now();
    // An unknown roll-up target (a corrupt mailbox, said on stderr) opens a
    // new item rather than dropping the message.
    let mut r = String::new();
    if !m.fp.is_empty() || m.via.is_some() {
        match mb.load() {
            Ok(s) => {
                if let Some(via) = m.via {
                    let seen = s
                        .entries
                        .iter()
                        .find(|e| e.value.get_str("via") == Some(via));
                    if let Some(e) = seen {
                        let id = e.value.get("id").map(Value::interp).unwrap_or_default();
                        return Ok(Sent::Already(id));
                    }
                }
                if !m.fp.is_empty() {
                    if let Some(c) = &s.corrupt {
                        if report {
                            mail::corrupt_report(&path, c);
                        }
                    } else if let Some(last) = open_fp_ids(&s, m.fp, m.from, m.to).pop() {
                        r = last;
                    }
                }
            }
            Err(e) if report => {
                sys::err(format!("cel inbox send: {}: {e}\n", path.display()).as_bytes())
            }
            Err(_) => {}
        }
    }
    let ts = iso_now();
    let (mut line, sent) = if !r.is_empty() {
        let l = mailbox::update(&id, &ts, m.to, m.from, &r, m.message);
        (l, Sent::RolledUp(r))
    } else {
        let l = mailbox::new_item(
            &id, &ts, m.to, m.from, m.kind, m.message, m.cwd, m.pane, m.fp,
        );
        (l, Sent::New(id))
    };
    if let Some(via) = m.via {
        line.set("via", Value::str(via));
    }
    mb.append(&line.compact())
        .map_err(|e| format!("cel inbox send: {}: {e}\n", path.display()))?;
    Ok(sent)
}

pub(crate) fn send(ctx: &Ctx, args: &[String]) -> i32 {
    if args.len() < 2 {
        return die(
            "usage: cel inbox send <to> <message> [--from x] [--kind status|escalation] [--fp key]",
        );
    }
    let to = recipient(&args[0]);
    let message = args[1].as_str();
    // A text taken from a file still being written comes as an empty string.
    // Sent, it wakes its reader for nothing, and neither side knows.
    if message.trim().is_empty() {
        return die("cel inbox send: the message is empty - nothing was sent");
    }
    let mut a = Args::new("send", &args[2..]);
    let (mut from, mut ws, mut kind, mut fp) = ("", "", "status", "");
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag(f @ ("--from" | "--workspace" | "--kind" | "--fp")) => {
                let v = match a.value(f) {
                    Ok(v) => v,
                    Err(rc) => return rc,
                };
                match f {
                    "--from" => from = v,
                    "--workspace" => ws = v,
                    "--kind" => kind = v,
                    _ => fp = v,
                }
            }
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if !kind_ok(kind) {
        return die(&format!(
            "cel inbox send: --kind must be status, escalation, decision, blocked or owner (got '{kind}')"
        ));
    }
    // Inside a sandbox the outbox is the one workspace's: the relay carries
    // nothing else up.
    if let Some(own) = ctx.sandbox_ws() {
        if !ws.is_empty() && ws != own {
            return die(&format!(
                "cel inbox send: inside a sandbox mail goes through its own workspace ({own}), not '{ws}'"
            ));
        }
    }
    if to == "root" && kind == "status" {
        sys::err(
            warn_line(
                "status to root is not read by anyone; the PRs and cel fleet already carry it",
            )
            .as_bytes(),
        );
    }
    let ws = ctx.ws(ws);
    let from = match ctx.signer("send", from) {
        Ok(f) => f,
        Err(e) => return die(&e),
    };
    let pane = env("HERDR_PANE_ID").unwrap_or_default();
    let m = Message {
        to: &to,
        from: &from,
        kind,
        message,
        fp,
        cwd: &ctx.pwd,
        pane: &pane,
        via: None,
    };
    // WHERE IT WENT is said: a send into a mailbox nobody reads must not look
    // like a send. Inside a sandbox that is the outbox the relay carries up.
    let label = match ctx.sandbox_ws() {
        Some(_) => "outbox",
        None => "mailbox",
    };
    let place = format!(
        "{label} {}",
        cel_format::mailboxes::open(&ctx.out).path(&ws).display()
    );
    let (said, printed) = match append(&ctx.out, &ws, &m) {
        Ok(Sent::RolledUp(r)) => (format!("rolled up into {r} for {to} in {ws}, {place}"), r),
        Ok(Sent::New(id) | Sent::Already(id)) => (format!("queued for {to} in {ws}, {place}"), id),
        Err(e) => {
            sys::err(e.as_bytes());
            return 1;
        }
    };
    sys::err(ok_line(&said).as_bytes());
    sys::out(format!("{printed}\n").as_bytes());
    0
}

/// `cel inbox append --workspace w`: records a caller formed itself (`cel
/// decide`'s questions, answers, confirmations), one JSON object per line on
/// stdin, appended exactly as given in ONE write under the mailbox lock - a
/// pending migration is finished first, as for every writer. Lines that
/// must land together (a question and the resolution of the one it
/// supersedes) are one call. A line that is not a JSON object, or no line,
/// is refused and nothing is written.
pub(crate) fn append_records(ctx: &Ctx, args: &[String]) -> i32 {
    use std::io::Read;
    let mut a = Args::new("append", args);
    let mut ws = "";
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if ws.is_empty() {
        return die(
            "cel inbox append: --workspace is required - a record goes into a named mailbox",
        );
    }
    if let Some(e) = ctx.records_refused() {
        return die(&e);
    }
    let mut input = Vec::new();
    if let Err(e) = std::io::stdin().read_to_end(&mut input) {
        return die(&format!("cel inbox append: cannot read stdin: {e}"));
    }
    let Ok(text) = String::from_utf8(input) else {
        return die("cel inbox append: stdin is not UTF-8 - nothing was written");
    };
    let body = text.strip_suffix('\n').unwrap_or(&text);
    if body.is_empty() {
        return die("cel inbox append: no record on stdin - nothing was written");
    }
    if let Some(n) = body
        .split('\n')
        .position(|l| cel_format::json::parse_object(l).is_none())
    {
        return die(&format!(
            "cel inbox append: line {} is not a JSON object - nothing was written",
            n + 1
        ));
    }
    let written = ctx.mail.hold(ws).and_then(|mb| mb.append(body));
    if let Err(e) = written {
        sys::err(format!("cel inbox append: {}: {e}\n", ctx.mail.path(ws).display()).as_bytes());
        return 1;
    }
    0
}
