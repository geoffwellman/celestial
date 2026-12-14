#!/usr/bin/env python3
"""The risk checkpoint's labels: what happened to each call, which calls need
the owner's answer and what that question says, and his answer read back as
labels. Pure: lib/checkpoint.sh reads the forge, git and the mailbox and
writes the record; this only computes. The counts the labels give the gate
are gate.py's.

  labels.py outcome < input.json  -> the outcome a call's PR came to
  labels.py plan    < input.json  -> per call: a label from its outcome, a question, or nothing yet
  labels.py ask     < input.json  -> one PR's question: the decision's fields
  labels.py call    < call.json     -> what a call's card needs from its diff: its signal locations, and why it is asked
  labels.py answer  < input.json  -> the labels an answer gives

OUTCOME (factory plan 3.5): landed as it was -> land; changes asked for after
the call, or a later head landed -> ask; a fix committed after the landing
(hot-fixed, within 14 days, on a file it changed) -> ask; closed, or a revert
of its merge within 14 days -> block. A PR still open has no outcome yet.

LABELS FROM OUTCOMES (plan): a call whose outcome is final is labelled with it,
with no question to the owner - unless the outcome cannot answer the call:
a land that was reverted or hot-fixed is asked, and so is a block or ask that
landed unchanged while a secret, personal-data, money or network signal
tripped it (SENSITIVE). An outcome is final 14 days after the landing; a
question is asked as soon as the outcome shows it.

THE QUESTION (ask): one PR, one decision: what the PR changed (its explanation, or a
line saying it is explained on a later run in its place), what the check said, each
signal with the file, its line and the matched text, the PR's link, and one button per
answer with what it teaches the check. The title is plain words only (_plain_words): a
PR's title and description are text from outside.
"""

import json
import re
import sys
import unicodedata
from datetime import datetime, timedelta, timezone

REVERT_DAYS = 14
LABELS = ("land", "ask", "block")
# A block or ask that landed unchanged with one of these signals is asked
# about; a signal's case id starts with one of them.
SENSITIVE = ("money-", "privacy-", "access-secret")
# The buttons of a PR's question, in order, with what each teaches the check.
# On the card each is prefixed with the PR ("widget#12: Land - it was fine"):
# a product's questions share a group, and the dashboard answers a group with
# one click only where every member has an option of exactly that label - so
# no two PRs' buttons are alike, and each PR is labelled from its own card.
OPTIONS = (
    ("Land - it was fine", "land",
     "the check learns it was too cautious on this PR: a PR like it may merge"),
    ("Ask - a person should look first", "ask",
     "the check learns a person should have looked at this PR before it merged"),
    ("Block - it should not have merged", "block",
     "the check learns this PR should have been stopped"),
    ("Skip this PR", "skip", "nothing is learned from this PR, and it is not asked again"),
)
OPTION_LABEL = {text: label for text, label, _ in OPTIONS}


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
    hotfix = inp.get("hotfix") or None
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
    if hotfix and base["outcome"] == "land" and landed:
        ht = _t(hotfix.get("at"))
        if ht and ht >= landed and ht - landed <= timedelta(days=REVERT_DAYS):
            base = {"outcome": "ask", "happened": "hot-fixed",
                    "evidence": ["fixed by %s at %s, %d days after it landed: %s"
                                 % (hotfix["sha"][:12], hotfix["at"], (ht - landed).days, hotfix.get("subject", ""))]}
    if revert:
        rt = _t(revert.get("at"))
        if landed and rt and rt - landed <= timedelta(days=REVERT_DAYS):
            return {"outcome": "block", "happened": "reverted", "final": True,
                    "evidence": ["reverted by %s at %s, %d days after it landed"
                                 % (revert["sha"][:12], revert["at"], (rt - landed).days)],
                    "merged_at": merged_at, "merged_head": merged_head}
    final = bool(landed) and now - landed >= timedelta(days=REVERT_DAYS)
    return dict(base, final=final, merged_at=merged_at, merged_head=merged_head)


def _sensitive(call):
    cases = [f.get("case") if isinstance(f, dict) else f for f in call.get("floors") or []]
    return any(str(c).startswith(SENSITIVE) for c in list(cases) + list(call.get("t2_cases") or []))


