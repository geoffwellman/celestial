//! WHO MAY SWITCH IT ON AND MINT A TOKEN: a person at their own terminal.
//! `cel a2a on|off` and `peer add|remove` are the owner's: a token printed
//! to an agent's tool output is a token that agent holds. As far as this
//! process can tell, a person's shell is one whose stdin is a terminal (a
//! unit, a hook and an agent's tool call have a pipe or nothing - stdout may
//! be a pipe, so `peer add --raw | ssh ...` works), that carries none of an
//! agent's marks (cel_sandbox::util::human_shell), and that has no agent
//! launch above it: no ancestor's environment, fixed at its exec, holds
//! CEL_ROLE - so an agent that sheds its variables and makes a terminal
//! (`script -c 'env -u CEL_ROLE cel a2a peer add x'`) is still refused. A
//! BEST EFFORT against mistakes, as every same-user rule is; the guard
//! refuses the spellings too (lib/guard.sh `_guard_a2a_verb`).

use std::fs;
use std::path::{Path, PathBuf};

pub fn require(what: &str) -> Result<(), String> {
    if !cel_sandbox::util::human_shell() {
        return Err(format!(
            "{what}: only a person at their own terminal does this (stdin is not a terminal, or this process carries an agent's marks) - nothing changed"
        ));
    }
    if let Some(pid) = launch_above() {
        return Err(format!(
            "{what}: an agent's launch (pid {pid}) is above this process - only a person at their own terminal does this; nothing changed"
        ));
    }
    Ok(())
}

/// The nearest ancestor whose environment carries CEL_ROLE. Under this
/// checkout's suite the ancestry is the developer's (an agent, often), so
/// there only a fixture proc root (CEL_PROC_DIR) is walked, as
/// lib/identity.sh does.
fn launch_above() -> Option<u32> {
    let start = std::os::unix::process::parent_id();
    if under_suite() {
        let root = std::env::var_os("CEL_PROC_DIR").filter(|v| !v.is_empty())?;
        return launch_in(Path::new(&root), start);
    }
    launch_in(Path::new("/proc"), start)
}

/// Walks `<root>/<pid>` upward from `start`, at most 64 steps.
pub fn launch_in(root: &Path, start: u32) -> Option<u32> {
    let mut pid = start;
    for _ in 0..64 {
        if pid <= 1 {
            return None;
        }
        if let Ok(env) = fs::read(root.join(pid.to_string()).join("environ")) {
            if env
                .split(|b| *b == 0)
                .any(|kv| kv.starts_with(b"CEL_ROLE=") && kv.len() > 9)
            {
                return Some(pid);
            }
        }
        pid = fs::read_to_string(root.join(pid.to_string()).join("stat"))
            .ok()
            .as_deref()
            .and_then(parent_of)?;
    }
    None
}

/// The ppid field of a /proc/<pid>/stat line (after the command's ")").
fn parent_of(stat: &str) -> Option<u32> {
    let rest = &stat[stat.rfind(')')? + 1..];
    rest.split_whitespace().nth(1)?.parse().ok()
}

/// Does this process descend from `bash …/tests/run.sh`? (as cel-watchdog's)
fn under_suite() -> bool {
    let mut pid = std::process::id();
    for _ in 0..64 {
        let Some(ppid) = fs::read_to_string(format!("/proc/{pid}/stat"))
            .ok()
            .as_deref()
            .and_then(parent_of)
        else {
            return false;
        };
        if ppid <= 1 {
            return false;
        }
        pid = ppid;
        let Ok(raw) = fs::read(format!("/proc/{pid}/cmdline")) else {
            continue;
        };
        let text = String::from_utf8_lossy(&raw);
        let argv: Vec<&str> = text.split('\0').filter(|a| !a.is_empty()).collect();
        let cwd = fs::read_link(format!("/proc/{pid}/cwd")).unwrap_or_default();
        if argv.len() >= 2 && argv[0].ends_with("bash") {
            let s = PathBuf::from(argv[1]);
            let s = if s.is_absolute() { s } else { cwd.join(s) };
            if s.ends_with("tests/run.sh") && s.is_file() {
                return true;
            }
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    fn proc_entry(root: &Path, pid: u32, ppid: u32, env: &str) {
        let d = root.join(pid.to_string());
        fs::create_dir_all(&d).unwrap();
        fs::write(d.join("stat"), format!("{pid} (sh) S {ppid} 1 1")).unwrap();
        fs::write(d.join("environ"), env.replace(' ', "\0")).unwrap();
    }

    #[test]
    fn an_agent_launch_anywhere_above_is_found() {
        let t = std::env::temp_dir().join(format!("cel-a2a-proc-{}", std::process::id()));
        let _ = fs::remove_dir_all(&t);
        proc_entry(&t, 40, 1, "HOME=/h CEL_ROLE=core");
        proc_entry(&t, 50, 40, "HOME=/h");
        proc_entry(&t, 60, 50, "HOME=/h CEL_ROLE=");
        assert_eq!(launch_in(&t, 60), Some(40));
        proc_entry(&t, 41, 1, "HOME=/h");
        proc_entry(&t, 51, 41, "HOME=/h");
        assert_eq!(launch_in(&t, 51), None);
        let _ = fs::remove_dir_all(&t);
    }

    #[test]
    fn the_parent_field_survives_a_command_with_spaces_and_parens() {
        assert_eq!(parent_of("7 (a b) c) S 3 7 7"), Some(3));
    }
}
