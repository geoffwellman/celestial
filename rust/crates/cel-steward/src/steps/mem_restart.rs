//! `mem_restart`: a long-running agent whose memory has grown past the box's
//! limit is restarted IN PLACE, while it is idle (docs/background-services.md).
//!
//! THE SAME SESSION, NOT A FRESH ONE. What a long run accumulates is the
//! run's, not the conversation's. Measured on this box on 2026-12-07 (omp
//! 19.4.5): celestial's orchestrator at 5.0 GiB PSS after 21 hours on a 219 MB
//! transcript; the same omp resuming a copy of that transcript in a scratch
//! directory settled at 1.0 GiB, and a fresh one at 0.37 GiB. So the restart is
//! `cel agent start ... --restart`, which resumes the saved native session -
//! the in-place Rex restart (lib/run.sh `_run_restart_in_place`): the agent
//! comes back in its own Rex session and window, its conversation kept, and
//! nothing needs a handoff note.
//!
//! WHO. Rex agents whose receipt records a relaunch line naming a product -
//! product agents, solo lanes, leads (lib/run.sh `_run_rex_relaunch` writes
//! `--product` for every role but core; a line without one is skipped, as it
//! cannot be proven product-scoped). Never core, never a reviewer or team
//! member (they have no relaunch line), never an agent the owner stopped (it
//! is off the roster, or its retirement has begun), never a product this box's
//! owner switched off (`ws_orchestrator_mode`: `none`, or `manual` from
//! workspace.local.yaml). A committed or default `manual` IS restarted:
//! manual means not auto-started, not do-not-touch - a running manual agent
//! is exactly who this is for, and an in-place restart keeps it running.
//!
//! WHEN. Over `memory.restart_mb` (box config, default 2560 - 2.5 GiB) of PSS,
//! summed over the runtime and everything under it (RSS where smaps_rollup is
//! unreadable, as lib/memory.sh reads it); at most once per agent every
//! `memory.restart_every_hours` (default 12), recorded before the restart runs
//! so neither a leak nor a failing restart loops; and only when the agent is
//! idle, every one of:
//!   - its receipt says idle - the turn edges its hooks report, which the
//!     managed Rex upgrade and the inbox-hooks restart go by. NOT ENOUGH ALONE:
//!     an orchestrator whose turn ended with subagents running in the
//!     background reads idle, so the native session is read as well:
//!   - the last message of its transcript ends a turn (no tool call pending),
//!     and nothing in the transcript or beside it (omp and Claude Code keep a
//!     session's subagent transcripts in a directory next to it) was written
//!     in the last QUIET_SECS - background subagents and jobs report there;
//!   - nothing runs under the runtime that started after its first GRACE_SECS,
//!     other than its own helpers (`<runtime> __*`, Celestial's inbox watcher
//!     and hooks) - a background shell or build in flight;
//!   - its composer is provably empty (`rex capture`, read by the inbox-hooks
//!     rule): a draft the owner is typing is never lost.
//!
//! A runtime whose transcript is not a JSONL file this reads (OpenCode,
//! Codex, agy) is never idle here, and is said so on stdout. `cel agent start
//! --restart` refuses a working agent itself, at the moment it acts.
//!
//! THE HARD CEILING: AN AGENT THAT IS NEVER IDLE. On 2026-12-08 a product's
//! agent was never idle - subagents and land jobs kept writing to its
//! session - so this step waited at 5.3 GB and again at 6.8 GB, until the
//! kernel killed it at 9.3 GB and it stayed down for hours. Over
//! `memory.ceiling_mb` (box config, default twice the limit; a configured
//! ceiling not above the limit is refused, said once, and the default used)
//! a busy agent is ASKED, once per episode (steward state `mem-ceiling-<name>`,
//! from that tick until it was restarted or dropped back under the limit):
//! the agent to finish the step in hand, write a handoff to the file named
//! for it (`Agent::handoff`), start nothing new and end its turn; root, in
//! one message, who, its memory, the limit and the ceiling. NOTHING IS KILLED
//! and no turn is cut short: the agent is restarted, as above, only once it is
//! idle - then not held back by the window, since it stopped for this - and an
//! agent that ignores the mail keeps running, the kernel still the last
//! resort. Its restart is in place in its saved session, and the agent hears
//! of it once the new runtime has run SETTLE_SECS - before then it may still
//! be loading that session and read small - which says whether that session
//! gave the memory back: over the limit still, it is restarted once more,
//! FRESH (`--restart --fresh`, lib/rex.sh), and pointed at the handoff it
//! wrote since it was asked - with no such handoff it is left to the window.
//! A restart that is refused or fails keeps the ask: it is tried again the
//! next time the agent is idle once RETRY_SECS have passed since that attempt
//! (recorded in the episode), with no second ask and no second word to
//! root. A restart whose follow-up cannot be recorded is said so, the agent
//! told at once, and held to the window like any other.
//!
//! AN ASKED AGENT ALWAYS HEARS HOW IT ENDED. It stopped because it was asked
//! to, and starts again only when it is told. On 2026-12-24 an asked agent's
//! memory fell under the limit once its builders had stopped: the step forgot
//! the ask, said so on its own output alone, and the agent sat stopped for an
//! hour. So an episode that ends with no restart - back under the limit,
//! memory restarts turned off, its product switched off on this box - ends
//! with a message to the agent, then one to root, and is kept, and tried again
//! next tick, until each is sent. So does one whose fresh restart was refused,
//! and the word after a restart is held to the same. One that has read idle for WAIT_SECS and is
//! still not restarted is named to root, once, with what its restart waits on
//! (steward state `mem-idle-<name>`). Core is told (root's
//! mailbox is its own), never asked and never restarted; an agent its owner
//! stopped or switched off is left alone, as above.
//!
//! WHAT IS SAID. A restart is a routine `restart` notice for the owner (one
//! per agent, group `mem-restart`), and the agent is told. A restart that
//! failed goes to root: an escalation when the agent still runs untouched, a
//! blocker when it is down. `memory.restart: false` turns the step off.
//!
//! Through the bridge: the roster, the box config (`cel_config_get`), the
//! product's mode (`ws_orchestrator_mode`), a workspace's name (`ws_name`) and
//! the restart itself (lib/rex.sh `rex_memory_restart`).

use super::hooks::composer_empty_text;
use super::Step;
use crate::say::{err, ok, warn};
use crate::{End, Tick};
use cel_format::json::{self, Value};
use cel_format::time::epoch_secs;
use cel_proc::procfs::{clk_tck, euid, Proc};
use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::SystemTime;

const DEFAULT_MB: u64 = 2560;
const DEFAULT_HOURS: u64 = 12;
/// How long the transcript and its directory must have been still.
const QUIET_SECS: u64 = 900;
/// What starts under a runtime in its first two minutes is its own (MCP
/// servers, its watcher), not work in flight.
const GRACE_SECS: i64 = 120;
/// How much of a transcript's end is read for its last message.
const TAIL_BYTES: u64 = 4 << 20;
/// How long a runtime restarted in its saved session runs before its memory
/// is judged: until then it may still be loading that session.
const SETTLE_SECS: i64 = 300;
/// How long after a refused or failed restart of an asked agent it is tried
/// again: a refusal that persists is not retried every tick.
const RETRY_SECS: i64 = 900;
/// How long an asked agent may read idle without its restart before root is
/// told what the restart waits on.
const WAIT_SECS: i64 = 1800;

