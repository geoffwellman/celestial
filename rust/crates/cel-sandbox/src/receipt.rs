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
    /// The window `max_tokens` and `max_requests` count over, in seconds:
    /// 86400 is a day, after which the count starts again; 0 (receipts made
    /// before windows) is the sandbox's whole life.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub window_secs: u64,
}

/// `used` is at least 80% of `cap`, in arithmetic that cannot overflow
/// (a cap may be u64::MAX).
fn at80(used: u64, cap: u64) -> bool {
    u128::from(used) * 5 >= u128::from(cap) * 4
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
    /// When the current cap window began (unix seconds); `requests` and
    /// `tokens` are its counts. 0 with no window.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub window_start: u64,
    /// The 80% warnings already raised, one key per cap per window.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warned: Vec<String>,
    /// The raised warnings that are not sent yet, one for each reader, oldest
    /// first: each leaves when its mail is sent (spend::send_owed).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub owed: Vec<Owed>,
}

/// Mail a receipt still owes: to the agent inside, or to root.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Owed {
    pub to: String,
    pub msg: String,
    /// The one word to root that the sandbox ended owing warnings.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub ended: bool,
}

impl Receipt {
    /// The daily window, resetting every 24h (window_secs) from its start:
    /// starts a new cap window when the current one has ended: its counts go
    /// back to 0 (a reservation in flight stays held), and so do its warnings.
    pub fn roll_window(&mut self, now: u64) {
        let w = self.caps.window_secs;
        if w == 0 {
            return;
        }
        // A start not yet come (an edited receipt, a clock set back) is now.
        // A new window starts from now, so the count starts again at most
        // once per window_secs.
        if self.usage.window_start == 0 || self.usage.window_start > now {
            self.usage.window_start = now;
        } else if now >= self.usage.window_start.saturating_add(w) {
            self.usage.window_start = now;
            self.usage.tokens = 0;
            self.usage.requests = 0;
            self.usage.warned.retain(|k| k.starts_with("token_ttl@"));
        }
    }

    /// The caps this use has just passed 80% of, each said once per cap per
    /// window (and the token's life once per expiry): what to tell the agent
    /// and the owner, with the command that raises it. The receipt owes each
    /// of the two that mail from here on (`usage.owed`). None once the sandbox
    /// has ended: a request in flight is still settled then, and nobody can
    /// act on a warning.
    pub fn cap_warnings(&mut self, now: u64) -> Vec<String> {
        if self.token_sha256.is_none() || !self.state.live() {
            return Vec::new();
        }
        let per = if self.caps.window_secs == 0 {
            ""
        } else {
            " today"
        };
        let ws = self.usage.window_start;
        let held = self.usage.tokens.saturating_add(self.usage.reserved);
        let life = self.caps.token_expires_at.saturating_sub(self.created_at);
        let lived = now.saturating_sub(self.created_at);
        let id = self.id.clone();
        let checks = [
            (
                format!("tokens@{ws}"),
                at80(held, self.caps.max_tokens),
                format!(
                    "{held} of its {} model tokens{per}; raise it: cel sandbox caps {id} --max-tokens {}",
                    self.caps.max_tokens,
                    self.caps.max_tokens.saturating_mul(2).max(1)
                ),
            ),
            (
                format!("requests@{ws}"),
                at80(self.usage.requests, self.caps.max_requests),
                format!(
                    "{} of its {} model requests{per}; raise it: cel sandbox caps {id} --max-requests {}",
                    self.usage.requests,
                    self.caps.max_requests,
                    self.caps.max_requests.saturating_mul(2).max(1)
                ),
            ),
            (
                format!("token_ttl@{}", self.caps.token_expires_at),
                life > 0 && at80(lived, life),
                format!(
                    "its model token expires in {} minutes; extend it: cel sandbox caps {id} --token-ttl 1440 --ttl 1440",
                    self.caps.token_expires_at.saturating_sub(now) / 60
                ),
            ),
        ];
        let mut out = Vec::new();
        for (key, hit, what) in checks {
            if hit && !self.usage.warned.contains(&key) {
                self.usage.warned.push(key);
                let msg = format!("sandbox {id} is at 80% of a cap: {what}");
                for to in self.agent.iter().map(String::as_str).chain(["root"]) {
                    let o = Owed {
                        to: to.into(),
                        msg: msg.clone(),
                        ended: false,
                    };
                    if !self.usage.owed.contains(&o) {
                        self.usage.owed.push(o);
                    }
                }
                out.push(msg);
            }
        }
        out
    }

