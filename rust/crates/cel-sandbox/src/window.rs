//! A lane's standing Rex window: the terminal of `cel sandbox attach <id>
//! --window` (docs/sandboxes.md, "Agents"). It keeps the owner's terminal
//! while its sandbox stops. It never resumes, starts or wakes the sandbox: it
//! waits on the sandbox's receipt and attaches again once the sandbox runs.
//!
//! The owner's keys reach the sandbox through a pseudo-terminal this process
//! relays, and each one stamps the sandbox's `last_active_at`, at most once
//! per [`ACTIVITY_SECS`] and not in the first [`ATTACH_QUIET_SECS`] of an
//! attach: typing is use; an open window nobody types in is not.
//!
//! A resize of the owner's terminal is applied to the sandbox's terminal first,
//! and only then is the attach program signalled (SIGWINCH to each child of this
//! process), so the program reads the new size. SIGTERM and SIGHUP put the
//! owner's terminal back before the window ends; SIGKILL cannot be caught.

use std::ffi::{c_char, c_int, c_ulong, c_void};
use std::future::Future;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::receipt::{self, Saved, State};
use crate::{tty, util};

/// A keystroke stamps the sandbox's `last_active_at` at most this often.
pub const ACTIVITY_SECS: u64 = 30;
/// The first seconds of an attach are not the owner's use: the terminal's own
/// queries and replies (tmux's, on attach) come back through the relay.
pub const ATTACH_QUIET_SECS: u64 = 1;
/// How long one poll of a relay's descriptors waits before it checks it should stop.
const POLL_MS: c_int = 200;
/// How often the resize relay checks the owner's terminal size without a SIGWINCH.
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
    /// Wait on the receipt: the sandbox is stopped, or its destroy was asked for
    /// and is not done (it goes, or is kept stopped for work not saved).
    Wait,
    /// This window ends, saying why: the sandbox is destroyed, failed, lost or gone.
    End(String),
}

pub fn next(state: Option<State>) -> Next {
    match state {
        Some(State::Running | State::Creating) => Next::Attach,
        Some(State::Stopped | State::DestroyRequested) => Next::Wait,
        Some(other) => Next::End(other.as_str().into()),
        None => Next::End("gone".into()),
    }
}

/// What a window says while it waits ([`Next::Wait`]).
pub fn wait_words(id: &str, state: Option<State>) -> String {
    if state == Some(State::DestroyRequested) {
        return format!(
            "sandbox {id} is being destroyed: this window waits to say whether its work is saved"
        );
    }
    format!(
        "sandbox {id} is stopped: its lane is asleep. Mail to its agent, or cel sandbox attach {id}, wakes it, and this window attaches again - the window does not wake it"
    )
}

