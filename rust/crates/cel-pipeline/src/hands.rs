//! The run engine's hands on this host ([`crate::steps::Hands`]), through
//! cel's own commands and `lib/pipeline.sh`: an agent started by `cel agent
//! start` and shut down when its step ends, both detached from the
//! steward's tick as a step's command is, mail by `cel inbox send`, a step
//! key put into a sandbox by `cel sandbox put`, a PR's files from its
//! forge, a sandbox's spend from `cel sandbox cost`. Nothing here is a
//! launcher of its own. Every call the tick waits for is stopped when it
//! runs too long ([`bash_in`]), no step is started once the tick's time is
//! spent, and whether an agent is gone - asked every tick of every running
//! one-time step - is read only inside that time ([`GONE_SECS`]).

use cel_inbox::SENT_BY_CEL;
use std::fs;
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::jobs::{Dispatch, JobLaunch};
use crate::load::{bash_in, mailbox_records, READ_SECS};
use crate::recurring::{AgentNow, Head, JobAgent, JobStart, Jobs, Review, Reviewed, Runtime};
use crate::run::StepImage;
use crate::shared::Declared;
use crate::steps::{
    lane, BringOut, BroughtOut, Hands, JobEnd, KeyAt, Launch, Mail, Place, Shutdown, Spawn, Spent,
    StepKey, DAYTONA, LAUNCH_SECS, SHUTDOWN_SECS,
};

/// How long putting a step key into a sandbox may take.
const KEY_SECS: u64 = 60;
/// How long reading whether a one-time agent is gone (the roster, or its
/// sandboxes from their provider) may take: well inside a tick's time, and
/// never past what is left of it. A listing slower than that says nothing
/// this tick, and is read again on the next.
pub const GONE_SECS: u64 = 5;
/// How long bringing a sandboxed step's branch out may take: its bundle is
/// read out of the sandbox, checked, pushed, and its PR opened or updated.
/// Past it the bring-out is stopped, and the step fails keeping its sandbox.
const BRING_OUT_SECS: u64 = 300;

/// The hands of the workspace at `ws`. Make one per tick: the mailbox's
/// handovers are read on the first [`Hands::handovers`] and kept.
pub struct Host {
    ws: PathBuf,
    handovers: Option<Vec<(String, Mail)>>,
    keys: Option<PathBuf>,
    until: Option<Instant>,
}

impl Host {
    pub fn new(ws: &Path) -> Host {
        Host {
            ws: ws.to_path_buf(),
            handovers: None,
            keys: None,
            until: None,
        }
    }

    /// These hands, for a tick whose time is spent at `until`.
    pub fn until(mut self, until: Instant) -> Host {
        self.until = Some(until);
        self
    }

    /// `lib/pipeline.sh`'s function `f`, with `args`, in the workspace,
    /// stopped after `secs`.
    pub(crate) fn lib(&self, secs: u64, f: &str, args: &[&str]) -> Result<String, String> {
        let script = format!(r#". "$1/lib/pipeline.sh" || exit 3; {f} "${{@:2}}""#);
        bash_in(secs, Some(&self.ws), &[], &script, args)
    }

    /// The file a step key is kept in: `<data>/cel/step-keys/<workspace>/
    /// <product>/<run>/<step>.<round>`, a host-only folder (lib/guard.sh
    /// refuses it to every agent).
    pub fn key_file(&mut self, k: &StepKey) -> Result<PathBuf, String> {
        if self.keys.is_none() {
            let ws = self.ws.display().to_string();
            let d = self.lib(READ_SECS, "pipeline_key_dir", &[&ws])?;
            self.keys = Some(PathBuf::from(d.trim()));
        }
        let keys = self.keys.as_ref().ok_or("no step-key folder")?;
        Ok(keys
            .join(&k.product)
            .join(&k.run)
            .join(format!("{}.{}", k.step, k.round)))
    }
}

/// Writes `key` to `file` (0600) in its folder (0700, made as needed),
/// whole or not at all.
fn write_key(file: &Path, key: &str) -> Result<(), String> {
    let dir = file.parent().ok_or("a key file with no folder")?;
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)
        .map_err(|e| format!("cannot make {}: {e}", dir.display()))?;
    let tmp = dir.join(format!(
        ".{}.tmp",
        file.file_name().and_then(|n| n.to_str()).unwrap_or("key")
    ));
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)
        .map_err(|e| format!("cannot write {}: {e}", tmp.display()))?;
    f.write_all(key.as_bytes())
        .map_err(|e| format!("cannot write {}: {e}", tmp.display()))?;
    fs::rename(&tmp, file).map_err(|e| format!("cannot write {}: {e}", file.display()))
}

