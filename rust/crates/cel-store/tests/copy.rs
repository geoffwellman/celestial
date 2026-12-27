//! The copy of a store and the way back from it: what a copy holds, when one is
//! taken, what a restore replaces and what it leaves alone, and each point where a
//! kill can stop one. Every store here has its newest mail in its log alone, as a
//! store in use has.

mod common;

use cel_format::time::{epoch_secs, iso_local};
use cel_store::copy::{copy_all, copy_file, restore, standing};
use cel_store::holder::{holder, Holder};
use cel_store::mixed;
use common::*;
use rusqlite::Connection;
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

#[test]
fn child() {
    child_main();
}

fn send(d: &Path, id: &str) {
    let l = line(id, "status", "ana", "root", "sent");
    mixed::open(d).hold(WS).unwrap().append(&l).unwrap();
}

fn mail(d: &Path) -> Vec<String> {
    ids(&*mixed::open(d), WS)
}

fn beside(d: &Path, suffix: &str) -> PathBuf {
    d.join(format!("{WS}.db{suffix}"))
}

/// A store in charge whose message 3000 is in its log and not in its database.
fn in_use(name: &str) -> PathBuf {
    let d = folder(name);
    seed(&d, WS);
    switch_it(&d, WS);
    send(&d, "3000");
    let alone = folder(&format!("{name}-alone"));
    fs::copy(beside(&d, ""), alone.join("w.db")).unwrap();
    assert!(
        !mail(&alone).contains(&"3000".to_string()),
        "the database alone lacks the newest mail"
    );
    fs::remove_dir_all(alone).unwrap();
    d
}

/// `cel store copy`, and what it said of the one workspace.
fn copy(d: &Path) -> String {
    let c = copy_all(d, &[]).unwrap();
    assert!(c.failed.is_empty(), "{:?}", c.failed);
    c.lines.join("\n")
}

fn refused(d: &Path) -> String {
    let before = files(d);
    let why = restore(d, WS).unwrap().expect_err("a refusal");
    assert_eq!(files(d), before, "a refusal changes nothing: {why}");
    why
}

/// Every file of the mail and its copies, with its bytes: the locks, the shared
/// memory and an empty log, which an open makes, are left out.
fn files(d: &Path) -> BTreeMap<PathBuf, Vec<u8>> {
    [d.to_path_buf(), d.join("copies")]
        .iter()
        .filter_map(|f| fs::read_dir(f).ok())
        .flatten()
        .map(|e| e.unwrap().path())
        .filter(|p| p.is_file())
        .filter(|p| !p.to_string_lossy().ends_with(".lock") && !p.ends_with("w.db-shm"))
        .map(|p| (p.clone(), read_as_cel(&p).unwrap()))
        .filter(|(p, bytes)| !bytes.is_empty() || !p.ends_with("w.db-wal"))
        .collect()
}

/// The ways a store is lost. Each leaves its mail unreadable.
const LOSSES: [&str; 6] = [
    "gone",
    "database gone",
    "empty",
    "emptied beside its log",
    "no database",
    "pages",
];

fn lose(d: &Path, how: &str) {
    let db = beside(d, "");
    let no_log = || {
        for s in ["-wal", "-shm"] {
            let _ = fs::remove_file(beside(d, s));
        }
    };
    match how {
        "gone" => {
            fs::remove_file(&db).unwrap();
            no_log();
        }
        "database gone" => fs::remove_file(&db).unwrap(),
        "emptied beside its log" => {
            // the newest mail is in the log: nothing that asks may delete it
            fs::write(&db, "").unwrap();
            let log = fs::read(beside(d, "-wal")).unwrap();
            assert!(!log.is_empty());
            assert!(holder(d, WS).is_err() && mixed::open(d).hold(WS).is_err());
            assert_eq!(copy_all(d, &[]).unwrap().failed.len(), 1);
            assert_eq!(fs::read(beside(d, "-wal")).unwrap(), log);
        }
        "empty" => {
            fs::write(&db, "").unwrap();
            no_log();
        }
        "no database" => {
            fs::write(&db, "not a database, damaged on disk\n".repeat(500)).unwrap();
            no_log();
        }
        "pages" => {
            // the log moved into the file, then every page past the second is lost
            let c = Connection::open(&db).unwrap();
            c.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
                .unwrap();
            drop(c);
            let mut b = fs::read(&db).unwrap();
            b[2 * 4096..].fill(0xff);
            fs::write(&db, b).unwrap();
        }
        _ => unreachable!(),
    }
    let mb = mixed::open(d);
    assert!(mb.look(WS).is_err(), "{how}: the mail still reads");
}

