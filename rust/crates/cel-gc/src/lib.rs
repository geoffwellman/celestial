//! `cel gc`: reclaims only positively identified, settled worktrees and
//! panes. A closed PR, a missing pane, or elapsed process lifetime is not
//! proof that work is disposable. Unknown discovery, process, or Git state
//! always keeps it. (docs/background-services.md.)
//!
//! Native here: the flags, the registry lock, discovery of every candidate
//! worktree (herdr's, solo agents', every registered repo's), the worktree
//! pass with its keep cache ([`cache`]) and its one /proc read ([`procs`],
//! with Samba's exports from [`samba`]), the process identity a removal asks
//! and the idle reap ([`ident`]), the forge's questions and who asks them
//! ([`forge`]), the stale-record prune, the per-repo report, the reviewer
//! pass ([`reviewers`], with the gc state files' lock and write in
//! [`state`]), the empty panes ([`panes`]), the review checkouts
//! ([`checkouts`], their /proc read in [`procs`] too), the summary and the
//! gc-kept.json cel doctor reads.
//!
//! The caches under `~/.cache/cel` that only grew ([`caches`]): the parsed
//! settings (`yaml-json`) and the reviewers' build folders.
//!
//! Verbs beside the sweep, for the bash that asks them: `cel gc
//! retire-target` and `cel gc retire-reviewer` (the one targeted
//! retirement, [`retire`]: `cel pr land` and `cel agent stop reviewer`) and
//! `cel gc doctor-lines` (what `cel doctor` says of the last sweep).
//!
//! Through the bash bridge (cel-proc), because the rules live in other bash
//! libraries: the registry and workspace readers (registry_names,
//! registry_path, ws_name, ws_repo_names, ws_product_names,
//! ws_solo_worktrees, ws_of_checkout, ws_github_user, forge_repo), gh as a
//! workspace's account (ws_gh, cel_gh_run), the agent roster
//! (cel_agent_list), the agents.yaml readers, repo_default_ref, the reviewer
//! and review-checkout rules other bash shares (see [`reviewers`],
//! [`retire`] and [`checkouts`]), and the passes kept in bash: --box
//! (box_sweep), --orphans (orphans_reap) and the Rust build cache
//! (rt_gc_target).

pub mod cache;
mod caches;
mod checkouts;
mod forge;
mod ident;
mod jq;
mod panes;
pub mod procs;
mod retire;
mod reviewers;
mod samba;
mod scratch;
mod state;
pub mod sys;

/// The libraries every bridge of `cel gc` sources, beside lib/common.sh.
/// Mail (a reviewer report, a retirement note) is `cmd_inbox`, lib/rt.sh's:
/// the Rust `cel inbox` in a child.
const LIBS: &[&str] = &[
    "registry", "solo", "manifest", "orphans", "box", "run", "memory", "rt",
];

use cache::{is_digits, is_state, Rec};
use cel_format::json::{self, Value};
use cel_proc::bridge::{Bridge, Error as BridgeError};
use cel_proc::procfs::Proc;
use procs::{index, Snapshot};
use std::collections::{HashMap, HashSet};
use std::fs::OpenOptions;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use sys::{git, git_status, herdr, ok, out, readlink_f, warn};

/// Why a kept row was kept, in the order the checks run: the summary and
/// cel doctor list them in this order.
pub const REASONS: [&str; 15] = [
    "owner",
    "follow-main owned",
    "claimed",
    "busy",
    "symlink",
    "live",
    "unlanded",
    "detached",
    "open-pr",
    "no-pr",
    "unidentified",
    "refused",
    "stale",
    "parent-missing",
    "stubborn",
];

const PRUNE_GRACE: &str = "7.days.ago";

type R<T> = Result<T, BridgeError>;

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Opts {
    pub reap: Option<String>,
    pub dry: bool,
    pub orphans: bool,
    pub box_sweep: bool,
    /// `--host`, the one-day-old spelling of `--box` (lib/renames.sh): it
    /// still works for one release, and says so on stderr.
    pub old_host: bool,
}

/// Parses `cel gc`'s flags; Err is the refusal `die` printed.
pub fn parse(args: &[String]) -> Result<Opts, String> {
    let mut o = Opts::default();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--reap" => {
                let h = args.get(i + 1).filter(|h| {
                    h.starts_with(|c: char| ('1'..='9').contains(&c))
                        && h.bytes().all(|b| b.is_ascii_digit())
                });
                let Some(h) = h else {
                    return Err("cel gc: --reap requires a positive whole number of hours".into());
                };
                o.reap = Some(h.clone());
                i += 2;
            }
            "--orphans" => (o.orphans, i) = (true, i + 1),
            "--box" => (o.box_sweep, i) = (true, i + 1),
            "--host" => (o.box_sweep, o.old_host, i) = (true, true, i + 1),
            "--dry-run" => (o.dry, i) = (true, i + 1),
            a => {
                return Err(format!(
                "cel gc: unknown argument '{a}' (want --reap <hours>, --orphans, --box, --dry-run)"
            ))
            }
        }
    }
    Ok(o)
}

/// `cel gc <args>`: the exit status. Never exits the process itself, so the
/// steward's gc step runs the same code in its own process.
pub fn main(args: &[String]) -> i32 {
    let rest = args.get(1..).unwrap_or_default();
    match args.first().map(String::as_str).unwrap_or("") {
        "doctor-lines" if rest.is_empty() => return retire::doctor_main(),
        "doctor-lines" => {
            out(&cel_format::term::err("usage: cel gc doctor-lines"));
            return 1;
        }
        "retire-target" => return verb(rest, retire::target_main),
        "retire-reviewer" => return verb(rest, retire::stop_main),
        _ => {}
    }
    let opts = match parse(args) {
        Ok(o) => o,
        Err(e) => {
            out(&cel_format::term::err(&e));
            return 1;
        }
    };
    if opts.old_host {
        sys::err("cel gc --host is now cel gc --box (old name works until v0.7)\n");
    }
    let Some(bridge) = bridge() else {
        return 1;
    };
    let mut gc = Gc::new(bridge, opts);
    let code = match gc.run() {
        Ok(c) => c,
        Err(BridgeError::Died(c)) => return c,
        Err(BridgeError::Io(e)) => {
            out(&cel_format::term::err(&format!("cel gc: {e}")));
            1
        }
    };
    gc.b.close();
    code
}

/// The bridge every `cel gc` job asks the bash it needs through; None (said)
/// when it cannot start.
fn bridge() -> Option<Bridge> {
    let Some(root) = std::env::var_os("CEL_ROOT").filter(|r| !r.is_empty()) else {
        out(&cel_format::term::err(
            "cel gc: CEL_ROOT is not set - run it as cel gc",
        ));
        return None;
    };
    match Bridge::spawn(Path::new(&root), LIBS) {
        Ok(b) => Some(b),
        Err(e) => {
            out(&cel_format::term::err(&format!(
                "cel gc: cannot start bash: {e}"
            )));
            None
        }
    }
}

/// One verb beside the sweep, run with its own bridge: its exit status.
fn verb(args: &[String], f: fn(&mut Bridge, &[String]) -> R<i32>) -> i32 {
    let Some(mut b) = bridge() else {
        return 1;
    };
    let code = match f(&mut b, args) {
        Ok(c) => c,
        Err(BridgeError::Died(c)) => return c,
        Err(BridgeError::Io(e)) => {
            out(&cel_format::term::err(&format!("cel gc: {e}")));
            1
        }
    };
    b.close();
    code
}

struct Cand {
    dir: String,
    ws: String,
    solo: bool,
    repo: bool,
}

struct Repo {
    label: String,
    clone: String,
    common: String,
    /// (kind, path, outcome key)
    wts: Vec<(String, String, String)>,
}

/// One row's cache facts (`_gc_cache_row`'s r_* and c_*); "" is not known.
#[derive(Default)]
struct Row {
    hit: bool,
    key: bool,
    branch: String,
    head: String,
    def: String,
    defsha: String,
    state: String,
    at: String,
    anc: String,
    merged: String,
    n: String,
    last: String,
    /// None: not read yet; Some(None): git could not say.
    status: Option<Option<String>>,
}

