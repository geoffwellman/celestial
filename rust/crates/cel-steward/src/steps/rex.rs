//! `rex_generation`, `rex_upgrade` and `rex_agents_down` (were lib/steward.sh
//! `_steward_rex_generation`, `_steward_rex_owed`, `_steward_rex_upgrade`,
//! `_steward_rex_blocked`, `_steward_rex_installed`, `_steward_rex_agents_down`
//! and the summary they share, `_steward_rex_ws`, `_steward_rex_summary` and
//! `_steward_rex_report`).
//!
//! lib/rex.sh decides and acts (`rex_generation_tick`, `rex_upgrade_round`,
//! `rex_resume_owed`); these say what happened, once: ONE summary per
//! restart or upgrade, and a note to each resumed agent, whose background
//! shells, subagents and servers ended with the old server. The Rex server is
//! box-wide, so the summary goes to the first workspace it touched (core
//! reads them all). A plain restart or upgrade - a server answering - that
//! brought every agent back asks nobody anything: it is a ROUTINE NOTICE
//! for the owner (`restart`, filed in-process as the steward), never root
//! mail. A server that had died with none running, or a box that rebooted,
//! is root's to hear whoever came back (an escalation); one that left an
//! agent down, or the server needing a person, is a blocker for root - never
//! `status`: status there is telemetry nobody reads.
//!
//! Through the bridge, because the rules live in other bash: what the round,
//! the safety net and the owed resumes did (lib/rex.sh), a workspace's name
//! (`ws_name`), the registry, apt's versions (`_rex_policy_versions`) and the
//! suite's clock (`_rex_now`).

use super::{tab_cells, Step};
use crate::say::{err, ok, warn};
use crate::{End, Tick};
use cel_format::time::epoch_secs;

pub(crate) fn generation(t: &mut Tick) -> End {
    end(generation_(t))
}
/// The owner is told once of each product session the sweep closed
/// (lib/rex.sh rex_sweep_notice_tick): a routine `session` notice a workspace.
pub(crate) fn sweep_notices(t: &mut Tick) -> End {
    end(sweep_notices_(t))
}
pub(crate) fn upgrade(t: &mut Tick) -> End {
    end(upgrade_(t))
}
pub(crate) fn agents_down(t: &mut Tick) -> End {
    end(agents_down_(t))
}

fn end(r: Step<()>) -> End {
    match r {
        Ok(()) => End::Ok,
        Err(e) => e,
    }
}

/// One row of Rex's per-agent and box rows, `status name workspace detail`.
/// A row for the whole box has an empty workspace cell (`server\tshells\t\t...`),
/// and that cell stays empty.
fn row4(l: &str) -> Vec<String> {
    tab_cells(l, 4)
}

/// One row of `rex_resume_owed`: `name workspace since last attempts reason
/// command`. An agent with no workspace keeps the cells after it in place.
fn owed_cells(l: &str) -> Vec<String> {
    tab_cells(l, 7)
}

/// The installed version `_rex_policy_versions` writes first (`inst cand ok`):
/// empty when apt named none, which is not a version to compare.
fn installed_version(out: &str) -> String {
    tab_cells(head_rest(out).0, 3).swap_remove(0)
}

/// The lines `<<<"$rows"` feeds a loop: an empty string is one empty line.
fn lines(rows: &str) -> std::str::Split<'_, char> {
    rows.split('\n')
}

/// awk -F '\t' `$1` of a line: every tab separates.
fn first(l: &str) -> &str {
    l.split('\t').next().unwrap_or("")
}

/// `sed -n 1p <<<"$out"` and `$(sed 1d <<<"$out")`.
fn head_rest(out: &str) -> (&str, &str) {
    out.split_once('\n').unwrap_or((out, ""))
}

