use super::*;
use cel_proc::procfs::euid;
use std::collections::HashMap;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::PathBuf;
use std::process::Command;

/// A fixture folder, removed (its unreadable parts made readable first) when the test ends.
struct Dir(PathBuf);

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = Command::new("chmod")
            .args(["-R", "u+rwx"])
            .arg(&self.0)
            .status();
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn fixture(tag: &str) -> Dir {
    let p = std::env::temp_dir().join(format!("cel-gc-scratch-{}-{tag}", std::process::id()));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    Dir(p)
}

/// A folder with one file of `bytes` bytes in it.
fn folder(path: &Path, bytes: usize) {
    fs::create_dir_all(path).unwrap();
    fs::write(path.join("file.txt"), vec![b'x'; bytes]).unwrap();
}

/// Sets every entry under `path` to `days` days older than now (plus an hour, so the
/// boundary is clearly past). A link's own time is set with `touch -h`, never its target's.
fn age(path: &Path, days: u64) {
    let when = SystemTime::now() - Duration::from_secs(days * 86_400 + 3_600);
    let secs = when
        .duration_since(SystemTime::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let mut stack = vec![path.to_path_buf()];
    while let Some(p) = stack.pop() {
        let md = fs::symlink_metadata(&p).unwrap();
        if md.file_type().is_symlink() {
            assert!(Command::new("touch")
                .args(["-h", "-d", &format!("@{secs}")])
                .arg(&p)
                .status()
                .unwrap()
                .success());
            continue;
        }
        fs::OpenOptions::new()
            .read(true)
            .open(&p)
            .unwrap()
            .set_modified(when)
            .unwrap();
        if md.is_dir() {
            for e in fs::read_dir(&p).unwrap() {
                stack.push(e.unwrap().path());
            }
        }
    }
}

/// A fake /proc with one process of this user.
fn fake_pid(proc_root: &Path, pid: u32, comm: &str, state: char) -> PathBuf {
    let d = proc_root.join(pid.to_string());
    fs::create_dir_all(&d).unwrap();
    let uid = euid();
    fs::write(
        d.join("status"),
        format!("Name:\t{comm}\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n"),
    )
    .unwrap();
    fs::write(d.join("comm"), format!("{comm}\n")).unwrap();
    fs::write(d.join("mountinfo"), "").unwrap();
    fs::write(
        d.join("stat"),
        format!("{pid} ({comm}) {state} 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n"),
    )
    .unwrap();
    d
}

/// A scratch home with its cel-tmp folder, and the real path of that folder.
fn home_with_root(t: &Dir) -> (PathBuf, PathBuf) {
    let home = t.0.join("home");
    let root = home.join(ROOT);
    fs::create_dir_all(&root).unwrap();
    let real = fs::canonicalize(&root).unwrap();
    (home, real)
}

/// The Samba export list a test names: None when it cannot be named.
struct Exports(Option<Vec<String>>);

impl Shares for Exports {
    fn samba_shares(&mut self) -> Option<Vec<String>> {
        self.0.clone()
    }
}

/// Exports of a share that is nowhere near the scratch folder.
fn outside() -> Exports {
    Exports(Some(vec!["/elsewhere/exported".to_string()]))
}

fn no_processes(t: &Dir) -> Proc {
    let fp = t.0.join("proc-empty");
    fs::create_dir_all(&fp).unwrap();
    Proc::new(fp)
}

#[test]
fn only_names_cel_makes_for_its_tests_and_probes_match() {
    for ok in [
        "cel-tests.Ab12Cd",
        "cel-chrome-eVmCdw",
        "cel-test-botsession-wXoiiq",
        "cel-test-botsreaders-QqnlOp",
        "cel-test-botsrun-CAg3rK",
        "cel-test-bots-VFZpJP",
        "cel-test-risk-media-8OUYOl",
        "cel-test-risk-broken-zz9Zz9",
        "cel-test-risk-branches-6jKhjg",
        "cel-test-pv-state-jkwf03",
        "cel-gateway-door-busy-787580",
        "cel-gateway-door-dropped-770969",
        "cel-sbx-test-9fe4946f6a11",
        "cel-example-1",
        "cel-gc-procs-4242-tag",
        "cel-proc-4242-7",
    ] {
        assert!(name_family(ok).is_some(), "{ok} is cel's own name");
    }
    for no in [
        "cel-tests.Ab12C",
        "cel-tests.Ab12Cd.bundle",
        "cel-tests.Ab12Cd/x",
        "org.chromium.Chromium.FS8oY0",
        "tmp.jeI88eMY8p",
        "b100-proof.sh",
        "botsession",
        "bots-VFZpJP2",
        "botsession-wXoiiq",
        "bots-VFZpJP",
        "pv-state-jkwf03",
        "cel-mail-backup-261223",
        "cel-suite-1000.lock",
        "cel-offload-4242-name.bundle",
        "cel-ok",
        "cel-",
        "notes",
    ] {
        assert!(name_family(no).is_none(), "{no} is not cel's to sweep");
    }
}

#[test]
fn an_old_unused_folder_goes_and_a_young_one_stays_and_a_dry_run_only_lists() {
    let t = fixture("old-young");
    let (home, real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 10);
    age(&root.join("cel-tests.OLD001"), 2);
    folder(&root.join("cel-tests.YOUNG1"), 10);
    let proc = no_processes(&t);

    let dry = sweep(
        &home,
        &proc,
        euid(),
        SystemTime::now(),
        true,
        &mut outside(),
    );
    assert_eq!(
        dry.removed,
        vec![Removed {
            name: "cel-tests.OLD001".into(),
            bytes: 10,
            reason: "untouched for 2 days, no process of yours holds it".into(),
        }]
    );
    assert_eq!(
        dry.kept,
        vec![(
            "cel-tests.YOUNG1".to_string(),
            "changed within the last day".to_string()
        )]
    );
    assert!(
        root.join("cel-tests.OLD001").exists(),
        "a dry run removes nothing"
    );

    let real_run = sweep(
        &home,
        &proc,
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert_eq!(real_run.removed.len(), 1);
    assert!(!root.join("cel-tests.OLD001").exists());
    assert!(root.join("cel-tests.YOUNG1").exists());
    assert!(real.join("cel-tests.YOUNG1").is_dir());
}

#[test]
fn a_hold_by_cwd_root_open_file_or_mapped_file_keeps_the_folder_and_names_it() {
    let t = fixture("holds");
    let (home, real) = home_with_root(&t);
    let root = home.join(ROOT);
    for n in [
        "cel-tests.CWD001",
        "cel-tests.ROOT01",
        "cel-tests.FD0001",
        "cel-tests.MAP001",
        "cel-tests.FREE01",
    ] {
        folder(&root.join(n), 4);
        age(&root.join(n), 3);
    }
    let fp = t.0.join("proc");
    let p = fake_pid(&fp, 4242, "sleep", 'S');
    symlink(real.join("cel-tests.CWD001"), p.join("cwd")).unwrap();
    symlink(real.join("cel-tests.ROOT01"), p.join("root")).unwrap();
    fs::create_dir(p.join("fd")).unwrap();
    // a file deleted while open still holds its folder: the kernel's " (deleted)" is stripped
    symlink(real.join("cel-tests.FD0001/file.txt"), p.join("fd/3")).unwrap();
    fs::write(
        p.join("maps"),
        format!(
            "7f00-7f10 r--p 00000000 08:01 42 {}/cel-tests.MAP001/lib.so (deleted)\n\
             7f10-7f20 rw-p 00000000 00:00 0 \n\
             7f20-7f30 r--p 00000000 08:01 43                       [heap]\n",
            real.display()
        ),
    )
    .unwrap();

    let s = sweep(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    let kept: HashMap<String, String> = s.kept.into_iter().collect();
    assert_eq!(
        kept["cel-tests.CWD001"],
        "in use: pid 4242 (working directory)"
    );
    assert_eq!(kept["cel-tests.ROOT01"], "in use: pid 4242 (root)");
    assert_eq!(kept["cel-tests.FD0001"], "in use: pid 4242 (open file)");
    assert_eq!(kept["cel-tests.MAP001"], "in use: pid 4242 (mapped file)");
    assert_eq!(
        s.removed
            .iter()
            .map(|r| r.name.as_str())
            .collect::<Vec<_>>(),
        ["cel-tests.FREE01"]
    );
    assert!(root.join("cel-tests.CWD001").is_dir());
}

#[test]
fn a_process_that_exited_or_is_a_zombie_holds_nothing() {
    let t = fixture("zombie");
    let (home, real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.DEAD01"), 4);
    age(&root.join("cel-tests.DEAD01"), 2);
    let fp = t.0.join("proc");
    let z = fake_pid(&fp, 77, "sh", 'Z');
    symlink(real.join("cel-tests.DEAD01"), z.join("cwd")).unwrap();
    let s = sweep(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert!(s.kept.is_empty(), "a zombie's cwd is no hold: {:?}", s.kept);
    assert_eq!(s.removed.len(), 1);
}

/// A Samba worker of this user that cannot be read: its cwd is a plain file, not a link.
fn unreadable_smbd(fp: &Path) {
    let p = fake_pid(fp, 6161, "smbd[client]", 'S');
    fs::write(p.join("cwd"), "not a link").unwrap();
}

#[test]
fn an_unreadable_samba_worker_exporting_elsewhere_keeps_nothing_back() {
    let t = fixture("smbd-outside");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    let fp = t.0.join("proc");
    unreadable_smbd(&fp);
    let s = sweep(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert_eq!(
        s.removed
            .iter()
            .map(|r| r.name.as_str())
            .collect::<Vec<_>>(),
        ["cel-tests.OLD001"]
    );
}

#[test]
fn an_unreadable_samba_worker_whose_exports_cannot_be_named_keeps_every_folder() {
    let t = fixture("smbd-unknown");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    let fp = t.0.join("proc");
    unreadable_smbd(&fp);
    let s = sweep(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut Exports(None),
    );
    assert!(s.removed.is_empty());
    assert!(
        s.kept[0].1.starts_with("proof unreadable: "),
        "{:?}",
        s.kept
    );
}

#[test]
fn an_unreadable_samba_worker_exporting_the_scratch_folder_keeps_every_folder() {
    let t = fixture("smbd-inside");
    let (home, real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    let fp = t.0.join("proc");
    unreadable_smbd(&fp);
    let exported = real.to_string_lossy().into_owned();
    let s = sweep(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut Exports(Some(vec![exported])),
    );
    assert!(s.removed.is_empty());
    assert!(
        s.kept[0].1.starts_with("proof unreadable: "),
        "{:?}",
        s.kept
    );
}

#[test]
fn a_process_whose_proof_cannot_be_read_keeps_every_folder() {
    let t = fixture("unreadable-proof");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    folder(&root.join("cel-tests.OLD002"), 4);
    age(&root.join("cel-tests.OLD002"), 2);
    let fp = t.0.join("proc");
    let p = fake_pid(&fp, 5555, "sleep", 'R');
    // a cwd that is a plain file, not a link: the kernel would never show it so; it cannot be read
    fs::write(p.join("cwd"), "not a link").unwrap();

    let s = sweep(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert!(
        s.removed.is_empty(),
        "nothing is provably unused: {:?}",
        s.removed
    );
    for (_, why) in &s.kept {
        assert!(why.starts_with("proof unreadable: "), "{why}");
    }
    assert_eq!(s.kept.len(), 2);
    assert!(root.join("cel-tests.OLD001").is_dir());
}

#[test]
fn a_folder_with_a_part_that_cannot_be_read_is_kept_and_the_rest_are_not() {
    if euid() == 0 {
        return; // root reads through any mode; the case needs an ordinary user
    }
    let t = fixture("unreadable-part");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.LOCKED"), 4);
    let locked = root.join("cel-tests.LOCKED/inner");
    folder(&locked, 4);
    age(&root.join("cel-tests.LOCKED"), 2);
    // aged first: a directory that cannot be read cannot be opened to age it either
    fs::set_permissions(&locked, fs::Permissions::from_mode(0o000)).unwrap();
    folder(&root.join("cel-tests.PLAIN1"), 4);
    age(&root.join("cel-tests.PLAIN1"), 2);

    let s = sweep(
        &home,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert_eq!(
        s.removed
            .iter()
            .map(|r| r.name.as_str())
            .collect::<Vec<_>>(),
        ["cel-tests.PLAIN1"]
    );
    let why = &s.kept[0].1;
    assert!(
        s.kept[0].0 == "cel-tests.LOCKED" && why.starts_with("cannot be read ("),
        "{why}"
    );
}

#[test]
fn a_link_inside_is_not_followed_and_a_link_named_like_a_folder_is_kept() {
    let t = fixture("links");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    // the link points at a folder outside cel-tmp whose file is young: followed, it would keep
    // the folder; not followed, it is aged as a link and the folder goes.
    let target = t.0.join("outside");
    folder(&target, 8);
    folder(&root.join("cel-tests.LINKED"), 4);
    symlink(&target, root.join("cel-tests.LINKED/out")).unwrap();
    age(&root.join("cel-tests.LINKED"), 2);
    // a cel-named link at the top is never followed or removed
    symlink(&target, root.join("cel-tests.TOPLNK")).unwrap();
    age(&root.join("cel-tests.TOPLNK"), 2);

    let s = sweep(
        &home,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert_eq!(
        s.removed
            .iter()
            .map(|r| r.name.as_str())
            .collect::<Vec<_>>(),
        ["cel-tests.LINKED"]
    );
    assert_eq!(
        s.kept,
        vec![(
            "cel-tests.TOPLNK".to_string(),
            "a link, not followed".to_string()
        )]
    );
    assert!(
        target.join("file.txt").is_file(),
        "the link's target is never removed"
    );
    assert!(fs::symlink_metadata(root.join("cel-tests.TOPLNK")).is_ok());
}

#[test]
fn an_unrelated_folder_and_plain_files_are_never_touched() {
    let t = fixture("unrelated");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("agent-notes"), 4);
    age(&root.join("agent-notes"), 9);
    fs::write(root.join("b100-proof.sh"), "echo\n").unwrap();
    fs::write(root.join("cel-tests.PLAIN1"), "a file, not a folder\n").unwrap();
    age(&root.join("cel-tests.PLAIN1"), 9);
    let s = sweep(
        &home,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert_eq!(s, Sweep::default());
    assert!(root.join("agent-notes/file.txt").is_file());
    assert!(root.join("b100-proof.sh").is_file());
    assert!(root.join("cel-tests.PLAIN1").is_file());
}

#[test]
fn a_missing_or_linked_root_is_nothing_to_sweep() {
    let t = fixture("no-root");
    assert_eq!(
        sweep(
            &t.0.join("none"),
            &no_processes(&t),
            euid(),
            SystemTime::now(),
            false,
            &mut outside()
        ),
        Sweep::default()
    );
    let home = t.0.join("linked-home");
    fs::create_dir_all(home.join(".cache")).unwrap();
    folder(&t.0.join("elsewhere"), 4);
    symlink(t.0.join("elsewhere"), home.join(ROOT)).unwrap();
    let s = sweep(
        &home,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert!(s.removed.is_empty() && s.kept.is_empty());
    assert!(s
        .note
        .as_deref()
        .unwrap_or("")
        .contains("is a link, not swept"));
    assert!(t.0.join("elsewhere/file.txt").is_file());
}

#[test]
fn a_real_process_with_its_cwd_in_a_folder_keeps_it() {
    let t = fixture("real-proc");
    let (home, real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-chrome-BUSY01"), 4);
    age(&root.join("cel-chrome-BUSY01"), 2);
    let mut child = Command::new("sleep")
        .arg("30")
        .current_dir(real.join("cel-chrome-BUSY01"))
        .spawn()
        .unwrap();
    let s = sweep(
        &home,
        &Proc::default(),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    let _ = child.kill();
    let _ = child.wait();
    assert!(
        s.removed.is_empty(),
        "a folder with a live cwd is never removed: {:?}",
        s.removed
    );
    let why = &s
        .kept
        .iter()
        .find(|(n, _)| n == "cel-chrome-BUSY01")
        .expect("kept")
        .1;
    // this box's own unreadable processes (if any) also keep it; the hold itself names the child
    assert!(
        why == &format!("in use: pid {} (working directory)", child.id())
            || why.starts_with("proof unreadable: "),
        "{why}"
    );
    assert!(root.join("cel-chrome-BUSY01").is_dir());
}

#[test]
fn a_mapped_path_is_the_sixth_field_and_only_a_path() {
    assert_eq!(
        map_path("7f00-7f01 r--p 00000000 08:01 42   /tmp/a b/c.so"),
        Some("/tmp/a b/c.so")
    );
    assert_eq!(map_path("7f10-7f20 rw-p 00000000 00:00 0 "), None);
    assert_eq!(
        map_path("7f20-7f30 r--p 00000000 08:01 43                       [heap]"),
        None
    );
}

/// Every `cel-` folder a Rust test makes under `temp_dir()` is in RUST_TEMPLATES, and every listed
/// prefix is still made by some test. A new test whose folder is not listed fails here, so the
/// sweep cannot leave it behind unknowingly. The scan reads rust/crates, but not scratch.rs, which holds the list.
#[test]
fn every_rust_test_folder_prefix_is_listed_and_every_listed_one_is_made() {
    let mut found: Vec<String> = Vec::new();
    let mut stack = vec![Path::new(env!("CARGO_MANIFEST_DIR")).join("..")];
    while let Some(d) = stack.pop() {
        for e in fs::read_dir(&d).unwrap().flatten() {
            let p = e.path();
            if p.is_dir() {
                if e.file_name() != "target" {
                    stack.push(p);
                }
            } else if p.extension().is_some_and(|x| x == "rs")
                && !p.ends_with("cel-gc/src/scratch.rs")
            {
                let src = fs::read_to_string(&p).unwrap();
                let lines: Vec<&str> = src.lines().collect();
                for (i, l) in lines.iter().enumerate() {
                    if !l.contains("temp_dir()") {
                        continue;
                    }
                    let window = lines[i..lines.len().min(i + 5)].join("\n");
                    if let Some(at) = window.find("\"cel-") {
                        let lit = &window[at + 1..];
                        let full = &lit[..lit.find('"').unwrap_or(lit.len())];
                        // the bare "cel-" is this scan's own search string; a file's name (.md, .bundle) is not a folder
                        let file = full.rsplit('}').next().is_some_and(|t| t.contains('.'));
                        if full != "cel-" && !file {
                            found.push(full.to_string());
                        }
                    }
                }
            }
        }
    }
    found.sort();
    found.dedup();
    let unlisted: Vec<&String> = found
        .iter()
        .filter(|f| !super::RUST_TEMPLATES.contains(&f.as_str()))
        .collect();
    assert!(
        unlisted.is_empty(),
        "made by a Rust test but not in RUST_TEMPLATES: {unlisted:?}"
    );
    let unmade: Vec<&&str> = super::RUST_TEMPLATES
        .iter()
        .filter(|p| !found.iter().any(|f| f == *p))
        .collect();
    assert!(
        unmade.is_empty(),
        "in RUST_TEMPLATES but no Rust test makes them: {unmade:?}"
    );
}

/// A folder is a Rust test's only when it starts with a listed prefix and then has what the test
/// appends (a pid, a tag, 12 hex). Names of the same look that cel does not make are not swept.
#[test]
fn a_rust_test_folder_is_a_listed_prefix_then_what_the_test_appends() {
    for n in [
        "cel-gc-procs-1234-tag",
        "cel-a2a-runs-99-name_x",
        "cel-relay-tag-99",
        "cel-index-cache-0123456789ab",
        "cel-gc-state-42",
    ] {
        assert_eq!(name_family(n), Some("rust test"), "{n}");
    }
    for n in [
        "cel-mock-2",
        "cel-notes-261223",
        "cel-gc-notes-261223",
        "cel-gc-state-notes",
        "cel-gc-state-1-2-3-4",
        "cel-index-cache-notes",
        "cel-gc-state-42.md",
        "cel-gc-state-",
        "cel-mail-backup-261223",
        "cel-gc-state-42-backup",
        "bots-config",
        "cel-test-bots-config-extra",
    ] {
        assert_eq!(name_family(n), None, "{n}");
    }
}

/// Every listed format puts its pid last, or before words only (a tag or a name the test passes).
#[test]
fn every_listed_format_has_its_pid_last_or_before_only_words() {
    for t in super::RUST_TEMPLATES {
        let ps = pieces(t);
        let last = ps
            .iter()
            .rposition(|p| *p == Piece::Pid)
            .unwrap_or_else(|| panic!("{t} has no pid"));
        for p in &ps[last + 1..] {
            assert!(
                *p == Piece::Word || *p == Piece::Text("-"),
                "{t}: only a word may follow its pid"
            );
        }
    }
}

/// A node test's folder is its marker, a test name and six characters; a name that is not
/// the marker is not one of cel's, however it looks.
#[test]
fn a_node_test_folder_needs_the_cel_test_marker() {
    assert_eq!(name_family("cel-test-bots-abc123"), Some("node test"));
    assert_eq!(name_family("bots-config"), None);
    assert_eq!(name_family("pv-state-backup"), None);
}

/// A file a process holds through a link outside the scratch folder: no path under the folder
/// shows it, only its identity does, so the folder stays.
#[test]
fn a_process_holding_a_folder_file_through_a_link_outside_it_keeps_the_folder() {
    let t = fixture("ident");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    let outside_dir = t.0.join("outside");
    fs::create_dir_all(&outside_dir).unwrap();
    let held = outside_dir.join("held.txt");
    fs::hard_link(root.join("cel-tests.OLD001/file.txt"), &held).unwrap();
    let mut child = Command::new("sh")
        .arg("-c")
        .arg(format!("exec 3<'{}'; exec sleep 30", held.display()))
        .spawn()
        .unwrap();
    // the shell opens its descriptor before it runs sleep: wait until the descriptor is there
    let fd = PathBuf::from(format!("/proc/{}/fd/3", child.id()));
    for _ in 0..300 {
        if fs::metadata(&fd).is_ok() {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let s = sweep(
        &home,
        &Proc::default(),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    let pid = child.id();
    let _ = child.kill();
    let _ = child.wait();
    assert!(s.removed.is_empty(), "{s:?}");
    let want = format!("in use: pid {pid} (open file)");
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| n == "cel-tests.OLD001" && *why == want),
        "want {want}: {s:?}"
    );
    assert!(root.join("cel-tests.OLD001").is_dir());
}

#[test]
fn a_mount_line_gives_its_device_root_point_and_type_with_octal_escapes() {
    let (dev, root, point, fstype) =
        parse_mountinfo("36 35 98:0 /mnt/a\\040b /data rw,relatime shared:1 - ext4 /dev/sda1 rw")
            .unwrap();
    assert_eq!(
        (dev.as_str(), root.as_str(), point.as_str(), fstype.as_str()),
        ("98:0", "/mnt/a b", "/data", "ext4")
    );
}

/// A subtree mount holds a folder when its source overlaps the folder's path in its filesystem and
/// it is on the folder's device, or is btrfs or overlay; a source elsewhere on the same device
/// (a bind of /tmp, say) holds nothing.
#[test]
fn a_subtree_mount_holds_only_where_its_source_overlaps_the_folders_path() {
    let ids = [(2049u64, 5u64)];
    let place = Place {
        dev: (8, 1),
        fs_path: Some("/home/r/cel-tmp/a".into()),
        mount: None,
        own_ns: None,
    };
    let sub = |dev: (u32, u32), fstype: &str, root: &str| Proof {
        subtrees: vec![Subtree {
            pid: 7,
            dev,
            fstype: fstype.into(),
            root: root.into(),
            point: "/x".into(),
            ns: None,
        }],
        ..Default::default()
    };
    let dir = "/r/a";
    assert!(blocked(&sub((8, 1), "ext4", "/home/r"), dir, &ids, &place).is_some());
    assert!(blocked(&sub((8, 1), "ext4", "/tmp"), dir, &ids, &place).is_none());
    assert!(blocked(&sub((8, 2), "ext4", "/home/r"), dir, &ids, &place).is_none());
    assert!(blocked(&sub((0, 40), "btrfs", "/home/r/cel-tmp"), dir, &ids, &place).is_some());
    assert!(blocked(&sub((0, 41), "overlay", "/elsewhere"), dir, &ids, &place).is_none());
    // a sibling folder's bind mount, under the same scratch root, holds nothing here
    let sibling = Place {
        dev: (8, 1),
        fs_path: Some("/home/r/cel-tmp/a".into()),
        mount: None,
        own_ns: None,
    };
    assert!(blocked(
        &sub((8, 1), "ext4", "/home/r/cel-tmp/b"),
        "/home/r/cel-tmp/a",
        &ids,
        &sibling
    )
    .is_none());
}

/// The folder's place is the mount it lies under, with the path it has inside that mount's filesystem.
#[test]
fn a_folder_is_placed_by_the_mount_it_lies_under() {
    let mounts = vec![
        ((8, 1), "/".to_string(), "/".to_string()),
        ((8, 1), "/srv/data".to_string(), "/mnt/data".to_string()),
    ];
    let p = place_of(&mounts, "/mnt/data/cel-tmp/x", 2049, None);
    assert_eq!(p.fs_path.as_deref(), Some("/srv/data/cel-tmp/x"));
    let q = place_of(&mounts, "/home/geoff/x", 2049, None);
    assert_eq!(q.fs_path.as_deref(), Some("/home/geoff/x"));
}

/// A folder a sweep that died left under its moved name is put back and judged like any other.
#[test]
fn a_folder_a_dead_sweep_left_under_its_moved_name_is_put_back_and_judged() {
    let t = fixture("moved");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join(".cel-moved-4294967290-cel-tests.OLD001"), 4);
    age(&root.join(".cel-moved-4294967290-cel-tests.OLD001"), 2);
    let s = sweep(
        &home,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert_eq!(
        s.removed
            .iter()
            .map(|r| r.name.as_str())
            .collect::<Vec<_>>(),
        ["cel-tests.OLD001"],
        "{s:?}"
    );
    assert!(!root.join(".cel-moved-4294967290-cel-tests.OLD001").exists());
}

/// A dry run moves nothing and puts nothing back.
#[test]
fn a_dry_run_leaves_a_moved_folder_where_it_is() {
    let t = fixture("moved-dry");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join(".cel-moved-4294967290-cel-tests.OLD001"), 4);
    age(&root.join(".cel-moved-4294967290-cel-tests.OLD001"), 2);
    let _ = sweep(
        &home,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        true,
        &mut outside(),
    );
    assert!(root.join(".cel-moved-4294967290-cel-tests.OLD001").is_dir());
}

/// A folder a process enters after the first look, while it is moved away, is kept under its own
/// name: the second look sees the process, and nothing is removed on the first look's word.
#[test]
fn a_folder_entered_after_the_first_look_is_kept_under_its_own_name() {
    let t = fixture("entered");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    let mut child = None;
    let s = sweep_checked(
        &home,
        &Proc::default(),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
        &mut |moved: &Path| {
            let moved_dir = fs::read_dir(moved)
                .unwrap()
                .flatten()
                .map(|e| e.path())
                .find(|p| {
                    p.file_name()
                        .is_some_and(|n| n.to_string_lossy().starts_with(".cel-moved-"))
                });
            if let Some(d) = moved_dir {
                child = Some(
                    Command::new("sleep")
                        .arg("30")
                        .current_dir(&d)
                        .spawn()
                        .unwrap(),
                );
            }
        },
    );
    if let Some(mut c) = child {
        let _ = c.kill();
        let _ = c.wait();
    }
    assert!(s.removed.is_empty(), "{s:?}");
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| n == "cel-tests.OLD001" && why.starts_with("in use: pid")),
        "{s:?}"
    );
    assert!(root.join("cel-tests.OLD001").is_dir());
}

/// A folder kept after its move is put back under its name only if that name is still free: a folder
/// that took the name meanwhile is an empty one of someone's, and a rename would replace it silently.
#[test]
fn a_folder_kept_after_its_move_is_not_put_back_over_an_empty_folder_that_took_its_name() {
    let t = fixture("keepback");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    let mut child = None;
    let s = sweep_checked(
        &home,
        &Proc::default(),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
        &mut |dir: &Path| {
            fs::create_dir_all(dir.join("cel-tests.OLD001")).unwrap();
            let moved = fs::read_dir(dir)
                .unwrap()
                .flatten()
                .map(|e| e.path())
                .find(|p| {
                    p.file_name()
                        .is_some_and(|n| n.to_string_lossy().starts_with(".cel-moved-"))
                });
            if let Some(m) = moved {
                child = Some(
                    Command::new("sleep")
                        .arg("30")
                        .current_dir(&m)
                        .spawn()
                        .unwrap(),
                );
            }
        },
    );
    if let Some(mut c) = child {
        let _ = c.kill();
        let _ = c.wait();
    }
    assert_eq!(
        fs::read_dir(root.join("cel-tests.OLD001")).unwrap().count(),
        0,
        "the empty folder that took the name was replaced: {s:?}"
    );
    assert!(
        s.kept
            .iter()
            .any(|(_, why)| why.contains("left as .cel-moved-")),
        "{s:?}"
    );
}

/// A dry run moves nothing, and reports a moved folder that cannot be put back, with why.
#[test]
fn a_moved_folder_that_cannot_be_put_back_is_reported_by_a_dry_run_too() {
    let t = fixture("stuck-dry");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    let moved = ".cel-moved-4294967290-cel-tests.OLD001";
    folder(&root.join(moved), 4);
    age(&root.join(moved), 2);
    fs::create_dir_all(root.join("cel-tests.OLD001")).unwrap();
    let s = sweep(
        &home,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        true,
        &mut outside(),
    );
    assert!(root.join(moved).is_dir(), "a dry run moved a folder: {s:?}");
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| n == moved && why.contains("taken")),
        "{s:?}"
    );
}

/// A moved folder whose pid now runs another program is not the dead sweep's: it is put back and
/// judged like any other, rather than kept for ever.
#[test]
fn a_moved_folder_whose_pid_now_runs_another_program_is_put_back_and_judged() {
    let mut child = Command::new("sleep").arg("30").spawn().unwrap();
    let pid = child.id();
    let t = fixture("reused-pid");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    let moved = format!(".cel-moved-{pid}-cel-tests.OLD001");
    folder(&root.join(&moved), 4);
    age(&root.join(&moved), 2);
    let s = sweep(
        &home,
        &Proc::default(),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    let _ = child.kill();
    let _ = child.wait();
    assert_eq!(
        s.removed
            .iter()
            .map(|r| r.name.as_str())
            .collect::<Vec<_>>(),
        ["cel-tests.OLD001"],
        "{s:?}"
    );
}

/// A fake process of this user, whose mount table is `mountinfo` and whose mount namespace is the file
/// `ns` (processes that share that file share a namespace). It holds nothing else.
fn fake_mount_pid(proc: &Path, pid: u32, mountinfo: &str, ns: &Path) {
    let d = fake_pid(proc, pid, "sh", 'S');
    fs::write(d.join("mountinfo"), mountinfo).unwrap();
    fs::create_dir_all(d.join("ns")).unwrap();
    fs::hard_link(ns, d.join("ns/mnt")).unwrap();
    symlink("/", d.join("cwd")).unwrap();
    symlink("/", d.join("root")).unwrap();
    fs::create_dir_all(d.join("fd")).unwrap();
    fs::write(d.join("maps"), "").unwrap();
}

/// The sweep's own process in a fake /proc: its mount table, its mount namespace and its pid namespace.
fn fake_self(proc: &Path, mountinfo: &str, ns: &Path, pid_ns: &str) {
    fs::create_dir_all(proc.join("self/ns")).unwrap();
    fs::write(proc.join("self/mountinfo"), mountinfo).unwrap();
    fs::hard_link(ns, proc.join("self/ns/mnt")).unwrap();
    symlink(pid_ns, proc.join("self/ns/pid")).unwrap();
}

/// The ordinary mount of HOME: a btrfs subvolume (`/@home/fx`) mounted at the fixture's own folder.
fn home_mount_line(point: &Path) -> String {
    format!(
        "36 35 0:50 /@home/fx {} rw,relatime - btrfs /dev/sda2 rw\n",
        point.display()
    )
}

/// The mount of the folder's own subvolume is the ordinary mount of HOME in this namespace: it holds
/// nothing, so the folder is removed.
#[test]
fn the_ordinary_mount_of_home_holds_nothing() {
    let t = fixture("home-mount");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    let fp = t.0.join("proc");
    let ns_a = t.0.join("ns-a");
    fs::write(&ns_a, "").unwrap();
    let point = fs::canonicalize(&t.0).unwrap();
    let line = home_mount_line(&point);
    fake_self(&fp, &line, &ns_a, FIRST_PID_NS);
    fake_mount_pid(&fp, 77, &line, &ns_a);
    let s = sweep(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert_eq!(
        s.removed
            .iter()
            .map(|r| r.name.as_str())
            .collect::<Vec<_>>(),
        ["cel-tests.OLD001"],
        "{s:?}"
    );
}

/// The same mount in another mount namespace is not known to be HOME's own: the folder stays.
#[test]
fn the_same_mount_of_home_in_another_namespace_keeps_the_folder() {
    let t = fixture("home-mount-other");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    let fp = t.0.join("proc");
    let ns_a = t.0.join("ns-a");
    let ns_b = t.0.join("ns-b");
    fs::write(&ns_a, "").unwrap();
    fs::write(&ns_b, "").unwrap();
    let point = fs::canonicalize(&t.0).unwrap();
    let line = home_mount_line(&point);
    fake_self(&fp, &line, &ns_a, FIRST_PID_NS);
    fake_mount_pid(&fp, 78, &line, &ns_b);
    let s = sweep(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert!(s.removed.is_empty(), "{s:?}");
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| n == "cel-tests.OLD001" && why.contains("bind mount")),
        "{s:?}"
    );
}

/// A bind of the folder itself, in another process's namespace, holds it.
#[test]
fn a_bind_of_the_folder_itself_keeps_it() {
    let t = fixture("bind-folder");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    folder(&root.join("cel-tests.OLD001"), 4);
    age(&root.join("cel-tests.OLD001"), 2);
    let fp = t.0.join("proc");
    let ns_a = t.0.join("ns-a");
    fs::write(&ns_a, "").unwrap();
    let point = fs::canonicalize(&t.0).unwrap();
    let own = home_mount_line(&point);
    let bind = "37 36 0:50 /@home/fx/home/.cache/cel-tmp/cel-tests.OLD001 /elsewhere rw - btrfs /dev/sda2 rw\n";
    fake_self(&fp, &own, &ns_a, FIRST_PID_NS);
    fake_mount_pid(&fp, 79, bind, &ns_a);
    let s = sweep(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert!(s.removed.is_empty(), "{s:?}");
}

/// A sweep inside a pid namespace of its own sees only that namespace's processes: it touches nothing and
/// says why. In the machine's first pid namespace the same folder goes.
#[test]
fn a_sweep_in_a_nested_pid_namespace_refuses_and_says_why() {
    for (pid_ns, swept) in [("pid:[4026532515]", false), (FIRST_PID_NS, true)] {
        let t = fixture(if swept { "first-pid" } else { "nested-pid" });
        let (home, _real) = home_with_root(&t);
        let old = home.join(ROOT).join("cel-tests.OLD001");
        folder(&old, 4);
        age(&old, 2);
        let fp = t.0.join("proc");
        let ns_a = t.0.join("ns-a");
        fs::write(&ns_a, "").unwrap();
        fake_self(&fp, "", &ns_a, pid_ns);
        let s = sweep_here(
            &home,
            &Proc::new(&fp),
            euid(),
            SystemTime::now(),
            false,
            &mut outside(),
        );
        assert_eq!(old.exists(), !swept, "{s:?}");
        assert_eq!(
            s.note
                .as_deref()
                .is_some_and(|n| n.contains("pid namespace")),
            !swept,
            "{s:?}"
        );
    }
}

/// With no scratch folder there is nothing to refuse: gc prints no line, in any namespace.
#[test]
fn a_nested_pid_namespace_says_nothing_when_there_is_no_scratch_folder() {
    let t = fixture("nested-empty");
    let home = t.0.join("bare-home");
    fs::create_dir_all(&home).unwrap();
    let fp = t.0.join("proc");
    let ns_a = t.0.join("ns-a");
    fs::write(&ns_a, "").unwrap();
    fake_self(&fp, "", &ns_a, "pid:[4026532515]");
    let s = sweep_here(
        &home,
        &Proc::new(&fp),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert!(s.note.is_none() && s.removed.is_empty(), "{s:?}");
}

/// A moved folder whose pid is a running cel process (a sweep, this one among them) stays moved, and
/// is reported as such: nothing puts it back while that process runs.
#[test]
fn a_moved_folder_of_a_running_cel_process_stays_moved_and_is_reported() {
    let t = fixture("running-sweep");
    let (home, _real) = home_with_root(&t);
    let root = home.join(ROOT);
    let moved = format!(".cel-moved-{}-cel-tests.OLD001", std::process::id());
    folder(&root.join(&moved), 4);
    age(&root.join(&moved), 2);
    let s = sweep(
        &home,
        &Proc::default(),
        euid(),
        SystemTime::now(),
        false,
        &mut outside(),
    );
    assert!(root.join(&moved).is_dir(), "{s:?}");
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| *n == moved && why.contains("may still be running")),
        "{s:?}"
    );
}

/// The flag's refusals: a filesystem without it answers EINVAL, ENOSYS or EOPNOTSUPP, and only those
/// are "unsupported"; a taken name is EEXIST, and says so.
#[test]
fn renameat2_refusals_are_told_apart() {
    for n in [libc::EINVAL, libc::ENOSYS, libc::EOPNOTSUPP] {
        assert!(
            no_replace_unsupported(&std::io::Error::from_raw_os_error(n)),
            "{n}"
        );
    }
    let taken = std::io::Error::from_raw_os_error(libc::EEXIST);
    assert!(!no_replace_unsupported(&taken));
    assert_eq!(
        no_replace_reason(&taken, "cel-tests.OLD001"),
        "cel-tests.OLD001 is taken"
    );
}

/// A rename that must not replace refuses a taken name, an empty folder included, and moves a folder
/// to a free one.
#[test]
fn rename_noreplace_refuses_a_taken_name_even_an_empty_folder() {
    let t = fixture("rename-noreplace");
    let a = t.0.join("a");
    let b = t.0.join("b");
    let c = t.0.join("c");
    fs::create_dir_all(&a).unwrap();
    fs::create_dir_all(&b).unwrap();
    let e = rename_noreplace(&a, &b).unwrap_err();
    assert_eq!(e.raw_os_error(), Some(libc::EEXIST));
    assert!(a.is_dir() && b.is_dir());
    rename_noreplace(&a, &c).unwrap();
    assert!(!a.exists() && c.is_dir());
}

#[test]
fn the_listing_names_each_folder_with_its_size_and_reason() {
    let s = Sweep {
        removed: vec![Removed {
            name: "cel-tests.OLD001".into(),
            bytes: 1536,
            reason: "untouched for 2 days, no process of yours holds it".into(),
        }],
        kept: vec![
            (
                "cel-tests.YOUNG1".into(),
                "changed within the last day".into(),
            ),
            (
                "cel-tests.YOUNG2".into(),
                "changed within the last day".into(),
            ),
            (
                "cel-chrome-BUSY01".into(),
                "in use: pid 9 (working directory)".into(),
            ),
        ],
        note: None,
    };
    assert_eq!(
        lines(&s, "/h/.cache/cel-tmp", true),
        vec![
            "  would remove /h/.cache/cel-tmp/cel-tests.OLD001 (1.5 KiB): untouched for 2 days, no process of yours holds it",
            "  kept 2 scratch folders changed within the last day",
            "  kept /h/.cache/cel-tmp/cel-chrome-BUSY01: in use: pid 9 (working directory)",
        ]
    );
    assert_eq!(
        lines(&s, "/h/.cache/cel-tmp", false),
        vec!["gc: 1 scratch folder removed from /h/.cache/cel-tmp (1.5 KiB)"]
    );
    assert_eq!(size(0), "0 B");
    assert_eq!(size(3 * 1024 * 1024), "3.0 MiB");
}
