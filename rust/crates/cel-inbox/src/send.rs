//! `cel inbox send`.

use crate::ident::{alias_norm, env, Ctx};
use crate::mail;
use crate::{die, die_err, ok_line, sys, warn_line, Arg, Args};
use cel_format::json::Value;
use cel_format::mailbox::{self, Scan};
use cel_format::time::{id_now, iso_now};
use std::path::{Path, PathBuf};

/// The ids of every OPEN item carrying condition key `fp` (from `from` to
/// `to` when given), oldest first. Resolved items do not count: a condition
/// that came back is news again.
pub fn open_fp_ids(scan: &Scan, fp: &str, from: &str, to: &str) -> Vec<String> {
    if fp.is_empty() {
        return Vec::new();
    }
    let done: Vec<&Value> = scan
        .entries
        .iter()
        .filter(|e| e.value.get_str("kind") == Some("resolution"))
        .filter_map(|e| e.value.get("ref"))
        .collect();
    scan.entries
        .iter()
        .map(|e| &e.value)
        .filter(|m| {
            m.get("fp").map_or(Value::str(""), |v| {
                if v.truthy() {
                    v.clone()
                } else {
                    Value::str("")
                }
            }) == Value::str(fp)
        })
        .filter(|m| !matches!(m.get_str("kind"), Some("update" | "resolution")))
        .filter(|m| from.is_empty() || m.get_str("from") == Some(from))
        .filter(|m| to.is_empty() || m.get_str("to") == Some(to))
        .filter(|m| !done.iter().any(|d| Some(*d) == m.get("id")))
        .filter_map(|m| m.get("id").filter(|v| v.truthy()).map(Value::interp))
        .collect()
}

/// THE RECIPIENT IS NORMALISED THE SAME WAY IT NORMALISES ITSELF.
pub fn recipient(t: &str) -> String {
    match t {
        "all" => "all".to_string(),
        // Core's pane is named core but its mailbox is root.
        "core" => "root".to_string(),
        t => alias_norm(t),
    }
}

/// The kinds a sender may give.
pub fn kind_ok(kind: &str) -> bool {
    matches!(
        kind,
        "status" | "escalation" | "decision" | "blocked" | "owner"
    )
}

/// One message to append.
pub struct Message<'a> {
    pub to: &'a str,
    pub from: &'a str,
    pub kind: &'a str,
    pub message: &'a str,
    pub fp: &'a str,
    pub cwd: &'a str,
    pub pane: &'a str,
    /// Set by the host's sandbox relay: `<sandbox>/<the outbox record's id>`,
    /// carried on the record so a relay that restarts after appending finds
    /// it there and never appends the same message twice.
    pub via: Option<&'a str>,
}

/// What became of a message.
pub enum Sent {
    /// A new item, with its id.
    New(String),
    /// An update rolled into the open item with this id.
    RolledUp(String),
    /// Its `via` was already there: nothing was written (the record's id).
    Already(String),
}

/// Appends one message to `<dir>/<ws>.jsonl` under the mailbox lock (and,
/// for mail that can roll into a `cel decide` question, decide's lock
/// first): an update of the open item carrying the same condition key, or a
/// new item. Err is the line for stderr. Reports about the mailbox (corrupt,
/// unreadable) are said on stderr, as `cel inbox send` says them.
pub fn append(dir: &Path, ws: &str, m: &Message) -> Result<Sent, String> {
    append_as(dir, ws, m, true)
}

/// [`append`] saying nothing about the mailbox: `cel inbox send ...
/// >/dev/null 2>&1`, as the steward sent.
pub fn append_quiet(dir: &Path, ws: &str, m: &Message) -> Result<Sent, String> {
    append_as(dir, ws, m, false)
}

