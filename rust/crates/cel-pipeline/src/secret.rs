//! KEYS STAY ON THE HOST (docs/sandboxes.md): a sandbox gets code and its
//! own capped model token, never a host key. So a step or recurring job that
//! runs in a sandbox may not ask for one in its environment, and no step may
//! write a credential into the file itself. The rules follow the ones the
//! host already applies to sandboxes: `lib/offload.sh` `_offload_secret` (a
//! secret by its name or the shape of its value) and `lib/run.sh`
//! `_run_sandbox_secret_roots` (the places on the host where keys live).

/// Words of a variable name (split on `_`) that say it holds a secret, or
/// reaches the host's keys.
const SECRET_WORDS: &[&str] = &[
    "TOKEN",
    "TOKENS",
    "SECRET",
    "SECRETS",
    "PASSWORD",
    "PASSWORDS",
    "PASSWD",
    "PASS",
    "PASSPHRASE",
    "KEY",
    "KEYS",
    "APIKEY",
    "CREDENTIAL",
    "CREDENTIALS",
    "CREDS",
    "AUTH",
    "COOKIE",
    "COOKIES",
    "PAT",
    "SSH",
    "ASKPASS",
];

/// Whole names that point at a host login.
const SECRET_NAMES: &[&str] = &[
    "KUBECONFIG",
    "DOCKER_CONFIG",
    "AWS_PROFILE",
    "GNUPGHOME",
    "CLOUDSDK_CONFIG",
    "GH_CONFIG_DIR",
];

/// The places on the host where keys live, relative to a home folder.
const KEY_PLACES: &[&str] = &[
    ".ssh",
    ".git-credentials",
    ".netrc",
    ".aws",
    ".kube",
    ".docker/config.json",
    ".npmrc",
    ".pypirc",
    ".config/gh",
    ".config/gcloud",
    ".config/op",
    ".config/cel",
    ".local/share/cel",
    ".local/state/cel",
    ".claude/.credentials.json",
    ".claude/credentials.json",
    ".pi/agent",
    ".codex/auth.json",
];

/// References into a secret store.
const STORE_SCHEMES: &[&str] = &["op://", "vault:", "secret:", "keychain:"];

/// Does the variable name say it holds a secret?
pub fn secret_name(name: &str) -> bool {
    let up = name.to_ascii_uppercase();
    SECRET_NAMES.contains(&up.as_str())
        || up
            .split(|c: char| !c.is_ascii_alphanumeric())
            .any(|w| SECRET_WORDS.contains(&w))
}

/// Why `NAME=value` in the environment of a step that runs in a sandbox
/// would carry a host key or secret into it, or None.
pub fn sandbox_env(name: &str, value: &str) -> Option<String> {
    if secret_name(name) {
        return Some(format!(
            "its name ({name}) says it holds a key, token, password or other secret"
        ));
    }
    if let Some(r) = reference(value) {
        return Some(r);
    }
    if let Some(p) = KEY_PLACES.iter().find(|p| names_place(value, p)) {
        return Some(format!("it points at ~/{p}, where the host keeps keys"));
    }
    if env_file(value) {
        return Some("it points at an env file, which holds secrets".into());
    }
    if STORE_SCHEMES.iter().any(|s| value.contains(s)) {
        return Some("it is a reference into a secret store".into());
    }
    literal(value).map(String::from)
}

