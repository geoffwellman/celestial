//! The scratch folder cel's own tests and probes leave behind: `~/.cache/cel-tmp`.
//!
//! A FOLDER GOES ONLY WHEN ALL OF THESE HOLD, and the rest is kept with its reason:
//! - its NAME is one cel makes for its tests and probes ([`name_family`]). An agent's
//!   own notes, scripts and folders are never looked at, and a plain file is never a
//!   candidate;
//! - it is a folder, not a link: a link is named and kept, and never followed;
//! - the whole folder can be read, following no link (a link is sized and aged as the
//!   link), and nothing in it changed in the last day ([`MIN_AGE`]);
//! - no process of this user holds it, by path or by identity (see [`Proof`]), and
//!   every such process could be read. One process whose proof cannot be read keeps
//!   every folder: nothing is then provably unused;
//! - it is renamed to a private name first, and judged again under that name, just
//!   before it is removed. A folder whose judgement changed is put back under its name.
//!
//! Removal is `remove_dir_all`, which removes a link inside a folder as a link and never
//! the file it points to.

use crate::procs::{overlaps, Shares};
use cel_proc::procfs::Proc;
use std::collections::HashSet;
use std::fs;
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::time::{Duration, SystemTime};

/// The folder under the home directory that is swept.
pub const ROOT: &str = ".cache/cel-tmp";

/// A folder is swept only when nothing in it changed for this long.
pub const MIN_AGE: Duration = Duration::from_secs(86_400);

/// The folders the node tests make, each named with the `cel-test-` marker and a test
/// name, then the six characters mkdtemp adds (tests/bots*.test.mjs,
/// tools/dash/pulls.test.mjs).
const NODE_PREFIXES: &[&str] = &[
    "cel-test-bots-",
    "cel-test-botsreaders-",
    "cel-test-botsrun-",
    "cel-test-botsession-",
    "cel-test-risk-media-",
    "cel-test-risk-broken-",
    "cel-test-risk-branches-",
    "cel-test-pv-state-",
];

