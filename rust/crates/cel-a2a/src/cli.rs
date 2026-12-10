//! `cel a2a ...`: the owner switches the service on and mints peer tokens;
//! core answers the tasks it is mailed; the steward starts the runs the
//! tasks that name a product ask for.

use crate::person;
use crate::runs;
use crate::store::{self, Task};
use serde_json::{json, Value};
use std::io::{IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const USAGE: &str = "\
cel a2a - core as an A2A v1.0 agent, for the owner's own apps (docs/a2a.md)

The owner, from his own terminal:
  cel a2a on [--workspace w] [--port n] [--listen <tailnet-ip> | --tailnet | --loopback-only]
      switch the service on (systemd unit cel-a2a.service): loopback always, plus
      the box's tailnet address with --listen or --tailnet (tailscale ip -4); never a
      LAN or public address. --workspace names the workspace whose root mailbox
      core's tasks are mailed to (needed when more than one is registered).
  cel a2a off                   switch it off (tasks are kept)
  cel a2a peer add <name> [--raw]
      a new peer and its bearer token, printed this once and stored only as a hash.
      --raw prints the token alone on stdout, to pipe it to the peer's host.
  cel a2a peer remove <name>    its token stops working at once
Anyone:
  cel a2a status [--json]       on/off, addresses, the unit, peers, open tasks
  cel a2a peer list [--json]
  cel a2a list [--all] [--json] the open tasks (--all: every one)
  cel a2a show <task-id> [--json]
Core, answering a task it was mailed:
  cel a2a reply <task-id> \"<text>\" [--done | --needs-input [--card <decide-id>] | --failed]
      --done (the default) completes it with the text; --needs-input asks the peer
      (INPUT_REQUIRED; a text starting [INPUT_REQUIRED] means the same) - with
      --card naming a `cel decide` card filed for the same question; --failed
      ends it as failed. \"-\" reads the text from stdin. A task that names a
      product is a run: its state is the run's, and no reply takes it.
  cel a2a progress <task-id> \"<text>\"   a WORKING update the peer sees at once
The steward, each tick (or the owner):
  cel a2a start-runs            start the run each task that names a product asks
      for, of that product's pipeline in the task's workspace; one that cannot be
      started is FAILED, saying why
";

fn ok(s: &str) {
    println!("  \x1b[32m\u{2713}\x1b[0m {s}");
}
fn warn(s: &str) {
    eprintln!("  \x1b[33m!\x1b[0m {s}");
}
fn fail(s: &str) -> i32 {
    eprintln!("  \x1b[31m\u{2717}\x1b[0m {s}");
    1
}

/// `cel a2a <verb> ...`; returns the exit status.
pub fn main(args: &[String]) -> i32 {
    let (sub, rest) = match args.split_first() {
        Some((s, r)) => (s.as_str(), r),
        None => ("help", &[][..]),
    };
    let r = match sub {
        "on" => on(rest),
        "off" => off(rest),
        "status" => status(rest),
        "peer" => peer(rest),
        "reply" => reply(rest),
        "progress" => progress(rest),
        "list" => list(rest),
        "show" => show(rest),
        "start-runs" => start_runs(rest),
        "help" | "--help" | "-h" => {
            print!("{USAGE}");
            return 0;
        }
        _ => {
            eprint!("cel a2a: unknown verb '{sub}'\n\n{USAGE}");
            return 2;
        }
    };
    match r {
        Ok(()) => 0,
        Err(e) => fail(&e),
    }
}

fn value<'a>(
    it: &mut std::slice::Iter<'a, String>,
    flag: &str,
    verb: &str,
) -> Result<&'a str, String> {
    it.next()
        .map(String::as_str)
        .ok_or_else(|| format!("cel a2a {verb}: {flag} needs a value"))
}

// --- on / off / status ------------------------------------------------------

