//! THE RUNNING-TIME METER: what a sandbox has cost, at its highest and as
//! measured (docs/sandboxes.md "Cost").
//!
//! A provider reports whether a sandbox runs. Daytona v2 also gives its most
//! recent start and stop. Between two readings (the last one, `last`, and this
//! one, `now`) the sandbox may have stopped, started, or both, and only those
//! two times say when. So:
//!
//! * the HIGHEST is the most the sandbox can have cost: a run counts from the
//!   earliest moment it can have begun, to the latest it can have ended;
//! * the MEASURED part is the time whose two ends are known.
//!
//! A provider time counts only inside the gap `(last, now]`. Time in the gap
//! is measured for a run only when the provider's latest start is at or before
//! `last` (nothing started since, so the run went on unbroken); otherwise it
//! counts in the highest only. A start or stop a few seconds outside the gap
//! (clocks apart) is not believed, so the gap counts at most.
//!
//! A run nobody saw counts when one of the two times shows it. A stop in the
//! gap of a sandbox last seen stopped ends such a run. What neither shows is
//! not counted: a run that started and stopped in the gap before the start of
//! another that did the same.
//!
//! The orders of the four times (`last`, the start, the stop, `now`) are
//! listed in the tests below.

use serde_json::{json, Value};

/// A meter, as its file holds it between readings.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Meter {
    /// USD of the closed runs, at their highest.
    pub banked: f64,
    /// USD of the closed runs, measured.
    pub banked_measured: f64,
    /// The open run's start: the earliest it can have begun (unix seconds).
    pub run_start: Option<u64>,
    /// Seconds of the open run measured so far.
    pub run_measured: u64,
    /// The last reading (unix seconds).
    pub last_seen: u64,
}

/// One reading of a sandbox at `now`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Reading {
    pub now: u64,
    /// Whether the provider says the sandbox is billed as running.
    pub running: bool,
    /// The provider's most recent start and stop (unix seconds), where it gives them.
    pub started: Option<u64>,
    pub stopped: Option<u64>,
}

/// What a sandbox has cost at a reading, in USD.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Totals {
    pub high: f64,
    pub measured: f64,
}

impl Meter {
    /// A meter with no run, first read at `created`.
    pub fn new(created: u64) -> Meter {
        Meter {
            banked: 0.0,
            banked_measured: 0.0,
            run_start: None,
            run_measured: 0,
            last_seen: created,
        }
    }

    /// The meter a file holds; None when it does not read as one. A file from
    /// before the measured figures reads as wholly measured closed runs and an
    /// open run that is at most.
    pub fn from_json(v: &Value, created: u64) -> Option<Meter> {
        let banked = v["banked_usd"].as_f64()?;
        Some(Meter {
            banked,
            banked_measured: v["banked_measured_usd"].as_f64().unwrap_or(banked),
            run_start: v["run_start"].as_u64(),
            run_measured: v["run_measured_secs"].as_u64().unwrap_or(0),
            last_seen: v["last_seen"].as_u64().unwrap_or(created),
        })
    }

    pub fn to_json(&self) -> Value {
        json!({
            "banked_usd": self.banked,
            "banked_measured_usd": self.banked_measured,
            "run_start": self.run_start,
            "run_measured_secs": self.run_measured,
            "last_seen": self.last_seen,
        })
    }
}

