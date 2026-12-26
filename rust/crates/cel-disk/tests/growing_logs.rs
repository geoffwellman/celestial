//! The growing-log check (b253) against stand-in logs in the fake HOME. Every
//! fixture injects its own syslog path, journal folder and inbox (common::Fx
//! sets them), so nothing reads /var/log or writes the box's inbox, and no
//! process-wide environment is changed.

mod common;

use cel_disk::logs::DAY;
use common::Fx;
use serde_json::{json, Value};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;

const GIB: i64 = 1 << 30;

/// A stand-in syslog of `size` bytes whose newest lines are `lines`.
fn stand_in_syslog(path: &PathBuf, size: u64, lines: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::File::create(path).unwrap().set_len(size).unwrap();
    let mut f = OpenOptions::new().append(true).open(path).unwrap();
    // A real log has newlines all through; the sparse zeros before these lines
    // have none, so a leading newline ends the partial line a tail read starts in.
    f.write_all(format!("\n{lines}").as_bytes()).unwrap();
}

fn seed(fx: &Fx, samples: Value) {
    let dir = fx.h.join(".local/state/cel-disk-headroom");
    fs::create_dir_all(&dir).unwrap();
    fs::write(
        dir.join("log-growth.json"),
        json!({"samples": samples}).to_string(),
    )
    .unwrap();
}

fn log_state(fx: &Fx) -> Value {
    let text =
        fs::read_to_string(fx.h.join(".local/state/cel-disk-headroom/log-growth.json")).unwrap();
    serde_json::from_str(&text).unwrap()
}

fn home_notices(fx: &Fx) -> Vec<Value> {
    fs::read_to_string(fx.h.join("inbox/plane.jsonl"))
        .unwrap_or_default()
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .filter(|v| v["title"] == "System logs: growth check")
        .collect()
}

#[test]
fn a_growing_syslog_is_named_with_its_writer_and_filed_once_a_day() {
    let fx = Fx::new();
    let now = 10 * DAY;
    fx.knobs.wall.set(Some(now as f64));
    let syslog = fx.h.join("var/log/syslog");
    stand_in_syslog(
        &syslog,
        3 * GIB as u64,
        "2026-12-23T19:33:56+11:00 dev rex[630002]: a\n\
         2026-12-23T19:33:56+11:00 dev rex[630002]: b\n\
         2026-12-23T19:33:57+11:00 dev systemd[1]: c\n",
    );
    seed(&fx, json!({"syslog": [[now - DAY, 0]]}));
    let mut c = fx.controller();
    c.log_growth().unwrap();
    let note = c.log_note.clone().expect("a flagged log");
    assert!(note.contains("syslog grew 3.0 GiB"), "{note}");
    assert!(
        note.contains("main writer is rex (67% of its newest 3 lines"),
        "{note}"
    );
    assert!(
        !note.contains("dev"),
        "host and text must not leave the sample: {note}"
    );
    assert_eq!(c.state["producers"]["system-logs"]["status"], "flagged");
    assert_eq!(
        home_notices(&fx).len(),
        1,
        "one Home notice on the first day"
    );
    let first = log_state(&fx)["notified_at"].clone();
    assert_eq!(first, json!(now));
    assert!(
        log_state(&fx)["note"].as_str().unwrap().contains("rex"),
        "the note is saved"
    );

    // The same day again: no second notice and the stamp stays.
    fx.knobs.wall.set(Some((now + 3600) as f64));
    let mut again = fx.controller();
    again.log_growth().unwrap();
    assert_eq!(log_state(&fx)["notified_at"], first);

    // A day later it is filed once more, because the log grew another 3 GiB.
    fs::OpenOptions::new()
        .write(true)
        .open(&syslog)
        .unwrap()
        .set_len(6 * GIB as u64)
        .unwrap();
    fx.knobs.wall.set(Some((now + DAY + 3600) as f64));
    let mut later = fx.controller();
    later.log_growth().unwrap();
    assert_eq!(log_state(&fx)["notified_at"], json!(now + DAY + 3600));
}

