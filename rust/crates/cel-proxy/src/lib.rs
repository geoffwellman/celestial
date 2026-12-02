//! `cel sandbox-proxy`: the capped model proxy (systemd/cel-sandbox-proxy.service).
//!
//! * Listens on 127.0.0.1 only (`CEL_SANDBOX_PROXY_ADDR`, default
//!   127.0.0.1:8318; any non-loopback address is refused), and on a unix
//!   socket (`~/.local/share/cel/sandbox/proxy/proxy.sock`,
//!   `CEL_SANDBOX_PROXY_SOCKET`) whose folder is mounted read-only into each
//!   sandbox with a model token - the sandbox's one way out. A bound on
//!   connections served at once covers both, with a time limit on reading
//!   headers and body.
//! * A request is authenticated from its headers alone, before any body is
//!   read: `Authorization: Bearer <token>`, whose sha256 names one receipt
//!   (compared in constant time). Only a model API endpoint (POST to
//!   [`ENDPOINTS`]) is forwarded.
//! * The body is then read (at most 6 MiB, within 30 s), parsed and
//!   re-serialised, so the gateway sees exactly the request that was judged.
//!   Memory is bounded: at most MAX_CONNS connections hold a body each (two
//!   copies while it is collected), and
//!   only PARSE_SLOTS parse one at a time (see `fits_memory_max`).
//!   Under the receipt's lock: the sandbox must be running, the token
//!   unexpired, the model on the allowlist, the request cap not reached, and
//!   the token cap must hold this request's reservation (its max output tokens
//!   plus an estimate of its input) on top of what is used and reserved.
//! * An audit row (`audit.jsonl`) is written BEFORE each upstream call, and for
//!   each refusal, unknown tokens included.
//! * The request goes to the gateway (`CEL_SANDBOX_GATEWAY`, default
//!   http://127.0.0.1:8317) with the gateway key, the only secret this process
//!   holds (`CEL_GATEWAY_KEY`, from its EnvironmentFile), and none of the
//!   caller's credentials, hop-by-hop or forwarding headers, and with only
//!   the query parameters in [`QUERY_KEYS`]. The response
//!   streams back; its usage is read event by event as it passes, the stream
//!   is read to its end even when the caller leaves, and then the reservation
//!   is settled: the reported tokens (Anthropic's cache reads and writes
//!   included), or the whole reservation when none were reported.
//! * A reservation left by a proxy that stopped mid-request is settled when
//!   the next one starts, before it listens: booked whole, as a request
//!   whose usage was never reported is.
//! * Unauthenticated refusals are audited at most UNAUTH_PER_MIN a minute,
//!   then one row saying how many were not, so a flood cannot fill the disk.
//! * THE PUBLIC PATH. The box's Tailscale funnel publishes the mount
//!   `sandbox.proxy_public_prefix` (default /cel-proxy) to
//!   `http://127.0.0.1:8318<prefix>` (`cel sandbox expose print`): the funnel
//!   strips its mount and joins the rest to the target's path, so a remote
//!   sandbox's `<prefix>/v1/messages` arrives here as that path. The prefix is
//!   taken off before the endpoint check and the forward; `<prefix>` alone or
//!   a lookalike (`<prefix>X/...`) is not, and so is refused. Local callers
//!   keep the plain paths. A prefix setting that cannot be read or is invalid
//!   stops the proxy from starting.
//! * THE GATE (that path is on the internet). Each request is counted
//!   against its source: the TCP peer; or, when the peer is loopback AND the
//!   request came by the public prefix - which only the funnel's local proxy
//!   sends, and it sets X-Forwarded-For to the client it took the connection
//!   from - that header's address. IPv6 sources are counted by their /64. A
//!   source given SOURCE_FAILS_PER_MIN 401s this minute, or any source once
//!   ALL_FAILS_PER_MIN were given (save one that authenticated in the last
//!   AUTHED_KEEP_MIN minutes), gets 429 before its token is even hashed. At
//!   most SOURCES_MAX sources are tracked.
//! * A missing, unknown or expired token, or one of a sandbox that is not
//!   running, gets 401 with one fixed body that says nothing of which. Other
//!   refusals speak only of the caller's own request and sandbox: gateway
//!   addresses and errors, and the proxy's own failures, go to stderr. A
//!   gateway error answer other than 400 (the request's own fault, such as a
//!   prompt too long, which an agent acts on) reaches the caller as its status
//!   with a fixed body; 401 and 403 as 502, as they refuse the proxy's key,
//!   not the caller's.

use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper::body::{Frame, Incoming};
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::Write;
use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream, UnixListener};
use tokio::sync::Semaphore;

use cel_sandbox::receipt::{self, State};
use cel_sandbox::{boxconfig, expose, ledger, notify, paths, util};

pub const UNIT: &str = "cel-sandbox-proxy";
/// The largest request body the proxy reads (it must read it to see the model).
const MAX_BODY: usize = 6 << 20;
/// Connections served at once; more wait for a slot.
const MAX_CONNS: usize = 8;
/// Requests one sandbox has in flight at once; past it, 429. Taken after the
/// token is known, so one sandbox cannot hold every connection slot.
const SANDBOX_CONNS: usize = 4;
/// Response frames queued between the upstream reader and the caller.
const CHAN_FRAMES: usize = 4;
/// The upstream connection's read buffer, so the largest response frame.
const FRAME_MAX: usize = 256 << 10;
/// Bodies parsed and re-encoded at once (a parsed body takes several times
/// its size for a moment).
const PARSE_SLOTS: usize = 2;
/// The unit's MemoryMax (systemd/cel-sandbox-proxy.service).
const MEMORY_MAX: usize = 256 << 20;
/// Unauthenticated refusals audited per minute.
const UNAUTH_PER_MIN: u32 = 20;
/// THE GATE (docs/sandboxes.md): 401s one source is given in a minute; then
/// 429 for the rest of it, before its token is looked at. An honest caller
/// with a bad token needs a few; a guesser gets one a second.
const SOURCE_FAILS_PER_MIN: u32 = 60;
/// 401s given to all sources together in a minute; past it, only a source
/// that authenticated lately has its token looked at.
const ALL_FAILS_PER_MIN: u32 = 600;
/// Minutes a source that authenticated stays past ALL_FAILS_PER_MIN.
const AUTHED_KEEP_MIN: u64 = 10;
/// Sources tracked at once, in each of the gate's two tables (about 100 KiB
/// together).
const SOURCES_MAX: usize = 4096;
/// The one message of every 401, whatever check failed.
const UNAUTHORIZED: &str = "unauthorized";
/// The message of the gate's 429.
const BUSY: &str = "too many unauthenticated requests; try again in a minute";
/// The message when the proxy itself cannot serve (details on stderr).
const UNAVAILABLE: &str = "the model proxy is unavailable";
const HEADER_TIMEOUT: Duration = Duration::from_secs(10);
const BODY_TIMEOUT: Duration = Duration::from_secs(30);
/// Output tokens reserved for a request that names no maximum.
const DEFAULT_MAX_OUT: u64 = 4096;
/// A line of response longer than this is scanned and cut, so one huge line
/// cannot grow the usage scanner without bound.
const LINE_MAX: usize = 1 << 20;

