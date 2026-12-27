//! `ready_tickets` (was lib/steward.sh `_steward_ready_tickets`, with
//! `_steward_ready_ticket_repos`, `_steward_ready_ticket_product`,
//! `_steward_ready_ticket_lane_repo`, `_steward_ready_clear(_locked)` and
//! `_steward_ready_ticket_dest`).
//!
//! TICKETS THAT ARE READY TO BUILD. Moving a ticket into the trigger state
//! (workspace.yaml `tickets.trigger_state`, default "Ready") is how a human
//! starts work from the board. The steward notices, and tells the ticket's
//! owner through the INBOX. Rate-limited per ticket, and only when no branch
//! or herdr worktree already carries the ticket id - a started ticket is not
//! a request to start it again.
//!
//! A TICKET MAPS TO A REPO BY ITS PREFIX (repos[].prefix and its aliases):
//! that is the only ticket-to-repo link there is. Ownership is resolved
//! independently of liveness: an absent orchestrator still owns its
//! tickets, and an owner card covering it holds their nudges. Unknown or
//! ambiguous ownership stays actionable through root.
//!
//! EACH WORKSPACE'S OWN ENVIRONMENT. The bash swept each workspace in a
//! subshell after evaluating `ws_env_exports`; here that environment is
//! read from a bash that does exactly that and prints `env -0`, and it is
//! given to the curl and `git ls-remote` children only - never to this
//! process, another workspace, or the bridged helpers - save that the one
//! branch query (`_forge_gh`, through the bridge) that stands in for
//! `git ls-remote` is asked with env.local's `GH_TOKEN` when the workspace
//! declares no `github.user` ([`forge_env`]), so a repo whose access rests on
//! that token reads as that workspace, as `ls-remote` did.
//!
//! Through the bridge, because the rules live in other bash: the registry,
//! `ws_ticket`, `_yqr`, `ws_repo_names`, `ws_repo_prefixes`,
//! `ws_product_of_repo`, `ws_orchestrator_mode`, `ws_repo_lane`,
//! `ws_repo_pr_owner`, `_run_agent_name`, `_steward_owner_card` and
//! `run_lane_running`.

use super::{split_words, tab_cells, tab_rows, Step};
use crate::say::{ok, record};
use crate::state::window;
use crate::{died, End, Tick};
use cel_format::json::{self, Value};
use cel_format::mailbox::Scan;
use cel_format::time::{id_now, iso_now};
use std::collections::HashMap;
use std::ffi::OsString;
use std::io::Write;
use std::os::unix::ffi::OsStringExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const QUERY: &str = "query($k: String!, $st: String!) { issues(filter: {team: {key: {eq: $k}}, state: {name: {eq: $st}}}, first: 100) { nodes { identifier title assignee { isMe } state { name type } labels { nodes { name } } } } }";

pub(crate) fn run(t: &mut Tick) -> End {
    match sweep(t) {
        Ok(()) => End::Ok,
        Err(e) => e,
    }
}

fn sweep(t: &mut Tick) -> Step<()> {
    let agents = t.agents.clone();
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        if t.ask(&["ws_ticket", &wsdir, "system"])?.out != "linear" {
            continue;
        }
        let mut s = Sweep {
            ws: &ws,
            wsdir: &wsdir,
            agents: &agents,
            env: Vec::new(),
            trigger: String::new(),
            cards: HashMap::new(),
            heads_of: HashMap::new(),
            batched: false,
            prefixes_of: HashMap::new(),
        };
        s.run(t)?;
    }
    Ok(())
}

/// One workspace's sweep: what the bash subshell held.
struct Sweep<'a> {
    ws: &'a str,
    wsdir: &'a str,
    agents: &'a str,
    /// The workspace's environment, for the curl and git children.
    env: Vec<(OsString, OsString)>,
    trigger: String,
    /// Owner cards, once per owner for this sweep.
    cards: HashMap<String, String>,
    /// ONE LOOK PER REPO PER SWEEP: a successful `ls-remote` listing, and
    /// the repo's prefixes - they do not change between two tickets.
    heads_of: HashMap<String, String>,
    /// Whether the GitHub repos' heads were asked in one query
    /// (crate::forge::heads) - once, when a ticket first needs them; a repo
    /// it did not answer is listed with `git ls-remote` as before.
    batched: bool,
    prefixes_of: HashMap<String, String>,
}

