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

/// Whose a process is, by its cgroup. An agent's scope is named for the agent,
/// and an agent is never judged as a service: its work is what it does. The
/// steward's own units (`cel-steward`, `cel-steward-*`) start processes by
/// design, so they are never judged either. Any other unit is a service; a
/// process with no unit is nobody's.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Agent,
    Steward,
    Service,
    Other,
}

/// The name `cel doctor` shows for a cgroup's owner, and the owner's kind.
#[derive(Debug, PartialEq, Eq)]
pub struct Owner {
    pub name: String,
    pub kind: Kind,
}

/// The owner of a `/proc/<pid>/cgroup` text: its innermost systemd unit, an
/// agent's scope by the agent's name.
pub fn owner(cgroup: &str) -> Owner {
    let unit = cgroup.lines().find_map(|l| {
        l.rsplit('/').find_map(|c| {
            c.strip_suffix(".service")
                .or_else(|| c.strip_suffix(".scope"))
        })
    });
    let Some(unit) = unit else {
        return Owner {
            name: "other".into(),
            kind: Kind::Other,
        };
    };
    if unit.starts_with("cel-agent-") {
        // cel-agent-<name>-<started>-<pid>; a scope that does not say so keeps its unit name
        let agent = unit.strip_prefix("cel-agent-").and_then(|a| {
            let mut parts = a.rsplitn(3, '-');
            let number = |s: Option<&str>| {
                s.is_some_and(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
            };
            (number(parts.next()) && number(parts.next()))
                .then(|| parts.next())
                .flatten()
        });
        return Owner {
            name: agent.unwrap_or(unit).to_string(),
            kind: Kind::Agent,
        };
    }
    let kind = if unit == "cel-steward" || unit.starts_with("cel-steward-") {
        Kind::Steward
    } else {
        Kind::Service
    };
    Owner {
        name: unit.to_string(),
        kind,
    }
}

/// One look at the box: what the kernel counted as started over `secs`, and
/// which owners started how many of the processes that lived from one look to
/// the next.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Look {
    /// The seconds the look watched.
    pub secs: u64,
    /// The processes the kernel counted as started over the look.
    pub started: u64,
    /// Each owner's count, most first.
    pub by: Vec<Seen>,
}

/// One owner's processes that started during a look.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Seen {
    pub name: String,
    pub kind: Kind,
    pub n: u64,
}

impl Look {
    /// The services that started any, most first among them as in `by`: no
    /// agent, no steward's unit, no process with no unit.
    pub fn services(&self) -> impl Iterator<Item = (&str, u64)> + '_ {
        self.by
            .iter()
            .filter(|s| s.kind == Kind::Service)
            .map(|s| (s.name.as_str(), s.n))
    }
}

