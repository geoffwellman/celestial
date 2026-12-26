//! A message whose commit is still being flushed. SQLite writes a commit to the
//! store's log, flushes it, and shows it to readers last, through shared memory:
//! that wakes no watcher and changes no file's stamp. A reader woken by the log's
//! write must therefore not read before the commit is shown and take that for all
//! the mail there is: nothing would make it look again.

mod common;

use cel_format::mailboxes::Follow;
use cel_store::mixed;
use common::*;
use std::process::Child;
use std::time::{Duration, Instant};

const ID: &str = "1700000000000000300";

#[test]
fn child() {
    child_main();
}

/// A store with one message, and a process that starts to send another.
fn sending(name: &str) -> (std::path::PathBuf, impl FnOnce() -> Child) {
    let d = folder(name);
    seed(&d, WS);
    switch_it(&d, WS);
    let dir = d.clone();
    let start = move || {
        child_cmd(&dir, "send-slowly", &[], &[("KILL_ID", ID)])
            .spawn()
            .unwrap()
    };
    (d, start)
}

/// Returns while the send is in the store's log and not shown yet: the log was
/// empty, and its flush has only begun.
fn reached_the_log(d: &std::path::Path) {
    let log = d.join(format!("{WS}.db-wal"));
    let end = Instant::now() + Duration::from_secs(20);
    while std::fs::metadata(&log).map_or(0, |m| m.len()) == 0 {
        assert!(Instant::now() < end, "the send never reached the log");
        std::thread::sleep(Duration::from_millis(1));
    }
}

fn text(lines: Vec<Vec<u8>>) -> Vec<String> {
    lines
        .into_iter()
        .map(|l| String::from_utf8(l).unwrap())
        .collect()
}

#[test]
fn a_watch_tells_a_message_whose_commit_it_woke_for_before_it_was_shown() {
    let (d, start) = sending("under-way-follow");
    let mut f: Box<dyn Follow> = mixed::open(&d).follow(WS);
    assert!(f.new_lines().is_empty());
    let mut child = start();
    let mut got = Vec::new();
    // A look at every moment of the send, then for a while after it: nothing else
    // is written, so what the send's own changes did not show is never shown.
    while child.try_wait().unwrap().is_none() {
        got.extend(text(f.new_lines()));
        std::thread::sleep(Duration::from_millis(5));
    }
    child.wait().unwrap();
    let end = Instant::now() + Duration::from_secs(2);
    while Instant::now() < end {
        got.extend(text(f.new_lines()));
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(got, [line(ID, "status", "ana", "root", "sent")]);
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_read_begun_once_the_mark_moved_holds_the_message_that_moved_it() {
    let (d, start) = sending("under-way-read");
    let mb = mixed::open(&d);
    let _keep = mb.keep_open(WS);
    let before = mb.mark(WS);
    let mut child = start();
    reached_the_log(&d);
    assert_ne!(mb.mark(WS), before);
    let mail = String::from_utf8(mb.bytes(WS).unwrap()).unwrap();
    assert!(mail.contains(ID), "read without the message: {mail}");
    child.wait().unwrap();
    std::fs::remove_dir_all(d).unwrap();
}

/// Its lock goes with it, and what it had not committed was never sent: a watch
/// neither waits for it nor tells it, and tells the next message.
#[test]
fn a_sender_killed_while_its_commit_is_flushed_holds_nothing_up() {
    let (d, start) = sending("under-way-killed");
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    assert!(f.new_lines().is_empty());
    let mut child = start();
    reached_the_log(&d);
    child.kill().unwrap();
    child.wait().unwrap();
    let begun = Instant::now();
    assert!(f.new_lines().is_empty(), "a message that was never sent");
    assert!(
        begun.elapsed() < Duration::from_secs(5),
        "waited for the dead"
    );
    let next = line("1700000000000000400", "status", "ana", "root", "sent");
    mb.hold(WS).unwrap().append(&next).unwrap();
    assert_eq!(text(f.new_lines()), [next]);
    std::fs::remove_dir_all(d).unwrap();
}
