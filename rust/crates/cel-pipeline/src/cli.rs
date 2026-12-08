//! `cel pipeline <verb>` (docs/pipelines.md): `validate` checks pipeline
//! files; `save` writes one, checked first, for the owner; `run list` and
//! `run show` read run records; `tick` is one pass of the run engine over
//! this workspace's runs, moving them and running their steps (the steward
//! runs it); `adopt` makes a run of an open PR ([`crate::adopt`]); `key`
//! gives an agent step's agent its step key.

use std::path::{Path, PathBuf};

use cel_format::time;
use serde_json::{json, Value};

use crate::cards::Decide;
use crate::check::{check, Problem};
use crate::engine;
use crate::hands::Host;
use crate::load;
use crate::model::Pipeline;
use crate::run::{dur, Position, Run, RunState, StepStatus};
use crate::steps::{self, Hands};

const USAGE: &str = "\
usage: cel pipeline validate [<product> | <file.yaml>]... [--json]
       cel pipeline save <product> [--file <path>] [--check] [--json]
       cel pipeline run list [<product>] [--latest <n>] [--json]
       cel pipeline run show <product> <run-id> [--json]
       cel pipeline tick [<product>] [--json]
       cel pipeline adopt <repo>#<n> | <product> [--dry-run] [--json]
       cel pipeline key <product> <run-id> <step>

  validate checks pipeline files (docs/pipelines.md). With no argument:
  every file in this workspace's .cel/pipelines/. A product's name reads
  .cel/pipelines/<product>.yaml; a path reads that file. Each problem names
  its field and says why. With --json, each file's object also holds the
  file as written (text) and, when it is valid, the pipeline as read.
  save writes <product>'s pipeline file, .cel/pipelines/<product>.yaml in
  this workspace, from --file <path> or what is piped in. It is checked
  first, as validate checks the file there, with the same words; while it
  is not valid nothing is written. A valid one replaces the file at once
  (written beside it, then renamed). The owner's alone: an agent is
  refused. --check checks it as save would and writes nothing.
  run list lists this workspace's runs (of <product> only, when named),
  oldest first: where each is and what it has cost. --latest <n> lists
  every run not yet done, and of the done ones only the <n> latest of each
  product (the rest are not read).
  run show shows one run: its steps, their states, rounds, costs and
  verdicts, what each step handed over, and how the run moved.
  tick is one pass of the run engine over this workspace's runs (of
  <product> only, when named): the step each run is at is started by its
  kind - an agent's (cel agent start, mailed its task), a command's, the
  owner's card or the checkpoint's call - and, once it ends, what it handed
  over is checked against the fields it declares; each run whose step has
  ended moves by its pipeline's rules, or parks at a limit with one
  decision card; a run a rule or a failed step sends to ask or park gets
  one card too; a waiting run whose card a person answers moves where the
  answer says; a run whose record has problems is halted, with one card.
  The steward runs it every tick. It prints what it did, one line per
  thing.
  adopt makes a run of an open PR that was built before its product had
  runs (docs/pipelines.md \"Adopting open PRs\"): <repo>#<n> for one PR,
  <product> for every open PR of that product. Each becomes a run at the
  step its pipeline and the PR's state imply - no verdict for its head: at
  the review step; changes asked for at its head: back where the review
  step's rule sends it, that round counted; approved at its head with no
  check failed: at the step after review - recorded as the run engine's
  own events, each marked adopted. A PR that has a run already is left
  exactly as it is; a draft, a PR approved at a head that cannot land (a
  check failed, or it conflicts with its base), and one that fits no step
  of the pipeline are not adopted, and say why. Every open PR is listed
  with what became of it. Adopt starts no agent, mails nothing and does
  not touch the PR: the run engine's next pass takes an adopted run on. A
  product's PRs are adopted by its own agent or by a person. --dry-run
  says what would be adopted, and writes nothing.
  key prints the step key of an agent step that is running: an agent gets
  its own step's key only (as an agent reads only its own mail), a person
  any. The agent's handover carries it (docs/pipelines.md \"Step keys\").
  --json prints JSON instead.
  Exit 0: every file is valid (saved, for save), the runs were read, every
  run was passed over, or every PR was adopted or had a run; 1: a file is
  not valid, an agent asked to save, a run or file cannot be read or
  written, or a PR was not adopted; 2: a usage error.
";

pub fn main(args: &[String]) -> i32 {
    let (sub, rest) = match args.split_first() {
        Some((s, r)) => (s.as_str(), r),
        None => ("help", &[][..]),
    };
    match sub {
        "validate" => validate(rest),
        "save" => save(rest),
        "run" => run(rest),
        "tick" => tick(rest),
        "adopt" => crate::adopt::main(rest, USAGE),
        "key" => key(rest),
        "help" | "--help" | "-h" => {
            print!("{USAGE}");
            0
        }
        _ => {
            eprint!("cel pipeline: unknown verb '{sub}'\n\n{USAGE}");
            2
        }
    }
}

fn validate(args: &[String]) -> i32 {
    let mut json_out = false;
    let mut names: Vec<&str> = Vec::new();
    for a in args {
        match a.as_str() {
            "--json" => json_out = true,
            "-h" | "--help" => {
                print!("{USAGE}");
                return 0;
            }
            s if s.starts_with('-') => {
                eprint!("cel pipeline validate: unknown argument '{s}'\n\n{USAGE}");
                return 2;
            }
            s => names.push(s),
        }
    }
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let ws = load::ws_current(&cwd);
    let mut files: Vec<(String, PathBuf)> = Vec::new();
    if names.is_empty() {
        let Some(ws) = &ws else {
            eprintln!("cel pipeline validate: not in a workspace - name a pipeline file");
            return 2;
        };
        files.extend(
            load::files_in(ws)
                .into_iter()
                .map(|p| (p.display().to_string(), p)),
        );
        if files.is_empty() {
            if json_out {
                println!("[]");
            } else {
                println!(
                    "no pipeline files in {}",
                    ws.join(".cel/pipelines").display()
                );
            }
            return 0;
        }
    }
    for n in names {
        if n.contains('/') || n.ends_with(".yaml") || n.ends_with(".yml") {
            files.push((n.to_string(), cwd.join(n)));
            continue;
        }
        let Some(ws) = &ws else {
            eprintln!("cel pipeline validate: not in a workspace, so \"{n}\" names no file - give the file's path");
            return 2;
        };
        let p = ws.join(".cel/pipelines").join(format!("{n}.yaml"));
        files.push((p.display().to_string(), p));
    }

    let mut valid = true;
    let mut report = Vec::new();
    for (shown, path) in &files {
        let r = one(path);
        valid &= r.is_ok();
        if json_out {
            let text = std::fs::read_to_string(path).ok();
            report.push(as_json(shown, &r, text.as_deref()));
            continue;
        }
        say(shown, &r);
    }
    if json_out {
        println!("{}", Value::Array(report));
    }
    i32::from(!valid)
}

/// One file's object in validate's --json: file, valid, problems, the file
/// as written (`text`, null when it could not be read) and the pipeline as
/// read (null unless valid).
fn as_json(shown: &str, r: &Result<Pipeline, Vec<Problem>>, text: Option<&str>) -> Value {
    let problems: Vec<Value> = r
        .as_ref()
        .err()
        .into_iter()
        .flatten()
        .map(|p| json!({"field": p.field, "reason": p.reason}))
        .collect();
    json!({"file": shown, "valid": r.is_ok(), "problems": problems, "text": text,
        "pipeline": r.as_ref().ok().map(Pipeline::to_json)})
}

/// One file's lines in validate's words: one for a valid file, on stdout;
/// one per problem and a count, on stderr.
fn say(shown: &str, r: &Result<Pipeline, Vec<Problem>>) {
    match r {
        Ok(p) => {
            let ids: Vec<&str> = p.steps.iter().map(|s| s.id.as_str()).collect();
            println!(
                "{shown}: valid - {} steps ({}), {} recurring job{}",
                ids.len(),
                ids.join(" > "),
                p.recurring.len(),
                if p.recurring.len() == 1 { "" } else { "s" }
            );
        }
        Err(ps) => {
            for p in ps {
                eprintln!("{shown}: {p}");
            }
            eprintln!(
                "{shown}: not valid - {} problem{}",
                ps.len(),
                if ps.len() == 1 { "" } else { "s" }
            );
        }
    }
}

fn whole(reason: impl Into<String>) -> Vec<Problem> {
    vec![Problem {
        field: "(file)".into(),
        reason: reason.into(),
    }]
}

/// One file: its pipeline, or every problem with it - those of the schema,
/// and, for a file in a workspace's .cel/pipelines/, a product that
/// workspace does not have.
fn one(path: &Path) -> Result<Pipeline, Vec<Problem>> {
    if !path.is_file() {
        return Err(whole(
            "does not exist: a product without a pipeline file has no pipeline",
        ));
    }
    if path.extension().and_then(|x| x.to_str()) != Some("yaml") {
        return Err(whole("is not named <product>.yaml, as a pipeline file is"));
    }
    let stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or_default();
    judge(load::yaml_json(path), stem, load::ws_of(path).as_deref())
}

/// A file's YAML (as JSON, or what kept it from being read) judged as the
/// file `<stem>.yaml` is: the schema, and, in the workspace at `ws`, that
/// the product it names is one of the workspace's.
fn judge(
    doc: Result<Value, String>,
    stem: &str,
    ws: Option<&Path>,
) -> Result<Pipeline, Vec<Problem>> {
    let doc = doc.map_err(|e| whole(format!("is not YAML that can be read: {e}")))?;
    let mut extra = Vec::new();
    if let (Some(ws), Some(p)) = (ws, doc.get("pipeline").and_then(Value::as_str)) {
        match load::products(ws) {
            Ok(list) if !list.iter().any(|x| x == p) => extra.push(Problem {
                field: "pipeline".into(),
                reason: format!(
                    "\"{p}\" is not a product of the workspace at {} (its products: {})",
                    ws.display(),
                    list.join(", ")
                ),
            }),
            Ok(_) => {}
            Err(e) => extra.push(Problem {
                field: "pipeline".into(),
                reason: format!("the workspace's products could not be read: {e}"),
            }),
        }
    }
    match check(&doc, Some(stem)) {
        Ok(p) if extra.is_empty() => Ok(p),
        Ok(_) => Err(extra),
        Err(mut ps) => {
            ps.extend(extra);
            Err(ps)
        }
    }
}

/// The most a pipeline file save takes: more is not a pipeline.
const SAVE_MAX_BYTES: u64 = 1 << 20;

/// What [`save_draft`] found: the file it is for, the draft judged as that
/// file, and whether it was written.
pub struct Saved {
    pub file: PathBuf,
    pub result: Result<Pipeline, Vec<Problem>>,
    pub saved: bool,
}

/// `<ws>/.cel/pipelines/<product>.yaml` from `text`: judged as that file is
/// by `cel pipeline validate`, and, when it is valid and `write`, written
/// beside it and renamed over it, so a reader sees the old file or the new
/// one whole. An invalid one writes nothing. Err: it could not be read or
/// written at all.
pub fn save_draft(ws: &Path, product: &str, text: &str, write: bool) -> Result<Saved, String> {
    let dir = ws.join(".cel/pipelines");
    let file = dir.join(format!("{product}.yaml"));
    if write {
        std::fs::create_dir_all(&dir).map_err(|e| format!("cannot make {}: {e}", dir.display()))?;
    }
    let beside = if dir.is_dir() {
        dir.clone()
    } else {
        std::env::temp_dir()
    };
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.subsec_nanos());
    let tmp = beside.join(format!(
        ".{product}.yaml.{}-{nanos}.tmp",
        std::process::id()
    ));
    let put = || -> std::io::Result<()> {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        f.write_all(text.as_bytes())?;
        f.sync_all()
    };
    if let Err(e) = put() {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("cannot write {}: {e}", tmp.display()));
    }
    let (tmp_s, file_s) = (tmp.display().to_string(), file.display().to_string());
    let doc = load::yaml_json(&tmp).map_err(|e| e.replace(&tmp_s, &file_s));
    let result = judge(doc, product, Some(ws));
    if !write || result.is_err() {
        let _ = std::fs::remove_file(&tmp);
        return Ok(Saved {
            file,
            result,
            saved: false,
        });
    }
    if let Err(e) = std::fs::rename(&tmp, &file) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("cannot write {file_s}: {e}"));
    }
    Ok(Saved {
        file,
        result,
        saved: true,
    })
}

