//! The shipped `cel` chooses how its mail is kept before it opens any mail: its
//! `main` calls `cel_format::mailboxes::keep` first, with `cel_store::mixed::open`
//! (the store where a switch put a workspace in charge, the files until then).
//! That choice is made once, before dispatch, so every subcommand inherits it.
//!
//! A program that opens mail without choosing panics with "mail was opened before
//! its program chose how it is kept". This runs `cel inbox workspaces`, which
//! lists a folder's workspaces through the mailbox opener, in a scratch folder
//! and asserts it succeeds. `inbox count`, `read` and `send` refuse a scratch
//! folder in their own guard before they open any mail, so they prove nothing.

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
fn cel_chooses_how_its_mail_is_kept_before_it_opens_any() {
    let inbox = scratch_inbox();
    let out = Command::new(env!("CARGO_BIN_EXE_cel"))
        .args(["inbox", "workspaces"])
        .env("CEL_INBOX_DIR", &inbox)
        .output()
        .unwrap();
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(!err.contains(KEEP_FAILURE), "{err}");
    assert!(out.status.success(), "cel inbox workspaces: {err}");
    std::fs::remove_dir_all(inbox).unwrap();
}
