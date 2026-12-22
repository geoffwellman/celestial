#!/usr/bin/env python3
"""The risk checkpoint's call on one pull request head: rules r6, record-only.

  checkpoint.py evaluate < input.json  -> the call, as one JSON object
  checkpoint.py locate < input.json    -> where a call's signals tripped, read from its diff
  checkpoint.py cut < input.json       -> the diff text the rules read, written to its out file

THE INPUT is gathered by lib/checkpoint.sh, never by the change being judged:

  diff_file   `git diff -M <merge-base> <head>`, the whole diff, as a file
  names_file  `git diff --raw --numstat -z -M <merge-base> <head>`: the whole change's
              files, never cut (with no names_file the diff's own list is taken)
  max         the cap in bytes on what the rules read, or none. The diff's text is cut
              there after the bodies of the skipped machine-written files are left out;
              the call is truncated (unscanned) only when a file it reads was cut
  diff        the diff as text, whole (tests, and a caller that holds it): no cut
  base_files  every path in the base branch's tip (the "is this area tested"
              question looks there, and in the change, for a file's tests)
  repo_rules  the repository's .cel/checkpoint/rules.json AS IT IS ON THE BASE
              BRANCH - a PR cannot add, loosen or remove its own rules
  overlay     the product's checkpoint: block from the committed workspace.yaml
  facts       what lib/checkpoint.sh read from the forge and git: author_kind
              (own | listed | other), reverted_files, review_rounds,
              changes_rounds, gate_failures, checks (green | red | pending |
              unknown), approval (approved | changes | pending | unknown),
              qa (approved | changes | blocked | pending | none; changes too
              when the PR's run has QA failing this head), afk, and from the
              PR's run: runs (its ids, or null) and scope_drift (the review's
              at this head, or null)
  repo_dir,   the checkout and the base commit: the base's test files are read
  base_sha    from there for the helpers they define and call (a new call
              stands in for removed assertions only when it is one of those)
  test_symbols  {defined, called} given directly instead (tests)

THE RULES (r6, every number a starting value - docs/checkpoint.md):

  floors   the base map's cases. A T1 case is an ask floor, a T0 case an ask
           floor that is decide-first while `cel afk` is on, the checkpoint's
           own rules and a literal secret are block floors, a T2 case adds 15
           points (at most 30). The highest floor wins; the score can raise a
           call above its floors, never lower it below them.
  score    points from size, coverage, review rounds, author, reverts, T2
           cases and the overlay. 0-19 land, 20-59 ask, 60+ block.
  process  signals that raise land to ask whatever the area, among them a
           review at this head saying the change drifted from its handover
           (scope_drift other than none, from r3).

A case is seen by a file's path, by the lines a change adds or removes, or by
both. A machine-written file (a built file under a dist/ directory, a
minified file, a source map, a lockfile - machine_written) is seen by its
path only when the same change also changes a source file of the same build
(_source_of): no case then reads its lines. With no such source in the
change it is read in full. A literal secret is looked for in every file all
the same.

The rules are data, RULES, and versioned. evaluate() first records what it
saw, then decide() makes the call from that alone; seen_of() reads it back
from a recorded call and still_seen() drops what these rules would not have
seen, as far as the record's evidence can say, so gate.py can replay any
labelled call under another rules version without its diff.

SUPPRESSIONS ARE IGNORED. No scanner here reads an inline suppression comment
(`gitleaks:allow`, `nosec`, `cel-checkpoint: ignore`, ...): a line carrying
one is scanned like any other, and the comments added are listed as evidence.
Overlay and repo rules only ADD paths and cases; nothing in either can lower
or remove a built-in floor.
"""
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "release"))
import hygiene  # noqa: E402  the secret rules, one definition for both scanners

CALLS = ("land", "ask", "block")

# ------------------------------------------------------------------ the diff


def _unquote(path):
    if len(path) >= 2 and path[0] == '"' and path[-1] == '"':
        return path[1:-1].encode("latin-1", "backslashreplace").decode("unicode_escape").encode("latin-1").decode("utf-8", "replace")
    return path


def _side(path):
    path = _unquote(path.strip())
    if path == "/dev/null":
        return None
    return path[2:] if path[:2] in ("a/", "b/") else path


HUNK_HEAD = re.compile(r"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@")
HEADER = re.compile(r'^diff --git (?:"?a/(.*?)"?) (?:"?b/(.*?)"?)$')


def _new_hunk(cur, line):
    """Opens a hunk and starts counting its lines from the header's own numbers."""
    m = HUNK_HEAD.match(line)
    cur["_old"], cur["_new"] = (int(m.group(1)) - 1, int(m.group(2)) - 1) if m else (0, 0)
    cur["hunks"].append([])
    return cur["hunks"][-1]


def parse_diff(text):
    """One dict per file: path, old_path, status, binary, hunks (each a list
    of (op, line) with op in ' +-'), added and removed lines, and where each
    of them is: added_no the line number in the new file, removed_no in the
    old one (the lines of a hunk are counted from its header)."""
    files, cur, hunk = [], None, None
    for line in text.split("\n"):
        if line.startswith("diff --git "):
            cur = {"path": None, "old_path": None, "status": "modified", "binary": False,
                   "hunks": [], "added": [], "removed": [], "added_no": [], "removed_no": []}
            files.append(cur)
            hunk = None
            m = HEADER.match(line)
            if m:
                cur["old_path"], cur["path"] = m.group(1), m.group(2)
            continue
        if cur is None:
            continue
        if hunk is None or not line[:1] in (" ", "+", "-", "\\"):
            if line.startswith("new file mode"):
                cur["status"] = "added"
            elif line.startswith("deleted file mode"):
                cur["status"] = "deleted"
            elif line.startswith("rename from "):
                cur["status"] = "renamed"
                cur["old_path"] = _unquote(line[len("rename from "):])
            elif line.startswith("rename to "):
                cur["path"] = _unquote(line[len("rename to "):])
            elif line.startswith("Binary files ") or line.startswith("GIT binary patch"):
                cur["binary"] = True
            elif line.startswith("--- ") and hunk is None:
                old = _side(line[4:])
                if old is not None:
                    cur["old_path"] = old
            elif line.startswith("+++ ") and hunk is None:
                new = _side(line[4:])
                if new is not None:
                    cur["path"] = new
            elif line.startswith("@@"):
                hunk = _new_hunk(cur, line)
            continue
        if line.startswith("@@"):
            hunk = _new_hunk(cur, line)
            continue
        op, body = line[:1], line[1:]
        if op == "\\":
            continue
        hunk.append((op, body))
        if op == " ":
            cur["_old"] += 1
            cur["_new"] += 1
        elif op == "+":
            cur["_new"] += 1
            cur["added"].append(body)
            cur["added_no"].append(cur["_new"])
        elif op == "-":
            cur["_old"] += 1
            cur["removed"].append(body)
            cur["removed_no"].append(cur["_old"])
    for f in files:
        f.pop("_old", None)
        f.pop("_new", None)
        if f["path"] is None:
            f["path"] = f["old_path"]
        if f["status"] == "deleted":
            f["path"] = f["old_path"] or f["path"]
    return [f for f in files if f["path"]]

# ------------------------------------------------------- the change, whole
# THE CHANGE'S FILE LIST IS GIT'S, NEVER THE CUT TEXT'S. lib/checkpoint.sh asks `git diff --raw --numstat -z -M` for every
# path the change touches (a rename's new path with its old one, its status, its line counts) and cuts the diff's own text
# only after the bodies of the machine-written files a source of their build stands for are left out (cut). So the skip, the
# file and code-file counts and changed_lines see the whole change however far the cap reaches, and a generated bundle listed
# before the sources it was built from spends none of the cap.

STATUS = {"A": "added", "D": "deleted", "R": "renamed", "C": "renamed"}


def names_of(raw):
    """The change's files from `git diff --raw --numstat -z -M`: the raw records first (a status and a path; a rename carries
    its old path too), then the numstat records (line counts; a binary file has none). One dict a file, in git's order: path
    (a rename's new path), old_path, status, binary, added_count and removed_count."""
    tok = raw.split("\0")
    raws, i = [], 0
    while i < len(tok) and tok[i].startswith(":"):
        code = tok[i].rsplit(" ", 1)[-1][:1]
        if code in ("R", "C"):
            raws.append((code, tok[i + 1], tok[i + 2]))
            i += 3
        else:
            raws.append((code, tok[i + 1], tok[i + 1]))
            i += 2
    counts = {}
    while i < len(tok):
        if not tok[i]:
            i += 1
            continue
        added, _, rest = tok[i].partition("\t")
        deleted, _, path = rest.partition("\t")
        if path:
            new = path
            i += 1
        else:
            new = tok[i + 2]
            i += 3
        counts[new] = (None if added == "-" else int(added), None if deleted == "-" else int(deleted))
    out = []
    for code, old, new in raws:
        added, removed = counts[new]
        out.append({"path": new, "old_path": old, "status": STATUS.get(code, "modified"), "binary": added is None,
                    "added_count": added, "removed_count": removed})
    return out


def _header_path(raw):
    """The new path a `diff --git` line names, unquoted the way git quotes it (a quoted name has `"b/` after its space)."""
    line = raw.decode("utf-8", "replace").rstrip("\n")
    m = HEADER.match(line)
    if m is None:
        return None
    return _unquote('"%s"' % m.group(2)) if ' "b/' in line else m.group(2)


def _sources(files, paths):
    """The machine-written files of the change, and the source of its build each one is skipped for (_source_of, over the
    change's whole list): (written, {path: source} of the skipped). Each entry needs only its path."""
    changed = {f["path"] for f in files}
    sources = sorted(p for p in changed if paths.source(p))
    written = sorted(p for p in changed if machine_written(p))
    return written, {p: s for p, s in ((p, _source_of(p, changed, sources)) for p in written) if s}


def _has_lines(f):
    """Whether a file has lines to read: a binary file, or one with added or removed lines. A rename or a mode change has none."""
    return f["binary"] or bool(f["added_count"] or f["removed_count"])


def cut(names, opener, cap, paths):
    """THE DIFF TEXT THE RULES READ, and whether it was cut: git's diff of the change in its own order, the body of each
    skipped file left out (_sources), at most <cap> bytes (None: no cap). The cap is spent only on what is read. Truncated
    only when a file with lines to read was not read in full: a skipped body never is, nor is a file with no lines."""
    _, skipped = _sources(names, paths)
    lines = {f["path"] for f in names if _has_lines(f) and f["path"] not in skipped}
    out, used, done, cur, keep, stopped = [], 0, set(), None, False, False
    with opener() as fh:
        for raw in fh:
            if raw.startswith(b"diff --git "):
                if keep:
                    done.add(cur)
                cur = _header_path(raw)
                keep = cur not in skipped
            if not keep:
                continue
            if cap is not None and used + len(raw) > cap:
                if cap > used:
                    out.append(raw[: cap - used])
                stopped = True
                break
            out.append(raw)
            used += len(raw)
        else:
            if keep:
                done.add(cur)
    return b"".join(out).decode("utf-8", "replace"), bool(stopped and not lines <= done)


