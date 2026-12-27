#!/usr/bin/env python3
"""A FAKE FOCUS FLOW INBOX GATEWAY for tests/decide-bridge.test.sh: the REST
half of the Inbox cards contract on 127.0.0.1.

    fake_focus_flow.py <state dir>

Writes <state dir>/port once listening. Every request needs
`Authorization: Bearer $FAKE_FF_TOKEN` (anything else is 401); each one to
/gateway/ is one JSON line in <state dir>/requests.log: method, path (with
query) and, for a POST, its body.

  POST   /gateway/inbox/cards                {cards: [...]}, at most 50
         -> {posted: [{source, ref, id, updated}], skipped: [{ref, reason, error?}]}
         A card already answered is skipped `answered`; one that breaks a
         rule is skipped `invalid`, with every rule it breaks in `error`. The
         rules are Focus Flow's own, in its words and its order (problems()
         here, cardProblems there). While <state dir>/strict exists a
         decision also needs 2 options, and a card whose title has "nope" in
         it is refused for the text in <state dir>/strict, so a test can see
         a card refused. Reposting an open card updates it.
  DELETE /gateway/inbox/cards/<source>/<ref>
         -> 200 {withdrawn: true} for an open card; {withdrawn: false} for one
         already answered or withdrawn, or no such card (never a 404).
  GET    /gateway/inbox/answers?source=&cursor=&limit=
         -> {batches: [{id, seq, closed_at, answers}], cursor, has_more}
         The batches are <state dir>/batches.json (a list the test writes,
         each with `seq`), each holding only `source`'s answers; a batch with
         none is left out. No cursor (or ""): no batches, and the latest seq,
         to start from now. ?limit (default 20) pages them.

<state dir>/cards.json holds every card: {"<source>/<ref>": {card..., status}},
status open | answered | withdrawn. A test marks one answered by writing it.
While <state dir>/down exists every request is 503.

    fake_focus_flow.py --check < cards.json

prints, for a JSON list of cards, the list of each one's problems and ends:
what a test compares with Focus Flow's own check.
"""
import json
import os
import re
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = sys.argv[1]
TOKEN = os.environ.get("FAKE_FF_TOKEN", "")


def path(name):
    return os.path.join(STATE, name)


