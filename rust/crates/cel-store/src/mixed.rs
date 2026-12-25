//! The mailboxes of one inbox folder, each workspace kept where
//! [`crate::holder::holder`] says: the store where it is in charge, the files
//! otherwise. A program's `main` passes [`open`] to `cel_format::mailboxes::keep`.
//!
//! A writer takes the lock its holder writes under, then asks again: a switch
//! and a bring-back hold the same locks, so the answer cannot change while the
//! writer holds one. A writer that finds the answer moved lets go and tries again.

use crate::db::Store;
use crate::holder::{holder, Holder};
use cel_format::mailboxes::{Files, Follow, Held, Mailboxes, RawLine, Stamp};
use std::collections::BTreeSet;
use std::io;
use std::os::unix::fs::PermissionsExt;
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

/// A follow of a workspace that cannot be read yet. It announces nothing, and
/// nothing of the mail before the moment it can be read. Once it can be read,
/// it follows from the end of the mail then, as a follow begun there would:
/// the old mail is never announced, and the mail after that is.
struct Deferred {
    dir: PathBuf,
    ws: String,
    follow: Option<Box<dyn Follow>>,
}

impl Follow for Deferred {
    fn new_lines(&mut self) -> Vec<Vec<u8>> {
        if let Some(f) = self.follow.as_mut() {
            return f.new_lines();
        }
        let Ok(who) = holder(&self.dir, &self.ws) else {
            return Vec::new();
        };
        self.follow = Some(match who {
            Holder::Store => Store::at(&self.dir).follow(&self.ws),
            Holder::Files => Files::open(&self.dir).follow(&self.ws),
        });
        Vec::new()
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
    for file in crate::switch::sealable_files(dir, ws)? {
        let Ok(m) = std::fs::metadata(&file) else {
            continue;
        };
        if m.permissions().mode() & 0o200 != 0 {
            continue;
        }
        let mode = crate::switch::recorded_mode(dir, ws, &file)?;
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(mode))?;
        changed = true;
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
        match holder(&self.dir, ws) {
            Ok(Holder::Store) => self.store.follow(ws),
            Ok(Holder::Files) => self.files.follow(ws),
            Err(_) => Box::new(Deferred {
                dir: self.dir.clone(),
                ws: ws.to_string(),
                follow: None,
            }),
        }
    }

    fn wake_dir(&self, _ws: &str) -> PathBuf {
        self.dir.clone()
    }
}
