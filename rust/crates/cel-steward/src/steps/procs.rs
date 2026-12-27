//! `orphans`, `orphan_servers`, `suite_lock` and `build_daemons` (were
//! lib/steward.sh `_steward_orphans`, `_steward_orphan_servers` with
//! `_steward_server_procs`, `_steward_suite_lock` with its helpers, and
//! `_steward_build_daemons` with its helpers).
//!
//! Through the bridge, because the rules live in other bash: what an orphan
//! is, how one is killed and how a reap is said (`orphans_list`,
//! `_orphans_kill`, `orphans_reaped_line`), who the kernel says holds the
//! suite lock (`suite_lock_live_holder`) and a process's start tick
//! (`_serve_pid_start_in`), who owns a directory (`_serve_owner_preload`,
//! `_serve_dir_owner`), a Java process's main class
//! (`_serve_build_daemon_class`) and the registry. A mailbox name is the
//! inbox's alias rule, called in-process. The /proc reads
//! are native, and of the REAL /proc: these steps kill what they find, so a
//! fixture tree (`CEL_SERVE_PROC_ROOT`) is honoured only under this
//! checkout's own suite ([`proc_root`]).

use super::{blank_fields, done, tab_rows, Step};
use crate::say::warn;
use crate::state::window;
use crate::{End, Tick};
use cel_format::json::{self, Value};
use cel_format::time::epoch_secs;
use cel_gc::sys::readlink_f;
use cel_proc::procfs::{clk_tck, digits, euid, stat_tail, Proc};
use std::collections::HashMap;
use std::ffi::c_int;
use std::io::Write;
use std::path::{Path, PathBuf};

extern "C" {
    fn kill(pid: c_int, sig: c_int) -> c_int;
    fn getuid() -> u32;
}

/// `kill -TERM <pid>`: true when it was sent.
pub(super) fn term(pid: &str) -> bool {
    // SAFETY: kill(2) only sends a signal.
    pid.parse::<c_int>()
        .is_ok_and(|p| p > 0 && unsafe { kill(p, 15) } == 0)
}

/// THE /proc THESE STEPS READ IS THE KERNEL'S. They kill what they find
/// there, so a fixture tree (`CEL_SERVE_PROC_ROOT`) is a test seam: honoured
/// only under this checkout's own suite (decided by ancestry, never by a
/// variable). Anywhere else the variable - left over in a shell, or set by
/// an agent - changes nothing.
fn proc_root() -> PathBuf {
    proc_root_of(
        std::env::var_os("CEL_SERVE_PROC_ROOT"),
        cel_inbox::under_suite,
    )
}

/// The root for a `CEL_SERVE_PROC_ROOT` value; `suite` is asked only when one
/// is set.
fn proc_root_of(var: Option<std::ffi::OsString>, suite: impl FnOnce() -> bool) -> PathBuf {
    match var.filter(|p| !p.is_empty()) {
        Some(p) if suite() => PathBuf::from(p),
        _ => PathBuf::from("/proc"),
    }
}

/// `readlink -f <path>`, empty when it fails.
fn real(p: &Path) -> String {
    readlink_f(&p.to_string_lossy()).unwrap_or_default()
}

/// `getconf CLK_TCK`, else 100.
fn clk() -> i64 {
    clk_tck().unwrap_or(100)
}

/// `[[ $s =~ ^[1-9][0-9]*$ ]]`.
fn pid_like(s: &str) -> bool {
    digits(s) && !s.starts_with('0')
}

/// The first line of a file, when it ends in a newline (`read` fails on a
/// last line without one).
fn first_line(p: &Path) -> Option<String> {
    let b = std::fs::read(p).ok()?;
    let i = b.iter().position(|c| *c == b'\n')?;
    Some(String::from_utf8_lossy(&b[..i]).into_owned())
}

// --- orphans ---------------------------------------------------------------------

pub(crate) fn orphans(t: &mut Tick) -> End {
    done(orphans_(t))
}

/// The orphan rows `orphans_list` writes: six cells, the first two naming the
/// process to end. An empty first cell is not the second cell moved up into it.
fn orphan_rows(rows: &str) -> Vec<Vec<String>> {
    tab_rows(rows, 6)
}

/// THE ORPHANS, ONCE PER TICK, AND ONE LINE ABOUT IT. Unlike the memory sweep,
/// this one ACTS: nothing in the four orphan classes has work to lose. ONE
/// ROLLED-UP LINE, AND ONLY WHEN SOMETHING WENT; ONCE PER BOX (the first
/// workspace's root) AND ONCE PER CHANGE - the mail carries the classes, not
/// the megabytes, which differ every time a fixture is taken.
fn orphans_(t: &mut Tick) -> Step<()> {
    let r = t.ask_quiet(&["orphans_list"])?;
    if !r.ok() || r.out.is_empty() {
        return Ok(());
    }
    let rows = r.out;
    for f in orphan_rows(&rows) {
        if f[0].is_empty() {
            continue;
        }
        if let End::Fail(c) = crate::bridged(t.b.run(&["_orphans_kill", &f[0], &f[1]])) {
            return Err(End::Fail(c));
        }
    }
    let line = t
        .ask(&["cel_bridge_feed", &rows, "orphans_reaped_line"])?
        .out;
    if line.is_empty() {
        return Ok(());
    }
    warn(&line);
    let ws = t.first_ws()?;
    if ws.is_empty() {
        return Ok(());
    }
    t.inbox.raise_on_change(&ws, "orphans", "status", &format!("steward: {} - processes with no owner (reparented watchers, fixtures whose worktree is gone, shells on dead ptys). cel gc --orphans --dry-run shows what a sweep would take.", without_size(&line)));
    Ok(())
}