/// `date -d "@<epoch>" '+%d %b %H:%M' 2>/dev/null`: empty when date fails.
pub(crate) fn when(epoch: &str) -> String {
    std::process::Command::new("date")
        .args(["-d", &format!("@{epoch}"), "+%d %b %H:%M"])
        .stderr(std::process::Stdio::null())
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| {
            String::from_utf8_lossy(&o.stdout)
                .trim_end_matches('\n')
                .to_string()
        })
        .unwrap_or_default()
}

/// `${NAME:-default}`.
fn env_or(name: &str, default: &str) -> String {
    std::env::var(name)
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| default.to_string())
}

/// `_steward_rex_ws [rows]`: the workspace root's summary goes to - the first
/// in byte order (the tick's C.UTF-8 `sort`) of those the rows name, else
/// the first registered.
fn rex_ws(t: &mut Tick, rows: &str) -> Step<String> {
    let mut best: Option<String> = None;
    for l in lines(rows) {
        let f = row4(l);
        if f[2].is_empty() {
            continue;
        }
        let n = t.ask_quiet(&["ws_name", &f[2]])?.out;
        for c in n.split('\n').filter(|c| !c.is_empty()) {
            if best.as_deref().is_none_or(|b| c < b) {
                best = Some(c.to_string());
            }
        }
    }
    if let Some(b) = best {
        return Ok(b);
    }
    let names = t.ask_quiet(&["registry_names"])?.out;
    Ok(names.split('\n').next().unwrap_or("").to_string())
}

/// `_steward_rex_summary <headline> <rows>`.
fn summary(headline: &str, rows: &str) -> String {
    let mut msg = headline.to_string();
    for (o, label) in [
        ("server-failed", "Rex server NEEDS ATTENTION"),
        ("server", "Rex server"),
        ("resumed", "Resumed in their saved sessions and alive"),
        (
            "relaunched",
            "Reviewers of open PRs started fresh and briefed",
        ),
        ("failed", "FAILED to resume"),
        ("held", "Not resumed"),
        ("skipped", "Left alone"),
    ] {
        let mut list = String::new();
        let mut n = 0;
        for l in lines(rows) {
            let f: Vec<&str> = l.split('\t').collect();
            if f[0] != o {
                continue;
            }
            if n > 0 {
                list.push_str("; ");
            }
            n += 1;
            let detail = f.get(3).copied().unwrap_or("");
            if o.starts_with("server") {
                list.push_str(detail);
            } else {
                list.push_str(f.get(1).copied().unwrap_or(""));
                if o != "resumed" {
                    list.push_str(&format!(" ({detail})"));
                }
            }
        }
        if !list.is_empty() {
            msg.push_str(&format!(" {label}: {list}."));
        }
    }
    msg
}

/// `_steward_rex_report <headline> <rows> <what happened, for the agents>`.
/// `routine`: the event itself is news the owner need not act on (a
/// restart or upgrade with a server answering, a later try) - with every
/// agent back it is a `restart` notice. A server that had died, or a box
/// that rebooted, is not routine whoever came back: root hears it.
fn report(t: &mut Tick, headline: &str, rows: &str, what: &str, routine: bool) -> Step<()> {
    let ws = rex_ws(t, rows)?;
    let blocked = lines(rows).any(|l| matches!(first(l), "failed" | "held" | "server-failed"));
    let msg = summary(headline, rows);
    if blocked {
        err(&msg);
    } else {
        ok(&msg);
    }
    if !ws.is_empty() {
        if blocked {
            t.inbox.send(&ws, "root", "blocked", "", &msg);
        } else if !routine || !notice(t, &ws, headline, &msg) {
            // not routine, or a notice that could not be filed: root, as before
            t.inbox.send(&ws, "root", "escalation", "", &msg);
        }
    }
    for l in lines(rows).filter(|l| first(l) == "resumed") {
        let f = row4(l);
        let n = t.ask_quiet(&["ws_name", &f[2]])?.out;
        if n.is_empty() || f[1].is_empty() {
            continue;
        }
        t.inbox.send(
            &n,
            &f[1],
            "status",
            "",
            &format!(
                "steward: {what}, which ended your runtime; you were resumed in your saved session. Anything running then - subagents, background shells, gates, dev servers - was killed: re-check it and rerun only what is still needed."
            ),
        );
    }
    Ok(())
}