/// The gateway endpoints a sandbox may call: method POST, exact path (a query
/// string is allowed).
pub const ENDPOINTS: &[&str] = &[
    "/v1/chat/completions",
    "/v1/completions",
    "/v1/messages",
    "/v1/messages/count_tokens",
    "/v1/responses",
    "/v1/embeddings",
];

/// The query parameters passed on to the gateway (Anthropic's `beta`, Azure
/// style `api-version`), each with a plain value; any other is dropped.
pub const QUERY_KEYS: &[&str] = &["beta", "api-version"];

/// THE MEMORY BOUND, worst case at once, kept under three quarters of the
/// unit's MemoryMax (the rest is margin):
/// * each of MAX_CONNS connections holds at most: its request body twice
///   (2 x MAX_BODY: `Limited::collect().to_bytes()` holds the collected
///   chunks and the joined copy for a moment; after parsing only the
///   re-encoding, no larger, is kept), its usage scanner (a line up to
///   LINE_MAX, and the copy scanned: 2 x LINE_MAX), and the response frames
///   queued for its caller (CHAN_FRAMES frames of at most FRAME_MAX, the
///   upstream read buffer);
/// * PARSE_SLOTS bodies being parsed, each taking up to three times its size
///   more for a moment (the parsed value at about twice, the re-encoding;
///   the bytes are already counted above);
/// * 32 MiB for the runtime, buffers, receipts and audit writes.
///
/// 8 x (12 + 2 + 1) + 2 x 3 x 6 + 32 = 188 MiB, under 192 MiB (75% of 256).
pub const fn fits_memory_max() -> bool {
    MAX_CONNS * (2 * MAX_BODY + 2 * LINE_MAX + CHAN_FRAMES * FRAME_MAX)
        + PARSE_SLOTS * 3 * MAX_BODY
        + (32 << 20)
        <= MEMORY_MAX / 4 * 3
}
const _: () = assert!(fits_memory_max());

struct Cfg {
    gateway_host: String,
    gateway_key: String,
    /// `sandbox.proxy_public_prefix`, read once at start.
    prefix: String,
    parse: Semaphore,
    unauth: Mutex<Window>,
    gate: Mutex<Gate>,
    /// Each sandbox's own request slots (SANDBOX_CONNS).
    per_sandbox: Mutex<HashMap<String, Arc<Semaphore>>>,
    /// Each sandbox's own refusal-audit budget, as `unauth` is for callers
    /// with no known token.
    sandbox_audit: Mutex<HashMap<String, Window>>,
}

/// The unauthenticated-refusal audit budget: the minute, the rows written in
/// it, and the refusals not written.
#[derive(Default)]
struct Window {
    minute: u64,
    rows: u32,
    dropped: u64,
}

impl Window {
    /// Whether this refusal gets a row, and how many before it did not (to
    /// be said once, on the first row of a new minute).
    fn admit(&mut self, now: u64) -> (bool, u64) {
        let m = now / 60;
        let mut said = 0;
        if m != self.minute {
            said = std::mem::take(&mut self.dropped);
            self.minute = m;
            self.rows = 0;
        }
        if self.rows >= UNAUTH_PER_MIN {
            self.dropped += 1;
            return (false, said);
        }
        self.rows += 1;
        (true, said)
    }
}

/// The query string passed on: only [`QUERY_KEYS`], each with a value of
/// letters, digits, `.`, `_` or `-` (at most 64); `?` included when any.
pub fn forward_query(q: Option<&str>) -> String {
    let kept: Vec<&str> = q
        .unwrap_or("")
        .split('&')
        .filter(|kv| {
            let (k, v) = kv.split_once('=').unwrap_or((kv, ""));
            QUERY_KEYS.contains(&k)
                && v.len() <= 64
                && v.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
        })
        .collect();
    if kept.is_empty() {
        String::new()
    } else {
        format!("?{}", kept.join("&"))
    }
}

/// The gate's minute: the 401s given, per source and in all, and the sources
/// that authenticated lately (with the minute they last did).
#[derive(Default)]
struct Gate {
    minute: u64,
    all: u32,
    fails: HashMap<IpAddr, u32>,
    authed: HashMap<IpAddr, u64>,
}

impl Gate {
    fn roll(&mut self, now: u64) {
        let m = now / 60;
        if m != self.minute {
            self.minute = m;
            self.all = 0;
            self.fails.clear();
            self.authed
                .retain(|_, at| m.saturating_sub(*at) < AUTHED_KEEP_MIN);
        }
    }

    /// Whether a request from `src` may have its token looked at.
    fn admit(&mut self, src: IpAddr, now: u64) -> bool {
        self.roll(now);
        let own = match self.fails.get(&src) {
            Some(&n) => n < SOURCE_FAILS_PER_MIN,
            // A source the full table cannot count is refused, not forgotten.
            None => self.fails.len() < SOURCES_MAX,
        };
        own && (self.all < ALL_FAILS_PER_MIN || self.authed.contains_key(&src))
    }

    /// A 401 given to `src`.
    fn failed(&mut self, src: IpAddr, now: u64) {
        self.roll(now);
        self.all = self.all.saturating_add(1);
        if let Some(n) = self.fails.get_mut(&src) {
            *n = n.saturating_add(1);
        } else if self.fails.len() < SOURCES_MAX {
            self.fails.insert(src, 1);
        }
    }

    /// `src` showed a good token.
    fn authenticated(&mut self, src: IpAddr, now: u64) {
        self.roll(now);
        if self.authed.len() < SOURCES_MAX || self.authed.contains_key(&src) {
            self.authed.insert(src, self.minute);
        }
    }
}

/// The path with the public prefix taken off, and whether it had it: only
/// `<prefix>/...` does; `<prefix>` alone or `<prefix>X/...` keep their path.
pub fn unprefixed<'a>(path: &'a str, prefix: &str) -> (&'a str, bool) {
    match path.strip_prefix(prefix) {
        Some(rest) if rest.starts_with('/') => (rest, true),
        _ => (path, false),
    }
}

