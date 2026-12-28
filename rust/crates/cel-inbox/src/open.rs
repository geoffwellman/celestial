//! `cel inbox open` and `cel inbox resolve`: decisions are a ledger, not a
//! queue. A decision or blocker stays open until a resolution names it.

use crate::ident::{alias_norm, bash, Ctx};
use crate::mail::{self, field, slice};
use crate::{die, die_err, err_line, ok_line, sys, Arg, Args};
use cel_format::json::Value;
use cel_format::mailbox::{self, Scan};
use cel_format::time::{id_now, iso_now};
use std::collections::HashSet;

pub fn open(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("open", args);
    let (mut who, mut ws, mut json, mut every, mut ranked) =
        (String::new(), "", false, false, false);
    let (mut fp, mut from): (Option<&str>, Option<&str>) = (None, None);
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--for") => match a.value("--for") {
                Ok(v) => who = alias_norm(v),
                Err(rc) => return rc,
            },
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag(f @ ("--fp" | "--from")) => match a.value(f) {
                Ok(v) if f == "--fp" => fp = Some(v),
                Ok(v) => from = Some(v),
                Err(rc) => return rc,
            },
            Arg::Flag("--all-workspaces") => every = true,
            Arg::Flag("--json") => json = true,
            Arg::Flag("--ranked") => ranked = true,
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    // THE OPEN IDS OF ONE CONDITION are a sender's look at what it raised
    // (the steward taking its own items down): ids, never a message, and no
    // cursor moves; with no --for, any reader. An agent may look only at
    // what the steward raised or what it raised itself - `cel update`, run
    // from an agent's shell, takes the steward's notices down this way - so
    // it cannot probe others' open conditions by guessing their keys.
    if fp.is_some() || from.is_some() {
        let Some(fp) = fp else {
            return die("cel inbox open: --from goes with --fp (the open items of one condition)");
        };
        if ranked || every || json {
            return die("cel inbox open --fp: the open ids of one condition in one workspace - not with --ranked, --all-workspaces or --json");
        }
        let from = from.unwrap_or("");
        if let Some(own) = ctx.agent_mailbox() {
            if from != "steward" && alias_norm(from) != own {
                return die(&format!("cel inbox open --fp: an agent ({own}) looks only at the open items the steward raised (--from steward) or it raised itself (--from {own}), not at other senders' conditions"));
            }
        }
        return open_fp(ctx, &ctx.ws(ws), fp, from, &who);
    }
    if who.is_empty() {
        who = ctx.me().to_string();
    }
    if let Some(e) = ctx.for_refused("open", &who) {
        return die(&e);
    }
    let j = if json { "1" } else { "0" };
    // RANKED is lib/triage.sh's question (a decision model scores the
    // unread); it stays bash, reached through a bridge that is handed the
    // reader's unread mail - a look, the cursor does not move - and the
    // inbox's own cache file for the scores.
    if ranked {
        let triage = |w: &str| -> (bool, Vec<u8>) {
            let Ok(rows) = mail::unread_json(ctx, w, &who) else {
                return (false, Vec::new());
            };
            if rows.is_empty() {
                return (true, Vec::new());
            }
            let mut input = String::new();
            for r in &rows {
                input.push_str(&r.compact());
                input.push('\n');
            }
            let mut c = sys::command("bash");
            let root = std::env::var("CEL_ROOT").unwrap_or_default();
            c.arg("-c")
                .arg(format!(
                    "set -euo pipefail; . {}/lib/triage.sh; triage_render \"$@\"",
                    crate::ident::shell_quote(&root)
                ))
                .arg("cel-inbox")
                .arg(j)
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::inherit());
            if crate::ident::env("CEL_TRIAGE_CACHE").is_none() {
                c.env("CEL_TRIAGE_CACHE", ctx.dir.join("triage.cache"));
            }
            let Ok(mut child) = c.spawn() else {
                return (false, Vec::new());
            };
            let feed = child.stdin.take().map(|mut si| {
                std::thread::spawn(move || {
                    use std::io::Write;
                    let _ = si.write_all(input.as_bytes());
                })
            });
            let r = match child.wait_with_output() {
                Ok(o) => (o.status.success(), o.stdout),
                Err(_) => (false, Vec::new()),
            };
            if let Some(t) = feed {
                let _ = t.join();
            }
            r
        };
        if every {
            let mut bad = false;
            for m in ctx.every_ws(ws) {
                let (ok, o) = triage(&m);
                sys::out(&mail::prefix_lines(&o, &format!("[{m}] ")));
                bad |= !ok;
            }
            return i32::from(bad | said_unknown(ctx));
        }
        let (ok, o) = triage(&ctx.ws(ws));
        sys::out(&o);
        return i32::from(!ok);
    }
    let (mut bad, mut any) = (false, false);
    let place = if every {
        for n in ctx.every_ws(ws) {
            let mut o = Vec::new();
            bad |= open_one(ctx, &n, &who, json, &mut o) != 0;
            any |= !o.is_empty();
            sys::out(&mail::prefix_lines(&o, &format!("[{n}] ")));
        }
        bad |= said_unknown(ctx);
        "any registered workspace".to_string()
    } else {
        let n = ctx.ws(ws);
        let mut o = Vec::new();
        bad = open_one(ctx, &n, &who, json, &mut o) != 0;
        any = !o.is_empty();
        sys::out(&o);
        n
    };
    // On stderr: a line on stdout is an open item, and the Stop hook
    // (tools/hooks/inbox-guard.sh) counts them.
    if !bad && !any && !json {
        sys::err(ok_line(&format!("{who}: nothing open in {place}")).as_bytes());
    }
    i32::from(bad)
}