/// The routine `restart` notice (cel_inbox::notice), one group per box:
/// filed in-process as `steward` - this code path is the sender's proof, the
/// command line takes no sender. False when it could not be filed.
fn notice(t: &Tick, ws: &str, headline: &str, msg: &str) -> bool {
    let n = cel_inbox::notice::Notice {
        asker: "steward",
        kind: "restart",
        title: headline.strip_prefix("steward: ").unwrap_or(headline),
        happened: msg,
        group_key: "rex-restart",
        cwd: &cel_inbox::pwd(),
    };
    cel_inbox::notice::file(&t.inbox.dir, ws, &n).is_ok()
}

/// A routine `session` notice, filed in-process as the steward. False when it
/// could not be filed.
fn sweep_notice(t: &Tick, ws: &str, title: &str, happened: &str) -> bool {
    let n = cel_inbox::notice::Notice {
        asker: "steward",
        kind: "session",
        title,
        happened,
        group_key: "rex-sweep",
        cwd: &cel_inbox::pwd(),
    };
    cel_inbox::notice::file(&t.inbox.dir, ws, &n).is_ok()
}

/// The sessions the sweep closed since the last tick (lib/rex.sh
/// rex_sweep_notice_tick; one `<workspace> TAB <product> TAB <session>` line
/// each): one notice per workspace that names every session it closed. A tick
/// that closed none files nothing.
fn sweep_notices_(t: &mut Tick) -> Step<()> {
    let r = t.ask(&["rex_sweep_notice_tick"])?;
    if r.status != 0 {
        warn(&format!(
            "rex_sweep_notice_tick failed (exit {}) - the sessions it closed were not reported",
            r.status
        ));
    }
    // (workspace, [(product, session)]), in the order the sweep closed them
    let mut sent = Vec::new();
    let mut by_ws: Vec<(String, Vec<(String, String)>)> = Vec::new();
    for l in lines(&r.out) {
        let f: Vec<&str> = l.split('\t').collect();
        if let ["lookup-failed", marker] = f.as_slice() {
            warn(&format!(
                "could not resolve workspace for {marker}; keeping Rex notices for the next tick"
            ));
            continue;
        }
        if let ["pending", ws, marker, stamp, message] = f.as_slice() {
            warn(message);
            if !ws.is_empty() && t.inbox.send(ws, "root", "blocked", "", message) {
                sent.push((*marker, *stamp));
            } else {
                warn(&format!(
                    "could not queue {marker} for root; retrying next tick"
                ));
            }
            continue;
        }
        if f.len() != 3 || f[0].is_empty() || f[2].is_empty() {
            continue;
        }
        let closed = (f[1].to_string(), f[2].to_string());
        match by_ws.iter_mut().find(|(w, _)| w == f[0]) {
            Some((_, v)) => v.push(closed),
            None => by_ws.push((f[0].to_string(), vec![closed])),
        }
    }
    for (ws, closed) in by_ws {
        let products: Vec<&str> = closed.iter().map(|(p, _)| p.as_str()).collect();
        let title = if closed.len() == 1 {
            format!("closed the empty Rex session of {}", products[0])
        } else {
            format!(
                "closed {} empty Rex sessions: {}",
                closed.len(),
                products.join(", ")
            )
        };
        let named: Vec<String> = closed
            .iter()
            .map(|(p, s)| format!("{s} (product {p})"))
            .collect();
        let happened = format!(
            "{}: no live agent and no terminal of yours was in it. The Rex app is connected to every session, so being connected keeps none open. An agent that starts again opens its window in its product's session.",
            named.join(", ")
        );
        if !sweep_notice(t, &ws, &title, &happened) {
            warn(&format!(
                "the closed-session notice for {ws} could not be filed"
            ));
        }
    }
    // File the already-consumed session notices before calling the bridge again.
    for (marker, stamp) in sent {
        if !t.ask(&["rex_sweep_notice_sent", marker, stamp])?.ok() {
            warn(&format!("could not record the warning for {marker}"));
        }
    }
    Ok(())
}

