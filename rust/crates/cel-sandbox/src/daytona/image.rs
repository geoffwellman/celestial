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
//!
//! THE DEFAULT FOLLOWS THE INSTALLED RECIPE ([`refresh`], `cel sandbox image
//! refresh --provider daytona`, which `cel update` starts detached when the
//! Dockerfile it installed is not the default's): the snapshot is built as a
//! candidate, one sandbox is booted from it and the agent CLIs and cargo are
//! run there ([`SMOKE`]), and only a snapshot that passes becomes the
//! default. Anything else leaves the default as it was, is recorded
//! ([`failed_file`]) so `cel update` starts no second try of that recipe,
//! and - from `cel update`'s run (`--auto`) - root is told, once. Until the
//! default is the installed recipe's, every agent or offload sandbox that
//! boots says so in one line ([`behind`]).
//!
//! ON DAYTONA V2 (api.daytona.com) a sandbox boots an image, not a
//! snapshot (v2's snapshots are memory and disk captures, another thing).
//! The agent image is built there from the same Dockerfile's text, named
//! the same (`cel-agent-` and its sha256), refused the same way when it
//! would copy a host file, and kept current by the same refresh, on the
//! API a new sandbox is made through ([`super::new_api`]): each API has its
//! own default ([`state_file`]) and its own record of a failed refresh.
//!
//! | step   | call (v2) |
//! |--------|------|
//! | lookup | `GET /images/{name}` (an image is found by its id or its name) |
//! | build  | `POST /images` with `name` and `dockerfile` (the Dockerfile's text: an inline build, no build context) |
//! | wait   | `GET /images/{id}` while it is `pending` or `building` |
//!
//! `ready` is used; `failed`, or any other status, is refused at once. A
//! name is unique in the project: a second create of it answers 409 (taken
//! by a build of other content) or 202 with the same image (the same
//! build); either way the push then reads it by its name.

use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use super::{error_text, q, Api, Body, Daytona, Retry, JSON_MAX};
use crate::provider::{deadline, Any, Size};
use crate::{bail, ledger, paths, reaper, receipt, util, Error, Result};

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
        match d.ver {
            Api::V0 => bail!("the Daytona API key lacks the snapshot permission (write:snapshots): give the API key write:snapshots, beside its sandbox permissions, then push again"),
            Api::V2 => bail!("the Daytona v2 API key lacks the image permission (write:images): give the API key write:images, beside its sandbox permissions, then push again"),
        }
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

/// The image `push` built last on this API (a v0 snapshot, a v2 image):
/// its name, id and sha256.
pub fn state_file(api: Api) -> PathBuf {
    paths::root().join(match api {
        Api::V0 => "daytona-agent-image.json",
        Api::V2 => "daytona-v2-agent-image.json",
    })
}

/// `$CEL_ROOT`: the cel checkout the agent image's recipe is read from.
fn cel_root() -> Result<PathBuf> {
    let Some(root) = std::env::var_os("CEL_ROOT") else {
        bail!(
            "cannot find the agent image's Dockerfile: CEL_ROOT is not set (run through bin/cel)"
        );
    };
    Ok(PathBuf::from(root))
}

/// `$CEL_ROOT/docker/sandbox-base/Dockerfile`, the agent image's recipe.
fn dockerfile() -> Result<String> {
    let p = cel_root()?.join("docker/sandbox-base/Dockerfile");
    let text = fs::read(&p).map_err(|e| Error(format!("{}: {e}", p.display())))?;
    String::from_utf8(text).map_err(|_| Error(format!("{} is not UTF-8 text", p.display())))
}

/// The installed recipe, read once for a build or a refresh: what is built
/// and the record of what it was built from ([`remember`]) then come from the
/// same reading, never from a checkout that moved while the build ran.
struct Recipe {
    /// The Dockerfile's text: the whole build.
    text: String,
    /// The snapshot's name, and the sha256 of the recipe the name carries.
    name: String,
    sha: String,
    /// The cel checkout's HEAD the recipe is read at; None when it has none.
    commit: Option<String>,
    /// The hash of docker/sandbox-base's files (lib/pipeline.sh's setup_sha256).
    setup: String,
}

impl Recipe {
    fn read() -> Result<Recipe> {
        let root = cel_root()?;
        let text = dockerfile()?;
        let sha = util::sha256_hex(text.as_bytes());
        Ok(Recipe {
            name: format!("{PREFIX}{sha}"),
            sha,
            text,
            commit: crate::cli::git_out(&root, &["rev-parse", "--verify", "HEAD^{commit}"]).ok(),
            setup: setup_sha256(&root.join("docker/sandbox-base"))?,
        })
    }

