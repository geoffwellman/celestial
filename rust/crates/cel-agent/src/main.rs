//! `cel-agent`: the `cel` inside a sandbox, installed there as
//! `$CEL_ROOT/bin/cel` (docs/sandboxes.md "Inside a sandbox"). It works on
//! local files, and never connects to the host: the host connects to it.
//!
//! * `inbox read|watch|wait|count|send`: the host's own inbox code
//!   (`cel-inbox`), so the output is the host's byte for byte. The inbox is
//!   filled, and the outbox emptied, by the host's relay.
//! * `agent note <pid> <state> <native-session>` (or its old name, `sessions
//!   note`): what the runtime hooks
//!   report, kept in `$CEL_ROOT/state/session.json` for the relay to read.
//! * `agent wake <pid> <watching|deaf|off>` (or `sessions wake`): the in-sandbox inbox wake's
//!   own state, kept in `$CEL_ROOT/state/wake.json` for the relay to bring
//!   up, so the host's steward can tell a live wake from a missing one.
//! * `hooks write <runtime>`: the runtime's in-sandbox hooks, written under
//!   `$CEL_ROOT/state/hooks/` from the copies built into this binary (the
//!   host's own tools/hooks files, byte for byte), and the runtime arguments
//!   that load them, as JSON, paths relative to `$CEL_ROOT`. Host hooks never
//!   go into a sandbox; these are the sandbox's.
//! * `version [--json]`: the build, its mailbox protocol and its model relay
//!   protocol, which the host checks before it relays anything.
//! * `relay-in`, `relay-ack`: the mail relay's own two steps inside the
//!   sandbox (cel_inbox::relay), not for the agent.
//! * `relay`: the sandbox's end of the model link, run by the host over its
//!   own session (docs/sandboxes.md "Model access"): it listens on
//!   127.0.0.1:8318 (`CEL_RELAY_LISTEN`) and carries each connection made
//!   there to the host over its stdin and stdout (cel-mux). It ends when
//!   stdin ends. Its own words go to stderr only.

use cel_format::json::Value;
use std::path::PathBuf;

const USAGE: &str = "usage (inside a sandbox):
  cel inbox read|watch|wait|count|send ...
  cel agent note <pid> <state> <native-session> [error message]
  cel agent wake <pid> <watching|deaf|off>
  cel hooks write <runtime>
  cel version [--json]";

