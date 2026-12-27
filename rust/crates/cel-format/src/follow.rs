//! What a follow of one mailbox keeps between its looks, and how it finds its
//! place again when the mail moved under it: a prune, a switch, a bring-back.
//!
//! A place is a position in the mail (a byte offset in the file, or a row's
//! sequence number in the store) together with the bytes of the line that ends
//! there. A look that finds the same line ending at the place reads only what
//! came after it. A look that does not (the lines before the place were cut, or
//! the mail was replaced) takes every line that is new: its id is above the
//! `base` the follow began with, and it has not been announced already. Ids are
//! fixed width, so text order and value order agree. The mail that was there when
//! the follow began has ids at or below `base` (an id above the clock, or one that
//! is no number, is kept by name instead), and every message sent since has an id
//! above it, if its writer took the id after the follow began. One writer takes
//! its id before it takes the mailbox lock (`lib/decide.sh`); the contract states
//! that limit. A line a prune moved to the archive is taken from the archive
//! the same way, so a message is announced whether or not a look saw it before
//! it was pruned.

use crate::json;
use std::cmp::Ordering;
use std::collections::HashSet;
use std::io;

/// Compares two ids in time order. A writer's ids are fixed width, where text
/// order is time order; a legacy mailbox can hold ids of other widths, so digit
/// ids compare by value, and any other pair as text.
pub fn id_cmp(a: &str, b: &str) -> Ordering {
    if digits(a) && digits(b) {
        (a.len(), a).cmp(&(b.len(), b))
    } else {
        a.cmp(b)
    }
}

fn digits(id: &str) -> bool {
    !id.is_empty() && id.bytes().all(|c| c.is_ascii_digit())
}

/// Whether an id is a moment, as every writer of today mints one: 19 digits, the
/// nanoseconds since 1970. Two of them compare as text.
fn is_moment(id: &str) -> bool {
    id.len() == 19 && digits(id)
}

/// The id a message sent now would have.
pub fn id_now() -> String {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default();
    format!("{:019}", now.as_nanos())
}

/// A complete line: the position the mail continues at after it, and its bytes
/// without the newline.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Line {
    pub next: u64,
    pub raw: Vec<u8>,
}

/// Where a follow's mail continues, and the line that ends there. The start of
/// the mail is `at` 0 with `last` empty.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Place {
    pub at: u64,
    pub last: Vec<u8>,
}

/// The `id` of a record, when the line is a record with one.
pub fn id_of(raw: &[u8]) -> Option<String> {
    json::parse_object(&String::from_utf8_lossy(raw))?
        .get_str("id")
        .map(str::to_string)
}

/// The place after the last of `lines`, or the start of the mail for none.
pub fn end_of(lines: &[Line]) -> Place {
    match lines.last() {
        Some(l) => Place {
            at: l.next,
            last: l.raw.clone(),
        },
        None => Place {
            at: 0,
            last: Vec::new(),
        },
    }
}

/// The complete lines of `buf`, which starts at position `base`. A last line
/// without its newline is not one.
pub fn complete(buf: &[u8], base: u64) -> Vec<Line> {
    let mut out = Vec::new();
    let mut start = 0;
    while let Some(i) = buf[start..].iter().position(|&b| b == b'\n') {
        out.push(Line {
            next: base + (start + i + 1) as u64,
            raw: buf[start..start + i].to_vec(),
        });
        start += i + 1;
    }
    out
}

/// `a` and `b` as one list in id order, each id once: a line pruned while a
/// look was reading can be in both, and is kept once. Lines without an id come
/// first. The archive lists its lines in the order they were pruned, which is
/// not always the order they were sent, so every list is put in id order here.
pub fn merge(a: Vec<Line>, b: Vec<Line>) -> Vec<Line> {
    let mut all: Vec<(Option<String>, Line)> =
        a.into_iter().chain(b).map(|l| (id_of(&l.raw), l)).collect();
    all.sort_by(|x, y| match (&x.0, &y.0) {
        (Some(a), Some(b)) => id_cmp(a, b),
        (a, b) => a.is_some().cmp(&b.is_some()),
    });
    let mut out: Vec<Line> = Vec::with_capacity(all.len());
    let mut last_id: Option<String> = None;
    for (id, l) in all {
        if id.is_some() && last_id == id {
            continue;
        }
        last_id = id;
        out.push(l);
    }
    out
}

