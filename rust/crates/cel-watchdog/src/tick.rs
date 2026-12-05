//! One tick: is the owner's user manager up? If not, start it and hand off.
//!
//! 1. `systemctl --user -M <owner>@ is-system-running` asks the owner's own
//!    manager over its bus (`<owner>@` is `<owner>@.host`, systemctl(1)).
//!    Any answer in [`UP`] - `degraded` included: a failed unit is not a dead
//!    manager - ends the tick silently.
//! 2. Otherwise `systemctl is-active user@<uid>.service`. An ACTIVE unit whose
//!    manager does not answer is left alone and logged: restarting it would
//!    end every session the owner has, so that is never automatic.
//! 3. An inactive unit is started (`systemctl start user@<uid>.service`), the
//!    tick waits up to 30 s for the manager to answer, then hands off:
//!    `runuser -u <owner> -- /usr/bin/env XDG_RUNTIME_DIR=/run/user/<uid>
//!    <cel_root>/bin/cel dash --ensure`, and the same for `pages --ensure`.
//!    A failed hand-off is reported and does not fail the tick.
//! 4. While the manager answers, `systemctl --user -M <owner>@ show
//!    cel-steward.timer` asks after the steward's timer: loaded but not
//!    active (stopped, killed), or last triggered over [`STALE_SECS`] ago,
//!    and the tick hands it to the owner's `cel steward guard check` through
//!    `runuser` - which judges it by the timer's own interval, restarts it
//!    and files one notice. Not installed, or fine: nothing runs.
//!
//! Every command is a root-owned system binary named by absolute path, run
//! with an empty environment (bar PATH and LANG), stdin closed, in `/`.

use crate::conf::{self, Conf};
use crate::sys::System;
use std::process::{Command, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const SYSTEM_PATH: &str = "/usr/sbin:/usr/bin:/sbin:/bin";
const SYSTEMCTL: &str = "/usr/bin/systemctl";
const RUNUSER: &str = "/usr/sbin/runuser";
/// `is-system-running` answers that mean the manager is there.
pub const UP: [&str; 5] = [
    "running",
    "degraded",
    "starting",
    "initializing",
    "maintenance",
];
const WAIT_UP: Duration = Duration::from_secs(30);
const JOBS: [[&str; 2]; 2] = [["dash", "--ensure"], ["pages", "--ensure"]];
const STEWARD_TIMER: &str = "cel-steward.timer";
/// How old the steward timer's last trigger may be before the owner's check
/// is asked: three of its default five-minute intervals. The check itself
/// reads the installed interval, so a longer one is only asked, not repaired.
pub const STALE_SECS: u64 = 15 * 60;
/// How long a timer that became active (was restarted) counts as repaired:
/// restarting leaves LastTriggerUSec as it was, and its first tick comes a
/// minute (+30s accuracy) later, so asking again inside this window would
/// restart it again and reset that countdown. lib/steward_timer.sh's
/// STEWARD_TIMER_REPAIR_GRACE too.
pub const REPAIR_GRACE_SECS: u64 = 180;

#[derive(Debug, PartialEq)]
pub enum Timer {
    /// Not installed, or firing: nothing to do.
    Fine,
    /// Stopped, or quiet too long: ask the owner's `cel steward guard check`.
    Ask,
}

fn field<'a>(show: &'a str, key: &str) -> &'a str {
    show.lines()
        .find_map(|l| l.strip_prefix(key).and_then(|r| r.strip_prefix('=')))
        .unwrap_or("")
}

/// The steward timer's state from `systemctl show --timestamp=unix -p
/// LoadState -p ActiveState -p ActiveEnterTimestamp -p LastTriggerUSec`, at
/// `now` (unix seconds). Active for under [`REPAIR_GRACE_SECS`]: a repair
/// whose first tick is still due, never asked again.
pub fn timer_verdict(show: &str, now: u64) -> Timer {
    let unix = |key: &str| {
        field(show, key)
            .strip_prefix('@')
            .and_then(|s| s.parse::<u64>().ok())
    };
    if field(show, "LoadState") != "loaded" {
        return Timer::Fine;
    }
    if field(show, "ActiveState") != "active" {
        return Timer::Ask;
    }
    if unix("ActiveEnterTimestamp").is_some_and(|t| now.saturating_sub(t) < REPAIR_GRACE_SECS) {
        return Timer::Fine;
    }
    match unix("LastTriggerUSec") {
        Some(t) if now.saturating_sub(t) > STALE_SECS => Timer::Ask,
        _ => Timer::Fine,
    }
}

