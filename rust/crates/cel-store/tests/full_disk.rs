//! A disk with no room. Nothing can be written, and SQLite cannot even make a store's
//! shared memory, which the first to open one makes. The mail still reads, whoever
//! holds it, and what fails keeps nothing and finishes once there is room.

mod common;

use cel_store::holder::{holder, Holder};
use cel_store::mixed;
use common::*;
use std::path::Path;

#[test]
fn child() {
    child_main();
}

/// No process has the store open, as after the machine started again.
fn nobody_has_it_open(d: &Path) {
    let _ = std::fs::remove_file(d.join("w.db-shm"));
}

#[test]
fn a_store_nobody_has_open_reads_with_the_mail_in_its_log_and_a_send_keeps_nothing() {
    // a space and a percent sign: the fallback opens the file by a name it encodes
    let d = folder("full disk 100%");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    use_it(&*mb, WS);
    let want = run(&d, "read-full").said;
    assert!(
        want.contains("1300,1400") && want.contains("places 3"),
        "{want}"
    );
    for _ in 0..2 {
        nobody_has_it_open(&d);
        assert_eq!(run(&d, "read-full").said, want);
        let sent = child_cmd(&d, "send-full", &[], &[("KILL_ID", "5000")]);
        let sent = ran({ sent }.output().unwrap()).said;
        assert!(sent.contains("no room on the disk"), "{sent}");
    }
    assert_eq!(ids(&*mixed::open(&d), WS).last().unwrap(), "1400");
    mb.hold(WS)
        .unwrap()
        .append(&line("5100", "status", "ana", "root", "room again"))
        .unwrap();
    assert_eq!(ids(&*mixed::open(&d), WS).last().unwrap(), "5100");
    std::fs::remove_dir_all(d).unwrap();
}

/// `cel inbox wait` keeps the store open while it waits. It must not keep what a full
/// disk made it open: nothing in that process could read the store once there is room.
#[test]
fn a_waiter_that_started_on_a_full_disk_reads_once_there_is_room() {
    let d = folder("full-wait");
    seed(&d, WS);
    switch_it(&d, WS);
    let want = ids(&*mixed::open(&d), WS).join(",");
    nobody_has_it_open(&d);
    let waited = child_cmd(&d, "wait-full", &[], &[("KILL_ID", "5000")]);
    let said = ran({ waited }.output().unwrap()).said;
    assert!(
        said.contains(&format!("said {want} then {want},5000")),
        "{said}"
    );
    std::fs::remove_dir_all(d).unwrap();
}

/// A switch that a full disk stopped leaves a store that holds nothing yet beside
/// files that hold everything: they read, on the full disk too.
#[test]
fn the_files_read_beside_what_a_failed_switch_left() {
    for stopped_at in [None, Some("imported"), Some("sealed")] {
        let d = folder(&format!("full-switch-{}", stopped_at.unwrap_or("begun")));
        seed(&d, WS);
        let before = ids(&*mixed::open(&d), WS).join(",");
        match stopped_at {
            Some(step) => drop(killed_at(&d, "switch", step)),
            None => {
                let r = run(&d, "switch-full").said;
                assert!(r.contains("CHILD failed"), "{r}");
            }
        }
        nobody_has_it_open(&d);
        let read = run(&d, "read-full").said;
        assert!(read.contains(&format!("said {before} places 2")), "{read}");
        assert_eq!(holder(&d, WS).unwrap(), Holder::Files);
        assert!(run(&d, "switch").said.starts_with("CHILD said"));
        assert_eq!(ids(&*mixed::open(&d), WS).join(","), before);
        std::fs::remove_dir_all(d).unwrap();
    }
}
