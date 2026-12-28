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

/// cel's state folder: `${XDG_STATE_HOME:-$HOME/.local/state}/cel` (what lib/ writes
/// its records to). Nothing here is mail.
pub fn state_dir() -> PathBuf {
    let base = env("XDG_STATE_HOME")
        .unwrap_or_else(|| format!("{}/.local/state", std::env::var("HOME").unwrap_or_default()));
    PathBuf::from(base).join("cel")
}

pub fn data_home() -> String {
    env("XDG_DATA_HOME")
        .unwrap_or_else(|| format!("{}/.local/share", std::env::var("HOME").unwrap_or_default()))
}

/// The registry's file, the box's list of workspaces (`CEL_REGISTRY` in lib/registry.sh).
pub fn registry_file() -> PathBuf {
    env("CEL_REGISTRY").map_or_else(
        || Path::new(&data_home()).join("cel/registry.yaml"),
        PathBuf::from,
    )
}

/// An I/O failure as a reason a person can read: the system's words without its error number.
fn io_text(e: &std::io::Error) -> String {
    let s = e.to_string();
    match s.find(" (os error") {
        Some(i) => s[..i].to_string(),
        None => s,
    }
}

/// [`io_text`], with the one case a file can be missing for named as it is.
fn io_why(e: &std::io::Error) -> String {
    match e.kind() {
        std::io::ErrorKind::NotFound => "there is no such file".into(),
        _ => io_text(e),
    }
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
/// ...`, when it is not.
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

/// lib/common.sh `cel_under_suite`, the one test of "under the suite": the
/// process holds the token tests/run.sh made for its run (CEL_SUITE_GRANT),
/// which is what the run's own `.token` file (in the folder CEL_SUITE_FENCE
/// names) holds; that run's `.runner` is this checkout's own tests/run.sh
/// (the checkout bin/cel names in CEL_ROOT); and a live runner HOLDS AN EXCLUSIVE
/// LOCK on `.token` now (files someone wrote have no holder). Ancestry proves
/// nothing. A same-user process that writes the files, holds the lock and
/// exports the variables is accepted: it gains nothing that user did not
/// already have.
pub fn under_suite() -> bool {
    let (Some(token), Some(fence), Some(root)) = (
        env("CEL_SUITE_GRANT"),
        env("CEL_SUITE_FENCE"),
        env("CEL_ROOT"),
    ) else {
        return false;
    };
    under_suite_with(&token, Path::new(&fence), Path::new(&root))
}

/// [`under_suite`] for a token, a run folder and a checkout it is given.
pub fn under_suite_with(token: &str, fence: &Path, root: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    if token.len() < 32 || !fence.is_absolute() {
        return false;
    }
    let Ok(runner) = std::fs::metadata(root.join("tests/run.sh")) else {
        return false;
    };
    let Ok(me) = std::fs::metadata("/proc/self").map(|m| m.uid()) else {
        return false;
    };
    let owned = |p: &Path, dir: bool| {
        std::fs::symlink_metadata(p)
            .is_ok_and(|m| !m.file_type().is_symlink() && m.uid() == me && m.is_dir() == dir)
    };
    let (token_file, runner_file) = (fence.join(".token"), fence.join(".runner"));
    if !(owned(fence, true) && owned(&token_file, false) && owned(&runner_file, false)) {
        return false;
    }
    let (Ok(want), Ok(named)) = (
        std::fs::read_to_string(&token_file),
        std::fs::read_to_string(&runner_file),
    ) else {
        return false;
    };
    want.trim_end_matches('\n') == token
        && std::fs::metadata(named.trim_end_matches('\n'))
            .is_ok_and(|m| m.dev() == runner.dev() && m.ino() == runner.ino())
        && lock_held(&token_file)
}

/// Is an exclusive lock held on `file`? The probe takes a SHARED lock (`flock -s -n -E 200`): concurrent
/// probes share it and never collide, and it fails with 200 only while the runner's exclusive lock is
/// there (lib/common.sh `suite_token_locked`).
fn lock_held(file: &Path) -> bool {
    lock_held_by(&["/usr/bin/flock", "flock"], file)
}

/// [`lock_held`] with the flock programs to ask, in order. The first one that can be started answers;
/// the next is asked only when a program cannot be started (as lib/common.sh and tools/under-suite.mjs do:
/// a PATH flock never overrules the system's answer).
fn lock_held_by(flocks: &[&str], file: &Path) -> bool {
    for bin in flocks {
        if let Ok(s) = std::process::Command::new(bin)
            .args(["-s", "-n", "-E", "200"])
            .arg(file)
            .arg("/bin/true")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
        {
            return s.code() == Some(200);
        }
    }
    false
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
    bash_within(script, args, quiet, None)
}

/// [`bash`] with an optional deadline. Past it the script's whole process
/// group is killed and the answer is a failure, so a caller that asks bash
/// a yes-or-no question gets "no" from a hang, never a wait.
pub fn bash_within(
    script: &str,
    args: &[&str],
    quiet: bool,
    deadline: Option<std::time::Duration>,
) -> (bool, String) {
    use std::io::Read;
    use std::os::unix::process::CommandExt;
    let root = std::env::var("CEL_ROOT").unwrap_or_default();
    let mut c = sys::command("bash");
    c.arg("-c")
        .arg(format!("L={}/lib; {script}", shell_quote(&root)))
        .arg("cel-inbox")
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped());
    if quiet {
        c.stderr(Stdio::null());
    }
    if deadline.is_some() {
        c.process_group(0);
    }
    let Ok(mut child) = c.spawn() else {
        return (false, String::new());
    };
    let mut out = child.stdout.take().expect("piped stdout");
    let reader = std::thread::spawn(move || {
        let mut b = Vec::new();
        let _ = out.read_to_end(&mut b);
        b
    });
    let status = match deadline {
        None => child.wait().ok(),
        Some(d) => {
            let end = std::time::Instant::now() + d;
            loop {
                match child.try_wait() {
                    Ok(Some(s)) => break Some(s),
                    Ok(None) if std::time::Instant::now() < end => {
                        std::thread::sleep(std::time::Duration::from_millis(10))
                    }
                    _ => {
                        sys::kill_group(child.id() as i32);
                        let _ = child.wait();
                        return (false, String::new());
                    }
                }
            }
        }
    };
    let mut s = String::from_utf8_lossy(&reader.join().unwrap_or_default()).into_owned();
    while s.ends_with('\n') {
        s.pop();
    }
    (status.is_some_and(|s| s.success()), s)
}

