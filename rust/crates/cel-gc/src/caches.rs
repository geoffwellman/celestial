//! `cel gc`'s passes over the caches cel keeps under `~/.cache/cel` that only grew (backlog b250):
//!
//! - the parsed settings, `yaml-json/` (lib/yaml.sh). An entry is made again by the next read that
//!   needs it, so an entry no read has used for [`UNUSED`] goes. A pass examines at most
//!   [`MAX_ENTRIES`] entries and runs for at most [`BUDGET`], and the next pass resumes where it
//!   stopped (a cursor in the gc state), so successive passes cover the whole folder. A temp file a
//!   killed writer left goes once it is a day old ([`scratch::MIN_AGE`]). The memo of a yaml file's text,
//!   `memo-<path>` beside the entries, goes with them: a memo is an entry, and its write's temp a temp.
//! - a reviewer's cargo build folder, `target-review-<repo>` (lib/run.sh). It goes once its repo has
//!   no open review in the reviewer registry and nothing in it was written for a day, and never
//!   while a build holds its lock, a process holds a file or a directory in it, or a review that
//!   starts while gc looks uses it. If the registry cannot be read, no folder goes.
//!
//! The shared build folders (`target`, `target-review` without a repo, `rt-src`) are not candidates.
//! Only names the cache makes are looked at, a link is kept and never followed, and removal is the
//! scratch sweep's: each candidate is moved to a private name, judged again, then removed or put back.
//!
//! A reader that loses its entry to a pass makes it again (lib/yaml.sh's `_yaml_pin`): the pass only
//! removes what no read has used for a week, and a read is the one that writes the entry it needs.

use crate::procs::Shares;
use crate::scratch::{self, Age, Proof, Removed, Sweep, MIN_AGE, MOVED};
use crate::state;
use cel_format::json::{self, Value};
use cel_proc::procfs::Proc;
use std::collections::BTreeSet;
use std::fs::{self, File, TryLockError};
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

/// An entry no read has used for this long goes.
pub const UNUSED: Duration = Duration::from_secs(7 * 86_400);

/// What one yaml-json pass may examine, at most: its entries and its time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Bounds {
    pub entries: usize,
    pub budget: Duration,
}

/// The bounds `cel gc` runs with: a tick over a folder of 286,000 files is not held up by one pass.
pub const BOUNDS: Bounds = Bounds {
    entries: 5_000,
    budget: Duration::from_secs(3),
};

/// The fewest entries a yaml-json pass examines, whatever its time budget says, so every pass advances.
pub const MIN_BATCH: usize = 500;

/// The prefix a reviewer's build folder carries, then the repo's name.
pub const REVIEW_PREFIX: &str = "target-review-";

/// Where the caches and their gc state are. `cel` is `~/.cache/cel`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Places {
    pub cel: PathBuf,
    pub yaml: PathBuf,
    pub cursor: PathBuf,
    pub reviewers: PathBuf,
}

impl Places {
    /// The places the bash that writes them resolves (lib/yaml.sh, lib/run.sh): `CEL_YAML_CACHE`, else
    /// `$XDG_CACHE_HOME/cel/yaml-json` (`~/.cache` when unset); the registry in the gc state directory.
    pub fn from_env(home: &str) -> Places {
        let env = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
        let cel = env("XDG_CACHE_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(home).join(".cache"))
            .join("cel");
        Places {
            yaml: env("CEL_YAML_CACHE")
                .map(PathBuf::from)
                .unwrap_or_else(|| cel.join("yaml-json")),
            cel,
            cursor: crate::state_path("CEL_GC_YAML_CURSOR", "gc-yaml-json.cursor"),
            reviewers: crate::state_path("CEL_REVIEWERS_STATE", "reviewers.json"),
        }
    }
}

/// The kind of name the yaml-json cache makes (lib/yaml.sh's `_yaml_json` and `_ws_effective_json`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// `<md5>-<cksum>.json`, `nohash-<cksum>.json`, `merged-v5-<key>-<key>.json`, or a memo `memo-<path>`
    Entry,
    /// one of those, with a writer's `.tmp.XXXXXX` beside it while it is written
    Temp,
}

fn digits(d: &str) -> bool {
    !d.is_empty() && d.bytes().all(|b| b.is_ascii_digit())
}

