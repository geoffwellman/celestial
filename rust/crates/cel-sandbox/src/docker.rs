//! THE `local-docker` PROVIDER: the Docker Engine API over its unix socket
//! (`DOCKER_HOST=unix://…`, else `/var/run/docker.sock`), through hyper on a
//! tokio `UnixStream` - never the `docker` command.
//!
//! A sandbox is a container of the general image (`CEL_SANDBOX_IMAGE`, default
//! `cel-sandbox-base:local`, built from docker/sandbox-base/ and never pushed)
//! running `sleep infinity`, labelled `cel.sandbox`, `cel.owner` and
//! `cel.workspace`, on Docker's default bridge network. It is free, so
//! `cost` is 0.

use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper::body::Incoming;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::time::Duration;
use tokio::net::UnixStream;

use crate::provider::{
    check_path, deadline, Capabilities, Cost, Destroyed, ExecOut, Info, Keep, Link, Provider, Spec,
};
use crate::{bail, Error, Result};

pub const DEFAULT_IMAGE: &str = "cel-sandbox-base:local";
/// Output kept per stream from one exec.
const EXEC_OUT_MAX: usize = 4 << 20;
/// Raw multiplexed exec output kept: both streams plus their frame headers.
const RAW_MAX: usize = 2 * EXEC_OUT_MAX + (64 << 10);
/// Any other Engine answer (JSON, listings) is refused past this size.
const JSON_MAX: usize = 8 << 20;

pub struct LocalDocker {
    sock: PathBuf,
    image: String,
}

pub fn socket_path() -> PathBuf {
    match std::env::var("DOCKER_HOST") {
        Ok(h) if h.starts_with("unix://") => PathBuf::from(&h["unix://".len()..]),
        _ => PathBuf::from("/var/run/docker.sock"),
    }
}

/// Percent-encodes a query value.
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

fn state_word(s: &str) -> String {
    match s {
        "running" => "running".into(),
        "exited" | "created" => "stopped".into(),
        // On its way out: gone, as far as the reaper is concerned.
        "removing" => "destroying".into(),
        other => other.into(),
    }
}

/// Docker's own "No such image" (404) becomes the one thing to do about it:
/// the default image is built by `cel update`, never pulled.
fn no_image_refusal(image: &str, e: Error) -> Error {
    if e.0.contains("No such image") {
        Error::new(format!(
            "no image {image} here - run: cel update (builds {DEFAULT_IMAGE})"
        ))
    } else {
        e
    }
}

fn info_of(c: &Value) -> Info {
    let labels = &c["Labels"];
    Info {
        provider_id: c["Id"].as_str().unwrap_or_default().to_string(),
        cel_id: labels["cel.sandbox"].as_str().map(String::from),
        owner: labels["cel.owner"].as_str().map(String::from),
        state: state_word(c["State"].as_str().unwrap_or_default()),
        ends_at: None,
        native: None,
        // the listing's `ImageID`; a container's own inspect says `Image`
        image: c["ImageID"].as_str().map(String::from),
        lifetime_stop: false,
        idle_stop: false,
        started_at: None,
    }
}

/// One ustar archive holding one file, as Docker's archive endpoint wants it.
fn tar_one(name: &str, data: &[u8], mode: u32) -> Result<Vec<u8>> {
    let mut b = tar::Builder::new(Vec::new());
    let mut h = tar::Header::new_ustar();
    h.set_size(data.len() as u64);
    h.set_mode(mode);
    h.set_mtime(crate::util::now());
    h.set_entry_type(tar::EntryType::Regular);
    b.append_data(&mut h, name, data)?;
    Ok(b.into_inner()?)
}

/// The first regular file in a tar stream.
fn untar_one(tar_bytes: &[u8]) -> Result<Vec<u8>> {
    use std::io::Read;
    let mut a = tar::Archive::new(tar_bytes);
    for e in a.entries()? {
        let mut e = e?;
        if e.header().entry_type().is_file() {
            let mut v = Vec::new();
            e.read_to_end(&mut v)?;
            return Ok(v);
        }
    }
    bail!("the archive holds no regular file")
}

