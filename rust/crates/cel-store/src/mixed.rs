//! The mailboxes of one inbox folder, each workspace kept where
//! [`crate::holder::holder`] says: the store where it is in charge, the files
//! otherwise. A program's `main` passes [`open`] to `cel_format::mailboxes::keep`.
//!
//! A writer takes the lock its holder writes under, then asks again: a switch
//! and a bring-back hold the same locks, so the answer cannot change while the
//! writer holds one. A writer that finds the answer moved lets go and tries again.

use crate::db::{self, IoExt, Store};
use crate::holder::{holder, holder_by, Holder};
use cel_format::follow::{file_after, file_all, lines_with_last, merge, Line, Track};
use cel_format::mailboxes::{named_error, Files, Follow, Held, Mailboxes, RawLine, Stamp, Trouble};
use rusqlite::Connection;
use std::collections::BTreeSet;
use std::io;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::SystemTime;
use std::time::{Duration, Instant};

/// How many times a writer asks again when the answer moves while it opens.
const HOLD_TRIES: usize = 16;

/// The mailboxes of one inbox folder, each workspace answered by [`holder`]. Its reads
/// are single reads (see [`Store::for_single_reads`]); a hold and a follow ask, and
/// read, with the full wait.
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
        files: Files::open_with(dir, crate::modes::open_read),
        store: Store::for_single_reads(dir),
    })
}

/// What a look reads the state of: the mailbox file, the store's file, its
/// log and the archive file, each as (inode, size, mode, mtime), or None when
/// absent. The change time is left out: reading a closed file through its read
/// window (see `modes`) moves it, and that is not a change of the mail. A look asks
/// who holds the mail, and reads, only when one of them changed: a switch seals the
/// mailbox, a back writes the store's log, a line grows the mailbox, a prune writes
/// the archive.
type Mark = (u64, u64, u32, i64, i64);

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Marks([Option<Mark>; 4]);

fn mark(p: &Path) -> Option<Mark> {
    let m = std::fs::metadata(p).ok()?;
    Some((
        m.ino(),
        m.len(),
        m.mode() & 0o7777,
        m.mtime(),
        m.mtime_nsec(),
    ))
}

/// The archive's mark as a look compares it, the same as `mark` without the mode.
fn archive_file_mark(p: &Path) -> Option<String> {
    let m = std::fs::metadata(p).ok()?;
    Some(format!(
        "{}:{}:{}:{}",
        m.ino(),
        m.len(),
        m.mtime(),
        m.mtime_nsec()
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
            mark(&dir.join(format!("{ws}.archive.jsonl"))),
        ])
    }
}

/// A look that gave up is asked again after half a second, and then after twice
/// as long each time, up to half a minute: a store that is busy answers the next
/// time, and one that is damaged costs a look now and then.
#[derive(Clone, Copy)]
struct Again {
    at: Instant,
    wait: Duration,
}

impl Again {
    const FIRST: Duration = Duration::from_millis(500);
    const MOST: Duration = Duration::from_secs(30);

    fn after(last: Option<Again>) -> Again {
        let wait = last.map_or(Again::FIRST, |a| (a.wait * 2).min(Again::MOST));
        Again {
            at: Instant::now() + wait,
            wait,
        }
    }
}

/// What a look came to.
enum Look {
    /// The lines to announce, from mail that was read, or is not there.
    Read(Vec<Vec<u8>>),
    /// The workspace cannot be read as it is, and why (the words name the file).
    Refused(String),
    /// The mail changed while it was read.
    Moved,
}

