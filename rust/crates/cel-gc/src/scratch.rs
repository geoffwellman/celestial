//! The scratch folder cel's own tests and probes leave behind: `~/.cache/cel-tmp`.
//!
//! A FOLDER GOES ONLY WHEN ALL OF THESE HOLD, and the rest is kept with its reason:
//! - its NAME is one cel makes for its tests and probes ([`name_family`]). An agent's
//!   own notes, scripts and folders are never looked at, and a plain file is never a
//!   candidate;
//! - it is a folder, not a link: a link is named and kept, and never followed;
//! - the whole folder can be read, following no link (a link is sized and aged as the
//!   link), and nothing in it changed in the last day ([`MIN_AGE`]);
//! - no process of this user has it as a working directory, a root, an open file or a
//!   mapped file ([`Proof`]), and every such process could be read. One process whose
//!   proof cannot be read keeps every folder: nothing is then provably unused;
//! - a second read of /proc, taken just before the removals, still shows it unused.
//!
//! Removal is `remove_dir_all`, which removes a link inside a folder as a link and never
//! the file it points to.

use crate::procs::{overlaps, Shares};
use cel_proc::procfs::Proc;
use std::fs;
use std::path::Path;
use std::time::{Duration, SystemTime};

/// The folder under the home directory that is swept.
pub const ROOT: &str = ".cache/cel-tmp";

/// A folder is swept only when nothing in it changed for this long.
pub const MIN_AGE: Duration = Duration::from_secs(86_400);

/// mkdtemp prefixes the node tests make (tests/bots*.test.mjs, tools/dash/pulls.test.mjs),
/// each followed by the six characters mkdtemp adds.
const NODE_PREFIXES: &[&str] = &[
    "botsession-",
    "botsreaders-",
    "botsrun-",
    "bots-",
    "risk-media-",
    "risk-broken-",
    "risk-branches-",
    "pv-state-",
];

/// The literal prefixes of the folders cel's Rust tests make under `std::env::temp_dir()`, each as
/// written in its `format!`, up to the first placeholder. The scan test in scratch/tests.rs finds
/// every such literal in rust/crates and fails when one is not listed here, so a new test cannot
/// be forgotten; and it fails when a listed prefix is no longer made by any test.
const RUST_PREFIXES: &[&str] = &[
    "cel-a2a-proc-",
    "cel-a2a-runs-",
    "cel-a2a-start-",
    "cel-adopt-",
    "cel-bridge-",
    "cel-clock-",
    "cel-collect-",
    "cel-dead-",
    "cel-df-",
    "cel-dispatch-",
    "cel-engine-",
    "cel-example-",
    "cel-gateway-door-",
    "cel-gc-cache-",
    "cel-gc-glob-",
    "cel-gc-ident-",
    "cel-gc-panes-",
    "cel-gc-procs-",
    "cel-gc-retire-",
    "cel-gc-scratch-",
    "cel-gc-skips-",
    "cel-gc-smb-",
    "cel-gc-state-",
    "cel-hands-",
    "cel-headroom-test-",
    "cel-hooks-",
    "cel-inbox-flock-",
    "cel-inbox-launch-",
    "cel-inbox-race-",
    "cel-index-",
    "cel-index-cache-",
    "cel-index-same-",
    "cel-journal-",
    "cel-lock-",
    "cel-mail-",
    "cel-mbs-",
    "cel-mbx-",
    "cel-notice-",
    "cel-notice-bad-",
    "cel-notice-q-",
    "cel-notice-talk-",
    "cel-offload-",
    "cel-orch-dir-",
    "cel-proc-",
    "cel-proxy-ka-",
    "cel-recurring-",
    "cel-relay-",
    "cel-run-",
    "cel-say-",
    "cel-sbx-test-",
    "cel-shared-",
    "cel-start-",
    "cel-state-",
    "cel-steps-",
    "cel-steward-beside-",
    "cel-steward-bg-",
    "cel-steward-claim-",
    "cel-steward-gradlew-",
    "cel-steward-mem-",
    "cel-steward-meminfo-",
    "cel-steward-ring-",
    "cel-steward-runner-",
    "cel-steward-sbx-",
    "cel-steward-serial-",
    "cel-steward-term-",
    "cel-suite-",
    "cel-verdicts-",
    "cel-watch-",
    "cel-watchdog-flock-",
    "cel-watchdog-race-",
    "cel-wd-conf-",
    "cel-wd-suite-",
];

