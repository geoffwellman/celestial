//! `cel inbox export`, `cel inbox cursors` and `cel inbox workspaces`: what
//! the mailboxes hold, read through the mailbox interface, so they follow
//! whichever implementation this program keeps. They read only: a mailbox
//! is never changed by them, and they do not move a cursor.

use crate::ident::Ctx;
use crate::{die, die_err, err_line, sys, Arg, Args};
use cel_format::json::Value;

/// `cel inbox export`: one mailbox's bytes as they are kept (the file, as it
/// reads). With `--after <seq>` or `--seq`, its complete lines after that
/// position (all of them for `--seq` alone), each as `<seq>TAB<line>`, where
/// the seq is the position the implementation keeps the line at. With
/// `--if-exists`, a workspace with no mailbox exports nothing and succeeds.
/// With `--kind k[,k...]`, only the complete lines whose record's `kind` is
/// one of those, so a reader of a few kinds reads a small answer and one
/// call covers every workspace (`--all-workspaces`); `--id <id>` likewise
/// for the record with that id. With `--all-workspaces`, a mailbox that
/// cannot be read is named on stderr and makes the status 1, and the others
/// are given all the same.
pub fn export(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("export", args);
    let (mut ws, mut all, mut after, mut seq, mut if_exists) =
        ("", false, None::<u64>, false, false);
    let mut only: Vec<(&str, Vec<String>)> = Vec::new();
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag("--all-workspaces") => all = true,
            Arg::Flag("--after") => match a.value("--after") {
                Ok(v) => match v.parse::<u64>() {
                    Ok(n) => after = Some(n),
                    Err(_) => {
                        return die(&format!("cel inbox export: --after {v} is not a position"))
                    }
                },
                Err(rc) => return rc,
            },
            Arg::Flag("--seq") => seq = true,
            Arg::Flag("--if-exists") => if_exists = true,
            Arg::Flag("--kind") => match a.value("--kind") {
                Ok(v) => only.push(("kind", v.split(',').map(str::to_string).collect())),
                Err(rc) => return rc,
            },
            Arg::Flag("--id") => match a.value("--id") {
                Ok(v) => only.push(("id", vec![v.to_string()])),
                Err(rc) => return rc,
            },
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if all {
        // On stderr: stdout is the records, and a script keeps them.
        let mut rc = 0;
        let mut unread = |what: String| {
            sys::err(err_line(&format!("cel inbox export: {what}")).as_bytes());
            rc = 1;
        };
        let names = ctx.mail.workspaces().unwrap_or_else(|e| {
            unread(e.to_string());
            Vec::new()
        });
        for n in names {
            match read(ctx, &n, after, seq, &format!("[{n}] "), &only) {
                Ok(text) => sys::out(&text),
                Err(e) => unread(format!("{n}: {e}")),
            }
        }
        return rc;
    }
    let Some(name) = ctx.ws_here(ws) else {
        return die_err(
            "cel inbox export: no workspace - name one with --workspace, or --all-workspaces",
        );
    };
    let missing = |e: &std::io::Error| if_exists && e.kind() == std::io::ErrorKind::NotFound;
    if after.is_none() && !seq && only.is_empty() {
        return match ctx.mail.bytes(&name) {
            Ok(b) => {
                sys::out(&b);
                0
            }
            Err(e) if missing(&e) => 0,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                die_err(&format!("cel inbox export: {name} has no mailbox"))
            }
            Err(e) => die(&format!("cel inbox export: {name}: {e}")),
        };
    }
    let seq = seq || after.is_some();
    match read(ctx, &name, after, seq, "", &only) {
        Ok(text) => {
            sys::out(&text);
            0
        }
        Err(e) if missing(&e) => 0,
        Err(e) => die(&format!("cel inbox export: {name}: {e}")),
    }
}

/// A mailbox's complete lines after `after` that pass every filter in `only`
/// (a field, and the values wanted of it), as they are printed: `tag`, the seq
/// and a tab with `seq`, and the line as it is kept. In one piece, since a
/// mailbox has tens of thousands of lines and each write is a system call.
fn read(
    ctx: &Ctx,
    ws: &str,
    after: Option<u64>,
    seq: bool,
    tag: &str,
    only: &[(&str, Vec<String>)],
) -> std::io::Result<Vec<u8>> {
    let mut out = Vec::new();
    let mut put = |at: Option<u64>, raw: &[u8]| {
        if !only.iter().all(|(key, values)| wanted(raw, key, values)) {
            return;
        }
        out.extend_from_slice(tag.as_bytes());
        if let Some(n) = at {
            out.extend_from_slice(format!("{n}\t").as_bytes());
        }
        out.extend_from_slice(raw);
        out.push(b'\n');
    };
    if seq || after.is_some() {
        for l in ctx.mail.raw_lines(ws, after)? {
            put(seq.then_some(l.seq), &l.raw);
        }
    } else {
        // No position is asked for: the lines are taken where they lie.
        let kept = ctx.mail.bytes(ws)?;
        let end = kept.iter().rposition(|&b| b == b'\n').map_or(0, |i| i + 1);
        for l in kept[..end].split_inclusive(|&b| b == b'\n') {
            put(None, &l[..l.len() - 1]);
        }
    }
    Ok(out)
}

