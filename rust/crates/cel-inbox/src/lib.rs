//! `cel inbox`: messages between agents that never type into a pane.
//!
//! The port of lib/inbox.sh's command (phase R2). Every subcommand's output
//! and exit status are the bash command's; the formats and locks are
//! docs/mailbox-contract.md, implemented in `cel-format`.

mod ident;
mod index;
mod mail;
mod migrate;
mod open;
mod prune;
mod read;
mod send;
mod sys;
mod watch;

use ident::Ctx;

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

/// The shell's `die`: the message on stdout, status 1.
pub(crate) fn die(s: &str) -> i32 {
    sys::out(err_line(s).as_bytes());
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
    let ctx = Ctx::new();
    let r = match sub {
        "send" => send::send(&ctx, rest),
        "read" => read::read(&ctx, rest),
        "count" => read::count(&ctx, rest),
        "watch" => watch::watch(&ctx, rest),
        "wait" => watch::wait(&ctx, rest),
        "open" => open::open(&ctx, rest),
        "resolve" => open::resolve(&ctx, rest),
        "prune" => prune::prune(&ctx, rest),
        "migrate" => migrate::migrate(&ctx, rest),
        "whoami" => {
            sys::out(format!("{}\n", ctx.me()).as_bytes());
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
    r
}
