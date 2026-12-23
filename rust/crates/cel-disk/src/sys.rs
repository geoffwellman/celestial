//! What the controller observes about the machine: available bytes, the two
//! clocks, its own identity and file status. The real implementation is
//! [`RealSys`]; tests substitute single observations, as the Python tests
//! patched `free`, `time.time`, `time.monotonic`, `os.getuid` and `os.fstat`.

use std::ffi::{CStr, CString};
use std::io;
use std::os::fd::RawFd;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

/// The fields a bounded read compares before and after reading.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stat {
    pub dev: u64,
    pub ino: u64,
    pub mode: u32,
    pub uid: u32,
    pub gid: u32,
    pub nlink: u64,
    pub size: i64,
    pub mtime_ns: i128,
    pub ctime_ns: i128,
}

impl Stat {
    fn from_raw(s: &libc::stat) -> Stat {
        Stat {
            dev: s.st_dev,
            ino: s.st_ino,
            mode: s.st_mode,
            uid: s.st_uid,
            gid: s.st_gid,
            nlink: s.st_nlink,
            size: s.st_size,
            mtime_ns: i128::from(s.st_mtime) * 1_000_000_000 + i128::from(s.st_mtime_nsec),
            ctime_ns: i128::from(s.st_ctime) * 1_000_000_000 + i128::from(s.st_ctime_nsec),
        }
    }
    pub fn is_reg(&self) -> bool {
        self.mode & libc::S_IFMT == libc::S_IFREG
    }
}

pub trait Sys {
    /// Bytes available to this user on `/`: `f_bavail * f_frsize`.
    fn free(&self) -> io::Result<i64> {
        statvfs_available(Path::new("/"))
    }
    /// `time.time()`.
    fn wall(&self) -> f64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0.0, |d| d.as_secs_f64())
    }
    /// `time.monotonic()`.
    fn mono(&self) -> f64 {
        let mut ts = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        // SAFETY: ts is a valid out-pointer.
        unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut ts) };
        ts.tv_sec as f64 + ts.tv_nsec as f64 / 1e9
    }
    fn uid(&self) -> u32 {
        // SAFETY: getuid cannot fail.
        unsafe { libc::getuid() }
    }
    fn gid(&self) -> u32 {
        // SAFETY: getgid cannot fail.
        unsafe { libc::getgid() }
    }
    fn fstat(&self, fd: RawFd) -> io::Result<Stat> {
        let mut s = std::mem::MaybeUninit::<libc::stat>::uninit();
        // SAFETY: s is a valid out-pointer; fd is the caller's open descriptor.
        if unsafe { libc::fstat(fd, s.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: fstat succeeded and filled s.
        Ok(Stat::from_raw(unsafe { &s.assume_init() }))
    }
    /// The entry `name` in `dir`, not following a symlink.
    fn fstatat(&self, dir: RawFd, name: &CStr) -> io::Result<Stat> {
        let mut s = std::mem::MaybeUninit::<libc::stat>::uninit();
        // SAFETY: valid pointers; dir is the caller's open directory.
        if unsafe {
            libc::fstatat(
                dir,
                name.as_ptr(),
                s.as_mut_ptr(),
                libc::AT_SYMLINK_NOFOLLOW,
            )
        } != 0
        {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: fstatat succeeded and filled s.
        Ok(Stat::from_raw(unsafe { &s.assume_init() }))
    }
    /// The newest `max` bytes of `path` as text (its first, partial line
    /// dropped when the read starts inside the file). Never the whole file.
    fn read_tail(&self, path: &Path, max: u64) -> io::Result<String> {
        use std::io::{Read, Seek, SeekFrom};
        let mut f = std::fs::File::open(path)?;
        let from = f.metadata()?.len().saturating_sub(max);
        f.seek(SeekFrom::Start(from))?;
        let mut buf = Vec::new();
        f.take(max).read_to_end(&mut buf)?;
        let mut text = String::from_utf8_lossy(&buf).into_owned();
        if from > 0 {
            if let Some(i) = text.find('\n') {
                text.drain(..=i);
            }
        }
        Ok(text)
    }
    /// Called as a child command starts and as it ends.
    fn command_event(&self, _argv: &[String], _started: bool) {}
}

pub struct RealSys;

impl Sys for RealSys {}

fn statvfs_available(path: &Path) -> io::Result<i64> {
    use std::os::unix::ffi::OsStrExt;
    let c = CString::new(path.as_os_str().as_bytes())
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
    let mut s = std::mem::MaybeUninit::<libc::statvfs>::uninit();
    // SAFETY: valid pointers.
    if unsafe { libc::statvfs(c.as_ptr(), s.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: statvfs succeeded and filled s.
    let s = unsafe { s.assume_init() };
    Ok((s.f_bavail as i64).saturating_mul(s.f_frsize as i64))
}
