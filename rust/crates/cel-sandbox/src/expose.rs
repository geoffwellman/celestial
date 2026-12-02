//! `cel sandbox expose status|print`: publishing the model proxy for remote
//! sandboxes on the box's Tailscale funnel (docs/sandboxes.md "Model access
//! on Daytona"). Neither changes anything: `print` says what the owner runs,
//! `status` reads tailscale's funnel config and probes the public URL. One
//! JSON object on stdout; a refusal one line on stderr and exit 1.
//!
//! The funnel strips its mount point before it proxies and joins what is
//! left to the target's own path (tailscale v1.104, ipn/ipnlocal/serve.go:
//! `serveWebHandler`'s `http.StripPrefix`, then `reverseProxy`'s `SetURL`).
//! So the mount `<prefix>` is published to `http://<proxy address><prefix>`:
//! the proxy then sees the prefix, which tells it the request came by the
//! funnel, whose local proxy set X-Forwarded-For (cel-proxy, THE GATE).
//!
//! `tailscale` is `CEL_TAILSCALE` (default: on PATH); curl is
//! `CEL_SANDBOX_CURL`, as for the Daytona API.

use serde_json::{json, Value};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::AsyncReadExt;

use crate::{boxconfig, Result};

/// Where the model proxy listens unless `CEL_SANDBOX_PROXY_ADDR` says.
pub const PROXY_ADDR: &str = "127.0.0.1:8318";
/// The funnel port the proxy is published on (funnel allows 443, 8443, 10000).
const FUNNEL_PORT: u16 = 443;
/// The host printed when neither the config nor tailscale names one.
const PLACEHOLDER_HOST: &str = "<host>.<tailnet>.ts.net";
const TAILSCALE_DEADLINE: Duration = Duration::from_secs(10);
const PROBE_DEADLINE: Duration = Duration::from_secs(10);
/// The most output read from tailscale or curl.
const OUT_MAX: u64 = 1 << 20;

/// The proxy's listening address: `CEL_SANDBOX_PROXY_ADDR`, else PROXY_ADDR.
pub fn proxy_addr() -> String {
    std::env::var("CEL_SANDBOX_PROXY_ADDR")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| PROXY_ADDR.into())
}

/// The command that publishes `prefix` on the funnel to the proxy.
pub fn publish_command(prefix: &str, addr: &str) -> String {
    format!("tailscale funnel --bg --https={FUNNEL_PORT} --set-path={prefix} http://{addr}{prefix}")
}

/// The command that takes it off again (that mount only).
pub fn undo_command(prefix: &str) -> String {
    format!("tailscale funnel --https={FUNNEL_PORT} --set-path={prefix} off")
}

pub fn main(args: &[String]) -> i32 {
    let op = match args {
        [op] if op == "status" || op == "print" => op.as_str(),
        _ => {
            eprintln!("usage: cel sandbox expose status|print");
            return 2;
        }
    };
    let rt = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("cel sandbox expose: {e}");
            return 1;
        }
    };
    let res = rt.block_on(async {
        if op == "print" {
            print().await.map(|v| (v, 0))
        } else {
            status().await
        }
    });
    match res {
        Ok((v, code)) => {
            println!("{v}");
            code
        }
        Err(e) => {
            eprintln!("cel sandbox expose {op}: {e}");
            1
        }
    }
}

fn tailscale() -> String {
    std::env::var("CEL_TAILSCALE")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "tailscale".into())
}

async fn print() -> Result<Value> {
    let prefix = boxconfig::proxy_public_prefix()?;
    let addr = proxy_addr();
    let (url, from) = match boxconfig::proxy_public_url()? {
        Some(u) => (u, "config"),
        None => match dns_name().await {
            Some(h) => (format!("https://{h}{prefix}"), "tailscale"),
            None => (format!("https://{PLACEHOLDER_HOST}{prefix}"), "placeholder"),
        },
    };
    let host = boxconfig::url_host(&url).unwrap_or_else(|| PLACEHOLDER_HOST.into());
    Ok(json!({
        "prefix": prefix,
        "proxy": addr,
        "host": host,
        "host_from": from,
        "publish": [publish_command(&prefix, &addr)],
        "config_file": boxconfig::path().display().to_string(),
        "config": ["sandbox:", format!("  proxy_public_url: {url}")],
        "check": ["cel sandbox expose status"],
        "undo": [undo_command(&prefix)],
        "undo_config": "remove proxy_public_url from the sandbox: section of the config file",
        "notes": [
            format!("Funnel is per port: once it is on for port {FUNNEL_PORT} of this host, every path served there is public. If that port serves something meant for the tailnet only, publish on --https=8443 or --https=10000 instead and put the port in the URL."),
            format!("The target keeps the prefix: the funnel strips its mount and joins the rest to the target's path, so the proxy sees {prefix}/... and knows the request came by the funnel."),
            "If tailscale says access denied, run the command with sudo, or once: sudo tailscale set --operator=$USER".to_string(),
            "Remote sandboxes reach models only while this host is up.".to_string(),
        ],
    }))
}

