//! The round trip (protocol 2): a workspace is switched to the store, used
//! there the way cel-inbox uses its mailboxes (send, read, resolve, prune),
//! brought back to the files, and compared with what the store held. Every
//! step runs in a scratch folder; nothing touches the box's inbox.

use cel_format::mailboxes::{Files, Mailboxes};
use cel_store::switch::{back, switch};
use cel_store::{mixed, Store};
use sha2::{Digest, Sha256};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

const WS: &str = "w";

fn folder(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("cel-roundtrip-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn mode(p: &Path) -> u32 {
    std::fs::metadata(p).unwrap().permissions().mode() & 0o7777
}

fn sha(p: &Path) -> String {
    Sha256::digest(std::fs::read(p).unwrap())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn put(p: &Path, text: &str, bits: u32) {
    std::fs::write(p, text).unwrap();
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(bits)).unwrap();
}

/// A workspace as protocol-1 writers left it: a5's shapes in the mailbox (an
/// id that repeats, an id that steps back, a record resolved twice, lines out
/// of id order), an archive, and two cursors with odd modes.
fn seed(d: &Path, ws: &str) {
    let lines = [
        r#"{"id":"1000","ts":"t","to":"root","from":"ana","kind":"decision","message":"first"}"#,
        r#"{"id":"900","ts":"t","to":"root","from":"ana","kind":"decision","message":"steps back"}"#,
        r#"{"id":"1000","ts":"t","to":"ana","from":"root","kind":"status","message":"repeated id"}"#,
        r#"{"id":"1100","ts":"t","kind":"resolution","ref":"1000","by":"me","to":"root","message":"resolved by me"}"#,
        r#"{"id":"1200","ts":"t","kind":"resolution","ref":"1000","by":"me","to":"root","message":"resolved by me"}"#,
        r#"{"id":"1050","ts":"t","to":"bob","from":"root","kind":"status","message":"out of order"}"#,
    ];
    put(&d.join(format!("{ws}.jsonl")), &format!("{}\n", lines.join("\n")), 0o644);
    put(
        &d.join(format!("{ws}.archive.jsonl")),
        "{\"id\":\"500\",\"ts\":\"t\",\"to\":\"root\",\"from\":\"ana\",\"kind\":\"status\",\"message\":\"old\"}\n",
        0o640,
    );
    put(&d.join(format!("{ws}.ana.cursor")), "1100", 0o640);
    put(&d.join(format!("{ws}.root.ana.cursor")), "1000", 0o604);
}

/// Unwraps a switch, back or reconcile: its own refusal and a failure of the
/// store both fail the test, with the words the command said.
fn done(r: std::io::Result<Result<String, String>>, what: &str) -> String {
    match r {
        Ok(Ok(said)) => said,
        Ok(Err(why)) => panic!("{what} refused: {why}"),
        Err(e) => panic!("{what} failed: {e}"),
    }
}

fn line(id: &str, kind: &str, from: &str, to: &str, message: &str) -> String {
    format!(r#"{{"id":"{id}","ts":"t","to":"{to}","from":"{from}","kind":"{kind}","message":"{message}"}}"#)
}

fn resolution(id: &str, of: &str) -> String {
    format!(r#"{{"id":"{id}","ts":"t","kind":"resolution","ref":"{of}","by":"me","to":"root","message":"resolved by me"}}"#)
}

/// What a reader sees: each record's id, in file order.
fn ids(mb: &dyn Mailboxes, ws: &str) -> Vec<String> {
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
fn use_it(mb: &dyn Mailboxes, ws: &str) {
    mb.hold(ws)
        .unwrap()
        .append(&line("1300", "status", "ana", "root", "sent in the store"))
        .unwrap();
    mb.hold(ws).unwrap().put_cursor("root", None, "1300").unwrap();
    mb.hold(ws)
        .unwrap()
        .append(&resolution("1400", "1000"))
        .unwrap();
    let text = String::from_utf8(mb.bytes(ws).unwrap()).unwrap();
    let (gone, kept): (Vec<&str>, Vec<&str>) =
        text.lines().partition(|l| l.contains("\"id\":\"900\""));
    let held = mb.hold(ws).unwrap();
    held.archive(format!("{}\n", gone.join("\n")).as_bytes()).unwrap();
    held.rewrite(format!("{}\n", kept.join("\n")).as_bytes()).unwrap();
}

#[test]
fn a_switched_workspace_used_in_the_store_comes_back_as_the_store_held_it() {
    let d = folder("round-trip");
    seed(&d, WS);
    done(switch(&d, WS), "switch");
    let mb = mixed::open(&d);
    use_it(&*mb, WS);
    let store = Store::at(&d);
    let held_mail = store.bytes(WS).unwrap();
    let held_archive = store.archive_bytes(WS).unwrap();
    let held_ids = ids(&*mb, WS);
    let held_root = mb.cursor(WS, "root", None).unwrap().unwrap().mark;

    done(back(&d, WS), "back");

    assert_eq!(std::fs::read(d.join("w.jsonl")).unwrap(), held_mail, "the mailbox bytes");
    assert_eq!(
        std::fs::read(d.join("w.archive.jsonl")).unwrap(),
        held_archive,
        "the archive bytes"
    );
    assert_eq!(mode(&d.join("w.jsonl")), 0o644, "the mailbox's mode");
    assert_eq!(mode(&d.join("w.archive.jsonl")), 0o640, "the archive's mode");
    assert_eq!(mode(&d.join("w.ana.cursor")), 0o640, "a cursor's mode");
    assert_eq!(mode(&d.join("w.root.ana.cursor")), 0o604, "a cursor's mode");
    let files = Files::open(&d);
    assert_eq!(ids(&*files, WS), held_ids, "a protocol-1 reader sees the same records");
    assert_eq!(files.cursor(WS, "root", None).unwrap().unwrap().mark, held_root);
    let mut watcher = files.follow(WS);
    assert!(watcher.new_lines().is_empty(), "a watcher started now announces nothing old");
    std::fs::remove_dir_all(d).unwrap();
}

#[test]
fn a_mailbox_that_got_no_mail_comes_back_with_the_same_sha256() {
    let d = folder("quiet");
    seed(&d, WS);
    let before = sha(&d.join("w.jsonl"));
    done(switch(&d, WS), "switch");
    done(back(&d, WS), "back");
    assert_eq!(sha(&d.join("w.jsonl")), before);
    std::fs::remove_dir_all(d).unwrap();
}
