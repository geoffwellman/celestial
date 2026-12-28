//! `cel sandbox <op>`: one JSON object on stdout per operation; a refusal is
//! one line on stderr and exit 1, a usage error exit 2.

use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::daytona::Api;
use crate::provider::{Any, Limits, Size, Spec};
use crate::receipt::{self, Caps, Receipt, State, Usage};
use crate::window::{self, Next};
use crate::{bail, bundle, ledger, paths, reaper, util, Error, Result};

const USAGE: &str = "usage: cel sandbox <op> ...
  create   --provider P --owner O [--workspace W] [--purpose job|agent] [--ttl MIN] [--idle MIN]
           [--max-usd N] [--image I] [--models a,b --max-requests N --max-tokens N [--token-ttl MIN] [--per-day]]
           [--agent NAME]   (an agent sandbox whose mail the lifecycle unit relays; needs --workspace)
           [--host-repo PATH]   (the host checkout its branches are saved into before it stops or goes)
  resolve  <id>                 status <id>            list [--owner O] [--all]
  exec     <id> [--timeout S] [--workdir /cel] -- <argv...>
  attach   <id> [--workdir /cel] [--window] [-- <argv...>]   (a terminal; default: the agent's tmux session;
           a stopped agent sandbox is resumed and its runtime started again first; --window is a lane's
           standing Rex window: never resumes a sandbox, waits while it is stopped, typing in it is use)
  terminfo <id>                 (this terminal's $TERM compiled into the sandbox's /cel/state/terminfo)
  put      <id> <local-file> <sandbox-path> [--mode 0644]
  get      <id> <sandbox-path> <local-file>
  stop|cost <id>                destroy <id> [--discard]
  resume   <id> [--owner]       (a sandbox the owner stopped - cel sandbox stop from his shell, or its
           provider on its own - resumes only by his start at the provider's dashboard, or --owner:
           the owner himself from his own terminal, a best effort that agents are refused)
  correct-stop <id>             (a stop of cel's that the reaper took for the owner's - its provider's stop of a
           sandbox its receipt said was running - put back as cel's: stopped_by host, mail wakes it again;
           the owner from his own terminal, alone (no agent, core included); prints the record before and after and what it changed)
  caps     <id> [--max-tokens N] [--max-requests N] [--per-day] [--token-ttl MIN] [--ttl MIN]
           [--max-usd N] [--only-raise]
           (a live sandbox's caps, under its receipt's lock: the token is not changed; --token-ttl
           and --ttl make the token and the sandbox last MIN minutes from now; --per-day counts
           tokens and requests per day; --only-raise keeps any cap that is already higher)
  save     <id> [--repo PATH]   (an agent sandbox's branches fetched into the host checkout as
           refs/cel-sandbox/<id>/heads/<branch> etc.; a stopped one is resumed for it and stopped again)
  set      <id> --host-repo PATH   (the owner, from his own terminal: the host checkout, a git
           checkout, an agent sandbox's work is saved into; agents are refused)
  stop     --all                (every running paid sandbox: the one-step stop the spend notices name)
  dispatch --provider P --repo PATH --to REQUESTER --cmd 'COMMAND' [--ref REF] [--result PATH]...
           [--owner O] [--workspace W] [--timeout S] [--ttl MIN] [--max-usd N] [--image I]
  collect  <id> --repo PATH --branch B --base REF --allow GLOB... [--allow-mode symlink|gitlink|exec]...
           [--max-bytes N] [--path P]
           [--pr --forge-repo NAME --title T [--body-file F] [--workspace W] [--remote origin] [--pr-base B]]
  reap     --once [--owner O]
  image    push --provider daytona [--timeout S] [--candidate]   (builds the agent snapshot; agent and
           offload creates boot it - not one built with --candidate, until a plain push names it)
           refresh --provider daytona [--timeout S] [--workspace W] [--auto]   (what cel update starts
           when the image recipe it installed is not the default's: builds its snapshot, boots one
           sandbox from it, runs claude, pi and cargo there, and only then makes it the default;
           a failure leaves the default as it was; --auto: cel update's own run, which tells root)
           status --provider daytona   (read-only, this host alone: the installed recipe's snapshot,
           the default one, and the last refresh that failed)
  provider-check --provider daytona   (read-only: what the account answers; makes and spends nothing)
  offload  check --provider P --repo PATH [--workspace W] [--image I]
           run --provider P --repo PATH --why TEXT --what LABEL [--subdir D] [--owner O] [--workspace W]
               [--artifact PATH]... [--artifact-to DIR] [--timeout S] [--image I] [--report FILE] -- <argv...>
           record --repo PATH --why TEXT --what LABEL --exit N --took S [--owner O]
           (the sandbox half of cel box offload, which decides and runs it)";

/// Parsed `--flag value` pairs (repeatable) and positionals; `--` ends flags.
struct Args {
    flags: BTreeMap<String, Vec<String>>,
    pos: Vec<String>,
    rest: Vec<String>,
}

/// Flags that take no value.
const SWITCHES: &[&str] = &[
    "--once",
    "--all",
    "--pr",
    "--only-raise",
    "--per-day",
    "--discard",
    "--candidate",
    "--auto",
    "--window",
];

/// `--owner` is a switch to `resume` (the owner himself), a value elsewhere.
fn parse(op: &str, args: &[String]) -> Result<Args> {
    let mut a = Args {
        flags: BTreeMap::new(),
        pos: Vec::new(),
        rest: Vec::new(),
    };
    let mut it = args.iter();
    while let Some(s) = it.next() {
        if s == "--" {
            a.rest = it.cloned().collect();
            break;
        }
        if let Some(f) = s.strip_prefix("--") {
            if SWITCHES.contains(&s.as_str()) || (op == "resume" && s == "--owner") {
                a.flags.entry(f.into()).or_default().push(String::new());
            } else {
                let v = it
                    .next()
                    .ok_or_else(|| Error(format!("{s} needs a value")))?;
                a.flags.entry(f.into()).or_default().push(v.clone());
            }
        } else {
            a.pos.push(s.clone());
        }
    }
    Ok(a)
}

impl Args {
    fn one(&self, f: &str) -> Option<&str> {
        self.flags.get(f).and_then(|v| v.last()).map(String::as_str)
    }
    fn need(&self, f: &str) -> Result<&str> {
        self.one(f)
            .ok_or_else(|| Error(format!("--{f} is required")))
    }
    fn all(&self, f: &str) -> Vec<String> {
        self.flags.get(f).cloned().unwrap_or_default()
    }
    fn has(&self, f: &str) -> bool {
        self.flags.contains_key(f)
    }
    fn num<T: std::str::FromStr>(&self, f: &str, default: T) -> Result<T> {
        match self.one(f) {
            None => Ok(default),
            Some(v) => v
                .parse()
                .map_err(|_| Error(format!("--{f}: not a number: {v}"))),
        }
    }
    fn id(&self) -> Result<&str> {
        match self.pos.first() {
            Some(id) if util::valid_id(id) => Ok(id),
            Some(id) => bail!("not a sandbox id: {id:?}"),
            None => bail!("a sandbox id is required"),
        }
    }
    /// Refuses flags this op does not take, so a typo is never ignored.
    fn only(&self, ok: &[&str]) -> Result<()> {
        if let Some(f) = self.flags.keys().find(|f| !ok.contains(&f.as_str())) {
            bail!("unknown option --{f}");
        }
        Ok(())
    }
}

pub fn main(args: &[String]) -> i32 {
    let Some((op, rest)) = args.split_first() else {
        eprintln!("{USAGE}");
        return 2;
    };
    if matches!(op.as_str(), "-h" | "--help" | "help") {
        println!("{USAGE}");
        return 0;
    }
    let a = match parse(op, rest) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("cel sandbox {op}: {e}\n{USAGE}");
            return 2;
        }
    };
    let rt = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("cel sandbox: {e}");
            return 1;
        }
    };
    let res = rt.block_on(async {
        if op == "attach" {
            return attach(&a).await;
        }
        match op.as_str() {
            "create" => create(&a).await,
            "resolve" => resolve(&a).await,
            "status" => status(&a).await,
            "list" => list(&a),
            "exec" => exec(&a).await,
            "put" => put(&a).await,
            "terminfo" => terminfo(&a).await,
            "get" => get(&a).await,
            "stop" => stop_resume(&a, true).await,
            "resume" => stop_resume(&a, false).await,
            "correct-stop" => correct_stop(&a).await,
            "destroy" => destroy(&a).await,
            "save" => save(&a).await,
            "set" => set(&a).await,
            "cost" => cost(&a).await,
            "caps" => caps(&a).await,
            "dispatch" => dispatch(&a).await,
            "collect" => collect(&a).await,
            "reap" => reap(&a).await,
            "image" => image(&a).await,
            "provider-check" => provider_check(&a).await,
            "offload" => offload(&a).await,
            _ => Err(Error(format!("unknown op {op:?}\n{USAGE}"))),
        }
    });
    // A terminal's stdin reader may still be blocked in its own thread.
    rt.shutdown_background();
    match res {
        // `attach` has said everything on the terminal it gave.
        Ok((Value::Null, code)) => code,
        Ok((v, code)) => {
            println!("{v}");
            code
        }
        Err(e) => {
            eprintln!("cel sandbox {op}: {e}");
            1
        }
    }
}

type Out = Result<(Value, i32)>;

fn ok(v: Value) -> Out {
    Ok((v, 0))
}

fn to_json<T: serde::Serialize>(v: &T) -> Value {
    serde_json::to_value(v).unwrap_or(Value::Null)
}

/// The receipt and its provider, ready for an operation on a live sandbox.
fn open(id: &str) -> Result<(Receipt, Any, String)> {
    let r = receipt::load(id)?;
    let p = Any::of(&r)?;
    let Some(pid) = r.provider_id.clone() else {
        bail!(
            "sandbox {id} is {} and has no provider id yet",
            r.state.as_str()
        );
    };
    Ok((r, p, pid))
}

/// Work may go on in this sandbox: it is running and under its hard cap.
fn ready_for_work(r: &Receipt) -> Result<()> {
    if r.state != State::Running {
        bail!("sandbox {} is {}", r.id, r.state.as_str());
    }
    if r.caps.max_usd > 0.0 {
        let spent = ledger::spent(&r.id)?;
        if spent >= r.caps.max_usd {
            bail!(
                "sandbox {} is at its cap: USD {spent:.2} of {:.2}",
                r.id,
                r.caps.max_usd
            );
        }
    }
    Ok(())
}