    /// Its sandbox has ended: the warnings it still owes help nobody now, so
    /// it owes root one word instead, naming each and who did not get it.
    pub fn owe_ended(&mut self) {
        if self.state.live() || self.usage.owed.iter().all(|o| o.ended) {
            return;
        }
        let unsent: Vec<String> = self
            .usage
            .owed
            .iter()
            .filter(|o| !o.ended)
            .map(|o| format!("to {}: {}", o.to, o.msg))
            .collect();
        self.usage.owed = vec![Owed {
            to: "root".into(),
            msg: format!(
                "sandbox {} ended before these warnings could be sent - {}",
                self.id,
                unsent.join("; ")
            ),
            ended: true,
        }];
    }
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
    /// The provider's API that made it, where a provider has more than one:
    /// `v0` or `v2` on Daytona (none, from before v2, is v0). Every later
    /// operation on the sandbox goes to that API.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api: Option<String>,
    /// The size it was made at, where its provider sets one at create
    /// (Daytona v2): cores, memory guarantee and limit, disk.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<crate::provider::Size>,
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
    /// (`cel agent note`), brought up by the relay.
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
    /// The agent's in-sandbox inbox wake, as it last said (`cel agent list
    /// wake`), brought up by the mail relay.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wake: Option<Wake>,
    /// When the mail relay last finished a pass (this host's clock), written
    /// at most once a minute: what says the relay, and so `wake`, is current.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub relayed_at: u64,
    /// An agent sandbox's lifecycle (agentlife.rs): who is using it from
    /// this host, its last save, its last resume.
    #[serde(default, skip_serializing_if = "Life::is_empty")]
    pub life: Life,
}

