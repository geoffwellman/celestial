//! THE `daytona` PROVIDER: daytona.io's HTTPS API (docs/sandboxes.md
//! "Daytona"), the platform API at `DAYTONA_API_URL` (default
//! https://app.daytona.io/api) and each sandbox's toolbox API at
//! `{toolboxProxyUrl}/{sandbox id}`. Endpoints, pinned from the published
//! OpenAPI documents (https://www.daytona.io/docs/openapi.json and
//! https://www.daytona.io/docs/toolbox-openapi.json, read 2026-12-03) and
//! daytona.io's own SDK (github.com/daytonaio/daytona v0.190.0, libs/sdk-python):
//!
//! | op      | call |
//! |---------|------|
//! | create  | `POST /sandbox`, then `GET /sandbox/{id}` until `started`; `/cel` made, then the egress probe run, by toolbox session commands |
//! | status  | `GET /sandbox/{id}` |
//! | resolve | `GET /sandbox/cel-{receipt id}` (the name it was made with) |
//! | list    | `GET /sandbox?limit=200&includeErroredDeleted=true&cursor=…` |
//! | exec    | toolbox `POST /files/folder`, `POST /process/session`, `POST /process/session/{s}/exec` (runAsync), `GET /process/session/{s}/command/{c}` until it has an exit code, `GET …/logs`, `DELETE /process/session/{s}` |
//! | put     | toolbox `POST /files/upload-v2` (multipart `file`), `POST /files/permissions` |
//! | get     | toolbox `GET /files/info`, `GET /files/download` |
//! | stop    | `POST /sandbox/{id}/stop` (the sandbox keeps its disk) |
//! | resume  | `POST /sandbox/{id}/start` |
//! | destroy | `DELETE /sandbox/{id}` |
//! | cost    | `GET /sandbox/{id}`: size times running time at the published prices |
//! | attach  | `GET /sandbox/{id}`, `POST /sandbox/{id}/ssh-access?expiresInMinutes=1`, then the system `ssh` |
//!
//! HTTP goes through the system `curl` (a static musl build carries no C TLS
//! library): the key reaches it on stdin as a config line, never in argv,
//! never in an error, a log or a file of ours. An API key belongs to one
//! organization, so no `X-Daytona-Organization-ID` is sent (the API wants it
//! with a JWT only). Every call has a deadline (the provider deadline,
//! `CEL_SANDBOX_DEADLINE_SECS`) and a retry budget
//! (`CEL_SANDBOX_DAYTONA_RETRIES`, default 3): a 429, 500, 502, 503 or 504, or a
//! connection that never opened, is tried again with back-off while time is
//! left - except a command start, which is retried only when curl never
//! connected: Daytona does not document that a 429 or 503 there means the
//! command did not run, so a command never runs twice.
//!
//! Each sandbox is named `cel-<receipt id>` (a name is unique in the
//! organization, so a retried create finds the first), labelled
//! `cel.sandbox` (the receipt id), `cel.owner`, `cel.workspace` and
//! `cel.managed=celestial`, and given daytona.io's own limits as the backstop
//! if this host is gone: destroyed at its ttl plus 10 minutes (`ttlMinutes`),
//! stopped after its idle time (2 hours when it has none) plus 10 minutes
//! (`autoStopInterval`), never deleted for being stopped
//! (`autoDeleteInterval: -1`).
//!
//! A terminal (`attach`) is the system `ssh` (`CEL_SANDBOX_SSH` overrides
//! it) through daytona.io's SSH gateway, with a token minted for that attach
//! alone, for one minute (the gateway checks it when ssh connects; an open
//! session outlives it). The token is the ssh user name, so it is on ssh's
//! command line for its life; it is never printed, logged or written. ssh
//! reads no user config and offers no key, and checks the gateway against a
//! known_hosts file of our own.

use serde_json::{json, Value};
use std::fs;
use std::io::Write;
use std::net::Ipv4Addr;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::provider::{check_path, deadline, Capabilities, ExecOut, Info, Made, Provider, Spec};
use crate::{bail, boxconfig, paths, util, Error, Result};

/// `cel sandbox image push --provider daytona`: the agent snapshot.
pub mod image;

pub const API_URL: &str = "https://app.daytona.io/api";
/// Published prices (https://www.daytona.io/pricing, read 2026-12-03), USD
/// per hour: a vCPU, a GiB of memory, a GiB of disk. Billed per second.
pub const VCPU_USD_H: f64 = 0.0504;
pub const MEM_GIB_USD_H: f64 = 0.0162;
pub const DISK_GIB_USD_H: f64 = 0.000108;

/// What a create does with a sandbox whose network lock-down is not in
/// force: the egress probe reached a host it should not, or could not run.
/// daytona.io's Tier 1 and 2 keep their "essential services" reachable
/// whatever a sandbox asks (network-limits.md), and the organization's
/// `sandboxLimitedNetworkEgress` cannot be read with an API key (401), so the
/// probe looks from inside (docs/sandboxes.md "Network").
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum LimitedEgress {
    /// Refuse every such sandbox (it goes to the reaper).
    A,
    /// Keep it: it reaches what the organization's policy allows.
    B,
    /// Refuse one with a model token; keep one without.
    C,
}
/// The owner's choice (2026-12-03): B. Tier 3 needs a USD 500 top-up, a
/// sandbox holds no host key (only its capped model token), and a sandbox
/// with a model token is refused when it cannot reach the proxy, so model
/// access fails loudly rather than silently (docs/sandboxes.md "Network").
pub const LIMITED_EGRESS: LimitedEgress = LimitedEgress::B;
/// Hosts on daytona.io's essential-services list, which a Tier 1 or 2
/// organization keeps reachable: if either answers from inside, the
/// lock-down is not in force. `CEL_SANDBOX_DAYTONA_EGRESS_PROBES`
/// (comma-separated URLs) replaces them, for tests.
const EGRESS_PROBES: &[&str] = &["https://registry.npmjs.org/", "https://pypi.org/simple/"];

/// Daytona's limits sit this far past the reaper's, so the reaper acts first.
const BACKSTOP_MARGIN: u64 = 600;
const IDLE_BACKSTOP: u64 = 7_200;
/// Output kept per stream from one exec, and the most command logs read.
const EXEC_OUT_MAX: usize = 4 << 20;
const LOGS_MAX: usize = 64 << 20;
/// Any other answer is refused past this size.
const JSON_MAX: usize = 8 << 20;
const RETRYABLE: &[u16] = &[429, 500, 502, 503, 504];
/// An attach's SSH token: one minute, the shortest whole expiry.
const SSH_TOKEN_MINUTES: u32 = 1;
/// The toolbox splits a command's log into stdout and stderr (JSON) only for
/// a client naming SDK version 0.167.0 or later (toolbox-openapi.json,
/// GetSessionCommandLogs); otherwise it sends the raw log, each line tagged
/// with these bytes (daytonaio/daytona libs/sdk-python common/process.py).
const SPLIT_LOGS: &str = "X-Daytona-SDK-Version: 0.167.0";
const STDOUT_TAG: &[u8] = b"\x01\x01\x01";
const STDERR_TAG: &[u8] = b"\x02\x02\x02";
/// Makes `/cel` writable for the sandbox's own user: as that user when it
/// may, else through passwordless sudo (Daytona's default snapshot has it).
const INIT_CEL: &str = "[ -w /cel ] || { mkdir -p /cel 2>/dev/null && [ -w /cel ]; } || { sudo -n mkdir -p /cel && sudo -n chown \"$(id -u):$(id -g)\" /cel; }";
/// States that are not running (billing.md: stopped and paused bill disk
/// only, archived nothing); every other state bills as running.
const NOT_RUNNING: &[&str] = &[
    "stopped",
    "paused",
    "archived",
    "archiving",
    "destroyed",
    "destroying",
    "error",
    "build_failed",
];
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
    /// The agent snapshot's size (`image push`): vCPUs and GiB of memory.
    vcpus: u64,
    memory_gib: u64,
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