#[derive(Debug, PartialEq)]
pub enum Action {
    /// The manager answers: nothing to do.
    None,
    /// The unit is active but its manager does not answer: log, never restart.
    LeaveActive,
    /// The unit is down: start it and hand off.
    Start,
}

pub fn decide(state: &str, unit_active: impl FnOnce() -> bool) -> Action {
    if UP.contains(&state) {
        Action::None
    } else if unit_active() {
        Action::LeaveActive
    } else {
        Action::Start
    }
}

/// The `runuser` argv that runs `<cel_root>/bin/cel <job…>` as the owner.
pub fn handoff_argv(conf: &Conf, job: &[&str]) -> Vec<String> {
    let mut argv = vec![
        "-u".to_string(),
        conf.owner.clone(),
        "--".into(),
        "/usr/bin/env".into(),
        format!("XDG_RUNTIME_DIR=/run/user/{}", conf.uid),
        format!("{}/bin/cel", conf.cel_root.trim_end_matches('/')),
    ];
    argv.extend(job.iter().map(|s| s.to_string()));
    argv
}

fn command(sys: &System, program: &str) -> Command {
    let mut c = Command::new(sys.path(program));
    c.env_clear()
        .env("PATH", SYSTEM_PATH)
        .env("LANG", "C")
        .current_dir("/")
        .stdin(Stdio::null());
    c
}

/// The manager's own answer, or `unreachable` when systemctl printed none.
fn manager_state(sys: &System, conf: &Conf) -> String {
    let out = command(sys, SYSTEMCTL)
        .args([
            "--user",
            "-M",
            &format!("{}@", conf.owner),
            "is-system-running",
        ])
        .stderr(Stdio::null())
        .output();
    match out {
        Ok(o) => {
            let s = String::from_utf8_lossy(&o.stdout).trim().to_string();
            if s.is_empty() {
                "unreachable".into()
            } else {
                s
            }
        }
        Err(_) => "unreachable".into(),
    }
}

fn unit_active(sys: &System, unit: &str) -> bool {
    command(sys, SYSTEMCTL)
        .args(["is-active", "--quiet", unit])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

pub fn run(sys: &System) -> u8 {
    let conf = match conf::load(sys) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("cel-watchdog: {e}");
            return 2;
        }
    };
    let unit = format!("user@{}.service", conf.uid);
    let state = manager_state(sys, &conf);
    match decide(&state, || unit_active(sys, &unit)) {
        Action::None => {
            steward_timer(sys, &conf);
            return 0;
        }
        Action::LeaveActive => {
            eprintln!(
                "cel-watchdog: {unit} is active but the manager for {} does not answer ({state}); left alone - restarting it would end every session",
                conf.owner
            );
            return 0;
        }
        Action::Start => {}
    }
    println!(
        "cel-watchdog: the user manager for {} is down ({state}): starting {unit}",
        conf.owner
    );
    let started = command(sys, SYSTEMCTL)
        .args(["start", &unit])
        .status()
        .is_ok_and(|s| s.success());
    if !started {
        eprintln!("cel-watchdog: systemctl start {unit} failed");
        return 1;
    }
    let deadline = Instant::now() + WAIT_UP;
    while !UP.contains(&manager_state(sys, &conf).as_str()) {
        if Instant::now() >= deadline {
            eprintln!(
                "cel-watchdog: the manager for {} did not answer within {}s; handing off anyway",
                conf.owner,
                WAIT_UP.as_secs()
            );
            break;
        }
        sleep(Duration::from_secs(1));
    }
    for job in JOBS {
        let ok = command(sys, RUNUSER)
            .args(handoff_argv(&conf, &job))
            .status()
            .is_ok_and(|s| s.success());
        if ok {
            println!("cel-watchdog: cel {} done as {}", job.join(" "), conf.owner);
        } else {
            eprintln!(
                "cel-watchdog: cel {} failed as {}",
                job.join(" "),
                conf.owner
            );
        }
    }
    0
}

