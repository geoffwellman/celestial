//! Switch, back and reconcile in any order, each killed at any step, with
//! sends, prunes and late writers between them. Each walk is a list of steps
//! drawn from its seed, checked against a model of two lists: the ids the
//! mailbox must hold and the ids its archive must hold, each once. Nothing in a
//! walk is damage, so nothing may be refused, and a last back always finishes.
//!
//! The kill-point tests name one order each; this one is for the orders nobody
//! thought of. `WALKS=<n>` runs more walks (default 40), and a failure
//! prints its seed and its steps; `WALK=<seed>` runs that one alone.

mod common;

use cel_format::mailboxes::{Follow, Mailboxes};
use cel_store::holder::{holder, Holder};
use cel_store::{mixed, Store};
use common::*;
use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::panic::{catch_unwind, resume_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};

#[test]
fn child() {
    child_main();
}

/// xorshift64*: the walks are the same on every box.
struct Rng(u64);

impl Rng {
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        (self.0.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 33) as usize % n
    }
}

struct Walk {
    dir: PathBuf,
    mb: Box<dyn Mailboxes>,
    follow: Box<dyn Follow>,
    late_mail: File,
    late_archive: File,
    rng: Rng,
    next: u32,
    /// The ids sent since the walk began, and where the model says each is.
    mail: Vec<String>,
    archive: Vec<String>,
    /// The ids the seed put in, which a watch must never announce.
    seeded: Vec<String>,
    /// The ids a watch must announce, each once: every message since it began.
    sent: Vec<String>,
    announced: Vec<String>,
    steps: Vec<String>,
}

fn opened(p: &Path) -> File {
    OpenOptions::new().append(true).open(p).unwrap()
}

fn id_of(raw: &str) -> String {
    raw.split("\"id\":\"")
        .nth(1)
        .and_then(|r| r.split('"').next())
        .unwrap_or_else(|| panic!("no id in {raw:?}"))
        .to_string()
}

fn lines(bytes: &[u8]) -> Vec<String> {
    let text = std::str::from_utf8(bytes).unwrap();
    assert!(
        text.is_empty() || text.ends_with('\n'),
        "it ends in a whole line"
    );
    text.lines().map(str::to_string).collect()
}

fn count(ids: &[String]) -> BTreeMap<&str, usize> {
    let mut m = BTreeMap::new();
    for id in ids {
        *m.entry(id.as_str()).or_insert(0) += 1;
    }
    m
}

impl Walk {
    fn new(seed_no: u64) -> Walk {
        let dir = folder(&format!("walk-{seed_no}"));
        seed(&dir, WS);
        let read = |name: &str| -> Vec<String> {
            lines(&std::fs::read(dir.join(name)).unwrap())
                .iter()
                .map(|l| id_of(l))
                .collect()
        };
        let mail = read("w.jsonl");
        let archive = read("w.archive.jsonl");
        let mb = mixed::open(&dir);
        let follow = mb.follow(WS);
        Walk {
            late_mail: opened(&dir.join("w.jsonl")),
            late_archive: opened(&dir.join("w.archive.jsonl")),
            mb,
            follow,
            rng: Rng(seed_no.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1),
            next: 3000,
            seeded: mail.clone(),
            mail,
            archive,
            sent: Vec::new(),
            announced: Vec::new(),
            steps: Vec::new(),
            dir,
        }
    }

    /// A message of its own length, so a length that is wrong by one line is
    /// never right by luck.
    fn message(&mut self) -> (String, String) {
        self.next += 1;
        let id = self.next.to_string();
        let body = "x".repeat(1 + self.rng.below(90));
        let raw = line(&id, "status", "ana", "root", &body);
        (id, raw)
    }

    fn step(&mut self) {
        self.act();
        self.look();
    }

    fn act(&mut self) {
        match self.rng.below(16) {
            0..=2 => self.send(),
            3..=4 => self.late_line(),
            5 => self.late_archive_line(),
            6..=7 => self.prune(),
            8..=10 => self.runs("reconcile"),
            11 => self.runs("switch"),
            12 => {
                let steps = ["imported", "verified", "sealed", "in-charge"];
                let at = steps[self.rng.below(steps.len())];
                self.killed("switch", at);
            }
            13 => self.runs("back"),
            _ => {
                let at = BACK_STEPS[self.rng.below(BACK_STEPS.len())];
                self.killed("back", at);
            }
        }
    }

    fn send(&mut self) {
        let (id, raw) = self.message();
        self.steps.push(format!("send {id}"));
        self.mb.hold(WS).unwrap().append(&raw).unwrap();
        self.sent.push(id.clone());
        self.mail.push(id);
    }

    /// A process that opened the mailbox before a seal writes through its
    /// descriptor, whoever is in charge.
    fn late_line(&mut self) {
        let (id, raw) = self.message();
        self.steps.push(format!("late line {id}"));
        late(&mut self.late_mail, &raw);
        self.sent.push(id.clone());
        self.mail.push(id);
    }