/// Where a follow stands: its place in the mail, the ids the mail held when the
/// follow began, and the ids it has announced since. `place` None means the
/// place is not known, and the next look takes every new line.
#[derive(Clone, Debug, Default)]
pub struct Track {
    pub place: Option<Place>,
    /// The highest id up to that moment the mail and its archive held when the
    /// follow began. A line at or below it is old; a line above it was sent since.
    pub base: String,
    /// The other ids they held then: above the clock, or no number. They are old as
    /// well, by name: as `base`, one would hide all the mail sent after it.
    odd: HashSet<String>,
    /// Every id announced since the follow began.
    pub seen: HashSet<String>,
    /// Set until the first look (see [`Track::begin_at`]): what was sent from
    /// then to now is new as well, though the follow found it there.
    pub since: Option<String>,
}

/// What a look takes, and where the follow continues once it has been announced.
pub struct Taken {
    pub lines: Vec<Line>,
    pub place: Place,
    /// Whether the place did not hold, and the mail was taken from every new line.
    pub resynced: bool,
}

impl Track {
    /// Begins at the end of the mail as it is now. Every id in `mail` and in
    /// `archive` is old. `archive` comes with its unfinished last line (see
    /// [`lines_with_last`]): a prune wrote that line whole, so it is old mail even
    /// before its newline. `mail` comes whole only: a line with no newline is not a
    /// sent message, so its id is not old; once its newline comes, it is new.
    pub fn begin(&mut self, mail: &[Line], archive: &[Line]) {
        let now = id_now();
        self.base.clear();
        self.odd.clear();
        for id in mail.iter().chain(archive).filter_map(|l| id_of(&l.raw)) {
            if !digits(&id) || id_cmp(&id, &now) == Ordering::Greater {
                self.odd.insert(id);
            } else if id_cmp(&id, &self.base) == Ordering::Greater {
                self.base = id;
            }
        }
        self.place = Some(end_of(mail));
        self.seen.clear();
        self.since = None;
    }

    /// The lines of `lines` that are new: sent since the follow began, and not
    /// announced already. A line with no id is never new. In id order.
    pub fn fresh(&self, lines: Vec<Line>) -> Vec<Line> {
        let window = self.since.as_ref().map(|from| (from.clone(), id_now()));
        let sent_since = |id: &str| {
            window.as_ref().is_some_and(|(from, now)| {
                is_moment(id) && from.as_str() < id && id <= now.as_str()
            })
        };
        let kept = lines
            .into_iter()
            .filter(|l| {
                id_of(&l.raw).is_some_and(|id| {
                    let above = id_cmp(&id, &self.base) == Ordering::Greater;
                    (above && !self.odd.contains(&id) || sent_since(&id))
                        && !self.seen.contains(&id)
                })
            })
            .collect();
        merge(kept, Vec::new())
    }

    /// Takes the mail after the place: `after` gives the lines after it when the
    /// line before it is still the one the place names (None when it is not), and
    /// `all` gives every line of the mail now, for when it is not.
    pub fn take(
        &self,
        after: impl FnOnce(&Place) -> io::Result<Option<Vec<Line>>>,
        all: impl FnOnce() -> io::Result<Vec<Line>>,
    ) -> io::Result<Taken> {
        if let Some(p) = &self.place {
            if let Some(lines) = after(p)? {
                let place = match lines.last() {
                    Some(l) => Place {
                        at: l.next,
                        last: l.raw.clone(),
                    },
                    None => p.clone(),
                };
                return Ok(Taken {
                    lines,
                    place,
                    resynced: false,
                });
            }
        }
        let all = all()?;
        let place = end_of(&all);
        Ok(Taken {
            lines: self.fresh(all),
            place,
            resynced: true,
        })
    }

    /// Begins as of the moment `id`, before the follow first read the mail: what
    /// was sent from then on is new, though the follow found it there. The place is
    /// dropped, so the first look reads the whole mail to find those lines. An id
    /// that is no moment, or one still to come, stays as old as `base` says: a
    /// watch begins at every install, and must not tell old mail each time.
    pub fn begin_at(&mut self, id: &str) {
        self.since = Some(id.to_string());
        self.place = None;
    }

