//! SAMBA'S EXPORTS. smbd forks one server per client that runs as the
//! connecting user, so a Samba share served to the owner is an own-uid
//! process whose cwd and fd table cannot be read - and it can hold files open
//! anywhere under the shares it exports. `cel gc` ([`crate::procs`]) lets
//! such an smbd occupy every exported path, and nothing else; when the
//! exports cannot be named it keeps everything. This names them, afresh each
//! time it is asked (the live check right before a removal reads them again).
//!
//! The configuration is testparm's answer when it runs, else smb.conf as
//! Samba reads it: continuation lines joined and every `include` inlined
//! where it stands. A file it cannot read, an include it cannot name
//! (relative, or with a per-connection %-macro), a `config file` that moves
//! the configuration elsewhere, a line that is neither a comment, a header
//! nor `key = value`, or a share whose path cannot be named (none at all,
//! relative, a %-macro) leaves the exports unknown. `net usershare` exports
//! live outside smb.conf: with usershares enabled every one must be read.

use crate::{procs, sys};
use std::path::Path;

/// Where the configuration comes from.
pub(crate) trait Smb {
    /// `timeout 20 testparm -s`, when it ran.
    fn testparm(&mut self) -> Option<String>;
    /// `timeout 20 testparm -s --parameter-name=<name>`, when it ran.
    fn testparm_param(&mut self, name: &str) -> Option<String>;
    /// smb.conf.
    fn conf(&self) -> String;
    /// This user's passwd home (Samba's pw_dir for [homes], not $HOME).
    fn home(&mut self) -> Option<String>;
}

/// The box's own Samba.
pub(crate) struct System;

impl Smb for System {
    fn testparm(&mut self) -> Option<String> {
        if !sys::have("testparm") {
            return None;
        }
        let r = sys::run("timeout", &["20", "testparm", "-s"], false);
        r.ok.then_some(r.out)
    }

    fn testparm_param(&mut self, name: &str) -> Option<String> {
        if !sys::have("testparm") {
            return None;
        }
        let p = format!("--parameter-name={name}");
        let r = sys::run("timeout", &["20", "testparm", "-s", &p], false);
        r.ok.then_some(r.out)
    }

    fn conf(&self) -> String {
        "/etc/samba/smb.conf".into()
    }

    fn home(&mut self) -> Option<String> {
        let me = sys::run("id", &["-un"], false);
        let e = sys::run("getent", &["passwd", &me.out], false);
        if !e.ok {
            return None;
        }
        let h: Vec<&str> = e
            .out
            .split('\n')
            .map(|l| l.split(':').nth(5).unwrap_or(""))
            .collect();
        let h = h.join("\n");
        (!h.is_empty()).then_some(h)
    }
}

impl procs::Shares for System {
    fn samba_shares(&mut self) -> Option<Vec<String>> {
        shares(self)
    }
}

/// POSIX `[[:space:]]`.
fn space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\x0b' | '\x0c' | '\r')
}

/// awk's `sub(/^[ \t]+/, ""); sub(/[ \t\r]+$/, "")`.
fn awk_trim(l: &str) -> &str {
    l.trim_start_matches([' ', '\t'])
        .trim_end_matches([' ', '\t', '\r'])
}

/// awk's records of `text`: lines, the empty one after a last newline none.
fn records(text: &str) -> Vec<&str> {
    let mut r: Vec<&str> = text.split('\n').collect();
    if text.ends_with('\n') {
        r.pop();
    }
    r
}

/// A `[name]` header's name (lowercased, blanks trimmed), when `l` is one:
/// anything after the first `]` is ignored, as Samba does.
fn header(l: &str) -> Option<String> {
    let rest = l.strip_prefix('[')?;
    let end = rest.find(']')?;
    Some(
        rest[..end]
            .to_lowercase()
            .trim_matches([' ', '\t'])
            .to_string(),
    )
}

/// `key = value`: the key lowercased with its blanks removed, the value
/// trimmed.
fn pair(l: &str) -> Option<(String, String)> {
    let i = l.find('=')?;
    let k: String = l[..i].chars().filter(|c| *c != ' ' && *c != '\t').collect();
    Some((
        k.to_lowercase(),
        l[i + 1..].trim_matches([' ', '\t']).to_string(),
    ))
}

