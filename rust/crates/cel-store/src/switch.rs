//! `cel store switch`, `back` and `reconcile`: the store takes one
//! workspace's mail in charge, gives it back to the files, and takes what a
//! late writer put in the sealed files after the seal (docs/mailbox-contract.md,
//! protocol 2).
//!
//! A switch or a bring-back holds the workspace's four locks for its whole run,
//! in the writers' order: its import lock, `<ws>.decide.lock`, the mailbox
//! file's own flock, and `<ws>.mail.lock`, the store's. A writer of either kind
//! holds one of the last two, so none writes while one runs. Each step is
//! committed before the next, so a kill leaves [`crate::holder`]'s answer whole:
//!   switch: import, verify, record each cursor's mode, seal the files
//!   read-only as they are, set the store in charge, then close the files
//!   (mode 000) and take the store's first copy ([`crate::copy`]). A look
//!   ([`reconcile`]) closes any file a kill left open after the store took charge;
//!   back: take late lines; record, per file, what it is and what it must
//!   become (`back:mail`, `back:archive`); size each file to its final length
//!   (`back:wb` once that is done); write it; then set the files in charge
//!   (the last step) and restore their modes.
//! A switch whose verify fails leaves the files in charge and unsealed.
//!
//! The same must hold when the machine stops, not only the process: before a
//! commit that speaks of the files they are synced, and their folder
//! ([`crate::durable`]).
//!
//! Why a bring-back records its sizes first: while the store is in charge a
//! late writer may append to a file (one that opened it before the seal). Its
//! line lands at the file's length at that moment. Sizing the file to its final
//! length before any byte is written makes that length known, so a second run
//! after a kill can tell the late line from what the bring-back wrote
//! ([`late_start`]). The table of kill points is in the tests.

