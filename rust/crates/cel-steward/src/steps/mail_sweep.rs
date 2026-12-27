//! `mail_sweep` (was lib/steward.sh `_steward_mail_sweep`, with
//! `_steward_unread_actionable_all`, `_steward_mailbox_want`,
//! `_steward_decide_stale_sweep` and `_steward_stale_nudge_once`).
//!
//! STALE MAIL AND OPEN DECISIONS. Mail unread for half an hour means the
//! recipient may not have seen it: every mailbox is reminded by inbox, never
//! by typing into a pane (delivery is runtime-specific). Only mail that needs
//! someone counts - escalations, decisions and blockers from anyone but the
//! steward - and unread is the inbox's rule (cel-format's cursor):
//! unread when every cursor the recipient has says so; none at all means
//! unread. ONE read of the mailbox answers it for every recipient. A mailbox
//! that does not parse is unknown, never "nothing actionable": said once for
//! the file, and nothing concluded.
//!
//! OWNER DECISIONS: ONE LINE A DAY, NEVER A DECISION ITSELF. Questions for
//! the owner live in `cel decide`; the steward says per workspace per day how
//! many wait and for how long (and on whom, when routed). STALE QUESTIONS GO
//! BACK TO WHOEVER ASKED: once a day each asker gets one message listing its
//! questions idle three days or more (a recent "still needed" silences one
//! for CEL_DECIDE_CONFIRM_SECS), under its own lock, the day key written only
//! once the mail landed. Asks sharing a group key are one line there, with
//! their count and ids. A ROUTINE NOTICE (`cel decide notice`, routine: true)
//! asks nothing: it is neither counted as waiting nor sent back as stale.
//!
//! Through the bridge, because the rules live in other bash: the registry
//! (`registry_names`, `registry_path`), the workspace's name (`ws_name`) and
//! the open owner decisions (`decide_open_json`). Where an orchestrator
//! stands is [`super::orch_dir`].

use super::{split_words, Step};
use crate::say::warn;
use crate::state::{num, window};
use crate::{End, Tick};
use cel_format::cursor::{self, Cursor};
use cel_format::json::{self, Value};
use cel_format::mailbox::Scan;
use cel_format::mailboxes::{named_error, Mailboxes};
use cel_format::time::{epoch_secs, iso_local, parse_iso};
use std::cmp::Ordering;
use std::path::Path;

/// jq's status for a runtime error (and, in 1.8, for input that does not
/// parse): where an unguarded `x="$(... | jq ...)"` failed, the bash step
/// ended the tick with it.
const JQ_FAILED: i32 = 5;

pub(crate) fn run(t: &mut Tick) -> End {
    match sweep(t) {
        Ok(()) | Err(End::Ok) => End::Ok,
        Err(e) => e,
    }
}

/// How one workspace's mailbox stood at this tick's read.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Mailbox {
    /// Read: its mail is known.
    Read,
    /// No mailbox yet: nothing to read, and nothing to be told.
    Absent,
    /// Read, and it does not parse: its unread mail is unknown.
    Corrupt,
    /// Not read: why, the file and what the system said.
    Unreadable(String),
}

fn sweep(t: &mut Tick) -> Step<()> {
    let agents = Agents::parse(&t.agents);
    // A workspace whose mailbox does not parse, or cannot be read, is left alone by
    // the decision steps too: its open questions are unknown, and the stale ask would
    // write to a mailbox this sweep could not read.
    let mut states: Vec<(String, Mailbox)> = Vec::new();
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        let state = mailbox_sweep(t, &agents, &ws, &wsdir)?;
        states.push((ws, state));
    }
    trouble_sweep(t, &states)?;
    let unknown: Vec<String> = states
        .iter()
        .filter(|(_, s)| !matches!(s, Mailbox::Read | Mailbox::Absent))
        .map(|(ws, _)| ws.clone())
        .collect();
    for ws in t.registry_names()? {
        if !unknown.contains(&ws) {
            decide_summary(t, &ws)?;
        }
    }
    decide_stale_sweep(t, &unknown)
}

/// The seconds a mailbox may be unreadable before core is told: ten minutes
/// (CEL_STEWARD_TROUBLE_SECS, for tests).
fn trouble_secs() -> i64 {
    std::env::var("CEL_STEWARD_TROUBLE_SECS")
        .ok()
        .and_then(|v| v.trim().parse().ok())
        .unwrap_or(600)
}

/// A workspace the word can go into: its mailbox reads, or it has none yet (a send
/// makes it). An unreadable one is never written to.
fn carries(s: &Mailbox) -> bool {
    matches!(s, Mailbox::Read | Mailbox::Absent)
}

/// The workspaces the word about `ws` went through (its record lists them, see
/// `trouble_sweep`) that are still registered. One no longer registered takes no word back,
/// so it leaves the record here.
fn told_through(t: &mut Tick, states: &[(String, Mailbox)], told_key: &str) -> Vec<String> {
    let all = t.state.record(told_key);
    let kept: Vec<String> = all
        .iter()
        .filter(|w| states.iter().any(|(x, _)| x == *w))
        .cloned()
        .collect();
    if kept.len() != all.len() {
        write_told(t, told_key, &kept);
    }
    kept
}

