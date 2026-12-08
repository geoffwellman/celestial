#!/usr/bin/env python3
"""The risk checkpoint's labels: what happened to each call, the daily card
that asks the owner to confirm it, and his answer read back as labels. Pure:
lib/checkpoint.sh reads the forge, git and the mailbox and writes the record;
this only computes. The counts the labels give the gate are gate.py's.

  labels.py outcome < input.json  -> the outcome a call's PR came to
  labels.py card    < input.json  -> the decision card's fields
  labels.py answer  < input.json  -> the labels an answer gives

OUTCOME (factory plan 3.5): landed as it was -> land; changes asked for after
the call, or a later head landed -> ask; closed, or a revert of its merge
within 14 days -> block. A PR still open has no outcome yet. A landed one's
outcome is final 14 days after it landed; until then a revert can still turn
it into block, which is recorded as a later outcome line.

CARD: the calls made before the card's day that have an outcome, landed ones
included. What the owner reads is in plain words: one sentence with the
counts, then the PRs grouped by what the check would have done and what
happened - anything unusual (reverted, closed, merged after changes, asked
again) in named groups first, the ones the check would have let through and
that merged unchanged as one line of refs. Confirming gives each call the
label its outcome stands for. A call already on a card comes back on a later
one only when its outcome changed since (a revert: `relabel`) or the answer
gave it no clear label (`again`). The body fits what Focus Flow shows of a
card (CARD_MAX): titles are cut, then the reasons dropped, then each group
is one line; calls that still do not fit are left off the card (`shown`
names the ones on it) and wait for the next. A PR's title is shown as plain
words only (_plain_words): it is text from outside.
"""

import json
import re
import sys
import unicodedata
from datetime import datetime, timedelta, timezone

REVERT_DAYS = 14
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


def _line(c):
    """One call in full, for the card's `context`: the head, the score and the rule ids."""
    floors = ", ".join(f.get("case", "") if isinstance(f, dict) else f for f in c.get("floors") or []) or "no floor"
    note = ""
    if c.get("relabel"):
        r = c["relabel"]
        note = (" (asked again: on the %s card it was %s, prefilled %s%s, and it has since been %s; this "
                "label replaces any earlier one)"
                % (r.get("card_day"), r.get("happened"), r.get("outcome"),
                   ", and you labelled it %s" % r["label"] if r.get("label") else "", c["happened"]))
    elif c.get("again"):
        note = " (asked again: your last answer gave it no clear label)"
    return ("%s at %s: called %s (score %s; %s); %s - prefilled %s%s"
            % (_ref(c), c["head"][:12], c["call"], c.get("score"), floors, c["happened"], c["outcome"], note))


# WHAT THE OWNER READS, IN PLAIN WORDS. Focus Flow shows a card's body as
# markdown and the dashboard as text with its line breaks, so the body is
# written to read as both: a blank line between groups, a "- " row a PR.
CARD_MAX = 2000  # what Focus Flow shows of a body: what happened, the choice, if ignored (lib/decide_bridge.sh)
_RANK = {"land": 0, "ask": 1, "block": 2}
_HEAD = {"block": "Would have BLOCKED", "ask": "Would have ASKED you first", "land": "Would have let through"}
_WOULD = {"block": "would have blocked it", "ask": "would have asked you first", "land": "would have let it through"}
_COUNT = {"block": "blocked %d", "ask": "asked you first on %d", "land": "let %d through"}
_WENT = {"landed unchanged": "merged without changes", "landed after changes": "merged after changes",
         "closed": "was closed without merging", "reverted": "was reverted after merging"}
_SAID = {"land": "fine", "ask": "ask", "block": "block"}
_UNUSUAL = {"relabel": "Asked again after a revert", "again": "Asked again, your last answer was unclear",
            "reverted": "Reverted after merging", "closed": "Closed without merging",
            "landed after changes": "Merged after changes"}
_ORDER = tuple(_UNUSUAL) + ("block", "ask", "land")
_MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
# A row's title is cut to this many characters and its reasons kept or not:
# the first that fits is used - the longest titles with the reasons (60 down
# to 40), then without them (60 down to 24). () is each group that merged
# unchanged as one line of refs, the unusual ones still a row a PR; None is
# every group so.
_FITS = (tuple((n, True) for n in range(60, 36, -4)) + tuple((n, False) for n in range(60, 20, -4)) + ((), None))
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