impl Hands for Host {
    fn launch(&mut self, l: &Launch) -> Result<(), String> {
        let (ws, dir) = (self.ws.display().to_string(), l.dir.display().to_string());
        let secs = LAUNCH_SECS.to_string();
        let mut args: Vec<&str> = vec![
            &l.unit,
            &dir,
            &ws,
            "launch",
            &secs,
            &l.product,
            &l.lane,
            l.profile.as_deref().unwrap_or(""),
            l.sandbox.as_deref().unwrap_or(""),
        ];
        if let Some(i) = &l.image {
            // on Daytona the image is a snapshot, which it reports by name
            let want = if l.sandbox.as_deref() == Some(DAYTONA) {
                i.tag.as_str()
            } else {
                i.digest.as_str()
            };
            args.extend(["--sandbox-image", want]);
        }
        if let Some(s) = &l.size {
            args.extend(["--sandbox-size", s.as_str()]);
        }
        if let Some(r) = &l.repo {
            args.extend(["--repo", r.as_str()]);
        }
        if let Some(b) = &l.base_ref {
            args.extend(["--base-ref", b.as_str()]);
        }
        if let Some(b) = &l.sandbox_branch {
            args.extend(["--sandbox-branch", b.as_str()]);
        }
        self.lib(READ_SECS, "pipeline_detach", &args).map(|_| ())
    }

    fn image(&mut self, product: &str, variant: &str) -> Result<Option<StepImage>, String> {
        let out = self.lib(READ_SECS, "pipeline_image", &[product, variant])?;
        if out.trim().is_empty() {
            return Ok(None);
        }
        let v: Value = serde_json::from_str(out.trim())
            .map_err(|e| format!("its record does not parse: {e}"))?;
        StepImage::from_json(&v)
            .map(Some)
            .map_err(|e| format!("its record's current image {e}"))
    }

    fn daytona_image(&mut self) -> Result<Option<StepImage>, String> {
        let out = self.lib(READ_SECS, "pipeline_daytona_image", &[])?;
        if out.trim().is_empty() {
            return Ok(None);
        }
        let v: Value = serde_json::from_str(out.trim())
            .map_err(|e| format!("its record does not parse: {e}"))?;
        StepImage::from_json(&v)
            .map(Some)
            .map_err(|e| format!("its snapshot's record {e}"))
    }

    fn gone(&mut self, k: &StepKey) -> Option<String> {
        let secs = self.until.map_or(GONE_SECS, |u| {
            u.saturating_duration_since(Instant::now())
                .as_secs()
                .min(GONE_SECS)
        });
        if secs == 0 {
            return None;
        }
        let ws = self.ws.display().to_string();
        let why = self
            .lib(
                secs,
                "pipeline_agent_gone",
                &[
                    &ws,
                    &k.product,
                    &lane(&k.run, &k.step, k.round),
                    k.sandbox.as_deref().unwrap_or(""),
                ],
            )
            .ok()?;
        Some(why.trim().to_string()).filter(|w| !w.is_empty())
    }

