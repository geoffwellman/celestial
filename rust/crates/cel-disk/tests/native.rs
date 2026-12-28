//! The controller against the real collaborators it drives: the inbox
//! crate's own `cel inbox`, this checkout's box shell libraries, and real
//! Git linked-worktree metadata.
//! Every child gets a private HOME, XDG folders, mailbox folder and Rex
//! state, and stub `herdr`/`rex`/`docker` binaries; nothing reaches the box.

mod common;

use cel_disk::files;
use common::{repo_root, write_mode, Fx};
use serde_json::{json, Value};
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

fn uid() -> u32 {
    // SAFETY: getuid cannot fail.
    unsafe { libc::getuid() }
}

fn gid() -> u32 {
    // SAFETY: getgid cannot fail.
    unsafe { libc::getgid() }
}

/// A private box for the real shell libraries.
fn isolate(fx: &mut Fx) -> PathBuf {
    // The box's own inbox under this fixture's data home: outside the test
    // runner `cel inbox` refuses any other CEL_INBOX_DIR as a leftover.
    let inbox = fx.h.join("data/cel/inbox");
    fs::create_dir_all(&inbox).unwrap();
    // Roster discovery is unrelated to delivery; never contact host daemons.
    for (name, response) in [
        ("herdr", r#"{"result":{"agents":[]}}"#),
        ("rex", r#"{"sessions":[]}"#),
    ] {
        write_mode(
            &fx.bin.join(name),
            format!("#!/bin/sh\nprintf '%s\\n' '{response}'\n"),
            0o700,
        );
    }
    let h = fx.h.clone();
    let set = |fx: &mut Fx, k: &str, v: &Path| {
        fx.env.insert(k.into(), v.as_os_str().to_owned());
    };
    set(fx, "HOME", &h);
    set(fx, "CEL_INBOX_DIR", &inbox);
    set(fx, "CEL_REGISTRY", &h.join("registry.yaml"));
    set(fx, "XDG_DATA_HOME", &h.join("data"));
    set(fx, "XDG_STATE_HOME", &h.join("state"));
    set(fx, "XDG_CACHE_HOME", &h.join("cache"));
    set(fx, "XDG_CONFIG_HOME", &h.join("config"));
    set(fx, "CEL_REX_STATE", &h.join("rex"));
    fx.env.insert("REX_AUTOSTART".into(), "false".into());
    inbox
}

/// (workspace, to, kind, message) of the mail in the lane's workspace, then in the first registered one.
fn rows(inbox: &Path) -> Vec<[String; 4]> {
    ["plane", "first"]
        .into_iter()
        .flat_map(|ws| {
            let text = fs::read_to_string(inbox.join(format!("{ws}.jsonl"))).unwrap_or_default();
            text.lines()
                .map(|l| {
                    let r: Value = serde_json::from_str(l).unwrap();
                    let f = |k: &str| r[k].as_str().unwrap_or("").to_owned();
                    [ws.to_owned(), f("to"), f("kind"), f("message")]
                })
                .collect::<Vec<_>>()
        })
        .collect()
}

fn row(ws: &str, to: &str, kind: &str, message: &str) -> [String; 4] {
    [ws, to, kind, message].map(String::from)
}

/// The Rust `cel inbox` itself, in this test binary: the stand-in runtime
/// ([`runtime`]) runs this test alone with the argv in
/// CEL_DISK_INBOX_ARGC/_ARG_<i>, and it is `cel inbox <argv>` from the
/// real crate, exiting with its status. Run by the harness, it has nothing
/// to do.
#[test]
fn inbox_runtime_entry() {
    let Some(n) = std::env::var("CEL_DISK_INBOX_ARGC")
        .ok()
        .and_then(|n| n.parse::<usize>().ok())
    else {
        return;
    };
    let args: Vec<String> = (0..n)
        .map(|i| std::env::var(format!("CEL_DISK_INBOX_ARG_{i}")).unwrap_or_default())
        .collect();
    // mail is kept as files (docs/mailbox-contract.md), as cel-agent keeps it
    cel_format::mailboxes::keep(cel_format::mailboxes::Files::open);
    std::process::exit(cel_inbox::main(&args));
}

/// The runtime `bin/cel` hands `cel inbox` to (lib/rt.sh): a stand-in for
/// the Rust `cel`, which this crate cannot build, that runs the real inbox
/// crate's `cel inbox send` ([`inbox_runtime_entry`]). tests/disk.test.sh
/// sends the controller's exact call through the built `cel` itself.
fn runtime() -> String {
    let exe = std::env::current_exe().unwrap();
    format!(
        r#"#!/bin/bash
set -euo pipefail
[[ "$1" == inbox && "$2" == send ]] || exit 2
shift
i=0
for a in "$@"; do export "CEL_DISK_INBOX_ARG_$i=$a"; i=$((i + 1)); done
export CEL_DISK_INBOX_ARGC="$i"
exec '{}' --exact inbox_runtime_entry --nocapture --test-threads=1
"#,
        exe.display()
    )
}

#[test]
fn notifications_reach_native_inbox_with_valid_categories_once() {
    // Exercise the real inbox consumer, not the transport fixture's ACK.
    let mut fx = Fx::new();
    let cli = fx.bin.join("cel");
    write_mode(&cli, runtime(), 0o700);
    fx.data.insert(
        "cel_sha256".into(),
        json!(files::executable_digest(&cli, uid()).unwrap()),
    );
    fx.configure();
    let inbox = isolate(&mut fx);
    let mut c = fx.controller();
    c.load().unwrap();
    assert!(
        c.notify(
            "celestial-disk-cleanup",
            "maintenance",
            "routine maintenance",
            1800
        )
        .unwrap(),
        "{:?}",
        c.state["notifications"]
    );
    assert!(c
        .notify(
            "celestial-disk-cleanup",
            "maintenance",
            "routine maintenance",
            1800
        )
        .unwrap());
    assert!(c
        .notify("root", "capacity", "owner capacity decision", 1800)
        .unwrap());
    assert_eq!(
        rows(&inbox),
        vec![
            row(
                "plane",
                "celestial-disk-cleanup",
                "status",
                "routine maintenance"
            ),
            row("first", "root", "escalation", "owner capacity decision"),
        ]
    );
    let state = fx.state();
    assert!(state["notifications"]
        .as_object()
        .unwrap()
        .values()
        .all(|r| r["debt"] == false));
}

const DOCKER: &str = r#"#!/bin/bash
image="sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
case "$1 $2" in
  "container ls") ;;
  "image ls") printf '{"ID":"%s"}\n' "$image" ;;
  "image inspect") printf '[{"Id":"%s","Size":4096,"RepoTags":["fixture-temporary:old"],"Config":{"Labels":null}}]\n' "$image" ;;
  "system df") echo '{"Type":"Images","Size":"4096B","Reclaimable":"4096B"}' ;;
  *) echo 'mutation or unexpected daemon operation refused' >&2; exit 1 ;;
