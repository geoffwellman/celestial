//! SHARED AGENTS (docs/shared-agents.md): agents the owner declares once
//! for the box - a reviewer, a QA agent - for any product's pipeline to
//! name. They are declared in their own file,
//! `${XDG_DATA_HOME:-~/.local/share}/cel/shared/agents.yaml`, the owner's
//! (lib/guard.sh refuses an agent's write there); [`check`] reads it into
//! [`SharedAgent`]s or says, field by field, why it can't, and `cel shared
//! validate` is its command. A long-lived step names one as its owner,
//! `owner: shared:<name>`: `cel pipeline validate`, `save` and `run start`
//! check the name and its kind against this file ([`Declared`]). A run that
//! reaches such a step queues its job in the product's record of the agent,
//! and the box's dispatcher, `cel shared tick`, launches each in its turn
//! ([`crate::jobs`]). The owner stops and starts an agent (`cel shared
//! stop`, `start`), and `cel shared list` says what each is doing.

use std::path::{Path, PathBuf};

use serde_json::{json, Map, Value};

use crate::check::{count, join, keys, one_of, opt_text, show, text, what, Ck, Problem};
use crate::load;
use crate::model::Judges;
use crate::ty::is_word;

/// The shared agents file versions this cel reads.
pub const VERSION: u32 = 1;
/// A step's owner names a shared agent as `shared:<name>`.
pub const PREFIX: &str = "shared:";
/// The longest name: a job's session is `<name>-j<n>`, and a session's
/// name is at most 32 characters.
pub const NAME_MAX: usize = 20;
/// The most jobs one shared agent may run at once, box-wide.
pub const CONCURRENCY_MAX: u32 = 4;

const TOP: &[&str] = &["version", "agents"];
const AGENT: &[&str] = &["name", "kind", "focus", "about", "concurrency"];

/// What a shared agent is: its role, unchanged from a PR's own.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SharedKind {
    /// Reviews a run's PR at its head (core/roles/pr-reviewer.md).
    Reviewer,
    /// Uses the change at its head and checks each criterion
    /// (core/roles/pr-qa.md).
    Qa,
}

impl SharedKind {
    /// As the file writes it.
    pub fn word(self) -> &'static str {
        match self {
            SharedKind::Reviewer => "reviewer",
            SharedKind::Qa => "qa",
        }
    }

    /// The verdict a step it owns returns.
    pub fn judges(self) -> Judges {
        match self {
            SharedKind::Reviewer => Judges::Review,
            SharedKind::Qa => Judges::Qa,
        }
    }

    /// What it is, in a sentence.
    pub fn noun(self) -> &'static str {
        match self {
            SharedKind::Reviewer => "a reviewer",
            SharedKind::Qa => "a QA agent",
        }
    }
}

/// One shared agent, as declared.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SharedAgent {
    pub name: String,
    pub kind: SharedKind,
    /// A QA agent's focus pack (core/roles/focus/qa/<focus>.md); a reviewer
    /// has none.
    pub focus: Option<String>,
    /// Given to each of its jobs.
    pub about: Option<String>,
    /// How many jobs it may run at once, box-wide: 1 to [`CONCURRENCY_MAX`].
    pub concurrency: u32,
}

impl SharedAgent {
    pub fn to_json(&self) -> Value {
        json!({"name": self.name, "kind": self.kind.word(), "focus": self.focus,
            "about": self.about, "concurrency": self.concurrency})
    }
}

/// The box's shared agents as a pipeline is checked against them: the file
/// they are declared in, and its agents - none when there is no file - or
/// why it gives none (it cannot be read, or it is not valid).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Declared {
    pub file: PathBuf,
    pub agents: Result<Vec<SharedAgent>, String>,
}

/// The box's file: `${XDG_DATA_HOME:-$HOME/.local/share}/cel/shared/agents.yaml`.
pub fn file() -> PathBuf {
    let data = std::env::var("XDG_DATA_HOME")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| format!("{}/.local/share", std::env::var("HOME").unwrap_or_default()));
    PathBuf::from(data).join("cel/shared/agents.yaml")
}

