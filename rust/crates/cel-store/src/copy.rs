//! `cel store copy` and `cel store restore`: a copy of each store that is in
//! charge of its workspace's mail, and the way back when a store is damaged or
//! gone.
//!
//! THE COPY is `<inbox>/copies/<ws>.db`, one whole file (no log beside it, so it
//! can be moved by itself), taken with SQLite's own backup from one moment of the
//! store: a file copy would miss the mail that is still in the store's log. It is
//! checked before it takes the last one's place, so a store that is damaged keeps
//! its last good copy. A store that has not changed since its copy is not copied
//! again: the file's time is then set to now, so it is always when the copy was last
//! seen to be the store's, and the copy itself says when it was taken ([`standing`]).
//! One that fails leaves `<inbox>/copies/<ws>.failed` with the reason, until one works.
//!
//! A COPY OF EACH DAY, `<inbox>/copies/<date>/<ws>.db`, is kept for a week: the first
//! of that day. The last copy guards against a damaged file, not against a fault of
//! cel's that loses mail and leaves the store whole. No restore uses these: a person
//! reads the mail out of one with `cel store export --from <inbox>/copies/<date>`.
//!
//! A COPY IS OF THIS SWITCH, never of an earlier one: a switch removes whatever
//! copy there is before the store takes charge ([`forget`]), and takes the first
//! one itself. Otherwise a restore could put back mail from before a bring-back.
//!
//! THE RESTORE replaces a store only when it can show that the store is damaged
//! ([`State`]). One that reads whole, one that is only busy or that another version
//! of cel wrote, and mail that the files hold are left alone. What it replaces is
//! kept beside the copy, under a name the new store records before anything is
//! touched, so a restore that was stopped goes on with that name. It holds the workspace's locks for its whole run, and
//! while the old store is gone and the new one is not there yet its mail reads as
//! refused, not as empty ([`crate::holder`], state 2), so a kill anywhere is
//! finished by running it again. The table of kill points is in the tests.

use crate::db::{self, IoExt, Store};
use crate::holder::{holder, holder_by, sealed, Holder};
use crate::switch::{fails, kill_at, reconcile_held, Locks};
use cel_format::time::{epoch_secs, iso_local, iso_now, iso_utc};
use rusqlite::backup::{Backup, StepResult};
use rusqlite::ErrorCode::{DatabaseCorrupt, NotADatabase};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

/// How long a copy waits for a switch, a bring-back or a restore of the workspace.
const TURN: Duration = Duration::from_secs(10);

/// The copy of `ws`'s store.
pub fn copy_file(dir: &Path, ws: &str) -> PathBuf {
    dir.join("copies").join(format!("{ws}.db"))
}

/// How many days before today keep their copy.
const DAYS: i64 = 7;

/// The day that was `ago` days ago on this box, `2026-12-26`.
fn day(ago: i64) -> String {
    iso_local(epoch_secs() - ago * 86_400)[..10].to_string()
}

/// Keeps the copy of `ws` as today's, unless today has one or there is none now (a
/// bring-back took it away). The next copy takes the place of `<ws>.db` and never
/// writes into it, so a second name is all it needs.
fn keep_for_today(dir: &Path, ws: &str) -> io::Result<()> {
    let copies = dir.join("copies");
    let folder = copies.join(day(0));
    let to = folder.join(format!("{ws}.db"));
    let copy = copy_file(dir, ws);
    if to.symlink_metadata().is_ok() || copy.symlink_metadata().is_err() {
        return Ok(());
    }
    make_folder(&folder)?;
    fs::hard_link(copy, &to).map_err(|e| at(&to, e))?;
    sync_folder(&folder)?;
    sync_folder(&copies)
}

