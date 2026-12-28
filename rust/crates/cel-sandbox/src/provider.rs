//! THE PROVIDER INTERFACE. One trait every adapter implements; each operation
//! returns one value the CLI prints as one JSON object. [`Any`] picks an
//! adapter by name and puts a deadline on every call, so no provider can hang
//! a caller. Adding a provider means adding one adapter and one arm here.
//!
//! `destroy` is reachable only through [`Any::destroy`], which only the
//! reaper calls (a cargo test holds that line).

use serde::{Deserialize, Serialize};
use std::future::Future;
use std::time::Duration;

use crate::daytona::{Api, Daytona};
use crate::receipt::Receipt;
use crate::{bail, docker::LocalDocker, fake::Fake, Error, Result};

/// What Celestial asks a provider to make.
#[derive(Debug, Clone)]
pub struct Spec {
    /// The receipt id; every adapter labels the sandbox with it.
    pub id: String,
    pub owner: String,
    pub workspace: String,
    pub image: Option<String>,
    /// The environment every process in the sandbox starts with (an agent's
    /// identity and inbox folders; see relay::sandbox_env).
    pub env: Vec<(String, String)>,
    /// The receipt's lifetime and idle time: a remote provider sets its own
    /// limits a little past them, the backstop if this host is gone. A
    /// lifetime of 0 asks for none (on Daytona v2, which must have one, the
    /// plan's cap).
    pub ttl_secs: u64,
    pub idle_secs: u64,
    /// Its size, for a provider that sets one at create (Daytona v2); None
    /// for one whose sandboxes have the size of the image they boot.
    pub size: Option<Size>,
    /// What its provider does at its own idle and lifetime limits (Daytona
    /// v2; the others have none): see [`Limits`].
    pub limits: Limits,
}

/// What a provider's own idle and lifetime limits do to a sandbox, the
/// backstop if this host is gone. A sandbox never judged by its provider
/// (Daytona v0's stops keep it, and its delete is off) has no such limit to
/// set.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Limits {
    /// An agent's: stopped at either, its disk kept. Its end is this host's
    /// to decide ([`crate::agentlife::is_agent`]: purpose agent, with an
    /// agent named).
    Agent,
    /// A repo's offload sandbox: stopped when idle, so the next run resumes
    /// it (a stop this host's idle stop does not undo, and a stop the
    /// provider makes on its own is read as the owner's); deleted at its
    /// lifetime.
    Offload,
    /// Any other (a job): deleted at either.
    Job,
}

/// A sandbox's size where its provider sets one at create (Daytona v2): its
/// CPU limit in cores (one core is 2 vCPUs; the guarantee is the
/// provider's own default, 1 core per 8 GiB of guaranteed memory and at
/// least half a core), its memory guarantee and limit, and its disk, in MiB.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Size {
    pub cores: f64,
    pub memory_mib: u64,
    pub memory_max_mib: u64,
    pub disk_mib: u64,
}

const GIB: u64 = 1024;

/// The named sizes (a pipeline step's `runs_on.size`, `--size`): small is
/// an agent's default, 2 cores, 2 GiB guaranteed, 8 GiB at most, 20 GiB of
/// disk; each next one doubles it.
pub const SIZES: &[(&str, Size)] = &[
    (
        "small",
        Size {
            cores: 2.0,
            memory_mib: 2 * GIB,
            memory_max_mib: 8 * GIB,
            disk_mib: 20 * GIB,
        },
    ),
    (
        "medium",
        Size {
            cores: 4.0,
            memory_mib: 4 * GIB,
            memory_max_mib: 16 * GIB,
            disk_mib: 40 * GIB,
        },
    ),
    (
        "large",
        Size {
            cores: 8.0,
            memory_mib: 8 * GIB,
            memory_max_mib: 32 * GIB,
            disk_mib: 80 * GIB,
        },
    ),
];

