//! DAYTONA V2 (docs/sandboxes.md "Daytona"): the platform API at
//! `DAYTONA_V2_API_URL` (default https://api.daytona.com) and each sandbox's
//! toolbox API at `{toolbox_proxy_url}/{sandbox id}`, with the key
//! `DAYTONA_V2_API_KEY`, or the v0 key `DAYTONA_API_KEY` (daytona.rs `key_of`).
//! Endpoints, pinned from the published documents
//! (https://www.daytona.com/llms.txt and the `.md` pages it lists, read
//! 2026-12-16: api/daytona/sandboxes, api/daytona/usage, api/daytona/images,
//! api/daytona/organizations, api/daytona/api-keys, api/toolbox/processes,
//! api/toolbox/files, lifecycle, linux-sandboxes, ssh-access, audit-logs,
//! limits, billing, pricing):
//!
//! | op      | call |
//! |---------|------|
//! | create  | `POST /sandboxes` (persistent, its size, its lifecycle policy, `idempotency_key` = its name), then `GET /sandboxes/{id}` until `running`; `/cel` made by a toolbox process |
//! | status  | `GET /sandboxes/{id}` |
//! | list    | `GET /sandboxes/search?labels={"cel.managed":"celestial"}&limit=200&cursor=…` (the plain `GET /sandboxes` is deprecated, and gone where lists are served from search); where search answers 501 `SEARCH_NOT_CONFIGURED`, the plain `GET /sandboxes?limit=200&cursor=…`, its labels matched here |
//! | resolve | `GET /sandboxes/search?labels={"cel.sandbox":"<receipt id>"}`, with the same fallback |
//! | exec    | toolbox `POST /files/folder`, `POST /processes` (argv, cwd, timeoutMs, a tag of its own), `GET /processes/{id}` until `terminal`, `GET /processes/{id}/logs?encoding=base64…`, `DELETE /processes/{id}`; past its timeout `POST /processes:kill` (its tag) |
//! | put     | toolbox `POST /files/upload` (multipart `file`), `POST /files/permissions` |
//! | get     | toolbox `GET /files/info`, `GET /files/download` |
//! | stop    | `POST /sandboxes/{id}/stop` (a persistent sandbox keeps its disk) |
//! | resume  | `POST /sandboxes/{id}/start` (`/resume` for one Daytona paused) |
//! | destroy | `DELETE /sandboxes/{id}` |
//! | cost    | `GET /sandboxes/{id}`: its size limits times running time at the published prices |
//! | refresh_activity | `POST /sandboxes/{id}/reset-idle-timer` |
//! | set_end | `PATCH /sandboxes/{id}/lifecycle-policy` (`timeout_seconds` alone: the action its create gave it stays) |
//! | last_start | `GET /api-keys/current` (its organization), then `GET /orgs/{org}/audit-logs?target_type=sandbox&target_id=…&action=start&start_at=…&limit=200` (read-only; Enterprise plans only, an error elsewhere) |
//! | attach, link | `GET /sandboxes/{id}` (its region's SSH gateway), `POST /sandboxes/{id}/access-token` (operation `ssh`, no ports, 60 s), then the system ssh as `<id>#<token>` |
//!
//! Each sandbox is named `cel-<receipt id>`, which is also its create's
//! idempotency key (a retried create gets the first one), labelled as on v0,
//! made `persistent` (only a persistent sandbox can stop and start again
//! with its disk) at the size the receipt asks for ([`Size`]), and given
//! Daytona's own limits as the backstop if this host is gone, at its idle
//! time (2 hours when it has none) plus 10 minutes and 10 minutes past the
//! receipt's end: an agent's sandbox is stopped at either, its disk kept, its
//! end being this host's to decide; any other is deleted at either - its
//! lifetime timeout counts running time only, so one merely stopped would
//! never reach it and would bill its disk for ever. v2's lifetime timeout
//! cannot be turned off, and a plan caps it (24 hours on Starter,
//! [`SESSION_MAX`]), so a sandbox with no end, or one far off, is given the
//! cap, and the reaper moves it on while this host runs.
//! `wake_on_request` is off: nothing but an explicit start runs a stopped
//! sandbox again, so the owner's stop stays his.

use serde_json::{json, Value};
use std::time::{Duration, Instant};

use super::{
    error_text, q, ssh_id_ok, Api, Body, Daytona, Retry, BACKSTOP_MARGIN, EXEC_OUT_MAX,
    IDLE_BACKSTOP, INIT_CEL, JSON_MAX, LOGS_MAX,
};
use crate::provider::{
    audit_read, boot_deadline, check_path, deadline, Cost, Destroyed, ExecOut, Info, Limits, Size,
    Spec, Start,
};
use crate::{bail, boxconfig, meter, util, Error, Result};

pub const API_URL: &str = "https://api.daytona.com";
/// Published on-demand prices (https://www.daytona.com/pricing, read
/// 2026-12-16), USD per hour: a CPU core of the first type (AMD Zen 3, Intel
/// Ice Lake, AWS Graviton 4), a GiB of memory, a GiB of persistent disk.
/// Billed per second.
pub const CORE_USD_H: f64 = 0.101;
pub const MEM_GIB_USD_H: f64 = 0.0162;
pub const DISK_GIB_USD_H: f64 = 0.000108;
/// The longest lifetime timeout a create or update may ask for: the
/// Starter plan's session length (limits.md, 24 hours).
pub const SESSION_MAX: u64 = 86_400;
/// An attach's or a link's SSH token, in seconds: checked when ssh connects.
const SSH_TOKEN_SECS: u64 = 60;
/// Statuses that are not running (billing.md: a stopped or paused sandbox
/// bills its disk only); every other bills as running, so the meter errs high.
const NOT_RUNNING: &[&str] = &["stopped", "paused", "deleting", "deleted", "failed", "lost"];
/// Statuses a new sandbox passes through on its way to `running`
/// (lifecycle.md "States").
const MAKING: &[&str] = &["queued", "pending", "assigned", "booting"];

/// `running`, `stopped`, `starting`, or Daytona's own word.
fn state_word(s: &str) -> String {
    match s {
        "stopping" | "stopped" | "pausing" | "paused" => "stopped",
        s if MAKING.contains(&s) => "starting",
        "failed" | "lost" => "error",
        other => other,
    }
    .into()
}

/// How far apart a stop and the lifetime timeout may be and still be that
/// timeout's stop (seconds): Daytona acts on it a moment after.
const TIMEOUT_SLACK: u64 = 120;

/// Did v2's lifetime timeout stop it: stopped, its timeout's action a stop,
/// and its stop at or after that timeout (v2 gives no reason for a stop, so
/// the two times say it). Any other stop - the owner's at the dashboard, or
/// the idle timeout's - is not.
fn lifetime_stopped(v: &Value) -> bool {
    let policy = &v["lifecycle_policy"];
    let at = |x: &Value| x.as_str().and_then(util::rfc3339);
    matches!(v["status"].as_str(), Some("stopped" | "stopping"))
        && policy["on_timeout"] == "stop"
        && match (at(&policy["timeout_at"]), at(&v["stopped_at"])) {
            (Some(t), Some(s)) => s + TIMEOUT_SLACK >= t,
            _ => false,
        }
}

