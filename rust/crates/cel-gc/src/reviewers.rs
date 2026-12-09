//! THE REVIEWER PASS. A reviewer exists
//! to review one pull request, and when that pull request closes the reviewer
//! is done. Not idle-for-a-while, not probably-finished - done, by a fact
//! about the world. The vetoes are the worktree pass's own: a reviewer
//! mid-sentence on a PR that merged a second ago keeps its pane, and a PR
//! whose state cannot be read keeps its reviewer and says so.
//!
//! A reviewer that survives is WRITTEN BACK, recorded or not: the index
//! catches up with the box, so the next `cel agent start reviewer` for that PR reuses
//! the pane instead of splitting another one beside it.
//!
//! THE WRITE BACK IS A MERGE, NOT A SNAPSHOT. This sweep reads the rows once
//! and then spends seconds on the forge per reviewer; a snapshot write would
//! erase a `cel agent start reviewer` landing in that window. So the sweep carries
//! only the facts it established - which panes it closed or found gone, which
//! live panes had no row, which rows its live process attributed - and
//! `reviewers_update` applies them under the registry lock to whatever the
//! file says by then.
//!
//! Through the bridge, because other bash owns them: the rows
//! (reviewers_rows, reviewers_update), Rex retirement (rex_reviewer_retire),
//! checkouts (reviewer_checkout_release, reviewer_checkout_path), verdicts
//! (solo_review_get, review_slot), the registry and workspaces
//! (registry_path, ws_of_checkout, ws_name), memory (mem_tree_rss_mb,
//! boxguard_pressure), config (cel_config_get) and the inbox (cmd_inbox,
//! lib/rt.sh: the Rust `cel inbox` in a child). The candidates, the
//! retirement notes and a gone Rex row's runtime check are [`retire`]'s.
//!
//! DELIBERATELY KEPT FROM THE BASH: where the bash sweep's errexit ended it
//! mid-sweep (a failed write of the unknown clock, an unreadable one, a Rex
//! reviewer whose repo no workspace resolves), this pass ends the same way,
//! with the same status - unlike the review-checkout pass, which carries on
//! (checkouts.rs). The exit status is what the steward reads, so it stays
//! the bash's.

use crate::{path, retire, state, sys, Gc, R};
use cel_format::json::{self, Value};
use cel_proc::bridge::Error as BridgeError;
use std::collections::HashMap;
use std::path::Path;

/// What the pass hands the summary.
#[derive(Default)]
pub(crate) struct Swept {
    pub closed: u64,
    /// `, N reviewer(s) kept (<repo>#<pr>: <reason>; ...)`, or "".
    pub protected: String,
}

/// The sweep's own state, as `_gc_reviewers`' locals were.
#[derive(Default)]
struct Pass {
    /// gc-reviewer-stop.json as the sweep found it (rv_prev).
    prev: Option<Value>,
    /// The clocks still running (rv_next).
    next: Vec<(String, Value)>,
    drop: Vec<Value>,
    adopt: Vec<Value>,
    attrib: Vec<Value>,
    protected: Vec<String>,
    closed: u64,
    /// The finished reviewers closed, for the steward's pressure warning.
    what: String,
    paths: HashMap<String, Option<String>>,
    stop_min: Option<i64>,
}

/// One candidate's facts as the bash read them.
struct Cand {
    v: Value,
    repo: String,
    pr: String,
    pane: String,
    agent: String,
    status: String,
    cwd: String,
    backend: String,
    repodir: String,
    focus: String,
    kind: String,
}

fn digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

/// `$( )`'s trailing newlines removed.
fn chomp(s: String) -> String {
    match s.trim_end_matches('\n').len() {
        n if n == s.len() => s,
        n => s[..n].to_string(),
    }
}

/// `pane_cwd`: the path without a trailing " (deleted)".
fn pane_cwd(c: &str) -> &str {
    c.strip_suffix(" (deleted)").unwrap_or(c)
}

/// `jq -r '.<key> // "<default>"'` on an object, as `$( )` keeps it.
fn alt(v: &Value, key: &str, default: &str) -> String {
    match v.get(key) {
        None | Some(Value::Null) | Some(Value::Bool(false)) => default.to_string(),
        Some(x) => chomp(x.interp()),
    }
}

/// `printf '%s' "$text" | jq -r '.<key> // "<default>"'`: Some(output), or
/// None when jq fails (text that is not JSON, or cannot be indexed). No input
/// at all prints nothing.
fn jq_alt(text: &str, key: &str, default: &str) -> Option<String> {
    if text.trim_matches([' ', '\t', '\n', '\r']).is_empty() {
        return Some(String::new());
    }
    match json::parse(text).ok()? {
        Value::Null => Some(default.to_string()),
        v @ Value::Obj(_) => Some(alt(&v, key, default)),
        _ => None,
    }
}

/// One `@tsv` cell.
fn tsv(v: Option<&Value>) -> String {
    match v {
        None | Some(Value::Null) => String::new(),
        Some(Value::Str(s)) => s
            .replace('\\', "\\\\")
            .replace('\t', "\\t")
            .replace('\n', "\\n")
            .replace('\r', "\\r"),
        Some(v) => v.compact(),
    }
}