def _decide(call):
    """What one call needs: ("label", label) when its final outcome labels it,
    ("ask", why) when the owner must answer, None while nothing is known yet."""
    o, happened, c = call.get("outcome"), call.get("happened"), call["call"]
    if not o:
        return None
    if c == "land" and happened in ("reverted", "hot-fixed"):
        return ("ask", happened)
    if c in ("block", "ask") and happened == "landed unchanged" and _sensitive(call):
        return ("ask", "sensitive")
    if call.get("final"):
        return ("label", o)
    return None


def plan(inp):
    """Per call not yet on a card: the label its final outcome gives it (unless
    the owner already labelled it, or it already has this label from its
    outcome), or the question it needs. A call an earlier answer left without a
    clear label (`again`) is asked about again, once its outcome is known.
    `labels` maps a call id to the label last recorded for it and where it came
    from."""
    labels = inp.get("labels") or {}
    asked = set(inp.get("asked") or [])
    again = set(inp.get("again") or [])
    out_labels, asks = [], []
    for call in inp["calls"]:
        if call["id"] in again and call.get("outcome") and (labels.get(call["id"]) or {}).get("source") != "owner":
            asks.append({"id": call["id"], "why": "unclear"})
            continue
        if call["id"] in asked:
            continue
        step = _decide(call)
        if step is None:
            continue
        kind, what = step
        if kind == "ask":
            asks.append({"id": call["id"], "why": what})
            continue
        last = labels.get(call["id"]) or {}
        if last.get("source") == "owner" or last.get("label") == what:
            continue
        out_labels.append({"id": call["id"], "label": what, "happened": call.get("happened")})
    return {"labels": out_labels, "asks": asks}


_FACT = {"reverted": "It was reverted after merging.", "hot-fixed": "A later commit fixed it.",
         "landed unchanged": "It merged without changes.", "landed after changes": "It merged after changes.",
         "closed": "It was closed without merging."}

# Each rule and signal in a few plain words; one not listed here reads as its
# own description from the call (the rules' title), else as its id spelt out.
_PLAIN = {
    "money-charge": "charging and refunds", "money-pricing": "prices and plan limits",
    "money-invoices": "invoices and receipts", "money-checkout": "checkout and sign-up",
    "money-per-call": "pay-per-use services", "data-destructive": "dropping or renaming data",
    "data-bulk": "bulk data changes", "data-retention": "data retention jobs", "data-backup": "backup settings",
    "msg-send": "who gets messages", "msg-wording": "message wording", "msg-webhooks": "webhooks to partners",
    "msg-public": "public content and links", "access-auth": "login and sessions",
    "access-permissions": "roles and permissions", "access-secrets": "secrets and network rules",
    "access-secret-literal": "a secret in the diff", "access-deps": "new or upgraded dependency",
    "privacy-new-data": "new personal data", "privacy-logs": "personal data in logs",
    "privacy-terms": "terms and consent", "privacy-exports": "exports to third parties",
    "contract-api": "public API or file formats", "contract-clients": "released apps",
    "contract-analytics": "analytics events", "ship-rules": "agent and risk rules",
    "ship-tests": "tests removed or weakened", "ship-infra": "deploy and infrastructure",
    "ship-flags": "flags and rate limits", "ui-no-qa": "UI changed without QA", "unscanned": "too large to scan",
    "checks-red": "a failing check", "review-changes": "reviewer asked for changes", "qa-fail": "QA failed",
    "untested-area": "no test covers it", "review-disagreement": "a long review argument",
    "gate-failed": "CI kept failing", "changed-lines": "a large change", "files": "many files",
    "t2-cases": "sensitive areas", "overlay-path": "paths you marked", "review-rounds": "several review rounds",
    "author": "an outside author", "reverted": "files reverted recently", "coverage": "no coverage data",
}
_MARKUP = frozenset("[]()`*_<>!@#|\\&~")
_SCHEME = re.compile(r"\b[a-z][a-z0-9+.-]*://", re.IGNORECASE)