/// This node's MagicDNS name from `tailscale status --json`, without the
/// trailing dot; None when tailscale cannot say.
async fn dns_name() -> Option<String> {
    let out = run(&tailscale(), &["status", "--json"], TAILSCALE_DEADLINE)
        .await
        .ok()?;
    let v: Value = serde_json::from_slice(&out).ok()?;
    let h = v["Self"]["DNSName"].as_str()?.trim_end_matches('.');
    (!h.is_empty()).then(|| h.to_string())
}

/// A funnel mount of the prefix: on which host:port, to which target, and
/// whether funnel (not only the tailnet) is on there.
#[derive(Debug, PartialEq)]
pub struct Mount {
    pub host_port: String,
    pub target: String,
    pub funnel: bool,
}

/// The mount of `prefix` (or `prefix/`) in `tailscale funnel status --json`.
pub fn find_mount(st: &Value, prefix: &str) -> Option<Mount> {
    let slash = format!("{prefix}/");
    st["Web"].as_object()?.iter().find_map(|(hp, w)| {
        let h = w["Handlers"]
            .get(prefix)
            .or_else(|| w["Handlers"].get(&slash))?;
        Some(Mount {
            host_port: hp.clone(),
            target: h["Proxy"].as_str().unwrap_or("").to_string(),
            funnel: st["AllowFunnel"][hp].as_bool() == Some(true),
        })
    })
}

/// Whether the mount publishes the proxy as the proxy needs: to
/// `http://<addr><prefix>`, with funnel on. The reason when not.
pub fn judge(m: &Mount, addr: &str, prefix: &str) -> std::result::Result<(), String> {
    let want = format!("http://{addr}{prefix}");
    let t = m.target.trim_end_matches('/');
    let local = addr
        .strip_prefix("127.0.0.1:")
        .map(|port| format!("http://localhost:{port}{prefix}"));
    if m.target.is_empty() {
        return Err(format!(
            "{prefix} on {} serves a file or text, not the proxy at {want}",
            m.host_port
        ));
    }
    if t != want && Some(t) != local.as_deref() {
        return Err(if t == format!("http://{addr}") {
            format!(
                "{prefix} on {} goes to the proxy's root, {}: the funnel strips the mount, so the proxy would get paths without the prefix and not trust their X-Forwarded-For - publish it to {want}",
                m.host_port, m.target
            )
        } else {
            format!(
                "{prefix} on {} goes to {}, not the proxy at {want}",
                m.host_port, m.target
            )
        });
    }
    if !m.funnel {
        return Err(format!(
            "{prefix} is served on {} to the tailnet only: funnel is off there",
            m.host_port
        ));
    }
    Ok(())
}

async fn status() -> Result<(Value, i32)> {
    let prefix = boxconfig::proxy_public_prefix()?;
    let addr = proxy_addr();
    let url = boxconfig::proxy_public_url()?;
    let mut why: Vec<String> = Vec::new();
    let (mut at, mut target, mut published) = (Value::Null, Value::Null, false);
    match run(
        &tailscale(),
        &["funnel", "status", "--json"],
        TAILSCALE_DEADLINE,
    )
    .await
    {
        Err(e) => why.push(format!("cannot read the funnel config: {e}")),
        Ok(out) => match serde_json::from_slice::<Value>(&out) {
            Err(_) => why.push("tailscale funnel status --json did not answer JSON".into()),
            Ok(st) => match find_mount(&st, &prefix) {
                None => why.push(format!(
                    "{prefix} is not published on the funnel (see cel sandbox expose print)"
                )),
                Some(m) => {
                    at = m.host_port.clone().into();
                    target = m.target.clone().into();
                    match judge(&m, &addr, &prefix) {
                        Ok(()) => published = true,
                        Err(e) => why.push(e),
                    }
                }
            },
        },
    }
    let mut probe = Value::Null;
    match &url {
        None => why.push(
            "sandbox.proxy_public_url is not set, so there is nothing to probe (see cel sandbox expose print)".into(),
        ),
        Some(u) => match probe_url(u).await {
            Err(e) => why.push(format!("the probe of {u}/v1/messages failed: {e}")),
            Ok((code, body)) => {
                probe = code.into();
                if code != 401 || body["error"]["type"] != "cel_sandbox_proxy" {
                    why.push(format!(
                        "{u}/v1/messages answered {code}, not the model proxy's 401"
                    ));
                }
            }
        },
    }
    let ok = why.is_empty();
    let v = json!({
        "ok": ok,
        "prefix": prefix,
        "proxy": addr,
        "published": published,
        "funnel": at,
        "target": target,
        "url": url,
        "probe": probe,
        "reason": if ok { Value::Null } else { why.join("; ").into() },
    });
    Ok((v, if ok { 0 } else { 1 }))
}