def _opener(inp):
    """The diff as a fresh binary stream each time it is read: the file (diff_file), or the text given whole (diff)."""
    if inp.get("diff_file") is not None:
        return lambda: open(inp["diff_file"], "rb")
    data = (inp.get("diff") or "").encode("utf-8")
    return lambda: io.BytesIO(data)


def _names(inp, opener):
    """The change's files: names_file's list (names_of), or, with no list given, the whole diff's own (parse_diff of it),
    with the line counts its lines give."""
    if inp.get("names_file") is not None:
        with open(inp["names_file"], encoding="utf-8", errors="replace") as fh:
            return names_of(fh.read())
    with opener() as fh:
        whole = parse_diff(fh.read().decode("utf-8", "replace"))
    return [dict(f, added_count=None if f["binary"] else len(f["added"]),
                 removed_count=None if f["binary"] else len(f["removed"])) for f in whole]


def _secret_lines(opener, skipped):
    """The added lines of the skipped files that a literal secret is in, as {path: [(line number, category)]}, read from the whole
    diff and never cut. A skipped body is left out of the text the rules read, but the literal-secret scan reads every file: a
    secret in a generated bundle still blocks. Read only when a file is skipped, and only its own lines are decoded."""
    found = {}
    if not skipped:
        return found
    with opener() as fh:
        cur, keep, new_no, in_hunk = None, False, 0, False
        for raw in fh:
            if raw.startswith(b"diff --git "):
                cur = _header_path(raw)
                keep, in_hunk = cur in skipped, False
                continue
            if not keep:
                continue
            if raw.startswith(b"@@"):
                m = HUNK_HEAD.match(raw.decode("utf-8", "replace"))
                new_no, in_hunk = (int(m.group(2)) - 1 if m else 0), True
                continue
            if not in_hunk:
                continue
            if raw[:1] == b"+":
                new_no += 1
                cat = _secret(raw[1:].decode("utf-8", "replace").rstrip("\n"))
                if cat:
                    found.setdefault(cur, []).append((new_no, cat))
            elif raw[:1] == b" ":
                new_no += 1
    return found


def _change(inp, paths):
    """THE CHANGE AS THE RULES SEE IT: (files, truncated). `files` is the whole change, every path once, with its status, its
    line counts and the lines read for it - none where its body was skipped or cut away. Evaluate and locate both read the
    change here, so a verdict and the signal locations on its card cannot disagree."""
    opener = _opener(inp)
    names = _names(inp, opener)
    text, truncated = cut(names, opener, inp.get("max"), paths)
    bodies = {f["path"]: f for f in parse_diff(text)}
    _, skipped = _sources(names, paths)
    secrets = _secret_lines(opener, skipped)
    files = []
    for n in names:
        b = bodies.get(n["path"], {})
        files.append({"path": n["path"], "old_path": n["old_path"], "status": n["status"], "binary": n["binary"],
                      "added_count": n["added_count"], "removed_count": n["removed_count"],
                      "hunks": b.get("hunks", []), "added": b.get("added", []), "removed": b.get("removed", []),
                      "added_no": b.get("added_no", []), "removed_no": b.get("removed_no", []),
                      "secret_lines": secrets.get(n["path"], [])})
    return files, truncated


# ------------------------------------------------------------- path classes


def glob_re(glob):
    """A path glob: `**` any depth, `*` and `?` within one component. A glob
    with no slash matches the file's name at any depth."""
    g = glob.strip()
    anchored = g.startswith("/")
    g = g[2:] if g.startswith("./") else g.lstrip("/")
    anchored = anchored or "/" in g.rstrip("/")
    if g.endswith("/"):
        g += "**"
    out, i = "", 0
    while i < len(g):
        c = g[i]
        if g.startswith("**/", i):
            out += "(?:.*/)?"
            i += 3
        elif g.startswith("**", i):
            out += ".*"
            i += 2
        elif c == "*":
            out += "[^/]*"
            i += 1
        elif c == "?":
            out += "[^/]"
            i += 1
        else:
            out += re.escape(c)
            i += 1
    return re.compile(("^" if anchored else r"(?:^|/)") + out + "$")


def _globs(values):
    out = []
    for v in values or []:
        if isinstance(v, str) and v.strip():
            out.append(glob_re(v))
    return out


def _any(globs, path):
    return any(g.search(path) for g in globs)


TEST_PATH = re.compile(
    r"(?:^|/)(?:tests?|__tests__|specs?|testdata|e2e|fixtures)/"
    r"|\.(?:test|spec)\.[^/]+$|_test\.[A-Za-z0-9]+$|(?:^|/)test_[^/]+\.py$|(?:^|/)[^/]+Test\.(?:java|kt|cs|php)$")
DOC_PATH = re.compile(r"\.(?:md|mdx|rst|adoc)$|(?:^|/)docs?/|^changelog\.d/|(?:^|/)CHANGELOG[^/]*$", re.I)
# A lockfile, and the manifest it is written from.
LOCK_MANIFEST = {
    "package-lock.json": "package.json", "npm-shrinkwrap.json": "package.json", "yarn.lock": "package.json",
    "pnpm-lock.yaml": "package.json", "bun.lock": "package.json", "bun.lockb": "package.json",
    "Cargo.lock": "Cargo.toml", "go.sum": "go.mod", "poetry.lock": "pyproject.toml", "uv.lock": "pyproject.toml",
    "Pipfile.lock": "Pipfile", "Gemfile.lock": "Gemfile", "composer.lock": "composer.json",
}
LOCK_PATH = re.compile(r"(?:^|/)(?:" + "|".join(re.escape(n) for n in LOCK_MANIFEST) + r"|[^/]*\.lock)$")
GENERATED_PATH = re.compile(
    r"(?:^|/)(?:dist|build|generated|__generated__|vendor)/|\.min\.(?:js|css)$|\.generated\.[^/]+$|\.pb\.go$|_pb2\.py$"
    r"|(?:^|/)__snapshots__/|\.snap$")
# MACHINE-WRITTEN FILES: what a bundler puts out and what a tool writes whole.
# Three kinds, by name alone, never by how a file looks:
#   - a built file below a directory named exactly `dist`, at any depth: one
#     whose extension a bundler or a compiler writes (BUILT_EXT: scripts,
#     styles, pages, source maps, type declarations, static assets). A .py,
#     .go, .rs, .ts or .sh file under a dist/ is source, and so is whatever
#     else is not listed (a .json): always read;
#   - a file named *.min.js or *.min.css, or a source map (*.js.map,
#     *.mjs.map, *.cjs.map, *.css.map), wherever it is;
#   - a lockfile, by its exact name (LOCK_MANIFEST, not any *.lock).
# A build/ directory is not one: it often holds build scripts.
#
# Its lines are not read for any case when THE SAME CHANGE ALSO CHANGES A
# SOURCE FILE OF THE SAME BUILD (_source_of): they are then that change's
# output (its path still counts: a UI file under dist/ is a UI change). Each
# file is decided on its own, and with no such source in the change it is
# read in full: a bundle edited by hand, vendored, or beside only a doc or
# another app's code; a lockfile changed alone or beside another manifest.
#
# What this does not catch: a machine-written file edited by hand in a change
# that also changes a source file of its build. Where a dist/ is at the root
# of the repository, the folder that holds it is the whole repository.
BUILT_EXT = r"js|mjs|cjs|css|html?|map|d\.[mc]?ts|svg|png|jpe?g|gif|webp|avif|ico|woff2?|ttf|eot|wasm"
DIST_OUTPUT = re.compile(r"((?:[^/]+/)*?)dist/(?:.*\.)(?:" + BUILT_EXT + r")$")  # group 1: the folder that holds the dist/
MIN_OR_MAP = re.compile(r"\.min\.(?:js|css)$|\.(?:js|mjs|cjs|css)\.map$")


def machine_written(path):
    return bool(DIST_OUTPUT.match(path) or MIN_OR_MAP.search(path) or path.rsplit("/", 1)[-1] in LOCK_MANIFEST)


def _source_of(path, changed, sources):
    """The changed file that makes a machine-written file this change's own
    output, or None: a source file of the same build. <changed> is the paths
    the change touches, <sources> those of them that are code files and no
    doc (never a test, never machine-written), in order.

      under dist/     a source file anywhere in the folder that holds the
                      dist/ directory (tools/dash/app/ for
                      tools/dash/app/dist/assets/x.js);
      a lockfile      its manifest in the same directory (LOCK_MANIFEST). For
                      Cargo.lock also a Cargo.toml below it: a workspace
                      keeps one lockfile at its root, and it moves when a
                      member crate's manifest changes;
      minified, map   a source file in the same directory or below it."""
    under = path[:path.rfind("/") + 1]
    name = path[len(under):]
    built = DIST_OUTPUT.match(path)
    if built:
        return next((p for p in sources if p.startswith(built.group(1))), None)
    manifest = LOCK_MANIFEST.get(name)
    if manifest == "Cargo.toml":
        return min((p for p in changed if p.startswith(under) and p.rsplit("/", 1)[-1] == manifest), default=None)
    if manifest:
        return under + manifest if under + manifest in changed else None
    if MIN_OR_MAP.search(name):
        return next((p for p in sources if p.startswith(under)), None)
    return None


CODE_EXT = re.compile(
    r"\.(?:sh|bash|zsh|py|js|mjs|cjs|ts|tsx|jsx|rs|go|rb|java|kt|kts|swift|c|cc|cpp|cxx|h|hpp|cs|php|vue|svelte|astro"
    r"|sql|scala|ex|exs|erl|clj|lua|pl|pm|dart|m|mm)$")
UI_EXT = re.compile(r"\.(?:tsx|jsx|vue|svelte|astro|css|scss|sass|less|html?)$")


class Paths:
    def __init__(self, extra):
        self.tests = _globs(extra.get("tests"))
        self.ui = _globs(extra.get("ui"))

    def test(self, p):
        return bool(TEST_PATH.search(p)) or _any(self.tests, p)

    def doc(self, p):
        return bool(DOC_PATH.search(p)) and not self.test(p)

    def code(self, p):
        return bool(CODE_EXT.search(p)) and not self.test(p) and not GENERATED_PATH.search(p)

    def ui_file(self, p):
        return (bool(UI_EXT.search(p)) and not self.test(p)) or _any(self.ui, p)

    def counted(self, p):
        return not LOCK_PATH.search(p) and not GENERATED_PATH.search(p)

    def source(self, p):
        # a file a build is made from: a code file, and no doc
        return self.code(p) and not self.doc(p)


PLAIN = Paths({})  # the path classes of a product with no overlay: what a path says by itself


# ------------------------------------------------------------- the base map

I = re.I


def _seg(words):
    # a path component, or the stem of one, that is one of the words
    return re.compile(r"(?:^|/)(?:" + words + r")(?:/|[._-]|$)", I)


def _word(words):
    # one of the words, whole, anywhere in a path: between its separators / . _ -
    return r"(?:^|[/._-])(?:" + words + r")(?:[/._-]|$)"