/// The registered workspaces, through lib/registry.sh; None when unreadable.
fn registry_names() -> Option<Vec<String>> {
    let root = std::env::var("CEL_ROOT").ok().filter(|v| !v.is_empty())?;
    let o = Command::new("bash")
        .arg("-c")
        .arg(". \"$1/lib/registry.sh\" && registry_names")
        .arg("cel-a2a")
        .arg(&root)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    o.status
        .success()
        .then(|| {
            String::from_utf8_lossy(&o.stdout)
                .lines()
                .filter(|l| !l.is_empty())
                .map(str::to_string)
                .collect::<Vec<_>>()
        })
        .filter(|v| !v.is_empty())
}

/// Installs, starts, restarts or stops the unit as the config says - the one
/// place that does it is lib/install.sh (setup_a2a_unit), as `cel update` runs it.
fn reconcile_unit(restart: bool) {
    let Some(root) = std::env::var("CEL_ROOT").ok().filter(|v| !v.is_empty()) else {
        warn("the unit was not touched (no CEL_ROOT): cel update starts or stops it as the config says");
        return;
    };
    let mut c = Command::new("bash");
    c.arg("-c")
        .arg(". \"$1/lib/common.sh\" && . \"$1/lib/install.sh\" && shift && setup_a2a_unit \"$@\"")
        .arg("cel-a2a")
        .arg(&root)
        .stdin(Stdio::null());
    if restart {
        c.arg("--restart");
    }
    match c.status() {
        Ok(s) if s.success() => {}
        _ => warn("the unit could not be brought in line - systemctl --user status cel-a2a"),
    }
}

fn tailscale_ip() -> Result<String, String> {
    let o = Command::new("tailscale")
        .args(["ip", "-4"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .map_err(|e| format!("cel a2a on --tailnet: cannot run tailscale ({e}) - name the address with --listen <ip>"))?;
    String::from_utf8_lossy(&o.stdout)
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .map(str::to_string)
        .ok_or_else(|| {
            "cel a2a on --tailnet: tailscale named no IPv4 address - is it up?".to_string()
        })
}

fn on(args: &[String]) -> Result<(), String> {
    person::require("cel a2a on")?;
    let mut cfg = store::load_config()?;
    let mut it = args.iter();
    let mut ws = String::new();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--workspace" => ws = value(&mut it, a, "on")?.to_string(),
            "--port" => {
                cfg.port = value(&mut it, a, "on")?
                    .parse()
                    .ok()
                    .filter(|p| *p >= 1024)
                    .ok_or("cel a2a on: --port takes a port from 1024 to 65535")?
            }
            "--listen" => cfg.listen = Some(value(&mut it, a, "on")?.to_string()),
            "--tailnet" => cfg.listen = Some(tailscale_ip()?),
            "--loopback-only" => cfg.listen = None,
            x => return Err(format!("cel a2a on: unknown argument '{x}'")),
        }
    }
    if let Some(l) = cfg.listen.as_deref() {
        if !store::tailnet_ok(l) {
            return Err(format!(
                "cel a2a on: {l} is not a tailnet address (100.64.0.0/10 or fd7a:115c:a1e0::/48) - the service listens on loopback and the tailnet only, never a LAN or public address"
            ));
        }
    }
    let reg = registry_names();
    if !ws.is_empty() {
        if let Some(r) = &reg {
            if !r.contains(&ws) {
                return Err(format!(
                    "cel a2a on: no registered workspace '{ws}' (registered: {})",
                    r.join(", ")
                ));
            }
        }
        cfg.workspace = ws;
    } else if cfg.workspace.is_empty() {
        match reg.as_deref() {
            Some([one]) => cfg.workspace = one.clone(),
            Some(r) if !r.is_empty() => {
                return Err(format!(
                    "cel a2a on: name the workspace whose root mailbox core's tasks go to: --workspace <{}>",
                    r.join("|")
                ))
            }
            _ => return Err("cel a2a on: name the workspace whose root mailbox core's tasks go to: --workspace <w>".into()),
        }
    }
    cfg.on = true;
    {
        let _l = store::lock().map_err(|e| e.to_string())?;
        store::save_config(&cfg)
            .map_err(|e| format!("cannot write {}: {e}", store::config_path().display()))?;
    }
    store::audit(
        json!({"by": "owner", "verb": "on", "port": cfg.port, "listen": cfg.listen, "workspace": cfg.workspace}),
    );
    reconcile_unit(true);
    ok(&format!("A2A for core is on: {}", urls(&cfg).join("  ")));
    ok(&format!(
        "core's tasks are mailed to root in workspace {}",
        cfg.workspace
    ));
    let peers = store::load_peers()?.peers;
    if peers.is_empty() {
        println!("    next: cel a2a peer add <name> --raw | ssh <peer-host> 'umask 077; cat > <token-file>'");
    }
    Ok(())
}

