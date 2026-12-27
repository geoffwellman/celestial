//! `cel inbox prune`: moves mail nobody needs any more into the workspace's
//! archive. The rule is [`plan`], written against `Mailboxes` and `Held` alone,
//! so the files and the store take the same records.
//!
//! KEPT, whatever the state:
//! - a line that does not parse, and a record with no recipient;
//! - a recipient that stays whatever its age: `all`, `root`, `owner`,
//!   `steward`, an orchestrator (`*-orch`), a product's lead (`*-lead`), a
//!   live agent;
//! - a record whose time cannot be read;
//! - for [`KEPT_DAYS`] days from its own time: a record its recipient has not
//!   read (no cursor means unread), and an ask nobody resolved;
//! - a record linked to a kept one (see [`REFERENCES`]), either way: one that
//!   refers to a kept record, because a resolution that goes while its item
//!   stays opens the item again; and one that a kept record refers to, so an
//!   old ask a young update answers stays with it. Followed until nothing changes.
//!
//! TAKEN is everything else: appended verbatim to `<ws>.archive.jsonl`, and
//! the kept lines written back over the mailbox in place.
//!
//! A prune with no `--apply` on a terminal asks without the lock, so mail sent
//! while the question stands is delivered at once. On a yes the lock is taken,
//! the agents are listed again and the mailbox is planned again, and only the
//! records that were said and are still taken go ([`settle`]).

use crate::ident::{self, Ctx};
use crate::open::{is_open_ask, resolved_ids};
use crate::{die, err_line, ok_line, sys, warn_line, Arg, Args};
use cel_format::cursor::Cursor;
use cel_format::json::{self, Value};
use cel_format::mailboxes::{Held, Mailboxes};
use cel_format::time::{epoch_secs, parse_iso};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::io::{BufRead, IsTerminal};

/// Days a record its recipient has not read, or an ask nobody resolved, stays
/// after its own time.
pub const KEPT_DAYS: i64 = 30;
const KEPT_SECS: i64 = KEPT_DAYS * 86_400;

/// The fields that name another record by its id, each one a reader follows:
/// `ref` (the item an update, resolution, defer, return or confirm answers),
/// `answer_id` (the answer a Focus Flow resolution records) and `reasked_from`
/// (the question a re-ask replaces). `supersedes` and `superseded_by` are written,
/// but no reader follows them: the resolution that closes a superseded question
/// names it by `ref`.
const REFERENCES: &[&str] = &["ref", "answer_id", "reasked_from"];

pub fn prune(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("prune", args);
    let (mut ws, mut dry, mut apply) = ("", false, false);
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag("--dry-run") => dry = true,
            Arg::Flag("--apply") => apply = true,
            Arg::Flag(x) => {
                return die(&format!("cel inbox prune: unknown argument '{x}'"));
            }
        }
    }
    if dry && apply {
        return die(
            "cel inbox prune: --dry-run and --apply cannot both be given - nothing was moved",
        );
    }
    let ws = ctx.ws(ws);
    if !ctx.mail.exists(&ws) {
        sys::out(ok_line(&format!("no mailbox for {ws}")).as_bytes());
        return 0;
    }
    let Some(live) = roster_for_prune() else {
        return 0;
    };
    let now = epoch_secs();
    if dry || (!apply && !std::io::stdin().is_terminal()) {
        return look(ctx, &ws, &names(&live), now, dry);
    }
    if apply {
        // One reading, under one hold: what is said is what is moved.
        return match ctx.mail.hold(&ws) {
            Ok(held) => move_held(ctx, &ws, &names(&live), &*held, now, None),
            Err(e) => {
                sys::err(
                    format!("cel inbox prune: {}: {e}\n", ctx.mail.path(&ws).display()).as_bytes(),
                );
                1
            }
        };
    }
    // The question is asked with no lock held: mail sent while it stands is
    // delivered at once, and the answer is judged again under the lock.
    let Ok(bytes) = ctx.mail.bytes(&ws) else {
        sys::out(
            err_line(&format!(
                "{ws}: could not read the mailbox - nothing pruned"
            ))
            .as_bytes(),
        );
        return 1;
    };
    let said = plan(&*ctx.mail, &ws, &bytes, &names(&live), now);
    if said.taken == 0 {
        sys::out(ok_line(&format!("{ws}: nothing to prune")).as_bytes());
        return 0;
    }
    sys::out(summary(&ws, &said).as_bytes());
    if !asked(&ws, said.taken, &mut std::io::stdin().lock()) {
        sys::out(b"nothing moved\n");
        return 0;
    }
    let Some(live) = roster_for_prune() else {
        return 0;
    };
    match ctx.mail.hold(&ws) {
        Ok(held) => move_held(ctx, &ws, &names(&live), &*held, now, Some(&said)),
        Err(e) => {
            sys::err(
                format!("cel inbox prune: {}: {e}\n", ctx.mail.path(&ws).display()).as_bytes(),
            );
            1
        }
    }
}

