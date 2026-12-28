//! The controller against real fixture children in a private fake HOME,
//! ported case for case from tools/disk-headroom/test_controller.py. Never
//! invokes the box's own handlers.

mod common;

use cel_disk::controller::{GIB, HANDLERS, TARGET};
use cel_disk::files;
use common::{write_mode, Fx};
use serde_json::{json, Value};
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::PathBuf;
use std::time::Instant;

fn s(v: &[&str]) -> Vec<String> {
    v.iter().map(|x| x.to_string()).collect()
}

const DF: [&str; 5] = ["docker", "system", "df", "--format", "{{json .}}"];
const PS: [&str; 6] = ["docker", "ps", "-a", "--size", "--format", "{{json .}}"];

#[test]
fn threshold_stops_after_each_phase() {
    let fx = Fx::new();
    fx.effect("cel-disk-release-drain", "delta", 5 * GIB);
    assert_eq!(fx.run(None), 0);
    assert_eq!(
        fx.names(),
        s(&["cel-disk-release-drain", "docker", "docker"])
    );
    let state = fx.state();
    let p = &state["producers"]["release-drain"];
    assert_eq!(p["observed_df_delta_bytes"], json!(5 * GIB));
    assert_eq!(p["after_available_bytes"], json!(TARGET));
    assert_eq!(state["docker_facts"]["system_df"]["status"], "ok");
    assert!(state["producers"]
        .get("follow-main-executor-images")
        .is_some());
    assert!(fx.mail("root").is_empty());
    assert!(fx.mail("celestial-disk-cleanup").is_empty());
    assert_eq!(fx.run(None), 0);
    assert_eq!(
        fx.names(),
        s(&[
            "cel-disk-release-drain",
            "docker",
            "docker",
            "docker",
            "docker"
        ])
    );
}

#[test]
fn threshold_after_ordinary_stops_retirement_and_docker() {
    let fx = Fx::new();
    fx.effect("cel-disk-drain", "delta", 5 * GIB);
    assert_eq!(fx.run(None), 0);
    assert_eq!(
        fx.names(),
        s(&[
            "cel-disk-release-drain",
            "cel-disk-drain",
            "docker",
            "docker"
        ])
    );
    assert_eq!(
        fx.state()["producers"]["ordinary-drain"]["after_available_bytes"],
        json!(TARGET)
    );
}

#[test]
fn threshold_after_retirement_stops_docker() {
    let fx = Fx::new();
    fx.effect("cel-disk-retire", "delta", 5 * GIB);
    assert_eq!(fx.run(None), 0);
    assert_eq!(
        fx.names(),
        s(&[
            "cel-disk-release-drain",
            "cel-disk-drain",
            "cel-disk-retire",
            "docker",
            "docker"
        ])
    );
    assert_eq!(
        fx.state()["producers"]["preservation-retire"]["after_available_bytes"],
        json!(TARGET)
    );
}

#[test]
fn threshold_after_docker_records_measured_recovery() {
    let fx = Fx::new();
    fx.effect("docker-sweep", "delta", 5 * GIB);
    assert_eq!(fx.run(None), 0);
    assert_eq!(
        fx.state()["producers"]["docker-sweep"]["after_available_bytes"],
        json!(TARGET)
    );
    assert!(fx.mail("root").is_empty());
}

#[test]
fn healthy_nonretirement_handler_triggers_still_skip() {
    let fx = Fx::new();
    fx.free(TARGET);
    for name in ["release-drain", "ordinary-drain", "docker-sweep"] {
        assert_eq!(fx.run(Some(name)), 0, "{name}");
    }
    assert!(fx.commands().is_empty());
}

#[test]
fn healthy_daily_retirement_runs_reviewed_child_without_probe_or_guard_bypass() {
    let mut fx = Fx::new();
    fx.free(TARGET + GIB);
    fx.env.insert("CEL_RETIRE_MIN_FREE".into(), "0".into());
    fx.env
        .insert("CEL_RETIRE_HOOK_AFTER_COPY".into(), "unsafe".into());
    assert_eq!(fx.run(Some("preservation-retire")), 0);
    assert_eq!(fx.commands(), vec![s(&["cel-disk-retire", "--apply"])]);
    let state = fx.state();
    assert_eq!(state["producers"]["preservation-retire"]["status"], "ok");
    assert_eq!(state["pass_status"], "target-met");
    assert!(state.get("docker_facts").is_none());
    assert_eq!(state["notifications"], json!({}));
    assert_eq!(
        fs::read_to_string(fx.h.join("retire-environment")).unwrap(),
        "CEL_RETIRE_NOTIFY_RECIPIENT=celestial-disk-cleanup\nCEL_RETIRE_MIN_FREE unset\nCEL_RETIRE_HOOK_AFTER_COPY unset\n"
    );
}

#[test]
fn healthy_daily_retirement_keeps_pin_notification_and_lock_gates() {
    let mut fx = Fx::new();
    fx.free(TARGET + GIB);
    let pin = fx.data["handler_sha256"]
        .as_object_mut()
        .unwrap()
        .remove("preservation-retire")
        .unwrap();
    fx.configure();
    assert_eq!(fx.run(Some("preservation-retire")), 1);
    let out = fx.state()["producers"]["preservation-retire"]["output"].clone();
    assert!(
        out.as_str().unwrap().contains("reviewed handler SHA256"),
        "{out}"
    );
    fx.data["handler_sha256"]["preservation-retire"] = pin;
    fx.data
        .insert("retire_notification_version".into(), json!(0));
    fx.configure();
    assert_eq!(fx.run(Some("preservation-retire")), 1);
    let out = fx.state()["producers"]["preservation-retire"]["output"].clone();
    assert!(
        out.as_str().unwrap().contains("lane-notification adapter"),
        "{out}"
    );
    fx.data
        .insert("retire_notification_version".into(), json!(1));
    fx.configure();
    let mut c = fx.controller();
    let lock = hold_lock(&fx);
    assert_eq!(c.run(Some("preservation-retire")).unwrap(), 75);
    drop(lock);
    assert!(fx.commands().is_empty());
    assert_eq!(fx.state()["notifications"], json!({}));
}