/// The safety net: a restart this plane did not drive (rex_generation_tick),
/// and the later tries of the resumes it still owes. Every restart gets its
/// server facts logged; root hears only when an agent was affected or the
/// server needs a person - said as what happened: a reboot is not a Rex
/// restart, and no server at all is neither.
fn generation_(t: &mut Tick) -> Step<()> {
    let r = t.ask(&["rex_generation_tick"])?;
    if r.status == 2 {
        warn("a Rex receipt is unreadable - Rex restart detection skipped this tick");
    }
    if r.out.is_empty() {
        return Ok(());
    }
    let (head, rows) = head_rest(&r.out);
    let h = tab_cells(head, 4);
    let (kind, old, new, cause) = (&h[0], &h[1], &h[2], &h[3]);
    if kind == "owed" {
        return owed(t, rows);
    }
    for l in lines(rows) {
        let f: Vec<&str> = l.split('\t').collect();
        if f[0] == "server" {
            ok(&format!(
                "the Rex server restarted: {}",
                f.get(3).copied().unwrap_or("")
            ));
        }
    }
    if !lines(rows).any(|l| first(l) != "server") {
        ok(&format!(
            "the Rex server restarted ({old} -> {new}); no managed agent was live under it"
        ));
        return Ok(());
    }
    let headline = if cause == "boot" {
        let btime = std::fs::read_to_string("/proc/stat")
            .ok()
            .and_then(|s| {
                s.lines()
                    .filter_map(|l| {
                        let mut w = l.split_whitespace();
                        (w.next() == Some("btime")).then(|| w.next().unwrap_or("").to_string())
                    })
                    .next_back()
            })
            .unwrap_or_default();
        let new = match new.strip_prefix('-') {
            Some(rest) => format!("none answering{rest}"),
            None => new.to_string(),
        };
        format!(
            "steward: the box restarted (booted {}), and the Rex server with it (instance {old} -> {new}), ending every program in its sessions.",
            when(&btime)
        )
    } else if new == "-" {
        format!(
            "steward: no Rex server was running - the last one (instance {old}) had ended with every program in its sessions."
        )
    } else {
        format!(
            "steward: the Rex server restarted outside the managed upgrade (instance {old} -> {new}), ending every program in its sessions."
        )
    };
    let routine = cause != "boot" && new != "-";
    report(t, &headline, rows, "the Rex server restarted", routine)
}

/// THE LATER TRIES. Each one is logged; root hears only when one brought an
/// agent back (with what is still owed) - a try that failed again is what the
/// agents-down item already says.
fn owed(t: &mut Tick, rows: &str) -> Step<()> {
    for l in lines(rows) {
        let f = row4(l);
        let (name, detail) = (&f[1], &f[3]);
        match f[0].as_str() {
            "resumed" => ok(&format!(
                "resumed {name} on a later try after a Rex restart"
            )),
            "failed" | "held" => warn(&format!(
                "the resume of {name} after a Rex restart is still owed: {detail}"
            )),
            "skipped" => ok(&format!("{name}: {detail}")),
            "server" => ok(&format!("Rex server: {detail}")),
            "server-failed" => err(&format!("Rex server: {detail}")),
            _ => {}
        }
    }
    if !lines(rows).any(|l| first(l) == "resumed") {
        return Ok(());
    }
    report(
        t,
        "steward: retried the resumes still owed after a Rex restart.",
        rows,
        "an earlier Rex server restart",
        true,
    )
}

