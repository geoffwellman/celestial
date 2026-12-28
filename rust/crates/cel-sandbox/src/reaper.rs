//! THE REAPER: the only code that destroys sandboxes. It runs as a task in
//! `cel sandbox-lifecycle`, and once from the command line as
//! `cel sandbox reap --once [--owner X]` (and for `destroy`, which only asks).
//!
//! One pass compares each provider's listing with the receipts:
//! * a listed sandbox with no receipt is KEPT and alerted on - never deleted;
//! * a listed sandbox whose receipt says it is gone (`failed`, `destroyed`)
//!   is a leftover of ours: destroyed, and alerted on - unless the provider
//!   is taking it down already (`destroying`), or refuses the DELETE as busy
//!   with another change: pending, neither an error nor an alert, asked
//!   again on later passes, and alerted on only once it is still there
//!   PENDING_MAX after it was first seen so (`pending_since`);
//! * a receipt marked `destroy_requested`, or past `expires_at`, is destroyed
//!   and marked `destroyed` - an agent sandbox only once its work is saved
//!   to the host (agentlife::before_destroy); one whose work is not is
//!   stopped and kept instead, and at its end of life root is told once;
//! * a sandbox the receipt says is running that its provider has stopped
//!   on its own (its idle backstop, its dashboard) is recorded stopped
//!   (`life.provider_stop`): the owner's stop, which nothing here undoes -
//!   it stays stopped until the owner resumes it. Root and its owner are
//!   told once ([`record_provider_stop`]; the relay and the model link find
//!   it sooner, [`check_stopped`]);
//! * a sandbox the receipt says is stopped that its provider says is
//!   running, with no resume of ours under way: a save of ours that ended
//!   after it started the sandbox and before its own stop was recorded (its
//!   mark, `life.save_start`, fresh, and the start not one from before it) -
//!   stopped again as this host's stop ([`save_cut_off`]); otherwise started
//!   by someone else: by its provider's audit log, the owner at its dashboard
//!   (a user, no API key) - his resume, recorded, and an agent's runtime
//!   started again - or anyone else, recorded running with its agent not
//!   started, root told once ([`provider_start`]); a log that cannot be read
//!   (or a provider with none) leaves who started it unknown, and that is
//!   what is said, never that it was not the owner's;
//! * a running agent sandbox in use is said to be to its provider, whose
//!   own idle stop then does not stop it mid-work;
//! * a provider's own end of life for a sandbox (Daytona's TTL) is kept 10
//!   minutes past the receipt's, as that moves (an extension, `caps --ttl`,
//!   an older sandbox made without one);
//! * a running sandbox over its hard spend cap is stopped and alerted on;
//! * a running agent sandbox in use near its end of life has it extended,
//!   its token's too (agentlife::extend); one idle by every rule of
//!   agentlife (sandbox.idle_stop_min) is saved and stopped;
//! * any other running sandbox idle past `idle_secs` is stopped, unless a
//!   live hold says it is in use (a `cel box offload` run);
//! * a live receipt whose sandbox is missing from a listing that succeeded is
//!   marked `lost` and alerted on;
//! * a `creating` receipt whose sandbox the provider has (a create that died
//!   midway) is adopted; one the provider never shows within 10 minutes is
//!   marked `failed`.
//!
//! A provider whose listing fails is skipped for the pass: nothing is
//! concluded from a listing that did not happen.

use serde::Serialize;
use std::collections::BTreeSet;

use crate::agentlife::{self, Go};
use crate::provider::{deadline, no_answer, refused, Any, Destroyed, Info, Start, END_MARGIN};
use crate::receipt::{self, Receipt, State};
use crate::{alert, ledger, util, Error, Result};

/// How far a provider's own end of life may drift from where the reaper
/// wants it before it is set again (seconds): its whole-minute rounding.
const END_SLACK: u64 = 120;

/// The state word of a sandbox a provider is already taking down (Daytona's
/// `destroying`, Docker's `removing`): gone, for every judgement here.
pub const DESTROYING: &str = "destroying";

/// How long a sandbox may stay pending after its receipt said it is gone
/// before that is alerted on (seconds).
const PENDING_MAX: u64 = 600;

#[derive(Debug, Default, Clone)]
pub struct Opts {
    pub owner: Option<String>,
    /// Only this receipt (and no unknown-sandbox alerts).
    pub only: Option<String>,
}

#[derive(Debug, Default, Serialize)]
pub struct Report {
    pub destroyed: Vec<String>,
    pub stopped: Vec<String>,
    pub adopted: Vec<String>,
    pub lost: Vec<String>,
    /// Provider ids kept because nothing accounts for them.
    pub kept_unknown: Vec<String>,
    /// Agent sandboxes stopped and kept, not destroyed: work not saved.
    pub kept: Vec<String>,
    /// Agent sandboxes in use whose life was extended.
    pub extended: Vec<String>,
    /// Agent sandboxes whose end of life or destroy THIS pass put off: a save of
    /// it was running (neither kept nor destroyed; asked again on the next pass).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub later: Vec<String>,
    /// Recorded stopped: their provider had stopped them on its own.
    pub provider_stopped: Vec<String>,
    /// Started at their provider by the owner at its dashboard: resumed.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub owner_resumed: Vec<String>,
    /// Started at their provider and not taken as the owner's: its audit log
    /// shows another start or none, or cannot say, which is said. Recorded
    /// running, their agent not started.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub provider_started: Vec<String>,
    /// Receipts whose stop or resume was recorded after this pass listed their
    /// provider (`changed_after`): not judged this pass; the next one judges them.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub listing_stale: Vec<String>,
    /// Receipts whose last state change is stamped later than this host's clock
    /// (`clock_ahead`): the clock stepped back after the write. They are judged
    /// all the same; the pass names each once here, so the step back is visible.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub clock_ahead: Vec<String>,
    /// Workspaces whose daily line went to root this pass (daily.rs).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub daily: Vec<String>,
    pub errors: Vec<String>,
}

/// Where a receipt's sandbox lives: its provider, and on `daytona` the API
/// that made it (`v0` for a receipt from before there was a choice); ""
/// for a provider with one API.
fn place(r: &Receipt) -> (String, String) {
    let api = match r.provider.as_str() {
        "daytona" => r.api.clone().unwrap_or_else(|| "v0".into()),
        _ => String::new(),
    };
    (r.provider.clone(), api)
}

/// The providers a pass looks at, each Daytona API apart: those a live
/// receipt names (a destroyed one needs nothing more, so a Daytona API whose
/// key was taken out once its last sandbox ended is not asked for), plus
/// `local-docker` when its socket exists, each Daytona API whose key is
/// configured - or whose key file cannot be read, so that is reported - and
/// `fake` when it is configured.
fn providers(receipts: &[Receipt]) -> BTreeSet<(String, String)> {
    let mut s: BTreeSet<(String, String)> = receipts
        .iter()
        .filter(|r| r.state.live())
        .map(place)
        .collect();
    if crate::docker::socket_path().exists() {
        s.insert(("local-docker".into(), String::new()));
    }
    for api in crate::daytona::Api::ALL {
        if !matches!(crate::daytona::configured_api(api), Ok(false)) {
            s.insert(("daytona".into(), api.label().into()));
        }
    }
    if std::env::var_os("CEL_SANDBOX_FAKE_DIR").is_some_and(|v| !v.is_empty()) {
        s.insert(("fake".into(), String::new()));
    }
    s
}

/// Gone from the provider: mark it so, under its lock.
fn mark(id: &str, state: State, note: Option<String>) -> Result<Receipt> {
    receipt::update(id, |r| {
        r.state = state;
        if note.is_some() {
            r.note = note;
        }
        Ok(())
    })
}

pub async fn pass(opts: &Opts) -> Report {
    let mut rep = Report::default();
    let (all, errs) = receipt::all();
    for e in errs {
        rep.errors.push(e.0);
    }
    let mine = |owner: &str| opts.owner.as_deref().is_none_or(|o| o == owner);
    let receipts: Vec<Receipt> = repair_legacy_once(all)
        .into_iter()
        .filter(|r| mine(&r.owner))
        .filter(|r| opts.only.as_deref().is_none_or(|o| o == r.id))
        .collect();
    let now = util::now();

    for (name, api) in providers(&receipts) {
        let at = (name.clone(), api.clone());
        let p = match Any::open_at(&name, &api) {
            Ok(p) => p,
            Err(e) => {
                rep.errors.push(e.0);
                continue;
            }
        };
        let listed_at = util::wall_ms();
        let listing: Vec<Info> = match p.list().await {
            Ok(l) => l,
            Err(e) => {
                let shown = if api.is_empty() {
                    name.clone()
                } else {
                    format!("{name} {api}")
                };
                rep.errors
                    .push(format!("{e} - nothing on {shown} was judged this pass"));
                continue;
            }
        };

        // Each listed sandbox is accounted for by a live receipt (judged
        // below), or is a leftover of a receipt that says it is gone (failed or
        // destroyed: ours, unwanted, destroyed), or is unknown: kept and alerted.
        for i in &listing {
            if !opts
                .owner
                .as_deref()
                .is_none_or(|o| i.owner.as_deref() == Some(o))
            {
                continue;
            }
            if opts.only.is_some() && i.cel_id != opts.only {
                continue;
            }
            let rec = i
                .cel_id
                .as_deref()
                .and_then(|c| receipt::load(c).ok())
                .filter(|r| place(r) == at);
            match rec {
                Some(r) if r.state.live() => {}
                // Still listed while the provider takes it down.
                Some(r) if i.state == DESTROYING => pending(&name, &r, i, now, &mut rep),
                Some(r) => match p.destroy(&i.provider_id).await {
                    Ok(Destroyed::Pending) => pending(&name, &r, i, now, &mut rep),
                    // A destroy this reaper already asked for, done now.
                    Ok(Destroyed::Done) if r.pending_since.is_some() => {
                        rep.destroyed.push(r.id.clone());
                    }
                    Ok(Destroyed::Done) => {
                        let msg = format!(
                                "{name} sandbox {} still existed although receipt {} says {}: destroyed",
                                i.provider_id,
                                r.id,
                                r.state.as_str()
                            );
                        if let Err(e) = alert::raise(
                            "leftover_sandbox",
                            &name,
                            &i.provider_id,
                            Some(&r.id),
                            &msg,
                        ) {
                            rep.errors.push(e.0);
                        }
                        rep.destroyed.push(r.id.clone());
                    }
                    Err(e) => rep
                        .errors
                        .push(format!("{}: leftover {}: {e}", r.id, i.provider_id)),
                },
                None => {
                    let msg = format!(
                        "{name} sandbox {} (label cel.sandbox={}, owner {}) has no receipt: kept, not destroyed - inspect it and remove it by hand if it is not wanted",
                        i.provider_id,
                        i.cel_id.as_deref().unwrap_or("-"),
                        i.owner.as_deref().unwrap_or("-")
                    );
                    if let Err(e) = alert::raise(
                        "unknown_sandbox",
                        &name,
                        &i.provider_id,
                        i.cel_id.as_deref(),
                        &msg,
                    ) {
                        rep.errors.push(e.0);
                    }
                    rep.kept_unknown.push(i.provider_id.clone());
                }
            }
        }

        for r in receipts.iter().filter(|r| place(r) == at && r.state.live()) {
            if let Err(e) = judge(&p, r, &listing, listed_at, now, &mut rep).await {
                rep.errors.push(format!("{}: {e}", r.id));
            }
        }
    }
    // The cap warnings a send has failed for: tried again on every pass.
    for r in receipts.iter().filter(|r| !r.usage.owed.is_empty()) {
        let id = r.id.clone();
        match tokio::task::spawn_blocking(move || crate::spend::send_owed(&id, false)).await {
            Ok(errs) => rep.errors.extend(errs),
            Err(e) => rep.errors.push(format!("{}: {e}", r.id)),
        }
    }
    // The spend notices still due (a send that failed) are tried again.
    if opts.owner.is_none() && opts.only.is_none() {
        match tokio::task::spawn_blocking(crate::spend::notify).await {
            Ok(Ok(_)) => {}
            Ok(Err(e)) => rep.errors.push(format!("the spend notices: {e}")),
            Err(e) => rep.errors.push(format!("the spend notices: {e}")),
        }
    }
    // A whole pass also sends the day's line to root, once a day.
    if opts.owner.is_none() && opts.only.is_none() {
        match crate::daily::send(util::now()) {
            Ok(told) => rep.daily = told,
            Err(e) => rep.errors.push(format!("the daily line: {e}")),
        }
    }
    rep
}

