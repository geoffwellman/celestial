//! The closed files of a switched workspace (docs/mailbox-contract.md): a switch
//! closes each file of its workspace (mode 000) once the store is in charge, a
//! bring-back puts the modes it recorded back, and a kill inside an open of a
//! closed file leaves it readable by its owner until the next look closes it
//! again. The look is `reconcile`, which the steward runs. A kill is a real exit
//! at a named step (see `common`), so the modes are read after the process ended.

mod common;

use cel_store::holder::{holder, Holder};
use cel_store::switch::reconcile;
use common::*;
use std::fs::OpenOptions;
use std::os::unix::fs::PermissionsExt;

/// The child a parent test starts: `common::child_main` does its command.
#[test]
fn child() {
    child_main();
}

/// The read-time trap: closing a file and looking at its metadata move no access
/// time, and the owner can set one back at mode 000 (`touch -a`), so a script that
/// read a closed file before is still seen by the access time.
#[test]
fn closing_a_file_and_looking_at_it_move_no_access_time() {
    let d = folder("atime");
    seed(&d, WS);
    switch_it(&d, WS);
    let p = d.join("w.jsonl");
    let set = std::process::Command::new("/usr/bin/touch")
        .args(["-a", "-d", "2 days ago"])
        .arg(&p)
        .status()
        .unwrap();
    assert!(
        set.success(),
        "the owner sets the access time of a closed file"
    );
    assert_eq!(mode(&p), 0o000, "the file is closed");
    let then = std::fs::metadata(&p).unwrap().accessed().unwrap();
    assert!(
        then < std::time::SystemTime::now() - std::time::Duration::from_secs(86_400),
        "touch -a set the access time two days back"
    );
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o400)).unwrap();
    let _ = std::fs::metadata(&p).unwrap();
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o000)).unwrap();
    assert_eq!(
        std::fs::metadata(&p).unwrap().accessed().unwrap(),
        then,
        "a chmod and a stat move no access time"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// A workspace whose store is gone is refused before its closed mailbox is opened, by the
/// steward's look and by a reader and a writer. Opening it would move its change time, by
/// which a wait knows the trouble it has told of from a new one (cel-inbox's watch.rs): each
/// tick would then wake every idle agent of the workspace again.
#[test]
fn a_workspace_whose_store_is_gone_is_refused_without_opening_its_closed_mailbox() {
    use std::os::unix::fs::MetadataExt;
    let d = folder("refused-unopened");
    seed(&d, WS);
    switch_it(&d, WS);
    for f in ["w.db", "w.db-wal", "w.db-shm"] {
        let _ = std::fs::remove_file(d.join(f));
    }
    let changed = || {
        let m = std::fs::metadata(d.join("w.jsonl")).unwrap();
        (m.mode() & 0o777, m.ctime(), m.ctime_nsec())
    };
    let was = changed();
    assert_eq!(was.0, 0, "the mailbox is closed");
    // longer than a step of the clock a change time is taken from
    std::thread::sleep(std::time::Duration::from_millis(30));
    assert!(reconcile(&d, WS).is_err(), "the steward's look is refused");
    let mb = cel_store::mixed::open(&d);
    assert!(mb.hold(WS).is_err(), "a writer is refused");
    assert!(mb.follow(WS).new_lines().is_empty(), "a reader has nothing");
    assert_eq!(changed(), was, "none of them opened the closed mailbox");
    drop(mb);
    std::fs::remove_dir_all(d).unwrap();
}

/// The modes a switched and brought-back workspace has, as `seed` gave them.
fn assert_modes_as_seeded(d: &std::path::Path) {
    assert_eq!(mode(&d.join("w.jsonl")), 0o644, "the mailbox's mode");
    assert_eq!(
        mode(&d.join("w.archive.jsonl")),
        0o640,
        "the archive's mode"
    );
    assert_eq!(mode(&d.join("w.ana.cursor")), 0o640, "a cursor's mode");
}

/// `cel store verify` reads the workspace's cursors as well as its mailbox and
/// archive: a switched workspace's cursors are closed too, so the verify must read
/// them through the owner's read bit, as it does the other files.
#[test]
fn a_verify_of_a_switched_workspace_reads_its_closed_cursors() {
    let d = folder("verifies");
    seed(&d, WS);
    switch_it(&d, WS);
    let args: Vec<String> = ["verify", "--from", d.to_str().unwrap(), "--workspace", WS]
        .iter()
        .map(|s| s.to_string())
        .collect();
    assert_eq!(
        cel_store::cli::main(&args),
        0,
        "verify of a switched workspace"
    );
    for name in ["w.jsonl", "w.archive.jsonl", "w.ana.cursor"] {
        assert_eq!(
            mode(&d.join(name)),
            0o000,
            "{name} is closed again after the verify"
        );
    }
    std::fs::remove_dir_all(d).unwrap();
}

/// A kill inside verify's read window (the owner's read bit added to each closed file
/// while verify compares it with the store) leaves each file at most 0400: readable by
/// its owner, not writable. The next look closes them again.
#[test]
fn a_kill_inside_a_verify_that_reads_closed_files_leaves_them_at_most_0400_and_the_next_look_closes_them(
) {
    let d = folder("verifykill");
    seed(&d, WS);
    switch_it(&d, WS);
    killed_at(&d, "verify", "open-closed");
    for name in ["w.jsonl", "w.archive.jsonl", "w.ana.cursor"] {
        let m = mode(&d.join(name));
        assert_eq!(
            m & !0o400,
            0,
            "{name} is at most 0400 after the kill, but is {m:o}"
        );
    }
    done(reconcile(&d, WS), "reconcile");
    for name in ["w.jsonl", "w.archive.jsonl", "w.ana.cursor"] {
        assert_eq!(
            mode(&d.join(name)),
            0o000,
            "{name} is closed again by the next look"
        );
    }
    std::fs::remove_dir_all(d).unwrap();
}

/// A switch leaves every file of the workspace closed: the mailbox, the archive
/// and each cursor. A direct read of the mailbox fails, as a script that reads the
/// files itself must (root reads whatever its mode, so it is not asked).
#[test]
fn a_switch_closes_every_file_of_the_workspace() {
    let d = folder("closes");
    seed(&d, WS);
    switch_it(&d, WS);
    for name in ["w.jsonl", "w.archive.jsonl", "w.ana.cursor"] {
        assert_eq!(mode(&d.join(name)), 0o000, "{name} is closed");
    }
    if is_root() {
        eprintln!("(root reads a closed file whatever its mode: the direct read is not asked)");
    } else {
        assert!(
            std::fs::read(d.join("w.jsonl")).is_err(),
            "a script that reads the mailbox itself is refused"
        );
    }
    std::fs::remove_dir_all(d).unwrap();
}

/// What a switch says of the files: that they are closed, and how a person reads
/// the mail (the sentence no longer says "sealed read-only").
#[test]
fn a_switch_says_the_files_are_closed_and_how_to_read_the_mail() {
    let d = folder("says");
    seed(&d, WS);
    let said = switch_it(&d, WS);
    assert!(!said.contains("sealed read-only"), "{said}");
    assert!(said.contains("closed"), "{said}");
    assert!(said.contains("cel inbox export --workspace w"), "{said}");
    std::fs::remove_dir_all(d).unwrap();
}

/// A bring-back writes the bytes the store holds and puts back each file's mode.
#[test]
fn a_back_restores_the_bytes_and_the_modes_a_switch_recorded() {
    let d = folder("back-modes");
    seed(&d, WS);
    let bytes = std::fs::read(d.join("w.jsonl")).unwrap();
    switch_it(&d, WS);
    back_it(&d, WS);
    assert_eq!(std::fs::read(d.join("w.jsonl")).unwrap(), bytes);
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();
}

/// A switch after a bring-back closes the files again, and the bring-back after
/// that restores their modes again.
#[test]
fn a_switch_after_a_back_closes_the_files_again() {
    let d = folder("again");
    seed(&d, WS);
    switch_it(&d, WS);
    back_it(&d, WS);
    switch_it(&d, WS);
    assert_eq!(mode(&d.join("w.jsonl")), 0o000);
    back_it(&d, WS);
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();
}

/// A late writer that opened the mailbox before the switch still appends to it
/// through its descriptor, closed or not, and the reconcile takes the line.
#[test]
fn a_late_line_appended_through_a_descriptor_from_before_the_switch_is_taken() {
    let d = folder("late-fd");
    seed(&d, WS);
    let mut fd = OpenOptions::new()
        .append(true)
        .open(d.join("w.jsonl"))
        .unwrap();
    switch_it(&d, WS);
    late(
        &mut fd,
        r#"{"id":"2000","ts":"t","to":"root","from":"late","kind":"status","message":"a late writer"}"#,
    );
    drop(fd);
    let said = done(reconcile(&d, WS), "reconcile");
    assert!(said.contains("took 1 late line"), "{said}");
    std::fs::remove_dir_all(d).unwrap();
}

/// A kill inside the open of a closed file (the window in `modes`) leaves that
/// file at 0400: its owner can read it for a moment, nobody can write it. The next
/// look closes it again, and every other file was closed all along.
#[test]
fn a_kill_in_the_open_of_a_closed_file_leaves_it_readable_by_its_owner_and_the_next_look_closes_it()
{
    let d = folder("window");
    seed(&d, WS);
    switch_it(&d, WS);
    killed_at(&d, "reconcile", "open-closed");
    assert_eq!(
        mode(&d.join("w.jsonl")),
        0o400,
        "left open to its owner, never writable"
    );
    let look = run(&d, "reconcile");
    assert!(look.said.starts_with("CHILD said"), "{}", look.said);
    for name in ["w.jsonl", "w.archive.jsonl", "w.ana.cursor"] {
        assert_eq!(mode(&d.join(name)), 0o000, "{name} is closed by the look");
    }
    assert_eq!(holder(&d, WS).unwrap(), Holder::Store);
    std::fs::remove_dir_all(d).unwrap();
}

/// A workspace at 0444 from an older build (its files sealed read-only, not
/// closed) is closed by the look, and a bring-back works from closed files and
/// from 0444 files alike.
#[test]
fn a_workspace_at_0444_from_an_older_build_is_closed_by_the_look_and_back_works_from_both() {
    let d = folder("older-look");
    seed(&d, WS);
    switch_it(&d, WS);
    for name in ["w.jsonl", "w.archive.jsonl", "w.ana.cursor"] {
        std::fs::set_permissions(d.join(name), std::fs::Permissions::from_mode(0o444)).unwrap();
    }
    let look = run(&d, "reconcile");
    assert!(look.said.starts_with("CHILD said"), "{}", look.said);
    assert!(
        look.said.contains("closed"),
        "the look says it closed them: {}",
        look.said
    );
    assert_eq!(mode(&d.join("w.jsonl")), 0o000, "closed by the look");
    back_it(&d, WS);
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();

    let d = folder("older-back");
    seed(&d, WS);
    switch_it(&d, WS);
    for name in ["w.jsonl", "w.archive.jsonl", "w.ana.cursor"] {
        std::fs::set_permissions(d.join(name), std::fs::Permissions::from_mode(0o444)).unwrap();
    }
    back_it(&d, WS);
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();
}
