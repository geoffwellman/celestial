//! `cel store`: import, verify and export between the files and the store.
//!
//! The box's own inbox folder is refused unless it is named with `--from`.
//! Import also needs an explicit `--to` for it, and nothing here ever makes
//! the store in the box's folder. Only import writes, and only into the
//! store; the source files are read and never changed.

use crate::db::Store;
use crate::{export, import, verify};
use cel_format::mailbox::box_inbox_dir;
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

const USAGE: &str = "cel store - the inbox's mailboxes in one SQLite file, <folder>/cel.db
  cel store import [--from DIR] [--to DIR] [--replace WS]...  read the files of DIR into the store in DIR-to; a workspace
                                changed in the store since its last import is refused, unless --replace names it: the files win
  cel store verify [--from DIR] [--to DIR] check the store against the files: each record, then what the readers see
  cel store export [--from DIR] --to DIR    write the store back as files, byte for byte
DIR defaults to this box's inbox folder for import (with --to) and verify, but
the box's folder must be named with --from. Nothing uses the store yet.";

/// `cel store <verb> ...`; returns the exit status.
pub fn main(args: &[String]) -> i32 {
    let (sub, rest) = match args.split_first() {
        Some((s, r)) => (s.as_str(), r),
        None => ("help", &[][..]),
    };
    if matches!(sub, "help" | "--help" | "-h") {
        println!("{USAGE}");
        return 0;
    }
    if !matches!(sub, "import" | "verify" | "export") {
        eprintln!("cel store: no such verb '{sub}'\n{USAGE}");
        return 2;
    }
    let (mut from, mut to) = (None::<PathBuf>, None::<PathBuf>);
    let mut replace = BTreeSet::new();
    let mut it = rest.iter();
    while let Some(a) = it.next() {
        let slot = match a.as_str() {
            "--replace" if sub == "import" => match it.next() {
                Some(ws) if !ws.starts_with("--") => {
                    replace.insert(ws.clone());
                    continue;
                }
                _ => {
                    eprintln!("cel store import: --replace needs a workspace");
                    return 2;
                }
            },
            "--from" => &mut from,
            "--to" => &mut to,
            other => {
                eprintln!("cel store {sub}: unknown argument '{other}'");
                return 2;
            }
        };
        match it.next() {
            Some(v) => *slot = Some(PathBuf::from(v)),
            None => {
                eprintln!("cel store {sub}: {a} needs a folder");
                return 2;
            }
        }
    }
    let real = box_inbox_dir();
    let named = from.is_some();
    let from = from.unwrap_or_else(|| real.clone());
    if !named && same_folder(&from, &real) {
        return refuse(
            sub,
            "this is the box's own inbox folder: name it with --from to use it",
        );
    }
    let result = match sub {
        "import" => run_import(&from, to, &real, &replace),
        "verify" => run_verify(&from, to),
        "export" => run_export(&from, to, &real),
        _ => unreachable!("the verb was checked above"),
    };
    match result {
        Ok(code) => code,
        Err(e) => {
            eprintln!("cel store {sub}: {e}");
            1
        }
    }
}

fn run_import(
    from: &Path,
    to: Option<PathBuf>,
    real: &Path,
    replace: &BTreeSet<String>,
) -> std::io::Result<i32> {
    let to = match to {
        Some(t) => t,
        None if same_folder(from, real) => {
            return Ok(refuse(
                "import",
                "importing the box's own inbox needs an explicit --to: the store is made in the folder you name",
            ))
        }
        None => from.to_path_buf(),
    };
    if same_folder(&to, real) {
        return Ok(refuse(
            "import",
            "the store is never made in the box's own inbox folder",
        ));
    }
    let store = Store::at(&to);
    let out = import::import(from, &store, replace)?;
    for l in &out.lines {
        println!("{l}");
    }
    for r in &out.refused {
        eprintln!("cel store import: REFUSED {r}");
    }
    println!(
        "total: {} workspaces imported or unchanged, {} refused - store {}",
        out.lines.len(),
        out.refused.len(),
        store.file().display()
    );
    Ok(if out.refused.is_empty() { 0 } else { 1 })
}

fn run_verify(from: &Path, to: Option<PathBuf>) -> std::io::Result<i32> {
    let store = Store::at(&to.unwrap_or_else(|| from.to_path_buf()));
    if !store.file().is_file() {
        eprintln!(
            "cel store verify: there is no store at {} - run cel store import first",
            store.file().display()
        );
        return Ok(1);
    }
    let v = verify::verify(from, &store)?;
    for l in &v.lines {
        println!("{l}");
    }
    if let Some(d) = &v.difference {
        eprintln!("cel store verify: DIFFERENT {d}");
        return Ok(1);
    }
    println!("{}", v.total);
    Ok(0)
}

fn run_export(from: &Path, to: Option<PathBuf>, real: &Path) -> std::io::Result<i32> {
    let Some(to) = to else {
        return Ok(refuse(
            "export",
            "export needs --to: the folder the files are written to",
        ));
    };
    if same_folder(&to, real) {
        return Ok(refuse(
            "export",
            "export never writes into the box's own inbox folder",
        ));
    }
    let store = Store::at(from);
    if !store.file().is_file() {
        eprintln!(
            "cel store export: there is no store at {} - run cel store import first",
            store.file().display()
        );
        return Ok(1);
    }
    let written = export::export(&store, &to)?;
    println!("exported {} files to {}", written.len(), to.display());
    Ok(0)
}

fn refuse(sub: &str, why: &str) -> i32 {
    eprintln!("cel store {sub}: refused - {why}");
    1
}

/// Whether two paths name the same folder (the same one once resolved, or
/// spelled the same when one of them does not exist).
fn same_folder(a: &Path, b: &Path) -> bool {
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(x), Ok(y)) => x == y,
        _ => a == b,
    }
}
