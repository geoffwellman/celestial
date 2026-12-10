//! THE A2A STATE IS HOST-ONLY: `${XDG_DATA_HOME:-~/.local/share}/cel/a2a/`,
//! 0700, its files 0600. The guard refuses agents every read and write of it
//! (lib/guard.sh `_guard_a2a_*`); core and the owner reach it through
//! `cel a2a`.
//!
//! * `config.json` - on/off, the port, the tailnet address (if any), the
//!   workspace whose `root` mailbox core's tasks are mailed to.
//! * `peers.json` - one row per peer: its name and the sha256 of its token.
//!   The token itself is printed once, by `cel a2a peer add`, and never kept.
//! * `tasks/<id>.json` - one file per task, written whole by one rename
//!   under `lock`, so a reader never sees half of one and a restart keeps
//!   them all. A task that names a product links to its run (`run`); its
//!   state is read from that run, never kept apart from it (runs.rs).
//! * `audit.jsonl` - one row per exchange, refusal and verb.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::PathBuf;

pub const DEFAULT_PORT: u16 = 7790;

pub const SUBMITTED: &str = "TASK_STATE_SUBMITTED";
pub const WORKING: &str = "TASK_STATE_WORKING";
pub const COMPLETED: &str = "TASK_STATE_COMPLETED";
pub const FAILED: &str = "TASK_STATE_FAILED";
pub const CANCELED: &str = "TASK_STATE_CANCELED";
pub const INPUT_REQUIRED: &str = "TASK_STATE_INPUT_REQUIRED";

/// No further message moves it: a new one starts a new task.
pub fn terminal(state: &str) -> bool {
    matches!(state, COMPLETED | FAILED | CANCELED | "TASK_STATE_REJECTED")
}

/// A stream (and a blocking SendMessage) ends here: terminal, or waiting on
/// the peer.
pub fn ends_stream(state: &str) -> bool {
    terminal(state) || state == INPUT_REQUIRED || state == "TASK_STATE_AUTH_REQUIRED"
}

/// "completed", "input required", ... for people.
pub fn plain(state: &str) -> String {
    state
        .strip_prefix("TASK_STATE_")
        .unwrap_or(state)
        .to_ascii_lowercase()
        .replace('_', " ")
}

pub fn root() -> PathBuf {
    cel_sandbox::paths::data_home().join("cel/a2a")
}
pub fn tasks_dir() -> PathBuf {
    root().join("tasks")
}
pub fn config_path() -> PathBuf {
    root().join("config.json")
}
pub fn peers_path() -> PathBuf {
    root().join("peers.json")
}
pub fn audit_path() -> PathBuf {
    root().join("audit.jsonl")
}
pub fn heartbeat_path() -> PathBuf {
    root().join("heartbeat")
}

pub fn now() -> String {
    cel_sandbox::util::rfc3339_of(cel_sandbox::util::now())
}

/// Creates the folders 0700 when missing; an existing one is never
/// re-moded here - one that is not owner-only is refused (`check_root`).
fn ensure_dirs() -> io::Result<()> {
    for d in [root(), tasks_dir()] {
        DirBuilder::new().recursive(true).mode(0o700).create(&d)?;
    }
    Ok(())
}

// THE STORE IS THE OWNER'S OR IT IS NOTHING. Hashing the tokens protects
// reading the store, not writing it: whoever can write peers.json can add
// the hash of a token they know. So the store is used only while it is
// owner-only - the folder a real directory of this user, 0700; config.json
// and peers.json regular files of this user, 0600 - and parsed strictly.
// Anything else refuses the whole store: every request is 401, the service
// says why, and `cel a2a status` says so. Files are opened O_NOFOLLOW.

/// What the owner-only check reads of one path (lstat).
#[derive(Clone, Copy, Debug)]
pub struct Facts {
    pub symlink: bool,
    pub dir: bool,
    pub file: bool,
    pub uid: u32,
    pub mode: u32,
}

