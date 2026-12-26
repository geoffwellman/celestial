//! Sends, prunes, late writers, reconciles, switches, backs and kills in any
//! order, with the watch looking at random moments between them. A walk is a
//! start and a list of steps. `generate` draws one from a seed; the named walks
//! at the end are written out by hand, one per fault a walk found, so that they
//! do not depend on the generator.
//!
//! Each walk is checked against a model. The mailbox and the archive must hold
//! each of their ids once, and the watch must announce every message sent after
//! it began, each once and in the order sent: nothing before it began, nothing
//! twice, nothing before it was sent, and nothing from a line still half written.
//! Nothing in a walk is damage, so nothing may be refused.
//!
//! `WALK_SECS=<s>` runs random walks for that many seconds (default 20), `WALKS=<n>`
//! runs exactly n, and `WALK=<seed>` runs one. A failure prints its seed and its
//! steps in the form the named walks take.

mod common;

use cel_format::mailboxes::{Follow, Mailboxes};
use cel_store::holder::{holder, Holder};
use cel_store::mixed;
use cel_store::switch::{back, reconcile, switch};
use common::*;
use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::panic::{catch_unwind, resume_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

#[test]
fn child() {
    child_main();
}

/// How the workspace is as the walk begins.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Start {
    /// The seed's mailbox and archive, the archive ending in a newline.
    Seeded,
    /// The seed's mailbox and no archive at all.
    NoArchive,
    /// The seed's mailbox, and an archive whose last line has no newline.
    ArchiveNoNewline,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Op {
    /// A send, its body this many bytes long.
    Send(usize),
    /// A process that opened the mailbox before its seal appends a line.
    LateLine(usize),
    /// A late write to the archive: a message that a prune archived.
    LateArchive(usize),
    /// A prune: `count` lines, from line `at` (taken modulo the mailbox's length).
    Prune {
        at: usize,
        count: usize,
    },
    Reconcile,
    Switch,
    Back,
    /// A switch killed at this step.
    KillSwitch(&'static str),
    /// A back killed at this step.
    KillBack(&'static str),
    /// The watch looks this many times, at this moment.
    Look(usize),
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

const SWITCH_STEPS: [&str; 4] = ["imported", "verified", "sealed", "in-charge"];

/// A walk drawn from `seed`: its start, and its steps. Looks fall at random
/// moments, sometimes after one step, sometimes after several.
pub fn generate(seed: u64) -> (Start, Vec<Op>) {
    let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
    let start = match rng.below(3) {
        0 => Start::Seeded,
        1 => Start::NoArchive,
        _ => Start::ArchiveNoNewline,
    };
    let files_only = rng.below(3) == 0;
    let mut ops = Vec::new();
    for _ in 0..8 + rng.below(20) {
        let op = match rng.below(20) {
            0..=3 => Op::Send(1 + rng.below(90)),
            4 => Op::LateLine(1 + rng.below(90)),
            5 => Op::LateArchive(1 + rng.below(90)),
            6..=8 => Op::Prune {
                at: rng.below(1000),
                count: 1 + rng.below(2),
            },
            9 => Op::Reconcile,
            10..=13 if files_only => Op::Send(1 + rng.below(90)),
            10 => Op::Switch,
            11 => Op::Back,
            12 => Op::KillSwitch(SWITCH_STEPS[rng.below(SWITCH_STEPS.len())]),
            13 => Op::KillBack(BACK_STEPS[rng.below(BACK_STEPS.len())]),
            _ => Op::Prune {
                at: rng.below(1000),
                count: 1,
            },
        };
        ops.push(op);
        if rng.below(2) == 0 {
            ops.push(Op::Look(1 + rng.below(2)));
        }
    }
    ops.push(Op::Look(1));
    (start, ops)
}

/// The walk as the list it is, in the form the named walks take.
pub fn literal(start: Start, ops: &[Op]) -> String {
    let mut s = format!("    Start::{start:?}, &[\n");
    for op in ops {
        s.push_str(&format!("        Op::{op:?},\n"));
    }
    s.push_str("    ]");
    s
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

/// The ids of the lines of `bytes`, a last line without its newline included.
fn ids_of(bytes: &[u8]) -> Vec<String> {
    String::from_utf8_lossy(bytes)
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(id_of)
        .collect()
}

fn read_or_empty(p: &Path) -> Vec<u8> {
    match read_as_cel(p) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(e) => panic!("{}: {e}", p.display()),
    }
}

fn count(ids: &[String]) -> BTreeMap<&str, usize> {
    let mut m = BTreeMap::new();
    for id in ids {
        *m.entry(id.as_str()).or_insert(0) += 1;
    }
    m
}

/// The workspace as `start` says, over the seed's.
fn shape(dir: &Path, start: Start) {
    let arc = dir.join(format!("{WS}.archive.jsonl"));
    match start {
        Start::Seeded => {}
        Start::NoArchive => std::fs::remove_file(&arc).unwrap(),
        Start::ArchiveNoNewline => {
            // The unfinished last line holds the newest id: it is old mail, and
            // must be counted as old before its newline comes.
            let text = std::fs::read_to_string(&arc)
                .unwrap()
                .replace("\"id\":\"500\"", "\"id\":\"2000\"");
            std::fs::write(&arc, text.trim_end_matches('\n')).unwrap();
        }
    }
}

struct Walk {
    dir: PathBuf,
    mb: Box<dyn Mailboxes>,
    follow: Box<dyn Follow>,
    late_mail: File,
    late_archive: Option<File>,
    next: u32,
    /// The ids the mailbox and the archive must hold, each as many times as listed.
    mail: Vec<String>,
    archive: Vec<String>,
    /// Every message sent since the walk began, in the order sent.
    sent: Vec<String>,
    /// The ids before the watch began, which it must never announce.
    seeded: Vec<String>,
    announced: Vec<String>,
    /// The late lines and late archive lines: a message a writer delivered
    /// through a descriptor the seal had left open. It reaches the watch when
    /// it is delivered, possibly after later messages were announced: announced
    /// then, once, and held to no order.
    late: Vec<String>,
    /// The last announcement that is held to the order sent.
    last_ordered: Option<String>,
}

impl Walk {
    fn new(label: &str, start: Start) -> Walk {
        let dir = folder(label);
        seed(&dir, WS);
        shape(&dir, start);
        let mail = ids_of(&read_or_empty(&dir.join(format!("{WS}.jsonl"))));
        let archive = ids_of(&read_or_empty(&dir.join(format!("{WS}.archive.jsonl"))));
        let mb = mixed::open(&dir);
        let follow = mb.follow(WS);
        let seeded = mail.iter().chain(&archive).cloned().collect();
        Walk {
            late_mail: opened(&dir.join(format!("{WS}.jsonl"))),
            late_archive: None,
            mb,
            follow,
            next: 3000,
            mail,
            archive,
            sent: Vec::new(),
            seeded,
            announced: Vec::new(),
            late: Vec::new(),
            last_ordered: None,
            dir,
        }
    }

    /// A message of `len` body bytes, with the next id.
    fn message(&mut self, len: usize) -> (String, String) {
        self.next += 1;
        let id = self.next.to_string();
        let raw = line(&id, "status", "ana", "root", &"x".repeat(len));
        (id, raw)
    }

    fn op(&mut self, op: &Op) {
        match *op {
            Op::Send(len) => self.send(len),
            Op::LateLine(len) => self.late_line(len),
            Op::LateArchive(len) => self.late_archive_line(len),
            Op::Prune { at, count } => self.prune(at, count),
            Op::Reconcile => self.reconcile(),
            Op::Switch => self.switch(),
            Op::Back => self.back(),
            Op::KillSwitch(at) => {
                if holder(&self.dir, WS).unwrap() == Holder::Files {
                    let r = killed_at(&self.dir, "switch", at);
                    assert_eq!(r.code, KILLED);
                }
            }
            Op::KillBack(at) => {
                if holder(&self.dir, WS).unwrap() == Holder::Store {
                    let r = killed_at(&self.dir, "back", at);
                    assert_eq!(r.code, KILLED);
                }
            }
            Op::Look(n) => {
                for _ in 0..n {
                    self.look();
                }
            }
        }
    }

    fn send(&mut self, len: usize) {
        let (id, raw) = self.message(len);
        self.mb.hold(WS).unwrap().append(&raw).unwrap();
        self.sent.push(id.clone());
        self.mail.push(id);
    }

    /// A process that opened the mailbox before a seal writes through its
    /// descriptor, whoever is in charge.
    fn late_line(&mut self, len: usize) {
        let (id, raw) = self.message(len);
        late(&mut self.late_mail, &raw);
        self.sent.push(id.clone());
        self.late.push(id.clone());
        self.mail.push(id);
    }

    /// A late archive line is a message a prune archived. It is sent with an id
    /// of its own, so it must be announced like any other. A walk does not write
    /// one after a last line with no newline: that would join two records, and
    /// the walk's model is about the watch, not about that damage.
    fn late_archive_line(&mut self, len: usize) {
        let path = self.dir.join(format!("{WS}.archive.jsonl"));
        let bytes = read_or_empty(&path);
        if !bytes.is_empty() && !bytes.ends_with(b"\n") {
            return;
        }
        if self.late_archive.is_none() {
            match OpenOptions::new().append(true).create(true).open(&path) {
                Ok(f) => self.late_archive = Some(f),
                // Sealed since the writer last could write it: no writer holds it
                // to write through, so no late line.
                Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => return,
                Err(e) => panic!("{e}"),
            }
        }
        let (id, raw) = self.message(len);
        late(self.late_archive.as_mut().unwrap(), &raw);
        self.sent.push(id.clone());
        self.late.push(id.clone());
        self.archive.push(id);
    }

    /// Moves `count` lines, from line `at`, to the archive, as a prune does.
    fn prune(&mut self, at: usize, count: usize) {
        let text = String::from_utf8(self.mb.bytes(WS).unwrap()).unwrap();
        let all: Vec<&str> = text.lines().collect();
        if all.is_empty() {
            return;
        }
        let from = at % all.len();
        let to = (from + count).min(all.len());
        let gone: Vec<String> = all[from..to].iter().map(|l| l.to_string()).collect();
        let mut kept = String::new();
        for l in all[..from].iter().chain(&all[to..]) {
            kept.push_str(l);
            kept.push('\n');
        }
        let held = self.mb.hold(WS).unwrap();
        held.archive(format!("{}\n", gone.join("\n")).as_bytes())
            .unwrap();
        held.rewrite(kept.as_bytes()).unwrap();
        drop(held);
        for l in &gone {
            let id = id_of(l);
            let at = self.mail.iter().position(|m| *m == id).unwrap();
            self.mail.remove(at);
            self.archive.push(id);
        }
    }

    fn reconcile(&mut self) {
        let was = holder(&self.dir, WS).unwrap();
        let r = reconcile(&self.dir, WS).unwrap();
        if was == Holder::Store {
            assert!(r.is_ok(), "reconcile refused: {r:?}");
        }
    }

    fn switch(&mut self) {
        if holder(&self.dir, WS).unwrap() == Holder::Store {
            return;
        }
        let r = switch(&self.dir, WS).unwrap();
        assert!(r.is_ok(), "switch refused: {r:?}");
    }

    fn back(&mut self) {
        if holder(&self.dir, WS).unwrap() == Holder::Files {
            return;
        }
        let r = back(&self.dir, WS).unwrap();
        assert!(r.is_ok(), "back refused: {r:?}");
    }

    /// One look of the watch: each line it announces must be a message sent
    /// since the watch began, announced once, after the one before it.
    fn look(&mut self) {
        for raw in self.follow.new_lines() {
            let text = String::from_utf8(raw).unwrap();
            let id = id_of(&text);
            assert!(
                !self.seeded.contains(&id),
                "the watch announced {id}, from before it began"
            );
            assert!(
                !self.announced.contains(&id),
                "the watch announced {id} twice"
            );
            let at = self
                .sent
                .iter()
                .position(|s| *s == id)
                .unwrap_or_else(|| panic!("the watch announced {id} before it was sent"));
            if !self.late.contains(&id) {
                if let Some(prev) = &self.last_ordered {
                    let before = self.sent.iter().position(|s| s == prev).unwrap();
                    assert!(
                        at > before,
                        "the watch announced {id} after {prev}, which was sent after it"
                    );
                }
                self.last_ordered = Some(id.clone());
            }
            self.announced.push(id);
        }
    }

    /// The walk's end: a back if the store is in charge, then the files hold
    /// every line once, and the watch has announced every message once.
    fn finish(&mut self) {
        self.back();
        assert_eq!(holder(&self.dir, WS).unwrap(), Holder::Files);
        let mail = ids_of(&read_or_empty(&self.dir.join(format!("{WS}.jsonl"))));
        assert_eq!(
            count(&mail),
            count(&self.mail),
            "the mailbox: each line once"
        );
        let archive = ids_of(&read_or_empty(
            &self.dir.join(format!("{WS}.archive.jsonl")),
        ));
        assert_eq!(
            count(&archive),
            count(&self.archive),
            "the archive: each line once"
        );
        self.look();
        self.look();
        assert_eq!(
            count(&self.announced),
            count(&self.sent),
            "the watch announced each message once"
        );
    }
}

/// Runs a walk. Panics with the first failed check; the steps are printed
/// first, so a failure can be written out as a named walk.
fn exec(label: &str, start: Start, ops: &[Op]) {
    let mut w = Walk::new(label, start);
    let r = catch_unwind(AssertUnwindSafe(|| {
        for op in ops {
            w.op(op);
        }
        w.finish();
    }));
    if let Err(e) = r {
        eprintln!("walk {label}:\n{}", literal(start, ops));
        let _ = std::fs::remove_dir_all(&w.dir);
        resume_unwind(e);
    }
    std::fs::remove_dir_all(&w.dir).unwrap();
}

/// A random walk by seed, its failure returned as text with its steps.
fn run_seed(seed: u64) -> Result<(), String> {
    let (start, ops) = generate(seed);
    let label = format!("walk-{seed}");
    catch_unwind(AssertUnwindSafe(|| exec(&label, start, &ops))).map_err(|e| {
        let msg = e
            .downcast_ref::<String>()
            .cloned()
            .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
            .unwrap_or_default();
        format!("walk {seed} ({start:?}): {msg}\n{}", literal(start, &ops))
    })
}

fn asked<T: std::str::FromStr>(name: &str) -> Option<T> {
    std::env::var(name).ok().and_then(|v| v.parse::<T>().ok())
}

#[test]
fn every_line_is_kept_once_whatever_the_order_and_wherever_a_kill_lands() {
    if let Some(one) = asked::<u64>("WALK") {
        let (start, ops) = generate(one);
        return exec(&format!("walk-{one}"), start, &ops);
    }
    let started = Instant::now();
    let budget = Duration::from_secs(asked::<u64>("WALK_SECS").unwrap_or(20));
    let fixed = asked::<u64>("WALKS");
    let threads = std::thread::available_parallelism()
        .map_or(4, |n| n.get())
        .min(8);
    let next = AtomicU64::new(1);
    let done = AtomicU64::new(0);
    let failures: Mutex<Vec<String>> = Mutex::new(Vec::new());
    std::thread::scope(|s| {
        for _ in 0..threads {
            s.spawn(|| loop {
                let n = next.fetch_add(1, Ordering::Relaxed);
                let over = match fixed {
                    Some(w) => n > w,
                    None => started.elapsed() >= budget,
                };
                if over {
                    break;
                }
                match run_seed(n) {
                    Ok(()) => {
                        done.fetch_add(1, Ordering::Relaxed);
                    }
                    Err(why) => failures.lock().unwrap().push(why),
                }
            });
        }
    });
    let failures = failures.into_inner().unwrap();
    eprintln!(
        "walks: {} passed, {} failed, in {:.1}s on {threads} threads",
        done.load(Ordering::Relaxed),
        failures.len(),
        started.elapsed().as_secs_f64()
    );
    let seeds: Vec<u64> = failures
        .iter()
        .filter_map(|f| f.strip_prefix("walk ")?.split(' ').next()?.parse().ok())
        .collect();
    eprintln!("failing seeds: {seeds:?}");
    // The shortest failing walk of each fault class, to be written out as a
    // named walk: the class is the first line of the failure's message.
    let mut shortest: BTreeMap<String, &String> = BTreeMap::new();
    for f in &failures {
        let Some((_, rest)) = f.split_once("): ") else {
            continue;
        };
        let first = rest.lines().next().unwrap_or("");
        let class = if first.starts_with("no id in") {
            "no id in".to_string()
        } else {
            first.chars().take(60).collect()
        };
        let e = shortest.entry(class).or_insert(f);
        if f.matches("Op::").count() < e.matches("Op::").count() {
            *e = f;
        }
    }
    for (class, f) in &shortest {
        eprintln!("shortest failing walk, class {class:?}:\n{f}");
    }
    for f in failures.iter().take(5) {
        eprintln!("{f}");
    }
    assert!(failures.is_empty(), "{} walks failed", failures.len());
}

// The walks that found a fault, each written out as its steps. Red on the base
// (origin/main, before b277), each for the fault its name says; the last three
// found faults in the fix while it was made, and are kept so they stay found.

/// Walk 3 of the widened walk: a last archive line without its newline, pruned
/// lines and late archive writes. Red on the base: a half message is announced.
#[test]
fn walk_3_a_half_message_is_never_announced() {
    exec(
        "named-walk-3",
        Start::ArchiveNoNewline,
        &[
            Op::Reconcile,
            Op::Send(38),
            Op::Look(2),
            Op::Prune { at: 221, count: 2 },
            Op::LateArchive(81),
            Op::Send(66),
            Op::Look(1),
            Op::Send(84),
            Op::Look(1),
            Op::LateArchive(77),
            Op::Look(2),
            Op::Send(62),
            Op::Send(58),
            Op::Prune { at: 139, count: 1 },
            Op::Send(58),
            Op::Look(1),
        ],
    );
}

/// Walk 6: files only, no archive at the start. A message is pruned before the
/// watch looks at it, and must still be announced. Red on the base: it never is.
#[test]
fn walk_6_a_line_pruned_before_a_look_is_still_announced() {
    exec(
        "named-walk-6",
        Start::NoArchive,
        &[
            Op::Send(87),
            Op::Look(1),
            Op::KillSwitch("imported"),
            Op::Prune { at: 923, count: 1 },
            Op::Prune { at: 460, count: 1 },
            Op::Look(2),
            Op::Reconcile,
            Op::Send(29),
            Op::Look(1),
            Op::Prune { at: 287, count: 2 },
            Op::Look(2),
            Op::Send(13),
            Op::Prune { at: 693, count: 1 },
            Op::Prune { at: 612, count: 1 },
            Op::Prune { at: 899, count: 1 },
            Op::Look(1),
        ],
    );
}

/// Walk 10: an archive with no final newline, pruned in the store and in the
/// files. Red on the base: the next pruned record is joined onto the last line.
#[test]
fn walk_10_an_archive_without_a_newline_is_not_joined_onto() {
    exec(
        "named-walk-10",
        Start::ArchiveNoNewline,
        &[
            Op::Prune { at: 789, count: 1 },
            Op::Look(1),
            Op::Prune { at: 507, count: 2 },
            Op::Look(1),
            Op::LateLine(37),
            Op::Look(2),
            Op::KillSwitch("in-charge"),
            Op::Prune { at: 375, count: 2 },
            Op::Look(2),
            Op::LateLine(11),
            Op::Look(2),
            Op::Prune { at: 595, count: 1 },
            Op::Prune { at: 405, count: 1 },
            Op::Look(2),
            Op::KillSwitch("in-charge"),
            Op::Look(2),
            Op::Reconcile,
            Op::KillSwitch("imported"),
            Op::Send(4),
            Op::Look(1),
            Op::Prune { at: 693, count: 1 },
            Op::Look(2),
            Op::Prune { at: 98, count: 1 },
            Op::Send(16),
            Op::Look(1),
            Op::Prune { at: 367, count: 1 },
            Op::Send(51),
            Op::Look(1),
            Op::Look(1),
        ],
    );
}

/// Walk 9: the archive lists lines in the order they were pruned, which is not
/// their id order. A look must announce what it takes in id order. Red on the
/// first version of the fix, which returned the archive's own order.
#[test]
fn walk_9_pruned_lines_are_announced_in_id_order() {
    exec(
        "named-walk-9",
        Start::Seeded,
        &[
            Op::Prune { at: 84, count: 1 },
            Op::Prune { at: 675, count: 2 },
            Op::Switch,
            Op::Send(65),
            Op::Look(2),
            Op::Prune { at: 436, count: 1 },
            Op::Look(2),
            Op::LateLine(18),
            Op::Prune { at: 765, count: 2 },
            Op::Prune { at: 88, count: 1 },
            Op::Send(60),
            Op::Back,
            Op::Prune { at: 388, count: 1 },
            Op::Prune { at: 314, count: 1 },
            Op::Look(1),
            Op::Prune { at: 43, count: 1 },
            Op::Look(1),
            Op::Prune { at: 566, count: 1 },
            Op::Look(1),
            Op::Prune { at: 554, count: 1 },
            Op::Back,
            Op::Prune { at: 688, count: 1 },
            Op::Look(2),
            Op::Prune { at: 509, count: 1 },
            Op::Look(2),
            Op::Look(1),
        ],
    );
}

/// Walk 65: a late line reaches the store after a later message was announced.
/// It is announced when it arrives, once. Red on the first version of the walk
/// model, which held every message to the order sent.
#[test]
fn walk_65_a_late_line_is_announced_once_when_it_arrives() {
    exec(
        "named-walk-65",
        Start::ArchiveNoNewline,
        &[
            Op::Prune { at: 614, count: 1 },
            Op::Switch,
            Op::Look(2),
            Op::LateLine(44),
            Op::Look(1),
            Op::Prune { at: 209, count: 1 },
            Op::Look(1),
            Op::Prune { at: 835, count: 2 },
            Op::Prune { at: 749, count: 1 },
            Op::Look(2),
            Op::Prune { at: 448, count: 1 },
            Op::Send(50),
            Op::Look(2),
            Op::Prune { at: 135, count: 1 },
            Op::Look(1),
            Op::Back,
            Op::Look(2),
            Op::Prune { at: 197, count: 2 },
            Op::Look(1),
            Op::Prune { at: 90, count: 1 },
            Op::Look(1),
            Op::Prune { at: 874, count: 1 },
            Op::Look(1),
            Op::Look(1),
        ],
    );
}

/// Walk 73: a late archive line whose id is below the highest id already
/// announced. Announced once when it is written. Red on the first version of
/// the fix, whose high-water mark skipped it.
#[test]
fn walk_73_a_late_archive_line_below_the_mark_is_announced_once() {
    exec(
        "named-walk-73",
        Start::NoArchive,
        &[
            Op::Send(73),
            Op::Switch,
            Op::Reconcile,
            Op::Look(2),
            Op::Send(73),
            Op::Look(1),
            Op::LateArchive(41),
            Op::Look(2),
            Op::Send(78),
            Op::Send(26),
            Op::Look(2),
            Op::Send(66),
            Op::Look(2),
            Op::Look(1),
        ],
    );
}

// The shortest walk of each fault class the base shows at 300 walks. Each is
// written out as its steps. Red on the base; green on the fix.

/// A switch killed in charge, on an archive with no final newline: the child
/// refuses to switch because the store and the files disagree about the archive.
#[test]
fn walk_202_a_killed_switch_is_not_refused_by_an_unterminated_archive() {
    exec(
        "named-walk-202",
        Start::ArchiveNoNewline,
        &[
            Op::Send(4),
            Op::LateArchive(90),
            Op::Look(1),
            Op::Switch,
            Op::Prune { at: 800, count: 1 },
            Op::Look(2),
            Op::Switch,
            Op::Prune { at: 521, count: 1 },
            Op::Back,
            Op::Look(2),
            Op::Prune { at: 566, count: 1 },
            Op::Look(1),
            Op::LateLine(51),
            Op::Prune { at: 840, count: 1 },
            Op::LateArchive(10),
            Op::Prune { at: 772, count: 1 },
            Op::KillSwitch("in-charge"),
            Op::Look(2),
            Op::KillSwitch("imported"),
            Op::Look(1),
            Op::Send(64),
            Op::Look(1),
        ],
    );
}

/// A back, a late archive line and a prune of the archive: the archive ends up
/// with one line twice, or one line missing.
#[test]
fn walk_181_an_archive_line_is_kept_once_after_a_killed_back() {
    exec(
        "named-walk-181",
        Start::ArchiveNoNewline,
        &[
            Op::KillBack("written"),
            Op::Look(2),
            Op::Switch,
            Op::Send(82),
            Op::Prune { at: 16, count: 2 },
            Op::Look(2),
            Op::Switch,
            Op::Send(54),
            Op::KillSwitch("sealed"),
            Op::Send(5),
            Op::Look(1),
        ],
    );
}

/// A late line and two prunes, then sends: the watch announces only the last
/// message, and the three before it are never announced.
#[test]
fn walk_51_the_watch_announces_every_message_after_a_prune() {
    exec(
        "named-walk-51",
        Start::Seeded,
        &[
            Op::LateArchive(10),
            Op::Send(30),
            Op::Prune { at: 693, count: 2 },
            Op::Look(2),
            Op::Send(74),
            Op::LateLine(11),
            Op::Prune { at: 832, count: 1 },
            Op::Prune { at: 51, count: 2 },
            Op::Look(2),
            Op::Send(41),
            Op::Look(1),
        ],
    );
}

/// A kill during a bring-back, then a late line, a reconcile and a prune: the
/// watch reads a line with no id, the tail of a message, and calls it a message.
#[test]
fn walk_131_a_half_line_never_reaches_the_watch_after_a_kill() {
    exec(
        "named-walk-131",
        Start::Seeded,
        &[
            Op::LateLine(48),
            Op::Look(1),
            Op::Prune { at: 261, count: 1 },
            Op::Prune { at: 974, count: 1 },
            Op::Reconcile,
            Op::KillBack("flipped"),
            Op::Look(2),
            Op::Prune { at: 505, count: 1 },
            Op::Look(1),
            Op::Prune { at: 90, count: 1 },
            Op::Send(84),
            Op::Send(73),
            Op::Prune { at: 652, count: 1 },
            Op::Look(1),
        ],
    );
}

/// A switch refused because the archive and the store disagree by one byte
/// (the archive has no final newline): the files should stay in charge, and
/// the switch should not be refused at all.
#[test]
fn walk_298_a_switch_is_not_refused_by_an_archive_without_a_newline() {
    exec(
        "named-walk-298",
        Start::ArchiveNoNewline,
        &[
            Op::KillSwitch("in-charge"),
            Op::Look(2),
            Op::Send(58),
            Op::Prune { at: 317, count: 1 },
            Op::Prune { at: 221, count: 1 },
            Op::Look(2),
            Op::Switch,
            Op::Prune { at: 691, count: 1 },
            Op::Prune { at: 165, count: 1 },
            Op::Look(2),
            Op::Prune { at: 615, count: 2 },
            Op::Prune { at: 101, count: 1 },
            Op::KillBack("begun"),
            Op::Look(1),
            Op::Back,
            Op::Look(2),
            Op::KillSwitch("sealed"),
            Op::Send(50),
            Op::Look(2),
            Op::Prune { at: 526, count: 1 },
            Op::Look(1),
            Op::Prune { at: 221, count: 1 },
            Op::Look(2),
            Op::Switch,
            Op::Prune { at: 35, count: 1 },
            Op::Look(2),
            Op::KillBack("sized"),
            Op::Send(15),
            Op::Look(2),
            Op::Prune { at: 57, count: 1 },
            Op::Look(2),
            Op::Prune { at: 893, count: 1 },
            Op::Look(2),
            Op::Switch,
            Op::Prune { at: 76, count: 2 },
            Op::Look(2),
            Op::Look(1),
        ],
    );
}

/// No archive at all, a switch, a back and a reconcile: the watch announces
/// old mail (from before it began) again.
#[test]
fn walk_22_old_mail_is_not_announced_again_after_a_switch_and_back() {
    exec(
        "named-walk-22",
        Start::NoArchive,
        &[
            Op::Prune { at: 474, count: 1 },
            Op::Switch,
            Op::Look(1),
            Op::Send(23),
            Op::Prune { at: 945, count: 1 },
            Op::Send(54),
            Op::Look(2),
            Op::Prune { at: 139, count: 1 },
            Op::Back,
            Op::Prune { at: 516, count: 1 },
            Op::KillSwitch("sealed"),
            Op::Prune { at: 289, count: 1 },
            Op::KillBack("sized"),
            Op::Switch,
            Op::Look(2),
            Op::Reconcile,
            Op::Look(1),
            Op::Back,
            Op::Send(24),
            Op::Look(1),
        ],
    );
}
