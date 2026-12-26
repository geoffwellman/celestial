//! Kill points, races and refusals of switch, back and reconcile. A kill is a
//! real process exit at a named step (the test build's seam, never a sleep); a
//! race is two processes sequenced by a pause at a named step. Each test asserts
//! who is in charge after the kill, what the next run does, the bytes, and the
//! modes; the table in the report is these tests, step by step.

mod common;

use cel_format::mailboxes::Mailboxes;
use cel_store::holder::{holder, Holder};
use cel_store::switch::{back, reconcile, switch};
use cel_store::{mixed, Store};
use common::*;
use std::fs::{File, OpenOptions};
use std::path::Path;
use std::time::{Duration, Instant};

const LATE: &str =
    r#"{"id":"2000","ts":"t","to":"root","from":"late","kind":"status","message":"a late writer"}"#;

/// The child a parent test starts: `common::child_main` does its command.
#[test]
fn child() {
    child_main();
}

/// A late writer: a mailbox opened before the seal, which still writes after it.
fn writer(dir: &Path) -> File {
    OpenOptions::new()
        .append(true)
        .open(dir.join(format!("{WS}.jsonl")))
        .unwrap()
}

fn text(dir: &Path, name: &str) -> String {
    String::from_utf8(read_as_cel(&dir.join(name)).unwrap()).unwrap()
}

