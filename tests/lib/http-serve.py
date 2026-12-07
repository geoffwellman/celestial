"""Serve a directory over HTTP on a port the kernel picks (see tests/lib/ports.sh).

    python3 tests/lib/http-serve.py <port-file> [dir] [host]

Binds <host> (default 127.0.0.1) port 0, writes the port it got to
<port-file> once it is listening, and serves <dir> (default the cwd) quietly.
"""
import functools
import http.server
import os
import sys

port_file = sys.argv[1]
root = sys.argv[2] if len(sys.argv) > 2 else os.getcwd()
host = sys.argv[3] if len(sys.argv) > 3 else "127.0.0.1"


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


srv = http.server.ThreadingHTTPServer((host, 0), functools.partial(Quiet, directory=root))
with open(port_file + ".tmp", "w") as f:
    f.write(str(srv.server_address[1]))
os.replace(port_file + ".tmp", port_file)
srv.serve_forever()
