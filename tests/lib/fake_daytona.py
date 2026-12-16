#!/usr/bin/env python3
"""A FAKE DAYTONA (daytona.io) for the tests (tests/sandbox-daytona*.test.sh): the
platform API (`/sandbox...`, `/snapshots...`, `/api-keys/current`) and each sandbox's toolbox API (`/toolbox/<id>/...`) on
127.0.0.1, answering with the documented example bodies in
tests/fixtures/daytona/ (from https://www.daytona.io/docs/openapi.json; the
toolbox ones derived from the schemas in
https://www.daytona.io/docs/toolbox-openapi.json, which has no examples) filled
in with this sandbox's values.

    fake_daytona.py <state dir>

Writes <state dir>/port once listening. Every request is one JSON line in
<state dir>/requests.log: method, path (with query) and whether it carried
`Authorization: Bearer $FAKE_DAYTONA_KEY` (anything else is answered 401) and
any X-Daytona-Organization-ID header. A create's body is kept in
<state dir>/create-<id>.json. Each SSH access minted
(`POST /sandbox/<id>/ssh-access?expiresInMinutes=N`) is one JSON line in
<state dir>/access-tokens.log: the sandbox, the expiry asked for and the token.
The sshCommand names a gateway at 127.0.0.1:2222; nothing listens there (the
tests' ssh is a stand-in).

A sandbox moves one step per read: creating -> started, stopping -> stopped,
starting -> started. One created while <state dir>/slow-create exists stays
`creating` for the seconds that file names, however often it is read: a
first boot from a snapshot its runner has yet to pull. Its name is unique: a
second create of it is 409. A
stop of a sandbox already stopped (or archived) is 400 "Sandbox is not in a
stoppable state", as daytona.io answers. POST /sandbox/<id>/last-activity
(201) sets its `lastActivityAt` to now; POST /sandbox/<id>/ttl/<minutes> sets
its `autoDestroyAt` that far from now (0 removes it).
DELETE removes it at once. While <state dir>/slow-delete exists, it is
soft-deleted instead, as daytona.io's DELETE does: `pending`, `desiredState`
`destroyed`, its state unchanged (or `destroying`, when that file says so),
and still listed; a stop, start or DELETE of it then is 409 "Sandbox state
change in progress". It goes once that file is removed.

A sandbox's files live under <state dir>/sb/<id>/root/. A session command runs
on this host with `sh -c`, its text and the sandbox's environment values with
every `/cel` path mapped into that root; each is one JSON line in
<state dir>/commands.log (session, command as sent). Deleting a session kills
what it runs.
An upload (`POST /files/upload-v2`) over an existing file whose sandbox path
is a line of <state dir>/busy is refused 400 "open <path>: text file busy",
as Linux refuses to write a running program.

Faults, read from <state dir>/faults.json on each request:
    {"GET /sandbox/": {"status": 503, "times": 2}, "POST /process/session/": {"hang": 30}}
a key matches a request whose "METHOD path" starts with it (the toolbox
prefix /toolbox/<id> removed); `times` counts down (absent: forever).
A toolbox download's key also names its `path` (`GET /files/download?path=/cel/state/session.json`), so a fault can name one file.
Seeding a sandbox nobody recorded: POST /_fake/seed with its labels.
Every create body is one JSON line in
<state dir>/sandbox-posts.log.

The audit log (GET /audit/organizations/<org>, read-only; the org is the
sandboxes' organizationId, any other is 404) answers `PaginatedAuditLogs`
(tests/fixtures/daytona/audit-logs.json), its entries `AuditLog`s filtered
by the query's targetId[eq], action[eq] and createdAt[gte]. A start through
the API (POST /sandbox/<id>/start with the key) is entered as daytona.io
enters it: the key's user (actorId, actorEmail) AND the key
(actorApiKeyPrefix, actorApiKeySuffix), a client userAgent. POST
/_fake/start {"id": <sandbox>, "by": "dashboard"|"none"} starts a sandbox
as its owner does at the dashboard: started at once, entered as a user
(actorId, actorEmail, a browser userAgent) with no API key (actorApiKeyPrefix,
actorApiKeySuffix and actorPartner null, as daytona.io answers) - or, for
"none", not entered at all.

Snapshots (tests/sandbox-daytona-image.test.sh): POST /snapshots with a JSON
`name` and `buildInfo.dockerfileContent` (kept in <state dir>/snapshot-<id>.json)
answers the snapshot, `pending`; a name already taken is 409. GET
/snapshots/<id or name> reads it, and each read moves it one step, pending ->
building -> active. A build started while <state dir>/build-fail exists ends
`build_failed` with that file's text as its `errorReason`; one started while
<state dir>/build-end exists ends in the state that file names; one stays
`building` while <state dir>/build-hang exists. POST /snapshots/<id>/activate
moves an `inactive` one to `pending`. While <state dir>/no-snapshot-scope
exists, creating or activating a snapshot answers 403, as for a key without
write:snapshots.
"""
import http.server
import json
import os
import random
import re
import signal
import string
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid

STATE = sys.argv[1]
FIX = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixtures", "daytona")
KEY = os.environ.get("FAKE_DAYTONA_KEY", "")
ORG = "org-" + uuid.uuid4().hex[:12]
SSH_PORT = 2222
LOCK = threading.Lock()
BOXES = {}  # id -> sandbox dict
READY = {}  # id -> when a slow create leaves `creating` (time.time())
SESSIONS = {}  # (sandbox id, session id) -> {cmd id -> command dict}
SNAPS = {}  # id -> snapshot dict
AUDIT = []  # AuditLog entries, oldest first
OWNER = {"actorId": "user-" + uuid.uuid4().hex[:8], "actorEmail": "owner@example.com"}
# Where a /cel path starts: not inside a word, a path or a URL.
CEL = re.compile(r"(?<![A-Za-z0-9_./:-])/cel(?=/|'|\"|\s|:|$)")


def fixture(name):
    with open(os.path.join(FIX, name)) as f:
        return json.load(f)


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime())


def exists(name):
    return os.path.exists(os.path.join(STATE, name))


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


def new_sandbox(body):
    sid = str(uuid.uuid4())
    s = fixture("sandbox.json")
    for k in ("nodes", "headSandboxId", "nodeRank", "linkedSandboxId", "warmPoolId", "spotEvictedAt",
              "queueTimedOutAt", "outboundProxyUrl", "otelEndpointOverride", "errorReason",
              "networkPolicyError", "backupCreatedAt", "autoDestroyAt"):
        s.pop(k, None)
    s.update({
        "id": sid,
        "organizationId": ORG,
        "name": body.get("name") or sid,
        "labels": body.get("labels") or {},
        "state": "creating",
        "desiredState": "started",
        "snapshot": body.get("snapshot") or "daytonaio/sandbox:0.4.3",
        "cpu": 2, "memory": 4, "disk": 10, "gpu": 0,
        "env": body.get("env") or {},
        "networkBlockAll": False,
        "networkAllowList": None,
        "domainAllowList": None,
        "autoStopInterval": body.get("autoStopInterval", 15),
        "autoArchiveInterval": body.get("autoArchiveInterval", 10080),
        "autoDeleteInterval": body.get("autoDeleteInterval", -1),
        "target": body.get("target") or "us",
        "sandboxClass": "container",
        "toolboxProxyUrl": "http://127.0.0.1:%d/toolbox" % PORT,
        "createdAt": os.environ.get("FAKE_DAYTONA_CREATED_AT") or now_iso(),
        "updatedAt": now_iso(),
        "lastActivityAt": now_iso(),
    })
    if body.get("ttlMinutes"):
        s["autoDestroyAt"] = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() + 60 * body["ttlMinutes"]))
    os.makedirs(root_of(sid), exist_ok=True)
    BOXES[sid] = s
    if exists("slow-create"):
        with open(os.path.join(STATE, "slow-create")) as f:
            READY[sid] = time.time() + float(f.read().strip() or 0)
    return s


def find_box(key):
    return BOXES.get(key) or next((b for b in BOXES.values() if b["name"] == key), None)


def advance(s):
    step = {"creating": "started", "starting": "started", "stopping": "stopped"}
    if s.get("pending") or (s["state"] == "creating" and time.time() < READY.get(s["id"], 0)):
        return
    if s["state"] in step:
        s["state"] = step[s["state"]]
        s["updatedAt"] = now_iso()


def public(s):
    return dict(s)


def listed(s):
    # Never returned on list responses (the schema says so).
    return {k: v for k, v in s.items() if k not in ("outboundProxyUrl", "otelEndpointOverride", "env")}


