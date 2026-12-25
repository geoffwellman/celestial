//! Who starts the box's processes (b262): the kernel's own count of every
//! process started since boot, and a watch that names the service or agent
//! each new one belongs to. The kernel's count has every thread in it too; the
//! watch sees processes alone, and of those only the ones that live from one
//! look to the next.
//!
//! WHOSE IS A PROCESS. By its cgroup, as a rule: an agent's scope is named for
//! the agent. The exception is omp's worker daemon (`omp __omp_worker_daemon`),
//! which one agent started and which then outlives it: it stays in that agent's
//! old scope, and every service any agent starts through it starts there too.
//! A process in a scope that holds the daemon is judged by its own tree and
//! working directory instead ([`Owners::describe`]): a service's shell is
//! started in the working directory of the agent that started it, so that
//! agent is the owner when exactly one live agent works there. When that cannot
//! be told, it is omp's shared services, never the scope's agent.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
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

/// The services that host other people's work, by name: terminals (herdr) and
/// agents (rex, orca-serve, hermes-gateway). What belongs here is a service
/// whose processes are the work of the agents and people it hosts, not its own:
/// its starts are theirs, so it is never judged as a service. Matched by the
/// whole unit name, as a `.service` or a `.scope`.
const HOSTS: &[&str] = &["herdr", "rex", "orca-serve", "hermes-gateway"];

/// Whose a process is, by its cgroup. An agent's scope is named for the agent,
/// and an agent is never judged as a service: its work is what it does. The
/// steward's own units (`cel-steward`, `cel-steward-*`) start processes by
/// design, so they are never judged either, and neither is a host in
/// [`HOSTS`]. Only a `.service` unit is a service; a `.scope` holds whatever
/// someone runs in it, so it is a scope and not judged; a process with no unit
/// is nobody's.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Agent,
    Steward,
    Host,
    Service,
    Scope,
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
                .map(|u| (u, true))
                .or_else(|| c.strip_suffix(".scope").map(|u| (u, false)))
        })
    });
    let Some((unit, service)) = unit else {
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
    } else if HOSTS.contains(&unit) {
        Kind::Host
    } else if service {
        Kind::Service
    } else {
        Kind::Scope
    };
    Owner {
        name: unit.to_string(),
        kind,
    }
}

/// omp's worker daemon, and the shell omp starts for each service it runs.
const DAEMON: &str = "__omp_worker_daemon";
const SHELL: &str = "__omp_worker_shell_process";

/// The owner of a process that no agent started, or that cannot be told to
/// have been started by one: the daemon and its shared helpers.
pub const SHARED: &str = "omp's shared services";

fn shared() -> Owner {
    Owner {
        name: SHARED.into(),
        kind: Kind::Host,
    }
}

/// The owners of the processes in one look, read once per look: which scopes
/// hold omp's daemon now, and - read on first need - which agents work in which
/// directories. A process outside every daemon scope costs nothing beyond its
/// cgroup; only one in such a scope is read further.
pub struct Owners {
    root: PathBuf,
    /// The cgroup path of each scope that holds omp's daemon now.
    daemon_scopes: HashSet<String>,
    /// Each directory -> the agents whose live runtime works in it, from the
    /// runtimes outside every daemon scope.
    runtime_dirs: Option<HashMap<PathBuf, BTreeSet<String>>>,
}

impl Owners {
    /// Reads, once, the scopes that hold omp's daemon.
    pub fn new(root: &Path) -> Owners {
        let daemon_scopes = pids_in(root)
            .filter(|&pid| is_daemon(&argv_in(root, pid)))
            .filter_map(|pid| scope_in(root, pid))
            .collect();
        Owners {
            root: root.to_path_buf(),
            daemon_scopes,
            runtime_dirs: None,
        }
    }

    /// The owner of a process whose cgroup text is `cgroup`.
    pub fn owner_of(&mut self, pid: u32, cgroup: &str) -> Owner {
        self.describe(pid, cgroup).0
    }

