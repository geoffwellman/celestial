//! `servers`, `services`, `serve_sweep` and `preview_sweep` (were
//! lib/steward.sh `_steward_servers` and `_steward_services` with its
//! helpers, lib/serve.sh `serve_sweep` with `_serve_sweep_permanent`, and
//! lib/preview.sh `preview_sweep` with `_steward_preview_sweep`).
//!
//! Through the bridge, because the rules live in other bash: starting the
//! box's servers (`cmd_dash --ensure`, `cmd_pages --ensure`), where the
//! public shares live (`_pages_public_root`), a service's declaration, port,
//! probe, restart and pane (`_svc_declared`, `_svc_box`, `svc_port_of_url`,
//! `svc_listening`, `svc_health_ok`, `svc_restart`, `svc_logs`), the serve
//! registry's clock, files, config and liveness (`_serve_now`,
//! `_serve_state`, `_serve_file`, `cel_config_get`, `boxguard_pressure`,
//! `_serve_mark_request`, `_serve_pid_live`, `_serve_unit_state`,
//! `serve_unit_stop`), and a preview's teardown and its PR's state
//! (`_preview_state`, `_preview_teardown`, `_preview_gh`, `cel_agent_list`).

use super::{done, raw, raw_or, Step};
use crate::say::{err, ok, warn};
use crate::state::{word, State};
use crate::{End, Tick};
use cel_format::json::{self, Value};
use cel_format::time::epoch_secs;
use std::path::{Path, PathBuf};

/// `<dir>/*<suffix>` as bash globs it: no dot files, sorted.
fn glob(dir: &str, suffix: &str) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(dir)
        .map(|rd| {
            rd.filter_map(|e| e.ok())
                .filter(|e| {
                    let n = e.file_name();
                    let n = n.to_string_lossy();
                    !n.starts_with('.') && n.ends_with(suffix) && n.len() > suffix.len()
                })
                .map(|e| e.path())
                .collect()
        })
        .unwrap_or_default();
    v.sort();
    v
}

/// The step's say on stdout of what a bash helper printed (`$( )` took its
/// trailing newlines).
fn echo(s: &str) {
    if !s.is_empty() {
        crate::out(&format!("{s}\n"));
    }
}

// --- the box's own servers ------------------------------------------------------

pub(crate) fn servers(t: &mut Tick) -> End {
    done(servers_(t))
}

