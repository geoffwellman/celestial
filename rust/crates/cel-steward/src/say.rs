//! What the steward says, and to whom: the status lines on stdout (lib/
//! common.sh `c_ok`, `c_warn`, `c_err`) and the mail helpers of lib/
//! steward.sh that the native steps call - the same records under the same
//! mailbox lock, through the Rust inbox in-process instead of a `cmd_inbox`
//! child per message. Where the shell sent with `>/dev/null 2>&1`, nothing
//! is printed here either.

use cel_format::json::Value;
use cel_format::mailbox::{self, Scan};
use cel_format::mailboxes::{Mailboxes, Stamp};
use cel_format::time::{id_now, iso_now};
use cel_inbox::send::{self, Message, Sent};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::rc::Rc;

pub fn ok(s: &str) {
    crate::out(&cel_format::term::ok(s));
}
pub fn warn(s: &str) {
    crate::out(&cel_format::term::warn(s));
}
pub fn err(s: &str) {
    crate::out(&cel_format::term::err(s));
}

/// `jq -n '{...}' -c` for string fields, in order.
pub fn record(pairs: &[(&str, &str)]) -> String {
    Value::obj(pairs.iter().map(|(k, v)| (*k, Value::str(*v)))).compact()
}

/// The mailboxes: `$CEL_INBOX_DIR`, else the data home's.
pub struct Inbox {
    pub dir: PathBuf,
    pub mail: Box<dyn Mailboxes>,
    /// Each mailbox's keyed open items ([`keyed_open`]) as last read, with
    /// the stamp of the mail they were read from.
    read: RefCell<HashMap<String, (Stamp, Rc<Scan>)>>,
}

impl Default for Inbox {
    fn default() -> Self {
        Inbox::at(mailbox::inbox_dir())
    }
}

impl Inbox {
    pub fn at(dir: PathBuf) -> Inbox {
        Inbox {
            mail: cel_format::mailboxes::open(&dir),
            dir,
            read: RefCell::default(),
        }
    }

    pub fn file(&self, ws: &str) -> PathBuf {
        self.mail.path(ws)
    }

    /// `[ -s <mailbox> ]`: there is a mailbox and it holds something.
    pub fn has_mail(&self, ws: &str) -> bool {
        self.mail.has_mail(ws)
    }

    /// `cmd_inbox send <to> <message> --from steward --workspace <ws>
    /// --kind <kind> [--fp <fp>] >/dev/null 2>&1`: true when it was queued.
    pub fn send(&self, ws: &str, to: &str, kind: &str, fp: &str, message: &str) -> bool {
        if !send::kind_ok(kind) {
            return false;
        }
        let to = send::recipient(to);
        let pane = std::env::var("HERDR_PANE_ID").unwrap_or_default();
        let cwd = cel_inbox::pwd();
        let m = Message {
            to: &to,
            from: "steward",
            kind,
            message,
            fp,
            cwd: &cwd,
            pane: &pane,
            via: None,
        };
        matches!(
            send::append_quiet(&self.dir, ws, &m),
            Ok(Sent::New(_) | Sent::RolledUp(_) | Sent::Already(_))
        )
    }

    /// `cmd_inbox resolve <id> --by steward --workspace <ws>`, silenced.
    pub fn resolve(&self, ws: &str, id: &str) -> bool {
        cel_inbox::resolve_id(&self.dir, ws, id, "steward").is_ok()
    }

    /// The mailbox's keyed open items ([`keyed_open`]): None (said on
    /// stderr, as the inbox says it) when it does not parse; none when there
    /// is no file. A tick asks this of the same few mailboxes some fifty
    /// times, and the box's are tens of MB, so one is read again only when
    /// its mail has changed (b263).
    fn keyed(&self, ws: &str, report: bool) -> Option<Rc<Scan>> {
        // taken first: mail that arrives during the read makes it stale
        let stamp = self.mail.stamp(ws);
        if let (Some(now), Some((then, s))) = (stamp, self.read.borrow().get(ws)) {
            if now == *then {
                return Some(s.clone());
            }
        }
        match self.mail.look(ws) {
            Ok(None) => Some(Rc::default()),
            Ok(Some(s)) => match &s.corrupt {
                None => {
                    // a last line still without its newline can be settled
                    // another way next time, with no change to the file
                    let whole = stamp.filter(|t| t.len == s.end);
                    let s = Rc::new(keyed_open(s));
                    if let Some(t) = whole {
                        self.read.borrow_mut().insert(ws.into(), (t, s.clone()));
                    }
                    Some(s)
                }
                Some(c) => {
                    if report {
                        cel_inbox::corrupt_report(&self.file(ws), c);
                    }
                    None
                }
            },
            Err(_) => None,
        }
    }

