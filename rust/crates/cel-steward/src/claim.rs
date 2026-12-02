//! TICKS NEVER OVERLAP. The claim is a pidfile, checked and written under a
//! flock that is held for that instant only: holding it for the whole tick
//! would hand the descriptor to everything the tick starts - one long-lived
//! child and no tick would ever run again. A recorded pid that is gone, or is
//! no longer a steward (its argv lacks the word `steward`), is stale and is
//! taken over. The same file, format and rules as the bash tick's.

use std::ffi::c_int;
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

extern "C" {
    fn kill(pid: c_int, sig: c_int) -> c_int;
}

pub enum Claim {
    /// This tick holds it; the pidfile is emptied when it is dropped.
    Held(Held),
    /// The file could not be opened: the tick runs unclaimed, as it did.
    Unclaimed,
    /// Another tick holds it, or its lock could not be had: the message to
    /// print, and this tick exits 0.
    Refused(String),
}

pub struct Held {
    path: PathBuf,
    pid: u32,
}

impl Drop for Held {
    fn drop(&mut self) {
        if recorded_pid(&self.path).as_deref() == Some(self.pid.to_string().as_str()) {
            let _ = File::create(&self.path);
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