# A MONEY DOCUMENT, by its path (money-invoices): an invoice or payroll
# wherever the word is (from r5 a path holding "invoic" or "payroll", in any
# case: customer_invoices.ts, CustomerInvoices.tsx, staff-payroll/; up to r4
# only where a part of the path started with it), a ledger wherever the word
# is, a financial report, and a receipt - unless its path says what the
# receipt is of, that is not money (NOT_MONEY_RECEIPTS), and the path names
# no money besides (MONEY_WORDS; an invoice or payroll fires on its own).
# A hard floor fires when unsure: a receipt of a kind not
# listed, or at a path that says nothing (templates/receipt.html), fires as
# under the first rules. The kinds, each a record that something ran or
# arrived, kept short:
#   sandbox   that a sandbox was made, and what became of it (the live case)
#   run       that a job, a pipeline or an agent ran
#   delivery  that a message, a webhook or a file arrived
#   read      that a message was opened
# A financial report (from r4) is a report or a statement (REPORT_WORDS) at a
# path that names finance (FINANCE_WORDS), or a financial statement by its
# own name (FINANCIAL_STATEMENTS). FINANCE_WORDS is narrower than MONEY_WORDS
# on purpose: there a word only stops a receipt being left out, here it
# makes a report a money document, and a statement, a transaction, a store
# or a plan is just as often a database's or a parser's. Every path the
# first rules matched, these match too, but the receipts r2 leaves out.
NOT_MONEY_RECEIPTS = r"sandbox(?:es)?|runs?|deliver(?:y|ies)|read"
MONEY_WORDS = (r"billing|payments?|purchases?|orders|sales|subscriptions?|refunds?|payouts?|tax(?:es)?|finance"
               r"|financials?|revenue|expenses?|stripe|paypal|checkout|carts?|shops?|stores?|pos"
               r"|accounting|transactions?|wallets?|charges?|credits?|pricing|prices?|plans?")
REPORT_WORDS = r"reports?|reporting|statements?"
FINANCE_WORDS = (r"finance|financials?|accounting|bookkeeping|revenue|sales|expenses?|tax(?:es)?|billing"
                 r"|payments?|payouts?|refunds?|earnings|fiscal|profits?")
FINANCIAL_STATEMENTS = (r"financials|balance[-_]?sheets?|profit[-_]?and[-_]?loss|pnl|cash[-_]?flows?"
                        r"|trial[-_]?balances?|(?:bank|account)[-_]?statements?")
MONEY_DOCUMENT = re.compile(
    r"invoic|payroll|" + _word(r"ledgers?") + "|" + _word(FINANCIAL_STATEMENTS)
    + r"|^(?=.*" + _word(REPORT_WORDS) + r")(?=.*" + _word(FINANCE_WORDS) + r")"
    r"|^(?=.*(?:^|/)receipts?(?:/|[._-]|$))(?:(?=.*" + _word(MONEY_WORDS) + r")|(?!.*" + _word(NOT_MONEY_RECEIPTS) + r"))",
    I)
# A LEDGER TABLE, by the lines a change adds (money-invoices, from r4): a
# statement that creates or changes a table whose name holds "ledger", in SQL
# or by a migration helper. A migration is often named for nothing in it
# (0007_init.sql, a generated name), so the path alone cannot see one.
LEDGER_TABLE = re.compile(
    r"\b(?:CREATE|ALTER)\s+(?:TEMP(?:ORARY)?\s+)?TABLE\s+(?:IF\s+(?:NOT\s+)?EXISTS\s+)?[\w.\"`\[\]]*ledger"
    r"|\b(?:create_?table|alter_?table|change_table)\b\W*\w*ledger", I)


SCHEMA_PATH = re.compile(r"\.sql$|\.prisma$|(?:^|/)(?:migrations?|migrate|schemas?|models?|entities|db)(?:/|[._-]|$)", I)
PERSONAL = (r"e_?mail(?:_?address)?|phone(?:_?number)?|mobile(?:_?number)?|date_?of_?birth|dob|birth_?date|ssn"
            r"|social_?security|passport(?:_?number)?|national_?id|tax_?id|home_?address|street_?address|address_?line"
            r"|post_?code|zip_?code|ip_?address|geo_?location|latitude|longitude|gender|ethnicity|religion"
            r"|medical|health_?record")
LOG_CALL = re.compile(r"\b(?:console\.(?:log|info|warn|error|debug)|logger\.\w+|log\.(?:info|debug|warn|warning|error)"
                      r"|logging\.\w+|print\(|println!|tracing::\w+|analytics\.\w+|track\(|posthog|mixpanel|segment\.\w+"
                      r"|prompt\b|messages\s*[:=])", I)

# id, group, title, Brunel tier, checkpoint effect, how it is seen. effect:
# ask (T1), t0 (an ask floor, decide-first while afk is on), block, points
# (T2: +15). `path` matches the file's path, `added`/`removed` the lines (not
# those of a machine-written file beside its build's source). docs=True also
# reads documentation files; every case skips test files (the test scanner
# reads those) except where tests=True.
CASES = [
    dict(id="money-charge", group="Money", title="charging, refunds, payouts, credits", tier="T1", effect="ask",
         path=_seg(r"billing|payments?|payouts?|refunds?|charges?|credits?"),
         added=re.compile(r"\b(?:stripe|airwallex|braintree|paddle|adyen|paypal|chargebee|recurly|lemon_?squeezy)\b", I)),
    dict(id="money-pricing", group="Money", title="prices, tax, discounts, plan limits", tier="T1", effect="ask",
         path=_seg(r"pricing|prices?|plans?|tax(?:es)?|discounts?|coupons?|entitlements?")),
    dict(id="money-invoices", group="Money", title="invoices, receipts, financial reports", tier="T1", effect="ask",
         path=MONEY_DOCUMENT, added=LEDGER_TABLE),
    dict(id="money-checkout", group="Money", title="checkout, sign-up and upgrade flows", tier="T2", effect="points",
         path=_seg(r"checkout|sign-?up|upgrade|subscribe|subscriptions?")),
    dict(id="money-per-call", group="Money", title="anything that spends per call", tier="T2", effect="points",
         added=re.compile(r"\b(?:openrouter|api\.openai\.com|api\.anthropic\.com|twilio|elevenlabs|replicate\.com"
                          r"|api\.mistral\.ai|generativelanguage\.googleapis\.com|api\.deepseek\.com)\b", I)),
    dict(id="data-destructive", group="Data", title="dropping or renaming columns or tables, changing types", tier="T1",
         effect="ask",
         added=re.compile(r"\bDROP\s+(?:TABLE|COLUMN|SCHEMA|DATABASE|VIEW)\b|\bRENAME\s+(?:TO|COLUMN)\b"
                          r"|\bALTER\s+COLUMN\s+\S+\s+(?:SET\s+DATA\s+)?TYPE\b|\bALTER\s+TABLE\s+\S+\s+(?:DROP|RENAME)\b"
                          r"|\bTRUNCATE\s+(?:TABLE\s+)?\w|\b(?:dropTable|dropColumn|renameColumn|renameTable|removeColumn"
                          r"|remove_column|drop_table|rename_column|change_column|DropColumn|RenameColumn)\b", I)),
    dict(id="data-bulk", group="Data", title="bulk updates, deletes, backfills, one-off scripts", tier="T1", effect="ask",
         added=re.compile(r"\bDELETE\s+FROM\s+[\w.\"`]+\s*(?:;|$|[\"'`)])|\bUPDATE\s+[\w.\"`]+\s+SET\b(?!.*\bWHERE\b)", I),
         new_path=re.compile(r"(?:^|/)scripts/[^/]+\.(?:sql|py|js|mjs|ts|sh|rb)$")),
    dict(id="data-retention", group="Data", title="retention, deletion and anonymisation jobs", tier="T1", effect="ask",
         path=re.compile(r"retention|purge|anonymi[sz]|gdpr|erasure", I)),
    dict(id="data-backup", group="Data", title="backup and restore configuration", tier="T0", effect="t0",
         path=_seg(r"backups?|restores?|litestream|snapshots?"),
         added=re.compile(r"\b(?:litestream|LifecycleConfiguration|lifecycle_rule|object_lock|point_in_time_recovery"
                          r"|backup_retention|pitr)\b", I)),
    dict(id="msg-send", group="Messages", title="email, SMS, push: who receives it, when, how many", tier="T1", effect="ask",
         added=re.compile(r"\b(?:sendgrid|mailgun|postmark|nodemailer|resend\.emails|SendEmailCommand|sesv2"
                          r"|twilio|messages\.create|web-?push|apns|expo-server-sdk|sendMail|send_mail|smtplib"
                          r"|firebase-admin/messaging)\b", I)),
    dict(id="msg-wording", group="Messages", title="wording of transactional messages", tier="T2", effect="points",
         docs=True,
         path=re.compile(r"(?:^|/)(?:emails?|email-templates|mail-templates|mailers?)/|(?:^|/)templates/(?:emails?|mail|sms|push)/"
                         r"|\.mjml$", I)),
    dict(id="msg-webhooks", group="Messages", title="webhooks and data sent to partners", tier="T1", effect="ask"),
    dict(id="msg-public", group="Messages", title="public content, URLs and redirects", tier="T2", effect="points",
         path=re.compile(r"(?:^|/)(?:_redirects|redirects?\.(?:json|ya?ml|js|ts|toml|conf)|sitemap[^/]*|robots\.txt)$", I)),
    dict(id="access-auth", group="Access", title="login, sessions, password reset, single sign-on", tier="T1", effect="ask",
         path=_seg(r"auth|authn|login|logout|oauth2?|sso|saml|oidc|passwords?|passkeys?|webauthn|mfa|2fa"),
         added=re.compile(r"\b(?:next-auth|@auth/\w+|passport(?:-\w+)?|lucia|@clerk/\w+|auth0|jsonwebtoken|jwt\.(?:sign|verify)"
                          r"|bcrypt|argon2|passlib|devise|omniauth)\b", I)),
    dict(id="access-permissions", group="Access", title="roles, permissions, tenant separation", tier="T1", effect="ask",
         path=_seg(r"permissions?|rbac|acl|authz|authori[sz]ation|tenants?|tenancy")),
    dict(id="access-secrets", group="Access", title="secrets, keys, cross-origin and network rules", tier="T0", effect="t0",
         path=re.compile(r"(?:^|/)(?:\.env(?:\.[^/]*)?|\.dev\.vars[^/]*|[^/]+\.env|secrets?\.(?:ya?ml|json|toml)|_headers"
                         r"|cors[^/]*|csp[^/]*|firewall[^/]*|security-?groups?[^/]*|network-?polic(?:y|ies)[^/]*)$", I),
         added=re.compile(r"Access-Control-Allow-Origin|\bcors\s*\(|allowedOrigins|allow_origins|Content-Security-Policy"
                          r"|0\.0\.0\.0/0", I)),
    dict(id="access-secret-literal", group="Access", title="a literal secret in the diff", tier="T0", effect="block",
         tests=True, docs=True),
    dict(id="access-deps", group="Access", title="new dependency or major upgrade", tier="T2", effect="points"),
    dict(id="privacy-new-data", group="Privacy", title="collecting a new kind of personal data", tier="T0", effect="t0"),
    dict(id="privacy-logs", group="Privacy", title="personal data in logs, analytics or model prompts", tier="T1",
         effect="ask"),
    dict(id="privacy-terms", group="Privacy", title="terms, consent, regulated wording", tier="T0", effect="t0", docs=True,
         path=_seg(r"terms|tos|terms-of-service|privacy|legal|consent|cookie-?polic(?:y|ies)|gdpr|dpa|eula")),
    dict(id="privacy-exports", group="Privacy", title="exports and sharing with third parties", tier="T1", effect="ask",
         path=_seg(r"exports?|data-?exports?")),
    dict(id="contract-api", group="Contracts", title="public API shape, webhook payloads, file formats", tier="T1",
         effect="ask",
         path=re.compile(r"(?:^|/)(?:openapi|swagger)[^/]*\.(?:ya?ml|json)$|\.proto$|\.graphqls?$|\.gql$|\.avsc$"
                         r"|(?:^|/)webhooks?(?:/|[._-])", I)),
    dict(id="contract-clients", group="Contracts", title="released mobile or desktop clients", tier="T1", effect="ask"),
    dict(id="contract-analytics", group="Contracts", title="removing or changing an analytics event", tier="T2",
         effect="points",
         path=re.compile(r"tracking-?plan|(?:^|/)analytics(?:/|[._-])|(?:^|/)events\.(?:json|ya?ml)$", I),
         removed=re.compile(r"\b(?:track|capture|logEvent|trackEvent)\s*\(\s*['\"]", I)),
    dict(id="ship-rules", group="Shipping",
         title="the risk map, the checkpoint's rules, agent rules, role definitions", tier="T0", effect="block",
         docs=True, tests=True,
         path=re.compile(r"(?:^|/)(?:AGENTS|CLAUDE)\.md$|^\.cel/(?:pipelines|checkpoint)/|^core/roles/"
                         r"|^(?:\.github/)?CODEOWNERS$|^\.github/(?:settings\.ya?ml|rulesets/)"
                         r"|^lib/checkpoint\.sh$|^tools/checkpoint/")),
    dict(id="ship-tests", group="Shipping", title="tests removed, skipped or weakened", tier="T1", effect="ask"),
    dict(id="ship-infra", group="Shipping", title="pipeline, deploy scripts, infrastructure, DNS", tier="T1", effect="ask",
         path=re.compile(r"^\.(?:github|forgejo|gitea)/workflows/|^\.gitlab-ci\.yml$|^\.circleci/"
                         r"|(?:^|/)(?:Dockerfile|Containerfile)[^/]*$|(?:^|/)(?:docker-)?compose[^/]*\.ya?ml$"
                         r"|(?:^|/)wrangler\.[^/]+$|\.tf$|\.tfvars$|(?:^|/)terraform/|\.(?:service|timer|socket)$"
                         r"|(?:^|/)systemd/|(?:^|/)(?:fly\.toml|render\.yaml|vercel\.json|netlify\.toml|Procfile)$"
                         r"|(?:^|/)\.devcontainer/|(?:^|/)(?:k8s|helm|kubernetes|charts)/|(?:^|/)dns/"
                         r"|(?:^|/)(?:setup|install|bootstrap|deploy)\.sh$"
                         r"|^\.cel/images/|^docker/image-tools/", I)),
    dict(id="ship-flags", group="Shipping", title="feature flag defaults, schedules, rate limits", tier="T2",
         effect="points",
         path=re.compile(r"(?:^|/)(?:feature-?flags?|flags|toggles)(?:/|[._-])|(?:^|/)(?:crontab|[^/]*\.cron)$"
                         r"|rate-?limit|throttl", I)),
]
CASE = {c["id"]: c for c in CASES}
BLOCK_RANK = {"land": 0, "ask": 1, "block": 2}
# What evaluate() records for a case seen by a path alone (every other piece
# of evidence is of lines), how many pieces a case keeps, and the cases whose
# lines are not read in a machine-written file beside its build's source: all
# that read lines but the literal secret, the test scanner and the
# dependency scanner.
SEEN_PATH, SEEN_OVERLAY, SEEN_NEW = "path", "path named by the product's overlay or the repo's rules", "a new script"
EVIDENCE_CAP = 20
LINE_CASES = ({c["id"] for c in CASES if c.get("added") is not None or c.get("removed") is not None}
              | {"msg-webhooks", "privacy-new-data", "privacy-logs"})

