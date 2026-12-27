//! Who holds a workspace's mail: the one question every program asks on each
//! open. The answer comes from `<ws>.db` and the mailbox file's mode; the
//! archive and cursor files are never asked. [`crate::mixed`] acts on it.
//!
//! A mailbox is sealed when `<ws>.jsonl` has no owner write bit: 0444 as a switch
//! seals it, or 000 once the store has it closed. The states, and their answer:
//!   1. no `<ws>.db`, not sealed: the files.
//!   2. no `<ws>.db`, sealed: REFUSED - its mail is not known, and is not empty.
//!   3. `<ws>.db` a link to nothing, or unreadable or of another workspace:
//!      REFUSED, naming the file (`open_read` says which).
//!   4. `<ws>.db` with no schema (an empty file), sealed: REFUSED, as 2.
//!   5. `<ws>.db` with no schema, not sealed: the files (no switch got that far).
//!   6. `<ws>.db` says the store is in charge: the store, sealed or not.
//!   7. `<ws>.db` not in charge, sealed, with no `import:mail` record: REFUSED.
//!   8. `<ws>.db` not in charge, sealed, with its record: the files (a switch
//!      that stopped after its seal; the next switch starts again).
//!   9. `<ws>.db` not in charge, not sealed: the files.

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

/// Whether `<dir>/<ws>.jsonl` exists and is sealed (has no owner write bit).
pub(crate) fn sealed(dir: &Path, ws: &str) -> io::Result<bool> {
    let mail = dir.join(format!("{ws}.jsonl"));
    match std::fs::metadata(&mail) {
        Ok(m) => Ok(m.is_file() && m.permissions().mode() & 0o200 == 0),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(io::Error::new(e.kind(), format!("{}: {e}", mail.display()))),
    }
}

/// Who holds `ws`'s mail in the inbox folder `dir` (the states in the module
/// comment). Nothing is read or written beyond the store's header.
pub fn holder(dir: &Path, ws: &str) -> io::Result<Holder> {
    holder_by(&Store::at(dir), ws)
}

/// The same question asked through `store`, which says how long a change under way
/// is waited for.
pub(crate) fn holder_by(store: &Store, ws: &str) -> io::Result<Holder> {
    let dir = store.dir();
    let sealed = sealed(dir, ws)?;
    match std::fs::symlink_metadata(store.file(ws)) {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            return if sealed {
                Err(refused_no_store(dir, ws))
            } else {
                Ok(Holder::Files)
            };
        }
        Err(e) => {
            return Err(io::Error::new(
                e.kind(),
                format!("{}: {e}", store.file(ws).display()),
            ))
        }
    }
    let Some(conn) = store.open_read(ws)? else {
        return if sealed {
            Err(refused_empty_store(dir, ws))
        } else {
            Ok(Holder::Files)
        };
    };
    if crate::db::in_charge(&conn)? {
        return Ok(Holder::Store);
    }
    if sealed && crate::db::meta_get(&conn, "import:mail")?.is_none() {
        return Err(refused_unrecorded(dir, ws));
    }
    Ok(Holder::Files)
}

/// A sealed mailbox with no store. A copy of the store, or the lock every switch leaves
/// (`<ws>.mail.lock`), says there was one, and a restore is named only where there is a copy.
/// With neither, the file most likely lost its permissions some other way.
fn refused_no_store(dir: &Path, ws: &str) -> io::Error {
    let mail = dir.join(format!("{ws}.jsonl"));
    let db = dir.join(format!("{ws}.db"));
    let (mail, db) = (mail.display(), db.display());
    io::Error::other(if crate::copy::copy_file(dir, ws).exists() {
        format!("{mail}: it is sealed read-only, but {db} is gone - its mail is unknown, not empty; refused. cel store restore {ws} puts its last copy back")
    } else if dir.join(format!("{ws}.mail.lock")).exists() {
        format!("{mail}: it is sealed read-only, but {db} is gone, and there is no copy of it to put back - its mail is unknown, not empty; refused")
    } else {
        format!("{mail}: its owner may not write it, as after a switch to a store, but there is no {db} and no sign that there ever was one - its mail is unknown, not empty; refused. If the file only lost its permissions, chmod 600 {mail} mends it")
    })
}

fn refused_empty_store(dir: &Path, ws: &str) -> io::Error {
    let db = dir.join(format!("{ws}.db"));
    io::Error::other(format!(
        "{}: it is empty (no schema), but {} is sealed read-only - a switch seals only after it writes the schema, so this is damage; refused, and nothing was read from the files",
        db.display(),
        dir.join(format!("{ws}.jsonl")).display()
    ))
}