    fn shut_down(&mut self, s: &Shutdown) -> Result<(), String> {
        let (ws, dir) = (self.ws.display().to_string(), s.dir.display().to_string());
        let secs = SHUTDOWN_SECS.to_string();
        let mut args: Vec<&str> = vec![&s.unit, &dir, &ws, "end", &secs, &s.product, &s.lane];
        if s.keep_sandbox {
            args.push("--keep-sandbox");
        }
        self.lib(READ_SECS, "pipeline_detach", &args).map(|_| ())
    }

    fn bring_out(&mut self, b: &BringOut) -> Result<BroughtOut, String> {
        let ws = self.ws.display().to_string();
        let body = b.body.display().to_string();
        let mut args: Vec<&str> = vec![
            &ws,
            &b.product,
            &b.agent,
            b.repo.as_deref().unwrap_or(""),
            &b.branch,
            b.base.as_deref().unwrap_or(""),
            &b.title,
            &body,
        ];
        args.extend(b.allow.iter().map(String::as_str));
        let out = self.lib(BRING_OUT_SECS, "pipeline_bring_out", &args)?;
        let v: Value = serde_json::from_str(out.trim())
            .map_err(|e| format!("its answer does not parse: {e}"))?;
        let field = |k: &str| {
            v.get(k)
                .and_then(Value::as_str)
                .map(String::from)
                .ok_or_else(|| format!("its answer names no {k}"))
        };
        Ok(BroughtOut {
            pr: field("pr")?,
            head: field("head")?,
        })
    }

    fn stop(&mut self, unit: &str, dir: &Path) -> Result<(), String> {
        self.lib(
            READ_SECS,
            "pipeline_stop",
            &[unit, &dir.display().to_string()],
        )
        .map(|_| ())
    }

    fn mail(&mut self, to: &str, text: &str) -> Result<(), String> {
        bash_in(
            READ_SECS,
            Some(&self.ws),
            &[(SENT_BY_CEL, "1")],
            r#"exec "$1/bin/cel" inbox send "$2" "$3" --from steward"#,
            &[to, text],
        )
        .map(|_| ())
    }

    fn keep_key(&mut self, k: &StepKey, key: &str) -> Result<KeyAt, String> {
        let file = self.key_file(k)?;
        write_key(&file, key)?;
        let (ws, f) = (self.ws.display().to_string(), file.display().to_string());
        let name = format!("{}.{}", k.step, k.round);
        let given = self.lib(KEY_SECS, "pipeline_give_key", &[&ws, &k.agent, &f, &name]);
        let at = match (given, &k.sandbox) {
            (Err(e), _) => Err(e),
            (Ok(p), Some(provider)) if p.trim().is_empty() => Err(format!(
                "{} has no running {provider} sandbox to put it in",
                k.agent
            )),
            (Ok(p), _) if p.trim().is_empty() => Ok(KeyAt::Host),
            (Ok(p), _) => Ok(KeyAt::Sandbox(p.trim().to_string())),
        };
        if at.is_err() {
            let _ = fs::remove_file(&file);
        }
        at
    }

    fn kept_key(&mut self, k: &StepKey) -> Result<Option<String>, String> {
        let file = self.key_file(k)?;
        match fs::read_to_string(&file) {
            Ok(t) => Ok(Some(t.trim().to_string()).filter(|t| !t.is_empty())),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(format!("cannot read {}: {e}", file.display())),
        }
    }

    fn forget_key(&mut self, k: &StepKey) {
        if let Ok(file) = self.key_file(k) {
            let _ = fs::remove_file(file);
        }
    }