    /// Whether a line with this line's id was announced, or taken as new, since
    /// the follow began.
    pub fn knows(&self, raw: &[u8]) -> bool {
        id_of(raw).is_some_and(|id| self.seen.contains(&id))
    }

    /// Records lines the watch announced from outside the follow: what was unread
    /// when the follow lost its place.
    pub fn announce(&mut self, raws: &[Vec<u8>]) {
        for raw in raws {
            if let Some(id) = id_of(raw) {
                self.seen.insert(id);
            }
        }
    }

    /// Records that `lines` were announced: a look is done.
    pub fn note(&mut self, lines: &[Line]) {
        self.since = None;
        for l in lines {
            if let Some(id) = id_of(&l.raw) {
                self.seen.insert(id);
            }
        }
    }
}

/// The lines of a file of length `len` after `p`, when the line before `p` is
/// still the one `p` names (None when it is not, or the file is shorter than `p`).
pub fn file_after(f: &std::fs::File, len: u64, p: &Place) -> io::Result<Option<Vec<Line>>> {
    use std::os::unix::fs::FileExt;
    if p.at > len {
        return Ok(None);
    }
    let n = p.last.len();
    if p.at != 0 {
        if p.at < n as u64 + 1 {
            return Ok(None);
        }
        let mut w = vec![0u8; n + 1];
        f.read_exact_at(&mut w, p.at - n as u64 - 1)?;
        if w[n] != b'\n' || w[..n] != p.last[..] {
            return Ok(None);
        }
    }
    let mut buf = vec![0u8; (len - p.at) as usize];
    f.read_exact_at(&mut buf, p.at)?;
    Ok(Some(complete(&buf, p.at)))
}

/// The lines of `buf`, which starts at position `base`: its complete lines, and
/// its last line too when that has no newline yet.
pub fn lines_with_last(buf: &[u8], base: u64) -> Vec<Line> {
    let mut out = complete(buf, base);
    let done = out.last().map_or(0, |l| (l.next - base) as usize);
    if done < buf.len() {
        out.push(Line {
            next: base + buf.len() as u64,
            raw: buf[done..].to_vec(),
        });
    }
    out
}

/// The lines of the archive at `p`, its unfinished last line included (see
/// [`lines_with_last`]); none when it is absent.
pub fn read_archive(p: &std::path::Path) -> io::Result<Vec<Line>> {
    read_archive_with(p, |p| std::fs::File::open(p))
}

/// As [`read_archive`], opening the file with `open` (see `mailboxes::OpenFile`).
pub fn read_archive_with(
    p: &std::path::Path,
    open: crate::mailboxes::OpenFile,
) -> io::Result<Vec<Line>> {
    match crate::mailboxes::read_bytes(open, p) {
        Ok(buf) => Ok(lines_with_last(&buf, 0)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e),
    }
}

/// Every complete line of a file of length `len`.
pub fn file_all(f: &std::fs::File, len: u64) -> io::Result<Vec<Line>> {
    use std::os::unix::fs::FileExt;
    let mut buf = vec![0u8; len as usize];
    f.read_exact_at(&mut buf, 0)?;
    Ok(complete(&buf, 0))
}

/// A file's state as a look compares it: a look that finds the same state again
/// has nothing new to read. None when it is absent.
pub fn file_mark(p: &std::path::Path) -> Option<String> {
    use std::os::unix::fs::MetadataExt;
    let m = std::fs::metadata(p).ok()?;
    Some(format!(
        "{}:{}:{}:{}:{}:{}",
        m.ino(),
        m.len(),
        m.mtime(),
        m.mtime_nsec(),
        m.ctime(),
        m.ctime_nsec()
    ))
}

/// The lines of the file at `p` (empty when it is absent), each complete.
pub fn read_lines(p: &std::path::Path) -> io::Result<Vec<Line>> {
    read_lines_with(p, |p| std::fs::File::open(p))
}

