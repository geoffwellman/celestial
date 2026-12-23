//! `cel pipeline <verb>` (docs/pipelines.md): `validate` checks pipeline
//! files; `save` writes one, checked first, for the owner; `run list` and
//! `run show` read run records, and `run start` is the owner's own ask made
//! a run ([`crate::start`]); `tick` is one pass of the run engine over
//! this workspace's runs, moving them and running their steps (the steward
//! runs it); `adopt` makes a run of an open PR ([`crate::adopt`]); `key`
//! gives an agent step's agent its step key; `verdict` writes a plain
//! reviewer's verdict into the PR's run, and `verdicts` reads what a PR's
//! runs hold at a head ([`crate::verdicts`]); `review` asks the product's
//! repo reviewer for a PR at a head, and `resume` is the owner's: a
//! recurring job whose agent he stopped runs again ([`crate::recurring`]).

use std::path::{Path, PathBuf};

use cel_format::time;
use serde_json::{json, Value};

use crate::cards::Decide;
use crate::check::{check, check_declared, Problem};
use crate::engine;
use crate::hands::{BoxHost, Host};
use crate::jobs;
use crate::load;
use crate::model::Pipeline;
use crate::recurring;
use crate::run::{dur, Position, Run, RunState, StepStatus, OWNER};
use crate::shared::{self, Declared};
use crate::start::{self, NotStarted};
use crate::steps::{self, Hands};

const USAGE: &str = "\
usage: cel pipeline validate [<product> | <file.yaml>]... [--json]
       cel pipeline save <product> [--file <path>] [--check] [--json]
       cel pipeline run list [<product>] [--latest <n>] [--json]
       cel pipeline run show <product> <run-id> [--json]
       cel pipeline run start <product> --request <text> [--json]
       cel pipeline run acknowledge <product> <run-id> --from <seq> [--note <text>] [--json]
       cel pipeline run stop <product> <run-id> [--json]
       cel pipeline run output <product> <run-id> <step> [--json]
       cel pipeline tick [<product>] [--json]
       cel pipeline adopt <repo>#<n> | <product> [--dry-run] [--json]
       cel pipeline key <product> <run-id> <step>
       cel pipeline verdict <product> <repo>#<n> <approved|changes> --head <sha> --by <alias>
                            [--note <text>] [--scope-drift <word>] [--json]
       cel pipeline verdicts <product> <repo>#<n> --head <sha> [--json]
       cel pipeline review <product> <repo>#<n> --head <sha> [--base <ref>] [--title <text>] [--author <alias>]
       cel pipeline review <product> <repo>#<n> --dry-run
       cel pipeline resume <product> <job>

  validate checks pipeline files (docs/pipelines.md). With no argument:
  every file in this workspace's .cel/pipelines/. A product's name reads
  .cel/pipelines/<product>.yaml; a path reads that file. Each problem names
  its field and says why. A step a shared agent owns (owner:
  shared:<name>) is checked against the box's shared agents (cel shared
  validate). With --json, each file's object also holds the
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
  run acknowledge is the owner's: it accepts a halted run's record as it is,
  from <seq> on, with one acknowledged event appended - no line of the log is
  changed or removed - and the run goes on once no problem is left before
  <seq>. A problem line written later halts the run again. Refused to an agent.
  run start starts a run of <product>'s pipeline from the owner's own ask,
  --request <text>, its input: at the pipeline's first step, started by
  the owner; the steward's next pass of the run engine starts that step.
  Refused, nothing written, when the workspace has no such product, it has
  no pipeline file or one that is not valid, the pipeline's input is not
  one text, or its start does not name owner. The owner's alone: an agent
  is refused.
  run stop ends a run the owner stops from the dashboard, with no card: no
  step of it starts after that, and a running step is stopped on the
  steward's next pass, as one past its timeout is. The record says so, by
  the owner, via the dashboard. The owner's alone: an agent is refused,
  nothing written.
  run output shows a step's output in its last round: the last lines it
  wrote, on stdout and on stderr, as the dashboard shows a failed step's.
  The owner's alone: an agent is refused, and reads nothing.
  tick is one pass of the run engine over this workspace's runs (of
  <product> only, when named): the step each run is at is started by its
  kind - an agent's (cel agent start, mailed its task), a command's, the
  owner's card or the checkpoint's call - and, once it ends, what it handed
  over is checked against the fields it declares; each run whose step has
  ended moves by its pipeline's rules, or parks at a limit with one
  decision card; a run a rule or a failed step sends to ask or park gets
  one card too; a waiting run whose card a person answers moves where the
  answer says; a run whose record has problems is halted, with one card.
  Then its recurring jobs: each new trigger (a PR's new head, a new issue,
  a minute of a schedule) queues one job, and the next waiting job starts
  a fresh session of its long-lived agent once that agent is free - never
  one the owner stopped, whose triggers are skipped and said once.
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
  verdict writes the plain reviewer's verdict on a PR into each run of the
  PR that is at a review step (`cel pr review` runs it, before it records
  the verdict itself): a verdict on that step at <sha>, with its note and
  its scope drift (none, scope, size or non_convergence, where the step
  returns one). The run takes it only at its current head - the latest
  commit handed over before the step - so a verdict for any other head is
  refused, and written nowhere. By the agent that gives it (--by) or a
  person; never by a solo agent or a lead. A PR with no run at a review
  step has nothing to write: it says so, and exits 0.
  verdicts says what a PR's runs hold at <sha>: its runs, the latest
  review verdict there (with its scope drift) and the latest QA outcome
  there (the risk checkpoint reads it).
  review asks the product's repo reviewer (its pipeline's recurring job
  with role: reviewer, docs/pipelines.md \"The repo reviewer\") for
  <repo>#<n> at <sha>: queued as one of its jobs, a fresh session of its
  own, as its pr_head trigger queues a new head - a head reviewed already
  is reviewed again. `cel agent start reviewer` runs it; --base and
  --title go into the job's handover, and --author (the agent whose PR
  it is) is who its findings go to. --dry-run says whether the product
  has a repo reviewer, and queues nothing.
  resume starts the jobs of a recurring job whose agent the owner stopped
  again: its next job starts it, in a fresh session. The owner's alone: an
  agent is refused.
  --json prints JSON instead.
  Exit 0: every file is valid (saved, for save), the runs were read, a run
  was started, every run was passed over, every PR was adopted or had a
  run, a verdict was written (or had no run to go to), or a review was
  queued (or was waiting already); 1: a file is not valid, an agent asked
  to save, resume or start a run, a run was not started, a run
  or file cannot be read or written, a PR was not adopted, or a run refused
  a verdict; 2: a usage error; 3 (review): the product has no repo
  reviewer, said why.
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
        "verdict" => verdict(rest),
        "verdicts" => verdicts(rest),
        "review" => review(rest),
        "resume" => resume(rest),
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

    let declared = shared::declared();
    let mut valid = true;
    let mut report = Vec::new();
    for (shown, path) in &files {
        let j = one(path, &declared);
        valid &= j.result.is_ok();
        if json_out {
            let text = std::fs::read_to_string(path).ok();
            report.push(as_json(shown, &j, text.as_deref()));
            continue;
        }
        say(shown, &j.result);
    }
    if json_out {
        println!("{}", Value::Array(report));
    }
    i32::from(!valid)
}

