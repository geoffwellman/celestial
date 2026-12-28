//! `inbox_hooks` (was lib/steward.sh `_steward_inbox_hooks`,
//! `_steward_orch_composer_empty` and `_steward_composer_empty_text`, with
//! the rows lib/run.sh `run_stripped_orchestrators` and `_run_inbox_row`
//! produced for it).
//!
//! A resumed orchestrator or solo lane without the canonical launch contract
//! (a bare `omp --resume=<file>` after a herdr restart) cannot receive inbox
//! hooks; one whose hook is loaded but whose `cel inbox watch --parent` child
//! is gone (deaf) cannot either. Restart it through `cel agent start --restart` only
//! when its composer is provably empty - losing a typed draft is worse than
//! a missed wake; otherwise root is told, once.
//!
//! AN AGENT IN A SANDBOX is none of that: its Rex window runs `cel sandbox
//! attach`, and host hooks never go into a sandbox. It is known by its Rex
//! receipt naming a sandbox whose own receipt is live, of purpose agent, and
//! names this agent; its old missing-hook alerts are withdrawn. What is
//! checked instead is its in-sandbox inbox wake, from the receipt alone (no
//! provider call): while the sandbox runs and its mail relay passes
//! (`relayed_at` within RELAY_FRESH), the wake must have said `watching`
//! within WAKE_STALE (`wake`, which the relay brings up). One that has not,
//! for the deaf confirmation, is told to root once, with the fix: close its
//! Rex window (it only detaches), then run its relaunch line with
//! `--restart`, which starts only the runtime again in the same sandbox and
//! never stops or destroys it. Never restarted here: that would end a turn.
//!
//! The evidence is read natively (src/steps/hooks/evidence.rs). Through the
//! bridge, because the rules live in other bash: the roster
//! (`cel_agent_list`, read afresh as run_stripped_orchestrators read its
//! own), the registry and workspace YAML (`registry_names`, `registry_path`,
//! `ws_product_names`, `ws_product_dir`, `ws_solo_dir`, `ws_runtime`), agent
//! naming (`_run_agent_name`), the runtime's hook (`agent_inbox_hook`), the
//! pane's process (`_run_pane_pid`, then `_RUN_PID`), the Rex receipt rules
//! (`_run_evidence_rex_owned`) and the restart itself (`_steward_restart_orch`,
//! which tests replace).

mod evidence;
mod rex;

use super::{split_words, tab_cells, wsyaml, Step};
use crate::say::{err, ok, warn};
use crate::{End, Tick};
use cel_format::json::{self, Value};
use cel_format::time::epoch_secs;
use cel_inbox::alias_norm;
use evidence::{env_or, test_int, Argv, Inbox, Where};
use std::process::{Command, Stdio};

pub(crate) fn run(t: &mut Tick) -> End {
    match sweep(t) {
        Ok(()) | Err(End::Ok) => End::Ok,
        Err(e) => e,
    }
}

