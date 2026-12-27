//! `subscriptions` and `usage_pace` (were lib/steward.sh
//! `_steward_subscriptions`, `_steward_usage_pace`, `_steward_cite` and
//! `_steward_cite_passed`).
//!
//! THE SUBSCRIPTIONS, once per account per tick. A Claude or Codex window at
//! 100% refuses every worker on that account and says nothing anywhere an
//! operator looks, so a window over the warning threshold is a rolled-up
//! `status` and a spent one a `blocked`, keyed per account. A subscription is
//! the box's: the item goes to the first registered workspace's root mailbox.
//! ONE LINE PER ACCOUNT - the tightest window with a number speaks for it.
//!
//! ON PACE FOR THE CAP. One item to root, keyed `usage-pace`, naming every
//! account that will run out before its reset (`quota_at_risk`) and every
//! account nobody can read (`quota_unread`), updated in place while it stays
//! true and resolved when it no longer does. Read from the cached list only.
//!
//! THE POOLS, once per pool per tick, after the accounts: one item to
//! root keyed `pool-<name>`, a `blocked` while every usable account in the
//! pool is spent or cooling (or it has no usable account), naming the reset
//! the pool comes back at; it comes down the tick the pool has an account
//! free, and quotes its reset like the account items. A pool nothing can be
//! said about leaves an open item as it is. `quota_pools --cached` decides
//! (lib/quota.sh: the cached rows, the gateway's cooling, `gateway.pools`);
//! with no pools set, or pools set but not applied (`cel gateway pools
//! --apply` has not run, so the gateway serves every account to every agent
//! and no pool refuses anyone), it answers `null` and nothing is said. An
//! overflow episode is not reported here: the pool door that records one
//! does not exist yet.
//!
//! WHAT AN OPEN ITEM QUOTES, KEPT (AH-261116). Each raise keeps the reset it
//! quotes (`cite-<key> <epoch> <window>`); the first tick past it forgets
//! both the quote and the item's repeat window, so the item comes down, or is
//! raised again at once on a fresh reading over the line.
//!
//! The jq that reads a row as it stands now is lib/quota.sh's
//! (`_SUB_RESET_JQ`), run here as the step ran it. Through the bridge,
//! because the rules live in other bash: the registry, the accounts and their
//! readings (`_subscription_accounts`, `subscription_usage`,
//! `subscription_list`), the projections (`quota_at_risk`, `quota_unread`)
//! and the human reset time (`sub_reset_human`).

use super::{done, tab_cells, tab_rows, Step};
use crate::say::{err, warn};
use crate::state::window;
use crate::{End, Tick};
use std::io::Write;
use std::process::{Command, Stdio};

pub(crate) fn subscriptions(t: &mut Tick) -> End {
    done(subs(t))
}

pub(crate) fn usage_pace(t: &mut Tick) -> End {
    done(pace(t))
}