/// Work goes on in this sandbox (`ready_for_work`), and it is active for the
/// reaper's idle rule.
fn admit(r: &Receipt) -> Result<()> {
    ready_for_work(r)?;
    receipt::update(&r.id, |x| {
        x.last_active_at = util::now();
        Ok(())
    })?;
    Ok(())
}

struct NewBox {
    provider: String,
    owner: String,
    workspace: String,
    purpose: String,
    requester: Option<String>,
    ttl_min: u64,
    idle_min: u64,
    caps: Caps,
    image: Option<String>,
    token: Option<String>,
    agent: Option<String>,
    branch: Option<String>,
    host_repo: Option<String>,
    /// The size asked for (`--size`), in its words.
    size: Option<String>,
    /// The Daytona API it is made through, when its caller decided one
    /// (`image refresh`); else the one a new sandbox goes to.
    api: Option<Api>,
}

fn new_box(a: &Args, purpose: &str, owner: &str) -> Result<NewBox> {
    let ttl_min: u64 = a.num("ttl", 120)?;
    let mut caps = Caps {
        max_usd: a.num("max-usd", 0.0)?,
        ..Caps::default()
    };
    // A USD cap covers what the provider bills (compute) only: model spend
    // through the proxy has no price yet (R6), so the two are not offered
    // together rather than one silently not counting.
    if a.has("models") && a.has("max-usd") {
        bail!("--max-usd caps compute spend only; model requests are capped by --max-requests and --max-tokens - use one or the other until model pricing lands");
    }
    let mut token = None;
    if a.has("models") {
        caps.models = a
            .need("models")?
            .split(',')
            .filter(|m| !m.is_empty())
            .map(String::from)
            .collect();
        caps.max_requests = a.num("max-requests", 0)?;
        caps.max_tokens = a.num("max-tokens", 0)?;
        caps.token_expires_at = util::now() + 60 * a.num("token-ttl", ttl_min)?;
        if a.has("per-day") {
            caps.window_secs = DAY;
        }
        token = Some(format!("celsbx_{}", util::random_hex(32)?));
    }
    let workspace = a.one("workspace").unwrap_or("-").to_string();
    let agent = match a.one("agent") {
        None => None,
        Some(n) => {
            let n = cel_inbox::alias_norm(n);
            if n.is_empty() || matches!(n.as_str(), "all" | "root" | "owner") {
                bail!(
                    "--agent must name the agent itself, not {:?}",
                    a.one("agent").unwrap_or("")
                );
            }
            if purpose != "agent" || workspace == "-" {
                bail!(
                    "--agent needs --purpose agent and --workspace W: its mail is that workspace's"
                );
            }
            Some(n)
        }
    };
    Ok(NewBox {
        provider: a.need("provider")?.to_string(),
        owner: owner.to_string(),
        workspace,
        purpose: purpose.into(),
        requester: a.one("to").map(String::from),
        ttl_min,
        idle_min: a.num("idle", 0)?,
        caps,
        image: a.one("image").map(String::from),
        token,
        agent,
        branch: a.one("branch").map(String::from),
        host_repo: match a.one("host-repo") {
            None => None,
            Some(p) => Some(
                std::fs::canonicalize(p)
                    .map_err(|e| Error(format!("--host-repo {p}: {e}")))?
                    .display()
                    .to_string(),
            ),
        },
        size: a.one("size").map(String::from),
        api: None,
    })
}

/// Where a sandbox with a model token finds its model endpoint and token:
/// the variables local agents use, pointed at 127.0.0.1:8318 in the
/// sandbox, where its model link listens (link.rs).
const MODEL_ENV: &str = "/cel/state/model.env";
const MODEL_URL: &str = "http://127.0.0.1:8318";

/// The workspace's sandbox switch (lib/workspace.sh `ws_sandbox_allows`):
/// on for every workspace unless its workspace.yaml turns it off. A
/// workspace not in the registry, or none (`-`), has no switch to turn.
pub(crate) fn workspace_allows(ws: &str, provider: &str) -> Result<()> {
    if ws == "-" {
        return Ok(());
    }
    let Some(root) = std::env::var_os("CEL_ROOT") else {
        bail!("cannot read workspace {ws}'s sandbox setting: CEL_ROOT is not set (run through bin/cel)");
    };
    let script = r#". "$1/lib/registry.sh" && . "$1/lib/workspace.sh" || exit 3
d="$(registry_path "$2")" || exit 3
{ [ -n "$d" ] && [ -f "$d/workspace.yaml" ]; } || exit 0
ws_sandbox_allows "$d" "$3""#;
    let o = std::process::Command::new("bash")
        .arg("-c")
        .arg(script)
        .arg("cel-sandbox")
        .arg(&root)
        .args([ws, provider])
        .stdin(std::process::Stdio::null())
        .output()?;
    match o.status.code() {
        Some(0) => Ok(()),
        Some(1) => bail!(
            "workspace {ws}: {}",
            String::from_utf8_lossy(&o.stdout).trim()
        ),
        _ => bail!(
            "cannot read workspace {ws}'s sandbox setting: {}",
            String::from_utf8_lossy(&o.stderr).trim()
        ),
    }
}

/// The image a new sandbox boots. An agent or an offload run on Daytona
/// boots the agent image (`image push`: the one general image, which
/// builds Celestial) of the API it is made through, unless `--image` names
/// one, never the platform's default; a job keeps the default unless it
/// names one.
pub(crate) fn boot_image(image: Option<String>, p: &Any, purpose: &str) -> Result<Option<String>> {
    match (image, p.name(), purpose) {
        (None, "daytona", "agent" | crate::offload::PURPOSE) => {
            crate::daytona::image::agent_image(Api::parse(p.api())?)
        }
        (image, _, _) => Ok(image),
    }
}

/// The size a new sandbox is made at, where its provider sets one at create
/// (Daytona v2): `--size` (a pipeline step's `runs_on.size` comes as one)
/// over the box's default, else that default. Elsewhere a sandbox has the
/// size of the image it boots: a size asked for is said not to apply, and
/// none is recorded. Words that are not a size are refused everywhere.
fn new_size(p: &Any, asked: Option<&str>) -> Result<Option<Size>> {
    if !p.sized() && asked.is_none() {
        return Ok(None);
    }
    let base = Size::box_default()?;
    let size = asked.map(|w| Size::parse(w, base)).transpose()?;
    if p.sized() {
        return Ok(Some(size.unwrap_or(base)));
    }
    eprintln!(
        "cel sandbox: size {} is not applied: a {}{} sandbox has the size of the image it boots (a size is set at create on Daytona v2)",
        asked.unwrap_or_default(),
        p.name(),
        if p.api().is_empty() {
            String::new()
        } else {
            format!(" {}", p.api())
        }
    );
    Ok(None)
}

/// Records the receipt, THEN asks the provider. A create that failed - or
/// ran out of time, so may still finish - is handed to the reaper at once:
/// it destroys whatever the provider made, now or when it shows up later
/// (a listed sandbox whose receipt says destroyed is a leftover it destroys).
/// Refused first, with nothing recorded: a workspace that turned sandboxes
/// off (for this provider), and a paid provider at the monthly ceiling.
async fn make(nb: NewBox) -> Result<(Receipt, Any, Option<String>)> {
    if !matches!(
        nb.purpose.as_str(),
        "job" | "agent" | crate::offload::PURPOSE
    ) {
        bail!("--purpose is job or agent");
    }
    workspace_allows(&nb.workspace, &nb.provider)?;
    let p = match nb.api {
        Some(api) => Any::open_at(&nb.provider, api.label())?,
        None => Any::open(&nb.provider)?,
    };
    let image = boot_image(nb.image.clone(), &p, &nb.purpose)?;
    let size = new_size(&p, nb.size.as_deref())?;
    crate::spend::admit(&p, "create")?;
    // The image it boots, when one is named. An agent's or an offload
    // run's that is not the installed recipe's is said, in one line.
    let daytona = nb.provider == "daytona";
    let booting = image.clone().or_else(|| {
        Api::parse(p.api())
            .ok()
            .and_then(|a| std::env::var(a.image_var()).ok())
            .filter(|v| daytona && !v.is_empty())
    });
    if daytona && matches!(nb.purpose.as_str(), "agent" | crate::offload::PURPOSE) {
        if let Some(line) = booting
            .as_deref()
            .and_then(|b| crate::daytona::image::behind(Api::parse(p.api()).ok()?, b))
        {
            eprintln!("cel sandbox: {line}");
        }
    }
    let id = util::new_id()?;
    let now = util::now();
    let r = Receipt {
        schema: receipt::SCHEMA,
        id: id.clone(),
        owner: nb.owner.clone(),
        workspace: nb.workspace.clone(),
        provider: nb.provider.clone(),
        provider_id: None,
        api: Some(p.api().to_string()).filter(|a| !a.is_empty()),
        size,
        purpose: nb.purpose,
        requester: nb.requester,
        state: State::Creating,
        token_sha256: nb.token.as_deref().map(|t| util::sha256_hex(t.as_bytes())),
        caps: nb.caps,
        usage: Usage::default(),
        created_at: now,
        updated_at: now,
        last_active_at: now,
        expires_at: now + 60 * nb.ttl_min,
        idle_secs: 60 * nb.idle_min,
        note: None,
        agent: nb.agent.clone(),
        session: None,
        branch: nb.branch.clone(),
        pending_since: None,
        wake: None,
        relayed_at: 0,
        life: receipt::Life {
            host_repo: nb.host_repo.clone(),
            image: booting,
            ..receipt::Life::default()
        },
    };
    receipt::create(&r)?;
    let env = match &nb.agent {
        Some(agent) => crate::relay::sandbox_env(&id, agent, &nb.workspace),
        None => Vec::new(),
    };
    let spec = Spec {
        id: id.clone(),
        owner: nb.owner,
        workspace: nb.workspace,
        image,
        env,
        // The provider's own end of life is a backstop for a host that is
        // gone: 10 minutes past the receipt's, and moved with it whenever it
        // moves (an extension, `caps --ttl`, the reaper's pass).
        ttl_secs: 60 * nb.ttl_min,
        idle_secs: 60 * nb.idle_min,
        size,
        limits: if crate::agentlife::is_agent(&r) {
            Limits::Agent
        } else if r.purpose == crate::offload::PURPOSE {
            Limits::Offload
        } else {
            Limits::Job
        },
    };
    let made = async {
        let pid = p.create(&spec).await?;
        if let Some(t) = &nb.token {
            let file = format!(
                "ANTHROPIC_BASE_URL={MODEL_URL}\nANTHROPIC_AUTH_TOKEN={t}\nOPENAI_BASE_URL={MODEL_URL}/v1\nOPENAI_API_KEY={t}\n"
            );
            p.put(&pid, MODEL_ENV, file.as_bytes(), 0o600)
                .await
                .map_err(|e| Error(format!("the model token could not be put in: {e}")))?;
        }
        Ok::<_, Error>(pid)
    }
    .await;
    match made {
        Ok(pid) => {
            let r = receipt::update(&id, |x| {
                x.provider_id = Some(pid);
                x.state = State::Running;
                Ok(())
            })?;
            Ok((r, p, nb.token))
        }
        Err(e) => {
            let _ = receipt::update(&id, |x| {
                x.state = State::DestroyRequested;
                x.note = Some(format!("create failed: {}", e.0));
                x.life.discard_work = true;
                Ok(())
            });
            let _ = reaper::destroy_now(&id).await;
            bail!("{e} (receipt {id} handed to the reaper)")
        }
    }
}

