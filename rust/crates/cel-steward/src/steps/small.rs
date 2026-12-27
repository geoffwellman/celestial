//! The small steps: `yaml_warm`, `box`, `sample`, `update_check`,
//! `sessions_note_roster` and `fleet_cache_warm` (were lib/steward.sh
//! `_steward_yaml_warm`, `_steward_box`, `_steward_sample`,
//! `_steward_update_check`, `_steward_fleet_cache_warm`, and lib/run.sh's
//! `run_sessions_note_roster` loop).
//!
//! yaml_warm: the YAML every sweep reads - the registry, the manifest, each
//! workspace's workspace.yaml and its local overlay - converted once in the
//! tick's bridge shell (lib/yaml.sh `_yaml_json`, run in that shell so its
//! memo stays there), so later reads inherit it.
//!
//! box: the box sweep, on a cadence (CEL_STEWARD_BOX_WINDOW, six hours);
//! bytes freed go into the steward's state, so "how much has the janitor
//! reclaimed" has an answer.
//!
//! sample: the dashboard's memory of the box - one line a tick (load,
//! memory, swap, every pane's status, and the count of processes started
//! since boot) on a ring trimmed to CEL_SAMPLES_KEEP. A tick's line also
//! carries the services' starts of one ten-second look begun at its top,
//! when that look is done by the time the sample is written.
//!
//! update_check: is this box behind its latest release (or, on the main
//! channel, behind main)? The marker it writes is what the dashboard's build
//! chip reads; removing it when current matters as much as writing it.
//!
//! sessions_note_roster: the session of every live core, orchestrator and
//! lead, remembered so a dead one can be resumed in its own conversation.
//!
//! fleet_cache_warm: the fleet cache kept warm so the first dashboard read
//! after an idle spell serves a recent board - one detached refill, only
//! when stale; the tick never waits on it.
//!
//! Through the bridge, because the rules live in other bash: the registry,
//! `_yaml_json`, `box_sweep` and `box_human`, the version and update rules
//! (lib/version.sh), the box config (`cel_config_get`) and the session record
//! (`_run_sessions_record`).

use super::{done, tab_cells, Step};
use crate::say::{ok, warn};
use crate::state::num;
use crate::{End, Tick};
use cel_format::json::{self, Value};
use cel_proc::started::Look;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread::JoinHandle;

pub(crate) fn yaml_warm(t: &mut Tick) -> End {
    done(warm(t))
}
pub(crate) fn box_sweep(t: &mut Tick) -> End {
    done(sweep(t))
}
/// Over the tick's roster and its samples file alone, so it can run beside
/// another step. The look begun at the tick's top is written in if it is done.
pub(crate) fn sample(roster: &str, f: &Path, look: Option<LookHandle>) -> End {
    take_sample(roster, f, take_look(look).as_ref());
    End::Ok
}
/// The look at the box's starts, begun at the top of a tick: ten seconds,
/// which the sample takes once it is done. The tick's own steps run meanwhile.
/// It stays at the top: what a pass writes makes the dashboard read again, some
/// thousand short processes in a burst a minute or two later. Over 267 passes of
/// 25 December a look at the top called no service red; one two minutes in would
/// have called the dashboard red 17 times (b268).
pub(crate) const LOOK_SECS: u64 = 10;
pub(crate) type LookHandle = JoinHandle<Option<Look>>;
pub(crate) fn begin_look() -> LookHandle {
    std::thread::spawn(|| cel_proc::started::watch(Path::new("/proc"), LOOK_SECS))
}
/// The look, if it is done by now. The sample never waits for it: a look not
/// done, or one that failed, leaves the sample as it was.
/// Two limits, said here because this is where they are decided. A pass that
/// dies in the sweeps before the sample writes no sample at all (a failed step
/// ends the tick), so it writes no look either. And on a box whose pass reaches
/// the sample within ten seconds of the tick's top, the look is never done: the
/// sample is written without it, the service rule never fires there, and only
/// the total is judged.
fn take_look(h: Option<LookHandle>) -> Option<Look> {
    let h = h?;
    if !h.is_finished() {
        return None;
    }
    h.join().ok().flatten()
}
/// The samples ring: CEL_SAMPLES_FILE, else the data home's.
pub(crate) fn samples_file() -> PathBuf {
    env("CEL_SAMPLES_FILE").map_or_else(
        || xdg("XDG_DATA_HOME", ".local/share").join("cel/samples.jsonl"),
        PathBuf::from,
    )
}
pub(crate) fn update_check(t: &mut Tick) -> End {
    done(update(t))
}
pub(crate) fn sessions_note_roster(t: &mut Tick) -> End {
    done(note_roster(t))
}
pub(crate) fn fleet_cache_warm(t: &mut Tick) -> End {
    done(fleet_warm(t))
}