/// `${line%, * MB}`: the shortest tail ", <anything> MB" taken off.
fn without_size(line: &str) -> &str {
    for (i, _) in line.char_indices().rev() {
        let tail = &line[i..];
        if tail.len() >= 5 && tail.starts_with(", ") && tail[2..].ends_with(" MB") {
            return &line[..i];
        }
    }
    line
}

// --- orphaned test servers -----------------------------------------------------------

pub(crate) fn orphan_servers(t: &mut Tick) -> End {
    done(orphan_servers_(t))
}

/// A pages or dash server of this user (`pgrep -u $(id -u) -f
/// 'tools/(pages|dash)/server\.mjs'`): its pid, age (`ps -o etimes`), port and
/// real cwd.
struct Server {
    pid: String,
    age: i64,
    port: String,
    cwd: String,
}

/// `grep -oE '(--port|PORT=)[ =]?[0-9]+' | grep -oE '[0-9]+$' | head -n1`.
fn port_of(cmd: &str) -> Option<String> {
    let b = cmd.as_bytes();
    let run = |j: usize| {
        b.get(j..)
            .map_or(0, |s| s.iter().take_while(|c| c.is_ascii_digit()).count())
    };
    for i in 0..b.len() {
        let after = if b[i..].starts_with(b"--port") {
            i + 6
        } else if b[i..].starts_with(b"PORT=") {
            i + 5
        } else {
            continue;
        };
        if matches!(b.get(after), Some(b' ' | b'=')) && run(after + 1) > 0 {
            return Some(cmd[after + 1..after + 1 + run(after + 1)].to_string());
        }
        if run(after) > 0 {
            return Some(cmd[after..after + run(after)].to_string());
        }
    }
    None
}

fn servers(proc: &Proc) -> Vec<Server> {
    let Ok(pids) = proc.pids_of(euid()) else {
        return Vec::new();
    };
    let up = proc
        .uptime_word()
        .filter(|u| digits(u))
        .and_then(|u| u.parse::<i64>().ok());
    let mut out = Vec::new();
    for pid in pids {
        let dir = proc.root().join(pid.to_string());
        let Ok(raw) = std::fs::read(dir.join("cmdline")) else {
            continue;
        };
        let cmd = String::from_utf8_lossy(&raw).replace('\0', " ");
        if !cmd.contains("tools/pages/server.mjs") && !cmd.contains("tools/dash/server.mjs") {
            continue;
        }
        let cwd = real(&dir.join("cwd"));
        let start = proc
            .stat_fields(pid)
            .and_then(|f| f.get(19).and_then(|s| s.parse::<i64>().ok()));
        let (Some(up), Some(start)) = (up, start) else {
            continue;
        };
        if cwd.is_empty() {
            continue;
        }
        out.push(Server {
            pid: pid.to_string(),
            age: up - start / clk(),
            port: port_of(&cmd).unwrap_or_else(|| "?".into()),
            cwd,
        });
    }
    out
}

/// The agents whose cwd is the directory or above it (`[.result.agents[]? |
/// select((.cwd // "") == $d or (($d + "/") | startswith((.cwd // "\u0000")
/// + "/")))] | length`); where jq would fail, none.
fn live(agents: &[Value], d: &str) -> usize {
    let mut n = 0;
    for a in agents {
        let c = match a {
            Value::Obj(_) => a.get("cwd").cloned().unwrap_or(Value::Null),
            Value::Null => Value::Null,
            _ => return 0,
        };
        let (eq, under) = match &c {
            Value::Null | Value::Bool(false) => (d.is_empty(), false),
            Value::Str(s) => (s == d, format!("{d}/").starts_with(&format!("{s}/"))),
            _ => return 0,
        };
        if eq || under {
            n += 1;
        }
    }
    n
}

/// ORPHANED TEST SERVERS HAVE NO OWNER TO NOTICE THEM. A server booted by a
/// suite inside a gate run that was killed mid-flight outlives it, and may
/// hold an inherited ledger lock. Only worktrees: the servers under CEL_ROOT
/// are this box's own services. A worktree with a live agent still owns its
/// servers, whatever their age. An unreadable roster reaps nothing.
fn orphan_servers_(t: &mut Tick) -> Step<()> {
    let agents = match json::parse(&t.agents) {
        Ok(v) => match v.get("result").and_then(|r| r.get("agents")) {
            Some(Value::Arr(a)) => a.clone(),
            _ => return Ok(()),
        },
        Err(_) => return Ok(()),
    };
    let root = std::env::var("CEL_WORKTREE_ROOT")
        .ok()
        .filter(|r| !r.is_empty())
        .unwrap_or_else(|| {
            format!(
                "{}/.herdr/worktrees",
                std::env::var("HOME").unwrap_or_default()
            )
        });
    for s in servers(&Proc::new(proc_root())) {
        if !s.cwd.starts_with(&format!("{root}/")) || live(&agents, &s.cwd) > 0 {
            continue;
        }
        let min = s.age / 60;
        let (pid, port, cwd) = (&s.pid, &s.port, &s.cwd);
        if s.age < 3600 {
            warn(&format!("orphaned test server pid {pid} (port {port}, {min}m old) in {cwd} - its worktree has no agent"));
        } else if term(pid) {
            warn(&format!("reaped orphaned test server pid {pid} (port {port}, {min}m old) in {cwd} - its worktree has no agent"));
        } else {
            warn(&format!("orphaned test server pid {pid} (port {port}) in {cwd} would not die - kill it by hand"));
        }
    }
    Ok(())
}