fn append_as(dir: &Path, ws: &str, m: &Message, report: bool) -> Result<Sent, String> {
    // ONE OPEN ITEM PER CONDITION: the lookup and the append hold one lock.
    // Mail to the owner (and any decision) can roll into a `cel decide`
    // question, which decide checks under <ws>.decide.lock: take it first.
    let _decide = (m.to == "owner" || m.kind == "decision").then(|| mail::decide_lock(dir, ws));
    let mail = cel_format::mailboxes::open(dir);
    let path = mail.path(ws);
    let mb = mail
        .hold(ws)
        .map_err(|e| format!("cel inbox send: {}: {e}\n", path.display()))?;
    let id = id_now();
    // An unknown roll-up target (a corrupt mailbox, said on stderr) opens a
    // new item rather than dropping the message.
    let mut r = String::new();
    if !m.fp.is_empty() || m.via.is_some() {
        match mb.load() {
            Ok(s) => {
                if let Some(via) = m.via {
                    let seen = s
                        .entries
                        .iter()
                        .find(|e| e.value.get_str("via") == Some(via));
                    if let Some(e) = seen {
                        let id = e.value.get("id").map(Value::interp).unwrap_or_default();
                        return Ok(Sent::Already(id));
                    }
                }
                if !m.fp.is_empty() {
                    if let Some(c) = &s.corrupt {
                        if report {
                            mail::corrupt_report(&path, c);
                        }
                    } else if let Some(last) = open_fp_ids(&s, m.fp, m.from, m.to).pop() {
                        r = last;
                    }
                }
            }
            Err(e) if report => {
                sys::err(format!("cel inbox send: {}: {e}\n", path.display()).as_bytes())
            }
            Err(_) => {}
        }
    }
    let ts = iso_now();
    let (mut line, sent) = if !r.is_empty() {
        let l = mailbox::update(&id, &ts, m.to, m.from, &r, m.message);
        (l, Sent::RolledUp(r))
    } else {
        let l = mailbox::new_item(
            &id, &ts, m.to, m.from, m.kind, m.message, m.cwd, m.pane, m.fp,
        );
        (l, Sent::New(id))
    };
    if let Some(via) = m.via {
        line.set("via", Value::str(via));
    }
    mb.append(&line.compact())
        .map_err(|e| format!("cel inbox send: {}: {e}\n", path.display()))?;
    Ok(sent)
}

/// THE WORKSPACE A SEND WAITS IN. The name the command gave (`--workspace`, or "") wins; with none, standing
/// in a workspace (CEL_INBOX_WS, a sandbox's own, the cwd's) names it. Otherwise only ROOT has a place: the
/// first registered workspace, the one the steward and the owner's spend mail already use (registry order),
/// which core reads in every workspace. Any other recipient is refused, and nothing is queued. Err is the
/// line for stderr.
pub(crate) fn send_workspace(ctx: &Ctx, to: &str, named: &str) -> Result<String, String> {
    if let Some(w) = ctx.named_ws(named) {
        return Ok(w);
    }
    if to != "root" {
        return Err(format!(
            "cel inbox send: not inside a workspace (cd into one, or pass --workspace <name>) - mail to '{to}' is not queued"
        ));
    }
    match root_workspace() {
        Some(first) => Ok(first),
        None => Err("cel inbox send: not inside a workspace, and no workspace is registered (cd into one, or pass --workspace <name>; cel ws list shows the names) - mail to 'root' is not queued".into()),
    }
}

/// The workspaces a registry file lists, in its order, each with its folder. Empty when the file is missing,
/// cannot be read, or lists none.
pub fn registered_in(registry: &Path) -> Vec<(String, PathBuf)> {
    registered_from(&std::fs::read_to_string(registry).unwrap_or_default())
}

/// The same from the file's text: a map of maps with one key a line, as cel writes it and as a person edits
/// it. Blank lines and comments say nothing, and the first entry's indent is the entries', whatever it is.
/// A map written in braces on one line is not read.
fn registered_from(text: &str) -> Vec<(String, PathBuf)> {
    let mut found: Vec<(String, PathBuf)> = Vec::new();
    let mut inside = false;
    let (mut entries, mut fields) = (None, None);
    for l in text.lines() {
        let body = l.trim();
        if body.is_empty() || body.starts_with('#') {
            continue;
        }
        let Some((key, value)) = key_value(body) else {
            continue;
        };
        let indent = l.len() - l.trim_start().len();
        if indent == 0 {
            inside = key == "workspaces";
        } else if !inside {
            continue;
        } else if indent <= *entries.get_or_insert(indent) {
            found.push((key.into(), PathBuf::new()));
            fields = None;
        } else if indent == *fields.get_or_insert(indent) && key == "path" {
            if let Some(w) = found.last_mut() {
                w.1 = value.into();
            }
        }
    }
    found
}

