//! `cel inbox migrate`: the one-time repair of mailboxes an earlier alias
//! sanitiser split in two. It refuses on any doubt: the canonical name must
//! be a proven identity, the legacy one must show no trace of its own, and
//! a pair with no evidence either way is migrated only when named with
//! --only. Applying is journalled (cel_format::journal).

use crate::ident::{self, alias_norm, Ctx};
use crate::{err_line, sys, Arg, Args};
use cel_format::journal::{self, coord, cursor_files, fail_point};
use cel_format::json::{self, Value};
use cel_format::{lock, mailbox};
use std::collections::BTreeSet;

const USAGE: &str = include_str!("migrate-usage.txt");

pub fn migrate(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("migrate", args);
    let (mut ws, mut apply, mut only) = ("", false, "");
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag("--apply") => apply = true,
            Arg::Flag("--only") => match a.value("--only") {
                Ok(v) => only = v,
                Err(rc) => return rc,
            },
            Arg::Flag("-h" | "--help") => {
                sys::out(USAGE.as_bytes());
                return 0;
            }
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    let Some(ws) = ctx.ws_here(ws) else {
        sys::err(
            err_line(
                "cel inbox migrate: standing here names no workspace - pass --workspace <name>",
            )
            .as_bytes(),
        );
        return 2;
    };
    let dir = &ctx.dir;
    let f = mailbox::mailbox_path(dir, &ws);
    let pend = journal::pending_path(dir, &ws);
    if !f.is_file() {
        sys::out(format!("no mailbox for {ws} - nothing to migrate\n").as_bytes());
        return 0;
    }
    // The roster is asked before the lock: it can be slow, and who is alive
    // does not depend on the instant. The lock is then taken first on
    // --apply, so the plan is made against the state that is changed.
    let roster = ident::roster();
    let roster_ok = roster.is_some();
    let roster: BTreeSet<String> = roster
        .unwrap_or_default()
        .lines()
        .filter(|l| !l.is_empty())
        .map(str::to_string)
        .collect();
    let mut held = None;
    if apply {
        match lock::open_append(&f).and_then(|h| lock::lock(&h).map(|_| h)) {
            Ok(h) => held = Some(h),
            Err(_) => {
                return crate::die(&format!("cel inbox migrate: cannot open {}", f.display()))
            }
        }
    }
    if pend.exists() {
        if apply {
            if let Err(e) = journal::finish_pending(dir, &ws) {
                sys::err(format!("cel inbox migrate: {e}\n").as_bytes());
                return 1;
            }
            sys::out(format!("{ws}: finished an interrupted migration\n").as_bytes());
        } else {
            sys::out(
                format!("{ws}: an interrupted migration is pending; any send, read or `migrate --apply` finishes it\n")
                    .as_bytes(),
            );
        }
    }

    let coords: Vec<(String, String)> = cursor_files(dir, &ws)
        .iter()
        .filter_map(|c| coord(&ws, c))
        .collect();
    let bytes = std::fs::read(&f).unwrap_or_default();
    let recs: Vec<Value> = String::from_utf8_lossy(&bytes)
        .split('\n')
        .filter_map(json::parse_object)
        .collect();
    let mut tos: BTreeSet<String> = recs
        .iter()
        .filter_map(|r| r.get_str("to").map(str::to_string))
        .collect();
    for (r, rd) in &coords {
        tos.insert(r.clone());
        if !rd.is_empty() {
            tos.insert(rd.clone());
        }
    }
    tos.remove("");
    let froms: BTreeSet<String> = recs
        .iter()
        .filter_map(|r| r.get_str("from").map(str::to_string))
        .collect();
    let mut wtal: BTreeSet<String> = BTreeSet::new();
    let home = std::env::var("HOME").unwrap_or_else(|_| "/nonexistent".into());
    if let Ok(groups) = std::fs::read_dir(format!("{home}/.herdr/worktrees")) {
        for g in groups.flatten().filter(|g| g.path().is_dir()) {
            if let Ok(wts) = std::fs::read_dir(g.path()) {
                for wt in wts.flatten().filter(|w| w.path().is_dir()) {
                    wtal.insert(alias_norm(&format!(
                        "{}-{}",
                        g.file_name().to_string_lossy(),
                        wt.file_name().to_string_lossy()
                    )));
                }
            }
        }
    }

    // Candidates: a name that is not canonical, or a 31-character name whose
    // one-dash extension is a known name.
    let mut pairs: Vec<(String, String)> = Vec::new();
    for n in &tos {
        let norm = alias_norm(n);
        if norm != *n {
            if !norm.is_empty() {
                pairs.push((n.clone(), norm));
            }
        } else if n.len() == 31 && !n.ends_with('-') {
            let t = format!("{n}-");
            if tos.contains(&t) || froms.contains(&t) || roster.contains(&t) {
                pairs.push((n.clone(), t));
            }
        }
    }
    if pairs.is_empty() {
        drop(held);
        sys::out(format!("{ws}: no split mailboxes - nothing to migrate\n").as_bytes());
        return 0;
    }

    let proof = |name: &str| -> Vec<&str> {
        let mut v = Vec::new();
        if roster.contains(name) {
            v.push("a live herdr agent");
        }
        if wtal.contains(name) {
            v.push("owns a worktree");
        }
        v
    };
    let traces = |name: &str| -> Vec<&str> {
        let mut v = Vec::new();
        if froms.contains(name) {
            v.push("has sent mail as itself");
        }
        if coords
            .iter()
            .any(|(r, rd)| rd == name || (r == name && rd.is_empty()))
        {
            v.push("holds a cursor as a reader");
        }
        v
    };
    let mut bad = 0;
    let mut ok: Vec<usize> = Vec::new();
    sys::out(format!("{ws}: {} legacy mailbox name(s)\n", pairs.len()).as_bytes());
    for (i, (s, t)) in pairs.iter().enumerate() {
        let nmsg = recs.iter().filter(|r| r.get_str("to") == Some(s)).count();
        let ncur = coords.iter().filter(|(r, _)| r == s).count();
        let mut tr = proof(s);
        tr.extend(traces(s));
        let ts = tr.join(",");
        let pt = proof(t).join(",");
        let why = if !roster_ok {
            "cannot verify who is alive (herdr roster unavailable)".to_string()
        } else if !ts.is_empty() && !pt.is_empty() {
            format!(
                "both '{s}' ({ts}) and '{t}' ({pt}) are real identities - two recipients, not one"
            )
        } else if !ts.is_empty() {
            format!("'{s}' is a real identity ({ts}) and '{t}' is not proven to be one")
        } else if pt.is_empty() {
            format!("'{t}' is not proven to exist (no live agent, no worktree)")
        } else {
            String::new()
        };
        let line = if !why.is_empty() {
            bad = 1;
            format!("  {s} -> {t}: {nmsg} message(s), {ncur} cursor(s) [unsafe: {why}; left untouched]\n")
        } else if only == s {
            ok.push(i);
            format!("  {s} -> {t}: {nmsg} message(s), {ncur} cursor(s) [attested with --only; {t} is {pt}]\n")
        } else {
            bad = 1;
            format!(
                "  {s} -> {t}: {nmsg} message(s), {ncur} cursor(s) [unverified: {t} is {pt}, and {s} shows no trace of its own - but absence of a trace is not proof it is the same worker; name it with --only {s} to attest; left untouched]\n"
            )
        };
        sys::out(line.as_bytes());
    }
    if ok.is_empty() || !apply {
        drop(held);
        if !apply {
            sys::out(b"dry run - nothing changed\n");
            return 0;
        }
        return bad;
    }

    // ---- apply, all under the lock
    let map = Value::obj(
        ok.iter()
            .map(|&i| (pairs[i].0.clone(), Value::str(&pairs[i].1))),
    );
    let bak = dir
        .join("migrate-backup")
        .join(format!("{ws}.{}", cel_format::time::epoch_secs()));
    let step = || -> std::io::Result<()> {
        std::fs::create_dir_all(&bak)?;
        std::fs::copy(&f, bak.join(format!("{ws}.jsonl")))?;
        for c in cursor_files(dir, &ws) {
            if let Some(n) = c.file_name() {
                std::fs::copy(&c, bak.join(n))?;
            }
        }
        journal::write_pending(dir, &ws, &map, &bak)?;
        fail_point("pending");
        journal::finish_pending(dir, &ws)
    };
    if let Err(e) = step() {
        sys::err(format!("cel inbox migrate: {e}\n").as_bytes());
        return 1;
    }
    drop(held);
    sys::out(
        format!(
            "migrated {} pair(s); original mailbox and cursors saved in {}\n",
            ok.len(),
            bak.display()
        )
        .as_bytes(),
    );
    bad
}
