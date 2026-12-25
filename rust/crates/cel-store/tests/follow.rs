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
