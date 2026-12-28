#!/usr/bin/env python3
"""A FAKE DAYTONA V2 (api.daytona.com) for the tests
(tests/sandbox-daytona-v2.test.sh): the platform API (`/sandboxes...`,
`/images...`, `/api-keys/current`, `/orgs/<org>/audit-logs`) and each
sandbox's toolbox API (`/toolbox/<id>/...`) on 127.0.0.1, answering with the
documented example bodies in tests/fixtures/daytona-v2/ (from the published
pages https://www.daytona.com/docs/api/daytona/sandboxes.md, images.md,
api-keys.md, organizations.md and api/toolbox/processes.md, files.md, read
2026-12-16) filled in with this sandbox's values.

    fake_daytona_v2.py <state dir>

Writes <state dir>/port once listening. Every request is one JSON line in
<state dir>/requests.log: method, path (with query) and whether it carried
`Authorization: Bearer $FAKE_DAYTONA_V2_KEY` (anything else is 401). A
create's body is kept in <state dir>/create-<id>.json; each body is a line of
<state dir>/sandbox-posts.log. A second create with the same
`idempotency_key` answers the first sandbox (202), as Daytona does. Each SSH
access token minted (POST /sandboxes/<id>/access-token) is one JSON line in
<state dir>/access-tokens.log: the sandbox, the body and the token. Its
gateway is 127.0.0.1:2222; nothing listens there.

A sandbox moves one step per read: queued -> booting -> running, stopping ->
stopped, booting (after a start) -> running. One created while
<state dir>/slow-create exists stays `queued` for the seconds that file
names. A stop of one stopped, or a start of one running, is 409 CONFLICT.
POST /sandboxes/<id>/reset-idle-timer sets its last activity to now; PATCH
/sandboxes/<id>/lifecycle-policy sets `timeout_seconds` and `on_timeout`
(its `timeout_at` that far from now). DELETE marks it `deleting`; it goes on
its next read, or once <state dir>/slow-delete is removed.

GET /sandboxes, deprecated, answers 410 GONE, as a deployment that serves
lists from search does: GET /sandboxes/search filters by `labels` (a JSON
object every pair of which a sandbox's labels contain), pages by `limit` and
`cursor`, and leaves out each sandbox id listed in <state dir>/search-hidden
(search "may be briefly stale after a change"). While <state dir>/search-off
exists it is the other way round, as where search is not enabled: search
answers 501 SEARCH_NOT_CONFIGURED and GET /sandboxes lists every sandbox
(no label filter). <state dir>/page-size caps a page of either.

A process (POST /toolbox/<id>/processes) runs its argv on this host, every
`/cel` path mapped into <state dir>/sb/<id>/root/, each one JSON line in
<state dir>/commands.log (argv, cwd, tag). Past its timeoutMs it is killed and
ends `timed_out`. POST /processes:kill kills every process with the tag.

Faults, read from <state dir>/faults.json on each request:
    {"GET /sandboxes/": {"status": 503, "times": 2}, "POST /processes": {"hang": 30}}
a key matches a request whose "METHOD path" starts with it (the toolbox
prefix /toolbox/<id> removed); `times` counts down (absent: forever).

The audit log is refused (403 ENTITLEMENT_REQUIRED), as for a project API key
on a plan without it, unless <state dir>/audit-entitled exists. A start
through the API with the key is entered as the key's (actor_kind api_key);
POST /_fake/start {"id": <sandbox>, "by": "dashboard"|"none"} starts one as
its owner at the dashboard (actor_kind user, no key) or with no entry; POST /_fake/stop {"id": <sandbox>} stops one as Daytona or the owner does (with
"lifetime": true, at its lifetime timeout, due now). Both start and stop take
"at" (unix seconds: the time the provider dates it; null for none; now when
absent), so a test can pin the times Daytona gives. POST
/_fake/seed {"labels": {...}} makes a running sandbox nobody recorded.

Images: POST /images with `name` and `dockerfile` (kept in
<state dir>/image-<id>.json) answers 202, `pending`; a name already taken is
409. GET /images/<id or name> moves it pending -> building -> ready, or
`failed` with <state dir>/build-fail's text as its `error`.
"""
import base64
import http.server
import json
import os
import re
import random
import signal
import string
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid

STATE = sys.argv[1]
FIX = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixtures", "daytona-v2")
KEY = os.environ.get("FAKE_DAYTONA_V2_KEY", "")
ORG = str(uuid.uuid4())
SSH_PORT = 2222
LOCK = threading.Lock()
BOXES = {}  # id -> sandbox dict
READY = {}  # id -> when a slow create leaves `queued`
PROCS = {}  # (sandbox id, process id) -> process dict
IMAGES = {}  # id -> image dict
AUDIT = []  # audit log entries, oldest first
OWNER = {"actor_user_id": str(uuid.uuid4()), "actor_email": "owner@example.com"}
CEL = re.compile(r"(?<![A-Za-z0-9_./:-])/cel(?=/|'|\"|\s|:|$)")


def fixture(name):
    with open(os.path.join(FIX, name)) as f:
        return json.load(f)


def iso(t=None):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() if t is None else t))


def exists(name):
    return os.path.exists(os.path.join(STATE, name))


def log(name, rec):
    with open(os.path.join(STATE, name), "a") as f:
        f.write(json.dumps(rec) + "\n")


def root_of(sid):
    return os.path.join(STATE, "sb", sid, "root")


def mapped(sid, path):
    return os.path.join(root_of(sid), path.lstrip("/"))


def map_text(sid, text):
    return CEL.sub(lambda m: os.path.join(root_of(sid), "cel"), text)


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


def policy_of(lp):
    p = fixture("lifecycle-policy.json")["lifecycle_policy"]
    p.update({k: lp.get(k) for k in ("idle_expiry_seconds", "on_idle_timeout", "timeout_seconds",
                                      "on_timeout", "wake_on_request") if k in lp})
    now = time.time()
    p.update({"last_activity_at": iso(now), "last_activity_source": "api",
              "idle_timeout_at": iso(now + (p.get("idle_expiry_seconds") or 0)),
              "timeout_at": iso(now + p["timeout_seconds"]) if p.get("timeout_seconds") else None})
    return p


def new_sandbox(body):
    # ids as Daytona v2 mints them (sbx_<22 base62>-<region>, seen live 2026-12-16), not UUIDs:
    # a UUID-only check passed here while every real v2 sandbox was refused its model link
    sid = "sbx_" + "".join(random.choices(string.ascii_letters + string.digits, k=22)) + "-us-east-ash-1"
    s = fixture("sandbox.json")
    for k in ("deleted_at", "desktop", "error", "forked_from", "imported_from", "mac_boot_mode",
              "reservation_id", "spot_evicted_at", "stopped_at", "user"):
        s.pop(k, None)
    s.update({
        "id": sid, "name": body.get("name") or "sandbox-" + sid[:8], "labels": body.get("labels") or {},
        "status": "queued", "class": "linux", "persistent": bool(body.get("persistent")),
        "cores_max": body.get("cores_max", 1), "cpu": body.get("cores_max", 1),
        "memory_mib": body.get("memory_mib", 1024), "memory_max_mib": body.get("memory_max_mib", 1024),
        "disk_mib": body.get("disk_mib", 10240), "disk_max_mib": body.get("disk_max_mib", 10240),
        "gpu_count": 0, "spot": False, "kvm": False, "port_map": [], "snapshot": None,
        "image": {"name": body["image"]} if body.get("image") else None,
        "image_ref": body.get("image") or "daytona-default",
        "region_id": body.get("region_id") or "us-east-1",
        "ssh_gateway_host": "127.0.0.1", "ssh_gateway_port": SSH_PORT,
        "toolbox_proxy_url": "http://127.0.0.1:%d/toolbox" % PORT,
        "lifecycle_policy": policy_of(body.get("lifecycle_policy") or {}),
        "env": body.get("env") or {},
        "created_at": os.environ.get("FAKE_DAYTONA_CREATED_AT") or iso(),
        "updated_at": iso(), "started_at": None, "last_activity_at": iso(),
        "create_timeout_at": iso(time.time() + (body.get("create_timeout_seconds") or 600)),
        "idempotency_key": body.get("idempotency_key"),
    })
    os.makedirs(root_of(sid), exist_ok=True)
    BOXES[sid] = s
    if exists("slow-create"):
        with open(os.path.join(STATE, "slow-create")) as f:
            READY[sid] = time.time() + float(f.read().strip() or 0)
    return s


