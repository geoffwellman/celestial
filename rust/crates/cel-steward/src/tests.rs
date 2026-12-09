use super::*;

/// The bash tick's order, every line it timed (lib/steward.sh cmd_steward
/// before the port), plus the untimed reap-window check and the native-only
/// ci_runners after the ready tickets, mem_restart after the memory sweep and
/// dead_agents after the roster is read.
#[test]
fn steps_run_in_the_bash_ticks_order() {
    let names: Vec<&str> = STEPS.iter().map(|s| s.name).collect();
    assert_eq!(
        names,
        [
            "yaml_warm",
            "rex_generation",
            "rex_upgrade",
            "rex_agents_down",
            "lane_duplicates",
            "reap_window",
            "gc",
            "box",
            "agent_list",
            "dead_agents",
            "sample",
            "held_prs_load",
            "review_sweep",
            "solo_sweep",
            "team_sweep",
            "clear_dead_panes",
            "root_unread",
            "afk_sweep",
            "blocked_agents",
            "mail_sweep",
            "page_feedback",
            "checkpoint_labels",
            "pipeline_runs",
            "update_check",
            "ready_tickets",
            "ci_runners",
            "quota",
            "subscriptions",
            "orch_pool",
            "usage_pace",
            "memory",
            "mem_restart",
            "orphans",
            "services",
            "suite_lock",
            "servers",
            "orphan_servers",
            "orchestrators",
            "inbox_hooks",
            "sessions_note_roster",
            "stale_orchestrators",
            "serve_sweep",
            "preview_sweep",
            "unledgered_report",
            "build_daemons",
            "fleet_cache_warm",
        ]
    );
    let gated: Vec<(&str, Gate)> = STEPS
        .iter()
        .filter(|s| s.gate != Gate::Always)
        .map(|s| (s.name, s.gate))
        .collect();
    assert_eq!(
        gated,
        [
            ("rex_upgrade", Gate::Due("1800", "rex-upgrade")),
            ("gc", Gate::Gc),
            ("box", Gate::Gc),
            (
                "checkpoint_labels",
                Gate::Every(Some(("CEL_STEWARD_CHECKPOINT_LABELS_SECS", "3600")))
            ),
            ("update_check", Gate::Due("86400", "cel-update-check")),
            (
                "ready_tickets",
                Gate::Every(Some(("CEL_STEWARD_READY_SECS", "900")))
            ),
            (
                "ci_runners",
                Gate::Every(Some(("CEL_STEWARD_RUNNERS_SECS", "600")))
            ),
            ("stale_orchestrators", Gate::Every(None)),
            ("preview_sweep", Gate::Every(None)),
            ("unledgered_report", Gate::Every(None)),
        ]
    );
}

/// Every step of the tick says what it reads and writes: one that does not
/// shares everything, and could never run beside another.
#[test]
fn every_step_declares_what_it_reads_and_writes() {
    let undeclared: Vec<&str> = STEPS
        .iter()
        .filter(|s| s.uses.is_none())
        .map(|s| s.name)
        .collect();
    assert_eq!(undeclared, Vec::<&str>::new());
}

/// Two steps marked to run together are refused when one writes what the
/// other reads or writes - the state file, the mailboxes, anything - or when
/// one declares nothing or needs the tick's shell; declared apart, the same
/// pair is accepted.
#[test]
fn steps_that_share_a_write_cannot_run_side_by_side() {
    use uses::{refusal, Refusal, Res::*};
    let dead = n("dead_agents", Native::DeadAgents).uses(&[Roster], &[Shell, State, Mail]);
    let afk = n("afk_sweep", Native::AfkSweep).uses(&[Config], &[Shell, Mail]);
    let sample = n("sample", Native::Sample).uses(&[Roster], &[Samples]);
    let blocked = n("blocked_agents", Native::BlockedAgents).uses(&[Roster], &[]);
    assert_eq!(
        refusal(&[dead, sample.beside(), afk, blocked.beside()]),
        None
    );
    // both write the steward's state file
    let writes_state = n("sample", Native::Sample).uses(&[Roster], &[Samples, State]);
    assert_eq!(
        refusal(&[dead, writes_state.beside()]),
        Some(Refusal::Shared {
            earlier: 0,
            later: 1,
            res: State
        })
    );
    // one reads the mail the other writes
    let reads_mail = n("blocked_agents", Native::BlockedAgents).uses(&[Roster, Mail], &[]);
    assert_eq!(
        refusal(&[afk, reads_mail.beside()]),
        Some(Refusal::Shared {
            earlier: 0,
            later: 1,
            res: Mail
        })
    );
    // two steps beside the same one, sharing between themselves
    let reads_samples = n("blocked_agents", Native::BlockedAgents).uses(&[Samples], &[]);
    assert_eq!(
        refusal(&[afk, sample.beside(), reads_samples.beside()]),
        Some(Refusal::Shared {
            earlier: 1,
            later: 2,
            res: Samples
        })
    );
    // what a step may reach unnamed is shared with everything it meets
    let anything = n("pipeline_runs", Native::Memory).uses(&[Unknown], &[Shell, Unknown]);
    assert_eq!(
        refusal(&[anything, blocked.beside()]),
        Some(Refusal::Shared {
            earlier: 0,
            later: 1,
            res: Unknown
        })
    );
    assert_eq!(
        refusal(&[afk, n("blocked_agents", Native::BlockedAgents).beside()]),
        Some(Refusal::Undeclared(1))
    );
    assert_eq!(
        refusal(&[n("afk_sweep", Native::AfkSweep), blocked.beside()]),
        Some(Refusal::Undeclared(0))
    );
    // a step that asks bash, or is gated by it, needs the tick's shell
    let memory = n("memory", Native::Memory).uses(&[Procs], &[Mail]);
    assert_eq!(
        refusal(&[sample, memory.beside()]),
        Some(Refusal::NeedsShell(1))
    );
    let every = gated(blocked, Gate::Every(None));
    assert_eq!(
        refusal(&[afk, every.beside()]),
        Some(Refusal::NeedsShell(1))
    );
}

