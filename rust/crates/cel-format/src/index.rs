//! The unread index (docs/mailbox-contract.md "The unread index"), how
//! [`crate::mailboxes::Files`] answers `unread_index`: per mailbox, the
//! byte offset (`seq`), id and recipient of every record that can be
//! unread, cached under ~/.cache/cel/inbox-index/ and keyed by the file's
//! inode, size and generation (moved by every rewrite in place). A count
//! reads the index, parses only what was appended since, and rebuilds it
//! whenever the file changed any other way.

use crate::json::{self, Value};
use crate::mailbox::{self, Corrupt, Scan};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::{FileExt, MetadataExt};
use std::path::{Path, PathBuf};

/// One record that can be unread: not a resolution, addressed by a string.
#[derive(Clone, Debug, PartialEq)]
pub struct Item {
    pub seq: u64,
    pub id: Value,
    pub to: String,
}

#[derive(Clone, Debug, Default)]
pub struct Index {
    pub items: Vec<Item>,
    pub corrupt: Option<Corrupt>,
}

#[derive(Default)]
struct Saved {
    dev: u64,
    ino: u64,
    size: u64,
    end: u64,
    lines: usize,
    lastlen: u64,
    lasthash: u64,
    /// Moved by every rewrite in place (`mailbox::rewrite_in_place`), read
    /// before the mailbox: whatever the rewrite left, an index taken before
    /// or during it no longer matches.
    generation: u64,
    /// Modification and change times, in nanoseconds: an edit by hand that
    /// keeps the size and the last line still moves them, a clock tick
    /// later at least. A rewrite cel makes is the generation's to catch,
    /// since a coarse clock gives every write in one tick the same times.
    mtime_ns: u64,
    ctime_ns: u64,
    corrupt: Option<Corrupt>,
    items: Vec<Item>,
}

fn fnv(b: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &c in b {
        h ^= c as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn cache_file(path: &Path, ws: &str) -> PathBuf {
    let base = std::env::var("XDG_CACHE_HOME")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| format!("{}/.cache", std::env::var("HOME").unwrap_or_default()));
    PathBuf::from(base).join("cel/inbox-index").join(format!(
        "{ws}.{:016x}.idx",
        fnv(path.as_os_str().as_encoded_bytes())
    ))
}

const MAGIC: &str = "cel-inbox-index 2";

fn render(path: &Path, s: &Saved) -> String {
    let mut o = format!(
        "{MAGIC}\n{}\n{} {} {} {} {} {} {} {} {} {}\n",
        path.display(),
        s.dev,
        s.ino,
        s.size,
        s.end,
        s.lines,
        s.lastlen,
        s.lasthash,
        s.mtime_ns,
        s.ctime_ns,
        s.generation
    );
    match &s.corrupt {
        Some(c) => o.push_str(&format!("corrupt {} {}\n", c.line, json::quote(&c.why))),
        None => o.push_str("corrupt -\n"),
    }
    for it in &s.items {
        o.push_str(&format!(
            "{}\t{}\t{}\n",
            it.seq,
            it.id.compact(),
            json::quote(&it.to)
        ));
    }
    o
}

fn parse_saved(path: &Path, text: &str) -> Option<Saved> {
    let mut l = text.lines();
    if l.next()? != MAGIC || l.next()? != path.to_str()? {
        return None;
    }
    let n: Vec<u64> = l
        .next()?
        .split(' ')
        .map(|x| x.parse().ok())
        .collect::<Option<Vec<u64>>>()?;
    if n.len() != 10 {
        return None;
    }
    let c = l.next()?.strip_prefix("corrupt ")?;
    let corrupt = if c == "-" {
        None
    } else {
        let (line, why) = c.split_once(' ')?;
        Some(Corrupt {
            line: line.parse().ok()?,
            why: json::parse(why).ok()?.interp(),
        })
    };
    let mut items = Vec::new();
    for e in l {
        let mut f = e.splitn(3, '\t');
        items.push(Item {
            seq: f.next()?.parse().ok()?,
            id: json::parse(f.next()?).ok()?,
            to: json::parse(f.next()?).ok()?.as_str()?.to_string(),
        });
    }
    Some(Saved {
        dev: n[0],
        ino: n[1],
        size: n[2],
        end: n[3],
        lines: n[4] as usize,
        lastlen: n[5],
        lasthash: n[6],
        mtime_ns: n[7],
        ctime_ns: n[8],
        generation: n[9],
        corrupt,
        items,
    })
}

fn stamps(st: &std::fs::Metadata) -> (u64, u64) {
    let ns = |s: i64, n: i64| {
        (s as u64)
            .wrapping_mul(1_000_000_000)
            .wrapping_add(n as u64)
    };
    (
        ns(st.mtime(), st.mtime_nsec()),
        ns(st.ctime(), st.ctime_nsec()),
    )
}

fn items_of(scan: &Scan) -> impl Iterator<Item = Item> + '_ {
    scan.entries.iter().filter_map(|e| {
        if e.value.get_str("kind") == Some("resolution") {
            return None;
        }
        Some(Item {
            seq: e.seq,
            id: e.value.get("id").cloned().unwrap_or(Value::Null),
            to: e.value.get_str("to")?.to_string(),
        })
    })
}