// --- the suite lock -------------------------------------------------------------------

/// THE QUEUE IS VISIBLE OR IT IS A HANG. The suite takes a box-wide lock
/// (tests/run.sh), so a gate queued behind another suite looks, from outside,
/// exactly like one that died. The steward watches the lock itself: held far
/// longer than any suite takes, root is told who has it and for how long. It
/// NEVER kills it.
pub(crate) fn suite_lock(t: &mut Tick) -> End {
    done(suite_lock_(t))
}

fn suite_lock_path() -> String {
    let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    if let Some(p) = var("CEL_SUITE_LOCK") {
        return p;
    }
    if let Some(d) = var("XDG_RUNTIME_DIR").filter(|d| Path::new(d).is_dir()) {
        return format!("{d}/cel-suite.lock");
    }
    // SAFETY: getuid cannot fail.
    let uid = unsafe { getuid() };
    format!(
        "{}/cel-suite-{uid}.lock",
        var("TMPDIR").unwrap_or_else(|| "/tmp".into())
    )
}

/// `flock -n <path> -c true`: the lock could be had.
fn free(path: &str) -> bool {
    std::fs::File::open(path).is_ok_and(|f| cel_format::lock::try_lock(&f).unwrap_or(false))
}

/// The holder record's lines, as `while IFS='=' read -r k v` reads them.
fn record(path: &str) -> Option<HashMap<String, String>> {
    let b = std::fs::read(path).ok()?;
    let text = String::from_utf8_lossy(&b);
    let mut lines: Vec<&str> = text.split('\n').collect();
    lines.pop();
    Some(
        lines
            .into_iter()
            .map(|l| {
                let (k, v) = l.split_once('=').unwrap_or((l, ""));
                (k.to_string(), v.to_string())
            })
            .collect(),
    )
}

/// A RECORD WHOSE RUN IS GONE NAMES NOBODY, EVER AGAIN: its pid no longer
/// exists, or now belongs to a process with another start time. Dropped,
/// held lock or not - unless a run has just written its own over it.
fn prune(t: &mut Tick, rec: &str, proc: &Path) -> Step<()> {
    let Some(m) = record(rec) else { return Ok(()) };
    let get = |k: &str| m.get(k).cloned().unwrap_or_default();
    let (rpid, rstart) = (get("pid"), get("start"));
    if !pid_like(&rpid) {
        return Ok(());
    }
    if std::fs::File::open(proc.join(&rpid).join("stat")).is_ok() {
        let p = proc.to_string_lossy().into_owned();
        if rstart.is_empty() || t.ask(&["_serve_pid_start_in", &p, &rpid])?.out == rstart {
            return Ok(());
        }
    }
    let first = std::fs::read(rec)
        .map(|b| {
            let s = String::from_utf8_lossy(&b).into_owned();
            s.split('\n').next().unwrap_or("").to_string()
        })
        .unwrap_or_default();
    if first == format!("pid={rpid}") {
        let _ = std::fs::remove_file(rec);
    }
    Ok(())
}

/// The epoch second a process started: <proc>/stat's boot time and its
/// start tick; None when either is not a number.
fn ticks_epoch(proc: &Path, start: &str) -> Option<i64> {
    let text = std::fs::read_to_string(proc.join("stat")).ok()?;
    let btime = text.lines().find_map(|l| {
        let (k, v) = l.split_once([' ', '\t'])?;
        (k == "btime").then(|| v.trim_matches([' ', '\t']))
    })?;
    if !digits(btime) || !digits(start) {
        return None;
    }
    Some(btime.parse::<i64>().ok()? + start.parse::<i64>().ok()? / clk())
}

/// WHEN THE HOLD BEGAN. The kernel says when the holder STARTED, which is
/// when it took the lock unless it queued first. So the steward keeps what it
/// saw last tick, "<pid:start|-|?> <since> <looked>": the same holder keeps
/// its since; one that had already started when the steward last looked and
/// saw it not holding is dated from now; any other from its start.
fn held_since(seen: &Path, key: &str, start: Option<i64>, now: i64) -> i64 {
    let line = std::fs::read_to_string(seen)
        .map(|s| s.split('\n').next().unwrap_or("").to_string())
        .unwrap_or_default();
    let f = blank_fields(&line, 3);
    let num = |s: &str| digits(s).then(|| s.parse::<i64>().ok()).flatten();
    let since = match num(&f[1]) {
        Some(s) if f[0] == key => s,
        _ => match start {
            Some(st) if !num(&f[2]).is_some_and(|pl| pl >= st) => st,
            _ => now,
        },
    };
    let _ = std::fs::write(seen, format!("{key} {since} {now}\n"));
    since
}

/// The holder's mailbox lives in its own workspace: the one its launch named,
/// if this box knows it, else the registered workspace its checkout is under.
fn holder_ws(t: &mut Tick, named: &str, wt: &str) -> Step<String> {
    if !named.is_empty() && !t.ask_quiet(&["registry_path", named])?.out.is_empty() {
        return Ok(named.to_string());
    }
    if wt.is_empty() {
        return Ok(String::new());
    }
    for ws in t.registry_names()? {
        let r = t.ask_quiet(&["registry_path", &ws])?;
        if !r.ok() || r.out.is_empty() {
            continue;
        }
        let p = r.out.strip_suffix('/').unwrap_or(&r.out);
        if format!("{wt}/").starts_with(&format!("{p}/")) {
            return Ok(ws);
        }
    }
    Ok(String::new())
}

