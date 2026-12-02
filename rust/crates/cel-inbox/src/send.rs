//! `cel inbox send`.

use crate::ident::{alias_norm, env, Ctx};
use crate::mail;
use crate::{die, ok_line, sys, warn_line, Arg, Args};
use cel_format::json::Value;
use cel_format::mailbox::{self, Scan};
use cel_format::time::{id_now, iso_now};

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

pub fn send(ctx: &Ctx, args: &[String]) -> i32 {
    if args.len() < 2 {
        return die(
            "usage: cel inbox send <to> <message> [--from x] [--kind status|escalation] [--fp key]",
        );
    }
    // THE RECIPIENT IS NORMALISED THE SAME WAY IT NORMALISES ITSELF.
    let to = match args[0].as_str() {
        "all" => "all".to_string(),
        // Core's pane is named core but its mailbox is root.
        "core" => "root".to_string(),
        t => alias_norm(t),
    };
    let message = args[1].as_str();
    let mut a = Args::new("send", &args[2..]);
    let (mut from, mut ws, mut kind, mut fp) = (String::new(), "", "status", "");
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag(f @ ("--from" | "--workspace" | "--kind" | "--fp")) => {
                let v = match a.value(f) {
                    Ok(v) => v,
                    Err(rc) => return rc,
                };
                match f {
                    "--from" => from = v.to_string(),
                    "--workspace" => ws = v,
                    "--kind" => kind = v,
                    _ => fp = v,
                }
            }
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if !matches!(
        kind,
        "status" | "escalation" | "decision" | "blocked" | "owner"
    ) {
        return die(&format!(
            "cel inbox send: --kind must be status, escalation, decision, blocked or owner (got '{kind}')"
        ));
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
    if from.is_empty() {
        from = ctx.me().to_string();
    }
    // ONE OPEN ITEM PER CONDITION: the lookup and the append hold one lock.
    // Mail to the owner (and any decision) can roll into a `cel decide`
    // question, which decide checks under <ws>.decide.lock: take it first.
    let _decide = (to == "owner" || kind == "decision").then(|| mail::decide_lock(ctx, &ws));
    let mb = match mailbox::lock_mailbox(&ctx.dir, &ws) {
        Ok(l) => l,
        Err(e) => {
            sys::err(
                format!(
                    "cel inbox send: {}: {e}\n",
                    mailbox::mailbox_path(&ctx.dir, &ws).display()
                )
                .as_bytes(),
            );
            return 1;
        }
    };
    let id = id_now();
    // An unknown roll-up target (a corrupt mailbox, said on stderr) opens a
    // new item rather than dropping the message.
    let mut r = String::new();
    if !fp.is_empty() {
        match mb.load() {
            Ok(s) => {
                if let Some(c) = &s.corrupt {
                    mail::corrupt_report(&mb.path, c);
                } else if let Some(last) = open_fp_ids(&s, fp, &from, &to).pop() {
                    r = last;
                }
            }
            Err(e) => sys::err(format!("cel inbox send: {}: {e}\n", mb.path.display()).as_bytes()),
        }
    }
    let ts = iso_now();
    let (line, said, printed) = if !r.is_empty() {
        let l = mailbox::update(&id, &ts, &to, &from, &r, message);
        (l, format!("rolled up into {r} for {to} in {ws}"), r.clone())
    } else {
        let pane = env("HERDR_PANE_ID").unwrap_or_default();
        let l = mailbox::new_item(&id, &ts, &to, &from, kind, message, &ctx.pwd, &pane, fp);
        (l, format!("queued for {to} in {ws}"), id.clone())
    };
    if let Err(e) = mb.append(&line.compact()) {
        sys::err(format!("cel inbox send: {}: {e}\n", mb.path.display()).as_bytes());
        return 1;
    }
    drop(mb);
    sys::err(ok_line(&said).as_bytes());
    sys::out(format!("{printed}\n").as_bytes());
    0
}