/// Ok when the path is this user's own directory 0700 (`dir`) or regular
/// file 0600, not a symlink.
pub fn owner_only(what: &str, f: Facts, euid: u32, dir: bool) -> Result<(), String> {
    if f.symlink {
        return Err(format!("{what} is a symlink"));
    }
    if dir && !f.dir {
        return Err(format!("{what} is not a directory"));
    }
    if !dir && !f.file {
        return Err(format!("{what} is not a regular file"));
    }
    if f.uid != euid {
        return Err(format!(
            "{what} is owned by uid {}, not this user ({euid})",
            f.uid
        ));
    }
    let want = if dir { 0o700 } else { 0o600 };
    if f.mode & 0o7777 != want {
        return Err(format!(
            "{what} has mode {:o}, not {want:o}",
            f.mode & 0o7777
        ));
    }
    Ok(())
}

/// lstat of a path; None when it does not exist.
fn facts(p: &std::path::Path) -> Result<Option<Facts>, String> {
    use std::os::unix::fs::MetadataExt;
    match fs::symlink_metadata(p) {
        Ok(m) => Ok(Some(Facts {
            symlink: m.file_type().is_symlink(),
            dir: m.is_dir(),
            file: m.is_file(),
            uid: m.uid(),
            mode: m.mode(),
        })),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("cannot stat {}: {e}", p.display())),
    }
}

/// The store's folder is owner-only (or not made yet).
pub fn check_root() -> Result<(), String> {
    let r = root();
    match facts(&r)? {
        None => Ok(()),
        Some(f) => owner_only(
            &format!("the A2A folder {}", r.display()),
            f,
            cel_proc::procfs::euid(),
            true,
        ),
    }
}

/// One store file, read only while folder and file are owner-only; None
/// when it does not exist.
fn read_private(p: &std::path::Path) -> Result<Option<Vec<u8>>, String> {
    use std::io::Read;
    check_root()?;
    let Some(f) = facts(p)? else { return Ok(None) };
    owner_only(&p.display().to_string(), f, cel_proc::procfs::euid(), false)?;
    const O_NOFOLLOW: i32 = 0o400000;
    let mut b = Vec::new();
    OpenOptions::new()
        .read(true)
        .custom_flags(O_NOFOLLOW)
        .open(p)
        .and_then(|mut h| h.read_to_end(&mut b))
        .map_err(|e| format!("cannot read {}: {e}", p.display()))?;
    Ok(Some(b))
}

/// The whole store as the service would use it, or why it is refused.
pub fn check_store() -> Result<(), String> {
    check_root()?;
    load_config()?;
    load_peers()?;
    Ok(())
}

fn open_private(path: &PathBuf, append: bool) -> io::Result<File> {
    ensure_dirs()?;
    let mut o = OpenOptions::new();
    o.create(true).mode(0o600);
    if append {
        o.append(true);
    } else {
        o.write(true).truncate(true);
    }
    o.open(path)
}

/// Written whole, 0600, by one rename.
pub fn write_atomic(path: &PathBuf, bytes: &[u8]) -> io::Result<()> {
    let tmp = path.with_extension(format!("tmp.{}", std::process::id()));
    let r = (|| {
        let mut f = open_private(&tmp, false)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        fs::rename(&tmp, path)
    })();
    if r.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    r
}

