//! The store's files: one `<folder>/<ws>.db` per workspace, how each is opened,
//! its schema, and the rows of a mailbox as the traits read them.
//!
//! Every connection is short. A read is one statement in autocommit mode, so
//! no read transaction stays open; each change is one `BEGIN IMMEDIATE`,
//! committed before its call returns. What keeps a mailbox to one writer from
//! its look to its last change is [`Store::lock`], not a transaction.
//!
//! A read creates nothing. A workspace with no file, an empty file, or a file
//! with no schema yet reads as a missing mailbox, and only a write makes a
//! file. A file that cannot be opened, or whose schema or name is wrong, fails
//! with an error that names it; no other workspace's file is touched.

use cel_format::follow::{Line, Place};
use cel_format::json::Value;
use cel_format::mailbox::{parse_line, Entry, Scan};
use cel_format::mailboxes::Stamp;
use rusqlite::config::DbConfig;
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{File, OpenOptions, Permissions};
use std::io;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The extension of a workspace's store file: `<folder>/<ws>.db`.
pub const DB_EXT: &str = "db";

/// `PRAGMA user_version` of the schema below. Version 2 added `off` (the byte
/// offset of each line, the position a file reader would use); a version 1
/// file was written by an earlier build and is refused, not read as no mail.
pub(crate) const SCHEMA_VERSION: i64 = 2;

/// How long a connection waits for another writer's transaction (an import's
/// is the longest), or for a file another opener is making a WAL one, before
/// it gives up.
const BUSY: Duration = Duration::from_secs(30);

/// How long a single read waits for a change under way before it answers with the
/// mail as it is shown (see [`Store::for_single_reads`]).
const PATIENCE: Duration = Duration::from_secs(2);

/// How long after giving up on a workspace the next single reads of it do not wait
/// at all: a command makes several, and waits once.
const GAVE_UP: Duration = Duration::from_secs(10);

/// A writer that held the store this long says so once its change is shown
/// ([`shown_late`]): only one that did can have been given up on.
const LONG: Duration = Duration::from_secs(1);

const SCHEMA: &str = r#"
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE mail (
  seq   INTEGER PRIMARY KEY AUTOINCREMENT, -- never used again: a watcher asks for what is past the last it saw
  off   INTEGER NOT NULL,                  -- where the line starts in the mailbox file: the position `--seq` reports
  raw   TEXT NOT NULL,
  rec   INTEGER NOT NULL DEFAULT 1 CHECK (rec IN (0, 1)),
  nl    INTEGER NOT NULL DEFAULT 1 CHECK (nl IN (0, 1)),
  id    TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.id') = 'text' THEN json_extract(raw, '$.id') END) STORED,
  kind  TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.kind') = 'text' THEN json_extract(raw, '$.kind') END) STORED,
  to_   TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.to') = 'text' THEN json_extract(raw, '$.to') END) STORED,
  from_ TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.from') = 'text' THEN json_extract(raw, '$.from') END) STORED,
  ref   TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.ref') = 'text' THEN json_extract(raw, '$.ref') END) STORED,
  fp    TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.fp') = 'text' THEN json_extract(raw, '$.fp') END) STORED,
  via   TEXT GENERATED ALWAYS AS (CASE WHEN rec = 1 AND json_type(raw, '$.via') = 'text' THEN json_extract(raw, '$.via') END) STORED,
  CHECK (rec = 0 OR (json_valid(raw) AND json_type(raw) = 'object'))
);
CREATE INDEX mail_off ON mail (off);
CREATE INDEX mail_unread ON mail (to_, id) WHERE rec = 1 AND kind IS NOT 'resolution';
CREATE INDEX mail_ref ON mail (ref, kind) WHERE ref IS NOT NULL;
CREATE INDEX mail_fp ON mail (fp, from_, to_) WHERE fp IS NOT NULL;
CREATE INDEX mail_via ON mail (via) WHERE via IS NOT NULL;
CREATE TABLE mail_archive (
  seq INTEGER PRIMARY KEY,
  raw TEXT NOT NULL,
  nl  INTEGER NOT NULL DEFAULT 1 CHECK (nl IN (0, 1))
);
CREATE TABLE cursor (
  name TEXT PRIMARY KEY,
  body TEXT NOT NULL
) WITHOUT ROWID;
"#;

/// Turns a SQLite error into the `io::Error` the mailbox traits return.
pub(crate) trait IoExt<T> {
    fn io(self) -> io::Result<T>;
}

impl<T> IoExt<T> for rusqlite::Result<T> {
    fn io(self) -> io::Result<T> {
        self.map_err(io::Error::other)
    }
}

