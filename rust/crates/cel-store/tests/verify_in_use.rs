//! `cel store verify` of a switched workspace, and of one the files hold
//! (docs/mailbox-contract.md, "Verify"). A switched workspace is checked against what
//! its switch sealed: mail, archive lines, moved cursors and resolutions that came
//! since are not differences. A record of before the switch that is changed, missing
//! or doubled, a sealed file that is shorter or changed, a line a writer appended
//! after the seal and reconcile has not taken, and a reader's place that went back or
//! is lost, are. A workspace the files hold keeps the strict comparison.
//!
//! Each test says in its comment what it is red on: main, or the mutation of
//! cel-store's verify that it catches.

mod common;

use cel_format::mailboxes::Mailboxes;
use cel_store::switch::reconcile;
use cel_store::{mixed, Store};
use common::*;
use std::fs::Permissions;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

/// The child a parent test starts: `common::child_main` does its command.
#[test]
fn child() {
    child_main();
}

/// `cel store verify --workspace` of the workspace in `d`: the command's exit status.
fn verify_rc(d: &Path) -> i32 {
    let args: Vec<String> = ["verify", "--from", d.to_str().unwrap(), "--workspace", WS]
        .iter()
        .map(|s| s.to_string())
        .collect();
    cel_store::main(&args)
}

/// The seed's workspace, switched in charge of its mail.
fn switched(name: &str) -> PathBuf {
    let d = folder(name);
    seed(&d, WS);
    switch_it(&d, WS);
    d
}

/// Runs `sql` on the store file: a test's own damage to the store.
fn damage(d: &Path, sql: &str) {
    rusqlite::Connection::open(d.join(format!("{WS}.db")))
        .unwrap()
        .execute_batch(sql)
        .unwrap();
}

/// The mailbox file as a test may write it: owner-writable for the test only, since a
/// switch closed it.
fn reopen_mailbox(d: &Path) -> PathBuf {
    let mail = d.join(format!("{WS}.jsonl"));
    std::fs::set_permissions(&mail, Permissions::from_mode(0o600)).unwrap();
    mail
}

/// Mail that came since the switch is whole, and the command exits 0.
/// Red on main: the store's lines past the seal are a difference there.
#[test]
fn mail_since_the_switch_is_whole() {
    let d = switched("since");
    let mb = mixed::open(&d);
    mb.hold(WS)
        .unwrap()
        .append(&line("9001", "status", "ana", "root", "came since"))
        .unwrap();
    mb.hold(WS)
        .unwrap()
        .append(&line("9002", "status", "bo", "root", "came since too"))
        .unwrap();
    assert_eq!(verify_rc(&d), 0, "mail since the switch");
    std::fs::remove_dir_all(d).unwrap();
}

/// A record of before the switch that the store changed is a difference.
/// Red under the mutation "a record the store changed is not compared".
#[test]
fn a_record_of_before_the_switch_changed_in_the_store_is_different() {
    let d = switched("changed");
    damage(
        &d,
        "UPDATE mail SET raw = replace(raw, 'steps back', 'was changed') WHERE raw LIKE '%steps back%';",
    );
    assert_eq!(verify_rc(&d), 1, "a changed record");
    std::fs::remove_dir_all(d).unwrap();
}

/// A record of before the switch that the store lost is a difference.
/// Red under the mutation "a record the store lacks is not compared".
#[test]
fn a_record_of_before_the_switch_missing_from_the_store_is_different() {
    let d = switched("missing");
    damage(&d, "DELETE FROM mail WHERE raw LIKE '%steps back%';");
    assert_eq!(verify_rc(&d), 1, "a missing record");
    std::fs::remove_dir_all(d).unwrap();
}

/// A record of before the switch the store has twice is a difference, even where
/// the copy sits after the seal.
/// Red under the mutation "a record the store has twice is not compared".
#[test]
fn a_record_of_before_the_switch_doubled_in_the_store_is_different() {
    let d = switched("doubled");
    damage(
        &d,
        "INSERT INTO mail (off, raw, rec, nl) SELECT \
         (SELECT off + length(CAST(raw AS BLOB)) + nl FROM mail ORDER BY seq DESC LIMIT 1), \
         raw, rec, nl FROM mail WHERE raw LIKE '%steps back%';",
    );
    assert_eq!(verify_rc(&d), 1, "a doubled record");
    std::fs::remove_dir_all(d).unwrap();
}

