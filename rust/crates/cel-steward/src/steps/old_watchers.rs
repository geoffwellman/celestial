//! `old_watchers`: a mail watcher that still runs an earlier build is ended,
//! and its agent's inbox hook starts one of the installed build.
//!
//! WHY. An agent's hook (tools/hooks/inbox.omp.ts) starts `cel inbox watch
//! --parent <agent>` once, and that process lives as long as the agent: an
//! update changed nothing for it. On 26 December 2026 all 17 watchers on the
//! box ran a build older than the installed one, by up to 15 days. A fix to the
//! watcher reached nobody, and a watcher older than the mail store reads only
//! the mailbox files: after its workspace moves to the store it would sit there
//! looking well and announce nothing.
//!
//! WHICH ONE. A process of this user whose argv is the hook's own, `<data>/cel/
//! bin/current/cel inbox watch ... --parent <its parent>`, and whose program
//! file is another build's in that same folder. `current` is resolved when a
//! program starts, so a watcher started after an install is never one of them:
//! each is ended once, and nothing here can loop. A watcher somebody else
//! starts (no `--parent`, or not its parent's) has no hook to bring it back,
//! and is left alone.
//!
//! WHAT IT COSTS THE AGENT. Nothing of its turn. The hook starts the new
//! watcher about two seconds later and then counts the unread mail, so what
//! arrived in between wakes the agent all the same.

use super::procs::term;
use crate::say::ok;
use crate::End;
use cel_proc::procfs::{euid, Proc};
use std::path::Path;

pub(crate) fn run() -> End {
    // The real /proc, never CEL_PROC_ROOT: what is found here gets a signal.
    let p = Proc::default();
    let mut ended = 0;
    for (pid, start) in old(&p, &crate::data_dir().join("cel/bin"), euid()) {
        let pid = pid.to_string();
        if p.start_time(&pid).as_deref() == Some(start.as_str()) && term(&pid) {
            ended += 1;
        }
    }
    if ended > 0 {
        let s = if ended == 1 { "" } else { "s" };
        ok(&format!(
            "old watchers: ended {ended} mail watcher{s} of an earlier build; each agent's hook starts a new one"
        ));
    }
    End::Ok
}

/// The hook's watchers that run another build than the one `<bin>/current`
/// names: each one's pid and start time.
fn old(p: &Proc, bin: &Path, uid: u32) -> Vec<(u32, String)> {
    let (Ok(builds), Ok(now)) = (bin.canonicalize(), bin.join("current/cel").canonicalize()) else {
        return Vec::new();
    };
    let argv0 = bin.join("current/cel").to_string_lossy().into_owned();
    let mut found = Vec::new();
    for pid in p.pids_of(uid).unwrap_or_default() {
        let id = pid.to_string();
        let Some(start) = p.start_time(&id) else {
            continue;
        };
        if !p
            .args(&id)
            .is_some_and(|a| hooks_own(&a, &argv0, &p.ppid_digits(&id)))
        {
            continue;
        }
        if p.exe(pid)
            .is_some_and(|exe| exe != now && exe.starts_with(&builds))
        {
            found.push((pid, start));
        }
    }
    found
}

/// Whether argv is the hook's: `<argv0> inbox watch ...` with one `--parent`,
/// and that is the process's parent.
fn hooks_own(args: &[String], argv0: &str, ppid: &str) -> bool {
    let [cel, inbox, watch, rest @ ..] = args else {
        return false;
    };
    let mut parents = rest.windows(2).filter(|w| w[0] == "--parent");
    cel == argv0
        && inbox == "inbox"
        && watch == "watch"
        && parents.next().is_some_and(|w| w[1] == ppid)
        && parents.next().is_none()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;
    use std::path::PathBuf;

    /// A data folder with two builds, `new` current, and an empty /proc.
    struct Box_ {
        root: PathBuf,
    }

    impl Box_ {
        fn new(name: &str) -> Box_ {
            let root =
                std::env::temp_dir().join(format!("old-watchers-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            for b in ["was", "new"] {
                fs::create_dir_all(root.join("bin").join(b)).unwrap();
                fs::write(root.join("bin").join(b).join("cel"), "").unwrap();
            }
            fs::create_dir_all(root.join("proc")).unwrap();
            symlink("new", root.join("bin/current")).unwrap();
            Box_ { root }
        }

        /// A process of uid 7 with this parent, program file and argv; `$cel`
        /// is the path the hook starts.
        fn proc(&self, pid: u32, ppid: u32, exe: &str, args: &str) {
            let d = self.root.join("proc").join(pid.to_string());
            fs::create_dir_all(&d).unwrap();
            let stat = format!("{pid} (cel) S {ppid} {}{} 0\n", "0 ".repeat(17), pid * 10);
            fs::write(d.join("stat"), stat).unwrap();
            fs::write(
                d.join("status"),
                format!("Name:\tcel\nPPid:\t{ppid}\nUid:\t7\t7\t7\t7\n"),
            )
            .unwrap();
            let cel = self.root.join("bin/current/cel");
            let argv = args
                .replace("$cel", cel.to_str().unwrap())
                .replace(' ', "\0");
            fs::write(d.join("cmdline"), format!("{argv}\0")).unwrap();
            symlink(
                exe.replace('$', self.root.join("bin").to_str().unwrap()),
                d.join("exe"),
            )
            .unwrap();
        }

        fn old(&self) -> Vec<u32> {
            old(
                &Proc::new(self.root.join("proc")),
                &self.root.join("bin"),
                7,
            )
            .into_iter()
            .map(|(pid, _)| pid)
            .collect()
        }
    }

    impl Drop for Box_ {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    const WATCH: &str = "$cel inbox watch --all-workspaces --for widget-orch --parent 100";

    #[test]
    fn a_watcher_of_another_build_is_old_and_one_of_the_installed_build_is_not() {
        let b = Box_::new("builds");
        b.proc(201, 100, "$/was/cel", WATCH);
        b.proc(202, 100, "$/new/cel", WATCH);
        // the update has removed the build it runs
        b.proc(203, 100, "$/gone/cel (deleted)", WATCH);
        // the same build, installed again over itself
        b.proc(204, 100, "$/new/cel (deleted)", WATCH);
        assert_eq!(b.old(), [201, 203]);
    }

    #[test]
    fn only_a_watcher_its_parents_hook_started_is_ended() {
        let b = Box_::new("whose");
        // by hand, for no agent: nothing would start it again
        b.proc(301, 100, "$/was/cel", "$cel inbox watch --for root");
        // for another process than its parent
        b.proc(302, 100, "$/was/cel", "$cel inbox watch --parent 999");
        // another command, another program, a build outside the folder
        b.proc(303, 100, "$/was/cel", "$cel inbox wait --parent 100");
        b.proc(
            304,
            100,
            "$/was/cel",
            "/elsewhere/cel inbox watch --parent 100",
        );
        b.proc(305, 100, "/elsewhere/cel", WATCH);
        assert_eq!(b.old(), [0u32; 0]);
    }

    #[test]
    fn with_no_installed_build_nothing_is_old() {
        let b = Box_::new("none");
        b.proc(401, 100, "$/was/cel", WATCH);
        fs::remove_file(b.root.join("bin/current")).unwrap();
        assert_eq!(b.old(), [0u32; 0]);
    }
}
