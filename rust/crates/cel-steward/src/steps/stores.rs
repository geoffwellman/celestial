//! `stores`: what a workspace whose mail is kept in its store needs done
//! (docs/mailbox-contract.md).
//!
//! LATE LINES. A process that opened the mailbox before the switch can still add
//! a line to the sealed file, and nobody sees that mail until it is taken into the
//! store. Each tick looks at the sealed files, and `cel store reconcile` runs when
//! one of them is not as it was at the last one, or when the store is another file:
//! one that was restored can lack a line that was taken after its copy.
//!
//! CLOSED FILES. A store in charge keeps its files closed (mode 000), so a script that
//! opens one is refused. A tick that finds a sealed file with a permission bit runs
//! `cel store reconcile`, which closes it (a kill in the middle of a read leaves one at
//! 0400), and says one line when it closed one. A file that is closed costs a stat.
//!
//! THE COPY. `cel store copy` keeps a checked copy of the store no more than an
//! hour old: it runs once 55 minutes have passed, and a tick comes every five. One
//! that fails is tried again at the next tick.
//!
//! WHO IS TOLD. Root, once for each thing that is wrong and again when what is
//! wrong changes, and the word is taken back once it is right. When the store is
//! what is damaged its own mailbox takes no mail, so the word goes to the first
//! workspace that does.
//!
//! A box with no sealed mailbox does nothing here but read the folder.

use super::{done, Step};
use crate::say::{ok, warn};
use crate::{End, Tick};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::Path;
use std::process::{Command, Stdio};

/// The state keys: what the sealed files were when they were last looked into,
/// when the store was last copied, and what root was told is wrong.
const SEALED: &str = "store-sealed:";
const COPIED: &str = "store-copied:";
const WRONG: &str = "store-wrong:";

/// How long one command may take. One that waits for a frozen writer must not hold
/// the tick.
const LIMIT: &str = "60";

pub(crate) fn run(t: &mut Tick) -> End {
    done(run_(t))
}

fn run_(t: &mut Tick) -> Step<()> {
    let dir = t.inbox.dir.clone();
    let sealed = sealed(&dir);
    for prefix in [SEALED, COPIED] {
        if t.state.any(prefix) {
            let keep: Vec<_> = sealed.iter().map(|ws| format!("{prefix}{ws}")).collect();
            t.state.forget_unseen(prefix, &keep);
        }
    }
    // Nothing is wrong any more with a workspace that is back on its files.
    for key in t.state.keys(WRONG) {
        let Some((ws, slug)) = key[WRONG.len()..].split_once('/') else {
            continue;
        };
        if !sealed.iter().any(|s| s == ws) {
            take_back(t, ws, slug)?;
            t.state.forget(&key);
        }
    }
    for ws in sealed {
        let (key, now) = (format!("{SEALED}{ws}"), stamp(&dir, &ws));
        if unclosed(&dir, &ws) || t.state.value(&key).as_deref() != Some(now.as_str()) {
            let said = cel("reconcile", &ws);
            if said.is_ok() {
                let _ = t.state.set(&key, &[&now]);
            }
            told(t, &ws, "late lines", said)?;
        }
        let key = format!("{COPIED}{ws}");
        if t.state.due(&key, every()) {
            let said = cel("copy", &ws);
            if said.is_err() {
                t.state.forget(&key);
            }
            told(t, &ws, "copy", said)?;
        }
    }
    Ok(())
}

/// CEL_STEWARD_STORE_COPY_SECS, else 55 minutes.
fn every() -> i64 {
    std::env::var("CEL_STEWARD_STORE_COPY_SECS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(3300)
}

/// The workspaces whose mailbox file is sealed, in name order. One whose store is
/// gone is among them: its mail is refused, and that is worth a word.
fn sealed(dir: &Path) -> Vec<String> {
    let mut v: Vec<String> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().into_string().ok()?;
            let m = e.metadata().ok().filter(|m| m.is_file())?;
            let (ws, file) = name.split_once('.')?;
            let mode = m.permissions().mode() & 0o777;
            // A mailbox sealed (no write bit), or any of the workspace's files closed (mode 000):
            // a cursor closed beside a writable mailbox is found too, and reconciled by the look.
            let sealed_mail = file == "jsonl" && mode & 0o200 == 0;
            let closed = matches!(file, "jsonl" | "archive.jsonl") || file.ends_with(".cursor");
            let closed = closed && mode == 0;
            (!ws.is_empty() && (sealed_mail || closed)).then(|| ws.to_string())
        })
        .collect();
    v.sort();
    v
}

