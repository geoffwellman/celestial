//! THE ONE TARGETED RETIREMENT, and what gc remembers of retirements.
//!
//! `cel gc retire-target` (`cel pr land` after its merge, and the Rex
//! restore) and `cel gc retire-reviewer` (`cel agent stop reviewer`) retire a
//! PR's Rex reviewer through its own native proof (rex_reviewer_retire), the
//! one `cel gc`'s reviewer pass uses; a Herdr reviewer, or none, is left to
//! that pass. It never releases a checkout or a native log. A reviewer whose
//! runtime has already ended - a Rex server restart, a crash - has nothing
//! left to retire: it is RECONCILED, only its registry row dropped, when that
//! is proven.
//!
//! A RETIREMENT THAT KEEPS FAILING IS SAID, ONCE ([`note`]). A Rex reviewer
//! whose retirement answers `unknown` - no proof either way: a footer that
//! cannot be read, a forge that does not answer, a roster or registry that
//! cannot be read, two reviewers where one was expected - is tried again by
//! every sweep, and `cel pr land`'s own attempt after its merge is the first
//! try. Each is counted, keyed by pane, reviewer alias and PR (an attempt
//! that could not tell which reviewer it was counts under pane and alias
//! `-`). At the Nth (CEL_GC_RETIRE_ALERT_ATTEMPTS, default 6) or a day after
//! the first, the product agent that owns the repo hears it once, naming the
//! reviewer and the reason. Retired, gone or protected ends the run; a
//! protected one keeps its reason, with since when, for cel doctor.
//!
//! The state files are gc-reviewer-retire.json (CEL_GC_RETIRE_STATE) and the
//! last sweep's gc-kept.json (CEL_GC_KEPT_STATE), which `cel gc doctor-lines`
//! reads for `cel doctor`. What other bash owns - the reviewer registry, the
//! Rex receipts, the roster, workspaces, the inbox - is asked through the
//! bridge.

use crate::jq::{self, NULL};
use crate::reviewers::read_ifs;
use crate::{repo_render, state, state_path, sys, R, REASONS};
use cel_format::json::Value;
use cel_proc::bridge::Bridge;
use std::io::Write;
use std::path::Path;
use std::process::{Command, Stdio};

pub(crate) fn retire_file() -> std::path::PathBuf {
    state_path("CEL_GC_RETIRE_STATE", "gc-reviewer-retire.json")
}

/// What a retirement note asks of the workspaces and the inbox.
pub(crate) trait Mail {
    /// `ws_name <wsdir>`, "" when it fails.
    fn ws_name(&mut self, wsdir: &str) -> R<String>;
    /// `ws_product_of_repo <wsdir> <repo>`, "" when it fails.
    fn product(&mut self, wsdir: &str, repo: &str) -> R<String>;
    /// `_run_agent_name <alias>`.
    fn agent_name(&mut self, alias: &str) -> R<String>;
    /// `cmd_inbox send <to> <msg> --from gc [--workspace <ws>] --kind
    /// blocked --fp <fp>`: whether it was sent.
    fn send(&mut self, to: &str, msg: &str, ws: &str, fp: &str) -> R<bool>;
}

impl Mail for Bridge {
    fn ws_name(&mut self, wsdir: &str) -> R<String> {
        let r = self.call_quiet(&["ws_name", wsdir])?;
        Ok(if r.ok() { r.out } else { String::new() })
    }

    fn product(&mut self, wsdir: &str, repo: &str) -> R<String> {
        let r = self.call_quiet(&["ws_product_of_repo", wsdir, repo])?;
        Ok(if r.ok() { r.out } else { String::new() })
    }

    fn agent_name(&mut self, alias: &str) -> R<String> {
        Ok(self.call(&["_run_agent_name", alias])?.out)
    }

    fn send(&mut self, to: &str, msg: &str, ws: &str, fp: &str) -> R<bool> {
        let mut argv = vec!["cmd_inbox", "send", to, msg, "--from", "gc"];
        if !ws.is_empty() {
            argv.extend(["--workspace", ws]);
        }
        argv.extend(["--kind", "blocked", "--fp", fp]);
        Ok(self.call_quiet(&argv)?.ok())
    }
}

/// `date -d @<secs> '+%F %H:%M'`, in the local zone.
fn local_minute(secs: i64) -> String {
    let iso = cel_format::time::iso_local(secs);
    format!("{} {}", &iso[..10], &iso[11..16])
}

/// One attempt to retire a reviewer, counted under the gc state lock (see
/// the module's head). `status` is retired, gone, protected or unknown.
#[allow(clippy::too_many_arguments)]
pub(crate) fn note(
    m: &mut impl Mail,
    file: &Path,
    wsdir: &str,
    repo: &str,
    pr: &str,
    pane: &str,
    agent: &str,
    status: &str,
    reason: &str,
) -> R<()> {
    let body = || -> R<()> {
        let pane = if pane.is_empty() { "-" } else { pane };
        let key = format!(
            "{pane} {} {repo}#{pr}",
            if agent.is_empty() { "-" } else { agent }
        );
        let unnamed = format!("- - {repo}#{pr}");
        let now = sys::now();
        // A file that is not there starts the record; one that is there and cannot be READ
        // (EACCES, EIO, EMFILE under load) is left as it is and this update skipped - the
        // next attempt redoes it (and says so once). Content that is there but is not JSON is
        // still reset to empty, deliberately: an atomic rename never leaves half a file, so that
        // is a corrupt record, not a read that failed. Reading a failure as empty and writing
        // it back replaced every other reviewer's notes with this one's: a lost update, only
        // under load.
        let cur = match std::fs::read_to_string(file) {
            Ok(t) => match jq::parse(&t) {
                Some(Value::Obj(o)) => o,
                _ => Vec::new(),
            },
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(e) => {
                // Said once (a file that stays unreadable skips every attempt, and the count
                // that escalates a stuck retirement never rises).
                use std::sync::atomic::{AtomicBool, Ordering};
                static SAID: AtomicBool = AtomicBool::new(false);
                if !SAID.swap(true, Ordering::Relaxed) {
                    crate::sys::warn(&format!(
                        "{}: cannot read the retirement notes ({e}) - this attempt is not counted",
                        file.display()
                    ));
                }
                return Ok(());
            }
        };
        // Another reviewer at this pane id, or an entry from before entries
        // named their reviewer, is not this one's history.
        let mut cur = Value::Obj(
            cur.into_iter()
                .filter(|(k, v)| {
                    *k == key
                        || matches!(v.get("pane"), Some(Value::Str(p)) if p != pane || pane == "-")
                })
                .collect(),
        );
        let entry = cur.get(&key).cloned().unwrap_or(Value::Null);
        let base = |extra: Vec<(&str, Value)>| {
            let mut v = vec![
                ("pane", Value::str(pane)),
                ("agent", Value::str(agent)),
                ("repo", Value::str(repo)),
                ("pr", Value::str(pr)),
            ];
            v.extend(extra);
            Value::obj(v)
        };
        if status == "protected" {
            // Kept for a reason, not a failed attempt: no count, no report -
            // but the reason stays, with when it was first kept for it.
            let r = if reason.is_empty() {
                "protected"
            } else {
                reason
            };
            let since = match &entry {
                Value::Obj(_)
                    if entry.get_str("status") == Some("protected")
                        && entry.get_str("reason") == Some(r)
                        && matches!(entry.get("since"), Some(Value::Num(_))) =>
                {
                    entry.get("since").cloned().unwrap_or(Value::Null)
                }
                Value::Obj(_) | Value::Null => Value::Num(now.to_string()),
                _ => return Ok(()),
            };
            if let Value::Obj(o) = &mut cur {
                o.retain(|(k, _)| *k != unnamed);
            }
            cur.set(
                &key,
                base(vec![
                    ("status", Value::str("protected")),
                    ("since", since),
                    ("reason", Value::str(r)),
                ]),
            );
            state::write(file, &(cur.pretty() + "\n"));
            return Ok(());
        }
        if status != "unknown" {
            if let Value::Obj(o) = &mut cur {
                o.retain(|(k, _)| *k != key && *k != unnamed);
            }
            state::write(file, &(cur.pretty() + "\n"));
            return Ok(());
        }
        // A protected entry is no earlier failed attempt: a run starts afresh.
        let prev = match &entry {
            Value::Obj(_) if entry.get_str("status") == Some("protected") => {
                Some(Value::Obj(Vec::new()))
            }
            Value::Obj(_) | Value::Null | Value::Bool(false) => Some(entry.clone()),
            _ => None,
        };
        let (since, attempts, reported) = match prev {
            Some(p) => {
                let cell = |k: &str, d: &str| {
                    let v = jq::idx(&p, k).unwrap_or(&NULL);
                    let s = if v.truthy() {
                        jq::tostring(v)
                    } else {
                        d.to_string()
                    };
                    s.replace('\\', "\\\\")
                        .replace('\t', "\\t")
                        .replace('\n', "\\n")
                        .replace('\r', "\\r")
                };
                let line = [
                    cell("since", "0"),
                    cell("attempts", "0"),
                    cell("reported", "false"),
                ]
                .join("\t");
                let f = read_ifs(&line, '\t', 3);
                (f[0].clone(), f[1].clone(), f[2].clone())
            }
            None => (String::new(), String::new(), String::new()),
        };
        let since = match since.parse::<i64>() {
            Ok(s) if !since.starts_with('0') && since.bytes().all(|b| b.is_ascii_digit()) => s,
            _ => now,
        };
        let attempts = if !attempts.is_empty() && attempts.bytes().all(|b| b.is_ascii_digit()) {
            attempts.parse::<u64>().unwrap_or(0)
        } else {
            0
        } + 1;
        let mut reported = reported == "true";
        let limit = std::env::var("CEL_GC_RETIRE_ALERT_ATTEMPTS")
            .ok()
            .filter(|l| {
                !l.starts_with('0') && !l.is_empty() && l.bytes().all(|b| b.is_ascii_digit())
            })
            .and_then(|l| l.parse::<u64>().ok())
            .unwrap_or(6);
        if !reported && (attempts >= limit || now - since >= 86400) {
            let (mut to, mut ws) = ("root".to_string(), String::new());
            if !wsdir.is_empty() {
                ws = m.ws_name(wsdir)?;
                let product = m.product(wsdir, repo)?;
                if !product.is_empty() {
                    to = m.agent_name(&format!("{product}-orch"))?;
                }
            }
            let (who, look) = if pane == "-" {
                (
                    agent.to_string(),
                    "look at the PR's reviewer panes".to_string(),
                )
            } else if agent.is_empty() {
                (
                    format!("in pane {pane}"),
                    format!("look at its pane ({pane})"),
                )
            } else {
                (agent.to_string(), format!("look at its pane ({pane})"))
            };
            let who = if who.is_empty() {
                who
            } else {
                format!(" {who}")
            };
            let msg = format!(
                "gc: the Rex reviewer{who} for {repo}#{pr} could not be retired: {reason} - {attempts} attempts since {}. `cel gc` retries it every tick, but this reason has not cleared on its own: {look}, then fix the cause or retire it by hand. Until then it keeps its memory.",
                local_minute(since)
            );
            let fp = format!(
                "gc-reviewer-retire-{}-{repo}-{pr}",
                if agent.is_empty() { pane } else { agent }
            );
            // a send that failed was not a report; the next attempt retries it
            if m.send(&to, &msg, &ws, &fp)? {
                reported = true;
            }
        }
        cur.set(
            &key,
            base(vec![
                ("since", Value::Num(since.to_string())),
                ("attempts", Value::Num(attempts.to_string())),
                ("reason", Value::str(reason)),
                ("reported", Value::Bool(reported)),
            ]),
        );
        state::write(file, &(cur.pretty() + "\n"));
        Ok(())
    };
    match state::locked(file, body) {
        Ok(Some(r)) => r,
        // a skip is said by `locked`, with which skip it was; this attempt is not counted and the next redoes it
        Ok(None) => Ok(()),
        // the lock file cannot be opened: said here, as it must not pass without a word
        Err(e) => {
            crate::sys::warn(&format!(
                "gc: {} is not updated this time: the lock {}.lock cannot be opened ({e}) - this attempt is not counted, the next redoes it",
                file.display(),
                file.display()
            ));
            Ok(())
        }
    }
}

