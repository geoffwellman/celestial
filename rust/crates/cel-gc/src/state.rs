//! The gc state files `cel gc` and `cel pr land` (through `cel gc
//! retire-target`) both read-modify-write. ONE WRITER AT A TIME:
//! each runs its whole look-then-write under an exclusive flock on a sidecar
//! `<file>.lock`, and the new contents go to a private temp in the same
//! directory renamed over the file, so neither loses the other's update nor
//! reads a half-written one. A lock not had within CEL_GC_STATE_LOCK_WAIT
//! seconds (default 30; 0 does not wait) skips this update: the next attempt
//! redoes it. The lock's descriptor is close-on-exec, so nothing started
//! while it is held keeps it.

use std::collections::hash_map::RandomState;
use std::fs::{OpenOptions, TryLockError};
use std::hash::{BuildHasher, Hasher};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// `flock -w`'s wait: None when flock would refuse the value.
fn lock_wait() -> Option<Duration> {
    let w = std::env::var("CEL_GC_STATE_LOCK_WAIT")
        .ok()
        .filter(|w| !w.is_empty())
        .unwrap_or_else(|| "30".into());
    let s: f64 = w.parse().ok()?;
    (s.is_finite() && s >= 0.0).then(|| Duration::from_secs_f64(s))
}

/// Why an update was skipped. EVERY skip is said (`locked`), with which one it was: a skip that
/// is silent is a note that never lands, and the count that escalates a stuck retirement never
/// rises - it showed only as a test that sometimes found fewer keys than it wrote.
#[derive(Debug)]
pub(crate) enum Skip {
    /// the file has no parent directory
    NoDirectory,
    /// the directory the file belongs in cannot be made
    CreateDir(PathBuf, io::Error),
    /// CEL_GC_STATE_LOCK_WAIT is no wait flock would take
    BadWait(String),
    /// the lock was still held when the wait ran out
    Timeout(Duration),
    /// try_lock failed with something other than "held by another"
    TryLock(io::Error),
}

impl Skip {
    pub(crate) fn why(&self, file: &Path) -> String {
        let lock = format!("{}.lock", file.display());
        match self {
            Skip::NoDirectory => format!("{} has no directory to keep a lock in", file.display()),
            Skip::CreateDir(d, e) => format!("its directory {} cannot be made ({e})", d.display()),
            Skip::BadWait(w) => format!(
                "CEL_GC_STATE_LOCK_WAIT={w:?} is not a number of seconds, so the lock {lock} was not tried"
            ),
            Skip::Timeout(w) => format!(
                "the lock {lock} was held by another gc for the whole wait ({}s, CEL_GC_STATE_LOCK_WAIT)",
                w.as_secs_f64()
            ),
            Skip::TryLock(e) => format!("the lock {lock} could not be taken ({e}), not for being held"),
        }
    }
}

/// One take of the lock, `try_lock` being what asks it (a parameter so a failure that cannot be
/// forced on a real file can be tested): held by another waits and tries again until `wait` is
/// out; any other error ends it at once.
pub(crate) fn take_with(
    mut try_lock: impl FnMut() -> Result<(), TryLockError>,
    wait: Duration,
) -> Result<(), Skip> {
    let until = Instant::now() + wait;
    loop {
        match try_lock() {
            Ok(()) => return Ok(()),
            Err(TryLockError::WouldBlock) if Instant::now() < until => {
                std::thread::sleep(Duration::from_millis(20))
            }
            Err(TryLockError::WouldBlock) => return Err(Skip::Timeout(wait)),
            Err(TryLockError::Error(e)) => return Err(Skip::TryLock(e)),
        }
    }
}

/// `body` under the lock, or why it was not run. Err when the lock file cannot be opened, which
/// ended the bash sweep.
pub(crate) fn locked_why<T>(
    file: &Path,
    wait: Option<Duration>,
    wait_text: &str,
    body: impl FnOnce() -> T,
) -> io::Result<Result<T, Skip>> {
    let Some(dir) = file.parent() else {
        return Ok(Err(Skip::NoDirectory));
    };
    if let Err(e) = std::fs::create_dir_all(dir) {
        return Ok(Err(Skip::CreateDir(dir.to_path_buf(), e)));
    }
    let mut name = file.as_os_str().to_owned();
    name.push(".lock");
    let lock = OpenOptions::new()
        .append(true)
        .create(true)
        .open(PathBuf::from(name))?;
    let Some(w) = wait else {
        return Ok(Err(Skip::BadWait(wait_text.to_string())));
    };
    Ok(take_with(|| lock.try_lock(), w).map(|()| body()))
}

/// `_gc_state_locked <file> <body>`: `body` under the lock. Ok(None) when the
/// update is skipped (no directory, the lock not had in time, ...) - and every skip is SAID, with
/// which it was, here, whoever asked; Err when the lock file cannot be opened, which ended the
/// bash sweep (its caller says so).
pub(crate) fn locked<T>(file: &Path, body: impl FnOnce() -> T) -> io::Result<Option<T>> {
    let text = std::env::var("CEL_GC_STATE_LOCK_WAIT")
        .ok()
        .filter(|w| !w.is_empty())
        .unwrap_or_else(|| "30".into());
    match locked_why(file, lock_wait(), &text, body)? {
        Ok(t) => Ok(Some(t)),
        Err(skip) => {
            crate::sys::warn(&format!(
                "gc: {} is not updated this time: {} - the next attempt redoes it",
                file.display(),
                skip.why(file)
            ));
            Ok(None)
        }
    }
}