/// The last complete line's length and hash: an in-place rewrite moves it.
fn last_line(f: &File, end: u64, prev_end: u64) -> (u64, u64) {
    let len = end - prev_end;
    let mut b = vec![0u8; len as usize];
    let _ = f.read_exact_at(&mut b, prev_end);
    (len, fnv(&b))
}

fn line_start_before(bytes: &[u8], end: usize) -> usize {
    if end == 0 {
        return 0;
    }
    bytes[..end - 1]
        .iter()
        .rposition(|&b| b == b'\n')
        .map_or(0, |i| i + 1)
}

/// The index for `<dir>/<ws>.jsonl`, refreshed; None when there is no
/// mailbox. A torn tail is settled as every lock-free reader settles it.
pub(crate) fn load(
    dir: &Path,
    ws: &str,
    open: crate::mailboxes::OpenFile,
) -> io::Result<Option<Index>> {
    let path = mailbox::mailbox_path(dir, ws);
    // Read BEFORE the mailbox: a rewrite that begins after this moves it, so
    // what this look saves is not trusted once that rewrite has begun. None
    // (a generation that does not read): nothing is trusted or saved.
    let generation = mailbox::generation(dir, ws);
    let mut f = match open(&path) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    let st = f.metadata()?;
    let cache = cache_file(&path, ws);
    let old = std::fs::read_to_string(&cache)
        .ok()
        .and_then(|t| parse_saved(&path, &t))
        .filter(|s| Some(s.generation) == generation)
        .filter(|s| s.dev == st.dev() && s.ino == st.ino() && st.size() >= s.size)
        // the same size must be the same file: an edit by hand moves the times
        .filter(|s| st.size() != s.size || (s.mtime_ns, s.ctime_ns) == stamps(&st))
        .filter(|s| {
            s.lastlen <= s.end && last_line(&f, s.end, s.end - s.lastlen) == (s.lastlen, s.lasthash)
        });

    let (saved, tail_scan) = match old {
        Some(s) if s.size == st.size() => {
            // unchanged: only a torn tail (beyond `end`) may need a look
            if s.corrupt.is_some() {
                (s, None)
            } else {
                let mut tail = vec![0u8; (st.size() - s.end) as usize];
                f.read_exact_at(&mut tail, s.end)?;
                let t = mailbox::scan(&tail, s.end, s.lines + 1);
                (s, Some(t))
            }
        }
        Some(mut s) if s.corrupt.is_none() => {
            // grew: parse only what was appended
            f.seek(SeekFrom::Start(s.end))?;
            let mut more = Vec::new();
            f.read_to_end(&mut more)?;
            let t = mailbox::scan(&more, s.end, s.lines + 1);
            s.items.extend(items_of(&t));
            if t.end > s.end {
                let start = line_start_before(&more, (t.end - s.end) as usize) as u64 + s.end;
                (s.lastlen, s.lasthash) = last_line(&f, t.end, start);
            }
            s.end = t.end;
            s.lines = t.lines;
            s.corrupt = t.corrupt.clone();
            s.size = st.size();
            (s.mtime_ns, s.ctime_ns) = stamps(&st);
            save(&cache, &path, &s);
            (s, Some(t))
        }
        _ => {
            let mut all = Vec::new();
            f.seek(SeekFrom::Start(0))?;
            f.read_to_end(&mut all)?;
            let t = mailbox::scan(&all, 0, 1);
            let start = line_start_before(&all, t.end as usize) as u64;
            let (lastlen, lasthash) = last_line(&f, t.end, start);
            let s = Saved {
                dev: st.dev(),
                ino: st.ino(),
                size: st.size(),
                end: t.end,
                lines: t.lines,
                lastlen,
                lasthash,
                mtime_ns: stamps(&st).0,
                ctime_ns: stamps(&st).1,
                generation: generation.unwrap_or_default(),
                corrupt: t.corrupt.clone(),
                items: items_of(&t).collect(),
            };
            if generation.is_some() {
                save(&cache, &path, &s);
            }
            (s, Some(t))
        }
    };
    let (mut items, mut corrupt) = (saved.items, saved.corrupt);
    if corrupt.is_none() {
        if let Some(mut t) = tail_scan {
            // a last line without its newline: never cached, settled each look
            let before = t.entries.len();
            t.settle_torn(&path, false);
            t.entries.drain(..before);
            items.extend(items_of(&t));
            corrupt = t.corrupt;
        }
    }
    Ok(Some(Index { items, corrupt }))
}

