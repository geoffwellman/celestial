//! WHO IS IN A WORKTREE: one /proc pass per run (cel-proc), matched against
//! every row as an index lookup - the fast path, which can only KEEP. A table
//! that could not be read is still a veto. Nothing is removed on the
//! snapshot's word alone: [`Snapshot::fresh`] re-walks /proc for that one
//! worktree right before any removal, so a process started mid-sweep is seen.
//!
//! AN UNREADABLE cwd IS A VETO - EXCEPT FOR A FIXED SET OF SYSTEM PROCESSES,
//! AND SAMBA, WHICH OCCUPIES ONLY WHAT IT EXPORTS. Our own uid runs
//! privilege-separated or non-dumpable processes whose cwd the kernel will
//! not show us (the user systemd manager and its (sd-pam), ssh-agent,
//! sshd-session, sftp-server): matched by exact comm, none of them can sit in
//! a worktree. A zombie, dead or exiting pid runs nothing. smbd forks one
//! server per client, as the connecting user, that can hold files anywhere
//! under the shares it exports: it occupies every exported path (named by
//! the bash `_gc_samba_shares`, through the bridge), and vetoes everything
//! when they cannot be named. Anything else unreadable, an agent included,
//! vetoes.

use cel_proc::procfs::{euid, Proc};
use std::collections::HashSet;

/// The paths a tolerated smbd may occupy; None when they cannot be named.
pub trait Shares {
    fn samba_shares(&mut self) -> Option<Vec<String>>;
}

pub enum Snapshot {
    /// No process of ours at all.
    Empty,
    /// Something could not be read: every worktree is live.
    Unknown,
    Ok {
        idx: HashSet<String>,
        shares: Vec<String>,
    },
}

fn is_system(comm: &str) -> bool {
    matches!(
        comm,
        "systemd" | "(sd-pam)" | "ssh-agent" | "sshd-session" | "sftp-server"
    )
}

fn is_smbd(proc: &Proc, pid: u32) -> bool {
    let c = proc.comm(pid);
    if c == "smbd" || c.starts_with("smbd[") {
        return true;
    }
    proc.argv0(pid)
        .is_some_and(|a| a == "smbd" || a.starts_with("smbd:") || a.ends_with("/smbd"))
}

/// Every path and every prefix of it that ends before a '/' (with `self_`,
/// the path itself too): exactly the <x> for which `case "$p" in "$x"/*)`
/// (with self: `"$x"|"$x"/*`) matches one of them.
pub fn index(
    paths: impl IntoIterator<Item = impl AsRef<str>>,
    self_: bool,
    ix: &mut HashSet<String>,
) {
    for p in paths {
        let p = p.as_ref();
        if p.is_empty() {
            continue;
        }
        if self_ {
            ix.insert(p.to_string());
        }
        let mut q = p;
        while let Some(i) = q.rfind('/') {
            q = &q[..i];
            if !q.is_empty() {
                ix.insert(q.to_string());
            }
        }
    }
}

/// `<dir>` is one of `paths`, inside one, or contains one.
pub fn overlaps(dir: &str, paths: &[String]) -> bool {
    paths.iter().filter(|p| !p.is_empty()).any(|p| {
        p == "/"
            || p == dir
            || p.strip_prefix(dir).is_some_and(|r| r.starts_with('/'))
            || dir
                .strip_prefix(p.as_str())
                .is_some_and(|r| r.starts_with('/'))
    })
}

/// How long an unreadable cwd is given before it is read again: a process
/// can lose its cwd a moment before its /proc entry goes or it becomes a
/// zombie.
const REREAD: std::time::Duration = std::time::Duration::from_millis(20);

/// Still there and still running its program: not gone, not a zombie or
/// dead, not exiting (`Proc::exiting`: every thread past PF_EXITING, which
/// on a loaded CPU can stay R with no cwd for longer than any re-read).
fn runs(proc: &Proc, pid: u32) -> bool {
    proc.exists(pid) && proc.alive(pid) && !proc.exiting(pid)
}

