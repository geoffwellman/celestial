//! `dead_agents`: a product's agent, or core, that died is noticed within a
//! tick, said to root once, and - where its product asks for one to be kept
//! up - brought back (docs/background-services.md).
//!
//! WHY. On 2026-12-08 the kernel killed a product agent's runtime for memory
//! (9.3 GB in its own memory cgroup). `cel agent list` stopped listing it,
//! and that was all: its product was `orchestrator: manual`, so nothing
//! started it; nobody was told; the test run it had started kept the suite
//! lock. It stayed down four hours and forty minutes.
//!
//! WHO IS WATCHED. Core and each product's own agent (`<product>-orch`), as
//! the roster names them: a Rex launch whose receipt says core, or whose
//! recorded relaunch line starts a product's orchestrator or solo agent (not
//! a lane, not a lead); a herdr agent named `core` or `<product>-orch`. Each
//! tick the step writes who of them is on the roster, beside the steward's
//! state (`<state>.agents`: name, backend, pid and start tick, terminal,
//! directory, when last seen, when reported down, the mailbox told). The
//! first tick only records: an agent the steward never saw alive is not
//! reported dead. NOT WATCHED: an agent in a sandbox (its receipt names one).
//! Its terminal runs the attach to the sandbox, which ends whenever the
//! sandbox idle-stops or its owner stops it - and a sandbox its owner stopped
//! stays stopped: nothing here may bring it back, and its end is no death.
//!
//! WHAT A DEATH IS. A watched agent that was on the roster and is not now:
//!   - Rex: lib/rex.sh `rex_death_check` reads the receipt and the terminal.
//!     A stop records itself - the receipt removed (`cel ws down`, a
//!     retirement), a retirement begun, the terminal closed, a clean exit
//!     typed there (exit status 0, or 130 for Ctrl-C), a launch in flight -
//!     and is not a death: nothing is said, the record is dropped. A launch
//!     that ended with its Rex server and whose resume is owed is the Rex
//!     steps' to say. Anything Rex cannot answer is asked again next tick.
//!     What is left - the receipt still that launch, its kept-open terminal
//!     reporting another exit status - died.
//!   - herdr keeps no receipt and no exit status: an agent gone from a pane
//!     that is still open is reported as no longer running there (a crash
//!     cannot be told from an exit typed in the pane); a pane that was
//!     closed is a stop.
//!
//! WHAT IS SAID. ONE message to root, in the agent's workspace: who, when it
//! was last seen alive and found dead, how it ended, the out-of-memory
//! record from journald when there is one (`rex_oom_line`: the kernel's
//! line, else the user manager's word on the agent's scope; no access is
//! nothing), the suite lock when a run it started still holds it
//! (steps/procs.rs `suite_lock_of`), why it was or was not restarted, and
//! the line that resumes it. A death left down is a `blocked` item (key
//! `agent-dead-<name>`), not said again while it stays down, taken down when
//! the agent is back on the roster - which arms the next one - or when its
//! dead terminal was closed since. A receipt that vanishes AFTER the report
//! takes nothing down: a relaunch that dies during startup closes its
//! terminal and removes its receipt too, and the agent is as down as it was.
//!
//! WHO IS RESTARTED. Only a Rex agent of a product that resolves
//! `orchestrator: auto` on this login (`ws_orchestrator_mode`, the value the
//! ensure step acts on): restarted at once through the restart the memory
//! restart runs (lib/rex.sh `rex_death_restart`: its own recorded line with
//! `--restart`, so its saved session and the model that line names), told to
//! root as an escalation and to the agent itself. AT MOST ONCE PER AGENT PER
//! HOUR, recorded before it runs: a second death inside the hour is reported
//! and left down - a crash loop is not restarted forever - and so is one
//! whose restart failed. Never core, a `manual` or `none` product, one
//! switched off on this box (manual in workspace.local.yaml), another
//! login's, or a launch that cannot be resumed into its own conversation.
//! While a death is left down the ensure step (steps/orch.rs) does not start
//! that agent either ([`held`]): a person runs the line. A herdr agent of an
//! `auto` product is started again by that step as before.
//!
//! Through the bridge: the clock (`_rex_now`, pinned under the suite), what
//! became of a Rex launch, its restart and its out-of-memory record
//! (lib/rex.sh), herdr's panes (`_steward_panes`), the registry, a product's
//! mode and home (`ws_orchestrator_mode`, `ws_product_home_check`), the
//! suite lock's live holder and the roster again after a restart.