# The grounds a changed file's test can stand on (_tests_of): every one a
# record's `tested` can hold.
GROUNDS = ("name", "crate", "module")

# THE RULES, as data and versioned: the effect of each case and every number
# the call uses. A call records the version it was made under (`rules`), and
# its observations, so a rules change can replay every labelled call under
# the new version (tools/checkpoint/gate.py replay) before the counts go on.
# Change any value here and the version must change with it.
RULES = {
    # r6: what the rules read is cut after the skipped bodies are left out, and the counts are the whole change's (_change)
    "version": "r6",
    # case -> ask | t0 | block | points: the base map's cases, then the floors
    # that come from the change's UI files, its size and the gates
    "effects": dict({c["id"]: c["effect"] for c in CASES},
                    **{"ui-no-qa": "ask", "unscanned": "ask", "checks-red": "block", "review-changes": "block",
                       "qa-fail": "block"}),
    "t2_points": 15, "t2_max": 30,
    "overlay_points": 25,
    "lines": [[1000, 30], [400, 15], [150, 8]],  # over N changed lines -> points, the first that applies
    "files": [[20, 5]],
    "coverage_unknown": 10,
    "review_round": 5,
    "outside_author": 10,
    "reverted": 8,
    "ask_from": 20, "block_from": 60,
    "disagreement_rounds": 3,  # rounds of changes requested, at least
    "gate_failures_over": 2,
    # what counts as a changed file's test (untested-area): a test file that
    # names it, its Rust crate's integration tests, a test the change itself
    # adds for its module (_tests_of)
    "tested_by": list(GROUNDS),
}
# FLOORS NARROWED, by rules version. Lowering a hard floor is the owner's to
# approve, so each narrowing is kept here, beside the rules, with its reason
# and the decision that approved it (the id `cel decide` gave his answer, or,
# where he answered in an agent's pane rather than on the card, his words, the
# pane and the time). Nothing reads it: it is the record that goes with RULES.
R2_APPROVED = ("the owner, in celestial-orch's pane, 2026-12-09 about 17:10 +11:00: \"Yes, go ahead\", "
               "answering decision 1796796333970633561 (\"Let the PR risk checker stop two false alarms?\")")
NARROWED = {
    "r2": [
        {"floors": ["money-invoices"],
         "reason": "A receipt whose path says it is a sandbox's, a run's, a delivery's or a read receipt, and names "
                   "no money, is not a money document. Every other receipt path fires as before, and so do "
                   "invoices, ledgers and payroll.",
         "approved": R2_APPROVED},
        {"floors": ["access-auth", "access-secrets", "contract-analytics", "data-backup", "data-bulk",
                    "data-destructive", "money-charge", "money-per-call", "msg-send", "msg-webhooks", "privacy-logs",
                    "privacy-new-data"],
         "reason": "A built file under a dist directory, a minified file, a source map and a lockfile are written "
                   "by a machine: a case seen by added or removed lines does not read one when the same change "
                   "also changes a source file of the same build - a code file in the folder that holds the dist "
                   "directory, the lockfile's manifest in its directory (for Cargo.lock also a crate's Cargo.toml "
                   "below it), a code file in or below a minified file's or a source map's directory. With no "
                   "such source in the change the file is read in full. Path floors and the literal-secret scan "
                   "always read it.",
         "approved": R2_APPROVED},
    ],
}
FLOOR_TITLE = {"ui-no-qa": ("Shipping", "UI paths changed and no QA result", "T1"),
               "unscanned": ("Shipping", "the diff is too large to scan whole", "T1"),
               "checks-red": ("Gates", "a check failed at this head", "-"),
               "review-changes": ("Gates", "the reviewer asked for changes at this head", "-"),
               "qa-fail": ("Gates", "a QA agent failed this head", "-")}


# -------------------------------------------------------- the test scanner

TEST_DECL = re.compile(
    r"^\s*(?:(?:it|test|describe|context|scenario)(?:\.each\([^)]*\))?\s*\("
    r"|(?:async\s+)?def\s+test_|#\[(?:tokio::)?test\]|func\s+Test[A-Z_]"
    r"|(?:function\s+)?test_[A-Za-z0-9_]+\s*\(\)\s*\{|@test\b|(?:public\s+)?void\s+test[A-Z]|@Test\b)")
TEST_SKIP = re.compile(
    r"\.(?:skip|only|todo)\s*\(|\b(?:xit|xdescribe|xtest|xcontext|fit|fdescribe)\s*\(|@pytest\.mark\.(?:skip|skipif|xfail)"
    r"|\bpytest\.(?:skip|xfail)\s*\(|@unittest\.(?:skip\w*|expectedFailure)|#\[ignore\]|\bt\.Skip(?:Now|f)?\s*\("
    r"|^\s*skip\b|@Disabled\b|@Ignore\b")
ASSERTION = re.compile(
    r"\bexpect\s*\(|\bassert\w*!?\s*[(\s]|\bassert_\w+|\.should\b|\bt\.(?:Error|Errorf|Fatal|Fatalf|Fail)\b"
    r"|\brequire\.[A-Z]\w*\(|\bok\s*\(|\b(?:deep)?(?:Strict)?Equal\s*\(")
EXACT = re.compile(
    r"\.(?:toBe|toEqual|toStrictEqual|toHaveLength|toMatchObject|toHaveBeenCalledWith|toHaveBeenCalledTimes)\s*\("
    r"|\bassert_eq!?|\bassertEqual\b|\bassertEquals\b|\bassert_equal\b|\bassert\s+[^=\n]*==|\b(?:deep)?[Ss]trictEqual\b"
    r"|\brequire\.Equal\b|\bassert\.Equal\b")
LOOSE = re.compile(
    r"\.(?:toBeTruthy|toBeFalsy|toBeDefined|toBeUndefined|toBeNull|toHaveBeenCalled)\s*\(\s*\)"
    r"|\.(?:toContain|toMatch|toBeGreaterThan(?:OrEqual)?|toBeLessThan(?:OrEqual)?|toBeCloseTo)\s*\("
    r"|\bassertTrue\b|\bassertIsNotNone\b|\bassertIn\b|\bassert_contains\b|\bassert\s+\w+\s*$|\bassertNotNull\b"
    r"|\.includes\(|\bcontains\(|\brequire\.(?:True|NotNil|Contains)\b|\bassert\.(?:True|NotNil|Contains)\b")
TOLERANCE = re.compile(r"timeout|tolerance|epsilon|retries|retry|toBeCloseTo|rtol|atol|delta|threshold|sleep|wait", I)
NUMBER = re.compile(r"\d+(?:\.\d+)?")
# A statement that calls a function: `expectSum(1, 2, 3);`, `await check.all(x)`
# (group `call`), `_ck_assert_sum 1 2 3` (a shell helper, group `cmd`).
HELPER_CALL = re.compile(
    r"^\s*(?:await\s+)?(?!(?:if|for|while|switch|catch|function|elif|with|return|def|fn)\b)"
    r"(?P<call>(?:[A-Za-z_$][\w$]*\.)*[A-Za-z_$][\w$]*)!?\s*\("
    r"|^\s*(?P<cmd>_?[a-z][a-z0-9]*(?:_[a-z0-9]+)+)(?:\s|$)")
