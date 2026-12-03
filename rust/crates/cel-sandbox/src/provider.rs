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
    /// A host folder holding the model proxy's socket, mounted read-only at
    /// `/cel/run`: the sandbox's one way to the model proxy (docs/sandboxes.md
    /// "Model access"). None for a sandbox without a model token.
    pub proxy_dir: Option<std::path::PathBuf>,
    /// The receipt's lifetime and idle time: a remote provider sets its own
    /// limits a little past them, the backstop if this host is gone.
    pub ttl_secs: u64,
    pub idle_secs: u64,
    /// Hosts the sandbox may open connections to (the public model proxy);
    /// none at all when empty. local-docker has no network either way.
    pub egress: Vec<String>,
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
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct ExecOut {
    pub exit: i64,
    pub stdout: String,
    pub stderr: String,
}

/// What a create made: the provider's id for it, whether the provider
/// checked from inside that its network is locked down (None: no check, as
/// for local-docker, whose sandboxes have no network at all), and anything
/// the receipt's reader should know about it.
#[derive(Debug, Clone, PartialEq)]
pub struct Made {
    pub provider_id: String,
    pub egress_verified: Option<bool>,
    /// Whose network policy it is under (`sandbox` or `org`), if it has one.
    pub network_policy: Option<String>,
    pub note: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq)]
pub struct Capabilities {
    /// An interactive terminal (`attach`), needed by `cel run --sandbox`.
    pub attach: bool,
    /// The provider bills, so `cost` is meaningful.
    pub billed: bool,
    pub stop_resume: bool,
}

/// The operations. `path`s are absolute paths inside the sandbox.
#[allow(async_fn_in_trait)]
pub trait Provider {
    fn name(&self) -> &'static str;
    fn capabilities(&self) -> Capabilities;
    async fn create(&self, spec: &Spec) -> Result<Made>;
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
    /// Refuses a file larger than `max` bytes before reading it.
    async fn get(&self, pid: &str, path: &str, max: u64) -> Result<Vec<u8>>;
    async fn stop(&self, pid: &str) -> Result<()>;
    async fn resume(&self, pid: &str) -> Result<()>;
    async fn destroy(&self, pid: &str) -> Result<()>;
    /// Cumulative USD this sandbox has cost so far.
    async fn cost(&self, pid: &str) -> Result<f64>;
}

pub const NAMES: &[&str] = &["fake", "local-docker", "daytona"];

pub enum Any {
    Fake(Fake),
    Docker(LocalDocker),
    Daytona(Daytona),
}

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
    pub async fn create(&self, spec: &Spec) -> Result<Made> {
        each!(self, p => within(p.name(), "create", deadline(), p.create(spec)).await)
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
    pub async fn put(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()> {
        each!(self, p => within(p.name(), "put", deadline(), p.put(pid, path, data, mode)).await)
    }
    /// Interactive: no deadline beyond the connection's own.
    pub async fn attach(&self, pid: &str, argv: &[String], workdir: &str) -> Result<i64> {
        each!(self, p => p.attach(pid, argv, workdir).await.map_err(|e| Error(format!("{} attach: {e}", p.name()))))
    }
    pub async fn get(&self, pid: &str, path: &str, max: u64) -> Result<Vec<u8>> {
        each!(self, p => within(p.name(), "get", deadline(), p.get(pid, path, max)).await)
    }
    pub async fn stop(&self, pid: &str) -> Result<()> {
        each!(self, p => within(p.name(), "stop", deadline(), p.stop(pid)).await)
    }
    pub async fn resume(&self, pid: &str) -> Result<()> {
        each!(self, p => within(p.name(), "resume", deadline(), p.resume(pid)).await)
    }
    /// Only the reaper calls this.
    pub(crate) async fn destroy(&self, pid: &str) -> Result<()> {
        each!(self, p => within(p.name(), "destroy", deadline(), p.destroy(pid)).await)
    }
    pub async fn cost(&self, pid: &str) -> Result<f64> {
        each!(self, p => within(p.name(), "cost", deadline(), p.cost(pid)).await)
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