/// The key and the value of one `key: value` line, without their quotes and without a comment after them.
/// None when the line is not one.
fn key_value(body: &str) -> Option<(&str, &str)> {
    let quoted = |s: &'_ str| s.chars().next().filter(|c| matches!(c, '"' | '\''));
    let (key, rest) = match quoted(body) {
        Some(q) => {
            let (key, rest) = body[1..].split_once(q)?;
            (key, rest.trim_start().strip_prefix(':')?)
        }
        None => match body.split_once(": ") {
            Some(split) => split,
            None => (body.strip_suffix(':')?, ""),
        },
    };
    let rest = rest.trim();
    let value = match quoted(rest) {
        Some(q) => rest[1..].split_once(q)?.0,
        None if rest.starts_with('#') => "",
        None => rest.split_once(" #").map_or(rest, |(v, _)| v.trim_end()),
    };
    let key = key.trim_end();
    (!key.is_empty()).then_some((key, value))
}

/// THE ONE RULE FOR ROOT'S MAIL: the first workspace this process's registry lists (CEL_REGISTRY, else the
/// box's own file), in its order, as the steward's `registry_names | head -n1`. Core reads root in every
/// workspace, so this is where root's mail waits. None when the file is missing, cannot be read, or lists none.
pub fn root_workspace() -> Option<String> {
    registered_in(&crate::ident::registry_file())
        .into_iter()
        .next()
        .map(|(name, _)| name)
}

/// The line said after a send queued under `ws`, when no workspace is registered under that name: None when
/// it is registered, when the registry cannot be read (nothing is known, so nothing is claimed), and inside a
/// sandbox (its registry is its own workspace alone, so the name is always registered there).
pub(crate) fn unregistered_note(ctx: &Ctx, ws: &str) -> Option<String> {
    let reg = ctx.registry_known()?;
    if reg.iter().any(|r| r == ws) {
        return None;
    }
    Some(match nearest_registered(ws, reg) {
        Some(y) => format!(
            "no workspace named '{ws}' is registered here, did you mean '{y}'? The mail waits under '{ws}' until one is (cel ws list shows the names)"
        ),
        None => format!(
            "no workspace named '{ws}' is registered here: the mail waits under that name until one is (cel ws list shows the names)"
        ),
    })
}

/// The one registered name a typed name plainly means, or None. A name that differs from a registered one only
/// in case; or a clear prefix of it (at least 4 characters, at most 4 shorter); or an edit distance of 1, or of 2
/// for names of 8 characters or more. A name under 4 characters is never guessed at (only its case-folded
/// match). Two or more candidates are no suggestion: a guess between them is not one.
pub(crate) fn nearest_registered<'a>(typed: &str, names: &'a [String]) -> Option<&'a str> {
    let t: Vec<char> = typed.to_lowercase().chars().collect();
    let mut hits = names.iter().filter(|n| plausible(&t, &n.to_lowercase()));
    let first = hits.next()?;
    hits.next().is_none().then_some(first.as_str())
}

fn plausible(t: &[char], n: &str) -> bool {
    let n: Vec<char> = n.chars().collect();
    if t == n.as_slice() {
        return true;
    }
    let (short, long) = if t.len() <= n.len() {
        (t, n.as_slice())
    } else {
        (n.as_slice(), t)
    };
    if short.len() < 4 {
        return false;
    }
    if long.starts_with(short) && long.len() - short.len() <= 4 {
        return true;
    }
    let d = edit_distance(t, &n);
    d == 1 || (d == 2 && long.len() >= 8)
}

/// Levenshtein distance, one row at a time.
fn edit_distance(a: &[char], b: &[char]) -> usize {
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    for (i, ca) in a.iter().enumerate() {
        let mut cur = vec![i + 1; b.len() + 1];
        for (j, cb) in b.iter().enumerate() {
            cur[j + 1] = (prev[j] + usize::from(ca != cb))
                .min(prev[j + 1] + 1)
                .min(cur[j] + 1);
        }
        prev = cur;
    }
    prev[b.len()]
}

