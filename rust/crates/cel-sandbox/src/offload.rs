//! `cel sandbox offload`: the sandbox half of `cel box offload`
//! (lib/offload.sh decides; docs/sandboxes.md "Offloading heavy work").
//!
//! * [`check`]: may this repo's heavy command go to a sandbox of `provider`
//!   now? Not when the provider is not set up, the month's paid spend is at
//!   its ceiling, the workspace turned sandboxes off, the owner stopped
//!   the repo's sandbox (a sandbox he stops stays stopped, and a stop its
//!   provider made on its own counts as his), or there is no live one and
//!   no snapshot to make one from.
//! * [`run`]: one sandbox per repo (`purpose` `offload`, the repo its host
//!   checkout), used again while it lives: a running one at once, one this
//!   host stopped for idleness resumed. One its provider says it deleted
//!   (Daytona does that to an idle one, soon after its stop) is recorded as
//!   lost and a new one made; offloads of one repo take turns to do so, so
//!   two at once make one. The checkout's commit goes in as a
//!   git bundle of what the sandbox lacks - never a token - and is checked
//!   out in `/cel/work` (ignored build output kept, so builds are
//!   incremental); one run at a time there, by a lock in the sandbox. The
//!   command's output comes back as it is written, then its exit code and
//!   the named artifacts. A hold keeps the reaper's idle stop off while it
//!   runs; after it, the sandbox idle-stops (`sandbox.idle_stop_min`). A
//!   sandbox used again whose snapshot is not the one `--image` names, or
//!   not the installed image recipe's, is said in one line ([`image_note`]).
//! * [`record`]: a run kept on this box, booked with its reason.
//!
//! Each read of the output brings back at most 1 MiB of each stream.
//!
//! Every run is one ledger row with the deciding reason (`ledger::Run`).

use serde::Serialize;
use std::io::Write;
use std::path::Path;
use std::time::{Duration, Instant};

use crate::provider::{deadline, Any, END_MARGIN};
use crate::receipt::{self, Receipt, State};
use crate::{agentlife, bail, ledger, reaper, spend, util, Error, Result};

pub const PURPOSE: &str = "offload";

/// A sandbox lives at least this long (minutes), and past the end of the run
/// it is used for by this much (seconds).
const TTL_MIN: u64 = 120;
const TAIL_SECS: u64 = 15 * 60;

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

/// One run: `run.sh <run dir> <commit> <subdir> <argv...>`, from `/cel`. A
/// failure before the command starts says `cel-offload: ...` and exits 125.
const RUN_SH: &str = r#"top=$(pwd) d=$1 c=$2 sub=$3
shift 3
say() { printf 'cel-offload: %s\n' "$*" >&2; exit 125; }
exec 9>work.lock || say "cannot open work.lock"
if command -v flock >/dev/null 2>&1; then flock 9 || say "cannot lock the checkout"; fi
[ -d work/.git ] || git clone -q --shared --no-checkout repo.git work || say "cannot make the checkout"
git -C work checkout -q --force --detach "$c" || say "cannot check out $c"
git -C work clean -q -ffd || say "cannot clean the checkout"
cd "work/$sub" || say "no folder $sub in the checkout"
: >"$top/$d/started"
"$@" >"$top/$d/out" 2>"$top/$d/err" </dev/null
rc=$?
cd "$top/work" || exit "$rc"
while IFS= read -r a; do
  [ -n "$a" ] && [ -f "$a" ] || continue
  mkdir -p "$top/$d/art/$(dirname "$a")" && cp -p "$a" "$top/$d/art/$a"
done <"$top/$d/artifacts"
exit "$rc""#;

/// The output written since offsets `$2` (stdout) and `$3` (stderr), at
/// most a chunk of each, base64 so no byte is lost on the way.
const FOLLOW_SH: &str = r#"tail -c +$(($2 + 1)) "runs/$1/out" 2>/dev/null | head -c 1048576 | base64 | tr -d '\n'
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

/// This repo's turn to choose or make its sandbox, held until dropped: a second
/// offload at the same moment waits, and then finds the one the first made.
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

/// The repo's live offload sandboxes of `provider`, newest first.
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