/// Why `cel pipeline save` refuses this process, or None: an agent, by the
/// rule an agent reads only its own mail by (cel_inbox::agent_mailbox - its
/// launch's marks, on it or any process above it), as `key` refuses one
/// another's step key. A person's shell and the dashboard's own unit carry
/// no launch, so they save.
fn save_refused(product: &str) -> Option<String> {
    let own = cel_inbox::agent_mailbox()?;
    Some(format!(
        "cel pipeline save: {product}'s pipeline is the owner's to save, and this is an agent ({own}) - nothing written; check a draft with cel pipeline save {product} --check"
    ))
}

/// `cel pipeline save <product> [--file <path>] [--check] [--json]`.
fn save(args: &[String]) -> i32 {
    let usage = |why: &str| {
        eprint!("cel pipeline save: {why}\n\n{USAGE}");
        2
    };
    let (mut json_out, mut check_only) = (false, false);
    let mut from: Option<&str> = None;
    let mut words: Vec<&str> = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--json" => json_out = true,
            "--check" => check_only = true,
            "--file" => match it.next() {
                Some(f) => from = Some(f),
                None => return usage("--file takes a path"),
            },
            "-h" | "--help" => {
                print!("{USAGE}");
                return 0;
            }
            s if s.starts_with('-') => return usage(&format!("unknown argument '{s}'")),
            s => words.push(s),
        }
    }
    let [product] = words.as_slice() else {
        return usage("it takes one product");
    };
    if product.starts_with('.')
        || product.contains(['/', '\\'])
        || product.chars().any(char::is_whitespace)
    {
        return usage(&format!("\"{product}\" is not a product's name"));
    }
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let Some(ws) = load::ws_current(&cwd) else {
        eprintln!("cel pipeline save: not in a workspace - a pipeline is saved in a workspace's .cel/pipelines/");
        return 2;
    };
    let file = ws.join(".cel/pipelines").join(format!("{product}.yaml"));
    // with --json, what stopped it: `refused` (an agent), else `error`
    let fail = |key: &str, why: String| {
        if json_out {
            let mut o = json!({"file": file.display().to_string(), "saved": false});
            o[key] = Value::String(why);
            println!("{o}");
        } else {
            eprintln!("{why}");
        }
        1
    };
    if !check_only {
        if let Some(why) = save_refused(product) {
            return fail("refused", why);
        }
    }
    let text = match read_draft(from) {
        Ok(t) => t,
        Err(why) if why.starts_with("usage: ") => return usage(&why["usage: ".len()..]),
        Err(why) => return fail("error", format!("cel pipeline save: {why}")),
    };
    let s = match save_draft(&ws, product, &text, !check_only) {
        Ok(s) => s,
        Err(why) => return fail("error", format!("cel pipeline save: {why}")),
    };
    let shown = s.file.display().to_string();
    if json_out {
        let mut o = as_json(&shown, &s.result, Some(&text));
        o["saved"] = Value::Bool(s.saved);
        println!("{o}");
    } else {
        say(&shown, &s.result);
        if s.saved {
            println!("saved {shown}");
        } else if s.result.is_err() && !check_only {
            eprintln!("cel pipeline save: nothing written - {shown} is as it was");
        }
    }
    i32::from(s.result.is_err())
}

