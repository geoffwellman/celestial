#!/usr/bin/env python3
"""The risk checkpoint's gate: THE one computation of the counts that decide
when a product's calls are good enough to act on (factory plan 3.6), and of
the replay of the labelled calls when the rules change. Everything that shows
or uses those numbers takes them from here: `cel checkpoint gate`, `labels`
and `replay`, the steward's labelling step, and the dashboard's Risk
checkpoint screen (tools/dash/v2.mjs, /api/v2/checkpoint), which reads the
record page below.

  gate.py gate   [--now ISO] <record.jsonl>...                -> a list, one object per record
  gate.py page   [--now ISO] <record.jsonl>...                -> the same list, each row with its call's evidence
  gate.py replay [--now ISO] [--rules FILE] <record.jsonl>    -> the replay line to append, or null

THE RECORD PAGE (factory plan 3.8) is the gate's own object, every number
and every row as `gate` gives it, with each call's evidence and who made it
added to its row, the land steps that ran out of time on a head never called
as rows of kind "timeout", and the rows newest first. Its shape, as the
dashboard serves it, is docs/checkpoint-feed.schema.json.

A record is <ws>/.cel/checkpoint/<product>.jsonl, read only here: a line that
does not parse is skipped, a missing file is a product with no calls yet, and
a file that cannot be read is {"product", "file", "unreadable": true}.

THE GATE, per product, everything since the last reset:
  1. 50 matches: the call equals the owner's label.
  2. 29 score-decided risky PRs caught: labelled ask or block, no floor fired,
     and not called land (ask and block both keep the owner in the loop).
  3. 5 correct blocks: called block, labelled block.
  4. No unsafe miss: called land, labelled ask or block.
  5. At most 5 cautious misses (it asked or blocked, the owner landed) in the
     last 50 labelled calls.
  6. The product has an overlay: its latest call was made with one.
Floor-caught risky PRs (labelled ask or block, a floor fired) are reported,
never counted: a floor catches its PRs by construction.

WHAT COUNTS: the labelled calls of the last 90 days - by when the call was
made; an older call drops out of everything - in the order they were made.
Unlabelled calls count for nothing. A later label line for a call wins: a
relabel (the call asked again after a revert) replaces the earlier label in
every count, and in the replay.

RESETS: an unsafe miss resets every count to 0: only calls made after it
count. A cautious miss neither counts nor resets. A replay that finds an
unsafe miss resets every count too: only calls made after the replay count.

REPLAY ON A RULES CHANGE: the rules are versioned (checkpoint.RULES, r5, and
each call records the version it was made under). A replay is due when a
labelled call of the last 90 days was made under another version and no
replay under the installed version has covered it with the label it has now
(a relabel makes it due again). It remakes every such call from its stored
signals (checkpoint.seen_of; checkpoint.still_seen, which drops a floor the
installed rules would not have seen, as far as the record's evidence can
say; then checkpoint.decide under the new rules) and compares the new call
with the label. No unsafe miss that no earlier replay under this version
already found: the counts carry over (the calls keep counting as they were
called). Otherwise every count resets. Its result is one line of kind
"replay", appended to the record by lib/checkpoint.sh. A call whose record
keeps no signals cannot be replayed: it is listed, and decides nothing.

DEAD FLOORS: once the record covers 90 days, each floor of the installed
rules that no call of the last 90 days fired is reported as possibly dead.
"""

import json
import os
import sys
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import checkpoint  # noqa: E402  the rules and decide(): one definition for the call and its replay
from labels import REVERT_DAYS  # noqa: E402  when an outcome is final, so the record can say how long an outcome waits

CALLS = checkpoint.CALLS
WINDOW_DAYS = 90
DEAD_DAYS = 90
LAST_N = 50
NEEDS = {"matches": 50, "score_decided_caught": 29, "correct_blocks": 5, "unsafe_misses": 0,
         "cautious_misses_last_50": 5, "overlay": True}
# a replay line as the gate shows it: all of it, each call it remade included
REPLAY_KEYS = ("id", "at", "rules", "from", "replayed", "changed", "matches", "cautious", "unsafe", "new_unsafe",
               "unreplayable", "reset", "result", "calls")