/// A follow of one workspace, kept wherever its mail is kept (see
/// [`cel_format::follow`]). A look asks the holder, and reads what it keeps,
/// only when [`Marks`] changed since the last look. A change of holder carries
/// the follow's place over by its high-water id, not by position, so the mail
/// a switch or a back moves is never announced again, and the mail after it is.
struct MixedFollow {
    dir: PathBuf,
    ws: String,
    track: Track,
    /// Set when the mail could not be read when the follow began: the first
    /// look that can begins again from the end of the mail, and reports `lost`.
    unknown: bool,
    lost_flag: bool,
    /// The marks of the last look, refused ones too: while they stay the same there
    /// is nothing to look at. None when the mail changed under the look.
    seen: Option<Marks>,
    /// Set by a look that gave up: when it is asked again though nothing changed.
    again: Option<Again>,
    /// The holder the mail was last read from, and the archive's mark then.
    last_who: Option<Holder>,
    arch: Option<String>,
    /// The store's connection while the store keeps the mail. Held, so the
    /// store's log is not removed and made again between looks (see
    /// `Mailboxes::keep_open`).
    keep: Option<Connection>,
    /// What the last look failed on, and since when; None while the mail reads.
    trouble: Option<Trouble>,
    /// When the mail began to change under every look, and none read it.
    moved: Option<SystemTime>,
    /// The holder the last look asked, whether or not it read: names the file a failure is about.
    looking: Holder,
}

impl MixedFollow {
    fn begin(dir: &Path, ws: &str) -> MixedFollow {
        let mut f = MixedFollow {
            dir: dir.to_path_buf(),
            ws: ws.to_string(),
            track: Track::default(),
            unknown: false,
            lost_flag: false,
            seen: None,
            again: None,
            last_who: None,
            arch: None,
            keep: None,
            trouble: None,
            moved: None,
            looking: Holder::Files,
        };
        match holder(dir, ws) {
            Ok(who) => {
                if let Err(e) = f.init(who) {
                    f.unknown = true;
                    f.fail(named_error(&f.path_of(who), &e));
                }
            }
            Err(e) => {
                f.unknown = true;
                f.fail(e.to_string());
            }
        }
        f
    }

    /// The file a holder keeps this workspace's mail in.
    fn path_of(&self, who: Holder) -> PathBuf {
        match who {
            Holder::Store => Store::at(&self.dir).file(&self.ws),
            Holder::Files => self.dir.join(format!("{}.jsonl", self.ws)),
        }
    }

    /// A look that failed: the trouble begins now, or goes on with its first time kept.
    fn fail(&mut self, reason: String) {
        match &mut self.trouble {
            Some(t) => t.reason = reason,
            None => {
                self.trouble = Some(Trouble {
                    reason,
                    since: SystemTime::now(),
                })
            }
        }
    }

    /// A look that read the mail, or found there is none: no trouble.
    fn read_ok(&mut self) {
        self.trouble = None;
        self.moved = None;
    }

    /// The mail of `who` as it is now, and its archive's mark.
    fn all(&self, who: Holder) -> io::Result<(Vec<Line>, Vec<Line>, Option<String>)> {
        match who {
            Holder::Files => {
                let arc = self.dir.join(format!("{}.archive.jsonl", self.ws));
                Ok((
                    lines_of(&self.dir.join(format!("{}.jsonl", self.ws)))?,
                    archive_of(&arc)?,
                    archive_file_mark(&arc),
                ))
            }
            Holder::Store => {
                let c = Store::at(&self.dir)
                    .open_read(&self.ws)?
                    .ok_or_else(|| io::Error::other(format!("{}: no store", self.ws)))?;
                Ok((
                    db::store_all(&c)?,
                    db::store_archive_all(&c)?,
                    Some(db::archive_mark(&c)?),
                ))
            }
        }
    }

    /// Begins at the end of the mail as it is now: every id in it is old.
    fn init(&mut self, who: Holder) -> io::Result<()> {
        let (mail, archive, arch) = self.all(who)?;
        self.track.begin(&mail, &archive);
        self.last_who = Some(who);
        self.arch = arch;
        Ok(())
    }

