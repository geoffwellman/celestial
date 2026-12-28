//! `cel gateway-door`: the pool fence in front of the model gateway
//! (docs/gateway.md "The door"; design CEL-b89-gateway-pools section 3).
//!
//! * Listens on 127.0.0.1 only (`--port`). Once pools are applied, every client
//!   of the gateway reaches it through here with its door token as the bearer -
//!   one per workspace, in `<state>/door/tokens/` (0600). The gateway key never
//!   reaches a client: this process reads it from the gateway's own key file
//!   (`<state>/api-key`) for each request, so a rotation needs no restart.
//! * The door token is looked up in `<state>/door/policy.json`, which cel
//!   writes (the caller's workspace and the pool its agents bill). An unknown
//!   bearer, the gateway key included, gets 401.
//! * A model request is judged before the gateway sees it (`policy::judge`): a
//!   caller of one pool naming another is refused 403, a bare claude id 400
//!   pool_required, a body naming two models or no JSON object 400. Other
//!   requests pass through unchanged. Only POST to a model endpoint and GET
//!   /v1/models are forwarded.
//! * A pooled request the gateway answers 429 gets its text made to name the
//!   pool (`shape::pool_429_body`). Nothing is retried and nothing overflows.
//! * Responses stream through frame by frame; only a pooled 429 is read whole.
//! * A body the gateway takes no bytes of for WRITE_STALL is cut: the request is
//!   answered 504 naming the door, and its slot is freed. A request that waits
//!   SLOT_WAIT for a body slot is answered 503, the door busy.

pub mod policy;
pub mod shape;

use bytes::{Bytes, BytesMut};
use cel_proxy::{endpoint_ok, forward_query, loopback_only, send_upstream_over};
use http_body_util::combinators::BoxBody;
use http_body_util::{BodyExt, Full, Limited};
use hyper::body::Incoming;
use hyper::header::{HeaderValue, CONTENT_TYPE};
use hyper::http::request::Parts;
use hyper::{HeaderMap, Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use policy::{judge, Policy, Verdict};
use std::convert::Infallible;
use std::future::Future;
use std::io::{self, IoSlice};
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio::time::Sleep;

/// The gateway the door forwards to when `--gateway` is not given (CLIProxyAPI's default).
pub const DEFAULT_GATEWAY: &str = "http://127.0.0.1:8317";
/// The policy, relative to the gateway state dir.
pub const POLICY_FILE: &str = "door/policy.json";
/// The gateway's own api-key file, relative to the gateway state dir.
pub const KEY_FILE: &str = "api-key";

/// Connections held at once, idle keep-alive ones included: a pane and each of its
/// subagents keep one open. A connection holds no body memory (see BUFFER_SLOTS).
const MAX_CONNS: usize = 512;
/// Request bodies held at once. A body's slot is taken before it is read and
/// released when the gateway has taken its bytes (see `Held`), so this, not
/// MAX_CONNS, bounds the memory of request bodies.
const BUFFER_SLOTS: usize = 8;
/// The largest request body: Anthropic's request limit, so every request a caller
/// can make is judged and forwarded.
const MAX_BODY: usize = 32 << 20;
/// The memory the door may hold in request bodies. A chunked body (no
/// Content-Length) grows as it is read and may hold twice its length for a moment;
/// the bound counts that.
const BODY_CEILING: usize = 512 << 20;
/// THE MEMORY BOUND for request bodies: BUFFER_SLOTS bodies, each at most twice
/// MAX_BODY, within BODY_CEILING.
pub const fn fits_memory_ceiling() -> bool {
    BUFFER_SLOTS * 2 * MAX_BODY <= BODY_CEILING
}
const _: () = assert!(fits_memory_ceiling());
/// The largest 429 body read whole, to be rewritten.
const PAGE_MAX: usize = 64 << 10;
/// The longest a request head may take. hyper also runs it while an idle
/// keep-alive connection waits for its next request head, so a dead one is closed.
const HEADER_TIMEOUT: Duration = Duration::from_secs(10);
const BODY_TIMEOUT: Duration = Duration::from_secs(30);
/// The most the door waits for the gateway's first header. An upper bound far
/// beyond any generation (a non-streaming reply can take minutes). The gateway's
/// own request timeout is not in the box's config, so this is not derived from it;
/// a gateway that never answers still frees its connection after this.
const UPSTREAM_BACKSTOP: Duration = Duration::from_secs(30 * 60);
/// The longest an upstream write may take no bytes of the gateway before it is
/// cut: the body it writes is dropped, its slot freed, and the request answered
/// 504 naming the door. A gateway that is reading takes a body in milliseconds
/// on this box, so a full minute with none means it is not reading. It bounds no
/// progress, not the whole write: a large body the gateway is slowly taking is
/// never cut while it moves.
const WRITE_STALL: Duration = Duration::from_secs(60);
/// The longest a request waits for a body slot before it is answered 503 "the
/// model door is busy". Slots free as bodies are taken or cut (WRITE_STALL), so a
/// wait this long means every slot is held: the caller hears it at once rather
/// than queued behind them. Half of WRITE_STALL.
const SLOT_WAIT: Duration = Duration::from_secs(30);
/// The message when the door cannot serve (details on stderr).
const UNAVAILABLE: &str = "the model door is unavailable";
/// The message when every request-body slot is held for SLOT_WAIT.
const BUSY: &str = "the model door is busy: every request-body slot is in use - try again shortly";
/// Response headers the door does not pass on from the gateway.
const HOP_BY_HOP: &[&str] = &[
    "connection",
    "keep-alive",
    "transfer-encoding",
    "upgrade",
    "trailer",
    "te",
    "proxy-connection",
];

/// Where the door keeps what it reads, the gateway it forwards to, and the slots
/// its request bodies are held under.
pub struct Cfg {
    /// The gateway state dir: the key file, and `door/policy.json`.
    pub state: PathBuf,
    /// The gateway's host:port.
    pub gateway_host: String,
    /// Request-body slots (BUFFER_SLOTS).
    pub buffers: Arc<Semaphore>,
    /// How long an upstream write may take no bytes of the gateway (WRITE_STALL).
    pub write_stall: Duration,
    /// How long a request waits for a body slot (SLOT_WAIT).
    pub slot_wait: Duration,
}

impl Cfg {
    pub fn new(state: PathBuf, gateway_host: String) -> Cfg {
        Cfg {
            state,
            gateway_host,
            buffers: Arc::new(Semaphore::new(BUFFER_SLOTS)),
            write_stall: WRITE_STALL,
            slot_wait: SLOT_WAIT,
        }
    }
}

type Body = BoxBody<Bytes, hyper::Error>;

fn full(b: impl Into<Bytes>) -> Body {
    Full::new(b.into()).map_err(|never| match never {}).boxed()
}

fn refuse(code: StatusCode, body: String) -> Response<Body> {
    let mut r = Response::new(full(body));
    *r.status_mut() = code;
    r.headers_mut()
        .insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    r
}

/// A response after which the connection closes, saying so: used when the
/// request body was not read, so the connection cannot serve another.
fn closing(mut r: Response<Body>) -> Response<Body> {
    r.headers_mut()
        .insert("connection", HeaderValue::from_static("close"));
    r
}

fn unauthorized(path: &str) -> Response<Body> {
    closing(refuse(
        StatusCode::UNAUTHORIZED,
        shape::error_body(path, "authentication_error", "unauthorized", "unauthorized"),
    ))
}

/// The caller's token: `Authorization: Bearer`, which omp and Claude Code send, else
/// `x-api-key`, which pi's Anthropic client sends. None when there is none, or when
/// two of them (either header, sent twice or both) name different tokens: the door
/// never chooses between two callers.
fn door_token(headers: &HeaderMap) -> Option<String> {
    let bearers = headers
        .get_all("authorization")
        .iter()
        .map(|v| v.to_str().ok()?.strip_prefix("Bearer "));
    let keys = headers.get_all("x-api-key").iter().map(|v| v.to_str().ok());
    let mut tokens = bearers.chain(keys);
    let first = tokens.next()??;
    tokens.all(|t| t == Some(first)).then(|| first.to_string())
}

/// Runs blocking file work off the async workers.
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(f).await.ok()
}

