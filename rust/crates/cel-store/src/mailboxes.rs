//! [`Mailboxes`], [`Held`] and [`Follow`] for [`Store`]: the meanings the
//! file implementation gives (docs/mailbox-contract.md), on SQLite, one file
//! per workspace.
//!
//! Where a file has no store equivalent, the store says so: a store has no
//! torn line (a row is whole or absent), no migrate journal and no unread
//! index file, so `interrupted` is always false, `finish_interrupted` does
//! nothing, and `unread_index` is read from the rows. A corrupt line cannot
//! be written to the store at all: `append` refuses it, and import refuses
//! the mailbox that holds one. A read of a workspace with no file creates
//! nothing (see `db`).

use crate::db::{self, IoExt, Store};
use cel_format::cursor::Cursor;
use cel_format::follow::Track;
use cel_format::index::{Index, Item};
use cel_format::json::Value;
use cel_format::mailbox::{parse_line, Scan};
use cel_format::mailboxes::{
    fold_cursor, migrate_line, migration_groups, migration_pairs, Follow, Held, Mailboxes, RawLine,
    Stamp,
};
use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use std::fs::File;
use std::io;
use std::path::PathBuf;
use std::time::{Instant, SystemTime};

/// A cursor's name: `<recipient>`, or `<recipient>.<reader>`, as its file
/// is named between the mailbox and `.cursor`.
pub(crate) fn cursor_name(recipient: &str, reader: Option<&str>) -> String {
    match reader {
        Some(r) if !r.is_empty() => format!("{recipient}.{r}"),
        _ => recipient.to_string(),
    }
}

/// Every cursor name of the workspace, in the order the files sort: by the
/// file name `<ws>.<name>.cursor`, which is `<name>.cursor` once `<ws>.` is
/// set aside.
pub(crate) fn cursor_names(c: &Connection) -> io::Result<Vec<String>> {
    let mut st = c.prepare("SELECT name FROM cursor").io()?;
    let mut names = st
        .query_map([], |r| r.get::<_, String>(0))
        .io()?
        .collect::<rusqlite::Result<Vec<String>>>()
        .io()?;
    names.sort_by_key(|n| format!("{n}.cursor"));
    Ok(names)
}

pub(crate) fn cursor_body(c: &Connection, name: &str) -> io::Result<Option<String>> {
    c.query_row(
        "SELECT body FROM cursor WHERE name = ?1",
        params![name],
        |r| r.get(0),
    )
    .optional()
    .io()
}

/// Every cursor of the store with its place, by name, in the order [`cursor_names`] gives.
pub(crate) fn cursor_places(c: &Connection) -> io::Result<Vec<(String, Cursor)>> {
    cursor_names(c)?
        .into_iter()
        .map(|n| {
            let body = cursor_body(c, &n)?.unwrap_or_default();
            Ok((n, Cursor::parse(&body)))
        })
        .collect()
}

/// The lines of `bytes` as text, each with whether a newline ended it: the
/// shape of a mailbox file. Refuses bytes that are not UTF-8, since the store
/// keeps text.
pub(crate) fn text_lines(bytes: &[u8]) -> io::Result<Vec<(&str, bool)>> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    let ends = bytes.ends_with(b"\n");
    let body = bytes.strip_suffix(b"\n").unwrap_or(bytes);
    let n = body.split(|&b| b == b'\n').count();
    body.split(|&b| b == b'\n')
        .enumerate()
        .map(|(i, p)| {
            std::str::from_utf8(p)
                .map(|t| (t, ends || i + 1 < n))
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("not UTF-8: {e}")))
        })
        .collect()
}

fn no_mailbox(ws: &str) -> io::Error {
    io::Error::new(
        io::ErrorKind::NotFound,
        format!("{ws}: there is no mailbox"),
    )
}

impl Store {
    /// The store of `ws` for reading its mailbox: None when the workspace has
    /// no mailbox (a file without one, a cursor-only workspace, or no file).
    fn mailbox_read(&self, ws: &str) -> io::Result<Option<Connection>> {
        let Some(c) = self.open_read(ws)? else {
            return Ok(None);
        };
        Ok(db::naming(&self.file(ws), db::mailbox_exists(&c))?.then_some(c))
    }

    /// The rows of the mailbox `ws`, or None when it has none.
    fn rows_of(&self, ws: &str) -> io::Result<Option<Vec<db::Row>>> {
        let Some(c) = self.mailbox_read(ws)? else {
            return Ok(None);
        };
        db::naming(&self.file(ws), db::rows(&c)).map(Some)
    }
}

