//! What is on the disk when the machine stops (a power cut, a reset), which a
//! kill test cannot see: after a kill the kernel still writes what it holds.
//!
//! A switch, a bring-back and a reconcile run in a child that records each change
//! of a file, each sync and each commit (`CEL_STORE_TRACE`, src/durable.rs). Two
//! things are asked of that record:
//! - the order: at every commit that speaks of the files, none of them owes a sync;
//! - what it is for: the machine is stopped after each line of it. The files are
//!   then what was last synced (or sized, and zeros where nothing was written yet),
//!   the store what was committed, and the mail must still come back whole.

mod common;

use cel_store::holder::{holder, Holder};
use cel_store::switch::back;
use cel_store::{mixed, Store};
use common::*;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::OpenOptions;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::Child;
use std::time::{Duration, Instant};

const LATE: &str =
    r#"{"id":"2000","ts":"t","to":"root","from":"late","kind":"status","message":"a late writer"}"#;

/// The commits that say something of the files: their length, their hash, or who
/// is in charge. (`modes` keeps each cursor's mode, before anything is sealed.)
const SPEAK: [&str; 5] = [
    "store in charge",
    "late lines",
    "begun",
    "sized",
    "files in charge",
];

#[test]
fn child() {
    child_main();
}

/// The workspace's files by name: what a commit may speak of.
fn named(dir: &Path) -> BTreeMap<String, PathBuf> {
    std::fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter_map(|p| Some((p.file_name()?.to_str()?.to_string(), p)))
        .filter(|(n, _)| {
            n.starts_with("w.")
                && (n.ends_with(".jsonl") || n.ends_with(".cursor") || n == "w.generation")
        })
        .collect()
}

/// Runs `verb` in a child and returns the lines it recorded, each as
/// (`change` | `sync` | `commit`, of what).
fn recorded(dir: &Path, verb: &str) -> Vec<(String, String)> {
    let t = dir.join("trace");
    let _ = std::fs::remove_file(&t);
    let r = ran(child_cmd(dir, verb, &[("CEL_STORE_TRACE", &t)], &[])
        .output()
        .unwrap());
    assert!(r.said.starts_with("CHILD said"), "{verb}: {}", r.said);
    lines_of(&t)
}

