//! THE `daytona` PROVIDER, in two APIs (docs/sandboxes.md "Daytona"). A new
//! sandbox is made through Daytona v2 (api.daytona.com; [`v2`]) once a Daytona
//! key is configured - `DAYTONA_V2_API_KEY`, or the v0 key `DAYTONA_API_KEY`
//! alone, which v2 accepts too - and through v0 (daytona.io) when
//! `CEL_SANDBOX_DAYTONA_API=v0` pins it there. Its receipt records which API
//! (`api`); every later operation on it goes to that API ([`Api::of`]), so a
//! v0 sandbox alive when v2 starts taking new ones keeps working until it
//! ends. The two share this file's HTTP (curl, the key on stdin), its
//! deadlines, retries, ssh and running-time meter.
//!
//! V0 is daytona.io's HTTPS API: the platform API at `DAYTONA_API_URL`
//! (default https://app.daytona.io/api) and each sandbox's toolbox API at
//! `{toolboxProxyUrl}/{sandbox id}`. Endpoints, pinned from the published
//! OpenAPI documents (https://www.daytona.io/docs/openapi.json and
//! https://www.daytona.io/docs/toolbox-openapi.json, read 2026-12-03) and
//! daytona.io's own SDK (github.com/daytonaio/daytona v0.190.0, libs/sdk-python):
//!
//! | op      | call |
//! |---------|------|
//! | create  | `POST /sandbox` (no network field: the org's network), then `GET /sandbox/{id}` until `started`; `/cel` made by a toolbox session command |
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
//! | refresh_activity | `POST /sandbox/{id}/last-activity` (operationId updateLastActivity) |
//! | set_end | `POST /sandbox/{id}/ttl/{minutes}` (its wall-clock TTL, from now) |
//! | last_start | `GET /sandbox/{id}` (its `organizationId`), then `GET /audit/organizations/{org}?targetId[eq]=…&action[eq]=start&createdAt[gte]=…&limit=200` (read-only; operationId getOrganizationAuditLogs; an Enterprise plan, read with an organization key or a user's sign-in, a project key refused) |
//! | attach  | `GET /sandbox/{id}`, `POST /sandbox/{id}/ssh-access?expiresInMinutes=1`, then the system `ssh -t` |
//! | link    | as attach, with `ssh -T`: the program's stdin and stdout, raw |
//!
//! HTTP goes through the system `curl` (a static musl build carries no C TLS
//! library): the key reaches it on stdin as a config line, never in argv,
//! never in an error, a log or a file of ours. An API key belongs to one
//! organization, so no `X-Daytona-Organization-ID` is sent (the API wants it
//! with a JWT only). Every call has a deadline (the provider deadline,
//! `CEL_SANDBOX_DEADLINE_SECS`; a create waits past it, to the boot deadline
//! `CEL_SANDBOX_BOOT_SECS`, for a sandbox Daytona says is still being made:
//! `wait_started`) and a retry budget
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
//! if this host is gone: destroyed at its ttl plus 10 minutes (`ttlMinutes`,
//! kept 10 minutes past the receipt's end as that moves: reaper.rs), stopped
//! after its idle time (2 hours when it has none) plus 10 minutes
//! (`autoStopInterval`), never deleted for being stopped
//! (`autoDeleteInterval: -1`).
//!
//! A terminal (`attach`) and a model link (`link`, see link.rs) are each
//! the system `ssh` (`CEL_SANDBOX_SSH` overrides it) through daytona.io's
//! SSH gateway, with a token minted for that session alone, for one minute
//! (the gateway checks it when ssh connects; an open session outlives it,
//! and outlives the next token minted, which revokes it). The token is the
//! ssh user name, so it is on ssh's command line for its life; it is never
//! printed, logged or written. ssh reads no user config and offers no key,
//! and checks the gateway against a known_hosts file of our own. The two
//! differ only in `-t` (a terminal) and `-T` (none: the gateway's daemon
//! then runs the command with plain pipes, so its bytes pass unchanged).

use serde_json::{json, Value};
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::provider::{
    audit_read, boot_deadline, check_path, deadline, Capabilities, Cost, Destroyed, ExecOut, Info,
    Keep, Link, Provider, Spec, Start,
};
use crate::{bail, boxconfig, meter, paths, util, Error, Result};

/// `cel sandbox image push --provider daytona`: the agent snapshot (v0), the
/// agent image (v2).
pub mod image;
/// The v2 API's half of the adapter: api.daytona.com.
mod v2;

pub const API_URL: &str = "https://app.daytona.io/api";
/// Published prices (https://www.daytona.io/pricing, read 2026-12-03), USD
/// per hour: a vCPU, a GiB of memory, a GiB of disk. Billed per second.
pub const VCPU_USD_H: f64 = 0.0504;
pub const MEM_GIB_USD_H: f64 = 0.0162;
pub const DISK_GIB_USD_H: f64 = 0.000108;

/// Daytona's limits sit this far past the reaper's, so the reaper acts first.
const BACKSTOP_MARGIN: u64 = crate::provider::END_MARGIN;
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
    ver: Api,
    api: String,
    key: Key,
    /// The agent snapshot's size (`image push`, v0): vCPUs and GiB of memory.
    vcpus: u64,
    memory_gib: u64,
    image: Option<String>,
    region: Option<String>,
}

/// Which of Daytona's two APIs: v0 (daytona.io, `app.daytona.io/api`) or v2
/// (`api.daytona.com`). Each has its own key, its own URL, its own agent
/// image and its own region names.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Api {
    V0,
    V2,
}

impl Api {
    pub const ALL: [Api; 2] = [Api::V0, Api::V2];