/// The days that have a copy of `ws`, each with that file.
fn days_of(dir: &Path, ws: &str) -> io::Result<Vec<(String, PathBuf)>> {
    let copies = dir.join("copies");
    let entries = match fs::read_dir(&copies) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        r => r.map_err(|e| at(&copies, e))?,
    };
    let mut v = Vec::new();
    for e in entries {
        let e = e.map_err(|e| at(&copies, e))?;
        let file = e.path().join(format!("{ws}.db"));
        if let Some(day) = e.file_name().to_str().filter(|n| is_day(n)) {
            if file.symlink_metadata().is_ok() {
                v.push((day.to_string(), file));
            }
        }
    }
    Ok(v)
}

/// Whether `ws` has a copy of any day.
pub(crate) fn has_days(dir: &Path, ws: &str) -> bool {
    days_of(dir, ws).is_ok_and(|v| !v.is_empty())
}

/// Removes the copies of `ws` of the days before those kept. Only after today's was
/// taken: a store that cannot be copied keeps the ones it has, however old.
fn drop_old_days(dir: &Path, ws: &str) -> io::Result<()> {
    let oldest = day(DAYS);
    for (day, file) in days_of(dir, ws)? {
        if day < oldest {
            remove(&file)?;
            // It stays while anything else is in it.
            let _ = fs::remove_dir(file.parent().unwrap_or(dir));
        }
    }
    Ok(())
}

fn is_day(name: &str) -> bool {
    name.len() == 10
        && name.bytes().enumerate().all(|(i, b)| match i {
            4 | 7 => b == b'-',
            _ => b.is_ascii_digit(),
        })
}

fn make_folder(p: &Path) -> io::Result<()> {
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(p)
        .map_err(|e| at(p, e))
}

/// What a store file has beside it: SQLite's log and shared memory, and the
/// journal of one that keeps no log.
const BESIDE: [&str; 3] = ["-wal", "-shm", "-journal"];

fn beside(p: &Path, suffix: &str) -> PathBuf {
    PathBuf::from(format!("{}{suffix}", p.display()))
}

/// Removes a file this module made, and what SQLite left beside it.
fn remove(p: &Path) -> io::Result<()> {
    for suffix in ["", BESIDE[0], BESIDE[1], BESIDE[2]] {
        gone(&beside(p, suffix))?;
    }
    Ok(())
}

fn gone(p: &Path) -> io::Result<()> {
    match fs::remove_file(p) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => Err(at(p, e)),
        _ => Ok(()),
    }
}

fn at(p: &Path, e: io::Error) -> io::Error {
    io::Error::new(e.kind(), format!("{}: {e}", p.display()))
}

fn sync_folder(p: &Path) -> io::Result<()> {
    File::open(p)
        .and_then(|d| d.sync_all())
        .map_err(|e| at(p, e))
}

/// What a store holds, counted in one moment: a copy must hold the same.
#[derive(Debug, PartialEq, Eq)]
struct Holds {
    lines: i64,
    last: i64,
    archived: i64,
    cursors: i64,
    revision: Option<String>,
}

impl Holds {
    fn of(c: &Connection) -> io::Result<Holds> {
        let n = |sql: &str| c.query_row(sql, [], |r| r.get::<_, i64>(0)).io();
        Ok(Holds {
            lines: n("SELECT COUNT(*) FROM mail")?,
            last: n("SELECT COALESCE(MAX(seq), 0) FROM mail")?,
            archived: n("SELECT COUNT(*) FROM mail_archive")?,
            cursors: n("SELECT COUNT(*) FROM cursor")?,
            revision: db::meta_get(c, "rev")?,
        })
    }
}

/// SQLite's own check of every page, index and rule of a store: None when it is
/// whole, else the first thing wrong.
fn wrong(c: &Connection) -> rusqlite::Result<Option<String>> {
    let said: String = c.query_row("PRAGMA integrity_check(1)", [], |r| r.get(0))?;
    Ok((said != "ok").then_some(said))
}