struct Gc {
    b: Bridge,
    o: Opts,
    proc: Proc,
    /// The proc root the identity and the reap read ([`ident::proc_root`]).
    idproc: Proc,
    idmemo: ident::Memo,
    /// Every registered repo's clone: "<real clone path>\t<wsdir>\t<repo>"
    /// lines, read once a sweep.
    clones: String,
    home: String,
    /// Why the retirement packets could not be read in full this pass, once a
    /// lookup said so (`checkouts::rc_cited`): every checkout judged from
    /// them is kept.
    cited_unknown: Option<String>,
    /// A dry run's one read of the packets (`checkouts::rc_cited`): nothing
    /// changes on disk between its asks, so the final check of each removal
    /// candidate reuses it rather than reading them all again.
    dry_cited: Option<std::collections::HashSet<String>>,
    kept: u64,
    removed: u64,
    counts: HashMap<&'static str, u64>,
    unidentified: Vec<String>,
    outcome: HashMap<String, String>,
    cands: Vec<Cand>,
    managed: Vec<String>,
    repos: Vec<Repo>,
    checkouts: HashSet<String>,
    inner: HashSet<String>,
    claims: HashSet<String>,
    claims_known: bool,
    realm: HashMap<String, String>,
    owner_rr: HashMap<String, String>,
    snap: Option<Snapshot>,
    cache: HashMap<String, Rec>,
    cache_new: Vec<(String, Rec)>,
    forge: forge::Forge,
    feed: HashMap<String, Option<String>>,
    defs: HashMap<String, (String, String)>,
    max_age: Option<i64>,
    agents: String,
    names: String,
}

fn lines(s: &str) -> impl Iterator<Item = &str> {
    s.split('\n').filter(|l| !l.is_empty())
}

/// `~/.herdr/worktrees/*/*` that are directories, in bash's glob order (the
/// locale's collation, sorted), as the bash walk that chose this pass's row
/// order gave them. The bridge globs, so the order is bash's own in every
/// locale; a directory listing's order is the filesystem's and differs
/// from box to box.
fn worktree_dirs(b: &mut Bridge, home: &str) -> R<Vec<String>> {
    let root = format!("{home}/.herdr/worktrees");
    let r = b.call(&["cel_bridge_dirs", &root, "*/*"])?;
    Ok(lines(&r.out).map(str::to_string).collect())
}

/// jq's `.a.b` on a value, null when a step is absent or not an object.
fn path<'a>(v: &'a Value, keys: &[&str]) -> Option<&'a Value> {
    keys.iter().try_fold(v, |v, k| v.get(k))
}

fn is_str(v: Option<&Value>, nonempty: bool) -> bool {
    matches!(v, Some(Value::Str(s)) if !nonempty || !s.is_empty())
}

/// `_gc_panes_known`: a non-empty pane list, each pane with an id, a cwd and
/// a status herdr defines.
fn panes_known(text: &str) -> bool {
    let Ok(v) = json::parse(text) else {
        return false;
    };
    let Some(Value::Arr(p)) = path(&v, &["result", "panes"]) else {
        return false;
    };
    !p.is_empty()
        && p.iter().all(|x| {
            is_str(x.get("pane_id"), true)
                && is_str(x.get("cwd"), true)
                && matches!(
                    x.get_str("agent_status"),
                    Some("idle" | "done" | "working" | "blocked" | "unknown" | "none")
                )
        })
}

fn panes_settled(text: &str) -> bool {
    panes_known(text)
        && json::parse(text).is_ok_and(|v| match path(&v, &["result", "panes"]) {
            Some(Value::Arr(p)) => p
                .iter()
                .all(|x| matches!(x.get_str("agent_status"), Some("idle" | "done" | "none"))),
            _ => false,
        })
}

/// `jq -r '.result.panes[0].cwd'`.
fn first_pane_cwd(text: &str) -> String {
    let Ok(v) = json::parse(text) else {
        return String::new();
    };
    match path(&v, &["result", "panes"]) {
        Some(Value::Arr(p)) => p
            .first()
            .and_then(|x| x.get("cwd"))
            .cloned()
            .unwrap_or(Value::Null)
            .interp(),
        _ => "null".into(),
    }
}

/// `jq -r '.result.<list>[]?.cwd | strings'`; None when jq would fail.
fn cwds_of(text: &str, list: &str) -> Option<Vec<String>> {
    let v = json::parse(text).ok()?;
    let items: Vec<&Value> = match path(&v, &["result", list]) {
        Some(Value::Arr(a)) => a.iter().collect(),
        Some(Value::Obj(o)) => o.iter().map(|(_, x)| x).collect(),
        _ => Vec::new(),
    };
    let mut out = Vec::new();
    for x in items {
        match x {
            Value::Obj(_) => {
                if let Some(Value::Str(s)) = x.get("cwd") {
                    out.push(s.clone());
                }
            }
            Value::Null => {}
            _ => return None,
        }
    }
    Some(out)
}

/// `jq -e '.state == "MERGED" and .headRefOid == $h'`: Some(answer), or
/// None when jq would fail (no JSON, not an object).
fn merged_head(pr: &str, head: &str) -> Option<bool> {
    let v = json::parse(pr).ok()?;
    match v {
        Value::Obj(_) | Value::Null => {
            Some(v.get_str("state") == Some("MERGED") && v.get_str("headRefOid") == Some(head))
        }
        _ => None,
    }
}

impl Gc {
    fn new(b: Bridge, o: Opts) -> Gc {
        Gc {
            b,
            o,
            proc: Proc::default(),
            idproc: ident::proc_root(),
            idmemo: ident::Memo::default(),
            clones: String::new(),
            home: std::env::var("HOME").unwrap_or_default(),
            cited_unknown: None,
            dry_cited: None,
            kept: 0,
            removed: 0,
            counts: HashMap::new(),
            unidentified: Vec::new(),
            outcome: HashMap::new(),
            cands: Vec::new(),
            managed: Vec::new(),
            repos: Vec::new(),
            checkouts: HashSet::new(),
            inner: HashSet::new(),
            claims: HashSet::new(),
            claims_known: false,
            realm: HashMap::new(),
            owner_rr: HashMap::new(),
            snap: None,
            cache: HashMap::new(),
            cache_new: Vec::new(),
            forge: forge::Forge::default(),
            feed: HashMap::new(),
            defs: HashMap::new(),
            max_age: cache::max_age(),
            agents: String::new(),
            names: String::new(),
        }
    }

