//! THE MODEL LINK (docs/sandboxes.md "Model access"): how an agent in a
//! sandbox reaches the model proxy, with the sandbox never connecting to the
//! host. The lifecycle unit keeps one link per running sandbox that has a
//! model token ([`run`]):
//!
//! 1. The sandbox's `cel-agent` is checked to speak this host's model relay
//!    protocol (`cel version --json`, `model_relay`); one that does not gets
//!    the host's current `cel-agent` put in, as the mail relay does.
//! 2. The provider starts `cel relay` in the sandbox with its stdin and
//!    stdout as a byte link ([`Any::link`]): an `ssh -T` session through
//!    Daytona's gateway, with a fresh SSH token each time, or `docker exec`.
//!    Inside, `cel relay` listens on 127.0.0.1:8318, where the sandbox's
//!    model.env points, and opens a stream for each connection (cel-mux).
//! 3. Here, each stream is joined to the proxy at `CEL_SANDBOX_PROXY_ADDR`
//!    (default 127.0.0.1:8318), its bytes passed on unchanged both ways: the
//!    sandbox's own capped token reaches the proxy as it was sent, and the
//!    proxy checks it as for any caller.
//!
//! When the link ends, every request on it fails and none is replayed; the
//! link is opened again after a wait that doubles to a minute (a link that
//! lasted a minute starts the doubling over). It ends for good when the
//! sandbox stops being a running sandbox with a token. Its state is kept in
//! `link/<id>.json` for `cel sandbox status`.

use serde::{Deserialize, Serialize};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, BufReader};

use crate::provider::Any;
use crate::receipt::{self, Receipt, State};
use crate::relay::install_agent;
use crate::{bail, paths, util, Error, Result};

/// Where the model proxy listens unless `CEL_SANDBOX_PROXY_ADDR` says.
pub const PROXY_ADDR: &str = "127.0.0.1:8318";
/// The first wait before a link is opened again, and the longest.
const WAIT_MIN: Duration = Duration::from_secs(1);
const WAIT_MAX: Duration = Duration::from_secs(60);
/// A link that lasted this long starts the waits over.
const STEADY: Duration = Duration::from_secs(60);
/// The time allowed the version check run in the sandbox.
const STEP: Duration = Duration::from_secs(30);
/// A line of the sandbox side's stderr is cut to this many bytes.
const ERR_LINE_MAX: usize = 300;
/// Connections to the proxy being made at once for one link; streams past
/// it wait (and the mux bounds how many may wait).
const CONNECTS: usize = 32;
/// The longest a connection to the proxy may take.
const CONNECT_MAX: Duration = Duration::from_secs(10);

/// Seconds from an env value, else `default`.
fn secs(key: &str, default: f64) -> Duration {
    std::env::var(key)
        .ok()
        .and_then(|v| v.parse::<f64>().ok())
        .filter(|s| *s > 0.0)
        .map(Duration::from_secs_f64)
        .unwrap_or(Duration::from_secs_f64(default))
}

/// The proxy's listening address: `CEL_SANDBOX_PROXY_ADDR`, else PROXY_ADDR.
pub fn proxy_addr() -> String {
    std::env::var("CEL_SANDBOX_PROXY_ADDR")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| PROXY_ADDR.into())
}

/// Does this sandbox get a model link? A running one with a model token.
pub fn linkable(r: &Receipt) -> bool {
    r.state == State::Running && r.token_sha256.is_some() && r.provider_id.is_some()
}

/// A link's state, as `cel sandbox status` shows it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Status {
    /// `connecting`, `up` or `down`.
    pub state: String,
    /// When it entered that state (unix seconds).
    pub since: u64,
    /// Why it is down, or what went wrong last.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// Links opened since the lifecycle unit started this sandbox's task.
    pub opened: u64,
    /// Streams carried on them.
    pub streams: u64,
}

/// The state `run` last wrote for `id`, if any.
pub fn status(id: &str) -> Option<Status> {
    serde_json::from_slice(&std::fs::read(paths::link(id)).ok()?).ok()
}