/// Did v2's idle timeout stop it, on an offload sandbox's policy (idle: stop,
/// lifetime: delete, as `create_body` asks): stopped, and at its idle moment,
/// its last activity plus its idle expiry, within TIMEOUT_SLACK either way.
/// Daytona's idle clock runs on through a stop, so that moment is when it
/// acts; v2 gives no reason for a stop, so the time is what says it. Any stop
/// away from that moment (the owner's, at the dashboard, however late), any
/// stop under another policy (an agent's idle stop is the owner's, a job's
/// deleted), and a sandbox whose times cannot be read are the owner's.
fn idle_stopped(v: &Value) -> bool {
    let policy = &v["lifecycle_policy"];
    let at = |x: &Value| x.as_str().and_then(util::rfc3339);
    let idle = policy["idle_expiry_seconds"].as_u64();
    matches!(v["status"].as_str(), Some("stopped" | "stopping"))
        && policy["on_idle_timeout"] == "stop"
        && policy["on_timeout"] == "delete"
        && match (at(&v["last_activity_at"]), idle, at(&v["stopped_at"])) {
            (Some(last), Some(idle), Some(s)) => {
                let moment = last + idle;
                s + TIMEOUT_SLACK >= moment && s <= moment + TIMEOUT_SLACK
            }
            _ => false,
        }
}

fn info_of(v: &Value) -> Info {
    let labels = &v["labels"];
    let st = v["status"].as_str().unwrap_or_default();
    let policy = &v["lifecycle_policy"];
    Info {
        provider_id: v["id"].as_str().unwrap_or_default().to_string(),
        cel_id: labels["cel.sandbox"].as_str().map(String::from),
        owner: labels["cel.owner"].as_str().map(String::from),
        state: if st == "deleting" {
            crate::reaper::DESTROYING.into()
        } else {
            state_word(st)
        },
        // Its lifetime timeout, whether that deletes or stops it.
        ends_at: (!policy["on_timeout"].is_null())
            .then(|| policy["timeout_at"].as_str().and_then(util::rfc3339))
            .flatten(),
        native: Some(st.to_string()).filter(|s| !s.is_empty()),
        image: v["image"]["name"]
            .as_str()
            .or(v["image"]["id"].as_str())
            .or(v["image_ref"].as_str())
            .filter(|s| !s.is_empty())
            .map(String::from),
        lifetime_stop: lifetime_stopped(v),
        idle_stop: idle_stopped(v),
        started_at: v["started_at"].as_str().and_then(util::rfc3339),
    }
}

/// The lifetime timeout a create asks for: 10 minutes past the receipt's
/// life, or for one with none (an agent's) the plan's cap; never past it.
fn lifetime(ttl_secs: u64) -> u64 {
    if ttl_secs == 0 {
        return SESSION_MAX;
    }
    (ttl_secs + BACKSTOP_MARGIN).min(SESSION_MAX)
}

/// `POST /sandboxes`'s body for `spec` at `size`.
fn create_body(spec: &Spec, size: &Size, image: Option<&str>, region: Option<&str>) -> Value {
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
    // Idle time: an agent's and an offload's sandboxes are stopped (an
    // offload's disk kept, and the next run resumes it; Daytona's idle clock
    // keeps counting through a stop, so a delete there would take it ten
    // minutes after this host's own stop), a job's is deleted. Lifetime: a
    // lifetime counts running time only, so an offload's is deleted, as a
    // job's; an agent's is stopped.
    let (on_idle, on_timeout) = match spec.limits {
        Limits::Agent => ("stop", "stop"),
        Limits::Offload => ("stop", "delete"),
        Limits::Job => ("delete", "delete"),
    };
    let mut body = json!({
        "name": name,
        "idempotency_key": name,
        "labels": {
            "cel.sandbox": spec.id,
            "cel.owner": spec.owner,
            "cel.workspace": spec.workspace,
            "cel.managed": "celestial",
        },
        "env": env,
        "persistent": true,
        "cores_max": size.cores,
        "memory_mib": size.memory_mib,
        "memory_max_mib": size.memory_max_mib,
        "disk_mib": size.disk_mib,
        "disk_max_mib": size.disk_mib,
        // An agent's sandbox is stopped, its disk kept; any other goes.
        "lifecycle_policy": {
            "idle_expiry_seconds": idle + BACKSTOP_MARGIN,
            "on_idle_timeout": on_idle,
            "timeout_seconds": lifetime(spec.ttl_secs),
            "on_timeout": on_timeout,
            "wake_on_request": false,
        },
        // Daytona deletes one not running by then; the reaper's own wait is
        // shorter.
        "create_timeout_seconds": (boot_deadline().as_secs() + BACKSTOP_MARGIN).min(SESSION_MAX),
        "wait_seconds": 0,
    });
    if let Some(i) = image {
        body["image"] = json!(i);
    }
    if let Some(r) = region {
        body["region_id"] = json!(r);
    }
    body
}

/// GiB of guaranteed memory per core v2 bills at the least: a sandbox is
/// billed one core per 8 GiB of memory, whatever its CPU limit (billing.md).
const GIB_PER_CORE: f64 = 8.0;

/// What a second of this sandbox's running costs at most: its cores - its
/// CPU limit (`cores_max`), or one per 8 GiB of its memory limit when that
/// is more, as v2 bills - its memory limit (else its guarantee) and its
/// disk, at the published prices. Billing charges the guarantee or the use,
/// whichever is higher, and never more than these limits, so the figure is
/// never under the bill.
pub fn usd_per_sec(v: &Value) -> f64 {
    let f = |k: &str| v[k].as_f64();
    let mem = f("memory_max_mib").or(f("memory_mib")).unwrap_or(0.0) / 1024.0;
    let cores = f("cores_max")
        .or(f("cpu"))
        .unwrap_or(0.0)
        .max(mem / GIB_PER_CORE);
    let disk = f("disk_mib").unwrap_or(0.0) / 1024.0;
    (cores * CORE_USD_H + mem * MEM_GIB_USD_H + disk * DISK_GIB_USD_H) / 3600.0
}

/// A sandbox access token as an ssh user name: `<id>#<token>` (ssh-access.md),
/// so the token is checked to be one plain word (letters, digits and
/// `-._~+/=`, the characters of a JWT or base64) - nothing ssh could read
/// as an option, a host or a second user.
fn ssh_user(pid: &str, token: &str) -> Result<String> {
    let ok = !token.is_empty()
        && token.len() <= 4096
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-._~+/=".contains(&b));
    if !ok || !ssh_id_ok(pid) {
        bail!("daytona minted no usable SSH token for sandbox {pid}");
    }
    Ok(format!("{pid}#{token}"))
}

