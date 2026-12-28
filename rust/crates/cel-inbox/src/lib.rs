//! `cel inbox`: messages between agents that never type into a pane.
//!
//! The bash command's port (phase R2): every subcommand's output and exit
//! status are the bash command's; the formats and locks are
//! docs/mailbox-contract.md, implemented in `cel-format`. Bash libraries
//! reach it through `cmd_inbox` (lib/rt.sh); there is no bash mailbox code.
//!
//! The same code runs inside a sandbox as `cel-agent`'s inbox
//! ([`sandbox_main`]), and the host's sandbox relay appends with it
//! ([`send::append`], [`relay`]). It depends on `cel-format` alone, so it
//! stays inside `cel-agent`'s dependency fence (rust/deny-deps.toml).

mod ident;
mod list;
mod look;
mod mail;
mod migrate;
pub mod notice;
mod open;
mod prune;
mod read;
pub mod relay;
pub mod send;
mod strays;
mod sys;
mod watch;

pub use ident::alias_norm;
use ident::Ctx;
pub use ident::SENT_BY_CEL;
// Who is alive to read a mailbox (the steward's root-mail step), and the
// workspace a folder names (the run engine's mailbox reads).
pub use ident::{reader_of, registry_file, workspace_at};
// For ported jobs that mailed through `cmd_inbox` (the steward): the same
// records under the same locks, called in-process.
pub use ident::pwd;
// "Under this checkout's own suite": the one test, for every test seam.
pub use ident::under_suite;
pub use mail::corrupt_report;
pub use mail::jq_cmp;
pub use open::{resolve_id, Refused};

/// For the steward: what `count --json` lists, said quietly - the unread
/// records, None when the mailbox does not parse (nothing said about it).
pub fn unread_quiet(ws: &str, who: &str) -> Option<Vec<cel_format::json::Value>> {
    match mail::unread_rows(&Ctx::new(), ws, who) {
        Ok(None) => Some(Vec::new()),
        Ok(Some((_, Some(_)))) => None,
        Ok(Some((rows, None))) => Some(rows),
        // A refusal says nothing here: the steward's own read says why.
        Err(_) => None,
    }
}

/// For the steward: `cel inbox open --for <who> --workspace <ws> --json
/// 2>/dev/null` - the open items, each with its count and last_ts; nothing
/// for a mailbox that does not parse, or a read this process may not make.
pub fn open_quiet(ws: &str, who: &str) -> Vec<cel_format::json::Value> {
    let ctx = Ctx::new();
    let who = alias_norm(who);
    if ctx.for_refused("open", &who).is_some() {
        return Vec::new();
    }
    match ctx.mail.look(&ctx.ws(ws)) {
        Ok(Some(s)) if s.corrupt.is_none() => open::open_items(&s, &who),
        _ => Vec::new(),
    }
}

/// The mailbox of the agent this process is (on the host), by the rule an
/// agent reads only its own mail by: None for a person's shell or a
/// service. `cel pipeline key` gives a step's key by it.
pub fn agent_mailbox() -> Option<String> {
    Ctx::new().agent_mailbox()
}

const USAGE: &str = include_str!("usage.txt");

pub(crate) fn ok_line(s: &str) -> String {
    format!("  \x1b[32m\u{2713}\x1b[0m {s}\n")
}
pub(crate) fn warn_line(s: &str) -> String {
    format!("  \x1b[33m!\x1b[0m {s}\n")
}
pub(crate) fn err_line(s: &str) -> String {
    format!("  \x1b[31m\u{2717}\x1b[0m {s}\n")
}

/// The shell's `die`: the message on stdout, status 1. A refusal about a workspace, a product
/// or a repo goes to stderr instead (`die_err`).
pub(crate) fn die(s: &str) -> i32 {
    sys::out(err_line(s).as_bytes());
    1
}

/// The shell's `die_err`: the refusal on stderr, status 1. A caller that reads stdout as the
/// answer (a hook's count, a dashboard's JSON) must never find a refusal there.
pub(crate) fn die_err(s: &str) -> i32 {
    sys::err(err_line(s).as_bytes());
    1
}

/// The flags of one subcommand, parsed the way the shell loop parses them.
pub(crate) struct Args<'a> {
    sub: &'a str,
    rest: std::slice::Iter<'a, String>,
}

pub(crate) enum Arg<'a> {
    Flag(&'a str),
    End,
}

impl<'a> Args<'a> {
    pub fn new(sub: &'a str, args: &'a [String]) -> Self {
        Args {
            sub,
            rest: args.iter(),
        }
    }

