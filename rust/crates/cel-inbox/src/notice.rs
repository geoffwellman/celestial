//! `cel inbox notice` (also `cel decide notice`): a ROUTINE NOTICE for the
//! owner - a PR landed, a branch rebased, a server restarted, spend passed a
//! step. It is a `cel decide` record (`kind: decision`, `to: owner`, a
//! title) carrying `routine: true` and `notice: <kind>`, with no options:
//! the owner is told, never asked to choose. Every reader that counts what
//! needs him skips it; he closes it with `cel decide drop` ("already done",
//! "no longer needed"), and the Focus Flow bridge does not mirror it.
//!
//! ONE RECORD PER NOTICE, as `cel decide ask` keeps one per question: a
//! notice from the same asker with the same title as one still open is an
//! `update` of it, under `<ws>.decide.lock` then the mailbox lock - which is
//! also how an asker turns its own open question into a notice. The shape is
//! decide's (lib/decide.sh `_decide_ask_write`).

use crate::ident::Ctx;
use crate::mail;
use crate::{die, ok_line, sys, Arg, Args};
use cel_format::json::Value;
use cel_format::mailbox::{self, Scan};
use cel_format::time::{id_now, iso_now};
use std::path::Path;

/// One notice to file.
pub struct Notice<'a> {
    /// Who files it: the record's `asker` and `from`.
    pub asker: &'a str,
    /// What it is about: `landed`, `rebased`, `restart`, `spend`, ...
    pub kind: &'a str,
    /// One line.
    pub title: &'a str,
    /// What happened; the title alone when empty.
    pub happened: &'a str,
    /// Shared by notices that read as one entry (`cel decide list`).
    pub group_key: &'a str,
    pub cwd: &'a str,
}

/// What became of a notice.
#[derive(Debug, PartialEq)]
pub enum Filed {
    New(String),
    /// An update of the open record with this id.
    Updated(String),
}

/// A notice kind: lowercase, a word with dashes (`landed`, `rex-upgrade`).
pub fn kind_ok(k: &str) -> bool {
    let mut c = k.chars();
    c.next().is_some_and(|f| f.is_ascii_lowercase())
        && c.all(|x| x.is_ascii_lowercase() || x.is_ascii_digit() || x == '-')
}

/// Files the notice in `<dir>/<ws>.jsonl`. Err is the reason, for stderr.
pub fn file(dir: &Path, ws: &str, n: &Notice) -> Result<Filed, String> {
    if !kind_ok(n.kind) {
        return Err(format!(
            "the notice kind is one lowercase word (landed, rebased, restart, spend, ...), got '{}'",
            n.kind
        ));
    }
    if n.title.trim().is_empty() || n.title.contains('\n') {
        return Err("--title is one line, and required".into());
    }
    if n.group_key.contains('\n') {
        return Err("--group-key is one line".into());
    }
    let _decide = mail::decide_lock(dir, ws);
    let mb = mailbox::lock_mailbox(dir, ws)
        .map_err(|e| format!("{}: {e}", mailbox::mailbox_path(dir, ws).display()))?;
    let scan = mb
        .load()
        .map_err(|e| format!("{}: {e}", mb.path.display()))?;
    if let Some(c) = &scan.corrupt {
        return Err(format!(
            "{} is corrupt ({}) - nothing was filed",
            mb.path.display(),
            c.why
        ));
    }
    let open = open_ref(&scan, n.asker, n.title);
    let id = id_now();
    let ts = iso_now();
    let mut rec = fields(n);
    let filed = match open {
        Some(r) => {
            for (k, v) in [
                ("id", Value::str(&id)),
                ("ts", Value::str(&ts)),
                ("to", Value::str("owner")),
                ("from", Value::str(n.asker)),
                ("kind", Value::str("update")),
                ("ref", Value::str(&r)),
            ] {
                rec.set(k, v);
            }
            Filed::Updated(r)
        }
        None => {
            for (k, v) in [
                ("id", Value::str(&id)),
                ("ts", Value::str(&ts)),
                ("to", Value::str("owner")),
                ("from", Value::str(n.asker)),
                ("kind", Value::str("decision")),
                ("fp", Value::str(format!("decide:{}", n.title))),
                ("cwd", Value::str(n.cwd)),
            ] {
                rec.set(k, v);
            }
            Filed::New(id)
        }
    };
    mb.append(&rec.compact())
        .map_err(|e| format!("{}: {e}", mb.path.display()))?;
    Ok(filed)
}

