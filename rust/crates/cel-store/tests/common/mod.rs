//! Scratch folders, a workspace as protocol 1 left it, and the store used as
//! cel-inbox uses a mailbox. Shared by the integration tests; every path is
//! under the system temp folder, never the box's inbox. Each test binary uses
//! a different part of this, hence the allowance.

#![allow(dead_code)]

use cel_format::mailboxes::Mailboxes;
use cel_store::copy::{copy_all, restore};
use cel_store::mixed;
use cel_store::switch::{back, reconcile, switch};
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::{self, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant, SystemTime};

/// The exit status a kill seam leaves (see `CEL_STORE_KILL`).
pub const KILLED: i32 = 99;

/// The steps of a back, in order, each a kill seam.
pub const BACK_STEPS: [&str; 8] = [
    "reconciled",
    "begun",
    "sizing",
    "sized",
    "rewriting",
    "written",
    "restored",
    "flipped",
];

/// The child a kill test's `child` test calls: runs one switch, back or
/// reconcile in this process when a parent test asks for it. Without the
/// parent's environment it does nothing.
pub fn child_main() {
    let Ok(verb) = std::env::var("KILL_VERB") else {
        return;
    };
    let dir = PathBuf::from(std::env::var("KILL_DIR").unwrap());
    let ws = std::env::var("KILL_WS").unwrap();
    let r = match verb.as_str() {
        "switch" => switch(&dir, &ws),
        "back" => back(&dir, &ws),
        "copy" => copy_all(&dir, &[]).map(|c| match c.failed[..] {
            [] => Ok(c.lines.join("; ")),
            _ => Err(c.failed.join("; ")),
        }),
        "restore" => restore(&dir, &ws),
        "verify" => verify_it(&dir, &ws),
        "cursor" => cursor_write(&dir, &ws),
        "send" => send_one(&dir, &ws),
        "send-slowly" => slow_flush::set().and_then(|()| send_one(&dir, &ws)),
        "reconcile-slowly" => slow_flush::set().and_then(|()| reconcile(&dir, &ws)),
        "read-full" => no_room::set().and_then(|()| read_all(&dir, &ws)),
        "send-full" => no_room::set().and_then(|()| send_one(&dir, &ws)),
        "wait-full" => no_room::set().and_then(|()| wait_for_room(&dir, &ws)),
        "switch-full" => no_room::set().and_then(|()| switch(&dir, &ws)),
        _ => reconcile(&dir, &ws),
    };
    // One line: `ran` reads the first line that names the child, so a multi-line answer is joined.
    let one = |s: &str| s.replace('\n', " | ");
    match r {
        Ok(Ok(said)) => println!("CHILD said {}", one(&said)),
        Ok(Err(why)) => println!("CHILD refused {}", one(&why)),
        Err(e) => println!("CHILD failed {}", one(&e.to_string())),
    }
    std::process::exit(0);
}

/// `cel store verify <ws>` as a person runs it: the command's status is its answer.
fn verify_it(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let args: Vec<String> = ["verify", "--from", dir.to_str().unwrap(), "--workspace", ws]
        .iter()
        .map(|s| s.to_string())
        .collect();
    Ok(match cel_store::cli::main(&args) {
        0 => Ok("verified".to_string()),
        code => Err(format!("verify exit {code}")),
    })
}

pub fn child_cmd(
    dir: &Path,
    verb: &str,
    seams: &[(&str, &Path)],
    values: &[(&str, &str)],
) -> Command {
    let mut c = Command::new(std::env::current_exe().unwrap());
    c.args(["--exact", "child", "--nocapture", "--test-threads=1"])
        .env("CEL_TESTING", "1")
        .env("KILL_VERB", verb)
        .env("KILL_DIR", dir)
        .env("KILL_WS", WS)
        .env_remove("CEL_STORE_KILL")
        .env_remove("CEL_STORE_FAIL")
        .env_remove("CEL_STORE_PAUSE")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    for (k, p) in seams {
        c.env(k, p);
    }
    for (k, v) in values {
        c.env(k, v);
    }
    c
}

