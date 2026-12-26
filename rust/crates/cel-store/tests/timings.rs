//! Measurements for the report, not assertions: what asking who holds a
//! workspace costs, and what a switch, a read, a bring-back and a reconcile
//! cost, on a workspace of 20,000 records. Ignored by default; run with
//! `cargo test -p cel-store --test timings -- --ignored --nocapture`.

mod common;

use cel_format::mailboxes::Files;
use cel_store::copy::{copy_all, restore};
use cel_store::holder::holder;
use cel_store::mixed;
use cel_store::switch::{back, reconcile, switch};
use common::*;
use std::time::{Duration, Instant};

const RECORDS: usize = 20_000;

fn timed<T>(what: &str, f: impl FnOnce() -> T) -> T {
    let t = Instant::now();
    let v = f();
    println!("TIMING {what}: {:.2} ms", t.elapsed().as_secs_f64() * 1e3);
    v
}

fn average(what: &str, n: u32, mut f: impl FnMut()) {
    let t = Instant::now();
    for _ in 0..n {
        f();
    }
    let each: Duration = t.elapsed() / n;
    println!(
        "TIMING {what}: {:.3} ms each over {n}",
        each.as_secs_f64() * 1e3
    );
}

#[test]
#[ignore = "a measurement: run with --ignored --nocapture"]
fn timings_on_twenty_thousand_records() {
    let d = folder("timings");
    let mut text = String::with_capacity(RECORDS * 120);
    for i in 0..RECORDS {
        text.push_str(&format!(
            r#"{{"id":"{}","ts":"t","to":"r{}","from":"x","kind":"status","message":"record {i}"}}"#,
            1_000_000 + i,
            i % 4
        ));
        text.push('\n');
    }
    put(&d.join("w.jsonl"), &text, 0o644);
    for r in 0..4 {
        put(
            &d.join(format!("w.r{r}.cursor")),
            &format!("{}", 1_000_000 + RECORDS / 2),
            0o644,
        );
    }
    let files = Files::open(&d);
    timed("files: look (a read of the whole mailbox)", || {
        files.look(WS).unwrap()
    });
    timed("switch (import, verify, seal, set in charge)", || {
        switch(&d, WS).unwrap().unwrap()
    });
    let mb = mixed::open(&d);
    average("holder: who holds the workspace (one ask)", 200, || {
        holder(&d, WS).unwrap();
    });
    timed("store: look (a read through the store)", || {
        mb.look(WS).unwrap()
    });
    average("store: look, per read", 5, || {
        mb.look(WS).unwrap();
    });
    timed("store: send one line (hold, append, release)", || {
        mb.hold(WS)
            .unwrap()
            .append(&line("2000001", "status", "a", "r0", "one more"))
            .unwrap()
    });
    // Every cel command opens the store and closes it: alone, it is the first to open
    // and the last to close, and with a watch it is neither.
    let mut n = 3_000_000;
    let mut send = || {
        n += 1;
        let l = line(&n.to_string(), "status", "a", "r0", "one more");
        mixed::open(&d).hold(WS).unwrap().append(&l).unwrap();
    };
    average("store: a send, alone", 400, &mut send);
    average("store: a cursor read, alone, after them", 100, || {
        mixed::open(&d).cursors(WS).unwrap();
    });
    let watch = mb.keep_open(WS);
    average("store: a send, while a watch is on", 400, &mut send);
    average("store: a cursor read, while a watch is on", 100, || {
        mixed::open(&d).cursors(WS).unwrap();
    });
    drop(watch);
    timed("reconcile (nothing late)", || {
        let r = reconcile(&d, WS).unwrap().unwrap();
        assert!(r.contains("no late lines"), "{r}");
    });
    // The switch took the first copy; the sends above changed the store since.
    timed("copy (a changed store)", || {
        assert!(copy_all(&d, &[]).unwrap().failed.is_empty());
    });
    timed("copy (nothing changed: the copy is checked)", || {
        assert!(copy_all(&d, &[]).unwrap().failed.is_empty());
    });
    let sizes = [
        WS.to_string() + ".jsonl",
        WS.to_string() + ".db",
        format!("copies/{WS}.db"),
    ]
    .map(|f| std::fs::metadata(d.join(f)).unwrap().len() / 1000);
    println!(
        "SIZES sealed files {} kB, store {} kB, copy {} kB",
        sizes[0], sizes[1], sizes[2]
    );
    for s in ["", "-wal", "-shm"] {
        let _ = std::fs::remove_file(d.join(format!("{WS}.db{s}")));
    }
    timed("restore", || {
        restore(&d, WS).unwrap().unwrap();
    });
    timed("back (write the files from the store)", || {
        back(&d, WS).unwrap().unwrap()
    });
    timed("files: look after the bring-back", || {
        files.look(WS).unwrap()
    });
    std::fs::remove_dir_all(d).unwrap();
}