/// The record's own fields, in `cel decide ask`'s order: no options, no
/// recommendation, nothing it blocks, no PR (a link would hold the PR's
/// nudges while the notice is open), unrouted.
fn fields(n: &Notice) -> Value {
    let body = if n.happened.is_empty() {
        n.title
    } else {
        n.happened
    };
    let mut v = Value::obj([
        ("title", Value::str(n.title)),
        ("options", Value::Arr(Vec::new())),
        ("recommended", Value::Null),
        ("context", Value::str(body)),
        ("blocks", Value::str("")),
        ("asker", Value::str(n.asker)),
        ("message", Value::str(n.title)),
        ("prs", Value::Arr(Vec::new())),
        ("topic", Value::str("owner")),
        ("routine", Value::Bool(true)),
        ("notice", Value::str(n.kind)),
    ]);
    if !n.happened.is_empty() {
        v.set("happened", Value::str(n.happened));
    }
    if !n.group_key.is_empty() {
        v.set("group_key", Value::str(n.group_key));
    }
    v
}

/// The open decision this asker filed under this title (decide's "one
/// record per question"): a re-ask never changes a title, so the original
/// record's is the current one.
fn open_ref(s: &Scan, asker: &str, title: &str) -> Option<String> {
    let done: Vec<&Value> = s
        .entries
        .iter()
        .filter(|e| e.value.get_str("kind") == Some("resolution"))
        .filter_map(|e| e.value.get("ref"))
        .collect();
    s.entries
        .iter()
        .map(|e| &e.value)
        .filter(|m| m.get_str("kind") == Some("decision") && m.get_str("to") == Some("owner"))
        .filter(|m| m.get_str("asker") == Some(asker) && m.get_str("title") == Some(title))
        .filter(|m| !done.iter().any(|d| Some(*d) == m.get("id")))
        .find_map(|m| m.get("id").map(Value::interp))
}

