//! THE `daytona` PROVIDER: Daytona v2's HTTPS API (docs/sandboxes.md
//! "Daytona"), the platform API at `DAYTONA_API_URL` (default
//! https://api.daytona.com) and each sandbox's toolbox API at
//! `{toolbox_proxy_url}/{sandbox id}`. Endpoints, pinned from the published
//! OpenAPI documents (https://www.daytona.com/docs/openapi.json and
//! https://www.daytona.com/docs/toolbox-openapi.json, read 2026-12-03):
//!
//! | op      | call |
//! |---------|------|
//! | create  | `POST /sandboxes`, then `GET /sandboxes/{id}?wait=running`; `/cel` made by a toolbox process run as root |
//! | status  | `GET /sandboxes/{id}` |
//! | list    | `GET /sandboxes?limit=200&cursor=…` (`GET /sandboxes/search?labels=…` where that answers 410) |
//! | exec    | toolbox `POST /processes?waitMs=…&logs=base64`, `GET /processes/{id}/wait`, `GET /processes/{id}/logs`, `POST /processes:kill` |
//! | put     | toolbox `POST /files/folder`, `POST /files/upload` (multipart `file`), `POST /files/permissions` |
//! | get     | toolbox `GET /files/info`, `GET /files/download` |
//! | stop    | `POST /sandboxes/{id}/stop` (a persistent sandbox keeps its disk) |
//! | resume  | `POST /sandboxes/{id}/start` |
//! | destroy | `DELETE /sandboxes/{id}` |
//! | cost    | `GET /sandboxes/{id}`: size times running time at the published list prices |
//! | attach  | `GET /sandboxes/{id}` (its SSH gateway), `POST /sandboxes/{id}/access-token`, then the system `ssh` |
//!
//! HTTP goes through the system `curl` (a static musl build carries no C TLS
//! library): the key reaches it on stdin as a config line, never in argv,
//! never in an error, a log or a file of ours. Every call has a deadline (the
//! provider deadline, `CEL_SANDBOX_DEADLINE_SECS`) and a retry budget
//! (`CEL_SANDBOX_DAYTONA_RETRIES`, default 3): a 429, 500, 502, 503 or 504, or a
//! connection that never opened, is tried again with back-off while time is
//! left - except a process start, which is retried only when curl never
//! connected: Daytona does not document that a 429 or 503 there means the
//! command did not run, so a command never runs twice.
//!
//! Each sandbox is labelled `cel.sandbox` (the receipt id), `cel.owner`,
//! `cel.workspace` and `cel.managed=celestial`, made persistent (so it can
//! stop and resume), and given Daytona's own lifetime and idle limits as the
//! backstop if this host is gone: deleted at its ttl plus 10 minutes, stopped
//! after its idle time (2 hours when it has none) plus 10 minutes.
//!
//! A terminal (`attach`) is the system `ssh` (`CEL_SANDBOX_SSH` overrides
//! it) through Daytona's SSH gateway, with a token minted for that attach
//! alone: ssh only, five minutes (an open session outlives it). The token is
//! the ssh user name, so it is on ssh's command line for its life; it is never
//! printed, logged or written. ssh reads no user config and offers no key,
//! and checks the gateway against a known_hosts file of our own.

use serde_json::{json, Value};
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::provider::{check_path, deadline, Capabilities, ExecOut, Info, Provider, Spec};
use crate::{bail, boxconfig, paths, util, Error, Result};

/// `cel sandbox image push --provider daytona`: the agent image.
pub mod image;

pub const API_URL: &str = "https://api.daytona.com";
/// Published list prices (https://www.daytona.com/pricing, 2026-12-03), USD
/// per hour: a core (2 vCPUs) at the lowest tier (no CPU type requested),
/// a GiB of memory, a GiB of persistent disk. Billed per second.
pub const CORE_USD_H: f64 = 0.0706;
pub const MEM_GIB_USD_H: f64 = 0.0113;
pub const DISK_GIB_USD_H: f64 = 0.000108;
/// Daytona's longest lifetime timeout (`timeout_seconds` maximum).
const LIFETIME_MAX: u64 = 86_400;
/// Daytona's limits sit this far past the reaper's, so the reaper acts first.
const BACKSTOP_MARGIN: u64 = 600;
const IDLE_BACKSTOP: u64 = 7_200;
/// Output kept per stream from one exec, and the most log pages read.
const EXEC_OUT_MAX: usize = 4 << 20;
const LOG_PAGES_MAX: usize = 10_000;
/// Any other answer is refused past this size.
const JSON_MAX: usize = 8 << 20;
const RETRYABLE: &[u16] = &[429, 500, 502, 503, 504];
/// An attach's token: ssh only, no preview ports, five minutes.
const SSH_TOKEN_TTL: u64 = 300;
/// The only environment the curl child gets: where programs, certificates
/// and the box's own outbound proxy are. No credential is among them.
const CURL_ENV: &[&str] = &[
    "PATH",
    "LANG",
    "LC_ALL",
    "TMPDIR",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "CURL_CA_BUNDLE",
    "HTTPS_PROXY",
    "https_proxy",
    "NO_PROXY",
    "no_proxy",
];

/// The API key; never printed (it has no Display, and Debug hides it).
struct Key(String);
impl std::fmt::Debug for Key {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Key(<hidden>)")
    }
}

pub struct Daytona {
    api: String,
    key: Key,
    cores: f64,
    memory_mib: u64,
    image: Option<String>,
    region: Option<String>,
}

/// The lifecycle unit's key file, where the owner puts `DAYTONA_API_KEY`.
pub fn key_file() -> PathBuf {
    paths::keys().join("lifecycle.env")
}

/// `DAYTONA_API_KEY` from the environment (the lifecycle unit's
/// EnvironmentFile), else from that same file.
fn find_key() -> Result<Option<String>> {
    if let Some(k) = std::env::var("DAYTONA_API_KEY")
        .ok()
        .filter(|k| !k.is_empty())
    {
        return Ok(Some(k));
    }
    let text = match fs::read_to_string(key_file()) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => bail!("cannot read the lifecycle unit's key file: {}", e.kind()),
    };
    Ok(text.lines().find_map(|l| {
        let v = l.trim().strip_prefix("DAYTONA_API_KEY=")?.trim();
        let v = v
            .strip_prefix('"')
            .and_then(|x| x.strip_suffix('"'))
            .or_else(|| v.strip_prefix('\'').and_then(|x| x.strip_suffix('\'')))
            .unwrap_or(v);
        (!v.is_empty()).then(|| v.to_string())
    }))
}