/// The one sandbox `image refresh` tests a snapshot in (daytona/image.rs): a
/// job's, booted from that snapshot, with no model token and no agent. The
/// refresh destroys it once the test has run; its hour of life and ten idle
/// minutes are the reaper's backstop.
pub(crate) async fn make_probe(
    provider: &str,
    api: Api,
    owner: &str,
    workspace: &str,
    image: &str,
) -> Result<(Receipt, Any)> {
    let (r, p, _) = make(NewBox {
        provider: provider.into(),
        owner: owner.into(),
        workspace: workspace.into(),
        purpose: "job".into(),
        requester: None,
        ttl_min: 60,
        idle_min: 10,
        caps: Caps::default(),
        image: Some(image.into()),
        token: None,
        agent: None,
        branch: None,
        host_repo: None,
        size: None,
        api: Some(api),
    })
    .await?;
    Ok((r, p))
}

/// A repo's `cel box offload` sandbox (offload.rs): no model token, no
/// agent, its repo recorded as its host checkout. Made as `make` makes any.
pub(crate) async fn make_offload(
    provider: &str,
    owner: &str,
    workspace: &str,
    ttl_min: u64,
    idle_min: u64,
    image: Option<String>,
    repo: &str,
) -> Result<(Receipt, Any)> {
    let (r, p, _) = make(NewBox {
        provider: provider.into(),
        owner: owner.into(),
        workspace: workspace.into(),
        purpose: crate::offload::PURPOSE.into(),
        requester: None,
        ttl_min,
        idle_min,
        caps: Caps::default(),
        image,
        token: None,
        agent: None,
        branch: None,
        host_repo: Some(repo.into()),
        size: None,
        api: None,
    })
    .await?;
    Ok((r, p))
}

async fn create(a: &Args) -> Out {
    a.only(&[
        "provider",
        "owner",
        "workspace",
        "purpose",
        "ttl",
        "idle",
        "max-usd",
        "image",
        "models",
        "max-requests",
        "max-tokens",
        "token-ttl",
        "per-day",
        "agent",
        "branch",
        "host-repo",
        "size",
    ])?;
    let nb = new_box(a, a.one("purpose").unwrap_or("agent"), a.need("owner")?)?;
    let (r, p, token) = make(nb).await?;
    let mut r = r;
    let mut agent_sha = None;
    if r.agent.is_some() {
        // An agent sandbox gets the host's cel-agent as its `cel` now,
        // checked by sha256; one that cannot take it is handed to the reaper.
        let pid = r.provider_id.clone().unwrap_or_default();
        match crate::relay::install_agent(&p, &pid).await {
            Ok(sha) => agent_sha = Some(sha),
            Err(e) => {
                let _ = receipt::update(&r.id, |x| {
                    x.state = State::DestroyRequested;
                    x.note = Some(format!("cel-agent could not be put in: {e}"));
                    x.life.discard_work = true;
                    Ok(())
                });
                let _ = reaper::destroy_now(&r.id).await;
                bail!(
                    "cel-agent could not be put in: {e} (receipt {} handed to the reaper)",
                    r.id
                );
            }
        }
        r = receipt::load(&r.id)?;
    }
    let mut v = to_json(&r);
    if let Some(sha) = agent_sha {
        v["agent_sha256"] = json!(sha);
    }
    if let Some(t) = token {
        // Shown once; only its hash is kept.
        v["token"] = json!(t);
        v["model_env"] = json!(MODEL_ENV);
    }
    ok(v)
}

/// A terminal in the sandbox, on this one; by default the agent's tmux
/// session. A stopped agent sandbox is resumed first, and its runtime
/// started again if its tmux session is gone. It holds the sandbox while it
/// runs (no idle stop). `--window` is a lane's standing Rex window
/// (attach_window): it never resumes a sandbox, and a stopped one is refused
/// at its start. Prints nothing else of its own; the exit status is the program's.
async fn attach(a: &Args) -> Out {
    a.only(&["workdir", "window"])?;
    let id = a.id()?;
    if a.has("window") {
        return attach_window(a, id).await;
    }
    let r = receipt::load(id)?;
    if r.state == State::Stopped && crate::agentlife::is_agent(&r) {
        crate::agentlife::wake(id, "attach").await?;
    }
    if r.state == State::Running && r.life.provider_start.is_some() {
        bail!("{}", crate::agentlife::provider_start_text(&r));
    }
    let (r, p, pid) = open(id)?;
    admit(&r)?;
    let _held = crate::agentlife::is_agent(&r)
        .then(|| crate::agentlife::hold(&r.id, "attach"))
        .transpose()?;
    if !p.capabilities().attach {
        bail!("{} sandboxes have no terminal to attach to", r.provider);
    }
    let code = attach_program(a, &p, &pid).await?;
    Ok((Value::Null, if code == 0 { 0 } else { 1 }))
}

/// The sandbox program the terminal runs (the agent's tmux session by default),
/// with this host's TERM compiled into the sandbox first; its exit status.
async fn attach_program(a: &Args, p: &Any, pid: &str) -> Result<i64> {
    let argv: Vec<String> = if a.rest.is_empty() {
        ["tmux", "attach-session", "-t", "agent"]
            .iter()
            .map(|s| s.to_string())
            .collect()
    } else {
        a.rest.clone()
    };
    // This terminal, given to the sandbox first: a resumed sandbox made
    // before its image knew the terminal gets it too.
    let t = crate::terminfo::install(p, pid).await;
    if let crate::terminfo::Term::Fallback(term, why) = &t {
        eprintln!(
            "cel sandbox attach: TERM {term}: {why} - the terminal is {} in the sandbox",
            crate::terminfo::FALLBACK
        );
    }
    let argv = crate::terminfo::wrap(&argv, &t);
    p.attach(pid, &argv, a.one("workdir").unwrap_or("/cel"))
        .await
}

/// A lane's standing Rex window (`cel sandbox attach <id> --window`): attaches
/// while its sandbox runs. When an attach ends and the sandbox is stopped, it
/// says so once and waits on the receipt (no provider call, nothing resumed,
/// started or woken, no hold: a waiting window is not use), attaching again
/// once the sandbox runs. When it ends while the sandbox still runs (a detach,
/// a dropped connection) it says so and attaches again after a bounded backoff.
/// A destroyed, failed, lost or missing sandbox ends the window with a line that
/// says whether it closes by itself (`window::end_words`).
async fn attach_window(a: &Args, id: &str) -> Out {
    let r = receipt::load(id)?;
    if !crate::agentlife::is_agent(&r) {
        bail!("--window is an agent sandbox's Rex window: sandbox {id} is not an agent's");
    }
    if r.state == State::Stopped {
        bail!("sandbox {id} is stopped: its window does not start it - mail to its agent, or cel sandbox attach {id}, starts it again");
    }
    let poll = Duration::from_secs(window::poll_secs());
    let retry_max = window::retry_max_secs();
    let state_now = || receipt::load(id).ok().map(|r| r.state);
    // what it last said it waits on
    let mut waiting: Option<State> = None;
    let (mut attempt, mut code) = (0u32, 0i64);
    loop {
        let state = state_now();
        match window::next(state) {
            Next::End(what) => {
                let saved = receipt::load(id).ok().and_then(|r| r.life.saved);
                eprintln!(
                    "cel sandbox attach --window: {}",
                    window::end_words(id, &what, saved.as_ref())
                );
                return Ok((Value::Null, if code == 0 { 0 } else { 1 }));
            }
            Next::Wait => {
                if waiting != state {
                    eprintln!(
                        "cel sandbox attach --window: {}",
                        window::wait_words(id, state)
                    );
                    waiting = state;
                }
                tokio::time::sleep(poll).await;
                continue;
            }
            Next::Attach => {}
        }
        if waiting.take().is_some() {
            eprintln!("cel sandbox attach --window: sandbox {id} runs again: attaching");
        }
        let started = std::time::Instant::now();
        code = match attach_once(a, id).await {
            Ok(c) => c,
            Err(e) => {
                eprintln!("cel sandbox attach --window: {e}");
                1
            }
        };
        if started.elapsed() >= Duration::from_secs(retry_max) {
            attempt = 0;
        }
        if window::next(state_now()) == Next::Attach {
            let wait = window::backoff(attempt, retry_max);
            eprintln!(
                "cel sandbox attach --window: the attach ended while sandbox {id} runs (a detach or a dropped connection): attaching again in {}s",
                wait.as_secs()
            );
            tokio::time::sleep(wait).await;
            attempt = attempt.saturating_add(1);
        }
    }
}