/// `IFS=<sep> read -r v1 .. vn` with an IFS-whitespace separator: runs of it
/// are one, leading and trailing ones dropped, the last name takes the rest.
/// An empty field therefore shifts the ones after it, as it did in bash.
pub(crate) fn read_ifs(line: &str, sep: char, n: usize) -> Vec<String> {
    let mut out = Vec::with_capacity(n);
    let mut rest = line.trim_matches(sep);
    for i in 0..n {
        if i + 1 == n {
            out.push(rest.to_string());
            break;
        }
        match rest.find(sep) {
            Some(j) => {
                out.push(rest[..j].to_string());
                rest = rest[j..].trim_start_matches(sep);
            }
            None => {
                out.push(rest.to_string());
                rest = "";
            }
        }
    }
    out
}

fn jq_type(v: &Value) -> &'static str {
    match v {
        Value::Null => "null",
        Value::Bool(_) => "boolean",
        Value::Num(_) => "number",
        Value::Str(_) => "string",
        Value::Arr(_) => "array",
        Value::Obj(_) => "object",
    }
}

/// jq's "Cannot index <type> with string" error on its stdin, and the status
/// (5) that ended the bash sweep with it.
fn jq_index_died(v: &Value, key: &str) -> BridgeError {
    let q = json::quote(key);
    let shown = if q.len() > 29 {
        let mut end = 25;
        while !q.is_char_boundary(end) {
            end -= 1;
        }
        format!("{}...\"", &q[..end])
    } else {
        q
    };
    sys::err(&format!(
        "jq: error (at <stdin>:0): Cannot index {} with string ({shown})\n",
        jq_type(v)
    ));
    BridgeError::Died(5)
}

fn lock_died(f: &Path, e: std::io::Error) -> BridgeError {
    sys::err(&format!("cel gc: {}.lock: {e}\n", f.display()));
    BridgeError::Died(1)
}

/// `jq -c . <file>` as the bash read a state file: None when it is missing,
/// unreadable or not JSON; Some(None) when it holds no value at all.
fn read_state(f: &Path) -> Option<Option<Value>> {
    let text = std::fs::read_to_string(f).ok()?;
    if text.trim_matches([' ', '\t', '\n', '\r']).is_empty() {
        return Some(None);
    }
    json::parse(&text).ok().map(Some)
}

/// `_gc_retire_prune`'s filter: an entry stays while a reviewer this sweep
/// saw is its reviewer - the same repo and PR, and the same pane and alias
/// (an unidentified entry, pane `-`, while its PR still has one).
fn prune_retire(cur: &[(String, Value)], seen: &[Value]) -> Vec<(String, Value)> {
    let alt_v = |v: Option<&Value>| match v {
        None | Some(Value::Null) | Some(Value::Bool(false)) => Value::str(""),
        Some(x) => x.clone(),
    };
    let tostring = |v: Option<&Value>| v.map_or_else(|| "null".to_string(), Value::interp);
    cur.iter()
        .filter(|(_, e)| {
            let Some(Value::Str(pane)) = e.get("pane").filter(|_| matches!(e, Value::Obj(_)))
            else {
                return false;
            };
            seen.iter().any(|c| {
                c.get("repo").unwrap_or(&Value::Null) == e.get("repo").unwrap_or(&Value::Null)
                    && tostring(c.get("pr")) == tostring(e.get("pr"))
                    && (pane == "-"
                        || (c.get("pane") == Some(&Value::Str(pane.clone()))
                            && alt_v(c.get("agent")) == alt_v(e.get("agent"))))
            })
        })
        .cloned()
        .collect()
}

fn fragment(protected: &[String]) -> String {
    match protected.len() {
        0 => String::new(),
        n => format!(
            ", {n} reviewer{} kept ({})",
            if n == 1 { "" } else { "s" },
            protected.join("; ")
        ),
    }
}

