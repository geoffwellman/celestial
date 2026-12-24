//! `cel store export`: the store's mailboxes, archives and cursors written
//! back as files, byte for byte. A file is written beside its final name and
//! renamed over it, so a reader sees the old file or the whole new one.

use crate::db::{self, IoExt, Store};
use crate::import::recorded_mode;
use cel_format::mailboxes::Mailboxes;
use std::collections::BTreeSet;
use std::fs::{OpenOptions, Permissions};
use std::io::{self, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::Path;

/// Writes every mailbox, archive and cursor of `store` into `to`, and returns
/// the file names written. A file's recorded mode (from its import) is kept.
pub fn export(store: &Store, to: &Path) -> io::Result<Vec<String>> {
    std::fs::create_dir_all(to)?;
    let c = store.connect()?;
    let mut wss: BTreeSet<String> = store.workspaces()?.into_iter().collect();
    for sql in [
        "SELECT DISTINCT ws FROM mail_archive",
        "SELECT DISTINCT ws FROM cursor",
    ] {
        let mut st = c.prepare(sql).io()?;
        for ws in st.query_map([], |r| r.get::<_, String>(0)).io()? {
            wss.insert(ws.io()?);
        }
    }
    let mut written = Vec::new();
    for ws in wss {
        if db::mailbox_exists(&c, &ws)? {
            let name = format!("{ws}.jsonl");
            let mode = recorded_mode(&c, &format!("import:mail:{ws}"))?;
            let bytes = db::bytes_of(&db::rows(&c, &ws)?);
            write_file(to, &name, &bytes, mode)?;
            written.push(name);
        }
        let key = format!("import:archive:{ws}");
        let mut st = c
            .prepare("SELECT raw, nl FROM mail_archive WHERE ws = ?1 ORDER BY seq")
            .io()?;
        let lines: Vec<(String, bool)> = st
            .query_map([&ws], |r| Ok((r.get(0)?, r.get::<_, i64>(1)? == 1)))
            .io()?
            .collect::<rusqlite::Result<_>>()
            .io()?;
        let recorded = recorded_mode(&c, &key)?;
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
            .prepare("SELECT name, body FROM cursor WHERE ws = ?1 ORDER BY name")
            .io()?;
        let cursors: Vec<(String, String)> = st
            .query_map([&ws], |r| Ok((r.get(0)?, r.get(1)?)))
            .io()?
            .collect::<rusqlite::Result<_>>()
            .io()?;
        for (name, body) in cursors {
            let file = format!("{ws}.{name}.cursor");
            write_file(to, &file, body.as_bytes(), None)?;
            written.push(file);
        }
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