/// The draft save is given: the file at `from`, else what is piped in (a
/// terminal is no file). Err "usage: ..." for a usage error.
fn read_draft(from: Option<&str>) -> Result<String, String> {
    use std::io::{IsTerminal, Read};
    let mut bytes = Vec::new();
    match from {
        Some(f) => {
            let h = std::fs::File::open(f).map_err(|e| format!("cannot read {f}: {e}"))?;
            h.take(SAVE_MAX_BYTES + 1)
                .read_to_end(&mut bytes)
                .map_err(|e| format!("cannot read {f}: {e}"))?;
        }
        None => {
            let stdin = std::io::stdin();
            if stdin.is_terminal() {
                return Err("usage: give the file with --file <path>, or pipe it in".into());
            }
            stdin
                .lock()
                .take(SAVE_MAX_BYTES + 1)
                .read_to_end(&mut bytes)
                .map_err(|e| format!("cannot read what was piped in: {e}"))?;
        }
    }
    if bytes.len() as u64 > SAVE_MAX_BYTES {
        return Err(format!(
            "the file is over {} KiB: a pipeline file is far smaller",
            SAVE_MAX_BYTES >> 10
        ));
    }
    String::from_utf8(bytes).map_err(|_| "the file is not UTF-8 text".into())
}

/// `cel pipeline run <list|show>`.
fn run(args: &[String]) -> i32 {
    let mut json_out = false;
    let mut latest: Option<usize> = None;
    let mut words: Vec<&str> = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--json" => json_out = true,
            "--latest" => match it.next().and_then(|n| n.parse::<usize>().ok()) {
                Some(n) => latest = Some(n),
                None => {
                    eprint!("cel pipeline run: --latest takes a number of runs\n\n{USAGE}");
                    return 2;
                }
            },
            "-h" | "--help" => {
                print!("{USAGE}");
                return 0;
            }
            s if s.starts_with('-') => {
                eprint!("cel pipeline run: unknown argument '{s}'\n\n{USAGE}");
                return 2;
            }
            s => words.push(s),
        }
    }
    let usage = |why: &str| {
        eprint!("cel pipeline run: {why}\n\n{USAGE}");
        2
    };
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let Some(ws) = load::ws_current(&cwd) else {
        eprintln!(
            "cel pipeline run: not in a workspace - runs are kept in a workspace's .cel/runs/"
        );
        return 2;
    };
    match words.as_slice() {
        ["list"] => list(&ws, None, latest, json_out),
        ["list", product] => list(&ws, Some(product), latest, json_out),
        ["show", _, _] if latest.is_some() => usage("--latest is for list"),
        ["show", product, id] => show(&ws, product, id, json_out),
        ["show", ..] => usage("show takes a product and a run id"),
        ["list", ..] => usage("list takes at most a product"),
        [] => usage("say list or show"),
        [w, ..] => usage(&format!("unknown verb '{w}'")),
    }
}

