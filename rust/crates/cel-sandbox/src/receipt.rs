//! THE RECEIPT FORMAT (schema 1). One JSON object per sandbox, at
//! `receipts/<id>.json`, written by `cel sandbox`, the lifecycle unit and the
//! proxy alike, so:
//!
//! * every change happens under that receipt's own lock, `receipts/<id>.lock`
//!   (`flock(2)`), read-modify-write inside it;
//! * a write goes to a temporary file in the same folder, is synced, and is
//!   renamed over the old one, so a reader sees the old or the new receipt,
//!   never half of one;
//! * a receipt is recorded (state `creating`) before the provider is asked
//!   for the sandbox, so nothing exists at a provider that Celestial has no
//!   record of, unless something outside Celestial made it.
//!
//! A reader refuses a schema newer than it knows rather than guess.

use serde::{Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::PathBuf;

use crate::{bail, paths, util, Error, Result};

pub const SCHEMA: u32 = 1;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum State {
    /// Recorded; the provider may or may not have made it yet.
    Creating,
    Running,
    Stopped,
    /// Someone asked for it to go; the reaper destroys it.
    DestroyRequested,
    Destroyed,
    /// The provider refused to create it.
    Failed,
    /// Recorded as live but missing from its provider's listing.
    Lost,
}

impl State {
    pub fn as_str(self) -> &'static str {
        match self {
            State::Creating => "creating",
            State::Running => "running",
            State::Stopped => "stopped",
            State::DestroyRequested => "destroy_requested",
            State::Destroyed => "destroyed",
            State::Failed => "failed",
            State::Lost => "lost",
        }
    }
    /// Could something still exist at the provider?
    pub fn live(self) -> bool {
        !matches!(self, State::Destroyed | State::Failed)
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Caps {
    /// Hard per-sandbox spend cap in USD; 0 means none.
    #[serde(default)]
    pub max_usd: f64,
    /// Model requests through the proxy; 0 means none allowed.
    #[serde(default)]
    pub max_requests: u64,
    /// Model tokens through the proxy; 0 means none allowed.
    #[serde(default)]
    pub max_tokens: u64,
    /// Models the token may ask for.
    #[serde(default)]
    pub models: Vec<String>,
    /// When the model token stops working (unix seconds).
    #[serde(default)]
    pub token_expires_at: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Usage {
    #[serde(default)]
    pub requests: u64,
    #[serde(default)]
    pub tokens: u64,
    /// Tokens held for requests still in flight through the proxy: added
    /// before a request goes upstream, released when its usage is booked.
    #[serde(default)]
    pub reserved: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Receipt {
    pub schema: u32,
    pub id: String,
    pub owner: String,
    pub workspace: String,
    pub provider: String,
    #[serde(default)]
    pub provider_id: Option<String>,
    /// `job` (dispatch) or `agent`.
    pub purpose: String,
    /// Who gets a job's result.
    #[serde(default)]
    pub requester: Option<String>,
    pub state: State,
    /// sha256 of the model token; the token itself is never stored.
    #[serde(default)]
    pub token_sha256: Option<String>,
    #[serde(default)]
    pub caps: Caps,
    #[serde(default)]
    pub usage: Usage,
    pub created_at: u64,
    pub updated_at: u64,
    pub last_active_at: u64,
    /// The reaper destroys it after this (unix seconds).
    pub expires_at: u64,
    /// Stopped by the reaper after this long without use; 0 never.
    #[serde(default)]
    pub idle_secs: u64,
    /// The last thing that went wrong, for the person reading `status`.
    #[serde(default)]
    pub note: Option<String>,
    /// The inbox name of the agent inside (purpose `agent`): the lifecycle
    /// unit's relay carries its mail, and stamps it as the sender of
    /// everything it sends. None for a job.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    /// What the agent's runtime hooks last reported inside
    /// (`cel sessions note`), brought up by the relay.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<SessionNote>,
    /// The branch an agent sandbox works on (`create --branch`): what
    /// `collect` takes out of it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// When the provider was first seen still holding this sandbox after the
    /// receipt said it is gone, while it takes it down or refuses the
    /// DELETE as busy (unix seconds). The reaper alerts once that is 10
    /// minutes old.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_since: Option<u64>,
    /// The agent's in-sandbox inbox wake, as it last said (`cel sessions
    /// wake`), brought up by the mail relay.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wake: Option<Wake>,
    /// When the mail relay last finished a pass (this host's clock), written
    /// at most once a minute: what says the relay, and so `wake`, is current.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub relayed_at: u64,
}

fn is_zero(n: &u64) -> bool {
    *n == 0
}

/// An in-sandbox inbox wake's report.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Wake {
    /// `watching` (its watcher is alive), `deaf` (it is not), `off`.
    pub state: String,
    /// When the sandbox wrote it (the sandbox's clock).
    #[serde(default)]
    pub ts: u64,
    /// When the relay first brought this report up (this host's clock).
    #[serde(default)]
    pub seen_at: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct SessionNote {
    /// idle, working or blocked.
    pub agent_status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session: Option<String>,
    /// When the hook reported it (unix seconds, the sandbox's clock).
    #[serde(default)]
    pub ts: u64,
}

pub fn path(id: &str) -> PathBuf {
    paths::receipts().join(format!("{id}.json"))
}

fn lock_path(id: &str) -> PathBuf {
    paths::receipts().join(format!("{id}.lock"))
}

/// The receipt's own lock, held until dropped.
pub struct Lock(#[allow(dead_code)] File);

pub fn lock(id: &str) -> Result<Lock> {
    if !util::valid_id(id) {
        bail!("not a sandbox id: {id:?}");
    }
    fs::create_dir_all(paths::receipts())?;
    let f = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(lock_path(id))?;
    f.lock()?;
    Ok(Lock(f))
}

fn parse(id: &str, text: &str) -> Result<Receipt> {
    let v: serde_json::Value = serde_json::from_str(text)
        .map_err(|e| Error(format!("receipt {id} is unreadable: {e}")))?;
    let schema = v.get("schema").and_then(|s| s.as_u64()).unwrap_or(0);
    if schema != u64::from(SCHEMA) {
        bail!("receipt {id} has schema {schema}; this cel reads schema {SCHEMA}: run cel update");
    }
    serde_json::from_value(v).map_err(|e| Error(format!("receipt {id} is unreadable: {e}")))
}

/// Reads a receipt without its lock: a rename makes every read whole.
pub fn load(id: &str) -> Result<Receipt> {
    if !util::valid_id(id) {
        bail!("not a sandbox id: {id:?}");
    }
    match fs::read_to_string(path(id)) {
        Ok(t) => parse(id, &t),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => bail!("no sandbox {id}"),
        Err(e) => Err(e.into()),
    }
}

fn write(r: &Receipt, _held: &Lock) -> Result<()> {
    let dir = paths::receipts();
    let tmp = dir.join(format!(".{}.{}.tmp", r.id, std::process::id()));
    let mut text = serde_json::to_string(r)?;
    text.push('\n');
    let res = (|| -> Result<()> {
        let mut f = File::create(&tmp)?;
        f.write_all(text.as_bytes())?;
        f.sync_all()?;
        fs::rename(&tmp, path(&r.id))?;
        Ok(())
    })();
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    res
}

/// Records a new receipt; refuses an id that already has one.
pub fn create(r: &Receipt) -> Result<()> {
    let l = lock(&r.id)?;
    if path(&r.id).exists() {
        bail!("sandbox {} already has a receipt", r.id);
    }
    write(r, &l)
}

/// Read, change and write one receipt under its lock. `f` may refuse.
pub fn update<F>(id: &str, f: F) -> Result<Receipt>
where
    F: FnOnce(&mut Receipt) -> Result<()>,
{
    let l = lock(id)?;
    let mut r = load(id)?;
    f(&mut r)?;
    r.updated_at = util::now();
    write(&r, &l)?;
    Ok(r)
}

/// Every receipt, oldest id first. An unreadable one is reported, not skipped
/// silently, and not fatal to the others.
pub fn all() -> (Vec<Receipt>, Vec<Error>) {
    let mut out = Vec::new();
    let mut errs = Vec::new();
    let Ok(rd) = fs::read_dir(paths::receipts()) else {
        return (out, errs);
    };
    let mut names: Vec<String> = rd
        .flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n.ends_with(".json") && !n.starts_with('.'))
        .collect();
    names.sort();
    for n in names {
        let id = n.trim_end_matches(".json");
        match load(id) {
            Ok(r) => out.push(r),
            Err(e) => errs.push(e),
        }
    }
    (out, errs)
}

/// The receipt whose model token hashes to `sha`. Every receipt's hash is
/// compared in constant time, and the scan never stops early.
pub fn by_token(sha: &str) -> Option<Receipt> {
    let mut hit = None;
    for r in all().0 {
        let same = r
            .token_sha256
            .as_deref()
            .is_some_and(|h| ct_eq(h.as_bytes(), sha.as_bytes()));
        if same && hit.is_none() {
            hit = Some(r);
        }
    }
    hit
}

/// Equal-length byte strings compared without an early exit.
pub fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut d = 0u8;
    for (x, y) in a.iter().zip(b) {
        d |= x ^ y;
    }
    std::hint::black_box(d) == 0
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::sync::Mutex;

    /// Tests that touch XDG_DATA_HOME run one at a time.
    pub static ENV: Mutex<()> = Mutex::new(());

    pub fn tmp_home() -> PathBuf {
        let d = std::env::temp_dir().join(format!("cel-sbx-test-{}", util::random_hex(6).unwrap()));
        fs::create_dir_all(&d).unwrap();
        std::env::set_var("XDG_DATA_HOME", &d);
        d
    }

    pub fn sample(id: &str) -> Receipt {
        Receipt {
            schema: SCHEMA,
            id: id.into(),
            owner: "alice".into(),
            workspace: "ws".into(),
            provider: "fake".into(),
            provider_id: None,
            purpose: "job".into(),
            requester: None,
            state: State::Creating,
            token_sha256: None,
            caps: Caps::default(),
            usage: Usage::default(),
            created_at: 1,
            updated_at: 1,
            last_active_at: 1,
            expires_at: u64::MAX,
            idle_secs: 0,
            note: None,
            agent: None,
            session: None,
            branch: None,
            pending_since: None,
            wake: None,
            relayed_at: 0,
        }
    }

    #[test]
    fn a_receipt_with_fields_since_dropped_still_reads() {
        // egress_verified and network_policy, written before egress was opened.
        let mut v = serde_json::to_value(sample("sbx-old")).unwrap();
        v["egress_verified"] = serde_json::json!(false);
        v["network_policy"] = serde_json::json!("org");
        let r: Receipt = serde_json::from_value(v).unwrap();
        assert_eq!(r, sample("sbx-old"));
    }

    #[test]
    fn create_update_and_refuse_a_newer_schema() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        create(&sample("sbx-1")).unwrap();
        assert!(create(&sample("sbx-1")).is_err());
        let r = update("sbx-1", |r| {
            r.state = State::Running;
            Ok(())
        })
        .unwrap();
        assert_eq!(load("sbx-1").unwrap(), r);
        // no temporary file is left behind
        let left: Vec<_> = fs::read_dir(paths::receipts())
            .unwrap()
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
            .collect();
        assert!(left.is_empty());
        fs::write(path("sbx-2"), r#"{"schema":2,"id":"sbx-2"}"#).unwrap();
        let e = load("sbx-2").unwrap_err();
        assert!(e.0.contains("schema 2"), "{e}");
        let (ok, errs) = all();
        assert_eq!(ok.len(), 1);
        assert_eq!(errs.len(), 1);
        assert!(load("../etc").is_err());
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn concurrent_updates_never_lose_one() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        create(&sample("sbx-c")).unwrap();
        let hs: Vec<_> = (0..8)
            .map(|_| {
                std::thread::spawn(|| {
                    for _ in 0..25 {
                        update("sbx-c", |r| {
                            r.usage.requests += 1;
                            Ok(())
                        })
                        .unwrap();
                    }
                })
            })
            .collect();
        for h in hs {
            h.join().unwrap();
        }
        assert_eq!(load("sbx-c").unwrap().usage.requests, 200);
        fs::remove_dir_all(d).unwrap();
    }
}