/// An agent's ceiling episode in the steward's state: `mem-ceiling-<name>`.
const EPISODE: &str = "mem-ceiling-";
/// Since when an asked agent has read idle, and whether root was told that its
/// restart still waits: `mem-idle-<name>`.
const IDLE: &str = "mem-idle-";
/// A configured ceiling the step refused, said once while it stands.
const CEILING_NOTE: &str = "memory-ceiling-config";

/// The box's numbers, read once per step.
struct Limits {
    limit_mb: u64,
    ceiling_mb: u64,
    hours: u64,
}

/// Where an agent stands with the hard ceiling (steward state
/// `mem-ceiling-<name>`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Episode {
    /// Asked at `at`, at `mb`, to hand off and stop; its last restart refused
    /// or failed at `tried`, if one was.
    Asked {
        at: i64,
        mb: u64,
        tried: Option<i64>,
    },
    /// Asked at `at` (at `mb`) and restarted in its saved session since: the
    /// first tick after its new runtime has run SETTLE_SECS says whether that
    /// gave the memory back.
    Resumed { at: i64, mb: u64 },
    /// Its wait is over, for `why` (it had grown to `mb`), and it is still to
    /// be told: nothing else is done with it until then.
    Owed { mb: u64, why: Why },
    /// Told so; root is still to hear it.
    Over { mb: u64, why: Why },
    /// Core: told, never asked.
    Told,
}

/// How an asked agent's wait ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Why {
    /// Back under the limit: not restarted.
    Under,
    /// `memory.restart: false`: not restarted.
    Off,
    /// Its product is switched off on this box: not restarted.
    Switched,
    /// Restarted in its saved session; its fresh restart was refused.
    Refused,
    /// Restarted fresh.
    Fresh,
}

impl Why {
    const ALL: [(Why, &'static str); 5] = [
        (Why::Under, "under"),
        (Why::Off, "off"),
        (Why::Switched, "switched"),
        (Why::Refused, "refused"),
        (Why::Fresh, "fresh"),
    ];
    fn word(self) -> &'static str {
        Why::ALL
            .iter()
            .find(|(w, _)| *w == self)
            .map_or("", |(_, s)| s)
    }
    fn of(word: &str) -> Option<Why> {
        Why::ALL.iter().find(|(_, s)| *s == word).map(|(w, _)| *w)
    }
}

impl Episode {
    fn read(t: &Tick, key: &str) -> Option<Episode> {
        let r = t.state.record(key);
        let n = |i: usize| r.get(i).and_then(|v| v.parse::<u64>().ok());
        match (r.first().map(String::as_str), n(1), n(2)) {
            (Some("asked"), Some(at), Some(mb)) => Some(Episode::Asked {
                at: at as i64,
                mb,
                tried: n(3).map(|v| v as i64),
            }),
            (Some("resumed"), Some(at), Some(mb)) => Some(Episode::Resumed { at: at as i64, mb }),
            (Some("over"), Some(mb), _) => Some(Episode::Over {
                mb,
                why: r.get(2).and_then(|w| Why::of(w))?,
            }),
            (Some("owed"), Some(mb), _) => Some(Episode::Owed {
                mb,
                why: r.get(2).and_then(|w| Why::of(w))?,
            }),
            (Some("told"), _, _) => Some(Episode::Told),
            _ => None,
        }
    }
}

pub(crate) fn run(t: &mut Tick) -> End {
    match sweep(t) {
        Ok(()) => End::Ok,
        Err(e) => e,
    }
}

/// The box config's `memory.<key>`, empty when unset.
fn config(t: &mut Tick, key: &str) -> Step<String> {
    Ok(t.ask_quiet(&["cel_config_get", "memory", key])?
        .out
        .trim()
        .to_string())
}

/// `memory.restart` as written: cel_config_get's `// ""` would read a
/// `false` as unset.
fn switched_off(t: &mut Tick) -> Step<bool> {
    let f = t.ask_quiet(&["cel_config_file"])?.out;
    if !std::path::Path::new(&f).is_file() {
        return Ok(false);
    }
    let v = t.ask_quiet(&["yq", "-r", ".memory.restart", &f])?.out;
    Ok(matches!(
        v.trim().to_ascii_lowercase().as_str(),
        "false" | "no" | "off" | "0"
    ))
}

/// A whole positive number, else the default.
fn positive(s: &str, default: u64) -> u64 {
    s.parse::<u64>().ok().filter(|n| *n > 0).unwrap_or(default)
}

/// Megabytes as lib/memory.sh `mem_human` says them: `370M`, `6.9G`, `24G`.
pub(crate) fn human(mb: u64) -> String {
    if mb < 1024 {
        return format!("{mb}M");
    }
    let g = mb as f64 / 1024.0;
    if g >= 10.0 {
        format!("{g:.0}G")
    } else {
        format!("{g:.1}G")
    }
}

/// The hard ceiling: `memory.ceiling_mb` when it is above the limit, else
/// twice the limit - a refused value said once while it stands.
fn ceiling(t: &mut Tick, limit_mb: u64) -> Step<u64> {
    let raw = config(t, "ceiling_mb")?;
    let twice = limit_mb.saturating_mul(2);
    match raw.parse::<u64>() {
        Ok(n) if n > limit_mb => {}
        _ if raw.is_empty() => {}
        _ => {
            if t.state.news(CEILING_NOTE, &raw) {
                warn(&format!(
                    "memory.ceiling_mb in the box config is {raw}, which is not a number of megabytes above memory.restart_mb ({limit_mb}): it is ignored, and the hard memory ceiling is twice the limit, {}",
                    human(twice)
                ));
            }
            return Ok(twice);
        }
    }
    if t.state.has(CEILING_NOTE) {
        t.state.forget(CEILING_NOTE);
    }
    Ok(raw.parse::<u64>().unwrap_or(twice))
}

fn sweep(t: &mut Tick) -> Step<()> {
    let off = switched_off(t)?;
    if off && !t.state.any(EPISODE) {
        return Ok(());
    }
    let Ok(roster) = json::parse(&t.agents) else {
        return Ok(());
    };
    let agents: Vec<Value> = match roster.get("result").and_then(|r| r.get("agents")) {
        Some(Value::Arr(a)) => a.clone(),
        _ => return Ok(()),
    };
    let candidates: Vec<Agent> = agents.iter().filter_map(Agent::of).collect();
    let core = agents.iter().find_map(Core::of);
    // An episode outlives no agent: one off the roster was stopped.
    if t.state.any(EPISODE) {
        let keep: Vec<String> = candidates
            .iter()
            .map(|a| a.name.as_str())
            .chain(core.iter().map(|c| c.name.as_str()))
            .map(|n| format!("{EPISODE}{n}"))
            .collect();
        t.state.forget_unseen(EPISODE, &keep);
    }
    if t.state.any(IDLE) {
        let keep: Vec<String> = candidates
            .iter()
            .map(|a| format!("{IDLE}{}", a.name))
            .collect();
        t.state.forget_unseen(IDLE, &keep);
    }
    if candidates.is_empty() && core.is_none() {
        return Ok(());
    }
    let limit_mb = positive(&config(t, "restart_mb")?, DEFAULT_MB);
    let l = Limits {
        limit_mb,
        ceiling_mb: ceiling(t, limit_mb)?,
        hours: positive(&config(t, "restart_every_hours")?, DEFAULT_HOURS),
    };
    let procs = Procs::read();
    // Turned off with an agent still waiting for its restart: it is told, and
    // nothing else is done.
    if off {
        for a in candidates {
            let key = format!("{EPISODE}{}", a.name);
            let Some(ep) = Episode::read(t, &key) else {
                continue;
            };
            let mb = procs.tree_kib(a.pid) / 1024;
            if retiring(&a.name, a.pid) {
                t.state.forget(&key);
            } else if mb > 0 {
                stand_down(t, &a, &key, ep, Why::Off, mb, &l)?;
            }
        }
        return Ok(());
    }
    if let Some(c) = &core {
        core_ceiling(t, c, &procs, &l)?;
    }
    for a in candidates {
        one(t, &a, &procs, &l)?;
    }
    Ok(())
}

