//! `cel-agent relay` taking 127.0.0.1:8318 over from a relay of its own
//! left behind, and never touching a process that is not one.

use std::io::{BufRead, BufReader, Read};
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

/// The port a relay said it listens on (its first line on stderr); the rest
/// of its stderr is read on, so its later lines never meet a closed pipe.
fn said_port(r: &mut Child) -> u16 {
    let err = r.stderr.take().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut err = BufReader::new(err);
        let mut line = String::new();
        let _ = err.read_line(&mut line);
        let _ = tx.send(line);
        let _ = err.read_to_end(&mut Vec::new());
    });
    let line = rx
        .recv_timeout(Duration::from_secs(10))
        .expect("the relay said nothing on stderr for 10 s");
    line.trim_end()
        .strip_prefix("cel relay: listening on 127.0.0.1:")
        .and_then(|p| p.parse().ok())
        .unwrap_or_else(|| panic!("the relay's first line was {line:?}"))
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
fn a_relay_given_port_0_says_the_port_the_system_chose() {
    let root = scratch("port0");
    let mut r = relay(&root, 0, "1");
    let port = said_port(&mut r);
    assert_ne!(port, 0);
    assert!(TcpStream::connect(("127.0.0.1", port)).is_ok());
    assert_eq!(pid_in(&root), Some(r.id()));
    let _ = r.kill();
    let _ = r.wait();
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn a_new_relay_takes_over_from_a_stale_one_of_its_own() {
    let root = scratch("takeover");
    // A port the system chose, read back: no other listener can hold it.
    let mut old = relay(&root, 0, "10");
    let port = said_port(&mut old);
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
        i.write_all(b"CELMUX1\n").unwrap();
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