/// Whole minutes, rounded up.
fn minutes(secs: u64) -> u64 {
    secs.div_ceil(60)
}

/// `running`, `stopped`, `starting`, or daytona.io's own word.
fn state_word(s: &str) -> String {
    match s {
        "started" => "running",
        "stopped" | "stopping" | "paused" | "pausing" | "archived" | "archiving" => "stopped",
        "creating" | "starting" | "restoring" | "resuming" | "pending_build"
        | "building_snapshot" | "pulling_snapshot" => "starting",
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
        state: state_word(v["state"].as_str().unwrap_or_default()),
    }
}

/// What a sandbox of this size costs per second at the published prices:
/// its vCPUs, memory (GiB) and disk (GiB). The first 5 GiB of disk an
/// organization has free are not taken off, so the figure errs high.
pub fn usd_per_sec(v: &Value) -> f64 {
    let f = |k: &str| v[k].as_f64().unwrap_or(0.0);
    (f("cpu") * VCPU_USD_H + f("memory") * MEM_GIB_USD_H + f("disk") * DISK_GIB_USD_H) / 3600.0
}

/// The egress a sandbox is given: none at all, or the hosts the spec names
/// (the public model proxy) and nothing else. daytona.io takes one of the
/// three: `networkBlockAll`, an IPv4 CIDR list or a domain list.
#[derive(Debug, PartialEq)]
enum Net {
    BlockAll,
    Cidrs(String),
    Domains(String),
}

impl Net {
    fn of(egress: &[String]) -> Result<Net> {
        if egress.is_empty() {
            return Ok(Net::BlockAll);
        }
        let mut cidrs = Vec::new();
        let mut domains = Vec::new();
        for h in egress {
            if let Ok(ip) = h.parse::<Ipv4Addr>() {
                cidrs.push(format!("{ip}/32"));
            } else if !h.is_empty()
                && !h.starts_with(['-', '.'])
                && h.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
            {
                domains.push(h.clone());
            } else {
                bail!("daytona's firewall takes IPv4 addresses and domain names, not {h:?}");
            }
        }
        match (cidrs.is_empty(), domains.is_empty()) {
            (false, true) => Ok(Net::Cidrs(cidrs.join(","))),
            (true, false) => Ok(Net::Domains(domains.join(","))),
            _ => bail!("daytona's firewall takes addresses or domain names, not both at once"),
        }
    }

    /// The create body's fields.
    fn apply(&self, body: &mut Value) {
        match self {
            Net::BlockAll => body["networkBlockAll"] = json!(true),
            Net::Cidrs(c) => body["networkAllowList"] = json!(c),
            Net::Domains(d) => body["domainAllowList"] = json!(d),
        }
    }

    /// Whether the made sandbox carries exactly this policy, applied.
    fn check(&self, v: &Value) -> Result<()> {
        let pid = v["id"].as_str().unwrap_or_default();
        if let Some(e) = v["networkPolicyError"].as_str().filter(|e| !e.is_empty()) {
            bail!("daytona did not apply sandbox {pid}'s network policy: {e}");
        }
        let same = |k: &str, want: &str| {
            v[k].as_str().map(|s| s.replace(' ', "")).as_deref() == Some(want)
        };
        let kept = match self {
            Net::BlockAll => v["networkBlockAll"] == json!(true),
            Net::Cidrs(c) => same("networkAllowList", c),
            Net::Domains(d) => same("domainAllowList", d),
        };
        if !kept {
            bail!("daytona did not keep the network policy asked for sandbox {pid} ({self:?})");
        }
        Ok(())
    }
}

/// Whether a sandbox whose lock-down is not verified is refused, under
/// `policy`, with or without a model token.
fn limited_egress_refuses(policy: LimitedEgress, verified: bool, model_token: bool) -> bool {
    !verified
        && match policy {
            LimitedEgress::A => true,
            LimitedEgress::B => false,
            LimitedEgress::C => model_token,
        }
}

/// Whether `POST /sandbox` was refused because the org (daytona.io Tier 1 or
/// 2) takes no sandbox-level network field. The live API answers 400 with
/// `{"path":"/api/sandbox","timestamp":…,"statusCode":400,"error":"Bad
/// Request","message":"Network access is restricted and cannot be overridden
/// at the sandbox level. Remove domainAllowList from the request. See
/// https://www.daytona.io/docs/en/network-limits/#tier-based-network-restrictions"}`.
/// The OpenAPI document gives errors no schema, and the body's only code is
/// `error`, the HTTP status phrase ("Bad Request"), shared by every 400; so
/// the message is the marker, matched without case on its middle.
fn org_overrides_network(st: u16, b: &[u8]) -> bool {
    if st != 400 {
        return false;
    }
    let v: Value = serde_json::from_slice(b).unwrap_or(Value::Null);
    let msg = match &v["message"] {
        Value::String(s) => s.clone(),
        Value::Array(a) => a
            .iter()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::from_utf8_lossy(b).into_owned(),
    };
    msg.to_ascii_lowercase()
        .contains("cannot be overridden at the sandbox level")
}

/// What the egress probe found from inside a sandbox.
#[derive(Debug, PartialEq)]
enum Egress {
    /// No probe host answered: the lock-down is in force.
    Blocked,
    /// A probe host answered.
    Open,
    /// The sandbox has neither curl nor bash and timeout to look with.
    Unknown,
}

/// The probe's URLs.
fn probe_urls() -> Vec<String> {
    match std::env::var("CEL_SANDBOX_DAYTONA_EGRESS_PROBES") {
        Ok(v) if !v.trim().is_empty() => v.split(',').map(|s| s.trim().to_string()).collect(),
        _ => EGRESS_PROBES.iter().map(|s| s.to_string()).collect(),
    }
}

