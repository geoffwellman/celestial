//! `cel-agent`: the `cel` inside a sandbox, installed there as
//! `$CEL_ROOT/bin/cel` (docs/sandboxes.md "Inside a sandbox"). It works on
//! local files only: it opens no listener and never connects to the host.
//!
//! * `inbox read|watch|wait|count|send`: the host's own inbox code
//!   (`cel-inbox`), so the output is the host's byte for byte. The inbox is
//!   filled, and the outbox emptied, by the host's relay.
//! * `sessions note <pid> <state> <native-session>`: what the runtime hooks
//!   report, kept in `$CEL_ROOT/state/session.json` for the relay to read.
//! * `version [--json]`: the build and its mailbox protocol, which the relay
//!   checks before it relays anything.
//! * `relay-in`, `relay-ack`: the relay's own two steps inside the sandbox
//!   (cel_inbox::relay), not for the agent.

use cel_format::json::Value;
use std::path::PathBuf;

const USAGE: &str = "usage (inside a sandbox):
  cel inbox read|watch|wait|count|send ...
  cel sessions note <pid> <state> <native-session>
  cel version [--json]";

fn main() {
    // lossy, as `cel` reads its arguments
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    let code = match args.first().map(String::as_str) {
        Some("inbox") => cel_inbox::sandbox_main(&args[1..]),
        Some("sessions") => sessions(&args[1..]),
        Some("relay-in") => relay(&args[1..], true),
        Some("relay-ack") => relay(&args[1..], false),
        Some("version" | "--version") => cel_format::version::main("cel-agent", &args),
        _ => {
            eprintln!("{USAGE}");
            2
        }
    };
    std::process::exit(code);
}

/// The shell's `die`: the message on stdout, status 1.
fn die(msg: &str) -> i32 {
    println!("  \x1b[31m\u{2717}\x1b[0m {msg}");
    1
}

fn root() -> PathBuf {
    if let Some(r) = std::env::var_os("CEL_ROOT").filter(|v| !v.is_empty()) {
        return PathBuf::from(r);
    }
    // $CEL_ROOT/bin/cel
    std::env::current_exe()
        .ok()
        .and_then(|e| e.parent()?.parent().map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from("/cel"))
}

/// `cel sessions note <pid> <state> <native-session>`: the turn state a
/// runtime hook reports, written whole (a temporary file renamed over it).
fn sessions(args: &[String]) -> i32 {
    let [verb, pid, state, native] = args else {
        if args.first().map(String::as_str) == Some("note") {
            return die("sessions note: pid state native-session");
        }
        eprintln!("{USAGE}");
        return 2;
    };
    if verb != "note" {
        eprintln!("{USAGE}");
        return 2;
    }
    let Ok(pid) = pid.parse::<u32>() else {
        return 1;
    };
    if !matches!(state.as_str(), "idle" | "working" | "blocked") {
        return 1;
    }
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let mut v = Value::obj([
        ("pid", Value::Num(pid.to_string())),
        ("agent_status", Value::str(state)),
        ("ts", Value::Num(ts.to_string())),
    ]);
    if !native.is_empty() {
        v.set("agent_session", Value::str(native));
    }
    let dir = root().join("state");
    let f = dir.join("session.json");
    let tmp = dir.join(format!(".session.{}.tmp", std::process::id()));
    let res = std::fs::create_dir_all(&dir)
        .and_then(|_| std::fs::write(&tmp, format!("{}\n", v.compact())))
        .and_then(|_| std::fs::rename(&tmp, &f));
    if res.is_err() {
        let _ = std::fs::remove_file(&tmp);
        return 1;
    }
    0
}

/// `relay-in --dir D --ws W <batch-file>` (mail coming down: the batch is
/// taken in, then removed) or `relay-ack --dir D --ws W --upto ID` (the
/// outbox up to ID has reached the host). One JSON object on stdout.
fn relay(args: &[String], incoming: bool) -> i32 {
    let (mut dir, mut ws, mut upto, mut file) = (None, None, None, None);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--dir" => dir = it.next(),
            "--ws" => ws = it.next(),
            "--upto" if !incoming => upto = it.next(),
            f if incoming && !f.starts_with('-') && file.is_none() => file = Some(a),
            _ => {
                eprintln!("cel-agent relay: unexpected argument {a:?}");
                return 2;
            }
        }
    }
    let (Some(dir), Some(ws)) = (dir, ws) else {
        eprintln!("cel-agent relay: --dir and --ws are required");
        return 2;
    };
    let dir = PathBuf::from(dir);
    let res = if incoming {
        let Some(file) = file else {
            eprintln!("cel-agent relay-in: a batch file is required");
            return 2;
        };
        std::fs::read(file)
            .map_err(|e| format!("{file}: {e}"))
            .and_then(|b| cel_inbox::relay::accept(&dir, ws, &b))
            .map(|n| {
                let _ = std::fs::remove_file(file);
                format!("{{\"appended\":{n}}}")
            })
    } else {
        let Some(upto) = upto else {
            eprintln!("cel-agent relay-ack: --upto is required");
            return 2;
        };
        cel_inbox::relay::ack(&dir, ws, upto).map(|n| format!("{{\"cut\":{n}}}"))
    };
    match res {
        Ok(s) => {
            println!("{s}");
            0
        }
        Err(e) => {
            eprintln!("cel-agent relay: {e}");
            1
        }
    }
}