impl Sweep<'_> {
    fn run(&mut self, t: &mut Tick) -> Step<()> {
        let yaml = format!("{}/workspace.yaml", self.wsdir);
        self.trigger = t
            .ask_quiet(&["_yqr", "-r", ".tickets.trigger_state // \"Ready\"", &yaml])?
            .out;
        self.env = ws_env(self.wsdir);
        let Some(key) = self
            .var("LINEAR_API_KEY")
            .filter(|k| !k.is_empty())
            .map(|k| k.into_vec())
        else {
            return Ok(());
        };
        let teams = t
            .ask_quiet(&[
                "_yqr",
                "-r",
                "[.repos[].linear_team // empty] | unique | .[]",
                &yaml,
            ])?
            .out;
        if teams.is_empty() {
            return Ok(());
        }
        let repos = split_words(&t.ask(&["ws_repo_names", self.wsdir])?.out);
        for team in split_words(&teams) {
            let Some(ids) = self.linear(&key, &team) else {
                continue;
            };
            for row in issue_rows(&ids) {
                let (id, title) = (&row[0], &row[1]);
                if !id.is_empty() {
                    self.ticket(t, &repos, id, title)?;
                }
            }
        }
        Ok(())
    }

    fn var(&self, name: &str) -> Option<OsString> {
        self.env
            .iter()
            .find(|(k, _)| k == name)
            .map(|(_, v)| v.clone())
    }

    /// The trigger state's open tickets of one team, `<id>\t<title>` lines;
    /// None when curl or the filter failed.
    fn linear(&self, key: &[u8], team: &str) -> Option<String> {
        let body = Value::obj([
            ("query", Value::str(QUERY)),
            (
                "variables",
                Value::obj([("k", Value::str(team)), ("st", Value::str(&*self.trigger))]),
            ),
        ])
        .compact();
        // curl reads sensitive headers from stdin, not the argument list.
        let mut c = Command::new("curl")
            .args([
                "-sf",
                "-m",
                "15",
                "-X",
                "POST",
                "https://api.linear.app/graphql",
            ])
            .args([
                "-H",
                "@-",
                "-H",
                "Content-Type: application/json",
                "-d",
                &body,
            ])
            .env_clear()
            .envs(self.env.iter().map(|(k, v)| (k, v)))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        let mut header = b"Authorization: ".to_vec();
        header.extend_from_slice(key);
        header.push(b'\n');
        let wrote = c.stdin.take().map(|mut i| i.write_all(&header).is_ok());
        let o = c.wait_with_output().ok()?;
        if wrote != Some(true) || !o.status.success() {
            return None;
        }
        open_work(&String::from_utf8_lossy(&o.stdout)).ok()
    }

    fn ticket(&mut self, t: &mut Tick, repos: &[String], id: &str, title: &str) -> Step<()> {
        if self.started(t, repos, id)? {
            return Ok(());
        }
        let (ws, wsdir) = (self.ws, self.wsdir);
        let mine = ticket_repos(t, wsdir, id)?;
        let product = ticket_product(t, wsdir, &mine)?;
        let mut mode = String::new();
        if !product.is_empty() {
            let m = t.ask(&["ws_orchestrator_mode", wsdir, &product])?.out;
            mode = mode_of(&m);
        }
        // WHO OWNS IT. (1) A lane its repo declares; (2) an auto product's
        // agent; (3) a manual/none product with no owning lane belongs to no
        // agent here: not nudged, and a nudge still open is taken down.
        let (mut lane, mut lane_repo, mut lane_dest) = (String::new(), "", String::new());
        if let [repo] = mine.as_slice() {
            let l = t.ask(&["ws_repo_lane", wsdir, repo])?.out;
            if !l.is_empty() {
                lane = l;
                lane_repo = repo;
                lane_dest = t.ask(&["ws_repo_pr_owner", wsdir, repo])?.out;
            }
        }
        if lane_repo.is_empty() && !product.is_empty() && mode != "auto" {
            ready_clear(
                t,
                ws,
                id,
                &format!("{id}: {product} is set to {mode} here; no agent owns its Todo tickets"),
            );
            return Ok(());
        }
        let mut owner = String::new();
        if !product.is_empty() {
            // A lane is held only by a card naming the LANE's agent.
            let about;
            if lane_dest.is_empty() {
                owner = t.ask(&["_run_agent_name", &format!("{product}-orch")])?.out;
                about = product.clone();
            } else {
                owner = t.ask(&["_run_agent_name", &lane_dest])?.out;
                about = owner.clone();
            }
            if !self.cards.contains_key(&owner) {
                let c = t.ask(&["_steward_owner_card", ws, &owner, &about])?.out;
                self.cards.insert(owner.clone(), c);
            }
            if !self.cards[&owner].is_empty() {
                // A card opened after an earlier nudge re-arms the ticket
                // when it closes, not after the old stamp's window.
                t.state.forget(&format!("ready-{id}"));
                return Ok(());
            }
        }
        if !t.state.due(&format!("ready-{id}"), window()) {
            return Ok(());
        }
        let dest = if !lane_dest.is_empty() {
            lane_dest.clone()
        } else if product.is_empty() || !live(self.agents, &owner) {
            "root".to_string()
        } else {
            format!("{product}-orch")
        };
        let trigger = &self.trigger;
        let msg = format!(
            "steward: {id} is in '{trigger}' with no branch anywhere - {title}. The owner moved it there to say BUILD THIS: plan it and delegate to the owning repo orchestrator. DO NOT change its state out of '{trigger}' yourself - if it cannot be started, comment on the ticket saying exactly what is missing and leave the state alone for the owner to decide."
        );
        if t.inbox
            .send(ws, &dest, "status", &format!("ready-{id}"), &msg)
        {
            ok(&format!("ready ticket {id} handed to {dest}'s inbox"));
        }
        // A LANE THAT IS NOT RUNNING keeps the mail in its mailbox; someone
        // who can act is told, once per ticket: the product's agent when it
        // is auto, else root.
        if !lane.is_empty() {
            let note = format!("ready-lane-down-{ws}-{id}");
            let lrc =
                t.b.cond(&["run_lane_running", wsdir, &product, &lane, self.agents])
                    .map_err(|e| End::Fail(died(e)))?;
            if lrc == 1 && !t.state.has(&note) {
                let to = if mode == "auto" {
                    format!("{product}-orch")
                } else {
                    "root".to_string()
                };
                let msg = format!(
                    "steward: {id} is lane {lane_dest}'s ({lane_repo}'s repos[].lane), and {lane_dest} is not running, so its Todo nudge waits in that mailbox: start it (cel agent start solo --product {product} --lane {lane}) or act on {id} yourself. Said once per ticket."
                );
                if t.inbox.send(ws, &to, "status", "", &msg) {
                    t.state.due(&note, 999_999_999);
                }
            }
        }
        Ok(())
    }

    /// Already being worked: a herdr worktree or a remote branch naming the
    /// ticket - under any of its repo's prefixes, as the ticket NUMBER is
    /// stable across a team re-key and the prefix is not.
    fn started(&mut self, t: &mut Tick, repos: &[String], id: &str) -> Step<bool> {
        let n = id.rsplit('-').next().unwrap_or(id);
        let home = self.var("HOME").map(PathBuf::from).unwrap_or_default();
        if !self.batched {
            self.batched = true;
            let declared = !t.ask_quiet(&["ws_github_user", self.wsdir])?.out.is_empty();
            let env = forge_env(&self.env, declared);
            let env: Vec<(&str, &str)> =
                env.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();
            for (r, h) in crate::forge::heads(t, &env, self.wsdir, repos)? {
                self.heads_of.insert(r, h);
            }
        }
        for repo in repos {
            if !self.prefixes_of.contains_key(repo) {
                let p = t.ask(&["ws_repo_prefixes", self.wsdir, repo])?.out;
                self.prefixes_of.insert(repo.clone(), p);
            }
            let alts = alternatives(&self.prefixes_of[repo], n, id);
            let mut found = worktree_named(&home.join(".herdr/worktrees").join(repo), &alts);
            let heads = match self.heads_of.get(repo) {
                Some(h) => h.clone(),
                None => {
                    // only a listing that succeeded is kept
                    let (good, h) = self.ls_remote(repo);
                    if good {
                        self.heads_of.insert(repo.clone(), h.clone());
                    }
                    h
                }
            };
            found |= heads.lines().any(|l| head_names(l, &alts));
            if found {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// `git -C <wsdir>/repos/<repo> ls-remote --heads origin 2>/dev/null`.
    fn ls_remote(&self, repo: &str) -> (bool, String) {
        let o = Command::new("git")
            .arg("-C")
            .arg(format!("{}/repos/{repo}", self.wsdir))
            .args(["ls-remote", "--heads", "origin"])
            .env_clear()
            .envs(self.env.iter().map(|(k, v)| (k, v)))
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output();
        match o {
            Ok(o) => (
                o.status.success(),
                String::from_utf8_lossy(&o.stdout).into_owned(),
            ),
            Err(_) => (false, String::new()),
        }
    }
}

/// What the branch query takes from the workspace's environment: `GH_TOKEN`
/// alone, when env.local (or workspace.yaml `env:`) sets one this process
/// does not already have - the token `git ls-remote` would have used. Nothing
/// when the workspace declares a `github.user`: `ws_gh` asks for that
/// account's token, and a GH_TOKEN in the environment would answer for it
/// (`gh auth token`). Nothing else: the other GH_* can send gh to another
/// host or account store, gh's graphql runs no git (GIT_*), and the query is
/// GitHub's alone (FORGEJO_*).
fn forge_env(ws: &[(OsString, OsString)], declared: bool) -> Vec<(String, String)> {
    forge_env_over(ws, declared, |k| std::env::var_os(k))
}

const FORGE_ENV: &[&str] = &["GH_TOKEN"];

fn forge_env_over(
    ws: &[(OsString, OsString)],
    declared: bool,
    own: impl Fn(&OsString) -> Option<OsString>,
) -> Vec<(String, String)> {
    if declared {
        return Vec::new();
    }
    ws.iter()
        .filter(|(k, _)| k.to_str().is_some_and(|k| FORGE_ENV.contains(&k)))
        .filter(|(k, v)| own(k).as_ref() != Some(v))
        .filter_map(|(k, v)| Some((k.to_str()?.to_string(), v.to_str()?.to_string())))
        .collect()
}

/// The workspace's environment: this process's, with `ws_env_exports`
/// evaluated over it by a bash of its own (nothing here evaluates text).
/// This process's own when that bash cannot be run.
fn ws_env(wsdir: &str) -> Vec<(OsString, OsString)> {
    const SCRIPT: &str = r#". "$CEL_ROOT/lib/common.sh" >/dev/null 2>&1; . "$CEL_ROOT/lib/workspace.sh" >/dev/null 2>&1; eval "$(ws_env_exports "$1" 2>/dev/null)" >/dev/null 2>&1 || true; env -0"#;
    let o = Command::new("/bin/bash")
        .args(["-c", SCRIPT, "_", wsdir])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output();
    match o {
        Ok(o) if o.status.success() => o
            .stdout
            .split(|&b| b == 0)
            .filter_map(|kv| {
                let i = kv.iter().position(|&b| b == b'=')?;
                Some((
                    OsString::from_vec(kv[..i].to_vec()),
                    OsString::from_vec(kv[i + 1..].to_vec()),
                ))
            })
            .collect(),
        _ => std::env::vars_os().collect(),
    }
}

/// Every form of the ticket's id, lowercased: each prefix of its repo with
/// the ticket's number (the bash's `|`-joined alternation), else the id.
fn alternatives(prefixes: &str, n: &str, id: &str) -> Vec<Vec<u8>> {
    let joined = if prefixes.is_empty() {
        String::new()
    } else {
        prefixes
            .split('\n')
            .map(|p| format!("{p}-{n}"))
            .collect::<Vec<_>>()
            .join("|")
    };
    let alt = if joined.is_empty() { id } else { &joined };
    alt.split('|')
        .map(|a| a.to_ascii_lowercase().into_bytes())
        .collect()
}

/// `s` (lowercased) opens with one of `alts`, which then ends `s` or is
/// followed by one of `seps`. The id must END at a separator: a bare ABC-1
/// also prefixes abc-18-x.
fn opens_with(s: &[u8], alts: &[Vec<u8>], seps: &[u8]) -> bool {
    alts.iter()
        .any(|a| s.starts_with(a) && s.get(a.len()).is_none_or(|c| seps.contains(c)))
}

/// `ls <dir> | grep -qiE "^(<alts>)([-_.]|$)"`, when `<dir>` is a directory.
fn worktree_named(dir: &Path, alts: &[Vec<u8>]) -> bool {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return false;
    };
    rd.flatten().any(|e| {
        let name = e.file_name().into_vec();
        !name.starts_with(b".") && opens_with(&name.to_ascii_lowercase(), alts, b"-_.")
    })
}

/// `grep -qiE "refs/heads/(.*/)?(<alts>)([-_./]|$)"` on one line.
fn head_names(line: &str, alts: &[Vec<u8>]) -> bool {
    const REFS: &[u8] = b"refs/heads/";
    let l = line.as_bytes().to_ascii_lowercase();
    (0..l.len()).filter(|&i| l[i..].starts_with(REFS)).any(|i| {
        let rest = &l[i + REFS.len()..];
        (0..=rest.len())
            .filter(|&j| j == 0 || rest[j - 1] == b'/')
            .any(|j| opens_with(&rest[j..], alts, b"-_./"))
    })
}

/// `_steward_ready_ticket_repos`: every repo whose prefix (or alias) is the
/// ticket's, case-insensitively.
fn ticket_repos(t: &mut Tick, wsdir: &str, id: &str) -> Step<Vec<String>> {
    let pfx = id.rsplit_once('-').map_or(id, |(p, _)| p);
    if pfx.is_empty() || pfx == id {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    for repo in t.words(&["ws_repo_names", wsdir])? {
        // ws_repo_prefixes | grep -qix -- <pfx>, under pipefail
        let r = t.ask(&["ws_repo_prefixes", wsdir, &repo])?;
        if r.ok() && r.out.split('\n').any(|p| p.eq_ignore_ascii_case(pfx)) {
            out.push(repo);
        }
    }
    Ok(out)
}

/// `_steward_ready_ticket_product`: the one product of those repos, or
/// nothing when there are none or several.
fn ticket_product(t: &mut Tick, wsdir: &str, repos: &[String]) -> Step<String> {
    let mut prods: Vec<String> = Vec::new();
    for repo in repos {
        let p = t.ask(&["ws_product_of_repo", wsdir, repo])?.out;
        for l in p.split('\n').filter(|l| !l.is_empty()) {
            if !prods.iter().any(|x| x == l) {
                prods.push(l.to_string());
            }
        }
    }
    Ok(match prods.as_slice() {
        [one] => one.clone(),
        _ => String::new(),
    })
}

/// `_steward_ready_ticket_dest`'s test: is the agent in the roster?
fn live(agents: &str, name: &str) -> bool {
    let Ok(doc) = json::parse(agents) else {
        return false;
    };
    match doc.get("result").and_then(|r| r.get("agents")) {
        Some(Value::Arr(a)) => a.iter().any(|x| x.get_str("name") == Some(name)),
        Some(Value::Obj(o)) => o.iter().any(|(_, x)| x.get_str("name") == Some(name)),
        _ => false,
    }
}

/// TAKE A TICKET'S NUDGES DOWN, whoever they went to: every open steward
/// item keyed ready-<id>, and every fp-less status from before nudges
/// carried the key whose message opens with the nudge's own words. Found
/// and resolved under one mailbox lock; one `cleared:` line to root, and
/// only when something was taken down.
fn ready_clear(t: &Tick, ws: &str, id: &str, message: &str) {
    if !t.inbox.mail.exists(ws) {
        return;
    }
    {
        let Ok(mb) = t.inbox.mail.hold(ws) else {
            return;
        };
        let items = match mb.load() {
            Ok(s) if s.corrupt.is_none() => clear_items(&s, id).unwrap_or_default(),
            _ => Vec::new(),
        };
        let lines: Vec<String> = items
            .iter()
            .filter(|(iid, _)| !iid.is_empty())
            .map(|(iid, ito)| {
                record(&[
                    ("id", &id_now()),
                    ("ts", &iso_now()),
                    ("kind", "resolution"),
                    ("ref", iid),
                    ("by", "steward"),
                    ("to", ito),
                    ("message", message),
                ])
            })
            .collect();
        if lines.is_empty() || mb.append(&lines.join("\n")).is_err() {
            return;
        }
    }
    t.inbox
        .send(ws, "root", "status", "", &format!("cleared: {message}"));
    ok(&format!("{ws}: cleared - {message}"));
}

/// `_steward_ready_clear_locked`'s jq: `(id, to)` of each open item to take
/// down; Err where the jq would have failed.
fn clear_items(s: &Scan, id: &str) -> Result<Vec<(String, String)>, ()> {
    let fp = Value::str(format!("ready-{id}"));
    let opening = format!("steward: {id} is in '");
    let done: Vec<Value> = s
        .entries
        .iter()
        .filter(|e| e.value.get_str("kind") == Some("resolution"))
        .map(|e| e.value.get("ref").cloned().unwrap_or(Value::Null))
        .collect();
    let or_empty = |v: Option<&Value>| match v {
        Some(v) if v.truthy() => v.clone(),
        _ => Value::str(""),
    };
    let mut out = Vec::new();
    for m in s.entries.iter().map(|e| &e.value) {
        if m.get_str("from") != Some("steward")
            || matches!(m.get_str("kind"), Some("resolution" | "update"))
        {
            continue;
        }
        let f = or_empty(m.get("fp"));
        let keyed = f == fp
            || (f == Value::str("")
                && m.get_str("kind") == Some("status")
                && match or_empty(m.get("message")) {
                    Value::Str(msg) => msg.starts_with(&opening),
                    _ => return Err(()),
                });
        if !keyed {
            continue;
        }
        // [.id] | inside($done)
        let mid = m.get("id").cloned().unwrap_or(Value::Null);
        if done.iter().any(|d| contains(d, &mid)) {
            continue;
        }
        out.push((mid.interp(), or_empty(m.get("to")).interp()));
    }
    Ok(out)
}

/// jq's `contains` for the values an id can be: a substring for strings.
fn contains(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Str(a), Value::Str(b)) => a.contains(b.as_str()),
        _ => a == b,
    }
}