fn list(ws: &Path, product: Option<&str>, latest: Option<usize>, json_out: bool) -> i32 {
    let mut runs = match Run::all(ws, product) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("cel pipeline run list: {e}");
            return 1;
        }
    };
    if let Some(n) = latest {
        // newest first per product, done runs past the n-th dropped unread
        let mut kept = vec![false; runs.len()];
        let mut done: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
        for (k, r) in runs.iter().enumerate().rev() {
            if !r.looks_done() {
                kept[k] = true;
                continue;
            }
            let seen = done.entry(r.product().to_string()).or_default();
            kept[k] = *seen < n;
            *seen += 1;
        }
        let mut k = 0;
        runs.retain(|_| {
            k += 1;
            kept[k - 1]
        });
    }
    let mut ok = true;
    let mut report = Vec::new();
    let mut rows = Vec::new();
    for r in &runs {
        match r.state() {
            Ok(s) => {
                report.push(json!({
                    "product": s.product, "id": s.id, "status": s.status(),
                    "at": at_step(&s), "cost_usd": s.cost_usd(),
                    "created_at": s.created_at, "updated_at": s.updated_at,
                    "input": s.input, "said": where_is(&s), "card": s.card,
                }));
                rows.push([
                    s.product.clone(),
                    s.id.clone(),
                    where_is(&s),
                    format!("USD {:.2}", s.cost_usd()),
                    format!("started {}", s.created_at),
                ]);
            }
            Err(e) => {
                ok = false;
                report.push(json!({"product": r.product(), "id": r.id(), "error": e.to_string()}));
                rows.push([
                    r.product().to_string(),
                    r.id().to_string(),
                    format!("unreadable: {e}"),
                    String::new(),
                    String::new(),
                ]);
            }
        }
    }
    if json_out {
        println!("{}", Value::Array(report));
    } else if rows.is_empty() {
        let place = crate::run::runs_dir(ws);
        match product {
            Some(p) => println!("no runs of {p} in {}", place.display()),
            None => println!("no runs in {}", place.display()),
        }
    } else {
        print!("{}", table(&rows));
    }
    i32::from(!ok)
}

