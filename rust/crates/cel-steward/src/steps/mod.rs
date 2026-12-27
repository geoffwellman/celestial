//! The native steps, each the bash step function it replaced (named in its
//! module's header), and the bridge calls they share.
//!
//! A bash helper asked through the bridge runs in the tick's one shell, as
//! `out="$(helper ...)"` inside an `if` (or `if helper ...` for [`Tick::ok`]),
//! exactly how the bash steps called them in `x="$(...)" || continue` and
//! `if ...` forms, so errexit inside the helper behaves as it did there. A
//! bridge that has died ends the step, and the tick, with its status.

use crate::{died, End, Tick};
use cel_format::json::Value;
use cel_proc::bridge::Reply;

pub(crate) mod boot;
pub(crate) mod dead;
pub(crate) mod hooks;
pub(crate) mod loops;
pub(crate) mod mail_sweep;
pub(crate) mod mailbox;
pub(crate) mod mem_restart;
pub(crate) mod memory;
pub(crate) mod old_watchers;
pub(crate) mod orch;
pub(crate) mod procs;
pub(crate) mod quota;
pub(crate) mod ready;
pub(crate) mod review;
pub(crate) mod rex;
pub(crate) mod runners;
pub(crate) mod servers;
pub(crate) mod small;
pub(crate) mod solo;
pub(crate) mod stores;
pub(crate) mod subs;
pub(crate) mod unledgered;
pub(crate) mod wsyaml;

/// A step's early end: the bridge died (the tick ends with its status).
pub(crate) type Step<T> = Result<T, End>;

/// The step's end, from its body's.
pub(crate) fn done(r: Step<()>) -> End {
    match r {
        Ok(()) => End::Ok,
        Err(e) => e,
    }
}

/// `jq -r '.k'` of a value's field: a string as it is, a missing field or
/// null as `null`, anything else as its JSON text.
pub(crate) fn raw(v: &Value, k: &str) -> String {
    v.get(k).map_or_else(|| "null".to_string(), Value::interp)
}

/// `jq -r '.k // "<or>"'`: the field unless it is missing, null or false.
pub(crate) fn raw_or(v: &Value, k: &str, or: &str) -> String {
    match v.get(k) {
        Some(x) if x.truthy() => x.interp(),
        _ => or.to_string(),
    }
}

/// The workspace readers whose answer is a function of the one file they read,
/// `<wsdir>/workspace.yaml`. Checked against lib/workspace.sh: `ws_name` (`_wsy`),
/// `ws_repo_get`, `ws_repo_prefixes`, `ws_ticket` and `ws_repo_names` read through
/// `_yqr` on that file alone, and so do the product readers `ws_product_names`,
/// `ws_product_repos` and `ws_build_mode` (its `ws_product_declared`, `ws_product_get`
/// and `ws_repo_get` are `_yqr` on it too), and nothing else: not the gitignored
/// workspace.local.yaml overlay (that is `_yqr_ws` and `_ws_effective_json`, read
/// by other readers), not the registry (the caller passes the workspace's dir),
/// and not the environment. The yaml cache converts by the file's text, so the
/// bytes are the whole key. A reader added here must read no other file.
const WS_READERS: &[&str] = &[
    "ws_name",
    "ws_repo_get",
    "ws_repo_prefixes",
    "ws_ticket",
    "ws_repo_names",
    "ws_product_names",
    "ws_product_repos",
    "ws_build_mode",
];