use super::rex::when;
use super::{done, Step};
use crate::say::{err, ok, warn};
use crate::{End, Tick};
use cel_format::json::{self, Value};
use std::path::{Path, PathBuf};

/// One restart of a dead agent per agent in this many seconds.
const RESTART_EVERY: i64 = 3600;

pub(crate) fn run(t: &mut Tick) -> End {
    done(sweep(t))
}

/// One watched agent, as the steward last saw it.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Seen {
    name: String,
    /// `rex` or `herdr`.
    backend: String,
    /// A Rex launch's pid and start tick; `-` for herdr.
    pid: String,
    start: String,
    pane: String,
    /// A Rex launch's workspace directory; a herdr agent's cwd.
    dir: String,
    /// When it was last on the roster.
    seen: i64,
    /// When its death was reported and it was left down; 0 while it is up.
    down: i64,
    /// The mailbox root was told in, `-` for none.
    ws: String,
}

fn dash(s: &str) -> &str {
    if s.is_empty() {
        "-"
    } else {
        s
    }
}

impl Seen {
    fn parse(line: &str) -> Option<Seen> {
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() != 9 || f[0].is_empty() {
            return None;
        }
        Some(Seen {
            name: f[0].into(),
            backend: f[1].into(),
            pid: f[2].into(),
            start: f[3].into(),
            pane: f[4].into(),
            dir: f[5].into(),
            seen: f[6].parse().ok()?,
            down: f[7].parse().ok()?,
            ws: f[8].into(),
        })
    }

    fn line(&self) -> String {
        format!(
            "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
            self.name,
            self.backend,
            dash(&self.pid),
            dash(&self.start),
            dash(&self.pane),
            dash(&self.dir),
            self.seen,
            self.down,
            dash(&self.ws)
        )
    }

    /// A roster row the step watches, seen now.
    fn of(v: &Value, now: i64) -> Option<Seen> {
        let s = |k: &str| v.get_str(k).unwrap_or("").to_string();
        let plain = |x: &str| !x.contains(['\t', '\n']);
        let name = s("name");
        let pane = s("pane_id");
        if name.is_empty() || !plain(&name) || !plain(&pane) {
            return None;
        }
        if v.get_str("backend") == Some("rex") {
            let sandboxed = v.get_str("sandbox").is_some_and(|s| !s.is_empty());
            if sandboxed || (v.get_str("role") != Some("core") && !product_agent(v)) {
                return None;
            }
            let pid = match v.get("pid") {
                Some(Value::Num(n)) => n.to_string(),
                _ => return None,
            };
            let (start, dir) = (s("pid_start"), s("workspace"));
            if start.is_empty() || !plain(&start) || !plain(&dir) || !digits(&pid) {
                return None;
            }
            return Some(Seen {
                name,
                backend: "rex".into(),
                pid,
                start,
                pane,
                dir,
                seen: now,
                down: 0,
                ws: "-".into(),
            });
        }
        if name != "core" && !name.ends_with("-orch") {
            return None;
        }
        let cwd = s("cwd");
        let dir = cwd.strip_suffix(" (deleted)").unwrap_or(&cwd).to_string();
        if pane.is_empty() || !plain(&dir) {
            return None;
        }
        Some(Seen {
            name,
            backend: "herdr".into(),
            pid: "-".into(),
            start: "-".into(),
            pane,
            dir,
            seen: now,
            down: 0,
            ws: "-".into(),
        })
    }
}

fn digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

