//! THE AGENT IMAGE ON DAYTONA (docs/sandboxes.md "The agent image"):
//! `cel sandbox image push --provider daytona` has daytona.io build
//! `docker/sandbox-base/Dockerfile` into a snapshot, and agent and offload
//! sandboxes boot the snapshot it built (`--candidate` builds one they do
//! not boot until a plain push names it).
//!
//! | step     | call |
//! |----------|------|
//! | lookup   | `GET /snapshots/{name}` (a snapshot is found by its id or its name) |
//! | build    | `POST /snapshots` with `name`, `buildInfo.dockerfileContent` (the Dockerfile's text, no `contextHashes`), `sandboxClass: container`, `cpu`, `memory` |
//! | activate | `POST /snapshots/{id}/activate`, for one daytona.io deactivated |
//! | wait     | `GET /snapshots/{id}` while it is `pending`, `building` or `pulling` |
//!
//! The Dockerfile copies no file from this host (its one `COPY` is from a
//! build stage; [`host_copy`] refuses one that would), so its text is the
//! whole build: no build context to upload, no registry and no registry
//! credentials - the API key alone. The name is `cel-agent-` and the
//! Dockerfile's sha256 (the label `cel update` puts on the local image), so
//! an unchanged Dockerfile finds its snapshot by name and nothing is built
//! again; a name is unique in the organization (a second create is 409, then
//! read), so the build request is safe to retry. Only `active` is used, and
//! only `pending`, `building` and `pulling` are waited on (`SnapshotState` in
//! https://www.daytona.io/docs/openapi.json); `inactive` (daytona.io
//! deactivates a snapshot unused for two weeks) is activated; `build_failed`,
//! `error`, `removing` or any other state is refused at once. The name a
//! plain push built last is kept in [`state_file`]; a `--candidate` push
//! leaves it as it was.

use serde_json::{json, Value};
use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use super::{error_text, q, Body, Daytona, Retry, JSON_MAX};
use crate::provider::deadline;
use crate::{bail, paths, util, Error, Result};

/// Every snapshot `push` builds is named this, then the Dockerfile's sha256.
pub const PREFIX: &str = "cel-agent-";
/// The states a build passes through on its way to `active`.
const IN_PROGRESS: &[&str] = &["pending", "building", "pulling"];
/// How often a build in progress is read again.
const POLL: Duration = Duration::from_secs(2);

/// The first instruction of a Dockerfile that would copy a file from this
/// host into the image: any `ADD` (URLs too), or a `COPY` whose `--from=`
/// names no stage declared before it (`FROM … AS name`) and no image an
/// earlier `FROM` names. Instructions are matched case-insensitively, with
/// line continuations joined and comment lines skipped. None when there is
/// none: the text alone is then the whole build.
pub fn host_copy(text: &str) -> Option<String> {
    let mut instrs = Vec::new();
    let mut line = String::new();
    for raw in text.lines() {
        let t = raw.trim();
        if t.starts_with('#') || (line.is_empty() && t.is_empty()) {
            continue;
        }
        match t.strip_suffix('\\') {
            Some(head) => {
                line.push_str(head);
                line.push(' ');
            }
            None => {
                line.push_str(t);
                instrs.push(std::mem::take(&mut line));
            }
        }
    }
    if !line.trim().is_empty() {
        instrs.push(line);
    }
    // Earlier stage names and FROM images, lowercased.
    let mut sources: Vec<String> = Vec::new();
    for ins in instrs {
        let words: Vec<&str> = ins.split_whitespace().collect();
        let Some(op) = words.first() else { continue };
        match op.to_ascii_lowercase().as_str() {
            "from" => {
                let args: Vec<&str> = words[1..]
                    .iter()
                    .filter(|w| !w.starts_with("--"))
                    .copied()
                    .collect();
                if let Some(image) = args.first() {
                    sources.push(image.to_ascii_lowercase());
                }
                if args.len() >= 3 && args[1].eq_ignore_ascii_case("as") {
                    sources.push(args[2].to_ascii_lowercase());
                }
            }
            "add" => return Some(ins.trim().to_string()),
            "copy" => {
                let from = words[1..].iter().find_map(|w| {
                    w.to_ascii_lowercase()
                        .strip_prefix("--from=")
                        .map(String::from)
                });
                if !from.is_some_and(|f| sources.contains(&f)) {
                    return Some(ins.trim().to_string());
                }
            }
            _ => {}
        }
    }
    None
}

