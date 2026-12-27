use super::*;
use cel_proc::procfs::euid;
use std::os::unix::fs::{symlink, PermissionsExt};

/// A fixture folder, removed when the test ends.
struct Dir(PathBuf);

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::process::Command::new("chmod")
            .args(["-R", "u+rwx"])
            .arg(&self.0)
            .status();
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn fixture(tag: &str) -> Dir {
    let p = std::env::temp_dir().join(format!("cel-gc-caches-{}-{tag}", std::process::id()));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    Dir(p)
}

/// A name the cache makes for entry `i`: a content key of 32 hex digits and a checksum.
fn entry_name(i: usize) -> String {
    format!("{i:032x}-{}.json", 100 + i)
}

/// Sets a file's (or folder's) access and modification times to `when`.
fn set_times(path: &Path, when: SystemTime) {
    let f = fs::File::open(path).unwrap();
    f.set_times(fs::FileTimes::new().set_accessed(when).set_modified(when))
        .unwrap();
}

fn days_ago(d: u64) -> SystemTime {
    SystemTime::now() - Duration::from_secs(d * 86_400)
}

/// An entry written now and last read `days` ago.
fn entry(dir: &Path, name: &str, days: u64) {
    fs::write(dir.join(name), "{}\n").unwrap();
    set_times(&dir.join(name), days_ago(days));
}

/// A fake /proc with no process in it, for passes that hold nothing.
fn no_processes(t: &Dir) -> Proc {
    let fp = t.0.join("proc");
    fs::create_dir_all(&fp).unwrap();
    Proc::new(&fp)
}

struct NoShares;

impl Shares for NoShares {
    fn samba_shares(&mut self) -> Option<Vec<String>> {
        Some(Vec::new())
    }
}

/// A fake process of this user with its working directory in `cwd`.
fn fake_holder(t: &Dir, pid: u32, cwd: &Path) -> Proc {
    let fp = t.0.join("proc");
    let d = fp.join(pid.to_string());
    fs::create_dir_all(&d).unwrap();
    let uid = euid();
    fs::write(
        d.join("status"),
        format!("Name:\tsh\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n"),
    )
    .unwrap();
    fs::write(d.join("comm"), "sh\n").unwrap();
    fs::write(d.join("mountinfo"), "").unwrap();
    fs::write(
        d.join("stat"),
        format!("{pid} (sh) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n"),
    )
    .unwrap();
    symlink(cwd, d.join("cwd")).unwrap();
    symlink("/", d.join("root")).unwrap();
    fs::create_dir_all(d.join("fd")).unwrap();
    fs::write(d.join("maps"), "").unwrap();
    Proc::new(&fp)
}

fn names(v: &[Removed]) -> Vec<&str> {
    v.iter().map(|r| r.name.as_str()).collect()
}

fn no_between(_: &Path) {}

#[test]
fn names_the_cache_makes_are_the_only_ones_looked_at() {
    let md5 = "0123456789abcdef0123456789abcdef";
    assert_eq!(kind(&format!("{md5}-42.json")), Some(Kind::Entry));
    assert_eq!(kind("nohash-7.json"), Some(Kind::Entry));
    // the keys before #231: inode-mtime-size-cksum (#43), none-cksum, and the merged pair; and the temp
    // name the old writer gave a file: <entry>.json.tmp.<pid>
    assert_eq!(
        kind("4074283-1789734652-559-2988845073.json"),
        Some(Kind::Entry)
    );
    assert_eq!(kind("none-4136188150.json"), Some(Kind::Entry));
    assert_eq!(
        kind("merged-4074283-1789734652-559-2988845073-none-4136188150.json"),
        Some(Kind::Entry)
    );
    assert_eq!(
        kind("4023566-1791507189-178-2652592701.json.tmp.2181337"),
        Some(Kind::Temp)
    );
    assert_eq!(
        kind(&format!("merged-v5-{md5}-1-nohash-9.json")),
        Some(Kind::Entry)
    );
    assert_eq!(kind(&format!("{md5}-42.json.tmp.Ab3dE9")), Some(Kind::Temp));
    // a memo of a whole path, which may itself end in .json, and its write's temp; not another file with such a start
    assert_eq!(kind("memo-notes.txt"), None);
    assert_eq!(kind("memo-notes.json"), None);
    assert_eq!(kind("memo-%home%ws%w1%workspace.yaml"), Some(Kind::Entry));
    assert_eq!(kind("memo-%home%ws%w1%a.json"), Some(Kind::Entry));
    assert_eq!(
        kind("memo-%home%ws%w1%workspace.yaml.tmp.Ab3dE9"),
        Some(Kind::Temp)
    );
    assert_eq!(
        kind("memo-%home%ws%w1%workspace.yaml.tmp.Ab3d"),
        Some(Kind::Entry)
    );
    for not in [
        "notes.json",
        "readme.txt",
        "0123456789ABCDEF0123456789ABCDEF-42.json",
        "12-34-56.json",
        "none-x.json",
        "merged-v5-only.json",
        &format!("{md5}-42.json.tmp.Ab3d"),
        &format!("{md5}-42.json.tmp.Ab3dE9.lock"),
    ] {
        assert_eq!(kind(not), None, "{not}");
    }
}