/// Whether a Daytona key is configured: the reaper looks at Daytona then,
/// receipts or not, so a sandbox nobody recorded is still seen.
pub fn configured() -> bool {
    matches!(find_key(), Ok(Some(_)))
}

fn env_num<T: std::str::FromStr>(k: &str, d: T) -> T {
    std::env::var(k)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(d)
}

/// Percent-encodes a query value or path segment.
fn q(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                (b as char).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}

/// `running`, `stopped`, `starting`, or Daytona's own word.
fn state_word(s: &str) -> String {
    match s {
        "running" => "running",
        "stopped" | "stopping" | "paused" | "pausing" => "stopped",
        "queued" | "pending" | "assigned" | "booting" => "starting",
        other => other,
    }
    .into()
}

fn info_of(v: &Value) -> Info {
    let labels = &v["labels"];
    Info {
        provider_id: v["id"].as_str().unwrap_or_default().to_string(),
        cel_id: labels["cel.sandbox"].as_str().map(String::from),
        owner: labels["cel.owner"].as_str().map(String::from),
        state: state_word(v["status"].as_str().unwrap_or_default()),
    }
}

/// What a sandbox of this description costs per second at list price: its
/// CPU and memory guarantee or ceiling, whichever is larger (Daytona bills
/// use above the guarantee), and its persistent disk.
pub fn usd_per_sec(v: &Value) -> f64 {
    let f = |k: &str| v[k].as_f64().unwrap_or(0.0);
    let cores = f("cores_max").max(f("cpu"));
    let mem_gib = f("memory_max_mib").max(f("memory_mib")) / 1024.0;
    let disk_gib = f("disk_max_mib").max(f("disk_mib")) / 1024.0;
    (cores * CORE_USD_H + mem_gib * MEM_GIB_USD_H + disk_gib * DISK_GIB_USD_H) / 3600.0
}

/// The SSH gateway a sandbox names: its host and port.
fn ssh_gateway(v: &Value) -> Result<(String, u16)> {
    let host = v["ssh_gateway_host"].as_str().unwrap_or_default();
    let port = v["ssh_gateway_port"]
        .as_u64()
        .and_then(|p| u16::try_from(p).ok())
        .filter(|&p| p > 0);
    let host_ok = !host.is_empty()
        && !host.starts_with('-')
        && host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-');
    match port {
        Some(p) if host_ok => Ok((host.to_string(), p)),
        _ => bail!(
            "daytona names no SSH gateway for this sandbox, so there is no terminal to attach to"
        ),
    }
}