/// The source a request is counted against: the TCP peer, or - when the peer
/// is loopback and the request came by the public prefix (the funnel's local
/// proxy, which sets X-Forwarded-For to its client, dropping any the client
/// sent) - the header's last address. IPv6 by its /64, which one holder
/// usually has whole.
pub fn source(peer: IpAddr, public: bool, forwarded_for: Option<&str>) -> IpAddr {
    let ip = match forwarded_for {
        Some(v) if public && peer.is_loopback() => v
            .rsplit(',')
            .next()
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(peer),
        _ => peer,
    };
    match ip {
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => IpAddr::V4(v4),
            None => {
                let s = v6.segments();
                IpAddr::V6(Ipv6Addr::new(s[0], s[1], s[2], s[3], 0, 0, 0, 0))
            }
        },
        v4 => v4,
    }
}

/// How a gateway answer reaches the caller: None to pass it through
/// (success, and 400 - the request's own fault, such as a prompt too long),
/// else the status to answer with a fixed body. 401 and 403 refuse the
/// proxy's key, not the caller's: 502.
pub fn shown_status(s: StatusCode) -> Option<StatusCode> {
    if !(s.is_client_error() || s.is_server_error()) || s == StatusCode::BAD_REQUEST {
        None
    } else if matches!(s.as_u16(), 401 | 403 | 407) {
        Some(StatusCode::BAD_GATEWAY)
    } else {
        Some(s)
    }
}

type Body = http_body_util::combinators::BoxBody<Bytes, hyper::Error>;

fn full(b: impl Into<Bytes>) -> Body {
    Full::new(b.into()).map_err(|never| match never {}).boxed()
}

fn refuse(code: StatusCode, msg: &str) -> Response<Body> {
    let mut r = Response::new(full(
        json!({"error": {"type": "cel_sandbox_proxy", "message": msg}}).to_string(),
    ));
    *r.status_mut() = code;
    r.headers_mut()
        .insert("content-type", "application/json".parse().expect("static"));
    r
}

/// One audit row, appended under `flock`.
pub fn audit(row: &Value) -> std::io::Result<()> {
    std::fs::create_dir_all(paths::root())?;
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(paths::audit())?;
    f.lock()?;
    let mut line = row.to_string();
    line.push('\n');
    f.write_all(line.as_bytes())
}

/// Runs blocking file work (locks, receipts, the ledger) off the async workers.
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(f).await.ok()
}

async fn audit_refusal(sandbox: Option<String>, model: Option<String>, reason: String) {
    blocking(move || {
        let _ = audit(&json!({"ts": util::now(), "sandbox": sandbox, "model": model, "decision": "refused", "reason": reason}));
    })
    .await;
}

/// A refusal of a known sandbox: audited within that sandbox's own minute
/// budget (UNAUTH_PER_MIN), then one row saying how many were not.
async fn audit_limited(cfg: &Cfg, sandbox: String, model: Option<String>, reason: String) {
    let now = util::now();
    let (write, dropped) = match cfg.sandbox_audit.lock() {
        Ok(mut m) => m.entry(sandbox.clone()).or_default().admit(now),
        Err(_) => (true, 0),
    };
    if dropped > 0 {
        let row = json!({"ts": now, "sandbox": sandbox, "model": null, "decision": "refused",
                         "reason": format!("{dropped} more refusals of this sandbox were not written a row each (at most {UNAUTH_PER_MIN} a minute)"),
                         "suppressed": dropped});
        blocking(move || {
            let _ = audit(&row);
        })
        .await;
    }
    if write {
        audit_refusal(Some(sandbox), model, reason).await;
    }
}

/// A refusal before any token was good: audited within the minute's budget,
/// with the source it was counted against.
async fn audit_unauthenticated(cfg: &Cfg, src: IpAddr, sandbox: Option<String>, reason: &str) {
    let now = util::now();
    let (write, dropped) = match cfg.unauth.lock() {
        Ok(mut w) => w.admit(now),
        Err(_) => (true, 0),
    };
    if dropped > 0 {
        let row = json!({"ts": now, "sandbox": null, "model": null, "decision": "refused",
                         "reason": format!("{dropped} more unauthenticated requests were refused without a row each (at most {UNAUTH_PER_MIN} a minute)"),
                         "suppressed": dropped});
        blocking(move || {
            let _ = audit(&row);
        })
        .await;
    }
    if write {
        let row = json!({"ts": now, "sandbox": sandbox, "model": null, "decision": "refused",
                         "reason": reason, "source": src.to_string()});
        blocking(move || {
            let _ = audit(&row);
        })
        .await;
    }
}

/// THE 401: one body whatever failed; the failure counted against the
/// source and the reason audited, never sent.
async fn unauthorized(
    cfg: &Cfg,
    src: IpAddr,
    sandbox: Option<String>,
    reason: &str,
) -> Response<Body> {
    if let Ok(mut g) = cfg.gate.lock() {
        g.failed(src, util::now());
    }
    audit_unauthenticated(cfg, src, sandbox, reason).await;
    refuse(StatusCode::UNAUTHORIZED, UNAUTHORIZED)
}

/// Usage figures read from a response as it streams: each complete line (an
/// SSE event, or a line of JSON) is scanned as it passes, and the largest
/// value seen for each figure is kept - Anthropic reports input tokens in its
/// first event and the running output count later; OpenAI the totals last.
#[derive(Default)]
pub struct UsageScan {
    buf: Vec<u8>,
    input: u64,
    /// Anthropic's prompt-cache reads and writes, which its `input_tokens`
    /// leaves out (OpenAI's `prompt_tokens` already includes cached input).
    cache_read: u64,
    cache_write: u64,
    output: u64,
    total: u64,
}

