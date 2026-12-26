//! What a follow says when it cannot read its mail (b279). A look that fails says
//! why and since when, keeps trying, and is cleared by the first look that reads
//! the mail or finds there is none. The mail that came meanwhile is announced once,
//! and nothing before the trouble is announced again. Each case runs on the files
//! (a program that opens them directly, `Files`) and, where the store has the mail,
//! on a switched workspace (`mixed`).

mod common;

use cel_format::mailboxes::{Files, Follow, Mailboxes};
use cel_store::mixed;
use common::*;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::mpsc;
use std::time::Duration;

fn msg(id: &str) -> String {
    line(id, "status", "ana", "root", "sent")
}

fn send(mb: &dyn Mailboxes, id: &str) {
    mb.hold(WS).unwrap().append(&msg(id)).unwrap();
}

/// What a look announces, as text.
fn look(f: &mut dyn Follow) -> Vec<String> {
    f.new_lines()
        .into_iter()
        .map(|l| String::from_utf8(l).unwrap())
        .collect()
}

fn chmod(p: &Path, bits: u32) {
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(bits)).unwrap();
}

/// The mailbox of a files workspace, with no permission for its owner.
#[test]
fn files_no_permission_is_trouble_until_it_reads_again() {
    let d = folder("trouble-files-perm");
    seed(&d, WS);
    let mb = Files::open(&d);
    let mut f = mb.follow(WS);
    send(&*mb, "2001");
    assert_eq!(look(&mut *f), [msg("2001")]);
    assert!(f.trouble().is_none(), "a read mailbox is no trouble");
    let mail = d.join(format!("{WS}.jsonl"));
    chmod(&mail, 0o000);
    assert!(look(&mut *f).is_empty());
    let t = f.trouble().expect("no permission is trouble");
    assert!(t.reason.contains("w.jsonl"), "names the file: {}", t.reason);
    assert!(
        t.reason.contains("Permission denied"),
        "says what the system said: {}",
        t.reason
    );
    chmod(&mail, 0o644);
    send(&*mb, "2002");
    assert_eq!(
        look(&mut *f),
        [msg("2002")],
        "the mail that came meanwhile, once"
    );
    assert!(f.trouble().is_none(), "cleared by the look that reads");
    assert!(look(&mut *f).is_empty(), "nothing old is told again");
    std::fs::remove_dir_all(d).unwrap();
}

/// A switched workspace whose store file has no permission for its owner.
#[test]
fn a_store_with_no_permission_is_trouble_until_it_reads_again() {
    if is_root() {
        eprintln!("(root opens a store whatever its mode: the permission case is not asked)");
        return;
    }
    let d = folder("trouble-store-perm");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    send(&*mb, "2001");
    assert_eq!(look(&mut *f), [msg("2001")]);
    let db = d.join(format!("{WS}.db"));
    let bits = mode(&db);
    chmod(&db, 0o000);
    assert!(look(&mut *f).is_empty());
    let t = f.trouble().expect("a store with no permission is trouble");
    assert!(t.reason.contains("w.db"), "names the file: {}", t.reason);
    chmod(&db, bits);
    send(&*mb, "2002");
    assert_eq!(look(&mut *f), [msg("2002")]);
    assert!(f.trouble().is_none());
    std::fs::remove_dir_all(d).unwrap();
}

/// A switched workspace whose store file is overwritten with something else.
#[test]
fn a_damaged_store_is_trouble_until_it_reads_again() {
    let d = folder("trouble-store-damaged");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    send(&*mb, "2001");
    assert_eq!(look(&mut *f), [msg("2001")]);
    let db = d.join(format!("{WS}.db"));
    let kept = std::fs::read(&db).unwrap();
    for end in ["-wal", "-shm"] {
        let _ = std::fs::remove_file(d.join(format!("{WS}.db{end}")));
    }
    std::fs::remove_file(&db).unwrap();
    std::fs::write(&db, "not a database at all, whatever its name says").unwrap();
    assert!(look(&mut *f).is_empty());
    let t = f.trouble().expect("a damaged store is trouble");
    assert!(t.reason.contains("w.db"), "names the file: {}", t.reason);
    std::fs::write(&db, kept).unwrap();
    send(&*mb, "2002");
    assert_eq!(look(&mut *f), [msg("2002")]);
    assert!(f.trouble().is_none());
    std::fs::remove_dir_all(d).unwrap();
}

/// A folder where the mailbox file should be: the read gives an error.
#[test]
fn a_folder_in_place_of_the_files_mailbox_is_trouble() {
    let d = folder("trouble-files-folder");
    seed(&d, WS);
    let mb = Files::open(&d);
    let mut f = mb.follow(WS);
    assert!(look(&mut *f).is_empty());
    let mail = d.join(format!("{WS}.jsonl"));
    std::fs::remove_file(&mail).unwrap();
    std::fs::create_dir(&mail).unwrap();
    assert!(look(&mut *f).is_empty());
    let t = f.trouble().expect("a read that gives an error is trouble");
    assert!(t.reason.contains("w.jsonl"), "names the file: {}", t.reason);
    assert!(
        t.reason.contains("Is a directory"),
        "says what the system said: {}",
        t.reason
    );
    std::fs::remove_dir(&mail).unwrap();
    seed(&d, WS);
    send(&*mb, "2003");
    assert_eq!(look(&mut *f), [msg("2003")]);
    assert!(f.trouble().is_none());
    std::fs::remove_dir_all(d).unwrap();
}

