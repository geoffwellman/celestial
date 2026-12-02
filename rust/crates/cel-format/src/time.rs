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
}