/// The meter after `r`, and what the sandbox has cost at `r.now`. `rate` is
/// USD a second.
pub fn advance(m: &Meter, rate: f64, r: &Reading) -> (Meter, Totals) {
    let now = r.now;
    let last = m.last_seen.min(now);
    // A provider time counts only inside the gap (last, now].
    let inside = |t: u64| t > last && t <= now;
    let start = r.started.filter(|&t| inside(t));
    let stop = r.stopped.filter(|&t| inside(t));
    // Nothing started since the last reading: the provider's latest start is at
    // or before it, so a run open then went on unbroken. A sandbox that runs now
    // and stopped in the gap has started since, whatever the start given says.
    let unbroken = r.started.is_some_and(|t| t <= last) && !(r.running && stop.is_some());
    let span = |from: u64, to: u64| to.saturating_sub(from) as f64;
    let mut out = Meter {
        last_seen: now,
        ..*m
    };
    // The run still open at `now`: its start, and its measured seconds.
    let mut run: Option<(u64, u64)> = None;
    if let Some(s0) = m.run_start {
        if let Some(t) = start {
            // Started again since the last reading: the run ended by then. The
            // provider's stop before that start is the latest it can have ended;
            // without one, that start is.
            out.banked += span(s0, stop.filter(|&e| e <= t).unwrap_or(t)) * rate;
            out.banked_measured += m.run_measured as f64 * rate;
        } else if !r.running {
            // Stopped since the last reading. Its stop, when the provider gives
            // one inside the gap, ends it; the gap before the stop is measured
            // only while unbroken.
            let end = stop.unwrap_or(now);
            let more = if stop.is_some() && unbroken {
                span(last, end) as u64
            } else {
                0
            };
            out.banked += span(s0, end) * rate;
            out.banked_measured += (m.run_measured + more) as f64 * rate;
        } else {
            let more = if unbroken { span(last, now) as u64 } else { 0 };
            run = Some((s0, m.run_measured + more));
        }
    } else if let Some(e) = stop.filter(|&e| start.is_none_or(|t| t > e)) {
        // Last seen stopped, and stopped again since: a run nobody saw ended
        // there. Its start is not the one given, so it is at most from the last
        // reading.
        out.banked += span(last, e) * rate;
    }
    if run.is_none() {
        if r.running {
            // A run begins at the start the provider gives inside the gap: its
            // highest and its measured part both count from there. With no
            // start in the gap it is at most from the last reading, or from the
            // stop since, up to which the run before it is counted.
            run = Some(match start {
                Some(t) => (t, span(t, now) as u64),
                None => (stop.unwrap_or(last), 0),
            });
        } else if let Some(t) = start {
            // A run nobody saw: from its start to its stop, measured. With no
            // stop after its start, its end is unknown: at most to now.
            match stop.filter(|&e| e >= t) {
                Some(e) => {
                    out.banked += span(t, e) * rate;
                    out.banked_measured += span(t, e) * rate;
                }
                None => out.banked += span(t, now) * rate,
            }
        }
    }
    let (open_high, open_measured) = match run {
        Some((s, measured)) => (span(s, now) * rate, measured as f64 * rate),
        None => (0.0, 0.0),
    };
    out.run_start = run.map(|(s, _)| s);
    out.run_measured = run.map_or(0, |(_, measured)| measured);
    let totals = Totals {
        high: out.banked + open_high,
        measured: out.banked_measured + open_measured,
    };
    (out, totals)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn close(a: f64, b: f64) -> bool {
        (a - b).abs() < 1e-9
    }

    fn meter(banked: f64, run: Option<(u64, u64)>, last: u64) -> Meter {
        Meter {
            banked,
            banked_measured: banked,
            run_start: run.map(|r| r.0),
            run_measured: run.map_or(0, |r| r.1),
            last_seen: last,
        }
    }

    fn reading(now: u64, running: bool, started: Option<u64>, stopped: Option<u64>) -> Reading {
        Reading {
            now,
            running,
            started,
            stopped,
        }
    }

    /// Asserts `t` is `(high, measured)`.
    fn is(t: Totals, high: f64, measured: f64) {
        assert!(
            close(t.high, high) && close(t.measured, measured),
            "got high {} measured {}, want high {high} measured {measured}",
            t.high,
            t.measured
        );
    }

    /// The incident of 20 December, in order: the last reading saw the sandbox
    /// stopped (no run open); Daytona says it started at 1002 and the reading at
    /// 1010 sees it running. It is counted from that start, not from the last
    /// reading (which booked the whole gap before it).
    #[test]
    fn a_sandbox_found_running_is_counted_from_the_start_the_provider_gives() {
        let (next, t) = advance(
            &meter(100.0, None, 1000),
            1.0,
            &reading(1010, true, Some(1002), Some(990)),
        );
        is(t, 108.0, 108.0);
        assert_eq!(next.run_start, Some(1002));
    }

    /// No start from the provider (Daytona v0, or a v2 answer without one): the
    /// run is at most from the last reading, and nothing in it is measured
    /// until a reading shows the sandbox unbroken.
    #[test]
    fn without_a_provider_start_a_run_is_at_most_from_the_last_reading() {
        let (m1, t1) = advance(
            &meter(0.0, None, 1000),
            1.0,
            &reading(6000, true, None, None),
        );
        is(t1, 5000.0, 0.0);
        let (_, t2) = advance(&m1, 1.0, &reading(6100, true, None, None));
        is(t2, 5100.0, 0.0);
    }

    /// Clocks a few seconds apart: a start dated just before the last reading,
    /// or just after now, is not believed. The run is at most from the reading.
    #[test]
    fn a_start_a_few_seconds_outside_the_gap_is_not_believed() {
        let (_, before) = advance(
            &meter(0.0, None, 1000),
            1.0,
            &reading(1100, true, Some(997), None),
        );
        is(before, 100.0, 0.0);
        let (_, after) = advance(
            &meter(0.0, None, 1000),
            1.0,
            &reading(1100, true, Some(1103), None),
        );
        is(after, 100.0, 0.0);
    }

    /// Started and stopped between two readings, the meter saw neither: a whole
    /// run nobody saw, banked from its start to its stop, measured.
    #[test]
    fn a_run_nobody_saw_is_banked_from_its_start_to_its_stop_and_measured() {
        let (next, t) = advance(
            &meter(0.0, None, 1000),
            1.0,
            &reading(9000, false, Some(2000), Some(3000)),
        );
        is(t, 1000.0, 1000.0);
        assert_eq!(next.run_start, None);
    }

    /// The same, but with no stop after its start: its end is unknown, so it is
    /// at most up to now.
    #[test]
    fn a_run_nobody_saw_with_no_stop_after_its_start_is_at_most_to_now() {
        let (_, none) = advance(
            &meter(0.0, None, 1000),
            1.0,
            &reading(9000, false, Some(2000), None),
        );
        is(none, 7000.0, 0.0);
        // a stop before that start is the end of another run nobody saw
        let (_, early) = advance(
            &meter(0.0, None, 1000),
            1.0,
            &reading(9000, false, Some(2000), Some(1500)),
        );
        is(early, 7500.0, 0.0);
    }

    /// Last seen stopped, and the provider's stop is later than that: a run
    /// nobody saw ended there. It counts at most from the last reading, beside
    /// the run that began after it.
    #[test]
    fn a_stop_since_the_sandbox_was_seen_stopped_ends_a_run_nobody_saw() {
        let stopped = meter(0.0, None, 1000);
        let (next, t) = advance(&stopped, 1.0, &reading(9010, true, Some(9000), Some(5000)));
        is(t, 4010.0, 10.0);
        assert_eq!(next.run_start, Some(9000));
        // not running, and no start given
        let (_, t) = advance(&stopped, 1.0, &reading(9000, false, None, Some(5000)));
        is(t, 4000.0, 0.0);
        // running, and no start given: all of the gap, once
        let (_, t) = advance(&stopped, 1.0, &reading(9000, true, None, Some(5000)));
        is(t, 8000.0, 0.0);
    }

    /// A sandbox that runs now and stopped since the last reading has started
    /// again, though the start given is an old one: the gap is not measured.
    #[test]
    fn a_stop_in_the_gap_of_a_running_sandbox_is_a_break_whatever_the_start_says() {
        let open = meter(0.0, Some((1000, 4000)), 5000);
        let (_, t) = advance(&open, 1.0, &reading(9000, true, Some(900), Some(6000)));
        is(t, 8000.0, 4000.0);
    }

    /// A run open at the last reading, and started again since: the run ended at
    /// the latest at the new start (when, is not known), and the new run counts
    /// from its start.
    #[test]
    fn a_run_open_at_the_last_reading_then_started_again_ends_at_most_at_the_new_start() {
        let open = meter(0.0, Some((1000, 4000)), 5000);
        let (next, t) = advance(&open, 1.0, &reading(9000, true, Some(8000), None));
        is(t, 8000.0, 5000.0);
        assert_eq!(next.run_start, Some(8000));
    }

    /// The same with the provider's stop before that start: the time it stood
    /// still between the two is not charged. The last reading before a stop is
    /// often missing (a run's end, its stop, and the next run an hour later).
    #[test]
    fn a_run_stopped_and_started_again_between_readings_is_not_charged_for_the_pause() {
        let open = meter(0.0, Some((1000, 4000)), 5000);
        let (next, t) = advance(&open, 1.0, &reading(9000, true, Some(8000), Some(6000)));
        is(t, 6000.0, 5000.0);
        assert_eq!(next.run_start, Some(8000));
        // a stop dated after that start is not the end of the run before it
        let (_, t) = advance(&open, 1.0, &reading(9000, true, Some(8000), Some(8500)));
        is(t, 8000.0, 5000.0);
    }

    /// A run open at the last reading and stopped since, with the start unbroken
    /// from the last reading: measured to its stop.
    #[test]
    fn a_run_stopped_since_is_measured_to_its_stop_when_unbroken() {
        let (_, t) = advance(
            &meter(0.0, Some((1000, 4000)), 5000),
            1.0,
            &reading(9000, false, Some(900), Some(6000)),
        );
        is(t, 5000.0, 5000.0);
    }

    /// The same stop, without an unbroken record: the stop is known, the run
    /// between the last reading and it is at most.
    #[test]
    fn a_run_stopped_since_without_an_unbroken_record_is_at_most_in_the_gap() {
        let (_, known) = advance(
            &meter(0.0, Some((1000, 4000)), 5000),
            1.0,
            &reading(9000, false, None, Some(6000)),
        );
        is(known, 5000.0, 4000.0);
        let (_, unknown) = advance(
            &meter(0.0, Some((1000, 4000)), 5000),
            1.0,
            &reading(9000, false, None, None),
        );
        is(unknown, 8000.0, 4000.0);
    }

    /// Readings in a row: each gap is measured only while the record is unbroken,
    /// and a restart between readings ends the run at most at the restart.
    #[test]
    fn a_running_sandbox_measures_each_gap_only_while_unbroken() {
        let (a, t1) = advance(
            &meter(0.0, None, 1000),
            1.0,
            &reading(2000, true, None, None),
        );
        is(t1, 1000.0, 0.0);
        let (b, t2) = advance(&a, 1.0, &reading(3000, true, Some(900), None));
        is(t2, 2000.0, 1000.0);
        let (c, t3) = advance(&b, 1.0, &reading(4000, true, None, None));
        is(t3, 3000.0, 1000.0);
        let (_, t4) = advance(&c, 1.0, &reading(5000, true, Some(4500), None));
        is(t4, 4000.0, 1500.0);
    }

    /// Every order of the four times for a run open at the last reading (1000)
    /// and now (2000): the provider's start and stop each before the last
    /// reading, in the gap, at either end, or after now, or absent; running or
    /// not; no run, a run at most, a run measured from 500. Each reading after
    /// it, one more second on, is never less than the one before, and the
    /// measured never above the highest.
    #[test]
    fn every_order_of_the_four_times_keeps_the_measured_within_the_highest() {
        let times = [
            None,
            Some(900),
            Some(1000),
            Some(1001),
            Some(1500),
            Some(2000),
            Some(2003),
        ];
        let opens = [None, Some((500, 500)), Some((1000, 0))];
        for &open in &opens {
            for running in [true, false] {
                for &start in &times {
                    for &stop in &times {
                        let base = meter(0.0, open, 1000);
                        let (first_m, first) =
                            advance(&base, 1.0, &reading(2000, running, start, stop));
                        let (_, second) =
                            advance(&first_m, 1.0, &reading(3000, running, start, stop));
                        for t in [first, second] {
                            assert!(
                                t.measured >= -1e-9 && t.measured <= t.high + 1e-9,
                                "{open:?} {running} {start:?} {stop:?}: {t:?}"
                            );
                        }
                        assert!(
                            second.high >= first.high - 1e-9,
                            "{open:?} {running} {start:?} {stop:?}"
                        );
                        assert!(
                            second.measured >= first.measured - 1e-9,
                            "{open:?} {running} {start:?} {stop:?}"
                        );
                    }
                }
            }
        }
    }

    /// Histories made up at random, read as a provider gives them: its latest
    /// start (or none) and its latest stop. At every reading, the time the
    /// sandbox really ran lies between the measured and the highest. A gap holds
    /// up to three starts and stops, all that the two times can show.
    #[test]
    fn the_time_it_really_ran_lies_between_the_measured_and_the_highest() {
        let mut seed = 0x2545_F491_4F6C_DD1Du64;
        let mut roll = |n: u64| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed % n
        };
        for round in 0..4000 {
            let gives_start = round % 2 == 0;
            let (mut now, mut on, mut ran) = (1000u64, false, 0u64);
            let (mut started, mut stopped) = (None, None);
            let mut m = Meter::new(now);
            for _ in 0..8 {
                let last = now;
                now += 5 + roll(60);
                let mut turns: Vec<u64> =
                    (0..roll(4)).map(|_| last + 1 + roll(now - last)).collect();
                turns.sort_unstable();
                turns.dedup();
                let mut from = last;
                for t in turns {
                    if on {
                        ran += t - from;
                        stopped = Some(t);
                    } else {
                        started = Some(t);
                    }
                    on = !on;
                    from = t;
                }
                if on {
                    ran += now - from;
                }
                let r = reading(now, on, started.filter(|_| gives_start), stopped);
                let (next, t) = advance(&m, 1.0, &r);
                assert!(
                    t.measured <= ran as f64 + 1e-9 && ran as f64 <= t.high + 1e-9,
                    "it ran {ran}: {t:?} after {r:?} on {m:?}"
                );
                m = next;
            }
        }
    }

    /// A meter file written before the measured figures existed: its closed runs
    /// are measured, and its open run is at most.
    #[test]
    fn a_meter_file_from_before_the_measured_figures_reads_as_it_was() {
        let old = json!({"banked_usd": 12.5, "run_start": 900, "last_seen": 1000});
        let m = Meter::from_json(&old, 0).unwrap();
        assert!(close(m.banked_measured, 12.5));
        assert_eq!(m.run_measured, 0);
        let (_, t) = advance(&m, 1.0, &reading(1010, true, None, None));
        is(t, 122.5, 12.5);
        assert_eq!(Meter::from_json(&m.to_json(), 0).unwrap(), m);
    }

    /// Any readings at all: the highest and the measured only grow, the measured
    /// is never above the highest, and the gap between them never shrinks.
    #[test]
    fn whatever_the_readings_the_figures_only_grow_and_the_measured_stays_within_the_highest() {
        fn step(s: &mut u64) -> u64 {
            *s ^= *s << 13;
            *s ^= *s >> 7;
            *s ^= *s << 17;
            *s
        }
        fn near(s: &mut u64, now: u64) -> Option<u64> {
            match step(s) % 4 {
                0 => None,
                _ => Some((now + step(s) % 50).saturating_sub(step(s) % 700)),
            }
        }
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        for _ in 0..400 {
            let rate = (step(&mut seed) % 200 + 1) as f64 / 100.0;
            let mut now = 1000 + step(&mut seed) % 100;
            let mut m = meter(0.0, None, now);
            let mut prev = Totals::default();
            for _ in 0..15 {
                now += step(&mut seed) % 400;
                let started = near(&mut seed, now);
                let stopped = near(&mut seed, now);
                let running = step(&mut seed).is_multiple_of(2);
                let (next, t) = advance(&m, rate, &reading(now, running, started, stopped));
                assert!(t.measured >= -1e-9 && t.measured <= t.high + 1e-9, "{t:?}");
                assert!(
                    t.high >= prev.high - 1e-9,
                    "highest fell: {prev:?} -> {t:?}"
                );
                assert!(
                    t.measured >= prev.measured - 1e-9,
                    "measured fell: {prev:?} -> {t:?}"
                );
                assert!(
                    t.high - t.measured >= prev.high - prev.measured - 1e-9,
                    "gap shrank: {prev:?} -> {t:?}"
                );
                prev = t;
                m = next;
            }
        }
    }
}