fn save(cache: &Path, path: &Path, s: &Saved) {
    if let Some(d) = cache.parent() {
        if std::fs::create_dir_all(d).is_err() {
            return;
        }
    }
    let tmp = cache.with_extension(format!("idx.{}", std::process::id()));
    if std::fs::write(&tmp, render(path, s)).is_ok() && std::fs::rename(&tmp, cache).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// The record at `offset`: the object on the line starting there.
pub(crate) fn record_at(
    path: &Path,
    offset: u64,
    open: crate::mailboxes::OpenFile,
) -> Option<Value> {
    let f = open(path).ok()?;
    let mut line = Vec::new();
    let mut buf = [0u8; 4096];
    let mut at = offset;
    loop {
        let n = f.read_at(&mut buf, at).ok()?;
        if n == 0 {
            break;
        }
        match buf[..n].iter().position(|&b| b == b'\n') {
            Some(i) => {
                line.extend_from_slice(&buf[..i]);
                break;
            }
            None => line.extend_from_slice(&buf[..n]),
        }
        at += n as u64;
    }
    mailbox::parse_line(&line).ok().flatten()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// One cache root for every test in this process (the variable is global).
    fn cache_root() {
        std::env::set_var(
            "XDG_CACHE_HOME",
            std::env::temp_dir().join(format!("cel-index-cache-{}", std::process::id())),
        );
    }

    fn mailbox_dir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("cel-index-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        cache_root();
        d
    }

    fn append(f: &Path, b: &str) {
        std::fs::OpenOptions::new()
            .append(true)
            .open(f)
            .unwrap()
            .write_all(b.as_bytes())
            .unwrap();
    }

    fn tos(d: &Path) -> Vec<String> {
        load(d, "w", |p| std::fs::File::open(p))
            .unwrap()
            .unwrap()
            .items
            .into_iter()
            .map(|i| i.to)
            .collect()
    }

    /// The index as a coarse clock leaves it when it was taken in the tick
    /// the mailbox last changed in: every write in one tick has the same
    /// modification and change times, so the saved times match the file's.
    fn taken_in_the_same_tick(d: &Path) {
        let path = mailbox::mailbox_path(d, "w");
        let cache = cache_file(&path, "w");
        let (m, c) = stamps(&std::fs::metadata(&path).unwrap());
        let text = std::fs::read_to_string(&cache).unwrap();
        let mut lines: Vec<String> = text.lines().map(str::to_string).collect();
        let mut key: Vec<String> = lines[2].split(' ').map(str::to_string).collect();
        (key[7], key[8]) = (m.to_string(), c.to_string());
        lines[2] = key.join(" ");
        std::fs::write(&cache, lines.join("\n") + "\n").unwrap();
    }

    // Lines of 20, 11 and 9 bytes, so a rewrite can put the old last line
    // back where it was: [x][y] becomes [y][9 bytes][y].
    const X: &str = "{\"id\":\"1\",\"to\":\"x\"}\n";
    const Y: &str = "{\"to\":\"y\"}\n";
    const PAD: &str = "{\"a\":12}\n";

    /// The relay's `ack` up to id 1: X cut from the mailbox, in place.
    fn cut_x(d: &Path) {
        let mb = crate::mailboxes::Files::open(d);
        mb.hold("w").unwrap().rewrite(Y.as_bytes()).unwrap();
    }

    #[test]
    fn a_rewrite_in_the_clock_tick_the_index_was_taken_in_is_not_served_stale() {
        let d = mailbox_dir("tick");
        let f = d.join("w.jsonl");
        std::fs::write(&f, format!("{X}{Y}")).unwrap();
        assert_eq!(tos(&d), ["x", "y"]);
        // a rewrite in place cuts x; two appends restore the size and the
        // last line, all within the tick the index was taken in
        cut_x(&d);
        append(&f, &format!("{PAD}{Y}"));
        assert_eq!(
            std::fs::read_to_string(&f).unwrap().len(),
            X.len() + Y.len()
        );
        taken_in_the_same_tick(&d);
        assert_eq!(
            tos(&d),
            ["y", "y"],
            "the rewrite was served from the stale index"
        );
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_rewrite_then_a_larger_append_is_not_read_as_growth() {
        let d = mailbox_dir("grow");
        let f = d.join("w.jsonl");
        std::fs::write(&f, format!("{X}{Y}")).unwrap();
        assert_eq!(tos(&d), ["x", "y"]);
        // cut x in place, then grow past the old size with the old last
        // line back at its old offset: the only line the growth check reads
        cut_x(&d);
        append(&f, &format!("{PAD}{Y}{{\"id\":\"3\",\"to\":\"z\"}}\n"));
        assert_eq!(
            tos(&d),
            ["y", "y", "z"],
            "a rewrite followed by growth was read as appends only"
        );
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_same_size_edit_by_hand_that_keeps_the_last_line_is_not_served_stale() {
        let d = std::env::temp_dir().join(format!("cel-index-same-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        cache_root();
        let f = d.join("w.jsonl");
        let last = "{\"id\":\"3\",\"to\":\"z\"}\n";
        std::fs::write(&f, format!("{{\"id\":\"1\",\"to\":\"a\"}}\n{last}")).unwrap();
        let i = load(&d, "w", |p| std::fs::File::open(p)).unwrap().unwrap();
        assert_eq!(i.items[0].to, "a");
        // an edit by hand moves no generation, only the times, and those are
        // coarse: the clock moves on before a person's edit lands
        std::thread::sleep(std::time::Duration::from_millis(30));
        std::fs::OpenOptions::new()
            .write(true)
            .open(&f)
            .unwrap()
            .write_all_at(b"{\"id\":\"1\",\"to\":\"b\"}\n", 0)
            .unwrap();
        assert_eq!(
            std::fs::read_to_string(&f).unwrap(),
            format!("{{\"id\":\"1\",\"to\":\"b\"}}\n{last}")
        );
        let i = load(&d, "w", |p| std::fs::File::open(p)).unwrap().unwrap();
        assert_eq!(
            i.items[0].to, "b",
            "a same-size rewrite was served from the stale index"
        );
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn appends_extend_and_rewrites_rebuild() {
        let d = std::env::temp_dir().join(format!("cel-index-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        cache_root();
        let f = d.join("w.jsonl");
        std::fs::write(
            &f,
            "{\"id\":\"1\",\"to\":\"a\"}\n{\"id\":\"2\",\"kind\":\"resolution\",\"to\":\"a\"}\n",
        )
        .unwrap();
        let i = load(&d, "w", |p| std::fs::File::open(p)).unwrap().unwrap();
        assert_eq!(i.items.len(), 1);
        std::fs::OpenOptions::new()
            .append(true)
            .open(&f)
            .unwrap()
            .write_all(b"{\"id\":\"3\",\"to\":\"b\"}\n")
            .unwrap();
        let i = load(&d, "w", |p| std::fs::File::open(p)).unwrap().unwrap();
        assert_eq!(
            i.items.iter().map(|x| x.to.as_str()).collect::<Vec<_>>(),
            ["a", "b"]
        );
        assert_eq!(
            record_at(&f, i.items[1].seq, |p| File::open(p))
                .unwrap()
                .get_str("id"),
            Some("3")
        );
        // an in-place rewrite that grows the file moves the last line
        std::fs::OpenOptions::new()
            .write(true)
            .open(&f)
            .unwrap()
            .write_all_at(b"{\"id\":\"1\",\"to\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}\n{\"id\":\"3\",\"to\":\"b\"}\n{\"id\":\"4\",\"to\":\"c\"}\n", 0)
            .unwrap();
        let i = load(&d, "w", |p| std::fs::File::open(p)).unwrap().unwrap();
        assert_eq!(
            i.items.iter().map(|x| x.to.as_str()).collect::<Vec<_>>(),
            ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "b", "c"]
        );
        // a torn tail with the lock free is corrupt; the items before it stand
        std::fs::OpenOptions::new()
            .append(true)
            .open(&f)
            .unwrap()
            .write_all(b"{\"id\":\"9")
            .unwrap();
        let i = load(&d, "w", |p| std::fs::File::open(p)).unwrap().unwrap();
        assert_eq!(i.corrupt.unwrap().line, 4);
        assert_eq!(i.items.len(), 3);
        std::fs::remove_dir_all(d).unwrap();
    }
}