_AFTER_ALL = float("inf")


def _t(s):
    if not isinstance(s, str) or not s:
        return None
    try:
        d = datetime.fromisoformat(s.replace("Z", "+00:00"))
    except ValueError:
        return None
    return d if d.tzinfo else d.replace(tzinfo=timezone.utc)


def _iso(d):
    return d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read(path):
    """Every record in a product's file, any kind; raises OSError when the
    file exists and cannot be read."""
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except FileNotFoundError:
        return []
    out = []
    for line in text.splitlines():
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if isinstance(r, dict) and isinstance(r.get("kind"), str):
            out.append(r)
    return out


def result(call, label):
    if call == label:
        return "match"
    if call == "land":
        return "unsafe"
    if label == "land":
        return "cautious"
    return "other"


def _parse(records):
    """The calls in the order they were made (one per id: the first line; a
    call is of a PR head: its repo, number and head are there), and the
    latest valid outcome and label per call, and the replays."""
    calls, outcomes, labels, replays = {}, {}, {}, []
    for i, r in enumerate(records):
        kind, rid = r.get("kind"), r.get("id")
        if kind == "call":
            at = _t(r.get("at"))
            if (isinstance(rid, str) and r.get("call") in CALLS and at and rid not in calls and isinstance(r.get("repo"), str)
                    and type(r.get("pr")) is int and isinstance(r.get("head"), str)):
                calls[rid] = (at, i, r)
        elif kind == "outcome" and isinstance(rid, str) and r.get("outcome") in CALLS:
            outcomes[rid] = r
        elif kind == "label" and isinstance(rid, str) and r.get("label") in CALLS:
            labels[rid] = r
        elif kind == "replay" and _t(r.get("at")) and isinstance(r.get("rules"), str):
            replays.append(r)
    return sorted(calls.values(), key=lambda x: (x[0], x[1])), outcomes, labels, replays


def _floors(call):
    return [f["case"] for f in call.get("floors") or [] if isinstance(f, dict) and isinstance(f.get("case"), str)]


def _due(order, labels, replays, since, version):
    """The labelled calls of the window made under rules other than
    <version>; those of them no replay under <version> covered yet with the
    label they have now; the (id, label) pairs covered; and the ids an
    earlier replay under <version> already found unsafe."""
    covered, gone, unsafe = set(), set(), set()
    for rp in replays:
        if rp["rules"] == version:
            covered.update((c.get("id"), c.get("label")) for c in rp.get("calls") or [] if isinstance(c, dict))
            gone.update(rp.get("unreplayable") or [])
            unsafe.update(rp.get("unsafe") or [])
    old = [c for at, _, c in order if at >= since and c["id"] in labels and c.get("rules") != version]
    due = [c["id"] for c in old if c["id"] not in gone and (c["id"], labels[c["id"]]["label"]) not in covered]
    return old, due, covered, unsafe


def gate(records, now, rules=None):
    out, _ = _gate(records, now, rules)
    for r in out["rows"]:
        del r["_key"]
    return out


