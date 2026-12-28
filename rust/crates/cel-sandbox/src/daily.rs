//! THE DAILY LINE TO ROOT (docs/sandboxes.md "Spend"). Once a day, for the
//! day before (UTC), root gets one inbox message per workspace that had
//! sandbox time or spend that day: each such sandbox's running hours that
//! day and its USD that day and to the end of it, both from the spend
//! ledger, then the workspace's total. The hours are the running time its
//! compute charges were metered for (their `secs`, ledger.rs): each charge
//! is for the seconds up to its booking, so one booked just after midnight
//! is split across the two days, its USD with it. A sandbox none of whose
//! charges carry their running time (a provider that does not meter it) has
//! its hours from its receipt's history of state changes (`life.history`).
//! Each line also lists the workspace's agent sandboxes whose last save
//! did not take all their work: id, agent, why, and the command that fixes
//! it. A workspace with neither gets nothing. It goes as
//! `--kind status`: routine, so it never raises a notice or counts toward
//! root's unread escalations. What was said is kept in `daily.json` under
//! a lock, written after each send, so each workspace is told once a day
//! however many passes run; a send that fails is tried again on the next
//! pass. Only the day before is looked at: a day after which no full pass
//! ran all the next day (the box down) is not reported later.

use std::collections::BTreeMap;
use std::fs;

use crate::receipt::{self, Receipt, State};
use crate::{agentlife, ledger, paths, util, Result};

const DAY: u64 = 86_400;

/// The part of [a, b) inside [from, to), in seconds.
fn overlap(a: u64, b: u64, from: u64, to: u64) -> u64 {
    b.min(to).saturating_sub(a.max(from))
}

/// Seconds `r` ran within [from, to), from its history. Before its first
/// recorded change (a receipt made before history was kept) it ran from its
/// creation if that change is a stop; with none recorded, while it runs.
pub fn ran(r: &Receipt, from: u64, to: u64, now: u64) -> u64 {
    let mut since = match r.life.history.first() {
        None => (r.state == State::Running).then_some(r.created_at),
        Some(e) => (e.state == "stopped").then_some(r.created_at),
    };
    let mut total = 0;
    for e in &r.life.history {
        if e.state == "running" {
            since.get_or_insert(e.at);
        } else if let Some(s) = since.take() {
            total += overlap(s, e.at, from, to);
        }
    }
    if let (Some(s), State::Running) = (since, r.state) {
        total += overlap(s, now, from, to);
    }
    total
}

/// A sandbox's rate, USD a second, from its compute charges that carry
/// their running time; None when none does.
fn rate_of(mine: &[&ledger::Entry]) -> Option<f64> {
    let (usd, secs) = mine
        .iter()
        .filter(|e| e.kind == "compute" && e.secs > 0)
        .fold((0.0, 0), |(u, s), e| (u + e.usd, s + e.secs));
    (secs > 0 && usd > 0.0).then(|| usd / secs as f64)
}

/// The part of one charge within [from, to): its running seconds and USD.
/// A compute charge is for the running time up to its booking: its `secs`,
/// or, booked before charges carried them, its USD at the sandbox's `rate`.
/// Any other charge counts whole on the day it was booked, with no time.
fn part(e: &ledger::Entry, rate: Option<f64>, from: u64, to: u64) -> (u64, f64) {
    let secs = match rate {
        Some(r) if e.kind == "compute" && e.secs == 0 => (e.usd / r).round() as u64,
        _ => e.secs,
    };
    if secs == 0 {
        let usd = if (from..to).contains(&e.ts) {
            e.usd
        } else {
            0.0
        };
        return (0, usd);
    }
    let s = overlap(e.ts.saturating_sub(secs), e.ts, from, to);
    (s, e.usd * s as f64 / secs as f64)
}

struct Row {
    id: String,
    who: String,
    secs: u64,
    day_usd: f64,
    to_date: f64,
}

