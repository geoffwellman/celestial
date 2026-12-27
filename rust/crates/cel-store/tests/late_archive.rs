//! The archive points of b277, each on its own: a late archive line taken while
//! a bring-back stands open is recorded, so the next reconcile does not take it
//! again; and an archive whose last line has no newline gets one before the next
//! line is written to it, in the files and in the store.

mod common;

use cel_format::mailboxes::{Files, Mailboxes};
use cel_store::mixed;
use cel_store::switch::reconcile;
use cel_store::Store;
use common::*;

#[test]
fn child() {
    child_main();
}

/// A bring-back that stopped with no archive when it began, and a late writer
/// that then creates the archive. The late line is taken once: the second
/// reconcile, still during the open bring-back, takes nothing.
#[test]
fn a_late_archive_line_taken_during_an_open_bring_back_is_taken_once() {
    let d = folder("late-archive-open");
    seed(&d, WS);
    std::fs::remove_file(d.join(format!("{WS}.archive.jsonl"))).unwrap();
    switch_it(&d, WS);
    killed_at(&d, "back", "begun");
    let late_line = line("5000", "status", "ana", "root", "late archive line");
    std::fs::write(
        d.join(format!("{WS}.archive.jsonl")),
        format!("{late_line}\n"),
    )
    .unwrap();
    let first = done(reconcile(&d, WS), "reconcile");
    assert!(first.contains("took 1 late archive line"), "first: {first}");
    let second = done(reconcile(&d, WS), "reconcile");
    assert!(
        !second.contains("took"),
        "the second reconcile took the line again: {second}"
    );
    back_it(&d, WS);
    let archive =
        String::from_utf8(read_as_cel(&d.join(format!("{WS}.archive.jsonl"))).unwrap()).unwrap();
    assert_eq!(
        archive.matches("\"id\":\"5000\"").count(),
        1,
        "the archive holds the late line once: {archive}"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// The store: an archive line whose last line has no newline. The next line
/// is written after the newline, as two records, not one.
#[test]
fn a_store_archive_line_written_after_one_without_a_newline_starts_its_own_line() {
    let d = folder("archive-newline-store");
    let s = Store::at(&d);
    let held = s.hold(WS).unwrap();
    held.archive(b"first").unwrap();
    held.archive(b"second\n").unwrap();
    drop(held);
    assert_eq!(s.archive_bytes(WS).unwrap(), b"first\nsecond\n");
    std::fs::remove_dir_all(d).unwrap();
}

/// The files: the same, for a `<ws>.archive.jsonl` the files hold.
#[test]
fn a_file_archive_line_written_after_one_without_a_newline_starts_its_own_line() {
    let d = folder("archive-newline-files");
    let files = Files::open(&d);
    let held = files.hold(WS).unwrap();
    std::fs::write(d.join(format!("{WS}.archive.jsonl")), b"first").unwrap();
    held.archive(b"second\n").unwrap();
    drop(held);
    assert_eq!(
        read_as_cel(&d.join(format!("{WS}.archive.jsonl"))).unwrap(),
        b"first\nsecond\n"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// On files: an archive whose last line has no newline when a follow begins holds
/// the newest id. That line is old mail, so when a prune finishes it, the follow
/// must not announce it.
#[test]
fn an_archive_line_unfinished_at_the_begin_is_old_mail_on_files() {
    let d = folder("archive-unfinished-files");
    seed(&d, WS);
    std::fs::write(
        d.join(format!("{WS}.archive.jsonl")),
        line("2000", "status", "ana", "root", "archived"),
    )
    .unwrap();
    let mut f = mixed::open(&d).follow(WS);
    let files = Files::open(&d);
    let held = files.hold(WS).unwrap();
    held.archive(
        format!(
            "{}\n",
            line("1150", "status", "ana", "root", "archived early")
        )
        .as_bytes(),
    )
    .unwrap();
    drop(held);
    let lines = f.new_lines();
    assert!(
        lines.is_empty(),
        "old mail announced: {:?}",
        lines
            .iter()
            .map(|l| String::from_utf8_lossy(l).into_owned())
            .collect::<Vec<_>>()
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// In the store: the same, whatever a later archive write does to its newline.
#[test]
fn an_archive_line_unfinished_at_the_begin_is_old_mail_in_the_store() {
    let d = folder("archive-unfinished-store");
    seed(&d, WS);
    switch_it(&d, WS);
    let s = Store::at(&d);
    let held = s.hold(WS).unwrap();
    held.archive(line("2000", "status", "ana", "root", "archived").as_bytes())
        .unwrap();
    drop(held);
    let mut f = mixed::open(&d).follow(WS);
    let held = s.hold(WS).unwrap();
    held.archive(
        format!(
            "{}\n",
            line("1150", "status", "ana", "root", "archived early")
        )
        .as_bytes(),
    )
    .unwrap();
    drop(held);
    let lines = f.new_lines();
    assert!(
        lines.is_empty(),
        "old mail announced: {:?}",
        lines
            .iter()
            .map(|l| String::from_utf8_lossy(l).into_owned())
            .collect::<Vec<_>>()
    );
    std::fs::remove_dir_all(d).unwrap();
}