/// A Rex receipt's relaunch line starts a product's own agent: `agent start
/// orchestrator|solo --product <p>` with no `--lane` (a line recorded before
/// the P2 renames starts `run`).
fn product_agent(v: &Value) -> bool {
    let words: Vec<&str> = match v.get("relaunch") {
        Some(Value::Arr(a)) => a.iter().filter_map(Value::as_str).collect(),
        _ => return false,
    };
    let rest = match words.as_slice() {
        ["agent", "start", rest @ ..] | ["run", rest @ ..] => rest,
        _ => return false,
    };
    matches!(rest.first(), Some(&"orchestrator" | &"solo"))
        && !rest.contains(&"--lane")
        && rest
            .iter()
            .position(|w| *w == "--product")
            .and_then(|i| rest.get(i + 1))
            .is_some_and(|p| !p.is_empty())
}

/// The record: `<state>.agents`.
fn file(t: &Tick) -> PathBuf {
    let mut p = t.state.path().as_os_str().to_owned();
    p.push(".agents");
    PathBuf::from(p)
}

fn load(path: &Path) -> Vec<Seen> {
    std::fs::read_to_string(path)
        .map(|s| s.lines().filter_map(Seen::parse).collect())
        .unwrap_or_default()
}

/// Written whole, through a temporary file and a rename.
fn store(path: &Path, all: &[Seen]) -> std::io::Result<()> {
    if let Some(d) = path.parent() {
        std::fs::create_dir_all(d)?;
    }
    let mut text = String::new();
    for a in all {
        text.push_str(&a.line());
        text.push('\n');
    }
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(format!(".{}", std::process::id()));
    let tmp = PathBuf::from(tmp);
    std::fs::write(&tmp, text)
        .and_then(|()| std::fs::rename(&tmp, path))
        .inspect_err(|_| {
            let _ = std::fs::remove_file(&tmp);
        })
}

/// A death the steward reported and left down for a person: the ensure step
/// does not start that agent while this holds.
pub(crate) fn held(t: &Tick, name: &str) -> bool {
    load(&file(t))
        .iter()
        .any(|a| a.name == name && a.backend == "rex" && a.down != 0)
}

fn key(name: &str) -> String {
    format!("agent-dead-{name}")
}

fn sweep(t: &mut Tick) -> Step<()> {
    // Discovery unavailable is no evidence of anything: the record stands.
    let Ok(roster) = json::parse(&t.agents) else {
        return Ok(());
    };
    let agents: Vec<Value> = match roster.get("result").and_then(|r| r.get("agents")) {
        Some(Value::Arr(a)) => a.clone(),
        _ => return Ok(()),
    };
    let path = file(t);
    let mut old = load(&path);
    if old.is_empty() && !agents.iter().any(|v| Seen::of(v, 0).is_some()) {
        return Ok(());
    }
    let n = t.ask(&["_rex_now"])?;
    let Ok(now) = n.out.trim().parse::<i64>() else {
        return Ok(());
    };
    // Nothing is said that cannot be recorded as said: it would be said
    // again every tick.
    if let Err(e) = store(&path, &old) {
        warn(&format!(
            "dead agents are not checked this tick: the steward's record of who was alive ({}) cannot be written: {e}",
            path.display()
        ));
        return Ok(());
    }
    let mut new: Vec<Seen> = Vec::new();
    for a in agents.iter().filter_map(|v| Seen::of(v, now)) {
        if new.iter().any(|x| x.name == a.name) {
            continue;
        }
        if let Some(i) = old.iter().position(|o| o.name == a.name) {
            let prev = old.remove(i);
            if prev.down != 0 && prev.ws != "-" {
                t.inbox.clear(
                    &prev.ws,
                    &key(&prev.name),
                    &format!("{} is running again", prev.name),
                    "root",
                );
            }
        }
        new.push(a);
    }
    for prev in old {
        if let Some(keep) = gone(t, prev, &agents, now)? {
            if !new.iter().any(|x| x.name == keep.name) {
                new.push(keep);
            }
        }
    }
    if let Err(e) = store(&path, &new) {
        warn(&format!(
            "the steward's record of who was alive ({}) could not be written: {e}",
            path.display()
        ));
    }
    Ok(())
}

/// What became of a watched agent that is off the roster.
enum Verdict {
    Stopped(String),
    /// Nothing to say or change this tick.
    Keep,
    Unknown(String),
    Dead(Dead),
}

