//! The round trip (protocol 2): a workspace is switched to the store, used
//! there the way cel-inbox uses its mailboxes (send, read, resolve, prune),
//! brought back to the files, and compared with what the store held. Every
//! step runs in a scratch folder; nothing touches the box's inbox.

mod common;

use cel_format::mailboxes::{Files, Mailboxes};
use cel_store::{mixed, Store};
use common::*;

#[test]
fn a_switched_workspace_used_in_the_store_comes_back_as_the_store_held_it() {
    let d = folder("round-trip");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    use_it(&*mb, WS);
    let store = Store::at(&d);
    let held_mail = store.bytes(WS).unwrap();
    let held_archive = store.archive_bytes(WS).unwrap();
    let held_ids = ids(&*mb, WS);
    let held_root = mb.cursor(WS, "root", None).unwrap().unwrap().mark;

    back_it(&d, WS);

    assert_eq!(
        std::fs::read(d.join("w.jsonl")).unwrap(),
        held_mail,
        "the mailbox bytes"
    );
    assert_eq!(
        std::fs::read(d.join("w.archive.jsonl")).unwrap(),
        held_archive,
        "the archive bytes"
    );
    assert_eq!(mode(&d.join("w.jsonl")), 0o644, "the mailbox's mode");
    assert_eq!(
        mode(&d.join("w.archive.jsonl")),
        0o640,
        "the archive's mode"
    );
    assert_eq!(mode(&d.join("w.ana.cursor")), 0o640, "a cursor's mode");
    assert_eq!(mode(&d.join("w.root.ana.cursor")), 0o604, "a cursor's mode");
    let files = Files::open(&d);
    assert_eq!(
        ids(&*files, WS),
        held_ids,
        "a protocol-1 reader sees the same records"
    );
    assert_eq!(
        files.cursor(WS, "root", None).unwrap().unwrap().mark,
        held_root
    );
    let mut watcher = files.follow(WS);
    assert!(
        watcher.new_lines().is_empty(),
        "a watcher started now announces nothing old"
    );
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_mailbox_that_got_no_mail_comes_back_with_the_same_sha256() {
    let d = folder("quiet");
    seed(&d, WS);
    let before = sha(&d.join("w.jsonl"));
    switch_it(&d, WS);
    back_it(&d, WS);
    assert_eq!(sha(&d.join("w.jsonl")), before);
    std::fs::remove_dir_all(d).unwrap();
}
