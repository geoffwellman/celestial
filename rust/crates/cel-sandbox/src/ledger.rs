//! THE SPEND LEDGER FORMAT: `spend.jsonl`, one JSON object per line,
//! append-only, each append under `flock(2)` on the file itself. A row is a
//! charge (a delta, never a running total):
//!
//! `{"ts":…,"month":"YYYY-MM","sandbox":…,"owner":…,"provider":…,"kind":"compute"|"model","usd":…,"tokens":…,"requests":…,"secs":…}`
//!
//! `secs`, on a compute charge, is the running time it is for, by the same
//! meter as its USD (the charge over the provider's rate): the seconds up to
//! its `ts`. 0 when the provider's time is not metered, and on a charge
//! booked before charges carried it.
//!
//! `run`, on a row `cel box offload` booked, is that run: where it ran
//! (`sandbox` or `here`), why, what (the program alone, never its
//! arguments), the repo, the commit, its exit code and how long it took
//! (`took`, seconds). A sandbox run's row is its compute charge (kind
//! `compute`); a run kept here is kind `offload`, sandbox `-`, USD 0.
//!
//! `owner` is the payer: for a run's compute charge the agent that ran the
//! command (and `workspace` its own), for a charge between runs (idle time, a
//! stop's tail) the sandbox's owner. The sandbox's maker is not the payer of
//! another run's compute.
//!
//! A torn last line (a writer that died mid-append) is skipped as unfinished.

use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::Write;

use crate::{paths, util, Result};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Entry {
    pub ts: u64,
    pub month: String,
    pub sandbox: String,
    pub owner: String,
    pub provider: String,
    pub kind: String,
    pub usd: f64,
    #[serde(default)]
    pub tokens: u64,
    #[serde(default)]
    pub requests: u64,
    #[serde(default)]
    pub secs: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run: Option<Run>,
    /// The workspace the charge was made in, where its owner's spend notice
    /// goes: the runner's, for a run's charge. Absent on rows booked before
    /// it, and for a charge the box's own shell made.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
    /// On a compute charge whose time came partly from a gap (see meter.rs),
    /// the part of `usd` that was measured; `usd` is then the highest the
    /// charge can be. Absent: wholly measured.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub measured_usd: Option<f64>,
}

/// One `cel box offload` run (lib/offload.sh, offload.rs).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Run {
    /// `sandbox` or `here`.
    #[serde(rename = "where")]
    pub place: String,
    /// The deciding reason, as `cel box offload` said it.
    pub why: String,
    /// The program alone (`cargo`); never its arguments.
    pub what: String,
    pub repo: String,
    #[serde(default)]
    pub commit: String,
    /// Its exit code; -1 when it ran but no code came back.
    pub exit: i64,
    /// Seconds the command ran in the sandbox, from its start there (not
    /// the wait for another run of the repo).
    #[serde(default)]
    pub took: u64,
    /// Seconds making or resuming the sandbox took (0 when it was warm), and
    /// shipping the commit, and waiting for another run of the repo to end.
    /// Absent on rows booked before they were kept.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub make_secs: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ship_secs: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wait_secs: Option<u64>,
}

impl Entry {
    pub fn new(sandbox: &str, owner: &str, provider: &str, kind: &str, usd: f64) -> Self {
        let ts = util::now();
        Entry {
            ts,
            month: util::month_of(ts),
            sandbox: sandbox.into(),
            owner: owner.into(),
            provider: provider.into(),
            kind: kind.into(),
            usd,
            tokens: 0,
            requests: 0,
            secs: 0,
            run: None,
            workspace: None,
            measured_usd: None,
        }
    }

    /// The measured part of this row's USD: all of it, unless it is marked.
    pub fn measured(&self) -> f64 {
        self.measured_usd.unwrap_or(self.usd)
    }
}

/// What a cumulative reading adds to what is booked, both at least 0: the
/// highest, and its measured part (never above the highest).
pub fn delta(cumulative: f64, measured: f64, booked: f64, booked_measured: f64) -> (f64, f64) {
    let d = (cumulative - booked).max(0.0);
    (d, (measured - booked_measured).max(0.0).min(d))
}

