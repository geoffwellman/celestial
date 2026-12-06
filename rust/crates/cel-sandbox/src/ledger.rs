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
//! (`sandbox` or `here`), why, what (the program and its first word, never
//! its arguments), the repo, the commit, its exit code and how long it took
//! (`took`, seconds). A sandbox run's row is its compute charge (kind
//! `compute`); a run kept here is kind `offload`, sandbox `-`, USD 0.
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
}

/// One `cel box offload` run (lib/offload.sh, offload.rs).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct Run {
    /// `sandbox` or `here`.
    #[serde(rename = "where")]
    pub place: String,
    /// The deciding reason, as `cel box offload` said it.
    pub why: String,
    /// The program and its first word (`cargo test`); never its arguments.
    pub what: String,
    pub repo: String,
    #[serde(default)]
    pub commit: String,
    /// Its exit code; -1 when it ran but no code came back.
    pub exit: i64,
    /// Wall-clock seconds.
    #[serde(default)]
    pub took: u64,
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
        }
    }
}

pub fn append(e: &Entry) -> Result<()> {
    use std::io::{Read, Seek, SeekFrom};
    fs::create_dir_all(paths::root())?;
    let mut f = OpenOptions::new()
        .create(true)
        .read(true)
        .append(true)
        .open(paths::spend())?;
    f.lock()?;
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

pub fn read_all() -> Result<Vec<Entry>> {
    let f = match fs::File::open(paths::spend()) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e.into()),
    };
    f.lock_shared()?;
    let text = fs::read_to_string(paths::spend())?;
    Ok(text
        .split_inclusive('\n')
        .filter(|l| l.ends_with('\n'))
        .filter_map(|l| serde_json::from_str(l.trim_end()).ok())
        .collect())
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
}
