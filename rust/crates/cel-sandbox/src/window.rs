//! A lane's standing Rex window: the terminal of `cel sandbox attach <id>
//! --window` (docs/sandboxes.md, "Agents"). It keeps the owner's terminal
//! while its sandbox stops. It never resumes, starts or wakes the sandbox: it
//! waits on the sandbox's receipt and attaches again once the sandbox runs.
//!
//! The owner's keys reach the sandbox through a pseudo-terminal this process
//! relays, and each one stamps the sandbox's `last_active_at`, at most once
//! per [`ACTIVITY_SECS`]: typing is use; an open window nobody types in is not.

use std::ffi::{c_char, c_int, c_ulong, c_void};
use std::future::Future;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::receipt::{self, State};
use crate::{tty, util};

/// A keystroke stamps the sandbox's `last_active_at` at most this often.
pub const ACTIVITY_SECS: u64 = 30;
/// How long one poll of a relay's descriptors waits before it checks it should stop.
const POLL_MS: c_int = 200;
/// How often the relay copies the owner's terminal size to the sandbox's.
const SIZE_EVERY: Duration = Duration::from_millis(500);

/// How often a waiting window reads its sandbox's receipt (`CEL_SANDBOX_WINDOW_POLL_SECS`, 5).
pub fn poll_secs() -> u64 {
    env_secs("CEL_SANDBOX_WINDOW_POLL_SECS", 5)
}

/// The longest wait before attaching again after an attach ended while the sandbox runs
/// (`CEL_SANDBOX_WINDOW_RETRY_MAX_SECS`, 30).
pub fn retry_max_secs() -> u64 {
    env_secs("CEL_SANDBOX_WINDOW_RETRY_MAX_SECS", 30)
}

fn env_secs(name: &str, default: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|&s| s > 0)
        .unwrap_or(default)
}

/// What the window does, given its sandbox's receipt state (None: no receipt).
#[derive(Debug, PartialEq)]
pub enum Next {
    /// Attach (or attach again): the sandbox runs, or is being made.
    Attach,
    /// Wait on the receipt: the sandbox is stopped.
    Wait,
    /// This window ends, saying why: the sandbox is destroyed, failed, lost or gone.
    End(String),
}

pub fn next(state: Option<State>) -> Next {
    match state {
        Some(State::Running | State::Creating) => Next::Attach,
        Some(State::Stopped) => Next::Wait,
        Some(other) => Next::End(other.as_str().into()),
        None => Next::End("gone".into()),
    }
}

/// The wait before attaching again after an attach ended while the sandbox
/// runs: 1, 2, 4 ... seconds, never more than `max`.
pub fn backoff(attempt: u32, max: u64) -> Duration {
    Duration::from_secs((1u64 << attempt.min(16)).min(max))
}

/// Whether a keystroke at `now` stamps activity, given the last stamp this window made.
pub fn should_stamp(last: Option<Instant>, now: Instant) -> bool {
    match last {
        None => true,
        Some(t) => now.duration_since(t) >= Duration::from_secs(ACTIVITY_SECS),
    }
}

/// Runs `attach` - the sandbox's terminal, which takes this process's stdio
/// as its own - with the owner's terminal relayed through a pseudo-terminal,
/// so that keys typed in it count as the sandbox's use. When no
/// pseudo-terminal can be made the terminal runs unrelayed, and says so.
pub async fn run<T, F, Fut>(id: &str, attach: F) -> T
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = T>,
{
    match Relay::start(id) {
        Ok(relay) => {
            let out = attach().await;
            relay.finish().await;
            out
        }
        Err(e) => {
            eprintln!("cel sandbox attach --window: its keys are not counted as use ({e})");
            attach().await
        }
    }
}

/// The owner's terminal, given to the sandbox through a pseudo-terminal this
/// process relays until [`Relay::finish`].
struct Relay {
    host_in: OwnedFd,
    host_out: OwnedFd,
    host_err: OwnedFd,
    master: Arc<OwnedFd>,
    raw: tty::Raw,
    stop: Arc<AtomicBool>,
    input: JoinHandle<()>,
    output: JoinHandle<()>,
}

