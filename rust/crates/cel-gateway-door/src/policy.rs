//! The door's policy: which door token belongs to which workspace, and the pool
//! that workspace's agents bill. Written by cel (`<state>/door/policy.json`,
//! 0600) and read at every request, so a save or an apply takes effect at the
//! next request and a revoked token stops working at once. It holds the SHA-256
//! of each token, never the token.

use cel_sandbox::util::sha256_hex;
use hyper::StatusCode;
use serde::de::{IgnoredAny, MapAccess, Visitor};
use serde::Deserializer as _;
use serde_json::Value;
use std::collections::HashMap;
use std::fmt;

/// The policy file's schema, checked on every read.
pub const SCHEMA: u64 = 1;

/// Who a door token speaks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Caller {
    /// The workspace name (`-` for core, which belongs to no workspace).
    pub workspace: String,
    /// The pool this workspace's agents bill (gateway.workspace_pools). None for
    /// an unmapped workspace and core: they are not fenced to a pool.
    pub pool: Option<String>,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Policy {
    /// The configured pool names, as cel writes them.
    pub pools: Vec<String>,
    /// Caller by the SHA-256 (lowercase hex) of its door token.
    callers: HashMap<String, Caller>,
}

impl Policy {
    /// The policy file's text, checked: a wrong schema, or a row that is not
    /// shaped as cel writes it, is an error and the door refuses everything.
    pub fn parse(text: &str) -> Result<Policy, String> {
        let v: Value =
            serde_json::from_str(text).map_err(|e| format!("the policy is not JSON: {e}"))?;
        if v["schema"].as_u64() != Some(SCHEMA) {
            return Err(format!("the policy's schema is not {SCHEMA}"));
        }
        let pools = v["pools"]
            .as_array()
            .ok_or("the policy's pools is not a list")?
            .iter()
            .map(|p| {
                p.as_str()
                    .map(str::to_string)
                    .ok_or("a pool name in the policy is not a string")
            })
            .collect::<Result<Vec<_>, _>>()
            .map_err(str::to_string)?;
        let mut callers = HashMap::new();
        for row in v["callers"]
            .as_array()
            .ok_or("the policy's callers is not a list")?
        {
            let sha = row["sha256"]
                .as_str()
                .ok_or("a caller in the policy has no sha256")?;
            let workspace = row["workspace"]
                .as_str()
                .ok_or("a caller in the policy has no workspace")?;
            let pool = match &row["pool"] {
                Value::Null => None,
                Value::String(p) => Some(p.clone()),
                _ => return Err("a caller's pool in the policy is neither a name nor null".into()),
            };
            callers.insert(
                sha.to_string(),
                Caller {
                    workspace: workspace.to_string(),
                    pool,
                },
            );
        }
        Ok(Policy { pools, callers })
    }

    /// The caller a door token speaks for; None for any other bearer, the
    /// gateway key included.
    pub fn caller_for(&self, token: &str) -> Option<&Caller> {
        self.callers.get(&sha256_hex(token.as_bytes()))
    }
}