fn off(args: &[String]) -> Result<(), String> {
    if let Some(a) = args.first() {
        return Err(format!("cel a2a off: unknown argument '{a}'"));
    }
    person::require("cel a2a off")?;
    let mut cfg = store::load_config()?;
    cfg.on = false;
    {
        let _l = store::lock().map_err(|e| e.to_string())?;
        store::save_config(&cfg)
            .map_err(|e| format!("cannot write {}: {e}", store::config_path().display()))?;
    }
    store::audit(json!({"by": "owner", "verb": "off"}));
    reconcile_unit(false);
    ok("A2A for core is off; its tasks are kept");
    Ok(())
}

fn urls(cfg: &store::Config) -> Vec<String> {
    let mut v = vec![format!("http://127.0.0.1:{}/", cfg.port)];
    if let Some(l) = cfg.listen.as_deref() {
        if l.contains(':') {
            v.push(format!("http://[{l}]:{}/", cfg.port));
        } else {
            v.push(format!("http://{l}:{}/", cfg.port));
        }
    }
    v
}

/// The unit's state, or "unknown" without a user manager to ask.
fn unit_state() -> String {
    let testing =
        std::env::var_os("CEL_TESTING").is_some() && std::env::var_os("CEL_SYSTEMD_DIR").is_none();
    if testing {
        return "unknown".into();
    }
    Command::new("systemctl")
        .args(["--user", "is-active", "cel-a2a.service"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "unknown".into())
}

fn status(args: &[String]) -> Result<(), String> {
    let json_out = match args {
        [] => false,
        [a] if a == "--json" => true,
        [a, ..] => return Err(format!("cel a2a status: unknown argument '{a}'")),
    };
    if let Err(e) = store::check_store() {
        if json_out {
            println!("{}", json!({"refused": e}));
        }
        return Err(format!(
            "cel a2a status: the A2A store is REFUSED - {e}; the service answers every request 401 until it is owner-only again (folder 0700, files 0600, this user's)"
        ));
    }
    let cfg = store::load_config()?;
    let peers: Vec<String> = store::load_peers()?
        .peers
        .into_iter()
        .map(|p| p.name)
        .collect();
    let tasks = store::all_tasks();
    let open = tasks.iter().filter(|t| !store::terminal(&t.state)).count();
    let unit = unit_state();
    if json_out {
        println!(
            "{}",
            json!({"on": cfg.on, "port": cfg.port, "listen": cfg.listen, "workspace": cfg.workspace,
                "urls": urls(&cfg), "unit": unit, "peers": peers, "tasks": tasks.len(), "open": open})
        );
        return Ok(());
    }
    println!(
        "  a2a        {}{}",
        if cfg.on { "on" } else { "off" },
        if cfg.on {
            format!(" (unit {unit})")
        } else {
            String::new()
        }
    );
    println!("  serves     {}", urls(&cfg).join("  "));
    println!("  card       {}.well-known/agent-card.json", urls(&cfg)[0]);
    println!(
        "  mail to    root in {}",
        if cfg.workspace.is_empty() {
            "(no workspace yet)"
        } else {
            &cfg.workspace
        }
    );
    println!(
        "  peers      {}",
        if peers.is_empty() {
            "none - cel a2a peer add <name>".to_string()
        } else {
            peers.join(", ")
        }
    );
    println!("  tasks      {open} open, {} in all", tasks.len());
    Ok(())
}

// --- peers ----------------------------------------------------------------

fn peer(args: &[String]) -> Result<(), String> {
    let (verb, rest) = match args.split_first() {
        Some((v, r)) => (v.as_str(), r),
        None => {
            return Err("cel a2a peer: add <name> [--raw] | list [--json] | remove <name>".into())
        }
    };
    match verb {
        "add" => peer_add(rest),
        "list" => peer_list(rest),
        "remove" => peer_remove(rest),
        x => Err(format!(
            "cel a2a peer: unknown verb '{x}' (add, list, remove)"
        )),
    }
}

fn peer_add(args: &[String]) -> Result<(), String> {
    let mut name = "";
    let mut raw = false;
    for a in args {
        match a.as_str() {
            "--raw" => raw = true,
            x if x.starts_with('-') => {
                return Err(format!("cel a2a peer add: unknown argument '{x}'"))
            }
            x if name.is_empty() => name = x,
            x => return Err(format!("cel a2a peer add: one name only ('{x}')")),
        }
    }
    if !store::peer_name_ok(name) {
        return Err("cel a2a peer add: name a peer: lowercase letters, digits and dashes, from a letter, at most 32 (cel a2a peer add planner)".into());
    }
    person::require("cel a2a peer add")?;
    let token = format!(
        "cela2a_{}",
        cel_sandbox::util::random_hex(32)
            .map_err(|e| format!("cel a2a peer add: no randomness: {e}"))?
    );
    {
        let _l = store::lock().map_err(|e| e.to_string())?;
        let mut p = store::load_peers()?;
        if p.peers.iter().any(|x| x.name == name) {
            return Err(format!(
                "cel a2a peer add: peer {name} exists - cel a2a peer remove {name} first (its token stops working), then add it again"
            ));
        }
        p.peers.push(store::Peer {
            name: name.to_string(),
            sha256: cel_sandbox::util::sha256_hex(token.as_bytes()),
            added: store::now(),
        });
        store::save_peers(&p)
            .map_err(|e| format!("cannot write {}: {e}", store::peers_path().display()))?;
    }
    store::audit(json!({"by": "owner", "verb": "peer add", "peer": name}));
    if raw {
        let mut o = std::io::stdout();
        o.write_all(token.as_bytes())
            .and_then(|_| o.flush())
            .map_err(|e| e.to_string())?;
        return Ok(());
    }
    ok(&format!("peer {name} added - its token, shown this once:"));
    println!("\n    {token}\n");
    println!(
        "    Its A2A client sends it as: Authorization: Bearer <token>. Only its hash is kept:"
    );
    println!("    lose it and run cel a2a peer remove {name}, then add it again.");
    if !std::io::stdout().is_terminal() {
        warn("stdout is not a terminal: the token went wherever it points");
    }
    Ok(())
}

fn peer_list(args: &[String]) -> Result<(), String> {
    let json_out = match args {
        [] => false,
        [a] if a == "--json" => true,
        [a, ..] => return Err(format!("cel a2a peer list: unknown argument '{a}'")),
    };
    let p = store::load_peers()?;
    if json_out {
        let v: Vec<Value> = p
            .peers
            .iter()
            .map(|x| json!({"name": x.name, "added": x.added}))
            .collect();
        println!("{}", Value::Array(v));
        return Ok(());
    }
    if p.peers.is_empty() {
        println!("  no peers - cel a2a peer add <name>");
    }
    for x in &p.peers {
        println!("  {:<24} added {}", x.name, x.added);
    }
    Ok(())
}

fn peer_remove(args: &[String]) -> Result<(), String> {
    let [name] = args else {
        return Err("cel a2a peer remove: name one peer".into());
    };
    person::require("cel a2a peer remove")?;
    {
        let _l = store::lock().map_err(|e| e.to_string())?;
        let mut p = store::load_peers()?;
        let before = p.peers.len();
        p.peers.retain(|x| &x.name != name);
        if p.peers.len() == before {
            return Err(format!(
                "cel a2a peer remove: no peer {name} (cel a2a peer list)"
            ));
        }
        store::save_peers(&p)
            .map_err(|e| format!("cannot write {}: {e}", store::peers_path().display()))?;
    }
    store::audit(json!({"by": "owner", "verb": "peer remove", "peer": name}));
    ok(&format!(
        "peer {name} removed: its token is refused from now on"
    ));
    Ok(())
}

// --- core's verbs -----------------------------------------------------------

/// Core answers the tasks mailed to root; a product agent does not, and a
/// person (the owner) may.
fn core_only(verb: &str) -> Result<(), String> {
    match std::env::var("CEL_ROLE").ok().filter(|r| !r.is_empty()).as_deref() {
        None | Some("core") => Ok(()),
        Some(r) => Err(format!(
            "cel a2a {verb}: core answers A2A tasks (they arrive in its root mailbox) - this process is a {r} agent; nothing sent"
        )),
    }
}

fn read_text(t: &str) -> Result<String, String> {
    if t != "-" {
        return Ok(t.to_string());
    }
    let mut s = String::new();
    std::io::stdin()
        .read_to_string(&mut s)
        .map_err(|e| format!("cannot read stdin: {e}"))?;
    Ok(s)
}

#[derive(PartialEq, Clone, Copy)]
enum Mode {
    Done,
    Needs,
    Failed,
}

fn reply(args: &[String]) -> Result<(), String> {
    core_only("reply")?;
    let mut pos: Vec<&str> = Vec::new();
    let mut mode = None;
    let mut card = String::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let set = |m: Mode, mode: &mut Option<Mode>| match mode {
            Some(x) if *x != m => {
                Err("cel a2a reply: one of --done, --needs-input, --failed".to_string())
            }
            _ => {
                *mode = Some(m);
                Ok(())
            }
        };
        match a.as_str() {
            "--done" => set(Mode::Done, &mut mode)?,
            "--needs-input" => set(Mode::Needs, &mut mode)?,
            "--failed" => set(Mode::Failed, &mut mode)?,
            "--card" => card = value(&mut it, a, "reply")?.to_string(),
            x if x.starts_with("--") => {
                return Err(format!("cel a2a reply: unknown argument '{x}'"))
            }
            x => pos.push(x),
        }
    }
    let [id, text] = pos[..] else {
        return Err("usage: cel a2a reply <task-id> \"<text>\" [--done | --needs-input [--card <id>] | --failed]".into());
    };
    let mut text = read_text(text)?;
    if mode.is_none() {
        if let Some(rest) = text.trim_start().strip_prefix("[INPUT_REQUIRED]") {
            text = rest.trim_start().to_string();
            mode = Some(Mode::Needs);
        }
    }
    let mode = mode.unwrap_or(Mode::Done);
    if text.trim().is_empty() {
        return Err("cel a2a reply: the reply is empty - nothing sent".into());
    }
    if !card.is_empty() && mode != Mode::Needs {
        return Err(
            "cel a2a reply: --card goes with --needs-input (the card asks the same question)"
                .into(),
        );
    }
    let (state, t) = store::update(id, |t| {
        if store::terminal(&t.state) {
            return Err(format!(
                "task {} is {} - nothing sent",
                t.id,
                store::plain(&t.state)
            ));
        }
        is_core_task(t)?;
        t.add_core_message(&text);
        match mode {
            Mode::Done => {
                t.add_artifact(&text);
                t.set_status(store::COMPLETED, "");
            }
            Mode::Needs => {
                t.card = card.clone();
                t.set_status(store::INPUT_REQUIRED, &text);
            }
            Mode::Failed => t.set_status(store::FAILED, &text),
        }
        Ok(t.state.clone())
    })
    .map_err(|e| no_task(id, e))?;
    store::audit(
        json!({"by": "core", "verb": "reply", "task": t.id, "state": state, "card": t.card}),
    );
    ok(&format!(
        "task {} (from the {} app): {} - it gets the answer on its stream, or with GetTask",
        t.id,
        t.peer,
        store::plain(&state)
    ));
    Ok(())
}