impl Relay {
    fn start(id: &str) -> io::Result<Relay> {
        let host_in = dup_fd(0)?;
        let host_out = dup_fd(1)?;
        let host_err = dup_fd(2)?;
        let (master, slave) = open_pty()?;
        // The sandbox's terminal starts as the owner's: its settings and size.
        tty::copy_settings(0, slave.as_raw_fd());
        if let Some(size) = tty::size_of(host_out.as_raw_fd()) {
            set_size(master.as_raw_fd(), &size);
        }
        // Raw while relayed (restored by `raw`'s drop), so keys pass through unedited.
        let raw = tty::raw();
        // SAFETY: the three descriptors are ours to replace; the slave stays open through them.
        unsafe {
            for fd in 0..3 {
                if dup2(slave.as_raw_fd(), fd) < 0 {
                    return Err(io::Error::last_os_error());
                }
            }
        }
        drop(slave);
        let master = Arc::new(master);
        let stop = Arc::new(AtomicBool::new(false));
        let (hin, hout) = (host_in.as_raw_fd(), host_out.as_raw_fd());
        let input = {
            let (master, stop, id) = (master.clone(), stop.clone(), id.to_string());
            thread::spawn(move || relay_input(hin, hout, master.as_raw_fd(), &id, &stop))
        };
        let output = {
            let (master, stop) = (master.clone(), stop.clone());
            thread::spawn(move || relay_output(master.as_raw_fd(), hout, &stop))
        };
        Ok(Relay {
            host_in,
            host_out,
            host_err,
            master,
            raw,
            stop,
            input,
            output,
        })
    }

    /// Gives the owner's terminal back and waits for the relay to finish.
    async fn finish(self) {
        // SAFETY: restores descriptors 0-2 to the owner's terminal.
        unsafe {
            dup2(self.host_in.as_raw_fd(), 0);
            dup2(self.host_out.as_raw_fd(), 1);
            dup2(self.host_err.as_raw_fd(), 2);
        }
        drop(self.raw);
        self.stop.store(true, Ordering::Relaxed);
        let (input, output) = (self.input, self.output);
        let _ = tokio::task::spawn_blocking(move || {
            let _ = input.join();
            let _ = output.join();
        })
        .await;
        drop(self.master);
    }
}

/// The owner's keys to the sandbox, each stamping activity (debounced); the
/// owner's terminal size to the sandbox's, as it changes.
fn relay_input(hin: RawFd, hout: RawFd, master: RawFd, id: &str, stop: &AtomicBool) {
    let mut buf = vec![0u8; 4096];
    let mut stamped = None;
    let mut size = tty::size_of(hout);
    let mut sized = Instant::now();
    while !stop.load(Ordering::Relaxed) {
        if sized.elapsed() >= SIZE_EVERY {
            sized = Instant::now();
            let now = tty::size_of(hout);
            if now != size {
                size = now;
                if let Some(s) = &size {
                    set_size(master, s);
                }
            }
        }
        if !ready(hin) {
            continue;
        }
        // SAFETY: reads into `buf`, which is as long as it says.
        let n = unsafe { read(hin, buf.as_mut_ptr().cast(), buf.len()) };
        if n < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        if n <= 0 || !write_all(master, &buf[..n as usize]) {
            break;
        }
        let now = Instant::now();
        if should_stamp(stamped, now) {
            stamped = Some(now);
            let _ = receipt::update(id, |x| {
                x.last_active_at = util::now();
                Ok(())
            });
        }
    }
}

/// The sandbox's terminal output to the owner's, until the sandbox's end of it
/// closes and nothing more is waiting after a stop.
fn relay_output(master: RawFd, hout: RawFd, stop: &AtomicBool) {
    let mut buf = vec![0u8; 16 << 10];
    loop {
        if !ready(master) {
            if stop.load(Ordering::Relaxed) {
                break;
            }
            continue;
        }
        // SAFETY: reads into `buf`, which is as long as it says.
        let n = unsafe { read(master, buf.as_mut_ptr().cast(), buf.len()) };
        if n < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        // EIO once the sandbox's side has gone: nothing more to relay.
        if n <= 0 || !write_all(hout, &buf[..n as usize]) {
            break;
        }
    }
}

/// Whether `fd` has something to read (or has hung up), within POLL_MS.
fn ready(fd: RawFd) -> bool {
    let mut p = PollFd {
        fd,
        events: POLLIN,
        revents: 0,
    };
    // SAFETY: one pollfd, as the count says.
    unsafe { poll(&mut p, 1, POLL_MS) > 0 && p.revents != 0 }
}