/// What the lifecycle of an agent sandbox keeps (agentlife.rs).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Life {
    /// Host processes using the sandbox now (`attach`, `exec`), each
    /// removed when it ends; one whose process is gone counts for nothing.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub holds: Vec<Hold>,
    /// The host checkout the sandbox's work came from (`create
    /// --host-repo`): where its branches are saved.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_repo: Option<String>,
    /// Where `host_repo` came from when not `create --host-repo`: inferred
    /// from its agent's Rex receipt (agentlife::infer_host_repo) by the proof
    /// that matched, `url` (its `origin` URL is /cel/work's) or `commit` (it
    /// holds a commit /cel/work's `origin` had); set by the owner (`cel
    /// sandbox set`); or `save --repo`.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub host_repo_from: String,
    /// The snapshot (image) it was made from, when one was named: `--image`,
    /// `CEL_SANDBOX_DAYTONA_IMAGE` or the agent snapshot. An offload run that
    /// uses it again says when that is no longer the one a new sandbox boots.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
    /// The last save of its branches; cleared when it runs again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub saved: Option<Saved>,
    /// When root was told the sandbox is kept, stopped, for work not saved
    /// (unix seconds); 0 never.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub kept_at: u64,
    /// Its last resume and how long the agent took to be ready.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume: Option<Resume>,
    /// Destroyed without saving its work (`destroy --discard`, or a create
    /// or launch that failed before any work).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub discard_work: bool,
    /// How many times its life (and its token's) was extended while in use.
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub extended: u32,
    /// When an end of life (or a destroy asked for) first found a save of it running and left it
    /// alone (unix seconds); 0 none. A lock held longer than a save's own limit is not a live save
    /// (agentlife::BUSY_BOUND_MARGIN): the sandbox is then dealt with as one whose work is not saved.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub busy_since: u64,
    /// When it was stopped at its maximum lifetime and root told (unix
    /// seconds): kept, never destroyed for its age, never resumed; 0 never.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub retired_at: u64,
    /// When a destroy asked for was refused for its unsaved work (unix
    /// seconds): kept stopped, not resumed by mail or an attach, until an
    /// explicit `resume` or `destroy --discard`; 0 never.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub destroy_pending_at: u64,
    /// The newest mail waiting when mail last woke it (its id): only newer
    /// mail wakes it again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub woke_for: Option<String>,
    /// The `seen_at` of the error turn a lost-link wake was claimed for
    /// (agentlife::wake_for_lost_link_with): one wake per error.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub error_wake_for: u64,
    /// Lost-link wakes (or the one word to root) in a row, with no turn that
    /// ended idle between (agentlife::lost_link_due). Only an idle turn clears it.
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub error_wakes: u32,
    /// Mail wakes that failed in a row, the last one's time (unix seconds),
    /// and whether root was told; all cleared by a wake that works.
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub wake_failures: u32,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub wake_failed_at: u64,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub wake_told: bool,
    /// The one resume under way (by pid and process start time): another
    /// waits for it and joins it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resuming: Option<Hold>,
    /// When a save of this stopped sandbox claimed its start at the provider
    /// (agentlife::claim_start, for cli `save`; unix seconds). Cleared by this
    /// host's stop of it (reaper::host_stop), by a resume of it by this host
    /// or the owner, by a start the reaper records as anyone else's, and by
    /// the save itself when its provider refused the start. Found set and
    /// fresh (reaper::save_mark_max) on a sandbox running with no save under
    /// way, and its start not from before the mark, the save ended after
    /// starting it and before its own stop: the reaper stops it again as
    /// cel's (reaper::provider_start), rather than taking the start for
    /// someone else's.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub save_start: u64,
    /// When the receipt last changed what its provider's state is judged by
    /// (`state`, the stop and resume records, a start the reaper recorded, a
    /// save's mark, a claim under way), in epoch milliseconds; 0 never. Set by
    /// [`update`] alone. A provider listing taken before it may show the
    /// sandbox as it was before the change, so the reaper judges the receipt on
    /// a listing taken after it (reaper::changed_after).
    #[serde(default, skip_serializing_if = "is_zero")]
    pub state_at: u64,
    /// The last time the provider stopped it on its own while this receipt
    /// said running (its idle backstop, its dashboard): found by the reaper,
    /// the relay or the model link, or by a stop or resume asked for.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_stop: Option<ProviderStop>,
    /// `owner` when the owner stopped it: `cel sandbox stop` from his own
    /// shell, or its provider on its own (his dashboard, or a limit he set).
    /// His stop is final: nothing of ours resumes it (agentlife::owner_stopped);
    /// his start at the provider's dashboard does (reaper::provider_start),
    /// and so does `cel sandbox resume --owner` from his own shell. Cleared
    /// by his resume. `host` when this host stopped it (reaper::host_stop):
    /// cel's own stop, which mail resumes as before.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub stopped_by: String,
    /// When the owner, or this host, stopped it (unix seconds).
    #[serde(default, skip_serializing_if = "is_zero")]
    pub stopped_at: u64,
    /// A stop this host is making at its provider, begun (reaper::host_stop):
    /// when, and the note it will carry. Set under the receipt's lock before
    /// the provider is asked, so a provider stop found while it is in flight is
    /// this host's, not the owner's (reaper::record_provider_stop leaves the
    /// receipt alone for the window). Withdrawn when the provider refuses the
    /// stop; the stop's own record clears it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_stop: Option<HostStop>,
    /// The stop (its `stopped_at`, or its provider stop's time) root was
    /// told mail is waiting for: once a stop.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub stop_mail_told: u64,
    /// Who last resumed it past the owner's stop: `owner (dashboard)` (his
    /// start at the provider's dashboard, by its audit log) or `owner
    /// (shell)` (`cel sandbox resume --owner`), and when (unix seconds).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub resumed_by: String,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub resumed_at: u64,
    /// A start at its provider that cel cannot put to the owner (an API key's
    /// or a partner application's, none in the audit log, the log unreadable,
    /// or a provider that keeps none): recorded running, its agent not
    /// started, root told once. Cleared by the owner's resume or the next stop.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_start: Option<ProviderStart>,
    /// A refusal of the provider's audit log for its plan or the kind of key
    /// (HTTP 401 or 403), remembered so that the reaper does not ask on every
    /// pass ([`AuditRefused`]). Any other answer of the log clears it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audit_refused: Option<AuditRefused>,
    /// Every change of its state, oldest first (at most HISTORY_MAX): its
    /// runs, for the daily line to root (daily.rs).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub history: Vec<Event>,
}