/// The QA focus packs there are: the names of `core/roles/focus/qa/*.md`
/// under this cel's root, sorted.
pub fn qa_focus_packs() -> Vec<String> {
    let root = std::env::var("CEL_ROOT").unwrap_or_default();
    let mut out: Vec<String> = std::fs::read_dir(Path::new(&root).join("core/roles/focus/qa"))
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let n = e.file_name().to_string_lossy().into_owned();
            n.strip_suffix(".md").map(str::to_string)
        })
        .collect();
    out.sort();
    out
}

/// Reads the JSON form of a shared agents file, the QA focus packs there
/// are being `qa_focus`: its agents, or every problem with it, each naming
/// its field (`agents.qa.focus`; an agent without a usable name is
/// `agents[1]`, counting from 0) and saying why.
pub fn check(doc: &Value, qa_focus: &[String]) -> Result<Vec<SharedAgent>, Vec<Problem>> {
    let mut ck = Ck::default();
    let o = match doc {
        Value::Object(o) => o,
        Value::Null => {
            ck.bad(
                "(file)",
                "is empty: a shared agents file is a mapping with version and agents",
            );
            return Err(ck.p);
        }
        v => {
            ck.bad(
                "(file)",
                format!("holds {}, not a mapping with version and agents", what(v)),
            );
            return Err(ck.p);
        }
    };
    keys(&mut ck, "", o, TOP, &[]);
    match o.get("version") {
        None => ck.bad(
            "version",
            format!("missing: this cel reads version {VERSION} (version: {VERSION})"),
        ),
        Some(v) if v.as_u64() == Some(u64::from(VERSION)) => {}
        Some(v) => ck.bad(
            "version",
            format!(
                "{} is not a version this cel reads: it reads version {VERSION}",
                show(v)
            ),
        ),
    }
    let mut out: Vec<SharedAgent> = Vec::new();
    let mut names: Vec<String> = Vec::new();
    match o.get("agents") {
        None => ck.bad(
            "agents",
            "missing: the shared agents, a list (each with a name and a kind)",
        ),
        Some(Value::Array(a)) => {
            for (i, v) in a.iter().enumerate() {
                let Value::Object(ao) = v else {
                    ck.bad(
                        &format!("agents[{i}]"),
                        format!("must be a mapping (name, kind, ...), not {}", what(v)),
                    );
                    continue;
                };
                let at = match ao.get("name") {
                    None => {
                        ck.bad(
                            &format!("agents[{i}].name"),
                            "missing: every shared agent has a name, which a step's owner names (shared:<name>)",
                        );
                        format!("agents[{i}]")
                    }
                    Some(Value::String(n))
                        if is_word(n) && n.len() <= NAME_MAX && !names.contains(n) =>
                    {
                        names.push(n.clone());
                        format!("agents.{n}")
                    }
                    Some(v) => {
                        let why = match v.as_str() {
                            Some(n) if names.iter().any(|x| x == n) => format!(
                                "\"{n}\" is the name of another shared agent too: names are unique"
                            ),
                            Some(n) => format!(
                                "\"{n}\" is not a name: lower-case letters, digits, _ and -, at most {NAME_MAX} characters (each job's session is named <name>-j<n>)"
                            ),
                            None => format!("must be text, not {}", what(v)),
                        };
                        ck.bad(&format!("agents[{i}].name"), why);
                        format!("agents[{i}]")
                    }
                };
                if let Some(a) = agent(&mut ck, &at, ao, qa_focus) {
                    out.push(a);
                }
            }
        }
        Some(v) => ck.bad(
            "agents",
            format!("must be a list of shared agents, not {}", what(v)),
        ),
    }
    if ck.p.is_empty() {
        Ok(out)
    } else {
        Err(ck.p)
    }
}