fn no_task(id: &str, e: String) -> String {
    if e == format!("no task {id}") {
        format!("cel a2a: no task {id} (cel a2a list --all)")
    } else {
        format!("cel a2a: {e}")
    }
}

fn progress(args: &[String]) -> Result<(), String> {
    core_only("progress")?;
    let [id, text] = args else {
        return Err("usage: cel a2a progress <task-id> \"<text>\"".into());
    };
    let text = read_text(text)?;
    if text.trim().is_empty() {
        return Err("cel a2a progress: the update is empty - nothing sent".into());
    }
    let (_, t) = store::update(id, |t| {
        if store::terminal(&t.state) {
            return Err(format!(
                "task {} is {} - nothing sent",
                t.id,
                store::plain(&t.state)
            ));
        }
        is_core_task(t)?;
        t.set_status(store::WORKING, &text);
        Ok(())
    })
    .map_err(|e| no_task(id, e))?;
    store::audit(json!({"by": "core", "verb": "progress", "task": t.id}));
    ok(&format!(
        "task {} (from the {} app): working - it sees the update",
        t.id, t.peer
    ));
    Ok(())
}

/// A task core answers: one for core, not one that is a run, whose state
/// is its run's alone.
fn is_core_task(t: &Task) -> Result<(), String> {
    if t.product.is_empty() {
        return Ok(());
    }
    let run = match &t.run {
        Some(r) => format!("{} run {}", r.product, r.id),
        None => format!("a run of {}, not started yet", t.product),
    };
    Err(format!(
        "task {} is {run}: its state is the run's, set by its pipeline and the owner's answers on its decision cards - nothing sent",
        t.id
    ))
}

