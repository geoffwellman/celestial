//! The mailboxes of one inbox folder, each workspace kept where
//! [`crate::holder::holder`] says: the store where it is in charge, the files
//! otherwise. A program's `main` passes [`open`] to `cel_format::mailboxes::keep`.
//!
//! A writer takes the lock its holder writes under, then asks again: a switch
//! and a bring-back hold the same locks, so the answer cannot change while the
//! writer holds one. A writer that finds the answer moved lets go and tries again.

use crate::db::{self, Store};
use crate::holder::{holder, Holder};
use cel_format::mailboxes::{Files, Follow, Held, Mailboxes, RawLine, Stamp};
use rusqlite::Connection;
use std::collections::BTreeSet;
use std::fs::File;
use std::io;
use std::os::unix::fs::{FileExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

/// How many times a writer asks again when the answer moves while it opens.
const HOLD_TRIES: usize = 16;

/// The mailboxes of one inbox folder, each workspace answered by [`holder`].
pub struct Mixed {
    dir: PathBuf,
    files: Box<dyn Mailboxes>,
    store: Store,
}

/// The opener a program's `main` gives `cel_format::mailboxes::keep` when its
/// mail is kept in the store as well as in the files.
pub fn open(dir: &Path) -> Box<dyn Mailboxes> {
    Box::new(Mixed {
        dir: dir.to_path_buf(),
        files: Files::open(dir),
        store: Store::at(dir),
    })
}

/// What a look reads the state of: the mailbox file, the store's file and its
/// log, each as (inode, size, mode, mtime, ctime), or None when absent. A look
/// asks who holds the mail, and reads, only when one of them changed: a switch
/// seals the mailbox, a back writes the store's log, a line grows the mailbox.
type Mark = (u64, u64, u32, i64, i64, i64, i64);

#[derive(Clone, Copy, PartialEq, Eq)]
struct Marks([Option<Mark>; 3]);

fn mark(p: &Path) -> Option<Mark> {
    let m = std::fs::metadata(p).ok()?;
    Some((
        m.ino(),
        m.len(),
        m.mode() & 0o7777,
        m.mtime(),
        m.mtime_nsec(),
        m.ctime(),
        m.ctime_nsec(),
    ))
}

impl Marks {
    fn of(dir: &Path, ws: &str) -> Marks {
        let db = Store::at(dir).file(ws);
        let wal = PathBuf::from(format!("{}-wal", db.display()));
        Marks([
            mark(&dir.join(format!("{ws}.jsonl"))),
            mark(&db),
            mark(&wal),
        ])
    }
}

/// Where a follow stands, in the terms of the holder that keeps the mail: a
/// byte offset in the mailbox file, or the sequence number of the last row it
/// announced. The store keeps each row's offset, so the two name one place, and
/// a switch or a back turns one into the other.
#[derive(Clone, Copy)]
enum At {
    /// The mail could not be read when the follow began. It starts where the
    /// mail ends once it can be read, as a follow begun there would.
    Unread,
    /// `pos` is the offset of the first line not yet announced; `ino` is the
    /// mailbox file it was read from.
    Files {
        pos: u64,
        ino: Option<u64>,
    },
    Store {
        seq: i64,
    },
}

/// Where a follow begun now stands, in `who`'s terms: at the end of the mail.
fn here(dir: &Path, ws: &str, who: Holder) -> io::Result<At> {
    Ok(match who {
        Holder::Files => match std::fs::metadata(dir.join(format!("{ws}.jsonl"))) {
            Ok(m) => At::Files {
                pos: m.len(),
                ino: Some(m.ino()),
            },
            Err(e) if e.kind() == io::ErrorKind::NotFound => At::Files { pos: 0, ino: None },
            Err(e) => return Err(e),
        },
        Holder::Store => match Store::at(dir).open_read(ws)? {
            Some(c) => At::Store {
                seq: db::last_seq(&c)?,
            },
            None => At::Unread,
        },
    })
}

/// A follow of one workspace, kept wherever its mail is kept. A look asks the
/// holder, and reads what it keeps, only when [`Marks`] changed since the last
/// look. A change of holder carries the place over, so a line is announced
/// once, whichever holder kept it: the switch and the back never re-announce
/// the mail already seen, and never skip the mail that arrives after them.
struct MixedFollow {
    dir: PathBuf,
    ws: String,
    at: At,
    /// The holder the last look found (None: the workspace cannot be read), and
    /// the marks it found it at.
    seen: Option<(Option<Holder>, Marks)>,
}

impl MixedFollow {
    fn begin(dir: &Path, ws: &str) -> MixedFollow {
        let at = holder(dir, ws)
            .and_then(|who| here(dir, ws, who))
            .unwrap_or(At::Unread);
        MixedFollow {
            dir: dir.to_path_buf(),
            ws: ws.to_string(),
            at,
            seen: None,
        }
    }

    /// Carries the place over to `who`'s terms, when the holder changed.
    fn settle(&mut self, who: Holder) -> io::Result<()> {
        match (self.at, who) {
            (At::Files { pos, .. }, Holder::Store) => {
                let seq = match Store::at(&self.dir).open_read(&self.ws)? {
                    Some(c) => db::seq_before(&c, pos)?,
                    None => 0,
                };
                self.at = At::Store { seq };
            }
            (At::Store { seq }, Holder::Files) => {
                let file = std::fs::metadata(self.dir.join(format!("{}.jsonl", self.ws))).ok();
                let pos = match Store::at(&self.dir).open_read(&self.ws)? {
                    Some(c) => db::end_through(&c, seq)?,
                    // The store is gone and the file was made writable by hand, as
                    // the refusal says: nothing tells the place any more, so the
                    // follow goes on from the end, never through the old mail again.
                    None => file.as_ref().map_or(0, |m| m.len()),
                };
                self.at = At::Files {
                    pos,
                    ino: file.map(|m| m.ino()),
                };
            }
            _ => {}
        }
        Ok(())
    }

    /// The store's rows after the follow's place, up to the first that no
    /// newline ends (only the last row can lack one).
    fn read_store(&mut self, c: &Connection) -> io::Result<Vec<Vec<u8>>> {
        let At::Store { seq } = self.at else {
            return Ok(Vec::new());
        };
        let mut out = Vec::new();
        let mut last = seq;
        for (s, raw, nl) in db::rows_after(c, seq)? {
            if !nl {
                break;
            }
            out.push(raw.into_bytes());
            last = s;
        }
        self.at = At::Store { seq: last };
        Ok(out)
    }

    /// The whole lines the mailbox file has past the follow's place. Taken only
    /// if the marks did not change while it was read: a bring-back sizes a file
    /// before it writes it, and sized bytes are not mail. If they did change,
    /// nothing is taken and the next look asks again.
    fn read_files(&mut self, now: Marks) -> io::Result<Vec<Vec<u8>>> {
        let At::Files { pos, ino } = self.at else {
            return Ok(Vec::new());
        };
        let f = match File::open(self.dir.join(format!("{}.jsonl", self.ws))) {
            Ok(f) => f,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(e),
        };
        let m = f.metadata()?;
        // A mailbox made anew under the name is read from its start (tail -F); one
        // shrunk below the place from its new end.
        let from = if ino == Some(m.ino()) {
            pos.min(m.len())
        } else {
            0
        };
        let mut buf = vec![0u8; (m.len() - from) as usize];
        f.read_exact_at(&mut buf, from)?;
        if Marks::of(&self.dir, &self.ws) != now {
            self.seen = None;
            return Ok(Vec::new());
        }
        let mut lines = Vec::new();
        let mut start = 0;
        while let Some(i) = buf[start..].iter().position(|&b| b == b'\n') {
            lines.push(buf[start..start + i].to_vec());
            start += i + 1;
        }
        self.at = At::Files {
            pos: from + start as u64,
            ino: Some(m.ino()),
        };
        Ok(lines)
    }
}

impl Follow for MixedFollow {
    fn new_lines(&mut self) -> Vec<Vec<u8>> {
        let now = Marks::of(&self.dir, &self.ws);
        if self.seen.is_some_and(|(_, m)| m == now) {
            return Vec::new();
        }
        // A store seen in charge is asked on the connection that reads its rows,
        // so a change costs one open of the store, not two.
        let in_store = match (self.seen, self.at) {
            (Some((Some(Holder::Store), _)), At::Store { .. }) => Store::at(&self.dir)
                .open_read(&self.ws)
                .ok()
                .flatten()
                .filter(|c| db::in_charge(c).unwrap_or(false)),
            _ => None,
        };
        let lines = match in_store {
            Some(c) => {
                self.seen = Some((Some(Holder::Store), now));
                self.read_store(&c)
            }
            None => {
                let who = holder(&self.dir, &self.ws).ok();
                self.seen = Some((who, now));
                match who {
                    None => Ok(Vec::new()),
                    Some(who) if matches!(self.at, At::Unread) => {
                        // Readable now: the follow begins at the end of the mail.
                        if let Ok(at) = here(&self.dir, &self.ws, who) {
                            self.at = at;
                        }
                        Ok(Vec::new())
                    }
                    Some(who) => self.settle(who).and_then(|()| match who {
                        Holder::Store => match Store::at(&self.dir).open_read(&self.ws)? {
                            Some(c) => self.read_store(&c),
                            None => Ok(Vec::new()),
                        },
                        Holder::Files => self.read_files(now),
                    }),
                }
            }
        };
        match lines {
            Ok(lines) => lines,
            // Asked again on the next look, whatever changed or not.
            Err(_) => {
                self.seen = None;
                Vec::new()
            }
        }
    }
}

/// Puts back the modes an unfinished switch sealed, when the files are in
/// charge. Taken under the mailbox's lock, so no switch is running with it.
/// Says whether it changed a mode.
pub(crate) fn unseal_if_files(dir: &Path, ws: &str) -> io::Result<bool> {
    let mail = dir.join(format!("{ws}.jsonl"));
    let lock = match std::fs::File::open(&mail) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e),
    };
    cel_format::lock::lock(&lock)?;
    if holder(dir, ws)? != Holder::Files {
        return Ok(false);
    }
    let mut changed = false;
    // The mailbox last: while it is sealed the workspace still reads as sealed,
    // so an unseal a kill stopped is finished by the next hold. Unsealed first,
    // the cursors would stay sealed, and no hold would ask again.
    let mut files = crate::switch::sealable_files(dir, ws)?;
    files.sort_by_key(|p| *p == mail);
    for file in files {
        let Ok(m) = std::fs::metadata(&file) else {
            continue;
        };
        if m.permissions().mode() & 0o200 != 0 {
            continue;
        }
        let mode = crate::switch::recorded_mode(dir, ws, &file)?;
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(mode))?;
        crate::durable::changed(&file);
        changed = true;
        crate::switch::kill_at("unseal-step");
    }
    Ok(changed)
}

