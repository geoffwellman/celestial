//! AN AGENT SANDBOX'S LIFECYCLE (docs/sandboxes.md "Idle, expiry and
//! resume"). Resuming a stopped sandbox is cheap, so an agent sandbox stops
//! soon after it goes idle and starts again when it is wanted:
//!
//! * IDLE STOP: the reaper stops it after `sandbox.idle_stop_min` (5) when
//!   all of these hold: its runtime is idle at its prompt (the turn state
//!   its hooks report, idle or error - an error turn is at its prompt too,
//!   but a lost-link turn whose wake is still owed (`lost_link_owed`) is
//!   not, for up to LOST_LINK_HOLD after it ended - with a heartbeat from
//!   its inbox wake no older than HEARTBEAT_STALE); nothing went through it
//!   for that long (no model request, mail, attach or exec: `last_active_at`,
//!   which an untouched standing window does not move, but keys typed in it
//!   do); no `cel sandbox attach` and no
//!   `cel sandbox exec` runs on this host (each holds the sandbox while it
//!   runs, by pid and process start time, so one that crashed holds nothing),
//!   except a lane's standing Rex window, which holds as `window` and is not
//!   use. No heartbeat, or a stale one, is never idle.
//! * IN USE, its life and its token's are extended by EXTEND_BY whenever
//!   less than EXTEND_WHEN_LEFT is left - on positive evidence only (a
//!   hold, a request within the idle time, a turn running with a fresh
//!   heartbeat) - but never past its MAXIMUM LIFETIME
//!   (`sandbox.max_lifetime_days`, 7). Past that it is stopped (saved
//!   first), kept and never destroyed by the reaper; root is told once. The
//!   monthly ceiling still refuses an extension; caps stay hard. The
//!   provider's own end of life follows it, 10 minutes past (reaper.rs), so it
//!   never destroys one before this host does.
//! * SAVED BEFORE IT STOPS OR GOES: for every git checkout under /cel, every
//!   ref with commits not on its remote (branches, tags, the stash), a
//!   detached HEAD's commits on no ref, and the uncommitted and untracked
//!   work as one snapshot commit (made with a temporary index: the agent's
//!   branch, index and refs are untouched; at most WIP_FILES_MAX files) are
//!   fetched, as one git bundle per checkout, into the host checkout it came
//!   from (`create --host-repo`) under `refs/cel-sandbox/<id>/` (another
//!   checkout's one level deeper): `<branch>`, `tags/<tag>`, `stash`,
//!   `HEAD-<sha>`, `wip-<ts>`. Nothing is pushed anywhere. With no host
//!   checkout the bundles are kept under the sandbox state folder.
//! * KEPT, NOT DESTROYED: at its end of life (or a destroy) a sandbox whose
//!   work is not all saved is stopped instead, and root told once; only the
//!   owner's `destroy --discard` goes on. A failed save never blocks a stop.
//!   An idle stop is decided again after its save, which takes a while.
//! * RESUMED by mail to the agent (the lifecycle unit's `wake_on_mail`) or
//!   by `cel sandbox attach`; the runtime starts again from the launch in
//!   the sandbox, continuing its conversation, and the time to agent-ready
//!   is recorded.

use std::collections::HashMap;
use std::future::Future;
use std::time::{Duration, Instant, SystemTime};

use crate::provider::{Any, Info};
use crate::receipt::{self, Hold, Receipt, Resume, Saved, SessionNote, State};
use crate::{bail, boxconfig, paths, relay, util, Error, Result};

/// The idle time when `sandbox.idle_stop_min` is not set (seconds).
const IDLE_DEFAULT: u64 = 5 * 60;
/// A heartbeat (the wake's report, and the relay that brings it) older than
/// this is none (seconds).
pub const HEARTBEAT_STALE: u64 = 180;
/// Extended when less than this is left (seconds)...
pub const EXTEND_WHEN_LEFT: u64 = 30 * 60;
/// ...by this much.
pub const EXTEND_BY: u64 = 60 * 60;
/// A mail wake that failed is tried again after this, doubled for each
/// failure in a row up to WAKE_RETRY_MAX (`CEL_SANDBOX_WAKE_RETRY_SECS` sets
/// it for tests); at WAKE_TELL failures in a row root is told, once.
const WAKE_RETRY: u64 = 60;
const WAKE_RETRY_MAX: u64 = 3600;
const WAKE_TELL: u32 = 3;
/// How long a resume that finds another under way waits for it.
const RESUME_JOIN: Duration = Duration::from_secs(300);
/// The largest bundle a save brings back.
const BUNDLE_MAX: u64 = 1 << 30;
/// The longest an agent sandbox lives when `sandbox.max_lifetime_days` is
/// not set (seconds).
const MAX_LIFE_DEFAULT: u64 = 7 * 86400;
/// The most changed or untracked files the uncommitted-work snapshot takes
/// from one checkout; more is not saved (and keeps the sandbox).
/// `CEL_SANDBOX_WIP_FILES_MAX` sets it for tests.
const WIP_FILES_MAX: u64 = 20_000;

pub fn is_agent(r: &Receipt) -> bool {
    r.purpose == "agent" && r.agent.is_some()
}

/// `sandbox.idle_stop_min` in seconds: 5 minutes when unset, 0 never. A
/// value that is not a number is said and the default used.
pub fn idle_stop_secs() -> u64 {
    match boxconfig::get("sandbox", "idle_stop_min") {
        Ok(None) => IDLE_DEFAULT,
        Ok(Some(v)) => match v.trim().parse::<u64>() {
            Ok(m) => m.saturating_mul(60),
            Err(_) => {
                eprintln!("cel sandbox: sandbox.idle_stop_min {v:?} is not a whole number of minutes: using 5");
                IDLE_DEFAULT
            }
        },
        Err(e) => {
            eprintln!("cel sandbox: {e}: no idle stop this pass");
            0
        }
    }
}