/// The `<id>\t<title>` rows of one team's open tickets (`open_work`).
fn issue_rows(ids: &str) -> Vec<Vec<String>> {
    tab_rows(ids, 2)
}

/// The mode a product's `ws_orchestrator_mode` line names: its first cell.
fn mode_of(m: &str) -> String {
    tab_cells(m.lines().next().unwrap_or(""), 2).swap_remove(0)
}

/// The open work for the fleet, as the bash's jq filter printed it:
/// unassigned or mine, not completed or canceled, not blocked by state name
/// or label. Err where that jq would have failed.
fn open_work(text: &str) -> Result<String, ()> {
    if text.trim().is_empty() {
        return Ok(String::new());
    }
    let doc = json::parse(text).map_err(|_| ())?;
    let nodes = index(&index(&index(&doc, "data")?, "issues")?, "nodes")?;
    let mut out = String::new();
    for n in each(&nodes) {
        let a = index(&n, "assignee")?;
        if !(a == Value::Null || index(&a, "isMe")? == Value::Bool(true)) {
            continue;
        }
        let ty = or_else(index(&index(&n, "state")?, "type")?);
        if ty == Value::str("completed") || ty == Value::str("canceled") {
            continue;
        }
        let name = or_else(index(&index(&n, "state")?, "name")?);
        if downcase(&name)?.contains("blocked") {
            continue;
        }
        let mut blocked = false;
        for l in each(&index(&index(&n, "labels")?, "nodes")?) {
            blocked |= downcase(&index(&l, "name")?)? == "blocked";
        }
        if blocked {
            continue;
        }
        out.push_str(&index(&n, "identifier")?.interp());
        out.push('\t');
        out.push_str(&index(&n, "title")?.interp());
        out.push('\n');
    }
    // the bash's $(...) dropped the trailing newlines
    Ok(out.trim_end_matches('\n').to_string())
}