# Where the test files define a function, and where they call one.
DEF_RE = re.compile(
    r"(?:\bfunction\s*\*?\s+|\bdef\s+|\bfn\s+|\b(?:const|let|var)\s+)([A-Za-z_$][\w$]*)"
    r"(?=\s*(?:\(|=\s*(?:async\s*)?(?:function\b|\(|[A-Za-z_$][\w$]*\s*=>)))"
    r"|^\s*(?:function\s+)?([A-Za-z_][\w-]*)\s*\(\)\s*\{?", re.M)
CALL_RE = re.compile(r"([A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)*)\s*\(")
# The frameworks' own assertions: a line that is one of these is an
# assertion, never a helper standing in for some.
BUILTIN_ASSERT = re.compile(
    r"^\s*(?:await\s+)?(?:expect|assert|ok|should|self\.assert\w*|t\.\w+|require\.\w+|assert\.\w+|assert_\w+!?"
    r"|assert!|debug_assert\w*!)\s*[(\s]")


def _count(rx, lines):
    return sum(1 for line in lines if rx.search(line))


def _symbols_in(text, defined, called):
    for m in DEF_RE.finditer(text):
        defined.add(m.group(1) or m.group(2))
    called.update(CALL_RE.findall(text))


def base_test_symbols(repo_dir, rev, base_files, paths, max_blob=512 << 10, max_total=32 << 20):
    """The functions the base branch's test files define, and the ones they
    call: what a new call in a test must be to stand in for assertions. And
    which of the base's Rust integration test files (INTEGRATION_TEST)
    declare a test there. Read blob by blob through `git cat-file`, small
    blobs only, within a total cap: a file not read is not known to hold one."""
    defined, called, declaring = set(), set(), set()
    tests = [p for p in base_files if paths.test(p) and "\n" not in p][:5000]
    if not repo_dir or not rev or not tests:
        return defined, called, declaring
    git = ["git", "-C", repo_dir, "cat-file"]
    try:
        check = subprocess.run(git + ["--batch-check"], input="".join(f"{rev}:{p}\n" for p in tests).encode(),
                               capture_output=True, timeout=30).stdout.decode("utf-8", "replace").splitlines()
        want, total = [], 0
        for path, line in zip(tests, check):
            parts = line.split()
            if len(parts) == 3 and parts[1] == "blob" and int(parts[2]) <= max_blob and total + int(parts[2]) <= max_total:
                want.append((parts[0], path))
                total += int(parts[2])
        if not want:
            return defined, called, declaring
        out = subprocess.run(git + ["--batch"], input="".join(f"{s}\n" for s, _ in want).encode(),
                             capture_output=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError, ValueError):
        return defined, called, declaring
    i = 0
    for _, path in want:
        nl = out.find(b"\n", i)
        if nl < 0:
            break
        head = out[i:nl].split()
        if len(head) != 3:
            break
        size = int(head[2])
        text = out[nl + 1:nl + 1 + size].decode("utf-8", "replace")
        _symbols_in(text, defined, called)
        if INTEGRATION_TEST.search(path) and _count(TEST_DECL, text.split("\n")):
            declaring.add(path)
        i = nl + 1 + size + 1
    return defined, called, declaring


def _helper(line, defined, called):
    """A new call that stands in for assertions: one the test files define,
    or (a function call) one they already call. A framework assertion is not."""
    m = HELPER_CALL.search(line)
    if not m or BUILTIN_ASSERT.search(line) or TEST_DECL.search(line):
        return False
    if m.group("cmd"):
        return m.group("cmd") in defined
    name = m.group("call")
    return name.rsplit(".", 1)[-1] in defined or name in called


def scan_tests(files, paths, symbols=(frozenset(), frozenset())):
    """What the change does to its tests: [(path, what)]. <symbols> is the
    base's (defined, called) from base_test_symbols."""
    out = []
    defined, called = set(symbols[0]), set(symbols[1])
    for f in files:  # a helper the change itself adds to its tests counts as defined
        if paths.test(f["path"]) and f["status"] != "deleted":
            _symbols_in("\n".join(f["added"]), defined, set())
    for f in files:
        path = f["path"]
        if f["status"] == "renamed" and f["old_path"] and paths.test(f["old_path"]) and not paths.test(path):
            out.append((f["old_path"], f"moved out of the tests (renamed to {path}): a deleted test"))
            continue
        if not paths.test(path):
            continue
        if f["status"] == "deleted":
            out.append((path, "deleted the test file"))
            continue
        gone = _count(TEST_DECL, f["removed"]) - _count(TEST_DECL, f["added"])
        if gone > 0:
            out.append((path, f"removed {gone} test case(s)"))
        skips = _count(TEST_SKIP, f["added"]) - _count(TEST_SKIP, f["removed"])
        if skips > 0:
            out.append((path, f"added {skips} skip/only/todo/xfail marker(s)"))
        # Fewer assertions is a finding unless the change also added a call
        # to a test helper where they went - assertions moved, not deleted.
        fewer = _count(ASSERTION, f["removed"]) - _count(ASSERTION, f["added"])
        helpers = sum(1 for line in f["added"] if _helper(line, defined, called))
        if fewer > 0 and helpers == 0:
            out.append((path, f"{fewer} fewer assertion(s)"))
        if (_count(EXACT, f["removed"]) > _count(EXACT, f["added"])
                and _count(LOOSE, f["added"]) > _count(LOOSE, f["removed"])):
            out.append((path, "exact assertion(s) loosened (an exact match turned into a truthy/contains check)"))
        for hunk in f["hunks"]:
            gone_lines = [b for op, b in hunk if op == "-" and TOLERANCE.search(b)]
            for b in (b for op, b in hunk if op == "+" and TOLERANCE.search(b)):
                shape = NUMBER.sub("#", b.strip())
                for old in gone_lines:
                    if NUMBER.sub("#", old.strip()) != shape:
                        continue
                    pairs = zip((float(x) for x in NUMBER.findall(old)), (float(x) for x in NUMBER.findall(b)))
                    if any(new > was for was, new in pairs):
                        out.append((path, "raised a timeout or tolerance: " + b.strip()[:120]))
                        break
    return out


# -------------------------------------------------------- dependency change

DEP_FILES = re.compile(r"(?:^|/)(?:package\.json|Cargo\.toml|requirements[^/]*\.txt|constraints[^/]*\.txt|pyproject\.toml"
                       r"|go\.mod|Gemfile|composer\.json)$")
NPM_DEP = re.compile(r'^\s*"(@?[\w./-]+)"\s*:\s*"((?:[\^~<>=]*\s*v?\d[^"]*)|workspace:[^"]*|npm:[^"]*|(?:git|github|file|link):[^"]*|\*|latest)"')
NPM_NOT_DEPS = {"version", "node", "npm", "bun", "pnpm", "yarn", "name", "description", "main", "types", "license"}
CARGO_DEP = re.compile(r'^\s*([\w-]+)\s*=\s*(?:"([^"]+)"|\{[^}]*\bversion\s*=\s*"([^"]+)")')
CARGO_NOT_DEPS = {"version", "edition", "name", "rust-version", "authors", "license", "description", "resolver",
                  "readme", "repository", "homepage", "documentation", "publish", "default-run", "build"}
PY_DEP = re.compile(r'^\s*"?([A-Za-z0-9][A-Za-z0-9._-]*)(?:\[[^\]]*\])?\s*(?:(==|>=|~=|<=|>|<|!=)\s*([0-9][^",;\s]*))?\s*"?,?\s*(?:#.*)?$')
GO_DEP = re.compile(r"^\s*(?:require\s+)?([\w.\-]+/[\w./\-]+)\s+(v\d[^\s]*)")
GEM_DEP = re.compile(r"""^\s*gem\s+['"]([\w-]+)['"](?:\s*,\s*['"][~><=\s]*([\d][^'"]*)['"])?""")


def _major(v):
    m = re.search(r"(\d+)(?:\.(\d+))?", v or "")
    if not m:
        return None
    return f"0.{m.group(2) or 0}" if m.group(1) == "0" else m.group(1)


def _deps(path, lines):
    out = {}
    name = path.rsplit("/", 1)[-1]
    for line in lines:
        m = None
        if name in ("package.json", "composer.json"):
            m = NPM_DEP.match(line)
            if m and m.group(1) not in NPM_NOT_DEPS:
                out[m.group(1)] = m.group(2)
        elif name == "Cargo.toml":
            m = CARGO_DEP.match(line)
            if m and m.group(1) not in CARGO_NOT_DEPS:
                out[m.group(1)] = m.group(2) or m.group(3)
        elif name == "go.mod":
            m = GO_DEP.match(line)
            if m:
                out[m.group(1)] = m.group(2)
        elif name == "Gemfile":
            m = GEM_DEP.match(line)
            if m:
                out[m.group(1)] = m.group(2) or ""
        elif name.endswith(".txt") or name == "pyproject.toml":
            if name == "pyproject.toml" and "=" in line and not line.strip().startswith('"'):
                continue  # a key, not a dependency string
            m = PY_DEP.match(line)
            if m and line.strip() and not line.strip().startswith(("#", "-", "[")):
                out[m.group(1).lower()] = m.group(3) or ""
    return out


def scan_deps(files):
    found = []
    for f in files:
        if not DEP_FILES.search(f["path"]) or f["status"] == "deleted":
            continue
        was, now = _deps(f["path"], f["removed"]), _deps(f["path"], f["added"])
        for dep, v in now.items():
            if dep not in was:
                found.append((f["path"], f"new dependency {dep} {v}".strip()))
            elif _major(was[dep]) and _major(v) and _major(was[dep]) != _major(v):
                found.append((f["path"], f"major upgrade of {dep}: {was[dep]} -> {v}"))
    return found


# ----------------------------------------------------------------- the call

SUPPRESSION = re.compile(
    r"cel[-_ ]?checkpoint\s*[:=]|checkpoint[-_](?:ignore|allow|skip)|gitleaks:allow|pragma:\s*allowlist|\bnosec\b"
    r"|\bnoqa\b|NOSONAR|nosemgrep|trufflehog:ignore|detect-secrets", I)


def _extra(overlay, repo_rules):
    """The overlay and the repo's rules, merged ADDITIVELY: lists append."""
    out = {"sensitive": [], "tests": [], "ui": [], "partners": [], "personal_fields": [], "cases": {}}
    for src in (overlay or {}, repo_rules or {}):
        if not isinstance(src, dict):
            continue
        for k in ("sensitive", "tests", "ui", "partners", "personal_fields"):
            v = src.get(k)
            if isinstance(v, list):
                out[k] += [x for x in v if isinstance(x, str) and x.strip()]
        cases = src.get("cases")
        if isinstance(cases, dict):
            for cid, globs in cases.items():
                if cid in CASE and isinstance(globs, list):
                    out["cases"].setdefault(cid, []).extend(g for g in globs if isinstance(g, str) and g.strip())
    return out


def _clip(s, n=100):
    s = s.strip()
    return s if len(s) <= n else s[: n - 1] + "\u2026"


def _secret(line):
    for category, rule in hygiene.SECRET_RULES.items():
        if rule.search(line):
            return category
    return None


REDACTED = "[redacted]"


def _redact(text):
    """The text with every span the secret rules match replaced: the same rules _secret reads, the value withheld."""
    for rule in hygiene.SECRET_RULES.values():
        text = rule.sub(REDACTED, text)
    return text


