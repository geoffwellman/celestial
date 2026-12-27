//! Whether one agent process can hear its mail, read from `/proc` (was
//! lib/run-evidence.sh `run_runtime_evidence`, `run_evidence_deaf` and
//! `_run_evidence_watcher`, the R2 recogniser, rule for rule). Those stay in
//! bash for lib/doctor.sh's `run_stripped_orchestrators`; this is the
//! steward's copy, and every read here is what the bash reads.
//!
//! Read-only observations, never a launch-policy or guard verdict: anything
//! unreadable is "cannot tell". Through the bridge, because the rules live in
//! other bash: the runtime's hook declaration (`agent_inbox_hook`) and the
//! Rex receipt rules (`_run_evidence_rex_owned`).

use super::rex;
use crate::steps::Step;
use crate::{End, Tick};
use cel_proc::procfs::{self, digits, ifs_words, Proc};
use std::cell::RefCell;
use std::collections::HashMap;
use std::path::PathBuf;

/// A children line longer than this is not read (`read -n 8192`).
const MAX_LINE: usize = 8192;
/// Nor are more children than this, per thread.
const MAX_IDS: usize = 128;
/// Nor more threads than this.
const MAX_THREADS: usize = 256;

/// `RUN_EVIDENCE_ARGV`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Argv {
    Unknown,
    Rewritten,
    Observable,
}

/// `RUN_EVIDENCE_INBOX`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Inbox {
    Unknown,
    Ok,
    Stripped,
}

const UNKNOWN: (Argv, Inbox) = (Argv::Unknown, Inbox::Unknown);

/// What the readers are rooted at, read once per step.
pub(super) struct Where {
    /// `_run_proc_root`: `${CEL_PROC_ROOT:-/proc}`.
    pub proc: Proc,
    /// `$CEL_ROOT`: the bash watcher runs `$CEL_ROOT/bin/cel`, the hook file
    /// is `$CEL_ROOT/<file>`.
    pub cel_root: String,
    /// `$(rt_bin_dir)/cel`: the Rust watcher's argv[0].
    pub rust: String,
    /// `getconf CLK_TCK`, 100 when it will not say.
    pub ticks: i64,
    /// `${CEL_INBOX_DEAF_GRACE:-180}`; None when it is not an integer (no
    /// process is then old enough to call deaf).
    pub grace: Option<i64>,
    /// The Rex folder (lib/rex.sh `_rex_state`), where the receipts are.
    pub rex: PathBuf,
    /// `agent_inbox_hook <runtime> <key>`, as first answered this step.
    pub hooks: RefCell<HashMap<(String, String), Option<String>>>,
}

impl Where {
    pub fn new(cel_root: String) -> Where {
        let root = env_or("CEL_PROC_ROOT", "/proc");
        let data = std::env::var("XDG_DATA_HOME")
            .ok()
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| {
                format!("{}/.local/share", std::env::var("HOME").unwrap_or_default())
            });
        Where {
            proc: Proc::new(root),
            cel_root,
            rust: format!("{data}/cel/bin/current/cel"),
            ticks: procfs::clk_tck().unwrap_or(100),
            grace: test_int(&env_or("CEL_INBOX_DEAF_GRACE", "180")),
            rex: super::rex_state(),
            hooks: RefCell::default(),
        }
    }
}

/// `${NAME:-default}`.
pub(super) fn env_or(name: &str, default: &str) -> String {
    std::env::var(name)
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| default.to_string())
}

/// An integer as `[ ... -ge N ]` reads one: blanks around, an optional
/// sign, digits; None where `[` would fail.
pub(super) fn test_int(s: &str) -> Option<i64> {
    let t = s.trim_matches([' ', '\t', '\n', '\r', '\x0b', '\x0c']);
    let d = t.strip_prefix(['-', '+']).unwrap_or(t);
    if !digits(d) {
        return None;
    }
    t.parse().ok()
}

/// `[[ $pid =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ]`.
fn pid_ok(pid: &str) -> bool {
    digits(pid) && pid.parse::<i64>().is_ok_and(|n| n > 1)
}