    pub fn label(self) -> &'static str {
        match self {
            Api::V0 => "v0",
            Api::V2 => "v2",
        }
    }

    pub fn parse(s: &str) -> Result<Api> {
        match s {
            "v0" => Ok(Api::V0),
            "v2" => Ok(Api::V2),
            _ => bail!("{s:?} is not a Daytona API (v0 or v2)"),
        }
    }

    /// The API a receipt's sandbox was made through: its `api`, and v0 for
    /// one recorded before there was a choice.
    pub fn of(r: &crate::receipt::Receipt) -> Result<Api> {
        r.api.as_deref().map_or(Ok(Api::V0), Api::parse)
    }

    /// Where the owner puts its key: a line of the lifecycle unit's key file.
    pub fn key_var(self) -> &'static str {
        self.key_vars()[0]
    }

    /// The variables its key is read from, in order: its own, then for v2 the
    /// v0 key, which the owner's one key is (see [`new_api`]).
    fn key_vars(self) -> &'static [&'static str] {
        match self {
            Api::V0 => &["DAYTONA_API_KEY"],
            Api::V2 => &["DAYTONA_V2_API_KEY", "DAYTONA_API_KEY"],
        }
    }

    fn url_var(self) -> &'static str {
        match self {
            Api::V0 => "DAYTONA_API_URL",
            Api::V2 => "DAYTONA_V2_API_URL",
        }
    }

    fn default_url(self) -> &'static str {
        match self {
            Api::V0 => API_URL,
            Api::V2 => v2::API_URL,
        }
    }

    /// The image every new sandbox of this API boots, when set: a v0
    /// snapshot, a v2 image (name or id).
    pub fn image_var(self) -> &'static str {
        match self {
            Api::V0 => "CEL_SANDBOX_DAYTONA_IMAGE",
            Api::V2 => "CEL_SANDBOX_DAYTONA_V2_IMAGE",
        }
    }

    fn region_var(self) -> &'static str {
        match self {
            Api::V0 => "CEL_SANDBOX_DAYTONA_REGION",
            Api::V2 => "CEL_SANDBOX_DAYTONA_V2_REGION",
        }
    }

    /// Its base URL as this host would call it: the URL variable, else
    /// Daytona's own.
    pub fn url(self) -> String {
        std::env::var(self.url_var())
            .ok()
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| self.default_url().into())
            .trim_end_matches('/')
            .to_string()
    }
}

/// The lifecycle unit's key file, where the owner puts `DAYTONA_API_KEY`
/// and `DAYTONA_V2_API_KEY`.
pub fn key_file() -> PathBuf {
    paths::keys().join("lifecycle.env")
}

/// The lifecycle unit's key file's text: none when there is no file. A file
/// that exists but cannot be read is an error, never taken for no key.
fn key_file_text() -> Result<String> {
    match fs::read_to_string(key_file()) {
        Ok(t) => Ok(t),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(String::new()),
        Err(e) => bail!(
            "cannot read the lifecycle unit's key file {}: {}",
            key_file().display(),
            e.kind()
        ),
    }
}

/// The API's key and the variable it was read from: the first of its
/// [`Api::key_vars`] that is set, each from the environment (the lifecycle
/// unit's EnvironmentFile, which the runtime reads first) and then from the
/// key file, read as systemd reads it for the unit ([`key_in`]). `cel doctor`
/// reads it the same way (lib/doctor.sh).
fn key_of(api: Api) -> Result<Option<(&'static str, String)>> {
    for &var in api.key_vars() {
        if let Some(k) = std::env::var(var).ok().filter(|k| !k.is_empty()) {
            return Ok(Some((var, k)));
        }
        if let Some(k) = key_in(&key_file_text()?, var) {
            return Ok(Some((var, k)));
        }
    }
    Ok(None)
}

fn find_key(api: Api) -> Result<Option<String>> {
    Ok(key_of(api)?.map(|(_, k)| k))
}

/// The variable an API's key is read from, when it is configured: its own,
/// or for v2 the v0 key.
pub fn key_source(api: Api) -> Result<Option<&'static str>> {
    Ok(key_of(api)?.map(|(v, _)| v))
}

/// `var`'s value in a key file's text: the last line that sets it wins.
fn key_in(text: &str, var: &str) -> Option<String> {
    let prefix = format!("{var}=");
    let v = text
        .lines()
        .filter_map(|l| l.trim().strip_prefix(prefix.as_str()))
        .next_back()?
        .trim();
    let v = v
        .strip_prefix('"')
        .and_then(|x| x.strip_suffix('"'))
        .or_else(|| v.strip_prefix('\'').and_then(|x| x.strip_suffix('\'')))
        .unwrap_or(v);
    (!v.is_empty()).then(|| v.to_string())
}

/// Whether this API's key is configured; an error when the key file cannot
/// be read.
pub fn configured_api(api: Api) -> Result<bool> {
    Ok(find_key(api)?.is_some())
}

/// Whether a Daytona key is configured, of either API: the reaper looks at
/// each API that has one, receipts or not, so a sandbox nobody recorded is
/// still seen.
pub fn configured() -> Result<bool> {
    for api in Api::ALL {
        if configured_api(api)? {
            return Ok(true);
        }
    }
    Ok(false)
}

/// The environment variable that pins new sandboxes to one API: `v0` makes
/// them v0's; `v2`, or unset, is the rule of [`new_api`].
pub const PIN_VAR: &str = "CEL_SANDBOX_DAYTONA_API";