/// Every write of config, peers and tasks holds this.
pub struct Lock(#[allow(dead_code)] File);
pub fn lock() -> io::Result<Lock> {
    check_root().map_err(io::Error::other)?;
    let f = open_private(&root().join("lock"), true)?;
    f.lock()?;
    Ok(Lock(f))
}

/// The one `cel a2a start-runs` pass at a time (the steward's tick, or a
/// person's by hand): None while another pass holds it.
pub fn start_runs_lock() -> io::Result<Option<Lock>> {
    check_root().map_err(io::Error::other)?;
    let f = open_private(&root().join("start-runs.lock"), true)?;
    match f.try_lock() {
        Ok(()) => Ok(Some(Lock(f))),
        Err(fs::TryLockError::WouldBlock) => Ok(None),
        Err(fs::TryLockError::Error(e)) => Err(e),
    }
}

/// One audit row, appended under its own lock.
pub fn audit(row: Value) {
    let mut row = row;
    if let Some(o) = row.as_object_mut() {
        o.entry("ts").or_insert_with(|| Value::String(now()));
    }
    let r = (|| {
        let f = open_private(&audit_path(), true)?;
        f.lock()?;
        let mut line = row.to_string();
        line.push('\n');
        (&f).write_all(line.as_bytes())
    })();
    if let Err(e) = r {
        eprintln!("cel a2a: cannot write {}: {e}", audit_path().display());
    }
}

// --- config ---------------------------------------------------------------

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Config {
    #[serde(default)]
    pub on: bool,
    #[serde(default = "default_port")]
    pub port: u16,
    /// The box's tailnet address, served beside loopback. Never a public
    /// address (see `tailnet_ok`).
    #[serde(default)]
    pub listen: Option<String>,
    /// The workspace whose `root` mailbox core's tasks go to.
    #[serde(default)]
    pub workspace: String,
}

fn default_port() -> u16 {
    DEFAULT_PORT
}

impl Default for Config {
    fn default() -> Self {
        Config {
            on: false,
            port: DEFAULT_PORT,
            listen: None,
            workspace: String::new(),
        }
    }
}

pub fn load_config() -> Result<Config, String> {
    match read_private(&config_path())? {
        Some(b) => serde_json::from_slice(&b)
            .map_err(|e| format!("{} is not valid: {e}", config_path().display())),
        None => Ok(Config::default()),
    }
}

pub fn save_config(c: &Config) -> io::Result<()> {
    let mut b = serde_json::to_vec_pretty(c).map_err(io::Error::other)?;
    b.push(b'\n');
    write_atomic(&config_path(), &b)
}

/// A tailnet address, and only that: Tailscale's IPv4 range 100.64.0.0/10
/// and its IPv6 range fd7a:115c:a1e0::/48. Loopback is always served; a LAN
/// or public address, or "every interface", never is.
pub fn tailnet_ok(addr: &str) -> bool {
    match addr.parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(a)) => {
            let o = a.octets();
            o[0] == 100 && (64..128).contains(&o[1])
        }
        Ok(std::net::IpAddr::V6(a)) => {
            let s = a.segments();
            s[0] == 0xfd7a && s[1] == 0x115c && s[2] == 0xa1e0
        }
        Err(_) => false,
    }
}

// --- peers ----------------------------------------------------------------

#[derive(Serialize, Deserialize, Clone)]
pub struct Peer {
    pub name: String,
    /// sha256 of the token, hex. The token is never written down.
    pub sha256: String,
    pub added: String,
}

#[derive(Serialize, Deserialize, Default)]
pub struct Peers {
    #[serde(default)]
    pub peers: Vec<Peer>,
}

/// The peers, parsed strictly: a row whose name fails `peer_name_ok`, whose
/// sha256 is not 64 lowercase hex, or a name twice, refuses the whole store.
pub fn load_peers() -> Result<Peers, String> {
    let Some(b) = read_private(&peers_path())? else {
        return Ok(Peers::default());
    };
    let p: Peers = serde_json::from_slice(&b)
        .map_err(|e| format!("{} is not valid: {e}", peers_path().display()))?;
    let mut seen = std::collections::HashSet::new();
    for x in &p.peers {
        if !peer_name_ok(&x.name) {
            return Err(format!(
                "{}: '{}' is not a peer name",
                peers_path().display(),
                x.name
            ));
        }
        if x.sha256.len() != 64
            || !x
                .sha256
                .bytes()
                .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
        {
            return Err(format!(
                "{}: peer {}'s sha256 is not 64 lowercase hex",
                peers_path().display(),
                x.name
            ));
        }
        if !seen.insert(x.name.as_str()) {
            return Err(format!(
                "{}: peer {} appears twice",
                peers_path().display(),
                x.name
            ));
        }
    }
    Ok(p)
}