/// Records the workspaces a word went through; none left drops the record.
fn write_told(t: &mut Tick, told_key: &str, targets: &[String]) {
    if targets.is_empty() {
        t.state.forget(told_key);
    } else {
        let v: Vec<&str> = targets.iter().map(String::as_str).collect();
        let _ = t.state.set(told_key, &v);
    }
}

/// Clears the word about `ws` in each of `targets` whose mailbox reads now, saying `said`.
/// Returns the targets that cannot take a write yet: their word stays open, and is taken
/// back on a later tick, once they read.
fn clear_in(
    t: &mut Tick,
    states: &[(String, Mailbox)],
    targets: Vec<String>,
    ws: &str,
    said: &str,
) -> Vec<String> {
    let fp = format!("mailbox-unreadable-{ws}");
    let mut waiting = Vec::new();
    for target in targets {
        if !states.iter().any(|(w, s)| *w == target && carries(s)) {
            waiting.push(target);
        } else if t
            .inbox
            .open_fp_ids(&target, &fp, "steward", "root")
            .is_some()
        {
            t.inbox
                .clear(&target, &fp, &format!("the mailbox of {ws} {said}"), "root");
        }
    }
    waiting
}

/// Takes back the word told to core about `ws`'s mailbox, now that its trouble has ended in
/// the way `said` names: in each workspace it went through that can take a write, and its
/// record forgotten once none is left waiting. Otherwise the next tick tries again.
fn take_back(t: &mut Tick, states: &[(String, Mailbox)], ws: &str, said: &str) {
    let told_key = format!("mailbox-unreadable-told-{ws}");
    let targets = told_through(t, states, &told_key);
    if targets.is_empty() {
        return;
    }
    let waiting = clear_in(t, states, targets, ws, said);
    write_told(t, &told_key, &waiting);
}

/// Tells core, once, that a mailbox has not been readable for ten minutes. Core reads
/// root's mail in every workspace, so the word goes into the root mailbox of one that
/// reads (the broken one is not written to). It is taken back when the mailbox reads
/// again. The first sight of each trouble is its own state record (`first_seen`).
fn trouble_sweep(t: &mut Tick, states: &[(String, Mailbox)]) -> Step<()> {
    let limit = trouble_secs();
    // A workspace gone from the registry: the word about it is taken back where its target
    // reads, and its records are dropped once no word is left waiting.
    let registered = |ws: &str| states.iter().any(|(w, _)| w == ws);
    for key in t.state.keys("mailbox-unreadable-told-") {
        let ws = key["mailbox-unreadable-told-".len()..].to_string();
        if registered(&ws) {
            continue;
        }
        let targets = told_through(t, states, &key);
        let waiting = clear_in(t, states, targets, &ws, "is not registered any more");
        write_told(t, &key, &waiting);
        t.state.forget(&format!("mailbox-unreadable-since-{ws}"));
    }
    for key in t.state.keys("mailbox-unreadable-since-") {
        if !registered(&key["mailbox-unreadable-since-".len()..]) {
            t.state.forget(&key);
        }
    }
    for (ws, state) in states {
        let since_key = format!("mailbox-unreadable-since-{ws}");
        let told_key = format!("mailbox-unreadable-told-{ws}");
        let fp = format!("mailbox-unreadable-{ws}");
        match state {
            Mailbox::Unreadable(reason) => {
                let mut since = t.state.first_seen(&since_key);
                // Read after it, for each workspace: a first sight is recorded by the clock of its
                // own moment, seconds into a slow tick, and must not look ahead of now.
                let now = epoch_secs();
                // This clock is the wall clock, shared by every process that reads the record, so a
                // jump moves it. A first sight ahead of now means the clock went back: its age is
                // unknown, so the trouble is taken as having lasted the limit. The silence then
                // never outlasts the jump (it ends at once), and a forward jump tells early by at
                // most its own size.
                if since > now {
                    since = now - limit;
                    let _ = t.state.set(&since_key, &[&since.to_string()]);
                }
                if now - since < limit {
                    continue;
                }
                // The word is told through a workspace whose mailbox reads. One that went through
                // a workspace that no longer reads, or no longer exists, is told again, once.
                let mut told = told_through(t, states, &told_key);
                if told
                    .iter()
                    .any(|w| states.iter().any(|(x, s)| x == w && carries(s)))
                {
                    continue;
                }
                let Some(target) = states
                    .iter()
                    .find(|(w, s)| carries(s) && !told.contains(w))
                    .map(|(w, _)| w.clone())
                else {
                    warn(&format!(
                        "steward: the mailbox of {ws} cannot be read and no readable mailbox is left to tell core through"
                    ));
                    continue;
                };
                let msg = format!(
                    "steward: the mailbox of {ws} cannot be read: {reason}; since {}, ten minutes or more. Mail for {ws} waits unseen until it can be read again, and the steward takes this back then. Core reads root's mail in every workspace, so this is in {target}'s root mailbox.",
                    iso_local(since)
                );
                if t.inbox.send(&target, "root", "escalation", &fp, &msg) {
                    told.push(target);
                    write_told(t, &told_key, &told);
                }
            }
            Mailbox::Read => {
                take_back(t, states, ws, "can be read again");
                t.state.forget(&since_key);
            }
            Mailbox::Absent => {
                take_back(t, states, ws, "is not there any more");
                t.state.forget(&since_key);
            }
            Mailbox::Corrupt => {
                take_back(t, states, ws, "can be opened again, but it does not parse");
                t.state.forget(&since_key);
            }
        }
    }
    Ok(())
}

