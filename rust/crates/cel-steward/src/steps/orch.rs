//! `orchestrators`, `orch_pool` and `stale_orchestrators` (were lib/steward.sh
//! `_steward_orchestrators`, `_steward_orch_pool` and
//! `_steward_stale_orchestrators`); the orchestrators step keeps a product's
//! lead up at its end (was `_steward_leads`).
//!
//! Through the bridge, because the rules live in other bash: the registry and
//! the workspace's products with each one's resolved `orchestrator:` mode, home
//! and lead, read once per workspace (`ws_orchestrator_modes`, `ws_product_facts`;
//! a home is checked with `ws_product_home_check`, and the lead rule is
//! `ws_lead_wanted`'s, which `cel ws up` follows too), agent names
//! (`_run_agent_name`), the launches themselves (`_steward_launch_orch`,
//! `_steward_launch_lead`, their own functions so a suite can replace them),
//! the owner cards that cover an agent (`_steward_owner_card`), omp's usage
//! document (`_sub_omp_usage`), the launch-line comparison
//! (`run_stale_orchestrators`) and the build (`cel_build_sha`).

use super::{split_words, tab_cells, Step};
use crate::say::{err, ok, warn};
use crate::state::window;
use crate::{End, Tick};
use cel_format::json::{self, Value};
use std::collections::HashMap;

pub(crate) fn orchestrators(t: &mut Tick) -> End {
    end(orchestrators_(t))
}
pub(crate) fn pool(t: &mut Tick) -> End {
    end(pool_(t))
}
pub(crate) fn stale(t: &mut Tick) -> End {
    end(stale_(t))
}

fn end(r: Step<()>) -> End {
    match r {
        Ok(()) => End::Ok,
        Err(e) => e,
    }
}

/// `.result.agents[]?`: Err where jq fails (indexing something that is not
/// an object - the `?` covers only the iteration).
fn agents_of(v: &Value) -> Result<Vec<Value>, ()> {
    let index = |v: &Value, k: &str| match v {
        Value::Obj(_) => Ok(v.get(k).cloned().unwrap_or(Value::Null)),
        Value::Null => Ok(Value::Null),
        _ => Err(()),
    };
    let list = index(&index(v, "result")?, "agents")?;
    Ok(match list {
        Value::Arr(a) => a,
        Value::Obj(o) => o.into_iter().map(|(_, x)| x).collect(),
        _ => Vec::new(),
    })
}

/// The first line of the registry (`registry_names | head -n1`).
fn first_ws(t: &mut Tick) -> Step<String> {
    let names = t.ask(&["registry_names"])?.out;
    Ok(names.split('\n').next().unwrap_or("").to_string())
}

/// `_steward_owner_card <ws> <agent> <product>` as `card="$(...)"` took it:
/// "<id>\t<title>" or nothing; a failure ends the step.
fn owner_card(t: &mut Tick, ws: &str, agent: &str, product: &str) -> Step<String> {
    let r = t.ask(&["_steward_owner_card", ws, agent, product])?;
    if !r.ok() {
        return Err(End::Fail(r.status));
    }
    Ok(r.out)
}

/// `${card%%$'\t'*}` and `${card#*$'\t'}`.
fn card_parts(card: &str) -> (&str, &str) {
    card.split_once('\t').unwrap_or((card, card))
}

/// A workspace as the pass reads it, once (b281): its registry name and
/// directory, its products (`ws_product_facts`: each one's home and lead, from
/// the committed workspace.yaml), and every product's mode with where it came
/// from (`ws_orchestrator_modes`: one read for the workspace, the box's merged
/// overlay included, where each product used to read it on its own).
struct Ws {
    ws: String,
    wsdir: String,
    products: Vec<Product>,
    modes: HashMap<String, (String, String)>,
}

/// One product's facts: its home (`ws_product_home`) and its lead
/// (`ws_product_lead`), as the committed file gives them.
struct Product {
    name: String,
    home: String,
    lead: String,
}

impl Ws {
    /// The product's mode and its source, as `ws_orchestrator_mode` gives
    /// them; empty when the answer had no line for it.
    fn mode_of(&self, product: &str) -> (&str, &str) {
        self.modes
            .get(product)
            .map_or(("", ""), |(m, s)| (m.as_str(), s.as_str()))
    }
}

