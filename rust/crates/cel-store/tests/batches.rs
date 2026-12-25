//! A batch of lines is one commit (resolve --all, the relay's accept). A kill
//! inside its transaction keeps none of it, and the next run keeps each line
//! once. A line the store refuses is left out and said; the good lines in the
//! same batch are kept. Every step runs in a scratch folder.

mod common;

use cel_format::mailboxes::append_batch;
use cel_store::holder::{holder, Holder};
use cel_store::mixed;
use common::*;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const KILLED: i32 = 99;

/// The child: appends the batch named by KILL_LINES to the switched workspace
/// in KILL_DIR. Without the parent's environment it does nothing.
#[test]
fn batch_child() {
    let Ok(dir) = std::env::var("KILL_DIR") else {
        return;
    };
    let dir = PathBuf::from(dir);
    let lines = std::env::var("KILL_LINES").unwrap();
    let mb = mixed::open(&dir);
    let held = mb.hold(WS).unwrap();
    let refused = append_batch(
        &*held,
        &lines.split('\n').map(String::from).collect::<Vec<_>>(),
    )
    .unwrap();
    println!("CHILD refused {}", refused.len());
    std::process::exit(0);
}

fn batch(ids: &[&str]) -> Vec<String> {
    ids.iter()
        .map(|id| line(id, "status", "ana", "root", &format!("item {id}")))
        .collect()
}

fn child_append(dir: &Path, lines: &[String], kill: bool) -> std::process::Output {
    let mut c = Command::new(std::env::current_exe().unwrap());
    c.args(["--exact", "batch_child", "--nocapture", "--test-threads=1"])
        .env("CEL_TESTING", "1")
        .env("KILL_DIR", dir)
        .env("KILL_LINES", lines.join("\n"))
        .env_remove("CEL_STORE_KILL")
        .env_remove("CEL_STORE_FAIL")
        .env_remove("CEL_STORE_PAUSE")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if kill {
        c.env("CEL_STORE_KILL", "append-mid");
    }
    c.output().unwrap()
}

#[test]
fn a_batch_killed_before_its_commit_is_kept_by_no_line_and_the_next_run_keeps_each_once() {
    let d = folder("batch-kill");
    seed(&d, WS);
    switch_it(&d, WS);
    let before = ids(&*mixed::open(&d), WS);
    let items = batch(&["2001", "2002", "2003"]);

    let killed = child_append(&d, &items, true);
    assert_eq!(
        killed.status.code(),
        Some(KILLED),
        "the child was killed before its commit"
    );
    assert_eq!(
        holder(&d, WS).unwrap(),
        Holder::Store,
        "the store is still in charge after the kill"
    );
    assert_eq!(
        ids(&*mixed::open(&d), WS),
        before,
        "no line of the killed batch is kept"
    );

    let again = child_append(&d, &items, false);
    assert_eq!(again.status.code(), Some(0));
    let after = ids(&*mixed::open(&d), WS);
    for id in ["2001", "2002", "2003"] {
        assert_eq!(
            after.iter().filter(|x| *x == id).count(),
            1,
            "{id} is kept exactly once"
        );
    }
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_line_the_store_refuses_is_left_out_and_the_good_lines_are_kept() {
    let d = folder("batch-refused");
    seed(&d, WS);
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    // A literal tab inside a string: cel's reader takes it, the store's JSON
    // reader does not, so the store refuses the line.
    let bad = "{\"id\":\"2002\",\"ts\":\"t\",\"to\":\"root\",\"from\":\"ana\",\"kind\":\"status\",\"message\":\"tab\there\"}".to_string();
    let lines = vec![
        line("2001", "status", "ana", "root", "good one"),
        bad,
        line("2003", "status", "ana", "root", "good two"),
    ];
    let held = mb.hold(WS).unwrap();
    let refused = append_batch(&*held, &lines).unwrap();
    drop(held);
    assert_eq!(refused.len(), 1, "one line refused: {refused:?}");
    assert_eq!(refused[0].0, 1, "the refused line is the second");
    let got = ids(&*mb, WS);
    assert!(got.contains(&"2001".to_string()), "{got:?}");
    assert!(got.contains(&"2003".to_string()), "{got:?}");
    assert!(!got.contains(&"2002".to_string()), "{got:?}");
    std::fs::remove_dir_all(d).unwrap();
}