/// AN EMPTY MARKER is one an older steward left after telling root in every
/// workspace: it becomes those recipients, so their items come down where
/// they were raised.
fn marker_expand(t: &mut Tick, m: &Path) -> Step<()> {
    if !std::fs::metadata(m).is_ok_and(|x| x.is_file() && x.len() == 0) {
        return Ok(());
    }
    let text: String = t
        .registry_names()?
        .iter()
        .map(|ws| format!("{ws}\troot\n"))
        .collect();
    let _ = std::fs::write(m, text);
    Ok(())
}

/// `${s:0:n}`.
fn cap(s: &str, n: usize) -> String {
    s.chars().take(n).collect()
}

/// WHO HOLDS IT IS THE KERNEL'S ANSWER, NOT THE FILE'S (2026-11-19: the
/// file's pid was long gone while another tool's `flock <lockfile> bun
/// test` held it): the pid and start tick of the process the kernel names
/// (`?` and nothing when it names none), and when that process started.
fn live_holder(t: &mut Tick, path: &str, proc: &Path) -> Step<(String, String, Option<i64>)> {
    let ps = proc.to_string_lossy().into_owned();
    let r = t.ask(&["suite_lock_live_holder", path, &ps])?;
    if !r.ok() {
        return Ok(("?".to_string(), String::new(), None));
    }
    let live = r.out.as_str();
    let pid = live.split_once(' ').map_or(live, |p| p.0).to_string();
    let start = live.split_once(' ').map_or(live, |p| p.1).to_string();
    let sepoch = ticks_epoch(proc, &start);
    Ok((pid, start, sepoch))
}

/// The holder record (tests/run.sh writes it beside the lock) when it is
/// this live holder's: its pid and start tick are the kernel's.
fn holder_record(rec: &str, pid: &str, start: &str) -> Option<HashMap<String, String>> {
    (pid != "?").then(|| record(rec)).flatten().filter(|m| {
        m.get("pid").map(String::as_str) == Some(pid)
            && m.get("start").is_some_and(|s| !s.is_empty() && s == start)
    })
}

/// THE SUITE LOCK, WHILE A RUN ONE OF <who> STARTED STILL HOLDS IT (the
/// dead-agents step: an agent's test run outlives the agent, and every other
/// gate on the box queues behind a lock nobody is waiting on). The live
/// holder's own record names the mailbox that started the run. A sentence
/// naming the lock, the process and the run; None when the lock is free, the
/// kernel names no holder, or the holder is not theirs.
pub(crate) fn suite_lock_of(t: &mut Tick, who: &[&str]) -> Step<Option<String>> {
    let path = suite_lock_path();
    if path == "none" || !Path::new(&path).is_file() || free(&path) {
        return Ok(None);
    }
    let proc = proc_root();
    let (pid, start, _) = live_holder(t, &path, &proc)?;
    let Some(m) = holder_record(&format!("{path}.holder"), &pid, &start) else {
        return Ok(None);
    };
    let get = |k: &str, d: &str| {
        m.get(k)
            .filter(|v| !v.is_empty())
            .cloned()
            .unwrap_or_else(|| d.into())
    };
    if !who.contains(&get("agent", "").as_str()) {
        return Ok(None);
    }
    Ok(Some(format!(
        "It still holds the suite lock ({path}): pid {pid}, a test run it started in {} (running {}), outlived it, and every other test run on this box queues behind that process until it ends.",
        cap(&get("worktree", "an unknown checkout"), 200),
        cap(&get("files", "all"), 200)
    )))
}

