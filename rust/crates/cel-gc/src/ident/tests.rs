//! The identity and the idle reap on a fixture /proc: a reviewer runtime of
//! ours in its pane is identified, and nothing else is; an identified agent
//! is stopped only after it was seen idle, unchanged, for the hours asked.

use super::*;
use std::os::unix::fs::symlink;
use std::path::PathBuf;

const ROLE_FLAG: &str = "--append-system-prompt-file";

/// What the bridge and herdr would answer, and the signals sent.
struct Fake {
    proc: PathBuf,
    ws: String,
    legacy: bool,
    int: bool,
    kids: String,
    info: String,
    list: Option<String>,
    sent: Vec<(u32, i32)>,
    exits_on: Option<i32>,
}

impl World for Fake {
    fn registry_path(&mut self, ws: &str) -> R<Option<String>> {
        Ok((ws == "alpha").then(|| self.ws.clone()))
    }
    fn injection(&mut self, _: &str, key: &str) -> R<Option<String>> {
        Ok(self.legacy.then(|| {
            if key == "strategy" {
                "append_flag_file".into()
            } else {
                ROLE_FLAG.into()
            }
        }))
    }
    fn signal_of(&mut self, _: &str) -> R<String> {
        Ok(if self.int {
            "int".into()
        } else {
            String::new()
        })
    }
    fn owned_children(&mut self, _: &str) -> R<String> {
        Ok(self.kids.clone())
    }
    fn process_info(&mut self, _: &str) -> Option<String> {
        Some(self.info.clone())
    }
    fn agent_list(&mut self) -> R<Option<String>> {
        Ok(self.list.clone())
    }
    fn signal(&mut self, pid: u32, sig: i32) -> bool {
        self.sent.push((pid, sig));
        if self.exits_on == Some(sig) {
            let _ = std::fs::write(
                self.proc.join(pid.to_string()).join("stat"),
                format!("{pid} (pi) Z 1\n"),
            );
        }
        true
    }
    fn pause(&mut self) {}
}

struct Box_ {
    t: PathBuf,
    proc: PathBuf,
    ws: String,
    home: String,
    wt: String,
}