    /// What the inbox's `open --fp <fp>` lists: every open item carrying
    /// the key, oldest first; None when the mailbox does not parse.
    pub fn open_fp_ids(&self, ws: &str, fp: &str, from: &str, to: &str) -> Option<Vec<String>> {
        if !self.mail.exists(ws) || fp.is_empty() {
            return Some(Vec::new());
        }
        let s = self.keyed(ws, true)?;
        Some(send::open_fp_ids(&s, fp, from, to))
    }

    /// The newest of them.
    pub fn open_fp(&self, ws: &str, fp: &str, from: &str, to: &str) -> Option<Option<String>> {
        self.open_fp_ids(ws, fp, from, to).map(|mut v| v.pop())
    }

    /// `_steward_raise_to <ws> <to> <fp> <kind> <message>`.
    pub fn raise_to(&self, ws: &str, to: &str, fp: &str, kind: &str, message: &str) {
        self.send(ws, to, kind, fp, message);
    }

    /// `_steward_raise <ws> <fp> <kind> <message>`: to root.
    pub fn raise(&self, ws: &str, fp: &str, kind: &str, message: &str) {
        self.raise_to(ws, "root", fp, kind, message);
    }

    /// `_steward_raise_on_change <ws> <fp> <kind> <message>`: raised when no
    /// item under the key is open, or when the open item's latest word (its
    /// own message or its last update's) differs; an unchanged state says
    /// nothing, and a mailbox that does not parse says nothing this tick.
    pub fn raise_on_change(&self, ws: &str, fp: &str, kind: &str, message: &str) {
        let Some(open) = self.open_fp(ws, fp, "steward", "root") else {
            return;
        };
        if let Some(id) = open {
            if self.last_word(ws, &id) == message {
                return;
            }
        }
        self.raise(ws, fp, kind, message);
    }

    /// `jq -r -s --arg i <id> '[.[] | select(.id == $i or (.kind == "update"
    /// and .ref == $i)) | .message] | last // ""' <mailbox> 2>/dev/null`, of
    /// an open item that has a key.
    fn last_word(&self, ws: &str, id: &str) -> String {
        let Some(s) = self.keyed(ws, false) else {
            return String::new();
        };
        let id = Value::str(id);
        let mut last = Value::Null;
        for m in s.entries.iter().map(|e| &e.value) {
            if m.get("id") == Some(&id)
                || (m.get_str("kind") == Some("update") && m.get("ref") == Some(&id))
            {
                last = m.get("message").cloned().unwrap_or(Value::Null);
            }
        }
        if last.truthy() {
            last.interp()
        } else {
            String::new()
        }
    }

    /// `_steward_clear_ids_to <ws> <to> <message> <id...>`: resolves each,
    /// and only when one was resolved says `cleared:` to <to> and on stdout.
    pub fn clear_ids_to(&self, ws: &str, to: &str, message: &str, ids: &[String]) {
        let n = ids
            .iter()
            .filter(|id| !id.is_empty())
            .filter(|id| self.resolve(ws, id))
            .count();
        if n == 0 {
            return;
        }
        self.send(ws, to, "status", "", &format!("cleared: {message}"));
        ok(&format!("{ws}: cleared - {message}"));
    }

    /// `_steward_clear <ws> <fp> <message> [to=root]`.
    pub fn clear(&self, ws: &str, fp: &str, message: &str, to: &str) {
        let Some(ids) = self.open_fp_ids(ws, fp, "steward", to) else {
            return;
        };
        self.clear_ids_to(ws, to, message, &ids);
    }

