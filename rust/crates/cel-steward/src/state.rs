//! The steward's state file (`_STEWARD_STATE`, lib/steward.sh): one record a
//! line, `<key> <value...>`, rewritten whole by the edits below. The native
//! steps and the bridged bash steps share the file, so every rewrite here is
//! `_steward_state_edit`'s: under a flock on `<file>.lock` (bash's `flock 9`
//! on the same file), the old content in, the new content published through
//! a unique temp file in the same directory and a rename, after sweeping this
//! file's own temps that are over an hour old. A refused edit leaves the file
//! as it was.

use cel_format::time::epoch_secs;
use std::io::Write;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// `_STEWARD_WINDOW`: CEL_STEWARD_WINDOW, else four hours.
pub fn window() -> i64 {
    std::env::var("CEL_STEWARD_WINDOW")
        .ok()
        .filter(|v| !v.is_empty())
        .and_then(|v| v.trim().parse().ok())
        .unwrap_or(14400)
}

/// awk's `$1` and `$2` of a record: blank-separated, leading blanks skipped.
fn fields(line: &str) -> impl Iterator<Item = &str> {
    line.split([' ', '\t']).filter(|f| !f.is_empty())
}
fn key_of(line: &str) -> &str {
    fields(line).next().unwrap_or("")
}

/// awk's `x + 0`: the longest leading number of a field, else 0.
pub fn num(s: &str) -> f64 {
    let t = s.trim_start_matches([' ', '\t']);
    let b = t.as_bytes();
    let mut i = 0;
    if i < b.len() && (b[i] == b'+' || b[i] == b'-') {
        i += 1;
    }
    let digits = i;
    while i < b.len() && b[i].is_ascii_digit() {
        i += 1;
    }
    if i < b.len() && b[i] == b'.' {
        i += 1;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
    }
    if i == digits {
        return 0.0;
    }
    let mut end = i;
    if i < b.len() && (b[i] == b'e' || b[i] == b'E') {
        let mut j = i + 1;
        if j < b.len() && (b[j] == b'+' || b[j] == b'-') {
            j += 1;
        }
        let e0 = j;
        while j < b.len() && b[j].is_ascii_digit() {
            j += 1;
        }
        if j > e0 {
            end = j;
        }
    }
    t[..end].parse().unwrap_or(0.0)
}

/// What an edit does with the old lines: the new lines, or None to refuse
/// (the file is left as it was).
type Edit<'a> = dyn FnOnce(Vec<&str>) -> Option<Vec<String>> + 'a;

pub struct State {
    path: PathBuf,
}

impl State {
    pub fn new(path: PathBuf) -> State {
        State { path }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// `_steward_state_edit <file> <fn>`: true when the edit was published.
    fn edit(&self, f: Box<Edit<'_>>) -> bool {
        let p = &self.path;
        let Some(dir) = p.parent() else { return false };
        if std::fs::create_dir_all(dir).is_err() {
            return false;
        }
        if std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(p)
            .is_err()
        {
            return false;
        }
        let mut lockp = p.as_os_str().to_owned();
        lockp.push(".lock");
        let Ok(lock) = cel_format::lock::open_append(Path::new(&lockp)) else {
            return false;
        };
        if cel_format::lock::lock(&lock).is_err() {
            return false;
        }
        let base = p
            .file_name()
            .map(|b| b.to_string_lossy().into_owned())
            .unwrap_or_default();
        sweep_temps(dir, &base);
        let Ok(old) = std::fs::read(p) else {
            return false;
        };
        let old = String::from_utf8_lossy(&old);
        let mut lines: Vec<&str> = old.split('\n').collect();
        if lines.last() == Some(&"") {
            lines.pop();
        }
        let Some(new) = f(lines) else { return false };
        let mut text = String::new();
        for l in new {
            text.push_str(&l);
            text.push('\n');
        }
        let Some((tmp, mut file)) = mktemp(dir, &base) else {
            return false;
        };
        if let Ok(m) = std::fs::metadata(p) {
            let mode = m.mode() & 0o7777;
            let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(mode));
        }
        if file.write_all(text.as_bytes()).is_err() || std::fs::rename(&tmp, p).is_err() {
            let _ = std::fs::remove_file(&tmp);
            return false;
        }
        true
    }

