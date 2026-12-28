//! What every view shares: which cursors count, what unread means, the
//! corrupt report, and the report that says out loud what "no mail" was.

use crate::ident::Ctx;
use crate::{err_line, ok_line, sys, warn_line};
use cel_format::cursor::{self, Cursor};
use cel_format::index;
use cel_format::json::Value;
use cel_format::mailbox::{self, Corrupt};
use cel_format::mailboxes::Mailboxes;
use std::cmp::Ordering;
use std::io;
use std::path::Path;

/// `inbox: <file> is corrupt (...)` on stderr. The reason is jq's own
/// parse error for the file, as the shell gave it, so the report reads the
/// same whichever implementation found it: a mailbox jq parses but whose
/// line is not an object says so instead. Without jq, the reason found here.
pub fn corrupt_report(path: &Path, c: &Corrupt) {
    let why = match sys::command("jq")
        .args(["-c", "."])
        .arg(path)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .output()
    {
        Ok(o) => {
            let e = String::from_utf8_lossy(&o.stderr).into_owned();
            let last = e
                .trim_end_matches('\n')
                .rsplit('\n')
                .next()
                .unwrap_or("")
                .to_string();
            if last.is_empty() {
                "a line is not a JSON object".to_string()
            } else {
                last
            }
        }
        Err(_) => mailbox::corrupt_reason(c),
    };
    sys::err(
        err_line(&format!(
            "inbox: {} is corrupt ({why}) - its mail is unknown, not empty; nothing was marked read",
            path.display()
        ))
        .as_bytes(),
    );
}

/// The caller's own cursor on `recipient`'s mailbox, as (recipient,
/// reader): the plain one when the caller is the recipient.
pub fn caller_cursor<'a>(ctx: &'a Ctx, recipient: &'a str) -> (&'a str, Option<&'a str>) {
    let me = ctx.me();
    let reader = (!me.is_empty() && me != recipient).then_some(me);
    (recipient, reader)
}

/// The cursors that exist among `which`, in order. A cursor that cannot be read
/// is an error, never a cursor that is not there: the mail it held is then
/// unknown, and must not be read as all unread.
pub fn read_cursors(
    ctx: &Ctx,
    ws: &str,
    which: &[(&str, Option<&str>)],
) -> io::Result<Vec<Cursor>> {
    read_cursors_in(&*ctx.mail, ws, which)
}

/// [`read_cursors`] over any mailboxes (a sweep of every mailbox, not the caller's).
pub fn read_cursors_in(
    mail: &dyn Mailboxes,
    ws: &str,
    which: &[(&str, Option<&str>)],
) -> io::Result<Vec<Cursor>> {
    let mut found = Vec::new();
    for (r, rd) in which {
        if let Some(c) = mail.cursor(ws, r, *rd)? {
            found.push(c);
        }
    }
    Ok(found)
}

/// `cel decide`'s lock, `<dir>/<ws>.decide.lock` (lib/decide.sh
/// `_decide_locked`), held until the returned file is dropped. Taken before
/// the mailbox lock, in decide's order; None when it cannot be opened.
pub fn decide_lock(dir: &Path, ws: &str) -> Option<std::fs::File> {
    let f = cel_format::lock::open_append(&dir.join(format!("{ws}.decide.lock"))).ok()?;
    cel_format::lock::lock(&f).ok()?;
    Some(f)
}

/// The cursors a count honours: the recipient's and the caller's.
pub fn count_cursors<'a>(ctx: &'a Ctx, who: &'a str) -> Vec<(&'a str, Option<&'a str>)> {
    vec![(who, None), caller_cursor(ctx, who)]
}

/// Unread items from the index: records addressed to `who` or `all` that
/// every cursor says are unread. None when there is no mailbox.
pub struct Unread {
    pub items: Vec<index::Item>,
    pub corrupt: Option<Corrupt>,
}

/// The unread items of `ws`. A refusal of the mailbox or a cursor is an error.
pub fn unread(
    ctx: &Ctx,
    ws: &str,
    who: &str,
    cursors: &[(&str, Option<&str>)],
) -> io::Result<Option<Unread>> {
    unread_in(&*ctx.mail, ws, who, cursors)
}

/// [`unread`] over any mailboxes: the same index and the same cursors, nothing moved.
pub fn unread_in(
    mail: &dyn Mailboxes,
    ws: &str,
    who: &str,
    cursors: &[(&str, Option<&str>)],
) -> io::Result<Option<Unread>> {
    let Some(idx) = mail.unread_index(ws)? else {
        return Ok(None);
    };
    let cs: Vec<Cursor> = read_cursors_in(mail, ws, cursors)?;
    let items = idx
        .items
        .into_iter()
        .filter(|i| (i.to == who || i.to == "all") && cursor::unread_by_all(&cs, &i.id))
        .collect();
    Ok(Some(Unread {
        items,
        corrupt: idx.corrupt,
    }))
}

