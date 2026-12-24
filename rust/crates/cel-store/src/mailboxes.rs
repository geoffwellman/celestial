//! [`Mailboxes`], [`Held`] and [`Follow`] for [`Store`]: the meanings the
//! file implementation gives (docs/mailbox-contract.md), on SQLite.
//!
//! Where a file has no store equivalent, the store says so: a store has no
//! torn line (a row is whole or absent), no migrate journal and no unread
//! index file, so `interrupted` is always false, `finish_interrupted` does
//! nothing, and `unread_index` is read from the rows. A corrupt line cannot
//! be written to the store at all: `append` refuses it, and import refuses
//! the mailbox that holds one.

use crate::db::{self, IoExt, Store};
use cel_format::cursor::Cursor;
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
use std::time::SystemTime;

/// A cursor's name: `<recipient>`, or `<recipient>.<reader>`, as its file
/// is named between the mailbox and `.cursor`.
pub(crate) fn cursor_name(recipient: &str, reader: Option<&str>) -> String {
    match reader {
        Some(r) if !r.is_empty() => format!("{recipient}.{r}"),
        _ => recipient.to_string(),
    }
}

fn cursor_names(c: &Connection, ws: &str) -> io::Result<Vec<String>> {
    let mut names = (|| -> rusqlite::Result<Vec<String>> {
        let mut st = c.prepare("SELECT name FROM cursor WHERE ws = ?1")?;
        let names = st
            .query_map([ws], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<String>>>();
        names
    })()
    .io()?;
    names.sort_by_key(|n| format!("{ws}.{n}.cursor"));
    Ok(names)
}

pub(crate) fn cursor_body(c: &Connection, ws: &str, name: &str) -> io::Result<Option<String>> {
    c.query_row(
        "SELECT body FROM cursor WHERE ws = ?1 AND name = ?2",
        params![ws, name],
        |r| r.get(0),
    )
    .optional()
    .io()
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

impl Mailboxes for Store {
    fn path(&self, _ws: &str) -> PathBuf {
        self.file()
    }

    fn exists(&self, ws: &str) -> bool {
        self.connect()
            .and_then(|c| db::mailbox_exists(&c, ws))
            .unwrap_or(false)
    }

    fn has_mail(&self, ws: &str) -> bool {
        self.connect()
            .and_then(|c| db::has_rows(&c, ws))
            .unwrap_or(false)
    }

    fn workspaces(&self) -> io::Result<Vec<String>> {
        let c = self.connect()?;
        let keys = (|| -> rusqlite::Result<Vec<String>> {
            let mut st = c.prepare("SELECT key FROM meta WHERE substr(key, 1, 8) = 'mailbox:'")?;
            let keys = st
                .query_map([], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<String>>>();
            keys
        })()
        .io()?;
        let mut names: Vec<String> = keys
            .iter()
            .filter_map(|k| k.strip_prefix("mailbox:").map(str::to_string))
            .collect();
        names.sort();
        Ok(names)
    }

    fn raw_lines(&self, ws: &str, after: Option<u64>) -> io::Result<Vec<RawLine>> {
        let c = self.connect()?;
        let after = after.map_or(-1, |a| a as i64);
        let mut st = c
            .prepare_cached(
                "SELECT seq, raw FROM mail WHERE ws = ?1 AND nl = 1 AND seq > ?2 ORDER BY seq",
            )
            .io()?;
        let lines = st
            .query_map(params![ws, after], |r| {
                Ok(RawLine {
                    seq: r.get::<_, i64>(0)? as u64,
                    raw: r.get::<_, String>(1)?.into_bytes(),
                })
            })
            .io()?
            .collect::<rusqlite::Result<Vec<_>>>()
            .io()?;
        Ok(lines)
    }

    fn create(&self, ws: &str) -> io::Result<()> {
        db::mailbox_create(&self.connect()?, ws)
    }

    fn changed(&self, ws: &str) -> Option<SystemTime> {
        self.connect()
            .and_then(|c| db::changed_at(&c, ws))
            .ok()
            .flatten()
    }

    fn stamp(&self, ws: &str) -> Option<Stamp> {
        self.connect()
            .and_then(|c| db::stamp_of(&c, ws))
            .ok()
            .flatten()
    }

    fn look(&self, ws: &str) -> io::Result<Option<Scan>> {
        let c = self.connect()?;
        if !db::mailbox_exists(&c, ws)? {
            return Ok(None);
        }
        Ok(Some(db::scan_of(&db::rows(&c, ws)?)))
    }

    fn bytes(&self, ws: &str) -> io::Result<Vec<u8>> {
        let c = self.connect()?;
        if !db::mailbox_exists(&c, ws)? {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                format!("{ws}: there is no mailbox"),
            ));
        }
        Ok(db::bytes_of(&db::rows(&c, ws)?))
    }

    fn unread_index(&self, ws: &str) -> io::Result<Option<Index>> {
        let c = self.connect()?;
        if !db::mailbox_exists(&c, ws)? {
            return Ok(None);
        }
        let mut st = c
            .prepare_cached(
                "SELECT seq, raw, to_ FROM mail WHERE ws = ?1 AND rec = 1 \
                 AND kind IS NOT 'resolution' AND to_ IS NOT NULL ORDER BY seq",
            )
            .io()?;
        let items = st
            .query_map([ws], |r| {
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
            .io()?
            .collect::<rusqlite::Result<Vec<_>>>()
            .io()?;
        Ok(Some(Index {
            items,
            corrupt: None,
        }))
    }

    fn record(&self, ws: &str, seq: u64) -> Option<Value> {
        let c = self.connect().ok()?;
        let raw: Option<String> = c
            .query_row(
                "SELECT raw FROM mail WHERE ws = ?1 AND seq = ?2 AND rec = 1",
                params![ws, seq as i64],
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

    fn cursors(&self, ws: &str) -> Vec<String> {
        self.connect()
            .and_then(|c| cursor_names(&c, ws))
            .unwrap_or_default()
    }

    fn cursor_named(&self, ws: &str, name: &str) -> io::Result<Option<Cursor>> {
        let c = self.connect()?;
        Ok(cursor_body(&c, ws, name)?.map(|b| Cursor::parse(&b)))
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
        let last = self
            .connect()
            .and_then(|c| {
                c.query_row(
                    "SELECT COALESCE(MAX(seq), 0) FROM mail WHERE ws = ?1",
                    [ws],
                    |r| r.get::<_, i64>(0),
                )
                .io()
            })
            .unwrap_or(0);
        Box::new(StoreFollow {
            store: self.clone(),
            ws: ws.to_string(),
            last,
        })
    }

    fn wake_dir(&self, _ws: &str) -> PathBuf {
        self.dir().to_path_buf()
    }
}

/// One mailbox held for writing, by a lock of its own ([`Store::lock`]): a
/// hold of one mailbox keeps nobody from another. Each change is a
/// transaction committed before its call returns, so an `Ok` is mail kept
/// and a commit that fails (a full disk) is the caller's error.
pub struct StoreHeld {
    conn: Connection,
    ws: String,
    file: PathBuf,
    _lock: File,
}

impl StoreHeld {
    fn take(store: &Store, ws: &str) -> io::Result<StoreHeld> {
        let lock = store.lock(ws)?;
        let conn = store.connect()?;
        // Asked first: a hold that only reads writes nothing.
        if !db::mailbox_exists(&conn, ws)? {
            db::mailbox_create(&conn, ws)?;
        }
        Ok(StoreHeld {
            conn,
            ws: ws.to_string(),
            file: store.file(),
            _lock: lock,
        })
    }

    /// Runs `f` as one transaction: all of its changes kept, or none.
    fn step<T>(&self, f: impl FnOnce(&Connection) -> io::Result<T>) -> io::Result<T> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate).io()?;
        let v = f(&tx)?;
        db::mark_written(&tx, &self.ws)?;
        tx.commit().io()?;
        Ok(v)
    }
}

impl Held for StoreHeld {
    fn load(&self) -> io::Result<Scan> {
        Ok(db::scan_of(&db::rows(&self.conn, &self.ws)?))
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
            let mut added = 0u64;
            // A last line without its newline gets one first: the file would
            // have joined the new line to it.
            let last: Option<(i64, bool)> = c
                .query_row(
                    "SELECT seq, nl FROM mail WHERE ws = ?1 ORDER BY seq DESC LIMIT 1",
                    [&self.ws],
                    |r| Ok((r.get(0)?, r.get::<_, i64>(1)? == 1)),
                )
                .optional()
                .io()?;
            if let Some((seq, false)) = last {
                c.execute("UPDATE mail SET nl = 1 WHERE seq = ?1", [seq])
                    .io()?;
                added += 1;
            }
            let mut ins = c
                .prepare_cached("INSERT INTO mail (ws, raw, rec, nl) VALUES (?1, ?2, ?3, 1)")
                .io()?;
            for (line, rec) in lines.split('\n').zip(recs) {
                ins.execute(params![self.ws, line, rec]).io()?;
                added += line.len() as u64 + 1;
            }
            let len = db::len_of(c, &self.ws)? + added;
            db::mark_changed(c, &self.ws, len)
        })
    }

    fn rewrite(&self, keep: &[u8]) -> io::Result<()> {
        self.step(|c| {
            // The kept lines are a subsequence of the mailbox's lines (a prune
            // or an ack only drops lines), so they are matched in order and
            // every other line is removed.
            let kept = text_lines(keep)?;
            let mut ptr = 0usize;
            for r in db::rows(c, &self.ws)? {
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
            let len = db::bytes_of(&db::rows(c, &self.ws)?).len() as u64;
            db::mark_changed(c, &self.ws, len)
        })
    }

    fn archive(&self, lines: &[u8]) -> io::Result<()> {
        self.step(|c| {
            for (line, nl) in text_lines(lines)? {
                c.execute(
                    "INSERT INTO mail_archive (ws, raw, nl) VALUES (?1, ?2, ?3)",
                    params![self.ws, line, i64::from(nl)],
                )
                .io()?;
            }
            Ok(())
        })
    }

    fn put_cursor(&self, recipient: &str, reader: Option<&str>, mark: &str) -> io::Result<()> {
        let name = cursor_name(recipient, reader);
        self.step(|c| {
            c.execute(
                "INSERT INTO cursor (ws, name, body) VALUES (?1, ?2, ?3) \
                 ON CONFLICT (ws, name) DO UPDATE SET body = excluded.body",
                params![self.ws, name, mark],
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
            for r in db::rows(c, &self.ws)? {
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
            let len = db::bytes_of(&db::rows(c, &self.ws)?).len() as u64;
            db::mark_changed(c, &self.ws, len)?;

            // The cursors: each target folds in the legacy names that point at
            // it, by the same rule as the file migration.
            let names = cursor_names(c, &self.ws)?;
            for (t, rd) in migration_groups(&names, &pairs) {
                let reader = (!rd.is_empty()).then_some(rd.as_str());
                let target_name = cursor_name(&t, reader);
                let target = cursor_body(c, &self.ws, &target_name)?.map(|b| Cursor::parse(&b));
                let srcs: Vec<String> = pairs
                    .iter()
                    .filter(|(_, v)| *v == t)
                    .map(|(k, _)| k.clone())
                    .collect();
                let mut legacy = Vec::with_capacity(srcs.len());
                for n in &srcs {
                    let body = cursor_body(c, &self.ws, &cursor_name(n, reader))?;
                    legacy.push((n.as_str(), body.map(|b| Cursor::parse(&b))));
                }
                let mailbox =
                    || -> io::Result<Vec<u8>> { Ok(db::bytes_of(&db::rows(c, &self.ws)?)) };
                if let Some(out) = fold_cursor(&mut || mailbox(), &pairs, &t, target, &legacy)? {
                    c.execute(
                        "INSERT INTO cursor (ws, name, body) VALUES (?1, ?2, ?3) \
                         ON CONFLICT (ws, name) DO UPDATE SET body = excluded.body",
                        params![self.ws, target_name, out.render()],
                    )
                    .io()?;
                }
                for n in &srcs {
                    c.execute(
                        "DELETE FROM cursor WHERE ws = ?1 AND name = ?2",
                        params![self.ws, cursor_name(n, reader)],
                    )
                    .io()?;
                }
            }
            Ok(())
        })?;
        Ok(self.file.clone())
    }
}

/// A mailbox followed from where it ended when the follow began: the rows
/// appended since, as whole lines.
pub struct StoreFollow {
    store: Store,
    ws: String,
    last: i64,
}

impl Follow for StoreFollow {
    fn new_lines(&mut self) -> Vec<Vec<u8>> {
        let Ok(c) = self.store.connect() else {
            return Vec::new();
        };
        let rows = (|| -> rusqlite::Result<Vec<(i64, String)>> {
            let mut st = c.prepare_cached(
                "SELECT seq, raw FROM mail WHERE ws = ?1 AND seq > ?2 AND nl = 1 ORDER BY seq",
            )?;
            let rows = st
                .query_map(params![self.ws, self.last], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect::<rusqlite::Result<Vec<(i64, String)>>>();
            rows
        })();
        let Ok(rows) = rows else {
            return Vec::new();
        };
        if let Some((seq, _)) = rows.last() {
            self.last = *seq;
        }
        rows.into_iter().map(|(_, raw)| raw.into_bytes()).collect()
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
        s.connect()
            .unwrap()
            .execute_batch(
                "CREATE TABLE p (id INTEGER PRIMARY KEY); \
                 CREATE TABLE q (p INTEGER REFERENCES p (id) DEFERRABLE INITIALLY DEFERRED); \
                 CREATE TRIGGER t AFTER INSERT ON mail WHEN new.id = 'bad' \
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