fn suite_lock_(t: &mut Tick) -> Step<()> {
    let path = suite_lock_path();
    if path == "none" {
        return Ok(());
    }
    let proc = proc_root();
    let now = epoch_secs();
    let beside = |s: &str| {
        let mut p = t.state.path().as_os_str().to_owned();
        p.push(s);
        PathBuf::from(p)
    };
    let (raised, seen) = (beside(".suite-lock"), beside(".suite-holder"));
    let rec = format!("{path}.holder");
    prune(t, &rec, &proc)?;

    // Free, or gone: whatever was said about it is no longer true (the file
    // surviving an unheld lock is normal - the descriptor holds it, not the
    // file). The clear goes to whoever was told, one line each.
    if !Path::new(&path).is_file() || free(&path) {
        let _ = std::fs::write(&seen, format!("- - {now}\n"));
        if !raised.is_file() {
            return Ok(());
        }
        marker_expand(t, &raised)?;
        let text = std::fs::read_to_string(&raised).unwrap_or_default();
        for f in tab_rows(&text, 2) {
            if f[0].is_empty() || f[1].is_empty() {
                continue;
            }
            t.inbox.clear(
                &f[0],
                "suite-lock",
                "the suite lock is free again - gates are no longer queued",
                &f[1],
            );
        }
        let _ = std::fs::remove_file(&raised);
        return Ok(());
    }

    // Who holds it is the kernel's answer (live_holder), dated from its
    // start or from first sight.
    let (pid, start, sepoch) = live_holder(t, &path, &proc)?;
    let key = if start.is_empty() {
        pid.clone()
    } else {
        format!("{pid}:{start}")
    };
    let mut since = held_since(&seen, &key, sepoch, now);

    // Whose run, where and doing what, from the holder record when it is this
    // holder's - and since when, in its own word: a run queues before it holds.
    let held = holder_record(&rec, &pid, &start);
    if let Some(m) = &held {
        if let Some(rs) = m
            .get("since")
            .filter(|s| digits(s))
            .and_then(|s| s.parse::<i64>().ok())
        {
            if rs <= now {
                since = rs;
            }
        }
    }
    let age = now - since;
    let warn_at = std::env::var("CEL_SUITE_HOLD_WARN_SECS")
        .ok()
        .filter(|v| !v.is_empty())
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(1800);
    if age < warn_at {
        return Ok(());
    }
    let (mut agent, mut ows) = (String::new(), String::new());
    let msg = if let Some(m) = &held {
        // The record is the holder's own words: each field is capped.
        let or = |k: &str, d: &str| {
            m.get(k)
                .filter(|v| !v.is_empty())
                .cloned()
                .unwrap_or_else(|| d.into())
        };
        agent = or("agent", "");
        let who = if agent.is_empty() {
            format!("pid {pid}")
        } else {
            format!("{agent} (pid {pid})")
        };
        let (wt, files) = (or("worktree", "unknown"), or("files", "all"));
        if !agent.is_empty() {
            ows = holder_ws(t, &or("workspace", ""), &wt)?;
        }
        format!("steward: suite lock held {}m by {who} in worktree {}, running {} - every other gate on this box is queued behind it. Nothing has been killed; check whether that run is still making progress.", age / 60, cap(&wt, 200), cap(&files, 200))
    } else if pid != "?" {
        // Not a run this plane started: named by its pid, command and
        // directory, and told to whoever owns that directory as well as root.
        let d = proc.join(&pid);
        let cwd = real(&d.join("cwd"));
        let mut cmd = std::fs::read(d.join("cmdline"))
            .map(|b| String::from_utf8_lossy(&b).replace(['\0', '\n'], " "))
            .unwrap_or_default();
        if cmd.ends_with(' ') {
            cmd.pop();
        }
        if cmd.is_empty() {
            cmd = first_line(&d.join("comm")).unwrap_or_else(|| "?".into());
        }
        if !cwd.is_empty() {
            let owner = t.ask(&["_serve_dir_owner", &cwd])?.out;
            if !owner.is_empty() && !owner.ends_with(" outside") {
                let (w, a) = owner.split_once(' ').unwrap_or((&owner, &owner));
                ows = w.to_string();
                agent = a.to_string();
            }
        }
        let wh = if cwd.is_empty() { "unknown" } else { &cwd };
        format!("steward: suite lock held {}m by pid {pid} ({}) in {} - no tests/run.sh holder record - every other gate on this box is queued behind it. Nothing has been killed; check whether that run is still making progress.", age / 60, cap(&cmd, 120), cap(wh, 200))
    } else {
        format!("steward: suite lock held {}m by a process the kernel does not name (no /proc/locks or fdinfo entry holds {path}) - every other gate on this box is queued behind it. Nothing has been killed.", age / 60)
    };
    warn(&msg);
    // Once per window, not once per tick: a suite that will take an hour is
    // still there in five minutes.
    if !t.state.due("suite-lock", window()) {
        return Ok(());
    }
    // The lock is the box's: root hears it once, in the first workspace, and
    // the holder in its own mailbox. Recipients accumulate until it is free:
    // a later holder must not forget the mailbox the first was told in.
    let first = t.first_ws()?;
    let mut tell: Vec<String> = Vec::new();
    if !first.is_empty() {
        tell.push(format!("{first}\troot"));
    }
    if !ows.is_empty() {
        let line = format!("{ows}\t{}", cel_inbox::alias_norm(&agent));
        if tell.first().map_or("", String::as_str) != line {
            tell.push(line);
        }
    }
    marker_expand(t, &raised)?;
    let mut have = std::fs::read_to_string(&raised).unwrap_or_default();
    let mut add = String::new();
    for l in &tell {
        if !have.lines().any(|h| h == l) {
            add.push_str(l);
            add.push('\n');
            have.push_str(l);
            have.push('\n');
        }
    }
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&raised)
    {
        let _ = f.write_all(add.as_bytes());
    }
    for l in &tell {
        let (ws, to) = l.split_once('\t').unwrap_or((l, l));
        t.inbox.raise_to(ws, to, "suite-lock", "status", &msg);
    }
    Ok(())
}

// --- idle build-tool daemons --------------------------------------------------------

/// A Gradle daemon or Kotlin compile daemon (by main class) holds hundreds of
/// MB long after its build. One is IDLE when it has no live child other than
/// another such daemon, its CPU time grew by less than
/// CEL_BUILD_DAEMON_IDLE_CPU_SECONDS (default 2) since the previous tick, and
/// it has been alive more than CEL_BUILD_DAEMON_IDLE_MIN minutes (default
/// 30); the first tick that sees one says nothing of it. Reported ONCE per
/// pid+start to its owner: the CEL_INBOX_ME of the nearest ancestor that
/// carries one, else its own, else the agent whose directory it (or its
/// gradlew ancestor's project) runs in, else root. Nothing is stopped. A send
/// to the owner that fails goes to root instead, once; when root's fails too
/// it is offered again next tick. State, one line per live daemon:
/// `<pid>:<start-ticks> <cpu-ticks> <seen-uptime> <idle-since-uptime|-> <reported 0|1>`.
pub(crate) fn build_daemons(t: &mut Tick) -> End {
    done(build_daemons_(t))
}

