//! `cel store verify`: the store against the folder of files it came from.
//!
//! Two passes, and the first difference ends the run with its name. First the
//! bytes, record by record: each mailbox's lines and their newlines, each
//! archive's lines, each cursor's bytes, and the set of names on each side.
//! Then the meaning: what each reader sees unread and what each recipient has
//! open, computed once from the files (cel-format's own scan and cursors) and
//! once from the store's rows (its SQL), and compared.

use crate::db::{self, Store};
use crate::import::{cursor_files, file_workspaces};
use crate::mailboxes::{cursor_body, text_lines};
use crate::semantics::{self, Meaning};
use cel_format::mailboxes::{Files, Mailboxes};
use std::collections::BTreeSet;
use std::io;
use std::path::Path;

/// What verify found: one line per mailbox that was checked, and the first
/// difference, if there was one (the run stops there).
#[derive(Debug, Default)]
pub struct Verdict {
    pub lines: Vec<String>,
    pub difference: Option<String>,
    pub total: String,
}

pub fn verify(src: &Path, store: &Store) -> io::Result<Verdict> {
    let files = Files::open(src);
    let mut wss = file_workspaces(src)?;
    wss.extend(db::known(&store.connect()?)?);
    let (mut boxes, mut records, mut cursors) = (0usize, 0usize, 0usize);
    let mut v = Verdict::default();
    for ws in wss {
        match check_one(src, &*files, store, &ws)? {
            Ok(c) => {
                boxes += usize::from(c.mailbox);
                records += c.records;
                cursors += c.cursors;
                v.lines.push(c.line);
            }
            Err(diff) => {
                v.difference = Some(diff);
                return Ok(v);
            }
        }
    }
    v.total = format!("total: {boxes} mailboxes, {records} records, {cursors} cursors - identical");
    Ok(v)
}

/// What one checked mailbox counted, for the total.
struct Checked {
    line: String,
    mailbox: bool,
    records: usize,
    cursors: usize,
}

