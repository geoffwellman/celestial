//! A verify that compares a switched workspace while something else runs
//! (docs/mailbox-contract.md): a back, a steward's look, a second verify. Each
//! test pauses the verify at the `verify-reading` step, just before it reads the
//! files for the meaning, and the other process runs in that pause. No sleeps
//! decide anything: a pause writes its mark and waits for its go file.

mod common;

use cel_store::mixed;
use cel_store::switch::reconcile;
use common::*;
use std::path::Path;
use std::process::Child;
use std::time::{Duration, Instant};

/// The child a parent test starts: `common::child_main` does its command.
#[test]
fn child() {
    child_main();
}

/// Waits until a pause has written its mark at `p`, or fails after ten seconds.
fn wait_at(p: &Path) {
    let end = Instant::now() + Duration::from_secs(10);
    while !p.exists() {
        assert!(Instant::now() < end, "{} never appeared", p.display());
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn touch(p: &Path) {
    std::fs::write(p, "").unwrap();
}

/// A `verify` child that pauses before it reads the files for the meaning.
fn paused_verify(d: &Path, mark: &Path, go: &Path) -> Child {
    paused_verify_at(d, "verify-reading", mark, go)
}

/// A `verify` child that pauses at `step`.
fn paused_verify_at(d: &Path, step: &str, mark: &Path, go: &Path) -> Child {
    child_cmd(
        d,
        "verify",
        &[
            ("CEL_STORE_PAUSE", Path::new(step)),
            ("CEL_STORE_MARK", mark),
            ("CEL_STORE_GO", go),
        ],
        &[],
    )
    .spawn()
    .unwrap()
}

/// A verify paused before its reads, then a whole back, then the verify goes on:
/// the back leaves the files in charge with their recorded modes, the verify
/// passes, the mail reads and writes at once, and no file is left closed.
#[test]
fn a_back_during_a_verify_leaves_the_files_open_for_the_files_and_the_mail_usable() {
    let d = folder("verify-back");
    seed(&d, WS);
    switch_it(&d, WS);
    let (m, g) = (d.join("mark"), d.join("go"));
    let verify = paused_verify(&d, &m, &g);
    wait_at(&m);
    back_it(&d, WS);
    touch(&g);
    assert_eq!(
        ran(verify.wait_with_output().unwrap()).said,
        "CHILD said verified",
        "the verify passes"
    );
    let mb = mixed::open(&d);
    assert!(
        mb.raw_lines(WS, None).is_ok(),
        "cel reads the mail after the verify"
    );
    mb.hold(WS)
        .unwrap()
        .append(&line("9001", "status", "ana", "root", "after the verify"))
        .unwrap();
    for name in ["w.jsonl", "w.archive.jsonl", "w.ana.cursor"] {
        assert_ne!(
            mode(&d.join(name)),
            0o000,
            "{name} is closed while the files hold the mail"
        );
    }
    std::fs::remove_dir_all(d).unwrap();
}

/// A steward's look (a reconcile of a store in charge, which closes files a reader
/// left open) inside a verify is not a failure of that verify.
#[test]
fn a_steward_look_inside_a_verify_is_not_a_failure_of_that_verify() {
    let d = folder("verify-steward");
    seed(&d, WS);
    switch_it(&d, WS);
    let (m, g) = (d.join("mark"), d.join("go"));
    let verify = paused_verify(&d, &m, &g);
    wait_at(&m);
    done(reconcile(&d, WS), "reconcile");
    touch(&g);
    assert_eq!(
        ran(verify.wait_with_output().unwrap()).said,
        "CHILD said verified",
        "the verify passes"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// A prune between the two store reads of a verify (a record of before the switch moves from
/// the mailbox to the archive) is not counted twice: the verify reads one moment of the store.
/// Red under the mutation "the store is read without one transaction": each read then sees
/// the prune, so the record is counted in the mailbox and again in the archive.
#[test]
fn a_prune_between_the_reads_of_a_verify_is_not_a_difference() {
    let d = folder("verify-prune");
    seed(&d, WS);
    switch_it(&d, WS);
    let (m, g) = (d.join("mark"), d.join("go"));
    let verify = paused_verify_at(&d, "verify-between-reads", &m, &g);
    wait_at(&m);
    prune_steps_back(&d);
    touch(&g);
    assert_eq!(
        ran(verify.wait_with_output().unwrap()).said,
        "CHILD said verified",
        "the verify passes"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// A second verify run while a first one is paused inside the same comparison
/// passes, and so does the first one after it.
#[test]
fn a_second_verify_inside_the_window_of_a_first_passes() {
    let d = folder("verify-second");
    seed(&d, WS);
    switch_it(&d, WS);
    let (m, g) = (d.join("mark"), d.join("go"));
    let first = paused_verify(&d, &m, &g);
    wait_at(&m);
    let second = child_cmd(&d, "verify", &[], &[]).output().unwrap();
    assert_eq!(
        ran(second).said,
        "CHILD said verified",
        "the second verify passes"
    );
    touch(&g);
    assert_eq!(
        ran(first.wait_with_output().unwrap()).said,
        "CHILD said verified",
        "the first verify passes"
    );
    std::fs::remove_dir_all(d).unwrap();
}
