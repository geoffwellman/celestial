//! `cel a2a-serve`: core's A2A v1.0 endpoint (systemd/cel-a2a.service,
//! docs/a2a.md).
//!
//! * Listens on 127.0.0.1:<port>, and on the box's tailnet address when the
//!   config names one (`listen`) - only a tailnet address (store::tailnet_ok),
//!   never a LAN or public one, never "every interface". A tailnet address
//!   that is not up yet is retried every 30 s while loopback serves.
//! * GET /.well-known/agent-card.json is the card, open to anyone who can
//!   reach the port. Everything else is JSON-RPC 2.0 at POST /, and needs
//!   `Authorization: Bearer <token>` of a peer (`cel a2a peer add`); without
//!   one it is 401, audited (at most UNAUTH_PER_MIN rows a minute, then one
//!   row with how many more).
//! * SendMessage / SendStreamingMessage: a new task (or, with taskId, more
//!   input for one) is mailed to core's `root` mailbox and stays WORKING until
//!   core answers with `cel a2a reply` - minutes or hours later. Nothing here
//!   ever invents an answer. A resend with a messageId this peer already
//!   sent is the same task: never a second one for core. A new task that
//!   names a product (`metadata.product`) is a run of that product's
//!   pipeline instead: recorded for the steward to start, not mailed, its
//!   state read from the run (runs.rs).
//! * The stream's first event is the task (its id and contextId); then every
//!   status and artifact event core's verbs record, or its run's state
//!   records, read from the task file (through its run), with a
//!   `: keepalive` comment every 15 s; it ends at COMPLETED,
//!   INPUT_REQUIRED, FAILED or CANCELED. A dropped stream loses nothing:
//!   GetTask (or SubscribeToTask) reads the same file, after a restart too.
//! * CancelTask cancels and mails core. A task that is a run is not the
//!   peer's to end: its cancel asks the owner, on one card the steward
//!   files (runs.rs), and the task says what he chose. Push notifications
//!   are not offered.

use crate::store::{self, Task};
use crate::{card, mail, runs};
use bytes::Bytes;
use http_body_util::{combinators::BoxBody, BodyExt, Full, Limited};
use hyper::body::{Frame, Incoming};
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use serde_json::{json, Value};
use std::convert::Infallible;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, Semaphore};

type Body = BoxBody<Bytes, Infallible>;

const MAX_BODY: usize = 1 << 20;
/// A message's text; core's mailbox is no place for a book.
const MAX_TEXT: usize = 64 << 10;
/// Connections served at once (each open stream holds one).
const MAX_CONNS: usize = 64;
const HEADER_TIMEOUT: Duration = Duration::from_secs(10);
/// How often an open stream looks for core's next event.
const POLL: Duration = Duration::from_millis(250);
/// The longest a blocking SendMessage waits before returning the task as it is.
const BLOCK_MAX: Duration = Duration::from_secs(600);
const UNAUTH_PER_MIN: u32 = 60;
const RETRY_LISTEN: Duration = Duration::from_secs(30);

const PARSE_ERROR: i64 = -32700;
const INVALID_REQUEST: i64 = -32600;
const METHOD_NOT_FOUND: i64 = -32601;
const INVALID_PARAMS: i64 = -32602;
const INTERNAL: i64 = -32603;
const TASK_NOT_FOUND: i64 = -32001;
const NOT_CANCELABLE: i64 = -32002;
const PUSH_NOT_SUPPORTED: i64 = -32003;
const UNSUPPORTED: i64 = -32004;
const CONTENT_TYPE: i64 = -32005;
const NO_EXTENDED_CARD: i64 = -32007;
const VERSION: i64 = -32009;

struct RpcErr(i64, String);

impl From<String> for RpcErr {
    fn from(e: String) -> Self {
        RpcErr(INTERNAL, e)
    }
}

/// A handled call: the response, and the task it touched (for the audit).
struct Reply {
    resp: Response<Body>,
    task: String,
    context: String,
}

struct Srv {
    /// (minute, rows written in it, rows not written)
    unauth: Mutex<(u64, u32, u64)>,
    keepalive: Duration,
    /// peers.json as last seen (store::peers_state), for the tamper log.
    peers_seen: Mutex<String>,
}

