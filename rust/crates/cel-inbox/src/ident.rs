//! Who is asking and which mailbox: the reader's identity from where it
//! stands, the workspace, and the registry. Workspace and registry files
//! are YAML that `lib/` reads through its JSON cache, so those answers come
//! from the same bash helpers (a bridge), never a second YAML reader.

use crate::sys;
use cel_format::json::{self, Value};
use std::cell::OnceCell;
use std::path::{Path, PathBuf};
use std::process::Stdio;

pub fn env(k: &str) -> Option<String> {
    std::env::var(k).ok().filter(|v| !v.is_empty())
}

pub fn data_home() -> String {
    env("XDG_DATA_HOME")
        .unwrap_or_else(|| format!("{}/.local/share", std::env::var("HOME").unwrap_or_default()))
}

/// `cel_alias_norm` (lib/common.sh): lowercase, `[a-z0-9_-]` with every
/// other run squeezed to one dash, from the first letter on, at most 32
/// characters, trailing dashes trimmed when shorter. Idempotent.
pub fn alias_norm(s: &str) -> String {
    let mut n = String::new();
    for b in s.bytes() {
        let c = b.to_ascii_lowercase();
        let c = if c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_' || c == b'-' {
            c as char
        } else {
            '-'
        };
        if c == '-' && n.ends_with('-') {
            continue;
        }
        n.push(c);
    }
    let n = match n.find(|c: char| c.is_ascii_lowercase()) {
        Some(i) => n[i..].to_string(),
        None => String::new(),
    };
    if n.len() >= 32 {
        // exactly 32 keeps a trailing dash: it is the alias herdr holds
        n[..32].to_string()
    } else {
        n.trim_end_matches('-').to_string()
    }
}

/// A LEFTOVER CEL_INBOX_DIR MISROUTES MAIL. A shell that kept a test probe's
/// `export CEL_INBOX_DIR=<tmp>` sends into a mailbox nobody reads and is
/// told "queued". Outside this checkout's own test suite ([`under_suite`])
/// the inbox must be this box's own; the refusal, as `cel inbox <sub>:
/// ...`, when it is not. lib/inbox.sh `_inbox_dir_check` says the same for
/// the bash helpers.
pub fn leftover_inbox_dir(sub: &str) -> Option<String> {
    let set = env("CEL_INBOX_DIR")?;
    let real = cel_format::mailbox::box_inbox_dir();
    let same = match (std::fs::canonicalize(&set), std::fs::canonicalize(&real)) {
        (Ok(a), Ok(b)) => a == b,
        _ => Path::new(&set).components().eq(real.components()),
    };
    (!same && !under_suite()).then(|| {
        format!(
            "cel inbox {sub}: CEL_INBOX_DIR points at {set}, not this box's inbox ({}) - mail there reaches no one. It is left over from a test or a probe: clear it with 'unset CEL_INBOX_DIR' (and drop it from your shell's exports), then run this again",
            real.display()
        )
    })
}

/// lib/common.sh `cel_under_suite`, the one test of "under the suite": an
/// ancestor is bash running this checkout's own tests/run.sh (the checkout
/// bin/cel names in CEL_ROOT), found in /proc. A variable a script sets
/// (CEL_SUITE_FENCE) proves nothing.
pub fn under_suite() -> bool {
    let Some(root) = env("CEL_ROOT") else {
        return false;
    };
    let Ok(runner) = std::fs::metadata(Path::new(&root).join("tests/run.sh")) else {
        return false;
    };
    let mut pid = std::process::id();
    for _ in 0..64 {
        if pid <= 1 {
            return false;
        }
        if runs_script(pid, &runner) {
            return true;
        }
        let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else {
            return false;
        };
        let Some(ppid) = stat
            .rfind(')')
            .and_then(|i| stat[i + 1..].split_whitespace().nth(1))
            .and_then(|p| p.parse().ok())
        else {
            return false;
        };
        pid = ppid;
    }
    false
}

