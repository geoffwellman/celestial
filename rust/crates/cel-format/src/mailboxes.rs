//! The mailboxes of one inbox directory, behind one interface: every program
//! reads and writes mail through [`Mailboxes`] and, under a mailbox's lock,
//! [`Held`]. [`Files`] keeps them as docs/mailbox-contract.md lays them out:
//! `<ws>.jsonl` under the flock on the file itself, its cursors, its
//! `migrate` journal and the unread index. A program's `main` chooses how
//! its mailboxes are kept ([`keep`]); everything else asks [`open`].

use crate::cursor::{self, Cursor};
use crate::follow::{file_after, file_all, file_mark, merge, Track};
use crate::index::{self, Index};
pub use crate::journal::{fold_cursor, migrate_line, migration_groups, migration_pairs};
use crate::json::Value;
use crate::mailbox::{self, Locked, Scan};
use crate::{journal, lock};
use std::fs::File;
use std::io::{self, Write};
use std::os::unix::fs::{FileExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Instant, SystemTime};

/// The mailboxes of one inbox directory.
pub trait Mailboxes: Send + Sync {
    /// The mailbox of `ws` as messages (and `cel inbox path`) name it.
    fn path(&self, ws: &str) -> PathBuf;
    /// Whether `ws` has a mailbox; an empty one counts.
    fn exists(&self, ws: &str) -> bool;
    /// Whether `ws` holds any line at all (`[ -s <mailbox> ]`): the same
    /// answer as reading the whole mailbox, at the cost of one stat.
    fn has_mail(&self, ws: &str) -> bool;
    /// The workspaces that have a mailbox, in name order.
    fn workspaces(&self) -> io::Result<Vec<String>>;
    /// Every complete line of `ws` after `after` (the `seq` an earlier line
    /// reported; None for every line), raw, blank lines included. A last
    /// line without its newline is not complete.
    fn raw_lines(&self, ws: &str, after: Option<u64>) -> io::Result<Vec<RawLine>>;
    /// Whether `ws` can be read and written as it is: an error says why it
    /// cannot be (a store that is damaged or refused, a sealed mailbox with
    /// no store). Nothing else is checked, and nothing is created.
    fn usable(&self, ws: &str) -> io::Result<()>;
    /// When the mailbox of `ws` last changed; None when it has none.
    fn changed(&self, ws: &str) -> Option<SystemTime>;
    /// Which mail `ws` holds now: two equal stamps are the same mail. None
    /// when it has no mailbox, or it cannot be told.
    fn stamp(&self, ws: &str) -> Option<Stamp>;
    /// The mailbox read and scanned without its lock (a torn last line is
    /// settled as every lock-free reader settles it); None when there is none.
    fn look(&self, ws: &str) -> io::Result<Option<Scan>>;
    /// Every line as it is kept, whatever it holds, read without the lock;
    /// Err NotFound when there is no mailbox.
    fn bytes(&self, ws: &str) -> io::Result<Vec<u8>>;
    /// The records that can be unread (not a resolution, addressed by a
    /// string), with how far a corrupt mailbox was read; None when there is
    /// no mailbox.
    fn unread_index(&self, ws: &str) -> io::Result<Option<Index>>;
    /// The record at `seq` (an [`crate::index::Item`]'s), when there is one.
    fn record(&self, ws: &str, seq: u64) -> Option<Value>;
    /// The cursor `recipient`'s mail is read by: its own, or `reader`'s on
    /// it. None when there is none.
    fn cursor(&self, ws: &str, recipient: &str, reader: Option<&str>)
        -> io::Result<Option<Cursor>>;
    /// The name of every cursor kept for `ws` (`<recipient>` or
    /// `<recipient>.<reader>`, see [`cursor::coord`]), in name order. An error
    /// names what could not be read: a refused workspace is never no cursors.
    fn cursors(&self, ws: &str) -> io::Result<Vec<String>>;
    /// The cursor kept under `name` (`<recipient>` or `<recipient>.<reader>`,
    /// as [`Mailboxes::cursors`] lists it), read as [`Mailboxes::cursor`] reads one.
    fn cursor_named(&self, ws: &str, name: &str) -> io::Result<Option<Cursor>>;
    /// Whether a `migrate` of `ws` was interrupted and waits to be finished.
    fn interrupted(&self, ws: &str) -> bool;
    /// The mailbox of `ws` under its lock, created when missing; an
    /// interrupted migration is finished first.
    fn hold(&self, ws: &str) -> io::Result<Box<dyn Held + '_>>;
    /// The same lock, an interrupted migration left for the holder to
    /// finish and report (`migrate --apply`).
    fn hold_as_left(&self, ws: &str) -> io::Result<Box<dyn Held + '_>>;
    /// Follows the mailbox of `ws` from where it ends now.
    fn follow(&self, ws: &str) -> Box<dyn Follow>;
    /// The directory whose changes wake a watcher of `ws` (inotify).
    fn wake_dir(&self, ws: &str) -> PathBuf;
    /// A handle that keeps `ws`'s store open for as long as it is held, when
    /// the store keeps the mail. A store's log file goes when its last
    /// connection closes and comes back with the next open, so each open and
    /// close of a waiter's own would change what a waiter looks at, and wake it.
    /// None for files, which nothing needs to keep.
    fn keep_open(&self, _ws: &str) -> Option<Box<dyn std::any::Any + Send>> {
        None
    }
    /// A token that changes whenever the mail of `ws` may have changed, read by
    /// stat alone: it opens no store, so reading it wakes no watcher. None when
    /// the workspace has no mail to mark.
    fn mark(&self, _ws: &str) -> Option<String> {
        None
    }
    /// The workspaces whose mail was read, since this was last asked, without a change
    /// that was under way for too long to wait for: what was read is the mail as it was
    /// before that change. A follow never reads so. Always empty for files, where a
    /// line is there or is not.
    fn early(&self) -> Vec<String> {
        Vec::new()
    }
}