/// One agent: restarted when it is over the limit and idle, asked to hand
/// off and stop when it is over the ceiling and busy.
fn one(t: &mut Tick, a: &Agent, procs: &Procs, l: &Limits) -> Step<()> {
    let mb = procs.tree_kib(a.pid) / 1024;
    let key = format!("{EPISODE}{}", a.name);
    let mut ep = Episode::read(t, &key);
    // Being stopped by its owner: there is nobody to tell, nor to restart.
    if ep.is_some() && retiring(&a.name, a.pid) {
        t.state.forget(&key);
        return Ok(());
    }
    let (size, limit) = (human(mb), human(l.limit_mb));
    // Its processes could not be read (it is ending, or just ended): no
    // reading of its memory, so an ask is not called over by one.
    if mb == 0 && ep.is_some() {
        return Ok(());
    }
    // Its wait is over, and it, or root, is still to be told.
    if let Some(e @ (Episode::Owed { why, .. } | Episode::Over { why, .. })) = ep {
        if !stand_down(t, a, &key, e, why, mb, l)? {
            return Ok(());
        }
        ep = None;
    }
    let ikey = format!("{IDLE}{}", a.name);
    if ep.is_none() || !matches!(a.status.as_str(), "idle" | "error") {
        if t.state.has(&ikey) {
            t.state.forget(&ikey);
        }
    } else if !t.state.has(&ikey) {
        let _ = t.state.set(&ikey, &[&epoch_secs().to_string()]);
    }
    if let Some(Episode::Resumed { .. }) = ep {
        if let Some(age) = procs.age(a.pid).filter(|s| *s < SETTLE_SECS) {
            ok(&format!(
                "{} was restarted in its saved session {age}s ago: its memory ({size}) is judged once it has run {SETTLE_SECS}s, as it may still be loading that session",
                a.name
            ));
            return Ok(());
        }
    }
    if mb <= l.limit_mb {
        if let Some(e) = ep {
            stand_down(t, a, &key, e, Why::Under, mb, l)?;
        }
        return Ok(());
    }
    // MANUAL = NOT AUTO-STARTED, NOT DO-NOT-TOUCH: only `none` and the
    // owner's local off switch (manual from workspace.local.yaml) keep a
    // running agent from its restart - and from being asked to stop.
    let m = t
        .ask_quiet(&["ws_orchestrator_mode", &a.wsdir, &a.product])?
        .out;
    let mut f = m.split('\n').next().unwrap_or("").split('\t');
    let (mode, src) = (f.next().unwrap_or(""), f.next().unwrap_or(""));
    if mode == "none" || src == "workspace.local.yaml" || retiring(&a.name, a.pid) {
        match ep {
            // stopped by its owner: there is nobody to tell
            Some(_) if retiring(&a.name, a.pid) => t.state.forget(&key),
            Some(e) => {
                stand_down(t, a, &key, e, Why::Switched, mb, l)?;
            }
            None => {}
        }
        return Ok(());
    }
    if let Some(Episode::Resumed { at, mb: was }) = ep {
        return after_resume(t, a, procs, l, &key, at, was, mb);
    }
    let (asked_at, tried) = match ep {
        Some(Episode::Asked { at, tried, .. }) => (Some(at), tried),
        _ => (None, None),
    };
    let asked = asked_at.is_some();
    let rkey = format!("mem-restart-{}", a.name);
    let now = epoch_secs();
    let last = t
        .state
        .value(&rkey)
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0);
    // An agent asked to stop for its restart is not held back by the window -
    // unless that restart has run since it was asked (and could not be
    // followed up): a refused or failed one gives its attempt back below.
    let held =
        !asked_at.is_some_and(|at| last < at) && last > 0 && now - last < (l.hours * 3600) as i64;
    let window = || {
        warn(&format!(
            "{} is at {size} of memory (limit {limit}) - it was restarted for memory {}h ago, and is not again within {}h",
            a.name,
            (now - last) / 3600,
            l.hours
        ))
    };
    let held_for = format!(
        "it was restarted for memory {}h ago, and is not again within {}h",
        (now - last) / 3600,
        l.hours
    );
    if held && mb <= l.ceiling_mb {
        window();
        if asked {
            waiting(t, a, &size, &limit, &held_for)?;
        }
        return Ok(());
    }
    if let Some(why) = busy(a, procs) {
        if ep.is_none() && mb > l.ceiling_mb {
            return ask(t, a, &key, mb, l);
        }
        warn(&format!(
            "{} is at {size} of memory (limit {limit}) - its restart waits until it is idle: {why}{}",
            a.name,
            if asked {
                "; it was asked to hand off and stop"
            } else {
                ""
            }
        ));
        if asked {
            waiting(t, a, &size, &limit, &why)?;
        }
        return Ok(());
    }
    if held {
        window();
        if asked {
            waiting(t, a, &size, &limit, &held_for)?;
        }
        return Ok(());
    }
    if let Some(ago) = tried.map(|t| now - t).filter(|s| *s < RETRY_SECS) {
        warn(&format!(
            "{} is at {size} of memory (limit {limit}) - its restart was refused or failed {ago}s ago, and is tried again once {}s have passed",
            a.name, RETRY_SECS
        ));
        waiting(
            t,
            a,
            &size,
            &limit,
            "its last restart was refused or failed",
        )?;
        return Ok(());
    }
    // Recorded before it runs: a restart that fails is not retried
    // within the window either - and one that cannot be recorded does
    // not run, or it could run again every tick.
    if t.state.set(&rkey, &[&now.to_string()]).is_err() {
        warn(&format!(
            "{} is at {size} of memory (limit {limit}) - not restarting it: the steward's state ({}) cannot be written, so the restart could not be counted",
            a.name,
            t.state.path().display()
        ));
        return Ok(());
    }
    let r = t.ask(&["rex_memory_restart", &a.name])?;
    let line = r.out.split('\n').next().unwrap_or("").to_string();
    let (outcome, detail) = line.split_once('\t').unwrap_or((line.as_str(), ""));
    if asked && outcome != "restarted" {
        if outcome == "gone" {
            t.state.forget(&key);
        } else {
            // the ask is kept, with this attempt's time, and the attempt does
            // not hold the next one back to the window: tried again the next
            // time it is idle, once RETRY_SECS have passed
            if let Some(Episode::Asked { at, mb: was, .. }) = ep {
                let _ = t.state.set(
                    &key,
                    &["asked", &at.to_string(), &was.to_string(), &now.to_string()],
                );
            }
            if last > 0 {
                let _ = t.state.set(&rkey, &[&last.to_string()]);
            } else {
                t.state.forget(&rkey);
            }
        }
    }
    if outcome == "gone" {
        // stopped since the roster was read: the owner's, not a failure
        ok(&format!(
            "{} was not restarted for memory: {detail}",
            a.name
        ));
        return Ok(());
    }
    let ws = ws_of(t, a)?;
    let Some(Episode::Asked { at, mb: was, .. }) = ep else {
        if outcome == "restarted" {
            restarted(t, a, &ws, &size, &limit, l.hours, detail);
        } else {
            failed(
                t,
                a,
                &ws,
                &size,
                &limit,
                outcome,
                detail,
                "in-place restart",
                &format!("The steward will not try again for {}h", l.hours),
                &a.restart_cmd,
            );
        }
        return Ok(());
    };
    if outcome != "restarted" {
        failed(
            t,
            a,
            &ws,
            &size,
            &limit,
            outcome,
            detail,
            "in-place restart",
            &format!("It was asked to stop for this restart, so the steward tries again the next time it finds it idle, once {} minutes have passed", RETRY_SECS / 60),
            &a.restart_cmd,
        );
        return Ok(());
    }
    let session = if detail.is_empty() {
        String::new()
    } else {
        format!(" ({detail})")
    };
    let happened = format!(
        "steward: {} had grown to {size} of memory (PSS), over this box's hard ceiling of {} (memory.ceiling_mb; its restart limit is {limit}, memory.restart_mb), while it stayed busy, so it was asked to write a handoff and stop at the end of its turn. It stopped, and was restarted in place, in its own Rex window and its saved session{session}. If that session alone is still over the limit, it is restarted once more, fresh, from its handoff ({}).",
        a.name,
        human(l.ceiling_mb),
        a.handoff
    );
    ok(&happened);
    notice(t, &ws, &a.name, &happened);
    t.state.forget(&ikey); // it waits for its follow-up from here
                           // The agent hears of it once its new runtime has settled, which says
                           // whether its session gave the memory back. A follow-up that cannot be
                           // recorded leaves the ask, which the window then holds (see `held`): the
                           // agent is told now, and not restarted again before the window passes.
    let resumed = [String::from("resumed"), at.to_string(), was.to_string()];
    let resumed: Vec<&str> = resumed.iter().map(String::as_str).collect();
    if t.state.set(&key, &resumed).is_err() {
        warn(&format!(
            "{} was restarted in place, but the steward's state ({}) cannot be written to follow it up: it is told now, and not judged again after its restart - it is restarted for memory again only after {}h, like any agent",
            a.name,
            t.state.path().display(),
            l.hours
        ));
        if !ws.is_empty() {
            t.inbox.send(&ws, &a.name, "status", "", &format!(
                "steward: you were restarted in place, in your own Rex window and your saved session, to free memory, as the steward told you it would: you had grown to {}, over this box's hard ceiling of {}. Read your handoff at {} if you wrote one, and carry on from where you stopped.",
                human(was), human(l.ceiling_mb), a.handoff
            ));
        }
    }
    Ok(())
}