/// Is <pid> bash with `runner` as its script (argv[1], read from its cwd)?
fn runs_script(pid: u32, runner: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    let exe = std::fs::read_link(format!("/proc/{pid}/exe")).unwrap_or_default();
    if exe.file_name().and_then(|n| n.to_str()) != Some("bash") {
        return false;
    }
    let Ok(raw) = std::fs::read(format!("/proc/{pid}/cmdline")) else {
        return false;
    };
    let Some(script) = raw.split(|b| *b == 0).nth(1) else {
        return false;
    };
    let script = Path::new(std::str::from_utf8(script).unwrap_or(""));
    let script = if script.is_absolute() {
        script.to_path_buf()
    } else {
        Path::new(&format!("/proc/{pid}/cwd")).join(script)
    };
    std::fs::metadata(script).is_ok_and(|m| m.dev() == runner.dev() && m.ino() == runner.ino())
}

/// The shell's `$PWD`: the inherited one when it names this directory,
/// else the real path.
pub fn pwd() -> String {
    use std::os::unix::fs::MetadataExt;
    if let Some(p) = env("PWD") {
        if p.starts_with('/') {
            if let (Ok(a), Ok(b)) = (std::fs::metadata(&p), std::fs::metadata(".")) {
                if a.dev() == b.dev() && a.ino() == b.ino() {
                    return p;
                }
            }
        }
    }
    std::env::current_dir()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default()
}

fn dirname(d: &str) -> String {
    match d.rfind('/') {
        Some(0) | None => "/".into(),
        Some(i) => d[..i].to_string(),
    }
}

/// `ws_current`: the nearest directory at or above `start` holding a
/// workspace.yaml.
pub fn ws_current(start: &str) -> Option<String> {
    if !Path::new(start).is_dir() {
        return None;
    }
    let mut d = start.trim_end_matches('/').to_string();
    if d.is_empty() {
        d = "/".into();
    }
    while d != "/" {
        if Path::new(&d).join("workspace.yaml").is_file() {
            return Some(d);
        }
        d = dirname(&d);
    }
    None
}

/// Runs `script` in bash with lib/ at hand, `$1..` = `args`; stdout with
/// trailing newlines removed (as `$( )` does), and whether it succeeded.
pub fn bash(script: &str, args: &[&str], quiet: bool) -> (bool, String) {
    let root = std::env::var("CEL_ROOT").unwrap_or_default();
    let mut c = sys::command("bash");
    c.arg("-c")
        .arg(format!("L={}/lib; {script}", shell_quote(&root)))
        .arg("cel-inbox")
        .args(args)
        .stdin(Stdio::null());
    if quiet {
        c.stderr(Stdio::null());
    }
    match c.output() {
        Ok(o) => {
            let mut s = String::from_utf8_lossy(&o.stdout).into_owned();
            while s.ends_with('\n') {
                s.pop();
            }
            (o.status.success(), s)
        }
        Err(_) => (false, String::new()),
    }
}

pub fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// Everything a command asks about who and where, each found once.
pub struct Ctx {
    /// Where mail is read: the inbox.
    pub dir: PathBuf,
    /// Where `send` writes: the inbox itself on the host; inside a sandbox,
    /// the outbox the host's relay carries up.
    pub out: PathBuf,
    pub pwd: String,
    /// Inside a sandbox (`cel-agent`): its one workspace, named by the
    /// launcher. The registry is that workspace alone and nothing asks bash.
    sandbox: Option<String>,
    me: OnceCell<String>,
    registry: OnceCell<Vec<String>>,
}

impl Ctx {
    pub fn new() -> Ctx {
        let dir = cel_format::mailbox::inbox_dir();
        Ctx {
            out: dir.clone(),
            dir,
            pwd: pwd(),
            sandbox: None,
            me: OnceCell::new(),
            registry: OnceCell::new(),
        }
    }

    /// The context inside a sandbox: who (`CEL_INBOX_ME`), which workspace
    /// (`CEL_INBOX_WS`), the inbox (`CEL_INBOX_DIR`, filled by the host's
    /// relay) and the outbox (`CEL_OUTBOX_DIR`, emptied by it). The sandbox
    /// launcher sets all four; a missing one is refused, never guessed.
    pub fn sandbox() -> Result<Ctx, String> {
        let need = |k: &str| {
            env(k).ok_or_else(|| format!("{k} is not set (the sandbox launcher sets it)"))
        };
        let ws = need("CEL_INBOX_WS")?;
        need("CEL_INBOX_ME")?;
        need("CEL_INBOX_DIR")?;
        let out = PathBuf::from(need("CEL_OUTBOX_DIR")?);
        Ok(Ctx {
            dir: cel_format::mailbox::inbox_dir(),
            out,
            pwd: pwd(),
            sandbox: Some(ws),
            me: OnceCell::new(),
            registry: OnceCell::new(),
        })
    }

