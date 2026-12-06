#!/usr/bin/env python3
"""The risk checkpoint's labels: what happened to each call, the daily card
that asks the owner to confirm it, his answer read back as labels, and the
counts the gate uses. Pure: lib/checkpoint.sh reads the forge, git and the
mailbox and writes the record; this only computes.

  labels.py outcome < input.json  -> the outcome a call's PR came to
  labels.py card    < input.json  -> the decision card's fields
  labels.py answer  < input.json  -> the labels an answer gives
  labels.py counts  < input.json  -> the labelled set and the gate's counts

OUTCOME (factory plan 3.5): landed as it was -> land; changes asked for after
the call, or a later head landed -> ask; closed, or a revert of its merge
within 14 days -> block. A PR still open has no outcome yet. A landed one's
outcome is final 14 days after it landed (until then a revert can still turn
it into block).
"""

import json
import re
import sys
from datetime import datetime, timedelta, timezone

REVERT_DAYS = 14
WINDOW_DAYS = 90
LAST_N = 50
LABELS = ("land", "ask", "block")


def _t(s):
    if not s:
        return None
    try:
        d = datetime.fromisoformat(s.replace("Z", "+00:00"))
    except ValueError:
        return None
    return d if d.tzinfo else d.replace(tzinfo=timezone.utc)


def outcome(inp):
    call = inp["call"]
    now = _t(inp.get("now")) or datetime.now(timezone.utc)
    prior = inp.get("prior") or None
    pr = inp.get("pr") or {}
    revert = inp.get("revert") or None
    if prior and prior.get("merged_at"):
        merged_at, merged_head = prior["merged_at"], prior.get("merged_head")
        base = {k: prior.get(k) for k in ("outcome", "happened", "evidence")}
        if base["outcome"] == "block":  # already reverted: final
            return dict(prior)
    else:
        state = pr.get("state")
        if state == "open":
            return {"outcome": None, "happened": "still open", "final": False, "evidence": []}
        if state == "closed":
            return {"outcome": "block", "happened": "closed", "final": True,
                    "evidence": ["closed without landing at %s" % (pr.get("closed_at") or "an unknown time")],
                    "merged_at": None, "merged_head": None}
        if state != "merged":
            return None
        merged_at, merged_head = pr.get("merged_at"), pr.get("head_sha")
        called = _t(call.get("at"))
        why = []
        if merged_head and merged_head != call["head"]:
            why.append("a later head landed (%s)" % merged_head[:12])
        for r in inp.get("reviews") or []:
            st = _t(r.get("submitted_at"))
            if r.get("state") == "changes_requested" and st and called and st > called:
                why.append("%s asked for changes at %s" % (r.get("author") or "a reviewer", r["submitted_at"]))
        v = inp.get("verdict") or {}
        vt = _t(v.get("at"))
        if v.get("verdict") == "changes" and vt and called and vt > called:
            why.append("%s recorded changes at %s" % (v.get("by") or "the reviewer", v["at"]))
        if why:
            base = {"outcome": "ask", "happened": "landed after changes", "evidence": why}
        else:
            base = {"outcome": "land", "happened": "landed unchanged",
                    "evidence": ["landed at %s at the head called" % (merged_at or "an unknown time")]}
    landed = _t(merged_at)
    if revert:
        rt = _t(revert.get("at"))
        if landed and rt and rt - landed <= timedelta(days=REVERT_DAYS):
            return {"outcome": "block", "happened": "reverted", "final": True,
                    "evidence": ["reverted by %s at %s, %d days after it landed"
                                 % (revert["sha"][:12], revert["at"], (rt - landed).days)],
                    "merged_at": merged_at, "merged_head": merged_head}
    final = bool(landed) and now - landed >= timedelta(days=REVERT_DAYS)
    return dict(base, final=final, merged_at=merged_at, merged_head=merged_head)


def _ref(c):
    return "%s#%s" % (c["repo"], c["pr"])