fn first_line(t: &Task) -> String {
    let s = t
        .history
        .iter()
        .find(|m| m.get("role").and_then(Value::as_str) != Some("ROLE_AGENT"))
        .map(store::text_of)
        .unwrap_or_default();
    let l = s.lines().next().unwrap_or("").trim().to_string();
    match l.char_indices().nth(60) {
        Some((i, _)) => format!("{}…", &l[..i]),
        None => l,
    }
}

fn list(args: &[String]) -> Result<(), String> {
    let (mut all, mut json_out) = (false, false);
    for a in args {
        match a.as_str() {
            "--all" => all = true,
            "--json" => json_out = true,
            x => return Err(format!("cel a2a list: unknown argument '{x}'")),
        }
    }
    let mut tasks: Vec<Task> = runs::all_observed()
        .into_iter()
        .filter(|t| all || !store::terminal(&t.state))
        .collect();
    tasks.sort_by(|a, b| b.updated.cmp(&a.updated));
    if json_out {
        let v: Vec<Value> = tasks
            .iter()
            .map(|t| {
                json!({"id": t.id, "contextId": t.context_id, "peer": t.peer, "state": t.state,
                "updated": t.updated, "skill": t.skill, "first": first_line(t)})
            })
            .collect();
        println!("{}", Value::Array(v));
        return Ok(());
    }
    if tasks.is_empty() {
        println!(
            "  {}",
            if all {
                "no tasks"
            } else {
                "no open tasks (--all for every one)"
            }
        );
    }
    for t in &tasks {
        println!(
            "  {}  {:<15} {:<12} {}  {}",
            t.id,
            store::plain(&t.state),
            t.peer,
            t.updated,
            first_line(t)
        );
    }
    Ok(())
}

