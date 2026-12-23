//! WHOSE PROCESS IS THIS, AND MAY IT GO. The process identity every removal
//! asks first (a worktree with an agent in it goes only when each agent there
//! is one of ours, settled), and the idle agents `cel gc --reap` stops. Both
//! decide what is signalled, so each check is exact and fails closed: an
//! unreadable file, a roster that does not say, a process that is not the
//! root of its pane's foreground group is never ours.
//!
//! IDENTITY (`identity`) is proven only for a reviewer runtime launched with a
//! plane role file: its launch environment (`CEL_ROLE_FILE` and
//! `CEL_WORKSPACE`, fixed at exec, so a runtime that rewrites its own argv -
//! pi sets process.title - keeps them), else, for a runtime launched before
//! those variables, the role-file flag in its argv. cwd or comm alone proves
//! nothing, and an orchestrator is deliberately never identified. Herdr's own
//! roster row (one, idle or done, with a session) and its current foreground
//! group (this pid its root) bind it to a pane; the group may also hold the
//! helpers the runtime declares (agents.yaml `owned_children`) as its own
//! direct children, born after it, in its pane, each exactly the declared
//! path under $HOME - anything else there (a preview, a test run, a tool's
//! child) is a veto, never "any child".
//!
//! THE IDLE REAP (`reap`) stops an identified agent only after it was SEEN
//! idle, with the same identity, for the hours asked: the first sighting
//! starts a clock (gc-idle.json, kept per boot), and a working, resumed,
//! replaced, unobserved or unknown agent loses it. Right before a signal the
//! roster is read again and the identity must be the same. A runtime that
//! declares `signal: int` (pi ignores SIGTERM) gets SIGINT, then CEL_GC_GRACE
//! seconds, then SIGTERM, then it is reported and kept. Never SIGKILL: a
//! worker holding an unfinished commit is worth more than a tidy process
//! list.
//!
//! The rules other libraries own are asked through the bridge (registry_path,
//! the agents.yaml readers, cel_agent_list) - [`Live`]; herdr is asked
//! directly. Under this checkout's own suite only, CEL_PROC_DIR names the
//! proc root the reap reads (a test's own pids and clock).

use crate::jq::{self, NULL};
use crate::{lines, state, sys, R};
use cel_format::json::Value;
use cel_proc::bridge::Bridge;
use cel_proc::procfs::{self, Proc};
use std::collections::HashMap;
use std::fs::OpenOptions;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::time::Duration;

const SIGINT: i32 = 2;
const SIGTERM: i32 = 15;

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

/// What the identity and the reap ask that is not /proc's.
pub(crate) trait World {
    /// `registry_path <name>`: None when it fails.
    fn registry_path(&mut self, ws: &str) -> R<Option<String>>;
    /// `agent_injection <runtime> <key>`: None when it fails.
    fn injection(&mut self, rt: &str, key: &str) -> R<Option<String>>;
    /// `agent_get <runtime> signal`.
    fn signal_of(&mut self, rt: &str) -> R<String>;
    /// `agent_owned_children <runtime>`: `<argv0><TAB><suffix>` lines.
    fn owned_children(&mut self, rt: &str) -> R<String>;
    /// `herdr pane process-info --pane <pane>`, when it answers.
    fn process_info(&mut self, pane: &str) -> Option<String>;
    /// `cel_agent_list`, when it answers.
    fn agent_list(&mut self) -> R<Option<String>>;
    /// `kill -<sig> <pid>`: whether it was delivered.
    fn signal(&mut self, pid: u32, sig: i32) -> bool;
    /// The reap wait's step (a tenth of a second).
    fn pause(&mut self);
}

/// What one run asks the bridge once: the registry is locked for the run and
/// the manifest is the run's.
#[derive(Default)]
pub(crate) struct Memo {
    paths: HashMap<String, Option<String>>,
    injection: HashMap<(String, String), Option<String>>,
    signal: HashMap<String, String>,
    children: HashMap<String, String>,
}

/// The box's own answers.
pub(crate) struct Live<'a> {
    pub b: &'a mut Bridge,
    pub m: &'a mut Memo,
}