def _plain_words(s):
    out = []
    for ch in str(s):
        if ch.isspace() or ch in _MARKUP:
            out.append(" ")
        elif unicodedata.category(ch)[0] != "C":
            out.append(ch)
    return " ".join(_SCHEME.sub("", "".join(out)).split()).lstrip("-+= ")


def _clip(s, n):
    """The text <s> as plain words on one line, at most <n> characters: cut at
    a word when one ends in its second half. Empty when it has no words."""
    s = _plain_words(s or "")
    if len(s) <= n:
        return s
    cut = s[:n - 1]
    if s[n - 1] != " " and cut.rfind(" ") >= n // 2:
        cut = cut[:cut.rfind(" ")]
    return cut.rstrip(" ,;:-") + "..."


def _ref(c):
    return "%s#%s" % (c["repo"], c["pr"])


def _case_text(case):
    return _PLAIN.get(case) or str(case).replace("-", " ")


def _where(e):
    """One piece of evidence, in plain words: its file and line and the matched
    text. A piece with no line names its file, and its matched text when it has one."""
    f = _plain_words(e.get("file") or "")
    if e.get("line") is None:
        return "%s, matched \"%s\" in its path" % (f, _plain_words(e.get("match") or "")) if e.get("match") \
            else "%s" % f
    if e.get("match") is None:
        return "%s line %s: a secret in an added line (the value is not shown)" % (f, e["line"])
    side = " in the old file" if e.get("side") == "old" else ""
    return "%s line %s%s, matched \"%s\"" % (f, e["line"], side, _plain_words(e["match"]))


def _t2(c):
    """A call's T2 signals: the cases its record names (or its signals' list)."""
    return list(c.get("t2_cases") or (c.get("signals") or {}).get("t2_cases") or [])


def _lacks_line(evidence):
    """Whether some piece of a floor's evidence keeps no line: a call recorded
    before lines were kept, or a file-level floor (ui-no-qa)."""
    return any(isinstance(e, dict) and "line" not in e for e in evidence)


def needs_location(c):
    """Whether a call's signals need their locations read from its diff: a floor
    whose evidence keeps no line, or a T2 signal, which the record keeps no
    location for at all."""
    return any(isinstance(f, dict) and _lacks_line(f.get("evidence") or []) for f in c.get("floors") or []) \
        or bool(_t2(c))


def _located(case, loc):
    """The evidence of a signal as it was read from the diff: the change's UI files
    for ui-no-qa, else the case's own evidence."""
    if case == "ui-no-qa":
        return [{"file": p, "what": "UI file", "line": None, "match": None} for p in loc.get("ui_paths") or []]
    return list((loc.get("cases") or {}).get(case) or [])


def _no_match(loc):
    """What a signal with no matching line says: that no line of the PR's diff
    matches it, or - when the step cut the diff at its size cap - that none of the
    part it read does."""
    if loc.get("truncated"):
        return "no line of the part of this PR's diff that could be read matches it"
    return "no line of this PR's diff at this head matches it"


def _unknown_note(loc, has_rows):
    """The one line that says the location of the signals not listed is not known
    yet: unread (and why), or read on a later run."""
    subject = "Where the other signals tripped" if has_rows else "Where each signal tripped"
    if loc.get("state") == "unread":
        return "%s could not be read from the PR's diff: %s. It is read again on a later run." \
            % (subject, _plain_words(loc.get("why") or "unknown"))
    return "%s is read from the PR's diff on a later run." % subject