pub fn save_peers(p: &Peers) -> io::Result<()> {
    let mut b = serde_json::to_vec_pretty(p).map_err(io::Error::other)?;
    b.push(b'\n');
    write_atomic(&peers_path(), &b)
}

pub fn peer_name_ok(n: &str) -> bool {
    !n.is_empty()
        && n.len() <= 32
        && n.as_bytes()[0].is_ascii_lowercase()
        && n.bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
}

/// The peer whose token this is (Ok(None): no peer has it). Every row is
/// compared, in constant time, whatever matched first. Read fresh each call,
/// so a peer added or removed counts at once; a refused store is Err.
pub fn peer_of(token: &str) -> Result<Option<String>, String> {
    // the whole store, config included, or nobody
    load_config()?;
    let peers = load_peers()?.peers;
    if token.is_empty() {
        return Ok(None);
    }
    let want = cel_sandbox::util::sha256_hex(token.as_bytes());
    let mut hit = None;
    for p in peers {
        if cel_sandbox::receipt::ct_eq(p.sha256.as_bytes(), want.as_bytes()) && hit.is_none() {
            hit = Some(p.name);
        }
    }
    Ok(hit)
}

/// The peers the audit log shows added by `cel a2a peer add` and not removed since.
pub fn peers_added() -> std::collections::HashSet<String> {
    let mut s = std::collections::HashSet::new();
    for l in fs::read_to_string(audit_path()).unwrap_or_default().lines() {
        let Ok(v) = serde_json::from_str::<Value>(l) else {
            continue;
        };
        let name = v
            .get("peer")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        match v.get("verb").and_then(Value::as_str) {
            Some("peer add") => {
                s.insert(name);
            }
            Some("peer remove") => {
                s.remove(&name);
            }
            _ => {}
        }
    }
    s
}

/// What peers.json is now, for the tamper log: its sha256, "absent", or
/// "refused: <why>".
pub fn peers_state() -> String {
    match read_private(&peers_path()) {
        Ok(Some(b)) => cel_sandbox::util::sha256_hex(&b),
        Ok(None) => "absent".into(),
        Err(e) => format!("refused: {e}"),
    }
}

/// A fresh v4 UUID from the kernel's randomness.
pub fn uuid4() -> String {
    let h = cel_sandbox::util::random_hex(16).unwrap_or_else(|_| {
        // /dev/urandom unreadable: time and pid, still unique per call
        let n = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        format!("{:032x}", n ^ ((std::process::id() as u128) << 64))
    });
    let mut b: Vec<char> = h.chars().collect();
    b[12] = '4';
    b[16] = ['8', '9', 'a', 'b'][(b[16].to_digit(16).unwrap_or(0) & 3) as usize];
    let s: String = b.into_iter().collect();
    format!(
        "{}-{}-{}-{}-{}",
        &s[0..8],
        &s[8..12],
        &s[12..16],
        &s[16..20],
        &s[20..32]
    )
}