impl Snapshot {
    pub fn load(proc: &Proc, shares: &mut dyn Shares) -> Snapshot {
        Snapshot::load_with(proc, shares, &mut || std::thread::sleep(REREAD))
    }

    /// [`Snapshot::load`], with `pause` run before an unreadable cwd is read
    /// again.
    ///
    /// AN EXITING PROCESS IS SKIPPED ONLY ON POSITIVE EVIDENCE. Its cwd link
    /// goes unreadable while its stat still says it runs. The kernel's own
    /// PF_EXITING on every thread is that evidence at once; otherwise a
    /// process whose unreadable cwd would veto is read once more after
    /// `pause`: a cwd that reads now counts as any other's; a /proc entry now
    /// gone, a state now Z or X (`Proc::alive`), or exiting now, is an exited
    /// process and runs nothing. Anything else - the cwd still unreadable on
    /// a process still there and running, for whatever reason (EACCES
    /// included) - is the veto it always was. The system processes and smbd,
    /// whose cwd is never readable, are decided as before without the pause.
    fn load_with(proc: &Proc, shares: &mut dyn Shares, pause: &mut dyn FnMut()) -> Snapshot {
        let pids = match proc.pids_of(euid()) {
            Ok(p) if p.is_empty() => return Snapshot::Empty,
            Ok(p) => p,
            Err(_) => return Snapshot::Unknown,
        };
        let mut cwds = Vec::new();
        let mut occ = Vec::new();
        let mut smb: Option<Option<Vec<String>>> = None;
        for pid in pids {
            if let Some(c) = proc.cwd(pid) {
                cwds.push(c);
                continue;
            }
            if !runs(proc, pid) || is_system(&proc.comm(pid)) {
                continue;
            }
            if is_smbd(proc, pid) {
                match smb.get_or_insert_with(|| shares.samba_shares()) {
                    Some(s) => occ.extend(s.iter().cloned()),
                    None => return Snapshot::Unknown,
                }
                continue;
            }
            pause();
            if let Some(c) = proc.cwd(pid) {
                cwds.push(c);
            } else if runs(proc, pid) {
                return Snapshot::Unknown;
            }
        }
        let mut idx = HashSet::new();
        index(&cwds, true, &mut idx);
        Snapshot::Ok { idx, shares: occ }
    }

    /// A process is in `dir` (or below it), or nobody can say.
    pub fn has_process(&self, dir: &str) -> bool {
        match self {
            Snapshot::Empty => false,
            Snapshot::Unknown => true,
            Snapshot::Ok { idx, shares } => idx.contains(dir) || overlaps(dir, shares),
        }
    }

    /// The live check right before a removal: a fresh walk, shares read afresh.
    pub fn fresh(proc: &Proc, shares: &mut dyn Shares, dir: &str) -> bool {
        Snapshot::load(proc, shares).has_process(dir)
    }
}

/// What processes of ours hold at or below a prefix (`_gc_open_paths`): the
/// cwd and open-file targets there, as the kernel shows them (a removed one
/// keeps its " (deleted)"), and the exported paths overlapping it that a
/// tolerated smbd occupies.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Open {
    pub paths: Vec<String>,
    pub shares: Vec<String>,
}

/// Every cwd and open file of this uid's processes at or below `prefix`, one
/// walk of /proc. A pid or descriptor that has gone is nothing; a process
/// whose cwd or descriptors cannot be read is tolerated only as the worktree
/// pass tolerates it ([`Snapshot::load`]) - exiting or exited (read once more
/// after a pause, as a process can drop them a moment before it goes), a
/// system process, or smbd, which occupies the shares (read once per walk) that
/// overlap `prefix`. Anything else unreadable is None: unknown is never
/// "unused".
pub fn open_paths(proc: &Proc, prefix: &str, shares: &mut dyn Shares) -> Option<Open> {
    open_paths_with(proc, prefix, shares, &mut || std::thread::sleep(REREAD))
}

