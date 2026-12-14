#!/usr/bin/env python3
"""The risk checkpoint's explanation of a call: what a PR changed, in a few plain
sentences, the paths it touches (each named by its kind), and the screenshots, video
and attachments its description links. Pure: lib/checkpoint.sh reads the diff at the
head the call judged, the PR's description from the forge and the explanation model;
this builds the prompt, reads the model's answer and finds the media.

  explain.py media  < [{number, body, url}, ...]  -> {"<number>": [{kind, url, inline}, ...]}
  explain.py prompt < {row, diff, truncated}      -> the prompt text
  explain.py parse  < {answer, row}               -> {explanation, touches}; status 1 when the answer is unusable
  explain.py added  < {paths, pr_url, head}       -> [{kind, url, inline}, ...]: the images and video a PR adds, at its head

The prompt is tools/checkpoint/explain.txt, then the PR's own text and the check's
signals, then the diff. Secrets never go to the model: every span the checkpoint's own
secret rules match is redacted from the prompt, and the contents of secret-named files
are not sent at all. The answer is read defensively: it is redacted by the same rules,
a touch of a kind it does not name is dropped, and every path a sensitive signal tripped
on is in the touches whether the model named it or not.
The explanation is whole sentences about the change (_explanation): at most MAX_EXPLANATION characters, cut only at a sentence end.
"""

import json
import os
import re
import sys
from urllib.parse import quote, urlsplit

import checkpoint as C
import labels as L

KINDS = ("data", "settings", "money", "deploy")
# The signals a path of which an explanation must name: the families whose touches the card shows.
SENSITIVE = ("money-", "privacy-", "access-", "data-", "msg-", "contract-", "ship-")
# Files whose contents never go to the model: environment and secrets files (the checkpoint's
# access-secrets names) and key files.
SECRET_FILE = re.compile(r"(?:^|/)(?:\.env(?:\.[^/]*)?|\.dev\.vars[^/]*|[^/]+\.env|secrets?\.(?:ya?ml|json|toml)"
                         r"|[^/]+\.(?:pem|key|p12|pfx)|id_(?:rsa|ed25519|ecdsa|dsa)(?:\.pub)?)$", re.I)
DIFF_HEADER = re.compile(r'^diff --git "?a/(.*?)"? "?b/(.*?)"?$')
PROMPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "explain.txt")
MAX_MEDIA = 12
MAX_MODEL_TOUCHES = 5
MARKDOWN_MEDIA = re.compile(r"!\[[^\]]*\]\(\s*<?(https?://[^)\s>]+)>?(?:\s+\"[^\"]*\")?\s*\)")
HTML_MEDIA = re.compile(r"<(?:img|video|source)\b[^>]*?\bsrc\s*=\s*[\"'](https?://[^\"']+)[\"']", re.IGNORECASE)
BARE_URL = re.compile(r"https?://[^\s<>\"')\]]+")
VIDEO = re.compile(r"\.(?:mp4|webm|mov)(?:[?#]\S*)?$", re.IGNORECASE)
GIF = re.compile(r"\.gif(?:[?#]\S*)?$", re.IGNORECASE)
ATTACHMENT = re.compile(r"^https://github\.com/user-attachments/assets/", re.IGNORECASE)
MAX_EXPLANATION = 900
# A sentence that reads the diff rather than the change ("The diff is whole...", "From the diff...", "Note: ...") and
# one that speaks in the first person ("I read ..."): dropped from an explanation. "The diff adds a table" is about
# the change, and kept.
READING = re.compile(r"^(?:the diff (?:is|was|looks|seems|appears|reads|shows that)\b|from the diff\b|note:)", re.IGNORECASE)
FIRST_PERSON = re.compile(r"^I\s")
SENTENCE_END = re.compile(r"(?<=[.?])\s+")
LEADING_YOUR = re.compile(r"^(your)(?=\s+(?:PR|change)\b)", re.IGNORECASE)
# The model's additions are not touches when they are tests, fakes, fixtures or a PR's evidence (screenshots, video).
NOT_A_TOUCH = re.compile(r"(?:^|/)(?:tests?|__tests__|__mocks__|fixtures?|evidence|screenshots?)/|\.(?:test|spec)\.[^/]*$"
                         r"|fake|\.(?:png|jpe?g|gif|webp|mp4|webm|mov)$", re.IGNORECASE)
