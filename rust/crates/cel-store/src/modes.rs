//! The modes of a workspace's files, and opening a file the store has closed.
//!
//! A switch closes the workspace's files to mode 000 once the store is in
//! charge, so that a script that opens one itself fails at once with "Permission
//! denied" instead of reading mail the store no longer keeps in it. Cel's own
//! readers still open those files (a reconcile, a bring-back, a verify), so they
//! go through [`open_read`], and every change of a file's mode goes through
//! [`set_mode`].
//!
//! A closed file is opened by giving it 0400 (its owner's read bit; the other
//! bits stay as they are), opening it, and putting its mode back at once. The
//! descriptor stays good after that. Two processes or threads that open at once
//! must not trip each other: one puts 000 back between another's chmod and its
//! open. So the window and every [`set_mode`] hold the folder's own flock, a lock
//! on the folder and not on a file in it. It is always the last lock taken: nothing
//! takes another lock while it is held, so no two locks wait on each other. A file
//! with an owner read bit is opened as it always was, without the lock.
//!
//! The folder's flock is not a file in the folder, and it is taken for a chmod and
//! an open only, a few microseconds. Every program that changes the mode of a
//! mailbox, archive or cursor goes through [`set_mode`], so no mode is put back over
//! a change made meanwhile: the mode a window restores is the one it found.

use crate::switch::kill_at;
use cel_format::lock;
use std::fs::{self, File, Permissions};
use std::io::{self, Read};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

/// Opens `path` for reading, however it is closed. The mode is the same after.
/// A missing file is `NotFound`, as a plain open says.
pub(crate) fn open_read(path: &Path) -> io::Result<File> {
    match File::open(path) {
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {}
        opened => return opened,
    }
    let _folder = folder_lock(path)?;
    let mode = mode_of(path)?;
    if mode & 0o400 != 0 {
        // Readable now: another open, or a back, has given it its mode meanwhile.
        return File::open(path);
    }
    fs::set_permissions(path, Permissions::from_mode(mode | 0o400))?;
    let opened = File::open(path);
    // A kill here is the test of this window: the file is left at 0400, which is
    // readable by its owner and not writable, and the next look closes it.
    kill_at("open-closed");
    let closed_again = fs::set_permissions(path, Permissions::from_mode(mode));
    let f = opened?;
    closed_again.map_err(|e| {
        io::Error::new(
            e.kind(),
            format!(
                "{}: opened, but not closed again ({e}) - the next look closes it",
                path.display()
            ),
        )
    })?;
    Ok(f)
}