/// One mailbox under its lock, until dropped.
pub trait Held {
    /// The mailbox as its holder reads it: a last line without its newline
    /// can be nobody's write in progress, so it is a record or corrupt.
    fn load(&self) -> io::Result<Scan>;
    /// Appends `lines`, one or more whole lines without the last newline,
    /// in one write.
    fn append(&self, lines: &str) -> io::Result<()>;
    /// Replaces the mailbox, in place, by `keep` (what a prune or the
    /// relay's ack leaves of its lines).
    fn rewrite(&self, keep: &[u8]) -> io::Result<()>;
    /// Adds `lines` (whole lines, each ending in a newline) to the
    /// mailbox's archive, `<ws>.archive.jsonl`.
    fn archive(&self, lines: &[u8]) -> io::Result<()>;
    /// Writes a plain cursor: the mark alone. An error names the cursor.
    fn put_cursor(&self, recipient: &str, reader: Option<&str>, mark: &str) -> io::Result<()>;
    /// Finishes an interrupted migration (see [`Mailboxes::hold_as_left`]).
    fn finish_interrupted(&self) -> io::Result<()>;
    /// Moves the mail and cursors of each legacy name in `map` (legacy ->
    /// canonical) to its canonical name, the mailbox and its cursors saved
    /// first. Where they were saved.
    fn migrate(&self, map: &Value) -> io::Result<PathBuf>;
}

/// Appends `lines` (complete lines, one record each) in one call: one commit.
/// When the mailbox refuses a line as invalid data (the store cannot keep it),
/// the batch is tried one line at a time, so the good lines are kept and only
/// the refused ones are returned, with their reasons. Any other failure is
/// returned as it is: the batch is then sent again whole.
pub fn append_batch(held: &dyn Held, lines: &[String]) -> io::Result<Vec<(usize, io::Error)>> {
    if lines.is_empty() {
        return Ok(Vec::new());
    }
    match held.append(&lines.join("\n")) {
        Ok(()) => Ok(Vec::new()),
        Err(e) if e.kind() == io::ErrorKind::InvalidData => {
            let mut refused = Vec::new();
            for (i, line) in lines.iter().enumerate() {
                if let Err(why) = held.append(line) {
                    refused.push((i, why));
                }
            }
            Ok(refused)
        }
        Err(e) => Err(e),
    }
}