def card(inp):
    calls, product, day = inp["calls"], inp["product"], inp["day"]
    n = len(calls)
    lines = []
    for c in calls:
        floors = ", ".join(c.get("floors") or []) or "no floor"
        lines.append("%s at %s: called %s (score %s; %s); %s - prefilled %s%s"
                     % (_ref(c), c["head"][:12], c["call"], c.get("score"), floors,
                        c["happened"], c["outcome"],
                        " (asked again: your last answer gave it no clear label)" if c.get("again") else ""))
    days = sorted({c["day"] for c in calls})
    span = days[0] if len(days) == 1 else "%s to %s" % (days[0], days[-1])
    plural = "call" if n == 1 else "calls"
    title = "Label the risk checkpoint's %s: %s, %s (%d %s)" % (plural, product, day, n, plural)
    happened = ("The risk checkpoint (record-only) made %d %s on %s's PRs (%s), each now settled. Each is "
                "prefilled with what happened to that head: landed unchanged is land, landed after changes "
                "is ask, closed or reverted is block.\n%s" % (n, plural, product, span, "\n".join(lines)))
    how = ("Pick 1 to confirm them all. Typed text labels only the calls it names, with the label it "
           "gives each: \"%s block, %s ask\" labels those two and leaves the rest unlabelled. \"confirm\" "
           "on its own, or followed by \"all\", a comma or \"except\", confirms the rest too: "
           "\"confirm, except %s block, %s skip\" (\"confirm nothing\" confirms nothing). A call "
           "named without a clear land, ask or block (\"not land\" is not a label) stays unlabelled and is "
           "asked again on the next card."
           % (_ref(calls[0]), _ref(calls[-1]), _ref(calls[0]), _ref(calls[-1])))
    return {
        "title": title,
        "choice": "Are these the right outcomes for the checkpoint to learn from?",
        "happened": happened,
        "context": happened + "\n" + how + " Only labelled calls count toward the gate that lets this "
                   "product's checkpoint leave record-only (50 matches, few cautious misses).",
        "if_ignored": "These calls stay unlabelled and never count toward the gate; they are not asked again.",
        "group_key": "checkpoint-labels:%s" % product,
        "options": [
            {"label": "Confirm all", "tradeoff": "",
             "effect": "each call is labelled with its prefilled outcome and counts toward the gate"},
            {"label": "Leave them unlabelled", "tradeoff": "",
             "effect": "none of these calls count toward the gate, and they are not asked again"},
        ],
        "recommended": 1,
    }


_REF = re.compile(r"(?:(?P<repo>[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)?))?#(?P<n>[0-9]+)(?:@(?P<h>[0-9a-f]{4,40}))?")
_WORD = re.compile(r"\b(land|ask|block|skip|unlabell?ed)\b", re.IGNORECASE)
_NEGATION = re.compile(r"(\bnot\b|\bnever\b|\bno\b|n't\b|\bnor\b|\binstead of\b|\brather than\b)[^.;!?]*$",
                       re.IGNORECASE)
_SKIP = ("skip", "unlabeled", "unlabelled")
_CHAIN = re.compile(r"^[\s,/]*(?:or|nor)[\s,/]*$", re.IGNORECASE)


def _named_label(seg):
    """The one label a call's segment of the answer clearly gives it, else None.
    A label word with a negation before it in its clause ("should not be
    land", "isn't land") is no label, nor is one joined to a negated one by
    "or"/"nor" ("not land or ask"); two different labels are no label."""
    found, last, negated = set(), 0, False
    for m in _WORD.finditer(seg):
        gap = seg[last:m.start()]
        negated = bool(_NEGATION.search(gap)) or (negated and bool(_CHAIN.match(gap)))
        if not negated:
            found.add(m.group(1).lower())
        last = m.end()
    found = {"skip" if w in _SKIP else w for w in found}
    return found.pop() if len(found) == 1 else None


# "Confirm the rest": "confirm" alone, or followed by "all", a comma or
# "except" - and no negation in that leading clause ("confirm nothing, they
# are all wrong" confirms nothing).
_CONFIRM_REST = re.compile(r"^confirm(?:\s+all)?\s*(?:$|,|\bexcept\b)", re.IGNORECASE)
_CLAUSE_NEGATION = re.compile(r"\b(nothing|none|not|no|never|wrong)\b|n't\b", re.IGNORECASE)


def _confirms_rest(text):
    if not _CONFIRM_REST.match(text):
        return False
    clause = re.split(r"[,.;:!?\n#]", text, maxsplit=1)[0]
    return not _CLAUSE_NEGATION.search(clause)