fn main() {
    // lossy, as `cel` reads its arguments
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    // mail is kept as files (docs/mailbox-contract.md)
    cel_format::mailboxes::keep(cel_format::mailboxes::Files::open);
    let code = match args.first().map(String::as_str) {
        Some("inbox") => cel_inbox::sandbox_main(&args[1..]),
        Some("agent" | "sessions") => sessions(&args[1..]),
        Some("hooks") => hooks(&args[1..]),
        Some("relay") => model_relay(&args[1..]),
        Some("relay-in") => mail_relay(&args[1..], true),
        Some("relay-ack") => mail_relay(&args[1..], false),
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

/// The in-sandbox hooks of each runtime: (file under `state/hooks/`, its
/// text), and the runtime arguments that load them.
type Hooks = (
    &'static [(&'static str, &'static str)],
    &'static [&'static str],
);

/// pi's inbox extension is the host's own file. Its sibling
/// `reviewer-retirement.mjs` is host-only (a reviewer's retirement through
/// its Rex receipt): in a sandbox it is this, which never starts one.
const PI_HOOKS: Hooks = (
    &[
        (
            "inbox.omp.ts",
            include_str!("../../../../tools/hooks/inbox.omp.ts"),
        ),
        (
            "reviewer-retirement.mjs",
            "// cel-agent: a reviewer's retirement is host-only; a sandbox has none.\nexport function startReviewerRetirement() { return null; }\n",
        ),
    ],
    &["--extension", "state/hooks/inbox.omp.ts"],
);

/// claude's three inbox hooks are the host's own files, registered by a
/// settings file of the sandbox's own: SessionStart reports the turn state
/// and keeps the idle watcher (it wakes claude through its native peer
/// socket, never its terminal), UserPromptSubmit drains the mail into the
/// turn, and Stop holds the turn for mail that came in during it. The
/// watcher and the state reports run in claude-idle-mail.py's sandbox mode.
const CLAUDE_HOOKS: Hooks = (
    &[
        (
            "claude-idle-mail.py",
            include_str!("../../../../tools/hooks/claude-idle-mail.py"),
        ),
        (
            "inbox-drain.sh",
            include_str!("../../../../tools/hooks/inbox-drain.sh"),
        ),
        (
            "inbox-stop.sh",
            include_str!("../../../../tools/hooks/inbox-stop.sh"),
        ),
        ("claude-settings.json", CLAUDE_SETTINGS),
    ],
    &["--settings", "state/hooks/claude-settings.json"],
);

const CLAUDE_SETTINGS: &str = concat!(
    r#"{"hooks":{"#,
    r#""SessionStart":[{"hooks":[{"type":"command","command":"python3 \"$CEL_ROOT/state/hooks/claude-idle-mail.py\" sandbox SessionStart","async":true}]}],"#,
    r#""UserPromptSubmit":[{"hooks":[{"type":"command","command":"bash \"$CEL_ROOT/state/hooks/inbox-drain.sh\"","timeout":10},"#,
    r#"{"type":"command","command":"python3 \"$CEL_ROOT/state/hooks/claude-idle-mail.py\" sandbox UserPromptSubmit","async":true}]}],"#,
    r#""Stop":[{"hooks":[{"type":"command","command":"bash \"$CEL_ROOT/state/hooks/inbox-stop.sh\"","timeout":10}]}]"#,
    "}}\n"
);

fn runtime_hooks(rt: &str) -> Option<Hooks> {
    match rt {
        "pi" => Some(PI_HOOKS),
        "claude" => Some(CLAUDE_HOOKS),
        _ => None,
    }
}

/// `cel hooks write <runtime>`: the files, then `{"runtime","args"}`.
fn hooks(args: &[String]) -> i32 {
    let [verb, rt] = args else {
        eprintln!("{USAGE}");
        return 2;
    };
    if verb != "write" {
        eprintln!("{USAGE}");
        return 2;
    }
    // A runtime with none gets no arguments: it reads its mail when it takes
    // a turn.
    let (files, argv) = runtime_hooks(rt).unwrap_or((&[], &[]));
    let dir = root().join("state/hooks");
    if let Err(e) = std::fs::create_dir_all(&dir) {
        return die(&format!("hooks write: {}: {e}", dir.display()));
    }
    for (name, text) in files {
        if let Err(e) = write_whole(&dir.join(name), text.as_bytes()) {
            return die(&format!("hooks write: {name}: {e}"));
        }
    }
    let v = Value::obj([
        ("runtime", Value::str(rt.as_str())),
        (
            "args",
            Value::Arr(argv.iter().map(|a| Value::str(*a)).collect()),
        ),
    ]);
    println!("{}", v.compact());
    0
}

/// A file written whole: a temporary file beside it, renamed over it.
fn write_whole(f: &std::path::Path, data: &[u8]) -> std::io::Result<()> {
    let tmp = f.with_extension(format!("tmp.{}", std::process::id()));
    let res = std::fs::write(&tmp, data).and_then(|_| std::fs::rename(&tmp, f));
    if res.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    res
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// `cel agent wake <pid> <watching|deaf|off>`: the inbox wake's state.
fn wake(pid: &str, state: &str) -> i32 {
    let Ok(pid) = pid.parse::<u32>() else {
        return 1;
    };
    if !matches!(state, "watching" | "deaf" | "off") {
        return 1;
    }
    let v = Value::obj([
        ("pid", Value::Num(pid.to_string())),
        ("state", Value::str(state)),
        ("ts", Value::Num(now_secs().to_string())),
    ]);
    let dir = root().join("state");
    match std::fs::create_dir_all(&dir).and_then(|_| {
        write_whole(
            &dir.join("wake.json"),
            format!("{}\n", v.compact()).as_bytes(),
        )
    }) {
        Ok(()) => 0,
        Err(_) => 1,
    }
}

/// `cel agent note <pid> <state> <native-session>`: the turn state a runtime
/// hook reports, written whole (a temporary file renamed over it). An `error`
/// turn - one that ended on an error - also takes its message:
/// `cel agent note <pid> error <native-session> <message>`.
fn sessions(args: &[String]) -> i32 {
    if let [verb, pid, state] = args {
        if verb == "wake" {
            return wake(pid, state);
        }
    }
    let (verb, pid, state, native, error) = match args {
        [verb, pid, state, native] => (verb, pid, state, native, None),
        [verb, pid, state, native, msg] => (verb, pid, state, native, Some(msg)),
        _ => {
            if args.first().map(String::as_str) == Some("note") {
                return die("agent note: pid state native-session [error message]");
            }
            if args.first().map(String::as_str) == Some("wake") {
                return die("agent wake: pid watching|deaf|off");
            }
            eprintln!("{USAGE}");
            return 2;
        }
    };
    if verb != "note" {
        eprintln!("{USAGE}");
        return 2;
    }
    let Ok(pid) = pid.parse::<u32>() else {
        return 1;
    };
    if !matches!(state.as_str(), "idle" | "working" | "blocked" | "error") {
        return 1;
    }
    // Only an error turn says what went wrong, and it must say it.
    let error = match (state.as_str(), error) {
        ("error", Some(msg)) => match error_text(msg) {
            Some(text) => Some(text),
            None => return 1,
        },
        ("error", None) => return 1,
        (_, Some(_)) => {
            eprintln!("{USAGE}");
            return 2;
        }
        (_, None) => None,
    };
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
    if let Some(text) = &error {
        v.set("agent_error", Value::str(text));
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

/// The longest error message kept, in characters; a longer one is cut.
const ERROR_MAX: usize = 300;

/// A turn's error message as kept: its words on one line, cut to
/// [`ERROR_MAX`] characters. None when it says nothing.
fn error_text(msg: &str) -> Option<String> {
    let one = msg.split_whitespace().collect::<Vec<_>>().join(" ");
    if one.is_empty() {
        return None;
    }
    Some(one.chars().take(ERROR_MAX).collect())
}

/// `relay-in --dir D --ws W <batch-file>` (mail coming down: the batch is
/// taken in, then removed) or `relay-ack --dir D --ws W --upto ID` (the
/// outbox up to ID has reached the host). One JSON object on stdout.
fn mail_relay(args: &[String], incoming: bool) -> i32 {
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

/// Where `relay` listens: where the sandbox's model.env points.
const RELAY_LISTEN: &str = "127.0.0.1:8318";

/// `relay`: listens, then carries each connection over stdin and stdout
/// until the host's end goes. Exit 0 when stdin ended, 1 on anything else.
fn model_relay(args: &[String]) -> i32 {
    if !args.is_empty() {
        eprintln!("usage: cel relay (run by the host, not by hand)");
        return 2;
    }
    let addr = std::env::var("CEL_RELAY_LISTEN")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| RELAY_LISTEN.into());
    let root = match relay_root(std::env::var_os("CEL_ROOT")) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("cel relay: {e}");
            return 2;
        }
    };
    // Listening first: a relay that cannot listen never says hello, and the
    // host sees why on stderr.
    let pidfile = root.join("run/relay.pid");
    let l = match listen(&addr, &pidfile) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("cel relay: cannot listen on {addr}: {e}");
            return 1;
        }
    };
    let me = std::process::id();
    let _ = std::fs::create_dir_all(root.join("run"))
        .and_then(|_| std::fs::write(&pidfile, format!("{me}\n")));
    // Where it listens, said once: given port 0, the port the system chose
    // is known only here, and no other listener can have taken it.
    if let Ok(a) = l.local_addr() {
        eprintln!("cel relay: listening on {a}");
    }
    let rt = match tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("cel relay: {e}");
            return 1;
        }
    };
    let code = rt.block_on(async {
        let l = match l
            .set_nonblocking(true)
            .and_then(|_| tokio::net::TcpListener::from_std(l))
        {
            Ok(l) => l,
            Err(e) => {
                eprintln!("cel relay: {e}");
                return 1;
            }
        };
        let mux = cel_mux::Opener::new(tokio::io::stdin(), tokio::io::stdout());
        loop {
            tokio::select! {
                why = mux.closed() => {
                    eprintln!("cel relay: {why}");
                    return i32::from(why != cel_mux::CLOSED);
                }
                c = l.accept() => match c {
                    Ok((s, _)) => {
                        let _ = s.set_nodelay(true);
                        if let Err(e) = mux.open(s).await {
                            eprintln!("cel relay: {e}");
                        }
                    }
                    Err(e) => {
                        // Out of descriptors, say: a moment, not a spin.
                        eprintln!("cel relay: accept: {e}");
                        std::thread::sleep(std::time::Duration::from_millis(100));
                    }
                },
            }
        }
    });
    // The pidfile goes with us, unless another relay has taken it since.
    if std::fs::read_to_string(&pidfile).is_ok_and(|p| p.trim() == me.to_string()) {
        let _ = std::fs::remove_file(&pidfile);
    }
    // At once: the reader of stdin is a blocking thread nothing can cancel.
    std::process::exit(code)
}