impl Tick {
    /// `out="$(argv)"`: the status and the output. A workspace reader asked
    /// again answers from the tick's memo while its file reads the same bytes
    /// as when it was asked: the bytes are read before and after the call, and
    /// an answer is kept only when they agree, so an edit landing during the
    /// call is never taken for the old text. Any other call, and a file that
    /// cannot be read, is asked of the bridge as it always was.
    pub(crate) fn ask(&mut self, argv: &[&str]) -> Step<Reply> {
        let file = match argv {
            [f, dir, ..] if WS_READERS.contains(f) => format!("{dir}/workspace.yaml"),
            // the registry readers read $CEL_REGISTRY alone (lib/registry.sh), so they are kept
            // by its bytes the same way; a registry that cannot be read is asked as before
            ["registry_names"] | ["registry_path", _] => {
                self.b.get("CEL_REGISTRY").map_err(|e| End::Fail(died(e)))?
            }
            _ => return self.b.call(argv).map_err(|e| End::Fail(died(e))),
        };
        let Ok(before) = std::fs::read(&file) else {
            return self.b.call(argv).map_err(|e| End::Fail(died(e)));
        };
        let key = argv.join("\x1f");
        if let Some((bytes, status, out)) = self.reads.get(&key) {
            if *bytes == before {
                return Ok(Reply {
                    status: *status,
                    out: out.clone(),
                });
            }
        }
        let r = self.b.call(argv).map_err(|e| End::Fail(died(e)))?;
        // An error, or an empty answer, is asked again: a failed read or an
        // answer not yet written must never stand for the rest of the tick.
        let same = std::fs::read(&file).ok().as_deref() == Some(before.as_slice());
        if r.ok() && !r.out.is_empty() && same {
            self.reads.insert(key, (before, r.status, r.out.clone()));
        }
        Ok(r)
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

    /// `for x in $(argv 2>/dev/null)`.
    pub(crate) fn words_quiet(&mut self, argv: &[&str]) -> Step<Vec<String>> {
        let r = self.ask_quiet(argv)?;
        Ok(split_words(&r.out))
    }

    /// `$(registry_names | head -n1)`: the box's first workspace, or empty.
    pub(crate) fn first_ws(&mut self) -> Step<String> {
        let names = self.ask(&["registry_names"])?.out;
        Ok(names.split('\n').next().unwrap_or("").to_string())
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

/// One of cel's own tab-separated rows, cell by cell: the first `n - 1` cells
/// are the text up to each tab, and the last takes the rest of the line, tabs
/// and all. An empty cell is an empty string in its place, and a row with
/// fewer than `n` cells is padded with empty strings. Every reader of a row
/// cel writes goes through this one function.
pub(crate) fn tab_cells(line: &str, n: usize) -> Vec<String> {
    let mut out: Vec<String> = line.splitn(n, '\t').map(str::to_string).collect();
    out.resize(n, String::new());
    out
}

/// [`tab_cells`] for each line of `text`.
pub(crate) fn tab_rows(text: &str, n: usize) -> Vec<Vec<String>> {
    text.lines().map(|l| tab_cells(l, n)).collect()
}

/// `IFS=' ' read -r f1 ... fn <<< line`: for rows split on blanks that
/// another program writes (`free`, `ps`). Here bash's rule is the right one:
/// runs of blanks are one separator, and those at either end are dropped.
/// Never for a row of cel's own - use [`tab_cells`], which keeps empty cells.
pub(crate) fn blank_fields(line: &str, n: usize) -> Vec<String> {
    let mut out = Vec::with_capacity(n);
    let mut rest = line.trim_matches(' ');
    while out.len() + 1 < n {
        match rest.find(' ') {
            Some(i) => {
                out.push(rest[..i].to_string());
                rest = rest[i..].trim_start_matches(' ');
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

/// Where `<p>-orch` stands (was lib/steward.sh `_steward_orch_dir`). A
/// DECLARED product has its own directory under products/; an implicit one
/// is only a repo. Identity in this plane is derived from paths, deliberately,
/// so the directory's existence is the test - one rule for every step that
/// asks, so the sweeps cannot drift apart again.
pub(crate) fn orch_dir(wsdir: &str, p: &str) -> String {
    let d = format!("{wsdir}/products/{p}");
    if std::path::Path::new(&d).is_dir() {
        d
    } else {
        format!("{wsdir}/repos/{p}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The blank split is bash's `read`: a run of blanks is one separator.
    #[test]
    fn blank_rows_split_like_bash_read() {
        assert_eq!(blank_fields("a  b c d", 3), ["a", "b", "c d"]);
        assert_eq!(blank_fields("  a b  ", 2), ["a", "b"]);
        assert_eq!(blank_fields("", 2), ["", ""]);
        assert_eq!(split_words(" a\nb  c "), ["a", "b", "c"]);
    }

    /// An empty cell of one of cel's rows keeps its place. bash's read moves
    /// the cells after it up a place instead, which is what this guards against.
    #[test]
    fn a_tab_row_keeps_its_empty_cells_in_place() {
        assert_eq!(tab_cells("a\tb\tc d\te", 3), ["a", "b", "c d\te"]);
        assert_eq!(tab_cells("\tb\tc", 3), ["", "b", "c"]);
        assert_eq!(tab_cells("a\t\tc", 3), ["a", "", "c"]);
        assert_eq!(tab_cells("a\tb\t", 3), ["a", "b", ""]);
        assert_eq!(tab_cells("a", 3), ["a", "", ""]);
        assert_eq!(tab_cells("", 2), ["", ""]);
        assert_eq!(tab_rows("\tx\n\ty\tz", 2), [["", "x"], ["", "y\tz"]]);
    }

    #[test]
    fn an_orchestrator_stands_in_its_declared_product_else_its_repo() {
        let d = std::env::temp_dir().join(format!("cel-orch-dir-{}", std::process::id()));
        std::fs::create_dir_all(d.join("products/bundle")).unwrap();
        let w = d.to_str().unwrap();
        assert_eq!(orch_dir(w, "bundle"), format!("{w}/products/bundle"));
        assert_eq!(orch_dir(w, "lone"), format!("{w}/repos/lone"));
        let _ = std::fs::remove_dir_all(&d);
    }
}