/// `image` is the caller's `--image`: with no live sandbox to use, a new one
/// needs a snapshot to boot (`--image`, `CEL_SANDBOX_DAYTONA_IMAGE` or the
/// pushed one), and with none the work stays here, said so.
pub async fn check(
    provider: &str,
    repo: &str,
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
    if let Err(e) = crate::cli::workspace_allows(workspace, provider) {
        return no(e.0);
    }
    if let Err(e) = spend::admit(&p, "offloading") {
        return no(e.0);
    }
    let now = util::now();
    let (mut running, mut stopped, mut deleted) = (None, None, Vec::new());
    for r in sandboxes(provider, repo) {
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
            // provider's own stop, which is the owner's - unless at its own
            // lifetime timeout, a limit this host set, which leaves it
            // stopped like one of ours, to resume. One still stopping may be
            // this host's own stop under way, so it is only not used.
            (State::Running, "stopped") if word != "stopping" => {
                let Some(x) = reaper::record_provider_stop(&r.id, provider, &i, now, true)? else {
                    return no(format!(
                        "the repo's sandbox {} is being stopped by this host: it is not used until that stop is recorded",
                        r.id
                    ));
                };
                if !i.lifetime_stop {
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
    let t0 = Instant::now();
    if let Err(e) = run_in(o, &mut out).await {
        out.error = Some(e.0);
    }
    out.took = t0.elapsed().as_secs();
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

async fn run_in(o: &Opts<'_>, out: &mut Outcome) -> Result<()> {
    let repo = o.repo.display().to_string();
    out.commit = crate::cli::git_out(o.repo, &["rev-parse", "--verify", "HEAD^{commit}"])?;
    let turn = turn(o.provider, &repo)?;
    let c = check(o.provider, &repo, o.workspace, o.image.as_deref()).await?;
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
    let r = match c.sandbox {
        Some(r) if r.state == State::Running => {
            eprintln!(
                "cel box offload: using the repo's warm sandbox {} ({})",
                r.id, o.provider
            );
            if let Some(n) = image_note(&r, o.provider, o.image.as_deref()) {
                eprintln!("cel box offload: {n}");
            }
            // What it cost before this run is not this run's.
            if let Some(pid) = &r.provider_id {
                if let Err(e) = reaper::record_cost(&Any::of(&r)?, &r, pid).await {
                    eprintln!("cel box offload: its cost so far was not booked: {e}");
                }
            }
            r
        }
        Some(r) => {
            eprintln!(
                "cel box offload: resuming the repo's sandbox {} ({}), stopped while idle",
                r.id, o.provider
            );
            if let Some(n) = image_note(&r, o.provider, o.image.as_deref()) {
                eprintln!("cel box offload: {n}");
            }
            let p = Any::of(&r)?;
            spend::admit(&p, "resume")?;
            let pid = r.provider_id.clone().unwrap_or_default();
            agentlife::resume(&p, &r, &pid, PURPOSE, false).await?
        }
        None => {
            let ttl = TTL_MIN.max((o.timeout.as_secs() + TAIL_SECS).div_ceil(60));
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
            r
        }
    };
    drop(turn);
    out.sandbox = Some(r.id.clone());
    // Every later call goes to the provider, and the API, that made it.
    let p = Any::of(&r)?;
    let Some(pid) = r.provider_id.clone() else {
        bail!("sandbox {} has no provider id", r.id);
    };
    let _hold = agentlife::hold(&r.id, PURPOSE)?;
    // Its life covers the run, here and at its provider.
    let need = util::now() + o.timeout.as_secs() + TAIL_SECS;
    receipt::update(&r.id, |x| {
        x.expires_at = x.expires_at.max(need);
        x.last_active_at = util::now();
        Ok(())
    })?;
    if r.expires_at < need {
        if let Err(e) = p.set_end(&pid, need + END_MARGIN).await {
            eprintln!(
                "cel box offload: {}'s own end of life was not moved: {e}",
                o.provider
            );
        }
    }

    let commit = ship(&p, &pid, o.repo, &out.commit).await?;
    out.commit = commit.clone();
    let id = format!("r{}", util::random_hex(6)?);
    let dir = format!("runs/{id}");
    let mut list = o.artifacts.join("\n");
    list.push('\n');
    p.put(
        &pid,
        &format!("/cel/{dir}/artifacts"),
        list.as_bytes(),
        0o644,
    )
    .await?;
    p.put(
        &pid,
        &format!("/cel/{dir}/run.sh"),
        RUN_SH.as_bytes(),
        0o644,
    )
    .await?;
    let mut argv = vec![
        "sh".to_string(),
        format!("{dir}/run.sh"),
        dir.clone(),
        commit.clone(),
        o.subdir.to_string(),
    ];
    argv.extend(o.argv.iter().cloned());

    let t0 = Instant::now();
    let res = follow(&p, &pid, &r.id, &id, &argv, o.timeout).await;
    let took = t0.elapsed().as_secs();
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
        match p.get_if_any(&pid, &src, crate::cli::RESULT_MAX).await {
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
        .exec(&pid, &sh(r#"rm -rf "runs/$1""#, &[&id]), "/cel", deadline())
        .await;
    receipt::update(&r.id, |x| {
        x.last_active_at = util::now();
        Ok(())
    })?;
    let row = ledger::Run {
        place: "sandbox".into(),
        why: o.why.into(),
        what: o.what.into(),
        repo,
        commit,
        exit,
        took,
    };
    out.usd = book(&p, &r, &pid, row).await;
    eprintln!(
        "cel box offload: exit {exit} after {took}s in sandbox {} ({}), USD {:.4}; it stops when idle",
        r.id, o.provider, out.usd
    );
    Ok(())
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

/// Runs the command, writing its output here as the sandbox writes it: each
/// poll reads what is new of its two streams. Every minute the sandbox is
/// marked in use, here and at its provider.
async fn follow(
    p: &Any,
    pid: &str,
    sbx: &str,
    run: &str,
    argv: &[String],
    timeout: Duration,
) -> Result<crate::provider::ExecOut> {
    let poll = Duration::from_millis(
        std::env::var("CEL_OFFLOAD_POLL_MS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(1000),
    );
    let main = p.exec(pid, argv, "/cel", timeout);
    tokio::pin!(main);
    let (mut at, mut touched) = ((0u64, 0u64), Instant::now());
    let res = loop {
        tokio::select! {
            r = &mut main => break r,
            _ = tokio::time::sleep(poll) => {
                let _ = read_new(p, pid, run, &mut at).await;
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
            Ok(0) => break,
            Ok(_) => tries = 0,
            Err(e) => {
                tries += 1;
                if tries >= 3 {
                    eprintln!("cel box offload: the rest of its output could not be read: {e}");
                    break;
                }
            }
        }
    }
    res
}

/// Writes what is new of the run's stdout and stderr; the bytes it got.
async fn read_new(p: &Any, pid: &str, run: &str, at: &mut (u64, u64)) -> Result<u64> {
    let o = p
        .exec(
            pid,
            &sh(FOLLOW_SH, &[run, &at.0.to_string(), &at.1.to_string()]),
            "/cel",
            Duration::from_secs(60),
        )
        .await?;
    let decode = |s: &str| {
        crate::docker::base64_decode(s.trim().as_bytes())
            .ok_or_else(|| Error::new("its output did not come back whole"))
    };
    let (out, err) = (decode(&o.stdout)?, decode(&o.stderr)?);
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
    Ok((out.len() + err.len()) as u64)
}

/// The run's ledger row: its compute charge (what the sandbox cost since
/// the last booking, booked once under the ledger's lock), with the run on
/// it; USD 0 when the provider could not say, which the reaper's next
/// booking makes up.
async fn book(p: &Any, r: &Receipt, pid: &str, run: ledger::Run) -> f64 {
    let (cumulative, rate) = match p.cost(pid).await {
        Ok(c) => (c.usd, c.usd_per_sec),
        Err(e) => {
            eprintln!("cel box offload: its cost could not be read ({e}): the reaper books it");
            (0.0, 0.0)
        }
    };
    let mut e = ledger::Entry::new(&r.id, &r.owner, &r.provider, "compute", 0.0);
    e.run = Some(run);
    let delta = match ledger::book_compute(e, cumulative, rate, true) {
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
}