/// The totals of the compute rows `keep` selects: the highest and the measured part.
fn sum_compute(keep: impl Fn(&Entry) -> bool) -> Result<(f64, f64)> {
    Ok(read_all()?
        .iter()
        .filter(|e| e.kind == "compute" && keep(e))
        .fold((0.0, 0.0), |(u, m), e| (u + e.usd, m + e.measured())))
}

/// The compute charged for one sandbox so far: its highest and its measured part.
pub fn compute_totals(sandbox: &str) -> Result<(f64, f64)> {
    sum_compute(|e| e.sandbox == sandbox)
}

/// The charges of one month: its highest and its measured part (every kind).
pub fn month_totals(month: &str) -> Result<(f64, f64)> {
    Ok(read_all()?
        .iter()
        .filter(|e| e.month == month)
        .fold((0.0, 0.0), |(u, m), e| (u + e.usd, m + e.measured())))
}

/// The ledger, open for appending, under its exclusive lock.
fn open_locked() -> Result<fs::File> {
    fs::create_dir_all(paths::root())?;
    let f = OpenOptions::new()
        .create(true)
        .read(true)
        .append(true)
        .open(paths::spend())?;
    f.lock()?;
    Ok(f)
}

/// One row written to a ledger this process holds locked.
fn write_row(f: &mut fs::File, e: &Entry) -> Result<()> {
    use std::io::{Read, Seek, SeekFrom};
    let mut line = serde_json::to_string(e)?;
    line.push('\n');
    // A torn last line stays torn: the new row starts on a line of its own.
    if f.seek(SeekFrom::End(0))? > 0 {
        let mut last = [0u8; 1];
        f.seek(SeekFrom::End(-1))?;
        f.read_exact(&mut last)?;
        if last[0] != b'\n' {
            line.insert(0, '\n');
        }
    }
    f.write_all(line.as_bytes())?;
    Ok(())
}

/// The finished rows of a ledger's text.
fn rows(text: &str) -> Vec<Entry> {
    text.split_inclusive('\n')
        .filter(|l| l.ends_with('\n'))
        .filter_map(|l| serde_json::from_str(l.trim_end()).ok())
        .collect()
}

pub fn append(e: &Entry) -> Result<()> {
    write_row(&mut open_locked()?, e)
}

/// BOOKED ONCE. A compute charge from a provider's cumulative figure for
/// `e.sandbox`: the compute already booked for it is read under the same
/// lock the row is appended under, so two bookings at once - two runs
/// finishing, a run and the reaper - never book one delta twice. `e` gets
/// the delta as its USD and the running time it is for (`usd_per_sec`).
/// With nothing new it is appended only when `always` (a run's own row, at
/// USD 0). Returns the delta booked.
pub fn book_compute(
    mut e: Entry,
    cumulative: f64,
    measured: f64,
    usd_per_sec: f64,
    always: bool,
) -> Result<f64> {
    use std::io::{Read, Seek, SeekFrom};
    let mut f = open_locked()?;
    let mut text = String::new();
    f.seek(SeekFrom::Start(0))?;
    f.read_to_string(&mut text)?;
    let (booked, booked_measured) = rows(&text)
        .iter()
        .filter(|x| x.sandbox == e.sandbox && x.kind == "compute")
        .fold((0.0, 0.0), |(u, m), x| (u + x.usd, m + x.measured()));
    let (delta, delta_measured) = delta(cumulative, measured, booked, booked_measured);
    if delta <= 0.0 && !always {
        return Ok(0.0);
    }
    e.kind = "compute".into();
    e.usd = delta;
    e.measured_usd = (delta - delta_measured > 1e-12).then_some(delta_measured);
    e.secs = if usd_per_sec > 0.0 {
        (delta / usd_per_sec).round() as u64
    } else {
        0
    };
    write_row(&mut f, &e)?;
    Ok(delta)
}

pub fn read_all() -> Result<Vec<Entry>> {
    let f = match fs::File::open(paths::spend()) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e.into()),
    };
    f.lock_shared()?;
    Ok(rows(&fs::read_to_string(paths::spend())?))
}