fn lines_of(t: &Path) -> Vec<(String, String)> {
    let text = match read_as_cel(t) {
        Ok(b) => String::from_utf8(b).unwrap_or_default(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(e) => panic!("{}: {e}", t.display()),
    };
    text.lines()
        .filter_map(|l| l.split_once(' '))
        .map(|(a, b)| (a.to_string(), b.to_string()))
        .collect()
}

/// Every file, and the folder, owes a sync before the run: nobody who writes
/// mail syncs it. At each commit that speaks of the files nothing may owe one.
fn assert_synced_before_each_commit(before: &BTreeSet<String>, t: &[(String, String)], what: &str) {
    let mut owes = before.clone();
    owes.insert(".".into());
    let mut spoke = 0;
    for (n, (did, of)) in t.iter().enumerate() {
        match did.as_str() {
            "change" => drop(owes.insert(of.clone())),
            "sync" => drop(owes.remove(of)),
            _ if SPEAK.contains(&of.as_str()) => {
                assert!(
                    owes.is_empty(),
                    "{what}: line {n}, commit `{of}`, comes before a sync of {owes:?}\n{t:#?}"
                );
                spoke += 1;
            }
            _ => assert_eq!(of, "modes", "{what}: a commit the test does not know"),
        }
    }
    assert!(spoke > 0, "{what}: no commit was recorded");
}

type Use = fn(&dyn cel_format::mailboxes::Mailboxes, &str);

/// Only prunes, so the files end shorter than they were sealed.
fn prune_one(mb: &dyn cel_format::mailboxes::Mailboxes, ws: &str) {
    let text = String::from_utf8(mb.bytes(ws).unwrap()).unwrap();
    let (gone, kept): (Vec<&str>, Vec<&str>) =
        text.lines().partition(|l| l.contains("\"id\":\"900\""));
    let held = mb.hold(ws).unwrap();
    held.archive(format!("{}\n", gone.join("\n")).as_bytes())
        .unwrap();
    held.rewrite(format!("{}\n", kept.join("\n")).as_bytes())
        .unwrap();
}

const USES: [(&str, Use); 2] = [("grows", use_it), ("shrinks", prune_one)];

/// A seeded workspace, switched, used in the store, with a cursor the store made
/// since and a late line in the sealed file.
fn switched(name: &str, using: Use) -> PathBuf {
    let d = folder(name);
    seed(&d, WS);
    let mut fd = OpenOptions::new()
        .append(true)
        .open(d.join("w.jsonl"))
        .unwrap();
    switch_it(&d, WS);
    let mb = mixed::open(&d);
    using(&*mb, WS);
    mb.hold(WS)
        .unwrap()
        .put_cursor("bob", None, "1050")
        .unwrap();
    late(&mut fd, LATE);
    d
}

#[test]
fn every_commit_that_speaks_of_the_files_comes_after_they_are_synced() {
    let d = folder("durable-switch");
    seed(&d, WS);
    let before = named(&d).into_keys().collect();
    assert_synced_before_each_commit(&before, &recorded(&d, "switch"), "switch");
    std::fs::remove_dir_all(d).unwrap();
    for (shape, using) in USES {
        let d = switched(&format!("durable-{shape}"), using);
        let before = named(&d).into_keys().collect();
        let t = recorded(&d, "back");
        assert_synced_before_each_commit(&before, &t, &format!("back, {shape}"));
        assert_eq!(
            t.iter()
                .filter(|(did, of)| did == "commit" && SPEAK.contains(&of.as_str()))
                .map(|(_, of)| of.as_str())
                .collect::<Vec<_>>(),
            ["late lines", "begun", "sized", "files in charge"]
        );
        std::fs::remove_dir_all(d).unwrap();
        // a reconcile, and one under a bring-back that was killed
        for step in [None, Some("sizing"), Some("rewriting"), Some("restored")] {
            let d = switched(&format!("durable-{shape}-{step:?}"), using);
            if let Some(step) = step {
                killed_at(&d, "back", step);
                let mut fd = OpenOptions::new()
                    .append(true)
                    .open(d.join("w.jsonl"))
                    .unwrap();
                late(&mut fd, &LATE.replace("2000", "2001"));
            }
            for verb in ["reconcile", "back"] {
                let before = named(&d).into_keys().collect();
                let t = recorded(&d, verb);
                assert_synced_before_each_commit(&before, &t, &format!("{verb} after {step:?}"));
            }
            std::fs::remove_dir_all(d).unwrap();
        }
    }
}

/// What tells that a file is not the one it was: its inode, length, modification
/// time and mode. A write moves the modification time; a chmod moves only the change
/// time, and a closed file opened for a read (its mode put back at once) moves that
/// alone, so it is not a change a commit has to speak of.
type Stamp = (u64, u64, i64, i64, u32);

fn stamps(d: &Path) -> BTreeMap<String, Stamp> {
    named(d)
        .into_iter()
        .map(|(n, p)| {
            let m = std::fs::metadata(p).unwrap();
            (n, (m.ino(), m.len(), m.mtime(), m.mtime_nsec(), m.mode()))
        })
        .collect()
}

/// Watches the files from outside while `verb` runs a line at a time: whatever
/// changed since the line before must be named by a `change` line before the
/// next sync or commit, else the record leaves out something that owes a sync.
fn assert_every_change_is_said(dir: &Path, verb: &str, what: &str) {
    let mut was = stamps(dir);
    let mut unsaid: BTreeSet<String> = BTreeSet::new();
    let mut look = |unsaid: &mut BTreeSet<String>| {
        let is = stamps(dir);
        for n in was.keys().chain(is.keys()) {
            match (was.get(n), is.get(n)) {
                (Some(a), Some(b)) if a == b => {}
                (Some(a), Some(b)) => {
                    unsaid.insert(n.clone());
                    if a.0 != b.0 {
                        unsaid.insert(".".into());
                    }
                }
                // an empty new file is its name and nothing more
                (None, Some(b)) => {
                    unsaid.insert(".".into());
                    if b.1 > 0 {
                        unsaid.insert(n.clone());
                    }
                }
                (_, None) => drop(unsaid.insert(".".into())),
            }
        }
        was = is;
    };
    at_each_line(dir, verb, |lines| {
        let (n, (did, of)) = (lines.len() - 1, lines.last().unwrap());
        look(&mut unsaid);
        if did == "change" {
            unsaid.remove(of);
        } else {
            assert!(
                unsaid.is_empty(),
                "{what}: {unsaid:?} changed, and no line says so before line {n} `{did} {of}`"
            );
        }
    });
    look(&mut unsaid);
    assert!(
        unsaid.is_empty(),
        "{what}: {unsaid:?} changed after the last line"
    );
}

/// The record is only worth what it leaves out: a file changed, made or removed
/// without a line would owe a sync nobody asks for.
#[test]
fn no_file_changes_without_a_line_in_the_record() {
    let d = folder("unsaid-switch");
    seed(&d, WS);
    assert_every_change_is_said(&d, "switch", "switch");
    std::fs::remove_dir_all(d).unwrap();
    // a workspace of cursors alone: the lock makes its mailbox
    let d = folder("unsaid-cursors");
    put(&d.join("w.ana.cursor"), "1100", 0o600);
    assert_every_change_is_said(&d, "switch", "switch, cursors alone");
    assert_every_change_is_said(&d, "back", "back, cursors alone");
    std::fs::remove_dir_all(d).unwrap();
    for (shape, using) in USES {
        let d = switched(&format!("unsaid-{shape}"), using);
        assert_every_change_is_said(&d, "reconcile", &format!("reconcile, {shape}"));
        assert_every_change_is_said(&d, "back", &format!("back, {shape}"));
        std::fs::remove_dir_all(d).unwrap();
    }
}

/// A sync that fails fails the step: who is in charge does not change, and the
/// next run ends it.
#[test]
fn a_sync_that_fails_leaves_the_same_side_in_charge() {
    let failed = |d: &Path, verb: &str, n: usize| {
        let step = format!("sync-{n}");
        let r = ran(child_cmd(d, verb, &[], &[("CEL_STORE_FAIL", &step)])
            .output()
            .unwrap());
        assert!(
            r.said.starts_with("CHILD failed") && r.said.contains(&format!("sync {n} failed")),
            "{verb}, sync {n}: {}",
            r.said
        );
    };
    let d = folder("sync-fails-switch");
    seed(&d, WS);
    let modes = |d: &Path| -> Vec<u32> { named(d).values().map(|p| mode(p)).collect() };
    let (all, was) = (read_as_cel(&d.join("w.jsonl")).unwrap(), modes(&d));
    failed(&d, "switch", 1);
    assert_eq!(holder(&d, WS).unwrap(), Holder::Files);
    assert_eq!(modes(&d), was, "unsealed as they were");
    assert_eq!(read_as_cel(&d.join("w.jsonl")).unwrap(), all);
    switch_it(&d, WS);
    std::fs::remove_dir_all(d).unwrap();
    for n in 1..=3 {
        let d = switched(&format!("sync-fails-{n}"), use_it);
        let mut want = ids_of(&mixed::open(&d).bytes(WS).unwrap());
        failed(&d, "back", n);
        assert_eq!(holder(&d, WS).unwrap(), Holder::Store, "sync {n}");
        back_it(&d, WS);
        want.push("2000".into());
        assert_eq!(
            ids_of(&read_as_cel(&d.join("w.jsonl")).unwrap()),
            want,
            "sync {n}"
        );
        std::fs::remove_dir_all(d).unwrap();
    }
}

/// The disk under a running child: what it holds of each file, and which names
/// its folder has, as of the last sync of each.
struct Disk {
    dir: PathBuf,
    held: BTreeMap<String, (Vec<u8>, u32)>,
    names: BTreeSet<String>,
    /// Each file's length as the run last left it, and the files whose length it
    /// has changed since their last sync (a seal changes a mode, not a length).
    len: BTreeMap<String, u64>,
    resized: BTreeSet<String>,
}

fn len(p: &Path) -> u64 {
    std::fs::metadata(p).map_or(0, |m| m.len())
}

fn held(p: &Path) -> Option<(Vec<u8>, u32)> {
    Some((read_as_cel(p).ok()?, mode(p)))
}

impl Disk {
    /// The disk as it was before the run: each file as `lost` left it.
    fn of(dir: &Path, lost: impl Fn(&str, Vec<u8>) -> Vec<u8>) -> Disk {
        let held: BTreeMap<_, _> = named(dir)
            .into_iter()
            .map(|(n, p)| {
                let (b, m) = held(&p).unwrap();
                let b = lost(&n, b);
                (n, (b, m))
            })
            .collect();
        Disk {
            dir: dir.to_path_buf(),
            names: held.keys().cloned().collect(),
            held,
            len: named(dir).into_iter().map(|(n, p)| (n, len(&p))).collect(),
            resized: BTreeSet::new(),
        }
    }

    fn see(&mut self, did: &str, of: &str) {
        match (did, of) {
            ("sync", ".") => self.names = named(&self.dir).into_keys().collect(),
            ("sync", f) => {
                self.resized.remove(f);
                if let Some(h) = held(&self.dir.join(f)) {
                    self.held.insert(f.into(), h);
                }
            }
            ("change", f) if f != "." => {
                let now = len(&self.dir.join(f));
                if self.len.insert(f.into(), now) != Some(now) {
                    self.resized.insert(f.into());
                }
            }
            _ => {}
        }
    }

    /// The folder a machine that stops now starts again with: the store as it is
    /// committed, and each file as it was last synced. With `sized`, a file whose
    /// length the run has changed since has that length and not its new bytes.
    fn cut(&self, to: &Path, sized: bool) {
        let _ = std::fs::remove_dir_all(to);
        std::fs::create_dir_all(to).unwrap();
        for n in &self.names {
            let Some((b, m)) = self.held.get(n) else {
                put(&to.join(n), "", 0o600);
                continue;
            };
            let mut b = b.clone();
            if sized && self.resized.contains(n) {
                b.resize(self.len[n] as usize, 0);
            }
            std::fs::write(to.join(n), b).unwrap();
            std::fs::set_permissions(to.join(n), std::os::unix::fs::PermissionsExt::from_mode(*m))
                .unwrap();
        }
        for f in ["w.db", "w.db-wal"] {
            if self.dir.join(f).exists() {
                std::fs::copy(self.dir.join(f), to.join(f)).unwrap();
            }
        }
    }
}

/// A child held at a line: ended with the test, whatever the test does.
struct HeldChild(Child);

impl Drop for HeldChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Runs `verb` one recorded line at a time. After each line the run is held, and
/// `at` gets the lines so far.
fn at_each_line(dir: &Path, verb: &str, mut at: impl FnMut(&[(String, String)])) {
    let (t, go) = (dir.join("trace"), dir.join("go"));
    let _ = std::fs::remove_file(&t);
    let _ = std::fs::remove_dir_all(&go);
    std::fs::create_dir_all(&go).unwrap();
    let mut c = HeldChild(
        child_cmd(
            dir,
            verb,
            &[("CEL_STORE_TRACE", &t), ("CEL_STORE_STEP", &go)],
            &[],
        )
        .spawn()
        .unwrap(),
    );
    let mut n = 0;
    let end = Instant::now() + Duration::from_secs(60);
    loop {
        let lines = lines_of(&t);
        if n < lines.len() {
            at(&lines[..=n]);
            std::fs::write(go.join(n.to_string()), "").unwrap();
            n += 1;
        } else if c.0.try_wait().unwrap().is_some() && lines_of(&t).len() == n {
            break;
        } else {
            assert!(Instant::now() < end, "{verb} stopped recording at line {n}");
            std::thread::sleep(Duration::from_millis(1));
        }
    }
    assert!(n > 2, "{verb}: only {n} lines were recorded");
}

/// Stops the machine after each line of `verb`: `check` gets the folder it would
/// start again with, what had just happened, and the lines so far.
fn stopped_at_each_line(
    mut disk: Disk,
    verb: &str,
    mut check: impl FnMut(&Path, &str, &[(String, String)]),
) {
    let dir = disk.dir.clone();
    let cut = dir.with_extension("cut");
    at_each_line(&dir, verb, |lines| {
        let (n, (did, of)) = (lines.len() - 1, lines.last().unwrap());
        disk.see(did, of);
        for sized in [false, true] {
            disk.cut(&cut, sized);
            let at = format!("{verb}, line {n} `{did} {of}`, sized {sized}");
            check(&cut, &at, lines);
        }
    });
    let _ = std::fs::remove_dir_all(cut);
}

fn ids_of(b: &[u8]) -> Vec<String> {
    std::str::from_utf8(b)
        .expect("text, not zeros or half a line")
        .lines()
        .map(|l| {
            l.split("\"id\":\"")
                .nth(1)
                .and_then(|r| r.split('"').next())
                .unwrap_or_else(|| panic!("not a record: {l:?}"))
                .to_string()
        })
        .collect()
}

#[test]
fn a_machine_that_stops_during_a_bring_back_gets_its_mail_back_whole() {
    for (shape, using) in USES {
        let d = switched(&format!("cut-back-{shape}"), using);
        let mb = mixed::open(&d);
        let want = ids_of(&mb.bytes(WS).unwrap());
        let archive = ids_of(&Store::at(&d).archive_bytes(WS).unwrap());
        // the late line was appended and never synced
        let disk = Disk::of(&d, |n, b| {
            if n == "w.jsonl" {
                b[..b.len() - LATE.len() - 1].to_vec()
            } else {
                b
            }
        });
        stopped_at_each_line(disk, "back", |cut, at, lines| {
            let who = holder(cut, WS).unwrap_or_else(|e| panic!("{shape}: {at}: {e}"));
            match back(cut, WS) {
                Ok(Ok(_)) => {}
                r => panic!("{shape}: {at}: the next back: {r:?}"),
            }
            let mut got = ids_of(&read_as_cel(&cut.join("w.jsonl")).unwrap());
            // the late line may be lost with the machine until a commit takes it
            let taken = lines
                .iter()
                .any(|(d, o)| d == "commit" && o == "late lines");
            if got.last().is_some_and(|l| l == "2000") {
                got.pop();
            } else {
                assert!(
                    !taken,
                    "{shape}: {at}: the late line was taken, and is lost"
                );
                assert_eq!(who, Holder::Store, "{shape}: {at}");
            }
            assert_eq!(got, want, "{shape}: {at}: the mail");
            assert_eq!(
                ids_of(&read_as_cel(&cut.join("w.archive.jsonl")).unwrap()),
                archive,
                "{shape}: {at}: the archive"
            );
            for (who, mark) in [("ana", "1100"), ("root.ana", "1000"), ("bob", "1050")] {
                let c =
                    String::from_utf8(read_as_cel(&cut.join(format!("w.{who}.cursor"))).unwrap())
                        .unwrap();
                assert_eq!(c.trim(), mark, "{shape}: {at}: {who}'s cursor");
            }
        });
        std::fs::remove_dir_all(d).unwrap();
    }
}

#[test]
fn a_machine_that_stops_during_a_switch_loses_nothing_the_store_answers_for() {
    let d = folder("cut-switch");
    seed(&d, WS);
    let all = ids_of(&read_as_cel(&d.join("w.jsonl")).unwrap());
    // the last line was sent a moment ago and never synced
    let disk = Disk::of(&d, |n, b| {
        if n == "w.jsonl" {
            let end = b[..b.len() - 1].iter().rposition(|&c| c == b'\n').unwrap() + 1;
            b[..end].to_vec()
        } else {
            b
        }
    });
    stopped_at_each_line(disk, "switch", |cut, at, _| {
        let who = holder(cut, WS).unwrap_or_else(|e| panic!("{at}: {e}"));
        if who == Holder::Files {
            switch_it(cut, WS);
        } else {
            let mb = mixed::open(cut);
            assert_eq!(ids_of(&mb.bytes(WS).unwrap()), all, "{at}: in the store");
        }
        match back(cut, WS) {
            Ok(Ok(_)) => {}
            r => panic!("{at}: a back from there: {r:?}"),
        }
        let got = ids_of(&read_as_cel(&cut.join("w.jsonl")).unwrap());
        assert!(got == all || got == all[..all.len() - 1], "{at}: {got:?}");
    });
    std::fs::remove_dir_all(d).unwrap();
}

/// A bring-back reads back everything it wrote, not the mailbox alone: a wrong
/// archive or cursor leaves the store in charge.
#[test]
fn a_bring_back_that_wrote_a_wrong_archive_or_cursor_leaves_the_store_in_charge() {
    for spoil in [
        "w.jsonl",
        "w.archive.jsonl",
        "w.ana.cursor",
        "w.extra.cursor",
    ] {
        let d = switched(&format!("spoiled-{spoil}"), use_it);
        let (mark, go) = (d.join("mark"), d.join("go"));
        let c = child_cmd(
            &d,
            "back",
            &[("CEL_STORE_MARK", &mark), ("CEL_STORE_GO", &go)],
            &[("CEL_STORE_PAUSE", "written")],
        )
        .spawn()
        .unwrap();
        let end = Instant::now() + Duration::from_secs(10);
        while !mark.exists() {
            assert!(Instant::now() < end, "{spoil}: the back never wrote");
            std::thread::sleep(Duration::from_millis(2));
        }
        let p = d.join(spoil);
        let mut b = std::fs::read(&p).unwrap_or_default();
        b.push(b'9');
        std::fs::write(&p, b).unwrap();
        std::fs::write(&go, "").unwrap();
        let r = ran(c.wait_with_output().unwrap());
        assert!(
            r.said.starts_with("CHILD failed") && r.said.contains(spoil),
            "{spoil}: {}",
            r.said
        );
        assert_eq!(holder(&d, WS).unwrap(), Holder::Store, "{spoil}");
        std::fs::remove_dir_all(d).unwrap();
    }
}
