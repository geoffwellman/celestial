//! `cel inbox path` and `cel inbox mail`: looks for a script, which never
//! move a cursor. `path` says where a mailbox is, for a script that reads it
//! as a file (`cel decide` its questions, the risk checkpoint its cards);
//! `mail` gives the facts every view of the box needs about a mailbox's
//! recipients, counted by the inbox's own rules (`cel fleet`, `cel doctor`).

use crate::ident::{alias_norm, reader_in, roster, Ctx};
use crate::mail::{self, count_cursors};
use crate::open::open_items;
use crate::{die, sys, Arg, Args};
use cel_format::json::Value;
use cel_format::mailboxes::named_error;

/// `cel inbox path [--workspace w | --dir] [--json]`.
pub fn path(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("path", args);
    let (mut ws, mut dir, mut json) = ("", false, false);
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag("--dir") => dir = true,
            Arg::Flag("--json") => json = true,
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    let folder = ctx.dir.display().to_string();
    if dir {
        if !ws.is_empty() || json {
            return die(
                "cel inbox path: --dir is the inbox folder alone (no --workspace, no --json)",
            );
        }
        sys::out(format!("{folder}\n").as_bytes());
        return 0;
    }
    let Some(name) = ctx.ws_here(ws) else {
        mail::no_workspace("path");
        if json {
            let o = Value::obj([
                ("workspace", Value::Null),
                ("mailbox", Value::Null),
                ("dir", Value::str(&folder)),
                ("known", Value::Bool(false)),
            ]);
            sys::out(format!("{}\n", o.compact()).as_bytes());
        }
        return 2;
    };
    let file = ctx.mail.path(&name).display().to_string();
    if json {
        let o = Value::obj([
            ("workspace", Value::str(&name)),
            ("mailbox", Value::str(&file)),
            ("dir", Value::str(&folder)),
            ("known", Value::Bool(mail::ws_known(ctx, &name))),
        ]);
        sys::out(format!("{}\n", o.compact()).as_bytes());
    } else {
        sys::out(format!("{file}\n").as_bytes());
    }
    0
}

/// `cel inbox mail [--workspace w] [--for <who>]...`: one JSON line per
/// recipient (root when none is named), in the order named. COUNTS, NEVER A
/// MESSAGE: what `cel fleet` shows anyone who asks, so no agent is refused
/// here as `count` and `read` refuse another's mailbox.
pub fn mail(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("mail", args);
    let (mut ws, mut fors) = ("", Vec::new());
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag("--for") => match a.value("--for") {
                Ok(v) => fors.push(alias_norm(v)),
                Err(rc) => return rc,
            },
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if fors.is_empty() {
        fors.push("root".to_string());
    }
    let Some(wsname) = ctx.ws_here(ws) else {
        mail::no_workspace("mail");
        return 2;
    };
    // one roster for every recipient: who is alive does not change between them
    let roster = roster();
    let reader = |who: &str| {
        roster
            .as_deref()
            .map(|r| reader_in(r, who))
            .unwrap_or_default()
    };
    let f = ctx.mail.path(&wsname);
    let scan = match ctx.mail.look(&wsname) {
        Ok(s) => s,
        Err(e) => {
            sys::err(format!("cel inbox mail: {}: {e}\n", f.display()).as_bytes());
            return 1;
        }
    };
    // A MAILBOX THAT DOES NOT PARSE IS UNKNOWN, NOT EMPTY: every count is
    // null, never 0, and the status says so.
    if let Some(c) = scan.as_ref().and_then(|s| s.corrupt.as_ref()) {
        mail::corrupt_report(&f, c);
        let mut out = String::new();
        for who in &fors {
            let o = Value::obj([
                ("for", Value::str(who)),
                ("unread", Value::Null),
                ("count", Value::Null),
                ("open", Value::Null),
                ("oldest_secs", Value::Null),
                ("reader", Value::str(reader(who))),
                ("corrupt", Value::Bool(true)),
            ]);
            out.push_str(&o.compact());
            out.push('\n');
        }
        sys::out(out.as_bytes());
        return 1;
    }
    let mut out = String::new();
    for who in &fors {
        let (unread, oldest, count, open) = match &scan {
            None => (0, 0, 0, 0),
            Some(s) => {
                let rows = match mail::unread_rows(ctx, &wsname, who) {
                    Ok(r) => r.map(|(r, _)| r).unwrap_or_default(),
                    Err(e) => {
                        sys::err(format!("cel inbox mail: {}\n", named_error(&f, &e)).as_bytes());
                        return 1;
                    }
                };
                let count = match mail::unread(ctx, &wsname, who, &count_cursors(ctx, who)) {
                    Ok(u) => u.map_or(0, |u| u.items.len()),
                    Err(e) => {
                        sys::err(format!("cel inbox mail: {}\n", named_error(&f, &e)).as_bytes());
                        return 1;
                    }
                };
                (
                    rows.len(),
                    oldest_secs(&rows),
                    count,
                    open_items(s, who).len(),
                )
            }
        };
        let num = |n: usize| Value::Num(n.to_string());
        let o = Value::obj([
            ("for", Value::str(who)),
            ("unread", num(unread)),
            ("count", num(count)),
            ("open", num(open)),
            ("oldest_secs", Value::Num(oldest.to_string())),
            ("reader", Value::str(reader(who))),
        ]);
        out.push_str(&o.compact());
        out.push('\n');
    }
    sys::out(out.as_bytes());
    0
}

/// How long the OLDEST unread item has waited, in seconds; 0 when there is
/// none or its time does not read. The age of the newest says how busy the
/// senders are; the age of the oldest says how far behind the reader is.
fn oldest_secs(rows: &[Value]) -> i64 {
    let Some(first) = rows.first() else { return 0 };
    let ts = first
        .get("ts")
        .map_or_else(|| "null".to_string(), Value::interp);
    match cel_format::time::parse_iso(&ts) {
        Some(then) if then > 0 => cel_format::time::epoch_secs() - then,
        _ => 0,
    }
}
