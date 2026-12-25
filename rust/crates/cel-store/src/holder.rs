//! Who holds a workspace's mail: the one question every program asks on each
//! open. The answer comes from `<ws>.db` alone, which says whether the store
//! is in charge; the files are never asked. [`crate::mixed`] acts on it.

use crate::db::Store;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

/// Who holds one workspace's mail.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Holder {
    /// The files: `<ws>.jsonl` and its cursors, as protocol 1 kept them.
    Files,
    /// The store, `<ws>.db`: the files are its copy, sealed read-only.
    Store,
}

/// Who holds `ws`'s mail in the inbox folder `dir`:
/// - no `<ws>.db`, and `<ws>.jsonl` not sealed: the files;
/// - `<ws>.db` that says the store is in charge: the store;
/// - `<ws>.db` that does not (a switch that did not finish, or one that failed
///   its check): the files;
/// - a `<ws>.db` that is damaged, unreadable, a link to nothing, or a copy of
///   another workspace's, and a sealed `<ws>.jsonl` with no `<ws>.db`: REFUSED,
///   in words that name the file. Nothing is read or written then, and the
///   sealed files' old mail is never the answer.
pub fn holder(dir: &Path, ws: &str) -> io::Result<Holder> {
    let store = Store::at(dir);
    match std::fs::symlink_metadata(store.file(ws)) {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            refuse_sealed_without_store(dir, ws)?;
            return Ok(Holder::Files);
        }
        Err(e) => {
            return Err(io::Error::new(
                e.kind(),
                format!("{}: {e}", store.file(ws).display()),
            ))
        }
    }
    match store.open_read(ws)? {
        // An empty file: no switch got as far as its schema, so nothing is in charge.
        None => Ok(Holder::Files),
        Some(c) if crate::db::in_charge(&c)? => Ok(Holder::Store),
        Some(_) => Ok(Holder::Files),
    }
}

/// A sealed mailbox with no store to say what it holds is refused: the files
/// are not the answer for it, and nothing in them is shown.
fn refuse_sealed_without_store(dir: &Path, ws: &str) -> io::Result<()> {
    let mail = dir.join(format!("{ws}.jsonl"));
    match std::fs::metadata(&mail) {
        Ok(m) if m.is_file() && m.permissions().mode() & 0o200 == 0 => {
            Err(io::Error::other(format!(
                "{}: it is sealed read-only, but {} is gone - its mail is unknown, not empty; refused. Put {} back, or make the file writable as it was",
                mail.display(),
                dir.join(format!("{ws}.db")).display(),
                dir.join(format!("{ws}.db")).display()
            )))
        }
        _ => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("cel-holder-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn no_store_and_unsealed_is_the_files() {
        let d = tmp("files");
        assert_eq!(holder(&d, "w").unwrap(), Holder::Files);
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\n").unwrap();
        assert_eq!(holder(&d, "w").unwrap(), Holder::Files);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_sealed_mailbox_with_no_store_is_refused_naming_the_file() {
        let d = tmp("sealed");
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\n").unwrap();
        std::fs::set_permissions(
            d.join("w.jsonl"),
            std::fs::Permissions::from_mode(0o444),
        )
        .unwrap();
        let e = holder(&d, "w").unwrap_err().to_string();
        assert!(e.contains("w.jsonl") && e.contains("unknown, not empty"), "{e}");
        assert!(!d.join("w.db").exists(), "a refusal makes nothing");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_link_to_nothing_is_refused_and_not_made() {
        let d = tmp("dangling");
        std::os::unix::fs::symlink(d.join("nowhere.db"), d.join("w.db")).unwrap();
        let e = holder(&d, "w").unwrap_err().to_string();
        assert!(e.contains("w.db"), "{e}");
        assert!(!d.join("nowhere.db").exists());
        assert!(Store::at(&d).open_write("w").is_err(), "a write refuses it too");
        assert!(!d.join("nowhere.db").exists(), "and makes no target");
        std::fs::remove_dir_all(d).unwrap();
    }
}