#[test]
fn a_log_under_the_limit_is_not_named() {
    let fx = Fx::new();
    let now = 10 * DAY;
    fx.knobs.wall.set(Some(now as f64));
    let syslog = fx.h.join("var/log/syslog");
    stand_in_syslog(&syslog, GIB as u64, "x a: y\n");
    seed(&fx, json!({"syslog": [[now - DAY, 0]]}));
    let mut c = fx.controller();
    c.log_growth().unwrap();
    assert_eq!(c.log_note, None);
    assert_eq!(
        c.state["producers"]["system-logs"]["sources"][0]["status"],
        "ok"
    );
    assert!(home_notices(&fx).is_empty());
}

#[test]
fn a_log_with_no_history_yet_is_not_named() {
    let fx = Fx::new();
    let now = 10 * DAY;
    fx.knobs.wall.set(Some(now as f64));
    stand_in_syslog(&fx.h.join("var/log/syslog"), 3 * GIB as u64, "rex[1]: a\n");
    let mut c = fx.controller();
    c.log_growth().unwrap();
    assert_eq!(
        c.state["producers"]["system-logs"]["sources"][0]["status"],
        "no rate yet"
    );
    assert!(home_notices(&fx).is_empty());
}

// A box with no /var/log/syslog and no persistent journal is not a fault: the
// absent logs get no note and no daily notice.
#[test]
fn absent_logs_get_no_notice_and_no_note() {
    let fx = Fx::new();
    let now = 10 * DAY;
    fx.knobs.wall.set(Some(now as f64));
    seed(&fx, json!({"syslog": [[now - DAY, 0]]}));
    let mut c = fx.controller();
    c.log_growth().unwrap();
    assert_eq!(c.log_note, None);
    assert!(home_notices(&fx).is_empty());
    let sources = &c.state["producers"]["system-logs"]["sources"];
    assert_eq!(sources[0]["status"], "absent");
    assert_eq!(sources[1]["status"], "absent");
}

// A read that really fails is named; an absent file is not.
#[test]
fn a_log_that_cannot_be_read_is_named() {
    let fx = Fx::new();
    let now = 10 * DAY;
    fx.knobs.wall.set(Some(now as f64));
    // A path whose parent is a regular file: the read fails with ENOTDIR.
    fs::write(fx.h.join("notafolder"), "x").unwrap();
    let mut c = fx.controller();
    c.log_syslog = fx.h.join("notafolder/syslog");
    c.log_growth().unwrap();
    let note = c.log_note.clone().expect("the unreadable syslog is said");
    assert!(note.starts_with("syslog cannot be measured"), "{note}");
    assert_eq!(
        c.state["producers"]["system-logs"]["sources"][0]["status"],
        "unreadable"
    );
}

// The growing-log state cannot be written (a directory stands where its file
// goes). The deficit mail of the same pass must still be sent.
#[test]
fn an_unwritable_log_state_never_stops_the_deficit_mail() {
    let fx = Fx::new();
    fx.effect("cel-disk-release-drain", "delta", GIB);
    fs::create_dir_all(fx.h.join(".local/state/cel-disk-headroom/log-growth.json")).unwrap();
    assert_eq!(fx.run(None), 2);
    assert_eq!(fx.mail("celestial-disk-cleanup").len(), 1);
}

// A deficit pass saves its growing-log row too: the check runs after the
// pass's last save, so its row must be saved after it.
#[test]
fn the_growing_log_row_is_saved_on_a_deficit_pass() {
    let fx = Fx::new();
    fx.effect("cel-disk-release-drain", "delta", GIB);
    assert_eq!(fx.run(None), 2);
    assert!(
        fx.state()["producers"].get("system-logs").is_some(),
        "the deficit pass's system-logs row was not saved"
    );
}
