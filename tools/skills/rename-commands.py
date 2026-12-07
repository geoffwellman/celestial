#!/usr/bin/env python3
"""Rewrite old `cel` command names to the new ones in a tree of skills
(default ~/.omp/agent/managed-skills/*/SKILL.md), as one reviewed diff.

  rename-commands.py --dry-run --out DIR [--skills DIR]
      write DIR/rename.diff (unified), DIR/summary.txt (files changed,
      replacements per rename, every ambiguous match it skipped) and
      DIR/plan.json (a hash of every file read); change nothing
  rename-commands.py --apply --out DIR [--skills DIR]
      the same rewrite, after DIR/plan.json proves no skill and no rename
      changed since the dry run; copies every file it will change to
      DIR/backup-<UTC time>/ first, then rewrites them in place

THE TABLE IS lib/renames.sh's CEL_RENAMES, read here and never copied: a row
"<old words>=<new words>" says `cel <old words>` is now `cel <new words>`,
the same rewrite bin/cel makes before it dispatches (the longest row wins).

WHAT IS REWRITTEN: only `cel ` followed by a row's old words, as whole words
(`cel runs`, `cel run-x` and `cel preview.sh` are not), with `cel` itself not
part of a longer word or path (`.cel/run`, `excel run`) - except the
installed cel reached through its root (`$CEL_ROOT/bin/cel run`). Inside a
code span or a fenced block every such string is a command. In prose (text
and frontmatter) it is one when the row has two or more words (`cel solo
land`), or when the old word is followed by a flag, `...`, a `<placeholder>`,
punctuation or the end of the line, or by a word the same skills use as that
command's argument inside code (`cel run reviewer`).

SKIPPED, AND LISTED FOR A HUMAN: a prose match followed by any other word
(`cel forge refuses`: maybe the command, maybe a sentence about it); a line
about the rename itself (`renamed`, `is now cel`, `old name`, `alias of`, or an
arrow from one `cel` command to another); a search pattern for running
processes (`grep 'cel build-slot'`) or a process listing (`bash(cel
build-slot)`); `cel` reached through any other path (`./bin/cel run`,
`<worktree>/bin/cel run`: that checkout's build, which may predate the
rename); and, in code too:
  - a row that turns a name into a launch (`cel core` is now `cel agent start
    core`) with no arguments after it: bare `cel core` may name the agent or
    the feature rather than start it (`cel core --restart` is rewritten);
  - a family whose parts were renamed apart (`cel forge`: its pr, run, repo
    and whoami went to `cel pr`, `cel ci` and `cel repo`) named with no
    arguments after it: it means all of them, not the one fallback;
  - an alternation whose branches are renamed differently (`cel forge pr
    view|list|create`: `create` became `open`).
Words without `cel ` in front (box the machine, solo the mode, run the verb,
file paths) are never read at all.

A second run changes nothing: no row's new words begin with an old spelling.
"""
import argparse
import datetime
import difflib
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RENAMES = ROOT / "lib" / "renames.sh"
DEFAULT_SKILLS = Path.home() / ".omp" / "agent" / "managed-skills"
# `$CEL_ROOT/bin/` or `<CEL_ROOT>/bin/`: the installed cel, which knows the new
# words. Any other path is one checkout's build, perhaps older than the rename.
INSTALL = re.compile(r"^(?:\$CEL_ROOT|<CEL_ROOT>)/bin/$")

FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
META_LINE = re.compile(r"renam|is now cel|old name|alias of|`cel [a-z][\w -]*` alias\b|works until v\d|`?cel [a-z][\w -]*`?\s*(->|→|=>)\s*`?cel ", re.I)
SEARCH = re.compile(r"\b(grep|egrep|fgrep|pgrep|pkill|rg)\b[^|;&]*$")
# `bash(cel build-slot)`: pstree's label of a running process.
PROCESS = re.compile(r"[\w.-]\($")
# What may follow a one-word old spelling in prose and still be a command.
COMMAND_TAIL = re.compile(r"^(?:$|[.,;:!?)\]\"'`]|\s+(?:--?\w|\.\.\.|…|<|/|\||\())")
NEXT_WORD = re.compile(r"^ ([A-Za-z][\w-]*)")
# Any argument at all after the old words: a flag, a word, a placeholder.
ARGUMENT = re.compile(r"^ +(?:-|<|\[|\.\.\.|…|[\w\"'$~])")
# `cel forge pr view|list|create`: the next word as alternatives; or
# `cel forge pr|run`: the last matched word's own alternatives.
ALT_NEXT = re.compile(r"^ ([\w-]+(?:[|/][\w-]+)+)")
ALT_LAST = re.compile(r"^((?:\|[\w-]+)+)")