esac
"#;

/// What `cel update` leaves behind: the checkout at a new commit and a
/// runtime installed for exactly that commit as `current`.
fn cel_update(checkout: &Path, h: &Path, data: &Path) {
    git(checkout, h, &["add", "-A"]);
    git(
        checkout,
        h,
        &[
            "-c",
            "user.name=fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "commit",
            "-qm",
            "update",
        ],
    );
    let head = git(checkout, h, &["rev-parse", "HEAD"]);
    let bin = data.join("cel/bin");
    write_mode(&bin.join(&head).join("cel"), runtime(), 0o700);
    let current = bin.join("current");
    let _ = fs::remove_file(&current);
    std::os::unix::fs::symlink(&head, &current).unwrap();
}

#[test]
fn alerts_arrive_through_the_live_checkout_across_a_source_update() {
    // The timers' CEL_ROOT is the live checkout; `cel update` rewrites it and
    // installs the runtime for its new commit, which `cel inbox` now runs in.
    // Mail sent before and after such an update both arrive, and the pinned
    // Docker packet answers its capability from its own copy.
    let mut fx = Fx::new();
    let checkout = fx.h.join("checkout");
    let packet = fx.h.join("approved-runtime");
    let (runtime, digest) = files::runtime_files(&repo_root().join("bin/cel"), uid()).unwrap();
    let mode = |r: &str| if r == "bin/cel" { 0o700 } else { 0o600 };
    for (relative, data) in &runtime {
        write_mode(&checkout.join(relative), data, mode(relative));
        write_mode(&packet.join(relative), data, mode(relative));
    }
    let pcel = packet.join("bin/cel");
    fx.data
        .insert("cel".into(), json!(pcel.display().to_string()));
    fx.data.insert(
        "cel_sha256".into(),
        json!(files::executable_digest(&pcel, uid()).unwrap()),
    );
    fx.data
        .insert("docker_runtime_sha256".into(), json!(digest));
    fx.configure();
    let inbox = isolate(&mut fx);
    let xdg_data = fx.h.join("data");
    git(&checkout, &fx.h, &["init", "-q"]);
    cel_update(&checkout, &fx.h, &xdg_data);
    fx.env
        .insert("CEL_ROOT".into(), checkout.clone().into_os_string());
    let docker = fx.bin.join("docker");
    write_mode(&docker, DOCKER, 0o700);
    let proc_dir = fx.h.join("proc");
    fs::create_dir_all(&proc_dir).unwrap();
    fx.env
        .insert("CEL_BOX_DOCKER".into(), docker.into_os_string());
    fx.env.insert("CEL_PROC".into(), proc_dir.into_os_string());
    let mut c = fx.controller();
    c.load().unwrap();
    assert!(
        c.notify(
            "celestial-disk-cleanup",
            "maintenance",
            "before the update",
            1800
        )
        .unwrap(),
        "{:?}",
        c.state["notifications"]
    );
    // A source update: every library and the executable rewritten.
    for (relative, data) in &runtime {
        let mut changed = data.clone();
        changed.extend_from_slice(b"\n# updated\n");
        write_mode(&checkout.join(relative), changed, mode(relative));
    }
    cel_update(&checkout, &fx.h, &xdg_data);
    assert!(
        c.notify("root", "capacity", "after the update", 1800)
            .unwrap(),
        "{:?}",
        c.state["notifications"]
    );
    assert_eq!(
        rows(&inbox),
        vec![
            row(
                "plane",
                "celestial-disk-cleanup",
                "status",
                "before the update"
            ),
            row("first", "root", "escalation", "after the update"),
        ]
    );
    let run = |args: &[&str]| {
        let out = Command::new(&pcel)
            .args(args)
            .env_clear()
            .envs(&fx.env)
            .env("CEL_ROOT", &packet)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap()
    };
    let capability: Value = serde_json::from_str(&run(&["box", "docker-safety"])).unwrap();
    assert_eq!(capability["version"], 1);
    assert_eq!(run(&["box", "sweep-docker", "--dry-run"]).trim(), "4096");
    // the one-day-old spelling still answers, with the same stdout
    assert_eq!(run(&["host", "sweep-docker", "--dry-run"]).trim(), "4096");
}