fn hold_lock(fx: &Fx) -> fs::File {
    use std::os::fd::AsRawFd;
    let path = fx.h.join(".local/state/cel-disk-headroom/lock");
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let f = fs::OpenOptions::new()
        .append(true)
        .create(true)
        .open(path)
        .unwrap();
    // SAFETY: flock on an open descriptor.
    assert_eq!(
        unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
        0
    );
    f
}

#[test]
fn healthy_daily_retirement_retains_real_child_timeout() {
    let fx = Fx::new();
    fx.free(TARGET + GIB);
    fx.effect("cel-disk-retire", "sleep", 10);
    let mut c = fx.controller_with(3.0, 1.0, 1.0);
    assert_eq!(c.run(Some("preservation-retire")).unwrap(), 1);
    assert_eq!(
        fx.state()["producers"]["preservation-retire"]["status"],
        "timeout"
    );
    assert_eq!(fx.commands(), vec![s(&["cel-disk-retire", "--apply"])]);
    assert_eq!(fx.state()["notifications"], json!({}));
}

fn snapshot(paths: &[PathBuf]) -> Vec<(Vec<u8>, u32, i64, i64)> {
    paths
        .iter()
        .map(|p| {
            let m = fs::metadata(p).unwrap();
            (fs::read(p).unwrap(), m.mode(), m.mtime(), m.mtime_nsec())
        })
        .collect()
}

#[test]
fn healthy_full_pass_refreshes_sources_without_mutation_or_mail() {
    let mut fx = Fx::new();
    let (manifest, data, metadata) = fx.follow_manifest();
    let queue = manifest.with_file_name("release-queue.json");
    fs::write(
        &queue,
        json!({"version": 1, "issuer": "fixture-producer", "generated_at": data["generated_at"],
            "entries": [], "held_count": 0})
        .to_string(),
    )
    .unwrap();
    fx.free(TARGET);
    let mut watched = vec![
        manifest.clone(),
        queue,
        metadata.join("HEAD"),
        PathBuf::from(data["worktree_candidates"][0]["path"].as_str().unwrap()).join(".git"),
        fx.config.clone(),
        fx.h.join("free"),
    ];
    watched.extend(fs::read_dir(&fx.bin).unwrap().map(|e| e.unwrap().path()));
    let before = snapshot(&watched);
    assert_eq!(fx.run(None), 0);
    let state = fx.state();
    assert_eq!(state["pass_status"], "target-met");
    assert_eq!(state["capacity_deficit_bytes"], 0);
    assert_eq!(state["docker_facts"]["system_df"]["status"], "ok");
    assert_eq!(state["docker_facts"]["container_writable"]["status"], "ok");
    assert!(state["docker_facts"]["observed_at"].as_i64() >= state["started_at"].as_i64());
    for name in ["gate-runs", "follow-main-executor-images"] {
        assert_eq!(state["producers"][name]["status"], "observed", "{name}");
        assert!(state["producers"][name]["observed_at"].as_i64() >= state["started_at"].as_i64());
    }
    let follow = &state["producers"]["follow-main-executor-images"];
    assert_eq!(follow["candidate_count"], 1);
    assert_eq!(follow["authorization"], "none");
    assert_eq!(fx.commands(), vec![s(&DF), s(&PS)]);
    assert_eq!(state["notifications"], json!({}));
    assert_eq!(snapshot(&watched), before);
    // Single-handler timer triggers neither duplicate probes nor notifications.
    assert_eq!(fx.run(Some("ordinary-drain")), 0);
    assert_eq!(fx.commands().len(), 2);
    assert_eq!(fx.state()["docker_facts"], state["docker_facts"]);
}

#[test]
fn healthy_full_pass_keeps_diagnostic_failure_explicit_and_silent() {
    let fx = Fx::new();
    fx.free(TARGET);
    fs::write(fx.h.join("fail-docker-facts"), "").unwrap();
    assert_eq!(fx.run(None), 0);
    let state = fx.state();
    assert_eq!(state["pass_status"], "target-met");
    for name in ["system_df", "container_writable"] {
        let row = &state["docker_facts"][name];
        assert_eq!(row["status"], "failed");
        assert_eq!(row["exit_code"], 9);
        assert!(row["output"]
            .as_str()
            .unwrap()
            .contains("diagnostics unavailable"));
    }
    assert!(state["docker_facts"]["observed_at"].as_i64() >= state["started_at"].as_i64());
    assert_eq!(
        state["producers"]["follow-main-executor-images"]["status"],
        "missing-adapter"
    );
    assert_eq!(state["notifications"], json!({}));
    assert_eq!(fx.commands().len(), 2);
}

#[test]
fn partial_failure_continues_measures_and_reports() {
    let fx = Fx::new();
    fx.effect("cel-disk-release-drain", "delta", GIB);
    fx.effect("cel-disk-release-drain", "rc", 1);
    fx.effect("cel-disk-drain", "delta", GIB);
    assert_eq!(fx.run(None), 1);
    let st = fx.state();
    assert_eq!(st["capacity_deficit_bytes"], json!(3 * GIB));
    assert_eq!(st["producers"]["release-drain"]["status"], "failed");
    assert_eq!(
        st["producers"]["release-drain"]["observed_df_delta_bytes"],
        json!(GIB)
    );
    assert_eq!(
        st["producers"]["ordinary-drain"]["before_available_bytes"],
        json!(16 * GIB)
    );
    assert!(fx.mail("root").is_empty());
    assert_eq!(fx.mail("celestial-disk-cleanup").len(), 1);
    assert_eq!(st["root_capacity_decision_deferred"], true);
}

