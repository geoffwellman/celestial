//! The modes of a workspace's files, and opening a file the store has closed.
//!
//! A switch closes the workspace's files to mode 000 once the store is in
//! charge, so that a script that opens one itself fails at once with "Permission
//! denied" instead of reading mail the store no longer keeps in it. Cel's own
//! readers still open those files (a reconcile, a bring-back, a verify), so they
//! go through [`open_read`], and every change of a file's mode goes through
//! [`set_mode`].
//!
//! A closed file is opened by giving it 0400, opening it, and putting its mode
//! back at once. Closed is mode 000 and nothing else: a file whose mode somebody
//! set so that its owner cannot read it (0200, say) is refused as a plain open
//! refuses it. The descriptor stays good after the window. Two processes or
//! threads that open at once
//! must not trip each other: one puts 000 back between another's chmod and its
//! open. So the window and every [`set_mode`] hold the folder's own flock, a lock
//! on the folder and not on a file in it, for the whole of their change: the
//! window reads the mode, sets 0400, opens and puts the mode it read back, all
//! under that one hold. The lock is taken for a chmod and an open only, a few
//! microseconds, and nothing is held once [`open_read`] returns: a caller that
//! reads a closed file for a long time keeps no mode open meanwhile.
//!
//! So no mode is put back over a change made meanwhile: every change of a mailbox,
//! archive or cursor mode is made under the folder's flock, by [`set_mode`] or by
//! the window, and the mode a window restores is the one it read under that same
//! hold. A file its owner may read is opened as it always was, without the lock.