/// The row each account is read into: its tightest window with a number.
const ROW_JQ: &str = r#"
      sub_row_now
      | ([(.windows // [])[] | select(type == "object" and .reset != true and .used_pct != null)]
       | sort_by(-.used_pct) | first) as $w
      | [($w.used_pct // -1), ($w.name // "-"), ($w.resets_at // "-"),
         (($w.resets_at // null) | sub_epoch | if . == null then "-" else floor end),
         ($w.stale == true), ($w.read_at // "-")]
      | @tsv"#;

const RISK_JQ: &str = r#"
    map("\(.who) (\(.provider) \(.window)\(if .scope then " " + .scope else "" end): " + (.say // "\(.used_pct)% \(if .last_known then "at the last known reading (read \(.read_at // "?"))" else "now" end), ~\(.projected_pct)% at reset\(if .resets then " " + .resets else "" end)") + ")")
    | join("; ")"#;

const UNREAD_JQ: &str = r#"
    map("\(.who) (\(.provider)) not read since \(.read_at // "unknown time"): \(.why) (last known \(.last | join(", ")))")
    | join("; ")"#;

/// One line per pool `quota_pools` answers: name, state, usable count, its
/// reset (ISO and epoch, `-` when none), the accounts that are out and why,
/// and the ones that cannot serve.
const POOL_JQ: &str = r#"
    .[]? | objects
    | [.name, .state, (.usable | tostring), (.resets_at // "-"),
       ((.resets_at // null) | if . == null then "-" else (fromdateiso8601 | tostring) end),
       ([.out[]? | .account + " " + .why] | join(", ") | if . == "" then "-" else . end),
       ([.unusable[]? | .account + " " + .why] | join(", ") | if . == "" then "-" else . end)]
    | map(tostring) | @tsv"#;

/// `$(printf '%s' "$input" | jq -r <program> 2>/dev/null || true)`: its
/// stdout without the trailing newlines, whatever its status.
fn jq(program: &str, input: &str) -> String {
    let Ok(mut c) = Command::new("jq")
        .args(["-r", program])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return String::new();
    };
    let mut stdin = c.stdin.take();
    let input = input.to_string();
    let w = std::thread::spawn(move || {
        if let Some(s) = stdin.as_mut() {
            let _ = s.write_all(input.as_bytes());
        }
    });
    let out = c.wait_with_output().map(|o| o.stdout).unwrap_or_default();
    let _ = w.join();
    String::from_utf8_lossy(&out)
        .trim_end_matches('\n')
        .to_string()
}

/// `_steward_cite <key> [epoch] [window]`: what the item just raised quotes;
/// no epoch forgets it.
fn cite(t: &Tick, key: &str, epoch: &str, win: &str) {
    let k = format!("cite-{key}");
    if !epoch.is_empty() {
        let _ = t
            .state
            .set(&k, &[epoch, if win.is_empty() { "-" } else { win }]);
    } else if t.state.has(&k) {
        t.state.forget(&k);
    }
}

/// `_steward_cite_passed <key>`: once the reset the open item quoted has
/// passed, its window (`-` when it named none), with the quote and the
/// item's repeat window forgotten.
fn cite_passed(t: &Tick, key: &str) -> Option<String> {
    let rec = t.state.record(&format!("cite-{key}"));
    let r = rec.first().map(String::as_str).unwrap_or("");
    if r.is_empty() || !r.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if r.parse::<i64>().ok()? > cel_format::time::epoch_secs() {
        return None;
    }
    let w = rec.get(1).cloned().unwrap_or_default();
    t.state.forget(key);
    t.state.forget(&format!("cite-{key}"));
    Some(if w.is_empty() { "-".to_string() } else { w })
}

/// `$(sub_reset_human <iso>)`.
fn human(t: &mut Tick, iso: &str) -> Step<String> {
    Ok(t.ask(&["sub_reset_human", iso])?.out)
}

/// The `<provider>\t<account>\t<token>` rows of `_subscription_accounts`.
fn account_rows(text: &str) -> Vec<Vec<String>> {
    tab_rows(text, 3)
}

fn subs(t: &mut Tick) -> Step<()> {
    let ws = t.first_ws()?;
    if ws.is_empty() {
        return Ok(());
    }
    let warn_at = std::env::var("CEL_SUB_WARN_PCT")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "80".into());
    let defs =
        t.b.get("_SUB_RESET_JQ")
            .map_err(|e| End::Fail(crate::died(e)))?;
    let program = format!("{defs}{ROW_JQ}");
    let accounts = t.ask(&["_subscription_accounts"])?.out;
    for row in account_rows(&accounts) {
        let (p, a, tok) = (&row[0], &row[1], &row[2]);
        if p.is_empty() {
            continue;
        }
        let key = format!("sub-{p}-{a}");
        let doc = t.ask_quiet(&["subscription_usage", p, tok, a])?.out;
        if doc.is_empty() {
            continue;
        }
        let gone = cite_passed(t, &key);
        let line = jq(&program, &doc);
        let f = tab_cells(line.split('\n').next().unwrap_or(""), 6);
        let (worst, wname) = (f[0].as_str(), f[1].as_str());
        let resets = if f[2] == "-" { "" } else { f[2].as_str() };
        let at = if f[3] == "-" { "" } else { f[3].as_str() };
        let lk = if f[4] == "true" {
            let read = f[5].strip_prefix('-').unwrap_or(&f[5]).to_string();
            format!(
                ", last known reading at {} - the account could not be read since",
                human(t, &read)?
            )
        } else {
            String::new()
        };
        if worst.is_empty() || worst == "-1" {
            // Nothing with a number - the read failed, or every window
            // reset: no evidence about a window still running, so an open
            // item stays; one whose quoted window is over comes down, once.
            if let Some(g) = gone {
                let g = match g.strip_prefix('-') {
                    Some(rest) => format!("its window{rest}"),
                    None => g,
                };
                t.inbox.clear(
                    &ws,
                    &key,
                    &format!(
                        "{p} {a}: {g} reset, no fresh reading - the window it warned about is over"
                    ),
                    "root",
                );
            }
            continue;
        }
        let pct = worst
            .trim()
            .parse::<f64>()
            .map_or_else(|_| "0".to_string(), |w| format!("{w:.0}"));
        let n = pct.parse::<i64>().unwrap_or(0);
        if n >= 100 {
            let h = human(t, resets)?;
            err(&format!(
                "{p} {a}: {wname} window is spent (100%{lk}) - workers on that account are VETOED until it resets at {h}"
            ));
            if t.state.due(&key, window()) {
                let h = human(t, resets)?;
                t.inbox.raise(
                    &ws,
                    &key,
                    "blocked",
                    &format!("steward: the {p} subscription {a} has spent its {wname} window (100%{lk}). Delegations routed there will refuse until it resets at {h}."),
                );
                cite(t, &key, at, wname);
            }
        } else if warn_at.trim().parse::<i64>().is_ok_and(|w| n >= w) {
            let h = human(t, resets)?;
            warn(&format!(
                "{p} {a}: {wname} window at {pct}%{lk} (resets {h})"
            ));
            if t.state.due(&key, window()) {
                let h = human(t, resets)?;
                // ${lk:+ (${lk#, })}
                let paren = if lk.is_empty() {
                    String::new()
                } else {
                    format!(" ({})", lk.strip_prefix(", ").unwrap_or(&lk))
                };
                t.inbox.raise(
                    &ws,
                    &key,
                    "status",
                    &format!("steward: the {p} subscription {a} is at {pct}% of its {wname} window{paren}, resetting at {h}. Work routed there will start refusing at 100%."),
                );
                cite(t, &key, at, wname);
            }
        } else {
            // Back under the threshold: the steward takes its own item down.
            t.inbox.clear(
                &ws,
                &key,
                &format!(
                    "{p} {a} is back to {pct}% of its {wname} window - routes to it are clear"
                ),
                "root",
            );
            cite(t, &key, "", "");
        }
    }
    pools(t, &ws)
}

/// The pools: `pool-<name>` is a `blocked` while the pool is full, comes
/// down when it has an account free, and stays as it is while nothing can be
/// said - unless the reset it quoted has passed. The tick's one ask of the
/// stored reading's refresh comes first (`quota_refresh_behind`: it starts a
/// read only when the reading is missing or due, and returns at once); the
/// pool answer itself is `quota_pools --cached`, a pure read.
fn pools(t: &mut Tick, ws: &str) -> Step<()> {
    t.ask_quiet(&["quota_refresh_behind"])?;
    let r = t.ask_quiet(&["quota_pools", "--cached"])?;
    if !r.ok() || r.out.is_empty() || r.out == "null" {
        return Ok(());
    }
    for line in jq(POOL_JQ, &r.out).lines() {
        let f = tab_cells(line, 7);
        let name = f[0].as_str();
        if name.is_empty() {
            continue;
        }
        let key = format!("pool-{name}");
        let gone = cite_passed(t, &key);
        let at = if f[4] == "-" { "" } else { f[4].as_str() };
        match f[1].as_str() {
            "full" => {
                let (say, msg) = if f[2] == "0" {
                    (
                        format!("pool {name}: no usable account ({}) - agents on it are refused", f[6]),
                        format!("steward: pool {name} has no usable account ({}). Agents on it are refused until one is signed in or enabled (cel gateway status).", f[6]),
                    )
                } else {
                    let until = if f[3] == "-" {
                        "one of its accounts recovers - no reset is known".to_string()
                    } else {
                        format!("it resets at {}", human(t, &f[3])?)
                    };
                    (
                        format!("pool {name}: full ({}) - agents on it are refused until {until}", f[5]),
                        format!("steward: pool {name} is full - every usable account in it is spent or cooling ({}). Agents on it are refused until {until}.", f[5]),
                    )
                };
                err(&say);
                if t.state.due(&key, window()) {
                    t.inbox.raise(ws, &key, "blocked", &msg);
                    cite(t, &key, at, "");
                }
            }
            "free" => {
                t.inbox.clear(
                    ws,
                    &key,
                    &format!("pool {name} has an account free again - agents on it are served"),
                    "root",
                );
                cite(t, &key, "", "");
            }
            _ => {
                // Nothing read either way: an open item stays, unless the
                // reset it quoted is over.
                if gone.is_some() {
                    t.inbox.clear(
                        ws,
                        &key,
                        &format!("pool {name}: the reset it named has passed, with no fresh reading since"),
                        "root",
                    );
                }
            }
        }
    }
    Ok(())
}

fn pace(t: &mut Tick) -> Step<()> {
    let ws = t.first_ws()?;
    if ws.is_empty() {
        return Ok(());
    }
    let gone = cite_passed(t, "usage-pace");
    let subs = t.ask_quiet(&["subscription_list", "--cached"])?.out;
    // no cached reading is no evidence: what is open stays - unless what it
    // quoted is over
    if subs.is_empty() || subs == "[]" {
        if gone.is_some() {
            t.inbox.clear(
                &ws,
                "usage-pace",
                "the window it named has reset, with no fresh reading since",
                "root",
            );
        }
        return Ok(());
    }
    // `at="$(... | quota_at_risk)"` under errexit: a failure ended the tick
    let at = t.ask(&["cel_bridge_feed", &subs, "quota_at_risk"])?;
    if !at.ok() {
        return Err(End::Fail(at.status));
    }
    let at = at.out;
    let risk = jq(RISK_JQ, &at);
    let unread = jq(
        UNREAD_JQ,
        &t.ask(&["cel_bridge_feed", &subs, "quota_unread"])?.out,
    );
    if risk.is_empty() && unread.is_empty() {
        t.inbox.clear(
            &ws,
            "usage-pace",
            "no account is on pace to hit its cap before it resets",
            "root",
        );
        cite(t, "usage-pace", "", "");
        return Ok(());
    }
    if !risk.is_empty() {
        warn(&format!("usage on pace for a cap: {risk}"));
    }
    if !unread.is_empty() {
        warn(&format!("usage not read: {unread}"));
    }
    if t.state.due("usage-pace", window()) {
        let mut msg = "steward:".to_string();
        if !risk.is_empty() {
            msg.push_str(&format!(" on this week's pace an account hits its cap before it resets - {risk}. Move work off it or expect refusals."));
        }
        if !unread.is_empty() {
            msg.push_str(&format!(" {unread}."));
        }
        t.inbox.raise(&ws, "usage-pace", "status", &msg);
        let epoch = jq("[.[].reset_epoch | numbers] | min // empty", &at);
        cite(t, "usage-pace", &epoch, "");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    // An account row with no account name: the token stays in its cell.
    #[test]
    fn an_account_row_with_no_account_keeps_its_token_in_place() {
        assert_eq!(account_rows("claude\t\ttok-1"), [["claude", "", "tok-1"]]);
    }
}