    /// `_steward_remind <ws> <who> <fp> <kind> <message>`: one live reminder
    /// per recipient and key. Under the mailbox lock, every earlier open one
    /// (and a legacy fp-less one recognised by its sentence) is resolved as
    /// superseded, then the new one is written. False when a write failed.
    pub fn remind(&self, ws: &str, who: &str, fp: &str, kind: &str, message: &str) -> bool {
        let legacy = match fp {
            "remind-open" => "UNRESOLVED decision",
            "remind-unread" => "in your celestial inbox",
            _ => "",
        };
        let Ok(mb) = self.mail.hold(ws) else {
            return false;
        };
        let new = id_now();
        let prev: Vec<String> = match mb.load() {
            Ok(s) if s.corrupt.is_none() => superseded(&s, who, fp, legacy),
            _ => Vec::new(),
        };
        let mut lines: Vec<String> = prev
            .iter()
            .map(|id| {
                record(&[
                    ("id", &id_now()),
                    ("ts", &iso_now()),
                    ("kind", "resolution"),
                    ("ref", id),
                    ("by", "steward"),
                    ("to", who),
                    ("message", &format!("superseded by {new}")),
                ])
            })
            .collect();
        lines.push(record(&[
            ("id", &new),
            ("ts", &iso_now()),
            ("to", who),
            ("from", "steward"),
            ("kind", kind),
            ("message", message),
            ("fp", fp),
        ]));
        // One append: the old ones are never closed without the new one there.
        mb.append(&lines.join("\n")).is_ok()
    }
}

/// What [`send::open_fp_ids`] and [`Inbox::last_word`] read of a mailbox, and
/// nothing else of it: the items that have a key and no resolution, whatever
/// else carries their ids, and their updates. Both give the same answer over
/// this as over the whole.
fn keyed_open(mut s: Scan) -> Scan {
    let is = |m: &Value, k: &str| m.get_str("kind") == Some(k);
    let done: HashSet<String> = s
        .entries
        .iter()
        .filter(|e| is(&e.value, "resolution"))
        .filter_map(|e| e.value.get("ref").map(Value::compact))
        .collect();
    let open: HashSet<String> = s
        .entries
        .iter()
        .map(|e| &e.value)
        .filter(|m| m.get("fp").is_some_and(Value::truthy))
        .filter(|m| !is(m, "update") && !is(m, "resolution"))
        .filter_map(|m| m.get("id").map(Value::compact))
        .filter(|id| !done.contains(id))
        .collect();
    let named = |v: Option<&Value>| v.is_some_and(|v| open.contains(&v.compact()));
    s.entries.retain(|e| {
        named(e.value.get("id")) || (is(&e.value, "update") && named(e.value.get("ref")))
    });
    s.entries.shrink_to_fit();
    s
}