/// One workspace's mailbox: each recipient behind on actionable mail. Its state
/// (see [`Mailbox`]) is the tick's one read of it.
fn mailbox_sweep(t: &mut Tick, agents: &Agents, ws: &str, wsdir: &str) -> Step<Mailbox> {
    let f = t.inbox.file(ws);
    // ONE read of the mailbox answers the tick: a read that fails is a trouble, which
    // `trouble_sweep` tells, and a mailbox that is not there has no mail at all.
    let msgs = match t.inbox.mail.look(ws) {
        Ok(None) => return Ok(Mailbox::Absent),
        Err(e) => {
            let why = named_error(&t.inbox.file(ws), &e);
            warn(&format!("{ws}: {why}"));
            return Ok(Mailbox::Unreadable(why));
        }
        Ok(Some(scan)) => match records(scan) {
            Some(msgs) => msgs,
            None => {
                warn(&unreadable(
                    &*t.inbox.mail,
                    ws,
                    &format!("mailbox {}", f.display()),
                ));
                return Ok(Mailbox::Corrupt);
            }
        },
    };
    let whos = recipients(&msgs);
    let rows = unread_actionable(&*t.inbox.mail, ws, &whos, &msgs);
    for who in &whos {
        // pane-addressed, not a mailbox; the owner's queue is `cel decide`
        if who.contains(':') || who == "owner" {
            continue;
        }
        // the table is keyed as `read -r` read its @tsv rows back
        let Some((n, ts)) = rows
            .iter()
            .find(|(w, _)| *w == tsv(who))
            .map(|(_, ts)| (ts.len(), ts))
        else {
            continue;
        };
        // age of the OLDEST unread, not the newest: how far behind the
        // recipient is (the lines `sort` orders, under the tick's C.UTF-8)
        let joined = ts.iter().map(|s| tsv(s)).collect::<Vec<_>>().join("\x1f");
        let Some(oldest) = joined.split('\x1f').min() else {
            continue;
        };
        if oldest.is_empty() {
            continue;
        }
        let now = epoch_secs();
        let age = now - parse_iso(oldest).unwrap_or(now);
        if age < 1800 {
            continue;
        }
        // The pane is for the status text only: every reminder goes to the
        // inbox, whether or not one is live.
        let want = mailbox_want(who);
        // Core reads root's mail and stands in no workspace: no cwd fallback;
        // nor does any name that is not <p>-orch.
        let target = who
            .strip_suffix("-orch")
            .map_or_else(String::new, |p| super::orch_dir(wsdir, p));
        // the exact alias first; where it stands only as a fallback
        let mut pane = String::new();
        if !want.is_empty() {
            pane = agents.pane("name", &want)?;
        }
        if pane.is_empty() && !target.is_empty() {
            pane = agents.pane("cwd", &target)?;
        }
        let mins = age / 60;
        let msg = format!(
            "steward: {n} unread escalation(s)/decision(s)/blocker(s) in your celestial inbox, oldest untouched {mins}m. Run 'cel inbox read --for {who} --workspace {ws}' now and act on the escalations first."
        );
        if t.state.due(&format!("inbox-stale-{ws}-{who}"), window()) {
            if t.inbox.remind(ws, who, "remind-unread", "status", &msg) {
                warn(&format!(
                    "{ws}/{who}: {n} unread ({mins}m) - mailed a reminder"
                ));
            }
        } else {
            let none = if pane.is_empty() { " (no pane)" } else { "" };
            warn(&format!("{ws}/{who}: {n} unread, oldest {mins}m{none}"));
        }
    }
    Ok(Mailbox::Read)
}

/// The line for a mailbox that could not be read: the refusal's own words (a
/// sealed mailbox whose store is gone), which name the file and what to do; or
/// that it is corrupt, `what` naming the file.
pub(super) fn unreadable(mail: &dyn Mailboxes, ws: &str, what: &str) -> String {
    match mail.usable(ws) {
        Err(why) => format!("{ws}: {why}"),
        Ok(()) => format!("{ws}: {what} is corrupt - its unread mail is unknown"),
    }
}

/// The records of a read mailbox, as jq streams them; None when it does not parse.
/// A literal `null` line is read as a record with no fields, as `.to` read it.
fn records(s: Scan) -> Option<Vec<Value>> {
    if s.corrupt.is_some() {
        return None;
    }
    let null = s.null_line;
    let mut msgs: Vec<Value> = s.entries.into_iter().map(|e| e.value).collect();
    if null {
        msgs.push(Value::Null);
    }
    Some(msgs)
}

