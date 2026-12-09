//! The gc state files `cel gc` and `cel pr land` both read-modify-write
//! (lib/gc.sh `_gc_state_locked`, `_gc_state_write`). ONE WRITER AT A TIME:
//! each runs its whole look-then-write under an exclusive flock on a sidecar
//! `<file>.lock`, and the new contents go to a private temp in the same
//! directory renamed over the file, so neither loses the other's update nor
//! reads a half-written one. A lock not had within CEL_GC_STATE_LOCK_WAIT
//! seconds (default 30; 0 does not wait) skips this update: the next attempt
//! redoes it. The lock's descriptor is close-on-exec, so nothing started
//! while it is held keeps it.

use std::collections::hash_map::RandomState;
use std::fs::{File, OpenOptions, TryLockError};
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

fn take(lock: &File, wait: Duration) -> bool {
    let until = Instant::now() + wait;
    loop {
        match lock.try_lock() {
            Ok(()) => return true,
            Err(TryLockError::WouldBlock) if Instant::now() < until => {
                std::thread::sleep(Duration::from_millis(20))
            }
            Err(_) => return false,
        }
    }
}

/// `_gc_state_locked <file> <body>`: `body` under the lock. Ok(None) when the
/// update is skipped (no directory, the lock not had in time); Err when the
/// lock file cannot be opened, which ended the bash sweep.
pub(crate) fn locked<T>(file: &Path, body: impl FnOnce() -> T) -> io::Result<Option<T>> {
    let Some(dir) = file.parent() else {
        return Ok(None);
    };
    if std::fs::create_dir_all(dir).is_err() {
        return Ok(None);
    }
    let mut name = file.as_os_str().to_owned();
    name.push(".lock");
    let lock = OpenOptions::new()
        .append(true)
        .create(true)
        .open(PathBuf::from(name))?;
    match lock_wait() {
        Some(w) if take(&lock, w) => Ok(Some(body())),
        _ => Ok(None),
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

    #[test]
    fn suffix_is_six_portable_characters() {
        let s = suffix();
        assert_eq!(s.len(), 6);
        assert!(s.bytes().all(|b| b.is_ascii_alphanumeric()));
    }
}