impl Mailboxes for Store {
    fn path(&self, ws: &str) -> PathBuf {
        self.file(ws)
    }

    /// A damaged file counts as there: the command that reads it then says why.
    fn exists(&self, ws: &str) -> bool {
        match self.open_read(ws) {
            Ok(Some(c)) => db::mailbox_exists(&c).unwrap_or(true),
            Ok(None) => false,
            Err(_) => true,
        }
    }

    fn has_mail(&self, ws: &str) -> bool {
        match self.open_read(ws) {
            Ok(Some(c)) => db::has_rows(&c).unwrap_or(true),
            Ok(None) => false,
            Err(_) => true,
        }
    }

    /// The workspaces with a mailbox, in name order. A damaged file is listed
    /// too, so that what reads it names the damage; the others are unaffected.
    fn workspaces(&self) -> io::Result<Vec<String>> {
        let mut out = Vec::new();
        for ws in self.names()? {
            match self.open_read(&ws) {
                Ok(Some(c)) => {
                    if db::mailbox_exists(&c).unwrap_or(true) {
                        out.push(ws);
                    }
                }
                Ok(None) => {}
                Err(_) => out.push(ws),
            }
        }
        Ok(out)
    }

    fn raw_lines(&self, ws: &str, after: Option<u64>) -> io::Result<Vec<RawLine>> {
        let c = self.mailbox_read(ws)?.ok_or_else(|| no_mailbox(ws))?;
        let after = after.map_or(-1, |a| a as i64);
        let mut st = c
            .prepare_cached("SELECT off, raw FROM mail WHERE nl = 1 AND off > ?1 ORDER BY seq")
            .io()?;
        let lines = st
            .query_map(params![after], |r| {
                Ok(RawLine {
                    seq: r.get::<_, i64>(0)? as u64,
                    raw: r.get::<_, String>(1)?.into_bytes(),
                })
            })
            .and_then(Iterator::collect::<rusqlite::Result<Vec<_>>>)
            .io();
        db::naming(&self.file(ws), lines)
    }

    /// A store file that cannot be read says why (`open_read` names it); a
    /// workspace with no file is usable, and nothing is made.
    fn usable(&self, ws: &str) -> io::Result<()> {
        self.open_read(ws).map(drop)
    }

    fn changed(&self, ws: &str) -> Option<SystemTime> {
        self.open_read(ws)
            .ok()
            .flatten()
            .and_then(|c| db::changed_at(&c).ok().flatten())
    }

    fn stamp(&self, ws: &str) -> Option<Stamp> {
        self.open_read(ws)
            .ok()
            .flatten()
            .and_then(|c| db::stamp_of(&c).ok().flatten())
    }

    fn look(&self, ws: &str) -> io::Result<Option<Scan>> {
        Ok(self.rows_of(ws)?.map(|rows| db::scan_of(&rows)))
    }

    fn bytes(&self, ws: &str) -> io::Result<Vec<u8>> {
        let rows = self.rows_of(ws)?.ok_or_else(|| no_mailbox(ws))?;
        Ok(db::bytes_of(&rows))
    }

    fn unread_index(&self, ws: &str) -> io::Result<Option<Index>> {
        let Some(c) = self.mailbox_read(ws)? else {
            return Ok(None);
        };
        let mut st = c
            .prepare_cached(
                "SELECT off, raw, to_ FROM mail WHERE rec = 1 \
                 AND kind IS NOT 'resolution' AND to_ IS NOT NULL ORDER BY seq",
            )
            .io()?;
        let items = st
            .query_map([], |r| {
                let raw: String = r.get(1)?;
                let id = db::value_of(&raw)
                    .and_then(|v| v.get("id").cloned())
                    .unwrap_or(Value::Null);
                Ok(Item {
                    seq: r.get::<_, i64>(0)? as u64,
                    id,
                    to: r.get(2)?,
                })
            })
            .and_then(Iterator::collect::<rusqlite::Result<Vec<_>>>)
            .io();
        Ok(Some(Index {
            items: db::naming(&self.file(ws), items)?,
            corrupt: None,
        }))
    }

    fn record(&self, ws: &str, seq: u64) -> Option<Value> {
        let c = self.open_read(ws).ok()??;
        let raw: Option<String> = c
            .query_row(
                "SELECT raw FROM mail WHERE off = ?1 AND rec = 1",
                params![seq as i64],
                |r| r.get(0),
            )
            .optional()
            .ok()?;
        raw.and_then(|r| db::value_of(&r))
    }

