//! THE DAILY LINE TO ROOT (docs/sandboxes.md "Spend"). Once a day, for the
//! day before (UTC), root gets one inbox message per workspace that had
//! sandbox time or spend that day: each such sandbox's running hours that
//! day, from its receipt's history of state changes (`life.history`), and
//! its USD that day and to the end of it, from the spend ledger, then the
//! workspace's total. A workspace with none gets nothing. It goes as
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

/// Seconds `r` ran within [from, to), from its history; one with no
/// history (made before it was kept) ran from its creation while it runs.
pub fn ran(r: &Receipt, from: u64, to: u64, now: u64) -> u64 {
    if r.life.history.is_empty() {
        return if r.state == State::Running {
            overlap(r.created_at, now, from, to)
        } else {
            0
        };
    }
    let mut total = 0;
    let mut since: Option<u64> = None;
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

struct Row {
    id: String,
    who: String,
    secs: u64,
    day_usd: f64,
    to_date: f64,
}

/// The line for the day before `now`, to every workspace not yet told it;
/// the workspaces told.
pub fn send(now: u64) -> Result<Vec<String>> {
    let day_end = now / DAY * DAY;
    let day = day_end.saturating_sub(DAY);
    let date = util::date_of(day);
    let spend = ledger::read_all()?;
    let mut by_ws: BTreeMap<String, Vec<Row>> = BTreeMap::new();
    for r in receipt::all().0 {
        let secs = ran(&r, day, day_end, now);
        let mine = spend.iter().filter(|e| e.sandbox == r.id);
        let day_usd: f64 = mine
            .clone()
            .filter(|e| (day..day_end).contains(&e.ts))
            .map(|e| e.usd)
            .sum();
        if secs == 0 && day_usd <= 0.0 {
            continue;
        }
        let to_date: f64 = mine.filter(|e| e.ts < day_end).map(|e| e.usd).sum();
        let who = match &r.agent {
            Some(a) => format!("agent {a}"),
            None => format!("{} of {}", r.purpose, r.owner),
        };
        by_ws.entry(r.workspace.clone()).or_default().push(Row {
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
    for (ws, rows) in by_ws {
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
        let msg = format!(
            "sandboxes on {date} (UTC), workspace {ws}: {}. In all: {:.1} h, USD {:.2} that day.",
            items.join("; "),
            hours(rows.iter().map(|x| x.secs).sum()),
            rows.iter().map(|x| x.day_usd).sum::<f64>()
        );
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
    }
}
