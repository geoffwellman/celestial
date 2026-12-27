//! The mailbox file (docs/mailbox-contract.md): where it lives, how a line
//! is read (torn versus corrupt), the records written into it, and the lock
//! every writer holds on the file itself. Programs reach the file through
//! [`crate::mailboxes`]; what is public here is the format alone.

use crate::json::Value;
use crate::{journal, lock};
use std::fs::File;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

/// `$CEL_INBOX_DIR`, else `${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox`.
pub fn inbox_dir() -> PathBuf {
    match std::env::var("CEL_INBOX_DIR") {
        Ok(d) if !d.is_empty() => PathBuf::from(d),
        _ => box_inbox_dir(),
    }
}

/// This box's own inbox, whatever `CEL_INBOX_DIR` says:
/// `${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox`.
pub fn box_inbox_dir() -> PathBuf {
    let data = std::env::var("XDG_DATA_HOME")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| format!("{}/.local/share", std::env::var("HOME").unwrap_or_default()));
    PathBuf::from(data).join("cel/inbox")
}

pub(crate) fn mailbox_path(dir: &Path, ws: &str) -> PathBuf {
    dir.join(format!("{ws}.jsonl"))
}

/// `<ws>.<recipient>.cursor`, or `<ws>.<recipient>.<reader>.cursor`.
pub(crate) fn cursor_path(dir: &Path, ws: &str, recipient: &str, reader: Option<&str>) -> PathBuf {
    match reader {
        Some(r) if !r.is_empty() => dir.join(format!("{ws}.{recipient}.{r}.cursor")),
        _ => dir.join(format!("{ws}.{recipient}.cursor")),
    }
}

/// One record: its place in the mailbox (`seq`, its byte offset in the
/// file), its 1-based line number, the object.
#[derive(Clone, Debug)]
pub struct Entry {
    pub seq: u64,
    pub line: usize,
    pub value: Value,
}

/// Why a mailbox is corrupt: the 1-based line, and what is wrong with it.
#[derive(Clone, Debug, PartialEq)]
pub struct Corrupt {
    pub line: usize,
    pub why: String,
}

/// What a pass over the bytes found. Records stop at the first corrupt
/// complete line, so `entries` is then a floor.
#[derive(Clone, Debug, Default)]
pub struct Scan {
    pub entries: Vec<Entry>,
    pub corrupt: Option<Corrupt>,
    /// Offset just past the last complete line read.
    pub end: u64,
    /// Lines counted up to `end`.
    pub lines: usize,
    /// The bytes after the last newline, when they are not just whitespace:
    /// a last line without its newline.
    pub tail: Option<Vec<u8>>,
    /// A line was the literal `null`: no record (jq's selectors pass it
    /// over), though `jq .to` streams it as one with no fields.
    pub null_line: bool,
}

fn blank(b: &[u8]) -> bool {
    b.iter().all(|c| matches!(c, b' ' | b'\t' | b'\r'))
}

/// Classifies one complete line: Ok(None) to skip (blank, or `null`, which
/// jq's selectors pass over), Ok(Some) a record, Err a corrupt line.
pub fn parse_line(raw: &[u8]) -> Result<Option<Value>, String> {
    if blank(raw) {
        return Ok(None);
    }
    let text = String::from_utf8_lossy(raw);
    match crate::json::parse(&text) {
        Ok(v @ Value::Obj(_)) => Ok(Some(v)),
        Ok(Value::Null) => Ok(None),
        Ok(_) => Err("a line is not a JSON object".into()),
        Err(e) => Err(e),
    }
}

/// Reads complete lines of `bytes`, which start at offset `base` and line
/// number `first_line` (1-based) of the file.
pub fn scan(bytes: &[u8], base: u64, first_line: usize) -> Scan {
    let mut s = Scan {
        end: base,
        lines: first_line.saturating_sub(1),
        ..Scan::default()
    };
    let mut pos = 0usize;
    while let Some(nl) = bytes[pos..].iter().position(|&b| b == b'\n') {
        let raw = &bytes[pos..pos + nl];
        let line = s.lines + 1;
        s.null_line |= raw.trim_ascii() == b"null";
        match parse_line(raw) {
            Ok(Some(value)) => s.entries.push(Entry {
                seq: base + pos as u64,
                line,
                value,
            }),
            Ok(None) => {}
            Err(why) => {
                s.corrupt = Some(Corrupt { line, why });
                return s;
            }
        }
        s.lines = line;
        pos += nl + 1;
        s.end = base + pos as u64;
    }
    let rest = &bytes[pos..];
    s.tail = (!blank(rest)).then(|| rest.to_vec());
    s
}