/// The policy as it is on disk now, read at each request.
async fn load_policy(cfg: &Cfg) -> Result<Policy, String> {
    let path = cfg.state.join(POLICY_FILE);
    let text = blocking(move || std::fs::read_to_string(path))
        .await
        .ok_or("the policy read did not finish")?
        .map_err(|e| format!("cannot read the policy: {e}"))?;
    Policy::parse(&text)
}

/// The gateway key, read at each forward so a rotation is picked up at once.
async fn gateway_key(cfg: &Cfg) -> Option<String> {
    let path = cfg.state.join(KEY_FILE);
    blocking(move || std::fs::read_to_string(path))
        .await?
        .ok()
        .map(|k| k.trim().to_string())
        .filter(|k| !k.is_empty())
}

/// A judged request body, held under the buffering slot it was read under. The
/// slot is released when the last of its bytes is dropped, which is once the
/// gateway has taken the body, not before.
struct Held {
    body: Bytes,
    _slot: OwnedSemaphorePermit,
}

impl AsRef<[u8]> for Held {
    fn as_ref(&self) -> &[u8] {
        &self.body
    }
}

/// Why a request body was not read whole.
enum BodyFail {
    TooLarge,
    Broken,
}

/// The body read whole, at most `max` bytes. A body that declares its length is
/// read into a buffer of that size, so it is held once; a chunked one grows.
async fn read_body(mut body: Incoming, max: usize) -> Result<Bytes, BodyFail> {
    let hint = hyper::body::Body::size_hint(&body).lower().min(max as u64) as usize;
    let mut buf = BytesMut::with_capacity(hint);
    while let Some(frame) = body.frame().await {
        let Ok(data) = frame.map_err(|_| BodyFail::Broken)?.into_data() else {
            continue; // trailers are not part of the body
        };
        if buf.len() + data.len() > max {
            return Err(BodyFail::TooLarge);
        }
        buf.extend_from_slice(&data);
    }
    Ok(buf.freeze())
}

async fn handle(cfg: Arc<Cfg>, req: Request<Incoming>) -> Response<Body> {
    let (parts, body) = req.into_parts();
    let path = parts.uri.path().to_string();
    if parts.method == Method::GET && path == "/healthz" {
        return Response::new(full("ok\n"));
    }
    let Some(token) = door_token(&parts.headers) else {
        return unauthorized(&path);
    };
    let policy = match load_policy(&cfg).await {
        Ok(p) => p,
        Err(why) => {
            eprintln!("cel gateway-door: {why} - refusing every request");
            return closing(refuse(
                StatusCode::SERVICE_UNAVAILABLE,
                shape::error_body(&path, "api_error", "unavailable", UNAVAILABLE),
            ));
        }
    };
    let Some(caller) = policy.caller_for(&token).cloned() else {
        return unauthorized(&path);
    };
    if let Err(why) = route_ok(&parts.method, &parts.uri, &path) {
        return closing(refuse(
            StatusCode::NOT_FOUND,
            shape::error_body(&path, "not_found_error", "not_found", &why),
        ));
    }
    if parts.method == Method::GET {
        return forward(&cfg, &parts, Method::GET, Bytes::new(), None).await;
    }
    if hyper::body::Body::size_hint(&body).lower() > MAX_BODY as u64 {
        return closing(refuse(
            StatusCode::PAYLOAD_TOO_LARGE,
            shape::error_body(
                &path,
                "invalid_request_error",
                "too_large",
                "request body too large",
            ),
        ));
    }
    // A slot is taken before the body is read and held until the gateway has taken
    // it (Held), so BUFFER_SLOTS bodies is the most body memory the door holds at
    // once. A request that waits SLOT_WAIT for one is refused busy, not queued.
    let slot = match tokio::time::timeout(cfg.slot_wait, cfg.buffers.clone().acquire_owned()).await
    {
        Ok(Ok(slot)) => slot,
        Ok(Err(_)) => {
            return closing(refuse(
                StatusCode::SERVICE_UNAVAILABLE,
                shape::error_body(&path, "api_error", "unavailable", UNAVAILABLE),
            ));
        }
        Err(_) => {
            return closing(refuse(
                StatusCode::SERVICE_UNAVAILABLE,
                shape::error_body(&path, "api_error", "unavailable", BUSY),
            ));
        }
    };
    let bytes = match tokio::time::timeout(BODY_TIMEOUT, read_body(body, MAX_BODY)).await {
        Ok(Ok(b)) => b,
        Ok(Err(BodyFail::TooLarge | BodyFail::Broken)) => {
            return closing(refuse(
                StatusCode::PAYLOAD_TOO_LARGE,
                shape::error_body(
                    &path,
                    "invalid_request_error",
                    "too_large",
                    "request body too large or unreadable",
                ),
            ))
        }
        Err(_) => {
            return closing(refuse(
                StatusCode::REQUEST_TIMEOUT,
                shape::error_body(
                    &path,
                    "invalid_request_error",
                    "timeout",
                    "request body not sent in time",
                ),
            ))
        }
    };
    match judge(&policy, &caller, &bytes) {
        Verdict::Refuse(r) => {
            eprintln!(
                "cel gateway-door: refused {}: {}",
                caller.workspace, r.message
            );
            refuse(
                r.status,
                shape::error_body(&path, r.kind, r.code, &r.message),
            )
        }
        Verdict::Forward { pool } => {
            let held = Bytes::from_owner(Held {
                body: bytes,
                _slot: slot,
            });
            forward(&cfg, &parts, Method::POST, held, pool).await
        }
    }
}

/// Only the model endpoints, POST, and the model list, GET. Everything else -
/// the gateway's management API included - is not the door's to pass.
fn route_ok(method: &Method, uri: &hyper::Uri, path: &str) -> Result<(), String> {
    if *method == Method::GET && path == "/v1/models" {
        return Ok(());
    }
    endpoint_ok(method, uri, path)
}