/// The agents alive, for a prune. None when discovery cannot answer or answers
/// nobody: then nothing is pruned, and that is said.
fn roster_for_prune() -> Option<Vec<String>> {
    let Some(live) = ident::roster() else {
        sys::out(
            warn_line("agent discovery unavailable - refusing to prune on no evidence").as_bytes(),
        );
        return None;
    };
    if live.is_empty() {
        sys::out(
            warn_line("agent discovery returned no agents - refusing to prune on no evidence")
                .as_bytes(),
        );
        return None;
    }
    Some(
        live.lines()
            .filter(|l| !l.is_empty())
            .map(str::to_string)
            .collect(),
    )
}

fn names(live: &[String]) -> Vec<&str> {
    live.iter().map(String::as_str).collect()
}

/// What a prune would take, said from a reading that moves nothing: a dry run,
/// or a run with no terminal to ask on and no --apply.
fn look(ctx: &Ctx, ws: &str, live: &[&str], now: i64, dry: bool) -> i32 {
    let Ok(bytes) = ctx.mail.bytes(ws) else {
        sys::out(
            err_line(&format!(
                "{ws}: could not read the mailbox - nothing pruned"
            ))
            .as_bytes(),
        );
        return 1;
    };
    let p = plan(&*ctx.mail, ws, &bytes, live, now);
    if p.taken == 0 {
        sys::out(ok_line(&format!("{ws}: nothing to prune")).as_bytes());
        return 0;
    }
    sys::out(summary(ws, &p).as_bytes());
    let end = if dry {
        "dry run - nothing moved\n"
    } else {
        "nothing moved: there is no terminal to ask on - run it again with --apply to move these\n"
    };
    sys::out(end.as_bytes());
    0
}

/// The move, under the held lock. With `said` (a yes on a terminal) only the
/// records that were said are moved, and only those this reading still takes:
/// what changed while the question stood stays. Without it (--apply) the reading
/// made here is the one said, and it is moved.
fn move_held(
    ctx: &Ctx,
    ws: &str,
    live: &[&str],
    held: &dyn Held,
    now: i64,
    said: Option<&Plan>,
) -> i32 {
    let Ok(bytes) = ctx.mail.bytes(ws) else {
        sys::out(
            err_line(&format!(
                "{ws}: could not read the mailbox - nothing pruned"
            ))
            .as_bytes(),
        );
        return 1;
    };
    let p = plan(&*ctx.mail, ws, &bytes, live, now);
    let s = settle(&p, said);
    match said {
        None if s.taken == 0 => {
            sys::out(ok_line(&format!("{ws}: nothing to prune")).as_bytes());
            return 0;
        }
        None => sys::out(summary(ws, &p).as_bytes()),
        Some(said) if s.taken == 0 => {
            sys::out(
                format!(
                    "{ws}: nothing moved - none of the {} said is still to be taken: the mail changed while the question stood\n",
                    said.taken
                )
                .as_bytes(),
            );
            return 0;
        }
        Some(said) if s.taken < said.taken => sys::out(
            format!(
                "{ws}: {} of the {} said are still to be taken; {} stayed, because the mail changed while the question stood\n",
                s.taken,
                said.taken,
                said.taken - s.taken
            )
            .as_bytes(),
        ),
        Some(_) => {}
    }
    // The archive first, then the rewrite, so a crash between the two leaves every
    // line on disk. In place: see Held::rewrite.
    if let Err(e) = held.archive(&s.take) {
        sys::out(
            err_line(&format!(
                "{ws}: could not write the archive - nothing pruned: {e}"
            ))
            .as_bytes(),
        );
        return 1;
    }
    if let Err(e) = held.rewrite(&s.keep) {
        sys::err(format!("cel inbox prune: {}: {e}\n", ctx.mail.path(ws).display()).as_bytes());
        return 1;
    }
    sys::out(
        ok_line(&format!(
            "{ws}: archived {} message(s) -> {ws}.archive.jsonl",
            s.taken
        ))
        .as_bytes(),
    );
    0
}

/// The question a prune puts on a terminal before it moves anything. Only a yes
/// goes on.
fn asked(ws: &str, n: usize, input: &mut dyn BufRead) -> bool {
    sys::out(format!("Move these {n} record(s) to {ws}.archive.jsonl? [y/N] ").as_bytes());
    answered(input)
}

/// Whether the line read from `input` is a yes. A closed input is no answer.
fn answered(input: &mut dyn BufRead) -> bool {
    let mut answer = String::new();
    input.read_line(&mut answer).is_ok()
        && matches!(answer.trim(), "y" | "Y" | "yes" | "Yes" | "YES")
}

