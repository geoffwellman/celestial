//! The controller: one serialized, bounded pass over the existing
//! owner-approved handlers, then producer facts and notifications. It never
//! deletes data itself and never infers a cleanup grant.

use crate::files::{self, display, oserr};
use crate::logs;
use crate::pyjson::{self, eq_int, is_int, truthy};
use crate::sys::Sys;
use crate::{follow, isotime};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs;
use std::io::Read;
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

pub type Obj = Map<String, Value>;
pub type Env = BTreeMap<OsString, OsString>;

pub const GIB: i64 = 1 << 30;
pub const TARGET: i64 = 20 * GIB;
pub const CONTROL_RESERVE: f64 = 120.0;
pub const HANDLERS: [&str; 4] = [
    "release-drain",
    "ordinary-drain",
    "preservation-retire",
    "docker-sweep",
];
/// The clean-up lane, and the folder it runs in under its workspace.
const LANE: &str = "celestial-disk-cleanup";
const LANE_DIR: &str = ".cel/solo/celestial/lane-disk-cleanup";
const OUTPUT_CAP: usize = 65536;
const CONFIG_KEYS: [&str; 9] = [
    "version",
    "handler_sha256",
    "retire_notification_version",
    "docker_opt_in",
    "cel",
    "cel_sha256",
    "docker_runtime_sha256",
    "release_queue_issuer",
    "follow_main_issuer",
];
/// Standalone smoke-test hooks a production adapter never inherits,
/// especially a lowered preservation reserve or an after-copy shell hook.
const STRIPPED: [&str; 7] = [
    "CEL_DRAIN_ROOT",
    "CEL_DRAIN_STATE",
    "CEL_RETIRE_HOME",
    "CEL_RETIRE_MIN_FREE",
    "CEL_RETIRE_HOOK_AFTER_COPY",
    "CEL_RETIRE_FAIL_COPY_AFTER",
    "CEL_RETIRE_FAIL_REMOVE",
];

/// The reviewed standalone handler for each configurable name, under
/// `~/.local/bin`, and its arguments.
pub fn default_handler(name: &str) -> Option<(&'static str, &'static [&'static str])> {
    match name {
        "release-drain" => Some(("cel-disk-release-drain", &[])),
        "ordinary-drain" => Some(("cel-disk-drain", &[])),
        "preservation-retire" => Some(("cel-disk-retire", &["--apply"])),
        _ => None,
    }
}

pub fn reviewed_queue_issuer(value: Option<&Value>) -> Result<(), String> {
    match value {
        Some(Value::String(s)) if !s.trim().is_empty() => Ok(()),
        _ => Err("release queue issuer requires an explicit reviewed nonempty string".into()),
    }
}

pub fn reviewed_follow_main_issuer(value: Option<&Value>) -> Result<(), String> {
    match value {
        Some(Value::String(s))
            if !s.trim().is_empty()
                && s.chars().count() <= 256
                && !s.chars().any(|c| (c as u32) < 32) =>
        {
            Ok(())
        }
        _ => Err(
            "follow-main issuer requires an explicit reviewed nonempty string (at most 256 characters)"
                .into(),
        ),
    }
}

fn failed(output: impl Into<String>) -> Obj {
    let mut r = Obj::new();
    r.insert("status".into(), json!("failed"));
    r.insert("output".into(), json!(output.into()));
    r
}

fn status_of(r: &Obj) -> &str {
    r.get("status").and_then(Value::as_str).unwrap_or("")
}

fn int_of(v: Option<&Value>) -> i64 {
    v.and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)))
        .unwrap_or(0)
}

pub struct Controller {
    pub home: PathBuf,
    pub directory: PathBuf,
    pub config_path: PathBuf,
    pub pass_seconds: f64,
    pub handler_seconds: f64,
    pub deadline: f64,
    pub work_deadline: f64,
    lock: Option<OwnedFd>,
    pub config: Obj,
    pub state: Obj,
    /// The environment every child starts from (the process's own).
    pub env: Env,
    pub sys: Box<dyn Sys>,
    /// The syslog file and the journal folder the growing-log check reads.
    pub log_syslog: PathBuf,
    pub log_journal: PathBuf,
    /// This pass's growing-log sentence (b253), appended to the disk warnings.
    pub log_note: Option<String>,
    /// The inbox folder the growing-log Home notice is filed in.
    pub log_inbox: PathBuf,
}

impl Controller {
    pub fn new(home: &Path, config: &Path, sys: Box<dyn Sys>) -> Result<Controller, String> {
        Controller::with_budget(home, config, 2400.0, 650.0, CONTROL_RESERVE, sys)
    }

    pub fn with_budget(
        home: &Path,
        config: &Path,
        pass_seconds: f64,
        handler_seconds: f64,
        control_reserve: f64,
        sys: Box<dyn Sys>,
    ) -> Result<Controller, String> {
        let directory = home.join(".local/state/cel-disk-headroom");
        fs::create_dir_all(&directory).map_err(|e| oserr(&e, &display(&directory)))?;
        let deadline = sys.mono() + pass_seconds;
        Ok(Controller {
            home: home.to_path_buf(),
            directory,
            config_path: config.to_path_buf(),
            pass_seconds,
            handler_seconds,
            deadline,
            work_deadline: deadline - control_reserve,
            lock: None,
            config: Obj::new(),
            state: Obj::new(),
            env: std::env::vars_os().collect(),
            sys,
            log_syslog: PathBuf::from("/var/log/syslog"),
            log_journal: PathBuf::from("/var/log/journal"),
            log_note: None,
            log_inbox: cel_format::mailbox::inbox_dir(),
        })
    }