fn show(ws: &Path, product: &str, id: &str, json_out: bool) -> i32 {
    let (run, st) = match Run::open(ws, product, id).and_then(|r| r.state().map(|s| (r, s))) {
        Ok(x) => x,
        Err(e) => {
            eprintln!("cel pipeline run show: {e}");
            return 1;
        }
    };
    if json_out {
        let mut j = st.to_json();
        j["said"] = where_is(&st).into();
        j["record"] = run.events_path().display().to_string().into();
        println!("{j}");
    } else {
        print!("{}", text(&st));
    }
    0
}

/// `cel pipeline tick [<product>]`: one pass of the run engine over every
/// run of this workspace (of one product), filing and reading the owner's
/// cards through `cel decide`.
fn tick(args: &[String]) -> i32 {
    let mut json_out = false;
    let mut words: Vec<&str> = Vec::new();
    for a in args {
        match a.as_str() {
            "--json" => json_out = true,
            "-h" | "--help" => {
                print!("{USAGE}");
                return 0;
            }
            s if s.starts_with('-') => {
                eprint!("cel pipeline tick: unknown argument '{s}'\n\n{USAGE}");
                return 2;
            }
            s => words.push(s),
        }
    }
    if words.len() > 1 {
        eprint!("cel pipeline tick: it takes at most a product\n\n{USAGE}");
        return 2;
    }
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let Some(ws) = load::ws_current(&cwd) else {
        eprintln!(
            "cel pipeline tick: not in a workspace - runs are kept in a workspace's .cel/runs/"
        );
        return 2;
    };
    // one Decide and one Host for the whole tick: the mailbox is read once
    // for the cards, and once for the handovers
    let mut cards = Decide::new(&ws);
    let mut hands = Host::new(&ws).until(
        std::time::Instant::now()
            + std::time::Duration::from_secs(engine::TICK_BUDGET_SECS.unsigned_abs()),
    );
    let t = match engine::tick(
        &ws,
        words.first().copied(),
        &mut cards,
        &mut hands,
        &mut time::epoch_secs,
        engine::TICK_BUDGET_SECS,
    ) {
        Ok(t) => t,
        Err(e) => {
            eprintln!("cel pipeline tick: {e}");
            return 1;
        }
    };
    let mut ok = true;
    let mut report = Vec::new();
    for (product, id, did) in &t.runs {
        match did {
            Ok(did) => {
                if !json_out {
                    for d in did {
                        println!("{product} run {id}: {d}");
                    }
                }
                report.push(json!({"product": product, "id": id, "did": did}));
            }
            Err(e) => {
                ok = false;
                if !json_out {
                    eprintln!("{product} run {id}: {e}");
                }
                report.push(json!({"product": product, "id": id, "error": e}));
            }
        }
    }
    if t.left > 0 && !json_out {
        println!(
            "stopped at the tick's {}s budget: {} run{} left, carried on from there next tick",
            engine::TICK_BUDGET_SECS,
            t.left,
            if t.left == 1 { "" } else { "s" }
        );
    }
    if json_out {
        println!(
            "{}",
            json!({"runs": report, "done_skipped": t.done, "left": t.left})
        );
    }
    i32::from(!ok)
}

