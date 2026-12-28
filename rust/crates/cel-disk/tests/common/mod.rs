//! The private fake HOME every controller test runs in: real fixture
//! children (bash), a free-byte file standing in for statvfs, and
//! substitutable clocks and identities. Nothing here reaches the box's own
//! handlers, state or mailboxes.
#![allow(dead_code)]

use cel_disk::controller::{default_handler, Controller, Env, GIB};
use cel_disk::files;
use cel_disk::sys::{Stat, Sys};
use serde_json::{json, Map, Value};
use std::cell::Cell;
use std::ffi::{CStr, OsString};
use std::fs;
use std::io;
use std::os::fd::RawFd;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::time::Instant;

pub const FIXTURE: &str = r#"#!/bin/bash
h="$FIXTURE_HOME"
name="${0##*/}"
{ printf '%s' "$name"; for a in "$@"; do printf '\037%s' "$a"; done; printf '\n'; } >>"$h/commands"
if [ "$name" = cel ]; then
  printf '%s\n' "${CEL_ROOT:-}" >>"$h/cli-roots"
  if [ -f "${CEL_ROOT:-}/intruder.sh" ]; then . "$CEL_ROOT/intruder.sh"; fi
  if [ "$1 $2" = "box docker-safety" ] || [ "$1 $2" = "host docker-safety" ]; then
    if [ -e "$h/mutate-cli" ]; then printf '#!/bin/sh\nexit 42\n' >"$h/.local/bin/cel"; fi
    printf '{"version": %s, "keep_label": "cel.keep=true", "lock_file": "%s"}\n' "$(cat "$h/docker-version")" "$h/docker.lock"
    exit 0
  fi
  if [ "$1 $2" = "inbox send" ]; then
    [ -e "$h/fail-mail" ] && exit 1
    ws=plane; prev=""; for a in "$@"; do [ "$prev" = --workspace ] && ws="$a"; prev="$a"; done
    [ -e "$h/false-ack" ] || printf 'queued for %s in %s\n' "$3" "$ws"
    exit 0
  fi
  case "$1 $2" in "box sweep-docker"|"host sweep-docker") name=docker-sweep ;; esac
fi
if [ "$name" = docker ]; then
  if [ -e "$h/fail-docker-facts" ]; then echo 'fixture diagnostics unavailable'; exit 9; fi
  echo '{}'; exit 0
fi
if [ "$name" = cel-disk-retire ]; then
  for k in CEL_RETIRE_NOTIFY_RECIPIENT CEL_RETIRE_MIN_FREE CEL_RETIRE_HOOK_AFTER_COPY; do
    if [ -n "${!k+x}" ]; then printf '%s=%s\n' "$k" "${!k}"; else printf '%s unset\n' "$k"; fi
  done >"$h/retire-environment"
fi
e="$h/effects/$name"
if [ -f "$e.sleep" ]; then sleep "$(cat "$e.sleep")"; fi
if [ -f "$e.delta" ] && [ ! -e "$h/$name.handled" ]; then
  echo $(( $(cat "$h/free") + $(cat "$e.delta") )) >"$h/free"; : >"$h/$name.handled"
fi
printf '{"result": "fixture", "name": "%s"}\n' "$name"
if [ -f "$e.rc" ]; then exit "$(cat "$e.rc")"; fi
exit 0
"#;

/// Settings a test changes on the controller's observations.
#[derive(Default)]
pub struct Knobs {
    pub wall: Cell<Option<f64>>,
    pub uid_plus: Cell<u32>,
    pub gid_plus: Cell<u32>,
    /// Monotonic time stands still except while a `sweep-docker` child runs.
    pub charge_only_sweep: Cell<bool>,
    pub elapsed: Cell<f64>,
    pub started: Cell<Option<Instant>>,
    /// The Nth regular-file fstat reports a changed size.
    pub perturb_fstat_on: Cell<u32>,
    pub fstat_calls: Cell<u32>,
    /// The directory entry reports a changed inode.
    pub perturb_entry: Cell<bool>,
}