#[test]
fn idempotent_handlers_and_root_capacity_dedupe() {
    let fx = Fx::new();
    fx.effect("cel-disk-release-drain", "delta", GIB);
    assert_eq!(fx.run(None), 2);
    assert_eq!(fx.run(None), 2);
    assert_eq!(fx.state()["after_available_bytes"], json!(16 * GIB));
    assert_eq!(fx.mail("root").len(), 1);
    assert_eq!(fx.mail("celestial-disk-cleanup").len(), 1);
    assert_eq!(fx.state()["observed_df_delta_bytes"], 0);
}

/// An agent reads its own workspace's mail only, core reads root's in every one: the lane's alert waits where the
/// lane runs, root's in the first registered workspace; without the lane's folder both wait in the first.
#[test]
fn each_alert_waits_in_a_workspace_its_reader_reads() {
    let ws_of = |m: &[Vec<String>]| -> Vec<String> {
        m.iter()
            .map(|c| c[c.iter().position(|a| a == "--workspace").unwrap() + 1].clone())
            .collect()
    };
    let fx = Fx::new();
    assert_eq!(fx.run(None), 2);
    assert_eq!(ws_of(&fx.mail("celestial-disk-cleanup")), ["plane"]);
    assert_eq!(ws_of(&fx.mail("root")), ["first"]);
    drop(fx); // a fixture holds the lock the next one takes

    let fx = Fx::new();
    fs::remove_dir_all(fx.h.join("ws/plane/.cel")).unwrap();
    assert_eq!(fx.run(None), 2);
    assert_eq!(ws_of(&fx.mail("celestial-disk-cleanup")), ["first"]);
}

#[test]
fn delivery_failure_and_false_ack_remain_debt() {
    let fx = Fx::new();
    fs::write(fx.h.join("fail-mail"), "").unwrap();
    assert_eq!(fx.run(None), 3);
    assert_eq!(fx.state()["notifications"]["root"]["debt"], true);
    fs::remove_file(fx.h.join("fail-mail")).unwrap();
    fs::write(fx.h.join("false-ack"), "").unwrap();
    assert_eq!(fx.run(None), 3);
    assert_eq!(fx.state()["notifications"]["root"]["debt"], true);
    assert_eq!(fx.mail("root").len(), 1); // future next_retry prevents resend
    fx.retry_due();
    assert_eq!(fx.run(None), 3);
    assert_eq!(fx.mail("root").len(), 2);
    fs::remove_file(fx.h.join("false-ack")).unwrap();
    fx.retry_due();
    assert_eq!(fx.run(None), 2);
    assert_eq!(fx.state()["notifications"]["root"]["debt"], false);
    assert_eq!(fx.mail("root").len(), 3);
    assert_eq!(fx.run(None), 2);
    assert_eq!(fx.mail("root").len(), 3);
}

#[test]
fn emergency_is_new_capacity_decision() {
    let fx = Fx::new();
    fx.run(None);
    fx.free(GIB / 2);
    fx.run(None);
    assert_eq!(fx.mail("root").len(), 2);
    assert_eq!(
        fx.state()["notifications"]["root"]["key"],
        "emergency-capacity"
    );
    fx.run(None);
    assert_eq!(fx.mail("root").len(), 2);
}

#[test]
fn timeout_is_real_failure_and_bounded() {
    let fx = Fx::new();
    fx.effect("cel-disk-release-drain", "sleep", 10);
    let start = Instant::now();
    assert_eq!(
        fx.controller_with(2400.0, 0.15, 120.0).run(None).unwrap(),
        1
    );
    assert!(start.elapsed().as_secs_f64() < 5.0);
    let st = fx.state();
    assert_eq!(st["producers"]["release-drain"]["status"], "timeout");
    assert_eq!(
        st["producers"]["release-drain"]["observed_df_delta_bytes"],
        0
    );
}

#[test]
fn whole_pass_budget_and_lock() {
    let fx = Fx::new();
    let mut c = fx.controller_with(0.2, 650.0, 120.0);
    let start = Instant::now();
    let rc = c.run(None).unwrap();
    assert!(rc == 1 || rc == 3, "{rc}"); // timeout is failure; mail may finish within .2s
    assert!(start.elapsed().as_secs_f64() < 2.0);
    assert!(!fx.names().iter().any(|n| n.starts_with("cel-disk-")));
    let st = fx.state();
    assert_eq!(st["incomplete_handlers"], json!(HANDLERS));
    for name in HANDLERS {
        assert_eq!(st["producers"][name]["status"], "skipped");
    }
    assert!(fx.mail("root").is_empty());
    let _lock = hold_lock(&fx);
    assert_eq!(fx.run(None), 75);
}

#[test]
fn missing_unknown_and_changed_handlers_fail_closed() {
    let mut fx = Fx::new();
    fs::remove_file(fx.bin.join("cel-disk-release-drain")).unwrap();
    fx.data["handler_sha256"]["ordinary-drain"] = json!("0".repeat(64));
    fx.data
        .insert("retire_notification_version".into(), json!(0));
    fx.configure();
    assert_eq!(fx.run(None), 1);
    let st = fx.state();
    for name in ["release-drain", "ordinary-drain", "preservation-retire"] {
        assert_eq!(st["producers"][name]["status"], "failed", "{name}");
    }
    assert_eq!(
        st["producers"]["release-drain"]["output"],
        json!(format!(
            "[Errno 2] No such file or directory: '{}'",
            fx.bin.join("cel-disk-release-drain").display()
        ))
    );
    assert!(!fx.names().iter().any(|n| n.starts_with("cel-disk-")));
    assert_eq!(
        fx.controller().handler("unknown").unwrap()["status"],
        "failed"
    );
}