def load(name, default):
    try:
        with open(path(name)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save(name, value):
    tmp = path(name + ".tmp")
    with open(tmp, "w") as f:
        json.dump(value, f)
    os.replace(tmp, path(name))


def within(card, key, most, required=False):
    """A length is JavaScript's: a character past U+FFFF counts as two."""
    if key not in card:
        return not required
    v = card[key]
    return isinstance(v, str) and len(v.encode("utf-16-le")) // 2 <= most and (not required or bool(v.strip()))


def problems(card):
    """Focus Flow's cardProblems (packages/store-types/src/inbox-cards.ts)."""
    if not isinstance(card, dict):
        return ["a card must be an object"]
    out = []

    def say(ok, text):
        if not ok:
            out.append(text)

    say(isinstance(card.get("source"), str) and re.fullmatch(r"[a-z0-9._:-]{1,60}", card["source"]), "source must be 1–60 of a-z 0-9 . _ : -")
    say(within(card, "ref", 300, True), "ref is required, ≤ 300 characters")
    say(card.get("kind") in ("decision", "approval", "action", "fyi"), "kind must be one of decision, approval, action, fyi")
    say(within(card, "title", 200, True), "title is required, ≤ 200 characters")
    for key, most in (("summary", 2000), ("action", 160), ("asker", 80), ("blocks", 200)):
        say(within(card, key, most), f"{key} is ≤ {most} characters")
    for key in ("urgent", "allow_text"):
        say(isinstance(card.get(key, True), bool), f"{key} must be true or false")
    say("due" not in card or (isinstance(card["due"], str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", card["due"])), "due must be YYYY-MM-DD")
    say("link" not in card or (within(card, "link", 1000) and re.fullmatch(r"https://\S+", card["link"])), "link must be an https URL")
    if card.get("kind") != "decision":
        say("options" not in card, "only a decision has options")
        return out
    opts = card.get("options", [])
    rec = card.get("recommended")
    if not isinstance(opts, list) or len(opts) > 9:
        out.append("options must be a list of at most 9")
    elif not opts:
        if card.get("allow_text") is False:
            out.append("a decision with no options is answered in words: allow_text must not be false")
        elif "recommended" in card:
            out.append("recommended must be one of the option ids")
    else:
        ids = []
        for o in opts:
            if not isinstance(o, dict) or not (within(o, "id", 40, True) and within(o, "label", 120, True) and within(o, "detail", 400)):
                out.append("each option needs an id (≤ 40) and a label (≤ 120); detail ≤ 400")
                break
            ids.append(o["id"])
        say(len(set(ids)) == len(opts), "option ids must differ")
        say("recommended" not in card or rec in ids, "recommended must be one of the option ids")
    return out


def invalid(card):
    out = problems(card)
    if not out and os.path.exists(path("strict")):
        if card["kind"] == "decision" and len(card.get("options", [])) < 2:
            out.append("a decision needs 2 options")
        if "nope" in card["title"]:
            with open(path("strict")) as f:
                out.append(f.read().strip() or "nope")
    return "; ".join(out)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self, method):
        body = None
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            raw = self.rfile.read(n)
            try:
                body = json.loads(raw)
            except ValueError:
                body = raw.decode(errors="replace")
        # only the gateway's own routes: a stray probe of the port is not a call
        if self.path.startswith("/gateway/"):
            with open(path("requests.log"), "a") as f:
                f.write(json.dumps({"method": method, "path": self.path, "body": body}) + "\n")
        if os.path.exists(path("down")):
            return self.reply(503, {"error": "down", "code": "STORE_UNAVAILABLE"})
        if self.headers.get("Authorization") != f"Bearer {TOKEN}":
            return self.reply(401, {"error": "unauthorized"})
        url = urllib.parse.urlsplit(self.path)
        parts = [urllib.parse.unquote(p) for p in url.path.split("/") if p]
        q = urllib.parse.parse_qs(url.query, keep_blank_values=True)
        cards = load("cards.json", {})
        if method == "POST" and parts == ["gateway", "inbox", "cards"]:
            items = body.get("cards") if isinstance(body, dict) else None
            if not isinstance(items, list) or not 1 <= len(items) <= 50:
                return self.reply(400, {"error": "cards must be 1-50", "code": "SCHEMA_VIOLATION"})
            posted, skipped = [], []
            for c in items:
                why = invalid(c) if isinstance(c, dict) else "not an object"
                ref = c.get("ref") if isinstance(c, dict) else None
                if why:
                    skipped.append({"ref": ref, "reason": "invalid", "error": why})
                    continue
                key = f"{c['source']}/{ref}"
                old = cards.get(key)
                if old and old.get("status") == "answered":
                    skipped.append({"ref": ref, "reason": "answered"})
                    continue
                cards[key] = dict(c, status="open", id=(old or {}).get("id") or f"ib_{len(cards) + 1}")
                posted.append({"source": c["source"], "ref": ref, "id": cards[key]["id"], "updated": bool(old)})
            save("cards.json", cards)
            return self.reply(200, {"posted": posted, "skipped": skipped})
        if method == "DELETE" and len(parts) == 5 and parts[:3] == ["gateway", "inbox", "cards"]:
            key = f"{parts[3]}/{parts[4]}"
            if cards.get(key, {}).get("status") != "open":
                return self.reply(200, {"withdrawn": False})
            cards[key]["status"] = "withdrawn"
            save("cards.json", cards)
            return self.reply(200, {"withdrawn": True})
        if method == "GET" and parts == ["gateway", "inbox", "answers"]:
            source = (q.get("source") or [""])[0]
            cursor = (q.get("cursor") or [""])[0]
            limit = int((q.get("limit") or ["20"])[0])
            batches = load("batches.json", [])
            latest = max([b["seq"] for b in batches], default=0)
            if cursor == "":
                return self.reply(200, {"batches": [], "cursor": str(latest), "has_more": False})
            after = [
                dict(b, answers=[a for a in b.get("answers", []) if a.get("source") == source])
                for b in sorted(batches, key=lambda b: b["seq"])
                if b["seq"] > int(cursor)
            ]
            mine = [b for b in after if b["answers"]]
            page = mine[:limit]
            more = len(mine) > limit
            # a full page stops at its last batch; otherwise every batch
            # after the cursor was read, kept or left out
            reached = page[-1]["seq"] if more else (after[-1]["seq"] if after else int(cursor))
            return self.reply(200, {"batches": page, "cursor": str(reached), "has_more": more})
        return self.reply(404, {"error": "no such route"})

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_DELETE(self):
        self.handle_any("DELETE")


def main():
    srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(path("port.tmp"), "w") as f:
        f.write(str(srv.server_address[1]))
    os.replace(path("port.tmp"), path("port"))
    srv.serve_forever()


if __name__ == "__main__":
    if STATE == "--check":
        json.dump([problems(c) for c in json.load(sys.stdin)], sys.stdout, ensure_ascii=False)
    else:
        main()
