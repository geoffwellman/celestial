//! `cel inbox notice` (also `cel decide notice`): a ROUTINE NOTICE for the
//! owner - a PR landed, a branch rebased, a server restarted, spend passed a
//! step. It is a `cel decide` record (`kind: decision`, `to: owner`, a
//! title) carrying `routine: true` and `notice: <kind>`, with no options:
//! the owner is told, never asked to choose. Every reader that counts what
//! needs him skips it; he closes it with `cel decide drop` ("already done",
//! "no longer needed"), and the Focus Flow bridge does not mirror it.
//!
//! ONE RECORD PER NOTICE, as `cel decide ask` keeps one per question: a
//! notice from the same asker with the same title as an open NOTICE is an
//! `update` of it, under `<ws>.decide.lock` then the mailbox lock. The shape
//! is decide's (lib/decide.sh `_decide_ask_write`).
//!
//! A NOTICE NEVER HIDES A QUESTION. One under the title of an open question
//! is refused - the asker withdraws the question first (`cel decide
//! withdraw`, which tells the owner why) - so no card is folded away or
//! taken out of Focus Flow behind his back. The kinds are a fixed list
//! ([`KINDS`]): a blocker cannot ride as a notice. And the sender is never a
//! flag: it is who the caller is (`cel inbox whoami`), or the steward when
//! the process runs in the steward's own unit (`cel-steward.service`);
//! `cel sandbox` files its spend notices in-process ([`file`]).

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

/// The kinds a notice may be: what this plane files (`restart` - the
/// steward, after a Rex restart that brought every agent back; `spend` -
/// cel sandbox, at each USD 50 step) and what agents report (`landed`,
/// `rebased`). Anything else - blocked, down, ceiling, escalation - needs a
/// person and is a question or root mail, never a notice.
pub const KINDS: &[&str] = &["landed", "rebased", "restart", "spend"];

pub fn kind_ok(k: &str) -> bool {
    KINDS.contains(&k)
}

