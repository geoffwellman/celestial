//! THE BASH BRIDGE: one bash per job that has `lib/common.sh` and the job's
//! own library sourced once, under `bin/cel`'s `set -euo pipefail`, and runs
//! the bash functions a ported job still needs, in the order the job asks
//! (`lib/bridge.sh` is its other half). One shell rather than one per call:
//! the functions share shell state as they did in the bash job (memos, the
//! one listing a tick reads for every sweep), and a call costs a request on a
//! pipe rather than starting and sourcing bash again.
//!
//! A request is NUL-separated: `<mode> <n> NAME=VALUE... <argc> <argv...>`.
//! The NAME=VALUE pairs are set for that call only, as `NAME=VALUE fn` sets
//! them in bash. Modes:
//! * `call`: `out="$(argv)"` in an `if` - the answer and its stdout;
//! * `callq`: the same with the function's stderr discarded (`2>/dev/null`);
//! * `cond`: argv in an `if`, its stdout going straight to ours;
//! * `run`: argv as a plain statement, as a step ran in the bash job: errexit
//!   applies, so a failing step ends the shell with its status;
//! * `get`: the value of the variable named by argv[0].
//!
//! The answer comes back on the shell's fd 3: `R<status>\0<stdout>\0`. A shell
//! that has gone (errexit, `exit`, a crash) answers nothing; its exit status
//! is then the call's [`Error::Died`]. Each call runs with stdin from
//! /dev/null and fd 3 closed, so nothing it starts can read the requests or
//! keep the answer pipe open after the job.

use std::ffi::c_int;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::Path;
use std::process::{Child, ChildStdin, Command, Stdio};

extern "C" {
    fn dup2(old: c_int, new: c_int) -> c_int;
}

/// What went wrong with a call.
#[derive(Debug)]
pub enum Error {
    /// The shell exited; its status as a shell reports one (128+n for a
    /// signal).
    Died(i32),
    Io(io::Error),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Died(c) => write!(f, "the bash bridge exited ({c})"),
            Error::Io(e) => write!(f, "the bash bridge: {e}"),
        }
    }
}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Error {
        Error::Io(e)
    }
}

/// One answer: the function's status and, for `call`, its stdout with the
/// trailing newlines removed (as `$( )` does).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reply {
    pub status: i32,
    pub out: String,
}

impl Reply {
    pub fn ok(&self) -> bool {
        self.status == 0
    }
}

pub struct Bridge {
    child: Child,
    req: Option<ChildStdin>,
    resp: BufReader<io::PipeReader>,
    dead: Option<i32>,
}

/// Variables that would run shell code in the bridge before its first line
/// (bin/cel strips the same before it runs anything).
fn is_shell_code(name: &str) -> bool {
    matches!(name, "BASH_ENV" | "ENV" | "SHELLOPTS" | "BASHOPTS") || name.starts_with("BASH_FUNC_")
}