/// As [`read_lines`], opening the file with `open` (see `mailboxes::OpenFile`).
pub fn read_lines_with(
    p: &std::path::Path,
    open: crate::mailboxes::OpenFile,
) -> io::Result<Vec<Line>> {
    match open(p) {
        Ok(f) => {
            let len = f.metadata()?.len();
            file_all(&f, len)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines_of(text: &str) -> Vec<Line> {
        complete(text.as_bytes(), 0)
    }

    #[test]
    fn complete_lines_end_at_their_newline_and_no_partial_one_is_taken() {
        let l = lines_of("{\"id\":\"1\"}\n{\"id\":\"2\"}\n{\"id\":\"3\"");
        assert_eq!(l.len(), 2);
        assert_eq!(l[1].next, 22);
        assert_eq!(id_of(&l[1].raw).as_deref(), Some("2"));
    }

    #[test]
    fn ids_of_different_widths_compare_by_value() {
        assert_eq!(id_cmp("900", "1200"), Ordering::Less);
        assert_eq!(id_cmp("3001", "900"), Ordering::Greater);
        assert_eq!(
            id_cmp("1700000000000000000", "1700000000000000001"),
            Ordering::Less
        );
    }

    #[test]
    fn fresh_keeps_only_ids_sent_since_the_begin_and_not_yet_announced() {
        let old = lines_of("{\"id\":\"1\"}\n{\"id\":\"2\"}\nnull\n");
        let mut t = Track::default();
        t.begin(&old, &[]);
        let now = lines_of("{\"id\":\"2\"}\n{\"id\":\"3\"}\n{\"id\":\"4\"}\n");
        let got = t.fresh(now.clone());
        assert_eq!(got.len(), 2);
        t.note(&got[..1]);
        let got = t.fresh(now);
        assert_eq!(got.len(), 1, "the one announced is not new again");
        assert_eq!(id_of(&got[0].raw).as_deref(), Some("4"));
    }

    #[test]
    fn merge_puts_archive_and_mail_in_id_order_and_keeps_one_of_each_id() {
        let a = lines_of("{\"id\":\"7\"}\n{\"id\":\"6\"}\n");
        let b = lines_of("{\"id\":\"6\"}\n{\"id\":\"8\"}\n");
        let ids: Vec<String> = merge(a, b).iter().map(|l| id_of(&l.raw).unwrap()).collect();
        assert_eq!(ids, ["6", "7", "8"]);
    }

    #[test]
    fn a_track_whose_place_is_gone_takes_the_new_lines_only() {
        let old = lines_of("{\"id\":\"1\"}\n{\"id\":\"2\"}\n");
        let mut t = Track::default();
        t.begin(&old, &[]);
        // the place is gone: the mail is now one older line and one new one
        t.place = Some(Place {
            at: 999,
            last: b"gone".to_vec(),
        });
        let now = lines_of("{\"id\":\"2\"}\n{\"id\":\"3\"}\n");
        let taken = t.take(|_| Ok(None), || Ok(now.clone())).unwrap();
        assert!(taken.resynced);
        assert_eq!(taken.lines.len(), 1);
        assert_eq!(id_of(&taken.lines[0].raw).as_deref(), Some("3"));
    }

    #[test]
    fn a_lost_place_announces_each_unread_message_once_and_never_half_one() {
        let old = lines_of("{\"id\":\"1\"}\n{\"id\":\"2\"}\n");
        let mut t = Track::default();
        t.begin(&old, &[]);
        t.place = Some(Place {
            at: 999,
            last: b"gone".to_vec(),
        });
        // Two unread messages, and a third still half written.
        let now = lines_of("{\"id\":\"2\"}\n{\"id\":\"3\"}\n{\"id\":\"4\"}\n{\"id\":\"5\"");
        let first = t.take(|_| Ok(None), || Ok(now.clone())).unwrap();
        let ids: Vec<String> = first.lines.iter().filter_map(|l| id_of(&l.raw)).collect();
        assert_eq!(ids, ["3", "4"], "the unread messages, not the half one");
        t.note(&first.lines);
        // The third message is complete now; only it is new.
        let later = lines_of("{\"id\":\"2\"}\n{\"id\":\"3\"}\n{\"id\":\"4\"}\n{\"id\":\"5\"}\n");
        let second = t.take(|_| Ok(None), || Ok(later.clone())).unwrap();
        let ids: Vec<String> = second.lines.iter().filter_map(|l| id_of(&l.raw)).collect();
        assert_eq!(ids, ["5"], "only the message not yet announced");
        t.note(&second.lines);
        let third = t.take(|_| Ok(None), || Ok(later.clone())).unwrap();
        assert!(third.lines.is_empty(), "nothing is announced twice");
    }
}
