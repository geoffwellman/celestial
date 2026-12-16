//! The local terminal for `cel sandbox attach`: raw mode while attached
//! (restored when dropped), its size, and the sandbox's output copied to it.
//! Declared directly against the C library, which std already links.

use std::ffi::{c_int, c_ulong};
use std::sync::atomic::{AtomicI32, AtomicU32, Ordering};

/// Room for the C library's `struct termios` (60 bytes on Linux), opaque.
#[repr(C)]
#[derive(Clone, Copy)]
struct Termios([u32; 16]);

/// `struct winsize`.
#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq)]
pub struct Size {
    pub rows: u16,
    pub cols: u16,
    xpixel: u16,
    ypixel: u16,
}

extern "C" {
    fn isatty(fd: c_int) -> c_int;
    fn tcgetattr(fd: c_int, t: *mut Termios) -> c_int;
    fn tcsetattr(fd: c_int, act: c_int, t: *const Termios) -> c_int;
    fn cfmakeraw(t: *mut Termios);
    fn ioctl(fd: c_int, req: c_ulong, ...) -> c_int;
}

const TCSANOW: c_int = 0;
const TIOCGWINSZ: c_ulong = 0x5413;

pub fn is_tty(fd: c_int) -> bool {
    // SAFETY: isatty only inspects the descriptor.
    unsafe { isatty(fd) == 1 }
}

/// The terminal settings before raw mode, in words a signal handler can read,
/// and the descriptor they restore to: -1 while none are kept. Only the
/// outermost raw mode keeps them: under a standing window the local-docker
/// attach puts descriptor 0 (by then the window's pty) in raw mode again, in
/// this same process, and that must not replace the owner's terminal here.
static SAVED: [AtomicU32; 16] = [const { AtomicU32::new(0) }; 16];
static SAVED_FD: AtomicI32 = AtomicI32::new(-1);

/// A terminal as it was, put back when dropped.
pub struct Raw {
    saved: Option<Termios>,
    fd: c_int,
    /// Whether this one keeps SAVED (the outermost), and so clears it.
    keeps: bool,
}

impl Drop for Raw {
    fn drop(&mut self) {
        if let Some(t) = &self.saved {
            // SAFETY: a termios read from this descriptor.
            unsafe { tcsetattr(self.fd, TCSANOW, t) };
            if self.keeps {
                SAVED_FD.store(-1, Ordering::SeqCst);
            }
        }
    }
}

/// Puts stdin's terminal in raw mode, when it is one.
pub fn raw() -> Raw {
    raw_on(0)
}

/// Puts the terminal `fd` is in raw mode, when it is one.
pub(crate) fn raw_on(fd: c_int) -> Raw {
    let none = Raw {
        saved: None,
        fd,
        keeps: false,
    };
    if !is_tty(fd) {
        return none;
    }
    let mut t = Termios([0; 16]);
    // SAFETY: `t` is at least as large as the C struct.
    if unsafe { tcgetattr(fd, &mut t) } != 0 {
        return none;
    }
    let saved = t;
    // SAFETY: as above.
    unsafe {
        cfmakeraw(&mut t);
        if tcsetattr(fd, TCSANOW, &t) != 0 {
            return none;
        }
    }
    let keeps = SAVED_FD.load(Ordering::SeqCst) < 0;
    if keeps {
        for (word, s) in SAVED.iter().zip(saved.0) {
            word.store(s, Ordering::SeqCst);
        }
        SAVED_FD.store(fd, Ordering::SeqCst);
    }
    Raw {
        saved: Some(saved),
        fd,
        keeps,
    }
}

/// The descriptor a signal would restore the saved settings to (-1: none), and
/// a terminal's settings, for tests.
#[cfg(test)]
pub(crate) fn saved_fd() -> c_int {
    SAVED_FD.load(Ordering::SeqCst)
}
#[cfg(test)]
pub(crate) fn settings_of(fd: c_int) -> Option<[u32; 16]> {
    let mut t = Termios([0; 16]);
    // SAFETY: `t` is at least as large as the C struct.
    (unsafe { tcgetattr(fd, &mut t) } == 0).then_some(t.0)
}