impl Mixed {
    /// Opens `ws` for writing wherever it is kept, under the lock its holder
    /// writes under.
    fn hold_with(&self, ws: &str, left: bool) -> io::Result<Box<dyn Held + '_>> {
        for _ in 0..HOLD_TRIES {
            match holder(&self.dir, ws)? {
                Holder::Store => {
                    let h = self.store.hold(ws)?;
                    if holder(&self.dir, ws)? == Holder::Store {
                        return Ok(h);
                    }
                }
                Holder::Files => {
                    let h = if left {
                        self.files.hold_as_left(ws)
                    } else {
                        self.files.hold(ws)
                    };
                    match h {
                        Ok(h) => {
                            if holder(&self.dir, ws)? == Holder::Files {
                                return Ok(h);
                            }
                        }
                        // A sealed file: an unfinished switch left it so. Put its
                        // modes back, then ask again; anything else is the error.
                        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
                            if !unseal_if_files(&self.dir, ws)? {
                                return Err(e);
                            }
                        }
                        Err(e) => return Err(e),
                    }
                }
            }
        }
        Err(io::Error::other(format!(
            "{ws}: its mail changed hands while it was being opened - nothing was written; try again"
        )))
    }
}

impl Mailboxes for Mixed {
    fn path(&self, ws: &str) -> PathBuf {
        match holder(&self.dir, ws) {
            Ok(Holder::Store) => self.store.file(ws),
            _ => self.files.path(ws),
        }
    }