/// `date -u -d <ts> +%s`: the plane writes `...Z`; anything else is asked of
/// date itself. None when it cannot say.
fn utc_epoch(ts: &str) -> Option<i64> {
    if let Some(s) = cel_format::time::parse_iso(ts).filter(|_| ts.ends_with('Z')) {
        return Some(s);
    }
    let o = std::process::Command::new("date")
        .args(["-u", "-d", ts, "+%s"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    if !o.status.success() {
        return None;
    }
    String::from_utf8_lossy(&o.stdout).trim().parse().ok()
}

/// ONE dashboard for the box, ensured once; expired public shares swept (a
/// token dir left on disk is a document in an internet-reachable root); the
/// pages servers, box services with no owning pane, brought back. The dash
/// is ensured in a subshell: its prerequisites are reported with die(), and
/// one missing tool must not end the tick.
fn servers_(t: &mut Tick) -> Step<()> {
    if !t.ask_quiet(&["cmd_dash", "--ensure"])?.ok() {
        let port = t.ask(&["dash_port"])?.out;
        err(&format!(
            "dash (port {port}) is down and would not start - cel dash --ensure"
        ));
    }
    let pubroot = t.ask(&["_pages_public_root"])?.out;
    let mut bad = Vec::new();
    if Path::new(&pubroot).is_dir() {
        let mut n = 0;
        let mut dirs: Vec<PathBuf> = std::fs::read_dir(&pubroot)
            .map(|rd| {
                rd.filter_map(|e| e.ok())
                    .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
                    .map(|e| e.path())
                    .filter(|p| p.is_dir())
                    .collect()
            })
            .unwrap_or_default();
        dirs.sort();
        for d in dirs {
            let m = d.join(".share.json");
            if !m.is_file() {
                continue;
            }
            // A record that cannot be read is left in place and said once per
            // file and cause; the sweep, and the tick, go on (one bad file
            // once ended every tick, under the bash's errexit).
            let v = match std::fs::read_to_string(&m)
                .map_err(|e| e.to_string())
                .and_then(|s| json::parse(&s))
            {
                Ok(v) => v,
                Err(e) => {
                    let key = format!("{SHARE_WARNED}{}", word(&m.to_string_lossy()));
                    if t.state.news(&key, &e) {
                        warn(&format!(
                            "public share record {} cannot be read ({e}) - its share is left in place and not swept until it can be",
                            m.display()
                        ));
                    }
                    bad.push(key);
                    continue;
                }
            };
            let exp = raw_or(&v, "expires", "");
            if exp.is_empty() {
                continue;
            }
            if utc_epoch(&exp).unwrap_or(9_999_999_999) < epoch_secs() {
                let gone = if d.is_symlink() {
                    std::fs::remove_file(&d)
                } else {
                    std::fs::remove_dir_all(&d)
                };
                if gone.is_ok() {
                    n += 1;
                }
            }
        }
        if n > 0 {
            ok(&format!("swept {n} expired public share(s)"));
        }
    }
    // a record that reads again (or is gone) may be said again if it breaks;
    // with nothing recorded the state file is not touched (nor created)
    if t.state.any(SHARE_WARNED) {
        t.state.forget_unseen(SHARE_WARNED, &bad);
    }
    if !t.ok(&["cel_bridge_quiet", "cmd_pages", "--ensure"])? {
        err("pages server is down and would not start - cel pages --ensure");
    }
    if !t.ok(&["cel_bridge_quiet", "cmd_pages", "--public", "--ensure"])? {
        err("public pages server is down and would not start - cel pages --public --ensure");
    }
    Ok(())
}

/// The state keys of the warnings said once per cause: an unreadable share
/// record (`<prefix><path>`), the services' down counts that could not be
/// written (`<prefix><file>`).
const SHARE_WARNED: &str = "warned-share:";
const SVC_WARNED: &str = "warned-services-state:";

// --- declared services ------------------------------------------------------------

/// A service with a `health:` path is the only thing on this box that can be
/// asked whether it is working - so it is asked, once per tick. ONE down tick
/// is a restart, a deploy, a laptop lid; TWO CONSECUTIVE is a service that is
/// not coming back on its own, and root hears about it. The down count lives
/// beside the nudge state (`<state>.services`, or CEL_STEWARD_SVC_STATE).
pub(crate) fn services(t: &mut Tick) -> End {
    done(services_(t))
}

fn services_(t: &mut Tick) -> Step<()> {
    let file = std::env::var_os("CEL_STEWARD_SVC_STATE")
        .filter(|f| !f.is_empty())
        .map_or_else(
            || {
                let mut p = t.state.path().as_os_str().to_owned();
                p.push(".services");
                PathBuf::from(p)
            },
            PathBuf::from,
        );
    let counts = State::new(file);
    // A down count that cannot be written does not end the tick: the probes
    // go on, and the file and the first write's error are said once per
    // cause. Only the count is lost: a service may go unescalated meanwhile.
    let mut failed = None;
    for ws in t.registry_names()? {
        let wsdir = t.ask(&["registry_path", &ws])?.out;
        services_for(t, &counts, &ws, &wsdir, &mut failed)?;
    }
    // ...and the box's own: the services no workspace declares.
    services_for(t, &counts, "box", "", &mut failed)?;
    let Some(e) = failed else {
        if t.state.any(SVC_WARNED) {
            t.state.forget_unseen(SVC_WARNED, &[]);
        }
        return Ok(());
    };
    let key = format!("{SVC_WARNED}{}", word(&counts.path().to_string_lossy()));
    t.state
        .forget_unseen(SVC_WARNED, std::slice::from_ref(&key));
    if t.state.news(&key, &e) {
        warn(&format!(
            "could not record the services' down counts in {} ({e}) - a service that stays down may not be escalated until they can be",
            counts.path().display()
        ));
    }
    Ok(())
}

/// One workspace, or the box (`box`, no directory). A box service's blocker
/// goes to root in the first registered workspace: no agent reads a `box`
/// mailbox.
fn services_for(
    t: &mut Tick,
    counts: &State,
    ws: &str,
    wsdir: &str,
    failed: &mut Option<String>,
) -> Step<()> {
    let mws = if ws == "box" {
        let first = t.ask_quiet(&["registry_names"])?.out;
        Some(first.split('\n').next().unwrap_or(""))
            .filter(|f| !f.is_empty())
            .unwrap_or("box")
            .to_string()
    } else {
        if wsdir.is_empty() || !Path::new(wsdir).join("workspace.yaml").is_file() {
            return Ok(());
        }
        ws.to_string()
    };
    let list = if ws == "box" {
        t.ask(&["_svc_box"])?.out
    } else {
        t.ask(&["_svc_declared", wsdir])?.out
    };
    for e in list.split('\n') {
        if e.is_empty() {
            continue;
        }
        let Ok(v) = json::parse(e) else {
            return Err(End::Fail(2));
        };
        // No health path, no opinion: an open port is no evidence a service
        // works, and a blocker raised on a guess earns the watcher no hearing.
        let health = raw_or(&v, "health", "");
        if health.is_empty() {
            continue;
        }
        let (name, url) = (raw(&v, "name"), raw(&v, "url"));
        let restart = raw_or(&v, "restart", "");
        let port = t.ask(&["svc_port_of_url", &url])?.out;
        let key = format!("{ws}/{name}");
        let rec = counts.record(&key);
        let n = |i: usize| rec.get(i).map_or(0, |s| crate::state::num(s) as i64);
        let (mut count, mut restarted) = (n(0), n(1));
        let hauth = raw_or(&v, "health_auth", "");
        let fp = format!("service-{ws}-{name}");
        if t.ok(&["svc_listening", &port])? && t.ok(&["svc_health_ok", &port, &health, &hauth])? {
            if let Err(e) = counts.set(&key, &["0", "0"]) {
                failed.get_or_insert(e.to_string());
            }
            if count >= 2 {
                t.inbox.clear(
                    &mws,
                    &fp,
                    &format!("{name} is answering on :{port} again"),
                    "root",
                );
            }
            continue;
        }
        count += 1;
        let mut note = "";
        if count >= 2 && restart == "auto" && restarted == 0 {
            // ONE restart per condition, not one per tick: a service that dies
            // on start would otherwise be restarted every five minutes forever.
            t.ask_quiet(&["svc_restart", wsdir, &name])?;
            restarted = 1;
            note = " I restarted it once (restart: auto) and it did not come back.";
        }
        if let Err(e) = counts.set(&key, &[&count.to_string(), &restarted.to_string()]) {
            failed.get_or_insert(e.to_string());
        }
        if count < 2 {
            warn(&format!(
                "{ws}: {name} did not answer on :{port} (first miss)"
            ));
            continue;
        }
        // the pane's last line that is not blank (`svc_logs ... 20 | sed
        // '/^[[:space:]]*$/d' | tail -1`): "builder is down" is an alarm,
        // "builder is down: EADDRINUSE 4322" is a fix
        let logs = t.ask_quiet(&["svc_logs", wsdir, &name, "20"])?.out;
        let last = logs
            .split('\n')
            .rfind(|l| !l.bytes().all(|b| b" \t\r\x0b\x0c".contains(&b)))
            .unwrap_or("")
            .to_string();
        // A box service is addressed without --workspace: it has none.
        let wh = if ws == "box" {
            String::new()
        } else {
            format!(" --workspace {ws}")
        };
        let msg = format!("steward: service {name} ({ws}) is down - nothing answered {health} on :{port} for two consecutive ticks.{note} Last line of its pane: {}. Start it with 'cel services start {name}{wh}' or read it with 'cel services logs {name}{wh}'.", if last.is_empty() { "nothing to read" } else { &last });
        err(&msg);
        t.inbox.raise(&mws, &fp, "blocked", &msg);
    }
    Ok(())
}

// --- the serve registry -----------------------------------------------------------

/// A registered server is stopped when its worktree is gone, its TTL ran
/// out, or nothing asked it anything for the idle window (shorter under
/// memory pressure); a pid that exited or was reused is dropped at once.
/// A PERMANENT one is never stopped: only whether it is still there is asked.
pub(crate) fn serve_sweep(t: &mut Tick) -> End {
    done(serve_sweep_(t))
}

/// `$(( text ))` of a whole number as jq printed it: a name (null) is 0.
fn arith(s: &str) -> i64 {
    s.parse().unwrap_or(0)
}

/// `jq -c . <file>`, None when it does not parse.
fn row_of(f: &Path) -> Option<Value> {
    json::parse(&std::fs::read_to_string(f).ok()?).ok()
}

/// `[[ $s =~ ^[1-9][0-9]*$ ]]`.
fn positive(s: &str) -> bool {
    cel_proc::procfs::digits(s) && !s.starts_with('0')
}

/// An idle window in seconds: the variable's hours, else the config's
/// (`serve.<key>`), else the default - whole hours from 1 up.
fn idle_window(t: &mut Tick, var: &str, key: &str, default: i64) -> Step<i64> {
    let h = match std::env::var(var).ok().filter(|v| !v.is_empty()) {
        Some(v) => v,
        None => t.ask_quiet(&["cel_config_get", "serve", key])?.out,
    };
    let h = if positive(&h) {
        h.parse().unwrap_or(default)
    } else {
        default
    };
    Ok(h * 3600)
}

/// A server with an established connection on its port was asked something
/// now (`_serve_mark_request`): a dev server's own clients never call `cel
/// serve request`. With no `ss` on the box, nothing is marked.
fn refresh_connections(t: &mut Tick) -> Step<()> {
    if !crate::have("ss") {
        return Ok(());
    }
    let now = t.ask(&["_serve_now"])?.out.parse::<i64>().ok();
    let dir = t.ask(&["_serve_state"])?.out;
    for f in glob(&dir, ".json") {
        let Some(row) = f.is_file().then(|| row_of(&f)).flatten() else {
            continue;
        };
        let port = raw_or(&row, "port", "0");
        if !positive(&port) {
            continue;
        }
        let active = std::process::Command::new("ss")
            .args([
                "-Htn",
                "state",
                "established",
                &format!("( sport = :{port} )"),
            ])
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .output()
            .map_or(0, |o| o.stdout.iter().filter(|c| **c == b'\n').count());
        if active == 0 {
            continue;
        }
        let last = match row.get("last_request_at") {
            Some(x) if x.truthy() => x.interp(),
            _ => raw(&row, "started_at"),
        };
        if let (Ok(l), Some(n)) = (last.parse::<i64>(), now) {
            if l < n {
                t.ask(&["_serve_mark_request", &raw(&row, "name")])?;
            }
        }
    }
    Ok(())
}

fn serve_sweep_(t: &mut Tick) -> Step<()> {
    refresh_connections(t)?;
    let now = arith(&t.ask(&["_serve_now"])?.out);
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let mut idle = match env("CEL_SERVE_IDLE_SECONDS") {
        Some(v) => arith(&v),
        None => idle_window(t, "CEL_SERVE_IDLE_HOURS", "idle_hours", 6)?,
    };
    if t.ok(&["cel_bridge_quiet", "boxguard_pressure"])? {
        idle = match env("CEL_SERVE_PRESSURE_IDLE_SECONDS") {
            Some(v) => arith(&v),
            None => idle_window(t, "CEL_SERVE_PRESSURE_IDLE_HOURS", "pressure_idle_hours", 1)?,
        };
    }
    let dir = t.ask(&["_serve_state"])?.out;
    for f in glob(&dir, ".json") {
        if !f.is_file() {
            continue;
        }
        let Some(row) = row_of(&f) else { continue };
        if raw_or(&row, "permanent", "false") == "true" {
            permanent(t, &f, &row, now)?;
            continue;
        }
        let kind = raw_or(&row, "kind", "unit");
        let c = row.compact();
        let (name, owner, ws) = (
            raw(&row, "name"),
            raw(&row, "owner"),
            raw(&row, "workspace"),
        );
        // a pid that exited or was reused is gone at once, whatever its clock
        if kind == "pid" && !t.ok(&["_serve_pid_live", &c])? {
            let _ = std::fs::remove_file(&f);
            let msg = format!("steward: your registered server {name} is gone (pid {} exited, or its pid was reused) - its registration is dropped and nothing was stopped.", raw(&row, "pid"));
            t.inbox
                .send(&ws, &owner, "status", &format!("serve-gone-{name}"), &msg);
            warn(&msg);
            continue;
        }
        let unit = raw(&row, "unit");
        let worktree = raw(&row, "worktree");
        let started = arith(&raw(&row, "started_at"));
        let ttl = arith(&raw(&row, "ttl_seconds"));
        let last = match row.get("last_request_at") {
            Some(x) if x.truthy() => arith(&x.interp()),
            _ => started,
        };
        let reason = if !worktree.is_empty() && !Path::new(&worktree).is_dir() {
            "worktree is gone".to_string()
        } else if now - started >= ttl {
            "TTL expired".to_string()
        } else if now - last >= idle {
            format!("no request for {} hours", idle / 3600)
        } else {
            continue;
        };
        if kind == "pid" {
            let pid = raw(&row, "pid");
            if !t.ok(&["_serve_pid_live", &c])? {
                continue;
            }
            // SAFETY: kill(2) only sends a signal.
            let sent = pid
                .parse::<i32>()
                .is_ok_and(|p| unsafe { kill(p, 15) } == 0);
            if !sent {
                continue;
            }
        } else if !t.ok(&["serve_unit_stop", &unit])? {
            continue;
        }
        let _ = std::fs::remove_file(&f);
        let msg = format!("steward: stopped preview server {name} ({unit}) for {owner}: {reason}. Restart with 'cel serve start {name} --owner {owner} --workspace {ws} --ttl {}h --port {} -- {}'.", ttl / 3600, raw(&row, "port"), raw(&row, "command"));
        t.inbox
            .send(&ws, &owner, "status", &format!("serve-stop-{name}"), &msg);
        warn(&msg);
    }
    Ok(())
}

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

/// The row rewritten (`jq <filter> <<<"$row" > tmp && chmod 600 && mv`).
fn rewrite(dir: &str, f: &Path, row: &Value) {
    let Ok((tmp, mut w)) = crate::state::mktemp(Path::new(dir), ".gone") else {
        return;
    };
    use std::io::Write;
    if w.write_all(format!("{}\n", row.pretty()).as_bytes())
        .is_err()
        || std::fs::rename(&tmp, f).is_err()
    {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// A PERMANENT ROW: never stopped here, whatever its age, idleness, the box's
/// pressure or its checkout. A pid that exited (or was reused) is gone at
/// once; a unit is gone once it has stayed gone past the grace window (a
/// redeploy stops and starts it under the same name), and back before then
/// clears the mark. Gone is dropped with one note to the owner.
fn permanent(t: &mut Tick, f: &Path, row: &Value, now: i64) -> Step<()> {
    let (name, owner, ws) = (raw(row, "name"), raw(row, "owner"), raw(row, "workspace"));
    let kind = raw_or(row, "kind", "unit");
    let unit = raw_or(row, "unit", "");
    let mut pid = String::new();
    let state = if kind == "pid" {
        pid = raw_or(row, "pid", "0");
        if t.ok(&["_serve_pid_live", &row.compact()])? {
            "present".to_string()
        } else {
            "gone".to_string()
        }
    } else {
        t.ask(&["_serve_unit_state", &unit])?.out
    };
    let mut since = raw_or(row, "gone_since", "");
    let dir = t.ask(&["_serve_state"])?.out;
    match state.as_str() {
        "unknown" => return Ok(()),
        "present" => {
            if !since.is_empty() {
                let mut r = row.clone();
                if let Value::Obj(p) = &mut r {
                    p.retain(|(k, _)| k != "gone_since");
                }
                rewrite(&dir, f, &r);
            }
            return Ok(());
        }
        _ => {}
    }
    if kind != "pid" {
        if !cel_proc::procfs::digits(&since) {
            since = now.to_string();
            let mut r = row.clone();
            r.set("gone_since", Value::Num(since.clone()));
            rewrite(&dir, f, &r);
        }
        // Gone is a FACT ABOUT TIME for a unit: a redeploy stops it and
        // starts it under the same name (CEL_SERVE_GONE_GRACE_SECONDS, else
        // 15 minutes - three ticks).
        let grace = std::env::var("CEL_SERVE_GONE_GRACE_SECONDS")
            .ok()
            .filter(|s| cel_proc::procfs::digits(s))
            .map_or(900, |s| arith(&s));
        if now - arith(&since) < grace {
            return Ok(());
        }
    }
    let _ = std::fs::remove_file(f);
    let what = if kind == "pid" {
        format!("pid {pid} exited")
    } else {
        format!("unit {unit} is gone")
    };
    let msg = format!("steward: your permanent server {name} is gone ({what}) - its registration is dropped and nothing was restarted. If it comes back, register it again: cel serve adopt <unit|pid> --owner {owner} --workspace {ws} --permanent.");
    t.inbox
        .send(&ws, &owner, "status", &format!("serve-gone-{name}"), &msg);
    warn(&msg);
    Ok(())
}

// --- previews -------------------------------------------------------------------------

/// A preview of a PR that is no longer open is stopped and its checkout
/// removed; one whose server was already reaped (TTL, idle, gone) has its
/// checkout removed; a QA agent's preview goes once no live agent bears the
/// name that started it. An unreadable PR state or roster changes nothing.
/// Nothing here can end the tick (the bash ran it as `( ... ) || true`): each
/// teardown runs in a subshell of the bridge.
pub(crate) fn preview_sweep(t: &mut Tick) -> End {
    done(preview_sweep_(t))
}

/// `_preview_teardown <name>` in a subshell; true when it succeeded.
fn teardown(t: &mut Tick, name: &str) -> Step<bool> {
    let r = t.ask(&["_preview_teardown", name])?;
    echo(&r.out);
    Ok(r.ok())
}

fn preview_sweep_(t: &mut Tick) -> Step<()> {
    let dir = t.ask(&["_preview_state"])?.out;
    let mut roster: Option<Option<Vec<Value>>> = None;
    for f in glob(&dir, ".json") {
        if !f.is_file() {
            continue;
        }
        let Some(meta) = row_of(&f) else { continue };
        let name = raw_or(&meta, "name", "");
        if name.is_empty() {
            continue;
        }
        // A record without .head is a `cel serve preview` still starting:
        // left alone for 10 minutes, then treated as dead.
        let young = std::fs::metadata(&f)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|m| m.elapsed().ok())
            .is_some_and(|a| a.as_secs_f64() < 600.0);
        if !meta.get("head").is_some_and(Value::truthy) && young {
            continue;
        }
        let sf = t.ask(&["_serve_file", &name])?.out;
        if !Path::new(&sf).is_file() {
            teardown(t, &name)?;
            continue;
        }
        // a registered permanent server is never this sweep's, and every tick
        // is not news: skipped without a word
        let server = row_of(Path::new(&sf));
        if server
            .as_ref()
            .is_some_and(|s| raw_or(s, "permanent", "false") == "true")
        {
            continue;
        }
        if meta.get("qa").is_some_and(Value::truthy) {
            let owner = server
                .as_ref()
                .map_or(String::new(), |s| raw_or(s, "owner", ""));
            if !owner.is_empty() {
                if roster.is_none() {
                    let r = t.ask_quiet(&["cel_agent_list"])?;
                    roster = Some(r.ok().then(|| agents(&r.out)).flatten());
                }
                let gone = roster.as_ref().and_then(|r| r.as_ref()).is_some_and(|a| {
                    !a.iter()
                        .any(|x| x.get("name").and_then(Value::as_str) == Some(owner.as_str()))
                });
                if gone {
                    if teardown(t, &name)? {
                        ok(&format!(
                            "steward: stopped {name} - its QA agent {owner} is gone"
                        ));
                    }
                    continue;
                }
            }
        }
        let (slug, pr) = (raw(&meta, "slug"), raw(&meta, "pr"));
        let state = t
            .ask_quiet(&[
                "_preview_gh",
                "pr",
                "view",
                &pr,
                "--repo",
                &slug,
                "--json",
                "state",
                "--jq",
                ".state",
            ])?
            .out;
        if matches!(state.as_str(), "CLOSED" | "MERGED") && teardown(t, &name)? {
            ok(&format!(
                "steward: stopped preview of {slug}#{pr} - the PR is {state}"
            ));
        }
    }
    Ok(())
}

/// The roster's agents when `.result.agents` is an array whose every element
/// can be asked its `.name`; None where jq's test would fail or be false.
fn agents(roster: &str) -> Option<Vec<Value>> {
    let v = json::parse(roster).ok()?;
    match v.get("result").and_then(|r| r.get("agents")) {
        Some(Value::Arr(a)) if a.iter().all(|x| matches!(x, Value::Obj(_) | Value::Null)) => {
            Some(a.clone())
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_share_expiry_is_read_in_utc() {
        assert_eq!(utc_epoch("2026-01-01T00:00:00Z"), Some(1_767_225_600));
        assert_eq!(utc_epoch("not a date"), None);
    }

    #[test]
    fn a_roster_that_jq_could_not_read_names_nobody_gone() {
        assert!(agents(r#"{"result":{"agents":[{"name":"a"},null]}}"#).is_some());
        assert!(agents(r#"{"result":{"agents":["a"]}}"#).is_none());
        assert!(agents(r#"{"result":{}}"#).is_none());
        assert!(agents("garbage").is_none());
    }
}
