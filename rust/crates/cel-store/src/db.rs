//! The store's file: where it lives, how each connection is set up, its
//! schema, and the rows of a mailbox as the traits read them.
//!
//! Every connection is short. A read is one statement in autocommit mode, so
//! no read transaction stays open; each change is one `BEGIN IMMEDIATE`,
//! committed before its call returns. What keeps a mailbox to one writer from
//! its look to its last change is [`Store::lock`], not a transaction.

use cel_format::json::Value;
use cel_format::mailbox::{parse_line, Entry, Scan};
use cel_format::mailboxes::Stamp;
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use std::collections::BTreeSet;
use std::fs::{File, OpenOptions, Permissions};
use std::io;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The store's file name, beside the mailboxes it holds.
pub const STORE_FILE: &str = "cel.db";

/// `PRAGMA user_version` of the schema below.
const SCHEMA_VERSION: i64 = 1;

/// How long a connection waits for another writer's transaction (an import's
/// is the longest) before it gives up.
const BUSY: Duration = Duration::from_secs(30);

const SCHEMA: &str = r#"
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE mail (
  seq   INTEGER PRIMARY KEY AUTOINCREMENT, -- never used again: a watcher asks for what is past the last it saw
  ws    TEXT NOT NULL,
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
CREATE INDEX mail_ws ON mail (ws, seq);
CREATE INDEX mail_unread ON mail (ws, to_, id) WHERE rec = 1 AND kind IS NOT 'resolution';
CREATE INDEX mail_ref ON mail (ws, ref, kind) WHERE ref IS NOT NULL;
CREATE INDEX mail_fp ON mail (ws, fp, from_, to_) WHERE fp IS NOT NULL;
CREATE INDEX mail_via ON mail (ws, via) WHERE via IS NOT NULL;
CREATE TABLE mail_archive (
  seq INTEGER PRIMARY KEY,
  ws  TEXT NOT NULL,
  raw TEXT NOT NULL,
  nl  INTEGER NOT NULL DEFAULT 1 CHECK (nl IN (0, 1))
);
CREATE INDEX mail_archive_ws ON mail_archive (ws, seq);
CREATE TABLE cursor (
  ws   TEXT NOT NULL,
  name TEXT NOT NULL,
  body TEXT NOT NULL,
  PRIMARY KEY (ws, name)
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

/// The mailboxes of one inbox folder, kept in `<folder>/cel.db`. Opening one
/// touches nothing until a method runs.
#[derive(Clone, Debug)]
pub struct Store {
    dir: PathBuf,
}

impl Store {
    /// The store of the inbox folder `dir`.
    pub fn at(dir: &Path) -> Store {
        Store {
            dir: dir.to_path_buf(),
        }
    }

    /// The folder the store and its mailboxes are in.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// The database file: `<folder>/cel.db`.
    pub fn file(&self) -> PathBuf {
        self.dir.join(STORE_FILE)
    }

    /// The lock of the mailbox `ws`, `<folder>/<ws>.mail.lock`, held until
    /// the file is dropped. Every writer of the mailbox takes it.
    pub(crate) fn lock(&self, ws: &str) -> io::Result<File> {
        let f = cel_format::lock::open_append(&self.dir.join(format!("{ws}.mail.lock")))?;
        cel_format::lock::lock(&f)?;
        Ok(f)
    }

    /// The archive of `ws` as the file `<ws>.archive.jsonl` would hold it: the
    /// lines prune moved out of the mailbox, in order.
    pub fn archive_bytes(&self, ws: &str) -> io::Result<Vec<u8>> {
        let c = self.connect()?;
        let mut st = c
            .prepare("SELECT raw, nl FROM mail_archive WHERE ws = ?1 ORDER BY seq")
            .io()?;
        let mut out = Vec::new();
        for row in st
            .query_map([ws], |r| {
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

    /// A connection to the store, its schema in place. Creates the file (0600)
    /// on first use.
    pub(crate) fn connect(&self) -> io::Result<Connection> {
        connect_at(&self.file())
    }
}

fn connect_at(path: &Path) -> io::Result<Connection> {
    if let Some(d) = path.parent() {
        std::fs::create_dir_all(d)?;
    }
    if !path.exists() {
        // Made 0600 before SQLite sees it: the file holds the mail.
        OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(path)?;
    }
    // SQLite turns an opener away at once, whatever its busy timeout, while
    // another connection makes the file a WAL one or tidies up as the last to
    // close it. Every cel command opens and closes the store, so that is
    // waited out here.
    let end = Instant::now() + BUSY;
    loop {
        match open(path) {
            Err(e) if is_busy(&e) && Instant::now() < end => {
                std::thread::sleep(Duration::from_millis(5));
            }
            r => return r,
        }
    }
}

fn is_busy(e: &io::Error) -> bool {
    e.get_ref()
        .and_then(|e| e.downcast_ref::<rusqlite::Error>())
        .and_then(rusqlite::Error::sqlite_error_code)
        == Some(rusqlite::ErrorCode::DatabaseBusy)
}

fn open(path: &Path) -> io::Result<Connection> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .io()?;
    conn.busy_timeout(BUSY).io()?;
    conn.execute_batch(
        "PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL; PRAGMA foreign_keys = OFF;",
    )
    .io()?;
    ensure_schema(&conn)?;
    restrict(path)?;
    Ok(conn)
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

fn ensure_schema(conn: &Connection) -> io::Result<()> {
    let v: i64 = conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .io()?;
    if v == SCHEMA_VERSION {
        return Ok(());
    }
    if v != 0 {
        return Err(io::Error::other(format!(
            "the store's schema is version {v}; this cel reads version {SCHEMA_VERSION}"
        )));
    }
    // Two first connections may race to create it: the second one waits on
    // the write lock, then finds the schema there.
    conn.execute_batch("BEGIN IMMEDIATE").io()?;
    let made = conn
        .query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
        .and_then(|v| {
            if v == 0 {
                conn.execute_batch(SCHEMA)?;
                conn.execute_batch(&format!("PRAGMA user_version = {SCHEMA_VERSION}"))?;
            }
            Ok(())
        });
    match made {
        Ok(()) => conn.execute_batch("COMMIT").io(),
        Err(e) => {
            let _ = conn.execute_batch("ROLLBACK");
            Err(io::Error::other(e))
        }
    }
}

pub(crate) fn meta_get(conn: &Connection, key: &str) -> io::Result<Option<String>> {
    conn.query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| r.get(0))
        .optional()
        .io()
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

/// Every workspace the store holds anything of: a mailbox, an archive or a
/// cursor.
pub(crate) fn known(conn: &Connection) -> io::Result<BTreeSet<String>> {
    let mut st = conn
        .prepare(
            "SELECT substr(key, 9) FROM meta WHERE substr(key, 1, 8) = 'mailbox:' \
             UNION SELECT ws FROM mail UNION SELECT ws FROM mail_archive \
             UNION SELECT ws FROM cursor",
        )
        .io()?;
    let v = st
        .query_map([], |r| r.get(0))
        .io()?
        .collect::<rusqlite::Result<_>>()
        .io()?;
    Ok(v)
}

/// Records that `ws` was changed in the store itself, so that no import takes
/// the files over it unasked. An import clears it.
pub(crate) fn mark_written(conn: &Connection, ws: &str) -> io::Result<()> {
    conn.prepare_cached("INSERT OR IGNORE INTO meta (key, value) VALUES (?1, '1')")
        .io()?
        .execute([format!("written:{ws}")])
        .io()
        .map(drop)
}

/// Whether `ws` was changed in the store since it was last imported.
pub(crate) fn written(conn: &Connection, ws: &str) -> io::Result<bool> {
    Ok(meta_get(conn, &format!("written:{ws}"))?.is_some())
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

/// Whether the mailbox `ws` exists: it was held, imported or created.
pub(crate) fn mailbox_exists(conn: &Connection, ws: &str) -> io::Result<bool> {
    Ok(meta_get(conn, &format!("mailbox:{ws}"))?.is_some())
}

/// Makes the mailbox `ws` exist (an empty one counts, as a file does).
pub(crate) fn mailbox_create(conn: &Connection, ws: &str) -> io::Result<()> {
    meta_put(conn, &format!("mailbox:{ws}"), "1")
}

/// One line of a mailbox as the store keeps it: its text without the newline,
/// whether it is a record (`rec`, else blank or `null`), and whether a newline
/// followed it in the file (`nl`; only a mailbox's last line can lack one).
#[derive(Clone, Debug)]
pub(crate) struct Row {
    pub seq: i64,
    pub raw: String,
    pub rec: bool,
    pub nl: bool,
}

/// Every line of `ws` in file order.
pub(crate) fn rows(conn: &Connection, ws: &str) -> io::Result<Vec<Row>> {
    let mut st = conn
        .prepare_cached("SELECT seq, raw, rec, nl FROM mail WHERE ws = ?1 ORDER BY seq")
        .io()?;
    let v = st
        .query_map([ws], |r| {
            Ok(Row {
                seq: r.get(0)?,
                raw: r.get(1)?,
                rec: r.get::<_, i64>(2)? == 1,
                nl: r.get::<_, i64>(3)? == 1,
            })
        })
        .io()?
        .collect::<rusqlite::Result<Vec<_>>>()
        .io()?;
    Ok(v)
}

/// Whether `ws` holds any line.
pub(crate) fn has_rows(conn: &Connection, ws: &str) -> io::Result<bool> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM mail WHERE ws = ?1)",
        [ws],
        |r| r.get::<_, bool>(0),
    )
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
                    seq: r.seq as u64,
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

/// The length of `ws`'s mailbox file, as the store last recorded it.
pub(crate) fn len_of(conn: &Connection, ws: &str) -> io::Result<u64> {
    match meta_get(conn, &format!("len:{ws}"))? {
        Some(v) => Ok(v.parse().unwrap_or(0)),
        None => Ok(0),
    }
}

/// Records that `ws` changed: its revision moves, its time is now, and its
/// file is `len` bytes long. Equal stamps mean the same mail.
pub(crate) fn mark_changed(conn: &Connection, ws: &str, len: u64) -> io::Result<()> {
    let rev = meta_get(conn, &format!("rev:{ws}"))?
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0)
        + 1;
    meta_put(conn, &format!("rev:{ws}"), &rev.to_string())?;
    meta_put(conn, &format!("len:{ws}"), &len.to_string())?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    meta_put(conn, &format!("changed:{ws}"), &now.to_string())
}

/// The stamp of `ws` now: None when it has no mailbox.
pub(crate) fn stamp_of(conn: &Connection, ws: &str) -> io::Result<Option<Stamp>> {
    if !mailbox_exists(conn, ws)? {
        return Ok(None);
    }
    let rev = meta_get(conn, &format!("rev:{ws}"))?
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0);
    let now = meta_get(conn, &format!("changed:{ws}"))?
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0);
    Ok(Some(Stamp::new(0, len_of(conn, ws)?, (rev, now))))
}

/// The mailbox's modification time, from the store's record of it.
pub(crate) fn changed_at(conn: &Connection, ws: &str) -> io::Result<Option<SystemTime>> {
    if !mailbox_exists(conn, ws)? {
        return Ok(None);
    }
    let nanos = meta_get(conn, &format!("changed:{ws}"))?
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0);
    Ok(Some(UNIX_EPOCH + Duration::from_nanos(nanos)))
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
    fn a_store_file_is_created_owner_only_with_its_schema() {
        let d = std::env::temp_dir().join(format!("cel-store-db-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        let s = Store::at(&d);
        let c = s.connect().unwrap();
        let n: i64 = c
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 4, "meta, mail, mail_archive and cursor");
        drop(c);
        for f in ["cel.db", "cel.db-wal", "cel.db-shm"] {
            let p = d.join(f);
            if p.exists() {
                let mode = std::fs::metadata(&p).unwrap().permissions().mode() & 0o777;
                assert_eq!(mode, 0o600, "{f}");
            }
        }
        std::fs::remove_dir_all(d).unwrap();
    }
}