def advance(s):
    if s["status"] == "deleting" and not exists("slow-delete"):
        BOXES.pop(s["id"], None)
        return
    if s["status"] == "queued" and time.time() < READY.get(s["id"], 0):
        return
    step = {"queued": "booting", "booting": "running", "stopping": "stopped"}
    if s["status"] in step:
        s["status"] = step[s["status"]]
        s["updated_at"] = iso()
        if s["status"] == "running":
            s["started_at"] = iso()
        if s["status"] == "stopped":
            s["stopped_at"] = iso()


def stamp(b):
    """The time a fake start or stop is dated (see the header): `at`, or now."""
    if "at" not in b:
        return iso()
    return None if b["at"] is None else iso(b["at"])


def shown(s):
    return {k: v for k, v in s.items() if k not in ("env", "idempotency_key")}


def audit(s, action, by):
    """One audit log entry as the documented example has it: by "key" (the
    API key's), or "dashboard" (the owner's login, no key)."""
    e = dict(fixture("audit-logs.json")["audit_logs"][0])
    e.update(OWNER)
    e.update({"id": str(uuid.uuid4()), "org_id": ORG, "action": action, "target_type": "sandbox",
              "target_id": s["id"], "status_code": 200, "error_message": None, "metadata": {},
              "ip_address": "203.0.113.7", "created_at": iso(), "actor_partner": None})
    if by == "key":
        e.update({"actor_kind": "api_key", "actor_key_id": str(uuid.uuid4()), "actor_key_prefix": KEY[:6],
                  "user_agent": "curl/8.5.0"})
    else:
        e.update({"actor_kind": "user", "actor_key_id": None, "actor_key_prefix": None,
                  "actor_service_account_id": None, "user_agent": "Mozilla/5.0 (X11; Linux x86_64) Firefox/140.0"})
    AUDIT.append(e)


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
        e.update({"code": ecode, "message": msg, "source": "fake", "trace_id": uuid.uuid4().hex})
        for k in ("bytes", "current", "entitlement", "feature", "limit", "max", "max_bytes",
                  "replacement", "retry_after_seconds"):
            e.pop(k, None)
        self.reply(code, e)

    def tb_error(self, code, ecode, msg):
        e = fixture("toolbox-error.json")
        e.update({"code": ecode, "message": msg, "source": "fake", "trace_id": uuid.uuid4().hex})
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
            log("requests.log", {"method": method, "path": self.path, "auth": auth})
        parts = [urllib.parse.unquote(p) for p in u.path.split("/") if p]
        if parts[:1] == ["_fake"]:
            return self.fake(parts[1:], json.loads(raw or b"{}"))
        if not auth:
            return self.error(401, "UNAUTHORIZED", "Missing or invalid authentication")
        sid = None
        if parts and parts[0] == "toolbox":
            sid, parts = parts[1], parts[2:]
        f = faults_for(method + " /" + "/".join(parts))
        if f:
            if "hang" in f:
                time.sleep(f["hang"])
            if "status" in f:
                return self.error(f["status"], "OVERLOADED", "the fake is overloaded (injected)")
        if sid is not None:
            return self.toolbox(method, sid, parts, q, raw)
        return self.platform(method, parts, q, raw)

    def fake(self, parts, b):
        if parts == ["seed"]:
            with LOCK:
                s = new_sandbox({"labels": b.get("labels", {}), "persistent": True})
                s["status"] = "running"
            return self.reply(200, shown(s))
        s = BOXES.get(b.get("id", ""))
        if s is None:
            return self.error(404, "NOT_FOUND", "no such sandbox")
        with LOCK:
            if parts == ["start"]:
                s.update({"status": "running", "started_at": stamp(b), "updated_at": iso()})
                if b.get("by", "dashboard") != "none":
                    audit(s, "start", "dashboard")
            elif parts == ["stop"]:
                s.update({"status": "stopped", "stopped_at": stamp(b), "updated_at": iso()})
                if b.get("lifetime"):
                    # Its lifetime timeout came due now, and stopped it.
                    s["lifecycle_policy"]["timeout_at"] = s["stopped_at"]
        return self.reply(200, shown(s))

    def platform(self, method, parts, q, raw):
        if parts == ["api-keys", "current"] and method == "GET":
            k = fixture("api-key.json")
            k.update({"name": "fake", "key_prefix": KEY[:6], "key_suffix": KEY[-4:],
                      "project_permissions": ["read:sandboxes", "write:sandboxes", "delete:sandboxes", "write:images"],
                      "revoked_at": None, "expires_at": None})
            k["context"]["org_id"] = ORG
            return self.reply(200, k)
        if len(parts) == 3 and parts[0] == "orgs" and parts[2] == "audit-logs" and method == "GET":
            if parts[1] != ORG:
                return self.error(404, "NOT_FOUND", "Organization not found")
            if not exists("audit-entitled"):
                return self.error(403, "ENTITLEMENT_REQUIRED", "The organization's plan does not include this feature")
            since = q.get("start_at") or ""
            with LOCK:
                items = [e for e in AUDIT
                         if all(not q.get(k) or e.get(k) == q[k] for k in ("target_id", "target_type", "action"))
                         and e["created_at"] >= since]
            return self.reply(200, {"audit_logs": items[::-1], "next_cursor": None})
        if parts and parts[0] == "images":
            return self.images(method, parts, raw)
        if parts == ["sandboxes"] and method == "POST":
            body = json.loads(raw)
            with LOCK:
                log("sandbox-posts.log", body)
                k = body.get("idempotency_key")
                s = next((b for b in BOXES.values() if k and b.get("idempotency_key") == k), None)
                if s is None:
                    s = new_sandbox(body)
                    with open(os.path.join(STATE, "create-%s.json" % s["id"]), "w") as f:
                        json.dump(body, f)
            c = fixture("create.json")
            c.update({"id": s["id"], "name": s["name"], "status": s["status"], "image": s["image"],
                      "lifecycle_policy": s["lifecycle_policy"], "toolbox_proxy_url": s["toolbox_proxy_url"],
                      "create_timeout_at": s["create_timeout_at"], "reservation_id": None,
                      "access_token": None, "access_token_expires_at": None, "wait_cap_seconds": 0})
            return self.reply(202, c)
        listing = (parts == ["sandboxes"] or parts == ["sandboxes", "search"]) and method == "GET"
        if listing and (parts == ["sandboxes"]) != exists("search-off"):
            if exists("search-off"):
                return self.error(501, "SEARCH_NOT_CONFIGURED", "Sandbox search is not enabled")
            # Deprecated; this deployment serves lists from search.
            return self.error(410, "GONE", "This deployment serves sandbox lists from search: use GET /sandboxes/search")
        if listing:
            try:
                want = json.loads(q["labels"]) if q.get("labels") and parts[-1] == "search" else {}
            except ValueError:
                return self.error(400, "BAD_REQUEST", "labels is not a JSON object")
            if not isinstance(want, dict):
                return self.error(400, "BAD_REQUEST", "labels is not a JSON object")
            hidden = open(os.path.join(STATE, "search-hidden")).read().split() if exists("search-hidden") else []
            with LOCK:
                for s in list(BOXES.values()):
                    if s["status"] == "deleting" and not exists("slow-delete"):
                        BOXES.pop(s["id"], None)
                hits = [dict(shown(s), cursor=s["id"]) for s in BOXES.values()
                        if s["id"] not in hidden and all(s["labels"].get(k) == v for k, v in want.items())]
            start = int(q.get("cursor") or 0)
            page_max = int(open(os.path.join(STATE, "page-size")).read()) if exists("page-size") else 200
            limit = max(1, min(page_max, int(q.get("limit") or 100)))
            page = hits[start:start + limit]
            more = start + limit < len(hits)
            return self.reply(200, {"sandboxes": page, "next_cursor": str(start + limit) if more else None})
        if len(parts) >= 2 and parts[0] == "sandboxes":
            s = BOXES.get(parts[1])
            if s is None:
                return self.error(404, "NOT_FOUND", "Sandbox not found")
            rest = parts[2:]
            if not rest and method == "GET":
                with LOCK:
                    advance(s)
                if s["id"] not in BOXES:
                    return self.error(404, "NOT_FOUND", "Sandbox not found")
                return self.reply(200, shown(s))
            if not rest and method == "DELETE":
                with LOCK:
                    s.update({"status": "deleting", "updated_at": iso()})
                return self.reply(202, {"id": str(uuid.uuid4()), "status": "pending"})
            if s["status"] == "deleting":
                return self.error(409, "CONFLICT", "The sandbox is in a terminal status")
            if rest == ["access-token"] and method == "POST":
                b = json.loads(raw or b"null") or {}
                tok = base64.urlsafe_b64encode(os.urandom(24)).decode().rstrip("=")
                with LOCK:
                    log("access-tokens.log", {"sandbox": s["id"], "body": b, "token": tok})
                t = fixture("access-token.json")
                t.update({"access_token": tok, "expires_at": iso(time.time() + (b.get("ttl_seconds") or 3600)),
                          "operations": b.get("operations") or [], "ports": b.get("ports") or [],
                          "token_type": "Bearer"})
                return self.reply(201, t)
            if rest == ["reset-idle-timer"] and method == "POST":
                with LOCK:
                    s["last_activity_at"] = iso()
                    s["lifecycle_policy"]["last_activity_at"] = iso()
                return self.reply(200, {"id": s["id"], "lifecycle_policy": s["lifecycle_policy"]})
            if rest == ["lifecycle-policy"] and method == "PATCH":
                b = json.loads(raw)
                with LOCK:
                    lp = s["lifecycle_policy"]
                    lp.update({k: v for k, v in b.items()})
                    if "timeout_seconds" in b:
                        lp["timeout_at"] = iso(time.time() + b["timeout_seconds"])
                return self.reply(200, {"id": s["id"], "lifecycle_policy": s["lifecycle_policy"]})
            if len(rest) == 1 and method == "POST" and rest[0] in ("stop", "start", "resume"):
                with LOCK:
                    if rest[0] == "stop":
                        if s["status"] in ("stopped", "stopping", "paused"):
                            return self.error(409, "CONFLICT", "The sandbox cannot be stopped in its current state")
                        s.update({"status": "stopping", "updated_at": iso()})
                    else:
                        if s["status"] not in ("stopped", "paused"):
                            return self.error(409, "CONFLICT", "The sandbox cannot be started in its current state")
                        s.update({"status": "booting", "updated_at": iso()})
                        # The lifetime timeout counts the running time from each start.
                        lp = s["lifecycle_policy"]
                        if lp.get("timeout_seconds"):
                            lp["timeout_at"] = iso(time.time() + lp["timeout_seconds"])
                        audit(s, "start", "key")
                return self.reply(202, {"id": str(uuid.uuid4()), "status": "pending"})
        return self.error(404, "NOT_FOUND", "Cannot %s /%s" % (method, "/".join(parts)))

    def images(self, method, parts, raw):
        if parts == ["images"] and method == "GET":
            # Deprecated; this deployment serves image lists from search.
            return self.error(410, "GONE", "GET /images is not served on this deployment; use GET /images/search")
        if parts == ["images", "search"] and method == "GET":
            # ImageSearchPage: images, next_cursor, total, total_relation.
            items = [{k: v for k, v in i.items() if k != "fail"} for i in IMAGES.values()]
            return self.reply(200, {"images": items, "next_cursor": None, "total": len(items), "total_relation": "eq"})
        if parts == ["images"] and method == "POST":
            body = json.loads(raw)
            name, df = body.get("name"), body.get("dockerfile")
            if not name or not df:
                return self.error(400, "BAD_REQUEST", "the fake builds only a named inline dockerfile")
            with LOCK:
                if any(i["name"] == name for i in IMAGES.values()):
                    return self.error(409, "CONFLICT", "An image named %s already exists" % name)
                img = fixture("image.json")
                iid = str(uuid.uuid4())
                img.update({"id": iid, "name": name, "status": "pending", "error": None, "anonymous": False,
                            "platform": False, "default": False, "deprecated": False,
                            "region_id": body.get("region_id") or "us-east-1", "created_at": iso(),
                            "updated_at": iso(), "expires_at": None, "imported_from": None,
                            "fail": open(os.path.join(STATE, "build-fail")).read().strip() if exists("build-fail") else None})
                IMAGES[iid] = img
                with open(os.path.join(STATE, "image-%s.json" % iid), "w") as f:
                    json.dump(body, f)
            return self.reply(202, {"id": iid, "status": "pending"})
        if len(parts) == 2 and method == "GET":
            img = IMAGES.get(parts[1]) or next((i for i in IMAGES.values() if i["name"] == parts[1]), None)
            if img is None:
                return self.error(404, "NOT_FOUND", "Image not found")
            with LOCK:
                if img["status"] == "pending":
                    img["status"] = "building"
                elif img["status"] == "building":
                    img.update({"status": "failed", "error": img["fail"]} if img["fail"] else {"status": "ready"})
                img["updated_at"] = iso()
            return self.reply(200, {k: v for k, v in img.items() if k != "fail"})
        return self.error(404, "NOT_FOUND", "Cannot %s /%s" % (method, "/".join(parts)))

    def toolbox(self, method, sid, parts, q, raw):
        s = BOXES.get(sid)
        if s is None or s["status"] != "running":
            return self.tb_error(409, "SANDBOX_NOT_RUNNING", "sandbox not running")
        if parts == ["processes"] and method == "POST":
            return self.start(s, json.loads(raw))
        if parts == ["processes:kill"] and method == "POST":
            tag = json.loads(raw).get("tag")
            ids = []
            for (b, pid), p in list(PROCS.items()):
                if b == sid and p["tag"] == tag:
                    ids.append(pid)
                    self.kill(p, "killed")
            return self.reply(200, {"processIds": ids})
        if len(parts) >= 2 and parts[0] == "processes":
            p = PROCS.get((sid, parts[1]))
            if p is None:
                return self.tb_error(404, "PROCESS_NOT_FOUND", "no such process")
            if len(parts) == 2 and method == "GET":
                return self.reply(200, self.proc(p))
            if len(parts) == 2 and method == "DELETE":
                self.kill(p, "killed")
                with LOCK:
                    PROCS.pop((sid, parts[1]), None)
                return self.reply(204, None)
            if parts[2:] == ["logs"] and method == "GET":
                frames = [{"channel": ch, "cursor": str(i + 1), "data": base64.b64encode(d).decode(),
                           "timestamp": int(time.time() * 1000)}
                          for i, (ch, d) in enumerate((("stdout", p["out"]), ("stderr", p["err"]))) if d]
                page = fixture("process-logs.json")
                page.update({"eof": p["exit"] is not None, "frames": frames, "firstAvailableCursor": "1",
                             "nextCursor": str(len(frames) + 1), "truncatedHead": False})
                return self.reply(200, page)
        if parts == ["files", "folder"] and method == "POST":
            os.makedirs(mapped(sid, q["path"]), exist_ok=True)
            return self.reply(201, None)
        if parts == ["files", "upload"] and method == "POST":
            data = self.multipart_file(raw)
            if data is None:
                return self.tb_error(400, "BAD_REQUEST", "missing file part")
            dst = mapped(sid, q["path"])
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(dst, "wb") as f:
                f.write(data)
            return self.reply(200, {"path": q["path"], "size": len(data)})
        if parts == ["files", "permissions"] and method == "POST":
            os.chmod(mapped(sid, q["path"]), int(q.get("mode") or "644", 8))
            return self.reply(204, None)
        if parts == ["files", "info"] and method == "GET":
            p = mapped(sid, q["path"])
            if not os.path.exists(p):
                return self.tb_error(404, "FILE_NOT_FOUND", "no such file")
            info = fixture("file-info.json")
            info.update({"path": q["path"], "name": os.path.basename(p), "isDir": os.path.isdir(p),
                         "size": os.path.getsize(p)})
            return self.reply(200, info)
        if parts == ["files", "download"] and method == "GET":
            p = mapped(sid, q["path"])
            if not os.path.isfile(p):
                return self.tb_error(404, "FILE_NOT_FOUND", "no such file")
            with open(p, "rb") as f:
                return self.reply(200, raw=f.read(), ctype="application/octet-stream")
        return self.tb_error(404, "NOT_FOUND", "no such toolbox route in the fake")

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

    @staticmethod
    def proc(p):
        r = fixture("process.json")
        r.update({"id": p["id"], "argv": p["argv"], "cwd": p["cwd"], "tag": p["tag"], "kind": "exec",
                  "timeoutMs": p["timeout_ms"], "logs": None, "terminal": None, "code": None, "language": None,
                  "name": None, "shell": None, "shellCommand": None, "sessionId": None,
                  "state": "running" if p["exit"] is None and p["reason"] is None else "terminal",
                  "exitCode": p["exit"], "signal": p["signal"], "reason": p["reason"]})
        return r

    def start(self, s, req):
        sid = s["id"]
        argv = [map_text(sid, a) for a in req.get("argv") or []]
        with LOCK:
            log("commands.log", {"argv": req.get("argv"), "cwd": req.get("cwd"), "tag": req.get("tag"),
                                 "timeoutMs": req.get("timeoutMs")})
        pid = str(uuid.uuid4())
        p = {"id": pid, "argv": req.get("argv") or [], "cwd": req.get("cwd") or "/", "tag": req.get("tag"),
             "timeout_ms": req.get("timeoutMs") or 0, "exit": None, "signal": None, "reason": None,
             "out": b"", "err": b"", "popen": None}
        PROCS[(sid, pid)] = p
        env = dict(os.environ)
        for k, v in (s.get("env") or {}).items():
            env[k] = map_text(sid, v)
        cwd = mapped(sid, p["cwd"])
        os.makedirs(cwd, exist_ok=True)
        try:
            p["popen"] = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        except OSError as e:
            p.update({"exit": 127, "err": str(e).encode(), "reason": "exited"})
        else:
            threading.Thread(target=self.wait_proc, args=(p,), daemon=True).start()
        r = self.proc(p)
        r["state"] = "running" if r["state"] == "running" else "terminal"
        return self.reply(201, r)

    @staticmethod
    def kill(p, reason):
        if p.get("popen") and p["popen"].poll() is None:
            p["reason_wanted"] = reason
            try:
                os.killpg(p["popen"].pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    @staticmethod
    def wait_proc(p):
        timer = None
        if p["timeout_ms"]:
            def late():
                p["reason_wanted"] = "timed_out"
                try:
                    os.killpg(p["popen"].pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            timer = threading.Timer(p["timeout_ms"] / 1000.0, late)
            timer.start()
        out, err = p["popen"].communicate()
        if timer:
            timer.cancel()
        rc = p["popen"].returncode
        if rc < 0:
            p.update({"out": out, "err": err, "signal": signal.Signals(-rc).name,
                      "reason": p.get("reason_wanted") or "signaled", "exit": None})
        else:
            p.update({"out": out, "err": err, "exit": rc, "reason": "exited"})

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_DELETE(self):
        self.handle_any("DELETE")

    def do_PATCH(self):
        self.handle_any("PATCH")


srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
PORT = srv.server_address[1]
with open(os.path.join(STATE, "port.tmp"), "w") as f:
    f.write(str(PORT))
os.rename(os.path.join(STATE, "port.tmp"), os.path.join(STATE, "port"))
srv.serve_forever()