/// Names `path` in a SQLite failure, so that a damaged file is named.
fn named<T>(path: &Path, r: rusqlite::Result<T>) -> io::Result<T> {
    r.map_err(|e| io::Error::other(format!("{}: {}", path.display(), words(&e))))
}

/// A SQLite error in its own words, except where those are "disk I/O error" for a
/// disk with no room.
pub(crate) fn words(e: &rusqlite::Error) -> String {
    if no_shared_memory(e) {
        "there is no room on the disk to open it (its shared memory file, 32 kB)".to_string()
    } else {
        e.to_string()
    }
}

/// Whether SQLite could not make a store's shared memory file, which the first to
/// open a store makes: on a disk with no room for it.
fn no_shared_memory(e: &rusqlite::Error) -> bool {
    use rusqlite::ffi::{SQLITE_IOERR_SHMMAP, SQLITE_IOERR_SHMOPEN, SQLITE_IOERR_SHMSIZE};
    e.sqlite_error().is_some_and(|s| {
        [
            SQLITE_IOERR_SHMSIZE,
            SQLITE_IOERR_SHMOPEN,
            SQLITE_IOERR_SHMMAP,
        ]
        .contains(&s.extended_code)
    })
}

/// Names `path` in an error that is still SQLite's own: damage found once the
/// file is open says no more than "malformed".
pub(crate) fn naming<T>(path: &Path, r: io::Result<T>) -> io::Result<T> {
    r.map_err(|e| {
        if e.get_ref().is_some_and(|i| i.is::<rusqlite::Error>()) {
            io::Error::other(format!("{}: {e}", path.display()))
        } else {
            e
        }
    })
}

/// The mailboxes of one inbox folder: each workspace's mail is `<folder>/<ws>.db`.
/// Opening one touches nothing until a method runs.
#[derive(Clone, Debug)]
pub struct Store {
    dir: PathBuf,
    /// Some for single reads: the workspaces given up on, each with when, and
    /// whether that was told.
    early: Option<Early>,
}

type Early = Arc<Mutex<BTreeMap<String, (Instant, bool)>>>;

impl Store {
    /// The store of the inbox folder `dir`. A read of it holds every change that was
    /// under way, however long that takes ([`BUSY`]), or fails: what a watch, a
    /// writer and a switch need.
    pub fn at(dir: &Path) -> Store {
        Store {
            dir: dir.to_path_buf(),
            early: None,
        }
    }

    /// The same store for reads that are answered once and not asked again, by a
    /// person or a page. One waits [`PATIENCE`] for a change under way, then answers
    /// with the mail as it is shown and is told of by [`Store::take_early`]: a writer
    /// that is frozen, or whose flush hangs, must not take reading from everybody.
    pub fn for_single_reads(dir: &Path) -> Store {
        Store {
            dir: dir.to_path_buf(),
            early: Some(Early::default()),
        }
    }

    /// The workspaces a single read gave up waiting on since this was last asked.
    pub(crate) fn take_early(&self) -> Vec<String> {
        let Some(early) = &self.early else {
            return Vec::new();
        };
        let mut told = Vec::new();
        for (ws, e) in early.lock().unwrap_or_else(|p| p.into_inner()).iter_mut() {
            if !std::mem::replace(&mut e.1, true) {
                told.push(ws.clone());
            }
        }
        told
    }

    /// Waits until `conn` shows every change under way (see [`wait_shown`]), or, for a
    /// single read, until it gives up and notes that.
    fn settle(&self, conn: &Connection, ws: &str) -> rusqlite::Result<()> {
        let Some(early) = &self.early else {
            return wait_shown(conn);
        };
        let at = || early.lock().unwrap_or_else(|p| p.into_inner());
        let gave_up = at().get(ws).map(|e| e.0);
        let gave_up = gave_up.filter(|t| t.elapsed() < GAVE_UP);
        conn.busy_timeout(match gave_up {
            Some(_) => Duration::ZERO,
            None => PATIENCE,
        })?;
        let shown = wait_shown(conn);
        conn.busy_timeout(BUSY)?;
        match shown {
            Err(e) if is_busy(&e) => {
                let when = gave_up.unwrap_or_else(Instant::now);
                at().insert(ws.to_string(), (when, false));
                Ok(())
            }
            r => r,
        }
    }

    /// The folder the store files and their mailboxes are in.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// The store file of `ws`: `<folder>/<ws>.db`.
    pub fn file(&self, ws: &str) -> PathBuf {
        self.dir.join(format!("{ws}.{DB_EXT}"))
    }

