//! The programs gc asks (git, herdr, realpath) and the path questions it
//! answers itself, each as the bash did.

use std::ffi::{c_char, c_int, CString};
use std::io::{self, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};

extern "C" {
    fn access(path: *const c_char, mode: c_int) -> c_int;
}

/// `[ -r <p> ]`, `[ -x <p> ]`: access(2), as test(1) asks it.
fn may(p: &Path, mode: c_int) -> bool {
    let Ok(c) = CString::new(p.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: c is a NUL-terminated path that outlives the call.
    unsafe { access(c.as_ptr(), mode) == 0 }
}

pub fn readable(p: &Path) -> bool {
    may(p, 4)
}

pub fn executable(p: &Path) -> bool {
    may(p, 1)
}

/// Prints to stdout; a closed stdout ends the process as SIGPIPE ends a
/// shell (141).
pub fn out(s: &str) {
    let mut o = io::stdout().lock();
    if o.write_all(s.as_bytes()).and_then(|_| o.flush()).is_err() {
        std::process::exit(141);
    }
}

pub fn err(s: &str) {
    let _ = io::stderr().lock().write_all(s.as_bytes());
}

pub fn ok(s: &str) {
    out(&cel_format::term::ok(s));
}

pub fn warn(s: &str) {
    out(&cel_format::term::warn(s));
}

/// `have`: an executable of that name on PATH.
pub fn have(name: &str) -> bool {
    std::env::var_os("PATH").is_some_and(|p| {
        std::env::split_paths(&p).any(|d| {
            d.join(name)
                .metadata()
                .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        })
    })
}

/// A command's stdout with trailing newlines removed, as `$( )` gives it,
/// and whether it exited 0. Stderr is discarded unless `stderr` is set.
pub struct Ran {
    pub ok: bool,
    pub out: String,
}

pub fn run(prog: &str, args: &[&str], stderr: bool) -> Ran {
    let mut c = Command::new(prog);
    c.args(args).stdin(Stdio::null());
    if !stderr {
        c.stderr(Stdio::null());
    }
    match c.output() {
        Ok(o) => {
            let mut s = String::from_utf8_lossy(&o.stdout).into_owned();
            while s.ends_with('\n') {
                s.pop();
            }
            Ran {
                ok: o.status.success(),
                out: s,
            }
        }
        Err(_) => Ran {
            ok: false,
            out: String::new(),
        },
    }
}

/// `git -C <dir> <args> 2>/dev/null`.
pub fn git(dir: &str, args: &[&str]) -> Ran {
    let mut a = vec!["-C", dir];
    a.extend_from_slice(args);
    run("git", &a, false)
}

/// The exit status of `git -C <dir> <args>` with no output kept (None: it
/// could not run or was killed).
pub fn git_status(dir: &str, args: &[&str]) -> Option<i32> {
    Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .ok()
        .and_then(|s| s.code())
}

/// `herdr <args> 2>/dev/null`.
pub fn herdr(args: &[&str]) -> Ran {
    run("herdr", args, false)
}

/// `readlink -f`: every symlink followed, every component but the last must
/// exist; None when it fails.
pub fn readlink_f(p: &str) -> Option<String> {
    if p.is_empty() {
        return None;
    }
    let mut queue: std::collections::VecDeque<String> = std::collections::VecDeque::new();
    if !p.starts_with('/') {
        let cwd = std::env::current_dir().ok()?;
        queue.extend(cwd.to_string_lossy().split('/').map(str::to_string));
    }
    queue.extend(p.split('/').map(str::to_string));
    let mut cur = String::new(); // "" is the root
    let mut links = 0;
    while let Some(c) = queue.pop_front() {
        if c.is_empty() || c == "." {
            continue;
        }
        if c == ".." {
            if let Some(i) = cur.rfind('/') {
                cur.truncate(i);
            }
            continue;
        }
        let next = format!("{cur}/{c}");
        let last = queue.iter().all(|q| q.is_empty() || q == ".");
        match std::fs::symlink_metadata(&next) {
            Ok(m) if m.file_type().is_symlink() => {
                links += 1;
                if links > 40 {
                    return None;
                }
                let t = std::fs::read_link(&next).ok()?;
                let t = t.to_string_lossy();
                if t.starts_with('/') {
                    cur.clear();
                }
                for (i, part) in t.split('/').enumerate() {
                    queue.insert(i, part.to_string());
                }
            }
            Ok(m) => {
                if !last && !m.is_dir() {
                    return None;
                }
                cur = next;
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && last => cur = next,
            Err(_) => return None,
        }
    }
    Some(if cur.is_empty() { "/".to_string() } else { cur })
}

/// `realpath -m -- <paths>` in one run: the answers in order, or None when
/// realpath failed or did not answer one line per path.
pub fn realpath_m(paths: &[&str]) -> Option<Vec<String>> {
    if paths.is_empty() {
        return Some(Vec::new());
    }
    let mut a = vec!["-m", "--"];
    a.extend_from_slice(paths);
    let o = Command::new("realpath")
        .args(&a)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&o.stdout);
    let lines: Vec<String> = text.lines().map(str::to_string).collect();
    (lines.len() == paths.len()).then_some(lines)
}

/// One `realpath -m -- <path>`, or None.
pub fn realpath_one(p: &str) -> Option<String> {
    let r = run("realpath", &["-m", "--", p], false);
    r.ok.then_some(r.out)
}

pub fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// `read -r a b` with IFS made only of the separator `c`, which must be IFS
/// whitespace (tab or space): leading and trailing runs dropped, `a` up to
/// the first run, `b` the rest.
pub fn read2(line: &str, c: char) -> (String, String) {
    let t = line.trim_matches(c);
    match t.find(c) {
        Some(i) => (t[..i].to_string(), t[i..].trim_start_matches(c).to_string()),
        None => (t.to_string(), String::new()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn read2_splits_as_bash_read_does() {
        assert_eq!(read2("a\tb", '\t'), ("a".into(), "b".into()));
        assert_eq!(read2("\ta\t\tb\tc\t", '\t'), ("a".into(), "b\tc".into()));
        assert_eq!(read2("a", '\t'), ("a".into(), String::new()));
    }

    #[test]
    fn readlink_f_resolves_a_missing_last_component() {
        let d = std::env::temp_dir();
        let real = std::fs::canonicalize(&d).unwrap();
        let p = format!("{}/cel-gc-nonexistent-{}", d.display(), std::process::id());
        assert_eq!(
            readlink_f(&p).unwrap(),
            format!(
                "{}/cel-gc-nonexistent-{}",
                real.display(),
                std::process::id()
            )
        );
        assert!(readlink_f("/nonexistent-cel-gc/a/b").is_none());
    }
}