/// `cel pipeline key <product> <run-id> <step>`: the step key of an agent
/// step that is running, for its agent - an agent is refused another's, by
/// the rule an agent reads only its own mail by - or a person.
fn key(args: &[String]) -> i32 {
    let usage = |why: &str| {
        eprint!("cel pipeline key: {why}\n\n{USAGE}");
        2
    };
    let [product, id, step] = args else {
        return usage("it takes a product, a run id and a step");
    };
    if [product, id, step].iter().any(|a| a.starts_with('-')) {
        return usage("it takes no option");
    }
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let Some(ws) = load::ws_current(&cwd) else {
        eprintln!(
            "cel pipeline key: not in a workspace - runs are kept in a workspace's .cel/runs/"
        );
        return 2;
    };
    let st = match Run::open(&ws, product, id).and_then(|r| r.state()) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("cel pipeline key: {e}");
            return 1;
        }
    };
    let Some(i) = st.pipeline.steps.iter().position(|p| &p.id == step) else {
        eprintln!("cel pipeline key: {product}'s pipeline has no step {step}");
        return 1;
    };
    let s = &st.steps[i];
    let k = match steps::step_key(&st, i, s.rounds) {
        Some(k) if s.status == StepStatus::Running => k,
        Some(_) => {
            eprintln!(
                "cel pipeline key: {step} of {product} run {id} is not running ({}): it has no key now",
                s.status.word()
            );
            return 1;
        }
        None => {
            eprintln!(
                "cel pipeline key: {step} is not an agent's step: only an agent's step has a key"
            );
            return 1;
        }
    };
    if let Some(own) = cel_inbox::agent_mailbox() {
        if own != k.agent {
            eprintln!(
                "cel pipeline key: {step} of {product} run {id} is {}'s step, not this agent's ({own}) - a step's key is its own agent's alone",
                k.agent
            );
            return 1;
        }
    }
    match Host::new(&ws).kept_key(&k) {
        Ok(Some(key)) => {
            println!("{key}");
            0
        }
        Ok(None) => {
            eprintln!(
                "cel pipeline key: no key is kept for {step} (round {}) of {product} run {id}",
                k.round
            );
            1
        }
        Err(e) => {
            eprintln!("cel pipeline key: {e}");
            1
        }
    }
}