impl Bridge {
    /// Starts bash with `$CEL_ROOT/lib/common.sh`, each of `libs` (names
    /// under lib/, without `.sh`) and lib/bridge.sh sourced, in this
    /// process's environment.
    pub fn spawn(root: &Path, libs: &[&str]) -> io::Result<Bridge> {
        let mut script = String::from("set -euo pipefail\n. \"$CEL_ROOT/lib/common.sh\"\n");
        for l in libs {
            script.push_str(&format!(". \"$CEL_ROOT/lib/{l}.sh\"\n"));
        }
        script.push_str(". \"$CEL_ROOT/lib/bridge.sh\"\ncel_bridge_serve\n");
        let (reader, writer) = io::pipe()?;
        let wfd = writer.as_raw_fd();
        // a fixed bash, never one a PATH offers
        let mut cmd = Command::new("/bin/bash");
        cmd.arg("-c").arg(script).arg("cel-bridge");
        cmd.env("CEL_ROOT", root);
        for (k, _) in std::env::vars_os() {
            if k.to_str().is_some_and(is_shell_code) {
                cmd.env_remove(k);
            }
        }
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit());
        // SAFETY: dup2 is async-signal-safe; the descriptor is ours and open.
        unsafe {
            cmd.pre_exec(move || {
                if dup2(wfd, 3) < 0 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = cmd.spawn()?;
        drop(writer);
        let req = child.stdin.take();
        Ok(Bridge {
            child,
            req,
            resp: BufReader::new(reader),
            dead: None,
        })
    }

    fn send(&mut self, mode: &str, env: &[(&str, &str)], argv: &[&str]) -> Result<Reply, Error> {
        if let Some(c) = self.dead {
            return Err(Error::Died(c));
        }
        // our own lines first, so the shell's follow them in order
        let _ = io::stdout().flush();
        let _ = io::stderr().flush();
        let mut buf = Vec::new();
        let mut field = |s: &str| {
            buf.extend_from_slice(s.as_bytes());
            buf.push(0);
        };
        field(mode);
        field(&env.len().to_string());
        for (k, v) in env {
            field(&format!("{k}={v}"));
        }
        field(&argv.len().to_string());
        for a in argv {
            field(a);
        }
        let sent = match self.req.as_mut() {
            Some(w) => w.write_all(&buf).and_then(|_| w.flush()),
            None => Err(io::Error::from(io::ErrorKind::BrokenPipe)),
        };
        let answer = sent.and_then(|_| self.read_answer());
        match answer {
            Ok(Some(r)) => Ok(r),
            Ok(None) => Err(self.died()),
            Err(e) if e.kind() == io::ErrorKind::BrokenPipe => Err(self.died()),
            Err(e) => Err(Error::Io(e)),
        }
    }

    fn read_answer(&mut self) -> io::Result<Option<Reply>> {
        let mut head = Vec::new();
        if self.resp.read_until(0, &mut head)? == 0 || head.last() != Some(&0) {
            return Ok(None);
        }
        head.pop();
        let mut out = Vec::new();
        if self.resp.read_until(0, &mut out)? == 0 || out.last() != Some(&0) {
            return Ok(None);
        }
        out.pop();
        let head = String::from_utf8_lossy(&head);
        let status = head
            .strip_prefix('R')
            .and_then(|s| s.parse().ok())
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("bridge answered {head:?}"),
                )
            })?;
        Ok(Some(Reply {
            status,
            out: String::from_utf8_lossy(&out).into_owned(),
        }))
    }

    fn died(&mut self) -> Error {
        self.req = None;
        let code = match self.child.wait() {
            Ok(s) => s.code().unwrap_or_else(|| 128 + s.signal().unwrap_or(0)),
            Err(_) => 1,
        };
        self.dead = Some(code);
        Error::Died(code)
    }

    /// `out="$(argv)"`: the status and the stdout.
    pub fn call(&mut self, argv: &[&str]) -> Result<Reply, Error> {
        self.send("call", &[], argv)
    }

    /// `out="$(argv 2>/dev/null)"`.
    pub fn call_quiet(&mut self, argv: &[&str]) -> Result<Reply, Error> {
        self.call_quiet_env(&[], argv)
    }

    /// `out="$(NAME=VALUE... argv 2>/dev/null)"`.
    pub fn call_quiet_env(&mut self, env: &[(&str, &str)], argv: &[&str]) -> Result<Reply, Error> {
        self.send("callq", env, argv)
    }

    /// `if argv; ...`: the status; stdout is ours.
    pub fn cond(&mut self, argv: &[&str]) -> Result<i32, Error> {
        self.cond_env(&[], argv)
    }

    pub fn cond_env(&mut self, env: &[(&str, &str)], argv: &[&str]) -> Result<i32, Error> {
        self.send("cond", env, argv).map(|r| r.status)
    }

    /// `argv` as a plain statement under errexit: Ok when it succeeded; a
    /// failure ends the shell, which is [`Error::Died`] with its status.
    pub fn run(&mut self, argv: &[&str]) -> Result<(), Error> {
        self.run_env(&[], argv)
    }

    pub fn run_env(&mut self, env: &[(&str, &str)], argv: &[&str]) -> Result<(), Error> {
        self.send("run", env, argv).map(|_| ())
    }

    /// The value of a shell variable (`${!name-}`).
    pub fn get(&mut self, name: &str) -> Result<String, Error> {
        self.send("get", &[], &[name]).map(|r| r.out)
    }

    /// Ends the shell and waits for it.
    pub fn close(mut self) {
        self.req = None;
        let mut rest = Vec::new();
        let _ = self.resp.read_to_end(&mut rest);
        let _ = self.child.wait();
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        self.req = None;
        if self.dead.is_none() {
            let _ = self.child.wait();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    /// A CEL_ROOT whose lib/ holds the real bridge and `x.sh` as given.
    fn root(tag: &str, x: &str) -> std::path::PathBuf {
        let r = std::env::temp_dir().join(format!("cel-bridge-{}-{tag}", std::process::id()));
        let _ = std::fs::remove_dir_all(&r);
        std::fs::create_dir_all(r.join("lib")).unwrap();
        std::fs::write(r.join("lib/common.sh"), "").unwrap();
        std::fs::write(
            r.join("lib/bridge.sh"),
            include_str!("../../../../lib/bridge.sh"),
        )
        .unwrap();
        std::fs::write(r.join("lib/x.sh"), x).unwrap();
        r
    }

    #[test]
    fn calls_answer_with_their_status_output_and_variables() {
        let r = root("modes", "ok() { echo \"a $1\"; echo; }\nno() { return 3; }\nv=7\nsetv() { v=$1; }\nshow() { echo \"$X\"; }\n");
        let mut b = Bridge::spawn(&r, &["x"]).unwrap();
        assert_eq!(
            b.call(&["ok", "b c"]).unwrap(),
            Reply {
                status: 0,
                out: "a b c".into()
            }
        );
        assert_eq!(b.call(&["no"]).unwrap().status, 3);
        assert_eq!(b.cond(&["no"]).unwrap(), 3);
        b.run(&["setv", "9"]).unwrap();
        assert_eq!(b.get("v").unwrap(), "9");
        assert_eq!(b.send("call", &[("X", "y")], &["show"]).unwrap().out, "y");
        assert_eq!(
            b.call(&["show"]).unwrap().out,
            "",
            "an assignment lasts one call"
        );
        // a failing plain statement ends the shell, as errexit ended a step
        assert!(matches!(b.run(&["no"]), Err(Error::Died(3))));
        std::fs::remove_dir_all(r).unwrap();
    }

    #[test]
    fn a_call_that_reads_stdin_returns_at_once() {
        let r = root("stdin", "reads() { cat; echo done; }\n");
        let mut b = Bridge::spawn(&r, &["x"]).unwrap();
        let t = Instant::now();
        assert_eq!(b.call(&["reads"]).unwrap().out, "done");
        b.run(&["reads"]).unwrap();
        assert!(t.elapsed() < Duration::from_secs(5));
        std::fs::remove_dir_all(r).unwrap();
    }

    #[test]
    fn a_background_child_does_not_keep_the_job_alive() {
        let r = root("bg", "bg() { sleep 300 & printf '%s' \"$!\" > \"$1\"; }\n");
        let pid = r.join("pid");
        let mut b = Bridge::spawn(&r, &["x"]).unwrap();
        b.run(&["bg", pid.to_str().unwrap()]).unwrap();
        let t = Instant::now();
        b.close();
        assert!(
            t.elapsed() < Duration::from_secs(5),
            "the bridge waited for its background child"
        );
        let p = std::fs::read_to_string(&pid).unwrap();
        let _ = std::process::Command::new("kill").arg(p.trim()).status();
        std::fs::remove_dir_all(r).unwrap();
    }
}