    fn now(&self) -> i64 {
        self.sys.wall() as i64
    }

    fn free(&self) -> Result<i64, String> {
        self.sys.free().map_err(|e| oserr(&e, "/"))
    }

    fn receipt(&self, mut row: Obj) -> Result<(), String> {
        row.insert("time".into(), json!(self.now()));
        let path = self.directory.join("receipts.jsonl");
        files::append_line(&path, &pyjson::dumps(&Value::Object(row)))
            .map_err(|e| oserr(&e, &display(&path)))
    }

    pub fn save(&self) -> Result<(), String> {
        let path = self.directory.join("status.json");
        files::atomic(&path, &Value::Object(self.state.clone()))
            .map_err(|e| oserr(&e, &display(&path)))
    }

    fn producers(&mut self) -> &mut Obj {
        if !matches!(self.state.get("producers"), Some(Value::Object(_))) {
            self.state.insert("producers".into(), json!({}));
        }
        match self.state.get_mut("producers") {
            Some(Value::Object(m)) => m,
            _ => unreachable!(),
        }
    }

    fn notifications(&mut self) -> &mut Obj {
        if !matches!(self.state.get("notifications"), Some(Value::Object(_))) {
            self.state.insert("notifications".into(), json!({}));
        }
        match self.state.get_mut("notifications") {
            Some(Value::Object(m)) => m,
            _ => unreachable!(),
        }
    }

    fn producer(&self, name: &str) -> Obj {
        match self.state.get("producers").and_then(|p| p.get(name)) {
            Some(Value::Object(m)) => m.clone(),
            _ => Obj::new(),
        }
    }

    /// Runs `argv` in its own session with bounded, drained output. The
    /// handler deadline preserves control-plane time; on expiry the whole
    /// process group is killed, with no unbounded TERM grace.
    pub fn command(
        &self,
        argv: &[String],
        seconds: f64,
        env: Option<&Env>,
        deadline: Option<f64>,
    ) -> Obj {
        self.sys.command_event(argv, true);
        let result = self.command_inner(argv, seconds, env, deadline);
        self.sys.command_event(argv, false);
        result
    }

    fn command_inner(
        &self,
        argv: &[String],
        seconds: f64,
        env: Option<&Env>,
        deadline: Option<f64>,
    ) -> Obj {
        let limit = deadline.map_or(self.deadline, |d| d.min(self.deadline));
        let remaining = seconds.min(limit - self.sys.mono());
        if remaining <= 0.0 {
            return json!({"status": "timeout", "output": "whole-pass deadline exhausted"})
                .as_object()
                .cloned()
                .unwrap_or_default();
        }
        let (mut reader, writer) = match std::io::pipe() {
            Ok(p) => p,
            Err(e) => return failed(e.to_string()),
        };
        let mut cmd = Command::new(&argv[0]);
        cmd.args(&argv[1..])
            .env_clear()
            .envs(env.unwrap_or(&self.env))
            .stdin(Stdio::inherit());
        match writer.try_clone() {
            Ok(w) => cmd.stdout(w),
            Err(e) => return failed(e.to_string()),
        };
        cmd.stderr(writer);
        let lock = self.lock.as_ref().map(AsRawFd::as_raw_fd);
        // SAFETY: only async-signal-safe calls between fork and exec.
        unsafe {
            cmd.pre_exec(move || {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                // The child inherits the lock: a surviving child retains
                // exclusion after this pass ends.
                if let Some(fd) = lock {
                    let flags = libc::fcntl(fd, libc::F_GETFD);
                    libc::fcntl(fd, libc::F_SETFD, flags & !libc::FD_CLOEXEC);
                }
                Ok(())
            });
        }
        let spawned = cmd.spawn();
        drop(cmd); // the parent's copies of the write end
        let mut child = match spawned {
            Ok(c) => c,
            Err(e) => return failed(oserr(&e, &argv[0])),
        };
        let mut out: Vec<u8> = Vec::new();
        let end = self.sys.mono() + remaining;
        let mut timed_out = false;
        let fd = reader.as_raw_fd();
        let mut buf = [0u8; 8192];
        loop {
            let now = self.sys.mono();
            if now >= end {
                timed_out = true;
                break;
            }
            let wait_ms = ((0.2f64).min((end - now).max(0.0)) * 1000.0).ceil() as libc::c_int;
            let mut pfd = libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            };
            // SAFETY: pfd is a valid pollfd for an open descriptor.
            let ready = unsafe { libc::poll(&mut pfd, 1, wait_ms) };
            if ready <= 0 {
                continue;
            }
            match reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    out.extend_from_slice(&buf[..n]);
                    if out.len() > OUTPUT_CAP {
                        out.drain(..out.len() - OUTPUT_CAP);
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                Err(_) => break,
            }
        }
        let mut status = None;
        if !timed_out {
            loop {
                match child.try_wait() {
                    Ok(Some(s)) => {
                        status = Some(s);
                        break;
                    }
                    Ok(None) if self.sys.mono() < end => {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    _ => {
                        timed_out = true;
                        break;
                    }
                }
            }
        }
        if timed_out {
            // SAFETY: signalling the child's own process group.
            unsafe { libc::killpg(child.id() as libc::pid_t, libc::SIGKILL) };
            let reaped = Instant::now();
            while reaped.elapsed() < Duration::from_secs(5) {
                if let Ok(Some(s)) = child.try_wait() {
                    status = Some(s);
                    break;
                }
                std::thread::sleep(Duration::from_millis(5));
            }
        }
        let exit_code = status
            .map(|s| {
                s.code()
                    .map_or_else(|| json!(-s.signal().unwrap_or(0)), |c| json!(c))
            })
            .unwrap_or(Value::Null);
        let state = if timed_out {
            "timeout"
        } else if exit_code == json!(0) {
            "ok"
        } else {
            "failed"
        };
        let mut r = Obj::new();
        r.insert("status".into(), json!(state));
        r.insert("exit_code".into(), exit_code);
        r.insert(
            "output".into(),
            json!(String::from_utf8_lossy(&out).into_owned()),
        );
        r
    }

