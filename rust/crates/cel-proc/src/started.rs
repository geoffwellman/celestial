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
//! A process in a scope that holds the daemon is judged by what is above it in
//! that scope instead ([`Owners::describe`]). Below a runtime alone, it is the
//! scope's agent's own. Below the shell omp starts for each service, it is that
//! service's: omp files a service under a hash of the project folder of the
//! agent that started it, so the starter is the one agent whose omp works in
//! the folder with that hash. The folder the service itself runs in proves
//! nothing: a command may begin with `cd`. When the starter cannot be told, it
//! is omp's shared services, never the scope's agent.

use crate::wyhash::wyhash;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::os::unix::ffi::OsStrExt;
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
/// hold omp's daemon now, and - read on first need - which agent's omp works in
/// which folder. A process outside every daemon scope costs nothing beyond its
/// cgroup; only one in such a scope is read further.
pub struct Owners {
    root: PathBuf,
    /// The cgroup path of each scope that holds omp's daemon now.
    daemon_scopes: HashSet<String>,
    /// The hash of each folder an omp runtime works in -> the agent there, or
    /// None when it is nobody's (an omp started by hand) or more than one's.
    projects: Option<HashMap<u64, Option<String>>>,
}

/// What is above a process within its scope.
enum Above {
    /// omp's shell for a service: the hash its starter's folder has, and the
    /// service's name.
    Service(u64, String),
    /// An agent's runtime, and neither a service's shell nor the daemon.
    Runtime,
    /// The daemon itself, or nothing that says whose it is.
    Nobody,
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
            projects: None,
        }
    }

    /// The owner of a process whose cgroup text is `cgroup`.
    pub fn owner_of(&mut self, pid: u32, cgroup: &str) -> Owner {
        self.describe(pid, cgroup).0
    }

    /// The owner, the name of the service it belongs to (when it is one of
    /// omp's), and whether the process sits in a scope that holds omp's daemon.
    pub fn describe(&mut self, pid: u32, cgroup: &str) -> (Owner, Option<String>, bool) {
        let Some(scope) = scope_of(cgroup).filter(|s| self.daemon_scopes.contains(*s)) else {
            return (owner(cgroup), None, false);
        };
        match self.above(pid, scope) {
            Above::Service(project, service) => {
                let of = self.agent_of(project).map_or_else(shared, |name| Owner {
                    name,
                    kind: Kind::Agent,
                });
                (of, Some(service), true)
            }
            Above::Runtime => (owner(cgroup), None, true),
            Above::Nobody => (shared(), None, true),
        }
    }

    /// What is above a process, itself included, up to the edge of its scope.
    /// A shell of omp's is a service's only below the daemon: an agent's own
    /// terminal commands run in one too, below its runtime.
    fn above(&self, pid: u32, scope: &str) -> Above {
        let mut service = None;
        let mut runtime = false;
        let mut p = pid;
        for _ in 0..32 {
            let argv = argv_in(&self.root, p);
            if is_daemon(&argv) {
                return service.unwrap_or(Above::Nobody);
            }
            if is_shell(&argv) {
                service = service_of(&argv);
            }
            runtime |= is_runtime(&argv);
            match ppid_in(&self.root, p) {
                Some(up) if scope_in(&self.root, up).as_deref() == Some(scope) => p = up,
                _ => break,
            }
        }
        if runtime {
            Above::Runtime
        } else {
            Above::Nobody
        }
    }

    /// The one agent whose omp works in the folder with this hash. None when no
    /// omp does, more than one agent's does, or one does that is no agent's.
    fn agent_of(&mut self, project: u64) -> Option<String> {
        if self.projects.is_none() {
            let mut m: HashMap<u64, Option<String>> = HashMap::new();
            for pid in pids_in(&self.root) {
                let argv = argv_in(&self.root, pid);
                if !is_omp(&argv) || !is_runtime(&argv) {
                    continue;
                }
                let at = self.root.join(pid.to_string());
                let Ok(cwd) = std::fs::read_link(at.join("cwd")) else {
                    continue;
                };
                let name = self.agent_running(pid);
                m.entry(wyhash(cwd.as_os_str().as_bytes()))
                    .and_modify(|n| {
                        if *n != name {
                            *n = None;
                        }
                    })
                    .or_insert(name);
            }
            self.projects = Some(m);
        }
        self.projects.as_ref()?.get(&project)?.clone()
    }

    /// The agent a runtime is, or None when it is no agent's: started by hand,
    /// or itself a service of omp's.
    fn agent_running(&self, pid: u32) -> Option<String> {
        let cg = cgroup_text_in(&self.root, pid)?;
        let scope = scope_of(&cg)?;
        if self.daemon_scopes.contains(scope) && !matches!(self.above(pid, scope), Above::Runtime) {
            return None;
        }
        let of = owner(&cg);
        (of.kind == Kind::Agent).then_some(of.name)
    }
}

