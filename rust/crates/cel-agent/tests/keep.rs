//! The shipped `cel-agent` (the sandbox's `cel`) chooses how its mail is kept
//! before it opens any mail: its `main` calls `cel_format::mailboxes::keep` with
//! `Files::open` first, since it cannot link the store (rust/crates/cel-agent/src/main.rs).
//!
//! A program that opens mail without choosing panics with "mail was opened
//! before its program chose how it is kept". This runs `cel-agent inbox count`,
//! which opens the mailbox of its sender in a scratch folder, and asserts that it
//! succeeds without that failure. `cel-watchdog` opens no mail, so it chooses
//! nothing and has no test here.

use std::path::PathBuf;
use std::process::Command;

const KEEP_FAILURE: &str = "mail was opened before its program chose how it is kept";

fn scratch_inbox() -> PathBuf {
    let name = "keep";
    let d = std::env::temp_dir().join(format!("cel-store-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

#[test]
fn cel_agent_chooses_how_its_mail_is_kept_before_it_opens_any() {
    let inbox = scratch_inbox();
    let out = Command::new(env!("CARGO_BIN_EXE_cel-agent"))
        .args(["inbox", "count"])
        .env("CEL_INBOX_DIR", &inbox)
        .env("CEL_OUTBOX_DIR", &inbox)
        .output()
        .unwrap();
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(!err.contains(KEEP_FAILURE), "{err}");
    assert!(out.status.success(), "cel-agent inbox count: {err}");
    std::fs::remove_dir_all(inbox).unwrap();
}