    /// A recipe with the given facts, for a test.
    #[cfg(test)]
    fn fixture(name: &str, sha: &str, commit: Option<&str>, setup: &str) -> Recipe {
        Recipe {
            text: String::new(),
            name: name.into(),
            sha: sha.into(),
            commit: commit.map(String::from),
            setup: setup.into(),
        }
    }
}

/// The setup hash of `dir` (docker/sandbox-base), as lib/pipeline.sh computes
/// it: the sha256 of the lines `sha256sum` prints for the directory's regular
/// files (`find . -type f`, sorted by name in the C locale), `<hash>  ./<path>`.
fn setup_sha256(dir: &Path) -> Result<String> {
    let mut files = Vec::new();
    collect_files(dir, ".", &mut files)?;
    files.sort();
    let mut lines = String::new();
    for f in &files {
        let bytes = fs::read(dir.join(f))?;
        lines.push_str(&format!("{}  {f}\n", util::sha256_hex(&bytes)));
    }
    Ok(util::sha256_hex(lines.as_bytes()))
}

/// Every regular file under `dir/rel`, named `./rel/...` as `find` names them.
/// A symlink is neither followed nor listed, as `find -type f` does not.
fn collect_files(dir: &Path, rel: &str, out: &mut Vec<String>) -> Result<()> {
    for e in fs::read_dir(dir.join(rel))? {
        let e = e?;
        let Ok(name) = e.file_name().into_string() else {
            bail!(
                "{} holds a file whose name is not UTF-8 text",
                dir.join(rel).display()
            );
        };
        let path = format!("{rel}/{name}");
        let ty = e.file_type()?;
        if ty.is_dir() {
            collect_files(dir, &path, out)?;
        } else if ty.is_file() {
            out.push(path);
        }
    }
    Ok(())
}

/// The image an agent or offload sandbox made through `api` boots when
/// `--image` names none: None when that API's image variable is set
/// (`CEL_SANDBOX_DAYTONA_IMAGE`, `CEL_SANDBOX_DAYTONA_V2_IMAGE`; the adapter
/// boots that), else the one a plain `push` built there; refused when there
/// is none.
pub fn agent_image(api: Api) -> Result<Option<String>> {
    if std::env::var(api.image_var()).is_ok_and(|v| !v.is_empty()) {
        return Ok(None);
    }
    match read_default(api)? {
        Some(v) => Ok(v["name"].as_str().map(String::from)),
        None => bail!(
            "no agent {} is registered with Daytona{}: run `cel sandbox image push --provider daytona` (or name one with --image)",
            what(api),
            match api {
                Api::V0 => "",
                Api::V2 => " v2",
            }
        ),
    }
}

/// What `api`'s image is called in a message: a snapshot on v0, an image on v2.
fn what(api: Api) -> &'static str {
    match api {
        Api::V0 => "snapshot",
        Api::V2 => "image",
    }
}

/// `api`'s default ([`state_file`]): None when there is none; refused, naming
/// the file, when it cannot be read, is not JSON or names no image.
fn read_default(api: Api) -> Result<Option<Value>> {
    let f = state_file(api);
    let text = match fs::read_to_string(&f) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => bail!("cannot read {}: {e}", f.display()),
    };
    let v: Value = serde_json::from_str(&text)
        .map_err(|e| Error(format!("{} is not JSON: {e}", f.display())))?;
    if v["name"].as_str().unwrap_or_default().is_empty() {
        bail!(
            "{} names no {}: run `cel sandbox image push --provider daytona`",
            f.display(),
            what(api)
        );
    }
    Ok(Some(v))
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
    let d = Daytona::open()?;
    push_on(&d, &Recipe::read()?, wait, promote).await
}