    /// `_steward_due <key>` under `window`: records now and is true when
    /// the key was not recorded inside the window.
    pub fn due(&self, key: &str, window: i64) -> bool {
        let now = epoch_secs();
        self.edit(Box::new(move |lines| {
            let mut t = 0.0;
            let mut out = Vec::with_capacity(lines.len() + 1);
            for l in lines {
                if key_of(l) == key {
                    t = num(fields(l).nth(1).unwrap_or(""));
                } else {
                    out.push(l.to_string());
                }
            }
            if (now as f64) - t < window as f64 {
                return None;
            }
            out.push(format!("{key} {now}"));
            Some(out)
        }))
    }

    /// `_steward_state_note`: records now unless the key is recorded.
    pub fn note(&self, key: &str) -> bool {
        let now = epoch_secs();
        self.edit(Box::new(move |lines| {
            if lines.iter().any(|l| key_of(l) == key) {
                return None;
            }
            let mut out: Vec<String> = lines.iter().map(|l| l.to_string()).collect();
            out.push(format!("{key} {now}"));
            Some(out)
        }))
    }

    /// `_steward_forget <key>`: drops the record (nothing when none).
    pub fn forget(&self, key: &str) {
        self.edit(Box::new(move |lines| {
            let n = lines.len();
            let out: Vec<String> = lines
                .iter()
                .filter(|l| key_of(l) != key)
                .map(|l| l.to_string())
                .collect();
            (out.len() != n).then_some(out)
        }));
    }

    /// `_steward_forget_unseen <prefix> [key...]`: drops every `<prefix>*`
    /// record but the keys named.
    pub fn forget_unseen(&self, prefix: &str, keep: &[String]) {
        self.edit(Box::new(move |lines| {
            let mut f = false;
            let mut out = Vec::with_capacity(lines.len());
            for l in lines {
                let k = key_of(l);
                if k.starts_with(prefix) && !keep.iter().any(|x| x == k) {
                    f = true;
                } else {
                    out.push(l.to_string());
                }
            }
            f.then_some(out)
        }));
    }

    /// `_steward_first_seen <key>`: when the key was first recorded
    /// (recorded now if new).
    pub fn first_seen(&self, key: &str) -> i64 {
        let now = epoch_secs();
        self.note(key);
        match self.value(key).map(|v| num(&v) as i64) {
            Some(t) if t > 0 => t,
            _ => now,
        }
    }

    /// The last record's second field for `key` (awk `$1 == k { t = $2 }`).
    pub fn value(&self, key: &str) -> Option<String> {
        let text = std::fs::read_to_string(&self.path).ok()?;
        let mut v = None;
        for l in text.lines() {
            if key_of(l) == key {
                v = Some(fields(l).nth(1).unwrap_or("").to_string());
            }
        }
        v
    }

    /// `_steward_state_has <key>`.
    pub fn has(&self, key: &str) -> bool {
        std::fs::read_to_string(&self.path).is_ok_and(|t| t.lines().any(|l| key_of(l) == key))
    }

    /// `_steward_state_set <key> <value...>`: replaces every record of the
    /// key with one, at the end; true when the edit was published.
    pub fn set(&self, key: &str, values: &[&str]) -> bool {
        let line = format!("{key} {}", values.join(" "));
        self.edit(Box::new(move |lines| {
            let mut out: Vec<String> = lines
                .iter()
                .filter(|l| key_of(l) != key)
                .map(|l| l.to_string())
                .collect();
            out.push(line);
            Some(out)
        }))
    }

