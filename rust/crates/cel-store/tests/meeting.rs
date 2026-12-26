//! An old writer and the new one meet at each seal. Three old writers (separate
//! processes, cel-format's own file writer) open the mailbox once, before the
//! first switch, and keep writing through their descriptors across every round:
//! their lines after a seal are late lines. The new writer (the store, through
//! the mixed opener) writes while the store is in charge. Rounds of switch and
//! back run while the old writers write. At the end every record an old writer
//! was told was kept is in the mailbox exactly once, every record the store took
//! is there exactly once, and no record is in both.

mod common;

use cel_store::mixed;
use common::*;
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, Receiver};
use std::time::{Duration, Instant};

const WRITERS: usize = 3;
const ROUNDS: usize = 4;
const PER_ROUND: usize = 40;

/// An old writer, when a parent asks for one: it opens the mailbox before any
/// seal and writes one line at a time under the lock, until the parent says stop.
#[test]
fn child_writer() {
    let Ok(dir) = std::env::var("MEET_DIR") else {
        return;
    };
    let k: usize = std::env::var("MEET_K").unwrap().parse().unwrap();
    let dir = std::path::PathBuf::from(dir);
    let mut fd = std::fs::OpenOptions::new()
        .append(true)
        .open(dir.join(format!("{WS}.jsonl")))
        .unwrap();
    let mut out = std::io::stdout();
    let mut i = 0usize;
    let end = Instant::now() + Duration::from_secs(120);
    while !dir.join("STOP").exists() && Instant::now() < end {
        let id = format!("{}", 3_000_000 + k * 100_000 + i);
        let text = line(&id, "status", "old", "root", "an old writer");
        cel_format::lock::lock(&fd).unwrap();
        let wrote = fd.write_all(format!("{text}\n").as_bytes());
        fd.unlock().unwrap();
        match wrote {
            Ok(()) => writeln!(out, "ACK {id}").unwrap(),
            Err(e) => writeln!(out, "FAIL {id} {e}").unwrap(),
        }
        out.flush().unwrap();
        i += 1;
        std::thread::sleep(Duration::from_micros(300));
    }
    std::process::exit(0);
}

enum Said {
    Kept(String),
    Failed(String),
}

fn spawn_writer(d: &Path, k: usize) -> (Child, Receiver<Said>) {
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "child_writer", "--nocapture", "--test-threads=1"])
        .env("MEET_DIR", d)
        .env("MEET_K", k.to_string())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let (tx, rx) = channel();
    let out = BufReader::new(child.stdout.take().unwrap());
    std::thread::spawn(move || {
        for l in out.lines().map_while(Result::ok) {
            if let Some(id) = l.find("ACK ").map(|i| l[i + 4..].to_string()) {
                let _ = tx.send(Said::Kept(id));
            } else if let Some(rest) = l.find("FAIL ").map(|i| l[i + 5..].to_string()) {
                let _ = tx.send(Said::Failed(rest));
            }
        }
    });
    (child, rx)
}

/// Collects what the writers said until `want` lines were kept, or fails.
fn until_kept(
    rx: &[Receiver<Said>],
    kept: &mut Vec<String>,
    failed: &mut Vec<String>,
    want: usize,
) {
    let end = Instant::now() + Duration::from_secs(30);
    while kept.len() < want {
        assert!(
            Instant::now() < end,
            "the writers kept {} of {want}",
            kept.len()
        );
        for r in rx {
            while let Ok(said) = r.try_recv() {
                match said {
                    Said::Kept(id) => kept.push(id),
                    Said::Failed(what) => failed.push(what),
                }
            }
        }
        std::thread::sleep(Duration::from_millis(2));
    }
}

fn ids_in(text: &str) -> Vec<String> {
    text.lines()
        .filter_map(|l| {
            let at = l.find("\"id\":\"")? + 6;
            let end = l[at..].find('"')?;
            Some(l[at..at + end].to_string())
        })
        .collect()
}

#[test]
fn an_old_writer_and_the_new_one_meet_at_each_seal_and_no_record_is_lost_or_doubled() {
    let d = folder("meeting");
    seed(&d, WS);
    let seeded = ids_in(&String::from_utf8(read_as_cel(&d.join("w.jsonl")).unwrap()).unwrap());
    let (mut children, rx): (Vec<Child>, Vec<Receiver<Said>>) =
        (0..WRITERS).map(|k| spawn_writer(&d, k)).unzip();
    let mut kept = Vec::new();
    let mut failed = Vec::new();
    let mut stored = Vec::new();
    let mb = mixed::open(&d);
    for round in 0..ROUNDS {
        until_kept(&rx, &mut kept, &mut failed, (round + 1) * PER_ROUND);
        switch_it(&d, WS);
        for j in 0..PER_ROUND {
            let id = format!("{}", 4_000_000 + round * 1000 + j);
            mb.hold(WS)
                .unwrap()
                .append(&line(&id, "status", "new", "root", "the new writer"))
                .unwrap();
            stored.push(id);
        }
        until_kept(
            &rx,
            &mut kept,
            &mut failed,
            (round + 1) * PER_ROUND + PER_ROUND / 2,
        );
        back_it(&d, WS);
    }
    std::fs::write(d.join("STOP"), "").unwrap();
    for c in &mut children {
        assert!(c.wait().unwrap().success());
    }
    for r in &rx {
        while let Ok(said) = r.try_recv() {
            match said {
                Said::Kept(id) => kept.push(id),
                Said::Failed(what) => failed.push(what),
            }
        }
    }
    let text = String::from_utf8(read_as_cel(&d.join("w.jsonl")).unwrap()).unwrap();
    let mut count: HashMap<String, usize> = HashMap::new();
    for id in ids_in(&text) {
        *count.entry(id).or_default() += 1;
    }
    assert!(
        failed.is_empty(),
        "an old writer's write failed: {failed:?}"
    );
    for id in &kept {
        assert_eq!(
            count.get(id).copied().unwrap_or(0),
            1,
            "an old writer's record {id} is kept once"
        );
    }
    for id in &stored {
        assert_eq!(
            count.get(id).copied().unwrap_or(0),
            1,
            "the new writer's record {id} is kept once"
        );
    }
    for (id, n) in &count {
        if seeded.contains(id) {
            continue;
        }
        assert_eq!(*n, 1, "{id} is in the mailbox {n} times");
        assert!(
            kept.contains(id) || stored.contains(id),
            "{id} is in the mailbox and nobody wrote it"
        );
    }
    assert!(
        kept.len() > ROUNDS * PER_ROUND,
        "the writers wrote through the seals: {}",
        kept.len()
    );
    std::fs::remove_dir_all(d).unwrap();
}
