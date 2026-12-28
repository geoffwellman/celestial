//! `cel inbox read` and `cel inbox count`.

use crate::ident::{alias_norm, Ctx};
use crate::mail::{self, field, slice};
use crate::{ok_line, sys, Arg, Args};
use cel_format::cursor::{self, Cursor};
use cel_format::json::Value;
use cel_format::mailbox;
use cel_format::mailboxes::named_error;
use std::cmp::Ordering;

/// Unread = after the reader's cursor. Reading MOVES the cursor, so an item
/// is delivered once even when a monitor and the prompt hook both look.
pub fn read(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("read", args);
    let (mut who, mut ws, mut all, mut json, mut every) = (String::new(), "", false, false, false);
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
            Arg::Flag("--all-workspaces") => every = true,
            Arg::Flag("--all") => all = true,
            Arg::Flag("--json") => json = true,
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if who.is_empty() {
        who = ctx.me().to_string();
    }
    if let Some(e) = ctx.for_refused("read", &who) {
        return crate::die(&e);
    }
    if every {
        let (mut delivered, mut bad) = (false, false);
        for n in ctx.every_ws(ws) {
            let mut one = Vec::new();
            let rc = read_one(ctx, &n, &who, all, json, true, &mut one);
            let mut one = mail::prefix_lines(&one, &format!("[{n}] "));
            mail::trim_nl(&mut one);
            if rc == 0 {
                delivered |= !one.is_empty();
            } else {
                bad = true;
            }
            if !one.is_empty() {
                one.push(b'\n');
                sys::out(&one);
            }
        }
        // A corrupt mailbox has said so on stderr. Mail delivered from the
        // others already moved their cursors, so the status fails only when
        // nothing was delivered.
        if delivered {
            return 0;
        }
        if bad {
            return 1;
        }
        if let Some(e) = ctx.registry_unknown() {
            sys::err(format!("cel inbox read: {e}\n").as_bytes());
            return 1;
        }
        sys::err(
            ok_line(&format!(
                "{who}: no unread mail in any registered workspace"
            ))
            .as_bytes(),
        );
        return 0;
    }
    let Some(wsname) = ctx.ws_here(ws) else {
        mail::no_workspace("read");
        if json {
            let o = Value::obj([
                ("state", Value::str("no_workspace")),
                ("reader", Value::str(&who)),
                ("workspace", Value::Null),
                ("unread", Value::Num("0".into())),
                ("elsewhere", Value::Arr(vec![])),
            ]);
            sys::out(format!("{}\n", o.compact()).as_bytes());
        }
        return 2;
    };
    let mut out = Vec::new();
    let rc = read_one(ctx, &wsname, &who, all, json, false, &mut out);
    sys::out(&out);
    rc
}