/// Why a follow could not read its mail, and since when (see [`Follow::trouble`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Trouble {
    /// The file and what the system said of it.
    pub reason: String,
    /// When the first look of this trouble failed: the clock the limits are measured on.
    pub since: Instant,
    /// The same moment on the wall clock: for the words only, never for a limit.
    pub wall: SystemTime,
}

impl Trouble {
    /// A trouble that begins now.
    pub fn begin(reason: String) -> Trouble {
        let (since, wall) = clocks();
        Trouble {
            reason,
            since,
            wall,
        }
    }
}

/// Now, on the monotonic clock and on the wall clock (see [`Trouble`]).
pub fn clocks() -> (Instant, SystemTime) {
    (Instant::now(), SystemTime::now())
}

/// What a failed read of `path` says: the file, and what the system said. An error
/// that already names the file, or another of its folder (a cursor, the archive, the
/// store), is kept as it is: it names the one that failed.
pub fn named_error(path: &std::path::Path, e: &io::Error) -> String {
    let said = e.to_string();
    let p = path.display().to_string();
    let beside = path
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .is_some_and(|d| said.contains(&format!("{}/", d.display())));
    if beside || said.contains(&p) {
        said
    } else {
        format!("{p}: {said}")
    }
}

/// An error of a read of `path`, carrying [`named_error`]'s words.
pub(crate) fn at<T>(path: &std::path::Path, r: io::Result<T>) -> io::Result<T> {
    r.map_err(|e| io::Error::new(e.kind(), named_error(path, &e)))
}

/// A mailbox followed from where it ended when the follow began.
pub trait Follow: Send {
    /// The complete lines appended since the last look. A mailbox made
    /// anew under the name is read from its start (tail -F); a shrunk one
    /// (a rewrite in place) from its new end.
    fn new_lines(&mut self) -> Vec<Vec<u8>>;
    /// Whether the follow could not tell where it was: it could not read the
    /// mail when it began, and began again at the end of the mail on the look
    /// that first could. Reported once. The caller announces what is still
    /// unread for its reader, instead of nothing.
    fn lost(&mut self) -> bool {
        false
    }
    /// Records lines the watch announced from outside the follow (what was unread
    /// when the follow lost its place), so no later look announces them again.
    fn announced(&mut self, raws: &[Vec<u8>]);
    /// Whether the follow has announced, or taken as new, a line with this id since
    /// it began.
    fn knows(&self, raw: &[u8]) -> bool;
    /// How long until the follow wants another look though nothing changed; None
    /// when its last look read the mail, or found there was none. A look that gave
    /// up is asked again: the change that made it give up may be the last there is.
    fn again_in(&self) -> Option<std::time::Duration> {
        None
    }
    /// Why the follow cannot read its mail, and since when: the first failed look of
    /// the trouble, kept while the looks after it fail too. None when its last look
    /// read the mail or found that there is none. Not reading is not the trouble by
    /// itself: a look whose mail kept changing under it counts from its first such look.
    fn trouble(&self) -> Option<Trouble> {
        None
    }
    /// Begins as of the moment `id`, before the follow was made: what was sent from
    /// then on is new, though it was there. Only the mixed follow (what every program
    /// opens) takes it; the others keep the end of the mail as their start.
    fn begin_at(&mut self, _id: &str) {}
}

/// See [`Mailboxes::stamp`]: the file, its length, and when it last changed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stamp {
    ino: u64,
    pub len: u64,
    changed: (i64, i64),
}

/// One complete line of a mailbox: its `seq` (the position
/// [`Mailboxes::raw_lines`] reports: a byte offset for files) and its bytes
/// without the newline.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RawLine {
    pub seq: u64,
    pub raw: Vec<u8>,
}

impl Stamp {
    /// A stamp from its parts, for an implementation other than files. Two
    /// equal stamps must mean the same mail.
    pub fn new(ino: u64, len: u64, changed: (i64, i64)) -> Stamp {
        Stamp { ino, len, changed }
    }
}

type Opener = fn(&Path) -> Box<dyn Mailboxes>;