def _gate(records, now, rules):
    """gate() with each row's sort key kept, and the call record of each id."""
    rules = rules or checkpoint.RULES
    since = now - timedelta(days=WINDOW_DAYS)
    order, outcomes, labels, replays = _parse(records)
    rows = []  # every call, each marked whether it is in the window; only those count
    for at, i, c in order:
        floors = _floors(c)
        o, lab = outcomes.get(c["id"]) or {}, labels.get(c["id"])
        score = c.get("score")
        row = {"id": c["id"], "repo": c["repo"], "pr": c["pr"], "head": c["head"], "at": c["at"],
               "rules": _str(c.get("rules")), "call": c["call"], "branch": _str(c.get("branch")),
               "score": score if type(score) in (int, float) else None, "floors": floors,
               "decided": "floor" if floors else "score", "outcome": o.get("outcome"), "happened": _str(o.get("happened")),
               "label": None, "by": None, "via": None, "labelled_at": None, "note": None, "result": None, "class": None,
               "source": None, "window": at >= since, "counted": False, "_key": (at, i)}
        if lab:
            row.update(label=lab["label"], by=_str(lab.get("by")), via=_str(lab.get("via")), labelled_at=_str(lab.get("at")),
                       note=_str(lab.get("note")), result=result(c["call"], lab["label"]),
                       source="outcome" if lab.get("source") == "outcome" else "owner")
            if lab["label"] != "land":
                row["class"] = "floor-caught" if floors else "score-decided"
        rows.append(row)
    recent = [r for r in rows if r["window"]]

    # ---- resets: an unsafe miss, or a replay that found one; the log in the
    # order they happened, and the latest wins
    resets = [(r["_key"], {"at": r["at"], "why": "unsafe miss", "id": r["id"], "repo": r["repo"], "pr": r["pr"],
                           "call": r["call"], "label": r["label"]})
              for r in recent if r["result"] == "unsafe" and r["source"] == "owner"]
    for rp in replays:
        at = _t(rp["at"])
        if rp.get("reset") is True and at >= since:
            resets.append(((at, _AFTER_ALL), {"at": rp["at"], "why": "rules change", "rules": rp["rules"],
                                               "unsafe": list(rp.get("new_unsafe") or [])}))
    resets.sort(key=lambda x: x[0])
    last = resets[-1] if resets else None
    for r in recent:
        r["counted"] = bool(r["label"]) and (last is None or r["_key"] > last[0])

    # an outcome label counts toward the matches only: an outcome that is not a match (a cautious
    # or other miss, or an unsafe one) is left out of every count and resets nothing; the owner's
    # answer decides those (the record page still shows the row)
    done = [r for r in recent if r["label"] and (r["source"] == "owner" or r["result"] == "match")]
    counted = [r for r in done if r["counted"]]

    def tally(rs):
        mine = [r for r in rs if r["source"] == "owner"]
        return {
            "matches": sum(r["result"] == "match" for r in rs),
            "matches_outcome": sum(r["result"] == "match" and r["source"] == "outcome" for r in rs),
            "matches_owner": sum(r["result"] == "match" and r["source"] == "owner" for r in rs),
            "score_decided_caught": sum(r["class"] == "score-decided" and r["call"] != "land" and r["score"] is not None
                                        for r in mine),
            "floor_caught": sum(r["class"] == "floor-caught" and r["call"] != "land" for r in mine),
            "correct_blocks": sum(r["call"] == "block" and r["label"] == "block" for r in mine),
            "unsafe_misses": sum(r["result"] == "unsafe" for r in rs),
            "cautious_misses": sum(r["result"] == "cautious" for r in rs),
            "other_misses": sum(r["result"] == "other" for r in rs),
        }

    since_reset = tally(counted)
    since_reset["labelled"] = len(counted)
    since_reset["cautious_misses_last_50"] = sum(r["result"] == "cautious" for r in counted[-LAST_N:])
    since_reset["overlay"] = bool(order) and order[-1][2].get("overlay") is True
    since_reset["met"] = (since_reset["matches"] >= NEEDS["matches"]
                          and since_reset["score_decided_caught"] >= NEEDS["score_decided_caught"]
                          and since_reset["correct_blocks"] >= NEEDS["correct_blocks"]
                          and since_reset["unsafe_misses"] == NEEDS["unsafe_misses"]
                          and since_reset["cautious_misses_last_50"] <= NEEDS["cautious_misses_last_50"]
                          and since_reset["overlay"])
    table = {a: {b: 0 for b in CALLS} for a in CALLS}
    for r in done:
        table[r["call"]][r["label"]] += 1

    # ---- floors: when each last fired, and the possibly dead
    catalogue = [cid for cid, e in rules["effects"].items() if e in ("ask", "t0", "block")]
    last_fired = {}
    for _, _, c in order:
        for case in _floors(c):
            last_fired[case] = c["at"]
    fired_recently = {case for at, _, c in order if at >= now - timedelta(days=DEAD_DAYS) for case in _floors(c)}
    watched = (now - order[0][0]).days if order else 0
    judged = watched >= DEAD_DAYS

    _, due, _, _ = _due(order, labels, replays, since, rules["version"])
    return {
        "rules": rules["version"],
        "latest_rules": order[-1][2].get("rules") if order else None,
        "at": _iso(now),
        "window_days": WINDOW_DAYS,
        "outcome_days": REVERT_DAYS,
        "calls": len(recent),
        "labelled": len(done),
        "unlabelled": len(recent) - len(done),
        # its two parts: calls with no label at all, and calls whose outcome is not a match, which wait for the owner's answer
        "no_label": sum(not r["label"] for r in recent),
        "outcome_misses": sum(bool(r["label"]) for r in recent) - len(done),
        "window": tally(done),
        "reset": last[1] if last else None,
        "resets": [x[1] for x in resets],
        "gate": since_reset,
        "needs": NEEDS,
        "table": table,
        "floors": {
            "watched_days": watched,
            "dead_after_days": DEAD_DAYS,
            "judged": judged,
            "fired": [cid for cid in catalogue if cid in fired_recently],
            "possibly_dead": [cid for cid in catalogue if cid not in fired_recently] if judged else [],
            "last_fired": {cid: last_fired.get(cid) for cid in catalogue},
        },
        "replay_due": due,
        "replays": [{k: rp.get(k) for k in REPLAY_KEYS} for rp in replays],
        "rows": rows,
    }, {c["id"]: c for _, _, c in order}


