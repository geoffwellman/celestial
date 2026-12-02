//! Embeds the git commit the binaries are built from. `lib/rt.sh` sets
//! CEL_BUILD_COMMIT for every build it runs; a developer's plain `cargo build`
//! falls back to `git rev-parse HEAD`, which cargo does not re-run on every
//! commit - only rt_build's output is what the seam compares.
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-env-changed=CEL_BUILD_COMMIT");
    let commit = std::env::var("CEL_BUILD_COMMIT")
        .ok()
        .filter(|c| !c.is_empty())
        .or_else(|| {
            Command::new("git")
                .args(["rev-parse", "HEAD"])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .and_then(|o| String::from_utf8(o.stdout).ok())
                .map(|s| s.trim().to_owned())
        })
        .unwrap_or_else(|| "unknown".to_owned());
    println!("cargo:rustc-env=CEL_BUILD_COMMIT={commit}");
}