/// Asks a busy agent over the ceiling, once, to hand off and stop, and tells
/// root. Nothing is said that cannot be recorded as said.
fn ask(t: &mut Tick, a: &Agent, key: &str, mb: u64, l: &Limits) -> Step<()> {
    let (size, limit, ceiling) = (human(mb), human(l.limit_mb), human(l.ceiling_mb));
    let ws = ws_of(t, a)?;
    if ws.is_empty() {
        warn(&format!(
            "{} is at {size} of memory, over the hard ceiling of {ceiling}, and busy - not asked to stop: its workspace has no name to mail it in",
            a.name
        ));
        return Ok(());
    }
    let now = epoch_secs().to_string();
    if t.state.set(key, &["asked", &now, &mb.to_string()]).is_err() {
        warn(&format!(
            "{} is at {size} of memory, over the hard ceiling of {ceiling}, and busy - not asked to stop: the steward's state ({}) cannot be written, so the ask could not be counted",
            a.name,
            t.state.path().display()
        ));
        return Ok(());
    }
    let to_agent = format!(
        "steward: you have grown to {size} of memory (PSS), over this box's hard ceiling of {ceiling} (memory.ceiling_mb). Over {limit} (memory.restart_mb) an agent is restarted to free memory once it is idle, but you have stayed busy, and a runtime that keeps growing is killed by the kernel. So, once: finish the step in hand; write a handoff to {} (make its folder if it is missing) saying what is open and what each item waits on, including any background job or subagent still running; start nothing new; then end your turn and stay stopped - do not exit your runtime. Background jobs that finish on their own may finish: the restart waits for them. Once you are idle the steward restarts you in place, in your own Rex window and your saved session, and tells you; if that session alone is still over {limit}, you are restarted fresh and pointed at your handoff.",
        a.handoff
    );
    if !t.inbox.send(&ws, &a.name, "status", key, &to_agent) {
        t.state.forget(key);
        warn(&format!(
            "{} is at {size} of memory, over the hard ceiling of {ceiling}, and busy - the ask to hand off and stop could not be mailed to it in {ws}; asked again next tick",
            a.name
        ));
        return Ok(());
    }
    let to_root = format!(
        "steward: {} has grown to {size} of memory (PSS), over this box's hard ceiling of {ceiling} (memory.ceiling_mb). Its restart limit is {limit} (memory.restart_mb), but it has stayed busy, so it could not be restarted while idle. It has been asked, once, to finish the step in hand, write a handoff to {} and stop at the end of its turn. Once it is idle the steward restarts it in place, in its saved session (fresh, from that handoff, if the session alone is still over the limit). Nothing is killed: if it keeps working it keeps running, and if it keeps growing the kernel may kill it when the box runs out of memory.",
        a.name, a.handoff
    );
    warn(&to_root);
    t.inbox.send(&ws, "root", "escalation", key, &to_root);
    Ok(())
}

/// The steward's word to an asked agent could not be mailed: its episode is
/// kept, so it is tried again next tick.
fn untold(a: &Agent, ws: &str) {
    warn(&format!(
        "{} was asked to hand off and stop, and how that ended could not be mailed to it in {ws}: it is told next tick",
        a.name
    ));
}

/// Whether the steward's state can be written: a word that could not be
/// recorded as said would be said, and wake the agent, on every tick.
fn recordable(t: &Tick, key: &str) -> bool {
    let rec = t.state.record(key);
    let rec: Vec<&str> = rec.iter().map(String::as_str).collect();
    if t.state.set(key, &rec).is_ok() {
        return true;
    }
    warn(&format!(
        "how the stop asked of {} ended is not told yet: the steward's state ({}) cannot be written, so it could not be recorded as told",
        key.trim_start_matches(EPISODE),
        t.state.path().display()
    ));
    false
}