/// Everything charged to one sandbox, in USD.
pub fn spent(sandbox: &str) -> Result<f64> {
    Ok(read_all()?
        .iter()
        .filter(|e| e.sandbox == sandbox)
        .map(|e| e.usd)
        .sum())
}

/// Compute charged so far, the base for turning a provider's cumulative cost
/// into a delta row.
pub fn compute_spent(sandbox: &str) -> Result<f64> {
    Ok(read_all()?
        .iter()
        .filter(|e| e.sandbox == sandbox && e.kind == "compute")
        .map(|e| e.usd)
        .sum())
}

pub fn month_to_date(month: &str) -> Result<f64> {
    Ok(read_all()?
        .iter()
        .filter(|e| e.month == month)
        .map(|e| e.usd)
        .sum())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{tmp_home, ENV};

    /// A charge marked at most keeps its measured part; a row without the mark is
    /// wholly measured, in the totals of its sandbox and of its month.
    #[test]
    fn a_charge_marked_at_most_keeps_its_measured_part_and_old_rows_are_wholly_measured() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        let mut e = Entry::new("sbx-m", "o", "fake", "compute", 10.0);
        e.measured_usd = Some(4.0);
        append(&e).unwrap();
        append(&Entry::new("sbx-m", "o", "fake", "compute", 2.0)).unwrap();
        assert_eq!(compute_totals("sbx-m").unwrap(), (12.0, 6.0));
        assert_eq!(
            month_totals(&util::month_of(util::now())).unwrap(),
            (12.0, 6.0)
        );
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn delta_books_only_what_is_new_and_never_more_measured_than_highest() {
        assert_eq!(delta(10.0, 4.0, 0.0, 0.0), (10.0, 4.0));
        assert_eq!(delta(10.0, 4.0, 10.0, 4.0), (0.0, 0.0));
        assert_eq!(delta(14.0, 8.0, 10.0, 4.0), (4.0, 4.0));
        assert_eq!(delta(10.0, 12.0, 0.0, 0.0), (10.0, 10.0));
        assert_eq!(delta(5.0, 5.0, 10.0, 10.0), (0.0, 0.0));
    }

    #[test]
    fn appends_sum_and_skip_a_torn_line() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        append(&Entry::new("sbx-a", "o", "fake", "compute", 1.5)).unwrap();
        append(&Entry::new("sbx-a", "o", "fake", "model", 0.25)).unwrap();
        append(&Entry::new("sbx-b", "o", "fake", "compute", 2.0)).unwrap();
        let mut f = OpenOptions::new()
            .append(true)
            .open(paths::spend())
            .unwrap();
        f.write_all(b"{\"ts\":1,\"month\":").unwrap();
        assert_eq!(spent("sbx-a").unwrap(), 1.75);
        assert_eq!(compute_spent("sbx-a").unwrap(), 1.5);
        assert_eq!(month_to_date(&util::month_of(util::now())).unwrap(), 3.75);
        fs::remove_dir_all(d).unwrap();
    }

    /// Two runs (and the reaper) finishing at once each book the provider's
    /// cumulative figure: the delta is booked once, whoever comes first.
    #[test]
    fn concurrent_bookings_book_each_delta_once() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        append(&Entry::new("sbx-c", "o", "fake", "compute", 0.5)).unwrap();
        let booked: Vec<f64> = std::thread::scope(|s| {
            let hs: Vec<_> = (0..8)
                .map(|i| {
                    s.spawn(move || {
                        let e = Entry::new("sbx-c", "o", "fake", "compute", 0.0);
                        book_compute(e, 2.0, 2.0, 0.001, i % 2 == 0).unwrap()
                    })
                })
                .collect();
            hs.into_iter().map(|h| h.join().unwrap()).collect()
        });
        assert_eq!(booked.iter().filter(|u| **u > 0.0).count(), 1, "{booked:?}");
        assert_eq!(compute_spent("sbx-c").unwrap(), 2.0);
        // the run rows asked for (`always`) are there, at USD 0 but the first
        let rows = read_all().unwrap();
        assert!(rows.iter().filter(|e| e.sandbox == "sbx-c").count() >= 5);
        assert!(rows.iter().any(|e| e.sandbox == "sbx-c" && e.secs == 1500));
        fs::remove_dir_all(d).unwrap();
    }
}
