//! The follow-main observer: retention facts from the producer's published,
//! issuer-bound manifest, checked against linked-worktree Git metadata read
//! through bounded owned reads. Status only; never a cleanup grant.

use crate::controller::{Controller, Obj};
use crate::files::{self, display, normalize};
use crate::{isotime, pyjson};
use serde_json::{json, Value};
use std::collections::HashSet;

const MANIFEST: &str = ".cache/slot-builder-iso/follow-main-manifest.json";
const REQUIRED: [&str; 7] = [
    "version",
    "issuer",
    "generated_at",
    "live",
    "rollback",
    "base",
    "worktree_candidates",
];

pub fn facts(c: &Controller) -> Obj {
    let mut fact = json!({"source": display(&c.home.join(MANIFEST)), "authorization": "none",
        "source_controlled_deletion_disabled": true,
        "scope": "observed retention facts only; candidates are not closure or a cleanup grant"});
    if !c.config.contains_key("follow_main_issuer") {
        fact["status"] = json!("missing-adapter");
        fact["blocker"] = json!("follow-main issuer not configured; no retention facts trusted");
    } else {
        match observe(c) {
            Ok(observed) => {
                if let Some(f) = fact.as_object_mut() {
                    f.extend(observed);
                }
            }
            Err(blocker) => {
                fact["status"] = json!("blocked");
                fact["blocker"] = json!(blocker);
            }
        }
    }
    fact.as_object().cloned().unwrap_or_default()
}

fn hex(s: &str, lengths: &[usize]) -> bool {
    lengths.contains(&s.len()) && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// Python's `str.strip()` on decoded metadata.
fn text(data: Vec<u8>) -> Result<String, String> {
    String::from_utf8(data)
        .map(|s| s.trim().to_owned())
        .map_err(|e| format!("'utf-8' codec can't decode bytes: {e}"))
}

struct Observer<'a> {
    c: &'a Controller,
    home: String,
    parent: String,
}

impl Observer<'_> {
    /// A direct `~/code/slot-studio-wt/local-<hex>` path -> its hex suffix.
    fn worktree(&self, value: &Value) -> Result<String, String> {
        let Some(value) = value.as_str() else {
            return Err("unexpected follow-main worktree parent".into());
        };
        if normalize(value) != value || files::parent(value) != self.parent {
            return Err("unexpected follow-main worktree parent".into());
        }
        match files::name(value).strip_prefix("local-") {
            Some(suffix) if hex(suffix, &[12, 40]) => Ok(suffix.to_owned()),
            _ => Err("invalid follow-main worktree head name".into()),
        }
    }

    fn below_home<'s>(&self, path: &'s str) -> &'s str {
        path.strip_prefix(&self.home)
            .and_then(|r| r.strip_prefix('/'))
            .unwrap_or(path)
    }

    /// Small read-only linked-worktree metadata, never Git execution.
    fn detached_head(&self, value: &Value) -> Result<String, String> {
        if self.c.sys.mono() >= self.c.deadline {
            return Err("follow-main metadata observation deadline exhausted".into());
        }
        let suffix = self.worktree(value)?;
        let worktree = value.as_str().unwrap_or("");
        let pointer = text(files::owned_read(
            self.c.sys.as_ref(),
            &self.c.home,
            &format!("{}/.git", self.below_home(worktree)),
            4096,
            true,
        )?)?;
        let metadata = format!("{}/code/slot-studio/.git/worktrees", self.home);
        let gitdir = pointer.strip_prefix("gitdir: ");
        let valid = gitdir.is_some_and(|g| {
            g.starts_with('/') && normalize(g) == g && files::parent(g) == metadata
        });
        let Some(gitdir) = gitdir.filter(|_| valid) else {
            return Err("unexpected follow-main Git metadata location".into());
        };
        let head = text(files::owned_read(
            self.c.sys.as_ref(),
            &self.c.home,
            &format!("{}/HEAD", self.below_home(gitdir)),
            128,
            true,
        )?)?;
        if !hex(&head, &[40]) || !head.starts_with(&suffix) {
            return Err("follow-main detached HEAD does not match worktree name".into());
        }
        Ok(head)
    }
}