def _scan(inp, files, paths, extra):
    """What the rules see on a diff, read once for evaluate() and locate() alike:
    hits - each case's evidence (its first EVIDENCE_CAP pieces: the file, what was
    seen, and the line and matched text where a line tripped it); suppressions -
    the suppression comments added; skipped - the machine-written files not read,
    each with the source of its build that stood for it; written - every
    machine-written file; declaring - the integration test files that declare a
    test. So a signal located on an old call is the one a new call would keep."""
    case_globs = {cid: _globs(gs) for cid, gs in extra["cases"].items()}
    partners = [re.compile(re.escape(h), I) for h in extra["partners"]]
    personal_extra = [re.compile(r"\b" + re.escape(n) + r"\b", I) for n in extra["personal_fields"]]
    personal = re.compile(r"\b(?:" + PERSONAL + r")\b", I)

    hits = {}  # case id -> [evidence]

    def hit(cid, path, what, line=None, match=None, side=None):
        """One piece of evidence: the file and what was seen. Where a line
        tripped the case, its line in the new file (in the old one, with side
        old) and the matched text; a path case keeps the word that matched. A
        secret keeps its line and never its value (no match)."""
        ev = hits.setdefault(cid, [])
        if len(ev) < EVIDENCE_CAP:
            e = {"file": path, "what": _clip(_redact(what)), "line": line, "match": _clip(match, 80) if match else None}
            if side:
                e["side"] = side
            ev.append(e)

    suppressions = []
    # a machine-written file's lines are not read when the change also changes a source file of its build
    written, skipped = _sources(files, paths)
    for f in files:
        p = f["path"]
        is_test, is_doc, unread = paths.test(p), paths.doc(p), p in skipped
        for ln, cat in f["secret_lines"]:  # a skipped body's secret: read from the whole diff (_secret_lines), never cut
            hit("access-secret-literal", p, f"a {cat} in an added line", line=ln)
        for ln, line in zip(f["added_no"], f["added"]):
            if SUPPRESSION.search(line) and len(suppressions) < 20:
                suppressions.append({"file": p, "line": _clip(_redact(line))})
            cat = _secret(line)
            if cat:  # never the value: the category and where
                hit("access-secret-literal", p, f"a {cat} in an added line", line=ln)
        for c in CASES:
            if is_test and not c.get("tests"):
                continue
            if is_doc and not c.get("docs"):
                continue
            m = c["path"].search(p) if c.get("path") is not None else None
            if m:
                hit(c["id"], p, SEEN_PATH, match=m.group(0).strip("/._-"))
            if c["id"] in case_globs and _any(case_globs[c["id"]], p):
                hit(c["id"], p, SEEN_OVERLAY)
            if c.get("new_path") is not None and f["status"] == "added" and c["new_path"].search(p):
                hit(c["id"], p, SEEN_NEW)
            if unread:
                continue
            if c.get("added") is not None:
                for ln, line in zip(f["added_no"], f["added"]):
                    m = c["added"].search(line)
                    if m:
                        hit(c["id"], p, f"adds {m.group(0)}: {line}", line=ln, match=m.group(0))
                        break
            if c.get("removed") is not None:
                for ln, line in zip(f["removed_no"], f["removed"]):
                    m = c["removed"].search(line)
                    if m:
                        hit(c["id"], p, f"removes {line}", line=ln, match=m.group(0), side="old")
                        break
        if is_test or is_doc or unread:
            continue
        for ln, line in zip(f["added_no"], f["added"]):
            if partners:
                for rx in partners:
                    m = rx.search(line)
                    if m:
                        hit("msg-webhooks", p, f"names a partner: {line}", line=ln, match=m.group(0))
            schema = bool(SCHEMA_PATH.search(p))
            m = personal.search(line) if schema else None
            if m:
                hit("privacy-new-data", p, f"a personal-data field ({m.group(0)}): {line}", line=ln, match=m.group(0))
            for rx in personal_extra:
                m = rx.search(line)
                if not m:
                    continue
                if schema:
                    hit("privacy-new-data", p, f"a sensitive field the overlay names: {line}", line=ln, match=m.group(0))
                elif LOG_CALL.search(line):
                    hit("privacy-logs", p, f"logs or sends a sensitive field the overlay names: {line}", line=ln,
                        match=m.group(0))
            m = personal.search(line)
            if LOG_CALL.search(line) and m:
                hit("privacy-logs", p, f"logs or sends a personal field: {line}", line=ln, match=m.group(0))

    # the base's test helpers, and its integration test files that declare a
    # test: given (tests), or read from the repo at the base
    ts = inp.get("test_symbols")
    if isinstance(ts, dict):
        symbols, declaring = (set(ts.get("defined") or []), set(ts.get("called") or [])), set(ts.get("tests") or [])
    else:
        # a batch of PRs on one base hands in what its base's test files hold, read once for them all (_preview_base)
        *symbols, declaring = inp.get("base_symbols") or base_test_symbols(
            inp.get("repo_dir"), inp.get("base_sha"), inp.get("base_files") or [], paths)
    for path, what in scan_tests(files, paths, symbols):
        hit("ship-tests", path, what)
    for path, what in scan_deps(files):
        hit("access-deps", path, what)
    return {"hits": hits, "suppressions": suppressions, "skipped": skipped, "written": written, "declaring": declaring}


def _judge(inp):
    """The call and what it was made from: (call, seen). evaluate records the call; the preview (preview_batch) shows it."""
    facts = inp.get("facts") or {}
    overlay = inp.get("overlay") if isinstance(inp.get("overlay"), dict) else None
    extra = _extra(overlay, inp.get("repo_rules"))
    paths = Paths(extra)
    files, truncated = _change(inp, paths)
    scan = _scan(inp, files, paths, extra)
    hits, skipped, written = scan["hits"], scan["skipped"], scan["written"]
    suppressions, declaring = scan["suppressions"], scan["declaring"]
    sensitive = _globs(extra["sensitive"])

    # ---- what was seen: everything the rules decide from, and no rule yet
    paths_changed = [f["path"] for f in files]
    ui = [p for p in paths_changed if paths.ui_file(p)]
    covered = {e["file"] for cid, ev in hits.items() for e in ev}
    code = [p for p in paths_changed if paths.code(p)]
    untested, cleared, counted = _tests_of(code, files, inp.get("base_files") or [], paths, declaring)
    seen = {
        "cases": hits,
        "skipped": sorted(skipped),
        "ui_files": len(ui),
        "ui_paths": ui[:20],
        "truncated": truncated,
        "gates": {"checks": facts.get("checks"), "approval": facts.get("approval"), "qa": facts.get("qa"),
                  "recording": facts.get("recording")},
        "afk": bool(facts.get("afk")),
        "overlay_paths": [p for p in paths_changed if _any(sensitive, p) and p not in covered],
        "changed_lines": sum((f["added_count"] or 0) + (f["removed_count"] or 0) for f in files if paths.counted(f["path"])),
        "files": len(files),
        "code_files": len(code),
        "review_rounds": facts.get("review_rounds"),
        "changes_rounds": facts.get("changes_rounds"),
        "gate_failures": facts.get("gate_failures"),
        "author_kind": facts.get("author_kind"),
        "author": facts.get("author"),
        "reverted_files": sorted(set(facts.get("reverted_files") or []) & set(paths_changed)),
        "untested": untested,
        "cleared": cleared,
        "scope_drift": facts.get("scope_drift"),
    }
    out = decide(seen)
    out.update({
        "overlay": bool(overlay),
        "signals": {
            "files": seen["files"],
            "changed_lines": seen["changed_lines"],
            "code_files": seen["code_files"],
            "ui_files": seen["ui_files"],
            "t2_cases": sorted(cid for cid in hits if RULES["effects"].get(cid) == "points"),
            "suppressions_added": suppressions,
            "author_kind": seen["author_kind"],
            "review_rounds": seen["review_rounds"],
            "changes_rounds": seen["changes_rounds"],
            "gate_failures": seen["gate_failures"],
            "reverted_files": seen["reverted_files"],
            "coverage": None,
            "ci_rerun_at_head": None,
            "flaky_tests": None,
            "blocking_findings_fixed": None,
            "owned_files": None,
            "handover_assumptions": None,
            "contradicts_decision": None,
            # the review's scope drift at this head, read from the PR's run
            # (lib/checkpoint.sh): a process signal from r3
            "scope_drift": seen["scope_drift"],
        },
        "gates": seen["gates"],
        # what the machine-written rule read: how many machine-written files
        # were read in full and how many skipped, and for the skipped (the
        # first EVIDENCE_CAP) the source of the same build that stood for each
        "machine_written": {"read": len(written) - len(skipped), "skipped": len(skipped),
                            "by": [{"file": p, "source": skipped[p]} for p in sorted(skipped)[:EVIDENCE_CAP]]},
        # what untested-area read: each changed file some test clears, with
        # every ground that holds (fewest first), and the change's own test
        # files that were counted - so a replay can decide the signal again
        "tested": {"files": sorted(cleared, key=lambda c: (len(c["by"]), c["file"]))[:EVIDENCE_CAP],
                   "more": max(0, len(cleared) - EVIDENCE_CAP), "tests": counted[:EVIDENCE_CAP]},
    })
    return out, seen


def evaluate(inp):
    """The call on one head, as the record keeps it (_judge)."""
    return _judge(inp)[0]


# THE PREVIEW (cel checkpoint preview): the same call, judged from a PR's changed files at its head and the base branch, for the
# dashboard's open PR cards. It reads only what the local checkout holds (the shell fetched the heads and bases first), and it
# records nothing. The forge's checks, reviews and QA, and who wrote the PR, are not read, so the answer says so; a PR that
# changes a screen says that the real call also asks for a QA result, rather than being called as though it had none.
PREVIEW_UNREAD = ["checks", "reviews and approvals", "QA results", "who wrote it"]
PREVIEW_NOTE = "Preview from the changed files only. Checks, reviews, QA and who wrote it are not included, and nothing is recorded."
PREVIEW_UI_NOTE = " It changes a screen, so the real check will also want a QA result."
PREVIEW_MAX = 2097152


def _git(repo_dir, *args):
    """git's standard output for one read of the checkout; a failure raises."""
    done = subprocess.run(["git", "-C", repo_dir, "-c", "core.quotePath=false", *args], capture_output=True, timeout=120)
    if done.returncode != 0:
        raise RuntimeError(done.stderr.decode("utf-8", "replace").strip() or f"git {args[0]} failed")
    return done.stdout