/// Was receipt `x` changed after a listing of its provider taken at `listed_at`
/// (epoch milliseconds, read before the listing was asked for)? Its state, a stop
/// or resume it records, or a save's mark (`life.state_at`) changed after that
/// listing, which may show the sandbox as it was before the change: no pass acts
/// on the listing for it, and the next pass judges the receipt on a listing of its
/// own. A write that changes none of those, a heartbeat or a note, is no change.
/// A `state_at` later than this host's clock is not such a change: the clock
/// stepped back after the write, so the receipt is judged all the same
/// ([`clock_ahead`]).
fn changed_after(x: &Receipt, listed_at: u64) -> bool {
    let at = x.life.state_at;
    listed_at < at && at <= util::wall_ms()
}

/// Is receipt `x`'s last state change stamped later than this host's clock now?
/// That is a clock that stepped back after the write (an NTP step). The receipt
/// is still judged; the pass names it once in `Report.clock_ahead`.
fn clock_ahead(x: &Receipt) -> bool {
    x.life.state_at > util::wall_ms()
}

/// A sandbox still at the provider after its receipt said it is gone, which
/// the provider is busy taking down: noted the first time, alerted on once
/// that is PENDING_MAX old.
fn pending(name: &str, r: &Receipt, i: &Info, now: u64, rep: &mut Report) {
    let since = match r.pending_since {
        Some(t) => t,
        None => {
            if let Err(e) = receipt::update(&r.id, |x| {
                x.pending_since.get_or_insert(now);
                Ok(())
            }) {
                rep.errors.push(format!("{}: {e}", r.id));
            }
            now
        }
    };
    let age = now.saturating_sub(since);
    if age < PENDING_MAX {
        return;
    }
    let msg = format!(
        "{name} sandbox {} is still being destroyed {} minutes after receipt {} said {} ({}): check it at {name}",
        i.provider_id,
        age / 60,
        r.id,
        r.state.as_str(),
        i.state
    );
    if let Err(e) = alert::raise("leftover_sandbox", name, &i.provider_id, Some(&r.id), &msg) {
        rep.errors.push(e.0);
    }
}

async fn judge(
    p: &Any,
    r: &Receipt,
    listing: &[Info],
    listed_at: u64,
    now: u64,
    rep: &mut Report,
) -> Result<()> {
    let fresh = receipt::load(&r.id)?;
    // A change stamped later than this host's clock (the clock stepped back after
    // it was written) is judged all the same; the pass says so once.
    if clock_ahead(&fresh) && !rep.clock_ahead.contains(&r.id) {
        rep.clock_ahead.push(r.id.clone());
    }
    // A change recorded after this pass listed the provider: the listing may show
    // the sandbox as it was before it, so nothing is judged on that listing here.
    if changed_after(&fresh, listed_at) {
        rep.listing_stale.push(r.id.clone());
        return Ok(());
    }
    let read;
    let found = match listing.iter().find(|i| {
        r.provider_id.as_deref() == Some(i.provider_id.as_str())
            || i.cel_id.as_deref() == Some(r.id.as_str())
    }) {
        Some(i) => Some(i),
        // Not listed: a listing that is a search (Daytona v2) may be briefly
        // stale after a change, so a recorded sandbox is read on its own
        // before it is taken for lost. One the provider still has is found,
        // as the listing would have shown it; only its own word that it is
        // gone makes it lost, and a read that fails leaves it as it is this
        // pass.
        None => {
            read = match r.provider_id.as_deref() {
                Some(pid) if r.state.live() => match p.unlisted(pid).await {
                    Ok(i) => i,
                    Err(e) => {
                        rep.errors.push(format!(
                            "{}: not in {}'s listing and not read on its own ({e}): left as it is this pass",
                            r.id, r.provider
                        ));
                        return Ok(());
                    }
                },
                _ => None,
            };
            read.as_ref()
        }
    };
    let agent = agentlife::is_agent(r);

    // An agent sandbox in use is never let run out mid-work, nor stopped by
    // its provider's own idle stop: the provider is told it is in use. That
    // idle stop stays the backstop if this host is gone.
    let extended;
    let r = if agent
        && r.state == State::Running
        && r.life.provider_start.is_none()
        && found.is_some_and(|i| i.state == "running")
    {
        if agentlife::judge_use(r, now, agentlife::idle_stop_secs(), agentlife::alive).in_use {
            if let Some(i) = found {
                if let Err(e) = p.refresh_activity(&i.provider_id).await {
                    rep.errors
                        .push(format!("{}: its activity was not refreshed: {e}", r.id));
                }
            }
        }
        extended = agentlife::extend(p, r, now)?;
        match &extended {
            Some(x) => {
                rep.extended.push(x.id.clone());
                x
            }
            None => r,
        }
    } else {
        r
    };

    // The provider's own end of life, the backstop if this host is gone,
    // follows the receipt's: END_MARGIN past it, and never sooner than that
    // from now.
    if let Some(i) = found.filter(|i| i.state != DESTROYING) {
        let at = r.expires_at.max(now).saturating_add(END_MARGIN);
        if i.ends_at.is_none_or(|e| e.abs_diff(at) > END_SLACK) {
            if let Err(e) = p.set_end(&i.provider_id, at).await {
                rep.errors.push(format!(
                    "{}: {}'s own end of life for it was not moved: {e}",
                    r.id, r.provider
                ));
            }
        }
    }

    // Past its maximum lifetime: stopped and kept, never destroyed for it.
    if agent && agentlife::past_max_life(p, r, found, now).await? {
        rep.kept.push(r.id.clone());
        return Ok(());
    }

    let wanted_gone = r.state == State::DestroyRequested || now >= r.expires_at;
    if wanted_gone {
        match if agent {
            agentlife::before_destroy(p, r, found, now).await?
        } else {
            Go::Destroy
        } {
            Go::Kept => {
                rep.kept.push(r.id.clone());
                return Ok(());
            }
            // a save of it is running: neither kept nor destroyed this pass
            Go::Later => {
                rep.later.push(r.id.clone());
                return Ok(());
            }
            // its save is complete: a put-off of an earlier pass is over
            Go::Destroy => {
                if r.life.busy_since != 0 {
                    receipt::update(&r.id, |x| {
                        x.life.busy_since = 0;
                        Ok(())
                    })?;
                }
            }
        }
        if let Some(i) = found.filter(|i| i.state != DESTROYING) {
            // What it cost up to now is booked before it goes.
            if p.capabilities().billed && i.state == "running" {
                if let Err(e) = record_cost(p, r, &i.provider_id).await {
                    rep.errors.push(format!("{}: last cost: {e}", r.id));
                }
            }
            if p.destroy(&i.provider_id).await? == Destroyed::Pending {
                receipt::update(&r.id, |x| {
                    x.pending_since.get_or_insert(now);
                    Ok(())
                })?;
            }
        }
        mark(&r.id, State::Destroyed, None)?;
        rep.destroyed.push(r.id.clone());
        return Ok(());
    }

    // Not wanted gone (its life was extended past now): an end of life put
    // off for a running save is over, so the bound starts afresh at the next
    // one - else a save running then would be taken as over the bound at
    // once and cut off (busy_since is the first busy answer's time).
    if r.life.busy_since != 0 {
        receipt::update(&r.id, |x| {
            x.life.busy_since = 0;
            Ok(())
        })?;
    }

    let Some(i) = found else {
        match r.state {
            // A create still in flight, or one that never reached the provider.
            State::Creating => {
                if now.saturating_sub(r.created_at) > 600 {
                    mark(
                        &r.id,
                        State::Failed,
                        Some("never appeared at the provider".into()),
                    )?;
                }
            }
            State::Lost => {}
            _ => {
                mark(
                    &r.id,
                    State::Lost,
                    Some(format!("missing from {}'s listing", r.provider)),
                )?;
                alert::raise(
                    "lost_sandbox",
                    &r.provider,
                    r.provider_id.as_deref().unwrap_or("-"),
                    Some(&r.id),
                    &format!(
                        "sandbox {} (owner {}) is recorded live but {} does not list it",
                        r.id, r.owner, r.provider
                    ),
                )?;
                rep.lost.push(r.id.clone());
            }
        }
        return Ok(());
    };

    if r.state == State::Creating || r.state == State::Lost || r.provider_id.is_none() {
        let pid = i.provider_id.clone();
        let st = if i.state == "running" {
            State::Running
        } else {
            State::Stopped
        };
        receipt::update(&r.id, |x| {
            x.provider_id = Some(pid);
            x.state = st;
            Ok(())
        })?;
        rep.adopted.push(r.id.clone());
        return Ok(());
    }

    // Running there while the receipt says stopped: started by someone
    // else. Recorded; the rest waits for the next pass.
    if r.state == State::Stopped && i.state == "running" {
        return provider_start(p, r, &i.provider_id, now, listed_at, rep).await;
    }
    // One whose start was not put to the owner: its audit log looked at
    // again, in case it now shows his.
    if r.state == State::Running && i.state == "running" && r.life.provider_start.is_some() {
        provider_start(p, r, &i.provider_id, now, listed_at, rep).await?;
    }
    if r.state == State::Running && i.state == "stopped" {
        // What it cost up to its stop is booked now: this reading ends the run
        // at the stop Daytona gives, so the next start is not charged from here.
        if p.capabilities().billed {
            if let Err(e) = record_cost(p, r, &i.provider_id).await {
                rep.errors.push(format!("{}: cost at its stop: {e}", r.id));
            }
        }
        if record_stop(&r.id, &r.provider, i, now, true, Some(listed_at))?.is_some() {
            rep.provider_stopped.push(r.id.clone());
        }
        return Ok(());
    }
    if i.state != "running" {
        return Ok(());
    }
    if p.capabilities().billed {
        record_cost(p, r, &i.provider_id).await?;
    }
    if r.caps.max_usd > 0.0 {
        let spent = ledger::spent(&r.id)?;
        if spent >= r.caps.max_usd {
            let why = format!(
                "stopped at its cap: USD {spent:.2} of {:.2}",
                r.caps.max_usd
            );
            let note = format!("{why} (by cel)");
            if agent {
                agentlife::stop(p, r, &i.provider_id, &note).await?;
            } else {
                host_stop(p, r, &i.provider_id, &note, None).await?;
            }
            alert::raise(
                "over_cap",
                &r.provider,
                &i.provider_id,
                Some(&r.id),
                &format!(
                    "sandbox {} (owner {}) reached its USD {:.2} cap and was stopped",
                    r.id, r.owner, r.caps.max_usd
                ),
            )?;
            rep.stopped.push(r.id.clone());
            return Ok(());
        }
    }
    // An agent started by someone not the owner: no agent was started, so
    // there is no turn to judge idle; its provider's own idle stop is the
    // backstop.
    if agent && r.life.provider_start.is_none() {
        let secs = agentlife::idle_stop_secs();
        if !agentlife::judge_use(r, now, secs, agentlife::alive).idle {
            return Ok(());
        }
        // The save takes a while, and the agent may be wanted meanwhile: the
        // stop is decided again on the receipt as it is after the save.
        let saved = agentlife::save(p, r, &i.provider_id, true).await;
        let r = receipt::load(&r.id)?;
        let again = agentlife::judge_use(&r, util::now(), secs, agentlife::alive);
        if !again.idle {
            let msg = format!("idle stop called off after its save: {}", again.why);
            eprintln!("cel sandbox: {}: {msg}", r.id);
            receipt::update(&r.id, |x| {
                x.note = Some(msg);
                Ok(())
            })?;
            return Ok(());
        }
        agentlife::stop_saved(
            p,
            &r,
            &i.provider_id,
            &format!(
                "stopped while idle: its runtime idle at its prompt, nothing through it for {} minutes (by cel)",
                now.saturating_sub(r.last_active_at) / 60
            ),
            &saved,
        )
        .await?;
        rep.stopped.push(r.id.clone());
        return Ok(());
    }
    // A live hold (a `cel box offload` run) is use, however long it runs.
    if r.idle_secs > 0
        && now.saturating_sub(r.last_active_at) >= r.idle_secs
        && !r.life.holds.iter().any(agentlife::alive)
    {
        host_stop(p, r, &i.provider_id, "stopped while idle (by cel)", None).await?;
        rep.stopped.push(r.id.clone());
    }
    Ok(())
}

