//! `cel store`: import, verify and export between the files and the store
//! files, one workspace at a time.
//!
//! The box's own inbox folder is refused unless it is named with `--from`.
//! Import also needs an explicit `--to` for it, and nothing here ever makes
//! a store file in the box's folder. Only import writes, and only into the
//! store; the source files are read and never changed.

use crate::db::Store;
use crate::{copy, export, import, switch, verify};
use cel_format::mailbox::box_inbox_dir;
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

const USAGE: &str = "cel store - the inbox's mailboxes, one SQLite file per workspace: <folder>/<ws>.db
  cel store import [--from DIR] [--to DIR] [--workspace WS]... [--replace WS]...
                                read the files of DIR into the store files in DIR-to, one workspace at a
                                time; a workspace changed in the store since its last import is refused,
                                unless --replace names it: the files win
  cel store verify [--from DIR] [--to DIR] [--workspace WS]...
                                check the store files against the files, workspace by workspace: a switched
                                workspace against what its switch sealed (what came since is no difference);
                                any other record by record, then what the readers see
  cel store export [--from DIR] --to DIR [--workspace WS]...
                                write the store back as files, byte for byte
  cel store switch <ws>         the store takes one workspace's mail in charge: import, verify, seal the
                                files, set the store in charge, then close the files (mode 000: a script that
                                opens one is refused; cel inbox export reads the mail); a failed verify leaves the files
  cel store back <ws>           the files take the mail back from the store, byte for byte, unsealed as they were
  cel store reconcile <ws>      takes what a late writer put in the sealed files, once, and closes any file the
                                store has in charge that is still open
  cel store copy [<ws>]...      copies each store that is in charge to <folder>/copies/<ws>.db, checked; one that
                                has not changed since its copy is left. The steward runs it every hour
  cel store copies [<ws>]...    says of each store that is in charge when its copy was last checked against it and
                                when it last changed; exit 1 when a check is over two hours old or a copy is bad
  cel store restore <ws>        puts the last copy in the place of a store that is damaged or gone, and keeps
                                what was there; a store that reads whole is never replaced