fn get(t: &mut Tick, name: &str) -> Step<String> {
    t.b.get(name).map_err(|e| End::Fail(crate::died(e)))
}

fn env(k: &str) -> Option<String> {
    std::env::var(k).ok().filter(|v| !v.is_empty())
}

/// `${XDG_<kind>_HOME:-$HOME/<fallback>}`.
fn xdg(kind: &str, fallback: &str) -> PathBuf {
    env(kind).map_or_else(
        || PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(fallback),
        PathBuf::from,
    )
}

/// `_yaml_json <f> >/dev/null 2>&1 || true`, in the bridge shell itself.
fn warm_one(t: &mut Tick, f: &str) -> Step<()> {
    if !f.is_empty() && Path::new(f).is_file() {
        t.ok(&["cel_bridge_quiet", "_yaml_json", f])?;
    }
    Ok(())
}

fn warm(t: &mut Tick) -> Step<()> {
    t.ok(&["cel_bridge_quiet", "cel_config_warm"])?;
    for v in ["CEL_REGISTRY", "CEL_MANIFEST"] {
        let f = get(t, v)?;
        warm_one(t, &f)?;
    }
    for ws in t.words_quiet(&["registry_names"])? {
        let r = t.ask_quiet(&["registry_path", &ws])?;
        if !r.ok() {
            continue;
        }
        for f in ["workspace.yaml", "workspace.local.yaml"] {
            warm_one(t, &format!("{}/{f}", r.out))?;
        }
    }
    Ok(())
}

fn sweep(t: &mut Tick) -> Step<()> {
    // the box key cannot collide with a PR key: those always contain a '#'
    let w = env("CEL_STEWARD_BOX_WINDOW").unwrap_or_else(|| "21600".into());
    if !t.state.due("box-sweep", num(&w) as i64) {
        return Ok(());
    }
    // a failed docker delete is already warned; still count what was freed
    t.ok(&["box_sweep", "0"])?;
    let mut freed: i64 = 0;
    for v in ["BOX_FREED_DOCKER", "BOX_FREED_CACHES", "BOX_FREED_OURS"] {
        freed += get(t, v)?.trim().parse::<i64>().unwrap_or(0);
    }
    t.state.add("box-freed-bytes", freed);
    let total = format!(
        "{:.0}",
        t.state.value("box-freed-bytes").map_or(0.0, |v| num(&v))
    );
    let a = t.ask(&["box_human", &freed.to_string()])?.out;
    let b = t.ask(&["box_human", &total])?.out;
    ok(&format!(
        "box: {a} freed this sweep, {b} since this state file began"
    ));
    Ok(())
}

/// awk's `printf "%.1f", (t-x)*100/t` (else `0`) over /proc/meminfo's two
/// fields.
fn used_pct(meminfo: &str, total: &str, free: &str) -> String {
    let (mut t, mut x) = (0.0, 0.0);
    for l in meminfo.lines() {
        let f2 = || num(l.split_whitespace().nth(1).unwrap_or(""));
        if l.starts_with(total) {
            t = f2();
        }
        if l.starts_with(free) {
            x = f2();
        }
    }
    if t > 0.0 {
        format!("{:.1}", (t - x) * 100.0 / t)
    } else {
        "0".into()
    }
}