/// The most state changes a receipt keeps.
pub const HISTORY_MAX: usize = 500;

/// A change of a sandbox's state: to `state`, at `at` (unix seconds).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Event {
    pub at: u64,
    pub state: String,
}

/// A stop the provider made on its own, as this host found it.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct ProviderStop {
    /// The provider.
    pub by: String,
    /// When this host found it (unix seconds).
    pub at: u64,
}

/// A stop this host is making at its provider (`life.host_stop`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct HostStop {
    /// When it began (unix seconds).
    pub at: u64,
    /// The note it carries: why, and who asked.
    pub why: String,
}

/// A start at the provider that cel cannot put to the owner (`life.provider_start`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct ProviderStart {
    /// The provider.
    pub by: String,
    /// When this host found it (unix seconds).
    pub at: u64,
    /// What its audit log said of it.
    pub why: String,
    /// Who started it is not known: the log could not be read, or the
    /// provider keeps none. It is not taken as the owner's for that, and is
    /// said to be one cel cannot tell.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub unknown: bool,
}

/// A refusal of a provider's audit log for its plan or the kind of key
/// (`life.audit_refused`), as the reaper remembers it. The key itself is never
/// stored: its sha256 shows whether it changed, and a changed key is asked
/// again at once. The memory ends after `reaper::AUDIT_REFUSAL_MAX`, so a
/// plan that was upgraded is found.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct AuditRefused {
    /// When it was refused (unix seconds).
    pub at: u64,
    /// sha256 (hex) of the key the read was made with.
    pub key_sha256: String,
    /// The error the read gave: the provider's message and HTTP status.
    pub error: String,
}

impl Life {
    pub fn is_empty(&self) -> bool {
        *self == Life::default()
    }
}

fn is_zero_u32(n: &u32) -> bool {
    *n == 0
}

/// A host process using a sandbox: `kind` is `attach`, `exec` or `offload`;
/// `start` is the process's start time (/proc/<pid>/stat), so a reused pid is
/// not it. A run's hold names the run's owner and workspace: while it holds
/// the sandbox, the charges made to the sandbox are the run's (reaper::payer).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Hold {
    pub kind: String,
    pub pid: u32,
    pub start: u64,
    pub since: u64,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub owner: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub workspace: String,
}

/// One save of an agent sandbox's branches (agentlife::save).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Saved {
    pub at: u64,
    /// Every commit not on its remote is under refs/cel-sandbox in the host
    /// checkout: nothing would be lost if the sandbox went.
    pub complete: bool,
    /// Made while its agent could go on working, so what it did since may not be
    /// in it. Off once this host stops or destroys the sandbox on this save.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub working: bool,
    /// The refs it fetched (or found already there).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub refs: Vec<String>,
    /// Branches with commits not saved: `<checkout> <branch> (<n> commits)`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unsaved: Vec<String>,
    /// Where its bundles were kept, when no host checkout took them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stored: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// What the save did on its own and says once: a stale lock of an earlier,
    /// interrupted save that it removed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes: Vec<String>,
}