/// An asked agent's wait is over: it is told how it ended, then root where
/// root has not heard, and only then is the episode over. True when it is.
fn stand_down(
    t: &mut Tick,
    a: &Agent,
    key: &str,
    ep: Episode,
    why: Why,
    mb: u64,
    l: &Limits,
) -> Step<bool> {
    // A word already owed, or half said, ends as it was recorded, whatever
    // else has changed since: an agent restarted fresh is not told that this
    // is the same session because memory restarts were then turned off.
    let why = match ep {
        Episode::Owed { why, .. } | Episode::Over { why, .. } => why,
        _ => why,
    };
    let (was, told, resumed) = match ep {
        Episode::Asked { mb, .. } | Episode::Owed { mb, .. } => (mb, false, false),
        Episode::Resumed { mb, .. } => (mb, false, true),
        Episode::Over { mb, .. } => (mb, true, false),
        Episode::Told => return Ok(true),
    };
    let ws = ws_of(t, a)?;
    if ws.is_empty() {
        warn(&format!(
            "{} was asked to hand off and stop, and its wait is over, but its workspace has no name to mail it in",
            a.name
        ));
        return Ok(false);
    }
    if !recordable(t, key) {
        return Ok(false);
    }
    let (size, limit, ceiling) = (human(mb), human(l.limit_mb), human(l.ceiling_mb));
    let grown = format!(
        "you had grown to {}, over this box's hard ceiling of {ceiling}",
        human(was)
    );
    let (reason, next) = match why {
        Why::Off => (
            format!("at {size} now, and memory restarts have been turned off on this box (memory.restart: false)"),
            "Carry on from where you stopped",
        ),
        Why::Switched => (
            format!("at {size} now, and product {} has been switched off on this box, so the steward leaves its agent as it is", a.product),
            "Do not wait for a restart",
        ),
        _ => (
            format!("at {size} now, under the restart limit of {limit} (memory.restart_mb)"),
            "Carry on from where you stopped, with less running at once: over the ceiling you are asked to stop again",
        ),
    };
    if !told {
        let msg = match why {
            Why::Fresh => format!(
                "steward: you were restarted fresh to free memory: {grown}, and your saved session alone was still over the limit of {limit} right after its restart. This is a new session - your earlier conversation is not in it. Read your handoff at {} first and carry on from it; anything it lists as running may have finished or died since, so check it before you rerun it.",
                a.handoff
            ),
            Why::Refused => format!(
                "steward: no further restart is coming. You were restarted in place, in your saved session, to free memory: {grown}. You were still over the limit of {limit}, and a fresh restart from your handoff was refused, so this is the same session. Carry on from where you stopped; your handoff is at {}.",
                a.handoff
            ),
            _ if resumed => format!(
                "steward: you were restarted in place, in your own Rex window and your saved session, to free memory, as the steward told you it would: {grown}, and are at {size} now. Read your handoff at {} if you wrote one, and carry on from where you stopped.",
                a.handoff
            ),
            _ => format!(
                "steward: no restart is coming. You were asked to hand off and stop because {grown}; you are {reason}. {next}. This is the same session, and your handoff is at {} if you wrote one. The steward is not waiting for you any more.",
                a.handoff
            ),
        };
        if !t.inbox.send(&ws, &a.name, "status", "", &msg) {
            untold(a, &ws);
            return Ok(false);
        }
        // the owner's notice, or a failed restart's mail, has told of these
        if resumed || matches!(why, Why::Fresh | Why::Refused) {
            t.state.forget(key);
            ok(&format!(
                "{} was restarted to free memory, is at {size} now (limit {limit}), and has been told how it ended",
                a.name
            ));
            return Ok(true);
        }
        let _ = t.state.set(key, &["over", &was.to_string(), why.word()]);
    }
    let over = format!(
        "steward: {} is not restarted after all. It was asked to hand off and stop at {} of memory; it is {reason}. It has been told{}",
        a.name,
        human(was),
        if why == Why::Switched { "." } else { " to carry on." }
    );
    if !t.inbox.send(&ws, "root", "status", key, &over) {
        warn(&format!(
            "{} was told that no restart is coming, but root could not be mailed in {ws}: tried again next tick",
            a.name
        ));
        return Ok(false);
    }
    ok(&over);
    t.state.forget(key);
    Ok(true)
}

/// An asked agent that is not restarted this tick, because of `why`: once it
/// has read idle for WAIT_SECS, root is told, once. It does no work meanwhile.
fn waiting(t: &mut Tick, a: &Agent, size: &str, limit: &str, why: &str) -> Step<()> {
    let ikey = format!("{IDLE}{}", a.name);
    let rec = t.state.record(&ikey);
    let Some(since) = rec.first().and_then(|v| v.parse::<i64>().ok()) else {
        return Ok(());
    };
    let idle = epoch_secs() - since;
    if rec.len() > 1 || idle < WAIT_SECS {
        return Ok(());
    }
    let ws = ws_of(t, a)?;
    if ws.is_empty() {
        return Ok(());
    }
    let msg = format!(
        "steward: {} was asked to hand off and stop for a memory restart, and has been idle for {} minutes without it. It is at {size} of memory (limit {limit}), and its restart still waits: {why}. It does no work while it waits. The steward restarts it as soon as it can; to end the wait by hand: {}, or tell it to carry on: cel inbox send {} --workspace {ws} \"carry on\"",
        a.name,
        idle / 60,
        a.restart_cmd,
        a.name
    );
    if t.inbox.send(&ws, "root", "escalation", &ikey, &msg) {
        warn(&msg);
        let _ = t.state.set(&ikey, &[&since.to_string(), "said"]);
    }
    Ok(())
}

/// An asked agent restarted in its saved session, once its new runtime has
/// settled: still over the limit, it is restarted fresh from the handoff it
/// wrote since it was asked - once it is idle.
#[allow(clippy::too_many_arguments)]
fn after_resume(
    t: &mut Tick,
    a: &Agent,
    procs: &Procs,
    l: &Limits,
    key: &str,
    at: i64,
    was: u64,
    mb: u64,
) -> Step<()> {
    let (size, limit, ceiling) = (human(mb), human(l.limit_mb), human(l.ceiling_mb));
    if let Some(why) = busy(a, procs) {
        warn(&format!(
            "{} is at {size} right after its restart in its saved session (limit {limit}) - its fresh restart from its handoff waits until it is idle: {why}",
            a.name
        ));
        waiting(t, a, &size, &limit, &why)?;
        return Ok(());
    }
    let since = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(at.max(0) as u64);
    let handed_off = std::fs::metadata(&a.handoff)
        .is_ok_and(|m| m.is_file() && m.len() > 0 && m.modified().is_ok_and(|w| w >= since));
    if !handed_off {
        if !recordable(t, key) {
            return Ok(());
        }
        warn(&format!(
            "{}'s saved session did not give the memory back ({size}, limit {limit}), and it wrote no handoff to {} since it was asked, so it is not restarted fresh: it is restarted for memory again only after {}h",
            a.name, a.handoff, l.hours
        ));
        let ws = ws_of(t, a)?;
        if !ws.is_empty()
            && !t.inbox.send(&ws, &a.name, "status", "", &format!(
                "steward: you were restarted in place, in your own Rex window and your saved session, to free memory: you had grown to {}, over this box's hard ceiling of {ceiling}. You are still at {size}, over the limit of {limit}, and there is no handoff from you at {} written since the steward asked, so you were not restarted again. Carry on from where you stopped.",
                human(was), a.handoff
            )) {
            untold(a, &ws);
            return Ok(());
        }
        t.state.forget(key);
        return Ok(());
    }
    let rkey = format!("mem-restart-{}", a.name);
    if t.state.set(&rkey, &[&epoch_secs().to_string()]).is_err() {
        warn(&format!(
            "{} is at {size} of memory (limit {limit}) - not restarting it fresh: the steward's state ({}) cannot be written, so the restart could not be counted",
            a.name,
            t.state.path().display()
        ));
        return Ok(());
    }
    let r = t.ask(&["rex_memory_restart", &a.name, "fresh"])?;
    let line = r.out.split('\n').next().unwrap_or("").to_string();
    let (outcome, detail) = line.split_once('\t').unwrap_or((line.as_str(), ""));
    if outcome == "gone" {
        t.state.forget(key);
        ok(&format!(
            "{} was not restarted fresh for memory: {detail}",
            a.name
        ));
        return Ok(());
    }
    let ws = ws_of(t, a)?;
    // How it ended is recorded before anything is said of it: a word that
    // cannot be mailed is tried again next tick, with no second restart.
    let owe = |t: &mut Tick, why: Why| -> Step<()> {
        let rec = ["owed", &was.to_string(), why.word()].map(str::to_string);
        let _ = t.state.set(key, &rec.each_ref().map(String::as_str));
        stand_down(t, a, key, Episode::Owed { mb: was, why }, why, mb, l)?;
        Ok(())
    };
    if outcome != "restarted" {
        let by_hand = format!("{} --fresh", a.restart_cmd);
        failed(
            t,
            a,
            &ws,
            &size,
            &limit,
            outcome,
            detail,
            "fresh restart from its handoff",
            &format!("The steward will not try again for {}h", l.hours),
            &by_hand,
        );
        if outcome == "refused" {
            // it still runs, stopped as it was asked to
            return owe(t, Why::Refused);
        }
        t.state.forget(key);
        return Ok(());
    }
    let happened = format!(
        "steward: {} was restarted again to free memory: its saved session alone was still at {size} right after its restart in place (limit {limit}; it had grown to {}, over the hard ceiling of {ceiling}), so it was restarted fresh, in its own Rex window, and pointed at the handoff it wrote ({}). Its earlier conversation is not in the new session.",
        a.name,
        human(was),
        a.handoff
    );
    ok(&happened);
    notice(t, &ws, &a.name, &happened);
    owe(t, Why::Fresh)
}

