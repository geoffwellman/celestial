use super::*;

/// The steward's gateway look waits for the apply: its gate is the applied file, checked without starting anything.
#[test]
fn gateway_callers_waits_for_an_applied_pools_file() {
    let dir = std::env::temp_dir().join(format!("gwc-applied-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    assert!(!steps::boot::gateway_pools_applied_in(&dir));
    std::fs::write(dir.join("pools-applied.json"), "{}").unwrap();
    assert!(steps::boot::gateway_pools_applied_in(&dir));
    std::fs::remove_dir_all(dir).unwrap();
}

/// The steward's gateway mail goes to root's mailbox (core reads it), and the record that it was sent is written only once the mailbox
/// took it: a mailbox that refuses the mail leaves no record, so the next look tries again.
#[test]
fn gateway_callers_mail_goes_to_root_and_is_recorded_only_once_taken() {
    let root = std::env::temp_dir().join(format!("cel-steward-gwc-mail-{}", std::process::id()));
    let log = root.join("log");
    std::fs::create_dir_all(root.join("lib")).unwrap();
    std::fs::write(root.join("lib/common.sh"), "").unwrap();
    std::fs::write(
        root.join("lib/bridge.sh"),
        include_str!("../../../../lib/bridge.sh"),
    )
    .unwrap();
    std::fs::write(
        root.join("lib/steward.sh"),
        format!(
            "L={}\nregistry_names() {{ echo alpha; }}\n\
             gateway_callers_tick() {{ printf 'mail\\t%s\\tPrograms\\tThe gateway refused one request.\\n' 2026-12-27T00:00:00Z; }}\n\
             gateway_callers_mailed() {{ echo \"recorded $1\" >> \"$L\"; }}\n",
            log.display()
        ),
    )
    .unwrap();
    let inbox = root.join("inbox");
    std::fs::create_dir_all(&inbox).unwrap();
    let mut tick = Tick::new(Bridge::spawn(&root, &["steward"]).unwrap(), false);
    tick.inbox = say::Inbox::at(inbox.clone());
    assert!(steps::boot::gateway_callers_run(&mut tick).is_ok());
    let mailbox = std::fs::read_to_string(tick.inbox.file("alpha")).unwrap();
    assert!(
        mailbox.contains("The gateway refused one request."),
        "{mailbox}"
    );
    assert!(
        mailbox.contains("\"root\""),
        "the mail is not addressed to root: {mailbox}"
    );
    assert_eq!(
        std::fs::read_to_string(&log).unwrap(),
        "recorded 2026-12-27T00:00:00Z\n"
    );
    // a mailbox that refuses the mail: no record, so it is tried again
    std::fs::remove_file(&log).unwrap();
    let blocked = root.join("blocked");
    std::fs::write(&blocked, "not a directory").unwrap();
    let mut tick = Tick::new(Bridge::spawn(&root, &["steward"]).unwrap(), false);
    tick.inbox = say::Inbox::at(blocked);
    assert!(steps::boot::gateway_callers_run(&mut tick).is_ok());
    assert!(
        !log.exists(),
        "the record was written for a mail that was not taken"
    );
    std::fs::remove_dir_all(root).unwrap();
}

/// A cut apply (pools-applying.json) is looked at on every pass, not only at the hourly look: the mail for a cut goes at the next pass. A box
/// with neither record starts nothing: the gate is the file check, before any bash runs.
#[test]
fn gateway_callers_looks_at_a_cut_apply_on_every_pass_and_starts_nothing_without_records() {
    cel_format::mailboxes::keep_files_for_tests();
    let root = std::env::temp_dir().join(format!("cel-steward-gwc-cut-{}", std::process::id()));
    let state = root.join("state");
    let log = root.join("log");
    let inbox = root.join("inbox");
    std::fs::create_dir_all(root.join("lib")).unwrap();
    std::fs::create_dir_all(&state).unwrap();
    std::fs::create_dir_all(&inbox).unwrap();
    std::fs::write(root.join("lib/common.sh"), "").unwrap();
    std::fs::write(
        root.join("lib/bridge.sh"),
        include_str!("../../../../lib/bridge.sh"),
    )
    .unwrap();
    std::fs::write(
        root.join("lib/steward.sh"),
        format!(
            "gateway_callers_tick() {{ echo ticked >> '{}'; }}\n",
            log.display()
        ),
    )
    .unwrap();
    std::env::set_var("CEL_GATEWAY_STATE", &state);
    let mut tick = Tick::new(Bridge::spawn(&root, &["steward"]).unwrap(), false);
    tick.inbox = say::Inbox::at(inbox.clone());
    let _ = steps::boot::gateway_callers(&mut tick);
    assert!(!log.exists(), "a box with neither record started the look");
    std::fs::write(state.join("pools-applying.json"), "{}").unwrap();
    for _ in 0..2 {
        let mut tick = Tick::new(Bridge::spawn(&root, &["steward"]).unwrap(), false);
        tick.inbox = say::Inbox::at(inbox.clone());
        let _ = steps::boot::gateway_callers(&mut tick);
    }
    std::env::remove_var("CEL_GATEWAY_STATE");
    assert_eq!(
        std::fs::read_to_string(&log).unwrap_or_default(),
        "ticked\nticked\n",
        "a cut apply's look is not run on every pass"
    );
    std::fs::remove_dir_all(root).unwrap();
}

/// The bash tick's order, every line it timed (lib/steward.sh cmd_steward
/// before the port), plus the untimed reap-window check and the native-only
/// ci_runners after the ready tickets, mem_restart after the memory sweep and
/// dead_agents after the roster is read, the image rebuild after the
/// pipeline runs, and the gateway's catalog and the tailnet binds after the
/// box's servers. The samples ring comes after the solo sweep, not before the
/// held PR listing: the look begun at the tick's top needs its ten seconds
/// before the sample is written (b268).
#[test]
fn steps_run_in_the_bash_ticks_order() {
    let names: Vec<&str> = STEPS.iter().map(|s| s.name).collect();
    assert_eq!(
        names,
        [
            "yaml_warm",
            "rex_generation",
            "rex_sweep_notice",
            "rex_upgrade",
            "rex_agents_down",
            "lane_duplicates",
            "reap_window",
            "gc",
            "box",
            "agent_list",
            "dead_agents",
            "held_prs_load",
            "review_sweep",
            "solo_sweep",
            "sample",
            "team_sweep",
            "clear_dead_panes",
            "root_unread",
            "afk_sweep",
            "blocked_agents",
            "mail_sweep",
            "loops",
            "stores",
            "decide_return",
            "page_feedback",
            "checkpoint_labels",
            "pipeline_runs",
            "images",
            "qa_record",
            "update_check",
            "update_hold",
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
            "gateway_catalog",
            "gateway_callers",
            "tailnet_binds",
            "orphan_servers",
            "orchestrators",
            "inbox_hooks",
            "old_watchers",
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
            (
                "qa_record",
                Gate::Every(Some(("CEL_STEWARD_QA_RECORD_SECS", "600")))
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

/// The steps that have a timer of their own, and the unit each one's timer
/// runs: a tick passes them by while that timer is active (lib/steward_timer.sh).
#[test]
fn steps_with_their_own_timer_are_gc_and_the_labels() {
    let timed: Vec<(&str, &str)> = STEPS
        .iter()
        .filter_map(|s| s.own_timer.map(|t| (s.name, t.unit)))
        .collect();
    assert_eq!(
        timed,
        [
            ("gc", "cel-steward-gc"),
            ("checkpoint_labels", "cel-steward-labels")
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
/// other reads or writes - the state file, the roster, the mailboxes,
/// anything - or when one declares nothing or needs the tick's shell; the
/// tick's own declarations are used where they show it.
#[test]
fn steps_that_share_a_write_cannot_run_side_by_side() {
    use uses::{refusal, Refusal, Res::*};
    let step = |name: &str| *STEPS.iter().find(|s| s.name == name).unwrap();
    let (afk, blocked, sample) = (step("afk_sweep"), step("blocked_agents"), step("sample"));
    let shared = |earlier, later, res| {
        Some(Refusal::Shared {
            earlier,
            later,
            res,
        })
    };
    assert_eq!(refusal(&[afk, blocked]), None);
    assert_eq!(refusal(&[sample, blocked.beside()]), None);
    // both write the steward's state file
    let writes_state = blocked.uses(&[Roster], &[State]);
    assert_eq!(
        refusal(&[step("mail_sweep"), writes_state]),
        shared(0, 1, State)
    );
    // dead_agents reads the roster again after a restart: the samples, which
    // read it, cannot run beside it
    assert_eq!(
        refusal(&[step("dead_agents"), sample.beside()]),
        shared(0, 1, Roster)
    );
    // one reads the mail the other writes
    let reads_mail = blocked.uses(&[Roster, Mail], &[]);
    assert_eq!(refusal(&[afk, reads_mail]), shared(0, 1, Mail));
    // two steps beside the same one, sharing between themselves
    let reads_samples = blocked.uses(&[Samples], &[]);
    assert_eq!(
        refusal(&[afk, sample.beside(), reads_samples]),
        shared(1, 2, Samples)
    );
    // what a step may reach unnamed is shared with everything it meets
    assert_eq!(
        refusal(&[step("pipeline_runs"), blocked]),
        shared(0, 1, Unknown)
    );
    let undeclared = Step {
        uses: None,
        ..blocked
    };
    assert_eq!(refusal(&[afk, undeclared]), Some(Refusal::Undeclared(1)));
    assert_eq!(
        refusal(&[Step { uses: None, ..afk }, blocked]),
        Some(Refusal::Undeclared(0))
    );
    // a step that asks bash, or is gated by it, needs the tick's shell
    assert_eq!(
        refusal(&[sample, step("memory").beside()]),
        Some(Refusal::NeedsShell(1))
    );
    assert_eq!(
        refusal(&[afk, gated(blocked, Gate::Every(None))]),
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

/// With the serial switch (`CEL_STEWARD_SERIAL=1`), a step marked beside
/// another runs after it, never while it runs: here the samples step, which
/// the step before it watches for in the ring for two seconds. Without the
/// switch the sample lands while that step is still watching. It runs either
/// way.
#[test]
fn the_serial_switch_runs_a_step_beside_another_after_it() {
    cel_format::mailboxes::keep_files_for_tests();
    let root = std::env::temp_dir().join(format!("cel-steward-serial-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("lib")).unwrap();
    std::fs::write(root.join("lib/common.sh"), "").unwrap();
    std::fs::write(
        root.join("lib/bridge.sh"),
        include_str!("../../../../lib/bridge.sh"),
    )
    .unwrap();
    let steps = [
        b("watch", "watch_step").uses(&[], &[Res::Shell]),
        n("sample", Native::Sample)
            .uses(&[Res::Roster], &[Res::Samples])
            .beside(),
    ];
    for (serial, said) in [
        (true, "start\nend\n"),
        (false, "start\nsaw the sample\nend\n"),
    ] {
        let (log, ring) = (
            root.join(format!("log-{serial}")),
            root.join(format!("ring-{serial}")),
        );
        std::fs::write(
            root.join("lib/steward.sh"),
            format!(
                "L={}\nS={}\nwatch_step() {{ echo start >> \"$L\"; for _ in {{1..100}}; do \
                 if [ -s \"$S\" ]; then echo 'saw the sample' >> \"$L\"; break; fi; sleep 0.02; \
                 done; echo end >> \"$L\"; }}\n",
                log.display(),
                ring.display()
            ),
        )
        .unwrap();
        let mut tick = Tick::new(Bridge::spawn(&root, &["steward"]).unwrap(), false);
        tick.agents = r#"{"result":{"agents":[{"cwd":"/a","agent_status":"idle"}]}}"#.into();
        tick.samples = ring.clone();
        assert_eq!(tick.run(&steps, serial), 0);
        tick.b.close();
        assert_eq!(
            std::fs::read_to_string(&log).unwrap(),
            said,
            "serial: {serial}"
        );
        assert_eq!(std::fs::read_to_string(&ring).unwrap().lines().count(), 1);
    }
    std::fs::remove_dir_all(root).unwrap();
}

/// A step beside another that fails still ends the tick with its status
/// once its group is done, and nothing after the group runs; a failing step
/// earlier in the group's order is the status whatever the later one did.
#[test]
fn a_failing_step_beside_another_ends_the_tick_after_its_group() {
    cel_format::mailboxes::keep_files_for_tests();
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
    assert_eq!(tick.run(&[a, blocked, b("c", "c_step")], false), 2);
    assert_eq!(std::fs::read_to_string(&log).unwrap(), "a\n");
    tick.b.close();
    let mut tick = Tick::new(Bridge::spawn(&root, &["steward"]).unwrap(), false);
    tick.agents = "{".into();
    let bad = b("bad", "bad_step").uses(&[], &[Res::Shell]);
    assert_eq!(tick.run(&[bad, blocked, b("c", "c_step")], false), 1);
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
    cel_format::mailboxes::keep_files_for_tests();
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
    assert_eq!(tick.run(&steps, false), 1);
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
    cel_format::mailboxes::keep_files_for_tests();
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
    assert_eq!(tick.run(&[b("bg", "bg_step")], false), 0);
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

/// `--replay-days <n>` goes with `--step loops` and a day count from 1 to 30, and with nothing else: every other form is
/// refused before a claim, a bridge or a file is touched, so this needs no fixture.
#[test]
fn replay_days_is_refused_unless_it_goes_with_the_loops_step_and_a_day_count() {
    let cases: [&[&str]; 7] = [
        &["--replay-days", "7"],
        &["--step", "gc", "--replay-days", "7"],
        &["--step", "loops", "--replay-days", "0"],
        &["--step", "loops", "--replay-days", "31"],
        &["--step", "loops", "--replay-days", "seven"],
        &["--step", "loops", "--replay-days"],
        &["--step", "loops", "--replay-days", "-3"],
    ];
    for case in cases {
        let args: Vec<String> = case.iter().map(|s| s.to_string()).collect();
        assert_eq!(main(&args), 1, "refused: {case:?}");
    }
}
