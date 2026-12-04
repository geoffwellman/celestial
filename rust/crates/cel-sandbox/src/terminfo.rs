//! THE HOST TERMINAL IN A SANDBOX. The image knows the common terminals
//! only; a host terminal such as Rex's (`xterm-rex`) has no entry there, and
//! tmux refuses to attach ("missing or unsuitable terminal"). So the host's
//! description of `$TERM` (`infocmp -x`) is put into the sandbox and compiled
//! there (`tic -x`) into [`DIR`], which tmux and the runtime are pointed at
//! (`TERMINFO`). Where that cannot be done, the terminal is [`FALLBACK`]
//! inside, and that is said.

use std::time::Duration;

use crate::provider::Any;

/// Where the compiled entries go, under `$CEL_ROOT` (`/cel`).
pub const DIR: &str = "/cel/state/terminfo";
/// The terminal a sandbox is told it has when the host's cannot be given.
pub const FALLBACK: &str = "xterm-256color";

/// What became of the host's terminal in the sandbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Term {
    /// No terminal to give (`TERM` unset or `dumb`).
    None,
    /// Its entry is compiled under [`DIR`].
    Installed(String),
    /// It could not be given, and why: [`FALLBACK`] stands in.
    Fallback(String, String),
}

/// A terminal name tic and a shell may take as it is.
fn name_ok(t: &str) -> bool {
    !t.is_empty()
        && !t.starts_with('-')
        && t.len() <= 128
        && t.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-._+".contains(&b))
}

/// Compiles the host's `$TERM` into the sandbox's [`DIR`], and checks that it
/// resolves there.
pub async fn install(p: &Any, pid: &str) -> Term {
    let term = std::env::var("TERM").unwrap_or_default();
    if term.is_empty() || term == "dumb" {
        return Term::None;
    }
    let fallback = |why: String| Term::Fallback(term.clone(), why);
    if !name_ok(&term) {
        return fallback("not a terminal name".into());
    }
    let src = match tokio::process::Command::new("infocmp")
        .args(["-x", &term])
        .stdin(std::process::Stdio::null())
        .output()
        .await
    {
        Ok(o) if o.status.success() && !o.stdout.is_empty() => o.stdout,
        Ok(o) => {
            return fallback(format!(
                "this host has no terminfo entry for it ({})",
                String::from_utf8_lossy(&o.stderr).trim()
            ))
        }
        Err(e) => return fallback(format!("no infocmp on this host ({e})")),
    };
    if let Err(e) = p.put(pid, &format!("{DIR}.src"), &src, 0o644).await {
        return fallback(format!("its description could not be put in ({e})"));
    }
    // Paths from $CEL_ROOT, which is /cel in every sandbox.
    let script = r#"d="${CEL_ROOT:-/cel}/state"; mkdir -p "$d/terminfo" && tic -x -o "$d/terminfo" "$d/terminfo.src" 2>&1 && TERMINFO="$d/terminfo" infocmp -x "$1" >/dev/null"#;
    let argv: Vec<String> = ["sh", "-c", script, "sh", term.as_str()]
        .iter()
        .map(|s| s.to_string())
        .collect();
    match p.exec(pid, &argv, "/cel", Duration::from_secs(60)).await {
        Ok(o) if o.exit == 0 => Term::Installed(term),
        Ok(o) => fallback(format!(
            "tic could not compile it in the sandbox ({})",
            format!("{} {}", o.stdout, o.stderr).trim()
        )),
        Err(e) => fallback(format!("tic could not be run in the sandbox ({e})")),
    }
}

/// `argv` run with the terminal it was given: TERMINFO at [`DIR`], or TERM
/// set to [`FALLBACK`].
pub fn wrap(argv: &[String], t: &Term) -> Vec<String> {
    let set = match t {
        Term::None => return argv.to_vec(),
        Term::Installed(_) => {
            r#"TERMINFO="${CEL_ROOT:-/cel}/state/terminfo" exec "$@""#.to_string()
        }
        Term::Fallback(..) => format!(r#"TERM={FALLBACK} exec "$@""#),
    };
    let mut out: Vec<String> = vec!["sh".into(), "-c".into(), set, "sh".into()];
    out.extend(argv.iter().cloned());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_plain_terminal_name_is_taken() {
        for ok in ["xterm-rex", "xterm-256color", "screen.xterm-new", "rxvt+x"] {
            assert!(name_ok(ok), "{ok}");
        }
        for bad in ["", "-x", "a b", "x;y", "x/y", "$(id)"] {
            assert!(!name_ok(bad), "{bad}");
        }
    }

    #[test]
    fn the_command_runs_with_the_terminal_it_was_given() {
        let argv: Vec<String> = ["tmux", "attach-session", "-t", "agent"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        assert_eq!(wrap(&argv, &Term::None), argv);
        let w = wrap(&argv, &Term::Installed("xterm-rex".into()));
        assert_eq!(&w[..2], ["sh", "-c"]);
        assert!(w[2].starts_with(r#"TERMINFO="${CEL_ROOT:-/cel}/state/terminfo" exec"#));
        assert_eq!(&w[3..], ["sh", "tmux", "attach-session", "-t", "agent"]);
        let w = wrap(&argv, &Term::Fallback("x".into(), "why".into()));
        assert!(w[2].starts_with("TERM=xterm-256color exec"));
        assert_eq!(&w[4..], &argv[..]);
    }
}