/// One attach of a window to its running sandbox, holding it as `window` (not use)
/// while the attach runs, with the owner's keys relayed (window.rs); the program's exit status.
async fn attach_once(a: &Args, id: &str) -> Result<i64> {
    let (r, p, pid) = open(id)?;
    if r.state == State::Running && r.life.provider_start.is_some() {
        bail!("{}", crate::agentlife::provider_start_text(&r));
    }
    ready_for_work(&r)?;
    let _held = crate::agentlife::hold(&r.id, crate::agentlife::WINDOW_HOLD)?;
    if !p.capabilities().attach {
        bail!("{} sandboxes have no terminal to attach to", r.provider);
    }
    window::run(id, || attach_program(a, &p, &pid)).await
}

/// This terminal's `$TERM` compiled into the sandbox (crate::terminfo), for
/// the agent's tmux and runtime: where it is, or why it is not.
async fn terminfo(a: &Args) -> Out {
    a.only(&[])?;
    let (r, p, pid) = open(a.id()?)?;
    admit(&r)?;
    use crate::terminfo::{Term, DIR, FALLBACK};
    ok(match crate::terminfo::install(&p, &pid).await {
        Term::None => json!({ "id": r.id, "term": null, "terminfo": null }),
        Term::Installed(t) => json!({ "id": r.id, "term": t, "terminfo": DIR }),
        Term::Fallback(t, why) => {
            json!({ "id": r.id, "term": t, "terminfo": null, "fallback": FALLBACK, "why": why })
        }
    })
}

async fn resolve(a: &Args) -> Out {
    a.only(&[])?;
    let r = receipt::load(a.id()?)?;
    let p = Any::of(&r)?;
    let found = p.resolve(&r.id).await?;
    ok(json!({ "receipt": to_json(&r), "provider": found.map(|i| to_json(&i)) }))
}

async fn status(a: &Args) -> Out {
    a.only(&[])?;
    let r = receipt::load(a.id()?)?;
    // The provider's own word for its state, and for the image it runs
    // (what a step started from an image is checked against).
    let (live, image, lifetime_stop, started) = match (&r.provider_id, r.state.live()) {
        (Some(pid), true) => match Any::of(&r)?.status(pid).await {
            Ok(i) => (
                json!(i.state),
                json!(i.image),
                i.lifetime_stop,
                json!(i.started_at),
            ),
            Err(e) => (
                json!(format!("unknown: {e}")),
                Value::Null,
                false,
                Value::Null,
            ),
        },
        _ => (Value::Null, Value::Null, false, Value::Null),
    };
    let spent = ledger::spent(&r.id)?;
    let mut v = to_json(&r);
    v["provider_state"] = live;
    v["provider_image"] = image;
    v["provider_started_at"] = started;
    // Stopped at the provider's own lifetime timeout: not the owner's stop.
    if lifetime_stop {
        v["provider_lifetime_stop"] = json!(true);
    }
    v["spent_usd"] = json!(spent);
    v["model_link"] = json!(crate::link::status(&r.id));
    // The last resume: the provider's part, and to the agent ready.
    if let Some(res) = &r.life.resume {
        let secs = |ms: u64| (ms.saturating_sub(res.started_ms) as f64) / 1000.0;
        if res.resumed_ms > 0 {
            v["resume_secs"] = json!(secs(res.resumed_ms));
        }
        if res.ready_ms > 0 {
            v["ready_secs"] = json!(secs(res.ready_ms));
        }
    }
    ok(v)
}

fn list(a: &Args) -> Out {
    a.only(&["owner", "all"])?;
    let (rs, errs) = receipt::all();
    for e in &errs {
        eprintln!("cel sandbox list: {e}");
    }
    let now = util::now();
    let v: Vec<Value> = rs
        .iter()
        .filter(|r| a.one("owner").is_none_or(|o| o == r.owner))
        .filter(|r| a.has("all") || r.state.live())
        .map(|r| {
            let mut v = to_json(r);
            // A stopped sandbox says whether mail can resume it (agentlife::not_resumable):
            // null when it can, else why it stays stopped.
            if r.state == State::Stopped {
                v["resume_refused"] = json!(crate::agentlife::not_resumable(r, now));
            }
            v
        })
        .collect();
    ok(Value::Array(v))
}

async fn exec(a: &Args) -> Out {
    a.only(&["timeout", "workdir"])?;
    if a.rest.is_empty() {
        bail!("nothing to run: cel sandbox exec <id> -- <argv...>");
    }
    let (r, p, pid) = open(a.id()?)?;
    admit(&r)?;
    let _held = crate::agentlife::is_agent(&r)
        .then(|| crate::agentlife::hold(&r.id, "exec"))
        .transpose()?;
    let out = p
        .exec(
            &pid,
            &a.rest,
            a.one("workdir").unwrap_or("/cel"),
            Duration::from_secs(a.num("timeout", 600)?),
        )
        .await?;
    let code = if out.exit == 0 { 0 } else { 1 };
    Ok((to_json(&out), code))
}

async fn put(a: &Args) -> Out {
    a.only(&["mode"])?;
    let [_, local, dest] = a.pos.as_slice() else {
        bail!("usage: cel sandbox put <id> <local-file> <sandbox-path>");
    };
    let mode = u32::from_str_radix(a.one("mode").unwrap_or("0644"), 8)
        .map_err(|_| Error::new("--mode is octal"))?;
    let (r, p, pid) = open(a.id()?)?;
    admit(&r)?;
    let data = std::fs::read(local).map_err(|e| Error(format!("{local}: {e}")))?;
    p.put(&pid, dest, &data, mode).await?;
    ok(json!({ "id": r.id, "path": dest, "bytes": data.len() }))
}

async fn get(a: &Args) -> Out {
    a.only(&[])?;
    let [_, src, local] = a.pos.as_slice() else {
        bail!("usage: cel sandbox get <id> <sandbox-path> <local-file>");
    };
    let (r, p, pid) = open(a.id()?)?;
    let data = p.get(&pid, src, GET_MAX).await?;
    std::fs::write(local, &data).map_err(|e| Error(format!("{local}: {e}")))?;
    ok(json!({ "id": r.id, "path": src, "file": local, "bytes": data.len() }))
}

/// `stop` and `resume` go by what the provider says, not the receipt alone:
/// a sandbox the receipt says is running that the provider has stopped on
/// its own is recorded stopped (`life.provider_stop`), and a stop of it is
/// then done. Such a stop is the owner's (his dashboard, or a limit he set),
/// as is a `stop` from his own shell: it stays stopped until he resumes it -
/// at the provider's dashboard (reaper::provider_start), or with `resume
/// --owner` from his own shell (util::human_shell, a best effort: the
/// guard refuses an agent's `--owner`), never by an agent or a unit. His
/// resume of an agent sandbox starts its runtime again, as his dashboard
/// start does.
async fn stop_resume(a: &Args, stop: bool) -> Out {
    if stop && a.has("all") {
        return stop_all(a).await;
    }
    a.only(if stop { &[] } else { &["owner"] })?;
    let owner = a.has("owner");
    if owner && !util::human_shell() {
        bail!("--owner is the owner himself, from his own shell (a terminal, with no agent's marks): an agent or a unit cannot resume a sandbox for him");
    }
    let (r, p, pid) = open(a.id()?)?;
    let seen = match r.state {
        State::Running => Some(p.status(&pid).await?),
        _ => None,
    };
    let r = if let Some(i) = seen.filter(|i| i.state == "stopped") {
        if reaper::record_provider_stop(&r.id, &r.provider, &i, util::now(), false)?.is_none() {
            bail!("sandbox {} is being stopped by this host now: it stays stopped once that stop is recorded (cel sandbox status {} shows it)", r.id, r.id);
        }
        let r = receipt::load(&r.id)?;
        if stop {
            return ok(to_json(&r));
        }
        r
    } else {
        r
    };
    let r = if stop {
        if r.state != State::Running {
            bail!("sandbox {} is {}", r.id, r.state.as_str());
        }
        let note = format!("stopped by cel sandbox stop (by {})", util::caller());
        let r = if crate::agentlife::is_agent(&r) {
            // Its branches saved first; a failed save never blocks a stop.
            crate::agentlife::stop(&p, &r, &pid, &note).await?
        } else {
            // The run so far is booked first: the meter sees no more of it.
            if p.capabilities().billed {
                if let Err(e) = reaper::record_cost(&p, &r, &pid).await {
                    eprintln!("cel sandbox stop: its cost so far was not booked: {e}");
                }
            }
            let r = reaper::host_stop(&p, &r, &pid, &note, None).await?;
            receipt::update(&r.id, |x| {
                x.last_active_at = util::now();
                Ok(())
            })?
        };
        // From the owner's own shell: his stop, final.
        if util::human_shell() {
            crate::agentlife::mark_owner_stop(&r.id)?
        } else {
            r
        }
    } else {
        // Started at its provider and not taken as the owner's: his resume
        // starts its agent.
        if owner && r.state == State::Running && r.life.provider_start.is_some() {
            let r = receipt::update(&r.id, |x| {
                crate::agentlife::clear_owner_stop(x, "owner (shell)", util::now());
                Ok(())
            })?;
            if crate::agentlife::is_agent(&r) {
                relaunch_or_say(&p, &r.id, &pid).await;
            }
            return ok(to_json(&r));
        }
        if r.state != State::Stopped {
            bail!("sandbox {} is {}", r.id, r.state.as_str());
        }
        if crate::agentlife::owner_stopped(&r) && !owner {
            bail!("{}", crate::agentlife::owner_stop_text(&r));
        }
        if r.caps.max_usd > 0.0 && ledger::spent(&r.id)? >= r.caps.max_usd {
            bail!("sandbox {} is at its cap and stays stopped", r.id);
        }
        crate::spend::admit(&p, "resume")?;
        let r = crate::agentlife::resume(&p, &r, &pid, "resume", owner).await?;
        if owner && crate::agentlife::is_agent(&r) {
            relaunch_or_say(&p, &r.id, &pid).await;
        }
        r
    };
    ok(to_json(&r))
}

/// The agent's runtime started again after the owner's resume; one that
/// does not start is said, and the resume stands.
async fn relaunch_or_say(p: &Any, id: &str, pid: &str) {
    match crate::agentlife::relaunch(p, pid).await {
        Ok(true) => eprintln!("cel sandbox: {id} resumed by the owner; its runtime started again"),
        Ok(false) => {}
        Err(e) => eprintln!("cel sandbox: {id} resumed by the owner, but {e}"),
    }
}