/// [`push`] through `d` of the recipe `r` (a refresh builds, tests and
/// promotes on the one API and the one recipe it read at its start).
async fn push_on(d: &Daytona, r: &Recipe, wait: Duration, promote: bool) -> Result<Value> {
    let (name, sha) = (&r.name, &r.sha);
    if let Some(i) = host_copy(&r.text) {
        bail!(
            "docker/sandbox-base/Dockerfile: `{i}` copies files from this host, and Daytona builds the Dockerfile's text alone: copy only from a build stage or an image (COPY --from=…), or install it in a RUN"
        );
    }
    if d.ver == Api::V2 {
        return push_v2(d, r, wait, promote).await;
    }
    let (mut snap, reused) = match read(d, name).await? {
        Some(s) => (s, true),
        None => {
            let mut body = json!({
                "name": name,
                "buildInfo": { "dockerfileContent": r.text, "contextHashes": [] },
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
                d,
                "POST",
                "/snapshots",
                Some(&body),
                Instant::now() + deadline(),
            )
            .await?;
            match st {
                // Taken: by an earlier try of this push whose answer was lost.
                409 => match read(d, name).await? {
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
                    call(d, "POST", &path, None, Instant::now() + deadline()).await?;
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
        snap = match read(d, &id).await? {
            Some(s) => s,
            None => bail!("daytona snapshot {name} is gone while it was being built: push again"),
        };
    }
    if promote {
        remember(Api::V0, r, &id)?;
    }
    Ok(json!({
        "api": Api::V0.label(),
        "name": name,
        "id": id,
        "sha256": sha,
        "reused": reused,
        "status": "active",
        "default": promote,
    }))
}

/// Reads v2 image `key` (an id or a name): None when there is none.
async fn read_v2(d: &Daytona, key: &str) -> Result<Option<Value>> {
    let path = format!("/images/{}", q(key));
    let (st, b) = call(d, "GET", &path, None, Instant::now() + deadline()).await?;
    if st == 404 {
        return Ok(None);
    }
    Ok(Some(answer("GET", &format!("/images/{key}"), st, &b)?))
}

/// [`push`] on Daytona v2: the image named `name` built from the
/// Dockerfile's `text` (an inline build: it copies nothing from this host),
/// or found built, and waited for until `ready`.
async fn push_v2(d: &Daytona, r: &Recipe, wait: Duration, promote: bool) -> Result<Value> {
    let (name, text, sha) = (&r.name, &r.text, &r.sha);
    let (mut img, reused) = match read_v2(d, name).await? {
        Some(i) => (i, true),
        None => {
            let mut body = json!({"name": name, "dockerfile": text});
            if let Some(r) = &d.region {
                // Where its sandboxes are made.
                body["region_id"] = json!(r);
            }
            let (st, b) = call(
                d,
                "POST",
                "/images",
                Some(&body),
                Instant::now() + deadline(),
            )
            .await?;
            match st {
                // Accepted, or taken: either way it is read by its name.
                200..=299 | 409 => match read_v2(d, name).await? {
                    Some(i) => (i, st == 409),
                    None => bail!("daytona accepted image {name}, then has none of that name"),
                },
                _ => bail!("daytona POST /images: {}", error_text(st, &b)),
            }
        }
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
        let st = img["status"].as_str().unwrap_or_default().to_string();
        let why = img["error"]
            .as_str()
            .map(str::trim)
            .filter(|e| !e.is_empty());
        match st.as_str() {
            "ready" => break,
            "pending" | "building" => {}
            "failed" => bail!(
                "daytona image {name} failed to build: {}. Its build log is in the Daytona dashboard (Images). Delete it there, then push again",
                why.unwrap_or("no reason given")
            ),
            s => bail!(
                "daytona image {name} is {}{}: not ready and not a status a build passes through (pending, building), so it is not waited on. Delete it in the Daytona dashboard (Images), then push again",
                if s.is_empty() { "without a status" } else { s },
                why.map(|e| format!(" ({e})")).unwrap_or_default()
            ),
        }
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            bail!(
                "daytona image {name} is still {st} after {}s; Daytona goes on building it: push again to wait for it (it is not built twice)",
                wait.as_secs()
            );
        }
        tokio::time::sleep(POLL.min(left)).await;
        img = match read_v2(d, &id).await? {
            Some(i) => i,
            None => bail!("daytona image {name} is gone while it was being built: push again"),
        };
    }
    if promote {
        remember(Api::V2, r, &id)?;
    }
    Ok(json!({
        "api": Api::V2.label(),
        "name": name,
        "id": id,
        "sha256": sha,
        "reused": reused,
        "status": "ready",
        "default": promote,
    }))
}

/// Writes `f` in the sandbox state folder: a temporary file renamed into place.
fn write_json(f: &Path, v: &Value) -> Result<()> {
    let dir = paths::root();
    fs::create_dir_all(&dir)?;
    let name = f.file_name().and_then(|n| n.to_str()).unwrap_or("state");
    let tmp = dir.join(format!(".{name}.{}.tmp", std::process::id()));
    fs::write(&tmp, format!("{v}\n"))?;
    fs::rename(&tmp, f)?;
    Ok(())
}

/// `f`'s JSON, when it is there and is JSON.
fn read_json(f: &Path) -> Option<Value> {
    serde_json::from_str(&fs::read_to_string(f).ok()?).ok()
}

/// Writes `api`'s [`state_file`] for the snapshot `r` built, under `id`: this
/// image is the default there from now on, recorded with the commit and the
/// setup hash it was built from (null where the checkout had no commit), and a
/// failed try of an earlier recipe there is history.
fn remember(api: Api, r: &Recipe, id: &str) -> Result<()> {
    let v = json!({
        "name": r.name, "id": id, "sha256": r.sha,
        "commit": r.commit, "setup_sha256": r.setup,
        "pushed_at": util::now(),
    });
    write_json(&state_file(api), &v)?;
    let _ = fs::remove_file(failed_file(api));
    Ok(())
}

/// The command every note names: it builds the installed recipe's snapshot,
/// tests it and makes it the default.
pub const REFRESH: &str = "cel sandbox image refresh --provider daytona";

/// What a snapshot must run before [`refresh`] makes it the default: the
/// agent CLIs the image carries, and cargo.
const SMOKE: &[&str] = &["claude", "pi", "cargo"];
/// `--version` of each program named: its name, a tab and the first line it
/// printed on stdout; for one that fails, why on stderr, and exit 1.
const SMOKE_SH: &str = r#"rc=0
for c in "$@"; do
  if v=$("$c" --version 2>&1); then
    printf '%s\t%s\n' "$c" "$(printf '%s\n' "$v" | head -n 1)"
  else
    printf '%s --version failed: %s\n' "$c" "$(printf '%s\n' "$v" | tail -n 1)" >&2
    rc=1
  fi
done
exit $rc"#;

/// The installed recipe (`docker/sandbox-base/Dockerfile` under `CEL_ROOT`):
/// the name of the snapshot built from it, and its sha256.
pub fn recipe() -> Result<(String, String)> {
    let sha = util::sha256_hex(dockerfile()?.as_bytes());
    Ok((format!("{PREFIX}{sha}"), sha))
}

/// `api`'s default image's name ([`state_file`]), if there is one.
pub fn default_name(api: Api) -> Option<String> {
    read_json(&state_file(api))?["name"]
        .as_str()
        .filter(|n| !n.is_empty())
        .map(String::from)
}

/// One line when `booting`, an image `push` built on `api`, is not the
/// installed recipe's: both named, and how to make the installed one the
/// default. None for any other image, and where the recipe cannot be read.
pub fn behind(api: Api, booting: &str) -> Option<String> {
    let (want, _) = recipe().ok()?;
    let what = match api {
        Api::V0 => "snapshot",
        Api::V2 => "image",
    };
    (booting.starts_with(PREFIX) && booting != want).then(|| {
        format!(
            "{what} {booting} was not built from the installed image recipe, which builds {want} (docker/sandbox-base/Dockerfile): the sandbox runs the image as it was. To build the installed one, test it and make it the default: {REFRESH}"
        )
    })
}

/// The last [`refresh`] on `api` of a recipe that did not end as the
/// default: `name`, `sha256`, `why` and `at`. Removed by the push or
/// refresh that makes an image the default there.
pub fn failed_file(api: Api) -> PathBuf {
    paths::root().join(match api {
        Api::V0 => "daytona-agent-image-failed.json",
        Api::V2 => "daytona-v2-agent-image-failed.json",
    })
}

/// Where the refresh `cel update` starts writes what it does
/// (lib/install.sh `sandbox_snapshot_follow`).
pub fn log_file() -> PathBuf {
    paths::root().join("image-refresh.log")
}

/// `image status`: what is installed and what sandboxes boot, read from this
/// host alone - Daytona is not asked. For the API a new sandbox is made
/// through (`api`), with each API's key: its variable, whether it is
/// configured and the URL it reaches.
pub fn status() -> Result<Value> {
    let (name, sha) = recipe()?;
    let api = super::new_api()?;
    let (default, default_error) = match read_default(api) {
        Ok(d) => (d, Value::Null),
        Err(e) => (None, json!(e.0)),
    };
    let current = default
        .as_ref()
        .is_some_and(|d| d["sha256"] == sha.as_str());
    let failed = read_json(&failed_file(api)).filter(|f| f["sha256"] == sha.as_str());
    let mut keys = serde_json::Map::new();
    for a in Api::ALL {
        // The variable that holds its key: the API's own, or for v2 the v0 key.
        let source = super::key_source(a)?;
        keys.insert(
            a.label().to_string(),
            json!({"var": source.unwrap_or(a.key_var()), "configured": source.is_some(), "url": a.url()}),
        );
    }
    Ok(json!({
        "configured": super::configured()?,
        "api": api.label(),
        "keys": keys,
        "recipe": { "name": name, "sha256": sha },
        "default": default,
        "default_error": default_error,
        "current": current,
        "failed": failed,
        "log": log_file(),
    }))
}

pub struct Refresh<'a> {
    /// The longest the build is waited on.
    pub wait: Duration,
    /// The workspace the test sandbox is made for (`-`: none).
    pub workspace: &'a str,
    /// `cel update`'s own run: a recipe whose refresh failed before is not
    /// tried again, and root is told of a failure.
    pub auto: bool,
}

/// Makes the installed recipe's snapshot the default, once it has passed its
/// test: built (or found built) as a candidate, one sandbox booted from it,
/// [`SMOKE`] run there, the sandbox destroyed and its cost booked - then,
/// and only then, [`remember`]. One at a time on this box. Refused before
/// anything is built or spent: a workspace that turned Daytona sandboxes
/// off, and the month's spend at its ceiling. Anything that fails after
/// that leaves the default as it was and is recorded ([`failed_file`]).
/// One JSON object: name, sha256, status (`current`: it was the default
/// already; `failed-before`: an `auto` run of a recipe that failed; else
/// `active`), default, and for a snapshot tested: id, reused, tested (each
/// program's version line), sandbox, usd (what the test cost), previous.
pub async fn refresh(o: &Refresh<'_>) -> Result<Value> {
    let r = Recipe::read()?;
    let (name, sha) = (&r.name, &r.sha);
    fs::create_dir_all(paths::root())?;
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(paths::root().join("daytona-agent-image-refresh.lock"))?;
    if lock.try_lock().is_err() {
        bail!(
            "another refresh of the agent snapshot is running on this box (the one cel update starts writes {})",
            log_file().display()
        );
    }
    // The API is decided once, here: its state, the build, the spend check,
    // the test sandbox and the promotion all go to it.
    let api = super::new_api()?;
    let before = read_json(&state_file(api));
    if before.as_ref().is_some_and(|b| b["sha256"] == sha.as_str()) {
        eprintln!("cel sandbox image refresh: {name} is the default already: nothing to do");
        return Ok(json!({"name": name, "sha256": sha, "status": "current", "default": true}));
    }
    if o.auto {
        if let Some(f) = read_json(&failed_file(api)).filter(|f| f["sha256"] == sha.as_str()) {
            eprintln!(
                "cel sandbox image refresh: {name} failed before ({}): not tried again by itself - {REFRESH}",
                f["why"].as_str().unwrap_or("no reason kept")
            );
            return Ok(json!({
                "name": name, "sha256": sha, "status": "failed-before", "default": false,
                "why": f["why"], "at": f["at"],
            }));
        }
    }
    crate::cli::workspace_allows(o.workspace, "daytona")?;
    crate::spend::admit(&Any::open_at("daytona", api.label())?, "the image refresh")?;
    let old = before
        .as_ref()
        .and_then(|b| b["name"].as_str())
        .map(String::from);
    match tested(o, api, &r).await {
        Ok(mut v) => {
            v["previous"] = json!(old);
            Ok(v)
        }
        Err(e) => {
            let why = e.0;
            let keeps = match &old {
                Some(n) => format!("New agent and offload sandboxes keep booting {n}"),
                None => "There is still no default snapshot".into(),
            };
            let rec = json!({"name": name, "sha256": sha, "why": why, "at": util::now()});
            if let Err(e) = write_json(&failed_file(api), &rec) {
                eprintln!("cel sandbox image refresh: the failure was not recorded: {e}");
            }
            if o.auto {
                let msg = format!(
                    "The sandbox image recipe changed (docker/sandbox-base/Dockerfile, snapshot {name}) and its snapshot did not become the default at Daytona: {why}. {keeps}. cel update does not try this recipe again by itself: fix the cause, then run {REFRESH}. Its log: {}",
                    log_file().display()
                );
                if let Err(e) = crate::spend::send(&msg, &format!("sandbox-image-{}", &sha[..12])) {
                    eprintln!("cel sandbox image refresh: root was not told: {e}");
                }
            }
            bail!("{why}. {keeps}")
        }
    }
}

/// The build, the test and the promotion of [`refresh`] on `api`: the
/// image's JSON once it is the default, else why it is not.
async fn tested(o: &Refresh<'_>, api: Api, recipe: &Recipe) -> Result<Value> {
    let (name, sha) = (&recipe.name, &recipe.sha);
    let d = Daytona::open_api(api)?;
    let (size, rate) = match api {
        Api::V0 => (
            format!("{} vCPU, {} GiB", d.vcpus, d.memory_gib),
            d.vcpus as f64 * super::VCPU_USD_H + d.memory_gib as f64 * super::MEM_GIB_USD_H,
        ),
        Api::V2 => {
            let s = Size::box_default()?;
            let v = json!({"cores_max": s.cores, "memory_max_mib": s.memory_max_mib, "disk_mib": s.disk_mib});
            (s.words(), super::v2::usd_per_sec(&v) * 3600.0)
        }
    };
    eprintln!(
        "cel sandbox image refresh: building {name} at Daytona {}, then testing it in one sandbox ({size}: USD {rate:.2} an hour at most for the minutes it runs, booked in the spend ledger)",
        api.label()
    );
    let built = push_on(&d, recipe, o.wait, false).await?;
    let id = built["id"].as_str().unwrap_or_default().to_string();
    let (r, p) = crate::cli::make_probe("daytona", api, "image-refresh", o.workspace, name)
        .await
        .map_err(|e| Error(format!("no sandbox started from image {name}: {e}")))?;
    let pid = r.provider_id.clone().unwrap_or_default();
    let argv: Vec<String> = ["sh", "-c", SMOKE_SH, "cel-image-test"]
        .iter()
        .chain(SMOKE)
        .map(|s| s.to_string())
        .collect();
    let ran = p.exec(&pid, &argv, "/cel", Duration::from_secs(120)).await;
    // Its cost booked and the sandbox gone, whatever the test said.
    if let Err(e) = reaper::record_cost(&p, &r, &pid).await {
        eprintln!(
            "cel sandbox image refresh: the test sandbox's cost was not read ({e}): the reaper books it"
        );
    }
    let _ = receipt::update(&r.id, |x| {
        x.life.discard_work = true;
        Ok(())
    });
    if let Err(e) = reaper::destroy_now(&r.id).await {
        eprintln!(
            "cel sandbox image refresh: test sandbox {} was not destroyed ({e}): the reaper's next pass destroys it",
            r.id
        );
    }
    // The provider's figure can come back a hair under what was booked.
    let usd = ledger::compute_spent(&r.id).unwrap_or(0.0).max(0.0) + 0.0;
    let out = ran.map_err(|e| {
        Error(format!(
            "the test in sandbox {} could not be run (it cost USD {usd:.4}): {e}",
            r.id
        ))
    })?;
    let versions: serde_json::Map<String, Value> = out
        .stdout
        .lines()
        .filter_map(|l| l.split_once('\t'))
        .map(|(k, v)| (k.to_string(), json!(v.trim())))
        .collect();
    if out.exit != 0 {
        let why: Vec<&str> = out
            .stderr
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .collect();
        bail!(
            "snapshot {name} failed its test in sandbox {} (it cost USD {usd:.4}): {}",
            r.id,
            if why.is_empty() {
                format!("exit {}", out.exit)
            } else {
                why.join("; ")
            }
        );
    }
    remember(api, recipe, &id)?;
    eprintln!(
        "cel sandbox image refresh: {name} passed its test ({}) and is now the default for new agent and offload sandboxes; the test cost USD {usd:.4}",
        versions
            .iter()
            .map(|(_, v)| v.as_str().unwrap_or_default())
            .collect::<Vec<_>>()
            .join(", ")
    );
    Ok(json!({
        "name": name,
        "id": id,
        "sha256": sha,
        "reused": built["reused"],
        "status": built["status"],
        "default": true,
        "tested": versions,
        "sandbox": r.id,
        "usd": usd,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{tmp_home, ENV};

    /// A recipe named `name` with sha256 `sha`, for the tests that are not
    /// about what it was built from.
    fn recipe_of(name: &str, sha: &str) -> Recipe {
        Recipe::fixture(name, sha, None, &"9".repeat(64))
    }

    const COMMIT: &str = "0123456789abcdef0123456789abcdef01234567";

    /// The default's record keeps the commit and setup hash its snapshot was
    /// built from, for each API; a recipe read with no commit is recorded as
    /// null, not as empty text.
    #[test]
    fn remember_records_the_commit_and_setup_the_default_was_built_from() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let setup = "7".repeat(64);
        for api in Api::ALL {
            let built = Recipe::fixture("cel-agent-abc", "abc", Some(COMMIT), &setup);
            remember(api, &built, "img_1").unwrap();
            let f = read_json(&state_file(api)).unwrap();
            assert_eq!(
                (f["commit"].as_str(), f["setup_sha256"].as_str()),
                (Some(COMMIT), Some(setup.as_str()))
            );
            let none = Recipe::fixture("cel-agent-def", "def", None, &setup);
            remember(api, &none, "img_2").unwrap();
            assert_eq!(read_json(&state_file(api)).unwrap()["commit"], Value::Null);
        }
        fs::remove_dir_all(d).unwrap();
    }

    /// `image status` shows the commit and setup hash of the default. A
    /// default file that cannot be read is said by name, not read as none, so
    /// a step is refused naming it and `cel update` can refresh it.
    #[test]
    fn status_shows_what_the_default_was_built_from_and_names_a_default_it_cannot_read() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let root = d.join("root");
        fs::create_dir_all(root.join("docker/sandbox-base")).unwrap();
        fs::write(
            root.join("docker/sandbox-base/Dockerfile"),
            "FROM scratch\n",
        )
        .unwrap();
        let had = std::env::var_os("CEL_ROOT");
        std::env::set_var("CEL_ROOT", &root);
        for v in [
            "CEL_SANDBOX_DAYTONA_IMAGE",
            "CEL_SANDBOX_DAYTONA_V2_IMAGE",
            "CEL_SANDBOX_DAYTONA_API",
            "DAYTONA_API_KEY",
            "DAYTONA_V2_API_KEY",
            "DAYTONA_API_URL",
            "DAYTONA_V2_API_URL",
        ] {
            std::env::remove_var(v);
        }
        let (want, sha) = recipe().unwrap();
        let setup = "7".repeat(64);
        let built = Recipe::fixture(&want, &sha, Some(COMMIT), &setup);
        remember(Api::V0, &built, "img_1").unwrap();
        let s = status().unwrap();
        assert_eq!(s["default"]["commit"], COMMIT);
        assert_eq!(s["default"]["setup_sha256"], setup.as_str());
        assert_eq!(s["default_error"], Value::Null);
        fs::write(state_file(Api::V0), "{\"name\": ").unwrap();
        let s = status().unwrap();
        let why = s["default_error"].as_str().unwrap_or_default().to_string();
        assert_eq!(s["default"], Value::Null);
        assert!(
            why.contains(&state_file(Api::V0).display().to_string()) && why.contains("is not JSON"),
            "{why}"
        );
        let e = agent_image(Api::V0).unwrap_err();
        assert!(e.0.contains("is not JSON"), "{e:?}");
        match had {
            Some(v) => std::env::set_var("CEL_ROOT", v),
            None => std::env::remove_var("CEL_ROOT"),
        }
        fs::remove_dir_all(d).unwrap();
    }

    /// The setup hash is the one lib/pipeline.sh computes over the same
    /// directory: the sha256 of `sha256sum`'s lines for its regular files,
    /// sorted by name, dot files and nested ones included.
    #[test]
    fn the_setup_hash_is_the_one_lib_pipeline_computes() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let dir = d.join("sandbox-base");
        fs::create_dir_all(dir.join("sub")).unwrap();
        fs::write(dir.join("Dockerfile"), "FROM scratch\n").unwrap();
        fs::write(dir.join("sub/setup.sh"), "echo hi\n").unwrap();
        fs::write(dir.join(".hidden"), "x\n").unwrap();
        assert_eq!(
            setup_sha256(&dir).unwrap(),
            "e4ba85136fb032cc89b26489cbba886c892e7ada0ce0bd63b7e85334ad982ef0"
        );
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn an_agent_image_is_the_env_one_else_the_pushed_one_else_refused() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        std::env::remove_var("CEL_SANDBOX_DAYTONA_IMAGE");
        let e = agent_image(Api::V0).unwrap_err();
        assert!(
            e.0.contains("cel sandbox image push --provider daytona"),
            "{e:?}"
        );
        remember(Api::V0, &recipe_of("cel-agent-abc", "abc"), "img_1").unwrap();
        assert_eq!(
            agent_image(Api::V0).unwrap().as_deref(),
            Some("cel-agent-abc")
        );
        std::env::set_var("CEL_SANDBOX_DAYTONA_IMAGE", "mine");
        assert_eq!(agent_image(Api::V0).unwrap(), None);
        std::env::remove_var("CEL_SANDBOX_DAYTONA_IMAGE");
        fs::remove_dir_all(d).unwrap();
    }

    /// Each API has its own agent image: v2's default and variable are its
    /// own, a v0 snapshot is never booted on v2 (nor the other way), and
    /// `image status` reads the API a new sandbox goes to, with each key.
    #[test]
    fn each_api_has_its_own_agent_image_and_status_follows_the_new_api() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let root = d.join("root");
        fs::create_dir_all(root.join("docker/sandbox-base")).unwrap();
        fs::write(
            root.join("docker/sandbox-base/Dockerfile"),
            "FROM scratch\n",
        )
        .unwrap();
        let had = std::env::var_os("CEL_ROOT");
        std::env::set_var("CEL_ROOT", &root);
        for v in [
            "CEL_SANDBOX_DAYTONA_IMAGE",
            "CEL_SANDBOX_DAYTONA_V2_IMAGE",
            "CEL_SANDBOX_DAYTONA_API",
            "DAYTONA_API_KEY",
            "DAYTONA_V2_API_KEY",
            "DAYTONA_API_URL",
            "DAYTONA_V2_API_URL",
        ] {
            std::env::remove_var(v);
        }
        let (want, sha) = recipe().unwrap();
        remember(Api::V0, &recipe_of("cel-agent-old", "old"), "snap_0").unwrap();
        let e = agent_image(Api::V2).unwrap_err();
        assert!(
            e.0.contains("no agent image is registered with Daytona v2"),
            "{e:?}"
        );
        std::env::set_var("CEL_SANDBOX_DAYTONA_IMAGE", "v0-only");
        assert!(
            agent_image(Api::V2).is_err(),
            "v0's variable named a v2 image"
        );
        std::env::remove_var("CEL_SANDBOX_DAYTONA_IMAGE");
        remember(Api::V2, &recipe_of(&want, &sha), "img_2").unwrap();
        assert_eq!(
            agent_image(Api::V2).unwrap().as_deref(),
            Some(want.as_str())
        );
        assert_eq!(
            agent_image(Api::V0).unwrap().as_deref(),
            Some("cel-agent-old")
        );
        // No key: status reads v0 (behind); the v2 key in the key file:
        // it reads v2 (current), and names each key's variable and URL.
        let s = status().unwrap();
        assert_eq!(
            (s["api"].as_str(), s["current"].as_bool()),
            (Some("v0"), Some(false))
        );
        assert_eq!(s["configured"], false);
        let keys = crate::paths::keys();
        fs::create_dir_all(&keys).unwrap();
        fs::write(keys.join("lifecycle.env"), "DAYTONA_V2_API_KEY=k2\n").unwrap();
        let s = status().unwrap();
        assert_eq!(
            (s["api"].as_str(), s["current"].as_bool()),
            (Some("v2"), Some(true))
        );
        assert_eq!(s["keys"]["v2"]["configured"], true);
        assert_eq!(s["keys"]["v0"]["configured"], false);
        assert_eq!(s["keys"]["v2"]["var"], "DAYTONA_V2_API_KEY");
        assert_eq!(s["keys"]["v2"]["url"], "https://api.daytona.com");
        assert_eq!(s["keys"]["v0"]["url"], "https://app.daytona.io/api");
        // The owner's one key, the v0 one, serves v2 too: status reads v2
        // with it, and names the variable that holds it.
        fs::write(keys.join("lifecycle.env"), "DAYTONA_API_KEY=k0\n").unwrap();
        let s = status().unwrap();
        assert_eq!(
            (
                s["api"].as_str(),
                s["keys"]["v2"]["var"].as_str(),
                s["keys"]["v2"]["configured"].as_bool()
            ),
            (Some("v2"), Some("DAYTONA_API_KEY"), Some(true))
        );
        assert_eq!(s["keys"]["v0"]["var"], "DAYTONA_API_KEY");
        match had {
            Some(v) => std::env::set_var("CEL_ROOT", v),
            None => std::env::remove_var("CEL_ROOT"),
        }
        fs::remove_dir_all(d).unwrap();
    }

    /// A snapshot `push` built from another Dockerfile than the installed
    /// one is said with both names and the way to push; the installed one,
    /// and a snapshot of any other kind, say nothing.
    #[test]
    fn a_snapshot_behind_the_installed_recipe_is_said_with_both_names() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let root = d.join("root");
        fs::create_dir_all(root.join("docker/sandbox-base")).unwrap();
        fs::write(
            root.join("docker/sandbox-base/Dockerfile"),
            "FROM scratch\n",
        )
        .unwrap();
        let had = std::env::var_os("CEL_ROOT");
        std::env::set_var("CEL_ROOT", &root);
        let (want, sha) = recipe().unwrap();
        assert_eq!(want, format!("cel-agent-{sha}"));
        assert_eq!(sha, util::sha256_hex(b"FROM scratch\n"));
        assert_eq!(behind(Api::V0, &want), None);
        assert_eq!(behind(Api::V0, "my-own"), None);
        let line = behind(Api::V0, "cel-agent-old").unwrap();
        assert!(line.starts_with("snapshot "), "{line}");
        assert!(behind(Api::V2, "cel-agent-old")
            .unwrap()
            .starts_with("image "));
        assert!(
            line.contains("cel-agent-old") && line.contains(&want) && line.contains(REFRESH),
            "{line}"
        );
        assert!(!line.contains('\n'), "{line}");
        // What `cel update` reads: behind until the recipe's is the default,
        // and a failed try of this recipe is history once it is.
        let s = status().unwrap();
        assert_eq!(s["current"], false);
        assert_eq!(s["default"], Value::Null);
        remember(Api::V0, &recipe_of("cel-agent-old", "old"), "img_0").unwrap();
        write_json(
            &failed_file(Api::V0),
            &json!({"name": want, "sha256": sha, "why": "x", "at": 1}),
        )
        .unwrap();
        let s = status().unwrap();
        assert_eq!(s["current"], false);
        assert_eq!(s["default"]["name"], "cel-agent-old");
        assert_eq!(s["failed"]["why"], "x");
        remember(Api::V0, &recipe_of(&want, &sha), "img_1").unwrap();
        let s = status().unwrap();
        assert_eq!(s["current"], true);
        assert_eq!(s["failed"], Value::Null);
        assert_eq!(default_name(Api::V0).as_deref(), Some(want.as_str()));
        match had {
            Some(v) => std::env::set_var("CEL_ROOT", v),
            None => std::env::remove_var("CEL_ROOT"),
        }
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