    fn exists(&self, ws: &str) -> bool {
        match holder(&self.dir, ws) {
            Ok(Holder::Store) => self.store.exists(ws),
            Ok(Holder::Files) => self.files.exists(ws),
            // A refused workspace counts as there, so the command that reads it
            // is made to say why.
            Err(_) => true,
        }
    }

    fn has_mail(&self, ws: &str) -> bool {
        match holder(&self.dir, ws) {
            Ok(Holder::Store) => self.store.has_mail(ws),
            Ok(Holder::Files) => self.files.has_mail(ws),
            Err(_) => true,
        }
    }

    fn workspaces(&self) -> io::Result<Vec<String>> {
        let mut names: BTreeSet<String> = BTreeSet::new();
        names.extend(self.files.workspaces()?);
        names.extend(self.store.workspaces()?);
        Ok(names.into_iter().collect())
    }

    fn raw_lines(&self, ws: &str, after: Option<u64>) -> io::Result<Vec<RawLine>> {
        match holder(&self.dir, ws)? {
            Holder::Store => self.store.raw_lines(ws, after),
            Holder::Files => self.files.raw_lines(ws, after),
        }
    }

    fn usable(&self, ws: &str) -> io::Result<()> {
        holder(&self.dir, ws).map(drop)
    }

    fn changed(&self, ws: &str) -> Option<SystemTime> {
        match holder(&self.dir, ws).ok()? {
            Holder::Store => self.store.changed(ws),
            Holder::Files => self.files.changed(ws),
        }
    }