/// Why `value` is a credential written into the file itself, or None: the
/// shapes `_offload_secret` knows (GitHub, OpenAI and Anthropic, AWS, Slack,
/// a JWT) and long hex or encoded runs.
pub fn literal(value: &str) -> Option<&'static str> {
    let b = value.as_bytes();
    let alnum = |c: u8| c.is_ascii_alphanumeric();
    let alnum_us = |c: u8| c.is_ascii_alphanumeric() || c == b'_';
    let alnum_dash = |c: u8| c.is_ascii_alphanumeric() || c == b'_' || c == b'-';
    let shaped = ["ghp_", "gho_", "ghu_", "ghs_", "ghr_"]
        .iter()
        .any(|p| prefixed(b, p, 20, alnum, false))
        || prefixed(b, "github_pat_", 20, alnum_us, false)
        || prefixed(b, "sk-ant-", 10, alnum_dash, false)
        || prefixed(b, "sk-", 20, alnum_dash, true)
        || prefixed(
            b,
            "AKIA",
            16,
            |c| c.is_ascii_digit() || c.is_ascii_uppercase(),
            false,
        )
        || ["xoxa-", "xoxb-", "xoxp-", "xoxo-", "xoxs-", "xoxr-"]
            .iter()
            .any(|p| prefixed(b, p, 10, |c| alnum(c) || c == b'-', false))
        || jwt(b);
    if shaped {
        return Some("its value is shaped like a credential");
    }
    if longest(b, |c| c.is_ascii_hexdigit(), |_| true) > 40 {
        return Some("its value is a long hex string, as a key is");
    }
    let b64 = |c: u8| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'_' | b'=' | b'-');
    let mixed = |r: &[u8]| {
        r.iter().any(u8::is_ascii_uppercase)
            && r.iter().any(u8::is_ascii_lowercase)
            && r.iter().any(u8::is_ascii_digit)
    };
    if longest(b, b64, mixed) >= 40 {
        return Some("its value is a long encoded string, as a key is");
    }
    None
}

/// `prefix` followed by at least `min` bytes matching `ok`; with `edge`,
/// only where the prefix does not continue a word.
fn prefixed(b: &[u8], prefix: &str, min: usize, ok: impl Fn(u8) -> bool, edge: bool) -> bool {
    let p = prefix.as_bytes();
    (0..b.len()).any(|i| {
        b[i..].starts_with(p)
            && (!edge || i == 0 || !b[i - 1].is_ascii_alphanumeric())
            && b[i + p.len()..].iter().take_while(|c| ok(**c)).count() >= min
    })
}

/// The length of the longest run of bytes matching `ok` for which `keep`
/// holds.
fn longest(b: &[u8], ok: impl Fn(u8) -> bool, keep: impl Fn(&[u8]) -> bool) -> usize {
    b.split(|c| !ok(*c))
        .filter(|r| keep(r))
        .map(<[u8]>::len)
        .max()
        .unwrap_or(0)
}

/// `eyJ` and 10 or more, a dot, then 10 or more: a JSON web token.
fn jwt(b: &[u8]) -> bool {
    let part = |c: &u8| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-');
    (0..b.len()).any(|i| {
        if !b[i..].starts_with(b"eyJ") {
            return false;
        }
        let head = b[i + 3..].iter().take_while(|c| part(c)).count();
        let dot = i + 3 + head;
        head >= 10
            && b.get(dot) == Some(&b'.')
            && b[dot + 1..].iter().take_while(|c| part(c)).count() >= 10
    })
}

/// A `$NAME`, `${NAME}` or `$(...)` in the value: what it takes from the
/// host, when that is a secret or a command's output.
fn reference(value: &str) -> Option<String> {
    let b = value.as_bytes();
    if value.contains("$(") || value.contains('`') {
        return Some(
            "it makes its value by running a command, which could read a host key; a sandbox's environment holds plain values".into(),
        );
    }
    for (i, _) in value.match_indices('$') {
        let rest = &value[i + 1..];
        let rest = rest.strip_prefix('{').unwrap_or(rest);
        let n = rest
            .bytes()
            .take_while(|c| c.is_ascii_alphanumeric() || *c == b'_')
            .count();
        let var = &rest[..n];
        if n > 0 && !b[i + 1].is_ascii_digit() && secret_name(var) {
            return Some(format!("it takes the host's ${var}, a secret"));
        }
    }
    None
}