    fn dry_suffix(&self) -> &'static str {
        if self.o.dry {
            " (dry run)"
        } else {
            ""
        }
    }

    /// `_gc_keep <reason> [dir]` for row `dir`.
    fn keep(&mut self, r: &'static str, dir: &str) {
        *self.counts.entry(r).or_insert(0) += 1;
        if r == "unidentified" {
            self.unidentified.push(dir.to_string());
        }
        self.outcome.insert(dir.to_string(), r.to_string());
        self.kept += 1;
        if self.o.dry {
            out(&format!("  kept {dir}: {r}\n"));
        }
    }

    fn env_path(&self, var: &str, file: &str) -> PathBuf {
        state_path(var, file)
    }

    fn run(&mut self) -> R<i32> {
        let dry = if self.o.dry { "1" } else { "0" };
        // THE PROCESS SWEEP IS ITS OWN VERB, deliberately not a stage of the
        // worktree GC: it needs none of herdr, gh or the registry lock, so it
        // does not inherit the reasons not to run.
        if self.o.orphans {
            let r = self
                .b
                .call(&["orphans_reap", if self.o.dry { "--dry-run" } else { "" }])?;
            if !r.ok() {
                return Ok(r.status);
            }
            out(&if r.out.is_empty() {
                "no orphans\n".into()
            } else {
                format!("{}\n", r.out)
            });
            return Ok(0);
        }
        // The Rust build cache needs nothing the worktree pass needs.
        self.b.run(&["rt_gc_target", dry])?;
        // THE SCRATCH FOLDER cel's own tests and probes leave (scratch.rs). It needs none of the
        // worktree pass's tools or locks, so it runs here, before their checks. An empty HOME has
        // no folder to name: nothing is swept rather than a folder of the working directory.
        if !self.home.is_empty() {
            let swept = scratch::sweep_here(
                Path::new(&self.home),
                &self.proc,
                cel_proc::procfs::euid(),
                std::time::SystemTime::now(),
                self.o.dry,
                &mut samba::System,
            );
            let root = format!("{}/{}", self.home, scratch::ROOT);
            for l in scratch::lines(&swept, &root, self.o.dry) {
                out(&format!("{l}\n"));
            }
            // THE CACHES cel keeps under ~/.cache/cel, which only grew: the parsed settings and the
            // reviewers' build folders (caches.rs). Like the scratch folder, they need none of the
            // worktree pass's tools or locks.
            let places = caches::Places::from_env(&self.home);
            let swept = caches::sweep(
                &places,
                &self.proc,
                cel_proc::procfs::euid(),
                std::time::SystemTime::now(),
                self.o.dry,
                &mut samba::System,
            );
            for l in caches::lines(&swept, &places, self.o.dry) {
                out(&format!("{l}\n"));
            }
        }
        if !["herdr", "jq", "gh", "flock"].iter().all(|t| sys::have(t)) {
            out(&cel_format::term::err(
                "cel gc: herdr, jq, gh and flock are required",
            ));
            return Ok(1);
        }
        // A missing registry or failed roster is not an empty fleet. The
        // registry lock is held for the whole run, on a descriptor nothing
        // this process starts inherits.
        let registry = self.b.get("CEL_REGISTRY")?;
        if !Path::new(&registry).is_file() || std::fs::File::open(&registry).is_err() {
            warn("registry unavailable - GC skipped");
            return Ok(0);
        }
        let Ok(lock) = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(format!("{registry}.lock"))
        else {
            warn("registry lock unavailable - GC skipped");
            return Ok(0);
        };
        if lock.try_lock().is_err() {
            warn("registry busy - GC skipped");
            return Ok(0);
        }
        let r = self.b.call_quiet(&["registry_names"])?;
        if !r.ok() {
            warn("registry unreadable - GC skipped");
            return Ok(0);
        }
        self.names = r.out;
        let roster = herdr(&["workspace", "list"]);
        let ids = roster.ok.then(|| workspace_ids(&roster.out)).flatten();
        let ids = match ids {
            Some(ids) => {
                let a = self.b.call_quiet(&["cel_agent_list"])?;
                (a.ok() && agents_valid(&a.out)).then(|| {
                    self.agents = a.out;
                    ids
                })
            }
            None => None,
        };
        let Some(ids) = ids else {
            warn("herdr discovery unavailable - GC skipped");
            return Ok(0);
        };

        self.clones = self.rc_clones()?;
        let clones = self.clones.clone();
        // NEVER SILENT: announce the sweep up front, so a slow run is
        // distinguishable from a hung one.
        sys::err(&format!(
            "gc: sweeping {} workspace(s){}\n",
            lines(&self.names).count(),
            self.dry_suffix()
        ));
        // The panes whose agent is gone entirely: their own roster read, as the
        // agent list omits exactly the panes this pass is for.
        let all = herdr(&["pane", "list"]);
        let all_panes = (all.ok
            && json::parse(&all.out)
                .is_ok_and(|v| matches!(path(&v, &["result", "panes"]), Some(Value::Arr(_)))))
        .then_some(all.out);
        match &all_panes {
            Some(p) => self.idle_panes(p),
            None => warn("pane list unavailable - empty panes kept"),
        }
        // Complete discovery BEFORE removing anything. A failed pane read must
        // not make its worktree look orphaned to a later pass.
        let wt_root = format!("{}/.herdr/worktrees/", self.home);
        for id in &ids {
            let panes = herdr(&["pane", "list", "--workspace", id]);
            if !panes.ok || !panes_known(&panes.out) {
                warn("pane discovery unavailable - GC skipped");
                return Ok(0);
            }
            let cwd = first_pane_cwd(&panes.out);
            if !cwd.starts_with(&wt_root) {
                continue;
            }
            self.managed.push(cwd.clone());
            if !panes_settled(&panes.out) {
                self.keep("busy", &cwd);
                continue;
            }
            self.cands.push(Cand {
                dir: cwd,
                ws: id.clone(),
                solo: false,
                repo: false,
            });
        }
        let dirs = worktree_dirs(&mut self.b, &self.home)?;
        for d in &dirs {
            if !self.managed.iter().any(|m| m == d) {
                self.cands.push(Cand {
                    dir: d.clone(),
                    ws: String::new(),
                    solo: false,
                    repo: false,
                });
            }
        }
        // A SOLO AGENT'S OWN WORKTREES: they must show a MERGED or CLOSED PR
        // for their exact head, as one with no PR yet may be brand new.
        let solo = self.solo_worktrees()?;
        for d in lines(&solo) {
            self.cands.push(Cand {
                dir: d.to_string(),
                ws: String::new(),
                solo: true,
                repo: false,
            });
        }
        // EVERY OTHER WORKTREE OF EVERY REGISTERED REPO, wherever it lives.
        self.repo_discover(&clones, all_panes.as_deref())?;

        // one realpath per run, not per row
        let dirs: Vec<&str> = self.cands.iter().map(|c| c.dir.as_str()).collect();
        if let Some(rs) = sys::realpath_m(&dirs) {
            for (p, r) in dirs.iter().zip(rs) {
                if !r.is_empty() {
                    self.realm.insert(p.to_string(), r);
                }
            }
        }
        self.cache = cache::load(&self.cache_file());
        // The /proc snapshot before the forge is asked, as before: a process
        // entering a worktree after it is the live recheck's to see.
        if self.cands.iter().any(|c| c.ws.is_empty()) {
            self.snap_load()?;
        }
        self.forge_prefetch(&clones)?;
        let cands = std::mem::take(&mut self.cands);
        for c in &cands {
            self.row(c)?;
        }
        self.cands = cands;
        cache::save(&self.cache_file(), &self.cache_new);
        let pruned = self.repo_prune();
        let repos_json = self.repo_report();
        let lost = self.lost_entries()?;
        let mut reaped = 0u64;
        if let Some(h) = self.o.reap.clone() {
            let (agents, names, home) =
                (self.agents.clone(), self.names.clone(), self.home.clone());
            let file = state_dir().join("gc-idle.json");
            let mut w = ident::Live {
                b: &mut self.b,
                m: &mut self.idmemo,
            };
            let r = ident::reap(
                &self.idproc,
                &mut w,
                &h,
                self.o.dry,
                &agents,
                &names,
                &home,
                &file,
            )?;
            reaped = r.reaped;
            if r.stubborn > 0 {
                *self.counts.entry("stubborn").or_insert(0) += r.stubborn;
                self.kept += r.stubborn;
            }
        }
        // THE REVIEWERS, which no pass here ever looked at: a reviewer runs in
        // the orchestrator's own checkout.
        let swept = self.reviewers()?;
        // Their checkouts, once the PR is long settled: after the reviewer pass.
        let rc_fragment = self.review_checkouts(&clones)?;
        // AFTER the worktree pass, deliberately: a freed worktree may have been
        // the last reference to a cache entry.
        let (mut box_line, mut box_rc) = (String::new(), 0);
        if self.o.box_sweep {
            box_rc = self.b.cond(&["box_sweep", dry])?;
            let f = self.b.call(&["box_summary_fragment"])?;
            if !f.ok() {
                return Ok(f.status);
            }
            box_line = f.out;
        }
        let stale = if pruned == 0 {
            String::new()
        } else {
            format!(
                ", {pruned} stale worktree records {}pruned",
                if self.o.dry { "would be " } else { "" }
            )
        };
        let lost = if lost == 0 {
            String::new()
        } else {
            format!(", {lost} worktrees whose git entry is lost (cel doctor names them)")
        };
        out(&format!(
            "gc: {} worktrees removed, {} reviewers closed{}, {} agents reaped, {} kept{}{}{}{}{}{}\n",
            self.removed,
            swept.closed,
            swept.protected,
            reaped,
            self.kept,
            kept_line(&self.counts),
            stale,
            lost,
            rc_fragment,
            box_line,
            self.dry_suffix()
        ));
        // A BLIND GC MUST NOT LOOK LIKE AN IDLE ONE.
        if self.counts.get("unidentified").copied().unwrap_or(0) > 0 {
            warn(&format!(
                "unidentified agents kept: {}",
                self.unidentified.join(" ")
            ));
        }
        self.kept_save(repos_json);
        drop(lock);
        Ok(box_rc)
    }

    fn cache_file(&self) -> PathBuf {
        self.env_path("CEL_GC_CACHE_STATE", "gc-cache.json")
    }

    // ── discovery ──────────────────────────────────────────────────────────

    /// `_gc_paths_both`: each path as given and resolved (`realpath -m`), one
    /// realpath for the whole list.
    fn paths_both(paths: &[String]) -> Vec<String> {
        let ps: Vec<&str> = paths
            .iter()
            .map(String::as_str)
            .filter(|p| !p.is_empty())
            .collect();
        let rs = sys::realpath_m(&ps);
        let mut out = Vec::with_capacity(ps.len() * 2);
        for (i, p) in ps.iter().enumerate() {
            out.push(p.to_string());
            let r = match &rs {
                Some(rs) => Some(rs[i].clone()),
                None => sys::realpath_one(p),
            };
            if let Some(r) = r {
                if r != *p {
                    out.push(r);
                }
            }
        }
        out
    }

    /// Appends every repo worktree no other pass owns to the candidates, and
    /// records each repo's worktrees as (kind, path, outcome key): row (this
    /// pass), seen (the herdr or solo pass's), review (the review-checkout
    /// pass's) or stale. Fills the claim indexes.
    fn repo_discover(&mut self, clones: &str, all_panes: Option<&str>) -> R<()> {
        let mut seen: HashMap<String, String> = HashMap::new();
        let known: Vec<String> = self
            .cands
            .iter()
            .map(|c| c.dir.clone())
            .chain(self.managed.iter().cloned())
            .collect();
        for d in &known {
            seen.insert(d.clone(), d.clone());
            if let Some(r) = readlink_f(d) {
                seen.insert(r, d.clone());
            }
        }
        let review_dir = self.b.call(&["_run_review_dir"])?.out;
        let rd = readlink_f(&review_dir).unwrap_or_default();
        // Registered checkouts: each clone, by its real path and as repos/<r>.
        let mut co = Vec::new();
        let clone_rows: Vec<(String, String, String)> = lines(clones)
            .map(|l| {
                let mut f = l.splitn(3, '\t').map(str::to_string);
                (
                    f.next().unwrap_or_default(),
                    f.next().unwrap_or_default(),
                    f.next().unwrap_or_default(),
                )
            })
            .collect();
        for (cl, wsdir, rp) in &clone_rows {
            if !cl.is_empty() {
                co.push(cl.clone());
                co.push(format!("{wsdir}/repos/{rp}"));
            }
        }
        index(Self::paths_both(&co), true, &mut self.checkouts);
        if let Some(ap) = all_panes {
            if let (Some(a), Some(b)) = (cwds_of(ap, "panes"), cwds_of(&self.agents, "agents")) {
                let both: Vec<String> = a.into_iter().chain(b).collect();
                index(Self::paths_both(&both), true, &mut self.claims);
                self.claims_known = true;
            }
        }
        // _gc_repo_clones: each clone once, by its common git dir
        let mut by_common: Vec<(String, String, String)> = Vec::new();
        let mut seen_common = HashSet::new();
        for (cl, wsdir, r) in &clone_rows {
            if cl.is_empty() {
                continue;
            }
            let c = git(
                cl,
                &["rev-parse", "--path-format=absolute", "--git-common-dir"],
            );
            let c = if c.ok {
                readlink_f(&c.out).unwrap_or_default()
            } else {
                String::new()
            };
            let ws = self.b.call_quiet(&["ws_name", wsdir])?;
            let ws = if ws.ok() { ws.out } else { String::new() };
            let base = if ws.is_empty() {
                wsdir.rsplit('/').next().unwrap_or("").to_string()
            } else {
                ws
            };
            if !c.is_empty() && !seen_common.insert(c.clone()) {
                continue;
            }
            by_common.push((c, format!("{base}/{r}"), cl.clone()));
        }
        let mut all = Vec::new();
        for (common, label, clone) in by_common {
            // The bash read these lines with IFS=$'\t', which drops an empty
            // leading field: a clone whose common dir could not be named was
            // reported under its path, with no clone named after it.
            let recs = if common.is_empty() {
                None
            } else {
                repo_list(&common)
            };
            let Some(recs) = recs else {
                let (label, clone) = if common.is_empty() {
                    (clone, String::new())
                } else {
                    (label, clone)
                };
                warn(&format!(
                    "{label}: cannot list the worktrees of {clone} - none of them looked at"
                ));
                continue;
            };
            let mut wts = Vec::new();
            for (p, _locked, stale) in recs {
                all.push(p.clone());
                let r = readlink_f(&p).unwrap_or_else(|| p.clone());
                let (kind, key) = if stale {
                    ("stale", p.clone())
                } else if let Some(k) = seen.get(&p) {
                    ("seen", k.clone())
                } else if let Some(k) = seen.get(&r) {
                    ("seen", k.clone())
                } else if !rd.is_empty()
                    && r.strip_prefix(rd.as_str())
                        .is_some_and(|x| x.starts_with('/'))
                {
                    ("review", p.clone())
                } else {
                    seen.insert(p.clone(), p.clone());
                    seen.insert(r, p.clone());
                    self.cands.push(Cand {
                        dir: p.clone(),
                        ws: String::new(),
                        solo: true,
                        repo: true,
                    });
                    ("row", p.clone())
                };
                wts.push((kind.to_string(), p, key));
            }
            self.repos.push(Repo {
                label,
                clone,
                common,
                wts,
            });
        }
        // What no tree may contain: every other worktree and candidate, the
        // owner roots, the review checkouts and every registered workspace.
        let mut inner: Vec<String> = all;
        inner.extend(self.cands.iter().map(|c| c.dir.clone()));
        inner.extend(self.managed.iter().cloned());
        inner.push(self.owner_root());
        inner.push(review_dir);
        for ws in lines(&self.names.clone()) {
            let p = self.b.call_quiet(&["registry_path", ws])?;
            inner.extend(lines(&p.out).map(str::to_string));
        }
        index(Self::paths_both(&inner), false, &mut self.inner);
        Ok(())
    }

    // ── the row checks ─────────────────────────────────────────────────────

    fn owner_root(&self) -> String {
        format!("{}/orca/workspaces", self.home)
    }

    fn is_owner(&mut self, d: &str) -> bool {
        let real = readlink_f(d).unwrap_or_else(|| d.to_string());
        let root = self.owner_root();
        let rr = self
            .owner_rr
            .entry(root.clone())
            .or_insert_with(|| readlink_f(&root).unwrap_or_else(|| root.clone()))
            .clone();
        let under = |x: &str, base: &str| {
            x == base || x.strip_prefix(base).is_some_and(|r| r.starts_with('/'))
        };
        [d, real.as_str()]
            .iter()
            .any(|x| under(x, &root) || under(x, &rr))
    }

    fn resolved(&mut self, d: &str) -> String {
        if let Some(r) = self.realm.get(d) {
            return r.clone();
        }
        sys::realpath_one(d).unwrap_or_else(|| d.to_string())
    }

    /// Something else's: equal to or above a registered checkout, strictly
    /// above any other path gc knows of.
    fn contains_other(&mut self, d: &str) -> bool {
        let r = self.resolved(d);
        [d, r.as_str()]
            .iter()
            .any(|x| self.checkouts.contains(*x) || self.inner.contains(*x))
    }

    /// A pane or agent sits in it, or nobody can say. Repo rows.
    fn occupied(&mut self, d: &str) -> bool {
        if !self.claims_known {
            return true;
        }
        let r = self.resolved(d);
        self.claims.contains(d) || self.claims.contains(&r)
    }

    fn snap_load(&mut self) -> R<()> {
        if self.snap.is_none() {
            self.snap = Some(Snapshot::load(&self.proc, &mut samba::System));
        }
        Ok(())
    }

    fn has_process(&mut self, d: &str) -> R<bool> {
        self.snap_load()?;
        Ok(self.snap.as_ref().is_some_and(|s| s.has_process(d)))
    }

    /// The live check right before a removal: /proc again, and Samba's
    /// exports read afresh.
    fn has_process_live(&mut self, d: &str) -> R<bool> {
        Ok(Snapshot::fresh(&self.proc, &mut samba::System, d))
    }

    fn default_ref(&mut self, d: &str) -> R<Option<String>> {
        let r = self.b.call(&["repo_default_ref", d])?;
        Ok(r.ok().then_some(r.out))
    }

    /// Every agent in `d` is an identified runtime of ours ([`ident`]).
    fn removable(&mut self, agents: &str, d: &str) -> R<bool> {
        let (names, home) = (self.names.clone(), self.home.clone());
        let mut w = ident::Live {
            b: &mut self.b,
            m: &mut self.idmemo,
        };
        ident::removable(&self.idproc, &mut w, agents, d, &names, &home)
    }

    /// Every repo every registered workspace declares, by the real path of
    /// its clone (repos/<r> may be a symlink to a clone elsewhere):
    /// "<real clone path>\t<wsdir>\t<repo>" lines.
    fn rc_clones(&mut self) -> R<String> {
        let mut out = Vec::new();
        for ws in lines(&self.names.clone()) {
            let p = self.b.call_quiet(&["registry_path", ws])?;
            if !p.ok() || p.out.is_empty() || !Path::new(&p.out).join("workspace.yaml").is_file() {
                continue;
            }
            let repos = self.b.call_quiet(&["ws_repo_names", &p.out])?.out;
            for r in lines(&repos) {
                if let Some(real) =
                    readlink_f(&format!("{}/repos/{r}", p.out)).filter(|x| Path::new(x).is_dir())
                {
                    out.push(format!("{real}\t{}\t{r}", p.out));
                }
            }
        }
        Ok(out.join("\n"))
    }

    /// A SOLO AGENT'S OWN WORKTREES (<ws>/.cel/solo/<product>/<branch>), one
    /// per line.
    fn solo_worktrees(&mut self) -> R<String> {
        let mut out = Vec::new();
        for ws in lines(&self.names.clone()) {
            let p = self.b.call_quiet(&["registry_path", ws])?;
            if !p.ok() {
                continue;
            }
            let products = self.b.call_quiet(&["ws_product_names", &p.out])?.out;
            for sp in products.split_whitespace() {
                let wts = self.b.call(&["ws_solo_worktrees", &p.out, sp])?.out;
                out.extend(lines(&wts).map(str::to_string));
            }
        }
        Ok(out.join("\n"))
    }

    /// `_gc_landed_clean`: a clean tree whose HEAD the remote default
    /// contains, or - squash merges need not keep ancestry - whose exact head
    /// the forge attests MERGED.
    fn landed_clean(&mut self, d: &str, state: &str) -> R<bool> {
        let Some(def) = self.default_ref(d)? else {
            return Ok(false);
        };
        if git_status(d, &["symbolic-ref", "--quiet", "HEAD"]) != Some(0) {
            return Ok(false);
        }
        let st = git(d, &["status", "--porcelain", "--untracked-files=all"]);
        if !st.ok || !st.out.is_empty() {
            return Ok(false);
        }
        if git_status(d, &["merge-base", "--is-ancestor", "HEAD", &def]) == Some(0) {
            return Ok(true);
        }
        if state != "MERGED" {
            return Ok(false);
        }
        let head = git(d, &["rev-parse", "--verify", "HEAD"]);
        if !head.ok {
            return Ok(false);
        }
        let pr = self.gc_gh(d, &["pr", "view", "--json", "state,headRefOid"])?;
        Ok(pr.ok() && merged_head(&pr.out, &head.out) == Some(true))
    }

    /// `_gc_flag_unlanded`: says so when a kept tree holds work 2 days old.
    fn flag_unlanded(&mut self, d: &str) -> R<()> {
        let Some(def) = self.default_ref(d)? else {
            warn(&format!(
                "UNKNOWN: {d} has no verifiable remote default - kept"
            ));
            return Ok(());
        };
        let n = git(d, &["rev-list", "--count", &format!("{def}..HEAD")]);
        let st =
            n.ok.then(|| git(d, &["status", "--porcelain", "--untracked-files=all"]));
        let last = st
            .as_ref()
            .filter(|s| s.ok)
            .map(|_| git(d, &["log", "-1", "--format=%ct"]));
        let (Some(st), Some(last)) = (st.filter(|s| s.ok), last.filter(|l| l.ok)) else {
            warn(&format!("UNKNOWN: cannot inspect {d} - kept"));
            return Ok(());
        };
        unlanded_warn(d, &n.out, &last.out, &st.out);
        Ok(())
    }

    /// The clone's remote default and its commit, once per sweep.
    fn cache_def(&mut self, common: &str, d: &str) -> R<(String, String)> {
        if let Some(x) = self.defs.get(common) {
            return Ok(x.clone());
        }
        let mut def = self.default_ref(d)?.unwrap_or_default();
        let mut sha = String::new();
        if !def.is_empty() {
            let s = git(
                d,
                &[
                    "rev-parse",
                    "--verify",
                    "--quiet",
                    &format!("{def}^{{commit}}"),
                ],
            );
            if s.ok {
                sha = s.out;
            } else {
                def.clear();
            }
        }
        self.defs
            .insert(common.to_string(), (def.clone(), sha.clone()));
        Ok((def, sha))
    }

    /// The row's key facts and, when every one matches a cached entry whose
    /// PRs are quiet, that entry's facts.
    fn cache_row(&mut self, d: &str, common: &str, solo: bool) -> R<Row> {
        let mut row = Row::default();
        let b = git(d, &["symbolic-ref", "--quiet", "--short", "HEAD"]);
        if !b.ok {
            return Ok(row);
        }
        row.branch = b.out;
        let h = git(d, &["rev-parse", "--verify", "HEAD"]);
        if !h.ok {
            row.branch.clear();
            return Ok(row);
        }
        row.head = h.out;
        (row.def, row.defsha) = self.cache_def(common, d)?;
        if row.def.is_empty() || row.defsha.is_empty() {
            return Ok(row);
        }
        row.key = true;
        let Some(rec) = self.cache.get(d).cloned() else {
            return Ok(row);
        };
        let solo_s = if solo { "true" } else { "false" };
        if rec[0] == solo_s
            && rec[1] == row.branch
            && rec[2] == row.head
            && rec[3] == row.defsha
            && matches!(rec[4].as_str(), "MERGED" | "CLOSED" | "OPEN" | "NONE")
            && is_digits(&rec[5])
            && self.feed_quiet(common, d, &row.branch, &rec[5])?
        {
            row.hit = true;
            [row.state, row.at, row.anc, row.merged, row.n, row.last] =
                [&rec[4], &rec[5], &rec[6], &rec[7], &rec[8], &rec[9]].map(|s| s.to_string());
        }
        Ok(row)
    }

    fn feed_quiet(&mut self, common: &str, d: &str, branch: &str, at: &str) -> R<bool> {
        let Ok(at) = at.parse::<i64>() else {
            return Ok(false);
        };
        let now = sys::now();
        // the age rule before the listing, as the bash asked them
        if self.max_age.is_none_or(|m| at > now || now - at >= m) {
            return Ok(false);
        }
        if !self.feed.contains_key(common) {
            let f = self.forge_feed(d)?;
            self.feed.insert(common.to_string(), f);
        }
        Ok(match &self.feed[common] {
            Some(f) => cache::feed_quiet(f, branch, at, now, self.max_age),
            None => false,
        })
    }

    fn cache_keep(&mut self, d: &str, solo: bool, row: &Row) {
        if !row.key || !is_state(&row.state) {
            return;
        }
        let solo = if solo { "true" } else { "false" };
        self.cache_new.push((
            d.to_string(),
            [
                solo,
                &row.branch,
                &row.head,
                &row.defsha,
                &row.state,
                &row.at,
                &row.anc,
                &row.merged,
                &row.n,
                &row.last,
            ]
            .map(|s| s.to_string()),
        ));
    }

    fn cache_status(d: &str, row: &mut Row) -> bool {
        if row.status.is_none() {
            let s = git(d, &["status", "--porcelain", "--untracked-files=all"]);
            row.status = Some(s.ok.then_some(s.out));
        }
        matches!(row.status, Some(Some(_)))
    }

    /// `_gc_landed_clean` on a row with key facts, filling those it reads.
    fn cache_landed_clean(&mut self, d: &str, state: &str, row: &mut Row) -> R<bool> {
        if !Self::cache_status(d, row)
            || row
                .status
                .as_ref()
                .is_some_and(|s| s.as_ref().is_some_and(|s| !s.is_empty()))
        {
            return Ok(false);
        }
        if row.anc.is_empty() {
            match git_status(d, &["merge-base", "--is-ancestor", "HEAD", &row.def]) {
                Some(0) => row.anc = "1".into(),
                Some(1) => row.anc = "0".into(),
                _ => {}
            }
        }
        if row.anc == "1" {
            return Ok(true);
        }
        if state != "MERGED" {
            return Ok(false);
        }
        if row.merged.is_empty() {
            let pr = self.gc_gh(d, &["pr", "view", "--json", "state,headRefOid"])?;
            if !pr.ok() {
                return Ok(false);
            }
            match merged_head(&pr.out, &row.head) {
                Some(true) => row.merged = "1".into(),
                Some(false) => row.merged = "0".into(),
                None => return Ok(false),
            }
        }
        Ok(row.merged == "1")
    }

    /// `_gc_flag_unlanded` on a row with key facts.
    fn cache_flag_unlanded(d: &str, row: &mut Row) {
        if !is_digits(&row.n) {
            let r = git(d, &["rev-list", "--count", &format!("{}..HEAD", row.def)]);
            row.n = if r.ok { r.out } else { "?".into() };
        }
        if !is_digits(&row.last) {
            let r = git(d, &["log", "-1", "--format=%ct"]);
            row.last = if r.ok { r.out } else { "?".into() };
        }
        if !matches!(row.status, Some(Some(_))) {
            row.status = None;
            Self::cache_status(d, row);
        }
        let Some(Some(status)) = row.status.clone() else {
            Self::unknown(d, row);
            return;
        };
        if row.n == "?" || row.last == "?" {
            Self::unknown(d, row);
            return;
        }
        unlanded_warn(d, &row.n, &row.last, &status);
    }

    fn unknown(d: &str, row: &mut Row) {
        if row.n == "?" {
            row.n.clear();
        }
        if row.last == "?" {
            row.last.clear();
        }
        warn(&format!("UNKNOWN: cannot inspect {d} - kept"));
    }

    /// One candidate: kept with its reason, or removed.
    fn row(&mut self, c: &Cand) -> R<()> {
        let d = c.dir.as_str();
        // Before any other rule, whatever the tree holds and whichever pass
        // found it: the owner's, follow-main's, and what something else claims.
        if self.is_owner(d) {
            self.keep("owner", d);
            return Ok(());
        }
        if d.rsplit('/')
            .next()
            .is_some_and(|b| b.len() > 6 && b.starts_with("local-"))
        {
            self.keep("follow-main owned", d);
            return Ok(());
        }
        if self.contains_other(d) || (c.repo && self.occupied(d)) {
            self.keep("claimed", d);
            return Ok(());
        }
        if readlink_f(d).as_deref() != Some(d) {
            self.keep("symlink", d);
            return Ok(());
        }
        if c.ws.is_empty() && self.has_process(d)? {
            self.keep("live", d);
            return Ok(());
        }
        // No force removal: Git/herdr must still refuse newly dirty work. Only
        // linked Git worktrees qualify, never an ordinary repository.
        let gitdir = git(d, &["rev-parse", "--absolute-git-dir"]);
        let common = gitdir
            .ok
            .then(|| {
                git(
                    d,
                    &["rev-parse", "--path-format=absolute", "--git-common-dir"],
                )
            })
            .filter(|c| c.ok && c.out != gitdir.out);
        let Some(common) = common.map(|c| c.out) else {
            self.keep("unlanded", d);
            return Ok(());
        };
        // A lock is someone's claim, whatever would do the removing.
        if Path::new(&gitdir.out).join("locked").exists() {
            self.keep("claimed", d);
            return Ok(());
        }
        if git_status(d, &["symbolic-ref", "--quiet", "HEAD"]) != Some(0) {
            self.keep("detached", d);
            return Ok(());
        }
        // The PR state and what follows from it: from the keep cache while
        // every input it was read from is unchanged, else asked afresh.
        let mut row = self.cache_row(d, &common, c.solo)?;
        let mut state = if row.hit {
            row.state.clone()
        } else {
            row.at = sys::now().to_string();
            let s = self.pr_state(d, c.solo)?;
            row.state = s.clone();
            s
        };
        if !matches!(state.as_str(), "MERGED" | "CLOSED" | "NONE") {
            self.cache_keep(d, c.solo, &row);
            self.keep("open-pr", d);
            return Ok(());
        }
        if c.solo && state == "NONE" {
            self.cache_keep(d, c.solo, &row);
            self.keep("no-pr", d);
            return Ok(());
        }
        if !row.key {
            if !self.landed_clean(d, &state)? {
                self.flag_unlanded(d)?;
                self.keep("unlanded", d);
                return Ok(());
            }
        } else if !self.cache_landed_clean(d, &state, &mut row)? {
            Self::cache_flag_unlanded(d, &mut row);
            self.cache_keep(d, c.solo, &row);
            self.keep("unlanded", d);
            return Ok(());
        } else if row.hit {
            // NEVER A REMOVAL ON THE CACHE'S WORD: everything it supplied is
            // read again before the removal checks below.
            state = self.pr_state(d, c.solo)?;
            if !matches!(state.as_str(), "MERGED" | "CLOSED" | "NONE") {
                self.keep("open-pr", d);
                return Ok(());
            }
            if c.solo && state == "NONE" {
                self.keep("no-pr", d);
                return Ok(());
            }
            if !self.landed_clean(d, &state)? {
                self.flag_unlanded(d)?;
                self.keep("unlanded", d);
                return Ok(());
            }
        }
        // Re-read the exact managed workspace; an orphan must have NO live
        // agent at its path. Unknown/blocked/working never age out of either veto.
        if !c.ws.is_empty() {
            let p = herdr(&["pane", "list", "--workspace", &c.ws]);
            if !(p.ok && panes_settled(&p.out) && first_pane_cwd(&p.out) == d) {
                self.keep("busy", d);
                return Ok(());
            }
        }
        let a = self.b.call_quiet(&["cel_agent_list"])?;
        self.agents = a.out.clone();
        if !a.ok() || !self.removable(&a.out, d)? {
            self.keep("unidentified", d);
            return Ok(());
        }
        if c.ws.is_empty() && self.has_process_live(d)? {
            self.keep("live", d);
            return Ok(());
        }
        if self.o.dry {
            let who = if c.ws.is_empty() {
                "orphan"
            } else {
                c.ws.as_str()
            };
            ok(&format!(
                "would remove {who} ({d}, PR {state}, settled and landed clean)"
            ));
        } else if !c.ws.is_empty() {
            let removed = Command::new("herdr")
                .args(["worktree", "remove", "--workspace", &c.ws])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .status()
                .is_ok_and(|s| s.success());
            if !removed {
                warn(&format!("{}: worktree remove refused", c.ws));
                self.keep("refused", d);
                return Ok(());
            }
            ok(&format!("removed {} ({d})", c.ws));
        } else {
            let removed = Command::new("git")
                .arg(format!("--git-dir={common}"))
                .args(["worktree", "remove", d])
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success());
            if !removed {
                warn(&format!("{d}: worktree remove refused"));
                self.keep("refused", d);
                return Ok(());
            }
            ok(&format!("removed orphan {d}"));
        }
        self.removed += 1;
        self.outcome.insert(d.to_string(), "removed".into());
        Ok(())
    }

    // ── stale records, the per-repo report, doctor's file ──────────────────

    /// Stale records go with `git worktree prune --expire`, which re-checks
    /// each itself and clears every due record of a clone at once - so what
    /// is due is asked of git right before, and a due record that must stay
    /// keeps them all. A record counts as pruned once git no longer lists it.
    fn repo_prune(&mut self) -> u64 {
        let mut pruned = 0;
        for i in 0..self.repos.len() {
            let mut stale = Vec::new();
            let wts = self.repos[i].wts.clone();
            for (kind, p, _) in &wts {
                if kind != "stale" {
                    continue;
                }
                if self.is_owner(p) {
                    self.keep("owner", p);
                } else if !parent_is_dir(p) {
                    self.keep("parent-missing", p);
                } else {
                    stale.push(p.clone());
                }
            }
            if stale.is_empty() {
                continue;
            }
            let common = self.repos[i].common.clone();
            let due = prune_due(&common);
            if due.as_ref().is_none_or(|d| self.prune_held(d)) {
                warn(&format!(
                    "{}: {} stale worktree record(s) kept - prune would also clear an owner's record or one whose parent directory is missing (or git cannot say)",
                    self.repos[i].label,
                    stale.len()
                ));
                for p in &stale {
                    self.keep("stale", p);
                }
                continue;
            }
            let due: HashSet<String> = due.unwrap_or_default().into_iter().collect();
            if self.o.dry {
                for p in &stale {
                    if due.contains(p) {
                        out(&format!("  would prune stale entry {p}\n"));
                        self.outcome.insert(p.clone(), "pruned".into());
                        pruned += 1;
                    } else {
                        self.keep("stale", p); // younger than the grace
                    }
                }
                continue;
            }
            if !due.is_empty() {
                let okp = Command::new("git")
                    .arg(format!("--git-dir={common}"))
                    .args(["worktree", "prune", "--expire", PRUNE_GRACE])
                    .stdin(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                    .is_ok_and(|s| s.success());
                if !okp {
                    warn(&format!(
                        "{}: git worktree prune failed",
                        self.repos[i].label
                    ));
                }
            }
            let listed: HashSet<String> = match repo_list(&common) {
                Some(recs) => recs.into_iter().map(|(p, _, _)| p).collect(),
                None => stale.iter().cloned().collect(), // cannot tell: none counted
            };
            for p in &stale {
                if listed.contains(p) {
                    self.keep("stale", p);
                } else {
                    self.outcome.insert(p.clone(), "pruned".into());
                    pruned += 1;
                    ok(&format!("pruned stale worktree record {p}"));
                }
            }
        }
        pruned
    }

    /// A due record that is an owner's, lost its parent, or is unnamed.
    fn prune_held(&mut self, due: &[String]) -> bool {
        due.iter()
            .filter(|p| !p.is_empty())
            .any(|p| p.starts_with('?') || self.is_owner(p) || !parent_is_dir(p))
    }

    /// One line per repo with any worktree besides its clone: how many, what
    /// went and why the rest stayed - and the same, as JSON, for cel doctor.
    fn repo_report(&mut self) -> Value {
        let mut objs = Vec::new();
        let mut none = 0;
        for repo in &self.repos {
            let mut n: HashMap<String, u64> = HashMap::new();
            let mut total = 0u64;
            for (kind, _, key) in &repo.wts {
                if kind.is_empty() {
                    continue;
                }
                total += 1;
                let o = if kind == "review" {
                    "review".to_string()
                } else {
                    self.outcome
                        .get(key)
                        .cloned()
                        .unwrap_or_else(|| "unknown".into())
                };
                *n.entry(o).or_insert(0) += 1;
            }
            if total == 0 {
                none += 1;
                continue;
            }
            let kept: Vec<Value> = REASONS
                .iter()
                .chain(["unknown"].iter())
                .filter_map(|r| {
                    let c = n.get(*r).copied().unwrap_or(0);
                    (c > 0).then(|| {
                        Value::obj([("r", Value::str(*r)), ("n", Value::Num(c.to_string()))])
                    })
                })
                .collect();
            let num = |k: &str| Value::Num(n.get(k).copied().unwrap_or(0).to_string());
            let obj = Value::obj([
                ("label", Value::str(repo.label.clone())),
                ("clone", Value::str(repo.clone.clone())),
                ("total", Value::Num(total.to_string())),
                ("removed", num("removed")),
                ("pruned", num("pruned")),
                ("review", num("review")),
                ("kept", Value::Arr(kept)),
                ("dry", Value::Bool(self.o.dry)),
            ]);
            out(&format!("gc: {}\n", repo_render(&obj)));
            objs.push(obj);
        }
        if none > 0 {
            out(&format!(
                "gc: {none} more registered repo(s) with no worktree besides the clone\n"
            ));
        }
        Value::Arr(objs)
    }

    /// WORKTREES WHOSE GIT ENTRY IS LOST (`worktree_entries_lost`,
    /// lib/workspace.sh): a folder in a place cel keeps worktrees whose
    /// `.git` names a record git no longer has. Its files are all there, and
    /// nothing here touches them. A sweep names each one, with the command
    /// that re-attaches it in place, the first time it finds it, and after
    /// that only counts it (`gc-lost-entries.json`, CEL_GC_LOST_STATE, keeps
    /// which it has named); `cel doctor` names them all whenever it runs. A
    /// folder whose entry is back is forgotten, so a later loss is named
    /// afresh. A dry run names every one and writes nothing. The count.
    fn lost_entries(&mut self) -> R<u64> {
        let r = self.b.call_quiet(&["worktree_entries_lost"])?;
        if !r.ok() {
            warn("cannot look for worktrees whose git entry is lost - none named this sweep");
            return Ok(0);
        }
        let file = self.env_path("CEL_GC_LOST_STATE", "gc-lost-entries.json");
        let named: HashSet<String> = match std::fs::read_to_string(&file)
            .ok()
            .and_then(|t| json::parse(&t).ok())
        {
            Some(Value::Arr(a)) => a
                .into_iter()
                .filter_map(|v| match v {
                    Value::Str(s) => Some(s),
                    _ => None,
                })
                .collect(),
            _ => HashSet::new(),
        };
        let mut lost = Vec::new();
        for l in lines(&r.out) {
            let Some((d, say)) = l.split_once('\t') else {
                continue;
            };
            if self.o.dry || !named.contains(d) {
                warn(say);
            }
            lost.push(d.to_string());
        }
        if !self.o.dry && lost.iter().cloned().collect::<HashSet<_>>() != named {
            let list = Value::Arr(lost.iter().map(|d| Value::str(d.clone())).collect());
            state::write(&file, &(list.pretty() + "\n"));
        }
        Ok(lost.len() as u64)
    }

    /// cel doctor reports the LAST sweep's blindness rather than running its
    /// own: a doctor that swept would take the registry lock every time.
    fn kept_save(&self, repos: Value) {
        let f = self.env_path("CEL_GC_KEPT_STATE", "gc-kept.json");
        let mut pairs: Vec<(String, Value)> = REASONS
            .iter()
            .map(|r| {
                (
                    r.to_string(),
                    Value::Num(self.counts.get(r).copied().unwrap_or(0).to_string()),
                )
            })
            .collect();
        pairs.push(("repos".into(), repos));
        pairs.push(("at".into(), Value::Num(sys::now().to_string())));
        pairs.push(("dry".into(), Value::Bool(self.o.dry)));
        let Some(dir) = f.parent() else { return };
        if std::fs::create_dir_all(dir).is_err() {
            return;
        }
        let tmp = dir.join(format!(".gc-kept.tmp.{}", std::process::id()));
        if std::fs::write(&tmp, Value::Obj(pairs).pretty() + "\n").is_err()
            || std::fs::rename(&tmp, &f).is_err()
        {
            let _ = std::fs::remove_file(&tmp);
        }
    }
}

