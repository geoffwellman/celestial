#!/usr/bin/env python3
"""When each skill was last read, and what the learned list costs.

  reads.py scan             read the agents' session logs (omp, Claude, Pi) from where the
                            last scan stopped, and keep each skill's last read in
                            $SK_HOME/reads.json
  reads.py audit            from `cel skills list --json` on stdin: the learned skills nobody
                            has read for --days, what the learned list costs each agent in
                            prompt tokens, and the trash with what was read since

A READ is a tool call of an agent's, in its session log, that reads a skill's SKILL.md
(`.../<name>/SKILL.md`, or `skill://<name>`), or calls Claude's Skill tool with the name.
Nothing else counts: a skill that was only written, listed or mentioned was not read.

The logs are read where they are; the roots are CEL_SKILLS_LOG_ROOTS (colon separated), else
~/.omp/agent/sessions, ~/.claude/projects and ~/.pi/agent/sessions. A log is read once: the
scan keeps each file's size, time and the place it reached, so the next scan reads what was added.
"""
import argparse
import datetime
import json
import os
import re
import sys

NAME = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
PATH_READ = re.compile(r"(?:^|/)([^/]+)/SKILL\.md$")
URI_READ = re.compile(r"^skill://([^/#?:]+)")
TOOLS = {"read", "skill", "view"}
TOKEN_CHARS = 4  # one token is about four characters of English


def home():
    return os.environ["SK_HOME"]


def now_ts():
    fixed = os.environ.get("CEL_SKILLS_NOW")
    return float(fixed) if fixed else datetime.datetime.now(datetime.timezone.utc).timestamp()


def iso(ts):
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(s):
    if not isinstance(s, str):
        return None
    try:
        return datetime.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def entry_ts(entry):
    """The time of a log entry, in seconds, or None."""
    for v in (entry.get("timestamp"), (entry.get("message") or {}).get("timestamp") if isinstance(entry.get("message"), dict) else None):
        if isinstance(v, (int, float)) and v > 0:
            return v / 1000.0 if v > 1e11 else float(v)
        t = parse_iso(v)
        if t is not None:
            return t
    return None


def roots():
    env = os.environ.get("CEL_SKILLS_LOG_ROOTS")
    if env is not None:
        return [r for r in env.split(":") if r]
    h = os.path.expanduser("~")
    return [os.path.join(h, ".omp/agent/sessions"), os.path.join(h, ".claude/projects"), os.path.join(h, ".pi/agent/sessions")]


def runtime_of(path):
    for key, name in ((".omp", "omp"), (".claude", "claude"), (".pi", "pi")):
        if "/%s/" % key in path:
            return name
    return "other"


def calls(node):
    """Every tool call in a log entry."""
    if isinstance(node, dict):
        if node.get("type") in ("toolCall", "tool_use", "tool-call") and isinstance(node.get("name"), str):
            yield node
        for v in node.values():
            if isinstance(v, (dict, list)):
                yield from calls(v)
    elif isinstance(node, list):
        for v in node:
            yield from calls(v)


def read_names(call):
    tool = call["name"].lower()
    if tool not in TOOLS:
        return
    args = call.get("arguments", call.get("input"))
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except ValueError:
            return
    if not isinstance(args, dict):
        return
    for key, v in args.items():
        if not isinstance(v, str):
            continue
        if tool == "skill" and key in ("skill", "name"):
            yield v.rsplit(":", 1)[-1].strip()
            continue
        m = PATH_READ.search(v) or URI_READ.match(v)
        if m:
            yield m.group(1)


def load(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            v = json.load(f)
        return v if isinstance(v, dict) else default
    except (OSError, ValueError):
        return default


def save(path, data):
    tmp = "%s.%d.tmp" % (path, os.getpid())
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, path)


def ledger_path():
    return os.path.join(home(), "reads.json")