/// The provider stopped sandbox `id` on its own while its receipt said
/// running (`i`, its provider's view): the receipt says stopped, by whom and
/// when. As a rule that is the owner's stop (his dashboard, or a limit he
/// set, `life.provider_stop`): the relay and the model link leave it alone,
/// and nothing resumes it - not mail, not an attach, not the lifecycle, not
/// its launch line - until the owner does, from his own shell
/// (agentlife::owner_stop_text). A stop at the provider's own lifetime
/// timeout (`i.lifetime_stop`: Daytona v2's longest run, a limit this host
/// set) is not his: it is recorded as that (`stopped_by` `lifetime`), and
/// its launch line or a resume starts it again; it is no one's to act on,
/// so no one is told. A stop at the idle moment of an offload sandbox's
/// policy (`i.idle_stop`, see daytona::v2) is this host's idle limit the same
/// way (`stopped_by` `idle`). Only the call that finds it so records it -
/// under the receipt's lock - and, for the owner's stop when `tell`, tells
/// root and the sandbox's owner (when that is not the agent inside), once for
/// this stop. The receipt as recorded, or None when it did not say running, or
/// when this host is stopping it (its mark holds the record back).
pub fn record_provider_stop(
    id: &str,
    provider: &str,
    i: &Info,
    now: u64,
    tell: bool,
) -> Result<Option<Receipt>> {
    record_stop(id, provider, i, now, tell, None)
}

/// [`record_provider_stop`], judged on the listing of `i` taken at `listed_at`
/// (epoch milliseconds): a stop or resume recorded since that listing
/// ([`changed_after`]) is not judged on it, and nothing is recorded.
fn record_stop(
    id: &str,
    provider: &str,
    i: &Info,
    now: u64,
    tell: bool,
    listed_at: Option<u64>,
) -> Result<Option<Receipt>> {
    let at = now.max(1);
    let lifetime = i.lifetime_stop;
    let idle = i.idle_stop;
    let mut found = false;
    let x = receipt::update(id, |x| {
        if x.state != State::Running {
            return Ok(());
        }
        if listed_at.is_some_and(|t| changed_after(x, t)) {
            return Ok(());
        }
        // This host is making this stop now (`life.host_stop`): its own, not the
        // provider's, for the window its mark holds.
        if x.life
            .host_stop
            .as_ref()
            .is_some_and(|h| at < h.at.saturating_add(host_stop_window()))
        {
            return Ok(());
        }
        found = true;
        x.life.host_stop = None;
        x.state = State::Stopped;
        x.life.stopped_at = at;
        x.life.saved = Some(receipt::Saved {
            at,
            error: Some(format!(
                "stopped by {provider} itself: nothing was saved before it stopped"
            )),
            ..receipt::Saved::default()
        });
        if lifetime {
            x.note = Some(format!(
                "stopped by {provider} at its own lifetime timeout (the plan's longest run), its disk kept: its launch line, or cel sandbox resume {id}, starts it again"
            ));
            x.life.stopped_by = LIFETIME_STOP.into();
            return Ok(());
        }
        if idle {
            x.note = Some(format!(
                "stopped by {provider} at its own idle timeout (a limit this host set for its offload sandbox), its disk kept: the next run of its repo starts it again"
            ));
            x.life.stopped_by = IDLE_STOP.into();
            return Ok(());
        }
        x.note = Some(format!(
            "stopped by {provider} itself, not by this host, while its receipt said running: it stays stopped until the owner resumes it"
        ));
        x.life.provider_stop = Some(receipt::ProviderStop {
            by: provider.into(),
            at,
        });
        // The owner's stop, as one from his shell is; nothing could be
        // saved before it.
        x.life.stopped_by = "owner".into();
        Ok(())
    })?;
    if !found {
        return Ok(None);
    }
    eprintln!("cel sandbox: {id}: {provider} had stopped it on its own: recorded stopped");
    if tell && !lifetime && !idle {
        let who = format!(
            "sandbox {id} (owner {owner}, workspace {ws}{agent})",
            owner = x.owner,
            ws = x.workspace,
            agent = x
                .agent
                .as_deref()
                .map(|a| format!(", agent {a}"))
                .unwrap_or_default(),
        );
        let msg = format!(
            "{who} was stopped by {provider} itself, not by this host (its dashboard, or its own idle stop), so nothing was saved before it stopped. It is taken as the owner's stop: mail to its agent waits, and no attach or lifecycle resumes it. {}",
            agentlife::owner_stop_text(&x),
        );
        let fp = format!("sandbox-provider-stopped-{id}-{at}");
        let mut to = vec!["root"];
        if x.owner != "root" && Some(x.owner.as_str()) != x.agent.as_deref() {
            to.push(x.owner.as_str());
        }
        for t in to {
            if let Err(e) = agentlife::tell(t, &x.workspace, &msg, &fp) {
                eprintln!("cel sandbox: {id}: {t} was not told {provider} stopped it: {e}");
            }
        }
    }
    Ok(Some(x))
}

/// `life.stopped_by` of a sandbox its provider stopped at its own lifetime
/// timeout: not the owner's stop.
pub const LIFETIME_STOP: &str = "lifetime";

/// `life.stopped_by` of a sandbox its provider stopped at the idle moment of
/// an offload sandbox's policy: this host's idle limit, not the owner's stop.
pub const IDLE_STOP: &str = "idle";

/// `life.stopped_by` of a sandbox this host stopped (`host_stop`): cel's own
/// stop, which mail resumes as before - not the owner's.
pub const HOST_STOP: &str = "host";

/// How long a host's stop of a sandbox holds a provider stop back from the
/// record (seconds). The stop is one provider call, bounded by
/// `provider::deadline()`, and a stop the provider refuses is asked about once
/// more under the same bound: twice the deadline, and a minute for the writes
/// around them. A host that died mid-stop leaves its mark no longer than that;
/// a stop the provider refuses withdraws its mark at once.
pub fn host_stop_window() -> u64 {
    2 * deadline().as_secs() + 60
}

/// THE HOST'S STOP of sandbox `r` at its provider: the path every stop this
/// host makes takes - the idle stop, `cel sandbox stop`, `stop --all`, a stop
/// at a cap or a lifetime, a save of a stopped sandbox, an end of life. Under
/// the receipt's lock, before the provider is asked, the stop is recorded as
/// begun (`life.host_stop`): a provider stop that a pass, the relay or a model
/// link finds while it is in flight is then this host's, not the owner's
/// (record_provider_stop leaves it alone). The provider is asked; then the
/// receipt says what this host did: Stopped, when, `note` (why and who asked),
/// `stopped_by` `host`, and `saved`, the save this host made, where it made
/// one. The owner's stop from before this one stays his, its note too. A save's
/// start mark (`life.save_start`) goes with the stop recorded: the save's start
/// is over. A stop the provider refuses withdraws its stop mark and leaves the
/// save's. One that did not answer keeps its stop mark until its window ends:
/// the provider may have stopped it.
pub async fn host_stop(
    p: &Any,
    r: &Receipt,
    pid: &str,
    note: &str,
    saved: Option<&receipt::Saved>,
) -> Result<Receipt> {
    let began = util::now().max(1);
    receipt::update(&r.id, |x| {
        x.life.host_stop = Some(receipt::HostStop {
            at: began,
            why: note.into(),
        });
        Ok(())
    })?;
    if let Err(e) = p.stop(pid).await {
        // A refusal is no stop: its mark is withdrawn. A call that did not answer
        // may have stopped it, so its mark holds until its window ends.
        if !no_answer(&e) {
            if let Err(w) = receipt::update(&r.id, |x| {
                if x.life.host_stop.as_ref().is_some_and(|h| h.at == began) {
                    x.life.host_stop = None;
                }
                Ok(())
            }) {
                eprintln!(
                    "cel sandbox: {}: its stop mark was not withdrawn: {w}",
                    r.id
                );
            }
        }
        return Err(e);
    }
    receipt::update(&r.id, |x| {
        // A provider stop recorded since this one began is the race's: it is
        // this host's stop, so it comes off the owner's record.
        let raced = x.life.provider_stop.as_ref().is_some_and(|s| s.at >= began);
        if raced {
            x.life.provider_stop = None;
        }
        if raced || !agentlife::owner_stopped(x) {
            x.life.stopped_by = HOST_STOP.into();
            x.life.stopped_at = util::now().max(1);
            x.note = Some(note.into());
        }
        match saved {
            Some(s) => x.life.saved = Some(s.clone()),
            None if raced => x.life.saved = None,
            None => {}
        }
        x.life.host_stop = None;
        x.life.save_start = 0;
        x.state = State::Stopped;
        Ok(())
    })
}

/// [`host_stop`] of an offload sandbox at a run's end, judged by the provider's
/// word first, under the repo's turn. A sandbox the provider shows running is
/// stopped by this host, and that stop is returned. One it shows stopped,
/// plainly (not `stopping`, nor `pausing`, whose stop has not ended), was
/// stopped by its owner or by its own limit: it is judged as the provider's
/// stop (`record_provider_stop`). Any other word (an error, a lost or gone
/// sandbox, one starting or being deleted) is recorded as nothing and stopped as
/// nothing; the next run or the reaper judges it once it is plain. None comes
/// back unless this host stopped it.
pub async fn host_stop_if_running(
    p: &Any,
    r: &Receipt,
    pid: &str,
    note: &str,
) -> Result<Option<Receipt>> {
    let i = p.status(pid).await?;
    match i.state.as_str() {
        "running" => host_stop(p, r, pid, note, None).await.map(Some),
        "stopped" if !matches!(i.native.as_deref(), Some("stopping" | "pausing")) => {
            record_provider_stop(&r.id, p.name(), &i, util::now(), true)?;
            Ok(None)
        }
        _ => Ok(None),
    }
}

/// The host's notes the race left over a provider's stop, as the pre-b150 host
/// wrote them: a stop's own note, or one with the tail `stop_saved` adds ("; its
/// work is not all saved (...)"). The expiry's note (`before_destroy`) is not
/// one: an owner's stop that reached its end of life wears it too.
fn is_race_host_note(note: &str) -> bool {
    let why = note
        .split_once("; its work is not all saved (")
        .map_or(note, |(w, _)| w);
    why == "stopped by cel sandbox stop"
        || why == "stopped by stop --all"
        || why == "stopped while idle"
        || (why.starts_with(
            "stopped while idle: its runtime idle at its prompt, nothing through it for ",
        ) && why.ends_with(" minutes"))
        || (why.starts_with("stopped at its cap: USD ") && why.contains(" of "))
        || (why.starts_with("stopped at its maximum lifetime of ")
            && why.ends_with(" days; kept, never destroyed for it"))
}

