//! What the steward says, and to whom: the status lines on stdout (lib/
//! common.sh `c_ok`, `c_warn`, `c_err`) and the mail helpers of lib/
//! steward.sh that the native steps call - the same records under the same
//! mailbox lock, through the Rust inbox in-process instead of a `cmd_inbox`
//! child per message. Where the shell sent with `>/dev/null 2>&1`, nothing
//! is printed here either.

use cel_format::json::Value;
use cel_format::mailbox::{self, Scan};
use cel_format::mailboxes::Mailboxes;
use cel_format::time::{id_now, iso_now};
use cel_inbox::send::{self, Message, Sent};
use std::path::PathBuf;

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
        }
    }

    pub fn file(&self, ws: &str) -> PathBuf {
        self.mail.path(ws)
    }

    /// `[ -s <mailbox> ]`: there is a mailbox and it holds something.
    pub fn has_mail(&self, ws: &str) -> bool {
        self.mail.bytes(ws).is_ok_and(|b| !b.is_empty())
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

    /// The mailbox as `jq -s` reads it: None (said on stderr, as
    /// the inbox says it) when it does not parse; an empty scan when
    /// there is no file.
    pub fn scan(&self, ws: &str, report: bool) -> Option<Scan> {
        let f = self.file(ws);
        match self.mail.look(ws) {
            Ok(None) => Some(Scan::default()),
            Ok(Some(s)) => match &s.corrupt {
                None => Some(s),
                Some(c) => {
                    if report {
                        cel_inbox::corrupt_report(&f, c);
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
        let s = self.scan(ws, true)?;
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
    /// and .ref == $i)) | .message] | last // ""' <mailbox> 2>/dev/null`.
    fn last_word(&self, ws: &str, id: &str) -> String {
        let Some(s) = self.scan(ws, false) else {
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
        for id in prev {
            let line = record(&[
                ("id", &id_now()),
                ("ts", &iso_now()),
                ("kind", "resolution"),
                ("ref", &id),
                ("by", "steward"),
                ("to", who),
                ("message", &format!("superseded by {new}")),
            ]);
            if mb.append(&line).is_err() {
                return false;
            }
        }
        let line = record(&[
            ("id", &new),
            ("ts", &iso_now()),
            ("to", who),
            ("from", "steward"),
            ("kind", kind),
            ("message", message),
            ("fp", fp),
        ]);
        mb.append(&line).is_ok()
    }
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

    /// The supersede (find every open reminder with the key, resolve them,
    /// post the new one) holds the mailbox lock from the lookup to the last
    /// write: a writer holding the lock when it starts is seen, and exactly
    /// one reminder is left open - its legacy fp-less one superseded too,
    /// resolutions written before the new reminder.
    #[test]
    fn remind_supersedes_under_the_mailbox_lock() {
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
