//! Keep-and-alert: an append-only `alerts.jsonl` row plus a line on stderr
//! (the unit's journal). `cel doctor` shows the count. One row per kind and
//! provider id: the reaper meets the same unknown sandbox every pass, and
//! says so once.

use serde::{Deserialize, Serialize};
use std::io::{Read, Seek, SeekFrom, Write};

use crate::{paths, util, Result};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Alert {
    pub ts: u64,
    pub kind: String,
    pub provider: String,
    pub provider_id: String,
    #[serde(default)]
    pub sandbox: Option<String>,
    pub message: String,
}

/// Records the alert unless one of the same kind for the same provider id is
/// already there. `Some` when it was new.
pub fn raise(
    kind: &str,
    provider: &str,
    provider_id: &str,
    sandbox: Option<&str>,
    message: &str,
) -> Result<Option<Alert>> {
    let a = Alert {
        ts: util::now(),
        kind: kind.into(),
        provider: provider.into(),
        provider_id: provider_id.into(),
        sandbox: sandbox.map(String::from),
        message: message.into(),
    };
    std::fs::create_dir_all(paths::root())?;
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .append(true)
        .open(paths::alerts())?;
    f.lock()?;
    let mut text = String::new();
    f.seek(SeekFrom::Start(0))?;
    f.read_to_string(&mut text)?;
    let seen = text
        .lines()
        .filter_map(|l| serde_json::from_str::<Alert>(l).ok())
        .any(|o| o.kind == a.kind && o.provider == a.provider && o.provider_id == a.provider_id);
    if seen {
        return Ok(None);
    }
    let mut line = serde_json::to_string(&a)?;
    line.push('\n');
    if !text.is_empty() && !text.ends_with('\n') {
        line.insert(0, '\n');
    }
    f.write_all(line.as_bytes())?;
    eprintln!("cel sandbox: ALERT {kind}: {message}");
    Ok(Some(a))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::receipt::tests::{tmp_home, ENV};

    #[test]
    fn one_row_per_kind_and_provider_id() {
        let _g = ENV.lock().unwrap_or_else(|e| e.into_inner());
        let d = tmp_home();
        assert!(raise("unknown_sandbox", "fake", "a", None, "m")
            .unwrap()
            .is_some());
        assert!(raise("unknown_sandbox", "fake", "a", None, "m")
            .unwrap()
            .is_none());
        assert!(raise("unknown_sandbox", "fake", "b", None, "m")
            .unwrap()
            .is_some());
        assert!(raise("lost_sandbox", "fake", "a", None, "m")
            .unwrap()
            .is_some());
        assert_eq!(
            std::fs::read_to_string(paths::alerts())
                .unwrap()
                .lines()
                .count(),
            3
        );
        std::fs::remove_dir_all(d).unwrap();
    }
}
