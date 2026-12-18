//! Where the tick runs: the uid it runs as, and the root every absolute path
//! is taken from.
//!
//! On a box that root is `/`. The test suite runs the tick in a fake root
//! (`CEL_WATCHDOG_FAKE_ROOT`), with the current user playing root; that
//! variable is honoured only when the process is NOT root and descends from
//! `bash …/tests/run.sh`. Root never takes a path from its environment.

use std::fs;
use std::path::{Path, PathBuf};

pub const FAKE_ROOT_VAR: &str = "CEL_WATCHDOG_FAKE_ROOT";

pub struct System {
    /// The prefix of every absolute path: `/`, or the suite's fake root.
    pub root: PathBuf,
    /// The effective uid: the one uid (besides 0) trusted to own the files
    /// the tick reads.
    pub euid: u32,
}

impl System {
    pub fn detect() -> Result<System, String> {
        let status = fs::read_to_string("/proc/self/status")
            .map_err(|e| format!("cannot read /proc/self/status: {e}"))?;
        let euid = effective_uid(&status).ok_or("cannot read the effective uid")?;
        let fake = std::env::var(FAKE_ROOT_VAR).ok().filter(|v| !v.is_empty());
        let suite = fake.is_some() && euid != 0 && under_suite();
        let root = choose_root(euid, fake.as_deref(), suite)?;
        Ok(System { root, euid })
    }

    /// `abs` (an absolute path such as `/etc/cel/watchdog.conf`) under the root.
    pub fn path(&self, abs: &str) -> PathBuf {
        self.root.join(abs.trim_start_matches('/'))
    }
}

/// The root to use, or why the tick must not run.
pub fn choose_root(euid: u32, fake: Option<&str>, under_suite: bool) -> Result<PathBuf, String> {
    match fake {
        None if euid == 0 => Ok(PathBuf::from("/")),
        None => Err("tick runs as root, from cel-watchdog.service".into()),
        Some(_) if euid == 0 => Err(format!("{FAKE_ROOT_VAR} is never honoured as root")),
        Some(_) if !under_suite => Err(format!(
            "{FAKE_ROOT_VAR} is honoured only under the test suite (tests/run.sh)"
        )),
        Some(r) if !r.starts_with('/') => Err(format!("{FAKE_ROOT_VAR} must be absolute: {r}")),
        Some(r) => Ok(PathBuf::from(r)),
    }
}

/// The second field of the `Uid:` line of /proc/<pid>/status.
pub fn effective_uid(status: &str) -> Option<u32> {
    status
        .lines()
        .find_map(|l| l.strip_prefix("Uid:"))
        .and_then(|rest| rest.split_whitespace().nth(1))
        .and_then(|u| u.parse().ok())
}

/// Does this process hold the token tests/run.sh made for its run? As
/// cel-inbox's `under_suite` (this crate takes no dependency): CEL_SUITE_GRANT
/// is what `<CEL_SUITE_FENCE>/.token` holds, `.runner` there is the
/// `tests/run.sh` of the checkout CEL_ROOT names, and a live runner holds an
/// exclusive lock on `.token` now. Ancestry proves nothing. A same-user process
/// that writes the files, holds the lock and exports the variables is
/// accepted: it gains nothing that user did not already have.
fn under_suite() -> bool {
    let token = std::env::var("CEL_SUITE_GRANT").unwrap_or_default();
    let fence = PathBuf::from(std::env::var("CEL_SUITE_FENCE").unwrap_or_default());
    let root = PathBuf::from(std::env::var("CEL_ROOT").unwrap_or_default());
    under_suite_with(&token, &fence, &root)
}

