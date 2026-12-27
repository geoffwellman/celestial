//! A reader's cursor (docs/mailbox-contract.md "Cursors"): line 1 the mark,
//! then the holes (ids below the mark still unread), then `#merged <name>`
//! lines. A plain cursor is the mark alone, with no trailing newline.

use crate::json::Value;
use std::cmp::Ordering;
use std::io;
use std::path::Path;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Cursor {
    pub mark: String,
    pub holes: Vec<String>,
    pub merged: Vec<String>,
}

fn digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

impl Cursor {
    /// Reads the layout. Lines are split on `\n` (bash `mapfile -t`); the
    /// first is the mark whatever it holds, later lines count only when
    /// they are digits or `#merged <name>`.
    pub fn parse(text: &str) -> Cursor {
        let mut lines = text.split('\n');
        let mark = lines.next().unwrap_or("").to_string();
        let mut c = Cursor {
            mark,
            ..Cursor::default()
        };
        let rest: Vec<&str> = lines.collect();
        // a trailing newline ends the last line rather than starting one
        let n = if text.ends_with('\n') && !rest.is_empty() {
            rest.len() - 1
        } else {
            rest.len()
        };
        for l in &rest[..n] {
            if digits(l) {
                c.holes.push(l.to_string());
            } else if let Some(m) = l.strip_prefix("#merged ") {
                c.merged.push(m.to_string());
            }
        }
        c
    }

    /// None when there is no cursor file. An error names the cursor file, not the mailbox
    /// beside it, and says what it means for the reader.
    pub(crate) fn read(
        path: &Path,
        open: crate::mailboxes::OpenFile,
    ) -> io::Result<Option<Cursor>> {
        match crate::mailboxes::read_bytes(open, path) {
            Ok(b) => Ok(Some(Cursor::parse(&String::from_utf8_lossy(&b)))),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(io::Error::new(
                e.kind(),
                format!(
                    "{}: {e} - this reader's place in the mail is not known, so mail it has read may be told again once the file is mended",
                    path.display()
                ),
            )),
        }
    }

    /// Has this reader still not read `id`? Above the mark (ids compare as
    /// strings: they are fixed width), or one of the holes.
    pub fn unread(&self, id: &Value) -> bool {
        id.cmp_str(&self.mark) == Ordering::Greater
            || id
                .as_str()
                .is_some_and(|s| self.holes.iter().any(|h| h == s))
    }

    /// The full layout, every line ending in `\n` (as `migrate` writes it).
    pub fn render(&self) -> String {
        let mut s = format!("{}\n", self.mark);
        for h in &self.holes {
            s.push_str(h);
            s.push('\n');
        }
        for m in &self.merged {
            s.push_str("#merged ");
            s.push_str(m);
            s.push('\n');
        }
        s
    }
}

/// Every cursor consulted must say unread; none at all means unread.
pub fn unread_by_all(cursors: &[Cursor], id: &Value) -> bool {
    cursors.iter().all(|c| c.unread(id))
}

/// A cursor's name, `<recipient>` or `<recipient>.<reader>` (as
/// [`crate::mailboxes::Mailboxes::cursors`] lists them), as coordinates:
/// (recipient, reader or ""). Names never hold a dot; anything else is not
/// a cursor this reads.
pub fn coord(name: &str) -> Option<(String, String)> {
    if name.is_empty() || name.matches('.').count() >= 2 {
        return None;
    }
    let (r, rd) = match name.split_once('.') {
        Some((r, rd)) => (r.to_string(), rd.to_string()),
        None => (name.to_string(), String::new()),
    };
    let rd = if rd == r { String::new() } else { rd };
    Some((r, rd))
}

/// A plain cursor: the mark alone, no newline, written whole.
pub(crate) fn write_plain(path: &Path, mark: &str) -> io::Result<()> {
    if let Some(d) = path.parent() {
        std::fs::create_dir_all(d)?;
    }
    std::fs::write(path, mark)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn id(s: &str) -> Value {
        Value::str(s)
    }

    #[test]
    fn a_plain_mark() {
        let c = Cursor::parse("1700000000000000002");
        assert_eq!(c.mark, "1700000000000000002");
        assert!(c.holes.is_empty());
        assert!(!c.unread(&id("1700000000000000001")));
        assert!(c.unread(&id("1700000000000000003")));
    }

    #[test]
    fn holes_and_merged() {
        let c =
            Cursor::parse("1700000000000000009\n1700000000000000003\nnoise\n#merged old-name\n");
        assert_eq!(c.holes, vec!["1700000000000000003"]);
        assert_eq!(c.merged, vec!["old-name"]);
        assert!(c.unread(&id("1700000000000000003")));
        assert!(!c.unread(&id("1700000000000000004")));
        assert_eq!(
            c.render(),
            "1700000000000000009\n1700000000000000003\n#merged old-name\n"
        );
    }

    #[test]
    fn the_furthest_reader_wins_and_no_cursor_reads_nothing() {
        let a = Cursor::parse("5");
        let b = Cursor::parse("7");
        assert!(unread_by_all(&[], &id("1")));
        assert!(!unread_by_all(&[a.clone(), b.clone()], &id("6")));
        assert!(unread_by_all(&[a, b], &id("8")));
    }

    #[test]
    fn an_empty_mark_has_read_nothing() {
        assert!(Cursor::parse("").unread(&id("1")));
        assert!(!Cursor::parse("").unread(&Value::Null));
    }
}
