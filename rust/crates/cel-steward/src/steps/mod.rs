//! The native steps, each the bash step function it replaced (named in its
//! module's header), and the bridge calls they share.
//!
//! A bash helper asked through the bridge runs in the tick's one shell, as
//! `out="$(helper ...)"` inside an `if` (or `if helper ...` for [`Tick::ok`]),
//! exactly how the bash steps called them in `x="$(...)" || continue` and
//! `if ...` forms, so errexit inside the helper behaves as it did there. A
//! bridge that has died ends the step, and the tick, with its status.

use crate::{died, End, Tick};
use cel_proc::bridge::Reply;

pub(crate) mod hooks;
pub(crate) mod mail_sweep;
pub(crate) mod mem_restart;
pub(crate) mod orch;
pub(crate) mod quota;
pub(crate) mod ready;
pub(crate) mod review;
pub(crate) mod rex;
pub(crate) mod unledgered;

/// A step's early end: the bridge died (the tick ends with its status).
pub(crate) type Step<T> = Result<T, End>;

impl Tick {
    /// `out="$(argv)"`: the status and the output.
    pub(crate) fn ask(&mut self, argv: &[&str]) -> Step<Reply> {
        self.b.call(argv).map_err(|e| End::Fail(died(e)))
    }

    /// `out="$(argv 2>/dev/null)"`.
    pub(crate) fn ask_quiet(&mut self, argv: &[&str]) -> Step<Reply> {
        self.ask_quiet_env(&[], argv)
    }

    /// `out="$(NAME=VALUE... argv 2>/dev/null)"`.
    pub(crate) fn ask_quiet_env(&mut self, env: &[(&str, &str)], argv: &[&str]) -> Step<Reply> {
        self.b
            .call_quiet_env(env, argv)
            .map_err(|e| End::Fail(died(e)))
    }

    /// `out="$(argv)" || <fallback>`: the output when it succeeded.
    pub(crate) fn get(&mut self, argv: &[&str]) -> Step<Option<String>> {
        let r = self.ask(argv)?;
        Ok(r.ok().then_some(r.out))
    }

    /// `if argv; then`: whether it succeeded (its stdout is the tick's).
    pub(crate) fn ok(&mut self, argv: &[&str]) -> Step<bool> {
        self.b
            .cond(argv)
            .map(|c| c == 0)
            .map_err(|e| End::Fail(died(e)))
    }

    /// `if NAME=VALUE... argv; then`.
    pub(crate) fn ok_env(&mut self, env: &[(&str, &str)], argv: &[&str]) -> Step<bool> {
        self.b
            .cond_env(env, argv)
            .map(|c| c == 0)
            .map_err(|e| End::Fail(died(e)))
    }

    /// `for x in $(argv)`: the words of its output, whatever its status.
    pub(crate) fn words(&mut self, argv: &[&str]) -> Step<Vec<String>> {
        let r = self.ask(argv)?;
        Ok(split_words(&r.out))
    }

    /// `registry_names`, as `for ws in $(registry_names)` read it.
    pub(crate) fn registry_names(&mut self) -> Step<Vec<String>> {
        self.words(&["registry_names"])
    }

    /// `wsdir="$(registry_path "$ws")" || continue`.
    pub(crate) fn registry_path(&mut self, ws: &str) -> Step<Option<String>> {
        self.get(&["registry_path", ws])
    }
}

/// The shell's word splitting of an unquoted `$(...)` with the default IFS.
pub(crate) fn split_words(s: &str) -> Vec<String> {
    s.split([' ', '\t', '\n'])
        .filter(|w| !w.is_empty())
        .map(str::to_string)
        .collect()
}

/// `while IFS=$'\t' read -r a b ...` over `text`: one row per line, split on
/// tabs into `n` fields, the last taking the rest - with read's rule that
/// IFS whitespace (a tab) at either end of the line is dropped and runs of
/// tabs count as one separator.
pub(crate) fn tsv_rows(text: &str, n: usize) -> Vec<Vec<String>> {
    text.lines().map(|l| read_fields(l, '\t', n)).collect()
}

/// `IFS=<sep> read -r f1 ... fn <<< line` for a whitespace separator.
pub(crate) fn read_fields(line: &str, sep: char, n: usize) -> Vec<String> {
    let mut out = Vec::with_capacity(n);
    let mut rest = line.trim_matches(sep);
    while out.len() + 1 < n {
        match rest.find(sep) {
            Some(i) => {
                out.push(rest[..i].to_string());
                rest = rest[i..].trim_start_matches(sep);
            }
            None => {
                out.push(rest.to_string());
                rest = "";
                break;
            }
        }
    }
    if out.len() < n {
        out.push(rest.to_string());
    }
    while out.len() < n {
        out.push(String::new());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn read_splits_like_bash() {
        assert_eq!(read_fields("a\tb\tc d\te", '\t', 3), ["a", "b", "c d\te"]);
        assert_eq!(read_fields("\ta\t\tb\t", '\t', 3), ["a", "b", ""]);
        assert_eq!(read_fields("", '\t', 2), ["", ""]);
        assert_eq!(split_words(" a\nb  c "), ["a", "b", "c"]);
    }
}