def audit(s, action, key):
    """One AuditLog entry, as daytona.io writes it: from the documented
    example, with this action's values."""
    e = dict(fixture("audit-logs.json")["items"][0])
    e.update(OWNER)
    e.update({"id": str(uuid.uuid4()), "organizationId": ORG, "action": action,
              "targetType": "sandbox", "targetId": s["id"], "statusCode": 200,
              "errorMessage": None, "ipAddress": "203.0.113.7", "source": "api",
              "metadata": {}, "createdAt": now_iso()})
    if key:
        e.update({"actorApiKeyPrefix": KEY[:6], "actorApiKeySuffix": KEY[-4:], "userAgent": "curl/8.5.0"})
    else:
        e.update({"userAgent": "Mozilla/5.0 (X11; Linux x86_64) Firefox/140.0", "source": "dashboard"})
        # The live API answers null for these on a keyless entry, not absent.
        for k in ("actorApiKeyPrefix", "actorApiKeySuffix", "actorPartner"):
            e[k] = None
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

    def error(self, code, msg):
        e = fixture("error.json")
        e.update({"path": self.path, "timestamp": now_iso(), "statusCode": code,
                  "error": http.HTTPStatus(code).phrase, "message": msg})
        self.reply(code, e)

    def tb_error(self, code, ecode, msg):
        e = fixture("toolbox-error.json")
        e.update({"code": ecode, "message": msg, "method": self.command, "path": self.path,
                  "statusCode": code, "timestamp": now_iso(), "source": "FAKE_DAYTONA"})
        self.reply(code, e)

    def body(self):
        n = int(self.headers.get("content-length") or 0)
        return self.rfile.read(n) if n else b""

    def handle_any(self, method):
        u = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True))
        raw = self.body()
        auth = self.headers.get("authorization") == "Bearer " + KEY and KEY != ""
        rec = {"method": method, "path": self.path, "auth": auth}
        if self.headers.get("x-daytona-organization-id"):
            rec["org_header"] = True
        with LOCK:
            with open(os.path.join(STATE, "requests.log"), "a") as f:
                f.write(json.dumps(rec) + "\n")
        parts = [p for p in u.path.split("/") if p]
        if parts[:2] == ["_fake", "seed"]:
            s = new_sandbox({"labels": json.loads(raw or b"{}").get("labels", {})})
            s["state"] = "started"
            return self.reply(200, public(s))
        if parts[:2] == ["_fake", "start"]:
            b = json.loads(raw or b"{}")
            s = find_box(b.get("id", ""))
            if s is None:
                return self.error(404, "no such sandbox")
            with LOCK:
                s.update({"state": "started", "desiredState": "started", "updatedAt": now_iso()})
                if b.get("by", "dashboard") != "none":
                    audit(s, "start", key=False)
            return self.reply(200, public(s))
        if not auth:
            return self.error(401, "Unauthorized")
        sid = None
        if parts and parts[0] == "toolbox":
            sid, parts = parts[1], parts[2:]
        key = method + " /" + "/".join(parts)
        if parts == ["files", "download"] and "path" in q:
            key += "?path=" + q["path"]
        f = faults_for(key)
        if f:
            if "hang" in f:
                time.sleep(f["hang"])
            if "status" in f:
                if sid is not None:
                    return self.tb_error(f["status"], "OVERLOADED", "the fake is overloaded (injected)")
                return self.error(f["status"], "the fake is overloaded (injected)")
        if sid is not None:
            return self.toolbox(method, sid, parts, q, raw)
        return self.platform(method, parts, q, raw)

    def platform(self, method, parts, q, raw):
        if parts == ["api-keys", "current"] and method == "GET":
            k = fixture("api-key.json")
            k.update({"organizationId": ORG, "name": "fake", "value": "dtn_****************fake",
                      "permissions": ["write:sandboxes", "delete:sandboxes", "write:snapshots"]})
            return self.reply(200, k)
        if len(parts) == 3 and parts[0] == "audit" and parts[1] == "organizations" and method == "GET":
            if parts[2] != ORG:
                return self.error(404, "Organization not found")
            want = {k: q.get(k + "[eq]") for k in ("targetId", "action")}
            since = q.get("createdAt[gte]")
            with LOCK:
                items = [e for e in AUDIT
                         if all(v is None or e.get(k) == v for k, v in want.items())
                         and (since is None or e["createdAt"][:19] >= since[:19])]
            page = fixture("audit-logs.json")
            page.update({"items": items[::-1], "total": len(items), "page": 1, "totalPages": 1})
            page.pop("nextToken", None)
            return self.reply(200, page)
        if parts and parts[0] == "snapshots":
            return self.snapshots(method, parts, q, raw)
        if parts == ["sandbox"] and method == "POST":
            body = json.loads(raw)
            with LOCK:
                with open(os.path.join(STATE, "sandbox-posts.log"), "a") as f:
                    f.write(json.dumps(body) + "\n")
            with LOCK:
                if body.get("name") and any(b["name"] == body["name"] for b in BOXES.values()):
                    return self.error(409, "Sandbox with name %s already exists" % body["name"])
                s = new_sandbox(body)
                with open(os.path.join(STATE, "create-%s.json" % s["id"]), "w") as f:
                    json.dump(body, f)
            return self.reply(200, public(s))
        with LOCK:
            # A soft-deleted sandbox goes once slow-delete is removed.
            if not exists("slow-delete"):
                for k in [k for k, b in BOXES.items() if b.get("desiredState") == "destroyed"]:
                    BOXES.pop(k, None)
        if parts == ["sandbox"] and method == "GET":
            page = fixture("list.json")
            page.update({"items": [listed(s) for s in BOXES.values()
                                   if s["state"] != "error" or q.get("includeErroredDeleted") == "true"],
                         "nextCursor": None})
            return self.reply(200, page)
        if len(parts) >= 2 and parts[0] == "sandbox":
            s = find_box(urllib.parse.unquote(parts[1]))
            if s is None:
                return self.error(404, "Sandbox with ID or name %s not found" % parts[1])
            if len(parts) == 2 and method == "GET":
                with LOCK:
                    advance(s)
                return self.reply(200, public(s))
            busy = s.get("pending") and method != "GET"
            if busy and (len(parts) == 2 or parts[2:] in (["stop"], ["start"])):
                return self.error(409, "Sandbox state change in progress")
            if len(parts) == 2 and method == "DELETE":
                with LOCK:
                    if exists("slow-delete"):
                        with open(os.path.join(STATE, "slow-delete")) as f:
                            word = f.read().strip()
                        s.update({"pending": True, "desiredState": "destroyed", "updatedAt": now_iso()})
                        if word:
                            s["state"] = word
                        return self.reply(200, public(s))
                    BOXES.pop(s["id"], None)
                s = dict(s, state="destroying", desiredState="destroyed")
                return self.reply(200, public(s))
            if len(parts) == 3 and method == "POST" and parts[2] == "ssh-access":
                tok = "".join(random.choice(string.ascii_letters + string.digits) for _ in range(32))
                a = fixture("ssh-access.json")
                mins = float(q.get("expiresInMinutes") or 60)
                a.update({"id": str(uuid.uuid4()), "sandboxId": s["id"], "token": tok,
                          "createdAt": now_iso(), "updatedAt": now_iso(),
                          "expiresAt": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() + 60 * mins)),
                          "sshCommand": "ssh -p %d %s@127.0.0.1" % (SSH_PORT, tok)})
                with LOCK:
                    with open(os.path.join(STATE, "access-tokens.log"), "a") as f:
                        f.write(json.dumps({"sandbox": s["id"], "expiresInMinutes": q.get("expiresInMinutes"), "token": tok}) + "\n")
                return self.reply(200, a)
            if len(parts) == 3 and method == "POST" and parts[2] == "last-activity":
                with LOCK:
                    s["lastActivityAt"] = now_iso()
                return self.reply(201, None)
            if len(parts) == 4 and method == "POST" and parts[2] == "ttl":
                mins = float(parts[3])
                with LOCK:
                    if mins > 0:
                        s["autoDestroyAt"] = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() + 60 * mins))
                    else:
                        s.pop("autoDestroyAt", None)
                return self.reply(201, public(s))
            if len(parts) == 3 and method == "POST" and parts[2] == "stop" and s["state"] in ("stopped", "archived"):
                return self.error(400, "Sandbox is not in a stoppable state")
            if len(parts) == 3 and method == "POST" and parts[2] in ("stop", "start"):
                with LOCK:
                    if parts[2] == "stop":
                        s.update({"state": "stopping", "desiredState": "stopped", "updatedAt": now_iso()})
                    else:
                        s.update({"state": "starting", "desiredState": "started", "updatedAt": now_iso()})
                        audit(s, "start", key=True)
                return self.reply(200, public(s))
        return self.error(404, "Cannot %s /%s" % (method, "/".join(parts)))

    def snapshots(self, method, parts, q, raw):
        if parts == ["snapshots"] and method == "GET":
            page = fixture("snapshots.json")
            items = [self.shown(i) for i in SNAPS.values()]
            page.update({"items": items, "total": len(items), "page": 1, "totalPages": 1})
            return self.reply(200, page)
        if parts == ["snapshots"] and method == "POST":
            if exists("no-snapshot-scope"):
                return self.error(403, "Forbidden resource")
            body = json.loads(raw)
            name = body.get("name")
            df = (body.get("buildInfo") or {}).get("dockerfileContent")
            if not name or not df:
                return self.error(400, "the fake builds only a named buildInfo.dockerfileContent")
            with LOCK:
                if any(i["name"] == name for i in SNAPS.values()):
                    return self.error(409, 'Snapshot with name "%s" already exists for this organization' % name)
                iid = str(uuid.uuid4())
                img = fixture("snapshot.json")
                img.update({
                    "id": iid, "organizationId": ORG, "general": False, "name": name, "imageName": None,
                    "state": "pending", "errorReason": None, "size": None, "entrypoint": ["sleep", "infinity"],
                    "cpu": body.get("cpu") or 1, "mem": body.get("memory") or 1, "disk": body.get("disk") or 3,
                    "gpu": 0, "createdAt": now_iso(), "updatedAt": now_iso(), "lastUsedAt": None,
                    "regionIds": [body.get("regionId") or "us"], "sourceSandboxId": None,
                    "sandboxClass": body.get("sandboxClass") or "linux-vm",
                    "fail": open(os.path.join(STATE, "build-fail")).read().strip() if exists("build-fail") else None,
                    "end": open(os.path.join(STATE, "build-end")).read().strip() if exists("build-end") else "active",
                })
                img.pop("gpuType", None)
                img.pop("initialRunnerId", None)
                SNAPS[iid] = img
                with open(os.path.join(STATE, "snapshot-%s.json" % iid), "w") as f:
                    json.dump(body, f)
            return self.reply(200, self.shown(img))
        if len(parts) == 3 and parts[2] == "activate" and method == "POST":
            if exists("no-snapshot-scope"):
                return self.error(403, "Forbidden resource")
            img = SNAPS.get(parts[1])
            if img is None:
                return self.error(404, "Snapshot not found")
            if img["state"] != "inactive":
                return self.error(400, "Snapshot is already active, not in inactive state, or has associated snapshot runners")
            img.update({"state": "pending", "end": "active", "fail": None})
            return self.reply(200, self.shown(img))
        if len(parts) == 2 and method == "GET":
            key = urllib.parse.unquote(parts[1])
            img = SNAPS.get(key) or next((i for i in SNAPS.values() if i["name"] == key), None)
            if img is None:
                return self.error(404, "Snapshot %s not found" % key)
            hang = exists("build-hang")
            with LOCK:
                if img["state"] == "pending":
                    img["state"] = "building"
                elif img["state"] == "building" and not hang:
                    img.update({"state": "build_failed", "errorReason": img["fail"]} if img["fail"] else
                               {"state": img["end"], "size": 1.1})
                img["updatedAt"] = now_iso()
            return self.reply(200, self.shown(img))
        return self.error(404, "Cannot %s /%s" % (method, "/".join(parts)))

    @staticmethod
    def shown(img):
        return {k: v for k, v in img.items() if k not in ("fail", "end")}

    def toolbox(self, method, sid, parts, q, raw):
        s = BOXES.get(sid)
        if s is None or s["state"] != "started":
            return self.tb_error(404, "SANDBOX_NOT_FOUND", "sandbox not running")
        if parts == ["process", "session"] and method == "POST":
            name = json.loads(raw).get("sessionId")
            with LOCK:
                if (sid, name) in SESSIONS:
                    return self.tb_error(409, "SESSION_ALREADY_EXISTS", "session already exists")
                SESSIONS[(sid, name)] = {}
            return self.reply(201, None)
        if len(parts) >= 3 and parts[:2] == ["process", "session"]:
            sess = SESSIONS.get((sid, parts[2]))
            if sess is None:
                return self.tb_error(404, "SESSION_NOT_FOUND", "session not found")
            if len(parts) == 3 and method == "DELETE":
                with LOCK:
                    SESSIONS.pop((sid, parts[2]), None)
                for c in sess.values():
                    if c.get("popen") and c["popen"].poll() is None:
                        os.killpg(c["popen"].pid, signal.SIGKILL)
                return self.reply(204, None)
            if len(parts) == 4 and parts[3] == "exec" and method == "POST":
                req = json.loads(raw)
                return self.start(s, parts[2], sess, req)
            if len(parts) >= 5 and parts[3] == "command":
                c = sess.get(parts[4])
                if c is None:
                    return self.tb_error(404, "COMMAND_NOT_FOUND", "command not found")
                if len(parts) == 5:
                    rec = fixture("command.json")
                    rec.update({"id": c["id"], "command": c["command"]})
                    if c["exit"] is None:
                        rec.pop("exitCode", None)
                    else:
                        rec["exitCode"] = c["exit"]
                    return self.reply(200, rec)
                if parts[5] == "logs":
                    out, err = c["out"], c["err"]
                    if self.headers.get("x-daytona-sdk-version"):
                        page = fixture("logs.json")
                        page.update({"output": (out + err).decode(errors="replace"),
                                     "stdout": out.decode(errors="replace"), "stderr": err.decode(errors="replace")})
                        return self.reply(200, page)
                    return self.reply(200, raw=out + err, ctype="text/plain")
        if parts == ["files", "folder"] and method == "POST":
            if "mode" not in q:
                return self.tb_error(400, "BAD_REQUEST", "mode is required")
            os.makedirs(mapped(sid, q["path"]), exist_ok=True)
            return self.reply(201, None)
        if parts == ["files", "upload-v2"] and method == "POST":
            data = self.multipart_file(raw)
            if data is None:
                return self.tb_error(400, "BAD_REQUEST", "missing file part")
            dst = mapped(sid, q["path"])
            busy = open(os.path.join(STATE, "busy")).read().split() if exists("busy") else []
            if q["path"] in busy and os.path.exists(dst):
                return self.tb_error(400, "BAD_REQUEST", "open %s: text file busy" % q["path"])
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(dst, "wb") as f:
                f.write(data)
            up = fixture("uploaded-file.json")
            up.update({"name": os.path.basename(dst), "path": q["path"], "type": "file"})
            return self.reply(200, up)
        if parts == ["files", "permissions"] and method == "POST":
            os.chmod(mapped(sid, q["path"]), int(q.get("mode") or "644", 8))
            return self.reply(200, None)
        if parts == ["files", "info"] and method == "GET":
            p = mapped(sid, q["path"])
            if not os.path.exists(p):
                return self.tb_error(404, "FILE_NOT_FOUND", "no such file")
            info = fixture("fileinfo.json")
            info.update({"path": q["path"], "name": os.path.basename(p), "isDir": os.path.isdir(p), "size": os.path.getsize(p)})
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

    def start(self, s, session, sess, req):
        sid = s["id"]
        cmd = req.get("command") or ""
        with LOCK:
            with open(os.path.join(STATE, "commands.log"), "a") as f:
                f.write(json.dumps({"session": session, "command": cmd, "runAsync": req.get("runAsync")}) + "\n")
        cid = str(uuid.uuid4())
        c = {"id": cid, "command": cmd, "exit": None, "out": b"", "err": b"", "popen": None}
        sess[cid] = c
        env = dict(os.environ)
        for k, v in (s.get("env") or {}).items():
            env[k] = map_text(sid, v)
        try:
            c["popen"] = subprocess.Popen(["sh", "-c", map_text(sid, cmd)], cwd=root_of(sid), env=env,
                                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                          stderr=subprocess.PIPE, start_new_session=True)
        except OSError as e:
            c.update({"exit": 127, "err": str(e).encode()})
        else:
            threading.Thread(target=self.wait_proc, args=(c,), daemon=True).start()
        if not req.get("runAsync"):
            while c["exit"] is None:
                time.sleep(0.05)
            r = fixture("session-exec.json")
            r.update({"cmdId": cid, "exitCode": c["exit"], "output": (c["out"] + c["err"]).decode(errors="replace"),
                      "stdout": c["out"].decode(errors="replace"), "stderr": c["err"].decode(errors="replace")})
            return self.reply(200, r)
        return self.reply(202, {"cmdId": cid})

    @staticmethod
    def wait_proc(c):
        out, err = c["popen"].communicate()
        c.update({"out": out, "err": err, "exit": c["popen"].returncode})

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