    /// The owner, the name of the service a shell started it as (when one
    /// did), and whether the process sits in a scope that holds omp's daemon.
    pub fn describe(&mut self, pid: u32, cgroup: &str) -> (Owner, Option<String>, bool) {
        if !scope_of(cgroup).is_some_and(|s| self.daemon_scopes.contains(s)) {
            return (owner(cgroup), None, false);
        }
        let argv = argv_in(&self.root, pid);
        // The daemon is omp's own, and a runtime in a daemon's scope is not one
        // that scope names: it is shared rather than the scope's agent.
        if is_daemon(&argv) || is_runtime(&argv) {
            return (shared(), None, true);
        }
        match self.starter(pid) {
            Some((name, service)) => (
                Owner {
                    name,
                    kind: Kind::Agent,
                },
                Some(service),
                true,
            ),
            None => (shared(), None, true),
        }
    }

    /// The agent and service of the nearest shell above a process, or none.
    /// The service's name is its folder's name in the `--source` path; the
    /// agent is the one working in the shell's own directory, when exactly one
    /// is. Reaching the daemon or the top of the chain first is no starter.
    fn starter(&mut self, pid: u32) -> Option<(String, String)> {
        let mut p = pid;
        for _ in 0..32 {
            let argv = argv_in(&self.root, p);
            if is_daemon(&argv) {
                return None;
            }
            if is_shell(&argv) {
                let src = argv
                    .iter()
                    .position(|a| a == "--source")
                    .and_then(|i| argv.get(i + 1))?;
                let service = Path::new(src).parent()?.file_name()?.to_str()?.to_string();
                let dir = std::fs::read_link(self.root.join(p.to_string()).join("cwd")).ok()?;
                return Some((self.agent_in(&dir)?, service));
            }
            p = ppid_in(&self.root, p)?;
            if p <= 1 {
                return None;
            }
        }
        None
    }

    /// The one agent whose live runtime works in `dir`, or none when no agent
    /// or more than one does.
    fn agent_in(&mut self, dir: &Path) -> Option<String> {
        if self.runtime_dirs.is_none() {
            let mut m: HashMap<PathBuf, BTreeSet<String>> = HashMap::new();
            for pid in pids_in(&self.root) {
                let argv = argv_in(&self.root, pid);
                if !is_runtime(&argv) {
                    continue;
                }
                let Some(cg) = cgroup_text_in(&self.root, pid) else {
                    continue;
                };
                if scope_of(&cg).is_some_and(|s| self.daemon_scopes.contains(s)) {
                    continue;
                }
                let of = owner(&cg);
                if of.kind != Kind::Agent {
                    continue;
                }
                let Ok(cwd) = std::fs::read_link(self.root.join(pid.to_string()).join("cwd"))
                else {
                    continue;
                };
                m.entry(cwd).or_default().insert(of.name);
            }
            self.runtime_dirs = Some(m);
        }
        let names = self.runtime_dirs.as_ref()?.get(dir)?;
        if names.len() == 1 {
            names.iter().next().cloned()
        } else {
            None
        }
    }
}

fn pids_in(root: &Path) -> impl Iterator<Item = u32> {
    std::fs::read_dir(root)
        .into_iter()
        .flatten()
        .filter_map(|e| e.ok()?.file_name().to_str()?.parse::<u32>().ok())
}

fn argv_in(root: &Path, pid: u32) -> Vec<String> {
    std::fs::read(root.join(pid.to_string()).join("cmdline"))
        .map(|b| {
            b.split(|c| *c == 0)
                .filter(|w| !w.is_empty())
                .map(|w| String::from_utf8_lossy(w).into_owned())
                .collect()
        })
        .unwrap_or_default()
}

fn cgroup_text_in(root: &Path, pid: u32) -> Option<String> {
    std::fs::read_to_string(root.join(pid.to_string()).join("cgroup")).ok()
}

fn scope_in(root: &Path, pid: u32) -> Option<String> {
    cgroup_text_in(root, pid).and_then(|c| scope_of(&c).map(str::to_string))
}