fn under_suite_with(token: &str, fence: &Path, root: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    if token.len() < 32 || !fence.is_absolute() || root.as_os_str().is_empty() {
        return false;
    }
    let Ok(runner) = fs::metadata(root.join("tests/run.sh")) else {
        return false;
    };
    let Ok(me) = fs::metadata("/proc/self").map(|m| m.uid()) else {
        return false;
    };
    let owned = |p: &Path, dir: bool| {
        fs::symlink_metadata(p)
            .is_ok_and(|m| !m.file_type().is_symlink() && m.uid() == me && m.is_dir() == dir)
    };
    let (token_file, runner_file) = (fence.join(".token"), fence.join(".runner"));
    if !(owned(fence, true) && owned(&token_file, false) && owned(&runner_file, false)) {
        return false;
    }
    let (Ok(want), Ok(named)) = (
        fs::read_to_string(&token_file),
        fs::read_to_string(&runner_file),
    ) else {
        return false;
    };
    want.trim_end_matches('\n') == token
        && fs::metadata(named.trim_end_matches('\n'))
            .is_ok_and(|m| m.dev() == runner.dev() && m.ino() == runner.ino())
        && lock_held(&token_file)
}

/// Is an exclusive lock held on `file`? The probe takes a SHARED lock (`flock -s -n -E 200`): concurrent
/// probes share it and never collide, and it fails with 200 only while the runner's exclusive lock is
/// there (lib/common.sh `suite_token_locked`).
fn lock_held(file: &Path) -> bool {
    lock_held_by(&["/usr/bin/flock", "flock"], file)
}