static KEPT_BY: OnceLock<Opener> = OnceLock::new();

/// How this program keeps its mailboxes, chosen once by its `main` before
/// any mail is touched: `cel` keeps each workspace in the store once the
/// store has it (cel-store), `cel-agent` keeps files (it cannot link the
/// store). A second choice is a bug, and fails.
pub fn keep(open: Opener) {
    if KEPT_BY.set(open).is_err() {
        panic!("mail was kept twice: a program chooses how its mail is kept once, before it touches any");
    }
}

/// The mailboxes of the inbox directory `dir`, kept as this program's `main`
/// chose. Opening mail before that choice fails: a program that reads or
/// writes mail must say whether it keeps it as files or in the store.
pub fn open(dir: &Path) -> Box<dyn Mailboxes> {
    match KEPT_BY.get() {
        Some(open) => open(dir),
        None => panic!(
            "mail was opened before its program chose how it is kept (cel_format::mailboxes::keep)"
        ),
    }
}

/// For a test process that opens mail without being a program: files, once.
/// A test of the store chooses it with [`keep`] instead.
pub fn keep_files_for_tests() {
    let _ = KEPT_BY.set(Files::open as Opener);
}

/// How a file of the mailboxes is opened to read: `File::open` unless the program
/// keeps some files closed, in which case it passes its own (cel-store passes the
/// opener that reads a closed file through its owner's read bit, for a moment).
/// The opener holds nothing after it returns.
pub type OpenFile = fn(&Path) -> io::Result<std::fs::File>;

fn plain(p: &Path) -> io::Result<std::fs::File> {
    std::fs::File::open(p)
}

/// The whole of a file, opened by `open`.
pub fn read_bytes(open: OpenFile, path: &Path) -> io::Result<Vec<u8>> {
    use std::io::Read;
    let mut bytes = Vec::new();
    open(path)?.read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// The mailboxes as files in one directory (docs/mailbox-contract.md).
pub struct Files {
    dir: PathBuf,
    open: OpenFile,
}

impl Files {
    pub fn open(dir: &Path) -> Box<dyn Mailboxes> {
        Self::open_with(dir, plain)
    }

    /// The files of `dir`, read through `open` (see [`OpenFile`]).
    pub fn open_with(dir: &Path, open: OpenFile) -> Box<dyn Mailboxes> {
        Box::new(Files {
            dir: dir.to_path_buf(),
            open,
        })
    }

    fn held(&self, ws: &str, locked: Locked) -> Box<dyn Held + '_> {
        Box::new(FileHeld {
            dir: &self.dir,
            ws: ws.to_string(),
            locked,
        })
    }
}

impl Mailboxes for Files {
    fn path(&self, ws: &str) -> PathBuf {
        mailbox::mailbox_path(&self.dir, ws)
    }

    fn has_mail(&self, ws: &str) -> bool {
        std::fs::metadata(self.path(ws)).is_ok_and(|m| m.is_file() && m.len() > 0)
    }

    fn workspaces(&self) -> io::Result<Vec<String>> {
        let rd = match std::fs::read_dir(&self.dir) {
            Ok(rd) => rd,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(e),
        };
        let mut names: Vec<String> = rd
            .filter_map(|e| e.ok())
            .filter(|e| e.path().is_file())
            .filter_map(|e| e.file_name().into_string().ok())
            .filter_map(|n| n.strip_suffix(".jsonl").map(str::to_string))
            .filter(|ws| !ws.is_empty() && !ws.ends_with(".archive"))
            .collect();
        names.sort();
        Ok(names)
    }

    fn raw_lines(&self, ws: &str, after: Option<u64>) -> io::Result<Vec<RawLine>> {
        let bytes = read_bytes(self.open, &self.path(ws))?;
        let mut out = Vec::new();
        let mut pos = 0usize;
        while let Some(nl) = bytes[pos..].iter().position(|&b| b == b'\n') {
            let seq = pos as u64;
            if after.is_none_or(|a| seq > a) {
                out.push(RawLine {
                    seq,
                    raw: bytes[pos..pos + nl].to_vec(),
                });
            }
            pos += nl + 1;
        }
        Ok(out)
    }