/// The state of a store's file and of its log. Every change of the store changes
/// one of them, and one that was slow to be shown changes the log's again
/// ([`db::shown_late`]).
fn stamp(store: &Store, ws: &str) -> String {
    ["", BESIDE[0]]
        .map(|s| match fs::metadata(beside(&store.file(ws), s)) {
            Ok(m) => format!("{}:{}:{}.{}", m.ino(), m.len(), m.mtime(), m.mtime_nsec()),
            Err(_) => "-".to_string(),
        })
        .join(" ")
}

/// A copy as it says of itself: the state of the store it was taken from, and when.
struct Copy {
    of: String,
    when: String,
}

/// The copy at `path`, when it is there, is `ws`'s, and is whole.
fn read_copy(path: &Path, ws: &str) -> io::Result<Copy> {
    let bad = |why: String| io::Error::other(format!("{}: {why}", path.display()));
    fs::metadata(path).map_err(|e| at(path, e))?;
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let c = Connection::open_with_flags(path, flags).map_err(|e| bad(e.to_string()))?;
    if let Some(why) = wrong(&c).map_err(|e| bad(e.to_string()))? {
        return Err(bad(why));
    }
    db::check_schema(&c, ws, path)?;
    let said = |key: &str| {
        db::naming(path, db::meta_get(&c, key))?.ok_or_else(|| bad(format!("it has no {key}")))
    };
    if !db::naming(path, db::in_charge(&c))? {
        return Err(bad("the store it was taken from was not in charge".into()));
    }
    Ok(Copy {
        of: said("copy:of")?,
        when: said("copy:at")?,
    })
}

/// Why the last copy of `ws` failed. There is none once a copy works.
fn failed_file(dir: &Path, ws: &str) -> PathBuf {
    dir.join("copies").join(format!("{ws}.failed"))
}

/// Keeps why a copy failed. Where not even this can be written (a full disk) the
/// steward has told root all the same, and the last check grows old.
fn note_failed(dir: &Path, ws: &str, why: &str) {
    let _ = make_folder(&dir.join("copies"));
    let _ = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .mode(0o600)
        .open(failed_file(dir, ws))
        .and_then(|mut f| f.write_all(why.as_bytes()));
}

/// How old a check of a copy may be, in seconds. The steward makes one every hour.
const LATE: i64 = 2 * 3600;

/// What a person should know of the copy of `ws`: whether all is well, and a line
/// with when it was last checked against the store and when it last changed. A quiet
/// store has an old copy, and that is right; an old check is not, nor is a copy that
/// failed since. None when the files hold the mail and can take more.
pub fn standing(dir: &Path, ws: &str) -> Option<(bool, String)> {
    match holder(dir, ws) {
        Ok(Holder::Store) => {}
        Ok(Holder::Files) if sealed(dir, ws).unwrap_or(false) => {
            return Some((
                false,
                format!("{ws}: a switch of its mail is under way or stopped: its files are sealed and its store is not in charge - cel store switch {ws} starts it again, cel store back {ws} makes the files writable"),
            ))
        }
        Ok(Holder::Files) => return None,
        Err(e) => return Some((false, format!("{ws}: its mail store cannot be read: {e}"))),
    }
    if let Ok(why) = fs::read_to_string(failed_file(dir, ws)) {
        return Some((
            false,
            format!(
                "{ws}: its mail store could not be copied: {why} - cel store copy {ws} tries again"
            ),
        ));
    }
    let path = copy_file(dir, ws);
    let checked = fs::metadata(&path).map(|m| m.mtime());
    let (copy, checked) = match (read_copy(&path, ws), checked) {
        (Ok(c), Ok(t)) => (c, t),
        (Err(e), _) | (_, Err(e)) => {
            return Some((
                false,
                format!("{ws}: there is no good copy of its mail store: {e} - cel store copy {ws} takes one, or says why it cannot"),
            ))
        }
    };
    let line = format!(
        "{ws}: the copy of its mail store was checked at {}, and last changed at {}",
        iso_local(checked),
        copy.when
    );
    let age = epoch_secs() - checked;
    if age <= LATE {
        return Some((true, line));
    }
    Some((
        false,
        format!("{line} - that check is {} h old, and the steward makes one every hour: cel store copy {ws} makes it now, or says why it cannot", age / 3600),
    ))
}