struct Daemon {
    pid: String,
    kind: &'static str,
    cpu: i64,
    start: i64,
}

/// A whole-number setting, else its default.
fn setting(var: &str, default: i64) -> i64 {
    std::env::var(var)
        .ok()
        .filter(|v| digits(v))
        .and_then(|v| v.parse().ok())
        .unwrap_or(default)
}

/// A process's CEL_INBOX_ME; nothing else of the environ is kept. A value
/// that is not a mailbox name ends the search.
fn inbox_me_of(dir: &Path) -> Option<String> {
    let b = std::fs::read(dir.join("environ")).ok()?;
    let v = b
        .split(|c| *c == 0)
        .find_map(|e| e.strip_prefix(b"CEL_INBOX_ME="))?;
    let ok = v.first().is_some_and(u8::is_ascii_alphanumeric)
        && v.iter()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'-'));
    ok.then(|| String::from_utf8_lossy(v).into_owned())
}

/// The project a gradlew process runs for: its cwd when it runs the wrapper
/// class or `gradlew`, else the directory of the gradlew its script or an
/// interpreter's first argument names - never a later word.
fn gradlew_dir(dir: &Path) -> Option<String> {
    let cwd = real(&dir.join("cwd"));
    if cwd.is_empty() {
        return None;
    }
    let b = std::fs::read(dir.join("cmdline")).ok()?;
    let b = b.strip_suffix(b"\0").unwrap_or(&b);
    if b.is_empty() {
        return None;
    }
    for (n, a) in b.split(|c| *c == 0).enumerate() {
        let a = String::from_utf8_lossy(a);
        if a == "org.gradle.wrapper.GradleWrapperMain" || (n < 2 && a == "gradlew") {
            return Some(cwd);
        }
        if n >= 2 {
            continue;
        }
        let d = if a.starts_with('/') && a.len() >= 9 && a.ends_with("/gradlew") {
            a[..a.len() - 8].to_string()
        } else if let Some(p) = a.strip_suffix("/gradlew") {
            format!("{cwd}/{p}")
        } else {
            continue;
        };
        return Some(readlink_f(&d).unwrap_or(d));
    }
    None
}

fn build_daemons_(t: &mut Tick) -> Step<()> {
    let proc = Proc::new(proc_root());
    let Some(up) = proc
        .uptime_word()
        .filter(|u| digits(u))
        .and_then(|u| u.parse::<i64>().ok())
    else {
        return Ok(());
    };
    let clk = clk();
    let min = setting("CEL_BUILD_DAEMON_IDLE_MIN", 30);
    let cpu_s = setting("CEL_BUILD_DAEMON_IDLE_CPU_SECONDS", 2);
    let mut file = t.state.path().as_os_str().to_owned();
    file.push(".build-daemons");
    let file = PathBuf::from(file);

    // One pass over <proc>/[0-9]*: every process's parent and live children;
    // cmdline only for a `java` (stat's comm), the daemons by main class.
    let mut names: Vec<String> = std::fs::read_dir(proc.root())
        .map(|rd| {
            rd.filter_map(|e| e.ok()?.file_name().into_string().ok())
                .filter(|n| n.starts_with(|c: char| c.is_ascii_digit()))
                .collect()
        })
        .unwrap_or_default();
    names.sort();
    let mut ppid_of: HashMap<String, String> = HashMap::new();
    let mut kids: HashMap<String, Vec<String>> = HashMap::new();
    let mut kind_of: HashMap<String, &'static str> = HashMap::new();
    let mut daemons: Vec<Daemon> = Vec::new();
    for pid in names.into_iter().filter(|p| pid_like(p)) {
        let d = proc.root().join(&pid);
        let Some(line) = first_line(&d.join("stat")) else {
            continue;
        };
        let comm = line.split_once('(').map_or(line.as_str(), |p| p.1);
        let comm = comm.rfind(')').map_or(comm, |i| &comm[..i]);
        let Some(f) = stat_tail(&line) else { continue };
        if f.len() < 20 || ![1, 11, 12, 19].iter().all(|i| digits(&f[*i])) {
            continue;
        }
        ppid_of.insert(pid.clone(), f[1].clone());
        if !matches!(f[0].as_str(), "Z" | "X" | "x") {
            kids.entry(f[1].clone()).or_default().push(pid.clone());
        }
        if comm != "java" {
            continue;
        }
        let a0 = std::fs::read(d.join("cmdline"))
            .map(|b| {
                String::from_utf8_lossy(b.split(|c| *c == 0).next().unwrap_or(&[])).into_owned()
            })
            .unwrap_or_default();
        if a0.rsplit('/').next() != Some("java") {
            continue;
        }
        let r = t.ask(&["_serve_build_daemon_class", &pid, ""])?;
        let kind = match (r.ok(), r.out.as_str()) {
            (true, "org.gradle.launcher.daemon.bootstrap.GradleDaemon") => "Gradle",
            (true, "org.jetbrains.kotlin.daemon.KotlinCompileDaemon") => "Kotlin",
            _ => continue,
        };
        kind_of.insert(pid.clone(), kind);
        let n = |s: &str| s.parse::<i64>().unwrap_or(0);
        daemons.push(Daemon {
            cpu: n(&f[11]) + n(&f[12]),
            start: n(&f[19]),
            pid,
            kind,
        });
    }

    // What the last tick saw of each: cpu, first seen, idle since, reported.
    let mut prev: HashMap<String, Vec<String>> = HashMap::new();
    for l in std::fs::read_to_string(&file).unwrap_or_default().lines() {
        let f = blank_fields(l, 5);
        let key_ok = f[0]
            .split_once(':')
            .is_some_and(|(a, b)| digits(a) && digits(b));
        if key_ok && digits(&f[1]) && digits(&f[2]) {
            prev.insert(f[0].clone(), f[1..].to_vec());
        }
    }
    let mut out = String::new();
    let mut preloaded = false;
    for d in &daemons {
        let key = format!("{}:{}", d.pid, d.start);
        let p = prev.get(&key);
        let (mut since, mut idle) = ("-".to_string(), false);
        let mut rep = p.is_some_and(|p| p[3] == "1");
        // a live child is a build in progress - unless it is itself a daemon
        // (a Gradle daemon starts the Kotlin daemon as its child)
        let busy = kids
            .get(&d.pid)
            .is_some_and(|k| k.iter().any(|kid| !kind_of.contains_key(kid)));
        if let Some(p) = p {
            if !busy && d.cpu - p[0].parse::<i64>().unwrap_or(0) < cpu_s * clk {
                idle = true;
                since = if digits(&p[2]) {
                    p[2].clone()
                } else {
                    p[1].clone()
                };
            }
        }
        if idle && !rep && up - d.start / clk > min * 60 {
            // this tick's repos and common dirs, read once, not per report
            if !preloaded {
                if let End::Fail(c) = crate::bridged(t.b.run(&["_serve_owner_preload"])) {
                    return Err(End::Fail(c));
                }
                preloaded = true;
            }
            let idle_min = (up - since.parse::<i64>().unwrap_or(0)) / 60;
            rep = report(t, &proc, &ppid_of, d, idle_min)?;
        }
        out.push_str(&format!("{key} {} {up} {since} {}\n", d.cpu, u8::from(rep)));
    }
    if out.is_empty() && !std::fs::metadata(&file).is_ok_and(|m| m.len() > 0) {
        return Ok(());
    }
    let (Some(dir), Some(base)) = (file.parent(), file.file_name()) else {
        return Ok(());
    };
    if std::fs::create_dir_all(dir).is_err() {
        return Ok(());
    }
    if let Ok((tmp, mut f)) = crate::state::mktemp(dir, &base.to_string_lossy()) {
        if f.write_all(out.as_bytes()).is_err() || std::fs::rename(&tmp, &file).is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
    }
    Ok(())
}