def _day(s):
    try:
        d = datetime.strptime(s, "%Y-%m-%d")
    except (TypeError, ValueError):
        return str(s)
    return "%d %s" % (d.day, _MONTHS[d.month - 1])


def _join(parts):
    return parts[0] if len(parts) == 1 else ", ".join(parts[:-1]) + " and " + parts[-1]


# A PR'S TITLE IS TEXT FROM OUTSIDE: anyone who can open a PR writes it, and
# the card shows it where markdown is rendered (Focus Flow) and where a URL
# becomes a link (the dashboard). So it is shown as plain words: no control
# or format character (an escape sequence, a right-to-left override, a
# zero-width space), no markdown or HTML character, no URL scheme, and no
# leading dash.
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
    """The title <s> as plain words on one line, at most <n> characters: cut at
    a word when one ends in its second half. Empty when it has no words."""
    s = _plain_words(s or "")
    if len(s) <= n:
        return s
    cut = s[:n - 1]
    if s[n - 1] != " " and cut.rfind(" ") >= n // 2:
        cut = cut[:cut.rfind(" ")]
    return cut.rstrip(" ,;:-") + "…"


def _went(happened, n=1):
    v = _WENT.get(happened, happened)
    return v.replace("was ", "were ", 1) if n > 1 else v


def _why(c):
    """Why the check would have stopped it: the rules that fired, else its strongest signals."""
    if c["call"] == "land":
        return ""
    names = []
    for f in c.get("floors") or []:
        case, title = (f.get("case"), f.get("title")) if isinstance(f, dict) else (f, None)
        names.append(_PLAIN.get(case) or title or str(case).replace("-", " "))
    if not names:
        names = [_PLAIN.get(s) or str(s).replace("-", " ") for s in c.get("signals") or []]
    names = list(dict.fromkeys(names))
    if len(names) > 3:
        names = names[:2] + ["%d more" % (len(names) - 2)]
    return ", ".join(names)


def _group(c):
    if c.get("relabel"):
        return "relabel"
    if c.get("again"):
        return "again"
    return c["happened"] if c["happened"] in _UNUSUAL else c["call"]


def _before(c):
    r = c["relabel"]
    return ("on the %s card it had %s%s"
            % (_day(r.get("card_day")), _went(r.get("happened")).replace("was ", "been ", 1),
               ' and you answered "%s"' % _SAID[r["label"]] if r.get("label") in _SAID else ""))


def _refs(calls):
    """One line of refs: repo#n, then #n while the repo stays the same."""
    out, last = [], None
    for c in calls:
        out.append(_ref(c) if c["repo"] != last else "#%s" % c["pr"])
        last = c["repo"]
    return ", ".join(out)


def _row(c, g, cap, why):
    title = _clip(c.get("title"), cap)
    s = "- " + _ref(c) + (" " + title if title else "")
    w = _why(c) if why else ""
    if g not in _UNUSUAL:
        return s + (" - " + w if w else "")
    tail = _WOULD[c["call"]] + (" (%s)" % w if w else "")
    if g == "again":
        tail += "; it " + _went(c["happened"])
    elif g == "relabel":
        tail += "; " + _before(c)
    return s + " - " + tail


def _body(lead, groups, fit, note=""):
    """The lead, then a block a group, then the note. `fit` shortens the rows of
    the groups that merged unchanged; an unusual group's rows keep their reasons."""
    blocks = [lead]
    for g, rows in groups:
        n = len(rows)
        if g in _UNUSUAL:
            head, cap, why = "%s - %d" % (_UNUSUAL[g], n), 40, True
        else:
            head = "%s - %d, %smerged without changes" % (_HEAD[g], n, "all " if n > 1 else "")
            cap, why = fit or (0, False)
        if fit is None or g == "land" or (not fit and g not in _UNUSUAL):
            blocks.append("%s: %s" % (head, _refs(rows)))
        else:
            blocks.append("\n".join([head + ":"] + [_row(c, g, cap, why) for c in rows]))
    return "\n\n".join(blocks + ([note] if note else []))