#[test]
fn used_yesterday_is_kept_and_a_week_old_entry_goes() {
    let t = fixture("week");
    let dir = t.0.join("yaml-json");
    fs::create_dir_all(&dir).unwrap();
    entry(&dir, &entry_name(1), 1);
    entry(&dir, &entry_name(2), 8);
    let cursor = t.0.join("cursor");
    let p = no_processes(&t);
    let dry = sweep_yaml(
        &dir,
        &cursor,
        &p,
        SystemTime::now(),
        true,
        BOUNDS,
        &mut no_between,
    );
    assert_eq!(names(&dry.sweep.removed), [entry_name(2)], "{dry:?}");
    assert!(
        dir.join(entry_name(2)).exists(),
        "a dry run removes nothing"
    );
    assert!(!cursor.exists(), "a dry run moves no cursor");
    let real = sweep_yaml(
        &dir,
        &cursor,
        &p,
        SystemTime::now(),
        false,
        BOUNDS,
        &mut no_between,
    );
    assert_eq!(names(&real.sweep.removed), [entry_name(2)], "{real:?}");
    assert!(!dir.join(entry_name(2)).exists());
    assert!(dir.join(entry_name(1)).exists());
}

#[test]
fn a_temp_file_goes_once_a_day_old_and_a_young_one_is_a_writer_mid_write() {
    let t = fixture("tmp");
    let dir = t.0.join("yaml-json");
    fs::create_dir_all(&dir).unwrap();
    let old_tmp = format!("{}.tmp.Ab3dE9", entry_name(3));
    let young_tmp = format!("{}.tmp.Zq8wK1", entry_name(4));
    entry(&dir, &old_tmp, 2);
    set_times(&dir.join(&old_tmp), days_ago(2));
    fs::write(dir.join(&young_tmp), "{\"partial").unwrap();
    let p = no_processes(&t);
    let s = sweep_yaml(
        &dir,
        &t.0.join("cursor"),
        &p,
        SystemTime::now(),
        false,
        BOUNDS,
        &mut no_between,
    );
    assert_eq!(names(&s.sweep.removed), [old_tmp.as_str()], "{s:?}");
    assert!(
        dir.join(&young_tmp).exists(),
        "a writer mid-write is not touched"
    );
}