    fn cursor(
        &self,
        ws: &str,
        recipient: &str,
        reader: Option<&str>,
    ) -> io::Result<Option<Cursor>> {
        self.cursor_named(ws, &cursor_name(recipient, reader))
    }

    fn cursors(&self, ws: &str) -> io::Result<Vec<String>> {
        match self.open_read(ws)? {
            Some(c) => db::naming(&self.file(ws), cursor_names(&c)),
            None => Ok(Vec::new()),
        }
    }

    fn cursor_named(&self, ws: &str, name: &str) -> io::Result<Option<Cursor>> {
        let Some(c) = self.open_read(ws)? else {
            return Ok(None);
        };
        let body = db::naming(&self.file(ws), cursor_body(&c, name))?;
        Ok(body.map(|b| Cursor::parse(&b)))
    }

    fn interrupted(&self, _ws: &str) -> bool {
        false
    }

    fn hold(&self, ws: &str) -> io::Result<Box<dyn Held + '_>> {
        Ok(Box::new(StoreHeld::take(self, ws)?))
    }

    fn hold_as_left(&self, ws: &str) -> io::Result<Box<dyn Held + '_>> {
        self.hold(ws)
    }

    fn follow(&self, ws: &str) -> Box<dyn Follow> {
        Box::new(StoreFollow::begin(Store::at(self.dir()), ws))
    }

    fn early(&self) -> Vec<String> {
        self.take_early()
    }

    /// The folder: every workspace's file is in it, so one inotify watch on the
    /// folder sees every write.
    fn wake_dir(&self, _ws: &str) -> PathBuf {
        self.dir().to_path_buf()
    }
}

/// One workspace's mailbox held for writing, by its own lock
/// ([`Store::lock`]): a hold of one mailbox keeps nobody from another. Each
/// change is a transaction committed before its call returns, so an `Ok` is
/// mail kept and a commit that fails (a full disk) is the caller's error.
pub struct StoreHeld {
    conn: Connection,
    ws: String,
    file: PathBuf,
    _lock: File,
}

impl StoreHeld {
    fn take(store: &Store, ws: &str) -> io::Result<StoreHeld> {
        let lock = store.lock(ws)?;
        let conn = store.open_write(ws)?;
        let file = store.file(ws);
        // Asked first: a hold that only reads writes nothing.
        if !db::naming(&file, db::mailbox_exists(&conn))? {
            db::naming(&file, db::mailbox_create(&conn))?;
        }
        Ok(StoreHeld {
            conn,
            ws: ws.to_string(),
            file,
            _lock: lock,
        })
    }

    /// Runs `f` as one transaction: all of its changes kept, or none.
    fn step<T>(&self, f: impl FnOnce(&Connection) -> io::Result<T>) -> io::Result<T> {
        let done = (|| {
            let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate).io()?;
            let began = Instant::now();
            let v = f(&tx)?;
            db::mark_written(&tx)?;
            tx.commit().io()?;
            db::shown_late(&self.file, began);
            Ok(v)
        })();
        db::naming(&self.file, done)
    }
}

impl Held for StoreHeld {
    fn load(&self) -> io::Result<Scan> {
        let rows = db::naming(&self.file, db::rows(&self.conn))?;
        Ok(db::scan_of(&rows))
    }