impl World for Live<'_> {
    fn registry_path(&mut self, ws: &str) -> R<Option<String>> {
        if let Some(p) = self.m.paths.get(ws) {
            return Ok(p.clone());
        }
        let r = self.b.call(&["registry_path", ws])?;
        let p = r.ok().then_some(r.out);
        self.m.paths.insert(ws.to_string(), p.clone());
        Ok(p)
    }

    fn injection(&mut self, rt: &str, key: &str) -> R<Option<String>> {
        let k = (rt.to_string(), key.to_string());
        if let Some(v) = self.m.injection.get(&k) {
            return Ok(v.clone());
        }
        let r = self.b.call(&["agent_injection", rt, key])?;
        let v = r.ok().then_some(r.out);
        self.m.injection.insert(k, v.clone());
        Ok(v)
    }

    fn signal_of(&mut self, rt: &str) -> R<String> {
        if let Some(v) = self.m.signal.get(rt) {
            return Ok(v.clone());
        }
        let v = self.b.call(&["agent_get", rt, "signal"])?.out;
        self.m.signal.insert(rt.to_string(), v.clone());
        Ok(v)
    }

    fn owned_children(&mut self, rt: &str) -> R<String> {
        if let Some(v) = self.m.children.get(rt) {
            return Ok(v.clone());
        }
        let v = self.b.call(&["agent_owned_children", rt])?.out;
        self.m.children.insert(rt.to_string(), v.clone());
        Ok(v)
    }

    fn process_info(&mut self, pane: &str) -> Option<String> {
        let r = sys::herdr(&["pane", "process-info", "--pane", pane]);
        r.ok.then_some(r.out)
    }

    fn agent_list(&mut self) -> R<Option<String>> {
        let r = self.b.call_quiet(&["cel_agent_list"])?;
        Ok(r.ok().then_some(r.out))
    }

    fn signal(&mut self, pid: u32, sig: i32) -> bool {
        let Ok(pid) = i32::try_from(pid) else {
            return false;
        };
        // SAFETY: kill only sends a signal.
        pid > 0 && unsafe { kill(pid, sig) } == 0
    }

    fn pause(&mut self) {
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
}

/// The proc root the identity and the reap read: /proc, or CEL_PROC_DIR
/// under this checkout's own suite.
pub(crate) fn proc_root() -> Proc {
    match std::env::var("CEL_PROC_DIR") {
        Ok(d) if !d.is_empty() && cel_inbox::under_suite() => Proc::new(d),
        _ => Proc::default(),
    }
}