/// An agent sandbox whose last save did not take all its work, as the line
/// says it: its id, agent, why, and the command that fixes it.
fn unsaved(r: &Receipt) -> Option<String> {
    let s = r.life.saved.as_ref().filter(|s| !s.complete)?;
    let agent = r
        .agent
        .as_deref()
        .filter(|_| agentlife::is_agent(r) && r.state.live())?;
    let n = s.unsaved.len();
    let why = match &s.error {
        Some(e) => format!("{n} unsaved, {e}"),
        None => format!("{n} unsaved"),
    };
    let id = &r.id;
    let no_host = r.life.host_repo.is_none()
        || s.error
            .as_deref()
            .is_some_and(|e| e.contains("not a git checkout"));
    let fix = if no_host {
        format!("cel sandbox set {id} --host-repo PATH, then cel sandbox save {id}")
    } else {
        format!("cel sandbox save {id}")
    };
    Some(format!("Not saved: {id} (agent {agent}), {why}: {fix}."))
}

/// The line for the day before `now`, to every workspace not yet told it;
/// the workspaces told. Each also lists its agent sandboxes not saved.
pub fn send(now: u64) -> Result<Vec<String>> {
    let day_end = now / DAY * DAY;
    let day = day_end.saturating_sub(DAY);
    let date = util::date_of(day);
    let spend = ledger::read_all()?;
    let mut by_ws: BTreeMap<String, (Vec<Row>, Vec<String>)> = BTreeMap::new();
    for r in receipt::all().0 {
        if let Some(u) = unsaved(&r) {
            by_ws.entry(r.workspace.clone()).or_default().1.push(u);
        }
        let mine: Vec<&ledger::Entry> = spend.iter().filter(|e| e.sandbox == r.id).collect();
        let rate = rate_of(&mine);
        let (mut secs, mut day_usd) = (0, 0.0);
        for e in &mine {
            let (s, u) = part(e, rate, day, day_end);
            secs += s;
            day_usd += u;
        }
        if rate.is_none() {
            secs = ran(&r, day, day_end, now);
        }
        if secs == 0 && day_usd <= 0.0 {
            continue;
        }
        let to_date: f64 = mine.iter().map(|e| part(e, rate, 0, day_end).1).sum();
        let who = match &r.agent {
            Some(a) => format!("agent {a}"),
            None => format!("{} of {}", r.purpose, r.owner),
        };
        by_ws.entry(r.workspace.clone()).or_default().0.push(Row {
            id: r.id,
            who,
            secs,
            day_usd,
            to_date,
        });
    }
    if by_ws.is_empty() {
        return Ok(Vec::new());
    }
    fs::create_dir_all(paths::root())?;
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(paths::root().join("daily.lock"))?;
    lock.lock()?;
    let file = paths::root().join("daily.json");
    let mut said: BTreeMap<String, String> = fs::read_to_string(&file)
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_default();
    let mut told = Vec::new();
    for (ws, (rows, unsaved)) in by_ws {
        if said.get(&ws).is_some_and(|d| d.as_str() >= date.as_str()) {
            continue;
        }
        let hours = |s: u64| s as f64 / 3600.0;
        let items: Vec<String> = rows
            .iter()
            .map(|x| {
                format!(
                    "{} ({}) {:.1} h, USD {:.2} that day, USD {:.2} to date",
                    x.id,
                    x.who,
                    hours(x.secs),
                    x.day_usd,
                    x.to_date
                )
            })
            .collect();
        let mut msg = if rows.is_empty() {
            format!("sandboxes on {date} (UTC), workspace {ws}: none ran.")
        } else {
            format!(
                "sandboxes on {date} (UTC), workspace {ws}: {}. In all: {:.1} h, USD {:.2} that day.",
                items.join("; "),
                hours(rows.iter().map(|x| x.secs).sum()),
                rows.iter().map(|x| x.day_usd).sum::<f64>()
            )
        };
        for u in &unsaved {
            msg.push(' ');
            msg.push_str(u);
        }
        let fp = format!("sandbox-daily-{ws}-{date}");
        match agentlife::tell_kind("root", &ws, &msg, &fp, "status") {
            Ok(()) => {
                said.insert(ws.clone(), date.clone());
                // Kept at once: a later failure never sends it twice.
                let tmp = file.with_extension(format!("json.{}.tmp", std::process::id()));
                fs::write(&tmp, serde_json::to_vec(&said)?)?;
                fs::rename(&tmp, &file)?;
                told.push(ws);
            }
            Err(e) => eprintln!("cel sandbox: the daily line for {ws} was not sent (the next pass tries again): {e}"),
        }
    }
    Ok(told)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::sample;
    use crate::receipt::Event;

    fn ev(at: u64, state: &str) -> Event {
        Event {
            at,
            state: state.into(),
        }
    }

    #[test]
    fn runs_are_clipped_to_the_day() {
        let mut r = sample("sbx-1-a");
        r.state = State::Stopped;
        r.life.history = vec![
            ev(50, "running"),
            ev(150, "stopped"),
            ev(180, "running"),
            ev(190, "running"),
            ev(250, "stopped"),
        ];
        assert_eq!(ran(&r, 100, 200, 1000), 50 + 20);
        r.state = State::Running;
        r.life.history.push(ev(260, "running"));
        assert_eq!(ran(&r, 100, 300, 280), 50 + 70 + 20);
        r.life.history.clear();
        r.created_at = 120;
        assert_eq!(ran(&r, 100, 200, 1000), 80);
        // Made before history was kept, running from its creation until
        // the first change recorded, a stop.
        r.state = State::Stopped;
        r.life.history = vec![ev(170, "stopped")];
        assert_eq!(ran(&r, 100, 200, 1000), 50);
        r.life.history = vec![ev(170, "running"), ev(180, "stopped")];
        assert_eq!(ran(&r, 100, 200, 1000), 10);
    }

    fn charge(ts: u64, kind: &str, usd: f64, secs: u64) -> ledger::Entry {
        ledger::Entry {
            ts,
            workspace: None,
            month: "2026-12".into(),
            sandbox: "sbx-1-a".into(),
            owner: "o".into(),
            provider: "daytona".into(),
            kind: kind.into(),
            usd,
            tokens: 0,
            requests: 0,
            secs,
            run: None,
            measured_usd: None,
        }
    }

    /// A run from 10:00 to 02:00 the next day, booked every 5 minutes at
    /// USD 0.36 an hour: 14 h and 2 h, each at its rate.
    #[test]
    fn metered_charges_are_split_at_midnight_with_their_usd() {
        let (rate, d) = (0.0001, 1_796_083_200);
        let mut rows: Vec<ledger::Entry> = (d + 36_000 + 300..=d + 93_600)
            .step_by(300)
            .map(|ts| charge(ts, "compute", 300.0 * rate, 300))
            .collect();
        rows.push(charge(d + 40_000, "model", 0.5, 0));
        let mine: Vec<&ledger::Entry> = rows.iter().collect();
        let day = |from: u64| {
            mine.iter().fold((0, 0.0), |(s, u), e| {
                let (a, b) = part(e, rate_of(&mine), from, from + DAY);
                (s + a, u + b)
            })
        };
        let (s1, u1) = day(d);
        let (s2, u2) = day(d + DAY);
        assert_eq!((s1, s2), (14 * 3600, 2 * 3600));
        assert!((u1 - 0.5 - s1 as f64 * rate).abs() < 1e-9);
        assert!((u2 - s2 as f64 * rate).abs() < 1e-9);
        // Charges booked before they carried their time count at the rate
        // of those that do; with none that does, they have no time.
        for e in rows.iter_mut().filter(|e| e.ts < d + 50_000) {
            e.secs = 0;
        }
        let mine: Vec<&ledger::Entry> = rows.iter().collect();
        assert!((rate_of(&mine).unwrap() - rate).abs() < 1e-12);
        let s: u64 = mine
            .iter()
            .map(|e| part(e, rate_of(&mine), d, d + DAY).0)
            .sum();
        assert_eq!(s, 14 * 3600);
        let legacy: Vec<&ledger::Entry> = mine.into_iter().filter(|e| e.ts < d + 50_000).collect();
        assert_eq!(rate_of(&legacy), None);
        assert_eq!(part(legacy[0], None, d, d + DAY), (0, 300.0 * rate));
    }
}
