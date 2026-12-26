//! Growing system logs (b253): how fast the syslog file and the systemd
//! journal grow, and which program writes most of their newest lines.
//!
//! The controller samples each log's size on every full monitor pass and keeps
//! the samples for three days. A log that grew more than [`DAILY_LIMIT`] over
//! the last day is named with its main writer, read from the END of the log
//! only (at most [`SAMPLE_BYTES`], or the newest [`JOURNAL_LINES`] of the
//! journal). Only program names and their shares leave this module; no line
//! text does.

use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::Path;

use crate::controller::GIB;
use crate::files::{display, oserr};

/// More than this many bytes in a day makes a log a growing log (2 GiB).
pub const DAILY_LIMIT: i64 = 2 * GIB;
pub const DAY: i64 = 86_400;
/// A rate needs real growth between the samples (512 MiB) or six hours of history.
pub const MIN_GROWTH: i64 = 512 << 20;
pub const HISTORY: i64 = 6 * 3600;
/// Samples older than this are dropped.
pub const KEEP: i64 = 3 * DAY;
/// The newest bytes of the syslog file read to name its writer.
pub const SAMPLE_BYTES: u64 = 4 << 20;
/// The newest journal lines read to name its writer.
pub const JOURNAL_LINES: &str = "300";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Sample {
    pub t: i64,
    pub size: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Growth {
    /// Bytes added between the baseline and the newest sample.
    pub bytes: i64,
    /// Seconds between the baseline and the newest sample.
    pub span: i64,
    /// `bytes` scaled to a day.
    pub per_day: i64,
}

/// The growth over the last day. A drop in size (a rotation or a truncation)
/// makes the sample after it the baseline. `None` until the baseline is at
/// least [`MIN_SPAN`] seconds older than the newest sample.
pub fn growth(samples: &[Sample], now: i64) -> Option<Growth> {
    let cut = now - DAY;
    let start = samples.iter().rposition(|s| s.t <= cut).unwrap_or(0);
    let mut base = start;
    for k in start + 1..samples.len() {
        if samples[k].size < samples[k - 1].size {
            base = k;
        }
    }
    let first = *samples.get(base)?;
    let last = *samples.last()?;
    let span = last.t - first.t;
    let bytes = last.size - first.size;
    if span <= 0 || (bytes < MIN_GROWTH && span < HISTORY) {
        return None;
    }
    let per_day = (i128::from(bytes) * i128::from(DAY) / i128::from(span)) as i64;
    Some(Growth {
        bytes,
        span,
        per_day,
    })
}

/// The program that wrote most of a sample's lines.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Writer {
    pub program: String,
    /// Lines the program wrote in the sample.
    pub count: u64,
    /// Lines with a program name in the sample.
    pub lines: u64,
}

/// Reads the sample as syslog or `journalctl -o short-iso` lines: the third
/// field of each is `program[pid]:`. Lines without a plain program name are
/// not counted. Ties go to the name sorted first.
pub fn main_writer(text: &str) -> Option<Writer> {
    let mut counts: BTreeMap<&str, u64> = BTreeMap::new();
    let mut lines = 0u64;
    for line in text.lines() {
        // Continuation lines of a message are indented: never a program line.
        if line.starts_with(char::is_whitespace) {
            continue;
        }
        let mut fields = line.split_whitespace();
        let (Some(_when), Some(_host), Some(tag)) = (fields.next(), fields.next(), fields.next())
        else {
            continue;
        };
        if !tag.ends_with(':') {
            continue;
        }
        let name = tag.split('[').next().unwrap_or("").trim_end_matches(':');
        if name.is_empty()
            || !name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'/' | b'@'))
        {
            continue;
        }
        *counts.entry(name).or_default() += 1;
        lines += 1;
    }
    let (program, count) = counts
        .into_iter()
        .max_by(|a, b| a.1.cmp(&b.1).then_with(|| b.0.cmp(a.0)))?;
    Some(Writer {
        program: program.to_string(),
        count,
        lines,
    })
}

/// The bytes the journal occupies: the journal files directly under each
/// machine-id folder of `dir` (two levels, never a traversal). `None` when
/// there is no persistent journal (the folder or its files are absent); an
/// error only for a read that really fails.
pub fn journal_bytes(dir: &Path) -> Result<Option<i64>, String> {
    let mut total = 0i64;
    let mut files = 0u32;
    let entries = match fs::read_dir(dir) {
        Ok(e) => e,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(oserr(&e, &display(dir))),
    };
    for entry in entries {
        let entry = entry.map_err(|e| oserr(&e, &display(dir)))?;
        let folder = entry.path();
        if !entry
            .file_type()
            .map_err(|e| oserr(&e, &display(&folder)))?
            .is_dir()
        {
            continue;
        }
        for f in fs::read_dir(&folder).map_err(|e| oserr(&e, &display(&folder)))? {
            let f = f.map_err(|e| oserr(&e, &display(&folder)))?;
            if !f.file_name().to_string_lossy().contains(".journal") {
                continue;
            }
            let len = f
                .metadata()
                .map_err(|e| oserr(&e, &display(&f.path())))?
                .len();
            total = total.saturating_add(len as i64);
            files += 1;
        }
    }
    if files == 0 {
        return Ok(None);
    }
    Ok(Some(total))
}