/// `stop --all`: every running sandbox of a paid provider, stopped. The one
/// step the spend notices name; each sandbox is tried whatever the others do.
async fn stop_all(a: &Args) -> Out {
    a.only(&["all"])?;
    if !a.pos.is_empty() {
        bail!("stop --all takes no sandbox id");
    }
    let owner = util::human_shell();
    let (rs, errs) = receipt::all();
    let mut stopped = Vec::new();
    let mut failed: Vec<Value> = errs.into_iter().map(|e| json!(e.0)).collect();
    for r in rs.into_iter().filter(|r| r.state == State::Running) {
        let (Ok(p), Some(pid)) = (Any::of(&r), r.provider_id.clone()) else {
            failed.push(json!(format!("{}: its provider cannot be reached", r.id)));
            continue;
        };
        if !p.capabilities().billed {
            continue;
        }
        let note = format!("stopped by stop --all (by {})", util::caller());
        let done = if crate::agentlife::is_agent(&r) {
            // Its work saved first, as for every stop (it books the cost).
            crate::agentlife::stop(&p, &r, &pid, &note)
                .await
                .map(|_| ())
        } else {
            if let Err(e) = reaper::record_cost(&p, &r, &pid).await {
                eprintln!(
                    "cel sandbox stop: {}: its cost so far was not booked: {e}",
                    r.id
                );
            }
            reaper::host_stop(&p, &r, &pid, &note, None)
                .await
                .map(|_| ())
        };
        match done {
            Ok(()) => {
                if owner {
                    crate::agentlife::mark_owner_stop(&r.id)?;
                }
                stopped.push(r.id);
            }
            Err(e) => failed.push(json!(format!("{}: {e}", r.id))),
        }
    }
    let code = if failed.is_empty() { 0 } else { 1 };
    Ok((json!({ "stopped": stopped, "errors": failed }), code))
}

/// Asks the reaper; it is the only code that destroys a sandbox. An agent
/// sandbox goes only once its branches are saved to the host, unless
/// `--discard`; one that cannot be saved is kept, stopped.
async fn destroy(a: &Args) -> Out {
    a.only(&["discard"])?;
    let id = a.id()?;
    if a.has("discard") {
        receipt::update(id, |x| {
            x.life.discard_work = true;
            Ok(())
        })?;
    }
    let rep = reaper::destroy_now(id).await?;
    let r = receipt::load(id)?;
    // put off by THIS pass (a save of it was running), not by a stamp an earlier pass left
    let later = r.state != State::Destroyed && rep.later.iter().any(|k| k == id);
    if r.state != State::Destroyed && rep.kept.iter().any(|k| k == id) {
        eprintln!(
            "cel sandbox destroy: {id} was not destroyed: {} - save it (cel sandbox save {id} [--repo PATH]), or destroy it with its work: cel sandbox destroy {id} --discard",
            r.note.as_deref().unwrap_or("its work is not all saved")
        );
    } else if later {
        // Put off, not failed: a save of it is running; the destroy stays asked for.
        eprintln!(
            "cel sandbox destroy: {id} is not destroyed yet: a save of it is running - the destroy stays asked for, and the reaper's next pass saves and destroys it once that save is over (or stops and keeps it, telling root, if the save outlives its bound)"
        );
    } else if r.state != State::Destroyed {
        // Not kept and not gone: the reaper failed - never a silent exit 1.
        let why: Vec<&str> = rep.errors.iter().map(String::as_str).collect();
        eprintln!(
            "cel sandbox destroy: {id} was not destroyed: {}",
            if why.is_empty() {
                "the reaper did not finish it".into()
            } else {
                why.join("; ")
            }
        );
    }
    let code = match r.state {
        State::Destroyed => 0,
        // EX_TEMPFAIL, as a refused save: not destroyed YET, nothing failed
        _ if later => 75,
        _ => 1,
    };
    Ok((
        json!({ "receipt": to_json(&r), "reaper": to_json(&rep) }),
        code,
    ))
}

const DAY: u64 = 86400;

/// The caps a sandbox is held to, as `caps` reports them.
fn caps_json(c: &Caps, expires_at: u64) -> Value {
    json!({
        "max_tokens": c.max_tokens,
        "max_requests": c.max_requests,
        "window_secs": c.window_secs,
        "token_expires_at": c.token_expires_at,
        "expires_at": expires_at,
        "max_usd": c.max_usd,
    })
}

/// Changes a live sandbox's caps in its receipt, under its lock, where the
/// proxy reads them on every request: the next request is held to them.
/// The token itself, and everything else in the receipt, stay as they are.
/// A cap below what is already used or held is refused. With `--only-raise`
/// (the launch line on a reused sandbox) a cap is only ever raised: a lower
/// value keeps the current one, and `--token-ttl` counts only when it is
/// longer than the token's life so far (expiry minus creation).
async fn caps(a: &Args) -> Out {
    a.only(&[
        "max-tokens",
        "max-requests",
        "per-day",
        "token-ttl",
        "ttl",
        "max-usd",
        "only-raise",
    ])?;
    let id = a.id()?;
    let raise = a.has("only-raise");
    let tokens: Option<u64> = a
        .has("max-tokens")
        .then(|| a.num("max-tokens", 0))
        .transpose()?;
    let requests: Option<u64> = a
        .has("max-requests")
        .then(|| a.num("max-requests", 0))
        .transpose()?;
    let ttl: Option<u64> = a
        .has("token-ttl")
        .then(|| a.num("token-ttl", 0))
        .transpose()?;
    let life: Option<u64> = a.has("ttl").then(|| a.num("ttl", 0)).transpose()?;
    let usd: Option<f64> = a
        .has("max-usd")
        .then(|| a.num("max-usd", 0.0))
        .transpose()?;
    let per_day = a.has("per-day");
    if tokens.is_none()
        && requests.is_none()
        && ttl.is_none()
        && life.is_none()
        && usd.is_none()
        && !per_day
    {
        bail!("name a cap to change: --max-tokens, --max-requests, --per-day, --token-ttl, --ttl or --max-usd");
    }
    if ttl == Some(0) || life == Some(0) {
        bail!("--token-ttl and --ttl want minutes above 0");
    }
    if usd.is_some_and(|u| !u.is_finite() || u < 0.0) {
        bail!("--max-usd wants a number of dollars, 0 or more");
    }
    // The ledger has its own lock; what it holds only grows, so a value
    // above it now stays above it.
    let spent = if usd.is_some() {
        ledger::spent(id)?
    } else {
        0.0
    };
    let now = util::now();
    let mut old = Caps::default();
    let mut old_expires = 0;
    let mut changed = Vec::new();
    let r = receipt::update(id, |x| {
        if !x.state.live() || x.state == State::DestroyRequested {
            bail!(
                "sandbox {id} is {}: its caps can no longer change",
                x.state.as_str()
            );
        }
        old = x.caps.clone();
        old_expires = x.expires_at;
        let model = x.token_sha256.is_some();
        if (tokens.is_some() || requests.is_some() || ttl.is_some() || per_day) && !model {
            bail!("sandbox {id} has no model token: --max-tokens, --max-requests, --per-day and --token-ttl cap one");
        }
        // A whole-life count becomes the first day's: never a lower cap.
        if per_day && x.caps.window_secs == 0 {
            x.caps.window_secs = DAY;
        }
        x.roll_window(now);
        if usd.is_some() && model {
            bail!("--max-usd caps compute spend only, and sandbox {id} has a model token: its model use is capped by --max-tokens and --max-requests");
        }
        let held = x.usage.tokens.saturating_add(x.usage.reserved);
        if let Some(n) = tokens {
            if !(raise && n <= x.caps.max_tokens) {
                if n < held {
                    bail!("--max-tokens {n} is below what sandbox {id} has already used or held: {held} tokens");
                }
                x.caps.max_tokens = n;
            }
        }
        if let Some(n) = requests {
            if !(raise && n <= x.caps.max_requests) {
                if n < x.usage.requests {
                    bail!("--max-requests {n} is below what sandbox {id} has already used: {} requests", x.usage.requests);
                }
                x.caps.max_requests = n;
            }
        }
        if let Some(m) = ttl {
            // In whole minutes, as it was given: created_at is stamped a
            // moment after the expiry was worked out.
            let life = x
                .caps
                .token_expires_at
                .saturating_sub(x.created_at)
                .div_ceil(60);
            if !(raise && m <= life) {
                x.caps.token_expires_at = now.saturating_add(m.saturating_mul(60));
            }
        }
        if let Some(m) = life {
            let had = x.expires_at.saturating_sub(x.created_at).div_ceil(60);
            if !(raise && m <= had) {
                x.expires_at = now.saturating_add(m.saturating_mul(60));
            }
        }
        // A USD cap of 0 is none at all: higher than any number.
        if let Some(u) = usd {
            let higher = |a: f64, b: f64| (a == 0.0 && b != 0.0) || (b != 0.0 && a > b);
            if !(raise && !higher(u, x.caps.max_usd)) {
                if u != 0.0 && u < spent {
                    bail!("--max-usd {u} is below what sandbox {id} has already spent: USD {spent:.2}");
                }
                x.caps.max_usd = u;
            }
        }
        for (k, was, is) in [
            ("max_tokens", old.max_tokens, x.caps.max_tokens),
            ("max_requests", old.max_requests, x.caps.max_requests),
            (
                "token_expires_at",
                old.token_expires_at,
                x.caps.token_expires_at,
            ),
        ] {
            if was != is {
                changed.push(k);
            }
        }
        // A raised cap may be warned about again at its new level.
        if x.caps.max_tokens > old.max_tokens {
            x.usage.warned.retain(|k| !k.starts_with("tokens@"));
        }
        if x.caps.max_requests > old.max_requests {
            x.usage.warned.retain(|k| !k.starts_with("requests@"));
        }
        if old.window_secs != x.caps.window_secs {
            changed.push("window_secs");
        }
        if old_expires != x.expires_at {
            changed.push("expires_at");
        }
        if old.max_usd != x.caps.max_usd {
            changed.push("max_usd");
        }
        Ok(())
    })?;
    // The provider's own end of life moves with it (the reaper's pass would).
    if old_expires != r.expires_at {
        if let (Ok(p), Some(pid)) = (Any::of(&r), r.provider_id.as_deref()) {
            let at = r
                .expires_at
                .max(now)
                .saturating_add(crate::provider::END_MARGIN);
            if let Err(e) = p.set_end(pid, at).await {
                eprintln!("cel sandbox caps: {}'s own end of life was not moved (the reaper's next pass tries again): {e}", r.provider);
            }
        }
    }
    ok(json!({
        "id": r.id,
        "old": caps_json(&old, old_expires),
        "new": caps_json(&r.caps, r.expires_at),
        "changed": changed,
        "usage": to_json(&r.usage),
    }))
}