fn open_paths_with(
    proc: &Proc,
    prefix: &str,
    shares: &mut dyn Shares,
    pause: &mut dyn FnMut(),
) -> Option<Open> {
    let pids = proc.pids_of(euid()).ok()?;
    let mut open = Open::default();
    let mut smb: Option<Option<Vec<String>>> = None;
    for pid in pids {
        if links(proc, pid, prefix, &mut open.paths)
            || !runs(proc, pid)
            || is_system(&proc.comm(pid))
        {
            continue;
        }
        if is_smbd(proc, pid) {
            let s = smb.get_or_insert_with(|| shares.samba_shares()).as_ref()?;
            for x in s {
                if overlaps(prefix, std::slice::from_ref(x)) {
                    open.shares.push(x.clone());
                }
            }
            continue;
        }
        pause();
        if !links(proc, pid, prefix, &mut open.paths) && runs(proc, pid) {
            return None;
        }
    }
    Some(open)
}

/// Adds a pid's cwd and open-file targets at or below `prefix` to `out`;
/// false when one of them could not be read (gone is read: nothing).
fn links(proc: &Proc, pid: u32, prefix: &str, out: &mut Vec<String>) -> bool {
    let dir = proc.root().join(pid.to_string());
    let mut link = |p: &std::path::Path| match std::fs::read_link(p) {
        Ok(t) => {
            let t = t.to_string_lossy();
            if t.strip_prefix(prefix)
                .is_some_and(|r| r.is_empty() || r.starts_with('/') || r == " (deleted)")
            {
                out.push(t.into_owned());
            }
            true
        }
        Err(e) => e.kind() == std::io::ErrorKind::NotFound,
    };
    let mut readable = link(&dir.join("cwd"));
    match std::fs::read_dir(dir.join("fd")) {
        Ok(rd) => {
            for e in rd {
                match e {
                    Ok(e) => readable &= link(&e.path()),
                    Err(_) => readable = false,
                }
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => readable = false,
    }
    readable
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};

    struct NoShares(Option<Vec<String>>, u32);
    impl Shares for NoShares {
        fn samba_shares(&mut self) -> Option<Vec<String>> {
            self.1 += 1;
            self.0.clone()
        }
    }

    fn root(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("cel-gc-procs-{}-{tag}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    /// One fake pid of ours: a cwd link (None: unreadable), state, comm.
    fn pid(r: &Path, pid: u32, cwd: Option<&str>, state: &str, comm: &str) {
        let p = r.join(pid.to_string());
        fs::create_dir_all(p.join("task").join(pid.to_string())).unwrap();
        let uid = euid();
        fs::write(
            p.join("status"),
            format!("Uid:\t{uid}\t{uid}\t{uid}\t{uid}\n"),
        )
        .unwrap();
        let stat = format!("{pid} ({comm}) {state} 1\n");
        fs::write(p.join("stat"), &stat).unwrap();
        fs::write(p.join("task").join(pid.to_string()).join("stat"), &stat).unwrap();
        fs::write(p.join("comm"), format!("{comm}\n")).unwrap();
        if let Some(c) = cwd {
            std::os::unix::fs::symlink(c, p.join("cwd")).unwrap();
        }
    }

    #[test]
    fn a_cwd_below_the_worktree_is_live_and_one_beside_it_is_not() {
        let r = root("live");
        pid(&r, 10, Some("/w/a/sub"), "S", "bash");
        let s = Snapshot::load(&Proc::new(&r), &mut NoShares(None, 0));
        assert!(s.has_process("/w/a"));
        assert!(s.has_process("/w/a/sub"));
        assert!(!s.has_process("/w/ab"));
        assert!(!s.has_process("/w/a/sub/deeper"));
        fs::remove_dir_all(r).unwrap();
    }

    #[test]
    fn unreadable_cwds_veto_except_system_dead_and_smbd_shares() {
        let r = root("unreadable");
        pid(&r, 10, Some("/elsewhere"), "S", "bash");
        pid(&r, 11, None, "S", "systemd");
        pid(&r, 12, None, "Z", "agent");
        let p = Proc::new(&r);
        assert!(!Snapshot::load(&p, &mut NoShares(None, 0)).has_process("/w/a"));
        // smbd: only what it exports, named once per snapshot
        pid(&r, 13, None, "S", "smbd[10.0.0.2");
        pid(&r, 14, None, "S", "smbd");
        let mut sh = NoShares(Some(vec!["/w/shared".into()]), 0);
        let s = Snapshot::load(&p, &mut sh);
        assert_eq!(sh.1, 1);
        assert!(s.has_process("/w/shared/x"));
        assert!(s.has_process("/w"));
        assert!(!s.has_process("/w/a"));
        // shares that cannot be named veto everything
        assert!(Snapshot::load(&p, &mut NoShares(None, 0)).has_process("/w/a"));
        // any other unreadable live process vetoes
        pid(&r, 15, None, "S", "pi");
        assert!(Snapshot::load(&p, &mut sh).has_process("/w/a"));
        fs::remove_dir_all(r).unwrap();
    }

    #[test]
    fn an_unreadable_cwd_is_read_again_and_skipped_only_once_the_process_has_exited() {
        let r = root("exiting");
        let p = Proc::new(&r);
        let load = |pause: &mut dyn FnMut()| Snapshot::load_with(&p, &mut NoShares(None, 0), pause);
        pid(&r, 10, Some("/elsewhere"), "S", "bash");
        // gone on the re-read: an exited process, skipped
        pid(&r, 11, None, "R", "git");
        let mut n = 0;
        let s = load(&mut || {
            n += 1;
            fs::remove_dir_all(r.join("11")).unwrap();
        });
        assert_eq!(n, 1);
        assert!(!s.has_process("/w/a"));
        // a zombie (or dead) on the re-read: skipped
        for st in ["Z", "X"] {
            pid(&r, 11, None, "R", "git");
            let s = load(&mut || {
                let stat = format!("11 (git) {st} 1\n");
                fs::write(r.join("11/stat"), &stat).unwrap();
                fs::write(r.join("11/task/11/stat"), &stat).unwrap();
            });
            assert!(!s.has_process("/w/a"), "{st}");
            fs::remove_dir_all(r.join("11")).unwrap();
        }
        // readable on the re-read: counted where it is
        pid(&r, 11, None, "R", "git");
        let s = load(&mut || std::os::unix::fs::symlink("/w/a/sub", r.join("11/cwd")).unwrap());
        assert!(s.has_process("/w/a") && !s.has_process("/w/b"));
        fs::remove_dir_all(r.join("11")).unwrap();
        // still there, still running, still unreadable: everything is live
        pid(&r, 11, None, "R", "git");
        let mut n = 0;
        let s = load(&mut || n += 1);
        assert_eq!(n, 1);
        assert!(s.has_process("/w/a") && s.has_process("/anything"));
        // the system processes and smbd are decided without a pause
        fs::remove_dir_all(r.join("11")).unwrap();
        pid(&r, 12, None, "S", "systemd");
        pid(&r, 13, None, "S", "smbd");
        let mut n = 0;
        let mut sh = NoShares(Some(vec!["/w/shared".into()]), 0);
        let s = Snapshot::load_with(&p, &mut sh, &mut || n += 1);
        assert_eq!(n, 0);
        assert!(!s.has_process("/w/a"));
        fs::remove_dir_all(r).unwrap();
    }

    #[test]
    fn no_process_at_all_is_empty_and_an_unlistable_proc_unknown() {
        let r = root("empty");
        assert!(matches!(
            Snapshot::load(&Proc::new(&r), &mut NoShares(None, 0)),
            Snapshot::Empty
        ));
        let gone = r.join("nope");
        assert!(Snapshot::load(&Proc::new(gone), &mut NoShares(None, 0)).has_process("/w"));
        fs::remove_dir_all(r).unwrap();
    }

    #[test]
    fn overlaps_both_ways_and_root() {
        let s = |v: &[&str]| v.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        assert!(overlaps("/a/b", &s(&["/a"])));
        assert!(overlaps("/a", &s(&["/a/b"])));
        assert!(overlaps("/a", &s(&["/"])));
        assert!(!overlaps("/a", &s(&["/ab"])));
        assert!(!overlaps("/a", &s(&[""])));
    }

    #[test]
    fn the_system_processes_and_smbd_by_its_command_line() {
        for c in [
            "systemd",
            "(sd-pam)",
            "ssh-agent",
            "sshd-session",
            "sftp-server",
        ] {
            assert!(is_system(c), "{c}");
        }
        assert!(!is_system("sshd") && !is_system("bash"));
        let r = root("argv");
        let p = Proc::new(&r);
        for (pid, argv0, smbd) in [
            (20, "smbd: client [10.0.0.2]", true),
            (21, "/usr/sbin/smbd", true),
            (22, "smbdx", false),
        ] {
            pid_fixture(&r, pid, "worker");
            fs::write(
                r.join(pid.to_string()).join("cmdline"),
                format!("{argv0}\0-F\0"),
            )
            .unwrap();
            assert_eq!(is_smbd(&p, pid), smbd, "{argv0}");
        }
        fs::remove_dir_all(r).unwrap();
    }

    fn pid_fixture(r: &Path, n: u32, comm: &str) {
        pid(r, n, None, "S", comm);
    }

    /// A pid whose cwd and descriptors the kernel will not show: neither
    /// link reads (a regular file in place of each).
    fn unreadable(r: &Path, n: u32, state: &str, comm: &str) {
        pid(r, n, None, state, comm);
        fs::write(r.join(n.to_string()).join("cwd"), "").unwrap();
        fs::write(r.join(n.to_string()).join("fd"), "").unwrap();
    }

    #[test]
    fn open_paths_names_cwds_and_open_files_at_or_below_the_prefix() {
        let r = root("open");
        pid(&r, 10, Some("/w/a/sub"), "S", "bash");
        pid(&r, 11, Some("/elsewhere"), "S", "sleep");
        let fd = r.join("11/fd");
        fs::create_dir_all(&fd).unwrap();
        std::os::unix::fs::symlink("/w/a/README", fd.join("0")).unwrap();
        std::os::unix::fs::symlink("/w/ab/x", fd.join("1")).unwrap();
        std::os::unix::fs::symlink("/w/a (deleted)", fd.join("2")).unwrap();
        // a descriptor that has gone is nothing
        std::os::unix::fs::symlink("/w/a/gone", fd.join("3")).unwrap();
        fs::remove_file(fd.join("3")).unwrap();
        let p = Proc::new(&r);
        let mut o = open_paths(&p, "/w/a", &mut NoShares(None, 0)).unwrap();
        o.paths.sort();
        assert_eq!(o.paths, ["/w/a (deleted)", "/w/a/README", "/w/a/sub"]);
        assert!(o.shares.is_empty());
        assert_eq!(
            open_paths(&p, "/w/b", &mut NoShares(None, 0)).unwrap(),
            Open::default()
        );
        fs::remove_dir_all(r).unwrap();
    }

    #[test]
    fn open_paths_tolerates_only_exited_system_and_smbd_unreadables() {
        let r = root("open-unreadable");
        let p = Proc::new(&r);
        unreadable(&r, 10, "S", "ssh-agent");
        unreadable(&r, 11, "Z", "herdr-core");
        assert_eq!(
            open_paths(&p, "/srv/share", &mut NoShares(None, 0)),
            Some(Open::default())
        );
        // smbd occupies the shares that overlap the prefix, read once
        unreadable(&r, 12, "S", "smbd[192.0.2.7");
        unreadable(&r, 13, "S", "smbd");
        let mut sh = NoShares(Some(vec!["/srv/share".into(), "/other".into()]), 0);
        assert_eq!(
            open_paths(&p, "/srv/other", &mut sh).unwrap(),
            Open::default()
        );
        assert_eq!(sh.1, 1);
        // one line per smbd, as the bash printed them
        for prefix in ["/srv/share/wt", "/srv", "/srv/share"] {
            let o = open_paths(&p, prefix, &mut sh).unwrap();
            assert_eq!(o.shares, ["/srv/share", "/srv/share"], "{prefix}");
        }
        // shares that cannot be named: unknown
        assert_eq!(open_paths(&p, "/srv/other", &mut NoShares(None, 0)), None);
        // a zombie smbd needs none
        fs::remove_dir_all(r.join("12")).unwrap();
        fs::remove_dir_all(r.join("13")).unwrap();
        unreadable(&r, 12, "Z", "smbd");
        assert_eq!(
            open_paths(&p, "/srv/share", &mut NoShares(None, 0)),
            Some(Open::default())
        );
        // any other unreadable live process: unknown
        unreadable(&r, 14, "S", "pi");
        assert_eq!(open_paths(&p, "/srv/other", &mut sh), None);
        fs::remove_dir_all(r).unwrap();
    }

    #[test]
    fn open_paths_reads_an_unreadable_process_again_and_skips_it_only_once_exited() {
        let r = root("open-exiting");
        let p = Proc::new(&r);
        let load =
            |pause: &mut dyn FnMut()| open_paths_with(&p, "/w/a", &mut NoShares(None, 0), pause);
        // gone on the re-read: nothing
        unreadable(&r, 11, "R", "du");
        assert_eq!(
            load(&mut || fs::remove_dir_all(r.join("11")).unwrap()),
            Some(Open::default())
        );
        // readable on the re-read: counted where it is
        unreadable(&r, 11, "R", "du");
        let o = load(&mut || {
            fs::remove_file(r.join("11/cwd")).unwrap();
            fs::remove_file(r.join("11/fd")).unwrap();
            std::os::unix::fs::symlink("/w/a/sub", r.join("11/cwd")).unwrap();
        });
        assert_eq!(o.unwrap().paths, ["/w/a/sub"]);
        fs::remove_dir_all(r.join("11")).unwrap();
        // still there, still running, still unreadable: unknown
        unreadable(&r, 11, "R", "du");
        let mut n = 0;
        assert_eq!(load(&mut || n += 1), None);
        assert_eq!(n, 1);
        fs::remove_dir_all(r).unwrap();
    }

    /// Thread `tid` of `n`, its stat flags `flags`.
    fn thread(r: &Path, n: u32, tid: u32, state: &str, flags: u32) {
        let t = r.join(n.to_string()).join("task").join(tid.to_string());
        fs::create_dir_all(&t).unwrap();
        fs::write(
            t.join("stat"),
            format!("{tid} (x) {state} 1 1 1 0 -1 {flags} 0\n"),
        )
        .unwrap();
    }

    /// A process in the kernel's exit path (PF_EXITING) has no cwd while its
    /// state still reads R - on a loaded CPU for longer than the re-read
    /// waits: one ls exiting anywhere under this uid kept every worktree.
    /// It runs nothing, so it vetoes nothing, at once. A leader exiting
    /// while another thread runs is a live process, and still vetoes.
    #[test]
    fn an_exiting_process_with_no_cwd_vetoes_nothing_unless_a_thread_still_runs() {
        let r = root("pf-exiting");
        let p = Proc::new(&r);
        unreadable(&r, 11, "R", "ls");
        thread(&r, 11, 11, "R", 0x0040_000c);
        let mut n = 0;
        let s = Snapshot::load_with(&p, &mut NoShares(None, 0), &mut || n += 1);
        assert_eq!(n, 0);
        assert!(!s.has_process("/w/a"));
        let mut n = 0;
        assert_eq!(
            open_paths_with(&p, "/w/a", &mut NoShares(None, 0), &mut || n += 1),
            Some(Open::default())
        );
        assert_eq!(n, 0);
        // the leader exiting, another thread still running: live
        thread(&r, 11, 12, "S", 0x0040_0040);
        assert!(Snapshot::load_with(&p, &mut NoShares(None, 0), &mut || ()).has_process("/w/a"));
        assert_eq!(
            open_paths_with(&p, "/w/a", &mut NoShares(None, 0), &mut || ()),
            None
        );
        // no PF_EXITING: the veto it always was
        fs::remove_dir_all(r.join("11")).unwrap();
        unreadable(&r, 11, "R", "ls");
        thread(&r, 11, 11, "R", 0x0040_0040);
        assert!(Snapshot::load_with(&p, &mut NoShares(None, 0), &mut || ()).has_process("/w/a"));
        fs::remove_dir_all(r).unwrap();
    }
}