    /// Every handover in this workspace's mailbox - mail whose condition key
    /// is a step's (pipeline:<product>:<run>:<step>:<round>:<step key>),
    /// not an update or a resolution - oldest first. Which of them is the
    /// step's agent's is the run engine's to judge, by the step key.
    fn handovers(&mut self, prefix: &str, to: &str) -> Result<Vec<Mail>, String> {
        if self.handovers.is_none() {
            let mut all = Vec::new();
            for v in mailbox_records(&self.ws)? {
                let s = |k: &str| {
                    v.get(k).map_or_else(String::new, |x| match x {
                        Value::String(s) => s.clone(),
                        Value::Null => String::new(),
                        x => x.to_string(),
                    })
                };
                let keyed = !matches!(v.get("fp"), None | Some(Value::Null | Value::Bool(false)))
                    && s("fp").starts_with("pipeline:");
                let kind = v.get("kind").and_then(Value::as_str);
                if !keyed || matches!(kind, Some("update" | "resolution")) {
                    continue;
                }
                all.push((
                    s("to"),
                    Mail {
                        id: s("id"),
                        fp: s("fp"),
                        from: s("from"),
                        message: s("message"),
                    },
                ));
            }
            self.handovers = Some(all);
        }
        Ok(self
            .handovers
            .iter()
            .flatten()
            .filter(|(t, m)| t == to && m.fp.starts_with(prefix))
            .map(|(_, m)| m.clone())
            .collect())
    }

    fn spawn(&mut self, s: &Spawn) -> Result<(), String> {
        let dir = s.dir.display().to_string();
        let ws = self.ws.display().to_string();
        let mut args: Vec<String> = vec![s.unit.clone(), dir, ws];
        match &s.place {
            Place::Host { env } => {
                args.push("exact".into());
                args.push(s.cmd.clone());
                args.extend(env.iter().map(|(k, v)| format!("{k}={v}")));
            }
            Place::Cel => {
                args.push("cel".into());
                args.push(s.cmd.clone());
            }
            Place::Sandbox {
                provider,
                max_usd,
                git_ref,
                env,
                timeout_secs,
            } => {
                args.push("dispatch".into());
                args.push(provider.clone());
                args.push(s.product.clone());
                args.push(format!("{max_usd:.6}"));
                args.push(git_ref.clone().unwrap_or_default());
                args.push(timeout_secs.to_string());
                args.push(s.cmd.clone());
                args.extend(env.iter().map(|(k, v)| format!("{k}={v}")));
            }
        }
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        self.lib(READ_SECS, "pipeline_detach", &args).map(|_| ())
    }

    fn touches(&mut self, pr: &str, globs: &[String]) -> Result<Option<(String, String)>, String> {
        let ws = self.ws.display().to_string();
        let mut args: Vec<&str> = vec![&ws, pr];
        args.extend(globs.iter().map(String::as_str));
        let out = self.lib(READ_SECS, "pipeline_touches", &args)?;
        if out.trim().is_empty() {
            return Ok(None);
        }
        let v: Value = serde_json::from_str(out.trim())
            .map_err(|e| format!("its forge's answer does not parse: {e}"))?;
        let s = |k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_string();
        Ok(Some((s("glob"), s("file"))))
    }

    fn spent(&mut self, s: &Spent) -> Result<f64, String> {
        let (how, who) = match s {
            Spent::Owner(o) => ("owner", o.as_str()),
            Spent::Id(id) => ("id", id.as_str()),
        };
        let out = self.lib(READ_SECS, "pipeline_spent", &[how, who])?;
        out.trim()
            .parse()
            .map_err(|_| format!("cel sandbox cost said \"{}\", not a number", out.trim()))
    }

    fn out_of_time(&mut self) -> bool {
        self.until.is_some_and(|u| Instant::now() >= u)
    }

    fn declared(&mut self) -> Declared {
        crate::shared::declared()
    }

    /// Its session's record is the one a lane `j<seq>` of a product named
    /// `<name>` would have: `<name>-j<seq>`.
    fn job_runtime(&mut self, name: &str, seq: u32) -> Option<Runtime> {
        let ws = self.ws.display().to_string();
        let out = self
            .lib(
                READ_SECS,
                "pipeline_job_runtime",
                &[&ws, name, &format!("j{seq}")],
            )
            .ok()?;
        runtime_of(&out)
    }

    fn job_gone(&mut self, name: &str, seq: u32, rt: &(i64, String)) -> AgentNow {
        let ws = self.ws.display().to_string();
        agent_now(self.lib(
            READ_SECS,
            "pipeline_job_agent",
            &[&ws, name, &format!("j{seq}"), "", &rt.0.to_string(), &rt.1],
        ))
    }

