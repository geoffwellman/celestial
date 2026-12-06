//! `memory` (was lib/steward.sh `_steward_memory`, with `_steward_mem_trees`
//! and `_steward_mem_pressure_warn`, which only it used).
//!
//! MEMORY: THE STEWARD SAYS SOMETHING BEFORE THE BOX DOES. A runaway test
//! server or a forgotten session is otherwise invisible until the kernel picks
//! something to kill. Two warnings, and NO KILLING: the steward reports, the
//! orchestrator decides - the one number it has is an attribution by cwd, not
//! proof of who is at fault.
//!
//! The decision is [`verdict`]; everything else here is what is said about it.
//! Through the bridge, because the rules live in other bash: the box's numbers
//! and their wording (`mem_box`, `mem_human`), the /proc walk and its sums
//! (`mem_tree_snapshot`, `mem_tree_rss_mb`), the servers' own attribution
//! (`serve_list_json`, `serve_adopt_json`), the orphans (`orphans_list`,
//! `orphans_totals`), the box guard's pressure line and its sentence
//! (`boxguard_pressure`, `boxguard_top_trees`, `boxguard_warning_text`), and
//! the registry and products (`registry_names`, `registry_path`,
//! `ws_product_names`). What gc's last reviewer pass stopped is its file
//! ([`cel_gc::idle_stop_last`]).

use super::{done, orch_dir, read_fields, tsv_rows, Step};
use crate::say::{err, warn};
use crate::{End, Tick};
use cel_format::json::{self, Value};
use std::path::Path;

/// What the box's memory says this tick: the step's whole decision.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Verdict {
    /// meminfo could not be read: not a box in crisis, so nothing is said
    /// (and the pressure line is not looked at either).
    Unmeasured,
    /// Under 10% available: root hears it, in every workspace.
    Low,
    /// 15% or more: the item comes down.
    Recovered,
    /// In between: HYSTERESIS - whatever was said stands, so a box hovering
    /// on one threshold does not post and resolve the same item every tick.
    Holding,
}

/// THE DECISION, from `mem_box`'s total and available megabytes.
pub(crate) fn verdict(total_mb: i64, avail_mb: i64) -> Verdict {
    if total_mb <= 0 {
        return Verdict::Unmeasured;
    }
    match avail_mb * 100 / total_mb {
        p if p < 10 => Verdict::Low,
        p if p >= 15 => Verdict::Recovered,
        _ => Verdict::Holding,
    }
}

pub(crate) fn run(t: &mut Tick) -> End {
    done(run_(t))
}

fn run_(t: &mut Tick) -> Step<()> {
    let r = t.ask(&["mem_box"])?;
    let f = read_fields(&r.out, ' ', 3);
    let num = |s: &str| s.parse::<i64>().ok();
    // `[ "${total:-0}" -gt 0 ]`: a total that is not a number is no answer
    let (Some(total), avail) = (num(&f[0]), num(&f[1]).unwrap_or(0)) else {
        return Ok(());
    };
    let v = verdict(total, avail);
    if v == Verdict::Unmeasured {
        return Ok(());
    }
    if let Err(e) = t.b.run(&["mem_tree_snapshot"]) {
        return Err(crate::bridged(Err(e)));
    }
    match v {
        Verdict::Low => low(t, total, avail)?,
        Verdict::Recovered => {
            let msg = format!(
                "box memory is back to {} of {} available",
                human(t, avail)?,
                human(t, total)?
            );
            for ws in t.registry_names()? {
                t.inbox.clear(&ws, "mem-box", &msg, "root");
            }
        }
        Verdict::Holding | Verdict::Unmeasured => {}
    }
    pressure(t)?;
    if let Err(e) = t.b.run(&["mem_tree_snapshot_clear"]) {
        return Err(crate::bridged(Err(e)));
    }
    Ok(())
}

/// `mem_human <mb>`.
fn human(t: &mut Tick, mb: i64) -> Step<String> {
    Ok(t.ask(&["mem_human", &mb.to_string()])?.out)
}