def answer(inp):
    """The labels an answer gives. Only the option "Confirm all" labels every
    call with its prefilled outcome. Typed text labels only the calls it
    names, each with the one label its words clearly give it; text that
    confirms the rest (_confirms_rest: "confirm", "confirm all", "confirm,
    ...", "confirm except ...") also confirms every call it does not name. A
    named call with no clear label stays unlabelled and is reported `unclear`;
    a reference to no call on the card is `unknown`."""
    text, calls = (inp.get("answer") or "").strip(), inp["calls"]
    low = text.lower()
    if low.startswith("leave them unlabel"):
        return {"labels": [], "skipped": [c["id"] for c in calls], "unclear": [], "unknown": []}
    if _confirms_rest(text):
        picked = {c["id"]: c["outcome"] for c in calls}
    else:
        picked = {c["id"]: None for c in calls}
    refs = list(_REF.finditer(text))
    unknown, unclear = [], []
    for i, m in enumerate(refs):
        repo, n, h = m.group("repo"), m.group("n"), m.group("h")
        seg = text[m.end():refs[i + 1].start() if i + 1 < len(refs) else len(text)]
        hit = [c for c in calls if str(c["pr"]) == n
               and (not repo or repo == c["repo"] or repo.split("/")[-1] == c["repo"])
               and (not h or c["head"].startswith(h.lower()))]
        if not hit:
            unknown.append(m.group(0))
            continue
        lab = _named_label(seg)
        for c in hit:
            picked[c["id"]] = lab if lab in LABELS else None
            if lab is None:
                unclear.append(c["id"])
    out = [{"id": c["id"], "label": picked[c["id"]]} for c in calls if picked[c["id"]] in LABELS]
    return {"labels": out, "skipped": [c["id"] for c in calls if picked[c["id"]] not in LABELS],
            "unclear": sorted(set(unclear), key=[c["id"] for c in calls].index), "unknown": unknown}


def _result(call, label):
    if call == label:
        return "match"
    if call == "land":
        return "unsafe"
    if label == "land":
        return "cautious"
    return "other"


def counts(inp):
    now = _t(inp.get("now")) or datetime.now(timezone.utc)
    since = now - timedelta(days=WINDOW_DAYS)
    calls, outcomes, labels = {}, {}, {}
    for r in inp["records"]:
        k = r.get("kind")
        if k == "call":
            calls.setdefault(r["id"], r)
        elif k == "outcome":
            outcomes[r["id"]] = r
        elif k == "label" and r.get("label") in LABELS:
            labels[r["id"]] = r
    rows = []
    for c in sorted(calls.values(), key=lambda c: c.get("at") or ""):
        at = _t(c.get("at"))
        if not at or at < since:
            continue
        o, lab = outcomes.get(c["id"]) or {}, labels.get(c["id"])
        row = {"id": c["id"], "repo": c["repo"], "pr": c["pr"], "head": c["head"], "at": c["at"],
               "call": c.get("call"), "score": c.get("score"),
               "floors": [f.get("case") for f in c.get("floors") or []],
               "outcome": o.get("outcome"), "happened": o.get("happened"),
               "label": None, "by": None, "via": None, "labelled_at": None, "result": None, "class": None}
        if lab:
            row.update(label=lab["label"], by=lab.get("by"), via=lab.get("via"), labelled_at=lab.get("at"),
                       result=_result(row["call"], lab["label"]))
            if lab["label"] != "land":
                row["class"] = "floor-caught" if row["floors"] else "score-decided"
        rows.append(row)
    done = [r for r in rows if r["label"]]
    last = done[-LAST_N:]
    caught = [r for r in done if r["class"] and r["call"] != "land"]
    return {
        "window_days": WINDOW_DAYS,
        "calls": len(rows),
        "labelled": len(done),
        "unlabelled": len(rows) - len(done),
        "matches": sum(r["result"] == "match" for r in done),
        "cautious_misses": sum(r["result"] == "cautious" for r in done),
        "cautious_misses_last_50": sum(r["result"] == "cautious" for r in last),
        "unsafe_misses": sum(r["result"] == "unsafe" for r in done),
        "other_misses": sum(r["result"] == "other" for r in done),
        "score_decided_caught": sum(r["class"] == "score-decided" for r in caught),
        "floor_caught": sum(r["class"] == "floor-caught" for r in caught),
        "correct_blocks": sum(r["call"] == "block" and r["label"] == "block" for r in done),
        "rows": rows,
    }


def main(argv):
    ops = {"outcome": outcome, "card": card, "answer": answer, "counts": counts}
    if len(argv) != 2 or argv[1] not in ops:
        sys.stderr.write("usage: labels.py outcome|card|answer|counts < input.json\n")
        return 2
    json.dump(ops[argv[1]](json.load(sys.stdin)), sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