    /// The lock of the mailbox `ws`, `<folder>/<ws>.mail.lock`, held until the
    /// file is dropped. Every writer of the mailbox takes it.
    pub(crate) fn lock(&self, ws: &str) -> io::Result<File> {
        let f = cel_format::lock::open_append(&self.dir.join(format!("{ws}.mail.lock")))?;
        cel_format::lock::lock(&f)?;
        Ok(f)
    }

    /// The import lock of `ws`, `<folder>/<ws>.import.lock`: one import of a
    /// workspace at a time, held for that workspace alone.
    pub(crate) fn import_lock(&self, ws: &str) -> io::Result<File> {
        let f = cel_format::lock::open_append(&self.dir.join(format!("{ws}.import.lock")))?;
        cel_format::lock::lock(&f)?;
        Ok(f)
    }

    /// The same lock, or None when another holds it for as long as `wait`.
    pub(crate) fn import_lock_within(&self, ws: &str, wait: Duration) -> io::Result<Option<File>> {
        let f = cel_format::lock::open_append(&self.dir.join(format!("{ws}.import.lock")))?;
        Ok(cel_format::lock::lock_within(&f, wait)?.then_some(f))
    }

    /// The workspaces with a store file in the folder, in name order: every
    /// `<ws>.db`, whether or not it holds a mailbox, and whatever it is. A
    /// folder or a link of that name is listed too: what opens it says what is
    /// wrong, where passing it over would read as no mail.
    pub fn names(&self) -> io::Result<Vec<String>> {
        let rd = match std::fs::read_dir(&self.dir) {
            Ok(rd) => rd,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(e),
        };
        let mut names = BTreeSet::new();
        for e in rd {
            let Ok(name) = e?.file_name().into_string() else {
                continue;
            };
            if let Some(ws) = name.strip_suffix(".db").filter(|w| !w.is_empty()) {
                names.insert(ws.to_string());
            }
        }
        Ok(names.into_iter().collect())
    }

    /// The archive of `ws` as the file `<ws>.archive.jsonl` would hold it: the
    /// lines prune moved out of the mailbox, in order.
    pub fn archive_bytes(&self, ws: &str) -> io::Result<Vec<u8>> {
        let Some(c) = self.open_read(ws)? else {
            return Ok(Vec::new());
        };
        let mut st = c
            .prepare("SELECT raw, nl FROM mail_archive ORDER BY seq")
            .io()?;
        let mut out = Vec::new();
        for row in st
            .query_map([], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? == 1))
            })
            .io()?
        {
            let (raw, nl) = row.io()?;
            out.extend_from_slice(raw.as_bytes());
            if nl {
                out.push(b'\n');
            }
        }
        Ok(out)
    }

    /// The store of `ws` for reading: None when there is no file, or none with
    /// a schema yet (an empty file). Creates nothing. What is read holds every
    /// commit that had reached the store's log by now (see [`wait_shown`]), unless
    /// this is a store for single reads and it gave up waiting.
    pub(crate) fn open_read(&self, ws: &str) -> io::Result<Option<Connection>> {
        let path = self.file(ws);
        // Only a file that is not there is no mail: one that cannot be looked
        // at, or a link to nothing, is an error.
        match std::fs::symlink_metadata(&path) {
            Ok(_) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(io::Error::new(e.kind(), format!("{}: {e}", path.display()))),
        }
        // An empty file has no schema, and is not opened to ask: SQLite deletes a log
        // that lies beside an empty database. If this one was emptied by damage, the
        // newest mail is in that log.
        if std::fs::metadata(&path).is_ok_and(|m| m.len() == 0) {
            return Ok(None);
        }
        let conn = named(&path, self.open_file(ws))?;
        let v = named(
            &path,
            conn.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)),
        )?;
        if v == 0 {
            return Ok(None);
        }
        check_version(v, &path)?;
        check_name(&conn, ws, &path)?;
        Ok(Some(conn))
    }

    /// The store file of `ws` as it is, whatever it holds, in SQLite's own words.
    ///
    /// A single read works on a disk with no room too. Nothing can be written there,
    /// so there is no change under way to wait for.
    pub(crate) fn open_file(&self, ws: &str) -> rusqlite::Result<Connection> {
        let conn = open_path(&self.file(ws))?;
        match self.settle(&conn, ws) {
            Err(e) if self.early.is_some() && (no_shared_memory(&e) || is_full(&e)) => {
                drop(conn);
                open_without_shared_memory(&self.file(ws))
            }
            r => r.map(|()| conn),
        }
    }

    /// The store of `ws` for writing: made (0600, with its schema and its name)
    /// when there is no file yet.
    pub(crate) fn open_write(&self, ws: &str) -> io::Result<Connection> {
        let path = self.file(ws);
        let cannot = |e: io::Error| io::Error::new(e.kind(), format!("{}: {e}", path.display()));
        std::fs::create_dir_all(&self.dir).map_err(cannot)?;
        // A file that is not there is made, 0600 before SQLite sees it: the file
        // holds the mail. A link is followed, so one to nothing is refused here:
        // creating the file would make its target, and a write would start an
        // empty mailbox where a read had just refused.
        match std::fs::symlink_metadata(&path) {
            Ok(_) => {
                if let Err(e) = std::fs::metadata(&path) {
                    return Err(io::Error::other(format!(
                        "{}: it is a link to nothing ({e}) - refused, and nothing was written",
                        path.display()
                    )));
                }
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                match OpenOptions::new()
                    .create_new(true)
                    .append(true)
                    .mode(0o600)
                    .open(&path)
                {
                    Ok(_) => {}
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
                    Err(e) => return Err(cannot(e)),
                }
            }
            Err(e) => return Err(cannot(e)),
        }
        // SQLite turns an opener away at once, whatever its busy timeout, while
        // another connection makes the file a WAL one or tidies up as the last
        // to close it. Every cel command opens and closes the store, so that is
        // waited out here.
        let end = Instant::now() + BUSY;
        let conn = loop {
            match open_wal(&path) {
                Err(e) if is_busy(&e) && Instant::now() < end => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                r => break named(&path, r)?,
            }
        };
        ensure_schema(&conn, ws, &path)?;
        restrict(&path)?;
        Ok(conn)
    }
}