impl Srv {
    /// TAMPER EVIDENCE: a row when peers.json changes (its sha256, or why it
    /// is refused), and one for each peer in it that no `cel a2a peer add`
    /// row accounts for. Run at start, before each request and each minute.
    fn tamper_check(&self) {
        let now = store::peers_state();
        {
            let Ok(mut seen) = self.peers_seen.lock() else {
                return;
            };
            if *seen == now {
                return;
            }
            *seen = now.clone();
        }
        eprintln!("cel a2a-serve: peers.json is {now}");
        store::audit(json!({"event": "peers.json", "state": now}));
        if let Ok(p) = store::load_peers() {
            let added = store::peers_added();
            for x in p.peers.iter().filter(|x| !added.contains(&x.name)) {
                eprintln!("cel a2a-serve: peer {} is in peers.json but no cel a2a peer add row accounts for it", x.name);
                store::audit(json!({"event": "peer with no peer add row", "peer": x.name}));
            }
        }
    }
}

impl Srv {
    fn audit_unauth(&self, row: Value) {
        let minute = cel_sandbox::util::now() / 60;
        let (write, suppressed) = {
            let Ok(mut g) = self.unauth.lock() else {
                return;
            };
            let mut said = 0;
            if g.0 != minute {
                said = g.2;
                *g = (minute, 0, 0);
            }
            if g.1 < UNAUTH_PER_MIN {
                g.1 += 1;
                (true, said)
            } else {
                g.2 += 1;
                (false, said)
            }
        };
        if suppressed > 0 {
            store::audit(
                json!({"decision": "refused", "reason": "unauthenticated rows not written", "count": suppressed}),
            );
        }
        if write {
            store::audit(row);
        }
    }
}

fn full(b: impl Into<Bytes>) -> Body {
    Full::new(b.into()).boxed()
}

fn json_resp(code: StatusCode, v: &Value) -> Response<Body> {
    let mut r = Response::new(full(v.to_string()));
    *r.status_mut() = code;
    r.headers_mut()
        .insert("content-type", "application/json".parse().expect("static"));
    r
}

fn rpc_ok(id: &Value, result: Value) -> Response<Body> {
    json_resp(
        StatusCode::OK,
        &json!({"jsonrpc": "2.0", "id": id, "result": result}),
    )
}

fn rpc_err(id: &Value, code: i64, msg: &str) -> Response<Body> {
    json_resp(
        StatusCode::OK,
        &json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": msg}}),
    )
}

async fn blocking<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(f).await.ok()
}

fn bearer(h: &hyper::HeaderMap) -> String {
    let v = h
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .trim();
    match v.split_once(' ') {
        Some((s, t)) if s.eq_ignore_ascii_case("bearer") => t.trim().to_string(),
        _ => String::new(),
    }
}

async fn handle(
    srv: Arc<Srv>,
    local: SocketAddr,
    remote: SocketAddr,
    req: Request<Incoming>,
) -> Response<Body> {
    let path = req.uri().path().to_string();
    if req.method() == Method::GET && path == "/.well-known/agent-card.json" {
        return json_resp(StatusCode::OK, &card::card(&format!("http://{local}/")));
    }
    if req.method() != Method::POST || path != "/" {
        return json_resp(
            StatusCode::NOT_FOUND,
            &json!({"error": "not found: the Agent Card is at GET /.well-known/agent-card.json, JSON-RPC at POST /"}),
        );
    }
    let s = srv.clone();
    blocking(move || s.tamper_check()).await;
    let token = bearer(req.headers());
    let t = token.clone();
    let peer = blocking(move || store::peer_of(&t))
        .await
        .unwrap_or_else(|| Err("the store could not be read".into()));
    let peer = match peer {
        Ok(Some(p)) => Ok(p),
        Ok(None) if token.is_empty() => Err("no bearer token".to_string()),
        Ok(None) => Err("unknown token".to_string()),
        // A store that is not owner-only and strict answers nobody.
        Err(e) => {
            eprintln!("cel a2a-serve: refusing every request - the store is refused: {e}");
            Err(format!("store refused: {e}"))
        }
    };
    let peer = match peer {
        Ok(p) => p,
        Err(reason) => {
            let s = srv.clone();
            let row = json!({"decision": "refused", "reason": reason, "remote": remote.to_string(), "path": path});
            blocking(move || s.audit_unauth(row)).await;
            let mut r = json_resp(StatusCode::UNAUTHORIZED, &json!({"error": "unauthorized"}));
            r.headers_mut().insert(
                "www-authenticate",
                "Bearer realm=\"cel-a2a\"".parse().expect("static"),
            );
            return r;
        }
    };
    let version = req
        .headers()
        .get("a2a-version")
        .and_then(|v| v.to_str().ok())
        .map(|v| v.trim().to_string());
    let body = match Limited::new(req.into_body(), MAX_BODY).collect().await {
        Ok(c) => c.to_bytes(),
        Err(_) => {
            return rpc_err(
                &Value::Null,
                INVALID_REQUEST,
                "the body is larger than 1 MiB, or was cut off",
            )
        }
    };
    rpc(srv, peer, remote, version, body).await
}

