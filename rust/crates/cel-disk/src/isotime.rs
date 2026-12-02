//! `datetime.fromisoformat(...).timestamp()` for the forms producers write:
//! `YYYY-MM-DD` or `YYYYMMDD`, one separator character, `HH[:MM[:SS[.f]]]`
//! (or the basic `HHMM[SS]`), and an offset `Z`, `±HH[:MM[:SS[.f]]]` or
//! `±HHMM`.

/// `Ok(Some(seconds))` for an aware time, `Ok(None)` for a naive one.
pub fn parse(text: &str) -> Result<Option<f64>, String> {
    let invalid = || format!("Invalid isoformat string: {}", py_repr(text));
    if !text.is_ascii() {
        return Err(invalid());
    }
    let b = text.as_bytes();
    let (year, month, day, rest) = if b.len() >= 10 && b[4] == b'-' && b[7] == b'-' {
        (num(&b[0..4]), num(&b[5..7]), num(&b[8..10]), &b[10..])
    } else if b.len() >= 8 {
        (num(&b[0..4]), num(&b[4..6]), num(&b[6..8]), &b[8..])
    } else {
        return Err(invalid());
    };
    let (Some(year), Some(month), Some(day)) = (year, month, day) else {
        return Err(invalid());
    };
    if year < 1 || !(1..=12).contains(&month) {
        return Err("month must be in 1..12".into());
    }
    if day < 1 || day > days_in_month(year, month) {
        return Err("day is out of range for month".into());
    }
    let mut seconds = days_from_civil(year, month, day) as f64 * 86400.0;
    let mut micros: i64 = 0;
    let mut offset: Option<i64> = None;
    if !rest.is_empty() {
        let time = &rest[1..];
        let (tz_at, sign) = match time.iter().position(|c| matches!(c, b'Z' | b'+' | b'-')) {
            Some(i) => (i, Some(time[i])),
            None => (time.len(), None),
        };
        let (h, m, s, us) = clock(&time[..tz_at]).ok_or_else(invalid)?;
        if h > 23 || m > 59 || s > 59 {
            return Err(invalid());
        }
        seconds += (h * 3600 + m * 60 + s) as f64;
        micros = us;
        match sign {
            Some(b'Z') if tz_at + 1 == time.len() => offset = Some(0),
            Some(b'Z') => return Err(invalid()),
            Some(sign) => {
                let (oh, om, os, ous) = clock(&time[tz_at + 1..]).ok_or_else(invalid)?;
                if oh > 23 || om > 59 || os > 59 {
                    return Err(invalid());
                }
                let total = (oh * 3600 + om * 60 + os) * 1_000_000 + ous;
                offset = Some(if sign == b'-' { -total } else { total });
            }
            None => {}
        }
    }
    let Some(offset) = offset else {
        return Ok(None);
    };
    // timedelta.total_seconds(): whole microseconds divided once.
    let total = (seconds as i64) * 1_000_000 + micros - offset;
    Ok(Some(total as f64 / 1e6))
}

fn num(digits: &[u8]) -> Option<i64> {
    if digits.is_empty() || !digits.iter().all(u8::is_ascii_digit) {
        return None;
    }
    std::str::from_utf8(digits).ok()?.parse().ok()
}

/// `HH[:MM[:SS[.f]]]` or `HH[MM[SS[.f]]]` -> (h, m, s, microseconds).
fn clock(b: &[u8]) -> Option<(i64, i64, i64, i64)> {
    let (main, frac) = match b.iter().position(|c| matches!(c, b'.' | b',')) {
        Some(i) => (&b[..i], Some(&b[i + 1..])),
        None => (b, None),
    };
    let fields: Vec<&[u8]> = if main.contains(&b':') {
        main.split(|c| *c == b':').collect()
    } else {
        main.chunks(2).collect()
    };
    if fields.is_empty() || fields.len() > 3 || fields.iter().any(|f| f.len() != 2) {
        return None;
    }
    let h = num(fields[0])?;
    let m = fields.get(1).map_or(Some(0), |f| num(f))?;
    let s = fields.get(2).map_or(Some(0), |f| num(f))?;
    let us = match frac {
        None => 0,
        Some(f) if fields.len() == 3 && !f.is_empty() && f.iter().all(u8::is_ascii_digit) => {
            let mut six = [b'0'; 6];
            for (i, c) in f.iter().take(6).enumerate() {
                six[i] = *c;
            }
            num(&six)?
        }
        Some(_) => return None,
    };
    Some((h, m, s, us))
}

fn leap(y: i64) -> bool {
    y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
}

fn days_in_month(y: i64, m: i64) -> i64 {
    match m {
        2 if leap(y) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

/// Days since 1970-01-01 (Howard Hinnant's algorithm).
pub fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = (if y >= 0 { y } else { y - 399 }) / 400;
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn py_repr(s: &str) -> String {
    if s.contains('\'') && !s.contains('"') {
        format!("\"{s}\"")
    } else {
        format!("'{}'", s.replace('\'', "\\'"))
    }
}

#[cfg(test)]
mod tests {
    use super::parse;

    #[test]
    fn aware_forms() {
        assert_eq!(parse("1970-01-01T00:00:00Z"), Ok(Some(0.0)));
        assert_eq!(parse("1970-01-01T00:00:00+00:00"), Ok(Some(0.0)));
        assert_eq!(parse("1970-01-01T01:00:00+01:00"), Ok(Some(0.0)));
        assert_eq!(parse("1970-01-01 00:00:01.5-00:30"), Ok(Some(1801.5)));
        assert_eq!(
            parse("2026-12-02T10:11:12.123456+00:00"),
            Ok(Some(1_796_206_272.123_456))
        );
        assert_eq!(parse("19700101T000010Z"), Ok(Some(10.0)));
    }

    #[test]
    fn naive_and_invalid_forms() {
        assert_eq!(parse("2026-01-01T00:00:00"), Ok(None));
        assert_eq!(parse("2026-01-01"), Ok(None));
        assert!(parse("2026-99-01T00:00:00Z").is_err());
        assert!(parse("2026-02-30T00:00:00Z").is_err());
        assert!(parse("2026-01-01T25:00:00Z").is_err());
        assert!(parse("yesterday").is_err());
        assert!(parse("").is_err());
    }
}