    /// The sandbox's own workspace; None on the host.
    pub fn sandbox_ws(&self) -> Option<&str> {
        self.sandbox.as_deref()
    }

    /// `_inbox_me`: CEL_INBOX_ME, the core role and dir, then
    /// the workspace layout under the cwd, else the herdr pane's name.
    pub fn me(&self) -> &str {
        self.me.get_or_init(|| self.derive_me())
    }

    fn derive_me(&self) -> String {
        if let Some(m) = env("CEL_INBOX_ME") {
            return alias_norm(&m);
        }
        let p = &self.pwd;
        if env("CEL_ROLE").as_deref() == Some("core") {
            return "root".into();
        }
        let under = |c: &str| p == c || p.starts_with(&format!("{c}/"));
        let core = env("CEL_CORE_DIR").unwrap_or_else(|| format!("{}/cel/core", data_home()));
        if under(&core) {
            return "root".into();
        }
        let Some(d) = ws_current(p) else {
            return pane_name();
        };
        for sub in ["products", "repos"] {
            if let Some(rest) = p.strip_prefix(&format!("{d}/{sub}/")) {
                let repo = rest.split('/').next().unwrap_or("");
                if !repo.is_empty() {
                    return alias_norm(&format!("{repo}-orch"));
                }
            }
        }
        lead_mailbox(&d, p).unwrap_or_else(|| "root".into())
    }

    /// `_inbox_ws`: the name given, CEL_INBOX_WS, the cwd's workspace, or
    /// `default`. A send always has somewhere to go.
    pub fn ws(&self, name: &str) -> String {
        if !name.is_empty() {
            return name.into();
        }
        if let Some(w) = &self.sandbox {
            return w.clone();
        }
        if let Some(w) = env("CEL_INBOX_WS") {
            return w;
        }
        match ws_current(&self.pwd).map(|d| ws_name(&d)) {
            Some(n) if !n.is_empty() => n,
            _ => "default".into(),
        }
    }

    /// `_inbox_ws_here`: the name given or the cwd's workspace; None when
    /// standing here names none. A read must not guess. Inside a sandbox the
    /// launcher has named it.
    pub fn ws_here(&self, name: &str) -> Option<String> {
        if !name.is_empty() {
            return Some(name.into());
        }
        if let Some(w) = &self.sandbox {
            return Some(w.clone());
        }
        let n = ws_name(&ws_current(&self.pwd)?);
        (!n.is_empty()).then_some(n)
    }

    /// The registered workspaces (`registry_names`), empty when unreadable;
    /// inside a sandbox, its own workspace alone.
    pub fn registry(&self) -> &[String] {
        self.registry.get_or_init(|| {
            if let Some(w) = &self.sandbox {
                return vec![w.clone()];
            }
            let (_, out) = bash(
                ". \"$L/registry.sh\"; registry_names 2>/dev/null || true",
                &[],
                false,
            );
            out.lines()
                .filter(|l| !l.is_empty())
                .map(str::to_string)
                .collect()
        })
    }

    /// `_inbox_every_ws`: the registry, plus `extra` when it lists it not.
    pub fn every_ws(&self, extra: &str) -> Vec<String> {
        let mut v = self.registry().to_vec();
        if !extra.is_empty() && !v.iter().any(|n| n == extra) {
            v.push(extra.into());
        }
        v
    }

    /// The executables of the agent runtimes (`agent_get <a> bin` for every
    /// manifest agent); inside a sandbox, `CEL_AGENT_RUNTIME_BINS`, which the
    /// launcher sets, since the manifest is not there.
    pub fn runtime_bins(&self) -> Vec<String> {
        let list = if self.sandbox.is_some() {
            env("CEL_AGENT_RUNTIME_BINS").unwrap_or_default()
        } else {
            bash(
                ". \"$L/manifest.sh\"; for a in $(agent_names 2>/dev/null); do agent_get \"$a\" bin; done",
                &[],
                true,
            )
            .1
        };
        list.split_whitespace().map(str::to_string).collect()
    }
}