#[test]
fn the_bound_holds_and_successive_passes_go_on_through_the_folder() {
    let t = fixture("bound");
    let dir = t.0.join("yaml-json");
    fs::create_dir_all(&dir).unwrap();
    for i in 0..10 {
        entry(&dir, &entry_name(i), 30);
    }
    let cursor = t.0.join("cursor");
    let p = no_processes(&t);
    let b = Bounds {
        entries: 4,
        budget: Duration::from_secs(3600),
    };
    let mut seen = Vec::new();
    for _ in 0..3 {
        let s = sweep_yaml(
            &dir,
            &cursor,
            &p,
            SystemTime::now(),
            false,
            b,
            &mut no_between,
        );
        assert!(s.examined <= 4, "a pass examines at most its bound: {s:?}");
        seen.push(
            names(&s.sweep.removed)
                .iter()
                .map(|n| n.to_string())
                .collect::<Vec<_>>(),
        );
    }
    let want: Vec<Vec<String>> = vec![
        (0..4).map(entry_name).collect(),
        (4..8).map(entry_name).collect(),
        (8..10).map(entry_name).collect(),
    ];
    assert_eq!(seen, want, "each pass resumes where the last stopped");
    let left = fs::read_dir(&dir).unwrap().count();
    assert_eq!(left, 0);
}

#[test]
fn a_spent_time_budget_still_examines_the_minimum_batch_and_the_cursor_moves_past_it() {
    let t = fixture("budget");
    let dir = t.0.join("yaml-json");
    fs::create_dir_all(&dir).unwrap();
    for i in 0..(MIN_BATCH + 10) {
        entry(&dir, &entry_name(i), 1);
    }
    let cursor = t.0.join("cursor");
    let b = Bounds {
        entries: 100_000,
        budget: Duration::ZERO,
    };
    let s = sweep_yaml(
        &dir,
        &cursor,
        &no_processes(&t),
        SystemTime::now(),
        false,
        b,
        &mut no_between,
    );
    assert_eq!(s.examined, MIN_BATCH);
    assert!(s.cut_by_time);
    assert!(s.sweep.removed.is_empty());
    assert_eq!(
        fs::read_to_string(&cursor).unwrap(),
        format!("{}\n", entry_name(MIN_BATCH - 1))
    );
}

#[test]
fn a_link_named_like_an_entry_is_kept_and_its_target_is_not_followed() {
    let t = fixture("link");
    let dir = t.0.join("yaml-json");
    fs::create_dir_all(&dir).unwrap();
    let target = t.0.join("elsewhere.json");
    fs::write(&target, "{}\n").unwrap();
    set_times(&target, days_ago(30));
    symlink(&target, dir.join(entry_name(5))).unwrap();
    let s = sweep_yaml(
        &dir,
        &t.0.join("cursor"),
        &no_processes(&t),
        SystemTime::now(),
        false,
        BOUNDS,
        &mut no_between,
    );
    assert!(s.sweep.removed.is_empty(), "{s:?}");
    assert!(s
        .sweep
        .kept
        .iter()
        .any(|(n, why)| n == &entry_name(5) && why == "a link, not followed"));
    assert!(target.exists());
}

#[test]
fn a_use_in_the_window_between_the_look_and_the_removal_keeps_the_entry() {
    let t = fixture("window");
    let dir = t.0.join("yaml-json");
    fs::create_dir_all(&dir).unwrap();
    entry(&dir, &entry_name(6), 30);
    // A reader reads the entry after the first look: the entry is moved to its private name, the
    // reader's use lands on it, and the second look must see that use.
    let mut used = |root: &Path| {
        let moved = fs::read_dir(root)
            .unwrap()
            .flatten()
            .find(|e| e.file_name().to_string_lossy().starts_with(MOVED))
            .unwrap()
            .path();
        set_times(&moved, SystemTime::now());
    };
    let s = sweep_yaml(
        &dir,
        &t.0.join("cursor"),
        &no_processes(&t),
        SystemTime::now(),
        false,
        BOUNDS,
        &mut used,
    );
    assert!(s.sweep.removed.is_empty(), "{s:?}");
    assert!(
        dir.join(entry_name(6)).exists(),
        "the entry is put back under its name"
    );
}