#[test]
fn docker_requires_opt_in_and_live_safety_version() {
    let mut fx = Fx::new();
    let sweeps = |fx: &Fx| {
        fx.commands()
            .iter()
            .any(|c| c.len() >= 3 && c[1..3] == ["box", "sweep-docker"])
    };
    fx.data.insert("docker_opt_in".into(), json!(false));
    fx.configure();
    assert_eq!(fx.run(None), 1);
    assert!(!sweeps(&fx));
    assert!(fx.mail("root").is_empty());
    assert_eq!(fx.mail("celestial-disk-cleanup").len(), 1);
    assert_eq!(fx.state()["root_capacity_decision_deferred"], true);
    fx.data.insert("docker_opt_in".into(), json!(true));
    fx.configure();
    fs::write(fx.h.join("docker-version"), "0").unwrap();
    assert_eq!(fx.run(None), 1);
    assert_eq!(fx.state()["producers"]["docker-sweep"]["status"], "failed");
    assert!(!sweeps(&fx));
    fs::write(fx.h.join("docker-version"), "1").unwrap();
    assert_eq!(fx.run(None), 2);
    assert!(sweeps(&fx));
    assert!(!fx
        .commands()
        .iter()
        .any(|c| c.iter().any(|x| x == "prune" || x == "rm")));
}

#[test]
fn producer_gaps_are_status_not_deletion_authority() {
    let fx = Fx::new();
    fx.run(None);
    let st = fx.state();
    for name in [
        "gate-runs",
        "follow-main-executor-images",
        "miniflare-tracing",
    ] {
        let row = &st["producers"][name];
        assert_eq!(row["status"], "missing-adapter", "{name}");
        assert!(row.get("blocked_since").is_some());
        assert!(row.get("next_retry").is_some());
    }
    assert_eq!(
        st["producers"]["stale-worktrees"]["handler"],
        "preservation-retire"
    );
    assert_eq!(st["docker_facts"]["container_writable"]["status"], "ok");
    assert_eq!(st["docker_facts"]["system_df"]["status"], "ok");
    let queue = fx.h.join(".cache/slot-builder-iso/release-queue.json");
    assert_eq!(
        st["producers"]["gate-runs"]["blocker"],
        json!(format!(
            "[Errno 2] No such file or directory: '{}'",
            queue.display()
        ))
    );
}

#[test]
fn queue_staleness_is_explicit_status_not_authority() {
    let fx = Fx::new();
    let q = fx.h.join(".cache/slot-builder-iso/release-queue.json");
    fs::create_dir_all(q.parent().unwrap()).unwrap();
    fs::write(
        &q,
        json!({"version": 1, "issuer": "fixture-producer", "generated_at": "2020-01-01T00:00:00Z",
            "entries": [], "held_count": 3})
        .to_string(),
    )
    .unwrap();
    fx.run(None);
    let row = fx.state()["producers"]["gate-runs"].clone();
    assert_eq!(row["status"], "blocked");
    assert!(row["queue_age_seconds"].as_i64().unwrap() > 3600);
    assert_eq!(row["held_count"], 3);
    fs::write(&q, "[]").unwrap();
    fx.run(None);
    assert_eq!(
        fx.state()["producers"]["gate-runs"]["status"],
        "missing-adapter"
    );
}

#[test]
fn production_adapter_strips_unsafe_standalone_test_hooks() {
    let mut fx = Fx::new();
    for (k, v) in [
        ("CEL_RETIRE_MIN_FREE", "0"),
        ("CEL_RETIRE_HOOK_AFTER_COPY", "unsafe"),
        ("CEL_DRAIN_ROOT", "/elsewhere"),
    ] {
        fx.env.insert(k.into(), v.into());
    }
    let mut c = fx.controller();
    c.load().unwrap();
    assert_eq!(c.handler("preservation-retire").unwrap()["status"], "ok");
    assert_eq!(
        fs::read_to_string(fx.h.join("retire-environment")).unwrap(),
        "CEL_RETIRE_NOTIFY_RECIPIENT=celestial-disk-cleanup\nCEL_RETIRE_MIN_FREE unset\nCEL_RETIRE_HOOK_AFTER_COPY unset\n"
    );
}

#[test]
fn last_handler_cannot_consume_notification_reserve() {
    // Charge real elapsed time only during the last handler. Earlier short
    // command scheduling must not skip the path under test; the streamed
    // child still really times out, and real notification children must run.
    let fx = Fx::new();
    fx.effect("docker-sweep", "sleep", 5);
    fx.knobs.charge_only_sweep.set(true);
    let mut c = fx.controller_with(12.0, 10.0, 10.0);
    assert_eq!(c.run(None).unwrap(), 1);
    assert_eq!(fx.state()["producers"]["docker-sweep"]["status"], "timeout");
    assert_eq!(fx.mail("celestial-disk-cleanup").len(), 1);
    assert!(fx.mail("root").is_empty());
}

#[test]
fn skipped_handlers_defer_root_but_emergency_is_explicit() {
    let fx = Fx::new();
    assert_eq!(fx.controller_with(2.0, 650.0, 3.0).run(None).unwrap(), 1);
    assert_eq!(fx.state()["incomplete_handlers"], json!(HANDLERS));
    assert_eq!(fx.mail("celestial-disk-cleanup").len(), 1);
    assert!(fx.mail("root").is_empty());
    fx.free(GIB / 2);
    assert_eq!(fx.controller_with(2.0, 650.0, 3.0).run(None).unwrap(), 1);
    assert_eq!(fx.mail("root").len(), 1);
    assert!(fx.mail("root")[0][4].contains("Maintenance is incomplete"));
}

#[test]
fn debt_retry_occurs_at_due_boundary_not_before() {
    let fx = Fx::new();
    let mut c = fx.controller();
    c.load().unwrap();
    c.state["notifications"]["root"] = json!({"key": "capacity", "debt": true, "next_retry": 1234});
    fx.knobs.wall.set(Some(1233.0));
    assert!(!c.notify("root", "capacity", "decision", 1800).unwrap());
    assert!(fx.mail("root").is_empty());
    fx.knobs.wall.set(Some(1234.0));
    assert!(c.notify("root", "capacity", "decision", 1800).unwrap());
    assert_eq!(fx.mail("root").len(), 1);
}

