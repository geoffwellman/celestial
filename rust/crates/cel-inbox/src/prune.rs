//! `cel inbox prune`: archive mail addressed to a worker that no longer
//! exists. Root and orchestrators are never pruned: they come back.

use crate::ident::{self, Ctx};
use crate::{die, err_line, ok_line, sys, warn_line, Arg, Args};
use cel_format::json::{self, Value};
use cel_format::{lock, mailbox};
use std::io::Write;
use std::process::Stdio;

pub fn prune(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("prune", args);
    let (mut ws, mut dry) = ("", false);
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag("--dry-run") => dry = true,
            Arg::Flag(x) => {
                return die(&format!("cel inbox prune: unknown argument '{x}'"));
            }
        }
    }
    let ws = ctx.ws(ws);
    let f = mailbox::mailbox_path(&ctx.dir, &ws);
    if !f.is_file() {
        sys::out(ok_line(&format!("no mailbox for {ws}")).as_bytes());
        return 0;
    }
    let Some(live) = ident::roster() else {
        sys::out(
            warn_line("agent discovery unavailable - refusing to prune on no evidence").as_bytes(),
        );
        return 0;
    };
    if live.is_empty() {
        sys::out(
            warn_line("agent discovery returned no agents - refusing to prune on no evidence")
                .as_bytes(),
        );
        return 0;
    }
    let live: Vec<&str> = live.lines().filter(|l| !l.is_empty()).collect();
    // A dry run writes nothing and takes nothing; a real prune holds the
    // lock from its read to its rewrite, so mail sent meanwhile lands after.
    if dry {
        return run(ctx, &ws, &live, None);
    }
    match mailbox::lock_mailbox(&ctx.dir, &ws) {
        Ok(l) => run(ctx, &ws, &live, Some(l)),
        Err(e) => {
            sys::err(format!("cel inbox prune: {}: {e}\n", f.display()).as_bytes());
            1
        }
    }
}

/// Kept: no recipient (or a line that does not parse), all, root,
/// an orchestrator, a product's lead, or a live agent.
fn kept(line: &str, live: &[&str]) -> bool {
    let t = match json::parse(line) {
        Ok(v @ Value::Obj(_)) => match v.get("to") {
            Some(t) if t.truthy() => t.interp(),
            _ => String::new(),
        },
        _ => String::new(),
    };
    t.is_empty()
        || matches!(t.as_str(), "all" | "root")
        || t.ends_with("-orch")
        || t.ends_with("-lead")
        || live.contains(&t.as_str())
}

fn run(ctx: &Ctx, ws: &str, live: &[&str], held: Option<mailbox::Locked>) -> i32 {
    let f = mailbox::mailbox_path(&ctx.dir, ws);
    let Ok(bytes) = std::fs::read(&f) else {
        sys::out(
            err_line(&format!(
                "{ws}: could not read the mailbox - nothing pruned"
            ))
            .as_bytes(),
        );
        return 1;
    };
    // Lines are passed through raw, never re-serialised.
    let (mut keep, mut archive) = (Vec::new(), Vec::new());
    let (mut n_a, mut tos) = (0usize, Vec::new());
    for raw in bytes.split(|&b| b == b'\n').filter(|l| !l.is_empty()) {
        let text = String::from_utf8_lossy(raw);
        if kept(&text, live) {
            keep.extend_from_slice(raw);
            keep.push(b'\n');
        } else {
            archive.extend_from_slice(raw);
            archive.push(b'\n');
            n_a += 1;
            tos.push(
                json::parse(&text)
                    .ok()
                    .and_then(|v| v.get("to").cloned())
                    .unwrap_or(Value::Null)
                    .interp(),
            );
        }
    }
    if n_a == 0 {
        sys::out(ok_line(&format!("{ws}: nothing to prune")).as_bytes());
        return 0;
    }
    if held.is_none() {
        sys::out(format!("would archive {n_a} message(s), by recipient:\n").as_bytes());
        // sort(1) and uniq(1) themselves, so the tally reads as it did
        let child = sys::command("sh")
            .args(["-c", "sort | uniq -c | sort -rn | head -20"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn();
        if let Ok(mut c) = child {
            if let Some(mut i) = c.stdin.take() {
                let _ = i.write_all(format!("{}\n", tos.join("\n")).as_bytes());
            }
            if let Ok(o) = c.wait_with_output() {
                sys::out(&o.stdout);
            }
        }
        return 0;
    }
    let arch = ctx.dir.join(format!("{ws}.archive.jsonl"));
    if lock::open_append(&arch)
        .and_then(|mut a| a.write_all(&archive))
        .is_err()
    {
        sys::out(
            err_line(&format!(
                "{ws}: could not read the mailbox - nothing pruned"
            ))
            .as_bytes(),
        );
        return 1;
    }
    // In place, not a rename: senders waiting on the lock hold this inode.
    // The kept lines are written over the start and only then is the file
    // cut to their length, so it never looks empty: a watcher sees it shrink
    // once (and announces nothing again), and a crash between the two steps
    // leaves every kept line on disk.
    let rewritten = mailbox::rewrite_in_place(&ctx.dir, ws, || {
        use std::os::unix::fs::FileExt;
        let m = std::fs::OpenOptions::new().write(true).open(&f)?;
        m.write_all_at(&keep, 0)?;
        m.set_len(keep.len() as u64)
    });
    if let Err(e) = rewritten {
        sys::err(format!("cel inbox prune: {}: {e}\n", f.display()).as_bytes());
        return 1;
    }
    drop(held);
    sys::out(
        ok_line(&format!(
            "{ws}: archived {n_a} message(s) addressed to agents that no longer exist -> {ws}.archive.jsonl"
        ))
        .as_bytes(),
    );
    0
}