fn show(args: &[String]) -> Result<(), String> {
    let (mut id, mut json_out) = ("", false);
    for a in args {
        match a.as_str() {
            "--json" => json_out = true,
            x if id.is_empty() && !x.starts_with('-') => id = x,
            x => return Err(format!("cel a2a show: unknown argument '{x}'")),
        }
    }
    let t = runs::observed(id)?
        .ok_or_else(|| format!("cel a2a show: no task {id} (cel a2a list --all)"))?;
    if json_out {
        println!("{}", t.wire(None));
        return Ok(());
    }
    println!("  task       {}", t.id);
    println!("  context    {}", t.context_id);
    println!(
        "  peer       {}{}",
        t.peer,
        if t.skill.is_empty() {
            String::new()
        } else {
            format!(" (skill {})", t.skill)
        }
    );
    println!(
        "  state      {} since {}",
        store::plain(&t.state),
        t.status_ts
    );
    if !t.status_text.is_empty() {
        println!(
            "  status     {}",
            t.status_text.replace('\n', "\n             ")
        );
    }
    if !t.product.is_empty() {
        match &t.run {
            Some(r) => println!(
                "  run        {} run {} in workspace {} (cel pipeline run show {} {})",
                r.product, r.id, t.workspace, r.product, r.id
            ),
            None => println!(
                "  run        of {} in workspace {}: the steward starts it (cel a2a start-runs)",
                t.product, t.workspace
            ),
        }
    }
    if !t.card.is_empty() {
        println!("  card       {}", t.card);
    }
    // The whole context, every task in it, oldest first.
    println!();
    for task in store::all_tasks()
        .iter()
        .filter(|x| x.context_id == t.context_id && x.peer == t.peer)
    {
        for m in &task.history {
            let who = if m.get("role").and_then(Value::as_str) == Some("ROLE_AGENT") {
                "core"
            } else {
                &task.peer
            };
            let mark = if task.id == t.id {
                ""
            } else {
                " (earlier task)"
            };
            println!("  {who}{mark}:");
            for l in store::text_of(m).lines() {
                println!("    {l}");
            }
        }
    }
    Ok(())
}