/// The unread rows, exactly: the records addressed to `who` or
/// `all` that the recipient's own cursor says
/// are unread, in order, and the corruption that cut them short. The index
/// finds them; every record read back must be the one the index named, or
/// the mailbox moved under it and the answer comes from a full scan.
pub fn unread_rows(
    ctx: &Ctx,
    ws: &str,
    who: &str,
) -> io::Result<Option<(Vec<Value>, Option<Corrupt>)>> {
    let cursors = [(who, None)];
    let Some(u) = unread(ctx, ws, who, &cursors)? else {
        return Ok(None);
    };
    let read: Option<Vec<Value>> = u
        .items
        .iter()
        .map(|i| {
            ctx.mail.record(ws, i.seq).filter(|v| {
                v.get("id").unwrap_or(&Value::Null) == &i.id
                    && v.get_str("to") == Some(i.to.as_str())
            })
        })
        .collect();
    if let Some(rows) = read {
        return Ok(Some((rows, u.corrupt)));
    }
    let Some(scan) = ctx.mail.look(ws)? else {
        return Ok(None);
    };
    let cs: Vec<Cursor> = read_cursors(ctx, ws, &cursors)?;
    let rows = scan
        .entries
        .into_iter()
        .map(|e| e.value)
        .filter(|m| m.get_str("kind") != Some("resolution"))
        .filter(|m| matches!(m.get_str("to"), Some(t) if t == who || t == "all"))
        .filter(|m| cursor::unread_by_all(&cs, m.get("id").unwrap_or(&Value::Null)))
        .collect();
    Ok(Some((rows, scan.corrupt)))
}

/// The unread records without touching a cursor. Err
/// (said on stderr) when the mailbox is corrupt or cannot be read.
pub fn unread_json(ctx: &Ctx, ws: &str, who: &str) -> Result<Vec<Value>, ()> {
    match unread_rows(ctx, ws, who) {
        Ok(None) => Ok(Vec::new()),
        Ok(Some((_, Some(c)))) => {
            corrupt_report(&ctx.mail.path(ws), &c);
            Err(())
        }
        Ok(Some((rows, None))) => Ok(rows),
        Err(e) => {
            sys::err(err_line(&format!("{ws}: {e}")).as_bytes());
            Err(())
        }
    }
}

/// The unread count, and whether the mailbox is corrupt (then
/// the count is a floor and the report is on stderr). An error is a mailbox
/// or cursor that cannot be read: no count is made of it.
pub fn count_one(ctx: &Ctx, ws: &str, who: &str) -> io::Result<(usize, Vec<index::Item>, bool)> {
    match unread(ctx, ws, who, &count_cursors(ctx, who))? {
        None => Ok((0, Vec::new(), false)),
        Some(u) => {
            if let Some(c) = &u.corrupt {
                corrupt_report(&ctx.mail.path(ws), c);
            }
            Ok((u.items.len(), u.items, u.corrupt.is_some()))
        }
    }
}

/// Whether this box knows `ws`: it holds a mailbox file, or is registered.
pub fn ws_known(ctx: &Ctx, ws: &str) -> bool {
    ctx.mail.exists(ws) || ctx.registry().iter().any(|n| n == ws)
}

/// Has `who` ever been a mailbox in `ws`?
pub fn known(ctx: &Ctx, ws: &str, who: &str) -> bool {
    if !ws_known(ctx, ws) {
        return false;
    }
    if matches!(who, "root" | "all") {
        return true;
    }
    let prefix = format!("{who}.");
    // A cursor that cannot be read is said by the read that asks for it: here
    // it only means the workspace is known.
    let named = match ctx.mail.cursors(ws) {
        Ok(names) => names.iter().any(|n| n == who || n.starts_with(&prefix)),
        Err(_) => true,
    };
    if named {
        return true;
    }
    match ctx.mail.look(ws) {
        Ok(Some(s)) if s.corrupt.is_none() => {
            s.entries.iter().any(|e| e.value.get_str("to") == Some(who))
        }
        _ => false,
    }
}

/// Other registered workspaces holding unread mail for
/// `who`, counted without moving a cursor.
pub fn elsewhere(ctx: &Ctx, ws: &str, who: &str) -> Vec<(String, usize)> {
    let mut v = Vec::new();
    for n in ctx.registry() {
        if n == ws {
            continue;
        }
        let c = unread_json(ctx, n, who).map(|r| r.len()).unwrap_or(0);
        if c > 0 {
            v.push((n.clone(), c));
        }
    }
    v
}