/// Core over the ceiling: root (core's own mailbox) is told once per episode,
/// in the box's first workspace. Core is never asked to stop or restarted.
fn core_ceiling(t: &mut Tick, c: &Core, procs: &Procs, l: &Limits) -> Step<()> {
    let mb = procs.tree_kib(c.pid) / 1024;
    let key = format!("{EPISODE}{}", c.name);
    let told = Episode::read(t, &key).is_some();
    if mb <= l.limit_mb {
        if told {
            t.state.forget(&key);
        }
        return Ok(());
    }
    if told || mb <= l.ceiling_mb || retiring(&c.name, c.pid) {
        return Ok(());
    }
    let ws = t.first_ws()?;
    if ws.is_empty() || t.state.set(&key, &["told"]).is_err() {
        return Ok(());
    }
    let msg = format!(
        "steward: core has grown to {} of memory (PSS), over this box's hard ceiling of {} (memory.ceiling_mb; the restart limit is {}, memory.restart_mb). The steward never restarts core and does not ask it to stop, so it keeps running; if it keeps growing, the kernel may kill it when the box runs out of memory. To give the memory back, restart it in its saved session when it suits: /cel-restart in its pane (it restarts once its turn ends), or cel agent start core --restart while it is idle.",
        human(mb),
        human(l.ceiling_mb),
        human(l.limit_mb)
    );
    warn(&msg);
    if !t.inbox.send(&ws, "root", "escalation", &key, &msg) {
        t.state.forget(&key);
    }
    Ok(())
}

/// The agent's workspace's name, empty when it has none.
fn ws_of(t: &mut Tick, a: &Agent) -> Step<String> {
    let ws = t.ask_quiet(&["ws_name", &a.wsdir])?.out;
    Ok(ws.split('\n').next().unwrap_or("").to_string())
}

/// The owner's routine `restart` notice (group `mem-restart`); root hears it
/// when it cannot be filed.
fn notice(t: &Tick, ws: &str, name: &str, happened: &str) {
    if ws.is_empty() {
        return;
    }
    let title = format!("{name} was restarted to free memory");
    let n = cel_inbox::notice::Notice {
        asker: "steward",
        kind: "restart",
        title: &title,
        happened,
        group_key: "mem-restart",
        cwd: &cel_inbox::pwd(),
    };
    if cel_inbox::notice::file(&t.inbox.dir, ws, &n).is_err() {
        t.inbox.send(ws, "root", "escalation", "", happened);
    }
}

fn restarted(t: &Tick, a: &Agent, ws: &str, size: &str, limit: &str, hours: u64, session: &str) {
    let happened = format!(
        "steward: {} had grown to {size} of memory (PSS), over the box limit of {limit} (memory.restart_mb). It was idle, so it was restarted in place, in its own Rex window and its saved session{}; nothing of it was running. It is restarted for memory at most every {hours}h; memory.restart: false in the box config turns this off.",
        a.name,
        if session.is_empty() { String::new() } else { format!(" ({session})") }
    );
    ok(&happened);
    if ws.is_empty() {
        return;
    }
    notice(t, ws, &a.name, &happened);
    t.inbox.send(
        ws,
        &a.name,
        "status",
        "",
        &format!(
            "steward: you were restarted in place to free memory - you had grown to {size}, over the box limit of {limit}. You were idle and nothing of yours was running; you were resumed in your saved session."
        ),
    );
}

/// A restart that failed: root's. `what` names the restart, `again` says
/// when the steward tries again, `by_hand` is the line that does it by hand.
#[allow(clippy::too_many_arguments)]
fn failed(
    t: &Tick,
    a: &Agent,
    ws: &str,
    size: &str,
    limit: &str,
    outcome: &str,
    detail: &str,
    what: &str,
    again: &str,
    by_hand: &str,
) {
    let (state, kind) = if outcome == "refused" {
        ("It was not stopped and still runs", "escalation")
    } else {
        ("Nothing of it is running now", "blocked")
    };
    let detail = if detail.is_empty() {
        "the restart said nothing"
    } else {
        detail
    };
    let msg = format!(
        "steward: {} had grown to {size} of memory, over the box limit of {limit}, and its {what} failed: {detail}. {state}. {again}; by hand: {by_hand}",
        a.name
    );
    err(&msg);
    if !ws.is_empty() {
        t.inbox
            .send(ws, "root", kind, &format!("mem-restart-{}", a.name), &msg);
    }
}

/// A roster row the step may restart.
#[derive(Debug)]
struct Agent {
    name: String,
    pid: u32,
    status: String,
    runtime: String,
    wsdir: String,
    product: String,
    session: String,
    rex_session: String,
    rex_block: String,
    restart_cmd: String,
    /// Where it writes its handoff when it is asked to stop at the ceiling:
    /// its own folder under the workspace's .cel/ - a lane's
    /// (`.cel/solo/<p>/lane-<l>/`), the lead's (`.cel/products/<p>/lead/`,
    /// the one folder its guard lets it write), the product agent's
    /// (`.cel/products/<p>/orchestrator/`, beside its talks).
    handoff: String,
}