fn fixture(tag: &str) -> Box_ {
    let t = std::env::temp_dir().join(format!("cel-gc-ident-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&t);
    let proc = t.join("proc");
    let ws = t.join("ws");
    let home = t.join("home");
    let wt = t.join("wt");
    for d in [
        proc.join("sys/kernel/random"),
        ws.join(".cel"),
        home.join(".hindsight"),
        wt.clone(),
    ] {
        std::fs::create_dir_all(d).unwrap();
    }
    std::fs::write(ws.join(".cel/role-reviewer.md"), "role\n").unwrap();
    std::fs::write(ws.join(".cel/role-orchestrator.md"), "role\n").unwrap();
    std::fs::write(home.join(".hindsight/mcp-server.js"), "").unwrap();
    std::fs::write(proc.join("sys/kernel/random/boot_id"), "boot-1\n").unwrap();
    std::fs::write(proc.join("uptime"), "5000.25 100.00\n").unwrap();
    let s = |p: &Path| p.to_string_lossy().into_owned();
    Box_ {
        proc,
        ws: s(&ws),
        home: s(&home),
        wt: s(&wt),
        t,
    }
}

impl Box_ {
    #[allow(clippy::too_many_arguments)]
    fn pid(&self, pid: u32, ppid: u32, start: u64, comm: &str, env: &[&str], argv: &[&str]) {
        let d = self.proc.join(pid.to_string());
        std::fs::create_dir_all(&d).unwrap();
        let env: String = env.iter().map(|e| format!("{e}\0")).collect();
        let argv: String = argv.iter().map(|a| format!("{a}\0")).collect();
        let zeros = vec!["0"; 17].join(" ");
        let uid = procfs::euid();
        std::fs::write(d.join("environ"), env).unwrap();
        std::fs::write(d.join("cmdline"), argv).unwrap();
        std::fs::write(d.join("comm"), format!("{comm}\n")).unwrap();
        std::fs::write(
            d.join("stat"),
            format!("{pid} ({comm}) S {ppid} {zeros} {start} 0\n"),
        )
        .unwrap();
        std::fs::write(
            d.join("status"),
            format!("Uid:\t{uid}\t{uid}\t{uid}\t{uid}\n"),
        )
        .unwrap();
        let _ = std::fs::remove_file(d.join("cwd"));
        symlink(&self.wt, d.join("cwd")).unwrap();
    }

    fn role(&self) -> String {
        format!("{}/.cel/role-reviewer.md", self.ws)
    }

    /// The reviewer runtime: pid 100 in pane p1, launched with the plane's
    /// variables (or, `legacy`, only the role flag in argv).
    fn runtime(&self, legacy: bool) {
        let (role, ws) = (
            format!("CEL_ROLE_FILE={}", self.role()),
            format!("CEL_WORKSPACE={}", self.ws),
        );
        if legacy {
            let r = self.role();
            self.pid(
                100,
                1,
                5000,
                "pi",
                &["HERDR_PANE_ID=p1"],
                &["pi", ROLE_FLAG, &r],
            );
        } else {
            self.pid(
                100,
                1,
                5000,
                "pi",
                &["HERDR_PANE_ID=p1", &role, &ws],
                &["pi"],
            );
        }
    }

    fn helper(&self, pid: u32, ppid: u32, script: &str) {
        self.pid(
            pid,
            ppid,
            5001,
            "node",
            &["HERDR_PANE_ID=p1"],
            &["node", script],
        );
    }

    fn world(&self, fg: &[u32]) -> Fake {
        let fg: Vec<String> = fg.iter().map(|p| format!("{{\"pid\":{p}}}")).collect();
        Fake {
            proc: self.proc.clone(),
            ws: self.ws.clone(),
            legacy: false,
            int: false,
            kids: "node\t/.hindsight/mcp-server.js".into(),
            info: format!(
                "{{\"result\":{{\"process_info\":{{\"pane_id\":\"p1\",\"shell_pid\":1,\"foreground_process_group_id\":100,\"foreground_processes\":[{}]}}}}}}",
                fg.join(",")
            ),
            list: Some(self.agents("idle", "\"s1\"", 3)),
            sent: Vec::new(),
            exits_on: Some(SIGTERM),
        }
    }

    fn agents(&self, status: &str, session: &str, seq: u32) -> String {
        format!(
            "{{\"result\":{{\"agents\":[{{\"pane_id\":\"p1\",\"cwd\":\"{}\",\"agent\":\"pi\",\"agent_status\":\"{status}\",\"state_change_seq\":{seq},\"terminal_id\":\"t1\",\"name\":\"widget-pr-7-review\",\"agent_session\":{{\"value\":{session}}}}}]}}}}",
            self.wt
        )
    }

    fn id(&self, w: &mut Fake, agents: &str) -> Option<Value> {
        identity(
            &Proc::new(&self.proc),
            w,
            "100",
            agents,
            "alpha",
            &self.home,
        )
        .unwrap()
        .map(|s| json::parse(&s).unwrap())
    }

    fn idle_file(&self) -> PathBuf {
        self.t.join("state/gc-idle.json")
    }

    fn reap(&self, w: &mut Fake, hours: &str, dry: bool, agents: &str) -> Reaped {
        reap(
            &Proc::new(&self.proc),
            w,
            hours,
            dry,
            agents,
            "alpha",
            &self.home,
            &self.idle_file(),
        )
        .unwrap()
    }
}

use cel_format::json;

impl Drop for Box_ {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.t);
    }
}

#[test]
fn identity_accepts_the_launch_environment_when_argv_is_rewritten() {
    let b = fixture("env");
    b.runtime(false);
    let mut w = b.world(&[100]);
    let id = b
        .id(&mut w, &b.agents("idle", "\"s1\"", 3))
        .expect("identified");
    assert_eq!(id.get_str("pid"), Some("100"));
    assert_eq!(id.get_str("start"), Some("5000"));
    assert_eq!(id.get_str("role"), Some(b.role().as_str()));
    assert_eq!(id.get_str("runtime"), Some("pi"));
    assert_eq!(id.get_str("pane"), Some("p1"));
}

