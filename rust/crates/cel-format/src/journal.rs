//! The `migrate.pending` journal (docs/mailbox-contract.md): a migration
//! killed half way is finished by the next lock holder, before it touches
//! the mailbox. The caller holds the mailbox lock throughout.

use crate::cursor::{coord, Cursor};
use crate::json::{self, Value};
use crate::mailbox::{cursor_path, mailbox_path};
use std::collections::BTreeSet;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};

pub(crate) fn pending_path(dir: &Path, ws: &str) -> PathBuf {
    dir.join(format!("{ws}.migrate.pending"))
}

/// The test seam only (CEL_TESTING): die at `stage`, as a kill -9 would.
pub(crate) fn fail_point(stage: &str) {
    if std::env::var("CEL_TESTING").is_ok_and(|v| !v.is_empty())
        && std::env::var("CEL_INBOX_MIGRATE_FAIL").is_ok_and(|v| v == stage)
    {
        std::process::exit(99);
    }
}

fn err(msg: String) -> io::Error {
    io::Error::other(msg)
}

/// Writes the journal: `map <json>` and `bak <dir>`, by rename.
pub(crate) fn write_pending(dir: &Path, ws: &str, map: &Value, bak: &Path) -> io::Result<()> {
    let p = pending_path(dir, ws);
    let tmp = dir.join(format!("{ws}.migrate.pending.tmp"));
    fs::write(
        &tmp,
        format!("map {}\nbak {}\n", map.compact(), bak.display()),
    )?;
    fs::rename(tmp, p)
}

/// Finishes the journal when there is one, then removes it.
pub(crate) fn finish_pending(
    dir: &Path,
    ws: &str,
    open: crate::mailboxes::OpenFile,
) -> io::Result<()> {
    let p = pending_path(dir, ws);
    if !p.exists() {
        return Ok(());
    }
    run(dir, ws, open)?;
    match fs::remove_file(&p) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

/// The map's pairs in order: legacy name -> canonical name.
fn pairs(map: &Value) -> Vec<(String, String)> {
    match map {
        Value::Obj(p) => p.iter().map(|(k, v)| (k.clone(), v.interp())).collect(),
        _ => Vec::new(),
    }
}

/// A cursor file's name between `<ws>.` and `.cursor`: what
/// [`crate::cursor::coord`] reads. None for a name that is not UTF-8.
pub(crate) fn cursor_name(ws: &str, file: &Path) -> Option<String> {
    let name = file.file_name()?.to_str()?;
    let b = name.strip_prefix(&format!("{ws}.")).unwrap_or(name);
    Some(b.strip_suffix(".cursor").unwrap_or(b).to_string())
}

/// Every `<ws>.*.cursor` in name order, as the shell glob lists them.
pub(crate) fn cursor_files(dir: &Path, ws: &str) -> Vec<PathBuf> {
    let prefix = format!("{ws}.");
    let mut v: Vec<PathBuf> = fs::read_dir(dir)
        .map(|rd| {
            rd.filter_map(|e| e.ok())
                .filter(|e| {
                    let n = e.file_name();
                    let n = n.to_string_lossy();
                    n.starts_with(&prefix) && n.ends_with(".cursor") && n.len() > prefix.len() + 7
                })
                .filter(|e| e.path().is_file())
                .map(|e| e.path())
                .collect()
        })
        .unwrap_or_default();
    v.sort();
    v
}

/// The mailbox as the migration leaves it: each line whose `to` is a
/// legacy name gets `legacy_to` and the canonical `to`; every other line
/// byte for byte. Every line ends in a newline.
pub(crate) fn rewrite(bytes: &[u8], map: &[(String, String)]) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes.len() + 64);
    let body = bytes.strip_suffix(b"\n").unwrap_or(bytes);
    if bytes.is_empty() {
        return out;
    }
    for raw in body.split(|&b| b == b'\n') {
        let text = String::from_utf8_lossy(raw);
        let changed = migrate_line(&text, map);
        match changed {
            Some(c) => out.extend_from_slice(c.as_bytes()),
            None => out.extend_from_slice(text.as_bytes()),
        }
        out.push(b'\n');
    }
    out
}

