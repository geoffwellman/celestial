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
