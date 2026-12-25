//! `cel inbox export`, `cel inbox cursors` and `cel inbox workspaces`: what
//! the mailboxes hold, read through the mailbox interface, so they follow
//! whichever implementation this program keeps. They read only: a mailbox
//! is never changed by them, and they do not move a cursor.

use crate::ident::Ctx;
use crate::{die, err_line, sys, Arg, Args};
use cel_format::json::Value;

/// `cel inbox export`: one mailbox's bytes as they are kept (the file, as it
/// reads). With `--after <seq>` or `--seq`, its complete lines after that
/// position (all of them for `--seq` alone), each as `<seq>TAB<line>`, where
/// the seq is the position the implementation keeps the line at. With
/// `--if-exists`, a workspace with no mailbox exports nothing and succeeds.
/// With `--kind k[,k...]`, only the complete lines whose record's `kind` is
/// one of those, so a reader of a few kinds reads a small answer and one
/// call covers every workspace (`--all-workspaces`). There, a mailbox that
/// cannot be read is named on stderr and makes the status 1, and the others
/// are given all the same.
pub fn export(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("export", args);
    let (mut ws, mut all, mut after, mut seq, mut if_exists) =
        ("", false, None::<u64>, false, false);
    let mut kinds: Option<Vec<String>> = None;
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
                Ok(v) => kinds = Some(v.split(',').map(str::to_string).collect()),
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
            match read(ctx, &n, after, seq, &format!("[{n}] "), kinds.as_deref()) {
                Ok(text) => sys::out(&text),
                Err(e) => unread(format!("{n}: {e}")),
            }
        }
        return rc;
    }
    let Some(name) = ctx.ws_here(ws) else {
        return die(
            "cel inbox export: no workspace - name one with --workspace, or --all-workspaces",
        );
    };
    let missing = |e: &std::io::Error| if_exists && e.kind() == std::io::ErrorKind::NotFound;
    if after.is_none() && !seq && kinds.is_none() {
        return match ctx.mail.bytes(&name) {
            Ok(b) => {
                sys::out(&b);
                0
            }
            Err(e) if missing(&e) => 0,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                die(&format!("cel inbox export: {name} has no mailbox"))
            }
            Err(e) => die(&format!("cel inbox export: {name}: {e}")),
        };
    }
    let seq = seq || after.is_some();
    match read(ctx, &name, after, seq, "", kinds.as_deref()) {
        Ok(text) => {
            sys::out(&text);
            0
        }
        Err(e) if missing(&e) => 0,
        Err(e) => die(&format!("cel inbox export: {name}: {e}")),
    }
}

/// A mailbox's complete lines after `after`, those of `kinds` alone when it is
/// given, as they are printed: `tag`, the seq and a tab with `seq`, and the
/// line as it is kept. In one piece, since a mailbox has tens of thousands of
/// lines and each write is a system call.
fn read(
    ctx: &Ctx,
    ws: &str,
    after: Option<u64>,
    seq: bool,
    tag: &str,
    kinds: Option<&[String]>,
) -> std::io::Result<Vec<u8>> {
    let mut out = Vec::new();
    let mut put = |at: Option<u64>, raw: &[u8]| {
        if kinds.is_some_and(|k| !kind_wanted(raw, k)) {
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

/// Whether a line is a record of one of `kinds` (`--kind`): a JSON object
/// whose `kind` is named. A line that does not parse is no record.
fn kind_wanted(raw: &[u8], kinds: &[String]) -> bool {
    let Ok(text) = std::str::from_utf8(raw) else {
        return false;
    };
    // The parse is only for a line that gives some `kind` one of the names:
    // most mail is of other kinds.
    let named = text.match_indices("\"kind\"").any(|(at, key)| {
        text[at + key.len()..]
            .trim_start()
            .strip_prefix(':')
            .and_then(|v| v.trim_start().strip_prefix('"'))
            .and_then(|v| v.split_once('"'))
            .is_some_and(|(v, _)| kinds.iter().any(|k| k == v))
    });
    named
        && cel_format::json::parse_object(text).is_some_and(
            |v| matches!(v.get("kind"), Some(Value::Str(k)) if kinds.iter().any(|w| w == k)),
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
            None => return die(
                "cel inbox cursors: no workspace - name one with --workspace, or --all-workspaces",
            ),
        }
    };
    for ws in names {
        for name in ctx.mail.cursors(&ws) {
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
    use super::kind_wanted;

    #[test]
    fn a_line_is_kept_by_its_kind_only() {
        let kinds = vec!["decision".to_string(), "resolution".to_string()];
        let wanted = |raw: &[u8]| kind_wanted(raw, &kinds);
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
}
