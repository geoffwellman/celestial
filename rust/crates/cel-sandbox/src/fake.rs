//! THE `fake` PROVIDER, for tests. A sandbox is a folder under
//! `$CEL_SANDBOX_FAKE_DIR/<provider id>/`: `meta.json` (labels, state, a cost
//! and its rate the test may set, the image it was made from, which a test
//! may change to stand for a provider running another) and `root/`, the
//! sandbox's filesystem. `exec` runs the command on the host with its
//! working directory mapped into `root/`, so
//! commands use relative paths (and a relative program, `./bin/cel`, is
//! found there too). The sandbox's environment (`Spec::env`) is set on every
//! exec, its `/cel...` values mapped into `root/`. Every call is logged to
//! `calls.log`; `create`
//! logs whether the receipt already existed, which is how the tests prove the
//! receipt comes first. `CEL_SANDBOX_FAKE_FAIL=<op>` makes that op fail;
//! `CEL_SANDBOX_FAKE_BOOTS=<image>` makes a create boot that image whatever
//! was asked, as a provider running another image would.
//! `CEL_SANDBOX_FAKE_STOP_SECS=<s>` keeps a stop in flight for that long after the provider reports the sandbox stopped, as a real one is.
//! `CEL_SANDBOX_FAKE_AUDIT=<status>` answers the audit log read (`last_start`)
//! with that HTTP status: 401 or 403 a refusal, any other a failure.
//!
//! It refuses to run without `CEL_SANDBOX_FAKE_DIR`, so it can never be
//! mistaken for a real provider.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::time::Duration;

use crate::provider::{
    audit_read, check_path, Capabilities, Cost, Destroyed, ExecOut, Info, Keep, Link, Provider,
    Spec, Start,
};
use crate::{bail, receipt, Error, Result};

pub struct Fake {
    dir: PathBuf,
}

#[derive(Debug, Serialize, Deserialize, Default)]
pub struct Meta {
    pub labels: BTreeMap<String, String>,
    pub state: String,
    #[serde(default)]
    pub cost_usd: f64,
    /// USD a second of its running costs; 0, not metered.
    #[serde(default)]
    pub usd_per_sec: f64,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    /// The image it was made from (`--image`), as a provider reports it.
    #[serde(default)]
    pub image: Option<String>,
}

impl Fake {
    pub fn open() -> Result<Fake> {
        match std::env::var_os("CEL_SANDBOX_FAKE_DIR").filter(|v| !v.is_empty()) {
            Some(d) => Ok(Fake {
                dir: PathBuf::from(d),
            }),
            None => {
                bail!("the fake provider needs CEL_SANDBOX_FAKE_DIR (it exists for tests only)")
            }
        }
    }

    fn log(&self, line: &str) {
        let _ = fs::create_dir_all(&self.dir);
        if let Ok(mut f) = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.dir.join("calls.log"))
        {
            let _ = writeln!(f, "{line}");
        }
    }

    fn fail(&self, op: &str) -> Result<()> {
        if std::env::var("CEL_SANDBOX_FAKE_FAIL").ok().as_deref() == Some(op) {
            bail!("{op} failed (injected)");
        }
        Ok(())
    }

    fn box_dir(&self, pid: &str) -> Result<PathBuf> {
        if !crate::util::valid_id(pid) {
            bail!("no such sandbox {pid:?}");
        }
        let d = self.dir.join(pid);
        if !d.join("meta.json").exists() {
            bail!("no such sandbox {pid}");
        }
        Ok(d)
    }

    fn meta(&self, pid: &str) -> Result<Meta> {
        Ok(serde_json::from_str(&fs::read_to_string(
            self.box_dir(pid)?.join("meta.json"),
        )?)?)
    }

    fn save(&self, pid: &str, m: &Meta) -> Result<()> {
        fs::write(
            self.dir.join(pid).join("meta.json"),
            serde_json::to_string(m)?,
        )?;
        Ok(())
    }

    fn info(pid: &str, m: &Meta) -> Info {
        Info {
            provider_id: pid.into(),
            cel_id: m.labels.get("cel.sandbox").cloned(),
            owner: m.labels.get("cel.owner").cloned(),
            state: m.state.clone(),
            ends_at: None,
            native: None,
            image: m.image.clone(),
            lifetime_stop: false,
            idle_stop: false,
            started_at: None,
        }
    }

    fn running(&self, pid: &str) -> Result<PathBuf> {
        let m = self.meta(pid)?;
        if m.state != "running" {
            bail!("sandbox {pid} is {}", m.state);
        }
        Ok(self.dir.join(pid).join("root"))
    }

    fn map(root: &std::path::Path, path: &str) -> Result<PathBuf> {
        check_path(path)?;
        Ok(root.join(path.trim_start_matches('/')))
    }

    /// argv as the sandbox runs it: in `workdir` mapped into `root/`, a
    /// relative program found there, the sandbox's environment on top of
    /// this process's (its `/cel...` values mapped, its own `bin` put first
    /// on this PATH).
    fn command(
        &self,
        pid: &str,
        argv: &[String],
        workdir: &str,
    ) -> Result<tokio::process::Command> {
        let root = self.running(pid)?;
        let Some((prog, args)) = argv.split_first() else {
            bail!("nothing to run")
        };
        let cwd = Self::map(&root, workdir)?;
        fs::create_dir_all(&cwd)?;
        let prog = if prog.contains('/') && !prog.starts_with('/') {
            cwd.join(prog)
        } else {
            PathBuf::from(prog)
        };
        let mut cmd = tokio::process::Command::new(prog);
        for (k, v) in &self.meta(pid)?.env {
            let v = if k == "PATH" {
                let host = std::env::var("PATH").unwrap_or_default();
                format!("{}:{host}", root.join("cel/bin").display())
            } else if v == "/cel" || v.starts_with("/cel/") {
                Self::map(&root, v)?.to_string_lossy().into_owned()
            } else {
                v.clone()
            };
            cmd.env(k, v);
        }
        cmd.args(args).current_dir(&cwd);
        Ok(cmd)
    }
}

