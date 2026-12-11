//! The bodies the door answers with: a refusal in the shape of the API the
//! caller speaks (Anthropic for `/v1/messages`, OpenAI for the rest), and a
//! full pool's 429 with its text made to name the pool.

use serde_json::{json, Value};

/// An error body in the caller's API shape.
pub fn error_body(path: &str, kind: &str, code: &str, message: &str) -> String {
    if path.starts_with("/v1/messages") {
        json!({"type": "error", "error": {"type": kind, "message": message}}).to_string()
    } else {
        json!({"error": {"message": message, "type": kind, "code": code}}).to_string()
    }
}

/// A reset time in the words a person reads: `2h10m`, `5m`, `45s`.
pub fn reset_text(secs: u64) -> String {
    match secs {
        s if s >= 3600 => format!("{}h{}m", s / 3600, s % 3600 / 60),
        s if s >= 60 => format!("{}m", s / 60),
        s => format!("{s}s"),
    }
}

/// The body of a 429 the gateway answered for a request naming `pool`. The
/// gateway's own `model_cooldown` (every account of the pool cooling down) is
/// named as the pool being full, with its reset; any other 429 names the pool
/// and what the gateway said. Nothing is overflowed and nothing is retried.
pub fn pool_429_body(path: &str, pool: &str, upstream: &[u8]) -> String {
    let up: Value = serde_json::from_slice(upstream).unwrap_or(Value::Null);
    match up["code"].as_str() {
        Some("model_cooldown") => {
            let message = match up["reset_seconds"].as_u64() {
                Some(s) => format!(
                    "pool {pool} is full: every account in it is cooling down (resets in {})",
                    reset_text(s)
                ),
                None => format!("pool {pool} is full: every account in it is cooling down"),
            };
            error_body(path, "rate_limit_error", "pool_full", &message)
        }
        Some(code) => error_body(
            path,
            "rate_limit_error",
            "pool_refused",
            &format!("pool {pool} refused the request (429, {code})"),
        ),
        None => error_body(
            path,
            "rate_limit_error",
            "pool_refused",
            &format!("pool {pool} refused the request (429)"),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_full_pool_429_names_the_pool_and_its_reset_in_the_callers_shape() {
        let up = br#"{"code":"model_cooldown","message":"x","model":"work/claude-opus-5-5","reset_seconds":7800}"#;
        let body: Value = serde_json::from_str(&pool_429_body("/v1/messages", "work", up)).unwrap();
        assert_eq!(body["type"], "error");
        assert_eq!(body["error"]["type"], "rate_limit_error");
        assert_eq!(
            body["error"]["message"],
            "pool work is full: every account in it is cooling down (resets in 2h10m)"
        );
    }

    #[test]
    fn an_openai_shaped_caller_gets_the_openai_error_shape() {
        let up = br#"{"code":"model_cooldown","reset_seconds":300}"#;
        let body: Value =
            serde_json::from_str(&pool_429_body("/v1/chat/completions", "personal", up)).unwrap();
        assert_eq!(body["error"]["code"], "pool_full");
        assert_eq!(
            body["error"]["message"],
            "pool personal is full: every account in it is cooling down (resets in 5m)"
        );
    }

    #[test]
    fn any_other_429_for_a_pool_names_the_pool_and_what_the_gateway_said() {
        let body: Value = serde_json::from_str(&pool_429_body(
            "/v1/messages",
            "work",
            br#"{"code":"rate_limit_error"}"#,
        ))
        .unwrap();
        assert_eq!(
            body["error"]["message"],
            "pool work refused the request (429, rate_limit_error)"
        );
        let body: Value =
            serde_json::from_str(&pool_429_body("/v1/messages", "work", b"<html>")).unwrap();
        assert_eq!(
            body["error"]["message"],
            "pool work refused the request (429)"
        );
    }

    #[test]
    fn resets_read_in_hours_minutes_and_seconds() {
        assert_eq!(reset_text(7800), "2h10m");
        assert_eq!(reset_text(300), "5m");
        assert_eq!(reset_text(45), "45s");
    }
}