/// What nothing looked like. JSON on stdout when
/// asked, else sentences on stderr; 2 when the workspace does not exist.
pub fn empty_report(ctx: &Ctx, ws: &str, who: &str, json: bool) -> i32 {
    let state = if !ws_known(ctx, ws) {
        "no_workspace"
    } else if !known(ctx, ws, who) {
        "no_mailbox"
    } else {
        "empty"
    };
    let lines = elsewhere(ctx, ws, who);
    let rc = if state == "no_workspace" { 2 } else { 0 };
    if json {
        let el = Value::Arr(
            lines
                .iter()
                .map(|(n, c)| {
                    Value::obj([
                        ("workspace", Value::str(n)),
                        ("unread", Value::Num(c.to_string())),
                    ])
                })
                .collect(),
        );
        let o = Value::obj([
            ("state", Value::str(state)),
            ("reader", Value::str(who)),
            ("workspace", Value::str(ws)),
            ("unread", Value::Num("0".into())),
            ("elsewhere", el),
        ]);
        sys::out(format!("{}\n", o.compact()).as_bytes());
        return rc;
    }
    let msg = match state {
        "no_workspace" => warn_line(&format!(
            "{who}: no workspace named '{ws}' is registered here, so there is no mailbox to be empty (cel ws list)"
        )),
        "no_mailbox" => warn_line(&format!(
            "{who}: no mailbox by that name in {ws} - nothing has ever been addressed to it (a --for typo reads empty forever)"
        )),
        _ => ok_line(&format!("{who}: no unread mail in {ws}")),
    };
    sys::err(msg.as_bytes());
    if !lines.is_empty() {
        let where_ = lines
            .iter()
            .map(|(n, c)| format!("{c} in {n}"))
            .collect::<Vec<_>>()
            .join(", ");
        sys::err(
            warn_line(&format!(
                "  but {who} has unread mail elsewhere: {where_} (cel inbox read --all-workspaces)"
            ))
            .as_bytes(),
        );
    }
    rc
}

/// The refusal of a look where no workspace is named: one line on stderr, nothing on stdout.
pub fn no_workspace(sub: &str) {
    sys::err(
        err_line(&format!(
            "cel inbox {sub}: standing here names no workspace, so there is no mailbox to read - this is not 'no mail'; name one with --workspace <name>, or --all-workspaces (cel ws list)"
        ))
        .as_bytes(),
    );
}

/// jq's order between two values.
pub fn jq_cmp(a: &Value, b: &Value) -> Ordering {
    fn rank(v: &Value) -> u8 {
        match v {
            Value::Null => 0,
            Value::Bool(false) => 1,
            Value::Bool(true) => 2,
            Value::Num(_) => 3,
            Value::Str(_) => 4,
            Value::Arr(_) => 5,
            Value::Obj(_) => 6,
        }
    }
    match (a, b) {
        (Value::Str(x), Value::Str(y)) => x.as_bytes().cmp(y.as_bytes()),
        (Value::Num(x), Value::Num(y)) => {
            let (x, y) = (
                x.parse::<f64>().unwrap_or(0.0),
                y.parse::<f64>().unwrap_or(0.0),
            );
            x.partial_cmp(&y).unwrap_or(Ordering::Equal)
        }
        (Value::Arr(x), Value::Arr(y)) => {
            for (p, q) in x.iter().zip(y.iter()) {
                match jq_cmp(p, q) {
                    Ordering::Equal => {}
                    o => return o,
                }
            }
            x.len().cmp(&y.len())
        }
        (Value::Obj(_), Value::Obj(_)) => a.compact().cmp(&b.compact()),
        _ => rank(a).cmp(&rank(b)),
    }
}

/// A field as `"\(.x)"` renders it.
pub fn field(v: &Value, k: &str) -> String {
    v.get(k).unwrap_or(&Value::Null).interp()
}

/// jq's `.[a:b]` on a string (by character); null and other values render
/// as they interpolate.
pub fn slice(v: Option<&Value>, a: usize, b: usize) -> String {
    match v {
        Some(Value::Str(s)) => s.chars().skip(a).take(b.saturating_sub(a)).collect(),
        Some(o) => o.interp(),
        None => "null".into(),
    }
}

/// `sed "s/^/<prefix>/"`: every line of `out` prefixed.
pub fn prefix_lines(out: &[u8], prefix: &str) -> Vec<u8> {
    let mut r = Vec::with_capacity(out.len() + prefix.len() * 4);
    let mut at_start = true;
    for &b in out {
        if at_start {
            r.extend_from_slice(prefix.as_bytes());
            at_start = false;
        }
        r.push(b);
        if b == b'\n' {
            at_start = true;
        }
    }
    r
}

/// `$( )`: trailing newlines removed.
pub fn trim_nl(b: &mut Vec<u8>) {
    while b.last() == Some(&b'\n') {
        b.pop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prefixes_every_line_like_sed() {
        assert_eq!(prefix_lines(b"a\nb\n", "[w] "), b"[w] a\n[w] b\n");
        assert_eq!(prefix_lines(b"a\n\nb", "[w] "), b"[w] a\n[w] \n[w] b");
        assert_eq!(prefix_lines(b"", "[w] "), b"");
    }

    #[test]
    fn slices_by_character() {
        let ts = Value::str("2026-12-02T10:11:12+00:00");
        assert_eq!(slice(Some(&ts), 11, 16), "10:11");
        assert_eq!(slice(Some(&ts), 0, 16), "2026-12-02T10:11");
        assert_eq!(slice(None, 11, 16), "null");
    }
}