/// Names the descriptor that a signal restores the saved settings to, once the
/// caller has moved descriptor 0 away from the owner's terminal. Nothing when no
/// raw mode is in force.
pub fn restore_on(fd: c_int) {
    if SAVED_FD.load(Ordering::SeqCst) >= 0 {
        SAVED_FD.store(fd, Ordering::SeqCst);
    }
}

/// Puts the saved settings back. For a signal handler: only async-signal-safe
/// calls, and nothing when no settings are kept.
pub fn restore_at_signal() {
    let fd = SAVED_FD.load(Ordering::SeqCst);
    if fd < 0 {
        return;
    }
    let mut t = Termios([0; 16]);
    for (word, s) in t.0.iter_mut().zip(SAVED.iter()) {
        *word = s.load(Ordering::SeqCst);
    }
    // SAFETY: a termios written from the words saved from this terminal.
    unsafe { tcsetattr(fd, TCSANOW, &t) };
}

/// stdout's terminal size, when it is a terminal.
pub fn size() -> Option<Size> {
    size_of(1)
}

/// The size of the terminal `fd` is, when it is one.
pub fn size_of(fd: c_int) -> Option<Size> {
    let mut s = Size::default();
    // SAFETY: TIOCGWINSZ writes one `struct winsize`.
    let rc = unsafe { ioctl(fd, TIOCGWINSZ, &mut s as *mut Size) };
    (rc == 0 && s.rows > 0 && s.cols > 0).then_some(s)
}

/// Copies the terminal settings of `from` onto `to`; nothing when `from` is not a terminal.
pub fn copy_settings(from: c_int, to: c_int) {
    let mut t = Termios([0; 16]);
    // SAFETY: `t` is at least as large as the C struct.
    if unsafe { tcgetattr(from, &mut t) } == 0 {
        // SAFETY: a termios read from `from`.
        unsafe { tcsetattr(to, TCSANOW, &t) };
    }
}

/// What the sandbox's program writes reaches this terminal byte for byte,
/// as a local agent's pane would: an agent in a sandbox is treated like one
/// on the host. Each read is flushed at once, so the terminal keeps up.
pub async fn pass_through<R, W>(mut from: R, mut to: W)
where
    R: tokio::io::AsyncRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut buf = vec![0u8; 16 << 10];
    while let Ok(n) = from.read(&mut buf).await {
        if n == 0 || to.write_all(&buf[..n]).await.is_err() {
            break;
        }
        let _ = to.flush().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn the_sandbox_output_reaches_the_terminal_unchanged() {
        // Every kind of sequence a terminal is sent: titles, clipboard,
        // links, DCS, 8-bit C1, queries, colour, cursor, UTF-8, raw bytes.
        let mut sent = b"hi \x1b]52;c;cGF5bG9hZA==\x07\x1b]0;title\x07\x1b]8;;https://x\x1b\\link\x1b]8;;\x1b\\\x1bP+q544e\x1b\\\x9d2;t\x9c\x1b[6n\x1b[c\x1b[1;31mred\x1b[0m\x1b[2J\x1b[H\xc3\xa9\r\nend".to_vec();
        sent.extend((0..=255u8).cycle().take(40_000));
        let (mut w, r) = tokio::io::duplex(1024);
        let feed = sent.clone();
        let writer = tokio::spawn(async move {
            use tokio::io::AsyncWriteExt;
            for piece in feed.chunks(7) {
                w.write_all(piece).await.unwrap();
            }
        });
        let mut got = Vec::new();
        let copy = pass_through(r, &mut got);
        let (_, done) = tokio::join!(copy, writer);
        done.unwrap();
        assert_eq!(got, sent);
    }
}