IMAGE_FILE = re.compile(r"\.(?:png|jpe?g|gif|webp)$", re.IGNORECASE)
PR_PATH = re.compile(r"^/([^/]+)/([^/]+)/(?:pull|pulls)/[0-9]+")


def _inline(url, own_host):
    """Whether a media address is shown inline: GitHub's own attachments, GitHub's image hosts, and the
    forge host the PR itself lives on. Any other address is a plain link, never loaded."""
    p = urlsplit(url)
    host = (p.hostname or "").lower()
    if host == "github.com":
        return p.path.lower().startswith("/user-attachments/assets/")
    return host.endswith(".githubusercontent.com") or (bool(own_host) and host == own_host)


def media(body, own_url=""):
    """The screenshots, video and attachments a PR's description links, in the order it
    links them. A markdown image or an <img>/<video> source is the PR's own picture (video
    by its extension, else an image). A bare link is video by its extension, an image when
    it is a gif, and an attachment when GitHub hosts it (its address does not say what it
    shows). Only https addresses, each once, at most MAX_MEDIA. Each says whether it is shown
    inline (_inline)."""
    found, seen = [], set()
    own_host = (urlsplit(own_url or "").hostname or "").lower()

    def add(pos, url, kind):
        url = url.rstrip(".,;:!?")
        if url in seen or not url.startswith("https://"):
            return
        seen.add(url)
        found.append((pos, {"kind": kind, "url": url, "inline": _inline(url, own_host)}))

    text = body or ""
    for rx in (MARKDOWN_MEDIA, HTML_MEDIA):
        for m in rx.finditer(text):
            add(m.start(), m.group(1), "video" if VIDEO.search(m.group(1)) else "image")
    for m in BARE_URL.finditer(text):
        url = m.group(0).rstrip(".,;:!?")
        if VIDEO.search(url):
            add(m.start(), url, "video")
        elif GIF.search(url):
            add(m.start(), url, "image")
        elif ATTACHMENT.match(url):
            add(m.start(), url, "link")
    return [item for _, item in sorted(found, key=lambda f: f[0])][:MAX_MEDIA]


def _signals_text(row):
    rows = []
    for floor in row.get("floors") or []:
        if not isinstance(floor, dict):
            continue
        case = floor.get("case") or "?"
        evidence = [e for e in (floor.get("evidence") or []) if isinstance(e, dict)][:3]
        if not evidence:
            rows.append("- %s" % L._case_text(case))
        rows += ["- %s: %s" % (L._case_text(case), L._where(e)) for e in evidence]
    return rows or ["- none that the check could locate"]


def _withheld(diff):
    """The diff as the model may see it: the contents of each secret-named file left out (its header and a
    line that says so), and every line redacted by the checkpoint's secret rules."""
    out, skip = [], False
    for line in diff.split("\n"):
        m = DIFF_HEADER.match(line)
        if m:
            skip = any(SECRET_FILE.search(p) for p in m.groups() if p)
            out.append(line)
            if skip:
                out.append("(contents not sent)")
            continue
        if not skip:
            out.append(C._redact(line))
    return "\n".join(out)


def prompt(row, diff, truncated):
    """The model's prompt for one call: the instructions, the PR's own text and the check's
    signals, then the diff at the head the call judged. Nothing in it is a secret the scanner reads."""
    with open(PROMPT, encoding="utf-8") as f:
        head = f.read().rstrip()
    title = L._plain_words(C._redact(row.get("title") or "")) or "(no title)"
    summary = L._plain_words(C._redact(row.get("summary") or "")) or "(no description)"
    parts = [
        head,
        "",
        "Pull request: %s - %s" % (L._ref(row), title),
        "Its description starts: %s" % summary,
        "The risk check's signals, and where they tripped:",
        *_signals_text(row),
        "",
        "The diff below is cut short at its size limit." if truncated else "The diff below is whole.",
        "DIFF:",
        _withheld(diff.rstrip("\n")),
    ]
    return "\n".join(parts) + "\n"


def _strip_fence(text):
    s = text.strip()
    s = re.sub(r"^```[A-Za-z]*\s*", "", s)
    return re.sub(r"\s*```$", "", s)


