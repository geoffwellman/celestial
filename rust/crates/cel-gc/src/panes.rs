//! THE EMPTY PANES (port of `_gc_idle_panes`). An agent that quits leaves
//! its shell behind, and herdr's own panes - services, a dashboard, notes -
//! are shells too, so "no agent" alone is never enough. A pane is empty only
//! when herdr reports no agent, its foreground is a bare interactive shell
//! with no child, it sits in a checkout under ~/.herdr/worktrees (or a
//! directory that no longer exists), that checkout holds nothing uncommitted
//! or unpushed beyond .pi/ and .agent/ scratch, and no layout declared it.
//! Closing a pane never removes its worktree; that stays the worktree pass's
//! own decision.

use crate::sys::{git, herdr, ok, out, warn};
use crate::{path, Gc};
use cel_format::json::{self, Value};
use cel_proc::procfs::{digits, stat_tail, Proc};
use std::process::{Command, Stdio};

impl Gc {
    /// `_gc_idle_panes <dry> <pane list>`: closes the empty panes of a pane
    /// list known to hold `.result.panes` as an array.
    pub(crate) fn idle_panes(&mut self, panes: &str) {
        let dry = self.o.dry;
        let mut why = Assoc::default();
        let (mut closed, mut kept) = (0u64, 0u64);
        let wt_root = format!("{}/.herdr/worktrees/", self.home);
        let v = json::parse(panes).unwrap_or(Value::Null);
        let rows: &[Value] = match path(&v, &["result", "panes"]) {
            Some(Value::Arr(a)) => a,
            _ => &[],
        };
        for x in rows {
            let Some(row) = agentless(x) else { break };
            let Some((pane, mut cwd, label)) = row else {
                continue;
            };
            if pane.is_empty() {
                continue;
            }
            let mut keep = |r: &str, cwd: &str| {
                why.add(r);
                kept += 1;
                if dry {
                    out(&format!("  kept pane {pane} ({cwd}): {r}\n"));
                }
            };
            if pane.starts_with("rex/") {
                keep("unknown", &cwd);
                continue;
            }
            if let Some(c) = cwd.strip_suffix(" (deleted)") {
                cwd = c.to_string();
            }
            // A layout names the panes it owns (services, dash, pr-watch,
            // notes); herdr carries that name as the label. A named pane was
            // meant to stay.
            if !label.is_empty() {
                keep("declared", &cwd);
                continue;
            }
            let inwt = cwd.starts_with(&wt_root);
            let info = herdr(&["pane", "process-info", "--pane", &pane]);
            let fg = if info.ok { foreground(&info.out) } else { None };
            let Some(mut name) = fg else {
                keep("unknown", &cwd);
                continue;
            };
            // The foreground group misses a background or stopped job
            // ('sleep 100 &', a suspended editor): the shell is in front,
            // but it is not idle.
            if name.is_empty() {
                let Some(c) = shell_children(&self.proc, &shell_pid(&info.out)) else {
                    keep("unknown", &cwd);
                    continue;
                };
                name = c;
            }
            if !name.is_empty() {
                if inwt {
                    keep(&format!("running {name}"), &cwd);
                } else {
                    keep("service", &cwd);
                }
                continue;
            }
            if !inwt {
                keep("owner shell", &cwd);
                continue;
            }
            if std::path::Path::new(&cwd).is_dir() && !worktree_clean(&cwd) {
                keep("dirty", &cwd);
                continue;
            }
            if dry {
                out(&format!("  would close empty pane {pane} ({cwd})\n"));
                closed += 1;
                continue;
            }
            let done = Command::new("herdr")
                .args(["pane", "close", &pane])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success());
            if done {
                ok(&format!("closed empty pane {pane} ({cwd})"));
                closed += 1;
            } else {
                warn(&format!("could not close pane {pane} - kept"));
                keep("refused", &cwd);
            }
        }
        let parts = why.render();
        out(&format!(
            "gc: {} {closed} empty panes, kept {kept}{}\n",
            if dry { "would close" } else { "closed" },
            if parts.is_empty() {
                String::new()
            } else {
                format!(": {parts}")
            }
        ));
    }
}

