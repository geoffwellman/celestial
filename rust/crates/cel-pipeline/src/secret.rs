//! KEYS STAY ON THE HOST (docs/sandboxes.md): a sandbox gets code and its
//! own capped model token, never a host key. So a step or recurring job that
//! runs in a sandbox may not ask for one in its environment, and no step may
//! write a credential into the file itself - in its environment or in the
//! command a script runs. The rules follow the ones the host already applies
//! to sandboxes: `lib/offload.sh` `_offload_secret` (the shape of a
//! credential's value) and `lib/run.sh` `_run_sandbox_secret_roots` (the
//! places on the host where keys live).
//!
//! A sandbox step's environment holds plain values, as written in the file:
//! any expansion is refused, whatever it names, because only an expansion
//! could fetch something from the host. So a variable's NAME never refuses
//! it - `CACHE_KEY: v1` is fine - its value does: a credential's shape, or a
//! place where the host keeps keys. The exception is a variable git or ssh
//! runs as a command (`GIT_SSH_COMMAND`), which reaches a login whatever it
//! says.

/// Variables whose value git or ssh runs as a command to reach a login.
const COMMAND_NAMES: &[&str] = &["GIT_SSH_COMMAND", "GIT_SSH", "GIT_ASKPASS", "SSH_ASKPASS"];