/// The registry write-back (`reviewers_update`'s filter): drop the closed
/// and gone panes, give an attributed row its workspace, add the adopted.
const UPDATE: &str = r#"map(select((.pane as $p | $drop | index($p)) == null))
     | map(. as $row | ([$attrib[] | select(.pane == $row.pane)][0]) as $a
           | if $a != null and (($row.workspace // "") == "") then .workspace = $a.workspace else . end)
     | . as $cur
     | $cur + [$adopt[] | select((.pane as $p | $cur | map(.pane) | index($p)) == null)]"#;

impl Gc {
    /// `_gc_reviewers <dry> <agents-json>`.
    pub(crate) fn reviewers(&mut self) -> R<Swept> {
        let roster = match json::parse(&self.agents)
            .ok()
            .and_then(|v| path(&v, &["result", "agents"]).cloned())
        {
            Some(Value::Arr(a)) => a.len(),
            _ => return Ok(Swept::default()),
        };
        let dry = self.o.dry;
        let mut p = Pass::default();
        let rv_file = self.env_path("CEL_GC_REVIEWER_STOP_STATE", "gc-reviewer-stop.json");
        if rv_file.is_file() {
            p.prev = Some(match read_state(&rv_file) {
                Some(Some(v @ Value::Obj(_))) => v,
                Some(None) => Value::Null,
                _ => Value::Obj(Vec::new()),
            });
        }
        // An unreadable registry refuses `cel agent start reviewer`; this pass is what
        // recovers it. Every live reviewer is then unrecorded, so the ones this
        // sweep keeps are adopted, and the write below rebuilds the index.
        let r = self.b.call(&["reviewers_rows"])?;
        let (rows, recover) = if r.ok() {
            (r.out, false)
        } else {
            ("[]".to_string(), true)
        };
        let agents = self.agents.clone();
        let cands = retire::candidates(&mut self.b, &rows, &agents)?;
        let mut seen = Vec::new();
        for v in cands {
            let field = |k: &str| v.get(k).cloned().unwrap_or(Value::Null);
            seen.push(Value::obj([
                ("repo", field("repo")),
                ("pr", field("pr")),
                ("pane", field("pane")),
                ("agent", field("agent")),
            ]));
            let row = ["repo", "pr", "pane", "agent", "status", "cwd"]
                .map(|k| tsv(v.get(k)))
                .join("\t");
            let mut f = read_ifs(&row, '\t', 6).into_iter();
            let mut next = || f.next().unwrap_or_default();
            let c = Cand {
                repo: next(),
                pr: next(),
                pane: next(),
                agent: next(),
                status: next(),
                cwd: next(),
                backend: alt(&v, "backend", "herdr"),
                repodir: alt(&v, "repodir", ""),
                focus: alt(&v, "focus", ""),
                kind: alt(&v, "kind", "review"),
                v,
            };
            self.reviewer(&mut p, &c)?;
        }
        let swept = Swept {
            closed: p.closed,
            protected: fragment(&p.protected),
        };
        // A dry run establishes nothing to write: it closes no pane, drops no
        // stale row and adopts nothing.
        if dry {
            return Ok(swept);
        }
        // Every reviewer on the registry or the roster was seen above; a retire
        // count for any other has nobody left to retire. An unreadable
        // registry, an empty roster (a momentary one would reset every 24h
        // clock), or rows that produced no candidate at all prove nothing.
        let no_rows = matches!(json::parse(&rows), Ok(Value::Arr(a)) if a.is_empty());
        if !recover && roster > 0 && (!seen.is_empty() || no_rows) {
            self.retire_prune(&seen)?;
        }
        if let Some(d) = rv_file.parent() {
            if std::fs::create_dir_all(d).is_ok() {
                let _ = std::fs::write(&rv_file, Value::Obj(p.next).compact() + "\n");
            }
        }
        // The steward's pressure warning names what this sweep stopped; an
        // empty file says nothing was.
        let idle_last = crate::idle_stop_last();
        if let Some(d) = idle_last.parent() {
            let _ = std::fs::create_dir_all(d);
        }
        let what = if p.what.is_empty() {
            String::new()
        } else {
            p.what + "\n"
        };
        let _ = std::fs::write(&idle_last, what);
        if !recover && p.drop.is_empty() && p.adopt.is_empty() && p.attrib.is_empty() {
            return Ok(swept);
        }
        let (drop, adopt, attrib) = (
            Value::Arr(p.drop).compact(),
            Value::Arr(p.adopt).compact(),
            Value::Arr(p.attrib).compact(),
        );
        let mut argv: Vec<&str> = vec!["reviewers_update"];
        if recover {
            argv.push("--recover");
        }
        argv.extend([
            "--argjson",
            "drop",
            drop.as_str(),
            "--argjson",
            "adopt",
            adopt.as_str(),
            "--argjson",
            "attrib",
            attrib.as_str(),
            UPDATE,
        ]);
        if self.b.cond(&argv)? != 0 {
            sys::warn("could not update the reviewer registry - stale rows remain");
        }
        Ok(swept)
    }

    /// One candidate: closed, dropped, retired or kept (and adopted).
    fn reviewer(&mut self, p: &mut Pass, c: &Cand) -> R<()> {
        let dry = self.o.dry;
        let (repo, pr, pane, status) = (&c.repo, &c.pr, &c.pane, &c.status);
        // An extra reviewer (`--focus`) or QA agent (`--qa`) is closed by the
        // same facts as the plain one; only its verdict and its checkout are
        // its own - and a QA agent's preview, which goes with it.
        let who = if c.kind == "qa" {
            format!("{} QA agent", c.focus)
        } else if !c.focus.is_empty() {
            format!("{} reviewer", c.focus)
        } else {
            "reviewer".to_string()
        };
        if c.backend == "rex" || pane.starts_with("rex/") {
            return self.rex_reviewer(p, c, &who);
        }
        if status == "gone" {
            // A recorded pane no longer on the roster has gone by other means.
            // Dropping the row is bookkeeping, not a closure - but its
            // checkout is now owned by nobody, so it goes too.
            if !dry {
                self.b.run(&["reviewer_checkout_release", repo, pr, pane])?;
                p.drop.push(Value::str(pane.as_str()));
            }
            return Ok(());
        }
        let state = self.reviewer_pr_state(p, repo, pr, &c.cwd, &c.repodir)?;
        if state == "UNKNOWN" {
            if !dry {
                let ws = self
                    .reviewer_ws(p, repo, &c.repodir)?
                    .map(|w| w.0)
                    .unwrap_or_default();
                self.unknown_note(pane, repo, pr, &ws)?;
            }
        } else if !dry {
            self.unknown_clear(pane, repo, pr)?;
        }
        match state {
            "OPEN" => {
                // FINISHED IS A FACT TOO: idle, an approved verdict recorded
                // for the head the forge shows now, and quiet for the window. A
                // reviewer's checkout is kept - `cel agent start reviewer --repo --pr`
                // brings it back; a QA agent's preview is stopped and its
                // checkout removed, since a re-test is a new head anyway.
                if self.reviewer_finished(p, c)? {
                    if dry {
                        sys::ok(&format!(
                            "would close the finished {who} for {repo}#{pr} (verdict recorded, pane {pane})"
                        ));
                    } else if sys::herdr(&["pane", "close", pane]).ok {
                        let r = self.b.call_quiet(&["mem_tree_rss_mb", &c.cwd])?;
                        let mut mbr = if r.ok() { r.out } else { r.out + "0" };
                        if !digits(&mbr) {
                            mbr = "0".into();
                        }
                        if c.kind == "qa" {
                            self.b.run(&["reviewer_checkout_release", repo, pr, pane])?;
                            sys::ok(&format!("closed the {who} for {repo}#{pr} (verdict recorded for the current head, pane {pane}, freed ~{mbr}M; preview stopped, checkout removed)"));
                        } else {
                            sys::ok(&format!("closed the {who} for {repo}#{pr} (verdict recorded for the current head, pane {pane}, freed ~{mbr}M; checkout kept)"));
                        }
                        p.drop.push(Value::str(pane.as_str()));
                        p.closed += 1;
                        if !p.what.is_empty() {
                            p.what.push_str(", ");
                        }
                        p.what.push_str(&format!("{repo}#{pr} {who} ~{mbr}M"));
                        return Ok(());
                    } else {
                        sys::warn(&format!(
                            "could not close pane {pane} for {repo}#{pr} - kept"
                        ));
                    }
                }
                return self.adopt(p, c);
            }
            "UNKNOWN" => {
                self.adopt(p, c)?;
                sys::warn(&format!(
                    "UNKNOWN: cannot read the state of {repo}#{pr} - its reviewer is kept"
                ));
                return Ok(());
            }
            _ => {}
        }
        if !matches!(status.as_str(), "idle" | "done" | "none") {
            self.adopt(p, c)?;
            sys::warn(&format!(
                "reviewer for {repo}#{pr} is {status} on a {state} PR - kept until it is idle"
            ));
            return Ok(());
        }
        if dry {
            sys::ok(&format!(
                "would close the reviewer for {repo}#{pr} (PR {state}, pane {pane})"
            ));
            return Ok(());
        }
        if !sys::herdr(&["pane", "close", pane]).ok {
            self.adopt(p, c)?;
            sys::warn(&format!(
                "could not close pane {pane} for {repo}#{pr} - kept"
            ));
            return Ok(());
        }
        p.drop.push(Value::str(pane.as_str()));
        // The pane is gone; its checkout goes with it, released before the
        // row is dropped, because the row is where the path is written down.
        self.b.run(&["reviewer_checkout_release", repo, pr, pane])?;
        sys::ok(&format!(
            "closed the {who} for {repo}#{pr} (PR {state}, pane {pane})"
        ));
        p.closed += 1;
        Ok(())
    }

    /// A Rex reviewer: retired by its own native proof (rex_reviewer_retire),
    /// never by a pane close; its evidence and checkout stay.
    fn rex_reviewer(&mut self, p: &mut Pass, c: &Cand, who: &str) -> R<()> {
        let dry = self.o.dry;
        let (repo, pr, pane, agent) = (&c.repo, &c.pr, &c.pane, &c.agent);
        let r = self.b.call(&[
            "rex_reviewer_retire",
            repo,
            pr,
            pane,
            agent,
            if dry { "1" } else { "0" },
            &c.repodir,
        ])?;
        let (rc, retirement) = (r.status, r.out);
        let status = match json::parse(&retirement) {
            Ok(v @ Value::Obj(_)) => match v.get("status") {
                Some(Value::Str(s)) => chomp(s.clone()),
                _ => "unknown".to_string(),
            },
            _ => "unknown".to_string(),
        };
        if rc == 0 && dry && status == "retired" {
            sys::ok(&format!(
                "would reconcile completed native retirement for {repo}#{pr} (pane {pane}; no runtime close)"
            ));
            return Ok(());
        }
        if rc == 0 && dry && status == "eligible" {
            sys::ok(&format!(
                "would retire completed native reviewer for {repo}#{pr} (pane {pane}; evidence and checkout kept)"
            ));
        } else if rc == 0 && !dry && status == "retired" {
            p.drop.push(Value::str(pane.as_str()));
            p.closed += 1;
            // A QA agent's preview has nobody driving it and its checkout is
            // not its evidence (that was copied with its verdict): both go
            // the way the Herdr paths take them, the checkout still subject to
            // the retained-native-evidence and occupant vetoes.
            if c.kind == "qa" {
                self.b.run(&["reviewer_checkout_release", repo, pr, pane])?;
                sys::ok(&format!("retired native {who} for {repo}#{pr} (pane {pane}; native evidence kept, preview stopped, checkout released)"));
            } else {
                sys::ok(&format!(
                    "retired native {who} for {repo}#{pr} (pane {pane}; native evidence and checkout kept)"
                ));
            }
            retire::note(
                &mut self.b,
                &retire::retire_file(),
                "",
                repo,
                pr,
                pane,
                agent,
                "retired",
                "",
            )?;
        } else if c.status == "gone" && retire::runtime_gone(&mut self.b, agent, pane, &retirement)?
        {
            // Gone by other means, with no retirement of ours in flight: the
            // row is bookkeeping, and keeping it would refuse every relaunch
            // for the PR. Only the row goes - receipt, checkout and log stay.
            if dry {
                sys::ok(&format!("would drop the stale row for {repo}#{pr} (Rex pane {pane} gone, runtime exited; evidence kept)"));
            } else {
                p.drop.push(Value::str(pane.as_str()));
                sys::ok(&format!("dropped the stale row for {repo}#{pr} (Rex pane {pane} gone, runtime exited; evidence kept)"));
                retire::note(
                    &mut self.b,
                    &retire::retire_file(),
                    "",
                    repo,
                    pr,
                    pane,
                    agent,
                    "gone",
                    "",
                )?;
            }
        } else {
            self.adopt(p, c)?;
            const NO_PROOF: &str = "native retirement proof unavailable";
            let reason = jq_alt(&retirement, "reason", NO_PROOF).unwrap_or_else(|| NO_PROOF.into());
            if status == "protected" {
                // Never silent: a reason that does not clear keeps a reviewer
                // for good, so the log, the summary and cel doctor all name it.
                sys::warn(&format!(
                    "kept the native {who} for {repo}#{pr}: {reason} - gc retires it once that clears"
                ));
                p.protected.push(format!("{repo}#{pr}: {reason}"));
            } else {
                let detail = jq_alt(&retirement, "detail", "").unwrap_or_default();
                let detail = if detail.is_empty() {
                    detail
                } else {
                    format!(" ({detail})")
                };
                sys::warn(&format!(
                    "native reviewer retirement incomplete for {repo}#{pr}: {reason}{detail}"
                ));
            }
            if !dry {
                let mut ws = alt(&c.v, "workspace", "");
                if ws.is_empty() {
                    // `retire_ws="$(_gc_reviewer_ws ... | cut -f1)"`: a repo no
                    // workspace resolves ended the bash sweep there (errexit,
                    // pipefail), status 1.
                    match self.reviewer_ws(p, repo, &c.repodir)? {
                        Some((w, _)) => ws = w,
                        None => return Err(BridgeError::Died(1)),
                    }
                }
                let note = if status == "protected" {
                    "protected"
                } else {
                    "unknown"
                };
                retire::note(
                    &mut self.b,
                    &retire::retire_file(),
                    &ws,
                    repo,
                    pr,
                    pane,
                    agent,
                    note,
                    &reason,
                )?;
            }
        }
        Ok(())
    }

    /// A reviewer that is staying and has no row gets one, with the facts the
    /// roster gave and the workspace its live process proves, if any. A
    /// recorded one is left exactly as it is - its started-at is when it
    /// started - except that a row with no workspace gets the one its process
    /// proved.
    fn adopt(&mut self, p: &mut Pass, c: &Cand) -> R<()> {
        if self.o.dry {
            return Ok(());
        }
        let v = &c.v;
        if v.get("recorded").is_some_and(Value::truthy) {
            if v.get("attributed") == Some(&Value::Bool(true)) {
                let f = |k: &str| v.get(k).cloned().unwrap_or(Value::Null);
                p.attrib.push(Value::obj([
                    ("pane", f("pane")),
                    ("workspace", f("workspace")),
                ]));
            }
            return Ok(());
        }
        let ws = alt(v, "workspace", "");
        let kind = if c.kind.is_empty() {
            "review"
        } else {
            c.kind.as_str()
        };
        let r = self
            .b
            .call(&["reviewer_checkout_path", &c.repo, &c.pr, &c.focus, kind])?;
        if !r.ok() {
            return Err(BridgeError::Died(r.status));
        }
        let base = r.out;
        let cwd = alt(v, "cwd", "");
        let cwd = pane_cwd(&cwd);
        let checkout = if cwd == base {
            base.clone()
        } else if let Some(rest) = cwd.strip_prefix(&format!("{base}.round.")) {
            format!("{base}.round.{}", rest.split('/').next().unwrap_or(""))
        } else {
            String::new()
        };
        let backend = if c.backend.is_empty() {
            "herdr"
        } else {
            c.backend.as_str()
        };
        let mut row = vec![
            ("repo", Value::str(c.repo.as_str())),
            ("pr", Value::str(c.pr.as_str())),
            ("pane", Value::str(c.pane.as_str())),
            ("agent", Value::str(c.agent.as_str())),
            ("backend", Value::str(backend)),
            ("started_at", Value::Num(sys::now().to_string())),
        ];
        if !c.focus.is_empty() {
            row.push(("focus", Value::str(c.focus.as_str())));
        }
        if kind != "review" {
            row.push(("kind", Value::str(kind)));
        }
        if !ws.is_empty() {
            row.push(("workspace", Value::str(ws)));
        }
        if !checkout.is_empty() {
            row.push(("checkout", Value::str(checkout)));
        }
        if !c.repodir.is_empty() {
            row.push(("repodir", Value::str(c.repodir.as_str())));
        }
        p.adopt.push(Value::obj(row));
        Ok(())
    }

    /// `registry_path <name>`, asked once a sweep (the registry is locked).
    fn registry_path(&mut self, p: &mut Pass, ws: &str) -> R<Option<String>> {
        if let Some(r) = p.paths.get(ws) {
            return Ok(r.clone());
        }
        let r = self.b.call_quiet(&["registry_path", ws])?;
        let r = r.ok().then_some(r.out);
        p.paths.insert(ws.to_string(), r.clone());
        Ok(r)
    }

    /// Which workspace a reviewer's repo belongs to, and the clone to read it
    /// from: the row's recorded clone first, else the first registered
    /// workspace with that repo.
    fn reviewer_ws(
        &mut self,
        p: &mut Pass,
        repo: &str,
        repodir: &str,
    ) -> R<Option<(String, String)>> {
        let mut wsdir = String::new();
        let mut rd = repodir.to_string();
        if !rd.is_empty() && Path::new(&rd).is_dir() {
            let r = self.b.call(&["ws_of_checkout", &rd])?;
            if r.ok() {
                wsdir = r.out;
            }
        }
        if wsdir.is_empty() {
            rd.clear();
            let names = self.names.clone();
            for ws in names.split('\n').filter(|l| !l.is_empty()) {
                let Some(dir) = self.registry_path(p, ws)? else {
                    continue;
                };
                let clone = format!("{dir}/repos/{repo}");
                if !dir.is_empty() && Path::new(&clone).is_dir() {
                    wsdir = dir;
                    rd = clone;
                    break;
                }
            }
        }
        Ok((!wsdir.is_empty()).then_some((wsdir, rd)))
    }

    /// THE REPO IS ASKED OF THE FORGE ITS WORKSPACE DECLARES, by owner/name,
    /// or not at all: the workspace is the reviewer's checkout's, else the
    /// row's recorded clone's. A repo no workspace resolves is never guessed
    /// at by name - GitHub's same-named mirror of a repo that moved to
    /// Forgejo numbers other PRs the same. Unresolved is None, which every
    /// caller reads as UNKNOWN: kept.
    fn reviewer_pr_json(
        &mut self,
        p: &mut Pass,
        repo: &str,
        pr: &str,
        cwd: &str,
        repodir: &str,
        fields: &str,
    ) -> R<Option<String>> {
        let cwd = pane_cwd(cwd);
        let mut wsdir = String::new();
        let mut rd = String::new();
        if !cwd.is_empty() && Path::new(cwd).is_dir() {
            let r = self.b.call(&["ws_of_checkout", cwd])?;
            if r.ok() {
                wsdir = r.out;
            }
        }
        if wsdir.is_empty() {
            if let Some((w, d)) = self.reviewer_ws(p, repo, repodir)? {
                (wsdir, rd) = (w, d);
            }
        }
        if wsdir.is_empty() {
            return Ok(None);
        }
        let clone = if !rd.is_empty() {
            rd
        } else if !repodir.is_empty() {
            repodir.to_string()
        } else {
            format!("{wsdir}/repos/{repo}")
        };
        self.forge_pr_json(&wsdir, repo, &clone, pr, fields, false)
    }

    /// THE STATE OF ONE PULL REQUEST, asked of its forge directly: MERGED,
    /// CLOSED, OPEN, or UNKNOWN for anything else - and unknown is never
    /// closed.
    fn reviewer_pr_state(
        &mut self,
        p: &mut Pass,
        repo: &str,
        pr: &str,
        cwd: &str,
        repodir: &str,
    ) -> R<&'static str> {
        let Some(out) = self.reviewer_pr_json(p, repo, pr, cwd, repodir, "state")? else {
            return Ok("UNKNOWN");
        };
        Ok(match json::parse(&out) {
            Ok(v @ Value::Obj(_)) => match v.get("state") {
                Some(Value::Str(s)) => match s.trim_end_matches('\n') {
                    "MERGED" => "MERGED",
                    "CLOSED" => "CLOSED",
                    "OPEN" => "OPEN",
                    _ => "UNKNOWN",
                },
                _ => "UNKNOWN",
            },
            _ => "UNKNOWN",
        })
    }

    /// THE FINISHED REVIEWER: idle, its approved verdict recorded for the
    /// PR's CURRENT head, and quiet for gc.reviewer_stop_minutes. The clock
    /// is keyed by pane AND head, so a push restarts it.
    fn reviewer_finished(&mut self, p: &mut Pass, c: &Cand) -> R<bool> {
        if !matches!(c.status.as_str(), "idle" | "done") {
            return Ok(false);
        }
        let Some(out) =
            self.reviewer_pr_json(p, &c.repo, &c.pr, &c.cwd, &c.repodir, "headRefOid")?
        else {
            return Ok(false);
        };
        let head = match json::parse(&out) {
            Ok(v @ Value::Obj(_)) => alt(&v, "headRefOid", ""),
            _ => String::new(),
        };
        if head.is_empty() || !self.verdict_recorded(p, &c.repo, &c.pr, &head, &c.focus, &c.kind)? {
            return Ok(false);
        }
        let now = std::env::var("CEL_GC_NOW")
            .ok()
            .filter(|n| !n.is_empty())
            .and_then(|n| n.parse::<i64>().ok())
            .unwrap_or_else(sys::now);
        let key = format!("{}@{head}", c.pane);
        let since = match &p.prev {
            Some(v @ Value::Obj(_)) => alt(v, &key, ""),
            _ => String::new(),
        };
        let since = match since.parse::<i64>() {
            Ok(s) if digits(&since) && s <= now => s,
            _ => now,
        };
        let mins = self.stop_minutes(p)?;
        if now - since < mins.saturating_mul(60) {
            match p.next.iter_mut().find(|(k, _)| *k == key) {
                Some(slot) => slot.1 = Value::Num(since.to_string()),
                None => p.next.push((key, Value::Num(since.to_string()))),
            }
            return Ok(false);
        }
        Ok(true)
    }

    /// gc.reviewer_stop_minutes (CEL_GC_REVIEWER_STOP_MIN first), default
    /// 30; under memory pressure at most CEL_GC_REVIEWER_STOP_PRESSURE_MIN
    /// (default 5). Asked once a sweep.
    fn stop_minutes(&mut self, p: &mut Pass) -> R<i64> {
        if let Some(m) = p.stop_min {
            return Ok(m);
        }
        let mut n = std::env::var("CEL_GC_REVIEWER_STOP_MIN").unwrap_or_default();
        if !digits(&n) {
            n = self
                .b
                .call_quiet(&["cel_config_get", "gc", "reviewer_stop_minutes"])?
                .out;
        }
        let mut m = if digits(&n) {
            n.parse().unwrap_or(i64::MAX)
        } else {
            30
        };
        if self.b.cond(&["boxguard_pressure"])? == 0 {
            let pm = std::env::var("CEL_GC_REVIEWER_STOP_PRESSURE_MIN")
                .ok()
                .filter(|v| !v.is_empty())
                .unwrap_or_else(|| "5".into());
            if let Ok(pm) = pm.parse::<i64>() {
                m = m.min(pm);
            }
        }
        p.stop_min = Some(m);
        Ok(m)
    }

    /// An APPROVED verdict for exactly this head, in any workspace, as `cel
    /// solo review` records it - an extra agent's in its own slot. A CHANGES
    /// verdict is a reviewer waiting on a re-push, and a QA agent's BLOCKED
    /// one is waiting for what stopped it.
    fn verdict_recorded(
        &mut self,
        p: &mut Pass,
        repo: &str,
        pr: &str,
        head: &str,
        focus: &str,
        kind: &str,
    ) -> R<bool> {
        let slot = if focus.is_empty() {
            String::new()
        } else {
            let kind = if kind.is_empty() { "review" } else { kind };
            self.b.call(&["review_slot", focus, kind])?.out
        };
        let names = self.names.clone();
        for ws in names.split('\n').filter(|l| !l.is_empty()) {
            let Some(wsdir) = self.registry_path(p, ws)? else {
                continue;
            };
            let got = self
                .b
                .call(&["solo_review_get", &wsdir, repo, pr, &slot])?
                .out;
            if let Ok(v @ Value::Obj(_)) = json::parse(&got) {
                if v.get("verdict") == Some(&Value::str("approved"))
                    && v.get("head") == Some(&Value::str(head))
                {
                    return Ok(true);
                }
            }
        }
        Ok(false)
    }

    /// KEPT AS UNKNOWN FOR A DAY IS A BLOCKER. The fail-safe keeps a reviewer
    /// whose PR cannot be read; warning every tick is noise. Past 24h the pane
    /// is reported to root once, keyed by a condition fp so a repeat
    /// supersedes rather than stacks, and marked reported. Keyed by pane AND
    /// reviewer: herdr reuses pane ids, and a reused pane's clock starts
    /// fresh.
    fn unknown_note(&mut self, pane: &str, repo: &str, pr: &str, wsdir: &str) -> R<()> {
        let f = self.env_path("CEL_GC_UNKNOWN_STATE", "gc-reviewer-unknown.json");
        let key = format!("{pane} {repo}#{pr}");
        let done = state::locked(&f, || -> R<()> {
            let now = sys::now();
            let cur = match read_state(&f) {
                Some(Some(v)) => v,
                _ => Value::Obj(Vec::new()),
            };
            let entry = match &cur {
                Value::Obj(_) => cur.get(&key).cloned().unwrap_or(Value::Null),
                Value::Null => Value::Null,
                v => return Err(jq_index_died(v, &key)),
            };
            let (since, mut reported) = match &entry {
                Value::Null => (String::new(), "false".to_string()),
                Value::Obj(_) => (alt(&entry, "since", ""), alt(&entry, "reported", "false")),
                v => return Err(jq_index_died(v, "since")),
            };
            let since = if digits(&since) {
                since
            } else {
                now.to_string()
            };
            let elapsed = since.parse::<i64>().map_or(i64::MIN, |s| now - s);
            if reported != "true" && elapsed >= 86400 {
                let ws = if wsdir.is_empty() {
                    String::new()
                } else {
                    self.b.call_quiet(&["ws_name", wsdir])?.out
                };
                let msg = format!("reviewer pane {pane} for {repo}#{pr} has been kept as UNKNOWN for over 24h - its PR state cannot be read; close it by hand or fix the lookup");
                let fp = format!("gc-reviewer-unknown-{pane}-{repo}-{pr}");
                let mut argv: Vec<&str> = vec!["cmd_inbox", "send", "root", &msg, "--from", "gc"];
                if !ws.is_empty() {
                    argv.extend(["--workspace", ws.as_str()]);
                }
                argv.extend(["--kind", "blocked", "--fp", fp.as_str()]);
                // a send that failed was not a report; the next tick retries
                if self.b.call_quiet(&argv)?.ok() {
                    reported = "true".into();
                }
            }
            // `--argjson r` of what jq printed: text that is no JSON failed jq
            // and the empty write ended the sweep.
            let Ok(reported) = json::parse(&reported) else {
                return Err(BridgeError::Died(1));
            };
            let mut next = match cur {
                Value::Null => Value::Obj(Vec::new()),
                v => v,
            };
            next.set(
                &key,
                Value::obj([("since", Value::Num(since)), ("reported", reported)]),
            );
            if !state::write(&f, &(next.pretty() + "\n")) {
                return Err(BridgeError::Died(1));
            }
            Ok(())
        });
        match done {
            Ok(Some(r)) => r,
            Ok(None) => Ok(()),
            Err(e) => Err(lock_died(&f, e)),
        }
    }

    /// The unknown clock of a reviewer whose PR reads again goes.
    fn unknown_clear(&mut self, pane: &str, repo: &str, pr: &str) -> R<()> {
        let f = self.env_path("CEL_GC_UNKNOWN_STATE", "gc-reviewer-unknown.json");
        if !f.is_file() {
            return Ok(());
        }
        let key = format!("{pane} {repo}#{pr}");
        let done = state::locked(&f, || -> R<()> {
            if !f.is_file() {
                return Ok(());
            }
            // `jq 'del(.[$p])' | _gc_state_write`: anything jq cannot answer
            // is an empty write, which ended the bash sweep (status 1).
            let next = match read_state(&f) {
                Some(Some(Value::Obj(mut o))) => {
                    o.retain(|(k, _)| *k != key);
                    Value::Obj(o)
                }
                Some(Some(Value::Null)) => Value::Null,
                _ => return Err(BridgeError::Died(1)),
            };
            if !state::write(&f, &(next.pretty() + "\n")) {
                return Err(BridgeError::Died(1));
            }
            Ok(())
        });
        match done {
            Ok(Some(r)) => r,
            Ok(None) => Ok(()),
            Err(e) => Err(lock_died(&f, e)),
        }
    }

    /// A reviewer that went some other way - its row dropped, its pane closed
    /// by hand - is never retired by gc, so its retire count (`retire::note`)
    /// would stay forever: each sweep keeps only the
    /// entries of the reviewers it saw.
    fn retire_prune(&mut self, seen: &[Value]) -> R<()> {
        let f = self.env_path("CEL_GC_RETIRE_STATE", "gc-reviewer-retire.json");
        if !f.is_file() {
            return Ok(());
        }
        let done = state::locked(&f, || -> R<()> {
            let cur = match read_state(&f) {
                Some(Some(Value::Obj(o))) => o,
                Some(Some(_)) => Vec::new(),
                _ => return Ok(()),
            };
            let next = prune_retire(&cur, seen);
            if next.len() != cur.len() && !state::write(&f, &(Value::Obj(next).compact() + "\n")) {
                return Err(BridgeError::Died(1));
            }
            Ok(())
        });
        match done {
            Ok(Some(r)) => r,
            Ok(None) => Ok(()),
            Err(e) => Err(lock_died(&f, e)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn read_ifs_collapses_empty_fields_as_bash_read_does() {
        assert_eq!(read_ifs("a\tb\tc", '\t', 3), ["a", "b", "c"]);
        // an empty agent shifts status and cwd left, as `IFS=$'\t' read` did
        assert_eq!(
            read_ifs("w\t71\tp\t\tidle\t/c", '\t', 6),
            ["w", "71", "p", "idle", "/c", ""]
        );
        assert_eq!(read_ifs("\ta\t\tb\tc\td\t", '\t', 3), ["a", "b", "c\td"]);
        assert_eq!(read_ifs("", '\t', 2), ["", ""]);
    }

    #[test]
    fn tsv_escapes_as_jq() {
        assert_eq!(tsv(Some(&Value::str("a\tb\\c\nd"))), "a\\tb\\\\c\\nd");
        assert_eq!(tsv(None), "");
        assert_eq!(tsv(Some(&Value::Num("7".into()))), "7");
    }

    #[test]
    fn jq_alt_reads_like_jq_r() {
        assert_eq!(jq_alt("", "reason", "x").as_deref(), Some(""));
        assert_eq!(jq_alt("null", "reason", "x").as_deref(), Some("x"));
        assert_eq!(
            jq_alt(r#"{"reason":"r\n"}"#, "reason", "x").as_deref(),
            Some("r")
        );
        assert_eq!(
            jq_alt(r#"{"reason":false}"#, "reason", "x").as_deref(),
            Some("x")
        );
        assert_eq!(
            jq_alt(r#"{"reason":3}"#, "reason", "x").as_deref(),
            Some("3")
        );
        assert_eq!(jq_alt("[1]", "reason", "x"), None);
        assert_eq!(jq_alt("not json", "reason", "x"), None);
    }

    #[test]
    fn fragment_counts_and_joins() {
        assert_eq!(fragment(&[]), "");
        assert_eq!(fragment(&["w#1: a".into()]), ", 1 reviewer kept (w#1: a)");
        assert_eq!(
            fragment(&["w#1: a".into(), "w#2: b".into()]),
            ", 2 reviewers kept (w#1: a; w#2: b)"
        );
    }

    #[test]
    fn prune_keeps_only_seen_reviewers() {
        let cur = json::parse(
            r#"{"p a w#1":{"pane":"p","agent":"a","repo":"w","pr":"1"},
                "p b w#1":{"pane":"p","agent":"b","repo":"w","pr":1},
                "- - w#1":{"pane":"-","agent":"","repo":"w","pr":"1"},
                "- - w#2":{"pane":"-","repo":"w","pr":"2"},
                "odd":5,
                "nopane":{"repo":"w","pr":"1"}}"#,
        )
        .unwrap();
        let Value::Obj(cur) = cur else { panic!() };
        let seen = [json::parse(r#"{"repo":"w","pr":"1","pane":"p","agent":"a"}"#).unwrap()];
        let keys: Vec<_> = prune_retire(&cur, &seen)
            .into_iter()
            .map(|(k, _)| k)
            .collect();
        assert_eq!(keys, ["p a w#1", "- - w#1"]);
    }

    #[test]
    fn pane_cwd_strips_deleted() {
        assert_eq!(pane_cwd("/a (deleted)"), "/a");
        assert_eq!(pane_cwd("/a"), "/a");
    }
}