use crate::switch::kill_at;
use cel_format::lock;
use std::fs::{self, File, OpenOptions, Permissions};
use std::io::{self, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

/// Opens `path` for reading, closed (mode 000) or not. The mode is the same after.
/// A missing file is `NotFound`, and one of another mode that its owner may not
/// read is `PermissionDenied`, as a plain open says.
pub(crate) fn open_read(path: &Path) -> io::Result<File> {
    match open_quiet(path) {
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {}
        opened => return opened,
    }
    let _folder = folder_lock(path)?;
    let mode = mode_of(path)?;
    if mode & 0o777 != 0 {
        // Not closed: a back has given it its mode meanwhile, or somebody set a
        // mode that keeps its owner out, and a plain open answers for both.
        return open_quiet(path);
    }
    fs::set_permissions(path, Permissions::from_mode(mode | 0o400))?;
    let opened = open_quiet(path);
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

/// The bytes of `path`, closed or not (see [`open_read`]).
pub(crate) fn read(path: &Path) -> io::Result<Vec<u8>> {
    let mut f = open_read(path)?;
    let mut bytes = Vec::new();
    f.read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// `O_NOATIME` (Linux): a read through the descriptor leaves the file's access time as it
/// was. The kernel allows it to the file's owner and refuses others with EPERM.
#[cfg(target_os = "linux")]
const O_NOATIME: i32 = 0o1_000_000;
#[cfg(not(target_os = "linux"))]
const O_NOATIME: i32 = 0;

/// The errno of a refused `O_NOATIME`.
const EPERM: i32 = 1;

/// Opens `path` for reading without moving its access time, where the kernel lets the
/// owner do so. Where it refuses (EPERM: another owner, or a file system that keeps no
/// such flag), the file is opened as a plain open does, so no reader fails for it.
/// Cel's readers of a closed file come here, so the access time that core watches is
/// moved only by somebody else's read.
pub(crate) fn open_quiet(path: &Path) -> io::Result<File> {
    open_quiet_with(path, |p, flags| {
        OpenOptions::new().read(true).custom_flags(flags).open(p)
    })
}

/// [`open_quiet`] with the open made by `open`, which takes the flags to open with.
fn open_quiet_with(path: &Path, open: impl Fn(&Path, i32) -> io::Result<File>) -> io::Result<File> {
    match open(path, O_NOATIME) {
        Err(e) if e.raw_os_error() == Some(EPERM) => open(path, 0),
        opened => opened,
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
    fn a_file_somebody_made_unreadable_is_refused_and_keeps_its_mode() {
        if root() {
            eprintln!("(root reads a file whatever its mode: not asked)");
            return;
        }
        for mode in [0o200, 0o044] {
            let p = file("write-only", "{}\n", mode);
            let e = open_read(&p).expect_err("it is not a closed file");
            assert_eq!(e.kind(), io::ErrorKind::PermissionDenied);
            assert_eq!(bits(&p), mode, "the mode it had");
        }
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

    /// Whether an ordinary read moves an access time in this folder's file system. Where it
    /// does not (a mount with noatime, say), nothing the access-time tests check can fail, so
    /// they step aside and say so, as the root tests do.
    fn probe_moves_atime(tag: &str) -> bool {
        let p = file(tag, "{}\n", 0o644);
        touch_m(&p, "3 days ago");
        touch_a(&p, "4 days ago");
        let was = atime(&p);
        std::fs::read(&p).unwrap();
        atime(&p) != was
    }

    /// `touch -m -d <when> <p>`, run by the owner.
    fn touch_m(p: &Path, when: &str) {
        let ok = std::process::Command::new("/usr/bin/touch")
            .args(["-m", "-d", when])
            .arg(p)
            .status()
            .unwrap()
            .success();
        assert!(ok, "touch -m -d {when} {}", p.display());
    }

    /// A closed file read by cel leaves its access time as it was: the read is made with
    /// O_NOATIME, which the owner may use.
    #[test]
    fn a_cel_read_of_a_closed_file_leaves_its_access_time_as_it_was() {
        if !probe_moves_atime("probe-quiet") {
            eprintln!(
                "(an ordinary read moves no access time on this file system: not asked here)"
            );
            return;
        }
        let p = file("quiet", "{}\n", 0o000);
        touch_a(&p, "2 days ago");
        let was = atime(&p);
        let mut text = String::new();
        open_read(&p).unwrap().read_to_string(&mut text).unwrap();
        assert_eq!(text, "{}\n");
        assert_eq!(atime(&p), was, "cel's read does not move the access time");
        assert_eq!(bits(&p), 0o000, "and the file is closed again");
    }

    /// An ordinary read moves the access time (relatime: the access time is older than the
    /// modification time, so the read must set it), and cel's read of the same file does not.
    #[test]
    fn an_ordinary_read_moves_the_access_time_and_a_cel_read_does_not() {
        if !probe_moves_atime("probe-ordinary") {
            eprintln!(
                "(an ordinary read moves no access time on this file system: not asked here)"
            );
            return;
        }
        let p = file("ordinary", "{}\n", 0o644);
        touch_m(&p, "3 days ago");
        touch_a(&p, "4 days ago");
        let was = atime(&p);
        std::fs::read(&p).unwrap();
        assert!(atime(&p) > was, "an ordinary read moves it");
        touch_a(&p, "4 days ago");
        let was = atime(&p);
        let mut text = String::new();
        open_read(&p).unwrap().read_to_string(&mut text).unwrap();
        assert_eq!(atime(&p), was, "cel's read leaves it");
    }

    /// Where the kernel refuses O_NOATIME (EPERM), the file is opened as a plain open does,
    /// once more; any other refusal is returned as it is, from one attempt.
    #[test]
    fn where_the_kernel_refuses_o_noatime_the_open_is_a_plain_one() {
        let p = file("refused", "{}\n", 0o644);
        let seen = std::cell::RefCell::new(Vec::new());
        let opened = open_quiet_with(&p, |path, flags| {
            seen.borrow_mut().push(flags);
            if flags != 0 {
                return Err(io::Error::from_raw_os_error(EPERM));
            }
            File::open(path)
        });
        assert!(opened.is_ok(), "the plain open still answers");
        assert_eq!(*seen.borrow(), vec![O_NOATIME, 0]);
        let seen = std::cell::RefCell::new(Vec::new());
        let e = open_quiet_with(&p, |_, flags| {
            seen.borrow_mut().push(flags);
            Err(io::Error::from(io::ErrorKind::NotFound))
        })
        .unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::NotFound);
        assert_eq!(
            *seen.borrow(),
            vec![O_NOATIME],
            "one attempt for any other error"
        );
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
