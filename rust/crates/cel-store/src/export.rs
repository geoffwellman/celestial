//! `cel store export`: the store's mailboxes, archives and cursors written back
//! as files, byte for byte, one workspace at a time. A file is written beside
//! its final name and renamed over it, so a reader sees the old file or the
//! whole new one. A workspace whose store cannot be read is refused alone; the
//! others are written all the same. A refused workspace may already have
//! written some of its files (each by its own rename), and running the export
//! again writes them again.

use crate::db::{self, IoExt, Store};
use crate::import::recorded_mode;
use std::collections::BTreeSet;
use std::fs::{OpenOptions, Permissions};
use std::io::{self, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::Path;

/// What one export did: the files written, and the workspaces refused (with
/// the reason).
#[derive(Debug, Default)]
pub struct Outcome {
    pub written: Vec<String>,
    pub refused: Vec<String>,
}

/// Writes the mailbox, archive and cursor files of every workspace of `store`
/// (or of those named in `only`) into `to`. A file's recorded mode (from its
/// import) is kept.
pub fn export(store: &Store, to: &Path, only: &BTreeSet<String>) -> io::Result<Outcome> {
    std::fs::create_dir_all(to)?;
    let mut out = Outcome::default();
    for ws in store
        .names()?
        .iter()
        .filter(|w| only.is_empty() || only.contains(*w))
    {
        match export_one(store, to, ws) {
            Ok(files) => out.written.extend(files),
            Err(e) => out.refused.push(format!(
                "{ws} ({}): {e} - not exported",
                store.file(ws).display()
            )),
        }
    }
    Ok(out)
}

/// One workspace's files, each written by its own rename.
fn export_one(store: &Store, to: &Path, ws: &str) -> io::Result<Vec<String>> {
    let mut written = Vec::new();
    let Some(c) = store.open_read(ws)? else {
        return Ok(written);
    };
    if db::mailbox_exists(&c)? {
        let name = format!("{ws}.jsonl");
        let mode = recorded_mode(&c, "import:mail")?;
        let bytes = db::bytes_of(&db::rows(&c)?);
        write_file(to, &name, &bytes, mode)?;
        written.push(name);
    }
    let mut st = c
        .prepare("SELECT raw, nl FROM mail_archive ORDER BY seq")
        .io()?;
    let lines: Vec<(String, bool)> = st
        .query_map([], |r| Ok((r.get(0)?, r.get::<_, i64>(1)? == 1)))
        .io()?
        .collect::<rusqlite::Result<_>>()
        .io()?;
    let recorded = recorded_mode(&c, "import:archive")?;
    if !lines.is_empty() || recorded.is_some() {
        let name = format!("{ws}.archive.jsonl");
        let mut bytes = Vec::new();
        for (raw, nl) in &lines {
            bytes.extend_from_slice(raw.as_bytes());
            if *nl {
                bytes.push(b'\n');
            }
        }
        write_file(to, &name, &bytes, recorded)?;
        written.push(name);
    }
    let mut st = c
        .prepare("SELECT name, body FROM cursor ORDER BY name")
        .io()?;
    let cursors: Vec<(String, String)> = st
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .io()?
        .collect::<rusqlite::Result<_>>()
        .io()?;
    for (name, body) in cursors {
        let file = format!("{ws}.{name}.cursor");
        write_file(to, &file, body.as_bytes(), None)?;
        written.push(file);
    }
    Ok(written)
}

/// Writes `bytes` to `dir/name` through a temporary file renamed over it.
fn write_file(dir: &Path, name: &str, bytes: &[u8], mode: Option<u32>) -> io::Result<()> {
    let tmp = dir.join(format!(".{name}.export-tmp"));
    {
        let mut f = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .mode(0o644)
            .open(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    std::fs::set_permissions(&tmp, Permissions::from_mode(mode.unwrap_or(0o644)))?;
    std::fs::rename(&tmp, dir.join(name))
}