/// `<md5>-<cksum>` (a content key) or `nohash-<cksum>` (a key for content that cannot be hashed): the
/// keys lib/yaml.sh writes now (since #231).
fn token(s: &str) -> bool {
    if let Some(d) = s.strip_prefix("nohash-") {
        return digits(d);
    }
    let b = s.as_bytes();
    b.len() > 33
        && b[32] == b'-'
        && b[..32]
            .iter()
            .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(c))
        && digits(&s[33..])
}

/// The keys the cache wrote before #231, which no current read makes but which are still on disk
/// (git history of lib/yaml.sh): `<inode>-<mtime>-<size>-<cksum>` (#43), and `none-<cksum>` where stat
/// could not read the file. The temp names of that time were `<entry>.json.tmp.<pid>`.
fn legacy(s: &str) -> bool {
    if let Some(d) = s.strip_prefix("none-") {
        return digits(d);
    }
    let parts: Vec<&str> = s.split('-').collect();
    parts.len() == 4 && parts.iter().all(|p| digits(p))
}

fn key(s: &str) -> bool {
    token(s) || legacy(s)
}

/// A key the cache writes: one key, or two for a merged workspace (`merged-v5-<a>-<b>`, and before
/// it `merged-<a>-<b>`).
fn stem(s: &str) -> bool {
    match s
        .strip_prefix("merged-v5-")
        .or_else(|| s.strip_prefix("merged-"))
    {
        Some(rest) => rest
            .match_indices('-')
            .any(|(i, _)| key(&rest[..i]) && key(&rest[i + 1..])),
        None => key(s),
    }
}

/// A mktemp suffix: `.tmp.` and six letters and digits at the end of a name.
fn mktemp_suffix(name: &str) -> bool {
    name.rsplit_once(".tmp.")
        .is_some_and(|(_, t)| t.len() == 6 && t.bytes().all(|b| b.is_ascii_alphanumeric()))
}

/// The kind of a folder name, or None when the cache does not make it. A temp file ends in a
/// mktemp suffix of six letters and digits, or (before #231) the writer's pid.
pub fn kind(name: &str) -> Option<Kind> {
    // a memo (lib/yaml.sh) of one yaml file's text, `memo-%<path>` with each / a %, and its write's temp
    // `memo-%<path>.tmp.XXXXXX`: a path may itself end in .json, so this is checked before the suffix below
    if let Some(path) = name.strip_prefix("memo-%") {
        return Some(if mktemp_suffix(path) {
            Kind::Temp
        } else {
            Kind::Entry
        });
    }
    if let Some(s) = name.strip_suffix(".json") {
        return stem(s).then_some(Kind::Entry);
    }
    let (s, t) = name.split_once(".json.tmp.")?;
    let suffix = (t.len() == 6 && t.bytes().all(|b| b.is_ascii_alphanumeric())) || digits(t);
    (suffix && stem(s)).then_some(Kind::Temp)
}

/// What one yaml-json pass did: its sweep, how many entries it listed and examined, and how long it ran.
#[derive(Debug, Default)]
pub struct YamlPass {
    pub sweep: Sweep,
    pub listed: usize,
    pub examined: usize,
    pub elapsed: Duration,
    /// The walk stopped at its time budget with entries left, so the next pass goes on from the cursor.
    pub cut_by_time: bool,
}

/// Why an entry goes, or None when it stays. An entry is in use while its access time is within
/// [`UNUSED`] (a time ahead of now is no proof of age). A temp file goes once a day old: a writer
/// finishes in moments, so one that old was left by a killed writer.
fn yaml_reason(k: Kind, md: &fs::Metadata, now: SystemTime) -> Option<String> {
    match k {
        Kind::Entry => {
            let age = now.duration_since(md.accessed().ok()?).ok()?;
            (age >= UNUSED).then(|| format!("not read for {} days", age.as_secs() / 86_400))
        }
        Kind::Temp => {
            let age = now.duration_since(md.modified().ok()?).ok()?;
            (age >= MIN_AGE).then(|| "left by a writer that did not finish".to_string())
        }
    }
}

