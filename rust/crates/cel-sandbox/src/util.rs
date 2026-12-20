//! Time, ids and hashes.

use sha2::{Digest, Sha256};
use std::io::Read;
use std::sync::LazyLock;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::Result;

/// The variables a cel launch gives an agent (`CEL_ROLE` every launch,
/// `CEL_INBOX_ME` and `CEL_SESSION_ID` an agent's identity,
/// `CEL_SANDBOX_ID` one inside a sandbox) and a coding runtime gives the
/// commands it runs. None is in a person's own shell.
const AGENT_MARKS: &[&str] = &[
    "CEL_ROLE",
    "CEL_INBOX_ME",
    "CEL_SESSION_ID",
    "CEL_SANDBOX_ID",
    "CEL_AGENT_NAME",
    "CEL_AGENT_PID",
    "CLAUDECODE",
    "OMPCODE",
    "PI_SESSION_ID",
    "CODEX_SANDBOX",
];

/// Run from a person's own shell, as far as this process can tell: its
/// stdin is a terminal (a systemd unit, a hook and an agent's tool call have
/// none, or a pipe), and it carries none of [`AGENT_MARKS`]. A BEST EFFORT
/// against mistakes, not a proof: a process of the same Unix user can make
/// a terminal and shed the marks. The guard refuses the spellings an agent
/// would use (lib/guard.sh _guard_cel_sandbox_owner); the owner's
/// authoritative resume is his start at the provider's dashboard
/// (reaper::provider_start).
pub fn human_shell() -> bool {
    use std::io::IsTerminal;
    std::io::stdin().is_terminal()
        && AGENT_MARKS
            .iter()
            .all(|k| std::env::var_os(k).is_none_or(|v| v.is_empty()))
}

/// Core's own shell, as its launch marks it (`CEL_ROLE=core`; lib/guard.sh
/// guard_role_of reads the same mark). The owner's shell has no such mark, and
/// an agent's is refused by the guard, which reads it too.
pub fn is_core() -> bool {
    std::env::var("CEL_ROLE").as_deref() == Ok("core")
}

/// Who asks for a stop, as a receipt's note names it: the owner from his own
/// shell ([`human_shell`]), else the agent its launch named (`CEL_INBOX_ME`,
/// the identity cel_inbox sends mail as), else root for core (`CEL_ROLE` core,
/// as cel_inbox reads it), else `cel`: a unit or a script of this host with no
/// name.
pub fn caller() -> String {
    if human_shell() {
        return "the owner".into();
    }
    if let Some(me) = std::env::var("CEL_INBOX_ME").ok().filter(|v| !v.is_empty()) {
        let name = cel_inbox::alias_norm(&me);
        if !name.is_empty() {
            return name;
        }
    }
    if is_core() {
        return "root".into();
    }
    "cel".into()
}

