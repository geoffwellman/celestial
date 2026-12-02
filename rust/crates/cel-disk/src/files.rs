//! File reads and writes with the Python controller's guarantees: fsynced
//! atomic replacement, capped JSON reads, owner-only executables and their
//! digests, and the bounded, race-checked metadata read.

use crate::pyjson;
use crate::sys::{Stat, Sys};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::ffi::{CStr, CString};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};

/// Python's `str(OSError)`: `[Errno N] strerror: 'filename'`.
pub fn oserr(e: &io::Error, filename: &str) -> String {
    match e.raw_os_error() {
        Some(n) => {
            // SAFETY: strerror returns a valid C string for any errno.
            let text = unsafe { CStr::from_ptr(libc::strerror(n)) }.to_string_lossy();
            format!("[Errno {n}] {text}: {}", py_repr(filename))
        }
        None => e.to_string(),
    }
}

pub fn py_repr(s: &str) -> String {
    if s.contains('\'') && !s.contains('"') {
        format!("\"{s}\"")
    } else {
        format!("'{}'", s.replace('\'', "\\'"))
    }
}

pub fn display(p: &Path) -> String {
    p.to_string_lossy().into_owned()
}

/// `str(Path(value))`: repeated and trailing slashes and `.` components
/// collapse; exactly two leading slashes are kept.
pub fn normalize(value: &str) -> String {
    let lead = if value.starts_with("//") && !value.starts_with("///") {
        "//"
    } else if value.starts_with('/') {
        "/"
    } else {
        ""
    };
    let parts: Vec<&str> = value
        .split('/')
        .filter(|p| !p.is_empty() && *p != ".")
        .collect();
    let joined = parts.join("/");
    if lead.is_empty() && joined.is_empty() {
        ".".into()
    } else {
        format!("{lead}{joined}")
    }
}

/// `Path(value).parent` of a normalized path.
pub fn parent(normalized: &str) -> String {
    match normalized.rfind('/') {
        Some(0) => "/".into(),
        Some(i) if normalized[..i].chars().all(|c| c == '/') => normalized[..=i].into(),
        Some(i) => normalized[..i].into(),
        None => ".".into(),
    }
}

pub fn name(normalized: &str) -> &str {
    normalized.rsplit('/').next().unwrap_or("")
}

/// Reads at most `cap + 1` bytes of `path` (following symlinks).
pub fn read_capped(path: &Path, cap: u64) -> io::Result<Vec<u8>> {
    let mut data = Vec::new();
    File::open(path)?.take(cap + 1).read_to_end(&mut data)?;
    Ok(data)
}

/// Why a JSON read failed: a missing file is distinguishable.
pub enum ReadError {
    Missing(String),
    Other(String),
}

impl ReadError {
    pub fn message(self) -> String {
        match self {
            ReadError::Missing(m) | ReadError::Other(m) => m,
        }
    }
}

/// `read_json(path, cap)`.
pub fn read_json(path: &Path, cap: u64) -> Result<Value, ReadError> {
    let data = read_capped(path, cap).map_err(|e| {
        let m = oserr(&e, &display(path));
        if e.kind() == io::ErrorKind::NotFound {
            ReadError::Missing(m)
        } else {
            ReadError::Other(m)
        }
    })?;
    if data.len() as u64 > cap {
        return Err(ReadError::Other("JSON exceeds size limit".into()));
    }
    pyjson::loads(&data).map_err(ReadError::Other)
}

fn random_suffix() -> String {
    const CHARS: &[u8] = b"abcdefghijklmnopqrstuvwxyz0123456789_";
    let mut bytes = [0u8; 8];
    // SAFETY: bytes is a valid buffer of its length.
    let n = unsafe { libc::getrandom(bytes.as_mut_ptr().cast(), bytes.len(), 0) };
    if n != bytes.len() as isize {
        let seed = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos()) as u64
            ^ u64::from(std::process::id()).rotate_left(32);
        bytes = seed.to_le_bytes();
    }
    bytes
        .iter()
        .map(|b| CHARS[*b as usize % CHARS.len()] as char)
        .collect()
}

fn fsync_dir(dir: &Path) -> io::Result<()> {
    File::open(dir)?.sync_all()
}