/// Removes the copy of `ws`, before a switch puts the store in charge: what is
/// there is of an earlier switch.
pub(crate) fn forget(dir: &Path, ws: &str) -> io::Result<()> {
    gone(&failed_file(dir, ws))?;
    let p = copy_file(dir, ws);
    if p.symlink_metadata().is_err() {
        return Ok(());
    }
    remove(&p)?;
    sync_folder(&dir.join("copies"))
}

/// What `cel store copy` did, workspace by workspace.
#[derive(Default)]
pub struct Copied {
    pub lines: Vec<String>,
    pub failed: Vec<String>,
    /// What went wrong with the copies of the days, of a store that was copied.
    pub days: Vec<String>,
}

/// Copies every store that is in charge, or those of `only`. One that cannot be
/// copied does not stop the others.
pub fn copy_all(dir: &Path, only: &[String]) -> io::Result<Copied> {
    let mut out = Copied::default();
    let names = match only {
        [] => Store::at(dir).names()?,
        some => some.to_vec(),
    };
    for ws in names {
        match copy(dir, &ws) {
            Ok(Some(line)) => {
                out.lines.push(line);
                // Of a store that had not changed too: one that nobody writes to
                // would have none left after a week.
                let days = keep_for_today(dir, &ws).and_then(|()| drop_old_days(dir, &ws));
                if let Err(e) = days {
                    out.days.push(format!("{ws}: copied, but not its copy of the day, or an old one was not removed: {e}"));
                }
            }
            Ok(None) if only.is_empty() => {}
            Ok(None) => out
                .lines
                .push(format!("{ws}: the files hold its mail - no store to copy")),
            Err(e) => {
                let kept = match read_copy(&copy_file(dir, &ws), &ws) {
                    Ok(c) => format!("the copy of {} is kept", c.when),
                    Err(_) => "there is no good copy of it".to_string(),
                };
                note_failed(dir, &ws, &format!("{e} - {kept}"));
                out.failed.push(format!("{ws}: {e} - {kept}"));
            }
        }
    }
    Ok(out)
}

/// Copies the store of `ws`: None when the files hold its mail.
///
/// The store is read as a single read is: a writer that is frozen does not stop
/// the copy, which then holds the mail as it is shown, and the next one the rest.
fn copy(dir: &Path, ws: &str) -> io::Result<Option<String>> {
    let store = Store::for_single_reads(dir);
    if holder_by(&store, ws)? != Holder::Store {
        return Ok(None);
    }
    // A switch, a bring-back and a restore hold this lock; a send does not.
    let Some(_turn) = store.import_lock_within(ws, TURN)? else {
        return Err(io::Error::other(
            "a switch, a bring-back or a restore of it is under way",
        ));
    };
    if holder_by(&store, ws)? != Holder::Store {
        return Ok(None);
    }
    copy_held(&store, ws).map(Some)
}

/// [`copy`] for one that holds the workspace's import lock, of a store in charge.
pub(crate) fn copy_held(store: &Store, ws: &str) -> io::Result<String> {
    let path = copy_file(store.dir(), ws);
    // Taken before the store is read: a change that comes meanwhile is copied
    // again the next time, and none is passed over.
    let of = stamp(store, ws);
    if let Ok(c) = read_copy(&path, ws) {
        if c.of == of {
            File::open(&path)
                .and_then(|f| f.set_modified(SystemTime::now()))
                .map_err(|e| at(&path, e))?;
            gone(&failed_file(store.dir(), ws))?;
            return Ok(format!("{ws}: not changed since its copy of {}", c.when));
        }
    }
    let folder = store.dir().join("copies");
    make_folder(&folder)?;
    let new = folder.join(format!(".{ws}.new"));
    let done = take(store, ws, &new, &of);
    let lines = match done {
        Ok(n) => n,
        Err(e) => {
            let _ = remove(&new);
            return Err(e);
        }
    };
    kill_at("copy-made");
    fs::rename(&new, &path).map_err(|e| at(&path, e))?;
    sync_folder(&folder)?;
    // The store is whole: a restore that was stopped is not to be gone on with, and
    // the name in what it left is of a store that was there before this one.
    remove(&beside_new(store.dir(), ws))?;
    gone(&failed_file(store.dir(), ws))?;
    Ok(format!("{ws}: copied, {lines} lines"))
}