/// Waits until `p` exists, or fails after ten seconds.
fn wait_for(p: &Path) {
    let end = Instant::now() + Duration::from_secs(10);
    while !p.exists() {
        assert!(Instant::now() < end, "{} never appeared", p.display());
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn touch(p: &Path) {
    std::fs::write(p, "").unwrap();
}

/// The modes a switched and brought-back workspace has, as `seed` gave them.
fn assert_modes_as_seeded(d: &Path) {
    assert_eq!(mode(&d.join("w.jsonl")), 0o644, "the mailbox's mode");
    assert_eq!(
        mode(&d.join("w.archive.jsonl")),
        0o640,
        "the archive's mode"
    );
    assert_eq!(mode(&d.join("w.ana.cursor")), 0o640, "a cursor's mode");
    assert_eq!(mode(&d.join("w.root.ana.cursor")), 0o604, "a cursor's mode");
}

#[test]
fn a_switch_killed_at_each_step_is_finished_by_the_next_switch() {
    for step in ["imported", "verified", "sealed", "in-charge"] {
        let d = folder(&format!("switch-{step}"));
        seed(&d, WS);
        let before = text(&d, "w.jsonl");
        let mut fd = writer(&d);
        killed_at(&d, "switch", step);
        let want = if step == "in-charge" {
            Holder::Store
        } else {
            Holder::Files
        };
        assert_eq!(holder(&d, WS).unwrap(), want, "{step}: who is in charge");
        late(&mut fd, LATE);
        let second = run(&d, "switch");
        assert!(
            second.said.starts_with("CHILD said") || second.said.contains("already switched"),
            "{step}: the next switch: {}",
            second.said
        );
        assert_eq!(
            holder(&d, WS).unwrap(),
            Holder::Store,
            "{step}: switched after it"
        );
        back_it(&d, WS);
        assert_eq!(
            text(&d, "w.jsonl"),
            format!("{before}{LATE}\n"),
            "{step}: the late line is there once"
        );
        assert_modes_as_seeded(&d);
        std::fs::remove_dir_all(d).unwrap();
    }
}

/// Mail in the store: the send, read mark, resolution and prune of `use_it`
/// grow the mailbox; this one only prunes it, so the files shrink.
fn prune_two(mb: &dyn Mailboxes, ws: &str) {
    let text = String::from_utf8(mb.bytes(ws).unwrap()).unwrap();
    let (gone, kept): (Vec<&str>, Vec<&str>) = text
        .lines()
        .partition(|l| l.contains("\"id\":\"900\"") || l.contains("\"id\":\"1050\""));
    let held = mb.hold(ws).unwrap();
    held.archive(format!("{}\n", gone.join("\n")).as_bytes())
        .unwrap();
    held.rewrite(format!("{}\n", kept.join("\n")).as_bytes())
        .unwrap();
}

#[test]
fn a_back_killed_at_each_step_is_finished_by_the_next_back_with_no_line_doubled() {
    type Use = fn(&dyn Mailboxes, &str);
    let uses: [(&str, Use); 2] = [("grows", use_it), ("shrinks", prune_two)];
    for (shape, using) in uses {
        for step in BACK_STEPS {
            let d = folder(&format!("back-{shape}-{step}"));
            seed(&d, WS);
            let mut fd = writer(&d);
            switch_it(&d, WS);
            let mb = mixed::open(&d);
            using(&*mb, WS);
            let held = Store::at(&d).bytes(WS).unwrap();
            killed_at(&d, "back", step);
            let want = if step == "flipped" {
                Holder::Files
            } else {
                Holder::Store
            };
            assert_eq!(
                holder(&d, WS).unwrap(),
                want,
                "{shape} {step}: who is in charge"
            );
            late(&mut fd, LATE);
            let second = run(&d, "back");
            assert!(
                second.said.starts_with("CHILD said") || second.said.contains("not switched"),
                "{shape} {step}: the next back: {}",
                second.said
            );
            let mut want_bytes = held.clone();
            want_bytes.extend_from_slice(format!("{LATE}\n").as_bytes());
            assert_eq!(
                read_as_cel(&d.join("w.jsonl")).unwrap(),
                want_bytes,
                "{shape} {step}: the store's lines and the late line, the late line once"
            );
            assert_modes_as_seeded(&d);
            std::fs::remove_dir_all(d).unwrap();
        }
    }
}

/// A switch that stopped after its seal leaves the files in charge, and nobody can
/// write to them. A bring-back unseals them as they were, and then leaves them alone.
#[test]
fn a_back_unseals_what_a_stopped_switch_sealed() {
    let d = folder("back-stopped-switch");
    seed(&d, WS);
    let before = read_as_cel(&d.join("w.jsonl")).unwrap();
    killed_at(&d, "switch", "sealed");
    assert_eq!(holder(&d, WS).unwrap(), Holder::Files);
    assert_eq!(mode(&d.join("w.jsonl")) & 0o777, 0o444);
    let said = back_it(&d, WS);
    assert!(said.contains("writable again"), "{said}");
    assert_modes_as_seeded(&d);
    assert_eq!(read_as_cel(&d.join("w.jsonl")).unwrap(), before);
    assert!(back_it(&d, WS).contains("left alone"));
    let mb = mixed::open(&d);
    mb.hold(WS)
        .unwrap()
        .append(&line("7000", "status", "ana", "root", "to the files"))
        .unwrap();
    switch_it(&d, WS);
    assert_eq!(ids(&*mixed::open(&d), WS).last().unwrap(), "7000");
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_reconcile_after_a_kill_takes_the_late_line_and_the_bring_back_then_writes_it_whole() {
    let d = folder("reconcile-after-kill");
    seed(&d, WS);
    let mut fd = writer(&d);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    use_it(&*mb, WS);
    let held = Store::at(&d).bytes(WS).unwrap();
    killed_at(&d, "back", "written");
    late(&mut fd, LATE);
    let r = run(&d, "reconcile");
    assert!(r.said.contains("still open"), "{}", r.said);
    assert!(!r.said.contains("finished"), "{}", r.said);
    assert!(r.said.contains("took 1 late line"), "{}", r.said);
    assert_eq!(
        holder(&d, WS).unwrap(),
        Holder::Store,
        "the store still holds the mail"
    );
    back_it(&d, WS);
    let mut want = held;
    want.extend_from_slice(format!("{LATE}\n").as_bytes());
    assert_eq!(read_as_cel(&d.join("w.jsonl")).unwrap(), want);
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();
}

/// A back killed at `step` (the files sized, or half written, and the store
/// still in charge), then a reconcile, then a back that succeeds. A reconcile
/// with an open bring-back keeps the record, says the bring-back is still open
/// (never finished) and leaves the store in charge; the files end as the
/// store's bytes, with a late line that was in them taken once.
fn reconcile_then_back_after_a_kill(step: &str, late_too: bool) {
    let d = folder(&format!("reconcile-{step}-{late_too}"));
    seed(&d, WS);
    let mut fd = writer(&d);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    use_it(&*mb, WS);
    let held = Store::at(&d).bytes(WS).unwrap();
    killed_at(&d, "back", step);
    let sealed = meta(&d, "import:mail");
    if late_too {
        late(&mut fd, LATE);
    }
    let r = run(&d, "reconcile");
    assert_eq!(
        meta(&d, "import:mail"),
        sealed,
        "{step}: no provenance is recorded from the sized or half-written files"
    );
    assert!(r.said.contains("still open"), "{step}: {}", r.said);
    assert!(!r.said.contains("finished"), "{step}: {}", r.said);
    assert_eq!(
        r.said.contains("took 1 late line"),
        late_too,
        "{step}: {}",
        r.said
    );
    assert_eq!(
        holder(&d, WS).unwrap(),
        Holder::Store,
        "{step}: the store still holds the mail"
    );
    back_it(&d, WS);
    let mut want = held;
    if late_too {
        want.extend_from_slice(format!("{LATE}\n").as_bytes());
    }
    assert_eq!(
        read_as_cel(&d.join("w.jsonl")).unwrap(),
        want,
        "{step}: the store's lines, the late line once"
    );
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_reconcile_of_a_back_killed_while_sized_keeps_its_record_and_the_next_back_finishes() {
    for late_too in [false, true] {
        reconcile_then_back_after_a_kill("sized", late_too);
    }
}

#[test]
fn a_reconcile_of_a_back_killed_mid_write_keeps_its_record_and_the_next_back_finishes() {
    for late_too in [false, true] {
        reconcile_then_back_after_a_kill("rewriting", late_too);
    }
}

/// A meta value of the workspace's store, or None.
fn meta(dir: &Path, key: &str) -> Option<String> {
    rusqlite::Connection::open(dir.join(format!("{WS}.db")))
        .unwrap()
        .query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| r.get(0))
        .ok()
}

/// A back killed while sized, a late line, then a back killed at `reconciled`
/// on its rerun (after it took the late line), a reconcile, and a back that
/// succeeds: the late line is in the store once and in the files once.
#[test]
fn a_rerun_back_killed_at_reconciled_takes_the_late_line_once_and_the_next_back_finishes() {
    let d = folder("rerun-reconciled");
    seed(&d, WS);
    let mut fd = writer(&d);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    use_it(&*mb, WS);
    let held = Store::at(&d).bytes(WS).unwrap();
    killed_at(&d, "back", "sized");
    late(&mut fd, LATE);
    killed_at(&d, "back", "reconciled");
    assert_eq!(
        holder(&d, WS).unwrap(),
        Holder::Store,
        "the store still holds the mail"
    );
    let r = run(&d, "reconcile");
    assert!(r.said.contains("still open"), "{}", r.said);
    assert!(
        !r.said.contains("took"),
        "the line was taken by the rerun, not again: {}",
        r.said
    );
    back_it(&d, WS);
    let mut want = held;
    want.extend_from_slice(format!("{LATE}\n").as_bytes());
    assert_eq!(read_as_cel(&d.join("w.jsonl")).unwrap(), want);
    assert_eq!(
        Store::at(&d)
            .bytes(WS)
            .unwrap()
            .windows(LATE.len())
            .filter(|w| *w == LATE.as_bytes())
            .count(),
        1,
        "the store holds the late line once"
    );
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();
}

/// The store is in charge after a killed back, and agents go on using it. The
/// next late line starts at the end of the FILE, however far a send or a prune
/// has moved the store's own length since.
#[test]
fn mail_sent_or_pruned_after_a_killed_back_does_not_move_where_the_next_late_line_starts() {
    type Use = fn(&dyn Mailboxes, &str);
    let send: Use = |mb, ws| {
        let raw = line("1500", "status", "ana", "root", "sent after the kill");
        mb.hold(ws).unwrap().append(&raw).unwrap();
    };
    let second = LATE.replace("2000", "2001");
    for (what, using) in [("send", send), ("prune", prune_two as Use)] {
        for step in ["sizing", "sized", "written"] {
            let d = folder(&format!("moved-{what}-{step}"));
            seed(&d, WS);
            let mut fd = writer(&d);
            switch_it(&d, WS);
            let mb = mixed::open(&d);
            killed_at(&d, "back", step);
            using(&*mb, WS);
            late(&mut fd, LATE);
            let r = run(&d, "reconcile");
            assert!(
                r.said.contains("took 1 late line"),
                "{what} {step}: {}",
                r.said
            );
            late(&mut fd, &second);
            let r = run(&d, "reconcile");
            assert!(
                r.said.contains("took 1 late line"),
                "{what} {step}: {}",
                r.said
            );
            let mut want = String::from_utf8(mb.bytes(WS).unwrap()).unwrap();
            assert!(
                want.ends_with(&format!("{LATE}\n{second}\n")),
                "{what} {step}"
            );
            want.push_str(&line("1600", "status", "ana", "root", "last"));
            want.push('\n');
            mb.hold(WS)
                .unwrap()
                .append(&line("1600", "status", "ana", "root", "last"))
                .unwrap();
            back_it(&d, WS);
            assert_eq!(text(&d, "w.jsonl"), want, "{what} {step}");
            std::fs::remove_dir_all(d).unwrap();
        }
    }
}

/// Two backs killed one after the other: the second records a file the first
/// left grown with zeros (the store holds more) or cut mid-line (it holds less).
/// Neither is a torn line of the mail, and the next back finishes.
#[test]
fn a_back_killed_twice_is_finished_by_the_third_with_and_without_a_late_line() {
    type Use = fn(&dyn Mailboxes, &str);
    let uses: [(&str, Use); 2] = [("grows", use_it), ("shrinks", prune_two)];
    for (shape, using) in uses {
        for (first, late_too) in [("sizing", false), ("sizing", true), ("sized", true)] {
            let d = folder(&format!("twice-{shape}-{first}-{late_too}"));
            seed(&d, WS);
            let mut fd = writer(&d);
            switch_it(&d, WS);
            let mb = mixed::open(&d);
            using(&*mb, WS);
            let mut want = mb.bytes(WS).unwrap();
            killed_at(&d, "back", first);
            killed_at(&d, "back", "begun");
            if late_too {
                late(&mut fd, LATE);
                want.extend_from_slice(format!("{LATE}\n").as_bytes());
            }
            back_it(&d, WS);
            assert_eq!(
                read_as_cel(&d.join("w.jsonl")).unwrap(),
                want,
                "{shape} {first}"
            );
            assert_modes_as_seeded(&d);
            std::fs::remove_dir_all(d).unwrap();
        }
    }
}

/// An archive whose last line has no newline is switched, so it must have a way
/// back: byte for byte, or with a late line after it, each line whole.
#[test]
fn an_archive_that_ends_without_a_newline_can_be_brought_back() {
    for late_too in [false, true] {
        let d = folder(&format!("archive-no-newline-{late_too}"));
        seed(&d, WS);
        let p = d.join("w.archive.jsonl");
        let mut want = read_as_cel(&p).unwrap();
        assert_eq!(want.pop(), Some(b'\n'));
        std::fs::write(&p, &want).unwrap();
        let mut fd = OpenOptions::new().append(true).open(&p).unwrap();
        switch_it(&d, WS);
        if late_too {
            late(&mut fd, LATE);
            want.extend_from_slice(format!("\n{LATE}\n").as_bytes());
        }
        back_it(&d, WS);
        assert_eq!(
            String::from_utf8(read_as_cel(&p).unwrap()).unwrap(),
            String::from_utf8(want).unwrap()
        );
        std::fs::remove_dir_all(d).unwrap();
    }
}

/// A switch killed after its seal leaves the workspace sealed, its store not in
/// charge. A reader's cursor write unseals it, and that unseal is killed after
/// its first file. The next cursor write must still land: the mailbox is
/// unsealed last, so while it is sealed the next hold finishes the unseal.
#[test]
fn a_cursor_write_whose_unseal_is_killed_part_way_is_finished_by_the_next_one() {
    let d = folder("unseal-kill");
    seed(&d, WS);
    killed_at(&d, "switch", "sealed");
    killed_at(&d, "cursor", "unseal-step");
    let r = run(&d, "cursor");
    assert!(
        r.said.starts_with("CHILD said"),
        "the next cursor write: {}",
        r.said
    );
    assert_eq!(text(&d, "w.ana.cursor"), "1200", "the reader's place moved");
    assert_eq!(
        mode(&d.join("w.jsonl")),
        0o644,
        "the mailbox is unsealed as it was"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// The switch says what to run for a late line: a writer that opened the
/// mailbox before the switch can still append to the sealed file, and nothing
/// reads that line until `cel store reconcile` takes it.
#[test]
fn a_switch_names_the_reconcile_that_takes_a_late_line() {
    let d = folder("switch-names-reconcile");
    seed(&d, WS);
    let said = switch_it(&d, WS);
    assert!(
        said.contains(&format!("cel store reconcile {WS}")),
        "{said}"
    );
    assert!(said.contains("late"), "{said}");
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_switch_killed_at_sealed_can_be_switched_again_and_keeps_the_modes_it_sealed() {
    let d = folder("sealed-again");
    seed(&d, WS);
    killed_at(&d, "switch", "sealed");
    assert_eq!(
        mode(&d.join("w.jsonl")),
        0o444,
        "sealed by the first switch"
    );
    let again = run(&d, "switch");
    assert!(again.said.starts_with("CHILD said"), "{}", again.said);
    back_it(&d, WS);
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn an_empty_store_beside_sealed_files_is_refused_and_the_files_are_not_read() {
    let d = folder("empty-store");
    seed(&d, WS);
    switch_it(&d, WS);
    let sealed = read_as_cel(&d.join("w.jsonl")).unwrap();
    for f in ["w.db", "w.db-wal", "w.db-shm"] {
        let _ = std::fs::remove_file(d.join(f));
    }
    std::fs::write(d.join("w.db"), "").unwrap();
    let e = holder(&d, WS).unwrap_err().to_string();
    assert!(e.contains("w.db") && e.contains("damage"), "{e}");
    assert!(switch(&d, WS).is_err(), "a switch refuses it too");
    assert!(back(&d, WS).is_err(), "a bring-back refuses it");
    assert!(reconcile(&d, WS).is_err(), "and a reconcile");
    assert!(
        mixed::open(&d).look(WS).is_err(),
        "a read refuses it: not the files' old mail"
    );
    assert_eq!(
        read_as_cel(&d.join("w.jsonl")).unwrap(),
        sealed,
        "the files are not touched"
    );
    assert_eq!(
        mode(&d.join("w.jsonl")),
        0o000,
        "closed by the switch, and not opened by the refusal"
    );
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_store_with_no_import_record_beside_sealed_files_is_refused() {
    let d = folder("no-import");
    seed(&d, WS);
    killed_at(&d, "switch", "sealed");
    rusqlite::Connection::open(d.join("w.db"))
        .unwrap()
        .execute("DELETE FROM meta WHERE key = 'import:mail'", [])
        .unwrap();
    let e = holder(&d, WS).unwrap_err().to_string();
    assert!(e.contains("no record"), "{e}");
    assert!(switch(&d, WS).is_err());
    assert_eq!(mode(&d.join("w.jsonl")), 0o444, "the files stay sealed");
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_switch_whose_commit_took_effect_but_reported_an_error_leaves_the_store_in_charge() {
    let d = folder("commit-error");
    seed(&d, WS);
    let r = ran(
        child_cmd(&d, "switch", &[], &[("CEL_STORE_FAIL", "in-charge")])
            .output()
            .unwrap(),
    );
    assert!(r.said.starts_with("CHILD failed"), "{}", r.said);
    assert_eq!(
        holder(&d, WS).unwrap(),
        Holder::Store,
        "the store is in charge: checked"
    );
    assert_eq!(
        mode(&d.join("w.jsonl")),
        0o444,
        "the files stay sealed: nothing was undone"
    );
    back_it(&d, WS);
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_switch_whose_commit_did_not_take_effect_undoes_the_seal() {
    let d = folder("seal-undone");
    seed(&d, WS);
    let r = ran(
        child_cmd(&d, "switch", &[], &[("CEL_STORE_FAIL", "in-charge-before")])
            .output()
            .unwrap(),
    );
    assert!(r.said.starts_with("CHILD failed"), "{}", r.said);
    assert_eq!(
        holder(&d, WS).unwrap(),
        Holder::Files,
        "the files are in charge"
    );
    assert_eq!(
        mode(&d.join("w.jsonl")),
        0o644,
        "unsealed again: the store did not take it"
    );
    assert_modes_as_seeded(&d);
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_back_that_waited_for_the_locks_asks_again_and_finds_the_files_in_charge() {
    let d = folder("back-race");
    seed(&d, WS);
    switch_it(&d, WS);
    let (m1, g1) = (d.join("mark1"), d.join("go1"));
    let (m2, g2) = (d.join("mark2"), d.join("go2"));
    let first = child_cmd(
        &d,
        "back",
        &[
            ("CEL_STORE_PAUSE", Path::new("written")),
            ("CEL_STORE_MARK", m1.as_path()),
            ("CEL_STORE_GO", g1.as_path()),
        ],
        &[],
    )
    .spawn()
    .unwrap();
    wait_for(&m1);
    let second = child_cmd(
        &d,
        "back",
        &[
            ("CEL_STORE_PAUSE", Path::new("checked")),
            ("CEL_STORE_MARK", m2.as_path()),
            ("CEL_STORE_GO", g2.as_path()),
        ],
        &[],
    )
    .spawn()
    .unwrap();
    wait_for(&m2);
    let before = read_as_cel(&d.join("w.jsonl")).unwrap();
    touch(&g1);
    assert_eq!(ran(first.wait_with_output().unwrap()).code, 0);
    touch(&g2);
    let second = ran(second.wait_with_output().unwrap());
    assert!(second.said.contains("not switched"), "{}", second.said);
    assert_eq!(
        read_as_cel(&d.join("w.jsonl")).unwrap(),
        before,
        "the second wrote nothing"
    );
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_switch_that_waited_for_the_locks_finds_the_store_already_in_charge() {
    let d = folder("switch-race");
    seed(&d, WS);
    let (m1, g1) = (d.join("mark1"), d.join("go1"));
    let (m2, g2) = (d.join("mark2"), d.join("go2"));
    let first = child_cmd(
        &d,
        "switch",
        &[
            ("CEL_STORE_PAUSE", Path::new("sealed")),
            ("CEL_STORE_MARK", m1.as_path()),
            ("CEL_STORE_GO", g1.as_path()),
        ],
        &[],
    )
    .spawn()
    .unwrap();
    wait_for(&m1);
    let second = child_cmd(
        &d,
        "switch",
        &[
            ("CEL_STORE_PAUSE", Path::new("checked")),
            ("CEL_STORE_MARK", m2.as_path()),
            ("CEL_STORE_GO", g2.as_path()),
        ],
        &[],
    )
    .spawn()
    .unwrap();
    wait_for(&m2);
    touch(&g1);
    assert_eq!(ran(first.wait_with_output().unwrap()).code, 0);
    touch(&g2);
    let second = ran(second.wait_with_output().unwrap());
    assert!(second.said.contains("already switched"), "{}", second.said);
    std::fs::remove_dir_all(d).unwrap();
}

/// Returns once a thread of this process is queued for the flock on `p`, as
/// /proc/locks lists it: `5: -> FLOCK ADVISORY WRITE <pid> <major>:<minor>:<inode> 0 EOF`.
fn waits_for_the_lock_of(p: &Path) {
    waits_for_the_lock_of_pid(p, std::process::id());
}

/// As `waits_for_the_lock_of`, for a child process of this test.
fn waits_for_the_lock_of_pid(p: &Path, process: u32) {
    use std::os::unix::fs::MetadataExt;
    let inode = format!(":{}", std::fs::metadata(p).unwrap().ino());
    let pid = process.to_string();
    let end = Instant::now() + Duration::from_secs(30);
    while !std::fs::read_to_string("/proc/locks")
        .unwrap()
        .lines()
        .map(|l| l.split_whitespace().collect::<Vec<_>>())
        .any(|w| {
            w.get(1) == Some(&"->")
                && w.get(5) == Some(&pid.as_str())
                && w.get(6).is_some_and(|f| f.ends_with(&inode))
        })
    {
        assert!(
            Instant::now() < end,
            "nobody waits for the lock of {}",
            p.display()
        );
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// Writes one line as every program does: whoever holds the mail takes it.
fn send(d: &Path, id: &str) -> std::io::Result<()> {
    mixed::open(d)
        .hold(WS)?
        .append(&line(id, "status", "ana", "root", "sent across"))
}

#[test]
fn a_send_that_meets_the_seal_waits_for_the_switch_and_the_store_keeps_it_once() {
    let d = folder("send-meets-seal");
    seed(&d, WS);
    let (m, g) = (d.join("mark"), d.join("go"));
    let switching = child_cmd(
        &d,
        "switch",
        &[
            ("CEL_STORE_PAUSE", Path::new("sealed")),
            ("CEL_STORE_MARK", m.as_path()),
            ("CEL_STORE_GO", g.as_path()),
        ],
        &[],
    )
    .spawn()
    .unwrap();
    wait_for(&m);
    // The files are sealed and still in charge: the send is refused by the file
    // and waits for the switch that holds the mailbox's lock.
    let sealed = read_as_cel(&d.join("w.jsonl")).unwrap();
    let sending = {
        let d = d.clone();
        std::thread::spawn(move || send(&d, "9001"))
    };
    // Seen by the kernel in the queue for that lock: a send that only started later
    // would write straight to the store and show nothing.
    waits_for_the_lock_of(&d.join("w.jsonl"));
    assert!(!sending.is_finished(), "the send waits for the switch");
    touch(&g);
    assert_eq!(ran(switching.wait_with_output().unwrap()).code, 0);
    sending.join().unwrap().expect("the send is taken");
    assert_eq!(holder(&d, WS).unwrap(), Holder::Store);
    let kept = ids(&*mixed::open(&d), WS);
    assert_eq!(kept.iter().filter(|i| *i == "9001").count(), 1, "{kept:?}");
    assert_eq!(
        read_as_cel(&d.join("w.jsonl")).unwrap(),
        sealed,
        "nothing was written to the sealed file"
    );
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn sends_that_meet_a_switch_that_stopped_are_all_kept_though_one_of_them_unsealed_the_files() {
    let d = folder("sends-meet-stopped");
    seed(&d, WS);
    let mut sent = Vec::new();
    for round in 0..10 {
        assert_eq!(killed_at(&d, "switch", "sealed").code, KILLED);
        assert_eq!(mode(&d.join("w.jsonl")), 0o444, "the switch stopped sealed");
        let together = std::sync::Arc::new(std::sync::Barrier::new(6));
        let senders: Vec<_> = (0..6)
            .map(|n| {
                let (d, together) = (d.clone(), together.clone());
                std::thread::spawn(move || {
                    let id = format!("9{round}{n}00");
                    together.wait();
                    send(&d, &id).map(|()| id)
                })
            })
            .collect();
        for s in senders {
            sent.push(s.join().unwrap().expect("every send is taken"));
        }
    }
    let kept = ids(&*mixed::open(&d), WS);
    for id in &sent {
        assert_eq!(kept.iter().filter(|k| *k == id).count(), 1, "{id}");
    }
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_mailbox_this_user_may_never_write_is_still_refused() {
    use std::os::unix::fs::PermissionsExt;
    let d = folder("not-mine");
    let set = |bits| std::fs::set_permissions(&d, std::fs::Permissions::from_mode(bits)).unwrap();
    // No switch sealed anything: the folder does not let a mailbox be made in it.
    set(0o500);
    let refused = send(&d, "9001");
    let bound = File::create(d.join("probe")).is_err();
    set(0o700);
    if bound {
        let e = refused.expect_err("it cannot be written");
        assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied);
    } // else uid 0, which modes do not bind
    std::fs::remove_dir_all(d).unwrap();
}

/// A writer refused by one seal, whose back and then a second seal come before its
/// next open. It is paused at the `unsealed` step after its first refusal is answered
/// and before it asks again, so the back and the new switch run in that order, with
/// nothing timed: the writer is seen queued for each switch's lock before the next
/// step. The store has the mail once the second switch is done, so the writer's second
/// refusal is answered by the store and the send is kept once, not refused.
#[test]
fn a_writer_refused_again_by_a_second_seal_after_a_back_is_answered_by_the_store() {
    let d = folder("refused-again");
    seed(&d, WS);
    let p = |n: &str| d.join(n);
    let (m1, g1) = (p("mark1"), p("go1"));
    let (m2, g2) = (p("mark2"), p("go2"));
    let (mw, gw) = (p("markw"), p("gow"));
    let mailbox = d.join(format!("{WS}.jsonl"));
    // The first switch stops with its files sealed and the store not yet in charge.
    let first = child_cmd(
        &d,
        "switch",
        &[
            ("CEL_STORE_PAUSE", Path::new("sealed")),
            ("CEL_STORE_MARK", m1.as_path()),
            ("CEL_STORE_GO", g1.as_path()),
        ],
        &[],
    )
    .spawn()
    .unwrap();
    wait_for(&m1);
    let writer = child_cmd(
        &d,
        "send",
        &[
            ("CEL_STORE_PAUSE", Path::new("unsealed")),
            ("CEL_STORE_MARK", mw.as_path()),
            ("CEL_STORE_GO", gw.as_path()),
        ],
        &[("KILL_ID", "9001")],
    )
    .spawn()
    .unwrap();
    // Refused by the seal, and queued for the lock the first switch holds.
    waits_for_the_lock_of_pid(&mailbox, writer.id());
    touch(&g1);
    assert_eq!(ran(first.wait_with_output().unwrap()).code, 0);
    // The writer has answered its first refusal and is paused before it asks again.
    wait_for(&mw);
    // A whole back, then a second switch that seals the files again before the open.
    back_it(&d, WS);
    let second = child_cmd(
        &d,
        "switch",
        &[
            ("CEL_STORE_PAUSE", Path::new("sealed")),
            ("CEL_STORE_MARK", m2.as_path()),
            ("CEL_STORE_GO", g2.as_path()),
        ],
        &[],
    )
    .spawn()
    .unwrap();
    wait_for(&m2);
    touch(&gw);
    // Refused by the second seal, and queued for the lock the second switch holds.
    waits_for_the_lock_of_pid(&mailbox, writer.id());
    touch(&g2);
    assert_eq!(ran(second.wait_with_output().unwrap()).code, 0);
    let said = ran(writer.wait_with_output().unwrap()).said;
    assert_eq!(said, "CHILD said sent", "the writer's send");
    assert_eq!(holder(&d, WS).unwrap(), Holder::Store);
    let kept = ids(&*mixed::open(&d), WS);
    assert_eq!(kept.iter().filter(|i| *i == "9001").count(), 1, "{kept:?}");
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn while_a_back_runs_a_writer_cannot_get_the_lock_it_writes_under() {
    let d = folder("window");
    seed(&d, WS);
    switch_it(&d, WS);
    let (m, g) = (d.join("mark"), d.join("go"));
    let paused = child_cmd(
        &d,
        "back",
        &[
            ("CEL_STORE_PAUSE", Path::new("written")),
            ("CEL_STORE_MARK", m.as_path()),
            ("CEL_STORE_GO", g.as_path()),
        ],
        &[],
    )
    .spawn()
    .unwrap();
    wait_for(&m);
    // The files are writable now (0600, the store in charge). A writer that
    // opens them still has to take the mailbox's lock, and the back holds it.
    assert_eq!(
        mode(&d.join("w.jsonl")),
        0o600,
        "writable while the bring-back writes"
    );
    let fd = writer(&d);
    assert!(
        !cel_format::lock::try_lock(&fd).unwrap(),
        "the lock is held by the back"
    );
    touch(&g);
    assert_eq!(ran(paused.wait_with_output().unwrap()).code, 0);
    std::fs::remove_dir_all(d).unwrap();
}

/// Fault 3: while a back runs, the files are writable (0600) and the store is in
/// charge. A writer that opens them then appends a line is not stopped by a
/// lock; the back notices its own file changed under it, refuses to put the
/// files in charge, and leaves the store in charge. The late line is then taken
/// once by a reconcile, and a bring-back after that writes it once.
#[test]
fn a_writer_that_appends_during_a_back_has_its_line_taken_once() {
    let d = folder("window-append");
    seed(&d, WS);
    switch_it(&d, WS);
    let (m, g) = (d.join("mark"), d.join("go"));
    let paused = child_cmd(
        &d,
        "back",
        &[
            ("CEL_STORE_PAUSE", Path::new("written")),
            ("CEL_STORE_MARK", m.as_path()),
            ("CEL_STORE_GO", g.as_path()),
        ],
        &[],
    )
    .spawn()
    .unwrap();
    wait_for(&m);
    let mut fd = OpenOptions::new()
        .append(true)
        .open(d.join(format!("{WS}.jsonl")))
        .expect("the files are writable while the store is in charge");
    // An old writer does not take the lock: it appends through the 0600 file as it is.
    std::io::Write::write_all(&mut fd, format!("{LATE}\n").as_bytes()).unwrap();
    drop(fd);
    touch(&g);
    let said = ran(paused.wait_with_output().unwrap()).said;
    assert!(
        said.contains("not what the store holds"),
        "a back that sees its file changed refuses: {said}"
    );
    assert_eq!(holder(&d, WS).unwrap(), Holder::Store);
    let r = reconcile(&d, WS).unwrap().unwrap();
    assert!(r.contains("took 1 late line"), "{r}");
    let mb = mixed::open(&d);
    assert_eq!(
        ids(mb.as_ref(), WS)
            .iter()
            .filter(|i| i.as_str() == "2000")
            .count(),
        1,
        "the late line is in the mail once"
    );
    back(&d, WS).unwrap().unwrap();
    assert_eq!(
        text(&d, &format!("{WS}.jsonl"))
            .matches(r#""id":"2000""#)
            .count(),
        1,
        "and the files hold it once after the bring-back"
    );
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_follow_of_a_refused_workspace_begins_at_the_end_once_it_can_be_read() {
    let d = folder("follow-refused");
    seed(&d, WS);
    let mut fd = writer(&d);
    killed_at(&d, "switch", "sealed");
    rusqlite::Connection::open(d.join("w.db"))
        .unwrap()
        .execute("DELETE FROM meta WHERE key = 'import:mail'", [])
        .unwrap();
    let mb = mixed::open(&d);
    let mut watcher = mb.follow(WS);
    assert!(watcher.new_lines().is_empty(), "refused: nothing yet");
    // Repaired: the store is whole again (the switch's record is put back).
    rusqlite::Connection::open(d.join("w.db"))
        .unwrap()
        .execute(
            "INSERT INTO meta (key, value) VALUES ('import:mail', ?1)",
            [format!(
                "{{\"size\":{},\"sha256\":\"{}\",\"mode\":420}}",
                std::fs::metadata(d.join("w.jsonl")).unwrap().len(),
                sha(&d.join("w.jsonl"))
            )],
        )
        .unwrap();
    assert!(
        watcher.new_lines().is_empty(),
        "the old mail is not announced"
    );
    late(&mut fd, LATE);
    let announced = watcher.new_lines();
    assert_eq!(
        announced.len(),
        1,
        "a line written after the repair is announced"
    );
    std::fs::remove_dir_all(d).unwrap();
}