impl Scan {
    /// A last line without its newline is a write in progress only while
    /// someone else holds the mailbox lock: then it is left for later. With
    /// the lock free (or held by the reader itself) no writer can finish it,
    /// so it is read as jq reads it - a whole object is a record, anything
    /// else makes the mailbox corrupt.
    pub(crate) fn settle_torn(&mut self, path: &Path, we_hold_the_lock: bool) {
        let Some(tail) = self.tail.take() else { return };
        self.null_line |= tail.trim_ascii() == b"null";
        if self.corrupt.is_some() || !(we_hold_the_lock || !lock::is_held(path)) {
            return;
        }
        let line = self.lines + 1;
        match parse_line(&tail) {
            Ok(Some(value)) => self.entries.push(Entry {
                seq: self.end,
                line,
                value,
            }),
            Ok(None) => {}
            Err(_) => {
                self.corrupt = Some(Corrupt {
                    line,
                    why: "the last line is unfinished".into(),
                })
            }
        }
    }
}

/// The whole mailbox, read and scanned; None when there is no file.
pub(crate) fn load(
    path: &Path,
    we_hold_the_lock: bool,
    open: crate::mailboxes::OpenFile,
) -> io::Result<Option<Scan>> {
    let bytes = match crate::mailboxes::read_bytes(open, path) {
        Ok(b) => b,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    let mut s = scan(&bytes, 0, 1);
    s.settle_torn(path, we_hold_the_lock);
    Ok(Some(s))
}

/// The text after `inbox: <file> is corrupt`, as `(<why>)`.
pub fn corrupt_reason(c: &Corrupt) -> String {
    if c.why == "a line is not a JSON object" {
        format!("line {}: {}", c.line, c.why)
    } else {
        format!("line {} does not parse: {}", c.line, c.why)
    }
}

/// A new item: `{id, ts, to, from, kind, message, cwd, pane}` (+ `fp`).
#[allow(clippy::too_many_arguments)]
pub fn new_item(
    id: &str,
    ts: &str,
    to: &str,
    from: &str,
    kind: &str,
    message: &str,
    cwd: &str,
    pane: &str,
    fp: &str,
) -> Value {
    let mut v = Value::obj([
        ("id", Value::str(id)),
        ("ts", Value::str(ts)),
        ("to", Value::str(to)),
        ("from", Value::str(from)),
        ("kind", Value::str(kind)),
        ("message", Value::str(message)),
        ("cwd", Value::str(cwd)),
        ("pane", Value::str(pane)),
    ]);
    if !fp.is_empty() {
        v.set("fp", Value::str(fp));
    }
    v
}

/// A repeat of an open condition: `{id, ts, to, from, kind: "update", ref, message}`.
pub fn update(id: &str, ts: &str, to: &str, from: &str, r: &str, message: &str) -> Value {
    Value::obj([
        ("id", Value::str(id)),
        ("ts", Value::str(ts)),
        ("to", Value::str(to)),
        ("from", Value::str(from)),
        ("kind", Value::str("update")),
        ("ref", Value::str(r)),
        ("message", Value::str(message)),
    ])
}

/// `{id, ts, kind: "resolution", ref, by, to, message: "resolved by <by>"}`.
pub fn resolution(id: &str, ts: &str, r: &str, by: &str, to: &str) -> Value {
    Value::obj([
        ("id", Value::str(id)),
        ("ts", Value::str(ts)),
        ("kind", Value::str("resolution")),
        ("ref", Value::str(r)),
        ("by", Value::str(by)),
        ("to", Value::str(to)),
        ("message", Value::str(format!("resolved by {by}"))),
    ])
}

/// A mailbox held under its lock: the file itself, opened for append, with
/// any unfinished migration journal completed before it is handed out.
pub(crate) struct Locked {
    pub file: File,
    pub path: PathBuf,
    /// How the mailbox is read back (see `mailboxes::OpenFile`).
    pub open: crate::mailboxes::OpenFile,
}

/// Takes the lock on `<dir>/<ws>.jsonl` (creating it) and finishes a
/// pending `migrate` journal first. `open` reads the mailbox back.
pub(crate) fn lock_mailbox(
    dir: &Path,
    ws: &str,
    open: crate::mailboxes::OpenFile,
) -> io::Result<Locked> {
    let path = mailbox_path(dir, ws);
    let file = lock::open_append(&path)?;
    lock::lock(&file)?;
    journal::finish_pending(dir, ws, open)?;
    Ok(Locked { file, path, open })
}

impl Locked {
    /// One whole line, one write.
    pub fn append(&self, line: &str) -> io::Result<()> {
        let mut b = Vec::with_capacity(line.len() + 1);
        b.extend_from_slice(line.as_bytes());
        b.push(b'\n');
        (&self.file).write_all(&b)
    }

    pub fn load(&self) -> io::Result<Scan> {
        Ok(load(&self.path, true, self.open)?.unwrap_or_default())
    }
}

/// `<ws>.generation`: moved by every rewrite of the mailbox in place.
pub(crate) fn generation_path(dir: &Path, ws: &str) -> PathBuf {
    dir.join(format!("{ws}.generation"))
}

/// The mailbox's generation: 0 until its first rewrite in place, None when
/// the file is there but does not read as one (then nothing is trusted).
pub(crate) fn generation(dir: &Path, ws: &str) -> Option<u64> {
    match std::fs::read_to_string(generation_path(dir, ws)) {
        Ok(t) => t.trim_end().parse().ok(),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Some(0),
        Err(_) => None,
    }
}

/// Moves the generation, by rename: above the old one and above the clock
/// in nanoseconds, so a generation file removed by hand never brings back
/// a value an unread index was saved under.
fn move_generation(dir: &Path, ws: &str) -> io::Result<()> {
    let p = generation_path(dir, ws);
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos() as u64);
    let next = generation(dir, ws).unwrap_or(0).max(now).wrapping_add(1);
    let tmp = dir.join(format!("{ws}.generation.tmp"));
    std::fs::write(&tmp, format!("{next}\n"))
        .and_then(|()| std::fs::rename(&tmp, &p))
        .map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", p.display())))
}