    fn exists(&self, ws: &str) -> bool {
        self.path(ws).is_file()
    }

    fn usable(&self, _ws: &str) -> io::Result<()> {
        Ok(())
    }

    fn changed(&self, ws: &str) -> Option<SystemTime> {
        std::fs::metadata(self.path(ws))
            .and_then(|m| m.modified())
            .ok()
    }

    fn stamp(&self, ws: &str) -> Option<Stamp> {
        let m = std::fs::metadata(self.path(ws)).ok()?;
        Some(Stamp {
            ino: m.ino(),
            len: m.size(),
            changed: (m.ctime(), m.ctime_nsec()),
        })
    }

    fn look(&self, ws: &str) -> io::Result<Option<Scan>> {
        mailbox::load(&self.path(ws), false, self.open)
    }

    fn bytes(&self, ws: &str) -> io::Result<Vec<u8>> {
        read_bytes(self.open, &self.path(ws))
    }

    fn unread_index(&self, ws: &str) -> io::Result<Option<Index>> {
        index::load(&self.dir, ws, self.open)
    }

    fn record(&self, ws: &str, seq: u64) -> Option<Value> {
        index::record_at(&self.path(ws), seq, self.open)
    }

    fn cursor(
        &self,
        ws: &str,
        recipient: &str,
        reader: Option<&str>,
    ) -> io::Result<Option<Cursor>> {
        Cursor::read(
            &mailbox::cursor_path(&self.dir, ws, recipient, reader),
            self.open,
        )
    }

    fn cursor_named(&self, ws: &str, name: &str) -> io::Result<Option<Cursor>> {
        Cursor::read(&self.dir.join(format!("{ws}.{name}.cursor")), self.open)
    }

    fn cursors(&self, ws: &str) -> io::Result<Vec<String>> {
        Ok(journal::cursor_files(&self.dir, ws)
            .iter()
            .filter_map(|f| journal::cursor_name(ws, f))
            .collect())
    }

    fn interrupted(&self, ws: &str) -> bool {
        journal::pending_path(&self.dir, ws).exists()
    }

    fn hold(&self, ws: &str) -> io::Result<Box<dyn Held + '_>> {
        Ok(self.held(ws, mailbox::lock_mailbox(&self.dir, ws, self.open)?))
    }

    fn hold_as_left(&self, ws: &str) -> io::Result<Box<dyn Held + '_>> {
        let path = self.path(ws);
        let file = lock::open_append(&path)?;
        lock::lock(&file)?;
        Ok(self.held(
            ws,
            Locked {
                file,
                path,
                open: self.open,
            },
        ))
    }

    fn follow(&self, ws: &str) -> Box<dyn Follow> {
        Box::new(Followed::begin(
            self.path(ws),
            self.dir.join(format!("{ws}.archive.jsonl")),
            self.open,
        ))
    }

    fn wake_dir(&self, ws: &str) -> PathBuf {
        self.path(ws)
            .parent()
            .map(Path::to_path_buf)
            .unwrap_or_default()
    }
}

struct FileHeld<'a> {
    dir: &'a Path,
    ws: String,
    locked: Locked,
}