def _one(c):
    """A card of one PR is a sentence, not a table."""
    w, title = _why(c), _clip(c.get("title"), 80)
    s = ("The risk check only watches for now; it stopped nothing. On %s%s it %s%s, and the PR %s."
         % (_ref(c), ' "%s"' % title if title else "", _WOULD[c["call"]],
            " (%s)" % w if w else "", _went(c["happened"])))
    if c.get("relabel"):
        s += " Asked again: %s. Your new answer replaces that one." % _before(c)
    elif c.get("again"):
        s += " Asked again: your last answer about it was unclear."
    return s


def card(inp):
    """The card's fields, and `shown`: the ids of the calls on it. THE OWNER
    LABELS ONLY WHAT HE IS SHOWN: when even one line a group is longer than
    Focus Flow shows, the card holds the oldest calls that fit and says how
    many wait for the next card - the caller puts only the shown on it."""
    calls, product, day = inp["calls"], inp["product"], inp["day"]
    fields, fits = _card(calls, product, day, 0)
    if not fits:
        lo, hi = 1, len(calls) - 1
        while lo < hi:  # the most calls, oldest first, whose card fits
            mid = (lo + hi + 1) // 2
            lo, hi = (mid, hi) if _card(calls[:mid], product, day, len(calls) - mid)[1] else (lo, mid - 1)
        calls = calls[:lo]
        fields = _card(calls, product, day, len(inp["calls"]) - lo)[0]
    return dict(fields, shown=[c["id"] for c in calls])