pub fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// Everything a command asks about who and where, each found once.
pub struct Ctx {
    /// Where mail is read: the inbox.
    pub dir: PathBuf,
    /// The inbox's mailboxes.
    pub mail: Box<dyn cel_format::mailboxes::Mailboxes>,
    /// Where `send` writes: the inbox itself on the host; inside a sandbox,
    /// the outbox the host's relay carries up.
    pub out: PathBuf,
    pub pwd: String,
    /// Inside a sandbox (`cel-agent`): its one workspace, named by the
    /// launcher. The registry is that workspace alone and nothing asks bash.
    sandbox: Option<String>,
    me: OnceCell<String>,
    /// None when the registry cannot be read: not the same as no workspace registered.
    registry: OnceCell<Option<Vec<String>>>,
}

/// `names`, and `extra` too when it is set and not among them.
pub fn with_extra(mut names: Vec<String>, extra: &str) -> Vec<String> {
    if !extra.is_empty() && !names.iter().any(|n| n == extra) {
        names.push(extra.into());
    }
    names
}

impl Ctx {
    pub fn new() -> Ctx {
        let dir = cel_format::mailbox::inbox_dir();
        Ctx {
            out: dir.clone(),
            mail: cel_format::mailboxes::open(&dir),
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
        let dir = cel_format::mailbox::inbox_dir();
        Ok(Ctx {
            mail: cel_format::mailboxes::open(&dir),
            dir,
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

    /// Who this is: CEL_INBOX_ME, the core role and dir, then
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

    /// The workspace a command names: the name given, else (inside a sandbox) its own, else
    /// CEL_INBOX_WS, else the cwd's workspace. None when none of those names one. A send with
    /// None is refused, or for root takes the first registered workspace (send::send_workspace).
    pub fn named_ws(&self, name: &str) -> Option<String> {
        if !name.is_empty() {
            return Some(name.into());
        }
        if let Some(w) = &self.sandbox {
            return Some(w.clone());
        }
        if let Some(w) = env("CEL_INBOX_WS") {
            return Some(w);
        }
        match ws_current(&self.pwd).map(|d| ws_name(&d)) {
            Some(n) if !n.is_empty() => Some(n),
            _ => None,
        }
    }

    /// The mailbox a read or a maintenance verb works on when it names none: [`Ctx::named_ws`],
    /// else `default`. A SEND NEVER TAKES THIS fallback.
    pub fn ws(&self, name: &str) -> String {
        self.named_ws(name).unwrap_or_else(|| "default".into())
    }

    /// The mailbox a read names: the name given or the cwd's workspace; None when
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
        self.registry_known().unwrap_or(&[])
    }

    /// The registered workspaces, read once; None when the registry cannot be read.
    pub fn registry_known(&self) -> Option<&[String]> {
        self.registry.get_or_init(|| self.registry_now()).as_deref()
    }

    /// The registered workspaces as the registry has them at this moment; None when it
    /// is not there or cannot be read, which is not the same as an empty one. A file with
    /// no document in it (cut to nothing by an editor or a full disk) says nothing about
    /// workspaces and is not read either; `workspaces: {}` says that there are none.
    pub fn registry_now(&self) -> Option<Vec<String>> {
        if let Some(w) = &self.sandbox {
            return Some(vec![w.clone()]);
        }
        let script = ". \"$L/registry.sh\"; [ -f \"$CEL_REGISTRY\" ] && names=\"$(registry_names 2>/dev/null)\" || exit 1; \
            [ -n \"$names\" ] || [ \"$(_yqr -r '.workspaces | type' \"$CEL_REGISTRY\" 2>/dev/null)\" = object ] || exit 1; \
            printf '%s\\n' \"$names\"";
        let (true, out) = bash(script, &[], false) else {
            return None;
        };
        Some(
            out.lines()
                .filter(|l| !l.is_empty())
                .map(str::to_string)
                .collect(),
        )
    }

    /// What a sweep of every workspace has to say when the registry could not be read: it
    /// knew of none, so "nothing in any workspace" would be untrue. None when it was read.
    pub fn registry_unknown(&self) -> Option<String> {
        self.registry_known().is_none().then(|| {
            format!(
                "the registry {} is not there or cannot be read, so which workspaces there are is not known",
                registry_file().display()
            )
        })
    }

    /// Why the registry cannot be read, for a line that names it: the file's own failure, yq
    /// missing from PATH, a file with no document in it, or one that is not a registry. Asked
    /// only when a line is about to be written, so the probe costs nothing while all is well.
    pub fn registry_why(&self) -> String {
        let file = registry_file();
        match std::fs::metadata(&file) {
            Err(e) => return io_why(&e),
            Ok(m) if !m.is_file() => return "it is not a file".into(),
            Ok(_) => {}
        }
        if let Err(e) = std::fs::File::open(&file) {
            return io_why(&e);
        }
        if !sys::have("yq") {
            return "yq is not on PATH".into();
        }
        match std::process::Command::new("yq")
            .args(["-c", "."])
            .arg(&file)
            .stdin(std::process::Stdio::null())
            .output()
        {
            Ok(o) if !o.status.success() => {
                let err = String::from_utf8_lossy(&o.stderr);
                match err.lines().map(str::trim).find(|l| !l.is_empty()) {
                    Some(line) => format!("it could not be parsed: {line}"),
                    None => "it could not be parsed".into(),
                }
            }
            Ok(o) if o.stdout.iter().all(u8::is_ascii_whitespace) => {
                "it has no document in it".into()
            }
            Ok(_) => "it is not a workspace registry".into(),
            Err(e) => format!("yq could not be run: {}", io_text(&e)),
        }
    }

    /// The mailboxes a sweep reads: the registry, plus `extra` when it lists it not.
    pub fn every_ws(&self, extra: &str) -> Vec<String> {
        with_extra(self.registry().to_vec(), extra)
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

    /// AN AGENT READS ITS OWN MAIL. `read` for someone else moves their
    /// cursor (their mail is gone before they see it), `watch` and `open`
    /// print it, `wait` holds their one waiter's lock, `count` reports their
    /// backlog and `resolve --all` closes their items. So the mailbox a
    /// command reads - `--for`, or with none the reader derived from
    /// CEL_INBOX_ME and the cwd ([`Ctx::me`]) - is a person's or a service's
    /// choice, never an agent's: an agent's is its launch's, and anything
    /// else is refused, as `cel inbox <sub>: ...`. An agent is a process
    /// whose own environment carries CEL_ROLE or CEL_ROLE_FILE, or one with
    /// an ancestor whose environment - fixed at its exec - carries a launch
    /// marker (those, or CEL_INBOX_ME: `cel agent start` sets them), so
    /// unsetting CEL_ROLE alone, or `env -u CEL_ROLE`, changes nothing.
    /// (CEL_INBOX_ME in this process's own environment is how a person
    /// names the reader they are, so it alone is no mark here.) Its mailbox
    /// is the CEL_INBOX_ME of the nearest ancestor carrying CEL_ROLE (its
    /// launch), which a later export or `CEL_INBOX_ME=root` in a script
    /// does not move, else [`Ctx::me`].
    /// Inside a sandbox every process is the launcher's agent. Core is no
    /// exception: root, the one mailbox it reads, is its own.
    /// THE LIMIT: a process that sheds every marker and detaches from its
    /// launch (a double fork, systemd-run) looks like a person - the
    /// same-user boundary docs/inbox.md states. A best effort; the
    /// guard refuses the spellings too (lib/guard.sh `_guard_inbox_for`).
    pub fn for_refused(&self, sub: &str, who: &str) -> Option<String> {
        let own = self.agent_mailbox()?;
        (who != own).then(|| refusal(sub, who, &own))
    }

    /// [`Ctx::for_refused`] for `count`, with its one exception: the plain
    /// count (a number - no message, no cursor moved; never `--json`, whose
    /// items carry the messages) of a reviewer's mailbox, asked by the agent
    /// that owns the reviewer's pull request. Retiring a reviewer proves its
    /// mail is all read first (tools/reviewers/retire.mjs), and `cel pr land`
    /// and `cel agent stop reviewer` run as that agent. Who owns it is
    /// lib/reviewer-retirement.sh `reviewer_count_owner`'s answer, the one
    /// the guard asks too (lib/guard.sh `_guard_inbox_for`).
    pub fn count_refused(&self, who: &str, json: bool) -> Option<String> {
        let own = self.agent_mailbox()?;
        if who == own || (!json && reviewer_count_owner(who, &own, &self.agent_workspace())) {
            return None;
        }
        Some(refusal("count", who, &own))
    }

    /// The workspace directory this agent was launched in: its launch's
    /// CEL_WORKSPACE (fixed at that exec, as its mailbox is), else this
    /// process's own when it is the launch; empty when neither names one,
    /// and inside a sandbox (no receipts there). Never a receipt's or a
    /// workspace.yaml's own word.
    fn agent_workspace(&self) -> String {
        if self.sandbox.is_some() {
            return String::new();
        }
        match launch_scan().0 {
            Some(e) => environ_value(&e, "CEL_WORKSPACE").unwrap_or_default(),
            None => env("CEL_WORKSPACE").unwrap_or_default(),
        }
    }

    /// The mailbox this process reads as when it is an agent; None for a
    /// person's shell or a service. `cel pipeline key` gives an agent its
    /// own step's key alone by the same rule.
    pub fn agent_mailbox(&self) -> Option<String> {
        match self.process_of() {
            ProcessOf::NoAgent => None,
            ProcessOf::Agent(own) => Some(own),
            ProcessOf::Untold => Some(self.me().to_string()),
        }
    }

    /// Whose process this is, by its launch.
    fn process_of(&self) -> ProcessOf {
        if self.sandbox.is_some() {
            return ProcessOf::Agent(self.me().to_string());
        }
        let (launch, marked) = launch_scan();
        if !marked && !OWN_MARKERS.iter().any(|k| env(k).is_some()) {
            return ProcessOf::NoAgent;
        }
        // A word is a mailbox, or core's role, whose mailbox is root.
        let named = |get: &dyn Fn(&str) -> Option<String>| {
            get("CEL_INBOX_ME")
                .map(|m| alias_norm(&m))
                .filter(|m| !m.is_empty())
                .or_else(|| (get("CEL_ROLE")? == "core").then(|| "root".to_string()))
        };
        match launch {
            // what this process says of itself does not stand in for its launch
            Some(e) => named(&|k| environ_value(&e, k)),
            None => named(&|k| env(k)),
        }
        .map_or(ProcessOf::Untold, ProcessOf::Agent)
    }

    /// WHO SIGNS what `cel inbox <sub>` writes: a message's sender, a notice's
    /// asker, a resolution's `by`. An agent acts on what root and the owner say,
    /// so an agent's process signs with the name its launch gave it: never with
    /// what its shell's environment or folder suggests (a runtime's helper shell
    /// can lack the launch's marks, and its mail went out as root's), and with no
    /// other name it is given (`named`, from --from or --by). When its launch names
    /// no mailbox nothing is written. A person and a service sign as they like.
    /// cel's own commands name whoever they send for ([`SENT_BY_CEL`]).
    pub fn signer(&self, sub: &str, named: &str) -> Result<String, String> {
        // Inside a sandbox a name given is passed over, not refused: the host's relay
        // stamps this agent's own on all it carries up.
        if self.sandbox.is_some() {
            return Ok(self.me().to_string());
        }
        if let Some(for_whom) = env(SENT_BY_CEL) {
            if !named.is_empty() {
                return Ok(named.into());
            }
            if for_whom != "1" {
                return Ok(alias_norm(&for_whom));
            }
        }
        match self.process_of() {
            ProcessOf::NoAgent if named.is_empty() => Ok(self.me().to_string()),
            ProcessOf::NoAgent => Ok(named.into()),
            ProcessOf::Agent(own) if named.is_empty() || alias_norm(named) == own => Ok(own),
            ProcessOf::Agent(own) => Err(format!(
                "cel inbox {sub}: this is {own}'s process, and what it writes is signed {own}, never {named} - nothing was written. Leave the name out"
            )),
            ProcessOf::Untold => Err(format!(
                "cel inbox {sub}: this is an agent's process, but its launch names no mailbox, so nothing it writes can be signed - nothing was written. Run it from the agent's own shell"
            )),
        }
    }

    /// Records a caller formed itself name their own senders, so an agent hands
    /// them in through cel's own commands alone.
    pub fn records_refused(&self) -> Option<String> {
        let agent = !matches!(self.process_of(), ProcessOf::NoAgent);
        (agent && env(SENT_BY_CEL).is_none()).then(|| {
            "cel inbox append: these records name their own senders, so an agent files them through cel's commands (cel inbox send, cel decide) - nothing was written".to_string()
        })
    }
}

/// Whose process one is.
enum ProcessOf {
    /// A person's shell or a service.
    NoAgent,
    /// The agent with this mailbox.
    Agent(String),
    /// An agent's, whose launch names no mailbox.
    Untold,
}

/// Set for `cel inbox` by cel's own commands, on the one process they run (lib/rt.sh
/// `cmd_inbox`): mail for the steward, a decision, a team or a talk, sent
/// by whoever ran the command. Its value is the name cel acts for, or 1 where the
/// words name it. The guard refuses it, as every CEL_ variable, on a line an agent types.
pub const SENT_BY_CEL: &str = "CEL_SENT_BY_CEL";

fn refusal(sub: &str, who: &str, own: &str) -> String {
    format!(
        "cel inbox {sub}: mailbox {who} is not this agent's ({own}) - an agent reads only its own mail, and reading another's moves their cursor before they see it. Drop --for and leave CEL_INBOX_ME as your launch set it, or ask {who} with cel inbox send {who} \"<what you need>\""
    )
}

/// Does mailbox `own`, launched in workspace `ws`, own reviewer `who`?
/// lib/reviewer-retirement.sh `reviewer_count_owner` decides, for this and
/// the guard alike. Bounded: past 10 seconds the bash is killed and the
/// answer is no, so a hang refuses the count rather than holding it.
fn reviewer_count_owner(who: &str, own: &str, ws: &str) -> bool {
    bash_within(
        ". \"$L/workspace.sh\" && . \"$L/rex.sh\" && . \"$L/reviewer-retirement.sh\" && reviewer_count_owner \"$1\" \"$2\" \"$3\"",
        &[who, own, ws],
        true,
        Some(std::time::Duration::from_secs(10)),
    )
    .0
}

impl Default for Ctx {
    fn default() -> Self {
        Self::new()
    }
}

/// What `cel agent start` puts in every agent's launch environment; any of
/// them on an ancestor marks an agent.
const LAUNCH_MARKERS: &[&str] = &["CEL_ROLE", "CEL_INBOX_ME", "CEL_ROLE_FILE"];
/// The ones that mark this process itself.
const OWN_MARKERS: &[&str] = &["CEL_ROLE", "CEL_ROLE_FILE"];

/// This process's ancestry: the environment of its agent launch (the
/// nearest ancestor, from the parent up, carrying CEL_ROLE), and whether
/// any ancestor carries a launch marker. Under this checkout's suite the
/// ancestry is the developer's (an agent, often), so there only a fixture
/// proc root (CEL_PROC_DIR) is walked, as lib/identity.sh does.
fn launch_scan() -> (Option<Vec<u8>>, bool) {
    let start = std::os::unix::process::parent_id();
    if under_suite() {
        return match env("CEL_PROC_DIR") {
            Some(r) => launch_in(Path::new(&r), start),
            None => (None, false),
        };
    }
    launch_in(Path::new("/proc"), start)
}

/// Walks `<root>/<pid>` upward from `start`, at most 64 steps.
fn launch_in(root: &Path, start: u32) -> (Option<Vec<u8>>, bool) {
    let (mut pid, mut marked) = (start, false);
    for _ in 0..64 {
        if pid <= 1 {
            break;
        }
        let dir = root.join(pid.to_string());
        if let Ok(e) = std::fs::read(dir.join("environ")) {
            if environ_value(&e, "CEL_ROLE").is_some() {
                return (Some(e), true);
            }
            marked |= LAUNCH_MARKERS
                .iter()
                .any(|k| environ_value(&e, k).is_some());
        }
        let Some(next) = std::fs::read_to_string(dir.join("stat"))
            .ok()
            .and_then(|s| {
                s.rfind(')')
                    .and_then(|i| s[i + 1..].split_whitespace().nth(1))
                    .and_then(|p| p.parse().ok())
            })
        else {
            break;
        };
        pid = next;
    }
    (None, marked)
}

/// `NAME`'s non-empty value in a NUL-separated environment.
fn environ_value(environ: &[u8], name: &str) -> Option<String> {
    environ.split(|b| *b == 0).find_map(|kv| {
        let v = kv.strip_prefix(name.as_bytes())?.strip_prefix(b"=")?;
        (!v.is_empty()).then(|| String::from_utf8_lossy(v).into_owned())
    })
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

/// Every managed agent's name, one per line, or None when discovery could
/// not answer: failure is not the same as nobody being alive. A caller that
/// already holds the roster (`cel fleet`) passes it in `_INBOX_ROSTER_OK`
/// (1, or anything else for "could not be asked") and `_INBOX_ROSTER_HELD`,
/// so a read per workspace does not ask herdr again; else lib/rex.sh
/// `cel_agent_list` answers for herdr and Rex both.
pub fn roster() -> Option<String> {
    if let Some(ok) = env("_INBOX_ROSTER_OK") {
        return (ok == "1").then(|| std::env::var("_INBOX_ROSTER_HELD").unwrap_or_default());
    }
    let (ok, out) = bash(
        ". \"$L/common.sh\" && . \"$L/rex.sh\" && cel_agent_list",
        &[],
        true,
    );
    if !ok {
        return None;
    }
    roster_names(&out)
}

/// The names in `cel_agent_list`'s answer (`.result.agents[]?.name //
/// empty`); None when `.result.agents` is not an array of objects.
fn roster_names(answer: &str) -> Option<String> {
    let v = json::parse(answer).ok()?;
    let Some(Value::Arr(agents)) = v.get("result").and_then(|r| r.get("agents")) else {
        return None;
    };
    let mut names = String::new();
    for a in agents {
        let Value::Obj(_) = a else { return None };
        if let Some(n) = a.get("name").filter(|n| n.truthy()) {
            names.push_str(&n.interp());
            names.push('\n');
        }
    }
    names.pop();
    Some(names)
}

/// Who is alive to read `mailbox`, or "" for nobody; None when the roster
/// could not be asked - unknown is not nobody, and a caller that raises an
/// alarm on this must not raise it on a transport failure.
pub fn reader_of(mailbox: &str) -> Option<String> {
    roster().map(|r| reader_in(&r, mailbox))
}

/// [`reader_of`] in a roster already held. An orchestrator's and a worker's
/// mailbox is its alias; core reads root's mail in every workspace, under
/// its own pane name.
pub fn reader_in(roster: &str, mailbox: &str) -> String {
    let live = |n: &str| roster.lines().any(|l| l == n);
    if live(mailbox) {
        mailbox.to_string()
    } else if mailbox == "root" && live("core") {
        "core".to_string()
    } else {
        String::new()
    }
}

/// `ws_name` of the workspace at or above `dir`; None when it names none.
pub fn workspace_at(dir: &str) -> Option<String> {
    let n = ws_name(&ws_current(dir)?);
    (!n.is_empty()).then_some(n)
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

    #[test]
    fn the_launch_is_the_nearest_ancestor_with_a_role() {
        let t = std::env::temp_dir().join(format!("cel-inbox-launch-{}", std::process::id()));
        let entry = |pid: u32, ppid: u32, env: &str| {
            let d = t.join(pid.to_string());
            std::fs::create_dir_all(&d).unwrap();
            std::fs::write(d.join("environ"), env.replace(' ', "\0")).unwrap();
            std::fs::write(d.join("stat"), format!("{pid} (x y) S {ppid} 1 1")).unwrap();
        };
        entry(40, 1, "HOME=/h CEL_ROLE=solo CEL_INBOX_ME=Widget-Orch");
        entry(50, 40, "HOME=/h CEL_ROLE= CEL_INBOX_ME=root");
        entry(60, 50, "HOME=/h");
        let e = launch_in(&t, 60).0.expect("a launch above");
        assert_eq!(
            environ_value(&e, "CEL_INBOX_ME").as_deref(),
            Some("Widget-Orch")
        );
        assert_eq!(environ_value(&e, "CEL_ROLE").as_deref(), Some("solo"));
        assert_eq!(environ_value(&e, "CEL_INBOX"), None);
        entry(70, 1, "HOME=/h CEL_ROLE=");
        assert_eq!(launch_in(&t, 70), (None, false));
        // a marker with no launch above: an agent that shed its role
        entry(80, 1, "HOME=/h CEL_ROLE_FILE=/r.md");
        entry(90, 80, "HOME=/h");
        assert_eq!(launch_in(&t, 90), (None, true));
        let _ = std::fs::remove_dir_all(&t);
    }

    #[test]
    fn a_roster_is_the_agents_names_or_no_answer() {
        let names = |s: &str| roster_names(s);
        assert_eq!(
            names(r#"{"result":{"agents":[{"name":"core"},{"name":null},{"pane":"p"},{"name":"widget-orch"}]}}"#)
                .as_deref(),
            Some("core\nwidget-orch")
        );
        assert_eq!(names(r#"{"result":{"agents":[]}}"#).as_deref(), Some(""));
        // nobody is not the same as an answer that is not a roster
        assert_eq!(names(r#"{"result":{"agents":{}}}"#), None);
        assert_eq!(names(r#"{"result":{}}"#), None);
        assert_eq!(names(r#"{"result":{"agents":["core"]}}"#), None);
        assert_eq!(names("not json"), None);
    }

    // under_suite_with: a token, a run folder and a checkout, as tests/run.sh leaves them.
    const TOKEN: &str = "tttttttttttttttttttttttttttttttttttttttttttttttt";

    struct Run {
        dir: PathBuf,
        root: PathBuf,
        fence: PathBuf,
    }

    fn run(tag: &str) -> Run {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("cel-suite-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let (root, fence) = (dir.join("checkout"), dir.join("run"));
        std::fs::create_dir_all(root.join("tests")).unwrap();
        std::fs::create_dir_all(&fence).unwrap();
        std::fs::set_permissions(&fence, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(root.join("tests/run.sh"), "").unwrap();
        std::fs::write(fence.join(".token"), format!("{TOKEN}\n")).unwrap();
        std::fs::write(
            fence.join(".runner"),
            format!("{}\n", root.join("tests/run.sh").display()),
        )
        .unwrap();
        Run { dir, root, fence }
    }

    /// A process that holds an exclusive lock on the file, as a live runner does.
    fn hold(file: &Path) -> std::process::Child {
        let mut child = std::process::Command::new("flock")
            .arg("-x")
            .arg(file)
            .args(["sleep", "30"])
            .spawn()
            .expect("flock is installed");
        for _ in 0..100 {
            if lock_held(file) {
                return child;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let _ = child.kill();
        let _ = child.wait();
        panic!("the lock was never taken");
    }

    /// Concurrent readers of a file nobody holds never read it as held: their probes are shared, and
    /// shared probes never collide with one another (an exclusive probe made two at once read each
    /// other as held).
    #[test]
    fn concurrent_readers_of_an_unheld_file_never_read_it_as_held() {
        let file = std::env::temp_dir().join(format!("cel-inbox-race-{}", std::process::id()));
        std::fs::write(&file, b"").unwrap();
        let readers: Vec<_> = (0..8)
            .map(|_| {
                let file = file.clone();
                std::thread::spawn(move || (0..40).filter(|_| lock_held(&file)).count())
            })
            .collect();
        let held: usize = readers.into_iter().map(|r| r.join().unwrap()).sum();
        std::fs::remove_file(&file).unwrap();
        assert_eq!(
            held, 0,
            "{held} of 320 concurrent reads read the unheld file as held"
        );
    }

    /// A flock on PATH is asked only when the system's cannot be started: a stand-in that answers
    /// "held" must not overrule the system's "not held".
    #[test]
    fn a_path_flock_is_asked_only_when_the_system_one_cannot_start() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("cel-inbox-flock-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let stand_in = dir.join("flock");
        std::fs::write(&stand_in, "#!/bin/sh\nexit 200\n").unwrap();
        std::fs::set_permissions(&stand_in, std::fs::Permissions::from_mode(0o755)).unwrap();
        let file = dir.join("unheld");
        std::fs::write(&file, b"").unwrap();
        let stand_in = stand_in.to_str().unwrap();
        assert!(
            !lock_held_by(&["/usr/bin/flock", stand_in], &file),
            "the system's flock said not held, and PATH's was asked anyway"
        );
        assert!(
            lock_held_by(&["/nonexistent/flock", stand_in], &file),
            "a flock that cannot start was not passed over for the next one"
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_forged_trio_with_no_holder_is_not_the_suite() {
        let r = run("forged");
        // the variables and both files are exactly right, and nobody holds the lock
        assert!(!under_suite_with(TOKEN, &r.fence, &r.root));
        std::fs::remove_dir_all(&r.dir).unwrap();
    }

    #[test]
    fn a_live_runner_holding_the_lock_is_the_suite() {
        let r = run("held");
        let mut holder = hold(&r.fence.join(".token"));
        assert!(under_suite_with(TOKEN, &r.fence, &r.root));
        // the accepted limit: whoever holds the lock for those files is taken for the runner
        holder.kill().unwrap();
        let _ = holder.wait();
        std::fs::remove_dir_all(&r.dir).unwrap();
    }

    #[test]
    fn each_thing_that_is_not_right_refuses_even_with_the_lock_held() {
        let r = run("refuse");
        let mut holder = hold(&r.fence.join(".token"));
        assert!(under_suite_with(TOKEN, &r.fence, &r.root));
        // short token, another token, a relative folder
        assert!(!under_suite_with("short", &r.fence, &r.root));
        assert!(!under_suite_with(
            &TOKEN.replace('t', "u"),
            &r.fence,
            &r.root
        ));
        assert!(!under_suite_with(TOKEN, Path::new("run"), &r.root));
        // no run folder, no runner file in the checkout
        assert!(!under_suite_with(TOKEN, &r.dir.join("none"), &r.root));
        assert!(!under_suite_with(TOKEN, &r.fence, &r.dir.join("none")));
        // a folder of another owner (root's own) holds no such file
        assert!(!under_suite_with(TOKEN, Path::new("/"), &r.root));
        // a runner that is another checkout's tests/run.sh
        let other = r.dir.join("other");
        std::fs::create_dir_all(other.join("tests")).unwrap();
        std::fs::write(other.join("tests/run.sh"), "").unwrap();
        assert!(!under_suite_with(TOKEN, &r.fence, &other));
        // a missing .runner, then a symlinked .token
        let named = std::fs::read(r.fence.join(".runner")).unwrap();
        std::fs::remove_file(r.fence.join(".runner")).unwrap();
        assert!(!under_suite_with(TOKEN, &r.fence, &r.root));
        std::fs::write(r.fence.join(".runner"), named).unwrap();
        assert!(under_suite_with(TOKEN, &r.fence, &r.root));
        let real = r.dir.join("real-token");
        std::fs::write(&real, format!("{TOKEN}\n")).unwrap();
        std::fs::remove_file(r.fence.join(".token")).unwrap();
        std::os::unix::fs::symlink(&real, r.fence.join(".token")).unwrap();
        assert!(!under_suite_with(TOKEN, &r.fence, &r.root));
        holder.kill().unwrap();
        let _ = holder.wait();
        std::fs::remove_dir_all(&r.dir).unwrap();
    }
}