/// Sends the request on to the gateway with the gateway key and streams the
/// answer back. A pooled request's full-pool 429 is read whole and named.
async fn forward(
    cfg: &Cfg,
    parts: &Parts,
    method: Method,
    body: Bytes,
    pool: Option<String>,
) -> Response<Body> {
    let path = parts.uri.path().to_string();
    let Some(key) = gateway_key(cfg).await else {
        return closing(refuse(
            StatusCode::SERVICE_UNAVAILABLE,
            shape::error_body(
                &path,
                "api_error",
                "unavailable",
                "the gateway key is not readable",
            ),
        ));
    };
    let upstream_path = format!("{path}{}", forward_query(parts.uri.query()));
    // The request's body is written under the write stall: a gateway that takes
    // none of it for that long is cut (WriteWatch), and `cut` records that it was.
    let cut = Arc::new(AtomicBool::new(false));
    let sent = send_watched(
        cfg,
        cut.clone(),
        method,
        &key,
        &upstream_path,
        &parts.headers,
        body,
    );
    let resp = match tokio::time::timeout(UPSTREAM_BACKSTOP, sent).await {
        Ok(Ok(r)) => r,
        Ok(Err(e)) => {
            eprintln!("cel gateway-door: gateway {}: {e}", cfg.gateway_host);
            if cut.load(Ordering::Relaxed) {
                return refuse(
                    StatusCode::GATEWAY_TIMEOUT,
                    shape::error_body(
                        &path,
                        "api_error",
                        "timeout",
                        &format!(
                            "the model door could not send the request to the gateway: it took no bytes of it for {}s",
                            cfg.write_stall.as_secs()
                        ),
                    ),
                );
            }
            return refuse(
                StatusCode::BAD_GATEWAY,
                shape::error_body(
                    &path,
                    "api_error",
                    "bad_gateway",
                    "the model gateway could not be reached",
                ),
            );
        }
        Err(_) => {
            return refuse(
                StatusCode::GATEWAY_TIMEOUT,
                shape::error_body(
                    &path,
                    "api_error",
                    "timeout",
                    "the model gateway did not answer within 60s",
                ),
            )
        }
    };
    let (mut rparts, rbody) = resp.into_parts();
    for h in HOP_BY_HOP {
        rparts.headers.remove(*h);
    }
    match pool {
        Some(pool) if rparts.status == StatusCode::TOO_MANY_REQUESTS => {
            let page = Limited::new(rbody, PAGE_MAX)
                .collect()
                .await
                .ok()
                .map(|c| c.to_bytes())
                .unwrap_or_default();
            let mut r = refuse(
                StatusCode::TOO_MANY_REQUESTS,
                shape::pool_429_body(&path, &pool, &page),
            );
            if let Some(v) = rparts.headers.get("retry-after") {
                r.headers_mut().insert("retry-after", v.clone());
            }
            r
        }
        _ => Response::from_parts(rparts, rbody.boxed()),
    }
}

/// The upstream connection a request goes out on. Its body is written by the
/// connection's own task, so only this stream can see that the gateway takes none
/// of it: a write that takes no byte for `limit` fails with TimedOut. That ends
/// the connection and drops the body it was writing, which frees the body's slot,
/// and sets `cut` so the request is answered 504 naming the door.
struct WriteWatch {
    inner: TcpStream,
    limit: Duration,
    /// Armed by the first write the gateway does not take, disarmed by the next.
    stalled: Option<Pin<Box<Sleep>>>,
    cut: Arc<AtomicBool>,
}

impl WriteWatch {
    /// Judges one write: a write that takes nothing arms the stall, and any other
    /// outcome (bytes taken, or an error) disarms it.
    fn judge(
        &mut self,
        cx: &mut Context<'_>,
        r: Poll<io::Result<usize>>,
    ) -> Poll<io::Result<usize>> {
        match r {
            Poll::Pending => {
                let limit = self.limit;
                let stall = self
                    .stalled
                    .get_or_insert_with(|| Box::pin(tokio::time::sleep(limit)));
                if stall.as_mut().poll(cx).is_pending() {
                    return Poll::Pending;
                }
                self.cut.store(true, Ordering::Relaxed);
                Poll::Ready(Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    format!("the gateway took no bytes for {}s", limit.as_secs()),
                )))
            }
            done => {
                self.stalled = None;
                done
            }
        }
    }
}

impl AsyncRead for WriteWatch {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for WriteWatch {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        let r = Pin::new(&mut this.inner).poll_write(cx, buf);
        this.judge(cx, r)
    }

    fn poll_write_vectored(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bufs: &[IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        let r = Pin::new(&mut this.inner).poll_write_vectored(cx, bufs);
        this.judge(cx, r)
    }

    fn is_write_vectored(&self) -> bool {
        self.inner.is_write_vectored()
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_shutdown(cx)
    }
}

/// `send_upstream` on a connection whose writes are watched: a gateway that takes
/// no body bytes for the write stall is cut (see WriteWatch).
async fn send_watched(
    cfg: &Cfg,
    cut: Arc<AtomicBool>,
    method: Method,
    key: &str,
    upstream_path: &str,
    headers: &HeaderMap,
    body: Bytes,
) -> io::Result<Response<Incoming>> {
    let inner = TcpStream::connect(cfg.gateway_host.as_str()).await?;
    let stream = WriteWatch {
        inner,
        limit: cfg.write_stall,
        stalled: None,
        cut,
    };
    send_upstream_over(
        stream,
        method,
        &cfg.gateway_host,
        key,
        upstream_path,
        headers,
        body,
    )
    .await
}

/// One connection, served until it closes; it holds its slot meanwhile.
async fn serve<S>(cfg: Arc<Cfg>, permit: OwnedSemaphorePermit, s: S)
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let _permit = permit;
    let svc = hyper::service::service_fn(move |req| {
        let cfg = cfg.clone();
        async move { Ok::<_, Infallible>(handle(cfg, req).await) }
    });
    let _ = hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(HEADER_TIMEOUT)
        .serve_connection(TokioIo::new(s), svc)
        .await;
}

/// Accepts connections on `listener` until it fails.
pub async fn run(cfg: Arc<Cfg>, listener: TcpListener) {
    let slots = Arc::new(Semaphore::new(MAX_CONNS));
    loop {
        let Ok(permit) = slots.clone().acquire_owned().await else {
            return;
        };
        let Ok((s, _)) = listener.accept().await else {
            continue;
        };
        tokio::spawn(serve(cfg.clone(), permit, s));
    }
}

fn usage() -> i32 {
    eprintln!("usage: cel gateway-door --state <gateway state dir> --port <port> [--gateway http://host:port]");
    2
}

