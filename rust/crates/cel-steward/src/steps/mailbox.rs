//! `clear_dead_panes`, `root_unread` and `afk_sweep` (were lib/steward.sh
//! `_steward_clear_dead_panes` with `_steward_panes`, `_steward_root_unread`
//! and `_steward_afk_sweep`).
//!
//! DEAD PANES. A STALLED WORKER item names the pane the operator would go and
//! look at; when that pane no longer exists on the box there is nothing left
//! to act on, and the item is pure noise in a mailbox someone has to read.
//! Cleared once per tick, and only when herdr actually answered - an
//! unreachable herdr is not evidence that every pane died.
//!
//! A MAILBOX NOBODY READS MUST NOT BE ABLE TO SWALLOW AN ESCALATION. The
//! steward escalates the FACT, once per workspace, rolled up on
//! `root-unread-<ws>` and self-clearing: a `blocked` item naming the count and
//! the oldest sender. Mail FROM the steward is not counted: its own alarm
//! would be the alarm's evidence, and the condition could never clear.
//!
//! AFK IS A MODE WITH AN HOUR ON IT. An expired AFK still on reads to every
//! surface like live authorisation, so it is raised in every workspace, once
//! per condition through the fingerprint, and taken down when it stops being
//! true.
//!
//! The mail is read in-process (cel-inbox: the unread rows, `cel inbox
//! open`, and who is alive to read a mailbox). Through the bridge, because
//! the rules live in other bash: the registry and the AFK state
//! (`afk_state_json`, the one place `expired` is decided).

use super::{done, raw_or, tab_cells, Step};
use crate::say::warn;
use crate::{End, Tick};
use cel_format::json::{self, Value};
use std::process::{Command, Stdio};

pub(crate) fn clear_dead_panes(t: &mut Tick) -> End {
    done(dead_panes(t))
}

pub(crate) fn root_unread(t: &mut Tick) -> End {
    done(unread(t))
}

pub(crate) fn afk_sweep(t: &mut Tick) -> End {
    done(afk(t))
}

fn dead_panes(t: &mut Tick) -> Step<()> {
    let herdr =
        t.b.get("_STEWARD_HERDR")
            .map_err(|e| End::Fail(crate::died(e)))?;
    let panes = herdr_panes(&herdr);
    if panes.is_empty() {
        return Ok(());
    }
    let panes: Vec<&str> = panes.split('\n').collect();
    for ws in t.registry_names()? {
        for (id, pane) in stalled(&cel_inbox::open_quiet(&ws, "root")) {
            if id.is_empty() || pane.is_empty() {
                continue;
            }
            // Herdr pane discovery says nothing about a Rex session's existence.
            if pane.starts_with("rex/") || panes.contains(&pane.as_str()) {
                continue;
            }
            t.inbox.clear_ids_to(&ws, "root", "pane gone", &[id]);
        }
    }
    Ok(())
}

/// `jq -r 'select(.from == "steward") | select(.message | startswith("STALLED
/// WORKER")) | [.id, (the pane in its parentheses // "")] | @tsv'`, read back
/// by `IFS=$'\t' read -r id pane`. A steward item whose message is not a
/// string ends jq's stream there.
fn stalled(items: &[Value]) -> Vec<(String, String)> {
    let mut rows = Vec::new();
    for m in items {
        if m.get_str("from") != Some("steward") {
            continue;
        }
        let Some(msg) = m.get("message").and_then(Value::as_str) else {
            break;
        };
        if !msg.starts_with("STALLED WORKER") {
            continue;
        }
        let id = match m.get("id") {
            None | Some(Value::Null) => String::new(),
            Some(v) => v.interp(),
        };
        let line = format!("{}\t{}", tsv(&id), tsv(&stalled_pane(msg)));
        let mut f = tab_cells(&line, 2).into_iter();
        rows.push((f.next().unwrap_or_default(), f.next().unwrap_or_default()));
    }
    rows
}

/// `capture("^STALLED WORKER [^(]*\\((?<p>[^)]*)\\)") | .p`, else "".
fn stalled_pane(msg: &str) -> String {
    let Some(rest) = msg.strip_prefix("STALLED WORKER ") else {
        return String::new();
    };
    let Some(open) = rest.find('(') else {
        return String::new();
    };
    let after = &rest[open + 1..];
    after
        .find(')')
        .map(|c| after[..c].to_string())
        .unwrap_or_default()
}

