//! `cel inbox strays`: the mailboxes that no registered workspace names and that
//! still hold unread mail. It reads what `count` reads (the unread index and each
//! recipient's own cursor, through [`mail::unread_in`]), moves no cursor, and says
//! no message text: a count, the earliest unread time, and who has not read it.

use crate::ident::Ctx;
use crate::mail;
use crate::{die_err, err_line, ok_line, sys, Arg, Args};
use cel_format::json::Value;
use cel_format::mailbox;
use cel_format::mailboxes::Mailboxes;
use std::collections::BTreeSet;
use std::io;

/// A mailbox no registered workspace is named by, with unread mail in it.
pub struct Stray {
    pub ws: String,
    /// The messages some recipient has not read; a message several recipients
    /// have not read is counted once.
    pub unread: usize,
    /// When the earliest unread message was filed (its `ts`), when it can be read.
    pub since: Option<String>,
    /// Each recipient with unread mail, and how many (most first, then by name).
    pub recipients: Vec<(String, usize)>,
}

/// A mailbox that cannot be read, so whether it holds unread mail is not known.
pub struct Unreadable {
    pub ws: String,
    pub why: String,
}

/// What a survey found: the strays by name, and the mailboxes that could not be read.
#[derive(Default)]
pub struct Survey {
    pub strays: Vec<Stray>,
    pub unreadable: Vec<Unreadable>,
}

/// Whether a file name in the inbox folder is a mailbox. Backups (`*.bak-*`) and
/// archives (`*.archive.jsonl`, which the store does not name) are not.
pub fn is_mailbox(ws: &str) -> bool {
    !ws.is_empty() && !ws.contains(".bak-") && !ws.ends_with(".archive")
}

/// Every mailbox of `mail` that none of `registered` names, with its unread mail. A message is read for a
/// recipient as `count` reads it: its own cursor, or the one `me` (the caller) keeps on it, says so. Err
/// only when the mailboxes cannot be listed at all.
pub fn survey(mail: &dyn Mailboxes, registered: &[String], me: &str) -> io::Result<Survey> {
    let mut out = Survey::default();
    for ws in mail.workspaces()? {
        if !is_mailbox(&ws) || registered.contains(&ws) {
            continue;
        }
        match one(mail, &ws, me) {
            Ok(Some(s)) => out.strays.push(s),
            Ok(None) => {}
            Err(why) => out.unreadable.push(Unreadable { ws, why }),
        }
    }
    Ok(out)
}

/// One mailbox's unread mail, each recipient judged as `count` judges it. None when
/// no recipient has any unread message in it.
fn one(mail: &dyn Mailboxes, ws: &str, me: &str) -> Result<Option<Stray>, String> {
    let idx = match mail.unread_index(ws) {
        Ok(Some(idx)) => idx,
        Ok(None) => return Ok(None),
        Err(e) => return Err(e.to_string()),
    };
    if let Some(c) = &idx.corrupt {
        return Err(format!(
            "corrupt ({}) - its mail is unknown, not empty",
            mailbox::corrupt_reason(c)
        ));
    }
    let recipients: BTreeSet<&str> = idx.items.iter().map(|i| i.to.as_str()).collect();
    let mut union: BTreeSet<u64> = BTreeSet::new();
    let mut per: Vec<(String, usize)> = Vec::new();
    for r in recipients {
        let caller = (!me.is_empty() && me != r).then_some(me);
        let unread = mail::unread_in(mail, ws, r, &[(r, None), (r, caller)])
            .map_err(|e| e.to_string())?
            .map(|u| u.items)
            .unwrap_or_default();
        if unread.is_empty() {
            continue;
        }
        union.extend(unread.iter().map(|i| i.seq));
        per.push((r.to_string(), unread.len()));
    }
    if union.is_empty() {
        return Ok(None);
    }
    per.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    // The inbox is appended in time order, so the earliest unread record is the first by position.
    let since = union
        .first()
        .and_then(|&seq| mail.record(ws, seq))
        .and_then(|v| v.get_str("ts").map(str::to_string));
    Ok(Some(Stray {
        ws: ws.to_string(),
        unread: union.len(),
        since,
        recipients: per,
    }))
}

/// `cel inbox strays [--json]`. Status 1 when a mailbox cannot be read (it is named);
/// 0 otherwise, with nothing found said so.
pub(crate) fn strays(ctx: &Ctx, args: &[String]) -> i32 {
    let mut a = Args::new("strays", args);
    let mut json = false;
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag("--json") => json = true,
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if let Some(e) = ctx.registry_unknown() {
        return die_err(&format!("cel inbox strays: {e}"));
    }
    let s = match survey(&*ctx.mail, ctx.registry(), ctx.me()) {
        Ok(s) => s,
        Err(e) => {
            return die_err(&format!(
                "cel inbox strays: cannot list the mailboxes in {}: {e}",
                ctx.dir.display()
            ))
        }
    };
    let status = i32::from(!s.unreadable.is_empty());
    if json {
        let strays = s
            .strays
            .iter()
            .map(|x| {
                let since = match &x.since {
                    Some(t) => Value::str(t),
                    None => Value::Null,
                };
                let recipients = x
                    .recipients
                    .iter()
                    .map(|(r, c)| {
                        Value::obj([
                            ("recipient", Value::str(r)),
                            ("unread", Value::Num(c.to_string())),
                        ])
                    })
                    .collect();
                Value::obj([
                    ("workspace", Value::str(&x.ws)),
                    ("unread", Value::Num(x.unread.to_string())),
                    ("since", since),
                    ("recipients", Value::Arr(recipients)),
                ])
            })
            .collect();
        let unreadable = s
            .unreadable
            .iter()
            .map(|u| {
                Value::obj([
                    ("workspace", Value::str(&u.ws)),
                    ("reason", Value::str(&u.why)),
                ])
            })
            .collect();
        let o = Value::obj([
            ("strays", Value::Arr(strays)),
            ("unreadable", Value::Arr(unreadable)),
        ]);
        sys::out(format!("{}\n", o.compact()).as_bytes());
        return status;
    }
    for u in &s.unreadable {
        sys::err(err_line(&format!("{}: cannot be read ({})", u.ws, u.why)).as_bytes());
    }
    for x in &s.strays {
        let who = x
            .recipients
            .iter()
            .take(3)
            .map(|(r, c)| format!("{r} ({c})"))
            .collect::<Vec<_>>()
            .join(", ");
        let since = x.since.as_deref().unwrap_or("an unknown time");
        sys::out(format!("{}: {} unread since {since}, for {who}\n", x.ws, x.unread).as_bytes());
        let reader = x
            .recipients
            .iter()
            .map(|(r, _)| r.as_str())
            .find(|r| *r != "all")
            .unwrap_or("all");
        sys::out(format!("  cel inbox read --for {reader} --workspace {}\n", x.ws).as_bytes());
    }
    if s.strays.is_empty() && s.unreadable.is_empty() {
        sys::err(
            ok_line(
                "no stray mail: no mailbox that no workspace is registered under holds unread mail",
            )
            .as_bytes(),
        );
    }
    status
}

#[cfg(test)]
mod tests {
    use super::is_mailbox;

    #[test]
    fn backups_and_archives_are_not_mailboxes() {
        assert!(is_mailbox("default"));
        assert!(is_mailbox("celestial-disk"));
        assert!(!is_mailbox("default.bak-20261205"));
        assert!(!is_mailbox("default.archive"));
        assert!(!is_mailbox(""));
    }
}