#[test]
fn an_entry_a_reader_makes_again_while_gc_holds_it_leaves_no_moved_copy() {
    let t = fixture("remade");
    let dir = t.0.join("yaml-json");
    fs::create_dir_all(&dir).unwrap();
    entry(&dir, &entry_name(7), 30);
    // The reader reads the entry after the first look, then makes it again under its name before the
    // put-back: the moved copy is redundant, since an entry is keyed by its content.
    let mut remade = |root: &Path| {
        let moved = fs::read_dir(root)
            .unwrap()
            .flatten()
            .find(|e| e.file_name().to_string_lossy().starts_with(MOVED))
            .unwrap()
            .path();
        set_times(&moved, SystemTime::now());
        fs::write(root.join(entry_name(7)), "{}\n").unwrap();
    };
    let s = sweep_yaml(
        &dir,
        &t.0.join("cursor"),
        &no_processes(&t),
        SystemTime::now(),
        false,
        BOUNDS,
        &mut remade,
    );
    assert!(s.sweep.removed.is_empty(), "{s:?}");
    assert!(dir.join(entry_name(7)).is_file());
    let left = moved_names(&dir);
    assert!(left.is_empty(), "no moved copy is left behind: {left:?}");
}

#[test]
fn a_moved_copy_left_by_a_killed_sweep_goes_once_its_entry_is_made_again() {
    let t = fixture("leftover");
    let dir = t.0.join("yaml-json");
    fs::create_dir_all(&dir).unwrap();
    // A sweep was killed after moving the entry aside; a reader then made the entry again.
    let moved = dir.join(format!("{MOVED}999999-{}", entry_name(8)));
    fs::write(&moved, "{}\n").unwrap();
    set_times(&moved, days_ago(30));
    entry(&dir, &entry_name(8), 0);
    let cursor = t.0.join("cursor");
    let dry = sweep_yaml(
        &dir,
        &cursor,
        &no_processes(&t),
        SystemTime::now(),
        true,
        BOUNDS,
        &mut no_between,
    );
    assert_eq!(names(&dry.sweep.removed), vec![moved_name(8).as_str()]);
    assert!(moved.exists(), "a dry run removes nothing");
    let s = sweep_yaml(
        &dir,
        &cursor,
        &no_processes(&t),
        SystemTime::now(),
        false,
        BOUNDS,
        &mut no_between,
    );
    assert!(moved_names(&dir).is_empty(), "{s:?}");
    assert!(dir.join(entry_name(8)).is_file());
}

fn moved_names(dir: &Path) -> Vec<String> {
    fs::read_dir(dir)
        .unwrap()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with(MOVED))
        .collect()
}

fn moved_name(i: usize) -> String {
    format!("{MOVED}999999-{}", entry_name(i))
}

#[test]
fn a_registry_that_cannot_be_read_keeps_every_folder() {
    let t = fixture("registry-unreadable");
    let root = t.0.join("cel");
    fs::create_dir_all(root.join("target-review-widget")).unwrap();
    set_times(&root.join("target-review-widget"), days_ago(9));
    let open: Result<BTreeSet<String>, String> = Err("reviewers.json is not a list".into());
    let s = sweep_reviews(
        &root,
        &t.0.join("reviewers.json"),
        &open,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut no_between,
    );
    assert!(s.removed.is_empty());
    assert!(s
        .note
        .as_deref()
        .is_some_and(|n| n.contains("reviewer registry cannot be read")));
    assert!(s
        .kept
        .iter()
        .any(|(n, why)| n == "target-review-widget"
            && why.contains("reviewer registry cannot be read")));
    assert!(root.join("target-review-widget").is_dir());
}

#[test]
fn the_registry_names_the_repos_with_an_open_review_and_refuses_what_is_not_one() {
    let t = fixture("registry");
    let f = t.0.join("reviewers.json");
    assert_eq!(
        open_repos(&f),
        Ok(BTreeSet::new()),
        "a missing file is no review"
    );
    fs::write(
        &f,
        r#"[{"repo":"widget","pane":"p1","pr":12,"workspace":"w"}]"#,
    )
    .unwrap();
    assert_eq!(open_repos(&f), Ok(BTreeSet::from(["widget".to_string()])));
    for bad in [
        "{}",
        "not json",
        r#"[{"repo":"x","pane":"p"}]"#,
        r#"[{"repo":"x","pane":"p","pr":null}]"#,
        r#"[{"pane":"p","pr":3}]"#,
    ] {
        fs::write(&f, bad).unwrap();
        assert!(open_repos(&f).is_err(), "{bad}");
    }
}

