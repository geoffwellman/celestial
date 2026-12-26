//! `cel store import|verify|export` where a mistake would lose mail: a store
//! changed since its import, a line only one of the two readers takes, and a
//! workspace with nothing but cursors. The command's own exit status and the
//! store's content are what is checked; tests/store.test.sh has the words.

use cel_format::mailboxes::Mailboxes;
use cel_store::Store;
use std::path::{Path, PathBuf};

struct Box2 {
    root: PathBuf,
}

impl Box2 {
    /// A folder of files and a folder for the store, both empty.
    fn new(name: &str) -> Box2 {
        let root = std::env::temp_dir().join(format!("cel-moves-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        for d in ["files", "store", "out"] {
            std::fs::create_dir_all(root.join(d)).unwrap();
        }
        Box2 { root }
    }
    fn at(&self, d: &str) -> PathBuf {
        self.root.join(d)
    }
    fn put(&self, name: &str, text: &str) {
        std::fs::write(self.at("files").join(name), text).unwrap();
    }
    fn cel(&self, verb: &str, from: &str, to: &str, more: &[&str]) -> i32 {
        let path = |p: PathBuf| p.to_str().unwrap().to_string();
        let mut a = vec![
            verb.to_string(),
            "--from".into(),
            path(self.at(from)),
            "--to".into(),
            path(self.at(to)),
        ];
        a.extend(more.iter().map(|s| s.to_string()));
        cel_store::main(&a)
    }
    fn store(&self) -> Store {
        Store::at(&self.at("store"))
    }
    fn mail(&self, ws: &str) -> String {
        String::from_utf8(self.store().bytes(ws).unwrap()).unwrap()
    }
}

impl Drop for Box2 {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn rec(id: &str) -> String {
    format!("{{\"id\":\"{id}\",\"kind\":\"status\",\"to\":\"ana\"}}\n")
}

fn read(p: &Path) -> String {
    std::fs::read_to_string(p).unwrap()
}

#[test]
fn mail_only_the_store_holds_is_kept_until_told_otherwise() {
    let b = Box2::new("changed");
    b.put("w.jsonl", &rec("1"));
    b.put("quiet.jsonl", &rec("5"));
    assert_eq!(b.cel("import", "files", "store", &[]), 0);
    // The store is in use: mail arrives in it, and some of it is archived.
    let h = b.store().hold("w").unwrap().append(rec("2").trim_end());
    h.unwrap();
    b.store()
        .hold("w")
        .unwrap()
        .archive(rec("0").as_bytes())
        .unwrap();
    // Back to the files, which then take mail of their own.
    assert_eq!(b.cel("export", "store", "out", &[]), 0);
    let out = b.at("out").join("w.jsonl");
    assert_eq!(read(&out), rec("1") + &rec("2"));
    b.put("w.jsonl", &(read(&out) + &rec("3")));
    b.put("w.archive.jsonl", &rec("0"));
    b.put("quiet.jsonl", &(rec("5") + &rec("6")));

    // Forward again: the changed one is refused as it is, the other imported.
    assert_eq!(b.cel("import", "files", "store", &[]), 1);
    assert_eq!(b.mail("w"), rec("1") + &rec("2"));
    assert_eq!(b.mail("quiet"), rec("5") + &rec("6"));
    // Told that the files win for another, this one is refused all the same.
    let other = ["--replace", "quiet"];
    assert_eq!(b.cel("import", "files", "store", &other), 1);
    assert_eq!(b.mail("w"), rec("1") + &rec("2"));
    for wrong in [&["--replace"][..], &["--replace", "nobody"]] {
        assert_ne!(b.cel("import", "files", "store", wrong), 0);
    }
    // Told that they win here, nothing is there twice.
    assert_eq!(b.cel("import", "files", "store", &["--replace", "w"]), 0);
    assert_eq!(b.mail("w"), rec("1") + &rec("2") + &rec("3"));
    assert_eq!(b.store().archive_bytes("w").unwrap(), rec("0").as_bytes());
    assert_eq!(b.cel("verify", "files", "store", &[]), 0);
    // And it is a copy again: the next import needs no telling.
    b.put("w.jsonl", &(b.mail("w") + &rec("4")));
    assert_eq!(b.cel("import", "files", "store", &[]), 0);
    assert_eq!(b.cel("verify", "files", "store", &[]), 0);
}

#[test]
fn a_cursor_moved_in_the_store_is_a_change_too() {
    let b = Box2::new("cursor");
    b.put("w.jsonl", &rec("1"));
    b.put("w.ana.cursor", "0");
    assert_eq!(b.cel("import", "files", "store", &[]), 0);
    b.store()
        .hold("w")
        .unwrap()
        .put_cursor("ana", None, "1")
        .unwrap();
    assert_eq!(b.cel("import", "files", "store", &[]), 1);
    assert_eq!(b.cel("export", "store", "out", &[]), 0);
    assert_eq!(read(&b.at("out").join("w.ana.cursor")), "1");
}

#[test]
fn a_line_sqlite_cannot_read_refuses_its_own_mailbox_only() {
    let b = Box2::new("reads");
    // cel's reader takes both; SQLite takes neither.
    b.put(
        "a.jsonl",
        &(rec("1") + "{\"id\":\"2\",\"message\":\"a\tb\"}\n"),
    );
    b.put("b.jsonl", "{\"id\":\"3\",\"n\":01}\n");
    b.put("c.jsonl", &rec("4"));
    assert_eq!(b.cel("import", "files", "store", &[]), 1);
    assert_eq!(b.store().workspaces().unwrap(), ["c"]);
    assert_eq!(b.mail("c"), rec("4"));
    let held = b.store();
    let h = held.hold("c").unwrap();
    assert!(h.append("{\"id\":\"5\",\"n\":01}").is_err());
    h.append(rec("6").trim_end()).unwrap();
    drop(h);
    assert_eq!(b.mail("c"), rec("4") + &rec("6"));
}

#[test]
fn a_workspace_with_only_cursors_is_moved_and_checked() {
    let b = Box2::new("cursors");
    b.put("w.jsonl", &rec("1"));
    b.put("quiet.ana.cursor", "7\n");
    b.put("quiet.ana.ops.cursor", "8\n");
    assert_eq!(b.cel("import", "files", "store", &[]), 0);
    assert_eq!(b.cel("verify", "files", "store", &[]), 0);
    assert_eq!(b.cel("export", "store", "out", &[]), 0);
    assert_eq!(read(&b.at("out").join("quiet.ana.cursor")), "7\n");
    assert_eq!(read(&b.at("out").join("quiet.ana.ops.cursor")), "8\n");
    assert!(!b.at("out").join("quiet.jsonl").exists());
    b.put("quiet.ana.cursor", "9\n");
    assert_eq!(b.cel("verify", "files", "store", &[]), 1);
}

#[test]
fn an_archive_whose_workspace_left_the_files_is_not_passed_over() {
    let b = Box2::new("archive");
    b.put("w.jsonl", &rec("1"));
    b.put("old.archive.jsonl", &rec("2"));
    assert_eq!(b.cel("import", "files", "store", &[]), 0);
    std::fs::remove_file(b.at("files").join("old.archive.jsonl")).unwrap();
    assert_eq!(b.cel("verify", "files", "store", &[]), 1);
    assert_eq!(b.cel("import", "files", "store", &[]), 1);
    assert_eq!(b.store().archive_bytes("old").unwrap(), rec("2").as_bytes());
    let gone = ["--replace", "old"];
    assert_eq!(b.cel("import", "files", "store", &gone), 0);
    assert_eq!(b.cel("verify", "files", "store", &[]), 0);
}

/// The folder's entries, sorted.
fn listing(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

#[test]
fn each_verb_names_one_workspace_at_a_time() {
    let b = Box2::new("only");
    b.put("alpha.jsonl", &rec("1"));
    b.put("beta.jsonl", &rec("2"));
    assert_eq!(
        b.cel("import", "files", "store", &["--workspace", "alpha"]),
        0
    );
    assert_eq!(
        b.store().names().unwrap(),
        ["alpha"],
        "only alpha has a store file"
    );
    assert_ne!(
        b.cel("import", "files", "store", &["--workspace", "nobody"]),
        0,
        "an unknown workspace is refused"
    );
    assert_eq!(
        b.store().names().unwrap(),
        ["alpha"],
        "and nothing was done"
    );
    assert_eq!(b.cel("import", "files", "store", &[]), 0);
    assert_eq!(b.store().names().unwrap(), ["alpha", "beta"]);
    b.put("beta.jsonl", &(rec("2") + &rec("3")));
    assert_eq!(
        b.cel("verify", "files", "store", &["--workspace", "alpha"]),
        0
    );
    assert_eq!(
        b.cel("verify", "files", "store", &["--workspace", "beta"]),
        1
    );
    assert_eq!(b.cel("verify", "files", "store", &[]), 1);
    assert_eq!(
        b.cel("export", "store", "out", &["--workspace", "alpha"]),
        0
    );
    assert!(b.at("out").join("alpha.jsonl").exists());
    assert!(
        !b.at("out").join("beta.jsonl").exists(),
        "beta was not asked for"
    );
}

/// Export is the way back to files: a workspace asked for by name that the
/// store does not hold is refused, not reported as zero files written.
#[test]
fn export_refuses_a_workspace_the_store_does_not_hold() {
    let b = Box2::new("absent");
    b.put("alpha.jsonl", &rec("1"));
    b.put("beta.jsonl", &rec("2"));
    assert_eq!(
        b.cel("import", "files", "store", &["--workspace", "alpha"]),
        0
    );
    let to = b.at("out");
    let args: Vec<String> = [
        "export",
        "--from",
        b.at("store").to_str().unwrap(),
        "--to",
        to.to_str().unwrap(),
        "--workspace",
        "beta",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    std::fs::copy(
        b.at("files").join("beta.jsonl"),
        b.at("store").join("beta.jsonl"),
    )
    .unwrap();
    assert_ne!(
        cel_store::main(&args),
        0,
        "beta is only a file, not in the store"
    );
    assert!(!to.join("beta.jsonl").exists());
}

/// A damaged store file refuses its own workspace, named, and the others are
/// still verified, exported and read. The damaged workspace comes first in
/// name order, so a run that stopped at its refusal would leave the rest out.
#[test]
fn a_damaged_store_file_is_refused_alone() {
    let b = Box2::new("damage");
    b.put("alpha.jsonl", &rec("1"));
    b.put("beta.jsonl", &rec("2"));
    assert_eq!(b.cel("import", "files", "store", &[]), 0);
    // its log still holds every page: with it, the mail would be read whole
    for f in ["alpha.db-wal", "alpha.db-shm"] {
        std::fs::remove_file(b.at("store").join(f)).unwrap();
    }
    std::fs::write(b.at("store").join("alpha.db"), b"not a store\n").unwrap();
    assert_eq!(
        b.cel("verify", "files", "store", &["--workspace", "beta"]),
        0
    );
    assert_eq!(
        b.cel("verify", "files", "store", &[]),
        1,
        "alpha is refused"
    );
    assert_eq!(b.cel("export", "store", "out", &[]), 1, "alpha is refused");
    assert!(
        b.at("out").join("beta.jsonl").exists(),
        "beta, after alpha, is exported"
    );
    assert_eq!(b.mail("beta"), rec("2"));
}

/// Something that is no file where a store file belongs, and nothing else
/// wrong: export and verify say so and exit 1, where passing it over would
/// call the way back whole.
#[test]
fn a_folder_in_a_store_files_place_is_refused_not_passed_over() {
    let b = Box2::new("folder");
    b.put("alpha.jsonl", &rec("1"));
    assert_eq!(b.cel("import", "files", "store", &[]), 0);
    assert_eq!(b.cel("export", "store", "whole", &[]), 0);
    std::fs::create_dir(b.at("store").join("gamma.db")).unwrap();
    assert_eq!(b.cel("export", "store", "out", &[]), 1);
    assert!(b.at("out").join("alpha.jsonl").exists(), "alpha is written");
    assert_eq!(b.cel("verify", "files", "store", &[]), 1);
}

/// Verify reads: a workspace that is only in the files is reported, and no
/// store file is made for it.
#[test]
fn verify_makes_no_store_file_for_a_workspace_it_only_reads() {
    let b = Box2::new("noread");
    b.put("alpha.jsonl", &rec("1"));
    b.put("beta.jsonl", &rec("2"));
    assert_eq!(
        b.cel("import", "files", "store", &["--workspace", "alpha"]),
        0
    );
    let before = listing(&b.at("store"));
    assert_eq!(
        b.cel("verify", "files", "store", &[]),
        1,
        "beta is in the files only"
    );
    assert_eq!(listing(&b.at("store")), before, "verify made no file");
}