impl Default for Ctx {
    fn default() -> Self {
        Self::new()
    }
}

/// `<ws>/.cel/products/<p>/lead[/...]`: where a product's lead stands
/// (`cel agent start lead`), and its mailbox is `<p>-lead` - never root's.
fn lead_mailbox(d: &str, p: &str) -> Option<String> {
    let rest = p.strip_prefix(&format!("{d}/.cel/products/"))?;
    let mut parts = rest.splitn(3, '/');
    let prod = parts.next().filter(|s| !s.is_empty())?;
    (parts.next() == Some("lead")).then(|| alias_norm(&format!("{prod}-lead")))
}

/// `ws_name <dir>`: the workspace's `name:`.
pub fn ws_name(d: &str) -> String {
    bash(". \"$L/workspace.sh\"; ws_name \"$1\"", &[d], false).1
}

/// Outside any workspace: the label a human sees for this herdr workspace,
/// else the pane id, else `unknown`.
pub fn pane_name() -> String {
    let mut label = String::new();
    if let Some(id) = env("HERDR_WORKSPACE_ID") {
        if sys::have("herdr") && sys::have("jq") {
            if let Ok(o) = sys::command("herdr")
                .args(["workspace", "list"])
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
            {
                if let Ok(v) = json::parse(&String::from_utf8_lossy(&o.stdout)) {
                    let found = match v.get("result").and_then(|r| r.get("workspaces")) {
                        Some(Value::Arr(ws)) => ws
                            .iter()
                            .find(|w| w.get_str("workspace_id") == Some(id.as_str()))
                            .and_then(|w| w.get("label"))
                            .filter(|l| l.truthy())
                            .map(Value::interp),
                        _ => None,
                    };
                    label = found
                        .unwrap_or_default()
                        .lines()
                        .next()
                        .unwrap_or("")
                        .to_string();
                }
            }
        }
    }
    if label.is_empty() {
        label = env("HERDR_PANE_ID").unwrap_or_else(|| "unknown".into());
    }
    alias_norm(&label)
}

/// Every managed agent's name, or None when discovery could not answer
/// (`_inbox_roster`, kept in lib/inbox.sh).
pub fn roster() -> Option<String> {
    let (ok, out) = bash(". \"$L/inbox.sh\"; _inbox_roster", &[], false);
    ok.then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn alias_norm_is_the_shell_rule() {
        assert_eq!(alias_norm("Games-Orch"), "games-orch");
        assert_eq!(alias_norm("w1:p1"), "w1-p1");
        assert_eq!(alias_norm("--9x  y--"), "x-y");
        assert_eq!(alias_norm("123"), "");
        assert_eq!(alias_norm("ä-b"), "b");
        let long = "celestial-ah-261202-rust-r2-inbox-extra";
        assert_eq!(alias_norm(long), "celestial-ah-261202-rust-r2-inbo");
        // a cut that falls right after a dash keeps it, and stays put
        let cut = "abcdefghij-abcdefghij-abcdefghi-xyz";
        let once = alias_norm(cut);
        assert_eq!(once, "abcdefghij-abcdefghij-abcdefghi-");
        assert_eq!(alias_norm(&once), once);
    }

    #[test]
    fn dirname_walks_to_root() {
        assert_eq!(dirname("/a/b"), "/a");
        assert_eq!(dirname("/a"), "/");
    }

    #[test]
    fn lead_mailbox_is_its_products_lead() {
        assert_eq!(
            lead_mailbox("/w", "/w/.cel/products/atlas/lead").as_deref(),
            Some("atlas-lead")
        );
        assert_eq!(
            lead_mailbox("/w", "/w/.cel/products/atlas/lead/notes").as_deref(),
            Some("atlas-lead")
        );
        assert_eq!(lead_mailbox("/w", "/w/.cel/products/atlas"), None);
        assert_eq!(lead_mailbox("/w", "/w/.cel/products/atlas/leader"), None);
        assert_eq!(lead_mailbox("/w", "/w/.cel/products//lead"), None);
        assert_eq!(lead_mailbox("/w", "/w/.cel/solo/atlas/lead"), None);
    }
}
