//! Reading a pipeline file from disk. The YAML is read by `lib/yaml.sh`
//! (`_yaml_json`, the JSON cache every YAML read on the plane goes through),
//! never by a second parser here; the workspace's products come from
//! `lib/workspace.sh` (`ws_product_names`) the same way.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use serde_json::Value;

/// `bash -c <script> cel-pipeline <CEL_ROOT> <args...>`: stdout, or the
/// first lines of what it said when it failed.
fn bash(script: &str, args: &[&str]) -> Result<String, String> {
    bash_in(READ_SECS, None, &[], script, args)
}

/// How long a read through bash (a file, the mailbox, a forge, a cost) may
/// take before it is stopped.
pub(crate) const READ_SECS: u64 = 30;

/// [`bash`] in the folder `dir` (else this one), with `env` set, stopped -
/// it and everything it started in its process group - when it has run
/// `secs` seconds (coreutils `timeout`): a call that hangs fails, saying
/// so, and holds up nothing after it.
pub(crate) fn bash_in(
    secs: u64,
    dir: Option<&Path>,
    env: &[(&str, &str)],
    script: &str,
    args: &[&str],
) -> Result<String, String> {
    let root = std::env::var("CEL_ROOT")
        .ok()
        .filter(|r| !r.is_empty())
        .ok_or("CEL_ROOT is not set: run it as cel pipeline")?;
    let mut cmd = Command::new("timeout");
    cmd.arg("--kill-after=5")
        .arg(secs.to_string())
        .arg("bash")
        .arg("-c")
        .arg(script)
        .arg("cel-pipeline")
        .arg(&root)
        .args(args)
        .envs(env.iter().copied())
        .stdin(Stdio::null());
    if let Some(d) = dir {
        cmd.current_dir(d);
    }
    let out = cmd.output().map_err(|e| format!("cannot run bash: {e}"))?;
    let text = |b: &[u8]| String::from_utf8_lossy(b).trim_end().to_string();
    if out.status.success() {
        Ok(text(&out.stdout))
    } else if matches!(out.status.code(), Some(124 | 137)) {
        Err(format!("it gave no answer in {secs}s, so it was stopped"))
    } else {
        let mut said = text(&out.stdout);
        if said.is_empty() {
            said = text(&out.stderr);
        }
        Err(said.lines().take(3).collect::<Vec<_>>().join(" / "))
    }
}

/// The file's YAML as JSON (null for an empty file). A file yq cannot read
/// is an error with yq's own words.
pub fn yaml_json(file: &Path) -> Result<Value, String> {
    let f = file.to_string_lossy();
    let path = bash(
        r#". "$1/lib/yaml.sh" || exit 3
if j="$(_yaml_json "$2")"; then printf '%s' "$j"; exit 0; fi
yq . "$2" 2>&1 >/dev/null | grep . || echo "yq could not read it"
exit 1"#,
        &[&f],
    )?;
    let text = std::fs::read_to_string(&path).map_err(|e| format!("cannot read {path}: {e}"))?;
    let mut docs = serde_json::Deserializer::from_str(&text).into_iter::<Value>();
    let first = match docs.next() {
        None => return Ok(Value::Null),
        Some(d) => d.map_err(|e| format!("its JSON form ({path}) does not parse: {e}"))?,
    };
    if docs.next().is_some() {
        return Err("it holds more than one YAML document (---): a pipeline file is one".into());
    }
    Ok(first)
}

/// A product's pipeline file: `<ws>/.cel/pipelines/<product>.yaml`.
pub fn pipeline_path(ws: &Path, product: &str) -> PathBuf {
    ws.join(".cel/pipelines").join(format!("{product}.yaml"))
}

/// A product's pipeline file as JSON; None when it has none. A file that
/// cannot be read as YAML is an error, saying so.
pub fn pipeline_file(ws: &Path, product: &str) -> Result<Option<Value>, String> {
    let path = pipeline_path(ws, product);
    if !path.is_file() {
        return Ok(None);
    }
    yaml_json(&path).map(Some).map_err(|e| {
        format!(
            "{product}'s pipeline file ({}) is not YAML that can be read: {e}",
            path.display()
        )
    })
}

/// The products of the workspace at `ws`, in workspace.yaml's order.
pub fn products(ws: &Path) -> Result<Vec<String>, String> {
    let w = ws.to_string_lossy();
    let out = bash(
        r#". "$1/lib/workspace.sh" || exit 3
ws_product_names "$2""#,
        &[&w],
    )?;
    Ok(out
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .map(String::from)
        .collect())
}

/// The nearest folder at or above `start` that holds a workspace.yaml.
pub fn ws_current(start: &Path) -> Option<PathBuf> {
    start
        .ancestors()
        .find(|d| d.parent().is_some() && d.join("workspace.yaml").is_file())
        .map(Path::to_path_buf)
}

/// The records of the mailbox of the workspace at `ws` (the inbox's own
/// rules for which workspace and which file), each line that parses as
/// JSON; none when it holds no mailbox yet. Fails when the folder names no
/// workspace or the file cannot be read.
pub fn mailbox_records(ws: &Path) -> Result<Vec<Value>, String> {
    let name =
        cel_inbox::workspace_at(&ws.to_string_lossy()).ok_or("this folder names no workspace")?;
    let mail = cel_format::mailboxes::open(&cel_format::mailbox::inbox_dir());
    let f = mail.path(&name);
    let bytes = match mail.bytes(&name) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(format!("cannot read the mailbox {}: {e}", f.display())),
    };
    Ok(String::from_utf8_lossy(&bytes)
        .split('\n')
        .filter_map(|l| serde_json::from_str(l).ok())
        .collect())
}

/// The workspace a pipeline file belongs to: `<ws>/.cel/pipelines/<f>`
/// with `<ws>/workspace.yaml` beside it.
pub fn ws_of(file: &Path) -> Option<PathBuf> {
    let dir = file.parent()?;
    if dir.file_name()? != "pipelines" {
        return None;
    }
    let cel = dir.parent()?;
    if cel.file_name()? != ".cel" {
        return None;
    }
    let ws = cel.parent()?;
    ws.join("workspace.yaml")
        .is_file()
        .then(|| ws.to_path_buf())
}

/// A workspace's pipeline files, sorted.
pub fn files_in(ws: &Path) -> Vec<PathBuf> {
    let dir = ws.join(".cel/pipelines");
    let mut out: Vec<PathBuf> = std::fs::read_dir(&dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "yaml") && p.is_file())
        .collect();
    out.sort();
    out
}
