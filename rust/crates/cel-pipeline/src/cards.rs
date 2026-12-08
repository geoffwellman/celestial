//! The run engine's cards through `cel decide` (lib/decide.sh): filed with
//! `cel decide ask`, every card field filled, as the product's agent; read
//! back from the workspace's mailbox, as the risk checkpoint reads its
//! labelling cards (lib/checkpoint.sh) - once per tick, however many runs
//! wait on cards - with how each was answered (its `via`).

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::engine::{Answer, CardAsk, Cards};
use crate::load::{bash_in, READ_SECS};

/// The cards of the workspace at `ws`. Make one per tick: the mailbox's
/// resolutions are read on the first [`Cards::answer`] and kept.
pub struct Decide {
    ws: PathBuf,
    resolutions: Option<HashMap<String, Value>>,
}

impl Decide {
    pub fn new(ws: &Path) -> Decide {
        Decide {
            ws: ws.to_path_buf(),
            resolutions: None,
        }
    }

    /// Every card's latest resolution in the workspace's mailbox, by the
    /// card's id.
    fn resolutions(&mut self) -> Result<&HashMap<String, Value>, String> {
        if self.resolutions.is_none() {
            let out = bash_in(
                READ_SECS,
                Some(&self.ws),
                &[],
                r#". "$1/lib/decide.sh" || exit 3
ws="$(_inbox_ws_here "")" || { echo "this folder names no workspace"; exit 1; }
f="$(_inbox_file "$ws")"
[ -f "$f" ] || exit 0
jq -cR 'fromjson? | select(.kind == "resolution" and (.ref | type) == "string")' "$f""#,
                &[],
            )?;
            let mut all = HashMap::new();
            for l in out.lines().filter(|l| !l.trim().is_empty()) {
                let v: Value = serde_json::from_str(l)
                    .map_err(|e| format!("a resolution in the mailbox does not parse: {e}"))?;
                if let Some(r) = v.get("ref").and_then(Value::as_str) {
                    all.insert(r.to_string(), v);
                }
            }
            self.resolutions = Some(all);
        }
        Ok(self.resolutions.get_or_insert_with(HashMap::new))
    }
}

impl Cards for Decide {
    fn ask(&mut self, c: &CardAsk) -> Result<String, String> {
        let context = c.context();
        let mut args: Vec<String> = [
            "--title",
            &c.title,
            "--happened",
            &c.happened,
            "--choice",
            &c.choice,
            "--if-ignored",
            &c.if_ignored,
            "--group-key",
            &c.group_key,
            "--context",
            &context,
        ]
        .iter()
        .map(|s| (*s).to_string())
        .collect();
        for (n, (name, effect)) in c.options.iter().enumerate() {
            args.push("--option".into());
            args.push(name.clone());
            args.push("--effect".into());
            args.push(format!("{}::{effect}", n + 1));
        }
        if let Some(n) = c
            .recommend
            .as_ref()
            .and_then(|r| c.options.iter().position(|(name, _)| name == r))
        {
            args.push("--recommend".into());
            args.push((n + 1).to_string());
        }
        if c.urgent {
            args.push("--urgent".into());
        }
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        // the workspace is the one this folder names; the id is its last line
        let out = bash_in(
            READ_SECS,
            Some(&self.ws),
            &[("CEL_INBOX_ME", &c.asker)],
            r#"exec "$1/bin/cel" decide ask "${@:2}""#,
            &args,
        )?;
        out.lines()
            .last()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .map(String::from)
            .ok_or_else(|| "cel decide ask said no id".to_string())
    }

    fn answer(&mut self, id: &str) -> Result<Answer, String> {
        let Some(v) = self.resolutions()?.get(id) else {
            return Ok(Answer::Open);
        };
        let s = |k: &str| v.get(k).and_then(Value::as_str).map(String::from);
        let via = s("via");
        Ok(match s("answer") {
            Some(answer) => Answer::Chose { answer, via },
            None => Answer::Closed {
                why: s("dropped")
                    .or_else(|| s("withdrawn"))
                    .or_else(|| s("message"))
                    .unwrap_or_else(|| "closed".into()),
                via,
            },
        })
    }

    fn tell(&mut self, to: &str, text: &str) -> Result<(), String> {
        bash_in(
            READ_SECS,
            Some(&self.ws),
            &[],
            r#"exec "$1/bin/cel" inbox send "$2" "$3" --from steward"#,
            &[to, text],
        )
        .map(|_| ())
    }
}
