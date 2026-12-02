//! CODE OUT: the checks on a `git bundle` a sandbox hands back, before the
//! host takes any of it. In order:
//! 1. size: no larger than the limit;
//! 2. branch: the bundle carries exactly one branch, the expected one (a
//!    `HEAD` naming the same commit is allowed);
//! 3. the host repository has every commit the bundle builds on;
//! 4. fast-forward: the branch's commit descends from the base;
//! 5. paths: every file changed since the base matches an allowed glob.
//!
//! Only then is the commit fetched to `refs/heads/<branch>` in the host
//! repository (refusing to move an existing branch anywhere but forward).
//! Nothing here pushes: that stays with the host's own credentials.

use serde::Serialize;
use std::path::Path;
use std::process::Command;

use crate::{bail, Error, Result};

#[derive(Debug, Clone)]
pub struct Rules {
    pub branch: String,
    pub base: String,
    pub allow: Vec<String>,
    pub max_bytes: u64,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Accepted {
    pub branch: String,
    pub commit: String,
    pub base: String,
    pub bytes: u64,
    pub files: Vec<String>,
}

fn git(repo: &Path, args: &[&str]) -> Result<String> {
    let o = Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(args)
        .env("GIT_TERMINAL_PROMPT", "0")
        .output()?;
    if !o.status.success() {
        bail!(
            "git {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&o.stderr).trim()
        );
    }
    Ok(String::from_utf8_lossy(&o.stdout).into_owned())
}

/// `*` matches within one path segment, `**` across segments, `?` one
/// character.
pub fn glob(pat: &str, path: &str) -> bool {
    fn m(p: &[u8], s: &[u8]) -> bool {
        match p.first() {
            None => s.is_empty(),
            Some(b'*') if p.get(1) == Some(&b'*') => {
                let rest = if p.get(2) == Some(&b'/') {
                    &p[3..]
                } else {
                    &p[2..]
                };
                (0..=s.len()).any(|i| {
                    (i == 0 || s[i - 1] == b'/' || p.get(2) != Some(&b'/')) && m(rest, &s[i..])
                })
            }
            Some(b'*') => (0..=s.len())
                .take_while(|&i| i == 0 || s[i - 1] != b'/')
                .any(|i| m(&p[1..], &s[i..])),
            Some(b'?') => !s.is_empty() && s[0] != b'/' && m(&p[1..], &s[1..]),
            Some(c) => s.first() == Some(c) && m(&p[1..], &s[1..]),
        }
    }
    m(pat.as_bytes(), path.as_bytes())
}

fn valid_branch(b: &str) -> bool {
    !b.is_empty()
        && !b.starts_with('-')
        && !b.contains("..")
        && b.bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b'/' | b'.'))
}

pub fn check(bundle: &Path, repo: &Path, rules: &Rules, quarantine: &str) -> Result<Accepted> {
    if !valid_branch(&rules.branch) {
        bail!("refused: {:?} is not a branch name", rules.branch);
    }
    let bytes = std::fs::metadata(bundle)?.len();
    if bytes > rules.max_bytes {
        bail!(
            "refused: the bundle is {bytes} bytes, over the {} byte limit",
            rules.max_bytes
        );
    }
    let bundle_s = bundle
        .to_str()
        .ok_or_else(|| Error::new("bundle path is not UTF-8"))?;
    let heads = git(repo, &["bundle", "list-heads", bundle_s])
        .map_err(|e| Error(format!("refused: not a readable git bundle ({e})")))?;
    let want = format!("refs/heads/{}", rules.branch);
    let mut commit = None;
    let mut extra = Vec::new();
    for l in heads.lines() {
        let Some((sha, r)) = l.split_once(' ') else {
            continue;
        };
        if r == want {
            commit = Some(sha.to_string());
        } else if r != "HEAD" {
            extra.push(r.to_string());
        }
    }
    let Some(commit) = commit else {
        bail!("refused: the bundle does not carry branch {}", rules.branch);
    };
    if !extra.is_empty() {
        bail!(
            "refused: the bundle carries other refs too: {}",
            extra.join(", ")
        );
    }
    if let Some(l) = heads.lines().find(|l| l.ends_with(" HEAD")) {
        if !l.starts_with(&commit) {
            bail!("refused: the bundle's HEAD is not branch {}", rules.branch);
        }
    }
    git(repo, &["bundle", "verify", "-q", bundle_s]).map_err(|_| {
        Error::new("refused: the bundle builds on commits this repository does not have")
    })?;
    let qref = format!("refs/cel-sandbox/{quarantine}");
    git(
        repo,
        &[
            "fetch",
            "-q",
            "--no-tags",
            "--no-write-fetch-head",
            bundle_s,
            &format!("{want}:{qref}"),
        ],
    )?;
    let res = (|| -> Result<Accepted> {
        let base = git(
            repo,
            &[
                "rev-parse",
                "--verify",
                &format!("{}^{{commit}}", rules.base),
            ],
        )
        .map_err(|_| Error(format!("refused: base {} is not a commit here", rules.base)))?
        .trim()
        .to_string();
        if git(repo, &["merge-base", "--is-ancestor", &base, &commit]).is_err() {
            bail!(
                "refused: {} is not a fast-forward of {}",
                rules.branch,
                rules.base
            );
        }
        let files: Vec<String> = git(repo, &["diff", "--name-only", "-z", &base, &commit])?
            .split('\0')
            .filter(|f| !f.is_empty())
            .map(String::from)
            .collect();
        let bad: Vec<&String> = files
            .iter()
            .filter(|f| !rules.allow.iter().any(|g| glob(g, f)))
            .collect();
        if !bad.is_empty() {
            bail!(
                "refused: paths outside the allowed set ({}): {}",
                rules.allow.join(" "),
                bad.iter()
                    .map(|s| s.as_str())
                    .collect::<Vec<_>>()
                    .join(", ")
            );
        }
        // Never move an existing branch anywhere but forward.
        if let Ok(old) = git(repo, &["rev-parse", "--verify", &want]) {
            if git(repo, &["merge-base", "--is-ancestor", old.trim(), &commit]).is_err() {
                bail!(
                    "refused: local branch {} has commits the bundle does not",
                    rules.branch
                );
            }
        }
        git(repo, &["update-ref", &want, &commit])?;
        Ok(Accepted {
            branch: rules.branch.clone(),
            commit: commit.clone(),
            base,
            bytes,
            files,
        })
    })();
    let _ = git(repo, &["update-ref", "-d", &qref]);
    res
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn globs() {
        assert!(glob("**", "a/b/c.rs"));
        assert!(glob("src/**", "src/a/b.rs"));
        assert!(glob("src/*.rs", "src/a.rs"));
        assert!(!glob("src/*.rs", "src/a/b.rs"));
        assert!(glob("**/*.md", "x.md"));
        assert!(glob("**/*.md", "a/b/x.md"));
        assert!(!glob("docs/**", ".github/workflows/ci.yml"));
        assert!(glob("a?c", "abc"));
    }

    #[test]
    fn branch_names() {
        assert!(valid_branch("CEL-x/y_1.2"));
        assert!(!valid_branch("-x"));
        assert!(!valid_branch("a..b"));
        assert!(!valid_branch("a b"));
    }
}