/// What a prune says before it moves anything.
fn summary(ws: &str, p: &Plan) -> String {
    let mut kinds: Vec<(&String, &usize)> = p.by_kind.iter().collect();
    kinds.sort_by(|a, b| b.1.cmp(a.1).then(a.0.cmp(b.0)));
    let by_kind = kinds
        .iter()
        .map(|(k, n)| format!("{n} {k}"))
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "{ws}: would archive {} record(s), to {} name(s), by kind: {by_kind}\n\
         \u{20} {} of them are unread by their recipient, or asks nobody resolved; all are older than {KEPT_DAYS} days\n\
         \u{20} keeps {} younger than {KEPT_DAYS} days that are unread or unresolved, {} linked to a kept record (ref, answer_id, reasked_from, either way), {} whose time cannot be read, and {} whatever their age (owner, steward, all, root, orchestrators, leads, live agents, lines that do not parse)\n",
        p.taken, p.names, p.unread_or_open, p.kept_young, p.kept_by_ref, p.kept_no_time, p.kept_always
    )
}

/// What one reading of a mailbox takes, and what it keeps and why.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Plan {
    /// Every line in order, raw, and whether this reading takes it.
    pub lines: Vec<(Vec<u8>, bool)>,
    /// How many records are taken.
    pub taken: usize,
    /// The taken records by kind (`(none)` for a record without one).
    pub by_kind: BTreeMap<String, usize>,
    /// How many names (recipients) the taken records are addressed to.
    pub names: usize,
    /// Taken records their recipient has not read, or that are asks nobody resolved.
    pub unread_or_open: usize,
    /// Kept whatever their age: no recipient, a line that does not parse, or a recipient that stays.
    pub kept_always: usize,
    /// Kept because their time cannot be read.
    pub kept_no_time: usize,
    /// Kept because they are younger than [`KEPT_DAYS`] and unread, or open asks.
    pub kept_young: usize,
    /// Kept because they are linked to a kept record, either way.
    pub kept_by_ref: usize,
}

/// What a move takes, from a reading: the lines that stay, and the lines taken,
/// raw, each with its newline.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Settled {
    pub keep: Vec<u8>,
    pub take: Vec<u8>,
    pub taken: usize,
}

/// The move of a reading `p`. Without `said` it takes what `p` takes. With the
/// reading a yes was given for, it takes only the lines that were said (taken
/// there) and are taken by `p` too, once each; a line taken by `p` that was not
/// said stays, and so does a said line that `p` now keeps.
pub fn settle(p: &Plan, said: Option<&Plan>) -> Settled {
    let mut left: HashMap<Vec<u8>, usize> = HashMap::new();
    if let Some(s) = said {
        for (raw, _) in s.lines.iter().filter(|(_, taken)| *taken) {
            *left.entry(raw.clone()).or_default() += 1;
        }
    }
    let mut out = Settled::default();
    for (raw, takes) in &p.lines {
        let go = *takes && (said.is_none() || consume(&mut left, raw));
        let into = if go { &mut out.take } else { &mut out.keep };
        into.extend_from_slice(raw);
        into.push(b'\n');
        out.taken += usize::from(go);
    }
    out
}

/// Takes one of the said copies of `raw`, if there is one left.
fn consume(left: &mut HashMap<Vec<u8>, usize>, raw: &[u8]) -> bool {
    match left.get_mut(raw) {
        Some(n) if *n > 0 => {
            *n -= 1;
            true
        }
        _ => false,
    }
}

/// Why a record stays, or that it is taken.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Why {
    Taken,
    Always,
    NoTime,
    Young,
    ByRef,
}

