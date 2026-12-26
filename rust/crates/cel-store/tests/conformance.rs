//! One conformance suite for the mailbox interface, run against both
//! implementations from the same test bodies: the files (cel-format's
//! `Files`) and the store (`cel_store::Store`). Each body gets a fresh folder
//! and the implementation under test, and says what the store does where a
//! file can do more (see `corrupt_line_is_refused_by_the_store`).

use cel_format::cursor::Cursor;
use cel_format::json::Value;
use cel_format::mailboxes::{Files, Mailboxes};
use cel_store::Store;
use std::path::{Path, PathBuf};

const FILES: &str = "files";
const STORE: &str = "store";

/// Runs `body` on each implementation, in its own fresh folder.
fn both(name: &str, body: fn(&dyn Mailboxes, &Path, &str)) {
    for kind in [FILES, STORE] {
        let dir = folder(name, kind);
        let mb: Box<dyn Mailboxes> = match kind {
            FILES => Files::open(&dir),
            _ => Box::new(Store::at(&dir)),
        };
        body(&*mb, &dir, kind);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

fn folder(name: &str, kind: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("cel-conf-{name}-{kind}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

/// The mailbox's bytes as the implementation keeps them.
fn text(mb: &dyn Mailboxes, ws: &str) -> String {
    String::from_utf8(mb.bytes(ws).unwrap()).unwrap()
}

/// What a file keeps of an archive, and what the store keeps (the store has no
/// archive file: it keeps the archived lines as rows of its own).
fn archived(dir: &Path, ws: &str, kind: &str) -> String {
    match kind {
        FILES => {
            std::fs::read_to_string(dir.join(format!("{ws}.archive.jsonl"))).unwrap_or_default()
        }
        _ => String::from_utf8(Store::at(dir).archive_bytes(ws).unwrap()).unwrap(),
    }
}

fn rec(id: &str, kind: &str, to: &str, extra: &str) -> String {
    format!("{{\"id\":\"{id}\",\"kind\":\"{kind}\",\"to\":\"{to}\"{extra}}}")
}

#[test]
fn append_and_look_keep_every_line_in_order() {
    both("append", |mb, _, _| {
        let h = mb.hold("w").unwrap();
        h.append(&format!(
            "{}\n\nnull\n{}",
            rec("1", "status", "ana", ""),
            rec("2", "status", "bo", "")
        ))
        .unwrap();
        drop(h);
        let want = format!(
            "{}\n\nnull\n{}\n",
            rec("1", "status", "ana", ""),
            rec("2", "status", "bo", "")
        );
        assert_eq!(text(mb, "w"), want, "the bytes are the lines, as written");
        let s = mb.look("w").unwrap().unwrap();
        let ids: Vec<&str> = s
            .entries
            .iter()
            .map(|e| e.value.get_str("id").unwrap())
            .collect();
        assert_eq!(ids, ["1", "2"]);
        let lines: Vec<usize> = s.entries.iter().map(|e| e.line).collect();
        assert_eq!(
            lines,
            [1, 4],
            "blank and null lines are counted, not records"
        );
        assert!(s.null_line, "a null line is seen");
        assert!(s.corrupt.is_none());
        assert!(mb.look("nobody").unwrap().is_none());
        assert!(!mb.exists("nobody"));
    });
}

/// The files can hold a corrupt line (a torn or hand-edited write) and report
/// it; the store has no such line: its append refuses one, so there is
/// nothing for a read to report. Says so in the test, not by skipping it.
#[test]
fn corrupt_line_is_refused_by_the_store() {
    both("corrupt", |mb, _, kind| {
        let h = mb.hold("w").unwrap();
        let r = h.append(&format!("{}\n{{not json", rec("1", "status", "ana", "")));
        drop(h);
        if kind == STORE {
            // the refused append wrote nothing: the first record was not kept either
            assert!(
                r.is_err(),
                "the store refuses a corrupt line before it writes any"
            );
            assert!(mb.look("w").unwrap().unwrap().entries.is_empty());
        } else {
            r.unwrap();
            let s = mb.look("w").unwrap().unwrap();
            assert_eq!(
                s.corrupt.as_ref().map(|c| c.line),
                Some(2),
                "the files report line 2"
            );
            assert_eq!(s.entries.len(), 1, "records stop at the corrupt line");
        }
    });
}

#[test]
fn roll_up_folds_a_repeat_into_one_open_item() {
    both("rollup", |mb, _, _| {
        // the same condition twice: the second is an update of the first
        let open_id = {
            let h = mb.hold("w").unwrap();
            let s = h.load().unwrap();
            assert!(s.entries.is_empty());
            h.append(&rec("10", "decision", "ana", ",\"fp\":\"k\""))
                .unwrap();
            "10"
        };
        {
            let h = mb.hold("w").unwrap();
            let s = h.load().unwrap();
            let open = s
                .entries
                .iter()
                .rev()
                .find(|e| {
                    e.value.get_str("fp") == Some("k")
                        && e.value.get_str("kind") == Some("decision")
                })
                .and_then(|e| e.value.get_str("id"))
                .map(str::to_string);
            assert_eq!(open.as_deref(), Some(open_id));
            h.append(&format!(
                "{{\"id\":\"11\",\"kind\":\"update\",\"ref\":\"{open_id}\",\"to\":\"ana\",\"message\":\"again\"}}"
            ))
            .unwrap();
        }
        let s = mb.look("w").unwrap().unwrap();
        let updates = s
            .entries
            .iter()
            .filter(|e| e.value.get_str("kind") == Some("update"))
            .count();
        assert_eq!(updates, 1, "one update, not a second item");
        assert_eq!(s.entries.len(), 2);
    });
}

#[test]
fn resolve_closes_an_item_and_resolving_it_again_is_seen_as_twice() {
    both("resolve", |mb, _, _| {
        let h = mb.hold("w").unwrap();
        h.append(&rec("20", "blocked", "ana", "")).unwrap();
        h.append("{\"id\":\"21\",\"kind\":\"resolution\",\"ref\":\"20\",\"by\":\"ana\"}")
            .unwrap();
        // an item resolved twice: both resolutions stay in the mailbox
        h.append("{\"id\":\"22\",\"kind\":\"resolution\",\"ref\":\"20\",\"by\":\"dashboard\"}")
            .unwrap();
        drop(h);
        let s = mb.look("w").unwrap().unwrap();
        let resolutions = s
            .entries
            .iter()
            .filter(|e| e.value.get_str("kind") == Some("resolution"))
            .count();
        assert_eq!(resolutions, 2, "a second resolution is kept, not refused");
        let open = s
            .entries
            .iter()
            .filter(|e| matches!(e.value.get_str("kind"), Some("decision" | "blocked")))
            .filter(|e| {
                !s.entries.iter().any(|r| {
                    r.value.get_str("kind") == Some("resolution")
                        && r.value.get_str("ref") == e.value.get_str("id")
                })
            })
            .count();
        assert_eq!(open, 0, "the item is closed");
    });
}

#[test]
fn open_items_are_read_by_addressee() {
    both("open", |mb, _, _| {
        let h = mb.hold("w").unwrap();
        h.append(&format!(
            "{}\n{}",
            rec("30", "decision", "ana", ""),
            rec("31", "decision", "bo", "")
        ))
        .unwrap();
        h.append(&rec("32", "escalation", "ana", "")).unwrap();
        drop(h);
        let s = mb.look("w").unwrap().unwrap();
        let for_ana: Vec<&str> = s
            .entries
            .iter()
            .filter(|e| matches!(e.value.get_str("kind"), Some("decision" | "blocked")))
            .filter(|e| e.value.get_str("to") == Some("ana"))
            .map(|e| e.value.get_str("id").unwrap())
            .collect();
        assert_eq!(for_ana, ["30"], "an escalation is not an open item");
    });
}

#[test]
fn read_and_cursors_hold_a_mark_and_name_it() {
    both("cursors", |mb, _, _| {
        mb.hold("w")
            .unwrap()
            .append(&format!(
                "{}\n{}\n{}",
                rec("1", "status", "ana", ""),
                rec("2", "status", "ana", ""),
                rec("3", "status", "ana", "")
            ))
            .unwrap();
        assert!(
            mb.cursor("w", "ana", None).unwrap().is_none(),
            "no cursor, nothing read"
        );
        mb.hold("w").unwrap().put_cursor("ana", None, "2").unwrap();
        mb.hold("w")
            .unwrap()
            .put_cursor("ana", Some("ops"), "1")
            .unwrap();
        let c: Cursor = mb.cursor("w", "ana", None).unwrap().unwrap();
        assert_eq!(c.mark, "2");
        let unread: Vec<String> = mb
            .look("w")
            .unwrap()
            .unwrap()
            .entries
            .iter()
            .filter_map(|e| e.value.get_str("id").map(str::to_string))
            .filter(|id| c.unread(&Value::str(id.as_str())))
            .collect();
        assert_eq!(unread, ["3"]);
        assert_eq!(
            mb.cursor("w", "ana", Some("ops")).unwrap().unwrap().mark,
            "1"
        );
        assert_eq!(
            mb.cursors("w").unwrap(),
            ["ana", "ana.ops"],
            "name order, as the files sort"
        );
        assert_eq!(mb.cursor_named("w", "ana.ops").unwrap().unwrap().mark, "1");
        assert!(mb.workspaces().unwrap().contains(&"w".to_string()));
    });
}

#[test]
fn prune_archives_what_it_drops_and_keeps_the_rest() {
    both("prune", |mb, dir, kind| {
        let keep_line = rec("40", "status", "root", "");
        let drop_line = rec("41", "status", "gone-worker", "");
        let h = mb.hold("w").unwrap();
        h.append(&format!("{keep_line}\n{drop_line}\n\n{keep_line}"))
            .unwrap();
        drop(h);
        let before = text(mb, "w");
        assert_eq!(before.lines().count(), 4);
        let h = mb.hold("w").unwrap();
        // the archive first, then the rewrite, as prune does, under one lock
        h.archive(format!("{drop_line}\n").as_bytes()).unwrap();
        h.rewrite(format!("{keep_line}\n{keep_line}\n").as_bytes())
            .unwrap();
        drop(h);
        assert_eq!(
            text(mb, "w"),
            format!("{keep_line}\n{keep_line}\n"),
            "blank and dropped lines are gone"
        );
        assert_eq!(
            archived(dir, "w", kind),
            format!("{drop_line}\n"),
            "the archive keeps what was dropped"
        );
    });
}

#[test]
fn migrate_moves_mail_and_folds_cursors() {
    both("migrate", |mb, _, _| {
        mb.hold("w")
            .unwrap()
            .append(&format!(
                "{}\n{}",
                rec("50", "status", "old-name", ""),
                rec("51", "status", "new-name", "")
            ))
            .unwrap();
        mb.hold("w")
            .unwrap()
            .put_cursor("old-name", None, "5")
            .unwrap();
        mb.hold("w")
            .unwrap()
            .put_cursor("new-name", None, "3")
            .unwrap();
        let map = Value::obj([("old-name", Value::str("new-name"))]);
        mb.hold("w").unwrap().migrate(&map).unwrap();
        let s = mb.look("w").unwrap().unwrap();
        let tos: Vec<&str> = s
            .entries
            .iter()
            .map(|e| e.value.get_str("to").unwrap())
            .collect();
        assert_eq!(tos, ["new-name", "new-name"]);
        assert_eq!(s.entries[0].value.get_str("legacy_to"), Some("old-name"));
        let c = mb.cursor("w", "new-name", None).unwrap().unwrap();
        assert_eq!(c.mark, "5", "the folded mark is the furthest of the two");
        assert_eq!(c.merged, ["old-name"]);
        assert!(
            mb.cursor("w", "old-name", None).unwrap().is_none(),
            "the legacy cursor is gone"
        );
    });
}

#[test]
fn ids_that_repeat_or_step_back_keep_file_order() {
    both("ids", |mb, _, _| {
        mb.hold("w")
            .unwrap()
            .append(&format!(
                "{}\n{}\n{}\n",
                rec("5", "status", "ana", ""),
                rec("3", "status", "ana", ""),
                rec("5", "status", "ana", "")
            ))
            .unwrap();
        let s = mb.look("w").unwrap().unwrap();
        let ids: Vec<&str> = s
            .entries
            .iter()
            .map(|e| e.value.get_str("id").unwrap())
            .collect();
        assert_eq!(ids, ["5", "3", "5"], "file order, never id order");
        // a reader at mark 4 has 5 (twice) unread and not 3
        mb.hold("w").unwrap().put_cursor("ana", None, "4").unwrap();
        let c = mb.cursor("w", "ana", None).unwrap().unwrap();
        let unread = s
            .entries
            .iter()
            .filter_map(|e| e.value.get("id"))
            .filter(|id| c.unread(id))
            .count();
        assert_eq!(unread, 2);
    });
}

#[test]
fn two_writers_at_once_both_succeed() {
    both("writers", |mb, _, _| {
        std::thread::scope(|scope| {
            for w in 0..2 {
                scope.spawn(move || {
                    for i in 0..150 {
                        let line = rec(&format!("{w}{i:04}"), "status", "ana", "");
                        mb.hold("w").unwrap().append(&line).unwrap();
                    }
                });
            }
        });
        let s = mb.look("w").unwrap().unwrap();
        assert_eq!(s.entries.len(), 300, "every append landed, none lost");
        assert!(s.corrupt.is_none());
    });
}

#[test]
fn watch_follows_only_what_arrives_after_it_began() {
    both("follow", |mb, _, _| {
        mb.hold("w")
            .unwrap()
            .append(&rec("60", "status", "ana", ""))
            .unwrap();
        let mut f = mb.follow("w");
        assert!(
            f.new_lines().is_empty(),
            "the mail before the follow is not new"
        );
        mb.hold("w")
            .unwrap()
            .append(&format!(
                "{}\n{}",
                rec("61", "status", "ana", ""),
                rec("62", "status", "ana", "")
            ))
            .unwrap();
        let got: Vec<String> = f
            .new_lines()
            .into_iter()
            .map(|l| String::from_utf8(l).unwrap())
            .collect();
        assert_eq!(
            got,
            [
                rec("61", "status", "ana", ""),
                rec("62", "status", "ana", "")
            ]
        );
        assert!(f.new_lines().is_empty());
    });
}

/// A relay's ack can cut every line: what arrives next is new all the same,
/// and must be announced.
#[test]
fn watch_sees_what_arrives_after_the_mailbox_was_emptied() {
    both("follow-emptied", |mb, _, _| {
        let old: Vec<String> = (0..5)
            .map(|i| rec(&format!("7{i}"), "status", "ana", ""))
            .collect();
        mb.hold("w").unwrap().append(&old.join("\n")).unwrap();
        let mut f = mb.follow("w");
        mb.hold("w").unwrap().rewrite(b"").unwrap();
        assert!(f.new_lines().is_empty());
        let new = rec("80", "status", "ana", "");
        mb.hold("w").unwrap().append(&new).unwrap();
        assert_eq!(f.new_lines(), [new.into_bytes()]);
    });
}

/// A change is kept when its call returns, not when the hold ends: a sender
/// says "sent" on that answer.
#[test]
fn a_change_is_kept_when_its_call_returns() {
    both("kept", |mb, _, _| {
        let h = mb.hold("w").unwrap();
        h.append(&rec("90", "status", "ana", "")).unwrap();
        assert_eq!(mb.look("w").unwrap().unwrap().entries.len(), 1);
        h.put_cursor("ana", None, "90").unwrap();
        assert!(mb.cursor_named("w", "ana").unwrap().is_some());
        drop(h);
        assert_eq!(mb.look("w").unwrap().unwrap().entries.len(), 1);
    });
}

/// The first writers of a new folder, each to its own mailbox: whoever makes
/// the store, no one is turned away.
#[test]
fn the_first_writers_of_many_mailboxes_all_succeed() {
    for round in 0..15 {
        both(&format!("first-{round}"), |mb, _, _| {
            std::thread::scope(|scope| {
                for w in 0..8 {
                    scope.spawn(move || {
                        let ws = format!("w{w}");
                        for i in 0..3 {
                            let line = rec(&format!("{i}"), "status", "ana", "");
                            mb.hold(&ws).unwrap().append(&line).unwrap();
                            assert_eq!(mb.look(&ws).unwrap().unwrap().entries.len(), i + 1);
                        }
                    });
                }
            });
            assert_eq!(mb.workspaces().unwrap().len(), 8);
        });
    }
}

/// One mailbox held (a slow `cel inbox read`) keeps nobody from another.
#[test]
fn a_hold_is_of_one_mailbox() {
    both("hold-one", |mb, _, _| {
        let slow = mb.hold("w").unwrap();
        slow.append(&rec("91", "status", "ana", "")).unwrap();
        let t = std::time::Instant::now();
        mb.hold("other")
            .unwrap()
            .append(&rec("92", "status", "bo", ""))
            .unwrap();
        assert!(t.elapsed() < std::time::Duration::from_secs(10));
        drop(slow);
        assert!(mb.has_mail("w") && mb.has_mail("other"));
    });
}

#[test]
fn has_mail_is_the_size_test_not_the_existence_test() {
    both("has-mail", |mb, _, _| {
        assert!(!mb.has_mail("w"), "no mailbox, no mail");
        drop(mb.hold("w").unwrap());
        assert!(mb.exists("w"), "an empty mailbox exists");
        assert!(!mb.has_mail("w"), "but it holds no mail");
        mb.hold("w")
            .unwrap()
            .append(&rec("70", "status", "ana", ""))
            .unwrap();
        assert!(mb.has_mail("w"));
        assert_eq!(mb.workspaces().unwrap(), ["w"]);
        let raws: Vec<String> = mb
            .raw_lines("w", None)
            .unwrap()
            .into_iter()
            .map(|l| String::from_utf8(l.raw).unwrap())
            .collect();
        assert_eq!(raws, [rec("70", "status", "ana", "")]);
    });
}

/// The folder's entries, sorted.
fn listing(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

/// A reader over every workspace, as `cel inbox export --all-workspaces` walks
/// them: the workspaces in name order, each one's lines in its own file order.
/// Ids are unique within a workspace, not across them: `7` is an item of
/// `alpha` and of `gamma`, and a reader keeps both.
#[test]
fn a_reader_over_every_workspace_sees_name_order_then_file_order() {
    both("every-ws", |mb, _, _| {
        for (ws, id) in [
            ("gamma", "9"),
            ("alpha", "7"),
            ("beta", "3"),
            ("alpha", "2"),
            ("gamma", "7"),
            ("beta", "8"),
            ("alpha", "5"),
        ] {
            mb.hold(ws)
                .unwrap()
                .append(&rec(id, "status", "ana", ""))
                .unwrap();
        }
        assert_eq!(mb.workspaces().unwrap(), ["alpha", "beta", "gamma"]);
        let mut seen: Vec<String> = Vec::new();
        for ws in mb.workspaces().unwrap() {
            let lines = mb.raw_lines(&ws, None).unwrap();
            assert!(
                lines.windows(2).all(|p| p[0].seq < p[1].seq),
                "{ws}: positions rise in file order"
            );
            for e in mb.look(&ws).unwrap().unwrap().entries {
                seen.push(format!("{ws}:{}", e.value.get_str("id").unwrap()));
            }
        }
        assert_eq!(
            seen,
            ["alpha:7", "alpha:2", "alpha:5", "beta:3", "beta:8", "gamma:9", "gamma:7"]
        );
        // The positions are each implementation's own (a byte offset, a row);
        // `after` is exclusive in both.
        let alpha = mb.raw_lines("alpha", None).unwrap();
        let rest = mb.raw_lines("alpha", Some(alpha[0].seq)).unwrap();
        assert_eq!(
            rest.len(),
            2,
            "after the first line of alpha: its other two"
        );
        assert_eq!(rest[0].raw, alpha[1].raw);
    });
}

/// A read creates nothing: reading, counting, watching or listing a workspace
/// with no file leaves the folder as it was, and so does reading one with mail.
#[test]
fn reads_create_nothing_in_the_folder() {
    both("reads-create", |mb, dir, _| {
        mb.hold("live")
            .unwrap()
            .append(&rec("1", "status", "ana", ""))
            .unwrap();
        let before = listing(dir);
        assert!(!mb.exists("ghost"));
        assert!(!mb.has_mail("ghost"));
        assert!(mb.look("ghost").unwrap().is_none());
        assert!(mb.bytes("ghost").is_err());
        assert!(mb.raw_lines("ghost", None).is_err());
        assert!(mb.unread_index("ghost").unwrap().is_none());
        assert!(mb.record("ghost", 1).is_none());
        assert!(mb.cursor("ghost", "ana", None).unwrap().is_none());
        assert!(mb.cursors("ghost").unwrap().is_empty());
        assert!(mb.changed("ghost").is_none());
        assert!(mb.stamp("ghost").is_none());
        assert!(mb.follow("ghost").new_lines().is_empty());
        assert_eq!(mb.workspaces().unwrap(), ["live"]);
        assert_eq!(
            listing(dir),
            before,
            "reads of a missing workspace changed the folder"
        );
        assert_eq!(mb.look("live").unwrap().unwrap().entries.len(), 1);
        assert_eq!(mb.raw_lines("live", None).unwrap().len(), 1);
        assert!(mb.has_mail("live"));
        assert!(mb.follow("live").new_lines().is_empty());
        assert_eq!(
            listing(dir),
            before,
            "reads of a workspace with mail changed the folder"
        );
    });
}

/// One workspace's file is its own. A damaged file stops its workspace alone:
/// the error names the file, the workspace stays listed so a command over all of
/// them can say why, and the others read and write as before.
#[test]
fn a_damaged_file_stops_its_own_workspace_only() {
    let dir = folder("damaged", STORE);
    let s = Store::at(&dir);
    s.hold("alpha")
        .unwrap()
        .append(&rec("1", "status", "ana", ""))
        .unwrap();
    s.hold("beta")
        .unwrap()
        .append(&rec("2", "status", "ana", ""))
        .unwrap();
    let junk = b"this is text, not a store file\n".to_vec();
    std::fs::write(dir.join("gamma.db"), &junk).unwrap();
    let err = s.look("gamma").unwrap_err().to_string();
    assert!(err.contains("gamma.db"), "the error names the file: {err}");
    assert!(s.hold("gamma").is_err(), "a write to it is refused too");
    assert_eq!(s.workspaces().unwrap(), ["alpha", "beta", "gamma"]);
    assert_eq!(s.look("alpha").unwrap().unwrap().entries.len(), 1);
    s.hold("beta")
        .unwrap()
        .append(&rec("3", "status", "ana", ""))
        .unwrap();
    assert_eq!(s.look("beta").unwrap().unwrap().entries.len(), 2);
    assert_eq!(
        std::fs::read(dir.join("gamma.db")).unwrap(),
        junk,
        "the damaged file is left as it was"
    );
    std::fs::remove_dir_all(dir).unwrap();
}

/// A file that opens but is broken further in, a folder in its place and a link
/// to nothing: each read fails and names it, and each is listed with the
/// workspaces. None is taken for a workspace with no mail.
#[test]
fn a_file_that_cannot_be_read_is_an_error_that_names_it_never_no_mail() {
    let dir = folder("unreadable", STORE);
    let s = Store::at(&dir);
    let many: Vec<String> = (0..2000)
        .map(|i| rec(&format!("{i}"), "status", "ana", ""))
        .collect();
    s.hold("alpha").unwrap().append(&many.join("\n")).unwrap();
    let file = dir.join("alpha.db");
    // everything in the file and nothing in its log, which would be read instead
    rusqlite::Connection::open(&file)
        .unwrap()
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
        .unwrap();
    let mut b = std::fs::read(&file).unwrap();
    assert!(b.len() > 200_000, "the mail is well past the first pages");
    let n = b.len();
    b[60_000..n].fill(0xa5);
    std::fs::write(&file, &b).unwrap();
    std::fs::create_dir(dir.join("beta.db")).unwrap();
    std::os::unix::fs::symlink(dir.join("nowhere"), dir.join("gamma.db")).unwrap();
    assert_eq!(s.workspaces().unwrap(), ["alpha", "beta", "gamma"]);
    for ws in ["alpha", "beta", "gamma"] {
        for (what, err) in [
            ("look", s.look(ws).map(drop)),
            ("bytes", s.bytes(ws).map(drop)),
            ("raw_lines", s.raw_lines(ws, None).map(drop)),
            ("unread_index", s.unread_index(ws).map(drop)),
        ] {
            let e = err.expect_err(&format!("{what} of {ws}")).to_string();
            assert!(e.contains(&format!("{ws}.db")), "{what} of {ws}: {e}");
        }
    }
    std::fs::remove_dir_all(dir).unwrap();
}

/// A store file that is a link is read through it, as a mailbox file that is a
/// link is, and is listed with the others.
#[test]
fn a_mailbox_behind_a_link_is_read_and_listed() {
    both("linked", |mb, dir, kind| {
        mb.hold("w")
            .unwrap()
            .append(&rec("1", "status", "ana", ""))
            .unwrap();
        let name = if kind == FILES { "w.jsonl" } else { "w.db" };
        let away = dir.join("away");
        std::fs::create_dir(&away).unwrap();
        std::fs::rename(dir.join(name), away.join(name)).unwrap();
        if kind == STORE {
            // a store's newest mail can be in its log, which is found beside the file
            // itself and not beside the link
            std::fs::rename(dir.join("w.db-wal"), away.join("w.db-wal")).unwrap();
        }
        std::os::unix::fs::symlink(away.join(name), dir.join(name)).unwrap();
        assert_eq!(mb.workspaces().unwrap(), ["w"]);
        assert_eq!(mb.look("w").unwrap().unwrap().entries.len(), 1);
    });
}

/// Every cel command opens the mailbox and closes it again, and the last to
/// close a store tidies it up, with everyone else shut out while it does. A
/// reader that comes then waits; it never fails, and never says there is no mail.
#[test]
fn a_reader_waits_while_others_open_and_close_the_mailbox() {
    both("read-close", |mb, _, _| {
        mb.hold("w")
            .unwrap()
            .append(&rec("0", "status", "ana", ""))
            .unwrap();
        std::thread::scope(|scope| {
            for t in 0..2 {
                scope.spawn(move || {
                    for i in 0..60 {
                        let line = rec(&format!("{t}-{i}"), "status", "ana", "");
                        mb.hold("w").unwrap().append(&line).unwrap();
                    }
                });
            }
            for _ in 0..6 {
                scope.spawn(move || {
                    for _ in 0..400 {
                        let got = mb.look("w").expect("a read is never turned away");
                        assert!(!got.expect("the mailbox is there").entries.is_empty());
                    }
                });
            }
        });
        assert_eq!(mb.look("w").unwrap().unwrap().entries.len(), 121);
    });
}

/// A store file copied or renamed by hand names another workspace, and is
/// refused with both names. The file it was copied from is unaffected.
#[test]
fn a_file_copied_by_hand_is_refused_naming_both() {
    let dir = folder("copied", STORE);
    let s = Store::at(&dir);
    s.hold("alpha")
        .unwrap()
        .append(&rec("1", "status", "ana", ""))
        .unwrap();
    std::fs::copy(dir.join("alpha.db"), dir.join("delta.db")).unwrap();
    std::fs::copy(dir.join("alpha.db-wal"), dir.join("delta.db-wal")).unwrap();
    let err = s.look("delta").unwrap_err().to_string();
    assert!(
        err.contains("delta") && err.contains("alpha"),
        "names both: {err}"
    );
    assert_eq!(s.look("alpha").unwrap().unwrap().entries.len(), 1);
    std::fs::remove_dir_all(dir).unwrap();
}