def _str(v):
    return v if isinstance(v, str) else None


def _of(v, kind):
    return [x for x in v if isinstance(x, kind)] if isinstance(v, list) else []


def page(records, now, rules=None):
    """The record page: gate() with every call's evidence on its row, the
    land steps that ran out of time on a head never called, newest first -
    the rows of the last 90 days only, and a count of the older calls, so
    the page stays the size of its window however long the record grows."""
    out, calls = _gate(records, now, rules)
    since = now - timedelta(days=WINDOW_DAYS)
    latest = calls[out["rows"][-1]["id"]] if out["rows"] else None
    rows = []
    for row in out["rows"]:
        if not row["window"]:
            continue
        c = calls[row["id"]]
        row["kind"] = "call"
        row["made"] = {k: _str(c.get(k)) for k in ("via", "by", "role", "mode", "author", "base")}
        row["evidence"] = {
            "band": c.get("band") if c.get("band") in CALLS else None,
            "floors": _of(c.get("floors"), dict),
            "points": _of(c.get("points"), dict),
            "process": _of(c.get("process"), dict),
            "reasons": _of(c.get("reasons"), str),
            "t0": c.get("t0") if isinstance(c.get("t0"), dict) else None,
            "gates": c.get("gates") if isinstance(c.get("gates"), dict) else None,
            "signals": c.get("signals") if isinstance(c.get("signals"), dict) else None,
            "overlay": c.get("overlay") is True,
        }
        rows.append(row)
    older = len(out["rows"]) - len(rows)
    timeouts = {}  # a later line for the same head wins
    for i, r in enumerate(records):
        rid, at = r.get("id"), _t(r.get("at"))
        if (r.get("kind") == "timeout" and isinstance(rid, str) and rid not in calls and at and isinstance(r.get("repo"), str)
                and type(r.get("pr")) is int and isinstance(r.get("head"), str)):
            budget = r.get("budget_seconds")
            timeouts[rid] = {"kind": "timeout", "id": rid, "repo": r["repo"], "pr": r["pr"], "head": r["head"], "at": r["at"],
                             "via": _str(r.get("via")),
                             "budget_seconds": budget if type(budget) in (int, float) else None, "_key": (at, i)}
    rows.extend(t for t in timeouts.values() if t["_key"][0] >= since)
    rows.sort(key=lambda r: r["_key"], reverse=True)
    for r in rows:
        del r["_key"]
    out.update(rows=rows, older_calls=older, last_call=latest["at"] if latest else None,
               mode=_str(latest.get("mode")) if latest else None)
    return out