/// `cel gateway-door`. `--probe` answers with the usage line alone, so a
/// runtime from before the door is told apart from one that has it.
pub fn main(args: &[String]) -> i32 {
    if args.len() == 1 && args[0] == "--probe" {
        eprintln!("usage: cel gateway-door");
        return 2;
    }
    let (mut state, mut port, mut gateway) = (None, None, DEFAULT_GATEWAY.to_string());
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let Some(v) = it.next() else { return usage() };
        match a.as_str() {
            "--state" => state = Some(PathBuf::from(v)),
            "--port" => match v.parse::<u16>() {
                Ok(p) => port = Some(p),
                Err(_) => return usage(),
            },
            "--gateway" => gateway = v.clone(),
            _ => return usage(),
        }
    }
    let (Some(state), Some(port)) = (state, port) else {
        return usage();
    };
    let Some(host) = gateway
        .strip_prefix("http://")
        .map(|h| h.trim_end_matches('/').to_string())
    else {
        eprintln!("cel gateway-door: --gateway must be http://host:port");
        return 2;
    };
    let addr = match loopback_only(&format!("127.0.0.1:{port}")) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("cel gateway-door: {e}");
            return 2;
        }
    };
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("cel gateway-door: {e}");
            return 1;
        }
    };
    let cfg = Arc::new(Cfg::new(state, host));
    rt.block_on(async move {
        let l = match TcpListener::bind(addr).await {
            Ok(l) => l,
            Err(e) => {
                eprintln!("cel gateway-door: cannot listen on {addr}: {e}");
                return 1;
            }
        };
        eprintln!(
            "cel gateway-door: listening on {addr}, forwarding to {}",
            cfg.gateway_host
        );
        run(cfg, l).await;
        eprintln!("cel gateway-door: the accept loop ended - exiting so the steward restarts it");
        1
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use cel_sandbox::util::sha256_hex;
    use std::sync::Mutex as StdMutex;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpStream;
    use tokio::sync::Notify;

    const GW_KEY: &str = "gw-api-key-the-gateway-holds";
    const WORK: &str = "door-token-work";
    const PERSONAL: &str = "door-token-personal";
    const CORE: &str = "door-token-core";

    /// What a fake gateway received.
    #[derive(Debug, Clone)]
    struct Seen {
        path: String,
        auth: String,
        api_key: Option<String>,
        body: Vec<u8>,
    }
    type Hits = Arc<StdMutex<Vec<Seen>>>;

    /// A state dir with the gateway key and a policy: work (acme), personal
    /// (blue) and core (unmapped).
    fn state_dir(name: &str) -> PathBuf {
        let d =
            std::env::temp_dir().join(format!("cel-gateway-door-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(d.join("door")).unwrap();
        std::fs::write(d.join(KEY_FILE), format!("{GW_KEY}\n")).unwrap();
        let policy = serde_json::json!({
            "schema": policy::SCHEMA,
            "pools": ["personal", "work"],
            "callers": [
                {"sha256": sha256_hex(WORK.as_bytes()), "workspace": "acme", "pool": "work"},
                {"sha256": sha256_hex(PERSONAL.as_bytes()), "workspace": "blue", "pool": "personal"},
                {"sha256": sha256_hex(CORE.as_bytes()), "workspace": "-", "pool": null},
            ],
        });
        std::fs::write(d.join(POLICY_FILE), policy.to_string()).unwrap();
        d
    }

    async fn read_request(s: &mut TcpStream) -> Option<Seen> {
        let mut buf = Vec::new();
        let mut tmp = [0u8; 4096];
        let head_end = loop {
            if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                break i;
            }
            let n = s.read(&mut tmp).await.ok()?;
            if n == 0 {
                return None;
            }
            buf.extend_from_slice(&tmp[..n]);
        };
        let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
        let mut lines = head.lines();
        let path = lines.next()?.split_whitespace().nth(1)?.to_string();
        let (mut auth, mut api_key, mut len) = (String::new(), None, 0usize);
        for l in lines {
            if let Some((k, v)) = l.split_once(':') {
                match k.trim().to_ascii_lowercase().as_str() {
                    "authorization" => auth = v.trim().to_string(),
                    "x-api-key" => api_key = Some(v.trim().to_string()),
                    "content-length" => len = v.trim().parse().unwrap_or(0),
                    _ => {}
                }
            }
        }
        let mut body = buf[head_end + 4..].to_vec();
        while body.len() < len {
            let n = s.read(&mut tmp).await.ok()?;
            if n == 0 {
                return None;
            }
            body.extend_from_slice(&tmp[..n]);
        }
        body.truncate(len);
        Some(Seen {
            path,
            auth,
            api_key,
            body,
        })
    }

    /// A fake gateway answering every request with one status and body, and
    /// recording what it was sent.
    async fn json_gateway(
        status: &'static str,
        body: &'static str,
    ) -> (std::net::SocketAddr, Hits) {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        let hits: Hits = Arc::new(StdMutex::new(Vec::new()));
        let h = hits.clone();
        tokio::spawn(async move {
            while let Ok((mut s, _)) = l.accept().await {
                let h = h.clone();
                tokio::spawn(async move {
                    if let Some(seen) = read_request(&mut s).await {
                        // the door forwards only /v1 requests; a probe of this port by
                        // anything else on the box is not the door's traffic
                        if seen.path.starts_with("/v1/") {
                            h.lock().unwrap().push(seen);
                        }
                    }
                    let resp = format!(
                        "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = s.write_all(resp.as_bytes()).await;
                });
            }
        });
        (addr, hits)
    }

    /// A fake gateway that streams: one chunk, then it waits for `go`, then the rest.
    async fn stream_gateway(
        first: &'static str,
        rest: &'static str,
        go: Arc<Notify>,
    ) -> std::net::SocketAddr {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut s, _)) = l.accept().await {
                let go = go.clone();
                tokio::spawn(async move {
                    let _ = read_request(&mut s).await;
                    let head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n";
                    let _ = s.write_all(head.as_bytes()).await;
                    let _ = s
                        .write_all(format!("{:x}\r\n{first}\r\n", first.len()).as_bytes())
                        .await;
                    go.notified().await;
                    let _ = s
                        .write_all(format!("{:x}\r\n{rest}\r\n0\r\n\r\n", rest.len()).as_bytes())
                        .await;
                });
            }
        });
        addr
    }

    async fn start_door(state: PathBuf, gw: std::net::SocketAddr) -> std::net::SocketAddr {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        let cfg = Arc::new(Cfg::new(state, gw.to_string()));
        tokio::spawn(run(cfg, l));
        addr
    }

    /// One request to the door; the whole answer, read until the door closes.
    async fn send(
        door: std::net::SocketAddr,
        method: &str,
        path: &str,
        token: Option<&str>,
        body: &str,
    ) -> (u16, String) {
        let mut s = TcpStream::connect(door).await.unwrap();
        let auth = token
            .map(|t| format!("authorization: Bearer {t}\r\n"))
            .unwrap_or_default();
        let req = format!(
            "{method} {path} HTTP/1.1\r\nhost: door\r\n{auth}content-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
            body.len()
        );
        s.write_all(req.as_bytes()).await.unwrap();
        let mut out = Vec::new();
        tokio::time::timeout(Duration::from_secs(5), s.read_to_end(&mut out))
            .await
            .expect("the door answered")
            .unwrap();
        let text = String::from_utf8_lossy(&out).to_string();
        let status = text.split_whitespace().nth(1).unwrap().parse().unwrap();
        let body = text
            .split_once("\r\n\r\n")
            .map(|(_, b)| b.to_string())
            .unwrap_or_default();
        (status, body)
    }

    fn json(body: &str) -> serde_json::Value {
        serde_json::from_str(body).unwrap_or_else(|_| panic!("not JSON: {body}"))
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_pooled_caller_reaches_the_gateway_with_the_gateway_key_and_its_body_unchanged() {
        let (gw, hits) = json_gateway("200 OK", r#"{"ok":true}"#).await;
        let door = start_door(state_dir("forward"), gw).await;
        let body = r#"{"model":"work/claude-opus-5-5","max_tokens":5,"messages":[]}"#;
        let (status, _) = send(door, "POST", "/v1/messages?beta=true", Some(WORK), body).await;
        assert_eq!(status, 200);
        let seen = hits.lock().unwrap().clone();
        assert_eq!(seen.len(), 1, "the gateway was asked once");
        assert_eq!(seen[0].path, "/v1/messages?beta=true");
        assert_eq!(
            seen[0].auth,
            format!("Bearer {GW_KEY}"),
            "the gateway got the gateway key, not the door token"
        );
        assert_eq!(
            seen[0].body,
            body.as_bytes(),
            "the body reached the gateway byte for byte"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_request_naming_another_pool_is_refused_before_the_gateway_and_names_both() {
        let (gw, hits) = json_gateway("200 OK", "{}").await;
        let door = start_door(state_dir("cross"), gw).await;
        let body = r#"{"model":"personal/claude-opus-5-5","max_tokens":5}"#;
        let (status, text) = send(door, "POST", "/v1/messages", Some(WORK), body).await;
        assert_eq!(status, 403);
        assert_eq!(
            json(&text)["error"]["message"],
            "acme's agents bill pool work; this request names personal/claude-opus-5-5"
        );
        assert!(
            hits.lock().unwrap().is_empty(),
            "a refused request never reaches the gateway"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn the_other_direction_is_refused_too() {
        let (gw, hits) = json_gateway("200 OK", "{}").await;
        let door = start_door(state_dir("reverse"), gw).await;
        let (status, text) = send(
            door,
            "POST",
            "/v1/messages",
            Some(PERSONAL),
            r#"{"model":"work/claude-sonnet-5-5"}"#,
        )
        .await;
        assert_eq!(status, 403);
        assert!(json(&text)["error"]["message"]
            .as_str()
            .unwrap()
            .contains("blue's agents bill pool personal"));
        assert!(hits.lock().unwrap().is_empty());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_bare_claude_id_is_refused_for_every_caller_with_the_pool_required_message() {
        let (gw, hits) = json_gateway("200 OK", "{}").await;
        let door = start_door(state_dir("bare"), gw).await;
        let (status, text) = send(
            door,
            "POST",
            "/v1/messages",
            Some(CORE),
            r#"{"model":"claude-opus-5-5"}"#,
        )
        .await;
        assert_eq!(status, 400);
        assert_eq!(
            json(&text)["error"]["message"],
            "claude-opus-5-5 names no pool: launch through a profile with pool: (pools here: personal, work)"
        );
        assert!(hits.lock().unwrap().is_empty());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_unmapped_caller_is_forwarded_to_any_pool_as_the_gateway_would_judge_it() {
        let (gw, hits) = json_gateway("200 OK", "{}").await;
        let door = start_door(state_dir("core"), gw).await;
        let (status, _) = send(
            door,
            "POST",
            "/v1/messages",
            Some(CORE),
            r#"{"model":"personal/claude-opus-5-5"}"#,
        )
        .await;
        assert_eq!(status, 200);
        assert_eq!(hits.lock().unwrap().len(), 1);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn the_gateway_key_is_not_a_door_token_and_an_unknown_bearer_is_401() {
        let (gw, hits) = json_gateway("200 OK", "{}").await;
        let door = start_door(state_dir("tokens"), gw).await;
        let body = r#"{"model":"work/claude-opus-5-5"}"#;
        assert_eq!(
            send(door, "POST", "/v1/messages", Some(GW_KEY), body)
                .await
                .0,
            401
        );
        assert_eq!(
            send(
                door,
                "POST",
                "/v1/messages",
                Some("door-token-nobody"),
                body
            )
            .await
            .0,
            401
        );
        assert_eq!(send(door, "POST", "/v1/messages", None, body).await.0, 401);
        assert!(hits.lock().unwrap().is_empty());
    }

    /// The status of one POST with these header lines (each ended by CRLF).
    async fn post_with(door: std::net::SocketAddr, headers: &str, body: &str) -> u16 {
        let mut s = TcpStream::connect(door).await.unwrap();
        let req = format!(
            "POST /v1/messages HTTP/1.1\r\nhost: door\r\n{headers}content-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
            body.len()
        );
        s.write_all(req.as_bytes()).await.unwrap();
        let mut out = Vec::new();
        tokio::time::timeout(Duration::from_secs(5), s.read_to_end(&mut out))
            .await
            .expect("the door answered")
            .unwrap();
        let text = String::from_utf8_lossy(&out).to_string();
        text.split_whitespace().nth(1).unwrap().parse().unwrap()
    }

    /// Pi's Anthropic client sends its key as x-api-key and no Authorization.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_token_sent_as_x_api_key_is_judged_like_a_bearer_and_never_reaches_the_gateway() {
        let (gw, hits) = json_gateway("200 OK", "{}").await;
        let door = start_door(state_dir("x-api-key"), gw).await;
        let work = r#"{"model":"work/claude-opus-5-5"}"#;
        let personal = r#"{"model":"personal/claude-opus-5-5"}"#;
        let pi = format!("x-api-key: {WORK}\r\n");
        assert_eq!(post_with(door, &pi, work).await, 200);
        {
            let seen = hits.lock().unwrap();
            assert_eq!(seen.len(), 1);
            assert_eq!(seen[0].auth, format!("Bearer {GW_KEY}"));
            assert_eq!(seen[0].api_key, None, "the door token went no further");
        }
        assert_eq!(
            post_with(door, &pi, personal).await,
            403,
            "its pool is held to all the same"
        );
        for refused in [
            format!("x-api-key: {GW_KEY}\r\n"),
            "x-api-key: door-token-nobody\r\n".to_string(),
            "x-api-key: \r\n".to_string(),
            // two that disagree are refused, not chosen between: a stranger's beside a
            // caller's, two callers' own, another scheme, and one header sent twice
            format!("authorization: Bearer door-token-nobody\r\nx-api-key: {WORK}\r\n"),
            format!("authorization: Bearer {WORK}\r\nx-api-key: door-token-nobody\r\n"),
            format!("authorization: Bearer {WORK}\r\nx-api-key: {PERSONAL}\r\n"),
            format!("authorization: Basic abc\r\nx-api-key: {WORK}\r\n"),
            format!("x-api-key: {WORK}\r\nx-api-key: {PERSONAL}\r\n"),
            format!("authorization: Bearer {WORK}\r\nauthorization: Bearer {PERSONAL}\r\n"),
        ] {
            assert_eq!(post_with(door, &refused, work).await, 401, "{refused}");
        }
        assert_eq!(hits.lock().unwrap().len(), 1, "no refused one got through");
        let both = format!("authorization: Bearer {WORK}\r\nx-api-key: {WORK}\r\n");
        assert_eq!(post_with(door, &both, work).await, 200, "two that agree");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn with_no_readable_policy_every_request_is_refused_closed() {
        let (gw, hits) = json_gateway("200 OK", "{}").await;
        let state = state_dir("nopolicy");
        std::fs::remove_file(state.join(POLICY_FILE)).unwrap();
        let door = start_door(state, gw).await;
        let (status, _) = send(
            door,
            "POST",
            "/v1/messages",
            Some(WORK),
            r#"{"model":"work/claude-opus-5-5"}"#,
        )
        .await;
        assert_eq!(status, 503);
        assert!(hits.lock().unwrap().is_empty());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_full_pool_is_answered_429_naming_the_pool_and_its_reset() {
        let (gw, hits) = json_gateway(
            "429 Too Many Requests",
            r#"{"code":"model_cooldown","message":"all credentials for model work/claude-opus-5-5 are cooling down","model":"work/claude-opus-5-5","reset_seconds":7800}"#,
        )
        .await;
        let door = start_door(state_dir("full"), gw).await;
        let (status, text) = send(
            door,
            "POST",
            "/v1/messages",
            Some(WORK),
            r#"{"model":"work/claude-opus-5-5"}"#,
        )
        .await;
        assert_eq!(status, 429);
        assert_eq!(
            json(&text)["error"]["message"],
            "pool work is full: every account in it is cooling down (resets in 2h10m)"
        );
        assert_eq!(
            hits.lock().unwrap().len(),
            1,
            "one attempt, nothing re-sent or overflowed"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_response_streams_through_before_the_gateway_has_finished_it() {
        let go = Arc::new(Notify::new());
        let gw = stream_gateway("data: first\n\n", "data: second\n\n", go.clone()).await;
        let door = start_door(state_dir("stream"), gw).await;
        let mut s = TcpStream::connect(door).await.unwrap();
        let body = r#"{"model":"work/claude-opus-5-5","stream":true}"#;
        let req = format!(
            "POST /v1/messages HTTP/1.1\r\nhost: door\r\nauthorization: Bearer {WORK}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
            body.len()
        );
        s.write_all(req.as_bytes()).await.unwrap();
        let mut got = Vec::new();
        let mut tmp = [0u8; 1024];
        // The first event must arrive while the gateway is still holding the rest.
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let n = s.read(&mut tmp).await.unwrap();
                assert!(n > 0, "the door closed before the first event");
                got.extend_from_slice(&tmp[..n]);
                if String::from_utf8_lossy(&got).contains("data: first") {
                    break;
                }
            }
        })
        .await
        .expect("the first event streamed through while the gateway held the rest (not buffered)");
        assert!(!String::from_utf8_lossy(&got).contains("data: second"));
        go.notify_one();
        s.read_to_end(&mut got).await.unwrap();
        assert!(String::from_utf8_lossy(&got).contains("data: second"));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn the_model_list_is_forwarded_and_other_paths_are_not() {
        let (gw, hits) = json_gateway("200 OK", r#"{"data":[]}"#).await;
        let door = start_door(state_dir("routes"), gw).await;
        assert_eq!(send(door, "GET", "/v1/models", Some(WORK), "").await.0, 200);
        assert_eq!(hits.lock().unwrap()[0].path, "/v1/models");
        assert_eq!(
            send(door, "GET", "/v0/management/config", Some(WORK), "")
                .await
                .0,
            404
        );
        assert_eq!(
            send(
                door,
                "POST",
                "/v0/management/auth-files/fields",
                Some(WORK),
                "{}"
            )
            .await
            .0,
            404
        );
        assert_eq!(
            hits.lock().unwrap().len(),
            1,
            "only the model list reached the gateway"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn the_health_check_answers_without_a_token() {
        let (gw, _) = json_gateway("200 OK", "{}").await;
        let door = start_door(state_dir("health"), gw).await;
        assert_eq!(send(door, "GET", "/healthz", None, "").await.0, 200);
    }

    /// A model request of `len` bytes: one message, padded with its text.
    fn model_request(len: usize) -> String {
        let head = r#"{"model":"work/claude-opus-5-5","max_tokens":5,"messages":[{"role":"user","content":""#;
        let tail = r#""}]}"#;
        format!("{head}{}{tail}", "a".repeat(len - head.len() - tail.len()))
    }

    /// The status the door answers a model request of `body` with. A refused
    /// body is answered before all of it is written, so the writes may fail;
    /// whatever answer arrived is read regardless.
    async fn post_model(door: std::net::SocketAddr, token: &str, body: &str) -> u16 {
        let mut s = TcpStream::connect(door).await.unwrap();
        let head = format!(
            "POST /v1/messages HTTP/1.1\r\nhost: door\r\nauthorization: Bearer {token}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
            body.len()
        );
        let _ = s.write_all(head.as_bytes()).await;
        let _ = s.write_all(body.as_bytes()).await;
        let mut out = Vec::new();
        let _ = tokio::time::timeout(Duration::from_secs(30), s.read_to_end(&mut out))
            .await
            .expect("the door answered");
        String::from_utf8_lossy(&out)
            .split_whitespace()
            .nth(1)
            .and_then(|code| code.parse().ok())
            .unwrap_or(0)
    }

    /// A gateway that answers after `delay`: its first header comes that late.
    async fn slow_gateway(delay: Duration) -> std::net::SocketAddr {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut s, _)) = l.accept().await {
                tokio::spawn(async move {
                    let _ = read_request(&mut s).await;
                    tokio::time::sleep(delay).await;
                    let body = r#"{"ok":true}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = s.write_all(resp.as_bytes()).await;
                });
            }
        });
        addr
    }

    // (a) A caller's model request may be as large as Anthropic accepts (32 MiB).
    // A screenshot-heavy 7 MiB context is forwarded; the 6 MiB cap refused it 413.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_seven_mib_model_request_from_a_pooled_caller_is_forwarded() {
        let (gw, hits) = json_gateway("200 OK", r#"{"ok":true}"#).await;
        let door = start_door(state_dir("big"), gw).await;
        let body = model_request(7 << 20);
        assert_eq!(
            post_model(door, WORK, &body).await,
            200,
            "a 7 MiB request from a pooled caller is answered 200"
        );
        let seen = hits.lock().unwrap();
        assert_eq!(
            seen.len(),
            1,
            "the gateway was sent the 7 MiB request, once: {:?}",
            seen.iter()
                .map(|s| (s.path.clone(), s.body.len()))
                .collect::<Vec<_>>()
        );
        assert_eq!(seen[0].body.len(), 7 << 20, "and got all of its body");
    }

    // (b) An open connection that is idle holds a connection slot, not a body
    // buffer: 32 idle connections (a pane and its subagents keep these open) must
    // not keep a 33rd caller from being served.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_thirty_third_connection_is_served_while_32_stay_idle() {
        let (gw, _) = json_gateway("200 OK", "{}").await;
        let door = start_door(state_dir("idle"), gw).await;
        let mut idle = Vec::new();
        for _ in 0..32 {
            idle.push(TcpStream::connect(door).await.unwrap());
        }
        assert_eq!(
            send(door, "GET", "/healthz", None, "").await.0,
            200,
            "the 33rd connection is served while 32 idle ones are open"
        );
        drop(idle);
    }

    // (b), the other half: a connection that sends nothing is closed by the
    // header read timeout (hyper runs it while it waits for a request head, which
    // includes the wait between keep-alive requests), so a dead one frees its slot.
    #[tokio::test(flavor = "current_thread", start_paused = true)]
    async fn an_idle_connection_that_sends_nothing_is_closed() {
        let (gw, _) = json_gateway("200 OK", "{}").await;
        let door = start_door(state_dir("idle-close"), gw).await;
        let mut s = TcpStream::connect(door).await.unwrap();
        let mut buf = [0u8; 16];
        let n = tokio::time::timeout(Duration::from_secs(60), s.read(&mut buf))
            .await
            .expect("the door closed the idle connection")
            .unwrap();
        assert_eq!(n, 0);
    }

    // (c) A gateway that takes over a minute to send its first header (a long
    // non-streaming generation) is waited for: the door does not answer 504 at 60 s.
    // Paused time makes the minute instant; the wait is the door's own.
    #[tokio::test(flavor = "current_thread", start_paused = true)]
    async fn a_first_header_slower_than_a_minute_is_waited_for() {
        let gw = slow_gateway(Duration::from_secs(61)).await;
        let door = start_door(state_dir("slow"), gw).await;
        let body = r#"{"model":"work/claude-opus-5-5","max_tokens":5}"#;
        let mut s = TcpStream::connect(door).await.unwrap();
        let req = format!(
            "POST /v1/messages HTTP/1.1\r\nhost: door\r\nauthorization: Bearer {WORK}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
            body.len()
        );
        s.write_all(req.as_bytes()).await.unwrap();
        let mut out = Vec::new();
        tokio::time::timeout(Duration::from_secs(600), s.read_to_end(&mut out))
            .await
            .expect("the door answered")
            .unwrap();
        let text = String::from_utf8_lossy(&out).to_string();
        assert!(
            text.starts_with("HTTP/1.1 200"),
            "a first header 61 s late was cut: {text}"
        );
    }

    /// A body this large is more than the kernel's largest send buffer (4 MiB,
    /// net.ipv4.tcp_wmem), so the door's write of it to a gateway that does not
    /// read cannot finish in the kernel and stays blocked.
    const LARGE_BODY: usize = 8 << 20;
    /// A body over this is one the pinning gateway never reads.
    const PINNED_OVER: usize = 256 << 10;
    /// The test door's write stall and slot wait: short, so the tests run in
    /// seconds, and wide apart, so a loaded box does not blur them. The slot wait
    /// is well under the write stall, so a request refused busy is refused while
    /// the eight bodies are still held.
    const TEST_WRITE_STALL: Duration = Duration::from_secs(6);
    const TEST_SLOT_WAIT: Duration = Duration::from_secs(2);
    /// A write stall no test here reaches: the dropped-client test checks its slots
    /// while its seven pinned bodies are held, so none of them may be cut in that time.
    const LONG_WRITE_STALL: Duration = Duration::from_secs(60);
    /// How long a test client waits for the door before the test fails.
    const CLIENT_PATIENCE: Duration = Duration::from_secs(45);

    /// A fake gateway that reads each request head. A body over PINNED_OVER it
    /// never reads: the connection is held open and the head is announced on
    /// `pinned`. A smaller request is read whole and answered 200.
    async fn pinning_gateway(
        pinned: tokio::sync::mpsc::UnboundedSender<()>,
    ) -> std::net::SocketAddr {
        // a small receive buffer, inherited by each accepted connection
        let sock = tokio::net::TcpSocket::new_v4().unwrap();
        sock.set_recv_buffer_size(16 << 10).unwrap();
        sock.bind("127.0.0.1:0".parse().unwrap()).unwrap();
        let l = sock.listen(64).unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut s, _)) = l.accept().await {
                let pinned = pinned.clone();
                tokio::spawn(async move {
                    let mut buf = Vec::new();
                    let mut tmp = [0u8; 4096];
                    let head_end = loop {
                        if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                            break i;
                        }
                        match s.read(&mut tmp).await {
                            Ok(n) if n > 0 => buf.extend_from_slice(&tmp[..n]),
                            _ => return,
                        }
                    };
                    let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
                    let len = head
                        .lines()
                        .filter_map(|l| l.split_once(':'))
                        .find(|(k, _)| k.trim().eq_ignore_ascii_case("content-length"))
                        .and_then(|(_, v)| v.trim().parse::<usize>().ok())
                        .unwrap_or(0);
                    if len > PINNED_OVER {
                        let _ = pinned.send(());
                        std::future::pending::<()>().await;
                    }
                    while buf.len() < head_end + 4 + len {
                        match s.read(&mut tmp).await {
                            Ok(n) if n > 0 => buf.extend_from_slice(&tmp[..n]),
                            _ => return,
                        }
                    }
                    let body = r#"{"ok":true}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = s.write_all(resp.as_bytes()).await;
                });
            }
        });
        addr
    }

    /// The door on a fresh port with its write stall and slot wait set, and the
    /// semaphore its request-body slots are taken from.
    async fn start_door_timed(
        state: PathBuf,
        gw: std::net::SocketAddr,
        write_stall: Duration,
        slot_wait: Duration,
    ) -> (std::net::SocketAddr, Arc<Semaphore>) {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        let cfg = Cfg {
            write_stall,
            slot_wait,
            ..Cfg::new(state, gw.to_string())
        };
        let slots = cfg.buffers.clone();
        tokio::spawn(run(Arc::new(cfg), l));
        (addr, slots)
    }

    /// Waits until the door holds all of its request-body slots, by its own count.
    async fn until_every_slot_is_held(slots: &Semaphore) {
        tokio::time::timeout(CLIENT_PATIENCE, async {
            while slots.available_permits() > 0 {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
        .await
        .expect("the door admitted the half-sent client into its slot");
    }

    /// One model request of `body` from a pooled caller: its status and text. The
    /// body is written while the answer is read, so a door that is not reading it
    /// (it is waiting for a slot) cannot hold the caller here.
    async fn post_body(door: std::net::SocketAddr, body: Arc<String>) -> (u16, String) {
        let (mut rd, mut wr) = TcpStream::connect(door).await.unwrap().into_split();
        let head = format!(
            "POST /v1/messages HTTP/1.1\r\nhost: door\r\nauthorization: Bearer {WORK}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
            body.len()
        );
        // The write side stays open until the answer is read: a client that
        // half-closes early is taken by the door as gone, and its request dropped.
        let write = async {
            let _ = wr.write_all(head.as_bytes()).await;
            let _ = wr.write_all(body.as_bytes()).await;
        };
        let mut out = Vec::new();
        // a read the door's close cuts short still keeps what arrived
        let read = tokio::time::timeout(CLIENT_PATIENCE, rd.read_to_end(&mut out));
        let (_, r) = tokio::join!(write, read);
        let _ = r.expect("the door answered");
        let text = String::from_utf8_lossy(&out).to_string();
        let status = text
            .split_whitespace()
            .nth(1)
            .and_then(|c| c.parse().ok())
            .unwrap_or(0);
        let body = text
            .split_once("\r\n\r\n")
            .map(|(_, b)| b.to_string())
            .unwrap_or_default();
        (status, body)
    }

    /// A gateway that takes none of a body's bytes holds the body's slot only until
    /// the write stall: each pinned request is answered 504 naming the door, and the
    /// freed slots serve the next request.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_gateway_that_takes_no_body_bytes_is_cut_at_the_write_stall_and_frees_every_slot() {
        let (pinned_tx, mut pinned_rx) = tokio::sync::mpsc::unbounded_channel();
        let gw = pinning_gateway(pinned_tx).await;
        let (door, _) = start_door_timed(
            state_dir("write-stall"),
            gw,
            TEST_WRITE_STALL,
            TEST_SLOT_WAIT,
        )
        .await;
        let body = Arc::new(model_request(LARGE_BODY));
        let pinned: Vec<_> = (0..BUFFER_SLOTS)
            .map(|_| tokio::spawn(post_body(door, body.clone())))
            .collect();
        for _ in 0..BUFFER_SLOTS {
            pinned_rx.recv().await.expect("the gateway holds each body");
        }
        for p in pinned {
            let (status, text) = p.await.unwrap();
            assert_eq!(status, 504, "a body the gateway takes no bytes of: {text}");
            assert!(
                json(&text)["error"]["message"]
                    .as_str()
                    .unwrap()
                    .contains("the model door"),
                "the 504 names the door: {text}"
            );
        }
        let (status, text) = send(
            door,
            "POST",
            "/v1/messages",
            Some(WORK),
            r#"{"model":"work/claude-opus-5-5"}"#,
        )
        .await;
        assert_eq!(
            status, 200,
            "the freed slots serve the next request: {text}"
        );
    }

    /// With eight bodies held, a ninth large request is not queued behind them: it
    /// is answered 503 "the model door is busy" after the slot wait, while the
    /// eight are still held.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_ninth_large_request_while_eight_are_held_is_answered_busy_after_the_slot_wait() {
        let (pinned_tx, mut pinned_rx) = tokio::sync::mpsc::unbounded_channel();
        let gw = pinning_gateway(pinned_tx).await;
        let (door, _) =
            start_door_timed(state_dir("busy"), gw, TEST_WRITE_STALL, TEST_SLOT_WAIT).await;
        let body = Arc::new(model_request(LARGE_BODY));
        let pinned: Vec<_> = (0..BUFFER_SLOTS)
            .map(|_| tokio::spawn(post_body(door, body.clone())))
            .collect();
        for _ in 0..BUFFER_SLOTS {
            pinned_rx.recv().await.expect("the gateway holds each body");
        }
        let started = std::time::Instant::now();
        let (status, text) = post_body(door, body.clone()).await;
        let waited = started.elapsed();
        assert_eq!(status, 503, "the ninth is refused: {text}");
        assert!(
            json(&text)["error"]["message"]
                .as_str()
                .unwrap()
                .contains("the model door is busy"),
            "the 503 says the door is busy: {text}"
        );
        assert!(
            waited >= TEST_SLOT_WAIT,
            "the slot wait came first, not a refusal at once: {waited:?}"
        );
        assert!(
            waited < TEST_WRITE_STALL,
            "answered while the eight were still held: {waited:?}"
        );
        assert!(
            pinned.iter().all(|p| !p.is_finished()),
            "the eight are still held when the ninth is refused"
        );
    }

    /// A fake gateway that takes a body slowly but never stops: it reads 32 KiB,
    /// waits 30 ms, and reads again, so no gap between two reads is anywhere near
    /// the write stall while the whole body (about 16 s for 8 MiB) takes well over
    /// it and well inside the client's patience. It counts what it read in `got`
    /// and answers 200 once it has the whole body.
    async fn trickling_gateway(got: Arc<std::sync::atomic::AtomicUsize>) -> std::net::SocketAddr {
        let sock = tokio::net::TcpSocket::new_v4().unwrap();
        sock.set_recv_buffer_size(16 << 10).unwrap();
        sock.bind("127.0.0.1:0".parse().unwrap()).unwrap();
        let l = sock.listen(64).unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut s, _)) = l.accept().await {
                let got = got.clone();
                tokio::spawn(async move {
                    let mut buf = Vec::new();
                    let mut tmp = vec![0u8; 32 << 10];
                    let head_end = loop {
                        if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                            break i;
                        }
                        match s.read(&mut tmp).await {
                            Ok(n) if n > 0 => buf.extend_from_slice(&tmp[..n]),
                            _ => return,
                        }
                    };
                    let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
                    let len = head
                        .lines()
                        .filter_map(|l| l.split_once(':'))
                        .find(|(k, _)| k.trim().eq_ignore_ascii_case("content-length"))
                        .and_then(|(_, v)| v.trim().parse::<usize>().ok())
                        .unwrap_or(0);
                    let mut have = buf.len() - (head_end + 4);
                    got.store(have, std::sync::atomic::Ordering::Relaxed);
                    while have < len {
                        tokio::time::sleep(Duration::from_millis(30)).await;
                        match s.read(&mut tmp).await {
                            Ok(n) if n > 0 => {
                                have += n;
                                got.store(have, std::sync::atomic::Ordering::Relaxed);
                            }
                            _ => return,
                        }
                    }
                    let body = r#"{"ok":true}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = s.write_all(resp.as_bytes()).await;
                });
            }
        });
        addr
    }

    /// A body the gateway keeps taking, slowly, for longer than the write stall
    /// (with no single gap near it) is never cut: it reaches the gateway whole and
    /// the caller gets the gateway's 200, not a 504 from the door.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_body_the_gateway_takes_slowly_but_steadily_is_never_cut() {
        let got = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let gw = trickling_gateway(got.clone()).await;
        let (door, _) = start_door_timed(
            state_dir("slow-moving"),
            gw,
            TEST_WRITE_STALL,
            TEST_SLOT_WAIT,
        )
        .await;
        let body = Arc::new(model_request(LARGE_BODY));
        let started = std::time::Instant::now();
        let (status, text) = post_body(door, body.clone()).await;
        let took = started.elapsed();
        assert_eq!(status, 200, "a body that keeps moving was cut: {text}");
        assert_eq!(
            got.load(std::sync::atomic::Ordering::Relaxed),
            body.len(),
            "the gateway got the whole body"
        );
        assert!(
            took > TEST_WRITE_STALL,
            "the test proved nothing: the body took only {took:?}, under the write stall"
        );
    }

    /// A client that sends the head and part of a body, then goes away, frees the
    /// slot it held at once. Seven bodies are pinned at the gateway and the eighth
    /// slot is held by a half-sent body (a ninth request proves that: it is refused
    /// busy); once that client drops, the next request is served, while the seven
    /// are still held, so the slot freed was the dropped client's. The write stall
    /// is longer than this test, so it cuts none of the seven.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_client_that_drops_mid_body_frees_its_slot_at_once() {
        let (pinned_tx, mut pinned_rx) = tokio::sync::mpsc::unbounded_channel();
        let gw = pinning_gateway(pinned_tx).await;
        let (door, slots) =
            start_door_timed(state_dir("dropped"), gw, LONG_WRITE_STALL, TEST_SLOT_WAIT).await;
        let body = Arc::new(model_request(LARGE_BODY));
        let pinned: Vec<_> = (0..BUFFER_SLOTS - 1)
            .map(|_| tokio::spawn(post_body(door, body.clone())))
            .collect();
        for _ in 0..BUFFER_SLOTS - 1 {
            pinned_rx.recv().await.expect("the gateway holds each body");
        }
        // the eighth: its head and the first 64 KiB of a body it never finishes
        let mut half = TcpStream::connect(door).await.unwrap();
        let head = format!(
            "POST /v1/messages HTTP/1.1\r\nhost: door\r\nauthorization: Bearer {WORK}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
            body.len()
        );
        half.write_all(head.as_bytes()).await.unwrap();
        half.write_all(&body.as_bytes()[..64 << 10]).await.unwrap();
        // The bytes are only in the kernel's buffers: the door may not yet have accepted
        // this connection or taken it a slot, and a later connection can take the slot first.
        // Wait for the door to hold every slot; the seven are known held, so this is the eighth.
        until_every_slot_is_held(&slots).await;
        // every slot is now held: another request is refused busy
        let (status, text) = post_body(door, body.clone()).await;
        assert_eq!(
            status, 503,
            "the half-sent body holds the eighth slot: {text}"
        );
        assert!(
            json(&text)["error"]["message"]
                .as_str()
                .unwrap()
                .contains("the model door is busy"),
            "the 503 says the door is busy: {text}"
        );
        // the client goes away mid-body
        drop(half);
        let started = std::time::Instant::now();
        let (status, text) = send(
            door,
            "POST",
            "/v1/messages",
            Some(WORK),
            r#"{"model":"work/claude-opus-5-5"}"#,
        )
        .await;
        assert_eq!(
            status, 200,
            "the dropped client's slot was not freed: {text}"
        );
        assert!(
            started.elapsed() < TEST_SLOT_WAIT,
            "the slot came free only after a wait: {:?}",
            started.elapsed()
        );
        assert!(
            pinned.iter().all(|p| !p.is_finished()),
            "the seven are still held: the freed slot was the dropped client's"
        );
    }

    #[test]
    fn the_request_bodies_held_at_once_fit_their_ceiling() {
        assert!(fits_memory_ceiling());
    }
}