/// A receipt the race wrote over (see [`host_stop`]), as the pre-b150 host left
/// it: the owner's mark, the provider's stop and its "nothing saved" at the one
/// time the provider's stop was found, and then the host's own note written over
/// the record's. An owner's stop never has one of those notes.
fn is_race_record(r: &Receipt) -> bool {
    let (Some(p), Some(saved), Some(note)) = (
        r.life.provider_stop.as_ref(),
        r.life.saved.as_ref(),
        r.note.as_deref(),
    ) else {
        return false;
    };
    let nothing_saved = format!(
        "stopped by {} itself: nothing was saved before it stopped",
        p.by
    );
    r.state == State::Stopped
        && r.life.stopped_by == "owner"
        && !saved.complete
        && saved.error.as_deref() == Some(nothing_saved.as_str())
        && saved.at == p.at
        && r.life.stopped_at == p.at
        && is_race_host_note(note)
}

/// Puts a receipt the race wrote over right: its provider stop and the owner's
/// mark come off, `stopped_by` is `host`, and `life.saved` says what is known.
/// The save's own result was written over, so whether all its work is saved is
/// not known and is not claimed; the refs it fetched into its host checkout are
/// said. Any other receipt is returned as it is. The flag is false when a
/// receipt the race wrote over could not be put right.
fn repair_race_record(r: Receipt) -> (Receipt, bool) {
    if !is_race_record(&r) {
        return (r, true);
    }
    let refs = saved_refs(&r);
    let known = if !refs.is_empty() {
        format!(
            "the refs its save fetched are under refs/cel-sandbox/{}/heads/ in its host checkout: {}",
            r.id,
            refs.join(", ")
        )
    } else if r.life.host_repo.is_some() {
        format!(
            "no refs under refs/cel-sandbox/{}/heads/ are in its host checkout",
            r.id
        )
    } else {
        "no host checkout is recorded for it".to_string()
    };
    let error = format!(
        "its save was written over when its stop was recorded, so whether all its work is saved is not known; {known}"
    );
    match receipt::update(&r.id, |x| {
        if is_race_record(x) {
            x.life.provider_stop = None;
            x.life.stopped_by = HOST_STOP.into();
            let at = x.life.saved.as_ref().map_or(x.life.stopped_at, |s| s.at);
            x.life.saved = Some(receipt::Saved {
                at,
                complete: false,
                refs,
                working: false,
                unsaved: Vec::new(),
                stored: None,
                error: Some(error),
                notes: Vec::new(),
            });
        }
        Ok(())
    }) {
        Ok(x) => (x, true),
        Err(e) => {
            eprintln!(
                "cel sandbox: {}: its stop record was not put right: {e}",
                r.id
            );
            (r, false)
        }
    }
}

/// The one-time repair: the first pass of this build puts right, over every
/// receipt, the ones the race wrote over before this build, and then writes its
/// done mark, so no later pass repairs anything. A receipt that wears the race's
/// record after that is not the race's, and is left alone.
fn repair_legacy_once(all: Vec<Receipt>) -> Vec<Receipt> {
    let done = crate::paths::race_repair_done();
    if done.exists() {
        return all;
    }
    let mut put = true;
    let out: Vec<Receipt> = all
        .into_iter()
        .map(|r| {
            let (r, ok) = repair_race_record(r);
            put &= ok;
            r
        })
        .collect();
    if put {
        if let Some(dir) = done.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        if let Err(e) = std::fs::write(&done, b"") {
            eprintln!("cel sandbox: the race repair's done mark was not written: {e}");
        }
    }
    out
}

/// The refs a save of sandbox `r` fetched into its host checkout, under its
/// `heads/` namespace: none when there is no checkout or git cannot say.
fn saved_refs(r: &Receipt) -> Vec<String> {
    let Some(repo) = r.life.host_repo.as_deref() else {
        return Vec::new();
    };
    let prefix = format!("refs/cel-sandbox/{}/heads/", r.id);
    match agentlife::git(
        repo,
        &["for-each-ref", "--format=%(refname)", prefix.as_str()],
    ) {
        Ok(out) => out
            .lines()
            .filter(|l| !l.is_empty())
            .map(str::to_string)
            .collect(),
        Err(e) => {
            eprintln!("cel sandbox: {}: its saved refs were not read: {e}", r.id);
            Vec::new()
        }
    }
}

/// How far before the stop a start in the audit log is still counted
/// (seconds): the provider's clock and this host's may differ.
const START_SLACK: u64 = 60;

/// How long a refusal of a provider's audit log (HTTP 401 or 403) is remembered
/// on the receipt before the log is asked again (seconds). A changed key is
/// asked at once ([`audit_refusal_stands`]); the same key asks again after a
/// day, so an upgrade of the plan is found within a day.
const AUDIT_REFUSAL_MAX: u64 = 24 * 3600;

/// Does the refusal remembered on a receipt stand for a read at `now` made
/// with the key whose sha256 is `key`? Not for another key, which may have the
/// plan or the permissions this one lacked; not once [`AUDIT_REFUSAL_MAX`] has
/// passed. A refusal stamped after `now` (the clock stepped back) does not stand.
fn audit_refusal_stands(m: &receipt::AuditRefused, key: &str, now: u64) -> bool {
    m.key_sha256 == key && m.at <= now && now - m.at < AUDIT_REFUSAL_MAX
}

/// How long a save's mark (`life.save_start`) stands for a save that may have
/// started its sandbox (seconds). A save of a stopped sandbox is a chain of
/// provider calls, each within the provider deadline: its start, the look at
/// its refs, three a checkout (snapshot, bundle, fetch) and its own stop with
/// the one re-ask (host_stop_window) - seven deadlines and a minute for one
/// checkout, 15 minutes at the 120 s default. The reaper looks every 5 minutes
/// and a pass may run 15. Twelve deadlines, never under an hour, covers a save
/// of a few checkouts and a pass or two after it; a mark older than that was
/// left by a save that never got to start its sandbox, and says nothing of a
/// start made since.
pub fn save_mark_max() -> u64 {
    (12 * deadline().as_secs()).max(3600)
}

/// Is sandbox `x`, found running at its provider while its receipt says
/// stopped and no save holds its claim, one a save of ours started and ended
/// before its own stop was recorded: cut off, or its stop failed? Only while
/// its mark is fresh ([`save_mark_max`]); when the audit log names the newest
/// start, only one at or after the mark (a start before it was not the save's)
/// and never the owner's at the dashboard; when the log names none or cannot
/// be read, the fresh mark alone decides. Never a sandbox the owner stopped:
/// a save of it is his own.
fn save_cut_off(x: &Receipt, found: &Result<Option<Start>>, now: u64) -> bool {
    let mark = x.life.save_start;
    if mark == 0 || x.state != State::Stopped || agentlife::owner_stopped(x) {
        return false;
    }
    if now.saturating_sub(mark) > save_mark_max() {
        return false;
    }
    match found {
        Ok(Some(s)) => !s.by_dashboard() && s.at.saturating_add(START_SLACK) >= mark,
        Ok(None) | Err(_) => true,
    }
}

/// A start at the provider this host did not make: sandbox `r` runs there
/// while its receipt says stopped and no resume of ours is under way (one
/// holds `life.resuming` from before its call until the receipt says
/// running), or it was recorded so before (`life.provider_start`). The
/// provider's audit log says who made the newest start since the stop
/// (Provider::last_start):
/// * a save of ours, ended after it started it and before its own stop was
///   recorded ([`save_cut_off`]): stopped again as this host's stop
///   ([`host_stop`], whose record takes the save's mark off; a stop that
///   fails leaves it for the next pass);
/// * the owner at its dashboard - a user, with no API key and no partner
///   application (agents hold the API key, never the owner's login): his
///   resume. His stop is cleared (`stopped_by`, `provider_stop`),
///   `life.resumed_by` says `owner (dashboard)` with its time, the receipt
///   says running, and an agent's runtime is started again
///   (agentlife::relaunch);
/// * anything else - a start with the API key (this host's own calls carry
///   it, and so would an agent's), a partner application's, none in the log:
///   not the owner's. Recorded running with `life.provider_start`, its agent
///   NOT started, root told once; later passes look at the log again, and a
///   stop clears it. A save's mark left on the receipt says nothing of such
///   a start, and goes.
/// * a start the log cannot place at all - the log cannot be read, or the
///   provider keeps none: recorded as above with `unknown`, and said to be
///   one cel cannot tell who started. It is not taken as the owner's either.
///
/// A refusal of the log (401 or 403, [`refused`]) is remembered on the
/// receipt (`life.audit_refused`) for the key it was made with, and the log
/// is not asked again while [`audit_refusal_stands`]. Any other failure is
/// asked again on the next pass.
async fn provider_start(
    p: &Any,
    r: &Receipt,
    pid: &str,
    now: u64,
    listed_at: u64,
    rep: &mut Report,
) -> Result<()> {
    let since = agentlife::stopped_since(r).saturating_sub(START_SLACK);
    let key = p.key_sha256();
    // A refusal remembered for this key stands: the log is not asked again.
    let (found, asked) = match &r.life.audit_refused {
        Some(m) if audit_refusal_stands(m, &key, now) => (Err(Error::new(m.error.clone())), false),
        _ => (p.last_start(pid, since).await, true),
    };
    let dashboard = match &found {
        Ok(Some(s)) if s.by_dashboard() => Some(s.clone()),
        _ => None,
    };
    let (why, unknown) = match &found {
        Ok(Some(s)) if s.by_dashboard() => (
            format!(
                "started by the owner at the {} dashboard ({}, {})",
                r.provider,
                s.user,
                util::rfc3339_of(s.at)
            ),
            false,
        ),
        Ok(Some(s)) if s.api_key => (
            format!(
                "{}'s audit log shows it started with the API key at {}: this host's key, which agents hold too, never the owner's dashboard",
                r.provider,
                util::rfc3339_of(s.at)
            ),
            false,
        ),
        Ok(Some(s)) => (
            format!(
                "{}'s audit log shows it started at {} by {} through a partner application, not the dashboard",
                r.provider,
                util::rfc3339_of(s.at),
                s.user
            ),
            false,
        ),
        Ok(None) if !p.keeps_audit_log() => (format!("{} keeps no audit log", r.provider), true),
        Ok(None) => (
            format!(
                "{}'s audit log shows no start of it since it stopped",
                r.provider
            ),
            false,
        ),
        Err(e) if refused(e) => (
            format!(
                "{}'s audit log could not be read: it refused the read for its plan or its kind of key ({e})",
                r.provider
            ),
            true,
        ),
        Err(e) => (
            format!("{}'s audit log could not be read ({e})", r.provider),
            true,
        ),
    };
    let mut owner = false;
    let mut fresh = false;
    let mut cut_off = false;
    let x = receipt::update(&r.id, |x| {
        // What this read answered is remembered only if it was asked: a refusal
        // for this key, or any other answer clearing an earlier one. A pass that
        // did not ask leaves the memory alone, so its own use does not renew it.
        if asked {
            x.life.audit_refused = match &found {
                Err(e) if refused(e) => Some(receipt::AuditRefused {
                    at: now,
                    key_sha256: key.clone(),
                    error: e.0.clone(),
                }),
                _ => None,
            };
        }
        // A resume of ours under way, or it changed meanwhile.
        if x.life.resuming.as_ref().is_some_and(agentlife::alive) {
            return Ok(());
        }
        if x.state != State::Stopped && x.life.provider_start.is_none() {
            return Ok(());
        }
        // A stop or resume recorded after the listing this start was seen in: the
        // listing may show the sandbox as it was before it (changed_after).
        if changed_after(x, listed_at) {
            return Ok(());
        }
        // A save of ours that ended after it started the sandbox and before its
        // own stop was recorded: cel's to stop again. The mark goes with the
        // stop host_stop records, so a stop that fails leaves it for the next pass.
        if save_cut_off(x, &found, now) {
            cut_off = true;
            return Ok(());
        }
        // Any other start is no save's: a mark left from one says nothing of it.
        x.life.save_start = 0;
        if let Some(s) = &dashboard {
            owner = true;
            x.state = State::Running;
            x.last_active_at = now;
            x.life.saved = None;
            x.life.kept_at = 0;
            agentlife::clear_owner_stop(x, "owner (dashboard)", s.at);
            let ms = agentlife::now_ms();
            x.life.resume = Some(receipt::Resume {
                by: "owner (dashboard)".into(),
                started_ms: ms,
                resumed_ms: ms,
                ready_ms: 0,
                wake_ts_before: x.wake.as_ref().map(|w| w.ts).unwrap_or(0),
            });
            x.note = Some(why.clone());
        } else if x.state == State::Stopped {
            fresh = true;
            x.state = State::Running;
            x.life.provider_start = Some(receipt::ProviderStart {
                by: r.provider.clone(),
                at: now.max(1),
                why: why.clone(),
                unknown,
            });
            x.note = Some(if unknown {
                format!(
                    "started at {}, and cel cannot tell by whom: its agent was not started",
                    r.provider
                )
            } else {
                format!(
                    "started at {} by someone not the owner as far as this host can tell: its agent was not started",
                    r.provider
                )
            });
        }
        Ok(())
    })?;
    if cut_off {
        let note = "stopped again: the save that started it ended before its own stop (by cel)";
        host_stop(p, &x, pid, note, None).await?;
        eprintln!(
            "cel sandbox: {}: a save of it ended after starting it and before its own stop: stopped again, by cel",
            x.id
        );
        rep.stopped.push(x.id.clone());
        return Ok(());
    }
    if owner {
        eprintln!("cel sandbox: {}: {why}: recorded as his resume", x.id);
        rep.owner_resumed.push(x.id.clone());
        if agentlife::is_agent(&x) {
            match agentlife::relaunch(p, pid).await {
                Ok(_) => eprintln!("cel sandbox: {}: its runtime started again", x.id),
                Err(e) => rep
                    .errors
                    .push(format!("{}: resumed by the owner, but {e}", x.id)),
            }
        }
        return Ok(());
    }
    if !fresh {
        return Ok(());
    }
    eprintln!(
        "cel sandbox: {}: started at {}, not taken as the owner's: {why}",
        x.id, x.provider
    );
    rep.provider_started.push(x.id.clone());
    let msg = format!(
        "{} (owner {}, workspace {}{})",
        agentlife::provider_start_text(&x),
        x.owner,
        x.workspace,
        x.agent
            .as_deref()
            .map(|a| format!(", agent {a}"))
            .unwrap_or_default()
    );
    if let Err(e) = agentlife::tell(
        "root",
        &x.workspace,
        &msg,
        &format!("sandbox-provider-started-{}-{now}", x.id),
    ) {
        eprintln!(
            "cel sandbox: {}: root was not told it was started: {e}",
            x.id
        );
    }
    Ok(())
}

