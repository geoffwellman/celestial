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

/// What reaches this terminal from one in a sandbox: the sandbox's program
/// is not trusted, and a terminal acts on some of what it is sent. Kept:
/// text (UTF-8 passes whole), C0 controls, and ESC sequences that draw (CSI
/// cursor, erase, SGR colour). Dropped: every OSC (title, clipboard
/// read/write, hyperlinks...), DCS, SOS, PM and APC string, every 8-bit C1
/// control, and the CSI queries that make a terminal answer (DA `c`, DSR
/// `n`, window reports `t`, mode reports `$p`). A sequence split across reads
/// is followed across them; one longer than SEQ_MAX is dropped whole.
#[derive(Debug, Default)]
pub struct Sanitize {
    state: St,
    seq: Vec<u8>,
    /// UTF-8 continuation bytes still owed by the character being passed.
    owed: u8,
}

#[derive(Debug, Default, Clone, Copy, PartialEq)]
enum St {
    #[default]
    Ground,
    Esc,
    Csi,
    /// Inside an OSC/DCS/SOS/PM/APC string; `true` after an ESC in it.
    Str(bool),
}

const SEQ_MAX: usize = 256;

impl Sanitize {
    pub fn feed(&mut self, input: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(input.len());
        for &b in input {
            match self.state {
                St::Ground => {
                    if self.owed > 0 && (0x80..0xc0).contains(&b) {
                        self.owed -= 1;
                        out.push(b);
                        continue;
                    }
                    self.owed = 0;
                    match b {
                        0x1b => self.state = St::Esc,
                        0x9b => {
                            self.seq.clear();
                            self.state = St::Csi;
                        }
                        0x90 | 0x98 | 0x9d | 0x9e | 0x9f => self.state = St::Str(false),
                        0x80..=0x9f => {}
                        0xc2..=0xdf => {
                            self.owed = 1;
                            out.push(b);
                        }
                        0xe0..=0xef => {
                            self.owed = 2;
                            out.push(b);
                        }
                        0xf0..=0xf4 => {
                            self.owed = 3;
                            out.push(b);
                        }
                        _ => out.push(b),
                    }
                }
                St::Esc => match b {
                    b'[' => {
                        self.seq.clear();
                        self.seq.extend_from_slice(b"\x1b[");
                        self.state = St::Csi;
                    }
                    b']' | b'P' | b'X' | b'^' | b'_' => self.state = St::Str(false),
                    0x1b => {}
                    _ => {
                        out.extend_from_slice(&[0x1b, b]);
                        self.state = St::Ground;
                    }
                },
                St::Csi => {
                    if self.seq.is_empty() {
                        // an 8-bit CSI: never passed on
                        self.seq.extend_from_slice(b"\x1b[");
                        self.seq.push(0);
                    }
                    match b {
                        0x20..=0x3f => {
                            self.seq.push(b);
                            if self.seq.len() > SEQ_MAX {
                                self.seq.clear();
                                self.state = St::Ground;
                            }
                        }
                        0x40..=0x7e => {
                            let query = matches!(b, b'c' | b'n' | b't')
                                || (b == b'p' && self.seq.contains(&b'$'))
                                || self.seq.contains(&0);
                            if !query {
                                out.extend_from_slice(&self.seq);
                                out.push(b);
                            }
                            self.seq.clear();
                            self.state = St::Ground;
                        }
                        _ => {
                            // anything else ends the sequence, which is dropped
                            self.seq.clear();
                            self.state = St::Ground;
                            if b < 0x20 && b != 0x1b {
                                out.push(b);
                            } else if b == 0x1b {
                                self.state = St::Esc;
                            }
                        }
                    }
                }
                St::Str(esc) => match b {
                    0x07 | 0x9c => self.state = St::Ground,
                    b'\\' if esc => self.state = St::Ground,
                    0x1b => self.state = St::Str(true),
                    _ => self.state = St::Str(false),
                },
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const HOSTILE: &[u8] = b"hi \x1b]52;c;cGF5bG9hZA==\x07\x1b]52;c;?\x1b\\\x1b]0;owned title\x07\x1b]8;;http://x\x1b\\link\x1bP+q544e\x1b\\\x9d2;t\x9c\x9b6n\x1b[6n\x1b[c\x1b[>0c\x1b[14t\x1b[?1$p\xc3\xa9 \x1b[1;31mred\x1b[0m\x1b[2J\x1b[H\r\nend";
    const SAFE: &[u8] = b"hi link\xc3\xa9 \x1b[1;31mred\x1b[0m\x1b[2J\x1b[H\r\nend";

    #[test]
    fn only_drawing_reaches_the_terminal() {
        assert_eq!(Sanitize::default().feed(HOSTILE), SAFE);
    }

    #[test]
    fn a_sequence_split_across_reads_is_still_caught() {
        for cut in 0..HOSTILE.len() {
            let mut s = Sanitize::default();
            let mut out = s.feed(&HOSTILE[..cut]);
            out.extend(s.feed(&HOSTILE[cut..]));
            assert_eq!(out, SAFE, "cut at {cut}");
        }
        let mut s = Sanitize::default();
        let out: Vec<u8> = HOSTILE.iter().flat_map(|b| s.feed(&[*b])).collect();
        assert_eq!(out, SAFE);
    }
}