/// A store opened for reading alone, with SQLite's index of the log in this process's
/// own memory. The failed open before it left the shared memory file, empty: SQLite
/// asks that it is there. A process that has the store open with one that is whole
/// shares it as ever.
fn open_without_shared_memory(path: &Path) -> rusqlite::Result<Connection> {
    let name: String = path
        .as_os_str()
        .as_encoded_bytes()
        .iter()
        .map(|b| match b {
            b'/' | b'.' | b'-' | b'_' => (*b as char).to_string(),
            b if b.is_ascii_alphanumeric() => (*b as char).to_string(),
            b => format!("%{b:02X}"),
        })
        .collect();
    let conn = Connection::open_with_flags(
        format!("file:{name}?mode=ro&readonly_shm=1"),
        OpenFlags::SQLITE_OPEN_READ_ONLY
            | OpenFlags::SQLITE_OPEN_URI
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(BUSY)?;
    Ok(conn)
}

/// Waits until a commit under way is shown to readers, as long as a writer waits
/// for another ([`BUSY`]). SQLite writes a commit to the log, flushes it, and shows
/// it last, through shared memory: that changes no file's stamp and wakes no
/// watcher. A reader woken by the log's write, or by its stamp, could otherwise
/// read the mail without that commit and never look again. The writer holds the
/// store's write lock until its commit is shown, so a reader that has had the lock
/// sees every commit it could know of. The lock is given back at once, and nothing
/// is written.
pub(crate) fn wait_shown(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch("BEGIN IMMEDIATE; ROLLBACK")
}

/// Leaves the store's log when `conn` is the last to close. SQLite would move the log
/// into the database there, with two flushes under a lock that keeps every reader out:
/// a flush that hangs would take the mail from everybody. A writer still moves it once
/// it has grown, after its commit is shown and with nobody kept out. The mail is
/// `<ws>.db` and `<ws>.db-wal` together, so a copy needs both.
fn keep_log(conn: &Connection) -> rusqlite::Result<()> {
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true)
        .map(drop)
}

/// Moves what the store's log holds into the database, keeping nobody out while it
/// does: an import and a switch end with it, so what they leave is one whole file. The
/// changes are committed, so one it cannot move yet is not a failure.
pub(crate) fn into_file(conn: &Connection) {
    let _ = conn.query_row("PRAGMA wal_checkpoint(PASSIVE)", [], |_| Ok(()));
}

/// Changes the stamp of the store's log, after a change that took [`LONG`] or more is
/// shown. The log's last write was before its flush, so a reader that gave up in
/// between and keeps its answer by the stamps would otherwise never look again.
pub(crate) fn shown_late(path: &Path, began: Instant) {
    if began.elapsed() < LONG {
        return;
    }
    // The log and not the database: closing a file of the database's would drop the
    // locks SQLite holds on it. A stamp that cannot be set is no reason to call mail
    // that is kept a failure.
    let _ = OpenOptions::new()
        .append(true)
        .open(PathBuf::from(format!("{}-wal", path.display())))
        .and_then(|log| log.set_modified(SystemTime::now()));
}

/// A store file at any path, which its log stays beside when it is closed.
pub(crate) fn open_path(path: &Path) -> rusqlite::Result<Connection> {
    let conn = Connection::open_with_flags(path, rw_flags())?;
    conn.busy_timeout(BUSY)?;
    keep_log(&conn)?;
    Ok(conn)
}