impl Agent {
    /// A live Rex agent with a recorded relaunch line, not core.
    fn of(v: &Value) -> Option<Agent> {
        if v.get_str("backend") != Some("rex") || v.get_str("role") == Some("core") {
            return None;
        }
        let words: Vec<String> = match v.get("relaunch") {
            Some(Value::Arr(a)) if a.len() > 1 => a
                .iter()
                .map(|w| w.as_str().map(str::to_string))
                .collect::<Option<_>>()?,
            _ => return None,
        };
        // A line recorded before the P2 renames starts `run`.
        let words: Vec<String> = if words[0] == "run" {
            ["agent", "start"]
                .iter()
                .map(|s| s.to_string())
                .chain(words[1..].iter().cloned())
                .collect()
        } else {
            words
        };
        // Every relaunch line but core's names its product.
        let product = words
            .iter()
            .position(|w| w == "--product")
            .and_then(|i| words.get(i + 1).cloned())
            .filter(|p| !p.is_empty())?;
        let pid = match v.get("pid") {
            Some(Value::Num(n)) => n.parse().ok()?,
            _ => return None,
        };
        let s = |k: &str| v.get_str(k).unwrap_or("").to_string();
        let wsdir = s("workspace");
        let lane = words
            .iter()
            .position(|w| w == "--lane")
            .and_then(|i| words.get(i + 1))
            .filter(|l| !l.is_empty());
        let handoff = match lane {
            Some(l) => format!("{wsdir}/.cel/solo/{product}/lane-{l}/handoff.md"),
            None if words.get(2).map(String::as_str) == Some("lead") => {
                format!("{wsdir}/.cel/products/{product}/lead/handoff.md")
            }
            None => format!("{wsdir}/.cel/products/{product}/orchestrator/handoff.md"),
        };
        Some(Agent {
            name: s("name"),
            pid,
            status: s("agent_status"),
            runtime: s("agent"),
            wsdir,
            product,
            session: v
                .get("agent_session")
                .and_then(|x| x.get_str("value"))
                .unwrap_or("")
                .to_string(),
            rex_session: s("rex_session"),
            rex_block: s("rex_block"),
            restart_cmd: format!("cel {} --restart", words.join(" ")),
            handoff,
        })
        .filter(|a| !a.name.is_empty() && a.pid > 1)
    }
}

/// Core's roster row, when it is a live Rex launch.
struct Core {
    name: String,
    pid: u32,
}

impl Core {
    fn of(v: &Value) -> Option<Core> {
        if v.get_str("backend") != Some("rex") || v.get_str("role") != Some("core") {
            return None;
        }
        let pid = match v.get("pid") {
            Some(Value::Num(n)) => n.parse().ok()?,
            _ => return None,
        };
        let name = v.get_str("name").unwrap_or("").to_string();
        (!name.is_empty() && pid > 1).then_some(Core { name, pid })
    }
}

/// Its retirement has begun (lib/rex.sh writes
/// `retirements/<name>-<pid>-<start>-*.json` before it stops a launch): the
/// agent is being stopped, not restarted.
fn retiring(name: &str, pid: u32) -> bool {
    let prefix = format!("{name}-{pid}-");
    std::fs::read_dir(super::hooks::rex_state().join("retirements")).is_ok_and(|rd| {
        rd.filter_map(|e| e.ok())
            .any(|e| e.file_name().to_string_lossy().starts_with(&prefix))
    })
}

/// Why the agent is busy, None when it is not. A turn that ended on an error has ended.
fn busy(a: &Agent, procs: &Procs) -> Option<String> {
    if !matches!(a.status.as_str(), "idle" | "error") {
        return Some(format!(
            "it is {}",
            if a.status.is_empty() {
                "unknown"
            } else {
                &a.status
            }
        ));
    }
    let Some(path) = transcript(&a.runtime, &a.session) else {
        return Some(format!(
            "its {} transcript cannot be read to tell whether anything is still running",
            if a.runtime.is_empty() {
                "runtime's"
            } else {
                &a.runtime
            }
        ));
    };
    match turn_ended(&a.runtime, &path) {
        Some(true) => {}
        Some(false) => return Some("its transcript ends inside a turn".into()),
        None => return Some("its transcript's last message cannot be read".into()),
    }
    let quiet = still_for(&path);
    if quiet < QUIET_SECS {
        return Some(format!(
            "its session was written {}s ago (a background subagent or job reports there)",
            quiet
        ));
    }
    if let Some(p) = procs.late_child(a.pid) {
        return Some(format!("{p} runs under it"));
    }
    if !composer_empty(&a.rex_session, &a.rex_block) {
        return Some("its composer may hold a draft".into());
    }
    None
}

/// The runtime's native transcript, when it is a JSONL file this reads: omp
/// and pi record its path, Claude Code its id (under ~/.claude/projects).
fn transcript(runtime: &str, session: &str) -> Option<PathBuf> {
    match runtime {
        "omp" | "pi" if session.ends_with(".jsonl") => {
            Some(PathBuf::from(session)).filter(|p| p.is_file())
        }
        "claude" if !session.is_empty() && !session.contains('/') => {
            let projects = PathBuf::from(std::env::var_os("HOME")?).join(".claude/projects");
            std::fs::read_dir(projects)
                .ok()?
                .filter_map(|e| e.ok())
                .map(|e| e.path().join(format!("{session}.jsonl")))
                .find(|p| p.is_file())
        }
        _ => None,
    }
}

/// Whether the transcript's last message ends a turn; None when no message
/// is found in its last TAIL_BYTES.
fn turn_ended(runtime: &str, path: &Path) -> Option<bool> {
    let mut f = std::fs::File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    let from = len.saturating_sub(TAIL_BYTES);
    f.seek(SeekFrom::Start(from)).ok()?;
    let mut buf = Vec::new();
    f.read_to_end(&mut buf).ok()?;
    let text = String::from_utf8_lossy(&buf);
    let mut lines: Vec<&str> = text.split('\n').collect();
    if from > 0 && !lines.is_empty() {
        lines.remove(0); // a partial line
    }
    lines
        .iter()
        .rev()
        .filter(|l| !l.trim().is_empty())
        .filter_map(|l| json::parse(l).ok())
        .find_map(|v| ends_turn(runtime, &v))
}

/// For one transcript line: Some(ended) when it is a message, None when not.
pub(crate) fn ends_turn(runtime: &str, v: &Value) -> Option<bool> {
    let stopped = |s: Option<&str>, tool: &str| s.is_some_and(|s| !s.is_empty() && s != tool);
    if runtime == "claude" {
        return match v.get_str("type") {
            Some("assistant") => Some(stopped(
                v.get("message").and_then(|m| m.get_str("stop_reason")),
                "tool_use",
            )),
            Some("user") => Some(false),
            _ => None,
        };
    }
    if v.get_str("type") != Some("message") {
        return None;
    }
    let m = v.get("message")?;
    Some(m.get_str("role") == Some("assistant") && stopped(m.get_str("stopReason"), "toolUse"))
}

/// Seconds since anything in the transcript, or in the directory beside it
/// (four levels deep), was written.
fn still_for(path: &Path) -> u64 {
    fn newest(p: &Path, depth: u32, best: &mut SystemTime) {
        let Ok(rd) = std::fs::read_dir(p) else {
            return;
        };
        for e in rd.filter_map(|e| e.ok()) {
            let Ok(m) = e.metadata() else { continue };
            if let Ok(t) = m.modified() {
                *best = (*best).max(t);
            }
            if m.is_dir() && depth > 0 {
                newest(&e.path(), depth - 1, best);
            }
        }
    }
    let mut best = std::fs::metadata(path)
        .and_then(|m| m.modified())
        .unwrap_or(SystemTime::UNIX_EPOCH);
    newest(&path.with_extension(""), 4, &mut best);
    SystemTime::now()
        .duration_since(best)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// `rex capture` of the agent's terminal, read by the inbox-hooks rule.
fn composer_empty(session: &str, block: &str) -> bool {
    if session.is_empty() || block.is_empty() {
        return false;
    }
    let rex = std::env::var("CEL_REX_BIN")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "rex".into());
    let Ok(o) = Command::new(rex)
        .args(["--autostart=false", "capture", "-s", session, "-b", block])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    else {
        return false;
    };
    if !o.status.success() {
        return false;
    }
    let text = String::from_utf8_lossy(&o.stdout);
    let lines: Vec<&str> = text.trim_end_matches('\n').split('\n').collect();
    composer_empty_text(&lines[lines.len().saturating_sub(40)..].join("\n"))
}