/// `mktemp`'s six characters.
pub(crate) fn suffix() -> String {
    const CS: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    let mut r = RandomState::new().build_hasher().finish();
    (0..6)
        .map(|_| {
            let c = CS[(r % CS.len() as u64) as usize] as char;
            r /= CS.len() as u64;
            c
        })
        .collect()
}

/// `_gc_state_write <file>`: `content` replaces the file by one rename from a
/// 0600 `.<name>.XXXXXX` beside it. Empty content is refused, as a failed
/// writer's empty output must never replace the file.
pub(crate) fn write(file: &Path, content: &str) -> bool {
    let (Some(dir), Some(name)) = (file.parent(), file.file_name()) else {
        return false;
    };
    let mut made = None;
    for _ in 0..100 {
        let tmp = dir.join(format!(".{}.{}", name.to_string_lossy(), suffix()));
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
        {
            Ok(f) => {
                made = Some((tmp, f));
                break;
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(_) => return false,
        }
    }
    let Some((tmp, mut f)) = made else {
        return false;
    };
    let ok = !content.is_empty()
        && f.write_all(content.as_bytes()).is_ok()
        && std::fs::rename(&tmp, file).is_ok();
    if !ok {
        let _ = std::fs::remove_file(&tmp);
    }
    ok
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn write_replaces_by_rename_private_and_refuses_empty() {
        let d = std::env::temp_dir().join(format!("cel-gc-state-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let f = d.join("s.json");
        std::fs::write(&f, "old\n").unwrap();
        assert!(!write(&f, ""));
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "old\n");
        assert!(write(&f, "{}\n"));
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "{}\n");
        let mode = std::fs::metadata(&f).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        // no temp left beside it
        assert_eq!(std::fs::read_dir(&d).unwrap().count(), 1);
        assert_eq!(locked(&f, || 7).unwrap(), Some(7));
        assert!(d.join("s.json.lock").exists());
        std::fs::remove_dir_all(&d).unwrap();
    }

    /// Each way an update is skipped is its own, and names itself.
    #[test]
    fn every_skip_says_which_it_was() {
        let d = std::env::temp_dir().join(format!("cel-gc-skips-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        let f = d.join("s.json");
        let why = |r: io::Result<Result<i32, Skip>>| match r.unwrap() {
            Ok(_) => String::new(),
            Err(s) => s.why(&f),
        };
        // the lock is held (by another descriptor) for the whole wait: Timeout
        let held = OpenOptions::new()
            .append(true)
            .create(true)
            .open(d.join("s.json.lock"))
            .unwrap();
        held.lock().unwrap();
        let w = why(locked_why(
            &f,
            Some(Duration::from_millis(60)),
            "0.06",
            || 1,
        ));
        assert!(
            w.contains("held by another gc") && w.contains("0.06s"),
            "{w}"
        );
        held.unlock().unwrap();
        assert_eq!(
            locked_why(&f, Some(Duration::ZERO), "0", || 5)
                .unwrap()
                .unwrap(),
            5
        );
        // a wait flock would not take: BadWait, naming the value
        let w = why(locked_why(&f, None, "soon", || 1));
        assert!(w.contains("\"soon\"") && w.contains("was not tried"), "{w}");
        // a failure that is not "held": TryLock, at once (no waiting out the wait)
        let t = Instant::now();
        let r = take_with(
            || Err(TryLockError::Error(io::Error::from_raw_os_error(5))),
            Duration::from_secs(30),
        );
        assert!(t.elapsed() < Duration::from_secs(5));
        let w = r.unwrap_err().why(&f);
        assert!(
            w.contains("could not be taken") && w.contains("not for being held"),
            "{w}"
        );
        // a directory that cannot be made (its parent is a file): CreateDir
        std::fs::write(d.join("plain"), "x").unwrap();
        let w = why(locked_why(
            &d.join("plain/sub/x.json"),
            Some(Duration::ZERO),
            "0",
            || 1,
        ));
        assert!(w.contains("cannot be made"), "{w}");
        // no directory at all
        let w = why(locked_why(Path::new("/"), Some(Duration::ZERO), "0", || 1));
        assert!(w.contains("no directory"), "{w}");
        // a lock file that cannot be opened is an Err, not a silent skip
        std::fs::create_dir_all(d.join("t.json.lock")).unwrap();
        assert!(locked_why(&d.join("t.json"), Some(Duration::ZERO), "0", || 1).is_err());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn suffix_is_six_portable_characters() {
        let s = suffix();
        assert_eq!(s.len(), 6);
        assert!(s.bytes().all(|b| b.is_ascii_alphanumeric()));
    }
}
