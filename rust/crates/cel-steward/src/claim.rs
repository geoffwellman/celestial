//! TICKS NEVER OVERLAP. The claim is a pidfile, checked and written under a
//! flock that is held for that instant only: holding it for the whole tick
//! would hand the descriptor to everything the tick starts - one long-lived
//! child and no tick would ever run again. A recorded pid that is gone, or is
//! no longer a steward (its argv lacks the word `steward`), is stale and is
//! taken over. The same file, format and rules as the bash tick's.
//!
//! The claim is released when the tick ends - by returning, or on SIGTERM
//! (systemd's stop at TimeoutStartSec), SIGINT or SIGHUP, as the bash tick's
//! EXIT trap released it ([`Held::release_on_signal`]). A SIGKILL releases
//! nothing: the recorded pid is then gone, so the next tick finds the claim
//! stale and takes it over. Unlike the bash, which skipped the flock when no
//! `flock` program was installed, the claim always takes it (flock(2)).

use std::ffi::c_int;
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicI32, Ordering};
use std::time::Duration;

extern "C" {
    fn kill(pid: c_int, sig: c_int) -> c_int;
    fn signal(sig: c_int, handler: extern "C" fn(c_int)) -> usize;
    fn pipe2(fds: *mut c_int, flags: c_int) -> c_int;
    fn write(fd: c_int, buf: *const u8, n: usize) -> isize;
}

const ENDING: [c_int; 3] = [1, 2, 15]; // SIGHUP, SIGINT, SIGTERM
/// The write end of the pipe the handler wakes the releasing thread through.
static WAKE: AtomicI32 = AtomicI32::new(-1);

extern "C" fn on_signal(sig: c_int) {
    let b = sig as u8;
    // SAFETY: write(2) is async-signal-safe; the descriptor stays open.
    unsafe { write(WAKE.load(Ordering::Relaxed), &b, 1) };
}

pub enum Claim {
    /// This tick holds it; the pidfile is emptied when it is dropped.
    Held(Held),
    /// The file could not be opened: the tick runs unclaimed, as it did.
    Unclaimed,
    /// Another tick holds it, or its lock could not be had: the message to
    /// print. The tick exits 0 - a timer's tick refused is no failure - but a
    /// step asked for by hand (`--step`) exits 75 (EX_TEMPFAIL): it did
    /// nothing.
    Refused(String),
}

pub struct Held {
    path: PathBuf,
    pid: u32,
}

fn release(path: &Path, pid: u32) {
    if recorded_pid(path).as_deref() == Some(pid.to_string().as_str()) {
        let _ = File::create(path);
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        release(&self.path, self.pid);
    }
}

impl Held {
    /// From now on SIGTERM, SIGINT and SIGHUP release the claim and end the
    /// process with 128+signal, as a shell they killed reports. A handler
    /// (reset to the default in every program this one starts) wakes one
    /// thread through a pipe; no signal is ever blocked, so nothing started
    /// inherits a blocked TERM.
    pub fn release_on_signal(&self) {
        let (path, pid) = (self.path.clone(), self.pid);
        let mut fds = [0 as c_int; 2];
        // SAFETY: fds holds two descriptors for pipe2(2) to fill; close-on-exec,
        // so no program this one starts holds either end.
        if unsafe { pipe2(fds.as_mut_ptr(), 0o2000000) } != 0 {
            return;
        }
        // SAFETY: pipe2(2) just returned this descriptor; nothing else owns it.
        let mut reader = unsafe { <File as std::os::fd::FromRawFd>::from_raw_fd(fds[0]) };
        WAKE.store(fds[1], Ordering::Relaxed);
        std::thread::spawn(move || {
            let mut b = [0u8; 1];
            if reader.read_exact(&mut b).is_ok() {
                release(&path, pid);
                std::process::exit(128 + i32::from(b[0]));
            }
        });
        for s in ENDING {
            // SAFETY: the handler only calls write(2).
            unsafe { signal(s, on_signal) };
        }
    }
}

/// The digits of the pidfile's first 32 bytes.
fn recorded_pid(path: &Path) -> Option<String> {
    let mut b = [0u8; 32];
    let n = File::open(path).and_then(|mut f| f.read(&mut b)).ok()?;
    let d: String = b[..n]
        .iter()
        .filter(|c| c.is_ascii_digit())
        .map(|c| *c as char)
        .collect();
    (!d.is_empty()).then_some(d)
}