/// jq's `@tsv` escaping of one field.
pub(crate) fn tsv(s: &str) -> String {
    s.replace('\\', "\\\\")
        .replace('\t', "\\t")
        .replace('\n', "\\n")
        .replace('\r', "\\r")
}

/// `_steward_panes`: every pane herdr can see, one a line, as `$(...)` gave
/// them. Empty means herdr did not answer - no evidence, not a dead box.
fn herdr_panes(herdr: &str) -> String {
    let mut out = String::new();
    let ids = jq_ids(
        &herdr_out(herdr, &["workspace", "list"]),
        "workspaces",
        "workspace_id",
    );
    if !ids.trim_matches('\n').is_empty() {
        for w in super::split_words(&ids) {
            out.push_str(&jq_ids(
                &herdr_out(herdr, &["pane", "list", "--workspace", &w]),
                "panes",
                "pane_id",
            ));
        }
    }
    out.trim_end_matches('\n').to_string()
}

/// `"$herdr" <args> 2>/dev/null`'s stdout.
fn herdr_out(herdr: &str, args: &[&str]) -> String {
    Command::new(herdr)
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        .unwrap_or_default()
}

/// `jq -r '.result.<list>[]?.<field> // empty'`: one line per truthy field.
fn jq_ids(text: &str, list: &str, field: &str) -> String {
    let mut out = String::new();
    let Ok(v) = json::parse(text) else {
        return out;
    };
    let items = match v.get("result").and_then(|r| r.get(list)) {
        Some(Value::Arr(a)) => a.clone(),
        Some(Value::Obj(o)) => o.iter().map(|(_, x)| x.clone()).collect(),
        _ => Vec::new(),
    };
    for it in items {
        let x = match &it {
            Value::Obj(_) => it.get(field).cloned().unwrap_or(Value::Null),
            Value::Null => Value::Null,
            _ => break,
        };
        if x.truthy() {
            out.push_str(&x.interp());
            out.push('\n');
        }
    }
    out
}

fn unread(t: &mut Tick) -> Step<()> {
    let secs =
        t.b.get("_STEWARD_ROOT_UNREAD_SECS")
            .map_err(|e| End::Fail(crate::died(e)))?;
    for ws in t.registry_names()? {
        let f = t.inbox.file(&ws);
        if !t.inbox.has_mail(&ws) {
            continue;
        }
        // Only what a person must answer, decide or unblock. A mailbox that
        // does not parse is unknown: neither "read" nor news.
        let Some(rows) = cel_inbox::unread_quiet(&ws, "root") else {
            warn(&super::mail_sweep::unreadable(
                &*t.inbox.mail,
                &ws,
                &format!("root's mailbox {}", f.display()),
            ));
            continue;
        };
        let key = format!("root-unread-{ws}");
        // jq refuses a non-JSON --argjson age, and the step read that as none
        let mut waiting: Vec<&Value> = if json::parse(&secs).is_ok() {
            rows.iter()
                .filter(|m| {
                    matches!(
                        m.get_str("kind"),
                        Some("escalation" | "decision" | "blocked")
                    )
                })
                .filter(|m| m.get_str("from") != Some("steward"))
                .collect()
        } else {
            Vec::new()
        };
        if waiting.is_empty() {
            t.inbox.clear(
                &ws,
                &key,
                &format!("root's mail in {ws} has been read"),
                "root",
            );
            continue;
        }
        waiting.sort_by(|a, b| {
            cel_inbox::jq_cmp(
                a.get("ts").unwrap_or(&Value::Null),
                b.get("ts").unwrap_or(&Value::Null),
            )
        });
        let oldest = oldest_secs(&rows);
        match secs.trim().parse::<i64>() {
            Ok(s) if oldest >= s => {}
            _ => continue,
        }
        // herdr unreachable is NOT evidence that nobody is reading: unknown
        // says nothing this tick about this workspace. (The bash meant this
        // but read it as `reader="$(...)"; rc=$?` under errexit, which ended
        // the whole tick with exit 2 instead.)
        let Some(reader) = cel_inbox::reader_of("root") else {
            continue;
        };
        if !reader.is_empty() {
            t.inbox.clear(
                &ws,
                &key,
                &format!("{reader} is reading root's mail in {ws} again"),
                "root",
            );
            continue;
        }
        let n = waiting.len();
        let from = raw_or(waiting[0], "from", "someone");
        let mins = oldest / 60;
        t.inbox.raise(
            &ws,
            &key,
            "blocked",
            &format!("steward: {n} unread escalation(s)/decision(s) in {ws} addressed to root and nobody is reading that mailbox - oldest is {mins}m old, from {from}. Start core (cel agent start core), or read it with 'cel inbox open --for root --workspace {ws} --ranked'."),
        );
        warn(&format!(
            "{ws}: root has {n} unread, oldest {mins}m, nobody reading it"
        ));
    }
    Ok(())
}