async fn rpc(
    srv: Arc<Srv>,
    peer: String,
    remote: SocketAddr,
    version: Option<String>,
    body: Bytes,
) -> Response<Body> {
    let req: Value = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(_) => {
            return rpc_err(
                &Value::Null,
                PARSE_ERROR,
                "parse error: the body is not JSON",
            )
        }
    };
    let id = req.get("id").cloned().unwrap_or(Value::Null);
    let method = req
        .get("method")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let params = req.get("params").cloned().unwrap_or_else(|| json!({}));
    let r = if req.get("jsonrpc").and_then(Value::as_str) != Some("2.0") || method.is_empty() {
        Err(RpcErr(INVALID_REQUEST, "not a JSON-RPC 2.0 request".into()))
    } else if version
        .as_deref()
        .is_some_and(|v| !matches!(v, "1.0" | "1"))
    {
        Err(RpcErr(
            VERSION,
            format!(
                "A2A version {} is not supported: this agent speaks 1.0",
                version.unwrap_or_default()
            ),
        ))
    } else {
        match method.as_str() {
            "SendMessage" => send(&srv, &peer, &id, &params, false).await,
            "SendStreamingMessage" => send(&srv, &peer, &id, &params, true).await,
            "GetTask" => get(&peer, &id, &params).await,
            "CancelTask" => cancel(&peer, &id, &params).await,
            "SubscribeToTask" => subscribe(&srv, &peer, &id, &params).await,
            "ListTasks" => list(&peer, &id, &params).await,
            "CreateTaskPushNotificationConfig"
            | "GetTaskPushNotificationConfig"
            | "ListTaskPushNotificationConfigs"
            | "DeleteTaskPushNotificationConfig" => Err(RpcErr(
                PUSH_NOT_SUPPORTED,
                "push notifications are not supported: stream the task, or poll GetTask".into(),
            )),
            "GetExtendedAgentCard" => {
                Err(RpcErr(NO_EXTENDED_CARD, "there is no extended card".into()))
            }
            _ => Err(RpcErr(
                METHOD_NOT_FOUND,
                format!("method not found: {method}"),
            )),
        }
    };
    let (resp, row) = match r {
        Ok(rep) => {
            let row = json!({"peer": peer, "method": method, "task": rep.task, "context": rep.context,
                "decision": "ok", "remote": remote.to_string()});
            (rep.resp, row)
        }
        Err(RpcErr(code, msg)) => {
            let row = json!({"peer": peer, "method": method, "decision": "error", "code": code,
                "reason": msg, "remote": remote.to_string()});
            (rpc_err(&id, code, &msg), row)
        }
    };
    blocking(move || store::audit(row)).await;
    resp
}

/// An id a peer sends (messageId, contextId): 1-128 of A-Z a-z 0-9 . _ : -
pub fn wire_id_ok(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b':' | b'-'))
}

fn str_of<'a>(v: &'a Value, k: &str) -> &'a str {
    v.get(k).and_then(Value::as_str).unwrap_or("")
}

/// What a send needs mailed to core: (what it is, its text, its messageId).
type Delivery = (String, String, String);

struct Accepted {
    /// The task as the stream's first event shows it.
    task: Task,
    deliver: Option<Delivery>,
}

fn not_found(id: &str) -> RpcErr {
    RpcErr(TASK_NOT_FOUND, format!("task not found: {id}"))
}