/// The workspaces the pass acts on, each read once. A registry name whose
/// workspace.yaml is not a file is left out.
fn read_workspaces(t: &mut Tick) -> Step<Vec<Ws>> {
    let mut out = Vec::new();
    for ws in t.registry_names()? {
        let Some(wsdir) = t.registry_path(&ws)? else {
            continue;
        };
        if !std::path::Path::new(&wsdir)
            .join("workspace.yaml")
            .is_file()
        {
            continue;
        }
        let modes_text = t.ask(&["ws_orchestrator_modes", &wsdir])?.out;
        let mut modes = HashMap::new();
        for line in modes_text.lines() {
            let f: Vec<&str> = line.split('\t').collect();
            if let [name, mode, src, ..] = f[..] {
                modes
                    .entry(name.to_string())
                    .or_insert((mode.to_string(), src.to_string()));
            }
        }
        let facts_text = t.ask(&["ws_product_facts", &wsdir])?.out;
        let mut products = Vec::new();
        for line in facts_text.lines() {
            let f: Vec<&str> = line.split('\t').collect();
            if let [name, home, lead] = f[..] {
                products.push(Product {
                    name: name.to_string(),
                    home: home.to_string(),
                    lead: lead.to_string(),
                });
            }
        }
        out.push(Ws {
            ws,
            wsdir,
            products,
            modes,
        });
    }
    Ok(out)
}

/// `ws_lead_wanted`, from the facts: the product opted in (lead: true), its
/// agent is one the steward keeps up (mode auto), and this login is its home.
/// The home is checked only where one is named (with none, the check passes).
fn lead_wanted(t: &mut Tick, w: &Ws, pr: &Product) -> Step<bool> {
    if pr.lead != "true" || w.mode_of(&pr.name).0 != "auto" {
        return Ok(false);
    }
    if pr.home.is_empty() {
        return Ok(true);
    }
    Ok(t.ask(&["ws_product_home_check", &w.wsdir, &pr.name])?.ok())
}

