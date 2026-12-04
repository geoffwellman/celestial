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
//! * a running agent sandbox in use is said to be to its provider, whose
//!   own idle stop then does not stop it mid-work;
//! * a provider's own end of life for a sandbox (Daytona's TTL) is kept 10
//!   minutes past the receipt's, as that moves (an extension, `caps --ttl`,
//!   an older sandbox made without one);
//! * a running sandbox over its hard spend cap is stopped and alerted on;
//! * a running agent sandbox in use near its end of life has it extended,
//!   its token's too (agentlife::extend); one idle by every rule of
//!   agentlife (sandbox.idle_stop_min) is saved and stopped;
//! * any other running sandbox idle past `idle_secs` is stopped;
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
use crate::provider::{Any, Destroyed, Info, END_MARGIN};
use crate::receipt::{self, Receipt, State};
use crate::{alert, ledger, util, Result};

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
    /// Recorded stopped: their provider had stopped them on its own.
    pub provider_stopped: Vec<String>,
    pub errors: Vec<String>,
}

/// The providers a pass looks at: those named by a receipt, plus
/// `local-docker` when its socket exists, `daytona` when its key is
/// configured, and `fake` when it is configured.
fn providers(receipts: &[Receipt]) -> BTreeSet<String> {
    let mut s: BTreeSet<String> = receipts.iter().map(|r| r.provider.clone()).collect();
    if crate::docker::socket_path().exists() {
        s.insert("local-docker".into());
    }
    if crate::daytona::configured() {
        s.insert("daytona".into());
    }
    if std::env::var_os("CEL_SANDBOX_FAKE_DIR").is_some_and(|v| !v.is_empty()) {
        s.insert("fake".into());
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
    let receipts: Vec<Receipt> = all
        .into_iter()
        .filter(|r| mine(&r.owner))
        .filter(|r| opts.only.as_deref().is_none_or(|o| o == r.id))
        .collect();
    let now = util::now();

    for name in providers(&receipts) {
        let p = match Any::open(&name) {
            Ok(p) => p,
            Err(e) => {
                rep.errors.push(e.0);
                continue;
            }
        };
        let listing: Vec<Info> = match p.list().await {
            Ok(l) => l,
            Err(e) => {
                rep.errors
                    .push(format!("{e} - nothing on {name} was judged this pass"));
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
                .filter(|r| r.provider == name);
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

        for r in receipts
            .iter()
            .filter(|r| r.provider == name && r.state.live())
        {
            if let Err(e) = judge(&p, r, &listing, now, &mut rep).await {
                rep.errors.push(format!("{}: {e}", r.id));
            }
        }
    }
    rep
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

async fn judge(p: &Any, r: &Receipt, listing: &[Info], now: u64, rep: &mut Report) -> Result<()> {
    let found = listing.iter().find(|i| {
        r.provider_id.as_deref() == Some(i.provider_id.as_str())
            || i.cel_id.as_deref() == Some(r.id.as_str())
    });
    let agent = agentlife::is_agent(r);

    // An agent sandbox in use is never let run out mid-work, nor stopped by
    // its provider's own idle stop: the provider is told it is in use. That
    // idle stop stays the backstop if this host is gone.
    let extended;
    let r = if agent && r.state == State::Running && found.is_some_and(|i| i.state == "running") {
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
        if agent && agentlife::before_destroy(p, r, found, now).await? == Go::Kept {
            rep.kept.push(r.id.clone());
            return Ok(());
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

    if r.state == State::Running && i.state == "stopped" {
        if record_provider_stop(&r.id, &r.provider, now, true)?.is_some() {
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
            p.stop(&i.provider_id).await?;
            mark(
                &r.id,
                State::Stopped,
                Some(format!(
                    "stopped at its cap: USD {spent:.2} of {:.2}",
                    r.caps.max_usd
                )),
            )?;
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
    if agent {
        let secs = agentlife::idle_stop_secs();
        if !agentlife::judge_use(r, now, secs, agentlife::alive).idle {
            return Ok(());
        }
        // The save takes a while, and the agent may be wanted meanwhile: the
        // stop is decided again on the receipt as it is after the save.
        let saved = agentlife::save(p, r, &i.provider_id).await;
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
                "stopped while idle: its runtime idle at its prompt, nothing through it for {} minutes",
                now.saturating_sub(r.last_active_at) / 60
            ),
            &saved,
        )
        .await?;
        rep.stopped.push(r.id.clone());
        return Ok(());
    }
    if r.idle_secs > 0 && now.saturating_sub(r.last_active_at) >= r.idle_secs {
        p.stop(&i.provider_id).await?;
        mark(&r.id, State::Stopped, Some("stopped while idle".into()))?;
        rep.stopped.push(r.id.clone());
    }
    Ok(())
}

/// The provider stopped sandbox `id` on its own while its receipt said
/// running: the receipt says stopped, by whom and when (`life.provider_stop`).
/// That is the owner's stop (his dashboard, or a limit he set): the relay and
/// the model link leave it alone, and nothing resumes it - not mail, not an
/// attach, not the lifecycle - until the owner does, from his own shell
/// (agentlife::provider_stopped_text). Only the call that finds it so
/// records it - under the receipt's lock - and, when `tell`, tells root and
/// the sandbox's owner (when that is not the agent inside), once for this
/// stop. The receipt as recorded, or None when it did not say running.
pub fn record_provider_stop(
    id: &str,
    provider: &str,
    now: u64,
    tell: bool,
) -> Result<Option<Receipt>> {
    let at = now.max(1);
    let mut found = false;
    let x = receipt::update(id, |x| {
        if x.state != State::Running {
            return Ok(());
        }
        found = true;
        x.state = State::Stopped;
        x.note = Some(format!(
            "stopped by {provider} itself, not by this host, while its receipt said running: it stays stopped until the owner resumes it"
        ));
        x.life.provider_stop = Some(receipt::ProviderStop {
            by: provider.into(),
            at,
        });
        Ok(())
    })?;
    if !found {
        return Ok(None);
    }
    eprintln!("cel sandbox: {id}: {provider} had stopped it on its own: recorded stopped");
    if tell {
        let msg = format!(
            "sandbox {id} (owner {owner}, workspace {ws}{agent}) was stopped by {provider} itself, not by this host (its dashboard, or its own idle stop). It stays stopped until the owner resumes it - mail to its agent waits, and no attach or lifecycle resumes it: cel sandbox resume {id}, from his own shell.",
            owner = x.owner,
            ws = x.workspace,
            agent = x
                .agent
                .as_deref()
                .map(|a| format!(", agent {a}"))
                .unwrap_or_default(),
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

/// For the relay and the model link, after a failure with a sandbox the
/// receipt says is running: is it stopped at its provider? If so it is
/// recorded ([`record_provider_stop`]) and true is returned: the caller
/// leaves it alone until it runs again.
pub async fn check_stopped(r: &Receipt) -> bool {
    let Some(pid) = r
        .provider_id
        .as_deref()
        .filter(|_| r.state == State::Running)
    else {
        return false;
    };
    let Ok(p) = Any::open(&r.provider) else {
        return false;
    };
    match p.status(pid).await {
        Ok(i) if i.state == "stopped" => {
            match record_provider_stop(&r.id, &r.provider, util::now(), true) {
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

/// Asks the provider what a sandbox has cost so far and books the difference
/// in the spend ledger, then sends the owner the spend notice that calls for,
/// if any. Returns the provider's cumulative figure.
pub async fn record_cost(p: &Any, r: &Receipt, pid: &str) -> Result<f64> {
    let total = p.cost(pid).await?;
    let delta = total - ledger::compute_spent(&r.id)?;
    if delta > 0.0 {
        ledger::append(&ledger::Entry::new(
            &r.id,
            &r.owner,
            &r.provider,
            "compute",
            delta,
        ))?;
        if let Err(e) = crate::spend::notify() {
            eprintln!("cel sandbox: the spend notice was not sent (next booking tries again): {e}");
        }
    }
    Ok(total)
}