    pub fn load(&mut self) -> Result<(), String> {
        let path = self.config_path.clone();
        let meta = fs::symlink_metadata(&path).map_err(|e| oserr(&e, &display(&path)))?;
        use std::os::unix::fs::MetadataExt;
        if !meta.file_type().is_file() || meta.uid() != self.sys.uid() || meta.mode() & 0o022 != 0 {
            return Err("configuration must be owner-controlled regular file".into());
        }
        let config = files::read_json(&path, 65536).map_err(files::ReadError::message)?;
        let config = match config {
            Value::Object(m)
                if is_int(m.get("version"), 1)
                    && m.keys().all(|k| CONFIG_KEYS.contains(&k.as_str())) =>
            {
                m
            }
            _ => return Err("unknown configuration/version".into()),
        };
        reviewed_queue_issuer(config.get("release_queue_issuer"))?;
        if config.contains_key("follow_main_issuer") {
            reviewed_follow_main_issuer(config.get("follow_main_issuer"))?;
        }
        match config.get("handler_sha256") {
            None => {}
            Some(Value::Object(h)) if h.keys().all(|k| default_handler(k).is_some()) => {}
            _ => return Err("unknown handler".into()),
        }
        self.config = config;
        let status = self.directory.join("status.json");
        let state = match files::read_json(&status, 16 * 1024 * 1024) {
            Ok(v) => v,
            Err(files::ReadError::Missing(_)) => {
                json!({"version": 1, "notifications": {}, "producers": {}})
            }
            Err(files::ReadError::Other(m)) => return Err(m),
        };
        match state {
            Value::Object(m)
                if eq_int(m.get("version"), 1)
                    && matches!(m.get("notifications"), Some(Value::Object(_)))
                    && matches!(m.get("producers"), Some(Value::Object(_))) =>
            {
                self.state = m;
                Ok(())
            }
            _ => Err("unknown durable state version".into()),
        }
    }

    pub fn cel_path(&self) -> Result<PathBuf, String> {
        let path = match self.config.get("cel") {
            Some(Value::String(p)) if p.starts_with('/') => PathBuf::from(p),
            _ => return Err("missing absolute configured cel executable".into()),
        };
        let digest = files::executable_digest(&path, self.sys.uid())?;
        if Some(&Value::String(digest)) != self.config.get("cel_sha256") {
            return Err("missing or changed reviewed cel executable SHA256".into());
        }
        Ok(path)
    }

    /// The live checkout's `bin/cel` (`$CEL_ROOT`, set by the timer's
    /// drop-in): mail goes through the CLI `cel update` keeps current, so it
    /// still arrives after a source update and after `inbox` moves to the Rust
    /// runtime, which the checkout's own `current` serves. Only the Docker
    /// sweep runs from the pinned approved-runtime packet.
    pub fn live_cel(&self) -> Result<PathBuf, String> {
        use std::os::unix::fs::MetadataExt;
        let root = match self.env.get(std::ffi::OsStr::new("CEL_ROOT")) {
            Some(r) if Path::new(r).is_absolute() => PathBuf::from(r),
            _ => {
                return Err(
                    "CEL_ROOT is not an absolute path: no live checkout to send mail through"
                        .into(),
                )
            }
        };
        let cel = root.join("bin/cel");
        let meta = fs::metadata(&cel).map_err(|e| oserr(&e, &display(&cel)))?;
        if !meta.file_type().is_file() || meta.uid() != self.sys.uid() || meta.mode() & 0o022 != 0 {
            return Err("live checkout bin/cel must be an owner-controlled regular file".into());
        }
        Ok(cel)
    }

    fn docker_handler(&self) -> Result<Obj, String> {
        if self.config.get("docker_opt_in") != Some(&Value::Bool(true)) {
            let mut r = Obj::new();
            r.insert("status".into(), json!("blocked"));
            r.insert(
                "output".into(),
                json!("safe Docker adapter requires explicit opt-in and deployed safety v1"),
            );
            return Ok(r);
        }
        let (runtime, digest) = files::runtime_files(&self.cel_path()?, self.sys.uid())?;
        if Some(&Value::String(digest)) != self.config.get("docker_runtime_sha256") {
            return Err("missing or changed reviewed Docker CLI runtime SHA256".into());
        }
        // The capability and mutation run from the SAME independently copied,
        // reviewed bytes. An installed checkout update cannot swap the callee.
        let root = files::temp_dir(&self.directory, "docker-runtime-")
            .map_err(|e| oserr(&e, &display(&self.directory)))?;
        let result = self.docker_from_snapshot(&root, &runtime);
        let _ = fs::remove_dir_all(&root);
        result
    }