/// Does `value` name `place` (a home-relative path) or something inside it?
fn names_place(value: &str, place: &str) -> bool {
    value
        .split(|c: char| c.is_whitespace() || matches!(c, ':' | ';' | '=' | ',' | '"' | '\''))
        .any(|w| {
            let w = w.trim_start_matches('~');
            [
                w,
                w.strip_prefix("$HOME").unwrap_or(""),
                w.strip_prefix("${HOME}").unwrap_or(""),
            ]
            .iter()
            .any(|w| {
                let w = w.trim_start_matches('/');
                w == place
                    || w.starts_with(&format!("{place}/"))
                    || w.contains(&format!("/{place}/"))
                    || w.ends_with(&format!("/{place}"))
            })
        })
}

/// An env file: `.env`, `.env.<name>`, `.dev.vars` or a workspace's
/// `env.local`, anywhere in the value.
fn env_file(value: &str) -> bool {
    value
        .split(|c: char| c.is_whitespace() || matches!(c, '/' | ':' | ';' | '=' | ',' | '"' | '\''))
        .any(|w| w == ".env" || w.starts_with(".env.") || w == ".dev.vars" || w == "env.local")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_secret_name_is_refused_whatever_its_value() {
        for n in [
            "GH_TOKEN",
            "OPENROUTER_API_KEY",
            "DAYTONA_API_KEY",
            "DB_PASSWORD",
            "SSH_AUTH_SOCK",
            "GIT_ASKPASS",
            "AWS_SECRET_ACCESS_KEY",
            "KUBECONFIG",
            "anthropic_auth_token",
        ] {
            assert!(sandbox_env(n, "x").is_some(), "{n}");
        }
        for n in [
            "CARGO_BUILD_JOBS",
            "NODE_ENV",
            "PATH",
            "KEYBOARD",
            "PASSAGE",
        ] {
            assert!(sandbox_env(n, "1").is_none(), "{n}");
        }
    }

    #[test]
    fn a_value_reaching_a_host_key_is_refused() {
        for v in [
            "$GH_TOKEN",
            "Bearer ${OPENROUTER_API_KEY}",
            "$(gh auth token)",
            "`cat key`",
            "~/.ssh/id_ed25519",
            "$HOME/.config/gh/hosts.yml",
            "/home/u/.local/share/cel/sandbox/keys/proxy.env",
            "/srv/app/.env",
            "../.dev.vars",
            "op://vault/item/field",
        ] {
            assert!(sandbox_env("X", v).is_some(), "{v}");
        }
        for v in ["bash tests/run.sh", "$PATH:/opt/bin", "4", "release", "$1"] {
            assert!(sandbox_env("X", v).is_none(), "{v}");
        }
    }

    #[test]
    fn a_credential_written_into_the_file_is_refused_by_its_shape() {
        // each value is built here, so no credential-shaped text sits in the
        // source for the repo's own secret scanners to find
        let tail = "0123456789abcdefghijABCDEFGHIJ";
        for v in [
            format!("gh{}_{tail}", "p"),
            format!("github{}_pat_11{tail}", ""),
            format!("sk-{}ant-api03-{tail}", ""),
            format!("key=sk{}-{tail}", ""),
            format!("AK{}IA{}", "", "ABCDEFGHIJKLMNOP"),
            format!("xo{}xb-1234567890-{tail}", ""),
            format!("ey{}J{tail}.ey{}J{tail}.sig", "", ""),
            "0123456789abcdef".repeat(3),
            format!("Zm9vYmFy{tail}QmF6UXV4"),
        ] {
            assert!(literal(&v).is_some(), "{v}");
        }
        for v in [
            "0123456789abcdef0123456789abcdef01234567",
            "risk-sk-low",
            "my-long-lowercase-package-name-with-a-version-2026",
            "tools/dash/**",
        ] {
            assert!(literal(v).is_none(), "{v}");
        }
    }
}