/// The cgroup path of a `/proc/<pid>/cgroup` text (its v2 line, `0::<path>`).
fn scope_of(cgroup: &str) -> Option<&str> {
    cgroup.lines().find_map(|l| l.strip_prefix("0::"))
}

fn ppid_in(root: &Path, pid: u32) -> Option<u32> {
    let stat = std::fs::read_to_string(root.join(pid.to_string()).join("stat")).ok()?;
    stat.rsplit_once(')')?
        .1
        .split_whitespace()
        .nth(1)?
        .parse()
        .ok()
}

fn basename(a: &str) -> &str {
    a.rsplit('/').next().unwrap_or(a)
}

/// An omp process: the runtime itself or one of its helpers.
fn is_omp(argv: &[String]) -> bool {
    argv.first().is_some_and(|a| {
        let n = basename(a);
        n == "omp" || n.starts_with("omp.")
    })
}

fn is_daemon(argv: &[String]) -> bool {
    is_omp(argv) && argv.get(1).is_some_and(|a| a == DAEMON)
}

fn is_shell(argv: &[String]) -> bool {
    is_omp(argv) && argv.get(1).is_some_and(|a| a == SHELL)
}

/// An agent's runtime (omp, pi, claude, codex, opencode or agy), not one of
/// its `__` helpers. Judged by the program's name, as lib/rex.sh judges it.
fn is_runtime(argv: &[String]) -> bool {
    argv.first().is_some_and(|a| {
        let n = basename(a);
        matches!(n, "omp" | "pi" | "claude" | "codex" | "opencode" | "agy")
            || n.starts_with("omp.")
            || n.starts_with("pi.")
    }) && !argv.get(1).is_some_and(|a| a.starts_with("__"))
}

/// What `cel process-owner <pid>` prints: the owner's name, its kind, the
/// service's name (or `-`) and `daemon` or `plain` for the scope it sits in.
pub fn owner_cmd(args: &[String]) -> i32 {
    let pid = match args {
        [p] => match p.parse::<u32>() {
            Ok(n) => n,
            Err(_) => return usage_owner(),
        },
        _ => return usage_owner(),
    };
    let root = std::env::var("CEL_PROC")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "/proc".into());
    let root = Path::new(&root);
    let Some(cg) = cgroup_text_in(root, pid) else {
        eprintln!("cel process-owner: process {pid} is not running");
        return 1;
    };
    let mut owners = Owners::new(root);
    let (of, service, daemon) = owners.describe(pid, &cg);
    let kind = format!("{:?}", of.kind).to_lowercase();
    println!(
        "{}\t{kind}\t{}\t{}",
        of.name,
        service.as_deref().unwrap_or("-"),
        if daemon { "daemon" } else { "plain" }
    );
    0
}