    fn docker_from_snapshot(
        &self,
        root: &Path,
        runtime: &[(String, Vec<u8>)],
    ) -> Result<Obj, String> {
        for (relative, data) in runtime {
            let path = root.join(relative);
            if let Some(parent) = path.parent() {
                fs::create_dir_all(parent).map_err(|e| oserr(&e, &display(parent)))?;
            }
            fs::write(&path, data).map_err(|e| oserr(&e, &display(&path)))?;
            let mode = if relative == "bin/cel" { 0o555 } else { 0o444 };
            fs::set_permissions(&path, fs::Permissions::from_mode(mode))
                .map_err(|e| oserr(&e, &display(&path)))?;
        }
        let cel = display(&root.join("bin/cel"));
        let mut env = self.env.clone();
        env.insert("CEL_ROOT".into(), root.as_os_str().to_owned());
        // `cel box ...`, which every pinned packet knows. Only a packet pinned
        // in the one day `host` was the name (its lib/renames.sh renames
        // `box` to `host`) would print that rename's warning into the JSON
        // read below, so that packet alone is asked in its own word.
        let noun = if runtime
            .iter()
            .any(|(r, d)| r == "lib/renames.sh" && d.windows(10).any(|w| w == b"\"box=host\""))
        {
            "host"
        } else {
            "box"
        };
        let argv = |verb: &str| vec![cel.clone(), noun.into(), verb.into()];
        let cap = self.command(
            &argv("docker-safety"),
            15.0,
            Some(&env),
            Some(self.work_deadline),
        );
        if status_of(&cap) != "ok" {
            return Ok(cap);
        }
        let output = cap.get("output").and_then(Value::as_str).unwrap_or("");
        let safe = pyjson::loads(output.as_bytes())?;
        let valid = is_int(safe.get("version"), 1)
            && safe.get("keep_label") == Some(&json!("cel.keep=true"))
            && safe
                .get("lock_file")
                .and_then(Value::as_str)
                .is_some_and(|p| p.starts_with('/'));
        if !valid {
            return Err("missing safety v1 capability".into());
        }
        // The callee acquires the declared lock once; acquiring it here too
        // would deadlock or refuse the nonblocking callee.
        Ok(self.command(
            &argv("sweep-docker"),
            self.handler_seconds,
            Some(&env),
            Some(self.work_deadline),
        ))
    }

    pub fn handler(&self, name: &str) -> Result<Obj, String> {
        if !HANDLERS.contains(&name) {
            return Ok(failed("unknown handler"));
        }
        if name == "docker-sweep" {
            return self.docker_handler();
        }
        let (binary, args) = default_handler(name).expect("configurable handler");
        let path = self.home.join(".local/bin").join(binary);
        if let Err(e) = self.reviewed_handler(name, &path) {
            return Ok(failed(e));
        }
        let mut env = self.env.clone();
        env.insert("CEL_RETIRE_NOTIFY_RECIPIENT".into(), LANE.into());
        for key in STRIPPED {
            env.remove(&OsString::from(key));
        }
        let mut argv = vec![display(&path)];
        argv.extend(args.iter().map(|a| a.to_string()));
        Ok(self.command(
            &argv,
            self.handler_seconds,
            Some(&env),
            Some(self.work_deadline),
        ))
    }

    fn reviewed_handler(&self, name: &str, path: &Path) -> Result<(), String> {
        use std::os::unix::fs::MetadataExt;
        let meta = fs::symlink_metadata(path).map_err(|e| oserr(&e, &display(path)))?;
        if !meta.file_type().is_file() || meta.uid() != self.sys.uid() || meta.mode() & 0o022 != 0 {
            return Err("handler not owner-controlled regular file".into());
        }
        let data = fs::read(path).map_err(|e| oserr(&e, &display(path)))?;
        let pinned = self
            .config
            .get("handler_sha256")
            .and_then(|h| h.get(name))
            .and_then(Value::as_str);
        if pinned != Some(files::sha256_hex(&data).as_str()) {
            return Err("missing or changed reviewed handler SHA256".into());
        }
        if name == "preservation-retire"
            && !is_int(self.config.get("retire_notification_version"), 1)
        {
            return Err(
                "missing lane-notification adapter v1; legacy retirement sends root".into(),
            );
        }
        Ok(())
    }

    pub fn phase(&mut self, name: &str) -> Result<Obj, String> {
        let before = self.free()?;
        let now = self.now();
        let old = self.producer(name);
        let blocked_since = old.get("blocked_since").cloned().unwrap_or(json!(now));
        // Save intent before dispatch so interruption is distinguishable from success.
        let pending = json!({"status": "running", "started_at": now,
            "before_available_bytes": before, "next_retry": now + 600,
            "blocked_since": blocked_since});
        self.producers().insert(name.into(), pending);
        self.save()?;
        let mut result = self.handler(name).unwrap_or_else(failed);
        let after = self.free()?;
        let observed = self.now();
        result.insert("before_available_bytes".into(), json!(before));
        result.insert("after_available_bytes".into(), json!(after));
        result.insert("observed_df_delta_bytes".into(), json!(after - before));
        result.insert("observed_at".into(), json!(observed));
        result.insert("next_retry".into(), json!(self.now() + 600));
        if status_of(&result) != "ok" {
            result.insert(
                "blocker_age_seconds".into(),
                json!(now - int_of(Some(&blocked_since))),
            );
            result.insert("blocked_since".into(), blocked_since);
        }
        self.producers()
            .insert(name.into(), Value::Object(result.clone()));
        let mut row = Obj::new();
        row.insert("kind".into(), json!("handler"));
        row.insert("producer".into(), json!(name));
        row.extend(result.clone());
        self.receipt(row)?;
        self.save()?;
        Ok(result)
    }