/// `${x##*/}`.
fn base(x: &str) -> &str {
    x.rsplit('/').next().unwrap_or(x)
}

/// `_run_pane_pid <pane> <cwd> <runtime>`: the pid it names, None where it
/// names none. A Rex pane is read natively (rex.rs); the bash answers only
/// where that read cannot settle it.
pub(super) fn pane_pid(
    t: &mut Tick,
    w: &Where,
    pane: &str,
    cwd: &str,
    rt: &str,
) -> Step<Option<String>> {
    if pane.starts_with("rex/") {
        match rex::pane_pid(&w.rex, pane, rt, cwd) {
            rex::Pane::Found(pid) => return Ok(Some(pid)),
            rex::Pane::Missing => return Ok(None),
            rex::Pane::Unsure => {}
        }
    }
    if !t.ok(&["_run_pane_pid", pane, cwd, rt])? {
        return Ok(None);
    }
    t.b.get("_RUN_PID")
        .map(Some)
        .map_err(|e| End::Fail(crate::died(e)))
}

/// `run_runtime_evidence <runtime> <name> <pane> <cwd> <pid>`: what argv
/// shows and whether the inbox hook is in it.
pub(super) fn runtime(
    t: &mut Tick,
    w: &Where,
    rt: &str,
    name: &str,
    pane: &str,
    cwd: &str,
    pid: &str,
) -> Step<(Argv, Inbox)> {
    if !matches!(rt, "pi" | "omp" | "opencode" | "claude" | "codex" | "agy") || !pid_ok(pid) {
        return Ok(UNKNOWN);
    }
    if !w.proc.cwd_is(pid, cwd) {
        return Ok(UNKNOWN);
    }
    let Some(start) = w.proc.start_time(pid) else {
        return Ok(UNKNOWN);
    };
    let argv = match w.proc.args(pid) {
        Some(a) if !a.is_empty() => a,
        _ => return Ok(UNKNOWN),
    };
    let bare = argv[1..].iter().all(String::is_empty);
    let pi = rt == "pi" && base(&argv[0]) == "pi";
    if pane.starts_with("rex/") && !rex::owned(&w.rex, rt, name, pane, cwd, pid, &start) {
        let argv = if pi && bare {
            Argv::Rewritten
        } else {
            Argv::Unknown
        };
        return Ok((argv, Inbox::Unknown));
    }
    let mut ev = (Argv::Observable, Inbox::Unknown);
    // Native title rewriting zero-fills the old argv storage: trailing empty
    // words, not surviving launch flags.
    if pi && bare {
        ev.0 = Argv::Rewritten;
        if watcher(w, pid, cwd) {
            ev.1 = Inbox::Ok;
        }
    } else if rt == "pi" || rt == "omp" {
        let flag = hook(t, w, rt, "flag")?.unwrap_or_default();
        let file = hook(t, w, rt, "file")?.unwrap_or_default();
        if !flag.is_empty() && !file.is_empty() {
            let want = format!("{}/{file}", w.cel_root);
            let joined = format!("{flag}={want}");
            let has = argv.iter().enumerate().any(|(i, a)| {
                (*a == flag && argv.get(i + 1).map_or("", String::as_str) == want) || *a == joined
            });
            ev.1 = if has { Inbox::Ok } else { Inbox::Stripped };
        }
    }
    if w.proc.start_time(pid).as_deref() != Some(start.as_str()) {
        return Ok(UNKNOWN);
    }
    Ok(ev)
}

/// `x="$(agent_inbox_hook <runtime> <key> 2>/dev/null)"`, None when it
/// failed: what the manifest says of a runtime, asked once a step.
pub(super) fn hook(t: &mut Tick, w: &Where, rt: &str, key: &str) -> Step<Option<String>> {
    let at = (rt.to_string(), key.to_string());
    if let Some(known) = w.hooks.borrow().get(&at) {
        return Ok(known.clone());
    }
    let r = t.ask_quiet(&["agent_inbox_hook", rt, key])?;
    let said = r.ok().then_some(r.out);
    w.hooks.borrow_mut().insert(at, said.clone());
    Ok(said)
}