/// The API a new sandbox is made through: v0 when [`PIN_VAR`] pins it there,
/// else v2 once any Daytona key is configured (the owner's v0 key reaches v2
/// too), else v0. An unreadable key file is an error, never taken for v0, and
/// so is a pin naming neither API.
pub fn new_api() -> Result<Api> {
    let pin = std::env::var(PIN_VAR).ok().filter(|v| !v.is_empty());
    match pin.as_deref() {
        Some("v0") => Ok(Api::V0),
        None | Some("v2") => Ok(if configured_api(Api::V2)? {
            Api::V2
        } else {
            Api::V0
        }),
        Some(other) => bail!("{PIN_VAR}={other:?}: a Daytona API is v0 or v2"),
    }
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
    let st = v["state"].as_str().unwrap_or_default();
    Info {
        provider_id: v["id"].as_str().unwrap_or_default().to_string(),
        cel_id: labels["cel.sandbox"].as_str().map(String::from),
        owner: labels["cel.owner"].as_str().map(String::from),
        // DELETE only marks it (`desiredState` `destroyed`, a change
        // pending); its `state` stays what it was until Daytona gets to it.
        state: if being_destroyed(v) && st != "destroyed" {
            crate::reaper::DESTROYING.into()
        } else {
            state_word(st)
        },
        // Its wall-clock TTL (`ttlMinutes`, `POST /sandbox/{id}/ttl/{m}`).
        ends_at: v["autoDestroyAt"].as_str().and_then(util::rfc3339),
        native: Some(st.to_string()).filter(|s| !s.is_empty()),
        // the snapshot it was made from
        image: v["snapshot"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(String::from),
        lifetime_stop: false,
        idle_stop: false,
        started_at: None,
    }
}

/// Whether daytona.io is taking the sandbox down, or has: a DELETE
/// accepted sets `desiredState` to `destroyed` and leaves `state` as it
/// was, then `destroying`, then `destroyed`.
fn being_destroyed(v: &Value) -> bool {
    v["desiredState"] == "destroyed"
        || matches!(v["state"].as_str(), Some("destroying" | "destroyed"))
}

/// The newest start of sandbox `pid` at or after `since` in a page of
/// daytona.io's audit log (`PaginatedAuditLogs`): action `start`, target
/// `pid`, a 2xx `statusCode`. An entry missing any of these, or its time,
/// is not counted. An error when the page has no `items`: a log that cannot
/// be read is never taken for one with no start in it.
fn newest_start(page: &Value, pid: &str, since: u64) -> Result<Option<Start>> {
    let Some(items) = page["items"].as_array() else {
        bail!("daytona's audit log answered with no items");
    };
    let s = |v: &Value, k: &str| v[k].as_str().unwrap_or_default().to_string();
    Ok(items
        .iter()
        .filter(|v| v["action"] == "start" && v["targetId"] == pid)
        .filter(|v| {
            v["statusCode"]
                .as_f64()
                .is_some_and(|c| (200.0..300.0).contains(&c))
        })
        .filter_map(|v| {
            let at = v["createdAt"].as_str().and_then(util::rfc3339)?;
            (at >= since).then(|| Start {
                at,
                user: Some(s(v, "actorEmail"))
                    .filter(|e| !e.is_empty())
                    .unwrap_or_else(|| s(v, "actorId")),
                api_key: !s(v, "actorApiKeyPrefix").is_empty()
                    || !s(v, "actorApiKeySuffix").is_empty(),
                partner: !s(v, "actorPartner").is_empty(),
                user_agent: s(v, "userAgent"),
            })
        })
        .max_by_key(|x| x.at))
}

/// What a sandbox of this size costs per second at the published prices:
/// its vCPUs, memory (GiB) and disk (GiB). The first 5 GiB of disk an
/// organization has free are not taken off, so the figure errs high.
pub fn usd_per_sec(v: &Value) -> f64 {
    let f = |k: &str| v[k].as_f64().unwrap_or(0.0);
    (f("cpu") * VCPU_USD_H + f("memory") * MEM_GIB_USD_H + f("disk") * DISK_GIB_USD_H) / 3600.0
}

/// Whether `pid` may go into an API path and the attach's messages.
/// daytona.io (v0) ids are UUIDs; Daytona v2's are `sbx_<base62>-<region>`
/// (`sbx_H1zCBvVvYofQnUS2AkpcKZ-us-east-ash-1`). So letters, digits, `-`
/// and `_`, not starting with `-`: none of them is special to ssh or a path.
fn ssh_id_ok(pid: &str) -> bool {
    !pid.is_empty()
        && !pid.starts_with('-')
        && pid
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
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
        _ => bail!("daytona gave no SSH gateway Celestial can use for this sandbox"),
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

/// ssh's arguments for a session through the gateway: no user config, no
/// key offered, our own known_hosts, a terminal (`tty`) or none.
fn ssh_args(
    known: &str,
    host: &str,
    port: u16,
    user: &str,
    tty: bool,
    remote: String,
) -> Vec<String> {
    let mut a: Vec<String> = ["-F", "/dev/null", "-o"].map(String::from).to_vec();
    a.push(format!("UserKnownHostsFile={known}"));
    for o in [
        "StrictHostKeyChecking=accept-new",
        "IdentitiesOnly=yes",
        "IdentityFile=/dev/null",
        "GlobalKnownHostsFile=/dev/null",
        "LogLevel=QUIET",
    ] {
        a.extend(["-o".to_string(), o.to_string()]);
    }
    // A link (no terminal) learns of a silent drop from ssh itself too;
    // a terminal is left as it always was.
    if !tty {
        for o in ["ServerAliveInterval=15", "ServerAliveCountMax=3"] {
            a.extend(["-o".to_string(), o.to_string()]);
        }
    }
    a.extend([
        "-p".to_string(),
        port.to_string(),
        if tty { "-t" } else { "-T" }.to_string(),
        format!("{user}@{host}"),
        "--".to_string(),
        remote,
    ]);
    a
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
    /// The adapter for a new sandbox: the API [`new_api`] names.
    pub fn open() -> Result<Daytona> {
        Daytona::open_api(new_api()?)
    }

    /// The adapter for one API, with that API's key, URL, image and region.
    pub fn open_api(ver: Api) -> Result<Daytona> {
        let Some((var, key)) = key_of(ver)? else {
            bail!(
                "no {}: the owner puts it in {} (the lifecycle unit's key file){}",
                ver.key_vars().join(" or "),
                key_file().display(),
                match ver {
                    Api::V0 => "",
                    Api::V2 => " - this sandbox was made through Daytona v2",
                }
            );
        };
        // It goes into a curl config line between double quotes.
        if !key
            .bytes()
            .all(|b| b.is_ascii_graphic() && b != b'"' && b != b'\\')
        {
            bail!("{var} has characters an API key never has");
        }
        let api = ver.url();
        if !boxconfig::secure_url(&api) {
            bail!(
                "{} must be https (or http to this machine's loopback): {api}",
                ver.url_var()
            );
        }
        let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
        Ok(Daytona {
            ver,
            api,
            key: Key(key),
            vcpus: env_num("CEL_SANDBOX_DAYTONA_CORES", 2u64).max(1),
            memory_gib: env_num("CEL_SANDBOX_DAYTONA_MEMORY_MIB", 4096u64)
                .div_ceil(1024)
                .max(1),
            image: var(ver.image_var()),
            region: var(ver.region_var()),
        })
    }

    /// The API this adapter speaks.
    pub fn ver(&self) -> Api {
        self.ver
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

    /// One stop, start or DELETE: whether it was taken (a DELETE of a
    /// sandbox already gone counts), or refused with 409 because another
    /// state change of the sandbox is in progress.
    async fn ask(&self, method: &str, path: &str, until: Instant) -> Result<bool> {
        let (st, b) = self
            .http(
                method,
                &format!("{}{path}", self.api),
                Body::None,
                JSON_MAX,
                Retry::Safe,
                until,
            )
            .await?;
        match st {
            200..=299 => Ok(true),
            404 if method == "DELETE" => Ok(true),
            409 => Ok(false),
            _ => bail!("daytona {method} {}: {}", shown(path), error_text(st, &b)),
        }
    }

    /// A stop or start (`verb`), asked again with pauses while daytona.io
    /// refuses it with 409 for another change in progress, then waited for
    /// until the sandbox is `want`.
    async fn change(&self, pid: &str, verb: &str, want: &str) -> Result<()> {
        let until = Instant::now() + deadline();
        let path = format!("/sandbox/{}/{verb}", q(pid));
        let mut pause = Duration::from_millis(500);
        while !self.ask("POST", &path, until).await? {
            let v = self.sandbox(pid, until).await?;
            if being_destroyed(&v) {
                bail!("sandbox {pid} is being destroyed: no {verb}");
            }
            // Already on its way there.
            if v["desiredState"] == want {
                break;
            }
            if Instant::now() + pause >= until {
                bail!(
                    "daytona refused to {verb} sandbox {pid} until the deadline: another state change was in progress (it is {})",
                    v["state"].as_str().unwrap_or("unknown")
                );
            }
            tokio::time::sleep(pause).await;
            pause = (pause * 2).min(Duration::from_secs(4));
        }
        self.wait_for(pid, want, until).await?;
        Ok(())
    }

    /// Reads a new sandbox until it is `started`. Until 2026-12-08 this wait
    /// ended with the create's one provider deadline (120 s for the create
    /// call, the wait and `/cel` together), and a first boot from a snapshot
    /// its runner had yet to pull outlasted it: the sandbox was given up
    /// while Daytona was still making it. Now one Daytona says is still
    /// being made at that deadline (`creating`, `pulling_snapshot`, ...) is
    /// waited on, said once, to the boot deadline. One in any other state
    /// then, or that ends somewhere it cannot leave, is refused as before.
    async fn wait_started(&self, pid: &str, t0: Instant) -> Result<Value> {
        let (soft, hard) = (t0 + deadline(), t0 + boot_deadline());
        let mut pause = Duration::from_millis(250);
        let mut said = false;
        loop {
            let v = self
                .sandbox(pid, (Instant::now() + deadline()).min(hard))
                .await?;
            let st = v["state"].as_str().unwrap_or_default();
            if st == "started" {
                return Ok(v);
            }
            if matches!(st, "error" | "build_failed") || being_destroyed(&v) {
                let why = v["errorReason"].as_str().unwrap_or("");
                bail!(
                    "sandbox {pid} is {st} while waiting for started{}",
                    if why.is_empty() {
                        String::new()
                    } else {
                        format!(": {why}")
                    }
                );
            }
            let now = Instant::now();
            if now + pause >= soft {
                let waited = now.duration_since(t0).as_secs();
                if state_word(st) != "starting" {
                    bail!("sandbox {pid} is still {st}, not started, at the deadline ({waited}s)");
                }
                if now + pause >= hard {
                    bail!(
                        "sandbox {pid} is still {st}, not started, at the boot deadline ({waited}s; CEL_SANDBOX_BOOT_SECS sets it)"
                    );
                }
                if !said {
                    said = true;
                    eprintln!(
                        "cel sandbox: daytona sandbox {pid} is still {st} after {waited}s - a first boot from a snapshot takes minutes while Daytona pulls it; waiting for it, up to {}s in all (CEL_SANDBOX_BOOT_SECS)",
                        boot_deadline().as_secs()
                    );
                }
            }
            tokio::time::sleep(pause).await;
            pause = (pause * 3 / 2).min(Duration::from_secs(2));
        }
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
            if matches!(st, "error" | "build_failed") || being_destroyed(&v) {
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

    /// [`Daytona::meter`] read off a v0 sandbox: its size, its state, its
    /// creation and its last update (the stop, when it is stopped). v0 gives no
    /// start, so a run it reports is at most from the reading that saw it.
    fn meter_v0(&self, pid: &str, v: &Value, now: u64, persist: bool) -> Result<meter::Totals> {
        let at = |k: &str| v[k].as_str().and_then(util::rfc3339);
        let r = meter::Reading {
            now,
            running: !NOT_RUNNING.contains(&v["state"].as_str().unwrap_or_default()),
            started: None,
            stopped: at("updatedAt"),
        };
        self.meter(pid, usd_per_sec(v), &r, at("createdAt"), persist)
    }

    /// The running-time meter of one sandbox (meter.rs): what it has cost up
    /// to `r.now`, at its highest and as measured, at `rate` USD a second.
    /// `persist` saves the meter, as a booking does; without it the meter's
    /// file is left as it was. `created` is the first reading where none is
    /// saved yet.
    fn meter(
        &self,
        pid: &str,
        rate: f64,
        r: &meter::Reading,
        created: Option<u64>,
        persist: bool,
    ) -> Result<meter::Totals> {
        let dir = paths::meters();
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
        let _lock = if persist {
            fs::create_dir_all(&dir)?;
            let lock = fs::OpenOptions::new()
                .create(true)
                .truncate(false)
                .write(true)
                .open(dir.join(format!("{name}.lock")))?;
            lock.lock()?;
            Some(lock)
        } else {
            None
        };
        let created = created.unwrap_or(r.now).min(r.now);
        let m = fs::read_to_string(&f)
            .ok()
            .and_then(|t| serde_json::from_str::<Value>(&t).ok())
            .and_then(|v| meter::Meter::from_json(&v, created))
            .unwrap_or_else(|| meter::Meter::new(created));
        let (next, totals) = meter::advance(&m, rate, r);
        if persist {
            let tmp = dir.join(format!(".{name}.{}.tmp", std::process::id()));
            fs::write(&tmp, next.to_json().to_string())?;
            fs::rename(&tmp, &f)?;
        }
        Ok(totals)
    }

    /// What `cost` (`persist`) or `cost_peek` says of this sandbox, on the API
    /// that made it.
    async fn cost_metered(&self, pid: &str, persist: bool) -> Result<Cost> {
        if self.ver == Api::V2 {
            return self.v2_cost(pid, persist).await;
        }
        let v = self.sandbox(pid, Instant::now() + deadline()).await?;
        let t = self.meter_v0(pid, &v, util::now(), persist)?;
        Ok(Cost {
            usd: t.high,
            measured_usd: t.measured,
            usd_per_sec: usd_per_sec(&v),
        })
    }

    /// The system `ssh` to run argv in a started sandbox through the gateway,
    /// with a token minted for it alone; the command, and the gateway.
    async fn ssh(
        &self,
        pid: &str,
        argv: &[String],
        workdir: &str,
        tty: bool,
    ) -> Result<(tokio::process::Command, String)> {
        check_path(workdir)?;
        if !ssh_id_ok(pid) {
            bail!("{pid:?} is not a Daytona sandbox id");
        }
        if argv.is_empty() {
            bail!("nothing to run");
        }
        let until = Instant::now() + deadline();
        let (user, host, port) = match self.ver {
            Api::V0 => self.v0_ssh_access(pid, until).await?,
            Api::V2 => self.v2_ssh_access(pid, until).await?,
        };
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
        c.args(ssh_args(
            known,
            &host,
            port,
            &user,
            tty,
            remote_command(argv, workdir),
        ))
        // No agent to offer keys from, and no provider key in its env.
        .env_remove("SSH_AUTH_SOCK")
        .env_remove(Api::V0.key_var())
        .env_remove(Api::V2.key_var());
        Ok((c, format!("{host}:{port}")))
    }

    /// v0's gateway: a token minted for this session (`POST
    /// /sandbox/{id}/ssh-access`, one minute), the ssh user name, and the
    /// gateway its `sshCommand` names.
    async fn v0_ssh_access(&self, pid: &str, until: Instant) -> Result<(String, String, u16)> {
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
        Ok((token.to_string(), host, port))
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

    /// The create call, the wait for `started` (`wait_started`), then `/cel`.
    fn create_deadline(&self) -> Duration {
        boot_deadline() + deadline()
    }

    async fn create(&self, spec: &Spec) -> Result<String> {
        if self.ver == Api::V2 {
            return self.v2_create(spec).await;
        }
        let t0 = Instant::now();
        let until = t0 + deadline();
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
            "autoStopInterval": minutes(idle + BACKSTOP_MARGIN),
            "autoDeleteInterval": -1,
        });
        // No end of life asked (an agent sandbox): Daytona is given none.
        if spec.ttl_secs > 0 {
            body["ttlMinutes"] = json!(minutes(spec.ttl_secs + BACKSTOP_MARGIN));
        }
        if let Some(s) = spec.image.as_ref().or(self.image.as_ref()) {
            body["snapshot"] = json!(s);
        }
        if let Some(r) = &self.region {
            body["target"] = json!(r);
        }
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
        let v = self.wait_started(&pid, t0).await?;
        // `/cel` is Celestial's folder in every sandbox, its user's to write.
        let tb = Self::toolbox_of(&pid, &v)?;
        let mk = self
            .run(
                &tb,
                INIT_CEL,
                Duration::from_secs(30),
                Instant::now() + deadline(),
            )
            .await?;
        if mk.exit != 0 {
            bail!("sandbox {pid}: cannot make /cel: {}", mk.stderr.trim());
        }
        Ok(pid)
    }

    /// The system `ssh` through daytona.io's SSH gateway, on this terminal,
    /// with a token minted for this attach alone; ssh's exit status.
    async fn attach(&self, pid: &str, argv: &[String], workdir: &str) -> Result<i64> {
        let (mut c, gw) = self.ssh(pid, argv, workdir, true).await?;
        c.stdin(Stdio::inherit())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit());
        let st = c
            .status()
            .await
            .map_err(|e| Error(format!("cannot run ssh: {e}")))?;
        match st.code() {
            Some(255) => bail!(
                "ssh could not reach sandbox {pid} through Daytona's SSH gateway {gw}, or lost it (ssh exit 255)"
            ),
            Some(c) => Ok(i64::from(c)),
            None => bail!("ssh to sandbox {pid} ended by a signal"),
        }
    }

    /// `ssh -T` through the gateway, with a token minted for this link
    /// alone: the program's stdin and stdout as plain pipes.
    async fn link(&self, pid: &str, argv: &[String], workdir: &str) -> Result<Link> {
        let (mut c, _) = self.ssh(pid, argv, workdir, false).await?;
        let mut child = c
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| Error(format!("cannot run ssh: {e}")))?;
        let (Some(write), Some(read), Some(err)) =
            (child.stdin.take(), child.stdout.take(), child.stderr.take())
        else {
            bail!("ssh's pipes were not made");
        };
        Ok(Link {
            read: Box::new(read),
            write: Box::new(write),
            err: Box::new(err),
            keep: Keep::Child(child),
        })
    }

    async fn resolve(&self, cel_id: &str) -> Result<Option<Info>> {
        if self.ver == Api::V2 {
            return self.v2_resolve(cel_id).await;
        }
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
        if self.ver == Api::V2 {
            return self.v2_status(pid).await;
        }
        let v = self.sandbox(pid, Instant::now() + deadline()).await?;
        Ok(info_of(&v))
    }

    /// v0 lists everything (`includeErroredDeleted`): one left out is gone.
    /// v2 lists by search, which may be stale: read on its own.
    async fn unlisted(&self, pid: &str) -> Result<Option<Info>> {
        if self.ver == Api::V2 {
            return self.v2_unlisted(pid).await;
        }
        Ok(None)
    }

    async fn list(&self) -> Result<Vec<Info>> {
        if self.ver == Api::V2 {
            return self.v2_list().await;
        }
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
        if self.ver == Api::V2 {
            return self.v2_exec(pid, argv, workdir, timeout).await;
        }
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
        if self.ver == Api::V2 {
            return self.v2_put(pid, path, data, mode).await;
        }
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

    async fn get(&self, pid: &str, path: &str, max: u64) -> Result<Option<Vec<u8>>> {
        if self.ver == Api::V2 {
            return self.v2_get(pid, path, max).await;
        }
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
            return Ok(None);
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
        .map(Some)
    }

    async fn stop(&self, pid: &str) -> Result<()> {
        if self.ver == Api::V2 {
            return self.v2_stop(pid).await;
        }
        self.change(pid, "stop", "stopped").await
    }

    async fn resume(&self, pid: &str) -> Result<()> {
        if self.ver == Api::V2 {
            return self.v2_resume(pid).await;
        }
        self.change(pid, "start", "started").await
    }

    /// DELETE. A 409 ("state change in progress") of a sandbox already being
    /// destroyed is Pending at once; of one busy with another change, the
    /// DELETE is asked again with pauses, for half the deadline, then
    /// Pending: the reaper asks again on a later pass.
    async fn destroy(&self, pid: &str) -> Result<Destroyed> {
        if self.ver == Api::V2 {
            return self.v2_destroy(pid).await;
        }
        let until = Instant::now() + deadline() / 2;
        let path = format!("/sandbox/{}", q(pid));
        let mut pause = Duration::from_millis(500);
        loop {
            if self.ask("DELETE", &path, until).await? {
                return Ok(Destroyed::Done);
            }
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
            if st == 404 {
                return Ok(Destroyed::Done);
            }
            if !(200..300).contains(&st) {
                bail!("daytona GET /sandbox/{pid}: {}", error_text(st, &b));
            }
            let v: Value = serde_json::from_slice(&b)?;
            if being_destroyed(&v) || Instant::now() + pause >= until {
                return Ok(Destroyed::Pending);
            }
            tokio::time::sleep(pause).await;
            pause = (pause * 2).min(Duration::from_secs(4));
        }
    }

    async fn cost(&self, pid: &str) -> Result<Cost> {
        self.cost_metered(pid, true).await
    }

    async fn cost_peek(&self, pid: &str) -> Result<Cost> {
        self.cost_metered(pid, false).await
    }

    /// `POST /sandbox/{id}/last-activity`: daytona.io's auto-stop counts
    /// from the sandbox's last activity, which this sets to now.
    async fn refresh_activity(&self, pid: &str) -> Result<()> {
        if self.ver == Api::V2 {
            return self.v2_refresh_activity(pid).await;
        }
        let path = format!("/sandbox/{}/last-activity", q(pid));
        self.api(
            "POST",
            &path,
            None,
            Retry::Safe,
            Instant::now() + deadline(),
        )
        .await
        .map(|_| ())
    }

    /// `POST /sandbox/{id}/ttl/{minutes}`: its wall-clock TTL runs out at
    /// `at`, a minute from now at the soonest (whole minutes, rounded up).
    async fn set_end(&self, pid: &str, at: u64) -> Result<()> {
        if self.ver == Api::V2 {
            return self.v2_set_end(pid, at).await;
        }
        let mins = minutes(at.saturating_sub(util::now())).max(1);
        let path = format!("/sandbox/{}/ttl/{mins}", q(pid));
        self.api(
            "POST",
            &path,
            None,
            Retry::Safe,
            Instant::now() + deadline(),
        )
        .await
        .map(|_| ())
    }

    fn keeps_audit_log(&self) -> bool {
        true
    }

    fn key_sha256(&self) -> String {
        util::sha256_hex(self.key.0.as_bytes())
    }

    /// daytona.io's audit log, read-only: whoever started the sandbox last
    /// since `since`. A start at its dashboard is a user's with no API key;
    /// this host's own (and any agent's) carry the API key.
    async fn last_start(&self, pid: &str, since: u64) -> Result<Option<Start>> {
        if self.ver == Api::V2 {
            return self.v2_last_start(pid, since).await;
        }
        let until = Instant::now() + deadline();
        let v = self.sandbox(pid, until).await?;
        let Some(org) = v["organizationId"].as_str().filter(|o| !o.is_empty()) else {
            bail!("sandbox {pid} names no organization: its audit log cannot be read");
        };
        let path = format!(
            "/audit/organizations/{}?targetId%5Beq%5D={}&action%5Beq%5D=start&createdAt%5Bgte%5D={}&limit=200",
            q(org),
            q(pid),
            q(&util::rfc3339_of(since))
        );
        let page = audit_read(self.api("GET", &path, None, Retry::Safe, until).await)?;
        newest_start(&page, pid, since)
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
    if d.ver == Api::V2 {
        return v2::check(&d).await;
    }
    let until = Instant::now() + deadline();
    let key = d
        .api("GET", "/api-keys/current", None, Retry::Safe, until)
        .await?;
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
    fn a_sandbox_deleted_but_not_yet_taken_down_lists_as_destroying() {
        let v = |st: &str, want: &str| json!({"id": "x", "state": st, "desiredState": want});
        // DELETE leaves `state` as it was, with `desiredState` `destroyed`.
        assert_eq!(info_of(&v("started", "destroyed")).state, "destroying");
        assert_eq!(info_of(&v("stopping", "destroyed")).state, "destroying");
        assert_eq!(info_of(&v("destroying", "destroyed")).state, "destroying");
        assert_eq!(info_of(&v("started", "started")).state, "running");
        assert_eq!(info_of(&v("stopping", "stopped")).state, "stopped");
    }

    #[test]
    fn only_a_plain_word_is_an_ssh_token_and_a_plain_id_a_sandbox() {
        assert!(ssh_token_ok("abcDEF0123456789abcDEF0123456789"));
        for bad in ["", "a b", "x@y", "x#y", "-oX", "x-y", "x_y", "x/y"] {
            assert!(!ssh_token_ok(bad), "{bad}");
        }
        assert!(ssh_id_ok("3f2a9c1e-7b4d-4e8a-9f00-1c2d3e4f5a6b"));
        // a real Daytona v2 id (2026-12-16): the model link refused it, so no lane on v2 reached its model
        assert!(ssh_id_ok("sbx_H1zCBvVvYofQnUS2AkpcKZ-us-east-ash-1"));
        for bad in [
            "",
            "-oProxyCommand=sh",
            "a b",
            "x@y",
            "x#y",
            "x/y",
            "x.y",
            "x:y",
        ] {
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
    fn attach_and_link_share_every_ssh_option_but_the_terminal_and_keepalive() {
        let remote = || "cd '/cel' && exec './bin/cel' 'relay'".to_string();
        let t = ssh_args("/k", "ssh.app.daytona.io", 22, "tok", true, remote());
        let l = ssh_args("/k", "ssh.app.daytona.io", 22, "tok", false, remote());
        assert!(t.contains(&"-t".to_string()) && !t.contains(&"-T".to_string()));
        assert!(l.contains(&"-T".to_string()) && !l.contains(&"-t".to_string()));
        // The link alone keeps ssh's own liveness check.
        for o in ["ServerAliveInterval=15", "ServerAliveCountMax=3"] {
            assert!(l.contains(&o.to_string()), "{o}");
            assert!(
                !t.iter().any(|a| a.starts_with("ServerAlive")),
                "attach has {o}"
            );
        }
        let rest = |a: &[String]| -> Vec<String> {
            let mut v: Vec<String> = a
                .iter()
                .filter(|x| *x != "-t" && *x != "-T")
                .cloned()
                .collect();
            while let Some(i) = v.iter().position(|x| x.starts_with("ServerAlive")) {
                v.drain(i - 1..=i);
            }
            v
        };
        assert_eq!(rest(&t), rest(&l));
        for o in [
            "UserKnownHostsFile=/k",
            "StrictHostKeyChecking=accept-new",
            "IdentitiesOnly=yes",
            "IdentityFile=/dev/null",
            "GlobalKnownHostsFile=/dev/null",
            "LogLevel=QUIET",
        ] {
            assert!(l.contains(&o.to_string()), "{o}");
        }
        assert_eq!(&l[..2], &["-F".to_string(), "/dev/null".to_string()]);
        assert_eq!(l[l.len() - 3], "tok@ssh.app.daytona.io");
        assert_eq!(l.last().unwrap(), &remote());
        // No forwarding of any kind.
        assert!(!l
            .iter()
            .any(|a| matches!(a.as_str(), "-L" | "-R" | "-D" | "-A")));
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
            ver: Api::V0,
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
        assert!(
            (dt.meter_v0("sbx_a", &v, t0 + 100, true).unwrap().high - 100.0 * rate).abs() < 1e-9
        );
        // Seen stopped later: the run ends at the stop (updatedAt).
        v["state"] = json!("stopped");
        v["updatedAt"] = json!("2026-12-01T00:05:00Z");
        assert!(
            (dt.meter_v0("sbx_a", &v, t0 + 9_999, true).unwrap().high - 300.0 * rate).abs() < 1e-9
        );
        // Stopped and seen again: nothing more.
        assert!(
            (dt.meter_v0("sbx_a", &v, t0 + 10_500, true).unwrap().high - 300.0 * rate).abs() < 1e-9
        );
        // Running again: timed from the last reading that saw it stopped.
        v["state"] = json!("started");
        v["updatedAt"] = json!("2026-12-01T03:00:00Z");
        assert!(
            (dt.meter_v0("sbx_a", &v, t0 + 10_600, true).unwrap().high - (300.0 + 100.0) * rate)
                .abs()
                < 1e-9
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
        assert!((dt.meter_v0("sbx_b", &v, t0 + 60, true).unwrap().high - 60.0 * rate).abs() < 1e-9);
        v["state"] = json!("stopped");
        v["updatedAt"] = json!("garbage");
        assert!(
            (dt.meter_v0("sbx_b", &v, t0 + 600, true).unwrap().high - 600.0 * rate).abs() < 1e-9
        );
        fs::remove_dir_all(d).unwrap();
    }

    /// As systemd reads the unit's EnvironmentFile: the last line setting a
    /// key wins, an empty last line leaves none, quotes come off.
    #[test]
    fn the_last_key_line_wins_as_for_the_unit() {
        let t = "DAYTONA_API_KEY=old\nDAYTONA_V2_API_KEY=\"first\"\n# DAYTONA_V2_API_KEY=commented\nDAYTONA_V2_API_KEY='second'\n";
        assert_eq!(key_in(t, "DAYTONA_V2_API_KEY").as_deref(), Some("second"));
        assert_eq!(key_in(t, "DAYTONA_API_KEY").as_deref(), Some("old"));
        assert_eq!(
            key_in("DAYTONA_API_KEY=a\nDAYTONA_API_KEY=\n", "DAYTONA_API_KEY"),
            None
        );
        assert_eq!(key_in("X=1\n", "DAYTONA_API_KEY"), None);
    }

    /// The environment's Daytona variables cleared, so only this test's own
    /// key file (under its data home) says what is set.
    fn no_daytona_env() {
        for v in [
            "DAYTONA_API_KEY",
            "DAYTONA_V2_API_KEY",
            "CEL_SANDBOX_DAYTONA_API",
        ] {
            std::env::remove_var(v);
        }
    }

    /// With only DAYTONA_API_KEY in the key file, the owner's one key reaches
    /// v2: new sandboxes are made there with it, and a v0 receipt still opens
    /// v0 with the same key.
    #[test]
    fn one_key_makes_new_sandboxes_on_v2_and_a_v0_receipt_still_opens_v0() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        no_daytona_env();
        fs::create_dir_all(paths::keys()).unwrap();
        fs::write(key_file(), "DAYTONA_API_KEY=dtn_one\n").unwrap();
        assert_eq!(new_api().unwrap(), Api::V2);
        assert_eq!(find_key(Api::V2).unwrap().as_deref(), Some("dtn_one"));
        assert_eq!(Daytona::open().unwrap().ver(), Api::V2);
        let mut r = crate::receipt::tests::sample("sbx-v0");
        r.provider = "daytona".into();
        r.api = Some("v0".into());
        assert_eq!(
            Daytona::open_api(Api::of(&r).unwrap()).unwrap().ver(),
            Api::V0
        );
        no_daytona_env();
        fs::remove_dir_all(d).unwrap();
    }

    /// With both keys in the key file each API reads its own variable, and
    /// v0 never reads the v2 one: a v0 receipt is refused, not reached with
    /// another API's key.
    #[test]
    fn each_api_reads_its_own_key_and_v0_never_reads_the_v2_one() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        no_daytona_env();
        fs::create_dir_all(paths::keys()).unwrap();
        fs::write(
            key_file(),
            "DAYTONA_API_KEY=dtn_one\nDAYTONA_V2_API_KEY=dtn_two\n",
        )
        .unwrap();
        assert_eq!(find_key(Api::V2).unwrap().as_deref(), Some("dtn_two"));
        assert_eq!(find_key(Api::V0).unwrap().as_deref(), Some("dtn_one"));
        assert_eq!(new_api().unwrap(), Api::V2);
        fs::write(key_file(), "DAYTONA_V2_API_KEY=dtn_two\n").unwrap();
        assert_eq!(find_key(Api::V0).unwrap(), None);
        assert!(Daytona::open_api(Api::V0).is_err());
        no_daytona_env();
        fs::remove_dir_all(d).unwrap();
    }

    /// The environment is read before the key file, variable by variable: a
    /// DAYTONA_API_KEY in the environment serves v2 when no v2 key is set,
    /// and a v2 key in the environment beats the file's.
    #[test]
    fn the_environment_is_read_before_the_key_file() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        no_daytona_env();
        fs::create_dir_all(paths::keys()).unwrap();
        fs::write(key_file(), "DAYTONA_API_KEY=dtn_file\n").unwrap();
        std::env::set_var("DAYTONA_API_KEY", "dtn_env");
        assert_eq!(find_key(Api::V2).unwrap().as_deref(), Some("dtn_env"));
        std::env::set_var("DAYTONA_V2_API_KEY", "dtn_env_v2");
        assert_eq!(find_key(Api::V2).unwrap().as_deref(), Some("dtn_env_v2"));
        no_daytona_env();
        fs::remove_dir_all(d).unwrap();
    }

    /// `CEL_SANDBOX_DAYTONA_API=v0` pins new sandboxes to v0 whatever keys
    /// are configured. `v2` and unset are the rule. Any other word is refused,
    /// and the refusal names the variable. A v0 pin with no v0 key is refused.
    #[test]
    fn the_pin_makes_new_sandboxes_v0_and_a_bad_pin_is_refused_by_name() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        no_daytona_env();
        fs::create_dir_all(paths::keys()).unwrap();
        fs::write(
            key_file(),
            "DAYTONA_API_KEY=dtn_one\nDAYTONA_V2_API_KEY=dtn_two\n",
        )
        .unwrap();
        std::env::set_var("CEL_SANDBOX_DAYTONA_API", "v0");
        assert_eq!(new_api().unwrap(), Api::V0);
        assert_eq!(Daytona::open().unwrap().ver(), Api::V0);
        std::env::set_var("CEL_SANDBOX_DAYTONA_API", "v2");
        assert_eq!(new_api().unwrap(), Api::V2);
        std::env::set_var("CEL_SANDBOX_DAYTONA_API", "v9");
        let e = new_api().unwrap_err().0;
        assert!(
            e.contains("CEL_SANDBOX_DAYTONA_API") && e.contains("v9"),
            "{e}"
        );
        std::env::set_var("CEL_SANDBOX_DAYTONA_API", "v0");
        fs::write(key_file(), "DAYTONA_V2_API_KEY=dtn_two\n").unwrap();
        assert!(Daytona::open().is_err());
        no_daytona_env();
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

    #[test]
    fn the_newest_start_since_a_stop_and_who_made_it() {
        let e = |at: &str, extra: Value| {
            let mut v = json!({"id": "a", "actorId": "u1", "actorEmail": "owner@example.com",
                "action": "start", "targetType": "sandbox", "targetId": "sb1",
                "statusCode": 200, "userAgent": "Mozilla/5.0", "createdAt": at});
            for (k, x) in extra.as_object().unwrap() {
                v[k] = x.clone();
            }
            v
        };
        let since = util::rfc3339("2026-12-05T10:00:00Z").unwrap();
        let page = json!({"items": [
            e("2026-12-05T09:59:00Z", json!({})),
            e("2026-12-05T10:05:00Z", json!({"actorApiKeyPrefix": "dtn_ab", "actorApiKeySuffix": "wxyz"})),
            e("2026-12-05T10:07:00Z", json!({})),
            e("2026-12-05T10:09:00Z", json!({"statusCode": 409})),
            e("2026-12-05T10:09:30Z", json!({"targetId": "sb2"})),
            e("2026-12-05T10:09:40Z", json!({"action": "stop"})),
        ], "total": 6, "page": 1, "totalPages": 1});
        let s = newest_start(&page, "sb1", since).unwrap().unwrap();
        assert_eq!(s.at, since + 420);
        assert_eq!(s.user, "owner@example.com");
        assert!(s.by_dashboard());
        // The newest is a start with the API key: never the owner's.
        let page = json!({"items": [
            e("2026-12-05T10:07:00Z", json!({})),
            e("2026-12-05T10:08:00Z", json!({"actorApiKeySuffix": "wxyz"})),
        ]});
        let s = newest_start(&page, "sb1", since).unwrap().unwrap();
        assert!(s.api_key && !s.by_dashboard());
        let page = json!({"items": [e("2026-12-05T10:07:00Z", json!({"actorPartner": "app"}))]});
        assert!(!newest_start(&page, "sb1", since)
            .unwrap()
            .unwrap()
            .by_dashboard());
        let page =
            json!({"items": [e("2026-12-05T10:07:00Z", json!({"actorEmail": "", "actorId": ""}))]});
        assert!(!newest_start(&page, "sb1", since)
            .unwrap()
            .unwrap()
            .by_dashboard());
        // None since; and a page that is not one is an error, not "none".
        assert_eq!(
            newest_start(
                &json!({"items": [e("2026-12-05T09:00:00Z", json!({}))]}),
                "sb1",
                since
            )
            .unwrap(),
            None
        );
        assert!(newest_start(&json!({"message": "x"}), "sb1", since).is_err());
        assert_eq!(
            util::rfc3339(&util::rfc3339_of(since + 61)),
            Some(since + 61)
        );
    }
}