/// One file's object in validate's --json: file, valid, problems, the file
/// as written (`text`, null when it could not be read) and the pipeline as
/// read: a valid file's, or for an invalid one the pipeline its own rules
/// read (null when they refuse it too). A run follows the file by its own
/// rules, so the dashboard can list the steps and jobs of a file the box
/// refuses; its problems say why it is not valid.
fn as_json(shown: &str, j: &Judged, text: Option<&str>) -> Value {
    let problems: Vec<Value> = j
        .result
        .as_ref()
        .err()
        .into_iter()
        .flatten()
        .map(|p| json!({"field": p.field, "reason": p.reason}))
        .collect();
    let pipeline = match &j.result {
        Ok(p) => Some(p.to_json()),
        Err(_) => j.own.as_ref().map(Pipeline::to_json),
    };
    json!({"file": shown, "valid": j.result.is_ok(), "problems": problems, "text": text,
        "pipeline": pipeline})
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
/// those against the box's shared agents, and, for a file in a workspace's
/// .cel/pipelines/, a product that workspace does not have.
fn one(path: &Path, declared: &Declared) -> Judged {
    if !path.is_file() {
        return Judged::refused(whole(
            "does not exist: a product without a pipeline file has no pipeline",
        ));
    }
    if path.extension().and_then(|x| x.to_str()) != Some("yaml") {
        return Judged::refused(whole("is not named <product>.yaml, as a pipeline file is"));
    }
    let stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or_default();
    judge(
        load::yaml_json(path),
        stem,
        load::ws_of(path).as_deref(),
        declared,
    )
}

/// A file's YAML (as JSON, or what kept it from being read) judged as the
/// file `<stem>.yaml` is: the schema, against the box's shared agents
/// `declared`, and, in the workspace at `ws`, that the product it names is
/// one of the workspace's.
fn judge(doc: Result<Value, String>, stem: &str, ws: Option<&Path>, declared: &Declared) -> Judged {
    let doc = match doc {
        Ok(d) => d,
        Err(e) => return Judged::refused(whole(format!("is not YAML that can be read: {e}"))),
    };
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
    let result = match check_declared(&doc, Some(stem), declared) {
        Ok(p) if extra.is_empty() => Ok(p),
        Ok(_) => Err(extra),
        Err(mut ps) => {
            ps.extend(extra);
            Err(ps)
        }
    };
    let own = match &result {
        Err(_) => check(&doc, Some(stem)).ok(),
        Ok(_) => None,
    };
    Judged { result, own }
}

/// The most a pipeline file save takes: more is not a pipeline.
const SAVE_MAX_BYTES: u64 = 1 << 20;

/// What [`save_draft`] found: the file it is for, the draft judged as that
/// file, and whether it was written.
pub struct Saved {
    pub file: PathBuf,
    pub judged: Judged,
    pub saved: bool,
}

/// A file judged: its result against the box (what validate says, and what
/// a run follows), and `own`, the pipeline its own rules read when the box
/// refuses it - so a dashboard can still show its steps and jobs. None when
/// its own rules refuse it too, or when the box accepts it (then `result`
/// holds the pipeline).
pub struct Judged {
    pub result: Result<Pipeline, Vec<Problem>>,
    pub own: Option<Pipeline>,
}

impl Judged {
    fn refused(problems: Vec<Problem>) -> Judged {
        Judged {
            result: Err(problems),
            own: None,
        }
    }
}

/// `<ws>/.cel/pipelines/<product>.yaml` from `text`: judged as that file is
/// by `cel pipeline validate`, against the box's shared agents `declared`,
/// and, when it is valid and `write`, written beside it and renamed over
/// it, so a reader sees the old file or the new one whole. An invalid one
/// writes nothing. Err: it could not be read or written at all.
pub fn save_draft(
    ws: &Path,
    product: &str,
    text: &str,
    write: bool,
    declared: &Declared,
) -> Result<Saved, String> {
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
    let judged = judge(doc, product, Some(ws), declared);
    if !write || judged.result.is_err() {
        let _ = std::fs::remove_file(&tmp);
        return Ok(Saved {
            file,
            judged,
            saved: false,
        });
    }
    if let Err(e) = std::fs::rename(&tmp, &file) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("cannot write {file_s}: {e}"));
    }
    Ok(Saved {
        file,
        judged,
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
    let s = match save_draft(&ws, product, &text, !check_only, &shared::declared()) {
        Ok(s) => s,
        Err(why) => return fail("error", format!("cel pipeline save: {why}")),
    };
    let shown = s.file.display().to_string();
    if json_out {
        let mut o = as_json(&shown, &s.judged, Some(&text));
        o["saved"] = Value::Bool(s.saved);
        println!("{o}");
    } else {
        say(&shown, &s.judged.result);
        if s.saved {
            println!("saved {shown}");
        } else if s.judged.result.is_err() && !check_only {
            eprintln!("cel pipeline save: nothing written - {shown} is as it was");
        }
    }
    i32::from(s.judged.result.is_err())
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

/// `cel pipeline run <list|show|start>`.
fn run(args: &[String]) -> i32 {
    let mut json_out = false;
    let mut latest: Option<usize> = None;
    let mut request: Option<&str> = None;
    let mut from_seq: Option<u64> = None;
    let mut note: Option<String> = None;
    let mut words: Vec<&str> = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--json" => json_out = true,
            "--from" => match it
                .next()
                .and_then(|n| n.parse::<u64>().ok())
                .filter(|n| *n >= 1)
            {
                Some(n) => from_seq = Some(n),
                None => {
                    eprint!("cel pipeline run: --from takes a seq, 1 or more\n\n{USAGE}");
                    return 2;
                }
            },
            "--note" => match it.next() {
                Some(t) => note = Some(t.clone()),
                None => {
                    eprint!("cel pipeline run: --note takes words\n\n{USAGE}");
                    return 2;
                }
            },
            "--latest" => match it.next().and_then(|n| n.parse::<usize>().ok()) {
                Some(n) => latest = Some(n),
                None => {
                    eprint!("cel pipeline run: --latest takes a number of runs\n\n{USAGE}");
                    return 2;
                }
            },
            "--request" => match it.next() {
                Some(r) => request = Some(r),
                None => {
                    eprint!("cel pipeline run: --request takes the ask, in words\n\n{USAGE}");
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
        ["start", ..] if latest.is_some() => usage("--latest is for list"),
        ["start", product] => match request {
            Some(r) => start_run(&ws, product, r, json_out),
            None => usage("start takes the owner's ask: --request <text>"),
        },
        ["start", ..] => usage("start takes a product and --request <text>"),
        ["acknowledge", ..] if request.is_some() => usage("--request is for start"),
        ["acknowledge", ..] if latest.is_some() => usage("--latest is for list"),
        ["acknowledge", product, id] => match from_seq {
            Some(n) => acknowledge_run(&ws, product, id, n, note.as_deref(), json_out),
            None => usage("acknowledge takes the seq to accept the record from: --from <seq>"),
        },
        ["acknowledge", ..] => usage("acknowledge takes a product and a run id"),
        _ if request.is_some() => usage("--request is for start"),
        _ if from_seq.is_some() || note.is_some() => usage("--from and --note are for acknowledge"),
        ["list"] => list(&ws, None, latest, json_out),
        ["list", product] => list(&ws, Some(product), latest, json_out),
        ["show", _, _] if latest.is_some() => usage("--latest is for list"),
        ["show", product, id] => show(&ws, product, id, json_out),
        ["show", ..] => usage("show takes a product and a run id"),
        ["stop", product, id] => stop(&ws, product, id, json_out),
        ["stop", ..] => usage("stop takes a product and a run id"),
        ["output", product, id, step] => step_output(&ws, product, id, step, json_out),
        ["output", ..] => usage("output takes a product, a run id and a step"),
        ["list", ..] => usage("list takes at most a product"),
        [] => usage("say list, show or start"),
        [w, ..] => usage(&format!("unknown verb '{w}'")),
    }
}

/// `cel pipeline run start <product> --request <text> [--json]`: the
/// owner's own ask made a run of his product's pipeline
/// ([`start::owners_ask`]), refused to an agent by the rule `save` refuses
/// one by. It runs no step: the steward's next pass of the run engine
/// starts the run's first step, as it does a run another app asked for.
/// With --json, what stopped it: `refused` (asking again changes nothing),
/// else `error` (what it reads or writes could not be, now).
fn start_run(ws: &Path, product: &str, request: &str, json_out: bool) -> i32 {
    let agent = cel_inbox::agent_mailbox();
    match start::owners_ask(ws, product, request, agent.as_deref()) {
        Ok(run) => {
            let at = run.state().map(|s| at_step(&s)).unwrap_or(Value::Null);
            if json_out {
                println!(
                    "{}",
                    json!({"product": product, "id": run.id(), "at": at, "started": true,
                           "record": run.events_path().display().to_string()})
                );
            } else {
                let step = at.as_str().unwrap_or("its first step");
                println!(
                    "started {product} run {id} at {step}, asked by the owner: the steward's next pass starts {step} (cel pipeline run show {product} {id})",
                    id = run.id()
                );
            }
            0
        }
        Err(e) => {
            let (key, why) = match e {
                NotStarted::Refused(w) => ("refused", w),
                NotStarted::NotNow(w) => ("error", w),
            };
            let why = format!("cel pipeline run start: {why}");
            if json_out {
                let mut o = json!({"product": product, "started": false});
                o[key] = Value::String(why);
                println!("{o}");
            } else {
                eprintln!("{why}");
            }
            1
        }
    }
}

/// `cel pipeline run acknowledge <product> <run-id> --from <seq> [--note <text>]
/// [--json]`: the owner accepts a halted run's record as it is, from `seq` on
/// ([`engine::owners_acknowledge`]); refused to an agent. The log is only
/// added to. With --json, `acknowledged` and what was said.
fn acknowledge_run(
    ws: &Path,
    product: &str,
    id: &str,
    from: u64,
    note: Option<&str>,
    json_out: bool,
) -> i32 {
    let agent = cel_inbox::agent_mailbox();
    let now = time::epoch_secs();
    let mut cards = Decide::new(ws);
    let r = Run::open(ws, product, id).and_then(|run| {
        engine::owners_acknowledge(&run, now, from, note, agent.as_deref(), &mut cards)
    });
    match r {
        Ok(said) => {
            if json_out {
                println!(
                    "{}",
                    json!({"product": product, "id": id, "from": from, "acknowledged": true, "said": said})
                );
            } else {
                println!("{said}");
            }
            0
        }
        Err(e) => {
            let why = format!("cel pipeline run acknowledge: {e}");
            if json_out {
                println!(
                    "{}",
                    json!({"product": product, "id": id, "acknowledged": false, "refused": why})
                );
            } else {
                eprintln!("{why}");
            }
            1
        }
    }
}

/// `cel pipeline run stop <product> <run-id> [--json]`: the owner stops a run
/// from the dashboard ([`engine::owners_stop`]). An agent is refused, and
/// nothing is written. With --json, what stopped it: `refused` (an agent),
/// else `error`.
fn stop(ws: &Path, product: &str, id: &str, json_out: bool) -> i32 {
    let agent = cel_inbox::agent_mailbox();
    let now = time::epoch_secs();
    let mut cards = Decide::new(ws);
    let done = Run::open(ws, product, id)
        .map_err(|e| ("error", format!("cel pipeline run stop: {e}")))
        .and_then(|run| {
            engine::owners_stop(&run, now, agent.as_deref(), &mut cards).map_err(|e| {
                let key = if agent.is_some() { "refused" } else { "error" };
                (key, format!("cel pipeline run stop: {e}"))
            })
        });
    match done {
        Ok(said) => {
            if json_out {
                println!(
                    "{}",
                    json!({"product": product, "id": id, "stopped": true, "said": said})
                );
            } else {
                println!("{said}");
            }
            0
        }
        Err((key, why)) => {
            if json_out {
                let mut o = json!({"product": product, "id": id, "stopped": false});
                o[key] = Value::String(why);
                println!("{o}");
            } else {
                eprintln!("{why}");
            }
            1
        }
    }
}

/// `cel pipeline run output <product> <run-id> <step> [--json]`: a step's
/// output in its last round ([`engine::owners_output`]). The owner's alone:
/// an agent is refused, and nothing is read. With --json, what stopped it:
/// `refused` (an agent), else `error`.
fn step_output(ws: &Path, product: &str, id: &str, step: &str, json_out: bool) -> i32 {
    let agent = cel_inbox::agent_mailbox();
    let done = Run::open(ws, product, id)
        .map_err(|e| ("error", format!("cel pipeline run output: {e}")))
        .and_then(|run| {
            engine::owners_output(&run, step, agent.as_deref()).map_err(|e| {
                let key = if agent.is_some() { "refused" } else { "error" };
                (key, format!("cel pipeline run output: {e}"))
            })
        });
    match done {
        Ok(v) => {
            if json_out {
                println!("{v}");
            } else {
                for f in ["stdout", "stderr"] {
                    if let Some(t) = v[f].as_str() {
                        println!("{t}");
                    }
                }
            }
            0
        }
        Err((key, why)) => {
            if json_out {
                let mut o = json!({"product": product, "id": id, "step": step});
                o[key] = Value::String(why);
                println!("{o}");
            } else {
                eprintln!("{why}");
            }
            1
        }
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
                let steps: Vec<&str> = s.steps.iter().map(|x| x.state_word()).collect();
                report.push(json!({
                    "product": s.product, "id": s.id, "status": s.status(),
                    "at": at_step(&s), "cost_usd": s.cost_usd(),
                    "created_at": s.created_at, "updated_at": s.updated_at,
                    "input": s.input, "said": where_is(&s), "card": s.card,
                    "start": s.start, "steps": steps, "active_secs": s.active_secs(),
                    "budget_usd": s.budget_now(),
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
    let queued = queued_said(ws, &st);
    if json_out {
        let mut j = st.to_json();
        j["said"] = where_is(&st).into();
        j["queued_said"] = queued.as_deref().map(str::trim_end).into();
        j["record"] = run.events_path().display().to_string().into();
        println!("{j}");
    } else {
        print!("{}", text(&st, queued.as_deref()));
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
    let mut jobs = Vec::new();
    for (product, job, did) in
        recurring::tick(&ws, words.first().copied(), &mut hands, time::epoch_secs())
    {
        match did {
            Ok(did) => {
                if !json_out {
                    for d in &did {
                        println!("{product} job {job}: {d}");
                    }
                }
                jobs.push(json!({"product": product, "job": job, "did": did}));
            }
            Err(e) => {
                ok = false;
                if !json_out {
                    eprintln!("{product} job {job}: {e}");
                }
                jobs.push(json!({"product": product, "job": job, "error": e}));
            }
        }
    }
    if json_out {
        println!(
            "{}",
            json!({"runs": report, "done_skipped": t.done, "left": t.left, "jobs": jobs})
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

/// The options `verdict` and `verdicts` take, and their words.
#[derive(Default)]
struct VerdictArgs<'a> {
    words: Vec<&'a str>,
    head: Option<&'a str>,
    by: Option<&'a str>,
    note: Option<&'a str>,
    drift: Option<&'a str>,
    json: bool,
}

fn verdict_args<'a>(verb: &str, args: &'a [String]) -> Result<VerdictArgs<'a>, i32> {
    let usage = |why: &str| {
        eprint!("cel pipeline {verb}: {why}\n\n{USAGE}");
        Err(2)
    };
    let mut a = VerdictArgs::default();
    let mut it = args.iter();
    while let Some(w) = it.next() {
        let slot = match w.as_str() {
            "--json" => {
                a.json = true;
                continue;
            }
            "-h" | "--help" => {
                print!("{USAGE}");
                return Err(0);
            }
            "--head" => &mut a.head,
            "--by" if verb == "verdict" => &mut a.by,
            "--note" if verb == "verdict" => &mut a.note,
            "--scope-drift" if verb == "verdict" => &mut a.drift,
            s if s.starts_with('-') => return usage(&format!("unknown argument '{s}'")),
            s => {
                a.words.push(s);
                continue;
            }
        };
        match it.next() {
            Some(v) => *slot = Some(v.as_str()),
            None => return usage(&format!("{w} takes a value")),
        }
    }
    let Some(h) = a.head else {
        return usage("--head <sha> is required: a verdict is at the head it was given at");
    };
    if !(7..=64).contains(&h.len()) || !h.bytes().all(|c| c.is_ascii_hexdigit()) {
        return usage(&format!(
            "--head is a commit id, 7 to 64 hex digits, not '{h}'"
        ));
    }
    if let Some(pr) = a.words.get(1) {
        let n = pr.rsplit_once('#').and_then(|(r, n)| {
            (!r.is_empty())
                .then_some(n)
                .and_then(|n| n.parse::<u64>().ok())
        });
        if n.is_none_or(|n| n == 0) {
            return usage(&format!("'{pr}' is not <repo>#<pr-number>"));
        }
    }
    Ok(a)
}

/// `cel pipeline verdict <product> <repo>#<n> <approved|changes> --head
/// <sha> --by <alias> [--note <text>] [--scope-drift <word>] [--json]`:
/// the plain reviewer's verdict, into each run of the PR at a review step
/// ([`crate::verdicts::record`]).
fn verdict(args: &[String]) -> i32 {
    let a = match verdict_args("verdict", args) {
        Ok(a) => a,
        Err(rc) => return rc,
    };
    let [product, pr, word] = a.words.as_slice() else {
        eprint!("cel pipeline verdict: it takes a product, a PR (<repo>#<n>) and the verdict\n\n{USAGE}");
        return 2;
    };
    if !matches!(*word, "approved" | "changes") {
        eprint!("cel pipeline verdict: a reviewer's verdict is approved or changes, not '{word}'\n\n{USAGE}");
        return 2;
    }
    let Some(by) = a.by else {
        eprint!("cel pipeline verdict: --by <alias> is required: an unattributed verdict is not a review\n\n{USAGE}");
        return 2;
    };
    // A verdict is its giver's: an agent records only its own, and the
    // author's agent (solo) and the product's lead record none - the rule
    // `cel pr review` applies.
    if let Ok(role) = std::env::var("CEL_ROLE") {
        if matches!(role.as_str(), "solo" | "lead") {
            eprintln!("cel pipeline verdict: a {role} agent does not review - the PR's reviewer records its verdict; nothing written");
            return 1;
        }
    }
    if let Some(own) = cel_inbox::agent_mailbox() {
        if own != by {
            eprintln!("cel pipeline verdict: this agent is {own}, not {by} - an agent records only its own verdict; nothing written");
            return 1;
        }
    }
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let Some(ws) = load::ws_current(&cwd) else {
        eprintln!(
            "cel pipeline verdict: not in a workspace - runs are kept in a workspace's .cel/runs/"
        );
        return 2;
    };
    let v = crate::run::Verdict {
        verdict: (*word).to_string(),
        head: a.head.map(String::from),
        note: a.note.filter(|n| !n.trim().is_empty()).map(String::from),
        scope_drift: a.drift.map(String::from),
        by: by.to_string(),
        at: String::new(),
    };
    match crate::verdicts::record(&ws, product, pr, &v, time::epoch_secs()) {
        Ok(runs) => {
            if a.json {
                println!("{}", json!({"pr": pr, "runs": runs}));
            } else if runs.is_empty() {
                println!("{pr}: no run of it is at a review step - no run's record to write");
            } else {
                println!(
                    "{pr}: {word} at {}, in the record of run {} at its review step",
                    a.head
                        .unwrap_or_default()
                        .chars()
                        .take(12)
                        .collect::<String>(),
                    runs.join(", ")
                );
            }
            0
        }
        Err(e) => {
            eprintln!("cel pipeline verdict: {e} - nothing written");
            1
        }
    }
}

/// `cel pipeline verdicts <product> <repo>#<n> --head <sha> [--json]`:
/// what the PR's runs hold at that head ([`crate::verdicts::at_head`]).
fn verdicts(args: &[String]) -> i32 {
    let a = match verdict_args("verdicts", args) {
        Ok(a) => a,
        Err(rc) => return rc,
    };
    let [product, pr] = a.words.as_slice() else {
        eprint!("cel pipeline verdicts: it takes a product and a PR (<repo>#<n>)\n\n{USAGE}");
        return 2;
    };
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let Some(ws) = load::ws_current(&cwd) else {
        eprintln!(
            "cel pipeline verdicts: not in a workspace - runs are kept in a workspace's .cel/runs/"
        );
        return 2;
    };
    let head = a.head.unwrap_or_default();
    match crate::verdicts::at_head(&ws, product, pr, head) {
        Ok(v) if a.json => {
            println!("{v}");
            0
        }
        Ok(v) => {
            let h12: String = head.chars().take(12).collect();
            let runs: Vec<&str> = v["runs"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .collect();
            if runs.is_empty() {
                println!("{pr}: no run");
                return 0;
            }
            println!("{pr} at {h12}: run {}", runs.join(", "));
            let r = &v["review"];
            match r["verdict"].as_str() {
                Some(w) => println!(
                    "  review: {w} by {}{}",
                    r["by"].as_str().unwrap_or("?"),
                    r["scope_drift"]
                        .as_str()
                        .map(|d| format!(", scope drift {d}"))
                        .unwrap_or_default()
                ),
                None => println!("  review: none at this head"),
            }
            match v["qa"]["outcome"].as_str() {
                Some(o) => println!("  qa: {o} by {}", v["qa"]["by"].as_str().unwrap_or("?")),
                None => println!("  qa: none at this head"),
            }
            0
        }
        Err(e) => {
            eprintln!("cel pipeline verdicts: {e}");
            1
        }
    }
}

/// `cel pipeline review <product> <repo>#<n> --head <sha> [--base <ref>]
/// [--title <text>] [--author <alias>] | --dry-run`: the PR asked of the
/// product's repo reviewer ([`recurring::ask`]). Exit 3 when the product
/// has none, saying why, so `cel agent start reviewer` opens the PR's own
/// reviewer instead.
fn review(args: &[String]) -> i32 {
    let mut words: Vec<&str> = Vec::new();
    let (mut head, mut base, mut title, mut author, mut dry) = (None, "", "", "", false);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            flag @ ("--head" | "--base" | "--title" | "--author") => {
                let Some(v) = it.next() else {
                    eprint!("cel pipeline review: {flag} needs a value\n\n{USAGE}");
                    return 2;
                };
                match flag {
                    "--head" => head = Some(v.as_str()),
                    "--base" => base = v.as_str(),
                    "--author" => author = v.as_str(),
                    _ => title = v.as_str(),
                }
            }
            "--dry-run" => dry = true,
            "-h" | "--help" => {
                print!("{USAGE}");
                return 0;
            }
            s if s.starts_with('-') => {
                eprint!("cel pipeline review: unknown argument '{s}'\n\n{USAGE}");
                return 2;
            }
            s => words.push(s),
        }
    }
    let [product, pr] = words.as_slice() else {
        eprint!("cel pipeline review: it takes a product and a PR (<repo>#<n>)\n\n{USAGE}");
        return 2;
    };
    if !pr
        .rsplit_once('#')
        .is_some_and(|(r, n)| !r.is_empty() && !r.starts_with('-') && n.parse::<u64>().is_ok())
    {
        eprint!("cel pipeline review: '{pr}' is not a PR: <repo>#<n>\n\n{USAGE}");
        return 2;
    }
    let head = match (head, dry) {
        (Some(h), false)
            if h.len() == 40
                && h.bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) =>
        {
            h
        }
        (Some(h), false) => {
            eprint!("cel pipeline review: --head is a full 40-character commit id, not '{h}'\n\n{USAGE}");
            return 2;
        }
        (None, false) => {
            eprint!(
                "cel pipeline review: --head <sha> is required: a review is of one head\n\n{USAGE}"
            );
            return 2;
        }
        (_, true) => "",
    };
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let Some(ws) = load::ws_current(&cwd) else {
        eprintln!("cel pipeline review: not in a workspace - its pipeline file is a workspace's");
        return 2;
    };
    let job = match recurring::reviewer_job(&ws, product) {
        Ok(j) => j,
        Err(why) => {
            eprintln!("cel pipeline review: {why}");
            return 3;
        }
    };
    if dry {
        println!(
            "{pr} would be queued for {}, {product}'s repo reviewer: a job of its own, in a fresh session",
            recurring::agent_name(product, &job.id)
        );
        return 0;
    }
    match recurring::ask(
        &ws,
        product,
        &job,
        pr,
        head,
        base,
        title,
        author,
        time::epoch_secs(),
    ) {
        Ok(line) => {
            println!("{line}");
            0
        }
        Err(e) => {
            eprintln!("cel pipeline review: {e}");
            1
        }
    }
}

/// `cel pipeline resume <product> <job>`: the owner starts the jobs of a
/// recurring job whose agent he stopped again ([`recurring::resume`]). An
/// agent is refused, as for `save`: a stop is the owner's to lift.
fn resume(args: &[String]) -> i32 {
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    let [product, id] = words.as_slice() else {
        eprint!(
            "cel pipeline resume: it takes a product and one of its recurring jobs' ids\n\n{USAGE}"
        );
        return 2;
    };
    if let Some(own) = cel_inbox::agent_mailbox() {
        eprintln!(
            "cel pipeline resume: starting {product}'s job {id} again is the owner's, and this is an agent ({own}) - nothing done"
        );
        return 1;
    }
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let Some(ws) = load::ws_current(&cwd) else {
        eprintln!("cel pipeline resume: not in a workspace - its pipeline file is a workspace's");
        return 2;
    };
    let job = match recurring::jobs_of(&ws, product) {
        Ok(jobs) => match jobs.into_iter().find(|j| j.id == *id) {
            Some(j) => j,
            None => {
                eprintln!("cel pipeline resume: {product}'s pipeline has no recurring job {id}");
                return 1;
            }
        },
        Err(why) => {
            eprintln!("cel pipeline resume: {why}");
            return 1;
        }
    };
    match recurring::resume(&ws, product, &job, time::epoch_secs()) {
        Ok(line) => {
            println!("{line}");
            0
        }
        Err(e) => {
            eprintln!("cel pipeline resume: {e}");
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
            } else if let Some(q) = &st.queued {
                format!(
                    "{}, {} is queued for {} since {}",
                    s.status(),
                    st.id,
                    q.agent,
                    hh_mm(&q.at)
                )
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

/// An event's time as `run show` says a queue time: its hour and minute.
fn hh_mm(at: &str) -> &str {
    at.get(11..16).unwrap_or(at)
}

/// WHERE A QUEUED STEP'S JOB STANDS, for `run show`: "review: queued for
/// shared:reviewer since 10:02, 2nd of 3 waiting" - its place in the order
/// the box's dispatcher launches every waiting job of the agent in - and,
/// when the agent launches nothing now (the box's budget, the owner's
/// stop), why. None when the run's step waits for no job.
fn queued_said(ws: &Path, s: &RunState) -> Option<String> {
    let Position::Step(i) = s.at else {
        return None;
    };
    let st = &s.steps[i];
    let q = st.queued.as_ref()?;
    let name = q.agent.strip_prefix(shared::PREFIX)?;
    let id = jobs::JobId {
        run: s.id.clone(),
        step: st.id.clone(),
        round: st.rounds + 1,
    };
    let mut out = format!("{}: queued for {} since {}", st.id, q.agent, hh_mm(&q.at));
    let mut hands = BoxHost::until(std::time::Instant::now() + std::time::Duration::from_secs(5));
    match jobs::standing(
        name,
        &shared::declared().file,
        ws,
        &s.product,
        &id,
        &mut hands,
    ) {
        Some((place, of, held)) => {
            out += &format!(", {} of {of} waiting", jobs::nth(place));
            if let Some(h) = held {
                out += &format!("\n{}: {h}", st.id);
            }
        }
        None => {
            let j = jobs::read(ws, name, &s.product)
                .ok()
                .and_then(|r| r.job(&id).cloned());
            if let Some(seq) = j.as_ref().filter(|j| j.live()).and_then(jobs::Job::seq) {
                out += &format!(", its job {} starting", jobs::label(name, seq));
            }
        }
    }
    Some(out + "\n")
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
fn text(s: &RunState, queued: Option<&str>) -> String {
    let mut out = format!("{} run {}: {}\n", s.product, s.id, where_is(s));
    out += queued.unwrap_or_default();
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
    if s.start == OWNER {
        // his ask, the run's one text field, when it has exactly one
        let ask = match s.input.values().collect::<Vec<_>>()[..] {
            [v] => format!(": {}", short(v)),
            _ => String::new(),
        };
        out += &format!("asked by the owner{ask}\n");
    }
    if let Some(a) = &s.a2a {
        out += &format!(
            "asked by the {} app over A2A, on the owner's behalf: task {}, context {} (cel a2a show {})\n",
            a.peer, a.task, a.context, a.task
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
                t += &format!(" by {}", v.by);
                match v.scope_drift.as_deref() {
                    Some(d) if d != "none" => t + &format!(", scope drift {d}"),
                    _ => t,
                }
            },
        );
        rows.push([
            st.id.clone(),
            st.state_word().into(),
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