/// A resume, in milliseconds since the epoch: asked, the provider done,
/// the agent ready (its model link up, if it has one, and a heartbeat from
/// the runtime started after the resume). 0 is not yet.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Resume {
    /// `mail`, `attach` or `resume` (the command).
    pub by: String,
    pub started_ms: u64,
    #[serde(default)]
    pub resumed_ms: u64,
    #[serde(default)]
    pub ready_ms: u64,
    /// The wake report's sandbox time before the resume: a later one is the
    /// new runtime's.
    #[serde(default)]
    pub wake_ts_before: u64,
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
    /// idle, working, blocked, or error (its turn ended on an error).
    pub agent_status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session: Option<String>,
    /// When the hook reported it (unix seconds, the sandbox's clock).
    #[serde(default)]
    pub ts: u64,
    /// The message of an error turn: what ended it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// When the relay first brought this turn up (unix seconds, this host's
    /// clock): since when an error has stood.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub seen_at: u64,
}

impl SessionNote {
    /// The same turn report: what the sandbox said, not when this host saw it.
    pub fn same_turn(&self, other: &SessionNote) -> bool {
        self.agent_status == other.agent_status
            && self.agent_session == other.agent_session
            && self.ts == other.ts
            && self.error == other.error
    }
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

/// Held by whoever sends what receipt `id` owes (spend::send_owed), so no two
/// send the same mail. It is not the receipt's lock: a model request takes
/// that one, and never waits for a send. None when another holds it, unless
/// `wait`.
pub fn owed_lock(id: &str, wait: bool) -> Result<Option<Lock>> {
    if !util::valid_id(id) {
        bail!("not a sandbox id: {id:?}");
    }
    let f = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(paths::receipts().join(format!("{id}.owed.lock")))?;
    if wait {
        f.lock()?;
    } else {
        match f.try_lock() {
            Ok(()) => {}
            Err(fs::TryLockError::WouldBlock) => return Ok(None),
            Err(fs::TryLockError::Error(e)) => return Err(e.into()),
        }
    }
    Ok(Some(Lock(f)))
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

/// What the provider's state is judged by (reaper::judge): the state, the stop
/// and resume records, a start the reaper recorded, a save's mark and a claim
/// under way. A write that changes any of these is a change to the receipt's
/// provider state, which `life.state_at` records.
#[derive(PartialEq)]
struct Judged {
    state: State,
    stopped_by: String,
    stopped_at: u64,
    resumed_at: u64,
    provider_stop: Option<ProviderStop>,
    provider_start: Option<ProviderStart>,
    host_stop: Option<HostStop>,
    save_start: u64,
    resuming: Option<Hold>,
}

impl Judged {
    fn of(r: &Receipt) -> Judged {
        let l = &r.life;
        Judged {
            state: r.state,
            stopped_by: l.stopped_by.clone(),
            stopped_at: l.stopped_at,
            resumed_at: l.resumed_at,
            provider_stop: l.provider_stop.clone(),
            provider_start: l.provider_start.clone(),
            host_stop: l.host_stop.clone(),
            save_start: l.save_start,
            resuming: l.resuming.clone(),
        }
    }
}

/// Read, change and write one receipt under its lock. `f` may refuse.
pub fn update<F>(id: &str, f: F) -> Result<Receipt>
where
    F: FnOnce(&mut Receipt) -> Result<()>,
{
    let l = lock(id)?;
    let mut r = load(id)?;
    let was = r.state;
    let judged = Judged::of(&r);
    f(&mut r)?;
    r.updated_at = util::now();
    if Judged::of(&r) != judged {
        r.life.state_at = util::wall_ms();
    }
    // Each change of state is kept, with when: the receipt's runs.
    if r.state != was {
        r.life.history.push(Event {
            at: r.updated_at,
            state: r.state.as_str().into(),
        });
        let over = r.life.history.len().saturating_sub(HISTORY_MAX);
        r.life.history.drain(..over);
        // A start not put to the owner lasts while it runs.
        if r.state != State::Running {
            r.life.provider_start = None;
        }
    }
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
            api: None,
            size: None,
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
            life: Life::default(),
        }
    }