/// One element of `.result.panes[]? | select((.agent // "") == "")`, read as
/// `[.pane_id, (.cwd // ""), (.label // "")] | join("\u001f")` into
/// `pane cwd label`: None where jq stops with an error (a pane that is not
/// an object or null); Some(None) for a pane with an agent or one whose
/// fields do not join.
#[allow(clippy::type_complexity)]
fn agentless(x: &Value) -> Option<Option<(String, String, String)>> {
    let agent = match x {
        Value::Null => return Some(Some(Default::default())),
        Value::Obj(_) => x.get("agent").unwrap_or(&Value::Null),
        _ => return None,
    };
    match agent {
        Value::Null | Value::Bool(false) => {}
        Value::Str(s) if s.is_empty() => {}
        _ => return Some(None),
    }
    let alt = |k: &str| match x.get(k) {
        None | Some(Value::Null | Value::Bool(false)) => Some(String::new()),
        Some(v) => joined(v),
    };
    let (Some(p), Some(c), Some(l)) = (
        joined(x.get("pane_id").unwrap_or(&Value::Null)),
        alt("cwd"),
        alt("label"),
    ) else {
        return Some(None);
    };
    // `read` takes the first line, split at the separator
    let line = format!("{p}\x1f{c}\x1f{l}");
    let line = line.split('\n').next().unwrap_or("");
    let mut f = line.splitn(3, '\x1f').map(str::to_string);
    Some(Some((
        f.next().unwrap_or_default(),
        f.next().unwrap_or_default(),
        f.next().unwrap_or_default(),
    )))
}

/// One element as jq's `join` renders it; None where join errors.
fn joined(v: &Value) -> Option<String> {
    match v {
        Value::Null => Some(String::new()),
        Value::Arr(_) | Value::Obj(_) => None,
        v => Some(v.interp()),
    }
}

/// jq's `.key` on a value: null on null or a missing key, an error (None)
/// on anything but an object.
fn idx<'a>(v: &'a Value, key: &str) -> Option<&'a Value> {
    match v {
        Value::Null => Some(&Value::Null),
        Value::Obj(_) => Some(v.get(key).unwrap_or(&Value::Null)),
        _ => None,
    }
}

/// jq's `==` for the values a process list holds: numbers by value.
fn jq_eq(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Num(x), Value::Num(y)) => x.parse::<f64>().ok() == y.parse::<f64>().ok(),
        _ => a == b,
    }
}

/// herdr's foreground as the bash read it: "" for a bare interactive shell
/// alone in front, else the first foreground process's name ("unknown"
/// when it has none); None where the jq filter failed.
fn foreground(info: &str) -> Option<String> {
    let v = json::parse(info).ok()?;
    let pi = idx(idx(&v, "result")?, "process_info")?;
    let fp = idx(pi, "foreground_processes")?;
    let len: Option<f64> = match fp {
        Value::Null => Some(0.0),
        Value::Bool(_) => return None,
        Value::Num(n) => n.parse::<f64>().ok().map(f64::abs),
        Value::Str(s) => Some(s.chars().count() as f64),
        Value::Arr(a) => Some(a.len() as f64),
        Value::Obj(o) => Some(o.len() as f64),
    };
    if len == Some(1.0) {
        let f0 = match fp {
            Value::Arr(a) => a.first().unwrap_or(&Value::Null),
            Value::Null => &Value::Null,
            _ => return None,
        };
        if jq_eq(idx(f0, "pid")?, idx(pi, "shell_pid")?)
            && matches!(idx(f0, "name")?, Value::Str(s) if matches!(s.as_str(), "zsh" | "bash" | "sh" | "fish"))
        {
            return Some(String::new());
        }
    }
    let items: Vec<&Value> = match fp {
        Value::Arr(a) => a.iter().collect(),
        Value::Obj(o) => o.iter().map(|(_, x)| x).collect(),
        _ => Vec::new(),
    };
    let mut first = None;
    for x in items {
        let n = idx(x, "name")?;
        first.get_or_insert(n);
    }
    let name = match first {
        Some(n) if n.truthy() => match n {
            Value::Str(s) => s.clone(),
            Value::Num(s) => s.clone(),
            n => n.pretty(),
        },
        _ => "unknown".into(),
    };
    Some(name.trim_end_matches('\n').to_string())
}