fn six_alnum(s: &str) -> bool {
    s.len() == 6 && s.bytes().all(|b| b.is_ascii_alphanumeric())
}

/// The family of a folder name cel's own tests and probes make, or None. Each rule is a
/// literal in a test or probe, cited where it is made:
/// - `cel-tests.XXXXXX`: the run's folder (tests/run.sh, `mktemp -d $TMPDIR/cel-tests.XXXXXX`);
/// - `cel-chrome-XXXXXX`: a browser profile of the QA probe (tools/qa-record/chrome.mjs);
/// - the NODE_PREFIXES: the node tests' folders (`mkdtempSync`);
/// - a `cel-` prefix from RUST_PREFIXES, then a pid, a tag or 12 hex (see rust_test_name): the
///   Rust tests' folders under `std::env::temp_dir()`. A name with a dot is a file the product
///   writes (a `.bundle`), so it never matches.
pub fn name_family(name: &str) -> Option<&'static str> {
    if let Some(s) = name.strip_prefix("cel-tests.") {
        return six_alnum(s).then_some("suite run");
    }
    if let Some(s) = name.strip_prefix("cel-chrome-") {
        return six_alnum(s).then_some("browser profile");
    }
    for p in NODE_PREFIXES {
        if let Some(s) = name.strip_prefix(p) {
            return six_alnum(s).then_some("node test");
        }
    }
    rust_test_name(name).then_some("rust test")
}

/// What a Rust test appends after its listed prefix: one to three `-`-joined words (a pid, a tag,
/// a test name), each of lowercase letters, digits or `_`, and at least one of them a pid (all
/// digits) or 12 hex digits. The prefix decides whose folder it is; this only checks the rest has
/// the shape the test makes, so `cel-notes-261223` or `cel-gc-notes-261223` is not one of cel's.
fn rust_test_name(name: &str) -> bool {
    RUST_PREFIXES.iter().any(|p| {
        name.strip_prefix(p).is_some_and(|rest| {
            let parts: Vec<&str> = rest.split('-').collect();
            parts.len() <= 3
                && parts.iter().all(|q| {
                    !q.is_empty()
                        && q.bytes()
                            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
                })
                && parts.iter().any(|q| {
                    q.bytes().all(|b| b.is_ascii_digit())
                        || (q.len() == 12 && q.bytes().all(|b| b.is_ascii_hexdigit()))
                })
        })
    })
}

/// One folder's outcome: what it is, its size and why it went or stayed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Removed {
    pub name: String,
    pub bytes: u64,
    pub reason: String,
}

/// What a sweep decided. `kept` holds the reason for each folder that stayed.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Sweep {
    /// Folders removed (or, in a dry run, that would be), with their size and reason.
    pub removed: Vec<Removed>,
    pub kept: Vec<(String, String)>,
    /// Set when the scratch folder itself could not be looked at.
    pub note: Option<String>,
}

/// One process's hold on a path under the scratch folder: the process, and how it holds it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Held {
    pub pid: u32,
    pub how: &'static str,
    pub path: String,
}

/// Every hold of this user's processes on the scratch folder, read from /proc. `unreadable`
/// names the first proof that could not be read from a process still running: then nothing
/// is provably unused, and every folder stays.
#[derive(Debug, Default)]
pub struct Proof {
    pub held: Vec<Held>,
    pub unreadable: Option<String>,
}