/// Makes `new` a copy of the store as it is in one moment, checked and on the disk.
/// Returns how many lines of mail it holds.
fn take(store: &Store, ws: &str, new: &Path, of: &str) -> io::Result<i64> {
    let from = store.file(ws);
    remove(new)?;
    make(new)?;
    let src = store
        .open_read(ws)?
        .ok_or_else(|| io::Error::other(format!("{}: it is empty", from.display())))?;
    let mut dst = Connection::open_with_flags(new, db::rw_flags()).io()?;
    let holds = db::naming(&from, pages(&src, &mut dst))?;
    drop(src);
    db::naming(new, sign(&dst, of))?;
    // The pages are the store's own, so what is wrong with them is the store's.
    if let Some(why) = db::naming(&from, wrong(&dst).io())? {
        return Err(io::Error::other(format!("{}: {why}", from.display())));
    }
    if db::naming(new, Holds::of(&dst))? != holds {
        return Err(io::Error::other(format!(
            "{}: its copy does not hold the same mail",
            from.display()
        )));
    }
    drop(dst);
    File::open(new).and_then(|f| f.sync_all())?;
    Ok(holds.lines)
}

/// Copies every page of `src`. One read of it: what is counted is what is copied.
fn pages(src: &Connection, dst: &mut Connection) -> io::Result<Holds> {
    src.execute_batch("BEGIN").io()?;
    let holds = Holds::of(src)?;
    match Backup::new(src, dst).and_then(|b| b.step(-1)).io()? {
        StepResult::Done => Ok(holds),
        _ => Err(io::Error::other("the store is busy, and was not copied")),
    }
}

/// A copy keeps no log, so that it is one file, and says what it is a copy of.
fn sign(dst: &Connection, of: &str) -> io::Result<()> {
    dst.execute_batch("PRAGMA journal_mode = DELETE; PRAGMA synchronous = FULL; BEGIN")
        .io()?;
    dst.execute("DELETE FROM meta WHERE key = 'restore:kept'", [])
        .io()?;
    db::meta_put(dst, "copy:of", of)?;
    db::meta_put(dst, "copy:at", &iso_now())?;
    dst.execute_batch("COMMIT").io()
}

/// Makes the empty file `p`, its owner's alone before anything is in it.
fn make(p: &Path) -> io::Result<File> {
    OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(p)
        .map_err(|e| at(p, e))
}

/// What a restore finds in a store's place.
enum State {
    /// It reads whole, and the store is in charge.
    Whole,
    /// It is not in charge: the files hold the mail (a switch that stopped).
    Files,
    /// Why it cannot be used, which no later try would change.
    Damaged(String),
    /// Why it was not read now. It may be whole: it is not replaced.
    Unknown(String),
}

/// What is in the store's place. Damage is believed only when it is there twice and
/// the files read whole from the disk in between: a single read that fails looks the
/// same to SQLite as a page that is wrong.
fn state(store: &Store, ws: &str) -> State {
    let first = if fails("restore-read") {
        State::Damaged("database disk image is malformed".into())
    } else {
        look(store, ws)
    };
    let why = match first {
        State::Damaged(why) => why,
        other => return other,
    };
    for suffix in ["", "-wal"] {
        let p = beside(&store.file(ws), suffix);
        match File::open(&p).and_then(|mut f| io::copy(&mut f, &mut io::sink())) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => {
                return State::Unknown(format!("it cannot be read from the disk ({e})"))
            }
            _ => {}
        }
    }
    match look(store, ws) {
        State::Damaged(_) => State::Damaged(why),
        other => other,
    }
}