fn run(dir: &Path, ws: &str, open: crate::mailboxes::OpenFile) -> io::Result<()> {
    let pend = pending_path(dir, ws);
    let f = mailbox_path(dir, ws);
    let journal = fs::read_to_string(&pend)?;
    let field = |k: &str| {
        journal
            .lines()
            .find_map(|l| l.strip_prefix(k).map(str::to_string))
            .unwrap_or_default()
    };
    let map = json::parse(&field("map ")).unwrap_or(Value::obj::<&str>([]));
    let bak = PathBuf::from(field("bak "));
    let map = pairs(&map);

    // ---- 1. the mailbox
    if !journal.lines().any(|l| l == "file-done") {
        // a killed rewrite left a mixture; no writer has touched it since
        // (every writer finishes this journal first), so the backup IS the
        // original
        let orig = fs::read(bak.join(format!("{ws}.jsonl"))).map_err(|e| {
            err(format!(
                "{}: {e}",
                bak.join(format!("{ws}.jsonl")).display()
            ))
        })?;
        crate::mailbox::rewrite_in_place(dir, ws, || {
            let file = OpenOptions::new().read(true).write(true).open(&f)?;
            if fs::read(&f)? != orig {
                file.set_len(0)?;
                file.write_all_at(&orig, 0)?;
            }
            let new = rewrite(&orig, &map);
            let old = orig.len();
            let first = orig.iter().zip(new.iter()).position(|(a, b)| a != b);
            if first.is_some() || old != new.len() {
                let first = first.unwrap_or(old.min(new.len()));
                if new.len() > first {
                    // forward, in two halves, so the test seam can die in the middle
                    let rest = &new[first..];
                    let half = rest.len() / 2;
                    file.write_all_at(&rest[..half], first as u64)?;
                    fail_point("file-partial");
                    file.write_all_at(&rest[half..], (first + half) as u64)?;
                }
                // a SHORTER rewrite leaves the old tail behind
                if new.len() < old {
                    file.set_len(new.len() as u64)?;
                }
            }
            Ok(())
        })?;
        fail_point("file");
        OpenOptions::new()
            .append(true)
            .open(&pend)?
            .write_all(b"file-done\n")?;
    }

    // ---- 2. cursors: one atomic rename each, then the legacy files go
    let names: Vec<String> = cursor_files(dir, ws)
        .iter()
        .filter_map(|cf| cursor_name(ws, cf))
        .collect();
    let groups = migration_groups(&names, &map);
    let mut first = true;
    for (t, rd) in groups {
        group(dir, ws, &map, &t, &rd, first, open)?;
        first = false;
    }
    fail_point("cursors");
    Ok(())
}

struct Member {
    r: String,
    c: Cursor,
}

fn un(m: &Cursor, id: &Value) -> bool {
    m.unread(id)
}

/// The pairs of a migration's map (legacy name -> canonical name), in order.
pub fn migration_pairs(map: &Value) -> Vec<(String, String)> {
    pairs(map)
}

/// One line of a mailbox as a migration leaves it: the line re-written when
/// its `to` is a legacy name (`legacy_to` keeps the old one), None when it
/// stays exactly as it is.
pub fn migrate_line(text: &str, map: &[(String, String)]) -> Option<String> {
    let mut v = json::parse_object(text)?;
    let to = v.get_str("to")?.to_string();
    let (_, canon) = map.iter().find(|(k, _)| *k == to)?;
    v.set("legacy_to", Value::str(to.clone()));
    v.set("to", Value::str(canon.clone()));
    Some(v.compact())
}

/// The (target, reader) cursors a migration folds the legacy names into,
/// from the names of the cursors that exist (`<recipient>` or
/// `<recipient>.<reader>`). A name that is in no migrated pair is left out.
pub fn migration_groups(names: &[String], map: &[(String, String)]) -> BTreeSet<(String, String)> {
    let tgts: BTreeSet<String> = map.iter().map(|(_, t)| t.clone()).collect();
    let mut groups: BTreeSet<(String, String)> = BTreeSet::new();
    for name in names {
        let Some((r, rd)) = coord(name) else {
            continue;
        };
        let key = match map.iter().find(|(s, _)| *s == r) {
            Some((_, t)) => t.clone(),
            None if tgts.contains(&r) => r.clone(),
            None => continue, // not part of any migrated pair
        };
        let rd = if rd == key { String::new() } else { rd };
        groups.insert((key, rd));
    }
    groups
}