#[test]
fn identity_still_accepts_the_legacy_argv_stamp_and_never_an_orchestrator() {
    let b = fixture("legacy");
    b.runtime(true);
    let mut w = b.world(&[100]);
    w.legacy = true;
    let agents = b.agents("done", "\"s1\"", 3);
    assert!(b.id(&mut w, &agents).is_some());
    // the runtime declares no flag injection: argv proves nothing
    w.legacy = false;
    assert!(b.id(&mut w, &agents).is_none());
    // an orchestrator's role file anywhere in argv
    w.legacy = true;
    let (r, o) = (b.role(), format!("{}/.cel/role-orchestrator.md", b.ws));
    b.pid(
        100,
        1,
        5000,
        "pi",
        &["HERDR_PANE_ID=p1"],
        &["pi", ROLE_FLAG, &r, &o],
    );
    assert!(b.id(&mut w, &agents).is_none());
}

#[test]
fn identity_rejects_a_runtime_carrying_neither_marker_or_a_mismatched_environment() {
    let b = fixture("neither");
    b.pid(100, 1, 5000, "pi", &["HERDR_PANE_ID=p1"], &["pi"]);
    let mut w = b.world(&[100]);
    let agents = b.agents("idle", "\"s1\"", 3);
    assert!(b.id(&mut w, &agents).is_none());
    let role = format!("CEL_ROLE_FILE={}", b.role());
    b.pid(
        100,
        1,
        5000,
        "pi",
        &["HERDR_PANE_ID=p1", &role, "CEL_WORKSPACE=/elsewhere"],
        &["pi"],
    );
    assert!(b.id(&mut w, &agents).is_none());
    // the orchestrator's role file in the environment proves nothing either
    let orch = format!("CEL_ROLE_FILE={}/.cel/role-orchestrator.md", b.ws);
    let ws = format!("CEL_WORKSPACE={}", b.ws);
    b.pid(
        100,
        1,
        5000,
        "pi",
        &["HERDR_PANE_ID=p1", &orch, &ws],
        &["pi"],
    );
    assert!(b.id(&mut w, &agents).is_none());
}

#[test]
fn identity_refuses_a_working_agent_a_rex_pane_and_another_comm() {
    let b = fixture("working");
    b.runtime(false);
    let mut w = b.world(&[100]);
    assert!(b.id(&mut w, &b.agents("working", "\"s1\"", 3)).is_none());
    let rex = b
        .agents("idle", "\"s1\"", 3)
        .replace("\"agent\":\"pi\"", "\"agent\":\"pi\",\"backend\":\"rex\"");
    assert!(b.id(&mut w, &rex).is_none());
    let omp = b
        .agents("idle", "\"s1\"", 3)
        .replace("\"agent\":\"pi\"", "\"agent\":\"omp\"");
    assert!(b.id(&mut w, &omp).is_none());
}

#[test]
fn a_null_agent_session_passes_only_with_the_launch_environment() {
    let b = fixture("null");
    b.runtime(false);
    let mut w = b.world(&[100]);
    let agents = b.agents("idle", "null", 3);
    assert!(b.id(&mut w, &agents).is_some());
    b.runtime(true);
    w.legacy = true;
    assert!(b.id(&mut w, &agents).is_none());
    assert!(b.id(&mut w, &b.agents("idle", "\"s1\"", 3)).is_some());
}

#[test]
fn identity_accepts_its_declared_direct_child_and_refuses_any_other() {
    let b = fixture("helpers");
    b.runtime(false);
    let agents = b.agents("idle", "\"s1\"", 3);
    let script = format!("{}/.hindsight/mcp-server.js", b.home);
    let mut w = b.world(&[100, 101]);
    b.helper(101, 100, &script);
    assert!(b.id(&mut w, &agents).is_some(), "declared helper");
    // a grandchild is not owned, even beside a declared helper
    b.helper(102, 100, &script);
    b.helper(101, 102, &script);
    let mut w = b.world(&[100, 101, 102]);
    assert!(b.id(&mut w, &agents).is_none(), "not a direct child");
    // the right name, another script
    let mut w = b.world(&[100, 101]);
    b.helper(101, 100, &format!("{}/.hindsight/other.js", b.home));
    assert!(b.id(&mut w, &agents).is_none(), "wrong script");
    // the same suffix outside home is some other program
    b.helper(
        101,
        100,
        &format!("{}/tmp/.hindsight/mcp-server.js", b.t.display()),
    );
    assert!(b.id(&mut w, &agents).is_none(), "look-alike outside home");
    // an undeclared child, such as a preview
    b.pid(
        101,
        100,
        5001,
        "vite",
        &["HERDR_PANE_ID=p1"],
        &["vite", "dev"],
    );
    assert!(b.id(&mut w, &agents).is_none(), "undeclared child");
}

