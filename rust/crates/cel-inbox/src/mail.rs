//! What every view shares: which cursors count, what unread means, the
//! corrupt report, and the report that says out loud what "no mail" was.

use crate::ident::Ctx;
use crate::index;
use crate::{err_line, ok_line, sys, warn_line};
use cel_format::cursor::{self, Cursor};
use cel_format::json::Value;
use cel_format::mailbox::{self, Corrupt};
use std::cmp::Ordering;
use std::path::{Path, PathBuf};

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

/// `_inbox_cursor`: the caller's own cursor on `recipient`'s mailbox, the
/// plain one when the caller is the recipient.
pub fn caller_cursor(ctx: &Ctx, ws: &str, recipient: &str) -> PathBuf {
    let me = ctx.me();
    let reader = (!me.is_empty() && me != recipient).then_some(me);
    mailbox::cursor_path(&ctx.dir, ws, recipient, reader)
}

/// The recipient's own cursor, and for root the console's.
pub fn recipient_cursors(ctx: &Ctx, ws: &str, who: &str) -> Vec<PathBuf> {
    let mut v = vec![mailbox::cursor_path(&ctx.dir, ws, who, None)];
    if who == "root" {
        v.push(mailbox::cursor_path(&ctx.dir, ws, "root", Some("console")));
    }
    v
}

/// `cel decide`'s lock, `<inbox>/<ws>.decide.lock` (lib/decide.sh
/// `_decide_locked`), held until the returned file is dropped. Taken before
/// the mailbox lock, in decide's order; None when it cannot be opened.
pub fn decide_lock(ctx: &Ctx, ws: &str) -> Option<std::fs::File> {
    let f = cel_format::lock::open_append(&ctx.dir.join(format!("{ws}.decide.lock"))).ok()?;
    cel_format::lock::lock(&f).ok()?;
    Some(f)
}

/// The cursors a count honours: the recipient's, the caller's, the console's.
pub fn count_cursors(ctx: &Ctx, ws: &str, who: &str) -> Vec<PathBuf> {
    let mut v = vec![
        mailbox::cursor_path(&ctx.dir, ws, who, None),
        caller_cursor(ctx, ws, who),
    ];
    if who == "root" {
        v.push(mailbox::cursor_path(&ctx.dir, ws, "root", Some("console")));
    }
    v
}

/// Unread items from the index: records addressed to `who` or `all` that
/// every cursor says are unread. None when there is no mailbox.
pub struct Unread {
    pub items: Vec<index::Item>,
    pub corrupt: Option<Corrupt>,
}

pub fn unread(ctx: &Ctx, ws: &str, who: &str, cursors: &[PathBuf]) -> Option<Unread> {
    let idx = index::load(&ctx.dir, ws).ok()??;
    let cs: Vec<Cursor> = cursor::read_all(cursors);
    let items = idx
        .items
        .into_iter()
        .filter(|i| (i.to == who || i.to == "all") && cursor::unread_by_all(&cs, &i.id))
        .collect();
    Some(Unread {
        items,
        corrupt: idx.corrupt,
    })
}

/// `inbox_unread_json`'s rows, exactly: the records addressed to `who` or
/// `all` that the recipient's own cursor (and for root the console's) says
/// are unread, in order, and the corruption that cut them short. The index
/// finds them; every record read back must be the one the index named, or
/// the mailbox moved under it and the answer comes from a full scan.
pub fn unread_rows(ctx: &Ctx, ws: &str, who: &str) -> Option<(Vec<Value>, Option<Corrupt>)> {
    let cursors = recipient_cursors(ctx, ws, who);
    let u = unread(ctx, ws, who, &cursors)?;
    let p = mailbox::mailbox_path(&ctx.dir, ws);
    let read: Option<Vec<Value>> = u
        .items
        .iter()
        .map(|i| {
            index::record_at(&p, i.offset).filter(|v| {
                v.get("id").unwrap_or(&Value::Null) == &i.id
                    && v.get_str("to") == Some(i.to.as_str())
            })
        })
        .collect();
    if let Some(rows) = read {
        return Some((rows, u.corrupt));
    }
    let scan = mailbox::load(&p, false).ok()??;
    let cs: Vec<Cursor> = cursor::read_all(&cursors);
    let rows = scan
        .entries
        .into_iter()
        .map(|e| e.value)
        .filter(|m| m.get_str("kind") != Some("resolution"))
        .filter(|m| matches!(m.get_str("to"), Some(t) if t == who || t == "all"))
        .filter(|m| cursor::unread_by_all(&cs, m.get("id").unwrap_or(&Value::Null)))
        .collect();
    Some((rows, scan.corrupt))
}