/// `jq -r '.result.process_info.shell_pid'`.
fn shell_pid(info: &str) -> String {
    let Ok(v) = json::parse(info) else {
        return String::new();
    };
    match path(&v, &["result", "process_info", "shell_pid"]) {
        Some(Value::Str(s)) => s.clone(),
        Some(Value::Num(n)) => n.clone(),
        Some(v @ (Value::Arr(_) | Value::Obj(_))) => v.pretty(),
        Some(v) => v.compact(),
        None => "null".into(),
    }
}

/// `_gc_shell_children`: the first child's command name (`ps -o comm=
/// --ppid`, in pid order), "" for none; None when the shell is not a
/// running pid.
fn shell_children(proc: &Proc, pid: &str) -> Option<String> {
    if !digits(pid) || !proc.root().join(pid).is_dir() {
        return None;
    }
    let want: u64 = pid.parse().ok()?;
    let Ok(rd) = std::fs::read_dir(proc.root()) else {
        return Some(String::new());
    };
    let mut kids: Vec<(u64, String)> = rd
        .filter_map(|e| {
            let n: u64 = e.ok()?.file_name().to_str()?.parse().ok()?;
            let stat =
                std::fs::read_to_string(proc.root().join(n.to_string()).join("stat")).ok()?;
            let ppid: u64 = stat_tail(&stat)?.get(1)?.parse().ok()?;
            let comm = &stat[stat.find('(')? + 1..stat.rfind(')')?];
            (ppid == want).then(|| (n, comm.to_string()))
        })
        .collect();
    kids.sort_unstable();
    Some(kids.into_iter().next().map(|(_, c)| c).unwrap_or_default())
}

/// `_gc_worktree_clean`: nothing but .pi/ and .agent/ scratch is unsaved.
fn worktree_clean(d: &str) -> bool {
    let st = git(d, &["status", "--porcelain", "--untracked-files=all"]);
    if !st.ok || st.out.split('\n').any(|l| !l.is_empty() && !scratch(l)) {
        return false;
    }
    let up = git(d, &["rev-list", "HEAD", "--not", "--remotes"]);
    up.ok && up.out.is_empty()
}

/// A status line `grep -E '^.. "?\.(pi|agent)/'` matches.
fn scratch(l: &str) -> bool {
    let mut c = l.chars();
    if c.next().is_none() || c.next().is_none() || c.next() != Some(' ') {
        return false;
    }
    let rest = c.as_str();
    let rest = rest.strip_prefix('"').unwrap_or(rest);
    rest.starts_with(".pi/") || rest.starts_with(".agent/")
}

/// A bash associative array of counts (`local -A why`), listed as
/// `"${!why[@]}"` lists it: bash's own hash order - FNV1 over the key's
/// (signed) bytes into 1024 buckets, buckets ascending, the newest key first
/// within a bucket.
#[derive(Default)]
struct Assoc(Vec<(String, u64)>);

impl Assoc {
    fn add(&mut self, k: &str) {
        match self.0.iter_mut().find(|(x, _)| x == k) {
            Some(e) => e.1 += 1,
            None => self.0.push((k.to_string(), 1)),
        }
    }

    /// "<n> <key>, ..." in bash's order.
    fn render(&self) -> String {
        let mut order: Vec<(u32, usize)> = self
            .0
            .iter()
            .enumerate()
            .map(|(i, (k, _))| (bash_hash(k) & 1023, i))
            .collect();
        // within a bucket the newest (latest inserted) comes first
        order.sort_by(|a, b| a.0.cmp(&b.0).then(b.1.cmp(&a.1)));
        order
            .iter()
            .map(|&(_, i)| format!("{} {}", self.0[i].1, self.0[i].0))
            .collect::<Vec<_>>()
            .join(", ")
    }
}