fn sweep(t: &mut Tick) -> Step<()> {
    let mut deaf_seen: Vec<String> = Vec::new();
    let mut sandbox_seen: Vec<String> = Vec::new();
    let mut walk = Walk::default();
    let rs = rows(t, &mut walk)?;
    settle_units(t, &walk);
    for row in rs {
        let f = tab_cells(&row, 10);
        let [name, ws, p, pane, status, state, cmd, lane, sbx, why] = &f[..] else {
            continue;
        };
        if name.is_empty() {
            continue;
        }
        let lane = if lane == "-" { "" } else { lane.as_str() };
        let unit = if lane.is_empty() {
            p.clone()
        } else {
            format!("{p}-lane-{lane}")
        };
        let fp = format!("orch-nohook-{unit}");
        let stuck = format!("orch-nohook-stuck-{unit}");
        let key = format!("orch-hook-restart-{ws}-{unit}");
        let seen = format!("orch-deaf-seen-{ws}-{unit}");
        if let Some(verdict) = state.strip_prefix("sandbox-") {
            let id = sbx;
            let m =
                format!("{name} runs in sandbox {id}: host inbox hooks never go into a sandbox");
            t.inbox.clear(ws, &fp, &m, "root");
            t.inbox.clear(ws, &stuck, &m, "root");
            t.inbox
                .clear(ws, &format!("orch-hook-unverified-{unit}"), &m, "root");
            let wfp = format!("orch-sandbox-wake-{unit}");
            let wseen = format!("orch-sandbox-deaf-seen-{ws}-{unit}");
            match verdict {
                "ok" => {
                    t.state.forget(&wseen);
                    t.inbox.clear(
                        ws,
                        &wfp,
                        &format!("{name}'s in-sandbox inbox wake is running"),
                        "root",
                    );
                }
                "deaf" => {
                    sandbox_seen.push(wseen.clone());
                    let seen_at = t.state.first_seen(&wseen);
                    match test_int(&env_or("CEL_STEWARD_DEAF_CONFIRM", "120")) {
                        Some(c) if epoch_secs() - seen_at >= c => {}
                        _ => continue,
                    }
                    match t.inbox.open_fp(ws, &wfp, "steward", "root") {
                        Some(None) => {}
                        _ => continue,
                    }
                    warn(&format!(
                        "{name}'s in-sandbox inbox wake is not running ({why}) - not restarting it: {cmd}"
                    ));
                    // The fix (`cmd`, from sandbox_fix) keeps `--restart`.
                    // Without it the relaunch line starts the runtime only
                    // when its tmux session is gone (lib/run.sh
                    // _run_sandbox_up: "still in its tmux session unless the
                    // sandbox restarted"), so a deaf runtime still in tmux
                    // would be left as it is. With `--sandbox`, cmd_run turns
                    // `--restart` into sandbox_restart and clears the host
                    // restart; _run_sandbox_up then finds the agent's
                    // sandbox (it runs: nothing is said otherwise), reuses
                    // it, and only kills its tmux session `agent` and starts
                    // it again from the current launch. Nothing on that path
                    // stops or destroys a sandbox (only the reaper destroys
                    // one). Closing the Rex window first is
                    // needed - the launch refuses while it is live, before
                    // it touches the sandbox - and harmless: the window is
                    // `cel sandbox attach`, a tmux client of that session.
                    t.inbox.remind(
                        ws,
                        "root",
                        &wfp,
                        "blocked",
                        &format!(
                            "steward: {name} runs in sandbox {id} and its in-sandbox inbox wake is not running ({why}), so mail does not wake it. To start only its runtime again, in the same sandbox: close its Rex window (that only detaches from the sandbox, which keeps running with its files), then run this, which ends and starts again only the runtime's tmux session there and never stops, recreates or destroys the sandbox: {cmd}"
                        ),
                    );
                }
                // The relay is not current, or the sandbox does not run: no
                // claim either way.
                _ => {}
            }
            continue;
        }
        if state == "deaf" {
            deaf_seen.push(seen.clone());
        }
        if state == "unknown" {
            // Native title rewriting is not a negative hook observation.
            // Withdraw the unsupported failure claim, but keep the
            // uncertainty actionable.
            let m =
                format!("{name} missing-hook claim is unproven; native inbox evidence is unknown");
            t.inbox.clear(ws, &fp, &m, "root");
            t.inbox.clear(ws, &stuck, &m, "root");
            warn(&format!(
                "{name} inbox evidence is unknown; inspect its native session and owned watcher, not its rewritten argv"
            ));
            t.inbox.remind(
                ws,
                "root",
                &format!("orch-hook-unverified-{unit}"),
                "blocked",
                &format!(
                    "steward: {name} native inbox evidence is unverified. Rewritten or unreadable argv does not prove a missing hook; inspect its exact native session and owned watcher. No automatic restart or guard-enforcement claim."
                ),
            );
            continue;
        }
        t.inbox.clear(
            ws,
            &format!("orch-hook-unverified-{unit}"),
            &format!("{name} inbox evidence is observable again"),
            "root",
        );
        if state == "ok" {
            let m = format!("{name} inbox evidence is present; guard enforcement is not inferred");
            t.inbox.clear(ws, &fp, &m, "root");
            t.inbox.clear(ws, &stuck, &m, "root");
            continue;
        }
        let w = match state.as_str() {
            "stripped" => &STRIPPED,
            "deaf" => {
                // Deaf must outlast the hook's own restart backoff (60s).
                // The sighting is recorded before the decision time is
                // sampled, so its age is never negative.
                let seen_at = t.state.first_seen(&seen);
                let now = epoch_secs();
                match test_int(&env_or("CEL_STEWARD_DEAF_CONFIRM", "120")) {
                    Some(c) if now - seen_at >= c => {}
                    _ => continue,
                }
                &DEAF
            }
            _ => continue,
        };
        // Once escalated, a human owns it: never loop restarts behind their
        // back. A mailbox that does not parse cannot prove it was not.
        match t.inbox.open_fp(ws, &stuck, "steward", "root") {
            Some(None) => {}
            _ => continue,
        }
        let now = epoch_secs();
        let last = t
            .state
            .value(&key)
            .map_or(0, |v| crate::state::num(&v) as i64);
        if last > 0 && now - last < 1800 {
            err(&format!(
                "{name} was restarted and is {} - not restarting again: {cmd}",
                w.still
            ));
            t.inbox.raise(
                ws,
                &stuck,
                "blocked",
                &format!(
                    "steward: {name} was restarted {}m ago and came back {}, so it cannot receive mail. Not restarting it again - look at its pane and run: {cmd}",
                    (now - last) / 60,
                    w.still
                ),
            );
            continue;
        }
        // A turn that ended on an error has ended, as an idle one has.
        let why = if status != "idle" && status != "error" {
            format!("it is {status}")
        } else if !composer_empty(pane) {
            "its composer may hold a draft".to_string()
        } else {
            String::new()
        };
        if why.is_empty() {
            // claim before restarting: an overlapping tick leaves it to us
            if !t.state.due(&key, 1800) {
                continue;
            }
            let mut argv = vec!["_steward_restart_orch", p.as_str(), ws.as_str()];
            if !lane.is_empty() {
                argv.push(lane);
            }
            if t.ok(&argv)? {
                ok(&format!("{name} {} - restarted it ({cmd})", w.gone));
                t.inbox.send(
                    ws,
                    "root",
                    "status",
                    "",
                    &format!("{name} {}{}; {}", w.gone, w.hint, w.fixed),
                );
                t.inbox
                    .clear(ws, &fp, &format!("{name} {}", w.cleared), "root");
                t.state.forget(&seen);
            } else {
                err(&format!(
                    "{name} {} and the restart failed: {cmd}",
                    w.has_no
                ));
                t.inbox.raise(
                    ws,
                    &stuck,
                    "blocked",
                    &format!(
                        "steward: {name} {} and 'cel agent start --restart' failed, so it cannot receive mail. Run: {cmd}",
                        w.has_no
                    ),
                );
            }
            continue;
        }
        warn(&format!(
            "{name} {} and {why} - not restarting it: {cmd}",
            w.has_no
        ));
        // Said once: a stripped or deaf agent stays so tick after tick.
        match t.inbox.open_fp(ws, &fp, "steward", "root") {
            Some(None) => {}
            _ => continue,
        }
        t.inbox.remind(
            ws,
            "root",
            &fp,
            "blocked",
            &format!(
                "steward: {name} cannot receive mail - {}, and {why}, so the steward will not restart it. When it is safe, run: {cmd}",
                w.lost
            ),
        );
    }
    // Deafness is confirmed across consecutive sightings only: an agent whose
    // row vanished (gone, restarted, unreadable) and comes back deaf is new.
    t.state.forget_unseen("orch-deaf-seen-", &deaf_seen);
    t.state
        .forget_unseen("orch-sandbox-deaf-seen-", &sandbox_seen);
    Ok(())
}