/// The folder-name formats the Rust tests give their folders under `std::env::temp_dir()`,
/// each as written in its `format!`: `{}` is a pid (or a counter), `{tag}` and `{name}` a
/// word the test passes. The scan test in scratch/tests.rs finds every such format in
/// rust/crates and fails when one is not listed here, and when a listed one is no longer
/// made by any test, so a new test cannot be forgotten.
const RUST_TEMPLATES: &[&str] = &[
    "cel-a2a-proc-{}",
    "cel-a2a-runs-{}-{name}",
    "cel-a2a-start-{}-{name}",
    "cel-adopt-{}-{name}",
    "cel-bridge-{}-{tag}",
    "cel-clock-{}",
    "cel-conf-{name}-{kind}-{}",
    "cel-dead-{}",
    "cel-inotify-{}",
    "cel-offload-host-{}",
    "cel-df-{}",
    "cel-engine-{}-{name}",
    "cel-example-{}",
    "cel-gateway-door-{name}-{}",
    "cel-gc-cache-{}-{}",
    "cel-gc-caches-{}-{tag}",
    "cel-gc-glob-{}",
    "cel-gc-ident-{tag}-{}",
    "cel-gc-panes-{}",
    "cel-gc-procs-{}-{tag}",
    "cel-gc-retire-{tag}-{}",
    "cel-gc-scratch-{}-{tag}",
    "cel-gc-skips-{}",
    "cel-gc-smb-{tag}-{}",
    "cel-gc-state-{}",
    "cel-hands-{}",
    "cel-headroom-test-{}-{}",
    "cel-holder-{tag}-{}",
    "cel-hooks-{}-{tag}",
    "cel-inbox-flock-{}",
    "cel-inbox-launch-{}",
    "cel-inbox-print-{}",
    "cel-inbox-race-{}",
    "cel-index-cache-{}",
    "cel-index-same-{}",
    "cel-index-{tag}-{}",
    "cel-index-{}",
    "cel-journal-{tag}-{}",
    "cel-lock-{}",
    "cel-loops-{name}-{nanos}-{}",
    "cel-mail-{}",
    "cel-mbs-{tag}-{}",
    "cel-mbx-{}",
    "cel-modes-missing-{}",
    "cel-modes-{tag}-{}",
    "cel-moves-{name}-{}",
    "cel-notice-bad-{}",
    "cel-notice-q-{}",
    "cel-notice-talk-{}",
    "cel-notice-{}",
    "cel-offload-{}-{name}",
    "cel-orch-dir-{}",
    "cel-proc-{}-{}",
    "cel-proc-daemon-{tag}-{}",
    "cel-proc-hosts-{}",
    "cel-proc-look-{}",
    "cel-prune-{tag}-{kind}-{}",
    "cel-proxy-ka-{}",
    "cel-recurring-{}-{name}",
    "cel-relay-{tag}-{}",
    "cel-run-{}-{name}",
    "cel-say-keyed-{}",
    "cel-say-{}",
    "cel-sbx-test-{}",
    "cel-shared-{}-{name}",
    "cel-start-{}-{name}",
    "cel-state-{}-{tag}",
    "cel-steps-{}-{name}",
    "cel-steward-beside-{}",
    "cel-steward-bg-{}",
    "cel-steward-claim-{}-{tag}",
    "cel-steward-forge-{}-{}",
    "cel-steward-gradlew-{}",
    "cel-steward-gwc-cut-{}",
    "cel-steward-gwc-mail-{}",
    "cel-steward-mem-{}",
    "cel-steward-meminfo-{}",
    "cel-steward-rex-{}-{tag}",
    "cel-steward-ring-{}",
    "cel-steward-repo-cmp-{}",
    "cel-steward-review-{tag}-{}-{}",
    "cel-steward-runner-{}",
    "cel-steward-sbx-{}",
    "cel-steward-serial-{}",
    "cel-steward-solo-{tag}-{}-{}",
    "cel-steward-solo-cmp-{}-{}",
    "cel-steward-stores-{}",
    "cel-steward-term-{}",
    "cel-steward-unclosed-{}",
    "cel-store-commit-{}",
    "cel-store-db-{}",
    "cel-store-{name}-{}",
    "cel-suite-{tag}-{}",
    "cel-verdicts-{}-{name}",
    "cel-watch-{}",
    "cel-watchdog-flock-{}",
    "cel-watchdog-race-{}",
    "cel-wd-conf-{tag}-{}",
    "cel-wd-suite-{tag}-{}",
];

/// Where a folder moved to is named with this, then the pid of the sweep that moved it, then
/// the folder's own name. It is never a candidate; a sweep that died leaves it, and the next
/// sweep puts it back ([`restore_moved`]).
pub(crate) const MOVED: &str = ".cel-moved-";

fn six_alnum(s: &str) -> bool {
    s.len() == 6 && s.bytes().all(|b| b.is_ascii_alphanumeric())
}

/// The family of a folder name cel's own tests and probes make, or None:
/// - `cel-tests.XXXXXX`: the run's folder (tests/run.sh, `mktemp -d $TMPDIR/cel-tests.XXXXXX`);
/// - `cel-chrome-XXXXXX`: a browser profile of the QA probe (tools/qa-record/chrome.mjs);
/// - the NODE_PREFIXES, then six characters: the node tests' folders (`mkdtempSync`);
/// - a RUST_TEMPLATES format, filled in as the test fills it (see [`rust_test_name`]).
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

