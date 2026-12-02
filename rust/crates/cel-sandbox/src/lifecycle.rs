//! `cel sandbox-lifecycle`: the lifecycle unit (systemd/cel-sandbox-lifecycle.service).
//! It holds the provider keys (its EnvironmentFile) and accepts no inbound
//! connections. In R3a it runs one task, the reaper, every
//! `CEL_SANDBOX_REAP_SECS` (default 300); the relay tasks join it in R3b.
//! It pings the systemd watchdog and touches its heartbeat every 15 s, so a
//! wedged pass gets the unit restarted.

use std::cell::Cell;
use std::rc::Rc;
use std::time::{Duration, Instant};

use crate::{notify, reaper};

pub const UNIT: &str = "cel-sandbox-lifecycle";

pub fn main(args: &[String]) -> i32 {
    if !args.is_empty() {
        eprintln!("usage: cel sandbox-lifecycle");
        return 2;
    }
    let every = Duration::from_secs(
        std::env::var("CEL_SANDBOX_REAP_SECS")
            .ok()
            .and_then(|v| v.parse().ok())
            .filter(|&n| n > 0)
            .unwrap_or(300),
    );
    let rt = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("cel sandbox-lifecycle: {e}");
            return 1;
        }
    };
    let tasks = tokio::task::LocalSet::new();
    rt.block_on(tasks.run_until(async move {
        notify::sd_notify("READY=1");
        notify::beat(UNIT);
        // When the running pass started; None between passes.
        let busy: Rc<Cell<Option<Instant>>> = Rc::new(Cell::new(None));
        // The reaper task: one pass at a time, a slow pass delays the next
        // and never overlaps it. Every provider call inside has a deadline.
        let b = busy.clone();
        let reaper_task = tokio::task::spawn_local(async move {
            let mut reap = tokio::time::interval(every);
            reap.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                reap.tick().await;
                b.set(Some(Instant::now()));
                let rep = reaper::pass(&reaper::Opts::default()).await;
                b.set(None);
                match serde_json::to_string(&rep) {
                    Ok(s) => eprintln!("cel sandbox-lifecycle: reap {s}"),
                    Err(e) => eprintln!("cel sandbox-lifecycle: reap report: {e}"),
                }
            }
        });
        // The watchdog is pinged only while the reaper is alive and its pass
        // (if one is running) is younger than PASS_MAX: a reaper that died
        // ends the process, and a wedged one stops the pings, so systemd
        // restarts the unit either way.
        let mut beat = tokio::time::interval(Duration::from_secs(15));
        loop {
            beat.tick().await;
            if reaper_task.is_finished() {
                eprintln!("cel sandbox-lifecycle: the reaper task ended - exiting so systemd restarts the unit");
                return 1;
            }
            if busy.get().is_none_or(|t| t.elapsed() < PASS_MAX) {
                notify::beat(UNIT);
            }
        }
    }))
}

/// The longest a reaper pass may run before the watchdog stops being fed.
const PASS_MAX: Duration = Duration::from_secs(900);