/// A request the door will not send to the gateway.
#[derive(Debug, PartialEq, Eq)]
pub struct Refusal {
    pub status: StatusCode,
    /// The error type of the response (`permission_error`, ...).
    pub kind: &'static str,
    /// A short code of the refusal (`pool_mismatch`, `pool_required`, `bad_body`).
    pub code: &'static str,
    pub message: String,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Verdict {
    /// Send the body to the gateway as it is. `pool` is the configured pool the
    /// model names, if any: a 429 for it is rewritten to name that pool.
    Forward {
        pool: Option<String>,
    },
    Refuse(Refusal),
}

/// Judges one model request body for `caller`.
pub fn judge(policy: &Policy, caller: &Caller, body: &[u8]) -> Verdict {
    match models_named(body) {
        Err(why) => refuse(
            StatusCode::BAD_REQUEST,
            "invalid_request_error",
            "bad_body",
            why,
        ),
        Ok(None) => Verdict::Forward { pool: None },
        Ok(Some(model)) => judge_model(policy, caller, &model),
    }
}

fn judge_model(policy: &Policy, caller: &Caller, model: &str) -> Verdict {
    if let Some((prefix, _)) = model.split_once('/') {
        if policy.pools.iter().any(|p| p == prefix) {
            return match &caller.pool {
                Some(pool) if pool != prefix => Verdict::Refuse(Refusal {
                    status: StatusCode::FORBIDDEN,
                    kind: "permission_error",
                    code: "pool_mismatch",
                    message: format!(
                        "{}'s agents bill pool {pool}; this request names {model}",
                        caller.workspace
                    ),
                }),
                _ => Verdict::Forward {
                    pool: Some(prefix.to_string()),
                },
            };
        }
        // A prefix that names no configured pool: the gateway judges it.
        return Verdict::Forward { pool: None };
    }
    // A bare claude id names no pool, and once pools are applied the gateway
    // refuses it too (force-model-prefix); the door says so by name.
    if model.starts_with("claude-") {
        return refuse(
            StatusCode::BAD_REQUEST,
            "invalid_request_error",
            "pool_required",
            format!(
                "{model} names no pool: launch through a profile with pool: (pools here: {})",
                policy.pools.join(", ")
            ),
        );
    }
    Verdict::Forward { pool: None }
}

fn refuse(
    status: StatusCode,
    kind: &'static str,
    code: &'static str,
    message: impl Into<String>,
) -> Verdict {
    Verdict::Refuse(Refusal {
        status,
        kind,
        code,
        message: message.into(),
    })
}

/// The model a body names, read the way the gateway reads it: every top-level
/// `model` key is collected, because a body with two of them is judged on
/// neither (the gateway and this check could pick different ones). A key
/// spelled with escapes is the same key. Non-string and non-object bodies are
/// refused; no model at all is None.
fn models_named(body: &[u8]) -> Result<Option<String>, &'static str> {
    const NOT_OBJECT: &str = "the request body is not a JSON object";
    let mut de = serde_json::Deserializer::from_slice(body);
    let found = de.deserialize_map(ModelKeys).map_err(|_| NOT_OBJECT)?;
    de.end().map_err(|_| NOT_OBJECT)?;
    match found.as_slice() {
        [] => Ok(None),
        [Value::String(model)] => Ok(Some(model.clone())),
        [_] => Err("the request's model is not a string"),
        _ => Err("the request body names more than one model"),
    }
}

/// Collects the value of every top-level `model` key and skips the rest
/// without building them.
struct ModelKeys;