use crate::copy;
use crate::db::{self, IoExt, Store};
use crate::durable;
use crate::holder::{holder, Holder};
use crate::import::{self, cursor_files};
use crate::mailboxes::cursor_body;
use crate::modes;
use crate::verify;
use cel_format::cursor::Cursor;
use cel_format::json;
use cel_format::lock;
use cel_format::mailboxes::Mailboxes;
use rusqlite::Connection;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::unix::fs::{FileExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Instant;

/// Whether a test asked for the step (`CEL_TESTING` and the seam's variable).
/// The seams are the migration journal's own kind: only a test build sets them.
fn seam(var: &str, step: &str) -> bool {
    std::env::var("CEL_TESTING").is_ok_and(|v| !v.is_empty())
        && std::env::var(var).is_ok_and(|v| v == step)
}

/// The step a test kills the process at, as a kill would leave things: no
/// destructor runs, no file is closed, and the locks are the kernel's to drop.
pub(crate) fn kill_at(step: &str) {
    if seam("CEL_STORE_KILL", step) {
        std::process::exit(99);
    }
}

/// Whether a test asks this step to report an I/O error. `in-charge`: a commit
/// that took effect and says it failed. `sync-<n>`: the run's nth sync.
pub(crate) fn fails(step: &str) -> bool {
    seam("CEL_STORE_FAIL", step)
}

/// A synchronisation point a race test uses: the process writes its mark (the
/// step's name) to `CEL_STORE_MARK`, then waits until `CEL_STORE_GO` exists.
/// It holds whatever locks it holds meanwhile, which is what the test needs.
pub(crate) fn pause_at(step: &str) {
    if !seam("CEL_STORE_PAUSE", step) {
        return;
    }
    let (Ok(mark), Ok(go)) = (
        std::env::var("CEL_STORE_MARK"),
        std::env::var("CEL_STORE_GO"),
    ) else {
        return;
    };
    let _ = fs::write(&mark, step);
    while !Path::new(&go).exists() {
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

/// The four locks of one workspace, in the writers' order, held until dropped.
pub(crate) struct Locks {
    _import: File,
    _decide: File,
    _file: File,
    _mail: File,
}

impl Locks {
    pub(crate) fn take(store: &Store, dir: &Path, ws: &str) -> io::Result<Locks> {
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

/// A flock on a file, through a read descriptor: a flock needs no write, and a
/// sealed file (0444) cannot be opened for append, which is why a switch or a
/// bring-back failed on the very file it had to lock.
fn hold_file(p: &Path) -> io::Result<File> {
    let f = match modes::open_read(p) {
        Ok(f) => f,
        // A missing file is made the way a writer makes it, then opened to hold.
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            lock::open_append(p)?;
            durable::entry_changed();
            File::open(p)?
        }
        Err(e) => return Err(e),
    };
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

/// The mode a file had before its seal, as the store recorded it. A file with
/// no record has 0644, the mode cel gives a file it makes.
pub(crate) fn recorded_mode(dir: &Path, ws: &str, file: &Path) -> io::Result<u32> {
    let Some(conn) = Store::at(dir).open_read(ws)? else {
        return Ok(0o644);
    };
    let name = file.file_name().and_then(|n| n.to_str()).unwrap_or("");
    Ok(mode_record(&conn, &mode_key(ws, name))?.unwrap_or(0o644))
}

/// The mode a record keeps. A mailbox's or archive's record is the import's
/// provenance, a cursor's is `{"mode":N}`; both carry `mode`, so one reader
/// serves both. None when there is no record.
fn mode_record(conn: &Connection, key: &str) -> io::Result<Option<u32>> {
    let Some(text) = db::meta_get(conn, key)? else {
        return Ok(None);
    };
    Ok(json::parse(&text)
        .ok()
        .and_then(|v| v.get("mode").and_then(|m| m.interp().parse::<u32>().ok())))
}

/// The answer a switch of a workspace already in the store's charge gives.
fn already_switched(ws: &str) -> String {
    format!("{ws}: already switched - the store is in charge of its mail; left alone")
}

/// `cel store switch <ws>`: the store takes the workspace's mail in charge, and
/// closes the files. `Ok(Err)` is a refusal that leaves the files in charge; `Err`
/// is a failure of the store itself.
pub fn switch(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let store = Store::at(dir);
    if holder(dir, ws)? == Holder::Store {
        return Ok(Ok(already_switched(ws)));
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
    pause_at("checked");
    let _locks = Locks::take(&store, dir, ws)?;
    // Asked again under the locks: a switch or a bring-back that held them
    // before this one may have moved the answer while this one waited.
    if holder(dir, ws)? == Holder::Store {
        return Ok(Ok(already_switched(ws)));
    }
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
    // What copy there is, is of an earlier switch: it must not be there once the
    // store is in charge, or a restore could put that mail back.
    copy::forget(dir, ws)?;
    let undo = seal(dir, &store, ws)?;
    let sealed = sealed_mode_keys(ws, &undo);
    // The import recorded each file's length and hash, and a back compares them:
    // a file that lost its last lines to a power cut would refuse every back.
    if let Err(e) = durable::sync(dir, ws) {
        undo_seal(&undo);
        return Err(e);
    }
    kill_at("sealed");
    pause_at("sealed");
    if let Err(e) = set_store_in_charge(&store, ws, &sealed) {
        // The commit may have taken effect although it reported an error. The
        // holder is asked before anything is undone: the store's own answer
        // decides whether the files are unsealed.
        if holder(dir, ws)? == Holder::Store {
            return Err(io::Error::other(format!(
                "{ws}: the commit that sets the store in charge reported ({e}), but the store IS in charge (checked); its files stay sealed - cel store back {ws} brings them back"
            )));
        }
        undo_seal(&undo);
        return Err(e);
    }
    kill_at("in-charge");
    // The store has the mail, so the files close. A close that fails leaves them read-only
    // and says so: a look closes them.
    let closing = match close_files(dir, ws) {
        Ok(_) => format!(
            "{ws}: its files are closed (mode 000): nothing can open them to read. `cel inbox export --workspace {ws}` reads the mail; `cel store back {ws}` brings the files back"
        ),
        Err(e) => format!(
            "{ws}: its files are NOT closed ({e}) - they stay read-only until a look closes them: cel store reconcile {ws}"
        ),
    };
    kill_at("closed");
    let took = started.elapsed().as_secs_f64();
    // The store is in charge whether or not it could be copied: the steward tries
    // again within the hour.
    let copied = copy::copy_held(&store, ws)
        .unwrap_or_else(|e| format!("{ws}: NOT copied ({e}) - cel store copy {ws} tries again"));
    Ok(Ok(format!(
        "{imported}\n{verified}\n{ws}: switched in {took:.2}s - the store is in charge of its mail\n{closing}\n{copied}\n{ws}: a writer that opened the mailbox before the switch can still append a late line to its file, and the store does not have it until it is taken: once no such writer runs, run `cel store reconcile {ws}` (a back takes it too)"
    )))
}

/// Records each cursor file's mode, then seals the workspace's files read-only
/// as they are. Returns each file's mode before, for an undo. A file a switch
/// sealed before (one that stopped after its seal) keeps the mode its seal
/// recorded: its own mode now is 0444, which is not what it had.
fn seal(dir: &Path, store: &Store, ws: &str) -> io::Result<Vec<(PathBuf, u32)>> {
    let mut modes = Vec::new();
    for p in sealable_files(dir, ws)? {
        let m = fs::metadata(&p)?.permissions().mode() & 0o7777;
        let m = if m & 0o200 == 0 {
            recorded_mode(dir, ws, &p)?
        } else {
            m
        };
        modes.push((p, m));
    }
    record_cursor_modes(store, ws, &modes)?;
    let mut undo = Vec::new();
    for (p, m) in &modes {
        if let Err(e) = modes::set_mode(p, 0o444) {
            undo_seal(&undo);
            return Err(e);
        }
        durable::changed(p);
        undo.push((p.clone(), *m));
    }
    Ok(undo)
}

/// Closes the workspace's files (mode 000) once the store is in charge: each file a
/// seal left read-only, and any a kill left open at 0400. A file that is writable is
/// not touched, and nor is one that is closed already. Returns how many it closed.
/// Asked only of a workspace the store is in charge of, under its locks.
pub(crate) fn close_files(dir: &Path, ws: &str) -> io::Result<usize> {
    let mut closed = 0;
    for p in sealable_files(dir, ws)? {
        if needs_closing(fs::metadata(&p)?.permissions().mode() & 0o7777) {
            modes::set_mode(&p, 0o000)?;
            durable::changed(&p);
            closed += 1;
        }
    }
    Ok(closed)
}

/// Whether a file of mode `m` is sealed and still has a permission bit: the files a
/// look closes. The steward's stores step applies the same rule to its own stat.
pub(crate) fn needs_closing(m: u32) -> bool {
    m & 0o200 == 0 && m & 0o777 != 0
}

fn undo_seal(undo: &[(PathBuf, u32)]) {
    for (p, mode) in undo {
        let _ = modes::set_mode(p, *mode);
        durable::changed(p);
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
                db::meta_put(&conn, &key, &format!("{{\"mode\":{m}}}"))?;
            }
        }
        Ok(())
    })();
    commit_or_roll_back(&conn, done, "modes")
}

fn set_store_in_charge(store: &Store, ws: &str, sealed: &[String]) -> io::Result<()> {
    let conn = store.open_write(ws)?;
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let done = (|| -> io::Result<()> {
        if seam("CEL_STORE_FAIL", "in-charge-before") {
            return Err(io::Error::other("the commit reported an I/O error"));
        }
        db::meta_put(&conn, "authority", "store")?;
        conn.execute("DELETE FROM meta WHERE key = 'written'", [])
            .io()?;
        // A cursor record whose file this seal did not seal is stale: a migrate removed the
        // file after a back, and nothing else ever clears the record. It goes here, in the
        // transaction that sets the store in charge, so a switch that fails before this
        // commit keeps every record it found.
        for key in db::meta_keys(&conn, "mode:")? {
            if !sealed.contains(&key) {
                conn.execute("DELETE FROM meta WHERE key = ?1", [&key])
                    .io()?;
            }
        }
        Ok(())
    })();
    commit_or_roll_back(&conn, done, "store in charge")?;
    db::into_file(&conn);
    if fails("in-charge") {
        return Err(io::Error::other("the commit reported an I/O error"));
    }
    Ok(())
}

/// The `mode:` keys of the cursor files a seal sealed: the mode records a switch keeps. A
/// mailbox's and an archive's records are the import's, which keeps them in step with their
/// files (it removes one when its file is gone), so they are not in this list.
fn sealed_mode_keys(ws: &str, sealed: &[(PathBuf, u32)]) -> Vec<String> {
    sealed
        .iter()
        .filter_map(|(p, _)| p.file_name().and_then(|n| n.to_str()))
        .map(|name| mode_key(ws, name))
        .filter(|k| k.starts_with("mode:"))
        .collect()
}

/// Ends a transaction. `what` names the commit in a test's trace: one that
/// speaks of the files comes after [`durable::sync`].
fn commit_or_roll_back(conn: &Connection, done: io::Result<()>, what: &str) -> io::Result<()> {
    match done {
        Ok(()) => {
            conn.execute_batch("COMMIT").io()?;
            durable::committed(what);
            Ok(())
        }
        Err(e) => {
            let _ = conn.execute_batch("ROLLBACK");
            Err(e)
        }
    }
}

/// One file's state in a bring-back: what it held when the bring-back began
/// (`b` bytes, sha256 `sha_b`), the part it shares with what it must become
/// (`pre` bytes, sha256 `pre_sha`: `min(b, e)`), and the length it must reach
/// (`e`). Stored as JSON under `back:mail` or `back:archive`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Begun {
    pub b: u64,
    pub sha_b: String,
    pub pre: u64,
    pub pre_sha: String,
    pub e: u64,
}

impl Begun {
    /// What `bytes` must become with length `e`: the state at the start.
    fn of(bytes: &[u8], e: u64) -> Begun {
        let b = bytes.len() as u64;
        let pre = b.min(e);
        Begun {
            b,
            sha_b: import::sha_hex(bytes),
            pre,
            pre_sha: import::sha_hex(&bytes[..pre as usize]),
            e,
        }
    }

    fn text(&self) -> String {
        format!(
            "{{\"b\":{},\"sha_b\":\"{}\",\"pre\":{},\"pre_sha\":\"{}\",\"e\":{}}}",
            self.b, self.sha_b, self.pre, self.pre_sha, self.e
        )
    }

    fn read(t: &str) -> Option<Begun> {
        let v = json::parse(t).ok()?;
        Some(Begun {
            b: v.get("b")?.interp().parse().ok()?,
            sha_b: v.get_str("sha_b")?.to_string(),
            pre: v.get("pre")?.interp().parse().ok()?,
            pre_sha: v.get_str("pre_sha")?.to_string(),
            e: v.get("e")?.interp().parse().ok()?,
        })
    }
}

/// The record of a bring-back that began and has not finished: each file's
/// state, and whether the sizing is done (`back:wb`, set once every file has
/// its final length and before any byte is written).
pub(crate) struct Open {
    pub mail: Option<Begun>,
    pub archive: Option<Begun>,
    pub wb: bool,
}

pub(crate) fn open_back(conn: &Connection) -> io::Result<Option<Open>> {
    let mail = db::meta_get(conn, "back:mail")?.and_then(|t| Begun::read(&t));
    let archive = db::meta_get(conn, "back:archive")?.and_then(|t| Begun::read(&t));
    let wb = db::meta_get(conn, "back:wb")?.is_some();
    if mail.is_none() && archive.is_none() && !wb {
        return Ok(None);
    }
    Ok(Some(Open { mail, archive, wb }))
}

/// Where a file's late bytes start, given the bring-back's record of it: the
/// bytes from there on are what a late writer appended, and the bytes before
/// are the bring-back's own, or the sealed content.
///
/// - `wb` (sizing done): the file was sized to `e` before any byte was written,
///   so a late writer's line lands at `e` or after it.
/// - not `wb`: the sizing may or may not have happened. Unchanged: the first
///   `b` bytes still hash to `sha_b`, and the late bytes (if any) follow them,
///   at `b` - unless the first byte after `b` is a zero: that is the size change
///   (a file grown with zeros), and the late bytes follow `e`. A file shrunk
///   below `b` keeps its first `pre` bytes, and the late bytes follow them.
///
/// Every other state is damage. The byte before the start need not be a newline:
/// a killed bring-back can leave a file cut in the middle of a line, or grown
/// with zeros. The start is exact, so the late line is taken whole, and the store
/// gives its own last line a newline first where it lacks one.
pub(crate) fn late_start(x: &[u8], g: &Begun, wb: bool) -> Result<usize, &'static str> {
    let p = x.len() as u64;
    if wb {
        // Being written: the bytes before `e` are the bring-back's own, and the
        // store judges its last line, so they are not read here.
        return if p >= g.e {
            Ok(g.e as usize)
        } else {
            Err("it is shorter than the bring-back sized it")
        };
    }
    if p >= g.b && import::sha_hex(&x[..g.b as usize]) == g.sha_b {
        if p == g.b || x[g.b as usize] != 0 {
            Ok(g.b as usize)
        } else if g.e <= g.b || p < g.e {
            Err("its size changed in a way no bring-back makes")
        } else {
            // Zeros after `b` are the size change, and no late writer makes them.
            Ok(g.e as usize)
        }
    } else if g.e < g.b && p >= g.pre && import::sha_hex(&x[..g.pre as usize]) == g.pre_sha {
        Ok(g.pre as usize)
    } else {
        Err("it changed in the part a bring-back does not change")
    }
}

/// The files of `ws` that a switch sealed and that can be unsealed, each with the mode
/// it had: those that nobody may write now and whose mode the store recorded.
fn sealed_files(store: &Store, dir: &Path, ws: &str) -> io::Result<Vec<(PathBuf, u32)>> {
    let Some(conn) = store.open_read(ws)? else {
        return Ok(Vec::new());
    };
    let mut v = Vec::new();
    for p in sealable_files(dir, ws)? {
        let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if fs::metadata(&p)?.permissions().mode() & 0o200 != 0 {
            continue;
        }
        if let Some(m) = mode_record(&conn, &mode_key(ws, name))?.filter(|m| m & 0o200 != 0) {
            v.push((p, m));
        }
    }
    Ok(v)
}

/// `cel store back <ws>`: the files take the workspace's mail back from the
/// store, byte for byte, and are unsealed as they were. Of a switch that stopped after
/// its seal, the files are in charge and nobody can write to them: they are unsealed.
pub fn back(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let store = Store::at(dir);
    let alone = || format!("{ws}: not switched - the files are in charge of its mail; left alone");
    if holder(dir, ws)? == Holder::Files && sealed_files(&store, dir, ws)?.is_empty() {
        return Ok(Ok(alone()));
    }
    pause_at("checked");
    let _locks = Locks::take(&store, dir, ws)?;
    // Asked again under the locks, as the switch asks.
    if holder(dir, ws)? == Holder::Files {
        let files = sealed_files(&store, dir, ws)?;
        if files.is_empty() {
            return Ok(Ok(alone()));
        }
        for (p, m) in &files {
            modes::set_mode(p, *m)?;
            durable::changed(p);
        }
        durable::sync(dir, ws)?;
        return Ok(Ok(format!(
            "{ws}: a switch of it had stopped after it sealed the files. They are in charge of its mail, and writable again as they were"
        )));
    }
    let started = Instant::now();
    // A line an old writer put in a sealed file reaches the store first: the
    // files are written from the store, and would lose it.
    let late = match reconcile_held(dir, &store, ws, true)? {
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
    let has_mail = db::mailbox_exists(&conn)?;
    let archive = store.archive_bytes(ws)?;
    let mut cursors = Vec::new();
    for name in store.cursors(ws)? {
        let body = cursor_body(&conn, &name)?.unwrap_or_default();
        cursors.push((name, body));
    }
    let mail_path = dir.join(format!("{ws}.jsonl"));
    let arc_path = dir.join(format!("{ws}.archive.jsonl"));
    let arc_present = !archive.is_empty() || arc_path.exists();

    // Each file's state is recorded before any file changes: a kill at any
    // later step leaves the next run what it needs (see `late_start`).
    let mail_now = read_or_empty(&mail_path)?;
    let arc_now = read_or_empty(&arc_path)?;
    let mail_rec = has_mail.then(|| Begun::of(&mail_now, mail.len() as u64));
    let arc_rec = arc_present.then(|| Begun::of(&arc_now, archive.len() as u64));
    record_open(&store, ws, mail_rec.as_ref(), arc_rec.as_ref(), false)?;
    kill_at("begun");
    if has_mail {
        size_to(dir, ws, &mail_path, mail.len() as u64)?;
    }
    kill_at("sizing");
    if arc_present {
        size_to(dir, ws, &arc_path, archive.len() as u64)?;
    }
    durable::sync(dir, ws)?;
    record_open(&store, ws, mail_rec.as_ref(), arc_rec.as_ref(), true)?;
    kill_at("sized");
    if has_mail {
        write_bytes(dir, ws, &mail_path, &mail)?;
    }
    if arc_present {
        write_bytes(dir, ws, &arc_path, &archive)?;
    }
    for (name, body) in &cursors {
        let p = dir.join(format!("{ws}.{name}.cursor"));
        let made = !p.exists();
        make_writable(&p)?;
        fs::write(&p, body)?;
        durable::changed(&p);
        if made {
            durable::entry_changed();
        }
    }
    for (name, path) in cursor_files(dir, ws)? {
        if !cursors.iter().any(|(n, _)| *n == name) {
            fs::remove_file(path)?;
            durable::entry_changed();
        }
    }
    kill_at("written");
    pause_at("written");
    written_whole(
        dir,
        ws,
        has_mail.then_some(&mail[..]),
        arc_present.then_some(&archive[..]),
        &cursors,
    )?;
    let mail_mode = mode_record(&conn, "import:mail")?.unwrap_or(0o644);
    let arc_mode = mode_record(&conn, "import:archive")?.unwrap_or(0o644);
    // The modes are back before the files are in charge: a kill after this
    // leaves the store in charge, and the next run finishes from there.
    let restore: Vec<(PathBuf, u32)> = {
        let mut v = Vec::new();
        if has_mail {
            v.push((mail_path, mail_mode));
        }
        if arc_present {
            v.push((arc_path, arc_mode));
        }
        for (name, _) in &cursors {
            let m = mode_record(&conn, &format!("mode:{ws}.{name}.cursor"))?;
            v.push((dir.join(format!("{ws}.{name}.cursor")), m.unwrap_or(0o644)));
        }
        v
    };
    for (p, m) in &restore {
        modes::set_mode(p, *m)?;
        durable::changed(p);
    }
    durable::sync(dir, ws)?;
    kill_at("restored");
    set_files_in_charge(
        &store,
        ws,
        has_mail.then_some((&mail[..], mail_mode)),
        arc_present.then_some((&archive[..], arc_mode)),
    )?;
    kill_at("flipped");
    // One left behind does no harm: the next switch does not go on until it is gone.
    let _ = copy::forget(dir, ws);
    let records = mail
        .split(|&b| b == b'\n')
        .filter(|l| !l.is_empty())
        .count();
    let late = if late.is_empty() {
        String::new()
    } else {
        format!("{late}\n")
    };
    let days = if copy::has_days(dir, ws) {
        format!("\n{ws}: its copies of the last days stay in copies/<date>/{ws}.db, and nothing removes them now: delete them when you do not need them")
    } else {
        String::new()
    };
    Ok(Ok(format!(
        "{late}{ws}: brought back in {:.2}s - {records} lines, {} archive bytes, {} cursors, byte for byte as the store held them; the files are in charge, writable as they were{days}",
        started.elapsed().as_secs_f64(),
        archive.len(),
        cursors.len()
    )))
}

/// Whether the files hold what the store holds, each of them read back: the
/// mailbox, the archive, and every cursor and no other. Asked before the files
/// are in charge; the store stays in charge when one does not.
fn written_whole(
    dir: &Path,
    ws: &str,
    mail: Option<&[u8]>,
    archive: Option<&[u8]>,
    cursors: &[(String, String)],
) -> io::Result<()> {
    let wrong = |what: &str| {
        Err(io::Error::other(format!(
            "{}: what was written is not what the store holds - the store stays in charge",
            dir.join(what).display()
        )))
    };
    for (end, bytes) in [("jsonl", mail), ("archive.jsonl", archive)] {
        let file = format!("{ws}.{end}");
        if let Some(b) = bytes {
            if modes::read(&dir.join(&file))? != b {
                return wrong(&file);
            }
        }
    }
    let there = cursor_files(dir, ws)?;
    for (name, body) in cursors {
        let same = match there.get(name) {
            Some(p) => modes::read(p)? == body.as_bytes(),
            None => false,
        };
        if !same {
            return wrong(&format!("{ws}.{name}.cursor"));
        }
    }
    match there.keys().find(|n| !cursors.iter().any(|(c, _)| c == *n)) {
        Some(more) => wrong(&format!("{ws}.{more}.cursor")),
        None => Ok(()),
    }
}

fn make_writable(p: &Path) -> io::Result<()> {
    if p.exists() {
        modes::set_mode(p, 0o600)?;
        durable::changed(p);
    }
    Ok(())
}

/// A rewrite moved the generation, by a rename: the file and the folder owe a sync.
fn rewritten(dir: &Path, ws: &str, path: &Path) {
    durable::changed(path);
    durable::changed(&dir.join(format!("{ws}.generation")));
    durable::entry_changed();
}

/// Records the bring-back's state of each file, in one commit: at the start
/// (`sized` false, the files as they are), and after every file is sized
/// (`sized` true, `back:wb` set). A file with no record is not written.
fn record_open(
    store: &Store,
    ws: &str,
    mail: Option<&Begun>,
    arc: Option<&Begun>,
    sized: bool,
) -> io::Result<()> {
    let conn = store.open_write(ws)?;
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let done = (|| -> io::Result<()> {
        if !sized {
            put_or_clear(&conn, "back:mail", mail)?;
            put_or_clear(&conn, "back:archive", arc)?;
            conn.execute("DELETE FROM meta WHERE key = 'back:wb'", [])
                .io()?;
        } else {
            db::meta_put(&conn, "back:wb", "1")?;
        }
        Ok(())
    })();
    commit_or_roll_back(&conn, done, if sized { "sized" } else { "begun" })
}

fn put_or_clear(conn: &Connection, key: &str, rec: Option<&Begun>) -> io::Result<()> {
    match rec {
        Some(b) => db::meta_put(conn, key, &b.text()),
        None => conn
            .execute("DELETE FROM meta WHERE key = ?1", [key])
            .io()
            .map(drop),
    }
}

/// Sets a file to exactly `len` bytes: zeros when it grows, a cut when it
/// shrinks. Under the rewrite's generation move, like every rewrite.
fn size_to(dir: &Path, ws: &str, path: &Path, len: u64) -> io::Result<()> {
    make_writable(path)?;
    cel_format::mailbox::rewrite_in_place(dir, ws, || {
        let f = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(path)?;
        f.set_len(len)
    })?;
    rewritten(dir, ws, path);
    Ok(())
}

/// Writes `bytes` over the start of a file already sized to their length, in
/// place (so the inode stays: every writer of a mailbox holds its inode). A
/// kill between the two halves is the test of a rewrite cut short.
fn write_bytes(dir: &Path, ws: &str, path: &Path, bytes: &[u8]) -> io::Result<()> {
    make_writable(path)?;
    let half = bytes.len() / 2;
    cel_format::mailbox::rewrite_in_place(dir, ws, || {
        let f = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(path)?;
        f.write_all_at(&bytes[..half], 0)?;
        kill_at("rewriting");
        f.write_all_at(&bytes[half..], half as u64)?;
        f.set_len(bytes.len() as u64)
    })?;
    rewritten(dir, ws, path);
    Ok(())
}

/// Makes the files the answer: removes the store's authority and the record of
/// the bring-back, and records the files' bytes as the sealed copy a later
/// switch compares against. `None` for a file the store has no mailbox or
/// archive for.
fn set_files_in_charge(
    store: &Store,
    ws: &str,
    mail: Option<(&[u8], u32)>,
    archive: Option<(&[u8], u32)>,
) -> io::Result<()> {
    let conn = store.open_write(ws)?;
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let done = (|| -> io::Result<()> {
        for key in [
            "authority",
            "written",
            "back:mail",
            "back:archive",
            "back:wb",
        ] {
            conn.execute("DELETE FROM meta WHERE key = ?1", [key])
                .io()?;
        }
        for (key, file) in [("import:mail", mail), ("import:archive", archive)] {
            match file {
                Some((bytes, mode)) => db::meta_put(
                    &conn,
                    key,
                    &import::provenance_text(&import::provenance_of(bytes, mode)),
                )?,
                None => {
                    conn.execute("DELETE FROM meta WHERE key = ?1", [key])
                        .io()?;
                }
            }
        }
        Ok(())
    })();
    commit_or_roll_back(&conn, done, "files in charge")
}

/// A look at a workspace whose files hold its mail, taken before any lock. A file a
/// switch closed, and nothing opened again, is opened again as a write opens it
/// (`unseal_if_files` says so). Nothing else changes. It takes the mailbox's lock, so
/// it is never called with the workspace's locks held.
fn files_look(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    if any_closed(dir, ws)? && crate::mixed::unseal_if_files(dir, ws)? == Some(true) {
        return Ok(Ok(format!(
            "{ws}: its closed files are opened again - the files hold its mail"
        )));
    }
    Ok(Ok(format!(
        "{ws}: not switched - the files are in charge of its mail; nothing to reconcile"
    )))
}

/// Whether one of `ws`'s files (mailbox, archive or cursor) is closed, mode 000.
fn any_closed(dir: &Path, ws: &str) -> io::Result<bool> {
    for p in sealable_files(dir, ws)? {
        if fs::metadata(&p)?.permissions().mode() & 0o777 == 0 {
            return Ok(true);
        }
    }
    Ok(false)
}

/// `cel store reconcile <ws>`: takes what a late writer put in the sealed files.
pub fn reconcile(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let store = Store::at(dir);
    if holder(dir, ws)? == Holder::Files {
        return files_look(dir, ws);
    }
    let _locks = Locks::take(&store, dir, ws)?;
    if holder(dir, ws)? == Holder::Files {
        return Ok(Ok(format!(
            "{ws}: not switched - the files are in charge of its mail; nothing to reconcile"
        )));
    }
    // The store is in charge, so the files are closed: this look closes any that a
    // seal left read-only or a kill left open. It says so only when it closed one.
    let taken = reconcile_held(dir, &store, ws, false)?;
    let closed = close_files(dir, ws)
        .map(|n| {
            (n > 0).then(|| {
                format!(
                    "{ws}: closed {n} file{} that were open - the store is in charge, so its files stay closed; cel store back {ws} opens them",
                    if n == 1 { "" } else { "s" }
                )
            })
        })
        .map_err(|e| format!("{ws}: its files could not be closed ({e})"));
    // A close that fails is said after the late lines, which are taken either way.
    Ok(match (taken, closed) {
        (Ok(line), Ok(None)) => Ok(line),
        (Ok(line), Ok(Some(c))) => Ok(format!("{line}\n{c}")),
        (Err(why), Ok(None)) => Err(why),
        (Err(why), Ok(Some(c))) => Err(format!("{why}\n{c}")),
        (Ok(line), Err(e)) => Err(format!("{line}\n{e}")),
        (Err(why), Err(e)) => Err(format!("{why}\n{e}")),
    })
}

/// Where a file's late bytes start: by the bring-back's record when one is
/// open, else by the seal's record (`key`). Err is the refusal: a file that
/// shrank, or changed in what the record covers.
fn late_from(
    conn: &Connection,
    key: &str,
    open: Option<&Begun>,
    wb: bool,
    bytes: &[u8],
    what: &str,
) -> io::Result<Result<usize, String>> {
    if let Some(g) = open {
        return Ok(late_start(bytes, g, wb).map_err(|why| {
            format!("{what}: {why} - refused; which lines to keep is a person's decision")
        }));
    }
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
    Ok(Ok(at))
}

fn read_or_empty(p: &Path) -> io::Result<Vec<u8>> {
    match modes::read(p) {
        Ok(b) => Ok(b),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e),
    }
}

/// What a late writer put in the files, taken into the store. One transaction
/// takes it, so a line is taken once, whatever its id, and it is reported once.
///
/// An open bring-back (its record in the store) is left open: the files are
/// sized or half written then, so nothing is recorded from them, and the record
/// stays until the bring-back finishes. `by_back` is the bring-back itself
/// asking, which reports its own result, so this says nothing of the open record.
pub(crate) fn reconcile_held(
    dir: &Path,
    store: &Store,
    ws: &str,
    by_back: bool,
) -> io::Result<Result<String, String>> {
    let conn = store.open_write(ws)?;
    let mail_path = dir.join(format!("{ws}.jsonl"));
    let arc_path = dir.join(format!("{ws}.archive.jsonl"));
    let mail = read_or_empty(&mail_path)?;
    let arc = read_or_empty(&arc_path)?;
    // What was read is recorded below, or by the bring-back that asks: a late
    // writer's line is on the disk before anything says where it ends. Read first,
    // so that nothing is recorded that came after the sync.
    durable::sync(dir, ws)?;
    let open = open_back(&conn)?;
    let (open_mail, open_arc, wb) = match &open {
        Some(o) => (o.mail.as_ref(), o.archive.as_ref(), o.wb),
        None => (None, None, false),
    };
    // Everything is judged before anything is written: a refusal writes nothing.
    let mail_at = match late_from(
        &conn,
        "import:mail",
        open_mail,
        wb,
        &mail,
        &format!("{ws}.jsonl"),
    )? {
        Ok(at) => at,
        Err(why) => return Ok(Err(why)),
    };
    let mail_late = match import::classify(&mail[mail_at..]) {
        Ok(lines) => lines,
        Err(why) => {
            return Ok(Err(format!(
                "{ws}.jsonl: {why} - refused; which lines to keep is a person's decision"
            )))
        }
    };
    let arc_at = match late_from(
        &conn,
        "import:archive",
        open_arc,
        wb,
        &arc,
        &format!("{ws}.archive.jsonl"),
    )? {
        Ok(at) => at,
        Err(why) => return Ok(Err(why)),
    };
    let arc_late = match import::archive_lines(&arc[arc_at..]) {
        Ok(lines) => lines,
        Err(why) => {
            return Ok(Err(format!(
                "{ws}.archive.jsonl: {why} - refused; which lines to keep is a person's decision"
            )))
        }
    };
    let mut cursors_late = Vec::new();
    for (name, path) in cursor_files(dir, ws)? {
        let body = String::from_utf8(modes::read(&path)?)
            .map_err(|_| io::Error::other(format!("{}: not UTF-8", path.display())))?;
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
    let still_open = open.is_some() && !by_back;
    if mail_late.is_empty() && arc_late.is_empty() && cursors_late.is_empty() {
        return Ok(Ok(if still_open {
            format!("{ws}: {}", still_open_said(ws))
        } else if open.is_some() {
            String::new()
        } else {
            format!("{ws}: no late lines - nothing taken")
        }));
    }
    let mail_mode = mode_record(&conn, "import:mail")?.unwrap_or(0o644);
    let arc_mode = mode_record(&conn, "import:archive")?.unwrap_or(0o644);
    let mail_exists = mail_path.exists();
    let arc_exists = arc_path.exists();
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let began = Instant::now();
    let done = (|| -> io::Result<()> {
        if !mail_late.is_empty() {
            import::insert_lines(&conn, &mail_late)?;
            db::mailbox_create(&conn)?;
            db::mark_changed(&conn, db::end_of(&conn)?)?;
        }
        // Only a bring-back that is not open records the files: an open one has
        // them sized or half written.
        if mail_exists && open.is_none() {
            db::meta_put(
                &conn,
                "import:mail",
                &import::provenance_text(&import::provenance_of(&mail, mail_mode)),
            )?;
        }
        if !arc_late.is_empty() {
            import::insert_archive(&conn, &arc_late)?;
        }
        // An open record moves to what the files hold now. The late lines are in
        // the store, so every byte in the file is accounted for, and the next
        // late line starts where the file ends: at the FILE's length. Never the
        // store's: it has been in charge since the kill, so sends and prunes
        // have moved its length away from the file's.
        if let Some(o) = &open {
            if o.mail.is_some() && !mail_late.is_empty() {
                let rec = Begun::of(&mail, mail.len() as u64);
                db::meta_put(&conn, "back:mail", &rec.text())?;
            }
            // Recorded whether or not the bring-back had an archive record when it
            // began: a late archive line that is taken and not recorded is taken
            // again by the next reconcile.
            if !arc_late.is_empty() {
                let rec = Begun::of(&arc, arc.len() as u64);
                db::meta_put(&conn, "back:archive", &rec.text())?;
            }
        }
        if arc_exists && open.is_none() {
            db::meta_put(
                &conn,
                "import:archive",
                &import::provenance_text(&import::provenance_of(&arc, arc_mode)),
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
    commit_or_roll_back(&conn, done, "late lines")?;
    db::shown_late(&Store::at(dir).file(ws), began);
    let mut said = Vec::new();
    if !mail_late.is_empty() {
        said.push(format!(
            "took {} late line{} the files gained after the seal (from {mail_at} to {} bytes) - taken once",
            mail_late.len(),
            if mail_late.len() == 1 { "" } else { "s" },
            mail.len()
        ));
    }
    if !arc_late.is_empty() {
        said.push(format!(
            "took {} late archive line{}",
            arc_late.len(),
            if arc_late.len() == 1 { "" } else { "s" }
        ));
    }
    if !cursors_late.is_empty() {
        said.push(format!("took {} late cursor(s)", cursors_late.len()));
    }
    if still_open {
        said.push(still_open_said(ws));
    }
    if said.is_empty() {
        said.push("no late lines - nothing taken".to_string());
    }
    Ok(Ok(format!("{ws}: {}", said.join(", "))))
}

/// What reconcile says of a bring-back that is open: it is not finished, the
/// store still holds the mail, and a back finishes it.
fn still_open_said(ws: &str) -> String {
    format!(
        "the bring-back that stopped is still open - the store still holds the mail; cel store back {ws} finishes it"
    )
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

    /// The state a bring-back of `old` (the file as sealed) into `new` records.
    fn rec(old: &[u8], new_len: usize) -> Begun {
        Begun::of(old, new_len as u64)
    }

    #[test]
    fn nothing_changed_and_no_late_line_is_the_start_of_nothing() {
        let old = b"a\nb\n";
        let g = rec(old, 4);
        assert_eq!(late_start(old, &g, false), Ok(4));
    }

    #[test]
    fn a_late_line_after_an_unsized_file_starts_at_its_old_end() {
        let old = b"a\nb\n";
        let g = rec(old, 6);
        assert_eq!(late_start(b"a\nb\nLATE\n", &g, false), Ok(4));
    }

    #[test]
    fn a_file_grown_with_zeros_and_no_bytes_written_is_taken_from_its_new_end() {
        let old = b"a\n";
        let g = rec(old, 8);
        let mut x = b"a\n".to_vec();
        x.resize(8, 0);
        assert_eq!(late_start(&x, &g, false), Ok(8));
        x.extend_from_slice(b"LATE\n");
        assert_eq!(late_start(&x, &g, false), Ok(8));
    }

    #[test]
    fn a_sized_file_takes_its_late_line_from_its_final_length() {
        // Sized to 2 before any byte was written; a late line then lands at 2.
        let g = rec(b"a\nbb\n", 2);
        assert_eq!(
            late_start(b"a\nLATE\n", &g, true),
            Ok(2),
            "wb: the length is known"
        );
    }

    #[test]
    fn a_file_shrunk_below_its_old_length_keeps_the_part_both_share() {
        let old = b"a\nbb\nccc\n";
        let g = rec(old, 2);
        assert_eq!(late_start(b"a\n", &g, false), Ok(2));
        assert_eq!(late_start(b"a\nLATE\n", &g, false), Ok(2));
    }

    #[test]
    fn a_file_that_changed_where_no_bring_back_changes_it_is_damage() {
        let old = b"a\nb\n";
        let g = rec(old, 4);
        assert!(late_start(b"X\nb\n", &g, false).is_err());
        assert!(late_start(b"a\n", &g, true).is_err(), "wb says sized to 4");
    }

    #[test]
    fn a_late_line_after_the_middle_of_a_line_is_taken_from_its_own_start() {
        let g = rec(b"a\nb", 3);
        assert_eq!(late_start(b"a\nb", &g, false), Ok(3), "no late line");
        assert_eq!(late_start(b"a\nbLATE\n", &g, false), Ok(3));
        // cut to 3 bytes by the size change, in the middle of `bb`
        let g = rec(b"a\nbb\n", 3);
        assert_eq!(late_start(b"a\nb", &g, false), Ok(3), "cut, no late line");
        assert_eq!(late_start(b"a\nbLATE\n", &g, false), Ok(3), "cut");
        // the zeros of an earlier attempt, recorded by the next
        let g = rec(b"a\n\0\0", 9);
        assert_eq!(late_start(b"a\n\0\0LATE\n", &g, false), Ok(4), "zeros");
    }
}
