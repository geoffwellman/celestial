//! `cel sandbox offload`: the sandbox half of `cel box offload`
//! (lib/offload.sh decides; docs/sandboxes.md "Offloading heavy work").
//!
//! * [`check`]: may this repo's heavy command go to a sandbox of `provider`
//!   now? Not when the provider is not set up, the month's paid spend is at
//!   its ceiling, the workspace turned sandboxes off, the owner stopped
//!   the repo's sandbox (a sandbox he stops stays stopped, and a stop its
//!   provider made on its own counts as his unless it is this host's limit:
//!   a lifetime timeout, or an offload's idle moment), or there is no live one and
//!   no snapshot to make one from.
//! * [`run`]: ONE SANDBOX PER REPOSITORY, not per worktree: the sandbox is
//!   keyed on the repository's main checkout ([`host_repo`]), whichever of
//!   its worktrees asks. It is used again while it lives: a running one at
//!   once, one this host stopped resumed. One its provider says it deleted
//!   is recorded as lost and a new one made; offloads of one repo take turns
//!   to do so, so two at once make one. The worktree's commit goes in as a
//!   git bundle of what the sandbox lacks - never a token - and is checked
//!   out in the worktree's own checkout folder in the sandbox (named by a
//!   short hash of its path, so no worktree sees another's files, and its
//!   ignored build output is kept for its next run). Runs take turns on a
//!   lock in the sandbox: a run that finds another under way waits for it,
//!   and that wait is not part of its `--timeout`, which starts when the
//!   command does. A run that never got its turn never starts. Before a
//!   run, the least recently used other checkouts go while more than three
//!   remain or less than 5 GiB is free. The command's output comes back as
//!   it is written, then its exit code and the named artifacts. A run that
//!   ends with no other run holding the sandbox stops it at once (this
//!   host's own idle stop), so the next run resumes it; a hold keeps the
//!   reaper's idle stop off while a run is in progress. A sandbox used again
//!   whose snapshot is not the one `--image` names, or not the installed
//!   image recipe's, is said in one line ([`image_note`]).
//! * [`record`]: a run kept on this box, booked with its reason.
//!
//! Each read of the output brings back at most 1 MiB of each stream.
//!
//! Every run is one ledger row with the deciding reason and its paid time
//! (`ledger::Run`). The run's compute is paid by its runner (the agent that
//! ran it, its hold says so while it runs: `reaper::payer`); what the sandbox
//! costs between runs (idle time, a stop's tail) is paid by the sandbox's
//! owner, whoever made it or ran last. A run that ends with no other run
//! holding the sandbox stops it, so the stop's tail is between runs.

use serde::Serialize;
use std::collections::HashSet;
use std::io::Write;
use std::path::Path;
use std::time::{Duration, Instant};

use crate::provider::{deadline, Any, END_MARGIN};
use crate::receipt::{self, Receipt, State};
use crate::{agentlife, bail, ledger, reaper, spend, util, Error, Result};

pub const PURPOSE: &str = "offload";

/// A sandbox lives this long (minutes) past its last use: its receipt's end
/// and, moved with it, its provider's.
const TTL_MIN: u64 = 24 * 60;
/// A run's receipt and provider end cover its wait and its command, and this
/// much more (seconds).
const TAIL_SECS: u64 = 15 * 60;
/// What the sandbox's own setup may take beyond the wait and the command
/// (seconds): the checkout, and the clearing of other checkouts.
const SETUP_SECS: u64 = 900;
/// Prepares `/cel` (the sandbox's git store) and says whether it holds the
/// commit (`have`) or else which shipped commits it holds, newest first.
/// The store is bare, so every git call names it (`--git-dir`): a git with
/// `safe.bareRepository=explicit` refuses to find one from its folder.
/// Runs that start together all come here first, so the store is made under
/// a name of its own and renamed: no run sees half of one, and the run that
/// comes second drops its own.
const PREP_SH: &str = r#"mkdir -p runs in || exit 2
if [ ! -d repo.git ]; then
  t=$(mktemp -d repo.XXXXXX) && git init -q --bare "$t" || exit 2
  mv -T "$t" repo.git 2>/dev/null || rm -rf "$t"
  [ -d repo.git ] || exit 2
fi
if git --git-dir=repo.git cat-file -e "$1^{commit}" 2>/dev/null; then echo have; exit 0; fi
git --git-dir=repo.git for-each-ref --count=50 --sort=-committerdate --format='%(objectname)' refs/cel/"#;

/// Takes a bundle's HEAD into the store as refs/cel/<commit> and names it.
/// One at a time: git refuses a ref that another fetch is writing.
const FETCH_SH: &str = r#"exec 9>store.lock || exit 1
if command -v flock >/dev/null 2>&1; then flock 9 || exit 1; fi
git --git-dir=repo.git fetch -q "in/$1" "+HEAD:refs/cel/$2" 9>&- || exit 1
rm -f "in/$1"
git --git-dir=repo.git rev-parse --verify -q "refs/cel/$2^{commit}""#;

