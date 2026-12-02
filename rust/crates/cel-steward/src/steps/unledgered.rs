//! `unledgered_report` (was lib/serve.sh `_serve_unledgered_report` and its
//! `_SERVE_UNLEDGERED_JQ` plan).
//!
//! ONCE PER CHANGE OF THE SET. Memory and age differ every tick, so a report
//! of them is a report every tick; what root needs is which servers came and
//! went. A server counts only once it has been up CEL_UNLEDGERED_MIN_AGE_MIN
//! minutes (default 15): a worker's dev server restarting every few minutes,
//! a test server, is never New, and so never Gone - Gone is said only of
//! servers once said New. The adopt, fleet and dashboard views still list
//! young servers.
//!
//! The state file holds the set last reported (key -> name, and the owner
//! still owed its new line). A change - a server new since then, or one
//! gone - is one message to the first workspace's root, as the orphan line goes:
//! what is new, what is gone, and the full current list. An unchanged set
//! says nothing, and a server that goes and comes back is new again, from its
//! new age. Each new server's line also goes to the agent whose directory it
//! runs in, one message per agent, and root's summary says after that server
//! who was told; when that is root, the summary already told it. A server in
//! no workspace is root's of the first workspace in registry order, and the
//! summary says so, naming it. A send that fails is not a report: root's
//! leaves the state as it was, so the change is offered again next tick, and
//! an owner's stays owed until it arrives.
//!
//! A server's identity drifts with nothing a tick sees: a unit by its name; a
//! bare pid by its directory, command name and what tells two servers of one
//! interpreter apart - the port it listens on, else its script (the first
//! non-flag argument after the interpreter) - never the pid.
//!
//! Through the bridge, because the rules live in other bash: the servers
//! (`serve_adopt_json`), the registry (`registry_names`), the state dir
//! (`_serve_state`) and who owns a directory (`_serve_owner_preload`, run in
//! the tick's shell to fill its memo, then `_serve_dir_owner`).

use super::Step;
use crate::say::warn;
use crate::{died, End, Tick};
use cel_format::json::{self, Value};
use std::cmp::Ordering;
use std::io::Write;
use std::path::Path;

pub(crate) fn run(t: &mut Tick) -> End {
    match report(t) {
        Ok(()) | Err(End::Ok) => End::Ok,
        Err(e) => e,
    }
}

const FP: &str = "unledgered-servers";
const STOPPED: &str = "Review with 'cel serve adopt'; nothing unledgered was stopped.";

/// One server as the plan sees it.
#[derive(Clone, Debug)]
struct Srv {
    key: String,
    name: String,
    dir: String,
    line: String,
}

#[derive(Debug)]
struct Plan {
    /// Every counted server's line, in row order (biggest first).
    all: Vec<String>,
    /// The first counted server under each key, in first-seen order.
    now: Vec<Srv>,
    /// Counted servers whose key was not reported, one per key.
    new: Vec<Srv>,
    /// Reported names whose key is not counted now.
    gone: Vec<Value>,
}

impl Plan {
    fn now(&self, key: &str) -> Option<&Srv> {
        self.now.iter().find(|s| s.key == key)
    }
}

/// `CEL_UNLEDGERED_MIN_AGE_MIN` (default 15, anything but digits 15) in
/// seconds, as `$(( 10#$min * 60 ))`.
fn min_age(v: Option<&str>) -> i64 {
    let m = match v {
        Some(s) if !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) => s,
        _ => "15",
    };
    m.bytes()
        .fold(0i64, |n, b| {
            n.wrapping_mul(10).wrapping_add(i64::from(b - b'0'))
        })
        .wrapping_mul(60)
}

