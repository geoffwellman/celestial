#!/usr/bin/env python3
# The keepnet fence's way out (CONTRIBUTING.md, "Network and home"). Two modes, one file.
#
#   fence-proxy.py egress <socket> <hosts>      OUTSIDE the namespaces, started by tests/run.sh for ONE
#       opted-in test: a unix socket that answers only an HTTP CONNECT to a named host (any port). It resolves
#       the name itself, refuses the name when any address it resolves to is not global (loopback, private,
#       a tailnet address), refuses every other name with 403, and writes each decision to <socket>.log.
#   fence-proxy.py bridge <socket> <port-file>  INSIDE the namespace, started by the fence before the test's
#       command: a TCP port on the namespace's own loopback, every connection of which is handed to the
#       egress socket unchanged. A client sees an ordinary HTTP proxy, and can reach nothing but that.
#
# Neither mode holds a secret or reads a file of the box. Each dies with its parent (PR_SET_PDEATHSIG).
import ctypes
import ipaddress
import os
import signal
import socket
import sys
import threading

CHUNK = 65536
HEAD_MAX = 16384


def die_with_parent():
    ctypes.CDLL(None).prctl(1, signal.SIGTERM)  # PR_SET_PDEATHSIG


def pump(src, dst):
    try:
        while True:
            data = src.recv(CHUNK)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def splice(a, b):
    back = threading.Thread(target=pump, args=(b, a), daemon=True)
    back.start()
    pump(a, b)
    back.join()
    a.close()
    b.close()


def reply(conn, status):
    conn.sendall(b"HTTP/1.1 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" % status)


def handle(conn, hosts, log_path):
    def note(text):
        with open(log_path, "a") as f:
            f.write(text + "\n")

    try:
        head = b""
        while b"\r\n\r\n" not in head:
            data = conn.recv(4096)
            if not data or len(head) > HEAD_MAX:
                reply(conn, b"400 Bad Request")
                return
            head += data
        head, _, rest = head.partition(b"\r\n\r\n")
        line = head.split(b"\r\n", 1)[0].decode("latin-1")
        parts = line.split(" ")
        if len(parts) != 3 or parts[0] != "CONNECT":
            note("refused %r: not a CONNECT" % line[:80])
            reply(conn, b"405 Method Not Allowed")
            return
        target = parts[1]
        host, sep, port_text = target.rpartition(":")
        host = host.lower()
        if not sep or not port_text.isdigit() or not 0 < int(port_text) < 65536:
            note("refused %r: no port" % target)
            reply(conn, b"400 Bad Request")
            return
        port = int(port_text)
        if host not in hosts:
            note("refused %s: not a named host" % target)
            reply(conn, b"403 Forbidden")
            return
        try:
            infos = socket.getaddrinfo(host, port, 0, socket.SOCK_STREAM)
        except OSError as e:
            note("failed %s: resolve: %s" % (target, e))
            reply(conn, b"502 Bad Gateway")
            return
        addrs = []
        for info in infos:
            ip = info[4][0]
            if ip not in addrs:
                addrs.append(ip)
        if not addrs or any(not ipaddress.ip_address(a.split("%")[0]).is_global for a in addrs):
            note("refused %s: resolves beyond the global internet: %s" % (target, addrs))
            reply(conn, b"403 Forbidden")
            return
        upstream, used, last = None, None, None
        for ip in addrs:
            try:
                upstream = socket.create_connection((ip, port), timeout=10)
                used = ip
                break
            except OSError as e:
                last = e
        if upstream is None:
            note("failed %s: connect: %s" % (target, last))
            reply(conn, b"502 Bad Gateway")
            return
        note("ok %s %s" % (target, used))
        conn.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
        if rest:
            upstream.sendall(rest)
        splice(conn, upstream)
    except OSError:
        conn.close()


def egress(path, hosts_csv):
    die_with_parent()
    hosts = {h.strip().lower() for h in hosts_csv.split(",") if h.strip()}
    os.umask(0o077)  # the socket is its owner's only
    tmp = path + ".tmp"
    try:
        os.unlink(tmp)
    except FileNotFoundError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(tmp)
    server.listen(64)
    os.rename(tmp, path)  # the socket appears under its name only once it listens
    while True:
        conn, _ = server.accept()
        threading.Thread(target=handle, args=(conn, hosts, path + ".log"), daemon=True).start()


def forward(conn, path):
    try:
        upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        upstream.connect(path)
    except OSError:
        conn.close()
        return
    splice(conn, upstream)


def bridge(path, port_file):
    die_with_parent()
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", 0))
    server.listen(64)
    tmp = port_file + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(server.getsockname()[1]))
    os.rename(tmp, port_file)  # the port is written once it listens
    while True:
        conn, _ = server.accept()
        threading.Thread(target=forward, args=(conn, path), daemon=True).start()


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "egress":
        egress(sys.argv[2], sys.argv[3])
    elif len(sys.argv) == 4 and sys.argv[1] == "bridge":
        bridge(sys.argv[2], sys.argv[3])
    else:
        sys.stderr.write("usage: fence-proxy.py egress <socket> <hosts> | bridge <socket> <port-file>\n")
        sys.exit(2)