impl Proof {
    /// Reads the holds of every process of `uid`. `root` is the scratch folder's real path
    /// (/proc names real paths), and only paths under it are kept. A Samba worker that cannot be
    /// read holds only what the shares it exports name: when they are known and none overlaps
    /// `root`, it cannot hold a folder here (the worktree pass's own rule, procs.rs).
    pub fn load(proc: &Proc, uid: u32, root: &str, shares: &mut dyn Shares) -> Proof {
        let mut p = Proof::default();
        let pids = match proc.pids_of(uid) {
            Ok(v) => v,
            Err(e) => {
                p.unreadable = Some(format!("the process list cannot be read ({e})"));
                return p;
            }
        };
        let samba_outside = matches!(shares.samba_shares(), Some(list) if !overlaps(root, &list));
        for pid in pids {
            if let Err(why) = hold(proc, pid, root, &mut p.held, samba_outside) {
                p.unreadable.get_or_insert(why);
            }
        }
        p
    }

    /// The first hold on `dir` itself or on anything under it.
    pub fn holder(&self, dir: &str) -> Option<&Held> {
        self.held
            .iter()
            .find(|h| h.path == dir || h.path.strip_prefix(dir).is_some_and(|r| r.starts_with('/')))
    }
}

/// `pid` still runs its program: not gone, not a zombie or dead, not exiting. Such a
/// process holds nothing, so its unreadable proofs are not a reason to keep anything.
fn runs(proc: &Proc, pid: u32) -> bool {
    proc.exists(pid) && proc.alive(pid) && !proc.exiting(pid)
}

/// The processes whose unreadable proofs do not count: those that cannot sit in a folder of ours
/// (procs.rs's own list), and a Samba worker when its exports lie outside `samba_outside`'s root.
fn exempt(proc: &Proc, pid: u32, samba_outside: bool) -> bool {
    crate::procs::is_system(&proc.comm(pid))
        || (samba_outside && crate::procs::is_smbd(proc, pid))
}

/// Records one hold when `path` is under the scratch folder (a " (deleted)" suffix is part of
/// the path the kernel shows, and the file still held, so it is stripped and counted).
fn note(path: &str, pid: u32, how: &'static str, root: &str, held: &mut Vec<Held>) {
    let p = path.strip_suffix(" (deleted)").unwrap_or(path);
    if p.len() > root.len() && p.starts_with(root) && p.as_bytes()[root.len()] == b'/' {
        held.push(Held {
            pid,
            how,
            path: p.to_string(),
        });
    }
}

/// The path a `maps` line names: the sixth field, which may hold spaces. None for an
/// anonymous mapping or a bracketed one such as [heap].
fn map_path(line: &str) -> Option<&str> {
    let mut rest = line;
    for _ in 0..5 {
        rest = rest.trim_start();
        let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
        rest = &rest[end..];
    }
    let p = rest.trim_start();
    p.starts_with('/').then_some(p)
}

/// Reads one process's holds into `held`. Err names the first proof that could not be read
/// from a process that still runs and is not exempt.
fn hold(
    proc: &Proc,
    pid: u32,
    root: &str,
    held: &mut Vec<Held>,
    samba_outside: bool,
) -> Result<(), String> {
    // a process that no longer runs holds nothing, whatever its links still say
    if !runs(proc, pid) {
        return Ok(());
    }
    let base = proc.root().join(pid.to_string());
    let lenient = exempt(proc, pid, samba_outside);
    let unreadable = |what: String, e: std::io::Error| -> Result<(), String> {
        if lenient || !runs(proc, pid) {
            Ok(())
        } else {
            Err(format!("pid {pid} {what}: {e}"))
        }
    };
    for (name, how) in [("cwd", "working directory"), ("root", "root")] {
        match fs::read_link(base.join(name)) {
            Ok(p) => note(&p.to_string_lossy(), pid, how, root, held),
            Err(e) => unreadable(name.to_string(), e)?,
        }
    }
    match fs::read_dir(base.join("fd")) {
        Ok(rd) => {
            for ent in rd.flatten() {
                match fs::read_link(ent.path()) {
                    Ok(p) => note(&p.to_string_lossy(), pid, "open file", root, held),
                    Err(e) => unreadable("open files".to_string(), e)?,
                }
            }
        }
        Err(e) => unreadable("open files".to_string(), e)?,
    }
    match fs::read_to_string(base.join("maps")) {
        Ok(text) => {
            for line in text.lines() {
                if let Some(p) = map_path(line) {
                    note(p, pid, "mapped file", root, held);
                }
            }
        }
        Err(e) => unreadable("mapped files".to_string(), e)?,
    }
    Ok(())
}