/// A reader's place moved forward since the switch is not a difference.
/// Red on main: the cursor's bytes differ from the file's.
#[test]
fn a_position_moved_forward_since_the_switch_is_not_a_difference() {
    let d = switched("forward");
    let mb = mixed::open(&d);
    mb.hold(WS)
        .unwrap()
        .put_cursor("ana", None, "1200")
        .unwrap();
    assert_eq!(verify_rc(&d), 0, "a position moved forward");
    std::fs::remove_dir_all(d).unwrap();
}

/// A mail resolved since the switch is not a difference: the resolution is a new
/// record and the decision it closes is before the seal, unchanged.
/// Red on main: the open items differ.
#[test]
fn a_mail_resolved_since_the_switch_is_not_a_difference() {
    let d = switched("resolved");
    let mb = mixed::open(&d);
    mb.hold(WS)
        .unwrap()
        .append(&resolution("9003", "1000"))
        .unwrap();
    assert_eq!(verify_rc(&d), 0, "a mail resolved since");
    std::fs::remove_dir_all(d).unwrap();
}

/// An archive made since the switch is not a difference: a record of before the
/// switch that moved from the mailbox to the archive, as prune moves it.
/// Red on main: the archive's bytes differ from the file's.
#[test]
fn an_archive_made_since_the_switch_is_not_a_difference() {
    let d = switched("archived");
    prune_steps_back(&d);
    assert_eq!(verify_rc(&d), 0, "an archive made since");
    std::fs::remove_dir_all(d).unwrap();
}

/// A reader's place that went back is a difference.
/// Green on main, where the byte comparison also refuses it. Red under the mutation
/// "a position that went back is not compared".
#[test]
fn a_position_gone_back_is_different() {
    let d = switched("back-position");
    let mb = mixed::open(&d);
    mb.hold(WS)
        .unwrap()
        .put_cursor("ana", None, "1000")
        .unwrap();
    assert_eq!(verify_rc(&d), 1, "a position gone back");
    std::fs::remove_dir_all(d).unwrap();
}

/// A reader's place the files have and the store lost is a difference.
/// Red under the mutation "a cursor the store lacks is not compared".
#[test]
fn a_position_the_files_have_and_the_store_lost_is_different() {
    let d = switched("lost-position");
    damage(&d, "DELETE FROM cursor WHERE name = 'ana';");
    assert_eq!(verify_rc(&d), 1, "a lost position");
    std::fs::remove_dir_all(d).unwrap();
}

/// A reader's place the store holds as unread again: a hole below the files' place that the
/// files have read is a difference, and the reader is named.
/// Red on main: the store's holes are not compared.
#[test]
fn a_hole_the_files_have_read_is_different() {
    let d = switched("hole");
    damage(
        &d,
        "UPDATE cursor SET body = '1100' || char(10) || '1000' || char(10) WHERE name = 'ana';",
    );
    assert_eq!(verify_rc(&d), 1, "a record unread again in the store");
    std::fs::remove_dir_all(d).unwrap();
}

/// A hole the files have too is not a difference: the reader's place is the same in both.
/// Passes on main, which compares no holes; it is the other side of the test above.
#[test]
fn a_hole_the_files_have_too_is_not_a_difference() {
    let d = switched("hole-both");
    let cursor = d.join(format!("{WS}.ana.cursor"));
    std::fs::set_permissions(&cursor, Permissions::from_mode(0o600)).unwrap();
    put(&cursor, "1100\n1000\n", 0o640);
    damage(
        &d,
        "UPDATE cursor SET body = '1100' || char(10) || '1000' || char(10) WHERE name = 'ana';",
    );
    assert_eq!(verify_rc(&d), 0, "the same hole in both");
    std::fs::remove_dir_all(d).unwrap();
}