fn git(repo: &Path, h: &Path, args: &[&str]) -> String {
    let out = unsafe {
        Command::new("git")
            .arg("-C")
            .arg(repo)
            .args(args)
            .env("HOME", h)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_TEMPLATE_DIR", "")
            .pre_exec(|| {
                libc::umask(0o077);
                Ok(())
            })
            .output()
            .unwrap()
    };
    assert!(
        out.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8(out.stdout).unwrap().trim().to_owned()
}

fn tree_snapshot(roots: &[PathBuf], h: &Path) -> Vec<(String, Vec<u8>, u32, i64, i64)> {
    fn walk(dir: &Path, out: &mut Vec<PathBuf>) {
        if let Ok(entries) = fs::read_dir(dir) {
            for e in entries.flatten() {
                let p = e.path();
                let t = e.file_type().unwrap();
                if t.is_dir() {
                    walk(&p, out);
                } else if t.is_file() {
                    out.push(p);
                }
            }
        }
    }
    let mut paths = Vec::new();
    for r in roots {
        walk(r, &mut paths);
    }
    paths.sort();
    paths
        .iter()
        .map(|p| {
            let m = fs::metadata(p).unwrap();
            (
                p.strip_prefix(h).unwrap().display().to_string(),
                fs::read(p).unwrap(),
                m.mode(),
                m.mtime(),
                m.mtime_nsec(),
            )
        })
        .collect()
}

#[test]
fn native_manifest_observer_reads_real_detached_metadata_without_mutation() {
    let mut fx = Fx::new();
    let (path, mut data, old_metadata) = fx.follow_manifest();
    let candidate = PathBuf::from(data["worktree_candidates"][0]["path"].as_str().unwrap());
    fs::remove_dir_all(&candidate).unwrap();
    fs::remove_dir_all(&old_metadata).unwrap();
    let parent = candidate.parent().unwrap().to_path_buf();
    let repo = fx.h.join("code/slot-studio");
    fs::remove_dir_all(&repo).unwrap();
    fs::create_dir_all(&repo).unwrap();
    let h = fx.h.clone();
    let commit = |m: &str| {
        git(
            &repo,
            &h,
            &[
                "-c",
                "user.name=Fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "-c",
                "commit.gpgsign=false",
                "commit",
                "--allow-empty",
                "-m",
                m,
            ],
        );
        git(&repo, &h, &["rev-parse", "HEAD"])
    };
    git(&repo, &h, &["init", "-b", "main"]);
    let head = commit("fixture");
    let candidate = parent.join(format!("local-{}", &head[..12]));
    git(
        &repo,
        &h,
        &[
            "worktree",
            "add",
            "--detach",
            &candidate.display().to_string(),
            &head,
        ],
    );
    let live_head = commit("live fixture");
    let live = parent.join(format!("local-{}", &live_head[..12]));
    git(
        &repo,
        &h,
        &[
            "worktree",
            "add",
            "--detach",
            &live.display().to_string(),
            &live_head,
        ],
    );
    data["live"] = json!({"worktree": live.display().to_string(),
        "image": format!("slot-studio-local/media-executor:{}", &live_head[..12])});
    data["worktree_candidates"] = json!([{"path": candidate.display().to_string(), "head": head}]);
    data["tracing_policy"] =
        json!({"mode": "disabled", "uncapped_opt_in": "rejected", "source_sha": live_head});
    fs::write(&path, data.to_string()).unwrap();
    let wt = |t: &Path| {
        repo.join(".git/worktrees")
            .join(t.file_name().unwrap())
            .join("HEAD")
    };
    let git_files = [
        candidate.join(".git"),
        live.join(".git"),
        wt(&candidate),
        wt(&live),
    ];
    for f in &git_files {
        fs::set_permissions(f, fs::Permissions::from_mode(0o664)).unwrap();
        let m = fs::metadata(f).unwrap();
        assert_eq!((m.uid(), m.gid()), (uid(), gid()));
    }
    let roots = [fx.h.join("code"), fx.h.join(".cache"), fx.bin.clone()];
    let before = tree_snapshot(&roots, &fx.h);
    let mut c = fx.controller();
    c.load().unwrap();
    c.producer_facts().unwrap();
    let producers = c.state["producers"].clone();
    let row = &producers["follow-main-executor-images"];
    assert_eq!(row["status"], "observed", "{row}");
    assert_eq!(row["candidate_count"], 1);
    assert_eq!(row["live"], data["live"]);
    assert_eq!(row["rollback"], data["rollback"]);
    assert_eq!(row["base"], data["base"]);
    assert_eq!(row["authorization"], "none");
    assert_eq!(row["source_controlled_deletion_disabled"], true);
    let tracing = &producers["miniflare-tracing"];
    assert_eq!(tracing["status"], "disabled-by-source-policy");
    assert_eq!(tracing["tracing_policy"]["source_sha"], json!(live_head));
    assert_eq!(tracing["authorization"], "none");
    assert_eq!(tracing["database_deletion_authorized"], false);
    assert_eq!(tracing["bounded_enabled_tracing"], false);
    assert_eq!(tree_snapshot(&roots, &fx.h), before);
    assert!(candidate.exists());
    assert_eq!(
        fx.commands(),
        vec![
            ["docker", "system", "df", "--format", "{{json .}}"]
                .map(String::from)
                .to_vec(),
            ["docker", "ps", "-a", "--size", "--format", "{{json .}}"]
                .map(String::from)
                .to_vec(),
        ]
    );
    // Only read-only Git metadata accepts shared primary-group writes.
    for f in &git_files {
        fs::set_permissions(f, fs::Permissions::from_mode(0o666)).unwrap();
        assert_eq!(fx.observe_follow()["status"], "blocked", "{}", f.display());
        fs::set_permissions(f, fs::Permissions::from_mode(0o664)).unwrap();
    }
    fs::set_permissions(&path, fs::Permissions::from_mode(0o664)).unwrap();
    assert_eq!(fx.observe_follow()["status"], "blocked");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    fx.knobs.gid_plus.set(1);
    assert_eq!(fx.observe_follow()["status"], "blocked");
    fx.knobs.gid_plus.set(0);
    let mut groups = vec![0 as libc::gid_t; 256];
    // SAFETY: groups has room for 256 entries.
    let n = unsafe { libc::getgroups(256, groups.as_mut_ptr()) };
    let other = groups[..n.max(0) as usize]
        .iter()
        .copied()
        .filter(|g| *g != gid())
        .min();
    if let Some(other) = other {
        std::os::unix::fs::chown(&git_files[0], None, Some(other)).unwrap();
        let status = fx.observe_follow()["status"].clone();
        std::os::unix::fs::chown(&git_files[0], None, Some(gid())).unwrap();
        assert_eq!(status, "blocked");
    }
    assert_eq!(fx.observe_follow()["status"], "observed");
    assert!(git_files
        .iter()
        .all(|f| fs::metadata(f).unwrap().mode() & 0o777 == 0o664));
}
