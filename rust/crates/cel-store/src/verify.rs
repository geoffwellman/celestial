//! `cel store verify`: the store files against the folder of files they came
//! from, one workspace at a time.
//!
//! A workspace the store is in charge of (switched) is checked against what its
//! switch sealed ([`check_switched`]): what came since is not a difference. Any
//! other is checked in two comparisons, and a difference names the workspace and
//! the line, reader or recipient. First the bytes, record by record: the
//! mailbox's lines and their newlines, the archive's lines, each cursor's bytes,
//! and the set of names on each side. Then the meaning: what each reader sees
//! unread and what each recipient has open, computed once from the files
//! (cel-format's own scan and cursors) and once from the store's rows (its SQL),
//! and compared. A workspace that differs does not stop the others: each is
//! checked, and the total says how many differ. Nothing is created: a workspace
//! with no store file is compared as an empty store, and reported as missing.

use crate::db::{self, IoExt, Store};
use crate::import::{self, cursor_files, file_workspaces, Provenance};
use crate::mailboxes::{cursor_body, cursor_names, cursor_places, text_lines};
use crate::semantics::{self, Meaning};
use cel_format::cursor::Cursor;
use cel_format::json::Value;
use cel_format::mailboxes::{Files, Mailboxes};
use rusqlite::{Connection, Transaction};
use std::collections::{BTreeMap, BTreeSet};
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
    // One read transaction for the whole comparison: every read of the store is of one
    // moment, so a prune or a write meanwhile is not counted half before and half after.
    let mut conn = store.open_read(ws)?;
    match conn.as_mut() {
        None => check_in(src, files, None, ws),
        Some(c) => {
            let tx = snapshot(c)?;
            check_in(src, files, Some(&*tx), ws)
        }
    }
}

/// A read transaction whose snapshot is taken now: its first read makes it, and every read
/// through it after that sees the store as it was then.
fn snapshot(c: &mut Connection) -> io::Result<Transaction<'_>> {
    let tx = c.transaction().io()?;
    tx.query_row("SELECT count(*) FROM sqlite_master", [], |_| Ok(()))
        .io()?;
    Ok(tx)
}

/// The cursor names a store holds (none without a store).
fn names_of(c: Option<&Connection>) -> io::Result<BTreeSet<String>> {
    match c {
        Some(c) => Ok(cursor_names(c)?.into_iter().collect()),
        None => Ok(BTreeSet::new()),
    }
}

/// The cursors the switch sealed: the names of the `mode:<ws>.<name>.cursor` records.
fn sealed_cursors(c: &Connection, ws: &str) -> io::Result<Vec<String>> {
    let prefix = format!("mode:{ws}.");
    Ok(db::meta_keys(c, &prefix)?
        .iter()
        .filter_map(|k| {
            k.strip_prefix(&prefix)
                .and_then(|n| n.strip_suffix(".cursor"))
                .map(str::to_string)
        })
        .collect())
}