/// `{ts, load, mem_pct, swap_pct, panes: [{cwd, status}], started, boot,
/// watch}` from the tick's roster; None where jq failed or had no input.
/// `started` is the kernel's count of processes since `boot`: `cel doctor`
/// reads the box's rate from two of them, minutes apart (b262). `watch` is
/// the services' starts of one look, `{secs, services: {name: count}}`, and
/// no agent's: an agent's work is what it does (b268).
fn sample_line(
    agents: &str,
    ts: &str,
    load: &str,
    mem: &str,
    swap: &str,
    started: Option<(u64, u64)>,
    watch: Option<&Look>,
) -> Option<String> {
    let arg = |s: &str| json::parse(s).ok();
    let (load, mem, swap) = (arg(load)?, arg(mem)?, arg(swap)?);
    let doc = json::parse(agents).ok()?;
    let agents = match &doc {
        Value::Null => Value::Null,
        Value::Obj(_) => match doc.get("result") {
            None | Some(Value::Null) => Value::Null,
            Some(r @ Value::Obj(_)) => r.get("agents").cloned().unwrap_or(Value::Null),
            Some(_) => return None,
        },
        _ => return None,
    };
    let items: Vec<Value> = match agents {
        Value::Null | Value::Bool(false) => Vec::new(),
        Value::Arr(a) => a,
        Value::Obj(o) => o.into_iter().map(|(_, v)| v).collect(),
        _ => return None,
    };
    let mut panes = Vec::with_capacity(items.len());
    for a in &items {
        let field = |k: &str| match a {
            Value::Obj(_) => Some(a.get(k).cloned().unwrap_or(Value::Null)),
            Value::Null => Some(Value::Null),
            _ => None,
        };
        panes.push(Value::obj([
            ("cwd", field("cwd")?),
            ("status", field("agent_status")?),
        ]));
    }
    let mut line = vec![
        ("ts", Value::str(ts)),
        ("load", load),
        ("mem_pct", mem),
        ("swap_pct", swap),
        ("panes", Value::Arr(panes)),
    ];
    if let Some((n, boot)) = started {
        line.push(("started", arg(&n.to_string())?));
        line.push(("boot", arg(&boot.to_string())?));
    }
    if let Some(look) = watch {
        let services = look
            .services()
            .map(|(name, n)| (name, Value::Num(n.to_string())));
        line.push((
            "watch",
            Value::obj([
                ("secs", Value::Num(look.secs.to_string())),
                ("services", Value::obj(services)),
            ]),
        ));
    }
    Some(Value::obj(line).compact())
}

fn take_sample(agents: &str, f: &Path, look: Option<&Look>) {
    let keep = env("CEL_SAMPLES_KEEP").unwrap_or_else(|| "2000".into());
    let load = match std::fs::read_to_string("/proc/loadavg") {
        Ok(s) => s.split_whitespace().next().unwrap_or("").to_string(),
        Err(_) => "0".into(),
    };
    let (mem, swap) = match std::fs::read_to_string("/proc/meminfo") {
        Ok(m) => (
            used_pct(&m, "MemTotal", "MemAvailable"),
            used_pct(&m, "SwapTotal", "SwapFree"),
        ),
        Err(_) => ("0".into(), "0".into()),
    };
    let or0 = |s: String| if s.is_empty() { "0".to_string() } else { s };
    let ts = cel_format::time::iso_utc(cel_format::time::epoch_secs());
    if let Some(d) = f.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(f)
    else {
        return;
    };
    let (load, mem, swap) = (or0(load), or0(mem), or0(swap));
    // jq refuses a non-JSON --argjson whatever its input
    if [&load, &mem, &swap].iter().any(|s| json::parse(s).is_err()) {
        return;
    }
    let mut line = None;
    if !agents.is_empty() {
        let started = std::fs::read_to_string("/proc/stat")
            .ok()
            .and_then(|s| cel_proc::started::counted(&s));
        match sample_line(agents, &ts, &load, &mem, &swap, started, look) {
            Some(l) => line = Some(l),
            None => return,
        }
    }
    if let Some(l) = line {
        use std::io::Write;
        if file.write_all(format!("{l}\n").as_bytes()).is_err() {
            return;
        }
    }
    drop(file);
    trim(f, &keep);
}

/// `[ "$(wc -l < f)" -gt keep ] && tail -n keep f > f.tmp && mv f.tmp f`.
fn trim(f: &Path, keep: &str) {
    let Ok(keep) = keep.trim().parse::<usize>() else {
        return;
    };
    let Ok(text) = std::fs::read(f) else { return };
    if text.iter().filter(|b| **b == b'\n').count() <= keep {
        return;
    }
    let body = text.strip_suffix(b"\n").unwrap_or(&text);
    let lines: Vec<&[u8]> = body.split(|b| *b == b'\n').collect();
    let mut out = lines[lines.len().saturating_sub(keep)..].join(&b'\n');
    if text.ends_with(b"\n") && keep > 0 {
        out.push(b'\n');
    }
    let tmp = PathBuf::from(format!("{}.tmp", f.display()));
    if std::fs::write(&tmp, out).is_ok() {
        let _ = std::fs::rename(&tmp, f);
    }
}

