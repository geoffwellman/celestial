//! The Rex half of the runtime evidence, read natively on every pass, nothing
//! kept (lib/run.sh `_run_pane_pid`'s Rex branch, lib/run-evidence.sh
//! `_run_evidence_rex_owned`, lib/rex.sh `_rex_receipt_lines` and
//! `_rex_live_is`). A receipt is the agent's own record in the Rex folder; a
//! pid is live when the kernel's start time for it, in the real /proc (never
//! the steward's CEL_PROC_ROOT), is the start the receipt names. So a process
//! that is gone has no start, a pid used again has another, and a process or
//! receipt that cannot be read proves nothing: none of those is live or owned.
//! Where the bash would choose among several live answers, the answer is
//! `Pane::Unsure` and the caller asks the bash, which is then the answer.

use cel_format::json::{self, Value};
use cel_proc::procfs::{digits, euid, stat_tail};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

/// `_rex_pid_start <pid>` in `proc`: the kernel start time; None when the pid
/// is no number or its stat cannot be read.
fn pid_start_in(proc: &Path, pid: &str) -> Option<String> {
    if !digits(pid) {
        return None;
    }
    let b = std::fs::read(proc.join(pid).join("stat")).ok()?;
    stat_tail(&String::from_utf8_lossy(&b))?.get(19).cloned()
}

/// `_rex_live_is <pid> <start>` in `proc`: both there, and the pid's start is
/// the one given.
fn live_in(proc: &Path, pid: &str, start: &str) -> bool {
    !start.is_empty() && pid_start_in(proc, pid).as_deref() == Some(start)
}

/// `_REX_VALID_JQ`: an object with a name, a pid (a number above 1) and a
/// pid start (a non-empty string).
fn valid(v: &Value) -> bool {
    matches!(v, Value::Obj(_))
        && v.get_str("name").is_some()
        && matches!(v.get("pid"), Some(Value::Num(n)) if n.parse::<f64>().is_ok_and(|p| p > 1.0))
        && v.get_str("pid_start").is_some_and(|s| !s.is_empty())
}

/// A field as `(.k // "") | tostring` reads it: a string as it is (newlines
/// as spaces), a missing, null or false one as empty, any other value as its
/// JSON text.
fn text(v: &Value, k: &str) -> String {
    match v.get(k) {
        None | Some(Value::Null | Value::Bool(false)) => String::new(),
        Some(x) => x.interp().replace('\n', " "),
    }
}

/// The receipts of the Rex folder, in name order: each `*.json` regular file
/// (followed as the bash's `-f` does) that parses as an object.
fn receipts(dir: &Path) -> Vec<(PathBuf, Value)> {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut paths: Vec<PathBuf> = rd
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            // as the bash's `*.json`: a name that starts with a dot is not one of them
            !p.file_name()
                .is_some_and(|n| n.to_string_lossy().starts_with('.'))
                && p.extension().is_some_and(|x| x == "json")
                && p.is_file()
        })
        .collect();
    paths.sort();
    paths
        .into_iter()
        .filter_map(|p| {
            let t = std::fs::read(&p).ok()?;
            let v = json::parse_object(&String::from_utf8_lossy(&t))?;
            Some((p, v))
        })
        .collect()
}

/// What the native read settled for a pane.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Pane {
    /// The one live receipt of this pane, agent and folder: its pid.
    Found(String),
    /// No live receipt names this pane, agent and folder.
    Missing,
    /// The bash must answer: several live receipts match, or a matching
    /// receipt names a pid that is no plain number.
    Unsure,
}

/// `_run_pane_pid <rex/... pane> <cwd> <runtime>`'s Rex branch, read in `proc`.
fn pane_pid_in(proc: &Path, dir: &Path, pane: &str, agent: &str, cwd: &str) -> Pane {
    let mut found = Vec::new();
    for (_, v) in receipts(dir) {
        if !valid(&v)
            || text(&v, "pane_id") != pane
            || text(&v, "agent") != agent
            || text(&v, "cwd") != cwd
            || text(&v, "backend") != "rex"
        {
            continue;
        }
        let pid = text(&v, "pid");
        if !digits(&pid) {
            return Pane::Unsure;
        }
        if live_in(proc, &pid, &text(&v, "pid_start")) {
            found.push(pid);
        }
    }
    match found.len() {
        0 => Pane::Missing,
        1 => Pane::Found(found.swap_remove(0)),
        _ => Pane::Unsure,
    }
}

/// `_run_pane_pid` for a Rex pane, read natively from the real /proc.
pub(super) fn pane_pid(dir: &Path, pane: &str, agent: &str, cwd: &str) -> Pane {
    pane_pid_in(Path::new("/proc"), dir, pane, agent, cwd)
}