/// How long a folder has been untouched, and what it holds. `Young` as soon as anything in
/// it changed within [`MIN_AGE`]; `Err` when some of it cannot be read.
enum Age {
    Young,
    Old { bytes: u64, days: u64 },
}

fn age_and_size(dir: &Path, now: SystemTime) -> Result<Age, String> {
    let top = fs::symlink_metadata(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let mut newest = top
        .modified()
        .map_err(|e| format!("{}: {e}", dir.display()))?;
    if is_young(now, newest) {
        return Ok(Age::Young);
    }
    let mut bytes = 0u64;
    let mut stack = vec![dir.to_path_buf()];
    while let Some(d) = stack.pop() {
        let rd = fs::read_dir(&d).map_err(|e| format!("{}: {e}", d.display()))?;
        for ent in rd {
            let ent = ent.map_err(|e| format!("{}: {e}", d.display()))?;
            let p = ent.path();
            // DirEntry::metadata does not follow a link: a link is sized and aged as itself.
            let md = ent
                .metadata()
                .map_err(|e| format!("{}: {e}", p.display()))?;
            let m = md.modified().map_err(|e| format!("{}: {e}", p.display()))?;
            if is_young(now, m) {
                return Ok(Age::Young);
            }
            newest = newest.max(m);
            if md.is_dir() {
                stack.push(p);
            } else {
                bytes += md.len();
            }
        }
    }
    let days = now
        .duration_since(newest)
        .map_or(0, |d| d.as_secs() / 86_400);
    Ok(Age::Old { bytes, days })
}

/// Changed within the last day - or in the future, which is no proof of age.
fn is_young(now: SystemTime, m: SystemTime) -> bool {
    match now.duration_since(m) {
        Ok(age) => age < MIN_AGE,
        Err(_) => true,
    }
}

/// Why a folder must stay for its holds, or None when nothing holds it.
fn blocked(proof: &Proof, dir: &str) -> Option<String> {
    if let Some(why) = &proof.unreadable {
        return Some(format!("proof unreadable: {why}"));
    }
    proof
        .holder(dir)
        .map(|h| format!("in use: pid {} ({})", h.pid, h.how))
}

/// The sweep of `home`'s scratch folder. Nothing is removed when `dry` is set: the same
/// folders are listed as the real run would remove.
pub fn sweep(
    home: &Path,
    proc: &Proc,
    uid: u32,
    now: SystemTime,
    dry: bool,
    shares: &mut dyn Shares,
) -> Sweep {
    let mut s = Sweep::default();
    let root = home.join(ROOT);
    match fs::symlink_metadata(&root) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return s,
        Err(e) => {
            s.note = Some(format!("{}: cannot be read ({e})", root.display()));
            return s;
        }
        Ok(m) if m.file_type().is_symlink() => {
            s.note = Some(format!("{} is a link, not swept", root.display()));
            return s;
        }
        Ok(m) if !m.is_dir() => return s,
        Ok(_) => {}
    }
    let real = match fs::canonicalize(&root) {
        Ok(p) => p.to_string_lossy().into_owned(),
        Err(e) => {
            s.note = Some(format!("{}: cannot be resolved ({e})", root.display()));
            return s;
        }
    };
    let rd = match fs::read_dir(&root) {
        Ok(rd) => rd,
        Err(e) => {
            s.note = Some(format!("{}: cannot be read ({e})", root.display()));
            return s;
        }
    };
    let mut cands = Vec::new();
    for ent in rd.flatten() {
        let Some(name) = ent.file_name().to_str().map(str::to_string) else {
            continue;
        };
        if name_family(&name).is_none() {
            continue;
        }
        match ent.file_type() {
            Ok(t) if t.is_symlink() => s.kept.push((name, "a link, not followed".into())),
            Ok(t) if t.is_dir() => cands.push(name),
            _ => {}
        }
    }
    cands.sort();
    let proof = Proof::load(proc, uid, &real, shares);
    let mut old = Vec::new();
    for name in cands {
        match age_and_size(&root.join(&name), now) {
            Err(why) => s.kept.push((name, format!("cannot be read ({why})"))),
            Ok(Age::Young) => s.kept.push((name, "changed within the last day".into())),
            Ok(Age::Old { bytes, days }) => {
                let dir = format!("{real}/{name}");
                match blocked(&proof, &dir) {
                    Some(why) => s.kept.push((name, why)),
                    None => old.push((name, bytes, days)),
                }
            }
        }
    }
    let go: Vec<Removed> = old
        .into_iter()
        .map(|(name, bytes, days)| Removed {
            reason: format!(
                "untouched for {days} day{}, no process of yours holds it",
                if days == 1 { "" } else { "s" }
            ),
            name,
            bytes,
        })
        .collect();
    if dry {
        s.removed = go;
        return s;
    }
    // THE SECOND LOOK: /proc is read again for the removals, so a process that entered a
    // folder since the first read is seen, and nothing is removed on the first read's word.
    let fresh = Proof::load(proc, uid, &real, shares);
    for r in go {
        let dir = format!("{real}/{}", r.name);
        if let Some(why) = blocked(&fresh, &dir) {
            s.kept.push((r.name, why));
            continue;
        }
        let path = root.join(&r.name);
        // a folder replaced by a link in the meantime is not ours to remove
        if !fs::symlink_metadata(&path).is_ok_and(|m| m.is_dir() && !m.file_type().is_symlink()) {
            s.kept
                .push((r.name, "changed while it was looked at".into()));
            continue;
        }
        match fs::remove_dir_all(&path) {
            Ok(()) => s.removed.push(r),
            Err(e) => s.kept.push((r.name, format!("could not be removed: {e}"))),
        }
    }
    s
}

