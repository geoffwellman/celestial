#!/usr/bin/env python3
"""The risk checkpoint's explanation of a call: what a PR changed, in a few plain
sentences, the paths it touches (each named by its kind), and the screenshots, video
and attachments its description links. Pure: lib/checkpoint.sh reads the diff at the
head the call judged, the PR's description from the forge and the explanation model;
this builds the prompt, reads the model's answer and finds the media.

  explain.py media  < [{number, body}, ...]   -> {"<number>": [{kind, url}, ...]}
  explain.py prompt < {row, diff, truncated}  -> the prompt text
  explain.py parse  < {answer, row}           -> {explanation, touches}; status 1 when the answer is unusable

The prompt is tools/checkpoint/explain.txt, then the PR's own text and the check's
signals, then the diff. The answer is read defensively: a touch of a kind it does not
name is dropped, and every path a sensitive signal tripped on is in the touches whether
the model named it or not.
"""

import json
import os
import re
import sys

import labels as L

KINDS = ("data", "settings", "money", "deploy")
# The signals every path of which an explanation must name: money, privacy, secret and shipping floors.
SENSITIVE = ("money-", "privacy-", "access-secret", "ship-")
PROMPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "explain.txt")
MAX_MEDIA = 12
MAX_TOUCHES = 20
MARKDOWN_MEDIA = re.compile(r"!\[[^\]]*\]\(\s*<?(https?://[^)\s>]+)>?(?:\s+\"[^\"]*\")?\s*\)")
HTML_MEDIA = re.compile(r"<(?:img|video|source)\b[^>]*?\bsrc\s*=\s*[\"'](https?://[^\"']+)[\"']", re.IGNORECASE)
BARE_URL = re.compile(r"https?://[^\s<>\"')\]]+")
VIDEO = re.compile(r"\.(?:mp4|webm|mov)(?:[?#]\S*)?$", re.IGNORECASE)
GIF = re.compile(r"\.gif(?:[?#]\S*)?$", re.IGNORECASE)
ATTACHMENT = re.compile(r"^https://github\.com/user-attachments/assets/", re.IGNORECASE)


def media(body):
    """The screenshots, video and attachments a PR's description links, in the order it
    links them. A markdown image or an <img>/<video> source is the PR's own picture (video
    by its extension, else an image). A bare link is video by its extension, an image when
    it is a gif, and an attachment when GitHub hosts it (its address does not say what it
    shows). Only https addresses, each once, at most MAX_MEDIA."""
    found, seen = [], set()

    def add(pos, url, kind):
        url = url.rstrip(".,;:!?")
        if url in seen or not url.startswith("https://"):
            return
        seen.add(url)
        found.append((pos, {"kind": kind, "url": url}))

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


def prompt(row, diff, truncated):
    """The model's prompt for one call: the instructions, the PR's own text and the check's
    signals, then the diff at the head the call judged."""
    with open(PROMPT, encoding="utf-8") as f:
        head = f.read().rstrip()
    parts = [
        head,
        "",
        "Pull request: %s - %s" % (L._ref(row), L._plain_words(row.get("title") or "") or "(no title)"),
        "Its description starts: %s" % (L._plain_words(row.get("summary") or "") or "(no description)"),
        "The risk check's signals, and where they tripped:",
        *_signals_text(row),
        "",
        "The diff below is cut short at its size limit." if truncated else "The diff below is whole.",
        "DIFF:",
        diff.rstrip("\n"),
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


def _sensitive_touches(row):
    """One touch for every path a sensitive signal tripped on: its kind, the path and the case it tripped."""
    out = []
    for floor in row.get("floors") or []:
        case = floor.get("case") if isinstance(floor, dict) else None
        if not isinstance(case, str) or not case.startswith(SENSITIVE):
            continue
        for e in floor.get("evidence") or []:
            file = e.get("file") if isinstance(e, dict) else None
            if isinstance(file, str) and file:
                path = _path_text(file)
                out.append({"kind": _kind_of(case), "what": "%s (%s)" % (path, L._case_text(case)), "path": path})
    return out


def parse(answer, row):
    """The explanation and touches an answer gives, checked. The explanation is its text as plain
    words; a touch is kept only with a known kind and a line of what; every path a sensitive signal
    tripped on is named in the touches, added first when the model left it out. None when the answer
    holds no explanation."""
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
    explanation = L._clip(obj["explanation"], 600)
    if not explanation:
        return None
    sensitive = _sensitive_touches(row)
    touches = [{"kind": t["kind"], "what": t["what"]} for t in sensitive]
    named = [L._plain_words(t["path"]) for t in sensitive]
    for t in obj["touches"] if isinstance(obj.get("touches"), list) else []:
        if not (isinstance(t, dict) and t.get("kind") in KINDS and isinstance(t.get("what"), str)):
            continue
        what = L._clip(t["what"], 160)
        if what and not any(n and n in what for n in named):
            touches.append({"kind": t["kind"], "what": what})
    return {"explanation": explanation, "touches": touches[:max(MAX_TOUCHES, len(sensitive))]}


def main(argv):
    ops = {"media": lambda d: {str(i["number"]): media(i.get("body")) for i in d},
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