/// The bytes of `path`, however it is closed (see [`open_read`]).
pub(crate) fn read(path: &Path) -> io::Result<Vec<u8>> {
    let mut f = open_read(path)?;
    let mut bytes = Vec::new();
    f.read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// Holds a workspace's closed files readable for as long as it lives, for a reader
/// that opens them with a plain open (cel-format's `Files`, which verify reads the
/// sealed copy through). A file with no owner read bit is given 0400 and put back at
/// its own mode when this drops; a file that is readable already is left alone. A
/// kill while it is held leaves the files at 0400, and the next look closes them. A
/// file that cannot be put back stays at 0400 for the same reason.
pub(crate) struct Readable(Vec<(PathBuf, u32)>);

pub(crate) fn readable(dir: &Path, ws: &str) -> io::Result<Readable> {
    // Built in place, so an error part-way drops what was opened and puts it back.
    let mut held = Readable(Vec::new());
    for file in crate::switch::sealable_files(dir, ws)? {
        let mode = match mode_of(&file) {
            Ok(m) => m,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        };
        if mode & 0o400 != 0 {
            continue;
        }
        set_mode(&file, mode | 0o400)?;
        held.0.push((file, mode));
    }
    // A kill here is the test of this window: every file is left at 0400, readable by
    // its owner and not writable, and the next look closes them.
    crate::switch::kill_at("verify-readable");
    Ok(held)
}

impl Drop for Readable {
    fn drop(&mut self) {
        for (file, mode) in self.0.drain(..).rev() {
            let _ = set_mode(&file, mode);
        }
    }
}

/// Sets `path`'s mode, under the folder's lock (see the module comment).
pub(crate) fn set_mode(path: &Path, mode: u32) -> io::Result<()> {
    let _folder = folder_lock(path)?;
    fs::set_permissions(path, Permissions::from_mode(mode))
}

/// The lock of the folder `path` is in: an flock on the folder itself.
fn folder_lock(path: &Path) -> io::Result<File> {
    let dir = match path.parent() {
        Some(d) if !d.as_os_str().is_empty() => d,
        _ => Path::new("."),
    };
    let folder = File::open(dir)?;
    lock::lock(&folder)?;
    Ok(folder)
}

fn mode_of(path: &Path) -> io::Result<u32> {
    Ok(fs::metadata(path)?.permissions().mode() & 0o7777)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::os::unix::fs::MetadataExt;
    use std::path::PathBuf;
    use std::sync::Arc;

    /// A file holding `text` in a folder of its own, with `mode`.
    fn file(tag: &str, text: &str, mode: u32) -> PathBuf {
        let d = std::env::temp_dir().join(format!("cel-modes-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        let p = d.join("w.jsonl");
        fs::write(&p, text).unwrap();
        fs::set_permissions(&p, Permissions::from_mode(mode)).unwrap();
        p
    }

    fn bits(p: &Path) -> u32 {
        fs::metadata(p).unwrap().permissions().mode() & 0o7777
    }

    /// Whether this process is root, which reads a file whatever its mode.
    fn root() -> bool {
        std::fs::read_to_string("/proc/self/status")
            .unwrap()
            .lines()
            .find_map(|l| l.strip_prefix("Uid:"))
            .and_then(|u| u.split_whitespace().nth(1))
            == Some("0")
    }

    fn atime(p: &Path) -> (i64, i64) {
        let m = fs::metadata(p).unwrap();
        (m.atime(), m.atime_nsec())
    }

    /// `touch -a -d <when> <p>`, run by the owner.
    fn touch_a(p: &Path, when: &str) {
        let ok = std::process::Command::new("/usr/bin/touch")
            .args(["-a", "-d", when])
            .arg(p)
            .status()
            .unwrap()
            .success();
        assert!(ok, "touch -a -d {when} {}", p.display());
    }

    #[test]
    fn a_closed_file_opens_for_reading_and_is_closed_again() {
        let p = file("read", "{\"id\":\"1\"}\n", 0o000);
        let mut f = open_read(&p).expect("a closed file opens for reading");
        let mut text = String::new();
        f.read_to_string(&mut text).unwrap();
        assert_eq!(text, "{\"id\":\"1\"}\n");
        assert_eq!(bits(&p), 0o000, "it is closed again at once");
        if root() {
            eprintln!("(root reads a closed file whatever its mode: the plain read is not asked)");
        } else {
            assert!(fs::read(&p).is_err(), "a plain read of it still fails");
        }
    }

    #[test]
    fn a_file_with_only_a_write_bit_opens_and_keeps_its_mode() {
        let p = file("write-only", "{}\n", 0o200);
        open_read(&p).expect("it opens");
        assert_eq!(bits(&p), 0o200, "the mode it had, not 000");
    }

    #[test]
    fn a_file_that_is_not_there_is_not_found() {
        let d = std::env::temp_dir().join(format!("cel-modes-missing-{}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        let e = open_read(&d.join("nope.jsonl")).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::NotFound);
    }

    #[test]
    fn two_opens_at_once_never_fail() {
        let p = Arc::new(file("two", "{}\n", 0o000));
        let threads: Vec<_> = (0..8)
            .map(|_| {
                let p = Arc::clone(&p);
                std::thread::spawn(move || {
                    for _ in 0..200 {
                        open_read(p.as_path()).expect("a closed file opens while another opens it");
                    }
                })
            })
            .collect();
        for t in threads {
            t.join().unwrap();
        }
        assert_eq!(bits(&p), 0o000);
    }

    #[test]
    fn a_chmod_and_a_stat_do_not_move_the_atime_and_the_owner_sets_it_at_000() {
        let p = file("atime", "{}\n", 0o444);
        touch_a(&p, "2 days ago");
        let was = atime(&p);
        set_mode(&p, 0o000).unwrap();
        assert_eq!(atime(&p), was, "a chmod is not a read");
        let _ = fs::metadata(&p).unwrap();
        assert_eq!(atime(&p), was, "a stat is not a read");
        touch_a(&p, "3 days ago");
        assert!(atime(&p) < was, "the owner sets the atime of a closed file");
    }
}