/// AGENTS THE PLANE COULD NOT BRING BACK, said to root once. Every resume still
/// owed after a Rex restart that has been owed for CEL_REX_DOWN_ALERT_SECS
/// (600) or more is named in ONE root item - why, since when, and the line
/// that brings it back by hand. Updated only when that list or a reason
/// changes; down with a `cleared:` line once nothing is owed.
fn agents_down_(t: &mut Tick) -> Step<()> {
    let ws = rex_ws(t, "")?;
    if ws.is_empty() {
        return Ok(());
    }
    let r = t.ask(&["rex_resume_owed"])?;
    if !r.ok() {
        return Err(End::Fail(r.status));
    }
    let rows = r.out;
    let n = t.ask(&["_rex_now"])?;
    if !n.ok() {
        return Err(End::Fail(n.status));
    }
    let now: i64 = n.out.trim().parse().unwrap_or(0);
    let alert = env_or("CEL_REX_DOWN_ALERT_SECS", "600");
    let mut list = String::new();
    let mut count = 0;
    for l in lines(&rows) {
        let f = owed_cells(l);
        let (name, since, reason, line) = (&f[0], &f[2], &f[5], &f[6]);
        if name.is_empty() || since.is_empty() || !since.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let (Ok(s), Ok(a)) = (since.parse::<i64>(), alert.trim().parse::<i64>()) else {
            continue;
        };
        if now - s < a {
            continue;
        }
        count += 1;
        let mut d = when(since);
        if d.is_empty() {
            d = since.to_string();
        }
        if !list.is_empty() {
            list.push_str("; ");
        }
        // as the bash step said it: no parenthesis closes the date
        list.push_str(&format!("{name} (down since {d}: {reason}"));
        if !line.is_empty() {
            list.push_str(&format!(" - by hand: cel {line}"));
        }
    }
    if count == 0 {
        t.inbox.clear(
            &ws,
            "rex-agents-down",
            "every agent whose resume after a Rex restart was owed is back, or no longer the steward's to resume",
            "root",
        );
        return Ok(());
    }
    let msg = format!(
        "steward: {count} managed agent(s) have stayed down after a Rex restart and are not back: {list}. The steward keeps retrying (every tick for the first {}s after the failure, then every {}s) and never admits a second copy; this item clears when they are back. One meant to stay down: cel agent owed --drop <name>.",
        env_or("CEL_REX_RESUME_FAST_SECS", "600"),
        env_or("CEL_REX_RESUME_SLOW_SECS", "1800")
    );
    err(&msg);
    t.inbox
        .raise_on_change(&ws, "rex-agents-down", "blocked", &msg);
    Ok(())
}

/// The managed upgrade (rex_upgrade_round); `cel agent rex-upgrade` runs one
/// round by hand through this step.
fn upgrade_(t: &mut Tick) -> Step<()> {
    let out = t.ask(&["rex_upgrade_round"])?.out;
    let ws = rex_ws(t, "")?;
    if out.is_empty() {
        if !ws.is_empty() {
            installed(t, &ws)?;
        }
        return Ok(());
    }
    let (head, rows) = head_rest(&out);
    // A fifth field only on `upgraded`: what an owner's --force went past.
    let h = tab_cells(head, 5);
    let (status, a, b, c, forced) = (&h[0], &h[1], &h[2], &h[3], &h[4]);
    match status.as_str() {
        "waiting" => {
            warn(&format!(
                "rex {a} is available; the managed upgrade skipped this round: {b}"
            ));
            // The reason CODE (4th field, see rex_upgrade_round), never the
            // words, says whether the round got past every blocking check.
            // Only those that did clear the block; any other code, or none,
            // leaves it as it was.
            if matches!(c.as_str(), "busy" | "admission" | "record") && !ws.is_empty() {
                t.inbox.clear(
                    &ws,
                    "rex-upgrade-blocked",
                    &format!("the rex {a} upgrade is no longer blocked: {b}"),
                    "root",
                );
            }
        }
        "blocked" => {
            err(&format!(
                "rex {a} is available; the managed upgrade is blocked: {b}"
            ));
            if !ws.is_empty() {
                blocked(t, &ws, a, b, c);
            }
        }
        "failed" => {
            // Nothing was stopped: said once per state, not every round.
            err(&format!("the managed rex upgrade to {a} failed: {b}"));
            if !ws.is_empty() {
                t.inbox.clear(
                    &ws,
                    "rex-upgrade-blocked",
                    &format!("the rex {a} upgrade is no longer blocked"),
                    "root",
                );
                t.inbox.raise_on_change(
                    &ws,
                    "rex-upgrade-failed",
                    "blocked",
                    &format!(
                        "steward: the managed rex upgrade to {a} failed and nothing was restarted: {b}"
                    ),
                );
            }
        }
        "upgraded" => {
            t.state.forget("rex-upgrade-blocked");
            if !ws.is_empty() {
                let m = format!("rex was upgraded to {b}");
                t.inbox.clear(&ws, "rex-upgrade-blocked", &m, "root");
                t.inbox.clear(&ws, "rex-upgrade-failed", &m, "root");
            }
            // The owner's order (`cel agent rex-upgrade --force`) went past
            // busy agents or live reviewers: said as that, never as idle.
            let headline = if forced.is_empty() {
                format!("steward: upgraded rex {a} -> {b} while every Rex agent was idle; {c}.")
            } else {
                format!("steward: upgraded rex {a} -> {b} on the owner's order (cel agent rex-upgrade --force), {forced}; {c}.")
            };
            report(
                t,
                &headline,
                rows,
                "rex was upgraded and its server restarted",
                true,
            )?;
        }
        _ => {}
    }
    Ok(())
}

