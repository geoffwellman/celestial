//! What the readers see in a mailbox: the unread ids of each reader and the
//! open items of each recipient (docs/mailbox-contract.md, cel-inbox's
//! `read`, `open` and `count`). Computed twice, once over the file
//! implementation's scan and once from the store's rows, so `cel store
//! verify` can compare the two meanings and not only the bytes.
//!
//! The rules are the ones cel-inbox applies: unread is addressed to the
//! reader or to `all`, is not a resolution, and no cursor of the reader has
//! passed it; an open item is a decision or a blocker, addressed the same
//! way, with no resolution naming it, and its count is one plus the updates
//! that name it. Ids are compared as their JSON text.

use crate::db::{self, Store};
use cel_format::cursor::{coord, Cursor};
use cel_format::json::Value;
use cel_format::mailboxes::Mailboxes;
use std::collections::{BTreeMap, BTreeSet};
use std::io;

/// One mailbox's meaning.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Meaning {
    /// Each reader (its cursor's name, or a recipient with none) -> the
    /// unread ids, in file order.
    pub unread: BTreeMap<String, Vec<String>>,
    /// Each recipient -> its open items: the id, and how many times it was
    /// said (1 and its updates).
    pub open: BTreeMap<String, Vec<(String, u64)>>,
}

/// One reader to compare: its key, the recipient whose mail it reads, and its
/// cursor (None: it has read nothing yet, so everything is unread).
type Reader = (String, String, Option<Cursor>);

/// The readers of `ws`: every cursor, and every recipient without one.
fn readers(mb: &dyn Mailboxes, ws: &str, recipients: &BTreeSet<String>) -> io::Result<Vec<Reader>> {
    let mut out: Vec<Reader> = Vec::new();
    for name in mb.cursors(ws) {
        let who = coord(&name).map_or_else(|| name.clone(), |(r, _)| r);
        let cur = mb.cursor_named(ws, &name)?;
        out.push((name, who, cur));
    }
    for r in recipients {
        if !out.iter().any(|(k, _, _)| k == r) {
            out.push((r.clone(), r.clone(), None));
        }
    }
    Ok(out)
}

fn unread_by(recs: &[&Value], readers: &[Reader]) -> BTreeMap<String, Vec<String>> {
    readers
        .iter()
        .map(|(key, who, cur)| {
            let ids = recs
                .iter()
                .filter(|v| v.get_str("kind") != Some("resolution"))
                .filter(|v| matches!(v.get_str("to"), Some(t) if t == who || t == "all"))
                .filter_map(|v| v.get("id"))
                .filter(|id| cur.as_ref().is_none_or(|c| c.unread(id)))
                .map(Value::compact)
                .collect();
            (key.clone(), ids)
        })
        .collect()
}

/// `open_items`' count per id, from the updates and the resolutions.
fn tallies(recs: &[&Value]) -> (BTreeSet<String>, BTreeMap<String, u64>) {
    let resolved = recs
        .iter()
        .filter(|v| v.get_str("kind") == Some("resolution"))
        .filter_map(|v| v.get("ref"))
        .map(Value::compact)
        .collect();
    let mut updates = BTreeMap::new();
    for v in recs.iter().filter(|v| v.get_str("kind") == Some("update")) {
        if let Some(r) = v.get("ref") {
            *updates.entry(r.compact()).or_insert(0u64) += 1;
        }
    }
    (resolved, updates)
}

fn open_by(recs: &[&Value], recipients: &BTreeSet<String>) -> BTreeMap<String, Vec<(String, u64)>> {
    let (resolved, updates) = tallies(recs);
    recipients
        .iter()
        .map(|who| {
            let items = recs
                .iter()
                .filter(|v| matches!(v.get_str("kind"), Some("decision" | "blocked")))
                .filter(|v| matches!(v.get_str("to"), Some(t) if t == who || t == "all"))
                .filter_map(|v| v.get("id"))
                .map(Value::compact)
                .filter(|id| !resolved.contains(id))
                .map(|id| {
                    let n = 1 + updates.get(&id).copied().unwrap_or(0);
                    (id, n)
                })
                .collect();
            (who.clone(), items)
        })
        .collect()
}