fn at_step(s: &RunState) -> Value {
    match s.at {
        Position::Step(i) => s.pipeline.steps[i].id.clone().into(),
        _ => Value::Null,
    }
}

/// The run's status and where it is: `running, review is running (round
/// 2)`, `waiting on the owner's decision card: ...`.
fn where_is(s: &RunState) -> String {
    if let Some(why) = s.halted_why() {
        return format!("halted: {why}");
    }
    let reason = s
        .moves
        .last()
        .and_then(|m| m.reason.as_deref())
        .map(|r| format!(": {r}"))
        .unwrap_or_default();
    match s.at {
        Position::Step(i) => {
            let st = &s.steps[i];
            if st.status == StepStatus::Running {
                format!("{}, {} is running (round {})", s.status(), st.id, st.rounds)
            } else {
                format!("{}, at {}", s.status(), st.id)
            }
        }
        Position::Ask => {
            let card = s
                .card
                .as_deref()
                .map(|c| format!(" {c}"))
                .unwrap_or_default();
            match s.parked {
                Some(p) => format!(
                    "waiting on the owner's decision card{card}: parked at {}{reason}",
                    s.limit_key(p.limit)
                ),
                None => format!("waiting on the owner's decision card{card}{reason}"),
            }
        }
        Position::Park => format!("parked with the product agent{reason}"),
        Position::Done => format!("done{reason}"),
    }
}

/// Rows as columns, each as wide as its widest cell, two spaces apart.
fn table<const N: usize>(rows: &[[String; N]]) -> String {
    let mut w = [0usize; N];
    for r in rows {
        for (i, c) in r.iter().enumerate() {
            w[i] = w[i].max(c.chars().count());
        }
    }
    let mut out = String::new();
    for r in rows {
        let mut l = String::new();
        for (i, c) in r.iter().enumerate() {
            l.push_str(c);
            if i + 1 < N {
                l.push_str(&" ".repeat(w[i] - c.chars().count() + 2));
            }
        }
        out.push_str(l.trim_end());
        out.push('\n');
    }
    out
}

/// A handed-over value, short: text to one line, a list by its length.
fn short(v: &Value) -> String {
    match v {
        Value::String(s) => {
            let one = s.lines().next().unwrap_or_default();
            if one.chars().count() > 72 || one.len() < s.len() {
                format!("{}...", one.chars().take(72).collect::<String>())
            } else {
                one.to_string()
            }
        }
        Value::Array(a) => format!("{} item{}", a.len(), if a.len() == 1 { "" } else { "s" }),
        Value::Object(o) => o
            .get("text")
            .or_else(|| o.get("id"))
            .map_or_else(|| "(a mapping)".into(), short),
        v => v.to_string(),
    }
}