/// [`check_one`] of one workspace, its store (`c`, read in one transaction) None when
/// there is no store file.
fn check_in(
    src: &Path,
    files: &dyn Mailboxes,
    c: Option<&Connection>,
    ws: &str,
) -> io::Result<Result<Checked, String>> {
    let file_mail = match crate::modes::read(&src.join(format!("{ws}.jsonl"))) {
        Ok(b) => Some(b),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e),
    };
    let in_store = match c {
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
    if let Some(c) = c {
        if db::in_charge(c)? {
            return check_switched(src, c, file_mail.as_deref(), ws);
        }
    }
    let rows = match c {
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
    let (arc_store, arc_lines) = archive_of(c)?;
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
    let store_names = names_of(c)?;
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
        let have = match c {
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
    let sm = match c {
        Some(c) => semantics::of_store(c)?,
        None => Meaning::default(),
    };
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

/// The records of a switched workspace's files, by their text: how many there are,
/// how many the seal covers, and which came after it (and are not in the store yet).
#[derive(Default)]
struct Filed {
    all: BTreeMap<String, usize>,
    late: BTreeSet<String>,
    sealed: usize,
}

impl Filed {
    fn add(&mut self, text: String, covered: bool) {
        if covered {
            self.sealed += 1;
        } else {
            self.late.insert(text.clone());
        }
        *self.all.entry(text).or_default() += 1;
    }
}

/// A workspace the store is in charge of, checked against what its switch sealed.
///
/// The switch recorded each sealed file's length and hash (`import:mail`,
/// `import:archive`, under its lock), so the records of before the switch are the
/// records of the files within that length. The store must hold each record of the
/// files as often as the files do, by its text: missing, changed and doubled are
/// differences. A line a writer appended after the seal that the store does not hold
/// yet is one too, until `cel store reconcile` takes it.
///
/// The cursors are compared as well. Each cursor the switch sealed must still have its
/// file and its row in the store. Each cursor of the files must be in the store at a mark
/// not behind the files' (marks compare as ids do: as strings), and each hole the store
/// has must be one the files have too, or one the files still count unread: a hole the
/// files count read is a record the reader has read, which the store now counts unread.
///
/// What came since is the store's own and no difference: its new records, the lines
/// prune moved to the archive, the places readers moved forward, resolutions. Not
/// compared: a record prune moved to the archive since the switch, whether or not it was
/// open or unread when it moved (prune moves a record its recipient has read, and one it
/// has not read or that is an open ask only after 30 days, when its recipient has no live
/// session, and verify has no roster to say whether that agent is back); the readers'
/// unread and open items, which follow from the records and the cursors; and the
/// `#merged` lines of a cursor.
fn check_switched(
    src: &Path,
    c: &Connection,
    mail: Option<&[u8]>,
    ws: &str,
) -> io::Result<Result<Checked, String>> {
    crate::switch::pause_at("verify-reading");
    let mail_seal = seal_of(c, "import:mail")?;
    let arc_seal = seal_of(c, "import:archive")?;
    let arc = read_opt(&src.join(format!("{ws}.archive.jsonl")))?;
    let mut filed = Filed::default();
    match (mail, &mail_seal) {
        (Some(bytes), Some(seal)) => {
            if let Err(why) = check_sealed(ws, &format!("{ws}.jsonl"), bytes, seal) {
                return Ok(Err(why));
            }
            let lines = match import::classify(bytes) {
                Ok(l) => l,
                Err(why) => return Ok(Err(format!("{ws}: {ws}.jsonl: {why}"))),
            };
            let mut at = 0usize;
            for (text, rec, nl) in lines {
                let covered = at < seal.size as usize;
                at += text.len() + usize::from(nl);
                if rec {
                    filed.add(text, covered);
                }
            }
        }
        (Some(_), None) => return Ok(Err(no_seal(ws, &format!("{ws}.jsonl")))),
        (None, Some(seal)) => {
            return Ok(Err(format!(
                "{ws}: {ws}.jsonl is gone: the switch sealed it at {} bytes",
                seal.size
            )))
        }
        (None, None) => {}
    }
    match (arc.as_deref(), &arc_seal) {
        (Some(bytes), Some(seal)) => {
            if let Err(why) = check_sealed(ws, &format!("{ws}.archive.jsonl"), bytes, seal) {
                return Ok(Err(why));
            }
            let lines = match import::archive_lines(bytes) {
                Ok(l) => l,
                Err(why) => return Ok(Err(format!("{ws}: {why}"))),
            };
            let mut at = 0usize;
            for (text, nl) in lines {
                let covered = at < seal.size as usize;
                at += text.len() + usize::from(nl);
                filed.add(text, covered);
            }
        }
        (Some(_), None) => return Ok(Err(no_seal(ws, &format!("{ws}.archive.jsonl")))),
        (None, Some(seal)) => {
            return Ok(Err(format!(
                "{ws}: {ws}.archive.jsonl is gone: the switch sealed it at {} bytes",
                seal.size
            )))
        }
        (None, None) => {}
    }
    let mut have: BTreeMap<String, usize> = BTreeMap::new();
    for raw in store_texts(c, "SELECT raw FROM mail WHERE rec = 1")? {
        *have.entry(raw).or_default() += 1;
    }
    // A prune may move a record to the archive between these two reads. The comparison's
    // snapshot means the archive read does not see the move, so the record is not counted twice.
    crate::switch::pause_at("verify-between-reads");
    for raw in store_texts(c, "SELECT raw FROM mail_archive")? {
        *have.entry(raw).or_default() += 1;
    }
    for (text, &n) in &filed.all {
        let h = have.get(text).copied().unwrap_or(0);
        if h > n {
            return Ok(Err(format!(
                "{ws}: a record of before the switch is doubled in the store: the files have {text:?} {n} time(s), the store {h}"
            )));
        }
        if h < n {
            return Ok(Err(if filed.late.contains(text) {
                format!("{ws}: a line the files gained after the switch sealed them is not in the store: {text:?} - cel store reconcile {ws} takes it")
            } else if let Some(u) = changed_into(text, &filed.all, &have) {
                format!("{ws}: a record of before the switch is changed in the store: the files have {text:?}, the store {u:?}")
            } else {
                format!("{ws}: a record of before the switch is missing from the store: the files have {text:?}")
            }));
        }
    }
    let src_cursors = cursor_files(src, ws)?;
    let store_places: BTreeMap<String, Cursor> = cursor_places(c)?.into_iter().collect();
    for name in sealed_cursors(c, ws)? {
        if !src_cursors.contains_key(&name) {
            return Ok(Err(format!(
                "{ws}: cursor {name} is gone: the switch sealed it, and its file is not there"
            )));
        }
    }
    for (name, path) in &src_cursors {
        let Some(stored) = store_places.get(name) else {
            return Ok(Err(format!(
                "{ws}: cursor {name} is in the files but not in the store"
            )));
        };
        let want = Cursor::parse(&String::from_utf8_lossy(&crate::modes::read(path)?));
        if stored.mark < want.mark {
            return Ok(Err(format!(
                "{ws}: cursor {name} went back: the files have its mark at {:?}, the store at {:?}",
                want.mark, stored.mark
            )));
        }
        if let Some(h) = stored
            .holes
            .iter()
            .find(|h| !want.holes.contains(*h) && !want.unread(&Value::str(h.as_str())))
        {
            return Ok(Err(format!(
                "{ws}: reader {name} has record {h} unread again in the store: its place there has a hole the files do not, and the files have it read"
            )));
        }
    }
    let have_all: usize = have.values().sum();
    let want_all: usize = filed.all.values().sum();
    let k = store_places.len();
    Ok(Ok(Checked {
        line: format!(
            "{ws}: the {} records of the switch are identical, {} came since; {k} cursors, none behind their place",
            filed.sealed,
            have_all.saturating_sub(want_all)
        ),
        mailbox: db::mailbox_exists(c)?,
        records: filed.sealed,
        cursors: k,
    }))
}

/// The provenance the switch recorded for `key` (`import:mail` or `import:archive`):
/// the length and hash of the file as the import read it under the switch's lock.
fn seal_of(c: &Connection, key: &str) -> io::Result<Option<Provenance>> {
    Ok(db::meta_get(c, key)?.and_then(|t| import::provenance_read(&t)))
}

fn no_seal(ws: &str, file: &str) -> String {
    format!("{ws}: the store holds no record of the switch's seal of {file}")
}

/// The first `seal.size` bytes of a file are the bytes the switch sealed. A file shorter
/// than that has lost records of before the switch; one changed within it has changed them.
fn check_sealed(ws: &str, file: &str, bytes: &[u8], seal: &Provenance) -> Result<(), String> {
    let size = seal.size as usize;
    if bytes.len() < size {
        return Err(format!(
            "{ws}: {file} is shorter than the switch sealed it ({} bytes, sealed at {size}): records of before the switch are missing from it",
            bytes.len()
        ));
    }
    if import::sha_hex(&bytes[..size]) != seal.sha256 {
        return Err(format!(
            "{ws}: {file} changed after the switch sealed it: its first {size} bytes are not the bytes the switch recorded"
        ));
    }
    Ok(())
}

/// The text the store holds in place of `text` when it holds a record with the same id
/// that the files do not: a record changed, not one lost.
fn changed_into<'a>(
    text: &str,
    want: &BTreeMap<String, usize>,
    have: &'a BTreeMap<String, usize>,
) -> Option<&'a str> {
    let id = id_of(text)?;
    have.iter()
        .find(|&(u, &n)| {
            n > want.get(u).copied().unwrap_or(0) && id_of(u).as_deref() == Some(id.as_str())
        })
        .map(|(u, _)| u.as_str())
}

/// A record's `id`, as its compact JSON, when it has one.
fn id_of(text: &str) -> Option<String> {
    db::value_of(text)?.get("id").map(|v| v.compact())
}

/// The first column of each row `sql` selects from the store.
fn store_texts(c: &Connection, sql: &str) -> io::Result<Vec<String>> {
    let mut st = c.prepare(sql).io()?;
    let rows = st
        .query_map([], |r| r.get::<_, String>(0))
        .io()?
        .collect::<rusqlite::Result<Vec<String>>>()
        .io()?;
    Ok(rows)
}

/// A file's bytes, closed or not (see `modes::read`); None when it is not there.
fn read_opt(p: &Path) -> io::Result<Option<Vec<u8>>> {
    match crate::modes::read(p) {
        Ok(b) => Ok(Some(b)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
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