struct Dead {
    how: String,
    pid: String,
    start: String,
    dir: String,
    product: String,
    /// Why its recorded line cannot resume it; empty when it can.
    veto: String,
    /// `cel <line>` resumes it; empty when none is recorded.
    line: String,
}

fn undash(s: &str) -> String {
    if s == "-" {
        String::new()
    } else {
        s.to_string()
    }
}

/// lib/rex.sh `rex_death_check`'s row.
fn rex_verdict(t: &mut Tick, a: &Seen) -> Step<Verdict> {
    let r = t.ask(&["rex_death_check", &a.name, &a.pid, &a.start])?;
    let row = r.out.split('\n').next().unwrap_or("");
    let f: Vec<&str> = row.split('\t').collect();
    let why = || f.get(1).copied().unwrap_or("").to_string();
    Ok(match f[0] {
        "stopped" => Verdict::Stopped(why()),
        // No receipt: before a death was reported, a stop. After one it
        // proves nothing (a relaunch that died starting up removes it too).
        "gone" if a.down != 0 => Verdict::Keep,
        "gone" => Verdict::Stopped(why()),
        "owed" => Verdict::Keep,
        "dead" if f.len() == 8 => Verdict::Dead(Dead {
            how: f[1].into(),
            pid: f[2].into(),
            start: f[3].into(),
            dir: undash(f[4]),
            product: undash(f[5]),
            veto: undash(f[6]),
            line: undash(f[7]),
        }),
        "unknown" => Verdict::Unknown(why()),
        _ => Verdict::Unknown(format!(
            "its Rex receipt could not be judged (exit {})",
            r.status
        )),
    })
}

/// A herdr agent off the roster: its pane closed is a stop; its pane still
/// open and holding no agent is all herdr can say of a death.
fn herdr_verdict(t: &mut Tick, a: &Seen, agents: &[Value]) -> Step<Verdict> {
    if agents
        .iter()
        .any(|v| v.get_str("pane_id") == Some(a.pane.as_str()))
    {
        return Ok(Verdict::Unknown(format!(
            "an agent under another name runs in its herdr pane {}",
            a.pane
        )));
    }
    let panes = t.ask_quiet(&["_steward_panes"])?.out;
    if panes.trim().is_empty() {
        return Ok(Verdict::Unknown("herdr did not list its panes".into()));
    }
    if !panes.lines().any(|p| p == a.pane) {
        return Ok(Verdict::Stopped(format!(
            "its herdr pane {} was closed",
            a.pane
        )));
    }
    let product = a.name.strip_suffix("-orch").unwrap_or("").to_string();
    Ok(Verdict::Dead(Dead {
        how: format!(
            "it no longer runs in its herdr pane {}, which is still open (herdr keeps no exit status, so a crash cannot be told from an exit typed there)",
            a.pane
        ),
        pid: "-".into(),
        start: "-".into(),
        dir: a.dir.clone(),
        product,
        veto: String::new(),
        line: String::new(),
    }))
}

/// The record to keep for an agent that is off the roster; None forgets it.
fn gone(t: &mut Tick, prev: Seen, agents: &[Value], now: i64) -> Step<Option<Seen>> {
    let verdict = if prev.backend == "rex" {
        rex_verdict(t, &prev)?
    } else {
        herdr_verdict(t, &prev, agents)?
    };
    Ok(match verdict {
        Verdict::Stopped(why) => {
            if prev.down != 0 && prev.ws != "-" {
                t.inbox.clear(
                    &prev.ws,
                    &key(&prev.name),
                    &format!(
                        "{} was stopped since its death was reported ({why}) - nothing is left to resume",
                        prev.name
                    ),
                    "root",
                );
            } else if prev.down == 0 {
                ok(&format!(
                    "{} is off the agent list: stopped, not dead - {why}",
                    prev.name
                ));
            }
            None
        }
        Verdict::Keep => Some(prev),
        Verdict::Unknown(why) => {
            if prev.down == 0 {
                warn(&format!(
                    "{} is off the agent list, and whether it died cannot be told yet: {why} - asked again next tick",
                    prev.name
                ));
            }
            Some(prev)
        }
        Verdict::Dead(_) if prev.down != 0 => Some(prev),
        Verdict::Dead(d) => died(t, prev, d, now)?,
    })
}

