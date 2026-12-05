//! `/etc/cel/watchdog.conf`, written by `sudo cel steward guard install`:
//!
//! ```text
//! # comment
//! owner=<user name>
//! uid=<that user's uid>
//! cel_root=<absolute path of the owner's checkout>
//! ```
//!
//! It is the only file the tick reads, so it is read only when it, and every
//! folder above it, is owned by root (or, in the suite's fake root, by the
//! user playing root) and writable by nobody else. A symlink is refused.

use crate::sys::System;
use std::fs::{self, File};
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::Path;

pub const PATH: &str = "/etc/cel/watchdog.conf";
const PASSWD: &str = "/etc/passwd";

#[derive(Debug, PartialEq)]
pub struct Conf {
    pub owner: String,
    pub uid: u32,
    pub cel_root: String,
}

/// The config, read only if root's, and only if /etc/passwd agrees that
/// `owner` has `uid`: a config naming one user and another's uid is refused.
pub fn load(sys: &System) -> Result<Conf, String> {
    let path = sys.path(PATH);
    let text = read_trusted(&path, &sys.root, sys.euid)?;
    let conf = parse(&text).map_err(|e| format!("{}: {e}", path.display()))?;
    let passwd = read_trusted(&sys.path(PASSWD), &sys.root, sys.euid)?;
    check_passwd(&passwd, &conf)?;
    Ok(conf)
}

/// `owner`'s line in /etc/passwd (name:password:uid:…) must carry `uid`.
pub fn check_passwd(passwd: &str, conf: &Conf) -> Result<(), String> {
    let line = passwd
        .lines()
        .map(|l| l.split(':').collect::<Vec<_>>())
        .find(|f| f.first() == Some(&conf.owner.as_str()))
        .ok_or_else(|| format!("no user {} in {PASSWD}", conf.owner))?;
    match line.get(2).and_then(|u| u.parse::<u32>().ok()) {
        Some(u) if u == conf.uid => Ok(()),
        Some(u) => Err(format!(
            "{PASSWD} gives {} uid {u}, the config says {} - refused",
            conf.owner, conf.uid
        )),
        None => Err(format!("{PASSWD}: no uid for {}", conf.owner)),
    }
}

/// Owned by root or `euid`, and not writable by group or others.
fn trusted_owner(meta: &fs::Metadata, euid: u32) -> bool {
    (meta.uid() == 0 || meta.uid() == euid) && meta.mode() & 0o022 == 0
}

/// Reads `path` only if it and every folder from it up to `root` are trusted.
/// The file is opened, then its descriptor's inode is checked against the
/// checked path, so nothing can be swapped in between.
pub fn read_trusted(path: &Path, root: &Path, euid: u32) -> Result<String, String> {
    let shown = path.display();
    let meta = fs::symlink_metadata(path).map_err(|e| format!("cannot read {shown}: {e}"))?;
    if !meta.file_type().is_file() {
        return Err(format!("{shown} is not a regular file"));
    }
    if !trusted_owner(&meta, euid) {
        return Err(format!(
            "{shown} must be owned by root and writable by no one else (owner {}, mode {:o})",
            meta.uid(),
            meta.mode() & 0o7777
        ));
    }
    let mut dir = path.parent();
    while let Some(d) = dir {
        let m = fs::symlink_metadata(d).map_err(|e| format!("cannot read {}: {e}", d.display()))?;
        if !m.file_type().is_dir() || !trusted_owner(&m, euid) {
            return Err(format!(
                "{} must be a folder owned by root and writable by no one else",
                d.display()
            ));
        }
        if d == root {
            break;
        }
        dir = d.parent();
    }
    let mut file = File::open(path).map_err(|e| format!("cannot open {shown}: {e}"))?;
    let opened = file
        .metadata()
        .map_err(|e| format!("cannot read {shown}: {e}"))?;
    if opened.ino() != meta.ino() || opened.dev() != meta.dev() {
        return Err(format!("{shown} changed while it was checked"));
    }
    let mut text = String::new();
    file.read_to_string(&mut text)
        .map_err(|e| format!("cannot read {shown}: {e}"))?;
    Ok(text)
}

fn valid_owner(s: &str) -> bool {
    let mut chars = s.chars();
    matches!(chars.next(), Some(c) if c.is_ascii_lowercase() || c == '_')
        && s.len() <= 32
        && chars
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '_' | '-' | '.'))
}