/// For the relay and the model link, after a failure with a sandbox the
/// receipt says is running: is it stopped at its provider? If so it is
/// recorded ([`record_provider_stop`]) and true is returned, as it is when this
/// host is stopping it: the caller leaves it alone until it runs again.
pub async fn check_stopped(r: &Receipt) -> bool {
    let Some(pid) = r
        .provider_id
        .as_deref()
        .filter(|_| r.state == State::Running)
    else {
        return false;
    };
    let Ok(p) = Any::of(r) else {
        return false;
    };
    match p.status(pid).await {
        Ok(i) if i.state == "stopped" => {
            match record_provider_stop(&r.id, &r.provider, &i, util::now(), true) {
                Ok(_) => true,
                Err(e) => {
                    eprintln!("cel sandbox: {}: its stop could not be recorded: {e}", r.id);
                    false
                }
            }
        }
        _ => false,
    }
}

/// Asks for one sandbox to go and runs the reaper on it at once. Whatever the
/// pass could not do, the lifecycle unit's next pass does.
pub async fn destroy_now(id: &str) -> Result<Report> {
    receipt::update(id, |r| {
        if r.state.live() {
            r.state = State::DestroyRequested;
        }
        Ok(())
    })?;
    Ok(pass(&Opts {
        owner: None,
        only: Some(id.into()),
    })
    .await)
}

/// Who a charge made to sandbox `r` now is for, and the workspace it is made
/// in: the runner of the earliest run still holding the sandbox (a run's
/// charge is its own, since its command is what runs), else the sandbox's
/// owner. A charge between runs (idle time, a stop's tail) is the owner's.
pub fn payer(r: &Receipt) -> (String, String) {
    r.life
        .holds
        .iter()
        .filter(|h| !h.owner.is_empty() && agentlife::alive(h))
        .min_by_key(|h| h.since)
        .map(|h| (h.owner.clone(), h.workspace.clone()))
        .unwrap_or_else(|| (r.owner.clone(), r.workspace.clone()))
}

