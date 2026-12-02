//! THE AGENT IMAGE ON DAYTONA (docs/sandboxes.md "The agent image"):
//! `cel sandbox image push --provider daytona` registers
//! `docker/sandbox-base/Dockerfile` with Daytona, and an agent sandbox boots
//! the image it registered.
//!
//! | step   | call |
//! |--------|------|
//! | lookup | `GET /images/{name}` (an image is found by its ID or its name) |
//! | build  | `POST /images` with `name` and the inline `dockerfile` |
//! | wait   | `GET /images/{id}?wait=ready&timeout_ms=…` until `ready` or `failed` |
//!
//! The Dockerfile copies no file from this host (its one `COPY` is from a
//! build stage), so its text is the whole build: no build context to upload,
//! no registry and no registry credentials. The name is `cel-agent-` and the
//! Dockerfile's sha256 (the label `cel update` puts on the local image), so
//! an unchanged Dockerfile finds its image by name and nothing is uploaded or
//! built again; Daytona also answers a repeat build under the same name with
//! the existing image, so the build request is safe to retry. The name
//! registered last is kept in [`state_file`].

use serde_json::{json, Value};
use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use super::{error_text, q, Body, Daytona, Retry, JSON_MAX};
use crate::provider::deadline;
use crate::{bail, paths, util, Error, Result};

/// Every image `push` registers is named this, then the Dockerfile's sha256.
pub const PREFIX: &str = "cel-agent-";
/// Daytona's longest hold of one wait request.
const WAIT_MS_MAX: u128 = 60_000;

/// The image `push` registered last: its name, id and sha256.
pub fn state_file() -> PathBuf {
    paths::root().join("daytona-agent-image.json")
}

/// `$CEL_ROOT/docker/sandbox-base/Dockerfile`, the agent image's recipe.
fn dockerfile() -> Result<String> {
    let Some(root) = std::env::var_os("CEL_ROOT") else {
        bail!(
            "cannot find the agent image's Dockerfile: CEL_ROOT is not set (run through bin/cel)"
        );
    };
    let p = PathBuf::from(root).join("docker/sandbox-base/Dockerfile");
    let text = fs::read(&p).map_err(|e| Error(format!("{}: {e}", p.display())))?;
    String::from_utf8(text).map_err(|_| Error(format!("{} is not UTF-8 text", p.display())))
}

/// The image an agent sandbox on Daytona boots when `--image` names none:
/// None when `CEL_SANDBOX_DAYTONA_IMAGE` is set (the adapter boots that),
/// else the one `push` registered; refused when there is none.
pub fn agent_image() -> Result<Option<String>> {
    if std::env::var("CEL_SANDBOX_DAYTONA_IMAGE").is_ok_and(|v| !v.is_empty()) {
        return Ok(None);
    }
    let f = state_file();
    let text = match fs::read_to_string(&f) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => bail!(
            "no agent image is registered with Daytona: run `cel sandbox image push --provider daytona` (or name one with --image)"
        ),
        Err(e) => bail!("cannot read {}: {e}", f.display()),
    };
    let v: Value = serde_json::from_str(&text)
        .map_err(|e| Error(format!("{} is not JSON: {e}", f.display())))?;
    match v["name"].as_str().filter(|n| !n.is_empty()) {
        Some(n) => Ok(Some(n.to_string())),
        None => bail!(
            "{} names no image: run `cel sandbox image push --provider daytona`",
            f.display()
        ),
    }
}

/// Registers the agent image, or finds it registered, and waits at most
/// `wait` for it to be ready. One JSON object: name, id, sha256, reused,
/// status.
pub async fn push(wait: Duration) -> Result<Value> {
    let text = dockerfile()?;
    let d = Daytona::open()?;
    let sha = util::sha256_hex(text.as_bytes());
    let name = format!("{PREFIX}{sha}");
    let (st, b) = d
        .http(
            "GET",
            &format!("{}/images/{}", d.api, q(&name)),
            Body::None,
            JSON_MAX,
            Retry::Safe,
            Instant::now() + deadline(),
        )
        .await?;
    let (mut img, reused) = match st {
        200 => (serde_json::from_slice::<Value>(&b)?, true),
        404 => {
            let mut body = json!({ "name": name, "dockerfile": text });
            if let Some(r) = &d.region {
                // Where its sandboxes are made.
                body["region_id"] = json!(r);
            }
            let op = d
                .api(
                    "POST",
                    "/images",
                    Some(&body),
                    Retry::Safe,
                    Instant::now() + deadline(),
                )
                .await?;
            (op, false)
        }
        _ => bail!("daytona GET /images/{name}: {}", error_text(st, &b)),
    };
    let Some(id) = img["id"]
        .as_str()
        .filter(|i| !i.is_empty())
        .map(String::from)
    else {
        bail!("daytona named no id for image {name}");
    };
    let until = Instant::now() + wait;
    loop {
        match img["status"].as_str().unwrap_or_default() {
            "ready" => break,
            "failed" => bail!(
                "daytona image {name} failed to build: {}. Its build log: `daytona image logs {name}`. Daytona keeps a failed image under its name: delete it (`daytona image delete {name}`), then push again",
                img["error"].as_str().unwrap_or("no reason given").trim()
            ),
            _ => {}
        }
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            bail!(
                "daytona image {name} is still {} after {}s; Daytona goes on building it: push again to wait for it (it is not built twice)",
                img["status"].as_str().unwrap_or("unknown"),
                wait.as_secs()
            );
        }
        let ms = left.as_millis().min(WAIT_MS_MAX);
        img = d
            .api(
                "GET",
                &format!("/images/{}?wait=ready&timeout_ms={ms}", q(&id)),
                None,
                Retry::Safe,
                Instant::now() + Duration::from_millis(ms as u64) + deadline(),
            )
            .await?;
    }
    remember(&name, &id, &sha)?;
    Ok(json!({
        "name": name,
        "id": id,
        "sha256": sha,
        "reused": reused,
        "status": "ready",
    }))
}

/// Writes [`state_file`]: a temporary file renamed into place.
fn remember(name: &str, id: &str, sha: &str) -> Result<()> {
    let f = state_file();
    let dir = paths::root();
    fs::create_dir_all(&dir)?;
    let v = json!({"name": name, "id": id, "sha256": sha, "pushed_at": util::now()});
    let tmp = dir.join(format!(".daytona-agent-image.{}.tmp", std::process::id()));
    fs::write(&tmp, format!("{v}\n"))?;
    fs::rename(&tmp, &f)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{tmp_home, ENV};

    #[test]
    fn an_agent_image_is_the_env_one_else_the_pushed_one_else_refused() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        std::env::remove_var("CEL_SANDBOX_DAYTONA_IMAGE");
        let e = agent_image().unwrap_err();
        assert!(
            e.0.contains("cel sandbox image push --provider daytona"),
            "{e:?}"
        );
        remember("cel-agent-abc", "img_1", "abc").unwrap();
        assert_eq!(agent_image().unwrap().as_deref(), Some("cel-agent-abc"));
        std::env::set_var("CEL_SANDBOX_DAYTONA_IMAGE", "mine");
        assert_eq!(agent_image().unwrap(), None);
        std::env::remove_var("CEL_SANDBOX_DAYTONA_IMAGE");
        fs::remove_dir_all(d).unwrap();
    }
}