def _signals(c, loc):
    """Each signal that tripped the call, with where it tripped - its file, line
    and matched text, as the record kept them or as the diff gives them - and a
    line for the signals whose location is not known yet. loc is the call's
    locations: state read (cases, ui_paths), unread (why) or pending; no loc at
    all means nothing has been read. Returns (rows, the unknown line or None)."""
    loc = loc if isinstance(loc, dict) else {}
    known = loc.get("state") == "read"
    rows, unknown, seen = [], False, set()
    for f in c.get("floors") or []:
        if not isinstance(f, dict):
            continue
        case = f.get("case")
        seen.add(case)
        ev = f.get("evidence") or []
        if _lacks_line(ev):
            if not known:
                unknown = True
                continue
            ev = _located(case, loc)
            if not ev:
                rows.append("- %s (%s)" % (_case_text(case), _no_match(loc)))
                continue
        if not ev:
            rows.append("- %s (%s)" % (_case_text(case), f.get("floor") or "floor"))
        rows += ["- %s (%s)" % (_where(e), _case_text(case)) for e in ev[:3]]
    for case in _t2(c):
        if case in seen:
            continue
        if not known:
            unknown = True
            continue
        ev = _located(case, loc)
        if not ev:
            rows.append("- %s (%s)" % (_case_text(case), _no_match(loc)))
        rows += ["- %s (%s)" % (_where(e), _case_text(case)) for e in ev[:3]]
    return rows, (_unknown_note(loc, bool(rows)) if unknown else None)


def _what(ref, title, state):
    """The PR's reference and title, or what is not known of its title."""
    if title:
        return '%s "%s"' % (ref, title)
    return "%s (%s)" % (ref, {"read": "the PR has no title",
                              "unread": "its title could not be read from the forge"}.get(
                                  state, "its title is read from the forge on a later run"))


# What a question says in place of its explanation, while the explanation is not made yet.
_UNEXPLAINED = "What it changed is explained from its diff on a later run."


_WHY_SAID = {
    "sensitive": "It is asked about because a sensitive signal tripped the check and it merged unchanged.",
    "unclear": "It is asked about again: your last answer gave it no clear label.",
}

# What a card says of a call whose explanation has used its tries: it could not be explained, and no later run.
_NOT_EXPLAINED = "What it changed could not be explained from its diff."


def _shown_why(shown):
    """The reason a card's text already gives ("sensitive" or "unclear"), or None."""
    return next((why for why, text in _WHY_SAID.items() if text in (shown or "")), None)


def _touches_text(touches):
    """What a change touches, one line a kind: each path named, or that it touches none."""
    if not touches:
        return "It touches no data, settings, money or deploy path."
    return "It touches:\n" + "\n".join("- %s: %s" % (t["kind"], t["what"]) for t in touches)


def _media_text(ui, media):
    """A UI PR's screenshots and video as the card's text: each one a link (an attachment is named
    as one the check cannot tell apart); the plain line that there are none; or, while they are not
    read yet, that they are read on a later run. Nothing for a PR that changes no UI."""
    if not ui:
        return None
    if media is None:
        return "Its screenshots and video are read from the PR on a later run."
    if not media:
        return "This PR has no screenshots or video."
    return "Screenshots and video in the PR:\n" + "\n".join(
        "- %s%s" % (m["url"], " (an attachment: open it to see whether it is a screenshot or a video)"
                    if m["kind"] == "link" else "") for m in media)


def is_ui(c):
    """Whether a call's PR changes UI: its change has UI files, the paths the ui-no-qa floor names."""
    if ((c.get("signals") or {}).get("ui_files") or 0) > 0:
        return True
    return any(isinstance(f, dict) and f.get("case") == "ui-no-qa" for f in c.get("floors") or [])


