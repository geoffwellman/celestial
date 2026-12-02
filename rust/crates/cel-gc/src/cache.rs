//! THE KEEP-DECISION CACHE, `~/.local/state/cel/gc-cache.json` - the #358
//! rules, unchanged, in the file format the bash wrote, so a box whose
//! history mixes bash and Rust sweeps reads either's entries.
//!
//! A KEPT WORKTREE IS NOT RE-ASKED WHAT CANNOT HAVE CHANGED. An entry holds
//! what the keep rule read for a worktree it KEPT as open-pr, no-pr or
//! unlanded, and is reused only while every input it was derived from is
//! unchanged:
//!   - path, and whether it is a solo/repo worktree (which PR rule applies)
//!   - the branch (symbolic-ref --short HEAD) and HEAD's commit
//!   - the remote default's commit (repo_default_ref): ancestry and the
//!     unlanded count are relative to it
//!   - the PR state, which lives on the forge: one listing per clone per
//!     sweep of its most recently updated PRs must show NO PR for the branch
//!     updated since the entry was read (less [`SKEW`]), and must reach back
//!     past that moment; a listing that fails means no entry of that clone
//!     is used
//!   - and the entry is at most CEL_GC_CACHE_MAX_AGE seconds old (default
//!     21600), and not dated in the future: 0 <= now - at < max age.
//!
//! What is cached: the PR state, HEAD's ancestry of the default, whether the
//! forge attested this exact head merged, the unlanded count and the last
//! commit time. Read every sweep regardless: ownership, claims, symlinks,
//! processes, the gitdir and its lock, detached HEAD and the working tree's
//! status. NEVER A REMOVAL ON THE CACHE'S WORD: an entry is only written for
//! a row that was kept, a row the cached facts would let through to the
//! removal checks is re-read in full first, and UNKNOWN is never cached.

use cel_format::json::{self, Value};
use std::collections::HashMap;
use std::path::Path;

/// Seconds of clock and listing lag allowed for.
pub const SKEW: i64 = 600;
const FIELDS: [&str; 10] = [
    "solo", "branch", "head", "defsha", "state", "at", "anc", "merged", "n", "last",
];
const US: char = '\u{1f}';

/// CEL_GC_CACHE_MAX_AGE, default 21600; None when it is not a whole number
/// (bash's `-lt` then fails, and no entry is ever used).
pub fn max_age() -> Option<i64> {
    match std::env::var("CEL_GC_CACHE_MAX_AGE") {
        Ok(v) if !v.is_empty() => v.trim().parse().ok(),
        _ => Some(21600),
    }
}

/// jq `@tsv` of one field, as `read -r` leaves it.
fn tsv(s: &str) -> String {
    s.replace('\\', "\\\\")
        .replace('\t', "\\t")
        .replace('\n', "\\n")
        .replace('\r', "\\r")
}

/// One record: the ten facts, in [`FIELDS`] order.
pub type Rec = [String; 10];

/// The file's rows by path; an unreadable or malformed file is empty.
pub fn load(path: &Path) -> HashMap<String, Rec> {
    let mut rows = HashMap::new();
    let Ok(text) = std::fs::read_to_string(path) else {
        return rows;
    };
    let Ok(v) = json::parse(&text) else {
        return rows;
    };
    // (.rows // {}) | to_entries[]
    let entries = match v.get("rows") {
        None | Some(Value::Null) | Some(Value::Bool(false)) => return rows,
        Some(Value::Obj(p)) => p.clone(),
        Some(_) => return rows,
    };
    for (k, val) in entries {
        let key = tsv(&k);
        if key.is_empty() {
            continue;
        }
        // [.value.<f>] | map(tostring) | join("\u001f"), then @tsv; a value
        // that is not an object makes jq fail the whole read
        if !matches!(val, Value::Obj(_) | Value::Null) {
            return HashMap::new();
        }
        let joined: Vec<String> = FIELDS
            .iter()
            .map(|f| val.get(f).cloned().unwrap_or(Value::Null).interp())
            .collect();
        let line = tsv(&joined.join(&US.to_string()));
        // IFS=$'\x1f' read -r solo ... last: the last field takes the rest
        let mut parts = line.splitn(10, US).map(str::to_string);
        let rec: Rec = std::array::from_fn(|_| parts.next().unwrap_or_default());
        rows.insert(key, rec);
    }
    rows
}