/// What a child did: its exit status, and the line it printed about its command.
pub struct Ran {
    pub code: i32,
    pub said: String,
}

pub fn ran(o: Output) -> Ran {
    let text = String::from_utf8_lossy(&o.stdout).into_owned();
    // libtest writes "test child ... " before the child's own line, on the same line.
    let said = text
        .lines()
        .find_map(|l| l.find("CHILD ").map(|i| l[i..].to_string()))
        .unwrap_or_default();
    Ran {
        code: o.status.code().unwrap_or(-1),
        said,
    }
}

/// Sends the message with the id in `KILL_ID`.
fn send_one(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let id = std::env::var("KILL_ID").unwrap();
    let mb = mixed::open(dir);
    mb.hold(ws)?
        .append(&line(&id, "status", "ana", "root", "sent"))?;
    Ok(Ok("sent".to_string()))
}

/// What single reads of the mail answer: each id, and how many readers have a place.
fn read_all(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let mb = mixed::open(dir);
    if mb.look(ws)?.is_none() {
        return Ok(Ok("no mail".to_string()));
    }
    Ok(Ok(format!(
        "{} places {}",
        ids(&*mb, ws).join(","),
        mb.cursors(ws)?.len()
    )))
}

/// A waiter that starts on a full disk, and what it reads and sends when there is room
/// again.
fn wait_for_room(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let mb = mixed::open(dir);
    let _keep = mb.keep_open(ws);
    let full = ids(&*mb, ws).join(",");
    no_room::room_again();
    send_one(dir, ws)?.map_err(io::Error::other)?;
    Ok(Ok(format!("{full} then {}", ids(&*mb, ws).join(","))))
}

/// A process on a disk with no room: SQLite can write to no file, nor make a store's
/// shared memory. (The real thing was swept with every verb on a small file system.)
pub mod no_room {
    use rusqlite::ffi::*;
    use std::ffi::{c_char, c_int, c_void};
    use std::io;
    use std::ptr::null_mut;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::OnceLock;

    static VFS: OnceLock<usize> = OnceLock::new();
    static ROOM: AtomicBool = AtomicBool::new(false);

    pub fn room_again() {
        ROOM.store(true, Ordering::SeqCst);
    }

    /// Makes the box's own file layer, with that difference, this process's default.
    pub fn set() -> io::Result<()> {
        unsafe {
            let own = sqlite3_vfs_find(std::ptr::null());
            VFS.set(own as usize).expect("set once");
            let mut full = *own;
            full.pNext = null_mut();
            full.zName = c"no-room".as_ptr();
            full.xOpen = Some(open);
            match sqlite3_vfs_register(Box::leak(Box::new(full)), 1) {
                SQLITE_OK => Ok(()),
                rc => Err(io::Error::other(format!("no such file layer: {rc}"))),
            }
        }
    }

    unsafe extern "C" fn open(
        _: *mut sqlite3_vfs,
        name: *const c_char,
        file: *mut sqlite3_file,
        flags: c_int,
        out: *mut c_int,
    ) -> c_int {
        let own = *VFS.get().unwrap() as *mut sqlite3_vfs;
        let rc = ((*own).xOpen.unwrap())(own, name, file, flags, out);
        if rc == SQLITE_OK {
            let methods = (*file).pMethods;
            let mut full = *methods;
            WRITE.get_or_init(|| (*methods).xWrite.unwrap());
            full.xWrite = Some(write);
            if flags & SQLITE_OPEN_MAIN_DB != 0 {
                SHM_MAP.get_or_init(|| (*methods).xShmMap.unwrap());
                full.xShmMap = Some(shm_map);
            }
            (*file).pMethods = Box::leak(Box::new(full));
        }
        rc
    }

    type ShmMap =
        unsafe extern "C" fn(*mut sqlite3_file, c_int, c_int, c_int, *mut *mut c_void) -> c_int;
    static SHM_MAP: OnceLock<ShmMap> = OnceLock::new();
    type Write =
        unsafe extern "C" fn(*mut sqlite3_file, *const c_void, c_int, sqlite3_int64) -> c_int;
    static WRITE: OnceLock<Write> = OnceLock::new();