/// Splits Docker's multiplexed stream (8-byte frame headers) into stdout and
/// stderr, keeping at most EXEC_OUT_MAX of each.
fn demux(raw: &[u8]) -> (Vec<u8>, Vec<u8>) {
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let mut i = 0;
    while i + 8 <= raw.len() {
        let kind = raw[i];
        let n = u32::from_be_bytes([raw[i + 4], raw[i + 5], raw[i + 6], raw[i + 7]]) as usize;
        let end = (i + 8 + n).min(raw.len());
        let dst = if kind == 2 { &mut err } else { &mut out };
        let room = EXEC_OUT_MAX.saturating_sub(dst.len());
        dst.extend_from_slice(&raw[i + 8..end][..(end - i - 8).min(room)]);
        i = end;
    }
    (out, err)
}

/// Docker's multiplexed stream, read as it comes: stdout frames written to
/// `out`, stderr frames to `err`. Ends at the stream's end, or when `out`
/// is gone.
async fn demux_stream<R, O, E>(mut rd: R, mut out: O, mut err: E)
where
    R: tokio::io::AsyncRead + Unpin,
    O: tokio::io::AsyncWrite + Unpin,
    E: tokio::io::AsyncWrite + Unpin,
{
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut h = [0u8; 8];
    const BUF: usize = 16 << 10;
    let mut buf = vec![0u8; BUF];
    while rd.read_exact(&mut h).await.is_ok() {
        let mut left = u32::from_be_bytes([h[4], h[5], h[6], h[7]]) as usize;
        while left > 0 {
            let n = match rd.read(&mut buf[..left.min(BUF)]).await {
                Ok(0) | Err(_) => return,
                Ok(n) => n,
            };
            left -= n;
            if h[0] == 2 {
                // Nobody reading stderr loses only stderr.
                let _ = err.write_all(&buf[..n]).await;
            } else if out.write_all(&buf[..n]).await.is_err() || out.flush().await.is_err() {
                return;
            }
        }
    }
}

impl LocalDocker {
    pub fn open() -> LocalDocker {
        LocalDocker {
            sock: socket_path(),
            image: std::env::var("CEL_SANDBOX_IMAGE")
                .ok()
                .filter(|v| !v.is_empty())
                .unwrap_or_else(|| DEFAULT_IMAGE.into()),
        }
    }