pub fn parse(text: &str) -> Result<Conf, String> {
    let (mut owner, mut uid, mut cel_root) = (None, None, None);
    for (n, line) in text.lines().enumerate() {
        let line = line.trim_end();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            return Err(format!("line {}: want key=value", n + 1));
        };
        let slot = match key {
            "owner" => &mut owner,
            "uid" => &mut uid,
            "cel_root" => &mut cel_root,
            _ => return Err(format!("line {}: unknown key {key:?}", n + 1)),
        };
        if slot.replace(value.to_string()).is_some() {
            return Err(format!("line {}: {key} given twice", n + 1));
        }
    }
    let owner = owner.ok_or("owner= is missing")?;
    if !valid_owner(&owner) {
        return Err(format!("owner {owner:?} is not a user name"));
    }
    let uid: u32 = uid
        .ok_or("uid= is missing")?
        .parse()
        .map_err(|_| "uid is not a number".to_string())?;
    if uid == 0 {
        return Err("the owner is never root (uid 0)".into());
    }
    let cel_root = cel_root.ok_or("cel_root= is missing")?;
    if !cel_root.starts_with('/')
        || cel_root.chars().any(char::is_control)
        || cel_root.split('/').any(|c| c == "..")
        || cel_root.contains('=')
    {
        return Err(format!(
            "cel_root {cel_root:?} is not a plain absolute path"
        ));
    }
    Ok(Conf {
        owner,
        uid,
        cel_root,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;

    const GOOD: &str = "# written by sudo cel watchdog install\nowner=alice\nuid=1000\ncel_root=/home/alice/celestial\n";

    #[test]
    fn parses_the_three_keys() {
        assert_eq!(
            parse(GOOD).unwrap(),
            Conf {
                owner: "alice".into(),
                uid: 1000,
                cel_root: "/home/alice/celestial".into()
            }
        );
    }

    #[test]
    fn refuses_anything_else() {
        for (bad, why) in [
            ("owner=alice\nuid=1000\n", "missing cel_root"),
            (
                "owner=alice\nuid=1000\ncel_root=/c\nextra=1\n",
                "unknown key",
            ),
            (
                "owner=alice\nowner=bob\nuid=1000\ncel_root=/c\n",
                "duplicate",
            ),
            ("owner=alice\nuid=0\ncel_root=/c\n", "root owner"),
            ("owner=alice\nuid=x\ncel_root=/c\n", "uid not a number"),
            ("owner=Alice;rm\nuid=1000\ncel_root=/c\n", "bad user name"),
            (
                "owner=alice\nuid=1000\ncel_root=relative\n",
                "relative cel_root",
            ),
            ("owner=alice\nuid=1000\ncel_root=/a/../etc\n", "dot-dot"),
            ("owner=alice\nuid=1000\ncel_root\n", "no ="),
            ("owner=alice\nuid=1000\ncel_root=/a=b\n", "= in cel_root"),
        ] {
            assert!(parse(bad).is_err(), "accepted {why}: {bad:?}");
        }
    }

    #[test]
    fn the_owner_and_uid_must_agree_with_passwd() {
        let c = parse(GOOD).unwrap();
        let pw = "root:x:0:0::/root:/bin/sh\nalice:x:1000:1000::/home/alice:/bin/bash\nbob:x:1001:1001::/home/bob:/bin/bash\n";
        assert!(check_passwd(pw, &c).is_ok());
        let swapped = Conf {
            uid: 1001,
            ..parse(GOOD).unwrap()
        };
        assert!(check_passwd(pw, &swapped).is_err());
        let nobody = "root:x:0:0::/root:/bin/sh\n";
        assert!(check_passwd(nobody, &c).is_err());
        // a prefix of the name is not the name
        assert!(check_passwd("alicex:x:1000:1000::/:/bin/sh\n", &c).is_err());
    }

    struct Tree(PathBuf);
    impl Tree {
        fn new(tag: &str) -> Tree {
            let root =
                std::env::temp_dir().join(format!("cel-wd-conf-{tag}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(root.join("etc/cel")).unwrap();
            for d in ["", "etc", "etc/cel"] {
                fs::set_permissions(root.join(d), fs::Permissions::from_mode(0o755)).unwrap();
            }
            let f = root.join("etc/cel/watchdog.conf");
            fs::write(&f, GOOD).unwrap();
            fs::set_permissions(&f, fs::Permissions::from_mode(0o644)).unwrap();
            Tree(root)
        }
        fn conf(&self) -> PathBuf {
            self.0.join("etc/cel/watchdog.conf")
        }
        fn euid(&self) -> u32 {
            fs::metadata(&self.0).unwrap().uid()
        }
    }
    impl Drop for Tree {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn reads_a_file_only_its_owner_can_write() {
        let t = Tree::new("ok");
        assert_eq!(read_trusted(&t.conf(), &t.0, t.euid()).unwrap(), GOOD);
    }

    #[test]
    fn refuses_a_file_others_can_write() {
        let t = Tree::new("mode");
        fs::set_permissions(t.conf(), fs::Permissions::from_mode(0o664)).unwrap();
        assert!(read_trusted(&t.conf(), &t.0, t.euid()).is_err());
    }

    #[test]
    fn refuses_a_file_another_user_owns() {
        let t = Tree::new("owner");
        let other = t.euid().wrapping_add(1).max(1);
        if t.euid() != 0 {
            assert!(read_trusted(&t.conf(), &t.0, other).is_err());
        }
    }

    #[test]
    fn refuses_a_folder_others_can_write() {
        let t = Tree::new("dir");
        fs::set_permissions(t.0.join("etc"), fs::Permissions::from_mode(0o777)).unwrap();
        assert!(read_trusted(&t.conf(), &t.0, t.euid()).is_err());
    }

    #[test]
    fn refuses_a_symlink() {
        let t = Tree::new("link");
        let real = t.0.join("etc/cel/real.conf");
        fs::rename(t.conf(), &real).unwrap();
        std::os::unix::fs::symlink(&real, t.conf()).unwrap();
        assert!(read_trusted(&t.conf(), &t.0, t.euid()).is_err());
    }
}