/// Records the peer's message under the lock: the task it already made (the
/// same messageId again), more input for the task it names, or a new task.
fn accept(peer: &str, params: &Value) -> Result<Accepted, RpcErr> {
    let mut m = params
        .get("message")
        .filter(|m| m.is_object())
        .cloned()
        .ok_or_else(|| RpcErr(INVALID_PARAMS, "params.message is required".into()))?;
    if !matches!(str_of(&m, "role"), "ROLE_USER" | "user") {
        return Err(RpcErr(
            INVALID_PARAMS,
            "message.role must be ROLE_USER".into(),
        ));
    }
    let parts = m
        .get("parts")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if parts.is_empty() {
        return Err(RpcErr(
            INVALID_PARAMS,
            "message.parts must hold at least one part".into(),
        ));
    }
    if parts
        .iter()
        .any(|p| !p.get("text").is_some_and(Value::is_string))
    {
        return Err(RpcErr(CONTENT_TYPE, "core takes text parts only".into()));
    }
    let text = store::text_of(&m);
    if text.trim().is_empty() {
        return Err(RpcErr(INVALID_PARAMS, "the message has no text".into()));
    }
    if text.len() > MAX_TEXT {
        return Err(RpcErr(
            INVALID_PARAMS,
            format!("the message is over {} KiB", MAX_TEXT >> 10),
        ));
    }
    // The ids reach core's mail and the task files: a safe alphabet only, so
    // none can carry a line break or a forged header.
    let mut mid = str_of(&m, "messageId").to_string();
    if mid.is_empty() && m.get("messageId").is_none() {
        mid = store::uuid4();
        m["messageId"] = json!(mid);
    } else if !wire_id_ok(&mid) {
        return Err(RpcErr(
            INVALID_PARAMS,
            "messageId must be 1-128 of A-Z a-z 0-9 . _ : -".into(),
        ));
    }
    let task_id = str_of(&m, "taskId").to_string();
    let ctx = str_of(&m, "contextId").to_string();
    if m.get("contextId").is_some() && !wire_id_ok(&ctx) {
        return Err(RpcErr(
            INVALID_PARAMS,
            "contextId must be 1-128 of A-Z a-z 0-9 . _ : -".into(),
        ));
    }
    let skill = match m.pointer("/metadata/skill").and_then(Value::as_str) {
        Some(s @ ("chat" | "handoff")) => s.to_string(),
        _ => String::new(),
    };
    // A PRODUCT NAMED is a run of its pipeline: a word, as a product's name
    // is, so it can name no place but a product's own.
    let product = match m.pointer("/metadata/product") {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(p)) if cel_pipeline::is_word(p) => p.clone(),
        Some(_) => {
            return Err(RpcErr(
                INVALID_PARAMS,
                "metadata.product names one product of the box, a word (a-z 0-9 _ -)".into(),
            ))
        }
    };
    let _l =
        store::lock().map_err(|e| RpcErr(INTERNAL, format!("cannot lock the task store: {e}")))?;
    let all = store::all_tasks();
    // THE SAME MESSAGE AGAIN (a retry after a lost answer) is the task it
    // made. One whose mail never went out (the service stopped between) is
    // mailed now; the mail's `via` keeps that to one mail.
    if let Some(t) = all
        .iter()
        .find(|t| t.peer == peer && t.message_ids.contains(&mid))
    {
        // a task that is a run mails nothing when it is made: the steward
        // starts its run
        let deliver = (t.state == store::SUBMITTED && t.product.is_empty()).then(|| {
            (
                "A message (sent again).".to_string(),
                text.clone(),
                mid.clone(),
            )
        });
        return Ok(Accepted {
            task: t.clone(),
            deliver,
        });
    }
    if !task_id.is_empty() {
        let mut t = store::load_task(&task_id)?
            .filter(|t| t.peer == peer)
            .ok_or_else(|| not_found(&task_id))?;
        if let Err(e) = runs::observe(&mut t) {
            eprintln!("cel a2a-serve: task {task_id}: its run could not be read now: {e}");
        }
        if store::terminal(&t.state) {
            return Err(RpcErr(
                UNSUPPORTED,
                format!(
                    "task {task_id} is {}: send without taskId (the same contextId) to start a new task",
                    store::plain(&t.state)
                ),
            ));
        }
        if !ctx.is_empty() && ctx != t.context_id {
            return Err(RpcErr(
                INVALID_PARAMS,
                "contextId is not this task's context".into(),
            ));
        }
        if !t.product.is_empty() {
            // A TASK THAT IS A RUN takes more words, mailed to core as any
            // task's are, and they move nothing: its state stays its run's,
            // which only its pipeline and the owner's own answers on its
            // cards move - a peer answers no card of the owner's.
            let run = match &t.run {
                Some(r) => format!("{} run {}", r.product, r.id),
                None => format!("a run of {} the steward has not started yet", t.product),
            };
            let mut what = format!(
                "More from them on a task that is {run}. A run moves by its pipeline and by the owner's own answers on its decision cards: these words answer none of them, and move nothing."
            );
            if t.state == store::INPUT_REQUIRED && !t.card.is_empty() {
                what.push_str(&format!(
                    "\nIt waits on the owner's decision card {}, which only he answers: \"{}\"",
                    t.card,
                    t.status_text.trim()
                ));
            }
            t.add_user_message(m);
            store::save_task(&t)?;
            return Ok(Accepted {
                task: t,
                deliver: Some((what, text, mid)),
            });
        }
        let what = if t.state == store::INPUT_REQUIRED {
            let mut w = format!(
                "Their answer to your question (the task was waiting on input): \"{}\"",
                t.status_text.trim()
            );
            if !t.card.is_empty() {
                w.push_str(&format!(
                    "\nIt answers the question you also filed as cel decide card {c}: withdraw that card (cel decide withdraw {c} --why \"answered through A2A\").",
                    c = t.card
                ));
                t.card.clear();
            }
            w
        } else {
            "More from them on a task you are working on.".to_string()
        };
        t.add_user_message(m);
        t.set_status(store::SUBMITTED, "");
        store::save_task(&t)?;
        return Ok(Accepted {
            task: t,
            deliver: Some((what, text, mid)),
        });
    }
    let ctx = if ctx.is_empty() {
        store::uuid4()
    } else {
        if all.iter().any(|t| t.context_id == ctx && t.peer != peer) {
            return Err(RpcErr(
                INVALID_PARAMS,
                "contextId belongs to another peer".into(),
            ));
        }
        ctx
    };
    let mut t = Task::new(&store::uuid4(), &ctx, peer, &skill);
    t.add_user_message(m);
    if !product.is_empty() {
        // A NEW TASK FOR A PRODUCT is recorded for the steward, which starts
        // its run (runs.rs); nothing is mailed. The workspace is the one the
        // config names now, the one core's tasks go to.
        let cfg = store::load_config()?;
        if cfg.workspace.is_empty() {
            return Err(RpcErr(
                INTERNAL,
                "no workspace is set for A2A (cel a2a on --workspace <w>), so no product's run can be started".into(),
            ));
        }
        t.product = product;
        t.workspace = cfg.workspace;
        // ONE AT A TIME: each run has the product's whole budget, so a peer
        // has one unfinished task for a product, as the owner's own ask has
        if let Some(o) = runs::open_sibling(&t, true) {
            return Err(RpcErr(UNSUPPORTED, runs::one_at_a_time(&o)));
        }
        t.set_status(
            store::SUBMITTED,
            &format!(
                "A run of {}'s pipeline: the steward starts it on its next pass.",
                t.product
            ),
        );
        store::save_task(&t)?;
        return Ok(Accepted {
            task: t,
            deliver: None,
        });
    }
    t.set_status(store::SUBMITTED, "");
    store::save_task(&t)?;
    let what = match skill.as_str() {
        "chat" => "A chat message.",
        "handoff" => "A task handed to you with a brief.",
        _ => "A new task.",
    };
    Ok(Accepted {
        task: t,
        deliver: Some((what.to_string(), text, mid)),
    })
}