/// The open steward items to <who> under key <fp> (or, with no fp, carrying
/// the legacy sentence) - what a new reminder supersedes.
fn superseded(s: &Scan, who: &str, fp: &str, legacy: &str) -> Vec<String> {
    let done: Vec<&Value> = s
        .entries
        .iter()
        .filter(|e| e.value.get_str("kind") == Some("resolution"))
        .filter_map(|e| e.value.get("ref"))
        .collect();
    let fp_of = |m: &Value| match m.get("fp") {
        Some(v) if v.truthy() => v.clone(),
        _ => Value::str(""),
    };
    s.entries
        .iter()
        .map(|e| &e.value)
        .filter(|m| m.get_str("from") == Some("steward") && m.get_str("to") == Some(who))
        .filter(|m| !matches!(m.get_str("kind"), Some("resolution" | "update")))
        .filter(|m| {
            fp_of(m) == Value::str(fp)
                || (fp_of(m) == Value::str("")
                    && !legacy.is_empty()
                    && m.get_str("message").unwrap_or("").contains(legacy))
        })
        .filter(|m| !done.iter().any(|d| Some(*d) == m.get("id")))
        .filter_map(|m| m.get("id").map(Value::interp))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// A key's open items and their last words are those of the whole
    /// mailbox, also when it is asked again unchanged, after more mail, after
    /// a rewrite, and with a last line that has no newline yet.
    #[test]
    fn keyed_items_answer_as_the_whole_mailbox_does() {
        cel_format::mailboxes::keep_files_for_tests();
        let d = std::env::temp_dir().join(format!("cel-say-keyed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        let f = d.join("demo.jsonl");
        let item = |id: &str, fp: &str, to: &str, msg: &str| {
            record(&[
                ("id", id),
                ("to", to),
                ("from", "steward"),
                ("kind", "blocked"),
                ("fp", fp),
                ("message", msg),
            ]) + "\n"
        };
        let on = |kind: &str, r: &str, msg: &str| {
            record(&[("id", "u"), ("kind", kind), ("ref", r), ("message", msg)]) + "\n"
        };
        let ib = Inbox::at(d.clone());
        let ask = |ib: &Inbox| {
            let ids = |fp, to| ib.open_fp_ids("demo", fp, "steward", to).unwrap().join(",");
            let whole = ib.mail.look("demo").unwrap().unwrap();
            for (fp, to) in [("a", "root"), ("a", "lead"), ("b", "root"), ("c", "root")] {
                assert_eq!(
                    ids(fp, to),
                    send::open_fp_ids(&whole, fp, "steward", to).join(","),
                    "{fp} to {to}"
                );
            }
            (ids("a", "root"), ids("b", "root"))
        };
        let mut text = item("1", "a", "root", "one")
            + &item("2", "a", "lead", "two")
            + &item("3", "b", "root", "three")
            + &item("4", "", "root", "no key")
            + &on("update", "1", "one, later")
            + &on("resolution", "3", "gone");
        std::fs::write(&f, &text).unwrap();
        for _ in 0..2 {
            assert_eq!(ask(&ib), ("1".into(), String::new()));
            assert_eq!(ib.last_word("demo", "1"), "one, later");
        }
        // more mail, by another process
        text += &(on("update", "1", "one, last") + &item("5", "b", "root", "again"));
        std::fs::write(&f, &text).unwrap();
        assert_eq!(ask(&ib), ("1".into(), "5".into()));
        assert_eq!(ib.last_word("demo", "1"), "one, last");
        // the steward's own mail
        assert!(ib.resolve("demo", "1"));
        assert_eq!(ask(&ib), (String::new(), "5".into()));
        // a whole record whose newline has not come yet, then its newline
        let last = item("6", "a", "root", "six");
        std::fs::write(&f, last.trim_end()).unwrap();
        for _ in 0..2 {
            assert_eq!(ask(&ib), ("6".into(), String::new()));
        }
        // corrupt: no answer, then or later
        std::fs::write(&f, "{\"id\":\n").unwrap();
        for _ in 0..2 {
            assert_eq!(ib.open_fp_ids("demo", "a", "steward", "root"), None);
        }
        std::fs::remove_file(&f).unwrap();
        assert_eq!(
            ib.open_fp_ids("demo", "a", "steward", "root"),
            Some(Vec::new())
        );
        std::fs::remove_dir_all(d).unwrap();
    }

    /// The supersede (find every open reminder with the key, resolve them,
    /// post the new one) holds the mailbox lock from the lookup to the last
    /// write: a writer holding the lock when it starts is seen, and exactly
    /// one reminder is left open - its legacy fp-less one superseded too,
    /// resolutions written before the new reminder.
    #[test]
    fn remind_supersedes_under_the_mailbox_lock() {
        cel_format::mailboxes::keep_files_for_tests();
        let d = std::env::temp_dir().join(format!("cel-say-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        let f = d.join("demo.jsonl");
        std::fs::write(
            &f,
            "{\"id\":\"1000000000000000001\",\"to\":\"root\",\"from\":\"steward\",\"kind\":\"blocked\",\"message\":\"you have 2 UNRESOLVED decision(s)\"}\n",
        )
        .unwrap();
        let held = cel_format::lock::open_append(&f).unwrap();
        cel_format::lock::lock(&held).unwrap();
        let dir = d.clone();
        let t = std::thread::spawn(move || {
            Inbox::at(dir).remind("demo", "root", "remind-open", "blocked", "steward reminder")
        });
        std::thread::sleep(std::time::Duration::from_millis(300));
        (&held)
            .write_all(
                b"{\"id\":\"1000000000000000002\",\"to\":\"root\",\"from\":\"steward\",\"kind\":\"blocked\",\"fp\":\"remind-open\",\"message\":\"sent under the lock\"}\n",
            )
            .unwrap();
        drop(held);
        assert!(t.join().unwrap());
        let ib = Inbox::at(d.clone());
        assert_eq!(
            ib.open_fp_ids("demo", "remind-open", "steward", "root")
                .unwrap()
                .len(),
            1
        );
        let text = std::fs::read_to_string(&f).unwrap();
        let kinds: Vec<&str> = text
            .lines()
            .map(|l| {
                if l.contains("\"kind\":\"resolution\"") {
                    "resolution"
                } else {
                    "item"
                }
            })
            .collect();
        assert_eq!(kinds, ["item", "item", "resolution", "resolution", "item"]);
        std::fs::remove_dir_all(d).unwrap();
    }
}
