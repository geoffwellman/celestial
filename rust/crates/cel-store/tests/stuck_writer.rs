//! A writer that is stuck: frozen, or its flush hanging, as in a backup window. A
//! single read (a count, a list, the dashboard's export) answers after two seconds
//! with the mail as it is shown, and says that it was early. A watch and a wait
//! never settle on such an answer, and what keeps an answer by the files' stamps
//! sees them change once the stuck message is shown.

mod common;

use cel_format::mailboxes::Mailboxes;
use cel_store::mixed;
use common::*;
use std::path::{Path, PathBuf};
use std::process::Child;
use std::time::{Duration, Instant};

const ID: &str = "1700000000000000300";

#[test]
fn child() {
    child_main();
}

/// A sender of the message `id` whose flush of `of` (the `wal` or the `db`) takes
/// `ms`, once it has written its message to the log.
fn stuck_send(d: &Path, id: &str, of: &str, ms: &str) -> Child {
    let before = log_of(d);
    let child = child_cmd(
        d,
        "send-slowly",
        &[],
        &[("KILL_ID", id), ("FLUSH_OF", of), ("FLUSH_MS", ms)],
    )
    .spawn()
    .unwrap();
    reached_the_log(d, &before);
    child
}

/// A store with mail, and that sender.
fn stuck(name: &str, of: &str, ms: &str) -> (PathBuf, Child) {
    let d = folder(name);
    seed(&d, WS);
    switch_it(&d, WS);
    let child = stuck_send(&d, ID, of, ms);
    (d, child)
}

fn text(mb: &dyn Mailboxes) -> String {
    String::from_utf8(mb.bytes(WS).unwrap()).unwrap()
}

#[test]
fn a_read_answers_after_two_seconds_and_says_it_was_early() {
    let (d, mut child) = stuck("stuck-read", "wal", "9000");
    let mb = mixed::open(&d);
    let begun = Instant::now();
    let mail = text(mb.as_ref());
    let took = begun.elapsed();
    assert!(
        took > Duration::from_millis(1500) && took < Duration::from_secs(5),
        "{took:?}"
    );
    assert!(!mail.contains(ID) && !mail.is_empty(), "{mail}");
    // The reads after it do not wait again: a command makes many.
    let begun = Instant::now();
    for _ in 0..20 {
        mb.look(WS).unwrap().unwrap();
        mb.cursors(WS).unwrap();
        assert!(mb.exists(WS) && mb.has_mail(WS));
    }
    assert!(begun.elapsed() < Duration::from_secs(1));
    assert_eq!(mb.early(), [WS]);
    assert!(mb.early().is_empty(), "told once");
    assert!(child.try_wait().unwrap().is_none(), "the sender had ended");
    child.wait().unwrap();
    assert!(text(mb.as_ref()).contains(ID));
    assert!(mb.early().is_empty(), "nothing is under way");
    std::fs::remove_dir_all(d).unwrap();
}

/// The log's last write came before the flush, so nothing else would tell a reader
/// that keeps its answer by the stamps (the dashboard, a waiter) to look again.
#[test]
fn the_stamps_change_once_a_stuck_message_is_shown() {
    let (d, mut child) = stuck("stuck-stamp", "wal", "5000");
    let mb = mixed::open(&d);
    let _keep = mb.keep_open(WS);
    let kept = mb.mark(WS);
    assert!(!text(mb.as_ref()).contains(ID));
    child.wait().unwrap();
    assert!(text(mb.as_ref()).contains(ID));
    assert_ne!(mb.mark(WS), kept, "an early answer would be kept for good");
    std::fs::remove_dir_all(d).unwrap();
}

/// A reconcile writes mail as a send does: the lines a late writer left in the
/// sealed file.
#[test]
fn the_stamps_change_once_stuck_late_lines_are_shown() {
    let d = folder("stuck-late");
    seed(&d, WS);
    let mut fd = std::fs::OpenOptions::new()
        .append(true)
        .open(d.join(format!("{WS}.jsonl")))
        .unwrap();
    switch_it(&d, WS);
    late(&mut fd, &line(ID, "status", "ana", "root", "late"));
    let mb = mixed::open(&d);
    let _keep = mb.keep_open(WS);
    let before = log_of(&d);
    let mut child = child_cmd(&d, "reconcile-slowly", &[], &[("FLUSH_MS", "5000")])
        .spawn()
        .unwrap();
    reached_the_log(&d, &before);
    let kept = mb.mark(WS);
    assert!(!text(mb.as_ref()).contains(ID));
    assert_eq!(mb.early(), [WS]);
    child.wait().unwrap();
    assert!(text(mb.as_ref()).contains(ID));
    assert_ne!(mb.mark(WS), kept, "an early answer would be kept for good");
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_watch_tells_a_message_that_was_stuck_once_and_never_settles_without_it() {
    let (d, mut child) = stuck("stuck-watch", "wal", "6000");
    let mut f = mixed::open(&d).follow(WS);
    let end = Instant::now() + Duration::from_secs(20);
    let mut got = Vec::new();
    // Begun while the message was stuck, so it is old mail to this follow; the next
    // one is not.
    let next = line("1700000000000000400", "status", "ana", "root", "sent");
    child.wait().unwrap();
    mixed::open(&d).hold(WS).unwrap().append(&next).unwrap();
    while got.is_empty() && Instant::now() < end {
        got.extend(f.new_lines());
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(got, [next.into_bytes()]);

    // And one that is following when a message gets stuck tells it when it is shown.
    let other = "1700000000000000500";
    let mut child = stuck_send(&d, other, "wal", "5000");
    let mut got = Vec::new();
    let end = Instant::now() + Duration::from_secs(20);
    while got.is_empty() && Instant::now() < end {
        got.extend(f.new_lines());
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(
        got,
        [line(other, "status", "ana", "root", "sent").into_bytes()]
    );
    child.wait().unwrap();
    assert!(f.new_lines().is_empty(), "told once");
    std::fs::remove_dir_all(d).unwrap();
}

/// The last to close a store used to move its log into the database, two flushes
/// with every other reader and writer locked out.
#[test]
fn closing_a_store_flushes_nothing_that_locks_a_reader_out() {
    let (d, mut child) = stuck("stuck-close", "db", "8000");
    let mb = mixed::open(&d);
    let begun = Instant::now();
    while !text(mb.as_ref()).contains(ID) {
        assert!(begun.elapsed() < Duration::from_secs(5), "locked out");
    }
    child.wait().unwrap();
    assert!(
        begun.elapsed() < Duration::from_secs(5),
        "the close flushed the database"
    );
    // The log stays, and what it holds is the mail's.
    assert!(d.join(format!("{WS}.db-wal")).exists());
    assert!(text(mb.as_ref()).contains(ID));
    std::fs::remove_dir_all(d).unwrap();
}