fn workspace_ids(roster: &str) -> Option<Vec<String>> {
    let v = json::parse(roster).ok()?;
    let Some(Value::Arr(ws)) = path(&v, &["result", "workspaces"]) else {
        return None;
    };
    ws.iter()
        .map(|w| match w.get("workspace_id") {
            Some(Value::Str(s)) if !s.is_empty() => Some(s.clone()),
            _ => None,
        })
        .collect::<Option<Vec<_>>>()
        // ids are read as lines: an id holding a newline is two
        .map(|ids| {
            ids.join("\n")
                .split('\n')
                .filter(|l| !l.is_empty())
                .map(str::to_string)
                .collect()
        })
}

fn agents_valid(text: &str) -> bool {
    let Ok(v) = json::parse(text) else {
        return false;
    };
    match path(&v, &["result", "agents"]) {
        Some(Value::Arr(a)) => a.iter().all(|x| {
            is_str(x.get("cwd"), false)
                && is_str(x.get("pane_id"), false)
                && is_str(x.get("agent_status"), false)
        }),
        _ => false,
    }
}

fn parent_is_dir(p: &str) -> bool {
    let parent = match p.rfind('/') {
        Some(0) => "/",
        Some(i) => &p[..i],
        None => ".",
    };
    Path::new(parent).is_dir()
}

