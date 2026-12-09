//! TICKS NEVER OVERLAP. The claim is a pidfile, checked and written under a
//! flock that is held for that instant only: holding it for the whole tick
//! would hand the descriptor to everything the tick starts - one long-lived
//! child and no tick would ever run again. A recorded pid that is gone, or is
//! no longer a steward (its argv lacks the word `steward`), is stale and is
//! taken over. The same file, format and rules as the bash tick's.
//!
//! ONE CLAIM FOR EVERY STEWARD RUN: a tick (`cel steward`) and a run of one
//! step (`cel steward --step <name>`; gc's own timer runs `--step gc --wait`)
//! take the same claim, so no two of them ever act at the same moment. Who
//! holds it is read from the holder's argv ([`Holder`]). A run that finds it
//! held either exits at once (a tick that finds a tick, a step without
//! `--wait`), or waits for it to be given back, up to a bound
//! ([`take_waiting`]): a tick waits for a one-step run, so gc running on its
//! own timer delays a tick rather than skipping it, and `--step --wait`
//! waits for whatever holds it.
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
use std::time::{Duration, Instant};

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
    /// Another steward run holds it, or its lock could not be had: the
    /// message to print. The tick exits 0 - a timer's tick refused is no
    /// failure - but a step asked for (`--step`) exits 75 (EX_TEMPFAIL): it
    /// did nothing.
    Refused(String),
}

/// Who holds the claim.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Holder {
    /// `cel steward`: a tick.
    Tick,
    /// `cel steward --step <name>`: one step, by hand or (gc) on its timer.
    Step(String),
}