/// Whether a line is a record whose own `key` is one of `values` (`--kind`,
/// `--id`). A line that does not parse is no record.
fn wanted(raw: &[u8], key: &str, values: &[String]) -> bool {
    let Ok(text) = std::str::from_utf8(raw) else {
        return false;
    };
    // The parse is only for a line that gives some `key` one of the values:
    // most mail does not.
    let named = text.match_indices(key).any(|(at, _)| {
        text[at + key.len()..]
            .strip_prefix('"')
            .and_then(|v| v.trim_start().strip_prefix(':'))
            .and_then(|v| v.trim_start().strip_prefix('"'))
            .and_then(|v| v.split_once('"'))
            .is_some_and(|(v, _)| values.iter().any(|w| w == v))
    });
    named
        && cel_format::json::parse_object(text).is_some_and(
            |v| matches!(v.get(key), Some(Value::Str(k)) if values.iter().any(|w| w == k)),
        )
}

/// `cel inbox cursors`: every cursor of a workspace (or of each one), with its
/// mark, its holes and its merged names. `--json` gives one object a line.
pub fn cursors(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("cursors", args);
    let (mut ws, mut all, mut json) = ("", false, false);
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag("--all-workspaces") => all = true,
            Arg::Flag("--json") => json = true,
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    let names: Vec<String> = if all {
        match ctx.mail.workspaces() {
            Ok(n) => n,
            Err(e) => return die(&format!("cel inbox cursors: {e}")),
        }
    } else {
        match ctx.ws_here(ws) {
            Some(n) => vec![n],
            None => return die_err(
                "cel inbox cursors: no workspace - name one with --workspace, or --all-workspaces",
            ),
        }
    };
    for ws in names {
        let cursor_names = match ctx.mail.cursors(&ws) {
            Ok(n) => n,
            Err(e) => return die(&format!("cel inbox cursors: {ws}: {e}")),
        };
        for name in cursor_names {
            let c = match ctx.mail.cursor_named(&ws, &name) {
                Ok(Some(c)) => c,
                Ok(None) => continue,
                Err(e) => return die(&format!("cel inbox cursors: {ws}: {name}: {e}")),
            };
            if json {
                let o = Value::obj([
                    ("workspace", Value::str(&ws)),
                    ("cursor", Value::str(&name)),
                    ("mark", Value::str(&c.mark)),
                    (
                        "holes",
                        Value::Arr(c.holes.iter().map(Value::str).collect()),
                    ),
                    (
                        "merged",
                        Value::Arr(c.merged.iter().map(Value::str).collect()),
                    ),
                ]);
                sys::out(format!("{}\n", o.compact()).as_bytes());
            } else {
                sys::out(
                    format!(
                        "{ws}\t{name}\tmark={}\tholes={}\tmerged={}\n",
                        c.mark,
                        c.holes.len(),
                        c.merged.len()
                    )
                    .as_bytes(),
                );
            }
        }
    }
    0
}

/// `cel inbox workspaces`: every workspace that has a mailbox, in name order;
/// `--json` gives one object a line.
pub fn workspaces(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("workspaces", args);
    let mut json = false;
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--json") => json = true,
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    match ctx.mail.workspaces() {
        Ok(names) => {
            for n in names {
                let line = if json {
                    format!(
                        "{}\n",
                        Value::obj([("workspace", Value::str(&n))]).compact()
                    )
                } else {
                    format!("{n}\n")
                };
                sys::out(line.as_bytes());
            }
            0
        }
        Err(e) => die(&format!("cel inbox workspaces: {e}")),
    }
}

#[cfg(test)]
mod tests {
    use super::wanted;

    #[test]
    fn a_line_is_kept_by_its_kind_only() {
        let kinds = vec!["decision".to_string(), "resolution".to_string()];
        let wanted = |raw: &[u8]| wanted(raw, "kind", &kinds);
        assert!(wanted(br#"{"id":"1","kind":"decision","title":"q"}"#));
        assert!(wanted(br#"{"id":"2","kind":"resolution","ref":"1"}"#));
        assert!(wanted(br#"{"id": "2", "kind" : "resolution"}"#));
        // the record's own kind decides, wherever another one stands
        assert!(wanted(br#"{"route":{"kind":"x"},"kind":"decision"}"#));
        assert!(!wanted(br#"{"route":{"kind":"decision"},"kind":"x"}"#));
        assert!(!wanted(br#"{"id":"3","kind":"decisions"}"#));
        assert!(!wanted(
            br#"{"id":"3","kind":"status","message":"decision"}"#
        ));
        // a line that merely mentions a kind is not a record of it
        assert!(!wanted(br#"{"id":"4","message":"\"kind\":\"decision\""}"#));
        // a torn line and a non-object are no record
        assert!(!wanted(br#"{"id":"5","kind":"decision","ti"#));
        assert!(!wanted(b"null"));
        assert!(!wanted(&[0xff, 0xfe]));
    }

    #[test]
    fn a_line_is_found_by_its_own_id_only() {
        let wanted = |raw: &[u8]| wanted(raw, "id", &["17".to_string()]);
        assert!(wanted(br#"{"id":"17","kind":"status"}"#));
        assert!(wanted(br#"{"ref":"9","id": "17"}"#));
        assert!(!wanted(br#"{"id":"170"}"#));
        // another record that names it: an answer's ref, a nested id, its text
        assert!(!wanted(br#"{"id":"18","ref":"17"}"#));
        assert!(!wanted(br#"{"id":"18","route":{"id":"17"}}"#));
        assert!(!wanted(br#"{"id":"18","message":"\"id\":\"17\""}"#));
        assert!(!wanted(br#"{"id":"17","mess"#));
    }
}