/// Starting an orchestrator is MECHANICAL, so the steward does it rather than
/// root. A product declaring `orchestrator: auto` is a standing instruction
/// to have one. An empty roster means herdr did not answer, not that every
/// orchestrator died - launching one per product on a transport failure would
/// fill the box with duplicate orchestrators.
fn orchestrators_(t: &mut Tick) -> Step<()> {
    let roster = match json::parse(&t.agents) {
        Ok(v) => match agents_of(&v) {
            Ok(a) => a,
            Err(()) => return Ok(()),
        },
        Err(_) => return Ok(()),
    };
    if roster.is_empty() {
        return Ok(());
    }
    let wss = read_workspaces(t)?;
    for w in &wss {
        let ws = w.ws.clone();
        let wsdir = w.wsdir.clone();
        for pr in &w.products {
            let p = pr.name.clone();
            // THE SAME RESOLVED VALUE `up` ACTS ON: both read the mode that
            // ws_orchestrator_modes gives. Only `auto` is ever started.
            let (mode, src) = w.mode_of(&p);
            let r = t.ask(&["_run_agent_name", &format!("{p}-orch")])?;
            if !r.ok() {
                return Err(End::Fail(r.status));
            }
            let want = r.out;
            let key = format!("orch-ensure-{p}");
            if mode != "auto" {
                // Nobody asked for this one to be started, so its absence is
                // not a fault - any fault raised earlier comes down with a
                // sentence that says what is actually true.
                t.inbox.clear(
                    &ws,
                    &key,
                    &format!("{ws}/{p} is set to manual; nothing will start it automatically ({mode} via {src})"),
                    "root",
                );
                continue;
            }
            // NOT THIS LOGIN'S TO START: somebody else's product is not a
            // fault, so nothing is said or raised - and a start fault raised
            // before the home was set comes down.
            // With no home set there is nothing to check (ws_product_home_check
            // passes), so it is asked only where a home is named.
            if !pr.home.is_empty() && !t.ask(&["ws_product_home_check", &wsdir, &p])?.ok() {
                let home = pr.home.clone();
                t.inbox.clear(
                    &ws,
                    &key,
                    &format!("{ws}/{p} runs on another login (products[].home: {home}) - this box does not start {want}"),
                    "root",
                );
                continue;
            }
            let mut live = 0;
            for a in &roster {
                match a {
                    Value::Obj(_) | Value::Null => {}
                    _ => return Err(End::Fail(5)),
                }
                if a.get("name") == Some(&Value::str(want.as_str())) {
                    live += 1;
                }
            }
            // It came back: whatever the steward raised about it is no longer true.
            if live != 0 {
                t.inbox
                    .clear(&ws, &key, &format!("{want} is back on the roster"), "root");
                continue;
            }
            // A SANDBOXED ORCHESTRATOR IS THE PRODUCT'S, NOT A MISSING ONE (b153): while
            // cel sandbox says its sandbox is running, or stopped and resumable by mail,
            // no host orchestrator is started beside it. Gone for good (destroyed, the
            // owner's stop, past its end of life, its maximum lifetime) it starts on the
            // host, and says why; sandboxes that cannot be read are no evidence either way.
            let sandbox = t.ask(&["sandbox_orchestrator_present", &want, &ws])?;
            let sandbox_why = sandbox.out.trim().to_string();
            match sandbox.status {
                0 => {
                    t.inbox.clear(
                        &ws,
                        &key,
                        &format!("{want} runs in a sandbox ({sandbox_why})"),
                        "root",
                    );
                    continue;
                }
                1 => {}
                _ => {
                    warn(&format!("{want} for {ws}/{p}: its sandboxes cannot be read (cel sandbox list) - no orchestrator is started until they can"));
                    continue;
                }
            }
            // A DEATH LEFT DOWN FOR A PERSON STAYS DOWN (steps/dead.rs): its
            // second death inside an hour, or a restart that failed. Root
            // has the item and the line; starting it here every half hour
            // would be the crash loop that item ended.
            if super::dead::held(t, &want) {
                warn(&format!("{want} died and was left down for a person - root has the item and the line that resumes it; not started automatically"));
                continue;
            }
            // An orchestrator that crash-loops would otherwise be relaunched
            // every tick, which is a fork bomb at five-minute cadence.
            if !t.state.due(&format!("orch-ensure-{ws}-{p}"), 1800) {
                continue;
            }
            if t.ok(&["_steward_launch_orch", &p, &ws])? {
                // Its sandbox is gone for good, or the owner stopped it: the host one is the only one left.
                let why = if sandbox_why.is_empty() {
                    String::new()
                } else {
                    format!("; {sandbox_why}, so the host starts it")
                };
                ok(&format!("started {want} - {ws}/{p} resolves orchestrator: auto (via {src}) and had no live pane{why} (retried at most every 30m)"));
                t.inbox
                    .clear(&ws, &key, &format!("{want} was started again"), "root");
                continue;
            }
            let card = owner_card(t, &ws, &want, &p)?;
            if !card.is_empty() {
                // The owner has the question; root gains nothing from the
                // alarm too, and one already raised comes down saying why.
                let (id, title) = card_parts(&card);
                warn(&format!("{want} will not start for {ws}/{p} and waits on owner decision {id} - no alert while that card is open"));
                t.inbox.clear(
                    &ws,
                    &key,
                    &format!("{want} will not start, and that waits on open owner decision {id} ({title}) - no alert while the card is open"),
                    "root",
                );
            } else {
                err(&format!("could not start {want} for {ws}/{p} - cel agent start orchestrator --product {p} --workspace {ws} (retried at most every 30m)"));
                // Once per change: the retry every half hour is not news to root.
                t.inbox.raise_on_change(
                    &ws,
                    &key,
                    "blocked",
                    &format!("steward: {ws}/{p} resolves orchestrator: auto (via {src}) and {want} will not start - cel agent start orchestrator --product {p} --workspace {ws}"),
                );
            }
        }
    }
    // A product's lead is kept up beside its agent, once the products'
    // agents are done.
    leads(t, &roster, &wss)
}