/// `paste -sd', '`: the lines joined by its delimiter LIST, used in turn - a
/// comma, then a space, then a comma again.
fn paste_comma_space(lines: &[String]) -> String {
    let mut s = String::new();
    for (i, l) in lines.iter().enumerate() {
        if i > 0 {
            s.push(if i % 2 == 1 { ',' } else { ' ' });
        }
        s.push_str(l);
    }
    s
}

/// `$(fn 2>/dev/null || printf '[]')` read as JSON.
fn rows_of(t: &mut Tick, f: &str) -> Step<Vec<Value>> {
    let r = t.ask_quiet(&[f])?;
    let text = if r.ok() { r.out } else { "[]".to_string() };
    Ok(match json::parse(&text) {
        Ok(Value::Arr(a)) => a,
        _ => Vec::new(),
    })
}

/// `.memory_mb` as `sort_by(-.memory_mb)` reads it (a number, or 0).
fn mb_of(v: &Value) -> f64 {
    match v.get("memory_mb") {
        Some(Value::Num(n)) => n.parse().unwrap_or(0.0),
        _ => 0.0,
    }
}

/// `a // b // c`: the first of them that is neither missing, null nor false.
fn first_of<'a>(v: &'a Value, keys: &[&str]) -> Option<&'a Value> {
    keys.iter().filter_map(|k| v.get(k)).find(|x| x.truthy())
}

fn low(t: &mut Tick, total: i64, avail: i64) -> Step<()> {
    // Servers have their own cgroup attribution; listed beside the trees.
    let mut servers = rows_of(t, "serve_list_json")?;
    servers.extend(rows_of(t, "serve_adopt_json")?.into_iter().map(|mut v| {
        v.set("owner", Value::str("unledgered"));
        v
    }));
    servers.sort_by(|a, b| mb_of(b).total_cmp(&mb_of(a)));
    let top_servers: Vec<String> = servers
        .iter()
        .take(5)
        .map(|v| {
            let name = match first_of(v, &["name", "unit"]) {
                Some(x) => x.interp(),
                None => format!("pid:{}", v.get("pid").map_or("null".into(), Value::interp)),
            };
            format!(
                "{name} {}M[{}]",
                v.get("memory_mb").map_or("null".into(), Value::interp),
                first_of(v, &["owner"]).map_or("unledgered".into(), Value::interp)
            )
        })
        .collect();
    let server_top = paste_comma_space(&top_servers);
    let mut top = Vec::new();
    for (name, mb) in trees(t)?.into_iter().take(3) {
        top.push(format!("{name} {}", human(t, mb)?));
    }
    let top = top.join(", ");
    let msg = format!(
        "steward: box memory low: {} of {} available - the largest trees: {}. Top servers: {}. Collect or let something go; nothing here has been killed.",
        human(t, avail)?,
        human(t, total)?,
        if top.is_empty() { "none this sweep can see" } else { &top },
        if server_top.is_empty() { "none" } else { &server_top },
    );
    err(&msg);
    // One box, a mailbox per workspace: the key makes it one rolled-up item
    // in each rather than a fresh one every tick.
    for ws in t.registry_names()? {
        t.inbox.raise(&ws, "mem-box", "blocked", &msg);
    }
    Ok(())
}

/// Every tree the steward knows about, largest first: each product's
/// orchestrator directory, and the ORPHANS AS ONE TREE OF THEIR OWN - no pane
/// owns them, and they can be the true answer to "what holds the memory".
fn trees(t: &mut Tick) -> Step<Vec<(String, i64)>> {
    let mut rows: Vec<(String, i64)> = Vec::new();
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        if !Path::new(&wsdir).join("workspace.yaml").is_file() {
            continue;
        }
        for p in t.words_quiet(&["ws_product_names", &wsdir])? {
            let d = orch_dir(&wsdir, &p);
            if !Path::new(&d).is_dir() {
                continue;
            }
            let mb = t.ask(&["mem_tree_rss_mb", &d])?.out;
            if let Ok(mb) = mb.parse::<i64>() {
                if mb > 0 {
                    rows.push((format!("{p}-orch"), mb));
                }
            }
        }
    }
    let list = t.ask_quiet(&["orphans_list"])?.out;
    let tot = t.ask(&["cel_bridge_feed", &list, "orphans_totals"])?.out;
    let f = read_fields(&tot, ' ', 2);
    if let (Ok(n), Ok(mb)) = (f[0].parse::<i64>(), f[1].parse::<i64>()) {
        if n > 0 && mb > 0 {
            rows.push(("orphans".into(), mb));
        }
    }
    // sort -t$'\t' -k2,2nr: biggest first, ties by the whole line
    rows.sort_by(|a, b| {
        b.1.cmp(&a.1).then_with(|| {
            format!("{}\t{}", a.0, a.1)
                .as_bytes()
                .cmp(format!("{}\t{}", b.0, b.1).as_bytes())
        })
    });
    Ok(rows)
}