/// Whether one of `ws`'s files (its mailbox, its archive, its cursors) is sealed and
/// still has a permission bit: a store in charge keeps them closed, and a look closes
/// the ones that are not (`cel store reconcile`, which holds the answer). The same rule
/// as cel-store's `switch::needs_closing`. Stat only.
fn unclosed(dir: &Path, ws: &str) -> bool {
    let own = format!("{ws}.");
    std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .any(|e| {
            let name = e.file_name();
            let Some(rest) = name.to_str().and_then(|n| n.strip_prefix(&own)) else {
                return false;
            };
            if !(rest == "jsonl" || rest == "archive.jsonl" || rest.ends_with(".cursor")) {
                return false;
            }
            e.metadata().is_ok_and(|m| {
                let mode = m.permissions().mode() & 0o777;
                m.is_file() && mode & 0o200 == 0 && mode != 0
            })
        })
}

/// The state of the sealed files of `ws` (its mailbox, its archive and its
/// readers' places), and which file its store is, as one word: it changes when any
/// of them does, and not when the store is written.
fn stamp(dir: &Path, ws: &str) -> String {
    let own = format!("{ws}.");
    let mut v: Vec<String> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().into_string().ok()?;
            let rest = name.strip_prefix(&own)?;
            let is = rest == "jsonl" || rest == "archive.jsonl" || rest.ends_with(".cursor");
            if rest == "db" {
                return Some(format!("db:{}", e.metadata().ok()?.ino()));
            }
            let m = e.metadata().ok().filter(|_| is)?;
            Some(format!(
                "{rest}:{}:{}.{}:{:o}",
                m.len(),
                m.mtime(),
                m.mtime_nsec(),
                m.mode() & 0o777
            ))
        })
        .collect();
    v.sort();
    v.join(",").replace([' ', '\t'], "_")
}

/// `cel store <verb> <ws>`: what it said, or why it failed. It is this same program:
/// `bin/cel` lets only core and a person at a terminal move mail, and a tick is
/// neither.
fn cel(verb: &str, ws: &str) -> Result<String, String> {
    let o = std::env::current_exe()
        .and_then(|exe| {
            Command::new("/usr/bin/timeout")
                .args(["-k", "5", LIMIT])
                .arg(exe)
                .args(["store", verb, ws])
                .stdin(Stdio::null())
                .output()
        })
        .map_err(|e| format!("cel store {verb} {ws} could not be run ({e})"))?;
    if o.status.success() {
        return Ok(String::from_utf8_lossy(&o.stdout).trim().to_string());
    }
    if o.status.code() == Some(124) {
        return Err(format!(
            "cel store {verb} {ws} did not end in {LIMIT}s - a process that writes its mail may be frozen"
        ));
    }
    let err = String::from_utf8_lossy(&o.stderr);
    let own: Vec<&str> = err.lines().filter(|l| l.starts_with("cel store")).collect();
    Err(match own[..] {
        [] => format!("cel store {verb} {ws}: {}", err.trim()),
        _ => own.join("; "),
    })
}

/// Says what a command did. A failure is told to root, once for each cause, and
/// taken back when the command next succeeds.
fn told(t: &mut Tick, ws: &str, what: &str, said: Result<String, String>) -> Step<()> {
    let slug = what.replace(' ', "-");
    let (key, fp) = (format!("{WRONG}{ws}/{slug}"), format!("store-{slug}:{ws}"));
    match said {
        Ok(line) => {
            for text in line.lines().filter(|l| {
                (l.contains("late line") && l.contains("took")) || l.contains(": closed ")
            }) {
                ok(text);
            }
            if t.state.has(&key) {
                take_back(t, ws, &slug)?;
                t.state.forget(&key);
                ok(&format!("{ws}'s mail store: {what} works again"));
            }
        }
        Err(why) => {
            if !t.state.news(&key, &why) {
                return Ok(());
            }
            let msg = match what {
                // The store and its hourly copy are good: nothing is to be restored.
                "copy" if why.contains(": copied, but ") => {
                    format!("steward: the copies of {ws}'s mail store by day: {why}")
                }
                "copy" => format!(
                    "steward: the hourly copy of {ws}'s mail store failed: {why}. If the store is damaged, cel store restore {ws} puts its last copy back"
                ),
                _ if why.contains("could not be closed") => format!(
                    "steward: {ws}'s mail files could not be closed while its store is in charge, so they stay read-only: {why}"
                ),
                _ => format!(
                    "steward: mail that a process wrote to {ws}'s sealed files could not be taken into its store, and nobody sees it until it is: {why}"
                ),
            };
            warn(&msg);
            let places = places(t, ws)?;
            if !places
                .iter()
                .any(|at| t.inbox.send(at, "root", "blocked", &fp, &msg))
            {
                // Nobody was told: it is news again at the next tick.
                t.state.forget(&key);
            }
        }
    }
    Ok(())
}

