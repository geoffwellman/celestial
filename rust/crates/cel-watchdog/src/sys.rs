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

/// The parent pid from the text of /proc/<pid>/stat (the field after the
/// state, which follows the last `)` of the command name).
fn parent_pid(stat: &str) -> Option<u32> {
    let rest = &stat[stat.rfind(')')? + 1..];
    rest.split_whitespace().nth(1)?.parse().ok()
}

/// Is `argv` a `bash <…>/tests/run.sh` invocation?
pub fn is_suite_runner(argv: &[&str], cwd: &Path) -> bool {
    let [prog, script, ..] = argv else {
        return false;
    };
    if Path::new(prog).file_name().and_then(|n| n.to_str()) != Some("bash") {
        return false;
    }
    let script = Path::new(script);
    let script = if script.is_absolute() {
        script.to_path_buf()
    } else {
        cwd.join(script)
    };
    script.ends_with("tests/run.sh") && script.is_file()
}

/// Does this process descend from `bash …/tests/run.sh`? Reads /proc only.
fn under_suite() -> bool {
    let mut pid = std::process::id();
    for _ in 0..64 {
        let Ok(stat) = fs::read_to_string(format!("/proc/{pid}/stat")) else {
            return false;
        };
        let Some(ppid) = parent_pid(&stat) else {
            return false;
        };
        if ppid <= 1 {
            return false;
        }
        pid = ppid;
        let Ok(raw) = fs::read(format!("/proc/{pid}/cmdline")) else {
            continue;
        };
        let text = String::from_utf8_lossy(&raw);
        let argv: Vec<&str> = text.split('\0').filter(|a| !a.is_empty()).collect();
        let cwd = fs::read_link(format!("/proc/{pid}/cwd")).unwrap_or_default();
        if is_suite_runner(&argv, &cwd) {
            return true;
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

    #[test]
    fn parent_pid_survives_a_command_name_with_spaces_and_parens() {
        assert_eq!(parent_pid("123 (a b) c) S 45 123 123 0"), Some(45));
    }

    #[test]
    fn only_bash_running_tests_run_sh_is_the_suite() {
        let dir = std::env::temp_dir().join(format!("cel-wd-suite-{}", std::process::id()));
        fs::create_dir_all(dir.join("tests")).unwrap();
        fs::write(dir.join("tests/run.sh"), "").unwrap();
        assert!(is_suite_runner(&["/bin/bash", "tests/run.sh"], &dir));
        let abs = dir.join("tests/run.sh");
        assert!(is_suite_runner(
            &["bash", abs.to_str().unwrap()],
            Path::new("/")
        ));
        assert!(!is_suite_runner(&["sh", "tests/run.sh"], &dir));
        assert!(!is_suite_runner(&["bash", "-c", "tests/run.sh"], &dir));
        assert!(!is_suite_runner(&["bash", "tests/other.sh"], &dir));
        assert!(!is_suite_runner(&["bash"], &dir));
        fs::remove_dir_all(&dir).unwrap();
    }
}