#[test]
fn removable_needs_every_agent_in_the_dir_identified_and_vetoes_rex() {
    let b = fixture("removable");
    b.runtime(false);
    let mut w = b.world(&[100]);
    let p = Proc::new(&b.proc);
    let agents = b.agents("idle", "\"s1\"", 3);
    assert!(removable(&p, &mut w, &agents, &b.wt, "alpha", &b.home).unwrap());
    let working = b.agents("working", "\"s1\"", 3);
    assert!(!removable(&p, &mut w, &working, &b.wt, "alpha", &b.home).unwrap());
    let rex = agents.replace("\"agent\":\"pi\"", "\"agent\":\"pi\",\"backend\":\"rex\"");
    assert!(!removable(&p, &mut w, &rex, &b.wt, "alpha", &b.home).unwrap());
    // an agent in a folder below the worktree is in it, and vetoes unless it
    // is identified (here its runtime's cwd is not the roster's); one in a
    // sibling whose name only starts the same is not in it
    let cwd = format!("\"cwd\":\"{}\"", b.wt);
    let below = agents.replace(&cwd, &format!("\"cwd\":\"{}/sub\"", b.wt));
    assert!(!removable(&p, &mut w, &below, &b.wt, "alpha", &b.home).unwrap());
    let sibling = agents.replace(&cwd, &format!("\"cwd\":\"{}-other\"", b.wt));
    assert!(removable(&p, &mut w, &sibling, &b.wt, "alpha", &b.home).unwrap());
    // nobody in this dir: nothing vetoes
    assert!(removable(&p, &mut w, &agents, "/nowhere", "alpha", &b.home).unwrap());
    assert!(!removable(&p, &mut w, "{}", &b.wt, "alpha", &b.home).unwrap());
}

#[test]
fn the_reap_stops_only_after_the_observed_idle_duration_for_the_same_identity() {
    let b = fixture("reap");
    b.runtime(false);
    let agents = b.agents("idle", "\"s1\"", 3);
    let mut w = b.world(&[100]);
    // first sighting: a clock starts, nothing is signalled
    assert_eq!(b.reap(&mut w, "1", false, &agents), Reaped::default());
    assert!(w.sent.is_empty());
    let key = b.id(&mut w, &agents).unwrap().compact();
    let idle = json::parse(&std::fs::read_to_string(b.idle_file()).unwrap()).unwrap();
    assert_eq!(idle.get_str("boot"), Some("boot-1"));
    assert_eq!(
        idle.get("idle").and_then(|i| i.get(&key)),
        Some(&Value::Num("5000".into()))
    );
    // an hour later by the uptime clock, the same identity: a dry run names it
    std::fs::write(b.proc.join("uptime"), "8600.0 1.0\n").unwrap();
    assert_eq!(b.reap(&mut w, "1", true, &agents).reaped, 1);
    assert!(w.sent.is_empty());
    // and a real one stops it
    assert_eq!(b.reap(&mut w, "1", false, &agents).reaped, 1);
    assert_eq!(w.sent, vec![(100, SIGTERM)]);
}

#[test]
fn a_changed_identity_or_another_boot_restarts_the_clock() {
    let b = fixture("reset");
    b.runtime(false);
    let mut w = b.world(&[100]);
    b.reap(&mut w, "1", false, &b.agents("idle", "\"s1\"", 3));
    std::fs::write(b.proc.join("uptime"), "9000.0 1.0\n").unwrap();
    // resumed: herdr's sequence moved on, so it is not the agent seen idle
    let resumed = b.agents("idle", "\"s1\"", 4);
    w.list = Some(resumed.clone());
    assert_eq!(b.reap(&mut w, "1", false, &resumed), Reaped::default());
    assert!(w.sent.is_empty());
    // another boot's clocks are none of this one's
    std::fs::write(b.proc.join("sys/kernel/random/boot_id"), "boot-2\n").unwrap();
    std::fs::write(b.proc.join("uptime"), "99999.0 1.0\n").unwrap();
    assert_eq!(b.reap(&mut w, "1", false, &resumed), Reaped::default());
    // a working agent loses its clock
    let working = b.agents("working", "\"s1\"", 4);
    b.reap(&mut w, "1", false, &working);
    let idle = json::parse(&std::fs::read_to_string(b.idle_file()).unwrap()).unwrap();
    assert_eq!(idle.get("idle"), Some(&Value::Obj(Vec::new())));
}