/// What a migration writes for one target cursor `t`, read as `target`: the
/// cursor it becomes once every legacy name in `map` that points at it is
/// folded in, from the mailbox's bytes (`bytes` is asked only when there is
/// something to fold) and the legacy cursors `legacy`. None when all of them
/// were folded already, so nothing is written.
pub fn fold_cursor(
    bytes: &mut dyn FnMut() -> io::Result<Vec<u8>>,
    map: &[(String, String)],
    t: &str,
    target: Option<Cursor>,
    legacy: &[(&str, Option<Cursor>)],
) -> io::Result<Option<Cursor>> {
    let mut members: Vec<Member> = Vec::new();
    let mut merged: Vec<String> = Vec::new();
    if let Some(c) = target {
        merged = c.merged.clone();
        members.push(Member {
            r: t.to_string(),
            c,
        });
    }
    let srcs: Vec<&str> = map
        .iter()
        .filter(|(_, v)| v == t)
        .map(|(k, _)| k.as_str())
        .collect();
    let mut todo: Vec<String> = Vec::new();
    for n in &srcs {
        if merged.iter().any(|m| m == *n) {
            continue; // already folded in: never twice
        }
        todo.push(n.to_string());
        if let Some((_, Some(c))) = legacy.iter().find(|(name, _)| name == n) {
            members.push(Member {
                r: n.to_string(),
                c: c.clone(),
            });
        }
    }
    if todo.is_empty() {
        return Ok(None);
    }
    let newk = members
        .iter()
        .map(|m| m.c.mark.clone())
        .max()
        .unwrap_or_default();
    let file = bytes()?;
    let mut holes = Vec::new();
    let body = file.strip_suffix(b"\n").unwrap_or(&file);
    for raw in body.split(|&b| b == b'\n') {
        if file.is_empty() {
            break;
        }
        let Some(x) = json::parse_object(&String::from_utf8_lossy(raw)) else {
            continue;
        };
        if x.get_str("kind") == Some("resolution") {
            continue;
        }
        let id = x.get("id").cloned().unwrap_or(Value::Null);
        if id.cmp_str(&newk) == std::cmp::Ordering::Greater {
            continue;
        }
        let to = x.get("to").cloned().unwrap_or(Value::Null);
        let legacy = x.get_str("legacy_to").unwrap_or("");
        let r = if todo.iter().any(|s| s == legacy) {
            Value::str(legacy)
        } else {
            to.clone()
        };
        let rs = r.as_str();
        let keep = if to.as_str() == Some("all") {
            members.iter().all(|m| un(&m.c, &id))
        } else if rs == Some(t) || rs.is_some_and(|r| todo.iter().any(|s| s == r)) {
            match members.iter().find(|m| Some(m.r.as_str()) == rs) {
                None => true,
                Some(m) => un(&m.c, &id),
            }
        } else {
            false
        };
        if keep {
            holes.push(id.interp());
        }
    }
    let mut all_merged = merged;
    all_merged.extend(todo);
    Ok(Some(Cursor {
        mark: newk,
        holes,
        merged: all_merged,
    }))
}

