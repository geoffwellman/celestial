//! systemd readiness and watchdog pings (`sd_notify`), and the heartbeat file
//! `cel doctor` reads. Outside a unit (no `NOTIFY_SOCKET`) a ping is a no-op.

use std::os::unix::net::UnixDatagram;

use crate::paths;

pub fn sd_notify(state: &str) {
    let Some(sock) = std::env::var_os("NOTIFY_SOCKET") else {
        return;
    };
    let Ok(s) = UnixDatagram::unbound() else {
        return;
    };
    let b = sock.as_encoded_bytes();
    let _ = if let Some(abs) = b.strip_prefix(b"@") {
        use std::os::linux::net::SocketAddrExt;
        std::os::unix::net::SocketAddr::from_abstract_name(abs)
            .and_then(|a| s.send_to_addr(state.as_bytes(), &a))
    } else {
        s.send_to(state.as_bytes(), &sock)
    };
}

/// One watchdog ping plus a heartbeat touch for `unit`.
pub fn beat(unit: &str) {
    sd_notify("WATCHDOG=1");
    let p = paths::heartbeat(unit);
    if let Some(d) = p.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    let _ = std::fs::write(&p, crate::util::now().to_string());
}