These work on the inbox folder this box uses (CEL_INBOX_DIR when set). switch, back, reconcile and restore take
one workspace, and hold its locks for the whole run; copy lets mail be sent meanwhile.
--workspace limits a verb to the workspaces named (repeatable). A name that neither the files nor the
store know is refused, and for export one that the store does not hold; nothing is done then. A
workspace refused for its own mail does not stop the others.
DIR defaults to this box's inbox folder for import (with --to) and verify, but the box's folder must be
named with --from. Nothing uses the store yet.";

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
    if matches!(sub, "switch" | "back" | "reconcile" | "restore") {
        return run_one(sub, rest);
    }
    if sub == "copy" {
        return run_copy(rest);
    }
    if sub == "copies" {
        return run_copies(rest);
    }
    if !matches!(sub, "import" | "verify" | "export") {
        eprintln!("cel store: no such verb '{sub}'\n{USAGE}");
        return 2;
    }
    let (mut from, mut to) = (None::<PathBuf>, None::<PathBuf>);
    let (mut replace, mut only) = (BTreeSet::new(), BTreeSet::new());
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
            "--workspace" => match it.next() {
                Some(ws) if !ws.starts_with("--") => {
                    only.insert(ws.clone());
                    continue;
                }
                _ => {
                    eprintln!("cel store {sub}: --workspace needs a workspace");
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
    if let Some(ws) = replace
        .iter()
        .find(|w| !only.is_empty() && !only.contains(*w))
    {
        return refuse(
            sub,
            &format!(
                "--replace {ws} names a workspace that --workspace does not - nothing was done"
            ),
        );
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
        "import" => run_import(&from, to, &real, &replace, &only),
        "verify" => run_verify(&from, to, &only),
        "export" => run_export(&from, to, &real, &only),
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

/// Says so when `ws` cannot be a workspace's name.
fn is_name(sub: &str, ws: &str) -> bool {
    let is = !(ws.is_empty() || ws.contains(['.', '/']) || ws.starts_with('-'));
    if !is {
        eprintln!("cel store {sub}: '{ws}' is not a workspace name");
    }
    is
}

/// `cel store copy [<ws>]...`: each store in charge, or those named.
fn run_copy(only: &[String]) -> i32 {
    if !only.iter().all(|ws| is_name("copy", ws)) {
        return 2;
    }
    match copy::copy_all(&cel_format::mailbox::inbox_dir(), only) {
        Ok(done) => {
            for l in &done.lines {
                println!("{l}");
            }
            for f in &done.failed {
                eprintln!("cel store copy: NOT copied - {f}");
            }
            for d in &done.days {
                eprintln!("cel store copy: {d}");
            }
            i32::from(!done.failed.is_empty() || !done.days.is_empty())
        }
        Err(e) => {
            eprintln!("cel store copy: {e}");
            1
        }
    }
}

/// `cel store copies [<ws>]...`: what is known of each copy, or of those named. It
/// reads, and nothing else: anyone may ask.
fn run_copies(only: &[String]) -> i32 {
    if !only.iter().all(|ws| is_name("copies", ws)) {
        return 2;
    }
    let dir = cel_format::mailbox::inbox_dir();
    let names = match only {
        [] => Store::at(&dir).names(),
        some => Ok(some.to_vec()),
    };
    match names {
        Ok(names) => {
            let said: Vec<_> = names
                .iter()
                .filter_map(|ws| copy::standing(&dir, ws))
                .collect();
            for (_, line) in &said {
                println!("{line}");
            }
            i32::from(said.iter().any(|(good, _)| !good))
        }
        Err(e) => {
            eprintln!("cel store copies: {e}");
            1
        }
    }
}

/// `cel store switch|back|reconcile|restore <ws>`: one workspace, in the inbox
/// folder this box uses.
fn run_one(sub: &str, rest: &[String]) -> i32 {
    let [ws] = rest else {
        eprintln!("cel store {sub}: name one workspace: cel store {sub} <ws>");
        return 2;
    };
    if !is_name(sub, ws) {
        return 2;
    }
    let dir = cel_format::mailbox::inbox_dir();
    let result = match sub {
        "switch" => switch::switch(&dir, ws),
        "back" => switch::back(&dir, ws),
        "restore" => copy::restore(&dir, ws),
        _ => switch::reconcile(&dir, ws),
    };
    match result {
        Ok(Ok(text)) => {
            println!("{text}");
            0
        }
        Ok(Err(why)) => {
            eprintln!("cel store {sub}: refused - {why}");
            1
        }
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
    only: &BTreeSet<String>,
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
    let out = import::import(from, &store, replace, only)?;
    for l in &out.lines {
        println!("{l}");
    }
    for r in &out.refused {
        eprintln!("cel store import: REFUSED {r}");
    }
    println!(
        "total: {} workspaces imported or unchanged, {} refused - store files in {}",
        out.lines.len(),
        out.refused.len(),
        store.dir().display()
    );
    Ok(if out.refused.is_empty() { 0 } else { 1 })
}

fn run_verify(from: &Path, to: Option<PathBuf>, only: &BTreeSet<String>) -> std::io::Result<i32> {
    let store = Store::at(&to.unwrap_or_else(|| from.to_path_buf()));
    if store.names()?.is_empty() {
        eprintln!(
            "cel store verify: there is no store in {} - run cel store import first",
            store.dir().display()
        );
        return Ok(1);
    }
    if let Some(ws) = unknown(only, from, &store)? {
        return Ok(refuse(
            "verify",
            &format!("--workspace {ws}: neither the files nor the store know that workspace - nothing was done"),
        ));
    }
    let v = verify::verify(from, &store, only)?;
    for l in &v.lines {
        println!("{l}");
    }
    for d in &v.differences {
        eprintln!("cel store verify: DIFFERENT {d}");
    }
    println!("{}", v.total);
    Ok(if v.differences.is_empty() { 0 } else { 1 })
}

fn run_export(
    from: &Path,
    to: Option<PathBuf>,
    real: &Path,
    only: &BTreeSet<String>,
) -> std::io::Result<i32> {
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
    if store.names()?.is_empty() {
        eprintln!(
            "cel store export: there is no store in {} - run cel store import first",
            store.dir().display()
        );
        return Ok(1);
    }
    // Only what the store holds can be written back: a workspace that is still
    // only files is refused, not reported as no files written.
    let held = store.names()?;
    if let Some(ws) = only.iter().find(|w| !held.contains(w)) {
        return Ok(refuse(
            "export",
            &format!("--workspace {ws}: the store does not hold that workspace - nothing was done"),
        ));
    }
    let out = export::export(&store, &to, only)?;
    for r in &out.refused {
        eprintln!("cel store export: REFUSED {r}");
    }
    println!("exported {} files to {}", out.written.len(), to.display());
    Ok(if out.refused.is_empty() { 0 } else { 1 })
}

/// The first `--workspace` that neither the files of `from` nor the store know.
fn unknown(only: &BTreeSet<String>, from: &Path, store: &Store) -> std::io::Result<Option<String>> {
    if only.is_empty() {
        return Ok(None);
    }
    let mut known = import::file_workspaces(from).unwrap_or_default();
    known.extend(store.names()?);
    Ok(only.iter().find(|w| !known.contains(*w)).cloned())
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