/// jq `.key`: null on null, an error on anything but an object.
fn index(v: &Value, key: &str) -> Result<Value, ()> {
    match v {
        Value::Obj(_) => Ok(v.get(key).cloned().unwrap_or(Value::Null)),
        Value::Null => Ok(Value::Null),
        _ => Err(()),
    }
}

/// jq `.[]?`.
fn each(v: &Value) -> Vec<Value> {
    match v {
        Value::Arr(a) => a.clone(),
        Value::Obj(o) => o.iter().map(|(_, x)| x.clone()).collect(),
        _ => Vec::new(),
    }
}

/// jq `. // ""`.
fn or_else(v: Value) -> Value {
    if v.truthy() {
        v
    } else {
        Value::str("")
    }
}

/// jq `ascii_downcase`: strings only.
fn downcase(v: &Value) -> Result<String, ()> {
    v.as_str().map(str::to_ascii_lowercase).ok_or(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn alts(p: &str, id: &str) -> Vec<Vec<u8>> {
        alternatives(p, id.rsplit('-').next().unwrap(), id)
    }

    #[test]
    fn a_ticket_id_ends_at_a_separator() {
        let a = alts("WG", "WG-1");
        assert!(opens_with(b"wg-1", &a, b"-_."));
        assert!(opens_with(b"wg-1_x", &a, b"-_."));
        assert!(!opens_with(b"wg-18-x", &a, b"-_."));
        assert!(head_names("x\trefs/heads/WG-1", &a));
        assert!(head_names("x\trefs/heads/me/sub/wg-1.fix", &a));
        assert!(!head_names("x\trefs/heads/wg-18", &a));
        assert!(!head_names("x\trefs/heads/xwg-1", &a));
        assert!(!head_names("x\trefs/tags/wg-1", &a));
    }

    #[test]
    fn every_prefix_names_the_ticket() {
        let a = alts("WG\nOLD", "WG-4");
        assert!(head_names("x\trefs/heads/old-4-thing", &a));
        assert_eq!(alts("", "AH-3"), vec![b"ah-3".to_vec()]);
    }

    #[test]
    fn forge_env_is_env_locals_gh_token_unless_a_user_is_declared() {
        let o = |s: &str| OsString::from(s);
        let ws = vec![
            (o("GH_TOKEN"), o("tok-ws")),
            (o("GH_HOST"), o("ghe.example.com")),
            (o("GH_CONFIG_DIR"), o("/elsewhere")),
            (o("GH_ENTERPRISE_TOKEN"), o("tok-ghe")),
            (o("GIT_ASKPASS"), o("/askpass")),
            (o("GIT_SSH_COMMAND"), o("ssh -i k")),
            (o("FORGEJO_TOKEN"), o("fj")),
            (o("LINEAR_API_KEY"), o("lin")),
        ];
        let none = |_: &OsString| None;
        assert_eq!(
            forge_env_over(&ws, false, none),
            vec![("GH_TOKEN".to_string(), "tok-ws".to_string())]
        );
        // the declared github.user's token wins
        assert!(forge_env_over(&ws, true, none).is_empty());
        // this process's own token already: not repeated
        let own = |k: &OsString| (k == "GH_TOKEN").then(|| o("tok-ws"));
        assert!(forge_env_over(&ws, false, own).is_empty());
    }

    #[test]
    fn open_work_filters_like_the_jq() {
        let doc = r#"{"data":{"issues":{"nodes":[
          {"identifier":"A-1","title":"t","assignee":null,"state":{"name":"Ready","type":"unstarted"},"labels":{"nodes":[]}},
          {"identifier":"A-2","title":"t","assignee":{"isMe":false}},
          {"identifier":"A-3","title":"t","state":{"type":"completed"}},
          {"identifier":"A-4","title":"t","state":{"name":"Is BLOCKED"}},
          {"identifier":"A-5","title":"t","labels":{"nodes":[{"name":"Blocked"}]}},
          {"identifier":"A-6"}]}}}"#;
        assert_eq!(open_work(doc), Ok("A-1\tt\nA-6\tnull".to_string()));
        assert_eq!(open_work(r#"{"data":"x"}"#), Err(()));
        assert_eq!(
            open_work(r#"{"data":{"issues":{"nodes":[{"assignee":"x"}]}}}"#),
            Err(())
        );
        assert_eq!(open_work("{}"), Ok(String::new()));
        assert_eq!(open_work(""), Ok(String::new()));
        assert_eq!(open_work("nope"), Err(()));
    }

    // A ticket row with no identifier: its title is not read as one.
    #[test]
    fn a_ticket_row_with_no_identifier_keeps_its_title_in_the_title_cell() {
        assert_eq!(
            issue_rows("\tSome title\nA-1\tt"),
            [
                vec!["".to_string(), "Some title".to_string()],
                vec!["A-1".to_string(), "t".to_string()]
            ]
        );
    }

    // A product whose mode line has no mode: the source is not read as the mode.
    #[test]
    fn a_mode_line_with_no_mode_keeps_its_source_out_of_the_mode() {
        assert_eq!(mode_of("\tconfig.yaml"), "");
        assert_eq!(mode_of("auto\tworkspace.yaml"), "auto");
    }
}