#[test]
fn missing_cel_configuration_finishes_failed_phase() {
    let mut fx = Fx::new();
    fx.data.remove("cel");
    fx.configure();
    assert_eq!(fx.run(Some("docker-sweep")), 1);
    let st = fx.state();
    assert_eq!(st["producers"]["docker-sweep"]["status"], "failed");
    assert_ne!(st["pass_status"], "running");
}

#[test]
fn installed_cli_change_between_capability_and_sweep_cannot_swap_runtime() {
    let fx = Fx::new();
    fs::write(fx.h.join("mutate-cli"), "").unwrap();
    assert_eq!(fx.run(Some("docker-sweep")), 0);
    assert_eq!(fx.state()["producers"]["docker-sweep"]["status"], "ok");
    let uid = unsafe { libc::getuid() };
    assert_ne!(
        json!(files::executable_digest(&fx.bin.join("cel"), uid).unwrap()),
        fx.data["cel_sha256"]
    );
    assert!(fx
        .commands()
        .iter()
        .any(|c| c.len() >= 3 && c[1..3] == ["box", "sweep-docker"]));
}

// Every packet is asked `cel box ...`, except one pinned in the one day
// `host` was the name: its lib/renames.sh renames `box` to `host`, so `box`
// would print a rename warning into the capability JSON, and it is asked in
// its own word. A renames.sh without that row (today's) is asked `box`.
fn packet_with_renames(renames: &str) -> Vec<Vec<String>> {
    let mut fx = Fx::new();
    write_mode(&fx.h.join(".local/lib/renames.sh"), renames, 0o600);
    let uid = unsafe { libc::getuid() };
    let digest = files::runtime_files(&fx.bin.join("cel"), uid).unwrap().1;
    fx.data
        .insert("docker_runtime_sha256".into(), json!(digest));
    fx.configure();
    assert_eq!(fx.run(Some("docker-sweep")), 0);
    assert_eq!(fx.state()["producers"]["docker-sweep"]["status"], "ok");
    fx.commands()
}

#[test]
fn a_packet_from_the_host_day_is_asked_as_host() {
    let cmds = packet_with_renames("CEL_RENAMES=(\n  \"box=host\"\n)\n");
    assert!(cmds
        .iter()
        .any(|c| c.len() >= 3 && c[1..3] == ["host", "docker-safety"]));
    assert!(cmds
        .iter()
        .any(|c| c.len() >= 3 && c[1..3] == ["host", "sweep-docker"]));
    assert!(!cmds.iter().any(|c| c.len() >= 2 && c[1] == "box"));
}

#[test]
fn a_packet_with_todays_renames_is_asked_as_box() {
    let cmds = packet_with_renames("CEL_RENAMES=(\n  \"host=box\"\n)\n");
    assert!(cmds
        .iter()
        .any(|c| c.len() >= 3 && c[1..3] == ["box", "docker-safety"]));
    assert!(cmds
        .iter()
        .any(|c| c.len() >= 3 && c[1..3] == ["box", "sweep-docker"]));
    assert!(!cmds.iter().any(|c| c.len() >= 2 && c[1] == "host"));
}

#[test]
fn changed_sourced_cli_library_fails_before_dispatch() {
    let fx = Fx::new();
    fs::write(fx.h.join(".local/lib/box.sh"), "# changed after review\n").unwrap();
    assert_eq!(fx.run(Some("docker-sweep")), 1);
    assert!(fx.commands().is_empty());
    let out = fx.state()["producers"]["docker-sweep"]["output"].clone();
    assert!(out.as_str().unwrap().contains("runtime SHA256"), "{out}");
}

#[test]
fn capability_timeout_stays_timeout_not_completed_failure() {
    // The capability child outlives the whole-pass budget: the phase records
    // the timeout and never dispatches the sweep.
    let fx = Fx::new();
    write_mode(
        &fx.bin.join("cel"),
        common::FIXTURE.replacen(
            "if [ \"$name\" = cel ]; then",
            "[ \"$2\" = docker-safety ] && sleep 10\nif [ \"$name\" = cel ]; then",
            1,
        ),
        0o700,
    );
    let mut fx = fx;
    let uid = unsafe { libc::getuid() };
    let cel = fx.bin.join("cel");
    fx.data.insert(
        "cel_sha256".into(),
        json!(files::executable_digest(&cel, uid).unwrap()),
    );
    fx.data.insert(
        "docker_runtime_sha256".into(),
        json!(files::runtime_files(&cel, uid).unwrap().1),
    );
    fx.configure();
    let mut c = fx.controller_with(1.0, 650.0, 0.0);
    c.load().unwrap();
    let result = c.phase("docker-sweep").unwrap();
    assert_eq!(result["status"], "timeout");
    assert_eq!(fx.names(), s(&["cel"]));
    assert_eq!(fx.state()["producers"]["docker-sweep"]["status"], "timeout");
}

#[test]
fn inherited_cel_root_cannot_redirect_the_docker_snapshot() {
    let mut fx = Fx::new();
    let bad = fx.h.join("untrusted-root");
    fs::create_dir_all(&bad).unwrap();
    let marker = fx.h.join("untrusted-executed");
    fs::write(
        bad.join("intruder.sh"),
        format!(": >'{}'; exit 99\n", marker.display()),
    )
    .unwrap();
    fx.env.insert("CEL_ROOT".into(), bad.into_os_string());
    assert_eq!(fx.run(Some("docker-sweep")), 0);
    assert!(!marker.exists());
    let roots: Vec<String> = fs::read_to_string(fx.h.join("cli-roots"))
        .unwrap()
        .lines()
        .map(str::to_owned)
        .collect();
    let c = fx.controller();
    let snapshot = format!("{}/docker-runtime-", c.directory.display());
    assert_eq!(roots.len(), 2);
    assert!(roots.iter().all(|r| r.starts_with(&snapshot)), "{roots:?}");
}