/// One snapshot-API call; a key without the permission is said so.
async fn call(
    d: &Daytona,
    method: &str,
    path: &str,
    body: Option<&Value>,
    until: Instant,
) -> Result<(u16, Vec<u8>)> {
    let b = body.map(Body::Json).unwrap_or(Body::None);
    let (st, out) = d
        .http(
            method,
            &format!("{}{path}", d.api),
            b,
            JSON_MAX,
            Retry::Safe,
            until,
        )
        .await?;
    if st == 403 {
        bail!("the Daytona API key lacks the snapshot permission (write:snapshots): give the API key write:snapshots, beside its sandbox permissions, then push again");
    }
    Ok((st, out))
}

/// The snapshot's JSON from a 2xx answer, else Daytona's reason.
fn answer(method: &str, path: &str, st: u16, b: &[u8]) -> Result<Value> {
    if !(200..300).contains(&st) {
        bail!("daytona {method} {path}: {}", error_text(st, b));
    }
    Ok(serde_json::from_slice(b)?)
}

/// The snapshot `push` built last: its name, id and sha256.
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

/// The snapshot an agent or offload sandbox on Daytona boots when `--image`
/// names none: None when `CEL_SANDBOX_DAYTONA_IMAGE` is set (the adapter
/// boots that), else the one a plain `push` built; refused when there is none.
pub fn agent_image() -> Result<Option<String>> {
    if std::env::var("CEL_SANDBOX_DAYTONA_IMAGE").is_ok_and(|v| !v.is_empty()) {
        return Ok(None);
    }
    let f = state_file();
    let text = match fs::read_to_string(&f) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => bail!(
            "no agent snapshot is registered with Daytona: run `cel sandbox image push --provider daytona` (or name one with --image)"
        ),
        Err(e) => bail!("cannot read {}: {e}", f.display()),
    };
    let v: Value = serde_json::from_str(&text)
        .map_err(|e| Error(format!("{} is not JSON: {e}", f.display())))?;
    match v["name"].as_str().filter(|n| !n.is_empty()) {
        Some(n) => Ok(Some(n.to_string())),
        None => bail!(
            "{} names no snapshot: run `cel sandbox image push --provider daytona`",
            f.display()
        ),
    }
}

/// Reads snapshot `key` (an id or a name): None when there is none.
async fn read(d: &Daytona, key: &str) -> Result<Option<Value>> {
    let path = format!("/snapshots/{}", q(key));
    let (st, b) = call(d, "GET", &path, None, Instant::now() + deadline()).await?;
    if st == 404 {
        return Ok(None);
    }
    Ok(Some(answer("GET", &format!("/snapshots/{key}"), st, &b)?))
}