/// How a state is worded.
struct Words {
    gone: &'static str,
    hint: &'static str,
    still: &'static str,
    has_no: &'static str,
    fixed: &'static str,
    cleared: &'static str,
    lost: &'static str,
}

const STRIPPED: Words = Words {
    gone: "came back without its inbox hook",
    hint: " (probably a herdr restart)",
    still: "still without its inbox hook",
    has_no: "has no inbox hook",
    fixed: "restarted it with the full launch line",
    cleared: "was restarted with its inbox hook",
    lost: "its process came back without the inbox hook (probably a herdr restart)",
};

const DEAF: Words = Words {
    gone: "has its inbox hook but no live inbox watcher",
    hint: " (its cel inbox watch --parent child is gone)",
    still: "still without a live inbox watcher",
    has_no: "has no live inbox watcher",
    fixed: "restarted it so its inbox hook starts a new watcher",
    cleared: "was restarted so its hook starts a new watcher",
    lost: "its inbox hook is loaded but its inbox watcher is gone",
};

/// `_steward_orch_composer_empty <pane>`: `herdr pane read`, then the rule.
fn composer_empty(pane: &str) -> bool {
    let herdr = env_or("CEL_STEWARD_HERDR", "herdr");
    let Ok(o) = Command::new(herdr)
        .args([
            "pane",
            "read",
            pane,
            "--source",
            "detection",
            "--lines",
            "40",
        ])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    else {
        return false;
    };
    if !o.status.success() {
        return false;
    }
    let text = String::from_utf8_lossy(&o.stdout);
    composer_empty_text(text.trim_end_matches('\n'))
}

/// `[[:space:]]` as gawk reads it in a UTF-8 locale (glibc's iswspace).
fn space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\x0b' | '\x0c' | '\r' | '\u{1680}' | '\u{2000}'..='\u{2006}'
        | '\u{2008}'..='\u{200a}' | '\u{2028}' | '\u{2029}' | '\u{205f}' | '\u{3000}')
}

/// `_steward_composer_empty_text`: EMPTY ONLY WHEN THE PANE PROVES IT. omp
/// draws its editor between two divider lines (six or more of `─━═`, blanks
/// around), and empty means nothing but whitespace or a prompt mark between
/// the last two. No box, no text, or anything in it is a draft.
pub(crate) fn composer_empty_text(text: &str) -> bool {
    if text.is_empty() {
        return false;
    }
    let (mut n, mut prev, mut cur) = (0, String::new(), String::new());
    for line in text.split('\n') {
        let mid = line.trim_matches(space);
        if mid.chars().count() >= 6 && mid.chars().all(|c| matches!(c, '─' | '━' | '═')) {
            n += 1;
            prev = std::mem::take(&mut cur);
        } else {
            cur.push_str(line);
            cur.push('\n');
        }
    }
    n >= 2
        && prev
            .chars()
            .all(|c| space(c) || matches!(c, '>' | '❯' | '›'))
}

/// `run_stripped_orchestrators`: one row per live orchestrator and solo lane
/// whose runtime takes an inbox hook,
/// `name<TAB>ws<TAB>product<TAB>pane<TAB>status<TAB>state<TAB>restart-command<TAB>lane`.
/// An unguarded failure there ended its process substitution: the rows so
/// far stand.
fn rows(t: &mut Tick, walk: &mut Walk) -> Step<Vec<String>> {
    let mut out = Vec::new();
    if !t.ok(&["have", "jq"])? {
        return Ok(out);
    }
    let r = t.ask_quiet(&["cel_agent_list"])?;
    if !r.ok() {
        return Ok(out);
    }
    // jq over a roster that does not parse finds nothing
    let roster = json::parse(&r.out).ok();
    let root = t.b.get("CEL_ROOT").map_err(|e| End::Fail(crate::died(e)))?;
    let w = Where::new(root);
    // The registry, the workspace files and the agent names are read here (a doubt asks the
    // shell's own reader, as it did before); the registry is read once per pass.
    let reg = t.registry_json()?;
    let home = std::env::var("HOME").ok();
    let names = match reg.as_deref().and_then(wsyaml::registry_names) {
        Some(n) => n,
        None => t.ask_quiet(&["registry_names"])?.out,
    };
    for ws in split_words(&names) {
        let wsdir = match reg
            .as_deref()
            .and_then(|r| wsyaml::registry_path(r, &ws, home.as_deref()))
        {
            Some(d) => d,
            None => {
                let r = t.ask_quiet(&["registry_path", &ws])?;
                if !r.ok() {
                    continue;
                }
                r.out
            }
        };
        if !std::path::Path::new(&format!("{wsdir}/workspace.yaml")).is_file() {
            continue;
        }
        walk.wss.push(ws.clone());
        let ws_json = t.workspace_json(&wsdir)?;
        let products = match ws_json.as_deref().and_then(wsyaml::product_names) {
            Some(n) => n,
            None => split_words(&t.ask_quiet(&["ws_product_names", &wsdir])?.out),
        };
        for p in products {
            let name = alias_norm(&format!("{p}/orch"));
            let cwd = match ws_json
                .as_deref()
                .and_then(|j| wsyaml::product_declared(j, &p))
            {
                Some(true) => format!("{wsdir}/products/{p}"),
                Some(false) => format!("{wsdir}/repos/{p}"),
                None => {
                    let r = t.ask(&["ws_product_dir", &wsdir, &p])?;
                    if !r.ok() {
                        return Ok(out);
                    }
                    r.out
                }
            };
            if let Some(live) = roster.as_ref().and_then(|r| live(r, &name, &cwd)) {
                walk.seen.push((ws.clone(), p.clone()));
                let f = tab_cells(&live, 5);
                let cmd = format!(
                    "cel agent start orchestrator --product {p} --workspace {ws} --restart"
                );
                let a = Agent {
                    ws: &ws,
                    p: &p,
                    lane: "-",
                    name: &name,
                    cwd: &cwd,
                };
                if !inbox_row(t, &w, &mut out, &a, &f, &cmd)? {
                    return Ok(out);
                }
            }
            // Solo lanes: agents standing in .cel/solo/<product>/lane-<lane>.
            let solo = format!("{wsdir}/.cel/solo/{p}");
            let lanes = roster
                .as_ref()
                .map(|r| lanes(r, &format!("{solo}/lane-")))
                .unwrap_or_default();
            for line in lanes {
                let f = tab_cells(&line, 6);
                if f[0].is_empty() {
                    continue;
                }
                let lane = &f[0];
                walk.seen.push((ws.clone(), format!("{p}-lane-{lane}")));
                let lname = alias_norm(&format!("{p}/{lane}"));
                let cmd = format!(
                    "cel agent start solo --product {p} --lane {lane} --workspace {ws} --restart"
                );
                let a = Agent {
                    ws: &ws,
                    p: &p,
                    lane,
                    name: &lname,
                    cwd: &f[5],
                };
                if !inbox_row(t, &w, &mut out, &a, &f[1..], &cmd)? {
                    return Ok(out);
                }
            }
        }
    }
    walk.complete = roster.is_some();
    Ok(out)
}