/// The first failed look's time is kept while the looks after it fail too.
#[test]
fn the_since_of_a_trouble_is_kept_across_failed_looks() {
    if is_root() {
        eprintln!("(root reads a mode 000 file: the permission case is not asked)");
        return;
    }
    let d = folder("trouble-since");
    seed(&d, WS);
    let mb = Files::open(&d);
    let mut f = mb.follow(WS);
    assert!(look(&mut *f).is_empty());
    let mail = d.join(format!("{WS}.jsonl"));
    chmod(&mail, 0o000);
    assert!(look(&mut *f).is_empty());
    let first = f.trouble().expect("trouble").since;
    std::thread::sleep(Duration::from_millis(60));
    assert!(look(&mut *f).is_empty());
    assert_eq!(f.trouble().expect("still trouble").since, first);
    chmod(&mail, 0o644);
    std::fs::remove_dir_all(d).unwrap();
}

/// A torn last line is a line a writer has not finished: not a failed read, and
/// announced once it is complete.
#[test]
fn a_torn_line_on_files_is_not_trouble() {
    let d = folder("trouble-torn");
    seed(&d, WS);
    let mb = Files::open(&d);
    let mut f = mb.follow(WS);
    assert!(look(&mut *f).is_empty());
    let mail = d.join(format!("{WS}.jsonl"));
    let kept = std::fs::read(&mail).unwrap();
    let mut torn = kept.clone();
    torn.extend_from_slice(b"{\"id\":\"2004\"");
    std::fs::write(&mail, &torn).unwrap();
    assert!(look(&mut *f).is_empty());
    assert!(f.trouble().is_none(), "a torn line is not a failed read");
    let mut whole = kept;
    whole.extend_from_slice(format!("{}\n", msg("2004")).as_bytes());
    std::fs::write(&mail, &whole).unwrap();
    assert_eq!(look(&mut *f), [msg("2004")]);
    assert!(f.trouble().is_none());
    std::fs::remove_dir_all(d).unwrap();
}

/// A workspace with no mailbox yet is not trouble, and its first mail is announced.
#[test]
fn a_mailbox_not_there_yet_is_not_trouble() {
    let d = folder("trouble-absent");
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    assert!(look(&mut *f).is_empty());
    assert!(f.trouble().is_none(), "not there is not trouble");
    send(&*mb, "2001");
    assert_eq!(look(&mut *f), [msg("2001")]);
    assert!(f.trouble().is_none());
    std::fs::remove_dir_all(d).unwrap();
}

/// A switch and a back under the follow are no trouble at any look.
#[test]
fn a_switch_and_a_back_under_the_follow_are_not_trouble() {
    let d = folder("trouble-switch");
    seed(&d, WS);
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    send(&*mb, "2001");
    assert_eq!(look(&mut *f), [msg("2001")]);
    switch_it(&d, WS);
    assert!(look(&mut *f).is_empty());
    assert!(f.trouble().is_none(), "after a switch");
    send(&*mb, "2002");
    assert_eq!(look(&mut *f), [msg("2002")]);
    back_it(&d, WS);
    assert!(look(&mut *f).is_empty());
    assert!(f.trouble().is_none(), "after a back");
    send(&*mb, "2003");
    assert_eq!(look(&mut *f), [msg("2003")]);
    assert!(f.trouble().is_none());
    std::fs::remove_dir_all(d).unwrap();
}

/// A writer that holds the store's write lock for a moment is waited for by a look:
/// the look reads the mail once it is shown, and no trouble is said.
#[test]
fn a_writer_holding_the_store_lock_for_a_moment_is_not_trouble() {
    let d = folder("trouble-lock");
    seed(&d, WS);
    switch_it(&d, WS);
    let db = d.join(format!("{WS}.db"));
    let (held_tx, held_rx) = mpsc::channel();
    let writer = std::thread::spawn(move || {
        let conn = rusqlite::Connection::open(&db).unwrap();
        conn.execute_batch("BEGIN IMMEDIATE").unwrap();
        held_tx.send(()).unwrap();
        std::thread::sleep(Duration::from_millis(800));
        conn.execute_batch("COMMIT").unwrap();
    });
    held_rx.recv().unwrap();
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    let _ = look(&mut *f);
    writer.join().unwrap();
    assert!(
        f.trouble().is_none(),
        "a lock held for a moment is no trouble"
    );
    std::fs::remove_dir_all(d).unwrap();
}