fn save(id: &str, s: &Status) {
    let p = paths::link(id);
    let res = (|| -> Result<()> {
        if let Some(d) = p.parent() {
            std::fs::create_dir_all(d)?;
        }
        let tmp = p.with_extension(format!("{}.tmp", std::process::id()));
        std::fs::write(&tmp, serde_json::to_vec(s)?)?;
        std::fs::rename(&tmp, &p)?;
        Ok(())
    })();
    if let Err(e) = res {
        eprintln!("cel sandbox-lifecycle: {id} model link: cannot record its state: {e}");
    }
}

/// Forgets a link's state: its sandbox has none any more.
pub fn forget(id: &str) {
    let _ = std::fs::remove_file(paths::link(id));
}

/// The model relay protocol of the sandbox's `cel-agent`; None when it
/// names none (an older build).
async fn protocol(p: &Any, pid: &str) -> Result<Option<u64>> {
    let argv = ["./bin/cel", "version", "--json"].map(String::from);
    let o = p.exec(pid, &argv, "/cel", STEP).await?;
    if o.exit != 0 {
        bail!("cel version --json exited {}", o.exit);
    }
    let v: serde_json::Value = serde_json::from_str(o.stdout.trim())
        .map_err(|_| Error::new("cel version --json did not print a JSON object"))?;
    Ok(v["model_relay"].as_u64())
}

/// The sandbox's `cel-agent` speaks this host's relay protocol, or is
/// replaced by the host's current one that does.
async fn ready(p: &Any, pid: &str) -> Result<()> {
    let want = u64::from(cel_mux::PROTOCOL);
    match protocol(p, pid).await {
        Ok(Some(v)) if v == want => return Ok(()),
        _ => {}
    }
    install_agent(p, pid).await.map_err(|e| {
        Error(format!(
            "cel-agent in the sandbox has no model relay of protocol {want}, and putting the current one in failed: {e}"
        ))
    })?;
    match protocol(p, pid).await? {
        Some(v) if v == want => Ok(()),
        v => bail!(
            "cel-agent in the sandbox speaks model relay protocol {v:?}; this host speaks {want}: run cel update"
        ),
    }
}

/// One link, from opening to its end; why it ended.
async fn one(id: &str, r: &Receipt, st: &mut Status) -> Result<String> {
    let p = Any::open(&r.provider)?;
    let Some(pid) = r.provider_id.clone() else {
        bail!("sandbox {id} has no provider id yet");
    };
    ready(&p, &pid).await?;
    // `$CEL_ROOT/bin/cel relay`, as the mail relay runs the agent.
    let argv = ["./bin/cel".to_string(), "relay".to_string()];
    let link = p.link(&pid, &argv, "/cel").await?;
    let crate::provider::Link {
        read,
        write,
        err,
        keep,
    } = link;
    // What the sandbox side says (it never writes outside its frames on
    // stdout) goes to the unit's journal, a line at a time.
    let tag = id.to_string();
    let logger = tokio::spawn(async move {
        let mut lines = BufReader::new(err).split(b'\n');
        while let Ok(Some(l)) = lines.next_segment().await {
            let l = String::from_utf8_lossy(&l[..l.len().min(ERR_LINE_MAX)]).into_owned();
            eprintln!("cel sandbox-lifecycle: {tag} model link: {}", l.trim_end());
        }
    });
    // The host PINGs every CEL_SANDBOX_LINK_PING_SECS (15); a link that
    // hears nothing for CEL_SANDBOX_LINK_DEAD_SECS (45) is dead.
    let mux = cel_mux::Acceptor::with_liveness(
        read,
        write,
        secs("CEL_SANDBOX_LINK_PING_SECS", 15.0),
        secs("CEL_SANDBOX_LINK_DEAD_SECS", 45.0),
    );
    st.opened += 1;
    set(id, st, "up", None);
    let addr = proxy_addr();
    // Streams a second past which the sandbox is flooding the host.
    let limit: u32 = std::env::var("CEL_SANDBOX_LINK_OPENS_PER_SEC")
        .ok()
        .and_then(|v| v.parse().ok())
        .filter(|&n| n > 0)
        .unwrap_or(200);
    let mut second = (Instant::now(), 0u32);
    let connects = std::sync::Arc::new(tokio::sync::Semaphore::new(CONNECTS));
    // The state file is written at most once a second, however many streams.
    let mut flush = tokio::time::interval(Duration::from_secs(1));
    let mut dirty = false;
    let why = 'link: loop {
        tokio::select! {
            why = mux.closed() => break why,
            _ = flush.tick() => {
                if std::mem::take(&mut dirty) {
                    save(id, st);
                }
            }
            inc = mux.accept() => {
                let Some(inc) = inc else { break mux.closed().await };
                if second.0.elapsed() >= Duration::from_secs(1) {
                    second = (Instant::now(), 0);
                }
                second.1 += 1;
                if second.1 > limit {
                    break format!(
                        "the sandbox opened more than {limit} streams in a second (CEL_SANDBOX_LINK_OPENS_PER_SEC): link closed"
                    );
                }
                st.streams += 1;
                dirty = true;
                // Reset by the sandbox already: nothing to connect.
                if !inc.is_open() {
                    continue;
                }
                let permit = tokio::select! {
                    p = connects.clone().acquire_owned() => match p {
                        Ok(p) => p,
                        Err(_) => continue,
                    },
                    why = mux.closed() => break 'link why,
                };
                let addr = addr.clone();
                tokio::spawn(async move {
                    let _permit = permit;
                    if !inc.is_open() {
                        return;
                    }
                    match tokio::time::timeout(CONNECT_MAX, tokio::net::TcpStream::connect(&addr)).await {
                        Ok(Ok(t)) => {
                            let _ = t.set_nodelay(true);
                            inc.pipe(t);
                        }
                        _ => inc.reset().await,
                    }
                });
            }
        }
    };
    save(id, st);
    drop(keep);
    logger.abort();
    Ok(why)
}

