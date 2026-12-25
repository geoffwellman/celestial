//! `cel store switch`, `back` and `reconcile`: the store takes one
//! workspace's mail in charge, gives it back to the files, and takes what a
//! late writer put in the sealed files after the seal (docs/mailbox-contract.md,
//! protocol 2).
//!
//! A switch or a bring-back holds the workspace's four locks for its whole run,
//! in the writers' order: its import lock, `<ws>.decide.lock`, the mailbox
//! file's own flock, and `<ws>.mail.lock`, the store's. A writer of either kind
//! holds one of the last two, so none writes while one runs, and one cannot
//! begin while a writer holds a lock. Each step below is committed before the
//! next, so a kill leaves the answer of [`crate::holder`] whole:
//!   switch: import, verify, record each cursor's mode, seal the files
//!   read-only as they are, then set the store in charge (the last step);
//!   back: take late lines, write the files from the store in place, then set
//!   the files in charge (the last step) and restore their modes.
//! A switch whose verify fails leaves the files in charge and unsealed.

use crate::db::{self, IoExt, Store};
use crate::holder::{holder, Holder};
use crate::import::{self, cursor_files, FileLine};
use crate::mailboxes::cursor_body;
use crate::verify;
use cel_format::cursor::Cursor;
use cel_format::lock;
use cel_format::mailboxes::Mailboxes;
use rusqlite::Connection;
use std::fs::{self, File, Permissions};
use std::io;
use std::os::unix::fs::{FileExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Instant;

/// The step a test exits at, as a kill would leave things: only under
/// `CEL_TESTING`, as the migration journal's own test seam is.
fn kill_at(step: &str) {
    if std::env::var("CEL_TESTING").is_ok_and(|v| !v.is_empty())
        && std::env::var("CEL_STORE_KILL").is_ok_and(|v| v == step)
    {
        std::process::exit(99);
    }
}

/// The four locks of one workspace, in the writers' order, held until dropped.
struct Locks {
    _import: File,
    _decide: File,
    _file: File,
    _mail: File,
}

impl Locks {
    fn take(store: &Store, dir: &Path, ws: &str) -> io::Result<Locks> {
        let import = store.import_lock(ws)?;
        let decide = hold_file(&dir.join(format!("{ws}.decide.lock")))?;
        let file = hold_file(&dir.join(format!("{ws}.jsonl")))?;
        let mail = store.lock(ws)?;
        Ok(Locks {
            _import: import,
            _decide: decide,
            _file: file,
            _mail: mail,
        })
    }
}

fn hold_file(p: &Path) -> io::Result<File> {
    let f = lock::open_append(p)?;
    lock::lock(&f)?;
    Ok(f)
}

/// The files of `ws` a switch seals and a bring-back writes: its mailbox and
/// its archive where they exist, and each of its cursor files.
pub(crate) fn sealable_files(dir: &Path, ws: &str) -> io::Result<Vec<PathBuf>> {
    let mut v: Vec<PathBuf> = [format!("{ws}.jsonl"), format!("{ws}.archive.jsonl")]
        .iter()
        .map(|n| dir.join(n))
        .filter(|p| p.is_file())
        .collect();
    v.extend(cursor_files(dir, ws)?.into_values());
    Ok(v)
}

/// The record key of a file's mode: the import's for the mailbox and archive,
/// the switch's own (`mode:<file name>`) for a cursor.
fn mode_key(ws: &str, name: &str) -> String {
    if name == format!("{ws}.jsonl") {
        "import:mail".to_string()
    } else if name == format!("{ws}.archive.jsonl") {
        "import:archive".to_string()
    } else {
        format!("mode:{name}")
    }
}

/// The mode a sealed file had before its seal. A file with no record has 0644,
/// the mode cel gives a file it makes.
pub(crate) fn recorded_mode(dir: &Path, ws: &str, file: &Path) -> io::Result<u32> {
    let Some(conn) = Store::at(dir).open_read(ws)? else {
        return Ok(0o644);
    };
    let name = file.file_name().and_then(|n| n.to_str()).unwrap_or("");
    Ok(import::recorded_mode(&conn, &mode_key(ws, name))?.unwrap_or(0o644))
}

/// `cel store switch <ws>`: the store takes the workspace's mail in charge.
/// `Ok(Err)` is a refusal that leaves the files in charge; `Err` is a failure
/// of the store itself.
pub fn switch(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let store = Store::at(dir);
    if holder(dir, ws)? == Holder::Store {
        return Ok(Ok(format!(
            "{ws}: already switched - the store is in charge of its mail; left alone"
        )));
    }
    // Asked before any lock: a lock makes its file, and a name nobody holds
    // must not come into being by being switched.
    let held = dir.join(format!("{ws}.jsonl")).exists()
        || store.file(ws).exists()
        || !cursor_files(dir, ws)?.is_empty();
    if !held {
        return Ok(Err(format!(
            "{ws}: neither the files nor the store know that workspace - nothing was done"
        )));
    }
    let _locks = Locks::take(&store, dir, ws)?;
    let started = Instant::now();
    let imported = match import::import_locked(&store, dir, ws, false)? {
        Ok(line) => line,
        Err(why) => return Ok(Err(format!("{why} - the files stay in charge"))),
    };
    kill_at("imported");
    let verified = match verify::check_ws(dir, &store, ws) {
        Ok(line) => line,
        Err(why) => {
            return Ok(Err(format!(
                "{why} - switch refused: the files stay in charge, unsealed"
            )))
        }
    };
    kill_at("verified");
    let undo = seal(dir, &store, ws)?;
    kill_at("sealed");
    if let Err(e) = set_store_in_charge(&store, ws) {
        undo_seal(&undo);
        return Err(e);
    }
    kill_at("in-charge");
    Ok(Ok(format!(
        "{imported}\n{verified}\n{ws}: switched in {:.2}s - the store is in charge of its mail; its files are sealed read-only (cel store back {ws} brings them back)",
        started.elapsed().as_secs_f64()
    )))
}

/// Records each cursor file's mode, then seals the workspace's files read-only
/// as they are. Returns each file's mode before, for an undo.
fn seal(dir: &Path, store: &Store, ws: &str) -> io::Result<Vec<(PathBuf, u32)>> {
    let mut modes = Vec::new();
    for p in sealable_files(dir, ws)? {
        // A file already sealed has no mode of its own to keep: 0644, as above.
        let m = fs::metadata(&p)?.permissions().mode() & 0o7777;
        let m = if m & 0o200 == 0 { 0o644 } else { m };
        modes.push((p, m));
    }
    record_cursor_modes(store, ws, &modes)?;
    let mut undo = Vec::new();
    for (p, m) in &modes {
        if let Err(e) = fs::set_permissions(p, Permissions::from_mode(0o444)) {
            undo_seal(&undo);
            return Err(e);
        }
        undo.push((p.clone(), *m));
    }
    Ok(undo)
}

fn undo_seal(undo: &[(PathBuf, u32)]) {
    for (p, mode) in undo {
        let _ = fs::set_permissions(p, Permissions::from_mode(*mode));
    }
}

fn record_cursor_modes(store: &Store, ws: &str, modes: &[(PathBuf, u32)]) -> io::Result<()> {
    let conn = store.open_write(ws)?;
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let done = (|| -> io::Result<()> {
        for (p, m) in modes {
            let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
            let key = mode_key(ws, name);
            if key.starts_with("mode:") {
                db::meta_put(&conn, &key, &m.to_string())?;
            }
        }
        Ok(())
    })();
    commit_or_roll_back(&conn, done)
}

fn set_store_in_charge(store: &Store, ws: &str) -> io::Result<()> {
    let conn = store.open_write(ws)?;
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let done = (|| -> io::Result<()> {
        db::meta_put(&conn, "authority", "store")?;
        conn.execute("DELETE FROM meta WHERE key = 'written'", [])
            .io()?;
        Ok(())
    })();
    commit_or_roll_back(&conn, done)
}

fn commit_or_roll_back(conn: &Connection, done: io::Result<()>) -> io::Result<()> {
    match done {
        Ok(()) => conn.execute_batch("COMMIT").io(),
        Err(e) => {
            let _ = conn.execute_batch("ROLLBACK");
            Err(e)
        }
    }
}

/// `cel store back <ws>`: the files take the workspace's mail back from the
/// store, byte for byte, and are unsealed as they were.
pub fn back(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let store = Store::at(dir);
    if holder(dir, ws)? == Holder::Files {
        return Ok(Ok(format!(
            "{ws}: not switched - the files are in charge of its mail; left alone"
        )));
    }
    let _locks = Locks::take(&store, dir, ws)?;
    let started = Instant::now();
    // A line an old writer put in the sealed mailbox after the seal reaches the
    // store first: the files are written from the store, and would lose it.
    let late = match reconcile_held(dir, &store, ws)? {
        Ok(line) => line,
        Err(why) => return Ok(Err(why)),
    };
    kill_at("reconciled");
    let conn = store
        .open_read(ws)?
        .ok_or_else(|| io::Error::other(format!("{ws}: its store file is gone")))?;
    let mail = match store.bytes(ws) {
        Ok(b) => b,
        Err(e) if e.kind() == io::ErrorKind::NotFound => Vec::new(),
        Err(e) => return Err(e),
    };
    let archive = store.archive_bytes(ws)?;
    let mut cursors = Vec::new();
    for name in store.cursors(ws)? {
        let body = cursor_body(&conn, &name)?.unwrap_or_default();
        cursors.push((name, body));
    }
    let mail_path = dir.join(format!("{ws}.jsonl"));
    let arc_path = dir.join(format!("{ws}.archive.jsonl"));
    let arc_present = !archive.is_empty() || arc_path.exists();
    write_in_place(dir, ws, &mail_path, &mail)?;
    if arc_present {
        write_in_place(dir, ws, &arc_path, &archive)?;
    }
    for (name, body) in &cursors {
        let p = dir.join(format!("{ws}.{name}.cursor"));
        make_writable(&p)?;
        fs::write(&p, body)?;
    }
    for (name, path) in cursor_files(dir, ws)? {
        if !cursors.iter().any(|(n, _)| *n == name) {
            fs::remove_file(path)?;
        }
    }
    kill_at("written");
    if fs::read(&mail_path)? != mail {
        return Err(io::Error::other(format!(
            "{}: what was written is not what the store holds - the store stays in charge",
            mail_path.display()
        )));
    }
    let mail_mode = import::recorded_mode(&conn, "import:mail")?.unwrap_or(0o644);
    let arc_mode = import::recorded_mode(&conn, "import:archive")?.unwrap_or(0o644);
    set_files_in_charge(&store, ws, &mail, &archive, arc_present, mail_mode, arc_mode)?;
    kill_at("flipped");
    let restore: Vec<(PathBuf, u32)> = {
        let mut v = vec![(mail_path, mail_mode)];
        if arc_present {
            v.push((arc_path, arc_mode));
        }
        for (name, _) in &cursors {
            let m = import::recorded_mode(&conn, &format!("mode:{ws}.{name}.cursor"))?;
            v.push((dir.join(format!("{ws}.{name}.cursor")), m.unwrap_or(0o644)));
        }
        v
    };
    for (p, m) in &restore {
        fs::set_permissions(p, Permissions::from_mode(*m))?;
    }
    let records = mail.split(|&b| b == b'\n').filter(|l| !l.is_empty()).count();
    Ok(Ok(format!(
        "{late}\n{ws}: brought back in {:.2}s - {records} lines, {} archive bytes, {} cursors, byte for byte as the store held them; the files are in charge, writable as they were",
        started.elapsed().as_secs_f64(),
        archive.len(),
        cursors.len()
    )))
}

fn make_writable(p: &Path) -> io::Result<()> {
    if p.exists() {
        fs::set_permissions(p, Permissions::from_mode(0o600))?;
    }
    Ok(())
}

/// Writes `bytes` over `path` in place, so the inode stays (every writer of a
/// mailbox holds its inode), and moves the generation as every rewrite does.
fn write_in_place(dir: &Path, ws: &str, path: &Path, bytes: &[u8]) -> io::Result<()> {
    make_writable(path)?;
    cel_format::mailbox::rewrite_in_place(dir, ws, || {
        let f = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(path)?;
        f.write_all_at(bytes, 0)?;
        f.set_len(bytes.len() as u64)
    })
}

/// Makes the files the answer: removes the store's authority, and records the
/// files' bytes as the sealed copy a later switch compares against.
fn set_files_in_charge(
    store: &Store,
    ws: &str,
    mail: &[u8],
    archive: &[u8],
    arc_present: bool,
    mail_mode: u32,
    arc_mode: u32,
) -> io::Result<()> {
    let conn = store.open_write(ws)?;
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let done = (|| -> io::Result<()> {
        conn.execute("DELETE FROM meta WHERE key = 'authority'", [])
            .io()?;
        conn.execute("DELETE FROM meta WHERE key = 'written'", [])
            .io()?;
        db::meta_put(
            &conn,
            "import:mail",
            &import::provenance_text(&import::provenance_of(mail, mail_mode)),
        )?;
        if arc_present {
            db::meta_put(
                &conn,
                "import:archive",
                &import::provenance_text(&import::provenance_of(archive, arc_mode)),
            )?;
        } else {
            conn.execute("DELETE FROM meta WHERE key = 'import:archive'", [])
                .io()?;
        }
        Ok(())
    })();
    commit_or_roll_back(&conn, done)
}

/// `cel store reconcile <ws>`: takes what a late writer put in the sealed files.
pub fn reconcile(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let store = Store::at(dir);
    if holder(dir, ws)? == Holder::Files {
        return Ok(Ok(format!(
            "{ws}: not switched - the files are in charge of its mail; nothing to reconcile"
        )));
    }
    let _locks = Locks::take(&store, dir, ws)?;
    reconcile_held(dir, &store, ws)
}

/// Where a file's gained bytes start, when it gained any since its seal: None
/// when it gained nothing. Err is the refusal: a file that shrank, changed in
/// what the seal recorded, or ends mid-line at the seal.
fn gained(
    conn: &Connection,
    key: &str,
    bytes: &[u8],
    what: &str,
) -> io::Result<Result<Option<usize>, String>> {
    let sealed = db::meta_get(conn, key)?.and_then(|t| import::provenance_read(&t));
    let at = sealed.as_ref().map_or(0, |p| p.size as usize);
    if bytes.len() < at {
        return Ok(Err(format!(
            "{what} is shorter than when it was sealed ({} bytes, sealed at {at}) - refused; which lines are missing is a person's decision",
            bytes.len()
        )));
    }
    if let Some(p) = &sealed {
        if import::sha_hex(&bytes[..at]) != p.sha256 {
            return Ok(Err(format!(
                "{what} changed in the first {at} bytes since it was sealed - refused; which lines to keep is a person's decision"
            )));
        }
    }
    if at > 0 && bytes[at - 1] != b'\n' {
        return Ok(Err(format!(
            "{what} ended mid-line when it was sealed - refused; which lines to keep is a person's decision"
        )));
    }
    Ok(Ok((bytes.len() > at).then_some(at)))
}

/// The late lines of a file, judged as import judges a file's lines.
fn late_lines(bytes: &[u8], at: usize, what: &str) -> Result<Vec<FileLine>, String> {
    import::classify(&bytes[at..]).map_err(|why| {
        format!("{what}: {why} - refused; which lines to keep is a person's decision")
    })
}

fn read_or_empty(p: &Path) -> io::Result<Vec<u8>> {
    match fs::read(p) {
        Ok(b) => Ok(b),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e),
    }
}