/// Whether `pid` may be the sandbox half of the ssh user name. Daytona's
/// OpenAPI gives the sandbox id no pattern (a plain string; the SSH docs say
/// a region-tagged id or a bare UUID), so this is letters, digits and `-`,
/// not starting with `-`: never an ssh option, never a `#` or `@`.
fn ssh_id_ok(pid: &str) -> bool {
    !pid.is_empty()
        && !pid.starts_with('-')
        && pid.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// What the gateway's shell runs: `cd <workdir> && exec <argv...>`, each one
/// a single shell word - the program local-docker's attach runs, in the same
/// folder.
fn remote_command(argv: &[String], workdir: &str) -> String {
    let mut c = format!("cd {} && exec", util::sh_quote(workdir));
    for a in argv {
        c.push(' ');
        c.push_str(&util::sh_quote(a));
    }
    c
}

/// One HTTP answer, or why there was none.
enum Once {
    Answer(u16, Vec<u8>),
    /// The connection never opened: safe to try again whatever the call.
    Unsent(String),
    Failed(String),
}

#[derive(Clone, Copy, PartialEq)]
enum Retry {
    /// Idempotent: any retryable answer or failure is tried again.
    Safe,
    /// Not idempotent: only a request that never left (curl could not resolve
    /// or connect).
    Unsent,
}

enum Body<'a> {
    None,
    Json(&'a Value),
    /// A multipart form with one part named `file`.
    File(&'a [u8]),
}

/// A request body on disk for curl: 0600 in a 0700 folder, removed on drop.
struct Tmp(PathBuf);
impl Tmp {
    fn new(data: &[u8]) -> Result<Tmp> {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let dir = paths::tmp();
        fs::create_dir_all(&dir)?;
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
        let p = dir.join(format!(
            "daytona-{}-{}",
            std::process::id(),
            util::random_hex(6)?
        ));
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&p)?;
        let t = Tmp(p);
        f.write_all(data)?;
        Ok(t)
    }
}
impl Drop for Tmp {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// The path of a URL, for messages: no scheme, host or query.
fn shown(url: &str) -> &str {
    let rest = url.split_once("://").map(|(_, r)| r).unwrap_or(url);
    let path = rest.find('/').map(|i| &rest[i..]).unwrap_or("/");
    path.split('?').next().unwrap_or(path)
}

/// The sentence in a Daytona error body (`ErrorBody` or the toolbox's
/// `ErrorEnvelope`: `code` and `message`), else the start of the body.
fn error_text(st: u16, b: &[u8]) -> String {
    let v: Value = serde_json::from_slice(b).unwrap_or(Value::Null);
    let msg = v["message"].as_str().map(String::from).unwrap_or_else(|| {
        String::from_utf8_lossy(&b[..b.len().min(300)])
            .chars()
            .filter(|c| !c.is_control())
            .collect()
    });
    match v["code"].as_str() {
        Some(c) => format!("{} ({c}, HTTP {st})", msg.trim()),
        None => format!("{} (HTTP {st})", msg.trim()),
    }
}

impl Daytona {
    pub fn open() -> Result<Daytona> {
        let Some(key) = find_key()? else {
            bail!(
                "no DAYTONA_API_KEY: the owner puts it in {} (the lifecycle unit's key file)",
                key_file().display()
            );
        };
        // It goes into a curl config line between double quotes.
        if !key
            .bytes()
            .all(|b| b.is_ascii_graphic() && b != b'"' && b != b'\\')
        {
            bail!("DAYTONA_API_KEY has characters an API key never has");
        }
        let api = std::env::var("DAYTONA_API_URL")
            .ok()
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| API_URL.into())
            .trim_end_matches('/')
            .to_string();
        if !boxconfig::secure_url(&api) {
            bail!("DAYTONA_API_URL must be https (or http to this machine's loopback): {api}");
        }
        Ok(Daytona {
            api,
            key: Key(key),
            cores: env_num("CEL_SANDBOX_DAYTONA_CORES", 1.0),
            memory_mib: env_num("CEL_SANDBOX_DAYTONA_MEMORY_MIB", 4096),
            image: std::env::var("CEL_SANDBOX_DAYTONA_IMAGE")
                .ok()
                .filter(|v| !v.is_empty()),
            region: std::env::var("CEL_SANDBOX_DAYTONA_REGION")
                .ok()
                .filter(|v| !v.is_empty()),
        })
    }

    /// One curl run: the answer's status and body (at most `limit` bytes).
    async fn once(
        &self,
        method: &str,
        url: &str,
        body: Option<(bool, &Tmp)>,
        limit: usize,
        left: Duration,
    ) -> Once {
        let mut c = tokio::process::Command::new(
            std::env::var("CEL_SANDBOX_CURL").unwrap_or_else(|_| "curl".into()),
        );
        c.args([
            // No ~/.curlrc: what curl does is this argv and nothing else.
            "--disable",
            "--silent",
            "--show-error",
            "--globoff",
            "--proto",
            "=https,http",
        ])
        .args(["--config", "-", "--request", method])
        .args([
            "--max-time",
            &format!("{:.3}", left.as_secs_f64().max(0.001)),
        ])
        .args(["--max-filesize", &limit.to_string()])
        .args(["--header", "accept: application/json"])
        .args([
            "--output",
            "-",
            "--write-out",
            "%{stderr}\ncel-http:%{http_code}\n",
        ]);
        match body {
            Some((false, t)) => {
                c.args(["--header", "content-type: application/json"])
                    .arg("--data-binary")
                    .arg(format!("@{}", t.0.display()));
            }
            Some((true, t)) => {
                c.arg("--form").arg(format!(
                    "file=@{};filename=upload;type=application/octet-stream",
                    t.0.display()
                ));
            }
            None => {}
        }
        c.arg(url)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        // Nothing of this process's environment but what curl needs: no
        // credential (the Daytona key included) reaches the child.
        c.env_clear();
        for k in CURL_ENV {
            if let Some(v) = std::env::var_os(k) {
                c.env(k, v);
            }
        }
        let mut ch = match c.spawn() {
            Ok(ch) => ch,
            Err(e) => return Once::Failed(format!("cannot run curl: {e}")),
        };
        if let Some(mut si) = ch.stdin.take() {
            let line = format!("header = \"Authorization: Bearer {}\"\n", self.key.0);
            if si.write_all(line.as_bytes()).await.is_err() {
                return Once::Failed("curl did not take its configuration".into());
            }
        }
        let (Some(so), Some(se)) = (ch.stdout.take(), ch.stderr.take()) else {
            return Once::Failed("curl has no output pipes".into());
        };
        let run = async {
            let (mut out, mut err) = (Vec::new(), Vec::new());
            let (mut so, mut se) = (so.take(limit as u64 + 1), se.take(64 << 10));
            let (a, b) = tokio::join!(so.read_to_end(&mut out), se.read_to_end(&mut err));
            a.and(b)?;
            // Over the limit: curl would block writing the rest.
            if out.len() > limit {
                let _ = ch.kill().await;
            }
            let st = ch.wait().await?;
            Ok::<_, std::io::Error>((st, out, err))
        };
        let (st, out, err) = match tokio::time::timeout(left + Duration::from_secs(2), run).await {
            Ok(Ok(r)) => r,
            Ok(Err(e)) => return Once::Failed(format!("curl: {e}")),
            Err(_) => return Once::Failed("timed out".into()),
        };
        let err = String::from_utf8_lossy(&err);
        let code = err
            .lines()
            .rev()
            .find_map(|l| l.strip_prefix("cel-http:"))
            .and_then(|c| c.trim().parse::<u16>().ok())
            .unwrap_or(0);
        let said = err
            .lines()
            .find(|l| !l.trim().is_empty() && !l.starts_with("cel-http:"))
            .unwrap_or("")
            .trim()
            .to_string();
        if out.len() > limit {
            return Once::Failed(format!("answer over the {limit} byte limit"));
        }
        match st.code() {
            Some(0) if code > 0 => Once::Answer(code, out),
            // couldn't resolve, couldn't connect
            Some(6 | 7) => Once::Unsent(said),
            Some(28) => Once::Failed("timed out".into()),
            Some(63) => Once::Failed(format!("answer over the {limit} byte limit")),
            _ => Once::Failed(if said.is_empty() {
                format!("curl exited {st}")
            } else {
                said
            }),
        }
    }

    /// A request with the deadline `until` and the retry budget; the status
    /// and body of the last answer.
    async fn http(
        &self,
        method: &str,
        url: &str,
        body: Body<'_>,
        limit: usize,
        retry: Retry,
        until: Instant,
    ) -> Result<(u16, Vec<u8>)> {
        if !boxconfig::secure_url(url) {
            bail!("refusing to send the key to {}: not https", shown(url));
        }
        let what = format!("daytona {method} {}", shown(url));
        let tmp = match body {
            Body::None => None,
            Body::Json(v) => Some((false, Tmp::new(v.to_string().as_bytes())?)),
            Body::File(d) => Some((true, Tmp::new(d)?)),
        };
        let budget: u32 = env_num("CEL_SANDBOX_DAYTONA_RETRIES", 3);
        let mut tries = 0u32;
        loop {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                bail!("{what}: no answer within the deadline ({tries} attempts)");
            }
            tries += 1;
            let r = self
                .once(method, url, tmp.as_ref().map(|(f, t)| (*f, t)), limit, left)
                .await;
            let (again, hint, why) = match r {
                Once::Answer(st, b) if RETRYABLE.contains(&st) => {
                    let ok = retry == Retry::Safe;
                    let hint = serde_json::from_slice::<Value>(&b)
                        .ok()
                        .and_then(|v| v["retry_after_seconds"].as_u64())
                        .filter(|&s| s > 0);
                    if !ok {
                        return Ok((st, b));
                    }
                    (true, hint, error_text(st, &b))
                }
                Once::Answer(st, b) => return Ok((st, b)),
                Once::Unsent(e) => (
                    true,
                    None,
                    if e.is_empty() {
                        "no connection".into()
                    } else {
                        e
                    },
                ),
                Once::Failed(e) => (retry == Retry::Safe, None, e),
            };
            if !again || tries > budget {
                bail!(
                    "{what}: {why} (after {tries} attempt{})",
                    if tries == 1 { "" } else { "s" }
                );
            }
            let wait = hint
                .map(Duration::from_secs)
                .unwrap_or_else(|| Duration::from_millis(500 << (tries - 1).min(4)));
            if Instant::now() + wait >= until {
                bail!("{what}: {why} (after {tries} attempts; no time left for another)");
            }
            tokio::time::sleep(wait).await;
        }
    }

    /// A platform API call that must succeed: its JSON (Null when empty).
    async fn api(
        &self,
        method: &str,
        path: &str,
        body: Option<&Value>,
        retry: Retry,
        until: Instant,
    ) -> Result<Value> {
        let b = body.map(Body::Json).unwrap_or(Body::None);
        let (st, out) = self
            .http(
                method,
                &format!("{}{path}", self.api),
                b,
                JSON_MAX,
                retry,
                until,
            )
            .await?;
        if !(200..300).contains(&st) {
            bail!("daytona {method} {}: {}", shown(path), error_text(st, &out));
        }
        if out.is_empty() {
            return Ok(Value::Null);
        }
        Ok(serde_json::from_slice(&out)?)
    }

    async fn sandbox(&self, pid: &str, until: Instant) -> Result<Value> {
        self.api(
            "GET",
            &format!("/sandboxes/{}", q(pid)),
            None,
            Retry::Safe,
            until,
        )
        .await
    }

    /// Waits (Daytona's own long poll) until the sandbox is `want` or ends
    /// somewhere it cannot leave.
    async fn wait_for(&self, pid: &str, want: &str, until: Instant) -> Result<Value> {
        loop {
            let left = until.saturating_duration_since(Instant::now());
            let ms = left.as_millis().saturating_sub(2_000).min(30_000);
            let v = self
                .api(
                    "GET",
                    &format!("/sandboxes/{}?wait={want}&timeout_ms={ms}", q(pid)),
                    None,
                    Retry::Safe,
                    until,
                )
                .await?;
            let st = v["status"].as_str().unwrap_or_default();
            if st == want {
                return Ok(v);
            }
            if matches!(st, "failed" | "lost" | "deleted" | "deleting") {
                let why = v["error"].as_str().unwrap_or("");
                bail!(
                    "sandbox {pid} is {st} while waiting for {want}{}",
                    if why.is_empty() {
                        String::new()
                    } else {
                        format!(": {why}")
                    }
                );
            }
            if Instant::now() + Duration::from_secs(2) >= until {
                bail!("sandbox {pid} is still {st}, not {want}, at the deadline");
            }
        }
    }

    /// The sandbox's toolbox base URL: `{toolbox_proxy_url}/{id}`.
    async fn toolbox(&self, pid: &str, until: Instant) -> Result<String> {
        let v = self.sandbox(pid, until).await?;
        if v["status"].as_str() != Some("running") {
            bail!(
                "sandbox {pid} is {}",
                v["status"].as_str().unwrap_or("unknown")
            );
        }
        let Some(base) = v["toolbox_proxy_url"].as_str().filter(|s| !s.is_empty()) else {
            bail!("daytona gave sandbox {pid} no toolbox URL");
        };
        let tb = format!("{}/{}", base.trim_end_matches('/'), q(pid));
        if !boxconfig::secure_url(&tb) {
            bail!("daytona gave sandbox {pid} a toolbox URL that is not https");
        }
        Ok(tb)
    }

    /// A toolbox call (`{tb}{path}`) that must succeed: its body.
    #[allow(clippy::too_many_arguments)]
    async fn tool(
        &self,
        tb: &str,
        method: &str,
        path: &str,
        body: Body<'_>,
        limit: usize,
        retry: Retry,
        until: Instant,
    ) -> Result<Vec<u8>> {
        let (st, out) = self
            .http(method, &format!("{tb}{path}"), body, limit, retry, until)
            .await?;
        if !(200..300).contains(&st) {
            bail!(
                "daytona toolbox {method} {}: {}",
                shown(path),
                error_text(st, &out)
            );
        }
        Ok(out)
    }

    /// Starts a process and waits for it (at most `timeout`); a process past
    /// it is killed with everything it started (its tag).
    async fn run(
        &self,
        tb: &str,
        argv: &[String],
        cwd: &str,
        user: Option<&str>,
        timeout: Duration,
        until: Instant,
    ) -> Result<ExecOut> {
        let tag = format!("cel-{}", util::random_hex(6)?);
        let mut req = json!({
            "kind": "exec",
            "argv": argv,
            "cwd": cwd,
            "tag": tag,
            "timeoutMs": timeout.as_millis() as u64,
        });
        if let Some(u) = user {
            req["user"] = json!(u);
        }
        let wait_ms = timeout.as_millis().min(600_000) as u64;
        let started = Instant::now();
        let b = self
            .tool(
                tb,
                "POST",
                &format!("/processes?waitMs={wait_ms}"),
                Body::Json(&req),
                JSON_MAX,
                Retry::Unsent,
                until,
            )
            .await?;
        let mut p: Value = serde_json::from_slice(&b)?;
        let id = p["id"]
            .as_str()
            .ok_or_else(|| Error::new("daytona started a process without an id"))?
            .to_string();
        // `state` is terminal once it exits; `/wait` only long-polls (its own
        // `timed_out` means the poll ran out), so the record is read after it.
        let terminal = |v: &Value| v["state"] == "terminal" || v["exitedAt"].is_string();
        while !terminal(&p) {
            let left = timeout.saturating_sub(started.elapsed());
            if left.is_zero() || Instant::now() >= until {
                let _ = self
                    .tool(
                        tb,
                        "POST",
                        "/processes:kill",
                        Body::Json(&json!({"tag": tag})),
                        JSON_MAX,
                        Retry::Safe,
                        until + Duration::from_secs(15),
                    )
                    .await;
                bail!(
                    "command ran past its {}s timeout and was killed",
                    timeout.as_secs()
                );
            }
            let ms = left.as_millis().min(60_000);
            self.tool(
                tb,
                "GET",
                &format!("/processes/{}/wait?timeoutMs={ms}", q(&id)),
                Body::None,
                JSON_MAX,
                Retry::Safe,
                until,
            )
            .await?;
            let b = self
                .tool(
                    tb,
                    "GET",
                    &format!("/processes/{}", q(&id)),
                    Body::None,
                    JSON_MAX,
                    Retry::Safe,
                    until,
                )
                .await?;
            p = serde_json::from_slice(&b)?;
        }
        if p["reason"] == "timed_out" {
            bail!(
                "command ran past its {}s timeout and was killed",
                timeout.as_secs()
            );
        }
        let (mut out, mut err) = (Vec::new(), Vec::new());
        let mut cursor = String::new();
        for _ in 0..LOG_PAGES_MAX {
            let b = self
                .tool(
                    tb,
                    "GET",
                    &format!(
                        "/processes/{}/logs?encoding=base64&limit=1000&cursor={}",
                        q(&id),
                        q(&cursor)
                    ),
                    Body::None,
                    JSON_MAX,
                    Retry::Safe,
                    until,
                )
                .await?;
            let page: Value = serde_json::from_slice(&b)?;
            let frames = page["frames"].as_array().cloned().unwrap_or_default();
            for f in &frames {
                let dst = match f["channel"].as_str() {
                    Some("stdout") => &mut out,
                    Some("stderr") => &mut err,
                    _ => continue,
                };
                let data =
                    crate::docker::base64_decode(f["data"].as_str().unwrap_or("").as_bytes())
                        .ok_or_else(|| Error::new("daytona sent a log frame that is not base64"))?;
                let room = EXEC_OUT_MAX.saturating_sub(dst.len());
                dst.extend_from_slice(&data[..data.len().min(room)]);
            }
            let next = page["nextCursor"].as_str().unwrap_or("").to_string();
            if page["eof"].as_bool().unwrap_or(true) || frames.is_empty() || next == cursor {
                break;
            }
            cursor = next;
        }
        Ok(ExecOut {
            exit: p["exitCode"].as_i64().unwrap_or(-1),
            stdout: String::from_utf8_lossy(&out).into_owned(),
            stderr: String::from_utf8_lossy(&err).into_owned(),
        })
    }

    /// The running-time meter: what this sandbox has cost over all its runs.
    /// Daytona reports only the latest run (`started_at`, `stopped_at`), so
    /// each run's last figure is banked when a new run is seen.
    fn meter(&self, pid: &str, v: &Value, now: u64) -> Result<f64> {
        let rate = usd_per_sec(v);
        // The latest run's start; one Daytona does not give (or garbles) is
        // taken as the sandbox's creation, never as no time at all.
        let started = [&v["started_at"], &v["created_at"]]
            .iter()
            .filter_map(|x| x.as_str())
            .find(|x| util::rfc3339(x).is_some())
            .unwrap_or("")
            .to_string();
        let run_usd = match util::rfc3339(&started) {
            None => 0.0,
            Some(s) => {
                let end = match v["status"].as_str().unwrap_or_default() {
                    "running" | "stopping" | "pausing" => now,
                    _ => v["stopped_at"]
                        .as_str()
                        .and_then(util::rfc3339)
                        .filter(|&e| e >= s)
                        .unwrap_or(now),
                };
                end.saturating_sub(s) as f64 * rate
            }
        };
        let dir = paths::meters();
        fs::create_dir_all(&dir)?;
        let name: String = pid
            .bytes()
            .map(|b| {
                if b.is_ascii_alphanumeric() || b == b'-' || b == b'_' {
                    (b as char).to_string()
                } else {
                    format!("%{b:02X}")
                }
            })
            .collect();
        let f = dir.join(format!("{name}.json"));
        let lock = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(dir.join(format!("{name}.lock")))?;
        lock.lock()?;
        let mut m: Value = fs::read_to_string(&f)
            .ok()
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or_else(|| json!({"banked_usd": 0.0, "run": "", "run_usd": 0.0}));
        let mut banked = m["banked_usd"].as_f64().unwrap_or(0.0);
        let mut run_usd = run_usd;
        if m["run"].as_str() == Some(started.as_str()) {
            run_usd = run_usd.max(m["run_usd"].as_f64().unwrap_or(0.0));
        } else {
            banked += m["run_usd"].as_f64().unwrap_or(0.0);
        }
        m = json!({"banked_usd": banked, "run": started, "run_usd": run_usd});
        let tmp = dir.join(format!(".{name}.{}.tmp", std::process::id()));
        fs::write(&tmp, m.to_string())?;
        fs::rename(&tmp, &f)?;
        Ok(banked + run_usd)
    }
}