/// A PRODUCT'S LEAD IS KEPT UP THE SAME WAY, beside its product's agent:
/// where the product opts in (products[].lead: true) AND its agent is one the
/// steward keeps up (orchestrator: auto, on this login) - `ws_lead_wanted`.
/// Every other product is left alone: nothing is started, said or raised, and
/// a start fault raised while it had a lead comes down. The same half-hour
/// retry window and owner-card quiet as the product's agent. The roster is
/// the orchestrators step's, never empty here.
fn leads(t: &mut Tick, roster: &[Value], wss: &[Ws]) -> Step<()> {
    for w in wss {
        let ws = w.ws.clone();
        for pr in &w.products {
            let p = pr.name.clone();
            let r = t.ask(&["_run_agent_name", &format!("{p}-lead")])?;
            if !r.ok() {
                return Err(End::Fail(r.status));
            }
            let want = r.out;
            let key = format!("lead-ensure-{p}");
            if !lead_wanted(t, w, pr)? {
                t.inbox.clear(
                    &ws,
                    &key,
                    &format!("{ws}/{p}'s lead is not this box's to keep up (no lead: true, its agent is not orchestrator: auto, or it runs on another login) - nothing starts {want}"),
                    "root",
                );
                continue;
            }
            let mut live = 0;
            for a in roster {
                match a {
                    Value::Obj(_) | Value::Null => {}
                    _ => return Err(End::Fail(5)),
                }
                if a.get("name") == Some(&Value::str(want.as_str())) {
                    live += 1;
                }
            }
            if live != 0 {
                t.inbox
                    .clear(&ws, &key, &format!("{want} is back on the roster"), "root");
                continue;
            }
            if !t.state.due(&format!("lead-ensure-{ws}-{p}"), 1800) {
                continue;
            }
            if t.ok(&["_steward_launch_lead", &p, &ws])? {
                ok(&format!("started {want} - {ws}/{p} has lead: true and orchestrator: auto, and its lead had no live pane (retried at most every 30m)"));
                t.inbox
                    .clear(&ws, &key, &format!("{want} was started again"), "root");
                continue;
            }
            let card = owner_card(t, &ws, &want, &p)?;
            if !card.is_empty() {
                let (id, title) = card_parts(&card);
                warn(&format!("{want} will not start for {ws}/{p} and waits on owner decision {id} - no alert while that card is open"));
                t.inbox.clear(
                    &ws,
                    &key,
                    &format!("{want} will not start, and that waits on open owner decision {id} ({title}) - no alert while the card is open"),
                    "root",
                );
            } else {
                err(&format!("could not start {want} for {ws}/{p} - cel agent start lead --product {p} --workspace {ws} (retried at most every 30m)"));
                t.inbox.raise_on_change(
                    &ws,
                    &key,
                    "blocked",
                    &format!("steward: {ws}/{p} has lead: true and orchestrator: auto, and {want} will not start - cel agent start lead --product {p} --workspace {ws}"),
                );
            }
        }
    }
    Ok(())
}

/// `a // b` along a path: the value when every step indexes an object (or
/// null) and it is neither null nor false; jq's errors there are suppressed.
fn alt<'a>(v: &'a Value, path: &[&str]) -> Option<&'a Value> {
    let mut cur = v;
    for k in path {
        match cur {
            Value::Obj(_) => cur = cur.get(k)?,
            _ => return None,
        }
    }
    cur.truthy().then_some(cur)
}

/// One row of `run_stale_orchestrators`: `name ws detail command status role
/// product`, of which the first four are read here. An empty detail is an
/// empty cell and keeps the command in its place.
fn stale_cells(l: &str) -> Vec<String> {
    tab_cells(l, 4)
}

/// `(x // [])[]?`.
fn each(v: Option<&Value>) -> Vec<&Value> {
    match v {
        Some(Value::Arr(a)) => a.iter().collect(),
        Some(Value::Obj(o)) => o.iter().map(|(_, x)| x).collect(),
        _ => Vec::new(),
    }
}