/// `jq <args>` on `input`: what it printed, whatever its status.
pub(crate) fn jq_out(args: &[&str], input: &str) -> String {
    let Ok(mut c) = Command::new("jq")
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
    else {
        return String::new();
    };
    if let Some(mut i) = c.stdin.take() {
        let _ = i.write_all(input.as_bytes());
    }
    c.wait_with_output()
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        .unwrap_or_default()
}

/// The roster's row for `pane`, as `[.result.agents[]? | select(.pane_id ==
/// $p)][0]` finds it: Ok(None) when there is none, Err where jq fails.
fn roster_row<'a>(agents: Option<&'a Value>, pane: &str) -> Result<Option<&'a Value>, ()> {
    let v = agents.ok_or(())?;
    for a in jq::each(jq::path(v, &["result", "agents"])?) {
        if *jq::idx(a, "pane_id")? == Value::str(pane) {
            return Ok(Some(a));
        }
    }
    Ok(None)
}

/// `pane_cwd`: the path without a trailing " (deleted)".
fn pane_cwd(c: &str) -> &str {
    c.strip_suffix(" (deleted)").unwrap_or(c)
}

/// The pane's cwd on the roster, or "".
fn roster_cwd(agents: Option<&Value>, pane: &str) -> String {
    let c = match roster_row(agents, pane) {
        Ok(Some(r)) => jq::raw(jq::or(r.get("cwd").unwrap_or(&NULL), &Value::str(""))),
        _ => String::new(),
    };
    pane_cwd(c.split('\n').next().unwrap_or("")).to_string()
}

/// EVERY REVIEWER IN SIGHT, from both directions: the rows `cel agent start`
/// recorded, and the reviewer panes on the roster nobody recorded. A pane in
/// both is ONE reviewer - keyed by pane id, so it is never closed or counted
/// twice. A recorded pane not on the roster is `gone`; a row with no
/// workspace of its own gets the one its live process proves
/// (reviewer_pane_workspace), and says so (`attributed`).
pub(crate) fn candidates(b: &mut Bridge, rows: &str, agents: &str) -> R<Vec<Value>> {
    let roster = jq::parse(agents);
    let scope = b.get("_REVIEWERS_JQ_SCOPE")?;
    let program = format!(
        "{scope}.[] | [.repo, (.pr | tostring), .pane, (.agent // \"\"), (.repodir // \"\"), (.backend // \"herdr\"), (rv_ws // \"\"), (.focus // \"\"), (.kind // \"review\")] | join(\"\\u001f\")"
    );
    let mut out: Vec<Value> = Vec::new();
    for line in jq_out(&["-r", &program], rows).split('\n') {
        let mut f = line.splitn(9, '\x1f').map(str::to_string);
        let mut next = || f.next().unwrap_or_default();
        let (repo, pr, pane, agent, rd, backend, mut ws, focus, kind) = (
            next(),
            next(),
            next(),
            next(),
            next(),
            next(),
            next(),
            next(),
            next(),
        );
        if repo.is_empty() || pane.is_empty() {
            continue;
        }
        let row = roster_row(roster.as_ref(), &pane);
        let status = match row {
            Ok(r) => jq::raw(jq::or(
                r.and_then(|r| r.get("agent_status")).unwrap_or(&NULL),
                &Value::str("gone"),
            )),
            Err(()) => "unknown".into(),
        };
        let observed = match row {
            Ok(Some(r)) if r.get("backend").is_some_and(Value::truthy) => {
                jq::raw(&r.get("backend").cloned().unwrap_or(Value::Null))
            }
            _ => String::new(),
        };
        let backend = if !observed.is_empty() {
            observed
        } else if !backend.is_empty() {
            backend
        } else {
            "herdr".into()
        };
        let mut attributed = false;
        if ws.is_empty() && status != "gone" {
            ws = b.call(&["reviewer_pane_workspace", agents, &pane])?.out;
            attributed = !ws.is_empty();
        }
        let cwd = roster_cwd(roster.as_ref(), &pane);
        out.push(Value::obj([
            ("repo", Value::str(repo)),
            ("pr", Value::str(pr)),
            ("focus", Value::str(focus)),
            (
                "kind",
                Value::str(if kind.is_empty() {
                    "review".into()
                } else {
                    kind
                }),
            ),
            ("pane", Value::str(pane)),
            ("agent", Value::str(agent)),
            ("status", Value::str(status)),
            ("cwd", Value::str(cwd)),
            ("repodir", Value::str(rd)),
            ("backend", Value::str(backend)),
            ("workspace", Value::str(ws)),
            ("recorded", Value::Bool(true)),
            ("attributed", Value::Bool(attributed)),
        ]));
    }
    let found = b.call(&["reviewers_discover", agents])?.out;
    for line in found.split('\n') {
        let f = read_ifs(line, '\t', 8);
        let [repo, pr, pane, agent, status, backend, focus, kind] = &f[..] else {
            continue;
        };
        if pane.is_empty() || out.iter().any(|c| c.get_str("pane") == Some(pane)) {
            continue;
        }
        let cwd = roster_cwd(roster.as_ref(), pane);
        let ws = b.call(&["reviewer_pane_workspace", agents, pane])?.out;
        out.push(Value::obj([
            ("repo", Value::str(repo.as_str())),
            ("pr", Value::str(pr.as_str())),
            ("focus", Value::str(focus.as_str())),
            (
                "kind",
                Value::str(if kind.is_empty() { "review" } else { kind }),
            ),
            ("pane", Value::str(pane.as_str())),
            ("agent", Value::str(agent.as_str())),
            ("status", Value::str(status.as_str())),
            ("cwd", Value::str(cwd)),
            (
                "backend",
                Value::str(if backend.is_empty() { "herdr" } else { backend }),
            ),
            ("workspace", Value::str(ws)),
            ("recorded", Value::Bool(false)),
        ]));
    }
    Ok(out)
}