/// `"<ws> <mailbox>"` from `_serve_dir_owner`, or None when it named nobody
/// or the directory is outside every workspace.
fn owner_of(t: &mut Tick, dir: &str) -> Step<Option<(String, String)>> {
    let owner = t.ask(&["_serve_dir_owner", dir])?.out;
    if owner.is_empty() || owner.ends_with(" outside") {
        return Ok(None);
    }
    let (w, m) = owner.split_once(' ').unwrap_or((&owner, &owner));
    Ok(Some((w.to_string(), m.to_string())))
}

/// One idle daemon's note to its owner; true when someone was told.
fn report(
    t: &mut Tick,
    proc: &Proc,
    ppid_of: &HashMap<String, String>,
    d: &Daemon,
    idle: i64,
) -> Step<bool> {
    let root_ws = t.first_ws()?;
    if root_ws.is_empty() {
        return Ok(false);
    }
    let at = |p: &str| proc.root().join(p);
    let cwd = Some(real(&at(&d.pid).join("cwd")))
        .filter(|c| !c.is_empty())
        .unwrap_or_else(|| "?".into());
    let rss = std::fs::read_to_string(at(&d.pid).join("status"))
        .ok()
        .and_then(|s| {
            s.lines().find_map(|l| {
                let mut w = l.split_whitespace();
                (w.next() == Some("VmRSS:"))
                    .then(|| w.next().filter(|v| digits(v))?.parse::<i64>().ok())
                    .flatten()
            })
        })
        .map_or(0, |kb| kb / 1024);
    let gradle = d.kind == "Gradle";
    let (mut me, mut holder, mut project) = (String::new(), String::new(), String::new());
    let mut p = ppid_of.get(&d.pid).cloned().unwrap_or_default();
    let mut n = 0;
    while digits(&p) && p.parse::<i64>().is_ok_and(|v| v > 1) && n < 64 {
        n += 1;
        if me.is_empty() {
            if let Some(m) = inbox_me_of(&at(&p)) {
                (me, holder) = (m, p.clone());
            }
        }
        if gradle && project.is_empty() {
            project = gradlew_dir(&at(&p)).unwrap_or_default();
        }
        if !me.is_empty() && (!gradle || !project.is_empty()) {
            break;
        }
        p = ppid_of.get(&p).cloned().unwrap_or_default();
    }
    if me.is_empty() {
        if let Some(m) = inbox_me_of(&at(&d.pid)) {
            (me, holder) = (m, d.pid.clone());
        }
    }
    let (ws, mbox) = if !me.is_empty() {
        // the mailbox's workspace: the one the holder (or the project) is in
        let dir = if project.is_empty() {
            real(&at(&holder).join("cwd"))
        } else {
            project.clone()
        };
        let ws = owner_of(t, &dir)?.map_or_else(|| root_ws.clone(), |o| o.0);
        (ws, me)
    } else {
        let dir = if project.is_empty() { &cwd } else { &project };
        owner_of(t, dir)?.unwrap_or_else(|| (root_ws.clone(), "root".into()))
    };
    let check = format!(
        "kill {} (check it is still a GradleDaemon / KotlinCompileDaemon first)",
        d.pid
    );
    let how = if gradle {
        let p = if project.is_empty() {
            "its project"
        } else {
            &project
        };
        format!("./gradlew --stop in {p} or {check}")
    } else {
        check
    };
    let msg = format!(
        "steward: idle {} daemon pid {}, {rss} MB, idle {idle} min, cwd {cwd}: stop it with {how}. Nothing was stopped.",
        d.kind, d.pid
    );
    // one item per daemon: a shared fingerprint would fold a second idle
    // daemon into the first's open item
    let fp = format!("idle-build-daemon-{}-{}", d.pid, d.start);
    if t.inbox.send(&ws, &mbox, "status", &fp, &msg) {
        return Ok(true);
    }
    // a mailbox that does not exist would refuse every tick forever: root is
    // told once instead, and that is the report
    let to_root = format!("{msg} (Not delivered to {mbox}, so sent to root.)");
    if mbox != "root" && t.inbox.send(&root_ws, "root", "status", &fp, &to_root) {
        return Ok(true);
    }
    warn(&format!(
        "idle {} daemon pid {}: note not delivered to {mbox} ({ws}) or root - retried next tick",
        d.kind, d.pid
    ));
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    // These steps kill what they find: a fixture /proc is the suite's alone.
    // Outside it CEL_SERVE_PROC_ROOT changes nothing - the orphan servers
    // are looked for, and reaped, in the kernel's /proc.
    #[test]
    fn a_fixture_proc_counts_only_under_the_suite() {
        let fx = || Some(std::ffi::OsString::from("/tmp/fixture-proc"));
        assert_eq!(proc_root_of(fx(), || false), PathBuf::from("/proc"));
        assert_eq!(
            proc_root_of(fx(), || true),
            PathBuf::from("/tmp/fixture-proc")
        );
        assert_eq!(
            proc_root_of(Some("".into()), || true),
            PathBuf::from("/proc")
        );
        assert_eq!(
            proc_root_of(None, || unreachable!("asked without a fixture")),
            PathBuf::from("/proc")
        );
    }

    #[test]
    fn the_size_comes_off_the_shortest_tail() {
        assert_eq!(
            without_size("reaped 6 orphans (2 watchers, 3 fixtures, 1 shell), 410 MB"),
            "reaped 6 orphans (2 watchers, 3 fixtures, 1 shell)"
        );
        assert_eq!(without_size("no size here"), "no size here");
    }

    #[test]
    fn a_port_is_read_as_grep_read_it() {
        let p = |s: &str| port_of(s);
        assert_eq!(
            p("node tools/pages/server.mjs --port 7780 "),
            Some("7780".into())
        );
        assert_eq!(
            p("PORT=7770 node tools/dash/server.mjs "),
            Some("7770".into())
        );
        assert_eq!(p("node --port=81 x --port 82"), Some("81".into()));
        assert_eq!(p("node --portal 5 é tools/dash/server.mjs"), None);
    }

    #[test]
    fn a_live_agent_owns_its_directory_and_below_and_a_bad_roster_owns_nothing() {
        let arr = |s: &str| match json::parse(s).unwrap() {
            Value::Arr(a) => a,
            _ => unreachable!(),
        };
        let a = arr(r#"[{"cwd":"/w/a"},{"cwd":null},{}]"#);
        assert_eq!(live(&a, "/w/a"), 1);
        assert_eq!(live(&a, "/w/a/sub"), 1);
        assert_eq!(live(&a, "/w/ab"), 0);
        assert_eq!(live(&arr(r#"[{"cwd":"/w/a"},{"cwd":3}]"#), "/w/a"), 0);
    }

    #[test]
    fn a_gradlew_project_is_its_script_s_directory() {
        let d = std::env::temp_dir().join(format!("cel-steward-gradlew-{}", std::process::id()));
        std::fs::create_dir_all(d.join("proj/sub")).unwrap();
        let _ = std::fs::remove_file(d.join("cwd"));
        std::os::unix::fs::symlink(d.join("proj"), d.join("cwd")).unwrap();
        let proj = real(&d.join("proj"));
        let with = |argv: &str| {
            std::fs::write(d.join("cmdline"), argv).unwrap();
            gradlew_dir(&d)
        };
        assert_eq!(with("bash\0./gradlew\0build\0"), Some(proj.clone()));
        assert_eq!(with("gradlew\0build\0"), Some(proj.clone()));
        assert_eq!(with("bash\0sub/gradlew\0"), Some(format!("{proj}/sub")));
        assert_eq!(
            with("java\0-cp\0x\0org.gradle.wrapper.GradleWrapperMain\0"),
            Some(proj.clone())
        );
        assert_eq!(with("bash\0-c\0other/gradlew\0"), None);
        std::fs::remove_dir_all(&d).unwrap();
    }

    // An orphan row with no first cell must not hand the second cell to the kill.
    #[test]
    fn an_orphan_row_with_no_first_cell_does_not_move_the_second_up() {
        let rows = orphan_rows("\tws-1\tproc\tdetail\t12\twhy");
        assert_eq!(rows[0][0], "");
        assert_eq!(rows[0][1], "ws-1");
    }
}