// --- tasks ----------------------------------------------------------------

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Task {
    pub id: String,
    pub context_id: String,
    pub peer: String,
    /// The card skill the message named (metadata.skill), if any.
    #[serde(default)]
    pub skill: String,
    pub created: String,
    pub updated: String,
    pub state: String,
    #[serde(default)]
    pub status_text: String,
    #[serde(default)]
    pub status_ts: String,
    /// A2A Message objects, the peer's and core's, oldest first.
    #[serde(default)]
    pub history: Vec<Value>,
    #[serde(default)]
    pub artifacts: Vec<Value>,
    /// The stream, in order: event n (from 1) is `events[n-1]`, a v1.0
    /// StreamResponse (statusUpdate or artifactUpdate).
    #[serde(default)]
    pub events: Vec<Value>,
    /// The peer's messageIds this task took, so a resend is the same task.
    #[serde(default)]
    pub message_ids: Vec<String>,
    /// A `cel decide` card its question is on: one core filed with its
    /// question (`cel a2a reply --card`), or, for a task that is a run, the
    /// owner's card the run waits on.
    #[serde(default)]
    pub card: String,
    /// The product a run was asked of (`metadata.product`): the task is a
    /// run of that product's pipeline, which the steward starts - not mail
    /// for core. Empty for a task for core.
    #[serde(default)]
    pub product: String,
    /// The workspace it was asked in: the config's, when it was recorded.
    #[serde(default)]
    pub workspace: String,
    /// Its run, once the steward has started it.
    #[serde(default)]
    pub run: Option<RunLink>,
    /// A task that ended before its run was linked (the peer canceled it):
    /// true once start-runs has looked for a run made for it all the same.
    #[serde(default)]
    pub run_sought: bool,
    /// Whether its run is to end, the owner's to say on a card: asked when
    /// the peer cancels a task that is a run, or when a run was made for a
    /// task the peer canceled before its link (runs.rs "start_runs").
    #[serde(default)]
    pub stop: Option<StopAsk>,
}

/// Asking the owner whether a task's run ends: his card, once filed, and
/// what he answered.
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq, Eq)]
pub struct StopAsk {
    /// His decision card about it; empty until it is filed.
    #[serde(default)]
    pub card: String,
    /// He answered: the run goes on.
    #[serde(default)]
    pub kept: bool,
    /// He answered: the run ends.
    #[serde(default)]
    pub ended: bool,
}

impl StopAsk {
    /// Still waiting on the owner's answer.
    pub fn open(&self) -> bool {
        !self.kept && !self.ended
    }
}

/// A task's run: the workspace folder it is kept in, its product and id.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct RunLink {
    pub ws: String,
    pub product: String,
    pub id: String,
}

pub fn id_ok(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.bytes().all(|c| c.is_ascii_hexdigit() || c == b'-')
}

impl Task {
    pub fn new(id: &str, context_id: &str, peer: &str, skill: &str) -> Task {
        let t = now();
        Task {
            id: id.into(),
            context_id: context_id.into(),
            peer: peer.into(),
            skill: skill.into(),
            created: t.clone(),
            updated: t,
            state: String::new(),
            status_text: String::new(),
            status_ts: String::new(),
            history: Vec::new(),
            artifacts: Vec::new(),
            events: Vec::new(),
            message_ids: Vec::new(),
            card: String::new(),
            product: String::new(),
            workspace: String::new(),
            run: None,
            run_sought: false,
            stop: None,
        }
    }

    pub fn seq(&self) -> usize {
        self.events.len()
    }

    fn agent_message(&self, id: &str, text: &str) -> Value {
        json!({
            "messageId": id,
            "contextId": self.context_id,
            "taskId": self.id,
            "role": "ROLE_AGENT",
            "parts": [{"text": text}],
        })
    }

    pub fn status_wire(&self) -> Value {
        let mut s = json!({"state": self.state, "timestamp": self.status_ts});
        if !self.status_text.is_empty() {
            s["message"] = self.agent_message(
                &format!("{}-status-{}", self.id, self.seq()),
                &self.status_text,
            );
        }
        s
    }

    /// A new state, with an optional message, as one more stream event.
    pub fn set_status(&mut self, state: &str, text: &str) {
        let t = now();
        self.state = state.into();
        self.status_text = text.into();
        self.status_ts = t.clone();
        self.updated = t;
        let ev = json!({"statusUpdate": {
            "taskId": self.id, "contextId": self.context_id, "status": self.status_wire(),
        }});
        self.events.push(ev);
    }