/// One run: `run.sh <run dir> <commit> <subdir> <checkout> <seconds> <argv...>`,
/// from `/cel`. The checkout is this worktree's folder. Waiting for another
/// run takes no part of `<seconds>`, which bounds the wait and then the command
/// (`timeout`), and the command's own seconds are written to `took`. A
/// failure before the command starts says `cel-offload: ...` and exits 125;
/// a run that gave up its turn never starts. Before a run the least recently
/// used other checkouts go while more than three folders remain, counting
/// this one, or less than 5 GiB is free (`df -Pk`, KiB). The command does not
/// keep the lock (`9>&-`): a process it leaves behind does not hold the next
/// run. `rc` 124 is the command's own when it returned that, and the run is
/// said to have run past its timeout only when it ran that long.
const RUN_SH: &str = r#"top=$(pwd) d=$1 c=$2 sub=$3 w=$4 secs=$5
shift 5
say() { printf 'cel-offload: %s\n' "$*" >&2; exit 125; }
exec 9>work.lock || say "cannot open work.lock"
if command -v flock >/dev/null 2>&1 && ! flock -n 9; then
  : >"$top/$d/queued"
  if ! flock -w "$secs" 9; then
    rm -f "$top/$d/queued"
    say "gave up after ${secs}s waiting for another run of this repo: it did not run"
  fi
  rm -f "$top/$d/queued"
fi
mkdir -p used && touch "used/$w" || say "cannot record the checkout's use"
for f in $(ls -tr used); do
  [ "$f" = "$w" ] && continue
  others=$(ls -d work-* 2>/dev/null | grep -vxc "$w")
  free=$(df -Pk . | awk 'NR == 2 { print $4 }')
  [ "$others" -le 2 ] && [ "$free" -ge 5242880 ] && break
  rm -rf -- "$f" "used/$f"
done
[ -d "$w/.git" ] || git clone -q --shared --no-checkout repo.git "$w" || say "cannot make the checkout"
git -C "$w" checkout -q --force --detach "$c" || say "cannot check out $c"
git -C "$w" clean -q -ffd || say "cannot clean the checkout"
cd "$w/$sub" || say "no folder $sub in the checkout"
: >"$top/$d/started"
t=$(date +%s%N)
timeout -k 10 "$secs" "$@" >"$top/$d/out" 2>"$top/$d/err" </dev/null 9>&-
rc=$?
ran=$(( $(date +%s%N) - t ))
echo $(( ran / 1000000000 )) >"$top/$d/took"
[ "$rc" -eq 124 ] && [ "$ran" -ge $(( secs * 1000000000 )) ] && echo "cel-offload: ran past its ${secs}s timeout and was stopped" >>"$top/$d/err"
cd "$top/$w" || exit "$rc"
while IFS= read -r a; do
  [ -n "$a" ] && [ -f "$a" ] || continue
  mkdir -p "$top/$d/art/$(dirname "$a")" && cp -p "$a" "$top/$d/art/$a"
done <"$top/$d/artifacts"
exit "$rc""#;

/// The first line says whether the run is queued for another run of the repo
/// to end (`queued`, else empty); then the output written since offsets `$2`
/// (stdout) and `$3` (stderr), at most a chunk of each, base64 so no byte is
/// lost on the way.
const FOLLOW_SH: &str = r#"if [ -e "runs/$1/queued" ]; then echo queued; else echo; fi
tail -c +$(($2 + 1)) "runs/$1/out" 2>/dev/null | head -c 1048576 | base64 | tr -d '\n'
tail -c +$(($3 + 1)) "runs/$1/err" 2>/dev/null | head -c 1048576 | base64 | tr -d '\n' >&2"#;

fn sh(script: &str, args: &[&str]) -> Vec<String> {
    let mut v = vec![
        "sh".to_string(),
        "-c".into(),
        script.into(),
        "cel-offload".into(),
    ];
    v.extend(args.iter().map(|s| s.to_string()));
    v
}

/// The repository's main checkout, whichever worktree of it `worktree` is:
/// the parent of the `.git` folder git names as the common dir of every
/// worktree (`--git-common-dir`), or that common dir itself for a bare
/// repository. The repo's one sandbox is keyed on it.
pub fn host_repo(worktree: &str) -> Result<String> {
    let common = crate::cli::git_out(
        Path::new(worktree),
        &["rev-parse", "--path-format=absolute", "--git-common-dir"],
    )?;
    let common = Path::new(&common);
    let main = if common.file_name().and_then(|n| n.to_str()) == Some(".git") {
        common.parent().unwrap_or(common)
    } else {
        common
    };
    Ok(std::fs::canonicalize(main)
        .unwrap_or_else(|_| main.to_path_buf())
        .display()
        .to_string())
}

/// The checkout folder a worktree has in the sandbox: `work-` and a short
/// hash of its path, so the sandbox names no path and each worktree has one.
fn checkout_name(worktree: &str) -> String {
    format!("work-{}", &util::sha256_hex(worktree.as_bytes())[..12])
}

pub struct Check {
    pub ok: bool,
    pub why: String,
    /// The repo's sandbox to use: running, or stopped by this host's idle stop.
    pub sandbox: Option<Receipt>,
    /// The repo's sandboxes recorded live that their provider says it deleted.
    pub deleted: Vec<String>,
}

fn no(why: impl Into<String>) -> Result<Check> {
    Ok(Check {
        ok: false,
        why: why.into(),
        sandbox: None,
        deleted: Vec::new(),
    })
}

/// The provider's own word for a sandbox it no longer has (Daytona v2, and the
/// API before it). It is never coming back, so it can only be replaced. One
/// still on its way out, or that the provider cannot be asked about, is not.
fn is_deleted(word: &str) -> bool {
    matches!(word, "deleted" | "destroyed")
}