impl Provider for Daytona {
    fn name(&self) -> &'static str {
        "daytona"
    }
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            attach: true,
            billed: true,
            stop_resume: true,
        }
    }

    async fn create(&self, spec: &Spec) -> Result<String> {
        let until = Instant::now() + deadline();
        if spec.ttl_secs + BACKSTOP_MARGIN > LIFETIME_MAX {
            bail!(
                "a daytona sandbox lives at most {} minutes (Daytona's lifetime limit, less a {}-minute margin): lower --ttl",
                (LIFETIME_MAX - BACKSTOP_MARGIN) / 60,
                BACKSTOP_MARGIN / 60
            );
        }
        let idle = if spec.idle_secs > 0 {
            spec.idle_secs
        } else {
            IDLE_BACKSTOP
        };
        let env: serde_json::Map<String, Value> = spec
            .env
            .iter()
            .map(|(k, v)| (k.clone(), json!(v)))
            .collect();
        // No egress but the hosts the spec names (the public model proxy).
        let policy = if spec.egress.is_empty() {
            json!({ "block_all": true })
        } else {
            json!({ "block_all": true, "allow_domains": spec.egress })
        };
        let mut body = json!({
            "name": format!("cel-{}", spec.id),
            "labels": {
                "cel.sandbox": spec.id,
                "cel.owner": spec.owner,
                "cel.workspace": spec.workspace,
                "cel.managed": "celestial",
            },
            "env": env,
            "persistent": true,
            "cores_max": self.cores,
            "memory_max_mib": self.memory_mib,
            "network_policy": policy,
            "lifecycle_policy": {
                "timeout_seconds": spec.ttl_secs + BACKSTOP_MARGIN,
                "on_timeout": "delete",
                "idle_expiry_seconds": idle + BACKSTOP_MARGIN,
                "on_idle_timeout": "stop",
            },
            // The receipt id: a retried create is the same create.
            "idempotency_key": spec.id,
            "wait_seconds": 0,
        });
        if let Some(i) = spec.image.as_ref().or(self.image.as_ref()) {
            body["image"] = json!(i);
        }
        if let Some(r) = &self.region {
            body["region_id"] = json!(r);
        }
        let v = self
            .api("POST", "/sandboxes", Some(&body), Retry::Safe, until)
            .await?;
        let Some(pid) = v["id"].as_str().map(String::from) else {
            bail!("daytona accepted the create but named no sandbox");
        };
        self.wait_for(&pid, "running", until).await?;
        // `/cel` is Celestial's folder in every sandbox; the toolbox writes as
        // the sandbox's own user, so root makes it theirs.
        let tb = self.toolbox(&pid, until).await?;
        let t = Duration::from_secs(30);
        let me = self
            .run(&tb, &["id".into(), "-u".into()], "/", None, t, until)
            .await?;
        let uid = me.stdout.trim().to_string();
        if me.exit != 0 || uid.is_empty() || !uid.bytes().all(|b| b.is_ascii_digit()) {
            bail!("sandbox {pid}: cannot tell its user ({})", me.stderr.trim());
        }
        let mk = self
            .run(
                &tb,
                &[
                    "sh".into(),
                    "-c".into(),
                    "mkdir -p /cel && chown \"$1\" /cel".into(),
                    "sh".into(),
                    uid,
                ],
                "/",
                Some("root"),
                t,
                until,
            )
            .await?;
        if mk.exit != 0 {
            bail!("sandbox {pid}: cannot make /cel: {}", mk.stderr.trim());
        }
        Ok(pid)
    }

    /// The system `ssh` through the sandbox's SSH gateway, on this terminal,
    /// with a token minted for this attach alone; ssh's exit status.
    async fn attach(&self, pid: &str, argv: &[String], workdir: &str) -> Result<i64> {
        check_path(workdir)?;
        if !ssh_id_ok(pid) {
            bail!("{pid:?} is not a Daytona sandbox id: no terminal to attach to");
        }
        if argv.is_empty() {
            bail!("nothing to run");
        }
        let until = Instant::now() + deadline();
        let v = self.sandbox(pid, until).await?;
        let st = v["status"].as_str().unwrap_or_default();
        if st != "running" {
            bail!(
                "sandbox {pid} is {} at Daytona: resume it first",
                state_word(st)
            );
        }
        let (host, port) = ssh_gateway(&v)?;
        // A fresh token every time; minting one is safe to retry.
        let t = self
            .api(
                "POST",
                &format!("/sandboxes/{}/access-token", q(pid)),
                Some(&json!({ "operations": ["ssh"], "ports": [], "ttl_seconds": SSH_TOKEN_TTL })),
                Retry::Safe,
                until,
            )
            .await?;
        let token = t["access_token"].as_str().unwrap_or_default();
        // It is the ssh user name: one word, nothing ssh reads as a separator.
        if token.is_empty() || !token.bytes().all(|b| b.is_ascii_graphic() && b != b'@') {
            bail!("daytona minted no usable access token for sandbox {pid}");
        }
        // Our own known_hosts, in a folder of the host's alone.
        let dir = paths::root().join("ssh");
        fs::create_dir_all(&dir)?;
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
        }
        let known = dir.join("known_hosts");
        let known = known
            .to_str()
            .filter(|k| !k.bytes().any(|b| b.is_ascii_whitespace() || b == b'"'))
            .ok_or_else(|| {
                Error(format!(
                    "{} cannot be an ssh option (spaces or quotes)",
                    known.display()
                ))
            })?;
        let ssh = std::env::var("CEL_SANDBOX_SSH")
            .ok()
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| "ssh".into());
        let mut c = tokio::process::Command::new(&ssh);
        c.args(["-F", "/dev/null", "-o"])
            .arg(format!("UserKnownHostsFile={known}"))
            .args([
                "-o",
                "StrictHostKeyChecking=accept-new",
                "-o",
                "IdentitiesOnly=yes",
                "-o",
                "IdentityFile=/dev/null",
                "-o",
                "GlobalKnownHostsFile=/dev/null",
                "-o",
                "LogLevel=QUIET",
                "-p",
            ])
            .arg(port.to_string())
            .arg("-t")
            .arg(format!("{pid}#{token}@{host}"))
            .arg("--")
            .arg(remote_command(argv, workdir))
            // No agent to offer keys from, and no provider key in its env.
            .env_remove("SSH_AUTH_SOCK")
            .env_remove("DAYTONA_API_KEY")
            .stdin(Stdio::inherit())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit());
        let st = c
            .status()
            .await
            .map_err(|e| Error(format!("cannot run {ssh}: {e}")))?;
        match st.code() {
            Some(255) => bail!(
                "ssh could not reach sandbox {pid} through Daytona's SSH gateway {host}:{port}, or lost it (ssh exit 255)"
            ),
            Some(c) => Ok(i64::from(c)),
            None => bail!("ssh to sandbox {pid} ended by a signal"),
        }
    }

    async fn resolve(&self, cel_id: &str) -> Result<Option<Info>> {
        Ok(self
            .list()
            .await?
            .into_iter()
            .find(|i| i.cel_id.as_deref() == Some(cel_id)))
    }

    async fn status(&self, pid: &str) -> Result<Info> {
        let v = self.sandbox(pid, Instant::now() + deadline()).await?;
        Ok(info_of(&v))
    }

    async fn list(&self) -> Result<Vec<Info>> {
        let until = Instant::now() + deadline();
        let mut out = Vec::new();
        let mut cursor = String::new();
        let path_of = |c: &str| {
            format!(
                "/sandboxes?limit=200{}",
                if c.is_empty() {
                    String::new()
                } else {
                    format!("&cursor={}", q(c))
                }
            )
        };
        let mut search = false;
        for _ in 0..1000 {
            let path = if search {
                let labels = q(r#"{"cel.managed":"celestial"}"#);
                format!(
                    "/sandboxes/search?limit=200&labels={labels}{}",
                    if cursor.is_empty() {
                        String::new()
                    } else {
                        format!("&cursor={}", q(&cursor))
                    }
                )
            } else {
                path_of(&cursor)
            };
            let (st, b) = self
                .http(
                    "GET",
                    &format!("{}{path}", self.api),
                    Body::None,
                    JSON_MAX,
                    Retry::Safe,
                    until,
                )
                .await?;
            // This deployment lists through search (410 GONE): start over there.
            if st == 410 && !search {
                search = true;
                cursor.clear();
                continue;
            }
            if !(200..300).contains(&st) {
                bail!("daytona GET /sandboxes: {}", error_text(st, &b));
            }
            let page: Value = serde_json::from_slice(&b)?;
            for v in page["sandboxes"].as_array().into_iter().flatten() {
                if v["labels"]["cel.sandbox"].is_string()
                    && !matches!(v["status"].as_str(), Some("deleted"))
                {
                    out.push(info_of(v));
                }
            }
            match page["next_cursor"].as_str() {
                Some(c) if !c.is_empty() && c != cursor => cursor = c.to_string(),
                _ => return Ok(out),
            }
        }
        bail!("daytona: the sandbox listing did not end")
    }

    async fn exec(
        &self,
        pid: &str,
        argv: &[String],
        workdir: &str,
        timeout: Duration,
    ) -> Result<ExecOut> {
        check_path(workdir)?;
        if argv.is_empty() {
            bail!("nothing to run");
        }
        let until = Instant::now() + timeout + deadline();
        let tb = self.toolbox(pid, until).await?;
        self.tool(
            &tb,
            "POST",
            &format!("/files/folder?path={}", q(workdir)),
            Body::None,
            JSON_MAX,
            Retry::Safe,
            until,
        )
        .await?;
        self.run(&tb, argv, workdir, None, timeout, until).await
    }

    async fn put(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()> {
        check_path(path)?;
        let until = Instant::now() + deadline();
        let tb = self.toolbox(pid, until).await?;
        let dir = match path.rsplit_once('/') {
            Some(("", _)) | None => "/",
            Some((d, _)) => d,
        };
        self.tool(
            &tb,
            "POST",
            &format!("/files/folder?path={}", q(dir)),
            Body::None,
            JSON_MAX,
            Retry::Safe,
            until,
        )
        .await?;
        self.tool(
            &tb,
            "POST",
            &format!("/files/upload?path={}", q(path)),
            Body::File(data),
            JSON_MAX,
            Retry::Safe,
            until,
        )
        .await?;
        self.tool(
            &tb,
            "POST",
            &format!(
                "/files/permissions?path={}&mode={}",
                q(path),
                q(&format!("{mode:o}"))
            ),
            Body::None,
            JSON_MAX,
            Retry::Safe,
            until,
        )
        .await?;
        Ok(())
    }

    async fn get(&self, pid: &str, path: &str, max: u64) -> Result<Vec<u8>> {
        check_path(path)?;
        let until = Instant::now() + deadline();
        let tb = self.toolbox(pid, until).await?;
        let (st, b) = self
            .http(
                "GET",
                &format!("{tb}/files/info?path={}", q(path)),
                Body::None,
                JSON_MAX,
                Retry::Safe,
                until,
            )
            .await?;
        if st == 404 {
            bail!("no file {path} in the sandbox");
        }
        if !(200..300).contains(&st) {
            bail!("daytona toolbox GET /files/info: {}", error_text(st, &b));
        }
        let info: Value = serde_json::from_slice(&b)?;
        if info["isDir"].as_bool() == Some(true) {
            bail!("{path} is a folder, not a file");
        }
        let size = info["size"]
            .as_u64()
            .ok_or_else(|| Error(format!("daytona did not say how large {path} is")))?;
        if size > max {
            bail!("{path} is {size} bytes, over the {max} byte limit");
        }
        self.tool(
            &tb,
            "GET",
            &format!("/files/download?path={}", q(path)),
            Body::None,
            max as usize,
            Retry::Safe,
            until,
        )
        .await
    }

    async fn stop(&self, pid: &str) -> Result<()> {
        let until = Instant::now() + deadline();
        self.api(
            "POST",
            &format!("/sandboxes/{}/stop", q(pid)),
            None,
            Retry::Safe,
            until,
        )
        .await?;
        self.wait_for(pid, "stopped", until).await?;
        Ok(())
    }

    async fn resume(&self, pid: &str) -> Result<()> {
        let until = Instant::now() + deadline();
        self.api(
            "POST",
            &format!("/sandboxes/{}/start", q(pid)),
            None,
            Retry::Safe,
            until,
        )
        .await?;
        self.wait_for(pid, "running", until).await?;
        Ok(())
    }

    async fn destroy(&self, pid: &str) -> Result<()> {
        let until = Instant::now() + deadline();
        let (st, b) = self
            .http(
                "DELETE",
                &format!("{}/sandboxes/{}", self.api, q(pid)),
                Body::None,
                JSON_MAX,
                Retry::Safe,
                until,
            )
            .await?;
        if (200..300).contains(&st) || st == 404 {
            return Ok(());
        }
        bail!("daytona DELETE /sandboxes/{pid}: {}", error_text(st, &b))
    }

    async fn cost(&self, pid: &str) -> Result<f64> {
        let v = self.sandbox(pid, Instant::now() + deadline()).await?;
        self.meter(pid, &v, util::now())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{tmp_home, ENV};

    #[test]
    fn the_ssh_gateway_must_be_named_and_plain() {
        let g = |h: Value, p: Value| {
            ssh_gateway(&json!({"ssh_gateway_host": h, "ssh_gateway_port": p}))
        };
        assert_eq!(
            g(json!("ssh.app.daytona.io"), json!(2222)).unwrap(),
            ("ssh.app.daytona.io".into(), 2222)
        );
        for (h, p) in [
            (json!(null), json!(2222)),
            (json!(""), json!(2222)),
            (json!("ssh.example"), json!(null)),
            (json!("ssh.example"), json!(0)),
            (json!("ssh.example"), json!(70000)),
            (json!("-oProxyCommand=x"), json!(22)),
            (json!("a b"), json!(22)),
            (json!("u@h"), json!(22)),
        ] {
            let e = g(h.clone(), p.clone()).unwrap_err().to_string();
            assert!(e.contains("no SSH gateway"), "{h} {p}: {e}");
        }
    }

    #[test]
    fn only_a_plain_id_becomes_the_ssh_user() {
        assert!(ssh_id_ok("3f2a9c1e-7b4d-4e8a-9f00-1c2d3e4f5a6b"));
        assert!(ssh_id_ok("us-3f2a9c1e"));
        for bad in ["", "-oProxyCommand=sh", "a b", "x@y", "x#y", "x_y", "x/y"] {
            assert!(!ssh_id_ok(bad), "{bad}");
        }
    }

    #[test]
    fn the_remote_command_is_quoted_word_by_word() {
        let argv: Vec<String> = ["tmux", "attach-session", "-t", "agent"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        assert_eq!(
            remote_command(&argv, "/cel"),
            "cd '/cel' && exec 'tmux' 'attach-session' '-t' 'agent'"
        );
        let argv: Vec<String> = ["sh", "-c", "echo it's $HOME; rm -rf /"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        assert_eq!(
            remote_command(&argv, "/cel/a b"),
            r"cd '/cel/a b' && exec 'sh' '-c' 'echo it'\''s $HOME; rm -rf /'"
        );
    }

    #[test]
    fn states_and_labels() {
        let v = json!({"id": "sbx_1", "status": "paused", "labels": {"cel.sandbox": "sbx-1-a", "cel.owner": "alice"}});
        let i = info_of(&v);
        assert_eq!(
            (i.provider_id.as_str(), i.state.as_str()),
            ("sbx_1", "stopped")
        );
        assert_eq!(i.cel_id.as_deref(), Some("sbx-1-a"));
        assert_eq!(state_word("booting"), "starting");
        assert_eq!(state_word("failed"), "failed");
    }

    #[test]
    fn price_is_size_times_list_rates() {
        let v = json!({"cores_max": 2.0, "cpu": 1.0, "memory_mib": 2048, "memory_max_mib": 4096, "disk_mib": 10240});
        let h = usd_per_sec(&v) * 3600.0;
        assert!(
            (h - (2.0 * CORE_USD_H + 4.0 * MEM_GIB_USD_H + 10.0 * DISK_GIB_USD_H)).abs() < 1e-12
        );
    }

    #[test]
    fn a_run_without_a_readable_start_is_priced_from_creation_not_zero() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let dt = Daytona {
            api: API_URL.into(),
            key: Key("k".into()),
            cores: 1.0,
            memory_mib: 1024,
            image: None,
            region: None,
        };
        let mut v = json!({"cores_max": 1.0, "memory_max_mib": 1024, "status": "running"});
        let rate = usd_per_sec(&v);
        v["started_at"] = json!("string");
        v["created_at"] = json!("2026-12-01T00:00:00Z");
        let t0 = 1_796_083_200;
        assert!((dt.meter("sbx_b", &v, t0 + 600).unwrap() - 600.0 * rate).abs() < 1e-9);
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn the_meter_banks_each_run_across_stop_and_resume() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let dt = Daytona {
            api: API_URL.into(),
            key: Key("k".into()),
            cores: 1.0,
            memory_mib: 1024,
            image: None,
            region: None,
        };
        let size = json!({"cores_max": 1.0, "memory_max_mib": 1024});
        let rate = usd_per_sec(&size);
        let mut v = size.clone();
        v["status"] = json!("running");
        v["started_at"] = json!("2026-12-01T00:00:00Z");
        let t0 = 1_796_083_200;
        assert!((dt.meter("sbx_a", &v, t0 + 100).unwrap() - 100.0 * rate).abs() < 1e-9);
        // stopped after 300 s, read later: the run ends at stopped_at
        v["status"] = json!("stopped");
        v["stopped_at"] = json!("2026-12-01T00:05:00Z");
        assert!((dt.meter("sbx_a", &v, t0 + 9_999).unwrap() - 300.0 * rate).abs() < 1e-9);
        // a second run: the first is banked
        v["status"] = json!("running");
        v["started_at"] = json!("2026-12-01T01:00:00Z");
        assert!((dt.meter("sbx_a", &v, t0 + 3_600 + 50).unwrap() - 350.0 * rate).abs() < 1e-9);
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn messages_never_carry_the_host_or_query() {
        assert_eq!(
            shown("https://api.example.com/sandboxes/x?wait=running"),
            "/sandboxes/x"
        );
        assert_eq!(format!("{:?}", Key("secret".into())), "Key(<hidden>)");
        assert_eq!(
            error_text(503, br#"{"code":"OVERLOADED","message":"busy"}"#),
            "busy (OVERLOADED, HTTP 503)"
        );
    }
}