/// The retirement answered (valid JSON naming no retirement proof of ours).
fn answered(retirement: &str, statuses: Option<&[&str]>) -> bool {
    match jq::parse(retirement) {
        Some(v @ Value::Obj(_)) => {
            v.get("proof").is_none()
                && statuses.is_none_or(|s| v.get_str("status").is_some_and(|x| s.contains(&x)))
        }
        _ => false,
    }
}

/// A recorded Rex reviewer whose pane left the roster is gone only when all
/// of these are facts: the retirement answered and names no retirement proof
/// of ours (prepared/exit debt is settled by replay, never dropped), no
/// launch for the alias is unresolved, and the receipt is absent, belongs to
/// another pane, or records a PID generation that has exited.
pub(crate) fn runtime_gone(b: &mut Bridge, agent: &str, pane: &str, retirement: &str) -> R<bool> {
    if agent.is_empty() || !answered(retirement, None) {
        return Ok(false);
    }
    let f = b.call(&["_rex_file", agent])?.out;
    let p = Path::new(&f);
    let side = |s: &str| Path::new(&format!("{f}.{s}")).exists();
    if side("pending") || side("pid") || p.is_symlink() {
        return Ok(false);
    }
    if !p.exists() {
        return Ok(true);
    }
    if b.cond(&["_rex_receipt_valid", &f])? != 0 {
        return Ok(false);
    }
    let owner = std::fs::read_to_string(p)
        .ok()
        .and_then(|t| jq::parse(&t))
        .map(|v| {
            jq::raw(jq::or(
                jq::idx(&v, "pane_id").unwrap_or(&NULL),
                &Value::str(""),
            ))
        })
        .unwrap_or_default();
    if owner != pane {
        return Ok(true);
    }
    Ok(b.cond(&["_rex_live", &f])? != 0)
}

/// `rex/?*/?*`: a Rex pane with its session and terminal named.
fn rex_pane(pane: &str) -> bool {
    pane.strip_prefix("rex/").is_some_and(|r| {
        r.char_indices()
            .any(|(i, c)| c == '/' && i > 0 && i + 1 < r.len())
    })
}

/// The registry write that drops this PR's row for this pane.
const DROP_ROW: &str = "map(select(.repo != $r or (.pr|tostring) != $p or .pane != $pane))";

fn drop_row<'a>(repo: &'a str, pr: &'a str, pane: &'a str) -> [&'a str; 11] {
    [
        "reviewers_update",
        "--arg",
        "r",
        repo,
        "--arg",
        "p",
        pr,
        "--arg",
        "pane",
        pane,
        DROP_ROW,
    ]
}

/// A REVIEWER WHOSE RUNTIME HAS ALREADY ENDED cannot be retired, and its
/// registry row would refuse every relaunch for its PR. It is RECONCILED
/// when all of these are facts, the last ones checked under its receipt's
/// lock: the retirement answered, naming no retirement proof of ours; no
/// launch for its alias is unresolved; its receipt is this row's (name,
/// pane, repo, PR, a Rex reviewer); the PID generation it records has
/// exited (its pid gone, or another process's: its start time differs); no
/// retirement of that generation has begun; Rex says that launch's run in its
/// terminal has ended (the terminal is gone, or it still shows only the
/// finished program, or only the idle login shell a Rex server restart puts
/// in every terminal it restores); and no process still carries the launch
/// (rex_launch_left_nothing). Then the reconcile is recorded beside the
/// retirement proofs (rex_reconcile_record) and the row - only the row -
/// goes (neither on a dry run).
struct Reconciled {
    /// 0 reconciled (reconcilable on a dry run); 1 not provably ended; 2
    /// provably ended but the registry was not updated; 3 provably ended but
    /// its record could not be written, so nothing changed.
    rc: i32,
    /// What Rex said of its terminal: `gone`, `finished <exit status>` or
    /// `restored-shell`.
    terminal: String,
    /// The record's path (a real reconcile).
    evidence: String,
}

fn reconcile(
    b: &mut Bridge,
    agent: &str,
    pane: &str,
    repo: &str,
    pr: &str,
    result: &str,
    dry: bool,
) -> R<Reconciled> {
    let mut done = Reconciled {
        rc: 1,
        terminal: String::new(),
        evidence: String::new(),
    };
    if agent.is_empty() || !rex_pane(pane) || !answered(result, Some(&["unknown", "protected"])) {
        return Ok(done);
    }
    let f = b.call(&["_rex_file", agent])?.out;
    let p = Path::new(&f);
    let lock = format!("{f}.lock");
    if !p.is_file() || p.is_symlink() || Path::new(&lock).is_symlink() {
        return Ok(done);
    }
    let Ok(fd) = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .open(&lock)
    else {
        return Ok(done);
    };
    let side = |s: &str| Path::new(&format!("{f}.{s}")).exists();
    let receipt = || std::fs::read_to_string(p).ok().and_then(|t| jq::parse(&t));
    if fd.try_lock().is_ok()
        && !side("pending")
        && !side("pid")
        && !side("replacing")
        && b.cond(&["_rex_receipt_valid", &f])? == 0
        && receipt().is_some_and(|v| {
            v.get("name") == Some(&Value::str(agent))
                && v.get("pane_id") == Some(&Value::str(pane))
                && v.get("backend") == Some(&Value::str("rex"))
                && v.get("role") == Some(&Value::str("reviewer"))
                && v.get("repo") == Some(&Value::str(repo))
                && jq::tostring(v.get("pr").unwrap_or(&NULL)) == pr
        })
        && b.cond(&["_rex_live", &f])? != 0
    {
        let (pid, start) = receipt()
            .map(|v| {
                let cell = |k: &str| match v.get(k).unwrap_or(&NULL) {
                    Value::Null => String::new(),
                    x => jq::tostring(x),
                };
                let line = format!(
                    "{}\t{}",
                    jq::tostring(v.get("pid").unwrap_or(&NULL)),
                    cell("pid_start")
                );
                let f = read_ifs(&line, '\t', 2);
                (f[0].clone(), f[1].clone())
            })
            .unwrap_or_default();
        let retirements = Path::new(&b.call(&["_rex_state"])?.out).join("retirements");
        let prefix = format!("{agent}-{pid}-{start}-");
        let begun = std::fs::read_dir(&retirements).is_ok_and(|d| {
            d.flatten().any(|e| {
                let n = e.file_name().to_string_lossy().into_owned();
                n.len() >= prefix.len() + 5 && n.starts_with(&prefix) && n.ends_with(".json")
            })
        });
        if !begun {
            let left = b.call(&["rex_launch_left_nothing", &f])?;
            if left.ok() && !left.out.is_empty() && b.cond(&["_rex_live", &f])? != 0 {
                done.terminal = left.out;
                done.rc = 0;
                if !dry {
                    let rec =
                        b.call(&["rex_reconcile_record", &f, repo, pr, pane, &done.terminal])?;
                    if !rec.ok() || rec.out.is_empty() {
                        done.rc = 3;
                    } else {
                        done.evidence = rec.out;
                        let r = b.call(&drop_row(repo, pr, pane))?;
                        if !r.out.is_empty() {
                            sys::err(&format!("{}\n", r.out));
                        }
                        if !r.ok() {
                            done.rc = 2;
                        }
                    }
                }
            }
        }
    }
    drop(fd);
    Ok(done)
}