struct Agent<'a> {
    ws: &'a str,
    p: &'a str,
    lane: &'a str,
    name: &'a str,
    cwd: &'a str,
}

/// The state keys and mailbox fingerprint of an agent whose runtime the roster does not give.
const UNKNOWN_SEEN: &str = "orch-runtime-unknown-seen-";
const UNKNOWN_FP: &str = "orch-runtime-unknown-";

/// What one walk of the roster placed: the workspaces it walked, the units the
/// roster showed (workspace, unit), and whether the walk completed on a roster
/// that was read. Only a completed walk may take anything back.
#[derive(Default)]
struct Walk {
    wss: Vec<String>,
    seen: Vec<(String, String)>,
    complete: bool,
}

/// A unit the walk did not show, whose sight is kept, is taken back: its key is
/// forgotten and its item cleared, so an agent that returns unknown waits its
/// confirm time again. A walk that did not complete takes nothing back.
fn settle_units(t: &mut Tick, walk: &Walk) {
    if !walk.complete {
        return;
    }
    let keep: Vec<String> = walk
        .seen
        .iter()
        .map(|(ws, u)| format!("{UNKNOWN_SEEN}{ws}-{u}"))
        .collect();
    for key in t.state.keys(UNKNOWN_SEEN) {
        if keep.contains(&key) {
            continue;
        }
        t.state.forget(&key);
        for ws in &walk.wss {
            if let Some(unit) = key.strip_prefix(&format!("{UNKNOWN_SEEN}{ws}-")) {
                t.inbox.clear(
                    ws,
                    &format!("{UNKNOWN_FP}{unit}"),
                    &format!("{unit} is not on the roster any more, so its runtime is not checked"),
                    "root",
                );
            }
        }
    }
}

/// True once a row the steward cannot place has lasted the deaf-confirm time
/// from its first sight (recorded now when new), as the deaf check reads it.
fn lasted_past_confirm(t: &Tick, key: &str) -> bool {
    let seen_at = t.state.first_seen(key);
    match test_int(&env_or("CEL_STEWARD_DEAF_CONFIRM", "120")) {
        Some(c) => epoch_secs() - seen_at >= c,
        None => false,
    }
}

/// `_run_inbox_row` with the roster's `lname lpane lstatus runtime lcwd`;
/// false when it died (an unguarded `ws_runtime`).
fn inbox_row(
    t: &mut Tick,
    w: &Where,
    out: &mut Vec<String>,
    a: &Agent,
    live: &[String],
    cmd: &str,
) -> Step<bool> {
    let (lname, lpane, lstatus, rt, lcwd) = (&live[0], &live[1], &live[2], &live[3], &live[4]);
    if lpane.starts_with("rex/") {
        let n = if lname == "-" { a.name } else { lname.as_str() };
        if let Some((id, rex, rec)) = sandbox_of(&rex_state(), &sandbox_receipts(), n) {
            let (verdict, why) = wake_verdict(&rec, epoch_secs());
            let fix = sandbox_fix(&rex, &rec, cmd);
            out.push(format!(
                "{n}\t{}\t{}\t{lpane}\t{lstatus}\tsandbox-{verdict}\t{fix}\t{}\t{id}\t{why}",
                a.ws, a.p, a.lane
            ));
            return Ok(true);
        }
    }
    let cwd = if lcwd.is_empty() {
        a.cwd
    } else {
        lcwd.as_str()
    };
    // The roster says which runtime the agent runs, and nothing else may say
    // it: the workspace's configured runtime is a default, not this agent's,
    // and a guess here skipped the agent in silence. An unknown runtime is named
    // once under its own key, nothing is checked or restarted, and the key
    // clears when the runtime shows again.
    let unit = if a.lane == "-" || a.lane.is_empty() {
        a.p.to_string()
    } else {
        format!("{}-lane-{}", a.p, a.lane)
    };
    // The runtime is said unknown only once it has lasted the deaf-confirm
    // time from its first sight, kept per workspace (as the deaf keys are): an
    // agent just starting shows none for a moment. Said once while it lasts
    // (raise_on_change), and a runtime that shows forgets the sight.
    let shown = if lname == "-" { a.name } else { lname.as_str() };
    let seen = format!("{UNKNOWN_SEEN}{}-{unit}", a.ws);
    let key = format!("{UNKNOWN_FP}{unit}");
    if rt.is_empty() || rt == "-" {
        if !lasted_past_confirm(t, &seen) {
            return Ok(true);
        }
        t.inbox.raise_on_change(
            a.ws,
            &key,
            "blocked",
            &format!(
                "steward: {shown}'s runtime is not known - cel agent list gives none for its pane - so the steward cannot tell which inbox hook it runs, and it checks and restarts nothing. Look at its pane (herdr pane read {lpane}) and at cel agent list; once its runtime shows, the steward clears this."
            ),
        );
        return Ok(true);
    }
    t.state.forget(&seen);
    t.inbox.clear(
        a.ws,
        &key,
        &format!("{shown}'s runtime is known again"),
        "root",
    );
    let rt = rt.clone();
    // Claude uses launch-time hooks, not this extension file
    let hookfile = evidence::hook(t, w, &rt, "file")?;
    if hookfile.is_none_or(|f| f.is_empty()) {
        return Ok(true);
    }
    let Some(pid) = evidence::pane_pid(t, w, lpane, cwd, &rt)? else {
        return Ok(true);
    };
    let lname = if lname == "-" { a.name } else { lname.as_str() };
    let (argv, inbox) = evidence::runtime(t, w, &rt, lname, lpane, cwd, &pid)?;
    // Only an argv-proven hook can be deaf; a bare Pi's ok IS its watcher.
    let state = match inbox {
        Inbox::Ok if argv == Argv::Observable && evidence::deaf(w, &pid) => "deaf",
        Inbox::Ok => "ok",
        Inbox::Stripped => "stripped",
        Inbox::Unknown => "unknown",
    };
    out.push(format!(
        "{lname}\t{}\t{}\t{lpane}\t{lstatus}\t{state}\t{cmd}\t{}\t-\t-",
        a.ws, a.p, a.lane
    ));
    Ok(true)
}