/// A BLOCKED UPGRADE IS SAID ONCE PER VERSION. Its reason lists the agents
/// and sessions in the way, and that list changes whenever a reviewer comes
/// or goes: keyed on the message, root heard it again every round of normal
/// PR flow. The record is "rex-upgrade-blocked <version> <first-blocked-epoch>
/// <stage> [reviewers]": root hears when a version is first blocked (stage 0)
/// and once more when it has been blocked for a day (stage 1, an update on
/// the same item), and nothing in between. A new version replaces an older
/// version's open item. The record outlives the item: a block that clears and
/// comes back for the same version is not news. It goes when that version, or
/// a later one, is installed.
/// LIVE REVIEWERS ALONE ARE SAID ONCE (code `reviewers`, recorded as the
/// fourth word): each retires when its PR merges, and nothing a person does
/// sooner changes that - so once any block is on record, neither a newer
/// version nor a day of it is news while reviewers are all that stand in the
/// way. WHEN THE BLOCKER CHANGES, THE ITEM DOES: an open item that names a
/// blocker a person could act on, now gone, is refreshed once (an update on
/// it) to say that reviewers alone remain; and a blocker a person must act on,
/// where root was last told only of reviewers, is news.
/// THE WORD IS SENT BEFORE IT IS RECORDED: a send that fails records nothing,
/// so the next round says it again instead of believing root was told.
fn blocked(t: &mut Tick, ws: &str, ver: &str, why: &str, code: &str) {
    const KEY: &str = "rex-upgrade-blocked";
    let rec = t.state.record(KEY);
    let field = |i: usize| rec.get(i).cloned().unwrap_or_default();
    let (old, since, stage) = (field(0), field(1), field(2));
    let (reviewers, told_reviewers) = (code == "reviewers", field(3) == "reviewers");
    let now = epoch_secs();
    let since = match since.parse::<i64>() {
        Ok(s) if since.bytes().all(|b| b.is_ascii_digit()) => s,
        _ => now,
    };
    let fresh = format!(
        "steward: rex {ver} is available, but the managed upgrade will not restart the Rex server: {why}"
    );
    let (since, stage, msg, replace) = if reviewers && !old.is_empty() {
        if told_reviewers {
            return;
        }
        // A mailbox that does not parse refreshes nothing this round; with
        // nothing open there is nothing to refresh - only the record changes.
        match t.inbox.open_fp(ws, KEY, "steward", "root") {
            None => return,
            Some(None) => {
                let _ = t
                    .state
                    .set(KEY, &[&old, &since.to_string(), &stage, "reviewers"]);
                return;
            }
            Some(Some(_)) => (since, stage.as_str(), fresh, false),
        }
    } else if old != ver || told_reviewers {
        (now, "0", fresh, true)
    } else if (stage.is_empty() || stage == "0") && now - since >= 86400 {
        (
            since,
            "1",
            format!(
                "steward: rex {ver} has been blocked for over a day - the managed upgrade still will not restart the Rex server: {why}"
            ),
            false,
        )
    } else {
        return;
    };
    if replace {
        // What the open items say is no longer true; the new word says it
        // all. A mailbox that does not parse says nothing this round, and
        // records nothing. The old items go first - every one - or the new
        // word would land on one as an update and go down with it.
        let Some(ids) = t.inbox.open_fp_ids(ws, KEY, "steward", "root") else {
            return;
        };
        for id in ids {
            t.inbox.resolve(ws, &id);
        }
    }
    if !t.inbox.send(ws, "root", "blocked", KEY, &msg) {
        return;
    }
    let since = since.to_string();
    let mut fields = vec![ver, since.as_str(), stage];
    if reviewers {
        fields.push("reviewers");
    }
    let _ = t.state.set(KEY, &fields);
}