fn update(t: &mut Tick) -> Step<()> {
    let dir = env("CEL_UPDATE_DIR").map_or_else(
        || xdg("XDG_DATA_HOME", ".local/share").join("cel/update"),
        PathBuf::from,
    );
    let marker = dir.join("available");
    // `chan="$(cel_config_get update channel)"` under errexit
    let chan = t.ask(&["cel_config_get", "update", "channel"])?;
    if !chan.ok() {
        return Err(End::Fail(chan.status));
    }
    if chan.out == "main" {
        // On the main channel the tag never moves: what the box needs to
        // hear is the distance and the sha its build came from.
        let root = std::env::var("CEL_ROOT").unwrap_or_default();
        let _ = Command::new("git")
            .args(["-C", &root, "fetch", "-q", "origin", "main"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let n = t.ask(&["cel_commits_behind_main"])?;
        if !n.ok() {
            return Err(End::Fail(n.status));
        }
        let n = n.out;
        if n.trim().parse::<i64>().is_ok_and(|x| x > 0) {
            let sha = t.ask(&["cel_build_sha"])?.out;
            write_marker(&dir, &marker, &format!("main+{n} {sha}\n"))?;
            let line = t.ask(&["cel_build_line"])?.out;
            warn(&format!(
                "{n} new commits on celestial main since {line} - run: cel update --check"
            ));
            // A STATUS line, and exactly one: nobody has to answer it.
            for ws in t.words_quiet(&["registry_names"])? {
                let sha = t.ask(&["cel_build_sha"])?.out;
                t.inbox.raise(
                    &ws,
                    "cel-update",
                    "status",
                    &format!("steward: {n} new commits on celestial main since your build ({sha}) - cel update --check lists them, cel update takes them"),
                );
            }
        } else {
            let _ = std::fs::remove_file(&marker);
            for ws in t.words_quiet(&["registry_names"])? {
                t.inbox.clear(
                    &ws,
                    "cel-update",
                    "celestial is level with main again",
                    "root",
                );
            }
        }
        return Ok(());
    }
    let v = t.ask(&["cel_version"])?;
    if !v.ok() {
        return Err(End::Fail(v.status));
    }
    let latest = t.ask(&["cel_latest_remote_version"])?;
    if !latest.ok() {
        return Err(End::Fail(latest.status));
    }
    let (v, latest) = (v.out, latest.out);
    // origin could not be asked: what the last answer left stands
    if latest.is_empty() {
        return Ok(());
    }
    if t.ok(&["cel_version_lt", &v, &latest])? {
        write_marker(&dir, &marker, &format!("{latest}\n"))?;
        warn(&format!(
            "celestial v{latest} is out (installed v{v}) - run: cel update"
        ));
    } else {
        let _ = std::fs::remove_file(&marker);
    }
    Ok(())
}

/// `mkdir -p "$dir" && printf ... >"$dir/available"` under errexit.
fn write_marker(dir: &Path, marker: &Path, text: &str) -> Step<()> {
    std::fs::create_dir_all(dir)
        .and_then(|()| std::fs::write(marker, text))
        .map_err(|_| End::Fail(1))
}

/// `run_sessions_note_roster`'s rows: every agent named `*-orch`, `*-lead`
/// or `core` with a session - `[cwd, session, runtime] | @tsv`, read back by
/// `IFS=$'\t' read -r cwd sess rt`. Any value jq could not read ends them.
fn roster_sessions(agents: &str) -> Vec<Vec<String>> {
    let mut rows = Vec::new();
    let Ok(doc) = json::parse(agents) else {
        return rows;
    };
    let items: Vec<Value> = match doc.get("result").and_then(|r| r.get("agents")) {
        Some(Value::Arr(a)) => a.clone(),
        Some(Value::Obj(o)) => o.iter().map(|(_, v)| v.clone()).collect(),
        _ => return rows,
    };
    let text = |v: Option<&Value>| match v {
        None | Some(Value::Null) => String::new(),
        Some(x) => x.interp(),
    };
    for a in &items {
        match a {
            Value::Obj(_) => {}
            Value::Null => continue,
            _ => break,
        }
        let name = match a.get("name") {
            None | Some(Value::Null | Value::Bool(false)) => String::new(),
            Some(Value::Str(s)) => s.clone(),
            Some(_) => break,
        };
        if !(name.ends_with("-orch") || name.ends_with("-lead") || name == "core") {
            continue;
        }
        let sess = match a.get("agent_session") {
            None | Some(Value::Null) => None,
            Some(s @ Value::Obj(_)) => s.get("value").cloned(),
            Some(_) => break,
        };
        let sess = match sess {
            None | Some(Value::Null | Value::Bool(false)) => continue,
            Some(Value::Str(s)) if s.is_empty() => continue,
            Some(s) => s,
        };
        let cwd = match a.get("cwd") {
            Some(c) if c.truthy() => c.interp(),
            _ => String::new(),
        };
        let rt = match a.get("agent") {
            Some(c) if c.truthy() => c.interp(),
            _ => String::new(),
        };
        let line = format!(
            "{}\t{}\t{}",
            super::mailbox::tsv(&cwd),
            super::mailbox::tsv(&text(Some(&sess))),
            super::mailbox::tsv(&rt)
        );
        rows.push(tab_cells(&line, 3));
    }
    rows
}

/// `_run_sessions_file` (lib/rex.sh): where the box remembers each folder's last
/// session, read here the way the shell reads it.
fn sessions_record() -> PathBuf {
    if let Some(f) = env("CEL_ORCH_SESSIONS") {
        return PathBuf::from(f);
    }
    if env("CEL_TESTING").is_some() {
        let tmp = env("TMPDIR").unwrap_or_else(|| "/tmp".into());
        return PathBuf::from(tmp).join("cel-orch-sessions.json");
    }
    xdg("XDG_STATE_HOME", ".local/state").join("cel/orch-sessions.json")
}

/// Whether the record already holds every row `_run_sessions_record` would
/// write (b281): each row's folder keys an object with the same session and
/// runtime. Then the writes would leave the record as it is, so nothing is
/// written. No record, or one that is not an object, holds nothing: the rows
/// are written as they always were. A repeated key is the one jq keeps (the last).
fn record_holds(rows: &[Vec<String>], doc: Option<&Value>) -> bool {
    let Some(Value::Obj(pairs)) = doc else {
        return false;
    };
    rows.iter().all(|r| {
        pairs
            .iter()
            .find(|(k, _)| *k == r[0])
            .is_some_and(|(_, e)| {
                e.get_str("session") == Some(r[1].as_str())
                    && e.get_str("runtime") == Some(r[2].as_str())
            })
    })
}

fn note_roster(t: &mut Tick) -> Step<()> {
    let rows: Vec<Vec<String>> = roster_sessions(&t.agents)
        .into_iter()
        .filter(|r| !r[0].is_empty() && !r[1].is_empty())
        .collect();
    if rows.is_empty() {
        return Ok(());
    }
    let doc = std::fs::read_to_string(sessions_record())
        .ok()
        .and_then(|s| json::parse(&s).ok());
    if record_holds(&rows, doc.as_ref()) {
        return Ok(());
    }
    for r in &rows {
        t.ok(&["_run_sessions_record", &r[0], &r[1], &r[2]])?;
    }
    Ok(())
}

fn fleet_warm(t: &mut Tick) -> Step<()> {
    let secs = match env("CEL_FLEET_CACHE_SECS") {
        Some(v) => v,
        None => t.ask(&["cel_config_get", "fleet", "cache_secs"])?.out,
    };
    let secs: u64 = if !secs.is_empty() && secs.bytes().all(|b| b.is_ascii_digit()) {
        match secs.parse() {
            Ok(s) => s,
            Err(_) => return Ok(()),
        }
    } else {
        30
    };
    if secs == 0 {
        return Ok(());
    }
    let dir = env("CEL_CACHE").map_or_else(
        || xdg("XDG_CACHE_HOME", ".cache").join("cel"),
        PathBuf::from,
    );
    let _ = std::fs::create_dir_all(&dir);
    let file = format!("{}/fleet.json", dir.display());
    if young(Path::new(&file), secs) {
        return Ok(());
    }
    let root = std::env::var("CEL_ROOT").unwrap_or_default();
    let _ = Command::new("setsid")
        .args([
            "bash",
            "-c",
            r#". "$1/lib/common.sh"; . "$1/lib/fleet.sh"; _fleet_refill "$2" "$3" "$4""#,
            "_",
            &root,
            &file,
            "",
            &secs.to_string(),
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    Ok(())
}

/// `_fleet_cache_young`: a fleet document (`.workspaces` an array) younger
/// than `secs`.
fn young(f: &Path, secs: u64) -> bool {
    let Ok(m) = std::fs::metadata(f) else {
        return false;
    };
    if m.len() == 0 {
        return false;
    }
    let doc = std::fs::read_to_string(f)
        .ok()
        .and_then(|s| json::parse(&s).ok());
    if !matches!(
        doc.as_ref().and_then(|d| d.get("workspaces")),
        Some(Value::Arr(_))
    ) {
        return false;
    }
    let mtime = m
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_secs() as i64);
    cel_format::time::epoch_secs() - mtime < secs as i64
}

#[cfg(test)]
mod tests {
    use super::*;
    use cel_proc::started::{Kind, Seen};

    #[test]
    fn a_sample_line_is_what_jq_printed() {
        let a = r#"{"result":{"agents":[{"cwd":"/a","agent_status":"idle"},{"pane_id":"x"}]}}"#;
        assert_eq!(
            sample_line(a, "T", "0.50", "45.0", "0", None, None).unwrap(),
            r#"{"ts":"T","load":0.50,"mem_pct":45.0,"swap_pct":0,"panes":[{"cwd":"/a","status":"idle"},{"cwd":null,"status":null}]}"#
        );
        assert_eq!(
            sample_line("{}", "T", "1", "2", "3", Some((123456, 1796000000)), None).unwrap(),
            r#"{"ts":"T","load":1,"mem_pct":2,"swap_pct":3,"panes":[],"started":123456,"boot":1796000000}"#
        );
        assert!(sample_line("{", "T", "1", "2", "3", None, None).is_none());
        assert!(
            sample_line(r#"{"result":{"agents":3}}"#, "T", "1", "2", "3", None, None).is_none()
        );
    }

    /// The watch's services and their counts, and no agent, the steward's own
    /// units, or a process with no unit.
    #[test]
    fn a_sample_carries_the_services_counts_and_no_agent() {
        let look = Look {
            secs: 10,
            started: 9,
            by: vec![
                Seen {
                    name: "widget-orch".into(),
                    kind: Kind::Agent,
                    n: 330,
                },
                Seen {
                    name: "cel-dash".into(),
                    kind: Kind::Service,
                    n: 610,
                },
                Seen {
                    name: "cel-steward".into(),
                    kind: Kind::Steward,
                    n: 500,
                },
                Seen {
                    name: "other".into(),
                    kind: Kind::Other,
                    n: 3,
                },
            ],
        };
        assert_eq!(
            sample_line("{}", "T", "1", "2", "3", Some((9, 1796000000)), Some(&look)).unwrap(),
            r#"{"ts":"T","load":1,"mem_pct":2,"swap_pct":3,"panes":[],"started":9,"boot":1796000000,"watch":{"secs":10,"services":{"cel-dash":610}}}"#
        );
    }

    /// A watch that failed, or is not done when its sample is written, leaves
    /// the sample as it was; the sample never waits for it.
    #[test]
    fn a_watch_that_failed_or_is_not_done_leaves_the_sample_as_it_was() {
        use std::time::Duration;
        let old = r#"{"ts":"T","load":1,"mem_pct":2,"swap_pct":3,"panes":[],"started":9,"boot":1796000000}"#;
        let failed = std::thread::spawn(|| -> Option<Look> { panic!("no /proc") });
        while !failed.is_finished() {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(take_look(Some(failed)).is_none());
        let not_done = std::thread::spawn(|| {
            std::thread::sleep(Duration::from_secs(30));
            None
        });
        assert!(take_look(Some(not_done)).is_none());
        assert!(take_look(None).is_none());
        assert_eq!(
            sample_line("{}", "T", "1", "2", "3", Some((9, 1796000000)), None).unwrap(),
            old
        );
    }

    #[test]
    fn a_finished_watch_is_taken_into_its_sample() {
        use std::time::Duration;
        let done = std::thread::spawn(|| {
            Some(Look {
                secs: 10,
                started: 1,
                by: Vec::new(),
            })
        });
        while !done.is_finished() {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(take_look(Some(done)).map(|l| l.started), Some(1));
    }

    #[test]
    fn memory_use_is_awks() {
        let m = "MemTotal: 1000 kB\nMemAvailable: 250 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n";
        assert_eq!(used_pct(m, "MemTotal", "MemAvailable"), "75.0");
        assert_eq!(used_pct(m, "SwapTotal", "SwapFree"), "0");
    }

    #[test]
    fn the_ring_keeps_its_newest_lines() {
        let f = std::env::temp_dir().join(format!("cel-steward-ring-{}", std::process::id()));
        std::fs::write(&f, "1\n2\n3\n4\n").unwrap();
        trim(&f, "2");
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "3\n4\n");
        trim(&f, "5");
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "3\n4\n");
        std::fs::remove_file(f).unwrap();
    }

    #[test]
    fn sessions_are_noted_for_orchestrators_leads_and_core() {
        let a = r#"{"result":{"agents":[
          {"name":"w-orch","cwd":"/w","agent_session":{"value":"s1"},"agent":"omp"},
          {"name":"w-lead","cwd":"/l","agent_session":{"value":""}},
          {"name":"core","cwd":"/c","agent_session":{"value":"s3"}},
          {"name":"worker","cwd":"/x","agent_session":{"value":"s4"}}]}}"#;
        assert_eq!(
            roster_sessions(a),
            vec![vec!["/w", "s1", "omp"], vec!["/c", "s3", ""]]
        );
        assert!(roster_sessions("").is_empty());
    }

    // An agent with no cwd and no runtime writes two empty cells of the row
    // `roster_sessions` builds; its session must stay in the session cell.
    #[test]
    fn a_roster_session_row_keeps_its_empty_cwd_and_runtime_in_place() {
        let a = r#"{"result":{"agents":[{"name":"w-orch","agent_session":{"value":"s1"}}]}}"#;
        assert_eq!(roster_sessions(a), vec![vec!["", "s1", ""]]);
    }

    fn rows(v: &[(&str, &str, &str)]) -> Vec<Vec<String>> {
        v.iter()
            .map(|(c, s, r)| vec![c.to_string(), s.to_string(), r.to_string()])
            .collect()
    }

    fn record(text: &str) -> Option<Value> {
        json::parse(text).ok()
    }

    /// The rows the record holds, extra folders and all, are left alone.
    #[test]
    fn a_record_holding_every_row_is_left_alone() {
        let doc = record(
            r#"{"/w":{"session":"s1","runtime":"omp"},"/c":{"session":"s3","runtime":""},"/x":{"session":"x","runtime":"omp"}}"#,
        );
        assert!(record_holds(
            &rows(&[("/w", "s1", "omp"), ("/c", "s3", "")]),
            doc.as_ref()
        ));
    }

    /// Each input alone: a changed session, a changed runtime, a folder the
    /// record lacks, an entry in the old bare form, one without its runtime.
    #[test]
    fn a_row_the_record_does_not_hold_is_written() {
        let doc = record(r#"{"/w":{"session":"s1","runtime":"omp"}}"#);
        assert!(!record_holds(&rows(&[("/w", "s2", "omp")]), doc.as_ref()));
        assert!(!record_holds(
            &rows(&[("/w", "s1", "claude")]),
            doc.as_ref()
        ));
        assert!(!record_holds(&rows(&[("/c", "s1", "omp")]), doc.as_ref()));
        let bare = record(r#"{"/w":"s1"}"#);
        assert!(!record_holds(&rows(&[("/w", "s1", "omp")]), bare.as_ref()));
        let no_runtime = record(r#"{"/w":{"session":"s1"}}"#);
        assert!(!record_holds(
            &rows(&[("/w", "s1", "omp")]),
            no_runtime.as_ref()
        ));
    }

    /// No record, a record that is not JSON, and one that is not an object,
    /// hold nothing.
    #[test]
    fn a_record_that_cannot_be_read_holds_nothing() {
        assert!(!record_holds(&rows(&[("/w", "s1", "omp")]), None));
        assert!(!record_holds(
            &rows(&[("/w", "s1", "omp")]),
            record("[]").as_ref()
        ));
        assert!(!record_holds(
            &rows(&[("/w", "s1", "omp")]),
            record("{").as_ref()
        ));
    }

    /// Of a repeated folder, the last pair is the one the record means.
    #[test]
    fn a_repeated_folder_answers_with_its_last_pair() {
        let doc = record(
            r#"{"/w":{"session":"old","runtime":"omp"},"/w":{"session":"s1","runtime":"omp"}}"#,
        );
        assert!(record_holds(&rows(&[("/w", "s1", "omp")]), doc.as_ref()));
        assert!(!record_holds(&rows(&[("/w", "old", "omp")]), doc.as_ref()));
    }
}