/// The retirement's answer: what it prints and its status.
pub(crate) struct Answer {
    pub out: String,
    pub rc: i32,
}

fn say(out: &mut String, v: &Value) {
    out.push_str(&v.compact());
    out.push('\n');
}

fn unknown_json(reason: &str) -> Value {
    Value::obj([
        ("status", Value::str("unknown")),
        ("reason", Value::str(reason)),
    ])
}

/// One request to retire a PR's reviewer: what `target` acts on, and how.
#[derive(Clone, Copy)]
pub(crate) struct Ask<'a> {
    pub wsdir: &'a str,
    pub repo: &'a str,
    pub pr: &'a str,
    pub dry: bool,
    pub focus: &'a str,
    pub kind: &'a str,
    pub stop: Stop,
}

/// `cel gc retire-target <wsdir> <repo> <pr> <dry 0|1> [focus] [kind]`:
/// the PR's Rex reviewer (an extra one by its focus, a QA agent by its focus
/// and kind `qa`) retired by its native proof. 0 retired (eligible on a dry
/// run) or reconciled; 3 protected; 2 unknown; 4 when this PR has no Rex
/// reviewer to retire - none, or a Herdr one, which keeps gc's path.
pub(crate) fn target(b: &mut Bridge, ask: Ask) -> R<Answer> {
    let Ask {
        wsdir,
        repo,
        pr,
        dry,
        focus,
        kind,
        stop,
    } = ask;
    let file = retire_file();
    let mut out = String::new();
    let (mut pane, mut agent) = (String::new(), String::new());
    // An unknown answer before the retirement ran is a failed attempt like
    // any other, counted under whatever pane and alias are known by then.
    macro_rules! unknown {
        ($reason:expr) => {{
            let reason: &str = $reason;
            say(&mut out, &unknown_json(reason));
            if !dry {
                note(b, &file, wsdir, repo, pr, &pane, &agent, "unknown", reason)?;
            }
            return Ok(Answer { out, rc: 2 });
        }};
    }
    let roster = b.call_quiet(&["cel_agent_list"])?;
    let valid = roster.ok()
        && jq::parse(&roster.out)
            .is_some_and(|v| matches!(jq::path(&v, &["result", "agents"]), Ok(Value::Arr(_))));
    if !valid {
        unknown!("native_inventory_unreadable");
    }
    let rows = b.call(&["reviewers_rows"])?;
    if !rows.ok() {
        unknown!("reviewer_registry_unreadable");
    }
    // Another workspace's row for the same repo and PR is another review,
    // and a row with no proven workspace is this one's only by the registry
    // key's own rule (no other workspace has the repo).
    let here = jq::parse(&b.call(&["_reviewers_here", wsdir, repo])?.out);
    let cands = candidates(b, &rows.out, &roster.out)?;
    let Some(here) = here else {
        unknown!("candidate_inventory_invalid");
    };
    let mut selected = Vec::new();
    for c in &cands {
        let s = |k: &str, d: &str| jq::raw(jq::or(c.get(k).unwrap_or(&NULL), &Value::str(d)));
        let ws = s("workspace", "");
        let mine = if ws.is_empty() {
            here.truthy()
        } else {
            ws == wsdir
        };
        if c.get_str("repo") == Some(repo)
            && jq::tostring(c.get("pr").unwrap_or(&NULL)) == pr
            && s("focus", "") == focus
            && s("kind", "review") == kind
            && mine
        {
            selected.push(c);
        }
    }
    let one = match selected[..] {
        [] => {
            say(
                &mut out,
                &Value::obj([
                    ("status", Value::str("absent")),
                    ("reason", Value::str("no_reviewer_for_pull_request")),
                ]),
            );
            return Ok(Answer { out, rc: 4 });
        }
        [one] => one,
        _ => unknown!("multiple_reviewers_for_pull_request"),
    };
    pane = jq::tostring(one.get("pane").unwrap_or(&NULL));
    agent = match one.get("agent") {
        Some(Value::Str(a)) => a.clone(),
        None | Some(Value::Null) => String::new(),
        Some(x) => jq::tostring(x),
    };
    let backend = jq::raw(jq::or(
        one.get("backend").unwrap_or(&NULL),
        &Value::str("herdr"),
    ));
    if backend != "rex" && !pane.starts_with("rex/") {
        say(
            &mut out,
            &Value::obj([
                ("status", Value::str("absent")),
                ("reason", Value::str("herdr_reviewer_keeps_gc_path")),
            ]),
        );
        return Ok(Answer { out, rc: 4 });
    }
    if agent.is_empty() {
        unknown!("reviewer_identity_missing");
    }
    let repodir = format!("{wsdir}/repos/{repo}");
    let mut call = vec![
        "rex_reviewer_retire",
        repo,
        pr,
        pane.as_str(),
        agent.as_str(),
        if dry { "1" } else { "0" },
        repodir.as_str(),
    ];
    // the plain retirement is asked for exactly as it always was
    if stop != Stop::Plain {
        call.push(stop.arg());
    }
    let r = b.call(&call)?;
    let (result, rc) = (r.out, r.status);
    let parsed = jq::parse(&result);
    let Some(status) = parsed.as_ref().and_then(|v| match jq::idx(v, "status") {
        Ok(Value::Str(s)) => Some(s.trim_end_matches('\n').to_string()),
        _ => None,
    }) else {
        unknown!("invalid native retirement response");
    };
    let reason_or = |d: &str| {
        parsed
            .as_ref()
            .map(|v| {
                jq::raw(jq::or(
                    jq::idx(v, "reason").unwrap_or(&NULL),
                    &Value::str(d),
                ))
            })
            .unwrap_or_default()
    };
    // What a wedged retirement saw (its PR, its last progress, its evidence) rides with the reconcile.
    let wedged = parsed.as_ref().and_then(|v| v.get("wedged")).cloned();
    // NOTHING LEFT TO RETIRE: a runtime that had already ended is
    // reconciled, and the count of failed attempts ends with it.
    if status != "retired" && status != "eligible" {
        let done = reconcile(b, &agent, &pane, repo, pr, &result, dry)?;
        match done.rc {
            0 => {
                if !dry {
                    note(b, &file, wsdir, repo, pr, &pane, &agent, "retired", "")?;
                }
                let receipt = b.call(&["_rex_file", &agent])?.out;
                let mut said = Value::obj([
                    (
                        "status",
                        Value::str(if dry { "eligible" } else { "reconciled" }),
                    ),
                    ("reason", Value::str("runtime_already_ended")),
                    ("receipt", Value::str(receipt)),
                    ("pane", Value::str(pane.as_str())),
                    ("terminal", Value::str(done.terminal)),
                ]);
                if !dry {
                    said.set("evidence", Value::str(done.evidence));
                }
                if let Some(w) = &wedged {
                    said.set("wedged", w.clone());
                }
                say(&mut out, &said);
                return Ok(Answer { out, rc: 0 });
            }
            rc @ (2 | 3) => {
                const OWED: &str = "runtime already ended; reviewer registry cleanup remains owed";
                const UNRECORDED: &str =
                    "runtime already ended; its reconcile could not be recorded, so its row stays";
                let reason = if rc == 2 { OWED } else { UNRECORDED };
                if !dry {
                    note(b, &file, wsdir, repo, pr, &pane, &agent, "unknown", reason)?;
                }
                say(
                    &mut out,
                    &Value::obj([
                        ("status", Value::str("unknown")),
                        ("reason", Value::str(reason)),
                        ("pane", Value::str(pane.as_str())),
                    ]),
                );
                return Ok(Answer { out, rc: 2 });
            }
            _ => {}
        }
    }
    // The same count gc keeps: land's attempt is its first.
    if !dry {
        match (rc, status.as_str()) {
            (0, "retired") => note(b, &file, wsdir, repo, pr, &pane, &agent, "retired", "")?,
            (3, "protected") => {
                let reason = reason_or("protected");
                note(
                    b,
                    &file,
                    wsdir,
                    repo,
                    pr,
                    &pane,
                    &agent,
                    "protected",
                    &reason,
                )?
            }
            _ => {
                let reason = reason_or("native retirement proof unavailable");
                note(b, &file, wsdir, repo, pr, &pane, &agent, "unknown", &reason)?
            }
        }
    }
    let mut parsed = parsed.unwrap_or(Value::Null);
    if rc == 0 && !dry && status == "retired" {
        // A QA agent's preview and checkout go with it, released while its
        // row still names them - unless its PR is still open: those are kept,
        // by what the retirement rested on, not by the flag that was given.
        let kept = parsed.get("openPr") == Some(&Value::Bool(true));
        if kind == "qa" && !kept {
            let r = b.call(&["reviewer_checkout_release", repo, pr, &pane])?;
            if !r.out.is_empty() {
                sys::err(&format!("{}\n", r.out));
            }
        }
        let r = b.call(&drop_row(repo, pr, &pane))?;
        if !r.out.is_empty() {
            out.push_str(&r.out);
            out.push('\n');
        }
        if !r.ok() {
            parsed.set("status", Value::str("unknown"));
            parsed.set(
                "reason",
                Value::str("native runtime retired; reviewer registry cleanup remains owed"),
            );
            say(&mut out, &parsed);
            return Ok(Answer { out, rc: 2 });
        }
    } else if rc == 0 && !(dry && (status == "eligible" || status == "retired")) {
        say(
            &mut out,
            &unknown_json("native retirement phase did not match its result"),
        );
        return Ok(Answer { out, rc: 2 });
    }
    if matches!(parsed, Value::Obj(_)) {
        parsed.set("pane", Value::str(pane.as_str()));
        say(&mut out, &parsed);
    }
    Ok(Answer { out, rc })
}