fn agent(
    ck: &mut Ck,
    at: &str,
    o: &Map<String, Value>,
    qa_focus: &[String],
) -> Option<SharedAgent> {
    keys(ck, at, o, AGENT, &[]);
    let start = ck.p.len();
    let kind = match o.get("kind") {
        None => {
            ck.bad(
                &join(at, "kind"),
                "missing: reviewer (reviews a run's PR at its head) or qa (uses the change at its head and checks each criterion)",
            );
            None
        }
        Some(v) => one_of(
            ck,
            &join(at, "kind"),
            v,
            &["reviewer", "qa"],
            "a shared agent's kind",
            "reviewer or qa",
        )
        .map(|k| {
            if k == "qa" {
                SharedKind::Qa
            } else {
                SharedKind::Reviewer
            }
        }),
    };
    let focus = match (kind, o.get("focus")) {
        (Some(SharedKind::Qa), None) => {
            ck.bad(
                &join(at, "focus"),
                format!(
                    "missing: a QA agent uses the change with one focus pack ({})",
                    qa_focus.join(", ")
                ),
            );
            None
        }
        (Some(SharedKind::Qa), Some(v)) => text(ck, &join(at, "focus"), v).filter(|f| {
            let ok = qa_focus.iter().any(|x| x == f);
            if !ok {
                ck.bad(
                    &join(at, "focus"),
                    format!(
                        "\"{f}\" is not a QA focus pack (core/roles/focus/qa/): {}",
                        qa_focus.join(", ")
                    ),
                );
            }
            ok
        }),
        (Some(SharedKind::Reviewer), Some(_)) => {
            ck.bad(
                &join(at, "focus"),
                "a reviewer takes no focus: it reviews the whole change (focus is a QA agent's)",
            );
            None
        }
        _ => None,
    };
    let about = opt_text(ck, at, o, "about");
    let concurrency = match o.get("concurrency") {
        None => Some(1),
        Some(v) => count(ck, &join(at, "concurrency"), v).filter(|n| {
            let ok = *n <= CONCURRENCY_MAX;
            if !ok {
                ck.bad(
                    &join(at, "concurrency"),
                    format!("{n} is more than {CONCURRENCY_MAX}, the most jobs one shared agent runs at once"),
                );
            }
            ok
        }),
    };
    let name = o.get("name").and_then(Value::as_str)?.to_string();
    if ck.p.len() != start {
        return None;
    }
    Some(SharedAgent {
        name,
        kind: kind?,
        focus,
        about,
        concurrency: concurrency?,
    })
}

/// The file at `path`, read and checked: None when there is none; its
/// agents, or every problem with it (one, `(file)`, when it is not YAML
/// that can be read).
pub fn read(path: &Path) -> Result<Option<Vec<SharedAgent>>, Vec<Problem>> {
    if !path.exists() {
        return Ok(None);
    }
    let doc = load::yaml_json(path).map_err(|e| {
        vec![Problem {
            field: "(file)".into(),
            reason: format!("is not YAML that can be read: {e}"),
        }]
    })?;
    check(&doc, &qa_focus_packs()).map(Some)
}

/// The box's shared agents, read from this host: what `cel pipeline
/// validate`, `save` and `run start` check a pipeline against.
pub fn declared() -> Declared {
    let file = file();
    let agents = match read(&file) {
        Ok(a) => Ok(a.unwrap_or_default()),
        Err(ps) => Err(format!(
            "is not valid ({} problem{}, the first: {})",
            ps.len(),
            if ps.len() == 1 { "" } else { "s" },
            ps.first().map(ToString::to_string).unwrap_or_default()
        )),
    };
    Declared { file, agents }
}

/// The shared agent `name` as `d` declares it; why not, as a pipeline's
/// problem says it: the box's file cannot be checked, or it declares no
/// such agent (and the names it does).
pub fn find<'a>(d: &'a Declared, name: &str) -> Result<&'a SharedAgent, String> {
    let owner = format!("{PREFIX}{name}");
    let file = d.file.display();
    let agents = d.agents.as_ref().map_err(|why| {
        format!("\"{owner}\" cannot be checked: the box's shared agents file ({file}) {why} - see cel shared validate")
    })?;
    agents.iter().find(|a| a.name == name).ok_or_else(|| {
        let names: Vec<&str> = agents.iter().map(|a| a.name.as_str()).collect();
        let names = if names.is_empty() {
            "none".to_string()
        } else {
            names.join(", ")
        };
        format!("\"{owner}\" is not a shared agent of this box (declared in {file}: {names}): declare it in that file (docs/shared-agents.md), or use owner: product-agent")
    })
}