impl Size {
    /// A size from its words: a named size (`small`, `medium`, `large`)
    /// and then, comma-separated, any of `cores=N`, `memory=GIB`,
    /// `memory-max=GIB` and `disk=GIB`, each changing that part of it
    /// (`medium,disk=60`). With no name first, the parts change `base`.
    /// Refused: an unknown word, and a size Daytona v2 would refuse
    /// (linux-sandboxes cpu-cores, memory and storage; limits.md, Starter):
    /// cores a multiple of 0.5 from 0.5 to 64, a memory guarantee of at
    /// least 0.5 GiB and a limit no lower than it and no higher than
    /// 128 GiB, a disk of 10 to 512 GiB.
    pub fn parse(spec: &str, base: Size) -> Result<Size> {
        let mut s = base;
        for (n, item) in spec.split(',').map(str::trim).enumerate() {
            let Some((k, v)) = item.split_once('=') else {
                match SIZES.iter().find(|(name, _)| *name == item) {
                    Some((_, named)) if n == 0 => s = *named,
                    Some(_) => bail!("size {spec:?}: a named size ({item}) comes first"),
                    None => bail!(
                        "size {spec:?}: {item:?} is not a size: small, medium or large, then cores=N, memory=GIB, memory-max=GIB or disk=GIB"
                    ),
                }
                continue;
            };
            let x: f64 = v
                .trim()
                .parse()
                .ok()
                .filter(|x: &f64| x.is_finite() && *x > 0.0)
                .ok_or_else(|| Error(format!("size {spec:?}: {k}={v} is not a positive number")))?;
            let mib = (x * GIB as f64).round() as u64;
            match k.trim() {
                "cores" => s.cores = x,
                "memory" => s.memory_mib = mib,
                "memory-max" => s.memory_max_mib = mib,
                "disk" => s.disk_mib = mib,
                other => bail!(
                    "size {spec:?}: {other:?} is not part of a size (cores, memory, memory-max, disk)"
                ),
            }
        }
        if s.memory_max_mib < s.memory_mib {
            s.memory_max_mib = s.memory_mib;
        }
        s.check(spec)?;
        Ok(s)
    }

    fn check(&self, spec: &str) -> Result<()> {
        let gib = |m: u64| m as f64 / GIB as f64;
        if !(0.5..=64.0).contains(&self.cores) || (self.cores * 2.0).fract() != 0.0 {
            bail!(
                "size {spec:?}: {} cores - Daytona takes a multiple of 0.5 from 0.5 to 64",
                self.cores
            );
        }
        if self.memory_mib < GIB / 2 || self.memory_max_mib > 128 * GIB {
            bail!(
                "size {spec:?}: {} GiB of memory guaranteed, {} at most - Daytona takes at least 0.5 GiB and at most 128",
                gib(self.memory_mib),
                gib(self.memory_max_mib)
            );
        }
        if !(10 * GIB..=512 * GIB).contains(&self.disk_mib) {
            bail!(
                "size {spec:?}: {} GiB of disk - Daytona takes 10 to 512",
                gib(self.disk_mib)
            );
        }
        Ok(())
    }

    /// The box's size for a new sandbox when none is asked for:
    /// `CEL_SANDBOX_DAYTONA_SIZE` (the same words as `--size`), else small.
    pub fn box_default() -> Result<Size> {
        let small = SIZES[0].1;
        match std::env::var("CEL_SANDBOX_DAYTONA_SIZE") {
            Ok(v) if !v.trim().is_empty() => {
                Size::parse(&v, small).map_err(|e| Error(format!("CEL_SANDBOX_DAYTONA_SIZE: {e}")))
            }
            _ => Ok(small),
        }
    }

    /// `2 cores, 2/8 GiB memory, 20 GiB disk`.
    pub fn words(&self) -> String {
        let gib = |m: u64| m as f64 / GIB as f64;
        format!(
            "{} cores, {}/{} GiB memory, {} GiB disk",
            self.cores,
            gib(self.memory_mib),
            gib(self.memory_max_mib),
            gib(self.disk_mib)
        )
    }
}

