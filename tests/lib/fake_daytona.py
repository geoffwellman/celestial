#!/usr/bin/env python3
"""A FAKE DAYTONA v2 for the tests (tests/sandbox-daytona.test.sh): the platform
API (`/sandboxes...`) and each sandbox's toolbox API (`/toolbox/<id>/...`) on
127.0.0.1, answering with the documented example bodies in
tests/fixtures/daytona/ (copied from https://www.daytona.com/docs/api/daytona/sandboxes.md
and https://www.daytona.com/docs/api/toolbox/processes.md, files.md) filled in
with this sandbox's values.

    fake_daytona.py <state dir>

Writes <state dir>/port once listening. Every request is one JSON line in
<state dir>/requests.log: method, path (with query) and whether it carried
`Authorization: Bearer $FAKE_DAYTONA_KEY` (anything else is answered 401). A
create's body is kept in <state dir>/create-<id>.json. Each access token
minted (`POST /sandboxes/<id>/access-token`, a random token in the documented
body) is one JSON line in <state dir>/access-tokens.log: the sandbox, the
request body and the token. A sandbox names an SSH gateway at 127.0.0.1:2222;
nothing listens there (the tests' ssh is a stand-in).

A sandbox's files live under <state dir>/sb/<id>/root/; a process runs on
this host with its working directory (and a program or environment value
under /cel) mapped into it. A process asked to run as root is not run: it is
logged, and `mkdir -p /cel` is done in the mapped root.

Faults, read from <state dir>/faults.json on each request:
    {"GET /sandboxes/": {"status": 503, "times": 2}, "POST /processes": {"hang": 30}}
a key matches a request whose "METHOD path" starts with it (the toolbox
prefix /toolbox/<id> removed); `times` counts down (absent: forever).
Seeding a sandbox nobody recorded: POST /_fake/seed with its labels.

Images (tests/sandbox-daytona-image.test.sh), from
https://www.daytona.com/docs/api/daytona/images.md: POST /images with a JSON
`name` and inline `dockerfile` (kept in <state dir>/image-<id>.json) answers
202 with the image's id; GET /images/<id or name> reads it, and each read
moves it one step, pending -> building -> ready. A build started while
<state dir>/build-fail exists ends `failed` with that file's text as its
`error`; one started while <state dir>/build-end exists ends in the status
that file names; one stays `building` while <state dir>/build-hang exists.
While <state dir>/no-image-scope exists, every image route answers 403, as
for a key without read:images and write:images.
"""
import base64
import http.server
import json
import os
import random
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid

STATE = sys.argv[1]
FIX = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixtures", "daytona")
KEY = os.environ.get("FAKE_DAYTONA_KEY", "")
SSH_PORT = 2222
LOCK = threading.Lock()
BOXES = {}  # id -> sandbox dict
PROCS = {}  # id -> process dict
CREATED = {}  # idempotency key -> sandbox id
IMAGES = {}  # id -> image dict


def fixture(name):
    with open(os.path.join(FIX, name)) as f:
        return json.load(f)


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def root_of(sid):
    return os.path.join(STATE, "sb", sid, "root")


def mapped(sid, path):
    return os.path.join(root_of(sid), path.lstrip("/"))


def faults_for(key):
    p = os.path.join(STATE, "faults.json")
    with LOCK:
        try:
            with open(p) as f:
                faults = json.load(f)
        except (OSError, ValueError):
            return None
        for k, v in faults.items():
            if key.startswith(k):
                if "times" in v:
                    if v["times"] <= 0:
                        continue
                    v["times"] -= 1
                    with open(p, "w") as f:
                        json.dump(faults, f)
                return v
    return None


def new_sandbox(labels, body):
    sid = str(uuid.uuid4())  # the bare UUID form the SSH docs name
    s = fixture("sandbox.json")
    s.pop("cursor", None)
    s.update({
        "id": sid,
        "name": body.get("name") or "sandbox-" + sid[4:10],
        "labels": labels,
        "status": "running",
        "persistent": bool(body.get("persistent")),
        "cores_max": body.get("cores_max") or 1,
        "cpu": body.get("cores_max") or 1,
        "memory_max_mib": body.get("memory_max_mib") or 1024,
        "memory_mib": body.get("memory_max_mib") or 1024,
        "disk_mib": 10240,
        "disk_max_mib": 10240,
        "created_at": now_iso(),
        "started_at": os.environ.get("FAKE_DAYTONA_STARTED_AT") or now_iso(),
        "stopped_at": None,
        "deleted_at": None,
        "error": None,
        "lifecycle_policy": body.get("lifecycle_policy"),
        "toolbox_proxy_url": "http://127.0.0.1:%d/toolbox" % PORT,
        "ssh_gateway_host": "127.0.0.1",
        "ssh_gateway_port": SSH_PORT,
        "env": body.get("env") or {},
    })
    os.makedirs(root_of(sid), exist_ok=True)
    BOXES[sid] = s
    return s