pub struct TestSys {
    pub home: PathBuf,
    pub knobs: Rc<Knobs>,
}

struct Real;
impl Sys for Real {}

impl Sys for TestSys {
    fn free(&self) -> io::Result<i64> {
        Ok(fs::read_to_string(self.home.join("free"))?
            .trim()
            .parse()
            .unwrap())
    }
    fn wall(&self) -> f64 {
        self.knobs.wall.get().unwrap_or_else(|| Real.wall())
    }
    fn mono(&self) -> f64 {
        let k = &self.knobs;
        if k.charge_only_sweep.get() {
            k.elapsed.get() + k.started.get().map_or(0.0, |s| s.elapsed().as_secs_f64())
        } else {
            Real.mono()
        }
    }
    fn uid(&self) -> u32 {
        Real.uid() + self.knobs.uid_plus.get()
    }
    fn gid(&self) -> u32 {
        Real.gid() + self.knobs.gid_plus.get()
    }
    fn fstat(&self, fd: RawFd) -> io::Result<Stat> {
        let mut s = Real.fstat(fd)?;
        if s.is_reg() {
            let n = self.knobs.fstat_calls.get() + 1;
            self.knobs.fstat_calls.set(n);
            if n == self.knobs.perturb_fstat_on.get() {
                s.size += 1;
            }
        }
        Ok(s)
    }
    fn fstatat(&self, dir: RawFd, name: &CStr) -> io::Result<Stat> {
        let mut s = Real.fstatat(dir, name)?;
        if self.knobs.perturb_entry.get() {
            s.ino += 1;
        }
        Ok(s)
    }
    fn command_event(&self, argv: &[String], started: bool) {
        let k = &self.knobs;
        if !k.charge_only_sweep.get() || argv.last().map(String::as_str) != Some("sweep-docker") {
            return;
        }
        if started {
            k.started.set(Some(Instant::now()));
        } else if let Some(s) = k.started.take() {
            k.elapsed.set(k.elapsed.get() + s.elapsed().as_secs_f64());
        }
    }
}

static SEQ: AtomicU32 = AtomicU32::new(0);
/// One test at a time per test binary. A child forked by a parallel test's
/// thread holds a copy of every descriptor until it execs, so a controller's
/// lock could outlive its pass for a moment and look like contention; the
/// controller itself is a single-threaded process.
static SERIAL: Mutex<()> = Mutex::new(());

pub fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .unwrap()
}

pub fn write_mode(path: &Path, data: impl AsRef<[u8]>, mode: u32) {
    if let Some(p) = path.parent() {
        fs::create_dir_all(p).unwrap();
    }
    fs::write(path, data).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
}

/// UTC now as Python's `datetime.now(timezone.utc).isoformat()`, and its
/// timestamp.
pub fn utc_now_iso() -> (String, f64) {
    let micros = (Real.wall() * 1e6) as i64;
    iso_from_micros(micros)
}

pub fn iso_from_micros(micros: i64) -> (String, f64) {
    let secs = micros.div_euclid(1_000_000);
    let us = micros.rem_euclid(1_000_000);
    let days = secs.div_euclid(86400);
    let rem = secs.rem_euclid(86400);
    let (y, m, d) = civil_from_days(days);
    let text = format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}.{us:06}+00:00",
        rem / 3600,
        rem % 3600 / 60,
        rem % 60
    );
    (text, micros as f64 / 1e6)
}

fn civil_from_days(z: i64) -> (i64, i64, i64) {
    let z = z + 719_468;
    let era = (if z >= 0 { z } else { z - 146_096 }) / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (if m <= 2 { y + 1 } else { y }, m, d)
}

pub struct Fx {
    pub h: PathBuf,
    pub bin: PathBuf,
    pub config: PathBuf,
    pub data: Map<String, Value>,
    pub knobs: Rc<Knobs>,
    /// The environment every controller in this test starts children with.
    pub env: Env,
    _serial: MutexGuard<'static, ()>,
}