/// One mailbox. Output goes to `out` (stdout's text); reports to stderr.
fn read_one(
    ctx: &Ctx,
    ws: &str,
    who: &str,
    all: bool,
    json: bool,
    quiet: bool,
    out: &mut Vec<u8>,
) -> i32 {
    let f = ctx.mail.path(ws);
    let c = mail::caller_cursor(ctx, who);
    if !ctx.mail.exists(ws) {
        if quiet {
            return 0;
        }
        sys::out(out);
        out.clear();
        return mail::empty_report(ctx, ws, who, json);
    }
    // THE WHOLE READ HOLDS THE MAILBOX LOCK, so a read is entirely before or
    // entirely after a migration. --all is a look and takes nothing.
    let locked = if all {
        None
    } else {
        match ctx.mail.hold(ws) {
            Ok(l) => Some(l),
            Err(e) => {
                sys::err(format!("cel inbox read: {}: {e}\n", f.display()).as_bytes());
                return 1;
            }
        }
    };
    let loaded = match &locked {
        Some(l) => l.load().map(Some),
        None => ctx.mail.look(ws),
    };
    let scan = match loaded {
        Ok(Some(s)) => s,
        Ok(None) => mailbox::Scan::default(),
        Err(e) => {
            sys::err(format!("cel inbox read: {}: {e}\n", f.display()).as_bytes());
            return 1;
        }
    };
    if let Some(cor) = &scan.corrupt {
        drop(locked);
        mail::corrupt_report(&f, cor);
        if json {
            let o = Value::obj([
                ("state", Value::str("corrupt")),
                ("reader", Value::str(who)),
                ("workspace", Value::str(ws)),
                ("file", Value::str(f.display().to_string())),
                ("unread", Value::Null),
            ]);
            out.extend_from_slice(format!("{}\n", o.compact()).as_bytes());
        }
        return 1;
    }
    let cs: Vec<Cursor> = if all {
        Vec::new()
    } else {
        match mail::read_cursors(ctx, ws, &[c]) {
            Ok(cs) => {
                crate::watch::trouble_over(ws, who);
                cs
            }
            Err(e) => {
                drop(locked);
                sys::err(format!("cel inbox read: {}\n", named_error(&f, &e)).as_bytes());
                return 1;
            }
        }
    };
    let all_recs: Vec<&Value> = scan.entries.iter().map(|e| &e.value).collect();
    let who_v = Value::str(who);
    let all_v = Value::str("all");
    let mut items: Vec<Value> = Vec::new();
    for m in &all_recs {
        if m.get_str("kind") == Some("resolution") {
            continue;
        }
        let to = m.get("to");
        if to != Some(&who_v) && to != Some(&all_v) {
            continue;
        }
        let id = m.get("id").cloned().unwrap_or(Value::Null);
        if !cursor::unread_by_all(&cs, &id) {
            continue;
        }
        let mut item = (*m).clone();
        if m.get_str("kind") == Some("update") {
            let r = m.get("ref").cloned().unwrap_or(Value::Null);
            let n = 1 + all_recs
                .iter()
                .filter(|x| {
                    x.get_str("kind") == Some("update")
                        && x.get("ref").cloned().unwrap_or(Value::Null) == r
                        && mail::jq_cmp(x.get("id").unwrap_or(&Value::Null), &id)
                            != Ordering::Greater
                })
                .count();
            item.set("count", Value::Num(n.to_string()));
        }
        items.push(item);
    }
    say_repeats(&mut items, &all_recs, all);
    if items.is_empty() {
        drop(locked);
        if quiet {
            return 0;
        }
        sys::out(out);
        out.clear();
        return mail::empty_report(ctx, ws, who, json);
    }
    for m in &items {
        if json {
            out.extend_from_slice(m.compact().as_bytes());
        } else if m.get_str("kind") == Some("update") {
            out.extend_from_slice(
                format!(
                    "\u{21bb} {} ({}): {}",
                    field(m, "from"),
                    field(m, "said"),
                    field(m, "message")
                )
                .as_bytes(),
            );
        } else {
            out.extend_from_slice(
                format!(
                    "[{} {} from {}] {}",
                    slice(m.get("ts"), 11, 16),
                    field(m, "kind"),
                    field(m, "from"),
                    field(m, "message")
                )
                .as_bytes(),
            );
        }
        out.push(b'\n');
    }
    // --all is a LOOK, not a read: only a real read advances.
    if all {
        return 0;
    }
    // The mark never moves back: a delivery made only of held-back (hole)
    // messages is older than the mark and must not rewind it.
    let oldk = match ctx.mail.cursor(ws, c.0, c.1) {
        Ok(k) => k
            .map(|k| {
                k.mark
                    .trim_matches(|ch| ch == ' ' || ch == '\t')
                    .to_string()
            })
            .unwrap_or_default(),
        Err(e) => {
            drop(locked);
            sys::err(format!("cel inbox read: {}\n", named_error(&f, &e)).as_bytes());
            return 1;
        }
    };
    let mut newk = field(items.last().expect("items"), "id");
    if oldk.as_bytes() > newk.as_bytes() {
        newk = oldk;
    }
    // (one plain line: every hole this cursor had was just delivered)
    if let Err(e) = locked
        .as_ref()
        .map_or(Ok(()), |l| l.put_cursor(c.0, c.1, &newk))
    {
        sys::err(format!("cel inbox read: {e}\n").as_bytes());
        return 1;
    }
    drop(locked);
    0
}

/// What each update in this read says of its repeats, in `said`: how many are new to the reader, then the total
/// with the day it began ("1 new, 54 since 15 Nov"; "2 of 5 new, ..." when several came). A bare lifetime total
/// beside a fresh notice read as a burst (b232). The omp hook prints `said` as it is, so both say the same.
/// A look (`--all`) has no "new".
fn say_repeats(items: &mut [Value], all_recs: &[&Value], look: bool) {
    let refs: Vec<Option<Value>> = items
        .iter()
        .map(|m| {
            (m.get_str("kind") == Some("update"))
                .then(|| m.get("ref").cloned().unwrap_or(Value::Null))
        })
        .collect();
    for (i, m) in items.iter_mut().enumerate() {
        let Some(r) = &refs[i] else { continue };
        let same = |x: &&Option<Value>| x.as_ref() == Some(r);
        let new = refs.iter().filter(same).count();
        let nth = refs[..=i].iter().filter(same).count();
        let began = all_recs
            .iter()
            .find(|x| x.get("id") == Some(r))
            .or_else(|| {
                all_recs.iter().find(|x| {
                    x.get_str("kind") == Some("update") && x.get("ref").unwrap_or(&Value::Null) == r
                })
            })
            .and_then(|x| x.get_str("ts"))
            .and_then(day);
        let total = field(m, "count");
        let total = match began {
            Some(d) => format!("{total} since {d}"),
            None => format!("{total} in all"),
        };
        let said = match (look, new) {
            (true, _) => total,
            (false, 1) => format!("1 new, {total}"),
            (false, _) => format!("{nth} of {new} new, {total}"),
        };
        m.set("said", Value::str(said));
    }
}

