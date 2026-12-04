//! `cel sandbox-lifecycle`: the lifecycle unit (systemd/cel-sandbox-lifecycle.service).
//! It holds the provider keys (its EnvironmentFile) and accepts no inbound
//! connections. It runs:
//! * the reaper, every `CEL_SANDBOX_REAP_SECS` (default 300);
//! * the mail relays (relay.rs): one task per running agent sandbox;
//! * the model links (link.rs): one task per running sandbox with a model
//!   token;
//! * the mail wake (agentlife.rs): a stopped agent sandbox whose agent has
//!   mail waiting is resumed and its runtime started again.
//!
//! Each kind of task is started and ended by its own supervisor, which looks
//! at the receipts every `CEL_SANDBOX_RELAY_SECS` (default 5). A task that
//! ends or fails is that sandbox's alone; its supervisor starts it again
//! next look.
//!
//! It pings the systemd watchdog and touches its heartbeat every 15 s, so a
//! wedged reaper pass or a dead supervisor gets the unit restarted.

use std::cell::Cell;
use std::collections::{BTreeSet, HashMap};
use std::future::Future;
use std::rc::Rc;
use std::time::{Duration, Instant};

use crate::receipt::Receipt;
use crate::{agentlife, link, notify, reaper, receipt, relay};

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
        let relays = tokio::task::spawn_local(supervise(relay::relayable, relay::run, |_| {}));
        let links = tokio::task::spawn_local(supervise(link::linkable, link::run, link::forget));
        let mail_wake = tokio::task::spawn_local(agentlife::wake_on_mail());
        // The watchdog is pinged only while the reaper and the supervisors
        // are alive and a reaper pass (if one is running) is younger than
        // PASS_MAX: a task that died ends the process, and a wedged pass
        // stops the pings, so systemd restarts the unit.
        let mut beat = tokio::time::interval(Duration::from_secs(15));
        loop {
            beat.tick().await;
            if reaper_task.is_finished()
                || relays.is_finished()
                || links.is_finished()
                || mail_wake.is_finished()
            {
                eprintln!("cel sandbox-lifecycle: the reaper or a supervisor ended - exiting so systemd restarts the unit");
                return 1;
            }
            if busy.get().is_none_or(|t| t.elapsed() < PASS_MAX) {
                notify::beat(UNIT);
            }
        }
    }))
}

/// A supervisor: a task (`run`) for each sandbox whose receipt is `wanted`;
/// one whose sandbox no longer is is ended (and `ended` told), one that
/// ended by itself is started again.
async fn supervise<F, T>(wanted: fn(&Receipt) -> bool, run: F, ended: fn(&str))
where
    F: Fn(String) -> T,
    T: Future<Output = ()> + 'static,
{
    let mut tasks: HashMap<String, tokio::task::JoinHandle<()>> = HashMap::new();
    let mut look = tokio::time::interval(relay::every());
    look.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        look.tick().await;
        let live: BTreeSet<String> = receipt::all()
            .0
            .into_iter()
            .filter(wanted)
            .map(|r| r.id)
            .collect();
        tasks.retain(|id, t| {
            if !live.contains(id) {
                t.abort();
                ended(id);
                return false;
            }
            !t.is_finished()
        });
        for id in live {
            tasks
                .entry(id.clone())
                .or_insert_with(|| tokio::task::spawn_local(run(id)));
        }
    }
}

/// The longest a reaper pass may run before the watchdog stops being fed.
const PASS_MAX: Duration = Duration::from_secs(900);