def load_renames(path=RENAMES):
    """[(old words, new words)] from CEL_RENAMES, longest old spelling first."""
    text = Path(path).read_text(encoding="utf-8")
    m = re.search(r"^CEL_RENAMES=\((.*?)^\)", text, re.S | re.M)
    rows = re.findall(r'"([a-z][a-z0-9 -]*)=([a-z][a-z0-9 -]*)"', m.group(1)) if m else []
    if not rows:
        sys.exit(f"rename-commands: no CEL_RENAMES rows in {path}")
    return sorted(rows, key=lambda r: (-len(r[0].split()), -len(r[0]), r[0]))


def pattern(rows):
    alt = "|".join(re.escape(old) for old, _ in rows)
    # Group 1: a path in front of `cel`; only the install root's is the command.
    return re.compile(r"(?<![\w.~$@/<>-])((?:[\w.~$@<>-]*/)+)?cel (" + alt + r")(?![\w-]|[./]\w)")


def code_mask(text):
    """A bool per character: True inside a fenced block or a code span."""
    mask = [False] * len(text)
    lines = text.splitlines(keepends=True)
    pos, fence, prose = 0, None, []
    for line in lines:
        m = FENCE.match(line)
        if fence:
            mask[pos:pos + len(line)] = [True] * len(line)
            if m and m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence) and not line[m.end():].strip():
                fence = None
        elif m:
            fence = m.group(1)
            mask[pos:pos + len(line)] = [True] * len(line)
        else:
            prose.append((pos, line))
        pos += len(line)
    # Code spans: a run of N backticks closes at the next run of exactly N,
    # within one paragraph (a blank line ends it).
    para = []
    for p, line in prose + [(len(text), "\n")]:
        if line.strip() and (not para or para[-1][0] + len(para[-1][1]) == p):
            para.append((p, line))
            continue
        if para:
            s = para[0][0]
            chunk = text[s:para[-1][0] + len(para[-1][1])]
            i = 0
            runs = [(r.start(), len(r.group())) for r in re.finditer(r"`+", chunk)]
            while i < len(runs):
                a, n = runs[i]
                j = next((k for k in range(i + 1, len(runs)) if runs[k][1] == n), None)
                if j is None:
                    i += 1
                    continue
                b = runs[j][0] + n
                mask[s + a:s + b] = [True] * (b - a)
                i = j + 1
        para = [(p, line)] if line.strip() else []
    return mask


def matches(text, rx, mask):
    """[(start, end, old, path-in-front, in-code, line text, column)]."""
    out = []
    for m in rx.finditer(text):
        s = m.start(2) - len("cel ")
        ls = text.rfind("\n", 0, s) + 1
        le = text.find("\n", s)
        le = len(text) if le < 0 else le
        out.append((s, m.end(), m.group(2), m.group(1), mask[s], text[ls:le], s - ls))
    return out


def evidence(texts, rx):
    """{old words: words used right after them inside code}."""
    seen = defaultdict(set)
    for text in texts:
        mask = code_mask(text)
        for s, e, old, path, code, line, col in matches(text, rx, mask):
            w = NEXT_WORD.match(text[e:e + 80])
            if code and not path and w:
                seen[old].add(w.group(1))
    return seen


class Table:
    """The rows, and what each says about a bare mention of its old words."""

    def __init__(self, rows):
        self.new_of = dict(rows)
        # `core=agent start core`: the old word becomes the object of a verb.
        self.launches = {old for old, new in rows
                         if " " not in old and len(new.split()) >= 3 and new.split()[-1] == old}
        # `forge=pr` while `forge run=ci`: a one-word fallback for a family
        # some of whose parts were renamed somewhere else.
        self.families = {old for old, new in rows
                         if " " not in new and any(o.startswith(old + " ") and not (n + " ").startswith(new + " ")
                                                   for o, n in rows)}

    def row_for(self, words):
        """The longest row whose old words begin `words`, or None."""
        for n in (3, 2, 1):
            if len(words) >= n and " ".join(words[:n]) in self.new_of:
                return " ".join(words[:n])
        return None

    def split_alternation(self, old, rest):
        """True when `cel <old>` continues as alternatives renamed differently."""
        words = old.split()
        m = ALT_NEXT.match(rest)
        if m:
            options = [words + [w] for w in re.split(r"[|/]", m.group(1))]
        elif ALT_LAST.match(rest):
            options = [words[:-1] + [w] for w in [words[-1]] + ALT_LAST.match(rest).group(1)[1:].split("|")]
        else:
            return False
        return len({self.row_for(o) for o in options}) > 1