/// What a late writer put in the sealed files, taken into the store. One
/// transaction takes it and moves each recorded length to the file's new one,
/// so a line is taken once, whatever its id, and it is reported once.
fn reconcile_held(dir: &Path, store: &Store, ws: &str) -> io::Result<Result<String, String>> {
    let conn = store.open_write(ws)?;
    let mail_path = dir.join(format!("{ws}.jsonl"));
    let arc_path = dir.join(format!("{ws}.archive.jsonl"));
    let mail = read_or_empty(&mail_path)?;
    let arc = read_or_empty(&arc_path)?;
    // Everything is judged before anything is written: a refusal writes nothing.
    let mail_key = "import:mail";
    let mail_late = match gained(&conn, mail_key, &mail, &format!("{ws}.jsonl"))? {
        Ok(None) => None,
        Ok(Some(at)) => match late_lines(&mail, at, &format!("{ws}.jsonl")) {
            Ok(lines) => Some((at, lines)),
            Err(why) => return Ok(Err(why)),
        },
        Err(why) => return Ok(Err(why)),
    };
    let arc_key = "import:archive";
    let arc_late = match gained(&conn, arc_key, &arc, &format!("{ws}.archive.jsonl"))? {
        Ok(None) => None,
        Ok(Some(at)) => match import::archive_lines(&arc[at..]) {
            Ok(lines) => Some(lines),
            Err(why) => {
                return Ok(Err(format!(
                    "{ws}.archive.jsonl: {why} - refused; which lines to keep is a person's decision"
                )))
            }
        },
        Err(why) => return Ok(Err(why)),
    };
    let mut cursors_late = Vec::new();
    for (name, path) in cursor_files(dir, ws)? {
        let body = String::from_utf8(fs::read(&path)?).map_err(|_| {
            io::Error::other(format!("{}: not UTF-8", path.display()))
        })?;
        let stored = cursor_body(&conn, &name)?;
        if stored.as_deref() == Some(body.as_str()) {
            continue;
        }
        // A late reader moved its cursor; a mark never moves back, so the larger
        // mark is the one that stands.
        let theirs = Cursor::parse(&body).mark;
        let ours = stored.as_deref().map(|s| Cursor::parse(s).mark);
        if ours.as_ref().is_none_or(|m| theirs > *m) {
            cursors_late.push((name, body));
        }
    }
    let late_n = mail_late.as_ref().map_or(0, |(_, l)| l.len());
    if mail_late.is_none() && arc_late.is_none() && cursors_late.is_empty() {
        return Ok(Ok(format!(
            "{ws}: no late lines - nothing taken"
        )));
    }
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let done = (|| -> io::Result<()> {
        if let Some((_, lines)) = &mail_late {
            import::insert_lines(&conn, lines)?;
            db::meta_put(
                &conn,
                mail_key,
                &import::provenance_text(&import::provenance_of(
                    &mail,
                    import::recorded_mode(&conn, mail_key)?.unwrap_or(0o644),
                )),
            )?;
            db::mark_changed(&conn, db::end_of(&conn)?)?;
        }
        if let Some(lines) = &arc_late {
            import::insert_archive(&conn, lines)?;
            db::meta_put(
                &conn,
                arc_key,
                &import::provenance_text(&import::provenance_of(
                    &arc,
                    import::recorded_mode(&conn, arc_key)?.unwrap_or(0o644),
                )),
            )?;
        }
        for (name, body) in &cursors_late {
            conn.execute(
                "INSERT INTO cursor (name, body) VALUES (?1, ?2) \
                 ON CONFLICT (name) DO UPDATE SET body = excluded.body",
                rusqlite::params![name, body],
            )
            .io()?;
        }
        Ok(())
    })();
    commit_or_roll_back(&conn, done)?;
    let mut said = Vec::new();
    if late_n > 0 {
        let at = mail_late.as_ref().map_or(0, |(a, _)| *a);
        said.push(format!(
            "took {late_n} late line{} the files gained after the seal (from {at} to {} bytes) - taken once",
            if late_n == 1 { "" } else { "s" },
            mail.len()
        ));
    }
    if let Some(lines) = &arc_late {
        said.push(format!(
            "took {} late archive line{}",
            lines.len(),
            if lines.len() == 1 { "" } else { "s" }
        ));
    }
    if !cursors_late.is_empty() {
        said.push(format!("took {} late cursor(s)", cursors_late.len()));
    }
    Ok(Ok(format!("{ws}: {}", said.join(", "))))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_mode_key_names_the_record_each_file_keeps() {
        assert_eq!(mode_key("w", "w.jsonl"), "import:mail");
        assert_eq!(mode_key("w", "w.archive.jsonl"), "import:archive");
        assert_eq!(mode_key("w", "w.ana.cursor"), "mode:w.ana.cursor");
    }
}