#[test]
fn a_reap_waits_out_a_lock_held_for_a_moment_and_leaves_one_held_throughout() {
    let b = fixture("lock");
    b.runtime(false);
    let agents = b.agents("idle", "\"s1\"", 3);
    let mut w = b.world(&[100]);
    let mut name = b.idle_file().into_os_string();
    name.push(".lock");
    std::fs::create_dir_all(b.idle_file().parent().unwrap()).unwrap();
    let held = std::fs::File::create(&name).unwrap();
    held.lock().unwrap();
    // held throughout: this sweep is left to the one that holds it, and nothing is written
    assert_eq!(b.reap(&mut w, "1", false, &agents), Reaped::default());
    assert!(!b.idle_file().exists());
    // held for a moment: the sweep runs once it is free
    let other = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(200));
        drop(held);
    });
    assert_eq!(b.reap(&mut w, "1", false, &agents), Reaped::default());
    other.join().unwrap();
    assert!(b.idle_file().exists(), "the clock was not started");
}

#[test]
fn the_reap_rechecks_the_roster_right_before_its_signal() {
    let b = fixture("recheck");
    b.runtime(false);
    let agents = b.agents("idle", "\"s1\"", 3);
    let mut w = b.world(&[100]);
    b.reap(&mut w, "1", false, &agents);
    std::fs::write(b.proc.join("uptime"), "9000.0 1.0\n").unwrap();
    w.list = Some(b.agents("working", "\"s1\"", 4));
    assert_eq!(b.reap(&mut w, "1", false, &agents), Reaped::default());
    w.list = None;
    assert_eq!(b.reap(&mut w, "1", false, &agents), Reaped::default());
    assert!(w.sent.is_empty());
}

#[test]
fn a_runtime_that_ignores_term_gets_int_and_one_that_never_exits_is_kept() {
    let b = fixture("int");
    b.runtime(false);
    let agents = b.agents("idle", "\"s1\"", 3);
    let mut w = b.world(&[100]);
    w.int = true;
    w.exits_on = Some(SIGINT);
    b.reap(&mut w, "1", false, &agents);
    std::fs::write(b.proc.join("uptime"), "9000.0 1.0\n").unwrap();
    assert_eq!(b.reap(&mut w, "1", false, &agents).reaped, 1);
    assert_eq!(w.sent, vec![(100, SIGINT)]);
    // stubborn: INT, then TERM, then reported and kept - never KILL
    b.runtime(false);
    w.exits_on = None;
    w.sent.clear();
    b.reap(&mut w, "1", false, &agents);
    std::fs::write(b.proc.join("uptime"), "13000.0 1.0\n").unwrap();
    let r = b.reap(&mut w, "1", false, &agents);
    assert_eq!(
        r,
        Reaped {
            reaped: 0,
            stubborn: 1
        }
    );
    assert_eq!(w.sent, vec![(100, SIGINT), (100, SIGTERM)]);
}

#[test]
fn a_zombie_leader_with_a_running_thread_is_alive_and_an_unreadable_pid_is_too() {
    let b = fixture("alive");
    let p = Proc::new(&b.proc);
    let d = b.proc.join("200");
    std::fs::create_dir_all(d.join("task/201")).unwrap();
    std::fs::write(d.join("stat"), "200 (pi) Z 1\n").unwrap();
    std::fs::write(d.join("task/201/stat"), "201 (pi) S 1\n").unwrap();
    assert!(p.alive(200));
    std::fs::write(d.join("task/201/stat"), "201 (pi) Z 1\n").unwrap();
    assert!(!p.alive(200));
    std::fs::remove_file(d.join("stat")).unwrap();
    assert!(p.alive(200), "exists, state unreadable: fail closed");
    assert!(!p.alive(299));
}