    fn queue_fact(&self, queue: &Path) -> Result<Obj, String> {
        let data = files::read_json(queue, 16 * 1024 * 1024).map_err(files::ReadError::message)?;
        let schema = eq_int(data.get("version"), 1)
            && data.get("issuer") == self.config.get("release_queue_issuer")
            && data.get("entries").is_some_and(Value::is_array)
            && data.is_object();
        if !schema {
            return Err("unknown release queue schema".into());
        }
        let Some(stamp) = data.get("generated_at").and_then(Value::as_str) else {
            return Err("missing release queue timestamp".into());
        };
        let Some(generated) = isotime::parse(&stamp.replace('Z', "+00:00"))? else {
            return Err("release queue timestamp lacks timezone".into());
        };
        let age = (self.sys.wall() - generated) as i64;
        let entries = data
            .get("entries")
            .and_then(Value::as_array)
            .map_or(0, Vec::len);
        let blocked = !(-60..=3600).contains(&age);
        let mut fact = json!({"status": if blocked { "blocked" } else { "observed" },
            "entries": entries, "queue_age_seconds": age,
            "held_count": data.get("held_count").cloned().unwrap_or(Value::Null),
            "generated_at": stamp, "source": display(queue),
            "scope": "published dependency targets only; not whole gate runs"});
        if blocked {
            fact["blocker"] =
                json!("release queue stale or future dated; handler remains authoritative");
        }
        Ok(fact.as_object().cloned().unwrap_or_default())
    }

    pub fn follow_main_facts(&self) -> Obj {
        follow::facts(self)
    }

    pub fn producer_facts(&mut self) -> Result<(), String> {
        let queue = self.home.join(".cache/slot-builder-iso/release-queue.json");
        let gate = self.queue_fact(&queue).unwrap_or_else(|blocker| {
            json!({"status": "missing-adapter", "blocker": blocker, "source": display(&queue)})
                .as_object()
                .cloned()
                .unwrap_or_default()
        });
        let follow = self.follow_main_facts();
        let mut tracing = json!({"status": "missing-adapter", "authorization": "none",
            "database_deletion_authorized": false, "bounded_enabled_tracing": false,
            "blocker": "no fresh source tracing-policy adapter; no tracing files selected"});
        match status_of(&follow) {
            "blocked" => {
                tracing["status"] = json!("blocked");
                tracing["source"] = follow["source"].clone();
                tracing["blocker"] = json!(format!(
                    "follow-main publication untrusted: {}",
                    follow.get("blocker").and_then(Value::as_str).unwrap_or("")
                ));
            }
            "observed" if follow.contains_key("tracing_policy") => {
                let policy = follow["tracing_policy"].clone();
                tracing["source"] = follow["source"].clone();
                tracing["generated_at"] = follow["generated_at"].clone();
                tracing["publication_age_seconds"] = follow["publication_age_seconds"].clone();
                tracing["tracing_policy"] = policy.clone();
                if policy["mode"] == json!("disabled")
                    && policy["uncapped_opt_in"] == json!("rejected")
                {
                    tracing["status"] = json!("disabled-by-source-policy");
                    tracing["scope"] = json!("issuer-reported running-source prevention only; not bounded enabled tracing or a database cleanup grant");
                    if let Some(t) = tracing.as_object_mut() {
                        t.remove("blocker");
                    }
                } else {
                    tracing["status"] = json!("blocked");
                    tracing["blocker"] = json!("source does not attest disabled tracing with uncapped opt-in rejected; no cap or deletion grant");
                }
            }
            _ => {}
        }
        let stale = json!({"status": "delegated", "handler": "preservation-retire",
            "blocker": "handler eligibility, preservation and minimum-free guards remain authoritative"});
        let facts = [
            ("gate-runs", Value::Object(gate)),
            ("follow-main-executor-images", Value::Object(follow)),
            ("miniflare-tracing", tracing),
            ("stale-worktrees", stale),
        ];
        let now = self.now();
        for (name, mut row) in facts {
            let old = self.producer(name);
            row["observed_at"] = json!(now);
            row["next_retry"] = json!(now + 600);
            let blocked = matches!(
                status_of(row.as_object().expect("object")),
                "missing-adapter" | "blocked"
            );
            if blocked || truthy(row.get("held_count")) {
                let since = old.get("blocked_since").cloned().unwrap_or(json!(now));
                row["blocker_age_seconds"] = json!(now - int_of(Some(&since)));
                row["blocked_since"] = since;
            }
            self.producers().insert(name.into(), row);
        }
        // Cheap daemon-provided totals, never a whole-filesystem du or prune.
        let args = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let system_df = self.command(
            &args(&["docker", "system", "df", "--format", "{{json .}}"]),
            15.0,
            None,
            None,
        );
        let writable = self.command(
            &args(&["docker", "ps", "-a", "--size", "--format", "{{json .}}"]),
            15.0,
            None,
            None,
        );
        self.state.insert(
            "docker_facts".into(),
            json!({"system_df": system_df, "container_writable": writable, "observed_at": now}),
        );
        self.save()
    }