impl UsageScan {
    pub fn feed(&mut self, d: &[u8]) {
        self.buf.extend_from_slice(d);
        while let Some(i) = self.buf.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = self.buf.drain(..=i).collect();
            self.scan(&line);
        }
        if self.buf.len() > LINE_MAX {
            let line = std::mem::take(&mut self.buf);
            self.scan(&line);
            // Keep the end: a figure may straddle the cut.
            self.buf = line[line.len() - 1024..].to_vec();
        }
    }

    /// The tokens the response reported (0 when it reported none).
    pub fn finish(&mut self) -> u64 {
        let rest = std::mem::take(&mut self.buf);
        self.scan(&rest);
        if self.total > 0 {
            self.total
        } else {
            self.input + self.cache_read + self.cache_write + self.output
        }
    }

    fn scan(&mut self, line: &[u8]) {
        let s = String::from_utf8_lossy(line);
        let most = |k: &str| -> u64 {
            let pat = format!("\"{k}\":");
            let mut best = 0;
            let mut from = 0;
            while let Some(i) = s[from..].find(&pat) {
                let at = from + i + pat.len();
                let digits: String = s[at..]
                    .trim_start()
                    .chars()
                    .take_while(|c| c.is_ascii_digit())
                    .collect();
                best = best.max(digits.parse().unwrap_or(0));
                from = at;
            }
            best
        };
        self.input = self
            .input
            .max(most("input_tokens"))
            .max(most("prompt_tokens"));
        self.cache_read = self.cache_read.max(most("cache_read_input_tokens"));
        self.cache_write = self.cache_write.max(most("cache_creation_input_tokens"));
        self.output = self
            .output
            .max(most("output_tokens"))
            .max(most("completion_tokens"));
        self.total = self.total.max(most("total_tokens"));
    }
}

/// The tokens to hold for a request before it goes upstream: its maximum
/// output (or DEFAULT_MAX_OUT) plus its input estimated at a token per three
/// bytes of body.
pub fn reservation(body: &Value, len: usize) -> u64 {
    let out = ["max_tokens", "max_output_tokens", "max_completion_tokens"]
        .iter()
        .find_map(|k| body[*k].as_u64())
        .unwrap_or(DEFAULT_MAX_OUT);
    out + (len as u64).div_ceil(3)
}

/// Hop-by-hop, forwarding and credential headers are never passed on.
fn forwardable(name: &str, connection_listed: &[String]) -> bool {
    let n = name.to_ascii_lowercase();
    !(matches!(
        n.as_str(),
        "authorization"
            | "x-api-key"
            | "host"
            | "content-length"
            | "connection"
            | "keep-alive"
            | "te"
            | "trailer"
            | "transfer-encoding"
            | "upgrade"
            | "forwarded"
            | "x-real-ip"
            | "cookie"
    ) || n.starts_with("proxy-")
        || n.starts_with("x-forwarded-")
        || connection_listed.contains(&n))
}

/// Only POST to an allowed endpoint, in origin form, with a plain path
/// (`path`: the request's, the public prefix taken off).
pub fn endpoint_ok(method: &Method, uri: &hyper::Uri, path: &str) -> Result<(), String> {
    if method != Method::POST {
        return Err(format!("method {method} is not allowed"));
    }
    if uri.scheme().is_some() || uri.authority().is_some() {
        return Err("absolute-form requests are not allowed".into());
    }
    if path.contains("..") || path.contains("//") || !ENDPOINTS.contains(&path) {
        return Err(format!(
            "path {path} is not a model endpoint this proxy forwards"
        ));
    }
    Ok(())
}

/// Why a request was not admitted: its token is no longer good (a 401, as
/// an unknown one gets), the request is refused (a 403 saying why), or the
/// receipt could not be read or written (a 503; the error goes to stderr).
enum Refusal {
    Dead(String),
    Denied(String),
    Failed(String),
}

/// Under the receipt's lock: the checks, then the request counted and its
/// tokens reserved. The receipt's owner and provider when it may go.
fn admit(id: &str, model: &str, reserve: u64) -> Result<(String, String), Refusal> {
    let now = util::now();
    let mut verdict = None;
    let res = receipt::update(id, |x| {
        let mut say = |r: Refusal| {
            verdict = Some(r);
            Err(cel_sandbox::Error(String::new()))
        };
        if x.state != State::Running {
            return say(Refusal::Dead(format!("sandbox is {}", x.state.as_str())));
        }
        if now >= x.caps.token_expires_at {
            return say(Refusal::Dead("token expired".into()));
        }
        if !x.caps.models.iter().any(|m| m == model) {
            return say(Refusal::Denied(format!(
                "model {model:?} is not allowed for this sandbox"
            )));
        }
        if x.usage.requests >= x.caps.max_requests {
            return say(Refusal::Denied(format!(
                "request cap reached ({} of {})",
                x.usage.requests, x.caps.max_requests
            )));
        }
        let held = x.usage.tokens + x.usage.reserved;
        if held + reserve > x.caps.max_tokens {
            return say(Refusal::Denied(format!(
                "token cap: {held} used or held, this request reserves {reserve}, the cap is {}",
                x.caps.max_tokens
            )));
        }
        x.usage.requests += 1;
        x.usage.reserved += reserve;
        x.last_active_at = now;
        Ok(())
    });
    match res {
        Ok(x) => Ok((x.owner, x.provider)),
        Err(e) => Err(verdict.unwrap_or(Refusal::Failed(e.0))),
    }
}

/// Releases a request's reservation and books what it used.
fn settle(id: &str, owner: &str, provider: &str, reserved: u64, used: u64) {
    let _ = receipt::update(id, |x| {
        x.usage.reserved = x.usage.reserved.saturating_sub(reserved);
        x.usage.tokens += used;
        Ok(())
    });
    let mut e = ledger::Entry::new(id, owner, provider, "model", 0.0);
    e.tokens = used;
    e.requests = 1;
    let _ = ledger::append(&e);
}

/// Settles every reservation a stopped proxy left behind: booked whole, as
/// a request whose usage was never reported is, with an audit row each.
/// The sandboxes and token counts settled.
pub fn release_orphans() -> Vec<(String, u64)> {
    let mut out = Vec::new();
    for r in receipt::all().0 {
        if r.usage.reserved == 0 {
            continue;
        }
        let mut held = 0;
        let Ok(x) = receipt::update(&r.id, |x| {
            held = std::mem::take(&mut x.usage.reserved);
            x.usage.tokens += held;
            Ok(())
        }) else {
            continue;
        };
        if held == 0 {
            continue;
        }
        let mut e = ledger::Entry::new(&x.id, &x.owner, &x.provider, "model", 0.0);
        e.tokens = held;
        let _ = ledger::append(&e);
        let _ = audit(
            &json!({"ts": util::now(), "sandbox": x.id, "decision": "settled",
                              "reason": "reservation left by a proxy that stopped mid-request, booked as used",
                              "tokens": held}),
        );
        out.push((x.id, held));
    }
    out
}