/// [`lock_held`] with the flock programs to ask, in order. The first one that can be started answers;
/// the next is asked only when a program cannot be started (a PATH flock never overrules the system's).
fn lock_held_by(flocks: &[&str], file: &Path) -> bool {
    for bin in flocks {
        if let Ok(s) = std::process::Command::new(bin)
            .args(["-s", "-n", "-E", "200"])
            .arg(file)
            .arg("/bin/true")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
        {
            return s.code() == Some(200);
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn root_uses_the_real_root_and_never_a_fake_one() {
        assert_eq!(choose_root(0, None, false).unwrap(), PathBuf::from("/"));
        assert!(choose_root(0, Some("/tmp/x"), true).is_err());
    }

    #[test]
    fn a_fake_root_needs_the_suite_and_a_non_root_user() {
        assert!(choose_root(1000, None, true).is_err());
        assert!(choose_root(1000, Some("/tmp/x"), false).is_err());
        assert!(choose_root(1000, Some("rel"), true).is_err());
        assert_eq!(
            choose_root(1000, Some("/tmp/x"), true).unwrap(),
            PathBuf::from("/tmp/x")
        );
    }

    #[test]
    fn path_is_under_the_root() {
        let s = System {
            root: PathBuf::from("/tmp/fake"),
            euid: 1000,
        };
        assert_eq!(
            s.path("/etc/cel/watchdog.conf"),
            PathBuf::from("/tmp/fake/etc/cel/watchdog.conf")
        );
        let r = System {
            root: PathBuf::from("/"),
            euid: 0,
        };
        assert_eq!(
            r.path("/usr/bin/systemctl"),
            PathBuf::from("/usr/bin/systemctl")
        );
    }

    #[test]
    fn effective_uid_is_the_second_uid_field() {
        let st = "Name:\tx\nUid:\t1000\t0\t0\t0\nGid:\t1000\t1000\t1000\t1000\n";
        assert_eq!(effective_uid(st), Some(0));
        assert_eq!(effective_uid("Name: x\n"), None);
    }

    const TOKEN: &str = "tttttttttttttttttttttttttttttttttttttttttttttttt";

    /// A checkout, and a run folder as tests/run.sh leaves it.
    fn run(tag: &str) -> (PathBuf, PathBuf, PathBuf) {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("cel-wd-suite-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let (root, fence) = (dir.join("checkout"), dir.join("run"));
        fs::create_dir_all(root.join("tests")).unwrap();
        fs::create_dir_all(&fence).unwrap();
        fs::set_permissions(&fence, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(root.join("tests/run.sh"), "").unwrap();
        fs::write(fence.join(".token"), format!("{TOKEN}\n")).unwrap();
        fs::write(
            fence.join(".runner"),
            format!("{}\n", root.join("tests/run.sh").display()),
        )
        .unwrap();
        (dir, root, fence)
    }

    fn hold(file: &Path) -> std::process::Child {
        let mut child = std::process::Command::new("flock")
            .arg("-x")
            .arg(file)
            .args(["sleep", "30"])
            .spawn()
            .expect("flock is installed");
        for _ in 0..100 {
            if lock_held(file) {
                return child;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let _ = child.kill();
        let _ = child.wait();
        panic!("the lock was never taken");
    }

    /// Concurrent readers of a file nobody holds never read it as held: their probes are shared, and
    /// shared probes never collide with one another (see cel-inbox's ident.rs).
    #[test]
    fn concurrent_readers_of_an_unheld_file_never_read_it_as_held() {
        let file = std::env::temp_dir().join(format!("cel-watchdog-race-{}", std::process::id()));
        std::fs::write(&file, b"").unwrap();
        let readers: Vec<_> = (0..8)
            .map(|_| {
                let file = file.clone();
                std::thread::spawn(move || (0..40).filter(|_| lock_held(&file)).count())
            })
            .collect();
        let held: usize = readers.into_iter().map(|r| r.join().unwrap()).sum();
        std::fs::remove_file(&file).unwrap();
        assert_eq!(
            held, 0,
            "{held} of 320 concurrent reads read the unheld file as held"
        );
    }

    /// A flock on PATH is asked only when the system's cannot be started: a stand-in that answers
    /// "held" must not overrule the system's "not held".
    #[test]
    fn a_path_flock_is_asked_only_when_the_system_one_cannot_start() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("cel-watchdog-flock-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let stand_in = dir.join("flock");
        std::fs::write(&stand_in, "#!/bin/sh\nexit 200\n").unwrap();
        std::fs::set_permissions(&stand_in, std::fs::Permissions::from_mode(0o755)).unwrap();
        let file = dir.join("unheld");
        std::fs::write(&file, b"").unwrap();
        let stand_in = stand_in.to_str().unwrap();
        assert!(
            !lock_held_by(&["/usr/bin/flock", stand_in], &file),
            "the system's flock said not held, and PATH's was asked anyway"
        );
        assert!(
            lock_held_by(&["/nonexistent/flock", stand_in], &file),
            "a flock that cannot start was not passed over for the next one"
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_forged_trio_with_no_holder_is_not_the_suite() {
        let (dir, root, fence) = run("forged");
        assert!(!under_suite_with(TOKEN, &fence, &root));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn only_a_live_runner_for_this_checkout_is_the_suite() {
        let (dir, root, fence) = run("held");
        let mut holder = hold(&fence.join(".token"));
        assert!(under_suite_with(TOKEN, &fence, &root));
        assert!(!under_suite_with("short", &fence, &root));
        assert!(!under_suite_with(&TOKEN.replace('t', "u"), &fence, &root));
        assert!(!under_suite_with(TOKEN, Path::new("run"), &root));
        assert!(!under_suite_with(TOKEN, &dir.join("none"), &root));
        assert!(!under_suite_with(TOKEN, &fence, Path::new("")));
        assert!(!under_suite_with(TOKEN, &fence, &dir.join("none")));
        assert!(!under_suite_with(TOKEN, Path::new("/"), &root));
        let other = dir.join("other");
        fs::create_dir_all(other.join("tests")).unwrap();
        fs::write(other.join("tests/run.sh"), "").unwrap();
        assert!(!under_suite_with(TOKEN, &fence, &other));
        let real = dir.join("real-token");
        fs::write(&real, format!("{TOKEN}\n")).unwrap();
        fs::remove_file(fence.join(".token")).unwrap();
        std::os::unix::fs::symlink(&real, fence.join(".token")).unwrap();
        assert!(!under_suite_with(TOKEN, &fence, &root));
        holder.kill().unwrap();
        let _ = holder.wait();
        fs::remove_dir_all(&dir).unwrap();
    }
}