const STOP_USAGE: &str =
    "usage: cel agent stop reviewer <repo>#<pr> [--focus F | --qa F] [--workspace W] [--dry-run] [--open-pr | --wedged]";

/// What `cel agent stop reviewer` may do beyond the plain retirement: `--open-pr` (an idle reviewer
/// of an open PR, retired on purpose) or `--wedged` (a reviewer stuck working whose PR ended). Only
/// stop_main asks for either; gc's sweep and `cel pr land` retire Plain, exactly as before.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Stop {
    Plain,
    OpenPr,
    Wedged,
}

impl Stop {
    /// The word rex_reviewer_retire takes for it ("" for the plain retirement).
    fn arg(self) -> &'static str {
        match self {
            Stop::Plain => "",
            Stop::OpenPr => "open-pr",
            Stop::Wedged => "wedged",
        }
    }
}

/// `cel gc retire-target <wsdir> <repo> <pr> <dry 0|1> [focus] [kind]`.
pub(crate) fn target_main(b: &mut Bridge, args: &[String]) -> R<i32> {
    let a = |i: usize| args.get(i).map(String::as_str);
    let (Some(wsdir), Some(repo), Some(pr), Some(dry @ ("0" | "1"))) = (a(0), a(1), a(2), a(3))
    else {
        sys::out(&cel_format::term::err(
            "usage: cel gc retire-target <wsdir> <repo> <pr> <dry 0|1> [focus] [kind]",
        ));
        return Ok(1);
    };
    if args.len() > 6 {
        sys::out(&cel_format::term::err(
            "usage: cel gc retire-target <wsdir> <repo> <pr> <dry 0|1> [focus] [kind]",
        ));
        return Ok(1);
    }
    let kind = a(5).filter(|k| !k.is_empty()).unwrap_or("review");
    let focus = a(4).unwrap_or("");
    let ask = Ask {
        wsdir,
        repo,
        pr,
        dry: dry == "1",
        focus,
        kind,
        stop: Stop::Plain,
    };
    let ans = target(b, ask)?;
    sys::out(&ans.out);
    Ok(ans.rc)
}

/// `cel agent stop reviewer <repo>#<pr> [--focus F | --qa F] [--workspace
/// W] [--dry-run]` (`cel gc retire-reviewer`): one PR's Rex reviewer,
/// retired - or reconciled when its runtime already ended - and the answer
/// printed as JSON.
pub(crate) fn stop_main(b: &mut Bridge, args: &[String]) -> R<i32> {
    let die = |m: &str| -> R<i32> {
        sys::out(&cel_format::term::err(m));
        Ok(1)
    };
    let Some(r) = args.first() else {
        return die(STOP_USAGE);
    };
    let (mut workspace, mut dry, mut focus, mut kind) = (None, false, String::new(), "review");
    let mut stop = Stop::Plain;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--workspace" => {
                let Some(w) = args.get(i + 1) else {
                    return die(STOP_USAGE);
                };
                workspace = Some(w.clone()).filter(|w| !w.is_empty());
                i += 2;
            }
            f @ ("--focus" | "--qa") => {
                match args.get(i + 1) {
                    Some(v) if focus.is_empty() => focus = v.clone(),
                    _ => return die(STOP_USAGE),
                }
                kind = if f == "--qa" { "qa" } else { "review" };
                i += 2;
            }
            f @ ("--open-pr" | "--wedged") => {
                let asked = if f == "--open-pr" {
                    Stop::OpenPr
                } else {
                    Stop::Wedged
                };
                if stop != Stop::Plain && stop != asked {
                    sys::err(&format!(
                        "{}\n",
                        cel_format::term::err(
                            "reviewer retirement: at most one of --open-pr and --wedged"
                        )
                    ));
                    return Ok(1);
                }
                stop = asked;
                i += 1;
            }
            "--dry-run" => (dry, i) = (true, i + 1),
            _ => return die(STOP_USAGE),
        }
    }
    let Some((repo, pr)) = r.split_once('#') else {
        return die(STOP_USAGE);
    };
    if repo.is_empty() || pr.is_empty() || !pr.bytes().all(|c| c.is_ascii_digit()) {
        return die(STOP_USAGE);
    }
    if !focus.is_empty() && b.cond(&["review_focus_valid", &focus, kind])? != 0 {
        let why = b.call(&["review_focus_refusal", &focus, kind])?.out;
        return die(&format!("reviewer retirement: {why}"));
    }
    let wsdir = match &workspace {
        // registry_require says its own refusal on stderr, which the bridge passes
        // through; the status alone ends the command
        Some(w) => match b.call(&["registry_require", w])? {
            x if x.ok() => x.out,
            x => return Ok(x.status),
        },
        None => match b.call(&["ws_current"])? {
            x if x.ok() => x.out,
            _ => {
                // a refusal about the workspace is on stderr: the caller takes stdout as the answer
                sys::err(&cel_format::term::err(
                    "reviewer retirement requires --workspace outside a registered workspace",
                ));
                return Ok(1);
            }
        },
    };
    let names = b.call(&["ws_repo_names", &wsdir])?;
    if !names.ok() || !names.out.split('\n').any(|n| n == repo) {
        sys::err(&cel_format::term::err(
            "reviewer retirement: repo is not in the requested workspace",
        ));
        return Ok(1);
    }
    // with no focus it is the plain reviewer, whatever the flag said
    let kind = if focus.is_empty() { "review" } else { kind };
    let ask = Ask {
        wsdir: &wsdir,
        repo,
        pr,
        dry,
        focus: &focus,
        kind,
        stop,
    };
    let ans = target(b, ask)?;
    let result = ans.out.trim_end_matches('\n');
    let v = jq::parse(result);
    if ans.rc == 4 {
        let reason = v
            .as_ref()
            .map(|v| jq::raw(v.get("reason").unwrap_or(&NULL)));
        return die(
            if reason.as_deref() == Some("herdr_reviewer_keeps_gc_path") {
                "targeted native retirement supports Rex reviewers; Herdr reviewers retain their canonical GC path"
            } else {
                "reviewer retirement: no unique recorded reviewer target"
            },
        );
    }
    if let Some(v) = &v {
        let pane = jq::raw(v.get("pane").unwrap_or(&NULL));
        // What Rex said of its terminal: gone, still shown with only the
        // finished program (`finished <exit status>`), or with only the idle
        // shell a Rex restart restored there (`restored-shell`).
        let said = v.get_str("terminal").unwrap_or("");
        let terminal = if said == "restored-shell" {
            "its terminal shows only the idle shell a Rex restart restored there".to_string()
        } else if let Some(code) = said.strip_prefix("finished ") {
            format!("its terminal shows only its finished program (exit {code})")
        } else {
            "its terminal is gone".to_string()
        };
        match (v.get_str("status"), v.get_str("reason")) {
            (Some("reconciled"), Some("runtime_already_ended")) => sys::err(&cel_format::term::ok(&format!(
                "reconciled: runtime already ended - the reviewer for {r} (pane {pane}) had no runtime left to retire and {terminal}; its registry row was dropped, its receipt, checkout, native session and verdicts are kept, and cel agent start reviewer can start a fresh one"
            ))),
            (Some("eligible"), Some("runtime_already_ended")) => sys::err(&cel_format::term::ok(&format!(
                "would reconcile: runtime already ended - the reviewer for {r} (pane {pane}) has no runtime left and {terminal}; only its registry row would go"
            ))),
            _ => {}
        }
    }
    if let Some(v) = &v {
        says_stop(stop, r, v);
    }
    sys::out(&format!("{result}\n"));
    Ok(ans.rc)
}