/// A thread's children list, bounded: None when it cannot be read or is
/// over a bound.
fn child_ids(p: &Proc, pid: &str, tid: &str) -> Option<Vec<String>> {
    let line = p.children(pid, tid, MAX_LINE)?;
    if line.chars().count() >= MAX_LINE {
        return None;
    }
    let ids: Vec<String> = ifs_words(&line).map(str::to_string).collect();
    (ids.len() <= MAX_IDS).then_some(ids)
}

/// `run_evidence_deaf <pid>`: the hook is loaded but not listening - up past
/// the grace, every thread's children readable and bounded, and no child at
/// all with `inbox watch` and `--parent <pid>` in its argv. Anything
/// unreadable is not deaf.
pub(super) fn deaf(w: &Where, pid: &str) -> bool {
    if !pid_ok(pid) {
        return false;
    }
    let Some(start) = w.proc.start_time(pid) else {
        return false;
    };
    let Some(up) = w.proc.uptime_word().filter(|u| digits(u)) else {
        return false;
    };
    let (Ok(up), Ok(st), Some(grace)) = (up.parse::<i64>(), start.parse::<i64>(), w.grace) else {
        return false;
    };
    if up - st / w.ticks < grace {
        return false;
    }
    let threads = w.proc.threads_with_children(pid);
    if threads.is_empty() || threads.len() > MAX_THREADS {
        return false;
    }
    for tid in &threads {
        let Some(ids) = child_ids(&w.proc, pid, tid) else {
            return false;
        };
        for c in ids.iter().filter(|c| digits(c)) {
            let Some(args) = w.proc.args(c) else {
                return false;
            };
            let watch = args.windows(2).any(|p| p[0] == "inbox" && p[1] == "watch");
            let parent = args.windows(2).any(|p| p[0] == "--parent" && p[1] == pid);
            if watch && parent {
                return false;
            }
        }
    }
    w.proc.start_time(pid).as_deref() == Some(start.as_str())
}