/// One yaml-json pass over `dir`. `between` runs once every candidate is moved to its private name and
/// before the second look: only the tests pass anything but nothing there.
pub fn sweep_yaml(
    dir: &Path,
    cursor: &Path,
    proc: &Proc,
    now: SystemTime,
    dry: bool,
    b: Bounds,
    between: &mut dyn FnMut(&Path),
) -> YamlPass {
    let started = Instant::now();
    let mut p = YamlPass::default();
    match fs::symlink_metadata(dir) {
        Err(e) if e.kind() == ErrorKind::NotFound => return p,
        Err(e) => {
            p.sweep.note = Some(format!("{}: cannot be read ({e})", dir.display()));
            return p;
        }
        Ok(m) if m.file_type().is_symlink() => {
            p.sweep.note = Some(format!("{} is a link, not swept", dir.display()));
            return p;
        }
        Ok(m) if !m.is_dir() => return p,
        Ok(_) => {}
    }
    let redundant = drop_redundant_moved(dir, proc, dry, &mut p.sweep);
    p.sweep.kept.extend(
        scratch::restore_moved(dir, proc, dry)
            .into_iter()
            .filter(|(n, _)| !redundant.contains(n)),
    );
    let mut names: Vec<String> = match fs::read_dir(dir) {
        Ok(rd) => rd
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .filter(|n| kind(n).is_some())
            .collect(),
        Err(e) => {
            p.sweep.note = Some(format!("{}: cannot be read ({e})", dir.display()));
            return p;
        }
    };
    names.sort_unstable();
    p.listed = names.len();
    // The budget clock starts after the listing, so a slow listing cannot spend the walk's time.
    let walk = Instant::now();
    // The cursor names the last entry the previous pass examined; the walk resumes after it and
    // wraps once, so no entry waits behind the others. An empty cursor starts at the first.
    let after = fs::read_to_string(cursor)
        .map(|t| t.trim_end_matches('\n').to_string())
        .unwrap_or_default();
    let start = names.partition_point(|n| n.as_str() <= after.as_str());
    let mut go = Vec::new();
    let mut last = None;
    for i in (start..names.len()).chain(0..start) {
        if p.examined >= b.entries {
            break;
        }
        if p.examined >= MIN_BATCH && walk.elapsed() >= b.budget {
            p.cut_by_time = true;
            break;
        }
        p.examined += 1;
        last = Some(i);
        let name = &names[i];
        let md = match fs::symlink_metadata(dir.join(name)) {
            Ok(m) => m,
            Err(e) if e.kind() == ErrorKind::NotFound => continue,
            Err(e) => {
                p.sweep
                    .kept
                    .push((name.clone(), format!("cannot be read ({e})")));
                continue;
            }
        };
        if md.file_type().is_symlink() {
            p.sweep
                .kept
                .push((name.clone(), "a link, not followed".into()));
            continue;
        }
        if !md.is_file() {
            continue;
        }
        let k = kind(name).expect("names are filtered to the cache's kinds");
        if let Some(reason) = yaml_reason(k, &md, now) {
            go.push(Removed {
                name: name.clone(),
                bytes: md.len(),
                reason,
            });
        }
    }
    if dry {
        p.sweep.removed.extend(go);
    } else {
        remove_checked(
            dir,
            go,
            Shape::File,
            &mut p.sweep,
            between,
            &mut |orig, moved| {
                let path = dir.join(moved);
                let Some(k) = kind(orig) else {
                    return Some("not a name the cache makes".into());
                };
                match fs::symlink_metadata(&path) {
                    Ok(md) => match yaml_reason(k, &md, now) {
                        Some(_) => None,
                        None => Some("read again while it was looked at".into()),
                    },
                    Err(e) => Some(format!("cannot be read ({e})")),
                }
            },
        );
        if let Some(i) = last {
            let next = if p.examined >= names.len() {
                String::new()
            } else {
                names[i].clone()
            };
            let _ = state::locked(cursor, || state::write(cursor, &format!("{next}\n")));
        }
    }
    p.elapsed = started.elapsed();
    p
}

/// What a candidate is removed as: an entry, or a folder with everything in it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Shape {
    File,
    Dir,
}