/// An unauthenticated POST to `<url>/v1/messages`: no redirects followed,
/// a short deadline. The status and the body (JSON, or null).
async fn probe_url(url: &str) -> std::result::Result<(u16, Value), String> {
    let curl = std::env::var("CEL_SANDBOX_CURL").unwrap_or_else(|_| "curl".into());
    let target = format!("{url}/v1/messages");
    let max = PROBE_DEADLINE.as_secs().to_string();
    let out = run(
        &curl,
        &[
            "--silent",
            "--show-error",
            "--globoff",
            "--proto",
            "=https,http",
            "--max-redirs",
            "0",
            "--max-time",
            &max,
            "--max-filesize",
            "65536",
            "--request",
            "POST",
            "--header",
            "content-type: application/json",
            "--data-binary",
            "{}",
            "--output",
            "-",
            "--write-out",
            "\ncel-http:%{http_code}",
            &target,
        ],
        PROBE_DEADLINE + Duration::from_secs(2),
    )
    .await?;
    let out = String::from_utf8_lossy(&out);
    let (body, code) = out
        .rsplit_once("\ncel-http:")
        .ok_or_else(|| "curl gave no status".to_string())?;
    let code = code
        .trim()
        .parse::<u16>()
        .map_err(|_| "curl gave no status".to_string())?;
    Ok((code, serde_json::from_str(body).unwrap_or(Value::Null)))
}

/// Runs `prog args` within `deadline`; its stdout when it exits 0, else why.
async fn run(
    prog: &str,
    args: &[&str],
    deadline: Duration,
) -> std::result::Result<Vec<u8>, String> {
    let mut ch = tokio::process::Command::new(prog)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| match e.kind() {
            std::io::ErrorKind::NotFound => format!("{prog} is not installed (or not on PATH)"),
            _ => format!("cannot run {prog}: {e}"),
        })?;
    let (Some(so), Some(se)) = (ch.stdout.take(), ch.stderr.take()) else {
        return Err(format!("{prog} has no output pipes"));
    };
    let go = async {
        let (mut out, mut err) = (Vec::new(), Vec::new());
        let (mut so, mut se) = (so.take(OUT_MAX), se.take(64 << 10));
        let (a, b) = tokio::join!(so.read_to_end(&mut out), se.read_to_end(&mut err));
        a.and(b)?;
        let st = ch.wait().await?;
        Ok::<_, std::io::Error>((st, out, err))
    };
    match tokio::time::timeout(deadline, go).await {
        Err(_) => Err(format!(
            "{prog} did not answer within {}s",
            deadline.as_secs()
        )),
        Ok(Err(e)) => Err(format!("{prog}: {e}")),
        Ok(Ok((st, out, _))) if st.success() => Ok(out),
        Ok(Ok((st, _, err))) => {
            let err = String::from_utf8_lossy(&err);
            let said = err
                .lines()
                .find(|l| !l.trim().is_empty())
                .unwrap_or("")
                .trim();
            Err(format!(
                "{prog} {} failed ({st}): {said}",
                args.first().unwrap_or(&"")
            ))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn st(mount: &str, target: &str, funnel: bool) -> Value {
        json!({"Web": {"box.example.ts.net:443": {"Handlers": {
                  "/": {"Proxy": "http://127.0.0.1:7781"},
                  mount: {"Proxy": target}}}},
               "AllowFunnel": {"box.example.ts.net:443": funnel}})
    }

    #[test]
    fn prints_the_mount_to_the_proxy_with_the_prefix_kept() {
        assert_eq!(
            publish_command("/cel-proxy", PROXY_ADDR),
            "tailscale funnel --bg --https=443 --set-path=/cel-proxy http://127.0.0.1:8318/cel-proxy"
        );
        assert_eq!(
            undo_command("/cel-proxy"),
            "tailscale funnel --https=443 --set-path=/cel-proxy off"
        );
    }

    #[test]
    fn judges_the_funnel_mount() {
        let a = PROXY_ADDR;
        let ok = |s: &Value| judge(&find_mount(s, "/cel-proxy").unwrap(), a, "/cel-proxy");
        assert!(ok(&st("/cel-proxy", "http://127.0.0.1:8318/cel-proxy", true)).is_ok());
        assert!(ok(&st("/cel-proxy/", "http://127.0.0.1:8318/cel-proxy/", true)).is_ok());
        assert!(ok(&st("/cel-proxy", "http://localhost:8318/cel-proxy", true)).is_ok());
        assert!(ok(&st("/cel-proxy", "http://127.0.0.1:8318", true))
            .unwrap_err()
            .contains("root"));
        assert!(ok(&st("/cel-proxy", "http://127.0.0.1:9999/cel-proxy", true)).is_err());
        assert!(
            ok(&st("/cel-proxy", "http://127.0.0.1:8318/cel-proxy", false))
                .unwrap_err()
                .contains("tailnet only")
        );
        assert!(find_mount(
            &st("/other", "http://127.0.0.1:8318/cel-proxy", true),
            "/cel-proxy"
        )
        .is_none());
        assert!(find_mount(&json!({}), "/cel-proxy").is_none());
        assert_eq!(
            find_mount(
                &st("/cel-proxy", "http://127.0.0.1:8318/cel-proxy", true),
                "/cel-proxy"
            )
            .unwrap()
            .host_port,
            "box.example.ts.net:443"
        );
    }
}
