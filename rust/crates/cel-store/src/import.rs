//! `cel store import`: the mailboxes, archives and cursors of a folder of
//! files, into the store files beside it, one workspace at a time (design
//! section 4).
//!
//! The source folder is only read. Each workspace is locked in the order the
//! writers take the locks: its import lock, its decide lock, then its mailbox,
//! and then its store's. Nothing is created, written or renamed in the folder,
//! so an interrupted migration is refused rather than finished (finishing it
//! would write the file).
//!
//! Each workspace is imported in its own transaction, in its own store file. A
//! refusal (a corrupt line, a store changed since its import, a damaged store
//! file) refuses that workspace alone: the others are imported all the same. A
//! refusal writes nothing and makes no store file. A mailbox that grew since the
//! last import has only its new lines added; any other change imports it again
//! whole.

use crate::db::{self, IoExt, Store};
use cel_format::json;
use cel_format::mailbox::{corrupt_reason, parse_line, Corrupt};
use rusqlite::{params, Connection};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

/// What one import did: a line per workspace, and the refusals (a workspace
/// that was not imported, with the reason).
#[derive(Debug, Default)]
pub struct Outcome {
    pub lines: Vec<String>,
    pub refused: Vec<String>,
}

/// One line of a file: its text, whether it is a record, whether a newline
/// ended it.
pub(crate) type FileLine = (String, bool, bool);

/// The workspaces a folder of files holds anything of: each `<ws>.jsonl`, each
/// `<ws>.archive.jsonl`, and each `<ws>.<name>.cursor` of a workspace with
/// neither (its name is then what comes before the first dot).
pub fn file_workspaces(src: &Path) -> io::Result<BTreeSet<String>> {
    let (mut set, mut cursors) = (BTreeSet::new(), Vec::new());
    for e in std::fs::read_dir(src)? {
        let name = e?.file_name().to_string_lossy().into_owned();
        let ws = name
            .strip_suffix(".archive.jsonl")
            .or_else(|| name.strip_suffix(".jsonl"));
        if let Some(ws) = ws.filter(|w| !w.is_empty()) {
            set.insert(ws.to_string());
        } else if let Some(c) = name.strip_suffix(".cursor") {
            cursors.push(c.to_string());
        }
    }
    for c in cursors {
        let theirs = |ws: &String| {
            c.strip_prefix(ws.as_str())
                .is_some_and(|r| r.starts_with('.'))
        };
        if let Some((ws, name)) = c.split_once('.') {
            if !ws.is_empty() && !name.is_empty() && !set.iter().any(theirs) {
                set.insert(ws.to_string());
            }
        }
    }
    Ok(set)
}

/// Imports the workspaces of `src` into the store files of `store`, each one
/// named in `only` (every one when `only` is empty). `Err` only for a failure
/// that stops the whole run (a folder that cannot be read); a workspace that
/// cannot be imported is in `refused`.
///
/// The files are taken over the store only while the store is a copy of them:
/// a workspace changed in the store since its last import, or whose mail is
/// only in the store, is refused, unless `replace` names it: there the files
/// win.
pub fn import(
    src: &Path,
    store: &Store,
    replace: &BTreeSet<String>,
    only: &BTreeSet<String>,
) -> io::Result<Outcome> {
    std::fs::create_dir_all(store.dir())?;
    let mut wss = file_workspaces(src)?;
    wss.extend(store.names()?);
    if let Some(ws) = replace.iter().chain(only).find(|w| !wss.contains(*w)) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("--workspace or --replace {ws}: neither the files nor the store know that workspace - nothing was imported"),
        ));
    }
    let mut out = Outcome::default();
    for ws in wss.iter().filter(|w| only.is_empty() || only.contains(*w)) {
        match import_one(store, src, ws, replace.contains(ws)) {
            Ok(line) => out.lines.push(line),
            Err(why) => out.refused.push(why),
        }
    }
    Ok(out)
}

