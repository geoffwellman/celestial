#!/usr/bin/env python3
"""The risk checkpoint's explanation of a call: what a PR changed, in a few plain
sentences, the paths it touches (each named by its kind), and the screenshots, video
and attachments its description links. Pure: lib/checkpoint.sh reads the diff at the
head the call judged, the PR's description from the forge and the explanation model;
this builds the prompt, reads the model's answer and finds the media.

  explain.py media  < [{number, body, url}, ...]  -> {"<number>": [{kind, url, inline}, ...]}
  explain.py prompt < {row, diff, truncated}      -> the prompt text
  explain.py parse  < {answer, row}               -> {explanation, touches}; status 1 when the answer is unusable

The prompt is tools/checkpoint/explain.txt, then the PR's own text and the check's
signals, then the diff. Secrets never go to the model: every span the checkpoint's own
secret rules match is redacted from the prompt, and the contents of secret-named files
are not sent at all. The answer is read defensively: it is redacted by the same rules,
a touch of a kind it does not name is dropped, and every path a sensitive signal tripped
on is in the touches whether the model named it or not.
"""

import json
import os
import re
import sys
from urllib.parse import urlsplit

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
MAX_TOUCHES = 20
MARKDOWN_MEDIA = re.compile(r"!\[[^\]]*\]\(\s*<?(https?://[^)\s>]+)>?(?:\s+\"[^\"]*\")?\s*\)")
HTML_MEDIA = re.compile(r"<(?:img|video|source)\b[^>]*?\bsrc\s*=\s*[\"'](https?://[^\"']+)[\"']", re.IGNORECASE)
BARE_URL = re.compile(r"https?://[^\s<>\"')\]]+")
VIDEO = re.compile(r"\.(?:mp4|webm|mov)(?:[?#]\S*)?$", re.IGNORECASE)
GIF = re.compile(r"\.gif(?:[?#]\S*)?$", re.IGNORECASE)
ATTACHMENT = re.compile(r"^https://github\.com/user-attachments/assets/", re.IGNORECASE)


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


def _forced(row):
    """The touches every sensitive signal forces, whether the model names them or not: one for each path a
    floor tripped on (its kind, the path and the case), and one for each sensitive signal with no path - a
    floor with no evidence, or a T2 signal the record keeps no place for - naming the signal with no file."""
    out, seen = [], set()

    def add(case, path):
        if (case, path) in seen:
            return
        seen.add((case, path))
        what = "%s (no file)" % L._case_text(case) if path is None else "%s (%s)" % (path, L._case_text(case))
        out.append({"kind": _kind_of(case), "what": what, "path": path})

    floors = [f for f in row.get("floors") or [] if isinstance(f, dict)]
    for floor in floors:
        case = floor.get("case")
        if not _sensitive(case):
            continue
        paths = [_path_text(C._redact(e["file"])) for e in floor.get("evidence") or []
                 if isinstance(e, dict) and isinstance(e.get("file"), str) and e.get("file")]
        if not paths:
            add(case, None)
        for p in paths:
            add(case, p)
    floored = {f.get("case") for f in floors}
    for case in list(row.get("t2_cases") or (row.get("signals") or {}).get("t2_cases") or []):
        if _sensitive(case) and case not in floored:
            add(case, None)
    return out


def parse(answer, row):
    """The explanation and touches an answer gives, checked. The explanation and each touch are redacted
    by the secret rules, then read as plain words; a touch is kept only with a known kind and a line of
    what; every path a sensitive signal tripped on is named in the touches, added first when the model left
    it out. None when the answer holds no explanation."""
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
    explanation = L._clip(C._redact(obj["explanation"]), 600)
    if not explanation:
        return None
    forced = _forced(row)
    touches = [{"kind": t["kind"], "what": t["what"]} for t in forced]
    named = [L._plain_words(t["path"]) for t in forced if t["path"]]
    for t in obj["touches"] if isinstance(obj.get("touches"), list) else []:
        if not (isinstance(t, dict) and t.get("kind") in KINDS and isinstance(t.get("what"), str)):
            continue
        what = L._clip(C._redact(t["what"]), 160)
        if what and not any(n and n in what for n in named):
            touches.append({"kind": t["kind"], "what": what})
    return {"explanation": explanation, "touches": touches[:max(MAX_TOUCHES, len(forced))]}


def main(argv):
    ops = {"media": lambda d: {str(i["number"]): media(i.get("body"), i.get("url")) for i in d},
           "prompt": lambda d: prompt(d["row"], d.get("diff") or "", bool(d.get("truncated"))),
           "parse": lambda d: parse(d.get("answer") or "", d["row"])}
    if len(argv) != 2 or argv[1] not in ops:
        sys.stderr.write("usage: explain.py media|prompt|parse < input.json\n")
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