/// The meaning of `ws` as the file implementation reads it.
pub fn of_files(mb: &dyn Mailboxes, ws: &str) -> io::Result<Meaning> {
    let Some(scan) = mb.look(ws)? else {
        return Ok(Meaning::default());
    };
    let recs: Vec<&Value> = scan.entries.iter().map(|e| &e.value).collect();
    let mut recipients: BTreeSet<String> = recs
        .iter()
        .filter_map(|v| v.get_str("to"))
        .filter(|t| *t != "all" && !t.is_empty())
        .map(str::to_string)
        .collect();
    for name in mb.cursors(ws) {
        if let Some((r, _)) = coord(&name) {
            recipients.insert(r);
        }
    }
    let rs = readers(mb, ws, &recipients)?;
    Ok(Meaning {
        unread: unread_by(&recs, &rs),
        open: open_by(&recs, &recipients),
    })
}

/// The meaning of `ws` as the store reads it: the candidates come from the
/// store's own indexed columns, the rest by the same rules.
pub fn of_store(store: &Store, ws: &str) -> io::Result<Meaning> {
    let c = store.connect()?;
    if !db::mailbox_exists(&c, ws)? {
        return Ok(Meaning::default());
    }
    let parse = |sql: &str, args: &[&str]| -> io::Result<Vec<Value>> {
        let mut st = c.prepare(sql).map_err(io::Error::other)?;
        let raws: Vec<String> = st
            .query_map(rusqlite::params_from_iter(args.iter()), |r| r.get(0))
            .map_err(io::Error::other)?
            .collect::<rusqlite::Result<_>>()
            .map_err(io::Error::other)?;
        Ok(raws.iter().filter_map(|r| db::value_of(r)).collect())
    };
    let every = parse(
        "SELECT raw FROM mail WHERE ws = ?1 AND rec = 1 ORDER BY seq",
        &[ws],
    )?;
    let mut recipients: BTreeSet<String> = {
        let mut st = c
            .prepare("SELECT DISTINCT to_ FROM mail WHERE ws = ?1 AND rec = 1 AND to_ IS NOT NULL AND to_ <> 'all' AND to_ <> ''")
            .map_err(io::Error::other)?;
        let set = st
            .query_map([ws], |r| r.get::<_, String>(0))
            .map_err(io::Error::other)?
            .collect::<rusqlite::Result<BTreeSet<String>>>()
            .map_err(io::Error::other)?;
        set
    };
    for name in store.cursors(ws) {
        if let Some((r, _)) = coord(&name) {
            recipients.insert(r);
        }
    }
    let recs: Vec<&Value> = every.iter().collect();
    let rs = readers(store, ws, &recipients)?;
    // The unread rows: the reader's own candidates, straight from the indexed
    // columns; the cursor then decides, as it does for files.
    let mut unread = BTreeMap::new();
    for (key, who, cur) in &rs {
        let rows = parse(
            "SELECT raw FROM mail WHERE ws = ?1 AND rec = 1 AND kind IS NOT 'resolution' \
             AND to_ IN (?2, 'all') ORDER BY seq",
            &[ws, who.as_str()],
        )?;
        let ids = rows
            .iter()
            .filter_map(|v| v.get("id"))
            .filter(|id| cur.as_ref().is_none_or(|c| c.unread(id)))
            .map(Value::compact)
            .collect();
        unread.insert(key.clone(), ids);
    }
    // Open items: the decisions and blockers addressed to each recipient.
    let open = open_by(&recs, &recipients);
    Ok(Meaning { unread, open })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_update_counts_and_a_resolution_closes_an_item() {
        let decision = Value::obj([
            ("id", Value::str("1")),
            ("kind", Value::str("decision")),
            ("to", Value::str("ana")),
        ]);
        let update = Value::obj([
            ("id", Value::str("2")),
            ("kind", Value::str("update")),
            ("ref", Value::str("1")),
            ("to", Value::str("ana")),
        ]);
        let recs = vec![&decision, &update];
        let open = open_by(&recs, &BTreeSet::from(["ana".to_string()]));
        assert_eq!(open["ana"], vec![("\"1\"".to_string(), 2)]);
        let resolution = Value::obj([
            ("id", Value::str("3")),
            ("kind", Value::str("resolution")),
            ("ref", Value::str("1")),
        ]);
        let recs = vec![&decision, &update, &resolution];
        let open = open_by(&recs, &BTreeSet::from(["ana".to_string()]));
        assert!(open["ana"].is_empty());
    }
}