    unsafe extern "C" fn shm_map(
        file: *mut sqlite3_file,
        region: c_int,
        size: c_int,
        extend: c_int,
        out: *mut *mut c_void,
    ) -> c_int {
        if extend != 0 && !ROOM.load(Ordering::SeqCst) {
            return SQLITE_IOERR_SHMSIZE;
        }
        SHM_MAP.get().unwrap()(file, region, size, extend, out)
    }

    unsafe extern "C" fn write(
        file: *mut sqlite3_file,
        bytes: *const c_void,
        n: c_int,
        at: sqlite3_int64,
    ) -> c_int {
        if ROOM.load(Ordering::SeqCst) {
            return WRITE.get().unwrap()(file, bytes, n, at);
        }
        SQLITE_FULL
    }
}

/// A process whose flush of a store's log takes a while (`FLUSH_MS`, 400 ms unless
/// set), as on a busy disk. SQLite writes a commit to the log, flushes it, and shows
/// it to readers after that, so here a commit is in the log for a while before any
/// reader can see it. `FLUSH_OF=db` makes the flush of the database the slow one.
pub mod slow_flush {
    use rusqlite::ffi::*;
    use std::ffi::{c_char, c_int};
    use std::io;
    use std::ptr::null_mut;
    use std::sync::OnceLock;
    use std::time::Duration;

    fn takes() -> Duration {
        let ms = std::env::var("FLUSH_MS").ok().and_then(|v| v.parse().ok());
        Duration::from_millis(ms.unwrap_or(400))
    }

    static VFS: OnceLock<usize> = OnceLock::new();
    static METHODS: OnceLock<usize> = OnceLock::new();

    /// Makes the box's own file layer, with that one difference, this process's default.
    pub fn set() -> io::Result<()> {
        unsafe {
            let own = sqlite3_vfs_find(std::ptr::null());
            VFS.set(own as usize).expect("set once");
            let mut slow = *own;
            slow.pNext = null_mut();
            slow.zName = c"slow-flush".as_ptr();
            slow.xOpen = Some(open);
            match sqlite3_vfs_register(Box::leak(Box::new(slow)), 1) {
                SQLITE_OK => Ok(()),
                rc => Err(io::Error::other(format!("no slow file layer: {rc}"))),
            }
        }
    }

    unsafe extern "C" fn open(
        _: *mut sqlite3_vfs,
        name: *const c_char,
        file: *mut sqlite3_file,
        flags: c_int,
        out: *mut c_int,
    ) -> c_int {
        let own = *VFS.get().unwrap() as *mut sqlite3_vfs;
        let rc = ((*own).xOpen.unwrap())(own, name, file, flags, out);
        let slow_one = match std::env::var("FLUSH_OF").as_deref() {
            Ok("db") => SQLITE_OPEN_MAIN_DB,
            _ => SQLITE_OPEN_WAL,
        };
        if rc == SQLITE_OK && flags & slow_one != 0 {
            let methods = (*file).pMethods;
            METHODS.get_or_init(|| methods as usize);
            let mut slow = *methods;
            slow.xSync = Some(sync);
            (*file).pMethods = Box::leak(Box::new(slow));
        }
        rc
    }

    unsafe extern "C" fn sync(file: *mut sqlite3_file, flags: c_int) -> c_int {
        std::thread::sleep(takes());
        let methods = *METHODS.get().unwrap() as *const sqlite3_io_methods;
        ((*methods).xSync.unwrap())(file, flags)
    }
}

/// A reader's cursor write through the mail's hold: what a reader does to move
/// its place, and what a sealed workspace refuses until it is unsealed.
fn cursor_write(dir: &Path, ws: &str) -> io::Result<Result<String, String>> {
    let mb = mixed::open(dir);
    let held = mb.hold(ws)?;
    held.put_cursor("ana", None, "1200")?;
    Ok(Ok("cursor written".to_string()))
}