/// The service a shell of omp's runs, from its `--source <...>/<hash of the
/// starter's folder>/<service>/shell.sh`.
fn service_of(argv: &[String]) -> Option<Above> {
    let at = argv.iter().position(|a| a == "--source")?;
    let folder = Path::new(argv.get(at + 1)?).parent()?;
    let project = folder.parent()?.file_name()?.to_str()?;
    Some(Above::Service(
        u64::from_str_radix(project, 16).ok()?,
        folder.file_name()?.to_str()?.to_string(),
    ))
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

    // omp's worker daemon, as the box has it: the daemon sits in an agent's
    // scope (widget-orch's), and every service any agent starts through it
    // starts there too - its shell, and the shell's children. The fixture is a
    // fake /proc, as `watch` reads the real one.
    const OMP: &str = "/home/u/.local/bin/omp";
    const WIDGET: &str = "cel-agent-widget-orch-1796905532-55684.scope";
    const ALPHA: &str = "cel-agent-alpha-orch-1797904772-203953.scope";
    const GADGET: &str = "cel-agent-gadget-orch-1797904772-203954.scope";

    fn cg(unit: &str) -> String {
        format!(
            "0::/user.slice/user-1000.slice/user@1000.service/cel.slice/cel-agents.slice/{unit}\n"
        )
    }

    struct Fixture {
        base: PathBuf,
        root: PathBuf,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.base);
        }
    }

    /// The daemon, pid 3001, in widget-orch's scope.
    fn fixture(tag: &str) -> Fixture {
        let base =
            std::env::temp_dir().join(format!("cel-proc-daemon-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let f = Fixture {
            root: base.join("proc"),
            base,
        };
        std::fs::create_dir_all(&f.root).unwrap();
        std::fs::write(f.root.join("stat"), "btime 1796000000\nprocesses 100\n").unwrap();
        f.put(3001, 1, WIDGET, &[OMP, DAEMON], None);
        f
    }

    impl Fixture {
        /// One fake process: its parent, scope, argv (NUL-joined, as /proc has
        /// it) and working directory.
        fn put(&self, pid: u32, ppid: u32, unit: &str, argv: &[&str], cwd: Option<&str>) {
            put(&self.root, pid, ppid, unit, argv, cwd);
        }

        /// An agent's omp at work in `cwd`.
        fn runtime(&self, pid: u32, unit: &str, cwd: &str) {
            self.put(pid, 1, unit, &[OMP, "--auto-approve"], Some(cwd));
        }

        /// The shell omp starts for a service of whoever works in `project`,
        /// itself running in `cwd`; its child is pid + 1.
        fn service(&self, pid: u32, project: &str, cwd: &str) {
            let src = source(project, "probe");
            self.put(
                pid,
                3001,
                WIDGET,
                &[OMP, SHELL, "--source", &src, "--", "x"],
                Some(cwd),
            );
            self.put(pid + 1, pid, WIDGET, &["/bin/sleep", "9"], Some(cwd));
        }

        /// Whose a process in the daemon's scope is, and its service.
        fn whose(&self, pid: u32) -> (String, String) {
            let (of, service, daemon) = Owners::new(&self.root).describe(pid, &cg(WIDGET));
            assert!(daemon);
            assert_eq!(of.kind == Kind::Host, of.name == SHARED);
            (of.name, service.unwrap_or_default())
        }
    }

    fn source(project: &str, service: &str) -> String {
        format!(
            "/run/daemon/services/{:016x}/{service}/shell.sh",
            wyhash(project.as_bytes())
        )
    }

    /// A fake process's files are written under a staging name and renamed into
    /// its pid's folder at once, with its working directory as a link: a look
    /// that finds the folder finds all of it (the real /proc has every file the
    /// moment its pid is listed).
    fn stage(root: &Path, pid: u32, files: &[(&str, Vec<u8>)], cwd: Option<&str>) {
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

    fn put(root: &Path, pid: u32, ppid: u32, unit: &str, argv: &[&str], cwd: Option<&str>) {
        let cmd: Vec<u8> = argv.iter().flat_map(|a| a.bytes().chain([0])).collect();
        let stat = format!("{pid} (p) S {ppid} {ppid} {ppid} 0\n").into_bytes();
        stage(
            root,
            pid,
            &[
                ("cmdline", cmd),
                ("cgroup", cg(unit).into_bytes()),
                ("stat", stat),
            ],
            cwd,
        );
    }

    fn is(name: &str, service: &str) -> (String, String) {
        (name.into(), service.into())
    }

    /// The look counts what a service starts for the agent that started it.
    #[test]
    fn a_look_counts_a_service_for_its_starter_not_for_the_scopes_agent() {
        let f = fixture("look");
        f.runtime(3004, ALPHA, "/ws/alpha");
        let root = f.root.clone();
        let t = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            let src = source("/ws/alpha", "probe");
            put(
                &root,
                3002,
                3001,
                WIDGET,
                &[OMP, SHELL, "--source", &src, "--", "x"],
                None,
            );
            for pid in 3010..3015 {
                put(&root, pid, 3002, WIDGET, &["/bin/sleep", "0.3"], None);
            }
            std::fs::write(root.join("stat"), "btime 1796000000\nprocesses 120\n").unwrap();
        });
        let look = watch(&f.root, 1).unwrap();
        t.join().unwrap();
        let by: Vec<(&str, Kind, u64)> = look
            .by
            .iter()
            .map(|s| (s.name.as_str(), s.kind, s.n))
            .collect();
        assert!(
            by.iter()
                .any(|b| b.0 == "alpha-orch" && b.1 == Kind::Agent && b.2 >= 6),
            "{by:?}"
        );
        assert!(!by.iter().any(|b| b.0 == "widget-orch"), "{by:?}");
    }

    /// `cd <another agent's folder> && serve` is still its starter's.
    #[test]
    fn a_service_is_its_starters_wherever_it_runs() {
        let f = fixture("cd");
        f.runtime(3004, ALPHA, "/ws/alpha");
        f.runtime(3005, GADGET, "/ws/gadget");
        f.service(3010, "/ws/alpha", "/ws/gadget");
        assert_eq!(f.whose(3010), is("alpha-orch", "probe"));
        assert_eq!(f.whose(3011), is("alpha-orch", "probe"));
    }

    /// Nobody is named when the folder does not say one agent: two work there,
    /// an omp somebody started by hand does too, or none does now.
    #[test]
    fn a_service_whose_starter_cannot_be_told_is_omps_shared_services() {
        let two = fixture("two");
        two.runtime(3004, ALPHA, "/ws/alpha");
        two.runtime(3005, GADGET, "/ws/alpha");
        two.service(3010, "/ws/alpha", "/ws/alpha");
        assert_eq!(two.whose(3011), is(SHARED, "probe"));

        let hand = fixture("hand");
        hand.runtime(3004, ALPHA, "/ws/alpha");
        hand.runtime(3005, "session-7.scope", "/ws/alpha");
        hand.service(3010, "/ws/alpha", "/ws/alpha");
        assert_eq!(hand.whose(3011), is(SHARED, "probe"));

        let gone = fixture("gone");
        gone.runtime(3004, ALPHA, "/ws/alpha");
        gone.service(3010, "/ws/elsewhere", "/ws/alpha");
        assert_eq!(gone.whose(3011), is(SHARED, "probe"));
    }

    /// The daemon in the scope of an agent that is still at work: what that
    /// agent's runtime runs is its own, what the daemon runs is not, and its
    /// omp counts among those at work in a folder.
    #[test]
    fn in_a_live_agents_scope_its_own_work_is_its_own_and_the_daemons_is_not() {
        let f = fixture("live");
        f.runtime(2000, WIDGET, "/ws/widget");
        f.put(
            2001,
            2000,
            WIDGET,
            &["/bin/bash", "-c", "make"],
            Some("/ws/widget"),
        );
        f.put(2002, 2001, WIDGET, &["cc", "x.c"], Some("/ws/widget"));
        // a command in a terminal of its own: omp's shell too, below the runtime
        let seed = "/tmp/omp-shell-seed-1.sh";
        f.put(
            2003,
            2000,
            WIDGET,
            &[OMP, SHELL, "--source", seed, "--", "top"],
            None,
        );
        f.put(2004, 2003, WIDGET, &["top"], None);
        f.put(3020, 3001, WIDGET, &["node", "mcp-server.js"], None);
        // its parent has gone: nothing says whose it was
        f.put(3021, 1, WIDGET, &["node", "left.js"], None);
        assert_eq!(f.whose(2000), is("widget-orch", ""));
        assert_eq!(f.whose(2002), is("widget-orch", ""));
        assert_eq!(f.whose(2004), is("widget-orch", ""));
        assert_eq!(f.whose(3001), is(SHARED, ""));
        assert_eq!(f.whose(3020), is(SHARED, ""));
        assert_eq!(f.whose(3021), is(SHARED, ""));

        f.service(3010, "/ws/widget", "/ws/widget");
        assert_eq!(f.whose(3011), is("widget-orch", "probe"));
        // a second agent in its folder: neither is named
        f.runtime(3005, GADGET, "/ws/widget");
        assert_eq!(f.whose(3011), is(SHARED, "probe"));
    }
}