/// `jq -r '.to' | sort -u`, word-split: every recipient named, in byte order.
fn recipients(msgs: &[Value]) -> Vec<String> {
    let mut lines: Vec<String> = Vec::new();
    for m in msgs {
        let to = match m.get("to") {
            None => "null".to_string(),
            Some(v) => v.interp(),
        };
        lines.extend(to.split('\n').map(str::to_string));
    }
    lines.sort_unstable();
    lines.dedup();
    lines.iter().flat_map(|l| split_words(l)).collect()
}

/// (was `_steward_unread_actionable_all`) For every recipient named, the
/// `ts` of each actionable item it has not read, in mailbox order (each as
/// `jq -r .ts` prints it): mail to `all` counts for every recipient named.
/// Keyed by the recipient as its @tsv row spelled it; only recipients with
/// any appear.
fn unread_actionable(
    mail: &dyn Mailboxes,
    ws: &str,
    whos: &[String],
    msgs: &[Value],
) -> Vec<(String, Vec<String>)> {
    let mut table: Vec<(&str, Vec<Cursor>)> = Vec::new();
    for who in whos {
        if table.iter().any(|(w, _)| w == who) {
            continue;
        }
        let cs = mail.cursor(ws, who, None).ok().flatten();
        table.push((who, cs.into_iter().collect()));
    }
    let mut out: Vec<(String, Vec<String>)> = Vec::new();
    for m in msgs {
        if m.get_str("kind") == Some("resolution") || !actionable(m) {
            continue;
        }
        let id = m.get("id").unwrap_or(&Value::Null);
        let to = m.get("to");
        for (w, cs) in &table {
            let named = match to {
                Some(Value::Str(t)) => t == "all" || t == w,
                _ => false,
            };
            if !named || !cursor::unread_by_all(cs, id) {
                continue;
            }
            let ts = match m.get("ts") {
                Some(Value::Str(s)) => s.clone(),
                Some(v) => v.compact(),
                None => "null".to_string(),
            };
            match out.iter_mut().find(|(k, _)| k == w) {
                Some((_, v)) => v.push(ts),
                None => out.push((w.to_string(), vec![ts])),
            }
        }
    }
    for (k, _) in &mut out {
        *k = tsv(k);
    }
    out
}

/// Needs someone to answer, decide or unblock it: never `status`, never the
/// steward's own reminders.
fn actionable(m: &Value) -> bool {
    matches!(
        m.get_str("kind"),
        Some("escalation" | "decision" | "blocked")
    ) && m.get("from") != Some(&Value::str("steward"))
}

/// jq's `@tsv` escaping of one field.
fn tsv(s: &str) -> String {
    let mut o = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '\\' => o.push_str("\\\\"),
            '\t' => o.push_str("\\t"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            c => o.push(c),
        }
    }
    o
}

/// (was `_steward_mailbox_want`) The agent that owns a mailbox: root is
/// `core` (it reads root's mail in every workspace), `<p>-orch` is `<p>-orch`,
/// by `cel agent start`'s naming rule; a worker's mailbox name IS its agent name.
fn mailbox_want(who: &str) -> String {
    if who == "root" {
        "core".to_string()
    } else if let Some(p) = who.strip_suffix("-orch") {
        cel_inbox::alias_norm(&format!("{p}/orch"))
    } else {
        who.to_string()
    }
}

/// The tick's roster as the pane lookups' jq read it.
enum Agents {
    /// No roster: jq read no input and said nothing.
    None,
    /// Not JSON: jq failed.
    Bad,
    Doc(Value),
}

impl Agents {
    fn parse(text: &str) -> Agents {
        if text.trim().is_empty() {
            return Agents::None;
        }
        json::parse(text).map_or(Agents::Bad, Agents::Doc)
    }

    /// `[.result.agents[] | select(.<key> == $v)][0].pane_id // empty`,
    /// as `$(...)` keeps it; jq's failure fails the step, as the unguarded
    /// assignment did.
    fn pane(&self, key: &str, v: &str) -> Step<String> {
        let doc = match self {
            Agents::None => return Ok(String::new()),
            Agents::Bad => return Err(End::Fail(JQ_FAILED)),
            Agents::Doc(d) => d,
        };
        let fail = || End::Fail(JQ_FAILED);
        let list = field(doc, "result")
            .map_err(|_| fail())?
            .map(|r| field(r, "agents"))
            .transpose()
            .map_err(|_| fail())?
            .flatten();
        let items: Vec<&Value> = match list {
            Some(Value::Arr(a)) => a.iter().collect(),
            Some(Value::Obj(o)) => o.iter().map(|(_, v)| v).collect(),
            _ => return Err(fail()),
        };
        let want = Value::str(v);
        let mut first = None;
        for a in items {
            let hit = field(a, key).map_err(|_| fail())? == Some(&want);
            if hit && first.is_none() {
                first = Some(a);
            }
        }
        let pane = first.and_then(|a| a.get("pane_id")).filter(|p| p.truthy());
        Ok(pane
            .map(|p| p.interp().trim_end_matches('\n').to_string())
            .unwrap_or_default())
    }
}

/// jq's `.key`: an object's field (None when absent), null's null, and an
/// error on anything else.
fn field<'a>(v: &'a Value, key: &str) -> Result<Option<&'a Value>, ()> {
    match v {
        Value::Obj(_) => Ok(v.get(key).filter(|x| !matches!(x, Value::Null))),
        Value::Null => Ok(None),
        _ => Err(()),
    }
}