async fn handle(cfg: Arc<Cfg>, peer: SocketAddr, req: Request<Incoming>) -> Response<Body> {
    let (parts, body) = req.into_parts();
    // 0. The path, the public prefix taken off, and the source the request
    // is counted against - the gate comes before any token is hashed.
    let (path, public) = unprefixed(parts.uri.path(), &cfg.prefix);
    let forwarded_for = parts
        .headers
        .get_all("x-forwarded-for")
        .iter()
        .next_back()
        .and_then(|v| v.to_str().ok());
    let src = source(peer.ip(), public, forwarded_for);
    let open = cfg
        .gate
        .lock()
        .map(|mut g| g.admit(src, util::now()))
        .unwrap_or(false);
    if !open {
        audit_unauthenticated(&cfg, src, None, "too many unauthenticated requests").await;
        return refuse(StatusCode::TOO_MANY_REQUESTS, BUSY);
    }
    // 1. Who is asking - from the headers, before any body is read.
    let token = parts
        .headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::to_string);
    let Some(token) = token else {
        return unauthorized(&cfg, src, None, "no bearer token").await;
    };
    let sha = util::sha256_hex(token.as_bytes());
    let found = blocking(move || receipt::by_token(&sha)).await.flatten();
    let Some(r) = found else {
        return unauthorized(&cfg, src, None, "unknown token").await;
    };
    let id = r.id.clone();
    if r.state != State::Running {
        let why = format!("sandbox is {}", r.state.as_str());
        return unauthorized(&cfg, src, Some(id), &why).await;
    }
    if util::now() >= r.caps.token_expires_at {
        return unauthorized(&cfg, src, Some(id), "token expired").await;
    }
    if let Ok(mut g) = cfg.gate.lock() {
        g.authenticated(src, util::now());
    }
    // 1b. This sandbox's own slot: one sandbox never holds every connection.
    let slots = match cfg.per_sandbox.lock() {
        Ok(mut m) => m
            .entry(id.clone())
            .or_insert_with(|| Arc::new(Semaphore::new(SANDBOX_CONNS)))
            .clone(),
        Err(_) => return refuse(StatusCode::INTERNAL_SERVER_ERROR, "admission failed"),
    };
    let Ok(sandbox_slot) = slots.try_acquire_owned() else {
        let why = format!("this sandbox already has {SANDBOX_CONNS} requests in flight");
        audit_limited(&cfg, id, None, why.clone()).await;
        return refuse(StatusCode::TOO_MANY_REQUESTS, &why);
    };
    // 2. Where to.
    if let Err(why) = endpoint_ok(&parts.method, &parts.uri, path) {
        audit_limited(&cfg, id, None, why.clone()).await;
        return refuse(StatusCode::NOT_FOUND, &why);
    }
    if cfg.gateway_key.is_empty() {
        // Said on stderr at start: CEL_GATEWAY_KEY is not set.
        return refuse(StatusCode::SERVICE_UNAVAILABLE, UNAVAILABLE);
    }
    // 3. The body, bounded in size and time, judged as it will be sent.
    // Read outside the parse slots (MAX_CONNS bodies at most), parsed and
    // re-encoded inside one.
    let body =
        match tokio::time::timeout(BODY_TIMEOUT, Limited::new(body, MAX_BODY).collect()).await {
            Ok(Ok(b)) => b.to_bytes(),
            Ok(Err(_)) => {
                return refuse(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "request body too large or unreadable",
                )
            }
            Err(_) => return refuse(StatusCode::REQUEST_TIMEOUT, "request body not sent in time"),
        };
    let parsed = {
        let Ok(_slot) = cfg.parse.acquire().await else {
            return refuse(StatusCode::SERVICE_UNAVAILABLE, "the proxy is stopping");
        };
        serde_json::from_slice::<Value>(&body).map(|v| {
            let out = serde_json::to_vec(&v);
            let model = v["model"].as_str().unwrap_or("").to_string();
            (out.map(|o| (reservation(&v, o.len()), o)), model)
        })
    };
    drop(body);
    let Ok((encoded, model)) = parsed else {
        audit_limited(&cfg, id, None, "body is not JSON".into()).await;
        return refuse(StatusCode::BAD_REQUEST, "request body is not JSON");
    };
    let Ok((reserve, out_body)) = encoded else {
        return refuse(StatusCode::BAD_REQUEST, "request body cannot be re-encoded");
    };
    let (i2, m2) = (id.clone(), model.clone());
    let admitted = blocking(move || admit(&i2, &m2, reserve)).await;
    let (owner, provider) = match admitted {
        Some(Ok(x)) => x,
        Some(Err(Refusal::Dead(why))) => return unauthorized(&cfg, src, Some(id), &why).await,
        Some(Err(Refusal::Denied(why))) => {
            audit_limited(&cfg, id, Some(model), why.clone()).await;
            return refuse(StatusCode::FORBIDDEN, &why);
        }
        Some(Err(Refusal::Failed(e))) => {
            eprintln!("cel sandbox-proxy: {id}: admission failed: {e}");
            return refuse(StatusCode::SERVICE_UNAVAILABLE, UNAVAILABLE);
        }
        None => return refuse(StatusCode::INTERNAL_SERVER_ERROR, "admission failed"),
    };
    let path = format!("{path}{}", forward_query(parts.uri.query()));
    // 4. THE AUDIT ROW COMES FIRST: no audit, no upstream call.
    let row = json!({"ts": util::now(), "sandbox": id, "model": model, "path": path,
                     "method": parts.method.as_str(), "reserved": reserve, "decision": "forward"});
    let wrote = blocking(move || audit(&row)).await;
    if !matches!(wrote, Some(Ok(()))) {
        eprintln!(
            "cel sandbox-proxy: {id}: the audit row could not be written ({wrote:?}) - refused"
        );
        let (i, o, p) = (id.clone(), owner.clone(), provider.clone());
        blocking(move || settle(&i, &o, &p, reserve, 0)).await;
        return refuse(StatusCode::SERVICE_UNAVAILABLE, UNAVAILABLE);
    }

    let listed: Vec<String> = parts
        .headers
        .get_all("connection")
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(','))
        .map(|s| s.trim().to_ascii_lowercase())
        .collect();
    let upstream = async {
        let stream = TcpStream::connect(&cfg.gateway_host).await?;
        let (mut tx, conn) = hyper::client::conn::http1::Builder::new()
            .max_buf_size(FRAME_MAX)
            .handshake(TokioIo::new(stream))
            .await
            .map_err(std::io::Error::other)?;
        tokio::spawn(conn);
        let mut b = Request::builder()
            .method(Method::POST)
            .uri(path.as_str())
            .header("host", cfg.gateway_host.as_str())
            .header("authorization", format!("Bearer {}", cfg.gateway_key));
        for (k, val) in &parts.headers {
            if forwardable(k.as_str(), &listed) {
                b = b.header(k, val);
            }
        }
        let req = b
            .body(Full::new(Bytes::from(out_body)))
            .map_err(std::io::Error::other)?;
        tx.send_request(req).await.map_err(std::io::Error::other)
    };
    let resp = match tokio::time::timeout(Duration::from_secs(60), upstream).await {
        Ok(Ok(r)) => r,
        failed => {
            let (i, o, p) = (id.clone(), owner.clone(), provider.clone());
            blocking(move || settle(&i, &o, &p, reserve, 0)).await;
            return match failed {
                Ok(Err(e)) => {
                    eprintln!("cel sandbox-proxy: {id}: gateway {}: {e}", cfg.gateway_host);
                    refuse(
                        StatusCode::BAD_GATEWAY,
                        "the model gateway could not be reached",
                    )
                }
                _ => refuse(
                    StatusCode::GATEWAY_TIMEOUT,
                    "the model gateway did not answer within 60s",
                ),
            };
        }
    };

    // 5. Stream the response through, reading its usage as it passes. The
    // upstream body is read to its end even when the caller has gone (or is
    // shown a fixed body instead), so a request the gateway ran is always
    // booked.
    let (rparts, mut rbody) = resp.into_parts();
    let shown = shown_status(rparts.status);
    let (tx, rx) = tokio::sync::mpsc::channel::<Result<Frame<Bytes>, hyper::Error>>(CHAN_FRAMES);
    tokio::spawn(async move {
        // The sandbox's slot is held until its response is read to the end.
        let _slot = sandbox_slot;
        let mut scan = UsageScan::default();
        let mut caller = shown.is_none();
        while let Some(f) = rbody.frame().await {
            if let Ok(fr) = &f {
                if let Some(d) = fr.data_ref() {
                    scan.feed(d);
                }
            }
            let end = f.is_err();
            if caller && tx.send(f).await.is_err() {
                caller = false;
            }
            if end {
                break;
            }
        }
        let n = scan.finish();
        // No usage reported: the whole reservation is the floor charge.
        let used = if n > 0 { n } else { reserve };
        blocking(move || settle(&id, &owner, &provider, reserve, used)).await;
    });
    match shown {
        None => Response::from_parts(rparts, BodyExt::boxed(Channel(rx))),
        Some(code) => {
            let mut r = refuse(
                code,
                &format!("the model gateway answered {}", rparts.status.as_u16()),
            );
            if let Some(v) = rparts.headers.get("retry-after") {
                r.headers_mut().insert("retry-after", v.clone());
            }
            r
        }
    }
}

