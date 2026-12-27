//! `cel store verify`: the store files against the folder of files they came
//! from, one workspace at a time.
//!
//! Two comparisons per workspace, and a difference names the workspace and the
//! line, reader or recipient. First the bytes, record by record: the mailbox's
//! lines and their newlines, the archive's lines, each cursor's bytes, and the
//! set of names on each side. Then the meaning: what each reader sees unread
//! and what each recipient has open, computed once from the files (cel-format's
//! own scan and cursors) and once from the store's rows (its SQL), and compared.
//! A workspace that differs does not stop the others: each is checked, and the
//! total says how many differ. Nothing is created: a workspace with no store
//! file is compared as an empty store, and reported as missing.

use crate::db::{self, IoExt, Store};
use crate::import::{cursor_files, file_workspaces};
use crate::mailboxes::{cursor_body, text_lines};
use crate::semantics::{self, Meaning};
use cel_format::mailboxes::{Files, Mailboxes};
use rusqlite::Connection;
use std::collections::BTreeSet;
use std::io;
use std::path::Path;

/// What verify found: one line per workspace that matched, the differences
/// (one per workspace that did not), and the total.
#[derive(Debug, Default)]
pub struct Verdict {
    pub lines: Vec<String>,
    pub differences: Vec<String>,
    pub total: String,
}

/// Every workspace of `src` and of `store` (or those named in `only`), each
/// checked once.
pub fn verify(src: &Path, store: &Store, only: &BTreeSet<String>) -> io::Result<Verdict> {
    let files = Files::open_with(src, crate::modes::open_read);
    let mut wss = file_workspaces(src)?;
    wss.extend(store.names()?);
    let (mut boxes, mut records, mut cursors, mut checked) = (0usize, 0usize, 0usize, 0usize);
    let mut v = Verdict::default();
    for ws in wss.iter().filter(|w| only.is_empty() || only.contains(*w)) {
        checked += 1;
        match db::naming(&store.file(ws), check_one(src, &*files, store, ws)) {
            Ok(Ok(c)) => {
                boxes += usize::from(c.mailbox);
                records += c.records;
                cursors += c.cursors;
                v.lines.push(c.line);
            }
            Ok(Err(diff)) => v.differences.push(diff),
            Err(e) => v.differences.push(format!("{ws}: {e}")),
        }
    }
    v.total = if v.differences.is_empty() {
        format!("total: {boxes} mailboxes, {records} records, {cursors} cursors - identical")
    } else {
        format!(
            "total: {checked} workspaces checked, {} different",
            v.differences.len()
        )
    };
    Ok(v)
}

/// What one checked workspace counted, for the total.
struct Checked {
    line: String,
    mailbox: bool,
    records: usize,
    cursors: usize,
}

/// The archive of a store file as its bytes, and how many lines it holds.
fn archive_of(c: Option<&Connection>) -> io::Result<(Vec<u8>, usize)> {
    let Some(c) = c else {
        return Ok((Vec::new(), 0));
    };
    let mut st = c
        .prepare("SELECT raw, nl FROM mail_archive ORDER BY seq")
        .io()?;
    let mut bytes = Vec::new();
    let mut n = 0usize;
    for row in st
        .query_map([], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? == 1))
        })
        .io()?
    {
        let (raw, nl) = row.io()?;
        bytes.extend_from_slice(raw.as_bytes());
        if nl {
            bytes.push(b'\n');
        }
        n += 1;
    }
    Ok((bytes, n))
}

/// One workspace: the bytes first, then the meaning. The outer `Result` is for
/// a failure of this workspace's store (reported as its difference); the inner
/// one is the difference found.
fn check_one(
    src: &Path,
    files: &dyn Mailboxes,
    store: &Store,
    ws: &str,
) -> io::Result<Result<Checked, String>> {
    let c = store.open_read(ws)?;
    let file_mail = match crate::modes::read(&src.join(format!("{ws}.jsonl"))) {
        Ok(b) => Some(b),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e),
    };
    let in_store = match &c {
        Some(c) => db::mailbox_exists(c)?,
        None => false,
    };
    match (&file_mail, in_store) {
        (Some(_), false) => {
            return Ok(Err(format!(
                "{ws}: the mailbox is in the files but not in the store - run cel store import --workspace {ws}"
            )))
        }
        (None, true) => {
            return Ok(Err(format!(
                "{ws}: the store holds a mailbox that the files do not"
            )))
        }
        _ => {}
    }
    let rows = match &c {
        Some(c) => db::rows(c)?,
        None => Vec::new(),
    };
    let mut records = 0usize;
    if let Some(bytes) = &file_mail {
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
    let arc_file = match crate::modes::read(&src.join(format!("{ws}.archive.jsonl"))) {
        Ok(b) => Some(b),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e),
    };
    let (arc_store, arc_lines) = archive_of(c.as_ref())?;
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
    let store_names: BTreeSet<String> = store.cursors(ws)?.into_iter().collect();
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
        let want = crate::modes::read(path)?;
        let have = match &c {
            Some(c) => cursor_body(c, name)?.unwrap_or_default(),
            None => String::new(),
        };
        if want != have.as_bytes() {
            return Ok(Err(format!(
                "{ws}: cursor {name} differs: the file has {} bytes, the store {}",
                want.len(),
                have.len()
            )));
        }
    }
    // The meaning, from both sides.
    crate::switch::pause_at("verify-reading");
    let fm = semantics::of_files(files, ws)?;
    let sm = semantics::of_store(store, ws)?;
    if let Some(why) = meaning_difference(ws, &fm, &sm) {
        return Ok(Err(why));
    }
    Ok(Ok(Checked {
        line: format!(
            "{ws}: {records} records, {arc_lines} archive, {} cursors - identical; unread identical for {} readers; open identical",
            store_names.len(),
            fm.unread.len()
        ),
        mailbox: in_store,
        records,
        cursors: store_names.len(),
    }))
}

/// One workspace checked as [`verify`] checks it: its report line when it
/// matches, its difference when it does not. The switch checks each workspace
/// it is about to put in the store's charge this way, under its locks.
pub(crate) fn check_ws(src: &Path, store: &Store, ws: &str) -> Result<String, String> {
    let files = Files::open_with(src, crate::modes::open_read);
    match db::naming(&store.file(ws), check_one(src, &*files, store, ws)) {
        Ok(Ok(c)) => Ok(c.line),
        Ok(Err(diff)) => Err(diff),
        Err(e) => Err(format!("{ws}: {e}")),
    }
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