pub(crate) fn rw_flags() -> OpenFlags {
    OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX
}

/// A connection in WAL mode, which a write needs and a read does not change.
fn open_wal(path: &Path) -> rusqlite::Result<Connection> {
    let conn = open_path(path)?;
    conn.execute_batch("PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL;")?;
    Ok(conn)
}

fn is_full(e: &rusqlite::Error) -> bool {
    e.sqlite_error_code() == Some(rusqlite::ErrorCode::DiskFull)
}

fn is_busy(e: &rusqlite::Error) -> bool {
    e.sqlite_error_code() == Some(rusqlite::ErrorCode::DatabaseBusy)
}

/// The database, its write-ahead log and its shared memory file are all
/// 0600, whatever the umask.
fn restrict(path: &Path) -> io::Result<()> {
    for suffix in ["", "-wal", "-shm"] {
        let mut p = path.as_os_str().to_os_string();
        p.push(suffix);
        let p = PathBuf::from(p);
        if p.exists() {
            std::fs::set_permissions(&p, Permissions::from_mode(0o600))?;
        }
    }
    Ok(())
}

fn check_version(v: i64, path: &Path) -> io::Result<()> {
    if v == SCHEMA_VERSION {
        return Ok(());
    }
    Err(io::Error::other(format!(
        "{}: its schema is version {v}; this cel reads version {SCHEMA_VERSION}",
        path.display()
    )))
}

/// A store file names its workspace in its own `meta`. A file copied or renamed
/// by hand names another, and is refused, with both names.
fn check_name(conn: &Connection, ws: &str, path: &Path) -> io::Result<()> {
    match naming(path, meta_get(conn, "name"))? {
        Some(n) if n == ws => Ok(()),
        Some(n) => Err(io::Error::other(format!(
            "{}: this file is workspace '{n}', not '{ws}' - it was copied or renamed by hand; refused",
            path.display()
        ))),
        None => Err(io::Error::other(format!(
            "{}: it names no workspace - refused",
            path.display()
        ))),
    }
}

/// Whether the open file is a store of `ws` that this cel reads.
pub(crate) fn check_schema(conn: &Connection, ws: &str, path: &Path) -> io::Result<()> {
    let v = conn.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0));
    check_version(named(path, v)?, path)?;
    check_name(conn, ws, path)
}

/// Creates the schema in an empty store file, and checks an existing one. Two
/// first connections may race to create it: the second one waits on the write
/// lock, then finds the schema there.
fn ensure_schema(conn: &Connection, ws: &str, path: &Path) -> io::Result<()> {
    let version = |c: &Connection| {
        named(
            path,
            c.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)),
        )
    };
    if version(conn)? == 0 {
        named(path, conn.execute_batch("BEGIN IMMEDIATE"))?;
        let made = (|| -> rusqlite::Result<()> {
            if version(conn).is_ok_and(|v| v == 0) {
                conn.execute_batch(SCHEMA)?;
                conn.execute("INSERT INTO meta (key, value) VALUES ('name', ?1)", [ws])?;
                conn.execute_batch(&format!("PRAGMA user_version = {SCHEMA_VERSION}"))?;
            }
            Ok(())
        })();
        match made {
            Ok(()) => named(path, conn.execute_batch("COMMIT"))?,
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK");
                return Err(io::Error::other(format!("{}: {e}", path.display())));
            }
        }
    }
    check_version(version(conn)?, path)?;
    check_name(conn, ws, path)
}

pub(crate) fn meta_get(conn: &Connection, key: &str) -> io::Result<Option<String>> {
    conn.query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| r.get(0))
        .optional()
        .io()
}

/// The keys of the meta table that start with `prefix`, in key order.
pub(crate) fn meta_keys(conn: &Connection, prefix: &str) -> io::Result<Vec<String>> {
    let mut st = conn
        .prepare("SELECT key FROM meta WHERE substr(key, 1, length(?1)) = ?1 ORDER BY key")
        .io()?;
    let keys = st
        .query_map([prefix], |r| r.get::<_, String>(0))
        .io()?
        .collect::<rusqlite::Result<Vec<String>>>()
        .io()?;
    Ok(keys)
}

pub(crate) fn meta_put(conn: &Connection, key: &str, value: &str) -> io::Result<()> {
    conn.execute(
        "INSERT INTO meta (key, value) VALUES (?1, ?2) \
         ON CONFLICT (key) DO UPDATE SET value = excluded.value",
        params![key, value],
    )
    .io()
    .map(drop)
}