/// One piece of a Rust test's folder-name format.
#[derive(Debug, PartialEq, Eq)]
enum Piece {
    Text(&'static str),
    Pid,
    Word,
}

fn pieces(template: &'static str) -> Vec<Piece> {
    let mut out = Vec::new();
    let mut rest = template;
    while !rest.is_empty() {
        if let Some(r) = rest.strip_prefix("{}") {
            out.push(Piece::Pid);
            rest = r;
        } else if let Some(r) = rest
            .strip_prefix("{name}")
            .or_else(|| rest.strip_prefix("{tag}"))
        {
            out.push(Piece::Word);
            rest = r;
        } else {
            let end = 1 + rest[1..].find('{').unwrap_or(rest.len() - 1);
            out.push(Piece::Text(&rest[..end]));
            rest = &rest[end..];
        }
    }
    out
}

/// The lengths a pid (one to ten digits) or 12 hex digits can have at the start of `s`.
fn pid_lens(s: &str) -> Vec<usize> {
    let b = s.as_bytes();
    let mut lens: Vec<usize> = (1..=b.len().min(10))
        .filter(|&k| b[..k].iter().all(u8::is_ascii_digit))
        .collect();
    if b.len() >= 12 && b[..12].iter().all(u8::is_ascii_hexdigit) {
        lens.push(12);
    }
    lens
}

/// The lengths of the words (lowercase letters, digits, `_` and `-`) at the start of `s`.
fn word_lens(s: &str) -> Vec<usize> {
    let n = s
        .bytes()
        .take_while(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'_' || *b == b'-')
        .count();
    (1..=n).collect()
}

/// Whether `name` is exactly what the pieces make.
fn matches(name: &str, ps: &[Piece]) -> bool {
    match ps.split_first() {
        None => name.is_empty(),
        Some((Piece::Text(t), rest)) => name.strip_prefix(t).is_some_and(|r| matches(r, rest)),
        Some((Piece::Pid, rest)) => pid_lens(name)
            .into_iter()
            .any(|k| matches(&name[k..], rest)),
        Some((Piece::Word, rest)) => word_lens(name)
            .into_iter()
            .any(|k| matches(&name[k..], rest)),
    }
}

/// A folder name a Rust test makes: one of RUST_TEMPLATES, filled in. What the test appends
/// is exactly its format: a pid, a word, or 12 hex digits where the format says so. A name
/// with words the test does not put there (`cel-mail-backup-261223`) is not one of cel's.
fn rust_test_name(name: &str) -> bool {
    RUST_TEMPLATES.iter().any(|t| matches(name, &pieces(t)))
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

/// A hold by identity: a file a process has, as the inode it is. `dev` is known where the
/// process stats the file (its cwd, root, open files); a mapped file's maps line gives its
/// inode only, so that is matched alone, which keeps more folders when unsure.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ident {
    pub pid: u32,
    pub how: &'static str,
    pub dev: Option<u64>,
    pub ino: u64,
}

/// A mount whose source is a subtree of its filesystem (its root is not `/`). A process can
/// show a folder through such a mount under no path and no identity this module reads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Subtree {
    pub pid: u32,
    pub dev: (u32, u32),
    pub fstype: String,
    pub root: String,
    pub point: String,
    /// The mount id (mountinfo's first field). The kernel allocates these across all namespaces
    /// while the mounts live, and a copy of a mount made in another namespace gets a new one
    /// (checked with bwrap: /run was 34 on the host and 493 inside), so an id names one mount object.
    pub id: Option<u64>,
}

/// Every hold of this user's processes on the scratch folder, read from /proc: by path, by
/// identity and by a subtree mount. `unreadable` names the first proof that could not be read
/// from a process still running: then nothing is provably unused, and every folder stays.
///
/// Processes of another user cannot be read through /proc, and their holds are not in the
/// proof, except that their mount tables are read where the kernel allows it.
#[derive(Debug, Default)]
pub struct Proof {
    pub held: Vec<Held>,
    pub idents: Vec<Ident>,
    pub subtrees: Vec<Subtree>,
    pub unreadable: Option<String>,
}