/// Whether a sweep of every workspace could not read the registry, said on stderr.
fn said_unknown(ctx: &Ctx) -> bool {
    let e = ctx.registry_unknown();
    if let Some(e) = &e {
        sys::err(format!("cel inbox open: {e}\n").as_bytes());
    }
    e.is_some()
}

/// `open --fp <key> [--from <who>] [--for <to>]`: EVERY open item carrying
/// the condition key, oldest first, one id per line - any kind but an
/// update or a resolution (a `status` with a key rolls up too). Roll-up
/// keeps it to one, but a mailbox written before roll-up can hold several,
/// and whoever takes a condition down must take all of them. No key names
/// nothing; a mailbox that does not parse is unknown, said, status 1.
fn open_fp(ctx: &Ctx, ws: &str, fp: &str, from: &str, to: &str) -> i32 {
    let f = ctx.mail.path(ws);
    let scan = match ctx.mail.look(ws) {
        Ok(Some(s)) => s,
        Ok(None) => return 0,
        Err(e) => {
            sys::err(format!("cel inbox open: {}: {e}\n", f.display()).as_bytes());
            return 1;
        }
    };
    if let Some(c) = &scan.corrupt {
        mail::corrupt_report(&f, c);
        return 1;
    }
    let mut out = String::new();
    for id in crate::send::open_fp_ids(&scan, fp, from, to) {
        out.push_str(&id);
        out.push('\n');
    }
    sys::out(out.as_bytes());
    0
}

/// The keys (`Value::compact`) of every id a resolution names (its `ref`): the
/// asks that are closed.
pub(crate) fn resolved_ids(all: &[&Value]) -> HashSet<String> {
    all.iter()
        .filter(|m| m.get_str("kind") == Some("resolution"))
        .filter_map(|m| m.get("ref"))
        .map(Value::compact)
        .collect()
}

/// THE definition of an open ask, the one `cel inbox open` lists and `prune`
/// keeps: a decision or a blocker that no resolution names. `resolved` is
/// [`resolved_ids`] of the same records.
pub(crate) fn is_open_ask(m: &Value, resolved: &HashSet<String>) -> bool {
    matches!(m.get_str("kind"), Some("decision" | "blocked"))
        && !m.get("id").is_some_and(|i| resolved.contains(&i.compact()))
}

/// The open items for `who`, each with `count` (1 + its updates) and
/// `last_ts` (when it was last said).
pub(crate) fn open_items(scan: &Scan, who: &str) -> Vec<Value> {
    let all: Vec<&Value> = scan.entries.iter().map(|e| &e.value).collect();
    let done = resolved_ids(&all);
    let (who_v, all_v) = (Value::str(who), Value::str("all"));
    all.iter()
        .filter(|m| is_open_ask(m, &done))
        .filter(|m| m.get("to") == Some(&who_v) || m.get("to") == Some(&all_v))
        .map(|m| {
            let i = m.get("id").cloned().unwrap_or(Value::Null);
            let u: Vec<&&Value> = all
                .iter()
                .filter(|x| {
                    x.get_str("kind") == Some("update")
                        && x.get("ref").cloned().unwrap_or(Value::Null) == i
                })
                .collect();
            let last = u
                .iter()
                .map(|x| x.get("ts").cloned().unwrap_or(Value::Null))
                .max_by(mail::jq_cmp)
                .filter(Value::truthy)
                .unwrap_or_else(|| m.get("ts").cloned().unwrap_or(Value::Null));
            let mut v = (*m).clone();
            v.set("count", Value::Num((1 + u.len()).to_string()));
            v.set("last_ts", last);
            v
        })
        .collect()
}

