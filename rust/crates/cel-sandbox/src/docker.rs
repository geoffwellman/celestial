//! THE `local-docker` PROVIDER: the Docker Engine API over its unix socket
//! (`DOCKER_HOST=unix://…`, else `/var/run/docker.sock`), through hyper on a
//! tokio `UnixStream` - never the `docker` command.
//!
//! A sandbox is a container of the general image (`CEL_SANDBOX_IMAGE`, default
//! `cel-sandbox-base:local`, built from docker/sandbox-base/ and never pushed)
//! running `sleep infinity`, labelled `cel.sandbox`, `cel.owner` and
//! `cel.workspace`, with no network: a sandbox must never open a connection
//! into the host. It is free, so `cost` is 0.

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::{Method, Request, StatusCode};
use hyper_util::rt::TokioIo;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::time::Duration;
use tokio::net::UnixStream;

use crate::provider::{check_path, Capabilities, ExecOut, Info, Provider, Spec};
use crate::{bail, Error, Result};

pub const DEFAULT_IMAGE: &str = "cel-sandbox-base:local";
/// Output kept per stream from one exec.
const EXEC_OUT_MAX: usize = 4 << 20;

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
        other => other.into(),
    }
}

fn info_of(c: &Value) -> Info {
    let labels = &c["Labels"];
    Info {
        provider_id: c["Id"].as_str().unwrap_or_default().to_string(),
        cel_id: labels["cel.sandbox"].as_str().map(String::from),
        owner: labels["cel.owner"].as_str().map(String::from),
        state: state_word(c["State"].as_str().unwrap_or_default()),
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

    /// One request on a fresh connection; the status and the whole body.
    async fn call(
        &self,
        method: Method,
        path: &str,
        body: Option<(&str, Bytes)>,
    ) -> Result<(StatusCode, Bytes)> {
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
        let resp = tx
            .send_request(req)
            .await
            .map_err(|e| Error(format!("docker {method} {path}: {e}")))?;
        let status = resp.status();
        let bytes = resp
            .into_body()
            .collect()
            .await
            .map_err(|e| Error(format!("docker {method} {path}: {e}")))?
            .to_bytes();
        Ok((status, bytes))
    }

    async fn call_ok(
        &self,
        method: Method,
        path: &str,
        body: Option<(&str, Bytes)>,
    ) -> Result<Bytes> {
        let (st, b) = self.call(method.clone(), path, body).await?;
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
            )
            .await?;
        let v: Value = serde_json::from_slice(&b)?;
        Ok(v.as_array()
            .map(|a| a.iter().map(info_of).collect())
            .unwrap_or_default())
    }
}