/// jq's `.key // alt`-ready view: the value when it is not null or false.
fn truthy(v: Option<&Value>) -> Option<&Value> {
    v.filter(|x| x.truthy())
}

/// `decide_open_json <ws>` as `x="$(...)"` took it: the step fails with its
/// status when it failed.
fn open_decisions(t: &mut Tick, ws: &str) -> Step<String> {
    let r = t.ask(&["decide_open_json", ws])?;
    if !r.ok() {
        return Err(End::Fail(r.status));
    }
    Ok(r.out)
}

/// The open owner decisions' lines as jq read them: every value, or jq's
/// failure.
fn parse_lines(text: &str) -> Result<Vec<Value>, ()> {
    text.split('\n')
        .filter(|l| !l.trim().is_empty())
        .map(|l| json::parse(l).map_err(|_| ()))
        .collect()
}

/// The workspace's one summary line a day.
fn decide_summary(t: &mut Tick, ws: &str) -> Step<()> {
    let open = open_decisions(t, ws)?;
    if open.is_empty() {
        return Ok(());
    }
    let mut decisions = parse_lines(&open).map_err(|_| End::Fail(JQ_FAILED))?;
    decisions.retain(|d| !routine(d));
    if decisions.is_empty() {
        return Ok(());
    }
    let n = decisions.len();
    // jq -r '.age_secs' | sort -n | tail -1, read by $(( ... / 3600 )):
    // anything but a number reads as 0
    let mut age = None::<i64>;
    for d in &decisions {
        let a = match field(d, "age_secs").map_err(|_| End::Fail(JQ_FAILED))? {
            Some(x @ Value::Num(_)) => number(x) as i64,
            _ => 0,
        };
        age = Some(age.map_or(a, |m| m.max(a)));
    }
    let who = waiting_on(&decisions).map_err(|_| End::Fail(JQ_FAILED))?;
    if !t.state.due(&format!("decide-summary-{ws}"), 86400) {
        return Ok(());
    }
    let hours = age.unwrap_or(0) / 3600;
    t.inbox.send(
        ws,
        "root",
        "status",
        "",
        &format!(
            "steward: {n} open owner decision(s) in {ws}, oldest {hours}h{who} - 'cel decide list'"
        ),
    );
    warn(&format!(
        "{ws}: {n} open owner decision(s) - see cel decide list"
    ));
    Ok(())
}

/// A routine notice (`cel decide notice`): told, never asked.
fn routine(d: &Value) -> bool {
    d.get("routine") == Some(&Value::Bool(true))
}

/// Routed questions (`route.people`) counted per person they wait on, in
/// jq's `group_by` order; "" with none routed. Err where the jq failed.
fn waiting_on(decisions: &[Value]) -> Result<String, ()> {
    let people_of = |d: &Value| -> Result<Option<Value>, ()> {
        let p = match field(d, "route")? {
            Some(r) => field(r, "people")?,
            None => None,
        };
        Ok(truthy(p).cloned())
    };
    let mut people: Vec<Value> = Vec::new();
    for d in decisions {
        match people_of(d)? {
            None => {}
            Some(Value::Arr(a)) => people.extend(a),
            Some(Value::Obj(o)) => people.extend(o.into_iter().map(|(_, v)| v)),
            Some(_) => return Err(()),
        }
    }
    if people.is_empty() {
        return Ok(String::new());
    }
    // `.[0] + " "`: a string or null; anything else cannot be added
    let mut names: Vec<Option<String>> = Vec::with_capacity(people.len());
    for p in people {
        match p {
            Value::Str(s) => names.push(Some(s)),
            Value::Null => names.push(None),
            _ => return Err(()),
        }
    }
    names.sort_unstable_by(|a, b| match (a, b) {
        (Some(a), Some(b)) => a.as_bytes().cmp(b.as_bytes()),
        _ => a.is_some().cmp(&b.is_some()),
    });
    let mut groups: Vec<String> = Vec::new();
    let mut i = 0;
    while i < names.len() {
        let k = names[i..].iter().take_while(|x| **x == names[i]).count();
        groups.push(format!("{} {k}", names[i].as_deref().unwrap_or("")));
        i += k;
    }
    let mut unrouted = 0;
    for d in decisions {
        let none = match people_of(d)? {
            None => true,
            Some(Value::Arr(a)) => a.is_empty(),
            Some(Value::Obj(o)) => o.is_empty(),
            Some(_) => return Err(()),
        };
        unrouted += usize::from(none);
    }
    Ok(format!(
        " - waiting on {}; {unrouted} unrouted",
        groups.join(", ")
    ))
}