impl Proof {
    /// Reads the holds of every process of `uid`, and the mounts of every process whose mount
    /// table can be read. `root` is the scratch folder's real path (/proc names real paths), and
    /// only paths under it are kept. A Samba worker that cannot be read holds only what the
    /// shares it exports name: when they are known and none overlaps `root`, it cannot hold a
    /// folder here (the worktree pass's own rule, procs.rs).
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
        for &pid in &pids {
            if let Err(why) = hold(proc, pid, root, &mut p, samba_outside) {
                p.unreadable.get_or_insert(why);
            }
        }
        let own: HashSet<u32> = pids.iter().copied().collect();
        if let Ok(rd) = fs::read_dir(proc.root()) {
            for e in rd.flatten() {
                let Some(pid) = e.file_name().to_str().and_then(|s| s.parse::<u32>().ok()) else {
                    continue;
                };
                match fs::read_to_string(proc.root().join(pid.to_string()).join("mountinfo")) {
                    Ok(text) => {
                        for line in text.lines() {
                            mount_line(line, pid, root, &mut p);
                        }
                    }
                    Err(e) => {
                        if own.contains(&pid)
                            && runs(proc, pid)
                            && !exempt(proc, pid, samba_outside)
                        {
                            p.unreadable.get_or_insert(format!("pid {pid} mounts: {e}"));
                        }
                    }
                }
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
    crate::procs::is_system(&proc.comm(pid)) || (samba_outside && crate::procs::is_smbd(proc, pid))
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

/// The identity of what a process stats.
fn ident(m: &fs::Metadata, pid: u32, how: &'static str) -> Ident {
    Ident {
        pid,
        how,
        dev: Some(m.dev()),
        ino: m.ino(),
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

/// The inode a `maps` line names (its fifth field); None for an anonymous mapping.
fn map_inode(line: &str) -> Option<u64> {
    line.split_whitespace()
        .nth(4)?
        .parse::<u64>()
        .ok()
        .filter(|&i| i != 0)
}

/// The device number a `major:minor` mountinfo field names, as glibc's st_dev encodes it.
fn parse_mm(s: &str) -> Option<(u32, u32)> {
    let (a, b) = s.split_once(':')?;
    Some((a.parse().ok()?, b.parse().ok()?))
}

/// The (major, minor) of a st_dev value, glibc's encoding.
fn mm(dev: u64) -> (u32, u32) {
    let major = ((dev >> 8) & 0xfff) | ((dev >> 32) & !0xfff);
    let minor = (dev & 0xff) | ((dev >> 12) & !0xff);
    (major as u32, minor as u32)
}

/// mountinfo writes a space, tab, newline or backslash as an octal escape (`\040`).
fn unescape(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        let oct = |c: u8| (b'0'..=b'7').contains(&c);
        if b[i] == b'\\' && i + 3 < b.len() && oct(b[i + 1]) && oct(b[i + 2]) && oct(b[i + 3]) {
            out.push((b[i + 1] - b'0') * 64 + (b[i + 2] - b'0') * 8 + (b[i + 3] - b'0'));
            i += 4;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// The fields of one mountinfo line the holds are judged on: the mount id, the device (`major:minor`),
/// the root of the mount in its filesystem, the mount point, and the filesystem type.
fn parse_mountinfo(line: &str) -> Option<(u64, String, String, String, String)> {
    let (left, right) = line.split_once(" - ")?;
    let f: Vec<&str> = left.split(' ').collect();
    Some((
        f.first()?.parse().ok()?,
        f.get(2)?.to_string(),
        unescape(f.get(3)?),
        unescape(f.get(4)?),
        right.split(' ').next()?.to_string(),
    ))
}

/// Records one mountinfo line of `pid`: a subtree mount is a hold on its filesystem, and a mount
/// point under the scratch folder is a path hold.
fn mount_line(line: &str, pid: u32, root: &str, p: &mut Proof) {
    let Some((id, dev, mroot, point, fstype)) = parse_mountinfo(line) else {
        return;
    };
    if mroot != "/" {
        if let Some(d) = parse_mm(&dev) {
            p.subtrees.push(Subtree {
                pid,
                dev: d,
                fstype,
                root: mroot,
                point: point.clone(),
                id: Some(id),
            });
        }
    }
    note(&point, pid, "mount point", root, &mut p.held);
}

/// Reads one process's holds into `p`. Err names the first proof that could not be read
/// from a process that still runs and is not exempt. A file that closed between the listing
/// and the read (NotFound) held nothing; any other error on an entry keeps everything.
fn hold(
    proc: &Proc,
    pid: u32,
    root: &str,
    p: &mut Proof,
    samba_outside: bool,
) -> Result<(), String> {
    // a process that no longer runs holds nothing, whatever its links still say
    if !runs(proc, pid) {
        return Ok(());
    }
    let base = proc.root().join(pid.to_string());
    let lenient = exempt(proc, pid, samba_outside);
    let fail = |what: &str, e: std::io::Error| -> Result<(), String> {
        if lenient || !runs(proc, pid) {
            Ok(())
        } else {
            Err(format!("pid {pid} {what}: {e}"))
        }
    };
    for (name, how) in [("cwd", "working directory"), ("root", "root")] {
        match fs::read_link(base.join(name)) {
            Ok(t) => note(&t.to_string_lossy(), pid, how, root, &mut p.held),
            Err(e) => fail(name, e)?,
        }
        match fs::metadata(base.join(name)) {
            Ok(m) => p.idents.push(ident(&m, pid, how)),
            Err(e) => fail(name, e)?,
        }
    }
    match fs::read_dir(base.join("fd")) {
        Ok(rd) => {
            for ent in rd {
                let path = match ent {
                    Ok(e) => e.path(),
                    Err(e) => {
                        fail("open files", e)?;
                        continue;
                    }
                };
                match fs::read_link(&path) {
                    Ok(t) => note(&t.to_string_lossy(), pid, "open file", root, &mut p.held),
                    Err(e) if e.kind() == ErrorKind::NotFound => continue,
                    Err(e) => {
                        fail("open files", e)?;
                        continue;
                    }
                }
                match fs::metadata(&path) {
                    Ok(m) => p.idents.push(ident(&m, pid, "open file")),
                    Err(e) if e.kind() == ErrorKind::NotFound => {}
                    Err(e) => fail("open files", e)?,
                }
            }
        }
        Err(e) => fail("open files", e)?,
    }
    match fs::read_to_string(base.join("maps")) {
        Ok(text) => {
            for line in text.lines() {
                if let Some(path) = map_path(line) {
                    note(path, pid, "mapped file", root, &mut p.held);
                }
                if let Some(ino) = map_inode(line) {
                    p.idents.push(Ident {
                        pid,
                        how: "mapped file",
                        dev: None,
                        ino,
                    });
                }
            }
        }
        Err(e) => fail("mapped files", e)?,
    }
    Ok(())
}

/// How long a folder has been untouched, what it holds, and the identity of every entry in it
/// (the folder itself included). `Young` as soon as anything in it changed within [`MIN_AGE`];
/// `Err` when some of it cannot be read.
pub(crate) enum Age {
    Young,
    Old {
        bytes: u64,
        days: u64,
        ids: Vec<(u64, u64)>,
    },
}

pub(crate) fn age_and_size(dir: &Path, now: SystemTime) -> Result<Age, String> {
    let top = fs::symlink_metadata(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let mut newest = top
        .modified()
        .map_err(|e| format!("{}: {e}", dir.display()))?;
    if is_young(now, newest) {
        return Ok(Age::Young);
    }
    let mut ids = vec![(top.dev(), top.ino())];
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
            ids.push((md.dev(), md.ino()));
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
    Ok(Age::Old { bytes, days, ids })
}

/// Changed within the last day - or in the future, which is no proof of age.
fn is_young(now: SystemTime, m: SystemTime) -> bool {
    match now.duration_since(m) {
        Ok(age) => age < MIN_AGE,
        Err(_) => true,
    }
}

/// Where the scratch folder sits: its device, and its path inside that filesystem, worked out
/// from this process's mount table (the mount it lies under, and that mount's root). None when
/// no mount table names it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Place {
    pub dev: (u32, u32),
    pub fs_path: Option<String>,
    /// The mount the folder lies under in this process's table: its id, device, root and point.
    pub mount: Option<Mount>,
}

/// One line of this process's mount table: the mount id, the device, the root of the mount in its
/// filesystem, and the mount point.
pub(crate) type Mount = (u64, (u32, u32), String, String);

/// The mounts this process sees, from its own mount table.
pub(crate) fn own_mounts(proc: &Proc) -> Vec<Mount> {
    let Ok(text) = fs::read_to_string(proc.root().join("self/mountinfo")) else {
        return Vec::new();
    };
    text.lines()
        .filter_map(parse_mountinfo)
        .filter_map(|(id, dev, root, point, _)| Some((id, parse_mm(&dev)?, root, point)))
        .collect()
}

/// Where `real` lies: the longest mount point that contains it, its device, and the path it has
/// inside that mount's filesystem.
pub(crate) fn place_of(mounts: &[Mount], real: &str, root_dev: u64) -> Place {
    let dev = mm(root_dev);
    let under = mounts
        .iter()
        .filter(|(_, _, _, point)| contains(point, real))
        .max_by_key(|(_, _, _, point)| point.len());
    let fs_path = under.map(|(_, _, root, point)| {
        let rest = real[point.trim_end_matches('/').len()..].to_string();
        format!("{}{rest}", root.trim_end_matches('/'))
    });
    Place {
        dev,
        fs_path,
        mount: under.cloned(),
    }
}

/// Whether the path `inner` is `outer` or lies under it (on a `/` boundary).
fn contains(outer: &str, inner: &str) -> bool {
    let o = outer.trim_end_matches('/');
    inner == o || inner.strip_prefix(o).is_some_and(|r| r.starts_with('/')) || o.is_empty()
}

/// Whether two paths in one filesystem overlap: one is the other or lies under it.
fn overlaps_path(a: &str, b: &str) -> bool {
    contains(a, b) || contains(b, a)
}

/// Why a folder must stay for its holds, or None when nothing holds it. `dir` is its real path,
/// `ids` the identity of every entry in its tree, and `place` where the folder sits. A process
/// holds the folder by identity when it has one of its inodes (the device too, where the process
/// stats it). A subtree mount holds it when its source overlaps the folder's path in its
/// filesystem and it is on the folder's device, or is btrfs or overlay, whose device numbers do
/// not compare reliably; when the folder's path cannot be worked out, any such mount on the
/// folder's device or on btrfs or overlay holds it.
pub(crate) fn blocked(
    proof: &Proof,
    dir: &str,
    ids: &[(u64, u64)],
    place: &Place,
) -> Option<String> {
    if let Some(why) = &proof.unreadable {
        return Some(format!("proof unreadable: {why}"));
    }
    if let Some(h) = proof.holder(dir) {
        return Some(format!("in use: pid {} ({})", h.pid, h.how));
    }
    let by_id = proof.idents.iter().find(|i| {
        ids.iter()
            .any(|&(d, n)| n == i.ino && i.dev.is_none_or(|x| x == d))
    });
    if let Some(i) = by_id {
        return Some(format!("in use: pid {} ({})", i.pid, i.how));
    }
    let portable = |s: &Subtree| s.fstype == "btrfs" || s.fstype == "overlay";
    // The ordinary mount of this folder's own filesystem (HOME, say): the very mount this process's
    // table shows over the folder, by its mount id. A copy of it in another namespace has its own id
    // (see Subtree.id), so it is not exempt.
    let ordinary = |s: &Subtree| match &place.mount {
        Some((id, dev, root, point)) => {
            s.id == Some(*id) && s.dev == *dev && s.root == *root && s.point == *point
        }
        None => false,
    };
    let hit = proof
        .subtrees
        .iter()
        .filter(|s| !ordinary(s))
        .find(|s| match &place.fs_path {
            Some(fs) => (s.dev == place.dev || portable(s)) && overlaps_path(&s.root, fs),
            None => s.dev == place.dev || portable(s),
        });
    hit.map(|s| {
        format!(
            "in use: pid {} (a bind mount of {} at {})",
            s.pid, s.root, s.point
        )
    })
}

/// Renames `from` to `to` only when nothing is at `to`: renameat2 with RENAME_NOREPLACE, which fails
/// with EEXIST on any name taken, an empty folder included. Never a plain rename: a filesystem that
/// refuses the flag (see [`no_replace_unsupported`]) leaves the folder where it is.
pub(crate) fn rename_noreplace(from: &Path, to: &Path) -> std::io::Result<()> {
    use std::os::unix::ffi::OsStrExt;
    let bad = |e: std::ffi::NulError| std::io::Error::new(std::io::ErrorKind::InvalidInput, e);
    let a = std::ffi::CString::new(from.as_os_str().as_bytes()).map_err(bad)?;
    let b = std::ffi::CString::new(to.as_os_str().as_bytes()).map_err(bad)?;
    // The system call itself: musl, which the installed runtime links, has no renameat2 wrapper.
    // SAFETY: both paths are NUL-terminated and live across the call; AT_FDCWD resolves them against
    // the working directory, as rename(2) does.
    let r = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            a.as_ptr(),
            libc::AT_FDCWD,
            b.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    if r == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

/// Whether a [`rename_noreplace`] error says the filesystem does not support the flag, rather than
/// that the name is taken or something else went wrong.
fn no_replace_unsupported(e: &std::io::Error) -> bool {
    matches!(
        e.raw_os_error(),
        Some(libc::EINVAL | libc::ENOSYS | libc::EOPNOTSUPP)
    )
}

/// Why a [`rename_noreplace`] failed, as a sweep says it.
pub(crate) fn no_replace_reason(e: &std::io::Error, to: &str) -> String {
    if e.raw_os_error() == Some(libc::EEXIST) {
        format!("{to} is taken")
    } else if no_replace_unsupported(e) {
        "this filesystem cannot rename without replacing, so it is left where it is".to_string()
    } else {
        e.to_string()
    }
}

/// The moved folders a sweep left behind, each with why it stays. A folder whose pid is now a cel
/// process may still belong to a running sweep, and stays. Otherwise it goes back under its own
/// name, unless that name is taken or the filesystem cannot rename without replacing: then it stays
/// moved, and every sweep says why, dry runs included. A dry run puts nothing back.
pub(crate) fn restore_moved(root: &Path, proc: &Proc, dry: bool) -> Vec<(String, String)> {
    let mut stuck = Vec::new();
    let Ok(rd) = fs::read_dir(root) else {
        return stuck;
    };
    for ent in rd.flatten() {
        let Some(n) = ent.file_name().to_str().map(str::to_string) else {
            continue;
        };
        let Some((pid, orig)) = parse_moved(&n) else {
            continue;
        };
        if proc.exists(pid) && proc.comm(pid).starts_with("cel") {
            stuck.push((n, format!("its sweep (pid {pid}) may still be running")));
            continue;
        }
        if fs::symlink_metadata(root.join(&orig)).is_ok() {
            stuck.push((n, format!("{orig} is taken")));
            continue;
        }
        if dry {
            stuck.push((n, format!("a sweep puts it back as {orig}")));
            continue;
        }
        if let Err(e) = rename_noreplace(&root.join(&n), &root.join(&orig)) {
            stuck.push((n, no_replace_reason(&e, &orig)));
        }
    }
    stuck
}

/// The pid that moved `name` aside, and the name it had, for a name a sweep made with [`MOVED`].
pub(crate) fn parse_moved(name: &str) -> Option<(u32, String)> {
    let (pid, orig) = name.strip_prefix(MOVED)?.split_once('-')?;
    Some((pid.parse().ok()?, orig.to_string()))
}

/// Keeps a moved folder: back under its own name when that name is still free, with why it stays.
/// Otherwise it stays where it is, and the reason says so.
pub(crate) fn keep_back(s: &mut Sweep, root: &Path, r: Removed, moved: &str, why: String) {
    let why = match rename_noreplace(&root.join(moved), &root.join(&r.name)) {
        Ok(()) => why,
        Err(e) => format!("{why}; left as {moved}: {}", no_replace_reason(&e, &r.name)),
    };
    s.kept.push((r.name, why));
}

/// The kernel's fixed name for the first pid namespace, the one every process of the machine is in
/// (PROC_PID_INIT_INO).
const FIRST_PID_NS: &str = "pid:[4026531836]";

/// Whether this process is in a pid namespace of its own: its /proc then shows only that namespace's
/// processes, so a sweep here cannot see the holds of the others. NSpid cannot tell, since under the
/// namespace's own /proc it lists one pid, as on the host. A container is such a namespace too, and
/// refuses. None when the link cannot be read (a real /proc always has it for self).
pub(crate) fn nested_pid_namespace(proc: &Proc) -> Option<String> {
    let ns = fs::read_link(proc.root().join("self/ns/pid")).ok()?;
    (ns.as_os_str() != FIRST_PID_NS).then(|| {
        "not swept: this process is in a pid namespace of its own, so /proc shows only that \
         namespace's processes and cannot see the holds of the others"
            .to_string()
    })
}

/// [`sweep`], unless this process cannot see every process that shares `home`: then nothing is
/// looked at, moved or removed, and the note says why. What `cel gc` calls.
pub fn sweep_here(
    home: &Path,
    proc: &Proc,
    uid: u32,
    now: SystemTime,
    dry: bool,
    shares: &mut dyn Shares,
) -> Sweep {
    // With no scratch folder there is nothing to refuse, and gc says nothing.
    let nothing =
        fs::symlink_metadata(home.join(ROOT)).is_err_and(|e| e.kind() == ErrorKind::NotFound);
    match nested_pid_namespace(proc) {
        Some(why) if !nothing => Sweep {
            note: Some(why),
            ..Sweep::default()
        },
        _ => sweep(home, proc, uid, now, dry, shares),
    }
}

/// The sweep of `home`'s scratch folder. Nothing is removed or moved when `dry` is set: the same
/// folders are listed as the real run would remove.
pub fn sweep(
    home: &Path,
    proc: &Proc,
    uid: u32,
    now: SystemTime,
    dry: bool,
    shares: &mut dyn Shares,
) -> Sweep {
    sweep_checked(home, proc, uid, now, dry, shares, &mut |_| {})
}

/// [`sweep`], with `between` run once after every folder has been moved to its private name and
/// before the second read of /proc: the point at which a process that entered a folder since the
/// first look is seen. Only the tests pass anything but nothing there.
pub(crate) fn sweep_checked(
    home: &Path,
    proc: &Proc,
    uid: u32,
    now: SystemTime,
    dry: bool,
    shares: &mut dyn Shares,
    between: &mut dyn FnMut(&Path),
) -> Sweep {
    let mut s = Sweep::default();
    let root = home.join(ROOT);
    match fs::symlink_metadata(&root) {
        Err(e) if e.kind() == ErrorKind::NotFound => return s,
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
    let root_dev = match fs::metadata(&root) {
        Ok(m) => m.dev(),
        Err(e) => {
            s.note = Some(format!("{}: cannot be read ({e})", root.display()));
            return s;
        }
    };
    let mounts = own_mounts(proc);
    s.kept.extend(restore_moved(&root, proc, dry));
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
            Ok(Age::Old { bytes, days, ids }) => {
                let dir = format!("{real}/{name}");
                let place = place_of(&mounts, &dir, root_dev);
                match blocked(&proof, &dir, &ids, &place) {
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
    // THE MOVE: every folder left is renamed to a private name, which no process can enter by its
    // old name, before any of them is judged again.
    let me = std::process::id();
    let mut moved: Vec<(Removed, String)> = Vec::new();
    for r in go {
        let to = format!("{MOVED}{me}-{}", r.name);
        match rename_noreplace(&root.join(&r.name), &root.join(&to)) {
            Ok(()) => moved.push((r, to)),
            Err(e) => {
                let why = format!("could not be moved: {}", no_replace_reason(&e, &to));
                s.kept.push((r.name, why));
            }
        }
    }
    between(&root);
    // THE SECOND LOOK: /proc is read once more, and each moved folder's age and identities are
    // read again under its private name, just before it is removed or put back.
    let fresh = Proof::load(proc, uid, &real, shares);
    for (r, to) in moved {
        let dir = format!("{real}/{to}");
        let place = place_of(&mounts, &dir, root_dev);
        let verdict = match age_and_size(&root.join(&to), now) {
            Err(why) => Some(format!("cannot be read ({why})")),
            Ok(Age::Young) => Some("changed within the last day".into()),
            Ok(Age::Old { ids, .. }) => blocked(&fresh, &dir, &ids, &place),
        };
        let path = root.join(&to);
        let is_dir =
            fs::symlink_metadata(&path).is_ok_and(|m| m.is_dir() && !m.file_type().is_symlink());
        match verdict {
            None if is_dir => match fs::remove_dir_all(&path) {
                Ok(()) => s.removed.push(r),
                Err(e) => keep_back(&mut s, &root, r, &to, format!("could not be removed: {e}")),
            },
            None => keep_back(
                &mut s,
                &root,
                r,
                &to,
                "changed while it was looked at".into(),
            ),
            Some(why) => keep_back(&mut s, &root, r, &to, why),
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