impl Held for FileHeld<'_> {
    fn load(&self) -> io::Result<Scan> {
        self.locked.load()
    }

    fn append(&self, lines: &str) -> io::Result<()> {
        self.locked.append(lines)
    }

    // In place, not a rename: a sender waiting on the lock holds this inode.
    // The kept lines are written over the start and only then is the file
    // cut to their length, so it never looks empty: a watcher sees it shrink
    // once (and announces nothing again), and a crash between the two steps
    // leaves every kept line on disk. A handle of its own: the lock's is
    // O_APPEND, where pwrite appends.
    fn rewrite(&self, keep: &[u8]) -> io::Result<()> {
        mailbox::rewrite_in_place(self.dir, &self.ws, || {
            let f = std::fs::OpenOptions::new()
                .write(true)
                .open(&self.locked.path)?;
            f.write_all_at(keep, 0)?;
            f.set_len(keep.len() as u64)
        })
    }

    fn archive(&self, lines: &[u8]) -> io::Result<()> {
        let path = self.dir.join(format!("{}.archive.jsonl", self.ws));
        let mut a = lock::open_append(&path)?;
        // A last line without its newline gets one first: the lines written
        // after it would otherwise join it into one record.
        if ends_unterminated(&path)? {
            a.write_all(b"\n")?;
        }
        a.write_all(lines)
    }

    fn put_cursor(&self, recipient: &str, reader: Option<&str>, mark: &str) -> io::Result<()> {
        let c = mailbox::cursor_path(self.dir, &self.ws, recipient, reader);
        cursor::write_plain(&c, mark)
            .map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", c.display())))
    }

    fn finish_interrupted(&self) -> io::Result<()> {
        journal::finish_pending(self.dir, &self.ws, self.locked.open)
    }

    fn migrate(&self, map: &Value) -> io::Result<PathBuf> {
        let (dir, ws) = (self.dir, self.ws.as_str());
        let bak = dir
            .join("migrate-backup")
            .join(format!("{ws}.{}", crate::time::epoch_secs()));
        std::fs::create_dir_all(&bak)?;
        std::fs::copy(&self.locked.path, bak.join(format!("{ws}.jsonl")))?;
        for c in journal::cursor_files(dir, ws) {
            if let Some(n) = c.file_name() {
                std::fs::copy(&c, bak.join(n))?;
            }
        }
        journal::write_pending(dir, ws, map, &bak)?;
        journal::fail_point("pending");
        journal::finish_pending(dir, ws, self.locked.open)?;
        Ok(bak)
    }
}

/// A mailbox file followed from its place (see [`crate::follow`]): a look reads
/// the lines after the place while the line before it is still there, and the
/// new lines of the mail and its archive otherwise.
struct Followed {
    path: PathBuf,
    archive: PathBuf,
    open: OpenFile,
    track: Track,
    /// The mailbox's and the archive's state as the last look read them.
    seen: Option<(Option<String>, Option<String>)>,
    /// Set when the mail could not be read at the start: the first look that
    /// can begins again from the end, and reports it as `lost`.
    unknown: bool,
    lost_flag: bool,
    /// What the last look failed on, and since when; None while the mail reads.
    trouble: Option<Trouble>,
    /// When the mail began to change under every look, and none read it.
    moved: Option<(Instant, SystemTime)>,
}

impl Followed {
    fn begin(path: PathBuf, archive: PathBuf, open: OpenFile) -> Followed {
        let mut f = Followed {
            path,
            archive,
            open,
            track: Track::default(),
            seen: None,
            unknown: false,
            lost_flag: false,
            trouble: None,
            moved: None,
        };
        if let Err(e) = f.init() {
            f.unknown = true;
            f.fail(named_error(&f.path, &e));
        }
        f
    }

    /// A look that failed: the trouble begins now, or goes on with its first time kept.
    fn fail(&mut self, reason: String) {
        match &mut self.trouble {
            Some(t) => t.reason = reason,
            None => self.trouble = Some(Trouble::begin(reason)),
        }
    }

    /// A look that read the mail, or found there is none: no trouble.
    fn read_ok(&mut self) {
        self.trouble = None;
        self.moved = None;
    }

    fn marks(&self) -> (Option<String>, Option<String>) {
        (file_mark(&self.path), file_mark(&self.archive))
    }

    fn init(&mut self) -> io::Result<()> {
        let now = self.marks();
        let mail = at(
            &self.path,
            crate::follow::read_lines_with(&self.path, self.open),
        )?;
        let archive = at(
            &self.archive,
            crate::follow::read_archive_with(&self.archive, self.open),
        )?;
        self.track.begin(&mail, &archive);
        self.seen = Some(now);
        Ok(())
    }