def _card(calls, product, day, held):
    """The fields of a card of these calls, and whether its body fits; `held`
    more calls wait for the next card."""
    n = len(calls)
    note = ("%d more %s for the next card." % (held, "PR waits" if held == 1 else "PRs wait")) if held else ""
    days = sorted({c["day"] for c in calls})
    span = days[0] if len(days) == 1 else "%s to %s" % (days[0], days[-1])
    plural = "call" if n == 1 else "calls"
    plain = all(c["happened"] == "landed unchanged" for c in calls)
    newest = sorted(calls, key=lambda c: (c["repo"], -int(c["pr"])))  # a repo together, its newest PR first
    groups = [(g, [c for c in newest if _group(c) == g]) for g in _ORDER]
    groups = [(g, rows) for g, rows in groups if rows]
    ref = _ref(groups[0][1][0])  # the card's first row: the example its hint names
    if n == 1:
        choice = ("%s\nTo say otherwise, type e.g. \"%s block\" (block, ask or fine)."
                  % ("Was that merge fine as it went?" if plain else "Did that PR end as it should have?", ref))
    else:
        choice = ("%s\nTo answer one by one, type e.g. \"%s block, the rest fine\" (block, ask or fine for each)."
                  % ("Were these %d merges fine as they went?" % n if plain
                     else "Did these %d PRs end as they should have?" % n, ref))
    ignored = ("Nothing is learned from this PR, and it is not asked again." if n == 1
               else "Nothing is learned from these PRs, and they are not asked again.")
    if any(c.get("relabel") for c in calls):
        ignored += " A PR asked again after a revert keeps the answer you gave before, if any."
    room = CARD_MAX - 28 - len(choice) - len(ignored)
    if n == 1:
        happened = _one(calls[0]) + (" " + note if note else "")
    else:
        when = _day(days[0]) if len(days) == 1 else (
            "%d to %s" % (int(days[0][8:10]), _day(days[-1])) if days[0][:7] == days[-1][:7]
            else "%s to %s" % (_day(days[0]), _day(days[-1])))
        went = {}
        for c in calls:
            went[c["happened"]] = went.get(c["happened"], 0) + 1
        lead = ("The risk check only watches for now; it stopped nothing. On %d %s PRs from %s it would have %s. %s."
                % (n, product, when,
                   _join([_COUNT[k] % sum(c["call"] == k for c in calls) for k in ("block", "ask", "land")
                          if any(c["call"] == k for c in calls)]),
                   ("Both" if n == 2 else "All %d" % n) + " merged without changes" if plain
                   else _join(["%d %s" % (went[h], _went(h, went[h])) for h in _WENT if h in went]
                              + ["%d %s" % (went[h], h) for h in went if h not in _WENT])))
        for fit in _FITS:
            happened = _body(lead, groups, fit, note)
            if len(happened) <= room:
                break
    cautious = sum(_RANK[c["call"]] > _RANK[c["outcome"]] for c in calls)
    easy = sum(_RANK[c["call"]] < _RANK[c["outcome"]] for c in calls)
    learns = _join([p for p in ("too cautious %s" % ("here" if n == 1 else "on %d" % cautious) if cautious else "",
                                "right %s" % ("here" if n == 1 else "on %d" % (n - cautious - easy))
                                if n - cautious - easy else "",
                                "too easy %s" % ("here" if n == 1 else "on %d" % easy) if easy else "") if p])
    if not plain:
        learns += "; merged after changes counts as should have asked, closed or reverted as should have blocked"
    how = ("Option 1 gives every call the label its outcome stands for: landed unchanged is land (typed: "
           "\"fine\" or \"land\"), landed after changes is ask, closed or reverted is block. Typed text labels "
           "only the calls it names, with the label it gives each: \"%s block, %s ask\" labels those two and "
           "leaves the rest unlabelled. \"the rest fine\" anywhere, or text starting \"yes\", \"fine\" or "
           "\"confirm\" (alone, or followed by \"all\", a comma or \"except\"), gives the rest theirs too: "
           "\"confirm, except %s block, %s skip\" (\"confirm nothing\" confirms nothing). A call named "
           "without a clear land, ask or block (\"not land\" is not a label) stays unlabelled and is asked "
           "again on the next card. A landed PR can still be reverted for 14 days; if it is, it comes back on "
           "a later card on its own, to be labelled again."
           % (ref, _ref(calls[-1]), ref, _ref(calls[-1])))
    return {
        "title": "Risk check review, %s: %d %s %s" % (_day(day), n, product, "PR" if n == 1 else "PRs"),
        "choice": choice,
        "happened": happened,
        "context": "The risk checkpoint (record-only) made %d %s on %s's PRs (%s), each prefilled with what has "
                   "happened to that head so far.\n%s\n%s Only labelled calls count toward the gate that lets "
                   "this product's checkpoint leave record-only (50 matches, few cautious misses)."
                   % (n, plural, product, span, "\n".join(_line(c) for c in calls), how),
        "if_ignored": ignored,
        "group_key": "checkpoint-labels:%s" % product,
        "options": [
            {"label": "Yes, as shown" if not plain else "Yes, fine" if n == 1 else "Yes, all fine", "tradeoff": "",
             "effect": "the check learns it was %s" % learns},
            {"label": "Skip this card", "tradeoff": "",
             "effect": "nothing is learned from %s" % ("this PR, and it is not asked again" if n == 1
                                                       else "these PRs, and they are not asked again")},
        ],
        "recommended": 1,
    }, len(happened) <= room


_REF = re.compile(r"(?:(?P<repo>[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)?))?#(?P<n>[0-9]+)(?:@(?P<h>[0-9a-f]{4,40}))?")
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
    """The labels an answer gives. Only the first option ("Yes, all fine";
    "Confirm all" on a card from before) labels every call with the label its
    outcome stands for. Typed text labels only the calls it names, each with
    the one label its words clearly give it; text that confirms the rest
    (_confirms_rest: "confirm", "yes ...", "fine", "... the rest fine") also
    confirms every call it does not name. A named call with no clear label
    stays unlabelled and is reported `unclear`; a reference to no call on the
    card is `unknown`. "Skip this card" ("Leave them unlabelled") labels none."""
    text, calls = (inp.get("answer") or "").strip(), inp["calls"]
    low = text.lower()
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
    ops = {"outcome": outcome, "card": card, "answer": answer}
    if len(argv) != 2 or argv[1] not in ops:
        sys.stderr.write("usage: labels.py outcome|card|answer < input.json\n")
        return 2
    json.dump(ops[argv[1]](json.load(sys.stdin)), sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