impl Provider for LocalDocker {
    fn name(&self) -> &'static str {
        "local-docker"
    }
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            attach: false,
            billed: false,
            stop_resume: true,
        }
    }

    async fn create(&self, spec: &Spec) -> Result<String> {
        let image = spec.image.clone().unwrap_or_else(|| self.image.clone());
        let body = json!({
            "Image": image,
            "Cmd": ["sleep", "infinity"],
            "WorkingDir": "/cel",
            "Labels": {
                "cel.sandbox": spec.id,
                "cel.owner": spec.owner,
                "cel.workspace": spec.workspace,
            },
            "HostConfig": {
                "NetworkMode": "none",
                "Init": true,
                "Memory": 4u64 << 30,
                "PidsLimit": 4096,
                "SecurityOpt": ["no-new-privileges"],
            },
        });
        let v = self
            .json(
                Method::POST,
                &format!("/containers/create?name=cel-{}", q(&spec.id)),
                body,
            )
            .await?;
        let id = v["Id"]
            .as_str()
            .ok_or_else(|| Error::new("docker create returned no Id"))?
            .to_string();
        self.call_ok(Method::POST, &format!("/containers/{id}/start"), None)
            .await?;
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
            .call_ok(Method::GET, &format!("/containers/{}/json", q(pid)), None)
            .await?;
        let v: Value = serde_json::from_slice(&b)?;
        let labels = &v["Config"]["Labels"];
        Ok(Info {
            provider_id: v["Id"].as_str().unwrap_or(pid).to_string(),
            cel_id: labels["cel.sandbox"].as_str().map(String::from),
            owner: labels["cel.owner"].as_str().map(String::from),
            state: state_word(v["State"]["Status"].as_str().unwrap_or_default()),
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
        check_path(workdir)?;
        let v = self
            .json(
                Method::POST,
                &format!("/containers/{}/exec", q(pid)),
                json!({ "AttachStdout": true, "AttachStderr": true, "Cmd": argv, "WorkingDir": workdir }),
            )
            .await?;
        let eid = v["Id"]
            .as_str()
            .ok_or_else(|| Error::new("docker exec returned no Id"))?
            .to_string();
        let start_path = format!("/exec/{eid}/start");
        let start = self.call_ok(
            Method::POST,
            &start_path,
            Some((
                "application/json",
                Bytes::from(json!({"Detach": false, "Tty": false}).to_string()),
            )),
        );
        let raw = match tokio::time::timeout(timeout, start).await {
            Ok(r) => r?,
            Err(_) => bail!("command ran past its {}s timeout", timeout.as_secs()),
        };
        let (out, err) = demux(&raw);
        let b = self
            .call_ok(Method::GET, &format!("/exec/{eid}/json"), None)
            .await?;
        let st: Value = serde_json::from_slice(&b)?;
        Ok(ExecOut {
            exit: st["ExitCode"].as_i64().unwrap_or(-1),
            stdout: String::from_utf8_lossy(&out).into_owned(),
            stderr: String::from_utf8_lossy(&err).into_owned(),
        })
    }

    async fn put(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()> {
        check_path(path)?;
        let (dir, name) = path.rsplit_once('/').unwrap_or(("", path));
        let dir = if dir.is_empty() { "/" } else { dir };
        let mk = self
            .exec(
                pid,
                &["mkdir".into(), "-p".into(), dir.into()],
                "/",
                crate::provider::deadline(),
            )
            .await?;
        if mk.exit != 0 {
            bail!("cannot make {dir}: {}", mk.stderr.trim());
        }
        let tar = tar_one(name, data, mode)?;
        self.call_ok(
            Method::PUT,
            &format!("/containers/{}/archive?path={}", q(pid), q(dir)),
            Some(("application/x-tar", Bytes::from(tar))),
        )
        .await?;
        Ok(())
    }

    async fn get(&self, pid: &str, path: &str) -> Result<Vec<u8>> {
        check_path(path)?;
        let b = self
            .call_ok(
                Method::GET,
                &format!("/containers/{}/archive?path={}", q(pid), q(path)),
                None,
            )
            .await?;
        untar_one(&b)
    }

    async fn stop(&self, pid: &str) -> Result<()> {
        self.call_ok(
            Method::POST,
            &format!("/containers/{}/stop?t=5", q(pid)),
            None,
        )
        .await?;
        Ok(())
    }

    async fn resume(&self, pid: &str) -> Result<()> {
        self.call_ok(Method::POST, &format!("/containers/{}/start", q(pid)), None)
            .await?;
        Ok(())
    }

    async fn destroy(&self, pid: &str) -> Result<()> {
        let (st, b) = self
            .call(
                Method::DELETE,
                &format!("/containers/{}?force=1&v=1", q(pid)),
                None,
            )
            .await?;
        if st.is_success() || st == StatusCode::NOT_FOUND {
            return Ok(());
        }
        bail!("{} ({})", String::from_utf8_lossy(&b).trim(), st.as_u16())
    }

    async fn cost(&self, _pid: &str) -> Result<f64> {
        Ok(0.0)
    }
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
    fn query_encoding() {
        assert_eq!(q(r#"{"a":["b=c"]}"#), "%7B%22a%22%3A%5B%22b%3Dc%22%5D%7D");
    }
}
