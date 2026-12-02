//! `cel sandbox-proxy`: the capped model proxy (systemd/cel-sandbox-proxy.service).
//!
//! * Listens on 127.0.0.1 only (`CEL_SANDBOX_PROXY_ADDR`, default
//!   127.0.0.1:8318; any non-loopback address is refused).
//! * Each request carries `Authorization: Bearer <token>`; the token's sha256
//!   names one receipt, whose expiry, model allowlist, request cap and token
//!   cap are checked. The sandbox must be running.
//! * An audit row (`audit.jsonl`) is written BEFORE each upstream call, and for
//!   each refusal; the request is counted in the receipt under its lock.
//! * The request goes to the gateway (`CEL_SANDBOX_GATEWAY`, default
//!   http://127.0.0.1:8317) with the gateway key, the only secret this process
//!   holds (`CEL_GATEWAY_KEY`, from its EnvironmentFile). The response streams
//!   back as it arrives; the tokens it reports are added to the receipt and
//!   the spend ledger when it ends.

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::body::{Frame, Incoming};
use hyper::{Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use serde_json::{json, Value};
use std::io::Write;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};

use cel_sandbox::receipt::{self, State};
use cel_sandbox::{ledger, notify, paths, util};

pub const UNIT: &str = "cel-sandbox-proxy";
/// The largest request body the proxy reads (it must read it to see the model).
const MAX_BODY: usize = 32 << 20;
/// How much of the end of a response is kept to find its usage figures.
const TAIL: usize = 64 << 10;

struct Cfg {
    gateway_host: String,
    gateway_key: String,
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

/// Token usage from the last usage figures in a response (JSON or SSE).
pub fn tokens_in(tail: &[u8]) -> u64 {
    let s = String::from_utf8_lossy(tail);
    let last = |k: &str| -> Option<u64> {
        let pat = format!("\"{k}\":");
        let i = s.rfind(&pat)? + pat.len();
        let digits: String = s[i..]
            .trim_start()
            .chars()
            .take_while(|c| c.is_ascii_digit())
            .collect();
        digits.parse().ok()
    };
    if let Some(t) = last("total_tokens") {
        return t;
    }
    let pair = |a: &str, b: &str| match (last(a), last(b)) {
        (None, None) => None,
        (x, y) => Some(x.unwrap_or(0) + y.unwrap_or(0)),
    };
    pair("prompt_tokens", "completion_tokens")
        .or_else(|| pair("input_tokens", "output_tokens"))
        .unwrap_or(0)
}

/// The checks, in order. `Ok(receipt id, owner, provider)` when the request may go upstream.
fn admit(
    token: Option<&str>,
    model: Option<&str>,
) -> Result<(String, String, String), (StatusCode, String)> {
    let Some(token) = token else {
        return Err((StatusCode::UNAUTHORIZED, "no bearer token".into()));
    };
    let sha = util::sha256_hex(token.as_bytes());
    let Some(r) = receipt::by_token(&sha) else {
        return Err((StatusCode::UNAUTHORIZED, "unknown token".into()));
    };
    let model = model.unwrap_or("");
    let now = util::now();
    // Checked and counted under the receipt's lock, so two requests cannot
    // both take the last one.
    let res = receipt::update(&r.id, |x| {
        let deny = |m: String| Err(cel_sandbox::Error(m));
        if x.state != State::Running {
            return deny(format!("sandbox {} is {}", x.id, x.state.as_str()));
        }
        if now >= x.caps.token_expires_at {
            return deny("token expired".into());
        }
        if !x.caps.models.iter().any(|m| m == model) {
            return deny(format!("model {model:?} is not allowed for this sandbox"));
        }
        if x.usage.requests >= x.caps.max_requests {
            return deny(format!(
                "request cap reached ({} of {})",
                x.usage.requests, x.caps.max_requests
            ));
        }
        if x.usage.tokens >= x.caps.max_tokens {
            return deny(format!(
                "token cap reached ({} of {})",
                x.usage.tokens, x.caps.max_tokens
            ));
        }
        if x.caps.max_usd > 0.0 && ledger::spent(&x.id).unwrap_or(0.0) >= x.caps.max_usd {
            return deny(format!("spend cap reached (USD {:.2})", x.caps.max_usd));
        }
        x.usage.requests += 1;
        x.last_active_at = now;
        Ok(())
    });
    match res {
        Ok(x) => Ok((x.id, x.owner, x.provider)),
        Err(e) => {
            let _ = audit(
                &json!({"ts": now, "sandbox": r.id, "model": model, "decision": "refused", "reason": e.0}),
            );
            Err((StatusCode::FORBIDDEN, e.0))
        }
    }
}

async fn handle(cfg: Arc<Cfg>, req: Request<Incoming>) -> Response<Body> {
    let (parts, body) = req.into_parts();
    let token = parts
        .headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::to_string);
    let body = match http_body_util::Limited::new(body, MAX_BODY).collect().await {
        Ok(b) => b.to_bytes(),
        Err(_) => {
            return refuse(
                StatusCode::PAYLOAD_TOO_LARGE,
                "request body too large or unreadable",
            )
        }
    };
    let model = serde_json::from_slice::<Value>(&body)
        .ok()
        .and_then(|v| v["model"].as_str().map(String::from));
    if token.is_none() {
        let _ = audit(
            &json!({"ts": util::now(), "sandbox": null, "model": model, "decision": "refused", "reason": "no bearer token"}),
        );
    }
    if cfg.gateway_key.is_empty() {
        return refuse(
            StatusCode::SERVICE_UNAVAILABLE,
            "the proxy has no gateway key: run cel update",
        );
    }
    let (id, owner, provider) = match admit(token.as_deref(), model.as_deref()) {
        Ok(x) => x,
        Err((code, msg)) => return refuse(code, &msg),
    };
    let path = parts
        .uri
        .path_and_query()
        .map(|p| p.as_str())
        .unwrap_or("/")
        .to_string();
    // THE AUDIT ROW COMES FIRST: no audit, no upstream call.
    if let Err(e) = audit(
        &json!({"ts": util::now(), "sandbox": id, "model": model, "path": path, "method": parts.method.as_str(), "decision": "forward"}),
    ) {
        return refuse(
            StatusCode::SERVICE_UNAVAILABLE,
            &format!("audit write failed: {e}"),
        );
    }