/// Seconds since the epoch, or the test clock ([`clock_override`]).
pub fn now() -> u64 {
    if let Some(n) = clock_override() {
        return n;
    }
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// The real clock in milliseconds since the epoch, never the test clock. Where a
/// provider's listing stands against a receipt's change is the order of real
/// events (`life.state_at`, reaper::changed_after), so it is read from the real
/// clock whatever a test has set.
pub fn wall_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// The test clock: `CEL_SANDBOX_NOW` (seconds since the epoch), so expiry,
/// idleness and the proxy's rate windows can be proven without sleeping.
/// Honoured only under this checkout's own test suite
/// ([`cel_inbox::under_suite`]); anywhere else a stray value is ignored, so
/// it cannot pin a production proxy's clock and stop its windows rolling.
pub fn clock_override() -> Option<u64> {
    static SUITE: LazyLock<bool> = LazyLock::new(|| {
        let s = cel_inbox::under_suite();
        if !s {
            eprintln!("cel sandbox: CEL_SANDBOX_NOW is honoured only under the test suite (tests/run.sh): ignored, using the real clock");
        }
        s
    });
    let n = std::env::var("CEL_SANDBOX_NOW").ok()?.parse().ok()?;
    SUITE.then_some(n)
}

/// "YYYY-MM-DD" (UTC) of a timestamp.
pub fn date_of(ts: u64) -> String {
    let (y, m, d) = civil_from_days((ts / 86_400) as i64);
    format!("{y:04}-{m:02}-{d:02}")
}

/// "YYYY-MM" (UTC) of a timestamp: the spend ledger's month key.
pub fn month_of(ts: u64) -> String {
    let (y, m, _) = civil_from_days((ts / 86_400) as i64);
    format!("{y:04}-{m:02}")
}

/// "YYYY-MM-DDTHH:MM:SSZ" (UTC) of a timestamp: [`rfc3339`]'s inverse.
pub fn rfc3339_of(ts: u64) -> String {
    let s = ts % 86_400;
    format!(
        "{}T{:02}:{:02}:{:02}Z",
        date_of(ts),
        s / 3600,
        s % 3600 / 60,
        s % 60
    )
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

// Howard Hinnant's civil-to-days algorithm.
fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let mp = if m > 2 { m - 3 } else { m + 9 } as u64;
    let doy = (153 * mp + 2) / 5 + d as u64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe as i64 - 719_468
}

/// Unix seconds of an RFC 3339 time (`2026-12-03T10:00:00Z`, fractions and
/// `±HH:MM` offsets allowed); None when it is not one.
pub fn rfc3339(s: &str) -> Option<u64> {
    let b = s.as_bytes();
    if b.len() < 20 || b[4] != b'-' || b[7] != b'-' || !matches!(b[10], b'T' | b't' | b' ') {
        return None;
    }
    let n = |r: std::ops::Range<usize>| s.get(r)?.parse::<u32>().ok();
    let (y, mo, d, h, mi, se) = (
        n(0..4)?,
        n(5..7)?,
        n(8..10)?,
        n(11..13)?,
        n(14..16)?,
        n(17..19)?,
    );
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || se > 60 {
        return None;
    }
    let mut rest = &s[19..];
    if let Some(f) = rest.strip_prefix('.') {
        let digits = f.bytes().take_while(u8::is_ascii_digit).count();
        rest = &f[digits..];
    }
    let off: i64 = match rest {
        "Z" | "z" => 0,
        o if o.len() == 6 && matches!(o.as_bytes()[0], b'+' | b'-') && o.as_bytes()[3] == b':' => {
            let v = i64::from(o.get(1..3)?.parse::<u32>().ok()?) * 3600
                + i64::from(o.get(4..6)?.parse::<u32>().ok()?) * 60;
            if o.starts_with('-') {
                -v
            } else {
                v
            }
        }
        _ => return None,
    };
    let t = days_from_civil(i64::from(y), mo, d) * 86_400
        + i64::from(h) * 3600
        + i64::from(mi) * 60
        + i64::from(se)
        - off;
    u64::try_from(t).ok()
}

/// `s` as one single-quoted shell word.
pub fn sh_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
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

    /// The child half of `the_test_clock_is_honoured_only_under_the_suite`.
    #[test]
    #[ignore = "run by the_test_clock_is_honoured_only_under_the_suite"]
    fn print_clock() {
        println!("clock={} {}", now(), crate::agentlife::now_ms());
    }

    /// CEL_SANDBOX_NOW pins the clock only for a process the suite vouches
    /// for (its grant, its run folder's token and runner, the runner's lock
    /// held; cel_inbox::under_suite); a stray value elsewhere (a production
    /// proxy) leaves the real clock.
    #[test]
    fn the_test_clock_is_honoured_only_under_the_suite() {
        use std::process::Command;
        let token = "tttttttttttttttttttttttttttttttt";
        let root = std::env::temp_dir().join(format!("cel-clock-{}", random_hex(6).unwrap()));
        let fence = root.join("run");
        std::fs::create_dir_all(root.join("tests")).unwrap();
        std::fs::create_dir_all(&fence).unwrap();
        let runner = root.join("tests/run.sh");
        std::fs::write(&runner, "\"$@\"\nexit $?\n").unwrap();
        std::fs::write(fence.join(".token"), format!("{token}\n")).unwrap();
        std::fs::write(fence.join(".runner"), format!("{}\n", runner.display())).unwrap();
        let exe = std::env::current_exe().unwrap();
        let child = [
            "--exact",
            "util::tests::print_clock",
            "--ignored",
            "--nocapture",
        ];
        let clock = |mut c: Command| -> (u64, u64) {
            let out = c
                .env("CEL_ROOT", &root)
                .env("CEL_SUITE_FENCE", &fence)
                .env("CEL_SUITE_GRANT", token)
                .env("CEL_SANDBOX_NOW", "1000")
                .output()
                .unwrap();
            let text = String::from_utf8_lossy(&out.stdout).into_owned();
            let line = text
                .lines()
                .find_map(|l| l.strip_prefix("clock="))
                .unwrap_or_else(|| panic!("{text}"));
            let (s, ms) = line.split_once(' ').unwrap();
            (s.parse().unwrap(), ms.parse().unwrap())
        };
        let real = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs();
        // the runner's lock held for the child's whole life, as a live run holds it
        let mut under = Command::new("flock");
        under
            .arg("-x")
            .arg(fence.join(".token"))
            .arg(&exe)
            .args(child);
        let honoured = clock(under);
        // the same grant, files and variables with nobody holding the lock
        let mut forged = Command::new(&exe);
        forged.args(child);
        let ignored = clock(forged);
        std::fs::remove_dir_all(&root).unwrap();
        assert_eq!(honoured, (1000, 1_000_000));
        assert!(ignored.0 >= real && ignored.0 < real + 60, "{ignored:?}");
        assert!(ignored.1 / 1000 >= real, "{ignored:?}");
    }
    #[test]
    fn months() {
        assert_eq!(month_of(0), "1970-01");
        assert_eq!(month_of(1_796_083_200), "2026-12"); // 2026-12-01T00:00Z
        assert_eq!(month_of(1_796_083_199), "2026-11");
    }

    #[test]
    fn rfc3339_times() {
        assert_eq!(rfc3339("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(rfc3339("2026-12-01T00:00:00Z"), Some(1_796_083_200));
        assert_eq!(
            rfc3339("2026-12-01T01:00:00.123456+01:00"),
            Some(1_796_083_200)
        );
        assert_eq!(rfc3339("2026-11-30T23:30:00-00:30"), Some(1_796_083_200));
        assert_eq!(rfc3339("2026-13-01T00:00:00Z"), None);
        assert_eq!(rfc3339("yesterday"), None);
        assert_eq!(rfc3339("2026-12-01T00:00:00+é:00"), None);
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
