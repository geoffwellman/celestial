"""A small app behind a password, for tests/qa-record.test.sh: python3 qa-signin-app.py <host> <port> <notes-dir>.

It knows one password, $APP_PASSWORD, and writes what it saw into <notes-dir>:
  secrets       each password that signed in
  home          its HOME, and what that folder held at the start
  ps            every command line on the box at each sign-in
  other-device  what another device gets, asking on 127.0.0.2 (standing in for the box's address on the network): "refused",
                or the page it is shown and the answer to a password that is not this recording's
  seen          the pages it served to a signed-in browser
It also prints the password, as a careless app does, so a test can look for it in the preview's log.

  /login   the form         /away?<host>  a link to the form on another host
  /        signed in only   /once    always sends the browser back to the form
  /checkout  signed in only, and shows the index.html of the checkout it runs in
  /secret, /secret-upper, /secret-shadow, /secret-bare, /secret-frame  signed in, and show the password: as it is, in
           capitals by a style, in an element of a component's shadow root, straight in the shadow root, in a frame
It answers a request sent to it as a proxy too, whatever host that names.
"""
import http.server
import os
import secrets
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

host, port, notes = sys.argv[1], int(sys.argv[2]), sys.argv[3]
password = os.environ.get("APP_PASSWORD", "")
sessions = set()


def note(name, text):
    with open(os.path.join(notes, name), "a", encoding="utf-8") as f:
        f.write(text + "\n")


def other_device():
    base = f"http://127.0.0.2:{port}"
    try:
        shown = urllib.request.urlopen(f"{base}/", timeout=5)
    except OSError:
        return "refused"
    try:
        urllib.request.urlopen(f"{base}/login", b"password=Rec-of-an-earlier-recording", timeout=5)
        return f"{urllib.parse.urlparse(shown.url).path}, signed in"
    except urllib.error.HTTPError as e:
        return f"{urllib.parse.urlparse(shown.url).path}, {e.code}"


class App(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def page(self, body, status=200):
        data = f"<!doctype html><title>app</title>{body}".encode()
        self.send_response(status)
        self.send_header("content-type", "text/html")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def go(self, where, cookie=None):
        self.send_response(302)
        self.send_header("location", where)
        if cookie:
            self.send_header("set-cookie", f"session={cookie}; Path=/; HttpOnly")
        self.end_headers()

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/login":
            return self.page('<form method="post" action="/login"><input id="who" name="who"><input id="password" type="password" '
                             'name="password"><button type="submit">Sign in</button></form>')
        if path == "/away":
            return self.page(f'<a id="sso" href="http://{self.path.split("?")[1]}:{port}/login">Sign in elsewhere</a>')
        if self.headers.get("cookie", "").removeprefix("session=") not in sessions or path == "/once":
            return self.go("/login")
        note("seen", path)
        shown = {
            "/checkout": open("index.html", encoding="utf-8").read() if path == "/checkout" else "",
            "/secret": password,
            "/secret-upper": f'<b style="text-transform: uppercase">{password}</b>',
            "/secret-shadow": f'<span id="c"></span><script>c.attachShadow({{mode: "open"}}).innerHTML = "<i>{password}</i>"</script>',
            "/secret-bare": f'<span id="c"></span><script>c.attachShadow({{mode: "open"}}).innerHTML = "{password}"</script>',
            "/secret-frame": '<iframe src="/secret"></iframe>',
        }.get(path, "")
        return self.page(f'<nav class="account">Signed in</nav><h1>The real screen</h1><p>{shown}</p>')

    def do_POST(self):
        form = urllib.parse.parse_qs(self.rfile.read(int(self.headers.get("content-length", 0))).decode())
        given = form.get("password", [""])[0]
        if not password or given != password:
            return self.page("<p>Wrong password</p>", 401)
        print(f"signed in {form.get('who', [''])[0]} with {given}", flush=True)
        note("secrets", given)
        note("ps", subprocess.run(["ps", "-eo", "args"], capture_output=True, text=True, check=False).stdout)
        note("other-device", other_device())
        token = secrets.token_hex(8)
        sessions.add(token)
        return self.go("/", token)


home = os.environ.get("HOME", "")
note("home", f"{home}: {len(os.listdir(home)) if os.path.isdir(home) else 'missing'}")
http.server.ThreadingHTTPServer((host, port), App).serve_forever()