/// `_run_evidence_watcher <root> <pid> <cwd>`: a direct child, in the
/// agent's cwd, whose argv is exactly the hook's watcher in either shape -
/// bash, `bash $CEL_ROOT/bin/cel inbox watch <options>`, or Rust,
/// `<rt_bin_dir>/cel inbox watch <options>` - with one `--parent <pid>` and
/// nothing but `--workspace`/`--for`/`--all-workspaces` beside it, its
/// parent and start identity the same after the read.
pub(super) fn watcher(w: &Where, pid: &str, cwd: &str) -> bool {
    let Some(ids) = child_ids(&w.proc, pid, pid) else {
        return false;
    };
    let bash = format!("{}/bin/cel", w.cel_root);
    for c in ids.iter().filter(|c| digits(c)) {
        if w.proc.ppid_digits(c) != pid || !w.proc.cwd_is(c, cwd) {
            continue;
        }
        let Some(start) = w.proc.start_time(c) else {
            continue;
        };
        let Some(args) = w.proc.args(c) else {
            continue;
        };
        let n = args.len();
        let mut i = if n >= 6
            && base(&args[0]) == "bash"
            && args[1] == bash
            && args[2] == "inbox"
            && args[3] == "watch"
        {
            4
        } else if n >= 5 && args[0] == w.rust && args[1] == "inbox" && args[2] == "watch" {
            3
        } else {
            continue;
        };
        let at = |i: usize| args.get(i).map_or("", String::as_str);
        let (mut parents, mut value) = (0, "");
        while i < n {
            match args[i].as_str() {
                "--parent" => {
                    parents += 1;
                    i += 1;
                    value = at(i);
                }
                "--workspace" | "--for" => {
                    i += 1;
                    if at(i).is_empty() {
                        break;
                    }
                }
                "--all-workspaces" => {}
                _ => break,
            }
            i += 1;
        }
        if i != n || parents != 1 || value != pid {
            continue;
        }
        if w.proc.ppid_digits(c) != pid || w.proc.start_time(c).as_deref() != Some(start.as_str()) {
            continue;
        }
        return true;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};

    struct Fx {
        d: PathBuf,
        w: Where,
    }
    impl Drop for Fx {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.d);
        }
    }

    fn fx(tag: &str) -> Fx {
        let d = std::env::temp_dir().join(format!("cel-hooks-{}-{tag}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join("proc")).unwrap();
        fs::create_dir_all(d.join("cwd")).unwrap();
        fs::write(d.join("proc/uptime"), "100000.50 1.00\n").unwrap();
        let w = Where {
            proc: Proc::new(d.join("proc")),
            cel_root: "/cel".into(),
            rust: "/data/cel/bin/current/cel".into(),
            ticks: 100,
            grace: Some(180),
            rex: d.join("rex"),
            hooks: RefCell::default(),
        };
        Fx { d, w }
    }

    fn proc(f: &Fx, pid: &str, ppid: &str, start: u64, argv: &[&str]) {
        let p = f.d.join("proc").join(pid);
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(p.join("task").join(pid)).unwrap();
        let zeros = "0 ".repeat(17);
        fs::write(
            p.join("stat"),
            format!("{pid} (x) S {ppid} {zeros}{start} 0\n"),
        )
        .unwrap();
        fs::write(p.join("status"), format!("Name:\tx\nPPid:\t{ppid}\n")).unwrap();
        let mut c = Vec::new();
        for a in argv {
            c.extend_from_slice(a.as_bytes());
            c.push(0);
        }
        fs::write(p.join("cmdline"), c).unwrap();
        std::os::unix::fs::symlink(f.d.join("cwd"), p.join("cwd")).unwrap();
        fs::write(p.join("task").join(pid).join("children"), "").unwrap();
    }

    fn child(f: &Fx, pid: &str, tid: &str, ids: &str) {
        let t = f.d.join("proc").join(pid).join("task").join(tid);
        fs::create_dir_all(&t).unwrap();
        fs::write(t.join("children"), ids).unwrap();
    }

    fn cwd(f: &Fx) -> String {
        f.d.join("cwd").to_string_lossy().into_owned()
    }

    #[test]
    fn deaf_needs_an_old_process_and_no_watcher_child() {
        let f = fx("deaf");
        proc(&f, "410", "1", 777, &["omp"]);
        assert!(deaf(&f.w, "410"));
        proc(
            &f,
            "411",
            "410",
            778,
            &["/x/cel", "inbox", "watch", "--stray", "--parent", "410"],
        );
        child(&f, "410", "410", "411 ");
        assert!(!deaf(&f.w, "410"), "any child with the words is a watcher");
        // on another thread's list too
        child(&f, "410", "410", "");
        child(&f, "410", "412", "411 ");
        assert!(!deaf(&f.w, "410"));
        fs::remove_dir_all(f.d.join("proc/410/task/412")).unwrap();
        // a child that vanished mid-read proves nothing
        child(&f, "410", "410", "999 ");
        assert!(!deaf(&f.w, "410"));
        child(&f, "410", "410", &"5 ".repeat(129));
        assert!(!deaf(&f.w, "410"), "unbounded children");
        child(&f, "410", "410", "");
        // young, unknown age, unreadable children
        fs::write(f.d.join("proc/uptime"), "100.00 0.00\n").unwrap();
        assert!(!deaf(&f.w, "410"));
        fs::remove_file(f.d.join("proc/uptime")).unwrap();
        assert!(!deaf(&f.w, "410"));
        fs::write(f.d.join("proc/uptime"), "100000.00 0.00\n").unwrap();
        assert!(deaf(&f.w, "410"));
        fs::remove_file(f.d.join("proc/410/task/410/children")).unwrap();
        assert!(!deaf(&f.w, "410"));
        assert!(!deaf(&f.w, "1"));
        assert!(!deaf(&f.w, "41x"));
    }

    #[test]
    fn deaf_grace_is_seconds_since_start() {
        let mut f = fx("grace");
        // up 100000s, started at 99900s: 100s old
        proc(&f, "410", "1", 9_990_000, &["omp"]);
        assert!(!deaf(&f.w, "410"));
        f.w.grace = Some(100);
        assert!(deaf(&f.w, "410"));
        f.w.grace = None;
        assert!(!deaf(&f.w, "410"));
    }

    #[test]
    fn watcher_is_exact_in_either_shape() {
        let f = fx("watch");
        let c = cwd(&f);
        proc(&f, "410", "1", 777, &["pi"]);
        child(&f, "410", "410", "411 ");
        let ok: [&[&str]; 4] = [
            &[
                "/bin/bash",
                "/cel/bin/cel",
                "inbox",
                "watch",
                "--parent",
                "410",
            ],
            &[
                "bash",
                "/cel/bin/cel",
                "inbox",
                "watch",
                "--workspace",
                "w",
                "--for",
                "x",
                "--parent",
                "410",
            ],
            &[
                "/data/cel/bin/current/cel",
                "inbox",
                "watch",
                "--parent",
                "410",
            ],
            &[
                "/data/cel/bin/current/cel",
                "inbox",
                "watch",
                "--all-workspaces",
                "--parent",
                "410",
            ],
        ];
        for a in ok {
            proc(&f, "411", "410", 778, a);
            assert!(watcher(&f.w, "410", &c), "{a:?}");
        }
        let bad: [&[&str]; 7] = [
            &[
                "/data/cel/bin/current/cel",
                "inbox",
                "watch",
                "--parent",
                "4100",
            ],
            &[
                "/data/cel/bin/current/cel",
                "inbox",
                "watch",
                "--parent",
                "410",
                "--parent",
                "410",
            ],
            &[
                "/data/cel/bin/current/cel",
                "inbox",
                "watch",
                "--parent",
                "410",
                "--stray",
            ],
            &["/data/cel/bin/current/cel", "inbox", "watch", "--parent"],
            &[
                "/tmp/forged/cel/bin/current/cel",
                "inbox",
                "watch",
                "--parent",
                "410",
            ],
            &[
                "bash",
                "/tmp/forged/bin/cel",
                "inbox",
                "watch",
                "--parent",
                "410",
            ],
            &["sh", "/cel/bin/cel", "inbox", "watch", "--parent", "410"],
        ];
        for a in bad {
            proc(&f, "411", "410", 778, a);
            assert!(!watcher(&f.w, "410", &c), "{a:?}");
        }
        // a trailing --workspace with no value stops the walk at the end: exact
        proc(
            &f,
            "411",
            "410",
            778,
            &[
                "/data/cel/bin/current/cel",
                "inbox",
                "watch",
                "--parent",
                "410",
                "--workspace",
            ],
        );
        assert!(watcher(&f.w, "410", &c));
        // not a direct child; another cwd
        proc(
            &f,
            "411",
            "409",
            778,
            &[
                "/data/cel/bin/current/cel",
                "inbox",
                "watch",
                "--parent",
                "410",
            ],
        );
        assert!(!watcher(&f.w, "410", &c));
        proc(
            &f,
            "411",
            "410",
            778,
            &[
                "/data/cel/bin/current/cel",
                "inbox",
                "watch",
                "--parent",
                "410",
            ],
        );
        fs::create_dir_all(f.d.join("elsewhere")).unwrap();
        let other = f.d.join("elsewhere");
        assert!(!watcher(&f.w, "410", other.to_str().unwrap()));
        assert!(watcher(&f.w, "410", &c));
        assert!(!watcher(
            &f.w,
            "410",
            Path::new("/nonexistent").to_str().unwrap()
        ));
    }

    #[test]
    fn integers_read_as_test_reads_them() {
        assert_eq!(test_int(" 120 "), Some(120));
        assert_eq!(test_int("-5"), Some(-5));
        assert_eq!(test_int("+5"), Some(5));
        assert_eq!(test_int("1m"), None);
        assert_eq!(test_int(""), None);
        assert_eq!(base("/usr/bin/pi"), "pi");
        assert_eq!(base("pi"), "pi");
        assert_eq!(base("x/"), "");
    }
}