/// This repo's turn to choose, make or stop its sandbox, held until dropped: a
/// second offload at the same moment waits, and then finds the one the first
/// made. `repo` is the main checkout ([`host_repo`]).
fn turn(provider: &str, repo: &str) -> Result<std::fs::File> {
    let dir = crate::paths::receipts();
    std::fs::create_dir_all(&dir)?;
    let key = util::sha256_hex(format!("{provider}\0{repo}").as_bytes());
    let f = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(format!("offload-{}.lock", &key[..16])))?;
    if f.try_lock().is_err() {
        eprintln!("cel box offload: another offload of this repo is choosing its sandbox - waiting for it");
        f.lock()?;
    }
    Ok(f)
}

/// The repo's live offload sandboxes of `provider`, newest first. `repo` is
/// the main checkout ([`host_repo`]).
fn sandboxes(provider: &str, repo: &str) -> Vec<Receipt> {
    let mut v: Vec<Receipt> = receipt::all()
        .0
        .into_iter()
        .filter(|r| {
            r.purpose == PURPOSE
                && r.provider == provider
                && r.state.live()
                && r.life.host_repo.as_deref() == Some(repo)
        })
        .collect();
    v.sort_by(|a, b| b.created_at.cmp(&a.created_at).then(b.id.cmp(&a.id)));
    v
}

/// [`check`] as the `offload check` command asks it, under the repo's turn: a
/// stop of its sandbox another run has in flight is waited for, so the answer
/// is about the sandbox once it has stopped.
pub async fn check_under_turn(
    provider: &str,
    worktree: &str,
    workspace: &str,
    image: Option<&str>,
) -> Result<Check> {
    let _turn = match host_repo(worktree) {
        Ok(repo) => match turn(provider, &repo) {
            Ok(t) => Some(t),
            Err(e) => return no(e.0),
        },
        Err(_) => None,
    };
    check(provider, worktree, workspace, image).await
}

/// `image` is the caller's `--image`: with no live sandbox to use, a new one
/// needs a snapshot to boot (`--image`, `CEL_SANDBOX_DAYTONA_IMAGE` or the
/// pushed one), and with none the work stays here, said so. `worktree` is
/// the worktree asking; its repository's one sandbox is the one used.
pub async fn check(
    provider: &str,
    worktree: &str,
    workspace: &str,
    image: Option<&str>,
) -> Result<Check> {
    match provider {
        "daytona" if !crate::daytona::configured().unwrap_or(true) => {
            return no(format!(
                "Daytona is not configured (no DAYTONA_V2_API_KEY or DAYTONA_API_KEY in {}; docs/sandboxes.md \"Setting up Daytona\")",
                crate::daytona::key_file().display()
            ))
        }
        "daytona" | "fake" => {}
        "local-docker" => return no("local-docker runs on this box, which is what offloading spares"),
        p => return no(format!("{p:?} is not a provider work is offloaded to (daytona)")),
    }
    let p = match Any::open(provider) {
        Ok(p) => p,
        Err(e) => return no(format!("{provider} cannot be used: {e}")),
    };
    let repo = match host_repo(worktree) {
        Ok(r) => r,
        Err(e) => return no(format!("{worktree} is not in a git repository: {e}")),
    };
    if let Err(e) = crate::cli::workspace_allows(workspace, provider) {
        return no(e.0);
    }
    if let Err(e) = spend::admit(&p, "offloading") {
        return no(e.0);
    }
    let now = util::now();
    let (mut running, mut stopped, mut deleted) = (None, None, Vec::new());
    for r in sandboxes(provider, &repo) {
        if agentlife::owner_stopped(&r) {
            return no(agentlife::owner_stop_text(&r));
        }
        let Some(pid) = r.provider_id.clone() else {
            continue;
        };
        if !matches!(r.state, State::Running | State::Stopped) || now + 60 >= r.expires_at {
            continue;
        }
        // Asked through the API that made it (a v0 sandbox stays on v0).
        let i = match async { Any::of(&r)?.status(&pid).await }.await {
            Ok(i) => i,
            Err(e) => {
                return no(format!(
                    "the repo's sandbox {} could not be asked about at {provider} ({e}): it is not used",
                    r.id
                ))
            }
        };
        // The provider's own word: Daytona folds `stopping` and `archived`
        // into `stopped`, and only a plain stop is resumed.
        let word = i.native.as_deref().unwrap_or(&i.state);
        if is_deleted(word) {
            deleted.push(r.id);
            continue;
        }
        match (r.state, i.state.as_str()) {
            (State::Running, "running") => {
                if running.is_none() {
                    running = Some(r);
                }
            }
            // Stopped at its provider while its receipt says running: its
            // provider's own stop, which is the owner's - unless it is a limit
            // this host set (its lifetime timeout, or an offload's idle moment),
            // which leaves it stopped like one of ours, to resume. One still
            // stopping may be this host's own stop under way, so it is only not
            // used.
            (State::Running, "stopped") if word != "stopping" => {
                let Some(x) = reaper::record_provider_stop(&r.id, provider, &i, now, true)? else {
                    return no(format!(
                        "the repo's sandbox {} is being stopped by this host: it is not used until that stop is recorded",
                        r.id
                    ));
                };
                if !(i.lifetime_stop || i.idle_stop) {
                    return no(agentlife::owner_stop_text(&x));
                }
                if stopped.is_none() {
                    stopped = Some(x);
                }
            }
            (State::Stopped, "stopped") if word == "stopped" => {
                if stopped.is_none() {
                    stopped = Some(r);
                }
            }
            _ => {
                return no(format!(
                    "the repo's sandbox {} is {word} at {provider} while its receipt says {}: it is neither used nor resumed until it is plainly running or stopped",
                    r.id,
                    r.state.as_str()
                ))
            }
        }
    }
    let sandbox = running.or(stopped);
    if sandbox.is_none() {
        if let Err(e) = crate::cli::boot_image(image.map(String::from), &p, PURPOSE) {
            return no(e.0);
        }
    }
    Ok(Check {
        ok: true,
        why: String::new(),
        sandbox,
        deleted,
    })
}