pub(crate) fn send(ctx: &Ctx, args: &[String]) -> i32 {
    if args.len() < 2 {
        return die(
            "usage: cel inbox send <to> <message> [--from x] [--kind status|escalation] [--fp key]",
        );
    }
    let to = recipient(&args[0]);
    let message = args[1].as_str();
    // A text taken from a file still being written comes as an empty string.
    // Sent, it wakes its reader for nothing, and neither side knows.
    if message.trim().is_empty() {
        return die("cel inbox send: the message is empty - nothing was sent");
    }
    let mut a = Args::new("send", &args[2..]);
    let (mut from, mut ws, mut kind, mut fp) = ("", "", "status", "");
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag(f @ ("--from" | "--workspace" | "--kind" | "--fp")) => {
                let v = match a.value(f) {
                    Ok(v) => v,
                    Err(rc) => return rc,
                };
                match f {
                    "--from" => from = v,
                    "--workspace" => ws = v,
                    "--kind" => kind = v,
                    _ => fp = v,
                }
            }
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if !kind_ok(kind) {
        return die(&format!(
            "cel inbox send: --kind must be status, escalation, decision, blocked or owner (got '{kind}')"
        ));
    }
    // Inside a sandbox the outbox is the one workspace's: the relay carries
    // nothing else up.
    if let Some(own) = ctx.sandbox_ws() {
        if !ws.is_empty() && ws != own {
            return die(&format!(
                "cel inbox send: inside a sandbox mail goes through its own workspace ({own}), not '{ws}'"
            ));
        }
    }
    let ws = match send_workspace(ctx, &to, ws) {
        Ok(w) => w,
        Err(e) => return die_err(&e),
    };
    if to == "root" && kind == "status" {
        sys::err(
            warn_line(
                "status to root is not read by anyone; the PRs and cel fleet already carry it",
            )
            .as_bytes(),
        );
    }
    let from = match ctx.signer("send", from) {
        Ok(f) => f,
        Err(e) => return die(&e),
    };
    let pane = env("HERDR_PANE_ID").unwrap_or_default();
    let m = Message {
        to: &to,
        from: &from,
        kind,
        message,
        fp,
        cwd: &ctx.pwd,
        pane: &pane,
        via: None,
    };
    // WHERE IT WENT is said: a send into a mailbox nobody reads must not look
    // like a send. Inside a sandbox that is the outbox the relay carries up.
    let label = match ctx.sandbox_ws() {
        Some(_) => "outbox",
        None => "mailbox",
    };
    let place = format!(
        "{label} {}",
        cel_format::mailboxes::open(&ctx.out).path(&ws).display()
    );
    let (said, printed) = match append(&ctx.out, &ws, &m) {
        Ok(Sent::RolledUp(r)) => (format!("rolled up into {r} for {to} in {ws}, {place}"), r),
        Ok(Sent::New(id) | Sent::Already(id)) => (format!("queued for {to} in {ws}, {place}"), id),
        Err(e) => {
            sys::err(e.as_bytes());
            return 1;
        }
    };
    sys::err(ok_line(&said).as_bytes());
    if let Some(note) = unregistered_note(ctx, &ws) {
        sys::err(warn_line(&note).as_bytes());
    }
    sys::out(format!("{printed}\n").as_bytes());
    0
}

