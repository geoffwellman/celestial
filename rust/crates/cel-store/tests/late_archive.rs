//! The archive points of b277, each on its own: a late archive line taken while
//! a bring-back stands open is recorded, so the next reconcile does not take it
//! again; and an archive whose last line has no newline gets one before the next
//! line is written to it, in the files and in the store.

mod common;

use cel_format::mailboxes::{Files, Mailboxes};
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
    let archive = std::fs::read_to_string(d.join(format!("{WS}.archive.jsonl"))).unwrap();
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
        std::fs::read(d.join(format!("{WS}.archive.jsonl"))).unwrap(),
        b"first\nsecond\n"
    );
    std::fs::remove_dir_all(d).unwrap();
}
