//! `cel pipeline <verb>` (docs/pipelines.md). Only `validate` so far: nothing
//! runs a pipeline yet, and nothing else reads the files.

use std::path::{Path, PathBuf};

use serde_json::{json, Value};

use crate::check::{check, Problem};
use crate::load;
use crate::model::Pipeline;

const USAGE: &str = "\
usage: cel pipeline validate [<product> | <file.yaml>]... [--json]

  Checks pipeline files (docs/pipelines.md). With no argument: every file in
  this workspace's .cel/pipelines/. A product's name reads
  .cel/pipelines/<product>.yaml; a path reads that file. Each problem names
  its field and says why. --json prints one object per file instead.
  Exit 0: every file is valid; 1: one is not; 2: a usage error.
";

pub fn main(args: &[String]) -> i32 {
    let (sub, rest) = match args.split_first() {
        Some((s, r)) => (s.as_str(), r),
        None => ("help", &[][..]),
    };
    match sub {
        "validate" => validate(rest),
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
            let problems: Vec<Value> = r
                .as_ref()
                .err()
                .into_iter()
                .flatten()
                .map(|p| json!({"field": p.field, "reason": p.reason}))
                .collect();
            report.push(json!({"file": shown, "valid": r.is_ok(), "problems": problems}));
            continue;
        }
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
                for p in &ps {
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
    if json_out {
        println!("{}", Value::Array(report));
    }
    i32::from(!valid)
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
    let doc =
        load::yaml_json(path).map_err(|e| whole(format!("is not YAML that can be read: {e}")))?;
    let mut extra = Vec::new();
    if let (Some(ws), Some(p)) = (
        load::ws_of(path),
        doc.get("pipeline").and_then(Value::as_str),
    ) {
        match load::products(&ws) {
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