/// A live steward: `kill -0` succeeds and its argv holds the word.
fn is_steward(pid: &str) -> bool {
    let Ok(p) = pid.parse::<c_int>() else {
        return false;
    };
    // SAFETY: signal 0 only checks that the pid exists and may be signalled.
    if p <= 0 || unsafe { kill(p, 0) } != 0 {
        return false;
    }
    std::fs::read(format!("/proc/{p}/cmdline"))
        .map(|b| {
            String::from_utf8_lossy(&b)
                .replace('\0', " ")
                .contains("steward")
        })
        .unwrap_or(false)
}

/// The tick lock file: CEL_STEWARD_LOCK, else `<steward state>.tick.lock`.
pub fn path() -> PathBuf {
    if let Some(p) = std::env::var_os("CEL_STEWARD_LOCK").filter(|p| !p.is_empty()) {
        return PathBuf::from(p);
    }
    let mut s = crate::state_file().into_os_string();
    s.push(".tick.lock");
    PathBuf::from(s)
}

pub fn take(path: &Path, wait: Duration) -> Claim {
    if let Some(d) = path.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    let Ok(f) = OpenOptions::new().append(true).create(true).open(path) else {
        return Claim::Unclaimed;
    };
    // No flock, no claim: whoever holds it is mid-claim, and reading the
    // pidfile without it is exactly the race the lock exists to close.
    if !cel_format::lock::lock_within(&f, wait).unwrap_or(false) {
        return Claim::Refused(format!(
            "steward: could not take the tick lock {} within 5s - this one exits\n",
            path.display()
        ));
    }
    let me = std::process::id();
    if let Some(pid) = recorded_pid(path).filter(|p| *p != me.to_string()) {
        if is_steward(&pid) {
            return Claim::Refused(format!(
                "steward: a tick is already running (pid {pid}) - this one exits\n"
            ));
        }
    }
    let written = File::create(path).and_then(|mut w| w.write_all(format!("{me}\n").as_bytes()));
    drop(f);
    match written {
        Ok(()) => Claim::Held(Held {
            path: path.to_path_buf(),
            pid: me,
        }),
        Err(_) => Claim::Unclaimed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    fn dir(tag: &str) -> PathBuf {
        let d =
            std::env::temp_dir().join(format!("cel-steward-claim-{}-{tag}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn claims_records_and_clears_its_own_pid() {
        let d = dir("own");
        let f = d.join("tick.lock");
        match take(&f, Duration::from_secs(5)) {
            Claim::Held(h) => {
                assert_eq!(
                    std::fs::read_to_string(&f).unwrap(),
                    format!("{}\n", std::process::id())
                );
                drop(h);
                assert_eq!(std::fs::read_to_string(&f).unwrap(), "");
            }
            _ => panic!("no claim"),
        }
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_live_steward_refuses_and_a_dead_or_other_pid_is_stale() {
        let d = dir("live");
        let f = d.join("tick.lock");
        let mut holder = Command::new("bash")
            .args(["-c", "exec -a 'cel steward' sleep 30"])
            .spawn()
            .unwrap();
        std::thread::sleep(Duration::from_millis(200));
        std::fs::write(&f, format!("{}\n", holder.id())).unwrap();
        match take(&f, Duration::from_secs(5)) {
            Claim::Refused(m) => assert!(m.contains("already running"), "{m}"),
            _ => panic!("a live steward's claim was taken"),
        }
        holder.kill().unwrap();
        holder.wait().unwrap();
        // a dead holder's claim is stale, not a wedge
        assert!(matches!(take(&f, Duration::from_secs(5)), Claim::Held(_)));
        // a live pid that is not a steward is stale too
        let mut other = Command::new("sleep").arg("30").spawn().unwrap();
        // until it has exec'd: before that its argv is this test binary's,
        // whose name holds the word
        let argv = format!("/proc/{}/cmdline", other.id());
        while !std::fs::read(&argv).is_ok_and(|b| b.starts_with(b"sleep")) {
            std::thread::sleep(Duration::from_millis(10));
        }
        std::fs::write(&f, format!("{}\n", other.id())).unwrap();
        assert!(matches!(take(&f, Duration::from_secs(5)), Claim::Held(_)));
        other.kill().unwrap();
        other.wait().unwrap();
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn never_claims_without_the_flock() {
        let d = dir("flock");
        let f = d.join("tick.lock");
        let held = OpenOptions::new()
            .append(true)
            .create(true)
            .open(&f)
            .unwrap();
        // a second open file description: flock excludes it, as another process
        held.lock().unwrap();
        match take(&f, Duration::from_millis(200)) {
            Claim::Refused(m) => assert!(m.contains("could not take the tick lock"), "{m}"),
            _ => panic!("claimed without the flock"),
        }
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "");
        std::fs::remove_dir_all(d).unwrap();
    }
}