/// Runs `verb` in a child that exits at `step`, as a kill would leave things.
pub fn killed_at(dir: &Path, verb: &str, step: &str) -> Ran {
    let out = child_cmd(dir, verb, &[], &[("CEL_STORE_KILL", step)])
        .output()
        .unwrap();
    let r = ran(out);
    assert_eq!(r.code, KILLED, "{verb} is killed at {step}: {}", r.said);
    r
}

/// Runs `verb` in a child, to its end.
pub fn run(dir: &Path, verb: &str) -> Ran {
    ran(child_cmd(dir, verb, &[], &[]).output().unwrap())
}

pub const WS: &str = "w";

/// Line 2 of the seed's mailbox: a record of before the switch that a test may move.
pub const STEPS_BACK: &str =
    r#"{"id":"900","ts":"t","to":"root","from":"ana","kind":"decision","message":"steps back"}"#;

/// Moves the seed's `steps back` record from the mailbox to the archive, as `cel inbox
/// prune` does: the archive gets the line, the mailbox loses it.
pub fn prune_steps_back(d: &Path) {
    let mb = mixed::open(d);
    let held = mb.hold(WS).unwrap();
    held.archive(format!("{STEPS_BACK}\n").as_bytes()).unwrap();
    let kept: String = String::from_utf8(mb.bytes(WS).unwrap())
        .unwrap()
        .lines()
        .filter(|l| *l != STEPS_BACK)
        .map(|l| format!("{l}\n"))
        .collect();
    held.rewrite(kept.as_bytes()).unwrap();
}

pub fn folder(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("cel-store-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

pub fn mode(p: &Path) -> u32 {
    std::fs::metadata(p).unwrap().permissions().mode() & 0o7777
}

/// The bytes of a file as cel reads a closed one: its owner's read bit for a moment,
/// put back after. A test that reads a closed file itself is refused, and says so in
/// `closed.rs`; the tests that only need its bytes read it this way.
pub fn read_as_cel(p: &Path) -> io::Result<Vec<u8>> {
    let m = std::fs::metadata(p)?.permissions().mode() & 0o7777;
    if m & 0o400 != 0 {
        return std::fs::read(p);
    }
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(m | 0o400))?;
    let bytes = std::fs::read(p);
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(m))?;
    bytes
}

/// Whether this process is root, which reads a file whatever its mode: a test
/// that asserts a direct read of a closed file fails leaves that out for root.
pub fn is_root() -> bool {
    std::fs::read_to_string("/proc/self/status")
        .unwrap()
        .lines()
        .find_map(|l| l.strip_prefix("Uid:"))
        .and_then(|u| u.split_whitespace().nth(1))
        == Some("0")
}