/// Writes the rows this sweep kept and read, whole, by a rename; any
/// failure leaves the old file.
pub fn save(path: &Path, rows: &[(String, Rec)]) {
    let Some(dir) = path.parent() else { return };
    if std::fs::create_dir_all(dir).is_err() {
        return;
    }
    // from_entries: a later duplicate key wins, in its first place
    let mut obj: Vec<(String, Value)> = Vec::new();
    for (p, rec) in rows {
        let v = Value::obj(
            FIELDS
                .iter()
                .zip(rec.iter())
                .map(|(f, x)| (*f, Value::str(x.clone()))),
        );
        match obj.iter_mut().find(|(k, _)| k == p) {
            Some(slot) => slot.1 = v,
            None => obj.push((p.clone(), v)),
        }
    }
    let doc = Value::obj([
        ("version", Value::Num("1".into())),
        ("rows", Value::Obj(obj)),
    ]);
    let tmp = dir.join(format!(
        "{}.tmp.{}",
        path.file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default(),
        std::process::id()
    ));
    if std::fs::write(&tmp, doc.pretty() + "\n").is_err() || std::fs::rename(&tmp, path).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// 0 when no PR of `branch` can have changed since `at`: the feed is the
/// clone's "<head branch>\t<epoch>" lines, newest update first.
pub fn feed_quiet(feed: &str, branch: &str, at: i64, now: i64, max_age: Option<i64>) -> bool {
    // an entry dated in the future (a clock that stepped back) is no entry
    let Some(max) = max_age else { return false };
    if at > now || now - at >= max {
        return false;
    }
    let since = at - SKEW;
    let (mut n, mut oldest) = (0u32, None::<i64>);
    for line in feed.split('\n') {
        let (r, t) = crate::sys::read2(line, '\t');
        if r.is_empty() {
            continue;
        }
        if t.is_empty() || !t.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
        let Ok(t) = t.parse::<i64>() else {
            return false;
        };
        n += 1;
        oldest = Some(t);
        if r == branch && t >= since {
            return false;
        }
    }
    // a full page that does not reach back to `at` may have missed the branch's PR
    n < 100 || oldest.is_some_and(|o| o < since)
}

pub fn is_state(s: &str) -> bool {
    matches!(s, "MERGED" | "CLOSED" | "OPEN" | "NONE")
}

pub fn is_digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("cel-gc-cache-{}-{}", std::process::id(), tag));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn round_trips_in_the_bash_format() {
        let d = dir("roundtrip");
        let f = d.join("gc-cache.json");
        let rec: Rec =
            ["false", "task", "abc", "def", "OPEN", "100", "", "", "", ""].map(String::from);
        save(&f, &[("/w/a".into(), rec.clone())]);
        let text = std::fs::read_to_string(&f).unwrap();
        assert!(text.starts_with(
            "{\n  \"version\": 1,\n  \"rows\": {\n    \"/w/a\": {\n      \"solo\": \"false\",\n"
        ));
        assert_eq!(load(&f).get("/w/a"), Some(&rec));
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_missing_field_reads_as_null_text_and_a_bad_file_as_empty() {
        let d = dir("missing");
        let f = d.join("c.json");
        std::fs::write(&f, r#"{"version":1,"rows":{"/w":{"solo":"true","at":5}}}"#).unwrap();
        let r = load(&f);
        assert_eq!(r["/w"][0], "true");
        assert_eq!(r["/w"][1], "null");
        assert_eq!(r["/w"][5], "5");
        std::fs::write(&f, "not json").unwrap();
        assert!(load(&f).is_empty());
        assert!(load(&d.join("absent")).is_empty());
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn quiet_feed_rules() {
        let now = 1_000_000;
        let at = now - 100;
        let m = Some(21600);
        assert!(feed_quiet("", "b", at, now, m));
        assert!(feed_quiet("other\t999999", "b", at, now, m));
        // this branch updated since at - skew
        assert!(!feed_quiet(&format!("b\t{}", at - SKEW), "b", at, now, m));
        assert!(feed_quiet(
            &format!("b\t{}", at - SKEW - 1),
            "b",
            at,
            now,
            m
        ));
        // a malformed time is no answer
        assert!(!feed_quiet("x\tsoon", "b", at, now, m));
        // a full page must reach back past since
        let full: String = (0..100).map(|i| format!("b{i}\t{now}\n")).collect();
        assert!(!feed_quiet(&full, "b", at, now, m));
        let reaches: String = (0..100)
            .map(|i| format!("b{i}\t{}\n", if i == 99 { 1 } else { now }))
            .collect();
        assert!(feed_quiet(&reaches, "b", at, now, m));
        // 0 <= now - at < max age
        assert!(!feed_quiet("", "b", now + 1, now, m));
        assert!(feed_quiet("", "b", now, now, m));
        assert!(!feed_quiet("", "b", now - 21600, now, m));
        assert!(!feed_quiet("", "b", now, now, Some(0)));
        assert!(!feed_quiet("", "b", now, now, None));
    }
}