/// `_run_evidence_rex_owned <runtime> <name> <pane> <cwd> <pid> <start>`: the
/// agent's own receipt, a regular file of ours that nobody else can write,
/// valid and live, naming this runtime, agent, pane, folder and pid start.
pub(super) fn owned(
    dir: &Path,
    rt: &str,
    name: &str,
    pane: &str,
    cwd: &str,
    pid: &str,
    start: &str,
) -> bool {
    if name.is_empty() || name.contains('/') || name == "." || name == ".." || !digits(pid) {
        return false;
    }
    let f = dir.join(format!("{name}.json"));
    let Ok(meta) = std::fs::symlink_metadata(&f) else {
        return false;
    };
    if !meta.is_file() || meta.uid() != euid() || meta.mode() & 0o022 != 0 {
        return false;
    }
    let Ok(bytes) = std::fs::read(&f) else {
        return false;
    };
    let Some(v) = json::parse_object(&String::from_utf8_lossy(&bytes)) else {
        return false;
    };
    if !valid(&v) || !live_in(Path::new("/proc"), &text(&v, "pid"), &text(&v, "pid_start")) {
        return false;
    }
    // strings by type, as the bash's jq compares them: a number that reads the same is not the same
    let is = |k: &str, want: &str| v.get_str(k).is_some_and(|s| s == want);
    let session = v.get_str("rex_session").unwrap_or_default();
    let block = v.get_str("rex_block").unwrap_or_default();
    is("agent", rt)
        && is("name", name)
        && is("backend", "rex")
        && is("pane_id", pane)
        && is("cwd", cwd)
        && text(&v, "pid") == pid
        && is("pid_start", start)
        && !session.is_empty()
        && !block.is_empty()
        && pane == format!("rex/{session}/{block}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    struct Dir(PathBuf);
    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn dir(tag: &str) -> Dir {
        let d = std::env::temp_dir().join(format!("cel-steward-rex-{}-{tag}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        Dir(d)
    }

    /// This test process: its pid and the start the kernel gives it.
    fn me() -> (String, String) {
        let pid = std::process::id().to_string();
        let start = pid_start_in(Path::new("/proc"), &pid).expect("own stat");
        (pid, start)
    }

    /// Writes one receipt of `name`, mode 0600, naming `pid` with `start`.
    fn receipt(d: &Path, name: &str, pid: &str, start: &str) {
        let body = format!(
            r#"{{"name":"{name}","agent":"omp","backend":"rex","pid":{pid},"pid_start":"{start}","cwd":"/p/a","rex_session":"s:1","rex_block":"b:1","pane_id":"rex/s:1/b:1"}}"#
        );
        let p = d.join(format!("{name}.json"));
        fs::write(&p, body).unwrap();
        fs::set_permissions(&p, std::os::unix::fs::PermissionsExt::from_mode(0o600)).unwrap();
    }

    /// A pid that is not running: no /proc entry for it.
    const GONE: &str = "999999999";
    const PANE: &str = "rex/s:1/b:1";

    // A live receipt names its pane and owns its agent.
    #[test]
    fn a_live_receipt_names_its_pid_and_owns_its_agent() {
        let d = dir("live");
        let (pid, start) = me();
        receipt(&d.0, "a-orch", &pid, &start);
        assert_eq!(
            pane_pid(&d.0, PANE, "omp", "/p/a"),
            Pane::Found(pid.clone())
        );
        assert!(owned(&d.0, "omp", "a-orch", PANE, "/p/a", &pid, &start));
    }

    // Red when `live` ignores the start: a pid with a start the kernel does
    // not have would then read as live.
    #[test]
    fn a_process_that_is_gone_is_not_live() {
        let d = dir("gone");
        receipt(&d.0, "a-orch", GONE, "12345");
        assert_eq!(pane_pid(&d.0, PANE, "omp", "/p/a"), Pane::Missing);
        assert!(!owned(&d.0, "omp", "a-orch", PANE, "/p/a", GONE, "12345"));
    }

    // Red when the start is not compared: a pid used again, under another
    // start, would read as this receipt's process.
    #[test]
    fn a_pid_used_again_is_not_the_receipts_process() {
        let d = dir("reused");
        let (pid, start) = me();
        let other = format!("{start}9");
        receipt(&d.0, "a-orch", &pid, &other);
        assert_eq!(pane_pid(&d.0, PANE, "omp", "/p/a"), Pane::Missing);
        assert!(!owned(&d.0, "omp", "a-orch", PANE, "/p/a", &pid, &other));
        // and the agent's caller must pass the start the receipt names
        receipt(&d.0, "a-orch", &pid, &start);
        assert!(!owned(&d.0, "omp", "a-orch", PANE, "/p/a", &pid, "0"));
    }

    // A process whose stat cannot be read, or whose stat is not a stat line,
    // has no start and is not live. Red when an unreadable stat reads as a
    // start of "" that a receipt's empty start would match, or as the start
    // the receipt names.
    #[test]
    fn a_process_that_cannot_be_read_is_not_live() {
        let proc = dir("unread-proc");
        let pid = "77";
        fs::create_dir_all(proc.0.join(pid)).unwrap();
        let stat = proc.0.join(pid).join("stat");
        fs::write(&stat, format!("77 (x) S {}123\n", "0 ".repeat(18))).unwrap();
        assert_eq!(pid_start_in(&proc.0, pid).as_deref(), Some("123"));
        assert!(live_in(&proc.0, pid, "123"));
        fs::set_permissions(&stat, std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
        assert_eq!(pid_start_in(&proc.0, pid), None);
        assert!(!live_in(&proc.0, pid, "123"));
        fs::set_permissions(&stat, std::os::unix::fs::PermissionsExt::from_mode(0o600)).unwrap();
        fs::write(&stat, "not a stat line\n").unwrap();
        assert_eq!(pid_start_in(&proc.0, pid), None);
        assert!(!live_in(&proc.0, pid, ""));
    }

    // A receipt that cannot be read, or whose mode lets others write it, is no
    // proof: no pane, no ownership. Red when the mode check is dropped (a
    // group-writable receipt read as owned).
    #[test]
    fn an_unreadable_or_open_receipt_proves_nothing() {
        let d = dir("unread");
        let (pid, start) = me();
        receipt(&d.0, "a-orch", &pid, &start);
        let p = d.0.join("a-orch.json");
        fs::set_permissions(&p, std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
        assert!(!owned(&d.0, "omp", "a-orch", PANE, "/p/a", &pid, &start));
        fs::set_permissions(&p, std::os::unix::fs::PermissionsExt::from_mode(0o664)).unwrap();
        assert!(
            !owned(&d.0, "omp", "a-orch", PANE, "/p/a", &pid, &start),
            "a group-writable receipt is not ours alone"
        );
        fs::set_permissions(&p, std::os::unix::fs::PermissionsExt::from_mode(0o600)).unwrap();
        fs::write(&p, "not json").unwrap();
        assert_eq!(pane_pid(&d.0, PANE, "omp", "/p/a"), Pane::Missing);
    }

    // Two live receipts of one pane: the bash picks by name order, so the native
    // read leaves it to the bash rather than choose.
    #[test]
    fn two_live_receipts_of_one_pane_are_left_to_the_bash() {
        let d = dir("two");
        let (pid, start) = me();
        receipt(&d.0, "a-orch", &pid, &start);
        receipt(&d.0, "b-orch", &pid, &start);
        assert_eq!(pane_pid(&d.0, PANE, "omp", "/p/a"), Pane::Unsure);
    }

    // A receipt naming another pane, agent or folder is not this agent's.
    #[test]
    fn a_receipt_naming_another_pane_or_agent_is_not_this_agents() {
        let d = dir("other");
        let (pid, start) = me();
        receipt(&d.0, "a-orch", &pid, &start);
        assert_eq!(pane_pid(&d.0, "rex/s:1/b:2", "omp", "/p/a"), Pane::Missing);
        assert_eq!(pane_pid(&d.0, PANE, "pi", "/p/a"), Pane::Missing);
        assert_eq!(pane_pid(&d.0, PANE, "omp", "/p/b"), Pane::Missing);
        assert!(!owned(&d.0, "omp", "../a-orch", PANE, "/p/a", &pid, &start));
    }

    // The bash's jq wants strings: a session and a block written as numbers
    // own nothing. Red when they are read as text.
    #[test]
    fn a_receipt_whose_session_is_a_number_owns_nothing() {
        let d = dir("number");
        let (pid, start) = me();
        receipt(&d.0, "a-orch", &pid, &start);
        let p = d.0.join("a-orch.json");
        let body = |s: &str, b: &str| {
            fs::read_to_string(&p)
                .unwrap()
                .replace(r#""s:1""#, s)
                .replace(r#""b:1""#, b)
                .replace(PANE, "rex/1/2")
        };
        let (strings, numbers) = (body(r#""1""#, r#""2""#), body("1", "2"));
        fs::write(&p, strings).unwrap();
        assert!(owned(
            &d.0, "omp", "a-orch", "rex/1/2", "/p/a", &pid, &start
        ));
        fs::write(&p, numbers).unwrap();
        assert!(!owned(
            &d.0, "omp", "a-orch", "rex/1/2", "/p/a", &pid, &start
        ));
    }

    // A half-written `.x.json` beside the receipts is none of them, as for the
    // bash's `*.json`. Red when it is read: the pane then has two.
    #[test]
    fn a_dotfile_is_not_a_receipt() {
        let d = dir("dot");
        let (pid, start) = me();
        receipt(&d.0, "a-orch", &pid, &start);
        receipt(&d.0, ".a-orch", &pid, &start);
        assert_eq!(pane_pid(&d.0, PANE, "omp", "/p/a"), Pane::Found(pid));
    }
}
