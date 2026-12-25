//! Scratch folders, a workspace as protocol 1 left it, and the store used as
//! cel-inbox uses a mailbox. Shared by the integration tests; every path is
//! under the system temp folder, never the box's inbox. Each test binary uses
//! a different part of this, hence the allowance.

#![allow(dead_code)]

use cel_format::mailboxes::Mailboxes;
use cel_store::switch::{back, switch};
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

pub const WS: &str = "w";

pub fn folder(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("cel-store-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

pub fn mode(p: &Path) -> u32 {
    std::fs::metadata(p).unwrap().permissions().mode() & 0o7777
}

pub fn sha(p: &Path) -> String {
    Sha256::digest(std::fs::read(p).unwrap())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub fn put(p: &Path, text: &str, bits: u32) {
    std::fs::write(p, text).unwrap();
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(bits)).unwrap();
}

/// A workspace as protocol-1 writers left it: a5's shapes in the mailbox (an
/// id that repeats, an id that steps back, a record resolved twice, lines out
/// of id order), an archive, and two cursors with odd modes.
pub fn seed(d: &Path, ws: &str) {
    let lines = [
        r#"{"id":"1000","ts":"t","to":"root","from":"ana","kind":"decision","message":"first"}"#,
        r#"{"id":"900","ts":"t","to":"root","from":"ana","kind":"decision","message":"steps back"}"#,
        r#"{"id":"1000","ts":"t","to":"ana","from":"root","kind":"status","message":"repeated id"}"#,
        r#"{"id":"1100","ts":"t","kind":"resolution","ref":"1000","by":"me","to":"root","message":"resolved by me"}"#,
        r#"{"id":"1200","ts":"t","kind":"resolution","ref":"1000","by":"me","to":"root","message":"resolved by me"}"#,
        r#"{"id":"1050","ts":"t","to":"bob","from":"root","kind":"status","message":"out of order"}"#,
    ];
    put(
        &d.join(format!("{ws}.jsonl")),
        &format!("{}\n", lines.join("\n")),
        0o644,
    );
    put(
        &d.join(format!("{ws}.archive.jsonl")),
        "{\"id\":\"500\",\"ts\":\"t\",\"to\":\"root\",\"from\":\"ana\",\"kind\":\"status\",\"message\":\"old\"}\n",
        0o640,
    );
    put(&d.join(format!("{ws}.ana.cursor")), "1100", 0o640);
    put(&d.join(format!("{ws}.root.ana.cursor")), "1000", 0o604);
}

/// Unwraps a switch, back or reconcile: a refusal or a failure fails the test
/// with the words the command said.
pub fn done(r: std::io::Result<Result<String, String>>, what: &str) -> String {
    match r {
        Ok(Ok(said)) => said,
        Ok(Err(why)) => panic!("{what} refused: {why}"),
        Err(e) => panic!("{what} failed: {e}"),
    }
}

pub fn line(id: &str, kind: &str, from: &str, to: &str, message: &str) -> String {
    format!(
        r#"{{"id":"{id}","ts":"t","to":"{to}","from":"{from}","kind":"{kind}","message":"{message}"}}"#
    )
}

pub fn resolution(id: &str, of: &str) -> String {
    format!(
        r#"{{"id":"{id}","ts":"t","kind":"resolution","ref":"{of}","by":"me","to":"root","message":"resolved by me"}}"#
    )
}

/// What a reader sees: each record's id, in file order.
pub fn ids(mb: &dyn Mailboxes, ws: &str) -> Vec<String> {
    mb.look(ws)
        .unwrap()
        .unwrap()
        .entries
        .iter()
        .map(|e| e.value.get_str("id").unwrap().to_string())
        .collect()
}

/// The store used the way cel-inbox uses a mailbox: a send, a read mark, a
/// resolution (a second one of the same record), and a prune that archives a line.
pub fn use_it(mb: &dyn Mailboxes, ws: &str) {
    mb.hold(ws)
        .unwrap()
        .append(&line("1300", "status", "ana", "root", "sent in the store"))
        .unwrap();
    mb.hold(ws)
        .unwrap()
        .put_cursor("root", None, "1300")
        .unwrap();
    mb.hold(ws)
        .unwrap()
        .append(&resolution("1400", "1000"))
        .unwrap();
    let text = String::from_utf8(mb.bytes(ws).unwrap()).unwrap();
    let (gone, kept): (Vec<&str>, Vec<&str>) =
        text.lines().partition(|l| l.contains("\"id\":\"900\""));
    let held = mb.hold(ws).unwrap();
    held.archive(format!("{}\n", gone.join("\n")).as_bytes())
        .unwrap();
    held.rewrite(format!("{}\n", kept.join("\n")).as_bytes())
        .unwrap();
}

/// A late writer's line: a process that opened the mailbox before its seal
/// takes the lock the way a writer does, then appends through its descriptor.
pub fn late(fd: &mut File, text: &str) {
    cel_format::lock::lock(fd).unwrap();
    fd.write_all(format!("{text}\n").as_bytes()).unwrap();
    fd.unlock().unwrap();
}

/// A switch, back or reconcile through the mail's own commands.
pub fn switch_it(dir: &Path, ws: &str) -> String {
    done(switch(dir, ws), "switch")
}

pub fn back_it(dir: &Path, ws: &str) -> String {
    done(back(dir, ws), "back")
}
