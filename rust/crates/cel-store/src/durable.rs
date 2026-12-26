//! What a switch, a bring-back and a reconcile owe the disk.
//!
//! THE RULE: a commit that speaks of the files (their length, their hash, or that
//! they are in charge) never reaches the disk before the files it speaks of. The
//! store commits with `synchronous = FULL`, so a commit is on disk when it
//! returns; a file written, sized or appended to is not until it is synced. After
//! a power cut or a reset of the machine a commit that came first would speak of
//! a file that is still zeros, half written, or short of its last lines.
//!
//! The import's own commit is the one exception: it records what it read while the
//! files are still in charge, and the next switch reads them again, so a file that
//! came back shorter is imported as it is. The sync comes before the store is in
//! charge.
//!
//! A kill cannot show this (the kernel still holds the pages), so the order is
//! recorded instead: with a test's `CEL_STORE_TRACE=<file>` each change of a file,
//! each sync and each commit writes one line there. tests/durable.rs holds every
//! commit to the rule, and with `CEL_STORE_STEP=<folder>`, where the process waits
//! after line n until the file `n` is there, it stops the machine at each of them.

use crate::import::cursor_files;
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

fn trace(what: &str, of: &str) {
    if std::env::var_os("CEL_TESTING").is_none_or(|v| v.is_empty()) {
        return;
    }
    let Some(p) = std::env::var_os("CEL_STORE_TRACE") else {
        return;
    };
    if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(p) {
        // one write, so a test never reads half a line
        let _ = f.write_all(format!("{what} {of}\n").as_bytes());
    }
    static LINES: AtomicUsize = AtomicUsize::new(0);
    let n = LINES.fetch_add(1, Ordering::Relaxed);
    if let Some(go) = std::env::var_os("CEL_STORE_STEP") {
        let go = Path::new(&go).join(n.to_string());
        // a test that failed never says go: this process ends then, and does not
        // hold on to what it inherited (the box's build slot, a lock)
        let end = std::time::Instant::now() + std::time::Duration::from_secs(30);
        while !go.exists() {
            if std::time::Instant::now() > end {
                std::process::exit(98);
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    }
}

fn name(p: &Path) -> String {
    p.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default()
}

/// A file's bytes, length or mode changed: it owes a sync. Said after the change,
/// as every line is: one said before it could be synced away first.
pub(crate) fn changed(p: &Path) {
    trace("change", &name(p));
}

/// A file was made, removed or renamed: its folder owes a sync.
pub(crate) fn entry_changed() {
    trace("change", ".");
}

/// A commit took effect. `what` names it in the trace.
pub(crate) fn committed(what: &str) {
    trace("commit", what);
}

/// The files of `ws` a commit may speak of, those that exist: the mailbox, its
/// archive, its generation (which says an unread index is stale) and its cursors.
fn files(dir: &Path, ws: &str) -> io::Result<Vec<PathBuf>> {
    let named = ["jsonl", "archive.jsonl", "generation"].map(|e| dir.join(format!("{ws}.{e}")));
    Ok(named
        .into_iter()
        .filter(|p| p.exists())
        .chain(cursor_files(dir, ws)?.into_values())
        .collect())
}

/// Puts every file of `ws`, and then the folder that names them, on the disk.
/// Called before each commit that speaks of them. A file whose sync fails fails
/// the step: what the commit would say could not be promised.
pub(crate) fn sync(dir: &Path, ws: &str) -> io::Result<()> {
    static SYNCS: AtomicUsize = AtomicUsize::new(1);
    let n = SYNCS.fetch_add(1, Ordering::Relaxed);
    if crate::switch::fails(&format!("sync-{n}")) {
        return Err(io::Error::other(format!("sync {n} failed")));
    }
    for p in files(dir, ws)? {
        crate::modes::open_read(&p)
            .and_then(|f| f.sync_all())
            .map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", p.display())))?;
        trace("sync", &name(&p));
    }
    File::open(dir)
        .and_then(|d| d.sync_all())
        .map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", dir.display())))?;
    trace("sync", ".");
    Ok(())
}