/// The probe, a shell command: each URL with curl (10 seconds), where any
/// HTTP answer from the host - a 403 page too - counts as reached, and
/// `000` (no answer: a timeout, a refused connection, or a proxy that
/// refused the CONNECT, `%{http_connect}` 403) as blocked; else, without
/// curl, a TCP connection to each host with bash's `/dev/tcp` (10 seconds
/// each). It prints how it looked and whether anything answered: `curl no`,
/// `tcp yes`, `none no`. Not yet seen live: whether daytona.io's egress
/// proxy refuses a blocked host's CONNECT (blocked, as assumed here) or
/// serves a 403 page of its own, which this would read as reached, refusing
/// every create under A. tests/manual/daytona-e2e.sh must confirm it.
fn probe_command(urls: &[String]) -> Result<String> {
    let (mut curl, mut tcp) = (String::new(), String::new());
    for u in urls {
        let host = boxconfig::url_host(u).unwrap_or_default();
        let tail = u.split_once("://").map(|(_, r)| r).unwrap_or("");
        let auth = tail.split(['/', '?', '#']).next().unwrap_or("");
        let port = match auth.rsplit_once(':') {
            Some((_, p)) => p.parse::<u16>().ok(),
            None if u.starts_with("https://") => Some(443),
            None if u.starts_with("http://") => Some(80),
            None => None,
        };
        let host_ok = !host.is_empty()
            && host
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-');
        let Some(port) = port.filter(|_| host_ok) else {
            bail!("an egress probe must be an http(s) URL with a plain host: {u:?}");
        };
        curl.push_str(&format!(
            "  c=$(curl -s -o /dev/null -m 10 -w '%{{http_code}}' {}); case \"$c\" in ''|000) ;; *) open=yes ;; esac\n",
            util::sh_quote(u)
        ));
        tcp.push_str(&format!(
            "  timeout 10 bash -c 'exec 3<>/dev/tcp/{host}/{port}' 2>/dev/null && open=yes\n"
        ));
    }
    Ok(format!(
        "open=no; how=none\nif command -v curl >/dev/null 2>&1; then how=curl\n{curl}elif command -v bash >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then how=tcp\n{tcp}fi\necho \"$how $open\""
    ))
}

/// What the probe's output says.
fn probe_result(out: &str) -> Egress {
    match out.trim().split_once(' ') {
        Some(("curl" | "tcp", "no")) => Egress::Blocked,
        Some(("curl" | "tcp", "yes")) => Egress::Open,
        _ => Egress::Unknown,
    }
}