// --- the steward's ----------------------------------------------------------

/// A registered workspace's folder (lib/registry.sh); None when no
/// workspace of that name is registered, or nothing is at its folder.
fn registry_path(name: &str) -> Result<Option<PathBuf>, String> {
    let root = std::env::var("CEL_ROOT")
        .ok()
        .filter(|v| !v.is_empty())
        .ok_or("CEL_ROOT is not set: run it as cel a2a start-runs")?;
    let o = Command::new("bash")
        .arg("-c")
        .arg(". \"$1/lib/registry.sh\" && registry_path \"$2\"")
        .arg("cel-a2a")
        .arg(&root)
        .arg(name)
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("cannot run bash: {e}"))?;
    if !o.status.success() {
        return Err(format!(
            "the registry cannot be read: {}",
            String::from_utf8_lossy(&o.stderr).trim()
        ));
    }
    let p = String::from_utf8_lossy(&o.stdout).trim().to_string();
    Ok((!p.is_empty() && Path::new(&p).is_dir()).then(|| PathBuf::from(p)))
}

/// `cel a2a start-runs`: the runs tasks that name a product wait for,
/// started (runs.rs). The steward's, each tick, and a person's; never an
/// agent's.
fn start_runs(args: &[String]) -> Result<(), String> {
    if let Some(a) = args.first() {
        return Err(format!("cel a2a start-runs: unknown argument '{a}'"));
    }
    if let Some(r) = std::env::var("CEL_ROLE").ok().filter(|r| !r.is_empty()) {
        return Err(format!(
            "cel a2a start-runs: the steward starts the runs A2A tasks ask for - this process is a {r} agent; nothing started"
        ));
    }
    let said = runs::start_runs(
        &registry_path,
        &|ws, t, a| {
            cel_pipeline::start::from_host(
                ws,
                &t.product,
                cel_pipeline::A2A,
                &runs::brief(t),
                Some(a),
                "steward",
            )
        },
        &mut |ws| Box::new(cel_pipeline::Decide::new(ws)),
        cel_format::time::epoch_secs(),
    )?;
    for l in said {
        println!("{l}");
    }
    Ok(())
}