impl Holder {
    fn said(&self, pid: &str) -> String {
        match self {
            Holder::Tick => format!("a tick is already running (pid {pid})"),
            Holder::Step(n) => format!("`cel steward --step {n}` is already running (pid {pid})"),
        }
    }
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

/// A live steward's argv, NULs as spaces: `kill -0` succeeds and its argv
/// holds the word.
fn steward_argv(pid: &str) -> Option<String> {
    let p = pid.parse::<c_int>().ok()?;
    // SAFETY: signal 0 only checks that the pid exists and may be signalled.
    if p <= 0 || unsafe { kill(p, 0) } != 0 {
        return None;
    }
    let argv = String::from_utf8_lossy(&std::fs::read(format!("/proc/{p}/cmdline")).ok()?)
        .replace('\0', " ");
    argv.contains("steward").then_some(argv)
}

/// Which run a steward's argv is: the word after its `--step`, else a tick.
fn holder_of(argv: &str) -> Holder {
    let mut w = argv.split_whitespace();
    match w.by_ref().find(|a| *a == "--step").and(w.next()) {
        Some(n) => Holder::Step(n.to_string()),
        None => Holder::Tick,
    }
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
    take_waiting(path, wait, Duration::ZERO, |_| false, &mut |_| {})
}

/// [`take`], except that a run finding the claim held by a run `waits_for`
/// names waits for it to be given back, for up to `until`, saying so once
/// through `said`, and then takes it as any free claim is taken. A waiting
/// run holds nothing - only the holder acts - so no run ever waits on a
/// waiter.
pub fn take_waiting(
    path: &Path,
    wait: Duration,
    until: Duration,
    waits_for: impl Fn(&Holder) -> bool,
    said: &mut dyn FnMut(&str),
) -> Claim {
    let start = Instant::now();
    let mut waiting = false;
    loop {
        let (pid, h) = match attempt(path, wait) {
            Attempt::Done(c) => return c,
            Attempt::Busy(pid, h) => (pid, h),
        };
        if !waits_for(&h) {
            return Claim::Refused(format!("steward: {} - this one exits\n", h.said(&pid)));
        }
        if start.elapsed() >= until {
            let held = h.said(&pid).replacen("already", "still", 1);
            return Claim::Refused(format!(
                "steward: {held} after {}s - this one exits\n",
                until.as_secs()
            ));
        }
        if !waiting {
            waiting = true;
            said(&format!(
                "steward: {} - this one waits for it, up to {}s\n",
                h.said(&pid),
                until.as_secs()
            ));
        }
        std::thread::sleep(Duration::from_millis(250));
    }
}

enum Attempt {
    Done(Claim),
    /// A live steward run holds it: its pid, and which run it is.
    Busy(String, Holder),
}

fn attempt(path: &Path, wait: Duration) -> Attempt {
    if let Some(d) = path.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    let Ok(f) = OpenOptions::new().append(true).create(true).open(path) else {
        return Attempt::Done(Claim::Unclaimed);
    };
    // No flock, no claim: whoever holds it is mid-claim, and reading the
    // pidfile without it is exactly the race the lock exists to close.
    if !cel_format::lock::lock_within(&f, wait).unwrap_or(false) {
        return Attempt::Done(Claim::Refused(format!(
            "steward: could not take the tick lock {} within 5s - this one exits\n",
            path.display()
        )));
    }
    let me = std::process::id();
    if let Some(pid) = recorded_pid(path).filter(|p| *p != me.to_string()) {
        if let Some(argv) = steward_argv(&pid) {
            return Attempt::Busy(pid, holder_of(&argv));
        }
    }
    let written = File::create(path).and_then(|mut w| w.write_all(format!("{me}\n").as_bytes()));
    drop(f);
    Attempt::Done(match written {
        Ok(()) => Claim::Held(Held {
            path: path.to_path_buf(),
            pid: me,
        }),
        Err(_) => Claim::Unclaimed,
    })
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

    /// A process whose argv reads `argv` (bash's `exec -a`), once it has
    /// exec'd, recorded as the claim's holder in `f`.
    fn holding(f: &Path, argv: &str, secs: u32) -> std::process::Child {
        let c = Command::new("bash")
            .args(["-c", &format!("exec -a '{argv}' sleep {secs}")])
            .spawn()
            .unwrap();
        let p = format!("/proc/{}/cmdline", c.id());
        while !std::fs::read(&p).is_ok_and(|b| b.starts_with(argv.as_bytes())) {
            std::thread::sleep(Duration::from_millis(10));
        }
        std::fs::write(f, format!("{}\n", c.id())).unwrap();
        c
    }

    #[test]
    fn the_holder_is_a_tick_or_the_step_its_argv_names() {
        assert_eq!(holder_of("cel steward"), Holder::Tick);
        assert_eq!(holder_of("/x/bin/cel steward --no-gc"), Holder::Tick);
        assert_eq!(
            holder_of("/x/bin/cel steward --step gc --wait"),
            Holder::Step("gc".into())
        );
        assert_eq!(
            holder_of("cel steward --step rex_upgrade"),
            Holder::Step("rex_upgrade".into())
        );
    }

    // gc on its own timer holds the claim: a tick waits for it, says so once,
    // and takes the claim when gc gives it back - it is not skipped.
    #[test]
    fn a_run_waits_for_the_holder_it_names_and_then_takes_the_claim() {
        let d = dir("wait");
        let f = d.join("tick.lock");
        let mut gc = holding(&f, "cel steward --step gc --wait", 1);
        let t = Instant::now();
        let mut said = Vec::new();
        let c = take_waiting(
            &f,
            Duration::from_secs(5),
            Duration::from_secs(20),
            |h| matches!(h, Holder::Step(_)),
            &mut |m| said.push(m.to_string()),
        );
        assert!(matches!(c, Claim::Held(_)), "the waiting run did not claim");
        assert!(t.elapsed() >= Duration::from_millis(700), "it did not wait");
        assert_eq!(
            said,
            [format!(
                "steward: `cel steward --step gc` is already running (pid {}) - this one waits for it, up to 20s\n",
                gc.id()
            )]
        );
        assert_eq!(
            std::fs::read_to_string(&f).unwrap(),
            format!("{}\n", std::process::id())
        );
        drop(c);
        gc.wait().unwrap();
        std::fs::remove_dir_all(d).unwrap();
    }

    // A holder the run does not wait for, and a wait that runs out, both end
    // it at once, as before: it never acts beside the holder.
    #[test]
    fn a_run_exits_for_a_holder_it_does_not_wait_for_or_one_that_outlasts_the_wait() {
        let d = dir("nowait");
        let f = d.join("tick.lock");
        let mut tick = holding(&f, "cel steward", 30);
        let t = Instant::now();
        match take_waiting(
            &f,
            Duration::from_secs(5),
            Duration::from_secs(20),
            |h| matches!(h, Holder::Step(_)),
            &mut |m| panic!("waited for a tick: {m}"),
        ) {
            Claim::Refused(m) => assert_eq!(
                m,
                format!(
                    "steward: a tick is already running (pid {}) - this one exits\n",
                    tick.id()
                )
            ),
            _ => panic!("claimed beside a running tick"),
        }
        assert!(t.elapsed() < Duration::from_secs(5), "it waited");
        let mut said = 0;
        match take_waiting(
            &f,
            Duration::from_secs(5),
            Duration::from_secs(1),
            |_| true,
            &mut |_| said += 1,
        ) {
            Claim::Refused(m) => assert_eq!(
                m,
                format!(
                    "steward: a tick is still running (pid {}) after 1s - this one exits\n",
                    tick.id()
                )
            ),
            _ => panic!("claimed beside a running tick"),
        }
        assert_eq!(said, 1);
        assert_eq!(
            std::fs::read_to_string(&f).unwrap(),
            format!("{}\n", tick.id())
        );
        tick.kill().unwrap();
        tick.wait().unwrap();
        std::fs::remove_dir_all(d).unwrap();
    }
}