/// A byte count as the units `cel` says them in: KiB, MiB or GiB.
pub fn size(bytes: u64) -> String {
    const K: f64 = 1024.0;
    let b = bytes as f64;
    if b >= K * K * K {
        format!("{:.1} GiB", b / (K * K * K))
    } else if b >= K * K {
        format!("{:.1} MiB", b / (K * K))
    } else if b >= K {
        format!("{:.1} KiB", b / K)
    } else {
        format!("{bytes} B")
    }
}

/// The lines `cel gc` prints for a sweep: a dry run lists every folder it would remove and
/// each kept folder's reason (the folders younger than a day as one count), a real run
/// says what it removed. Empty when there is nothing to say.
pub fn lines(s: &Sweep, root: &str, dry: bool) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(n) = &s.note {
        out.push(format!("gc: scratch folder {n}"));
    }
    if dry {
        for r in &s.removed {
            out.push(format!(
                "  would remove {root}/{} ({}): {}",
                r.name,
                size(r.bytes),
                r.reason
            ));
        }
        let young = s
            .kept
            .iter()
            .filter(|(_, why)| why == "changed within the last day")
            .count();
        if young > 0 {
            out.push(format!(
                "  kept {young} scratch folders changed within the last day"
            ));
        }
        for (name, why) in s
            .kept
            .iter()
            .filter(|(_, why)| why != "changed within the last day")
        {
            out.push(format!("  kept {root}/{name}: {why}"));
        }
    } else if !s.removed.is_empty() {
        let total: u64 = s.removed.iter().map(|r| r.bytes).sum();
        out.push(format!(
            "gc: {} scratch folder{} removed from {root} ({})",
            s.removed.len(),
            if s.removed.len() == 1 { "" } else { "s" },
            size(total)
        ));
    }
    out
}

#[cfg(test)]
mod tests;