/// Step 4: the steward's timer, asked of the owner's manager; a stopped or
/// stale one is handed to the owner's `cel steward guard check`. Reported,
/// never a failed tick.
fn steward_timer(sys: &System, conf: &Conf) {
    let out = command(sys, SYSTEMCTL)
        .args([
            "--user",
            "-M",
            &format!("{}@", conf.owner),
            "show",
            STEWARD_TIMER,
            "--timestamp=unix",
            "-p",
            "LoadState",
            "-p",
            "ActiveState",
            "-p",
            "ActiveEnterTimestamp",
            "-p",
            "LastTriggerUSec",
        ])
        .stderr(Stdio::null())
        .output();
    let Ok(o) = out else { return };
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    if timer_verdict(&String::from_utf8_lossy(&o.stdout), now) != Timer::Ask {
        return;
    }
    let job = ["steward", "guard", "check"];
    let ok = command(sys, RUNUSER)
        .args(handoff_argv(conf, &job))
        .status()
        .is_ok_and(|s| s.success());
    if ok {
        println!("cel-watchdog: cel {} done as {}", job.join(" "), conf.owner);
    } else {
        eprintln!(
            "cel-watchdog: cel {} failed as {}",
            job.join(" "),
            conf.owner
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn conf() -> Conf {
        Conf {
            owner: "alice".into(),
            uid: 1000,
            cel_root: "/home/alice/celestial/".into(),
        }
    }

    #[test]
    fn an_answering_manager_needs_nothing() {
        for s in UP {
            assert_eq!(decide(s, || panic!("asked the unit")), Action::None);
        }
    }

    #[test]
    fn a_silent_manager_with_an_active_unit_is_never_restarted() {
        assert_eq!(decide("unreachable", || true), Action::LeaveActive);
        assert_eq!(decide("offline", || true), Action::LeaveActive);
    }

    #[test]
    fn a_down_unit_is_started() {
        for s in ["offline", "unreachable", "stopping", "unknown"] {
            assert_eq!(decide(s, || false), Action::Start);
        }
    }

    #[test]
    fn the_handoff_drops_to_the_owner_before_running_their_cel() {
        assert_eq!(
            handoff_argv(&conf(), &["dash", "--ensure"]),
            [
                "-u",
                "alice",
                "--",
                "/usr/bin/env",
                "XDG_RUNTIME_DIR=/run/user/1000",
                "/home/alice/celestial/bin/cel",
                "dash",
                "--ensure"
            ]
        );
    }

    #[test]
    fn the_steward_timer_is_asked_after_only_when_stopped_or_stale() {
        let now = 10_000;
        let show = |load: &str, active: &str, last: &str| {
            format!("LoadState={load}\nActiveState={active}\nLastTriggerUSec={last}\n")
        };
        // not installed, or firing: nothing
        assert_eq!(
            timer_verdict(&show("not-found", "inactive", ""), now),
            Timer::Fine
        );
        assert_eq!(
            timer_verdict(&show("loaded", "active", "@9700"), now),
            Timer::Fine
        );
        assert_eq!(
            timer_verdict(&show("loaded", "active", "n/a"), now),
            Timer::Fine
        );
        assert_eq!(timer_verdict("", now), Timer::Fine);
        // stopped (killed), or quiet over three intervals: ask
        assert_eq!(
            timer_verdict(&show("loaded", "inactive", "@9700"), now),
            Timer::Ask
        );
        assert_eq!(
            timer_verdict(
                &show("loaded", "active", &format!("@{}", now - STALE_SECS - 1)),
                now
            ),
            Timer::Ask
        );
        assert_eq!(
            timer_verdict(
                &show("loaded", "active", &format!("@{}", now - STALE_SECS)),
                now
            ),
            Timer::Fine
        );
    }

    // Restarting leaves LastTriggerUSec as it was: a timer restarted under
    // REPAIR_GRACE_SECS ago is the repair still pending, never asked again;
    // past the grace with no new trigger, it is asked once more.
    #[test]
    fn a_just_restarted_timer_with_an_old_trigger_is_not_asked_again() {
        let now = 10_000;
        let old = now - STALE_SECS - 600;
        let show = |enter: u64| {
            format!("LoadState=loaded\nActiveState=active\nActiveEnterTimestamp=@{enter}\nLastTriggerUSec=@{old}\n")
        };
        assert_eq!(timer_verdict(&show(now - 60), now), Timer::Fine);
        assert_eq!(
            timer_verdict(&show(now - REPAIR_GRACE_SECS + 1), now),
            Timer::Fine
        );
        assert_eq!(
            timer_verdict(&show(now - REPAIR_GRACE_SECS), now),
            Timer::Ask
        );
        // a stopped timer is asked whatever its enter time
        assert_eq!(
            timer_verdict(
                &format!("LoadState=loaded\nActiveState=inactive\nActiveEnterTimestamp=@{}\nLastTriggerUSec=@{old}\n", now - 60),
                now
            ),
            Timer::Ask
        );
    }
}