fn report(t: &mut Tick) -> Step<()> {
    // rows="$(serve_adopt_json 2>/dev/null)" || return 0
    let rows = t.ask_quiet(&["serve_adopt_json"])?;
    if !rows.ok() {
        return Ok(());
    }
    let min = min_age(std::env::var("CEL_UNLEDGERED_MIN_AGE_MIN").ok().as_deref());
    let dir = t.ask(&["_serve_state"])?.out;
    let state_file = format!("{dir}/unledgered-reported.json");
    let prev = read_prev(Path::new(&state_file));
    let Ok(mut rows) = json::parse(&rows.out) else {
        return Ok(());
    };
    canon(&mut rows);
    let Some(plan) = plan(&rows, &prev, min) else {
        return Ok(());
    };
    // gone="$(jq -r '.gone | map(.name) | join("; ")')": a name jq cannot
    // join fails that unguarded assignment.
    let gone = join(&plan.gone).ok_or(End::Fail(5))?;
    let mut next = prev.clone();
    if !plan.new.is_empty() || !gone.is_empty() {
        // root_ws="$(registry_names 2>/dev/null | head -n1)"
        let names = t.ask_quiet(&["registry_names"])?;
        if !names.ok() {
            return Err(End::Fail(names.status));
        }
        let root_ws = names.out.split('\n').next().unwrap_or_default().to_string();
        if root_ws.is_empty() {
            return Ok(());
        }
        t.b.run_env(&[], &["_serve_owner_preload"])
            .map_err(|e| End::Fail(died(e)))?;
        let root_self = format!("{root_ws} root");
        let mut owners: Vec<(String, String)> = Vec::new();
        let mut outside: Vec<&str> = Vec::new();
        let mut new: Vec<String> = Vec::new();
        for s in &plan.new {
            let o = t.ask(&["_serve_dir_owner", &s.dir])?;
            if !o.ok() {
                return Err(End::Fail(o.status));
            }
            let owner = o.out;
            let mut line = s.line.clone();
            if owner.ends_with(" outside") {
                outside.push(&s.name);
            } else if !owner.is_empty() && owner != root_self {
                line.push_str(&format!(", told {} ({})", mbox_of(&owner), ws_of(&owner)));
                owners.push((s.key.clone(), owner));
            }
            new.push(line);
        }
        let mut msg = String::from("steward: unledgered preview/dev servers changed.");
        if !new.is_empty() {
            msg.push_str(&format!(" New: {}.", new.join("; ")));
        }
        if !gone.is_empty() {
            msg.push_str(&format!(" Gone: {gone}."));
        }
        msg.push_str(&format!(" Now {}", plan.all.len()));
        if !plan.all.is_empty() {
            msg.push_str(&format!(", biggest first: {}", plan.all.join("; ")));
        }
        msg.push('.');
        if !outside.is_empty() {
            msg.push_str(&format!(
                " Outside every workspace, so reported to workspace {root_ws}'s root (the first in the registry): {}.",
                outside.join("; ")
            ));
        }
        msg.push(' ');
        msg.push_str(STOPPED);
        warn(&msg);
        if !t.inbox.send(&root_ws, "root", "status", FP, &msg) {
            warn(&format!(
                "unledgered-server change not delivered to root ({root_ws}) - retried next tick"
            ));
            return Ok(());
        }
        next = advance(&prev, &plan, &owners);
    }
    for (owner, keys, lines) in owed(&next, &plan) {
        let mbox = mbox_of(&owner).to_string();
        let ws = ws_of(&owner).to_string();
        let msg = format!(
            "steward: new unledgered preview/dev server(s) in your directory: {lines}. {STOPPED}"
        );
        if t.inbox.send(&ws, &mbox, "status", FP, &msg) {
            for k in &keys {
                if let Value::Obj(p) = &mut next {
                    if let Some((_, Value::Obj(v))) = p.iter_mut().find(|(n, _)| n == k) {
                        v.retain(|(n, _)| n != "owed");
                    }
                }
            }
        } else {
            warn(&format!(
                "unledgered-server note not delivered to {mbox} ({ws}) - retried next tick"
            ));
        }
    }
    if next.compact() != prev.compact() {
        write_state(Path::new(&dir), Path::new(&state_file), &next);
    }
    Ok(())
}

/// `${owner#* }`.
fn mbox_of(owner: &str) -> &str {
    owner.split_once(' ').map_or(owner, |(_, m)| m)
}

/// `${owner%% *}`.
fn ws_of(owner: &str) -> &str {
    owner.split_once(' ').map_or(owner, |(w, _)| w)
}

/// `jq -ce 'objects' <file> || prev='{}'`: the file's object, else `{}`.
fn read_prev(path: &Path) -> Value {
    match std::fs::read_to_string(path).ok().map(|s| json::parse(&s)) {
        Some(Ok(mut v @ Value::Obj(_))) => {
            canon(&mut v);
            v
        }
        _ => Value::Obj(Vec::new()),
    }
}