/// What `cel agent stop reviewer` says on stderr beyond its JSON: where a deliberate retirement kept
/// the transcript, the verdicts and the worktree; what a wedged retirement found; and what names
/// --open-pr. The JSON on stdout is the same as before.
fn says_stop(stop: Stop, r: &str, v: &Value) {
    let status = v.get_str("status").unwrap_or("");
    let reason = v.get_str("reason").unwrap_or("");
    let pane = v.get_str("pane").unwrap_or("");
    let field = |k: &str| v.get_str(k).unwrap_or("-").to_string();
    let facts = wedged_facts(v.get("wedged"));
    match (status, reason) {
        ("retired", "pull_request_open_deliberate") => sys::err(&cel_format::term::ok(&format!(
            "retired on purpose: the reviewer for {r} (pane {pane}) was idle and its PR is still open. Kept: the transcript {native}, the verdicts {verdicts} and the worktree {checkout}, uncommitted files included. cel agent start reviewer for {r} starts a fresh reviewer in that worktree, on the review model the workspace names now",
            native = field("native"),
            verdicts = field("verdict"),
            checkout = field("checkout"),
        ))),
        ("eligible", "pull_request_open_deliberate") => sys::err(&cel_format::term::ok(&format!(
            "would retire on purpose: the reviewer for {r} (pane {pane}) is idle and its PR is still open; its transcript, verdicts and worktree would be kept"
        ))),
        ("eligible", "wedged_runtime") => sys::err(&cel_format::term::ok(&format!(
            "would close the Rex block of the reviewer for {r} (pane {pane}), stuck working: {facts}; nothing is closed on a dry run"
        ))),
        ("reconciled", "runtime_already_ended") if stop == Stop::Wedged => sys::err(&cel_format::term::ok(&format!(
            "wedged: {facts}"
        ))),
        ("unknown", "wedged_runtime_closed") => sys::err(&cel_format::term::err(&format!(
            "wedged: the Rex block of the reviewer for {r} (pane {pane}) was closed ({facts}), but its registry row was not reconciled; cel agent start reviewer for {r} reconciles it once its runtime has ended"
        ))),
        ("protected" | "unknown", "pull_request_open") if stop == Stop::Plain => sys::err(&cel_format::term::err(&format!(
            "the PR of {r} is still open, so its reviewer stays. To retire it deliberately (it idle, its own verdict on record): cel agent stop reviewer {r} --open-pr"
        ))),
        ("protected" | "unknown", _) if stop == Stop::Wedged && !reason.is_empty() => sys::err(&cel_format::term::err(&format!(
            "not retired: {}", wedged_refusal(reason, r, v.get("wedged"))
        ))),
        _ => {}
    }
}

/// What a wedged retirement found, in one line: the PR's state and head, the last progress and
/// where it came from, and whether its log was where the receipt said. The receipt's own rewrite
/// is named and not counted.
fn wedged_facts(w: Option<&Value>) -> String {
    let Some(w) = w else {
        return String::new();
    };
    let pr = w.get("pullRequest");
    let state = pr.and_then(|p| p.get_str("state")).unwrap_or("?");
    let head = pr.and_then(|p| p.get_str("headRefOid")).unwrap_or("?");
    let progress = w.get("progress");
    let at = progress.and_then(|p| p.get_str("at")).unwrap_or("?");
    let source = progress.and_then(|p| p.get_str("source")).unwrap_or("?");
    let unwritable = if jq::raw(
        progress
            .and_then(|p| p.get("unwritableSessionLog"))
            .unwrap_or(&NULL),
    ) == "true"
    {
        ", an unwritable session log: the log at its recorded place is gone, so the one under the sessions root was read"
    } else {
        ""
    };
    let rewritten = w.get_str("receiptRewritten").unwrap_or("?");
    let evidence = w.get_str("evidence").unwrap_or("not written (dry run)");
    format!(
        "its PR is {state} at head {head}; its last progress was {at} ({source}){unwritable}; its receipt was rewritten at {rewritten}, which is not progress; evidence {evidence}"
    )
}

/// Why --wedged refused, by the condition that failed (its name in brackets).
fn wedged_refusal(reason: &str, r: &str, w: Option<&Value>) -> String {
    let progress = w.and_then(|w| w.get("progress"));
    let at = progress.and_then(|p| p.get_str("at")).unwrap_or("-");
    let source = progress.and_then(|p| p.get_str("source")).unwrap_or("-");
    match reason {
        "recent_progress" => format!("its progress is recent (last {at}, {source}), so it is not wedged [recent_progress]"),
        "reviewer_idle_not_wedged" => format!("the reviewer is idle, so it is not wedged - retire it with the plain command: cel agent stop reviewer {r} [reviewer_idle_not_wedged]"),
        "reviewer_not_working" => "its status is not working, and --wedged is for a reviewer stuck working [reviewer_not_working]".to_string(),
        "pull_request_open" => "its PR is still open, and --wedged needs it merged or closed (an open PR can still take a push or a re-review request) [pull_request_open]".to_string(),
        "session_log_unreadable" => "its session log cannot be read: it is unwritable at its recorded place, and no log under the sessions root carries its session id [session_log_unreadable]".to_string(),
        "wedged_threshold_invalid" => "CEL_REVIEWER_WEDGED_MIN must be digits of minutes [wedged_threshold_invalid]".to_string(),
        other => format!("refused: {other}"),
    }
}

/// `cel gc doctor-lines`: what `cel doctor` says of gc, from the last
/// sweep's state rather than a sweep of its own (a doctor that swept would
/// take the registry lock every time it ran). A gc that could identify
/// nothing; every Rex reviewer kept as protected, with its reason and since
/// when; and each registered repo's worktrees as the last sweep left them.
pub(crate) fn doctor_main() -> i32 {
    let kept = state_path("CEL_GC_KEPT_STATE", "gc-kept.json");
    let text = std::fs::read_to_string(&kept).ok();
    if let Some(n) = text.as_deref().and_then(unidentified) {
        sys::warn(&format!(
            "gc: {n} worktrees unidentified - cel gc --dry-run to see them"
        ));
    }
    if let Ok(t) = std::fs::read_to_string(retire_file()) {
        for l in protected_lines(&t) {
            sys::warn(&l);
        }
    }
    if let Some(t) = text {
        for l in repo_lines(&t, sys::now()) {
            sys::ok(&l);
        }
    }
    0
}

/// The last sweep's count of unidentified worktrees, when it is one.
fn unidentified(text: &str) -> Option<u64> {
    let v = jq::parse(text)?;
    let mut n = None;
    for r in REASONS {
        let x = jq::idx(&v, r).ok()?;
        let s = jq::tostring(jq::or(x, &Value::Num("0".into())));
        if r == "unidentified" && s.bytes().all(|b| b.is_ascii_digit()) && !s.is_empty() {
            n = s.parse::<u64>().ok();
        }
    }
    n.filter(|n| *n > 0)
}

/// strftime("%d %b %H:%M") of an epoch, in UTC.
fn utc_minute(v: &Value) -> Option<String> {
    let s = jq::num(v)?.floor();
    if !s.is_finite() {
        return None;
    }
    let iso = cel_format::time::iso_utc(s as i64);
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let m: usize = iso.get(5..7)?.parse().ok()?;
    Some(format!(
        "{} {} {}",
        iso.get(8..10)?,
        MONTHS.get(m - 1)?,
        iso.get(11..16)?
    ))
}

