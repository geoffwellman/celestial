//! `cel disk`: the disk-headroom controller (docs/disk-headroom.md).
//!
//! `cel disk <mode>` runs one serialized, bounded pass over the existing
//! owner-approved handlers, with the state files, thresholds, outputs and
//! keep-and-alert rules of the Python controller it replaces:
//!
//! * `monitor`       the full pass (`cel-disk-monitor.timer`);
//! * `release-drain` the release-drain handler alone (`cel-disk-release-drain.timer`);
//! * `drain`         the ordinary manifest drain alone (`cel-disk-drain.timer`);
//! * `retire`        preservation retirement alone (`cel-disk-retire.timer`).
//!
//! `cel disk describe-cel <path>` prints the digests a reviewer pins in the
//! configuration; it reads only.

pub mod controller;
pub mod files;
pub mod follow;
pub mod isotime;
pub mod logs;
pub mod pyjson;
pub mod sys;

use controller::Controller;
use serde_json::json;
use std::path::{Path, PathBuf};

const USAGE: &str = "usage: cel disk <monitor|release-drain|drain|retire> [--config PATH]\n       cel disk describe-cel PATH";

/// The handler a mode runs alone; `None` is the full monitor pass.
pub fn mode_handler(mode: &str) -> Option<Option<&'static str>> {
    match mode {
        "monitor" => Some(None),
        "release-drain" => Some(Some("release-drain")),
        "drain" => Some(Some("ordinary-drain")),
        "retire" => Some(Some("preservation-retire")),
        _ => None,
    }
}

fn usage() -> i32 {
    eprintln!("{USAGE}");
    2
}

/// `cel disk <args>`; returns the exit code.
pub fn main(args: &[String]) -> i32 {
    let Some(mode) = args.first() else {
        return usage();
    };
    if mode == "describe-cel" {
        return match &args[1..] {
            [path] => describe(Path::new(path)),
            _ => usage(),
        };
    }
    let Some(only) = mode_handler(mode) else {
        return usage();
    };
    let mut config: Option<PathBuf> = None;
    let mut rest = args[1..].iter();
    while let Some(arg) = rest.next() {
        match (arg.as_str(), arg.strip_prefix("--config=")) {
            ("--config", _) => match rest.next() {
                Some(p) => config = Some(PathBuf::from(p)),
                None => return usage(),
            },
            (_, Some(p)) => config = Some(PathBuf::from(p)),
            _ => return usage(),
        }
    }
    let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()) else {
        eprintln!("disk headroom FAILED CLOSED: HOME is not set");
        return 1;
    };
    let home = PathBuf::from(home);
    let config = config.unwrap_or_else(|| home.join(".config/cel/disk-headroom.json"));
    let result =
        Controller::new(&home, &config, Box::new(sys::RealSys)).and_then(|mut c| c.run(only));
    match result {
        Ok(code) => code,
        Err(e) => {
            eprintln!("disk headroom FAILED CLOSED: {e}");
            1
        }
    }
}

fn describe(path: &Path) -> i32 {
    // SAFETY: getuid cannot fail.
    let uid = unsafe { libc::getuid() };
    let described = std::fs::canonicalize(path)
        .map_err(|e| files::oserr(&e, &files::display(path)))
        .and_then(|cel| {
            let digest = files::executable_digest(&cel, uid)?;
            let (_, runtime) = files::runtime_files(&cel, uid)?;
            Ok(json!({"cel": files::display(&cel), "cel_sha256": digest, "docker_runtime_sha256": runtime}))
        });
    match described {
        Ok(v) => {
            println!("{}", pyjson::dumps(&v));
            0
        }
        Err(e) => {
            eprintln!("cel disk describe-cel: refused: {e}");
            1
        }
    }
}