def judge(text, e, old, path, code, line, col, seen, table):
    """None to rewrite, else why it is skipped."""
    if path and not INSTALL.match(path):
        return "cel reached through a path other than $CEL_ROOT/bin (that build may predate the rename)"
    if META_LINE.search(line):
        return "line is about the rename itself"
    if SEARCH.search(line[:col]):
        return "a search pattern for running processes, not a command"
    if PROCESS.search(line[:col]):
        return "a process listing, not a command"
    rest = text[e:text.find("\n", e) if text.find("\n", e) >= 0 else len(text)]
    bare = not ARGUMENT.match(rest)
    if bare and old in table.launches:
        return f"'cel {old}' with no arguments: may name it rather than start it (cel {table.new_of[old]})"
    if bare and old in table.families:
        return f"'cel {old}' alone names its whole family, whose parts were renamed apart"
    if table.split_alternation(old, rest):
        return f"'cel {old}' alternatives that are renamed differently"
    if code or " " in old:
        return None
    if COMMAND_TAIL.match(rest):
        return None
    w = NEXT_WORD.match(rest)
    if w and w.group(1) in seen.get(old, ()):
        return None
    return f"prose: 'cel {old}' followed by '{w.group(1) if w else rest[:12].strip()}', not an argument it takes in code"


def rewrite(text, rx, table, seen):
    """(new text, Counter of old spellings rewritten, [(line no, reason, line)])."""
    mask = code_mask(text)
    out, last, done, skipped = [], 0, Counter(), []
    for s, e, old, path, code, line, col in matches(text, rx, mask):
        why = judge(text, e, old, path, code, line, col, seen, table)
        if why:
            skipped.append((text.count("\n", 0, s) + 1, why, line.strip()))
            continue
        out.append(text[last:s] + "cel " + table.new_of[old])
        last = e
        done[old] += 1
    out.append(text[last:])
    return "".join(out), done, skipped


def sha(data):
    return hashlib.sha256(data).hexdigest()


def scan(skills):
    """{relative path: bytes}, every */SKILL.md."""
    files = sorted(skills.glob("*/SKILL.md"))
    return {str(p.relative_to(skills)): p.read_bytes() for p in files}


def plan(skills, rows):
    rx = pattern(rows)
    table = Table(rows)
    raw = scan(skills)
    texts = {rel: b.decode("utf-8") for rel, b in raw.items()}
    seen = evidence(texts.values(), rx)
    result = {}
    for rel, text in texts.items():
        new, done, skipped = rewrite(text, rx, table, seen)
        result[rel] = (text, new, done, skipped)
    return raw, result


def inside(path, root):
    try:
        path.resolve().relative_to(root.resolve())
        return True
    except ValueError:
        return False


def checkout_root():
    try:
        top = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--show-toplevel"],
                             capture_output=True, text=True, check=True).stdout.strip()
        return Path(top) if top else None
    except (OSError, subprocess.CalledProcessError):
        return None


def summary_text(skills, rows, result):
    changed = [rel for rel, (old, new, _, _) in result.items() if old != new]
    per, files_per = Counter(), Counter()
    for rel, (_, _, done, _) in result.items():
        per.update(done)
        files_per.update(done.keys())
    lines = [
        f"skills: {skills}",
        f"files read: {len(result)}",
        f"files changed: {len(changed)}",
        f"replacements: {sum(per.values())}",
        "",
        "replacements per rename:",
    ]
    for old, new in rows:
        if per[old]:
            lines.append(f"  cel {old} -> cel {new}: {per[old]} in {files_per[old]} files")
    skipped = [(rel, n, why, line) for rel, (_, _, _, sk) in result.items() for n, why, line in sk]
    lines += ["", f"ambiguous matches skipped: {len(skipped)} (left as they are; decide by hand)"]
    for rel, n, why, line in skipped:
        lines.append(f"  {rel}:{n}: {why}")
        lines.append(f"      {line[:200]}")
    return "\n".join(lines) + "\n", changed, per, skipped