/// A cursor the switch sealed whose file is gone is a difference: the files no longer hold
/// that reader's place, and the store is not checked against the seal.
/// Red on main: only the cursor files that exist are walked.
#[test]
fn a_sealed_cursor_whose_file_is_gone_is_different() {
    let d = switched("sealed-gone");
    std::fs::remove_file(d.join(format!("{WS}.ana.cursor"))).unwrap();
    assert_eq!(verify_rc(&d), 1, "a sealed cursor with no file");
    std::fs::remove_dir_all(d).unwrap();
}

/// A cursor the switch sealed whose file and whose row are both gone is a difference.
/// Red on main: the same as the test above.
#[test]
fn a_sealed_cursor_with_neither_file_nor_row_is_different() {
    let d = switched("sealed-gone-row");
    std::fs::remove_file(d.join(format!("{WS}.root.ana.cursor"))).unwrap();
    damage(&d, "DELETE FROM cursor WHERE name = 'root.ana';");
    assert_eq!(
        verify_rc(&d),
        1,
        "a sealed cursor with neither file nor row"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// The `mode:` records the store holds: one per cursor file a switch sealed, and kept
/// until a switch that finishes takes it.
fn mode_records(d: &Path) -> Vec<String> {
    let c = rusqlite::Connection::open(d.join(format!("{WS}.db"))).unwrap();
    let mut st = c
        .prepare("SELECT key FROM meta WHERE key LIKE 'mode:%' ORDER BY key")
        .unwrap();
    st.query_map([], |r| r.get::<_, String>(0))
        .unwrap()
        .map(|k| k.unwrap())
        .collect()
}

/// A cursor file that a back gave back and a migrate then removed is not sealed by the next
/// switch, and the verify after it does not call that cursor gone; the other cursor keeps its
/// first mode through the back that follows.
/// Red on main: the first switch's record of the removed cursor stays, so every verify after
/// the second switch says the cursor is gone.
#[test]
fn a_cursor_removed_after_a_back_is_not_sealed_by_the_next_switch() {
    let d = folder("cursor-removed");
    seed(&d, WS);
    switch_it(&d, WS);
    back_it(&d, WS);
    std::fs::remove_file(d.join(format!("{WS}.ana.cursor"))).unwrap();
    switch_it(&d, WS);
    assert_eq!(verify_rc(&d), 0, "verify after the second switch");
    back_it(&d, WS);
    assert!(
        !d.join(format!("{WS}.ana.cursor")).exists(),
        "the removed cursor stays removed"
    );
    assert_eq!(
        mode(&d.join(format!("{WS}.root.ana.cursor"))),
        0o604,
        "the other cursor's first mode"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// A switch that fails at the commit that sets the store in charge leaves every mode record as
/// it was: the record of a cursor no longer there stays until a switch that finishes takes it.
/// Red under the mutation "the stale records go before the seal", which a failed switch keeps.
#[test]
fn a_switch_that_fails_at_its_last_commit_keeps_every_mode_record() {
    let d = folder("cursor-fail");
    seed(&d, WS);
    switch_it(&d, WS);
    back_it(&d, WS);
    std::fs::remove_file(d.join(format!("{WS}.ana.cursor"))).unwrap();
    let failed = ran(
        child_cmd(&d, "switch", &[], &[("CEL_STORE_FAIL", "in-charge-before")])
            .output()
            .unwrap(),
    );
    assert!(
        failed.said.starts_with("CHILD failed"),
        "the switch fails: {}",
        failed.said
    );
    assert!(
        mode_records(&d).contains(&format!("mode:{WS}.ana.cursor")),
        "the record stays after a failed switch: {:?}",
        mode_records(&d)
    );
    switch_it(&d, WS);
    assert_eq!(verify_rc(&d), 0, "verify after the switch that finishes");
    assert_eq!(
        mode_records(&d),
        vec![format!("mode:{WS}.root.ana.cursor")],
        "only the cursor there keeps its record"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// An archive line of before the switch that the store changed is a difference.
/// Red under the mutation "the archive file's lines are not compared" (the store's
/// archive rows still are).
#[test]
fn an_archive_line_of_before_the_switch_changed_in_the_store_is_different() {
    let d = switched("archive-changed");
    damage(
        &d,
        r#"UPDATE mail_archive SET raw = replace(raw, '"old"', '"OLD"');"#,
    );
    assert_eq!(verify_rc(&d), 1, "a changed archive line");
    std::fs::remove_dir_all(d).unwrap();
}

/// A sealed mailbox whose lines are reordered is a difference: the same records, but
/// the file is not what the switch sealed.
/// Red under the mutation "the sealed bytes are not compared".
#[test]
fn a_sealed_mailbox_reordered_is_different() {
    let d = switched("reordered");
    let mail = reopen_mailbox(&d);
    let mut lines: Vec<String> = String::from_utf8(read_as_cel(&mail).unwrap())
        .unwrap()
        .lines()
        .map(String::from)
        .collect();
    lines.reverse();
    std::fs::write(&mail, lines.join("\n") + "\n").unwrap();
    assert_eq!(verify_rc(&d), 1, "a reordered sealed mailbox");
    std::fs::remove_dir_all(d).unwrap();
}

/// A sealed mailbox shorter than the switch sealed it is a difference: records of
/// before the switch are missing from the file, though the store still has them.
/// Red under the mutation "the sealed bytes are not compared".
#[test]
fn a_sealed_mailbox_shorter_than_the_seal_is_different() {
    let d = switched("shorter");
    let mail = reopen_mailbox(&d);
    let text = String::from_utf8(read_as_cel(&mail).unwrap()).unwrap();
    let kept: String = text.lines().take(2).map(|l| format!("{l}\n")).collect();
    std::fs::write(&mail, kept).unwrap();
    assert_eq!(verify_rc(&d), 1, "a sealed mailbox cut short");
    std::fs::remove_dir_all(d).unwrap();
}

/// A line a writer appended to the sealed mailbox after the seal, which reconcile has
/// not taken, is a difference until reconcile takes it, and then is not.
/// Red under the mutation "a line past the seal is not compared".
#[test]
fn a_late_line_not_yet_taken_is_different_until_reconcile_takes_it() {
    let d = switched("late");
    let mail = reopen_mailbox(&d);
    let mut fd = std::fs::OpenOptions::new()
        .append(true)
        .open(&mail)
        .unwrap();
    writeln!(
        fd,
        "{}",
        line("9006", "status", "late", "root", "a late writer")
    )
    .unwrap();
    drop(fd);
    assert_eq!(verify_rc(&d), 1, "a late line the store lacks");
    done(reconcile(&d, WS), "reconcile");
    assert_eq!(verify_rc(&d), 0, "after reconcile takes it");
    std::fs::remove_dir_all(d).unwrap();
}

/// After a back the files are the authority again, and the store is judged as a copy:
/// a line only the store holds is a difference.
/// Red under the mutation "a workspace is judged switched when its mailbox has an import
/// record".
#[test]
fn a_switched_back_workspace_is_judged_as_its_files() {
    let d = switched("back");
    back_it(&d, WS);
    Store::at(&d)
        .hold(WS)
        .unwrap()
        .append(&line("9004", "status", "ana", "root", "in the store only"))
        .unwrap();
    assert_eq!(
        verify_rc(&d),
        1,
        "a line only the store holds, after a back"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// A workspace the files hold: a line only the store holds is still a difference.
/// Red under the mutation "a workspace the files hold is compared as a switched one".
#[test]
fn an_unswitched_workspace_with_an_extra_line_in_the_store_is_different() {
    let d = folder("unswitched");
    seed(&d, WS);
    let imported: Vec<String> = ["import", "--from", d.to_str().unwrap(), "--workspace", WS]
        .iter()
        .map(|s| s.to_string())
        .collect();
    assert_eq!(cel_store::main(&imported), 0, "the import");
    Store::at(&d)
        .hold(WS)
        .unwrap()
        .append(&line("9005", "status", "ana", "root", "in the store only"))
        .unwrap();
    assert_eq!(verify_rc(&d), 1, "an extra line in the store");
    std::fs::remove_dir_all(d).unwrap();
}