def ask(inp):
    """One PR's question: the decision's fields."""
    c, product = inp["call"], inp["product"]
    url = inp.get("url") or ""
    title = _clip(inp.get("title"), 100)
    ref = _ref(c)
    state = inp.get("title_state")
    happened = []
    if url:
        happened.append("Open the PR at the head the check judged (%s): %s" % (c["head"][:12], url))
    happened += [
        "%s. The check said %s." % (_what(ref, title, state), c["call"]),
        _FACT.get(c.get("happened"), "It ended as: %s." % _plain_words(c.get("happened") or "unknown")),
    ]
    explanation = inp.get("explanation")
    if explanation:
        happened.append("What changed: %s" % explanation["explanation"])
        # A touch with no known place is left out, and the list does not say the change touches none.
        if explanation.get("touches") or not explanation.get("unplaced"):
            happened.append(_touches_text(explanation.get("touches") or []))
    elif inp.get("unexplained"):
        happened.append(_NOT_EXPLAINED)
    else:
        happened.append(_UNEXPLAINED)
    media = _media_text(inp.get("ui"), inp.get("media"))
    if media:
        happened.append(media)
    signals, unknown = _signals(c, inp.get("locations"))
    if signals:
        happened.append("Where each signal tripped:\n" + "\n".join(signals))
    if unknown:
        happened.append(unknown)
    if inp.get("why") in _WHY_SAID:
        happened.append(_WHY_SAID[inp["why"]])
    context = "\n\n".join(filter(None, [
        "This is the risk checkpoint's record for %s (%s): it made the call %s on %s."
        % (ref, product, c["call"], "%s, head %s" % (ref, c["head"][:12])),
        "Pick the label that fits. Each button teaches the check what to do next time.",
    ]))
    pr = {"ref": ref, "url": url, "title": title}
    if inp.get("ui") and inp.get("media") is not None:
        pr["media"] = inp["media"]
    return {
        "title": "Risk check: %s at %s" % (ref, c["head"][:12]),
        "choice": "Which label fits this PR? Pick one button.",
        "happened": "\n\n".join(happened),
        "context": context,
        "if_ignored": "Until you answer, this PR stays here and nothing is learned from it.",
        "group_key": "checkpoint-labels:%s" % product,
        "options": [{"label": "%s: %s" % (ref, text), "tradeoff": "", "effect": effect} for text, _, effect in OPTIONS],
        # What happened recommends, where it can: a revert says it should not
        # have merged, a later fix that a person should have looked. A sensitive
        # PR that merged unchanged is his judgement alone: no recommendation.
        "recommended": {"reverted": 3, "hot-fixed": 2}.get(c.get("happened")),
        "prs": [pr],
    }


def call_facts(inp):
    """What a card needs about its call that the card line does not keep: whether
    its signals' locations are read from the diff (needs_location), and why it is
    asked (for a card filed before the card line kept its reason). The input is
     the call as the record holds it, with its outcome and what happened. A list of
     calls gives a list of facts, one run for the lot."""
    if isinstance(inp, list):
        return [call_facts(c) for c in inp]
    step = _decide(inp)
    why = step[1] if step and step[0] == "ask" else None
    return {"location": needs_location(inp), "why": why or _shown_why(inp.get("shown")), "ui": is_ui(inp)}


_REF = re.compile(r"(?:(?P<repo>[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)?))?#(?P<n>[0-9]+)(?:@(?P<h>[0-9a-f]{4,40}))?")
# The PR prefix of a question's option ("widget#12: Land - it was fine").
_OPTION_REF = re.compile(r"^([A-Za-z0-9._/-]+#[0-9]+)\s*:")
_WORD = re.compile(r"\b(land|ask|block|skip|unlabell?ed)\b", re.IGNORECASE)
_FINE = re.compile(r"\b(fine)\b", re.IGNORECASE)
_NEGATION = re.compile(r"(\bnot\b|\bnever\b|\bno\b|n't\b|\bnor\b|\binstead of\b|\brather than\b)[^.;!?]*$",
                       re.IGNORECASE)
_SKIP = ("skip", "unlabeled", "unlabelled")
_CHAIN = re.compile(r"^[\s,/]*(?:or|nor)[\s,/]*$", re.IGNORECASE)


def _unnegated(seg, words):
    """The words of <words> in a segment with no negation before them in their
    clause ("should not be land", "isn't land"), nor joined to a negated one
    by "or"/"nor" ("not land or ask")."""
    found, last, negated = set(), 0, False
    for m in words.finditer(seg):
        gap = seg[last:m.start()]
        negated = bool(_NEGATION.search(gap)) or (negated and bool(_CHAIN.match(gap)))
        if not negated:
            found.add(m.group(1).lower())
        last = m.end()
    return found


def _named_label(seg):
    """The one label a call's segment of the answer clearly gives it, else None:
    land, ask, block or skip, un-negated; two different ones are no label.
    The card's plain "fine" is land when the segment gives no other."""
    found = {"skip" if w in _SKIP else w for w in _unnegated(seg, _WORD)}
    if not found and _unnegated(seg, _FINE):
        return "land"
    return found.pop() if len(found) == 1 else None