    fn job_reviewed(&mut self, r: &Review, inbox: &str, since: i64) -> Result<Reviewed, String> {
        let ws = self.ws.display().to_string();
        let out = self.lib(
            READ_SECS,
            "pipeline_shared_reviewed",
            &[
                &ws,
                &r.repo,
                &r.pr.to_string(),
                &r.head,
                &since.to_string(),
                inbox,
            ],
        )?;
        reviewed_of(&out)
    }

    fn end_job(&mut self, e: &JobEnd) -> Result<(), String> {
        let (ws, dir) = (self.ws.display().to_string(), e.dir.display().to_string());
        self.lib(
            READ_SECS,
            "pipeline_detach",
            &[
                &e.unit,
                &dir,
                &ws,
                "endjob",
                &SHUTDOWN_SECS.to_string(),
                &e.product,
                &e.name,
                &e.seq.to_string(),
            ],
        )
        .map(|_| ())
    }
}

/// How an agent is, from `pipeline_job_agent`'s line: unknown when it
/// could not be asked.
fn agent_now(out: Result<String, String>) -> AgentNow {
    let out = match out {
        Ok(o) => o,
        Err(e) => return AgentNow::Unknown(e),
    };
    let line = out.lines().next().unwrap_or_default();
    let (word, why) = line.split_once('\t').unwrap_or((line, ""));
    match word.trim() {
        "idle" => AgentNow::Idle,
        "working" => AgentNow::Working,
        "absent" => AgentNow::Absent,
        "died" => AgentNow::Died(why.to_string()),
        "stopped" => AgentNow::Stopped(why.to_string()),
        "unknown" => AgentNow::Unknown(why.to_string()),
        w => AgentNow::Unknown(format!("its state read \"{w}\"")),
    }
}

/// A running runtime, from `pipeline_job_runtime`'s TSV line: none while
/// none runs.
fn runtime_of(out: &str) -> Option<Runtime> {
    let mut f = out.trim_end_matches('\n').split('\t');
    let pid = f.next()?.parse().ok()?;
    let start = f.next().filter(|x| !x.is_empty())?.to_string();
    let inbox = f.next().filter(|x| !x.is_empty())?.to_string();
    let session = f.next().filter(|x| !x.is_empty()).map(String::from);
    Some(Runtime {
        pid,
        start,
        inbox,
        session,
    })
}

/// What a review left, from `pipeline_job_reviewed`'s answer.
fn reviewed_of(out: &str) -> Result<Reviewed, String> {
    let v: Value = serde_json::from_str(out.trim())
        .map_err(|e| format!("what it left does not parse: {e}"))?;
    let s = |k: &str| {
        v.get(k)
            .and_then(Value::as_str)
            .filter(|x| !x.is_empty())
            .map(String::from)
    };
    Ok(Reviewed {
        verdict: s("verdict"),
        head: s("head"),
        note: s("note").unwrap_or_default(),
        text: v
            .get("text")
            .and_then(Value::as_array)
            .ok_or("what it left names no text of its PR")?
            .iter()
            .filter_map(|x| x.as_str().map(String::from))
            .collect(),
    })
}

/// The pairs a trigger read answers, `[{<a>: ..., <b>: ...}, ...]`.
fn pairs(out: &str, a: &str, b: &str) -> Result<Vec<(String, String)>, String> {
    let v: Value = serde_json::from_str(out.trim())
        .map_err(|e| format!("its forge's answer does not parse: {e}"))?;
    let s = |x: &Value, k: &str| x.get(k).and_then(Value::as_str).map(String::from);
    v.as_array()
        .ok_or("its forge's answer is not a list")?
        .iter()
        .map(|x| match (s(x, a), s(x, b)) {
            (Some(p), Some(q)) => Ok((p, q)),
            _ => Err(format!(
                "its forge's answer has an entry with no {a} or {b}: {x}"
            )),
        })
        .collect()
}

