//! The two clocks a mailbox record carries: the fixed-width `%s%N` id and
//! the `date -Is` timestamp in local time.

use std::ffi::{c_char, c_int, c_long};
use std::time::{SystemTime, UNIX_EPOCH};

/// `date +%s%N`: seconds, then nanoseconds as exactly nine digits.
pub fn id_now() -> String {
    let d = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    format!("{}{:09}", d.as_secs(), d.subsec_nanos())
}

pub fn epoch_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[repr(C)]
struct Tm {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: *const c_char,
}

extern "C" {
    fn localtime_r(t: *const i64, out: *mut Tm) -> *mut Tm;
    fn tzset();
}

/// `date -Is` for `secs`: `2026-12-02T10:11:12+00:00`, in the local zone
/// (TZ, else /etc/localtime), as date(1) prints it.
pub fn iso_local(secs: i64) -> String {
    let mut tm = Tm {
        tm_sec: 0,
        tm_min: 0,
        tm_hour: 0,
        tm_mday: 1,
        tm_mon: 0,
        tm_year: 70,
        tm_wday: 0,
        tm_yday: 0,
        tm_isdst: 0,
        tm_gmtoff: 0,
        tm_zone: std::ptr::null(),
    };
    // SAFETY: tzset has no arguments; localtime_r writes only into `tm`,
    // which is a correctly laid out `struct tm` on Linux (glibc and musl).
    let ok = unsafe {
        tzset();
        !localtime_r(&secs, &mut tm).is_null()
    };
    if !ok {
        tm.tm_gmtoff = 0;
    }
    let off = tm.tm_gmtoff;
    let sign = if off < 0 { '-' } else { '+' };
    let a = off.unsigned_abs();
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}{}{:02}:{:02}",
        tm.tm_year as i64 + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec,
        sign,
        a / 3600,
        (a % 3600) / 60
    )
}

pub fn iso_now() -> String {
    iso_local(epoch_secs())
}

/// `date -u -d @<secs> +%Y-%m-%dT%H:%M:%SZ`.
pub fn iso_utc(secs: i64) -> String {
    let (days, s) = (secs.div_euclid(86400), secs.rem_euclid(86400));
    let z = days + 719468;
    let era = z.div_euclid(146097);
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z",
        s / 3600,
        (s % 3600) / 60,
        s % 60
    )
}

/// Days since 1970-01-01 of a proleptic Gregorian date.
fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe - 719468
}

/// `date -d <ts> +%s` for the timestamps the plane writes and reads:
/// `date -Is`'s `YYYY-MM-DDTHH:MM:SS±HH:MM` and the forges' `...Z`, with
/// optional fractional seconds, a space for the `T`, and `±HHMM`; with no
/// zone, local time. None for anything else (where the shell's `date -d`
/// failed, or read a form no caller writes).
pub fn parse_iso(s: &str) -> Option<i64> {
    let b = s.trim().as_bytes();
    let n = |r: std::ops::Range<usize>| -> Option<i64> {
        let t = b.get(r)?;
        if t.is_empty() || !t.iter().all(u8::is_ascii_digit) {
            return None;
        }
        std::str::from_utf8(t).ok()?.parse().ok()
    };
    if b.len() < 19 || b[4] != b'-' || b[7] != b'-' || !matches!(b[10], b'T' | b't' | b' ') {
        return None;
    }
    if b[13] != b':' || b[16] != b':' {
        return None;
    }
    let (y, mo, d) = (n(0..4)?, n(5..7)?, n(8..10)?);
    let (h, mi, se) = (n(11..13)?, n(14..16)?, n(17..19)?);
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || se > 60 {
        return None;
    }
    let mut i = 19;
    if b.get(i) == Some(&b'.') {
        i += 1;
        let f = i;
        while b.get(i).is_some_and(u8::is_ascii_digit) {
            i += 1;
        }
        if i == f {
            return None;
        }
    }
    let base = days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + se;
    let rest = &b[i..];
    let off = match rest {
        [] => {
            // local: the zone's offset at that moment
            let guess = base;
            let mut tm = Tm {
                tm_sec: 0,
                tm_min: 0,
                tm_hour: 0,
                tm_mday: 1,
                tm_mon: 0,
                tm_year: 70,
                tm_wday: 0,
                tm_yday: 0,
                tm_isdst: 0,
                tm_gmtoff: 0,
                tm_zone: std::ptr::null(),
            };
            // SAFETY: as in iso_local.
            let ok = unsafe {
                tzset();
                !localtime_r(&guess, &mut tm).is_null()
            };
            if ok {
                tm.tm_gmtoff
            } else {
                0
            }
        }
        [b'Z' | b'z'] => 0,
        [sg @ (b'+' | b'-'), rest @ ..] => {
            let digits: Vec<u8> = rest.iter().copied().filter(|c| *c != b':').collect();
            if digits.len() != 4 || !digits.iter().all(u8::is_ascii_digit) || rest.len() > 5 {
                return None;
            }
            let v: i64 = std::str::from_utf8(&digits).ok()?.parse().ok()?;
            let o = (v / 100) * 3600 + (v % 100) * 60;
            if *sg == b'-' {
                -o
            } else {
                o
            }
        }
        _ => return None,
    };
    Some(base - off)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_are_fixed_width() {
        let a = id_now();
        assert_eq!(a.len(), 19);
        assert!(a.bytes().all(|b| b.is_ascii_digit()));
        assert!(id_now() >= a);
    }

    #[test]
    fn iso_matches_date_is() {
        let s = iso_local(1_700_000_000);
        assert_eq!(s.len(), 25, "{s}");
        assert_eq!(&s[10..11], "T");
        let out = std::process::Command::new("date")
            .args(["-Is", "-d", "@1700000000"])
            .output();
        if let Ok(o) = out {
            if o.status.success() {
                assert_eq!(String::from_utf8_lossy(&o.stdout).trim_end(), s);
            }
        }
    }

    #[test]
    fn parses_what_the_plane_writes() {
        assert_eq!(parse_iso("2023-11-14T22:13:20Z"), Some(1_700_000_000));
        assert_eq!(parse_iso("2023-11-15T09:13:20+11:00"), Some(1_700_000_000));
        assert_eq!(parse_iso("2023-11-14T22:13:20.5Z"), Some(1_700_000_000));
        assert_eq!(parse_iso(&iso_local(1_700_000_000)), Some(1_700_000_000));
        assert_eq!(parse_iso("yesterday"), None);
    }
}