/// The registered workspace a directory is, or is under: its name and path.
/// Core's directory is under none: the box's first workspace, and no path.
fn workspace(t: &mut Tick, dir: &str) -> Step<(String, String)> {
    if !dir.is_empty() {
        for ws in t.registry_names()? {
            let Some(p) = t.registry_path(&ws)? else {
                continue;
            };
            let p = p.trim_end_matches('/');
            if !p.is_empty() && (dir == p || dir.starts_with(&format!("{p}/"))) {
                return Ok((ws, p.to_string()));
            }
        }
    }
    Ok((t.first_ws()?, String::new()))
}

/// A watched agent died: restarted where its product asks for one, else
/// reported and left down. The record to keep.
fn died(t: &mut Tick, prev: Seen, d: Dead, now: i64) -> Step<Option<Seen>> {
    let name = prev.name.clone();
    let rex = prev.backend == "rex";
    let core = name == "core";
    let (ws, wsdir) = workspace(t, &d.dir)?;
    if ws.is_empty() {
        warn(&format!(
            "{name} died ({}), and this box has no registered workspace whose root could be told - asked again next tick",
            d.how
        ));
        return Ok(Some(prev));
    }
    let product = if core { "" } else { d.product.as_str() };
    let (mut mode, mut src) = (String::new(), String::new());
    if !product.is_empty() && !wsdir.is_empty() {
        let m = t.ask_quiet(&["ws_orchestrator_mode", &wsdir, product])?.out;
        let mut f = m.split('\n').next().unwrap_or("").split('\t');
        mode = f.next().unwrap_or("").to_string();
        src = f.next().unwrap_or("").to_string();
    }
    let line = if !d.line.is_empty() {
        d.line.clone()
    } else if core {
        "agent start core".to_string()
    } else if !product.is_empty() && !wsdir.is_empty() {
        format!("agent start orchestrator --product {product} --workspace {ws}")
    } else {
        String::new()
    };
    let resume = if line.is_empty() {
        format!("No launch line was recorded for it: start it again by hand (cel agent start orchestrator --product <product> --workspace {ws}).")
    } else {
        format!("Resume it in its saved session with: cel {line}")
    };
    let mut facts = format!(
        "It was last seen alive {} and found dead {}.",
        when(&prev.seen.to_string()),
        when(&now.to_string())
    );
    if rex {
        let since = (prev.seen - 60).max(0).to_string();
        let oom = t.ask_quiet(&["rex_oom_line", &name, &d.pid, &since])?.out;
        let oom = oom.trim();
        if !oom.is_empty() {
            facts.push_str(&format!(" The journal's out-of-memory record: {oom}."));
        }
    }
    let mailbox: Vec<&str> = if core {
        vec!["core", "root"]
    } else {
        vec![name.as_str()]
    };
    if let Some(lock) = super::procs::suite_lock_of(t, &mailbox)? {
        facts.push(' ');
        facts.push_str(&lock);
    }

    // WHETHER IT IS RESTARTED, and when it is not, why not.
    let place = format!("{ws}/{product}");
    let why_not = if core {
        "The steward does not restart core.".to_string()
    } else if product.is_empty() || mode.is_empty() {
        "The steward did not restart it: its product could not be read from its launch, so nothing says one is to be kept up.".to_string()
    } else if mode == "auto" && !rex {
        format!("{place} is set to orchestrator: auto (via {src}), so the steward's ensure step starts it again, at most every 30 minutes.")
    } else if mode != "auto" {
        if src == "workspace.local.yaml" {
            format!("The steward did not restart it: {place} is switched off on this box (orchestrator: manual in workspace.local.yaml).")
        } else {
            format!("The steward did not restart it: {place} is set to orchestrator: {mode} (via {src}), and only an orchestrator: auto product's agent is restarted.")
        }
    } else if !t
        .ask_quiet(&["ws_product_home_check", &wsdir, product])?
        .ok()
    {
        format!("The steward did not restart it: {place} runs on another login (products[].home).")
    } else if !d.veto.is_empty() {
        format!(
            "The steward did not restart it: it cannot be resumed into its own conversation automatically - {}.",
            d.veto
        )
    } else {
        let budget = format!("dead-restart-{name}");
        let last = t
            .state
            .value(&budget)
            .and_then(|v| v.parse::<i64>().ok())
            .unwrap_or(0);
        if last > 0 && now - last < RESTART_EVERY {
            format!(
                "The steward did not restart it: it restarted it after a death {}m ago, and restarts a dead agent at most once an hour - a second death inside the hour is left for a person.",
                (now - last).max(0) / 60
            )
        } else if t.state.set(&budget, &[&now.to_string()]).is_err() {
            format!(
                "The steward did not restart it: its state ({}) cannot be written, so the restart could not be counted.",
                t.state.path().display()
            )
        } else {
            let r = t.ask(&["rex_death_restart", &name, &d.pid, &d.start])?;
            let row = r.out.split('\n').next().unwrap_or("").to_string();
            let f: Vec<&str> = row.split('\t').collect();
            let detail = f
                .get(1)
                .copied()
                .filter(|s| !s.is_empty())
                .unwrap_or("the restart said nothing");
            match f[0] {
                "restarted" if f.len() >= 4 => {
                    restarted(t, &name, &ws, &d.how, &facts, &place, &src, f[1], &line);
                    // The rest of the tick reads a roster that has it.
                    let again = t.ask_quiet(&["cel_agent_list"])?;
                    if again.ok() {
                        t.agents = again.out;
                    }
                    return Ok(Some(Seen {
                        pid: f[2].into(),
                        start: f[3].into(),
                        seen: now,
                        down: 0,
                        ws: "-".into(),
                        ..prev
                    }));
                }
                "gone" => {
                    ok(&format!(
                        "{name} died ({}) and was not restarted: {detail}",
                        d.how
                    ));
                    return Ok(None);
                }
                "held" => format!("The steward did not restart it: {detail}."),
                _ => {
                    format!("The steward tried to restart it in place, and that failed: {detail}.")
                }
            }
        }
    };
    let msg = format!(
        "steward: {name} is not running: {}. {facts} {why_not} {resume}",
        d.how
    );
    err(&msg);
    // Said once: an item already open under its key is that word.
    let sent = match t.inbox.open_fp(&ws, &key(&name), "steward", "root") {
        Some(Some(_)) => true,
        Some(None) => t.inbox.send(&ws, "root", "blocked", &key(&name), &msg),
        None => false,
    };
    if !sent {
        // root was not told: the death is news again next tick
        return Ok(Some(prev));
    }
    Ok(Some(Seen {
        pid: d.pid,
        start: d.start,
        down: now,
        ws,
        ..prev
    }))
}

