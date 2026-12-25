//! The sandbox relay's two ends that touch a mailbox inside the sandbox
//! (docs/sandboxes.md "Mail"). The host's relay task drives both through
//! `cel-agent`; they hold the mailbox lock as every writer does.
//!
//! * [`accept`]: mail coming DOWN. The relay puts a batch of the host's
//!   records in as a file; each record whose id the sandbox's mailbox does
//!   not already hold is appended. A batch put again after a relay restart
//!   therefore adds nothing twice.
//! * [`ack`]: the outbox going UP. Once the host has taken every record up
//!   to an id, those records are cut from the outbox, in place, so it never
//!   grows without bound.

use cel_format::json::Value;
use cel_format::mailbox::{self, parse_line};
use std::cmp::Ordering;
use std::collections::BTreeSet;
use std::path::Path;

/// Appends each record of `batch` (JSON lines) that `<dir>/<ws>.jsonl` does
/// not hold yet, by id. The count appended.
pub fn accept(dir: &Path, ws: &str, batch: &[u8]) -> Result<usize, String> {
    let mail = cel_format::mailboxes::open(dir);
    let path = mail.path(ws);
    let mb = mail
        .hold(ws)
        .map_err(|e| format!("{}: {e}", dir.display()))?;
    let scan = mb.load().map_err(|e| format!("{}: {e}", path.display()))?;
    if let Some(c) = &scan.corrupt {
        return Err(format!(
            "{} is corrupt ({}): nothing was added",
            path.display(),
            mailbox::corrupt_reason(c)
        ));
    }
    let mut have: BTreeSet<String> = scan
        .entries
        .iter()
        .filter_map(|e| e.value.get("id").map(Value::interp))
        .collect();
    let mut new: Vec<String> = Vec::new();
    for raw in batch.split(|&b| b == b'\n') {
        let Ok(Some(v)) = parse_line(raw) else {
            continue;
        };
        let Some(id) = v.get("id").map(Value::interp).filter(|i| !i.is_empty()) else {
            continue;
        };
        if !have.insert(id) {
            continue;
        }
        new.push(v.compact());
    }
    // One append for the batch: one commit. A batch the mailbox refuses as
    // invalid data (a line the store cannot keep) is tried one line at a time,
    // so the good lines are kept and only the refused line is left out, said
    // once with its id. Any other failure is returned, and the batch is sent
    // again whole: what of it is here by then is passed over by its id.
    let refused = cel_format::mailboxes::append_batch(&*mb, &new)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    for (i, why) in &refused {
        let id = parse_line(new[*i].as_bytes())
            .ok()
            .flatten()
            .and_then(|v| v.get("id").map(Value::interp))
            .unwrap_or_default();
        crate::sys::err(format!("{}: record {id} is not kept: {why}\n", path.display()).as_bytes());
    }
    Ok(new.len() - refused.len())
}

/// The longest line an outbox keeps: one longer can never be carried up
/// whole, so `ack` cuts it rather than let it block the outbox.
pub const LINE_MAX: usize = 256 << 10;

/// Cuts from `<dir>/<ws>.jsonl` every record whose id is at or below `upto`,
/// and every line longer than LINE_MAX, rewriting the file in place under its
/// lock (as `prune` does). Other lines that do not parse are kept. The count
/// cut.
pub fn ack(dir: &Path, ws: &str, upto: &str) -> Result<usize, String> {
    let mail = cel_format::mailboxes::open(dir);
    let path = mail.path(ws);
    if !mail.exists(ws) {
        return Ok(0);
    }
    let mb = mail
        .hold(ws)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    let bytes = mail
        .bytes(ws)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    let (mut keep, mut cut) = (Vec::with_capacity(bytes.len()), 0);
    for raw in bytes.split_inclusive(|&b| b == b'\n') {
        let line = raw.strip_suffix(b"\n").unwrap_or(raw);
        let done = line.len() > LINE_MAX
            || matches!(parse_line(line), Ok(Some(v))
                if v.get("id").is_some_and(|i| i.cmp_str(upto) != Ordering::Greater));
        if done {
            cut += 1;
        } else {
            keep.extend_from_slice(raw);
        }
    }
    if cut == 0 {
        return Ok(0);
    }
    // In place: see Held::rewrite.
    mb.rewrite(&keep)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    drop(mb);
    Ok(cut)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> std::path::PathBuf {
        cel_format::mailboxes::keep_files_for_tests();
        let d = std::env::temp_dir().join(format!("cel-relay-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn a_batch_put_twice_adds_each_record_once() {
        let d = tmp("accept");
        let b = b"{\"id\":\"1\",\"to\":\"w\"}\n{\"id\":\"2\",\"to\":\"w\"}\n";
        assert_eq!(accept(&d, "demo", b).unwrap(), 2);
        assert_eq!(accept(&d, "demo", b).unwrap(), 0);
        assert_eq!(
            accept(&d, "demo", b"{\"id\":\"3\"}\nnot json\n{\"to\":\"x\"}\n").unwrap(),
            1
        );
        let text = std::fs::read_to_string(d.join("demo.jsonl")).unwrap();
        assert_eq!(text.lines().count(), 3);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn ack_cuts_up_to_an_id_in_place() {
        let d = tmp("ack");
        let p = d.join("demo.jsonl");
        std::fs::write(&p, "{\"id\":\"10\"}\n{\"id\":\"20\"}\n{\"id\":\"30\"}\n").unwrap();
        use std::os::unix::fs::MetadataExt;
        let ino = std::fs::metadata(&p).unwrap().ino();
        assert_eq!(ack(&d, "demo", "20").unwrap(), 2);
        assert_eq!(std::fs::read_to_string(&p).unwrap(), "{\"id\":\"30\"}\n");
        assert_eq!(std::fs::metadata(&p).unwrap().ino(), ino);
        assert_eq!(ack(&d, "demo", "20").unwrap(), 0);
        assert_eq!(ack(&d, "none", "20").unwrap(), 0);
        // a line too long to ever carry up is cut, whatever its id
        let big = format!(
            "{{\"id\":\"99\",\"message\":\"{}\"}}\n",
            "x".repeat(LINE_MAX)
        );
        std::fs::write(&p, format!("{big}{{\"id\":\"40\"}}\n")).unwrap();
        assert_eq!(ack(&d, "demo", "20").unwrap(), 1);
        assert_eq!(std::fs::read_to_string(&p).unwrap(), "{\"id\":\"40\"}\n");
        std::fs::remove_dir_all(d).unwrap();
    }
}