pub(crate) fn notice(ctx: &Ctx, args: &[String]) -> i32 {
    const USAGE: &str = "usage: cel inbox notice <kind> --title <one line> [--happened <text>] [--group-key <key>] [--from x] [--workspace w]";
    let Some((kind, rest)) = args.split_first() else {
        return die(USAGE);
    };
    let mut a = Args::new("notice", rest);
    let (mut title, mut happened, mut gkey, mut from, mut ws) = ("", "", "", String::new(), "");
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag(
                f @ ("--title" | "--happened" | "--group-key" | "--from" | "--workspace"),
            ) => {
                let v = match a.value(f) {
                    Ok(v) => v,
                    Err(rc) => return rc,
                };
                match f {
                    "--title" => title = v,
                    "--happened" => happened = v,
                    "--group-key" => gkey = v,
                    "--from" => from = v.to_string(),
                    _ => ws = v,
                }
            }
            Arg::Flag(x) => return a.unknown(x),
        }
    }
    if title.is_empty() {
        return die(USAGE);
    }
    let Some(ws) = ctx.ws_here(ws) else {
        return die("cel inbox notice: standing here names no workspace - pass --workspace");
    };
    // a typo must not file a notice into a mailbox no reader lists
    let reg = ctx.registry();
    if !reg.is_empty() && !reg.contains(&ws) {
        return die(&format!(
            "cel inbox notice: no workspace named '{ws}' is registered here (cel ws list)"
        ));
    }
    if from.is_empty() {
        from = ctx.me().to_string();
    }
    let n = Notice {
        asker: &from,
        kind,
        title,
        happened,
        group_key: gkey,
        cwd: &ctx.pwd,
    };
    match file(&ctx.dir, &ws, &n) {
        Ok(Filed::New(id)) => {
            sys::err(
                ok_line(&format!(
                    "filed a routine notice ({kind}) for the owner in {ws}"
                ))
                .as_bytes(),
            );
            sys::out(format!("{id}\n").as_bytes());
            0
        }
        Ok(Filed::Updated(r)) => {
            sys::err(ok_line(&format!("updated routine notice {r} in {ws}")).as_bytes());
            sys::out(format!("{r}\n").as_bytes());
            0
        }
        Err(e) => die(&format!("cel inbox notice: {e}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cel_format::json;

    fn n<'a>(asker: &'a str, title: &'a str, happened: &'a str) -> Notice<'a> {
        Notice {
            asker,
            kind: "landed",
            title,
            happened,
            group_key: "",
            cwd: "/w",
        }
    }

    fn lines(d: &Path) -> Vec<Value> {
        std::fs::read_to_string(d.join("w.jsonl"))
            .unwrap()
            .lines()
            .map(|l| json::parse(l).unwrap())
            .collect()
    }

    #[test]
    fn a_notice_is_a_routine_decision_with_no_choice_and_a_repeat_updates_it() {
        let d = std::env::temp_dir().join(format!("cel-notice-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        let Filed::New(id) = file(&d, "w", &n("a-orch", "PR #7 landed", "")).unwrap() else {
            panic!("a first notice is new")
        };
        let r = &lines(&d)[0];
        assert_eq!(r.get_str("kind"), Some("decision"));
        assert_eq!(r.get_str("to"), Some("owner"));
        assert_eq!(r.get("routine"), Some(&Value::Bool(true)));
        assert_eq!(r.get_str("notice"), Some("landed"));
        assert_eq!(r.get("options"), Some(&Value::Arr(Vec::new())));
        assert_eq!(r.get("recommended"), Some(&Value::Null));
        assert_eq!(r.get_str("context"), Some("PR #7 landed"));
        assert_eq!(r.get_str("fp"), Some("decide:PR #7 landed"));
        // the same title from the same asker, still open: an update of it
        assert_eq!(
            file(&d, "w", &n("a-orch", "PR #7 landed", "merged at abc")).unwrap(),
            Filed::Updated(id.clone())
        );
        let u = &lines(&d)[1];
        assert_eq!(u.get_str("kind"), Some("update"));
        assert_eq!(u.get_str("ref"), Some(id.as_str()));
        assert_eq!(u.get_str("happened"), Some("merged at abc"));
        // another asker's, or one closed: new
        assert!(matches!(
            file(&d, "w", &n("b-orch", "PR #7 landed", "")).unwrap(),
            Filed::New(_)
        ));
        std::fs::write(
            d.join("w.jsonl"),
            format!(
                "{}\n{{\"id\":\"9\",\"kind\":\"resolution\",\"ref\":\"{id}\"}}\n",
                std::fs::read_to_string(d.join("w.jsonl"))
                    .unwrap()
                    .trim_end()
            ),
        )
        .unwrap();
        assert!(matches!(
            file(&d, "w", &n("a-orch", "PR #7 landed", "")).unwrap(),
            Filed::New(_)
        ));
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_kind_is_one_lowercase_word_and_a_title_one_line() {
        assert!(kind_ok("landed") && kind_ok("rex-upgrade") && kind_ok("spend2"));
        assert!(!kind_ok("") && !kind_ok("Landed") && !kind_ok("a b") && !kind_ok("-x"));
        let d = std::env::temp_dir().join(format!("cel-notice-bad-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        assert!(file(&d, "w", &n("a", "two\nlines", "")).is_err());
        assert!(file(
            &d,
            "w",
            &Notice {
                kind: "No",
                ..n("a", "t", "")
            }
        )
        .is_err());
        assert!(!d.join("w.jsonl").exists());
        std::fs::remove_dir_all(d).unwrap();
    }
}
