//! THE BOX CONFIG, read from Rust: `${CEL_CONFIG_FILE:-${XDG_DATA_HOME:-~/.local/share}/cel/config.yaml}`,
//! the file lib/config.sh writes (`cel_config_get <section> <key>`): two
//! levels deep, a `section:` line at column 0, then indented `key: value`
//! scalars. Read-only here; nothing in Rust writes it.
//!
//! A missing file, section or key is `None` (the caller has its default). A
//! file that exists but cannot be read is an error, so a setting that guards
//! spend can fail closed.

use std::path::PathBuf;

use crate::{Error, Result};

pub fn path() -> PathBuf {
    if let Some(f) = std::env::var_os("CEL_CONFIG_FILE").filter(|v| !v.is_empty()) {
        return PathBuf::from(f);
    }
    crate::paths::data_home().join("cel/config.yaml")
}

/// The scalar at `section.key`, unquoted and with any trailing `# comment`
/// removed; None when the file, the section or the key is absent.
pub fn get(section: &str, key: &str) -> Result<Option<String>> {
    let p = path();
    let text = match std::fs::read_to_string(&p) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(Error(format!("cannot read {}: {e}", p.display()))),
    };
    Ok(lookup(&text, section, key))
}

/// https with a host, or plain http to this machine's loopback (a local test
/// server): a key or token is never sent in clear over a network.
pub fn secure_url(u: &str) -> bool {
    match url_host(u) {
        None => false,
        Some(h) if u.starts_with("http://") => {
            matches!(h.as_str(), "127.0.0.1" | "localhost" | "::1")
        }
        Some(_) => u.starts_with("https://"),
    }
}

/// The host of an http(s) URL, lowercased, without port; None if it has
/// none, or when its authority carries user information (`user@host`): curl
/// would go to the host after the `@`, so `http://127.0.0.1@evil.example/`
/// is never taken for loopback.
pub fn url_host(u: &str) -> Option<String> {
    let rest = u
        .strip_prefix("https://")
        .or_else(|| u.strip_prefix("http://"))?;
    let auth = rest.split(['/', '?', '#']).next()?;
    if auth.contains('@') {
        return None;
    }
    let host = if let Some(v6) = auth.strip_prefix('[') {
        v6.split(']').next()?
    } else {
        auth.split(':').next()?
    };
    (!host.is_empty()).then(|| host.to_ascii_lowercase())
}

fn lookup(text: &str, section: &str, key: &str) -> Option<String> {
    let mut inside = false;
    for line in text.lines() {
        if line.trim().is_empty() || line.trim_start().starts_with('#') {
            continue;
        }
        if !line.starts_with([' ', '\t']) {
            inside = line.split(" #").next().unwrap_or("").trim_end() == format!("{section}:");
            continue;
        }
        if !inside {
            continue;
        }
        let Some((k, v)) = line.trim().split_once(':') else {
            continue;
        };
        if k.trim() != key {
            continue;
        }
        let v = v.trim();
        let v = if let Some(q) = v.strip_prefix('"').and_then(|r| r.split_once('"')) {
            q.0
        } else if let Some(q) = v.strip_prefix('\'').and_then(|r| r.split_once('\'')) {
            q.0
        } else {
            v.split(" #").next().unwrap_or("").trim()
        };
        if v.is_empty() || v == "null" || v == "~" {
            return None;
        }
        return Some(v.to_string());
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_two_levels() {
        let t = "classifier:\n  key: abc\nsandbox:\n  monthly_ceiling_usd: 150 # owner\n  region: \"eu\"\nupdate:\n  channel: main\n";
        assert_eq!(
            lookup(t, "sandbox", "monthly_ceiling_usd").as_deref(),
            Some("150")
        );
        assert_eq!(lookup(t, "sandbox", "region").as_deref(), Some("eu"));
        assert_eq!(lookup(t, "update", "channel").as_deref(), Some("main"));
        assert_eq!(lookup(t, "sandbox", "channel"), None);
        assert_eq!(lookup(t, "nope", "key"), None);
        assert_eq!(lookup("sandbox:\n  x: null\n", "sandbox", "x"), None);
    }

    /// curl goes to the host after `@`: such a URL is never loopback, so
    /// never allowed over plain http.
    #[test]
    fn user_information_never_makes_a_url_loopback() {
        assert!(secure_url("http://127.0.0.1:8080/api"));
        assert!(secure_url("https://api.daytona.com"));
        assert!(!secure_url(concat!(
            "http://127.0.0.1:x",
            "@evil.example/api"
        )));
        assert!(!secure_url("http://localhost@evil.example"));
        assert!(!secure_url("http://evil.example"));
        assert_eq!(url_host(concat!("https://u:p", "@api.daytona.com/x")), None);
    }
}