fn usage_owner() -> i32 {
    eprintln!("usage: cel process-owner <pid>");
    2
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
    let mut owners = Owners::new(root);
    let mut by: BTreeMap<String, Seen> = BTreeMap::new();
    let from = count()?;
    let end = Instant::now() + Duration::from_secs(secs);
    while Instant::now() < end {
        for pid in pids() {
            if known.insert(pid) {
                if let Ok(c) = std::fs::read_to_string(root.join(pid.to_string()).join("cgroup")) {
                    let o = owners.owner_of(pid, &c);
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

    /// One case for each kind of unit: a `.service` is a service; a `.scope`
    /// holds whatever someone runs and is never a service; an agent's scope is
    /// an agent; the steward's units are the steward's; no unit is nobody's.
    #[test]
    fn each_kind_of_unit_has_its_kind() {
        let of = |c: &str| owner(&format!("0::{c}\n"));
        assert_eq!(of("/app.slice/cel-dash.service").kind, Kind::Service);
        assert_eq!(of("/app.slice/cel-dash.service").name, "cel-dash");
        assert_eq!(of("/app.slice/box.service/child").kind, Kind::Service);
        assert_eq!(of("/user.slice/session-3.scope").kind, Kind::Scope);
        assert_eq!(of("/user.slice/session-3.scope").name, "session-3");
        assert_eq!(of("/app.slice/docker-4b8f.scope").kind, Kind::Scope);
        assert_eq!(of("/app.slice/docker-4b8f.scope").name, "docker-4b8f");
        assert_eq!(of("/app.slice/orca-daemon-9.scope").kind, Kind::Scope);
        assert_eq!(
            of("/app.slice/cel-agent-widget-orch-1797904772-203953.scope").kind,
            Kind::Agent
        );
        assert_eq!(of("/app.slice/cel-steward.service").kind, Kind::Steward);
        assert_eq!(of("/app.slice/cel-steward-gc.service").kind, Kind::Steward);
        assert_eq!(owner("0::/\n").kind, Kind::Other);
    }

    /// Each host, as its service and as its scope, is a host and not judged.
    #[test]
    fn each_name_in_the_host_list_is_a_host() {
        assert!(!HOSTS.is_empty());
        for name in HOSTS {
            let service = owner(&format!("0::/app.slice/{name}.service\n"));
            assert_eq!(
                (service.name.as_str(), service.kind),
                (*name, Kind::Host),
                "{name}.service"
            );
            let scope = owner(&format!("0::/app.slice/{name}.scope\n"));
            assert_eq!(scope.kind, Kind::Host, "{name}.scope");
        }
    }

    /// The host list is by whole name: a unit that only starts with one is a service.
    #[test]
    fn a_name_that_only_starts_like_a_host_is_a_service() {
        assert_eq!(owner("0::/app.slice/rex-cli.service\n").kind, Kind::Service);
        assert_eq!(
            owner("0::/app.slice/herdr-tools.service\n").kind,
            Kind::Service
        );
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
                stage(&r, pid, &[("cgroup", cgroup.as_bytes().to_vec())], None);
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

    /// A host and a scope start processes in the look too: neither is named as
    /// a service, and each keeps its own kind.
    #[test]
    fn a_look_leaves_out_the_hosts_and_the_scopes() {
        let root = std::env::temp_dir().join(format!("cel-proc-hosts-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(root.join("stat"), "btime 1796000000\nprocesses 100\n").unwrap();
        let r = root.clone();
        let t = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            for (pid, cgroup) in [
                (2001, "0::/app.slice/herdr.service"),
                (2002, "0::/user.slice/session-9.scope"),
                (2003, "0::/app.slice/cel-dash.service"),
            ] {
                stage(&r, pid, &[("cgroup", cgroup.as_bytes().to_vec())], None);
            }
            std::fs::write(r.join("stat"), "btime 1796000000\nprocesses 103\n").unwrap();
        });
        let look = watch(&root, 1).unwrap();
        t.join().unwrap();
        std::fs::remove_dir_all(&root).unwrap();
        let services: Vec<_> = look.services().collect();
        assert_eq!(services, vec![("cel-dash", 1)]);
        let kind = |name: &str| look.by.iter().find(|s| s.name == name).map(|s| s.kind);
        assert_eq!(kind("herdr"), Some(Kind::Host));
        assert_eq!(kind("session-9"), Some(Kind::Scope));
    }

    use std::path::PathBuf;

    // omp's worker daemon, as the box has it: the daemon sits in an agent's old
    // scope (widget-orch's), and every service any agent starts through it starts
    // there too - its shell, and the shell's children. The fixture is a fake
    // /proc, as `watch` reads the real one. No service record is written: the
    // starter is told from the process tree and the working directories alone.
    const OMP: &str = "/home/u/.local/bin/omp";
    const OMP_SCOPE: &str = "/user.slice/user-1000.slice/user@1000.service/cel.slice/cel-agents.slice/cel-agent-widget-orch-1796905532-55684.scope";
    const ORCH_SCOPE: &str = "/user.slice/user-1000.slice/user@1000.service/cel.slice/cel-agents.slice/cel-agent-alpha-orch-1797904772-203953.scope";
    const WIDGET_SCOPE: &str = "/user.slice/user-1000.slice/user@1000.service/cel.slice/cel-agents.slice/cel-agent-gadget-orch-1797904772-203953.scope";

    struct Fixture {
        root: PathBuf,
        repo: PathBuf,
        elsewhere: PathBuf,
        services: PathBuf,
    }

    fn fixture(tag: &str) -> Fixture {
        let base =
            std::env::temp_dir().join(format!("cel-proc-daemon-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let f = Fixture {
            root: base.join("proc"),
            repo: base.join("repos/celestial"),
            elsewhere: base.join("elsewhere"),
            services: base.join("daemon/services/9853ac51d099be9f"),
        };
        std::fs::create_dir_all(&f.root).unwrap();
        std::fs::create_dir_all(&f.repo).unwrap();
        std::fs::create_dir_all(&f.elsewhere).unwrap();
        std::fs::write(f.root.join("stat"), "btime 1796000000\nprocesses 100\n").unwrap();
        f
    }

    /// The path omp gives a service's shell: its folder's name is the service's.
    fn service_path(f: &Fixture, name: &str) -> String {
        f.services.join(name).join("shell.sh").display().to_string()
    }

    /// A fake process's files are written under a staging name and renamed into
    /// its pid's folder at once, with its working directory as a link: a look
    /// that finds the folder finds all of it (the real /proc has every file the
    /// moment its pid is listed).
    fn stage(root: &Path, pid: u32, files: &[(&str, Vec<u8>)], cwd: Option<&Path>) {
        let tmp = root.join(format!(".stage-{pid}"));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        for (name, body) in files {
            std::fs::write(tmp.join(name), body).unwrap();
        }
        if let Some(dir) = cwd {
            std::os::unix::fs::symlink(dir, tmp.join("cwd")).unwrap();
        }
        std::fs::rename(&tmp, root.join(pid.to_string())).unwrap();
    }

    /// One fake process: its argv (NUL-joined, as /proc has it), its cgroup, its
    /// parent and its working directory.
    fn put(root: &Path, pid: u32, ppid: u32, cgroup: &str, argv: &[&str], cwd: Option<&Path>) {
        let cmd: Vec<u8> = argv.iter().flat_map(|a| a.bytes().chain([0])).collect();
        stage(
            root,
            pid,
            &[
                ("cmdline", cmd),
                ("cgroup", format!("0::{cgroup}\n").into_bytes()),
                (
                    "stat",
                    format!("{pid} (p) S {ppid} {ppid} {ppid} 0\n").into_bytes(),
                ),
            ],
            cwd,
        );
    }

    fn named(look: &Look) -> Vec<(String, Kind, u64)> {
        look.by
            .iter()
            .map(|s| (s.name.clone(), s.kind, s.n))
            .collect()
    }

    /// A service another agent started through the daemon is that agent's, not
    /// the scope's: the agent working in the service's directory is named.
    #[test]
    fn a_service_of_another_agent_under_the_daemon_is_named_for_its_starter() {
        let f = fixture("starter");
        let src = service_path(&f, "probe-service");
        put(
            &f.root,
            3001,
            1,
            OMP_SCOPE,
            &[OMP, "__omp_worker_daemon"],
            None,
        );
        put(
            &f.root,
            3004,
            1,
            ORCH_SCOPE,
            &[OMP, "--auto-approve"],
            Some(f.repo.as_path()),
        );
        let root = f.root.clone();
        let repo = f.repo.clone();
        let t = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            let shell = [
                OMP,
                "__omp_worker_shell_process",
                "--source",
                src.as_str(),
                "--",
                "sleep loop",
            ];
            put(&root, 3002, 3001, OMP_SCOPE, &shell, Some(repo.as_path()));
            for pid in 3010..3015 {
                put(&root, pid, 3002, OMP_SCOPE, &["/bin/sleep", "0.3"], None);
            }
            std::fs::write(root.join("stat"), "btime 1796000000\nprocesses 120\n").unwrap();
        });
        let look = watch(&f.root, 1).unwrap();
        t.join().unwrap();
        let by = named(&look);
        assert!(
            by.iter()
                .any(|(n, k, c)| n == "alpha-orch" && *k == Kind::Agent && *c >= 6),
            "{by:?}"
        );
        assert!(!by.iter().any(|(n, ..)| n == "widget-orch"), "{by:?}");
    }

    /// Two live agents working in the service's directory: neither is named
    /// for it, and the scope's agent is not either.
    #[test]
    fn two_agents_in_the_services_directory_make_it_omp_s_shared_services() {
        let f = fixture("two");
        let src = service_path(&f, "probe-service");
        put(
            &f.root,
            3001,
            1,
            OMP_SCOPE,
            &[OMP, "__omp_worker_daemon"],
            None,
        );
        put(
            &f.root,
            3004,
            1,
            ORCH_SCOPE,
            &[OMP, "--auto-approve"],
            Some(f.repo.as_path()),
        );
        put(
            &f.root,
            3005,
            1,
            WIDGET_SCOPE,
            &[OMP, "--auto-approve"],
            Some(f.repo.as_path()),
        );
        let root = f.root.clone();
        let repo = f.repo.clone();
        let t = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            let shell = [
                OMP,
                "__omp_worker_shell_process",
                "--source",
                src.as_str(),
                "--",
                "sleep loop",
            ];
            put(&root, 3002, 3001, OMP_SCOPE, &shell, Some(repo.as_path()));
            for pid in 3010..3015 {
                put(&root, pid, 3002, OMP_SCOPE, &["/bin/sleep", "0.3"], None);
            }
            std::fs::write(root.join("stat"), "btime 1796000000\nprocesses 120\n").unwrap();
        });
        let look = watch(&f.root, 1).unwrap();
        t.join().unwrap();
        let by = named(&look);
        assert!(
            by.iter()
                .any(|(n, k, c)| n == "omp's shared services" && *k == Kind::Host && *c >= 6),
            "{by:?}"
        );
        assert!(
            !by.iter()
                .any(|(n, ..)| n == "widget-orch" || n == "alpha-orch" || n == "gadget-orch"),
            "{by:?}"
        );
    }

    /// A service started from a directory no live agent works in, and a child
    /// of the daemon that no shell started, are omp's shared services: never the
    /// agent whose old scope the daemon sits in.
    #[test]
    fn a_service_from_no_agents_directory_is_omp_s_shared_services() {
        let f = fixture("shared");
        let src = service_path(&f, "other-service");
        put(
            &f.root,
            3001,
            1,
            OMP_SCOPE,
            &[OMP, "__omp_worker_daemon"],
            None,
        );
        put(
            &f.root,
            3004,
            1,
            ORCH_SCOPE,
            &[OMP, "--auto-approve"],
            Some(f.repo.as_path()),
        );
        let root = f.root.clone();
        let elsewhere = f.elsewhere.clone();
        let t = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            let shell = [
                OMP,
                "__omp_worker_shell_process",
                "--source",
                src.as_str(),
                "--",
                "sleep loop",
            ];
            put(
                &root,
                3002,
                3001,
                OMP_SCOPE,
                &shell,
                Some(elsewhere.as_path()),
            );
            for pid in 3010..3015 {
                put(&root, pid, 3002, OMP_SCOPE, &["/bin/sleep", "0.3"], None);
            }
            put(
                &root,
                3020,
                3001,
                OMP_SCOPE,
                &["node", "mcp-server.js"],
                None,
            );
            std::fs::write(root.join("stat"), "btime 1796000000\nprocesses 130\n").unwrap();
        });
        let look = watch(&f.root, 1).unwrap();
        t.join().unwrap();
        let by = named(&look);
        assert!(
            by.iter()
                .any(|(n, k, c)| n == "omp's shared services" && *k == Kind::Host && *c >= 7),
            "{by:?}"
        );
        assert!(
            !by.iter()
                .any(|(n, ..)| n == "widget-orch" || n == "alpha-orch"),
            "{by:?}"
        );
    }
}