/// smb.conf as Samba reads it, one line per line, each ending in a newline.
fn conf_text(f: &str, depth: u32) -> Option<String> {
    let p = Path::new(f);
    if depth >= 8 || !p.is_file() || !sys::readable(p) {
        return None;
    }
    let b: Vec<u8> = std::fs::read(p)
        .ok()?
        .into_iter()
        .filter(|c| *c != 0)
        .collect();
    let text = String::from_utf8_lossy(&b)
        .trim_end_matches('\n')
        .replace("\\\n", "");
    let mut out = String::new();
    for line in text.split('\n') {
        let key = match line.find('=') {
            Some(i) => line[..i]
                .chars()
                .filter(|c| !space(*c))
                .collect::<String>()
                .to_lowercase(),
            None => String::new(),
        };
        match key.as_str() {
            "include" => {
                let val = line[line.find('=')? + 1..].trim_matches(space);
                if !val.starts_with('/') || val.contains('%') {
                    return None;
                }
                out.push_str(&conf_text(val, depth + 1)?);
            }
            "configfile" => return None,
            _ => {
                out.push_str(line);
                out.push('\n');
            }
        }
    }
    Some(out)
}

/// Every share's path from smb.conf text: a share without one takes
/// [global]'s; [homes] without one is `home`. None when one cannot be named,
/// or a line is neither a comment, a header nor `key = value`: text it
/// cannot parse may hide a share.
fn share_paths(text: &str, home: &str) -> Option<Vec<String>> {
    let (mut sec, mut path, mut gpath, mut bad) =
        (String::new(), String::new(), String::new(), false);
    let mut out = Vec::new();
    let mut flush = |sec: &str, path: &str, gpath: &str, bad: &mut bool| {
        if sec.is_empty() || sec == "global" {
            return;
        }
        let p = if !path.is_empty() {
            path
        } else if sec == "homes" {
            home
        } else {
            gpath
        };
        if p.is_empty() || !p.starts_with('/') || p.contains('%') {
            *bad = true;
        } else {
            out.push(p.to_string());
        }
    };
    for r in records(text) {
        let l = awk_trim(r);
        if l.is_empty() || l.starts_with('#') || l.starts_with(';') {
            continue;
        }
        if let Some(h) = header(l) {
            flush(&sec, &path, &gpath, &mut bad);
            sec = h;
            path.clear();
            continue;
        }
        match pair(l) {
            Some((k, v)) => {
                if k == "path" || k == "directory" {
                    if sec == "global" {
                        gpath = v;
                    } else {
                        path = v;
                    }
                }
            }
            None => bad = true,
        }
    }
    flush(&sec, &path, &gpath, &mut bad);
    (!bad).then_some(out)
}

/// A [global] parameter: testparm's answer when it runs (defaults
/// included), else the value in `text`, else `default`.
fn param(smb: &mut impl Smb, name: &str, text: &str, default: &str) -> String {
    if let Some(v) = smb.testparm_param(name).filter(|v| !v.is_empty()) {
        return v;
    }
    let want: String = name
        .chars()
        .filter(|c| *c != ' ' && *c != '\t')
        .collect::<String>()
        .to_lowercase();
    let (mut global, mut out) = (false, String::new());
    for r in records(&format!("{text}\n")) {
        let l = awk_trim(r);
        if let Some(h) = header(l) {
            global = h == "global";
            continue;
        }
        if let Some((k, v)) = pair(l).filter(|_| global) {
            if k == want {
                out = v;
            }
        }
    }
    if out.is_empty() {
        default.to_string()
    } else {
        out
    }
}

/// The complete lines of a file, as `while IFS= read -r line` reads them.
fn read_lines(p: &Path) -> Vec<String> {
    let Ok(b) = std::fs::read(p) else {
        return Vec::new();
    };
    let t = String::from_utf8_lossy(&b);
    let mut l: Vec<String> = t.split('\n').map(str::to_string).collect();
    l.pop();
    l
}

/// `net usershare` exports: one file per share under `usershare path`, a
/// `path=` line in each. With usershares disabled (`usershare max shares`
/// 0, the default) there are none. Enabled, every file must be read and
/// name one absolute path, and the directory must be listable.
fn usershare_paths(smb: &mut impl Smb, text: &str) -> Option<Vec<String>> {
    let max = param(smb, "usershare max shares", text, "0");
    if max.is_empty() || !max.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let disabled = max.bytes().all(|b| b == b'0');
    let dir = param(smb, "usershare path", text, "/var/lib/samba/usershares");
    let d = Path::new(&dir);
    if !d.is_dir() {
        return Some(Vec::new());
    }
    if !sys::readable(d) || !sys::executable(d) {
        return disabled.then(Vec::new);
    }
    // `"$dir"/* "$dir"/.[!.]*`: the visible names, then the hidden ones
    // whose second character is not a dot, each in order
    let names: Vec<String> = std::fs::read_dir(d)
        .ok()?
        .filter_map(|e| e.ok()?.file_name().into_string().ok())
        .collect();
    let mut visible: Vec<&String> = names.iter().filter(|n| !n.starts_with('.')).collect();
    let mut hidden: Vec<&String> = names
        .iter()
        .filter(|n| n.starts_with('.') && n.len() > 1 && !n[1..].starts_with('.'))
        .collect();
    visible.sort();
    hidden.sort();
    let mut out = Vec::new();
    for n in visible.into_iter().chain(hidden) {
        let f = d.join(n);
        if !f.is_file() || !sys::readable(&f) {
            return None;
        }
        let paths: Vec<String> = read_lines(&f)
            .into_iter()
            .filter_map(|l| l.strip_prefix("path=").map(str::to_string))
            .collect();
        let [p] = &paths[..] else { return None };
        if !p.starts_with('/') || p.contains('%') {
            return None;
        }
        out.push(p.clone());
    }
    Some(out)
}