    /// The growing-log check (b253, lib/logs.rs). Samples the size of the
    /// syslog file and the journal, names the main writer of a log that grew
    /// more than 2 GiB over the last day (from the end of the log only), and
    /// files the owner a Home notice once a day while a log grows or cannot be
    /// read. Its sentences are kept in `log_note` for this pass's disk warnings.
    pub fn log_growth(&mut self) -> Result<(), String> {
        let path = self.directory.join("log-growth.json");
        let mut state = match files::read_json(&path, 4 * 1024 * 1024) {
            Ok(Value::Object(m)) => m,
            _ => Obj::new(),
        };
        let now = self.now();
        let mut samples = match state.remove("samples") {
            Some(Value::Object(m)) => m,
            _ => Obj::new(),
        };
        let (syslog, journal) = (self.log_syslog.clone(), self.log_journal.clone());
        let mut notes: Vec<String> = Vec::new();
        let mut sources: Vec<Value> = Vec::new();
        let measured = [
            ("syslog", logs::file_bytes(&syslog)),
            ("journal", logs::journal_bytes(&journal)),
        ];
        for (name, size) in measured {
            let mut row = json!({"name": name});
            let mut list: Vec<logs::Sample> = match samples.get(name) {
                Some(Value::Array(a)) => a
                    .iter()
                    .filter_map(|v| {
                        Some(logs::Sample {
                            t: v.get(0)?.as_i64()?,
                            size: v.get(1)?.as_i64()?,
                        })
                    })
                    .collect(),
                _ => Vec::new(),
            };
            match size {
                Ok(None) => {
                    row["status"] = json!("absent");
                }
                Err(why) => {
                    row["status"] = json!("unreadable");
                    row["reason"] = json!(why);
                    notes.push(format!(
                        "{name} cannot be measured ({why}), so its growth is unknown."
                    ));
                }
                Ok(Some(bytes)) => {
                    list.push(logs::Sample {
                        t: now,
                        size: bytes,
                    });
                    list.retain(|s| s.t >= now - logs::KEEP);
                    if list.len() > 1000 {
                        let excess = list.len() - 1000;
                        list.drain(..excess);
                    }
                    row["size"] = json!(bytes);
                    match logs::growth(&list, now) {
                        None => row["status"] = json!("no rate yet"),
                        Some(g) if g.per_day <= logs::DAILY_LIMIT => {
                            row["status"] = json!("ok");
                            row["bytes_per_day"] = json!(g.per_day);
                        }
                        Some(g) => {
                            row["status"] = json!("growing");
                            row["bytes_per_day"] = json!(g.per_day);
                            row["window_seconds"] = json!(g.span);
                            let writer = self.log_writer(name, &syslog);
                            row["writer"] = match &writer {
                                Ok(w) => json!(w.program),
                                Err(why) => json!(format!("unknown: {why}")),
                            };
                            notes.push(logs::note(name, g, &writer));
                        }
                    }
                }
            }
            samples.insert(
                name.into(),
                Value::Array(list.iter().map(|s| json!([s.t, s.size])).collect()),
            );
            sources.push(row);
        }
        state.insert("samples".into(), Value::Object(samples));
        let flagged = !notes.is_empty();
        self.log_note = flagged.then(|| notes.join(" "));
        let due = match int_of(state.get("notified_at")) {
            0 => true,
            last => now - last >= logs::DAY,
        };
        if flagged && due {
            let text = notes.join(" ");
            let inbox = self.log_inbox.clone();
            let cwd = cel_inbox::pwd();
            let n = cel_inbox::notice::Notice {
                asker: LANE,
                kind: "disk",
                title: "System logs: growth check",
                happened: &text,
                group_key: "system-logs",
                cwd: &cwd,
            };
            let ws = self.mail_ws(LANE);
            let filed = if ws.is_empty() {
                Err(
                    "no workspace is registered, so the notice has no mailbox to wait in"
                        .to_string(),
                )
            } else {
                cel_inbox::notice::file(&inbox, &ws, &n)
            };
            match filed {
                Ok(_) => {
                    state.insert("notified_at".into(), json!(now));
                    state.remove("notice_error");
                }
                Err(e) => {
                    state.insert("notice_error".into(), json!(e));
                }
            }
        }
        state.insert(
            "note".into(),
            self.log_note.clone().map_or(Value::Null, Value::String),
        );
        files::atomic(&path, &Value::Object(state)).map_err(|e| oserr(&e, &display(&path)))?;
        self.producers().insert(
            "system-logs".into(),
            json!({"status": if flagged { "flagged" } else { "ok" }, "observed_at": now, "sources": sources}),
        );
        Ok(())
    }

    /// The growing-log check after the pass's mail: a failure is reported on
    /// stderr and never stops the warnings the pass has already sent.
    fn log_growth_nonfatal(&mut self) {
        if let Err(why) = self.log_growth() {
            eprintln!("disk: growing-log check failed: {why}");
        }
    }

    /// The growing-log sentence the last check saved, so the disk warnings of
    /// the next pass (a new process) still name the writer.
    fn saved_log_note(&self) -> Option<String> {
        match files::read_json(&self.directory.join("log-growth.json"), 4 * 1024 * 1024) {
            Ok(Value::Object(m)) => m.get("note").and_then(Value::as_str).map(String::from),
            _ => None,
        }
    }