/// bash's `hash_string`: FNV1, 32 bits, over `char` (signed) bytes.
fn bash_hash(s: &str) -> u32 {
    s.bytes().fold(2166136261u32, |h, b| {
        h.wrapping_mul(16777619) ^ (b as i8 as i32 as u32)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reasons_list_in_bash_hash_order() {
        let mut a = Assoc::default();
        for k in [
            "unknown",
            "declared",
            "running sleep",
            "service",
            "owner shell",
            "dirty",
            "refused",
            "dirty",
        ] {
            a.add(k);
        }
        // as bash 5.3 lists "${!why[@]}" for these keys
        assert_eq!(
            a.render(),
            "1 refused, 1 owner shell, 1 unknown, 1 service, 1 declared, 1 running sleep, 2 dirty"
        );
        let mut b = Assoc::default();
        for k in [
            "running gadget-server",
            "running zsh",
            "running a",
            "running b",
            "running é",
        ] {
            b.add(k);
        }
        assert_eq!(
            b.render(),
            "1 running gadget-server, 1 running zsh, 1 running é, 1 running b, 1 running a"
        );
    }

    #[test]
    fn foreground_is_empty_only_for_a_bare_shell_alone_in_front() {
        let fg = |p: &str| foreground(&format!("{{\"result\":{{\"process_info\":{p}}}}}"));
        assert_eq!(
            fg(r#"{"shell_pid":10,"foreground_processes":[{"pid":10,"name":"zsh"}]}"#).as_deref(),
            Some("")
        );
        assert_eq!(
            fg(r#"{"shell_pid":10,"foreground_processes":[{"pid":10.0,"name":"fish"}]}"#)
                .as_deref(),
            Some("")
        );
        assert_eq!(
            fg(r#"{"shell_pid":10,"foreground_processes":[{"pid":20,"name":"vim"}]}"#).as_deref(),
            Some("vim")
        );
        assert_eq!(
            fg(r#"{"shell_pid":10,"foreground_processes":[{"pid":10,"name":"zsh"},{"pid":20,"name":"git"}]}"#).as_deref(),
            Some("zsh")
        );
        assert_eq!(
            fg(r#"{"shell_pid":10,"foreground_processes":[]}"#).as_deref(),
            Some("unknown")
        );
        assert_eq!(
            fg(r#"{"shell_pid":10,"foreground_processes":[{"pid":20}]}"#).as_deref(),
            Some("unknown")
        );
        assert_eq!(fg(r#"{"foreground_processes":[3]}"#), None);
        assert_eq!(fg(r#"{"foreground_processes":true}"#), None);
        assert_eq!(foreground("not json"), None);
        assert_eq!(foreground(r#"{"result":"x"}"#), None);
    }

    #[test]
    fn agentless_rows_as_the_bash_read_them() {
        let p = |s: &str| agentless(&json::parse(s).unwrap());
        assert_eq!(
            p(r#"{"pane_id":"w1:p1","cwd":"/a","label":"notes"}"#),
            Some(Some(("w1:p1".into(), "/a".into(), "notes".into())))
        );
        assert_eq!(
            p(r#"{"pane_id":"w1:p1","agent":"","cwd":false}"#),
            Some(Some(("w1:p1".into(), "".into(), "".into())))
        );
        assert_eq!(p(r#"{"pane_id":"w1:p1","agent":"pi"}"#), Some(None));
        assert_eq!(p(r#"{"pane_id":{"x":1}}"#), Some(None));
        assert_eq!(p("3"), None);
    }

    #[test]
    fn scratch_is_only_pi_and_agent() {
        assert!(scratch("?? .pi/x"));
        assert!(scratch(" M \".agent/a b\""));
        assert!(!scratch("?? .pix"));
        assert!(!scratch("?? src/.pi/x"));
        assert!(!scratch("??"));
    }

    #[test]
    fn shell_children_name_the_first_child_by_pid() {
        let r = std::env::temp_dir().join(format!("cel-gc-panes-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&r);
        for (pid, ppid, comm) in [
            (10, 1, "zsh"),
            (30, 10, "vim"),
            (20, 10, "sleep x"),
            (40, 20, "git"),
        ] {
            std::fs::create_dir_all(r.join(pid.to_string())).unwrap();
            std::fs::write(
                r.join(format!("{pid}/stat")),
                format!("{pid} ({comm}) S {ppid} 0\n"),
            )
            .unwrap();
        }
        let p = Proc::new(&r);
        assert_eq!(shell_children(&p, "10").as_deref(), Some("sleep x"));
        assert_eq!(shell_children(&p, "40").as_deref(), Some(""));
        assert_eq!(shell_children(&p, "99"), None);
        assert_eq!(shell_children(&p, "null"), None);
        std::fs::remove_dir_all(r).unwrap();
    }
}