/// `2026-11-15T..` as `15 Nov`.
fn day(ts: &str) -> Option<String> {
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let month: usize = ts.get(5..7)?.parse().ok()?;
    let date: u8 = ts.get(8..10)?.parse().ok()?;
    Some(format!("{date} {}", MONTHS.get(month.checked_sub(1)?)?))
}

/// `cel inbox count`: the number on stdout, the state behind a 0 on stderr.
pub fn count(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("count", args);
    let (mut who, mut ws, mut every, mut json) = (String::new(), "", false, false);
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
            Arg::Flag("--all-workspaces") => every = true,
            Arg::Flag("--json") => json = true,
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if who.is_empty() {
        who = ctx.me().to_string();
    }
    if let Some(e) = ctx.count_refused(&who, json) {
        return crate::die(&e);
    }
    let report = |state: &str, ws: Value, n: usize, items: Vec<Value>| {
        let o = Value::obj([
            ("state", Value::str(state)),
            ("reader", Value::str(&who)),
            ("workspace", ws),
            ("unread", Value::Num(n.to_string())),
            ("items", Value::Arr(items)),
        ]);
        sys::out(format!("{}\n", o.compact()).as_bytes());
    };
    // --json is the hook's question: the RECIPIENT's unread rows (its own
    // cursor), as the ranked open hands them on, whoever asks. The plain
    // count also honours the caller's own cursor.
    let rows_of = |n: &str| -> std::io::Result<(Vec<Value>, bool)> {
        Ok(match mail::unread_rows(ctx, n, &who)? {
            None => (Vec::new(), false),
            Some((rows, corrupt)) => {
                if let Some(c) = &corrupt {
                    mail::corrupt_report(&ctx.mail.path(n), c);
                }
                (rows, corrupt.is_some())
            }
        })
    };
    if every {
        // a hook wants ONE number; a corrupt mailbox adds its floor and
        // makes the status 1, the rest still count
        let (mut total, mut bad, mut recs) = (0, false, Vec::new());
        for n in ctx.every_ws(ws) {
            let counted = if json {
                rows_of(&n).map(|(rows, corrupt)| {
                    recs.extend(rows);
                    corrupt
                })
            } else {
                mail::count_one(ctx, &n, &who).map(|(c, _, corrupt)| {
                    total += c;
                    corrupt
                })
            };
            match counted {
                Ok(corrupt) => bad |= corrupt,
                Err(e) => {
                    sys::err(crate::err_line(&format!("{n}: {e}")).as_bytes());
                    bad = true;
                }
            }
        }
        if json {
            let n = recs.len();
            report(if bad { "corrupt" } else { "ok" }, Value::Null, n, recs);
        } else {
            sys::out(format!("{total}\n").as_bytes());
        }
        return i32::from(bad);
    }
    let Some(wsname) = ctx.ws_here(ws) else {
        mail::no_workspace("count");
        if json {
            report("no_workspace", Value::Null, 0, Vec::new());
        }
        return 2;
    };
    // A NAME THAT IS NO WORKSPACE has no mailbox to count: the status and stderr say so. stdout keeps its
    // shape, a number for arithmetic or with --json the object, whose state is never `ok` here.
    if !mail::ws_known(ctx, &wsname) {
        let rc = mail::empty_report(ctx, &wsname, &who, false);
        if json {
            report("no_workspace", Value::str(&wsname), 0, Vec::new());
        } else {
            sys::out(b"0\n");
        }
        return rc;
    }
    if json {
        let (rows, corrupt) = match rows_of(&wsname) {
            Ok(r) => r,
            Err(e) => {
                sys::err(crate::err_line(&format!("{wsname}: {e}")).as_bytes());
                return 1;
            }
        };
        let n = rows.len();
        report(
            if corrupt { "corrupt" } else { "ok" },
            Value::str(&wsname),
            n,
            rows,
        );
        return i32::from(corrupt);
    }
    let (n, _, corrupt) = match mail::count_one(ctx, &wsname, &who) {
        Ok(c) => c,
        Err(e) => {
            sys::err(crate::err_line(&format!("{wsname}: {e}")).as_bytes());
            return 1;
        }
    };
    // STDOUT STAYS A NUMBER; the sentence goes to stderr beside it.
    sys::out(format!("{n}\n").as_bytes());
    if corrupt {
        return 1;
    }
    if n != 0 {
        return 0;
    }
    mail::empty_report(ctx, &wsname, &who, false)
}