/// A recurring job's hands (src/recurring.rs), through `lib/pipeline.sh`.
impl Jobs for Host {
    fn heads(&mut self, product: &str) -> Result<Vec<Head>, String> {
        let ws = self.ws.display().to_string();
        let out = self.lib(READ_SECS, "pipeline_job_heads", &[&ws, product])?;
        let v: Value = serde_json::from_str(out.trim())
            .map_err(|e| format!("its forge's answer does not parse: {e}"))?;
        let s = |x: &Value, k: &str| x.get(k).and_then(Value::as_str).map(String::from);
        v.as_array()
            .ok_or("its forge's answer is not a list")?
            .iter()
            .map(|x| match (s(x, "pr"), s(x, "head")) {
                (Some(pr), Some(head)) => Ok(Head {
                    pr,
                    head,
                    base: s(x, "base").unwrap_or_default(),
                    title: s(x, "title").unwrap_or_default(),
                }),
                _ => Err(format!(
                    "its forge's answer has an entry with no pr or head: {x}"
                )),
            })
            .collect()
    }

    fn issues(&mut self, product: &str) -> Result<Vec<(String, String)>, String> {
        let ws = self.ws.display().to_string();
        pairs(
            &self.lib(READ_SECS, "pipeline_job_issues", &[&ws, product])?,
            "issue",
            "title",
        )
    }

    fn agent(&mut self, a: &JobAgent, last: Option<&(i64, String)>) -> AgentNow {
        let ws = self.ws.display().to_string();
        let (pid, start) = last.map_or((String::new(), String::new()), |(p, s)| {
            (p.to_string(), s.clone())
        });
        agent_now(self.lib(
            READ_SECS,
            "pipeline_job_agent",
            &[
                &ws,
                &a.product,
                &a.lane,
                a.sandbox.as_deref().unwrap_or(""),
                &pid,
                &start,
            ],
        ))
    }

    fn runtime(&mut self, a: &JobAgent) -> Option<Runtime> {
        let ws = self.ws.display().to_string();
        let out = self
            .lib(
                READ_SECS,
                "pipeline_job_runtime",
                &[&ws, &a.product, &a.lane],
            )
            .ok()?;
        runtime_of(&out)
    }

    /// Read once `to` has read the mail of condition key `fp` (its own
    /// cursor is past it), unread while it has not; None when the mailbox
    /// does not parse or the folder names no workspace. Looking moves no
    /// cursor.
    fn read(&mut self, to: &str, fp: &str) -> Option<bool> {
        let ws = cel_inbox::workspace_at(&self.ws.to_string_lossy())?;
        let unread = cel_inbox::unread_quiet(&ws, to)?;
        Some(!unread.iter().any(|m| m.get_str("fp") == Some(fp)))
    }

    fn start(&mut self, s: &JobStart) -> Result<(), String> {
        let (ws, dir) = (self.ws.display().to_string(), s.dir.display().to_string());
        let secs = LAUNCH_SECS.to_string();
        let profile = s.profile.as_deref().unwrap_or("");
        match &s.review {
            // the repo reviewer: a fresh reviewer session for this PR's head
            Some(r) => {
                let pr = r.pr.to_string();
                let job = s
                    .lane
                    .strip_prefix(crate::recurring::JOB_LANE_PREFIX)
                    .unwrap_or(&s.lane);
                self.lib(
                    READ_SECS,
                    "pipeline_detach",
                    &[
                        &s.unit, &dir, &ws, "review", &secs, &s.product, job, &r.repo, &pr, profile,
                    ],
                )
            }
            None => {
                let mut args: Vec<&str> = vec![
                    &s.unit,
                    &dir,
                    &ws,
                    "launch",
                    &secs,
                    &s.product,
                    &s.lane,
                    profile,
                    s.sandbox.as_deref().unwrap_or(""),
                    "--restart",
                    "--fresh",
                ];
                if let Some(z) = &s.size {
                    args.extend(["--sandbox-size", z.as_str()]);
                }
                self.lib(READ_SECS, "pipeline_detach", &args)
            }
        }
        .map(|_| ())
    }