/// lib/rex.sh `_rex_state`: where Rex receipts are.
pub(crate) fn rex_state() -> std::path::PathBuf {
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    if let Some(d) = env("CEL_REX_STATE") {
        return d.into();
    }
    if env("CEL_TESTING").is_some() {
        return format!("{}/cel-rex", env("TMPDIR").unwrap_or_else(|| "/tmp".into())).into();
    }
    let state = env("XDG_STATE_HOME")
        .unwrap_or_else(|| format!("{}/.local/state", env("HOME").unwrap_or_default()));
    format!("{state}/cel/rex").into()
}

/// cel-sandbox's receipts folder: `${XDG_DATA_HOME:-~/.local/share}/cel/sandbox/receipts`.
fn sandbox_receipts() -> std::path::PathBuf {
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let data = env("XDG_DATA_HOME")
        .unwrap_or_else(|| format!("{}/.local/share", env("HOME").unwrap_or_default()));
    format!("{data}/cel/sandbox/receipts").into()
}

/// A mail relay whose last pass is older than this is not current: the
/// wake it brought up proves nothing (seconds).
const RELAY_FRESH: i64 = 180;
/// A wake that has not reported for this long is not running (seconds).
const WAKE_STALE: i64 = 600;

/// The sandbox receipt's word on its agent's inbox wake at `now`: `ok`,
/// `deaf` with why, or `quiet` (no claim: the sandbox does not run, or its
/// relay is not current).
fn wake_verdict(rec: &Value, now: i64) -> (&'static str, String) {
    let n = |v: Option<&Value>| v.and_then(|v| v.interp().parse::<i64>().ok()).unwrap_or(0);
    match rec.get_str("state") {
        Some("running") => {}
        st => {
            return (
                "quiet",
                format!("the sandbox is {}", st.unwrap_or("unknown")),
            )
        }
    }
    let relayed = n(rec.get("relayed_at"));
    if relayed <= 0 || now - relayed > RELAY_FRESH {
        return ("quiet", "its mail relay has not passed lately".into());
    }
    let Some(w @ Value::Obj(_)) = rec.get("wake") else {
        return ("deaf", "no in-sandbox inbox wake has reported".into());
    };
    let st = w.get_str("state").unwrap_or("");
    if st != "watching" {
        return ("deaf", format!("its inbox wake says {st}"));
    }
    let age = now - n(w.get("seen_at"));
    if age > WAKE_STALE {
        return (
            "deaf",
            format!("its inbox wake has not reported for {} minutes", age / 60),
        );
    }
    ("ok", String::new())
}

/// The fix's command: the agent's Rex relaunch line with `--restart`, else
/// the host line with the sandbox's provider and models.
///
/// The relaunch line is as lib/run.sh `_run_rex_relaunch` recorded it,
/// `--profile` included, less the flags a sandbox takes only when it is made
/// (`--sandbox-max-tokens`, `--sandbox-max-requests`, `--sandbox-ttl`): the
/// fix runs while its sandbox runs, so the line reuses it (lib/run.sh
/// `_run_sandbox_up`, which passes them to `cel sandbox create` alone), and
/// the caps that stand are the sandbox's own - its receipt's, perhaps raised
/// since - never the launch's.
fn sandbox_fix(rex: &Value, rec: &Value, host_cmd: &str) -> String {
    const CREATE_ONLY: [&str; 3] = [
        "--sandbox-max-tokens",
        "--sandbox-max-requests",
        "--sandbox-ttl",
    ];
    let word = |s: &str| -> String {
        if !s.is_empty()
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_./,:=@+".contains(&b))
        {
            s.to_string()
        } else {
            format!("'{}'", s.replace('\'', "'\\''"))
        }
    };
    if let Some(Value::Arr(a)) = rex.get("relaunch") {
        let argv: Vec<&str> = a.iter().filter_map(Value::as_str).collect();
        if argv.len() == a.len() && !argv.is_empty() {
            let mut words = Vec::with_capacity(argv.len() + 1);
            let mut it = argv.into_iter().peekable();
            // A line recorded before the P2 renames starts `run`: today's
            // `cel agent start` (lib/renames.sh, lib/rex.sh relaunch_words).
            if it.next_if_eq(&"run").is_some() {
                words.extend(["agent".to_string(), "start".to_string()]);
            }
            while let Some(w) = it.next() {
                if CREATE_ONLY.contains(&w) {
                    it.next();
                } else {
                    words.push(word(w));
                }
            }
            return format!("cel {} --restart", words.join(" "));
        }
    }
    let models: Vec<&str> = match rec.get("caps").and_then(|c| c.get("models")) {
        Some(Value::Arr(a)) => a.iter().filter_map(Value::as_str).collect(),
        _ => Vec::new(),
    };
    format!(
        "{} --sandbox {} --sandbox-models {}",
        host_cmd,
        word(rec.get_str("provider").unwrap_or("")),
        word(&models.join(","))
    )
}