    /// Runs `f` with the fake provider in a fresh home (its sandboxes under
    /// `fake` there): the test lock held, a runtime to drive the provider's
    /// calls with, and the fake's knobs cleared again after.
    pub fn with_fake<T>(f: impl FnOnce(&std::path::Path, &tokio::runtime::Runtime) -> T) -> T {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        // Cleared first too: a test that panicked never reached the cleanup below.
        std::env::remove_var("CEL_SANDBOX_FAKE_AUDIT");
        let d = tmp_home();
        std::env::set_var("CEL_SANDBOX_FAKE_DIR", d.join("fake"));
        std::env::set_var(
            "DOCKER_HOST",
            format!("unix://{}", d.join("no-docker.sock").display()),
        );
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let out = f(&d, &rt);
        for k in [
            "CEL_SANDBOX_FAKE_DIR",
            "CEL_SANDBOX_FAKE_STOP_SECS",
            "CEL_SANDBOX_FAKE_AUDIT",
            "CEL_SANDBOX_DEADLINE_SECS",
            "CEL_SANDBOX_FAKE_FAIL",
            "DOCKER_HOST",
        ] {
            std::env::remove_var(k);
        }
        fs::remove_dir_all(d).unwrap();
        out
    }

    /// A running agent sandbox `id` at the fake provider (under [`with_fake`]),
    /// its receipt written: its agent `w1`, and a life not near its end. With
    /// `runtime`, its folder also holds what a wake starts its runtime with: a
    /// launch script, and a tmux whose `has-session` finds no session and
    /// whose `new-session` starts one.
    pub fn fake_agent(
        rt: &tokio::runtime::Runtime,
        id: &str,
        runtime: bool,
    ) -> (crate::provider::Any, String, Receipt) {
        let p = crate::provider::Any::open("fake").unwrap();
        let now = util::now();
        let mut r = sample(id);
        r.purpose = "agent".into();
        r.agent = Some("w1".into());
        r.state = State::Running;
        r.created_at = now;
        r.last_active_at = now;
        let pid = rt
            .block_on(p.create(&crate::provider::Spec {
                id: id.into(),
                owner: "alice".into(),
                workspace: "ws".into(),
                image: None,
                env: vec![
                    ("CEL_ROOT".into(), "/cel".into()),
                    ("PATH".into(), "/usr/bin:/bin".into()),
                ],
                ttl_secs: 0,
                idle_secs: 0,
                size: None,
                limits: crate::provider::Limits::Agent,
            }))
            .unwrap();
        r.provider_id = Some(pid.clone());
        create(&r).unwrap();
        if runtime {
            use std::os::unix::fs::PermissionsExt;
            let root = PathBuf::from(std::env::var_os("CEL_SANDBOX_FAKE_DIR").unwrap())
                .join(&pid)
                .join("root");
            fs::create_dir_all(root.join("cel/state")).unwrap();
            fs::create_dir_all(root.join("cel/bin")).unwrap();
            fs::write(root.join("cel/state/launch.sh"), "#!/bin/sh\nexit 0\n").unwrap();
            let tmux = root.join("cel/bin/tmux");
            fs::write(
                &tmux,
                "#!/bin/sh\ncase \"$1\" in\n  has-session) exit 1 ;;\n  *) exit 0 ;;\nesac\n",
            )
            .unwrap();
            fs::set_permissions(&tmux, fs::Permissions::from_mode(0o755)).unwrap();
        }
        (p, pid, r)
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

    #[test]
    fn a_day_window_starts_again_and_warns_once_per_cap_per_day() {
        let mut r = sample("sbx-w");
        r.token_sha256 = Some("x".into());
        r.caps = Caps {
            max_tokens: 100,
            max_requests: 10,
            window_secs: 86400,
            token_expires_at: 1_000_000,
            ..Caps::default()
        };
        r.roll_window(1000);
        assert_eq!(r.usage.window_start, 1000);
        r.usage.tokens = 79;
        assert!(r.cap_warnings(1000).is_empty());
        r.usage.tokens = 80;
        let w = r.cap_warnings(1000);
        assert_eq!(w.len(), 1);
        assert!(
            w[0].contains("cel sandbox caps sbx-w --max-tokens 200"),
            "{w:?}"
        );
        assert!(r.cap_warnings(1001).is_empty(), "warned twice in one day");
        r.usage.reserved = 3;
        r.roll_window(1000 + 86400 * 2 + 7);
        assert_eq!(r.usage.window_start, 1000 + 86400 * 2 + 7);
        assert_eq!(
            (r.usage.tokens, r.usage.requests, r.usage.reserved),
            (0, 0, 3)
        );
        // A start in the future is now, keeping the count; the next reset is
        // a whole window on.
        r.usage.tokens = 3;
        r.usage.window_start = u64::MAX - 1;
        r.roll_window(5000);
        assert_eq!((r.usage.window_start, r.usage.tokens), (5000, 3));
        r.roll_window(5000 + 86399);
        assert_eq!(r.usage.tokens, 3);
        r.usage.tokens = 90;
        assert_eq!(r.cap_warnings(1000 + 86400 * 2 + 8).len(), 1);
        // The token's life: once, at 80% of it.
        assert!(r.cap_warnings(800_000).is_empty());
        assert!(r.cap_warnings(800_001)[0].contains("--token-ttl"));
        assert!(r.cap_warnings(800_002).is_empty());
    }

    #[test]
    fn a_receipt_without_windows_reads_as_a_whole_life_count() {
        let mut v = serde_json::to_value(sample("sbx-h")).unwrap();
        v["caps"] = serde_json::json!({"max_tokens": 100000000u64, "max_requests": 100000, "models": ["m"], "token_expires_at": 9});
        v["usage"] = serde_json::json!({"requests": 3, "tokens": 5, "reserved": 0});
        let mut r: Receipt = serde_json::from_value(v).unwrap();
        assert_eq!(r.caps.window_secs, 0);
        r.roll_window(10_000_000);
        assert_eq!((r.usage.tokens, r.usage.window_start), (5, 0));
        assert!(!serde_json::to_string(&r).unwrap().contains("window"));
        // Extreme values never panic: in the proxy that would be a 500.
        r.token_sha256 = Some("x".into());
        r.caps.max_tokens = u64::MAX;
        r.caps.max_requests = u64::MAX;
        r.caps.token_expires_at = u64::MAX;
        r.caps.window_secs = u64::MAX;
        r.usage = Usage {
            tokens: u64::MAX,
            reserved: u64::MAX,
            requests: u64::MAX,
            window_start: u64::MAX,
            ..Usage::default()
        };
        r.roll_window(u64::MAX);
        assert_eq!(r.cap_warnings(u64::MAX).len(), 2);
    }

    /// `life.state_at` moves for a change the reaper judges (a stop, a resume)
    /// and not for one it does not (a relay's heartbeat, a note): a busy relay
    /// never holds the reaper off a sandbox.
    #[test]
    fn state_at_moves_for_a_stop_or_resume_and_not_for_a_heartbeat() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        create(&sample("sbx-t")).unwrap();
        update("sbx-t", |r| {
            r.state = State::Running;
            Ok(())
        })
        .unwrap();
        let running = load("sbx-t").unwrap().life.state_at;
        assert!(running > 0, "a change to running is recorded");
        update("sbx-t", |r| {
            r.relayed_at = 5;
            r.note = Some("heartbeat".into());
            Ok(())
        })
        .unwrap();
        assert_eq!(load("sbx-t").unwrap().life.state_at, running);
        while util::wall_ms() <= running {
            std::hint::spin_loop();
        }
        update("sbx-t", |r| {
            r.state = State::Stopped;
            r.life.stopped_by = "host".into();
            Ok(())
        })
        .unwrap();
        assert!(load("sbx-t").unwrap().life.state_at > running);
        fs::remove_dir_all(d).unwrap();
    }
}