/// A source's lock, taken on a descriptor opened for reading. None when the
/// file does not exist.
fn hold_source(p: &Path) -> io::Result<Option<File>> {
    match crate::modes::open_read(p) {
        Ok(f) => {
            cel_format::lock::lock(&f)?;
            Ok(Some(f))
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

fn read_opt(p: &Path) -> io::Result<Option<Vec<u8>>> {
    match crate::modes::read(p) {
        Ok(b) => Ok(Some(b)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

pub(crate) fn sha_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// The provenance a source is recorded with: its size, its sha256 and its mode.
pub(crate) struct Provenance {
    pub size: u64,
    pub sha256: String,
    pub mode: u32,
}

pub(crate) fn provenance_of(bytes: &[u8], mode: u32) -> Provenance {
    Provenance {
        size: bytes.len() as u64,
        sha256: sha_hex(bytes),
        mode,
    }
}

pub(crate) fn provenance_text(p: &Provenance) -> String {
    format!(
        "{{\"size\":{},\"sha256\":\"{}\",\"mode\":{}}}",
        p.size, p.sha256, p.mode
    )
}

pub(crate) fn provenance_read(text: &str) -> Option<Provenance> {
    let v = json::parse(text).ok()?;
    Some(Provenance {
        size: v.get("size")?.interp().parse().ok()?,
        sha256: v.get_str("sha256")?.to_string(),
        mode: v.get("mode")?.interp().parse().ok()?,
    })
}

/// The mode a source is recorded with: its own, unless it is sealed (no owner
/// write bit). A seal keeps the mode the record already has, so a sealed file
/// records that mode again; a file with no record is 0644, the mode cel gives
/// a file it makes.
fn mode_now(p: &Path, recorded: Option<u32>) -> io::Result<u32> {
    let m = std::fs::metadata(p)?.permissions().mode() & 0o7777;
    if m & 0o200 != 0 {
        return Ok(m);
    }
    Ok(recorded.unwrap_or(0o644))
}

/// The lines of a mailbox file, each checked: a line that does not parse as
/// a record, or is not UTF-8, refuses the file and names its line.
pub(crate) fn classify(bytes: &[u8]) -> Result<Vec<FileLine>, String> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    let ends = bytes.ends_with(b"\n");
    let body = bytes.strip_suffix(b"\n").unwrap_or(bytes);
    let n = body.split(|&b| b == b'\n').count();
    let mut out = Vec::with_capacity(n);
    for (i, raw) in body.split(|&b| b == b'\n').enumerate() {
        let line = i + 1;
        let text = std::str::from_utf8(raw).map_err(|_| format!("line {line} is not UTF-8"))?;
        let rec = match parse_line(raw) {
            Ok(Some(_)) => true,
            Ok(None) => false,
            Err(why) => return Err(corrupt_reason(&Corrupt { line, why })),
        };
        out.push((text.to_string(), rec, ends || i + 1 < n));
    }
    Ok(out)
}

/// The lines of an archive file: text only (an archive keeps the records prune
/// moved, and no line of it is judged).
pub(crate) fn archive_lines(bytes: &[u8]) -> Result<Vec<(String, bool)>, String> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    let ends = bytes.ends_with(b"\n");
    let body = bytes.strip_suffix(b"\n").unwrap_or(bytes);
    let n = body.split(|&b| b == b'\n').count();
    body.split(|&b| b == b'\n')
        .enumerate()
        .map(|(i, raw)| {
            std::str::from_utf8(raw)
                .map(|t| (t.to_string(), ends || i + 1 < n))
                .map_err(|_| format!("archive line {} is not UTF-8", i + 1))
        })
        .collect()
}

/// The cursor files of `ws`, by the name rule cel-format uses: `<ws>.<name>.cursor`.
pub(crate) fn cursor_files(
    src: &Path,
    ws: &str,
) -> io::Result<BTreeMap<String, std::path::PathBuf>> {
    let prefix = format!("{ws}.");
    let mut out = BTreeMap::new();
    for e in std::fs::read_dir(src)? {
        let e = e?;
        let file = e.file_name().to_string_lossy().into_owned();
        if !(file.starts_with(&prefix) && file.ends_with(".cursor"))
            || file.len() <= prefix.len() + 7
        {
            continue;
        }
        if !e.path().is_file() {
            continue;
        }
        let name = file[prefix.len()..file.len() - 7].to_string();
        out.insert(name, e.path());
    }
    Ok(out)
}

/// How a source compares with what the store holds for it.
enum Plan {
    /// The same bytes as the last import.
    Same,
    /// The same start, and new lines after it: only those are added.
    Grew,
    /// Anything else: imported again whole.
    Whole,
}

fn plan(bytes: &[u8], prev: Option<&Provenance>) -> Plan {
    let Some(p) = prev else {
        return Plan::Whole;
    };
    let size = bytes.len() as u64;
    if p.size == size && p.sha256 == sha_hex(bytes) {
        return Plan::Same;
    }
    // Only a start that ended on a newline is an earlier file: a line cut
    // there would have been joined to the new bytes.
    let at = p.size as usize;
    if size > p.size && (at == 0 || bytes[at - 1] == b'\n') && sha_hex(&bytes[..at]) == p.sha256 {
        return Plan::Grew;
    }
    Plan::Whole
}

/// One workspace, as a refusal or its report line. Any failure of the store
/// itself is this workspace's refusal, named with its file.
fn import_one(store: &Store, src: &Path, ws: &str, replace: bool) -> Result<String, String> {
    match db::naming(&store.file(ws), import_ws(store, src, ws, replace)) {
        Ok(r) => r,
        Err(e) => Err(format!("{ws}: {e} - nothing of {ws} was imported")),
    }
}

fn import_ws(
    store: &Store,
    src: &Path,
    ws: &str,
    replace: bool,
) -> io::Result<Result<String, String>> {
    // Locks first, in the writers' order: this workspace's import lock, then
    // the decide lock, then the mailbox, the file's and the store's.
    let _import = store.import_lock(ws)?;
    let _decide = hold_source(&src.join(format!("{ws}.decide.lock")))?;
    let _mailbox = hold_source(&src.join(format!("{ws}.jsonl")))?;
    let _stored = store.lock(ws)?;
    import_locked(store, src, ws, replace)
}

/// [`import_ws`] for a caller that holds the workspace's locks already: the
/// switch, which must hold them from its import to its last step. Taking them
/// again here would wait on the caller's own hold.
pub(crate) fn import_locked(
    store: &Store,
    src: &Path,
    ws: &str,
    replace: bool,
) -> io::Result<Result<String, String>> {
    let mail_path = src.join(format!("{ws}.jsonl"));
    if src.join(format!("{ws}.migrate.pending")).exists() {
        return Ok(Err(format!(
            "{ws}: an interrupted migration is waiting to be finished - finish it with cel inbox migrate --apply, then import; nothing of {ws} was imported"
        )));
    }
    let mail = read_opt(&mail_path)?;
    let arc_path = src.join(format!("{ws}.archive.jsonl"));
    let arc = read_opt(&arc_path)?;
    let cursors = cursor_files(src, ws)?;

    // Check everything before writing anything: a refusal writes nothing and
    // makes no store file. The check reads the store as it is; a damaged file
    // refuses this workspace alone.
    let read = match store.open_read(ws) {
        Ok(r) => r,
        Err(e) => return Ok(Err(format!("{ws}: {e} - not imported"))),
    };
    if let Some(c) = read.as_ref() {
        if db::in_charge(c)? {
            return Ok(Err(format!(
                "{ws}: the store is in charge of its mail (switched) - not imported; cel store back {ws} brings the files back first"
            )));
        }
    }
    if !replace {
        if let Some(why) = only_here(read.as_ref(), mail.is_some(), arc.is_some())? {
            return Ok(Err(format!(
                "{ws}: {why} - not imported; cel store import --replace {ws} takes the files instead, and what only the store holds of it is lost"
            )));
        }
    }
    drop(read);
    // Whether SQLite reads a record is a property of the text alone: an
    // in-memory connection answers it without a store file.
    let judge = Connection::open_in_memory().io()?;
    let mail_lines = match &mail {
        Some(b) => match classify(b) {
            Ok(l) => {
                for (i, (raw, rec, _)) in l.iter().enumerate() {
                    if *rec && !db::reads(&judge, raw)? {
                        return Ok(Err(format!(
                            "{ws}: {}: line {}: SQLite cannot read this record as JSON - not imported; which lines to keep is a person's decision",
                            mail_path.display(),
                            i + 1
                        )));
                    }
                }
                Some(l)
            }
            Err(why) => {
                return Ok(Err(format!(
                    "{ws}: {}: {why} - not imported; which lines to keep is a person's decision",
                    mail_path.display()
                )))
            }
        },
        None => None,
    };
    let arc_lines = match &arc {
        Some(b) => match archive_lines(b) {
            Ok(l) => Some(l),
            Err(why) => return Ok(Err(format!("{ws}: {why} - not imported"))),
        },
        None => None,
    };
    let mut cursor_bodies = Vec::new();
    for (name, path) in &cursors {
        let bytes = crate::modes::read(path)?;
        match String::from_utf8(bytes) {
            Ok(body) => cursor_bodies.push((name.clone(), body)),
            Err(_) => {
                return Ok(Err(format!(
                    "{ws}: cursor {} is not UTF-8 - not imported",
                    path.display()
                )))
            }
        }
    }

    let conn = store.open_write(ws)?;
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let done = write_one(
        &conn,
        ws,
        mail.as_deref(),
        mail_lines,
        arc.as_deref(),
        arc_lines,
        &cursor_bodies,
        &mail_path,
        &arc_path,
        replace,
    );
    match done {
        Ok(line) => {
            conn.execute_batch("COMMIT").io()?;
            db::into_file(&conn);
            Ok(Ok(line))
        }
        Err(e) => {
            let _ = conn.execute_batch("ROLLBACK");
            Err(e)
        }
    }
}

/// What only the store holds of a workspace, which an import would lose: a
/// change made in the store since the last import, or mail whose file is gone.
/// No store file holds nothing of its own.
fn only_here(read: Option<&Connection>, mail: bool, archive: bool) -> io::Result<Option<String>> {
    let Some(conn) = read else {
        return Ok(None);
    };
    if db::written(conn)? {
        return Ok(Some("the store was changed since it was imported".into()));
    }
    for (there, table, what) in [
        (mail, "mail", "mailbox"),
        (archive, "mail_archive", "archive"),
    ] {
        if there {
            continue;
        }
        let n: i64 = conn
            .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
            .io()?;
        if n > 0 {
            return Ok(Some(format!(
                "its {what} file is gone and the store holds {n} lines of it"
            )));
        }
    }
    Ok(None)
}

/// The writes of one workspace, inside its transaction. Returns its report line.
#[allow(clippy::too_many_arguments)]
fn write_one(
    conn: &Connection,
    ws: &str,
    mail: Option<&[u8]>,
    mail_lines: Option<Vec<FileLine>>,
    arc: Option<&[u8]>,
    arc_lines: Option<Vec<(String, bool)>>,
    cursor_bodies: &[(String, String)],
    mail_path: &Path,
    arc_path: &Path,
    replace: bool,
) -> io::Result<String> {
    // What the last import read, which says what is new in a file. Replacing,
    // the store may hold anything: every file is taken whole.
    let last = |key: &str| -> io::Result<Option<Provenance>> {
        if replace {
            return Ok(None);
        }
        Ok(db::meta_get(conn, key)?.and_then(|t| provenance_read(&t)))
    };
    // What this import took, in words: an import that took only cursors or an
    // archive says so, and "unchanged" is said only when nothing was taken.
    let mut took: Vec<String> = Vec::new();
    let mut records = 0usize;
    if let (Some(bytes), Some(lines)) = (mail, mail_lines) {
        let key = "import:mail";
        let prev = last(key)?;
        let mode = mode_now(mail_path, prev.as_ref().map(|p| p.mode))?;
        records = lines.iter().filter(|l| l.1).count();
        match plan(bytes, prev.as_ref()) {
            Plan::Same => {}
            Plan::Grew => {
                let at = prev.map_or(0, |p| p.size as usize);
                let tail = classify(&bytes[at..]).map_err(io::Error::other)?;
                let n = tail.len();
                insert_lines(conn, &tail)?;
                took.push(format!(
                    "took its {n} new line{}",
                    if n == 1 { "" } else { "s" }
                ));
                db::mark_changed(conn, bytes.len() as u64)?;
            }
            Plan::Whole => {
                conn.execute("DELETE FROM mail", []).io()?;
                insert_lines(conn, &lines)?;
                took.push("imported its mailbox".into());
                db::mark_changed(conn, bytes.len() as u64)?;
            }
        }
        db::mailbox_create(conn)?;
        db::meta_put(conn, key, &provenance_text(&provenance_of(bytes, mode)))?;
    } else if db::mailbox_exists(conn)? {
        // The file is gone: the store follows it, and forgets having
        // imported it, or the same file coming back would be skipped.
        conn.execute("DELETE FROM mail", []).io()?;
        conn.execute(
            "DELETE FROM meta WHERE key IN ('mailbox', 'import:mail')",
            [],
        )
        .io()?;
        db::mark_changed(conn, 0)?;
        took.push("removed its mailbox (its file is gone)".into());
    }
    let mut archived = 0usize;
    if let (Some(bytes), Some(lines)) = (arc, arc_lines) {
        let key = "import:archive";
        let prev = last(key)?;
        let mode = mode_now(arc_path, prev.as_ref().map(|p| p.mode))?;
        archived = lines.len();
        match plan(bytes, prev.as_ref()) {
            Plan::Same => {}
            Plan::Grew => {
                let at = prev.map_or(0, |p| p.size as usize);
                let tail = archive_lines(&bytes[at..]).map_err(io::Error::other)?;
                insert_archive(conn, &tail)?;
                took.push(format!(
                    "took {} archive line{}",
                    tail.len(),
                    if tail.len() == 1 { "" } else { "s" }
                ));
            }
            Plan::Whole => {
                conn.execute("DELETE FROM mail_archive", []).io()?;
                insert_archive(conn, &lines)?;
                took.push("imported its archive".into());
            }
        }
        db::meta_put(conn, key, &provenance_text(&provenance_of(bytes, mode)))?;
    } else {
        if db::meta_get(conn, "import:archive")?.is_some() {
            took.push("removed its archive (its file is gone)".into());
        }
        conn.execute("DELETE FROM mail_archive", []).io()?;
        conn.execute("DELETE FROM meta WHERE key = 'import:archive'", [])
            .io()?;
    }
    conn.execute("DELETE FROM meta WHERE key = 'written'", [])
        .io()?;
    // The cursors: the files as they are; a cursor whose file is gone is removed.
    let mut stored: BTreeMap<String, String> = {
        let mut st = conn.prepare("SELECT name, body FROM cursor").io()?;
        let rows = st
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .io()?
            .collect::<rusqlite::Result<BTreeMap<String, String>>>()
            .io()?;
        rows
    };
    let mut moved = 0usize;
    for (name, body) in cursor_bodies {
        if stored.remove(name).as_deref() != Some(body.as_str()) {
            conn.execute(
                "INSERT INTO cursor (name, body) VALUES (?1, ?2) \
                 ON CONFLICT (name) DO UPDATE SET body = excluded.body",
                params![name, body],
            )
            .io()?;
            moved += 1;
        }
    }
    moved += stored.len();
    for name in stored.keys() {
        conn.execute("DELETE FROM cursor WHERE name = ?1", params![name])
            .io()?;
    }
    if moved > 0 {
        took.push(format!(
            "took {moved} cursor change{}",
            if moved == 1 { "" } else { "s" }
        ));
    }
    let status = if took.is_empty() {
        "unchanged".to_string()
    } else {
        took.join(", ")
    };
    let cursors = cursor_bodies.len();
    Ok(format!(
        "{ws}: {records} records, {archived} archive, {cursors} cursors - {status}"
    ))
}

pub(crate) fn insert_lines(conn: &Connection, lines: &[FileLine]) -> io::Result<()> {
    let items: Vec<(&str, bool, bool)> = lines
        .iter()
        .map(|(raw, rec, nl)| (raw.as_str(), *rec, *nl))
        .collect();
    db::append_lines(conn, &items)
}

/// Adds `lines` after the archive's last line, which gets its newline first when
/// it lacks one, as [`db::append_lines`] does for the mail.
pub(crate) fn insert_archive(conn: &Connection, lines: &[(String, bool)]) -> io::Result<()> {
    if !lines.is_empty() {
        conn.execute("UPDATE mail_archive SET nl = 1 WHERE nl = 0", [])
            .io()?;
    }
    let mut st = conn
        .prepare_cached("INSERT INTO mail_archive (raw, nl) VALUES (?1, ?2)")
        .io()?;
    for (raw, nl) in lines {
        st.execute(params![raw, i64::from(*nl)]).io()?;
    }
    Ok(())
}

/// The recorded mode of a source, from its provenance (export restores it).
pub(crate) fn recorded_mode(conn: &Connection, key: &str) -> io::Result<Option<u32>> {
    Ok(db::meta_get(conn, key)?
        .and_then(|t| provenance_read(&t))
        .map(|p| p.mode))
}