/// Runs `rewrite`, a rewrite of `<dir>/<ws>.jsonl` in place, under the
/// mailbox lock the caller holds. The generation moves before the first byte
/// changes and again after the last, so an unread index taken from the file
/// as it was, or half way through, is never trusted again: whatever size the
/// file ends at, whatever line ends it, in whichever clock tick. A rewrite
/// killed half way has still moved it once, past every index taken before
/// it began.
pub fn rewrite_in_place<T>(
    dir: &Path,
    ws: &str,
    rewrite: impl FnOnce() -> io::Result<T>,
) -> io::Result<T> {
    move_generation(dir, ws)?;
    let done = rewrite();
    let moved = move_generation(dir, ws);
    let v = done?;
    moved?;
    Ok(v)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn torn_tail_is_not_a_record_and_a_bad_complete_line_is_corrupt() {
        let b = b"{\"id\":\"1\"}\n\n{\"id\":\"2\"}\n{\"id\":\"3";
        let s = scan(b, 0, 1);
        assert_eq!(s.entries.len(), 2);
        assert!(s.tail.is_some());
        assert!(s.corrupt.is_none());
        assert_eq!(s.lines, 3);
        assert_eq!(s.end, 23);
        let s = scan(b"{\"id\":\"1\"}\nnope\n{\"id\":\"2\"}\n", 0, 1);
        assert_eq!(s.entries.len(), 1);
        assert_eq!(s.corrupt.unwrap().line, 2);
        let s = scan(b"[1]\n", 0, 1);
        assert_eq!(
            corrupt_reason(&s.corrupt.unwrap()),
            "line 1: a line is not a JSON object"
        );
    }

    #[test]
    fn a_torn_tail_is_corrupt_once_nobody_holds_the_lock() {
        let d = std::env::temp_dir().join(format!("cel-mbx-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let p = d.join("w.jsonl");
        std::fs::write(&p, "{\"id\":\"1\"}\n{\"id\":\"9").unwrap();
        let held = lock::open_append(&p).unwrap();
        lock::lock(&held).unwrap();
        assert!(load(&p, false, |p| std::fs::File::open(p))
            .unwrap()
            .unwrap()
            .corrupt
            .is_none());
        drop(held);
        assert_eq!(
            load(&p, false, |p| std::fs::File::open(p))
                .unwrap()
                .unwrap()
                .corrupt
                .unwrap()
                .line,
            2
        );
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn records_have_the_bash_field_order() {
        assert_eq!(
            new_item("1", "t", "root", "w", "decision", "m", "/c", "", "k").compact(),
            r#"{"id":"1","ts":"t","to":"root","from":"w","kind":"decision","message":"m","cwd":"/c","pane":"","fp":"k"}"#
        );
        assert_eq!(
            resolution("2", "t", "1", "me", "root").compact(),
            r#"{"id":"2","ts":"t","kind":"resolution","ref":"1","by":"me","to":"root","message":"resolved by me"}"#
        );
        assert_eq!(
            update("3", "t", "root", "w", "1", "again").compact(),
            r#"{"id":"3","ts":"t","to":"root","from":"w","kind":"update","ref":"1","message":"again"}"#
        );
    }
}