    let upstream = async {
        let stream = TcpStream::connect(&cfg.gateway_host).await?;
        let (mut tx, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
            .await
            .map_err(std::io::Error::other)?;
        tokio::spawn(conn);
        let mut b = Request::builder()
            .method(parts.method.clone())
            .uri(path.as_str())
            .header("host", cfg.gateway_host.as_str())
            .header("authorization", format!("Bearer {}", cfg.gateway_key));
        for (k, v) in &parts.headers {
            if !matches!(
                k.as_str(),
                "authorization" | "host" | "content-length" | "connection" | "x-api-key"
            ) {
                b = b.header(k, v);
            }
        }
        let req = b.body(Full::new(body)).map_err(std::io::Error::other)?;
        tx.send_request(req).await.map_err(std::io::Error::other)
    };
    let resp = match tokio::time::timeout(Duration::from_secs(60), upstream).await {
        Ok(Ok(r)) => r,
        Ok(Err(e)) => return refuse(StatusCode::BAD_GATEWAY, &format!("gateway: {e}")),
        Err(_) => {
            return refuse(
                StatusCode::GATEWAY_TIMEOUT,
                "gateway did not answer within 60s",
            )
        }
    };

    // Stream the response through, keeping its tail to count tokens at the end.
    let (rparts, mut rbody) = resp.into_parts();
    let (tx, rx) = tokio::sync::mpsc::channel::<Result<Frame<Bytes>, hyper::Error>>(16);
    tokio::spawn(async move {
        let mut tail: Vec<u8> = Vec::new();
        while let Some(f) = rbody.frame().await {
            if let Ok(fr) = &f {
                if let Some(d) = fr.data_ref() {
                    tail.extend_from_slice(d);
                    if tail.len() > TAIL {
                        tail.drain(..tail.len() - TAIL);
                    }
                }
            }
            let end = f.is_err();
            if tx.send(f).await.is_err() || end {
                break;
            }
        }
        let n = tokens_in(&tail);
        if n > 0 {
            let _ = receipt::update(&id, |x| {
                x.usage.tokens += n;
                Ok(())
            });
        }
        let mut e = ledger::Entry::new(&id, &owner, &provider, "model", 0.0);
        e.tokens = n;
        e.requests = 1;
        let _ = ledger::append(&e);
    });
    Response::from_parts(rparts, BodyExt::boxed(Channel(rx)))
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
    let addr = match loopback_only(
        &std::env::var("CEL_SANDBOX_PROXY_ADDR").unwrap_or_else(|_| "127.0.0.1:8318".into()),
    ) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("cel sandbox-proxy: {e}");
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
    });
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
        eprintln!(
            "cel sandbox-proxy: listening on {}",
            l.local_addr().map(|a| a.to_string()).unwrap_or_default()
        );
        notify::sd_notify("READY=1");
        tokio::spawn(async {
            let mut t = tokio::time::interval(Duration::from_secs(15));
            loop {
                t.tick().await;
                notify::beat(UNIT);
            }
        });
        loop {
            let Ok((s, _)) = l.accept().await else {
                continue;
            };
            let cfg = cfg.clone();
            tokio::spawn(async move {
                let svc = hyper::service::service_fn(move |req| {
                    let cfg = cfg.clone();
                    async move { Ok::<_, std::convert::Infallible>(handle(cfg, req).await) }
                });
                let _ = hyper::server::conn::http1::Builder::new()
                    .serve_connection(TokioIo::new(s), svc)
                    .await;
            });
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_tokens_from_openai_anthropic_and_sse_tails() {
        assert_eq!(
            tokens_in(br#"{"usage":{"prompt_tokens":3,"completion_tokens":4,"total_tokens":7}}"#),
            7
        );
        assert_eq!(
            tokens_in(br#"data: {"usage":{"input_tokens":10,"output_tokens":5}}"#),
            15
        );
        assert_eq!(tokens_in(b"no usage"), 0);
    }

    #[test]
    fn listens_on_loopback_only() {
        assert!(loopback_only("127.0.0.1:0").is_ok());
        assert!(loopback_only("0.0.0.0:8318").is_err());
        assert!(loopback_only("192.168.1.2:8318").is_err());
    }
}