/// One mailbox: the bytes first, then the meaning. The outer `Result` is for
/// a failure that stops the run; the inner one is the difference found.
fn check_one(
    src: &Path,
    files: &dyn Mailboxes,
    store: &Store,
    ws: &str,
) -> io::Result<Result<Checked, String>> {
    let c = store.connect()?;
    let file_mail = match std::fs::read(src.join(format!("{ws}.jsonl"))) {
        Ok(b) => Some(b),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e),
    };
    let in_store = db::mailbox_exists(&c, ws)?;
    match (&file_mail, in_store) {
        (Some(_), false) => {
            return Ok(Err(format!(
                "{ws}: the mailbox is in the files but not in the store - run cel store import"
            )))
        }
        (None, true) => {
            return Ok(Err(format!(
                "{ws}: the store holds a mailbox that the files do not"
            )))
        }
        _ => {}
    }
    let mut records = 0usize;
    if let Some(bytes) = &file_mail {
        let rows = db::rows(&c, ws)?;
        records = rows.iter().filter(|r| r.rec).count();
        let Ok(want) = text_lines(bytes) else {
            return Ok(Err(format!("{ws}: the file is not UTF-8 text")));
        };
        let have: Vec<(&str, bool)> = rows.iter().map(|r| (r.raw.as_str(), r.nl)).collect();
        for i in 0..want.len().max(have.len()) {
            match (want.get(i), have.get(i)) {
                (Some(w), Some(h)) if w == h => {}
                (Some(w), Some(h)) => {
                    let field = if w.0 != h.0 { "text" } else { "newline" };
                    return Ok(Err(format!(
                        "{ws}: line {} differs in its {field}: the file has {:?}, the store {:?}",
                        i + 1,
                        w.0,
                        h.0
                    )));
                }
                (Some(w), None) => {
                    return Ok(Err(format!(
                        "{ws}: the file has line {} ({:?}) and the store does not",
                        i + 1,
                        w.0
                    )))
                }
                (None, Some(h)) => {
                    return Ok(Err(format!(
                        "{ws}: the store has line {} ({:?}) and the file does not",
                        i + 1,
                        h.0
                    )))
                }
                (None, None) => unreachable!("the loop stops at the longer side"),
            }
        }
    }
    let arc_file = match std::fs::read(src.join(format!("{ws}.archive.jsonl"))) {
        Ok(b) => Some(b),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e),
    };
    let mut arc_store = Vec::new();
    {
        let mut st = c
            .prepare("SELECT raw, nl FROM mail_archive WHERE ws = ?1 ORDER BY seq")
            .map_err(io::Error::other)?;
        for row in st
            .query_map([ws], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? == 1))
            })
            .map_err(io::Error::other)?
        {
            let (raw, nl) = row.map_err(io::Error::other)?;
            arc_store.extend_from_slice(raw.as_bytes());
            if nl {
                arc_store.push(b'\n');
            }
        }
    }
    let arc_lines = c
        .query_row(
            "SELECT COUNT(*) FROM mail_archive WHERE ws = ?1",
            [ws],
            |r| r.get::<_, i64>(0),
        )
        .map_err(io::Error::other)? as usize;
    let arc_file_bytes = arc_file.unwrap_or_default();
    if arc_file_bytes != arc_store {
        let at = arc_file_bytes
            .iter()
            .zip(arc_store.iter())
            .position(|(a, b)| a != b)
            .unwrap_or(arc_file_bytes.len().min(arc_store.len()));
        return Ok(Err(format!(
            "{ws}: the archive differs at byte {at}: the file has {} bytes, the store {}",
            arc_file_bytes.len(),
            arc_store.len()
        )));
    }
    let src_cursors = cursor_files(src, ws)?;
    let store_names: BTreeSet<String> = store.cursors(ws).into_iter().collect();
    let file_names: BTreeSet<String> = src_cursors.keys().cloned().collect();
    if let Some(n) = file_names.difference(&store_names).next() {
        return Ok(Err(format!(
            "{ws}: cursor {n} is in the files but not in the store"
        )));
    }
    if let Some(n) = store_names.difference(&file_names).next() {
        return Ok(Err(format!(
            "{ws}: cursor {n} is in the store but not in the files"
        )));
    }
    for (name, path) in &src_cursors {
        let want = std::fs::read(path)?;
        let have = cursor_body(&c, ws, name)?.unwrap_or_default();
        if want != have.as_bytes() {
            return Ok(Err(format!(
                "{ws}: cursor {name} differs: the file has {} bytes, the store {}",
                want.len(),
                have.len()
            )));
        }
    }
    // The meaning, from both sides.
    let fm = semantics::of_files(files, ws)?;
    let sm = semantics::of_store(store, ws)?;
    if let Some(why) = meaning_difference(ws, &fm, &sm) {
        return Ok(Err(why));
    }
    let archive = arc_lines;
    let cursors = store_names.len();
    Ok(Ok(Checked {
        line: format!(
            "{ws}: {records} records, {archive} archive, {cursors} cursors - identical; unread identical for {} readers; open identical",
            fm.unread.len()
        ),
        mailbox: in_store,
        records,
        cursors,
    }))
}

/// The first reader or recipient whose meaning differs, named with both sides.
fn meaning_difference(ws: &str, fm: &Meaning, sm: &Meaning) -> Option<String> {
    for (key, want) in &fm.unread {
        let have = sm.unread.get(key);
        if have != Some(want) {
            return Some(format!(
                "{ws}: reader {key} sees {} unread in the files and {} in the store",
                want.len(),
                have.map_or(0, Vec::len)
            ));
        }
    }
    if let Some(key) = sm.unread.keys().find(|k| !fm.unread.contains_key(*k)) {
        return Some(format!(
            "{ws}: the store has a reader {key} the files do not"
        ));
    }
    for (who, want) in &fm.open {
        let have = sm.open.get(who);
        if have != Some(want) {
            return Some(format!(
                "{ws}: recipient {who} has {} open items in the files and {} in the store",
                want.len(),
                have.map_or(0, Vec::len)
            ));
        }
    }
    if let Some(who) = sm.open.keys().find(|k| !fm.open.contains_key(*k)) {
        return Some(format!(
            "{ws}: the store has a recipient {who} the files do not"
        ));
    }
    None
}