/// One (target, reader) cursor: fold in every legacy name not yet folded.
fn group(
    dir: &Path,
    ws: &str,
    map: &[(String, String)],
    t: &str,
    rd: &str,
    first: bool,
    open: crate::mailboxes::OpenFile,
) -> io::Result<()> {
    let f = mailbox_path(dir, ws);
    let reader = (!rd.is_empty()).then_some(rd);
    let tfile = cursor_path(dir, ws, t, reader);
    let target = Cursor::read(&tfile, open)?;
    let srcs: Vec<&String> = map.iter().filter(|(_, v)| v == t).map(|(k, _)| k).collect();
    let mut legacy: Vec<(&str, Option<Cursor>)> = Vec::with_capacity(srcs.len());
    for n in &srcs {
        legacy.push((
            n.as_str(),
            Cursor::read(&cursor_path(dir, ws, n, reader), open)?,
        ));
    }
    if let Some(out) = fold_cursor(
        &mut || crate::mailboxes::read_bytes(open, &f),
        map,
        t,
        target,
        &legacy,
    )? {
        let tmp = tfile.with_extension(format!("cursor.{}", std::process::id()));
        fs::write(&tmp, out.render())?;
        fs::rename(&tmp, &tfile)?; // the one atomic step
        if first {
            fail_point("cursor-1");
        }
    }
    // the legacy cursors have been folded in (now, or on an earlier pass)
    for n in srcs {
        let _ = fs::remove_file(cursor_path(dir, ws, n, reader));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("cel-journal-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn rewrite_touches_only_legacy_lines() {
        let m = vec![("old".to_string(), "old-".to_string())];
        let input = b"{\"id\":\"1\",\"to\":\"old\"}\nnot json\n{\"id\":\"2\",\"to\":\"x\"}";
        assert_eq!(
            String::from_utf8(rewrite(input, &m)).unwrap(),
            "{\"id\":\"1\",\"to\":\"old-\",\"legacy_to\":\"old\"}\nnot json\n{\"id\":\"2\",\"to\":\"x\"}\n"
        );
    }

    #[test]
    fn coords() {
        let p = |s: &str| PathBuf::from(s);
        assert_eq!(
            cursor_name("w", &p("/i/w.root.cursor"))
                .as_deref()
                .and_then(coord),
            Some(("root".into(), "".into()))
        );
        assert_eq!(
            cursor_name("w", &p("/i/w.root.monitor.cursor"))
                .as_deref()
                .and_then(coord),
            Some(("root".into(), "monitor".into()))
        );
        assert_eq!(
            cursor_name("w", &p("/i/w.a.a.cursor"))
                .as_deref()
                .and_then(coord),
            Some(("a".into(), "".into()))
        );
        assert_eq!(
            cursor_name("w", &p("/i/w.a.b.c.cursor"))
                .as_deref()
                .and_then(coord),
            None
        );
    }

    #[test]
    fn a_pending_journal_is_finished_once() {
        let d = tmp("finish");
        let f = mailbox_path(&d, "w");
        let mail = "{\"id\":\"1700000000000000001\",\"to\":\"old\",\"message\":\"a\"}\n{\"id\":\"1700000000000000002\",\"to\":\"old\",\"message\":\"b\"}\n";
        fs::write(&f, mail).unwrap();
        fs::write(d.join("w.old.cursor"), "1700000000000000001").unwrap();
        fs::write(d.join("w.old-.cursor"), "1700000000000000002").unwrap();
        let bak = d.join("migrate-backup/w.1");
        fs::create_dir_all(&bak).unwrap();
        fs::copy(&f, bak.join("w.jsonl")).unwrap();
        let map = Value::obj([("old", Value::str("old-"))]);
        write_pending(&d, "w", &map, &bak).unwrap();
        assert_eq!(crate::mailbox::generation(&d, "w"), Some(0));
        finish_pending(&d, "w", |p| std::fs::File::open(p)).unwrap();
        // the mailbox was rewritten in place: every unread index is stale
        assert!(crate::mailbox::generation(&d, "w").unwrap() > 0);
        assert!(!pending_path(&d, "w").exists());
        let out = fs::read_to_string(&f).unwrap();
        assert!(out.starts_with(
            "{\"id\":\"1700000000000000001\",\"to\":\"old-\",\"message\":\"a\",\"legacy_to\":\"old\"}\n"
        ));
        assert!(!d.join("w.old.cursor").exists());
        // the legacy reader had not read message 2: it is a hole below the mark
        assert_eq!(
            fs::read_to_string(d.join("w.old-.cursor")).unwrap(),
            "1700000000000000002\n1700000000000000002\n#merged old\n"
        );
        fs::remove_dir_all(d).unwrap();
    }
}