/// `save <id> [--repo PATH]`: an agent sandbox's branches with commits not
/// on their remote fetched into the host checkout (agentlife::save); a
/// stopped one is resumed for it, without its runtime, and stopped again;
/// its host checkout is then never inferred (agentlife::save).
/// Exit 1 when not all of its work was saved. `--repo` records the checkout
/// as its host checkout: the owner's alone, from his own terminal, as `set`.
async fn save(a: &Args) -> Out {
    a.only(&["repo"])?;
    let id = a.id()?;
    if let Some(repo) = a.one("repo") {
        if !util::human_shell() {
            bail!("--repo is the owner's, from his own terminal: no agent changes where a sandbox's work is saved (a plain save uses the checkout recorded for it; tell root, which tells the owner)");
        }
        let repo = std::fs::canonicalize(repo)
            .map_err(|e| Error(format!("--repo {repo}: {e}")))?
            .display()
            .to_string();
        receipt::update(id, |x| {
            x.life.host_repo = Some(repo);
            x.life.host_repo_from = "save --repo".into();
            Ok(())
        })?;
    }
    let (r, p, pid) = open(id)?;
    if !crate::agentlife::is_agent(&r) {
        bail!("sandbox {id} is not an agent sandbox");
    }
    let s = match r.state {
        State::Running => crate::agentlife::save(&p, &r, &pid, true).await,
        State::Stopped => {
            if crate::agentlife::owner_stopped(&r) && !util::human_shell() {
                bail!(
                    "a save starts a stopped sandbox for a moment, and {}",
                    crate::agentlife::owner_stop_text(&r)
                );
            }
            crate::spend::admit(&p, "resume")?;
            // Claimed as a resume is, and marked a save's start (life.save_start):
            // the reaper takes this start for ours, and a save that ends after it
            // and before its own stop is recorded - cut off, or its stop failed -
            // leaves it cel's to stop again (reaper::save_cut_off).
            let _claim = crate::agentlife::claim_start(id, "save").await?;
            if let Err(e) = p.resume(&pid).await {
                // Refused, it never started: the mark goes. A call that did not
                // answer may have started it: the mark stays, for the reaper.
                if !crate::provider::no_answer(&e) {
                    if let Err(w) = receipt::update(id, |x| {
                        x.life.save_start = 0;
                        Ok(())
                    }) {
                        eprintln!("cel sandbox save: {id}: its start mark was not withdrawn: {w}");
                    }
                }
                return Err(e);
            }
            // Started for its save only: no host checkout is inferred.
            let s = crate::agentlife::save(&p, &r, &pid, false).await;
            let note = format!("stopped again after its save (by {})", util::caller());
            // The stop's record takes the mark off; a stop that fails keeps it.
            crate::reaper::host_stop(&p, &r, &pid, &note, Some(&s)).await?;
            s
        }
        st => bail!("sandbox {id} is {}", st.as_str()),
    };
    let code = if s.complete { 0 } else { 1 };
    Ok((json!({ "id": id, "saved": to_json(&s) }), code))
}

/// `set <id> --host-repo PATH`: the host checkout an agent sandbox's work
/// is saved into - for one made before `create --host-repo`, or whose
/// checkout moved. The owner's alone, from his own terminal
/// (util::human_shell; lib/guard.sh refuses the spellings an agent would
/// use); PATH must be a git checkout, recorded as its top folder.
async fn set(a: &Args) -> Out {
    a.only(&["host-repo"])?;
    let id = a.id()?;
    let Some(path) = a.one("host-repo") else {
        bail!("name what to set: --host-repo PATH");
    };
    if !util::human_shell() {
        bail!("--host-repo is the owner's to set, from his own terminal: no agent changes where a sandbox's work is saved (tell root, which tells the owner)");
    }
    let top = crate::agentlife::git(path, &["rev-parse", "--show-toplevel"])
        .map_err(|e| Error(format!("--host-repo {path} is not a git checkout: {e}")))?;
    let r = receipt::update(id, |x| {
        if !crate::agentlife::is_agent(x) {
            bail!("sandbox {id} is not an agent sandbox");
        }
        if !x.state.live() {
            bail!("sandbox {id} is {}", x.state.as_str());
        }
        x.life.host_repo = Some(top.clone());
        x.life.host_repo_from = "set by the owner (cel sandbox set)".into();
        Ok(())
    })?;
    ok(json!({
        "id": r.id,
        "host_repo": r.life.host_repo,
        "host_repo_from": r.life.host_repo_from,
    }))
}

/// The fields of a receipt that say whose stop it is: `correct-stop` prints them
/// as the record was and as it is.
const STOP_FIELDS: [&str; 8] = [
    "state",
    "stopped_by",
    "stopped_at",
    "note",
    "provider_stop",
    "saved",
    "owner_stop",
    "resume_refused",
];

fn stop_view(r: &Receipt, now: u64) -> Value {
    json!({
        "state": r.state.as_str(),
        "stopped_by": r.life.stopped_by,
        "stopped_at": r.life.stopped_at,
        "note": r.note,
        "provider_stop": r.life.provider_stop,
        "saved": r.life.saved,
        "owner_stop": crate::agentlife::owner_stopped(r).then(|| crate::agentlife::owner_stop_text(r)),
        "resume_refused": crate::agentlife::not_resumable(r, now),
    })
}

/// `correct-stop <id>`: a stop of cel's that the reaper took for the owner's is
/// put back as cel's (agentlife::put_back_cels_stop). The owner from his own
/// terminal, and only him: no agent, core included, runs it. lib/guard.sh refuses
/// the spelling to every role. The output is the record before and after, and the
/// fields that changed.
async fn correct_stop(a: &Args) -> Out {
    a.only(&[])?;
    let id = a.id()?;
    if !util::human_shell() {
        bail!("correct-stop is the owner's, from his own terminal: no agent or core puts a sandbox's stop back as cel's (tell root, which tells the owner)");
    }
    let who = util::caller();
    let now = util::now();
    let (before, after) = crate::agentlife::put_back_cels_stop(id, &who, now)?;
    let (was, is) = (stop_view(&before, now), stop_view(&after, now));
    let changed: Vec<&str> = STOP_FIELDS
        .into_iter()
        .filter(|f| was[*f] != is[*f])
        .collect();
    ok(json!({
        "id": id,
        "corrected_by": who,
        "changed": changed,
        "asserted": format!("the record keeps no trace of cel's own stop before the provider's: this correction is {who}'s assertion, not read from it"),
        "before": was,
        "after": is,
    }))
}

/// `cost <id>`: what the sandbox has cost, and the month, shown and booked
/// nowhere. A live sandbox's unbooked running time is counted in the answer as
/// the reaper would book it; the meter's file and the ledger are left as they
/// were, so two asks give the same answer. The reaper and the end of a run book.
async fn cost(a: &Args) -> Out {
    a.only(&[])?;
    let (r, p, pid) = open(a.id()?)?;
    let (booked, booked_measured) = ledger::compute_totals(&r.id)?;
    let (compute, pending, pending_measured) = if r.state.live() {
        let c = p.cost_peek(&pid).await?;
        let (d, dm) = ledger::delta(c.usd, c.measured_usd, booked, booked_measured);
        (c.usd, d, dm)
    } else {
        (booked, 0.0, 0.0)
    };
    let month = util::month_of(util::now());
    let (month_usd, month_measured) = ledger::month_totals(&month)?;
    let month_usd = month_usd + pending;
    ok(json!({
        "id": r.id,
        "compute_usd": compute,
        "spent_usd": ledger::spent(&r.id)? + pending,
        "max_usd": r.caps.max_usd,
        "month_to_date_usd": month_usd,
        "month_measured_usd": month_measured + pending_measured,
        "month_at_most_usd": month_usd,
    }))
}

async fn reap(a: &Args) -> Out {
    a.only(&["once", "owner"])?;
    if !a.has("once") {
        bail!("the reaper runs in the lifecycle unit; from the command line it is `reap --once`");
    }
    let rep = reaper::pass(&reaper::Opts {
        owner: a.one("owner").map(String::from),
        only: None,
    })
    .await;
    let code = if rep.errors.is_empty() { 0 } else { 1 };
    Ok((to_json(&rep), code))
}

/// `image push|refresh|status --provider daytona` (docs/sandboxes.md "The
/// agent image"). `push` has Daytona build the agent snapshot, or finds it
/// built, and remembers its name; `--candidate` builds it without making it
/// the one sandboxes boot. `refresh` builds the installed recipe's, tests it
/// in a sandbox and only then makes it the default. `--timeout` bounds the
/// wait for a build (30 minutes). `status` reads this host alone.
async fn image(a: &Args) -> Out {
    use crate::daytona::image as snapshot;
    let verb = match a.pos.as_slice() {
        [v] => v.as_str(),
        _ => "",
    };
    match verb {
        "push" => a.only(&["provider", "timeout", "candidate"])?,
        "refresh" => a.only(&["provider", "timeout", "workspace", "auto"])?,
        "status" => a.only(&["provider"])?,
        _ => bail!(
            "usage: cel sandbox image push --provider daytona [--timeout S] [--candidate] | refresh --provider daytona [--timeout S] [--workspace W] [--auto] | status --provider daytona"
        ),
    }
    match a.need("provider")? {
        "daytona" => {}
        "local-docker" => bail!(
            "local-docker builds its image on this host: cel update builds cel-sandbox-base:local"
        ),
        p => bail!("provider {p:?} has no image to push (only daytona)"),
    }
    let wait = Duration::from_secs(a.num("timeout", 1800)?);
    match verb {
        "push" => ok(snapshot::push(wait, !a.has("candidate")).await?),
        "status" => ok(snapshot::status()?),
        _ => ok(snapshot::refresh(&snapshot::Refresh {
            wait,
            workspace: a.one("workspace").unwrap_or("-"),
            auto: a.has("auto"),
        })
        .await?),
    }
}