# "Confirm the rest": "confirm" or "fine" alone or followed by "all", a comma
# or "except", or text starting "yes" (the card's own "Yes, all fine") - and
# no negation in that leading clause ("confirm nothing, they are all wrong"
# confirms nothing); or "the rest fine" anywhere, as the card teaches
# ("widget#7 block, the rest fine"), un-negated in its own clause.
_CONFIRM_REST = re.compile(r"^(?:yes\b|(?:confirm(?:\s+all)?|(?:all\s+)?fine)\s*(?:[.!]?\s*$|,|\bexcept\b))", re.IGNORECASE)
_CLAUSE_NEGATION = re.compile(r"\b(nothing|none|not|no|never|wrong)\b|n't\b", re.IGNORECASE)
_REST_FINE = re.compile(r"\b(?:all\s+)?(?:the\s+)?(?:rest|others?|everything\s+else)\s+(?:(?:is|are|was|were)\s+)?"
                        r"(?:all\s+)?fine\b", re.IGNORECASE)


def _confirms_rest(text):
    if _CONFIRM_REST.match(text) and not _CLAUSE_NEGATION.search(re.split(r"[,.;:!?\n#]", text, maxsplit=1)[0]):
        return True
    m = _REST_FINE.search(text)
    return bool(m) and not _CLAUSE_NEGATION.search(re.split(r"[,.;:!?\n]", text[:m.start()])[-1])


def answer(inp):
    """The labels an answer gives. An option of a PR's question ("widget#12:
    Land - it was fine" and so on, or the same words without the PR) labels
    the calls of that PR on the card; a PR prefix naming no call on it labels
    nothing and is `unknown`. On a card from before, only the first option
    ("Yes, all fine"; "Confirm all") labels every call with the label its
    outcome stands for. Typed text labels only the
    calls it names, each with the one label its words clearly give it; text
    that confirms the rest (_confirms_rest) also confirms every call it does not
    name. A named call with no clear label stays unlabelled and is reported
    `unclear`; a reference to no call on the card is `unknown`. "Skip this
    card" ("Skip this PR", "Leave them unlabelled") labels none."""
    text, calls = (inp.get("answer") or "").strip(), inp["calls"]
    picked_calls, rest = calls, text
    for prefix in sorted({_ref(c) for c in calls} | {m.group(1) for m in [_OPTION_REF.match(text)] if m}, key=len,
                         reverse=True):
        if text.lower().startswith(prefix.lower() + ":"):
            picked_calls = [c for c in calls if _ref(c).lower() == prefix.lower()]
            rest = text[len(prefix) + 1:].strip()
            break
    low = rest.lower()
    for option, label in OPTION_LABEL.items():
        if low.startswith(option.lower()):
            if not picked_calls:
                return {"labels": [], "skipped": [c["id"] for c in calls], "unclear": [],
                        "unknown": [text.split(":", 1)[0]]}
            if label == "skip":
                return {"labels": [], "skipped": [c["id"] for c in calls], "unclear": [], "unknown": []}
            ids = {c["id"] for c in picked_calls}
            return {"labels": [{"id": c["id"], "label": label} for c in calls if c["id"] in ids],
                    "skipped": [c["id"] for c in calls if c["id"] not in ids], "unclear": [], "unknown": []}
    if low.startswith(("skip this card", "leave them unlabel")):
        return {"labels": [], "skipped": [c["id"] for c in calls], "unclear": [], "unknown": []}
    if _confirms_rest(text):
        picked = {c["id"]: c["outcome"] for c in calls}
    else:
        picked = {c["id"]: None for c in calls}
    # "the rest fine" speaks of the calls not named: it is no part of the one before it
    text = _REST_FINE.sub(lambda m: " " * len(m.group(0)), text)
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


def main(argv):
    ops = {"outcome": outcome, "plan": plan, "ask": ask, "call": call_facts, "answer": answer}
    if len(argv) != 2 or argv[1] not in ops:
        sys.stderr.write("usage: labels.py outcome|plan|ask|call|answer < input.json\n")
        return 2
    json.dump(ops[argv[1]](json.load(sys.stdin)), sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