/// THE WARNING LINE. Below it the orchestrators - the ones who can stop what
/// they started - hear about it ONCE PER CONDITION: on entering pressure, and
/// not again until the box has recovered and fallen back in. Admission (lib/
/// boxguard.sh) refuses new launches lower down; this is the earlier word.
fn pressure(t: &mut Tick) -> Step<()> {
    let flag = t
        .state
        .path()
        .parent()
        .unwrap_or(Path::new(""))
        .join("mem-pressure.on");
    if !t.ok(&["boxguard_pressure"])? {
        let _ = std::fs::remove_file(&flag);
        return Ok(());
    }
    let home = std::env::var("HOME").unwrap_or_default();
    let base = format!("{home}/.herdr/worktrees/");
    let mut top = Vec::new();
    for r in tsv_rows(&t.ask_quiet(&["boxguard_top_trees", "5"])?.out, 2) {
        if r[1].is_empty() {
            continue;
        }
        let dir = r[1].strip_prefix(&base).unwrap_or(&r[1]).to_string();
        let mb = r[0].parse::<i64>().unwrap_or(0);
        top.push(format!("{dir} {}", human(t, mb)?));
    }
    let mut top = top.join(", ");
    let servers = rows_of(t, "serve_list_json")?;
    let st: Vec<String> = servers
        .iter()
        .take(5)
        .map(|v| {
            format!(
                "{} {}M",
                v.get("name").map_or("null".into(), Value::interp),
                v.get("memory_mb").map_or("null".into(), Value::interp)
            )
        })
        .collect();
    let server_top = paste_comma_space(&st);
    if !server_top.is_empty() {
        top.push_str(&format!("; top servers: {server_top}"));
    }
    // The finished reviewers gc's last sweep closed (`grep . <file>`) - all
    // of it is what was stopped.
    let acted: Vec<String> = std::fs::read(cel_gc::idle_stop_last())
        .map(|b| {
            String::from_utf8_lossy(&b)
                .split('\n')
                .filter(|l| !l.is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    let acted = if acted.is_empty() {
        String::new()
    } else {
        format!("gc closed finished reviewers: {}", acted.join(";"))
    };
    let text = t.ask(&["boxguard_warning_text", &acted])?.out;
    let msg = format!(
        "steward: {text} Biggest worktrees: {}.",
        if top.is_empty() {
            "none attributable"
        } else {
            &top
        }
    );
    warn(&msg);
    if flag.is_file() {
        return Ok(());
    }
    if let Some(d) = flag.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    let _ = std::fs::write(&flag, "");
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        for p in t.words_quiet(&["ws_product_names", &wsdir])? {
            t.inbox
                .send(&ws, &format!("{p}-orch"), "status", "mem-pressure", &msg);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_verdict_raises_under_ten_percent_and_clears_at_fifteen() {
        assert_eq!(verdict(0, 0), Verdict::Unmeasured);
        assert_eq!(verdict(24576, 1228), Verdict::Low);
        assert_eq!(verdict(24576, 2457), Verdict::Low); // 9.99%
        assert_eq!(verdict(24576, 2458), Verdict::Holding); // 10%
        assert_eq!(verdict(24576, 3686), Verdict::Holding); // 14.99%
        assert_eq!(verdict(24576, 3687), Verdict::Recovered); // 15%
    }

    #[test]
    fn paste_alternates_its_delimiters() {
        let l = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(paste_comma_space(&l(&["a", "b", "c", "d"])), "a,b c,d");
        assert_eq!(paste_comma_space(&l(&["a"])), "a");
        assert_eq!(paste_comma_space(&[]), "");
    }
}