/// A byte link to a program running in a sandbox: its stdin (`write`), its
/// stdout (`read`) and its stderr (`err`), raw both ways, open until the
/// program ends or this is dropped (`keep` ends the session that carries it).
pub struct Link {
    pub read: Box<dyn tokio::io::AsyncRead + Send + Unpin>,
    pub write: Box<dyn tokio::io::AsyncWrite + Send + Unpin>,
    pub err: Box<dyn tokio::io::AsyncRead + Send + Unpin>,
    pub keep: Keep,
}

/// What carries a [`Link`]: a local process (ssh, or the fake's program),
/// killed when this is dropped, or a task, aborted then.
pub enum Keep {
    Child(tokio::process::Child),
    Task(tokio::task::AbortHandle),
}

impl Drop for Keep {
    fn drop(&mut self) {
        match self {
            Keep::Child(c) => {
                let _ = c.start_kill();
            }
            Keep::Task(t) => t.abort(),
        }
    }
}

/// A provider's view of one sandbox.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Info {
    pub provider_id: String,
    /// The `cel.sandbox` label: the receipt id it claims to belong to.
    pub cel_id: Option<String>,
    pub owner: Option<String>,
    /// `running`, `stopped`, or the provider's own word.
    pub state: String,
    /// When the provider itself will end it (unix seconds), if it will:
    /// destroy it, or (an agent's on Daytona v2) stop it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ends_at: Option<u64>,
    /// The provider's own word for its state, where `state` folds several
    /// into one (Daytona's `stopping` and `archived` are both `stopped`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub native: Option<String>,
    /// The image the provider says the sandbox runs: local Docker's image
    /// id (`sha256:...`), Daytona's snapshot name. A step started from a
    /// product's image is checked against it (docs/agent-images.md).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
    /// Stopped by its provider at its own lifetime timeout (Daytona v2: the
    /// plan's longest run), a limit this host set - not the owner's stop.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub lifetime_stop: bool,
    /// Stopped by its provider at the idle moment of an offload sandbox's
    /// policy (Daytona v2: its idle stop is its idle timeout, which deletes
    /// nothing and stops the sandbox), a limit this host set - not the owner's
    /// stop.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub idle_stop: bool,
    /// When the provider says the sandbox most recently started (unix
    /// seconds), where it gives one: Daytona v2's `started_at`. v0 gives none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub started_at: Option<u64>,
}

/// What a destroy came to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Destroyed {
    /// Gone, or taken down at this call.
    Done,
    /// Not refused, but not taken either: the provider is busy with the
    /// sandbox (taking it down already, or another state change in
    /// progress). The reaper asks again on a later pass.
    Pending,
}

/// What a sandbox has cost so far, and what a second of its running costs:
/// the running time a charge is for is the charge over the rate.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Cost {
    /// The most this sandbox can have cost so far (USD).
    pub usd: f64,
    /// The part of `usd` whose running time is measured; the rest is at most
    /// (meter.rs). Equal to `usd` where nothing is at most.
    pub measured_usd: f64,
    /// 0 for one whose running time is not metered.
    pub usd_per_sec: f64,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct ExecOut {
    pub exit: i64,
    pub stdout: String,
    pub stderr: String,
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq)]
pub struct Capabilities {
    /// An interactive terminal (`attach`), needed by `cel agent start --sandbox`.
    pub attach: bool,
    /// The provider bills, so `cost` is meaningful.
    pub billed: bool,
    pub stop_resume: bool,
}

/// A start of a sandbox in its provider's own audit log.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Start {
    /// When (unix seconds).
    pub at: u64,
    /// The person, by the provider's account (an email, or its id).
    pub user: String,
    /// Made with an API key (as this host's own calls are), not a person's
    /// login: never the owner's own start.
    pub api_key: bool,
    /// Made through a partner application's token: not the dashboard.
    pub partner: bool,
    pub user_agent: String,
}