/// (was `_steward_decide_stale_sweep`) Each asker of a question idle three
/// days or more, once a day.
fn decide_stale_sweep(t: &mut Tick, corrupt: &[String]) -> Step<()> {
    // --argjson cw "${CEL_DECIDE_CONFIRM_SECS:-604800}": jq refuses a value
    // that is not JSON, and the sweep finds nothing
    let cw = std::env::var("CEL_DECIDE_CONFIRM_SECS")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "604800".to_string());
    let cw = json::parse(&cw).ok();
    for ws in t.registry_names()? {
        if corrupt.contains(&ws) {
            continue;
        }
        // `|| true`: whatever came out before a failure
        let text = t.ask(&["decide_open_json", &ws])?.out;
        let Some(cw) = &cw else { continue };
        let open = stale(&text, cw);
        if open.is_empty() {
            continue;
        }
        let mut lines: Vec<String> = Vec::new();
        for d in &open {
            if let Some(a) = truthy(d.get("asker")) {
                lines.extend(a.interp().split('\n').map(str::to_string));
            }
        }
        lines.sort_unstable();
        lines.dedup();
        for asker in lines.iter().flat_map(|l| split_words(l)) {
            if matches!(asker.as_str(), "owner" | "steward" | "dashboard") {
                continue;
            }
            stale_nudge_once(t, &ws, &asker, &open);
        }
    }
    Ok(())
}

/// An owner deferral pauses the clock. decide_open_json omits deferred cards
/// and supplies idle_secs from the later of the last re-ask and the return.
/// A confirmation is not a fresh ask.
fn needs_reask(d: &Value) -> bool {
    d.get("idle_secs")
        .or_else(|| d.get("age_secs"))
        .is_some_and(|age| number(age) > 14.0 * 86400.0)
}

/// The open questions idle three days or more, but for one a recent "still
/// needed" silences until the fourteen-day limit; jq's output up to the first
/// line it could not read.
fn stale(text: &str, cw: &Value) -> Vec<Value> {
    let mut out = Vec::new();
    for l in text.split('\n').filter(|l| !l.trim().is_empty()) {
        let Ok(d) = json::parse(l) else { break };
        if routine(&d) {
            continue;
        }
        let (Ok(idle), Ok(age), Ok(conf)) = (
            field(&d, "idle_secs"),
            field(&d, "age_secs"),
            field(&d, "confirmed_secs"),
        ) else {
            break;
        };
        let idle = truthy(idle).or(age).unwrap_or(&Value::Null);
        if jq_cmp(idle, &Value::Num("259200".into())) == Ordering::Less {
            continue;
        }
        if let Some(c) = truthy(conf) {
            if jq_cmp(c, cw) == Ordering::Less && !needs_reask(&d) {
                continue;
            }
        }
        out.push(d);
    }
    out
}

/// (was `_steward_stale_nudge_once`) CHECK, SEND, RECORD - UNDER ONE LOCK
/// (`<state>.decide-stale.lock`), so two sweeps cannot both pass the check
/// and both send, and the day key is written only once the mail landed.
fn stale_nudge_once(t: &mut Tick, ws: &str, asker: &str, open: &[Value]) {
    let key = format!("decide-stale-{ws}-{asker}");
    let st = t.state.path().to_path_buf();
    if let Some(d) = st.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    // touch
    if let Ok(f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&st)
    {
        let _ = f.set_modified(std::time::SystemTime::now());
    }
    let mut lockp = st.into_os_string();
    lockp.push(".decide-stale.lock");
    let Ok(lock) = cel_format::lock::open_append(Path::new(&lockp)) else {
        return;
    };
    let _ = cel_format::lock::lock(&lock);
    // awk '... END{print t+0}', read back by $(( )): a fraction is no number
    let last = num(&t.state.value(&key).unwrap_or_default());
    if last.fract() != 0.0 || epoch_secs() - (last as i64) < 86400 {
        return;
    }
    // One delivery and day key, but never group an overdue member with
    // a younger sibling for which a confirmation is still enough.
    let Some(overdue) = stale_lines(open, asker, true) else {
        return;
    };
    let Some(recent) = stale_lines(open, asker, false) else {
        return;
    };
    let mut msg = format!("steward: your open owner decision(s) in {ws}");
    if overdue.is_empty() {
        // Keep the existing reminder for an ordinary three-day sweep.
        msg.push_str(" older than 3 days - if one still needs the owner say so with 'cel decide confirm <id>' (quiet for 7 days unless it changes), or withdraw it with 'cel decide withdraw <id> --why <text>' if it was settled or is moot:\n");
        msg.push_str(&recent.join("\n"));
    } else {
        msg.push_str("\nOver 14 days since last asked or returned: re-ask with the same title and workspace and current facts, or 'cel decide withdraw <id> --why <text>' if settled or moot. Confirming is not enough:\n");
        msg.push_str(&overdue.join("\n"));
    }
    if !overdue.is_empty() && !recent.is_empty() {
        msg.push_str("\nIdle at least 3 days: 'cel decide confirm <id>' if still needed (quiet for up to 7 days), or 'cel decide withdraw <id> --why <text>' if settled or moot:\n");
        msg.push_str(&recent.join("\n"));
    }
    if !t.inbox.send(ws, asker, "status", "decide-stale", &msg) {
        warn(&format!(
            "{ws}: could not mail {asker} about stale decision(s); will retry next sweep"
        ));
        return;
    }
    t.state.due(&key, 0);
    let action = if overdue.is_empty() {
        "confirm or withdraw"
    } else {
        "review"
    };
    warn(&format!(
        "{ws}: asked {asker} to {action} stale decision(s)"
    ));
}