/// The region's SSH gateway a sandbox names: a host name and a port.
fn gateway(pid: &str, v: &Value) -> Result<(String, u16)> {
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
        _ => bail!("daytona gave no SSH gateway Celestial can use for sandbox {pid}"),
    }
}

/// The exit code of a terminal process (ProcessDto): its `exitCode`, else
/// 128 and its signal's number, as a shell reports one.
fn exit_of(p: &Value) -> Option<i64> {
    if let Some(e) = p["exitCode"].as_i64() {
        return Some(e);
    }
    let n = match p["signal"].as_str()? {
        "SIGHUP" => 1,
        "SIGINT" => 2,
        "SIGQUIT" => 3,
        "SIGABRT" => 6,
        "SIGKILL" => 9,
        "SIGSEGV" => 11,
        "SIGPIPE" => 13,
        "SIGALRM" => 14,
        "SIGTERM" => 15,
        _ => return None,
    };
    Some(128 + n)
}

/// One page of a process's log (`ProcessLogsResponse`, base64 frames) added
/// to `out` (stdout) and `err` (stderr); every other channel is not the
/// command's. An error for a frame that is not base64.
fn take_frames(page: &Value, out: &mut Vec<u8>, err: &mut Vec<u8>) -> Result<()> {
    for f in page["frames"].as_array().into_iter().flatten() {
        let data = crate::docker::base64_decode(f["data"].as_str().unwrap_or_default().as_bytes())
            .ok_or_else(|| Error("daytona sent a log frame that is not base64".into()))?;
        match f["channel"].as_str() {
            Some("stdout") => out.extend_from_slice(&data),
            Some("stderr") => err.extend_from_slice(&data),
            _ => {}
        }
    }
    Ok(())
}

/// The newest start of sandbox `pid` at or after `since` in a page of v2's
/// audit log (`AuditLogPage`): action `start`, target `pid`, a 2xx
/// `status_code`. An entry missing any of these, or its time, is not
/// counted. An error when the page has no `audit_logs`: a log that cannot
/// be read is never taken for one with no start in it.
fn newest_start(page: &Value, pid: &str, since: u64) -> Result<Option<Start>> {
    let Some(items) = page["audit_logs"].as_array() else {
        bail!("daytona's audit log answered with no audit_logs");
    };
    let s = |v: &Value, k: &str| v[k].as_str().unwrap_or_default().to_string();
    Ok(items
        .iter()
        .filter(|v| v["action"] == "start" && v["target_id"] == pid)
        .filter(|v| {
            v["status_code"]
                .as_f64()
                .is_some_and(|c| (200.0..300.0).contains(&c))
        })
        .filter_map(|v| {
            let at = v["created_at"].as_str().and_then(util::rfc3339)?;
            (at >= since).then(|| Start {
                at,
                user: Some(s(v, "actor_email"))
                    .filter(|e| !e.is_empty())
                    .unwrap_or_else(|| s(v, "actor_user_id")),
                // A user's own login is `actor_kind` user with no key.
                api_key: v["actor_kind"] != "user"
                    || !s(v, "actor_key_id").is_empty()
                    || !s(v, "actor_key_prefix").is_empty(),
                partner: !s(v, "actor_partner").is_empty(),
                user_agent: s(v, "user_agent"),
            })
        })
        .max_by_key(|x| x.at))
}

impl Daytona {
    async fn v2_sandbox(&self, pid: &str, until: Instant) -> Result<Value> {
        self.api(
            "GET",
            &format!("/sandboxes/{}", q(pid)),
            None,
            Retry::Safe,
            until,
        )
        .await
    }

