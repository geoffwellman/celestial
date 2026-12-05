//! `cel-watchdog`: root's watchdog (docs/background-services.md, "The
//! steward guard"). `cel-steward-guard.service` runs `cel-watchdog tick` as root every
//! minute (`cel steward guard`, once `cel watchdog`): when the owner's user manager is down it starts it again, then
//! hands off to the owner's `cel dash --ensure` and `cel pages --ensure`
//! through `runuser`.
//!
//! Root runs only what `sudo cel steward guard install` built from root's own clone
//! of a commit on origin/main, and the tick never opens, sources or executes a
//! file the owner can write: it reads root-owned `/etc/cel/watchdog.conf`,
//! runs `/usr/bin/systemctl` and `/usr/sbin/runuser`, and names the owner's
//! `bin/cel` only as an argument to `runuser`, which drops to the owner before
//! anything runs.
//!
//! This binary deliberately embeds no git commit, unlike `cel` and
//! `cel-agent`: its sha256 then changes only when its own code (or the
//! compiler) changes, so `cel update` can compare the owner's fresh build with
//! root's installed one and ask for `sudo cel steward guard install` only when the
//! guard itself changed. `/usr/local/libexec/cel/COMMIT` names the commit
//! root built.

mod conf;
mod sys;
mod tick;

use std::process::ExitCode;

const PROFILE: &str = if cfg!(debug_assertions) {
    "debug"
} else {
    "release"
};

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let argv: Vec<&str> = args.iter().map(String::as_str).collect();
    let code = match argv.as_slice() {
        ["tick"] => match sys::System::detect() {
            Ok(sys) => tick::run(&sys),
            Err(e) => {
                eprintln!("cel-watchdog: {e}");
                2
            }
        },
        ["version"] | ["--version"] => {
            println!("cel-watchdog profile {PROFILE}");
            0
        }
        ["version", "--json"] => {
            println!("{{\"program\":\"cel-watchdog\",\"profile\":\"{PROFILE}\"}}");
            0
        }
        _ => {
            eprintln!("cel-watchdog: usage: cel-watchdog tick | version [--json]");
            2
        }
    };
    ExitCode::from(code)
}