pub struct Opts<'a> {
    pub provider: &'a str,
    pub repo: &'a Path,
    pub subdir: &'a str,
    pub owner: &'a str,
    pub workspace: &'a str,
    pub why: &'a str,
    pub what: &'a str,
    pub argv: &'a [String],
    pub artifacts: &'a [String],
    pub artifact_to: &'a Path,
    /// The command's own time limit, from the moment it starts in the sandbox.
    pub timeout: Duration,
    pub image: Option<String>,
}

/// What a run came to (`run --report`).
#[derive(Debug, Default, Serialize)]
pub struct Outcome {
    /// The command started in the sandbox. False: nothing ran there, so it
    /// may run here instead.
    pub started: bool,
    pub sandbox: Option<String>,
    pub commit: String,
    pub exit: Option<i64>,
    pub usd: f64,
    /// Seconds the command ran in the sandbox (not the wait for another run).
    pub took: u64,
    pub error: Option<String>,
}

impl Outcome {
    /// The command's exit code; 124 when it ran out of time, 125 when it
    /// did not run or its end was not seen.
    pub fn code(&self) -> i32 {
        match self.exit {
            Some(e) if (0..=255).contains(&e) => e as i32,
            Some(_) => 1,
            None if self.error.as_deref().is_some_and(|e| e.contains("timeout")) => 124,
            None => 125,
        }
    }
}

pub async fn run(o: &Opts<'_>) -> Outcome {
    let mut out = Outcome::default();
    if let Err(e) = run_in(o, &mut out).await {
        out.error = Some(e.0);
    }
    out
}

/// What to say, in one line, of the image a sandbox used again was made
/// from: `--image` names another, or (on Daytona) it is not the installed
/// image recipe's. Nothing when it is the one a new sandbox would boot.
fn image_note(r: &Receipt, provider: &str, asked: Option<&str>) -> Option<String> {
    use crate::daytona::{image, Api};
    let has = r.life.image.as_deref();
    let gone = format!(
        "destroy this one first (it holds only build output): cel sandbox destroy {} --discard",
        r.id
    );
    if let Some(a) = asked.filter(|a| Some(*a) != has) {
        return Some(format!(
            "--image {a} is not booted: the repo's sandbox {} ({}) is used while it lives. To boot {a}, {gone}",
            r.id,
            match has {
                Some(h) => format!("made from {h}"),
                None => "made from its provider's default image".into(),
            }
        ));
    }
    if provider != "daytona" {
        return None;
    }
    let has = has?;
    let api = Api::of(r).ok()?;
    let line = image::behind(api, has)?;
    let what = match api {
        Api::V0 => "snapshot",
        Api::V2 => "image",
    };
    match image::recipe() {
        // The installed recipe's image is the default already (on the API
        // that made the sandbox): only this sandbox is behind it.
        Ok((want, _)) if image::default_name(api).as_deref() == Some(want.as_str()) => Some(format!(
            "the repo's sandbox {} was made from {what} {has}, not the installed image recipe's {want}, which new sandboxes boot. To move this repo to it, {gone}",
            r.id
        )),
        _ => Some(line),
    }
}