def _has_commit(repo_dir, sha):
    return subprocess.run(["git", "-C", repo_dir, "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True).returncode == 0


def _preview_base(repo_dir, overlay, base_sha):
    """What the judge reads from the base branch: the same for every PR on it, so a batch reads it once. The base's test files
    are most of a preview's work (seconds for a large repo), and none of it changes from one PR to the next."""
    base_files = _git(repo_dir, "ls-tree", "-r", "--name-only", base_sha).decode("utf-8", "replace").splitlines()
    try:
        rules = json.loads(_git(repo_dir, "show", f"{base_sha}:.cel/checkpoint/rules.json").decode("utf-8", "replace"))
    except (RuntimeError, ValueError):
        rules = None
    rules = rules if isinstance(rules, dict) else None
    reverted = sorted({p for p in _git(repo_dir, "log", base_sha, "--since=30 days ago", "-E", "--grep=^Revert ",
                                       "--format=", "--name-only").decode("utf-8", "replace").splitlines() if p})
    paths = Paths(_extra(overlay, rules))
    symbols = tuple(frozenset(part) for part in base_test_symbols(repo_dir, base_sha, base_files, paths))
    return {"base_files": base_files, "repo_rules": rules, "facts": {"reverted_files": reverted, "qa": "unread"}, "base_symbols": symbols}


def _preview_one(repo_dir, overlay, item, base):
    head, base_sha = item["head"], item["base_sha"]
    mb = _git(repo_dir, "merge-base", base_sha, head).decode("utf-8", "replace").strip()
    tmp = tempfile.mkdtemp(prefix="ck-preview-")
    try:
        diff_file, names_file = os.path.join(tmp, "diff"), os.path.join(tmp, "names")
        with open(diff_file, "wb") as fh:
            fh.write(_git(repo_dir, "diff", "--no-color", "--no-ext-diff", "-M", mb, head))
        with open(names_file, "wb") as fh:
            fh.write(_git(repo_dir, "diff", "--raw", "--numstat", "-z", "-M", mb, head))
        out, seen = _judge({**base, "diff_file": diff_file, "names_file": names_file, "max": PREVIEW_MAX, "overlay": overlay,
                            "repo_dir": repo_dir, "base_sha": base_sha})
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return {"head": head, "call": out.get("call"), "score": out.get("score"),
            "floors": [{"case": f.get("case"), "title": f.get("title"), "floor": f.get("floor")} for f in out.get("floors") or []],
            "ui_paths": seen["ui_paths"], "ui_files": seen["ui_files"], "truncated": seen["truncated"],
            "unread": PREVIEW_UNREAD, "note": PREVIEW_NOTE + (PREVIEW_UI_NOTE if seen["ui_files"] else "")}


def preview_batch(inp):
    """One repo's batch: {repo_dir, overlay, items: [{number, head, base_sha}]} -> {prs: {number: the preview | {error}}}. A PR
    whose head is not in the checkout, or whose diff cannot be read, is an error for that PR alone."""
    repo_dir = inp["repo_dir"]
    overlay = inp.get("overlay") if isinstance(inp.get("overlay"), dict) else None
    prs, bases = {}, {}
    for item in inp.get("items") or []:
        key = str(item["number"])
        if not item.get("base_sha") or not _has_commit(repo_dir, item["head"]):
            prs[key] = {"error": "its head could not be fetched from the forge"}
            continue
        try:
            base_sha = item["base_sha"]
            if base_sha not in bases:
                bases[base_sha] = _preview_base(repo_dir, overlay, base_sha)
            prs[key] = _preview_one(repo_dir, overlay, item, bases[base_sha])
        except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as err:
            prs[key] = {"error": f"its changed files could not be read: {str(err)[:200]}"}
    return {"prs": prs}


def locate(inp):
    """WHERE A CALL'S SIGNALS TRIPPED, read from its diff the way evaluate() reads
    a new call (lib/checkpoint.sh's locations: a call recorded before lines were
    kept, or a T2 signal it kept no location for). For each case asked, the
    evidence _scan keeps for it - none when no line of the diff matches it; the
    UI files of the change, which ui-no-qa's evidence names; and whether the diff
    was cut at its size cap."""
    overlay = inp.get("overlay") if isinstance(inp.get("overlay"), dict) else None
    extra = _extra(overlay, inp.get("repo_rules"))
    paths = Paths(extra)
    files, truncated = _change(inp, paths)
    hits = _scan(inp, files, paths, extra)["hits"]
    return {"cases": {cid: hits.get(cid, []) for cid in inp.get("cases") or []},
            "ui_paths": [f["path"] for f in files if paths.ui_file(f["path"])][:20],
            "truncated": truncated}


def cut_op(inp):
    """The diff text the rules read, written to inp["out"] (the explanation's prompt is that text); prints whether it was cut."""
    overlay = inp.get("overlay") if isinstance(inp.get("overlay"), dict) else None
    opener = _opener(inp)
    text, truncated = cut(_names(inp, opener), opener, inp.get("max"), Paths(_extra(overlay, inp.get("repo_rules"))))
    with open(inp["out"], "w", encoding="utf-8") as fh:
        fh.write(text)
    return {"truncated": truncated}


def _step(table, n):
    for over, pts in table:
        if n > over:
            return pts
    return 0


def decide(seen, rules=None):
    """The call from what was seen on a head, under a rules version (default
    the installed one): floors, points, process signals, the score's band and
    the call. evaluate() makes every call through here, and a replay
    (gate.py) remakes a recorded call through here from seen_of(record)."""
    rules = rules or RULES
    effects = rules["effects"]
    afk = bool(seen.get("afk"))
    gates = seen.get("gates") or {}

    # ---- floors: the highest wins
    floors = []

    def floor(cid, evidence):
        effect = effects.get(cid, "ask")
        if effect not in ("ask", "t0", "block"):
            return
        c = CASE.get(cid) or dict(zip(("group", "title", "tier"), FLOOR_TITLE.get(cid, ("?", cid, "?"))))
        floors.append({"case": cid, "group": c["group"], "title": c["title"], "tier": c["tier"],
                       "floor": "block" if effect == "block" else "ask", "decide_first": effect == "t0" and afk,
                       "evidence": evidence})

    for cid, ev in seen.get("cases", {}).items():
        floor(cid, ev)
    # A QA result for the UI floor: an approval from a QA agent, or a QA recording of this head that came out ok
    # (lib/qa-record.sh). A recording is evidence to look at, not a verdict, so it does not lift any other gate.
    # `unread` is the preview's alone: nobody looked for a result, which is not the same as there being none.
    if seen.get("ui_files") and gates.get("qa") not in ("approved", "unread") and gates.get("recording") != "ok":
        floor("ui-no-qa", [{"file": p, "what": "UI file"} for p in seen.get("ui_paths") or []])
    if seen.get("truncated"):
        floor("unscanned", [])
    # Content-independent block floors: a definite failure at this head. A
    # review or a check that has simply not finished is a gate `cel pr land`
    # still enforces, not a block on the change.
    if gates.get("checks") == "red":
        floor("checks-red", [])
    if gates.get("approval") == "changes":
        floor("review-changes", [])
    if gates.get("qa") == "changes":
        floor("qa-fail", [])

    # ---- score
    points = []

    def add(signal, n, detail):
        if n:
            points.append({"signal": signal, "points": n, "detail": detail})

    t2 = sorted(cid for cid in seen.get("cases", {}) if effects.get(cid) == "points")
    if t2:
        add("t2-cases", min(rules["t2_max"], rules["t2_points"] * len(t2)), ", ".join(t2))
    own = seen.get("overlay_paths") or []
    if own:
        add("overlay-path", rules["overlay_points"], ", ".join(own[:5]))
    lines, nfiles = seen.get("changed_lines") or 0, seen.get("files") or 0
    add("changed-lines", _step(rules["lines"], lines), f"{lines} lines")
    add("files", _step(rules["files"], nfiles), f"{nfiles} files")
    if seen.get("code_files"):
        add("coverage", rules["coverage_unknown"], "unknown on code files (no coverage report is read yet)")
    rounds = seen.get("review_rounds")
    if isinstance(rounds, int) and rounds > 1:
        add("review-rounds", rules["review_round"] * (rounds - 1), f"{rounds} rounds")
    if seen.get("author_kind") in ("listed", "other"):
        add("author", rules["outside_author"], f"an outside author ({seen.get('author') or '?'})")
    reverted = seen.get("reverted_files") or []
    if reverted:
        add("reverted", rules["reverted"], ", ".join(reverted[:5]))
    score = sum(p["points"] for p in points)

    # ---- process signals
    process = []
    grounds = set(rules["tested_by"])
    untested = (seen.get("untested") or []) + [c["file"] for c in seen.get("cleared") or []
                                                if not grounds & set(c["by"])]
    # a record lists the first EVIDENCE_CAP of the files it cleared: under
    # rules that count fewer grounds, nothing says the rest still have a test
    more = seen.get("cleared_more")
    if more and not grounds.issuperset(GROUNDS):
        untested.append(f"{more} more file(s) the record does not list")
    if untested:
        process.append({"signal": "untested-area", "detail": "no test names " + ", ".join(untested[:5])})
    changes = seen.get("changes_rounds")
    if isinstance(changes, int) and changes >= rules["disagreement_rounds"]:
        process.append({"signal": "review-disagreement", "detail": f"{changes} rounds of changes"})
    failures = seen.get("gate_failures")
    if isinstance(failures, int) and failures > rules["gate_failures_over"]:
        process.append({"signal": "gate-failed", "detail": f"CI failed {failures} times on this branch"})
    # from r3: the PR's reviewer says, at this head, that the change drifted
    # from its handover (read from the PR's run; null when it has none there)
    drift = seen.get("scope_drift")
    if drift not in (None, "none"):
        process.append({"signal": "scope-drift",
                        "detail": f"the review at this head says the change drifted from its handover: {drift}"})

    # ---- the call: the strictest of floors, score band and process signals
    band = "block" if score >= rules["block_from"] else "ask" if score >= rules["ask_from"] else "land"
    call = band
    for fl in floors:
        if BLOCK_RANK[fl["floor"]] > BLOCK_RANK[call]:
            call = fl["floor"]
    if process and call == "land":
        call = "ask"

    reasons = [f"{fl['floor']} floor: {fl['case']} ({fl['title']})"
               + (f" - {fl['evidence'][0]['file']}: {fl['evidence'][0]['what']}" if fl["evidence"] else "")
               for fl in sorted(floors, key=lambda x: -BLOCK_RANK[x["floor"]])]
    reasons += [f"process: {p['signal']} ({p['detail']})" for p in process]
    reasons += [f"+{p['points']} {p['signal']} ({p['detail']})" for p in points]
    t0 = sorted({fl["case"] for fl in floors if effects.get(fl["case"]) == "t0"})
    return {
        "rules": rules["version"],
        "call": call,
        "score": score,
        "band": band,
        "floors": floors,
        "points": points,
        "process": process,
        "t0": {"mode": "decide-first" if afk else "ask", "cases": t0},
        "reasons": reasons,
    }


def _listed(v, *keys):
    """A record's list of files, each entry naming <keys> as text, or None
    when it is not one. A list the record does not keep is empty."""
    v = [] if v is None else v
    ok = isinstance(v, list) and all(isinstance(x, dict) and all(isinstance(x.get(k), str) for k in keys) for x in v)
    return v if ok else None


def seen_of(record):
    """What a recorded call saw, read back from its record (floors, points,
    process signals, signals, gates, t0, tested, machine_written) - the input
    decide() remakes the call from. None when the record keeps no signals to
    replay, or keeps a list of files that cannot be read (a floor's evidence,
    `tested`, `machine_written`: every entry names its file): the replay lists
    such a call as unreplayable. A call of the first rules has no `tested`:
    its untested files stay as recorded.

    `skipped` is the machine-written files the record proves were the
    change's own output, each by the PATH of a source file of the same build
    (_source_of). A later call says so itself (machine_written.by, the file
    and its source, the first EVIDENCE_CAP of them: a file past those is not
    proven, and neither is a pair whose paths do not bear it out). A call of
    the first rules proves it by a file it lists as untested, which those
    rules counted a code file, or for a lockfile by its manifest named in a
    floor's evidence. Nothing else it holds is proof: not its count of code
    files, and not a file named only in a floor's evidence (the record does
    not say that was a code file: the product's overlay or the repository's
    rules may have called it a test)."""
    sig = record.get("signals")
    if not isinstance(sig, dict):
        return None
    floors = [f for f in record.get("floors") or [] if isinstance(f, dict) and isinstance(f.get("case"), str)]
    tested, written = record.get("tested", {}), record.get("machine_written", {})
    if not isinstance(tested, dict) or not isinstance(written, dict):
        return None
    lists = [_listed(f.get("evidence"), "file") for f in floors]
    cleared, by = _listed(tested.get("files"), "file"), _listed(written.get("by"), "file", "source")
    if (cleared is None or by is None or None in lists or type(tested.get("more", 0)) is not int
            or not all(isinstance(c.get("by"), list) and all(isinstance(g, str) for g in c["by"]) for c in cleared)):
        return None
    cases = {f["case"]: ev for f, ev in zip(floors, lists) if f["case"] not in FLOOR_TITLE}
    for cid in sig.get("t2_cases") or []:
        cases.setdefault(cid, [])
    ui = next((ev for f, ev in zip(floors, lists) if f["case"] == "ui-no-qa"), [])

    def detail(items, signal, prefix=""):
        d = next((i.get("detail") or "" for i in items if isinstance(i, dict) and i.get("signal") == signal), None)
        return [] if d is None else [x for x in d[len(prefix):].split(", ") if x] if d.startswith(prefix) else [d]

    points, process = record.get("points") or [], record.get("process") or []
    named = re.fullmatch(r"an outside author \((.*)\)", (detail(points, "author") or [""])[0])
    untested = detail(process, "untested-area", "no test names ")
    if "machine_written" in record:
        skipped = [b["file"] for b in by
                   if _source_of(b["file"], {b["source"]}, [b["source"]] if PLAIN.source(b["source"]) else [])]
    else:
        sources = sorted(p for p in untested if PLAIN.source(p))
        changed = {e["file"] for ev in lists for e in ev} | set(untested)
        skipped = sorted(p for p in changed if _source_of(p, changed, sources))
    return {
        "cases": cases,
        "skipped": skipped,
        "ui_files": sig.get("ui_files") or 0,
        "ui_paths": [e["file"] for e in ui],
        "truncated": any(f["case"] == "unscanned" for f in floors),
        "gates": record.get("gates") if isinstance(record.get("gates"), dict) else {},
        "afk": (record.get("t0") or {}).get("mode") == "decide-first",
        "overlay_paths": detail(points, "overlay-path"),
        "changed_lines": sig.get("changed_lines") or 0,
        "files": sig.get("files") or 0,
        "code_files": sig.get("code_files") or 0,
        "review_rounds": sig.get("review_rounds"),
        "changes_rounds": sig.get("changes_rounds"),
        "gate_failures": sig.get("gate_failures"),
        "author_kind": sig.get("author_kind"),
        "author": named.group(1) if named else record.get("author"),
        "reverted_files": sig.get("reverted_files") or [],
        "untested": untested,
        "cleared": [{"file": c["file"], "by": c["by"]} for c in cleared],
        "cleared_more": tested.get("more", 0),
        "scope_drift": sig.get("scope_drift"),
    }


def _taken(cid, e, skipped):
    """Whether these rules would take one piece of a recorded case's evidence
    (<skipped>: the machine-written files the record proves were not read)."""
    c = CASE.get(cid)
    if c is None:
        return True
    if e.get("what") == SEEN_PATH:
        return c.get("path") is not None and bool(c["path"].search(e["file"]))
    return e.get("what") in (SEEN_OVERLAY, SEEN_NEW) or cid not in LINE_CASES or e["file"] not in skipped


def still_seen(seen):
    """What the installed rules still see of what a recorded call saw, as far
    as its record can say. A record keeps each floor's evidence (the file and
    what was seen there), so a case keeps the pieces these rules would take: a
    path the case still matches, a path the overlay named, a new script, and
    lines read from any file - but a machine-written one the record proves
    was the change's own output, by the path of a source file of the same
    build (`skipped`, seen_of: where the record cannot prove that, the lines
    stay, since these rules would have read them). A case left with none was
    not seen under these rules, and is dropped. A case recorded with no
    evidence (a T2 case, kept by its id alone) or with a full list
    (EVIDENCE_CAP: there may have been more) stays as it is.

    What the record does not keep cannot be read again, and stays as it was
    recorded: a path the recording rules did not match, the lines behind a T2
    case, the lines of a file a later call skipped, and the tests behind
    untested-area in a call of the first rules (a later call keeps them as
    `tested`, and decide() reads that)."""
    cases = {}
    for cid, ev in (seen.get("cases") or {}).items():
        kept = [e for e in ev if _taken(cid, e, seen.get("skipped") or ())] if 0 < len(ev) < EVIDENCE_CAP else ev
        if kept or not ev:
            cases[cid] = kept
    return dict(seen, cases=cases)


GENERIC_STEMS = {"index", "main", "mod", "lib", "init", "__init__", "utils", "util", "common", "types", "app", "config"}
# Directories that hold code rather than name what it is: no test is "for" one.
GENERIC_DIRS = GENERIC_STEMS | {"src", "crates", "packages", "pkg", "internal", "cmd", "bin", "tools", "scripts"}
# A Rust crate's integration test targets, by cargo's own rule: a .rs file
# directly in <crate>/tests/. common.rs, mod.rs and main.rs there, and
# anything in a subdirectory (tests/common/mod.rs), are helpers, not tests.
INTEGRATION_TEST = re.compile(r"(?:^|/)tests/(?!(?:common|mod|main)\.rs$)[^/]+\.rs$")


def _stem(path):
    s = path.rsplit("/", 1)[-1].split(".", 1)[0].lower()
    return None if len(s) < 3 or s in GENERIC_STEMS else s.replace("_", "-")


def _test_name(path):
    # what a test file is named for: `pipeline` of tests/pipeline.test.sh, test_pipeline.py, pipeline_test.go
    return re.sub(r"^test-|-test$", "", path.lower().replace("_", "-").rsplit("/", 1)[-1].split(".", 1)[0])


def _test_words(path):
    # the words of a test file's path: what it can name. `_` and `-` are one
    # character here (decide_bridge.sh, decide-bridge.test.sh)
    low = path.lower().replace("_", "-")
    return set(re.split(r"[/.]+", low)) | set(re.split(r"[/._-]+", low)) | {_test_name(path)}


def _crate(path, manifests):
    """The Rust crate whose src/ a file is under: the directory of the nearest
    Cargo.toml above it ("" at the repository's root). None when there is no
    such crate, or the file is elsewhere in it (build.rs, benches/)."""
    dirs = path.split("/")[:-1]
    for i in range(len(dirs), -1, -1):
        if "/".join(dirs[:i] + ["Cargo.toml"]) in manifests:
            return "/".join(dirs[:i]) if dirs[i:i + 1] == ["src"] else None
    return None


def _modules(path, crate):
    """The names a test can call a file's module by: the directory the file
    is in (the nearest that is not one of GENERIC_DIRS) and its Rust crate's,
    each also without its leading words (`cel-pipeline`: `pipeline`)."""
    dirs = [d.lower().replace("_", "-") for d in path.split("/")[:-1]]
    units = [next((d for d in reversed(dirs) if d not in GENERIC_DIRS), "")]
    if crate:
        units.append(crate.rsplit("/", 1)[-1].lower().replace("_", "-"))
    names = set()
    for unit in units:
        words = unit.split("-")
        names.update("-".join(words[i:]) for i in range(len(words)))
    return {n for n in names if len(n) >= 3 and n not in GENERIC_DIRS}


def _adds_test(f):
    """Whether a change to a test file adds a test, by the test scanner's own
    measure (scan_tests): it adds more test declarations (TEST_DECL) than it
    removes. A file made empty, or that gains only comments, adds none."""
    return _count(TEST_DECL, f["added"]) > _count(TEST_DECL, f["removed"])


def _tests_of(code, files, base_files, paths, declaring):
    """The tests of each changed code file (untested-area): the files none
    clears; the files some test clears, each with every ground that holds;
    and the change's own test files that were counted. The grounds:

      name    a test file names the file, at the base or in the change (its
              stem is a word of the test's path);
      crate   it is under the src/ of a Rust crate that has an integration
              test (INTEGRATION_TEST): one at the base that is known to
              declare a test there (<declaring>, base_test_symbols), or one
              the change adds a test in (_adds_test);
      module  the change itself adds a test (_adds_test) in a test file named
              for the file's module (_modules): tests/pipeline.test.sh or
              pipeline-steps.test.sh for crates/cel-pipeline/,
              tests/planner.test.sh for tools/planner/.

    A test elsewhere in the change, named for something else, is no test of
    the file; neither is the module's suite when the change leaves it alone,
    or touches it and adds no test. Which grounds count is the rules'
    (tested_by): decide() applies it."""
    changed = [f["path"] for f in files]
    deleted = {f["path"] for f in files if f["status"] == "deleted"}
    gone = deleted | {f["old_path"] for f in files if f["status"] == "renamed"}
    named = set().union(*(_test_words(p) for p in list(base_files) + changed if paths.test(p)))
    there = (set(base_files) | set(changed)) - gone
    manifests = {p for p in there if p.rsplit("/", 1)[-1] == "Cargo.toml"}
    own = [p for p in changed if p not in gone and paths.test(p)]
    adding = [f["path"] for f in files if f["path"] not in gone and paths.test(f["path"]) and _adds_test(f)]
    targets = [p for p in (set(declaring) - gone) | set(adding) if INTEGRATION_TEST.search(p)]
    crates = {os.path.dirname(os.path.dirname(p)) for p in targets}
    untested, cleared, counted = [], [], set()
    for p in code:
        stem = _stem(p)
        if p in deleted or not stem:
            continue
        crate = _crate(p, manifests)
        modules = _modules(p, crate)
        suites = [t for t in adding if any(_test_name(t) == m or _test_name(t).startswith(m + "-") for m in modules)]
        by = [g for g, holds in (("name", stem in named), ("crate", crate in crates), ("module", bool(suites))) if holds]
        if not by:
            untested.append(p)
            continue
        cleared.append({"file": p, "by": by})
        counted.update(t for t in own if stem in _test_words(t))
        counted.update(t for t in adding if crate in crates and t in targets and os.path.dirname(os.path.dirname(t)) == crate)
        counted.update(suites)
    return untested, cleared, sorted(counted)


def main(argv):
    ops = {"evaluate": evaluate, "locate": locate, "cut": cut_op, "preview": preview_batch}
    if len(argv) != 2 or argv[1] not in ops:
        sys.stderr.write("usage: checkpoint.py evaluate|locate|cut|preview < input.json\n")
        return 2
    inp = json.load(sys.stdin)
    json.dump(ops[argv[1]](inp), sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