fn refused_unrecorded(dir: &Path, ws: &str) -> io::Error {
    let db = dir.join(format!("{ws}.db"));
    io::Error::other(format!(
        "{}: it holds no record of the import of {} that is sealed read-only - the store and the files do not match; refused, and nothing was read from the files",
        db.display(),
        dir.join(format!("{ws}.jsonl")).display()
    ))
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

    fn seal(p: &Path) {
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o444)).unwrap();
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
        seal(&d.join("w.jsonl"));
        let e = holder(&d, "w").unwrap_err().to_string();
        assert!(
            e.contains("w.jsonl") && e.contains("unknown, not empty"),
            "{e}"
        );
        assert!(!d.join("w.db").exists(), "a refusal makes nothing");
        std::fs::remove_dir_all(d).unwrap();
    }

    /// A restore is named only where there is a copy, and a chmod only where nothing says
    /// that there was a store.
    #[test]
    fn a_sealed_mailbox_with_no_store_is_given_the_advice_that_can_help() {
        let d = tmp("advice");
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\n").unwrap();
        seal(&d.join("w.jsonl"));
        let said = || holder(&d, "w").unwrap_err().to_string();
        let never = said();
        assert!(never.contains("chmod 600"), "{never}");
        assert!(!never.contains("store restore"), "{never}");
        std::fs::write(d.join("w.mail.lock"), "").unwrap();
        let was = said();
        assert!(was.contains("no copy of it"), "{was}");
        assert!(
            !was.contains("chmod") && !was.contains("store restore"),
            "{was}"
        );
        std::fs::create_dir(d.join("copies")).unwrap();
        std::fs::write(d.join("copies/w.db"), "").unwrap();
        let copy = said();
        assert!(copy.contains("cel store restore w"), "{copy}");
        assert!(!copy.contains("chmod"), "{copy}");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_link_to_nothing_is_refused_and_not_made() {
        let d = tmp("dangling");
        std::os::unix::fs::symlink(d.join("nowhere.db"), d.join("w.db")).unwrap();
        let e = holder(&d, "w").unwrap_err().to_string();
        assert!(e.contains("w.db"), "{e}");
        assert!(!d.join("nowhere.db").exists());
        assert!(
            Store::at(&d).open_write("w").is_err(),
            "a write refuses it too"
        );
        assert!(!d.join("nowhere.db").exists(), "and makes no target");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn an_empty_store_beside_sealed_files_is_refused() {
        let d = tmp("empty-db");
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\n").unwrap();
        seal(&d.join("w.jsonl"));
        std::fs::write(d.join("w.db"), "").unwrap();
        let e = holder(&d, "w").unwrap_err().to_string();
        assert!(e.contains("w.db") && e.contains("damage"), "{e}");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn an_empty_store_beside_unsealed_files_is_the_files() {
        let d = tmp("empty-db-unsealed");
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\n").unwrap();
        std::fs::write(d.join("w.db"), "").unwrap();
        assert_eq!(holder(&d, "w").unwrap(), Holder::Files);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_store_with_no_import_record_beside_sealed_files_is_refused() {
        let d = tmp("no-import");
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\n").unwrap();
        seal(&d.join("w.jsonl"));
        let s = Store::at(&d);
        drop(s.open_write("w").unwrap());
        let e = holder(&d, "w").unwrap_err().to_string();
        assert!(e.contains("w.jsonl") && e.contains("no record"), "{e}");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_store_that_is_not_a_database_is_refused_naming_it() {
        let d = tmp("damaged");
        std::fs::write(d.join("w.db"), "not a database, damaged on disk\n").unwrap();
        let e = holder(&d, "w").unwrap_err().to_string();
        assert!(e.contains("w.db"), "{e}");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_store_of_another_workspace_is_refused_naming_it() {
        let d = tmp("other-ws");
        drop(Store::at(&d).open_write("x").unwrap());
        std::fs::copy(d.join("x.db"), d.join("w.db")).unwrap();
        std::fs::copy(d.join("x.db-wal"), d.join("w.db-wal")).unwrap();
        let e = holder(&d, "w").unwrap_err().to_string();
        assert!(e.contains("w.db"), "{e}");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_store_in_charge_after_a_switch_is_the_store() {
        let d = tmp("in-charge");
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\n").unwrap();
        crate::switch::switch(&d, "w").unwrap().unwrap();
        assert_eq!(holder(&d, "w").unwrap(), Holder::Store);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_switch_that_stopped_after_its_seal_before_the_store_took_charge_is_the_files() {
        let d = tmp("stopped");
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\n").unwrap();
        crate::switch::switch(&d, "w").unwrap().unwrap();
        let conn = Store::at(&d).open_write("w").unwrap();
        conn.execute("DELETE FROM meta WHERE key = 'authority'", [])
            .unwrap();
        drop(conn);
        assert!(sealed(&d, "w").unwrap());
        assert_eq!(holder(&d, "w").unwrap(), Holder::Files);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn an_unsealed_store_not_in_charge_is_the_files() {
        let d = tmp("unsealed-store");
        std::fs::write(d.join("w.jsonl"), "{\"id\":\"1\"}\n").unwrap();
        drop(Store::at(&d).open_write("w").unwrap());
        assert_eq!(holder(&d, "w").unwrap(), Holder::Files);
        std::fs::remove_dir_all(d).unwrap();
    }
}