#[test]
fn an_open_review_keeps_its_repos_folder_and_an_idle_one_goes_and_the_shared_folders_never_do() {
    let t = fixture("reviews");
    let root = t.0.join("cel");
    let reg = t.0.join("reviewers.json");
    fs::write(&reg, r#"[{"repo":"widget","pane":"p1","pr":12}]"#).unwrap();
    let open = open_repos(&reg);
    for d in [
        "target-review-widget",
        "target-review-idle",
        "target",
        "target-review",
        "target-review-",
        "rt-src",
    ] {
        fs::create_dir_all(root.join(d)).unwrap();
        fs::write(root.join(d).join("x"), "x").unwrap();
        set_times(&root.join(d).join("x"), days_ago(9));
        set_times(&root.join(d), days_ago(9));
    }
    let s = sweep_reviews(
        &root,
        &t.0.join("reviewers.json"),
        &open,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut no_between,
    );
    assert_eq!(names(&s.removed), ["target-review-idle"], "{s:?}");
    assert!(s
        .kept
        .iter()
        .any(|(n, why)| n == "target-review-widget" && why.contains("open review")));
    for shared in ["target", "target-review", "target-review-", "rt-src"] {
        assert!(root.join(shared).is_dir(), "{shared} is never touched");
    }
    assert!(!s
        .kept
        .iter()
        .any(|(n, _)| n.starts_with("target-review-") && n.ends_with('-')));
}

#[test]
fn a_build_folder_under_a_held_cargo_lock_is_kept_and_named_so() {
    let t = fixture("lock-held");
    let root = t.0.join("cel");
    let dir = root.join("target-review-locked");
    fs::create_dir_all(dir.join("debug")).unwrap();
    fs::write(dir.join("debug/.cargo-lock"), "").unwrap();
    set_times(&dir.join("debug/.cargo-lock"), days_ago(9));
    set_times(&dir.join("debug"), days_ago(9));
    set_times(&dir, days_ago(9));
    // The build holds the lock: an exclusive flock on the lock file, as cargo takes it.
    let held = fs::File::open(dir.join("debug/.cargo-lock")).unwrap();
    held.try_lock().unwrap();
    let s = sweep_reviews(
        &root,
        &t.0.join("reviewers.json"),
        &Ok(BTreeSet::new()),
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut no_between,
    );
    assert!(s.removed.is_empty(), "{s:?}");
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| n == "target-review-locked" && why.contains("a build holds")),
        "{s:?}"
    );
    assert!(dir.is_dir());
}

#[test]
fn a_build_that_takes_a_lock_while_gc_looks_keeps_its_folder() {
    let t = fixture("lock-race");
    let root = t.0.join("cel");
    let dir = root.join("target-review-racing");
    fs::create_dir_all(dir.join("debug")).unwrap();
    fs::write(dir.join("debug/.cargo-lock"), "").unwrap();
    set_times(&dir.join("debug/.cargo-lock"), days_ago(9));
    set_times(&dir.join("debug"), days_ago(9));
    set_times(&dir, days_ago(9));
    // A review starts after the first look and takes the lock under the folder's private name.
    let mut taken: Vec<fs::File> = Vec::new();
    let mut start = |r: &Path| {
        let moved = fs::read_dir(r)
            .unwrap()
            .flatten()
            .find(|e| e.file_name().to_string_lossy().starts_with(MOVED))
            .unwrap()
            .path();
        let f = fs::File::open(moved.join("debug/.cargo-lock")).unwrap();
        f.try_lock().unwrap();
        taken.push(f);
    };
    let s = sweep_reviews(
        &root,
        &t.0.join("reviewers.json"),
        &Ok(BTreeSet::new()),
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut start,
    );
    assert!(s.removed.is_empty(), "{s:?}");
    assert!(dir.is_dir(), "the folder is put back under its own name");
}