/// The exported directories, symlinks resolved; None when they cannot be
/// determined.
pub(crate) fn shares(smb: &mut impl Smb) -> Option<Vec<String>> {
    let text = match smb.testparm() {
        Some(t) if !t.is_empty() => t,
        _ => conf_text(&smb.conf(), 0)?
            .trim_end_matches('\n')
            .to_string(),
    };
    let home = smb.home().unwrap_or_default();
    let raw = share_paths(&format!("{text}\n"), &home)?;
    let us = usershare_paths(smb, &text)?;
    Some(
        raw.into_iter()
            .chain(us)
            .filter(|p| !p.is_empty())
            .map(|p| {
                let r = sys::readlink_f(&p).filter(|r| !r.is_empty()).unwrap_or(p);
                if r == "/" {
                    r
                } else {
                    r.strip_suffix('/').map(str::to_string).unwrap_or(r)
                }
            })
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::procs::overlaps;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;

    struct Fake {
        testparm: Option<String>,
        conf: String,
        us_dir: String,
        us_max: String,
    }

    impl Smb for Fake {
        fn testparm(&mut self) -> Option<String> {
            self.testparm.clone()
        }
        fn testparm_param(&mut self, name: &str) -> Option<String> {
            match name {
                "usershare path" => Some(self.us_dir.clone()),
                "usershare max shares" => Some(self.us_max.clone()),
                _ => None,
            }
        }
        fn conf(&self) -> String {
            self.conf.clone()
        }
        fn home(&mut self) -> Option<String> {
            Some("/home/pw-owner".into())
        }
    }

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("cel-gc-smb-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(d.join("srv/share/wt")).unwrap();
        std::fs::create_dir_all(d.join("srv/other")).unwrap();
        std::fs::create_dir_all(d.join("link-target")).unwrap();
        std::fs::create_dir_all(d.join("us")).unwrap();
        std::os::unix::fs::symlink(d.join("link-target"), d.join("srv/linked")).unwrap();
        std::fs::canonicalize(d).unwrap()
    }

    fn fixture(t: &Path) -> Fake {
        Fake {
            testparm: Some(format!(
                "[global]\n\tworkgroup = WG\n\n[s1]\n\tpath = {}\n\tread only = No\n\n[s2]\n\tpath = {}",
                t.join("srv/share").display(),
                t.join("srv/linked").display()
            )),
            conf: t.join("none.conf").display().to_string(),
            us_dir: t.join("us").display().to_string(),
            us_max: "0".into(),
        }
    }

    /// An smbd would keep `dir`: inside, equal to or containing a share
    /// named afresh - or the shares cannot be named.
    fn occupied(f: &mut Fake, dir: &Path) -> bool {
        match shares(f) {
            Some(s) => overlaps(&dir.display().to_string(), &s),
            None => true,
        }
    }

    #[test]
    fn a_header_may_carry_text_after_its_bracket_and_a_stray_line_is_unknown() {
        assert_eq!(
            share_paths(
                "[global]\n[a]\n path=/srv/a\n[b] ; note\n path=/srv/b\n[c]#x\n path=/srv/c\n",
                "/h"
            ),
            Some(vec!["/srv/a".into(), "/srv/b".into(), "/srv/c".into()])
        );
        assert_eq!(share_paths("[a]\n path=/srv/a\nstray words\n", "/h"), None);
    }

    #[test]
    fn homes_is_the_passwd_home() {
        assert_eq!(
            share_paths("[homes]\n browseable = no\n", "/home/pw-owner"),
            Some(vec!["/home/pw-owner".into()])
        );
    }

    #[test]
    fn smbd_occupies_only_exported_paths() {
        let t = tmp("only");
        let mut f = fixture(&t);
        assert!(occupied(&mut f, &t.join("srv/share/wt")), "inside a share");
        assert!(occupied(&mut f, &t.join("srv/share")), "equal to a share");
        assert!(occupied(&mut f, &t.join("srv")), "containing a share");
        assert!(
            occupied(&mut f, &t.join("link-target/x")),
            "symlinked share resolved"
        );
        assert!(
            !occupied(&mut f, &t.join("srv/other")),
            "outside every share"
        );
        assert!(
            !occupied(&mut f, &t.join("srv/share-wt")),
            "a share's prefix sibling"
        );
        std::fs::remove_dir_all(&t).unwrap();
    }

    #[test]
    fn unknown_shares_keep_everything() {
        let t = tmp("unknown");
        let mut f = fixture(&t);
        f.testparm = None;
        assert!(
            occupied(&mut f, &t.join("srv/other")),
            "no testparm and no smb.conf"
        );
        // a path Samba substitutes per connection names no fixed directory
        f.testparm = Some("[s]\n\tpath = /srv/%U".into());
        assert!(occupied(&mut f, &t.join("srv/other")), "a macro path");
        f.testparm = Some("[s]\n\tread only = No".into());
        assert!(
            occupied(&mut f, &t.join("srv/other")),
            "a share without a path"
        );
        std::fs::remove_dir_all(&t).unwrap();
    }

    #[test]
    fn shares_fall_back_to_smb_conf_and_its_includes() {
        let t = tmp("conf");
        let mut f = fixture(&t);
        f.testparm = None;
        std::fs::write(
            t.join("smb.conf"),
            format!(
                "[global]\n  workgroup = WG\n  include = {}\n",
                t.join("inc.conf").display()
            ),
        )
        .unwrap();
        std::fs::write(
            t.join("inc.conf"),
            format!(
                "; comment\n[s1]\n  Path = {}\n",
                t.join("srv/share").display()
            ),
        )
        .unwrap();
        f.conf = t.join("smb.conf").display().to_string();
        assert!(
            !occupied(&mut f, &t.join("srv/other")),
            "smb.conf fallback not used"
        );
        assert!(
            occupied(&mut f, &t.join("srv/share/wt")),
            "a share from an include"
        );
        std::fs::remove_file(t.join("inc.conf")).unwrap();
        assert!(
            occupied(&mut f, &t.join("srv/other")),
            "an unreadable include"
        );
        std::fs::write(
            t.join("smb.conf"),
            "[global]\n  config file = /elsewhere.conf\n",
        )
        .unwrap();
        assert!(
            occupied(&mut f, &t.join("srv/other")),
            "a config file elsewhere"
        );
        std::fs::remove_dir_all(&t).unwrap();
    }

    #[test]
    fn smbd_occupies_usershares_and_reads_them_afresh() {
        let t = tmp("us");
        let mut f = fixture(&t);
        assert!(!occupied(&mut f, &t.join("srv/other")));
        std::fs::write(
            t.join("us/one"),
            format!(
                "#VERSION 2\npath={}\ncomment=\n",
                t.join("srv/other").display()
            ),
        )
        .unwrap();
        assert!(
            occupied(&mut f, &t.join("srv/other")),
            "a usershare, read afresh"
        );
        assert!(
            occupied(&mut f, &t.join("link-target/y")),
            "smb.conf shares beside it"
        );
        std::fs::write(t.join("us/two"), "comment=no path\n").unwrap();
        assert!(
            occupied(&mut f, &t.join("elsewhere")),
            "a usershare without a path"
        );
        std::fs::remove_file(t.join("us/two")).unwrap();
        // SAFETY: getuid only reads the caller's uid.
        if unsafe { getuid() } != 0 {
            let three = t.join("us/three");
            std::fs::write(&three, "path=/x\n").unwrap();
            std::fs::set_permissions(&three, std::fs::Permissions::from_mode(0o000)).unwrap();
            assert!(
                occupied(&mut f, &t.join("elsewhere")),
                "an unreadable usershare"
            );
            std::fs::remove_file(&three).unwrap();
            std::fs::remove_file(t.join("us/one")).unwrap();
            std::fs::set_permissions(t.join("us"), std::fs::Permissions::from_mode(0o000)).unwrap();
            let disabled = occupied(&mut f, &t.join("elsewhere"));
            f.us_max = "100".into();
            let enabled = occupied(&mut f, &t.join("elsewhere"));
            std::fs::set_permissions(t.join("us"), std::fs::Permissions::from_mode(0o755)).unwrap();
            assert!(
                !disabled,
                "an unlistable directory with usershares disabled vetoed"
            );
            assert!(
                enabled,
                "an unlistable directory with usershares enabled did not keep everything"
            );
        }
        std::fs::remove_dir_all(&t).unwrap();
    }

    extern "C" {
        fn getuid() -> u32;
    }
}