/// `anth`: the element's provider, lower-cased, is anthropic or claude; None
/// where jq fails (a provider that is not a string).
fn anth(v: &Value) -> Option<bool> {
    let p = match alt(v, &["provider"]) {
        None => String::new(),
        Some(Value::Str(s)) => s.to_ascii_lowercase(),
        Some(_) => return None,
    };
    Some(p == "anthropic" || p == "claude")
}

/// A credential's fullest window, as `(.amount.usedFraction // 0) * 100`
/// reduced by `max`: a number, or a string (jq repeats a string, and strings
/// sort above numbers).
#[derive(Clone, Copy, PartialEq)]
enum Pct {
    N(f64),
    S,
}

fn num(v: &Value) -> Option<f64> {
    match v {
        Value::Num(n) => n.parse().ok(),
        _ => None,
    }
}

/// `\(n)` for a whole number, as jq prints one.
fn whole(n: f64) -> String {
    if n.abs() < 1e17 {
        format!("{}", n as i64)
    } else {
        format!("{n}")
    }
}

/// The pool's verdict, as the jq program computed it: (hot, dead), or None
/// when jq would have failed (nothing is said then).
fn verdict(raw: &str, warn: &str) -> Option<(String, String)> {
    let doc = json::parse(raw).ok()?;
    let warn_v = json::parse(warn).ok()?;
    let w = num(&warn_v)?;
    let mut live: Vec<(String, Pct)> = Vec::new();
    for r in each(alt(&doc, &["reports"])) {
        if !anth(r)? {
            continue;
        }
        let who = alt(r, &["metadata", "email"])
            .or_else(|| alt(r, &["metadata", "accountId"]))
            .map(Value::interp)
            .unwrap_or_else(|| "?".into());
        let mut pct: Option<Pct> = None;
        for l in each(alt(r, &["limits"])) {
            if !matches!(l, Value::Obj(_)) {
                continue;
            }
            if alt(l, &["scope", "tier"]).is_some() || alt(l, &["scope", "modelId"]).is_some() {
                continue;
            }
            let win = alt(l, &["window", "id"]).or_else(|| alt(l, &["scope", "windowId"]));
            if !matches!(win, Some(Value::Str(s)) if s == "5h" || s == "7d") {
                continue;
            }
            let p = match alt(l, &["amount", "usedFraction"]) {
                None => Pct::N(0.0),
                Some(Value::Num(n)) => Pct::N(n.parse::<f64>().ok()? * 100.0),
                Some(Value::Str(_)) => Pct::S,
                Some(_) => return None,
            };
            pct = Some(match (pct, p) {
                (None, p) => p,
                (Some(Pct::S), _) | (_, Pct::S) => Pct::S,
                (Some(Pct::N(a)), Pct::N(b)) => Pct::N(a.max(b)),
            });
        }
        live.push((who, pct.unwrap_or(Pct::N(0.0))));
    }
    let mut dead: Vec<Value> = Vec::new();
    for d in each(alt(&doc, &["disabledCredentials"])) {
        if !anth(d)? {
            continue;
        }
        dead.push(
            alt(d, &["email"])
                .or_else(|| alt(d, &["accountId"]))
                .cloned()
                .unwrap_or_else(|| Value::str("?")),
        );
    }
    // `unique`: jq's order (numbers below strings), duplicates once
    dead.sort_by(|a, b| {
        let rank = |v: &Value| match v {
            Value::Null => 0,
            Value::Bool(false) => 1,
            Value::Bool(true) => 2,
            Value::Num(_) => 3,
            Value::Str(_) => 4,
            Value::Arr(_) => 5,
            Value::Obj(_) => 6,
        };
        rank(a).cmp(&rank(b)).then_with(|| match (a, b) {
            (Value::Num(x), Value::Num(y)) => x
                .parse::<f64>()
                .unwrap_or(0.0)
                .total_cmp(&y.parse::<f64>().unwrap_or(0.0)),
            (Value::Str(x), Value::Str(y)) => x.as_bytes().cmp(y.as_bytes()),
            _ => std::cmp::Ordering::Equal,
        })
    });
    dead.dedup();
    let hot_all = !live.is_empty()
        && live.iter().all(|(_, p)| match p {
            Pct::N(n) => *n >= w,
            Pct::S => true,
        });
    let hot = if hot_all {
        let mut parts = Vec::new();
        for (who, p) in &live {
            match p {
                Pct::N(n) => parts.push(format!("{who} {}%", whole(n.floor()))),
                Pct::S => return None,
            }
        }
        format!(
            "every live credential is at or above {}% of its 5h or 7d window ({})",
            warn_v.interp(),
            parts.join(", ")
        )
    } else {
        String::new()
    };
    let dead = dead
        .iter()
        .map(|d| match d {
            Value::Null => Some(String::new()),
            Value::Arr(_) | Value::Obj(_) => None,
            v => Some(v.interp()),
        })
        .collect::<Option<Vec<_>>>()?
        .join(", ");
    Some((hot, dead))
}