#[test]
fn a_fresh_write_keeps_the_folder_and_a_process_in_it_keeps_it() {
    let t = fixture("fresh-and-held");
    let root = t.0.join("cel");
    let fresh = root.join("target-review-fresh");
    fs::create_dir_all(&fresh).unwrap();
    fs::write(fresh.join("a"), "x").unwrap();
    let held = root.join("target-review-held");
    fs::create_dir_all(&held).unwrap();
    fs::write(held.join("a"), "x").unwrap();
    set_times(&held.join("a"), days_ago(9));
    set_times(&held, days_ago(9));
    let proc = fake_holder(&t, 4242, &held);
    let s = sweep_reviews(
        &root,
        &t.0.join("reviewers.json"),
        &Ok(BTreeSet::new()),
        &proc,
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut no_between,
    );
    assert!(s.removed.is_empty(), "{s:?}");
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| n == "target-review-fresh" && why.contains("last day")),
        "{s:?}"
    );
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| n == "target-review-held" && why.contains("in use")),
        "{s:?}"
    );
}

#[test]
fn a_dry_run_lists_the_folder_it_would_remove_and_removes_nothing() {
    let t = fixture("dry");
    let root = t.0.join("cel");
    let idle = root.join("target-review-idle");
    fs::create_dir_all(&idle).unwrap();
    fs::write(idle.join("a"), vec![b'x'; 2048]).unwrap();
    set_times(&idle.join("a"), days_ago(9));
    set_times(&idle, days_ago(9));
    let s = sweep_reviews(
        &root,
        &t.0.join("reviewers.json"),
        &Ok(BTreeSet::new()),
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        true,
        &mut NoShares,
        &mut no_between,
    );
    assert_eq!(names(&s.removed), ["target-review-idle"]);
    assert!(idle.is_dir());
    let l = review_lines(&s, "/c", true);
    assert!(
        l.iter()
            .any(|x| x.contains("would remove /c/target-review-idle") && x.contains("KiB")),
        "{l:?}"
    );
}

#[test]
fn an_unreadable_folder_permission_is_kept_not_removed() {
    let t = fixture("unreadable");
    let root = t.0.join("cel");
    let d = root.join("target-review-locked-down");
    fs::create_dir_all(d.join("sub")).unwrap();
    fs::write(d.join("sub/a"), "x").unwrap();
    set_times(&d.join("sub/a"), days_ago(9));
    set_times(&d.join("sub"), days_ago(9));
    set_times(&d, days_ago(9));
    fs::set_permissions(d.join("sub"), fs::Permissions::from_mode(0o000)).unwrap();
    if euid() == 0 {
        // root reads through any mode: the case needs an ordinary user
        fs::set_permissions(d.join("sub"), fs::Permissions::from_mode(0o700)).unwrap();
        return;
    }
    let s = sweep_reviews(
        &root,
        &t.0.join("reviewers.json"),
        &Ok(BTreeSet::new()),
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut no_between,
    );
    assert!(s.removed.is_empty(), "{s:?}");
    fs::set_permissions(d.join("sub"), fs::Permissions::from_mode(0o700)).unwrap();
}

/// A fake /proc whose own pid namespace is one of its own (not the host's), as a container's is.
fn nested_proc(t: &Dir) -> Proc {
    let fp = t.0.join("proc");
    fs::create_dir_all(fp.join("self/ns")).unwrap();
    symlink("pid:[4026532000]", fp.join("self/ns/pid")).unwrap();
    Proc::new(&fp)
}

