//! Keep-and-alert: an append-only `alerts.jsonl` row plus a line on stderr
//! (the unit's journal). `cel doctor` shows the count.

use serde::{Deserialize, Serialize};
use std::io::Write;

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

pub fn raise(
    kind: &str,
    provider: &str,
    provider_id: &str,
    sandbox: Option<&str>,
    message: &str,
) -> Result<Alert> {
    let a = Alert {
        ts: util::now(),
        kind: kind.into(),
        provider: provider.into(),
        provider_id: provider_id.into(),
        sandbox: sandbox.map(String::from),
        message: message.into(),
    };
    let p = paths::alerts();
    std::fs::create_dir_all(paths::root())?;
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&p)?;
    f.lock()?;
    let mut line = serde_json::to_string(&a)?;
    line.push('\n');
    f.write_all(line.as_bytes())?;
    eprintln!("cel sandbox: ALERT {kind}: {message}");
    Ok(a)
}