/// `repo` is the main checkout ([`host_repo`]) the run is for.
async fn run_in(o: &Opts<'_>, out: &mut Outcome) -> Result<()> {
    let worktree = o.repo.display().to_string();
    out.commit = crate::cli::git_out(o.repo, &["rev-parse", "--verify", "HEAD^{commit}"])?;
    let repo = host_repo(&worktree)?;
    let turn = turn(o.provider, &repo)?;
    let c = check(o.provider, &worktree, o.workspace, o.image.as_deref()).await?;
    if !c.ok {
        bail!("{}", c.why);
    }
    for id in &c.deleted {
        receipt::update(id, |x| {
            if matches!(x.state, State::Running | State::Stopped) {
                x.state = State::Lost;
                x.note = Some(format!("deleted at {}", o.provider));
            }
            Ok(())
        })?;
        eprintln!(
            "cel box offload: {} deleted the repo's sandbox {id}: it is recorded as lost, and not used again",
            o.provider
        );
    }
    let mut parts = Parts::default();
    let secs = o.timeout.as_secs().max(1);
    let r = match c.sandbox {
        Some(r) if r.state == State::Running => {
            eprintln!(
                "cel box offload: using the repo's warm sandbox {} ({})",
                r.id, o.provider
            );
            if let Some(n) = image_note(&r, o.provider, o.image.as_deref()) {
                eprintln!("cel box offload: {n}");
            }
            // What it cost before this run is not this run's: it is booked to
            // whoever holds the sandbox now, or else to its owner.
            if let Some(pid) = &r.provider_id {
                if let Err(e) = reaper::record_cost(&Any::of(&r)?, &r, pid).await {
                    eprintln!("cel box offload: its cost so far was not booked: {e}");
                }
            }
            r
        }
        Some(r) => {
            eprintln!(
                "cel box offload: resuming the repo's sandbox {} ({}), stopped since its last run",
                r.id, o.provider
            );
            if let Some(n) = image_note(&r, o.provider, o.image.as_deref()) {
                eprintln!("cel box offload: {n}");
            }
            let t = Instant::now();
            let p = Any::of(&r)?;
            spend::admit(&p, "resume")?;
            // What it cost since its last booking, its stop's tail included, is
            // the time between runs: booked before this run holds it, to its owner.
            if let Some(pid) = &r.provider_id {
                if let Err(e) = reaper::record_cost(&p, &r, pid).await {
                    eprintln!("cel box offload: its cost so far was not booked: {e}");
                }
            }
            let pid = r.provider_id.clone().unwrap_or_default();
            let r = agentlife::resume(&p, &r, &pid, PURPOSE, false).await?;
            parts.make = t.elapsed().as_secs();
            r
        }
        None => {
            let t = Instant::now();
            // Its life covers the wait and the command, and a day past its last use.
            let ttl = TTL_MIN.max((2 * secs + TAIL_SECS).div_ceil(60));
            let (r, _) = crate::cli::make_offload(
                o.provider,
                o.owner,
                o.workspace,
                ttl,
                agentlife::idle_stop_secs().div_ceil(60),
                o.image.clone(),
                &repo,
            )
            .await?;
            eprintln!(
                "cel box offload: made sandbox {} ({}) for {repo}",
                r.id, o.provider
            );
            parts.make = t.elapsed().as_secs();
            r
        }
    };
    // The hold is taken before the turn is given up: a run ending meanwhile
    // sees it, so it does not stop the sandbox under this run.
    let p = Any::of(&r)?;
    let Some(pid) = r.provider_id.clone() else {
        bail!("sandbox {} has no provider id", r.id);
    };
    let hold = agentlife::run_hold(&r.id, o.owner, o.workspace)?;
    drop(turn);
    out.sandbox = Some(r.id.clone());
    // Every later call goes to the provider, and the API, that made it.
    let res = use_sandbox(o, out, &repo, &p, &pid, &r, &mut parts).await;
    drop(hold);
    stop_when_unused(&p, o.provider, &repo, &r.id, &pid).await;
    res?;
    let exit = out.exit.unwrap_or(-1);
    let today = repo_today(&repo).unwrap_or_else(|e| {
        eprintln!("cel box offload: this repo's cost today was not read: {e}");
        0.0
    });
    eprintln!(
        "cel box offload: exit {exit} after {}s in sandbox {} ({}), USD {:.4}; this repo today: USD {today:.2}",
        out.took, r.id, o.provider, out.usd
    );
    Ok(())
}

/// The paid time of a run, in seconds, as its ledger row says it.
#[derive(Default)]
struct Parts {
    make: u64,
    ship: u64,
    wait: u64,
}