/// The asker's stale questions, one line each - `  [<id>] <title> (<n>d)` -
/// and asks sharing a group key one line for the group, said at its oldest
/// (decide_open_json's order): `  [group <key>] <n> asks, oldest <n>d:
/// <its title> (<ids>)`. None when an age is not a number.
fn stale_lines(open: &[Value], asker: &str, overdue: bool) -> Option<Vec<String>> {
    let mine: Vec<&Value> = open
        .iter()
        .filter(|d| d.get("asker") == Some(&Value::str(asker)) && needs_reask(d) == overdue)
        .collect();
    let field = |d: &Value, k: &str| d.get(k).map_or_else(|| "null".to_string(), Value::interp);
    let group = |d: &Value| {
        d.get_str("group_key")
            .filter(|k| !k.is_empty())
            .map(str::to_string)
    };
    let mut said: Vec<String> = Vec::new();
    let mut list: Vec<String> = Vec::new();
    for d in &mine {
        let Some(age @ Value::Num(_)) = d.get("age_secs") else {
            return None;
        };
        let days = (number(age) / 86400.0).floor() as i64;
        if let Some(k) = group(d) {
            if said.contains(&k) {
                continue;
            }
            let ids: Vec<String> = mine
                .iter()
                .filter(|m| group(m).as_ref() == Some(&k))
                .map(|m| field(m, "id"))
                .collect();
            if ids.len() > 1 {
                list.push(format!(
                    "  [group {k}] {} asks, oldest {days}d: {} ({})",
                    ids.len(),
                    field(d, "title"),
                    ids.join(", ")
                ));
                said.push(k);
                continue;
            }
        }
        list.push(format!(
            "  [{}] {} ({days}d)",
            field(d, "id"),
            field(d, "title")
        ));
    }
    Some(list)
}

/// A number's value (its literal, as jq reads it).
fn number(v: &Value) -> f64 {
    match v {
        Value::Num(n) => n.parse().unwrap_or(0.0),
        _ => 0.0,
    }
}

