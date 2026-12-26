//! An idle follow reads nothing while its mail is unchanged (b279, a4): every look
//! that finds the marks the same returns at once, and the read syscalls of the
//! process say so. One test per binary, so no other test's reads are counted.

mod common;

use cel_format::mailboxes::{Files, Follow, Mailboxes};
use cel_store::mixed;
use common::*;

/// Read syscalls this process has made (`syscr` in /proc/self/io). Reading the
/// file is itself read syscalls: consecutive readings differ by that overhead.
fn reads() -> u64 {
    std::fs::read_to_string("/proc/self/io")
        .unwrap()
        .lines()
        .find_map(|l| l.strip_prefix("syscr:"))
        .and_then(|v| v.trim().parse().ok())
        .expect("syscr")
}

fn idle_reads(mb: &dyn Mailboxes, what: &str) {
    let mut f: Box<dyn Follow> = mb.follow(WS);
    let _ = f.new_lines();
    let overhead = {
        let a = reads();
        reads() - a
    };
    let before = reads();
    for _ in 0..500 {
        assert!(f.new_lines().is_empty());
    }
    let n = reads() - before - overhead;
    assert_eq!(
        n, 0,
        "{what}: an idle follow made {n} read calls in 500 looks"
    );
}

#[test]
fn an_idle_follow_reads_nothing_on_files_or_in_the_store() {
    let d = folder("idle-reads");
    seed(&d, WS);
    idle_reads(&*Files::open(&d), "files");
    switch_it(&d, WS);
    idle_reads(&*mixed::open(&d), "switched");
    std::fs::remove_dir_all(d).unwrap();
}