/// The run itself, from the sandbox's end of life to the ledger row: the
/// commit shipped, the command started and followed, its artifacts brought
/// back, its checkout's use noted. Sets what `out` says of it.
async fn use_sandbox(
    o: &Opts<'_>,
    out: &mut Outcome,
    repo: &str,
    p: &Any,
    pid: &str,
    r: &Receipt,
    parts: &mut Parts,
) -> Result<()> {
    let secs = o.timeout.as_secs().max(1);
    keep_until(
        p,
        o.provider,
        &r.id,
        pid,
        util::now() + 2 * secs + TAIL_SECS,
    )
    .await?;
    let t = Instant::now();
    let commit = ship(p, pid, o.repo, &out.commit).await?;
    parts.ship = t.elapsed().as_secs();
    out.commit = commit.clone();
    let id = format!("r{}", util::random_hex(6)?);
    let dir = format!("runs/{id}");
    let mut list = o.artifacts.join("\n");
    list.push('\n');
    p.put(
        pid,
        &format!("/cel/{dir}/artifacts"),
        list.as_bytes(),
        0o644,
    )
    .await?;
    p.put(pid, &format!("/cel/{dir}/run.sh"), RUN_SH.as_bytes(), 0o644)
        .await?;
    let mut argv = vec![
        "sh".to_string(),
        format!("{dir}/run.sh"),
        dir.clone(),
        commit.clone(),
        o.subdir.to_string(),
        checkout_name(&o.repo.display().to_string()),
        secs.to_string(),
    ];
    argv.extend(o.argv.iter().cloned());

    // Waiting for another run takes none of the command's time: the exec
    // covers the wait, the command and the setup, each with its bound.
    let budget = Duration::from_secs(2 * secs + SETUP_SECS);
    let t0 = Instant::now();
    let (res, waited) = follow(p, pid, &r.id, &id, &argv, budget).await;
    parts.wait = waited.map_or(0, |w| w.as_secs());
    let took = p
        .get(pid, &format!("/cel/{dir}/took"), 64)
        .await
        .ok()
        .and_then(|b| String::from_utf8_lossy(&b).trim().parse::<u64>().ok());
    out.took = took.unwrap_or_else(|| {
        t0.elapsed()
            .saturating_sub(waited.unwrap_or_default())
            .as_secs()
    });
    let exit = match res {
        Ok(x) if x.exit == 125 && x.stderr.contains("cel-offload: ") => {
            let why = x
                .stderr
                .lines()
                .find_map(|l| l.strip_prefix("cel-offload: "))
                .unwrap_or("")
                .to_string();
            bail!("the sandbox could not start it: {why}");
        }
        Ok(x) => {
            out.started = true;
            out.exit = Some(x.exit);
            x.exit
        }
        Err(e) => {
            // Its end was not seen: it may have run, so it is not run again.
            out.started = true;
            out.error = Some(e.0);
            -1
        }
    };

    for a in o.artifacts {
        let src = format!("/cel/{dir}/art/{a}");
        match p.get_if_any(pid, &src, crate::cli::RESULT_MAX).await {
            Ok(Some(b)) => {
                let f = o.artifact_to.join(a);
                let wrote = f
                    .parent()
                    .map_or(Ok(()), std::fs::create_dir_all)
                    .and_then(|_| std::fs::write(&f, b));
                match wrote {
                    Ok(()) => eprintln!("cel box offload: artifact {a} -> {}", f.display()),
                    Err(e) => eprintln!(
                        "cel box offload: artifact {a} could not be written to {}: {e}",
                        f.display()
                    ),
                }
            }
            Ok(None) => eprintln!("cel box offload: artifact {a}: the run made none"),
            Err(e) => eprintln!("cel box offload: artifact {a} was not brought back: {e}"),
        }
    }
    let _ = p
        .exec(pid, &sh(r#"rm -rf "runs/$1""#, &[&id]), "/cel", deadline())
        .await;
    keep_until(p, o.provider, &r.id, pid, util::now() + TTL_MIN * 60).await?;
    let row = ledger::Run {
        place: "sandbox".into(),
        why: o.why.into(),
        what: o.what.into(),
        repo: repo.into(),
        commit,
        exit,
        took: out.took,
        make_secs: Some(parts.make),
        ship_secs: Some(parts.ship),
        wait_secs: Some(parts.wait),
    };
    out.usd = book(p, r, pid, (o.owner, o.workspace), row).await;
    Ok(())
}

/// Keeps the sandbox's end of life at `until` or later, here; its provider's
/// own end of life, the backstop if this host is gone, follows it (END_MARGIN
/// past it). A provider that cannot move it is said, not an error.
async fn keep_until(p: &Any, provider: &str, id: &str, pid: &str, until: u64) -> Result<()> {
    let before = receipt::load(id)?.expires_at;
    receipt::update(id, |x| {
        x.expires_at = x.expires_at.max(until);
        x.last_active_at = util::now();
        Ok(())
    })?;
    if before < until {
        if let Err(e) = p.set_end(pid, until + END_MARGIN).await {
            eprintln!("cel box offload: {provider}'s own end of life was not moved: {e}");
        }
    }
    Ok(())
}

/// A run that ends with no other run holding the repo's sandbox stops it now,
/// as this host's own idle stop, so the next run resumes it. This is under the
/// repo's turn and after the holds are read again: a run starting meanwhile
/// either finds it running with its hold counted, or waits for the turn and
/// resumes it. A stop that fails is said in one line; the reaper's idle stop
/// is the fallback. Changes no exit code.
async fn stop_when_unused(p: &Any, provider: &str, repo: &str, id: &str, pid: &str) {
    let fallback = |why: String| {
        eprintln!(
            "cel box offload: sandbox {id} was not stopped when its run ended ({why}): the reaper's idle stop is the fallback"
        )
    };
    let turn = match turn(provider, repo) {
        Ok(t) => t,
        Err(e) => return fallback(e.0),
    };
    let r = match receipt::load(id) {
        Ok(r) => r,
        Err(e) => return fallback(e.0),
    };
    if r.state == State::Running && !r.life.holds.iter().any(agentlife::alive) {
        if let Err(e) = reaper::host_stop_if_running(
            p,
            &r,
            pid,
            "stopped when its offload run ended (by cel box offload)",
        )
        .await
        {
            fallback(e.0);
        }
    }
    drop(turn);
}

/// What the repo's offload sandboxes have cost today (UTC): every charge of
/// theirs in the ledger since midnight, idle time included.
fn repo_today(repo: &str) -> Result<f64> {
    let ids: HashSet<String> = receipt::all()
        .0
        .into_iter()
        .filter(|r| r.purpose == PURPOSE && r.life.host_repo.as_deref() == Some(repo))
        .map(|r| r.id)
        .collect();
    let day = util::now() / 86_400 * 86_400;
    Ok(ledger::read_all()?
        .iter()
        .filter(|e| e.ts >= day && ids.contains(&e.sandbox))
        .map(|e| e.usd)
        .sum())
}

/// The commit in the sandbox's store, shipped as a bundle of what it lacks.
/// HEAD is what is bundled: if it moved since `commit` was read, the newer
/// commit is what runs, and that is said.
async fn ship(p: &Any, pid: &str, repo: &Path, commit: &str) -> Result<String> {
    let o = p
        .exec(pid, &sh(PREP_SH, &[commit]), "/cel", deadline())
        .await?;
    if o.exit != 0 {
        bail!(
            "the sandbox's git store could not be read: {}",
            o.stderr.trim()
        );
    }
    if o.stdout.trim() == "have" {
        return Ok(commit.into());
    }
    let bases: Vec<String> = o
        .stdout
        .lines()
        .map(str::trim)
        .filter(|s| s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        .filter(|s| {
            crate::cli::git_out(repo, &["cat-file", "-e", &format!("{s}^{{commit}}")]).is_ok()
        })
        .map(|s| format!("^{s}"))
        .collect();
    let name = format!("{}.bundle", util::random_hex(6)?);
    let tmp = std::env::temp_dir().join(format!("cel-offload-{}-{name}", std::process::id()));
    let file = tmp.display().to_string();
    let bundle = |bases: &[String]| {
        let mut args = vec!["bundle", "create", "-q", file.as_str(), "HEAD"];
        args.extend(bases.iter().map(String::as_str));
        crate::cli::git_out(repo, &args)
    };
    if bundle(&bases).is_err() {
        bundle(&[])?;
    }
    let heads = crate::cli::git_out(repo, &["bundle", "list-heads", &file]);
    let data = std::fs::read(&tmp);
    let _ = std::fs::remove_file(&tmp);
    let shipped = heads?
        .split_whitespace()
        .next()
        .map(String::from)
        .ok_or_else(|| Error::new("the bundle names no commit"))?;
    p.put(pid, &format!("/cel/in/{name}"), &data?, 0o644)
        .await?;
    let f = p
        .exec(
            pid,
            &sh(FETCH_SH, &[&name, &shipped]),
            "/cel",
            Duration::from_secs(600),
        )
        .await?;
    if f.exit != 0 || f.stdout.trim() != shipped {
        bail!(
            "commit {shipped} did not reach the sandbox: {}",
            f.stderr.trim()
        );
    }
    if shipped != commit {
        eprintln!(
            "cel box offload: HEAD moved to {shipped} while it was shipped: that is what runs"
        );
    }
    Ok(shipped)
}

/// `1m5s`, `45s`: how long a wait was.
fn span(d: Duration) -> String {
    let s = d.as_secs();
    if s >= 60 {
        format!("{}m{}s", s / 60, s % 60)
    } else {
        format!("{s}s")
    }
}

/// The wait for another run of the repo, as the host's polls of the sandbox
/// see it: said once when it begins, and once with its length when it ends.
#[derive(Default)]
struct Wait {
    since: Option<Instant>,
    ended: Option<Duration>,
}

impl Wait {
    fn see(&mut self, queued: bool) {
        if self.ended.is_some() {
            return;
        }
        match (queued, self.since) {
            (true, None) => {
                self.since = Some(Instant::now());
                eprintln!(
                    "cel box offload: waiting for another run of this repo in its sandbox (one run at a time there)"
                );
            }
            (false, Some(s)) => self.end(s),
            _ => {}
        }
    }

    fn end(&mut self, since: Instant) {
        let w = since.elapsed();
        self.ended = Some(w);
        eprintln!(
            "cel box offload: waited {} for another run of this repo",
            span(w)
        );
    }

    /// The run is over: a wait that began and was not seen to end ends now.
    fn finish(&mut self) {
        if let (None, Some(s)) = (self.ended, self.since) {
            self.end(s);
        }
    }
}

/// Runs the command, writing its output here as the sandbox writes it: each
/// poll reads what is new of its two streams. Every minute the sandbox is
/// marked in use, here and at its provider. Returns the command's result and
/// how long the run waited for another run of the repo.
async fn follow(
    p: &Any,
    pid: &str,
    sbx: &str,
    run: &str,
    argv: &[String],
    budget: Duration,
) -> (Result<crate::provider::ExecOut>, Option<Duration>) {
    let poll = Duration::from_millis(
        std::env::var("CEL_OFFLOAD_POLL_MS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(1000),
    );
    let main = p.exec(pid, argv, "/cel", budget);
    tokio::pin!(main);
    let (mut at, mut touched) = ((0u64, 0u64), Instant::now());
    let mut wait = Wait::default();
    let res = loop {
        tokio::select! {
            r = &mut main => break r,
            _ = tokio::time::sleep(poll) => {
                if let Ok((_, queued)) = read_new(p, pid, run, &mut at).await {
                    wait.see(queued);
                }
                if touched.elapsed() >= Duration::from_secs(60) {
                    touched = Instant::now();
                    let _ = receipt::update(sbx, |x| { x.last_active_at = util::now(); Ok(()) });
                    let _ = p.refresh_activity(pid).await;
                }
            }
        }
    };
    // The rest of its output, to the end.
    let mut tries = 0;
    loop {
        match read_new(p, pid, run, &mut at).await {
            Ok((0, _)) => break,
            Ok((_, queued)) => {
                wait.see(queued);
                tries = 0;
            }
            Err(e) => {
                tries += 1;
                if tries >= 3 {
                    eprintln!("cel box offload: the rest of its output could not be read: {e}");
                    break;
                }
            }
        }
    }
    wait.finish();
    (res, wait.ended)
}

/// Writes what is new of the run's stdout and stderr. Returns the bytes it
/// got, and whether the run is queued for another run of the repo to end.
async fn read_new(p: &Any, pid: &str, run: &str, at: &mut (u64, u64)) -> Result<(u64, bool)> {
    let o = p
        .exec(
            pid,
            &sh(FOLLOW_SH, &[run, &at.0.to_string(), &at.1.to_string()]),
            "/cel",
            Duration::from_secs(60),
        )
        .await?;
    let (state, body) = o
        .stdout
        .split_once('\n')
        .map_or(("", o.stdout.as_str()), |(s, b)| (s, b));
    let decode = |s: &str| {
        crate::docker::base64_decode(s.trim().as_bytes())
            .ok_or_else(|| Error::new("its output did not come back whole"))
    };
    let (out, err) = (decode(body)?, decode(&o.stderr)?);
    if !out.is_empty() {
        let mut w = std::io::stdout().lock();
        let _ = w.write_all(&out);
        let _ = w.flush();
    }
    if !err.is_empty() {
        let mut w = std::io::stderr().lock();
        let _ = w.write_all(&err);
        let _ = w.flush();
    }
    at.0 += out.len() as u64;
    at.1 += err.len() as u64;
    Ok(((out.len() + err.len()) as u64, state.trim() == "queued"))
}

/// The run's ledger row: its compute charge (what the sandbox cost since the
/// last booking, booked once under the ledger's lock), paid by the runner `by`
/// (owner and workspace), with the run on it; USD 0 when the provider could
/// not say, which the reaper's next booking makes up.
async fn book(p: &Any, r: &Receipt, pid: &str, by: (&str, &str), run: ledger::Run) -> f64 {
    let (cumulative, measured, rate) = match p.cost(pid).await {
        Ok(c) => (c.usd, c.measured_usd, c.usd_per_sec),
        Err(e) => {
            eprintln!("cel box offload: its cost could not be read ({e}): the reaper books it");
            (0.0, 0.0, 0.0)
        }
    };
    let mut e = ledger::Entry::new(&r.id, by.0, &r.provider, "compute", 0.0);
    e.workspace = Some(by.1.into());
    e.run = Some(run);
    let delta = match ledger::book_compute(e, cumulative, measured, rate, true) {
        Ok(d) => d,
        Err(e) => {
            eprintln!("cel box offload: the run was not booked: {e}");
            return 0.0;
        }
    };
    if delta > 0.0 {
        if let Err(e) = spend::notify() {
            eprintln!(
                "cel box offload: the spend notice was not sent (next booking tries again): {e}"
            );
        }
    }
    delta
}

/// A run kept on this box: one ledger row at USD 0, with its reason.
pub fn record(
    owner: &str,
    repo: &Path,
    why: &str,
    what: &str,
    exit: i64,
    took: u64,
) -> Result<ledger::Entry> {
    let mut e = ledger::Entry::new("-", owner, "here", PURPOSE, 0.0);
    e.run = Some(ledger::Run {
        place: "here".into(),
        why: why.into(),
        what: what.into(),
        repo: repo.display().to_string(),
        commit: crate::cli::git_out(repo, &["rev-parse", "--verify", "HEAD^{commit}"])
            .unwrap_or_default(),
        exit,
        took,
        ..ledger::Run::default()
    });
    ledger::append(&e)?;
    Ok(e)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_exit_code_is_the_commands_or_says_why_there_is_none() {
        let o = |exit, error: Option<&str>| Outcome {
            exit,
            error: error.map(String::from),
            ..Outcome::default()
        };
        assert_eq!(o(Some(3), None).code(), 3);
        assert_eq!(o(Some(300), None).code(), 1);
        assert_eq!(
            o(None, Some("command ran past its 60s timeout")).code(),
            124
        );
        assert_eq!(o(None, Some("Daytona is not configured")).code(), 125);
    }

    fn git(dir: &Path, args: &[&str]) {
        let ok = std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .status()
            .unwrap()
            .success();
        assert!(ok, "git {args:?} in {}", dir.display());
    }

    /// One sandbox per repository: every worktree of a repo, and the main
    /// checkout itself, name the same main checkout; a bare repo names itself.
    #[test]
    fn the_repo_is_its_main_checkout_whichever_worktree_asks() {
        let d = std::env::temp_dir().join(format!("cel-offload-host-{}", std::process::id()));
        let main = d.join("main");
        std::fs::create_dir_all(&main).unwrap();
        git(&main, &["init", "-q", "-b", "main"]);
        git(
            &main,
            &[
                "-c",
                "user.email=t@t",
                "-c",
                "user.name=t",
                "commit",
                "-q",
                "--allow-empty",
                "-m",
                "one",
            ],
        );
        let wt = d.join("wt");
        git(
            &main,
            &[
                "worktree",
                "add",
                "-q",
                "--detach",
                &wt.display().to_string(),
            ],
        );
        let want = std::fs::canonicalize(&main).unwrap().display().to_string();
        assert_eq!(host_repo(&wt.display().to_string()).unwrap(), want);
        assert_eq!(host_repo(&main.display().to_string()).unwrap(), want);
        let bare = d.join("bare.git");
        git(&d, &["init", "-q", "--bare", &bare.display().to_string()]);
        let want = std::fs::canonicalize(&bare).unwrap().display().to_string();
        assert_eq!(host_repo(&bare.display().to_string()).unwrap(), want);
        std::fs::remove_dir_all(d).unwrap();
    }

    /// A worktree's checkout folder in the sandbox names no part of its path,
    /// and two worktrees differ.
    #[test]
    fn a_checkout_folder_is_a_hash_of_the_worktree_not_its_path() {
        let a = checkout_name("/home/someone/ws/repo-a");
        let b = checkout_name("/home/someone/ws/repo-b");
        assert!(
            a.starts_with("work-") && a.len() == "work-".len() + 12,
            "{a}"
        );
        assert!(!a.contains("someone") && !a.contains('/'), "{a}");
        assert_ne!(a, b);
        assert_eq!(a, checkout_name("/home/someone/ws/repo-a"));
    }

    #[test]
    fn a_wait_is_said_in_minutes_and_seconds() {
        assert_eq!(span(Duration::from_secs(192)), "3m12s");
        assert_eq!(span(Duration::from_secs(45)), "45s");
    }
}