/// Records that the store was changed in itself, so that no import takes the
/// files over it unasked. An import clears it.
pub(crate) fn mark_written(conn: &Connection) -> io::Result<()> {
    conn.prepare_cached("INSERT OR IGNORE INTO meta (key, value) VALUES ('written', '1')")
        .io()?
        .execute([])
        .io()
        .map(drop)
}

/// Whether the store was changed since it was last imported.
pub(crate) fn written(conn: &Connection) -> io::Result<bool> {
    Ok(meta_get(conn, "written")?.is_some())
}

/// Whether SQLite reads `raw` as a JSON object, which the schema asks of a
/// record. cel's own reader takes a few lines SQLite does not (a bare tab in a
/// string, a number with a leading zero).
pub(crate) fn reads(conn: &Connection, raw: &str) -> io::Result<bool> {
    conn.prepare_cached("SELECT CASE WHEN json_valid(?1) THEN json_type(?1) = 'object' ELSE 0 END")
        .io()?
        .query_row([raw], |r| r.get(0))
        .io()
}

/// Whether the mailbox exists: it was held, imported or created.
pub(crate) fn mailbox_exists(conn: &Connection) -> io::Result<bool> {
    Ok(meta_get(conn, "mailbox")?.is_some())
}

/// Makes the mailbox exist (an empty one counts, as a file does).
pub(crate) fn mailbox_create(conn: &Connection) -> io::Result<()> {
    meta_put(conn, "mailbox", "1")
}

/// One line of a mailbox as the store keeps it: its text without the newline,
/// whether it is a record (`rec`, else blank or `null`), and whether a newline
/// followed it in the file (`nl`; only a mailbox's last line can lack one).
#[derive(Clone, Debug)]
pub(crate) struct Row {
    /// The row's own identity, never reused: a watcher asks for what is past
    /// the last it saw by this.
    pub seq: i64,
    /// Where the line starts in the mailbox file: the position a reader is
    /// given (`--seq`, `Entry.seq`), so it moves exactly as a file's would.
    pub off: u64,
    pub raw: String,
    pub rec: bool,
    pub nl: bool,
}

/// Every line of the mailbox in file order.
pub(crate) fn rows(conn: &Connection) -> io::Result<Vec<Row>> {
    let mut st = conn
        .prepare_cached("SELECT seq, off, raw, rec, nl FROM mail ORDER BY seq")
        .io()?;
    let v = st
        .query_map([], |r| {
            Ok(Row {
                seq: r.get(0)?,
                off: r.get::<_, i64>(1)? as u64,
                raw: r.get(2)?,
                rec: r.get::<_, i64>(3)? == 1,
                nl: r.get::<_, i64>(4)? == 1,
            })
        })
        .io()?
        .collect::<rusqlite::Result<Vec<_>>>()
        .io()?;
    Ok(v)
}

/// Appends `lines` (each its text, whether a record, whether a newline ends
/// it) after the last line, at the offsets the file would give them. A last
/// line without its newline gets one first, as the file would: the lines
/// that follow it would otherwise be joined to it.
pub(crate) fn append_lines(conn: &Connection, lines: &[(&str, bool, bool)]) -> io::Result<()> {
    let last: Option<(i64, u64, i64, bool)> = conn
        .query_row(
            "SELECT seq, off, length(CAST(raw AS BLOB)), nl FROM mail ORDER BY seq DESC LIMIT 1",
            [],
            |r| {
                Ok((
                    r.get(0)?,
                    r.get::<_, i64>(1)? as u64,
                    r.get(2)?,
                    r.get::<_, i64>(3)? == 1,
                ))
            },
        )
        .optional()
        .io()?;
    let mut at = match last {
        None => 0,
        Some((seq, off, len, nl)) => {
            if !nl {
                conn.execute("UPDATE mail SET nl = 1 WHERE seq = ?1", [seq])
                    .io()?;
            }
            off + len as u64 + 1
        }
    };
    let mut ins = conn
        .prepare_cached("INSERT INTO mail (off, raw, rec, nl) VALUES (?1, ?2, ?3, ?4)")
        .io()?;
    for (raw, rec, nl) in lines {
        ins.execute(params![at as i64, raw, i64::from(*rec), i64::from(*nl)])
            .io()?;
        at += raw.len() as u64 + u64::from(*nl);
    }
    Ok(())
}