/// The plan for one reading of `ws`'s mailbox: `bytes` as `Mailboxes::bytes` gave
/// it, at `now` (epoch seconds), with `live` the names of the agents alive. Cursors
/// are read through `mb`; nothing is written.
pub fn plan(mb: &dyn Mailboxes, ws: &str, bytes: &[u8], live: &[&str], now: i64) -> Plan {
    let raws: Vec<&[u8]> = bytes
        .split(|&b| b == b'\n')
        .filter(|l| !l.is_empty())
        .collect();
    let recs: Vec<Option<Value>> = raws
        .iter()
        .map(|raw| json::parse_object(&String::from_utf8_lossy(raw)))
        .collect();
    let all: Vec<&Value> = recs.iter().flatten().collect();
    let resolved = resolved_ids(&all);
    let mut readers = Readers {
        mb,
        ws,
        cursors: HashMap::new(),
    };
    let mut why = vec![Why::Taken; raws.len()];
    let mut unread_or_open = vec![false; raws.len()];
    for (i, rec) in recs.iter().enumerate() {
        let Some(v) = rec else {
            why[i] = Why::Always;
            continue;
        };
        let to = recipient(v);
        if stays_whatever_its_age(&to, live) {
            why[i] = Why::Always;
            continue;
        }
        let Some(t) = v.get_str("ts").and_then(parse_iso) else {
            why[i] = Why::NoTime;
            continue;
        };
        let needs = is_open_ask(v, &resolved) || readers.unread(&to, v.get("id"));
        unread_or_open[i] = needs;
        if needs && now - t < KEPT_SECS {
            why[i] = Why::Young;
        }
    }
    // The chain runs both ways until nothing changes. A record that refers to a
    // kept one is kept (a resolution never outlives its item), and so is a
    // record that a kept one refers to (an old ask that a young update answers
    // stays with it). Only Taken records are taken in by the chain.
    let mut by_id: HashMap<String, Vec<usize>> = HashMap::new();
    let mut named_by: HashMap<String, Vec<usize>> = HashMap::new();
    let mut refers: Vec<Vec<String>> = vec![Vec::new(); recs.len()];
    for (i, rec) in recs.iter().enumerate() {
        let Some(v) = rec else { continue };
        if let Some(own) = v.get("id").and_then(key_of) {
            by_id.entry(own).or_default().push(i);
        }
        for f in REFERENCES {
            if let Some(k) = v.get(f).and_then(key_of) {
                named_by.entry(k.clone()).or_default().push(i);
                refers[i].push(k);
            }
        }
    }
    let mut work: Vec<usize> = (0..recs.len()).filter(|&i| why[i] != Why::Taken).collect();
    while let Some(i) = work.pop() {
        let own = recs[i].as_ref().and_then(|v| v.get("id")).and_then(key_of);
        let mut next: Vec<usize> = own
            .and_then(|k| named_by.get(&k))
            .cloned()
            .unwrap_or_default();
        for k in &refers[i] {
            if let Some(js) = by_id.get(k) {
                next.extend(js);
            }
        }
        for j in next {
            if why[j] == Why::Taken {
                why[j] = Why::ByRef;
                work.push(j);
            }
        }
    }
    let mut p = Plan::default();
    let mut names: BTreeSet<String> = BTreeSet::new();
    for (i, raw) in raws.iter().enumerate() {
        let takes = why[i] == Why::Taken;
        p.lines.push((raw.to_vec(), takes));
        if !takes {
            match why[i] {
                Why::Always => p.kept_always += 1,
                Why::NoTime => p.kept_no_time += 1,
                Why::Young => p.kept_young += 1,
                Why::ByRef => p.kept_by_ref += 1,
                Why::Taken => {}
            }
            continue;
        }
        p.taken += 1;
        p.unread_or_open += usize::from(unread_or_open[i]);
        if let Some(v) = &recs[i] {
            let kind = v.get_str("kind").unwrap_or("(none)");
            *p.by_kind.entry(kind.to_string()).or_default() += 1;
            names.insert(recipient(v));
        }
    }
    p.names = names.len();
    p
}

/// The recipients whose mail stays whatever its age: none, and the ones that come back.
fn stays_whatever_its_age(to: &str, live: &[&str]) -> bool {
    to.is_empty()
        || matches!(to, "all" | "root" | "owner" | "steward")
        || to.ends_with("-orch")
        || to.ends_with("-lead")
        || live.contains(&to)
}

/// A record's `to`: its text, or "" when it has none.
fn recipient(v: &Value) -> String {
    match v.get("to") {
        Some(t) if t.truthy() => t.interp(),
        _ => String::new(),
    }
}

/// How an id or a reference is matched: its value as written, and nothing for
/// an absent or null one.
fn key_of(v: &Value) -> Option<String> {
    (*v != Value::Null).then(|| v.compact())
}

/// The cursors of one mailbox, each recipient's own read once.
struct Readers<'a> {
    mb: &'a dyn Mailboxes,
    ws: &'a str,
    cursors: HashMap<String, Option<Cursor>>,
}