/// Resolves what root was told of `ws` about `slug`, wherever it was told.
fn take_back(t: &mut Tick, ws: &str, slug: &str) -> Step<()> {
    let fp = format!("store-{slug}:{ws}");
    for at in places(t, ws)? {
        let open = t.inbox.open_fp_ids(&at, &fp, "steward", "root");
        for id in open.unwrap_or_default() {
            t.inbox.resolve(&at, &id);
        }
    }
    Ok(())
}

/// Where root is told about `ws`: its own mailbox, then every other workspace's.
fn places(t: &mut Tick, ws: &str) -> Step<Vec<String>> {
    let mut v = vec![ws.to_string()];
    v.extend(t.registry_names()?.into_iter().filter(|n| n != ws));
    Ok(v)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_workspace_is_looked_after_when_its_mailbox_is_sealed_and_only_then() {
        let d = std::env::temp_dir().join(format!("cel-steward-stores-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        let put = |name: &str, mode: u32| {
            let p = d.join(name);
            std::fs::write(&p, "{}\n").unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(mode)).unwrap();
        };
        put("open.jsonl", 0o644);
        put("open.db", 0o600);
        put("kept.jsonl", 0o444);
        put("kept.archive.jsonl", 0o444);
        put("gone.jsonl", 0o444);
        assert_eq!(sealed(&d), ["gone", "kept"]);

        let before = stamp(&d, "kept");
        put("open.root.cursor", 0o444);
        assert_eq!(stamp(&d, "kept"), before, "not one of its files");
        put("kept.db", 0o600);
        let with_store = stamp(&d, "kept");
        assert_ne!(with_store, before);
        std::fs::write(d.join("kept.db"), "written to\n").unwrap();
        assert_eq!(stamp(&d, "kept"), with_store, "mail was sent");
        std::fs::rename(d.join("open.db"), d.join("kept.db")).unwrap();
        assert_ne!(stamp(&d, "kept"), with_store, "it was restored");
        let before = stamp(&d, "kept");
        put("kept.root.cursor", 0o444);
        let with_place = stamp(&d, "kept");
        assert_ne!(with_place, before);
        std::fs::set_permissions(d.join("kept.jsonl"), std::fs::Permissions::from_mode(0o644))
            .unwrap();
        std::fs::write(d.join("kept.jsonl"), "{}\n{}\n").unwrap();
        assert_ne!(stamp(&d, "kept"), with_place);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_workspace_has_an_unclosed_file_only_while_one_of_its_files_has_a_permission_bit() {
        let d = std::env::temp_dir().join(format!("cel-steward-unclosed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        let put = |name: &str, mode: u32| {
            let p = d.join(name);
            let _ = std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o644));
            std::fs::write(&p, "{}\n").unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(mode)).unwrap();
        };
        put("kept.jsonl", 0o000);
        put("kept.archive.jsonl", 0o000);
        put("kept.ana.cursor", 0o000);
        put("other.jsonl", 0o644);
        assert!(!unclosed(&d, "kept"), "all closed");
        put("kept.ana.cursor", 0o444);
        assert!(
            unclosed(&d, "kept"),
            "a cursor read-only from an older build"
        );
        put("kept.ana.cursor", 0o000);
        put("kept.archive.jsonl", 0o400);
        assert!(unclosed(&d, "kept"), "an archive left open by a kill");
        put("kept.archive.jsonl", 0o000);
        put("other.jsonl", 0o444);
        assert!(
            !unclosed(&d, "kept"),
            "another workspace's file does not count"
        );
        std::fs::remove_dir_all(d).unwrap();
    }
}