    /// Connects and sends one request on a fresh connection, within `time`.
    async fn send(
        &self,
        method: &Method,
        path: &str,
        body: Option<(&str, Bytes)>,
        time: Duration,
    ) -> Result<Response<Incoming>> {
        let go = async {
            let stream = UnixStream::connect(&self.sock).await.map_err(|e| {
                Error(format!(
                    "cannot reach Docker at {}: {e}",
                    self.sock.display()
                ))
            })?;
            let (mut tx, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
                .await
                .map_err(|e| Error(format!("docker handshake: {e}")))?;
            tokio::spawn(conn);
            let mut req = Request::builder()
                .method(method.clone())
                .uri(path)
                .header("host", "docker");
            let body = match body {
                Some((ct, b)) => {
                    req = req.header("content-type", ct);
                    b
                }
                None => Bytes::new(),
            };
            let req = req
                .body(Full::new(body))
                .map_err(|e| Error(e.to_string()))?;
            tx.send_request(req)
                .await
                .map_err(|e| Error(format!("docker {method} {path}: {e}")))
        };
        match tokio::time::timeout(time, go).await {
            Ok(r) => r,
            Err(_) => bail!(
                "docker {method} {path}: no answer within {}s",
                time.as_secs()
            ),
        }
    }

    /// One request: its status and its whole body, at most `limit` bytes, all
    /// within the provider deadline - connect, send and read.
    async fn call(
        &self,
        method: Method,
        path: &str,
        body: Option<(&str, Bytes)>,
        limit: usize,
    ) -> Result<(StatusCode, Bytes)> {
        let time = deadline();
        let go = async {
            let resp = self.send(&method, path, body, time).await?;
            let status = resp.status();
            let bytes = Limited::new(resp.into_body(), limit)
                .collect()
                .await
                .map_err(|e| Error(format!("docker {method} {path}: {e} (limit {limit} bytes)")))?
                .to_bytes();
            Ok((status, bytes))
        };
        match tokio::time::timeout(time, go).await {
            Ok(r) => r,
            Err(_) => bail!(
                "docker {method} {path}: no answer within {}s",
                time.as_secs()
            ),
        }
    }

    async fn call_ok(
        &self,
        method: Method,
        path: &str,
        body: Option<(&str, Bytes)>,
        limit: usize,
    ) -> Result<Bytes> {
        let (st, b) = self.call(method, path, body, limit).await?;
        if !st.is_success() && st != StatusCode::NOT_MODIFIED {
            let msg = serde_json::from_slice::<Value>(&b)
                .ok()
                .and_then(|v| v["message"].as_str().map(String::from))
                .unwrap_or_else(|| String::from_utf8_lossy(&b).into_owned());
            bail!("{} ({})", msg.trim(), st.as_u16());
        }
        Ok(b)
    }

    async fn json(&self, method: Method, path: &str, body: Value) -> Result<Value> {
        let b = self
            .call_ok(
                method,
                path,
                Some(("application/json", Bytes::from(body.to_string()))),
                JSON_MAX,
            )
            .await?;
        if b.is_empty() {
            return Ok(Value::Null);
        }
        Ok(serde_json::from_slice(&b)?)
    }

    async fn listing(&self, label: &str) -> Result<Vec<Info>> {
        let filters = json!({ "label": [label] }).to_string();
        let b = self
            .call_ok(
                Method::GET,
                &format!("/containers/json?all=1&filters={}", q(&filters)),
                None,
                JSON_MAX,
            )
            .await?;
        let v: Value = serde_json::from_slice(&b)?;
        Ok(v.as_array()
            .map(|a| a.iter().map(info_of).collect())
            .unwrap_or_default())
    }

    /// Kills a timed-out exec's process and its children inside the container
    /// (the wrapper in `exec` recorded its pid).
    async fn kill_exec(&self, pid: &str, tag: &str) {
        let script =
            format!("p=$(cat /tmp/.cel-exec-{tag}) && pkill -KILL -P \"$p\"; kill -KILL \"$p\"");
        let Ok(v) = self
            .json(
                Method::POST,
                &format!("/containers/{}/exec", q(pid)),
                json!({ "Cmd": ["sh", "-c", script] }),
            )
            .await
        else {
            return;
        };
        if let Some(eid) = v["Id"].as_str() {
            let _ = self
                .call(
                    Method::POST,
                    &format!("/exec/{eid}/start"),
                    Some((
                        "application/json",
                        Bytes::from(json!({"Detach": true}).to_string()),
                    )),
                    JSON_MAX,
                )
                .await;
        }
    }

    /// Runs argv to completion (or `timeout`), keeping at most EXEC_OUT_MAX of
    /// each stream and draining the rest. `tag` names the pid file.
    async fn run(
        &self,
        pid: &str,
        argv: &[String],
        workdir: &str,
        timeout: Duration,
        tag: Option<&str>,
    ) -> Result<ExecOut> {
        check_path(workdir)?;
        let mut cmd: Vec<String> = Vec::new();
        if let Some(tag) = tag {
            cmd.extend([
                "sh".into(),
                "-c".into(),
                format!("echo $$ >/tmp/.cel-exec-{tag}; exec \"$@\""),
                "cel-exec".into(),
            ]);
        }
        cmd.extend(argv.iter().cloned());
        let v = self
            .json(
                Method::POST,
                &format!("/containers/{}/exec", q(pid)),
                json!({ "AttachStdout": true, "AttachStderr": true, "Cmd": cmd, "WorkingDir": workdir }),
            )
            .await?;
        let eid = v["Id"]
            .as_str()
            .ok_or_else(|| Error::new("docker exec returned no Id"))?
            .to_string();
        let start_path = format!("/exec/{eid}/start");
        let stream = async {
            let resp = self
                .send(
                    &Method::POST,
                    &start_path,
                    Some((
                        "application/json",
                        Bytes::from(json!({"Detach": false, "Tty": false}).to_string()),
                    )),
                    deadline(),
                )
                .await?;
            if !resp.status().is_success() {
                bail!("docker exec start: {}", resp.status().as_u16());
            }
            let mut body = resp.into_body();
            let mut raw: Vec<u8> = Vec::new();
            while let Some(f) = body.frame().await {
                let f = f.map_err(|e| Error(format!("docker exec stream: {e}")))?;
                if let Some(d) = f.data_ref() {
                    let room = RAW_MAX.saturating_sub(raw.len());
                    raw.extend_from_slice(&d[..d.len().min(room)]);
                }
            }
            Ok::<_, Error>(raw)
        };
        let raw = match tokio::time::timeout(timeout, stream).await {
            Ok(r) => r?,
            Err(_) => {
                if let Some(tag) = tag {
                    self.kill_exec(pid, tag).await;
                }
                bail!(
                    "command ran past its {}s timeout and was killed",
                    timeout.as_secs()
                )
            }
        };
        let (out, err) = demux(&raw);
        let b = self
            .call_ok(Method::GET, &format!("/exec/{eid}/json"), None, JSON_MAX)
            .await?;
        let st: Value = serde_json::from_slice(&b)?;
        Ok(ExecOut {
            exit: st["ExitCode"].as_i64().unwrap_or(-1),
            stdout: String::from_utf8_lossy(&out).into_owned(),
            stderr: String::from_utf8_lossy(&err).into_owned(),
        })
    }

    /// An exec's stream, hijacked: `Upgrade: tcp` turns the connection into
    /// the exec's own bytes, both ways (multiplexed out of Docker when it has
    /// no terminal).
    async fn hijack(&self, eid: &str, tty: bool) -> Result<hyper::upgrade::Upgraded> {
        let start = async {
            let stream = UnixStream::connect(&self.sock).await.map_err(|e| {
                Error(format!(
                    "cannot reach Docker at {}: {e}",
                    self.sock.display()
                ))
            })?;
            let (mut tx, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
                .await
                .map_err(|e| Error(format!("docker handshake: {e}")))?;
            tokio::spawn(conn.with_upgrades());
            let req = Request::builder()
                .method(Method::POST)
                .uri(format!("/exec/{eid}/start"))
                .header("host", "docker")
                .header("content-type", "application/json")
                .header("connection", "Upgrade")
                .header("upgrade", "tcp")
                .body(Full::new(Bytes::from(
                    json!({"Detach": false, "Tty": tty}).to_string(),
                )))
                .map_err(|e| Error(e.to_string()))?;
            let resp = tx
                .send_request(req)
                .await
                .map_err(|e| Error(format!("docker exec start: {e}")))?;
            if resp.status() != StatusCode::SWITCHING_PROTOCOLS {
                bail!("docker exec start: {} (no stream)", resp.status().as_u16());
            }
            hyper::upgrade::on(resp)
                .await
                .map_err(|e| Error(format!("docker exec stream: {e}")))
        };
        match tokio::time::timeout(deadline(), start).await {
            Ok(r) => r,
            Err(_) => bail!(
                "docker exec start: no answer within {}s",
                deadline().as_secs()
            ),
        }
    }
}

impl Provider for LocalDocker {
    fn name(&self) -> &'static str {
        "local-docker"
    }
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            attach: true,
            billed: false,
            stop_resume: true,
        }
    }

    async fn create(&self, spec: &Spec) -> Result<String> {
        let image = spec.image.clone().unwrap_or_else(|| self.image.clone());
        let mem: u64 = 4 << 30;
        let env: Vec<String> = spec.env.iter().map(|(k, v)| format!("{k}={v}")).collect();
        // No host folder is mounted; the network is Docker's default bridge
        // (docs/sandboxes.md "Network").
        let body = json!({
            "Image": image,
            "Cmd": ["sleep", "infinity"],
            "WorkingDir": "/cel",
            "Env": env,
            "Labels": {
                "cel.sandbox": spec.id,
                "cel.owner": spec.owner,
                "cel.workspace": spec.workspace,
            },
            "HostConfig": {
                "NetworkMode": "bridge",
                "Init": true,
                "Memory": mem,
                "MemorySwap": mem,
                "PidsLimit": 4096,
                "CapDrop": ["ALL"],
                "SecurityOpt": ["no-new-privileges"],
            },
        });
        let v = self
            .json(
                Method::POST,
                &format!("/containers/create?name=cel-{}", q(&spec.id)),
                body,
            )
            .await
            .map_err(|e| no_image_refusal(&image, e))?;
        let id = v["Id"]
            .as_str()
            .ok_or_else(|| Error::new("docker create returned no Id"))?
            .to_string();
        if let Err(e) = self
            .call_ok(
                Method::POST,
                &format!("/containers/{id}/start"),
                None,
                JSON_MAX,
            )
            .await
        {
            // A container made but never started is removed here, so a failed
            // create leaves nothing behind; if even this fails, the reaper
            // finds it as a leftover of the receipt create handed it.
            let _ = self
                .call(
                    Method::DELETE,
                    &format!("/containers/{id}?force=1&v=1"),
                    None,
                    JSON_MAX,
                )
                .await;
            bail!("start: {e}");
        }
        Ok(id)
    }

    async fn resolve(&self, cel_id: &str) -> Result<Option<Info>> {
        Ok(self
            .listing(&format!("cel.sandbox={cel_id}"))
            .await?
            .into_iter()
            .next())
    }

    async fn status(&self, pid: &str) -> Result<Info> {
        let b = self
            .call_ok(
                Method::GET,
                &format!("/containers/{}/json", q(pid)),
                None,
                JSON_MAX,
            )
            .await?;
        let v: Value = serde_json::from_slice(&b)?;
        let labels = &v["Config"]["Labels"];
        Ok(Info {
            provider_id: v["Id"].as_str().unwrap_or(pid).to_string(),
            cel_id: labels["cel.sandbox"].as_str().map(String::from),
            owner: labels["cel.owner"].as_str().map(String::from),
            state: state_word(v["State"]["Status"].as_str().unwrap_or_default()),
            ends_at: None,
            native: None,
            image: v["Image"].as_str().map(String::from),
            lifetime_stop: false,
            idle_stop: false,
            started_at: None,
        })
    }

    async fn list(&self) -> Result<Vec<Info>> {
        self.listing("cel.sandbox").await
    }

    async fn exec(
        &self,
        pid: &str,
        argv: &[String],
        workdir: &str,
        timeout: Duration,
    ) -> Result<ExecOut> {
        let tag = crate::util::random_hex(6)?;
        self.run(pid, argv, workdir, timeout, Some(&tag)).await
    }

    async fn attach(&self, pid: &str, argv: &[String], workdir: &str) -> Result<i64> {
        check_path(workdir)?;
        let term = std::env::var("TERM")
            .ok()
            .filter(|t| !t.is_empty())
            .unwrap_or_else(|| "xterm-256color".into());
        let v = self
            .json(
                Method::POST,
                &format!("/containers/{}/exec", q(pid)),
                json!({ "AttachStdin": true, "AttachStdout": true, "AttachStderr": true, "Tty": true,
                        "Cmd": argv, "WorkingDir": workdir, "Env": [format!("TERM={term}")] }),
            )
            .await?;
        let eid = v["Id"]
            .as_str()
            .ok_or_else(|| Error::new("docker exec returned no Id"))?
            .to_string();
        let up = self.hijack(&eid, true).await?;
        let (rd, mut wr) = tokio::io::split(TokioIo::new(up));
        let raw = crate::tty::raw();
        // The sandbox's output reaches this terminal unchanged.
        let out = crate::tty::pass_through(rd, tokio::io::stdout());
        // stdin running dry ends nothing: the stream is left open (Docker
        // ends a terminal whose client half-closes it) until the program ends.
        let inp = async {
            let mut si = tokio::io::stdin();
            let _ = tokio::io::copy(&mut si, &mut wr).await;
            std::future::pending::<()>().await
        };
        let sizes = async {
            let mut last = None;
            loop {
                let now = crate::tty::size();
                if now != last {
                    if let Some(s) = now {
                        let _ = self
                            .call(
                                Method::POST,
                                &format!("/exec/{eid}/resize?h={}&w={}", s.rows, s.cols),
                                None,
                                JSON_MAX,
                            )
                            .await;
                    }
                    last = now;
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
        };
        tokio::select! {
            _ = out => {}
            _ = inp => {}
            _ = sizes => {}
        }
        drop(raw);
        let b = self
            .call_ok(Method::GET, &format!("/exec/{eid}/json"), None, JSON_MAX)
            .await?;
        let st: Value = serde_json::from_slice(&b)?;
        Ok(st["ExitCode"].as_i64().unwrap_or(-1))
    }

    /// An exec with no terminal, its stream hijacked: stdin raw one way, the
    /// multiplexed stdout and stderr split the other.
    async fn link(&self, pid: &str, argv: &[String], workdir: &str) -> Result<Link> {
        check_path(workdir)?;
        let v = self
            .json(
                Method::POST,
                &format!("/containers/{}/exec", q(pid)),
                json!({ "AttachStdin": true, "AttachStdout": true, "AttachStderr": true, "Tty": false,
                        "Cmd": argv, "WorkingDir": workdir }),
            )
            .await?;
        let eid = v["Id"]
            .as_str()
            .ok_or_else(|| Error::new("docker exec returned no Id"))?
            .to_string();
        let up = self.hijack(&eid, false).await?;
        let (rd, wr) = tokio::io::split(TokioIo::new(up));
        let (out, read) = tokio::io::duplex(64 << 10);
        let (err, err_rd) = tokio::io::duplex(16 << 10);
        let task = tokio::spawn(demux_stream(rd, out, err));
        Ok(Link {
            read: Box::new(read),
            write: Box::new(wr),
            err: Box::new(err_rd),
            keep: Keep::Task(task.abort_handle()),
        })
    }

    async fn put(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()> {
        check_path(path)?;
        let (dir, name) = path.rsplit_once('/').unwrap_or(("", path));
        let dir = if dir.is_empty() { "/" } else { dir };
        let mk = self
            .run(
                pid,
                &["mkdir".into(), "-p".into(), dir.into()],
                "/",
                deadline(),
                None,
            )
            .await?;
        if mk.exit != 0 {
            bail!("cannot make {dir}: {}", mk.stderr.trim());
        }
        let tar = tar_one(name, data, mode)?;
        self.call_ok(
            Method::PUT,
            // copyUIDGID: the file belongs to the container's own user, as
            // if it had written it (a 0600 file is still readable inside).
            &format!(
                "/containers/{}/archive?path={}&copyUIDGID=1",
                q(pid),
                q(dir)
            ),
            Some(("application/x-tar", Bytes::from(tar))),
            JSON_MAX,
        )
        .await?;
        Ok(())
    }

    async fn get(&self, pid: &str, path: &str, max: u64) -> Result<Option<Vec<u8>>> {
        check_path(path)?;
        let at = format!("/containers/{}/archive?path={}", q(pid), q(path));
        // The size first, from the stat header, so nothing over `max` is read.
        let resp = self.send(&Method::HEAD, &at, None, deadline()).await?;
        // 404: no such path (the container answered the calls before this).
        if resp.status().as_u16() == 404 {
            return Ok(None);
        }
        if !resp.status().is_success() {
            bail!(
                "cannot read {path} in the sandbox ({})",
                resp.status().as_u16()
            );
        }
        let size = resp
            .headers()
            .get("x-docker-container-path-stat")
            .and_then(|v| base64_decode(v.as_bytes()))
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .and_then(|v| v["size"].as_u64())
            .ok_or_else(|| Error(format!("docker did not say how large {path} is")))?;
        if size > max {
            bail!("{path} is {size} bytes, over the {max} byte limit");
        }
        // The tar around one file adds headers and padding: 64 KiB is ample.
        let b = self
            .call_ok(
                Method::GET,
                &at,
                None,
                (max as usize).saturating_add(64 << 10),
            )
            .await?;
        untar_one(&b).map(Some)
    }

    async fn stop(&self, pid: &str) -> Result<()> {
        self.call_ok(
            Method::POST,
            &format!("/containers/{}/stop?t=5", q(pid)),
            None,
            JSON_MAX,
        )
        .await?;
        Ok(())
    }

    async fn resume(&self, pid: &str) -> Result<()> {
        self.call_ok(
            Method::POST,
            &format!("/containers/{}/start", q(pid)),
            None,
            JSON_MAX,
        )
        .await?;
        Ok(())
    }

    async fn destroy(&self, pid: &str) -> Result<Destroyed> {
        let (st, b) = self
            .call(
                Method::DELETE,
                &format!("/containers/{}?force=1&v=1", q(pid)),
                None,
                JSON_MAX,
            )
            .await?;
        if st.is_success() || st == StatusCode::NOT_FOUND {
            return Ok(Destroyed::Done);
        }
        // "removal of container ... is already in progress".
        if st == StatusCode::CONFLICT {
            return Ok(Destroyed::Pending);
        }
        bail!("{} ({})", String::from_utf8_lossy(&b).trim(), st.as_u16())
    }

    async fn cost(&self, _pid: &str) -> Result<Cost> {
        Ok(Cost::default())
    }
}

/// Standard base64 (Docker's stat header), padding optional.
pub(crate) fn base64_decode(s: &[u8]) -> Option<Vec<u8>> {
    let val = |c: u8| -> Option<u32> {
        Some(match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        } as u32)
    };
    let s: Vec<u8> = s.iter().copied().filter(|&c| c != b'=').collect();
    let mut out = Vec::with_capacity(s.len() * 3 / 4);
    for chunk in s.chunks(4) {
        let mut n = 0u32;
        for (i, &c) in chunk.iter().enumerate() {
            n |= val(c)? << (18 - 6 * i);
        }
        let bytes = [(n >> 16) as u8, (n >> 8) as u8, n as u8];
        out.extend_from_slice(&bytes[..chunk.len().saturating_sub(1)]);
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn demux_splits_and_tolerates_a_short_tail() {
        let mut raw = vec![1, 0, 0, 0, 0, 0, 0, 2, b'h', b'i'];
        raw.extend([2, 0, 0, 0, 0, 0, 0, 1, b'!']);
        raw.extend([1, 0, 0, 0, 0, 0, 0, 9, b'x']);
        let (o, e) = demux(&raw);
        assert_eq!(o, b"hix");
        assert_eq!(e, b"!");
    }

    #[test]
    fn tar_round_trip() {
        let t = tar_one("f.txt", b"data", 0o644).unwrap();
        assert_eq!(untar_one(&t).unwrap(), b"data");
    }

    #[test]
    fn a_missing_image_names_the_command_that_builds_it() {
        let e = no_image_refusal(
            DEFAULT_IMAGE,
            Error::new("No such image: cel-sandbox-base:local (404)"),
        );
        assert_eq!(
            e.0,
            "no image cel-sandbox-base:local here - run: cel update (builds cel-sandbox-base:local)"
        );
        let other = no_image_refusal(DEFAULT_IMAGE, Error::new("Conflict (409)"));
        assert_eq!(other.0, "Conflict (409)");
    }

    #[test]
    fn query_encoding() {
        assert_eq!(q(r#"{"a":["b=c"]}"#), "%7B%22a%22%3A%5B%22b%3Dc%22%5D%7D");
    }

    #[test]
    fn base64_of_a_stat_header() {
        assert_eq!(
            base64_decode(b"eyJzaXplIjo1fQ==").unwrap(),
            br#"{"size":5}"#
        );
        assert_eq!(base64_decode(b"YWI").unwrap(), b"ab");
        assert!(base64_decode(b"!!").is_none());
    }
}
