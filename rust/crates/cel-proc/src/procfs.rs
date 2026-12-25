//! Reading `/proc`, rooted at any directory so a test can hand it a fixture
//! tree. Every reader fails quietly: a process can exit between two reads,
//! and the caller decides what an unreadable answer means.

use std::ffi::{c_int, c_long, c_uint};
use std::fs;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

extern "C" {
    fn geteuid() -> c_uint;
    fn sysconf(name: c_int) -> c_long;
}

/// `_SC_CLK_TCK` on Linux (glibc and musl alike).
const SC_CLK_TCK: c_int = 2;

/// `getconf CLK_TCK`: the clock ticks per second `stat`'s times count in,
/// None when the system will not say.
pub fn clk_tck() -> Option<i64> {
    // SAFETY: sysconf only reads a configuration value.
    let n = unsafe { sysconf(SC_CLK_TCK) };
    (n > 0).then_some(n as i64)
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

    /// `readlink /proc/<pid>/exe`: the program file a process runs, without
    /// the " (deleted)" the kernel adds once that file is gone.
    pub fn exe(&self, pid: u32) -> Option<PathBuf> {
        let link = fs::read_link(self.pid_path(pid).join("exe")).ok()?;
        let text = link.to_str()?;
        Some(PathBuf::from(
            text.strip_suffix(" (deleted)").unwrap_or(text),
        ))
    }

    /// WHAT A PROCESS COSTS, in KiB: its PSS (`smaps_rollup`'s `Pss:`) where
    /// the kernel offers it - summed RSS counts every shared page once per
    /// process mapping it - else its `VmRSS:`; None when neither is readable.
    /// The one measurement lib/memory.sh's walk makes, for every native
    /// reader that sums processes.
    pub fn mem_kib(&self, pid: u32) -> Option<u64> {
        let d = self.pid_path(pid);
        let field = |file: &str, key: &str| {
            fs::read_to_string(d.join(file)).ok().and_then(|s| {
                s.lines()
                    .find(|l| l.starts_with(key))
                    .and_then(|l| l[key.len()..].split_whitespace().next()?.parse().ok())
            })
        };
        field("smaps_rollup", "Pss:").or_else(|| field("status", "VmRSS:"))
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
        self.task_stats(pid)
            .into_iter()
            .filter_map(|f| f.into_iter().next())
            .collect()
    }

    /// Each thread's `stat` fields, as [`Proc::stat_fields`] gives them.
    fn task_stats(&self, pid: u32) -> Vec<Vec<String>> {
        let Ok(rd) = fs::read_dir(self.pid_path(pid).join("task")) else {
            return Vec::new();
        };
        let mut tasks: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|e| e.path())).collect();
        tasks.sort();
        tasks
            .iter()
            .filter_map(|t| stat_tail(&fs::read_to_string(t.join("stat")).ok()?))
            .collect()
    }

    /// EXITING: every thread is in the kernel's exit path - its `stat` flags
    /// (field 9) carry PF_EXITING - or already a zombie or dead. It runs no
    /// more of its program. Such a process gives up its cwd and open files
    /// (exit_fs, exit_files) before it turns Z, and on a busy CPU it stays
    /// in that state, unreadable but R, for tens of milliseconds. False when
    /// no thread can be read (fail closed): a pthread_exit leader is exiting
    /// while its other threads still run, so one thread never speaks for all.
    pub fn exiting(&self, pid: u32) -> bool {
        const PF_EXITING: u64 = 0x4;
        let tasks = self.task_stats(pid);
        !tasks.is_empty()
            && tasks.iter().all(|f| {
                matches!(f.first().map(String::as_str), Some("Z" | "X"))
                    || f.get(6)
                        .and_then(|x| x.parse::<u64>().ok())
                        .is_some_and(|x| x & PF_EXITING != 0)
            })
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

/// The bash readers lib/run-evidence.sh observes a process with, rule for
/// rule. A pid is the text the shell had (`$root/$pid/...`), whatever it is.
impl Proc {
    fn at(&self, pid: &str) -> PathBuf {
        self.root.join(pid)
    }

    /// `_run_evidence_start`: the kernel start time (field 22 of `stat`, in
    /// clock ticks) of `IFS= read -r s < stat` - a first line that ends in a
    /// newline - taken after its last ") "; None unless it is all digits.
    pub fn start_time(&self, pid: &str) -> Option<String> {
        let b = fs::read(self.at(pid).join("stat")).ok()?;
        let s = String::from_utf8_lossy(first_line(&b)?);
        let rest = s.rfind(") ").map_or(&*s, |i| &s[i + 2..]);
        let f = ifs_words(rest).nth(19)?;
        digits(f).then(|| f.to_string())
    }

    /// `mapfile -d '' -t args < cmdline`: argv, NUL-separated (an empty
    /// file is no words); None when it cannot be read.
    pub fn args(&self, pid: &str) -> Option<Vec<String>> {
        let b = fs::read(self.at(pid).join("cmdline")).ok()?;
        if b.is_empty() {
            return Some(Vec::new());
        }
        let b = b.strip_suffix(b"\0").unwrap_or(&b);
        Some(
            b.split(|c| *c == 0)
                .map(|a| String::from_utf8_lossy(a).into_owned())
                .collect(),
        )
    }

    /// `[ <root>/<pid>/cwd -ef <dir> ]`: both resolve to the same file.
    pub fn cwd_is(&self, pid: &str, dir: &str) -> bool {
        match (fs::metadata(self.at(pid).join("cwd")), fs::metadata(dir)) {
            (Ok(a), Ok(b)) => a.dev() == b.dev() && a.ino() == b.ino(),
            _ => false,
        }
    }

    /// `_run_ppid`: the digits of the `PPid` line of `status`, read as
    /// `while IFS=$':\t ' read -r k v`; empty when there is none.
    pub fn ppid_digits(&self, pid: &str) -> String {
        let Ok(b) = fs::read(self.at(pid).join("status")) else {
            return String::new();
        };
        let text = String::from_utf8_lossy(&b);
        // only lines that end in a newline: read fails on the last otherwise
        let mut lines: Vec<&str> = text.split('\n').collect();
        lines.pop();
        for l in lines {
            let l = l.trim_start_matches([' ', '\t']);
            let end = l.find([':', '\t', ' ']).unwrap_or(l.len());
            if &l[..end] == "PPid" {
                return l[end..].chars().filter(char::is_ascii_digit).collect();
            }
        }
        String::new()
    }

    /// `IFS=' .' read -r up _ < <root>/uptime`: the uptime's whole seconds
    /// as written (the caller checks they are digits); None unreadable.
    pub fn uptime_word(&self) -> Option<String> {
        let b = fs::read(self.root.join("uptime")).ok()?;
        let s = String::from_utf8_lossy(first_line(&b)?);
        let s = s.trim_start_matches(' ');
        Some(s[..s.find([' ', '.']).unwrap_or(s.len())].to_string())
    }

    /// The threads `<root>/<pid>/task/*/children` names (a glob: hidden
    /// entries are not matched, and the file must exist), unordered.
    pub fn threads_with_children(&self, pid: &str) -> Vec<String> {
        let Ok(rd) = fs::read_dir(self.at(pid).join("task")) else {
            return Vec::new();
        };
        rd.filter_map(|e| {
            let e = e.ok()?;
            let n = e.file_name().to_str()?.to_string();
            (!n.starts_with('.') && fs::symlink_metadata(e.path().join("children")).is_ok())
                .then_some(n)
        })
        .collect()
    }

    /// `[ -r <children> ]` then `IFS= read -r -n <max> line < <children>`:
    /// the first line, cut at `max` characters; None when it cannot be read.
    pub fn children(&self, pid: &str, tid: &str, max: usize) -> Option<String> {
        let mut f = fs::File::open(self.at(pid).join("task").join(tid).join("children")).ok()?;
        let mut b = Vec::new();
        // a directory opens but does not read: an empty line, as `|| true` left it
        if f.read_to_end(&mut b).is_err() {
            return Some(String::new());
        }
        let line = b.split(|c| *c == b'\n').next().unwrap_or(&[]);
        let line: Vec<u8> = line.iter().copied().filter(|c| *c != 0).collect();
        Some(String::from_utf8_lossy(&line).chars().take(max).collect())
    }
}

/// The first line, when it ends in a newline (`read` fails without one).
fn first_line(b: &[u8]) -> Option<&[u8]> {
    b.iter().position(|c| *c == b'\n').map(|i| &b[..i])
}

/// Word splitting with the default IFS (space, tab, newline).
pub fn ifs_words(s: &str) -> impl Iterator<Item = &str> {
    s.split([' ', '\t', '\n']).filter(|w| !w.is_empty())
}

/// `[[ $s =~ ^[0-9]+$ ]]`.
pub fn digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|c| c.is_ascii_digit())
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
    fn a_process_costs_its_pss_else_its_rss() {
        let (d, p) = fixture("mem");
        pid(&d, 3, 1000, "S", "a");
        fs::write(d.join("3/status"), "Uid:\t1000\nVmRSS:\t  900 kB\n").unwrap();
        assert_eq!(p.mem_kib(3), Some(900));
        // `Pss_Anon:` is not `Pss:`; PSS wins over RSS where it is readable
        fs::write(
            d.join("3/smaps_rollup"),
            "55e0 [rollup]\nRss:\t  900 kB\nPss_Anon:\t  1 kB\nPss:\t  300 kB\n",
        )
        .unwrap();
        assert_eq!(p.mem_kib(3), Some(300));
        pid(&d, 4, 1000, "S", "b");
        assert_eq!(p.mem_kib(4), None);
        assert_eq!(p.mem_kib(5), None);
        fs::remove_dir_all(d).unwrap();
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

    fn evidence_proc(root: &Path, pid: &str, ppid: &str, start: &str, cwd: &Path, argv: &[&str]) {
        let p = root.join(pid);
        fs::create_dir_all(p.join("task").join(pid)).unwrap();
        let zeros = "0 ".repeat(17);
        fs::write(
            p.join("stat"),
            format!("{pid} (a) b) S {ppid} {zeros}{start} 0\n"),
        )
        .unwrap();
        fs::write(p.join("status"), format!("Name:\ta\nPPid:\t{ppid}\n")).unwrap();
        let mut c = Vec::new();
        for a in argv {
            c.extend_from_slice(a.as_bytes());
            c.push(0);
        }
        fs::write(p.join("cmdline"), c).unwrap();
        std::os::unix::fs::symlink(cwd, p.join("cwd")).unwrap();
        fs::write(p.join("task").join(pid).join("children"), "").unwrap();
    }

    #[test]
    fn reads_a_process_as_run_evidence_does() {
        let (d, p) = fixture("evidence");
        let cwd = d.join("here");
        fs::create_dir_all(&cwd).unwrap();
        evidence_proc(&d, "40", "1", "777", &cwd, &["omp", "", "--x", ""]);
        assert_eq!(p.start_time("40").as_deref(), Some("777"));
        assert_eq!(p.args("40").unwrap(), ["omp", "", "--x", ""]);
        assert!(p.cwd_is("40", cwd.to_str().unwrap()));
        assert!(!p.cwd_is("40", d.to_str().unwrap()));
        assert!(!p.cwd_is("41", cwd.to_str().unwrap()));
        assert_eq!(p.ppid_digits("40"), "1");
        assert_eq!(p.ppid_digits("41"), "");
        // no trailing newline: read fails, so no start and no PPid
        fs::write(
            d.join("40/stat"),
            "40 (a) S 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 9",
        )
        .unwrap();
        assert_eq!(p.start_time("40"), None);
        fs::write(d.join("40/status"), "PPid:\t12").unwrap();
        assert_eq!(p.ppid_digits("40"), "");
        fs::write(d.join("40/status"), "  PPid: x1y2\n").unwrap();
        assert_eq!(p.ppid_digits("40"), "12");
        // argv: an empty file is no words; one without a final NUL keeps its tail
        fs::write(d.join("40/cmdline"), "").unwrap();
        assert_eq!(p.args("40").unwrap(), Vec::<String>::new());
        fs::write(d.join("40/cmdline"), "a\0b").unwrap();
        assert_eq!(p.args("40").unwrap(), ["a", "b"]);
        assert_eq!(p.args("41"), None);
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn reads_uptime_threads_and_bounded_children() {
        let (d, p) = fixture("threads");
        assert_eq!(p.uptime_word(), None);
        fs::write(d.join("uptime"), "  12345.67 8.9\n").unwrap();
        assert_eq!(p.uptime_word().as_deref(), Some("12345"));
        fs::write(d.join("uptime"), "12345.67 8.9").unwrap();
        assert_eq!(p.uptime_word(), None);
        let t = d.join("40/task");
        fs::create_dir_all(t.join("40")).unwrap();
        fs::create_dir_all(t.join("41")).unwrap();
        fs::create_dir_all(t.join(".42")).unwrap();
        fs::write(t.join("40/children"), "5 6 ").unwrap();
        fs::write(t.join(".42/children"), "7").unwrap();
        assert_eq!(p.threads_with_children("40"), ["40"]);
        assert_eq!(p.children("40", "40", 8192).as_deref(), Some("5 6 "));
        assert_eq!(p.children("40", "41", 8192), None);
        fs::write(t.join("40/children"), "1234\n99").unwrap();
        assert_eq!(p.children("40", "40", 3).as_deref(), Some("123"));
        assert_eq!(ifs_words(" a\tb\n c ").collect::<Vec<_>>(), ["a", "b", "c"]);
        assert!(digits("012") && !digits("") && !digits("1a"));
        assert!(clk_tck().is_some_and(|n| n > 0));
        fs::remove_dir_all(d).unwrap();
    }
}