/// The last words of a window whose sandbox is `what` (as [`Next::End`] says it):
/// whether the steward closes it (lib/rex.sh `_rex_sweep_sandbox_windows`) or it
/// stays, why, and what to do next.
pub fn end_words(id: &str, what: &str, saved: Option<&Saved>) -> String {
    const NEW: &str = "Its agent's cel agent start line makes a new sandbox";
    const STAYS: &str = "This window stays open until you close it";
    let whole = saved.is_some_and(|s| s.complete && !s.working);
    match what {
        "destroyed" if whole => format!(
            "sandbox {id} is gone and its work is saved. The steward closes its agent's window in a few minutes when this is the only terminal in it; close any other yourself. {NEW}"
        ),
        "destroyed" => {
            let lost = match saved {
                None => "it has no record of a save".to_string(),
                Some(s) if !s.unsaved.is_empty() => format!("not saved: {}", s.unsaved.join(", ")),
                Some(s) => s
                    .error
                    .as_ref()
                    .map_or("its last save was not complete".into(), |e| format!("its last save: {e}")),
            };
            format!("sandbox {id} is gone, and not all of its work is saved ({lost}). {STAYS}. {NEW}")
        }
        "failed" => format!(
            "sandbox {id} failed: its provider did not make it. cel sandbox status {id} says why. {STAYS}. {NEW}"
        ),
        "lost" => format!(
            "sandbox {id} is lost: its provider no longer lists it, so look for it in the provider's dashboard. cel sandbox status {id} says what was last saved. {STAYS}. {NEW}"
        ),
        other => format!("sandbox {id} is {other}: it has no record on this host. {STAYS}. {NEW}"),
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
    wake_r: OwnedFd,
    wake_w: OwnedFd,
    raw: tty::Raw,
    stop: Arc<AtomicBool>,
    input: JoinHandle<()>,
    output: JoinHandle<()>,
    resize: JoinHandle<()>,
}

impl Relay {
    fn start(id: &str) -> io::Result<Relay> {
        let host_in = dup_fd(0)?;
        let host_out = dup_fd(1)?;
        let host_err = dup_fd(2)?;
        let (wake_r, wake_w) = pipe_nonblocking()?;
        let (master, slave) = open_pty()?;
        // The sandbox's terminal starts as the owner's: its settings and size.
        tty::copy_settings(0, slave.as_raw_fd());
        // The size goes on the sandbox's terminal before anything is told of it.
        if let Some(size) = tty::size_of(host_out.as_raw_fd()) {
            set_size(master.as_raw_fd(), &size);
        }
        // Raw while relayed, so keys pass through unedited; a signal puts the owner's settings back.
        let raw = tty::raw();
        tty::restore_on(host_in.as_raw_fd());
        let host = [
            host_in.as_raw_fd(),
            host_out.as_raw_fd(),
            host_err.as_raw_fd(),
        ];
        for fd in 0..3 {
            // SAFETY: replaces descriptors 0-2, which are ours to replace; the slave stays open through them.
            if unsafe { dup2(slave.as_raw_fd(), fd) } < 0 {
                let err = io::Error::last_os_error();
                // The owner's descriptors first, then the terminal's settings: `raw`'s drop restores descriptor 0.
                restore_fds(&host);
                drop(raw);
                return Err(err);
            }
        }
        drop(slave);
        let master = Arc::new(master);
        let stop = Arc::new(AtomicBool::new(false));
        let quiet = Instant::now() + Duration::from_secs(ATTACH_QUIET_SECS);
        install_handlers(wake_w.as_raw_fd());
        let input = {
            let (master, stop, id) = (master.clone(), stop.clone(), id.to_string());
            let hin = host[0];
            thread::spawn(move || relay_input(hin, &master, &id, quiet, &stop))
        };
        let output = {
            let (master, stop) = (master.clone(), stop.clone());
            let hout = host[1];
            thread::spawn(move || relay_output(&master, hout, &stop))
        };
        let resize = {
            let (master, stop) = (master.clone(), stop.clone());
            let (hout, wake) = (host[1], wake_r.as_raw_fd());
            thread::spawn(move || relay_resize(hout, &master, wake, &stop))
        };
        Ok(Relay {
            host_in,
            host_out,
            host_err,
            master,
            wake_r,
            wake_w,
            raw,
            stop,
            input,
            output,
            resize,
        })
    }

    /// Gives the owner's terminal back and waits for the relay to finish.
    async fn finish(self) {
        uninstall_handlers();
        restore_fds(&[
            self.host_in.as_raw_fd(),
            self.host_out.as_raw_fd(),
            self.host_err.as_raw_fd(),
        ]);
        drop(self.raw);
        self.stop.store(true, Ordering::Relaxed);
        wake(self.wake_w.as_raw_fd());
        let (input, output, resize) = (self.input, self.output, self.resize);
        let _ = tokio::task::spawn_blocking(move || {
            let _ = input.join();
            let _ = output.join();
            let _ = resize.join();
        })
        .await;
        drop(self.master);
        drop((self.wake_r, self.wake_w));
    }
}

/// The owner's keys to the sandbox, each stamping activity (debounced, and not
/// in the quiet first seconds of the attach).
fn relay_input(hin: RawFd, master: &OwnedFd, id: &str, quiet: Instant, stop: &AtomicBool) {
    let mut buf = vec![0u8; 4096];
    let mut stamped = None;
    while !stop.load(Ordering::Relaxed) {
        if !ready(hin, POLL_MS) {
            continue;
        }
        // SAFETY: reads into `buf`, which is as long as it says.
        let n = unsafe { read(hin, buf.as_mut_ptr().cast(), buf.len()) };
        if n < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        if n <= 0 || !write_all(master.as_raw_fd(), &buf[..n as usize]) {
            break;
        }
        let now = Instant::now();
        if now >= quiet && should_stamp(stamped, now) {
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
fn relay_output(master: &OwnedFd, hout: RawFd, stop: &AtomicBool) {
    let mut buf = vec![0u8; 16 << 10];
    loop {
        if !ready(master.as_raw_fd(), POLL_MS) {
            if stop.load(Ordering::Relaxed) {
                break;
            }
            continue;
        }
        // SAFETY: reads into `buf`, which is as long as it says.
        let n = unsafe { read(master.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
        if n < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        // EIO once the sandbox's side has gone: nothing more to relay.
        if n <= 0 || !write_all(hout, &buf[..n as usize]) {
            break;
        }
    }
}

/// Follows the owner's terminal size: on a SIGWINCH (through the wake pipe), or
/// at the latest every [`SIZE_EVERY`]. A change is set on the sandbox's terminal
/// first, then each child of this process is signalled, so the attach program
/// reads the new size when it is told of the change.
fn relay_resize(hout: RawFd, master: &OwnedFd, wake: RawFd, stop: &AtomicBool) {
    let mut size = tty::size_of(hout);
    loop {
        ready(wake, SIZE_EVERY.as_millis() as c_int);
        drain(wake);
        if stop.load(Ordering::Relaxed) {
            break;
        }
        let now = tty::size_of(hout);
        if now != size {
            size = now;
            if let Some(s) = &size {
                set_size(master.as_raw_fd(), s);
                signal_children(SIGWINCH);
            }
        }
    }
}

/// Signals every child of this process (the attach program, which this process
/// started), found through /proc.
fn signal_children(sig: c_int) {
    // SAFETY: getpid reads the process id.
    let me = unsafe { getpid() };
    let Ok(dir) = std::fs::read_dir("/proc") else {
        return;
    };
    for entry in dir.flatten() {
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|s| s.parse::<c_int>().ok())
        else {
            continue;
        };
        let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else {
            continue;
        };
        // The parent's pid follows the command name, which is in parentheses.
        let Some((_, after)) = stat.rsplit_once(')') else {
            continue;
        };
        let ppid = after
            .split_whitespace()
            .nth(1)
            .and_then(|p| p.parse::<c_int>().ok());
        if ppid == Some(me) {
            // SAFETY: a signal to a child this process started.
            unsafe { kill(pid, sig) };
        }
    }
}

/// The signal handler: SIGWINCH wakes the resize relay; SIGTERM and SIGHUP put
/// the owner's terminal back and end the process, as their default action would.
extern "C" fn on_signal(sig: c_int) {
    if sig == SIGWINCH {
        wake(WAKE_FD.load(Ordering::SeqCst));
        return;
    }
    tty::restore_at_signal();
    // SAFETY: ends the process at once, as the default action would.
    unsafe { _exit(128 + sig) };
}

const SIGHUP: c_int = 1;
const SIGTERM: c_int = 15;
const SIGWINCH: c_int = 28;
const SIG_DFL: usize = 0;

/// The write end of the wake pipe the SIGWINCH handler writes to (-1: none).
static WAKE_FD: AtomicI32 = AtomicI32::new(-1);

fn install_handlers(wake_fd: RawFd) {
    WAKE_FD.store(wake_fd, Ordering::SeqCst);
    for sig in [SIGWINCH, SIGTERM, SIGHUP] {
        // SAFETY: installs `on_signal`, which makes only the calls a handler may.
        unsafe { signal(sig, on_signal as extern "C" fn(c_int) as usize) };
    }
}

fn uninstall_handlers() {
    WAKE_FD.store(-1, Ordering::SeqCst);
    for sig in [SIGWINCH, SIGTERM, SIGHUP] {
        // SAFETY: restores the default action.
        unsafe { signal(sig, SIG_DFL) };
    }
}

/// Writes one byte to the wake pipe, if it is there (a full pipe already has one).
fn wake(fd: RawFd) {
    if fd >= 0 {
        // SAFETY: writes one byte to a non-blocking pipe.
        unsafe { write(fd, b"w".as_ptr().cast(), 1) };
    }
}

fn drain(fd: RawFd) {
    let mut buf = [0u8; 64];
    // SAFETY: reads into `buf`, which is as long as it says; the pipe is non-blocking.
    while unsafe { read(fd, buf.as_mut_ptr().cast(), buf.len()) } > 0 {}
}

/// Whether `fd` has something to read (or has hung up), within `ms`.
fn ready(fd: RawFd, ms: c_int) -> bool {
    let mut p = PollFd {
        fd,
        events: POLLIN,
        revents: 0,
    };
    // SAFETY: one pollfd, as the count says.
    unsafe { poll(&mut p, 1, ms) > 0 && p.revents != 0 }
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

/// Points descriptors 0-2 back at the owner's terminal.
fn restore_fds(host: &[RawFd; 3]) {
    for (fd, h) in host.iter().enumerate() {
        // SAFETY: the owner's descriptors, kept open by the relay.
        unsafe { dup2(*h, fd as c_int) };
    }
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

/// A non-blocking pipe: (read, write).
fn pipe_nonblocking() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0 as c_int; 2];
    // SAFETY: pipe2 writes two descriptors into `fds`.
    if unsafe { pipe2(fds.as_mut_ptr(), O_NONBLOCK | O_CLOEXEC) } < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: both are new descriptors, owned by nothing else.
    Ok(unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) })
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
const O_NONBLOCK: c_int = 0o4000;
const O_CLOEXEC: c_int = 0o2000000;
const TIOCSWINSZ: c_ulong = 0x5414;

extern "C" {
    fn posix_openpt(flags: c_int) -> c_int;
    fn grantpt(fd: c_int) -> c_int;
    fn unlockpt(fd: c_int) -> c_int;
    fn ptsname(fd: c_int) -> *mut c_char;
    fn open(path: *const c_char, flags: c_int, ...) -> c_int;
    fn dup(fd: c_int) -> c_int;
    fn dup2(old: c_int, new: c_int) -> c_int;
    fn pipe2(fds: *mut c_int, flags: c_int) -> c_int;
    fn poll(fds: *mut PollFd, n: c_ulong, timeout: c_int) -> c_int;
    fn read(fd: c_int, buf: *mut c_void, n: usize) -> isize;
    fn write(fd: c_int, buf: *const c_void, n: usize) -> isize;
    fn ioctl(fd: c_int, req: c_ulong, ...) -> c_int;
    fn signal(sig: c_int, handler: usize) -> usize;
    fn kill(pid: c_int, sig: c_int) -> c_int;
    fn getpid() -> c_int;
    fn _exit(status: c_int) -> !;
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The local-docker attach puts descriptor 0 (the window's pty) in raw
    /// mode again inside the window's process. That nested raw mode must not
    /// replace the owner's terminal as the one a signal restores, nor clear it
    /// when it ends.
    #[test]
    fn a_nested_raw_mode_leaves_the_owners_terminal_as_the_one_restored() {
        use std::os::fd::AsRawFd;
        let (_m1, owner) = open_pty().unwrap();
        let (_m2, slave) = open_pty().unwrap();
        let (owner, slave) = (owner.as_raw_fd(), slave.as_raw_fd());
        let before = tty::settings_of(owner).unwrap();
        let outer = tty::raw_on(owner);
        assert_eq!(tty::saved_fd(), owner);
        let inner = tty::raw_on(slave);
        assert_eq!(
            tty::saved_fd(),
            owner,
            "the nested raw mode took the saved terminal"
        );
        drop(inner);
        assert_eq!(
            tty::saved_fd(),
            owner,
            "the nested raw mode's end cleared it"
        );
        assert_ne!(
            tty::settings_of(owner).unwrap(),
            before,
            "the owner's terminal is raw"
        );
        tty::restore_at_signal();
        assert_eq!(
            tty::settings_of(owner).unwrap(),
            before,
            "a signal put back the owner's settings"
        );
        drop(outer);
        assert_eq!(tty::saved_fd(), -1);
    }

    #[test]
    fn a_stopped_sandbox_is_waited_for_and_a_running_one_attached() {
        assert_eq!(next(Some(State::Stopped)), Next::Wait);
        assert_eq!(next(Some(State::DestroyRequested)), Next::Wait);
        assert!(wait_words("sbx-1", Some(State::Stopped)).contains("its lane is asleep"));
        assert!(wait_words("sbx-1", Some(State::DestroyRequested)).contains("is being destroyed"));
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
    fn the_last_words_say_whether_the_window_closes_and_what_to_do() {
        let saved = |complete, unsaved: &[&str], error: Option<&str>| Saved {
            at: 1,
            complete,
            unsaved: unsaved.iter().map(|s| s.to_string()).collect(),
            error: error.map(Into::into),
            ..Default::default()
        };
        let whole = saved(true, &[], None);
        let w = end_words("sbx-1", "destroyed", Some(&whole));
        assert!(
            w.contains("The steward closes") && !w.contains("stays open"),
            "{w}"
        );
        let behind = Saved {
            working: true,
            ..whole.clone()
        };
        for (what, s, says) in [
            ("destroyed", None, "no record of a save"),
            ("destroyed", Some(behind), "its last save was not complete"),
            (
                "destroyed",
                Some(saved(false, &["/cel/work x (2 commits)"], None)),
                "not saved: /cel/work x (2 commits)",
            ),
            (
                "destroyed",
                Some(saved(false, &[], Some("disk full"))),
                "its last save: disk full",
            ),
            (
                "failed",
                Some(whole.clone()),
                "cel sandbox status sbx-1 says why",
            ),
            ("lost", Some(whole.clone()), "the provider's dashboard"),
            ("gone", None, "no record on this host"),
        ] {
            let w = end_words("sbx-1", what, s.as_ref());
            assert!(
                w.contains(says) && w.contains("stays open") && !w.contains("The steward closes"),
                "{what}: {w}"
            );
        }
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