/// `mkdir -p <dir> && tmp="$(mktemp "$state.XXXXXX")" || return 0;
/// printf '%s\n' "$next" > "$tmp" && mv -f "$tmp" "$state" || rm -f "$tmp"`.
fn write_state(dir: &Path, state: &Path, next: &Value) {
    use std::os::unix::fs::OpenOptionsExt;
    if std::fs::create_dir_all(dir).is_err() {
        return;
    }
    let mut n = std::process::id() as u64 ^ cel_format::time::epoch_secs() as u64;
    let mut made = None;
    for _ in 0..100 {
        n = n
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        let suffix: String = (0..6)
            .map(|i| {
                let c = (n >> (i * 6 + 8)) as usize % 62;
                b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"[c] as char
            })
            .collect();
        let tmp = format!("{}.{suffix}", state.display());
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
        {
            Ok(f) => {
                made = Some((tmp, f));
                break;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(_) => return,
        }
    }
    let Some((tmp, mut f)) = made else {
        return;
    };
    let body = format!("{}\n", next.compact());
    if f.write_all(body.as_bytes()).is_err() || std::fs::rename(&tmp, state).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// The plan `_SERVE_UNLEDGERED_JQ` made of the rows and the reported set;
/// None where that jq failed (the step then says nothing).
fn plan(rows: &Value, prev: &Value, min: i64) -> Option<Plan> {
    let items: Vec<&Value> = match rows {
        Value::Arr(a) => a.iter().collect(),
        Value::Obj(p) => p.iter().map(|(_, v)| v).collect(),
        _ => return None,
    };
    let min = Value::Num(min.to_string());
    let reported = |k: &str| prev.get(k).is_some_and(|v| *v != Value::Null);
    let mut cur: Vec<Srv> = Vec::new();
    for r in items {
        let s = ident(r)?;
        let age = alt(r.get("age_seconds"));
        if jq_cmp(&age, &min) != Ordering::Less || reported(&s.key) {
            cur.push(s);
        }
    }
    let mut now: Vec<Srv> = Vec::new();
    let mut new: Vec<Srv> = Vec::new();
    for s in &cur {
        if !now.iter().any(|n| n.key == s.key) {
            now.push(s.clone());
            if !reported(&s.key) {
                new.push(s.clone());
            }
        }
    }
    let mut gone = Vec::new();
    if let Value::Obj(p) = prev {
        for (k, v) in p {
            if now.iter().any(|n| &n.key == k) {
                continue;
            }
            gone.push(match v {
                Value::Null => Value::Null,
                Value::Obj(_) => v.get("name").cloned().unwrap_or(Value::Null),
                _ => return None,
            });
        }
    }
    Some(Plan {
        all: cur.into_iter().map(|s| s.line).collect(),
        now,
        new,
        gone,
    })
}

/// `x // 0`.
fn alt(v: Option<&Value>) -> Value {
    match v {
        Some(v) if v.truthy() => v.clone(),
        _ => Value::Num("0".into()),
    }
}

/// `.x // ""` where jq goes on to use it as a string: None where it fails.
fn str_or_empty(v: Option<&Value>) -> Option<String> {
    match v {
        None | Some(Value::Null | Value::Bool(false)) => Some(String::new()),
        Some(Value::Str(s)) => Some(s.clone()),
        Some(_) => None,
    }
}

/// jq's `x > 0`.
fn positive(v: &Value) -> bool {
    jq_cmp(v, &Value::Num("0".into())) == Ordering::Greater
}

/// The `ident` of `_SERVE_UNLEDGERED_JQ` for one row.
fn ident(r: &Value) -> Option<Srv> {
    let empty = Value::Obj(Vec::new());
    let r = match r {
        Value::Null => &empty,
        Value::Obj(_) => r,
        _ => return None,
    };
    let d = str_or_empty(r.get("worktree"))?;
    let unit = match r.get("unit") {
        Some(v) if v.truthy() => Some(v),
        _ => None,
    };
    let (key, name) = match unit {
        Some(Value::Str(u)) if u.is_empty() => pid_ident(r, &d)?,
        Some(Value::Str(u)) => (
            format!("unit:{u}"),
            if d.is_empty() {
                u.clone()
            } else {
                format!("{u} in {d}")
            },
        ),
        Some(_) => return None,
        None => pid_ident(r, &d)?,
    };
    let pid = alt(r.get("pid"));
    let mut line = format!("{name} (");
    if positive(&pid) {
        line.push_str(&format!("pid {}, ", pid.interp()));
    }
    line.push_str(&format!(
        "{}MB, {}s)",
        alt(r.get("memory_mb")).interp(),
        alt(r.get("age_seconds")).interp()
    ));
    Some(Srv {
        key,
        name,
        dir: d,
        line,
    })
}

/// A bare pid's key and name: its directory, command name, and its port or
/// else its script.
fn pid_ident(r: &Value, d: &str) -> Option<(String, String)> {
    let command = str_or_empty(r.get("command"))?;
    let words: Vec<&str> = command.split(' ').filter(|w| !w.is_empty()).collect();
    let comm = last_part(words.first().copied().unwrap_or("?"));
    let script = words[1.min(words.len())..]
        .iter()
        .find(|w| !w.starts_with('-'))
        .copied()
        .unwrap_or("");
    let port = alt(r.get("port"));
    let (id, shown) = if positive(&port) {
        let p = port.interp();
        (format!(" port {p}"), format!(" on port {p}"))
    } else if !script.is_empty() {
        (format!(" {script}"), format!(" {}", last_part(script)))
    } else {
        (String::new(), String::new())
    };
    let shown_dir = if d.is_empty() { "?" } else { d };
    Some((
        format!("dir:{d} {comm}{id}"),
        format!("{comm}{shown} in {shown_dir}"),
    ))
}

/// `split("/") | last`.
fn last_part(s: &str) -> &str {
    s.rsplit('/').next().unwrap_or(s)
}

/// jq's `join("; ")`: null as nothing, numbers and booleans as their text;
/// None where jq fails (an array or object).
fn join(vs: &[Value]) -> Option<String> {
    let mut parts = Vec::with_capacity(vs.len());
    for v in vs {
        parts.push(match v {
            Value::Null => String::new(),
            Value::Str(s) => s.clone(),
            Value::Num(_) | Value::Bool(_) => v.compact(),
            Value::Arr(_) | Value::Obj(_) => return None,
        });
    }
    Some(parts.join("; "))
}

/// The set reported now: what was reported and is still here, then each new
/// server - `{name}`, and `{owed}` when another agent was told of it.
fn advance(prev: &Value, plan: &Plan, owners: &[(String, String)]) -> Value {
    let mut next = match prev {
        Value::Obj(p) => Value::Obj(
            p.iter()
                .filter(|(k, _)| plan.now(k).is_some())
                .cloned()
                .collect(),
        ),
        _ => Value::Obj(Vec::new()),
    };
    for s in &plan.new {
        let mut v = Value::obj([("name", Value::str(s.name.clone()))]);
        if let Some((_, o)) = owners.iter().find(|(k, _)| *k == s.key) {
            v.set("owed", Value::str(o.clone()));
        }
        next.set(&s.key, v);
    }
    next
}

/// The notes still owed, one per owner in jq's `group_by(.owner)` order:
/// (owner, keys, lines). None at all where that jq failed (a value in the
/// set that is not an object).
fn owed(next: &Value, plan: &Plan) -> Vec<(String, Vec<String>, String)> {
    let Value::Obj(p) = next else {
        return Vec::new();
    };
    let mut items: Vec<(&Value, &str, &str)> = Vec::new();
    for (k, v) in p {
        let o = match v {
            Value::Null => continue,
            Value::Obj(_) => match v.get("owed") {
                Some(o) if o.truthy() => o,
                _ => continue,
            },
            _ => return Vec::new(),
        };
        if let Some(s) = plan.now(k) {
            items.push((o, k, &s.line));
        }
    }
    items.sort_by(|a, b| jq_cmp(a.0, b.0));
    let mut groups: Vec<(String, Vec<String>, String)> = Vec::new();
    let mut last: Option<&Value> = None;
    for (o, k, line) in items {
        if last.is_some_and(|l| jq_cmp(l, o) == Ordering::Equal) {
            let g = groups.last_mut().expect("a group");
            g.1.push(k.to_string());
            g.2.push_str("; ");
            g.2.push_str(line);
        } else {
            groups.push((o.interp(), vec![k.to_string()], line.to_string()));
        }
        last = Some(o);
    }
    groups
}

fn rank(v: &Value) -> u8 {
    match v {
        Value::Null => 0,
        Value::Bool(false) => 1,
        Value::Bool(true) => 2,
        Value::Num(_) => 3,
        Value::Str(_) => 4,
        Value::Arr(_) => 5,
        Value::Obj(_) => 6,
    }
}

/// jq's total order of values.
fn jq_cmp(a: &Value, b: &Value) -> Ordering {
    match (a, b) {
        (Value::Num(x), Value::Num(y)) => {
            let (x, y) = (
                x.parse::<f64>().unwrap_or(0.0),
                y.parse::<f64>().unwrap_or(0.0),
            );
            x.partial_cmp(&y).unwrap_or(Ordering::Equal)
        }
        (Value::Str(x), Value::Str(y)) => x.as_bytes().cmp(y.as_bytes()),
        (Value::Arr(x), Value::Arr(y)) => {
            for (p, q) in x.iter().zip(y) {
                match jq_cmp(p, q) {
                    Ordering::Equal => {}
                    o => return o,
                }
            }
            x.len().cmp(&y.len())
        }
        (Value::Obj(x), Value::Obj(y)) => {
            let keys = |o: &[(String, Value)]| {
                let mut k: Vec<String> = o.iter().map(|(k, _)| k.clone()).collect();
                k.sort_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
                k
            };
            let (kx, ky) = (keys(x), keys(y));
            let ka: Vec<Value> = kx.iter().cloned().map(Value::Str).collect();
            let kb: Vec<Value> = ky.iter().cloned().map(Value::Str).collect();
            match jq_cmp(&Value::Arr(ka), &Value::Arr(kb)) {
                Ordering::Equal => {}
                o => return o,
            }
            for k in &kx {
                match jq_cmp(
                    a.get(k).unwrap_or(&Value::Null),
                    b.get(k).unwrap_or(&Value::Null),
                ) {
                    Ordering::Equal => {}
                    o => return o,
                }
            }
            Ordering::Equal
        }
        _ => rank(a).cmp(&rank(b)),
    }
}

/// Every number as jq prints it (its decimal literal canonicalised).
fn canon(v: &mut Value) {
    match v {
        Value::Num(n) => *n = jq_num(n),
        Value::Arr(a) => a.iter_mut().for_each(canon),
        Value::Obj(p) => p.iter_mut().for_each(|(_, v)| canon(v)),
        _ => {}
    }
}

/// A JSON number literal as jq 1.7+ prints it: decNumber's scientific
/// string of the literal's coefficient and exponent.
fn jq_num(lit: &str) -> String {
    let (neg, rest) = match lit.strip_prefix('-') {
        Some(r) => (true, r),
        None => (false, lit),
    };
    let (mant, exp) = match rest.find(['e', 'E']) {
        Some(i) => (&rest[..i], rest[i + 1..].parse::<i64>().unwrap_or(0)),
        None => (rest, 0),
    };
    let (int, frac) = mant.split_once('.').unwrap_or((mant, ""));
    let digits = format!("{int}{frac}");
    let exp = exp - frac.len() as i64;
    let trimmed = digits.trim_start_matches('0');
    let coef = if trimmed.is_empty() { "0" } else { trimmed };
    let len = coef.len() as i64;
    let adjusted = exp + len - 1;
    let mut out = String::new();
    if neg {
        out.push('-');
    }
    if exp <= 0 && adjusted >= -6 {
        if exp == 0 {
            out.push_str(coef);
        } else {
            let point = len + exp;
            if point > 0 {
                out.push_str(&coef[..point as usize]);
                out.push('.');
                out.push_str(&coef[point as usize..]);
            } else {
                out.push_str("0.");
                out.extend(std::iter::repeat_n('0', (-point) as usize));
                out.push_str(coef);
            }
        }
    } else {
        out.push_str(&coef[..1]);
        if len > 1 {
            out.push('.');
            out.push_str(&coef[1..]);
        }
        out.push('E');
        out.push(if adjusted >= 0 { '+' } else { '-' });
        out.push_str(&adjusted.abs().to_string());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(s: &str) -> Value {
        let mut v = json::parse(s).unwrap();
        canon(&mut v);
        v
    }

    #[test]
    fn numbers_print_as_jq_prints_them() {
        for (lit, jq) in [
            ("1.0", "1.0"),
            ("1e2", "1E+2"),
            ("1.50", "1.50"),
            ("-0", "-0"),
            ("00", "0"),
            ("100000000000000000001", "100000000000000000001"),
            ("3.0e0", "3.0"),
            ("4000", "4000"),
            ("0.0000001", "1E-7"),
            ("0.001", "0.001"),
        ] {
            assert_eq!(jq_num(lit), jq, "{lit}");
        }
    }

    #[test]
    fn min_age_is_minutes_digits_only() {
        assert_eq!(min_age(None), 900);
        assert_eq!(min_age(Some("")), 900);
        assert_eq!(min_age(Some("abc")), 900);
        assert_eq!(min_age(Some("-1")), 900);
        assert_eq!(min_age(Some("02")), 120);
        assert_eq!(min_age(Some("0")), 0);
    }

    #[test]
    fn identity_by_unit_port_or_script() {
        let s = ident(&p(
            r#"{"unit":"vite-old","pid":7,"memory_mb":240,"age_seconds":40,"worktree":"/srv/old"}"#,
        ))
        .unwrap();
        assert_eq!(
            (s.key.as_str(), s.line.as_str()),
            ("unit:vite-old", "vite-old in /srv/old (pid 7, 240MB, 40s)")
        );
        let s = ident(&p(r#"{"unit":"api","memory_mb":20}"#)).unwrap();
        assert_eq!(
            (s.key.as_str(), s.line.as_str()),
            ("unit:api", "api (20MB, 0s)")
        );
        let s = ident(&p(r#"{"pid":3,"port":5173,"memory_mb":1,"age_seconds":2,"worktree":"/a","command":"/usr/bin/node /x/vite --port 5173"}"#)).unwrap();
        assert_eq!(
            (s.key.as_str(), s.name.as_str()),
            ("dir:/a node port 5173", "node on port 5173 in /a")
        );
        let s = ident(&p(
            r#"{"pid":3,"worktree":"/a","command":"node  --inspect /srv/a.js"}"#,
        ))
        .unwrap();
        assert_eq!(
            (s.key.as_str(), s.name.as_str()),
            ("dir:/a node /srv/a.js", "node a.js in /a")
        );
        let s = ident(&p(r#"{"pid":0,"worktree":"","command":""}"#)).unwrap();
        assert_eq!(
            (s.key.as_str(), s.line.as_str()),
            ("dir: ?", "? in ? (0MB, 0s)")
        );
        assert!(ident(&p(r#"{"unit":5}"#)).is_none());
        assert!(ident(&p(r#"{"command":5}"#)).is_none());
    }

    #[test]
    fn plan_counts_old_enough_or_reported_and_keeps_the_first_of_a_key() {
        let rows = p(r#"[
            {"pid":1,"port":1,"age_seconds":900,"worktree":"/a","command":"node"},
            {"pid":2,"port":1,"age_seconds":5,"worktree":"/a","command":"node"},
            {"pid":3,"port":2,"age_seconds":5,"worktree":"/b","command":"node"},
            {"pid":4,"port":3,"age_seconds":5,"worktree":"/c","command":"node"}]"#);
        let prev =
            p(r#"{"dir:/b node port 2":{"name":"b"},"dir:/z node":{"name":"z"},"dir:/n x":null}"#);
        let pl = plan(&rows, &prev, 900).unwrap();
        assert_eq!(pl.all.len(), 2);
        assert_eq!(pl.now.len(), 2);
        assert_eq!(
            pl.new.iter().map(|s| s.key.as_str()).collect::<Vec<_>>(),
            ["dir:/a node port 1"]
        );
        assert_eq!(join(&pl.gone).unwrap(), "z; ");
        let next = advance(
            &prev,
            &pl,
            &[("dir:/a node port 1".into(), "w x-orch".into())],
        );
        assert_eq!(
            next.compact(),
            r#"{"dir:/b node port 2":{"name":"b"},"dir:/a node port 1":{"name":"node on port 1 in /a","owed":"w x-orch"}}"#
        );
        assert!(plan(&rows, &p(r#"{"k":"s"}"#), 0).is_none());
    }

    #[test]
    fn owed_notes_group_by_owner_in_jq_order() {
        let rows = p(
            r#"[{"pid":1,"port":1,"worktree":"/a","command":"n"},{"pid":2,"port":2,"worktree":"/b","command":"n"},{"pid":3,"port":3,"worktree":"/c","command":"n"}]"#,
        );
        let next = p(
            r#"{"dir:/a n port 1":{"name":"a","owed":"w z"},"dir:/b n port 2":{"name":"b","owed":"w b"},"dir:/c n port 3":{"name":"c","owed":"w z"}}"#,
        );
        let plan = plan(&rows, &next, 0).unwrap();
        let g = owed(&next, &plan);
        assert_eq!(g.len(), 2);
        assert_eq!(g[0].0, "w b");
        assert_eq!(g[1].1, ["dir:/a n port 1", "dir:/c n port 3"]);
        assert_eq!(
            g[1].2,
            "n on port 1 in /a (pid 1, 0MB, 0s); n on port 3 in /c (pid 3, 0MB, 0s)"
        );
        assert!(owed(&p(r#"{"x":1}"#), &plan).is_empty());
    }
}