    fn look(&mut self, now: Marks) -> io::Result<Look> {
        let who = match holder(&self.dir, &self.ws) {
            Ok(who) => who,
            Err(e) => return Ok(Look::Refused(e.to_string())),
        };
        self.looking = who;
        if self.unknown {
            self.init(who)?;
            self.unknown = false;
            self.lost_flag = true;
            self.seen = Some(now);
            return Ok(Look::Read(Vec::new()));
        }
        // A change of holder: the place names the other holder's mail, so it is
        // found again by id, as a prune or a resync finds it.
        let changed = self.last_who != Some(who);
        if changed {
            self.track.place = None;
        }
        match who {
            Holder::Store => {
                if self.keep.is_none() {
                    match Store::at(&self.dir).open_read(&self.ws)? {
                        Some(c) => self.keep = Some(c),
                        None => {
                            return Ok(Look::Refused(format!(
                                "{}: its store cannot be read",
                                Store::at(&self.dir).file(&self.ws).display()
                            )))
                        }
                    }
                }
            }
            Holder::Files => {
                if closed_mail(&self.dir, &self.ws)? {
                    unseal_if_files(&self.dir, &self.ws)?;
                }
                self.keep = None
            }
        }
        let conn = self.keep.as_ref();
        // Opening the mail can itself move its marks (a store's first open after
        // a switch tidies its log), so the marks a read must not outlive are the
        // ones taken here, after the open. What a commit under way put in them is
        // shown before the read.
        let base = Marks::of(&self.dir, &self.ws);
        if let Some(c) = &conn {
            db::wait_shown(c).io()?;
        }
        let (lines, place, resynced) = match &conn {
            Some(c) => {
                let t = self
                    .track
                    .take(|p| db::store_after(c, p), || db::store_all(c))?;
                (t.lines, t.place, t.resynced)
            }
            None => match crate::modes::open_read(&self.dir.join(format!("{}.jsonl", self.ws))) {
                Ok(f) => {
                    let len = f.metadata()?.len();
                    let t = self
                        .track
                        .take(|p| file_after(&f, len, p), || file_all(&f, len))?;
                    (t.lines, t.place, t.resynced)
                }
                Err(e) if e.kind() == io::ErrorKind::NotFound => {
                    self.seen = Some(now);
                    return Ok(Look::Read(Vec::new()));
                }
                Err(e) => return Err(e),
            },
        };
        let arch_now = match &conn {
            Some(c) => Some(db::archive_mark(c)?),
            None => archive_file_mark(&self.dir.join(format!("{}.archive.jsonl", self.ws))),
        };
        let archived = if changed || resynced || self.arch != arch_now {
            match &conn {
                Some(c) => self.track.fresh(db::store_archive(c)?),
                None => self.track.fresh(lines_of(
                    &self.dir.join(format!("{}.archive.jsonl", self.ws)),
                )?),
            }
        } else {
            Vec::new()
        };
        // Taken only if the mail did not change while it was read: a bring-back
        // sizes a file before it writes it. Otherwise the next look asks again.
        if Marks::of(&self.dir, &self.ws) != base {
            return Ok(Look::Moved);
        }
        let merged = merge(archived, lines);
        self.track.place = Some(place);
        self.track.note(&merged);
        self.last_who = Some(who);
        self.arch = arch_now;
        self.seen = Some(base);
        Ok(Look::Read(merged.into_iter().map(|l| l.raw).collect()))
    }
}

impl Follow for MixedFollow {
    fn begin_at(&mut self, id: &str) {
        self.track.begin_at(id);
    }

    fn again_in(&self) -> Option<Duration> {
        self.again
            .map(|a| a.at.saturating_duration_since(Instant::now()))
    }

    fn announced(&mut self, raws: &[Vec<u8>]) {
        self.track.announce(raws);
    }

    fn knows(&self, raw: &[u8]) -> bool {
        self.track.knows(raw)
    }

    fn new_lines(&mut self) -> Vec<Vec<u8>> {
        let now = Marks::of(&self.dir, &self.ws);
        let due = self.again.is_some_and(|a| a.at <= Instant::now());
        if self.seen == Some(now) && !due {
            return Vec::new();
        }
        // A database replaced under the watch (another inode) is read again through
        // a new connection, not through the one kept for the old file.
        if self
            .seen
            .is_none_or(|m| m.0[1].map(|d| d.0) != now.0[1].map(|d| d.0))
        {
            self.keep = None;
        }
        self.seen = match self.look(now) {
            Ok(Look::Read(lines)) => {
                self.again = None;
                self.read_ok();
                return lines;
            }
            Ok(Look::Moved) => {
                self.moved.get_or_insert_with(SystemTime::now);
                None
            }
            // Marked after the look, and kept: asking a workspace that is refused
            // opens its store and closes it, which wakes every watch of the folder,
            // this one too. Its own wake must find nothing new.
            Ok(Look::Refused(why)) => {
                self.fail(why);
                Some(Marks::of(&self.dir, &self.ws))
            }
            Err(e) => {
                self.fail(named_error(&self.path_of(self.looking), &e));
                Some(Marks::of(&self.dir, &self.ws))
            }
        };
        self.again = Some(Again::after(self.again));
        Vec::new()
    }

