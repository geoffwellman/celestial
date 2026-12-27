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

use crate::db;
use crate::mailboxes::cursor_places;
use cel_format::cursor::{coord, Cursor};
use cel_format::json::Value;
use cel_format::mailboxes::Mailboxes;
use rusqlite::Connection;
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

/// The readers of a workspace: every cursor with its place (None: no place), and every
/// recipient without one.
fn readers(cursors: Vec<(String, Option<Cursor>)>, recipients: &BTreeSet<String>) -> Vec<Reader> {
    let mut out: Vec<Reader> = cursors
        .into_iter()
        .map(|(name, cur)| {
            let who = coord(&name).map_or_else(|| name.clone(), |(r, _)| r);
            (name, who, cur)
        })
        .collect();
    for r in recipients {
        if !out.iter().any(|(k, _, _)| k == r) {
            out.push((r.clone(), r.clone(), None));
        }
    }
    out
}

/// The mail each reader can have unread, by whom it is addressed to: the id
/// and its place in the mailbox. Made once, since a box has over a thousand
/// readers and each looks only at its own and at `all`'s.
#[derive(Default)]
struct Addressed(BTreeMap<String, Vec<(usize, Value)>>);

impl Addressed {
    fn add(&mut self, at: usize, to: &str, id: &Value) {
        let mine = match self.0.get_mut(to) {
            Some(m) => m,
            None => self.0.entry(to.to_string()).or_default(),
        };
        mine.push((at, id.clone()));
    }

    fn unread(&self, readers: &[Reader]) -> BTreeMap<String, Vec<String>> {
        readers
            .iter()
            .map(|(key, who, cur)| {
                let everyone = (who != "all").then_some("all");
                let mut ids: Vec<&(usize, Value)> = std::iter::once(who.as_str())
                    .chain(everyone)
                    .filter_map(|to| self.0.get(to))
                    .flatten()
                    .filter(|(_, id)| cur.as_ref().is_none_or(|c| c.unread(id)))
                    .collect();
                ids.sort_unstable_by_key(|(at, _)| *at);
                (
                    key.clone(),
                    ids.iter().map(|(_, id)| id.compact()).collect(),
                )
            })
            .collect()
    }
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
    // The open items once, then each recipient's of them.
    let open: Vec<(&str, String, u64)> = recs
        .iter()
        .filter(|v| matches!(v.get_str("kind"), Some("decision" | "blocked")))
        .filter_map(|v| Some((v.get_str("to")?, v.get("id")?.compact())))
        .filter(|(_, id)| !resolved.contains(id))
        .map(|(to, id)| {
            let n = 1 + updates.get(&id).copied().unwrap_or(0);
            (to, id, n)
        })
        .collect();
    recipients
        .iter()
        .map(|who| {
            let items = open
                .iter()
                .filter(|(to, _, _)| to == who || *to == "all")
                .map(|(_, id, n)| (id.clone(), *n))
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
    let mut cursors = Vec::new();
    for name in mb.cursors(ws)? {
        let cur = mb.cursor_named(ws, &name)?;
        cursors.push((name, cur));
    }
    let mut recipients: BTreeSet<String> = recs
        .iter()
        .filter_map(|v| v.get_str("to"))
        .filter(|t| *t != "all" && !t.is_empty())
        .map(str::to_string)
        .collect();
    recipients.extend(
        cursors
            .iter()
            .filter_map(|(name, _)| coord(name).map(|(r, _)| r)),
    );
    let rs = readers(cursors, &recipients);
    let mut mail = Addressed::default();
    for (at, v) in recs.iter().enumerate() {
        if let (true, Some(to), Some(id)) = (
            v.get_str("kind") != Some("resolution"),
            v.get_str("to"),
            v.get("id"),
        ) {
            mail.add(at, to, id);
        }
    }
    Ok(Meaning {
        unread: mail.unread(&rs),
        open: open_by(&recs, &recipients),
    })
}

/// The meaning of `ws` as the store reads it: the candidates come from the
/// store's own indexed columns, the rest by the same rules.
pub fn of_store(c: &Connection) -> io::Result<Meaning> {
    if !db::mailbox_exists(c)? {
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
    let every = parse("SELECT raw FROM mail WHERE rec = 1 ORDER BY seq", &[])?;
    let cursors: Vec<(String, Option<Cursor>)> = cursor_places(c)?
        .into_iter()
        .map(|(name, place)| (name, Some(place)))
        .collect();
    let mut recipients: BTreeSet<String> = {
        let mut st = c
            .prepare("SELECT DISTINCT to_ FROM mail WHERE rec = 1 AND to_ IS NOT NULL AND to_ <> 'all' AND to_ <> ''")
            .map_err(io::Error::other)?;
        let set = st
            .query_map([], |r| r.get::<_, String>(0))
            .map_err(io::Error::other)?
            .collect::<rusqlite::Result<BTreeSet<String>>>()
            .map_err(io::Error::other)?;
        set
    };
    recipients.extend(
        cursors
            .iter()
            .filter_map(|(name, _)| coord(name).map(|(r, _)| r)),
    );
    let recs: Vec<&Value> = every.iter().collect();
    let rs = readers(cursors, &recipients);
    // The unread rows: whom each is for and what is no resolution, straight
    // from the store's columns; the cursor then decides, as it does for files.
    let mut mail = Addressed::default();
    {
        let mut st = c
            .prepare(
                "SELECT to_, raw FROM mail WHERE rec = 1 AND to_ IS NOT NULL \
                 AND kind IS NOT 'resolution' ORDER BY seq",
            )
            .map_err(io::Error::other)?;
        let mut rows = st.query([]).map_err(io::Error::other)?;
        let mut at = 0;
        while let Some(r) = rows.next().map_err(io::Error::other)? {
            let to: String = r.get(0).map_err(io::Error::other)?;
            let raw: String = r.get(1).map_err(io::Error::other)?;
            if let Some(id) = db::value_of(&raw).as_ref().and_then(|v| v.get("id")) {
                mail.add(at, &to, id);
            }
            at += 1;
        }
    }
    let unread = mail.unread(&rs);
    // Open items: the decisions and blockers addressed to each recipient.
    let open = open_by(&recs, &recipients);
    Ok(Meaning { unread, open })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Both sides of a verify go through this, so it is checked against
    /// answers written out here and not against itself.
    #[test]
    fn each_reader_sees_its_own_mail_and_everyones_in_order() {
        let mail = [
            ("ana", "1"),
            ("all", "2"),
            ("bo", "3"),
            ("ana", "4"),
            ("all", "2"),
            ("ana", "3"),
        ];
        let mut a = Addressed::default();
        for (at, (to, id)) in mail.iter().enumerate() {
            a.add(at, to, &Value::str(*id));
        }
        let reader = |key: &str, who: &str, cur: Option<&str>| -> Reader {
            (key.into(), who.into(), cur.map(Cursor::parse))
        };
        let got = a.unread(&[
            reader("ana", "ana", None),
            reader("ana.ops", "ana", Some("2")),
            reader("bo", "bo", Some("3")),
            reader("all", "all", None),
            reader("cy", "cy", None),
        ]);
        let ids = |l: &[&str]| l.iter().map(|i| format!("\"{i}\"")).collect::<Vec<_>>();
        assert_eq!(got["ana"], ids(&["1", "2", "4", "2", "3"]));
        assert_eq!(got["ana.ops"], ids(&["4", "3"]));
        assert_eq!(got["bo"], ids(&[]));
        assert_eq!(got["all"], ids(&["2", "2"]));
        assert_eq!(got["cy"], ids(&["2", "2"]));
    }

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