/// Recomputes every line's `off` from the lines before it, after a change
/// that removed or rewrote lines: the positions after the change move as the
/// file's would. Only the lines whose position changed are written.
pub(crate) fn renumber(conn: &Connection) -> io::Result<()> {
    let mut st = conn
        .prepare("SELECT seq, off, length(CAST(raw AS BLOB)), nl FROM mail ORDER BY seq")
        .io()?;
    let mut at = 0u64;
    let mut moved = Vec::new();
    for row in st
        .query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
            ))
        })
        .io()?
    {
        let (seq, off, len, nl) = row.io()?;
        if off as u64 != at {
            moved.push((seq, at));
        }
        at += len as u64 + nl as u64;
    }
    drop(st);
    for (seq, off) in moved {
        conn.execute(
            "UPDATE mail SET off = ?2 WHERE seq = ?1",
            params![seq, off as i64],
        )
        .io()?;
    }
    Ok(())
}

/// Whether the store is in charge of its workspace's mail (the switch set it,
/// `cel store back` clears it). A store that is not in charge is the files' copy.
pub(crate) fn in_charge(conn: &Connection) -> io::Result<bool> {
    Ok(meta_get(conn, "authority")?.as_deref() == Some("store"))
}

/// The length of the mailbox file the rows make: where its last line ends,
/// its newline included. 0 for no line.
pub(crate) fn end_of(conn: &Connection) -> io::Result<u64> {
    conn.query_row(
        "SELECT off + length(CAST(raw AS BLOB)) + nl FROM mail ORDER BY seq DESC LIMIT 1",
        [],
        |r| r.get::<_, i64>(0),
    )
    .optional()
    .io()
    .map(|v| v.unwrap_or(0) as u64)
}

/// The rows after `seq`, in order: each row's sequence number, its text, and
/// whether a newline ends it.
pub(crate) fn rows_after(conn: &Connection, seq: i64) -> io::Result<Vec<(i64, String, bool)>> {
    let mut st = conn
        .prepare_cached("SELECT seq, raw, nl FROM mail WHERE seq > ?1 ORDER BY seq")
        .io()?;
    let rows = st
        .query_map([seq], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get::<_, i64>(2)? == 1))
        })
        .io()?
        .collect::<rusqlite::Result<Vec<_>>>()
        .io();
    rows
}

/// Whether the mailbox holds any line.
pub(crate) fn has_rows(conn: &Connection) -> io::Result<bool> {
    conn.query_row("SELECT EXISTS (SELECT 1 FROM mail)", [], |r| {
        r.get::<_, bool>(0)
    })
    .io()
}

/// The lines as a [`Scan`]: the records with their line numbers, and the
/// length of the file they make (`end`, as a file scan reports it).
pub(crate) fn scan_of(rows: &[Row]) -> Scan {
    let mut s = Scan {
        lines: rows.len(),
        ..Scan::default()
    };
    let mut end = 0u64;
    for (i, r) in rows.iter().enumerate() {
        end += r.raw.len() as u64 + u64::from(r.nl);
        s.null_line |= r.raw.trim_ascii() == "null";
        if r.rec {
            if let Ok(Some(value)) = parse_line(r.raw.as_bytes()) {
                s.entries.push(Entry {
                    seq: r.off,
                    line: i + 1,
                    value,
                });
            }
        }
    }
    s.end = end;
    s
}

/// The bytes of the mailbox file these lines make.
pub(crate) fn bytes_of(rows: &[Row]) -> Vec<u8> {
    let mut b = Vec::with_capacity(rows.iter().map(|r| r.raw.len() + 1).sum());
    for r in rows {
        b.extend_from_slice(r.raw.as_bytes());
        if r.nl {
            b.push(b'\n');
        }
    }
    b
}

/// The length of the mailbox file, as the store last recorded it.
pub(crate) fn len_of(conn: &Connection) -> io::Result<u64> {
    match meta_get(conn, "len")? {
        Some(v) => Ok(v.parse().unwrap_or(0)),
        None => Ok(0),
    }
}

/// Records that the mailbox changed: its revision moves, its time is now, and
/// its file is `len` bytes long. Equal stamps mean the same mail.
pub(crate) fn mark_changed(conn: &Connection, len: u64) -> io::Result<()> {
    let rev = meta_get(conn, "rev")?
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0)
        + 1;
    meta_put(conn, "rev", &rev.to_string())?;
    meta_put(conn, "len", &len.to_string())?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    meta_put(conn, "changed", &now.to_string())
}

/// The stamp of the mailbox now: None when it has none.
pub(crate) fn stamp_of(conn: &Connection) -> io::Result<Option<Stamp>> {
    if !mailbox_exists(conn)? {
        return Ok(None);
    }
    let rev = meta_get(conn, "rev")?
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0);
    let now = meta_get(conn, "changed")?
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0);
    Ok(Some(Stamp::new(0, len_of(conn)?, (rev, now))))
}