pub fn sha(p: &Path) -> String {
    Sha256::digest(read_as_cel(p).unwrap())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub fn put(p: &Path, text: &str, bits: u32) {
    std::fs::write(p, text).unwrap();
    std::fs::set_permissions(p, std::fs::Permissions::from_mode(bits)).unwrap();
}

/// A workspace as protocol-1 writers left it: a5's shapes in the mailbox (an
/// id that repeats, an id that steps back, a record resolved twice, lines out
/// of id order), an archive, and two cursors with odd modes.
pub fn seed(d: &Path, ws: &str) {
    let lines = [
        r#"{"id":"1000","ts":"t","to":"root","from":"ana","kind":"decision","message":"first"}"#,
        r#"{"id":"900","ts":"t","to":"root","from":"ana","kind":"decision","message":"steps back"}"#,
        r#"{"id":"1000","ts":"t","to":"ana","from":"root","kind":"status","message":"repeated id"}"#,
        r#"{"id":"1100","ts":"t","kind":"resolution","ref":"1000","by":"me","to":"root","message":"resolved by me"}"#,
        r#"{"id":"1200","ts":"t","kind":"resolution","ref":"1000","by":"me","to":"root","message":"resolved by me"}"#,
        r#"{"id":"1050","ts":"t","to":"bob","from":"root","kind":"status","message":"out of order"}"#,
    ];
    put(
        &d.join(format!("{ws}.jsonl")),
        &format!("{}\n", lines.join("\n")),
        0o644,
    );
    put(
        &d.join(format!("{ws}.archive.jsonl")),
        "{\"id\":\"500\",\"ts\":\"t\",\"to\":\"root\",\"from\":\"ana\",\"kind\":\"status\",\"message\":\"old\"}\n",
        0o640,
    );
    put(&d.join(format!("{ws}.ana.cursor")), "1100", 0o640);
    put(&d.join(format!("{ws}.root.ana.cursor")), "1000", 0o604);
}

/// Unwraps a switch, back or reconcile: a refusal or a failure fails the test
/// with the words the command said.
pub fn done(r: std::io::Result<Result<String, String>>, what: &str) -> String {
    match r {
        Ok(Ok(said)) => said,
        Ok(Err(why)) => panic!("{what} refused: {why}"),
        Err(e) => panic!("{what} failed: {e}"),
    }
}

pub fn line(id: &str, kind: &str, from: &str, to: &str, message: &str) -> String {
    format!(
        r#"{{"id":"{id}","ts":"t","to":"{to}","from":"{from}","kind":"{kind}","message":"{message}"}}"#
    )
}

pub fn resolution(id: &str, of: &str) -> String {
    format!(
        r#"{{"id":"{id}","ts":"t","kind":"resolution","ref":"{of}","by":"me","to":"root","message":"resolved by me"}}"#
    )
}

/// What a reader sees: each record's id, in file order.
pub fn ids(mb: &dyn Mailboxes, ws: &str) -> Vec<String> {
    mb.look(ws)
        .unwrap()
        .unwrap()
        .entries
        .iter()
        .map(|e| e.value.get_str("id").unwrap().to_string())
        .collect()
}

/// The store used the way cel-inbox uses a mailbox: a send, a read mark, a
/// resolution (a second one of the same record), and a prune that archives a line.
pub fn use_it(mb: &dyn Mailboxes, ws: &str) {
    mb.hold(ws)
        .unwrap()
        .append(&line("1300", "status", "ana", "root", "sent in the store"))
        .unwrap();
    mb.hold(ws)
        .unwrap()
        .put_cursor("root", None, "1300")
        .unwrap();
    mb.hold(ws)
        .unwrap()
        .append(&resolution("1400", "1000"))
        .unwrap();
    let text = String::from_utf8(mb.bytes(ws).unwrap()).unwrap();
    let (gone, kept): (Vec<&str>, Vec<&str>) =
        text.lines().partition(|l| l.contains("\"id\":\"900\""));
    let held = mb.hold(ws).unwrap();
    held.archive(format!("{}\n", gone.join("\n")).as_bytes())
        .unwrap();
    held.rewrite(format!("{}\n", kept.join("\n")).as_bytes())
        .unwrap();
}

/// A late writer's line: a process that opened the mailbox before its seal
/// takes the lock the way a writer does, then appends through its descriptor.
pub fn late(fd: &mut File, text: &str) {
    cel_format::lock::lock(fd).unwrap();
    fd.write_all(format!("{text}\n").as_bytes()).unwrap();
    fd.unlock().unwrap();
}

/// A switch, back or reconcile through the mail's own commands.
pub fn switch_it(dir: &Path, ws: &str) -> String {
    done(switch(dir, ws), "switch")
}

pub fn back_it(dir: &Path, ws: &str) -> String {
    done(back(dir, ws), "back")
}

/// The store's log as it is: its size, and when it was last written.
pub fn log_of(dir: &Path) -> Option<(u64, SystemTime)> {
    let m = std::fs::metadata(dir.join(format!("{WS}.db-wal"))).ok()?;
    Some((m.len(), m.modified().unwrap()))
}

/// Returns while a slow send is in the store's log and not shown yet: the log has
/// been written since it was `before`, and its flush has only begun.
pub fn reached_the_log(dir: &Path, before: &Option<(u64, SystemTime)>) {
    let end = Instant::now() + Duration::from_secs(20);
    loop {
        let now = log_of(dir);
        if now != *before && now.is_some_and(|(len, _)| len > 0) {
            return;
        }
        assert!(Instant::now() < end, "the send never reached the log");
        std::thread::sleep(Duration::from_millis(1));
    }
}