#[allow(clippy::too_many_arguments)]
fn restarted(
    t: &Tick,
    name: &str,
    ws: &str,
    how: &str,
    facts: &str,
    place: &str,
    src: &str,
    session: &str,
    line: &str,
) {
    let session = if session.is_empty() {
        String::new()
    } else {
        format!(" ({session})")
    };
    let msg = format!(
        "steward: {name} died and was restarted: {how}. {facts} {place} is set to orchestrator: auto (via {src}), so the steward restarted it in place - back in its own Rex session, in its saved conversation{session}, on the model its launch line names. Whatever it was running when it died is gone. The steward restarts a dead agent at most once an hour: a second death inside the hour is reported and left down. By hand, the same restart is: cel {line} --restart"
    );
    ok(&msg);
    t.inbox.send(ws, "root", "escalation", "", &msg);
    t.inbox.send(
        ws,
        name,
        "status",
        "",
        &format!(
            "steward: your runtime died ({how}) and the steward restarted you in your saved session. {facts} Anything running then - subagents, background shells, gates, dev servers - was killed with it or left without you: re-check it and rerun only what is still needed."
        ),
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(s: &str) -> Value {
        json::parse(s).unwrap()
    }

    #[test]
    fn core_and_a_products_own_agent_are_watched_and_nothing_else() {
        let rex = |name: &str, role: &str, line: &str| {
            row(&format!(
                r#"{{"backend":"rex","name":"{name}","role":"{role}","pid":4242,"pid_start":"99","pane_id":"rex/s/b","workspace":"/w/alpha","relaunch":{line}}}"#
            ))
        };
        let orch = r#"["agent","start","orchestrator","--product","alpha","--workspace","alpha","--session-backend","rex"]"#;
        let a = Seen::of(&rex("alpha-orch", "solo", orch), 7).unwrap();
        assert_eq!(
            (a.backend.as_str(), a.pid.as_str(), a.start.as_str(), a.seen),
            ("rex", "4242", "99", 7)
        );
        assert_eq!(a.dir, "/w/alpha");
        // a solo product's agent, and a line recorded before the renames
        assert!(Seen::of(
            &rex(
                "spikes-orch",
                "solo",
                r#"["agent","start","solo","--product","spikes","--workspace","s"]"#
            ),
            0
        )
        .is_some());
        assert!(Seen::of(
            &rex(
                "old-orch",
                "solo",
                r#"["run","orchestrator","--product","old","--workspace","s"]"#
            ),
            0
        )
        .is_some());
        assert!(Seen::of(
            &rex(
                "core",
                "core",
                r#"["agent","start","core","--session-backend","rex"]"#
            ),
            0
        )
        .is_some());
        // a lane, a lead, a reviewer (no line) and a line naming no product
        for (role, line) in [
            (
                "solo",
                r#"["agent","start","solo","--product","alpha","--lane","ui","--workspace","alpha"]"#,
            ),
            (
                "lead",
                r#"["agent","start","lead","--product","alpha","--workspace","alpha"]"#,
            ),
            ("reviewer", "null"),
            ("solo", r#"["agent","start","solo","--workspace","alpha"]"#),
        ] {
            assert!(Seen::of(&rex("x", role, line), 0).is_none(), "{line}");
        }
        // an agent in a sandbox: its attach ending is its sandbox stopping
        assert!(Seen::of(
            &row(&format!(
                r#"{{"backend":"rex","name":"boxed-orch","role":"solo","sandbox":"sb-1","pid":4242,"pid_start":"99","pane_id":"rex/s/b","workspace":"/w/alpha","relaunch":{orch}}}"#
            )),
            0
        )
        .is_none());
        // herdr: by name, with a pane
        let herdr = |name: &str| {
            row(&format!(
                r#"{{"name":"{name}","pane_id":"w1:p1","cwd":"/w/alpha/repos/alpha (deleted)"}}"#
            ))
        };
        let h = Seen::of(&herdr("alpha-orch"), 3).unwrap();
        assert_eq!(
            (h.backend.as_str(), h.pid.as_str(), h.dir.as_str()),
            ("herdr", "-", "/w/alpha/repos/alpha")
        );
        assert!(Seen::of(&herdr("core"), 0).is_some());
        assert!(Seen::of(&herdr("alpha-pr-7-review"), 0).is_none());
    }

    #[test]
    fn the_record_reads_back_what_was_written() {
        let d = std::env::temp_dir().join(format!("cel-dead-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        let f = d.join("state.agents");
        let a = Seen {
            name: "alpha-orch".into(),
            backend: "rex".into(),
            pid: "4242".into(),
            start: "99".into(),
            pane: "rex/session:1/block:1".into(),
            dir: "/w/alpha".into(),
            seen: 1000,
            down: 0,
            ws: "-".into(),
        };
        let b = Seen {
            name: "core".into(),
            backend: "herdr".into(),
            pid: "-".into(),
            start: "-".into(),
            pane: "w1:p1".into(),
            dir: "/home/x/core dir".into(),
            seen: 900,
            down: 950,
            ws: "alpha".into(),
        };
        store(&f, &[a.clone(), b.clone()]).unwrap();
        assert_eq!(load(&f), [a, b]);
        // a line that is not a record is dropped, not guessed at
        std::fs::write(&f, "alpha-orch\trex\n").unwrap();
        assert_eq!(load(&f), []);
        let _ = std::fs::remove_dir_all(&d);
    }
}