fn lossy(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

/// `$(cat <file>)`: the text, NULs dropped and trailing newlines removed.
fn cat(p: &Path) -> Option<String> {
    let b = std::fs::read(p).ok()?;
    let s: Vec<u8> = b.into_iter().filter(|c| *c != 0).collect();
    Some(lossy(&s).trim_end_matches('\n').to_string())
}

/// `while IFS= read -r -d '' item ... < environ`: each NUL-terminated
/// item; an unreadable file is none, an unterminated last item is dropped.
fn environ(proc: &Proc, pid: &str) -> Vec<String> {
    let Ok(b) = std::fs::read(proc.root().join(pid).join("environ")) else {
        return Vec::new();
    };
    let mut items: Vec<String> = b.split(|c| *c == 0).map(lossy).collect();
    items.pop();
    items
}

/// The value of the last `<key>=` item, or "".
fn var(items: &[String], key: &str) -> String {
    let p = format!("{key}=");
    items
        .iter()
        .rev()
        .find_map(|i| i.strip_prefix(&p))
        .unwrap_or("")
        .to_string()
}

/// Field `i` after the command name of `stat`, when it is all digits
/// (1: the parent pid, 19: the start time in ticks): `read -r -a f <<<
/// "${line##*) }"` of `line="$(cat stat)"`.
fn stat_digits(proc: &Proc, pid: &str, i: usize) -> Option<String> {
    let line = cat(&proc.root().join(pid).join("stat"))?;
    let rest = line.rfind(") ").map_or(&line[..], |at| &line[at + 2..]);
    let first = rest.split('\n').next().unwrap_or("");
    let v = first.split([' ', '\t']).filter(|w| !w.is_empty()).nth(i)?;
    procfs::digits(v).then(|| v.to_string())
}

fn bigger_or_equal(a: &str, b: &str) -> bool {
    let (a, b) = (a.trim_start_matches('0'), b.trim_start_matches('0'));
    a.len() > b.len() || (a.len() == b.len() && a >= b)
}

/// The launch environment's proof: the role file when CEL_ROLE_FILE is the
/// reviewer role of the registered workspace CEL_WORKSPACE names, and it is
/// there. An orchestrator's, another workspace's or an unregistered one's
/// proves nothing.
fn env_role(proc: &Proc, w: &mut impl World, pid: &str, names: &str) -> R<Option<String>> {
    let items = environ(proc, pid);
    let (role, wsvar) = (var(&items, "CEL_ROLE_FILE"), var(&items, "CEL_WORKSPACE"));
    if role.is_empty() || wsvar.is_empty() {
        return Ok(None);
    }
    for ws in lines(names) {
        let Some(wsdir) = w.registry_path(ws)? else {
            return Ok(None);
        };
        if wsdir != wsvar {
            continue;
        }
        let ok = role == format!("{wsdir}/.cel/role-reviewer.md") && Path::new(&role).is_file();
        return Ok(ok.then_some(role));
    }
    Ok(None)
}

/// The roster's one row for this pane and cwd, settled and with a session -
/// or, with the launch environment's proof, a session herdr left null.
fn row_of(agents: &str, pane: &str, cwd: &str, proof: bool) -> Option<Value> {
    let v = jq::parse(agents)?;
    let list = jq::iter(jq::path(&v, &["result", "agents"]).ok()?).ok()?;
    let mut hit = Vec::new();
    for a in list {
        let (p, d) = (jq::idx(a, "pane_id").ok()?, jq::idx(a, "cwd").ok()?);
        let backend = jq::or(jq::idx(a, "backend").ok()?, &Value::Str("herdr".into())).clone();
        if *p == Value::str(pane) && *d == Value::str(cwd) && backend != Value::str("rex") {
            hit.push(a);
        }
    }
    let [r] = hit[..] else { return None };
    let ok = matches!(r.get_str("agent_status"), Some("idle" | "done"))
        && matches!(r.get("state_change_seq"), Some(Value::Num(_)))
        && matches!(r.get("terminal_id"), Some(Value::Str(_)))
        && jq::nonempty(r.get("name").unwrap_or(&NULL));
    if !ok {
        return None;
    }
    let session = jq::idx(r.get("agent_session").unwrap_or(&NULL), "value").ok()?;
    (jq::nonempty(session) || (proof && *session == Value::Null)).then(|| r.clone())
}

/// Herdr's foreground group for the pane binds exactly this pid, beside a
/// shell that is not it.
fn info_binds(info: &str, pane: &str, pid: &str) -> bool {
    let (Some(v), Ok(pid)) = (jq::parse(info), pid.parse::<f64>()) else {
        return false;
    };
    let Ok(pi) = jq::path(&v, &["result", "process_info"]) else {
        return false;
    };
    let get = |k| jq::idx(pi, k);
    let (Ok(p), Ok(shell), Ok(group), Ok(fg)) = (
        get("pane_id"),
        get("shell_pid"),
        get("foreground_process_group_id"),
        get("foreground_processes"),
    ) else {
        return false;
    };
    if *p != Value::str(pane) || jq::num(shell).is_none_or(|s| s == pid) || jq::num(group).is_none()
    {
        return false;
    }
    let Value::Arr(fg) = fg else { return false };
    for e in fg {
        match jq::idx(e, "pid") {
            Ok(x) if jq::num(x) == Some(pid) => return true,
            Ok(_) => {}
            Err(()) => return false,
        }
    }
    false
}

/// The foreground processes' pids as jq printed them, every one (`tostring`)
/// or only the numbers.
fn fg_pids(info: &str, numbers: bool) -> Option<Vec<String>> {
    let v = jq::parse(info)?;
    let fg = jq::path(&v, &["result", "process_info", "foreground_processes"]).ok()?;
    let mut out = Vec::new();
    for e in jq::each(fg) {
        let p = jq::idx(e, "pid").ok()?;
        if !numbers {
            out.push(jq::tostring(p));
        } else if let Value::Num(n) = p {
            out.push(n.clone());
        }
    }
    // the shell's word splitting of the joined list
    Some(
        out.join(" ")
            .split_whitespace()
            .map(str::to_string)
            .collect(),
    )
}

/// The root of a pane's foreground group: the one member whose parent is not
/// another member. Two such members (two groups' worth) is no root.
fn fg_root(proc: &Proc, info: &str) -> Option<String> {
    let pids = fg_pids(info, true).filter(|p| !p.is_empty())?;
    let mut root = None;
    for pid in &pids {
        let par = stat_digits(proc, pid, 1)?;
        if pids.contains(&par) {
            continue;
        }
        if root.is_some() {
            return None;
        }
        root = Some(pid.clone());
    }
    root
}

/// Every other process of the group is a helper the runtime declares, its
/// own direct child, born after it, in its pane, exactly the declared path.
fn helpers_owned(
    proc: &Proc,
    w: &mut impl World,
    root: &str,
    rt: &str,
    info: &str,
    pane: &str,
    home: &str,
) -> R<bool> {
    let Some(pids) = fg_pids(info, false) else {
        return Ok(false);
    };
    let Some(rstart) = stat_digits(proc, root, 19) else {
        return Ok(false);
    };
    for pid in pids.iter().filter(|p| *p != root) {
        if stat_digits(proc, pid, 1).as_deref() != Some(root) {
            return Ok(false);
        }
        match stat_digits(proc, pid, 19) {
            Some(c) if bigger_or_equal(&c, &rstart) => {}
            _ => return Ok(false),
        }
        if var(&environ(proc, pid), "HERDR_PANE_ID") != pane {
            return Ok(false);
        }
        let args = match proc.args(pid) {
            Some(a) if a.len() == 2 => a,
            _ => return Ok(false),
        };
        let kids = w.owned_children(rt)?;
        let base = args[0].rsplit('/').next().unwrap_or("");
        let matched = kids.split('\n').any(|l| {
            let (argv0, suffix) = sys::read2(l, '\t');
            if argv0.is_empty() || suffix.is_empty() || base != argv0 {
                return false;
            }
            // EXACT PROVENANCE, not a suffix: the declared path anchored at
            // this user's home (or its realpath). `node /tmp/.../mcp-server.js`
            // ends with the same suffix and is some other program.
            let want = format!("{home}{suffix}");
            args[1] == want
                || (Path::new(&args[1]).exists()
                    && sys::readlink_f(&args[1]).unwrap_or_default()
                        == sys::readlink_f(&want).unwrap_or_default())
        });
        if !matched {
            return Ok(false);
        }
    }
    Ok(true)
}

/// The identity of `pid` as a reviewer runtime of ours, settled in its pane:
/// `{pid,start,role,runtime,name,pane,terminal,session,seq,cwd}` as one
/// compact JSON line, or None.
pub(crate) fn identity(
    proc: &Proc,
    w: &mut impl World,
    pid: &str,
    agents: &str,
    names: &str,
    home: &str,
) -> R<Option<String>> {
    let dir = proc.root().join(pid);
    if !sys::readable(&dir.join("environ")) || !sys::readable(&dir.join("cmdline")) {
        return Ok(None);
    }
    let pane = var(&environ(proc, pid), "HERDR_PANE_ID");
    if pane.is_empty() || pane.starts_with("rex/") {
        return Ok(None);
    }
    let Ok(cwd) = std::fs::read_link(dir.join("cwd")) else {
        return Ok(None);
    };
    let cwd = cwd.to_string_lossy().trim_end_matches('\n').to_string();
    // A null agent_session is a herdr-side gap, not evidence the pid is a
    // stranger: it disqualifies only when nothing else proves whose it is.
    let env = env_role(proc, w, pid, names)?;
    let Some(row) = row_of(agents, &pane, &cwd, env.is_some()) else {
        return Ok(None);
    };
    // The inherited pane id alone could also belong to a descendant: herdr's
    // current foreground group must independently bind this exact pid.
    let Some(info) = w.process_info(&pane) else {
        return Ok(None);
    };
    if !info_binds(&info, &pane, pid) {
        return Ok(None);
    }
    let rt = jq::raw(row.get("agent").unwrap_or(&NULL));
    if cat(&dir.join("comm")).unwrap_or_default() != rt
        || fg_root(proc, &info).as_deref() != Some(pid)
        || !helpers_owned(proc, w, pid, &rt, &info, &pane, home)?
    {
        return Ok(None);
    }
    let role = match env {
        Some(r) => r,
        // ONLY when the launcher left no variables: an omp or claude pane
        // started by an older build carries the role path in argv alone.
        None => {
            if w.injection(&rt, "strategy")?.unwrap_or_default() != "append_flag_file" {
                return Ok(None);
            }
            let flag = match w.injection(&rt, "flag")? {
                Some(f) if !f.is_empty() => f,
                _ => return Ok(None),
            };
            let args = proc.args(pid).unwrap_or_default();
            if args.iter().any(|a| a.contains("role-orchestrator.md")) {
                return Ok(None);
            }
            let mut role = String::new();
            for ws in lines(names) {
                let Some(wsdir) = w.registry_path(ws)? else {
                    return Ok(None);
                };
                let want = format!("{wsdir}/.cel/role-reviewer.md");
                for pair in args.windows(2) {
                    if pair[0] == flag && pair[1] == want {
                        role = want.clone();
                    }
                }
            }
            role
        }
    };
    if role.is_empty() || !Path::new(&role).is_file() {
        return Ok(None);
    }
    let Some(start) = stat_digits(proc, pid, 19) else {
        return Ok(None);
    };
    let f = |k: &str| row.get(k).cloned().unwrap_or(Value::Null);
    Ok(Some(
        Value::obj([
            ("pid", Value::str(pid)),
            ("start", Value::str(start)),
            ("role", Value::str(role)),
            ("runtime", Value::str(rt)),
            ("name", f("name")),
            ("pane", f("pane_id")),
            ("terminal", f("terminal_id")),
            ("session", f("agent_session")),
            ("seq", f("state_change_seq")),
            ("cwd", f("cwd")),
        ])
        .compact(),
    ))
}

/// A worktree's agents may go with it: each one under `dir` is a Herdr pane
/// whose foreground root is an identified runtime of ours. A Rex one is a
/// veto until Rex has a backend-specific retirement proof.
pub(crate) fn removable(
    proc: &Proc,
    w: &mut impl World,
    agents: &str,
    dir: &str,
    names: &str,
    home: &str,
) -> R<bool> {
    let Some(v) = jq::parse(agents) else {
        return Ok(false);
    };
    let Ok(Value::Arr(list)) = jq::path(&v, &["result", "agents"]) else {
        return Ok(false);
    };
    let mut rows = Vec::new();
    for a in list {
        let (Ok(cwd), Ok(pane)) = (jq::idx(a, "cwd"), jq::idx(a, "pane_id")) else {
            return Ok(false);
        };
        if !jq::nonempty(cwd) || !jq::nonempty(pane) {
            return Ok(false);
        }
        let c = cwd.as_str().unwrap_or("");
        if c == dir || c.starts_with(&format!("{dir}/")) {
            rows.push(a);
        }
    }
    for a in rows {
        let pane = a.get_str("pane_id").unwrap_or("");
        if a.get("backend") == Some(&Value::str("rex")) || pane.starts_with("rex/") {
            return Ok(false);
        }
        let Some(info) = w.process_info(pane) else {
            return Ok(false);
        };
        let Some(pid) = fg_root(proc, &info) else {
            return Ok(false);
        };
        if identity(proc, w, &pid, agents, names, home)?.is_none() {
            return Ok(false);
        }
    }
    Ok(true)
}

/// CEL_GC_GRACE, the seconds each signal of an `int` runtime is given.
fn grace() -> u64 {
    match std::env::var("CEL_GC_GRACE") {
        Ok(g) if !g.is_empty() => g.parse().unwrap_or(0),
        _ => 10,
    }
}

/// Signals an identified idle runtime: true when it exited (or, for a
/// runtime that takes SIGTERM, when the signal was delivered).
fn reap_signal(proc: &Proc, w: &mut impl World, pid: u32, rt: &str) -> R<bool> {
    if w.signal_of(rt)? != "int" {
        return Ok(w.signal(pid, SIGTERM));
    }
    for sig in [SIGINT, SIGTERM] {
        if !w.signal(pid, sig) {
            return Ok(false);
        }
        for _ in 0..grace().saturating_mul(10) {
            if !proc.alive(pid) {
                return Ok(true);
            }
            w.pause();
        }
    }
    Ok(false)
}

/// What one reap did, for the summary.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Reaped {
    pub reaped: u64,
    pub stubborn: u64,
}