    /// The main writer of a growing log, read from its end only: the newest
    /// syslog bytes, or the newest journal lines.
    fn log_writer(&self, name: &str, syslog: &Path) -> Result<logs::Writer, String> {
        let text = if name == "syslog" {
            self.sys
                .read_tail(syslog, logs::SAMPLE_BYTES)
                .map_err(|e| oserr(&e, &display(syslog)))?
        } else {
            let argv = [
                "journalctl",
                "-n",
                logs::JOURNAL_LINES,
                "-o",
                "short-iso",
                "--no-pager",
            ]
            .map(String::from);
            let r = self.command(&argv, 15.0, None, None);
            if status_of(&r) != "ok" {
                return Err(format!(
                    "journalctl did not answer ({})",
                    r.get("output")
                        .and_then(Value::as_str)
                        .unwrap_or("no output")
                ));
            }
            r.get("output")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string()
        };
        logs::main_writer(&text).ok_or_else(|| "its newest lines name no program".to_string())
    }

    /// The workspace the monitor's mail to `to` waits in, from the registry THIS monitor's environment names
    /// (CEL_REGISTRY, else the box's own). An agent reads the mail of its own workspace only, so the clean-up
    /// lane's waits where the lane runs: the workspace that holds its folder. Root's, and the lane's on a box
    /// without one, waits in the first registered workspace, the rule cel inbox applies to root's mail. Empty
    /// when none is registered.
    fn mail_ws(&self, to: &str) -> String {
        let reg = self
            .env
            .get(std::ffi::OsStr::new("CEL_REGISTRY"))
            .map(PathBuf::from)
            .unwrap_or_else(cel_inbox::registry_file);
        let all = cel_inbox::send::registered_in(&reg);
        all.iter()
            .find(|(_, dir)| to == LANE && dir.join(LANE_DIR).is_dir())
            .or(all.first())
            .map(|(name, _)| name.clone())
            .unwrap_or_default()
    }

    pub fn notify(
        &mut self,
        recipient: &str,
        key: &str,
        message: &str,
        repeat: i64,
    ) -> Result<bool, String> {
        let now = self.now();
        let row = match self
            .state
            .get("notifications")
            .and_then(|n| n.get(recipient))
        {
            Some(Value::Object(m)) => m.clone(),
            _ => Obj::new(),
        };
        let same = row.get("key").and_then(Value::as_str) == Some(key);
        if same
            && truthy(row.get("acked_at"))
            && now - int_of(row.get("acked_at")) < repeat
            && !truthy(row.get("debt"))
        {
            return Ok(true);
        }
        if same && truthy(row.get("debt")) && now < int_of(row.get("next_retry")) {
            return Ok(false);
        }
        let mut debt =
            json!({"key": key, "message": message, "debt": true, "next_retry": now + 600});
        self.notifications().insert(recipient.into(), debt.clone());
        self.save()?;
        // The workspace the alert waits in (mail_ws). Empty when none is registered: cel inbox refuses that
        // send, and it is tried again.
        let ws = self.mail_ws(recipient);
        let r = match self.live_cel() {
            Ok(cel) => {
                // cel's own mail, whoever runs the monitor
                let mut env = self.env.clone();
                env.insert(cel_inbox::SENT_BY_CEL.into(), "1".into());
                let kind = if recipient == "root" {
                    "escalation"
                } else {
                    "status"
                };
                let argv: Vec<String> = [
                    &display(&cel),
                    "inbox",
                    "send",
                    recipient,
                    message,
                    "--from",
                    LANE,
                    "--workspace",
                    ws.as_str(),
                    "--kind",
                    kind,
                ]
                .iter()
                .map(|s| s.to_string())
                .collect();
                self.command(&argv, 30.0, Some(&env), None)
            }
            Err(e) => failed(e),
        };
        let acked = status_of(&r) == "ok"
            && r.get("output")
                .and_then(Value::as_str)
                .is_some_and(|o| o.contains(&format!("queued for {recipient} in {ws}")));
        if acked {
            debt["debt"] = json!(false);
            debt["acked_at"] = json!(now);
        } else {
            debt["last_failure"] = Value::Object(r);
        }
        let delivered = !truthy(debt.get("debt"));
        self.notifications().insert(recipient.into(), debt);
        self.save()?;
        Ok(delivered)
    }