    fn stamp(&self, ws: &str) -> Option<Stamp> {
        match holder(&self.dir, ws).ok()? {
            Holder::Store => self.store.stamp(ws),
            Holder::Files => self.files.stamp(ws),
        }
    }

    fn look(&self, ws: &str) -> io::Result<Option<cel_format::mailbox::Scan>> {
        match holder(&self.dir, ws)? {
            Holder::Store => self.store.look(ws),
            Holder::Files => self.files.look(ws),
        }
    }

    fn bytes(&self, ws: &str) -> io::Result<Vec<u8>> {
        match holder(&self.dir, ws)? {
            Holder::Store => self.store.bytes(ws),
            Holder::Files => self.files.bytes(ws),
        }
    }

    fn unread_index(&self, ws: &str) -> io::Result<Option<cel_format::index::Index>> {
        match holder(&self.dir, ws)? {
            Holder::Store => self.store.unread_index(ws),
            Holder::Files => self.files.unread_index(ws),
        }
    }

    fn record(&self, ws: &str, seq: u64) -> Option<cel_format::json::Value> {
        match holder(&self.dir, ws).ok()? {
            Holder::Store => self.store.record(ws, seq),
            Holder::Files => self.files.record(ws, seq),
        }
    }

    fn cursor(
        &self,
        ws: &str,
        recipient: &str,
        reader: Option<&str>,
    ) -> io::Result<Option<cel_format::cursor::Cursor>> {
        match holder(&self.dir, ws)? {
            Holder::Store => self.store.cursor(ws, recipient, reader),
            Holder::Files => self.files.cursor(ws, recipient, reader),
        }
    }

    fn cursors(&self, ws: &str) -> io::Result<Vec<String>> {
        match holder(&self.dir, ws)? {
            Holder::Store => self.store.cursors(ws),
            Holder::Files => self.files.cursors(ws),
        }
    }

    fn cursor_named(&self, ws: &str, name: &str) -> io::Result<Option<cel_format::cursor::Cursor>> {
        match holder(&self.dir, ws)? {
            Holder::Store => self.store.cursor_named(ws, name),
            Holder::Files => self.files.cursor_named(ws, name),
        }
    }

    fn interrupted(&self, ws: &str) -> bool {
        match holder(&self.dir, ws) {
            Ok(Holder::Files) => self.files.interrupted(ws),
            _ => false,
        }
    }

    fn hold(&self, ws: &str) -> io::Result<Box<dyn Held + '_>> {
        self.hold_with(ws, false)
    }

    fn hold_as_left(&self, ws: &str) -> io::Result<Box<dyn Held + '_>> {
        self.hold_with(ws, true)
    }

    fn follow(&self, ws: &str) -> Box<dyn Follow> {
        Box::new(MixedFollow::begin(&self.dir, ws))
    }

    fn wake_dir(&self, _ws: &str) -> PathBuf {
        self.dir.clone()
    }
}