/// The size of a syslog file: `None` when there is no such file, an error only
/// for a read that really fails.
pub fn file_bytes(path: &Path) -> Result<Option<i64>, String> {
    match fs::metadata(path) {
        Ok(m) => Ok(Some(m.len() as i64)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(oserr(&e, &display(path))),
    }
}

/// One sentence for the owner's Home and the disk warning: the log, its growth
/// per day and its main writer, or that its writer is unknown.
pub fn note(name: &str, g: Growth, writer: &Result<Writer, String>) -> String {
    let gib = |b: i64| b as f64 / GIB as f64;
    let head = format!(
        "{name} grew {:.1} GiB in the last {:.0} hours (about {:.1} GiB a day)",
        gib(g.bytes),
        g.span as f64 / 3600.0,
        gib(g.per_day)
    );
    match writer {
        Ok(w) => format!(
            "{head}; its main writer is {} ({:.0}% of its newest {} lines, program names only).",
            w.program,
            100.0 * w.count as f64 / w.lines as f64,
            w.lines
        ),
        Err(why) => format!("{head}, but its writer is unknown: {why}."),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(t: i64, size: i64) -> Sample {
        Sample { t, size }
    }

    #[test]
    fn a_day_of_samples_gives_the_day_rate() {
        let now = 10 * DAY;
        let s = [
            at(now - DAY, 0),
            at(now - DAY / 2, 5 * GIB),
            at(now, 10 * GIB),
        ];
        let g = growth(&s, now).expect("a rate");
        assert_eq!(g.bytes, 10 * GIB);
        assert_eq!(g.span, DAY);
        assert_eq!(g.per_day, 10 * GIB);
    }

    #[test]
    fn a_rotation_resets_the_baseline() {
        let now = 10 * DAY;
        // Ten gigabytes before a truncation, then a small amount after it.
        let s = [
            at(now - DAY, 0),
            at(now - DAY / 2, 10 * GIB),
            at(now - 2 * 3600, 100),
            at(now, 100 + 3 * GIB / 2),
        ];
        let g = growth(&s, now).expect("a rate after the reset");
        assert_eq!(g.bytes, 3 * GIB / 2);
        assert_eq!(g.span, 2 * 3600);
        assert!(g.per_day > DAILY_LIMIT, "{g:?}");
    }

    #[test]
    fn too_little_history_gives_no_rate() {
        let now = 10 * DAY;
        assert_eq!(growth(&[at(now - 600, 0), at(now, 90 << 20)], now), None);
        assert_eq!(growth(&[], now), None);
    }

    #[test]
    fn a_short_burst_under_512_mib_is_not_a_day_rate() {
        // 90 MiB in an hour would scale to over 2 GiB a day; it is not named.
        let now = 10 * DAY;
        assert_eq!(growth(&[at(now - 3600, 0), at(now, 90 << 20)], now), None);
    }

    #[test]
    fn six_hours_of_history_gives_a_rate_even_when_small() {
        let now = 10 * DAY;
        let g = growth(&[at(now - 6 * 3600, 0), at(now, 90 << 20)], now).expect("a rate");
        assert_eq!(g.span, 6 * 3600);
        assert!(g.per_day < DAILY_LIMIT, "{g:?}");
    }

    #[test]
    fn half_a_gib_between_samples_is_real_growth() {
        let now = 10 * DAY;
        let g = growth(&[at(now - 3600, 0), at(now, 512 << 20)], now).expect("a rate");
        assert_eq!(g.bytes, 512 << 20);
        assert!(g.per_day > DAILY_LIMIT, "{g:?}");
    }

    #[test]
    fn the_writer_is_the_program_with_most_lines() {
        let text = "2026-12-23T19:33:56+11:00 dev rex[630002]: a\n\
                    2026-12-23T19:33:56+11:00 dev rex[630002]: b\n\
                    2026-12-23T19:33:57+11:00 dev systemd[1]: c\n\
                    2026-12-23T19:33:57+11:00 dev [630002]: not a program\n\
                    19:33:27\n";
        let w = main_writer(text).expect("a writer");
        assert_eq!(w.program, "rex");
        assert_eq!(w.count, 2);
        assert_eq!(w.lines, 3);
        assert_eq!(main_writer("short line\n"), None);
    }

    #[test]
    fn a_message_word_on_an_indented_line_is_not_a_program() {
        // journalctl -o short-iso indents the continuation lines of a message;
        // a word of the message must not be counted as a program.
        let text = "2026-12-23T19:33:56+11:00 dev rex[630002]: started\n\
                    \x20\x20\x20\x20private-word[1]: hunter2\n\
                    2026-12-23T19:33:57+11:00 dev rex[630002]: ok\n";
        let w = main_writer(text).expect("a writer");
        assert_eq!(w.program, "rex");
        assert_eq!(w.lines, 2, "the indented line is not counted");
    }

    #[test]
    fn a_third_field_without_a_colon_is_not_a_tag() {
        let text = "2026-12-23T19:33:56+11:00 dev notatag word\n\
                    2026-12-23T19:33:57+11:00 dev rex[1]: ok\n";
        let w = main_writer(text).expect("a writer");
        assert_eq!(w.program, "rex");
        assert_eq!(w.lines, 1);
    }

    #[test]
    fn a_tie_names_the_program_sorted_first() {
        let text = "t h zed: x\nt h abc: y\n";
        assert_eq!(main_writer(text).unwrap().program, "abc");
    }
}