/// The mailbox's modification time, from the store's record of it.
pub(crate) fn changed_at(conn: &Connection) -> io::Result<Option<SystemTime>> {
    if !mailbox_exists(conn)? {
        return Ok(None);
    }
    let nanos = meta_get(conn, "changed")?
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0);
    Ok(Some(UNIX_EPOCH + Duration::from_nanos(nanos)))
}

/// The raw text of the mailbox row `seq`, when there is one.
pub(crate) fn row_raw_at(conn: &Connection, seq: i64) -> io::Result<Option<String>> {
    conn.query_row("SELECT raw FROM mail WHERE seq = ?1", [seq], |r| r.get(0))
        .optional()
        .io()
}

/// The mailbox's whole lines of `rows` (the rows a follow reads), in order: a
/// line stops at the first row without its newline, which only the last can lack.
pub(crate) fn store_lines(rows: Vec<(i64, String, bool)>) -> Vec<Line> {
    rows.into_iter()
        .take_while(|r| r.2)
        .map(|(seq, raw, _)| Line {
            next: seq as u64,
            raw: raw.into_bytes(),
        })
        .collect()
}

/// Every whole line of the mailbox, for a follow that begins or resyncs.
pub(crate) fn store_all(conn: &Connection) -> io::Result<Vec<Line>> {
    Ok(store_lines(rows_after(conn, 0)?))
}

/// The mailbox's whole lines after `p`, when the row `p` names (the line before
/// the place) is still there with the same text. None when it is not.
pub(crate) fn store_after(conn: &Connection, p: &Place) -> io::Result<Option<Vec<Line>>> {
    let seq = p.at as i64;
    if !(seq == 0 && p.last.is_empty()) {
        match row_raw_at(conn, seq)? {
            Some(raw) if raw.as_bytes() == p.last.as_slice() => {}
            _ => return Ok(None),
        }
    }
    Ok(Some(store_lines(rows_after(conn, seq)?)))
}

/// The archive's whole lines, in order.
pub(crate) fn store_archive(conn: &Connection) -> io::Result<Vec<Line>> {
    let mut st = conn
        .prepare_cached("SELECT raw, nl FROM mail_archive ORDER BY seq")
        .io()?;
    let rows = st
        .query_map([], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? == 1))
        })
        .io()?
        .collect::<rusqlite::Result<Vec<_>>>()
        .io()?;
    Ok(rows
        .into_iter()
        .filter(|r| r.1)
        .map(|(raw, _)| Line {
            next: 0,
            raw: raw.into_bytes(),
        })
        .collect())
}

/// The archive's lines in order, the last one included when it has no newline yet
/// (see `follow::lines_with_last`). For a follow's base only: announcing takes
/// `store_archive`, which leaves an unfinished line out.
pub(crate) fn store_archive_all(conn: &Connection) -> io::Result<Vec<Line>> {
    let mut st = conn
        .prepare_cached("SELECT raw FROM mail_archive ORDER BY seq")
        .io()?;
    let rows = st
        .query_map([], |r| r.get::<_, String>(0))
        .io()?
        .collect::<rusqlite::Result<Vec<_>>>()
        .io()?;
    Ok(rows
        .into_iter()
        .map(|raw| Line {
            next: 0,
            raw: raw.into_bytes(),
        })
        .collect())
}

/// The archive's mark: its first and last sequence numbers. A follow takes two
/// equal marks for the same archive; an import that replaces it moves them.
pub(crate) fn archive_mark(conn: &Connection) -> io::Result<String> {
    let (lo, hi): (i64, i64) = conn
        .query_row(
            "SELECT COALESCE(MIN(seq), 0), COALESCE(MAX(seq), 0) FROM mail_archive",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .io()?;
    Ok(format!("{lo}:{hi}"))
}

/// A record's JSON value, for the rows of a [`Row`] that are records.
pub(crate) fn value_of(raw: &str) -> Option<Value> {
    match parse_line(raw.as_bytes()) {
        Ok(Some(v)) => Some(v),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_store_file_is_created_owner_only_with_its_schema_and_name() {
        let d = std::env::temp_dir().join(format!("cel-store-db-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        let s = Store::at(&d);
        let c = s.open_write("w").unwrap();
        let n: i64 = c
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 4, "meta, mail, mail_archive and cursor");
        assert_eq!(meta_get(&c, "name").unwrap().as_deref(), Some("w"));
        drop(c);
        for f in ["w.db", "w.db-wal", "w.db-shm"] {
            let p = d.join(f);
            if p.exists() {
                let mode = std::fs::metadata(&p).unwrap().permissions().mode() & 0o777;
                assert_eq!(mode, 0o600, "{f}");
            }
        }
        std::fs::remove_dir_all(d).unwrap();
    }
}