/// This user's processes, once per step: parent, start tick and argv.
struct Procs {
    p: Proc,
    kids: HashMap<u32, Vec<u32>>,
    start: HashMap<u32, i64>,
    /// The box's uptime in whole seconds, when it can be read.
    up: Option<i64>,
}

impl Procs {
    /// Rooted where the memory sweep reads (`CEL_PROC`).
    fn read() -> Procs {
        let p = super::memory::mem_proc();
        let (mut kids, mut start) = (HashMap::new(), HashMap::new());
        for pid in p.pids_of(euid()).unwrap_or_default() {
            let Some(f) = p.stat_fields(pid) else {
                continue;
            };
            let (Some(pp), Some(st)) = (
                f.get(1).and_then(|s| s.parse::<u32>().ok()),
                f.get(19).and_then(|s| s.parse::<i64>().ok()),
            ) else {
                continue;
            };
            kids.entry(pp).or_insert_with(Vec::new).push(pid);
            start.insert(pid, st);
        }
        let up = p.uptime_word().and_then(|u| u.parse::<i64>().ok());
        Procs { p, kids, start, up }
    }

    /// Seconds since the process started; None when that cannot be read.
    fn age(&self, pid: u32) -> Option<i64> {
        Some(self.up? - self.start.get(&pid)? / clk_tck().unwrap_or(100))
    }

    /// A process and everything under it, in KiB.
    fn tree_kib(&self, pid: u32) -> u64 {
        let mut sum = 0;
        let mut todo = vec![pid];
        while let Some(p) = todo.pop() {
            sum += self.p.mem_kib(p).unwrap_or(0);
            todo.extend(self.kids.get(&p).into_iter().flatten());
        }
        sum
    }

    /// The first process under `pid` that started after its first
    /// GRACE_SECS and is not one of its helpers, as "process <pid> (<argv>)".
    /// A helper's subtree is its own; an early process is skipped itself, but
    /// what runs under it is still judged - an early shell may run a build.
    fn late_child(&self, pid: u32) -> Option<String> {
        let born = *self.start.get(&pid)?;
        let grace = GRACE_SECS * clk_tck().unwrap_or(100);
        let mut todo: Vec<u32> = self.kids.get(&pid).cloned().unwrap_or_default();
        while let Some(c) = todo.pop() {
            let argv = self.argv(c);
            if helper(&argv) {
                continue;
            }
            let early = self.start.get(&c).is_some_and(|s| s - born <= grace);
            if early || !self.p.alive(c) {
                todo.extend(self.kids.get(&c).into_iter().flatten());
                continue;
            }
            return Some(format!(
                "process {c} ({})",
                argv.join(" ").chars().take(80).collect::<String>()
            ));
        }
        None
    }

    fn argv(&self, pid: u32) -> Vec<String> {
        std::fs::read(self.p.root().join(pid.to_string()).join("cmdline"))
            .map(|b| {
                b.split(|c| *c == 0)
                    .filter(|w| !w.is_empty())
                    .map(|w| String::from_utf8_lossy(w).into_owned())
                    .collect()
            })
            .unwrap_or_default()
    }
}

/// A runtime's own helper (`<runtime> __worker...`), Celestial's inbox
/// watcher, or one of its hooks.
fn helper(argv: &[String]) -> bool {
    argv.get(1).is_some_and(|w| w.starts_with("__"))
        || argv.windows(2).any(|w| w[0] == "inbox" && w[1] == "watch")
        || argv.iter().any(|w| w.contains("/tools/hooks/"))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A turn that ended on an error has ended: its status alone does not make it busy.
    #[test]
    fn an_error_turn_is_not_busy_by_its_status_alone() {
        let agent = Agent::of(
            &json::parse(
                r#"{"backend":"rex","name":"alpha-x","role":"solo","pid":4242,"workspace":"/w","agent_status":"error","relaunch":["agent","start","solo","--product","alpha","--lane","ui","--workspace","w"]}"#,
            )
            .unwrap(),
        )
        .unwrap();
        let reason = busy(&agent, &Procs::read()).unwrap_or_default();
        assert!(!reason.starts_with("it is"), "{reason}");
    }

    #[test]
    fn human_says_megabytes_as_lib_memory_does() {
        assert_eq!(human(370), "370M");
        assert_eq!(human(2560), "2.5G");
        assert_eq!(human(5060), "4.9G");
        assert_eq!(human(24576), "24G");
    }

    /// The handoff an agent is asked for is in its own folder: one its guard
    /// lets it write (the lead writes nowhere else), never a repo checkout.
    #[test]
    fn the_handoff_is_asked_for_in_the_agents_own_folder() {
        let at = |line: &str| {
            Agent::of(
                &json::parse(&format!(
                    r#"{{"backend":"rex","name":"alpha-x","role":"solo","pid":4242,"workspace":"/w","relaunch":{line}}}"#
                ))
                .unwrap(),
            )
            .unwrap()
            .handoff
        };
        assert_eq!(
            at(r#"["agent","start","orchestrator","--product","alpha","--workspace","w"]"#),
            "/w/.cel/products/alpha/orchestrator/handoff.md"
        );
        assert_eq!(
            at(r#"["agent","start","solo","--product","alpha","--lane","ui","--workspace","w"]"#),
            "/w/.cel/solo/alpha/lane-ui/handoff.md"
        );
        assert_eq!(
            at(r#"["agent","start","lead","--product","alpha","--workspace","w"]"#),
            "/w/.cel/products/alpha/lead/handoff.md"
        );
        // a line recorded before the renames
        assert_eq!(
            at(r#"["run","lead","--product","alpha","--workspace","w"]"#),
            "/w/.cel/products/alpha/lead/handoff.md"
        );
    }

    #[test]
    fn a_turn_ends_only_on_an_assistant_stop_that_is_no_tool_call() {
        let p = |s: &str| json::parse(s).unwrap();
        let omp = |s| ends_turn("omp", &p(s));
        assert_eq!(
            omp(r#"{"type":"message","message":{"role":"assistant","stopReason":"stop"}}"#),
            Some(true)
        );
        assert_eq!(
            omp(r#"{"type":"message","message":{"role":"assistant","stopReason":"toolUse"}}"#),
            Some(false)
        );
        assert_eq!(
            omp(r#"{"type":"message","message":{"role":"toolResult"}}"#),
            Some(false)
        );
        assert_eq!(
            omp(r#"{"type":"message","message":{"role":"assistant"}}"#),
            Some(false)
        );
        assert_eq!(omp(r#"{"type":"model_usage"}"#), None);
        let cl = |s| ends_turn("claude", &p(s));
        assert_eq!(
            cl(r#"{"type":"assistant","message":{"stop_reason":"end_turn"}}"#),
            Some(true)
        );
        assert_eq!(
            cl(r#"{"type":"assistant","message":{"stop_reason":"tool_use"}}"#),
            Some(false)
        );
        assert_eq!(
            cl(r#"{"type":"assistant","message":{"stop_reason":null}}"#),
            Some(false)
        );
        assert_eq!(cl(r#"{"type":"user"}"#), Some(false));
        assert_eq!(cl(r#"{"type":"system","subtype":"turn_duration"}"#), None);
    }
}
