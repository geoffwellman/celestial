//! What a watch announces across a switch and a back. A follow begun on the
//! files or in the store keeps its place when the mail changes hands: each
//! message is announced once, none of the mail from before the follow began is
//! announced, and a look never reads a file a bring-back has sized but not yet
//! written. The kill test runs a real back killed at each of its steps.

mod common;

use cel_format::mailboxes::{Follow, Mailboxes};
use cel_store::mixed;
use common::*;

#[test]
fn child() {
    child_main();
}

#[test]
fn a_line_after_the_process_started_is_new_when_the_follow_begins_later_on_files() {
    let d = folder("begin-at-files");
    seed(&d, WS);
    let mb = mixed::open(&d);
    send(&*mb, "1700000000000000100"); // before the process started
    send(&*mb, "1700000000000000600"); // after it started, before the follow began
    let mut f = mb.follow(WS);
    f.begin_at("1700000000000000500");
    let got = look(&mut *f);
    assert_eq!(got.len(), 1, "the line after the start, once: {got:?}");
    assert!(got[0].contains("1700000000000000600"), "{got:?}");
    assert!(look(&mut *f).is_empty(), "announced once");
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_line_after_the_process_started_is_new_when_the_follow_begins_later_in_the_store() {
    let d = folder("begin-at-store");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    send(&*mb, "1700000000000000100");
    send(&*mb, "1700000000000000600");
    let mut f = mb.follow(WS);
    f.begin_at("1700000000000000500");
    let got = look(&mut *f);
    assert_eq!(got.len(), 1, "the line after the start, once: {got:?}");
    assert!(got[0].contains("1700000000000000600"), "{got:?}");
    assert!(look(&mut *f).is_empty(), "announced once");
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_restarted_watch_does_not_repeat_what_its_predecessor_announced() {
    let d = folder("begin-at-restart");
    seed(&d, WS);
    let mb = mixed::open(&d);
    let mut old = mb.follow(WS);
    send(&*mb, "1700000000000001000");
    assert_eq!(look(&mut *old).len(), 1);
    // Started two seconds later, as a hook restarts a watch.
    let mut new = mb.follow(WS);
    new.begin_at("1700000002000000000");
    assert!(
        look(&mut *new).is_empty(),
        "the predecessor's line is old now"
    );
    std::fs::remove_dir_all(d).unwrap();
}

fn msg(id: &str) -> String {
    line(id, "status", "ana", "root", "sent")
}

fn send(mb: &dyn Mailboxes, id: &str) {
    mb.hold(WS).unwrap().append(&msg(id)).unwrap();
}

/// A message that arrived in the past of the watch is told once; what is there
/// with an id that is no moment, or one still to come, is old: every install
/// starts every watch again.
#[test]
fn a_watch_that_begins_does_not_tell_mail_with_an_id_that_is_no_moment_or_still_to_come() {
    let d = folder("begin-at-odd");
    seed(&d, WS);
    let mb = mixed::open(&d);
    for id in ["1700000000000000100", "9100000000000000000", "legacy-7"] {
        send(&*mb, id);
    }
    let mut f = mb.follow(WS);
    f.begin_at("1700000000000000050");
    assert_eq!(look(&mut *f), [msg("1700000000000000100")]);
    send(&*mb, "1700000000000000200");
    assert_eq!(look(&mut *f), [msg("1700000000000000200")]);
    std::fs::remove_dir_all(d).unwrap();
}

/// An id from a clock ahead of this box, or one no clock made, marks no moment up
/// to now: the mail sent after it began has lower ids and is new all the same, when
/// a prune has moved the place and lines are found by id.
fn odd_ids_hide_no_later_mail(name: &str, in_store: bool, archived: bool) {
    let d = folder(name);
    seed(&d, WS);
    if in_store {
        switch_it(&d, WS);
    }
    let mb = mixed::open(&d);
    send(&*mb, "1700000000000000100");
    let odd = ["9100000000000000000", "legacy-7"].map(msg);
    if archived {
        let held = mb.hold(WS).unwrap();
        held.archive(format!("{}\n", odd.join("\n")).as_bytes())
            .unwrap();
    } else {
        for l in &odd {
            mb.hold(WS).unwrap().append(l).unwrap();
        }
    }
    let mut f = mb.follow(WS);
    assert!(look(&mut *f).is_empty());
    for id in ["1700000000000000200", "9200000000000000000", "legacy-8"] {
        send(&*mb, id);
        // The line before the new one goes, as a prune takes it: the place is gone.
        let text = String::from_utf8(mb.bytes(WS).unwrap()).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        let (last, before) = lines.split_last().unwrap();
        let (gone, kept) = before.split_last().unwrap();
        let held = mb.hold(WS).unwrap();
        held.archive(format!("{gone}\n").as_bytes()).unwrap();
        held.rewrite(format!("{}\n{last}\n", kept.join("\n")).as_bytes())
            .unwrap();
        drop(held);
        assert_eq!(look(&mut *f), [msg(id)], "{name}: the new one alone");
    }
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn an_id_no_clock_of_now_made_hides_no_later_mail_on_files() {
    odd_ids_hide_no_later_mail("odd-files", false, false);
    odd_ids_hide_no_later_mail("odd-files-archived", false, true);
}

#[test]
fn an_id_no_clock_of_now_made_hides_no_later_mail_in_the_store() {
    odd_ids_hide_no_later_mail("odd-store", true, false);
    odd_ids_hide_no_later_mail("odd-store-archived", true, true);
}

/// Asking a refused workspace opens its store and closes it, which wakes the
/// watch that asked. A look with nothing changed is therefore no look: the
/// workspace is asked again when its time has come, and at once when it changes.
#[test]
fn a_refused_workspace_is_asked_again_in_its_time_and_at_once_when_it_changes() {
    let d = folder("follow-refused");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    assert!(look(&mut *f).is_empty());
    assert_eq!(f.again_in(), None, "read: nothing to ask again");
    let db = d.join(format!("{WS}.db"));
    let kept = std::fs::read(&db).unwrap();
    for end in ["-wal", "-shm"] {
        let _ = std::fs::remove_file(d.join(format!("{WS}.db{end}")));
    }
    std::fs::remove_file(&db).unwrap();
    std::fs::write(&db, "not a database at all, whatever its name says").unwrap();
    let first = std::time::Duration::from_millis(500);
    for _ in 0..5 {
        assert!(look(&mut *f).is_empty());
        let wait = f.again_in().expect("refused: asked again");
        assert!(
            wait <= first,
            "a wake with nothing changed is no look: {wait:?}"
        );
    }
    std::thread::sleep(first);
    assert!(look(&mut *f).is_empty());
    assert!(f.again_in().unwrap() > first, "then after twice as long");
    std::fs::write(&db, kept).unwrap();
    assert!(look(&mut *f).is_empty(), "no old mail");
    assert_eq!(f.again_in(), None, "read again at once, not in its time");
    std::fs::remove_dir_all(d).unwrap();
}

/// What a look announces, as text.
fn look(f: &mut dyn Follow) -> Vec<String> {
    f.new_lines()
        .into_iter()
        .map(|l| String::from_utf8(l).unwrap())
        .collect()
}

#[test]
fn a_follow_begun_on_the_files_announces_a_message_sent_across_a_switch_once() {
    let d = folder("follow-switch");
    seed(&d, WS);
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    send(&*mb, "2001");
    switch_it(&d, WS);
    send(&*mb, "2002");
    assert_eq!(look(&mut *f), [msg("2001"), msg("2002")]);
    assert!(look(&mut *f).is_empty(), "each message is announced once");
    std::fs::remove_dir_all(d).unwrap();
}

/// The store file is lost, and a person does what the refusal says: makes the
/// mailbox writable again. A watch that was running does not go through the old
/// mail again, and announces what comes next.
#[test]
fn a_follow_whose_store_is_gone_goes_on_from_the_end_of_the_file() {
    let d = folder("follow-store-gone");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    send(&*mb, "2001");
    assert_eq!(look(&mut *f), [msg("2001")]);
    for end in ["", "-wal", "-shm"] {
        let _ = std::fs::remove_file(d.join(format!("{WS}.db{end}")));
    }
    assert!(look(&mut *f).is_empty(), "refused: nothing is announced");
    let p = d.join(format!("{WS}.jsonl"));
    let text = String::from_utf8(read_as_cel(&p).unwrap()).unwrap();
    std::fs::remove_file(&p).unwrap();
    put(&p, &text, 0o644);
    assert!(look(&mut *f).is_empty(), "none of the old mail");
    send(&*mb, "2002");
    assert_eq!(look(&mut *f), [msg("2002")]);
    std::fs::remove_dir_all(d).unwrap();
}

/// The watch above, and the archive is still closed after it: the follow reads a
/// closed archive through its read window, which puts the closed mode back.
#[test]
fn a_follow_of_a_store_that_is_gone_leaves_the_closed_archive_closed() {
    let d = folder("follow-archive-closed");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    send(&*mb, "2001");
    assert_eq!(look(&mut *f), [msg("2001")]);
    for end in ["", "-wal", "-shm"] {
        let _ = std::fs::remove_file(d.join(format!("{WS}.db{end}")));
    }
    assert!(look(&mut *f).is_empty(), "refused: nothing is announced");
    let p = d.join(format!("{WS}.jsonl"));
    let text = String::from_utf8(read_as_cel(&p).unwrap()).unwrap();
    std::fs::remove_file(&p).unwrap();
    put(&p, &text, 0o644);
    assert!(look(&mut *f).is_empty(), "none of the old mail");
    send(&*mb, "2002");
    assert_eq!(look(&mut *f), [msg("2002")]);
    assert_eq!(
        mode(&d.join(format!("{WS}.archive.jsonl"))),
        0o000,
        "the archive is closed after the follow"
    );
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_follow_begun_in_the_store_announces_a_message_sent_across_a_back_once() {
    let d = folder("follow-back");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    send(&*mb, "2001");
    back_it(&d, WS);
    send(&*mb, "2002");
    assert_eq!(look(&mut *f), [msg("2001"), msg("2002")]);
    assert!(look(&mut *f).is_empty(), "each message is announced once");
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_follow_across_a_switch_and_a_back_sees_each_message_once() {
    let d = folder("follow-both");
    seed(&d, WS);
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    switch_it(&d, WS);
    assert!(look(&mut *f).is_empty(), "the switch brings no new mail");
    send(&*mb, "2001");
    assert_eq!(look(&mut *f), [msg("2001")]);
    back_it(&d, WS);
    assert!(look(&mut *f).is_empty(), "the back brings no new mail");
    send(&*mb, "2002");
    assert_eq!(look(&mut *f), [msg("2002")]);
    assert!(look(&mut *f).is_empty());
    std::fs::remove_dir_all(d).unwrap();
}

/// A look at each step of a back, killed there: the follow never announces a
/// line twice and never misses one, whichever holder answers it, and the
/// files are not read while they are sized but not written.
#[test]
fn a_follow_that_looks_at_every_kill_point_of_a_back_sees_no_line_twice_or_none_missing() {
    for step in BACK_STEPS {
        for begun_in_store in [false, true] {
            let d = folder(&format!("follow-kill-{step}-{begun_in_store}"));
            seed(&d, WS);
            let mb = mixed::open(&d);
            let mut f;
            if begun_in_store {
                switch_it(&d, WS);
                f = mb.follow(WS);
            } else {
                f = mb.follow(WS);
                switch_it(&d, WS);
            }
            let mut said: Vec<String> = Vec::new();
            send(&*mb, "2001");
            killed_at(&d, "back", step);
            said.extend(look(&mut *f));
            send(&*mb, "2002");
            said.extend(look(&mut *f));
            back_it(&d, WS);
            said.extend(look(&mut *f));
            send(&*mb, "2003");
            said.extend(look(&mut *f));
            assert_eq!(
                said,
                [msg("2001"), msg("2002"), msg("2003")],
                "killed at {step} (begun in the store: {begun_in_store})"
            );
            std::fs::remove_dir_all(d).unwrap();
        }
    }
}

/// A watch that begins while its store is refused cannot tell where it was. It
/// announces nothing while the store is refused; once it can be read, it says it
/// lost its place (once), and announces only the mail sent from then on.
#[test]
fn a_follow_that_began_while_its_store_was_refused_reports_that_it_lost_its_place() {
    let d = folder("follow-lost");
    seed(&d, WS);
    switch_it(&d, WS);
    let db = d.join(format!("{WS}.db"));
    let kept = d.join("kept.db");
    std::fs::copy(&db, &kept).unwrap();
    std::fs::remove_file(&db).unwrap();
    let mb = mixed::open(&d);
    let mut f = mb.follow(WS);
    assert!(look(&mut *f).is_empty(), "refused: nothing is announced");
    assert!(!f.lost(), "it has not begun again yet");
    std::fs::copy(&kept, &db).unwrap();
    assert!(
        look(&mut *f).is_empty(),
        "no mail is announced by beginning again"
    );
    assert!(f.lost(), "it says it lost its place");
    assert!(!f.lost(), "it says so once");
    send(&*mb, "2001");
    assert_eq!(look(&mut *f), [msg("2001")]);
    std::fs::remove_dir_all(d).unwrap();
}
