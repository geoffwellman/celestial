//! The run engine's cards through `cel decide` (lib/decide.sh): filed with
//! `cel decide ask`, every card field filled, as the product's agent; read
//! back from the workspace's mailbox, as the risk checkpoint reads its
//! labelling cards (lib/checkpoint.sh).

use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::engine::{Answer, CardAsk, Cards};
use crate::load::bash_in;

/// The cards of the workspace at `ws`.
pub struct Decide {
    ws: PathBuf,
}

impl Decide {
    pub fn new(ws: &Path) -> Decide {
        Decide {
            ws: ws.to_path_buf(),
        }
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
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        // the workspace is the one this folder names; the id is its last line
        let out = bash_in(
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
        let out = bash_in(
            Some(&self.ws),
            &[],
            r#". "$1/lib/decide.sh" || exit 3
ws="$(_inbox_ws_here "")" || { echo "this folder names no workspace"; exit 1; }
f="$(_inbox_file "$ws")"
[ -f "$f" ] || exit 0
jq -cR --arg id "$2" 'fromjson? | select(.kind == "resolution" and .ref == $id)' "$f" | tail -n 1"#,
            &[id],
        )?;
        let out = out.trim();
        if out.is_empty() {
            return Ok(Answer::Open);
        }
        let v: Value = serde_json::from_str(out)
            .map_err(|e| format!("card {id}'s resolution does not parse: {e}"))?;
        let s = |k: &str| v.get(k).and_then(Value::as_str).map(String::from);
        Ok(match s("answer") {
            Some(a) => Answer::Chose(a),
            None => Answer::Closed(
                s("dropped")
                    .or_else(|| s("withdrawn"))
                    .or_else(|| s("message"))
                    .unwrap_or_else(|| "closed".into()),
            ),
        })
    }
}