    fn look(&mut self, now: (Option<String>, Option<String>)) -> io::Result<Vec<Vec<u8>>> {
        if self.unknown {
            self.init()?;
            self.unknown = false;
            self.lost_flag = true;
            self.read_ok();
            return Ok(Vec::new());
        }
        let (lines, place, resynced) = match (self.open)(&self.path) {
            Ok(f) => {
                let len = at(&self.path, f.metadata())?.len();
                let t = at(
                    &self.path,
                    self.track
                        .take(|p| file_after(&f, len, p), || file_all(&f, len)),
                )?;
                (t.lines, t.place, t.resynced)
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                self.seen = Some(now);
                self.read_ok();
                return Ok(Vec::new());
            }
            Err(e) => return Err(io::Error::new(e.kind(), named_error(&self.path, &e))),
        };
        let archive_moved = self.seen.as_ref().map(|s| &s.1) != Some(&now.1);
        let archived = if resynced || archive_moved {
            self.track.fresh(at(
                &self.archive,
                crate::follow::read_lines_with(&self.archive, self.open),
            )?)
        } else {
            Vec::new()
        };
        // Taken only if the files did not change while they were read: a
        // bring-back sizes a file before it writes it. Otherwise the next look asks again.
        if self.marks() != now {
            self.seen = None;
            self.moved.get_or_insert_with(clocks);
            return Ok(Vec::new());
        }
        let merged = merge(archived, lines);
        self.track.place = Some(place);
        self.track.note(&merged);
        self.seen = Some(now);
        self.read_ok();
        Ok(merged.into_iter().map(|l| l.raw).collect())
    }
}

impl Follow for Followed {
    fn announced(&mut self, raws: &[Vec<u8>]) {
        self.track.announce(raws);
    }

    fn knows(&self, raw: &[u8]) -> bool {
        self.track.knows(raw)
    }

    fn new_lines(&mut self) -> Vec<Vec<u8>> {
        let now = self.marks();
        if self.seen.as_ref() == Some(&now) {
            return Vec::new();
        }
        match self.look(now) {
            Ok(lines) => lines,
            Err(e) => {
                self.fail(e.to_string());
                self.seen = None;
                Vec::new()
            }
        }
    }

    fn lost(&mut self) -> bool {
        std::mem::take(&mut self.lost_flag)
    }

    fn trouble(&self) -> Option<Trouble> {
        self.trouble.clone().or_else(|| {
            self.moved.map(|(since, wall)| Trouble {
                reason: format!(
                    "{}: its mail kept changing while it was read",
                    self.path.display()
                ),
                since,
                wall,
            })
        })
    }
}