/// Mails core, then records WORKING (or FAILED: core was not reached) -
/// unless the task moved on meanwhile (a cancel). A task that is a run
/// takes its state from its run, never from this mail.
fn deliver(task: &Task, d: &Delivery) {
    let r = mail::deliver(task, &d.0, &d.1, &d.2, &format!("a2a/{}/{}", task.id, d.2));
    if !task.product.is_empty() {
        if let Err(e) = r {
            eprintln!("cel a2a-serve: task {}: core was not mailed: {e}", task.id);
        }
        return;
    }
    let res = store::update(&task.id, |t| {
        if t.state == store::SUBMITTED {
            match &r {
                Ok(_) => t.set_status(store::WORKING, "With core: it answers on its own turn."),
                Err(e) => t.set_status(store::FAILED, &format!("Could not reach core: {e}")),
            }
        }
        Ok(())
    });
    if let Err(e) = res {
        eprintln!("cel a2a-serve: task {}: {e}", task.id);
    }
}

async fn send(
    srv: &Arc<Srv>,
    peer: &str,
    id: &Value,
    params: &Value,
    stream: bool,
) -> Result<Reply, RpcErr> {
    let (p, pr) = (peer.to_string(), params.clone());
    let acc = blocking(move || accept(&p, &pr))
        .await
        .ok_or_else(|| RpcErr(INTERNAL, "the task store failed".into()))??;
    let (task, context) = (acc.task.id.clone(), acc.task.context_id.clone());
    // THE TASK FIRST: a stream sends the task (SUBMITTED) before core is
    // mailed, so the peer holds the task id even if the mail fails; WORKING
    // (or FAILED) follows on the stream.
    if stream {
        let resp = sse(srv.clone(), id.clone(), acc.task.clone());
        if let Some(d) = acc.deliver {
            let t = acc.task;
            tokio::spawn(async move { blocking(move || deliver(&t, &d)).await });
        }
        return Ok(Reply {
            resp,
            task,
            context,
        });
    }
    if let Some(d) = acc.deliver {
        let t = acc.task.clone();
        blocking(move || deliver(&t, &d)).await;
    }
    let immediate = params
        .pointer("/configuration/returnImmediately")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let start = Instant::now();
    loop {
        let tid = task.clone();
        let t = blocking(move || runs::observed(&tid))
            .await
            .ok_or_else(|| RpcErr(INTERNAL, "the task store failed".into()))??
            .ok_or_else(|| not_found(&task))?;
        if immediate || store::ends_stream(&t.state) || start.elapsed() >= BLOCK_MAX {
            let resp = rpc_ok(id, json!({"task": t.wire(None)}));
            return Ok(Reply {
                resp,
                task,
                context,
            });
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

struct Channel(mpsc::Receiver<Bytes>);

impl hyper::body::Body for Channel {
    type Data = Bytes;
    type Error = Infallible;
    fn poll_frame(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Result<Frame<Bytes>, Infallible>>> {
        self.0.poll_recv(cx).map(|o| o.map(|b| Ok(Frame::data(b))))
    }
}

fn sse_event(id: &Value, result: Value) -> Bytes {
    Bytes::from(format!(
        "data: {}\n\n",
        json!({"jsonrpc": "2.0", "id": id, "result": result})
    ))
}

/// The task first, then each event recorded after it, with keepalives,
/// until the task ends or waits on the peer, or the peer goes.
fn sse(srv: Arc<Srv>, id: Value, first: Task) -> Response<Body> {
    let (tx, rx) = mpsc::channel::<Bytes>(16);
    tokio::spawn(async move {
        if tx
            .send(sse_event(&id, json!({"task": first.wire(None)})))
            .await
            .is_err()
        {
            return;
        }
        if store::ends_stream(&first.state) {
            return;
        }
        let mut last = first.seq();
        let mut alive = Instant::now();
        loop {
            tokio::time::sleep(POLL).await;
            if tx.is_closed() {
                return;
            }
            let tid = first.id.clone();
            if let Some(Ok(Some(t))) = blocking(move || runs::observed(&tid)).await {
                let mut end = false;
                for ev in t.events.iter().skip(last) {
                    if tx.send(sse_event(&id, ev.clone())).await.is_err() {
                        return;
                    }
                    end |= ev
                        .pointer("/statusUpdate/status/state")
                        .and_then(Value::as_str)
                        .is_some_and(store::ends_stream);
                }
                last = last.max(t.events.len());
                if end {
                    return;
                }
            }
            if alive.elapsed() >= srv.keepalive {
                if tx
                    .send(Bytes::from_static(b": keepalive\n\n"))
                    .await
                    .is_err()
                {
                    return;
                }
                alive = Instant::now();
            }
        }
    });
    let mut r = Response::new(Channel(rx).boxed());
    let h = r.headers_mut();
    h.insert("content-type", "text/event-stream".parse().expect("static"));
    h.insert("cache-control", "no-cache".parse().expect("static"));
    r
}

async fn load_own(peer: &str, params: &Value) -> Result<Task, RpcErr> {
    let tid = str_of(params, "id").to_string();
    if tid.is_empty() {
        return Err(RpcErr(INVALID_PARAMS, "params.id is required".into()));
    }
    let t2 = tid.clone();
    blocking(move || runs::observed(&t2))
        .await
        .ok_or_else(|| RpcErr(INTERNAL, "the task store failed".into()))??
        .filter(|t| t.peer == peer)
        .ok_or_else(|| not_found(&tid))
}

fn history_length(params: &Value) -> Option<usize> {
    params
        .get("historyLength")
        .and_then(Value::as_i64)
        .map(|n| n.max(0) as usize)
}

async fn get(peer: &str, id: &Value, params: &Value) -> Result<Reply, RpcErr> {
    let t = load_own(peer, params).await?;
    Ok(Reply {
        resp: rpc_ok(id, t.wire(history_length(params))),
        task: t.id,
        context: t.context_id,
    })
}

async fn subscribe(
    srv: &Arc<Srv>,
    peer: &str,
    id: &Value,
    params: &Value,
) -> Result<Reply, RpcErr> {
    let t = load_own(peer, params).await?;
    if store::terminal(&t.state) {
        return Err(RpcErr(
            UNSUPPORTED,
            format!(
                "task {} is {}: GetTask has its result",
                t.id,
                store::plain(&t.state)
            ),
        ));
    }
    let (task, context) = (t.id.clone(), t.context_id.clone());
    Ok(Reply {
        resp: sse(srv.clone(), id.clone(), t),
        task,
        context,
    })
}

fn cancel_locked(peer: &str, tid: &str) -> Result<Task, RpcErr> {
    let _l =
        store::lock().map_err(|e| RpcErr(INTERNAL, format!("cannot lock the task store: {e}")))?;
    let mut t = store::load_task(tid)?
        .filter(|t| t.peer == peer)
        .ok_or_else(|| not_found(tid))?;
    if let Err(e) = runs::observe(&mut t) {
        eprintln!("cel a2a-serve: task {tid}: its run could not be read now: {e}");
    }
    if store::terminal(&t.state) {
        return Err(RpcErr(
            NOT_CANCELABLE,
            format!(
                "task {tid} is {} and cannot be canceled",
                store::plain(&t.state)
            ),
        ));
    }
    // A RUN IS NOT A PEER'S TO END: it ends by its pipeline, or by the
    // owner's own answer on a card, and by nothing else - the owner's own
    // ask has no other way to end one either. The peer's cancel asks him,
    // once: the steward files his card (runs::start_runs), and the task
    // says he is asked, then what he chose.
    if t.run.is_some() {
        if runs::ask_to_stop(&mut t) {
            store::audit(json!({"by": peer, "verb": "cancel", "task": tid,
                "run": t.run.as_ref().map(|r| r.id.clone()), "decision": "owner-asked"}));
        }
        store::save_task(&t)?;
        return Ok(t);
    }
    t.set_status(store::CANCELED, &format!("Canceled by {peer}."));
    store::save_task(&t)?;
    Ok(t)
}

async fn cancel(peer: &str, id: &Value, params: &Value) -> Result<Reply, RpcErr> {
    let tid = str_of(params, "id").to_string();
    if tid.is_empty() {
        return Err(RpcErr(INVALID_PARAMS, "params.id is required".into()));
    }
    let p = peer.to_string();
    let t = blocking(move || {
        let t = cancel_locked(&p, &tid)?;
        // core was mailed only a task for core; a run not yet started is
        // simply never started
        if !t.product.is_empty() {
            return Ok(t);
        }
        let what = format!("CANCELED by {p}: stop work on it (a reply to it is refused now).");
        if let Err(e) = mail::deliver(&t, &what, "", "", &format!("a2a/{}/cancel", t.id)) {
            eprintln!(
                "cel a2a-serve: task {}: core was not told of the cancel: {e}",
                t.id
            );
        }
        Ok::<Task, RpcErr>(t)
    })
    .await
    .ok_or_else(|| RpcErr(INTERNAL, "the task store failed".into()))??;
    Ok(Reply {
        resp: rpc_ok(id, t.wire(None)),
        task: t.id,
        context: t.context_id,
    })
}

async fn list(peer: &str, id: &Value, params: &Value) -> Result<Reply, RpcErr> {
    let ctx = str_of(params, "contextId").to_string();
    let status = str_of(params, "status").to_string();
    let size = params
        .get("pageSize")
        .and_then(Value::as_i64)
        .unwrap_or(50)
        .clamp(1, 100) as usize;
    let hist = history_length(params).or(Some(0));
    let p = peer.to_string();
    let mut tasks: Vec<Task> = blocking(runs::all_observed)
        .await
        .unwrap_or_default()
        .into_iter()
        .filter(|t| t.peer == p)
        .filter(|t| ctx.is_empty() || t.context_id == ctx)
        .filter(|t| status.is_empty() || status == "TASK_STATE_UNSPECIFIED" || t.state == status)
        .collect();
    tasks.sort_by(|a, b| b.updated.cmp(&a.updated));
    let total = tasks.len();
    let page: Vec<Value> = tasks.iter().take(size).map(|t| t.wire(hist)).collect();
    let resp = rpc_ok(
        id,
        json!({"tasks": page, "nextPageToken": "", "pageSize": size, "totalSize": total}),
    );
    Ok(Reply {
        resp,
        task: String::new(),
        context: ctx,
    })
}

async fn serve_conn(
    srv: Arc<Srv>,
    permit: tokio::sync::OwnedSemaphorePermit,
    s: tokio::net::TcpStream,
    remote: SocketAddr,
) {
    let _permit = permit;
    let Ok(local) = s.local_addr() else { return };
    let svc = hyper::service::service_fn(move |req| {
        let srv = srv.clone();
        async move { Ok::<_, Infallible>(handle(srv, local, remote, req).await) }
    });
    let _ = hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(HEADER_TIMEOUT)
        .serve_connection(TokioIo::new(s), svc)
        .await;
}

async fn accept_loop(l: TcpListener, srv: Arc<Srv>, slots: Arc<Semaphore>) {
    loop {
        let Ok(permit) = slots.clone().acquire_owned().await else {
            return;
        };
        let Ok((s, remote)) = l.accept().await else {
            continue;
        };
        tokio::spawn(serve_conn(srv.clone(), permit, s, remote));
    }
}

/// Tasks whose mail never went out (a stop between recording and mailing)
/// are mailed when the service starts; `via` keeps each to one mail.
fn redeliver_pending() {
    for t in store::all_tasks() {
        // a task that is a run is the steward's to start, not core's mail
        if t.state != store::SUBMITTED || !t.product.is_empty() {
            continue;
        }
        let Some(m) = t
            .history
            .iter()
            .rev()
            .find(|m| str_of(m, "role") != "ROLE_AGENT")
        else {
            continue;
        };
        let d = (
            "A message (mailed after the A2A service restarted).".to_string(),
            store::text_of(m),
            str_of(m, "messageId").to_string(),
        );
        deliver(&t, &d);
    }
}

pub fn main(args: &[String]) -> i32 {
    if !args.is_empty() {
        eprintln!("usage: cel a2a-serve");
        return 2;
    }
    let cfg = match store::load_config() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("cel a2a-serve: {e}");
            return 1;
        }
    };
    let keepalive = std::env::var("CEL_A2A_KEEPALIVE_SECS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(15)
        .max(1);
    redeliver_pending();
    let srv = Arc::new(Srv {
        unauth: Mutex::new((0, 0, 0)),
        keepalive: Duration::from_secs(keepalive),
        peers_seen: Mutex::new(String::new()),
    });
    srv.tamper_check();
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("cel a2a-serve: {e}");
            return 1;
        }
    };
    rt.block_on(async move {
        let slots = Arc::new(Semaphore::new(MAX_CONNS));
        let lo = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), cfg.port);
        let l = match TcpListener::bind(lo).await {
            Ok(l) => l,
            Err(e) => {
                eprintln!("cel a2a-serve: cannot listen on {lo}: {e}");
                return 1;
            }
        };
        eprintln!("cel a2a-serve: listening on {lo}");
        let accept = tokio::spawn(accept_loop(l, srv.clone(), slots.clone()));
        if let Some(a) = cfg.listen.as_deref().filter(|a| !a.is_empty()) {
            match a.parse::<IpAddr>() {
                Ok(ip) if store::tailnet_ok(a) => {
                    let (srv, slots) = (srv.clone(), slots.clone());
                    let at = SocketAddr::new(ip, cfg.port);
                    tokio::spawn(async move {
                        loop {
                            match TcpListener::bind(at).await {
                                Ok(l) => {
                                    eprintln!("cel a2a-serve: listening on {at}");
                                    accept_loop(l, srv, slots).await;
                                    return;
                                }
                                Err(e) => {
                                    eprintln!("cel a2a-serve: cannot listen on {at} yet ({e}) - trying again in 30 s");
                                    tokio::time::sleep(RETRY_LISTEN).await;
                                }
                            }
                        }
                    });
                }
                _ => eprintln!(
                    "cel a2a-serve: refusing to listen on {a}: only a tailnet address (100.64.0.0/10, fd7a:115c:a1e0::/48) is served beside loopback"
                ),
            }
        }
        cel_sandbox::notify::sd_notify("READY=1");
        // The watchdog is fed only while the loopback accept loop lives.
        let mut t = tokio::time::interval(Duration::from_secs(15));
        loop {
            t.tick().await;
            if accept.is_finished() {
                eprintln!("cel a2a-serve: the accept loop ended - exiting so systemd restarts the unit");
                return 1;
            }
            cel_sandbox::notify::sd_notify("WATCHDOG=1");
            let _ = store::write_atomic(&store::heartbeat_path(), cel_sandbox::util::now().to_string().as_bytes());
            let s = srv.clone();
            blocking(move || s.tamper_check()).await;
        }
    })
}