/// THE ORCHESTRATORS' OWN POOL. The orchestrators run omp on omp's OWN
/// Anthropic credentials, not the gateway, so the pool is judged as a pool:
/// ONE item to root when every live credential is at or above the threshold
/// on its unscoped 5h or 7d window, resolved when that stops being true.
/// A DISABLED CREDENTIAL IS ITS OWN ITEM, SAID ONCE PER CHANGE: it comes back
/// only when the owner runs `omp login anthropic` at a terminal.
fn pool_(t: &mut Tick) -> Step<()> {
    let ws = first_ws(t)?;
    if ws.is_empty() {
        return Ok(());
    }
    let r = t.ask(&["_sub_omp_usage"])?;
    if !r.ok() {
        return Err(End::Fail(r.status));
    }
    if r.out.is_empty() {
        return Ok(());
    }
    let warn_pct = std::env::var("CEL_ORCH_POOL_WARN_PCT")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "85".into());
    // An unreadable answer is NO EVIDENCE, not headroom: clearing on it would
    // take down a true warning the first time omp changed its document shape.
    let Some((hot, dead)) = verdict(&r.out, &warn_pct) else {
        return Ok(());
    };
    if !hot.is_empty() {
        warn(&format!("orchestrator pool: {hot}"));
        if t.state.due("orch-pool", window()) {
            t.inbox.raise(&ws, "orch-pool", "blocked", &format!("steward: the orchestrators' Claude pool (omp's anthropic credentials) is nearly out - {hot}. When it is spent, orchestrator turns wait for the reset."));
        }
    } else {
        t.inbox.clear(
            &ws,
            "orch-pool",
            "the orchestrators' Claude pool has headroom again",
            "root",
        );
    }
    if !dead.is_empty() {
        warn(&format!(
            "orchestrator pool: disabled in omp: {dead} - re-login with: omp login anthropic"
        ));
        t.inbox.raise_on_change(&ws, "orch-pool-login", "blocked", &format!("steward: omp has disabled the orchestrators' anthropic credential(s) {dead} - orchestrators run without them until the owner signs back in at a terminal: omp login anthropic"));
    } else {
        t.inbox.clear(
            &ws,
            "orch-pool-login",
            "omp's anthropic credentials are all signed in again",
            "root",
        );
    }
    Ok(())
}

/// `cut -f<n>`: the field, or the whole line when it holds no tab.
fn cut(l: &str, n: usize) -> &str {
    if !l.contains('\t') {
        return l;
    }
    l.split('\t').nth(n - 1).unwrap_or("")
}