impl Readers<'_> {
    /// Whether `to` has not read the record `id`. No cursor, or one that cannot
    /// be read, is no reading: unread.
    fn unread(&mut self, to: &str, id: Option<&Value>) -> bool {
        let (mb, ws) = (self.mb, self.ws);
        self.cursors
            .entry(to.to_string())
            .or_insert_with(|| mb.cursor(ws, to, None).ok().flatten())
            .as_ref()
            .is_none_or(|c| c.unread(id.unwrap_or(&Value::Null)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cel_format::mailboxes::Files;
    use cel_store::Store;

    /// A moment well after every record the tests write, and the ages of the records:
    /// `days_ago(d)` is `d` days before it, as the mailbox writes times.
    const NOW: i64 = 1_800_000_000;

    fn days_ago(d: i64) -> String {
        cel_format::time::iso_utc(NOW - d * 86_400)
    }

    /// A 19-digit id, so that the ids of the tests never contain one another.
    fn id(n: u64) -> String {
        format!("{:019}", 1_780_000_000_000_000_000 + n)
    }

    /// The `ref` field that names record `n`, as a record's extra field.
    fn refs(n: u64) -> String {
        format!(",\"ref\":\"{}\"", id(n))
    }

    fn rec(n: u64, to: &str, kind: &str, ts: &str, more: &str) -> String {
        format!(
            r#"{{"id":"{}","ts":"{ts}","to":"{to}","from":"w","kind":"{kind}","message":"m"{more}}}"#,
            id(n)
        )
    }

    /// Runs `body` on the files and on the store, each in its own folder. Both run even when one
    /// fails; the test then fails naming the backends that did.
    fn both(tag: &str, body: fn(&dyn Mailboxes, &str)) {
        let mut failed = Vec::new();
        for kind in ["files", "store"] {
            println!("backend: {kind}");
            let d =
                std::env::temp_dir().join(format!("cel-prune-{tag}-{kind}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&d);
            std::fs::create_dir_all(&d).unwrap();
            let mb: Box<dyn Mailboxes> = match kind {
                "files" => Files::open(&d),
                _ => Box::new(Store::at(&d)),
            };
            let ok =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| body(&*mb, "w"))).is_ok();
            let _ = std::fs::remove_dir_all(&d);
            if !ok {
                failed.push(kind);
            }
        }
        assert!(failed.is_empty(), "{tag} failed on: {failed:?}");
    }

    fn put(mb: &dyn Mailboxes, ws: &str, lines: &[String]) {
        mb.hold(ws).unwrap().append(&lines.join("\n")).unwrap();
    }

    /// Marks everything up to id `n` read by recipient `to`.
    fn read_to(mb: &dyn Mailboxes, ws: &str, to: &str, n: u64) {
        mb.hold(ws).unwrap().put_cursor(to, None, &id(n)).unwrap();
    }

    fn run(mb: &dyn Mailboxes, ws: &str, live: &[&str]) -> Plan {
        let bytes = mb.bytes(ws).unwrap();
        plan(mb, ws, &bytes, live, NOW)
    }

    /// The move a plan makes with no question asked (--apply).
    fn moved(p: &Plan) -> Settled {
        settle(p, None)
    }

    /// Whether record `n` is among the bytes, by its own `"id"` field: another record's `ref`
    /// that names `n` is not record `n`.
    fn holds(bytes: &[u8], n: u64) -> bool {
        String::from_utf8_lossy(bytes).contains(&format!("\"id\":\"{}\"", id(n)))
    }

    fn stays(p: &Plan, n: u64) -> bool {
        holds(&moved(p).keep, n)
    }

    fn goes(p: &Plan, n: u64) -> bool {
        holds(&moved(p).take, n)
    }

    #[test]
    fn unread_stays_29_days_and_goes_at_31() {
        both("unread", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(1, "gone-a", "status", &days_ago(29), ""),
                    rec(2, "gone-a", "status", &days_ago(31), ""),
                ],
            );
            let p = run(mb, ws, &[]);
            assert!(stays(&p, 1), "unread 29 days old stays");
            assert!(goes(&p, 2), "unread 31 days old goes");
        });
    }

    #[test]
    fn an_unresolved_ask_stays_29_days_and_goes_at_31() {
        both("ask", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(3, "gone-b", "decision", &days_ago(29), ""),
                    rec(4, "gone-b", "decision", &days_ago(31), ""),
                    rec(5, "gone-b", "blocked", &days_ago(29), ""),
                ],
            );
            let p = run(mb, ws, &[]);
            assert!(
                stays(&p, 3) && stays(&p, 5),
                "an unresolved ask 29 days old stays"
            );
            assert!(goes(&p, 4), "an unresolved ask 31 days old goes");
        });
    }

    #[test]
    fn an_unresolved_ask_the_recipient_has_read_stays_29_days_and_goes_at_31() {
        // read by its recipient, so only the open-ask clause can keep it
        both("ask-read", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(90, "gone-s", "decision", &days_ago(29), ""),
                    rec(91, "gone-s", "decision", &days_ago(31), ""),
                ],
            );
            read_to(mb, ws, "gone-s", 100);
            let p = run(mb, ws, &[]);
            assert!(stays(&p, 90), "a read but unresolved ask 29 days old stays");
            assert!(goes(&p, 91), "a read but unresolved ask 31 days old goes");
        });
    }

    #[test]
    fn read_and_resolved_records_go_as_they_did() {
        both("read", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(6, "gone-c", "status", &days_ago(2), ""),
                    rec(7, "gone-c", "decision", &days_ago(2), ""),
                    rec(8, "gone-c", "resolution", &days_ago(2), &refs(7)),
                ],
            );
            read_to(mb, ws, "gone-c", 100);
            let p = run(mb, ws, &[]);
            assert!(goes(&p, 6), "a read record goes, young or not");
            assert!(goes(&p, 7), "a read decision that is resolved goes");
            assert!(goes(&p, 8), "its resolution goes with it");
        });
    }

    #[test]
    fn a_resolution_whose_item_stays_stays() {
        both("ref", |mb, ws| {
            // the item: unread by gone-d (no cursor), so it stays while young; its
            // resolution goes to gone-e, which has read everything
            put(
                mb,
                ws,
                &[
                    rec(9, "gone-d", "decision", &days_ago(2), ""),
                    rec(10, "gone-e", "resolution", &days_ago(2), &refs(9)),
                ],
            );
            read_to(mb, ws, "gone-e", 100);
            let p = run(mb, ws, &[]);
            assert!(stays(&p, 9), "the item stays: unread and young");
            assert!(
                stays(&p, 10),
                "its resolution stays, though read: it refers to a kept record"
            );
        });
    }

    #[test]
    fn an_answer_id_keeps_the_record_it_names() {
        both("answer", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(70, "gone-m", "decision", &days_ago(2), ""),
                    rec(
                        71,
                        "gone-n",
                        "status",
                        &days_ago(40),
                        &format!(",\"answer_id\":\"{}\"", id(70)),
                    ),
                ],
            );
            read_to(mb, ws, "gone-n", 100);
            let p = run(mb, ws, &[]);
            assert!(stays(&p, 70), "the kept item stays");
            assert!(
                stays(&p, 71),
                "a read, old record whose answer_id names it stays"
            );
        });
    }

    #[test]
    fn a_reasked_from_keeps_the_question_it_replaces() {
        both("reasked", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(72, "gone-p", "decision", &days_ago(2), ""),
                    rec(
                        73,
                        "gone-q",
                        "decision",
                        &days_ago(40),
                        &format!(",\"reasked_from\":\"{}\"", id(72)),
                    ),
                ],
            );
            read_to(mb, ws, "gone-q", 100);
            let p = run(mb, ws, &[]);
            assert!(stays(&p, 72), "the kept question stays");
            assert!(stays(&p, 73), "an old re-ask that replaces it stays");
        });
    }

    #[test]
    fn a_record_whose_time_cannot_be_read_stays() {
        both("time", |mb, ws| {
            put(mb, ws, &[
                rec(11, "gone-f", "status", "not a time", ""),
                r#"{"id":"1780000000000000012","to":"gone-f","kind":"status","message":"no ts"}"#.to_string(),
            ]);
            read_to(mb, ws, "gone-f", 100);
            let p = run(mb, ws, &[]);
            assert!(stays(&p, 11), "an unparseable time stays, though read");
            assert!(
                String::from_utf8_lossy(&moved(&p).keep).contains("no ts"),
                "a record without a time stays"
            );
            assert_eq!(p.kept_no_time, 2);
        });
    }

    #[test]
    fn the_chain_is_followed_until_nothing_changes() {
        both("chain", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(13, "gone-g", "decision", &days_ago(2), ""),
                    rec(14, "gone-h", "update", &days_ago(45), &refs(13)),
                    rec(15, "gone-i", "confirm", &days_ago(50), &refs(14)),
                    rec(16, "gone-h", "status", &days_ago(45), ""),
                ],
            );
            read_to(mb, ws, "gone-h", 100);
            read_to(mb, ws, "gone-i", 100);
            let p = run(mb, ws, &[]);
            assert!(stays(&p, 13), "the item stays: unread and young");
            assert!(
                stays(&p, 14),
                "an update that answers it stays, though read and old"
            );
            assert!(
                stays(&p, 15),
                "a confirm of that update stays: the chain is followed"
            );
            assert!(
                goes(&p, 16),
                "a read record that refers to nothing kept goes"
            );
        });
    }

    #[test]
    fn a_kept_record_keeps_what_it_refers_to() {
        both("direction", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(17, "gone-j", "decision", &days_ago(40), ""),
                    rec(
                        18,
                        "owner",
                        "decision",
                        &days_ago(40),
                        &format!(",\"reasked_from\":\"{}\"", id(17)),
                    ),
                ],
            );
            read_to(mb, ws, "gone-j", 100);
            let p = run(mb, ws, &[]);
            assert!(stays(&p, 18), "the owner's record stays whatever its age");
            assert!(
                stays(&p, 17),
                "what a kept record refers to is kept with it"
            );
        });
    }

    /// An old ask (31) that its recipient resolved, the resolution (32), and an update (33) that
    /// names the ask. The update is young and unread, young and read, or old and unread.
    fn resolved_ask_and_update(mb: &dyn Mailboxes, ws: &str, update: &str) -> Plan {
        let (ts, read) = match update {
            "young-unread" => (days_ago(1), false),
            "young-read" => (days_ago(1), true),
            _ => (days_ago(40), false),
        };
        put(
            mb,
            ws,
            &[
                rec(31, "gone-a", "decision", &days_ago(40), ""),
                rec(32, "gone-a", "resolution", &days_ago(40), &refs(31)),
                rec(33, "gone-b", "update", &ts, &refs(31)),
            ],
        );
        read_to(mb, ws, "gone-a", 100);
        if read {
            read_to(mb, ws, "gone-b", 100);
        }
        run(mb, ws, &[])
    }

    #[test]
    fn an_old_resolved_ask_stays_while_a_young_unread_update_names_it() {
        both("thread-young", |mb, ws| {
            let p = resolved_ask_and_update(mb, ws, "young-unread");
            assert!(stays(&p, 33), "the young unread update stays");
            assert!(stays(&p, 31), "the ask it names is kept with it");
            assert!(stays(&p, 32), "its resolution stays with the ask");
        });
    }

    #[test]
    fn with_the_update_read_or_old_the_old_ask_and_its_resolution_go() {
        both("thread-read", |mb, ws| {
            let p = resolved_ask_and_update(mb, ws, "young-read");
            assert!(goes(&p, 33), "the read update goes");
            assert!(goes(&p, 31), "the ask goes with nothing keeping it");
            assert!(goes(&p, 32), "its resolution goes with the ask");
        });
        both("thread-old", |mb, ws| {
            let p = resolved_ask_and_update(mb, ws, "old-unread");
            assert!(goes(&p, 33), "the old unread update goes");
            assert!(goes(&p, 31), "the ask goes with nothing keeping it");
            assert!(goes(&p, 32), "its resolution goes with the ask");
        });
    }

    #[test]
    fn a_chain_of_three_is_kept_both_ways_and_goes_when_its_top_goes() {
        // 61 (a young unread update) refers to 62, which refers to 63.
        both("chain-stay", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(61, "gone-c", "update", &days_ago(1), &refs(62)),
                    rec(62, "gone-d", "status", &days_ago(40), &refs(63)),
                    rec(63, "gone-e", "status", &days_ago(40), ""),
                ],
            );
            read_to(mb, ws, "gone-d", 100);
            read_to(mb, ws, "gone-e", 100);
            let p = run(mb, ws, &[]);
            assert!(stays(&p, 61), "the top of the chain stays");
            assert!(stays(&p, 62), "what the top refers to stays with it");
            assert!(stays(&p, 63), "and what that refers to stays too");
        });
        both("chain-go", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(61, "gone-c", "update", &days_ago(1), &refs(62)),
                    rec(62, "gone-d", "status", &days_ago(40), &refs(63)),
                    rec(63, "gone-e", "status", &days_ago(40), ""),
                ],
            );
            read_to(mb, ws, "gone-c", 100);
            read_to(mb, ws, "gone-d", 100);
            read_to(mb, ws, "gone-e", 100);
            let p = run(mb, ws, &[]);
            assert!(goes(&p, 61), "the read top goes");
            assert!(goes(&p, 62), "and nothing keeps what it refers to");
            assert!(
                goes(&p, 63),
                "and nothing keeps the end of the chain either"
            );
        });
    }

    #[test]
    fn owner_steward_roots_orchestrators_leads_and_live_agents_stay_whatever_their_age() {
        both("always", |mb, ws| {
            let kept_names = [
                "owner", "steward", "root", "all", "x-orch", "x-lead", "live-one",
            ];
            let mut lines: Vec<String> = kept_names
                .iter()
                .enumerate()
                .map(|(k, to)| rec(20 + k as u64, to, "status", &days_ago(500), ""))
                .collect();
            lines.push(r#"{"id":"1780000000000000030","ts":"2020-01-01T00:00:00+00:00","kind":"status","message":"no to"}"#.to_string());
            lines.push(rec(40, "gone-k", "status", &days_ago(500), ""));
            put(mb, ws, &lines);
            for to in kept_names {
                read_to(mb, ws, to, 100);
            }
            read_to(mb, ws, "gone-k", 100);
            let p = run(mb, ws, &["live-one"]);
            for n in 20..27 {
                assert!(stays(&p, n), "record {n} stays whatever its age");
            }
            assert!(String::from_utf8_lossy(&moved(&p).keep).contains("no to"));
            assert!(goes(&p, 40), "a read record to a gone worker goes");
            assert_eq!(p.kept_always, 8);
        });
    }

    #[test]
    fn a_line_that_does_not_parse_stays_as_it_is() {
        both("unparsed", |mb, ws| {
            put(mb, ws, &[rec(60, "gone-l", "status", &days_ago(500), "")]);
            let bytes = b"not json\n{\"id\":\"x\"\n";
            let p = plan(mb, ws, bytes, &[], NOW);
            assert_eq!(
                moved(&p).keep,
                bytes.to_vec(),
                "unparsed lines are kept, raw"
            );
            assert_eq!(p.kept_always, 2);
        });
    }

    #[test]
    fn the_counts_say_what_is_taken_and_kept() {
        both("counts", |mb, ws| {
            put(
                mb,
                ws,
                &[
                    rec(50, "owner", "decision", &days_ago(1), ""),
                    rec(51, "gone-a", "status", &days_ago(3), ""),
                    rec(52, "gone-a", "status", &days_ago(40), ""),
                    rec(53, "gone-b", "decision", &days_ago(40), ""),
                    rec(54, "gone-c", "status", &days_ago(40), ""),
                    rec(55, "gone-d", "status", "garbage", ""),
                    rec(56, "gone-c", "resolution", &days_ago(40), &refs(0)),
                ],
            );
            read_to(mb, ws, "gone-c", 100);
            let p = run(mb, ws, &[]);
            assert_eq!(p.taken, 4);
            assert_eq!(p.by_kind.get("status"), Some(&2));
            assert_eq!(p.by_kind.get("decision"), Some(&1));
            assert_eq!(p.by_kind.get("resolution"), Some(&1));
            assert_eq!(p.names, 3, "gone-a, gone-b and gone-c");
            assert_eq!(
                p.unread_or_open, 2,
                "gone-a's record (unread) and gone-b's ask"
            );
            assert_eq!(p.kept_young, 1);
            assert_eq!(p.kept_no_time, 1);
            assert_eq!(p.kept_always, 1);
            assert_eq!(p.kept_by_ref, 0);
        });
    }

    #[test]
    fn a_yes_moves_only_what_was_said_and_is_still_taken() {
        both("said", |mb, ws| {
            put(mb, ws, &[rec(80, "gone-a", "status", &days_ago(40), "")]);
            read_to(mb, ws, "gone-a", 100);
            read_to(mb, ws, "gone-b", 100);
            let said = run(mb, ws, &[]);
            assert!(goes(&said, 80));
            // a read record for gone-b arrives while the question stands: taken now, never said
            let mut bytes = mb.bytes(ws).unwrap();
            bytes.extend_from_slice(
                format!("{}\n", rec(81, "gone-b", "status", &days_ago(40), "")).as_bytes(),
            );
            let p = plan(mb, ws, &bytes, &[], NOW);
            let s = settle(&p, Some(&said));
            assert_eq!(s.taken, 1, "only the said record goes");
            assert!(String::from_utf8_lossy(&s.take).contains(&id(80)));
            assert!(
                String::from_utf8_lossy(&s.keep).contains(&id(81)),
                "what was not said stays"
            );
        });
    }

    #[test]
    fn a_said_record_that_became_kept_stays() {
        both("kept-later", |mb, ws| {
            // it refers to record 85, which is not there yet
            put(
                mb,
                ws,
                &[rec(82, "gone-a", "status", &days_ago(40), &refs(85))],
            );
            read_to(mb, ws, "gone-a", 100);
            let said = run(mb, ws, &[]);
            assert!(goes(&said, 82));
            // the record it refers to arrives while the question stands: young and unread, so kept now
            let mut bytes = mb.bytes(ws).unwrap();
            bytes.extend_from_slice(
                format!("{}\n", rec(85, "gone-z", "decision", &days_ago(2), "")).as_bytes(),
            );
            let p = plan(mb, ws, &bytes, &[], NOW);
            let s = settle(&p, Some(&said));
            assert_eq!(s.taken, 0);
            assert!(
                String::from_utf8_lossy(&s.keep).contains(&id(82)),
                "judged again: it refers to a kept record now"
            );
        });
    }

    #[test]
    fn a_said_record_whose_recipient_came_alive_stays() {
        both("alive-later", |mb, ws| {
            put(mb, ws, &[rec(84, "gone-a", "status", &days_ago(40), "")]);
            read_to(mb, ws, "gone-a", 100);
            let said = run(mb, ws, &[]);
            let bytes = mb.bytes(ws).unwrap();
            let p = plan(mb, ws, &bytes, &["gone-a"], NOW);
            let s = settle(&p, Some(&said));
            assert_eq!(
                s.taken, 0,
                "its recipient is alive now: nothing said is taken"
            );
            assert!(String::from_utf8_lossy(&s.keep).contains(&id(84)));
        });
    }

    #[test]
    fn only_a_yes_moves_mail_on_a_terminal() {
        for (answer, moved) in [
            ("y\n", true),
            ("yes\n", true),
            ("Y\n", true),
            ("\n", false),
            ("no\n", false),
            ("", false),
        ] {
            assert_eq!(answered(&mut answer.as_bytes()), moved, "answer {answer:?}");
        }
    }
}