/// A response body fed frame by frame from the counting task.
struct Channel(tokio::sync::mpsc::Receiver<Result<Frame<Bytes>, hyper::Error>>);

impl hyper::body::Body for Channel {
    type Data = Bytes;
    type Error = hyper::Error;
    fn poll_frame(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Result<Frame<Bytes>, hyper::Error>>> {
        self.0.poll_recv(cx)
    }
}

/// One connection, served until it closes; it holds its slot meanwhile.
/// `peer` is the TCP peer; a socket connection is given the unspecified
/// address, which is never loopback, so it never earns X-Forwarded-For trust.
async fn serve<S>(cfg: Arc<Cfg>, permit: tokio::sync::OwnedSemaphorePermit, peer: SocketAddr, s: S)
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let _permit = permit;
    let svc = hyper::service::service_fn(move |req| {
        let cfg = cfg.clone();
        async move { Ok::<_, std::convert::Infallible>(handle(cfg, peer, req).await) }
    });
    let _ = hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(HEADER_TIMEOUT)
        .serve_connection(TokioIo::new(s), svc)
        .await;
}

/// The unix socket sandboxes reach the proxy by: its folder made 0755 and
/// the socket 0666 (the sandbox's user is not this one; the token is what
/// admits a request), a stale socket from a stopped proxy replaced.
fn bind_socket(path: &std::path::Path) -> std::io::Result<UnixListener> {
    use std::os::unix::fs::{FileTypeExt, PermissionsExt};
    if let Some(d) = path.parent() {
        std::fs::create_dir_all(d)?;
        std::fs::set_permissions(d, std::fs::Permissions::from_mode(0o755))?;
    }
    if std::fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_socket()) {
        std::fs::remove_file(path)?;
    }
    let l = UnixListener::bind(path)?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o666))?;
    Ok(l)
}

fn loopback_only(addr: &str) -> Result<SocketAddr, String> {
    let a: SocketAddr = addr
        .parse()
        .map_err(|_| format!("not an address: {addr}"))?;
    if !a.ip().is_loopback() {
        return Err(format!(
            "refusing to listen on {a}: the proxy listens on 127.0.0.1 only"
        ));
    }
    Ok(a)
}

