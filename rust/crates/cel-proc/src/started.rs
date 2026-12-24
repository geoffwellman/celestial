//! Who starts the box's processes (b262): the kernel's own count of every
//! process started since boot, and a watch that names the service or agent
//! each new one belongs to, by its cgroup. The kernel's count has every thread
//! in it too; the watch sees processes alone, and of those only the ones that
//! live from one look to the next.

use std::collections::{BTreeMap, HashSet};
use std::path::Path;
use std::time::{Duration, Instant};

/// The processes started since boot, and when that was (epoch seconds), from
/// a `/proc/stat` text.
pub fn counted(stat: &str) -> Option<(u64, u64)> {
    let field = |k: &str| {
        stat.lines()
            .find_map(|l| l.strip_prefix(k)?.trim().parse().ok())
    };
    Some((field("processes ")?, field("btime ")?))
}

/// The service or agent of a `/proc/<pid>/cgroup` text: its innermost systemd
/// unit, an agent's scope by the agent's name.
pub fn owner(cgroup: &str) -> String {
    let unit = cgroup.lines().find_map(|l| {
        l.rsplit('/').find_map(|c| {
            c.strip_suffix(".service")
                .or_else(|| c.strip_suffix(".scope"))
        })
    });
    let Some(unit) = unit else {
        return "other".into();
    };
    // cel-agent-<name>-<started>-<pid>
    let agent = unit.strip_prefix("cel-agent-").and_then(|a| {
        let mut parts = a.rsplitn(3, '-');
        let number = |s: Option<&str>| {
            s.is_some_and(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
        };
        (number(parts.next()) && number(parts.next()))
            .then(|| parts.next())
            .flatten()
    });
    agent.unwrap_or(unit).to_string()
}

/// The processes started under `root` (`/proc`) in `secs`, and how many of
/// them each owner started, most first. One that ends between two looks is
/// counted in the total only.
pub fn watch(root: &Path, secs: u64) -> Option<(u64, Vec<(String, u64)>)> {
    let count = || counted(&std::fs::read_to_string(root.join("stat")).ok()?).map(|c| c.0);
    let pids = || {
        std::fs::read_dir(root)
            .into_iter()
            .flatten()
            .filter_map(|e| e.ok()?.file_name().to_str()?.parse::<u32>().ok())
    };
    let mut known: HashSet<u32> = pids().collect();
    let mut by: BTreeMap<String, u64> = BTreeMap::new();
    let from = count()?;
    let end = Instant::now() + Duration::from_secs(secs);
    while Instant::now() < end {
        for pid in pids() {
            if known.insert(pid) {
                if let Ok(c) = std::fs::read_to_string(root.join(pid.to_string()).join("cgroup")) {
                    *by.entry(owner(&c)).or_default() += 1;
                }
            }
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    let mut by: Vec<_> = by.into_iter().collect();
    by.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    Some((count()?.saturating_sub(from), by))
}

/// `cel processes-started [secs]`: `<started> <secs>`, then `<count> <owner>`
/// a line, most first. `cel doctor` reads it when the rate is over its bound.
pub fn main(args: &[String]) -> i32 {
    let secs = match args {
        [] => 10,
        [s] => match s.parse() {
            Ok(n @ 1..=60) => n,
            _ => return usage(),
        },
        _ => return usage(),
    };
    let Some((started, by)) = watch(Path::new("/proc"), secs) else {
        eprintln!("cel processes-started: /proc/stat cannot be read");
        return 1;
    };
    println!("{started} {secs}");
    for (name, n) in by {
        println!("{n} {name}");
    }
    0
}

fn usage() -> i32 {
    eprintln!("usage: cel processes-started [seconds, 1 to 60]");
    2
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_kernels_count_and_its_boot() {
        let stat = "cpu  1 2 3\nbtime 1796000000\nprocesses 123456\nprocs_running 2\n";
        assert_eq!(counted(stat), Some((123456, 1796000000)));
        assert_eq!(counted("cpu 1\nprocesses 12\n"), None);
    }

    #[test]
    fn an_owner_is_the_agent_or_the_innermost_unit() {
        let slice = "0::/user.slice/user-1000.slice/user@1000.service";
        let of = |c: &str| owner(&format!("{slice}{c}\n"));
        assert_eq!(of("/app.slice/cel-steward.service"), "cel-steward");
        assert_eq!(
            of("/app.slice/cel-agent-widget-orch-1797904772-203953.scope"),
            "widget-orch"
        );
        // a name that ends in a number keeps it
        assert_eq!(
            of("/app.slice/cel-agent-widget-pr-863-review-1798104203-1463236.scope"),
            "widget-pr-863-review"
        );
        assert_eq!(of("/app.slice/cel-agent-odd.scope"), "cel-agent-odd");
        assert_eq!(of("/app.slice/box.service/child"), "box");
        assert_eq!(owner("0::/\n"), "other");
    }

    #[test]
    fn a_watch_sees_what_starts_while_it_looks() {
        let t = std::thread::spawn(|| {
            std::thread::sleep(Duration::from_millis(200));
            let c: Vec<_> = (0..5)
                .map(|_| {
                    std::process::Command::new("sleep")
                        .arg("0.4")
                        .spawn()
                        .unwrap()
                })
                .collect();
            for mut c in c {
                c.wait().unwrap();
            }
        });
        let (started, by) = watch(Path::new("/proc"), 1).unwrap();
        t.join().unwrap();
        assert!(started >= 5, "started {started}");
        assert!(by.iter().map(|b| b.1).sum::<u64>() >= 5, "{by:?}");
        assert!(
            by.windows(2).all(|w| w[0].1 >= w[1].1),
            "most first: {by:?}"
        );
    }
}
