//! THE PROVIDER INTERFACE. One trait every adapter implements; each operation
//! returns one value the CLI prints as one JSON object. [`Any`] picks an
//! adapter by name and puts a deadline on every call, so no provider can hang
//! a caller. Adding a provider means adding one adapter and one arm here.
//!
//! `destroy` is reachable only through [`Any::destroy`], which only the
//! reaper calls (a cargo test holds that line).

use serde::Serialize;
use std::future::Future;
use std::time::Duration;

use crate::{bail, daytona::Daytona, docker::LocalDocker, fake::Fake, Error, Result};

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
    /// lifetime of 0 asks for none (an agent sandbox, whose end is the
    /// host's alone).
    pub ttl_secs: u64,
    pub idle_secs: u64,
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
    /// When the provider itself will destroy it (unix seconds), if it will.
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
    pub usd: f64,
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
    /// Cumulative USD this sandbox has cost so far, and its rate.
    async fn cost(&self, pid: &str) -> Result<Cost>;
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
    /// seconds) in the provider's own audit log; None when it has none, or
    /// keeps no such log. An error when the log could not be read.
    async fn last_start(&self, _pid: &str, _since: u64) -> Result<Option<Start>> {
        Ok(None)
    }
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
    pub fn open(name: &str) -> Result<Any> {
        match name {
            "fake" => Ok(Any::Fake(Fake::open()?)),
            "local-docker" => Ok(Any::Docker(LocalDocker::open())),
            "daytona" => Ok(Any::Daytona(Daytona::open()?)),
            _ => bail!("unknown provider {name:?} (known: {})", NAMES.join(", ")),
        }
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
    pub async fn last_start(&self, pid: &str, since: u64) -> Result<Option<Start>> {
        each!(self, p => within(p.name(), "last_start", deadline(), p.last_start(pid, since)).await)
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