    fn lost(&mut self) -> bool {
        std::mem::take(&mut self.lost_flag)
    }

    fn trouble(&self) -> Option<Trouble> {
        self.trouble.clone().or_else(|| {
            self.moved.map(|since| Trouble {
                reason: format!(
                    "{}: its mail kept changing while it was read",
                    self.path_of(self.looking).display()
                ),
                since,
            })
        })
    }
}

/// The lines of a file, as cel-format's `read_lines` gives them, read through the
/// opener: a file a switch closed is read too, and a missing one has none.
fn lines_of(path: &Path) -> io::Result<Vec<Line>> {
    match crate::modes::open_read(path) {
        Ok(f) => {
            let len = f.metadata()?.len();
            file_all(&f, len)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e),
    }
}

/// The lines of an archive, as cel-format's `read_archive` gives them, read through
/// the opener (see [`lines_of`]).
fn archive_of(path: &Path) -> io::Result<Vec<Line>> {
    match crate::modes::read(path) {
        Ok(bytes) => Ok(lines_with_last(&bytes, 0)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e),
    }
}

/// Whether the mailbox of `ws` is closed (mode 000): one stat. A closed mailbox with
/// the files in charge is what a look or a read opens again (see `read_who`).
pub(crate) fn closed_mail(dir: &Path, ws: &str) -> io::Result<bool> {
    match std::fs::metadata(dir.join(format!("{ws}.jsonl"))) {
        Ok(m) => Ok(m.is_file() && m.permissions().mode() & 0o777 == 0),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

/// Puts back the modes an unfinished switch sealed, when the files are in
/// charge. Taken under the mailbox's lock, so no switch is running with it.
/// None when the files are not in charge, so there is nothing to unseal and the
/// store has the mail: a caller asks who holds it again, and a refusal it had
/// before does not count against that answer. Some(changed) otherwise, changed
/// saying whether a mode was put back.
pub(crate) fn unseal_if_files(dir: &Path, ws: &str) -> io::Result<Option<bool>> {
    let mail = dir.join(format!("{ws}.jsonl"));
    let lock = match crate::modes::open_read(&mail) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Some(false)),
        Err(e) => return Err(e),
    };
    cel_format::lock::lock(&lock)?;
    if holder(dir, ws)? != Holder::Files {
        return Ok(None);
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
        crate::modes::set_mode(&file, mode)?;
        crate::durable::changed(&file);
        changed = true;
        crate::switch::kill_at("unseal-step");
    }
    if changed {
        eprintln!(
            "cel: {ws}'s mail files were closed while the files hold its mail: opened them again, each with the mode the switch recorded"
        );
    }
    Ok(Some(changed))
}

impl Mixed {
    /// Who holds `ws`, for a single read.
    fn read_who(&self, ws: &str) -> io::Result<Holder> {
        let who = holder_by(&self.store, ws)?;
        if who == Holder::Files && closed_mail(&self.dir, ws)? {
            unseal_if_files(&self.dir, ws)?;
        }
        Ok(who)
    }