    /// One of the peer's messages, as received (with this task's ids).
    pub fn add_user_message(&mut self, mut m: Value) {
        if let Some(id) = m.get("messageId").and_then(Value::as_str) {
            self.message_ids.push(id.to_string());
        }
        m["taskId"] = json!(self.id);
        m["contextId"] = json!(self.context_id);
        self.history.push(m);
    }

    /// Core's own words, kept in the history for the context.
    pub fn add_core_message(&mut self, text: &str) {
        let m = self.agent_message(&format!("{}-core-{}", self.id, self.history.len()), text);
        self.history.push(m);
    }

    /// Core's answer: an artifact and its stream event.
    pub fn add_artifact(&mut self, text: &str) {
        let n = self.artifacts.len() + 1;
        self.push_artifact(
            json!({"artifactId": format!("reply-{n}"), "name": "reply", "parts": [{"text": text}]}),
        );
    }

    /// An artifact, whole, and its stream event.
    pub fn push_artifact(&mut self, a: Value) {
        self.artifacts.push(a.clone());
        self.updated = now();
        self.events.push(json!({"artifactUpdate": {
            "taskId": self.id, "contextId": self.context_id, "artifact": a,
            "append": false, "lastChunk": true,
        }}));
    }

    /// The v1.0 Task object. `history` keeps at most that many of the most
    /// recent messages (None: all).
    pub fn wire(&self, history: Option<usize>) -> Value {
        let h = match history {
            Some(n) => &self.history[self.history.len().saturating_sub(n)..],
            None => &self.history[..],
        };
        let mut meta = json!({"peer": self.peer});
        if !self.skill.is_empty() {
            meta["skill"] = json!(self.skill);
        }
        if !self.product.is_empty() {
            meta["product"] = json!(self.product);
        }
        if let Some(r) = &self.run {
            meta["run"] = json!(r.id);
        }
        if !self.card.is_empty() {
            meta["card"] = json!(self.card);
        }
        json!({
            "id": self.id,
            "contextId": self.context_id,
            "status": self.status_wire(),
            "artifacts": self.artifacts,
            "history": h,
            "metadata": meta,
        })
    }
}

/// The text of a message's text parts.
pub fn text_of(m: &Value) -> String {
    m.get("parts")
        .and_then(Value::as_array)
        .map(|ps| {
            ps.iter()
                .filter_map(|p| p.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("")
        })
        .unwrap_or_default()
}

fn task_path(id: &str) -> PathBuf {
    tasks_dir().join(format!("{id}.json"))
}

pub fn load_task(id: &str) -> Result<Option<Task>, String> {
    if !id_ok(id) {
        return Ok(None);
    }
    match fs::read(task_path(id)) {
        Ok(b) => serde_json::from_slice(&b)
            .map(Some)
            .map_err(|e| format!("task {id} is unreadable: {e}")),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("cannot read task {id}: {e}")),
    }
}

/// Written under `lock()`.
pub fn save_task(t: &Task) -> Result<(), String> {
    let b = serde_json::to_vec(t).map_err(|e| e.to_string())?;
    write_atomic(&task_path(&t.id), &b).map_err(|e| format!("cannot write task {}: {e}", t.id))
}

/// Every task on disk, oldest first. An unreadable file is said on stderr
/// and passed over.
pub fn all_tasks() -> Vec<Task> {
    let mut v = Vec::new();
    let Ok(rd) = fs::read_dir(tasks_dir()) else {
        return v;
    };
    for e in rd.flatten() {
        let p = e.path();
        if p.extension().and_then(|x| x.to_str()) != Some("json") {
            continue;
        }
        match fs::read(&p).map(|b| serde_json::from_slice::<Task>(&b)) {
            Ok(Ok(t)) => v.push(t),
            _ => eprintln!("cel a2a: {} is unreadable - passed over", p.display()),
        }
    }
    v.sort_by(|a, b| a.created.cmp(&b.created).then(a.id.cmp(&b.id)));
    v
}

