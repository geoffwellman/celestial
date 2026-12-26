//! The kernel interfaces a watcher waits on - inotify for the mailbox, a
//! pidfd for the parent, a signalfd for INT and TERM - and process helpers.
//! Declared directly against the C library, which std already links.

use std::ffi::{c_char, c_int, c_long, c_ulong, c_void, CString};
use std::io::{self, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::Command;

#[repr(C)]
struct PollFd {
    fd: c_int,
    events: i16,
    revents: i16,
}

#[repr(C, align(8))]
struct SigSet([u64; 16]);

extern "C" {
    fn inotify_init1(flags: c_int) -> c_int;
    fn inotify_add_watch(fd: c_int, path: *const c_char, mask: u32) -> c_int;
    fn poll(fds: *mut PollFd, nfds: c_ulong, timeout: c_int) -> c_int;
    fn read(fd: c_int, buf: *mut c_void, n: usize) -> isize;
    fn close(fd: c_int) -> c_int;
    fn syscall(n: c_long, ...) -> c_long;
    fn kill(pid: c_int, sig: c_int) -> c_int;
    fn getppid() -> c_int;
    fn sigemptyset(set: *mut SigSet) -> c_int;
    fn sigaddset(set: *mut SigSet, sig: c_int) -> c_int;
    fn sigprocmask(how: c_int, set: *const SigSet, old: *mut SigSet) -> c_int;
    fn signalfd(fd: c_int, mask: *const SigSet, flags: c_int) -> c_int;
}

const O_CLOEXEC: c_int = 0o2000000;
const O_NONBLOCK: c_int = 0o4000;
const POLLIN: i16 = 1;
const SIG_BLOCK: c_int = 0;
const SIG_UNBLOCK: c_int = 1;
const SIGINT: c_int = 2;
const SIGTERM: c_int = 15;
const SYS_PIDFD_OPEN: c_long = 434;

pub const IN_MODIFY: u32 = 0x2;
pub const IN_ATTRIB: u32 = 0x4;
pub const IN_CLOSE_WRITE: u32 = 0x8;
pub const IN_MOVED_TO: u32 = 0x80;
pub const IN_CREATE: u32 = 0x100;
/// A file in the folder was unlinked. A store's last connection unlinks its
/// log when it closes, and a watch that missed that woke on nothing.
pub const IN_DELETE: u32 = 0x200;
/// A file in the folder was renamed away.
pub const IN_MOVED_FROM: u32 = 0x40;

/// An owned file descriptor, closed on drop.
pub struct Fd(pub c_int);

impl Drop for Fd {
    fn drop(&mut self) {
        // SAFETY: we own the descriptor.
        unsafe { close(self.0) };
    }
}

impl Fd {
    /// Reads and discards whatever is waiting (inotify events, a signal).
    pub fn drain(&self) {
        let mut buf = [0u8; 4096];
        // SAFETY: the buffer is ours and its length is passed.
        while unsafe { read(self.0, buf.as_mut_ptr().cast(), buf.len()) } > 0 {}
    }
}

/// An inotify instance watching each of `dirs` for writes and new files.
pub fn inotify(dirs: &[&Path]) -> io::Result<Fd> {
    // SAFETY: plain syscall wrappers; the path is a valid C string.
    let fd = unsafe { inotify_init1(O_CLOEXEC | O_NONBLOCK) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let fd = Fd(fd);
    for d in dirs {
        let c = CString::new(d.as_os_str().as_bytes()).map_err(io::Error::other)?;
        let mask = IN_MODIFY
            | IN_ATTRIB
            | IN_CLOSE_WRITE
            | IN_MOVED_FROM
            | IN_MOVED_TO
            | IN_CREATE
            | IN_DELETE;
        if unsafe { inotify_add_watch(fd.0, c.as_ptr(), mask) } < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(fd)
}

/// What following a parent process found.
pub enum Parent {
    /// Readable when the process exits.
    Fd(Fd),
    /// Already gone.
    Gone,
    /// No pidfd on this kernel: ask with kill(pid, 0).
    Poll(i32),
}

pub fn follow(pid: i32) -> Parent {
    // SAFETY: pidfd_open(pid, 0).
    let fd = unsafe { syscall(SYS_PIDFD_OPEN, pid as c_long, 0 as c_long) };
    if fd >= 0 {
        return Parent::Fd(Fd(fd as c_int));
    }
    match io::Error::last_os_error().raw_os_error() {
        Some(3) => Parent::Gone, // ESRCH
        _ if alive(pid) => Parent::Poll(pid),
        _ => Parent::Gone,
    }
}

pub fn alive(pid: i32) -> bool {
    // SAFETY: signal 0 only checks existence.
    pid > 0
        && (unsafe { kill(pid, 0) } == 0 || io::Error::last_os_error().raw_os_error() == Some(1))
}

/// SIGKILL to the process group `pgid` leads.
pub fn kill_group(pgid: i32) {
    if pgid > 1 {
        // SAFETY: a negative pid names the group.
        unsafe { kill(-pgid, 9) };
    }
}

/// The id of the moment this process started, 100 ms earlier for the grain of the
/// clock: an epoch-nanosecond id, as a mail id is. From the start time in
/// /proc/self/stat (clock ticks since boot, USER_HZ 100 on Linux) and the uptime,
/// paired with the wall clock now. None where /proc does not say.
pub fn process_start_id() -> Option<String> {
    let stat = std::fs::read_to_string("/proc/self/stat").ok()?;
    // The fields after the command name: field 22, starttime, is index 19.
    let ticks: f64 = stat
        .rsplit_once(')')?
        .1
        .split_whitespace()
        .nth(19)?
        .parse()
        .ok()?;
    let up: f64 = std::fs::read_to_string("/proc/uptime")
        .ok()?
        .split_whitespace()
        .next()?
        .parse()
        .ok()?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_nanos() as f64;
    let start = now - (up - ticks / 100.0) * 1e9 - 100e6;
    (start > 0.0).then(|| format!("{:019}", start as u128))
}

pub fn parent_pid() -> i32 {
    // SAFETY: no arguments.
    unsafe { getppid() }
}

fn int_term() -> SigSet {
    let mut s = SigSet([0; 16]);
    // SAFETY: `s` is a sigset_t-sized buffer.
    unsafe {
        sigemptyset(&mut s);
        sigaddset(&mut s, SIGINT);
        sigaddset(&mut s, SIGTERM);
    }
    s
}

/// Blocks INT and TERM and returns a descriptor that becomes readable when
/// one arrives, so a waiter ends with the shell's `exit 130`.
pub fn signals() -> io::Result<Fd> {
    let s = int_term();
    // SAFETY: valid sigset; single-threaded program.
    unsafe {
        if sigprocmask(SIG_BLOCK, &s, std::ptr::null_mut()) != 0 {
            return Err(io::Error::last_os_error());
        }
        let fd = signalfd(-1, &s, O_CLOEXEC | O_NONBLOCK);
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Fd(fd))
    }
}

/// Waits until one of `fds` is readable or `timeout_ms` passes (-1:
/// forever). Returns which were readable.
pub fn wait_readable(fds: &[c_int], timeout_ms: i32) -> Vec<bool> {
    let mut p: Vec<PollFd> = fds
        .iter()
        .map(|&fd| PollFd {
            fd,
            events: POLLIN,
            revents: 0,
        })
        .collect();
    // SAFETY: the array and its length are ours.
    let n = unsafe { poll(p.as_mut_ptr(), p.len() as c_ulong, timeout_ms) };
    if n <= 0 {
        return vec![false; fds.len()];
    }
    p.iter().map(|x| x.revents != 0).collect()
}

/// A command whose child starts with INT and TERM unblocked again.
pub fn command(prog: impl AsRef<std::ffi::OsStr>) -> Command {
    let mut c = Command::new(prog);
    // SAFETY: only async-signal-safe calls between fork and exec.
    unsafe {
        c.pre_exec(|| {
            let s = int_term();
            sigprocmask(SIG_UNBLOCK, &s, std::ptr::null_mut());
            Ok(())
        });
    }
    c
}

/// Is `name` an executable on PATH (`command -v`)?
pub fn have(name: &str) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::env::var_os("PATH").is_some_and(|p| {
        std::env::split_paths(&p).any(|d| {
            let f = d.join(name);
            f.metadata()
                .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        })
    })
}

/// Writes to stdout and flushes. A closed pipe ends the process as SIGPIPE
/// ends a shell (141).
pub fn out(b: &[u8]) {
    let mut o = io::stdout().lock();
    if o.write_all(b).and_then(|_| o.flush()).is_err() {
        std::process::exit(141);
    }
}

pub fn err(b: &[u8]) {
    let _ = io::stderr().lock().write_all(b);
}