/// `provider-check --provider daytona`: read-only calls showing what the
/// account answers (docs/sandboxes.md "Setting up Daytona"); nothing is made,
/// changed or spent, and no secret is printed.
async fn provider_check(a: &Args) -> Out {
    a.only(&["provider"])?;
    match a.need("provider")? {
        "daytona" => ok(crate::daytona::check().await?),
        p => bail!("provider {p:?} has no read-only check (only daytona)"),
    }
}

/// `offload check|run|record`: the sandbox half of `cel box offload`
/// (lib/offload.sh decides; offload.rs runs). `run` prints the command's
/// own output as it comes and exits with its code, so it prints no JSON:
/// what happened goes to `--report`.
async fn offload(a: &Args) -> Out {
    use crate::offload;
    let repo = |a: &Args| -> Result<PathBuf> {
        let p = a.need("repo")?;
        std::fs::canonicalize(p).map_err(|e| Error(format!("--repo {p}: {e}")))
    };
    match a.pos.first().map(String::as_str) {
        Some("check") => {
            a.only(&["provider", "repo", "workspace", "image"])?;
            let repo = repo(a)?;
            let c = offload::check_under_turn(
                a.need("provider")?,
                &repo.display().to_string(),
                a.one("workspace").unwrap_or("-"),
                a.one("image"),
            )
            .await?;
            ok(json!({
                "ok": c.ok,
                "why": c.why,
                "sandbox": c.sandbox.as_ref().map(|r| r.id.clone()),
                "state": c.sandbox.as_ref().map(|r| r.state.as_str()),
            }))
        }
        Some("run") => {
            a.only(&[
                "provider",
                "repo",
                "subdir",
                "why",
                "what",
                "owner",
                "workspace",
                "artifact",
                "artifact-to",
                "timeout",
                "image",
                "report",
            ])?;
            if a.rest.is_empty() {
                bail!("nothing to run: cel sandbox offload run ... -- <argv...>");
            }
            let repo = repo(a)?;
            let subdir = a.one("subdir").unwrap_or("");
            if subdir.starts_with('/') || subdir.split('/').any(|c| c == "..") {
                bail!("--subdir must be a folder inside the checkout: {subdir:?}");
            }
            let artifacts = a.all("artifact");
            for p in &artifacts {
                result_name(p).map_err(|_| {
                    Error(format!(
                        "--artifact must be a relative path inside the checkout: {p:?}"
                    ))
                })?;
            }
            let to = match a.one("artifact-to") {
                Some(d) => PathBuf::from(d),
                None => repo.clone(),
            };
            let o = offload::Opts {
                provider: a.need("provider")?,
                repo: &repo,
                subdir,
                owner: a.one("owner").unwrap_or("offload"),
                workspace: a.one("workspace").unwrap_or("-"),
                why: a.need("why")?,
                what: a.need("what")?,
                argv: &a.rest,
                artifacts: &artifacts,
                artifact_to: &to,
                timeout: Duration::from_secs(a.num("timeout", 3600)?),
                image: a.one("image").map(String::from),
            };
            let out = offload::run(&o).await;
            if let Some(f) = a.one("report") {
                if let Err(e) = std::fs::write(f, to_json(&out).to_string()) {
                    eprintln!("cel box offload: its report could not be written to {f}: {e}");
                }
            }
            if let Some(e) = &out.error {
                eprintln!("cel box offload: {e}");
            }
            Ok((Value::Null, out.code()))
        }
        Some("record") => {
            a.only(&["repo", "why", "what", "exit", "took", "owner"])?;
            let repo = repo(a)?;
            let e = offload::record(
                a.one("owner").unwrap_or("offload"),
                &repo,
                a.need("why")?,
                a.need("what")?,
                a.num("exit", -1)?,
                a.num("took", 0)?,
            )?;
            ok(to_json(&e))
        }
        _ => bail!(
            "usage: cel sandbox offload check|run|record ... (cel box offload decides and runs it)"
        ),
    }
}

pub(crate) fn git_out(repo: &Path, args: &[&str]) -> Result<String> {
    let o = std::process::Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(args)
        .output()?;
    if !o.status.success() {
        bail!(
            "git {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&o.stderr).trim()
        );
    }
    Ok(String::from_utf8_lossy(&o.stdout).trim().to_string())
}

/// A result path, relative to the job's checkout, safe to fetch and to name a
/// local file after.
fn result_name(p: &str) -> Result<String> {
    if p.is_empty() || p.starts_with('/') || p.split('/').any(|c| c == ".." || c.is_empty()) {
        bail!("--result must be a relative path inside the checkout: {p:?}");
    }
    Ok(p.replace('/', "__"))
}

/// Mails `to` (in `ws`, the job's workspace, or "-" for none: cel inbox then files root's mail in the first
/// registered workspace, and refuses any other recipient without one).
fn inbox_send(to: &str, msg: &str, ws: &str) -> Result<()> {
    let root = std::env::var_os("CEL_ROOT")
        .ok_or_else(|| Error::new("CEL_ROOT is not set: run through bin/cel"))?;
    let mut args = vec!["inbox", "send", to, msg, "--from", "cel-sandbox"];
    if ws != "-" {
        args.extend(["--workspace", ws]);
    }
    let o = std::process::Command::new(PathBuf::from(root).join("bin/cel"))
        .args(&args)
        .env(cel_inbox::SENT_BY_CEL, "1")
        .output()?;
    if !o.status.success() {
        bail!(
            "cel inbox send {to}: {}",
            String::from_utf8_lossy(&o.stderr).trim()
        );
    }
    Ok(())
}

/// Runs one job in a fresh sandbox: create, put a git bundle of the commit,
/// check it out, run the command, get the result files back, send the result
/// to the requester, then have the reaper destroy the sandbox - whatever
/// happened in between.
async fn dispatch(a: &Args) -> Out {
    a.only(&[
        "provider",
        "repo",
        "to",
        "cmd",
        "ref",
        "result",
        "owner",
        "workspace",
        "timeout",
        "ttl",
        "max-usd",
        "image",
        "size",
    ])?;
    let repo = PathBuf::from(a.need("repo")?);
    let to = a.need("to")?.to_string();
    let cmd = a.need("cmd")?.to_string();
    let send_ws = a.one("workspace").unwrap_or("-").to_string();
    // Mail to anyone but root waits in a workspace (cel inbox): refuse before the job runs, not after its result is made.
    if to != "root"
        && send_ws == "-"
        && std::env::var_os("CEL_INBOX_WS").is_none()
        && cel_inbox::workspace_at(&std::env::current_dir()?.to_string_lossy()).is_none()
    {
        bail!("cel sandbox dispatch: mail to '{to}' needs a workspace to wait in - pass --workspace <name>; nothing was run");
    }
    let git_ref = a.one("ref").unwrap_or("HEAD").to_string();
    if git_ref.starts_with('-') {
        bail!("--ref {git_ref:?} is not a ref");
    }
    let results: Vec<(String, String)> = a
        .all("result")
        .into_iter()
        .map(|p| result_name(&p).map(|n| (p, n)))
        .collect::<Result<_>>()?;
    let timeout = Duration::from_secs(a.num("timeout", 1800)?);
    let commit = git_out(
        &repo,
        &["rev-parse", "--verify", &format!("{git_ref}^{{commit}}")],
    )?;
    let tmp = std::env::temp_dir().join(format!(
        "cel-dispatch-{}-{}.bundle",
        std::process::id(),
        util::random_hex(4)?
    ));
    git_out(
        &repo,
        &[
            "bundle",
            "create",
            "-q",
            tmp.to_str().unwrap_or_default(),
            &git_ref,
        ],
    )?;
    let bundle = std::fs::read(&tmp);
    let _ = std::fs::remove_file(&tmp);
    let bundle = bundle?;

    let owner = a.one("owner").unwrap_or(&to).to_string();
    let (r, p, _) = make(new_box(a, "job", &owner)?).await?;
    let pid = r.provider_id.clone().unwrap_or_default();
    let run = async {
        admit(&r)?;
        p.put(&pid, "/cel/in/job.bundle", &bundle, 0o644).await?;
        let checkout = format!(
            "git init -q work && git -C work fetch -q ../in/job.bundle {} && git -C work checkout -q --detach FETCH_HEAD",
            util::sh_quote(&git_ref)
        );
        let co = p
            .exec(&pid, &["sh".into(), "-c".into(), checkout], "/cel", crate::provider::deadline())
            .await?;
        if co.exit != 0 {
            bail!("checkout in the sandbox failed: {}", co.stderr.trim());
        }
        admit(&r)?;
        let out = p.exec(&pid, &["sh".into(), "-c".into(), cmd.clone()], "/cel/work", timeout).await?;
        let dir = paths::results(&r.id);
        std::fs::create_dir_all(&dir)?;
        let mut files = Vec::new();
        for (path, name) in &results {
            match p.get(&pid, &format!("/cel/work/{path}"), RESULT_MAX).await {
                Ok(b) => {
                    let f = dir.join(name);
                    std::fs::write(&f, b)?;
                    files.push(json!({ "path": path, "file": f }));
                }
                Err(e) => files.push(json!({ "path": path, "missing": e.0 })),
            }
        }
        Ok::<_, Error>((out, files))
    }
    .await;
    // Destroyed whatever happened above; a failure here is for the reaper's next pass.
    let rep = reaper::destroy_now(&r.id).await;

    let (v, code, summary) = match run {
        Ok((out, files)) => {
            let last = out
                .stdout
                .lines()
                .chain(out.stderr.lines())
                .rfind(|l| !l.trim().is_empty())
                .unwrap_or("");
            let summary = format!(
                "sandbox job {} {}: exit {} - `{cmd}` at {} on {}.{}{}",
                r.id,
                if out.exit == 0 { "passed" } else { "failed" },
                out.exit,
                &commit[..12.min(commit.len())],
                r.provider,
                if last.trim().is_empty() {
                    String::new()
                } else {
                    format!(" Last line of its output: {}", summary_line(last))
                },
                if files.is_empty() {
                    String::new()
                } else {
                    format!(" Results in {}", paths::results(&r.id).display())
                }
            );
            let v = json!({ "id": r.id, "commit": commit, "exit": out.exit, "stdout": out.stdout,
                            "stderr": out.stderr, "files": files, "summary": summary });
            (v, if out.exit == 0 { 0 } else { 1 }, summary)
        }
        Err(e) => {
            let summary = format!(
                "sandbox job {} could not run `{cmd}` at {}: {e}",
                r.id,
                &commit[..12.min(commit.len())]
            );
            (
                json!({ "id": r.id, "commit": commit, "error": e.0, "summary": summary }),
                1,
                summary,
            )
        }
    };
    let mut v = v;
    match rep {
        Ok(rep) => v["reaper"] = to_json(&rep),
        Err(e) => v["reaper"] = json!({ "errors": [e.0] }),
    }
    if let Err(e) = inbox_send(&to, &summary, &send_ws) {
        v["sent"] = json!(false);
        eprintln!("cel sandbox dispatch: the result was not sent: {e}");
        return Ok((v, 1));
    }
    v["sent"] = json!(true);
    Ok((v, code))
}