def scan_file(path, state, skills, runtime):
    """Read what was added to one log. Returns the entry for it."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    was = state.get(path)
    offset = 0
    first = None
    if isinstance(was, dict):
        first = was.get("first")
        if was.get("size") == st.st_size and was.get("mtime") == st.st_mtime_ns:
            return was
        # a log only grows; one that got smaller was written again, and is read again
        offset = was.get("offset", 0) if st.st_size >= was.get("size", 0) else 0
    reached = offset
    try:
        with open(path, "rb") as f:
            f.seek(offset)
            for line in f:
                if not line.endswith(b"\n"):
                    break  # a line still being written
                reached += len(line)
                if first is None:
                    try:
                        first = entry_ts(json.loads(line))
                    except ValueError:
                        pass
                if b"SKILL.md" not in line and b'"Skill"' not in line and b'"skill"' not in line and b"skill://" not in line:
                    continue
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(entry, dict):
                    continue
                at = entry_ts(entry) or st.st_mtime
                for call in calls(entry):
                    for name in read_names(call):
                        if not NAME.match(name):
                            continue
                        cur = skills.get(name)
                        if not cur or at > cur["at"]:
                            skills[name] = {"at": at, "by": runtime}
    except OSError:
        return was
    return {"size": st.st_size, "mtime": st.st_mtime_ns, "offset": reached, "first": first if first is not None else st.st_mtime}


def scan():
    ledger = load(ledger_path(), {})
    files = ledger.get("files") if isinstance(ledger.get("files"), dict) else {}
    skills = {}
    for name, e in (ledger.get("skills") or {}).items():
        t = parse_iso(e.get("last")) if isinstance(e, dict) else None
        if t is not None:
            skills[name] = {"at": t, "by": e.get("by", "other")}
    found = 0
    for root in roots():
        for dp, _dn, fns in os.walk(root):
            for fn in fns:
                if not fn.endswith(".jsonl"):
                    continue
                p = os.path.join(dp, fn)
                got = scan_file(p, files, skills, runtime_of(p))
                if got:
                    files[p] = got
                    found += 1
    # a log that is gone stays out of the state (its reads stay in the ledger)
    for p in [p for p in files if not os.path.exists(p)]:
        del files[p]
    firsts = [e["first"] for e in files.values() if isinstance(e, dict) and isinstance(e.get("first"), (int, float))]
    prior = parse_iso(ledger.get("since"))
    since = min(firsts + ([prior] if prior is not None else [])) if (firsts or prior is not None) else None
    out = {"v": 1, "scanned_at": iso(now_ts()), "since": iso(since) if since is not None else None, "logs": found,
           "skills": {n: {"last": iso(e["at"]), "by": e["by"]} for n, e in sorted(skills.items())}, "files": files}
    save(ledger_path(), out)
    return out


def tokens_of(row):
    return -(-(len(row.get("name", "")) + len(row.get("description", ""))) // TOKEN_CHARS)


def audit(rows, days):
    now = now_ts()
    ledger = load(ledger_path(), {})
    seen = ledger.get("skills") if isinstance(ledger.get("skills"), dict) else {}
    kept = load(os.path.join(home(), "audit-state.json"), {}).get("kept", {})
    kept = kept if isinstance(kept, dict) else {}
    cut = now - days * 86400
    learned = [r for r in rows if r.get("kind") in ("learned", "workspace") and r.get("scope") != "off"]
    unread = []
    for r in learned:
        last = (seen.get(r["name"]) or {}).get("last")
        created = (r.get("learned") or {}).get("created")
        marks = [parse_iso(x) for x in (last, created, kept.get(r["name"])) if x]
        marks = [m for m in marks if m is not None]
        # a skill with no date at all is not called unread: nothing says how old it is
        if marks and max(marks) < cut:
            unread.append({"name": r["name"], "scope": r["scope"], "path": r["path"], "last_read": last,
                           "created": created, "description": r.get("description", ""), "tokens": tokens_of(r)})
    paths = {u["path"] for u in unread}

    def total(rs):
        return {"count": len(rs), "tokens": sum(tokens_of(r) for r in rs)}

    box = [r for r in learned if r["scope"] == "box"]
    per_ws = {}
    for r in learned:
        for w in r.get("workspaces") or []:
            per_ws.setdefault(w, []).append(r)
    cost = {
        "per_token_chars": TOKEN_CHARS,
        "box": {"now": total(box), "after": total([r for r in box if r["path"] not in paths])},
        "workspaces": {w: {"now": total(v), "after": total([r for r in v if r["path"] not in paths])} for w, v in sorted(per_ws.items())},
    }
    # the dearest agent carries the box's skills and its own workspace's
    worst = max([cost["box"]["now"]["tokens"] + v["now"]["tokens"] for v in cost["workspaces"].values()] + [cost["box"]["now"]["tokens"]])
    worst_after = max([cost["box"]["after"]["tokens"] + v["after"]["tokens"] for v in cost["workspaces"].values()] + [cost["box"]["after"]["tokens"]])
    cost["agent"] = {"now": worst, "after": worst_after}
    trash = []
    tdir = os.path.join(home(), "trash")
    try:
        notes = sorted(os.listdir(tdir))
    except OSError:
        notes = []
    for fn in notes:
        if not fn.endswith(".json"):
            continue
        note = load(os.path.join(tdir, fn), {})
        if not isinstance(note.get("name"), str) or not os.path.isdir(os.path.join(tdir, fn[:-5])):
            continue
        last = (seen.get(note["name"]) or {}).get("last")
        gone = parse_iso(note.get("deleted_at"))
        lt = parse_iso(last)
        trash.append({"name": note["name"], "scope": note.get("scope"), "deleted_at": note.get("deleted_at"),
                      "last_read": last, "read_since": bool(lt is not None and gone is not None and lt > gone)})
    since = parse_iso(ledger.get("since"))
    return {"days": days, "at": iso(now), "reads": {"since": ledger.get("since"), "scanned_at": ledger.get("scanned_at"),
                                                   "covered_days": int((now - since) // 86400) if since is not None else None,
                                                   "logs": ledger.get("logs", 0)},
            "unread": sorted(unread, key=lambda u: (u["last_read"] or u["created"] or "", u["name"])),
            "count": len(unread), "learned": len(learned), "cost": cost, "trash": trash}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("verb", choices=["scan", "audit"])
    ap.add_argument("--days", type=int, default=60)
    a = ap.parse_args()
    if a.verb == "scan":
        out = scan()
        print(json.dumps({"scanned_at": out["scanned_at"], "since": out["since"], "logs": out["logs"], "skills_read": len(out["skills"])}))
        return 0
    rows = json.load(sys.stdin)
    print(json.dumps(audit(rows if isinstance(rows, list) else [], a.days)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