/// How long root's oldest unread escalation, decision or blocker waited: the
/// age of the first unread item (any sender, file order) of those kinds -
/// jq's `test` on a kind that is not a string ends the stream - else 0.
fn oldest_secs(rows: &[Value]) -> i64 {
    let mut ts = String::new();
    for m in rows {
        let Some(k) = m.get("kind").and_then(Value::as_str) else {
            break;
        };
        if ["escalation", "decision", "blocked"]
            .iter()
            .any(|x| k.contains(x))
        {
            ts = m
                .get("ts")
                .map_or_else(|| "null".to_string(), Value::interp);
            break;
        }
    }
    if ts.is_empty() {
        return 0;
    }
    match cel_format::time::parse_iso(&ts) {
        Some(then) if then > 0 => cel_format::time::epoch_secs() - then,
        _ => 0,
    }
}

fn afk(t: &mut Tick) -> Step<()> {
    let s = json::parse(&t.ask(&["afk_state_json"])?.out).unwrap_or(Value::Null);
    if s.get("expired") != Some(&Value::Bool(true)) {
        for ws in t.registry_names()? {
            t.inbox.clear(
                &ws,
                "afk-expired",
                "AFK is no longer expired-and-on",
                "root",
            );
        }
        return Ok(());
    }
    let until = match s.get("until") {
        Some(u) if u.truthy() => u.interp(),
        _ => s
            .get("until_text")
            .map_or_else(|| "null".to_string(), Value::interp),
    };
    let msg = format!("steward: AFK expired at {until} and is still on. Nothing autonomous is happening any more - an expired AFK reads as off - but the switch is still up: cel afk off (cel afk log for what was done while it was on).");
    warn(&msg);
    for ws in t.registry_names()? {
        t.inbox.raise(&ws, "afk-expired", "status", &msg);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stalled_item_names_the_pane_in_its_first_parentheses() {
        assert_eq!(
            stalled_pane("STALLED WORKER WG-1 (w:alive): x (y)"),
            "w:alive"
        );
        assert_eq!(stalled_pane("STALLED WORKER (a(b)c"), "a(b");
        assert_eq!(stalled_pane("STALLED WORKER no pane"), "");
        assert_eq!(stalled_pane("STALLED WORKER(w:1)"), "");
    }

    // A steward item with no id (jq's @tsv writes it as an empty cell): its
    // pane stays in the pane cell, not in the id.
    #[test]
    fn a_stalled_item_with_no_id_keeps_its_pane_in_the_pane_cell() {
        let item =
            json::parse(r#"{"from":"steward","message":"STALLED WORKER WG-1 (w:alive): x"}"#)
                .unwrap();
        assert_eq!(stalled(&[item]), [(String::new(), "w:alive".to_string())]);
    }

    #[test]
    fn herdr_ids_are_the_truthy_fields_in_order() {
        let t = r#"{"result":{"panes":[{"pane_id":"w:1"},{"pane_id":null},{},{"pane_id":"w:2"}]}}"#;
        assert_eq!(jq_ids(t, "panes", "pane_id"), "w:1\nw:2\n");
        assert_eq!(jq_ids("not json", "panes", "pane_id"), "");
        assert_eq!(jq_ids(r#"{"result":{}}"#, "panes", "pane_id"), "");
    }
}
