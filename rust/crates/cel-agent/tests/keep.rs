//! The shipped `cel-agent` (the sandbox's `cel`) and its mail, run as a sandbox
//! runs it: nothing of this process's environment, only what the launcher sets.
//!
//! - It chooses how its mail is kept before it opens any: its `main` calls
//!   `cel_format::mailboxes::keep` with `Files::open` first, since it cannot link
//!   the store. A program that opens mail without choosing panics.
//! - Its watch starts in a sandbox that has had no mail yet, so has no inbox
//!   folder, and announces the first message that comes.
//!
//! `cel-watchdog` opens no mail, so it chooses nothing and has no test here.

use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::Duration;

const KEEP_FAILURE: &str = "mail was opened before its program chose how it is kept";

fn scratch(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("cel-store-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

/// `cel <args>` as the launcher starts it in a sandbox rooted at `root`.
fn agent(root: &Path, args: &[&str]) -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_cel-agent"));
    c.args(args)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", root)
        .env("XDG_RUNTIME_DIR", root)
        .env("CEL_IN_SANDBOX", "1")
        .env("CEL_ROOT", root)
        .env("CEL_INBOX_DIR", root.join("state/inbox"))
        .env("CEL_OUTBOX_DIR", root.join("state/outbox"))
        .env("CEL_INBOX_ME", "w1")
        .env("CEL_INBOX_WS", "demo")
        .env("CEL_WORKSPACE", "demo")
        .env("CEL_INBOX_NOTIFY", "0");
    c
}

#[test]
fn cel_agent_chooses_how_its_mail_is_kept_before_it_opens_any() {
    let root = scratch("keep");
    let out = agent(&root, &["inbox", "count"]).output().unwrap();
    let said = format!(
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(!said.contains(KEEP_FAILURE), "{said}");
    assert!(out.status.success(), "cel-agent inbox count: {said}");
    std::fs::remove_dir_all(root).unwrap();
}

/// Ends the watch whatever the test does.
struct Watching(Child);

impl Drop for Watching {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn a_watch_in_a_sandbox_with_no_mail_yet_waits_and_announces_the_first_message() {
    let root = scratch("watch");
    let inbox = root.join("state/inbox");
    assert!(!inbox.exists());
    let parent = std::process::id().to_string();
    let mut w = Watching(
        agent(&root, &["inbox", "watch", "--parent", &parent])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    // The folder appears once the watch is about to wait on it.
    for _ in 0..400 {
        if inbox.exists() || w.0.try_wait().unwrap().is_some() {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    std::thread::sleep(Duration::from_millis(200));
    assert_eq!(w.0.try_wait().unwrap(), None, "the watch is still running");
    assert!(
        !inbox.join("demo.jsonl").exists(),
        "a watch makes no mailbox"
    );
    // the relay's delivery: the mailbox made and its first line put in it
    std::fs::write(
        inbox.join("demo.jsonl"),
        "{\"id\":\"1\",\"ts\":\"t\",\"to\":\"w1\",\"from\":\"root\",\"kind\":\"status\",\"message\":\"hello there\"}\n",
    )
    .unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let out = w.0.stdout.take().unwrap();
    std::thread::spawn(move || {
        let mut line = String::new();
        let _ = BufReader::new(out).read_line(&mut line);
        let _ = tx.send(line);
    });
    let line = rx.recv_timeout(Duration::from_secs(10)).unwrap_or_default();
    assert!(line.contains("hello there"), "the watch said {line:?}");
    drop(w);
    std::fs::remove_dir_all(root).unwrap();
}