    fn append(&self, lines: &str) -> io::Result<()> {
        self.step(|c| {
            // Checked before anything is written: a line that is not a record
            // is refused, as the store has no corrupt line to keep.
            let mut recs = Vec::new();
            for (i, line) in lines.split('\n').enumerate() {
                match parse_line(line.as_bytes()) {
                    Ok(Some(_)) if !db::reads(c, line)? => {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            format!("line {} is not kept: SQLite cannot read it as JSON", i + 1),
                        ))
                    }
                    Ok(Some(_)) => recs.push(1i64),
                    Ok(None) => recs.push(0),
                    Err(why) => {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            format!("line {} is not kept: {why}", i + 1),
                        ))
                    }
                }
            }
            // A last line without its newline gets one first, and the new
            // lines take the positions the file would give them (db::append_lines).
            let items: Vec<(&str, bool, bool)> = lines
                .split('\n')
                .zip(recs)
                .map(|(line, rec)| (line, rec == 1, true))
                .collect();
            db::append_lines(c, &items)?;
            // A kill here is a kill before the commit: the batch is not kept at all.
            crate::switch::kill_at("append-mid");
            db::mark_changed(c, db::end_of(c)?)
        })
    }

    fn rewrite(&self, keep: &[u8]) -> io::Result<()> {
        self.step(|c| {
            // The kept lines are a subsequence of the mailbox's lines (a prune
            // or an ack only drops lines), so they are matched in order and
            // every other line is removed.
            let kept = text_lines(keep)?;
            let mut ptr = 0usize;
            for r in db::rows(c)? {
                if ptr < kept.len() && kept[ptr].0 == r.raw {
                    let want_nl = kept[ptr].1;
                    if r.nl != want_nl {
                        c.execute(
                            "UPDATE mail SET nl = ?2 WHERE seq = ?1",
                            params![r.seq, i64::from(want_nl)],
                        )
                        .io()?;
                    }
                    ptr += 1;
                } else {
                    c.execute("DELETE FROM mail WHERE seq = ?1", [r.seq]).io()?;
                }
            }
            if ptr != kept.len() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    format!(
                        "{}: the rewrite keeps a line the mailbox does not hold",
                        self.ws
                    ),
                ));
            }
            // What was cut moves the positions after it, as the file's would move.
            db::renumber(c)?;
            let len = db::bytes_of(&db::rows(c)?).len() as u64;
            db::mark_changed(c, len)
        })
    }

    fn archive(&self, lines: &[u8]) -> io::Result<()> {
        self.step(|c| {
            let owned: Vec<(String, bool)> = text_lines(lines)?
                .into_iter()
                .map(|(line, nl)| (line.to_string(), nl))
                .collect();
            // As the file does it: a last archive line without its newline gets one first.
            crate::import::insert_archive(c, &owned)
        })
    }

    fn put_cursor(&self, recipient: &str, reader: Option<&str>, mark: &str) -> io::Result<()> {
        let name = cursor_name(recipient, reader);
        self.step(|c| {
            c.execute(
                "INSERT INTO cursor (name, body) VALUES (?1, ?2) \
                 ON CONFLICT (name) DO UPDATE SET body = excluded.body",
                params![name, mark],
            )
            .io()
            .map(drop)
        })
        .map_err(|e| io::Error::new(e.kind(), format!("{}.{name}.cursor: {e}", self.ws)))
    }

    fn finish_interrupted(&self) -> io::Result<()> {
        Ok(())
    }

    fn migrate(&self, map: &Value) -> io::Result<PathBuf> {
        let pairs = migration_pairs(map);
        self.step(|c| {
            // The mailbox: a line whose `to` is a legacy name is re-written, and
            // every line ends in a newline, as a file rewrite leaves it.
            for r in db::rows(c)? {
                let new = if r.rec {
                    migrate_line(&r.raw, &pairs)
                } else {
                    None
                };
                if new.is_some() || !r.nl {
                    c.execute(
                        "UPDATE mail SET raw = COALESCE(?2, raw), nl = 1 WHERE seq = ?1",
                        params![r.seq, new],
                    )
                    .io()?;
                }
            }
            db::renumber(c)?;
            let len = db::bytes_of(&db::rows(c)?).len() as u64;
            db::mark_changed(c, len)?;

            // The cursors: each target folds in the legacy names that point at
            // it, by the same rule as the file migration.
            let names = cursor_names(c)?;
            for (t, rd) in migration_groups(&names, &pairs) {
                let reader = (!rd.is_empty()).then_some(rd.as_str());
                let target_name = cursor_name(&t, reader);
                let target = cursor_body(c, &target_name)?.map(|b| Cursor::parse(&b));
                let srcs: Vec<String> = pairs
                    .iter()
                    .filter(|(_, v)| *v == t)
                    .map(|(k, _)| k.clone())
                    .collect();
                let mut legacy = Vec::with_capacity(srcs.len());
                for n in &srcs {
                    let body = cursor_body(c, &cursor_name(n, reader))?;
                    legacy.push((n.as_str(), body.map(|b| Cursor::parse(&b))));
                }
                let mailbox = || -> io::Result<Vec<u8>> { Ok(db::bytes_of(&db::rows(c)?)) };
                if let Some(out) = fold_cursor(&mut || mailbox(), &pairs, &t, target, &legacy)? {
                    c.execute(
                        "INSERT INTO cursor (name, body) VALUES (?1, ?2) \
                         ON CONFLICT (name) DO UPDATE SET body = excluded.body",
                        params![target_name, out.render()],
                    )
                    .io()?;
                }
                for n in &srcs {
                    c.execute(
                        "DELETE FROM cursor WHERE name = ?1",
                        params![cursor_name(n, reader)],
                    )
                    .io()?;
                }
            }
            Ok(())
        })?;
        Ok(self.file.clone())
    }
}