/// `atomic(path, value)`: a private temporary beside `path`, fsynced, renamed
/// over it, then the folder fsynced.
pub fn atomic(path: &Path, value: &Value) -> io::Result<()> {
    let dir = path.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(dir)?;
    let base = path.file_name().map(|n| n.to_string_lossy().into_owned());
    let base = base.unwrap_or_default();
    let (tmp, mut file) = loop {
        let tmp = dir.join(format!("{base}.{}", random_suffix()));
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
        {
            Ok(f) => break (tmp, f),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    };
    let result = (|| {
        file.write_all(pyjson::dumps(value).as_bytes())?;
        file.write_all(b"\n")?;
        file.flush()?;
        file.sync_all()?;
        fs::rename(&tmp, path)?;
        fsync_dir(dir)
    })();
    if tmp.exists() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

/// One fsynced line appended to `path`.
pub fn append_line(path: &Path, line: &str) -> io::Result<()> {
    let mut f = OpenOptions::new().append(true).create(true).open(path)?;
    f.write_all(line.as_bytes())?;
    f.write_all(b"\n")?;
    f.flush()?;
    f.sync_all()
}

pub fn sha256_hex(data: &[u8]) -> String {
    hex(&Sha256::digest(data))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// `executable_digest(path)`: SHA256 of an owner-owned regular file.
pub fn executable_digest(path: &Path, uid: u32) -> Result<String, String> {
    let meta = fs::symlink_metadata(path).map_err(|e| oserr(&e, &display(path)))?;
    if !meta.file_type().is_file() || meta.uid() != uid {
        return Err("CLI source must be an owner-owned regular file".into());
    }
    let data = fs::read(path).map_err(|e| oserr(&e, &display(path)))?;
    Ok(sha256_hex(&data))
}

/// Relative paths with their bytes, in digest order.
pub type RuntimeFiles = Vec<(String, Vec<u8>)>;

/// `runtime_files(cel)`: `bin/cel` and the sorted `lib/*.sh` beside it, with
/// the digest binding each relative path, length and content.
pub fn runtime_files(cel: &Path, uid: u32) -> Result<(RuntimeFiles, String), String> {
    let root = cel
        .parent()
        .and_then(Path::parent)
        .unwrap_or(Path::new(""))
        .to_path_buf();
    let lib = root.join("lib");
    let mut libs: Vec<PathBuf> = match fs::read_dir(&lib) {
        Ok(entries) => entries
            .filter_map(Result::ok)
            .map(|e| e.path())
            .filter(|p| {
                p.file_name()
                    .is_some_and(|n| n.as_bytes().ends_with(b".sh"))
            })
            .collect(),
        Err(_) => Vec::new(),
    };
    libs.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
    let is_bin_cel = cel.file_name().is_some_and(|n| n == "cel")
        && cel
            .parent()
            .and_then(Path::file_name)
            .is_some_and(|n| n == "bin");
    let complete = ["box.sh", "common.sh", "run.sh"]
        .iter()
        .all(|n| lib.join(n).is_file());
    if !is_bin_cel || !complete {
        return Err("Docker adapter needs a complete bin/cel and lib shell deployment".into());
    }
    let mut files = Vec::new();
    let mut digest = Sha256::new();
    for path in std::iter::once(root.join("bin/cel")).chain(libs) {
        executable_digest(&path, uid)?;
        let relative = display(path.strip_prefix(&root).unwrap_or(&path));
        let data = fs::read(&path).map_err(|e| oserr(&e, &display(&path)))?;
        digest.update(relative.as_bytes());
        digest.update(b"\0");
        digest.update(data.len().to_string().as_bytes());
        digest.update(b"\0");
        digest.update(&data);
        files.push((relative, data));
    }
    Ok((files, hex(&digest.finalize())))
}

/// A new private folder `<parent>/<prefix>XXXXXXXX`.
pub fn temp_dir(parent: &Path, prefix: &str) -> io::Result<PathBuf> {
    use std::os::unix::fs::DirBuilderExt;
    loop {
        let dir = parent.join(format!("{prefix}{}", random_suffix()));
        match fs::DirBuilder::new().mode(0o700).create(&dir) {
            Ok(()) => return Ok(dir),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
}

fn open_at(dir: Option<&OwnedFd>, name: &str, flags: libc::c_int) -> Result<OwnedFd, String> {
    let c = CString::new(name).map_err(|_| "embedded null byte".to_string())?;
    // SAFETY: c is a valid C string; dir, when given, is an open directory.
    let fd = unsafe {
        match dir {
            Some(d) => libc::openat(d.as_raw_fd(), c.as_ptr(), flags | libc::O_CLOEXEC),
            None => libc::open(c.as_ptr(), flags | libc::O_CLOEXEC),
        }
    };
    if fd < 0 {
        return Err(oserr(&io::Error::last_os_error(), name));
    }
    // SAFETY: fd was just opened and is owned here alone.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn identity(s: &Stat) -> (u64, u64, u32, u32, u32, u64, i64, i128, i128) {
    (
        s.dev, s.ino, s.mode, s.uid, s.gid, s.nlink, s.size, s.mtime_ns, s.ctime_ns,
    )
}

/// `owned_read(home, relative, cap, git_metadata=...)`: walks `relative`
/// below `home` through owner-owned, nonsymlink folders and reads a stable,
/// owned, nonsymlink regular file of at most `cap` bytes. Only Git metadata
/// may be writable by the user's primary group.
pub fn owned_read(
    sys: &dyn Sys,
    home: &Path,
    relative: &str,
    cap: u64,
    git_metadata: bool,
) -> Result<Vec<u8>, String> {
    let rel = Path::new(relative);
    let mut parts = Vec::new();
    for c in rel.components() {
        match c {
            Component::Normal(p) => parts.push(p.to_string_lossy().into_owned()),
            Component::CurDir => {}
            _ => return Err("invalid metadata path".into()),
        }
    }
    if parts.is_empty() || rel.is_absolute() {
        return Err("invalid metadata path".into());
    }
    let dir_flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW;
    let fstat = |fd: &OwnedFd| {
        sys.fstat(fd.as_raw_fd())
            .map_err(|e| oserr(&e, &fd.as_raw_fd().to_string()))
    };
    let mut directory = open_at(None, &display(home), dir_flags)?;
    let (last, walk) = parts.split_last().expect("nonempty");
    for part in walk {
        if fstat(&directory)?.uid != sys.uid() {
            return Err("metadata directory is not owner owned".into());
        }
        directory = open_at(Some(&directory), part, dir_flags)?;
    }
    if fstat(&directory)?.uid != sys.uid() {
        return Err("metadata directory is not owner owned".into());
    }
    let fd = open_at(
        Some(&directory),
        last,
        libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK,
    )?;
    let s = fstat(&fd)?;
    let group_write_allowed = git_metadata && s.gid == sys.gid();
    if !s.is_reg()
        || s.uid != sys.uid()
        || s.mode & 0o002 != 0
        || (s.mode & 0o020 != 0 && !group_write_allowed)
    {
        return Err(
            "metadata must be an owned nonsymlink regular file with safe write permissions".into(),
        );
    }
    if s.size as u64 > cap {
        return Err("metadata exceeds size limit".into());
    }
    let mut data = Vec::new();
    File::from(fd.try_clone().map_err(|e| oserr(&e, last))?)
        .take(cap + 1)
        .read_to_end(&mut data)
        .map_err(|e| oserr(&e, last))?;
    if data.len() as u64 > cap {
        return Err("metadata exceeds size limit".into());
    }
    let name = CString::new(last.as_str()).map_err(|_| "embedded null byte".to_string())?;
    let entry = sys
        .fstatat(directory.as_raw_fd(), &name)
        .map_err(|e| oserr(&e, last))?;
    if data.len() as i64 != s.size
        || identity(&s) != identity(&fstat(&fd)?)
        || identity(&s) != identity(&entry)
    {
        return Err("metadata changed during bounded read".into());
    }
    Ok(data)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_matches_pathlib() {
        assert_eq!(normalize("/a//b/./c/"), "/a/b/c");
        assert_eq!(normalize("//a/b"), "//a/b");
        assert_eq!(normalize("///a"), "/a");
        assert_eq!(normalize("a/../b"), "a/../b");
        assert_eq!(normalize(""), ".");
        assert_eq!(parent("/a/b"), "/a");
        assert_eq!(parent("/a"), "/");
        assert_eq!(parent("a"), ".");
    }

    #[test]
    fn oserr_reads_like_python() {
        let e = io::Error::from_raw_os_error(2);
        assert_eq!(
            oserr(&e, "/x/y"),
            "[Errno 2] No such file or directory: '/x/y'"
        );
    }
}
