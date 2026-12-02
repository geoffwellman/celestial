//! Reading `/proc`, rooted at any directory so a test can hand it a fixture
//! tree. Every reader fails quietly: a process can exit between two reads,
//! and the caller decides what an unreadable answer means.

use std::ffi::c_uint;
use std::fs;
use std::path::{Path, PathBuf};

extern "C" {
    fn geteuid() -> c_uint;
}

/// This process's effective uid, the one `pgrep -u "$(id -u)"` matches.
pub fn euid() -> u32 {
    // SAFETY: geteuid cannot fail.
    unsafe { geteuid() }
}

#[derive(Clone, Debug)]
pub struct Proc {
    root: PathBuf,
}

impl Default for Proc {
    fn default() -> Self {
        Proc::new("/proc")
    }
}

impl Proc {
    pub fn new(root: impl Into<PathBuf>) -> Proc {
        Proc { root: root.into() }
    }

    fn pid_path(&self, pid: u32) -> PathBuf {
        self.root.join(pid.to_string())
    }

    /// Every pid whose effective uid is `uid`, ascending - `pgrep -u <uid>`,
    /// which also lists the asking process. Err when /proc cannot be listed.
    pub fn pids_of(&self, uid: u32) -> std::io::Result<Vec<u32>> {
        let mut pids: Vec<u32> = fs::read_dir(&self.root)?
            .filter_map(|e| e.ok()?.file_name().to_str()?.parse().ok())
            .filter(|p: &u32| *p > 0 && self.euid_of(*p) == Some(uid))
            .collect();
        pids.sort_unstable();
        Ok(pids)
    }

    /// The effective uid from `status` (its `Uid:` line, second field).
    pub fn euid_of(&self, pid: u32) -> Option<u32> {
        let s = fs::read_to_string(self.pid_path(pid).join("status")).ok()?;
        let line = s.lines().find(|l| l.starts_with("Uid:"))?;
        line.split_whitespace().nth(2)?.parse().ok()
    }

    /// `readlink /proc/<pid>/cwd`, as the kernel shows it (a removed
    /// directory keeps its " (deleted)" suffix).
    pub fn cwd(&self, pid: u32) -> Option<String> {
        fs::read_link(self.pid_path(pid).join("cwd"))
            .ok()
            .map(|p| p.to_string_lossy().into_owned())
    }

    pub fn exists(&self, pid: u32) -> bool {
        self.pid_path(pid).is_dir()
    }

    /// The first line of `comm` as `read -r` gives it (blanks trimmed),
    /// empty when it cannot be read.
    pub fn comm(&self, pid: u32) -> String {
        fs::read_to_string(self.pid_path(pid).join("comm"))
            .ok()
            .and_then(|s| {
                s.lines()
                    .next()
                    .map(|l| l.trim_matches([' ', '\t']).to_string())
            })
            .unwrap_or_default()
    }

    /// argv[0], when there is a non-empty one.
    pub fn argv0(&self, pid: u32) -> Option<String> {
        let b = fs::read(self.pid_path(pid).join("cmdline")).ok()?;
        let a = b.split(|c| *c == 0).next()?;
        (!a.is_empty()).then(|| String::from_utf8_lossy(a).into_owned())
    }

    /// The fields of `stat` after the command name's closing ") ": [0] is
    /// the state, [1] the parent pid, [19] the start time in ticks.
    pub fn stat_fields(&self, pid: u32) -> Option<Vec<String>> {
        stat_tail(&fs::read_to_string(self.pid_path(pid).join("stat")).ok()?)
    }

    /// The one-letter state, or None when `stat` cannot be read.
    pub fn state(&self, pid: u32) -> Option<String> {
        self.stat_fields(pid)?.into_iter().next()
    }

    /// One state per thread.
    pub fn task_states(&self, pid: u32) -> Vec<String> {
        let Ok(rd) = fs::read_dir(self.pid_path(pid).join("task")) else {
            return Vec::new();
        };
        let mut tasks: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|e| e.path())).collect();
        tasks.sort();
        tasks
            .iter()
            .filter_map(|t| {
                stat_tail(&fs::read_to_string(t.join("stat")).ok()?)?
                    .into_iter()
                    .next()
            })
            .collect()
    }

    /// Running: not gone, not a zombie or dead - except a zombie thread-group
    /// leader with a live thread. A pid that exists but whose state cannot be
    /// read counts as running (fail closed).
    pub fn alive(&self, pid: u32) -> bool {
        match self.state(pid).as_deref() {
            None => self.exists(pid),
            Some("X") => false,
            Some("Z") => self.task_states(pid).iter().any(|t| t != "Z" && t != "X"),
            Some(_) => true,
        }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }
}

/// `${line##*) }` split on whitespace: what follows the LAST ") ".
pub fn stat_tail(line: &str) -> Option<Vec<String>> {
    let i = line.rfind(") ")?;
    Some(
        line[i + 2..]
            .split_whitespace()
            .map(str::to_string)
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(tag: &str) -> (PathBuf, Proc) {
        let d = std::env::temp_dir().join(format!("cel-proc-{}-{}", std::process::id(), tag));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        (d.clone(), Proc::new(d))
    }

    fn pid(root: &Path, pid: u32, uid: u32, state: &str, comm: &str) {
        let p = root.join(pid.to_string());
        fs::create_dir_all(p.join("task").join(pid.to_string())).unwrap();
        fs::write(
            p.join("status"),
            format!("Name:\t{comm}\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n"),
        )
        .unwrap();
        let stat = format!("{pid} ({comm}) {state} 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 777\n");
        fs::write(p.join("stat"), &stat).unwrap();
        fs::write(p.join("task").join(pid.to_string()).join("stat"), &stat).unwrap();
        fs::write(p.join("comm"), format!("{comm}\n")).unwrap();
    }

    #[test]
    fn lists_only_the_uid_in_pid_order() {
        let (d, p) = fixture("uid");
        pid(&d, 30, 1000, "S", "a");
        pid(&d, 4, 1000, "S", "b");
        pid(&d, 5, 0, "S", "c");
        fs::create_dir_all(d.join("self")).unwrap();
        assert_eq!(p.pids_of(1000).unwrap(), vec![4, 30]);
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn stat_tail_takes_the_last_paren() {
        let f = stat_tail("12 (a) b) c) R 1 2").unwrap();
        assert_eq!(f[0], "R");
        assert_eq!(f[1], "1");
    }

    #[test]
    fn zombies_and_dead_are_not_alive_unless_a_thread_runs() {
        let (d, p) = fixture("alive");
        pid(&d, 7, 1, "Z", "z");
        assert!(!p.alive(7));
        let t = d.join("7/task/8");
        fs::create_dir_all(&t).unwrap();
        fs::write(t.join("stat"), "8 (z) S 1\n").unwrap();
        assert!(p.alive(7));
        pid(&d, 9, 1, "X", "x");
        assert!(!p.alive(9));
        pid(&d, 10, 1, "S", "s");
        assert!(p.alive(10));
        // exists, state unreadable: alive (fail closed); gone: not
        fs::remove_file(d.join("10/stat")).unwrap();
        assert!(p.alive(10));
        assert!(!p.alive(11));
        assert_eq!(p.comm(10), "s");
        fs::remove_dir_all(d).unwrap();
    }
}