/// One mailbox's open items into `out`; 1 (said on stderr) when it cannot be
/// read or is corrupt.
fn open_one(ctx: &Ctx, ws: &str, who: &str, json: bool, out: &mut Vec<u8>) -> i32 {
    let f = ctx.mail.path(ws);
    let scan = match ctx.mail.look(ws) {
        Ok(Some(s)) => s,
        Ok(None) => return 0,
        Err(e) => {
            sys::err(format!("cel inbox open: {}: {e}\n", f.display()).as_bytes());
            return 1;
        }
    };
    if let Some(c) = &scan.corrupt {
        mail::corrupt_report(&f, c);
        return 1;
    }
    for v in open_items(&scan, who) {
        let line = if json {
            v.compact()
        } else {
            let count = v.get("count").map(Value::interp).unwrap_or_default();
            let head = format!(
                "[{}] {} {} from {}",
                field(&v, "id"),
                slice(v.get("ts"), 0, 16),
                field(&v, "kind"),
                field(&v, "from")
            );
            if count != "1" {
                format!(
                    "{head} (\u{d7}{count}, last {}): {}",
                    slice(v.get("last_ts"), 11, 16),
                    field(&v, "message")
                )
            } else {
                format!("{head}: {}", field(&v, "message"))
            }
        };
        out.extend_from_slice(line.as_bytes());
        out.push(b'\n');
    }
    0
}

fn resolution_line(r: &str, to: &str, by: &str) -> String {
    mailbox::resolution(&id_now(), &iso_now(), r, by, to).compact()
}

pub fn resolve(ctx: &Ctx, args: &[String]) -> i32 {
    if args.is_empty() {
        return die("usage: cel inbox resolve <id> [--by <who>] [--workspace w]");
    }
    if args[0] == "--all" {
        return resolve_all(ctx, &args[1..]);
    }
    let id = args[0].as_str();
    let mut a = Args::new("resolve", &args[1..]);
    let (mut by, mut ws) = (String::new(), "");
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--by") => match a.value("--by") {
                Ok(v) => by = v.to_string(),
                Err(rc) => return rc,
            },
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    let named = !ws.is_empty();
    let ws = ctx.ws(ws);
    by = match ctx.signer("resolve", &by) {
        Ok(b) => b,
        Err(e) => return die(&e),
    };
    let f = ctx.mail.path(&ws);
    match resolve_id(&ctx.dir, &ws, id, &by) {
        Ok(()) => {
            sys::err(ok_line(&format!("resolved {id} (by {by})")).as_bytes());
            0
        }
        Err(Refused::NoMailbox) if named => die_err(&format!("cel inbox resolve: no mailbox for {ws}")),
        Err(Refused::NoMailbox) => die_err(&format!(
            "cel inbox resolve: no mailbox for {ws} - standing here names no workspace; name one with --workspace <name>"
        )),
        Err(Refused::Lock(e)) => {
            sys::err(format!("cel inbox resolve: {}: {e}\n", f.display()).as_bytes());
            1
        }
        Err(Refused::Unreadable | Refused::Write) => 1,
        Err(Refused::Corrupt(c)) => {
            mail::corrupt_report(&f, &c);
            1
        }
        Err(Refused::NoSuch) => {
            sys::err(
                err_line(&format!(
                    "cel inbox resolve: no decision or blocker with id {id} in {ws}"
                ))
                .as_bytes(),
            );
            1
        }
        Err(Refused::Already(by, ts)) => {
            sys::err(
                err_line(&format!(
                    "cel inbox resolve: {id} in {ws} is already resolved (by {by} at {ts}); nothing recorded"
                ))
                .as_bytes(),
            );
            1
        }
    }
}

/// Why [`resolve_id`] recorded nothing.
pub enum Refused {
    NoMailbox,
    Lock(std::io::Error),
    Unreadable,
    Corrupt(cel_format::mailbox::Corrupt),
    /// No open decision, blocker or condition-keyed item has the id.
    NoSuch,
    /// Already resolved: by whom and when ("unknown" for either missing).
    Already(String, String),
    Write,
}

/// Resolves item `id` in `ws`'s mailbox as `by`, saying nothing: `cel
/// inbox resolve <id> --by <by> --workspace <ws>` without its lines.
pub fn resolve_id(dir: &std::path::Path, ws: &str, id: &str, by: &str) -> Result<(), Refused> {
    let mail = cel_format::mailboxes::open(dir);
    if !mail.exists(ws) {
        return Err(Refused::NoMailbox);
    }
    // STILL OPEN NOW, UNDER THE LOCK: whoever got there first closed it.
    // `cel decide` checks and closes its questions under <ws>.decide.lock,
    // so a resolve takes that first, then the mailbox's (decide's order).
    let _decide = mail::decide_lock(dir, ws);
    let mb = mail.hold(ws).map_err(Refused::Lock)?;
    let mut scan = mb.load().map_err(|_| Refused::Unreadable)?;
    if let Some(c) = scan.corrupt.take() {
        return Err(Refused::Corrupt(c));
    }
    let idv = Value::str(id);
    let done = scan
        .entries
        .iter()
        .map(|e| &e.value)
        .find(|m| m.get_str("kind") == Some("resolution") && m.get("ref") == Some(&idv));
    let target = scan.entries.iter().map(|e| &e.value).find(|m| {
        m.get("id") == Some(&idv)
            && (matches!(m.get_str("kind"), Some("decision" | "blocked"))
                || (m
                    .get("fp")
                    .is_some_and(|f| f.truthy() && *f != Value::str(""))
                    && !matches!(m.get_str("kind"), Some("update" | "resolution"))))
    });
    let Some(t) = target else {
        return Err(Refused::NoSuch);
    };
    if let Some(d) = done {
        let or_unknown = |k: &str| match d.get(k) {
            Some(v) if v.truthy() => v.interp(),
            _ => "unknown".into(),
        };
        return Err(Refused::Already(or_unknown("by"), or_unknown("ts")));
    }
    mb.append(&resolution_line(id, &field(t, "to"), by))
        .map_err(|_| Refused::Write)
}

