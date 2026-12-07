//! `cel steward` stopped by SIGTERM (systemd's TimeoutStartSec) releases its
//! tick claim, as the bash tick's EXIT trap did, and the programs it starts
//! do not inherit the signals it blocks to catch it.

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

fn write_exec(p: &Path, s: &str) {
    std::fs::write(p, s).unwrap();
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o755)).unwrap();
}

#[test]
fn sigterm_releases_the_tick_claim() {
    let t = std::env::temp_dir().join(format!("cel-steward-term-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&t);
    for d in ["lib", "bin"] {
        std::fs::create_dir_all(t.join(d)).unwrap();
    }
    std::fs::write(t.join("lib/common.sh"), "").unwrap();
    // every library the steward's bridge sources, empty but for steward.sh
    for l in cel_steward::LIBS {
        std::fs::write(t.join(format!("lib/{l}.sh")), "").unwrap();
    }
    std::fs::write(
        t.join("lib/bridge.sh"),
        include_str!("../../../../lib/bridge.sh"),
    )
    .unwrap();
    // the first step still a bash function, found in STEPS so a port of it
    // does not leave this test waiting on a step that no longer runs in bash;
    // run alone (`--step`), so no native step before it asks the empty libs
    let (step, f) = cel_steward::STEPS
        .iter()
        .find_map(|s| match s.kind {
            cel_steward::Kind::Bridge { f, .. } => Some((s.name, f)),
            cel_steward::Kind::Native(_) => None,
        })
        .expect("a bridged step");
    let blk = t.join("sigblk");
    std::fs::write(
        t.join("lib/steward.sh"),
        format!(
            "{f}() {{ grep SigBlk /proc/self/status > {}; sleep 30; }}\n",
            blk.display()
        ),
    )
    .unwrap();
    for b in ["herdr", "jq", "gh"] {
        write_exec(&t.join("bin").join(b), "#!/bin/sh\nexit 0\n");
    }
    let lock = t.join("tick.lock");
    let path = format!("{}:/usr/bin:/bin", t.join("bin").display());
    let mut c = Command::new(env!("CARGO_BIN_EXE_cel"))
        .args(["steward", "--step", step])
        .env("CEL_ROOT", &t)
        .env("CEL_STEWARD_LOCK", &lock)
        .env("PATH", path)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(20);
    while !std::fs::read_to_string(&blk).is_ok_and(|s| !s.is_empty()) {
        assert!(Instant::now() < deadline, "the first step never ran");
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(
        std::fs::read_to_string(&lock).unwrap(),
        format!("{}\n", c.id())
    );
    let mask = std::fs::read_to_string(&blk).unwrap();
    assert!(
        mask.trim().ends_with("0000000000000000"),
        "a spawned program inherited blocked signals: {mask}"
    );
    Command::new("kill")
        .args(["-TERM", &c.id().to_string()])
        .status()
        .unwrap();
    let st = c.wait().unwrap();
    assert_eq!(st.code(), Some(143));
    assert_eq!(
        std::fs::read_to_string(&lock).unwrap(),
        "",
        "the claim outlived the tick"
    );
    std::fs::remove_dir_all(t).unwrap();
}