/// `inbox_unread_json`: the unread records without touching a cursor. Err
/// (said on stderr) when the mailbox is corrupt.
pub fn unread_json(ctx: &Ctx, ws: &str, who: &str) -> Result<Vec<Value>, ()> {
    match unread_rows(ctx, ws, who) {
        None => Ok(Vec::new()),
        Some((_, Some(c))) => {
            corrupt_report(&mailbox::mailbox_path(&ctx.dir, ws), &c);
            Err(())
        }
        Some((rows, None)) => Ok(rows),
    }
}

/// `_inbox_count_one`: the count, and whether the mailbox is corrupt (then
/// the count is a floor and the report is on stderr).
pub fn count_one(ctx: &Ctx, ws: &str, who: &str) -> (usize, Vec<index::Item>, bool) {
    match unread(ctx, ws, who, &count_cursors(ctx, ws, who)) {
        None => (0, Vec::new(), false),
        Some(u) => {
            if let Some(c) = &u.corrupt {
                corrupt_report(&mailbox::mailbox_path(&ctx.dir, ws), c);
            }
            (u.items.len(), u.items, u.corrupt.is_some())
        }
    }
}

/// `_inbox_ws_known`: holds a mailbox file, or is registered.
pub fn ws_known(ctx: &Ctx, ws: &str) -> bool {
    mailbox::mailbox_path(&ctx.dir, ws).is_file() || ctx.registry().iter().any(|n| n == ws)
}

/// `_inbox_known`: has `who` ever been a mailbox in `ws`?
pub fn known(ctx: &Ctx, ws: &str, who: &str) -> bool {
    if !ws_known(ctx, ws) {
        return false;
    }
    if matches!(who, "root" | "console" | "all") {
        return true;
    }
    if mailbox::cursor_path(&ctx.dir, ws, who, None).is_file() {
        return true;
    }
    let prefix = format!("{ws}.{who}.");
    if let Ok(rd) = std::fs::read_dir(&ctx.dir) {
        for e in rd.flatten() {
            let n = e.file_name();
            let n = n.to_string_lossy();
            if n.starts_with(&prefix) && n.ends_with(".cursor") && e.path().is_file() {
                return true;
            }
        }
    }
    let p = mailbox::mailbox_path(&ctx.dir, ws);
    match mailbox::load(&p, false) {
        Ok(Some(s)) if s.corrupt.is_none() => {
            s.entries.iter().any(|e| e.value.get_str("to") == Some(who))
        }
        _ => false,
    }
}

/// `_inbox_elsewhere`: other registered workspaces holding unread mail for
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

/// `_inbox_empty_report`: what nothing looked like. JSON on stdout when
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

/// `_inbox_no_workspace <sub>`, on stderr.
pub fn no_workspace(sub: &str) {
    sys::err(
        err_line(&format!(
            "cel inbox {sub}: standing here names no workspace, so there is no mailbox to read - this is not 'no mail'"
        ))
        .as_bytes(),
    );
    sys::err(
        err_line("  name one with --workspace <name>, or read them all with --all-workspaces (cel ws list)")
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
