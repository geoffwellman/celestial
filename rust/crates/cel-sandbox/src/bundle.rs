//! CODE OUT: the checks on a `git bundle` a sandbox hands back, before the
//! host takes any of it. In order:
//! 1. size: no larger than the limit;
//! 2. branch: the bundle carries exactly one branch, the expected one (a
//!    `HEAD` naming the same commit is allowed);
//! 3. the host repository has every commit the bundle builds on;
//! 4. fast-forward: the branch's commit descends from the base;
//! 5. paths: every path added, changed or deleted since the base (renames
//!    count as both ends) matches an allowed glob; symlinks, gitlinks and new
//!    executable bits need their own opt-in, and `.gitmodules` and
//!    `.gitattributes` an `--allow` naming them exactly. Objects are fsck'd
//!    as they are fetched.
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
    /// Globs every changed path (added, changed or deleted) must match. Never
    /// empty: a caller names what a sandbox may touch.
    pub allow: Vec<String>,
    /// Opt-ins for non-regular changes: `symlink`, `gitlink`, `exec`.
    pub allow_modes: Vec<String>,
    pub max_bytes: u64,
}

/// One changed path, from `git diff --raw --no-renames`: a rename is a
/// deletion plus an addition, so the old path is judged too.
#[derive(Debug, Clone, PartialEq)]
struct Change {
    old_mode: String,
    new_mode: String,
    path: String,
}

fn changes(repo: &Path, base: &str, commit: &str) -> Result<Vec<Change>> {
    let raw = git(
        repo,
        &[
            "diff",
            "--raw",
            "--no-renames",
            "--no-ext-diff",
            "-z",
            base,
            commit,
        ],
    )?;
    let mut out = Vec::new();
    let mut it = raw.split('\0').filter(|s| !s.is_empty());
    while let Some(meta) = it.next() {
        let f: Vec<&str> = meta.trim_start_matches(':').split(' ').collect();
        let Some(path) = it.next() else { break };
        if f.len() < 2 {
            bail!("refused: unreadable diff line {meta:?}");
        }
        out.push(Change {
            old_mode: f[0].into(),
            new_mode: f[1].into(),
            path: path.into(),
        });
    }
    Ok(out)
}

/// Files git itself acts on: allowed only when an `--allow` names the path
/// exactly, never through a wildcard.
const SPECIAL: &[&str] = &[".gitmodules", ".gitattributes"];

/// Why this change is refused, if it is.
fn refusal(c: &Change, rules: &Rules) -> Option<String> {
    if !rules.allow.iter().any(|g| glob(g, &c.path)) {
        return Some("not allowed".into());
    }
    let base = c.path.rsplit('/').next().unwrap_or(&c.path);
    if SPECIAL.contains(&base) && !rules.allow.iter().any(|g| g == &c.path) {
        return Some(format!("{base} needs an --allow naming it exactly"));
    }
    let opted = |m: &str| rules.allow_modes.iter().any(|x| x == m);
    for (mode, what) in [("120000", "symlink"), ("160000", "gitlink")] {
        if (c.old_mode == mode || c.new_mode == mode) && !opted(what) {
            return Some(format!("a {what}; --allow-mode {what} permits it"));
        }
    }
    if c.new_mode == "100755" && c.old_mode != "100755" && !opted("exec") {
        return Some("an executable bit; --allow-mode exec permits it".into());
    }
    None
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
    if rules.allow.is_empty() {
        bail!("refused: no --allow given - name the paths this sandbox may change");
    }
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
    // The bundle is untrusted: every object is checked as it is fetched.
    git(
        repo,
        &[
            "-c",
            "transfer.fsckObjects=true",
            "-c",
            "fetch.fsckObjects=true",
            "fetch",
            "-q",
            "--no-tags",
            "--no-write-fetch-head",
            bundle_s,
            &format!("{want}:{qref}"),
        ],
    )
    .map_err(|e| {
        Error(format!(
            "refused: the bundle's objects did not pass git's checks ({e})"
        ))
    })?;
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
        let changes = changes(repo, &base, &commit)?;
        let mut bad = Vec::new();
        for c in &changes {
            if let Some(why) = refusal(c, rules) {
                bad.push(format!("{} ({why})", c.path));
            }
        }
        if !bad.is_empty() {
            bail!(
                "refused: paths outside the allowed set ({}): {}",
                rules.allow.join(" "),
                bad.join(", ")
            );
        }
        let files: Vec<String> = changes.into_iter().map(|c| c.path).collect();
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