    fn task(&mut self, to: &str, fp: &str, text: &str) -> Result<(), String> {
        bash_in(
            READ_SECS,
            Some(&self.ws),
            &[(SENT_BY_CEL, "1")],
            r#"exec "$1/bin/cel" inbox send "$2" "$3" --from steward --fp "$4""#,
            &[to, text, fp],
        )
        .map(|_| ())
    }

    fn tell(&mut self, to: &str, text: &str) -> Result<(), String> {
        Hands::mail(self, to, text)
    }

    fn reviewed(&mut self, r: &Review, base: &str, since: i64) -> Result<Reviewed, String> {
        let ws = self.ws.display().to_string();
        let out = self.lib(
            READ_SECS,
            "pipeline_job_reviewed",
            &[
                &ws,
                &r.repo,
                &r.pr.to_string(),
                &r.head,
                base,
                &since.to_string(),
            ],
        )?;
        reviewed_of(&out)
    }

    fn late(&mut self) -> bool {
        Hands::out_of_time(self)
    }
}

/// THE BOX DISPATCHER'S HANDS (src/jobs.rs, `cel shared tick`): the
/// registry, the box's agent budget and memory floor, and a job's launch,
/// detached, in its product's workspace - through cel's own libraries.
pub struct BoxHost {
    until: Option<Instant>,
}

impl BoxHost {
    /// These hands, for a tick whose time is spent at `until`.
    pub fn until(until: Instant) -> BoxHost {
        BoxHost { until: Some(until) }
    }
}

impl Dispatch for BoxHost {
    fn workspaces(&mut self) -> Result<Vec<(String, PathBuf)>, String> {
        let out = bash_in(
            READ_SECS,
            None,
            &[],
            r#". "$1/lib/registry.sh" || exit 3
for n in $(registry_names); do p="$(registry_path "$n")" && [ -n "$p" ] && printf '%s\t%s\n' "$n" "$p"; done; true"#,
            &[],
        )
        .map_err(|e| format!("the box's workspaces could not be read: {e}"))?;
        Ok(out
            .lines()
            .filter_map(|l| l.split_once('\t'))
            .map(|(n, p)| (n.to_string(), PathBuf::from(p)))
            .collect())
    }

    fn admit(&mut self) -> Result<(), String> {
        bash_in(
            READ_SECS,
            None,
            &[],
            r#". "$1/lib/budget.sh" || exit 3; budget_admit reviewer"#,
            &[],
        )
        .map(|_| ())
    }

    fn launch(&mut self, l: &JobLaunch) -> Result<(), String> {
        let (ws, dir) = (l.ws.display().to_string(), l.dir.display().to_string());
        let (secs, pr) = (LAUNCH_SECS.to_string(), l.pr.to_string());
        bash_in(
            READ_SECS,
            Some(&l.ws),
            &[],
            r#". "$1/lib/pipeline.sh" || exit 3; pipeline_detach "${@:2}""#,
            &[
                &l.unit,
                &dir,
                &ws,
                "shared",
                &secs,
                &l.product,
                &l.name,
                &l.repo,
                &pr,
                l.focus.as_deref().unwrap_or(""),
            ],
        )
        .map(|_| ())
    }

    fn memory(&mut self, ws: &Path, name: &str, product: &str) -> Result<(), String> {
        let f = crate::jobs::memory_file(ws, name, product);
        bash_in(
            READ_SECS,
            Some(ws),
            &[],
            r#". "$1/lib/run.sh" || exit 3; _run_shared_memory "$2" "$3" "$4""#,
            &[&f.display().to_string(), name, product],
        )
        .map(|_| ())
    }

    fn left(&mut self) -> Duration {
        self.until.map_or(Duration::MAX, |u| {
            u.saturating_duration_since(Instant::now())
        })
    }
}