fn look(store: &Store, ws: &str) -> State {
    let path = store.file(ws);
    match (fs::symlink_metadata(&path), fs::metadata(&path)) {
        (Err(e), _) if e.kind() == io::ErrorKind::NotFound => {
            return State::Damaged("it is gone".into())
        }
        (Ok(_), Err(e)) if e.kind() == io::ErrorKind::NotFound => {
            return State::Unknown("it is a link, and what it names is not there".into())
        }
        (Err(e), _) | (_, Err(e)) => return State::Unknown(e.to_string()),
        // Not opened: SQLite deletes a log that lies beside an empty database.
        (_, Ok(m)) if m.len() == 0 => return State::Damaged("it is empty".into()),
        _ => {}
    }
    let asked = (|| -> rusqlite::Result<State> {
        let c = store.open_file(ws)?;
        let version = c.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))?;
        // Asked first: a page that says a wrong version is damage, a newer cel is not.
        if let Some(why) = wrong(&c)? {
            return Ok(State::Damaged(why));
        }
        if version == 0 {
            return Ok(State::Damaged("it is empty (no schema)".into()));
        }
        if version != db::SCHEMA_VERSION {
            return Ok(State::Unknown(format!(
                "its schema is version {version}, and this cel reads version {}",
                db::SCHEMA_VERSION
            )));
        }
        let meta = |key: &str| {
            c.query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| {
                r.get::<_, String>(0)
            })
            .optional()
        };
        let name = meta("name")?.unwrap_or_default();
        if name != ws {
            return Ok(State::Unknown(format!(
                "it is a whole store, of the workspace '{name}'"
            )));
        }
        Ok(
            match (meta("authority")?.as_deref(), meta("import:mail")?) {
                (Some("store"), _) => State::Whole,
                (_, Some(_)) => State::Files,
                _ => State::Unknown("it is a whole store with no record of its files".into()),
            },
        )
    })();
    asked.unwrap_or_else(|e| match e.sqlite_error_code() {
        Some(DatabaseCorrupt | NotADatabase) => State::Damaged(e.to_string()),
        _ => State::Unknown(db::words(&e)),
    })
}