/// Steps beside another run while it runs, each on a thread of its own; what
/// each says is held for its turn, in order, with how it ended.
#[test]
fn steps_beside_another_run_at_the_same_time_and_are_said_in_order() {
    let (started, seen) = std::sync::mpsc::channel();
    let sides: Vec<Side> = vec![
        (
            "first",
            Box::new(move || {
                out("first says\n");
                started.send(()).unwrap();
                End::Ok
            }),
        ),
        (
            "second",
            Box::new(|| {
                out("second says\n");
                End::Fail(3)
            }),
        ),
    ];
    // the step here waits to see the first one beside it start: run one
    // after the other, it would wait in vain
    let (overlapped, held) = together(sides, || {
        seen.recv_timeout(std::time::Duration::from_secs(10))
            .is_ok()
    });
    assert!(overlapped, "a step beside another did not run while it ran");
    let said: Vec<(&str, &str)> = held.iter().map(|h| (h.name, h.said.as_str())).collect();
    assert_eq!(
        said,
        [("first", "first says\n"), ("second", "second says\n")]
    );
    assert!(matches!(held[0].end, End::Ok));
    assert!(matches!(held[1].end, End::Fail(3)));
}

/// A step beside another that fails still ends the tick with its status
/// once its group is done, and nothing after the group runs; a failing step
/// earlier in the group's order is the status whatever the later one did.
#[test]
fn a_failing_step_beside_another_ends_the_tick_after_its_group() {
    let root = std::env::temp_dir().join(format!("cel-steward-beside-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("lib")).unwrap();
    let log = root.join("log");
    std::fs::write(root.join("lib/common.sh"), "").unwrap();
    std::fs::write(
        root.join("lib/bridge.sh"),
        include_str!("../../../../lib/bridge.sh"),
    )
    .unwrap();
    std::fs::write(
        root.join("lib/steward.sh"),
        format!(
            "L={}\na_step() {{ echo a >> \"$L\"; }}\nc_step() {{ echo c >> \"$L\"; }}\n\
             bad_step() {{ echo bad >> \"$L\"; false; }}\n",
            log.display()
        ),
    )
    .unwrap();
    let blocked = n("blocked_agents", Native::BlockedAgents)
        .uses(&[Res::Roster], &[])
        .beside();
    // a roster that is not JSON: the blocked-agents step fails with jq's 2
    let mut tick = Tick::new(Bridge::spawn(&root, &["steward"]).unwrap(), false);
    tick.agents = "{".into();
    let a = b("a", "a_step").uses(&[], &[Res::Shell]);
    assert_eq!(tick.run(&[a, blocked, b("c", "c_step")]), 2);
    assert_eq!(std::fs::read_to_string(&log).unwrap(), "a\n");
    tick.b.close();
    let mut tick = Tick::new(Bridge::spawn(&root, &["steward"]).unwrap(), false);
    tick.agents = "{".into();
    let bad = b("bad", "bad_step").uses(&[], &[Res::Shell]);
    assert_eq!(tick.run(&[bad, blocked, b("c", "c_step")]), 1);
    assert_eq!(std::fs::read_to_string(&log).unwrap(), "a\nbad\n");
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn blocked_agents_named_as_the_jq_pipeline_named_them() {
    let a = r#"{"result":{"agents":[{"pane_id":"w:1","cwd":"/a b","agent_status":"blocked"},{"pane_id":"w:2","cwd":"/c","agent_status":"idle"}]}}"#;
    assert_eq!(
        blocked(a).unwrap(),
        ["BLOCKED agent in w:1 (/a b) - needs input"]
    );
    assert_eq!(blocked("").unwrap(), Vec::<String>::new());
    assert_eq!(blocked("{").unwrap_err().1, 2);
    assert_eq!(blocked(r#"{"result":{}}"#).unwrap_err().1, 5);
}

#[test]
fn mem_available_reads_kib() {
    let f = std::env::temp_dir().join(format!("cel-steward-meminfo-{}", std::process::id()));
    std::fs::write(&f, "MemTotal: 10 kB\nMemAvailable:    2048 kB\n").unwrap();
    assert_eq!(mem_available(&f), Some(2048));
    std::fs::write(&f, "MemTotal: 10 kB\n").unwrap();
    assert_eq!(mem_available(&f), None);
    std::fs::remove_file(f).unwrap();
}

/// The runner against a stub lib/: a stamp-gated step is stamped only once it
/// succeeded, and a failing step ends the tick with its status, running
/// nothing after it (as the bash tick's `set -e` did).
#[test]
fn a_failing_step_ends_the_tick_unstamped() {
    let root = std::env::temp_dir().join(format!("cel-steward-runner-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("lib")).unwrap();
    let log = root.join("log");
    std::fs::write(root.join("lib/common.sh"), "").unwrap();
    std::fs::write(
        root.join("lib/bridge.sh"),
        include_str!("../../../../lib/bridge.sh"),
    )
    .unwrap();
    std::fs::write(
        root.join("lib/steward.sh"),
        format!(
            "L={}\n_steward_every_due() {{ echo \"due $1\" >> \"$L\"; }}\n\
             _steward_every_done() {{ echo \"done $1\" >> \"$L\"; }}\n\
             ok_step() {{ echo \"run ok\" >> \"$L\"; }}\n\
             bad_step() {{ echo \"run bad\" >> \"$L\"; false; echo unreachable >> \"$L\"; }}\n",
            log.display()
        ),
    )
    .unwrap();
    let steps = [
        gated(b("a", "ok_step"), Gate::Every(None)),
        gated(b("b", "bad_step"), Gate::Every(None)),
        b("c", "ok_step"),
    ];
    let bridge = Bridge::spawn(&root, &["steward"]).unwrap();
    let mut tick = Tick::new(bridge, false);
    assert_eq!(tick.run(&steps), 1);
    assert_eq!(
        std::fs::read_to_string(&log).unwrap(),
        "due a\nrun ok\ndone a\ndue b\nrun bad\n"
    );
    std::fs::remove_dir_all(root).unwrap();
}

/// A step that leaves a long-lived child behind (`sleep 300 &`) does not
/// keep the tick, or its claim, alive.
#[test]
fn a_background_child_lets_the_tick_end_and_release_its_claim() {
    let root = std::env::temp_dir().join(format!("cel-steward-bg-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("lib")).unwrap();
    let pid = root.join("pid");
    std::fs::write(root.join("lib/common.sh"), "").unwrap();
    std::fs::write(
        root.join("lib/bridge.sh"),
        include_str!("../../../../lib/bridge.sh"),
    )
    .unwrap();
    std::fs::write(
        root.join("lib/steward.sh"),
        format!(
            "bg_step() {{ sleep 300 & printf '%s' \"$!\" > {}; }}\n",
            pid.display()
        ),
    )
    .unwrap();
    let lock = root.join("tick.lock");
    let held = match claim::take(&lock, std::time::Duration::from_secs(5)) {
        claim::Claim::Held(h) => h,
        _ => panic!("no claim"),
    };
    let t = Instant::now();
    let mut tick = Tick::new(Bridge::spawn(&root, &["steward"]).unwrap(), false);
    assert_eq!(tick.run(&[b("bg", "bg_step")]), 0);
    tick.b.close();
    drop(held);
    assert!(
        t.elapsed() < std::time::Duration::from_secs(5),
        "the tick waited for a background child"
    );
    assert_eq!(std::fs::read_to_string(&lock).unwrap(), "");
    let _ = std::process::Command::new("kill")
        .arg(std::fs::read_to_string(&pid).unwrap().trim())
        .status();
    std::fs::remove_dir_all(root).unwrap();
}