impl Drop for Fx {
    fn drop(&mut self) {
        let _ = std::process::Command::new("chmod")
            .args(["-R", "u+rwX"])
            .arg(&self.h)
            .status();
        let _ = fs::remove_dir_all(&self.h);
    }
}

impl Fx {
    pub fn new() -> Fx {
        // the growing-log check files its Home notice in the fixture's inbox
        cel_format::mailboxes::keep_files_for_tests();
        let serial = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let h = std::env::temp_dir().join(format!(
            "cel-headroom-test-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::SeqCst)
        ));
        let _ = fs::remove_dir_all(&h);
        fs::create_dir_all(&h).unwrap();
        let h = h.canonicalize().unwrap();
        let bin = h.join(".local/bin");
        for name in [
            "cel",
            "docker",
            "cel-disk-release-drain",
            "cel-disk-drain",
            "cel-disk-retire",
        ] {
            write_mode(&bin.join(name), FIXTURE, 0o700);
        }
        for name in ["box.sh", "common.sh", "run.sh"] {
            write_mode(
                &h.join(".local/lib").join(name),
                "# private fixture library\n",
                0o600,
            );
        }
        let mut env = Env::new();
        env.insert("FIXTURE_HOME".into(), h.clone().into_os_string());
        // The live checkout mail goes through: the fixture `cel` in h/.local/bin.
        env.insert("CEL_ROOT".into(), h.join(".local").into_os_string());
        // The registry the monitor's mail waits by. The first workspace, where root's mail goes, is not the one
        // the clean-up lane runs in.
        fs::create_dir_all(h.join("ws/first")).unwrap();
        fs::create_dir_all(h.join("ws/plane/.cel/solo/celestial/lane-disk-cleanup")).unwrap();
        fs::write(
            h.join("registry.yaml"),
            format!(
                "workspaces:\n  first:\n    path: {0}/ws/first\n    remote: null\n  plane:\n    path: {0}/ws/plane\n",
                h.display()
            ),
        )
        .unwrap();
        env.insert(
            "CEL_REGISTRY".into(),
            h.join("registry.yaml").into_os_string(),
        );
        env.insert(
            "PATH".into(),
            OsString::from(format!("{}:/usr/bin:/bin", bin.display())),
        );
        let uid = Real.uid();
        let mut hashes = Map::new();
        for name in ["release-drain", "ordinary-drain", "preservation-retire"] {
            let (binary, _) = default_handler(name).unwrap();
            hashes.insert(
                name.into(),
                json!(files::sha256_hex(&fs::read(bin.join(binary)).unwrap())),
            );
        }
        let cel = bin.join("cel");
        let data = json!({"version": 1, "cel": cel.display().to_string(), "docker_opt_in": true,
            "retire_notification_version": 1, "handler_sha256": hashes,
            "release_queue_issuer": "fixture-producer",
            "cel_sha256": files::executable_digest(&cel, uid).unwrap(),
            "docker_runtime_sha256": files::runtime_files(&cel, uid).unwrap().1});
        let fx = Fx {
            config: h.join("config.json"),
            h,
            bin,
            data: data.as_object().unwrap().clone(),
            knobs: Rc::new(Knobs::default()),
            env,
            _serial: serial,
        };
        fx.configure();
        fs::write(fx.h.join("docker-version"), "1").unwrap();
        fx.free(15 * GIB);
        fx
    }

    pub fn configure(&self) {
        write_mode(
            &self.config,
            Value::Object(self.data.clone()).to_string(),
            0o600,
        );
    }