#[test]
fn a_nested_pid_namespace_says_nothing_when_no_review_folder_is_there() {
    let t = fixture("nested-none");
    let root = t.0.join("cache");
    fs::create_dir_all(root.join("yaml-json")).unwrap();
    let s = sweep_reviews(
        &root,
        &t.0.join("registry.json"),
        &Ok(BTreeSet::new()),
        &nested_proc(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut no_between,
    );
    assert_eq!(s.note, None, "{s:?}");
}

#[test]
fn a_nested_pid_namespace_says_so_when_a_review_folder_would_be_looked_at() {
    let t = fixture("nested-some");
    let root = t.0.join("cache");
    fs::create_dir_all(root.join("target-review-widget")).unwrap();
    let s = sweep_reviews(
        &root,
        &t.0.join("registry.json"),
        &Ok(BTreeSet::new()),
        &nested_proc(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut no_between,
    );
    assert!(
        s.note
            .as_deref()
            .is_some_and(|n| n.contains("pid namespace")),
        "{s:?}"
    );
    assert!(s.removed.is_empty());
}

#[test]
fn an_unreadable_registry_with_a_review_folder_says_so_in_the_note() {
    let t = fixture("registry-note");
    let root = t.0.join("cache");
    fs::create_dir_all(root.join("target-review-widget")).unwrap();
    let s = sweep_reviews(
        &root,
        &t.0.join("registry.json"),
        &Err("not a registry".to_string()),
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut no_between,
    );
    assert!(
        s.note
            .as_deref()
            .is_some_and(|n| n.contains("reviewer registry cannot be read")),
        "{s:?}"
    );
    assert!(s.removed.is_empty());
}

#[test]
fn an_unreadable_registry_says_nothing_when_no_review_folder_is_there() {
    let t = fixture("registry-none");
    let root = t.0.join("cache");
    fs::create_dir_all(root.join("yaml-json")).unwrap();
    let s = sweep_reviews(
        &root,
        &t.0.join("registry.json"),
        &Err("not a registry".to_string()),
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut no_between,
    );
    assert_eq!(s.note, None, "{s:?}");
}

/// An idle build folder of repo `widget`, a day and more untouched, in a cel cache root with a registry beside it.
fn idle_widget(t: &Dir) -> (PathBuf, PathBuf) {
    let root = t.0.join("cel");
    let reg = t.0.join("reviewers.json");
    fs::write(&reg, "[]\n").unwrap();
    let d = root.join("target-review-widget");
    fs::create_dir_all(d.join("debug")).unwrap();
    fs::write(d.join("debug/a"), "x").unwrap();
    set_times(&d.join("debug/a"), days_ago(9));
    set_times(&d.join("debug"), days_ago(9));
    set_times(&d, days_ago(9));
    (root, reg)
}

/// A review of repo `widget` opens while gc looks (after the folder is moved, before the second look): the
/// registry gains its row, and the folder goes back under its name. Red without the registry's second read.
#[test]
fn a_review_that_opens_while_gc_looks_keeps_its_folder_and_it_is_put_back() {
    let t = fixture("review-opens");
    let (root, reg) = idle_widget(&t);
    let before = open_repos(&reg);
    let mut open_now = |_: &Path| {
        fs::write(&reg, r#"[{"repo":"widget","pane":"p1","pr":12}]"#).unwrap();
    };
    let s = sweep_reviews(
        &root,
        &reg,
        &before,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut open_now,
    );
    assert!(s.removed.is_empty(), "{s:?}");
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| n == "target-review-widget" && why.contains("open review")),
        "{s:?}"
    );
    assert!(
        root.join("target-review-widget").is_dir(),
        "the folder is back under its name"
    );
}

/// The registry cannot be read by the second look: the folder stays, and the reason says so.
#[test]
fn a_registry_that_becomes_unreadable_while_gc_looks_keeps_the_folder() {
    let t = fixture("review-unreadable");
    let (root, reg) = idle_widget(&t);
    let before = open_repos(&reg);
    let mut garble = |_: &Path| fs::write(&reg, "not a registry").unwrap();
    let s = sweep_reviews(
        &root,
        &reg,
        &before,
        &no_processes(&t),
        euid(),
        SystemTime::now(),
        false,
        &mut NoShares,
        &mut garble,
    );
    assert!(s.removed.is_empty(), "{s:?}");
    assert!(
        s.kept
            .iter()
            .any(|(n, why)| n == "target-review-widget" && why.contains("cannot be read")),
        "{s:?}"
    );
    assert!(root.join("target-review-widget").is_dir());
}