    /// One pass. `only` names a single handler (a timer trigger); `None` is
    /// the full monitor pass. Returns the exit code.
    pub fn run(&mut self, only: Option<&str>) -> Result<i32, String> {
        let lock_path = self.directory.join("lock");
        let lock = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(&lock_path)
            .map_err(|e| oserr(&e, &display(&lock_path)))?;
        // SAFETY: flock on an open descriptor.
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            let e = std::io::Error::last_os_error();
            if e.raw_os_error() == Some(libc::EWOULDBLOCK) {
                eprintln!("disk maintenance already running");
                return Ok(75);
            }
            return Err(oserr(&e, &display(&lock_path)));
        }
        self.lock = Some(OwnedFd::from(lock));
        let result = self.locked_run(only);
        // Close, do not LOCK_UN: a surviving child retaining the fd retains exclusion.
        self.lock = None;
        result
    }

    fn locked_run(&mut self, only: Option<&str>) -> Result<i32, String> {
        self.load()?;
        let before = self.free()?;
        let started = self.now();
        self.state.insert("started_at".into(), json!(started));
        self.state
            .insert("before_available_bytes".into(), json!(before));
        self.state.insert("target_bytes".into(), json!(TARGET));
        self.state.insert("pass_status".into(), json!("running"));
        self.save()?;
        let mut failed_any = false;
        let mut incomplete: Vec<String> = Vec::new();
        if let Some(name) = only {
            // The daily preservation trigger needs archive-copy headroom;
            // its unchanged helper reserve is not an under-floor recovery path.
            if before < TARGET || name == "preservation-retire" {
                failed_any = status_of(&self.phase(name)?) != "ok";
            }
        } else if before < TARGET {
            for name in HANDLERS {
                if self.free()? >= TARGET {
                    break;
                }
                if self.sys.mono() >= self.work_deadline {
                    failed_any = true;
                    incomplete.push(name.into());
                    let now = self.now();
                    let skipped = json!({"status": "skipped",
                        "output": "handler budget exhausted; control-plane reserve retained",
                        "observed_at": now, "next_retry": now + 600});
                    self.producers().insert(name.into(), skipped.clone());
                    let mut row = Obj::new();
                    row.insert("kind".into(), json!("handler"));
                    row.insert("producer".into(), json!(name));
                    row.extend(skipped.as_object().cloned().unwrap_or_default());
                    self.receipt(row)?;
                    self.save()?;
                    continue;
                }
                let result = self.phase(name)?;
                failed_any |= status_of(&result) != "ok";
                if status_of(&result) == "timeout" {
                    incomplete.push(name.into());
                }
            }
        }
        let after = self.free()?;
        let deficit = (TARGET - after).max(0);
        let pass_status = if failed_any {
            "failed"
        } else if deficit > 0 {
            "capacity-deficit"
        } else {
            "target-met"
        };
        let completed = self.now();
        self.state
            .insert("after_available_bytes".into(), json!(after));
        self.state
            .insert("observed_df_delta_bytes".into(), json!(after - before));
        self.state
            .insert("capacity_deficit_bytes".into(), json!(deficit));
        self.state.insert("completed_at".into(), json!(completed));
        self.state
            .insert("incomplete_handlers".into(), json!(incomplete));
        self.state.insert(
            "root_capacity_decision_deferred".into(),
            json!(deficit > 0 && (failed_any || !incomplete.is_empty())),
        );
        self.state.insert("pass_status".into(), json!(pass_status));
        self.save()?;
        self.receipt(
            json!({"kind": "pass", "status": pass_status, "before_available_bytes": before,
                "after_available_bytes": after, "observed_df_delta_bytes": after - before,
                "capacity_deficit_bytes": deficit})
            .as_object()
            .cloned()
            .unwrap_or_default(),
        )?;
        if only.is_some() {
            return Ok(i32::from(failed_any));
        }
        // Every full pass refreshes bounded diagnostics in the reserved
        // control-plane budget, even when cleanup reached the target.
        self.producer_facts()?;
        let status_file = display(&self.directory.join("status.json"));
        // The growing-log sentence the last pass saved; this pass's check runs
        // after the mail below, and a failure of it never stops the mail.
        self.log_note = self.saved_log_note();
        let growth = self
            .log_note
            .as_ref()
            .map_or(String::new(), |n| format!(" Growing log: {n}"));
        if deficit > 0 {
            let lane_ok = self.notify(
                LANE,
                "maintenance",
                &format!(
                    "[disk maintenance] available={after}B target={TARGET}B deficit={deficit}B. \
                     Observed window delta={}B, not exclusive reclaimed bytes. \
                     Status/producer blockers: {status_file}. Retry in 10min; approved classes only.{growth}",
                    after - before
                ),
                1800,
            )?;
            // Failed, skipped or timed-out cleanup is routine retry work,
            // not evidence that approved reclaim was exhausted. Emergency
            // remains an explicit independent decision for partial passes.
            let mut root_ok = true;
            if (!failed_any && incomplete.is_empty()) || after < GIB {
                let key = if after < GIB {
                    "emergency-capacity"
                } else {
                    "capacity"
                };
                let basis = if failed_any || !incomplete.is_empty() {
                    "Maintenance is incomplete; emergency capacity decision required."
                } else {
                    "All configured approved handlers completed successfully; target not reached."
                };
                root_ok = self.notify(
                    "root",
                    key,
                    &format!(
                        "[disk decision required: {key}] {basis} Available={after}B; \
                         measurable capacity deficit={deficit}B. Decide additional capacity or a new \
                         explicit producer/class grant; no permission expansion applied. Handler \
                         failures, skipped work and missing producer adapters: {status_file}.{growth}"
                    ),
                    if after < GIB { 86400 } else { 1_000_000_000_000 },
                )?;
            }
            // The mail is already sent; the save only carries the growing-log
            // row to status.json, so its failure is reported and goes no further.
            self.log_growth_nonfatal();
            if let Err(why) = self.save() {
                eprintln!("disk: saving status after the growing-log check failed: {why}");
            }
            return Ok(if !lane_ok || !root_ok {
                3
            } else if failed_any {
                1
            } else {
                2
            });
        }
        self.log_growth_nonfatal();
        self.notifications().remove("root");
        self.notifications().remove(LANE);
        self.save()?;
        Ok(i32::from(failed_any))
    }
}
