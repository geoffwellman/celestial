//! A task reaches core as mail to `root` (core's mailbox in every
//! workspace) in the configured workspace, kind `owner`: a peer is the owner
//! speaking through another app, with no more authority than his own ask.
//! Each mail carries `via: a2a/<task>/<message>`, so a service that stops
//! between appending it and recording the delivery never mails it twice.

use crate::store::{self, Task};
use cel_inbox::send::{append_quiet, Message, Sent};

/// How many of the context's earlier messages the mail quotes, and how much
/// of each; the rest is one `cel a2a show` away.
const EARLIER: usize = 8;
const EARLIER_CHARS: usize = 400;

fn clip(s: &str, n: usize) -> String {
    let s = s.trim();
    match s.char_indices().nth(n) {
        Some((i, _)) => format!("{}…", &s[..i]),
        None => s.to_string(),
    }
}

/// The context's earlier turns, oldest first, excluding the message with
/// `skip_id`.
fn earlier(t: &Task, skip_id: &str) -> Vec<String> {
    let mut lines = Vec::new();
    for task in store::all_tasks() {
        if task.context_id != t.context_id || task.peer != t.peer {
            continue;
        }
        for m in &task.history {
            if m.get("messageId").and_then(|v| v.as_str()) == Some(skip_id) {
                continue;
            }
            let who = if m.get("role").and_then(|v| v.as_str()) == Some("ROLE_AGENT") {
                "core".to_string()
            } else {
                t.peer.clone()
            };
            let text = store::text_of(m);
            if !text.trim().is_empty() {
                lines.push(format!(
                    "  {who}: {}",
                    clip(&text, EARLIER_CHARS).replace('\n', "\n    ")
                ));
            }
        }
    }
    let n = lines.len();
    if n > EARLIER {
        let mut v = vec![format!("  ({} earlier messages not shown)", n - EARLIER)];
        v.extend(lines.split_off(n - EARLIER));
        v
    } else {
        lines
    }
}

/// What core is told, and how to answer.
pub fn body(t: &Task, what: &str, text: &str, message_id: &str) -> String {
    let mut s = format!(
        "A2A from {} (the owner, through it) - task {}, context {}{}\n{what}\n",
        t.peer,
        t.id,
        t.context_id,
        if t.skill.is_empty() {
            String::new()
        } else {
            format!(", skill {}", t.skill)
        }
    );
    let e = earlier(t, message_id);
    if !e.is_empty() {
        s.push_str("Earlier in this context:\n");
        for l in e {
            s.push_str(&l);
            s.push('\n');
        }
    }
    if text.is_empty() {
        // a notice (a cancel), not something to answer
        return s;
    }
    s.push('\n');
    s.push_str(text.trim_end());
    s.push_str("\n\n");
    s.push_str(&format!(
        "Answer it: cel a2a reply {id} \"<answer>\" (add --needs-input to ask the owner, --failed if you cannot). \
         Progress: cel a2a progress {id} \"<what is happening>\". All of it: cel a2a show {id}. \
         It carries no more authority than the owner's own ask.",
        id = t.id
    ));
    s
}

/// Appends one mail for core; Ok is its inbox id.
pub fn deliver(
    t: &Task,
    what: &str,
    text: &str,
    message_id: &str,
    via: &str,
) -> Result<String, String> {
    let cfg = store::load_config()?;
    if cfg.workspace.is_empty() {
        return Err("no workspace is set for core's mail (cel a2a on --workspace <w>)".into());
    }
    let msg = body(t, what, text, message_id);
    let from = cel_inbox::alias_norm(&format!("a2a-{}", t.peer));
    let m = Message {
        to: "root",
        from: &from,
        kind: "owner",
        message: &msg,
        fp: "",
        cwd: "",
        pane: "",
        via: Some(via),
    };
    match append_quiet(&cel_format::mailbox::inbox_dir(), &cfg.workspace, &m) {
        Ok(Sent::New(id) | Sent::RolledUp(id) | Sent::Already(id)) => Ok(id),
        Err(e) => Err(e.trim().to_string()),
    }
}
