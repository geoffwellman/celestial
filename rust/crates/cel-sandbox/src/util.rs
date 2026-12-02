//! Time, ids and hashes.

use sha2::{Digest, Sha256};
use std::io::Read;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::Result;

/// Seconds since the epoch; `CEL_SANDBOX_NOW` overrides it under tests so
/// expiry and idleness can be proven without sleeping.
pub fn now() -> u64 {
    if let Some(n) = std::env::var("CEL_SANDBOX_NOW")
        .ok()
        .and_then(|v| v.parse().ok())
    {
        return n;
    }
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// "YYYY-MM" (UTC) of a timestamp: the spend ledger's month key.
pub fn month_of(ts: u64) -> String {
    let (y, m, _) = civil_from_days((ts / 86_400) as i64);
    format!("{y:04}-{m:02}")
}

// Howard Hinnant's days-to-civil algorithm.
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if m <= 2 { y + 1 } else { y }, m, d)
}

/// `n` random bytes from the kernel, as lowercase hex.
pub fn random_hex(n: usize) -> Result<String> {
    let mut buf = vec![0u8; n];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut buf)?;
    Ok(hex(&buf))
}

pub fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

pub fn sha256_hex(b: &[u8]) -> String {
    hex(&Sha256::digest(b))
}

/// A new sandbox id: `sbx-<unix seconds>-<8 hex>`. Only `[a-z0-9-]`, so it is
/// safe in a path, a container name and a label.
pub fn new_id() -> Result<String> {
    Ok(format!("sbx-{}-{}", now(), random_hex(4)?))
}

pub fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn months() {
        assert_eq!(month_of(0), "1970-01");
        assert_eq!(month_of(1_796_083_200), "2026-12"); // 2026-12-01T00:00Z
        assert_eq!(month_of(1_796_083_199), "2026-11");
    }

    #[test]
    fn ids_are_path_safe() {
        let id = new_id().unwrap();
        assert!(valid_id(&id), "{id}");
        assert!(!valid_id("../x"));
        assert!(!valid_id("A"));
        assert!(!valid_id(""));
    }
}