#[test]
fn mail_goes_through_the_live_checkout_not_the_pinned_packet() {
    // The packet the config pins may go stale or vanish; mail still goes.
    let mut fx = Fx::new();
    fx.data.insert("cel".into(), json!("/nonexistent/bin/cel"));
    fx.configure();
    let mut c = fx.controller();
    c.load().unwrap();
    assert!(c
        .notify("root", "fixture", "via the checkout", 1800)
        .unwrap());
    assert_eq!(
        fs::read_to_string(fx.h.join("cli-roots")).unwrap().trim(),
        fx.h.join(".local").display().to_string()
    );
    // Without a live checkout the alert stays as debt, never dropped.
    fx.env.remove(std::ffi::OsStr::new("CEL_ROOT"));
    let mut c = fx.controller();
    c.load().unwrap();
    assert!(!c
        .notify("celestial-disk-cleanup", "k", "no checkout", 1800)
        .unwrap());
    assert_eq!(
        fx.state()["notifications"]["celestial-disk-cleanup"]["debt"],
        true
    );
}

#[test]
fn queue_issuer_requires_exact_reviewed_configuration() {
    let fx = Fx::new();
    let q = fx.h.join(".cache/slot-builder-iso/release-queue.json");
    fs::create_dir_all(q.parent().unwrap()).unwrap();
    let mut c = fx.controller();
    c.load().unwrap();
    let queue = json!({"version": 1, "generated_at": common::utc_now_iso().0, "entries": [], "held_count": 0});
    for issuer in [
        json!(null),
        json!(""),
        json!("different-producer"),
        json!("FIXTURE-PRODUCER"),
    ] {
        let mut q_doc = queue.clone();
        q_doc["issuer"] = issuer.clone();
        fs::write(&q, q_doc.to_string()).unwrap();
        c.producer_facts().unwrap();
        assert_eq!(
            fx.state()["producers"]["gate-runs"]["status"],
            "missing-adapter",
            "{issuer}"
        );
    }
    let mut q_doc = queue;
    q_doc["issuer"] = json!("fixture-producer");
    fs::write(&q, q_doc.to_string()).unwrap();
    c.producer_facts().unwrap();
    assert_eq!(fx.state()["producers"]["gate-runs"]["status"], "observed");
}

#[test]
fn missing_or_invalid_issuer_refuses_config() {
    let mut fx = Fx::new();
    for issuer in [json!(null), json!(""), json!("   "), json!(7)] {
        fx.data
            .insert("release_queue_issuer".into(), issuer.clone());
        fx.configure();
        let err = fx.controller().load().unwrap_err();
        assert!(err.contains("explicit reviewed"), "{issuer}: {err}");
    }
    fx.data.remove("release_queue_issuer");
    fx.configure();
    assert!(fx
        .controller()
        .load()
        .unwrap_err()
        .contains("explicit reviewed"));
    // A configuration that fails to load runs nothing and records nothing.
    assert_eq!(
        fx.controller().run(None).unwrap_err(),
        "release queue issuer requires an explicit reviewed nonempty string"
    );
    assert!(fx.commands().is_empty());
}

#[test]
fn follow_main_is_optional_and_invalid_configuration_fails_closed() {
    let mut fx = Fx::new();
    let row = fx.observe_follow();
    assert_eq!(row["status"], "missing-adapter");
    assert_eq!(row["authorization"], "none");
    for value in [
        json!(null),
        json!(""),
        json!("  "),
        json!(4),
        json!([]),
        json!({}),
        json!("x".repeat(257)),
        json!("issuer\n"),
    ] {
        fx.data.insert("follow_main_issuer".into(), value.clone());
        fx.configure();
        let err = fx.controller().load().unwrap_err();
        assert!(err.contains("follow-main issuer"), "{value}: {err}");
    }
}

#[test]
fn follow_main_observes_retention_not_authorization() {
    let mut fx = Fx::new();
    let (path, mut data, _) = fx.follow_manifest();
    let row = fx.observe_follow();
    assert_eq!(row["status"], "observed", "{row:?}");
    for key in ["live", "rollback", "base", "generated_at"] {
        assert_eq!(row[key], data[key], "{key}");
    }
    assert_eq!(row["candidate_count"], 1);
    assert!(row["publication_age_seconds"].as_i64().unwrap() < 10);
    assert_eq!(row["source_controlled_deletion_disabled"], true);
    assert_eq!(row["authorization"], "none");
    assert!(!row.contains_key("worktree_candidates"));
    data["rollback"] = Value::Null;
    data.as_object_mut().unwrap().remove("retired_this_pass");
    data["worktree_candidates"] = json!([]);
    fs::write(&path, data.to_string()).unwrap();
    let row = fx.observe_follow();
    assert_eq!(row["status"], "observed");
    assert!(row["rollback"].is_null());
    assert_eq!(row["candidate_count"], 0);
    assert!(fx.commands().is_empty());
}