def dry_run(skills, out, rows):
    raw, result = plan(skills, rows)
    diff = []
    for rel, (old, new, _, _) in result.items():
        if old != new:
            diff += difflib.unified_diff(old.splitlines(keepends=True), new.splitlines(keepends=True),
                                         f"a/{rel}", f"b/{rel}")
    text, changed, per, skipped = summary_text(skills, rows, result)
    out.mkdir(parents=True, exist_ok=True)
    (out / "rename.diff").write_text("".join(diff), encoding="utf-8")
    (out / "summary.txt").write_text(text, encoding="utf-8")
    state = {
        "skills": str(skills.resolve()),
        "renames_sha256": sha(RENAMES.read_bytes()),
        "files": {rel: {"sha256": sha(raw[rel]),
                        "after_sha256": sha(result[rel][1].encode("utf-8")) if rel in changed else None}
                  for rel in result},
    }
    (out / "plan.json").write_text(json.dumps(state, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    print(f"dry run: {len(changed)} of {len(result)} files would change, {sum(per.values())} replacements, "
          f"{len(skipped)} ambiguous skipped")
    print(f"  {out / 'rename.diff'}\n  {out / 'summary.txt'}\n  {out / 'plan.json'}")
    return 0


def apply(skills, out, rows):
    try:
        state = json.loads((out / "plan.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        sys.exit(f"rename-commands: no dry run in {out} (plan.json); run --dry-run first and review its diff")
    if state.get("skills") != str(skills.resolve()):
        sys.exit(f"rename-commands: the dry run read {state.get('skills')}, not {skills.resolve()}")
    if state.get("renames_sha256") != sha(RENAMES.read_bytes()):
        sys.exit("rename-commands: lib/renames.sh changed since the dry run; run --dry-run again and review it")
    raw, result = plan(skills, rows)
    planned = state.get("files", {})
    stale = sorted(set(planned) ^ set(raw)) + sorted(
        rel for rel in set(planned) & set(raw) if planned[rel].get("sha256") != sha(raw[rel]))
    if stale:
        sys.exit("rename-commands: changed since the dry run (nothing written; run --dry-run again):\n"
                 + "".join(f"  {rel}\n" for rel in stale))
    changed = [rel for rel, (old, new, _, _) in result.items() if old != new]
    drift = [rel for rel in set(changed) ^ {r for r, v in planned.items() if v.get("after_sha256")}]
    drift += [rel for rel in changed if planned[rel].get("after_sha256") != sha(result[rel][1].encode("utf-8"))]
    if drift:
        sys.exit("rename-commands: this rewrite differs from the dry run's (nothing written):\n"
                 + "".join(f"  {rel}\n" for rel in sorted(set(drift))))
    if not changed:
        print("apply: nothing to change")
        return 0
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    backup = out / f"backup-{stamp}"
    backup.mkdir(parents=True, exist_ok=False)
    for rel in changed:
        dest = backup / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(skills / rel, dest)
    for rel in changed:
        path = skills / rel
        tmp = path.with_name(path.name + ".rename-tmp")
        tmp.write_text(result[rel][1], encoding="utf-8")
        shutil.copymode(path, tmp)
        os.replace(tmp, path)
    print(f"applied: {len(changed)} files rewritten; backups in {backup}")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dry-run", action="store_true")
    mode.add_argument("--apply", action="store_true")
    ap.add_argument("--skills", type=Path, default=DEFAULT_SKILLS)
    ap.add_argument("--out", type=Path, required=True)
    a = ap.parse_args(argv)
    if not a.skills.is_dir():
        sys.exit(f"rename-commands: no skills directory {a.skills}")
    repo = checkout_root()
    if repo and inside(a.out, repo):
        sys.exit(f"rename-commands: --out {a.out} is inside the checkout {repo}; the diff quotes skill text, keep it outside")
    if inside(a.out, a.skills):
        sys.exit("rename-commands: --out must be outside the skills directory")
    rows = load_renames()
    return (dry_run if a.dry_run else apply)(a.skills, a.out, rows)


if __name__ == "__main__":
    sys.exit(main())