/// The sandbox agent `name` runs in, with its Rex receipt and the sandbox's:
/// its Rex receipt names a sandbox, and that sandbox's receipt is live
/// (running or stopped), of purpose agent, and names this agent. Anything
/// unreadable proves nothing.
fn sandbox_of(
    rex: &std::path::Path,
    receipts: &std::path::Path,
    name: &str,
) -> Option<(String, Value, Value)> {
    let read = |p: std::path::PathBuf| {
        std::fs::read_to_string(p)
            .ok()
            .and_then(|t| json::parse_object(&t))
    };
    if name.is_empty() || name.contains('/') {
        return None;
    }
    let rec = read(rex.join(format!("{name}.json")))?;
    let id = rec.get_str("sandbox")?.to_string();
    if id.is_empty()
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return None;
    }
    let r = read(receipts.join(format!("{id}.json")))?;
    let mine = r.get_str("id") == Some(id.as_str())
        && r.get_str("purpose") == Some("agent")
        && r.get_str("agent") == Some(name)
        && matches!(r.get_str("state"), Some("running" | "stopped"));
    mine.then_some((id, rec, r))
}

/// `.result.agents[]?`: Err where jq fails.
fn agents(roster: &Value) -> Result<Vec<&Value>, ()> {
    let result = match roster {
        Value::Obj(_) => roster.get("result"),
        Value::Null => None,
        _ => return Err(()),
    };
    let list = match result {
        Some(r @ Value::Obj(_)) => r.get("agents"),
        None | Some(Value::Null) => None,
        Some(_) => return Err(()),
    };
    Ok(match list {
        Some(Value::Arr(a)) => a.iter().collect(),
        Some(Value::Obj(o)) => o.iter().map(|(_, v)| v).collect(),
        _ => Vec::new(),
    })
}

/// `.k` on an element: Err on anything but an object or null.
fn field<'a>(e: &'a Value, k: &str) -> Result<Option<&'a Value>, ()> {
    match e {
        Value::Obj(_) => Ok(e.get(k).filter(|v| !matches!(v, Value::Null))),
        Value::Null => Ok(None),
        _ => Err(()),
    }
}

/// `.k // d`.
fn or<'a>(v: Option<&'a Value>, d: &'a Value) -> &'a Value {
    v.filter(|v| v.truthy()).unwrap_or(d)
}

/// `select((.pane_id // "") != "")`.
fn has_pane(e: &Value) -> Result<bool, ()> {
    let empty = Value::str("");
    Ok(*or(field(e, "pane_id")?, &empty) != empty)
}

/// `(.name // "") | if . == "" then "-" else . end`.
fn dash(v: Option<&Value>) -> Value {
    match v.filter(|v| v.truthy()) {
        Some(Value::Str(s)) if s.is_empty() => Value::str("-"),
        Some(v) => v.clone(),
        None => Value::str("-"),
    }
}

/// `@tsv`: None on an array or object.
fn tsv(cells: &[Value]) -> Option<String> {
    let mut out = Vec::with_capacity(cells.len());
    for c in cells {
        out.push(match c {
            Value::Str(s) => s
                .replace('\\', "\\\\")
                .replace('\t', "\\t")
                .replace('\r', "\\r")
                .replace('\n', "\\n"),
            Value::Null => String::new(),
            Value::Arr(_) | Value::Obj(_) => return None,
            v => v.interp(),
        });
    }
    Some(out.join("\t"))
}

/// The roster's agent for the product: by name, else the one alone in its
/// directory, as `name pane status runtime cwd` (@tsv).
fn live(roster: &Value, name: &str, cwd: &str) -> Option<String> {
    let mut a = Vec::new();
    for e in agents(roster).ok()? {
        if has_pane(e).ok()? {
            a.push(e);
        }
    }
    let empty = Value::str("");
    let by_name: Vec<&Value> = a
        .iter()
        .copied()
        .filter(|e| e.get("name") == Some(&Value::str(name)))
        .collect();
    let by_cwd: Vec<&Value> = a
        .iter()
        .copied()
        .filter(|e| *or(e.get("cwd"), &empty) == Value::str(cwd))
        .collect();
    let e = if let Some(e) = by_name.first() {
        *e
    } else if by_cwd.len() == 1 {
        by_cwd[0]
    } else {
        return None;
    };
    let unknown = Value::str("unknown");
    tsv(&[
        dash(e.get("name")),
        e.get("pane_id").cloned().unwrap_or(Value::Null),
        or(e.get("agent_status"), &unknown).clone(),
        or(e.get("agent"), &empty).clone(),
        or(e.get("cwd"), &empty).clone(),
    ])
}

/// `^[a-z0-9]+(-[a-z0-9]+)*$`.
fn lane_name(s: &str) -> bool {
    !s.is_empty()
        && s.split('-').all(|w| {
            !w.is_empty()
                && w.bytes()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        })
}