fn write_all(fd: RawFd, mut bytes: &[u8]) -> bool {
    while !bytes.is_empty() {
        // SAFETY: writes `bytes`, which is as long as it says.
        let n = unsafe { write(fd, bytes.as_ptr().cast(), bytes.len()) };
        if n < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        if n <= 0 {
            return false;
        }
        bytes = &bytes[n as usize..];
    }
    true
}

fn set_size(master: RawFd, size: &tty::Size) {
    // SAFETY: TIOCSWINSZ reads one `struct winsize`, which `Size` is.
    unsafe { ioctl(master, TIOCSWINSZ, size as *const tty::Size) };
}

fn dup_fd(fd: RawFd) -> io::Result<OwnedFd> {
    // SAFETY: duplicates a descriptor this process has open, or fails.
    let d = unsafe { dup(fd) };
    if d < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `d` is a new descriptor, owned by nothing else.
    Ok(unsafe { OwnedFd::from_raw_fd(d) })
}

/// A pseudo-terminal pair: (master, slave).
fn open_pty() -> io::Result<(OwnedFd, OwnedFd)> {
    // SAFETY: each call is checked, and every descriptor it returns is owned once.
    unsafe {
        let m = posix_openpt(O_RDWR | O_NOCTTY);
        if m < 0 {
            return Err(io::Error::last_os_error());
        }
        let master = OwnedFd::from_raw_fd(m);
        if grantpt(m) != 0 || unlockpt(m) != 0 {
            return Err(io::Error::last_os_error());
        }
        let name = ptsname(m);
        if name.is_null() {
            return Err(io::Error::last_os_error());
        }
        let s = open(name, O_RDWR | O_NOCTTY);
        if s < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok((master, OwnedFd::from_raw_fd(s)))
    }
}

#[repr(C)]
struct PollFd {
    fd: c_int,
    events: i16,
    revents: i16,
}

const POLLIN: i16 = 0x001;
const O_RDWR: c_int = 0o2;
const O_NOCTTY: c_int = 0o400;
const TIOCSWINSZ: c_ulong = 0x5414;

extern "C" {
    fn posix_openpt(flags: c_int) -> c_int;
    fn grantpt(fd: c_int) -> c_int;
    fn unlockpt(fd: c_int) -> c_int;
    fn ptsname(fd: c_int) -> *mut c_char;
    fn open(path: *const c_char, flags: c_int, ...) -> c_int;
    fn dup(fd: c_int) -> c_int;
    fn dup2(old: c_int, new: c_int) -> c_int;
    fn poll(fds: *mut PollFd, n: c_ulong, timeout: c_int) -> c_int;
    fn read(fd: c_int, buf: *mut c_void, n: usize) -> isize;
    fn write(fd: c_int, buf: *const c_void, n: usize) -> isize;
    fn ioctl(fd: c_int, req: c_ulong, ...) -> c_int;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stopped_sandbox_is_waited_for_and_a_running_one_attached() {
        assert_eq!(next(Some(State::Stopped)), Next::Wait);
        assert_eq!(next(Some(State::Running)), Next::Attach);
        assert_eq!(next(Some(State::Creating)), Next::Attach);
    }

    #[test]
    fn a_destroyed_or_missing_sandbox_ends_the_window_and_says_so() {
        assert_eq!(next(Some(State::Destroyed)), Next::End("destroyed".into()));
        assert_eq!(next(Some(State::Lost)), Next::End("lost".into()));
        assert_eq!(next(None), Next::End("gone".into()));
    }

    #[test]
    fn the_wait_before_attaching_again_doubles_and_is_capped() {
        assert_eq!(backoff(0, 30), Duration::from_secs(1));
        assert_eq!(backoff(3, 30), Duration::from_secs(8));
        assert_eq!(backoff(9, 30), Duration::from_secs(30));
        assert_eq!(backoff(u32::MAX, 30), Duration::from_secs(30));
    }

    #[test]
    fn a_keystroke_stamps_at_most_once_per_activity_window() {
        let t0 = Instant::now();
        assert!(should_stamp(None, t0));
        assert!(!should_stamp(
            Some(t0),
            t0 + Duration::from_secs(ACTIVITY_SECS - 1)
        ));
        assert!(should_stamp(
            Some(t0),
            t0 + Duration::from_secs(ACTIVITY_SECS)
        ));
    }
}