/// Does `a` fit the step `label`, which returns `judges`: a reviewer owns a
/// step that returns a review's verdict, a QA agent one that returns QA's
/// outcome. Why not, when it does not.
pub fn kind_fits(a: &SharedAgent, label: &str, judges: Option<Judges>) -> Result<(), String> {
    let says = |j: Judges| match j {
        Judges::Review => "a review's verdict (approved|changes)",
        Judges::Qa => "QA's outcome (pass|fail)",
    };
    let (owner, want, noun) = (
        format!("{PREFIX}{}", a.name),
        a.kind.judges(),
        a.kind.noun(),
    );
    match judges {
        Some(j) if j == want => Ok(()),
        Some(j) => Err(format!(
            "{owner} is {noun}, and {label} returns {}: a step {noun} owns returns {}",
            says(j),
            says(want)
        )),
        None => Err(format!(
            "{owner} is {noun}, and {label} returns no verdict: a step {noun} owns returns {}",
            says(want)
        )),
    }
}

const USAGE: &str = "\
usage: cel shared validate [--json]
       cel shared list [--json]
       cel shared stop <name> [--note <text>]
       cel shared start <name>
       cel shared tick [--json]

  validate checks the box's shared agents file,
  ~/.local/share/cel/shared/agents.yaml (docs/shared-agents.md): the
  agents the owner declares once for the box, for any product's pipeline
  to name as a step's owner (shared:<name>). Each problem names its field
  and says why. No file declares no shared agents. With --json, one
  object: file, exists, valid, problems and, when it is valid, the agents
  as read.
  Exit 0: the file is valid, or there is none; 1: it is not valid; 2: a
  usage error.

  list says what each shared agent is doing, box-wide, read only: as
  declared, whether it takes jobs or the owner stopped it, its jobs
  running (workspace, product, run, step, round, PR, head, since), its
  jobs waiting by product (how many, the oldest) and its last 10 ended. A
  workspace whose records cannot be read is named, and the rest is given.
  With --json, one object: file, and agents - the fields
  docs/shared-agents.md lists.
  Exit 0: it was said; 1: the box's file is not valid; 2: a usage error.

  stop and start are the owner's alone (an agent is refused, and nothing
  is written). stop: the agent takes no job from any product until he
  starts it again - the dispatcher launches nothing of it, each running
  job of it is ended on its run's next pass (its step failing to its
  run's card), each queued one waits, and each product's agent is told
  once. start: its waiting jobs launch again, the product served least
  recently first.
  Exit 0: done, or nothing to do; 1: refused; 2: a usage error.

  tick is the box's dispatcher, one pass (the steward runs it each tick,
  after every workspace's runs): for each declared agent, the jobs every
  registered workspace's runs queued for it, launched in turn - among
  products with a job waiting, the one launched least recently first -
  within its concurrency, the box's agent budget and memory floor, and
  never while the owner has stopped it. With --json, one object: agents,
  each with what it did or why it could not be passed over.
  Exit 0: every agent was passed over; 1: one could not be, or the box's
  file is not valid; 2: a usage error.
";

/// `cel shared <verb>`.
pub fn main(args: &[String]) -> i32 {
    let (sub, rest) = match args.split_first() {
        Some((s, r)) => (s.as_str(), r),
        None => ("help", &[][..]),
    };
    match sub {
        "validate" => validate(rest),
        "list" => list(rest),
        "stop" => owner(true, rest),
        "start" => owner(false, rest),
        "tick" => tick(rest),
        "help" | "--help" | "-h" => {
            print!("{USAGE}");
            0
        }
        _ => {
            eprint!("cel shared: unknown verb '{sub}'\n\n{USAGE}");
            2
        }
    }
}

/// `cel shared stop <name> [--note <text>]` and `cel shared start <name>`:
/// the owner stops a shared agent, or starts it again
/// ([`crate::jobs::stop`], [`crate::jobs::start`]). An agent is refused,
/// by the test `cel pipeline resume` uses, and nothing is written; so is a
/// name the box does not declare.
fn owner(stop: bool, args: &[String]) -> i32 {
    let verb = if stop { "stop" } else { "start" };
    let (mut name, mut note) = (None, None);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "-h" | "--help" => {
                print!("{USAGE}");
                return 0;
            }
            "--note" if stop => match it.next() {
                Some(n) => note = Some(n.clone()),
                None => {
                    eprint!("cel shared stop: --note takes the text of the note\n\n{USAGE}");
                    return 2;
                }
            },
            s if s.starts_with('-') => {
                eprint!("cel shared {verb}: unknown argument '{s}'\n\n{USAGE}");
                return 2;
            }
            s if name.is_none() => name = Some(s.to_string()),
            s => {
                eprint!("cel shared {verb}: it takes one shared agent's name, and '{s}' is a second\n\n{USAGE}");
                return 2;
            }
        }
    }
    let Some(name) = name else {
        eprint!("cel shared {verb}: it takes a shared agent's name\n\n{USAGE}");
        return 2;
    };
    if let Some(own) = cel_inbox::agent_mailbox() {
        eprintln!(
            "cel shared {verb}: {}ing shared:{name} is the owner's, and this is an agent ({own}) - nothing done",
            if stop { "stopp" } else { "start" }
        );
        return 1;
    }
    let d = declared();
    if let Err(why) = find(&d, &name) {
        eprintln!("cel shared {verb}: {why} - nothing done");
        return 1;
    }
    let now = cel_format::time::epoch_secs();
    let r = if stop {
        crate::jobs::stop(&d.file, &name, note.as_deref(), now)
    } else {
        crate::jobs::start(&d.file, &name, now)
    };
    match r {
        Ok(line) => {
            println!("{line}");
            0
        }
        Err(e) => {
            eprintln!("cel shared {verb}: {e}");
            1
        }
    }
}