/// `resolve --all`: every open item matching every filter given, selected
/// and closed under one hold of the lock.
fn resolve_all(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("resolve", args);
    let (mut who, mut ws, mut by, mut from, mut matching, mut kind, mut older) =
        (String::new(), "", String::new(), "", "", "", "");
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag(
                f @ ("--from" | "--matching" | "--kind" | "--older-than" | "--for" | "--by"
                | "--workspace"),
            ) => {
                let v = match a.value(f) {
                    Ok(v) => v,
                    Err(rc) => return rc,
                };
                match f {
                    "--from" => from = v,
                    "--matching" => matching = v,
                    "--kind" => kind = v,
                    "--older-than" => older = v,
                    "--for" => who = alias_norm(v),
                    "--by" => by = v.to_string(),
                    _ => ws = v,
                }
            }
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if !matches!(kind, "" | "decision" | "blocked") {
        return die(&format!(
            "cel inbox resolve: --kind must be decision or blocked (got '{kind}')"
        ));
    }
    let ws = ctx.ws(ws);
    if who.is_empty() {
        who = ctx.me().to_string();
    }
    if let Some(e) = ctx.for_refused("resolve", &who) {
        return die(&e);
    }
    by = match ctx.signer("resolve", &by) {
        Ok(b) => b,
        Err(e) => return die(&e),
    };
    let f = ctx.mail.path(&ws);
    if !ctx.mail.exists(&ws) {
        sys::out(ok_line(&format!("resolved 0 (by {by})")).as_bytes());
        return 0;
    }
    let cutoff = if older.is_empty() {
        String::new()
    } else {
        // date(1)'s own reading of "<n> hours ago", as before
        let (ok, out) = bash("date -Is -d \"$1 hours ago\" 2>/dev/null", &[older], true);
        if ok {
            out
        } else {
            String::new()
        }
    };
    let _decide = mail::decide_lock(&ctx.dir, &ws);
    let mb = match ctx.mail.hold(&ws) {
        Ok(l) => l,
        Err(_) => return 1,
    };
    let scan = match mb.load() {
        Ok(s) => s,
        Err(_) => return 1,
    };
    if let Some(c) = &scan.corrupt {
        mail::corrupt_report(&f, c);
        return 1;
    }
    // One append for all of them: one commit. A line the mailbox refuses is
    // left out and said with its item, and the good lines are kept.
    let mut lines: Vec<String> = Vec::new();
    let mut item_ids: Vec<String> = Vec::new();
    for v in open_items(&scan, &who) {
        if !from.is_empty() && v.get_str("from") != Some(from) {
            continue;
        }
        if !matching.is_empty() && !v.get_str("message").is_some_and(|m| m.contains(matching)) {
            continue;
        }
        if !kind.is_empty() && v.get_str("kind") != Some(kind) {
            continue;
        }
        if !cutoff.is_empty()
            && v.get("ts").unwrap_or(&Value::Null).cmp_str(&cutoff) != std::cmp::Ordering::Less
        {
            continue;
        }
        let to = match v.get("to") {
            Some(Value::Null) | None => String::new(),
            Some(t) => t.interp(),
        };
        item_ids.push(field(&v, "id"));
        lines.push(resolution_line(&field(&v, "id"), &to, &by));
    }
    let refused = match cel_format::mailboxes::append_batch(&*mb, &lines) {
        Ok(refused) => refused,
        Err(_) => return 1,
    };
    for (i, why) in &refused {
        sys::err(
            format!(
                "{}: the resolution of {} is not kept: {why}\n",
                f.display(),
                item_ids[*i]
            )
            .as_bytes(),
        );
    }
    drop(mb);
    let n = lines.len() - refused.len();
    sys::out(ok_line(&format!("resolved {n} (by {by})")).as_bytes());
    if refused.is_empty() {
        0
    } else {
        1
    }
}