/// Moves each candidate to its private name, calls `between`, then judges each one again under that name
/// (`judge` gets the original and the moved name; Some(why) keeps it, None removes it), and removes the
/// ones still unused or puts the rest back. A folder that cannot be moved, or is not what it was, stays.
fn remove_checked(
    root: &Path,
    go: Vec<Removed>,
    shape: Shape,
    s: &mut Sweep,
    between: &mut dyn FnMut(&Path),
    judge: &mut dyn FnMut(&str, &str) -> Option<String>,
) {
    let me = std::process::id();
    let mut moved = Vec::new();
    for r in go {
        let to = format!("{MOVED}{me}-{}", r.name);
        match scratch::rename_noreplace(&root.join(&r.name), &root.join(&to)) {
            Ok(()) => moved.push((r, to)),
            Err(e) => {
                let why = format!(
                    "could not be moved: {}",
                    scratch::no_replace_reason(&e, &to)
                );
                s.kept.push((r.name, why));
            }
        }
    }
    between(root);
    for (r, to) in moved {
        let verdict = judge(&r.name, &to);
        let path = root.join(&to);
        let is_shape = fs::symlink_metadata(&path).is_ok_and(|m| match shape {
            Shape::File => m.is_file(),
            Shape::Dir => m.is_dir() && !m.file_type().is_symlink(),
        });
        match verdict {
            None if is_shape => {
                let res = match shape {
                    Shape::File => fs::remove_file(&path),
                    Shape::Dir => fs::remove_dir_all(&path),
                };
                match res {
                    Ok(()) => s.removed.push(r),
                    Err(e) => {
                        keep_moved(shape, s, root, r, &to, format!("could not be removed: {e}"))
                    }
                }
            }
            None => keep_moved(
                shape,
                s,
                root,
                r,
                &to,
                "changed while it was looked at".into(),
            ),
            Some(why) => keep_moved(shape, s, root, r, &to, why),
        }
    }
}

/// Keeps a moved candidate under its own name. For an entry, a name a reader has made again in the
/// meantime means the moved copy is redundant: it goes, since an entry is keyed by its content. A folder
/// keeps the scratch sweep's rule, and stays moved when its name is taken.
fn keep_moved(shape: Shape, s: &mut Sweep, root: &Path, r: Removed, moved: &str, why: String) {
    if shape == Shape::Dir {
        return scratch::keep_back(s, root, r, moved, why);
    }
    match scratch::rename_noreplace(&root.join(moved), &root.join(&r.name)) {
        Ok(()) => s.kept.push((r.name, why)),
        Err(e)
            if e.raw_os_error() == Some(libc::EEXIST) && drop_moved_copy(root, moved, &r.name) =>
        {
            s.kept.push((
                r.name,
                format!("{why}; a reader made it again, so the moved copy is removed"),
            ));
        }
        Err(e) => {
            let msg = format!(
                "{why}; left as {moved}: {}",
                scratch::no_replace_reason(&e, &r.name)
            );
            s.kept.push((r.name, msg));
        }
    }
}

/// Removes a moved entry whose name is a regular file again. Both are regular files, and an entry is keyed
/// by its content, so the file standing under the name is the same text. Anything else stays.
fn drop_moved_copy(root: &Path, moved: &str, name: &str) -> bool {
    regular(root, moved) && regular(root, name) && fs::remove_file(root.join(moved)).is_ok()
}

fn regular(root: &Path, name: &str) -> bool {
    fs::symlink_metadata(root.join(name)).is_ok_and(|m| m.is_file())
}

/// Removes the moved copies a killed sweep left whose entry a reader has made again ([`keep_moved`]'s rule).
/// A copy whose sweep may still be running is left to [`scratch::restore_moved`], which says so. A dry run
/// lists them and removes nothing. Returns the names it handled.
fn drop_redundant_moved(dir: &Path, proc: &Proc, dry: bool, s: &mut Sweep) -> Vec<String> {
    let mut handled = Vec::new();
    let Ok(rd) = fs::read_dir(dir) else {
        return handled;
    };
    for ent in rd.flatten() {
        let Some(n) = ent.file_name().to_str().map(str::to_string) else {
            continue;
        };
        let Some((pid, orig)) = scratch::parse_moved(&n) else {
            continue;
        };
        if kind(&orig).is_none() || (proc.exists(pid) && proc.comm(pid).starts_with("cel")) {
            continue;
        }
        if !regular(dir, &orig) || !regular(dir, &n) {
            continue;
        }
        let bytes = fs::symlink_metadata(dir.join(&n)).map_or(0, |m| m.len());
        if dry || fs::remove_file(dir.join(&n)).is_ok() {
            let reason = format!("{orig} was made again; the moved copy is redundant");
            handled.push(n.clone());
            s.removed.push(Removed {
                name: n,
                bytes,
                reason,
            });
        }
    }
    handled
}

