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

/// `sandbox.proxy_public_prefix`: the path the model proxy is published
/// under on the public (funnel) host, default `/cel-proxy`. Always `/x[/y]`
/// with no trailing slash.
pub fn proxy_public_prefix() -> Result<String> {
    let p = get("sandbox", "proxy_public_prefix")?.unwrap_or_else(|| "/cel-proxy".into());
    let p = p.trim_end_matches('/').to_string();
    let ok = p.starts_with('/')
        && p.len() > 1
        && p.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_' | b'.'))
        && !p.split('/').any(|c| c == "..");
    if !ok {
        return Err(Error(format!(
            "sandbox.proxy_public_prefix in {} must be a path like /cel-proxy, not {p:?}",
            path().display()
        )));
    }
    Ok(p)
}

/// `sandbox.proxy_public_url`: the HTTPS URL a remote sandbox reaches the
/// model proxy at (the funnel host plus the prefix, e.g.
/// `https://box.example.ts.net/cel-proxy`); None when not set. Refused unless
/// it is [`secure_url`] with no credentials, query or fragment.
pub fn proxy_public_url() -> Result<Option<String>> {
    let Some(u) = get("sandbox", "proxy_public_url")? else {
        return Ok(None);
    };
    let u = u.trim_end_matches('/').to_string();
    if !secure_url(&u) || u.contains(['?', '#', '@', ' ']) {
        return Err(Error(format!(
            "sandbox.proxy_public_url in {} must be an https URL like https://host/cel-proxy, not {u:?}",
            path().display()
        )));
    }
    Ok(Some(u))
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

/// The host of an http(s) URL, lowercased, without port; None if it has none.
pub fn url_host(u: &str) -> Option<String> {
    let rest = u
        .strip_prefix("https://")
        .or_else(|| u.strip_prefix("http://"))?;
    let auth = rest.split(['/', '?', '#']).next()?;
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
        let t = "console:\n  key: abc\nsandbox:\n  monthly_ceiling_usd: 150 # owner\n  proxy_public_prefix: \"/p\"\nupdate:\n  channel: main\n";
        assert_eq!(
            lookup(t, "sandbox", "monthly_ceiling_usd").as_deref(),
            Some("150")
        );
        assert_eq!(
            lookup(t, "sandbox", "proxy_public_prefix").as_deref(),
            Some("/p")
        );
        assert_eq!(lookup(t, "update", "channel").as_deref(), Some("main"));
        assert_eq!(lookup(t, "sandbox", "channel"), None);
        assert_eq!(lookup(t, "nope", "key"), None);
        assert_eq!(lookup("sandbox:\n  x: null\n", "sandbox", "x"), None);
    }
}