#[test]
fn follow_main_rejects_unknown_malformed_stale_and_duplicate_facts() {
    let mut fx = Fx::new();
    let (path, original, _) = fx.follow_manifest();
    let parent = fx.h.join("code/slot-studio-wt");
    let live = original["live"].clone();
    let candidate = original["worktree_candidates"][0].clone();
    let future = {
        let micros = ((common::utc_now_iso().1 + 120.0) * 1e6) as i64;
        common::iso_from_micros(micros).0
    };
    let with = |v: Value, k: &str, x: Value| {
        let mut v = v;
        v[k] = x;
        v
    };
    let a40 = |p: &str| {
        parent
            .join(format!("local-{}", p.repeat(40)))
            .display()
            .to_string()
    };
    let cases = vec![
        json!({"version": true}),
        json!({"version": 2}),
        json!({"issuer": "different-issuer"}),
        json!({"issuer": "FIXTURE-FOLLOW-MAIN"}),
        json!({"issuer": null}),
        json!({"unknown": []}),
        json!({"generated_at": "2020-01-01T00:00:00Z"}),
        json!({"generated_at": "2026-01-01T00:00:00"}),
        json!({"generated_at": "2026-01-01T01:00:00+01:00"}),
        json!({"generated_at": "2026-99-01T00:00:00Z"}),
        json!({"generated_at": future}),
        json!({"live": null}),
        json!({"live": with(live.clone(), "extra", json!(true))}),
        json!({"live": with(live.clone(), "image", json!("other:tag"))}),
        json!({"live": with(live.clone(), "worktree", json!(format!("{}/elsewhere/local-{}", fx.h.display(), "a".repeat(12))))}),
        json!({"rollback": live.clone()}),
        json!({"base": with(original["base"].clone(), "label", json!("cel.keep=false"))}),
        json!({"base": with(original["base"].clone(), "image", json!("invalid image"))}),
        json!({"worktree_candidates": null}),
        json!({"worktree_candidates": [candidate.clone(), candidate.clone()]}),
        json!({"worktree_candidates": vec![candidate.clone(); 257]}),
        json!({"worktree_candidates": [with(candidate.clone(), "head", json!("d".repeat(40)))]}),
        json!({"worktree_candidates": [with(candidate.clone(), "head", json!("c".repeat(39)))]}),
        json!({"rollback": {"worktree": a40("a"), "image": format!("slot-studio-local/media-executor:{}", "a".repeat(40))}}),
        json!({"worktree_candidates": [{"path": a40("a"), "head": "a".repeat(40)}]}),
        json!({"worktree_candidates": [with(candidate.clone(), "extra", json!(true))]}),
        json!({"worktree_candidates": [{"path": live["worktree"], "head": "a".repeat(40)}]}),
        json!({"retired_this_pass": ["not-a-grant"]}),
        json!({"tracing_policy": null}),
        json!({"tracing_policy": {}}),
        json!({"tracing_policy": {"mode": "disabled", "uncapped_opt_in": "rejected", "source_sha": "not-a-head"}}),
        json!({"tracing_policy": {"mode": "disabled", "uncapped_opt_in": "rejected", "source_sha": "d".repeat(40), "extra": true}}),
        json!({"tracing_policy": {"mode": "capped", "uncapped_opt_in": "rejected", "source_sha": "d".repeat(40)}}),
        json!({"tracing_policy": {"mode": "disabled", "uncapped_opt_in": "yes", "source_sha": "d".repeat(40)}}),
    ];
    for changes in cases {
        let mut doc = original.clone();
        for (k, v) in changes.as_object().unwrap() {
            doc[k] = v.clone();
        }
        fs::write(&path, doc.to_string()).unwrap();
        let row = fx.observe_follow();
        assert_eq!(row["status"], "blocked", "{changes}");
        assert_eq!(row["authorization"], "none");
        assert!(!row.contains_key("candidate_count"));
    }
    let dumped = original.to_string();
    let duplicate = format!("{}, \"version\": 1}}", &dumped[..dumped.len() - 1]);
    for raw in [
        "{}".to_string(),
        "[]".into(),
        "{".into(),
        duplicate,
        "x".repeat(65537),
    ] {
        fs::write(&path, &raw).unwrap();
        assert_eq!(
            fx.observe_follow()["status"],
            "blocked",
            "{}",
            &raw[..raw.len().min(30)]
        );
    }
    fs::write(
        &path,
        format!("{}, \"version\": 1}}", &dumped[..dumped.len() - 1]),
    )
    .unwrap();
    assert_eq!(fx.observe_follow()["blocker"], "duplicate manifest key");
}

#[test]
fn follow_main_timestamp_freshness_boundaries() {
    let mut fx = Fx::new();
    let (_, data, _) = fx.follow_manifest();
    let stamp = cel_disk::isotime::parse(data["generated_at"].as_str().unwrap())
        .unwrap()
        .unwrap();
    for (age, expected) in [
        (-61.0, "blocked"),
        (-60.0, "observed"),
        (600.0, "observed"),
        (601.0, "blocked"),
    ] {
        fx.knobs.wall.set(Some(stamp + age));
        assert_eq!(fx.observe_follow()["status"], expected, "{age}");
    }
}

#[test]
fn follow_main_owned_nonsymlink_bounded_files_and_metadata() {
    let mut fx = Fx::new();
    let (path, data, metadata) = fx.follow_manifest();
    let candidate_git =
        PathBuf::from(data["worktree_candidates"][0]["path"].as_str().unwrap()).join(".git");
    for target in [path.clone(), candidate_git.clone(), metadata.join("HEAD")] {
        let before = fs::read(&target).unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o666)).unwrap();
        assert_eq!(
            fx.observe_follow()["status"],
            "blocked",
            "{}",
            target.display()
        );
        fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();
        let saved = target.with_file_name(format!(
            "{}.saved",
            target.file_name().unwrap().to_string_lossy()
        ));
        fs::rename(&target, &saved).unwrap();
        std::os::unix::fs::symlink(&saved, &target).unwrap();
        assert_eq!(fx.observe_follow()["status"], "blocked");
        fs::remove_file(&target).unwrap();
        let c = std::ffi::CString::new(target.display().to_string()).unwrap();
        // SAFETY: valid C string.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        assert_eq!(fx.observe_follow()["status"], "blocked");
        fs::remove_file(&target).unwrap();
        fs::rename(&saved, &target).unwrap();
        assert_eq!(fs::read(&target).unwrap(), before);
    }
    let mut c = fx.controller();
    c.load().unwrap();
    fx.knobs.uid_plus.set(1);
    assert_eq!(c.follow_main_facts()["status"], "blocked");
    fx.knobs.uid_plus.set(0);
    for directory in [
        path.parent().unwrap().to_path_buf(),
        metadata.clone(),
        candidate_git.parent().unwrap().to_path_buf(),
    ] {
        let saved = directory.with_file_name(format!(
            "{}.saved",
            directory.file_name().unwrap().to_string_lossy()
        ));
        fs::rename(&directory, &saved).unwrap();
        std::os::unix::fs::symlink(&saved, &directory).unwrap();
        assert_eq!(
            fx.observe_follow()["status"],
            "blocked",
            "{}",
            directory.display()
        );
        fs::remove_file(&directory).unwrap();
        fs::rename(&saved, &directory).unwrap();
    }
    assert_eq!(fx.observe_follow()["status"], "observed");
    fs::remove_file(&path).unwrap();
    assert_eq!(fx.observe_follow()["status"], "blocked");
}