/// The names that restores have kept a store under, each once: its log has the same.
fn kept(d: &Path) -> Vec<String> {
    let mut v: Vec<String> = files(d)
        .into_keys()
        .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
        .filter(|n| n.contains(".damaged-") && !n.ends_with("-shm"))
        .map(|n| n.trim_end_matches("-wal").to_string())
        .collect();
    v.dedup();
    v
}

/// Moves the store's log into its file, then overwrites the first page of the table
/// or index `name`: the rest of the store still reads.
fn lose_page(d: &Path, name: &str) {
    let c = Connection::open(beside(d, "")).unwrap();
    c.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
        .unwrap();
    let sql = "SELECT rootpage FROM sqlite_master WHERE name = ?1";
    let page = c.query_row(sql, [name], |r| r.get::<_, i64>(0)).unwrap() as usize;
    drop(c);
    let mut b = fs::read(beside(d, "")).unwrap();
    b[(page - 1) * 4096..page * 4096].fill(0xff);
    fs::write(beside(d, ""), b).unwrap();
}

#[test]
fn a_copy_holds_the_mail_that_is_still_in_the_log_and_is_one_file_of_the_owners() {
    let d = in_use("copy");
    let said = copy(&d);
    assert!(said.contains("w: copied, 7 lines"), "{said}");
    let p = copy_file(&d, WS);
    assert_eq!(mode(&p) & 0o777, 0o600);
    assert_eq!(mode(&d.join("copies")) & 0o777, 0o700);
    let there: Vec<_> = fs::read_dir(d.join("copies"))
        .unwrap()
        .map(|e| e.unwrap())
        .filter(|e| e.file_type().unwrap().is_file())
        .map(|e| e.file_name())
        .collect();
    assert_eq!(there, ["w.db"], "one file, and nothing beside it");
    let c = Connection::open(&p).unwrap();
    let newest: String = c
        .query_row("SELECT id FROM mail ORDER BY seq DESC LIMIT 1", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(newest, "3000");
    fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_store_is_copied_again_only_when_its_mail_or_a_place_changed() {
    let d = in_use("copy-again");
    copy(&d);
    let first = fs::read(copy_file(&d, WS)).unwrap();
    mail(&d);
    let said = copy(&d);
    assert!(said.contains("not changed since its copy of"), "{said}");
    assert_eq!(fs::read(copy_file(&d, WS)).unwrap(), first);
    send(&d, "3100");
    assert!(copy(&d).contains("copied, 8 lines"));
    let mb = mixed::open(&d);
    mb.hold(WS)
        .unwrap()
        .put_cursor("bob", None, "3100")
        .unwrap();
    assert!(copy(&d).contains("copied, 8 lines"), "a reader's place");
    // a copy that went bad is not kept because the store is the same
    fs::write(copy_file(&d, WS), "damaged").unwrap();
    assert!(copy(&d).contains("copied, 8 lines"));
    fs::remove_dir_all(d).unwrap();
}

/// A quiet store's copy is old and good: what must be recent is the check of it.
#[test]
fn a_copy_says_when_it_was_checked_and_when_it_changed() {
    let d = in_use("copy-kept");
    let last_changed =
        |line: &str| line.split("last changed at ").nth(1).unwrap()[..25].to_string();
    let hours_ago = |h: u64| {
        let f = fs::File::open(copy_file(&d, WS)).unwrap();
        f.set_modified(SystemTime::now() - Duration::from_secs(h * 3600 + 60))
            .unwrap();
    };
    copy(&d);
    let (good, first) = standing(&d, WS).unwrap();
    assert!(good, "{first}");
    hours_ago(1);
    assert!(
        standing(&d, WS).unwrap().0,
        "an hour is the steward's own pace"
    );
    hours_ago(3);
    let (good, late) = standing(&d, WS).unwrap();
    assert!(!good && late.contains("that check is 3 h old"), "{late}");
    // nothing new came: the copy stays as it was, and its check is of now
    assert!(copy(&d).contains("not changed since its copy of"));
    let (good, line) = standing(&d, WS).unwrap();
    assert!(good, "{line}");
    assert_eq!(last_changed(&line), last_changed(&first));
    fs::write(copy_file(&d, WS), "damaged").unwrap();
    let (good, line) = standing(&d, WS).unwrap();
    assert!(!good && line.contains("no good copy"), "{line}");
    fs::remove_file(copy_file(&d, WS)).unwrap();
    assert!(!standing(&d, WS).unwrap().0, "there is none");
    // a copy that fails is bad news at once, however fresh the last good one, until one works
    copy(&d);
    lose_page(&d, "mail_via");
    assert_eq!(copy_all(&d, &[]).unwrap().failed.len(), 1);
    let (good, line) = standing(&d, WS).unwrap();
    assert!(!good && line.contains("could not be copied"), "{line}");
    assert!(line.contains("is kept"), "{line}");
    restore(&d, WS).unwrap().unwrap();
    copy(&d);
    let (good, line) = standing(&d, WS).unwrap();
    assert!(good, "{line}");
    // a switch that stopped after its seal: nothing can be sent, and nothing else would say so
    Connection::open(beside(&d, ""))
        .unwrap()
        .execute("DELETE FROM meta WHERE key = 'authority'", [])
        .unwrap();
    let (good, line) = standing(&d, WS).unwrap();
    assert!(!good && line.contains("under way or stopped"), "{line}");
    fs::remove_dir_all(&d).unwrap();
    let files = folder("copy-kept-files");
    seed(&files, WS);
    assert!(standing(&files, WS).is_none(), "the files hold its mail");
    fs::remove_dir_all(files).unwrap();
}

/// The folders of the days that have a copy of the workspace, oldest first.
fn days(d: &Path) -> Vec<String> {
    let mut v: Vec<String> = fs::read_dir(d.join("copies"))
        .unwrap()
        .map(|e| e.unwrap())
        .filter(|e| e.path().join("w.db").is_file())
        .map(|e| e.file_name().into_string().unwrap())
        .collect();
    v.sort();
    v
}

/// A fault of cel's could lose mail and leave the store whole: the next copy lacks
/// it too, and only the copy of an earlier day still has it.
#[test]
fn the_first_copy_of_a_day_is_kept_for_a_week() {
    let d = in_use("copy-days");
    copy(&d);
    let copies = d.join("copies");
    let today = days(&d);
    assert_eq!(today.len(), 1);
    let first = copies.join(&today[0]);
    assert_eq!(mode(&first) & 0o777, 0o700);
    assert_eq!(mode(&first.join("w.db")) & 0o777, 0o600);
    let c = Connection::open(beside(&d, "")).unwrap();
    c.execute("DELETE FROM mail WHERE id = '3000'", []).unwrap();
    drop(c);
    assert!(copy(&d).contains("copied, 6 lines"));
    assert_eq!(days(&d), today, "one a day");
    assert_eq!(mail(&first).last().unwrap(), "3000");
    assert!(!mail(&d).contains(&"3000".to_string()));

    // Days pass, and nobody writes to the store: it has today's copy all the same.
    // What is older than a week goes, and nothing else does.
    let ago = |n: i64| iso_local(epoch_secs() - n * 86_400)[..10].to_string();
    fs::rename(&first, copies.join(ago(6))).unwrap();
    for (folder, file) in [
        (ago(9).as_str(), "w.db"),
        (ago(9).as_str(), "gone-since.db"),
        ("2020-01-01", "w.db"),
        ("2020-01-02", "w.db"),
        ("2020-01-01", "a note of his"),
        ("2020-01-0x", "w.db"),
        (".", "w.damaged-20200101T000000Z-0.db"),
    ] {
        fs::create_dir_all(copies.join(folder)).unwrap();
        fs::write(copies.join(folder).join(file), "old").unwrap();
    }
    assert!(copy(&d).contains("not changed since"));
    let kept = days(&d);
    assert_eq!(kept.len(), 3, "{kept:?}");
    assert_eq!(kept[0], "2020-01-0x", "not a day's name");
    assert_eq!(kept[1], ago(6));
    assert!(copies.join(ago(9)).join("gone-since.db").is_file());
    assert!(
        !copies.join("2020-01-02").exists(),
        "nothing else was in it"
    );
    assert!(copies.join("2020-01-01/a note of his").is_file());
    assert!(copies.join("w.damaged-20200101T000000Z-0.db").is_file());

    // A bring-back removes the copy a restore would use, and not the days'.
    assert!(back_it(&d, WS).contains("copies of the last days stay"));
    assert!(!copy_file(&d, WS).exists());
    assert_eq!(days(&d), kept);
    fs::remove_dir_all(d).unwrap();
}

/// What fails for the day is said as that: the hourly copy is taken and good. And a
/// store that cannot be copied keeps its days, however old: they are from before.
#[test]
fn a_days_copy_that_fails_is_no_failed_copy_and_a_damaged_store_keeps_its_days() {
    let d = in_use("copy-days-fail");
    copy(&d);
    let copies = d.join("copies");
    let today = copies.join(&days(&d)[0]);
    fs::rename(&today, copies.join("2020-01-02")).unwrap();
    fs::write(&today, "in the way").unwrap();
    send(&d, "3100");
    let c = copy_all(&d, &[]).unwrap();
    assert!(c.failed.is_empty(), "{:?}", c.failed);
    assert_eq!(c.lines, ["w: copied, 8 lines"]);
    assert!(c.days[0].contains("w: copied, but not its copy of the day"));
    assert_eq!(days(&d), ["2020-01-02"], "the last one there is");
    fs::remove_file(&today).unwrap();
    lose(&d, "pages");
    assert_eq!(copy_all(&d, &[]).unwrap().failed.len(), 1);
    assert_eq!(days(&d), ["2020-01-02"]);
    fs::remove_dir_all(d).unwrap();
}

#[test]
fn mail_the_files_hold_is_not_copied_and_a_copy_is_only_of_this_switch() {
    let d = folder("copy-files");
    seed(&d, WS);
    assert_eq!(copy(&d), "");
    assert!(!d.join("copies").exists(), "nothing is made for the files");
    let named = copy_all(&d, &[WS.to_string()]).unwrap().lines;
    assert_eq!(named, ["w: the files hold its mail - no store to copy"]);

    assert!(switch_it(&d, WS).contains("w: copied, 6 lines"));
    assert!(copy(&d).contains("not changed"), "a switch takes the first");
    let old = fs::read(copy_file(&d, WS)).unwrap();
    back_it(&d, WS);
    assert!(!copy_file(&d, WS).exists(), "a bring-back removes it");
    // one that was left behind goes before the store is in charge again
    fs::write(copy_file(&d, WS), old).unwrap();
    killed_at(&d, "switch", "in-charge");
    assert_eq!(holder(&d, WS).unwrap(), Holder::Store);
    lose(&d, "gone");
    assert!(refused(&d).contains("there is no copy of its store"));
    fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_damaged_store_is_not_copied_and_its_last_good_copy_is_kept() {
    for how in LOSSES.iter().filter(|h| !h.contains("gone")) {
        let d = in_use(&format!("copy-damaged-{}", how.replace(' ', "-")));
        copy(&d);
        let good = fs::read(copy_file(&d, WS)).unwrap();
        lose(&d, how);
        let c = copy_all(&d, &[]).unwrap();
        assert!(c.lines.is_empty(), "{how}: {:?}", c.lines);
        assert!(
            c.failed[0].contains("w.db") && c.failed[0].contains("is kept"),
            "{how}: {:?}",
            c.failed
        );
        assert_eq!(fs::read(copy_file(&d, WS)).unwrap(), good, "{how}");
        fs::remove_dir_all(d).unwrap();
    }
    // An index is damaged, and all the mail still reads: only the check finds it.
    let d = in_use("copy-damaged-index");
    copy(&d);
    let good = fs::read(copy_file(&d, WS)).unwrap();
    lose_page(&d, "mail_via");
    assert_eq!(mail(&d).last().unwrap(), "3000");
    let c = copy_all(&d, &[]).unwrap();
    assert!(
        c.failed[0].contains("is kept"),
        "{:?} {:?}",
        c.lines,
        c.failed
    );
    assert_eq!(fs::read(copy_file(&d, WS)).unwrap(), good);
    fs::remove_dir_all(d).unwrap();
}

/// A frozen writer stops no copy: it holds the mail as it is shown, and the next
/// one holds the rest, though nobody wrote in between.
#[test]
fn a_copy_does_not_wait_for_a_stuck_writer_and_the_next_one_has_its_mail() {
    let d = in_use("copy-stuck");
    let before = log_of(&d);
    let mut child = child_cmd(
        &d,
        "send-slowly",
        &[],
        &[("KILL_ID", "3200"), ("FLUSH_MS", "7000")],
    )
    .spawn()
    .unwrap();
    reached_the_log(&d, &before);
    let begun = Instant::now();
    assert!(copy(&d).contains("copied, 7 lines"));
    assert!(begun.elapsed() < Duration::from_secs(5));
    assert!(child.try_wait().unwrap().is_none(), "the sender had ended");
    child.wait().unwrap();
    assert!(copy(&d).contains("copied, 8 lines"));
    fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_store_that_is_lost_comes_back_as_its_copy_and_what_was_there_is_kept() {
    for how in LOSSES {
        let d = in_use(&format!("restore-{}", how.replace(' ', "-")));
        copy(&d);
        let want = mail(&d);
        let places = |d: &Path| mixed::open(d).cursors(WS).unwrap();
        let read = places(&d).len();
        // newer than the copy, and in the old log: it must not come back by that
        send(&d, "3050");
        lose(&d, how);
        let lost: Vec<_> = ["", "-wal"]
            .iter()
            .filter_map(|s| fs::read(beside(&d, s)).ok())
            .collect();
        let said = done(restore(&d, WS), "restore");
        assert!(
            said.contains("w: restored from its copy of"),
            "{how}: {said}"
        );
        let some = said.contains("Kept, as it was: ") && said.contains("copies/w.damaged-");
        assert_eq!(some, !lost.is_empty(), "{how}: {said}");
        assert!(said.contains("can no longer be read: ask"), "{how}: {said}");
        assert_eq!(holder(&d, WS).unwrap(), Holder::Store, "{how}");
        assert_eq!(mail(&d), want, "{how}");
        assert_eq!(places(&d).len(), read, "{how}: the readers' places");
        assert_eq!(mode(&beside(&d, "")) & 0o777, 0o600);
        let all: Vec<_> = files(&d)
            .into_iter()
            .filter(|(p, _)| p.to_string_lossy().contains("damaged-"))
            .map(|(_, bytes)| bytes)
            .collect();
        for l in &lost {
            assert!(all.contains(l), "{how}: what was there is not kept");
        }
        // it is a store like any other: sent to, copied, brought back
        send(&d, "3300");
        assert!(copy(&d).contains("copied, 8 lines"));
        back_it(&d, WS);
        assert_eq!(mail(&d).last().unwrap(), "3300");
        fs::remove_dir_all(d).unwrap();
    }
}

/// One page is lost, of the readers' places: the mail still reads, so the restore can
/// say what the copy lacks, one by one, also when an earlier one was stopped.
#[test]
fn a_restore_names_the_mail_that_is_newer_than_the_copy() {
    for stopped in [None, Some("restore-removed")] {
        let d = in_use(&format!("restore-newer-{}", stopped.is_some()));
        copy(&d);
        send(&d, "3500");
        send(&d, "3600");
        lose_page(&d, "cursor");
        if let Some(step) = stopped {
            killed_at(&d, "restore", step);
        }
        let said = done(restore(&d, WS), "restore");
        assert!(said.contains("2 messages newer than the copy."), "{said}");
        assert_eq!(said.matches("Kept, as it was").count(), 1, "{said}");
        for id in ["3500", "3600"] {
            assert!(said.contains(&format!("  {id} ana -> root [status]")));
        }
        assert_eq!(mail(&d).last().unwrap(), "3000");
        fs::remove_dir_all(d).unwrap();
    }
    // and when there was none, it says that; a link somebody else made is not ours
    let d = in_use("restore-none-newer");
    copy(&d);
    lose_page(&d, "cursor");
    fs::hard_link(beside(&d, ""), d.join("a-backup-of-his")).unwrap();
    let said = done(restore(&d, WS), "restore");
    assert!(said.contains("No mail in it was newer"), "{said}");
    assert!(said.contains("Kept, as it was: "), "{said}");
    assert_eq!(kept(&d).len(), 1);
    // the store that an earlier restore kept says nothing of one that is gone
    copy(&d);
    send(&d, "3700");
    lose(&d, "gone");
    let said = done(restore(&d, WS), "restore");
    assert!(said.contains("can no longer be read: ask"), "{said}");
    assert!(!said.contains("Kept, as it was: "), "{said}");
    fs::remove_dir_all(d).unwrap();
}

/// The name that a restore keeps the old store under goes with that restore alone. One
/// that comes after it, of a store that is gone, has nothing to read what is lost from.
#[test]
fn a_restore_does_not_take_an_earlier_ones_store_for_its_own() {
    for repaired in [false, true] {
        let d = in_use(&format!("restore-earlier-{repaired}"));
        copy(&d);
        lose_page(&d, "cursor");
        if repaired {
            // stopped, and then a person put a whole store there
            killed_at(&d, "restore", "restore-kept");
            fs::remove_file(beside(&d, "")).unwrap();
            fs::copy(copy_file(&d, WS), beside(&d, "")).unwrap();
        } else {
            done(restore(&d, WS), "restore");
        }
        send(&d, "3700");
        copy(&d);
        send(&d, "3800");
        lose(&d, "gone");
        if !repaired {
            killed_at(&d, "restore", "restore-begun");
        }
        let said = done(restore(&d, WS), "restore");
        assert!(said.contains("can no longer be read: ask"), "{said}");
        assert!(!said.contains("Kept, as it was: "), "{said}");
        assert_eq!(mail(&d).last().unwrap(), "3700");
        fs::remove_dir_all(d).unwrap();
    }
}

#[test]
fn a_restore_leaves_alone_what_is_not_shown_to_be_damaged() {
    let d = in_use("restore-refused");
    assert!(refused(&d).contains("reads whole"));
    copy(&d);
    // one read of it failed, and the next did not
    let once = [("CEL_STORE_FAIL", "restore-read")];
    let before = files(&d);
    let r = ran(child_cmd(&d, "restore", &[], &once).output().unwrap());
    assert!(r.said.contains("reads whole"), "{}", r.said);
    assert_eq!(files(&d), before);
    // a link to a disk that is not there now
    let away = d.join("away");
    fs::rename(beside(&d, ""), &away).unwrap();
    std::os::unix::fs::symlink(d.join("not-mounted"), beside(&d, "")).unwrap();
    assert!(refused(&d).contains("it is a link"));
    fs::remove_file(beside(&d, "")).unwrap();
    fs::rename(&away, beside(&d, "")).unwrap();
    // a whole store that is not this one's, or that no switch of cel's made
    let sql = |sql: &str| {
        let c = Connection::open(beside(&d, "")).unwrap();
        c.execute_batch(sql).unwrap();
    };
    sql("UPDATE meta SET value = 'x' WHERE key = 'name'");
    assert!(refused(&d).contains("of the workspace 'x'"));
    sql("UPDATE meta SET value = 'w' WHERE key = 'name';
         UPDATE meta SET key = 'was:' || key WHERE key IN ('authority', 'import:mail')");
    assert!(refused(&d).contains("no record of its files"));
    sql("UPDATE meta SET key = substr(key, 5) WHERE key LIKE 'was:%'");
    assert!(refused(&d).contains("reads whole"));
    // a store that a later cel wrote is not a damaged one
    let version = |v: i64| {
        let c = Connection::open(beside(&d, "")).unwrap();
        c.execute_batch(&format!("PRAGMA user_version = {v}"))
            .unwrap();
    };
    version(99);
    let why = refused(&d);
    assert!(why.contains("version 99") && why.contains("not taken for damage"));
    version(2);
    assert_eq!(mail(&d).last().unwrap(), "3000");
    // a copy that is damaged is not put in a store's place
    copy(&d);
    let good = fs::read(copy_file(&d, WS)).unwrap();
    lose(&d, "pages");
    let mut bad = good.clone();
    bad[2 * 4096..].fill(0xff);
    fs::write(copy_file(&d, WS), bad).unwrap();
    assert!(refused(&d).contains("copies/w.db"));
    fs::write(copy_file(&d, WS), good).unwrap();
    // writable files hold the mail, and a restore is not for them
    let sealed = d.join("w.jsonl");
    fs::set_permissions(&sealed, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(refused(&d).contains("not sealed"));
    fs::set_permissions(&sealed, fs::Permissions::from_mode(0o444)).unwrap();
    done(restore(&d, WS), "restore");
    assert_eq!(mail(&d).last().unwrap(), "3000");
    fs::remove_dir_all(d).unwrap();
}

/// Killed at any step the mail is refused, or it is back. It never reads as empty,
/// or as what the sealed files hold, and the next restore finishes the work.
#[test]
fn a_restore_killed_at_each_step_is_finished_by_the_next() {
    let steps = [
        "restore-made",
        "restore-half-kept",
        "restore-kept",
        "restore-removed",
        "restore-cleared",
        "restored-copy",
    ];
    for how in ["pages", "database gone", "emptied beside its log"] {
        for step in steps {
            let what = format!("{how}, {step}");
            let d = in_use(&format!("kill-{}-{step}", how.replace(' ', "-")));
            copy(&d);
            let want = mail(&d);
            lose(&d, how);
            killed_at(&d, "restore", step);
            if step == "restored-copy" {
                assert_eq!(mail(&d), want, "{what}");
                assert!(refused(&d).contains("reads whole"), "{what}");
            } else {
                assert!(mixed::open(&d).look(WS).is_err(), "{what}: it reads");
                if ["restore-removed", "restore-cleared"].contains(&step) {
                    assert!(mixed::open(&d).hold(WS).is_err(), "{what}: it is sent to");
                }
                done(restore(&d, WS), &what);
                assert_eq!(mail(&d), want, "{what}");
            }
            assert!(!d.join(".w.restore").exists(), "{what}: left behind");
            assert_eq!(kept(&d).len(), 1, "{what}: one store, under one name");
            fs::remove_dir_all(d).unwrap();
        }
    }
}

#[test]
fn a_copy_killed_before_it_is_in_place_leaves_the_last_one() {
    let d = in_use("kill-copy");
    copy(&d);
    let good = fs::read(copy_file(&d, WS)).unwrap();
    send(&d, "3400");
    killed_at(&d, "copy", "copy-made");
    assert_eq!(fs::read(copy_file(&d, WS)).unwrap(), good);
    assert!(copy(&d).contains("copied, 8 lines"));
    fs::remove_dir_all(d).unwrap();
}

/// A watch that runs across it tells nothing twice, not even what the copy lacks,
/// and then tells what is sent.
#[test]
fn a_watch_goes_on_across_a_restore() {
    let d = in_use("restore-watch");
    copy(&d);
    let mb = mixed::open(&d);
    let _keep = mb.keep_open(WS);
    let mut f = mb.follow(WS);
    let mut look = || -> Vec<String> {
        let end = Instant::now() + Duration::from_secs(5);
        loop {
            let new = f.new_lines();
            f.announced(&new);
            if !new.is_empty() || f.again_in().is_none() || Instant::now() > end {
                return new
                    .iter()
                    .map(|r| String::from_utf8(r.clone()).unwrap())
                    .collect();
            }
            std::thread::sleep(f.again_in().unwrap().min(Duration::from_millis(50)));
        }
    };
    assert!(look().is_empty());
    send(&d, "1700000000000000100");
    assert_eq!(look().len(), 1, "sent after the copy, and told");
    lose(&d, "pages");
    assert!(look().is_empty());
    done(restore(&d, WS), "restore");
    assert!(look().is_empty(), "nothing old is told again");
    send(&d, "1700000000000000200");
    let new = look();
    assert_eq!(new.len(), 1, "{new:?}");
    assert!(new[0].contains("1700000000000000200"), "{new:?}");
    fs::remove_dir_all(d).unwrap();
}

/// The place where the sealed files' late lines start is in the copy, as it was
/// then: a restore takes a line that was taken since again, and none from before. One
/// that is killed before it does leaves that to the next reconcile.
#[test]
fn late_lines_are_in_a_restored_store_once() {
    for killed in [false, true] {
        let d = folder(&format!("restore-late-{killed}"));
        seed(&d, WS);
        let mut fd = fs::OpenOptions::new()
            .append(true)
            .open(d.join("w.jsonl"))
            .unwrap();
        switch_it(&d, WS);
        late(&mut fd, &line("2000", "status", "late", "root", "one"));
        assert!(run(&d, "reconcile").said.contains("took 1 late line"));
        copy(&d);
        late(&mut fd, &line("2100", "status", "late", "root", "two"));
        assert!(run(&d, "reconcile").said.contains("took 1 late line"));
        let want = mail(&d);
        lose(&d, "no database");
        let said = if killed {
            killed_at(&d, "restore", "restored-copy");
            run(&d, "reconcile").said
        } else {
            done(restore(&d, WS), "restore")
        };
        assert!(said.contains("took 1 late line"), "{said}");
        assert_eq!(mail(&d), want);
        assert!(run(&d, "reconcile").said.contains("no late lines"));
        assert_eq!(mail(&d), want);
        fs::remove_dir_all(d).unwrap();
    }
}