/// Builds the agent snapshot, or finds it built, and waits at most `wait`
/// for it to be active. `promote` makes it the one agent and offload
/// sandboxes boot ([`state_file`]); without it (`--candidate`) the file is
/// left as it was, and the snapshot is used only where `--image` names it -
/// a later plain push promotes it, finding it built. One JSON object: name,
/// id, sha256, reused, status, default (whether sandboxes now boot it).
pub async fn push(wait: Duration, promote: bool) -> Result<Value> {
    let text = dockerfile()?;
    if let Some(i) = host_copy(&text) {
        bail!(
            "docker/sandbox-base/Dockerfile: `{i}` copies files from this host, and Daytona builds the Dockerfile's text alone: copy only from a build stage or an image (COPY --from=…), or install it in a RUN"
        );
    }
    let d = Daytona::open()?;
    let sha = util::sha256_hex(text.as_bytes());
    let name = format!("{PREFIX}{sha}");
    let (mut snap, reused) = match read(&d, &name).await? {
        Some(s) => (s, true),
        None => {
            let mut body = json!({
                "name": name,
                "buildInfo": { "dockerfileContent": text, "contextHashes": [] },
                // Daytona builds a Dockerfile only for container sandboxes.
                "sandboxClass": "container",
                "cpu": d.vcpus,
                "memory": d.memory_gib,
            });
            if let Some(r) = &d.region {
                // Where its sandboxes are made.
                body["regionId"] = json!(r);
            }
            let (st, b) = call(
                &d,
                "POST",
                "/snapshots",
                Some(&body),
                Instant::now() + deadline(),
            )
            .await?;
            match st {
                // Taken: by an earlier try of this push whose answer was lost.
                409 => match read(&d, &name).await? {
                    Some(s) => (s, true),
                    None => bail!("daytona says snapshot {name} exists, then has none"),
                },
                _ => (answer("POST", "/snapshots", st, &b)?, false),
            }
        }
    };
    let Some(id) = snap["id"]
        .as_str()
        .filter(|i| !i.is_empty())
        .map(String::from)
    else {
        bail!("daytona named no id for snapshot {name}");
    };
    let until = Instant::now() + wait;
    let mut activated = false;
    loop {
        let st = snap["state"].as_str().unwrap_or_default().to_string();
        let why = snap["errorReason"]
            .as_str()
            .map(str::trim)
            .filter(|e| !e.is_empty());
        match st.as_str() {
            "active" => break,
            s if IN_PROGRESS.contains(&s) => {}
            "inactive" if !activated => {
                activated = true;
                let path = format!("/snapshots/{}/activate", q(&id));
                let (code, b) =
                    call(&d, "POST", &path, None, Instant::now() + deadline()).await?;
                snap = answer("POST", "/snapshots/{id}/activate", code, &b)?;
                continue;
            }
            "build_failed" => bail!(
                "daytona snapshot {name} failed to build: {}. Its build log is in the Daytona dashboard (Snapshots). Daytona keeps a failed snapshot under its name: delete it (`daytona-v0 snapshot delete {name}`), then push again",
                why.unwrap_or("no reason given")
            ),
            s => bail!(
                "daytona snapshot {name} is {}{}: not active and not a state a build passes through (pending, building, pulling), so it is not waited on. Delete it (`daytona-v0 snapshot delete {name}`), then push again",
                if s.is_empty() { "without a state" } else { s },
                why.map(|e| format!(" ({e})")).unwrap_or_default()
            ),
        }
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            bail!(
                "daytona snapshot {name} is still {st} after {}s; Daytona goes on building it: push again to wait for it (it is not built twice)",
                wait.as_secs()
            );
        }
        tokio::time::sleep(POLL.min(left)).await;
        snap = match read(&d, &id).await? {
            Some(s) => s,
            None => bail!("daytona snapshot {name} is gone while it was being built: push again"),
        };
    }
    if promote {
        remember(&name, &id, &sha)?;
    }
    Ok(json!({
        "name": name,
        "id": id,
        "sha256": sha,
        "reused": reused,
        "status": "active",
        "default": promote,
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

    /// What [`host_copy`] says of the Dockerfile at `p`.
    fn guard(p: &std::path::Path) -> Option<String> {
        host_copy(&fs::read_to_string(p).unwrap())
    }

    /// The snapshot Daytona builds is the Dockerfile's text alone: it must copy
    /// nothing from this host.
    #[test]
    fn the_sandbox_dockerfile_copies_nothing_from_this_host() {
        let df = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../docker/sandbox-base/Dockerfile");
        assert_eq!(guard(&df), None);
    }

    #[test]
    fn the_guard_refuses_host_copies_and_every_add() {
        let dir = std::env::temp_dir().join(format!("cel-df-{}", util::random_hex(6).unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let p = dir.join("Dockerfile");
        let red = [
            // a COPY from the build context
            "FROM debian:bookworm-slim\nCOPY tools/x /usr/local/bin/x\n",
            // ADD of anything, a URL included, in any case
            "FROM debian:bookworm-slim\nADD x.tgz /tmp/\n",
            "FROM debian:bookworm-slim\nadd https://example.com/x.tgz /tmp/\n",
            // a lowercase COPY split over continuation lines
            "FROM debian AS base\nRUN true \\\n && true\ncopy \\\n  --chown=1000 ./x /x\n",
            // --from naming no earlier stage, or a stage declared after it
            "FROM debian\nCOPY --from=builder /x /x\n",
            "FROM debian\nCOPY --from=late /x /x\nFROM node AS late\n",
        ];
        for df in red {
            fs::write(&p, df).unwrap();
            assert!(guard(&p).is_some(), "not refused:\n{df}");
        }
        let green = [
            "FROM node:22 AS node\nFROM debian\nCOPY --from=node /a /a\n",
            "FROM Node:22 as NODE\nFROM debian\ncopy --FROM=node /a /a\n",
            "FROM busybox:1\nFROM debian\nCOPY --chown=1 --from=busybox:1 /bin/busybox /b\n",
            "FROM debian\n# COPY ./x /x is only a comment\nRUN echo 'ADD' \\\n && true\n",
        ];
        for df in green {
            fs::write(&p, df).unwrap();
            assert_eq!(guard(&p), None, "refused:\n{df}");
        }
        fs::remove_dir_all(dir).unwrap();
    }
}