/// Where the relay keeps its pidfile (`run/relay.pid` under it): CEL_ROOT,
/// which must be absolute; unset, the sandbox's own `/cel`. Never anywhere
/// relative to the working directory.
fn relay_root(v: Option<std::ffi::OsString>) -> Result<PathBuf, String> {
    match v.filter(|v| !v.is_empty()) {
        None => Ok(PathBuf::from("/cel")),
        Some(v) if std::path::Path::new(&v).is_absolute() => Ok(PathBuf::from(v)),
        Some(v) => Err(format!(
            "CEL_ROOT must be an absolute path, not {:?}",
            v.to_string_lossy()
        )),
    }
}

/// Binds `addr`, retrying for `CEL_RELAY_BIND_SECS` (10) while it is in use.
/// A relay of ours left behind holding it (its pid in `pidfile`, its command
/// line `cel relay`) is asked to go first; anything else is never touched.
fn listen(addr: &str, pidfile: &std::path::Path) -> std::io::Result<std::net::TcpListener> {
    let secs = std::env::var("CEL_RELAY_BIND_SECS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(10);
    let until = std::time::Instant::now() + std::time::Duration::from_secs(secs);
    let mut asked = false;
    loop {
        match std::net::TcpListener::bind(addr) {
            Ok(l) => return Ok(l),
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                if !asked {
                    asked = true;
                    stop_stale(pidfile);
                }
                if std::time::Instant::now() >= until {
                    return Err(e);
                }
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
            Err(e) => return Err(e),
        }
    }
}

/// Asks the relay named in `pidfile` to exit (SIGTERM), when that pid's
/// command line is a `cel relay` and not this process.
fn stop_stale(pidfile: &std::path::Path) {
    let Some(pid) = std::fs::read_to_string(pidfile)
        .ok()
        .and_then(|p| p.trim().parse::<i32>().ok())
        .filter(|&p| p > 1 && p as u32 != std::process::id())
    else {
        return;
    };
    let cmdline = std::fs::read(format!("/proc/{pid}/cmdline")).unwrap_or_default();
    let argv: Vec<&[u8]> = cmdline.split(|&b| b == 0).collect();
    let prog = argv
        .first()
        .and_then(|a| a.rsplit(|&b| b == b'/').next())
        .unwrap_or_default();
    let ours = matches!(prog, b"cel" | b"cel-agent") && argv.get(1) == Some(&&b"relay"[..]);
    if !ours {
        eprintln!(
            "cel relay: pid {pid} in {} is not a relay of ours: not touching it",
            pidfile.display()
        );
        return;
    }
    extern "C" {
        fn kill(pid: i32, sig: i32) -> i32;
    }
    // SAFETY: kill only sends a signal; 15 is SIGTERM.
    if unsafe { kill(pid, 15) } == 0 {
        eprintln!("cel relay: asked the previous relay (pid {pid}) to exit");
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_relay_keeps_its_pidfile_under_an_absolute_root_only() {
        use std::path::PathBuf;
        // Unset: the sandbox's own /cel, never the working directory.
        assert_eq!(super::relay_root(None).unwrap(), PathBuf::from("/cel"));
        assert_eq!(
            super::relay_root(Some("".into())).unwrap(),
            PathBuf::from("/cel")
        );
        assert_eq!(
            super::relay_root(Some("/x/cel".into())).unwrap(),
            PathBuf::from("/x/cel")
        );
        let e = super::relay_root(Some("cel".into())).unwrap_err();
        assert!(e.contains("absolute"), "{e}");
    }

    #[test]
    fn an_error_turn_keeps_its_message_on_one_line_and_cut_to_the_limit() {
        use super::{error_text, ERROR_MAX};
        assert_eq!(
            error_text("  Connection\n\terror.  ").as_deref(),
            Some("Connection error.")
        );
        assert_eq!(error_text(" \n\t "), None);
        let long = "x".repeat(ERROR_MAX + 50);
        assert_eq!(error_text(&long).unwrap().chars().count(), ERROR_MAX);
    }

    #[test]
    fn the_version_names_the_relay_protocol_cel_mux_speaks() {
        assert_eq!(cel_format::build::MODEL_RELAY_PROTOCOL, cel_mux::PROTOCOL);
        assert_eq!(
            cel_mux::MAGIC,
            format!("CELMUX{}\n", cel_mux::PROTOCOL).as_bytes()
        );
    }

    #[test]
    fn claudes_settings_are_json_and_name_only_hooks_cel_agent_writes() {
        let (files, args) = super::runtime_hooks("claude").unwrap();
        let v =
            cel_format::json::parse(super::CLAUDE_SETTINGS).expect("claude-settings.json is JSON");
        let names: Vec<&str> = files.iter().map(|(n, _)| *n).collect();
        assert_eq!(args, ["--settings", "state/hooks/claude-settings.json"]);
        assert!(names.contains(&"claude-settings.json"));
        for ev in ["SessionStart", "UserPromptSubmit", "Stop"] {
            assert!(v.get("hooks").and_then(|h| h.get(ev)).is_some(), "{ev}");
        }
        // Each command names one of the files written beside it, never a host hook.
        assert!(!super::CLAUDE_SETTINGS.contains("tools/hooks"));
        for part in super::CLAUDE_SETTINGS
            .split("$CEL_ROOT/state/hooks/")
            .skip(1)
        {
            let file = part.split('\\').next().unwrap();
            assert!(names.contains(&file), "{file}");
        }
    }
}