/// Whether a file's last byte is not a newline: a line a writer has not finished
/// (or one that lost its newline). An absent or empty file is not.
fn ends_unterminated(path: &Path) -> io::Result<bool> {
    let f = match File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e),
    };
    let len = f.metadata()?.len();
    if len == 0 {
        return Ok(false);
    }
    let mut last = [0u8];
    f.read_exact_at(&mut last, len - 1)?;
    Ok(last[0] != b'\n')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn follows_appends_and_survives_a_shrink() {
        let d = std::env::temp_dir().join(format!("cel-watch-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let p = d.join("w.jsonl");
        std::fs::write(&p, "old\n").unwrap();
        let mut f = Files::open(&d).follow("w");
        let mut h = std::fs::OpenOptions::new().append(true).open(&p).unwrap();
        use std::io::Write;
        h.write_all(b"one\ntw").unwrap();
        assert_eq!(f.new_lines(), vec![b"one".to_vec()]);
        h.write_all(b"o\n").unwrap();
        assert_eq!(f.new_lines(), vec![b"two".to_vec()]);
        std::fs::OpenOptions::new()
            .write(true)
            .truncate(true)
            .open(&p)
            .unwrap();
        assert!(f.new_lines().is_empty());
        h.write_all(b"three\n").unwrap();
        assert_eq!(f.new_lines(), vec![b"three".to_vec()]);
        std::fs::remove_dir_all(d).unwrap();
    }

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("cel-mbs-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn only_hold_finishes_an_interrupted_migration() {
        let d = tmp("left");
        let mb = Files::open(&d);
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\",\"to\":\"old\"}\n").unwrap();
        let bak = d.join("bak");
        std::fs::create_dir_all(&bak).unwrap();
        std::fs::copy(d.join("w.jsonl"), bak.join("w.jsonl")).unwrap();
        let map = Value::obj([("old", Value::str("new"))]);
        journal::write_pending(&d, "w", &map, &bak).unwrap();
        drop(mb.hold_as_left("w").unwrap());
        assert!(mb.interrupted("w"));
        drop(mb.hold("w").unwrap());
        assert!(!mb.interrupted("w"));
        assert!(String::from_utf8(mb.bytes("w").unwrap())
            .unwrap()
            .contains("\"to\":\"new\""));
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_cursor_put_reads_back_and_is_listed() {
        let d = tmp("cursor");
        let mb = Files::open(&d);
        assert!(mb.cursor("w", "a", Some("b")).unwrap().is_none());
        mb.hold("w")
            .unwrap()
            .put_cursor("a", Some("b"), "7")
            .unwrap();
        mb.hold("w").unwrap().put_cursor("a", None, "5").unwrap();
        assert_eq!(mb.cursor("w", "a", Some("b")).unwrap().unwrap().mark, "7");
        assert_eq!(mb.cursors("w").unwrap(), ["a.b", "a"]); // file name order
        std::fs::remove_dir_all(d).unwrap();
    }

    /// A mailbox double that keeps the lines it is given. It refuses a line
    /// holding "bad" as invalid data, as the store refuses a line it cannot read;
    /// with `broken` set, every append fails for another reason.
    struct Double {
        kept: std::cell::RefCell<Vec<String>>,
        broken: bool,
    }

    impl Held for Double {
        fn load(&self) -> io::Result<Scan> {
            Ok(Scan::default())
        }
        fn append(&self, lines: &str) -> io::Result<()> {
            if self.broken {
                return Err(io::Error::other("disk full"));
            }
            if lines.contains("bad") {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "not kept"));
            }
            self.kept
                .borrow_mut()
                .extend(lines.split('\n').map(str::to_string));
            Ok(())
        }
        fn rewrite(&self, _: &[u8]) -> io::Result<()> {
            Err(io::Error::other("not used by this test"))
        }
        fn archive(&self, _: &[u8]) -> io::Result<()> {
            Err(io::Error::other("not used by this test"))
        }
        fn put_cursor(&self, _: &str, _: Option<&str>, _: &str) -> io::Result<()> {
            Err(io::Error::other("not used by this test"))
        }
        fn finish_interrupted(&self) -> io::Result<()> {
            Err(io::Error::other("not used by this test"))
        }
        fn migrate(&self, _: &Value) -> io::Result<PathBuf> {
            Err(io::Error::other("not used by this test"))
        }
    }

    #[test]
    fn a_refused_line_does_not_hold_back_the_good_ones() {
        let h = Double {
            kept: Default::default(),
            broken: false,
        };
        let batch: Vec<String> = [
            "{\"id\":\"1\"}",
            "{\"id\":\"2\",\"m\":\"bad\"}",
            "{\"id\":\"3\"}",
        ]
        .map(String::from)
        .to_vec();
        let refused = append_batch(&h, &batch).unwrap();
        assert_eq!(refused.len(), 1);
        assert_eq!(refused[0].0, 1, "the second line is the one refused");
        assert_eq!(
            *h.kept.borrow(),
            ["{\"id\":\"1\"}", "{\"id\":\"3\"}"],
            "the good lines are kept, in order"
        );
    }

    #[test]
    fn a_failure_that_is_not_a_refusal_is_returned_whole() {
        let h = Double {
            kept: Default::default(),
            broken: true,
        };
        let batch = vec!["{\"id\":\"1\"}".to_string(), "{\"id\":\"2\"}".to_string()];
        assert!(append_batch(&h, &batch).is_err());
        assert!(
            h.kept.borrow().is_empty(),
            "nothing is kept line by line either"
        );
    }

    #[test]
    fn a_null_line_is_no_record_but_is_seen() {
        let d = tmp("null");
        let mb = Files::open(&d);
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\nnull\n").unwrap();
        let s = mb.look("w").unwrap().unwrap();
        assert_eq!(s.entries.len(), 1);
        assert!(s.null_line);
        assert!(mb.look("none").unwrap().is_none());
        assert!(!mb.exists("none"));
        std::fs::remove_dir_all(d).unwrap();
    }
}