/// jq's order between two values: null < false < true < numbers < strings
/// < arrays < objects; within a type, by value.
fn jq_cmp(a: &Value, b: &Value) -> Ordering {
    let rank = |v: &Value| match v {
        Value::Null => 0,
        Value::Bool(false) => 1,
        Value::Bool(true) => 2,
        Value::Num(_) => 3,
        Value::Str(_) => 4,
        Value::Arr(_) => 5,
        Value::Obj(_) => 6,
    };
    match (a, b) {
        (Value::Num(_), Value::Num(_)) => {
            number(a).partial_cmp(&number(b)).unwrap_or(Ordering::Equal)
        }
        (Value::Str(x), Value::Str(y)) => x.as_bytes().cmp(y.as_bytes()),
        (Value::Arr(x), Value::Arr(y)) => x
            .iter()
            .zip(y)
            .map(|(p, q)| jq_cmp(p, q))
            .find(|o| o.is_ne())
            .unwrap_or_else(|| x.len().cmp(&y.len())),
        _ => rank(a).cmp(&rank(b)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v(s: &str) -> Value {
        json::parse(s).unwrap()
    }

    #[test]
    fn recipients_are_every_to_in_byte_order_once() {
        let msgs = vec![
            v(r#"{"to":"root"}"#),
            v(r#"{"to":"a-orch"}"#),
            v(r#"{"to":"Zed"}"#),
            v(r#"{"to":"root"}"#),
            v(r#"{"kind":"confirm"}"#),
            v(r#"{"to":"two words"}"#),
        ];
        assert_eq!(
            recipients(&msgs),
            ["Zed", "a-orch", "null", "root", "two", "words"]
        );
    }

    #[test]
    fn unread_honours_cursors_holes_and_all() {
        let d = std::env::temp_dir().join(format!("cel-mail-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("w.a-orch.cursor"), "02\n01").unwrap();
        std::fs::write(d.join("w.root.cursor"), "06").unwrap();
        let msgs: Vec<Value> = [
            r#"{"id":"01","ts":"t1","from":"x","to":"a-orch","kind":"decision"}"#,
            r#"{"id":"02","ts":"t2","from":"x","to":"a-orch","kind":"escalation"}"#,
            r#"{"id":"03","ts":"t3","from":"steward","to":"a-orch","kind":"blocked"}"#,
            r#"{"id":"04","ts":"t4","from":"x","to":"a-orch","kind":"status"}"#,
            r#"{"id":"05","ts":"t5","from":"x","to":"all","kind":"blocked"}"#,
            r#"{"id":"07","ts":"t7","from":"x","to":"root","kind":"escalation"}"#,
            r#"{"id":"08","from":"x","to":"b","kind":"blocked"}"#,
        ]
        .iter()
        .map(|s| v(s))
        .collect();
        let whos: Vec<String> = ["a-orch", "b", "root"].map(String::from).to_vec();
        let rows = unread_actionable(&*cel_format::mailboxes::Files::open(&d), "w", &whos, &msgs);
        let get = |w: &str| rows.iter().find(|(k, _)| k == w).map(|(_, t)| t.clone());
        assert_eq!(get("a-orch").unwrap(), ["t1", "t5"]);
        assert_eq!(get("b").unwrap(), ["t5", "null"]);
        assert_eq!(get("root").unwrap(), ["t7"]);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn mailbox_want_is_cel_runs_naming() {
        assert_eq!(mailbox_want("root"), "core");
        assert_eq!(mailbox_want("widget-orch"), "widget-orch");
        assert_eq!(mailbox_want("widget-wg-1-feature"), "widget-wg-1-feature");
    }

    #[test]
    fn pane_by_name_then_nothing() {
        let a = Agents::parse(
            r#"{"result":{"agents":[{"name":"x","pane_id":"w:1","cwd":"/d"},{"name":"y","pane_id":""}]}}"#,
        );
        assert_eq!(a.pane("name", "x").ok().unwrap(), "w:1");
        assert_eq!(a.pane("cwd", "/d").ok().unwrap(), "w:1");
        assert_eq!(a.pane("name", "y").ok().unwrap(), "");
        assert_eq!(a.pane("name", "z").ok().unwrap(), "");
        assert!(Agents::parse("").pane("name", "x").ok().unwrap().is_empty());
        assert!(Agents::parse(r#"{"result":{"agents":["s"]}}"#)
            .pane("name", "x")
            .is_err());
    }

    #[test]
    fn waiting_on_counts_people_in_group_order() {
        let ds = [
            v(r#"{"route":{"people":["jo"]}}"#),
            v(r#"{"route":{"people":["sam","jo"]}}"#),
            v(r#"{"route":{"people":[]}}"#),
            v(r#"{}"#),
        ];
        assert_eq!(
            waiting_on(&ds).unwrap(),
            " - waiting on jo 2, sam 1; 2 unrouted"
        );
        assert_eq!(waiting_on(&ds[2..]).unwrap(), "");
        assert!(waiting_on(&[v(r#"{"route":{"people":[1]}}"#)]).is_err());
        assert!(waiting_on(&[v(r#"{"route":"x"}"#)]).is_err());
    }

    #[test]
    fn stale_is_idle_three_days_unless_confirmed_recently() {
        let text = [
            r#"{"id":"a","idle_secs":300000,"age_secs":300000}"#,
            r#"{"id":"b","idle_secs":100,"age_secs":300000}"#,
            r#"{"id":"c","idle_secs":300000,"confirmed_secs":10}"#,
            r#"{"id":"d","idle_secs":300000,"confirmed_secs":700000}"#,
            // a routine notice asks nothing: never stale
            r#"{"id":"e","idle_secs":300000,"age_secs":300000,"routine":true,"notice":"landed"}"#,
        ]
        .join("\n");
        let ids = |cw: &str| -> Vec<String> {
            stale(&text, &v(cw))
                .iter()
                .map(|d| d.get("id").unwrap().interp())
                .collect()
        };
        assert_eq!(ids("604800"), ["a", "d"]);
        assert_eq!(ids("0"), ["a", "c", "d"]);
        assert_eq!(ids("null"), ["a", "c", "d"]);
    }

    #[test]
    fn stale_after_fourteen_days_requires_a_reask_even_if_confirmed() {
        let text = [
            r#"{"id":"due","idle_secs":1209601,"confirmed_secs":1}"#,
            r#"{"id":"boundary","idle_secs":1209600,"confirmed_secs":1}"#,
            r#"{"id":"reasked","age_secs":1800000,"idle_secs":10}"#,
            r#"{"id":"notice","idle_secs":1800000,"routine":true}"#,
        ]
        .join("\n");
        let due = stale(&text, &v("604800"));
        assert_eq!(due.len(), 1);
        assert_eq!(due[0].get_str("id"), Some("due"));
    }

    #[test]
    fn stale_lines_say_a_group_once_with_its_count_and_ids() {
        let open = [
            v(
                r#"{"id":"1","asker":"a","title":"PR 1 wants Node 22","age_secs":300000,"group_key":"node"}"#,
            ),
            v(r#"{"id":"2","asker":"a","title":"lonely","age_secs":400000}"#),
            v(
                r#"{"id":"3","asker":"a","title":"PR 2 wants Node 22","age_secs":260000,"group_key":"node"}"#,
            ),
            v(
                r#"{"id":"4","asker":"a","title":"keyed alone","age_secs":260000,"group_key":"solo"}"#,
            ),
            v(
                r#"{"id":"5","asker":"b","title":"PR 3 wants Node 22","age_secs":260000,"group_key":"node"}"#,
            ),
        ];
        assert_eq!(
            stale_lines(&open, "a", false).unwrap(),
            [
                "  [group node] 2 asks, oldest 3d: PR 1 wants Node 22 (1, 3)",
                "  [2] lonely (4d)",
                "  [4] keyed alone (3d)",
            ]
        );
        assert_eq!(
            stale_lines(&open, "b", false).unwrap(),
            ["  [5] PR 3 wants Node 22 (3d)"]
        );
        let invalid = v(r#"{"id":"x","asker":"a","age_secs":"old"}"#);
        assert!(stale_lines(&[invalid], "a", false).is_none());
    }

    #[test]
    fn tsv_escapes_like_jq() {
        assert_eq!(tsv("a\tb\\c\nd"), "a\\tb\\\\c\\nd");
    }
}
