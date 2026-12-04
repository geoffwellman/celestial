//! `cel-agent relay` taking 127.0.0.1:8318 over from a relay of its own
//! left behind, and never touching a process that is not one.

use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

fn scratch(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("cel-relay-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn relay(root: &Path, port: u16, bind_secs: &str) -> Child {
    Command::new(env!("CARGO_BIN_EXE_cel-agent"))
        .arg("relay")
        .env("CEL_ROOT", root)
        .env("CEL_RELAY_LISTEN", format!("127.0.0.1:{port}"))
        .env("CEL_RELAY_BIND_SECS", bind_secs)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap()
}

fn until(secs: u64, mut f: impl FnMut() -> bool) -> bool {
    let end = Instant::now() + Duration::from_secs(secs);
    while Instant::now() < end {
        if f() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

fn pid_in(root: &Path) -> Option<u32> {
    std::fs::read_to_string(root.join("run/relay.pid"))
        .ok()?
        .trim()
        .parse()
        .ok()
}

#[test]
fn a_new_relay_takes_over_from_a_stale_one_of_its_own() {
    let root = scratch("takeover");
    let port = free_port();
    let mut old = relay(&root, port, "10");
    assert!(
        until(5, || pid_in(&root) == Some(old.id())),
        "the first relay wrote no pidfile"
    );
    // Its link is gone but it lingers, holding the port (stdin still open).
    let mut new = relay(&root, port, "10");
    assert!(
        until(10, || old.try_wait().unwrap().is_some()),
        "the stale relay was not stopped"
    );
    assert!(
        until(10, || pid_in(&root) == Some(new.id())),
        "the new relay did not take the port"
    );
    assert!(TcpStream::connect(("127.0.0.1", port)).is_ok());
    // The host said hello, then its end went: exit 0, the pidfile removed.
    {
        use std::io::Write;
        let mut i = new.stdin.take().unwrap();
        i.write_all(cel_mux::MAGIC).unwrap();
    }
    assert!(until(5, || new.try_wait().unwrap().is_some()));
    assert_eq!(new.wait().unwrap().code(), Some(0));
    assert!(!root.join("run/relay.pid").exists(), "the pidfile was left");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn a_port_held_by_another_process_is_never_signalled() {
    let root = scratch("foreign");
    // The port is this test's, and the pidfile names this test's process.
    let held = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = held.local_addr().unwrap().port();
    std::fs::create_dir_all(root.join("run")).unwrap();
    std::fs::write(
        root.join("run/relay.pid"),
        format!("{}\n", std::process::id()),
    )
    .unwrap();
    let mut r = relay(&root, port, "1");
    assert!(
        until(10, || r.try_wait().unwrap().is_some()),
        "the relay never gave up"
    );
    let out = r.wait_with_output().unwrap();
    assert_eq!(out.status.code(), Some(1));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("cannot listen"), "{err}");
    assert!(err.contains("not a relay"), "{err}");
    // Still ours, still listening.
    assert!(TcpStream::connect(("127.0.0.1", port)).is_ok());
    drop(held);
    let _ = std::fs::remove_dir_all(&root);
}