/// How long a reap waits for another one to finish before it leaves this sweep to it.
const LOCK_WAIT: Duration = Duration::from_secs(2);

/// `cel gc --reap <hours>`: every identified idle agent seen idle, with the
/// same identity, for `hours`, is stopped (named on a dry run); the clocks
/// still running are kept in `file`, per boot.
#[allow(clippy::too_many_arguments)]
pub(crate) fn reap(
    proc: &Proc,
    w: &mut impl World,
    hours: &str,
    dry: bool,
    agents: &str,
    names: &str,
    home: &str,
    file: &Path,
) -> R<Reaped> {
    let mut done = Reaped::default();
    let Some(boot) = cat(&proc.root().join("sys/kernel/random/boot_id")) else {
        return Ok(done);
    };
    let Some(now) = proc
        .uptime_word()
        .filter(|n| procfs::digits(n))
        .and_then(|n| n.parse::<i128>().ok())
    else {
        return Ok(done);
    };
    let mut lock = None;
    if !dry {
        let Some(dir) = file.parent() else {
            return Ok(done);
        };
        if std::fs::create_dir_all(dir).is_err() {
            return Ok(done);
        }
        let mut name = file.as_os_str().to_owned();
        name.push(".lock");
        let Ok(l) = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(name)
        else {
            return Ok(done);
        };
        // A lock can read as held for an instant: a child just forked has a copy of it until its
        // exec. So it is waited for a moment, and a skip is said.
        if let Err(skip) = state::take_with(|| l.try_lock(), LOCK_WAIT) {
            sys::warn(&format!(
                "gc: no idle agent is looked at this time: {} - the next sweep looks again",
                skip.why(file)
            ));
            return Ok(done);
        }
        lock = Some(l);
    }
    let previous = match file
        .exists()
        .then(|| jq::parse(&std::fs::read_to_string(file).unwrap_or_default()))
    {
        Some(Some(v)) if matches!(v, Value::Obj(_)) => match (v.get("boot"), v.get("idle")) {
            (Some(Value::Str(b)), Some(i @ Value::Obj(_))) if *b == boot => i.clone(),
            _ => Value::Obj(Vec::new()),
        },
        _ => Value::Obj(Vec::new()),
    };
    let pids = match proc.pids_of(procfs::euid()) {
        Ok(p) if !p.is_empty() => p,
        _ => return Ok(done),
    };
    let mut ids: Vec<Value> = Vec::new();
    for pid in pids {
        if let Some(i) = identity(proc, w, &pid.to_string(), agents, names, home)? {
            ids.extend(jq::parse(&i));
        }
    }
    // One identity per pane: a pane two processes claim is nobody's.
    ids.sort_by(|a, b| a.get_str("pane").cmp(&b.get_str("pane")));
    let mut next: Vec<(String, Value)> = Vec::new();
    let span = i128::from(hours.parse::<u32>().unwrap_or(u32::MAX)) * 3600;
    for (i, id) in ids.iter().enumerate() {
        let pane = id.get("pane");
        if (i > 0 && ids[i - 1].get("pane") == pane)
            || ids.get(i + 1).is_some_and(|n| n.get("pane") == pane)
        {
            continue;
        }
        let key = id.compact();
        let pid = id.get_str("pid").unwrap_or("").to_string();
        let since = previous.get(&key).map(jq::raw).unwrap_or_default();
        let since = match since.parse::<i128>() {
            Ok(s) if procfs::digits(&since) && s <= now => s,
            _ => now,
        };
        if now - since < span {
            next.push((key, Value::Num(since.to_string())));
            continue;
        }
        let Some(fresh) = w.agent_list()? else {
            continue;
        };
        if identity(proc, w, &pid, &fresh, names, home)?.as_deref() != Some(key.as_str()) {
            continue;
        }
        let idle = now - since;
        if dry {
            sys::ok(&format!(
                "would reap idle plane pid {pid} after {idle} observed idle seconds"
            ));
        } else if reap_signal(
            proc,
            w,
            pid.parse().unwrap_or(0),
            id.get_str("runtime").unwrap_or(""),
        )? {
            sys::ok(&format!(
                "reaped idle plane pid {pid} after {idle} observed idle seconds"
            ));
        } else {
            sys::warn(&format!("idle plane pid {pid} did not exit - kept"));
            done.stubborn += 1;
            continue;
        }
        done.reaped += 1;
    }
    // Snapshot only still-eligible identities: working, resumed, replaced,
    // unobserved and unknown agents lose their clocks.
    if let Some(lock) = lock {
        write_idle(
            file,
            &(Value::obj([("boot", Value::str(boot)), ("idle", Value::Obj(next))]).pretty() + "\n"),
        );
        drop(lock);
    }
    Ok(done)
}

/// gc-idle.json by one rename from a private `<file>.tmp.XXXXXX`.
fn write_idle(file: &Path, content: &str) {
    for _ in 0..100 {
        let mut name = file.as_os_str().to_owned();
        name.push(format!(".tmp.{}", state::suffix()));
        let tmp = std::path::PathBuf::from(name);
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
        {
            Ok(mut f) => {
                if f.write_all(content.as_bytes()).is_err() || std::fs::rename(&tmp, file).is_err()
                {
                    let _ = std::fs::remove_file(&tmp);
                }
                return;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(_) => return,
        }
    }
}

#[cfg(test)]
mod tests;