fn set(id: &str, st: &mut Status, state: &str, error: Option<String>) {
    if st.state != state {
        st.state = state.into();
        st.since = util::now();
    }
    if error.is_some() || state == "up" {
        st.error = error;
    }
    save(id, st);
}

/// One sandbox's link task: opens the link, and again whenever it ends,
/// while the sandbox is linkable; ends when it is not.
pub async fn run(id: String) {
    let mut st = Status {
        state: String::new(),
        since: util::now(),
        error: None,
        opened: 0,
        streams: 0,
    };
    let mut wait = WAIT_MIN;
    loop {
        let r = match receipt::load(&id) {
            Ok(r) if linkable(&r) => r,
            _ => {
                forget(&id);
                return;
            }
        };
        set(&id, &mut st, "connecting", None);
        let began = Instant::now();
        let why = match one(&id, &r, &mut st).await {
            Ok(why) => why,
            Err(e) => e.0,
        };
        if began.elapsed() >= STEADY {
            wait = WAIT_MIN;
        }
        eprintln!(
            "cel sandbox-lifecycle: {id} model link: {why}; opened again in {}s",
            wait.as_secs()
        );
        set(&id, &mut st, "down", Some(why));
        tokio::time::sleep(wait).await;
        wait = (wait * 2).min(WAIT_MAX);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_running_sandbox_with_a_token_and_a_provider_id_is_linked() {
        let mut r = Receipt {
            schema: receipt::SCHEMA,
            id: "sbx-1-a".into(),
            owner: "o".into(),
            workspace: "-".into(),
            provider: "fake".into(),
            provider_id: Some("fake-sbx-1-a".into()),
            purpose: "job".into(),
            requester: None,
            state: State::Running,
            token_sha256: Some("ab".into()),
            caps: Default::default(),
            usage: Default::default(),
            created_at: 1,
            updated_at: 1,
            last_active_at: 1,
            expires_at: 2,
            idle_secs: 0,
            note: None,
            agent: None,
            session: None,
            branch: None,
            pending_since: None,
            wake: None,
            relayed_at: 0,
            life: Default::default(),
        };
        assert!(linkable(&r));
        r.state = State::Stopped;
        assert!(!linkable(&r));
        r.state = State::Running;
        r.token_sha256 = None;
        assert!(!linkable(&r));
    }
}