/// Files the notice in `<dir>/<ws>.jsonl`. Err is the reason, for stderr.
pub fn file(dir: &Path, ws: &str, n: &Notice) -> Result<Filed, String> {
    if !kind_ok(n.kind) {
        return Err(format!(
            "a notice is one of {} - got '{}'; anything that needs a person is a question (cel decide ask) or root mail",
            KINDS.join(", "),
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
    let open = match open_ref(&scan, n.asker, n.title) {
        Some((r, false)) => {
            return Err(format!(
                "'{}' is open as a question ({r}) - a notice never replaces a question; withdraw it first (cel decide withdraw {r} --why <text>)",
                n.title
            ))
        }
        o => o.map(|(r, _)| r),
    };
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
/// record per question"; a re-ask never changes a title, so the original
/// record's is the current one), and whether it reads as a routine notice
/// now - its latest version (a re-ask's `update`) says.
fn open_ref(s: &Scan, asker: &str, title: &str) -> Option<(String, bool)> {
    let done: Vec<&Value> = s
        .entries
        .iter()
        .filter(|e| e.value.get_str("kind") == Some("resolution"))
        .filter_map(|e| e.value.get("ref"))
        .collect();
    let d = s
        .entries
        .iter()
        .map(|e| &e.value)
        .filter(|m| m.get_str("kind") == Some("decision") && m.get_str("to") == Some("owner"))
        .filter(|m| m.get_str("asker") == Some(asker) && m.get_str("title") == Some(title))
        .find(|m| !done.iter().any(|d| Some(*d) == m.get("id")))?;
    let id = d.get("id")?;
    let latest = s
        .entries
        .iter()
        .map(|e| &e.value)
        .rev()
        .find(|m| {
            m.get_str("kind") == Some("update")
                && m.get("ref") == Some(id)
                && m.get("title").is_some()
        })
        .unwrap_or(d);
    Some((
        id.interp(),
        latest.get("routine") == Some(&Value::Bool(true)),
    ))
}

/// The fixed system sender this process is, proven by where it runs and
/// never by a flag: the steward's tick runs in its own unit,
/// `cel-steward.service`. Under the suite alone (CEL_TESTING, below
/// tests/run.sh), CEL_NOTICE_CGROUP stands in for /proc/self/cgroup.
fn system_sender() -> Option<&'static str> {
    let seam = (std::env::var_os("CEL_TESTING").is_some() && under_suite())
        .then(|| std::env::var("CEL_NOTICE_CGROUP").ok())
        .flatten()
        .map(|c| format!("0::{c}\n"));
    let text = seam.or_else(|| std::fs::read_to_string("/proc/self/cgroup").ok())?;
    steward_cgroup(&text).then_some("steward")
}

fn steward_cgroup(text: &str) -> bool {
    text.lines()
        .filter_map(|l| l.splitn(3, ':').nth(2))
        .any(|p| p.rsplit('/').next() == Some("cel-steward.service"))
}

/// Does this process descend from `bash …/tests/run.sh`? Reads /proc only.
fn under_suite() -> bool {
    let mut pid = std::process::id();
    for _ in 0..64 {
        let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else {
            return false;
        };
        let ppid = stat
            .rfind(')')
            .and_then(|i| stat[i + 1..].split_whitespace().nth(1))
            .and_then(|p| p.parse::<u32>().ok());
        let Some(ppid) = ppid.filter(|p| *p > 1) else {
            return false;
        };
        pid = ppid;
        let Ok(raw) = std::fs::read(format!("/proc/{pid}/cmdline")) else {
            continue;
        };
        let argv: Vec<&[u8]> = raw.split(|b| *b == 0).collect();
        if argv.len() >= 2 && argv[0].ends_with(b"bash") && argv[1].ends_with(b"tests/run.sh") {
            return true;
        }
    }
    false
}

pub(crate) fn notice(ctx: &Ctx, args: &[String]) -> i32 {
    const USAGE: &str = "usage: cel inbox notice <landed|rebased|restart|spend> --title <one line> [--happened <text>] [--group-key <key>] [--workspace w]";
    let Some((kind, rest)) = args.split_first() else {
        return die(USAGE);
    };
    let mut a = Args::new("notice", rest);
    let (mut title, mut happened, mut gkey, mut ws) = ("", "", "", "");
    loop {
        match a.next() {
            Arg::End => break,
            Arg::Flag(f @ ("--title" | "--happened" | "--group-key" | "--workspace")) => {
                let v = match a.value(f) {
                    Ok(v) => v,
                    Err(rc) => return rc,
                };
                match f {
                    "--title" => title = v,
                    "--happened" => happened = v,
                    "--group-key" => gkey = v,
                    _ => ws = v,
                }
            }
            Arg::Flag(f @ ("--from" | "--by")) => {
                return die(&format!(
                    "cel inbox notice: {f} is not an option - the sender is who you are (cel inbox whoami), or the steward in its own unit"
                ))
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
    let from = system_sender().unwrap_or_else(|| ctx.me()).to_string();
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
    fn a_notice_never_updates_an_open_question() {
        let d = std::env::temp_dir().join(format!("cel-notice-q-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(
            d.join("w.jsonl"),
            "{\"id\":\"1\",\"kind\":\"decision\",\"to\":\"owner\",\"asker\":\"a-orch\",\"title\":\"ship it?\",\"options\":[{\"label\":\"yes\"}]}\n",
        )
        .unwrap();
        let before = std::fs::read_to_string(d.join("w.jsonl")).unwrap();
        let e = file(&d, "w", &n("a-orch", "ship it?", "")).unwrap_err();
        assert!(
            e.contains("open as a question (1)") && e.contains("cel decide withdraw 1"),
            "{e}"
        );
        assert_eq!(std::fs::read_to_string(d.join("w.jsonl")).unwrap(), before);
        // a question re-asked from a notice is a question again: refused too
        std::fs::write(
            d.join("w.jsonl"),
            format!("{before}{{\"id\":\"2\",\"kind\":\"update\",\"ref\":\"1\",\"to\":\"owner\",\"title\":\"ship it?\",\"routine\":true}}\n{{\"id\":\"3\",\"kind\":\"update\",\"ref\":\"1\",\"to\":\"owner\",\"title\":\"ship it?\"}}\n"),
        )
        .unwrap();
        assert!(file(&d, "w", &n("a-orch", "ship it?", "")).is_err());
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn only_the_listed_kinds_and_a_one_line_title() {
        for k in KINDS {
            assert!(kind_ok(k));
        }
        for k in [
            "",
            "blocked",
            "down",
            "ceiling",
            "escalation",
            "Landed",
            "landed ",
        ] {
            assert!(!kind_ok(k), "{k}");
        }
        let d = std::env::temp_dir().join(format!("cel-notice-bad-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        assert!(file(&d, "w", &n("a", "two\nlines", "")).is_err());
        assert!(file(
            &d,
            "w",
            &Notice {
                kind: "blocked",
                ..n("a", "t", "")
            }
        )
        .is_err());
        assert!(!d.join("w.jsonl").exists());
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn the_steward_is_known_by_its_unit_never_its_name() {
        assert!(steward_cgroup(
            "0::/user.slice/user-1000.slice/user@1000.service/app.slice/cel-steward.service\n"
        ));
        for c in [
            "0::/user.slice/user@1000.service/cel.slice/cel-agents.slice/cel-agent-steward-1.scope\n",
            "0::/user.slice/user@1000.service/cel-steward-failed.service\n",
            "0::/cel-steward.service/../x\n",
        ] {
            assert!(!steward_cgroup(c), "{c}");
        }
    }
}