impl Start {
    /// A person at the provider's dashboard: a user, no API key, no partner
    /// application. Agents hold the API key only, never the owner's login.
    pub fn by_dashboard(&self) -> bool {
        !self.api_key && !self.partner && !self.user.is_empty()
    }
}

/// The operations. `path`s are absolute paths inside the sandbox.
#[allow(async_fn_in_trait)]
pub trait Provider {
    fn name(&self) -> &'static str;
    fn capabilities(&self) -> Capabilities;
    /// Makes the sandbox; the provider's id for it.
    async fn create(&self, spec: &Spec) -> Result<String>;
    /// The longest a create may take: the provider deadline, unless a new
    /// sandbox of this provider can take longer to start.
    fn create_deadline(&self) -> Duration {
        deadline()
    }
    /// The sandbox labelled with receipt `cel_id`, if the provider has one.
    async fn resolve(&self, cel_id: &str) -> Result<Option<Info>>;
    async fn status(&self, pid: &str) -> Result<Info>;
    /// Every sandbox carrying a Celestial label.
    async fn list(&self) -> Result<Vec<Info>>;
    /// A recorded sandbox `list` left out, read on its own where a listing
    /// may leave one out (a search, briefly stale after a change: Daytona
    /// v2): Some while the provider still has it, None once it says it is
    /// gone (not found, or deleted); an error is neither. Where the listing
    /// is whole, one it leaves out is gone: None, nothing asked.
    async fn unlisted(&self, _pid: &str) -> Result<Option<Info>> {
        Ok(None)
    }
    async fn exec(
        &self,
        pid: &str,
        argv: &[String],
        workdir: &str,
        timeout: Duration,
    ) -> Result<ExecOut>;
    async fn put(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()>;
    /// Runs argv on a terminal in the sandbox, wired to this process's own
    /// stdin and stdout (raw while it is a terminal, resized as it is), and
    /// returns its exit code. Needs `capabilities().attach`.
    async fn attach(&self, pid: &str, argv: &[String], workdir: &str) -> Result<i64>;
    /// Starts argv in the sandbox with its stdin and stdout as a [`Link`]:
    /// no terminal, nothing translated, nothing buffered.
    async fn link(&self, pid: &str, argv: &[String], workdir: &str) -> Result<Link>;
    /// Refuses a file larger than `max` bytes before reading it. None only
    /// when the provider says there is no such file: anything that could
    /// not be read is an error.
    async fn get(&self, pid: &str, path: &str, max: u64) -> Result<Option<Vec<u8>>>;
    async fn stop(&self, pid: &str) -> Result<()>;
    async fn resume(&self, pid: &str) -> Result<()>;
    async fn destroy(&self, pid: &str) -> Result<Destroyed>;
    /// Cumulative USD this sandbox has cost so far, and its rate. Booked by
    /// the reaper and the end of a run: it saves the provider's meter.
    async fn cost(&self, pid: &str) -> Result<Cost>;
    /// What `cost` says, read and saved nowhere: a provider that keeps a
    /// meter reads it without saving it. Where a provider keeps none, this is
    /// `cost`.
    async fn cost_peek(&self, pid: &str) -> Result<Cost> {
        self.cost(pid).await
    }
    /// Tells a provider that stops sandboxes it thinks idle that this one is
    /// in use. Nothing for one that never does.
    async fn refresh_activity(&self, _pid: &str) -> Result<()> {
        Ok(())
    }
    /// Sets the provider's own end of life for the sandbox (its `ends_at`)
    /// to `at` (unix seconds). Nothing for one that sets none.
    async fn set_end(&self, _pid: &str, _at: u64) -> Result<()> {
        Ok(())
    }
    /// The newest successful start of the sandbox at or after `since` (unix
    /// seconds) in the provider's own audit log; None when the log has none.
    /// An error when the log could not be read, a refusal included (see
    /// [`refused`]). Only asked where [`Provider::keeps_audit_log`] says so.
    async fn last_start(&self, _pid: &str, _since: u64) -> Result<Option<Start>> {
        Ok(None)
    }
    /// Whether the provider keeps an audit log that says who started a
    /// sandbox. False: a start of one is never placed, and says so.
    fn keeps_audit_log(&self) -> bool {
        false
    }
    /// The sha256 (hex) of the API key the audit log is read with, never the
    /// key: a remembered refusal stands only for the key it was made with
    /// (reaper::audit_refusal_stands). Empty for a provider with no key.
    fn key_sha256(&self) -> String {
        String::new()
    }
}

/// The mark on the error of a refused audit log read ([`audit_read`]).
const AUDIT_REFUSED: &str = "audit log refused: ";

/// The answer to the audit log's own request, its refusal for the plan or the
/// kind of key (HTTP 401 or 403) marked for [`refused`]. A provider's `last_start`
/// makes other requests first; a 401 or 403 of one of those says nothing of the
/// log, so it is not marked. Daytona's error text ends in `HTTP <status>)`.
pub fn audit_read<T>(answer: Result<T>) -> Result<T> {
    answer.map_err(|e| {
        if e.0.contains("HTTP 401)") || e.0.contains("HTTP 403)") {
            Error(format!("{AUDIT_REFUSED}{}", e.0))
        } else {
            e
        }
    })
}

/// True for the error of an audit log read the provider refused ([`audit_read`]):
/// the same answer on every pass until the key or the plan changes. [`Any`] puts
/// the provider and the call before the mark.
pub fn refused(e: &Error) -> bool {
    e.0.contains(AUDIT_REFUSED)
}

pub const NAMES: &[&str] = &["fake", "local-docker", "daytona"];

pub enum Any {
    Fake(Fake),
    Docker(LocalDocker),
    Daytona(Daytona),
}

/// A provider's own limits sit this far past the receipt's (its end of
/// life, its idle time), so the reaper acts first and they are the backstop
/// if this host is gone (seconds).
pub const END_MARGIN: u64 = 600;

/// The default deadline for one provider call; `CEL_SANDBOX_DEADLINE_SECS`
/// overrides it.
pub fn deadline() -> Duration {
    Duration::from_secs(
        std::env::var("CEL_SANDBOX_DEADLINE_SECS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(120),
    )
}

/// How long a new sandbox is waited on while its provider says it is still
/// being made: a first boot from a snapshot its runner has yet to pull takes
/// minutes. `CEL_SANDBOX_BOOT_SECS` overrides it; never under [`deadline`].
pub fn boot_deadline() -> Duration {
    Duration::from_secs(
        std::env::var("CEL_SANDBOX_BOOT_SECS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(600),
    )
    .max(deadline())
}

/// Run in the target's folder: the temporary file `$1` renamed over `$2`
/// (or removed when it cannot be), then the leftovers of earlier tries
/// removed by name.
const SWAP: &str = r#"mv -f -- "$1" "$2" || { rm -f -- "$1"; exit 1; }
rm -f -- "$2".prev-*
find . -maxdepth 1 -name ".$2.cel-put-*" -mmin +10 -exec rm -f -- {} + 2>/dev/null
exit 0"#;
/// The time the rename is given in the sandbox.
const SWAP_TIME: Duration = Duration::from_secs(30);

async fn within<T>(
    provider: &str,
    op: &str,
    d: Duration,
    f: impl Future<Output = Result<T>>,
) -> Result<T> {
    match tokio::time::timeout(d, f).await {
        Ok(r) => r.map_err(|e| Error(format!("{provider} {op}: {e}"))),
        Err(_) => bail!("{provider} {op}: no answer within {}s", d.as_secs()),
    }
}

/// True for the error [`within`] gives a call that did not answer in time: the
/// call may still have done its work.
pub fn no_answer(e: &Error) -> bool {
    e.0.contains(" no answer within ")
}

macro_rules! each {
    ($self:ident, $p:ident => $e:expr) => {
        match $self {
            Any::Fake($p) => $e,
            Any::Docker($p) => $e,
            Any::Daytona($p) => $e,
        }
    };
}

impl Any {
    /// A provider for a new sandbox. On `daytona` that is Daytona v2 once a
    /// Daytona key is configured, else v0 (`daytona::new_api`).
    pub fn open(name: &str) -> Result<Any> {
        match name {
            "fake" => Ok(Any::Fake(Fake::open()?)),
            "local-docker" => Ok(Any::Docker(LocalDocker::open())),
            "daytona" => Ok(Any::Daytona(Daytona::open()?)),
            _ => bail!("unknown provider {name:?} (known: {})", NAMES.join(", ")),
        }
    }

    /// The provider a receipt's sandbox was made by, and on `daytona` the
    /// API that made it (`api` in the receipt; none is v0, the only one
    /// before v2): every later operation on the sandbox goes there.
    pub fn of(r: &Receipt) -> Result<Any> {
        match r.provider.as_str() {
            "daytona" => Ok(Any::Daytona(Daytona::open_api(Api::of(r)?)?)),
            name => Any::open(name),
        }
    }

    /// One provider as the reaper lists it: a name, and on `daytona` the API.
    pub fn open_at(name: &str, api: &str) -> Result<Any> {
        match name {
            "daytona" => Ok(Any::Daytona(Daytona::open_api(Api::parse(api)?)?)),
            name => Any::open(name),
        }
    }

    /// The API this provider speaks, where it has more than one: `v0` or
    /// `v2` for Daytona, "" for any other.
    pub fn api(&self) -> &'static str {
        match self {
            Any::Daytona(d) => d.ver().label(),
            _ => "",
        }
    }

    /// Whether this provider sets a sandbox's size at create (`Spec::size`).
    pub fn sized(&self) -> bool {
        matches!(self, Any::Daytona(d) if d.ver() == Api::V2)
    }

    pub fn name(&self) -> &'static str {
        each!(self, p => p.name())
    }
    pub fn capabilities(&self) -> Capabilities {
        each!(self, p => p.capabilities())
    }
    pub async fn create(&self, spec: &Spec) -> Result<String> {
        each!(self, p => within(p.name(), "create", p.create_deadline(), p.create(spec)).await)
    }
    pub async fn resolve(&self, cel_id: &str) -> Result<Option<Info>> {
        each!(self, p => within(p.name(), "resolve", deadline(), p.resolve(cel_id)).await)
    }
    pub async fn status(&self, pid: &str) -> Result<Info> {
        each!(self, p => within(p.name(), "status", deadline(), p.status(pid)).await)
    }
    pub async fn list(&self) -> Result<Vec<Info>> {
        each!(self, p => within(p.name(), "list", deadline(), p.list()).await)
    }
    pub async fn unlisted(&self, pid: &str) -> Result<Option<Info>> {
        each!(self, p => within(p.name(), "status", deadline(), p.unlisted(pid)).await)
    }
    /// The command's own `timeout` plus the normal deadline for the round trips.
    pub async fn exec(
        &self,
        pid: &str,
        argv: &[String],
        workdir: &str,
        timeout: Duration,
    ) -> Result<ExecOut> {
        each!(self, p => within(p.name(), "exec", timeout + deadline(), p.exec(pid, argv, workdir, timeout)).await)
    }
    /// A file with an execute bit may be a program running in the sandbox,
    /// which Linux will not let be written (ETXTBSY: a `cel relay` holds
    /// `/cel/bin/cel`). It goes in beside it under a temporary name and is
    /// renamed over it: a running program keeps the file it has until it
    /// starts again. Leftovers of earlier tries (`<name>.prev-*`, and
    /// temporary names more than 10 minutes old) are removed by name, which
    /// a running program does not mind.
    pub async fn put(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()> {
        if mode & 0o111 == 0 {
            return self.put_file(pid, path, data, mode).await;
        }
        check_path(path)?;
        let (dir, name) = path.rsplit_once('/').unwrap_or(("", path));
        if name.is_empty() || name == "." {
            bail!("sandbox path names no file: {path:?}");
        }
        let dir = if dir.is_empty() { "/" } else { dir };
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let tmp = format!(".{name}.cel-put-{}-{nanos}", std::process::id());
        self.put_file(
            pid,
            &format!("{}/{tmp}", dir.trim_end_matches('/')),
            data,
            mode,
        )
        .await?;
        let argv = ["sh", "-c", SWAP, "cel-put", &tmp, name].map(String::from);
        let o = self.exec(pid, &argv, dir, SWAP_TIME).await?;
        if o.exit != 0 {
            bail!(
                "{path} was put in as {tmp} but not renamed over it: {}",
                o.stderr.trim()
            );
        }
        Ok(())
    }
    async fn put_file(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()> {
        each!(self, p => within(p.name(), "put", deadline(), p.put(pid, path, data, mode)).await)
    }
    /// The link's opening only: it then lasts as long as its program.
    pub async fn link(&self, pid: &str, argv: &[String], workdir: &str) -> Result<Link> {
        each!(self, p => within(p.name(), "link", deadline(), p.link(pid, argv, workdir)).await)
    }
    /// Interactive: no deadline beyond the connection's own.
    pub async fn attach(&self, pid: &str, argv: &[String], workdir: &str) -> Result<i64> {
        each!(self, p => p.attach(pid, argv, workdir).await.map_err(|e| Error(format!("{} attach: {e}", p.name()))))
    }
    pub async fn get(&self, pid: &str, path: &str, max: u64) -> Result<Vec<u8>> {
        self.get_if_any(pid, path, max)
            .await?
            .ok_or_else(|| Error(format!("no file {path} in the sandbox")))
    }
    /// The file, or None when there is definitely none (see [`Provider::get`]).
    pub async fn get_if_any(&self, pid: &str, path: &str, max: u64) -> Result<Option<Vec<u8>>> {
        each!(self, p => within(p.name(), "get", deadline(), p.get(pid, path, max)).await)
    }
    /// A provider that will not stop a sandbox it has stopped already
    /// (Daytona answers 400 "not in a stoppable state") has done the stop:
    /// a refused stop is asked about, and is an error only when the sandbox
    /// is not stopped.
    pub async fn stop(&self, pid: &str) -> Result<()> {
        let e = match each!(self, p => within(p.name(), "stop", deadline(), p.stop(pid)).await) {
            Ok(()) => return Ok(()),
            Err(e) => e,
        };
        match self.status(pid).await {
            Ok(i) if i.state == "stopped" => Ok(()),
            _ => Err(e),
        }
    }
    pub async fn resume(&self, pid: &str) -> Result<()> {
        each!(self, p => within(p.name(), "resume", deadline(), p.resume(pid)).await)
    }
    /// Only the reaper calls this.
    pub(crate) async fn destroy(&self, pid: &str) -> Result<Destroyed> {
        each!(self, p => within(p.name(), "destroy", deadline(), p.destroy(pid)).await)
    }
    pub async fn refresh_activity(&self, pid: &str) -> Result<()> {
        each!(self, p => within(p.name(), "refresh_activity", deadline(), p.refresh_activity(pid)).await)
    }
    pub async fn set_end(&self, pid: &str, at: u64) -> Result<()> {
        each!(self, p => within(p.name(), "set_end", deadline(), p.set_end(pid, at)).await)
    }
    pub async fn cost(&self, pid: &str) -> Result<Cost> {
        each!(self, p => within(p.name(), "cost", deadline(), p.cost(pid)).await)
    }
    pub async fn cost_peek(&self, pid: &str) -> Result<Cost> {
        each!(self, p => within(p.name(), "cost", deadline(), p.cost_peek(pid)).await)
    }
    pub async fn last_start(&self, pid: &str, since: u64) -> Result<Option<Start>> {
        each!(self, p => within(p.name(), "last_start", deadline(), p.last_start(pid, since)).await)
    }
    pub fn keeps_audit_log(&self) -> bool {
        each!(self, p => p.keeps_audit_log())
    }
    pub fn key_sha256(&self) -> String {
        each!(self, p => p.key_sha256())
    }
}

/// An absolute sandbox path with no `..`, or a refusal.
pub fn check_path(path: &str) -> Result<()> {
    if !path.starts_with('/') || path.split('/').any(|c| c == "..") {
        bail!("sandbox path must be absolute with no '..': {path:?}");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A size is a named one, then any part changed; Daytona's bounds hold.
    #[test]
    fn a_size_is_a_name_then_parts_within_daytonas_bounds() {
        let small = SIZES[0].1;
        assert_eq!(Size::parse("small", small).unwrap(), small);
        let m = Size::parse("medium,disk=60", small).unwrap();
        assert_eq!((m.cores, m.memory_mib, m.disk_mib), (4.0, 4096, 60 * 1024));
        let c = Size::parse("cores=3.5,memory=1.5,memory-max=4", small).unwrap();
        assert_eq!(
            (c.cores, c.memory_mib, c.memory_max_mib, c.disk_mib),
            (3.5, 1536, 4096, 20 * 1024)
        );
        // A guarantee above the limit raises the limit to it.
        let g = Size::parse("memory=12", small).unwrap();
        assert_eq!(g.memory_max_mib, 12 * 1024);
        for bad in [
            "huge",
            "disk=60,large",
            "cores=0.3",
            "cores=65",
            "cores=x",
            "memory=0.25",
            "memory-max=200",
            "disk=5",
            "disk=600",
            "gpus=1",
        ] {
            assert!(Size::parse(bad, small).is_err(), "{bad} was taken");
        }
        assert_eq!(small.words(), "2 cores, 2/8 GiB memory, 20 GiB disk");
    }

    /// A Daytona receipt's later calls go to the API that made it: one with
    /// no `api` (made before v2) is v0, whatever key is configured now.
    #[test]
    fn a_receipt_names_the_daytona_api_its_sandbox_lives_in() {
        let mut r = crate::receipt::tests::sample("sbx-1");
        r.provider = "daytona".into();
        assert_eq!(Api::of(&r).unwrap(), Api::V0);
        r.api = Some("v2".into());
        assert_eq!(Api::of(&r).unwrap(), Api::V2);
        r.api = Some("v9".into());
        assert!(Api::of(&r).is_err());
    }

    /// The reaper is the only code that destroys a sandbox.
    #[test]
    fn only_the_reaper_calls_destroy() {
        let mut dirs = vec![std::path::PathBuf::from(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/src"
        ))];
        while let Some(dir) = dirs.pop() {
            for e in std::fs::read_dir(dir).unwrap().flatten() {
                if e.path().is_dir() {
                    dirs.push(e.path());
                    continue;
                }
                let name = e.file_name().into_string().unwrap();
                if matches!(name.as_str(), "reaper.rs" | "provider.rs") {
                    continue;
                }
                let text = std::fs::read_to_string(e.path()).unwrap();
                for (n, l) in text.lines().enumerate() {
                    let code = l.split("//").next().unwrap_or("");
                    // adapters define `async fn destroy`; nobody else may call it
                    assert!(
                        !code.contains(".destroy("),
                        "{name}:{}: only reaper.rs may destroy a sandbox",
                        n + 1
                    );
                }
            }
        }
    }
}