/// A mailbox followed in the store alone: the same follow as the mixed one (see
/// [`cel_format::follow`]), for a program that keeps its mail in the store.
pub struct StoreFollow {
    store: Store,
    ws: String,
    track: Track,
    arch: Option<String>,
    /// Set when the store could not be read when the follow began.
    unknown: bool,
    lost_flag: bool,
}

impl StoreFollow {
    fn begin(store: Store, ws: &str) -> StoreFollow {
        let mut f = StoreFollow {
            store,
            ws: ws.to_string(),
            track: Track::default(),
            arch: None,
            unknown: false,
            lost_flag: false,
        };
        if f.init().is_err() {
            f.unknown = true;
        }
        f
    }

    /// Begins at the end of the mail as it is now: every id in it is old.
    fn init(&mut self) -> io::Result<()> {
        let Some(c) = self.store.open_read(&self.ws)? else {
            self.track.begin(&[], &[]);
            return Ok(());
        };
        self.track
            .begin(&db::store_all(&c)?, &db::store_archive_all(&c)?);
        self.arch = Some(db::archive_mark(&c)?);
        Ok(())
    }

    fn look(&mut self) -> io::Result<Vec<Vec<u8>>> {
        if self.unknown {
            self.init()?;
            self.unknown = false;
            self.lost_flag = true;
            return Ok(Vec::new());
        }
        let Some(c) = self.store.open_read(&self.ws)? else {
            return Ok(Vec::new());
        };
        let t = self
            .track
            .take(|p| db::store_after(&c, p), || db::store_all(&c))?;
        let arch = db::archive_mark(&c)?;
        let archived = if t.resynced || self.arch.as_deref() != Some(arch.as_str()) {
            self.track.fresh(db::store_archive(&c)?)
        } else {
            Vec::new()
        };
        let merged = cel_format::follow::merge(archived, t.lines);
        self.track.place = Some(t.place);
        self.track.note(&merged);
        self.arch = Some(arch);
        Ok(merged.into_iter().map(|l| l.raw).collect())
    }
}

impl Follow for StoreFollow {
    fn announced(&mut self, raws: &[Vec<u8>]) {
        self.track.announce(raws);
    }

    fn knows(&self, raw: &[u8]) -> bool {
        self.track.knows(raw)
    }

    fn new_lines(&mut self) -> Vec<Vec<u8>> {
        // A read that fails is asked again on the next look.
        self.look().unwrap_or_default()
    }

    fn lost(&mut self) -> bool {
        std::mem::take(&mut self.lost_flag)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_lines_tell_a_last_line_without_its_newline() {
        assert_eq!(
            text_lines(b"a\nb").unwrap(),
            vec![("a", true), ("b", false)]
        );
        assert_eq!(text_lines(b"a\n").unwrap(), vec![("a", true)]);
        assert_eq!(text_lines(b"\n").unwrap(), vec![("", true)]);
        assert!(text_lines(b"").unwrap().is_empty());
        assert!(text_lines(&[0xff, b'\n']).is_err());
    }

    #[test]
    fn a_commit_that_fails_is_the_callers_error_and_keeps_nothing() {
        let d = std::env::temp_dir().join(format!("cel-store-commit-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        let s = Store::at(&d);
        // A deferred constraint is checked at COMMIT: the insert succeeds and
        // the commit fails, as it does when the disk fills up.
        s.open_write("w")
            .unwrap()
            .execute_batch(
                "CREATE TABLE p (id INTEGER PRIMARY KEY); \
                 CREATE TABLE q (p INTEGER REFERENCES p (id) DEFERRABLE INITIALLY DEFERRED); \
                 CREATE TRIGGER t AFTER INSERT ON mail WHEN new.raw = '{\"id\":\"bad\"}' \
                 BEGIN INSERT INTO q VALUES (1); END;",
            )
            .unwrap();
        let h = StoreHeld::take(&s, "w").unwrap();
        h.conn.execute_batch("PRAGMA foreign_keys = ON").unwrap();
        assert!(h.append(r#"{"id":"bad"}"#).is_err());
        h.append(r#"{"id":"good"}"#).unwrap();
        drop(h);
        assert_eq!(s.bytes("w").unwrap(), b"{\"id\":\"good\"}\n");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn cursor_names_follow_the_file_names() {
        assert_eq!(cursor_name("a", None), "a");
        assert_eq!(cursor_name("a", Some("")), "a");
        assert_eq!(cursor_name("a", Some("b")), "a.b");
        // the file name of reader == recipient is kept as its own name
        assert_eq!(cursor_name("a", Some("a")), "a.a");
    }
}