/// The 2-day UNLANDED warning, judged against the clock every sweep.
fn unlanded_warn(d: &str, n: &str, last: &str, status: &str) {
    if !is_digits(n) || !is_digits(last) {
        return;
    }
    let (Ok(n), Ok(last)) = (n.parse::<u64>(), last.parse::<i64>()) else {
        return;
    };
    if n == 0 && status.is_empty() {
        return;
    }
    if sys::now() - last < 172800 {
        return;
    }
    warn(&format!(
        "UNLANDED: {d} holds {n} commit(s) or uncommitted changes, last commit 2d+ ago - keep or explicitly discard it"
    ));
}

/// Every LINKED worktree git records for a clone (the first record is the
/// main working tree) as (path, locked, stale); None when git cannot say.
fn repo_list(common: &str) -> Option<Vec<(String, bool, bool)>> {
    let o = Command::new("git")
        .arg(format!("--git-dir={common}"))
        .args(["worktree", "list", "--porcelain", "-z"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !o.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&o.stdout);
    let mut fields: Vec<&str> = text.split('\0').collect();
    if fields.last() == Some(&"") {
        fields.pop();
    }
    fields.push("");
    let (mut path, mut locked, mut stale, mut n) = (String::new(), false, false, 0);
    let mut recs = Vec::new();
    for x in fields {
        if let Some(p) = x.strip_prefix("worktree ") {
            (path, locked, stale) = (p.to_string(), false, false);
        } else if x == "locked" || x.starts_with("locked ") {
            locked = true;
        } else if x == "prunable" || x.starts_with("prunable ") {
            stale = true;
        } else if x.is_empty() {
            if path.is_empty() {
                continue;
            }
            n += 1;
            if n != 1 {
                recs.push((path.clone(), locked, stale));
            }
            path.clear();
        }
    }
    Some(recs)
}

/// What `git worktree prune --expire` would clear, by recorded path; a record
/// whose path git does not say is "?<id>". None when git fails.
fn prune_due(common: &str) -> Option<Vec<String>> {
    let o = Command::new("git")
        .arg(format!("--git-dir={common}"))
        .args(["worktree", "prune", "-n", "-v", "--expire", PRUNE_GRACE])
        .stdin(Stdio::null())
        .output()
        .ok()?;
    if !o.status.success() {
        return None;
    }
    let mut text = String::from_utf8_lossy(&o.stdout).into_owned();
    text.push_str(&String::from_utf8_lossy(&o.stderr));
    let mut due = Vec::new();
    for line in text.lines() {
        let Some(rest) = line.strip_prefix("Removing worktrees/") else {
            continue;
        };
        let id = rest.split(": ").next().unwrap_or(rest);
        match std::fs::read_to_string(format!("{common}/worktrees/{id}/gitdir")) {
            Ok(g) if !g.trim_end_matches('\n').is_empty() => {
                let g = g.trim_end_matches('\n');
                due.push(g.strip_suffix("/.git").unwrap_or(g).to_string());
            }
            _ => due.push(format!("?{id}")),
        }
    }
    Some(due)
}

/// `${XDG_STATE_HOME:-$HOME/.local/state}/cel`.
pub(crate) fn state_dir() -> PathBuf {
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    env("XDG_STATE_HOME")
        .map(|x| PathBuf::from(x).join("cel"))
        .unwrap_or_else(|| PathBuf::from(env("HOME").unwrap_or_default()).join(".local/state/cel"))
}

/// A gc state file: `var` when it is set, else `<state_dir>/<file>`.
pub(crate) fn state_path(var: &str, file: &str) -> PathBuf {
    match std::env::var(var) {
        Ok(p) if !p.is_empty() => PathBuf::from(p),
        _ => state_dir().join(file),
    }
}

/// Where the reviewer pass writes what its last sweep stopped, one line
/// (CEL_GC_IDLE_STOP_LAST, else `$XDG_STATE_HOME/cel/gc-idle-stop-last.txt`):
/// the steward's memory pressure warning names it.
pub fn idle_stop_last() -> PathBuf {
    state_path("CEL_GC_IDLE_STOP_LAST", "gc-idle-stop-last.txt")
}

/// The summary's " (n reason, ...)", reasons in check order, zeros omitted.
pub fn kept_line(counts: &HashMap<&'static str, u64>) -> String {
    let parts: Vec<String> = REASONS
        .iter()
        .filter_map(|r| {
            counts
                .get(r)
                .filter(|n| **n > 0)
                .map(|n| format!("{n} {r}"))
        })
        .collect();
    if parts.is_empty() {
        String::new()
    } else {
        format!(" ({})", parts.join(", "))
    }
}

/// `_gc_repo_render`: one repo's line.
pub fn repo_render(o: &Value) -> String {
    let num = |k: &str| o.get(k).map(Value::interp).unwrap_or_else(|| "null".into());
    let dry = o.get("dry").is_some_and(Value::truthy);
    let w = if dry { "would be " } else { "" };
    let total = num("total");
    let mut s = format!(
        "{} ({}): {} worktree{}, {} {w}removed",
        o.get("label").map(Value::interp).unwrap_or_default(),
        o.get("clone").map(Value::interp).unwrap_or_default(),
        total,
        if total == "1" { "" } else { "s" },
        num("removed"),
    );
    let pruned = num("pruned");
    if pruned.parse::<u64>().unwrap_or(0) > 0 {
        s += &format!(
            ", {pruned} stale entr{} {w}pruned",
            if pruned == "1" { "y" } else { "ies" }
        );
    }
    let review = num("review");
    if review.parse::<u64>().unwrap_or(0) > 0 {
        s += &format!(", {review} left to the review-checkout pass");
    }
    if let Some(Value::Arr(k)) = o.get("kept") {
        if !k.is_empty() {
            let parts: Vec<String> = k
                .iter()
                .map(|x| {
                    format!(
                        "{} {}",
                        x.get("n")
                            .map(Value::interp)
                            .unwrap_or_else(|| "null".into()),
                        x.get("r")
                            .map(Value::interp)
                            .unwrap_or_else(|| "null".into())
                    )
                })
                .collect();
            s += &format!("; kept {}", parts.join(", "));
        }
    }
    s
}

#[cfg(test)]
mod tests;