    fn late_archive_line(&mut self) {
        let (id, raw) = self.message();
        self.steps.push(format!("late archive line {id}"));
        late(&mut self.late_archive, &raw);
        self.archive.push(id);
    }

    /// Moves one or two lines a reader can see to the archive, as a prune does.
    fn prune(&mut self) {
        let all = lines(&self.mb.bytes(WS).unwrap());
        if all.is_empty() {
            return;
        }
        let held = self.mb.hold(WS).unwrap();
        let from = self.rng.below(all.len());
        let to = (from + 1 + self.rng.below(2)).min(all.len());
        let gone = all[from..to].to_vec();
        self.steps.push(format!(
            "prune {:?}",
            gone.iter().map(|l| id_of(l)).collect::<Vec<_>>()
        ));
        held.archive(format!("{}\n", gone.join("\n")).as_bytes())
            .unwrap();
        let mut kept = String::new();
        for l in all[..from].iter().chain(&all[to..]) {
            kept.push_str(l);
            kept.push('\n');
        }
        held.rewrite(kept.as_bytes()).unwrap();
        drop(held);
        for l in &gone {
            let id = id_of(l);
            let at = self.mail.iter().position(|m| *m == id).unwrap();
            self.mail.remove(at);
            self.archive.push(id);
        }
    }

    /// The watch looks after every step, as a running one does: each change
    /// wakes it, and so does what its own look changed (the first open after a
    /// kill tidies the store's log), so it looks twice. One that sleeps through a prune of the files keeps a byte
    /// offset the prune has moved; that is so without a store, and is not what
    /// these walks are for.
    fn look(&mut self) {
        let mut got = self.follow.new_lines();
        got.extend(self.follow.new_lines());
        for l in got {
            let id = id_of(std::str::from_utf8(&l).unwrap());
            assert!(
                !self.seeded.contains(&id),
                "the watch announced {id}, from before it began"
            );
            assert!(
                !self.announced.contains(&id),
                "the watch announced {id} twice"
            );
            self.announced.push(id);
        }
    }

    fn runs(&mut self, verb: &str) {
        let who = holder(&self.dir, WS).unwrap();
        self.steps.push(format!("{verb} ({who:?})"));
        // a switch of a switched workspace says so, and that is not a refusal of its mail
        if verb == "switch" && who == Holder::Store {
            return;
        }
        let r = run(&self.dir, verb);
        assert!(
            r.said.starts_with("CHILD said") || (verb == "reconcile" && who == Holder::Files),
            "{verb}: {}",
            r.said
        );
    }

    fn killed(&mut self, verb: &str, at: &str) {
        let who = holder(&self.dir, WS).unwrap();
        if (verb == "switch") == (who == Holder::Store) {
            return;
        }
        self.steps.push(format!("{verb} killed at {at}"));
        let r = ran(child_cmd(&self.dir, verb, &[], &[("CEL_STORE_KILL", at)])
            .output()
            .unwrap());
        assert_eq!(r.code, KILLED, "{verb} is killed at {at}: {}", r.said);
    }

    /// The walk's end: whoever is in charge, a back leaves the files holding
    /// every line once.
    fn finish(&mut self) {
        self.runs("back");
        assert_eq!(holder(&self.dir, WS).unwrap(), Holder::Files);
        for (name, want) in [("w.jsonl", &self.mail), ("w.archive.jsonl", &self.archive)] {
            let got: Vec<String> = lines(&std::fs::read(self.dir.join(name)).unwrap())
                .iter()
                .map(|l| id_of(l))
                .collect();
            assert_eq!(count(&got), count(want), "{name}: each line once");
        }
        self.look();
        assert_eq!(
            count(&self.announced),
            count(&self.sent),
            "the watch announced each message once"
        );
    }
}

fn walk(seed_no: u64) {
    let mut w = Walk::new(seed_no);
    let r = catch_unwind(AssertUnwindSafe(|| {
        for _ in 0..14 {
            w.step();
        }
        w.finish();
    }));
    if let Err(e) = r {
        eprintln!("walk {seed_no}:\n  {}", w.steps.join("\n  "));
        eprintln!(
            "  the store holds {:?} bytes",
            Store::at(&w.dir).bytes(WS).map(|b| b.len())
        );
        let _ = std::fs::remove_dir_all(&w.dir);
        resume_unwind(e);
    }
    std::fs::remove_dir_all(&w.dir).unwrap();
}

#[test]
fn every_line_is_kept_once_whatever_the_order_and_wherever_a_kill_lands() {
    let asked = |name: &str| std::env::var(name).ok().and_then(|v| v.parse::<u64>().ok());
    if let Some(one) = asked("WALK") {
        return walk(one);
    }
    let failed: Vec<u64> = (1..=asked("WALKS").unwrap_or(40))
        .filter(|&n| catch_unwind(|| walk(n)).is_err())
        .collect();
    assert!(failed.is_empty(), "walks that failed: {failed:?}");
}