/// Asks the provider what a sandbox has cost so far and books the difference
/// in the spend ledger, to its `payer` (`payer`), with the running time it is
/// for (the difference over the provider's rate), then sends the owner the
/// spend notice that calls for, if any. Returns the provider's cumulative
/// figure.
pub async fn record_cost(p: &Any, r: &Receipt, pid: &str) -> Result<f64> {
    let c = p.cost(pid).await?;
    let now = receipt::load(&r.id).unwrap_or_else(|_| r.clone());
    let (owner, workspace) = payer(&now);
    let mut e = ledger::Entry::new(&r.id, &owner, &r.provider, "compute", 0.0);
    e.workspace = Some(workspace);
    if ledger::book_compute(e, c.usd, c.measured_usd, c.usd_per_sec, false)? > 0.0 {
        if let Err(e) = crate::spend::notify() {
            eprintln!("cel sandbox: the spend notice was not sent (next booking tries again): {e}");
        }
    }
    Ok(c.usd)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::receipt::tests::{fake_agent, with_fake};
    use crate::receipt::{ProviderStop, Saved, SessionNote, Wake};
    use std::path::{Path, PathBuf};
    use std::time::Duration;

    /// A stop's save, every commit kept: nothing lost if the sandbox went.
    pub(crate) fn saved_now() -> Saved {
        Saved {
            at: util::now(),
            complete: true,
            ..Saved::default()
        }
    }

    /// A host's stop of `r` made while the provider's stop of it is in flight
    /// (`CEL_SANDBOX_FAKE_STOP_SECS` keeps the stop so for a second): a
    /// reaper's record of the provider's stop lands 300 ms in, before the
    /// stop returns. Returns the stop's receipt and what the record said.
    pub(crate) fn stop_met_by_a_record(
        rt: &tokio::runtime::Runtime,
        p: &Any,
        r: &Receipt,
        pid: &str,
        note: &str,
        s: &Saved,
    ) -> (Receipt, Option<Receipt>) {
        rt.block_on(async {
            let stop = agentlife::stop_saved(p, r, pid, note, s);
            let record = async {
                tokio::time::sleep(Duration::from_millis(300)).await;
                let i = p.status(pid).await.unwrap();
                record_provider_stop(&r.id, &r.provider, &i, util::now(), false).unwrap()
            };
            let (stop, record) = tokio::join!(stop, record);
            (stop.unwrap(), record)
        })
    }

    /// A reaper pass over sandbox `id` alone.
    fn reap(rt: &tokio::runtime::Runtime, id: &str) {
        rt.block_on(pass(&Opts {
            owner: None,
            only: Some(id.into()),
        }));
    }

    /// A host checkout holding the ref a save of sandbox `id` makes for its
    /// branch `work`, under `d`.
    fn host_checkout(d: &Path, id: &str) -> PathBuf {
        let repo = d.join("host");
        std::fs::create_dir_all(&repo).unwrap();
        let git = |args: &[&str]| {
            let o = std::process::Command::new("git")
                .arg("-C")
                .arg(&repo)
                .args(args)
                .output()
                .unwrap();
            assert!(
                o.status.success(),
                "git {args:?}: {}",
                String::from_utf8_lossy(&o.stderr)
            );
        };
        git(&["init", "-q"]);
        git(&[
            "-c",
            "user.name=test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "init",
        ]);
        git(&[
            "update-ref",
            &format!("refs/cel-sandbox/{id}/heads/work"),
            "HEAD",
        ]);
        repo
    }

    /// The stop cel makes is cel's: its receipt says the host stopped it, when,
    /// and its save, and it is not the owner's stop.
    #[test]
    fn a_stop_cel_makes_is_recorded_as_cels_not_the_owners() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-s1", false);
            let note = "stopped while idle: its runtime idle at its prompt (by cel)";
            let s = saved_now();
            let x = rt
                .block_on(agentlife::stop_saved(&p, &r, &pid, note, &s))
                .unwrap();
            assert_eq!(x.state, State::Stopped, "{x:?}");
            assert_eq!(x.life.stopped_by, "host", "{x:?}");
            assert!(!agentlife::owner_stopped(&x), "{x:?}");
            assert!(x.life.provider_stop.is_none(), "{x:?}");
            assert!(x.life.stopped_at > 0, "{x:?}");
            assert_eq!(x.life.saved.as_ref(), Some(&s), "{x:?}");
            assert_eq!(x.note.as_deref(), Some(note), "{x:?}");
        });
    }

    /// The race: the provider's stop found while cel's stop is in flight is
    /// cel's. The record leaves the receipt alone, and the stop writes its own.
    #[test]
    fn a_provider_stop_found_while_cels_stop_is_in_flight_is_cels_not_the_owners() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-s2", false);
            std::env::set_var("CEL_SANDBOX_FAKE_STOP_SECS", "1");
            let note = "stopped by cel sandbox stop (by widget)";
            let s = saved_now();
            let (x, record) = stop_met_by_a_record(rt, &p, &r, &pid, note, &s);
            assert!(
                record.is_none(),
                "the provider's stop found while cel's was in flight was recorded as the owner's: {record:?}"
            );
            assert!(x.life.provider_stop.is_none(), "{x:?}");
            assert_eq!(x.life.stopped_by, "host", "{x:?}");
            assert!(!agentlife::owner_stopped(&x), "{x:?}");
            assert_eq!(x.life.saved.as_ref(), Some(&s), "{x:?}");
            assert_eq!(x.note.as_deref(), Some(note), "{x:?}");
        });
    }

    /// A stop the provider refuses is no stop of cel's: its mark is withdrawn,
    /// so a stop the provider makes on its own afterwards is recorded.
    #[test]
    fn a_host_stop_the_provider_refuses_leaves_no_mark_so_a_later_stop_is_recorded() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-s3", false);
            std::env::set_var("CEL_SANDBOX_FAKE_FAIL", "stop");
            let refused = rt.block_on(agentlife::stop_saved(
                &p,
                &r,
                &pid,
                "stopped by cel sandbox stop (by test)",
                &saved_now(),
            ));
            assert!(refused.is_err(), "a refused stop is an error");
            std::env::remove_var("CEL_SANDBOX_FAKE_FAIL");
            rt.block_on(p.stop(&pid)).unwrap();
            let i = rt.block_on(p.status(&pid)).unwrap();
            let x = record_provider_stop(&r.id, &r.provider, &i, util::now(), false)
                .unwrap()
                .expect("a stop the provider made on its own is recorded");
            assert_eq!(
                x.life.provider_stop.as_ref().map(|s| s.by.clone()),
                Some("fake".into()),
                "{x:?}"
            );
        });
    }

    /// A host that died mid-stop leaves its mark on the receipt: it holds the
    /// provider's stop back only for the window, and a stop found after it is
    /// the provider's.
    #[test]
    fn a_stop_mark_left_by_a_host_that_died_mid_stop_holds_the_record_only_for_its_window() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-s4", false);
            let mut v = serde_json::to_value(&r).unwrap();
            v["life"]["host_stop"] = serde_json::json!({
                "at": r.created_at,
                "why": "stopped by cel sandbox stop (by test)"
            });
            std::fs::write(receipt::path(&r.id), v.to_string()).unwrap();
            rt.block_on(p.stop(&pid)).unwrap();
            let i = rt.block_on(p.status(&pid)).unwrap();
            let young = record_provider_stop(&r.id, "fake", &i, r.created_at, false).unwrap();
            assert!(young.is_none(), "inside its window: {young:?}");
            let old =
                record_provider_stop(&r.id, "fake", &i, r.created_at + 100_000, false).unwrap();
            assert!(
                old.is_some_and(|x| x.life.provider_stop.is_some()),
                "long after its window: the provider's stop is recorded"
            );
        });
    }

    /// The race's record, as two overnight receipts were left by it: the
    /// host's own note written over it, the owner's mark, "nothing saved".
    /// A pass puts each right once, saying what is known: the refs its save
    /// fetched, when they are in the host checkout.
    #[test]
    fn a_record_the_race_wrote_over_is_repaired_once_as_the_hosts_stop() {
        let shapes = [
            (
                "sbx-s5",
                "stopped while idle: its runtime idle at its prompt, nothing through it for 13 minutes",
                false,
            ),
            ("sbx-s6", "stopped by cel sandbox stop", true),
        ];
        for (id, note, with_repo) in shapes {
            with_fake(|d, rt| {
                let (p, pid, r) = fake_agent(rt, id, false);
                rt.block_on(p.stop(&pid)).unwrap();
                let mut x = raced(&r, note);
                if with_repo {
                    x.life.host_repo = Some(host_checkout(d, id).display().to_string());
                }
                receipt::update(id, |y| {
                    *y = x.clone();
                    Ok(())
                })
                .unwrap();
                reap(rt, id);
                let fixed = receipt::load(id).unwrap();
                assert!(fixed.life.provider_stop.is_none(), "{fixed:?}");
                assert_eq!(fixed.life.stopped_by, "host", "{fixed:?}");
                assert!(!agentlife::owner_stopped(&fixed), "{fixed:?}");
                assert_eq!(fixed.note.as_deref(), Some(note), "{fixed:?}");
                let s = fixed.life.saved.as_ref().expect("its save is said");
                assert!(!s.complete, "{s:?}");
                let e = s.error.as_deref().unwrap_or_default();
                assert!(!e.contains("nothing was saved"), "{e}");
                let branch = format!("refs/cel-sandbox/{id}/heads/work");
                if with_repo {
                    assert_eq!(s.refs, vec![branch.clone()], "{s:?}");
                    assert!(e.contains(&branch), "{e}");
                } else {
                    assert!(s.refs.is_empty(), "{s:?}");
                }
                let once = serde_json::to_value(&fixed).unwrap();
                reap(rt, id);
                assert_eq!(
                    serde_json::to_value(receipt::load(id).unwrap()).unwrap(),
                    once,
                    "a second pass changes nothing"
                );
            });
        }
    }

    /// Each host note the pre-b150 host wrote over a race's record is put
    /// right, all in one pass, and the host is said to have stopped each.
    #[test]
    fn each_host_note_the_race_left_is_put_right_in_one_pass() {
        let notes = [
            "stopped by cel sandbox stop",
            "stopped by cel sandbox stop; its work is not all saved (branch work)",
            "stopped by stop --all",
            "stopped while idle",
            "stopped while idle: its runtime idle at its prompt, nothing through it for 13 minutes",
            "stopped at its cap: USD 2.00 of 2.00",
            "stopped at its maximum lifetime of 3 days; kept, never destroyed for it",
        ];
        with_fake(|_, rt| {
            let mut ids = Vec::new();
            for (n, note) in notes.iter().enumerate() {
                let id = format!("sbx-n{n}");
                let (p, pid, r) = fake_agent(rt, &id, false);
                rt.block_on(p.stop(&pid)).unwrap();
                let x = raced(&r, note);
                receipt::update(&id, |y| {
                    *y = x.clone();
                    Ok(())
                })
                .unwrap();
                ids.push(id);
            }
            rt.block_on(pass(&Opts {
                owner: None,
                only: None,
            }));
            for (id, note) in ids.iter().zip(notes) {
                let x = receipt::load(id).unwrap();
                assert!(x.life.provider_stop.is_none(), "{note}: {x:?}");
                assert_eq!(x.life.stopped_by, "host", "{note}: {x:?}");
            }
        });
    }

    /// An owner's stop at the dashboard that reaches its end of life stays his:
    /// the expiry keeps it, and no pass puts a host's note over it or makes it
    /// cel's, however many passes run.
    #[test]
    fn a_dashboard_stop_that_reaches_its_end_of_life_stays_the_owners_over_two_passes() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-d1", false);
            rt.block_on(p.stop(&pid)).unwrap();
            let i = rt.block_on(p.status(&pid)).unwrap();
            let stopped = record_provider_stop(&r.id, "fake", &i, util::now(), false)
                .unwrap()
                .expect("the dashboard's stop is recorded");
            receipt::update(&r.id, |x| {
                x.expires_at = 1;
                Ok(())
            })
            .unwrap();
            reap(rt, &r.id);
            reap(rt, &r.id);
            let x = receipt::load(&r.id).unwrap();
            assert!(agentlife::owner_stopped(&x), "{x:?}");
            assert!(x.life.provider_stop.is_some(), "{x:?}");
            assert_eq!(x.life.stopped_by, "owner", "{x:?}");
            assert_eq!(x.note, stopped.note, "{x:?}");
        });
    }

    /// A dashboard stop whose note another write rewrote is no race's: the
    /// note is not one the race left, so no pass puts it right.
    #[test]
    fn a_provider_stop_whose_note_another_write_rewrote_is_not_repaired() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-d2", false);
            rt.block_on(p.stop(&pid)).unwrap();
            let i = rt.block_on(p.status(&pid)).unwrap();
            record_provider_stop(&r.id, "fake", &i, util::now(), false).unwrap();
            receipt::update(&r.id, |x| {
                x.note = Some("stopped for a test (by widget)".into());
                Ok(())
            })
            .unwrap();
            reap(rt, &r.id);
            let x = receipt::load(&r.id).unwrap();
            assert!(agentlife::owner_stopped(&x), "{x:?}");
            assert!(x.life.provider_stop.is_some(), "{x:?}");
            assert_eq!(
                x.note.as_deref(),
                Some("stopped for a test (by widget)"),
                "{x:?}"
            );
        });
    }

    /// The note the pre-b150 expiry path wrote over every provider stop that
    /// reached its end of life: an owner's stop wears it too, so it is no
    /// race's, and the repair leaves it the owner's.
    #[test]
    fn an_owners_stop_the_old_expiry_kept_is_not_repaired() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-d3", false);
            rt.block_on(p.stop(&pid)).unwrap();
            let i = rt.block_on(p.status(&pid)).unwrap();
            record_provider_stop(&r.id, "fake", &i, util::now(), false).unwrap();
            let note = format!(
                "kept, stopped: its work is not all saved (stopped by fake itself: nothing was saved before it stopped) - cel sandbox save {id}, or cel sandbox destroy {id} --discard",
                id = r.id
            );
            receipt::update(&r.id, |x| {
                x.note = Some(note.clone());
                Ok(())
            })
            .unwrap();
            reap(rt, &r.id);
            let x = receipt::load(&r.id).unwrap();
            assert!(agentlife::owner_stopped(&x), "{x:?}");
            assert!(x.life.provider_stop.is_some(), "{x:?}");
            assert_eq!(x.note.as_deref(), Some(note.as_str()), "{x:?}");
        });
    }

    /// The repair runs once: after the first pass of this build, a receipt
    /// that wears the race's record again is the owner's, and is left alone.
    #[test]
    fn the_legacy_repair_runs_once_a_later_race_shape_is_left_alone() {
        with_fake(|_, rt| {
            let (_, _, plain) = fake_agent(rt, "sbx-o1", false);
            reap(rt, &plain.id);
            let (p, pid, r) = fake_agent(rt, "sbx-o2", false);
            rt.block_on(p.stop(&pid)).unwrap();
            let x = raced(&r, "stopped by cel sandbox stop");
            receipt::update(&r.id, |y| {
                *y = x.clone();
                Ok(())
            })
            .unwrap();
            reap(rt, &r.id);
            let after = receipt::load(&r.id).unwrap();
            assert!(after.life.provider_stop.is_some(), "{after:?}");
            assert_eq!(after.life.stopped_by, "owner", "{after:?}");
        });
    }

    /// A stop that did not answer in time may have stopped the sandbox: its
    /// mark holds until its window ends, so the pass that finds the provider's
    /// stop books none of it as the owner's.
    #[test]
    fn a_host_stop_that_does_not_answer_keeps_its_mark_until_its_window_ends() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-t1", false);
            std::env::set_var("CEL_SANDBOX_DEADLINE_SECS", "1");
            std::env::set_var("CEL_SANDBOX_FAKE_STOP_SECS", "3");
            std::env::set_var("CEL_SANDBOX_FAKE_FAIL", "status");
            let timed_out = rt.block_on(host_stop(
                &p,
                &r,
                &pid,
                "stopped by cel sandbox stop (by test)",
                None,
            ));
            assert!(timed_out.is_err(), "a stop that did not answer is an error");
            std::env::remove_var("CEL_SANDBOX_FAKE_FAIL");
            let held = receipt::load(&r.id).unwrap();
            assert!(held.life.host_stop.is_some(), "its mark is kept: {held:?}");
            let i = rt.block_on(p.status(&pid)).unwrap();
            let booked = record_provider_stop(&r.id, "fake", &i, util::now(), false).unwrap();
            assert!(
                booked.is_none(),
                "inside its window the provider's stop is cel's: {booked:?}"
            );
            let x = receipt::load(&r.id).unwrap();
            assert!(!agentlife::owner_stopped(&x), "{x:?}");
        });
    }

    /// The record the race wrote over `r`, as the pre-b150 host left it under
    /// `note`: the owner's mark, the provider's stop and its save at one time.
    fn raced(r: &Receipt, note: &str) -> Receipt {
        let mut x = r.clone();
        x.state = State::Stopped;
        x.note = Some(note.into());
        x.life.stopped_by = "owner".into();
        x.life.stopped_at = r.created_at;
        x.life.provider_stop = Some(ProviderStop {
            by: "fake".into(),
            at: r.created_at,
        });
        x.life.saved = Some(Saved {
            at: r.created_at,
            error: Some("stopped by fake itself: nothing was saved before it stopped".into()),
            ..Saved::default()
        });
        x
    }

    /// A lane at its prompt, idle past every idle time with its runtime
    /// heartbeating: the four conditions the idle stop reads.
    fn idle_at_prompt(id: &str) {
        let now = util::now();
        receipt::update(id, |x| {
            x.last_active_at = now - 1200;
            x.relayed_at = now - 30;
            x.wake = Some(Wake {
                state: "watching".into(),
                ts: now,
                seen_at: now - 30,
            });
            x.session = Some(SessionNote {
                agent_status: "idle".into(),
                agent_session: None,
                ts: now - 600,
                error: None,
                seen_at: now - 30,
            });
            Ok(())
        })
        .unwrap();
    }

    /// A standing Rex window is not use: a lane idle at its prompt whose only
    /// attach is its window is stopped by a reaper pass, as with no window at
    /// all. A person's own attach keeps the same lane running.
    #[test]
    fn an_idle_lane_whose_window_is_open_is_stopped_and_a_persons_attach_keeps_it() {
        with_fake(|_, rt| {
            fake_agent(rt, "sbx-window", false);
            idle_at_prompt("sbx-window");
            let _window = agentlife::hold("sbx-window", "window").unwrap();
            reap(rt, "sbx-window");
            assert_eq!(receipt::load("sbx-window").unwrap().state, State::Stopped);

            fake_agent(rt, "sbx-person", false);
            idle_at_prompt("sbx-person");
            let _attach = agentlife::hold("sbx-person", "attach").unwrap();
            reap(rt, "sbx-person");
            assert_eq!(receipt::load("sbx-person").unwrap().state, State::Running);
        });
    }

    /// A save's mark takes a start for the save's only while it is fresh and,
    /// where the audit log names the start, only one at or after the mark and
    /// not the owner's at the dashboard.
    #[test]
    fn a_saves_mark_takes_only_a_start_the_save_can_have_made() {
        let now = 1_800_000_000;
        let start = |at: u64, api_key: bool| -> Result<Option<Start>> {
            Ok(Some(Start {
                at,
                user: "owner@example.invalid".into(),
                api_key,
                partner: false,
                user_agent: String::new(),
            }))
        };
        let unknown: Result<Option<Start>> = Ok(None);
        let unread: Result<Option<Start>> = Err(crate::Error("closed to this key".into()));
        let mut x = crate::receipt::tests::sample("sbx-mark");
        x.state = State::Stopped;
        x.life.stopped_by = HOST_STOP.into();
        x.life.save_start = now - 120;

        // Fresh: an unknown start, or one with the key since the mark, is the save's.
        assert!(save_cut_off(&x, &unknown, now));
        assert!(save_cut_off(&x, &unread, now));
        assert!(save_cut_off(&x, &start(now - 110, true), now));
        // A start from before the mark was not the save's; the owner's at the
        // dashboard is his.
        assert!(!save_cut_off(
            &x,
            &start(now - 120 - START_SLACK - 1, true),
            now
        ));
        assert!(!save_cut_off(&x, &start(now - 110, false), now));

        // Stale: whatever the log says, the mark says nothing of the start.
        x.life.save_start = now - save_mark_max() - 1;
        assert!(!save_cut_off(&x, &unknown, now));
        assert!(!save_cut_off(&x, &unread, now));
        assert!(!save_cut_off(&x, &start(now - 10, true), now));

        // The owner's stop stays his.
        x.life.save_start = now - 120;
        x.life.stopped_by = "owner".into();
        assert!(!save_cut_off(&x, &unknown, now));
    }

    /// Waits until the clock has passed `t` (epoch milliseconds), so that what is
    /// written after this returns is after `t`: the ordering is the clock's, not
    /// a sleep's.
    fn past(t: u64) {
        while util::wall_ms() <= t {
            std::hint::spin_loop();
        }
    }

    /// The race (a1): a save of an idle-stopped sandbox starts it at its provider;
    /// a pass lists it running; the save's own stop is recorded; then the pass
    /// judges the sandbox. The stop is cel's: no provider start, no root
    /// escalation, and mail may still wake the sandbox.
    #[test]
    fn a_save_stop_recorded_after_a_pass_listed_the_sandbox_running_is_not_a_start() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-l1", false);
            rt.block_on(agentlife::stop_saved(
                &p,
                &r,
                &pid,
                "stopped while idle (by cel)",
                &saved_now(),
            ))
            .unwrap();
            let snapshot = receipt::load(&r.id).unwrap();
            let claim = rt.block_on(agentlife::claim_start(&r.id, "save")).unwrap();
            rt.block_on(p.resume(&pid)).unwrap();
            let listed_at = util::wall_ms();
            let listing = rt.block_on(p.list()).unwrap();
            assert_eq!(
                listing
                    .iter()
                    .find(|i| i.provider_id == pid)
                    .map(|i| i.state.as_str()),
                Some("running")
            );
            past(listed_at);
            rt.block_on(agentlife::stop_saved(
                &p,
                &r,
                &pid,
                "stopped again after its save (by cel)",
                &saved_now(),
            ))
            .unwrap();
            drop(claim);
            let mut rep = Report::default();
            rt.block_on(judge(
                &p,
                &snapshot,
                &listing,
                listed_at,
                util::now(),
                &mut rep,
            ))
            .unwrap();
            let x = receipt::load(&r.id).unwrap();
            assert_eq!(x.state, State::Stopped, "{x:?}");
            assert_eq!(x.life.stopped_by, HOST_STOP, "{x:?}");
            assert!(x.life.provider_start.is_none(), "{x:?}");
            assert!(x.life.provider_stop.is_none(), "{x:?}");
            assert!(rep.provider_started.is_empty(), "{rep:?}");
            assert_eq!(rep.listing_stale, vec![r.id.clone()], "{rep:?}");
            assert_eq!(rt.block_on(p.status(&pid)).unwrap().state, "stopped");
            assert!(
                agentlife::not_resumable(&x, util::now()).is_none(),
                "mail may wake it: {x:?}"
            );
        });
    }

    /// The mirror (a1): a pass reads the sandbox running and lists it stopped; a
    /// resume is recorded after that listing. The resume is no provider stop.
    #[test]
    fn a_resume_recorded_after_a_pass_listed_the_sandbox_stopped_is_not_a_provider_stop() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-l2", false);
            let snapshot = receipt::load(&r.id).unwrap();
            rt.block_on(agentlife::stop_saved(
                &p,
                &r,
                &pid,
                "stopped while idle (by cel)",
                &saved_now(),
            ))
            .unwrap();
            let listed_at = util::wall_ms();
            let listing = rt.block_on(p.list()).unwrap();
            past(listed_at);
            rt.block_on(agentlife::resume(&p, &r, &pid, "mail", false))
                .unwrap();
            let mut rep = Report::default();
            rt.block_on(judge(
                &p,
                &snapshot,
                &listing,
                listed_at,
                util::now(),
                &mut rep,
            ))
            .unwrap();
            let x = receipt::load(&r.id).unwrap();
            assert_eq!(x.state, State::Running, "{x:?}");
            assert!(x.life.provider_stop.is_none(), "{x:?}");
            assert!(!agentlife::owner_stopped(&x), "{x:?}");
            assert!(rep.provider_stopped.is_empty(), "{rep:?}");
            assert_eq!(rep.listing_stale, vec![r.id.clone()], "{rep:?}");
        });
    }

    /// A change stamped later than this host's clock (the clock stepped back after
    /// the write) is no reason to skip the receipt: a cap stop still applies to it,
    /// and the pass names it in `clock_ahead`.
    #[test]
    fn a_change_stamped_ahead_of_the_clock_is_still_judged_and_a_cap_stop_applies() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-f1", false);
            receipt::update(&r.id, |x| {
                x.caps.max_usd = 2.0;
                x.life.state_at = util::wall_ms() + 3_600_000;
                Ok(())
            })
            .unwrap();
            crate::ledger::append(&crate::ledger::Entry::new(
                &r.id, "alice", "fake", "compute", 2.0,
            ))
            .unwrap();
            let rep = rt.block_on(pass(&Opts {
                owner: None,
                only: None,
            }));
            let x = receipt::load(&r.id).unwrap();
            assert_eq!(x.state, State::Stopped, "{x:?}");
            assert_eq!(rep.stopped, vec![r.id.clone()], "{rep:?}");
            assert_eq!(rep.clock_ahead, vec![r.id.clone()], "{rep:?}");
            assert!(rep.listing_stale.is_empty(), "{rep:?}");
            assert_eq!(rt.block_on(p.status(&pid)).unwrap().state, "stopped");
        });
    }

    /// The same race inside the locked write: a provider stop judged on a listing
    /// older than a resume is not recorded.
    #[test]
    fn a_provider_stop_judged_on_a_listing_older_than_a_resume_is_not_recorded() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-l3", false);
            rt.block_on(agentlife::stop_saved(
                &p,
                &r,
                &pid,
                "stopped while idle (by cel)",
                &saved_now(),
            ))
            .unwrap();
            let listed_at = util::wall_ms();
            let listing = rt.block_on(p.list()).unwrap();
            past(listed_at);
            rt.block_on(agentlife::resume(&p, &r, &pid, "mail", false))
                .unwrap();
            let stopped = listing.iter().find(|i| i.provider_id == pid).unwrap();
            let got =
                record_stop(&r.id, "fake", stopped, util::now(), false, Some(listed_at)).unwrap();
            assert!(got.is_none(), "{got:?}");
            let x = receipt::load(&r.id).unwrap();
            assert_eq!(x.state, State::Running, "{x:?}");
            assert!(x.life.provider_stop.is_none(), "{x:?}");
        });
    }

    /// The same race inside the start's locked write: a start judged on a listing
    /// older than cel's stop of the sandbox is not recorded as anyone's.
    #[test]
    fn a_provider_start_judged_on_a_listing_older_than_cels_stop_is_not_recorded() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-l4", false);
            let snapshot = receipt::load(&r.id).unwrap();
            let listed_at = util::wall_ms();
            past(listed_at);
            rt.block_on(agentlife::stop_saved(
                &p,
                &r,
                &pid,
                "stopped while idle (by cel)",
                &saved_now(),
            ))
            .unwrap();
            let mut rep = Report::default();
            rt.block_on(provider_start(
                &p,
                &snapshot,
                &pid,
                util::now(),
                listed_at,
                &mut rep,
            ))
            .unwrap();
            let x = receipt::load(&r.id).unwrap();
            assert_eq!(x.state, State::Stopped, "{x:?}");
            assert!(x.life.provider_start.is_none(), "{x:?}");
            assert_eq!(x.life.stopped_by, HOST_STOP, "{x:?}");
            assert!(rep.provider_started.is_empty(), "{rep:?}");
        });
    }

    /// Makes receipt `id` stopped while its provider still runs the sandbox: the
    /// start a pass finds with no resume of cel's under way.
    fn stopped_by_its_receipt(id: &str) {
        receipt::update(id, |x| {
            x.state = State::Stopped;
            Ok(())
        })
        .unwrap();
    }

    /// The reads of sandbox `pid` the fake logged (`last_start`).
    fn audit_reads(d: &Path, pid: &str) -> usize {
        std::fs::read_to_string(d.join("fake").join("calls.log"))
            .unwrap_or_default()
            .lines()
            .filter(|l| *l == format!("last_start {pid}"))
            .count()
    }

    /// A start the audit log refused is one cel cannot place: the report says
    /// so and why, and never that it was not the owner's. It is still not
    /// taken as his, so its agent is not started (a1, a2).
    #[test]
    fn a_start_the_audit_log_refuses_is_said_to_be_one_cel_cannot_tell() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-au1", false);
            stopped_by_its_receipt(&r.id);
            std::env::set_var("CEL_SANDBOX_FAKE_AUDIT", "403");
            let snapshot = receipt::load(&r.id).unwrap();
            let listed_at = util::wall_ms();
            let mut rep = Report::default();
            rt.block_on(provider_start(
                &p,
                &snapshot,
                &pid,
                util::now(),
                listed_at,
                &mut rep,
            ))
            .unwrap();
            let x = receipt::load(&r.id).unwrap();
            let said = agentlife::provider_start_text(&x);
            let note = x.note.clone().unwrap_or_default();
            assert_eq!(x.state, State::Running, "{x:?}");
            assert!(
                x.life
                    .provider_start
                    .as_ref()
                    .is_some_and(|s| s.why.contains("could not be read")),
                "{x:?}"
            );
            assert!(said.contains("cannot tell who started it"), "{said}");
            assert!(said.contains("its agent was not started"), "{said}");
            for words in [&said, &note] {
                assert!(
                    !words.contains("not the owner")
                        && !words.contains("not by the owner")
                        && !words.contains("not by this host"),
                    "{words}"
                );
            }
            assert!(rep.owner_resumed.is_empty(), "{rep:?}");
            assert_eq!(rep.provider_started, vec![r.id.clone()], "{rep:?}");
        });
    }

    /// A refusal is asked once, not on every pass: three passes read the audit
    /// log once (a3). The count is the reads the fake logged.
    #[test]
    fn a_refused_audit_read_is_not_asked_again_on_every_pass() {
        with_fake(|d, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-au2", false);
            stopped_by_its_receipt(&r.id);
            std::env::set_var("CEL_SANDBOX_FAKE_AUDIT", "403");
            let mut rep = Report::default();
            for _ in 0..3 {
                let snapshot = receipt::load(&r.id).unwrap();
                let listed_at = util::wall_ms();
                rt.block_on(provider_start(
                    &p,
                    &snapshot,
                    &pid,
                    util::now(),
                    listed_at,
                    &mut rep,
                ))
                .unwrap();
            }
            assert_eq!(audit_reads(d, &pid), 1, "three passes");
        });
    }

    /// Sets when the refusal remembered on receipt `id` was made (unix seconds).
    fn set_refusal_at(id: &str, at: u64) {
        receipt::update(id, |x| {
            x.life.audit_refused.as_mut().unwrap().at = at;
            Ok(())
        })
        .unwrap();
    }

    /// One pass's judgement of sandbox `id` found started at its provider.
    fn start_pass(
        rt: &tokio::runtime::Runtime,
        p: &crate::provider::Any,
        id: &str,
        pid: &str,
        rep: &mut Report,
    ) {
        let snapshot = receipt::load(id).unwrap();
        let listed_at = util::wall_ms();
        rt.block_on(provider_start(
            p,
            &snapshot,
            pid,
            util::now(),
            listed_at,
            rep,
        ))
        .unwrap();
    }

    /// A refusal stands for its own key and for its life only: another key asks
    /// at once, and a refusal stamped after now (the clock stepped back) does not.
    #[test]
    fn a_refusal_stands_for_its_key_and_its_life_only() {
        let now = 1_800_000_000;
        let m = receipt::AuditRefused {
            at: now - 60,
            key_sha256: "k1".into(),
            error: String::new(),
        };
        assert!(audit_refusal_stands(&m, "k1", now));
        assert!(!audit_refusal_stands(&m, "k2", now));
        assert!(audit_refusal_stands(&m, "k1", now + AUDIT_REFUSAL_MAX - 61));
        assert!(!audit_refusal_stands(
            &m,
            "k1",
            now + AUDIT_REFUSAL_MAX - 60
        ));
        let ahead = receipt::AuditRefused {
            at: now + 5,
            ..m.clone()
        };
        assert!(!audit_refusal_stands(&ahead, "k1", now));
    }

    /// A refusal lasts its life and no longer: a remembered pass leaves its time
    /// alone (so its own use does not renew it), a pass after its life asks again,
    /// and a read that gets another answer clears it, so every later pass asks (a3).
    #[test]
    fn a_refusal_ends_with_its_life_and_a_failure_is_asked_on_each_pass() {
        with_fake(|d, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-au3", false);
            stopped_by_its_receipt(&r.id);
            let mut rep = Report::default();
            std::env::set_var("CEL_SANDBOX_FAKE_AUDIT", "403");
            start_pass(rt, &p, &r.id, &pid, &mut rep);
            assert_eq!(audit_reads(d, &pid), 1, "the first pass asks");
            let t0 = util::now() - 100;
            receipt::update(&r.id, |x| {
                x.life.audit_refused.as_mut().unwrap().at = t0;
                Ok(())
            })
            .unwrap();
            start_pass(rt, &p, &r.id, &pid, &mut rep);
            assert_eq!(audit_reads(d, &pid), 1, "a remembered refusal is not asked");
            let kept = receipt::load(&r.id).unwrap().life.audit_refused.unwrap();
            assert_eq!(kept.at, t0, "a remembered pass does not renew it");

            receipt::update(&r.id, |x| {
                x.life.audit_refused.as_mut().unwrap().at = util::now() - AUDIT_REFUSAL_MAX - 1;
                Ok(())
            })
            .unwrap();
            start_pass(rt, &p, &r.id, &pid, &mut rep);
            assert_eq!(audit_reads(d, &pid), 2, "its life is over: asked again");
            assert!(receipt::load(&r.id).unwrap().life.audit_refused.is_some());

            // Asked again (its life is over), the log now fails: that clears the
            // refusal, and every later pass asks.
            std::env::set_var("CEL_SANDBOX_FAKE_AUDIT", "503");
            set_refusal_at(&r.id, util::now() - AUDIT_REFUSAL_MAX - 1);
            start_pass(rt, &p, &r.id, &pid, &mut rep);
            assert_eq!(audit_reads(d, &pid), 3, "asked once its life is over");
            assert!(receipt::load(&r.id).unwrap().life.audit_refused.is_none());
            start_pass(rt, &p, &r.id, &pid, &mut rep);
            start_pass(rt, &p, &r.id, &pid, &mut rep);
            assert_eq!(audit_reads(d, &pid), 5, "a failure is asked on every pass");
        });
    }

    /// A provider that keeps no audit log cannot say who started a sandbox: the
    /// report says it cannot tell, and never that the log shows no start (a1).
    #[test]
    fn a_provider_that_keeps_no_audit_log_says_cel_cannot_tell() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-au4", false);
            stopped_by_its_receipt(&r.id);
            let mut rep = Report::default();
            start_pass(rt, &p, &r.id, &pid, &mut rep);
            let x = receipt::load(&r.id).unwrap();
            let said = agentlife::provider_start_text(&x);
            assert!(
                x.life.provider_start.as_ref().is_some_and(|s| s.unknown),
                "{x:?}"
            );
            assert!(
                said.contains("keeps no audit log") && said.contains("cannot tell who started it"),
                "{said}"
            );
            assert!(!said.contains("shows no start"), "{said}");
            assert_eq!(rep.provider_started, vec![r.id.clone()], "{rep:?}");
        });
    }

    /// The guard is for changes after the listing only: a provider stop listed
    /// after the receipt's last change is recorded as the owner's, as before.
    #[test]
    fn a_provider_stop_listed_after_the_receipts_last_change_is_recorded() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-l5", false);
            let snapshot = receipt::load(&r.id).unwrap();
            rt.block_on(p.stop(&pid)).unwrap();
            let listed_at = util::wall_ms();
            let listing = rt.block_on(p.list()).unwrap();
            let mut rep = Report::default();
            rt.block_on(judge(
                &p,
                &snapshot,
                &listing,
                listed_at,
                util::now(),
                &mut rep,
            ))
            .unwrap();
            let x = receipt::load(&r.id).unwrap();
            assert_eq!(x.state, State::Stopped, "{x:?}");
            assert!(agentlife::owner_stopped(&x), "{x:?}");
            assert_eq!(rep.provider_stopped, vec![r.id.clone()], "{rep:?}");
            assert!(rep.listing_stale.is_empty(), "{rep:?}");
        });
    }

    /// While a run holds a sandbox, what it costs is that run's: the earliest
    /// live run's owner and workspace. A hold no live process keeps, or one
    /// with no runner, is not a run; with none, the charge is the owner's.
    #[test]
    fn the_charges_of_a_held_sandbox_are_its_runners() {
        with_fake(|_, rt| {
            let (_, _, r) = fake_agent(rt, "sbx-pay1", false);
            assert_eq!(payer(&r), (r.owner.clone(), r.workspace.clone()));
            receipt::update(&r.id, |x| {
                x.life.holds.push(receipt::Hold {
                    kind: "offload".into(),
                    pid: 1,
                    start: 0,
                    since: 1,
                    owner: "carol".into(),
                    workspace: "ws-c".into(),
                });
                Ok(())
            })
            .unwrap();
            assert_eq!(
                payer(&receipt::load(&r.id).unwrap()),
                (r.owner.clone(), r.workspace.clone())
            );
            let bob = agentlife::run_hold(&r.id, "bob", "ws-b").unwrap();
            let held = receipt::load(&r.id).unwrap();
            assert_eq!(payer(&held), ("bob".into(), "ws-b".into()));
            drop(bob);
            assert_eq!(
                payer(&receipt::load(&r.id).unwrap()),
                (r.owner.clone(), r.workspace.clone())
            );
        });
    }

    /// A hold is released by its process and the time it was taken, so a
    /// receipt rewritten without its owner or workspace (an older build's) still
    /// loses it when its guard drops.
    #[test]
    fn a_hold_is_released_though_a_rewrite_lost_its_owner_and_workspace() {
        with_fake(|_, rt| {
            let (_, _, r) = fake_agent(rt, "sbx-hold1", false);
            let bob = agentlife::run_hold(&r.id, "bob", "ws-b").unwrap();
            receipt::update(&r.id, |x| {
                for h in &mut x.life.holds {
                    h.owner.clear();
                    h.workspace.clear();
                }
                Ok(())
            })
            .unwrap();
            drop(bob);
            assert!(
                !receipt::load(&r.id)
                    .unwrap()
                    .life
                    .holds
                    .iter()
                    .any(|h| h.kind == crate::offload::PURPOSE),
                "the run's hold stayed"
            );
        });
    }

    /// The owner stops an offload sandbox while its run is under way: the run's
    /// end does not stop it again, the provider's stop is judged as his, and the
    /// receipt says so.
    #[test]
    fn a_run_end_does_not_stop_a_sandbox_its_owner_stopped() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-own1", false);
            rt.block_on(p.stop(&pid)).unwrap();
            let got = rt
                .block_on(host_stop_if_running(
                    &p,
                    &receipt::load(&r.id).unwrap(),
                    &pid,
                    "stopped when its offload run ended (by cel box offload)",
                ))
                .unwrap();
            assert!(got.is_none(), "{got:?}");
            let x = receipt::load(&r.id).unwrap();
            assert!(agentlife::owner_stopped(&x), "{x:?}");
            assert_ne!(x.life.stopped_by, HOST_STOP, "{x:?}");
        });
    }

    /// A run's end judges only a sandbox the provider plainly shows stopped or
    /// running: one shown in error, or still stopping, is recorded as nothing -
    /// no stop of the owner's, no mark - and is stopped by nothing.
    #[test]
    fn a_run_end_records_nothing_for_a_sandbox_in_error_or_still_stopping() {
        with_fake(|home, rt| {
            for (id, word) in [("sbx-err2", "error"), ("sbx-stp2", "stopping")] {
                let (p, pid, r) = fake_agent(rt, id, false);
                let f = home.join("fake").join(&pid).join("meta.json");
                let mut m: serde_json::Value =
                    serde_json::from_str(&std::fs::read_to_string(&f).unwrap()).unwrap();
                m["state"] = word.into();
                std::fs::write(&f, m.to_string()).unwrap();
                let got = rt
                    .block_on(host_stop_if_running(
                        &p,
                        &receipt::load(&r.id).unwrap(),
                        &pid,
                        "stopped when its offload run ended (by cel box offload)",
                    ))
                    .unwrap();
                assert!(got.is_none(), "{word}: {got:?}");
                let x = receipt::load(&r.id).unwrap();
                assert_eq!(x.state, State::Running, "{word}: {x:?}");
                assert!(x.life.provider_stop.is_none(), "{word}: {x:?}");
                assert!(!agentlife::owner_stopped(&x), "{word}: {x:?}");
            }
        });
    }

    /// A provider's idle stop of an offload sandbox is this host's limit, not
    /// the owner's: it is recorded as cel's, nothing is told, and the owner's
    /// stop is not taken, so the next run may resume it.
    #[test]
    fn an_idle_stop_is_this_hosts_limit_not_the_owners() {
        with_fake(|_, rt| {
            let (p, pid, r) = fake_agent(rt, "sbx-idle1", false);
            rt.block_on(p.stop(&pid)).unwrap();
            let i = Info {
                idle_stop: true,
                started_at: None,
                ..rt.block_on(p.status(&pid)).unwrap()
            };
            let x = record_provider_stop(&r.id, "fake", &i, util::now(), true)
                .unwrap()
                .expect("the idle stop is recorded");
            assert_eq!(x.life.stopped_by, IDLE_STOP, "{x:?}");
            assert!(x.life.provider_stop.is_none(), "{x:?}");
            assert!(!agentlife::owner_stopped(&x), "{x:?}");
        });
    }
}
