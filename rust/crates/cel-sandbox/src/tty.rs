//! The local terminal for `cel sandbox attach`: raw mode while attached
//! (restored when dropped) and its size. Declared directly against the C
//! library, which std already links.

use std::ffi::{c_int, c_ulong};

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

/// The terminal as it was, put back when dropped.
pub struct Raw(Option<Termios>);

impl Drop for Raw {
    fn drop(&mut self) {
        if let Some(t) = &self.0 {
            // SAFETY: a termios read from this descriptor.
            unsafe { tcsetattr(0, TCSANOW, t) };
        }
    }
}

/// Puts stdin's terminal in raw mode, when it is one.
pub fn raw() -> Raw {
    if !is_tty(0) {
        return Raw(None);
    }
    let mut t = Termios([0; 16]);
    // SAFETY: `t` is at least as large as the C struct.
    if unsafe { tcgetattr(0, &mut t) } != 0 {
        return Raw(None);
    }
    let saved = t;
    // SAFETY: as above.
    unsafe {
        cfmakeraw(&mut t);
        if tcsetattr(0, TCSANOW, &t) != 0 {
            return Raw(None);
        }
    }
    Raw(Some(saved))
}

/// stdout's terminal size, when it is a terminal.
pub fn size() -> Option<Size> {
    let mut s = Size::default();
    // SAFETY: TIOCGWINSZ writes one `struct winsize`.
    let rc = unsafe { ioctl(1, TIOCGWINSZ, &mut s as *mut Size) };
    (rc == 0 && s.rows > 0 && s.cols > 0).then_some(s)
}