/// `cel shared list [--json]` ([`crate::jobs::list`]).
fn list(args: &[String]) -> i32 {
    let mut json_out = false;
    for a in args {
        match a.as_str() {
            "--json" => json_out = true,
            "-h" | "--help" => {
                print!("{USAGE}");
                return 0;
            }
            s => {
                eprint!("cel shared list: unknown argument '{s}'\n\n{USAGE}");
                return 2;
            }
        }
    }
    let mut hands = crate::hands::BoxHost::until(
        std::time::Instant::now() + std::time::Duration::from_secs(TICK_SECS),
    );
    let d = declared();
    let v = match crate::jobs::list(&d, &mut hands) {
        Ok(v) => v,
        Err(e) => {
            if json_out {
                println!(
                    "{}",
                    json!({"file": d.file.display().to_string(), "agents": [], "error": e})
                );
            } else {
                eprintln!("cel shared list: {e}");
            }
            return 1;
        }
    };
    if json_out {
        println!("{v}");
    } else {
        print!("{}", listed(&v));
    }
    0
}

/// [`crate::jobs::list`]'s answer for a person: one short block an agent.
fn listed(v: &Value) -> String {
    let agents = v["agents"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    if agents.is_empty() {
        return format!(
            "{}: the box declares no shared agents\n",
            v["file"].as_str().unwrap_or_default()
        );
    }
    let s = |x: &Value, k: &str| x[k].as_str().unwrap_or_default().to_string();
    let hm = |x: &Value, k: &str| s(x, k).get(11..16).unwrap_or_default().to_string();
    let whose = |x: &Value| format!("{}'s {}", s(x, "ws"), s(x, "product"));
    let job = |x: &Value| {
        format!(
            "{}, run {} {} (round {}), {} at {}",
            whose(x),
            s(x, "run"),
            s(x, "step"),
            x["round"],
            s(x, "pr"),
            s(x, "head").get(..12).unwrap_or_default()
        )
    };
    let mut out = String::new();
    for a in agents {
        let kind = match a["focus"].as_str() {
            Some(f) => format!("{}, focus {f}", s(a, "kind")),
            None => s(a, "kind"),
        };
        out += &format!(
            "shared:{} ({kind}, {} at a time) - {}\n",
            s(a, "name"),
            a["concurrency"],
            s(a, "state")
        );
        let arr = |k: &str| a[k].as_array().cloned().unwrap_or_default();
        let (jobs, queue, recent) = (arr("jobs"), arr("queue"), arr("recent"));
        for j in &jobs {
            out += &format!(
                "  running: {}, {} since {} ({})\n",
                job(j),
                s(j, "state"),
                hm(j, "since"),
                s(j, "job")
            );
        }
        if !queue.is_empty() {
            let each: Vec<String> = queue
                .iter()
                .map(|q| {
                    format!(
                        "{} {}, the oldest since {}",
                        whose(q),
                        q["waiting"],
                        hm(q, "oldest")
                    )
                })
                .collect();
            out += &format!("  waiting: {}\n", each.join("; "));
        }
        for r in recent.iter().take(3) {
            let how = match r["verdict"].as_str() {
                Some(v) => format!("{}, {v}", s(r, "outcome")),
                None => s(r, "outcome"),
            };
            let took = r["took_secs"]
                .as_i64()
                .map(|t| format!(", took {}", crate::run::dur(t)))
                .unwrap_or_default();
            out += &format!("  ended: {}: {how} at {}{took}\n", job(r), hm(r, "ended"));
        }
        if recent.len() > 3 {
            out += &format!(
                "  ({} more ended: cel shared list --json)\n",
                recent.len() - 3
            );
        }
        if jobs.is_empty() && queue.is_empty() && recent.is_empty() {
            out += "  no job running, waiting or ended\n";
        }
        for u in arr("unread") {
            out += &format!("  not read: {}\n", u.as_str().unwrap_or_default());
        }
    }
    out
}

/// How long one pass of the dispatcher may take, of a steward tick: no
/// more launches start past it (each is detached, so a launch is quick).
pub const TICK_SECS: u64 = 20;

/// `cel shared tick [--json]`.
fn tick(args: &[String]) -> i32 {
    let mut json_out = false;
    for a in args {
        match a.as_str() {
            "--json" => json_out = true,
            "-h" | "--help" => {
                print!("{USAGE}");
                return 0;
            }
            s => {
                eprint!("cel shared tick: unknown argument '{s}'\n\n{USAGE}");
                return 2;
            }
        }
    }
    let mut hands = crate::hands::BoxHost::until(
        std::time::Instant::now() + std::time::Duration::from_secs(TICK_SECS),
    );
    let agents = match crate::jobs::tick(&declared(), &mut hands, cel_format::time::epoch_secs()) {
        Ok(a) => a,
        Err(e) => {
            if json_out {
                println!("{}", json!({"agents": [], "error": e}));
            } else {
                eprintln!("cel shared tick: {e}");
            }
            return 1;
        }
    };
    let mut ok = true;
    let mut report = Vec::new();
    for (name, did) in &agents {
        match did {
            Ok(did) => {
                if !json_out {
                    for d in did {
                        println!("shared:{name}: {d}");
                    }
                }
                report.push(json!({"name": name, "did": did}));
            }
            Err(e) => {
                ok = false;
                if !json_out {
                    eprintln!("shared:{name}: {e}");
                }
                report.push(json!({"name": name, "error": e}));
            }
        }
    }
    if json_out {
        println!("{}", json!({ "agents": report }));
    }
    i32::from(!ok)
}

/// `cel shared validate [--json]`.
fn validate(args: &[String]) -> i32 {
    let mut json_out = false;
    for a in args {
        match a.as_str() {
            "--json" => json_out = true,
            "-h" | "--help" => {
                print!("{USAGE}");
                return 0;
            }
            s => {
                eprint!("cel shared validate: unknown argument '{s}'\n\n{USAGE}");
                return 2;
            }
        }
    }
    let path = file();
    let shown = path.display().to_string();
    let r = read(&path);
    if json_out {
        let problems: Vec<Value> = r
            .as_ref()
            .err()
            .into_iter()
            .flatten()
            .map(|p| json!({"field": p.field, "reason": p.reason}))
            .collect();
        let agents = match &r {
            Ok(a) => Value::Array(a.iter().flatten().map(SharedAgent::to_json).collect()),
            Err(_) => Value::Null,
        };
        println!(
            "{}",
            json!({"file": shown, "exists": path.exists(), "valid": r.is_ok(),
                "problems": problems, "agents": agents})
        );
        return i32::from(r.is_err());
    }
    match r {
        Ok(None) => {
            println!("{shown}: no such file - the box declares no shared agents");
            0
        }
        Ok(Some(agents)) => {
            let each: Vec<String> = agents
                .iter()
                .map(|a| match &a.focus {
                    Some(f) => format!("{} ({}, focus {f})", a.name, a.kind.word()),
                    None => format!("{} ({})", a.name, a.kind.word()),
                })
                .collect();
            println!(
                "{shown}: valid - {} shared agent{}{}",
                agents.len(),
                if agents.len() == 1 { "" } else { "s" },
                if each.is_empty() {
                    String::new()
                } else {
                    format!(": {}", each.join(", "))
                }
            );
            0
        }
        Err(ps) => {
            for p in &ps {
                eprintln!("{shown}: {p}");
            }
            eprintln!(
                "{shown}: not valid - {} problem{}",
                ps.len(),
                if ps.len() == 1 { "" } else { "s" }
            );
            1
        }
    }
}