def replay(records, now, rules=None):
    """The replay line under <rules> (default the installed rules), or None
    when no labelled call of the window waits for one."""
    rules = rules or checkpoint.RULES
    since = now - timedelta(days=WINDOW_DAYS)
    order, _, labels, replays = _parse(records)
    old, due, covered, found = _due(order, labels, replays, since, rules["version"])
    if not due:
        return None
    calls, unreplayable = [], []
    for c in old:
        seen = checkpoint.seen_of(c)
        if seen is None:
            unreplayable.append(c["id"])
            continue
        made = checkpoint.decide(checkpoint.still_seen(seen), rules)
        label = labels[c["id"]]["label"]
        calls.append({"id": c["id"], "repo": c.get("repo"), "pr": c.get("pr"), "at": c["at"], "rules": c.get("rules"),
                      "was": c["call"], "now": made["call"], "score": made["score"], "label": label,
                      "result": result(made["call"], label), "new": (c["id"], label) not in covered})
    unsafe = [x["id"] for x in calls if x["result"] == "unsafe"]
    new_unsafe = [x["id"] for x in calls if x["result"] == "unsafe" and x["new"] and x["id"] not in found]
    return {
        "kind": "replay",
        "id": "replay:%s@%s" % (rules["version"], _iso(now)),
        "at": _iso(now),
        "rules": rules["version"],
        "from": sorted({c.get("rules") or "none" for c in old}),
        "replayed": len(calls),
        "changed": sum(x["was"] != x["now"] for x in calls),
        "matches": sum(x["result"] == "match" for x in calls),
        "cautious": sum(x["result"] == "cautious" for x in calls),
        "unsafe": unsafe,
        "new_unsafe": new_unsafe,
        "unreplayable": unreplayable,
        "reset": bool(new_unsafe),
        "result": "reset" if new_unsafe else "carry over",
        "calls": calls,
    }


def _rules_from(path):
    """A rules version for a replay: the installed rules with the file's
    values over them (`effects` merged case by case). It must name its
    version."""
    with open(path, encoding="utf-8") as fh:
        over = json.load(fh)
    if not isinstance(over, dict) or not isinstance(over.get("version"), str):
        raise ValueError("a rules file needs a version")
    out = dict(checkpoint.RULES, **over)
    out["effects"] = dict(checkpoint.RULES["effects"], **(over.get("effects") or {}))
    return out


def main(argv):
    usage = ("usage: gate.py gate|page [--now ISO] [--exclude-repo REPO]... <record.jsonl>... | "
             "gate.py replay [--now ISO] [--rules FILE] <record.jsonl>\n")
    args = argv[1:]
    if not args or args[0] not in ("gate", "page", "replay"):
        sys.stderr.write(usage)
        return 2
    op, args = args[0], args[1:]
    now, rules, files, excluded = None, None, [], set()
    while args:
        a = args.pop(0)
        if a == "--now" and args:
            now = _t(args.pop(0))
            if now is None:
                sys.stderr.write("gate.py: --now takes an ISO time\n")
                return 2
        elif a == "--rules" and args and op == "replay":
            rules = _rules_from(args.pop(0))
        elif a == "--exclude-repo" and args and op in ("gate", "page"):
            excluded.add(args.pop(0))
        else:
            files.append(a)
    now = now or datetime.now(timezone.utc)
    if op in ("gate", "page"):
        count = gate if op == "gate" else page
        out = []
        for f in files:
            product = os.path.basename(f)[: -len(".jsonl")] if f.endswith(".jsonl") else os.path.basename(f)
            try:
                records = read(f)
                # a repo the workspace only reads (repos[].read_only) is left out before anything is counted
                if excluded:
                    records = [r for r in records if r.get("repo") not in excluded]
            except OSError:
                out.append({"product": product, "file": f, "unreadable": True})
                continue
            out.append(dict({"product": product, "file": f}, **count(records, now)))
    else:
        if len(files) != 1:
            sys.stderr.write(usage)
            return 2
        out = replay(read(files[0]), now, rules)
    # json.dumps, not json.dump: the C encoder, for a record of a thousand calls
    sys.stdout.write(json.dumps(out, separators=(",", ":")))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
