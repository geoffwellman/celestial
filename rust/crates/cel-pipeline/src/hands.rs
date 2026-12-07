//! The run engine's hands on this host ([`crate::steps::Hands`]), through
//! cel's own commands and `lib/pipeline.sh`: an agent started by `cel agent
//! start`, mail by `cel inbox send`, a command detached from the steward's
//! tick, a PR's files from its forge, a sandbox's spend from `cel sandbox
//! cost`. Nothing here is a launcher of its own.

use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::load::bash_in;
use crate::steps::{Hands, Launch, Place, Spawn, Spent};

/// The hands of the workspace at `ws`. Make one per tick: the mailbox's
/// handovers are read on the first [`Hands::handover`] and kept.
pub struct Host {
    ws: PathBuf,
    handovers: Option<Vec<(String, String, String)>>,
}

impl Host {
    pub fn new(ws: &Path) -> Host {
        Host {
            ws: ws.to_path_buf(),
            handovers: None,
        }
    }

    /// `lib/pipeline.sh`'s function `f`, with `args`, in the workspace.
    fn lib(&self, f: &str, args: &[&str]) -> Result<String, String> {
        let script = format!(r#". "$1/lib/pipeline.sh" || exit 3; {f} "${{@:2}}""#);
        bash_in(Some(&self.ws), &[], &script, args)
    }
}

impl Hands for Host {
    fn launch(&mut self, l: &Launch) -> Result<(), String> {
        let ws = self.ws.display().to_string();
        self.lib(
            "pipeline_launch",
            &[
                &ws,
                &l.product,
                &l.lane,
                l.profile.as_deref().unwrap_or(""),
                l.sandbox.as_deref().unwrap_or(""),
            ],
        )
        .map(|_| ())
    }

    fn mail(&mut self, to: &str, text: &str) -> Result<(), String> {
        bash_in(
            Some(&self.ws),
            &[],
            r#"exec "$1/bin/cel" inbox send "$2" "$3" --from steward"#,
            &[to, text],
        )
        .map(|_| ())
    }

    fn handover(&mut self, fp: &str, from: &str) -> Result<Option<String>, String> {
        if self.handovers.is_none() {
            let out = self.lib("pipeline_handovers", &[])?;
            let mut all = Vec::new();
            for l in out.lines().filter(|l| !l.trim().is_empty()) {
                let v: Value = serde_json::from_str(l)
                    .map_err(|e| format!("a handover in the mailbox does not parse: {e}"))?;
                let s = |k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_string();
                all.push((s("fp"), s("from"), s("message")));
            }
            self.handovers = Some(all);
        }
        Ok(self
            .handovers
            .iter()
            .flatten()
            .find(|(f, by, _)| f == fp && by == from)
            .map(|(_, _, m)| m.clone()))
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
            } => {
                args.push("dispatch".into());
                args.push(provider.clone());
                args.push(s.product.clone());
                args.push(format!("{max_usd:.6}"));
                args.push(git_ref.clone().unwrap_or_default());
                args.push(s.cmd.clone());
                args.extend(env.iter().map(|(k, v)| format!("{k}={v}")));
            }
        }
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        self.lib("pipeline_detach", &args).map(|_| ())
    }

    fn touches(&mut self, pr: &str, globs: &[String]) -> Result<Option<(String, String)>, String> {
        let ws = self.ws.display().to_string();
        let mut args: Vec<&str> = vec![&ws, pr];
        args.extend(globs.iter().map(String::as_str));
        let out = self.lib("pipeline_touches", &args)?;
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
        let out = self.lib("pipeline_spent", &[how, who])?;
        out.trim()
            .parse()
            .map_err(|_| format!("cel sandbox cost said \"{}\", not a number", out.trim()))
    }
}