    /// Opens `ws` for writing wherever it is kept, under the lock its holder
    /// writes under.
    fn hold_with(&self, ws: &str, left: bool) -> io::Result<Box<dyn Held + '_>> {
        let mut refused = false;
        for _ in 0..HOLD_TRIES {
            match holder(&self.dir, ws)? {
                Holder::Store => {
                    refused = false;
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
                        // A sealed file. The unseal waits for a switch that is
                        // running, and puts back the modes one that stopped left.
                        // Then who holds the mail is asked again: when the store
                        // has it now, that answer starts afresh, and a refusal
                        // before it does not count. A file that refuses again with
                        // nothing to put back while the files stay in charge is not
                        // ours to write: that is the error.
                        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
                            let unsealed = unseal_if_files(&self.dir, ws)?;
                            crate::switch::pause_at("unsealed");
                            match unsealed {
                                None => refused = false,
                                Some(true) => {}
                                Some(false) => {
                                    if std::mem::replace(&mut refused, true) {
                                        return Err(e);
                                    }
                                }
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
        match self.read_who(ws) {
            Ok(Holder::Store) => self.store.file(ws),
            _ => self.files.path(ws),
        }
    }

    fn exists(&self, ws: &str) -> bool {
        match self.read_who(ws) {
            Ok(Holder::Store) => self.store.exists(ws),
            Ok(Holder::Files) => self.files.exists(ws),
            // A refused workspace counts as there, so the command that reads it
            // is made to say why.
            Err(_) => true,
        }
    }

    fn has_mail(&self, ws: &str) -> bool {
        match self.read_who(ws) {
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
        match self.read_who(ws)? {
            Holder::Store => self.store.raw_lines(ws, after),
            Holder::Files => self.files.raw_lines(ws, after),
        }
    }

    fn usable(&self, ws: &str) -> io::Result<()> {
        self.read_who(ws).map(drop)
    }

    fn changed(&self, ws: &str) -> Option<SystemTime> {
        match self.read_who(ws).ok()? {
            Holder::Store => self.store.changed(ws),
            Holder::Files => self.files.changed(ws),
        }
    }

    fn stamp(&self, ws: &str) -> Option<Stamp> {
        match self.read_who(ws).ok()? {
            Holder::Store => self.store.stamp(ws),
            Holder::Files => self.files.stamp(ws),
        }
    }

    fn look(&self, ws: &str) -> io::Result<Option<cel_format::mailbox::Scan>> {
        match self.read_who(ws)? {
            Holder::Store => self.store.look(ws),
            Holder::Files => self.files.look(ws),
        }
    }

    fn bytes(&self, ws: &str) -> io::Result<Vec<u8>> {
        match self.read_who(ws)? {
            Holder::Store => self.store.bytes(ws),
            Holder::Files => self.files.bytes(ws),
        }
    }

    fn unread_index(&self, ws: &str) -> io::Result<Option<cel_format::index::Index>> {
        match self.read_who(ws)? {
            Holder::Store => self.store.unread_index(ws),
            Holder::Files => self.files.unread_index(ws),
        }
    }

    fn record(&self, ws: &str, seq: u64) -> Option<cel_format::json::Value> {
        match self.read_who(ws).ok()? {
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
        match self.read_who(ws)? {
            Holder::Store => self.store.cursor(ws, recipient, reader),
            Holder::Files => self.files.cursor(ws, recipient, reader),
        }
    }

    fn cursors(&self, ws: &str) -> io::Result<Vec<String>> {
        match self.read_who(ws)? {
            Holder::Store => self.store.cursors(ws),
            Holder::Files => self.files.cursors(ws),
        }
    }

    fn cursor_named(&self, ws: &str, name: &str) -> io::Result<Option<cel_format::cursor::Cursor>> {
        match self.read_who(ws)? {
            Holder::Store => self.store.cursor_named(ws, name),
            Holder::Files => self.files.cursor_named(ws, name),
        }
    }

    fn interrupted(&self, ws: &str) -> bool {
        match self.read_who(ws) {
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

    fn mark(&self, ws: &str) -> Option<String> {
        Some(format!("{:?}", Marks::of(&self.dir, ws)))
    }

    fn early(&self) -> Vec<String> {
        self.store.take_early()
    }

    fn keep_open(&self, ws: &str) -> Option<Box<dyn std::any::Any + Send>> {
        match self.read_who(ws).ok()? {
            Holder::Store => self
                .store
                .open_read(ws)
                .ok()
                .flatten()
                // One opened without shared memory (a full disk) is not kept: while it
                // is open, no other in this process can make that memory.
                .filter(|c| c.is_readonly("main").is_ok_and(|only| !only))
                .map(|c| Box::new(c) as Box<dyn std::any::Any + Send>),
            Holder::Files => None,
        }
    }
}