    pub fn next(&mut self) -> Arg<'a> {
        match self.rest.next() {
            Some(a) => Arg::Flag(a.as_str()),
            None => Arg::End,
        }
    }

    /// The value after `flag`; a missing one ends the command as the
    /// shell's `set -u` did, with status 1.
    pub fn value(&mut self, flag: &str) -> Result<&'a str, i32> {
        match self.rest.next() {
            Some(v) => Ok(v.as_str()),
            None => Err(die(&format!(
                "cel inbox {}: {flag} needs a value",
                self.sub
            ))),
        }
    }

    pub fn unknown(&self, a: &str) -> i32 {
        die(&format!("cel inbox {}: unknown argument '{a}'", self.sub))
    }
}

/// `cel inbox <sub> ...`; returns the exit status.
pub fn main(args: &[String]) -> i32 {
    let (sub, rest) = match args.split_first() {
        Some((s, r)) => (s.as_str(), r),
        None => ("help", &[][..]),
    };
    if matches!(sub, "send" | "append" | "read" | "count") {
        if let Some(e) = ident::leftover_inbox_dir(sub) {
            return die(&e);
        }
    }
    let ctx = Ctx::new();
    let r = match sub {
        "send" => send::send(&ctx, rest),
        "append" => send::append_records(&ctx, rest),
        "path" => look::path(&ctx, rest),
        "mail" => look::mail(&ctx, rest),
        "read" => read::read(&ctx, rest),
        "count" => read::count(&ctx, rest),
        "watch" => watch::watch(&ctx, rest),
        "wait" => watch::wait(&ctx, rest),
        "notice" => notice::notice(&ctx, rest),
        "open" => open::open(&ctx, rest),
        "resolve" => open::resolve(&ctx, rest),
        "prune" => prune::prune(&ctx, rest),
        "migrate" => migrate::migrate(&ctx, rest),
        "export" => list::export(&ctx, rest),
        "cursors" => list::cursors(&ctx, rest),
        "workspaces" => list::workspaces(&ctx, rest),
        "strays" => strays::strays(&ctx, rest),
        "whoami" => {
            match ctx.signer("whoami", "") {
                Ok(me) => sys::out(format!("{me}\n").as_bytes()),
                Err(e) => return die(&e),
            }
            0
        }
        "help" | "--help" | "-h" => {
            sys::out(USAGE.as_bytes());
            0
        }
        _ => {
            sys::out(err_line(&format!("cel inbox: unknown subcommand '{sub}'")).as_bytes());
            sys::out(USAGE.as_bytes());
            2
        }
    };
    for ws in ctx.mail.early() {
        sys::err(
            warn_line(&format!(
                "cel inbox {sub}: a change to {ws}'s mail has been under way for over 2 seconds (its writer is frozen, or the disk is not answering), so this is the mail as it was before it - a newer message may be on its way"
            ))
            .as_bytes(),
        );
    }
    r
}

/// The verbs a sandbox's `cel-agent` offers. Their output and exit status
/// are the host's (the same code); the rest need the host and are refused.
pub const SANDBOX_VERBS: &[&str] = &["read", "watch", "wait", "count", "send"];

/// `cel inbox <sub> ...` inside a sandbox (`cel-agent`): the inbox is
/// `CEL_INBOX_DIR`, filled by the host's relay, `send` writes to the outbox
/// `CEL_OUTBOX_DIR`, which the relay carries up as this agent (whatever
/// `--from` says), and the identity and workspace come from the launcher's
/// environment, never from bash.
pub fn sandbox_main(args: &[String]) -> i32 {
    let (sub, rest) = match args.split_first() {
        Some((s, r)) => (s.as_str(), r),
        None => ("help", &[][..]),
    };
    if matches!(sub, "help" | "--help" | "-h") {
        sys::out(USAGE.as_bytes());
        return 0;
    }
    if !SANDBOX_VERBS.contains(&sub) {
        sys::out(
            err_line(&format!(
                "cel inbox {sub}: not available inside a sandbox (it offers {})",
                SANDBOX_VERBS.join(", ")
            ))
            .as_bytes(),
        );
        return 2;
    }
    let ctx = match Ctx::sandbox() {
        Ok(c) => c,
        Err(e) => return die(&format!("cel inbox {sub}: {e}")),
    };
    match sub {
        "send" => send::send(&ctx, rest),
        "read" => read::read(&ctx, rest),
        "count" => read::count(&ctx, rest),
        "watch" => watch::watch(&ctx, rest),
        _ => watch::wait(&ctx, rest),
    }
}