    /// A running sandbox's toolbox base URL: `{toolbox_proxy_url}/{id}`.
    fn v2_toolbox_of(pid: &str, v: &Value) -> Result<String> {
        let st = v["status"].as_str().unwrap_or("unknown");
        if st != "running" {
            bail!("sandbox {pid} is {}", state_word(st));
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

    async fn v2_toolbox(&self, pid: &str, until: Instant) -> Result<String> {
        let v = self.v2_sandbox(pid, until).await?;
        Self::v2_toolbox_of(pid, &v)
    }

    /// Reads a new sandbox until it is `running`, as v0's wait does: one
    /// Daytona says is still being made at the provider deadline (`queued`,
    /// `pending`, `assigned`, `booting`) is waited on, said once, to the boot
    /// deadline; one in any other state then, or that failed, is refused.
    async fn v2_wait_running(&self, pid: &str, t0: Instant) -> Result<Value> {
        let (soft, hard) = (t0 + deadline(), t0 + boot_deadline());
        let mut pause = Duration::from_millis(250);
        let mut said = false;
        loop {
            let v = self
                .v2_sandbox(pid, (Instant::now() + deadline()).min(hard))
                .await?;
            let st = v["status"].as_str().unwrap_or_default();
            if st == "running" {
                return Ok(v);
            }
            if matches!(st, "failed" | "lost" | "deleting" | "deleted") {
                let why = v["error"].as_str().unwrap_or("");
                bail!(
                    "sandbox {pid} is {st} while waiting for running{}",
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
                if !MAKING.contains(&st) {
                    bail!("sandbox {pid} is still {st}, not running, at the deadline ({waited}s)");
                }
                if now + pause >= hard {
                    bail!(
                        "sandbox {pid} is still {st}, not running, at the boot deadline ({waited}s; CEL_SANDBOX_BOOT_SECS sets it)"
                    );
                }
                if !said {
                    said = true;
                    eprintln!(
                        "cel sandbox: daytona sandbox {pid} is still {st} after {waited}s - a first boot from an image takes minutes; waiting for it, up to {}s in all (CEL_SANDBOX_BOOT_SECS)",
                        boot_deadline().as_secs()
                    );
                }
            }
            tokio::time::sleep(pause).await;
            pause = (pause * 3 / 2).min(Duration::from_secs(2));
        }
    }

    /// Reads the sandbox until it is `want` (`stopped` takes `paused` too),
    /// or ends somewhere it cannot leave.
    async fn v2_wait_for(&self, pid: &str, want: &str, until: Instant) -> Result<Value> {
        let mut pause = Duration::from_millis(250);
        loop {
            let v = self.v2_sandbox(pid, until).await?;
            let st = v["status"].as_str().unwrap_or_default();
            if st == want || (want == "stopped" && st == "paused") {
                return Ok(v);
            }
            if matches!(st, "failed" | "lost" | "deleting" | "deleted") {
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
            if Instant::now() + pause >= until {
                bail!("sandbox {pid} is still {st}, not {want}, at the deadline");
            }
            tokio::time::sleep(pause).await;
            pause = (pause * 3 / 2).min(Duration::from_secs(2));
        }
    }

    /// A stop or start (`verb`), asked again with pauses while Daytona
    /// refuses it with 409 (another change of the sandbox in progress), then
    /// waited for until the sandbox is `want`. A refusal of one already
    /// there, or on its way, is the change done.
    async fn v2_change(&self, pid: &str, verb: &str, want: &str) -> Result<()> {
        let until = Instant::now() + deadline();
        let path = format!("/sandboxes/{}/{verb}", q(pid));
        let mut pause = Duration::from_millis(500);
        while !self.ask("POST", &path, until).await? {
            let v = self.v2_sandbox(pid, until).await?;
            let st = v["status"].as_str().unwrap_or_default();
            if matches!(st, "deleting" | "deleted") {
                bail!("sandbox {pid} is being destroyed: no {verb}");
            }
            let on_its_way = match want {
                "stopped" => matches!(st, "stopped" | "stopping" | "paused"),
                _ => st == "running" || MAKING.contains(&st),
            };
            if on_its_way {
                break;
            }
            if Instant::now() + pause >= until {
                bail!(
                    "daytona refused to {verb} sandbox {pid} until the deadline: another state change was in progress (it is {st})"
                );
            }
            tokio::time::sleep(pause).await;
            pause = (pause * 2).min(Duration::from_secs(4));
        }
        self.v2_wait_for(pid, want, until).await?;
        Ok(())
    }

    /// Runs argv in `cwd` as a toolbox process of its own and waits for it
    /// (at most `timeout`, which Daytona enforces too). Past it, or when the
    /// wait itself failed (a poll that errs leaves the command running),
    /// every process carrying its tag is killed - the command and all it
    /// started - before its record and log are deleted. Every one of those
    /// failures is said, none hidden behind another.
    async fn v2_run(
        &self,
        tb: &str,
        argv: &[String],
        cwd: &str,
        timeout: Duration,
        until: Instant,
    ) -> Result<ExecOut> {
        let tag = format!("cel-{}", util::random_hex(6)?);
        let body = json!({
            "kind": "exec",
            "argv": argv,
            "cwd": cwd,
            "tag": tag,
            "stdin": "closed",
            "keepLogs": "until_cleanup",
            "timeoutMs": timeout.as_millis().max(1) as u64,
        });
        // Started once: tried again only when curl never connected.
        let b = self
            .tool(
                tb,
                "POST",
                "/processes",
                Body::Json(&body),
                JSON_MAX,
                Retry::Unsent,
                until,
            )
            .await?;
        let p: Value = serde_json::from_slice(&b)?;
        let Some(id) = p["id"].as_str().filter(|c| !c.is_empty()).map(String::from) else {
            bail!("daytona started a process without an id");
        };
        let r = self.v2_follow(tb, &id, &tag, timeout, until).await;
        let mut why = Vec::new();
        if let Err(e) = &r {
            why.push(e.0.clone());
            if let Err(k) = self.v2_kill(tb, &tag, until).await {
                why.push(format!("its processes could not be killed: {}", k.0));
            }
        }
        if let Err(e) = self.v2_delete(tb, &id, &tag, until).await {
            why.push(e.0);
        }
        match r {
            Ok(out) if why.is_empty() => Ok(out),
            _ => bail!("{}", why.join("; ")),
        }
    }

    /// Deletes a process's record and log. A record of one still running
    /// cannot be deleted (400 `UNSUPPORTED_OPERATION`): its tag is killed and
    /// the delete asked once more. Gone already (404) is done.
    async fn v2_delete(&self, tb: &str, id: &str, tag: &str, until: Instant) -> Result<()> {
        let url = format!("{tb}/processes/{}", q(id));
        let end = until + Duration::from_secs(15);
        let mut st = 0;
        let mut b = Vec::new();
        for attempt in 0..2 {
            (st, b) = self
                .http("DELETE", &url, Body::None, JSON_MAX, Retry::Safe, end)
                .await?;
            if (200..300).contains(&st) || st == 404 {
                return Ok(());
            }
            if st != 400 || attempt == 1 {
                break;
            }
            self.v2_kill(tb, tag, until).await?;
        }
        bail!("daytona toolbox DELETE /processes: {}", error_text(st, &b))
    }

    /// Kills every process carrying `tag`, and all they started. A kill
    /// that could not finish in its time (408 `PROCESS_KILL_INCOMPLETE`:
    /// some still ran, or another start or kill under the tag was under
    /// way) is asked again with pauses, as the toolbox says to.
    async fn v2_kill(&self, tb: &str, tag: &str, until: Instant) -> Result<()> {
        let url = format!("{tb}/processes:kill");
        let body = json!({ "tag": tag, "timeoutMs": 10_000 });
        let end = until + Duration::from_secs(15);
        let mut pause = Duration::from_millis(500);
        loop {
            let (st, b) = self
                .http("POST", &url, Body::Json(&body), JSON_MAX, Retry::Safe, end)
                .await?;
            match st {
                200..=299 => return Ok(()),
                408 if Instant::now() + pause < end => {
                    tokio::time::sleep(pause).await;
                    pause = (pause * 2).min(Duration::from_secs(4));
                }
                _ => bail!(
                    "daytona toolbox POST /processes:kill: {}",
                    error_text(st, &b)
                ),
            }
        }
    }

    async fn v2_follow(
        &self,
        tb: &str,
        id: &str,
        tag: &str,
        timeout: Duration,
        until: Instant,
    ) -> Result<ExecOut> {
        let started = Instant::now();
        let killed = || {
            Error(format!(
                "command ran past its {}s timeout and was killed",
                timeout.as_secs()
            ))
        };
        let mut pause = Duration::from_millis(200);
        let p = loop {
            let b = self
                .tool(
                    tb,
                    "GET",
                    &format!("/processes/{}", q(id)),
                    Body::None,
                    JSON_MAX,
                    Retry::Safe,
                    until,
                )
                .await?;
            let p: Value = serde_json::from_slice(&b)?;
            if p["state"] == "terminal" {
                break p;
            }
            // Daytona stops it at its timeout; a few seconds more for that,
            // then it and everything it started are killed here.
            let left = (timeout + Duration::from_secs(5)).saturating_sub(started.elapsed());
            if left.is_zero() || Instant::now() >= until {
                self.v2_kill(tb, tag, until).await?;
                return Err(killed());
            }
            tokio::time::sleep(pause.min(left)).await;
            pause = (pause * 3 / 2).min(Duration::from_secs(2));
        };
        match p["reason"].as_str() {
            Some("timed_out") => {
                // What it started may outlive it: killed by its tag.
                self.v2_kill(tb, tag, until).await?;
                return Err(killed());
            }
            Some(r @ ("failed" | "lost")) => {
                bail!("daytona says the command {r}: it did not run to its end")
            }
            _ => {}
        }
        let Some(exit) = exit_of(&p) else {
            bail!("daytona says the command ended without an exit code");
        };
        let (mut out, mut err) = (Vec::new(), Vec::new());
        let mut cursor = String::new();
        for _ in 0..100_000 {
            let mut path = format!("/processes/{}/logs?encoding=base64", q(id));
            if !cursor.is_empty() {
                path.push_str(&format!("&cursor={}", q(&cursor)));
            }
            let b = self
                .tool(tb, "GET", &path, Body::None, JSON_MAX, Retry::Safe, until)
                .await?;
            let page: Value = serde_json::from_slice(&b)?;
            take_frames(&page, &mut out, &mut err)?;
            let next = page["nextCursor"].as_str().unwrap_or_default();
            let empty = page["frames"].as_array().is_none_or(|f| f.is_empty());
            if page["eof"] == true || empty || next == cursor || out.len() + err.len() > LOGS_MAX {
                break;
            }
            cursor = next.to_string();
        }
        out.truncate(EXEC_OUT_MAX);
        err.truncate(EXEC_OUT_MAX);
        Ok(ExecOut {
            exit,
            stdout: String::from_utf8_lossy(&out).into_owned(),
            stderr: String::from_utf8_lossy(&err).into_owned(),
        })
    }

    pub(super) async fn v2_create(&self, spec: &Spec) -> Result<String> {
        let t0 = Instant::now();
        let until = t0 + deadline();
        let size = match spec.size {
            Some(s) => s,
            None => Size::box_default()?,
        };
        let body = create_body(
            spec,
            &size,
            spec.image.as_deref().or(self.image.as_deref()),
            self.region.as_deref(),
        );
        // Safe to retry: its idempotency key gets the first create back.
        let v = self
            .api("POST", "/sandboxes", Some(&body), Retry::Safe, until)
            .await?;
        let Some(pid) = v["id"].as_str().map(String::from) else {
            bail!("daytona accepted the create but named no sandbox");
        };
        let v = self.v2_wait_running(&pid, t0).await?;
        // `/cel` is Celestial's folder in every sandbox, its user's to write.
        let tb = Self::v2_toolbox_of(&pid, &v)?;
        let argv = ["sh", "-c", INIT_CEL].map(String::from);
        let mk = self
            .v2_run(
                &tb,
                &argv,
                "/",
                Duration::from_secs(30),
                Instant::now() + deadline(),
            )
            .await?;
        if mk.exit != 0 {
            bail!("sandbox {pid}: cannot make /cel: {}", mk.stderr.trim());
        }
        Ok(pid)
    }

    /// The token for one ssh session, the user name it makes and the
    /// sandbox region's gateway.
    pub(super) async fn v2_ssh_access(
        &self,
        pid: &str,
        until: Instant,
    ) -> Result<(String, String, u16)> {
        let v = self.v2_sandbox(pid, until).await?;
        let st = v["status"].as_str().unwrap_or_default();
        if st != "running" {
            bail!(
                "sandbox {pid} is {} at Daytona: resume it first",
                state_word(st)
            );
        }
        let (host, port) = gateway(pid, &v)?;
        // A token for this session alone: ssh and nothing else, no ports,
        // checked when ssh connects; safe to retry.
        let a = self
            .api(
                "POST",
                &format!("/sandboxes/{}/access-token", q(pid)),
                Some(&json!({"operations": ["ssh"], "ports": [], "ttl_seconds": SSH_TOKEN_SECS})),
                Retry::Safe,
                until,
            )
            .await?;
        let user = ssh_user(pid, a["access_token"].as_str().unwrap_or_default())?;
        Ok((user, host, port))
    }

    /// Every sandbox whose labels contain `labels` (all, for `{}`), by
    /// `GET /sandboxes/search` (the plain `GET /sandboxes` is deprecated, and
    /// gone - 410 - where a deployment serves lists from search), page by
    /// page. Where search is not enabled (501 `SEARCH_NOT_CONFIGURED`), by
    /// the plain list, its labels matched here. Deleted ones are left out.
    async fn v2_search(&self, labels: &Value) -> Result<Vec<Value>> {
        let until = Instant::now() + deadline();
        let want = labels.as_object().cloned().unwrap_or_default();
        let mut search = String::from("/sandboxes/search?limit=200");
        if !want.is_empty() {
            search.push_str(&format!("&labels={}", q(&labels.to_string())));
        }
        let found = match self.v2_pages(&search, until).await? {
            Some(found) => found,
            None => self
                .v2_pages("/sandboxes?limit=200", until)
                .await?
                .ok_or_else(|| {
                    Error("daytona: sandbox search is not enabled (501) and neither is the plain list".into())
                })?
                .into_iter()
                .filter(|v| want.iter().all(|(k, x)| &v["labels"][k] == x))
                .collect(),
        };
        Ok(found
            .into_iter()
            .filter(|v| v["status"] != "deleted")
            .collect())
    }

    /// Every sandbox of the paged list at `base` (a path with its query), or
    /// None when its first page answers 501: that list is not enabled here.
    async fn v2_pages(&self, base: &str, until: Instant) -> Result<Option<Vec<Value>>> {
        let mut out = Vec::new();
        let mut cursor = String::new();
        for _ in 0..1000 {
            let mut path = base.to_string();
            if !cursor.is_empty() {
                path.push_str(&format!("&cursor={}", q(&cursor)));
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
            if st == 501 && cursor.is_empty() {
                return Ok(None);
            }
            if !(200..300).contains(&st) {
                bail!(
                    "daytona GET {}: {}",
                    super::shown(&path),
                    error_text(st, &b)
                );
            }
            let page: Value = serde_json::from_slice(&b)?;
            out.extend(page["sandboxes"].as_array().into_iter().flatten().cloned());
            match page["next_cursor"].as_str() {
                Some(c) if !c.is_empty() && c != cursor => cursor = c.to_string(),
                _ => return Ok(Some(out)),
            }
        }
        bail!("daytona: the sandbox list did not end")
    }

    /// Every sandbox Celestial made (`cel.managed=celestial`) that carries a
    /// receipt id. A search may be briefly stale after a change: the reaper
    /// reads a recorded sandbox it does not find on its own before taking it
    /// for lost.
    pub(super) async fn v2_list(&self) -> Result<Vec<Info>> {
        Ok(self
            .v2_search(&json!({"cel.managed": "celestial"}))
            .await?
            .iter()
            .filter(|v| v["labels"]["cel.sandbox"].is_string())
            .map(info_of)
            .collect())
    }

    /// The sandbox labelled with receipt `cel_id`.
    pub(super) async fn v2_resolve(&self, cel_id: &str) -> Result<Option<Info>> {
        Ok(self
            .v2_search(&json!({"cel.sandbox": cel_id}))
            .await?
            .first()
            .map(info_of))
    }

    pub(super) async fn v2_status(&self, pid: &str) -> Result<Info> {
        let v = self.v2_sandbox(pid, Instant::now() + deadline()).await?;
        Ok(info_of(&v))
    }

    /// A recorded sandbox the search left out: None when v2 says it is gone
    /// (404, or `deleted`); any other failure is an error, never gone.
    pub(super) async fn v2_unlisted(&self, pid: &str) -> Result<Option<Info>> {
        let until = Instant::now() + deadline();
        let path = format!("/sandboxes/{}", q(pid));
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
            return Ok(None);
        }
        if !(200..300).contains(&st) {
            bail!("daytona GET {path}: {}", error_text(st, &b));
        }
        let v: Value = serde_json::from_slice(&b)?;
        Ok((v["status"] != "deleted").then(|| info_of(&v)))
    }

    pub(super) async fn v2_exec(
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
        let tb = self.v2_toolbox(pid, until).await?;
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
        self.v2_run(&tb, argv, workdir, timeout, until).await
    }

    pub(super) async fn v2_put(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()> {
        check_path(path)?;
        let until = Instant::now() + deadline();
        let tb = self.v2_toolbox(pid, until).await?;
        // upload makes the missing folders.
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

    pub(super) async fn v2_get(&self, pid: &str, path: &str, max: u64) -> Result<Option<Vec<u8>>> {
        check_path(path)?;
        let until = Instant::now() + deadline();
        let tb = self.v2_toolbox(pid, until).await?;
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

    pub(super) async fn v2_stop(&self, pid: &str) -> Result<()> {
        self.v2_change(pid, "stop", "stopped").await
    }

    /// `start` for a stopped sandbox, `resume` for one Daytona paused.
    pub(super) async fn v2_resume(&self, pid: &str) -> Result<()> {
        let v = self.v2_sandbox(pid, Instant::now() + deadline()).await?;
        let verb = if v["status"] == "paused" {
            "resume"
        } else {
            "start"
        };
        self.v2_change(pid, verb, "running").await
    }

    /// DELETE: accepted (202) or already gone (404) is done. A 409 is asked
    /// again with pauses for half the deadline, then Pending (or at once,
    /// for one already being deleted): the reaper asks again later.
    pub(super) async fn v2_destroy(&self, pid: &str) -> Result<Destroyed> {
        let until = Instant::now() + deadline() / 2;
        let path = format!("/sandboxes/{}", q(pid));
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
                bail!("daytona GET /sandboxes/{pid}: {}", error_text(st, &b));
            }
            let v: Value = serde_json::from_slice(&b)?;
            if matches!(v["status"].as_str(), Some("deleting" | "deleted"))
                || Instant::now() + pause >= until
            {
                return Ok(Destroyed::Pending);
            }
            tokio::time::sleep(pause).await;
            pause = (pause * 2).min(Duration::from_secs(4));
        }
    }

    /// v2's cost: the meter read from its sandbox, with the start and stop it
    /// gives (`persist` as in `Daytona::meter`).
    pub(super) async fn v2_cost(&self, pid: &str, persist: bool) -> Result<Cost> {
        let v = self.v2_sandbox(pid, Instant::now() + deadline()).await?;
        let at = |k: &str| v[k].as_str().and_then(util::rfc3339);
        let running = !NOT_RUNNING.contains(&v["status"].as_str().unwrap_or_default());
        let r = meter::Reading {
            now: util::now(),
            running,
            started: at("started_at"),
            // Without a stop, the last change of a sandbox that is stopped is
            // the latest it can have been.
            stopped: at("stopped_at").or(at("updated_at").filter(|_| !running)),
        };
        let rate = usd_per_sec(&v);
        let t = self.meter(pid, rate, &r, at("created_at"), persist)?;
        Ok(Cost {
            usd: t.high,
            measured_usd: t.measured,
            usd_per_sec: rate,
        })
    }

    /// `POST /sandboxes/{id}/reset-idle-timer`: its idle timeout counts from now.
    pub(super) async fn v2_refresh_activity(&self, pid: &str) -> Result<()> {
        self.api(
            "POST",
            &format!("/sandboxes/{}/reset-idle-timer", q(pid)),
            None,
            Retry::Safe,
            Instant::now() + deadline(),
        )
        .await
        .map(|_| ())
    }

    /// Its lifetime timeout, from now (a new value restarts the countdown):
    /// at `at`, a minute from now at the soonest and the plan's cap at the
    /// latest. Only the time: the action its create gave it (delete, or stop
    /// for an agent's) stays, as an update leaves what it omits.
    pub(super) async fn v2_set_end(&self, pid: &str, at: u64) -> Result<()> {
        let secs = at.saturating_sub(util::now()).clamp(60, SESSION_MAX);
        self.api(
            "PATCH",
            &format!("/sandboxes/{}/lifecycle-policy", q(pid)),
            Some(&json!({ "timeout_seconds": secs })),
            Retry::Safe,
            Instant::now() + deadline(),
        )
        .await
        .map(|_| ())
    }

    /// v2's audit log, read-only: whoever started the sandbox last since
    /// `since`. Only an Enterprise plan may read it (audit-logs.md); on any
    /// other the read is refused, an error, so no start is taken for the
    /// owner's.
    pub(super) async fn v2_last_start(&self, pid: &str, since: u64) -> Result<Option<Start>> {
        let until = Instant::now() + deadline();
        let key = self
            .api("GET", "/api-keys/current", None, Retry::Safe, until)
            .await?;
        let Some(org) = key["context"]["org_id"].as_str().filter(|o| !o.is_empty()) else {
            bail!("the Daytona API key names no organization: its audit log cannot be read");
        };
        let path = format!(
            "/orgs/{}/audit-logs?target_type=sandbox&target_id={}&action=start&start_at={}&limit=200",
            q(org),
            q(pid),
            q(&util::rfc3339_of(since))
        );
        let page = audit_read(self.api("GET", &path, None, Retry::Safe, until).await)?;
        newest_start(&page, pid, since)
    }
}

/// `cel sandbox provider-check --provider daytona` on v2: read-only calls
/// that show what the account answers - field names, statuses, counts, the
/// toolbox proxy URLs and SSH gateways - and never a value that could be
/// secret (no key, no label value, no environment).
pub(super) async fn check(d: &Daytona) -> Result<Value> {
    use super::{distinct, fields};
    let until = Instant::now() + deadline();
    let key = d
        .api("GET", "/api-keys/current", None, Retry::Safe, until)
        .await?;
    let boxes = d.v2_search(&json!({})).await?;
    let imgs = d
        .api("GET", "/images/search?limit=200", None, Retry::Safe, until)
        .await?;
    let items: Vec<Value> = imgs["images"].as_array().cloned().unwrap_or_default();
    Ok(json!({
        "provider": "daytona",
        "api_version": Api::V2.label(),
        "api": d.api,
        "auth": "ok",
        "api_key": {
            "fields": fields(std::slice::from_ref(&key)),
            "permissions": key["project_permissions"],
        },
        "sandboxes": {
            "count": boxes.len(),
            "celestial": boxes.iter().filter(|v| v["labels"]["cel.sandbox"].is_string()).count(),
            "fields": fields(&boxes),
            "statuses": distinct(&boxes, "status"),
            "regions": distinct(&boxes, "region_id"),
            "toolbox_proxy_urls": distinct(&boxes, "toolbox_proxy_url"),
            "ssh_gateways": distinct(&boxes, "ssh_gateway_host"),
        },
        "images": {
            "count": items.len(),
            "more": imgs["next_cursor"].is_string(),
            "fields": fields(&items),
            "statuses": distinct(&items, "status"),
        },
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::provider::SIZES;

    fn spec(ttl: u64, idle: u64) -> Spec {
        Spec {
            id: "sbx-1".into(),
            owner: "alice".into(),
            workspace: "demo".into(),
            image: None,
            env: vec![("CEL_INBOX_ME".into(), "widget".into())],
            ttl_secs: ttl,
            idle_secs: idle,
            size: None,
            limits: Limits::Job,
        }
    }

    /// The create asks for the size given, persistent, its own limits just
    /// past the receipt's, and nothing that would let traffic start it.
    #[test]
    fn a_create_carries_its_size_its_limits_and_no_wake() {
        let small = SIZES[0].1;
        let b = create_body(&spec(3600, 600), &small, Some("cel-agent-abc"), None);
        assert_eq!(b["name"], "cel-sbx-1");
        assert_eq!(b["idempotency_key"], "cel-sbx-1");
        assert_eq!(b["persistent"], true);
        assert_eq!(b["cores_max"], 2.0);
        assert_eq!(b["memory_mib"], 2048);
        assert_eq!(b["memory_max_mib"], 8192);
        assert_eq!(b["disk_mib"], 20480);
        assert_eq!(b["image"], "cel-agent-abc");
        assert!(b.get("region_id").is_none());
        // A job's (or an offload's) goes at its idle time and at its end: a
        // stopped one never reaches its lifetime timeout (it counts running
        // time), so a stop there would bill its disk for ever.
        let p = &b["lifecycle_policy"];
        assert_eq!(p["idle_expiry_seconds"], 1200);
        assert_eq!(p["on_idle_timeout"], "delete");
        assert_eq!(p["timeout_seconds"], 4200);
        assert_eq!(p["on_timeout"], "delete");
        assert_eq!(p["wake_on_request"], false);
        assert_eq!(b["labels"]["cel.managed"], "celestial");
        assert_eq!(b["env"]["CEL_INBOX_ME"], "widget");
        // An agent's: stopped at its idle time and at its end (its disk
        // kept), never deleted for either; idle 2 h + 10 min by default.
        let mut agent = spec(3600, 0);
        agent.limits = Limits::Agent;
        let k = create_body(&agent, &small, None, Some("us-east-ash-1"));
        let kp = &k["lifecycle_policy"];
        assert_eq!(kp["timeout_seconds"], 4200);
        assert_eq!(kp["on_timeout"], "stop");
        assert_eq!(kp["on_idle_timeout"], "stop");
        assert_eq!(kp["idle_expiry_seconds"], 7800);
        assert_eq!(k["region_id"], "us-east-ash-1");
        assert!(k.get("image").is_none());
        // A repo's offload sandbox: stopped when idle (Daytona's idle clock
        // runs on through a stop, so the delete it would make ten minutes
        // on lands on a sandbox this host already stopped and resumes), and
        // deleted at its lifetime, as a job's is.
        let mut offload = spec(3600, 300);
        offload.limits = Limits::Offload;
        let o = create_body(&offload, &small, None, None);
        let op = &o["lifecycle_policy"];
        assert_eq!(op["on_idle_timeout"], "stop");
        assert_eq!(op["idle_expiry_seconds"], 900);
        assert_eq!(op["on_timeout"], "delete");
        assert_eq!(op["timeout_seconds"], 4200);
        // A job with no end of its own: the plan's cap, and still deleted
        // then - never stopped for ever.
        let j = create_body(&spec(0, 0), &small, None, None);
        assert_eq!(j["lifecycle_policy"]["timeout_seconds"], SESSION_MAX);
        assert_eq!(j["lifecycle_policy"]["on_timeout"], "delete");
        assert_eq!(j["lifecycle_policy"]["on_idle_timeout"], "delete");
        // A life past the cap asks for the cap.
        assert_eq!(lifetime(30 * 3600), SESSION_MAX);
    }

    #[test]
    fn statuses_read_as_celestial_states_and_the_lifetime_timeout_is_its_end() {
        for (st, want) in [
            ("running", "running"),
            ("queued", "starting"),
            ("booting", "starting"),
            ("stopping", "stopped"),
            ("paused", "stopped"),
            ("lost", "error"),
            ("deleting", crate::reaper::DESTROYING),
        ] {
            let i = info_of(&json!({"id": "x", "status": st}));
            assert_eq!(i.state, want, "{st}");
            assert_eq!(i.native.as_deref(), Some(st));
        }
        let at = "2026-12-16T10:00:00Z";
        let v = json!({"id": "x", "status": "running", "labels": {"cel.sandbox": "sbx-1", "cel.owner": "alice"},
            "image": {"id": "img_1", "name": "cel-agent-abc"},
            "lifecycle_policy": {"on_timeout": "delete", "timeout_at": at}});
        let i = info_of(&v);
        assert_eq!(i.ends_at, util::rfc3339(at));
        assert_eq!(i.cel_id.as_deref(), Some("sbx-1"));
        assert_eq!(i.image.as_deref(), Some("cel-agent-abc"));
        let stops = json!({"id": "x", "status": "running",
            "lifecycle_policy": {"on_timeout": "stop", "timeout_at": at}});
        assert_eq!(info_of(&stops).ends_at, util::rfc3339(at));
        let none = json!({"id": "x", "status": "running", "lifecycle_policy": null});
        assert_eq!(info_of(&none).ends_at, None);
    }

    #[test]
    fn the_rate_prices_the_limits_and_a_core_per_8_gib() {
        let v = json!({"cpu": 0.5, "cores_max": 2.0, "memory_mib": 2048, "memory_max_mib": 8192, "disk_mib": 20480});
        let h = usd_per_sec(&v) * 3600.0;
        let want = 2.0 * CORE_USD_H + 8.0 * MEM_GIB_USD_H + 20.0 * DISK_GIB_USD_H;
        assert!((h - want).abs() < 1e-9, "{h} != {want}");
        // 32 GiB at most on 2 cores: billed as 4 cores, one per 8 GiB.
        let big = json!({"cores_max": 2.0, "memory_mib": 4096, "memory_max_mib": 32768, "disk_mib": 20480});
        let h = usd_per_sec(&big) * 3600.0;
        let want = 4.0 * CORE_USD_H + 32.0 * MEM_GIB_USD_H + 20.0 * DISK_GIB_USD_H;
        assert!((h - want).abs() < 1e-9, "{h} != {want}");
    }

    /// A stop at or after the lifetime timeout, which stops, is that
    /// timeout's; a stop before it (the owner's, the idle timeout's), or of
    /// one whose timeout deletes, is not.
    #[test]
    fn a_lifetime_stop_is_told_from_any_other_stop() {
        let at = |status: &str, on: &str, timeout: &str, stopped: &str| {
            info_of(&json!({"id": "x", "status": status, "stopped_at": stopped,
                "lifecycle_policy": {"on_timeout": on, "timeout_at": timeout}}))
            .lifetime_stop
        };
        let t = "2026-12-17T10:00:00Z";
        assert!(at("stopped", "stop", t, "2026-12-17T10:00:30Z"));
        assert!(at("stopped", "stop", t, "2026-12-17T09:59:30Z"));
        assert!(!at("stopped", "stop", t, "2026-12-17T08:00:00Z"));
        assert!(!at("stopped", "delete", t, "2026-12-17T10:00:30Z"));
        assert!(!at("running", "stop", t, "2026-12-17T10:00:30Z"));
        assert!(!info_of(&json!({"id": "x", "status": "stopped", "lifecycle_policy": {"on_timeout": "stop", "timeout_at": t}})).lifetime_stop);
    }

    /// An offload sandbox's idle stop is this host's limit, told by the time it
    /// was made at: its last activity plus its idle expiry. A stop away from
    /// that moment, under another policy, or with times that cannot be read is
    /// the owner's.
    #[test]
    fn an_offload_idle_stop_is_told_from_any_other_stop() {
        let idle =
            |status: &str, on_idle: &str, on_timeout: &str, last: Option<&str>, stopped: &str| {
                let mut v = json!({"id": "x", "status": status, "stopped_at": stopped,
                "lifecycle_policy": {"on_idle_timeout": on_idle, "on_timeout": on_timeout,
                    "idle_expiry_seconds": 900, "timeout_at": "2026-12-28T12:00:00Z"}});
                if let Some(l) = last {
                    v["last_activity_at"] = json!(l);
                }
                info_of(&v).idle_stop
            };
        // last activity 09:00:00 and an idle expiry of 900 s: the idle moment is 09:15:00
        let last = Some("2026-12-28T09:00:00Z");
        assert!(idle(
            "stopped",
            "stop",
            "delete",
            last,
            "2026-12-28T09:15:00Z"
        ));
        assert!(idle(
            "stopped",
            "stop",
            "delete",
            last,
            "2026-12-28T09:16:30Z"
        ));
        assert!(
            !idle("stopped", "stop", "delete", last, "2026-12-28T09:05:00Z"),
            "a dashboard stop five minutes after the last activity"
        );
        assert!(
            !idle("stopped", "stop", "delete", last, "2026-12-28T09:45:00Z"),
            "a stop long after the idle moment"
        );
        assert!(
            !idle("stopped", "stop", "stop", last, "2026-12-28T09:15:00Z"),
            "an agent's idle stop"
        );
        assert!(
            !idle("stopped", "delete", "delete", last, "2026-12-28T09:15:00Z"),
            "a job's idle delete"
        );
        assert!(!idle(
            "running",
            "stop",
            "delete",
            last,
            "2026-12-28T09:15:00Z"
        ));
        assert!(
            !idle("stopped", "stop", "delete", None, "2026-12-28T09:15:00Z"),
            "no last activity to tell the moment by"
        );
    }

    #[test]
    fn an_ssh_user_is_the_id_and_a_plain_token_and_nothing_else() {
        assert_eq!(ssh_user("abc-1", "eyJ.x-y_z").unwrap(), "abc-1#eyJ.x-y_z");
        // The token follows `<id>#`, so no word of it starts an argument;
        // only what could end the user name or split it is refused.
        for bad in ["", "a b", "a@b", "pa$$word", "a#b", "a\nb", "a:b"] {
            assert!(ssh_user("abc-1", bad).is_err(), "{bad}");
        }
        assert!(ssh_user("-x", "tok").is_err());
        assert_eq!(
            gateway(
                "s",
                &json!({"ssh_gateway_host": "ssh.us.daytona.com", "ssh_gateway_port": 2222})
            )
            .unwrap(),
            ("ssh.us.daytona.com".into(), 2222)
        );
        for bad in [
            json!({}),
            json!({"ssh_gateway_host": "-oX", "ssh_gateway_port": 22}),
            json!({"ssh_gateway_host": "h", "ssh_gateway_port": 0}),
        ] {
            assert!(gateway("s", &bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn a_process_ends_with_its_code_or_its_signal() {
        assert_eq!(exit_of(&json!({"exitCode": 3})), Some(3));
        assert_eq!(exit_of(&json!({"signal": "SIGKILL"})), Some(137));
        assert_eq!(exit_of(&json!({})), None);
        let (mut o, mut e) = (Vec::new(), Vec::new());
        let page = json!({"frames": [
            {"channel": "stdout", "data": "aGk=", "cursor": "1", "timestamp": 0},
            {"channel": "stderr", "data": "b29wcw==", "cursor": "2", "timestamp": 0},
            {"channel": "setup", "data": "eA==", "cursor": "3", "timestamp": 0}]});
        take_frames(&page, &mut o, &mut e).unwrap();
        assert_eq!((o.as_slice(), e.as_slice()), (&b"hi"[..], &b"oops"[..]));
        assert!(take_frames(
            &json!({"frames": [{"channel": "stdout", "data": "!!"}]}),
            &mut o,
            &mut e
        )
        .is_err());
    }

    /// Only a person's own login is the owner's start; a key's, a partner's,
    /// a failed one or one before the stop is not; a page with no entries
    /// list is an error.
    #[test]
    fn the_owner_start_is_a_user_with_no_key() {
        let e = |kind: &str, key: Option<&str>, code: u16, at: &str| {
            json!({
            "action": "start", "target_id": "s1", "actor_kind": kind, "actor_email": "o@example.com",
            "actor_key_prefix": key, "actor_partner": null, "status_code": code,
            "created_at": at, "user_agent": "Mozilla"})
        };
        let since = util::rfc3339("2026-12-16T09:00:00Z").unwrap();
        let page = json!({"audit_logs": [
            e("api_key", Some("dtn_"), 200, "2026-12-16T10:00:00Z"),
            e("user", None, 200, "2026-12-16T09:30:00Z"),
            e("user", None, 500, "2026-12-16T11:00:00Z"),
            e("user", None, 200, "2026-12-16T08:00:00Z")]});
        let s = newest_start(&page, "s1", since).unwrap().unwrap();
        assert!(s.api_key, "the newest is the key's");
        let page = json!({"audit_logs": [e("user", None, 200, "2026-12-16T09:30:00Z")]});
        let s = newest_start(&page, "s1", since).unwrap().unwrap();
        assert!(s.by_dashboard());
        assert_eq!(s.user, "o@example.com");
        assert!(newest_start(&json!({}), "s1", since).is_err());
    }
}