/// Load, change and write one task under the lock. `f` refusing leaves it
/// as it was.
pub fn update<R>(
    id: &str,
    f: impl FnOnce(&mut Task) -> Result<R, String>,
) -> Result<(R, Task), String> {
    let _l = lock().map_err(|e| format!("cannot lock {}: {e}", root().display()))?;
    let mut t = load_task(id)?.ok_or_else(|| format!("no task {id}"))?;
    let r = f(&mut t)?;
    save_task(&t)?;
    Ok((r, t))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_store_is_used_only_while_it_is_this_users_alone() {
        let ok_dir = Facts {
            symlink: false,
            dir: true,
            file: false,
            uid: 1000,
            mode: 0o40700,
        };
        let ok_file = Facts {
            symlink: false,
            dir: false,
            file: true,
            uid: 1000,
            mode: 0o100600,
        };
        assert!(owner_only("d", ok_dir, 1000, true).is_ok());
        assert!(owner_only("f", ok_file, 1000, false).is_ok());
        for (f, dir, why) in [
            (
                Facts {
                    symlink: true,
                    ..ok_dir
                },
                true,
                "symlink",
            ),
            (
                Facts {
                    mode: 0o40755,
                    ..ok_dir
                },
                true,
                "mode 755",
            ),
            (
                Facts {
                    uid: 1001,
                    ..ok_dir
                },
                true,
                "uid 1001",
            ),
            (ok_file, true, "not a directory"),
            (
                Facts {
                    mode: 0o100644,
                    ..ok_file
                },
                false,
                "mode 644",
            ),
            (
                Facts {
                    mode: 0o100640,
                    ..ok_file
                },
                false,
                "mode 640",
            ),
            (
                Facts {
                    symlink: true,
                    ..ok_file
                },
                false,
                "symlink",
            ),
            (ok_dir, false, "not a regular file"),
        ] {
            let e = owner_only("x", f, 1000, dir).unwrap_err();
            assert!(e.contains(why), "{e}");
        }
    }

    #[test]
    fn only_tailnet_addresses_are_served_beside_loopback() {
        for ok in [
            "100.64.0.1",
            "100.101.102.103",
            "100.127.255.254",
            "fd7a:115c:a1e0::1",
        ] {
            assert!(tailnet_ok(ok), "{ok}");
        }
        for no in [
            "0.0.0.0",
            "::",
            "192.168.1.5",
            "10.0.0.2",
            "8.8.8.8",
            "100.63.0.1",
            "100.128.0.1",
            "127.0.0.1",
            "fd7a:115c:a1e1::1",
            "eth0",
            "",
        ] {
            assert!(!tailnet_ok(no), "{no}");
        }
    }

    #[test]
    fn a_uuid_is_version_4() {
        let u = uuid4();
        assert_eq!(u.len(), 36);
        assert_eq!(&u[14..15], "4");
        assert!("89ab".contains(&u[19..20]));
        assert!(id_ok(&u));
        assert_ne!(u, uuid4());
    }

    #[test]
    fn stream_events_follow_the_states_and_artifacts() {
        let mut t = Task::new("a1", "c1", "p", "");
        t.set_status(SUBMITTED, "");
        t.set_status(WORKING, "with core");
        t.add_artifact("the answer");
        t.set_status(COMPLETED, "");
        assert_eq!(t.seq(), 4);
        assert_eq!(t.events[1]["statusUpdate"]["status"]["state"], WORKING);
        assert_eq!(
            t.events[1]["statusUpdate"]["status"]["message"]["parts"][0]["text"],
            "with core"
        );
        assert_eq!(
            t.events[2]["artifactUpdate"]["artifact"]["parts"][0]["text"],
            "the answer"
        );
        let w = t.wire(Some(0));
        assert_eq!(w["status"]["state"], COMPLETED);
        assert_eq!(w["artifacts"][0]["parts"][0]["text"], "the answer");
        assert!(ends_stream(INPUT_REQUIRED) && !terminal(INPUT_REQUIRED) && terminal(CANCELED));
    }
}