/// OLDER LAUNCH LINES: reported once per orchestrator and difference - ONCE
/// PER CHANGE, not once per build. Every `cel update` is a new build, and a
/// difference it did not change said again after each one is noise. One key
/// per agent (agent, workspace, difference): a new difference replaces its
/// old key, and is news. An open owner card suppresses only the agent it
/// names; closing the card makes an unresolved difference actionable again.
fn stale_(t: &mut Tick) -> Step<()> {
    let dir = match std::env::var("CEL_UPDATE_DIR")
        .ok()
        .filter(|v| !v.is_empty())
    {
        Some(d) => std::path::PathBuf::from(d),
        None => std::env::var("XDG_DATA_HOME")
            .ok()
            .filter(|v| !v.is_empty())
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| {
                std::path::PathBuf::from(std::env::var("HOME").unwrap_or_default())
                    .join(".local/share")
            })
            .join("cel/update"),
    };
    let marker = dir.join("orch-stale-reported");
    let b = t.ask(&["cel_build_sha"])?;
    if !b.ok() {
        return Err(End::Fail(b.status));
    }
    let build = b.out;
    let r = t.ask(&["run_stale_orchestrators"])?;
    if !r.ok() {
        return Err(End::Fail(r.status));
    }
    // A launch line that could not be judged because a read failed (b302) comes as an "unjudged" row: it is said here,
    // in the steward's own log, and is never a stale row. Nothing is recorded or raised for it, so the next pass judges
    // it again.
    let mut stale_rows: Vec<&str> = Vec::new();
    for l in r.out.split('\n').filter(|l| !l.is_empty()) {
        match l.strip_prefix("unjudged\t") {
            Some(rest) => {
                let f = stale_cells(rest);
                warn(&format!("{} ({}) {}", f[0], f[1], f[2]));
            }
            None => stale_rows.push(l),
        }
    }
    let rows = stale_rows.join("\n");
    if rows.is_empty() {
        return Ok(());
    }
    // Keys are agent<TAB>ws<TAB>difference. A marker from before this carried
    // the build in front; its keys are kept without it.
    let mut seen: Vec<String> = std::fs::read_to_string(&marker)
        .unwrap_or_default()
        .lines()
        .filter_map(|l| {
            let f: Vec<&str> = l.split('\t').collect();
            match (l.is_empty(), f.len()) {
                (false, 4) => Some(f[1..].join("\t")),
                (false, 3) => Some(l.to_string()),
                _ => None,
            }
        })
        .collect();
    let mut actionable: Vec<[String; 4]> = Vec::new();
    let mut covered: Vec<(String, String)> = Vec::new();
    for l in rows.split('\n') {
        let f = stale_cells(l);
        let (agent, ws) = (&f[0], &f[1]);
        if agent.is_empty() {
            continue;
        }
        let product = agent.strip_suffix("-orch").unwrap_or(agent);
        let card = owner_card(t, ws, agent, product)?;
        if !card.is_empty() {
            covered.push((agent.clone(), ws.clone()));
            // Forget its report while covered: closing the card must make the
            // still-stale launch actionable again.
            seen.retain(|s| {
                let mut k = s.split('\t');
                (k.next().unwrap_or(""), k.next().unwrap_or("")) != (agent.as_str(), ws.as_str())
            });
            warn(&format!(
                "{agent} waits on owner decision {} - no launch-line alert while that card is open",
                card_parts(&card).0
            ));
            continue;
        }
        actionable.push([f[0].clone(), f[1].clone(), f[2].clone(), f[3].clone()]);
    }
    let mut fresh: Vec<String> = Vec::new();
    for a in &actionable {
        let key = format!("{}\t{}\t{}", a[0], a[1], a[2]);
        if seen.contains(&key) {
            continue;
        }
        fresh.push(key);
    }
    let mut wss: Vec<&str> = rows.split('\n').map(|l| cut(l, 2)).collect();
    wss.sort_unstable_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
    wss.dedup();
    let wss: Vec<String> = split_words(&wss.join("\n"));
    for ws in &wss {
        let mine: Vec<&[String; 4]> = actionable.iter().filter(|a| a[1] == *ws).collect();
        if mine.is_empty() {
            t.inbox.clear(
                ws,
                "orch-stale",
                &format!("stale launch differences in {ws} wait on open owner decisions - no launch-line alert while those cards are open"),
                "root",
            );
            continue;
        }
        let what: Vec<String> = mine
            .iter()
            .map(|a| format!("{} runs an older launch line ({})", a[0], a[2]))
            .collect();
        // awk's $4 of the row: the restart command alone, never the fields
        // run_stale_orchestrators writes after it (status, role, product)
        let how: Vec<&str> = mine
            .iter()
            .map(|a| a[3].split('\t').next().unwrap_or(""))
            .collect();
        let msg = format!("{} - {}", what.join("; "), how.join("; "));
        let full = format!("steward: after the update to {build}, {msg}");
        if fresh
            .iter()
            .any(|k| k.split('\t').nth(1) == Some(ws.as_str()))
        {
            warn(&msg);
            t.inbox.raise(ws, "orch-stale", "status", &full);
        } else if covered.iter().any(|(_, w)| w == ws)
            && matches!(
                t.inbox.open_fp(ws, "orch-stale", "steward", "root"),
                Some(Some(_))
            )
        {
            // An aggregate already open must stop naming a newly covered
            // agent, without silencing another agent or repeating an
            // unchanged warning.
            t.inbox.raise_on_change(ws, "orch-stale", "status", &full);
        }
    }
    if std::fs::create_dir_all(&dir).is_err() {
        return Ok(());
    }
    // A fresh key replaces every older key of its agent.
    let gone: Vec<(&str, &str)> = fresh
        .iter()
        .map(|k| {
            let mut f = k.split('\t');
            (f.next().unwrap_or(""), f.next().unwrap_or(""))
        })
        .collect();
    let mut text = String::new();
    for s in &seen {
        let mut f = s.split('\t');
        let k = (f.next().unwrap_or(""), f.next().unwrap_or(""));
        if s.is_empty() || gone.contains(&k) {
            continue;
        }
        text.push_str(s);
        text.push('\n');
    }
    for k in &fresh {
        text.push_str(k);
        text.push('\n');
    }
    // A marker that cannot be replaced costs one repeated report next time;
    // ending the tick here would skip every later step, every tick, for as
    // long as the folder stays unwritable. So it is said, and the tick goes on.
    let mut tmp = marker.clone().into_os_string();
    tmp.push(".tmp");
    if std::fs::write(&tmp, text).is_ok() && std::fs::rename(&tmp, &marker).is_err() {
        let _ = std::fs::remove_file(&tmp);
        warn(&format!(
            "could not record the launch-line report in {} - it may be said again",
            marker.display()
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const USAGE: &str = r#"{"reports":[
      {"provider":"anthropic","metadata":{"email":"a@x"},"limits":[
        {"scope":{},"window":{"id":"5h"},"amount":{"usedFraction":0.9}},
        {"scope":{"tier":"opus"},"window":{"id":"7d"},"amount":{"usedFraction":1}}]},
      {"provider":"Claude","metadata":{"accountId":"b"},"limits":[
        {"scope":{"windowId":"7d"},"amount":{"usedFraction":0.86}}]},
      {"provider":"openai","limits":[]}],
     "disabledCredentials":[{"provider":"anthropic","email":"z@x"},{"provider":"anthropic","email":"c@x"},{"provider":"anthropic","email":"c@x"}]}"#;

    #[test]
    fn the_pool_is_hot_only_when_every_live_credential_is() {
        let (hot, dead) = verdict(USAGE, "85").unwrap();
        assert_eq!(
            hot,
            "every live credential is at or above 85% of its 5h or 7d window (a@x 90%, b 86%)"
        );
        assert_eq!(dead, "c@x, z@x");
        let (hot, _) = verdict(USAGE, "87").unwrap();
        assert_eq!(hot, "");
        // not JSON, or a threshold that is not a number: no verdict at all
        assert!(verdict("not json", "85").is_none());
        assert!(verdict(USAGE, "x").is_none());
        // a document of another shape is read as no credentials
        assert_eq!(
            verdict("[1]", "85").unwrap(),
            (String::new(), String::new())
        );
    }

    #[test]
    fn cut_keeps_a_line_without_a_tab_whole() {
        assert_eq!(cut("a\tb\tc", 2), "b");
        assert_eq!(cut("abc", 2), "abc");
        assert_eq!(cut("a\t\tc", 2), "");
    }

    // A stale orchestrator with no detail: its command stays the command.
    #[test]
    fn a_stale_row_with_no_detail_keeps_its_command_in_place() {
        let f = stale_cells(
            "x-orch\talpha\t\tcel agent start orchestrator --restart\tidle\tmanaged\tx",
        );
        assert_eq!(f[0], "x-orch");
        assert_eq!(f[1], "alpha");
        assert_eq!(f[2], "");
        assert_eq!(
            f[3].split('\t').next(),
            Some("cel agent start orchestrator --restart")
        );
    }
}