    /// The last record of `key`, its fields after the key (awk `$1 == k {
    /// r = $2 " " $3 ... }` read back by `read -r a b c`); empty when there
    /// is none or the file cannot be read.
    pub fn record(&self, key: &str) -> Vec<String> {
        let Ok(text) = std::fs::read_to_string(&self.path) else {
            return Vec::new();
        };
        let mut r = Vec::new();
        for l in text.lines() {
            if key_of(l) == key {
                r = fields(l).skip(1).map(str::to_string).collect();
            }
        }
        r
    }
}

/// `mktemp "<file>.XXXXXX"` beside the file, opened 0600.
pub(crate) fn mktemp(dir: &Path, base: &str) -> Option<(PathBuf, std::fs::File)> {
    use std::os::unix::fs::OpenOptionsExt;
    const AN: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    let mut seed = cel_format::time::id_now()
        .parse::<u128>()
        .unwrap_or(0)
        .wrapping_add(std::process::id() as u128);
    for _ in 0..100 {
        let mut s = String::with_capacity(6);
        for _ in 0..6 {
            seed = seed
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            s.push(AN[((seed >> 64) % AN.len() as u128) as usize] as char);
        }
        let p = dir.join(format!("{base}.{s}"));
        if let Ok(f) = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&p)
        {
            return Some((p, f));
        }
    }
    None
}

/// The file's own leftovers over an hour old: mktemp's `<base>.XXXXXX`
/// names and the fixed `<base>.tmp` / `<base>.tmp.<digit>*` older code
/// used - never a sibling state or lock file.
fn sweep_temps(dir: &Path, base: &str) {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return;
    };
    let now = std::time::SystemTime::now();
    for e in rd.flatten() {
        let name = e.file_name();
        let Some(name) = name.to_str() else { continue };
        let Some(rest) = name.strip_prefix(base).and_then(|r| r.strip_prefix('.')) else {
            continue;
        };
        let ours = (rest.len() == 6 && rest.bytes().all(|b| b.is_ascii_alphanumeric()))
            || rest == "tmp"
            || rest
                .strip_prefix("tmp.")
                .is_some_and(|d| d.as_bytes().first().is_some_and(u8::is_ascii_digit));
        if !ours || rest == "lock" {
            continue;
        }
        let Ok(m) = e.metadata() else { continue };
        if !m.is_file() {
            continue;
        }
        let old = m
            .modified()
            .ok()
            .and_then(|t| now.duration_since(t).ok())
            .is_some_and(|d| d.as_secs() > 3600);
        if old {
            let _ = std::fs::remove_file(e.path());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("cel-state-{}-{tag}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn due_records_once_per_window_and_keeps_other_lines_in_order() {
        let d = tmp("due");
        let p = d.join("state");
        let s = State::new(p.clone());
        std::fs::write(&p, "a 1\nb 2\n").unwrap();
        assert!(s.due("a", 100));
        assert!(!s.due("a", 100));
        let t = std::fs::read_to_string(&p).unwrap();
        let lines: Vec<&str> = t.lines().collect();
        assert_eq!(lines[0], "b 2");
        assert!(lines[1].starts_with("a "));
        assert!(s.due("a", 0));
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn forget_unseen_keeps_the_named_keys() {
        let d = tmp("unseen");
        let p = d.join("state");
        let s = State::new(p.clone());
        std::fs::write(&p, "p-1 1\np-2 2\nq 3\n").unwrap();
        s.forget_unseen("p-", &["p-2".to_string()]);
        assert_eq!(std::fs::read_to_string(&p).unwrap(), "p-2 2\nq 3\n");
        assert!(s.has("q") && !s.has("p-1"));
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn awk_numbers() {
        assert_eq!(num("12abc"), 12.0);
        assert_eq!(num("x"), 0.0);
        assert_eq!(num("-3.5"), -3.5);
    }
}
