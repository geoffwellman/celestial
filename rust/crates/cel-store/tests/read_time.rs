//! The read time of a switched workspace's closed files (modes.rs). Cel's own readers
//! leave a closed file's access time alone, so a moved access time means that somebody
//! else opened the file. The mode and the modification time stay as they were.
//!
//! The EPERM fallback (another owner refuses O_NOATIME) is a unit test in modes.rs: this
//! suite runs as the owner, so the kernel never refuses here. Where an ordinary read moves
//! no access time (a mount with noatime, say), neither test can fail, so each says so and
//! steps aside, as the root tests do.

mod common;

use cel_store::copy::copy_all;
use cel_store::switch::reconcile;
use common::*;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::Command;

fn touch(flag: &str, when: &str, p: &Path) {
    let ok = Command::new("/usr/bin/touch")
        .args([flag, "-d", when])
        .arg(p)
        .status()
        .unwrap()
        .success();
    assert!(ok, "touch {flag} {when} {}", p.display());
}

fn atime(p: &Path) -> (i64, i64) {
    let m = std::fs::metadata(p).unwrap();
    (m.atime(), m.atime_nsec())
}

fn mtime(p: &Path) -> (i64, i64) {
    let m = std::fs::metadata(p).unwrap();
    (m.mtime(), m.mtime_nsec())
}

/// Whether an ordinary read moves an access time in `d`'s file system.
fn ordinary_read_moves_atime(d: &Path) -> bool {
    let p = d.join("probe");
    std::fs::write(&p, "{}\n").unwrap();
    touch("-m", "3 days ago", &p);
    touch("-a", "4 days ago", &p);
    let was = atime(&p);
    std::fs::read(&p).unwrap();
    let moved = atime(&p) != was;
    std::fs::remove_file(&p).unwrap();
    moved
}

/// Each closed file of the workspace: modified three days ago, read two days ago.
fn set_old(d: &Path) -> Vec<PathBuf> {
    let files: Vec<PathBuf> = [
        format!("{WS}.jsonl"),
        format!("{WS}.archive.jsonl"),
        format!("{WS}.ana.cursor"),
    ]
    .iter()
    .map(|n| d.join(n))
    .collect();
    for p in &files {
        touch("-m", "3 days ago", p);
        touch("-a", "2 days ago", p);
    }
    files
}

fn verify_rc(d: &Path) -> i32 {
    let args: Vec<String> = ["verify", "--from", d.to_str().unwrap(), "--workspace", WS]
        .iter()
        .map(|s| s.to_string())
        .collect();
    cel_store::main(&args)
}

/// A verify, a look and the hourly copy read the closed files and leave their times as they were.
#[test]
fn verify_a_look_and_the_hourly_copy_leave_a_closed_files_times_alone() {
    let d = folder("read-time-tick");
    if !ordinary_read_moves_atime(&d) {
        eprintln!("(an ordinary read moves no access time on this file system: not asked here)");
        std::fs::remove_dir_all(d).unwrap();
        return;
    }
    seed(&d, WS);
    switch_it(&d, WS);
    let files = set_old(&d);
    let before: Vec<((i64, i64), (i64, i64))> =
        files.iter().map(|p| (atime(p), mtime(p))).collect();
    assert_eq!(verify_rc(&d), 0, "verify");
    done(reconcile(&d, WS), "reconcile");
    copy_all(&d, &[]).unwrap();
    for (p, was) in files.iter().zip(&before) {
        assert_eq!(atime(p), was.0, "{}: the access time", p.display());
        assert_eq!(mtime(p), was.1, "{}: the modification time", p.display());
        assert_eq!(mode(p), 0o000, "{} is closed again", p.display());
    }
    std::fs::remove_dir_all(d).unwrap();
}

/// After a back the files are open and an ordinary read of one moves its access time: with
/// its access time older than its modification time, relatime must set it.
#[test]
fn an_ordinary_read_of_the_reopened_file_moves_its_access_time() {
    let d = folder("read-time-open");
    if !ordinary_read_moves_atime(&d) {
        eprintln!("(an ordinary read moves no access time on this file system: not asked here)");
        std::fs::remove_dir_all(d).unwrap();
        return;
    }
    seed(&d, WS);
    switch_it(&d, WS);
    back_it(&d, WS);
    let mail = d.join(format!("{WS}.jsonl"));
    touch("-m", "3 days ago", &mail);
    touch("-a", "4 days ago", &mail);
    let was = atime(&mail);
    std::fs::read(&mail).unwrap();
    assert!(atime(&mail) > was, "an ordinary read moves the access time");
    std::fs::remove_dir_all(d).unwrap();
}