/// `cel pipeline run show`'s text.
fn text(s: &RunState) -> String {
    let mut out = format!("{} run {}: {}\n", s.product, s.id, where_is(s));
    out += &format!(
        "started by {} at {}; last event at {}, {} event{}\n",
        s.start,
        s.created_at,
        s.updated_at,
        s.events,
        if s.events == 1 { "" } else { "s" }
    );
    if let Some(a) = &s.adopted {
        out += &format!(
            "adopted from {} at its head {} (review: {}; checks: {}): its first {} events were written by cel pipeline adopt, and no step ran for them\n",
            a.pr,
            a.head.chars().take(7).collect::<String>(),
            a.review,
            a.checks.as_deref().unwrap_or("not read"),
            a.events
        );
    }
    let lim = &s.pipeline.limits;
    out += &format!(
        "cost USD {:.2} of its USD {:.2} budget; active {} of its {}\n",
        s.cost_usd(),
        lim.budget_usd,
        dur(s.active_secs()),
        dur(i64::from(lim.active_minutes) * 60)
    );

    let mut rows = vec![[
        "step".to_string(),
        "state".into(),
        "rounds".into(),
        "cost USD".into(),
        "active".into(),
        "verdict".into(),
    ]];
    for st in &s.steps {
        let verdict = st.verdicts.last().map_or_else(
            || "-".to_string(),
            |v| {
                let mut t = v.verdict.clone();
                if let Some(h) = &v.head {
                    t += &format!(" at {}", h.chars().take(7).collect::<String>());
                }
                t + &format!(" by {}", v.by)
            },
        );
        rows.push([
            st.id.clone(),
            st.status.word().into(),
            st.rounds.to_string(),
            format!("{:.2}", st.cost_usd),
            if st.rounds == 0 {
                "-".into()
            } else {
                dur(st.active_secs)
            },
            verdict,
        ]);
    }
    out.push('\n');
    out += &table(&rows);
    let run_wide: f64 = s
        .costs
        .iter()
        .filter(|c| c.step.is_none())
        .map(|c| c.usd)
        .sum();
    if run_wide > 0.0 {
        out += &format!("(and USD {run_wide:.2} spent by the run, not by one step)\n");
    }

    let mut said = Vec::new();
    for (p, st) in s.pipeline.steps.iter().zip(&s.steps) {
        match st.status {
            StepStatus::Returned => {
                said.push(format!("  {} (round {}):", st.id, st.rounds));
                let handover = st.handover.as_ref();
                for f in &p.returns {
                    if let Some(v) = handover.and_then(|h| h.get(&f.name)) {
                        said.push(format!("    {}: {}", f.name, short(v)));
                    }
                }
            }
            StepStatus::Failed | StepStatus::Skipped => said.push(format!(
                "  {} ({}): {}",
                st.id,
                st.status.word(),
                st.reason.as_deref().unwrap_or("")
            )),
            _ => {}
        }
    }
    if !said.is_empty() {
        out += "\nhanded over\n";
        out += &said.join("\n");
        out.push('\n');
    }

    if !s.moves.is_empty() {
        out += "\nmoves\n";
        for m in &s.moves {
            let mut l = format!("  {} > {}", s.name_of(m.from), s.name_of(m.to));
            if let (Some(r), Position::Step(j)) = (m.rule, m.from) {
                let rule = &s.pipeline.steps[j].next[r];
                l += &format!(
                    "  by next[{r}]: {}{}{}",
                    rule.field,
                    if rule.negate { "!=" } else { "=" },
                    rule.value
                );
            }
            if matches!(m.from, Position::Ask | Position::Park) {
                l += "  by the owner's decision";
            }
            if let Some(why) = &m.reason {
                l += &format!("  ({why})");
            }
            if let Some(limit) = &m.limit {
                l += &format!("  at {limit}");
            }
            out += &l;
            out.push('\n');
        }
    }
    if !s.decisions.is_empty() {
        out += "\nthe owner's decisions\n";
        for d in &s.decisions {
            out += &format!(
                "  at {}: {}{}\n",
                s.name_of(d.taken_at),
                s.name_of(d.to),
                d.note
                    .as_deref()
                    .map(|n| format!(" - {n}"))
                    .unwrap_or_default()
            );
        }
    }
    if !s.problems.is_empty() {
        out += "\nproblems: lines of the log left out\n";
        for p in &s.problems {
            out += &format!("  {p}\n");
        }
    }
    out
}