def public(s):
    return {k: v for k, v in s.items() if k != "env"}


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, code, body=None, raw=None, ctype="application/json"):
        data = raw if raw is not None else (b"" if body is None else json.dumps(body).encode())
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def error(self, code, ecode, msg):
        e = fixture("error.json")
        e.update({"code": ecode, "message": msg, "retry_after_seconds": 0, "source": "FAKE_DAYTONA"})
        self.reply(code, e)

    def body(self):
        n = int(self.headers.get("content-length") or 0)
        return self.rfile.read(n) if n else b""

    def handle_any(self, method):
        u = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True))
        raw = self.body()
        auth = self.headers.get("authorization") == "Bearer " + KEY and KEY != ""
        with LOCK:
            with open(os.path.join(STATE, "requests.log"), "a") as f:
                f.write(json.dumps({"method": method, "path": self.path, "auth": auth}) + "\n")
        parts = [p for p in u.path.split("/") if p]
        if parts[:2] == ["_fake", "seed"]:
            s = new_sandbox(json.loads(raw or b"{}").get("labels", {}), {})
            return self.reply(200, public(s))
        if not auth:
            return self.error(401, "UNAUTHORIZED", "missing or invalid authentication")
        sid = None
        if parts and parts[0] == "toolbox":
            sid, parts = parts[1], parts[2:]
        key = method + " /" + "/".join(parts)
        f = faults_for(key)
        if f:
            if "hang" in f:
                time.sleep(f["hang"])
            if "status" in f:
                return self.error(f["status"], "OVERLOADED", "the fake is overloaded (injected)")
        if sid is not None:
            return self.toolbox(method, sid, parts, q, raw)
        return self.platform(method, parts, q, raw)

    def platform(self, method, parts, q, raw):
        if parts and parts[0] == "images":
            return self.images(method, parts, q, raw)
        if parts == ["sandboxes"] and method == "POST":
            body = json.loads(raw)
            with LOCK:
                ik = body.get("idempotency_key")
                if ik and ik in CREATED:
                    s = BOXES[CREATED[ik]]
                else:
                    s = new_sandbox(body.get("labels") or {}, body)
                    if ik:
                        CREATED[ik] = s["id"]
                    with open(os.path.join(STATE, "create-%s.json" % s["id"]), "w") as f:
                        json.dump(body, f)
            op = fixture("create.json")
            op.update({"id": s["id"], "name": s["name"], "status": "pending", "toolbox_proxy_url": s["toolbox_proxy_url"],
                       "access_token": None, "access_token_expires_at": None, "lifecycle_policy": s["lifecycle_policy"]})
            return self.reply(202, op)
        if parts == ["sandboxes"] and method == "GET":
            items = []
            for s in BOXES.values():
                it = public(s)
                it["cursor"] = s["id"]
                items.append(it)
            return self.reply(200, {"sandboxes": items, "next_cursor": None})
        if len(parts) >= 2 and parts[0] == "sandboxes":
            s = BOXES.get(parts[1])
            if s is None:
                return self.error(404, "NOT_FOUND", "sandbox not found")
            if len(parts) == 2 and method == "GET":
                return self.reply(200, public(s))
            if len(parts) == 2 and method == "DELETE":
                with LOCK:
                    BOXES.pop(parts[1], None)
                return self.reply(202, {"id": parts[1], "status": "deleting"})
            if len(parts) == 3 and method == "POST" and parts[2] == "access-token":
                body = json.loads(raw or b"null")
                tok = fixture("access-token.json")
                tok.update({"access_token": "dsat_" + "".join(random.choice("0123456789abcdef") for _ in range(32)),
                            "expires_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + ((body or {}).get("ttl_seconds") or 3600))),
                            "operations": (body or {}).get("operations") or ["ssh"], "ports": (body or {}).get("ports")})
                with LOCK:
                    with open(os.path.join(STATE, "access-tokens.log"), "a") as f:
                        f.write(json.dumps({"sandbox": s["id"], "body": body, "token": tok["access_token"]}) + "\n")
                return self.reply(201, tok)
            if len(parts) == 3 and method == "POST" and parts[2] in ("stop", "start"):
                if parts[2] == "stop":
                    s.update({"status": "stopped", "stopped_at": now_iso()})
                else:
                    s.update({"status": "running", "started_at": now_iso()})
                return self.reply(202, {"id": s["id"], "status": s["status"]})
        return self.error(404, "NOT_FOUND", "no such route in the fake")

    def images(self, method, parts, q, raw):
        if os.path.exists(os.path.join(STATE, "no-image-scope")):
            return self.error(403, "FORBIDDEN", "the caller does not have access to this operation")
        if parts == ["images"] and method == "POST":
            body = json.loads(raw)
            name, df = body.get("name"), body.get("dockerfile")
            if not name or not df:
                return self.error(400, "BAD_REQUEST", "the fake builds only a named inline dockerfile")
            with LOCK:
                old = next((i for i in IMAGES.values() if i["name"] == name), None)
                if old is not None:
                    if old["dockerfile"] != df:
                        return self.error(409, "IMAGE_NAME_TAKEN", "the image name is taken by different content")
                    return self.reply(202, {"id": old["id"], "status": old["status"]})
                iid = "img_" + "".join(random.choice("abcdefghjkmnpqrstuvwxyz23456789") for _ in range(16))
                img = fixture("image.json")
                fail = os.path.join(STATE, "build-fail")
                end = os.path.join(STATE, "build-end")
                img.update({
                    "id": iid, "name": name, "anonymous": False, "status": "pending", "error": None,
                    "bytes": None, "layer_count": None, "class": "linux", "origin": "dockerfile",
                    "default": False, "deprecated": False, "platform": False, "disk_mib": None,
                    "expires_at": None, "format_outdated": False, "format_version": 2,
                    "imported_from": None, "region_id": body.get("region_id") or "us",
                    "region_ids": [body.get("region_id") or "us"], "created_at": now_iso(), "updated_at": now_iso(),
                    "dockerfile": df,
                    "fail": open(fail).read().strip() if os.path.exists(fail) else None,
                    "end": open(end).read().strip() if os.path.exists(end) else "ready",
                })
                IMAGES[iid] = img
                with open(os.path.join(STATE, "image-%s.json" % iid), "w") as f:
                    json.dump(body, f)
            op = fixture("image-accepted.json")
            op.update({"id": iid, "status": "pending"})
            return self.reply(202, op)
        if len(parts) == 2 and method == "GET":
            img = IMAGES.get(parts[1]) or next((i for i in IMAGES.values() if i["name"] == parts[1]), None)
            if img is None:
                return self.error(404, "IMAGE_NOT_FOUND", "image not found")
            hang = os.path.exists(os.path.join(STATE, "build-hang"))
            with LOCK:
                if img["status"] == "pending":
                    img["status"] = "building"
                elif img["status"] == "building" and not hang:
                    img.update({"status": "failed", "error": img["fail"]} if img["fail"] else
                               {"status": img["end"], "bytes": 1 << 30, "layer_count": 9})
                img["updated_at"] = now_iso()
            if q.get("wait") and img["status"] == "building" and hang:
                time.sleep(min(int(q.get("timeout_ms") or 30000), 1000) / 1000.0)
            return self.reply(200, {k: v for k, v in img.items() if k not in ("dockerfile", "fail", "end")})
        return self.error(404, "NOT_FOUND", "no such image route in the fake")

    def toolbox(self, method, sid, parts, q, raw):
        s = BOXES.get(sid)
        if s is None or s["status"] != "running":
            return self.error(404, "NOT_FOUND", "sandbox not running")
        if parts == ["processes"] and method == "POST":
            return self.start(s, json.loads(raw), int(q.get("waitMs") or 0))
        if parts == ["processes:kill"] and method == "POST":
            tag = json.loads(raw).get("tag")
            for p in PROCS.values():
                if p["rec"].get("tag") == tag and p.get("popen"):
                    p["popen"].kill()
            return self.reply(200, {"killed": 0})
        if len(parts) >= 2 and parts[0] == "processes":
            p = PROCS.get(parts[1])
            if p is None:
                return self.error(404, "PROCESS_NOT_FOUND", "no such process")
            if len(parts) == 2:
                return self.reply(200, p["rec"])
            if parts[2] == "wait":
                p["done"].wait(int(q.get("timeoutMs") or 60000) / 1000.0)
                r = p["rec"]
                return self.reply(200, {"exitCode": r.get("exitCode"), "reason": r.get("reason") or "timed_out", "signal": None})
            if parts[2] == "logs":
                return self.reply(200, self.logs(p))
        if parts == ["files", "folder"] and method == "POST":
            os.makedirs(mapped(sid, q["path"]), exist_ok=True)
            return self.reply(201, None)
        if parts == ["files", "upload"] and method == "POST":
            data = self.multipart_file(raw)
            if data is None:
                return self.error(400, "BAD_REQUEST", "missing file part")
            dst = mapped(sid, q["path"])
            if not os.path.isdir(os.path.dirname(dst)):
                return self.error(404, "FILE_NOT_FOUND", "parent missing")
            with open(dst, "wb") as f:
                f.write(data)
            return self.reply(200, None)
        if parts == ["files", "permissions"] and method == "POST":
            os.chmod(mapped(sid, q["path"]), int(q.get("mode") or "644", 8))
            return self.reply(200, None)
        if parts == ["files", "info"] and method == "GET":
            p = mapped(sid, q["path"])
            if not os.path.exists(p):
                return self.error(404, "FILE_NOT_FOUND", "no such file")
            info = fixture("fileinfo.json")
            info.update({"path": q["path"], "name": os.path.basename(p), "isDir": os.path.isdir(p), "size": os.path.getsize(p)})
            return self.reply(200, info)
        if parts == ["files", "download"] and method == "GET":
            p = mapped(sid, q["path"])
            if not os.path.isfile(p):
                return self.error(404, "FILE_NOT_FOUND", "no such file")
            with open(p, "rb") as f:
                return self.reply(200, raw=f.read(), ctype="application/octet-stream")
        return self.error(404, "NOT_FOUND", "no such toolbox route in the fake")

    def multipart_file(self, raw):
        ct = self.headers.get("content-type", "")
        if "boundary=" not in ct:
            return None
        b = ("--" + ct.split("boundary=", 1)[1].strip('"')).encode()
        for part in raw.split(b):
            head, sep, data = part.partition(b"\r\n\r\n")
            if sep and b'name="file"' in head:
                return data[:-2] if data.endswith(b"\r\n") else data
        return None

    def start(self, s, req, wait_ms):
        sid = s["id"]
        pid = "proc_%06d" % (len(PROCS) + 1)
        rec = fixture("process.json")
        rec.update({"id": pid, "argv": req.get("argv"), "cwd": req.get("cwd"), "tag": req.get("tag"),
                    "user": req.get("user"), "state": "running", "createdAt": now_iso(), "startedAt": now_iso(),
                    "timeoutMs": req.get("timeoutMs") or 0, "logs": None})
        for k in ("exitCode", "exitedAt", "reason", "signal"):
            rec.pop(k, None)
        p = {"rec": rec, "frames": [], "done": threading.Event(), "popen": None}
        PROCS[pid] = p
        argv = list(req.get("argv") or [])
        if req.get("user") == "root":
            with LOCK:
                with open(os.path.join(STATE, "root.log"), "a") as f:
                    f.write(json.dumps(argv) + "\n")
            os.makedirs(mapped(sid, "/cel"), exist_ok=True)
            self.finish_proc(p, 0, b"", b"")
        else:
            threading.Thread(target=self.run_proc, args=(s, p, argv, req), daemon=True).start()
            p["done"].wait(wait_ms / 1000.0)
        return self.reply(201, rec)

    @staticmethod
    def finish_proc(p, code, out, err, reason="exited"):
        n = 0
        for ch, data in (("stdout", out), ("stderr", err)):
            for i in range(0, len(data), 1000):
                n += 1
                p["frames"].append({"channel": ch, "cursor": str(n), "data": base64.b64encode(data[i:i + 1000]).decode(), "timestamp": 0})
        p["rec"].update({"state": "terminal", "exitCode": code, "exitedAt": now_iso(), "reason": reason})
        p["done"].set()

    def run_proc(self, s, p, argv, req):
        sid = s["id"]
        cwd = mapped(sid, req.get("cwd") or "/")
        os.makedirs(cwd, exist_ok=True)
        if argv and argv[0].startswith("/cel"):
            argv[0] = mapped(sid, argv[0])
        env = dict(os.environ)
        for k, v in (s.get("env") or {}).items():
            env[k] = mapped(sid, v) if v == "/cel" or v.startswith("/cel/") else v
        t = (req.get("timeoutMs") or 0) / 1000.0 or None
        try:
            pp = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            p["popen"] = pp
            out, err = pp.communicate(timeout=t)
            self.finish_proc(p, pp.returncode, out, err)
        except subprocess.TimeoutExpired:
            pp.kill()
            out, err = pp.communicate()
            self.finish_proc(p, None, out, err, reason="timed_out")
        except OSError as e:
            self.finish_proc(p, 127, b"", str(e).encode())

    @staticmethod
    def logs(p):
        page = fixture("logs.json")
        page.update({"eof": p["done"].is_set(), "frames": p["frames"], "nextCursor": str(len(p["frames"])),
                     "truncatedHead": False, "firstAvailableCursor": None})
        return page

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_DELETE(self):
        self.handle_any("DELETE")


srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
PORT = srv.server_address[1]
with open(os.path.join(STATE, "port.tmp"), "w") as f:
    f.write(str(PORT))
os.rename(os.path.join(STATE, "port.tmp"), os.path.join(STATE, "port"))
srv.serve_forever()