async fn collect(a: &Args) -> Out {
    a.only(&[
        "repo",
        "branch",
        "base",
        "allow",
        "allow-mode",
        "max-bytes",
        "path",
        "pr",
        "forge-repo",
        "title",
        "body-file",
        "workspace",
        "remote",
        "pr-base",
    ])?;
    let pr = a.has("pr");
    if pr && (a.one("forge-repo").is_none() || a.one("title").is_none()) {
        bail!("--pr needs --forge-repo NAME and --title T: the PR is opened with cel pr open");
    }
    let allow = a.all("allow");
    if allow.is_empty() {
        bail!("--allow is required: name the paths this sandbox may change (for example --allow 'docs/**')");
    }
    let allow_modes = a.all("allow-mode");
    if let Some(m) = allow_modes
        .iter()
        .find(|m| !matches!(m.as_str(), "symlink" | "gitlink" | "exec"))
    {
        bail!("--allow-mode is symlink, gitlink or exec, not {m:?}");
    }
    let max_bytes = a.num("max-bytes", 50u64 << 20)?;
    let (r, p, pid) = open(a.id()?)?;
    let src = a.one("path").unwrap_or("/cel/out/branch.bundle");
    let data = p.get(&pid, src, max_bytes).await?;
    let dir = paths::root().join("collect");
    std::fs::create_dir_all(&dir)?;
    let f = dir.join(format!("{}.bundle", r.id));
    std::fs::write(&f, &data)?;
    // The branch is the receipt's when it names one; --branch must then agree.
    let branch = match (&r.branch, a.one("branch")) {
        (Some(b), Some(asked)) if b != asked => {
            bail!("sandbox {} works on {b}, not {asked}", r.id)
        }
        (Some(b), _) => b.clone(),
        (None, Some(asked)) => asked.to_string(),
        (None, None) => bail!("--branch is required: sandbox {} names no branch", r.id),
    };
    let rules = bundle::Rules {
        branch,
        base: a.need("base")?.to_string(),
        allow,
        allow_modes,
        max_bytes,
    };
    let repo = PathBuf::from(a.need("repo")?);
    let res = bundle::check(&f, &repo, &rules, &r.id);
    let _ = std::fs::remove_file(&f);
    let acc = res?;
    let mut v = to_json(&acc);
    if pr {
        v["pr"] = open_pr(a, &r, &repo, &acc)?;
    }
    ok(v)
}

/// The PR open on `branch` in the forge repo, as `cel pr list --head` says
/// it - the first, when there is one. A listing that fails is said, never
/// taken for "none open".
fn open_pr_on(repo: &Path, a: &Args, branch: &str) -> Result<Option<Value>> {
    let root = std::env::var_os("CEL_ROOT")
        .ok_or_else(|| Error::new("CEL_ROOT is not set: run through bin/cel"))?;
    let mut cmd = std::process::Command::new(PathBuf::from(root).join("bin/cel"));
    cmd.current_dir(repo).args([
        "pr",
        "list",
        a.need("forge-repo")?,
        "open",
        "--head",
        branch,
        "--json",
    ]);
    if let Some(w) = a.one("workspace") {
        cmd.args(["--workspace", w]);
    }
    let o = cmd.output()?;
    if !o.status.success() {
        bail!(
            "cel pr list could not list the open PRs of {branch} ({}): {}{}",
            o.status,
            String::from_utf8_lossy(&o.stderr).trim(),
            match String::from_utf8_lossy(&o.stdout).trim() {
                "" => String::new(),
                out => format!(" {out}"),
            }
        );
    }
    let list: Value = serde_json::from_str(String::from_utf8_lossy(&o.stdout).trim())
        .map_err(|e| Error::new(format!("cel pr list did not answer JSON: {e}")))?;
    Ok(list.as_array().and_then(|prs| prs.first().cloned()))
}

/// After the checks: the branch pushed and its PR opened, both with the
/// host's own credentials and tools (git, `cel pr open`); nothing of
/// the sandbox's is used. The forge's answer.
fn open_pr(a: &Args, r: &Receipt, repo: &Path, acc: &bundle::Accepted) -> Result<Value> {
    let remote = a.one("remote").unwrap_or("origin");
    if remote.starts_with('-') {
        bail!("--remote {remote:?} is not a remote");
    }
    let head = format!("refs/heads/{}", acc.branch);
    git_out(
        repo,
        &["push", "--quiet", remote, &format!("{head}:{head}")],
    )?;
    // A PR already open on this branch (a later round of the same run) is
    // the answer: the push above is its update, and never a second PR.
    if let Some(open) = open_pr_on(repo, a, &acc.branch)? {
        return Ok(open);
    }
    // The base as it was named (`main`, `origin/main`), not the commit it
    // resolved to: the PR targets a branch.
    let named = a.need("base")?;
    let base = a.one("pr-base").map(String::from).unwrap_or_else(|| {
        named
            .trim_start_matches("refs/heads/")
            .trim_start_matches(&format!("{remote}/"))
            .to_string()
    });
    let tmp =
        std::env::temp_dir().join(format!("cel-collect-{}-{}.md", r.id, util::random_hex(4)?));
    let body = match a.one("body-file") {
        Some(f) => PathBuf::from(f),
        None => {
            std::fs::write(
                &tmp,
                format!(
                    "From sandbox {} ({}): {} at {}, a fast-forward of {}.\n\nChecked on the host before it was pushed: branch, fast-forward, allowed paths ({} file(s)), size ({} bytes).\n",
                    r.id,
                    r.provider,
                    acc.branch,
                    &acc.commit[..12.min(acc.commit.len())],
                    acc.base,
                    acc.files.len(),
                    acc.bytes
                ),
            )?;
            tmp.clone()
        }
    };
    let root = std::env::var_os("CEL_ROOT")
        .ok_or_else(|| Error::new("CEL_ROOT is not set: run through bin/cel"))?;
    let mut cmd = std::process::Command::new(PathBuf::from(root).join("bin/cel"));
    cmd.current_dir(repo).args([
        "pr",
        "open",
        a.need("forge-repo")?,
        "--head",
        &acc.branch,
        "--base",
        &base,
        "--title",
        a.need("title")?,
        "--json",
    ]);
    cmd.arg("--body-file").arg(&body);
    if let Some(w) = a.one("workspace") {
        cmd.args(["--workspace", w]);
    }
    let o = cmd.output();
    let _ = std::fs::remove_file(&tmp);
    let o = o?;
    if !o.status.success() {
        let why = [o.stdout.as_slice(), o.stderr.as_slice()]
            .iter()
            .map(|b| String::from_utf8_lossy(b).trim().to_string())
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(" ");
        bail!(
            "{} was pushed, but cel pr open failed: {why} - run the same collect again: it is idempotent (the branch only moves forward and the push changes nothing)",
            acc.branch
        );
    }
    let text = String::from_utf8_lossy(&o.stdout);
    Ok(serde_json::from_str(text.trim()).unwrap_or_else(|_| json!(text.trim())))
}

/// The largest file `get` brings back, and the largest result file of a job.
const GET_MAX: u64 = 1 << 30;
pub(crate) const RESULT_MAX: u64 = 64 << 20;

/// One line of a job's own output, made safe to mail: control characters
/// dropped and cut to SUMMARY_LINE_MAX characters.
const SUMMARY_LINE_MAX: usize = 200;
fn summary_line(l: &str) -> String {
    let clean: String = l.chars().filter(|c| !c.is_control()).collect();
    let mut cut: String = clean.chars().take(SUMMARY_LINE_MAX).collect();
    if clean.chars().count() > SUMMARY_LINE_MAX {
        cut.push('…');
    }
    cut
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{fake_agent, with_fake};

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    #[test]
    fn parses_flags_positionals_and_rest() {
        let a = parse(
            "exec",
            &s(&["sbx-1", "--timeout", "5", "--once", "--", "echo", "--x"]),
        )
        .unwrap();
        assert_eq!(a.pos, s(&["sbx-1"]));
        assert_eq!(a.one("timeout"), Some("5"));
        assert!(a.has("once"));
        assert_eq!(a.rest, s(&["echo", "--x"]));
        assert!(a.only(&["timeout"]).is_err());
        assert!(parse("exec", &s(&["--timeout"])).is_err());
    }

    #[test]
    fn result_paths_stay_inside() {
        assert_eq!(result_name("out/r.txt").unwrap(), "out__r.txt");
        assert!(result_name("/etc/passwd").is_err());
        assert!(result_name("../x").is_err());
    }

    /// A standing Rex window never resumes its sandbox: a stopped lane is
    /// refused, and the provider is never asked to start it.
    #[test]
    fn a_standing_window_never_resumes_a_stopped_sandbox() {
        with_fake(|d, rt| {
            fake_agent(rt, "sbx-window-stopped", false);
            receipt::update("sbx-window-stopped", |x| {
                x.state = State::Stopped;
                Ok(())
            })
            .unwrap();
            let a = parse("attach", &s(&["sbx-window-stopped", "--window"])).unwrap();
            let err = rt.block_on(attach(&a)).expect_err("the window is refused");
            assert!(err.to_string().contains("is stopped"), "{err}");
            let calls = std::fs::read_to_string(d.join("fake").join("calls.log")).unwrap();
            assert!(!calls.lines().any(|l| l.starts_with("resume ")), "{calls}");
            assert_eq!(
                receipt::load("sbx-window-stopped").unwrap().state,
                State::Stopped
            );
        });
    }
}