/// `cel inbox append --workspace w`: records a caller formed itself (`cel
/// decide`'s questions, answers, confirmations), one JSON object per line on
/// stdin, appended exactly as given in ONE write under the mailbox lock - a
/// pending migration is finished first, as for every writer. Lines that
/// must land together (a question and the resolution of the one it
/// supersedes) are one call. A line that is not a JSON object, or no line,
/// is refused and nothing is written.
pub(crate) fn append_records(ctx: &Ctx, args: &[String]) -> i32 {
    use std::io::Read;
    let mut a = Args::new("append", args);
    let mut ws = "";
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--workspace") => match a.value("--workspace") {
                Ok(v) => ws = v,
                Err(rc) => return rc,
            },
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if ws.is_empty() {
        return die(
            "cel inbox append: --workspace is required - a record goes into a named mailbox",
        );
    }
    if let Some(e) = ctx.records_refused() {
        return die(&e);
    }
    let mut input = Vec::new();
    if let Err(e) = std::io::stdin().read_to_end(&mut input) {
        return die(&format!("cel inbox append: cannot read stdin: {e}"));
    }
    let Ok(text) = String::from_utf8(input) else {
        return die("cel inbox append: stdin is not UTF-8 - nothing was written");
    };
    let body = text.strip_suffix('\n').unwrap_or(&text);
    if body.is_empty() {
        return die("cel inbox append: no record on stdin - nothing was written");
    }
    if let Some(n) = body
        .split('\n')
        .position(|l| cel_format::json::parse_object(l).is_none())
    {
        return die(&format!(
            "cel inbox append: line {} is not a JSON object - nothing was written",
            n + 1
        ));
    }
    let written = ctx.mail.hold(ws).and_then(|mb| mb.append(body));
    if let Err(e) = written {
        sys::err(format!("cel inbox append: {}: {e}\n", ctx.mail.path(ws).display()).as_bytes());
        return 1;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::{edit_distance, nearest_registered, registered_from};
    use std::path::PathBuf;

    fn names(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn a_registry_edited_by_hand_is_read_as_yaml_has_it() {
        let two = || {
            vec![
                ("first".to_string(), PathBuf::from("/x")),
                ("second".to_string(), PathBuf::from("/y")),
            ]
        };
        for (what, text) in [
            (
                "as cel writes it",
                "workspaces:\n  first:\n    path: /x\n    remote: null\n  second:\n    path: /y\n",
            ),
            (
                "blank lines after the head and between the entries",
                "workspaces:\n\n  first:\n    path: /x\n\n  second:\n    path: /y\n",
            ),
            (
                "an indent of four",
                "workspaces:\n    first:\n        path: /x\n    second:\n        path: /y\n",
            ),
            (
                "an indent of one",
                "workspaces:\n first:\n  path: /x\n second:\n  path: /y\n",
            ),
            (
                "a comment with a colon where the first entry would be",
                "workspaces:\n  # note: mine\n  first:\n    path: /x\n  second:\n    path: /y\n",
            ),
            (
                "an unindented comment between the entries",
                "workspaces:\n  first:\n    path: /x\n# note: the other\n  second:\n    path: /y\n",
            ),
            (
                "comments after the head, a name and a folder",
                "# all: of them\nworkspaces: # here\n  first: # one\n    path: /x # its folder\n  second:\n    path: /y\n",
            ),
            (
                "quotes, and a map inside an entry with a path of its own",
                "version: 1\nworkspaces:\n  \"first\":\n    path: '/x'\n    more:\n      path: /not\n  'second' :\n    path: \"/y\"\nother:\n  third:\n    path: /z\n",
            ),
        ] {
            assert_eq!(registered_from(text), two(), "{what}");
        }
        for none in [
            "",
            "workspaces: {}\n",
            "workspaces:\n",
            "other:\n  first:\n    path: /x\n",
        ] {
            assert_eq!(registered_from(none), [], "{none:?}");
        }
    }

    #[test]

    fn a_typo_of_one_registered_name_is_suggested() {
        let reg = names(&["celestial", "lab"]);
        assert_eq!(nearest_registered("celstial", &reg), Some("celestial"));
        assert_eq!(nearest_registered("Celestial", &reg), Some("celestial"));
        assert_eq!(
            nearest_registered("workshop", &names(&["workshop-x"])),
            Some("workshop-x")
        );
        assert_eq!(
            nearest_registered("works", &names(&["workshop", "paint"])),
            Some("workshop")
        );
    }

    #[test]
    fn a_distant_name_and_a_short_one_are_not_guessed_at() {
        assert_eq!(
            nearest_registered("alpha", &names(&["beta", "gamma"])),
            None
        );
        assert_eq!(nearest_registered("labx", &names(&["lab"])), None);
        assert_eq!(nearest_registered("ab", &names(&["abc"])), None);
        assert_eq!(nearest_registered("river", &names(&["river-bend"])), None);
    }

    #[test]
    fn a_case_only_difference_is_the_one_name_it_can_be() {
        assert_eq!(nearest_registered("LAB", &names(&["lab"])), Some("lab"));
    }

    #[test]
    fn two_candidates_are_no_suggestion() {
        assert_eq!(
            nearest_registered("paint", &names(&["paints", "paink"])),
            None
        );
    }

    #[test]
    fn edit_distance_is_levenshtein() {
        let d = |a: &str, b: &str| {
            edit_distance(
                &a.chars().collect::<Vec<_>>(),
                &b.chars().collect::<Vec<_>>(),
            )
        };
        assert_eq!(d("kitten", "sitting"), 3);
        assert_eq!(d("", "abc"), 3);
        assert_eq!(d("same", "same"), 0);
    }
}
