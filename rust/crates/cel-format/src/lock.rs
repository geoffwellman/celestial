//! Locks are `flock(2)` on the file itself (std's `File::lock` is `flock` on
//! Linux), so a Rust holder and a bash `flock` holder exclude each other.

use std::fs::{File, OpenOptions, TryLockError};
use std::io;
use std::path::Path;
use std::thread::sleep;
use std::time::{Duration, Instant};

/// Opens (creating, mode 0666 less the umask, as a shell `>>` does) for
/// append. The parent directory is created first.
pub fn open_append(path: &Path) -> io::Result<File> {
    if let Some(d) = path.parent() {
        std::fs::create_dir_all(d)?;
    }
    OpenOptions::new().create(true).append(true).open(path)
}

/// Blocks until the exclusive lock is held.
pub fn lock(f: &File) -> io::Result<()> {
    f.lock()
}

/// One non-blocking try: true when the lock is now held.
pub fn try_lock(f: &File) -> io::Result<bool> {
    match f.try_lock() {
        Ok(()) => Ok(true),
        Err(TryLockError::WouldBlock) => Ok(false),
        Err(TryLockError::Error(e)) => Err(e),
    }
}

/// `flock -w <secs>`: tries until the lock is held or `wait` has passed.
pub fn lock_within(f: &File, wait: Duration) -> io::Result<bool> {
    let end = Instant::now() + wait;
    loop {
        if try_lock(f)? {
            return Ok(true);
        }
        if Instant::now() >= end {
            return Ok(false);
        }
        sleep(Duration::from_millis(10).min(end.saturating_duration_since(Instant::now())));
    }
}

/// Is anyone holding the lock on `path` right now? Asked by taking it for
/// an instant; false when the file cannot be opened.
pub fn is_held(path: &Path) -> bool {
    match OpenOptions::new().append(true).open(path) {
        Ok(f) => matches!(try_lock(&f), Ok(false)),
        Err(_) => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_second_open_file_description_is_excluded() {
        let d = std::env::temp_dir().join(format!("cel-lock-{}", std::process::id()));
        let p = d.join("m.jsonl");
        let a = open_append(&p).unwrap();
        lock(&a).unwrap();
        let b = open_append(&p).unwrap();
        assert!(!try_lock(&b).unwrap());
        assert!(is_held(&p));
        assert!(!lock_within(&b, Duration::from_millis(30)).unwrap());
        drop(a);
        // A sibling test spawning a process (time.rs runs `date`) can hold a
        // copy of `a`'s descriptor until its child execs, keeping the flock a
        // moment longer: wait for it rather than try once.
        assert!(lock_within(&b, Duration::from_secs(5)).unwrap());
        std::fs::remove_dir_all(d).unwrap();
    }
}