/// No round output: no newer rex from its origin - or apt could not say.
/// Only an installed version at or past the blocked one takes the block down.
fn installed(t: &mut Tick, ws: &str) -> Step<()> {
    let Some(ver) = t.state.record("rex-upgrade-blocked").into_iter().next() else {
        return Ok(());
    };
    let r = t.ask(&["_rex_policy_versions"])?;
    if r.out.is_empty() {
        return Ok(());
    }
    let inst = installed_version(&r.out);
    if inst.is_empty() || inst == "(none)" {
        return Ok(());
    }
    let ge = std::process::Command::new("dpkg")
        .args(["--compare-versions", &inst, "ge", &ver])
        .status()
        .is_ok_and(|s| s.success());
    if !ge {
        return Ok(());
    }
    t.inbox.clear(
        ws,
        "rex-upgrade-blocked",
        &format!("rex {inst} is installed"),
        "root",
    );
    t.state.forget("rex-upgrade-blocked");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_summary_names_each_outcome_in_the_bash_order() {
        let rows = "resumed\ta-orch\t/ws\t/s.jsonl\nheld\tr-review\t/ws\treviewers never resume\nserver\tversion\t\trex v1 -> rex v2\nfailed\tb-orch\t/ws\trefused";
        assert_eq!(
            summary("steward: h.", rows),
            "steward: h. Rex server: rex v1 -> rex v2. Resumed in their saved sessions and alive: a-orch. FAILED to resume: b-orch (refused). Not resumed: r-review (reviewers never resume)."
        );
        assert_eq!(summary("h", ""), "h");
    }

    // The box's `server` rows have an empty workspace cell: the detail stays in its cell.
    #[test]
    fn a_box_row_with_no_workspace_keeps_its_detail_in_the_detail_cell() {
        assert_eq!(
            row4("server\tshells\t\tkept the old terminal of: x"),
            ["server", "shells", "", "kept the old terminal of: x"]
        );
    }

    // An owed resume with no workspace: its since and reason stay where they are.
    #[test]
    fn an_owed_row_with_no_workspace_keeps_its_since_and_reason_in_place() {
        let f = owed_cells("a-orch\t\t1700000000\t1700000100\t2\tno server answered\tcel agent start orchestrator --restart");
        assert_eq!(f[0], "a-orch");
        assert_eq!(f[1], "");
        assert_eq!(f[2], "1700000000");
        assert_eq!(f[5], "no server answered");
        assert_eq!(f[6], "cel agent start orchestrator --restart");
    }

    // With no installed version written, the candidate must not be read as it.
    #[test]
    fn an_empty_installed_cell_is_no_installed_version() {
        assert_eq!(installed_version("\t0.3.0\t1\n"), "");
        assert_eq!(installed_version("0.2.0\t0.3.0\t1\n"), "0.2.0");
    }
}