#[test]
fn follow_main_head_metadata_mismatch_and_escape_are_blocked() {
    let mut fx = Fx::new();
    let (_, data, metadata) = fx.follow_manifest();
    let head = metadata.join("HEAD");
    for value in [
        "d".repeat(40),
        "ref: refs/heads/main".into(),
        "x".repeat(129),
    ] {
        fs::write(&head, format!("{value}\n")).unwrap();
        assert_eq!(fx.observe_follow()["status"], "blocked", "{value}");
    }
    fs::write(&head, format!("{}\n", "c".repeat(40))).unwrap();
    let pointer =
        PathBuf::from(data["worktree_candidates"][0]["path"].as_str().unwrap()).join(".git");
    for value in ["gitdir: /elsewhere", "gitdir: relative/path", "malformed"] {
        fs::write(&pointer, format!("{value}\n")).unwrap();
        assert_eq!(fx.observe_follow()["status"], "blocked", "{value}");
    }
    assert!(fx.commands().is_empty());
}

#[test]
fn tracing_policy_requires_fresh_source_attestation_and_never_grants_deletion() {
    let mut fx = Fx::new();
    let (path, mut data, _) = fx.follow_manifest();
    fx.free(TARGET);
    for mode in ["disabled", "enabled", "unknown"] {
        for opt_in in ["rejected", "allowed", "unknown"] {
            let policy =
                json!({"mode": mode, "uncapped_opt_in": opt_in, "source_sha": "a".repeat(40)});
            data["tracing_policy"] = policy.clone();
            fs::write(&path, data.to_string()).unwrap();
            assert_eq!(fx.run(None), 0);
            let state = fx.state();
            let row = &state["producers"]["miniflare-tracing"];
            let expected = if mode == "disabled" && opt_in == "rejected" {
                "disabled-by-source-policy"
            } else {
                "blocked"
            };
            assert_eq!(row["status"], expected, "{mode} {opt_in}");
            assert_eq!(row["tracing_policy"], policy);
            assert_eq!(row["authorization"], "none");
            assert_eq!(row["database_deletion_authorized"], false);
            assert_eq!(row["bounded_enabled_tracing"], false);
            assert_eq!(row["generated_at"], data["generated_at"]);
            assert_eq!(state["notifications"], json!({}));
        }
    }
    data["tracing_policy"] =
        json!({"mode": "disabled", "uncapped_opt_in": "rejected", "source_sha": "a".repeat(40)});
    let policy = data["tracing_policy"].clone();
    for changes in [
        json!({"generated_at": "2020-01-01T00:00:00Z"}),
        json!({"issuer": "different-issuer"}),
        json!({"tracing_policy": {"mode": "disabled", "uncapped_opt_in": "rejected", "source_sha": null}}),
        json!({"tracing_policy": {"mode": policy["mode"], "uncapped_opt_in": policy["uncapped_opt_in"], "source_sha": "d".repeat(40)}}),
    ] {
        let mut doc = data.clone();
        for (k, v) in changes.as_object().unwrap() {
            doc[k] = v.clone();
        }
        fs::write(&path, doc.to_string()).unwrap();
        assert_eq!(fx.run(None), 0);
        let row = fx.state()["producers"]["miniflare-tracing"].clone();
        assert_eq!(row["status"], "blocked", "{changes}");
        assert!(row.get("tracing_policy").is_none());
    }
    data.as_object_mut().unwrap().remove("tracing_policy");
    fs::write(&path, data.to_string()).unwrap();
    assert_eq!(fx.run(None), 0);
    let row = fx.state()["producers"]["miniflare-tracing"].clone();
    assert_eq!(row["status"], "missing-adapter");
    assert!(row.get("tracing_policy").is_none());
    assert!(fx.commands().iter().all(|c| c[0] == "docker"));
}

#[test]
fn bounded_metadata_read_rejects_changed_file_or_directory_entry() {
    let fx = Fx::new();
    let path = fx.h.join("stable-metadata");
    write_mode(&path, "head\n", 0o600);
    let sys = common::TestSys {
        home: fx.h.clone(),
        knobs: fx.knobs.clone(),
    };
    assert_eq!(
        files::owned_read(&sys, &fx.h, "stable-metadata", 128, true).unwrap(),
        b"head\n"
    );
    fx.knobs.fstat_calls.set(0);
    fx.knobs.perturb_fstat_on.set(2);
    let err = files::owned_read(&sys, &fx.h, "stable-metadata", 128, true).unwrap_err();
    assert!(err.contains("changed during bounded read"), "{err}");
    fx.knobs.perturb_fstat_on.set(0);
    fx.knobs.perturb_entry.set(true);
    let err = files::owned_read(&sys, &fx.h, "stable-metadata", 128, true).unwrap_err();
    assert!(err.contains("changed during bounded read"), "{err}");
}

#[test]
fn status_and_receipts_keep_python_json_bytes() {
    let fx = Fx::new();
    fx.free(TARGET);
    fx.run(Some("ordinary-drain"));
    let text = fs::read_to_string(fx.state_path()).unwrap();
    assert!(
        text.ends_with("}\n") && text.contains("\"notifications\": {}, "),
        "{text}"
    );
    let receipts =
        fs::read_to_string(fx.h.join(".local/state/cel-disk-headroom/receipts.jsonl")).unwrap();
    let last = receipts.lines().last().unwrap();
    assert!(last.starts_with("{\"after_available_bytes\": "), "{last}");
    assert!(last.contains("\"kind\": \"pass\""), "{last}");
}