impl Provider for Fake {
    fn name(&self) -> &'static str {
        "fake"
    }
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            attach: true,
            billed: true,
            stop_resume: true,
        }
    }

    async fn create(&self, spec: &Spec) -> Result<String> {
        let had = receipt::path(&spec.id).exists();
        self.log(&format!(
            "create {} receipt={}",
            spec.id,
            if had { "present" } else { "absent" }
        ));
        self.fail("create")?;
        let pid = format!("fake-{}", spec.id);
        fs::create_dir_all(self.dir.join(&pid).join("root/cel"))?;
        let mut labels = BTreeMap::new();
        labels.insert("cel.sandbox".into(), spec.id.clone());
        labels.insert("cel.owner".into(), spec.owner.clone());
        labels.insert("cel.workspace".into(), spec.workspace.clone());
        self.save(
            &pid,
            &Meta {
                labels,
                state: "running".into(),
                cost_usd: 0.0,
                usd_per_sec: 0.0,
                env: spec.env.iter().cloned().collect(),
                image: std::env::var("CEL_SANDBOX_FAKE_BOOTS")
                    .ok()
                    .filter(|v| !v.is_empty())
                    .or_else(|| spec.image.clone()),
            },
        )?;
        // A create that made the sandbox but failed before answering (a
        // deadline hit, a start that failed).
        self.fail("create-late")?;
        Ok(pid)
    }

    async fn resolve(&self, cel_id: &str) -> Result<Option<Info>> {
        self.log(&format!("resolve {cel_id}"));
        Ok(self
            .list()
            .await?
            .into_iter()
            .find(|i| i.cel_id.as_deref() == Some(cel_id)))
    }

    async fn status(&self, pid: &str) -> Result<Info> {
        self.fail("status")?;
        Ok(Self::info(pid, &self.meta(pid)?))
    }

    async fn list(&self) -> Result<Vec<Info>> {
        self.fail("list")?;
        let mut out = Vec::new();
        let Ok(rd) = fs::read_dir(&self.dir) else {
            return Ok(out);
        };
        let mut names: Vec<String> = rd
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .collect();
        names.sort();
        for n in names {
            if let Ok(m) = self.meta(&n) {
                out.push(Self::info(&n, &m));
            }
        }
        Ok(out)
    }

    async fn exec(
        &self,
        pid: &str,
        argv: &[String],
        workdir: &str,
        timeout: Duration,
    ) -> Result<ExecOut> {
        self.log(&format!("exec {pid} {}", argv.join(" ")));
        self.fail("exec")?;
        let mut cmd = self.command(pid, argv, workdir)?;
        let child = cmd
            .stdin(std::process::Stdio::null())
            .kill_on_drop(true)
            .output();
        let out = match tokio::time::timeout(timeout, child).await {
            Ok(o) => o?,
            Err(_) => bail!("command ran past its {}s timeout", timeout.as_secs()),
        };
        Ok(ExecOut {
            exit: out.status.code().map(i64::from).unwrap_or(-1),
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
        })
    }

    /// The command runs here, on this process's own terminal.
    async fn attach(&self, pid: &str, argv: &[String], workdir: &str) -> Result<i64> {
        self.log(&format!("attach {pid} {}", argv.join(" ")));
        self.fail("attach")?;
        let st = self.command(pid, argv, workdir)?.status().await?;
        Ok(st.code().map(i64::from).unwrap_or(-1))
    }

    /// argv run on the host as `exec` runs it, its pipes the link.
    async fn link(&self, pid: &str, argv: &[String], workdir: &str) -> Result<Link> {
        self.log(&format!("link {pid} {}", argv.join(" ")));
        self.fail("link")?;
        let mut c = self
            .command(pid, argv, workdir)?
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn()?;
        let (Some(write), Some(read), Some(err)) =
            (c.stdin.take(), c.stdout.take(), c.stderr.take())
        else {
            bail!("the link's pipes were not made");
        };
        Ok(Link {
            read: Box::new(read),
            write: Box::new(write),
            err: Box::new(err),
            keep: Keep::Child(c),
        })
    }

    async fn put(&self, pid: &str, path: &str, data: &[u8], mode: u32) -> Result<()> {
        self.log(&format!("put {pid} {path}"));
        self.fail("put")?;
        let f = Self::map(&self.running(pid)?, path)?;
        if let Some(d) = f.parent() {
            fs::create_dir_all(d)?;
        }
        fs::write(&f, data)?;
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&f, fs::Permissions::from_mode(mode))?;
        Ok(())
    }

    async fn get(&self, pid: &str, path: &str, max: u64) -> Result<Option<Vec<u8>>> {
        self.log(&format!("get {pid} {path}"));
        self.fail("get")?;
        let f = Self::map(&self.running(pid)?, path)?;
        if let Ok(m) = fs::metadata(&f) {
            if m.len() > max {
                bail!("{path} is {} bytes, over the {max} byte limit", m.len());
            }
        }
        match fs::read(&f) {
            Ok(b) => Ok(Some(b)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => bail!("cannot read {path} in sandbox {pid}: {e}"),
        }
    }

    async fn stop(&self, pid: &str) -> Result<()> {
        self.log(&format!("stop {pid}"));
        self.fail("stop")?;
        let mut m = self.meta(pid)?;
        m.state = "stopped".into();
        self.save(pid, &m)?;
        // A stop in flight after the provider reports it stopped, as a real one is: `CEL_SANDBOX_FAKE_STOP_SECS` makes it take that long.
        if let Some(s) = std::env::var("CEL_SANDBOX_FAKE_STOP_SECS")
            .ok()
            .and_then(|v| v.parse::<f64>().ok())
        {
            tokio::time::sleep(Duration::from_secs_f64(s)).await;
        }
        Ok(())
    }

    async fn resume(&self, pid: &str) -> Result<()> {
        self.log(&format!("resume {pid}"));
        self.fail("resume")?;
        // `CEL_SANDBOX_FAKE_RESUME_SECS` makes a resume take that long, as a
        // real one does, so two at once can be tested.
        if let Some(s) = std::env::var("CEL_SANDBOX_FAKE_RESUME_SECS")
            .ok()
            .and_then(|v| v.parse::<f64>().ok())
        {
            tokio::time::sleep(Duration::from_secs_f64(s)).await;
        }
        let mut m = self.meta(pid)?;
        m.state = "running".into();
        self.save(pid, &m)
    }

    async fn destroy(&self, pid: &str) -> Result<Destroyed> {
        self.log(&format!("destroy {pid}"));
        self.fail("destroy")?;
        // Gone at once, as a real provider's sandbox is: renamed away in one
        // step, then removed. A process still writing in it (a relay's exec,
        // a runtime) cannot make the destroy fail: what it writes lands in
        // the renamed folder, which goes now or with the tests' own folder.
        let d = self.box_dir(pid)?;
        let gone = self.dir.join(format!(".gone-{pid}-{}", std::process::id()));
        fs::rename(&d, &gone)?;
        let _ = fs::remove_dir_all(&gone);
        Ok(Destroyed::Done)
    }

    async fn cost(&self, pid: &str) -> Result<Cost> {
        self.fail("cost")?;
        let m = self.meta(pid)?;
        Ok(Cost {
            usd: m.cost_usd,
            measured_usd: m.cost_usd,
            usd_per_sec: m.usd_per_sec,
        })
    }

    /// The fake keeps an audit log only when a test asks for one with
    /// `CEL_SANDBOX_FAKE_AUDIT` (see `last_start`).
    fn keeps_audit_log(&self) -> bool {
        std::env::var_os("CEL_SANDBOX_FAKE_AUDIT").is_some()
    }

    /// No audit log unless a test asks for one with `CEL_SANDBOX_FAKE_AUDIT`:
    /// the status the read answers (401 or 403, a refusal; any other, a
    /// failure), or `none` for a log with no start in it. Every read is logged.
    async fn last_start(&self, pid: &str, _since: u64) -> Result<Option<Start>> {
        self.log(&format!("last_start {pid}"));
        match std::env::var("CEL_SANDBOX_FAKE_AUDIT").ok().as_deref() {
            None | Some("none") => Ok(None),
            Some(code) => audit_read(Err(Error(format!("its audit log answered (HTTP {code})")))),
        }
    }
}