/// The places on the host where keys live, relative to a home folder.
const KEY_PLACES: &[&str] = &[
    ".ssh",
    ".gnupg",
    ".git-credentials",
    ".netrc",
    ".aws",
    ".kube",
    ".docker/config.json",
    ".npmrc",
    ".pypirc",
    ".cargo/credentials",
    ".cargo/credentials.toml",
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

/// Places outside a home folder: mounted secrets, and Docker's socket (which
/// is the host itself).
const HOST_PLACES: &[&str] = &["/run/secrets", "/var/run/secrets"];

/// Key files by name, wherever they are.
const KEY_FILES: &[&str] = &["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"];
const KEY_SUFFIXES: &[&str] = &[".pem", ".key", ".p12", ".pfx"];

/// References into a secret store.
const STORE_SCHEMES: &[&str] = &["op://", "vault:", "secret:", "keychain:"];

/// Why `NAME=value` in the environment of a step that runs in a sandbox
/// would carry a host key or secret into it, or None.
pub fn sandbox_env(name: &str, value: &str) -> Option<String> {
    if COMMAND_NAMES.contains(&name.to_ascii_uppercase().as_str()) {
        return Some(format!(
            "{name} is a command git or ssh runs to reach a login, and the only login it could reach is the host's"
        ));
    }
    if value.contains('$') || value.contains('`') {
        return Some(
            "its value expands something ($NAME, ${...}, $(...) or `...`): a sandbox's environment holds plain values, as written in the file, never the host's".into(),
        );
    }
    if let Some(p) = key_place(value) {
        return Some(p);
    }
    if env_file(value) {
        return Some("it points at an env file, which holds secrets".into());
    }
    if STORE_SCHEMES.iter().any(|s| value.contains(s)) {
        return Some("it is a reference into a secret store".into());
    }
    literal(value).map(String::from)
}

/// The words of a value a path could be: split on spaces, quotes and the
/// separators of an assignment or a list.
fn words(value: &str) -> impl Iterator<Item = &str> {
    value.split(|c: char| c.is_whitespace() || matches!(c, ':' | ';' | '=' | ',' | '"' | '\''))
}

/// Where `value` points at a place the host keeps keys, said; or None.
fn key_place(value: &str) -> Option<String> {
    if let Some(p) = KEY_PLACES.iter().find(|p| names_place(value, p)) {
        return Some(format!("it points at ~/{p}, where the host keeps keys"));
    }
    for w in words(value) {
        if let Some(p) = HOST_PLACES
            .iter()
            .find(|p| w == **p || w.starts_with(&format!("{p}/")))
        {
            return Some(format!("it points at {p}, where secrets are mounted"));
        }
        if w.ends_with("docker.sock") {
            return Some("it points at Docker's socket, which is the host itself".into());
        }
        let file = w.rsplit('/').next().unwrap_or(w);
        if KEY_FILES.contains(&file) || KEY_SUFFIXES.iter().any(|s| file.ends_with(s)) {
            return Some(format!("it names a key file ({file})"));
        }
    }
    None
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

/// Does `value` name `place` (a home-relative path) or something inside it?
fn names_place(value: &str, place: &str) -> bool {
    words(value).any(|w| {
        let w = w.trim_start_matches('~').trim_start_matches('/');
        w == place
            || w.starts_with(&format!("{place}/"))
            || w.contains(&format!("/{place}/"))
            || w.ends_with(&format!("/{place}"))
    })
}

/// An env file: `.env`, `.env.<name>`, `.dev.vars` or a workspace's
/// `env.local`, anywhere in the value.
fn env_file(value: &str) -> bool {
    words(value)
        .flat_map(|w| w.split('/'))
        .any(|w| w == ".env" || w.starts_with(".env.") || w == ".dev.vars" || w == "env.local")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_alone_refuses_nothing_but_a_command_git_or_ssh_runs() {
        for n in [
            "CACHE_KEY",
            "SORT_KEY",
            "PRIMARY_KEY",
            "KEY_PREFIX",
            "PASS",
            "GH_TOKEN",
            "CARGO_BUILD_JOBS",
        ] {
            assert!(sandbox_env(n, "v1").is_none(), "{n}");
        }
        for n in ["GIT_SSH_COMMAND", "git_ssh", "GIT_ASKPASS", "SSH_ASKPASS"] {
            assert!(sandbox_env(n, "ssh -o BatchMode=yes").is_some(), "{n}");
        }
    }

    #[test]
    fn a_secret_name_with_a_risky_value_is_refused() {
        let shaped = ["gh", "p_", "0123456789abcdefghij", "ABCDEFGHIJ"].concat();
        for (n, v) in [
            ("CACHE_KEY", shaped.as_str()),
            ("SIGNING_KEY", "~/.gnupg/secring"),
            ("DEPLOY_KEY", "keys/deploy.pem"),
        ] {
            assert!(sandbox_env(n, v).is_some(), "{n}={v}");
        }
    }

    #[test]
    fn every_expansion_is_refused_whatever_it_names() {
        for v in [
            "$GHTOKEN",
            "$ANTHROPIC_CRED",
            "$OPENAI",
            "Bearer ${OPENROUTER_API_KEY}",
            "$XDG_CONFIG_HOME/gh/hosts.yml",
            "${XDG_DATA_HOME}/cel",
            "$HOME/x",
            "$PATH:/opt/bin",
            "$1",
            "$(gh auth token)",
            "`cat key`",
        ] {
            let why = sandbox_env("X", v).unwrap_or_else(|| panic!("{v} passed"));
            assert!(why.contains("expands something"), "{v}: {why}");
        }
    }

    #[test]
    fn a_value_pointing_at_a_host_key_place_is_refused() {
        for v in [
            "~/.ssh/id_ed25519",
            "/home/u/.config/gh/hosts.yml",
            "/home/u/.local/share/cel/sandbox/keys/proxy.env",
            "/run/secrets/db",
            "/var/run/secrets/kubernetes.io/token",
            "~/.gnupg/x",
            "~/.cargo/credentials.toml",
            "/home/u/.cargo/credentials",
            "id_rsa",
            "keys/id_ecdsa",
            "*.pem",
            "tls/server.key",
            "/var/run/docker.sock",
            "unix:///run/docker.sock",
            "/srv/app/.env",
            "../.dev.vars",
            "op://vault/item/field",
        ] {
            assert!(sandbox_env("X", v).is_some(), "{v}");
        }
        for v in [
            "bash tests/run.sh",
            "4",
            "release",
            "id_rsa.pub.txt",
            "monkey",
            "docs/keys.md",
        ] {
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