/// The repos that have an open review, from the reviewer registry (lib/run.sh's `_reviewers_state`, a
/// JSON array of rows with a string `repo` and `pane` and a non-null `pr`). A missing file is no review.
/// A file that is not such a registry is an error: the caller keeps every folder. The rows are the reviews
/// `cel agent start reviewer --repo` launched; a `--job` or `--shared` reviewer writes none, so a folder it
/// shares is kept by the build lock, the holds and the day untouched, not by this list.
pub fn open_repos(path: &Path) -> Result<BTreeSet<String>, String> {
    let text = match fs::read_to_string(path) {
        Ok(t) => t,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(BTreeSet::new()),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    let not = || format!("{} is not a reviewer registry", path.display());
    let Value::Arr(rows) = json::parse(&text).map_err(|_| not())? else {
        return Err(not());
    };
    let mut repos = BTreeSet::new();
    for r in &rows {
        let repo = r.get_str("repo").ok_or_else(not)?;
        let pane_ok = r.get_str("pane").is_some();
        let pr_ok = r.get("pr").is_some_and(|p| !matches!(p, Value::Null));
        if !pane_ok || !pr_ok {
            return Err(not());
        }
        repos.insert(repo.to_string());
    }
    Ok(repos)
}

/// A repo name as GitHub spells one: letters, digits, `.`, `_`, `-`.
fn repo_name(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// The subdirectories of `d` (links are not followed, so none is returned for a link).
fn subdirs(d: &Path) -> Vec<PathBuf> {
    let Ok(rd) = fs::read_dir(d) else {
        return Vec::new();
    };
    rd.flatten()
        .map(|e| e.path())
        .filter(|p| fs::symlink_metadata(p).is_ok_and(|m| m.is_dir()))
        .collect()
}

/// The lock files a cargo build folder holds: cel's own (rt_cargo's flock, held for the whole build) and
/// each profile's `.cargo-lock`, which sits one or two folders down (`debug/`, `<triple>/<profile>/`).
fn lock_files(dir: &Path) -> Vec<PathBuf> {
    let mut out = vec![dir.join(".cel-checkout.lock")];
    for d1 in subdirs(dir) {
        out.push(d1.join(".cargo-lock"));
        for d2 in subdirs(&d1) {
            out.push(d2.join(".cargo-lock"));
        }
    }
    out
}

/// The first lock of a build folder that another process holds, or None. Each lock is tried with the
/// flock cargo and rt_cargo take (`File::try_lock`) and released at once; one that cannot be tried keeps
/// the folder.
fn lock_held(dir: &Path) -> Option<String> {
    for p in lock_files(dir) {
        let f = match File::open(&p) {
            Ok(f) => f,
            Err(e) if e.kind() == ErrorKind::NotFound => continue,
            Err(e) => return Some(format!("{} cannot be read ({e})", p.display())),
        };
        match f.try_lock() {
            Ok(()) => {}
            Err(TryLockError::WouldBlock) => return Some(format!("a build holds {}", p.display())),
            Err(TryLockError::Error(e)) => {
                return Some(format!("{} cannot be tested ({e})", p.display()))
            }
        }
    }
    None
}

/// Whether `dir` is a build folder of `real` that a process holds, and why: the holds of every process
/// of `uid` (the scratch sweep's proof), then the locks. A folder whose age cannot be read or that
/// changed within the day is judged by the caller.
fn held(
    proof: &Proof,
    real: &str,
    name: &str,
    ids: &[(u64, u64)],
    place: &scratch::Place,
    dir: &Path,
) -> Option<String> {
    let path = format!("{real}/{name}");
    scratch::blocked(proof, &path, ids, place).or_else(|| lock_held(dir))
}

/// One pass over the reviewers' build folders in `root`. `open` is the registry's repos, or why it could
/// not be read (then no folder goes, and the note says why). Nothing is moved or removed in a dry run.
#[allow(clippy::too_many_arguments)]
pub fn sweep_reviews(
    root: &Path,
    registry: &Path,
    open: &Result<BTreeSet<String>, String>,
    proc: &Proc,
    uid: u32,
    now: SystemTime,
    dry: bool,
    shares: &mut dyn Shares,
    between: &mut dyn FnMut(&Path),
) -> Sweep {
    let mut s = Sweep::default();
    match fs::symlink_metadata(root) {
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
    let rd = match fs::read_dir(root) {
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
        let Some(repo) = name.strip_prefix(REVIEW_PREFIX) else {
            continue;
        };
        if !repo_name(repo) {
            continue;
        }
        match ent.file_type() {
            Ok(t) if t.is_symlink() => s.kept.push((name, "a link, not followed".into())),
            Ok(t) if t.is_dir() => cands.push(name),
            _ => {}
        }
    }
    cands.sort();
    // A pid namespace of its own cannot see the holds of the others: nothing is removed there, and it is
    // said only when there is a folder it would have looked at.
    if let Some(why) = scratch::nested_pid_namespace(proc) {
        if !cands.is_empty() {
            s.note = Some(why);
        }
        return s;
    }
    s.kept.extend(scratch::restore_moved(root, proc, dry));
    if cands.is_empty() {
        return s;
    }
    let open = match open {
        Ok(o) => o,
        Err(why) => {
            // a folder is kept because the registry cannot be read: the note says so in a real run too (the
            // kept lines show only in a dry run), and each candidate says so as well
            s.note = Some(format!(
                "the reviewer registry cannot be read ({why}), so no review build folder is removed"
            ));
            for name in cands {
                s.kept.push((
                    name,
                    format!("the reviewer registry cannot be read ({why}), so it is kept"),
                ));
            }
            return s;
        }
    };
    let real = match fs::canonicalize(root) {
        Ok(p) => p.to_string_lossy().into_owned(),
        Err(e) => {
            s.note = Some(format!("{}: cannot be resolved ({e})", root.display()));
            return s;
        }
    };
    let root_dev = match fs::metadata(root) {
        Ok(m) => m.dev(),
        Err(e) => {
            s.note = Some(format!("{}: cannot be read ({e})", root.display()));
            return s;
        }
    };
    let mounts = scratch::own_mounts(proc);
    let proof = Proof::load(proc, uid, &real, shares);
    let mut old = Vec::new();
    for name in cands {
        let repo = name[REVIEW_PREFIX.len()..].to_string();
        if open.contains(&repo) {
            s.kept
                .push((name, format!("repo {repo} has an open review")));
            continue;
        }
        let dir = root.join(&name);
        match scratch::age_and_size(&dir, now) {
            Err(why) => s.kept.push((name, format!("cannot be read ({why})"))),
            Ok(Age::Young) => s.kept.push((name, "changed within the last day".into())),
            Ok(Age::Old { bytes, days, ids }) => {
                let place = scratch::place_of(&mounts, &format!("{real}/{name}"), root_dev);
                match held(&proof, &real, &name, &ids, &place, &dir) {
                    Some(why) => s.kept.push((name, why)),
                    None => old.push(Removed {
                        reason: format!(
                            "untouched for {days} day{}, no open review, nothing holds it",
                            if days == 1 { "" } else { "s" }
                        ),
                        name,
                        bytes,
                    }),
                }
            }
        }
    }
    if dry {
        s.removed = old;
        return s;
    }
    let mut fresh: Option<Proof> = None;
    remove_checked(
        root,
        old,
        Shape::Dir,
        &mut s,
        between,
        &mut |orig, moved| {
            // THE SECOND LOOK READS THE REGISTRY AGAIN: a review that opened while gc looked (its repo now has a
            // row) keeps the folder, and so does a registry that can no longer be read.
            let repo = orig.strip_prefix(REVIEW_PREFIX).unwrap_or("");
            match open_repos(registry) {
                Err(why) => return Some(format!("the reviewer registry cannot be read ({why})")),
                Ok(now) if now.contains(repo) => {
                    return Some(format!("repo {repo} has an open review"))
                }
                Ok(_) => {}
            }
            let dir = root.join(moved);
            match scratch::age_and_size(&dir, now) {
                Err(why) => Some(format!("cannot be read ({why})")),
                Ok(Age::Young) => Some("changed within the last day".into()),
                Ok(Age::Old { ids, .. }) => {
                    let f = fresh.get_or_insert_with(|| Proof::load(proc, uid, &real, shares));
                    let place = scratch::place_of(&mounts, &format!("{real}/{moved}"), root_dev);
                    held(f, &real, moved, &ids, &place, &dir)
                }
            }
        },
    );
    s
}

/// What `cel gc` found in the caches: the yaml-json pass and the review folders.
pub struct Swept {
    pub yaml: YamlPass,
    pub reviews: Sweep,
}

/// Both passes, with the reviewer registry read once before them.
pub fn sweep(
    p: &Places,
    proc: &Proc,
    uid: u32,
    now: SystemTime,
    dry: bool,
    shares: &mut dyn Shares,
) -> Swept {
    let open = open_repos(&p.reviewers);
    let yaml = sweep_yaml(&p.yaml, &p.cursor, proc, now, dry, BOUNDS, &mut |_| {});
    let reviews = sweep_reviews(
        &p.cel,
        &p.reviewers,
        &open,
        proc,
        uid,
        now,
        dry,
        shares,
        &mut |_| {},
    );
    Swept { yaml, reviews }
}

/// The yaml-json pass's lines: a real run says what it removed and the space, a dry run lists what it
/// would remove (the first [`SHOWN`] by name, the rest counted) and how far the pass reached.
fn yaml_lines(y: &YamlPass, dir: &str, dry: bool) -> Vec<String> {
    const SHOWN: usize = 50;
    if let Some(n) = &y.sweep.note {
        return vec![format!("gc: yaml-json cache not swept: {n}")];
    }
    let total: u64 = y.sweep.removed.iter().map(|r| r.bytes).sum();
    let n = y.sweep.removed.len();
    let cut = if y.cut_by_time {
        ", cut by its time budget; the next pass goes on from there"
    } else {
        ""
    };
    let reach = format!(
        "{} of {} entries checked this pass in {:.2?}{cut}",
        y.examined, y.listed, y.elapsed
    );
    let mut out = Vec::new();
    if dry {
        for r in y.sweep.removed.iter().take(SHOWN) {
            out.push(format!(
                "  would remove {dir}/{} ({}): {}",
                r.name,
                scratch::size(r.bytes),
                r.reason
            ));
        }
        if n > 0 {
            out.push(format!(
                "gc: {n} yaml-json cache entr{} would be removed from {dir} ({}), {reach}{}",
                if n == 1 { "y" } else { "ies" },
                scratch::size(total),
                if n > SHOWN {
                    format!("; {} not listed", n - SHOWN)
                } else {
                    String::new()
                }
            ));
        }
    } else if n > 0 {
        out.push(format!(
            "gc: {n} yaml-json cache entr{} removed from {dir} ({}), {reach}",
            if n == 1 { "y" } else { "ies" },
            scratch::size(total)
        ));
    }
    out
}

/// The review folders' lines: each removal and, in a dry run, each folder kept with why.
fn review_lines(s: &Sweep, root: &str, dry: bool) -> Vec<String> {
    if let Some(n) = &s.note {
        return vec![format!("gc: review build folders not swept: {n}")];
    }
    let mut out = Vec::new();
    let total: u64 = s.removed.iter().map(|r| r.bytes).sum();
    let n = s.removed.len();
    if dry {
        for r in &s.removed {
            out.push(format!(
                "  would remove {root}/{} ({}): {}",
                r.name,
                scratch::size(r.bytes),
                r.reason
            ));
        }
        for (name, why) in &s.kept {
            out.push(format!("  kept {root}/{name}: {why}"));
        }
    } else if n > 0 {
        out.push(format!(
            "gc: {n} review build folder{} removed from {root} ({})",
            if n == 1 { "" } else { "s" },
            scratch::size(total)
        ));
    }
    out
}

/// The lines `cel gc` prints for both passes.
pub fn lines(s: &Swept, p: &Places, dry: bool) -> Vec<String> {
    let mut out = yaml_lines(&s.yaml, &p.yaml.display().to_string(), dry);
    out.extend(review_lines(&s.reviews, &p.cel.display().to_string(), dry));
    out
}

#[cfg(test)]
mod tests;