    pub fn effect(&self, name: &str, key: &str, value: impl ToString) {
        let dir = self.h.join("effects");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join(format!("{name}.{key}")), value.to_string()).unwrap();
    }

    pub fn free(&self, value: i64) {
        fs::write(self.h.join("free"), value.to_string()).unwrap();
    }

    pub fn controller(&self) -> Controller {
        self.controller_with(2400.0, 650.0, 120.0)
    }

    pub fn controller_with(&self, pass: f64, handler: f64, reserve: f64) -> Controller {
        let sys = TestSys {
            home: self.h.clone(),
            knobs: self.knobs.clone(),
        };
        let mut c =
            Controller::with_budget(&self.h, &self.config, pass, handler, reserve, Box::new(sys))
                .unwrap();
        c.env = self.env.clone();
        // Every fixture reads its own logs and writes its own inbox, never the
        // box's /var/log or the owner's inbox.
        c.log_syslog = self.h.join("var/log/syslog");
        c.log_journal = self.h.join("var/log/journal");
        c.log_inbox = self.h.join("inbox");
        c
    }

    pub fn run(&self, only: Option<&str>) -> i32 {
        self.controller().run(only).unwrap()
    }

    pub fn state_path(&self) -> PathBuf {
        self.h.join(".local/state/cel-disk-headroom/status.json")
    }

    pub fn state(&self) -> Value {
        serde_json::from_slice(&fs::read(self.state_path()).unwrap()).unwrap()
    }

    pub fn commands(&self) -> Vec<Vec<String>> {
        match fs::read_to_string(self.h.join("commands")) {
            Ok(text) => text
                .lines()
                .map(|l| l.split('\x1f').map(str::to_owned).collect())
                .collect(),
            Err(_) => Vec::new(),
        }
    }

    pub fn names(&self) -> Vec<String> {
        self.commands().into_iter().map(|c| c[0].clone()).collect()
    }

    pub fn mail(&self, recipient: &str) -> Vec<Vec<String>> {
        self.commands()
            .into_iter()
            .filter(|c| c.len() >= 4 && c[..4] == ["cel", "inbox", "send", recipient])
            .collect()
    }

    pub fn retry_due(&self) {
        let mut state = self.state();
        for row in state["notifications"].as_object_mut().unwrap().values_mut() {
            row["next_retry"] = json!(0);
        }
        files::atomic(&self.state_path(), &state).unwrap();
    }

    /// The follow-main publication with one candidate and its live worktree:
    /// (manifest path, manifest, candidate's linked-worktree metadata).
    pub fn follow_manifest(&mut self) -> (PathBuf, Value, PathBuf) {
        self.data
            .insert("follow_main_issuer".into(), json!("fixture-follow-main"));
        self.configure();
        let parent = self.h.join("code/slot-studio-wt");
        let worktrees = self.h.join("code/slot-studio/.git/worktrees");
        let linked = |hex: char| {
            let tree = parent.join(format!("local-{}", hex.to_string().repeat(12)));
            let meta = worktrees.join(tree.file_name().unwrap());
            fs::create_dir_all(&tree).unwrap();
            fs::create_dir_all(&meta).unwrap();
            write_mode(
                &tree.join(".git"),
                format!("gitdir: {}\n", meta.display()),
                0o600,
            );
            write_mode(
                &meta.join("HEAD"),
                format!("{}\n", hex.to_string().repeat(40)),
                0o600,
            );
            (tree, meta)
        };
        let (candidate, metadata) = linked('c');
        linked('a');
        let manifest = json!({
            "version": 1, "issuer": "fixture-follow-main", "generated_at": utc_now_iso().0,
            "live": {"worktree": parent.join(format!("local-{}", "a".repeat(12))).display().to_string(),
                     "image": format!("slot-studio-local/media-executor:{}", "a".repeat(12))},
            "rollback": {"worktree": parent.join(format!("local-{}", "b".repeat(12))).display().to_string(),
                         "image": format!("slot-studio-local/media-executor:{}", "b".repeat(12))},
            "base": {"image": "slot-studio-media-executor-base:local", "label": "cel.keep=true"},
            "worktree_candidates": [{"path": candidate.display().to_string(), "head": "c".repeat(40)}],
            "retired_this_pass": []});
        let path = self
            .h
            .join(".cache/slot-builder-iso/follow-main-manifest.json");
        write_mode(&path, manifest.to_string(), 0o600);
        (path, manifest, metadata)
    }

    pub fn observe_follow(&self) -> Map<String, Value> {
        let mut c = self.controller();
        c.load().unwrap();
        c.follow_main_facts()
    }
}