pub fn main(args: &[String]) -> i32 {
    if !args.is_empty() {
        eprintln!("usage: cel sandbox-proxy");
        return 2;
    }
    let addr = match loopback_only(&expose::proxy_addr()) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("cel sandbox-proxy: {e}");
            return 2;
        }
    };
    // Read once: which requests came by the funnel is judged by it.
    let prefix = match boxconfig::proxy_public_prefix() {
        Ok(p) => p,
        Err(e) => {
            eprintln!("cel sandbox-proxy: {e} - not starting");
            return 2;
        }
    };
    // Without a key the proxy still runs (a unit that exits would restart in a
    // loop) and refuses every request until `cel update` writes one.
    let key = std::env::var("CEL_GATEWAY_KEY").unwrap_or_default();
    if key.is_empty() {
        eprintln!("cel sandbox-proxy: CEL_GATEWAY_KEY is not set (the unit's EnvironmentFile holds it) - refusing every request");
    }
    let gw =
        std::env::var("CEL_SANDBOX_GATEWAY").unwrap_or_else(|_| "http://127.0.0.1:8317".into());
    let Some(host) = gw
        .strip_prefix("http://")
        .map(|h| h.trim_end_matches('/').to_string())
    else {
        eprintln!("cel sandbox-proxy: CEL_SANDBOX_GATEWAY must be http://host:port");
        return 2;
    };
    let cfg = Arc::new(Cfg {
        gateway_host: host,
        gateway_key: key,
        prefix,
        parse: Semaphore::new(PARSE_SLOTS),
        unauth: Mutex::new(Window::default()),
        gate: Mutex::new(Gate::default()),
        per_sandbox: Mutex::new(HashMap::new()),
        sandbox_audit: Mutex::new(HashMap::new()),
    });
    // Before listening: no request of this process is in flight, so any
    // reservation still held was left by one that stopped mid-request.
    for (id, n) in release_orphans() {
        eprintln!("cel sandbox-proxy: {id}: {n} tokens were still reserved by a proxy that stopped - booked as used");
    }
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("cel sandbox-proxy: {e}");
            return 1;
        }
    };
    rt.block_on(async move {
        let l = match TcpListener::bind(addr).await {
            Ok(l) => l,
            Err(e) => {
                eprintln!("cel sandbox-proxy: cannot listen on {addr}: {e}");
                return 1;
            }
        };
        let sock_path = std::env::var_os("CEL_SANDBOX_PROXY_SOCKET")
            .filter(|v| !v.is_empty())
            .map(std::path::PathBuf::from)
            .unwrap_or_else(paths::proxy_socket);
        let ul = match bind_socket(&sock_path) {
            Ok(l) => l,
            Err(e) => {
                eprintln!("cel sandbox-proxy: cannot listen on {}: {e}", sock_path.display());
                return 1;
            }
        };
        eprintln!(
            "cel sandbox-proxy: listening on {} and {} (public prefix {})",
            l.local_addr().map(|a| a.to_string()).unwrap_or_default(),
            sock_path.display(),
            cfg.prefix
        );
        notify::sd_notify("READY=1");
        let slots = Arc::new(Semaphore::new(MAX_CONNS));
        let (s2, c2) = (slots.clone(), cfg.clone());
        let accept = tokio::spawn(async move {
            loop {
                let Ok(permit) = slots.clone().acquire_owned().await else { return };
                let Ok((s, peer)) = l.accept().await else { continue };
                tokio::spawn(serve(cfg.clone(), permit, peer, s));
            }
        });
        let accept_unix = tokio::spawn(async move {
            loop {
                let Ok(permit) = s2.clone().acquire_owned().await else { return };
                let Ok((s, _)) = ul.accept().await else { continue };
                tokio::spawn(serve(c2.clone(), permit, SocketAddr::from(([0, 0, 0, 0], 0)), s));
            }
        });
        // The watchdog is fed only while both accept loops live; if one
        // ends, so does the process, and systemd restarts the unit.
        let mut t = tokio::time::interval(Duration::from_secs(15));
        loop {
            t.tick().await;
            if accept.is_finished() || accept_unix.is_finished() {
                eprintln!("cel sandbox-proxy: an accept loop ended - exiting so systemd restarts the unit");
                return 1;
            }
            notify::beat(UNIT);
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scan(chunks: &[&str]) -> u64 {
        let mut s = UsageScan::default();
        for c in chunks {
            s.feed(c.as_bytes());
        }
        s.finish()
    }

    #[test]
    fn counts_tokens_from_openai_anthropic_and_sse_streams() {
        assert_eq!(
            scan(&[r#"{"usage":{"prompt_tokens":3,"completion_tokens":4,"total_tokens":7}}"#]),
            7
        );
        assert_eq!(
            scan(&[
                "data: {\"usage\":{\"input_tokens\":10,",
                "\"output_tokens\":5}}\n"
            ]),
            15
        );
        assert_eq!(scan(&["no usage"]), 0);
        // Anthropic: input in the first event, the running output count later;
        // the input survives however much streams in between, and the cache
        // reads and writes (which its input_tokens leaves out) count too.
        let filler = format!("data: {{\"delta\":\"{}\"}}\n", "x".repeat(100_000));
        let start = "event: message_start\ndata: {\"message\":{\"usage\":{\"input_tokens\":1200,\"cache_creation_input_tokens\":500,\"cache_read_input_tokens\":99999,\"output_tokens\":1}}}\n";
        let end = "event: message_delta\ndata: {\"usage\":{\"output_tokens\":300}}\n";
        assert_eq!(
            scan(&[start, &filler, &filler, end]),
            1200 + 500 + 99_999 + 300
        );
        // OpenAI's prompt_tokens already holds its cached tokens: not added twice.
        assert_eq!(
            scan(&[
                r#"{"usage":{"prompt_tokens":10,"prompt_tokens_details":{"cached_tokens":8},"completion_tokens":2}}"#
            ]),
            12
        );
    }

    #[test]
    fn passes_on_only_known_query_parameters() {
        assert_eq!(forward_query(Some("beta=true")), "?beta=true");
        assert_eq!(
            forward_query(Some("beta=true&key=sk-x&api-version=2024-10")),
            "?beta=true&api-version=2024-10"
        );
        assert_eq!(forward_query(Some("x=1")), "");
        assert_eq!(forward_query(Some("beta=a%26b")), "");
        assert_eq!(forward_query(None), "");
    }

    #[test]
    fn unauthenticated_rows_are_capped_per_minute_and_the_rest_counted() {
        let mut w = Window::default();
        let t = 6_000;
        for _ in 0..UNAUTH_PER_MIN {
            assert_eq!(w.admit(t), (true, 0));
        }
        assert_eq!(w.admit(t + 1), (false, 0));
        assert_eq!(w.admit(t + 2), (false, 0));
        // the next minute's first row says how many were not written
        assert_eq!(w.admit(t + 60), (true, 2));
        assert_eq!(w.admit(t + 61), (true, 0));
    }

    #[test]
    fn every_connection_holding_a_full_body_fits_the_units_memory() {
        assert!(fits_memory_max());
        let unit = include_str!("../../../../systemd/cel-sandbox-proxy.service");
        assert!(
            unit.contains("MemoryMax=256M"),
            "MEMORY_MAX must follow the unit"
        );
    }

    #[test]
    fn reserves_max_output_plus_estimated_input() {
        assert_eq!(reservation(&json!({"max_tokens": 60}), 30), 70);
        assert_eq!(reservation(&json!({}), 3), DEFAULT_MAX_OUT + 1);
    }

    #[test]
    fn forwards_only_model_endpoints() {
        let ok = |m: Method, u: &str| {
            let u: hyper::Uri = u.parse().unwrap();
            endpoint_ok(&m, &u, u.path()).is_ok()
        };
        assert!(ok(Method::POST, "/v1/messages?beta=true"));
        assert!(ok(Method::POST, "/v1/chat/completions"));
        assert!(!ok(Method::GET, "/v1/models"));
        assert!(!ok(Method::POST, "/v0/management/config"));
        assert!(!ok(Method::POST, "/v1/../v0/management"));
        assert!(!ok(Method::POST, "//v1/messages"));
        assert!(!ok(Method::POST, "http://evil/v1/messages"));
    }

    #[test]
    fn strips_credentials_hop_by_hop_and_forwarding_headers() {
        let listed = vec!["x-secret".to_string()];
        for h in [
            "Authorization",
            "x-api-key",
            "Transfer-Encoding",
            "Upgrade",
            "Proxy-Authorization",
            "X-Forwarded-For",
            "x-secret",
            "TE",
        ] {
            assert!(!forwardable(h, &listed), "{h}");
        }
        for h in [
            "content-type",
            "anthropic-version",
            "anthropic-beta",
            "accept",
        ] {
            assert!(forwardable(h, &listed), "{h}");
        }
    }

    #[test]
    fn listens_on_loopback_only() {
        assert!(loopback_only("127.0.0.1:0").is_ok());
        assert!(loopback_only("0.0.0.0:8318").is_err());
        assert!(loopback_only("192.168.1.2:8318").is_err());
    }

    #[test]
    fn takes_off_the_public_prefix_only_before_a_slash() {
        let p = "/cel-proxy";
        assert_eq!(
            unprefixed("/cel-proxy/v1/messages", p),
            ("/v1/messages", true)
        );
        assert_eq!(unprefixed("/cel-proxy/", p), ("/", true));
        assert_eq!(unprefixed("/cel-proxy", p), ("/cel-proxy", false));
        assert_eq!(
            unprefixed("/cel-proxyX/v1/messages", p),
            ("/cel-proxyX/v1/messages", false)
        );
        assert_eq!(unprefixed("/v1/messages", p), ("/v1/messages", false));
        assert!(!unprefixed("/x/cel-proxy/v1/messages", p).1);
        // Taken off once: what is left is judged as any path is.
        let u: hyper::Uri = "/cel-proxy/v1/messages".parse().unwrap();
        let (rest, _) = unprefixed("/cel-proxy/cel-proxy/v1/messages", p);
        assert!(endpoint_ok(&Method::POST, &u, rest).is_err());
        let (rest, _) = unprefixed("/cel-proxy//v1/messages", p);
        assert!(endpoint_ok(&Method::POST, &u, rest).is_err());
        let (rest, _) = unprefixed("/cel-proxy/v1/messages", p);
        assert!(endpoint_ok(&Method::POST, &u, rest).is_ok());
    }

    #[test]
    fn trusts_forwarded_for_only_from_loopback_on_the_public_prefix() {
        let lo: IpAddr = "127.0.0.1".parse().unwrap();
        let ip = |s: &str| s.parse::<IpAddr>().unwrap();
        assert_eq!(source(lo, true, Some("203.0.113.7")), ip("203.0.113.7"));
        // off the public prefix, or from another peer: the peer
        assert_eq!(source(lo, false, Some("203.0.113.7")), lo);
        assert_eq!(
            source(ip("192.0.2.1"), true, Some("203.0.113.7")),
            ip("192.0.2.1")
        );
        // none, or not an address: the peer
        assert_eq!(source(lo, true, None), lo);
        assert_eq!(source(lo, true, Some("not an ip")), lo);
        // the nearest proxy's entry is the last
        assert_eq!(
            source(lo, true, Some("198.51.100.1, 203.0.113.9")),
            ip("203.0.113.9")
        );
        // IPv6 by its /64; a mapped IPv4 as itself
        assert_eq!(
            source(lo, true, Some("2001:db8:1:2:aaaa::1")),
            ip("2001:db8:1:2::")
        );
        assert_eq!(
            source(lo, true, Some("2001:db8:1:2:bbbb::9")),
            source(lo, true, Some("2001:db8:1:2:aaaa::1"))
        );
        assert_eq!(
            source(lo, true, Some("::ffff:203.0.113.7")),
            ip("203.0.113.7")
        );
    }

    #[test]
    fn the_gate_limits_each_source_and_all_of_them_and_stays_bounded() {
        let ip = |n: u32| IpAddr::from(std::net::Ipv4Addr::from(0x0a00_0000 + n));
        let t = 60 * 1000;
        let mut g = Gate::default();
        // one source: SOURCE_FAILS_PER_MIN failures, then shut out; others not
        for _ in 0..SOURCE_FAILS_PER_MIN {
            assert!(g.admit(ip(1), t));
            g.failed(ip(1), t);
        }
        assert!(!g.admit(ip(1), t + 5));
        assert!(g.admit(ip(2), t + 5));
        // the next minute it may try again
        assert!(g.admit(ip(1), t + 60));

        // all sources: past ALL_FAILS_PER_MIN only one that authenticated lately
        let mut g = Gate::default();
        g.authenticated(ip(9999), t);
        for n in 0..ALL_FAILS_PER_MIN {
            assert!(g.admit(ip(n), t));
            g.failed(ip(n), t);
        }
        assert!(!g.admit(ip(100_000), t));
        assert!(g.admit(ip(9999), t));
        // it stays exempt AUTHED_KEEP_MIN minutes, no longer
        let later = t + 60 * (AUTHED_KEEP_MIN - 1);
        for n in 0..ALL_FAILS_PER_MIN {
            g.failed(ip(n), later);
        }
        assert!(g.admit(ip(9999), later));
        let gone = t + 60 * AUTHED_KEEP_MIN;
        for n in 0..ALL_FAILS_PER_MIN {
            g.failed(ip(n), gone);
        }
        assert!(!g.admit(ip(9999), gone));

        // bounded: neither table grows past SOURCES_MAX, and a source the
        // full table cannot count is refused
        let mut g = Gate::default();
        for n in 0..(SOURCES_MAX as u32 + 100) {
            g.failed(ip(n), t);
            g.authenticated(ip(n), t);
        }
        assert_eq!(g.fails.len(), SOURCES_MAX);
        assert_eq!(g.authed.len(), SOURCES_MAX);
        assert!(!g.admit(ip(SOURCES_MAX as u32 + 50), t));
    }

    #[test]
    fn gateway_errors_reach_the_caller_as_a_status_only() {
        assert_eq!(shown_status(StatusCode::OK), None);
        assert_eq!(shown_status(StatusCode::BAD_REQUEST), None);
        assert_eq!(
            shown_status(StatusCode::UNAUTHORIZED),
            Some(StatusCode::BAD_GATEWAY)
        );
        assert_eq!(
            shown_status(StatusCode::FORBIDDEN),
            Some(StatusCode::BAD_GATEWAY)
        );
        assert_eq!(
            shown_status(StatusCode::TOO_MANY_REQUESTS),
            Some(StatusCode::TOO_MANY_REQUESTS)
        );
        assert_eq!(
            shown_status(StatusCode::INTERNAL_SERVER_ERROR),
            Some(StatusCode::INTERNAL_SERVER_ERROR)
        );
    }
}