/// Whether `pid` may go into an API path and the attach's messages.
/// daytona.io's OpenAPI gives the sandbox id no pattern (it is a UUID), so
/// this is letters, digits and `-`, not starting with `-`.
fn ssh_id_ok(pid: &str) -> bool {
    !pid.is_empty()
        && !pid.starts_with('-')
        && pid.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// The SSH token: the ssh user name, so one plain word (daytona.io mints 32
/// letters and digits).
fn ssh_token_ok(t: &str) -> bool {
    !t.is_empty() && t.len() <= 256 && t.bytes().all(|b| b.is_ascii_alphanumeric())
}

/// The gateway an `sshCommand` names (`ssh <token>@<host>` or
/// `ssh -p <port> <token>@<host>`), checked to carry this token; anything
/// else is refused. Never echoes the command: it holds the token.
fn ssh_target(cmd: &str, token: &str) -> Result<(String, u16)> {
    let w: Vec<&str> = cmd.split_whitespace().collect();
    let (port, dest) = match w.as_slice() {
        ["ssh", dest] => (Some(22), *dest),
        ["ssh", "-p", p, dest] => (p.parse::<u16>().ok().filter(|&p| p > 0), *dest),
        _ => (None, ""),
    };
    let host = dest
        .split_once('@')
        .filter(|(u, _)| *u == token)
        .map(|(_, h)| h)
        .unwrap_or("");
    let host_ok = !host.is_empty()
        && !host.starts_with('-')
        && host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-');
    match port {
        Some(p) if host_ok => Ok((host.to_string(), p)),
        _ => bail!("daytona gave no SSH gateway Celestial can use for this sandbox, so there is no terminal to attach to"),
    }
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

/// An exec's toolbox command: the program in its folder, in a subshell (the
/// session's own shell runs the text, and must outlive it).
fn exec_command(argv: &[String], workdir: &str) -> String {
    format!("({})", remote_command(argv, workdir))
}

/// A command's log split into stdout and stderr: the toolbox's JSON, or its
/// raw log of tagged lines.
fn split_logs(b: &[u8]) -> (Vec<u8>, Vec<u8>) {
    if let Ok(v) = serde_json::from_slice::<Value>(b) {
        if let (Some(o), Some(e)) = (v["stdout"].as_str(), v["stderr"].as_str()) {
            return (o.as_bytes().to_vec(), e.as_bytes().to_vec());
        }
    }
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let mut cur: Option<bool> = None;
    let mut i = 0;
    while i < b.len() {
        if b[i..].starts_with(STDOUT_TAG) {
            cur = Some(true);
            i += STDOUT_TAG.len();
        } else if b[i..].starts_with(STDERR_TAG) {
            cur = Some(false);
            i += STDERR_TAG.len();
        } else {
            match cur {
                Some(true) => out.push(b[i]),
                Some(false) => err.push(b[i]),
                None => {}
            }
            i += 1;
        }
    }
    (out, err)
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

/// The sentence in a daytona.io error body (the API's `message` and `error`,
/// the toolbox's `message` and `code`), else the start of the body.
fn error_text(st: u16, b: &[u8]) -> String {
    let v: Value = serde_json::from_slice(b).unwrap_or(Value::Null);
    let msg = match &v["message"] {
        Value::String(s) => s.clone(),
        Value::Array(a) => a
            .iter()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>()
            .join("; "),
        _ => String::from_utf8_lossy(&b[..b.len().min(300)])
            .chars()
            .filter(|c| !c.is_control())
            .collect(),
    };
    match v["code"].as_str().or(v["error"].as_str()) {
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
            vcpus: env_num("CEL_SANDBOX_DAYTONA_CORES", 2u64).max(1),
            memory_gib: env_num("CEL_SANDBOX_DAYTONA_MEMORY_MIB", 4096u64)
                .div_ceil(1024)
                .max(1),
            image: std::env::var("CEL_SANDBOX_DAYTONA_IMAGE")
                .ok()
                .filter(|v| !v.is_empty()),
            region: std::env::var("CEL_SANDBOX_DAYTONA_REGION")
                .ok()
                .filter(|v| !v.is_empty()),
        })
    }

    /// One curl run: the answer's status and body (at most `limit` bytes).
    #[allow(clippy::too_many_arguments)]
    async fn once(
        &self,
        method: &str,
        url: &str,
        body: Option<(bool, &Tmp)>,
        headers: &[&str],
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
        for h in headers {
            c.args(["--header", h]);
        }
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
        self.http_h(method, url, body, &[], limit, retry, until)
            .await
    }

    /// [`Daytona::http`] with extra request headers.
    #[allow(clippy::too_many_arguments)]
    async fn http_h(
        &self,
        method: &str,
        url: &str,
        body: Body<'_>,
        headers: &[&str],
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
                .once(
                    method,
                    url,
                    tmp.as_ref().map(|(f, t)| (*f, t)),
                    headers,
                    limit,
                    left,
                )
                .await;
            let (again, why) = match r {
                Once::Answer(st, b) if RETRYABLE.contains(&st) => {
                    if retry != Retry::Safe {
                        return Ok((st, b));
                    }
                    (true, error_text(st, &b))
                }
                Once::Answer(st, b) => return Ok((st, b)),
                Once::Unsent(e) => (
                    true,
                    if e.is_empty() {
                        "no connection".into()
                    } else {
                        e
                    },
                ),
                Once::Failed(e) => (retry == Retry::Safe, e),
            };
            if !again || tries > budget {
                bail!(
                    "{what}: {why} (after {tries} attempt{})",
                    if tries == 1 { "" } else { "s" }
                );
            }
            let wait = Duration::from_millis(500 << (tries - 1).min(4));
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
            &format!("/sandbox/{}", q(pid)),
            None,
            Retry::Safe,
            until,
        )
        .await
    }

    /// Reads the sandbox until it is `want` (`stopped` takes `archived`
    /// too), or ends somewhere it cannot leave.
    async fn wait_for(&self, pid: &str, want: &str, until: Instant) -> Result<Value> {
        let mut pause = Duration::from_millis(250);
        loop {
            let v = self.sandbox(pid, until).await?;
            let st = v["state"].as_str().unwrap_or_default();
            if st == want || (want == "stopped" && st == "archived") {
                return Ok(v);
            }
            if matches!(st, "error" | "build_failed" | "destroyed" | "destroying") {
                let why = v["errorReason"].as_str().unwrap_or("");
                bail!(
                    "sandbox {pid} is {st} while waiting for {want}{}",
                    if why.is_empty() {
                        String::new()
                    } else {
                        format!(": {why}")
                    }
                );
            }
            if Instant::now() + pause >= until {
                bail!("sandbox {pid} is still {st}, not {want}, at the deadline");
            }
            tokio::time::sleep(pause).await;
            pause = (pause * 3 / 2).min(Duration::from_secs(2));
        }
    }

    /// A started sandbox's toolbox base URL: `{toolboxProxyUrl}/{id}`.
    fn toolbox_of(pid: &str, v: &Value) -> Result<String> {
        let st = v["state"].as_str().unwrap_or("unknown");
        if st != "started" {
            bail!("sandbox {pid} is {}", state_word(st));
        }
        let Some(base) = v["toolboxProxyUrl"].as_str().filter(|s| !s.is_empty()) else {
            bail!("daytona gave sandbox {pid} no toolbox URL");
        };
        let tb = format!("{}/{}", base.trim_end_matches('/'), q(pid));
        if !boxconfig::secure_url(&tb) {
            bail!("daytona gave sandbox {pid} a toolbox URL that is not https");
        }
        Ok(tb)
    }

    async fn toolbox(&self, pid: &str, until: Instant) -> Result<String> {
        let v = self.sandbox(pid, until).await?;
        Self::toolbox_of(pid, &v)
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

    /// Ends a session and everything its command started (its process
    /// group); a session already gone is fine.
    async fn end_session(&self, tb: &str, sess: &str, until: Instant) -> Result<()> {
        let (st, b) = self
            .http(
                "DELETE",
                &format!("{tb}/process/session/{}", q(sess)),
                Body::None,
                JSON_MAX,
                Retry::Safe,
                until,
            )
            .await?;
        if (200..300).contains(&st) || st == 404 {
            return Ok(());
        }
        bail!(
            "daytona toolbox DELETE /process/session: {}",
            error_text(st, &b)
        )
    }

    /// Runs `command` in a session of its own and waits for it (at most
    /// `timeout`); past it, the session is deleted, and with it the command
    /// and everything it started. The session is deleted after it either way.
    async fn run(
        &self,
        tb: &str,
        command: &str,
        timeout: Duration,
        until: Instant,
    ) -> Result<ExecOut> {
        let sess = format!("cel-{}", util::random_hex(6)?);
        let (st, b) = self
            .http(
                "POST",
                &format!("{tb}/process/session"),
                Body::Json(&json!({ "sessionId": sess })),
                JSON_MAX,
                Retry::Safe,
                until,
            )
            .await?;
        // 409: a retry of this create whose first answer was lost.
        if !(200..300).contains(&st) && st != 409 {
            bail!(
                "daytona toolbox POST /process/session: {}",
                error_text(st, &b)
            );
        }
        let r = self.run_in(tb, &sess, command, timeout, until).await;
        let end = self
            .end_session(tb, &sess, until + Duration::from_secs(15))
            .await;
        let out = r?;
        end?;
        Ok(out)
    }

    async fn run_in(
        &self,
        tb: &str,
        sess: &str,
        command: &str,
        timeout: Duration,
        until: Instant,
    ) -> Result<ExecOut> {
        let started = Instant::now();
        let b = self
            .tool(
                tb,
                "POST",
                &format!("/process/session/{}/exec", q(sess)),
                Body::Json(&json!({ "command": command, "runAsync": true })),
                JSON_MAX,
                Retry::Unsent,
                until,
            )
            .await?;
        let v: Value = serde_json::from_slice(&b)?;
        let Some(cid) = v["cmdId"].as_str().filter(|c| !c.is_empty()) else {
            bail!("daytona started a command without an id");
        };
        let mut pause = Duration::from_millis(200);
        let exit = loop {
            let b = self
                .tool(
                    tb,
                    "GET",
                    &format!("/process/session/{}/command/{}", q(sess), q(cid)),
                    Body::None,
                    JSON_MAX,
                    Retry::Safe,
                    until,
                )
                .await?;
            let c: Value = serde_json::from_slice(&b)?;
            if let Some(e) = c["exitCode"].as_i64() {
                break e;
            }
            let left = timeout.saturating_sub(started.elapsed());
            if left.is_zero() || Instant::now() >= until {
                // The caller deletes the session: that kills it.
                bail!(
                    "command ran past its {}s timeout and was killed",
                    timeout.as_secs()
                );
            }
            tokio::time::sleep(pause.min(left)).await;
            pause = (pause * 3 / 2).min(Duration::from_secs(2));
        };
        let (st, b) = self
            .http_h(
                "GET",
                &format!("{tb}/process/session/{}/command/{}/logs", q(sess), q(cid)),
                Body::None,
                &[SPLIT_LOGS],
                LOGS_MAX,
                Retry::Safe,
                until,
            )
            .await?;
        if !(200..300).contains(&st) {
            bail!("daytona toolbox GET /logs: {}", error_text(st, &b));
        }
        let (mut out, mut err) = split_logs(&b);
        out.truncate(EXEC_OUT_MAX);
        err.truncate(EXEC_OUT_MAX);
        Ok(ExecOut {
            exit,
            stdout: String::from_utf8_lossy(&out).into_owned(),
            stderr: String::from_utf8_lossy(&err).into_owned(),
        })
    }

    /// The running-time meter: what this sandbox has cost over all its runs.
    /// daytona.io reports a sandbox's state but not when its runs began or
    /// ended, so a run is timed from what Celestial sees: it starts when the
    /// sandbox is first seen running (at its creation, or at the last
    /// reading that saw it not running), and ends at the reading that sees it
    /// stopped (at its `updatedAt`, the stop, when that falls inside the
    /// run). Every gap between readings counts as running, so it errs high.
    fn meter(&self, pid: &str, v: &Value, now: u64) -> Result<f64> {
        let rate = usd_per_sec(v);
        let running = !NOT_RUNNING.contains(&v["state"].as_str().unwrap_or_default());
        let created = v["createdAt"]
            .as_str()
            .and_then(util::rfc3339)
            .unwrap_or(now)
            .min(now);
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
        let m: Value = fs::read_to_string(&f)
            .ok()
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or_else(|| json!({"banked_usd": 0.0, "run_start": null, "last_seen": created}));
        let mut banked = m["banked_usd"].as_f64().unwrap_or(0.0);
        let mut run_start = m["run_start"].as_u64();
        let last_seen = m["last_seen"].as_u64().unwrap_or(created).min(now);
        let total = if running {
            let s = *run_start.get_or_insert(last_seen);
            banked + now.saturating_sub(s) as f64 * rate
        } else {
            if let Some(s) = run_start.take() {
                let end = v["updatedAt"]
                    .as_str()
                    .and_then(util::rfc3339)
                    .filter(|&e| e >= s && e <= now)
                    .unwrap_or(now);
                banked += end.saturating_sub(s) as f64 * rate;
            }
            banked
        };
        let m = json!({"banked_usd": banked, "run_start": run_start, "last_seen": now});
        let tmp = dir.join(format!(".{name}.{}.tmp", std::process::id()));
        fs::write(&tmp, m.to_string())?;
        fs::rename(&tmp, &f)?;
        Ok(total)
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

    async fn create(&self, spec: &Spec) -> Result<Made> {
        let until = Instant::now() + deadline();
        let net = Net::of(&spec.egress)?;
        let urls = probe_urls();
        let probe = probe_command(&urls)?;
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
        let name = format!("cel-{}", spec.id);
        let mut body = json!({
            "name": name,
            "labels": {
                "cel.sandbox": spec.id,
                "cel.owner": spec.owner,
                "cel.workspace": spec.workspace,
                "cel.managed": "celestial",
            },
            "env": env,
            "ttlMinutes": minutes(spec.ttl_secs + BACKSTOP_MARGIN),
            "autoStopInterval": minutes(idle + BACKSTOP_MARGIN),
            "autoDeleteInterval": -1,
        });
        net.apply(&mut body);
        if let Some(s) = spec.image.as_ref().or(self.image.as_ref()) {
            body["snapshot"] = json!(s);
        }
        if let Some(r) = &self.region {
            body["target"] = json!(r);
        }
        // An org on daytona.io's Tier 1 or 2 refuses any sandbox-level network
        // field with a 400, making nothing. Under B the create is made once
        // more without them, under the org's own policy; the name, so the
        // 409 rule, is the same.
        let mut org_policy = false;
        let (st, b) = loop {
            let (st, b) = self
                .http(
                    "POST",
                    &format!("{}/sandbox", self.api),
                    Body::Json(&body),
                    JSON_MAX,
                    Retry::Safe,
                    until,
                )
                .await?;
            if org_policy || !org_overrides_network(st, &b) {
                break (st, b);
            }
            if limited_egress_refuses(LIMITED_EGRESS, false, !spec.egress.is_empty()) {
                bail!(
                    "this Daytona org (Tier 1/2) refuses a sandbox-level network policy, so Celestial cannot lock the sandbox down; nothing was made. Daytona said: {}",
                    error_text(st, &b)
                );
            }
            if let Some(o) = body.as_object_mut() {
                for k in ["networkBlockAll", "networkAllowList", "domainAllowList"] {
                    o.remove(k);
                }
            }
            org_policy = true;
        };
        let v: Value = match st {
            200..=299 => serde_json::from_slice(&b)?,
            // The name is taken: by this create, when an earlier try's answer
            // was lost; by anything else, refused.
            409 => {
                let v = self.sandbox(&name, until).await?;
                if v["labels"]["cel.sandbox"].as_str() != Some(spec.id.as_str()) {
                    bail!(
                        "daytona has a sandbox named {name} that is not receipt {}'s",
                        spec.id
                    );
                }
                v
            }
            _ => bail!("daytona POST /sandbox: {}", error_text(st, &b)),
        };
        let Some(pid) = v["id"].as_str().map(String::from) else {
            bail!("daytona accepted the create but named no sandbox");
        };
        let v = self.wait_for(&pid, "started", until).await?;
        // Read back: the policy asked for, applied - or, made under the org's
        // policy, none of the sandbox's own.
        if !org_policy {
            net.check(&v)?;
        }
        // `/cel` is Celestial's folder in every sandbox, its user's to write.
        let tb = Self::toolbox_of(&pid, &v)?;
        let mk = self
            .run(&tb, INIT_CEL, Duration::from_secs(30), until)
            .await?;
        if mk.exit != 0 {
            bail!("sandbox {pid}: cannot make /cel: {}", mk.stderr.trim());
        }
        // Looked at from inside: is the lock-down in force?
        let p = self
            .run(&tb, &probe, Duration::from_secs(40), until)
            .await?;
        let found = probe_result(&p.stdout);
        let verified = !org_policy && found == Egress::Blocked;
        if limited_egress_refuses(LIMITED_EGRESS, verified, !spec.egress.is_empty()) {
            match found {
                Egress::Unknown => bail!(
                    "sandbox {pid}: its network lock-down cannot be checked (it has no curl, nor bash and timeout), so it is not used (docs/sandboxes.md \"Network\")"
                ),
                _ => bail!(
                    "sandbox {pid} reaches {} although its network policy blocks it: the Daytona organization's own egress policy (daytona.io Tier 1 and 2) overrides a sandbox's, so Celestial cannot lock it down, and it is not used (docs/sandboxes.md \"Network\")",
                    urls.join(" or ")
                ),
            }
        }
        let note = match (org_policy, &found) {
            (false, Egress::Blocked) => None,
            (true, _) | (_, Egress::Open) => Some(format!(
                "network lock-down not in force on this Daytona org (Tier 1/2): the sandbox can reach Daytona's essential-services list ({}probe of {}: {})",
                if org_policy {
                    "Daytona refused a sandbox-level network policy, so the org's applies; "
                } else {
                    ""
                },
                urls.join(", "),
                p.stdout.trim()
            )),
            (false, Egress::Unknown) => Some(format!(
                "network lock-down not checked: the sandbox has no curl, nor bash and timeout (probe: {})",
                p.stdout.trim()
            )),
        };
        // A model token is no use without the proxy: one the sandbox cannot
        // reach is said now, not found out by the agent.
        if let Some(host) = spec.egress.first() {
            let url = spec
                .env
                .iter()
                .find(|(k, _)| k == "CEL_MODEL_BASE_URL")
                .map(|(_, v)| v.clone())
                .unwrap_or_else(|| format!("https://{host}/"));
            let p = self
                .run(&tb, &probe_command(&[url])?, Duration::from_secs(25), until)
                .await?;
            match probe_result(&p.stdout) {
                Egress::Open => {}
                Egress::Blocked => bail!(
                    "this Daytona org's network policy does not let sandboxes reach the model proxy at {host}; options: Tier 3, or a per-sandbox OpenRouter key"
                ),
                Egress::Unknown => bail!(
                    "sandbox {pid}: cannot check that it reaches the model proxy at {host} (it has no curl, nor bash and timeout)"
                ),
            }
        }
        Ok(Made {
            provider_id: pid,
            egress_verified: Some(verified),
            network_policy: Some(if org_policy { "org" } else { "sandbox" }.into()),
            note,
        })
    }

    /// The system `ssh` through daytona.io's SSH gateway, on this terminal,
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
        let st = v["state"].as_str().unwrap_or_default();
        if st != "started" {
            bail!(
                "sandbox {pid} is {} at Daytona: resume it first",
                state_word(st)
            );
        }
        // A fresh token every time (minting one revokes the sandbox's
        // earlier ones; an open session goes on); safe to retry.
        let a = self
            .api(
                "POST",
                &format!(
                    "/sandbox/{}/ssh-access?expiresInMinutes={SSH_TOKEN_MINUTES}",
                    q(pid)
                ),
                None,
                Retry::Safe,
                until,
            )
            .await?;
        let token = a["token"].as_str().unwrap_or_default();
        if !ssh_token_ok(token) {
            bail!("daytona minted no usable SSH token for sandbox {pid}");
        }
        let (host, port) = ssh_target(a["sshCommand"].as_str().unwrap_or_default(), token)?;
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
            .arg(format!("{token}@{host}"))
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
        let until = Instant::now() + deadline();
        let (st, b) = self
            .http(
                "GET",
                &format!("{}/sandbox/{}", self.api, q(&format!("cel-{cel_id}"))),
                Body::None,
                JSON_MAX,
                Retry::Safe,
                until,
            )
            .await?;
        if st == 404 {
            return Ok(None);
        }
        if !(200..300).contains(&st) {
            bail!("daytona GET /sandbox/cel-{cel_id}: {}", error_text(st, &b));
        }
        let v: Value = serde_json::from_slice(&b)?;
        let i = info_of(&v);
        Ok((i.cel_id.as_deref() == Some(cel_id) && v["state"] != "destroyed").then_some(i))
    }

    async fn status(&self, pid: &str) -> Result<Info> {
        let v = self.sandbox(pid, Instant::now() + deadline()).await?;
        Ok(info_of(&v))
    }

    async fn list(&self) -> Result<Vec<Info>> {
        let until = Instant::now() + deadline();
        let mut out = Vec::new();
        let mut cursor = String::new();
        for _ in 0..1000 {
            // Errored ones too: they still exist, and may still bill.
            let mut path = "/sandbox?limit=200&includeErroredDeleted=true".to_string();
            if !cursor.is_empty() {
                path.push_str(&format!("&cursor={}", q(&cursor)));
            }
            let page = self.api("GET", &path, None, Retry::Safe, until).await?;
            for v in page["items"].as_array().into_iter().flatten() {
                if v["labels"]["cel.sandbox"].is_string() && v["state"] != "destroyed" {
                    out.push(info_of(v));
                }
            }
            match page["nextCursor"].as_str() {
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
            &format!("/files/folder?path={}&mode=0755", q(workdir)),
            Body::None,
            JSON_MAX,
            Retry::Safe,
            until,
        )
        .await?;
        self.run(&tb, &exec_command(argv, workdir), timeout, until)
            .await
    }

    async fn put(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()> {
        check_path(path)?;
        let until = Instant::now() + deadline();
        let tb = self.toolbox(pid, until).await?;
        // upload-v2 makes the missing folders.
        self.tool(
            &tb,
            "POST",
            &format!("/files/upload-v2?path={}", q(path)),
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
                q(&format!("{mode:04o}"))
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
            &format!("/sandbox/{}/stop", q(pid)),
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
            &format!("/sandbox/{}/start", q(pid)),
            None,
            Retry::Safe,
            until,
        )
        .await?;
        self.wait_for(pid, "started", until).await?;
        Ok(())
    }

    async fn destroy(&self, pid: &str) -> Result<()> {
        let until = Instant::now() + deadline();
        let (st, b) = self
            .http(
                "DELETE",
                &format!("{}/sandbox/{}", self.api, q(pid)),
                Body::None,
                JSON_MAX,
                Retry::Safe,
                until,
            )
            .await?;
        if (200..300).contains(&st) || st == 404 {
            return Ok(());
        }
        bail!("daytona DELETE /sandbox/{pid}: {}", error_text(st, &b))
    }

    async fn cost(&self, pid: &str) -> Result<f64> {
        let v = self.sandbox(pid, Instant::now() + deadline()).await?;
        self.meter(pid, &v, util::now())
    }
}

/// The distinct values of `key` across `items`, sorted.
fn distinct(items: &[Value], key: &str) -> Vec<String> {
    let mut s: Vec<String> = items
        .iter()
        .filter_map(|v| v[key].as_str().map(String::from))
        .collect();
    s.sort();
    s.dedup();
    s
}

/// Every field name across `items`, sorted.
fn fields(items: &[Value]) -> Vec<String> {
    let mut s: Vec<String> = items
        .iter()
        .filter_map(Value::as_object)
        .flat_map(|o| o.keys().cloned())
        .collect();
    s.sort();
    s.dedup();
    s
}

/// `cel sandbox provider-check --provider daytona`: read-only calls that
/// show what the account answers - field names, states, counts and the
/// toolbox proxy URL - and never a value that could be secret (no key, no
/// label value, no environment). It makes, changes and spends nothing.
pub async fn check() -> Result<Value> {
    let d = Daytona::open()?;
    let until = Instant::now() + deadline();
    let key = d
        .api("GET", "/api-keys/current", None, Retry::Safe, until)
        .await?;
    let org = key["organizationId"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    let organization = if org.is_empty() {
        json!({"error": "the API key names no organization"})
    } else {
        match d
            .api(
                "GET",
                &format!("/organizations/{}", q(&org)),
                None,
                Retry::Safe,
                until,
            )
            .await
        {
            Ok(o) => json!({"sandboxLimitedNetworkEgress": o["sandboxLimitedNetworkEgress"]}),
            // The organization's id stays out of the output.
            Err(e) => json!({"error": e.0.replace(org.as_str(), "{id}")}),
        }
    };
    let page = d
        .api(
            "GET",
            "/sandbox?limit=200&includeErroredDeleted=true",
            None,
            Retry::Safe,
            until,
        )
        .await?;
    let boxes: Vec<Value> = page["items"].as_array().cloned().unwrap_or_default();
    let snaps = d
        .api("GET", "/snapshots?limit=200", None, Retry::Safe, until)
        .await?;
    let items: Vec<Value> = snaps["items"].as_array().cloned().unwrap_or_default();
    // Daytona's own snapshots, with their size (what a sandbox made from one
    // has): vCPUs, GiB of memory and of disk.
    let general: Vec<Value> = items
        .iter()
        .filter(|s| s["general"] == json!(true))
        .map(|s| json!({"name": s["name"], "cpu": s["cpu"], "mem": s["mem"], "disk": s["disk"], "class": s["sandboxClass"]}))
        .collect();
    Ok(json!({
        "provider": "daytona",
        "api": d.api,
        "auth": "ok",
        "organization_header": "not sent",
        "api_key": {
            "fields": fields(std::slice::from_ref(&key)),
            "permissions": key["permissions"],
        },
        "organization": organization,
        "sandboxes": {
            "count": boxes.len(),
            "more": page["nextCursor"].is_string(),
            "celestial": boxes.iter().filter(|v| v["labels"]["cel.sandbox"].is_string()).count(),
            "fields": fields(&boxes),
            "states": distinct(&boxes, "state"),
            "classes": distinct(&boxes, "sandboxClass"),
            "toolbox_proxy_urls": distinct(&boxes, "toolboxProxyUrl"),
        },
        "snapshots": {
            "total": snaps["total"],
            "fields": fields(&items),
            "states": distinct(&items, "state"),
            "general": general,
            "classes": distinct(&items, "sandboxClass"),
        },
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{tmp_home, ENV};

    #[test]
    fn the_ssh_gateway_comes_from_the_ssh_command_and_must_carry_the_token() {
        let t = "abcDEF0123456789abcDEF0123456789";
        assert_eq!(
            ssh_target(&format!("ssh {t}@ssh.app.daytona.io"), t).unwrap(),
            ("ssh.app.daytona.io".into(), 22)
        );
        assert_eq!(
            ssh_target(&format!("ssh -p 2222 {t}@localhost"), t).unwrap(),
            ("localhost".into(), 2222)
        );
        for bad in [
            String::new(),
            format!("ssh other@{t}"),
            format!("ssh {t}@-oProxyCommand=x"),
            format!("ssh {t}@a b"),
            format!("ssh -p 0 {t}@h"),
            format!("ssh -p 70000 {t}@h"),
            format!("ssh -o ProxyCommand=x {t}@h"),
            format!("ssh {t}@h extra"),
            format!("scp {t}@h"),
            format!("ssh {t}@u@h"),
        ] {
            let e = ssh_target(&bad, t).unwrap_err().to_string();
            assert!(e.contains("no SSH gateway"), "{bad}: {e}");
            assert!(!e.contains(t), "the token reached the message");
        }
    }

    #[test]
    fn only_a_plain_word_is_an_ssh_token_and_a_plain_id_a_sandbox() {
        assert!(ssh_token_ok("abcDEF0123456789abcDEF0123456789"));
        for bad in ["", "a b", "x@y", "x#y", "-oX", "x-y", "x_y", "x/y"] {
            assert!(!ssh_token_ok(bad), "{bad}");
        }
        assert!(ssh_id_ok("3f2a9c1e-7b4d-4e8a-9f00-1c2d3e4f5a6b"));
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
        assert_eq!(exec_command(&argv[..1], "/cel"), "(cd '/cel' && exec 'sh')");
    }

    #[test]
    fn a_command_log_splits_into_stdout_and_stderr() {
        let j = br#"{"output":"x","stdout":"out\n","stderr":"err\n"}"#;
        assert_eq!(split_logs(j), (b"out\n".to_vec(), b"err\n".to_vec()));
        let raw = b"\x01\x01\x01one\n\x02\x02\x02bad\n\x01\x01\x01two\n";
        assert_eq!(split_logs(raw), (b"one\ntwo\n".to_vec(), b"bad\n".to_vec()));
    }

    #[test]
    fn the_network_policy_is_block_all_or_the_hosts_named() {
        assert_eq!(Net::of(&[]).unwrap(), Net::BlockAll);
        assert_eq!(
            Net::of(&["box.tail1234.ts.net".into()]).unwrap(),
            Net::Domains("box.tail1234.ts.net".into())
        );
        assert_eq!(
            Net::of(&["203.0.113.7".into()]).unwrap(),
            Net::Cidrs("203.0.113.7/32".into())
        );
        for bad in [
            vec!["::1".to_string()],
            vec!["a,b".into()],
            vec!["h.example".into(), "203.0.113.7".into()],
        ] {
            assert!(Net::of(&bad).is_err(), "{bad:?}");
        }
        let mut b = json!({});
        Net::Domains("h.example".into()).apply(&mut b);
        assert_eq!(b, json!({"domainAllowList": "h.example"}));
        let n = Net::Domains("h.example".into());
        n.check(&json!({"id": "x", "domainAllowList": "h.example"}))
            .unwrap();
        for v in [
            json!({"id": "x", "domainAllowList": "other.example"}),
            json!({"id": "x", "networkBlockAll": true}),
            json!({"id": "x", "domainAllowList": "h.example", "networkPolicyError": "no"}),
        ] {
            assert!(n.check(&v).unwrap_err().0.contains("network policy"), "{v}");
        }
        Net::BlockAll
            .check(&json!({"networkBlockAll": true}))
            .unwrap();
        assert!(Net::BlockAll
            .check(&json!({"networkBlockAll": false}))
            .is_err());
    }

    #[test]
    fn a_tier_locked_org_is_known_by_its_400_alone() {
        let live = br#"{"path":"/api/sandbox","timestamp":"2026-12-03T12:00:00.000Z","statusCode":400,"error":"Bad Request","message":"Network access is restricted and cannot be overridden at the sandbox level. Remove domainAllowList from the request. See https://www.daytona.io/docs/en/network-limits/#tier-based-network-restrictions"}"#;
        assert!(org_overrides_network(400, live));
        assert!(org_overrides_network(
            400,
            br#"{"message":["NETWORK access CANNOT BE OVERRIDDEN AT THE SANDBOX LEVEL"]}"#
        ));
        assert!(org_overrides_network(
            400,
            b"cannot be overridden at the sandbox level"
        ));
        // Another status, or another 400, is not it.
        assert!(!org_overrides_network(403, live));
        assert!(!org_overrides_network(409, live));
        assert!(!org_overrides_network(400, br#"{"statusCode":400,"error":"Bad Request","message":"networkBlockAll, networkAllowList and domainAllowList are mutually exclusive"}"#));
        // Under A the 400 is refused; under B it is retried bare; under C
        // only a sandbox with a model token is refused.
        use LimitedEgress::*;
        assert!(limited_egress_refuses(A, false, false));
        assert!(!limited_egress_refuses(B, false, true));
        assert!(limited_egress_refuses(C, false, true));
        assert!(!limited_egress_refuses(C, false, false));
    }

    #[test]
    fn an_unverified_lock_down_is_refused_as_the_owner_chose() {
        use LimitedEgress::*;
        // Verified: never refused.
        for p in [A, B, C] {
            for tok in [false, true] {
                assert!(!limited_egress_refuses(p, true, tok));
            }
        }
        assert!(limited_egress_refuses(A, false, false));
        assert!(limited_egress_refuses(A, false, true));
        assert!(!limited_egress_refuses(B, false, false));
        assert!(!limited_egress_refuses(B, false, true));
        assert!(!limited_egress_refuses(C, false, false));
        assert!(limited_egress_refuses(C, false, true));
    }

    #[test]
    fn the_egress_probe_tries_each_host_with_curl_else_bash() {
        let urls: Vec<String> = EGRESS_PROBES.iter().map(|s| s.to_string()).collect();
        let c = probe_command(&urls).unwrap();
        assert!(c.contains(
            "curl -s -o /dev/null -m 10 -w '%{http_code}' 'https://registry.npmjs.org/');"
        ));
        assert!(
            c.contains("curl -s -o /dev/null -m 10 -w '%{http_code}' 'https://pypi.org/simple/');")
        );
        // Run with a stand-in curl that prints a given http_code: any answer
        // is reached; 000 (no answer, or a proxy that refused the CONNECT)
        // is blocked.
        let dir = std::env::temp_dir().join(format!("cel-probe-{}", util::random_hex(6).unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let stub = dir.join("curl");
        fs::write(
            &stub,
            "#!/bin/sh\nprintf '%s' \"$STUB_CODE\"\n[ \"$STUB_CODE\" = 000 ] && exit 56\nexit 0\n",
        )
        .unwrap();
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&stub, fs::Permissions::from_mode(0o755)).unwrap();
        }
        for (code, want) in [
            ("000", Egress::Blocked),
            ("403", Egress::Open),
            ("200", Egress::Open),
            ("503", Egress::Open),
        ] {
            let o = std::process::Command::new("/bin/sh")
                .arg("-c")
                .arg(&c)
                .env("PATH", format!("{}:/usr/bin:/bin", dir.display()))
                .env("STUB_CODE", code)
                .output()
                .unwrap();
            assert_eq!(
                probe_result(&String::from_utf8_lossy(&o.stdout)),
                want,
                "http_code {code}"
            );
        }
        fs::remove_dir_all(dir).unwrap();
        assert!(c.contains("timeout 10 bash -c 'exec 3<>/dev/tcp/registry.npmjs.org/443'"));
        assert!(c.contains("/dev/tcp/pypi.org/443'"));
        let c = probe_command(&["http://127.0.0.1:1/".into()]).unwrap();
        assert!(c.contains("/dev/tcp/127.0.0.1/1'"));
        for bad in [
            "ftp://x/",
            "https://a b/",
            "https://[::1]/",
            "https://h:99999/",
        ] {
            assert!(probe_command(&[bad.into()]).is_err(), "{bad}");
        }
        assert_eq!(probe_result("curl no\n"), Egress::Blocked);
        assert_eq!(probe_result("tcp no"), Egress::Blocked);
        assert_eq!(probe_result("curl yes"), Egress::Open);
        assert_eq!(probe_result("tcp yes"), Egress::Open);
        assert_eq!(probe_result("none no"), Egress::Unknown);
        assert_eq!(probe_result(""), Egress::Unknown);
    }

    #[test]
    fn states_and_labels() {
        let v = json!({"id": "sbx_1", "state": "archived", "labels": {"cel.sandbox": "sbx-1-a", "cel.owner": "alice"}});
        let i = info_of(&v);
        assert_eq!(
            (i.provider_id.as_str(), i.state.as_str()),
            ("sbx_1", "stopped")
        );
        assert_eq!(i.cel_id.as_deref(), Some("sbx-1-a"));
        assert_eq!(state_word("started"), "running");
        assert_eq!(state_word("pulling_snapshot"), "starting");
        assert_eq!(state_word("error"), "error");
        assert_eq!(minutes(4200), 70);
        assert_eq!(minutes(4201), 71);
    }

    #[test]
    fn price_is_size_times_published_rates() {
        let v = json!({"cpu": 2, "memory": 4, "disk": 10});
        let h = usd_per_sec(&v) * 3600.0;
        assert!(
            (h - (2.0 * VCPU_USD_H + 4.0 * MEM_GIB_USD_H + 10.0 * DISK_GIB_USD_H)).abs() < 1e-12
        );
    }

    fn dt() -> Daytona {
        Daytona {
            api: API_URL.into(),
            key: Key("k".into()),
            vcpus: 1,
            memory_gib: 1,
            image: None,
            region: None,
        }
    }

    #[test]
    fn the_meter_times_each_run_from_what_it_sees() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let dt = dt();
        let t0 = 1_796_083_200; // 2026-12-01T00:00:00Z
        let mut v = json!({"cpu": 1, "memory": 1, "disk": 0, "state": "started",
            "createdAt": "2026-12-01T00:00:00.000Z", "updatedAt": "2026-12-01T00:00:00.000Z"});
        let rate = usd_per_sec(&v);
        // First seen running: timed from its creation.
        assert!((dt.meter("sbx_a", &v, t0 + 100).unwrap() - 100.0 * rate).abs() < 1e-9);
        // Seen stopped later: the run ends at the stop (updatedAt).
        v["state"] = json!("stopped");
        v["updatedAt"] = json!("2026-12-01T00:05:00Z");
        assert!((dt.meter("sbx_a", &v, t0 + 9_999).unwrap() - 300.0 * rate).abs() < 1e-9);
        // Stopped and seen again: nothing more.
        assert!((dt.meter("sbx_a", &v, t0 + 10_500).unwrap() - 300.0 * rate).abs() < 1e-9);
        // Running again: timed from the last reading that saw it stopped.
        v["state"] = json!("started");
        v["updatedAt"] = json!("2026-12-01T03:00:00Z");
        assert!(
            (dt.meter("sbx_a", &v, t0 + 10_600).unwrap() - (300.0 + 100.0) * rate).abs() < 1e-9
        );
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_stop_time_outside_the_run_is_not_believed() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let dt = dt();
        let t0 = 1_796_083_200;
        let mut v = json!({"cpu": 1, "memory": 1, "state": "starting",
            "createdAt": "2026-12-01T00:00:00Z"});
        let rate = usd_per_sec(&v);
        assert!((dt.meter("sbx_b", &v, t0 + 60).unwrap() - 60.0 * rate).abs() < 1e-9);
        v["state"] = json!("stopped");
        v["updatedAt"] = json!("garbage");
        assert!((dt.meter("sbx_b", &v, t0 + 600).unwrap() - 600.0 * rate).abs() < 1e-9);
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn messages_never_carry_the_host_or_query() {
        assert_eq!(
            shown("https://app.example.com/api/sandbox/x?verbose=true"),
            "/api/sandbox/x"
        );
        assert_eq!(format!("{:?}", Key("secret".into())), "Key(<hidden>)");
        assert_eq!(
            error_text(
                404,
                br#"{"path":"/api/sandbox/x","statusCode":404,"error":"Not Found","message":"Sandbox not found"}"#
            ),
            "Sandbox not found (Not Found, HTTP 404)"
        );
        assert_eq!(
            error_text(
                400,
                br#"{"message":["a must be set","b too"],"error":"Bad Request"}"#
            ),
            "a must be set; b too (Bad Request, HTTP 400)"
        );
        assert_eq!(
            error_text(503, br#"{"code":"OVERLOADED","message":"busy"}"#),
            "busy (OVERLOADED, HTTP 503)"
        );
    }
}