/// `cel store restore <ws>`: puts the store's last copy in its place, when the
/// store is damaged or gone. `Ok(Err)` is a refusal: nothing was changed.
pub fn restore(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let store = Store::at(dir);
    let (path, copy) = (store.file(ws), copy_file(dir, ws));
    // Asked before any lock, which would make files for a name nobody holds.
    let not_sealed = format!(
        "{ws}: its files are not sealed, so they hold its mail, not the store - nothing was changed"
    );
    if !sealed(dir, ws)? {
        return Ok(Err(not_sealed));
    }
    if copy.symlink_metadata().is_err() {
        return Ok(Err(format!(
            "{ws}: there is no copy of its store ({}) - nothing was changed",
            copy.display()
        )));
    }
    let _locks = Locks::take(&store, dir, ws)?;
    if !sealed(dir, ws)? {
        return Ok(Err(not_sealed));
    }
    let why = match state(&store, ws) {
        State::Damaged(why) => why,
        State::Whole => {
            return Ok(Err(format!(
                "{ws}: its store reads whole - nothing was changed"
            )))
        }
        State::Files => return Ok(Err(format!(
            "{ws}: its store is not in charge, the files hold its mail - nothing was changed"
        ))),
        State::Unknown(why) => {
            return Ok(Err(format!(
                "{}: {why} - that is not taken for damage, and nothing was changed. If you know that it is, move the file away and run this again",
                path.display()
            )))
        }
    };
    // The new store is made whole beside the old one before that is touched.
    let taken = match read_copy(&copy, ws) {
        Ok(c) => c,
        Err(e) => return Ok(Err(format!("{e} - nothing was changed"))),
    };
    let new = beside_new(dir, ws);
    let old = kept_as(dir, ws, &path, &new);
    let made = ready(&copy, &new, &old);
    let lines = match made {
        Ok(n) => n,
        Err(e) => {
            let _ = remove(&new);
            return Err(e);
        }
    };
    kill_at("restore-made");
    keep(&path, &old)?;
    kill_at("restore-kept");
    // The database first: without it the mail is refused. Its log goes before the
    // new one comes, or SQLite would play the old log into it.
    gone(&path)?;
    sync_folder(dir)?;
    kill_at("restore-removed");
    remove(&path)?;
    sync_folder(dir)?;
    kill_at("restore-cleared");
    fs::rename(&new, &path).map_err(|e| at(&path, e))?;
    sync_folder(dir)?;
    kill_at("restored-copy");
    // Late lines that came after the copy are in the sealed files still.
    let late = match reconcile_held(dir, &store, ws, false) {
        Ok(Ok(said)) => said,
        Ok(Err(why)) => format!("{ws}: late lines were NOT looked for: {why}"),
        Err(e) => format!("{ws}: late lines were NOT looked for: {e}"),
    };
    let kept = ["", "-wal"]
        .map(|s| beside(&old, s))
        .iter()
        .find(|p| p.symlink_metadata().is_ok())
        .map_or_else(String::new, |p| {
            format!("\nKept, as it was: {}", p.display())
        });
    Ok(Ok(format!(
        "{ws}: restored from its copy of {when} - {lines} lines. The store that was there: {why}\nPlaces read since that copy are lost, so mail read since can be told again.\n{}{kept}\n{late}",
        newer(&old, &copy, &taken.when),
        when = taken.when
    )))
}

/// Where a restore makes the new store of `ws`, beside the one it takes the place of.
fn beside_new(dir: &Path, ws: &str) -> PathBuf {
    dir.join(format!(".{ws}.restore"))
}

/// How many of the messages a restore loses it names one by one.
const NAMED: usize = 20;

fn lost(when: &str) -> String {
    format!("What mail came after the copy can no longer be read: ask those who sent some since {when}.")
}

/// The mail that the store kept at `old` has and `copy` has not, as far as it can
/// still be read. A restore loses it, and a person may take it from that file.
fn newer(old: &Path, copy: &Path, when: &str) -> String {
    // An empty one is not opened, as in [`look`].
    if fs::metadata(old).is_ok_and(|m| m.len() == 0) {
        return lost(when);
    }
    let mut found: Vec<String> = Vec::new();
    let read = (|| -> rusqlite::Result<()> {
        let last: i64 = Connection::open_with_flags(copy, OpenFlags::SQLITE_OPEN_READ_ONLY)?
            .query_row("SELECT COALESCE(MAX(seq), 0) FROM mail", [], |r| r.get(0))?;
        let c = db::open_path(old)?;
        let mut st = c.prepare(
            "SELECT id, from_, to_, kind FROM mail WHERE rec = 1 AND seq > ?1 ORDER BY seq",
        )?;
        let mut rows = st.query([last])?;
        while let Some(r) = rows.next()? {
            let s = |i| -> rusqlite::Result<String> {
                Ok(r.get::<_, Option<String>>(i)?.unwrap_or_else(|| "?".into()))
            };
            found.push(format!("  {} {} -> {} [{}]", s(0)?, s(1)?, s(2)?, s(3)?));
        }
        Ok(())
    })();
    let _ = gone(&beside(old, "-shm"));
    let n = found.len();
    let more = match read {
        Ok(()) if n == 0 => return "No mail in it was newer than the copy.".into(),
        Err(_) if n == 0 => return lost(when),
        Ok(()) => "",
        Err(_) => ", and there may be more that can no longer be read",
    };
    if n > NAMED {
        found.truncate(NAMED);
        found.push(format!("  and {} more", n - NAMED));
    }
    format!(
        "LOST with it: {n} message{} newer than the copy{more}. What is named here is still in the file that is kept:\n{}",
        if n == 1 { "" } else { "s" },
        found.join("\n")
    )
}