fn observe(c: &Controller) -> Result<Obj, String> {
    let home = normalize(&display(&c.home));
    let o = Observer {
        c,
        parent: format!("{home}/code/slot-studio-wt"),
        home,
    };
    let data = pyjson::loads_unique(&files::owned_read(
        c.sys.as_ref(),
        &c.home,
        MANIFEST,
        65536,
        false,
    )?)?;
    let Some(map) = data.as_object() else {
        return Err("unknown follow-main manifest schema".into());
    };
    let extra_ok = ["retired_this_pass", "tracing_policy"];
    if !REQUIRED.iter().all(|k| map.contains_key(*k))
        || map
            .keys()
            .any(|k| !REQUIRED.contains(&k.as_str()) && !extra_ok.contains(&k.as_str()))
    {
        return Err("unknown follow-main manifest schema".into());
    }
    if !pyjson::is_int(map.get("version"), 1)
        || map.get("issuer") != c.config.get("follow_main_issuer")
    {
        return Err("unknown follow-main version or issuer".into());
    }
    if map
        .get("retired_this_pass")
        .is_some_and(|r| r != &json!([]))
    {
        return Err("follow-main producer must publish nondeleting status".into());
    }
    let stamp = match map.get("generated_at") {
        Some(Value::String(s)) if utc_stamp(s) => s.clone(),
        _ => return Err("follow-main timestamp must be UTC".into()),
    };
    let generated = isotime::parse(&stamp.replace('Z', "+00:00"))?.unwrap_or(0.0);
    let age = c.sys.wall() - generated;
    if !(-60.0..=600.0).contains(&age) {
        return Err("follow-main manifest stale or future dated".into());
    }
    let mut paths: HashSet<String> = HashSet::new();
    let mut retained: Vec<String> = Vec::new();
    for name in ["live", "rollback"] {
        let row = &map[name];
        if name == "rollback" && row.is_null() {
            continue;
        }
        let keys_ok = row
            .as_object()
            .is_some_and(|r| r.len() == 2 && r.contains_key("worktree") && r.contains_key("image"));
        if !keys_ok {
            return Err("invalid follow-main retention ref".into());
        }
        let suffix = o.worktree(&row["worktree"])?;
        if row["image"] != json!(format!("slot-studio-local/media-executor:{suffix}")) {
            return Err("follow-main image does not match worktree head".into());
        }
        if retained
            .iter()
            .any(|old| suffix.starts_with(old.as_str()) || old.starts_with(&suffix))
        {
            return Err("duplicate follow-main retention ref".into());
        }
        paths.insert(row["worktree"].as_str().unwrap_or("").to_owned());
        retained.push(suffix);
    }
    let base = &map["base"];
    if base != &json!({"image": "slot-studio-media-executor-base:local", "label": "cel.keep=true"})
    {
        return Err("invalid follow-main base retention ref".into());
    }
    let candidates = match map.get("worktree_candidates") {
        Some(Value::Array(a)) if a.len() <= 256 => a,
        _ => return Err("invalid or oversized follow-main candidate list".into()),
    };
    let mut heads: HashSet<String> = HashSet::new();
    for row in candidates {
        let keys_ok = row
            .as_object()
            .is_some_and(|r| r.len() == 2 && r.contains_key("path") && r.contains_key("head"));
        if !keys_ok {
            return Err("invalid follow-main candidate".into());
        }
        let suffix = o.worktree(&row["path"])?;
        let head = match row["head"].as_str() {
            Some(h) if hex(h, &[40]) && h.starts_with(&suffix) => h.to_owned(),
            _ => return Err("invalid follow-main candidate head".into()),
        };
        let path = row["path"].as_str().unwrap_or("").to_owned();
        if paths.contains(&path)
            || heads.contains(&head)
            || retained.iter().any(|old| head.starts_with(old.as_str()))
        {
            return Err("duplicate or retained follow-main candidate".into());
        }
        paths.insert(path);
        heads.insert(head.clone());
        if o.detached_head(&row["path"])? != head {
            return Err("follow-main candidate HEAD metadata mismatch".into());
        }
    }
    let policy = map.get("tracing_policy");
    if let Some(policy) = policy {
        let valid = policy.as_object().is_some_and(|p| {
            p.len() == 3
                && ["disabled", "enabled", "unknown"]
                    .iter()
                    .any(|m| p.get("mode") == Some(&json!(m)))
                && ["rejected", "allowed", "unknown"]
                    .iter()
                    .any(|m| p.get("uncapped_opt_in") == Some(&json!(m)))
                && p.get("source_sha")
                    .and_then(Value::as_str)
                    .is_some_and(|s| hex(s, &[40]))
        });
        if !valid {
            return Err("invalid follow-main tracing policy metadata".into());
        }
        if Value::String(o.detached_head(&map["live"]["worktree"])?) != policy["source_sha"] {
            return Err(
                "follow-main tracing policy source does not match live detached HEAD".into(),
            );
        }
    }
    let mut out = json!({"status": "observed", "live": map["live"], "rollback": map["rollback"],
        "base": base, "candidate_count": candidates.len(), "generated_at": stamp,
        "publication_age_seconds": age as i64});
    if let Some(policy) = policy {
        out["tracing_policy"] = policy.clone();
    }
    Ok(out.as_object().cloned().unwrap_or_default())
}

/// `\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|\+00:00)`, whole.
fn utc_stamp(s: &str) -> bool {
    let b = s.as_bytes();
    let digits =
        |r: std::ops::Range<usize>| b.get(r).is_some_and(|d| d.iter().all(u8::is_ascii_digit));
    if b.len() < 19
        || !digits(0..4)
        || b[4] != b'-'
        || !digits(5..7)
        || b[7] != b'-'
        || !digits(8..10)
        || b[10] != b'T'
        || !digits(11..13)
        || b[13] != b':'
        || !digits(14..16)
        || b[16] != b':'
        || !digits(17..19)
    {
        return false;
    }
    let mut rest = &s[19..];
    if let Some(frac) = rest.strip_prefix('.') {
        let n = frac.bytes().take_while(u8::is_ascii_digit).count();
        if !(1..=6).contains(&n) {
            return false;
        }
        rest = &frac[n..];
    }
    rest == "Z" || rest == "+00:00"
}