def _kind_of(case):
    if case.startswith("money-"):
        return "money"
    if case == "ship-infra":
        return "deploy"
    if case.startswith(("data-", "privacy-", "msg-", "contract-")):
        return "data"
    return "settings"


def _path_text(s):
    """A path or setting as it is written: printable, single-spaced, at most 160 characters. Plain
    words would drop its punctuation and underscores, so a path keeps them."""
    s = " ".join("".join(ch if ch.isprintable() else " " for ch in s).split())
    return s if len(s) <= 160 else s[:157] + "..."


def _sensitive(case):
    return isinstance(case, str) and case.startswith(SENSITIVE)


def _located(row, case):
    """The places a signal's read from the diff gives (its file, line and matched text), when the diff was read."""
    loc = row.get("locations") if isinstance(row.get("locations"), dict) else {}
    if loc.get("state") != "read" or not isinstance(loc.get("cases"), dict):
        return []
    return [e for e in loc["cases"].get(case) or []
            if isinstance(e, dict) and isinstance(e.get("file"), str) and e.get("file")]


def _named(case, e):
    """A signal as its touch names it: its matched text and where the diff shows it."""
    where = _path_text(C._redact(e["file"]))
    if e.get("line") is not None:
        where += " line %s" % e["line"]
    match = L._plain_words(C._redact(e["match"])) if isinstance(e.get("match"), str) else ""
    if match:
        return '%s - matched "%s" in %s' % (L._case_text(case), match, where)
    return "%s - in %s" % (L._case_text(case), where)


def _forced(row):
    """The touches every sensitive signal forces, whether the model names them or not: one for each path a floor
    tripped on (its kind, the path and the case). A sensitive signal with no path of its own (a floor with no file,
    or a T2 signal the record keeps no place for) is named with the matched text and place the diff shows for it when
    it does; it is listed as no touch when its kind already has a tripped path, and when nothing is known of it.
    Returns the touches and whether some sensitive signal has no known place."""
    out, seen, unplaced = [], set(), False

    def add(case, path, what):
        if (case, path) in seen:
            return
        seen.add((case, path))
        out.append({"kind": _kind_of(case), "what": what, "path": path})

    def place(case):
        found = _located(row, case)[:3]
        for e in found:
            add(case, _path_text(C._redact(e["file"])), _named(case, e))
        return not found

    floors = [f for f in row.get("floors") or [] if isinstance(f, dict) and _sensitive(f.get("case"))]
    for floor in floors:
        case = floor.get("case")
        for e in floor.get("evidence") or []:
            if isinstance(e, dict) and isinstance(e.get("file"), str) and e.get("file"):
                p = _path_text(C._redact(e["file"]))
                add(case, p, "%s (%s)" % (p, L._case_text(case)))
    pathed = {t["kind"] for t in out}
    floored = {f.get("case") for f in floors}
    bare = [f.get("case") for f in floors
            if not any(isinstance(e, dict) and e.get("file") for e in f.get("evidence") or [])]
    bare += [c for c in list(row.get("t2_cases") or (row.get("signals") or {}).get("t2_cases") or [])
             if _sensitive(c) and c not in floored]
    for case in bare:
        if _kind_of(case) not in pathed:
            unplaced = place(case) or unplaced
    return out, unplaced


def _explanation(text):
    """The explanation an answer gives: its whole sentences about the change. A sentence that reads the diff or
    speaks in the first person is dropped; a leading "Your PR" or "your change" reads as the change itself ("This PR",
    "this change"). The sentences kept are the first that fit within MAX_EXPLANATION characters: a sentence is never
    cut, and nothing is added - except a first sentence longer than the whole allowance on its own, which is cut at
    its last word that fits and ends with an ellipsis, so the call is not failed for it. Empty when no sentence is left."""
    sentences = [s for s in SENTENCE_END.split(L._plain_words(C._redact(text))) if s]
    kept = [s for s in sentences if not (READING.match(s) or FIRST_PERSON.match(s))]
    if not kept:
        return ""
    kept[0] = LEADING_YOUR.sub(lambda m: "This" if m.group(1)[0] == "Y" else "this", kept[0], count=1)
    if len(kept[0]) > MAX_EXPLANATION:
        return kept[0][:MAX_EXPLANATION - 1].rsplit(" ", 1)[0].rstrip(",;:") + "…"
    out = []
    for s in kept:
        if len(" ".join(out + [s])) > MAX_EXPLANATION:
            break
        out.append(s)
    return " ".join(out)