/// Every reviewer kept as protected, as cel doctor says it.
fn protected_lines(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let Some(v) = jq::parse(text) else {
        return out;
    };
    for e in jq::each(&v) {
        if !matches!(e, Value::Obj(_)) || e.get_str("status") != Some("protected") {
            continue;
        }
        let g = |k: &str| e.get(k).unwrap_or(&NULL);
        let Some(since) = utc_minute(g("since")) else {
            break;
        };
        let (repo, pr) = (jq::tostring(g("repo")), jq::tostring(g("pr")));
        out.push(format!(
            "Rex reviewer {} for {repo}#{pr} kept since {since} UTC: {} - cel gc retires it once that clears; by hand: cel agent stop reviewer {repo}#{pr} --dry-run",
            jq::tostring(jq::or(g("agent"), g("pane"))),
            jq::tostring(g("reason")),
        ));
    }
    out
}

/// The last sweep's line per repo, as gc printed it.
fn repo_lines(text: &str, now: i64) -> Vec<String> {
    let Some(v) = jq::parse(text) else {
        return Vec::new();
    };
    let Some(at) = jq::idx(&v, "at").ok().and_then(jq::num).map(f64::floor) else {
        return Vec::new();
    };
    if !(0.0..9.0e18).contains(&at) {
        return Vec::new();
    }
    let mut when = format!("last gc sweep {}m ago", (now - at as i64) / 60);
    if v.get("dry") == Some(&Value::Bool(true)) {
        when.push_str(", a dry run");
    }
    let repos = jq::or(v.get("repos").unwrap_or(&NULL), &Value::Arr(Vec::new())).clone();
    jq::each(&repos)
        .into_iter()
        .filter(|o| matches!(o, Value::Obj(_)))
        .map(|o| format!("{when}: {}", repo_render(o)))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use cel_format::json;

    #[derive(Default)]
    struct Box_ {
        sent: Vec<(String, String, String, String)>,
        fail: bool,
        /// The repo belongs to no product: `ws_product_of_repo` prints nothing.
        no_product: bool,
    }

    impl Mail for Box_ {
        fn ws_name(&mut self, _: &str) -> R<String> {
            Ok("bundle".into())
        }
        fn product(&mut self, _: &str, repo: &str) -> R<String> {
            Ok(if self.no_product {
                String::new()
            } else {
                repo.into()
            })
        }
        fn agent_name(&mut self, alias: &str) -> R<String> {
            Ok(alias.into())
        }
        fn send(&mut self, to: &str, msg: &str, ws: &str, fp: &str) -> R<bool> {
            self.sent
                .push((to.into(), msg.into(), ws.into(), fp.into()));
            Ok(!self.fail)
        }
    }

    fn dir(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("cel-gc-retire-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn read(f: &Path) -> Value {
        json::parse(&std::fs::read_to_string(f).unwrap()).unwrap()
    }

    #[test]
    fn an_unknown_retirement_is_counted_and_reported_once() {
        let d = dir("count");
        let f = d.join("retire.json");
        let mut m = Box_::default();
        std::env::set_var("CEL_GC_RETIRE_ALERT_ATTEMPTS", "3");
        for _ in 0..4 {
            note(
                &mut m,
                &f,
                "/ws",
                "widget",
                "71",
                "rex/s/t",
                "widget-pr-71-review",
                "unknown",
                "unknown_pi_footer",
            )
            .unwrap();
        }
        std::env::remove_var("CEL_GC_RETIRE_ALERT_ATTEMPTS");
        let e = read(&f);
        let e = e.get("rex/s/t widget-pr-71-review widget#71").unwrap();
        assert_eq!(e.get("attempts"), Some(&Value::Num("4".into())));
        assert_eq!(e.get("reported"), Some(&Value::Bool(true)));
        assert_eq!(m.sent.len(), 1);
        let (to, msg, ws, fp) = &m.sent[0];
        assert_eq!(
            (to.as_str(), ws.as_str(), fp.as_str()),
            (
                "widget-orch",
                "bundle",
                "gc-reviewer-retire-widget-pr-71-review-widget-71"
            )
        );
        assert!(msg.starts_with("gc: the Rex reviewer widget-pr-71-review for widget#71 could not be retired: unknown_pi_footer - 3 attempts since "));
        // retired: the count goes
        note(
            &mut m,
            &f,
            "/ws",
            "widget",
            "71",
            "rex/s/t",
            "widget-pr-71-review",
            "retired",
            "",
        )
        .unwrap();
        assert_eq!(read(&f), Value::Obj(Vec::new()));
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_repo_no_product_owns_is_reported_to_root_not_to_a_product_agent() {
        let d = dir("noproduct");
        let f = d.join("retire.json");
        let day_ago = sys::now() - 90000;
        std::fs::write(
            &f,
            format!(r#"{{"rex/s/t a bundle#71":{{"pane":"rex/s/t","agent":"a","repo":"bundle","pr":"71","since":{day_ago},"attempts":1,"reason":"x","reported":false}}}}"#),
        )
        .unwrap();
        let mut m = Box_ {
            no_product: true,
            ..Default::default()
        };
        note(
            &mut m, &f, "/ws", "bundle", "71", "rex/s/t", "a", "unknown", "x",
        )
        .unwrap();
        assert_eq!(m.sent.len(), 1);
        assert_eq!(m.sent[0].0, "root");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_report_that_did_not_go_out_is_retried_and_a_protected_reason_is_kept() {
        let d = dir("retry");
        let f = d.join("retire.json");
        let day_ago = sys::now() - 90000;
        std::fs::write(
            &f,
            format!(r#"{{"rex/s/t a widget#71":{{"pane":"rex/s/t","agent":"a","repo":"widget","pr":"71","since":{day_ago},"attempts":1,"reason":"x","reported":false}}}}"#),
        )
        .unwrap();
        let mut m = Box_ {
            fail: true,
            ..Default::default()
        };
        note(
            &mut m, &f, "", "widget", "71", "rex/s/t", "a", "unknown", "x",
        )
        .unwrap();
        assert_eq!(m.sent.len(), 1);
        assert_eq!(m.sent[0].0, "root");
        assert_eq!(
            read(&f).get("rex/s/t a widget#71").unwrap().get("reported"),
            Some(&Value::Bool(false))
        );
        m.fail = false;
        note(
            &mut m, &f, "", "widget", "71", "rex/s/t", "a", "unknown", "x",
        )
        .unwrap();
        assert_eq!(m.sent.len(), 2);
        note(
            &mut m,
            &f,
            "",
            "widget",
            "71",
            "rex/s/t",
            "a",
            "protected",
            "pending_reviewer_mail",
        )
        .unwrap();
        let e = read(&f);
        let e = e.get("rex/s/t a widget#71").unwrap();
        assert_eq!(e.get_str("status"), Some("protected"));
        assert_eq!(e.get_str("reason"), Some("pending_reviewer_mail"));
        let lines = protected_lines(&std::fs::read_to_string(&f).unwrap());
        assert_eq!(lines.len(), 1);
        assert!(lines[0].starts_with("Rex reviewer a for widget#71 kept since "));
        assert!(lines[0].ends_with(" UTC: pending_reviewer_mail - cel gc retires it once that clears; by hand: cel agent stop reviewer widget#71 --dry-run"));
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_pane_carrying_another_reviewer_starts_afresh() {
        let d = dir("pane");
        let f = d.join("retire.json");
        let mut m = Box_::default();
        note(
            &mut m,
            &f,
            "",
            "widget",
            "71",
            "rex/s/t",
            "widget-pr-71-review",
            "unknown",
            "r",
        )
        .unwrap();
        note(
            &mut m,
            &f,
            "",
            "widget",
            "71",
            "rex/s/t",
            "widget-pr-71-qa",
            "unknown",
            "r",
        )
        .unwrap();
        let v = read(&f);
        let Value::Obj(o) = &v else { panic!() };
        assert_eq!(
            o.iter().map(|(k, _)| k.as_str()).collect::<Vec<_>>(),
            ["rex/s/t widget-pr-71-qa widget#71"]
        );
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn notes_from_concurrent_runs_lose_no_update() {
        let d = dir("race");
        let f = d.join("retire.json");
        std::fs::write(&f, "{}\n").unwrap();
        let hs: Vec<_> = (1..=16)
            .flat_map(|i| {
                let (f1, f2) = (f.clone(), f.clone());
                [
                    std::thread::spawn(move || {
                        let p = format!("rex/r{i}/terminal");
                        let a = format!("widget-pr-{i}-review");
                        note(
                            &mut Box_::default(),
                            &f1,
                            "",
                            "widget",
                            &i.to_string(),
                            &p,
                            &a,
                            "unknown",
                            "fixture",
                        )
                        .unwrap();
                    }),
                    std::thread::spawn(move || {
                        note(
                            &mut Box_::default(),
                            &f2,
                            "",
                            "widget",
                            "99",
                            "rex/r99/terminal",
                            "widget-pr-99-review",
                            "unknown",
                            "fixture",
                        )
                        .unwrap();
                    }),
                ]
            })
            .collect();
        for h in hs {
            h.join().unwrap();
        }
        let Value::Obj(o) = read(&f) else { panic!() };
        assert_eq!(o.len(), 17);
        let e = o
            .iter()
            .find(|(k, _)| k == "rex/r99/terminal widget-pr-99-review widget#99")
            .unwrap();
        assert_eq!(e.1.get("attempts"), Some(&Value::Num("16".into())));
        // no temp left beside it
        assert_eq!(
            std::fs::read_dir(&d)
                .unwrap()
                .filter(|e| e
                    .as_ref()
                    .unwrap()
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".retire.json."))
                .count(),
            0
        );
        std::fs::remove_dir_all(&d).unwrap();
    }

    /// A read that fails must not reset the notes. Forced here with a file its owner cannot
    /// read (skipped as root, which reads anything): the old body took the failure for an
    /// empty record and wrote back only this reviewer's note, losing the other two.
    #[test]
    fn a_note_whose_file_cannot_be_read_leaves_the_others_alone() {
        use std::os::unix::fs::PermissionsExt;
        let d = dir("unreadable");
        let f = d.join("retire.json");
        for i in 1..=3 {
            note(
                &mut Box_::default(),
                &f,
                "",
                "widget",
                &i.to_string(),
                &format!("rex/r{i}/terminal"),
                &format!("widget-pr-{i}-review"),
                "unknown",
                "fixture",
            )
            .unwrap();
        }
        let Value::Obj(before) = read(&f) else {
            panic!()
        };
        assert_eq!(before.len(), 3);
        std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o000)).unwrap();
        if std::fs::read_to_string(&f).is_ok() {
            // root: nothing is unreadable to it
            std::fs::remove_dir_all(&d).unwrap();
            return;
        }
        note(
            &mut Box_::default(),
            &f,
            "",
            "widget",
            "4",
            "rex/r4/terminal",
            "widget-pr-4-review",
            "unknown",
            "fixture",
        )
        .unwrap();
        std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o600)).unwrap();
        let Value::Obj(after) = read(&f) else {
            panic!()
        };
        assert_eq!(
            after.len(),
            3,
            "an unreadable record was replaced by one note"
        );
        std::fs::remove_dir_all(&d).unwrap();
    }

    /// The same race under load, as a loop: 20 rounds of the concurrent writers, each over a
    /// fresh file. Sixteen write DISTINCT keys and sixteen more write the SAME key, so the
    /// round must keep all 17 keys and count all 16 attempts of the shared one: a skipped
    /// update (a lock not had) shows as a missing key or as fewer attempts, and now says why.
    #[test]
    fn notes_from_concurrent_runs_lose_no_update_over_twenty_rounds() {
        for round in 0..20 {
            let d = dir(&format!("race-loop-{round}"));
            let f = d.join("retire.json");
            std::fs::write(&f, "{}\n").unwrap();
            let hs: Vec<_> = (1..=16)
                .flat_map(|i| {
                    let (f1, f2) = (f.clone(), f.clone());
                    [
                        std::thread::spawn(move || {
                            note(
                                &mut Box_::default(),
                                &f1,
                                "",
                                "widget",
                                &i.to_string(),
                                &format!("rex/r{i}/terminal"),
                                &format!("widget-pr-{i}-review"),
                                "unknown",
                                "fixture",
                            )
                            .unwrap();
                        }),
                        std::thread::spawn(move || {
                            note(
                                &mut Box_::default(),
                                &f2,
                                "",
                                "widget",
                                "99",
                                "rex/r99/terminal",
                                "widget-pr-99-review",
                                "unknown",
                                "fixture",
                            )
                            .unwrap();
                        }),
                    ]
                })
                .collect();
            for h in hs {
                h.join().unwrap();
            }
            let Value::Obj(o) = read(&f) else { panic!() };
            assert_eq!(o.len(), 17, "round {round} lost an update");
            let same = o
                .iter()
                .find(|(k, _)| k == "rex/r99/terminal widget-pr-99-review widget#99")
                .unwrap();
            assert_eq!(
                same.1.get("attempts"),
                Some(&Value::Num("16".into())),
                "round {round} lost an attempt of the shared key"
            );
            std::fs::remove_dir_all(&d).unwrap();
        }
    }

    /// A note whose lock is not had is SKIPPED, and the skip is said: this is what a stress
    /// test that sometimes finds fewer keys than it wrote was silently doing. Forced in a child
    /// process (what is said goes to stdout) that holds the lock itself and does not wait.
    #[test]
    fn a_note_skipped_for_want_of_the_lock_says_so() {
        if let Ok(f) = std::env::var("CEL_GC_TEST_HELD") {
            let f = std::path::PathBuf::from(f);
            let held = std::fs::OpenOptions::new()
                .append(true)
                .create(true)
                .open(format!("{}.lock", f.display()))
                .unwrap();
            held.lock().unwrap();
            note(
                &mut Box_::default(),
                &f,
                "",
                "widget",
                "71",
                "rex/s/t",
                "a",
                "unknown",
                "fixture",
            )
            .unwrap();
            return;
        }
        let d = dir("held");
        let f = d.join("retire.json");
        let out = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "retire::tests::a_note_skipped_for_want_of_the_lock_says_so",
                "--nocapture",
                "--test-threads=1",
            ])
            .env("CEL_GC_TEST_HELD", &f)
            .env("CEL_GC_STATE_LOCK_WAIT", "0")
            .output()
            .unwrap();
        assert!(out.status.success(), "{out:?}");
        let said = String::from_utf8_lossy(&out.stdout);
        assert!(
            said.contains("is not updated this time") && said.contains("held by another gc"),
            "a skipped note said nothing: {said}"
        );
        assert!(!f.exists(), "a skipped note wrote");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn doctor_reads_the_last_sweep() {
        assert_eq!(unidentified(r#"{"owner":0,"unidentified":3}"#), Some(3));
        assert_eq!(unidentified(r#"{"unidentified":0}"#), None);
        assert_eq!(unidentified("[1]"), None);
        assert_eq!(unidentified("not json"), None);
        let at = 1_000_000;
        let t = format!(
            r#"{{"at":{at},"dry":true,"repos":[{{"label":"demo/widget","clone":"/c","total":2,"removed":1,"pruned":0,"review":0,"kept":[{{"r":"open-pr","n":1}}],"dry":false}},3]}}"#
        );
        assert_eq!(
            repo_lines(&t, at + 3630),
            ["last gc sweep 60m ago, a dry run: demo/widget (/c): 2 worktrees, 1 removed; kept 1 open-pr"]
        );
        assert!(repo_lines(r#"{"at":"x"}"#, 0).is_empty());
        assert_eq!(
            utc_minute(&Value::Num("0".into())).as_deref(),
            Some("01 Jan 00:00")
        );
        // a since that is no number ends the list where jq stopped
        let p = protected_lines(
            r#"{"a":{"status":"protected","agent":"","pane":"p","repo":"w","pr":"1","since":86400,"reason":"r"},"b":{"status":"protected","since":"x"},"c":{"status":"protected","agent":"z","repo":"w","pr":"2","since":1,"reason":"r"}}"#,
        );
        assert_eq!(p, ["Rex reviewer  for w#1 kept since 02 Jan 00:00 UTC: r - cel gc retires it once that clears; by hand: cel agent stop reviewer w#1 --dry-run"]);
    }

    #[test]
    fn a_rex_pane_names_its_session_and_terminal() {
        assert!(rex_pane("rex/s/t"));
        assert!(rex_pane("rex/s/t/u"));
        assert!(!rex_pane("rex/s/"));
        assert!(!rex_pane("rex//t"));
        assert!(!rex_pane("w:p"));
    }
}