/// Makes `new` the store that `copy` is a copy of, on the disk and one whole file. It
/// records that what it takes the place of is kept as `old`. Returns how many lines of
/// mail it holds.
fn ready(copy: &Path, new: &Path, old: &Path) -> io::Result<i64> {
    remove(new)?;
    let mut from = File::open(copy).map_err(|e| at(copy, e))?;
    io::copy(&mut from, &mut make(new)?).map_err(|e| at(new, e))?;
    kill_at("restore-begun");
    let c = Connection::open_with_flags(new, db::rw_flags()).io()?;
    c.execute_batch("PRAGMA synchronous = FULL").io()?;
    c.execute("DELETE FROM meta WHERE key IN ('copy:of', 'copy:at')", [])
        .io()?;
    let name = old.file_name().unwrap_or_default().to_string_lossy();
    db::meta_put(&c, "restore:kept", &name)?;
    let lines = Holds::of(&c)?.lines;
    if let Some(why) = wrong(&c).io()? {
        return Err(io::Error::other(format!("{}: {why}", new.display())));
    }
    // As every store is kept. The last to close moves the log into the file.
    c.execute_batch("PRAGMA journal_mode = WAL").io()?;
    c.close().map_err(|(_, e)| io::Error::other(e))?;
    for suffix in BESIDE {
        gone(&beside(new, suffix))?;
    }
    File::open(new).and_then(|f| f.sync_all())?;
    Ok(lines)
}

/// The name that what is in the store's place is kept under, beside the copy: the one
/// a restore that was stopped chose, which its new store `new` records, or a free one.
fn kept_as(dir: &Path, ws: &str, path: &Path, new: &Path) -> PathBuf {
    let folder = dir.join("copies");
    // Free, or already a second name of the file that is there now.
    let fits = |to: &PathBuf| {
        ["", "-wal"].iter().all(|s| {
            let is = |p: PathBuf| fs::symlink_metadata(p).ok().map(|m| (m.dev(), m.ino()));
            let (there, now) = (is(beside(to, s)), is(beside(path, s)));
            there.is_none() || now.is_none() || there == now
        })
    };
    let stopped = || {
        let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let c = Connection::open_with_flags(new, flags).ok()?;
        let name = db::meta_get(&c, "restore:kept").ok()??;
        Some(folder.join(name))
    };
    let when: String = iso_utc(epoch_secs())
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .collect();
    stopped().filter(fits).unwrap_or_else(|| {
        (0..)
            .map(|n| folder.join(format!("{ws}.damaged-{when}-{n}.db")))
            .find(|to| {
                ["", "-wal"]
                    .iter()
                    .all(|s| beside(to, s).symlink_metadata().is_err())
            })
            .expect("a name that is free")
    })
}

/// Gives the store and its log as they are the second name `to`, if they are there.
/// The log can hold mail that the copy does not.
fn keep(path: &Path, to: &Path) -> io::Result<()> {
    for suffix in ["", "-wal"] {
        let from = beside(path, suffix);
        match fs::hard_link(&from, beside(to, suffix)) {
            // no such file, or a restore that was stopped had kept it
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::NotFound | io::ErrorKind::AlreadyExists
                ) => {}
            Err(e) => return Err(at(&from, e)),
            Ok(()) => {}
        }
        kill_at("restore-half-kept");
    }
    sync_folder(to.parent().unwrap_or(Path::new(".")))
}