impl<'de> Visitor<'de> for ModelKeys {
    type Value = Vec<Value>;

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("a JSON object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Vec<Value>, A::Error> {
        let mut found = Vec::new();
        while let Some(key) = map.next_key::<String>()? {
            if key == "model" {
                found.push(map.next_value::<Value>()?);
            } else {
                map.next_value::<IgnoredAny>()?;
            }
        }
        Ok(found)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const WORK: &str = "door-token-work";
    const PERSONAL: &str = "door-token-personal";
    const CORE: &str = "door-token-core";

    fn policy() -> Policy {
        let text = serde_json::json!({
            "schema": SCHEMA,
            "pools": ["personal", "work"],
            "callers": [
                {"sha256": sha256_hex(WORK.as_bytes()), "workspace": "acme", "pool": "work"},
                {"sha256": sha256_hex(PERSONAL.as_bytes()), "workspace": "blue", "pool": "personal"},
                {"sha256": sha256_hex(CORE.as_bytes()), "workspace": "-", "pool": null},
            ],
        });
        Policy::parse(&text.to_string()).expect("the fixture policy parses")
    }

    fn caller(token: &str) -> Caller {
        policy()
            .caller_for(token)
            .expect("the fixture token is in the policy")
            .clone()
    }

    fn judged(token: &str, body: &str) -> Verdict {
        judge(&policy(), &caller(token), body.as_bytes())
    }

    fn refused(v: Verdict) -> Refusal {
        match v {
            Verdict::Refuse(r) => r,
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    fn forwarded(v: Verdict) -> Option<String> {
        match v {
            Verdict::Forward { pool } => pool,
            other => panic!("expected the body forwarded, got {other:?}"),
        }
    }

    #[test]
    fn a_caller_is_served_its_own_pool() {
        let pool = forwarded(judged(WORK, r#"{"model":"work/claude-opus-5-5"}"#));
        assert_eq!(pool.as_deref(), Some("work"));
    }

    #[test]
    fn a_caller_on_one_pool_is_refused_a_request_naming_another_and_the_message_names_both() {
        let r = refused(judged(WORK, r#"{"model":"personal/claude-opus-5-5"}"#));
        assert_eq!(r.status, StatusCode::FORBIDDEN);
        assert_eq!(r.code, "pool_mismatch");
        assert_eq!(
            r.message,
            "acme's agents bill pool work; this request names personal/claude-opus-5-5"
        );
    }

    #[test]
    fn the_other_direction_is_refused_too() {
        let r = refused(judged(PERSONAL, r#"{"model":"work/claude-sonnet-5-5"}"#));
        assert_eq!(r.code, "pool_mismatch");
        assert!(
            r.message.contains("blue's agents bill pool personal"),
            "{}",
            r.message
        );
    }

    #[test]
    fn a_bare_claude_id_is_pool_required_for_every_caller() {
        for token in [WORK, PERSONAL, CORE] {
            let r = refused(judged(token, r#"{"model":"claude-opus-5-5"}"#));
            assert_eq!(r.status, StatusCode::BAD_REQUEST);
            assert_eq!(r.code, "pool_required");
            assert_eq!(
                r.message,
                "claude-opus-5-5 names no pool: launch through a profile with pool: (pools here: personal, work)"
            );
        }
    }

    #[test]
    fn a_bare_codex_id_passes_for_a_pooled_caller() {
        assert_eq!(forwarded(judged(WORK, r#"{"model":"gpt-5.5"}"#)), None);
    }

    #[test]
    fn an_unmapped_caller_is_not_fenced_to_a_pool() {
        assert_eq!(
            forwarded(judged(CORE, r#"{"model":"personal/claude-opus-5-5"}"#)).as_deref(),
            Some("personal")
        );
        assert_eq!(
            forwarded(judged(CORE, r#"{"model":"work/claude-opus-5-5"}"#)).as_deref(),
            Some("work")
        );
    }

    #[test]
    fn a_prefix_naming_no_configured_pool_is_left_to_the_gateway() {
        assert_eq!(
            forwarded(judged(WORK, r#"{"model":"omp/claude-opus-5-5"}"#)),
            None
        );
    }

    #[test]
    fn a_body_with_no_model_is_forwarded_for_the_gateway_to_answer() {
        assert_eq!(forwarded(judged(WORK, r#"{"max_tokens":5}"#)), None);
    }

    #[test]
    fn two_model_keys_are_refused_however_one_of_them_is_spelled() {
        let r = refused(judged(
            WORK,
            r#"{"mod\u0065l":"personal/claude-opus-5-5","model":"work/claude-opus-5-5"}"#,
        ));
        assert_eq!(r.code, "bad_body");
        assert_eq!(r.message, "the request body names more than one model");
        let r = refused(judged(WORK, r#"{"model":"personal/x","model":"work/x"}"#));
        assert_eq!(r.code, "bad_body");
    }

    #[test]
    fn a_body_that_is_not_a_json_object_is_refused() {
        assert_eq!(refused(judged(WORK, "not json")).code, "bad_body");
        assert_eq!(
            refused(judged(WORK, r#"["work/claude-opus-5-5"]"#)).code,
            "bad_body"
        );
        assert_eq!(
            refused(judged(WORK, r#"{"model":"work/x"} trailing"#)).code,
            "bad_body"
        );
    }

    #[test]
    fn a_model_that_is_not_a_string_is_refused() {
        let r = refused(judged(WORK, r#"{"model":["work/claude-opus-5-5"]}"#));
        assert_eq!(r.code, "bad_body");
        assert_eq!(r.message, "the request's model is not a string");
    }

    #[test]
    fn an_unknown_token_has_no_caller_and_neither_has_the_gateway_key() {
        let p = policy();
        assert!(p.caller_for("not-a-door-token").is_none());
        assert!(p.caller_for("gw-api-key-the-gateway-holds").is_none());
        assert_eq!(
            p.caller_for(WORK).map(|c| c.workspace.as_str()),
            Some("acme")
        );
    }

    #[test]
    fn a_policy_of_another_schema_is_refused() {
        let text = serde_json::json!({"schema": 2, "pools": [], "callers": []}).to_string();
        assert!(Policy::parse(&text).is_err());
    }
}