/// Every agent standing in `<prefix><lane>`, as `lane name pane status
/// runtime cwd` (@tsv) - streamed, so an element jq fails on ends the list.
fn lanes(roster: &Value, prefix: &str) -> Vec<String> {
    let mut out = Vec::new();
    let Ok(all) = agents(roster) else {
        return out;
    };
    let empty = Value::str("");
    for e in all {
        let Ok(true) = has_pane(e) else {
            if has_pane(e).is_err() {
                break;
            }
            continue;
        };
        let cwd = match or(e.get("cwd"), &empty) {
            Value::Str(s) => s.as_str(),
            _ => break, // startswith on a non-string
        };
        if !cwd.starts_with(prefix) || cwd.ends_with(" (deleted)") {
            continue;
        }
        let lane = &cwd[prefix.len()..];
        if !lane_name(lane) {
            continue;
        }
        let unknown = Value::str("unknown");
        let Some(line) = tsv(&[
            Value::str(lane),
            dash(e.get("name")),
            e.get("pane_id").cloned().unwrap_or(Value::Null),
            or(e.get("agent_status"), &unknown).clone(),
            dash(e.get("agent")),
            Value::str(cwd),
        ]) else {
            break;
        };
        out.push(line);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    // An agent's name from its alias is the shell's cel_alias_norm (lib/common.sh, run_agent_name).
    // Red when a name with a slash, a tab, a dot, a non-ASCII byte or a long tail is cut or
    // squeezed differently from bash's answers below.
    #[test]
    fn an_agent_name_from_its_alias_is_the_shells() {
        let table = [
            ("p/orch", "p-orch"),
            ("p/lane-a", "p-lane-a"),
            ("My Product/orch", "my-product-orch"),
            ("9x/orch", "x-orch"),
            ("--a--b/orch", "a-b-orch"),
            ("a__b/c", "a__b-c"),
            ("héllo/orch", "h-llo-orch"),
            ("a-/orch", "a-orch"),
            ("/", ""),
            ("", ""),
            ("ABC/DEF", "abc-def"),
            ("a.b/c", "a-b-c"),
            ("a\tb/orch", "a-b-orch"),
            ("w1:p1/orch", "w1-p1-orch"),
            ("zz-/-/y", "zz-y"),
            ("abc---def", "abc-def"),
            ("Qu_ick/brown-", "qu_ick-brown"),
            ("lane-é-z", "lane-z"),
        ];
        for (input, want) in table {
            assert_eq!(alias_norm(input), want, "alias {input:?}");
        }
        let long = format!("x/{}", "a".repeat(40));
        assert_eq!(alias_norm(&long), format!("x-{}", "a".repeat(30)));
    }

    #[test]
    fn composer_is_empty_only_when_provably_so() {
        assert!(composer_empty_text(
            "● done\n────────────\n\n────────────\n~/alpha  ctx 12%"
        ));
        assert!(composer_empty_text(
            "x\n  ━━━━━━  \n  ❯ \n› >\n══════════\nfooter"
        ));
        assert!(!composer_empty_text(
            "● done\n────────────\nhalf a thought\n────────────\nfooter"
        ));
        assert!(!composer_empty_text("● done\nno editor box here"));
        assert!(!composer_empty_text("─────\n\n─────"));
        assert!(!composer_empty_text(""));
        // the last two dividers decide
        assert!(composer_empty_text("──────\ntext\n──────\n\n──────"));
    }

    #[test]
    fn a_sandbox_agent_is_known_by_both_receipts() {
        let d = std::env::temp_dir().join(format!("cel-steward-sbx-{}", std::process::id()));
        let (rex, rec) = (d.join("rex"), d.join("receipts"));
        std::fs::create_dir_all(&rex).unwrap();
        std::fs::create_dir_all(&rec).unwrap();
        let write = |p: std::path::PathBuf, s: &str| std::fs::write(p, s).unwrap();
        let receipt = |state: &str, agent: &str, purpose: &str| {
            format!(r#"{{"id":"sbx-1","purpose":"{purpose}","agent":"{agent}","state":"{state}"}}"#)
        };
        write(
            rex.join("a-orch.json"),
            r#"{"name":"a-orch","sandbox":"sbx-1"}"#,
        );
        write(
            rec.join("sbx-1.json"),
            &receipt("running", "a-orch", "agent"),
        );
        assert_eq!(
            sandbox_of(&rex, &rec, "a-orch").map(|x| x.0).as_deref(),
            Some("sbx-1")
        );
        write(
            rec.join("sbx-1.json"),
            &receipt("stopped", "a-orch", "agent"),
        );
        assert_eq!(
            sandbox_of(&rex, &rec, "a-orch").map(|x| x.0).as_deref(),
            Some("sbx-1")
        );
        // Gone, a job, another agent's: not this agent's sandbox.
        for (st, ag, pu) in [
            ("destroyed", "a-orch", "agent"),
            ("running", "a-orch", "job"),
            ("running", "b-orch", "agent"),
        ] {
            write(rec.join("sbx-1.json"), &receipt(st, ag, pu));
            assert!(sandbox_of(&rex, &rec, "a-orch").is_none(), "{st} {ag} {pu}");
        }
        write(
            rec.join("sbx-1.json"),
            &receipt("running", "a-orch", "agent"),
        );
        // No Rex receipt, none naming a sandbox, or a name that is no id.
        assert!(sandbox_of(&rex, &rec, "c-orch").is_none());
        write(rex.join("a-orch.json"), r#"{"name":"a-orch"}"#);
        assert!(sandbox_of(&rex, &rec, "a-orch").is_none());
        write(
            rex.join("a-orch.json"),
            r#"{"name":"a-orch","sandbox":"../sbx-1"}"#,
        );
        assert!(sandbox_of(&rex, &rec, "a-orch").is_none());
        write(rex.join("a-orch.json"), "not json");
        assert!(sandbox_of(&rex, &rec, "a-orch").is_none());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_sandbox_agents_wake_is_judged_from_its_receipt_alone() {
        let now = 1_000_000;
        let r = |s: &str| json::parse(s).unwrap();
        let v = |s: &str| wake_verdict(&r(s), now);
        assert_eq!(v(r#"{"state":"stopped","relayed_at":999990}"#).0, "quiet");
        assert_eq!(v(r#"{"state":"running"}"#).0, "quiet");
        assert_eq!(v(r#"{"state":"running","relayed_at":999000}"#).0, "quiet");
        assert_eq!(
            v(r#"{"state":"running","relayed_at":999990}"#),
            ("deaf", "no in-sandbox inbox wake has reported".into())
        );
        assert_eq!(
            v(
                r#"{"state":"running","relayed_at":999990,"wake":{"state":"deaf","seen_at":999990}}"#
            ),
            ("deaf", "its inbox wake says deaf".into())
        );
        assert_eq!(
            v(
                r#"{"state":"running","relayed_at":999990,"wake":{"state":"watching","seen_at":998800}}"#
            ),
            (
                "deaf",
                "its inbox wake has not reported for 20 minutes".into()
            )
        );
        assert_eq!(
            v(r#"{"state":"running","relayed_at":999990,"wake":{"state":"watching","seen_at":999900}}"#).0,
            "ok"
        );
    }

    #[test]
    fn a_sandbox_agents_fix_is_its_relaunch_line_with_restart() {
        let r = |s: &str| json::parse(s).unwrap();
        let rec = r(r#"{"provider":"daytona","caps":{"models":["a","b c"]}}"#);
        assert_eq!(
            sandbox_fix(
                &r(
                    r#"{"relaunch":["run","solo","--lane","mail","--sandbox-models","claude-opus-5-5"]}"#
                ),
                &rec,
                "x"
            ),
            "cel agent start solo --lane mail --sandbox-models claude-opus-5-5 --restart"
        );
        assert_eq!(
            sandbox_fix(&r(r#"{"relaunch":["run","it's"]}"#), &rec, "x"),
            r"cel agent start 'it'\''s' --restart"
        );
        assert_eq!(
            sandbox_fix(&r("{}"), &rec, "cel agent start orchestrator --product p --workspace w --restart"),
            "cel agent start orchestrator --product p --workspace w --restart --sandbox daytona --sandbox-models 'a,b c'"
        );
    }

    // Launched with `--profile X` on the default caps, its sandbox's caps
    // raised by hand since: the fix keeps the profile and names no caps, so
    // the reused sandbox's own (its receipt's) stand - never the old
    // defaults the launch recorded.
    #[test]
    fn a_sandbox_agents_fix_keeps_its_profile_and_never_the_launch_caps() {
        let r = |s: &str| json::parse(s).unwrap();
        let rex = r(
            r#"{"relaunch":["run","solo","--product","spikes","--lane","mail","--workspace","sandbox",
            "--session-backend","rex","--profile","X","--sandbox","daytona","--sandbox-models","claude-opus-5-5",
            "--sandbox-max-tokens","2000000","--sandbox-max-requests","1000","--sandbox-ttl","1440"]}"#,
        );
        let rec = r(
            r#"{"provider":"daytona","caps":{"models":["claude-opus-5-5"],"max_tokens":100000000,"max_requests":100000}}"#,
        );
        let fix = sandbox_fix(&rex, &rec, "x");
        assert_eq!(
            fix,
            "cel agent start solo --product spikes --lane mail --workspace sandbox --session-backend rex --profile X --sandbox daytona --sandbox-models claude-opus-5-5 --restart"
        );
        for old in [
            "2000000",
            "1000",
            "--sandbox-max-tokens",
            "--sandbox-max-requests",
            "--sandbox-ttl",
        ] {
            assert!(!fix.split(' ').any(|w| w == old), "{old} in {fix}");
        }
    }

    #[test]
    fn roster_rows_read_as_jq_does() {
        let r = json::parse(
            r#"{"result":{"agents":[
              {"name":"a-orch","pane_id":"w:1","agent_status":"idle","agent":"omp","cwd":"/p/a"},
              {"name":"","pane_id":"w:2","agent":"","cwd":"/s/lane-x-1"},
              {"name":"z","pane_id":"","cwd":"/s/lane-y"},
              {"name":"t\tab","pane_id":"w:3","cwd":"/s/lane-Bad"}]}}"#,
        )
        .unwrap();
        assert_eq!(
            live(&r, "a-orch", "/q").unwrap(),
            "a-orch\tw:1\tidle\tomp\t/p/a"
        );
        assert_eq!(
            live(&r, "nobody", "/p/a").unwrap(),
            "a-orch\tw:1\tidle\tomp\t/p/a"
        );
        assert_eq!(live(&r, "nobody", "/q"), None);
        assert_eq!(
            lanes(&r, "/s/lane-"),
            ["x-1\t-\tw:2\tunknown\t-\t/s/lane-x-1"]
        );
        assert_eq!(tsv(&[Value::str("t\tab\\")]).unwrap(), "t\\tab\\\\");
        // an element jq cannot index ends the stream there
        let r = json::parse(r#"{"result":{"agents":[{"pane_id":"w","cwd":"/s/lane-a"},"x",{"pane_id":"w","cwd":"/s/lane-b"}]}}"#)
            .unwrap();
        assert_eq!(lanes(&r, "/s/lane-").len(), 1);
        assert_eq!(live(&r, "n", "/s/lane-a"), None);
    }

    // The roster row the hooks step reads with no runtime: its runtime cell
    // stays empty (unknown), and the folder stays in the folder cell.
    #[test]
    fn a_roster_row_with_no_runtime_keeps_its_runtime_cell_empty() {
        let r = json::parse(
            r#"{"result":{"agents":[{"name":"a-orch","pane_id":"w:1","agent_status":"idle","cwd":"/p/a"}]}}"#,
        )
        .unwrap();
        let row = live(&r, "a-orch", "/p/a").unwrap();
        assert_eq!(tab_cells(&row, 5), ["a-orch", "w:1", "idle", "", "/p/a"]);
    }
}