/// The processes started under `root` (`/proc`) in `secs`, and how many of
/// them each owner started, most first. One that ends between two looks is
/// counted in the total only.
pub fn watch(root: &Path, secs: u64) -> Option<Look> {
    let count = || counted(&std::fs::read_to_string(root.join("stat")).ok()?).map(|c| c.0);
    let pids = || {
        std::fs::read_dir(root)
            .into_iter()
            .flatten()
            .filter_map(|e| e.ok()?.file_name().to_str()?.parse::<u32>().ok())
    };
    let mut known: HashSet<u32> = pids().collect();
    let mut by: BTreeMap<String, Seen> = BTreeMap::new();
    let from = count()?;
    let end = Instant::now() + Duration::from_secs(secs);
    while Instant::now() < end {
        for pid in pids() {
            if known.insert(pid) {
                if let Ok(c) = std::fs::read_to_string(root.join(pid.to_string()).join("cgroup")) {
                    let o = owner(&c);
                    by.entry(o.name.clone())
                        .or_insert_with(|| Seen {
                            name: o.name,
                            kind: o.kind,
                            n: 0,
                        })
                        .n += 1;
                }
            }
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    let mut by: Vec<Seen> = by.into_values().collect();
    by.sort_by(|a, b| b.n.cmp(&a.n).then_with(|| a.name.cmp(&b.name)));
    Some(Look {
        secs,
        started: count()?.saturating_sub(from),
        by,
    })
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
    let Some(look) = watch(Path::new("/proc"), secs) else {
        eprintln!("cel processes-started: /proc/stat cannot be read");
        return 1;
    };
    println!("{} {secs}", look.started);
    for s in look.by {
        println!("{} {}", s.n, s.name);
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
    fn an_owner_is_the_agent_the_steward_or_the_service() {
        let slice = "0::/user.slice/user-1000.slice/user@1000.service";
        let of = |c: &str| owner(&format!("{slice}{c}\n"));
        assert_eq!(of("/app.slice/cel-steward.service").name, "cel-steward");
        assert_eq!(of("/app.slice/cel-steward.service").kind, Kind::Steward);
        assert_eq!(of("/app.slice/cel-steward-gc.service").kind, Kind::Steward);
        assert_eq!(of("/app.slice/cel-dash.service").kind, Kind::Service);
        let agent = of("/app.slice/cel-agent-widget-orch-1797904772-203953.scope");
        assert_eq!(
            (agent.name.as_str(), agent.kind),
            ("widget-orch", Kind::Agent)
        );
        // a name that ends in a number keeps it
        let pr = of("/app.slice/cel-agent-widget-pr-863-review-1798104203-1463236.scope");
        assert_eq!(pr.name, "widget-pr-863-review");
        assert_eq!(pr.kind, Kind::Agent);
        assert_eq!(of("/app.slice/cel-agent-odd.scope").name, "cel-agent-odd");
        assert_eq!(of("/app.slice/box.service/child").name, "box");
        assert_eq!(owner("0::/\n").name, "other");
        assert_eq!(owner("0::/\n").kind, Kind::Other);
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
        let look = watch(Path::new("/proc"), 1).unwrap();
        t.join().unwrap();
        assert!(look.started >= 5, "started {}", look.started);
        assert!(
            look.by.iter().map(|b| b.n).sum::<u64>() >= 5,
            "{:?}",
            look.by
        );
        assert!(look.by.windows(2).all(|w| w[0].n >= w[1].n), "most first");
        assert_eq!(look.secs, 1);
    }

    /// A fixture /proc: two services, an agent and the steward's own unit start
    /// processes while the look runs. Only the services are named in its
    /// services, and each one with the count it started.
    #[test]
    fn a_look_names_services_and_leaves_out_agents_and_the_steward() {
        let root = std::env::temp_dir().join(format!("cel-proc-look-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(root.join("stat"), "btime 1796000000\nprocesses 100\n").unwrap();
        let r = root.clone();
        let t = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            let starts = [
                (
                    1001,
                    "0::/app.slice/cel-agent-widget-orch-1797904772-203953.scope",
                ),
                (1002, "0::/app.slice/cel-dash.service"),
                (1003, "0::/app.slice/cel-steward-gc.service"),
                (1004, "0::/app.slice/cel-dash.service"),
                (1005, "0::/app.slice/cel-steward.service"),
            ];
            for (pid, cgroup) in starts {
                let d = r.join(pid.to_string());
                std::fs::create_dir_all(&d).unwrap();
                std::fs::write(d.join("cgroup"), cgroup).unwrap();
            }
            std::fs::write(r.join("stat"), "btime 1796000000\nprocesses 105\n").unwrap();
        });
        let look = watch(&root, 1).unwrap();
        t.join().unwrap();
        std::fs::remove_dir_all(&root).unwrap();
        assert_eq!(look.started, 5);
        assert_eq!(look.secs, 1);
        let services: Vec<_> = look.services().collect();
        assert_eq!(services, vec![("cel-dash", 2)]);
        let agents: Vec<_> = look
            .by
            .iter()
            .filter(|s| s.kind == Kind::Agent)
            .map(|s| (s.name.as_str(), s.n))
            .collect();
        assert_eq!(agents, vec![("widget-orch", 1)]);
    }
}