def parse(answer, row):
    """The explanation and touches an answer gives, checked. The explanation is whole sentences about the change
    (_explanation). Each touch is redacted by the secret rules, then read as plain words; a touch is kept only with a
    known kind and a line of what, and not when it names a test, a fake, a fixture or evidence. The paths a sensitive
    signal tripped on come first, always; then at most MAX_MODEL_TOUCHES the model adds, in its own order. "unplaced"
    says a sensitive signal has no known place, so no touch is listed for it. None when the answer holds no explanation."""
    text = _strip_fence(answer or "")
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end < start:
        return None
    try:
        obj = json.loads(text[start:end + 1])
    except ValueError:
        return None
    if not isinstance(obj, dict) or not isinstance(obj.get("explanation"), str):
        return None
    explanation = _explanation(obj["explanation"])
    if not explanation:
        return None
    forced, unplaced = _forced(row)
    touches = [{"kind": t["kind"], "what": t["what"]} for t in forced]
    named = [L._plain_words(t["path"]) for t in forced if t["path"]]
    added = 0
    for t in obj["touches"] if isinstance(obj.get("touches"), list) else []:
        if added == MAX_MODEL_TOUCHES:
            break
        if not (isinstance(t, dict) and t.get("kind") in KINDS and isinstance(t.get("what"), str)):
            continue
        what = L._clip(C._redact(t["what"]), 160)
        if not what or NOT_A_TOUCH.search(what) or any(n and n in what for n in named):
            continue
        touches.append({"kind": t["kind"], "what": what})
        added += 1
    return {"explanation": explanation, "touches": touches, "unplaced": unplaced}


def added_media(paths, pr_url, head):
    """The screenshots and video a PR adds: each image or video file among the files it adds at its head, linked to
    the forge's own page for that file at that head (GitHub's blob, the forge's src at the commit), with the PR
    address's own scheme (the box's Forgejo is plain http). Shown as links, not inline: a private repo's file needs
    the owner's forge login, which a page on the dashboard cannot send for an image, while a click to the forge can.
    Nothing when the PR's address or its head is not known; at most MAX_MEDIA, each path once."""
    url = urlsplit(pr_url or "")
    m = PR_PATH.match(url.path or "")
    if url.scheme not in ("https", "http") or not url.hostname or not m or not head:
        return []
    base, owner, repo, at = url.scheme + "://" + url.netloc.lower(), m.group(1), m.group(2), quote(head, safe="")
    out, seen = [], set()
    for path in paths:
        if not isinstance(path, str) or path in seen or not (IMAGE_FILE.search(path) or VIDEO.search(path)):
            continue
        seen.add(path)
        file = quote(path, safe="/")
        if url.hostname.lower() == "github.com":
            link = "%s/%s/%s/blob/%s/%s" % (base, owner, repo, at, file)
        else:
            link = "%s/%s/%s/src/commit/%s/%s" % (base, owner, repo, at, file)
        out.append({"kind": "video" if VIDEO.search(path) else "image", "url": link, "inline": False})
    return out[:MAX_MEDIA]


def main(argv):
    ops = {"media": lambda d: {str(i["number"]): media(i.get("body"), i.get("url")) for i in d},
           "prompt": lambda d: prompt(d["row"], d.get("diff") or "", bool(d.get("truncated"))),
           "parse": lambda d: parse(d.get("answer") or "", d["row"]),
           "added": lambda d: added_media(d.get("paths") or [], d.get("pr_url") or "", d.get("head") or "")}
    if len(argv) != 2 or argv[1] not in ops:
        sys.stderr.write("usage: explain.py media|prompt|parse|added < input.json\n")
        return 2
    out = ops[argv[1]](json.load(sys.stdin))
    if out is None:
        return 1
    if argv[1] == "prompt":
        sys.stdout.write(out)
    else:
        json.dump(out, sys.stdout, separators=(",", ":"))
        sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