pub fn now_ms() -> u64 {
    if let Some(s) = util::clock_override() {
        return s.saturating_mul(1000);
    }
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

// ── Holds: attach and exec, by pid and process start ─────────────────────

/// Field 22 of /proc/<pid>/stat: when the process started (clock ticks
/// since boot), so a pid used again is not the same process.
fn proc_start(pid: u32) -> Option<u64> {
    let s = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let rest = s.get(s.rfind(')')? + 2..)?;
    rest.split_whitespace().nth(19)?.parse().ok()
}

/// Is the process that took this hold still running?
pub fn alive(h: &Hold) -> bool {
    h.start != 0 && proc_start(h.pid) == Some(h.start)
}

/// The hold a lane's standing Rex window takes (`cel sandbox attach --window`):
/// the receipt shows the window open, but it is not use - the idle stop goes on
/// under it, and it extends nothing.
pub const WINDOW_HOLD: &str = "window";

/// The sandbox held by this process while the guard lives.
pub struct HoldGuard {
    id: String,
    hold: Hold,
}

pub fn hold(id: &str, kind: &str) -> Result<HoldGuard> {
    hold_by(id, kind, "", "")
}

/// The hold of a `cel box offload` run by `owner` in `workspace`: while it
/// lives, the charges made to the sandbox are the run's (reaper::payer).
pub fn run_hold(id: &str, owner: &str, workspace: &str) -> Result<HoldGuard> {
    hold_by(id, crate::offload::PURPOSE, owner, workspace)
}

fn hold_by(id: &str, kind: &str, owner: &str, workspace: &str) -> Result<HoldGuard> {
    let pid = std::process::id();
    let h = Hold {
        kind: kind.into(),
        pid,
        start: proc_start(pid).unwrap_or(0),
        since: util::now(),
        owner: owner.into(),
        workspace: workspace.into(),
    };
    receipt::update(id, |x| {
        x.life.holds.retain(alive);
        x.life.holds.push(h.clone());
        Ok(())
    })?;
    Ok(HoldGuard {
        id: id.into(),
        hold: h,
    })
}

impl Drop for HoldGuard {
    fn drop(&mut self) {
        let h = &self.hold;
        let _ = receipt::update(&self.id, |x| {
            // Its own by the process that took it and when: a rewrite that lost
            // the owner or workspace (an older build's) is still this hold.
            x.life.holds.retain(|o| {
                !(o.pid == h.pid && o.start == h.start && o.kind == h.kind && o.since == h.since)
            });
            Ok(())
        });
    }
}

// ── Idle, in use, extended ───────────────────────────────────────────────

/// What the lifecycle makes of an agent sandbox at `now`: idle (it may be
/// stopped), in use (its life may be extended), and why it is not idle.
#[derive(Debug, PartialEq)]
pub struct Use {
    pub idle: bool,
    pub in_use: bool,
    pub why: String,
}

/// `idle_secs` 0 means never idle; `alive` says whether a hold's process
/// still runs.
pub fn judge_use(r: &Receipt, now: u64, idle_secs: u64, alive: impl Fn(&Hold) -> bool) -> Use {
    let window = if idle_secs > 0 {
        idle_secs
    } else {
        IDLE_DEFAULT
    };
    // A standing window is shown, never counted: the idle stop goes on under it.
    let held = r
        .life
        .holds
        .iter()
        .find(|h| h.kind != WINDOW_HOLD && alive(h))
        .map(|h| h.kind.clone());
    let quiet = now.saturating_sub(r.last_active_at);
    let heartbeat = r.wake.as_ref().is_some_and(|w| {
        matches!(w.state.as_str(), "watching" | "deaf")
            && now.saturating_sub(w.seen_at) <= HEARTBEAT_STALE
    }) && r.relayed_at > 0
        && now.saturating_sub(r.relayed_at) <= HEARTBEAT_STALE;
    let status = r.session.as_ref().map(|s| s.agent_status.as_str());
    let turn = heartbeat && matches!(status, Some("working" | "blocked"));
    let owed = lost_link_owed(r, now);
    let in_use = held.is_some() || quiet < window || turn || owed;
    let why = if idle_secs == 0 {
        "the idle stop is off (sandbox.idle_stop_min 0)".to_string()
    } else if let Some(k) = held {
        format!("a cel sandbox {k} runs")
    } else if quiet < idle_secs {
        format!("used {} s ago", quiet)
    } else if !heartbeat {
        "no current heartbeat from its runtime".to_string()
    } else if owed {
        "a lost model link's turn is owed its wake".to_string()
    } else if !matches!(status, Some("idle" | "error")) {
        format!(
            "its runtime is {}",
            status.unwrap_or("not reporting its turn")
        )
    } else {
        String::new()
    };
    Use {
        idle: why.is_empty(),
        in_use,
        why,
    }
}

/// `sandbox.max_lifetime_days` in seconds: 7 days when unset; a value that
/// is not a whole number of days above 0 is said and the default used.
pub fn max_lifetime_secs() -> u64 {
    match boxconfig::get("sandbox", "max_lifetime_days") {
        Ok(None) => MAX_LIFE_DEFAULT,
        Ok(Some(v)) => match v.trim().parse::<u64>() {
            Ok(d) if d > 0 => d.saturating_mul(86400),
            _ => {
                eprintln!("cel sandbox: sandbox.max_lifetime_days {v:?} is not a whole number of days above 0: using 7");
                MAX_LIFE_DEFAULT
            }
        },
        Err(e) => {
            eprintln!("cel sandbox: {e}: the maximum lifetime is 7 days");
            MAX_LIFE_DEFAULT
        }
    }
}

/// When its maximum lifetime ends (unix seconds).
pub fn life_end(r: &Receipt) -> u64 {
    r.created_at.saturating_add(max_lifetime_secs())
}

/// The sandbox's and its token's new ends when either has less than
/// EXTEND_WHEN_LEFT left, never past `max_end`, or None. Saturating: a
/// receipt's numbers are never trusted to be small.
pub fn extension(r: &Receipt, now: u64, max_end: u64) -> Option<(u64, u64)> {
    let near = |end: u64| end.saturating_sub(now) < EXTEND_WHEN_LEFT;
    let longer = |end: u64| end.max(now).saturating_add(EXTEND_BY).min(max_end).max(end);
    let e = r.expires_at;
    let t = r.caps.token_expires_at;
    let token = r.token_sha256.is_some() && t > 0;
    let (ne, nt) = (
        if near(e) { longer(e) } else { e },
        if token && near(t) { longer(t) } else { t },
    );
    (ne != e || nt != t).then_some((ne, nt))
}

/// For the reaper: a running agent sandbox in use, near its end, given
/// another EXTEND_BY (its token too), never past its maximum lifetime, and
/// not when the monthly ceiling refuses.
pub fn extend(p: &Any, r: &Receipt, now: u64) -> Result<Option<Receipt>> {
    if !judge_use(r, now, idle_stop_secs(), alive).in_use {
        return Ok(None);
    }
    let Some((e, t)) = extension(r, now, life_end(r)) else {
        return Ok(None);
    };
    if let Err(e) = crate::spend::admit(p, "extending its life") {
        eprintln!("cel sandbox: {}: not extended: {e}", r.id);
        return Ok(None);
    }
    let x = receipt::update(&r.id, |x| {
        x.expires_at = x.expires_at.max(e);
        x.caps.token_expires_at = x.caps.token_expires_at.max(t);
        x.life.extended = x.life.extended.saturating_add(1);
        Ok(())
    })?;
    eprintln!(
        "cel sandbox: {} is in use: its life now ends at {}, its token's at {}",
        r.id, x.expires_at, x.caps.token_expires_at
    );
    Ok(Some(x))
}

// ── Save: the agent's work into the host checkout ───────────────────────

/// For every git checkout under /cel (not Celestial's own folders), one
/// line per thing to look at, `<kind> <tab> checkout <tab> name <tab> sha
/// <tab> n`:
/// * `R`: a ref (not a remote-tracking one), with how many of its commits
///   its remotes lack;
/// * `H`: a detached HEAD, with how many of its commits no remote, branch
///   or tag holds;
/// * `D`: how many files are changed or untracked (`n`; ignored ones aside).
///
/// n -1: not counted.
const INVENTORY: &str = r#"find . -maxdepth 4 \( -path ./state -o -path ./bin -o -path ./inbox -o -path ./outbox -o -path ./out -o -path ./in \) -prune -o -name .git -print 2>/dev/null | sort | while IFS= read -r g; do
  d="${g%/.git}"; d="${d#./}"
  { [ -n "$d" ] && [ "$d" != . ]; } || continue
  git -C "$d" for-each-ref --format='%(refname)' | while IFS= read -r ref; do
    case "$ref" in refs/remotes/*|refs/cel-save/*) continue ;; esac
    s="$(git -C "$d" rev-parse "$ref")" || continue
    n="$(git -C "$d" rev-list --count "$ref" --not --remotes 2>/dev/null)" || n=-1
    printf 'R\t%s\t%s\t%s\t%s\n' "$d" "$ref" "$s" "$n"
  done
  if ! git -C "$d" symbolic-ref -q HEAD >/dev/null && s="$(git -C "$d" rev-parse -q --verify HEAD)"; then
    n="$(git -C "$d" rev-list --count HEAD --not --remotes --branches --tags 2>/dev/null)" || n=-1
    printf 'H\t%s\tHEAD\t%s\t%s\n' "$d" "$s" "$n"
  fi
  n="$(git -C "$d" status --porcelain --untracked-files=all 2>/dev/null | wc -l)" || n=-1
  printf 'D\t%s\t-\t-\t%s\n' "$d" "$n"
done"#;

/// The uncommitted and untracked work of the checkout `$1` as one commit,
/// made with a copy of its index (the agent's own index, branch and HEAD
/// are untouched), with fixed dates so the same work is the same commit;
/// held by the ref `$2` (one of this save's own: `refs/cel-save/wip-<nonce>`, so a second
/// save never overwrites or deletes the one a running save has) until it is bundled.
/// Prints the commit.
const SNAPSHOT: &str = r#"cd "$1" || exit 3
idx="$(mktemp)" || exit 3
trap 'rm -f "$idx"' EXIT
gi="$(git rev-parse --git-path index)" || exit 3
if [ -f "$gi" ]; then cp "$gi" "$idx" || exit 3; else rm -f "$idx"; fi
export GIT_INDEX_FILE="$idx" GIT_AUTHOR_NAME=cel-sandbox GIT_AUTHOR_EMAIL=cel-sandbox@sandbox.invalid \
  GIT_COMMITTER_NAME=cel-sandbox GIT_COMMITTER_EMAIL=cel-sandbox@sandbox.invalid \
  GIT_AUTHOR_DATE=1970-01-01T00:00:00Z GIT_COMMITTER_DATE=1970-01-01T00:00:00Z
git add -A . >/dev/null || exit 4
t="$(git write-tree)" || exit 4
p="$(git rev-parse -q --verify HEAD)"
c="$(git commit-tree "$t" ${p:+-p "$p"} -m "cel sandbox: the uncommitted work in $1")" || exit 4
git update-ref "$2" "$c" || exit 4
printf '%s\n' "$c""#;

#[derive(Debug, Clone, PartialEq)]
enum Kind {
    /// A ref, by its full name.
    Ref(String),
    /// A detached HEAD.
    Head,
    /// The uncommitted and untracked work: how many files.
    Dirty,
}

#[derive(Debug, Clone)]
struct Item {
    checkout: String,
    kind: Kind,
    sha: String,
    n: i64,
}

fn inventory(out: &str) -> Vec<Item> {
    out.lines()
        .filter_map(|l| {
            let f: Vec<&str> = l.split('\t').collect();
            let [k, c, name, sha, n] = f.as_slice() else {
                return None;
            };
            let kind = match *k {
                "R" => Kind::Ref(name.to_string()),
                "H" => Kind::Head,
                "D" => Kind::Dirty,
                _ => return None,
            };
            Some(Item {
                checkout: c.to_string(),
                kind,
                sha: sha.to_string(),
                n: n.trim().parse().unwrap_or(-1),
            })
        })
        .collect()
}

/// The line a save says when it removes the lock an earlier, interrupted save left.
const STALE_LOCK_SAID: &str = "removed a stale save lock from ";
/// The exit of the bundle step that found another save of this sandbox running.
const SAVE_BUSY: i64 = 75;
/// Seconds past a save's own time limit a lock may be held before it is no live save.
const BUSY_BOUND_MARGIN: u64 = 60;
/// What a save that found another one running says first (both the lock's and the old lock's
/// spellings start so): the reaper reads it to leave that sandbox alone until the save ends.
pub const SAVE_BUSY_SAID: &str = "a save of it is running: ";
/// Makes each save's wip ref its own, whatever the pid and second.
static SAVE_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// The first part of the shell a save runs in the sandbox, up to the refs to bundle: one save
/// at a time (an advisory `flock` on out/cel-save/.save.lock, which the system releases when
/// the holder dies, however it dies - so a save cut off mid-bundle holds nothing), and the
/// `<bundle>.lock` git leaves when its bundle step is cut off is removed first, saying so.
/// A second save while one runs is refused at once, naming it. Without `flock` the old lock
/// stands for as long as the save's own time limit (`limit` seconds), and is removed after.
/// It ends with `git bundle create`, open in a subshell the caller closes after the refs.
fn bundle_script(name: &str, checkout: &str, limit: u64) -> String {
    let n = util::sh_quote(name);
    format!(
        "mkdir -p out/cel-save; ( \
exec 9>out/cel-save/.save.lock; \
if command -v flock >/dev/null 2>&1; then \
  flock -n 9 || {{ echo \"{SAVE_BUSY_SAID}a save of this sandbox is already running (its lock is out/cel-save/.save.lock; the save that holds it runs for up to {limit}s from the host's side); try again when it ends\" >&2; exit {SAVE_BUSY}; }}; \
  stale=1; \
else stale=0; fi; \
if [ -e {n}.lock ]; then \
  age=$(( $(date +%s) - $(stat -c %Y {n}.lock 2>/dev/null || date +%s) )); \
  if [ \"$stale\" = 1 ] || [ \"$age\" -gt {limit} ]; then rm -f {n}.lock; echo \"{STALE_LOCK_SAID}${{age}}s ago\" >&2; \
  else echo \"{SAVE_BUSY_SAID}a save of this sandbox started ${{age}}s ago has not ended (its lock is {name}.lock); try again when it ends\" >&2; exit {SAVE_BUSY}; fi; \
fi; \
rm -f {n} && git -C {cq} bundle create -q \"$PWD/\"{n}",
        cq = util::sh_quote(checkout)
    )
}

/// Where a sandbox checkout's work is saved on the host: `/cel/work`'s
/// under `refs/cel-sandbox/<id>/`, another checkout's under
/// `refs/cel-sandbox/<id>/checkouts/<checkout>/` (its path %-encoded, so no
/// two checkouts share one).
fn save_root(id: &str, checkout: &str) -> String {
    if checkout == "work" {
        return format!("refs/cel-sandbox/{id}/");
    }
    let mut c = String::new();
    for b in checkout.bytes() {
        if b.is_ascii_alphanumeric() || b == b'-' || b == b'_' {
            c.push(char::from(b));
        } else {
            c.push_str(&format!("%{b:02X}"));
        }
    }
    format!("refs/cel-sandbox/{id}/checkouts/{c}/")
}

/// The host ref one thing is saved under: `name` is a saved ref's name
/// (`saved_name`), `HEAD-<sha>` or `wip-<ts>`. Each kind has its own
/// namespace, so a branch `tags/x` and a tag `x` never meet.
pub fn save_ref(id: &str, checkout: &str, name: &str) -> String {
    format!("{}{name}", save_root(id, checkout))
}

/// A sandbox ref's name under the save: `refs/heads/b` is `heads/b`,
/// `refs/tags/t` is `tags/t`, any other `refs/x` is `other/x`.
fn saved_name(full: &str) -> String {
    match full.strip_prefix("refs/") {
        Some(r) if r.starts_with("heads/") || r.starts_with("tags/") => r.to_string(),
        Some(r) => format!("other/{r}"),
        None => format!("other/{full}"),
    }
}

/// A ref's name as people read it: `refs/heads/b` is `b`; any other drops
/// `refs/` (`tags/v1`, `stash`).
fn ref_name(full: &str) -> &str {
    full.strip_prefix("refs/heads/")
        .or_else(|| full.strip_prefix("refs/"))
        .unwrap_or(full)
}

pub(crate) fn git(repo: &str, args: &[&str]) -> Result<String> {
    let o = std::process::Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(args)
        .stdin(std::process::Stdio::null())
        .output()?;
    if !o.status.success() {
        bail!(
            "git {}: {}",
            args.first().unwrap_or(&""),
            String::from_utf8_lossy(&o.stderr).trim()
        );
    }
    Ok(String::from_utf8_lossy(&o.stdout).trim().to_string())
}

fn wip_files_max() -> u64 {
    std::env::var("CEL_SANDBOX_WIP_FILES_MAX")
        .ok()
        .and_then(|v| v.parse().ok())
        .filter(|n| *n > 0)
        .unwrap_or(WIP_FILES_MAX)
}

/// Saves the sandbox's work (see the module comment) and records the save
/// on its receipt. Never an error: what could not be saved is in the record
/// (`complete` false, `unsaved`, `error`). One with no host checkout on its
/// receipt (made before `create --host-repo`) gets the one its agent's
/// checkout proves to be ([`infer_host_repo`]), recorded first - only when
/// `infer`: a stopped sandbox started for its save is never inferred from,
/// so no inference is ever why a stopped sandbox runs.
pub async fn save(p: &Any, r: &Receipt, pid: &str, infer: bool) -> Saved {
    let inferred;
    let found = if infer {
        infer_host_repo(p, r, pid).await
    } else {
        None
    };
    let r = match found {
        Some((repo, from)) => match receipt::update(&r.id, |x| {
            if x.life.host_repo.is_none() {
                x.life.host_repo = Some(repo.clone());
                x.life.host_repo_from = from.clone();
            }
            Ok(())
        }) {
            Ok(x) => {
                eprintln!(
                    "cel sandbox: {}: its host checkout is {repo} (host_repo_from {from})",
                    r.id
                );
                inferred = x;
                &inferred
            }
            Err(e) => {
                eprintln!(
                    "cel sandbox: {}: its host checkout {repo} was not recorded: {e}",
                    r.id
                );
                r
            }
        },
        None => r,
    };
    let s = save_inner(p, r, pid).await;
    let msg = if s.complete && s.refs.is_empty() {
        "nothing to save".to_string()
    } else if s.complete {
        format!("saved {}", s.refs.join(", "))
    } else {
        format!(
            "not all saved ({}){}{}",
            s.unsaved.join("; "),
            s.stored
                .as_deref()
                .map(|d| format!(", bundles kept in {d}"))
                .unwrap_or_default(),
            s.error
                .as_deref()
                .map(|e| format!(": {e}"))
                .unwrap_or_default()
        )
    };
    eprintln!("cel sandbox: {}: {msg}", r.id);
    // The stop or the destroy made on this save takes `working` off; one that is
    // called off, or a plain save of a running sandbox, leaves it.
    let rec = Saved {
        working: r.state != State::Stopped,
        ..s.clone()
    };
    if let Err(e) = receipt::update(&r.id, |x| {
        x.life.saved = Some(rec);
        Ok(())
    }) {
        eprintln!("cel sandbox: {}: the save was not recorded: {e}", r.id);
    }
    s
}

/// What could not be saved, as root reads it.
fn unsaved_text(i: &Item, files_max: u64) -> String {
    let n = if i.n < 0 {
        "?".to_string()
    } else {
        i.n.to_string()
    };
    match &i.kind {
        Kind::Ref(full) => format!("{} {} ({n} commits)", i.checkout, ref_name(full)),
        Kind::Head => format!(
            "{} detached HEAD {} ({n} commits)",
            i.checkout,
            short(&i.sha)
        ),
        Kind::Dirty if i.n > files_max as i64 => format!(
            "{} uncommitted work ({n} files, over the {files_max} a snapshot takes)",
            i.checkout
        ),
        Kind::Dirty => format!("{} uncommitted work ({n} files)", i.checkout),
    }
}

fn short(sha: &str) -> &str {
    &sha[..sha.len().min(12)]
}

// ── The host checkout of a sandbox made before --host-repo ───────────────

/// What /cel/work came from: its `origin`'s URL on the first line, then the
/// commits its `origin` refs point at.
const WORK_ORIGIN: &str = r#"cd work 2>/dev/null || exit 0
git remote get-url origin 2>/dev/null || echo
git for-each-ref --format='%(objectname)' refs/remotes/origin"#;

/// A remote URL as compared: no trailing `/` or `.git`.
fn url_key(u: &str) -> &str {
    let u = u.trim().trim_end_matches('/');
    u.strip_suffix(".git").unwrap_or(u)
}

/// The Rex receipt of `r`'s agent (lib/rex.sh): the one naming this
/// sandbox, else the agent's own (by name) when it names none.
fn rex_receipt(r: &Receipt) -> Option<serde_json::Value> {
    let mut by_name = None;
    for e in std::fs::read_dir(paths::rex_state()).ok()?.flatten() {
        let f = e.path();
        if f.extension().and_then(|x| x.to_str()) != Some("json") {
            continue;
        }
        let Some(v) = std::fs::read_to_string(&f)
            .ok()
            .and_then(|t| serde_json::from_str::<serde_json::Value>(&t).ok())
        else {
            continue;
        };
        let sandbox = v["sandbox"].as_str().unwrap_or_default();
        if sandbox == r.id {
            return Some(v);
        }
        if sandbox.is_empty() && v["name"].as_str() == Some(r.owner.as_str()) {
            by_name = Some(v);
        }
    }
    by_name
}

/// The host checkout of a sandbox whose receipt names none (made before
/// `create --host-repo`), and which proof matched (`url` or `commit`): from
/// its agent's Rex receipt, the checkouts `cel run --sandbox` would have
/// recorded - the receipt's `repo`, the checkout its `cwd` (the lane) stands
/// in, then its workspace's checkout of the product its relaunch line names.
/// The first whose `origin` URL is /cel/work's is taken; only when none is,
/// the first holding a commit /cel/work's `origin` had (a clone of the
/// launch's bundle): a fork or sibling clone shares commits too, so a shared
/// commit never beats a URL. Else none: never a guess.
async fn infer_host_repo(p: &Any, r: &Receipt, pid: &str) -> Option<(String, String)> {
    if r.life.host_repo.is_some() {
        return None;
    }
    let rex = rex_receipt(r)?;
    let name = rex["name"].as_str().unwrap_or_default();
    let text = |k: &str| rex[k].as_str().filter(|x| !x.is_empty());
    let mut found: Vec<(String, &str)> = Vec::new();
    if let Some(x) = text("repo") {
        found.push((x.into(), "repo"));
    }
    if let Some(x) = text("cwd") {
        found.push((x.into(), "cwd"));
    }
    let product = rex["relaunch"].as_array().and_then(|a| {
        a.iter()
            .position(|x| x == "--product")
            .and_then(|i| a.get(i + 1)?.as_str())
    });
    if let (Some(ws), Some(prod)) = (text("workspace"), product) {
        if !prod.is_empty() && !prod.contains('/') && !prod.starts_with('.') {
            found.push((format!("{ws}/repos/{prod}"), "product"));
        }
    }
    if found.is_empty() {
        return None;
    }
    let argv = vec!["sh".to_string(), "-c".to_string(), WORK_ORIGIN.to_string()];
    let o = p
        .exec(pid, &argv, "/cel", crate::provider::deadline())
        .await
        .ok()
        .filter(|o| o.exit == 0)?;
    let mut lines = o.stdout.lines();
    let url = url_key(lines.next().unwrap_or_default());
    let commits: Vec<&str> = lines
        .map(str::trim)
        .filter(|l| matches!(l.len(), 40 | 64) && l.bytes().all(|b| b.is_ascii_hexdigit()))
        .collect();
    let tops: Vec<(String, String)> = found
        .into_iter()
        .filter_map(|(c, what)| {
            let top = git(&c, &["rev-parse", "--show-toplevel"]).ok()?;
            Some((top, format!("{what} {c}")))
        })
        .collect();
    let says = |top: &str, how: &str, from: &str| {
        eprintln!(
            "cel sandbox: {}: inferred its host checkout {top} from Rex receipt {name} ({from}), by its {how}",
            r.id
        );
    };
    if !url.is_empty() {
        for (top, from) in &tops {
            if git(top, &["remote", "get-url", "origin"]).is_ok_and(|u| url_key(&u) == url) {
                says(top, "origin URL", from);
                return Some((top.clone(), "url".into()));
            }
        }
    }
    for (top, from) in &tops {
        if commits
            .iter()
            .any(|s| git(top, &["cat-file", "-e", &format!("{s}^{{commit}}")]).is_ok())
        {
            says(top, "shared commit", from);
            return Some((top.clone(), "commit".into()));
        }
    }
    None
}

async fn save_inner(p: &Any, r: &Receipt, pid: &str) -> Saved {
    let mut s = Saved {
        at: util::now(),
        ..Saved::default()
    };
    let argv = |script: &str, args: &[&str]| {
        let mut v = vec![
            "sh".to_string(),
            "-c".to_string(),
            script.to_string(),
            "cel-save".to_string(),
        ];
        v.extend(args.iter().map(|a| a.to_string()));
        v
    };
    let inv = match p
        .exec(
            pid,
            &argv(INVENTORY, &[]),
            "/cel",
            crate::provider::deadline(),
        )
        .await
    {
        Ok(o) if o.exit == 0 => inventory(&o.stdout),
        Ok(o) => {
            s.error = Some(format!(
                "listing its checkouts exited {}: {}",
                o.exit,
                o.stderr.trim()
            ));
            return s;
        }
        Err(e) => {
            s.error = Some(format!("listing its checkouts: {e}"));
            return s;
        }
    };
    let files_max = wip_files_max();
    // Uncommitted work past the bound is not taken: said, and not saved.
    for i in inv.iter().filter(|i| i.kind == Kind::Dirty) {
        if i.n < 0 || i.n > files_max as i64 {
            s.unsaved.push(unsaved_text(i, files_max));
        }
    }
    let todo: Vec<&Item> = inv
        .iter()
        .filter(|i| match i.kind {
            Kind::Dirty => i.n > 0 && i.n <= files_max as i64,
            _ => i.n != 0,
        })
        .collect();
    // The host checkout, if it is one.
    let host = r
        .life
        .host_repo
        .clone()
        .filter(|h| git(h, &["rev-parse", "--git-dir"]).is_ok());
    let dir = paths::saved(&r.id);
    let mut checkouts: Vec<&str> = todo.iter().map(|i| i.checkout.as_str()).collect();
    checkouts.dedup();
    let ts = util::now();
    // this save's own ref for its snapshot of uncommitted work: unlike one name for every save,
    // a second save (refused at the bundle, or not) never touches the one a running save holds
    let wip = format!(
        "refs/cel-save/wip-{}-{ts}-{}",
        std::process::id(),
        SAVE_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
    );
    for (k, c) in checkouts.iter().enumerate() {
        let mut mine: Vec<Item> = todo
            .iter()
            .filter(|i| i.checkout == *c)
            .map(|i| (*i).clone())
            .collect();
        // Its uncommitted work, as a commit held by this save's own wip ref.
        if let Some(d) = mine.iter_mut().find(|i| i.kind == Kind::Dirty) {
            match p
                .exec(
                    pid,
                    &argv(SNAPSHOT, &[c, &wip]),
                    "/cel",
                    crate::provider::deadline(),
                )
                .await
            {
                Ok(o) if o.exit == 0 && !o.stdout.trim().is_empty() => {
                    d.sha = o.stdout.trim().to_string()
                }
                Ok(o) => {
                    s.error = Some(format!(
                        "the snapshot of {c}'s uncommitted work exited {}: {}",
                        o.exit,
                        o.stderr.trim()
                    ));
                    s.unsaved.push(unsaved_text(d, files_max));
                    d.n = 0;
                }
                Err(e) => {
                    s.error = Some(format!("the snapshot of {c}'s uncommitted work: {e}"));
                    s.unsaved.push(unsaved_text(d, files_max));
                    d.n = 0;
                }
            }
            mine.retain(|i| !(i.kind == Kind::Dirty && i.n == 0));
        }
        if mine.is_empty() {
            continue;
        }
        // What each goes to on the host. The same uncommitted work saved
        // before keeps its ref.
        let root = save_root(&r.id, c);
        let host_wip: Vec<(String, String)> = host
            .as_deref()
            .and_then(|h| {
                git(
                    h,
                    &["for-each-ref", "--format=%(objectname) %(refname)", &root],
                )
                .ok()
            })
            .map(|out| {
                out.lines()
                    .filter_map(|l| l.split_once(' '))
                    .filter(|(_, rf)| {
                        rf.strip_prefix(root.as_str())
                            .is_some_and(|n| n.starts_with("wip-") && !n.contains('/'))
                    })
                    .map(|(sha, rf)| (sha.to_string(), rf.to_string()))
                    .collect()
            })
            .unwrap_or_default();
        let mut plan: Vec<(Item, String, String)> = Vec::new(); // (item, sandbox ref, host ref)
        for i in &mine {
            let (from, to) = match &i.kind {
                Kind::Ref(full) => (full.clone(), save_ref(&r.id, c, &saved_name(full))),
                Kind::Head => (
                    "HEAD".to_string(),
                    save_ref(&r.id, c, &format!("HEAD-{}", short(&i.sha))),
                ),
                Kind::Dirty => (
                    wip.clone(),
                    host_wip
                        .iter()
                        .find(|(sha, _)| *sha == i.sha)
                        .map(|(_, rf)| rf.clone())
                        .unwrap_or_else(|| save_ref(&r.id, c, &format!("wip-{ts}"))),
                ),
            };
            plan.push((i.clone(), from, to));
        }
        // One bundle of all of it past the remotes, made in the sandbox and
        // brought here; the snapshot's ref goes whatever happened.
        let name = format!("out/cel-save/{k}.bundle");
        let mut script = bundle_script(&name, c, crate::provider::deadline().as_secs());
        for (_, from, _) in &plan {
            script.push(' ');
            script.push_str(&util::sh_quote(from));
        }
        script.push_str(&format!(
            " --not --remotes); rc=$?; git -C {} update-ref -d {} 2>/dev/null; exit $rc",
            util::sh_quote(c),
            util::sh_quote(&wip)
        ));
        let made = p
            .exec(
                pid,
                &argv(&script, &[]),
                "/cel",
                crate::provider::deadline(),
            )
            .await;
        // a stale lock the script removed says so, once, in its one line - whether or not
        // the save went on to succeed
        if let Ok(o) = &made {
            s.notes.extend(
                o.stderr
                    .lines()
                    .filter(|l| l.starts_with(STALE_LOCK_SAID))
                    .map(String::from),
            );
        }
        let bytes = match made {
            Ok(o) if o.exit == 0 => p.get(pid, &format!("/cel/{name}"), BUNDLE_MAX).await,
            Ok(o) if o.exit == SAVE_BUSY => Err(Error(o.stderr.trim().to_string())),
            Ok(o) => Err(Error(format!(
                "git bundle in {c} exited {}: {}",
                o.exit,
                o.stderr.trim()
            ))),
            Err(e) => Err(e),
        };
        let unsaved = |s: &mut Saved, plan: &[(Item, String, String)]| {
            for (i, _, _) in plan {
                s.unsaved.push(unsaved_text(i, files_max));
            }
        };
        let bytes = match bytes {
            Ok(b) => b,
            Err(e) => {
                s.error = Some(e.0);
                unsaved(&mut s, &plan);
                continue;
            }
        };
        let f = dir.join(format!("{k}.bundle"));
        if let Err(e) = std::fs::create_dir_all(&dir).and_then(|_| std::fs::write(&f, &bytes)) {
            s.error = Some(format!("{}: {e}", f.display()));
            unsaved(&mut s, &plan);
            continue;
        }
        let Some(h) = &host else {
            s.stored = Some(dir.display().to_string());
            unsaved(&mut s, &plan);
            continue;
        };
        let refspecs: Vec<String> = plan
            .iter()
            .map(|(_, from, to)| format!("+{from}:{to}"))
            .collect();
        let mut args = vec!["fetch", "-q", "--no-tags", "--no-write-fetch-head"];
        let fs = f.to_string_lossy().into_owned();
        args.push(&fs);
        args.extend(refspecs.iter().map(String::as_str));
        if let Err(e) = git(h, &args) {
            s.error = Some(e.0);
            s.stored = Some(dir.display().to_string());
            unsaved(&mut s, &plan);
            continue;
        }
        // Each saved only when the host ref is at what the sandbox has.
        for (i, _, to) in &plan {
            match git(h, &["rev-parse", "-q", "--verify", to]) {
                Ok(sha) if sha == i.sha => s.refs.push(to.clone()),
                _ => s.unsaved.push(unsaved_text(i, files_max)),
            }
        }
    }
    let anything = !todo.is_empty() || !s.unsaved.is_empty();
    if anything && r.life.host_repo.is_some() && host.is_none() {
        s.error.get_or_insert_with(|| {
            format!(
                "{} is not a git checkout",
                r.life.host_repo.as_deref().unwrap_or_default()
            )
        });
    } else if anything && host.is_none() {
        s.error.get_or_insert_with(|| {
            "no host checkout is recorded for it (create --host-repo)".to_string()
        });
    }
    s.complete = s.unsaved.is_empty() && s.error.is_none();
    if s.complete {
        let _ = std::fs::remove_dir_all(&dir);
    }
    s
}

// ── Stop, keep, destroy ──────────────────────────────────────────────────

/// Saved first (a failed save never blocks it), its cost so far booked,
/// then the provider's stop; the receipt says why.
pub async fn stop(p: &Any, r: &Receipt, pid: &str, why: &str) -> Result<Receipt> {
    let s = save(p, r, pid, true).await;
    stop_saved(p, r, pid, why, &s).await
}

/// The stop after its save `s`: its cost so far booked, then this host's stop
/// of it (reaper::host_stop), the receipt saying why (and what is not saved).
pub async fn stop_saved(p: &Any, r: &Receipt, pid: &str, why: &str, s: &Saved) -> Result<Receipt> {
    if p.capabilities().billed {
        if let Err(e) = crate::reaper::record_cost(p, r, pid).await {
            eprintln!("cel sandbox: {}: its cost so far was not booked: {e}", r.id);
        }
    }
    let note = if s.complete {
        why.to_string()
    } else {
        format!(
            "{why}; its work is not all saved ({})",
            s.unsaved.join("; ")
        )
    };
    crate::reaper::host_stop(p, r, pid, &note, Some(s)).await
}

#[derive(Debug, PartialEq, Eq)]
pub enum Go {
    Destroy,
    Kept,
    /// A save of the sandbox is running: leave it as it is and ask again on the next pass.
    Later,
}

/// For the reaper, before an agent sandbox is destroyed (its end of life,
/// or a destroy asked for): saved; if its work is not all saved it is
/// stopped instead, and at its end of life root is told, once.
///
/// The receipt of one that goes says whether all its work is saved: a save its
/// agent could work on after (`Saved::working`) is not all of it, unless the
/// save made here says so.
pub async fn before_destroy(p: &Any, r: &Receipt, found: Option<&Info>, now: u64) -> Result<Go> {
    if !is_agent(r) {
        return Ok(Go::Destroy);
    }
    let i = match found {
        Some(i) if !r.life.discard_work => i,
        _ => {
            let how = if r.life.discard_work {
                "it was destroyed with --discard"
            } else {
                "its provider no longer had it to save again"
            };
            if r.life
                .saved
                .as_ref()
                .is_some_and(|s| s.complete && s.working)
            {
                receipt::update(&r.id, |x| {
                    if let Some(s) = x.life.saved.as_mut() {
                        s.complete = false;
                        s.error = Some(format!("its agent could work on after it, and {how}"));
                    }
                    Ok(())
                })?;
            }
            return Ok(Go::Destroy);
        }
    };
    let asked = r.state == State::DestroyRequested;
    let running = i.state == "running";
    let saved = if running {
        save(p, r, &i.provider_id, true).await
    } else {
        match r.life.saved.clone() {
            Some(s) if s.complete && s.working => Saved {
                complete: false,
                error: Some(
                    "its agent could work on after its last save, and it stopped without another"
                        .into(),
                ),
                ..s
            },
            Some(s) => s,
            None => Saved {
                error: Some("it was stopped without a save".into()),
                ..Saved::default()
            },
        }
    };
    if saved.complete {
        if running {
            receipt::update(&r.id, |x| {
                if let Some(s) = x.life.saved.as_mut() {
                    s.working = false;
                }
                Ok(())
            })?;
        }
        return Ok(Go::Destroy);
    }
    // another save of it holds the lock: not a failed save, and stopping the sandbox now would cut
    // that save off - so nothing is stopped and root is not told, and the next pass asks again.
    // ONLY when this call ran the save and it just came back busy: a busy answer kept in the
    // receipt of a sandbox that has since stopped is a sandbox stopped without a complete save.
    // And not for ever: a lock held past a save's own limit (and a margin) is not a live save.
    let busy = running
        && saved
            .error
            .as_deref()
            .is_some_and(|e| e.starts_with(SAVE_BUSY_SAID));
    if busy {
        // The bound is THIS process's provider deadline (CEL_SANDBOX_DEADLINE_SECS, read from
        // the environment, 120 s by default): a save started by another host process with a
        // larger value could outlast it. It holds while every process uses the same value.
        let bound = crate::provider::deadline().as_secs() + BUSY_BOUND_MARGIN;
        let since = if r.life.busy_since == 0 {
            receipt::update(&r.id, |x| {
                x.life.busy_since = now.max(1);
                Ok(())
            })?;
            now.max(1)
        } else {
            r.life.busy_since
        };
        if now.saturating_sub(since) <= bound {
            eprintln!(
                "cel sandbox: {}: not destroyed yet: a save of it is running - left as it is, asked again on the next pass (for at most {bound}s from the first time it was found running)",
                r.id
            );
            return Ok(Go::Later);
        }
        eprintln!(
            "cel sandbox: {}: a save of it has held its lock for over {bound}s, more than a save runs: not a live save - dealt with as work not saved",
            r.id
        );
    } else if r.life.busy_since != 0 {
        receipt::update(&r.id, |x| {
            x.life.busy_since = 0;
            Ok(())
        })?;
    }
    let what = if saved.unsaved.is_empty() {
        saved.error.clone().unwrap_or_default()
    } else {
        saved.unsaved.join("; ")
    };
    let note = format!(
        "kept, stopped (by cel, at its end of life): its work is not all saved ({what}) - cel sandbox save {id}, or cel sandbox destroy {id} --discard",
        id = r.id
    );
    if running {
        if p.capabilities().billed {
            if let Err(e) = crate::reaper::record_cost(p, r, &i.provider_id).await {
                eprintln!("cel sandbox: {}: its cost so far was not booked: {e}", r.id);
            }
        }
        crate::reaper::host_stop(p, r, &i.provider_id, &note, Some(&saved)).await?;
    }
    let x = receipt::update(&r.id, |x| {
        x.state = State::Stopped;
        // An owner's stop keeps its note: the expiry writes none over it.
        if !owner_stopped(x) {
            x.note = Some(note.clone());
        }
        if asked {
            x.life.destroy_pending_at = now.max(1);
        }
        Ok(())
    })?;
    if !asked && x.life.kept_at == 0 {
        let msg = format!(
            "sandbox {id} (agent {agent}, workspace {ws}) reached the end of its life with work not saved to the host: {what}.{kept} It is stopped, not destroyed. To save it: cel sandbox save {id} [--repo <host checkout>] (it fetches its work under refs/cel-sandbox/{id}/ and pushes nothing), then cel sandbox destroy {id}. To destroy it without saving: cel sandbox destroy {id} --discard",
            id = r.id,
            agent = r.agent.as_deref().unwrap_or("-"),
            ws = r.workspace,
            kept = saved
                .stored
                .as_deref()
                .map(|d| format!(" Its bundles are on the host in {d}."))
                .unwrap_or_default(),
        );
        match tell_root(&r.workspace, &msg, &format!("sandbox-kept-{}", r.id)) {
            Ok(()) => {
                receipt::update(&r.id, |x| {
                    x.life.kept_at = now.max(1);
                    Ok(())
                })?;
            }
            Err(e) => eprintln!("cel sandbox: {}: root was not told it is kept: {e}", r.id),
        }
    }
    Ok(Go::Kept)
}

/// For the reaper: an agent sandbox past its maximum lifetime
/// (`sandbox.max_lifetime_days`) is stopped (saved first), and kept: the
/// reaper never destroys it for its age, and nothing resumes it. Root is
/// told once. A destroy asked for is not this. True when it applied.
pub async fn past_max_life(p: &Any, r: &Receipt, found: Option<&Info>, now: u64) -> Result<bool> {
    if !is_agent(r) || r.state == State::DestroyRequested {
        return Ok(false);
    }
    if r.life.retired_at == 0 && now < life_end(r) {
        return Ok(false);
    }
    let days = max_lifetime_secs() / 86400;
    let mut saved = r.life.saved.clone();
    if let Some(i) = found.filter(|i| i.state == "running") {
        let x = stop(
            p,
            r,
            &i.provider_id,
            &format!(
                "stopped at its maximum lifetime of {days} days; kept, never destroyed for it (by cel)"
            ),
        )
        .await?;
        saved = x.life.saved;
    }
    if r.life.retired_at == 0 {
        let work = match &saved {
            Some(s) if s.complete => "its work is saved to the host".to_string(),
            Some(s) => format!("its work is not all saved ({})", s.unsaved.join("; ")),
            None => "it had no save".to_string(),
        };
        let msg = format!(
            "sandbox {id} (agent {agent}, workspace {ws}) reached its maximum lifetime of {days} days (sandbox.max_lifetime_days): it is stopped and kept - never destroyed for its age, and not resumed - and {work}. Start the agent again in a new sandbox with its cel agent start ... --sandbox line; when this one is no longer wanted: cel sandbox save {id}, then cel sandbox destroy {id}",
            id = r.id,
            agent = r.agent.as_deref().unwrap_or("-"),
            ws = r.workspace,
        );
        match tell_root(&r.workspace, &msg, &format!("sandbox-max-life-{}", r.id)) {
            Ok(()) => {
                receipt::update(&r.id, |x| {
                    x.life.retired_at = now.max(1);
                    Ok(())
                })?;
            }
            Err(e) => eprintln!(
                "cel sandbox: {}: root was not told it reached its maximum lifetime: {e}",
                r.id
            ),
        }
    }
    Ok(true)
}

/// Why a stopped agent sandbox may not be resumed for its own sake (mail, an
/// attach), or None. Mail resumes it only while it is not blocked (lifetime, end
/// of life, a refused destroy); the owner's stop keeps it until he resumes it -
/// his start at the provider's dashboard, or `cel sandbox resume --owner` from his
/// own shell. `cel sandbox list` reports this per stopped receipt (resume_refused),
/// so the steward's presence check asks this, never a copy of it.
pub fn not_resumable(r: &Receipt, now: u64) -> Option<String> {
    blocked(r, now).or_else(|| owner_stopped(r).then(|| owner_stop_text(r)))
}

/// Why a stopped agent sandbox stays stopped whoever asks, or None.
fn blocked(r: &Receipt, now: u64) -> Option<String> {
    let id = &r.id;
    if r.life.retired_at > 0 || now >= life_end(r) {
        return Some(format!("sandbox {id} reached its maximum lifetime and is kept stopped: start the agent in a new sandbox"));
    }
    if now >= r.expires_at {
        return Some(format!("sandbox {id} is past its end of life and kept stopped for its work: cel sandbox save {id}, then destroy it"));
    }
    if r.life.destroy_pending_at > 0 {
        return Some(format!("sandbox {id} is kept stopped for its unsaved work after a destroy was refused: cel sandbox save {id}, then destroy it; or cel sandbox resume {id} to use it again"));
    }
    None
}

/// Did the owner stop it: `cel sandbox stop` from his own shell, or its
/// provider on its own (a receipt from before `stopped_by` has only
/// `provider_stop`)?
pub fn owner_stopped(r: &Receipt) -> bool {
    r.life.stopped_by == "owner" || r.life.provider_stop.is_some()
}

/// Is the owner's way back at its provider's dashboard, which the reaper reads
/// from the provider's audit log where that log can be read: Daytona v0's
/// dashboard Start is, and the log reads it only for an organization on the
/// Enterprise plan with a key that may read it (never a project key). On
/// Daytona v2 the owner resumes from his own terminal.
pub fn dashboard_resumes(r: &Receipt) -> bool {
    r.provider == "daytona" && r.api.as_deref().unwrap_or("v0") == "v0"
}

/// How the owner resumes sandbox `r` that he stopped: at Daytona v0's
/// dashboard (agents hold its API key, never his login) or from his own
/// terminal; elsewhere, Daytona v2 included, from his own terminal alone.
pub fn owner_resume_how(r: &Receipt) -> String {
    let shell = format!("cel sandbox resume {} --owner, from his own terminal", r.id);
    if dashboard_resumes(r) {
        format!("press Start for it in the Daytona dashboard (or {shell})")
    } else {
        shell
    }
}

/// Why a sandbox the owner stopped stays stopped, and how he resumes it.
pub fn owner_stop_text(r: &Receipt) -> String {
    let id = &r.id;
    let how = match &r.life.provider_stop {
        Some(s) => format!("at {}, not by this host", s.by),
        None => "with cel sandbox stop from his own shell".to_string(),
    };
    format!(
        "sandbox {id} was stopped by the owner ({how}): it stays stopped until the owner resumes it - {}",
        owner_resume_how(r)
    )
}

/// Why a sandbox started at its provider by someone this host could not
/// put to the owner (`life.provider_start`) runs without its agent, and
/// how the owner takes it back.
pub fn provider_start_text(r: &Receipt) -> String {
    let id = &r.id;
    let (by, why, unknown) = r
        .life
        .provider_start
        .as_ref()
        .map_or(("its provider", "", false), |s| {
            (s.by.as_str(), s.why.as_str(), s.unknown)
        });
    let dashboard = if dashboard_resumes(r) {
        "stop and start it again in the Daytona dashboard, or "
    } else {
        ""
    };
    let resume = format!("The owner resumes it - {dashboard}cel sandbox resume {id} --owner, from his own terminal; or stop it again: cel sandbox stop {id}");
    if unknown {
        format!("sandbox {id} was started at {by}, and cel cannot tell who started it ({why}). cel does not take it as the owner's, so its agent was not started. {resume}")
    } else {
        format!("sandbox {id} was started at {by} ({why}). cel does not take it as the owner's, so its agent was not started. {resume}")
    }
}

/// When it last stopped (unix seconds): the owner's stop, its provider's
/// own, or its last change to stopped; its last update for a receipt that
/// says none.
pub fn stopped_since(r: &Receipt) -> u64 {
    let changed = r
        .life
        .history
        .iter()
        .rev()
        .find(|e| e.state == State::Stopped.as_str())
        .map(|e| e.at)
        .unwrap_or(0);
    let s = r
        .life
        .stopped_at
        .max(r.life.provider_stop.as_ref().map_or(0, |p| p.at))
        .max(changed);
    if s == 0 {
        r.updated_at
    } else {
        s
    }
}

/// Records that the owner stopped it (`life.stopped_by`, `stopped_at`).
pub fn mark_owner_stop(id: &str) -> Result<Receipt> {
    let now = util::now();
    receipt::update(id, |x| {
        x.life.stopped_by = "owner".into();
        x.life.stopped_at = now.max(1);
        Ok(())
    })
}

/// Clears the owner's stop for his own resume, `how` (`owner (dashboard)`,
/// `owner (shell)`), at `at`. His resume is no save's start: a save's mark
/// left on the receipt (`life.save_start`) goes with his stop.
pub fn clear_owner_stop(x: &mut Receipt, how: &str, at: u64) {
    if owner_stopped(x) || x.life.provider_start.is_some() {
        x.life.resumed_by = how.into();
        x.life.resumed_at = at.max(1);
    }
    x.life.provider_stop = None;
    x.life.provider_start = None;
    x.life.stopped_by.clear();
    x.life.stopped_at = 0;
    x.life.save_start = 0;
}

/// `cel sandbox correct-stop`: a stop of cel's that the reaper took for the
/// owner's, put back as cel's. The reaper records a provider's stop of a sandbox
/// its receipt said was running as the owner's (reaper::record_provider_stop); a
/// record made so by a pass that read an older listing is the one this puts
/// back, since the reaper no longer judges on such a listing. The receipt says:
/// `stopped_by` `host`, so mail wakes the sandbox again as it does for cel's own
/// stops; the provider's stop comes off; the note says what was done, by whom and
/// when; and `saved` says that what was saved is not known, the provider's stop
/// having written over the save's own record. Only a stop the provider made and
/// the record took as the owner's qualifies: a stop from the owner's own shell, a
/// stop cel made, a lifetime stop and a sandbox still running are refused. The
/// record keeps no trace of a cel stop that came before the provider's (a stop
/// made while the state already said stopped changes none), so the note says
/// whose word stands behind the correction. Returns the receipt as it was and as
/// it is now.
pub fn put_back_cels_stop(id: &str, who: &str, now: u64) -> Result<(Receipt, Receipt)> {
    let mut was = None;
    let is = receipt::update(id, |x| {
        was = Some(x.clone());
        if x.state != State::Stopped {
            bail!(
                "sandbox {id} is {}: only a stopped sandbox's stop is put back",
                x.state.as_str()
            );
        }
        if x.life.stopped_by == crate::reaper::HOST_STOP {
            bail!("sandbox {id}'s stop is already cel's (stopped_by host): nothing to put back");
        }
        let Some(ps) = x.life.provider_stop.clone() else {
            match x.life.stopped_by.as_str() {
                "owner" => bail!("sandbox {id} was stopped from the owner's own shell, not by its provider: that stop is his, and stays his"),
                crate::reaper::LIFETIME_STOP => bail!("sandbox {id} was stopped at its provider's own lifetime timeout, not by the owner: there is no owner's stop to put back"),
                crate::reaper::IDLE_STOP => bail!("sandbox {id} was stopped at its provider's own idle timeout, not by the owner: there is no owner's stop to put back"),
                _ => bail!("sandbox {id} has no stop of its provider's on record: nothing to put back"),
            }
        };
        let at = x.life.saved.as_ref().map_or(ps.at, |s| s.at);
        x.life.stopped_by = crate::reaper::HOST_STOP.into();
        x.life.provider_stop = None;
        x.life.saved = Some(Saved {
            at,
            error: Some("its save was written over when its provider's stop was taken as the owner's, so whether all its work is saved is not known".into()),
            ..Saved::default()
        });
        x.note = Some(format!(
            "stopped by cel: put back as cel's own stop by {who} at {when}, from the record of {by}'s stop at {stop_at}, which had been taken as the owner's; no record keeps cel's own stop before it, so {who} stands by the correction",
            when = util::rfc3339_of(now),
            by = ps.by,
            stop_at = util::rfc3339_of(ps.at),
        ));
        Ok(())
    })?;
    Ok((was.expect("the update's closure ran"), is))
}

fn tell_root(ws: &str, msg: &str, fp: &str) -> Result<()> {
    tell("root", ws, msg, fp)
}

/// Inbox mail from `cel-sandbox` to `to` in workspace `ws`, under condition
/// key `fp`; to root it is an escalation.
pub(crate) fn tell(to: &str, ws: &str, msg: &str, fp: &str) -> Result<()> {
    let kind = if to == "root" { "escalation" } else { "status" };
    tell_kind(to, ws, msg, fp, kind)
}

/// [`tell`], of kind `kind`.
pub(crate) fn tell_kind(to: &str, ws: &str, msg: &str, fp: &str, kind: &str) -> Result<()> {
    let me = std::env::current_exe()?;
    let mut cmd = std::process::Command::new(me);
    cmd.env(cel_inbox::SENT_BY_CEL, "1").args([
        "inbox",
        "send",
        to,
        msg,
        "--from",
        "cel-sandbox",
        "--fp",
        fp,
        "--kind",
        kind,
    ]);
    if ws != "-" {
        cmd.args(["--workspace", ws]);
    }
    let o = cmd.stdin(std::process::Stdio::null()).output()?;
    if !o.status.success() {
        bail!(
            "cel inbox send {to}: {}",
            String::from_utf8_lossy(&o.stderr).trim()
        );
    }
    Ok(())
}

// ── Resume: by mail, by attach ───────────────────────────────────────────

/// The one resume under way for a sandbox, claimed on its receipt; dropped,
/// the claim goes.
struct Claim(String);

impl Drop for Claim {
    fn drop(&mut self) {
        let me = std::process::id();
        let _ = receipt::update(&self.0, |x| {
            if x.life.resuming.as_ref().is_some_and(|h| h.pid == me) {
                x.life.resuming = None;
            }
            Ok(())
        });
    }
}

/// Claims the resume of stopped sandbox `id`, or, when another process's
/// resume is under way, waits for it to finish (up to RESUME_JOIN) and
/// returns the receipt as it left it: one resume per sandbox at a time.
async fn claim(id: &str, kind: &str) -> Result<std::result::Result<Claim, Receipt>> {
    let pid = std::process::id();
    let me = Hold {
        kind: kind.into(),
        pid,
        start: proc_start(pid).unwrap_or(0),
        since: util::now(),
        ..Hold::default()
    };
    let until = Instant::now() + RESUME_JOIN;
    loop {
        let mut mine = false;
        let x = receipt::update(id, |x| {
            let busy = x.life.resuming.as_ref().is_some_and(alive);
            if x.state == State::Stopped && !busy {
                x.life.resuming = Some(me.clone());
                mine = true;
            }
            Ok(())
        })?;
        if mine {
            return Ok(Ok(Claim(id.to_string())));
        }
        if !x.life.resuming.as_ref().is_some_and(alive) {
            return Ok(Err(x));
        }
        if Instant::now() >= until {
            bail!("sandbox {id} is being resumed by another process that has not finished");
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
}

/// A start of stopped sandbox `id` by this host for a moment (a save of a
/// stopped one), claimed as a resume is: the reaper takes no start it finds
/// under a claim for one it did not make. Claimed, the start is marked a
/// save's (`life.save_start`, now, over any mark an earlier save left): a save
/// that ends after its start and before its own stop is recorded leaves the
/// sandbox cel's to stop again (reaper::save_cut_off). Dropped, the claim
/// goes; the mark goes with the save's own stop (reaper::host_stop).
pub async fn claim_start(id: &str, kind: &str) -> Result<impl Drop> {
    let c = match claim(id, kind).await? {
        Ok(c) => c,
        Err(x) => bail!("sandbox {id} is {}", x.state.as_str()),
    };
    receipt::update(id, |x| {
        x.life.save_start = util::now().max(1);
        Ok(())
    })?;
    Ok(c)
}

/// The provider's resume, timed: the receipt says running, its last save
/// no longer holds, and `life.resume` starts the clock to agent-ready. An
/// explicit `resume` takes a sandbox kept after a refused destroy back.
/// One resume at a time: another under way is joined.
///
/// THE OWNER'S STOP IS FINAL. Whoever asks, the receipt is read again
/// under the claim, and a sandbox the owner stopped - from his shell, or its
/// provider on its own - is refused unless `owner` says this is his own
/// resume (`cel sandbox resume --owner`). Only that resume clears his stop.
pub async fn resume(p: &Any, r: &Receipt, pid: &str, by: &str, owner: bool) -> Result<Receipt> {
    let _claim = match claim(&r.id, by).await? {
        Ok(c) => c,
        Err(x) if x.state == State::Running => return Ok(x),
        Err(x) => bail!("sandbox {} is {}", x.id, x.state.as_str()),
    };
    let now = receipt::load(&r.id)?;
    if owner_stopped(&now) && !owner {
        bail!("{}", owner_stop_text(&now));
    }
    resume_claimed(p, &now, pid, by, owner).await
}

async fn resume_claimed(p: &Any, r: &Receipt, pid: &str, by: &str, owner: bool) -> Result<Receipt> {
    let started = now_ms();
    p.resume(pid).await?;
    let done = now_ms();
    receipt::update(&r.id, |x| {
        x.state = State::Running;
        x.last_active_at = util::now();
        x.life.saved = None;
        x.life.kept_at = 0;
        // Resumed, however: the failed mail wakes before it are over, in the
        // same write that says running - never running with them counted.
        x.life.wake_failures = 0;
        x.life.wake_failed_at = 0;
        x.life.wake_told = false;
        // Resumed by this host: a save's mark left from before is no start's.
        x.life.save_start = 0;
        if by == "resume" {
            x.life.destroy_pending_at = 0;
        }
        // Only the owner's own resume (`--owner` from his own shell) clears
        // his stop; every other caller was refused above it.
        if owner {
            clear_owner_stop(x, "owner (shell)", util::now());
        }
        x.life.resume = Some(Resume {
            by: by.into(),
            started_ms: started,
            resumed_ms: done,
            ready_ms: 0,
            wake_ts_before: x.wake.as_ref().map(|w| w.ts).unwrap_or(0),
        });
        Ok(())
    })
}

/// The runtime started again in its tmux session `agent` when that is gone,
/// from the launch `cel agent start --sandbox` wrote, continuing its conversation -
/// as lib/run.sh `_run_sandbox_start` starts it. True when it was started.
pub async fn relaunch(p: &Any, pid: &str) -> Result<bool> {
    let script = r#"tmux has-session -t agent 2>/dev/null && exit 0
[ -f state/launch.sh ] || { echo "it has no state/launch.sh: start it with its cel agent start ... --sandbox line" >&2; exit 3; }
if [ -d "$CEL_ROOT/state/terminfo" ]; then export TERMINFO="$CEL_ROOT/state/terminfo"; fi
tmux new-session -d -s agent -x 220 -y 50 bash "$CEL_ROOT/state/launch.sh" --continue && echo started"#;
    let o = p
        .exec(
            pid,
            &["sh".into(), "-c".into(), script.into()],
            "/cel",
            crate::provider::deadline(),
        )
        .await?;
    if o.exit != 0 {
        bail!("its runtime did not start: {}", o.stderr.trim());
    }
    Ok(o.stdout.contains("started"))
}

/// A stopped agent sandbox resumed and its runtime started again. Refused
/// past its maximum lifetime or its end of life, after a refused destroy
/// (it is kept for its work; `save` it), after the owner's stop, at its
/// cap, or at the monthly ceiling. One at a time: a wake that finds another
/// resume under way waits for it - its runtime started too - and goes on
/// with it.
pub async fn wake(id: &str, by: &str) -> Result<Receipt> {
    let r = receipt::load(id)?;
    if !is_agent(&r) {
        bail!("sandbox {id} is not an agent sandbox");
    }
    let _claim = match claim(id, by).await? {
        Ok(c) => c,
        Err(x) if x.state == State::Running => return Ok(x),
        Err(x) => bail!("sandbox {id} is {}", x.state.as_str()),
    };
    let r = receipt::load(id)?;
    if let Some(why) = not_resumable(&r, util::now()) {
        bail!("{why}");
    }
    if r.caps.max_usd > 0.0 && crate::ledger::spent(id)? >= r.caps.max_usd {
        bail!("sandbox {id} is at its cap and stays stopped");
    }
    let p = Any::of(&r)?;
    let Some(pid) = r.provider_id.clone() else {
        bail!("sandbox {id} has no provider id");
    };
    crate::spend::admit(&p, "resume")?;
    let r = resume_claimed(&p, &r, &pid, by, false).await?;
    if relaunch(&p, &pid).await? {
        eprintln!("cel sandbox: {id} resumed ({by}); its runtime started again");
    }
    Ok(r)
}

/// How long after `n` mail wakes failed in a row the next is tried.
fn wake_backoff(n: u32) -> u64 {
    let base = std::env::var("CEL_SANDBOX_WAKE_RETRY_SECS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(WAKE_RETRY);
    base.saturating_mul(1 << n.saturating_sub(1).min(16))
        .min(WAKE_RETRY_MAX)
}

/// Is the agent ready since its last resume: a heartbeat from the runtime
/// started after it, and its model link up if it has one?
pub fn ready(r: &Receipt) -> bool {
    let Some(res) = &r.life.resume else {
        return false;
    };
    let beat = r
        .wake
        .as_ref()
        .is_some_and(|w| w.ts > res.wake_ts_before && w.state == "watching");
    let link = r.token_sha256.is_none()
        || crate::link::status(&r.id).is_some_and(|s| {
            s.state == "up" && s.since.saturating_mul(1000) + 1000 >= res.started_ms
        });
    res.ready_ms == 0 && beat && link
}

/// What a connection failure says in a turn's error: the link, not the
/// provider, failed before any answer came back.
const LINK_ERRORS: [&str; 8] = [
    "connection error",
    "fetch failed",
    "econnrefused",
    "econnreset",
    "etimedout",
    "connection refused",
    "connection reset",
    "socket hang up",
];

/// Does a turn's error message say its connection failed (the link was lost)?
pub fn is_connection_error(msg: &str) -> bool {
    let m = msg.to_ascii_lowercase();
    LINK_ERRORS.iter().any(|k| m.contains(k))
}

/// How long a lost-link turn must have stood, since its runtime reported it,
/// before its wake is sent: pi retries a connection error by itself first, and
/// a turn still reporting one after that is one pi gave up on. Seconds.
/// `CEL_SANDBOX_LOST_LINK_DWELL_SECS` sets it (the suite sets it short).
const LOST_LINK_DWELL: u64 = 60;

fn lost_link_dwell() -> u64 {
    std::env::var("CEL_SANDBOX_LOST_LINK_DWELL_SECS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(LOST_LINK_DWELL)
}

/// How long a lost-link turn holds its sandbox running for its wake, counted
/// from the turn's end: the link can come back within it. Past it the turn is
/// left like any other, and its sandbox idle-stops.
pub const LOST_LINK_HOLD: u64 = 30 * 60;

/// Wakes in a row for lost-link turns, with no turn that ended idle between: once this
/// many have been sent, the next such turn is not woken; root is told once.
pub const LOST_LINK_WAKES_MAX: u32 = 3;

/// What a lost-link turn is due: its wake, once the link is up, or root's one
/// word once the wakes in a row are spent.
#[derive(Debug, PartialEq)]
pub enum Due {
    Wake,
    Tell,
}

/// The `seen_at` of the error turn of a running agent sandbox, not owner-stopped,
/// whose turn ended on a lost connection this host has seen. None otherwise.
pub fn lost_link_turn(r: &Receipt) -> Option<u64> {
    if !is_agent(r) || r.state != State::Running || owner_stopped(r) {
        return None;
    }
    let s = r.session.as_ref()?;
    let lost = s.agent_status == "error" && s.error.as_deref().is_some_and(is_connection_error);
    (lost && s.seen_at > 0).then_some(s.seen_at)
}

/// Is a lost-link turn's wake still owed, so its sandbox stays running for the
/// link to bring it back: the turn is not yet woken for, root has not yet been
/// told of the capped run, and the hold has not run out. Past the hold the turn
/// is left like any other.
pub fn lost_link_owed(r: &Receipt, now: u64) -> bool {
    let (Some(seen), Some(s)) = (lost_link_turn(r), r.session.as_ref()) else {
        return false;
    };
    r.life.error_wake_for != seen
        && r.life.error_wakes <= LOST_LINK_WAKES_MAX
        && now < s.ts.saturating_add(LOST_LINK_HOLD)
}

/// The `seen_at` of the error turn that is due, and what is due for it: a turn
/// lost_link_turn names that has stood for the dwell at `now` and is not dealt
/// with yet. The wake is due once the link is up; root's one word is due once
/// the wakes in a row are spent, whether the link is up or not. None when
/// nothing is due.
pub fn lost_link_due(r: &Receipt, now: u64, link_up: bool) -> Option<(u64, Due)> {
    let seen = lost_link_turn(r)?;
    let s = r.session.as_ref()?;
    let stood = now >= s.ts.saturating_add(lost_link_dwell());
    if !(stood && r.life.error_wake_for != seen) {
        return None;
    }
    match r.life.error_wakes {
        n if n < LOST_LINK_WAKES_MAX => link_up.then_some((seen, Due::Wake)),
        LOST_LINK_WAKES_MAX => Some((seen, Due::Tell)),
        _ => None,
    }
}

/// A message the lost-link check sends: to the agent it wakes, or to root.
pub struct Mail {
    pub to: String,
    pub ws: String,
    pub msg: String,
    pub fp: String,
    pub kind: &'static str,
}

/// Sends a [`Mail`] by the host's `cel inbox`: a process, so it runs off the
/// async pass, as the other sends there do.
pub async fn send_mail(m: Mail) -> Result<()> {
    tokio::task::spawn_blocking(move || tell_kind(&m.to, &m.ws, &m.msg, &m.fp, m.kind))
        .await
        .map_err(|e| Error(e.to_string()))?
}

/// Wakes the agent whose turn died on the lost link, once for that turn, while
/// its link is up. Called when the link comes up (link.rs) and when the relay
/// sees the turn (relay.rs, [`note_turn`]), so whichever of the two comes second
/// does it. The wake is mail that the relay carries down and the agent's inbox
/// wake delivers, which carries the turn on. A turn that ended some other way
/// is never woken.
pub async fn wake_for_lost_link(id: &str) {
    wake_for_lost_link_with(id, util::now(), crate::link::is_up(id), send_mail).await;
}

/// [`wake_for_lost_link`], with the clock, whether the link is up, and the
/// sender given.
pub async fn wake_for_lost_link_with<F, Fut>(id: &str, now: u64, link_up: bool, send: F)
where
    F: FnOnce(Mail) -> Fut,
    Fut: Future<Output = Result<()>>,
{
    let Ok(r) = receipt::load(id) else {
        return;
    };
    let Some((seen, due)) = lost_link_due(&r, now, link_up) else {
        return;
    };
    let Some(s) = r.session.as_ref() else {
        return;
    };
    let said = s.error.as_deref().unwrap_or_default();
    let mail = match due {
        Due::Wake => {
            let Some(to) = r.agent.clone() else {
                return;
            };
            Mail {
                to,
                ws: r.workspace.clone(),
                msg: format!(
                    "Your last turn ended on a lost model link at {} (the runtime said: {said}). The link is back: carry on with the task you were on.",
                    util::rfc3339_of(s.ts)
                ),
                fp: format!("sandbox-lost-link-wake-{id}-{seen}"),
                kind: "status",
            }
        }
        Due::Tell => Mail {
            to: "root".into(),
            ws: r.workspace.clone(),
            msg: format!(
                "Lane {} (sandbox {id}, workspace {}): its model calls keep failing on a connection error. It was woken {LOST_LINK_WAKES_MAX} times in a row for turns that ended on one, with no turn that ended well between, and it is left at its prompt: it will not be woken again for this. The runtime said: {said}",
                r.agent.clone().unwrap_or_default(),
                r.workspace,
            ),
            fp: format!("sandbox-lost-link-capped-{id}-{seen}"),
            kind: "escalation",
        },
    };
    // Claimed on the receipt, under its lock, before the mail goes out: a second
    // caller (the link coming up, or a relay pass) finds the turn claimed and
    // sends nothing. A send that fails gives the claim back, so the next pass
    // tries again.
    let count = r.life.error_wakes;
    let mut claim = None;
    let _ = receipt::update(id, |x| {
        let same = x.session.as_ref().is_some_and(|s| s.seen_at == seen);
        if same && x.life.error_wake_for != seen && x.life.error_wakes == count {
            claim = Some((x.life.error_wake_for, x.life.error_wakes));
            x.life.error_wake_for = seen;
            x.life.error_wakes = count + 1;
        }
        Ok(())
    });
    let Some((was_for, was_count)) = claim else {
        return;
    };
    if let Err(e) = send(mail).await {
        eprintln!(
            "cel sandbox-lifecycle: {id}: the lost-link mail was not sent, tried again on the next pass: {e}"
        );
        let _ = receipt::update(id, |x| {
            if x.life.error_wake_for == seen {
                x.life.error_wake_for = was_for;
                x.life.error_wakes = was_count;
            }
            Ok(())
        });
    }
}

/// One pass's word on an agent sandbox's turn: `note` is what its runtime
/// reports now, or None when it reports nothing this pass. A turn this host has
/// not recorded yet is kept, seen at `now`. Every pass then checks the lost-link
/// wake: its dwell is time, not a change in the note.
pub async fn note_turn<F, Fut>(
    id: &str,
    note: Option<SessionNote>,
    now: u64,
    link_up: bool,
    send: F,
) -> Result<()>
where
    F: FnOnce(Mail) -> Fut,
    Fut: Future<Output = Result<()>>,
{
    if let Some(note) = note {
        if !receipt::load(id)?
            .session
            .is_some_and(|old| old.same_turn(&note))
        {
            // Only a turn that ended well starts the lost-link count over. Every
            // wake starts a turn the hook notes as working (and pi's retries note
            // working again), so counting working as well would reset the count
            // after each wake and the cap would never be reached.
            let fresh = note.agent_status == "idle";
            receipt::update(id, |x| {
                if fresh {
                    x.life.error_wakes = 0;
                }
                x.session = Some(SessionNote {
                    seen_at: now,
                    ..note
                });
                Ok(())
            })?;
        }
    }
    wake_for_lost_link_with(id, now, link_up, send).await;
    Ok(())
}

/// Mail waits for an agent the owner stopped: root is told how the owner
/// resumes it, once for that stop (`life.stop_mail_told`). Mail never
/// resumes it - whoever it says it is from: `--from` and `--kind` are any
/// sender's to write.
fn tell_owner_stopped(r: &Receipt) {
    let stop = r
        .life
        .stopped_at
        .max(r.life.provider_stop.as_ref().map_or(0, |p| p.at));
    if r.life.stop_mail_told == stop {
        return;
    }
    let how = if dashboard_resumes(r) {
        "resume it in the Daytona dashboard".to_string()
    } else {
        format!(
            "resume it with cel sandbox resume {} --owner from your own terminal",
            r.id
        )
    };
    let msg = format!(
        "{} is stopped by the owner; {how}. Mail to it waits until then (sandbox {}, workspace {}).",
        r.agent.as_deref().unwrap_or("its agent"),
        r.id,
        r.workspace
    );
    let fp = format!("sandbox-owner-stopped-mail-{}-{stop}", r.id);
    match tell_root(&r.workspace, &msg, &fp) {
        Ok(()) => {
            let _ = receipt::update(&r.id, |x| {
                x.life.stop_mail_told = stop;
                Ok(())
            });
        }
        Err(e) => eprintln!(
            "cel sandbox-lifecycle: {}: root was not told its mail waits for the owner: {e}",
            r.id
        ),
    }
}

/// The lifecycle unit's task: a stopped agent sandbox with mail to its
/// agent (by name; mail to `all` waits for its next resume) is resumed -
/// once for a piece of mail: only mail newer than what its last wake was
/// for wakes it again, so mail its relay cannot carry never wakes it in a
/// loop. A failed wake is tried again later and later (wake_backoff), and
/// at WAKE_TELL failures in a row root is told, once. Its mailbox is read
/// again only when it changed. After the owner's stop mail only queues,
/// and root is told once ([`tell_owner_stopped`]).
pub async fn wake_on_mail() {
    let mut seen: HashMap<String, SystemTime> = HashMap::new();
    let mut look = tokio::time::interval(relay::every());
    look.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        look.tick().await;
        let now = util::now();
        for r in receipt::all().0 {
            if !is_agent(&r) || r.state != State::Stopped || blocked(&r, now).is_some() {
                seen.remove(&r.id);
                continue;
            }
            let failed = r.life.wake_failures;
            if failed > 0 && now < r.life.wake_failed_at.saturating_add(wake_backoff(failed)) {
                continue;
            }
            let m = relay::mailbox_mtime(&r.workspace);
            if failed == 0 && m.is_some() && seen.get(&r.id) == m.as_ref() {
                continue;
            }
            let newest = match relay::mail_waiting(&r).await {
                Ok(Some(n)) if r.life.woke_for.as_deref() != Some(n.as_str()) => n,
                Ok(_) => {
                    if let Some(m) = m {
                        seen.insert(r.id.clone(), m);
                    }
                    continue;
                }
                Err(e) => {
                    eprintln!(
                        "cel sandbox-lifecycle: {}: its mail cannot be read: {e}",
                        r.id
                    );
                    continue;
                }
            };
            if owner_stopped(&r) {
                tell_owner_stopped(&r);
                if let Some(m) = m {
                    seen.insert(r.id.clone(), m);
                }
                continue;
            }
            seen.remove(&r.id);
            match wake(&r.id, "mail").await {
                Ok(_) => {
                    // Its failed wakes were cleared by the resume itself.
                    let _ = receipt::update(&r.id, |x| {
                        x.life.woke_for = Some(newest);
                        Ok(())
                    });
                }
                Err(e) => {
                    let msg = format!("mail is waiting and it did not resume: {e}");
                    eprintln!("cel sandbox-lifecycle: {} {msg}", r.id);
                    let x = receipt::update(&r.id, |x| {
                        x.note = Some(msg.clone());
                        x.life.wake_failures = x.life.wake_failures.saturating_add(1);
                        x.life.wake_failed_at = util::now();
                        Ok(())
                    });
                    let Ok(x) = x else { continue };
                    if x.life.wake_failures >= WAKE_TELL && !x.life.wake_told {
                        let note = format!(
                            "sandbox {id} (agent {agent}, workspace {ws}): {msg} - {n} tries in a row; tried again later and later, up to once an hour. Look at it with cel sandbox status {id}.",
                            id = x.id,
                            agent = x.agent.as_deref().unwrap_or("-"),
                            ws = x.workspace,
                            n = x.life.wake_failures,
                        );
                        match tell_root(
                            &x.workspace,
                            &note,
                            &format!("sandbox-wake-failed-{}", x.id),
                        ) {
                            Ok(()) => {
                                let _ = receipt::update(&x.id, |y| {
                                    y.life.wake_told = true;
                                    Ok(())
                                });
                            }
                            Err(e) => {
                                eprintln!("cel sandbox-lifecycle: {}: root was not told: {e}", x.id)
                            }
                        }
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::sample;
    use crate::receipt::{SessionNote, Wake};
    use std::cell::RefCell;

    const N: u64 = 1_800_000_000;

    /// An agent sandbox meeting every idle condition at N.
    fn idle_box() -> Receipt {
        let mut r = sample("sbx-i");
        r.purpose = "agent".into();
        r.agent = Some("w1".into());
        r.state = State::Running;
        r.last_active_at = N - 1200;
        r.relayed_at = N - 30;
        r.wake = Some(Wake {
            state: "watching".into(),
            ts: N,
            seen_at: N - 30,
        });
        r.session = Some(SessionNote {
            agent_status: "idle".into(),
            agent_session: None,
            ts: N - 600,
            error: None,
            seen_at: 0,
        });
        r
    }

    fn verdict(r: &Receipt) -> Use {
        judge_use(r, N, 900, |h| h.pid != 0)
    }

    #[test]
    fn idle_only_when_all_four_hold() {
        let r = idle_box();
        assert_eq!(
            verdict(&r),
            Use {
                idle: true,
                in_use: false,
                why: String::new()
            }
        );
        // Mid-turn, with a fresh heartbeat: not idle, and in use.
        let mut x = idle_box();
        x.session.as_mut().unwrap().agent_status = "working".into();
        let u = verdict(&x);
        assert!(!u.idle && u.in_use, "{u:?}");
        // A model request (or mail, an attach, an exec) within the idle time.
        let mut x = idle_box();
        x.last_active_at = N - 300;
        let u = verdict(&x);
        assert!(!u.idle && u.in_use, "{u:?}");
        // A live hold; a dead one is nothing.
        let mut x = idle_box();
        x.life.holds.push(Hold {
            kind: "exec".into(),
            pid: 7,
            start: 1,
            since: N,
            ..Hold::default()
        });
        let u = verdict(&x);
        assert!(!u.idle && u.in_use && u.why.contains("exec"), "{u:?}");
        x.life.holds[0].pid = 0;
        assert!(verdict(&x).idle);
    }

    #[test]
    fn a_standing_window_is_not_use_and_a_persons_attach_is() {
        // The window's hold, alive: idle, as if the window were not open.
        let mut x = idle_box();
        x.life.holds.push(Hold {
            kind: "window".into(),
            pid: 7,
            start: 1,
            since: N,
            ..Hold::default()
        });
        let u = verdict(&x);
        assert!(u.idle && !u.in_use, "{u:?}");
        // A person's attach beside it, alive: in use.
        x.life.holds.push(Hold {
            kind: "attach".into(),
            pid: 8,
            start: 1,
            since: N,
            ..Hold::default()
        });
        let u = verdict(&x);
        assert!(!u.idle && u.in_use && u.why.contains("attach"), "{u:?}");
    }

    #[test]
    fn no_heartbeat_is_never_idle_and_quiet_alone_is_not_in_use() {
        for f in [
            |r: &mut Receipt| r.wake = None,
            |r: &mut Receipt| r.wake.as_mut().unwrap().seen_at = N - 600,
            |r: &mut Receipt| r.relayed_at = N - 600,
            |r: &mut Receipt| r.wake.as_mut().unwrap().state = "off".into(),
            |r: &mut Receipt| r.session = None,
        ] {
            let mut x = idle_box();
            f(&mut x);
            let u = verdict(&x);
            assert!(!u.idle, "{u:?}");
            assert!(!u.in_use, "{u:?}");
        }
        // A turn with no fresh heartbeat proves nothing either way.
        let mut x = idle_box();
        x.session.as_mut().unwrap().agent_status = "working".into();
        x.wake = None;
        let u = verdict(&x);
        assert!(!u.idle && !u.in_use, "{u:?}");
        // Off: never idle.
        assert!(!judge_use(&idle_box(), N, 0, |_| false).idle);
    }

    #[test]
    fn the_life_and_the_token_are_extended_near_their_ends_only() {
        let far = u64::MAX;
        let mut r = idle_box();
        r.expires_at = N + 3 * 3600;
        assert_eq!(extension(&r, N, far), None);
        r.expires_at = N + 600;
        assert_eq!(extension(&r, N, far), Some((N + 600 + EXTEND_BY, 0)));
        // A token near its end too; one far from it stays.
        r.token_sha256 = Some("ab".into());
        r.caps.token_expires_at = N + 60;
        assert_eq!(
            extension(&r, N, far),
            Some((N + 600 + EXTEND_BY, N + 60 + EXTEND_BY))
        );
        r.caps.token_expires_at = N + 5 * 3600;
        assert_eq!(
            extension(&r, N, far),
            Some((N + 600 + EXTEND_BY, N + 5 * 3600))
        );
        // Already past: from now, never from the past.
        r.expires_at = N - 10;
        assert_eq!(extension(&r, N, far).unwrap().0, N + EXTEND_BY);
        r.expires_at = u64::MAX - 1;
        r.caps.token_expires_at = u64::MAX - 1;
        assert_eq!(
            extension(&r, u64::MAX - 100, far),
            Some((u64::MAX, u64::MAX))
        );
    }

    #[test]
    fn never_extended_past_the_maximum_lifetime() {
        let mut r = idle_box();
        r.token_sha256 = Some("ab".into());
        r.expires_at = N + 600;
        r.caps.token_expires_at = N + 600;
        // Up to the maximum, no further...
        assert_eq!(extension(&r, N, N + 900), Some((N + 900, N + 900)));
        // ...and at it, nothing.
        r.expires_at = N + 900;
        r.caps.token_expires_at = N + 900;
        assert_eq!(extension(&r, N, N + 900), None);
        // A maximum already behind never shortens it.
        assert_eq!(extension(&r, N, N - 100), None);
    }

    #[test]
    fn saved_refs_and_the_inventory() {
        // Each kind of ref in its own namespace: a branch tags/x and a tag x
        // are two refs.
        assert_eq!(saved_name("refs/heads/tags/x"), "heads/tags/x");
        assert_eq!(saved_name("refs/tags/x"), "tags/x");
        assert_eq!(saved_name("refs/stash"), "other/stash");
        assert_eq!(saved_name("refs/notes/commits"), "other/notes/commits");
        assert_eq!(
            save_ref("sbx-1", "work", &saved_name("refs/heads/feature/x")),
            "refs/cel-sandbox/sbx-1/heads/feature/x"
        );
        assert_eq!(
            save_ref("sbx-1", "scratch", "HEAD-0123456789ab"),
            "refs/cel-sandbox/sbx-1/checkouts/scratch/HEAD-0123456789ab"
        );
        // Checkouts never share a root: `a/b` and `a_b` and `a.b` differ.
        assert_eq!(
            save_ref("sbx-1", "a b/c", "wip-1"),
            "refs/cel-sandbox/sbx-1/checkouts/a%20b%2Fc/wip-1"
        );
        assert_ne!(save_root("sbx-1", "a/b"), save_root("sbx-1", "a_b"));
        assert_ne!(save_root("sbx-1", "heads"), save_root("sbx-1", "work"));
        assert_eq!(ref_name("refs/heads/feature/x"), "feature/x");
        assert_eq!(ref_name("refs/tags/v1"), "tags/v1");
        assert_eq!(ref_name("refs/stash"), "stash");
        // Failed mail wakes: a minute, then doubled, never past an hour.
        assert_eq!(
            (wake_backoff(1), wake_backoff(2), wake_backoff(3)),
            (60, 120, 240)
        );
        assert_eq!(wake_backoff(40), WAKE_RETRY_MAX);
        let inv = inventory(
            "R\twork\trefs/heads/main\tabc\t0\nnoise\nR\twork\trefs/heads/feature\tdef\t2\nH\tdet\tHEAD\t123\t1\nD\twork\t-\t-\t 3\nR\tx\trefs/heads/y\tz\toops\n",
        );
        assert_eq!(inv.len(), 5);
        assert_eq!(inv[1].kind, Kind::Ref("refs/heads/feature".into()));
        assert_eq!(inv[1].n, 2);
        assert_eq!(
            (inv[2].kind.clone(), inv[2].sha.as_str()),
            (Kind::Head, "123")
        );
        assert_eq!((inv[3].kind.clone(), inv[3].n), (Kind::Dirty, 3));
        assert_eq!(inv[4].n, -1);
        assert_eq!(unsaved_text(&inv[1], 10), "work feature (2 commits)");
        assert_eq!(
            unsaved_text(&inv[3], 2),
            "work uncommitted work (3 files, over the 2 a snapshot takes)"
        );
    }

    #[test]
    fn ready_needs_a_new_heartbeat() {
        let mut r = idle_box();
        assert!(!ready(&r));
        r.life.resume = Some(Resume {
            by: "mail".into(),
            started_ms: N * 1000,
            resumed_ms: N * 1000 + 2400,
            ready_ms: 0,
            wake_ts_before: N,
        });
        assert!(!ready(&r), "the heartbeat from before the resume");
        r.wake.as_mut().unwrap().ts = N + 5;
        assert!(ready(&r));
        r.life.resume.as_mut().unwrap().ready_ms = N * 1000 + 6000;
        assert!(!ready(&r), "already recorded");
    }

    /// The dashboard is offered for a resume only on Daytona v0; a v2
    /// sandbox's owner resumes from his own terminal, and local-docker's too.
    #[test]
    fn the_dashboard_is_named_only_for_a_v0_sandbox() {
        let mut r = sample("sbx-d");
        r.provider = "daytona".into();
        r.api = None;
        assert!(owner_resume_how(&r).contains("Daytona dashboard"));
        r.api = Some("v0".into());
        assert!(owner_resume_how(&r).contains("Daytona dashboard"));
        r.api = Some("v2".into());
        let how = owner_resume_how(&r);
        assert!(!how.contains("dashboard"), "{how}");
        assert!(how.contains("cel sandbox resume sbx-d --owner"), "{how}");
        r.provider = "local-docker".into();
        r.api = None;
        assert!(!owner_resume_how(&r).contains("dashboard"));
    }

    /// An owner's stop that lands after a caller looked (`cel box offload`'s
    /// check, a mail wake) is still his: resume reads the receipt again
    /// under its claim and refuses, the sandbox stays stopped at its
    /// provider and his stop stays recorded. Only his own resume clears it.
    #[test]
    fn resume_refuses_an_owner_stop_whoever_looked_before_and_only_his_clears_it() {
        let _g = crate::receipt::tests::ENV
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let d = crate::receipt::tests::tmp_home();
        std::env::set_var("CEL_SANDBOX_FAKE_DIR", d.join("fake"));
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let p = Any::open("fake").unwrap();
        let mut r = sample("sbx-o");
        let pid = rt
            .block_on(p.create(&crate::provider::Spec {
                id: r.id.clone(),
                owner: "alice".into(),
                workspace: "ws".into(),
                image: None,
                env: Vec::new(),
                ttl_secs: 0,
                idle_secs: 0,
                size: None,
                limits: crate::provider::Limits::Agent,
            }))
            .unwrap();
        rt.block_on(p.stop(&pid)).unwrap();
        r.provider_id = Some(pid.clone());
        r.state = State::Stopped;
        r.purpose = "offload".into();
        receipt::create(&r).unwrap();
        // what a caller saw a moment ago: stopped for idleness, not by him
        let seen = receipt::load(&r.id).unwrap();
        mark_owner_stop(&r.id).unwrap();
        let e = rt
            .block_on(resume(&p, &seen, &pid, "offload", false))
            .unwrap_err();
        assert!(e.0.contains("stopped by the owner"), "{e}");
        let after = receipt::load(&r.id).unwrap();
        assert!(owner_stopped(&after) && after.state == State::Stopped);
        assert_eq!(rt.block_on(p.status(&pid)).unwrap().state, "stopped");
        // his own resume clears it
        let x = rt
            .block_on(resume(&p, &seen, &pid, "resume", true))
            .unwrap();
        assert!(!owner_stopped(&x) && x.state == State::Running);
        std::env::remove_var("CEL_SANDBOX_FAKE_DIR");
        std::fs::remove_dir_all(d).unwrap();
    }

    /// Mail wakes what cel stopped, and only the owner's stop is final. A stop
    /// cel made resumes by mail even where the provider's own stop was found
    /// while it was in flight (the race a host's stop now keeps out of the
    /// record). The owner's stop - from his own shell, or one the provider
    /// made on its own - refuses the wake, and says how he resumes it.
    #[test]
    fn mail_wakes_what_cel_stopped_and_only_the_owners_stop_is_final() {
        use crate::reaper::tests::{saved_now, stop_met_by_a_record};
        use crate::receipt::tests::{fake_agent, with_fake};
        with_fake(|_, rt| {
            let note = "stopped by cel sandbox stop (by test)";
            // cel's stop, with the provider's stop found while it was in flight
            let (p, pid, r) = fake_agent(rt, "sbx-w1", true);
            std::env::set_var("CEL_SANDBOX_FAKE_STOP_SECS", "1");
            stop_met_by_a_record(rt, &p, &r, &pid, note, &saved_now());
            std::env::remove_var("CEL_SANDBOX_FAKE_STOP_SECS");
            let x = rt
                .block_on(wake(&r.id, "mail"))
                .unwrap_or_else(|e| panic!("mail did not resume what cel stopped: {e}"));
            assert_eq!(x.state, State::Running, "{x:?}");
            // the provider's own stop, found and recorded: his, and final
            let (p, pid, r) = fake_agent(rt, "sbx-w2", true);
            rt.block_on(p.stop(&pid)).unwrap();
            let i = rt.block_on(p.status(&pid)).unwrap();
            crate::reaper::record_provider_stop(&r.id, "fake", &i, util::now(), false)
                .unwrap()
                .expect("the provider's stop is recorded");
            let e = rt.block_on(wake(&r.id, "mail")).unwrap_err();
            assert!(e.0.contains("until the owner resumes it"), "{e}");
            // his stop from his own shell: refused the same way
            let (p, pid, r) = fake_agent(rt, "sbx-w3", true);
            rt.block_on(stop_saved(&p, &r, &pid, note, &saved_now()))
                .unwrap();
            mark_owner_stop(&r.id).unwrap();
            let e = rt.block_on(wake(&r.id, "mail")).unwrap_err();
            assert!(e.0.contains("until the owner resumes it"), "{e}");
        });
    }

    /// A running agent sandbox whose turn ended on `msg`, first seen at N, and
    /// that ended two minutes before: past pi's own retries.
    fn errored(msg: &str) -> Receipt {
        let mut r = idle_box();
        r.session = Some(SessionNote {
            agent_status: "error".into(),
            agent_session: None,
            ts: N - 120,
            error: Some(msg.into()),
            seen_at: N,
        });
        r
    }

    /// The error note a runtime reports for a turn that ended at `ts`.
    fn error_note(ts: u64) -> SessionNote {
        SessionNote {
            agent_status: "error".into(),
            agent_session: None,
            ts,
            error: Some("Connection error.".into()),
            seen_at: 0,
        }
    }

    /// A sender that keeps each mail it is handed, and whether it landed; it
    /// refuses every mail when `refuse`.
    fn keep(
        sent: &RefCell<Vec<(Mail, bool)>>,
        refuse: bool,
    ) -> impl FnOnce(Mail) -> std::future::Ready<Result<()>> + '_ {
        move |m| {
            sent.borrow_mut().push((m, !refuse));
            std::future::ready(if refuse {
                Err(Error::new("the inbox refused it"))
            } else {
                Ok(())
            })
        }
    }

    /// An agent sandbox on disk: running, its agent w1, with no turn reported yet.
    fn running_agent(id: &str) {
        let mut r = idle_box();
        r.id = id.into();
        r.session = None;
        receipt::create(&r).unwrap();
    }

    #[test]
    fn a_connection_error_is_a_lost_link_and_nothing_else_is() {
        assert!(is_connection_error("Connection error."));
        assert!(is_connection_error("fetch failed"));
        assert!(is_connection_error("connect ECONNREFUSED 127.0.0.1:8318"));
        assert!(is_connection_error("read ECONNRESET"));
        assert!(!is_connection_error("401 invalid api key"));
        assert!(!is_connection_error("429 rate limit reached"));
        assert!(!is_connection_error("the context window overflowed"));
        assert!(!is_connection_error(""));
    }

    #[test]
    fn a_turn_that_died_on_the_link_wakes_its_agent_once_the_link_is_up() {
        // The error may be seen before the link came back or after it: either
        // way the turn is due once the link is up, and not while it is down.
        let r = errored("Connection error.");
        assert_eq!(lost_link_due(&r, N, false), None);
        assert_eq!(lost_link_due(&r, N, true), Some((N, Due::Wake)));
        // Woken for that turn already: never again for it.
        let mut woke = r;
        woke.life.error_wake_for = N;
        assert_eq!(lost_link_due(&woke, N, true), None);
    }

    #[test]
    fn a_turn_that_has_not_stood_for_the_dwell_is_not_woken_yet() {
        // pi retries a connection error by itself first: the turn is due only
        // once it has stood for the dwell since the runtime reported it.
        let mut r = errored("Connection error.");
        r.session.as_mut().unwrap().ts = N - 10;
        assert_eq!(lost_link_due(&r, N, true), None);
        assert_eq!(lost_link_due(&r, N + LOST_LINK_DWELL - 11, true), None);
        assert_eq!(
            lost_link_due(&r, N + LOST_LINK_DWELL - 10, true),
            Some((N, Due::Wake))
        );
    }

    #[test]
    fn a_turn_that_did_not_die_on_the_link_is_never_woken() {
        assert_eq!(
            lost_link_due(&errored("401 invalid api key"), N, true),
            None
        );
        let mut idle = errored("Connection error.");
        idle.session.as_mut().unwrap().agent_status = "idle".into();
        assert_eq!(lost_link_due(&idle, N, true), None);
        let mut job = errored("Connection error.");
        job.purpose = "job".into();
        assert_eq!(lost_link_due(&job, N, true), None);
        let mut stopped = errored("Connection error.");
        stopped.state = State::Stopped;
        assert_eq!(lost_link_due(&stopped, N, true), None);
        // The owner's stop is final, also while the sandbox still runs until it lands.
        let mut owner = errored("Connection error.");
        owner.life.stopped_by = "owner".into();
        assert_eq!(lost_link_due(&owner, N, true), None);
        // An error this host never saw has no turn to wake for.
        let mut unseen = errored("Connection error.");
        unseen.session.as_mut().unwrap().seen_at = 0;
        assert_eq!(lost_link_due(&unseen, N, true), None);
    }

    #[test]
    fn a_pass_wakes_a_lost_link_turn_once_the_dwell_runs_out_even_with_no_change_in_the_note() {
        let _g = receipt::tests::ENV
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let d = receipt::tests::tmp_home();
        running_agent("sbx-dwell");
        let sent = RefCell::new(Vec::new());
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        let pass = |now: u64, note: Option<SessionNote>| {
            rt.block_on(note_turn("sbx-dwell", note, now, true, keep(&sent, false)))
                .unwrap();
        };
        // The turn is first seen at N, and ended 10 s before: the dwell has not run out.
        pass(N, Some(error_note(N - 10)));
        pass(N + 30, Some(error_note(N - 10)));
        assert!(sent.borrow().is_empty(), "woken before the dwell ran out");
        // The same note on a later pass, the dwell run out: woken, once. Later
        // passes, with the note read or not, never wake it again.
        pass(N + 60, Some(error_note(N - 10)));
        pass(N + 90, None);
        pass(N + 120, Some(error_note(N - 10)));
        let sent = sent.into_inner();
        assert_eq!(sent.len(), 1);
        assert!(sent[0].1, "the wake did not land");
        assert_eq!(sent[0].0.to, "w1");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_wake_that_failed_is_tried_again_on_a_later_pass_and_lands_once() {
        let _g = receipt::tests::ENV
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let d = receipt::tests::tmp_home();
        running_agent("sbx-retry");
        let sent = RefCell::new(Vec::new());
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        let pass = |now: u64, refuse: bool| {
            rt.block_on(note_turn(
                "sbx-retry",
                Some(error_note(N - 120)),
                now,
                true,
                keep(&sent, refuse),
            ))
            .unwrap();
        };
        // The turn is due at once (it ended two minutes ago); the inbox refuses the wake.
        pass(N, true);
        // The next passes, the same turn: the wake is tried again, and lands once.
        pass(N + 5, false);
        pass(N + 10, false);
        let sent = sent.into_inner();
        assert_eq!(
            sent.len(),
            2,
            "tried again after the refusal, and not after it landed"
        );
        assert!(!sent[0].1 && sent[1].1);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_wake_is_claimed_on_the_receipt_before_it_is_sent_and_a_second_caller_sends_nothing() {
        let _g = receipt::tests::ENV
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let d = receipt::tests::tmp_home();
        running_agent("sbx-claim");
        let sent = RefCell::new(Vec::new());
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        // The turn is recorded while the link is down: no wake yet.
        rt.block_on(note_turn(
            "sbx-claim",
            Some(error_note(N - 120)),
            N,
            false,
            keep(&sent, false),
        ))
        .unwrap();
        assert!(sent.borrow().is_empty());
        // The first caller (the link coming up) sends the wake: the receipt
        // already says the turn is claimed when the mail goes out.
        let claimed_in_send = RefCell::new(None);
        rt.block_on(wake_for_lost_link_with("sbx-claim", N, true, |m| {
            *claimed_in_send.borrow_mut() =
                Some(receipt::load("sbx-claim").unwrap().life.error_wake_for);
            sent.borrow_mut().push((m, true));
            std::future::ready(Ok(()))
        }));
        assert_eq!(*claimed_in_send.borrow(), Some(N));
        // The second caller (a relay pass on the same turn) finds it claimed: no mail.
        rt.block_on(wake_for_lost_link_with(
            "sbx-claim",
            N,
            true,
            keep(&sent, false),
        ));
        assert_eq!(sent.borrow().len(), 1);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_lost_link_turn_is_woken_three_times_in_a_row_then_root_is_told_once_and_an_idle_turn_starts_over(
    ) {
        let _g = receipt::tests::ENV
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let d = receipt::tests::tmp_home();
        running_agent("sbx-cap");
        let sent = RefCell::new(Vec::new());
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        let pass = |now: u64, note: Option<SessionNote>| {
            rt.block_on(note_turn("sbx-cap", note, now, true, keep(&sent, false)))
                .unwrap();
        };
        // Four error turns in a row, each ended long enough ago to be due, and each
        // wake followed by the working note the woken turn makes: three wakes, then
        // root is told once, and the fourth turn gets nothing more.
        pass(N, Some(error_note(N - 120)));
        pass(N + 50, Some(working_note(N - 100)));
        pass(N + 100, Some(error_note(N - 20)));
        pass(N + 150, Some(working_note(N)));
        pass(N + 200, Some(error_note(N + 80)));
        pass(N + 250, Some(working_note(N + 100)));
        pass(N + 300, Some(error_note(N + 180)));
        pass(N + 350, Some(working_note(N + 200)));
        pass(N + 400, Some(error_note(N + 280)));
        // A turn that ended well starts the count over: the next error turn is woken again.
        pass(
            N + 450,
            Some(SessionNote {
                agent_status: "idle".into(),
                agent_session: None,
                ts: N + 440,
                error: None,
                seen_at: 0,
            }),
        );
        pass(N + 500, Some(error_note(N + 380)));
        let sent = sent.into_inner();
        let got: Vec<(&str, &str)> = sent.iter().map(|(m, _)| (m.to.as_str(), m.kind)).collect();
        assert_eq!(
            got,
            [
                ("w1", "status"),
                ("w1", "status"),
                ("w1", "status"),
                ("root", "escalation"),
                ("w1", "status"),
            ]
        );
        std::fs::remove_dir_all(d).unwrap();
    }

    fn working_note(ts: u64) -> SessionNote {
        SessionNote {
            agent_status: "working".into(),
            agent_session: None,
            ts,
            error: None,
            seen_at: 0,
        }
    }

    /// `r` with its heartbeat and relay fresh at `now`, and its last model use long ago.
    fn fresh_at(mut r: Receipt, now: u64) -> Receipt {
        r.wake.as_mut().unwrap().seen_at = now - 30;
        r.relayed_at = now - 30;
        r.last_active_at = now - 1200;
        r
    }

    #[test]
    fn an_error_turn_idle_stops_after_the_idle_window_like_any_other_turn() {
        // A turn that ended on something other than the lost link, or whose
        // wake is spent, is at its prompt: it idle-stops.
        assert!(verdict(&errored("401 invalid api key")).idle);
        let mut spent = errored("Connection error.");
        spent.life.error_wake_for = N;
        assert!(verdict(&spent).idle);
    }

    #[test]
    fn a_lost_link_turn_is_held_until_its_wake_is_spent_or_capped() {
        // Its wake is still owed: the sandbox stays running for the link to bring it back.
        let owed = errored("Connection error.");
        let u = verdict(&owed);
        assert!(!u.idle && u.in_use && u.why.contains("wake"), "{u:?}");
        // Woken for that turn: at its prompt, it idle-stops.
        let mut woke = errored("Connection error.");
        woke.life.error_wake_for = N;
        assert!(verdict(&woke).idle);
        // Root is still to be told once for the capped turn: held until then.
        let mut capping = errored("Connection error.");
        capping.life.error_wakes = LOST_LINK_WAKES_MAX;
        assert!(!verdict(&capping).idle);
        // Root has been told: nothing is owed, and it idle-stops.
        let mut capped = errored("Connection error.");
        capped.life.error_wakes = LOST_LINK_WAKES_MAX + 1;
        assert!(verdict(&capped).idle);
    }

    #[test]
    fn a_lost_link_turn_is_held_for_the_hold_window_and_then_left_to_idle_stop() {
        let ts = errored("Connection error.").session.unwrap().ts;
        let inside = ts + LOST_LINK_HOLD - 1;
        let u = judge_use(
            &fresh_at(errored("Connection error."), inside),
            inside,
            900,
            |h| h.pid != 0,
        );
        assert!(!u.idle, "{u:?}");
        let after = ts + LOST_LINK_HOLD;
        let u = judge_use(
            &fresh_at(errored("Connection error."), after),
            after,
            900,
            |h| h.pid != 0,
        );
        assert!(u.idle, "{u:?}");
    }

    /// `correct-stop` takes only a stop the provider made and the record took as
    /// the owner's. The owner's own stop, cel's, a lifetime stop and a running
    /// sandbox are refused and left as they were. A misread stop comes back as
    /// cel's: the note says what was done and by whom, what was saved is not
    /// claimed, and mail wakes the sandbox again.
    #[test]
    fn put_back_cels_stop_takes_only_a_provider_stop_the_record_took_as_the_owners() {
        use crate::reaper::tests::saved_now;
        use crate::receipt::tests::{fake_agent, with_fake};
        with_fake(|_, rt| {
            let refused = |got: Result<(Receipt, Receipt)>| got.unwrap_err().0;
            let now = util::now();

            let (_, _, running) = fake_agent(rt, "sbx-c1", true);
            let e = refused(put_back_cels_stop(&running.id, "the owner", now));
            assert!(e.contains("only a stopped sandbox"), "{e}");

            let (p, pid, r) = fake_agent(rt, "sbx-c2", true);
            rt.block_on(stop_saved(
                &p,
                &r,
                &pid,
                "stopped by cel sandbox stop (by test)",
                &saved_now(),
            ))
            .unwrap();
            let e = refused(put_back_cels_stop(&r.id, "the owner", now));
            assert!(e.contains("already cel's"), "{e}");

            let (p, pid, r) = fake_agent(rt, "sbx-c3", true);
            rt.block_on(stop_saved(
                &p,
                &r,
                &pid,
                "stopped by cel sandbox stop (by test)",
                &saved_now(),
            ))
            .unwrap();
            mark_owner_stop(&r.id).unwrap();
            let e = refused(put_back_cels_stop(&r.id, "the owner", now));
            assert!(e.contains("owner's own shell"), "{e}");

            let (_, _, lifetime) = fake_agent(rt, "sbx-c4", true);
            receipt::update(&lifetime.id, |x| {
                x.state = State::Stopped;
                x.life.stopped_by = crate::reaper::LIFETIME_STOP.into();
                Ok(())
            })
            .unwrap();
            let e = refused(put_back_cels_stop(&lifetime.id, "the owner", now));
            assert!(e.contains("lifetime timeout"), "{e}");

            let (p, pid, r) = fake_agent(rt, "sbx-c5", true);
            rt.block_on(p.stop(&pid)).unwrap();
            let i = rt.block_on(p.status(&pid)).unwrap();
            crate::reaper::record_provider_stop(&r.id, "fake", &i, now, false)
                .unwrap()
                .expect("the provider's stop is recorded");
            let (was, is) = put_back_cels_stop(&r.id, "the owner", util::now()).unwrap();
            assert_eq!(was.life.stopped_by, "owner", "{was:?}");
            assert!(was.life.provider_stop.is_some(), "{was:?}");
            assert_eq!(is.state, State::Stopped, "{is:?}");
            assert_eq!(is.life.stopped_by, crate::reaper::HOST_STOP, "{is:?}");
            assert!(is.life.provider_stop.is_none(), "{is:?}");
            assert!(!owner_stopped(&is), "{is:?}");
            let note = is.note.as_deref().unwrap_or_default();
            assert!(
                note.starts_with("stopped by cel: put back as cel's own stop by the owner at "),
                "{note}"
            );
            let saved = is.life.saved.as_ref().expect("what was saved is said");
            assert!(!saved.complete && saved.error.is_some(), "{saved:?}");
            assert!(not_resumable(&is, util::now()).is_none(), "{is:?}");
            let e = refused(put_back_cels_stop(&r.id, "the owner", util::now()));
            assert!(e.contains("already cel's"), "{e}");
            rt.block_on(wake(&r.id, "mail"))
                .expect("mail wakes what cel put back");
            assert_eq!(receipt::load(&r.id).unwrap().state, State::Running);
        });
    }
}
