#!/usr/bin/env python3
"""Which of a repo's declared preview pages a PR's recording shoots (lib/qa-record.sh).

    pages.py <changed-paths-file>  < pages.json

pages.json is the repo's preview.pages list, validated by lib/qa-record.sh:
[{name, path, when?: [glob, ...], default?: bool}, ...]. A page with `when` is chosen when a changed path matches one of
its globs; a page with `default: true`, or with no `when` at all, is a default. The changed screens' pages are chosen
when there are any; otherwise the defaults. At most four, in declared order. Prints the chosen pages as JSON.
"""
import fnmatch
import json
import sys

MAX_PAGES = 4


def choose(pages, changed):
    matched = [p for p in pages if p.get("when") and any(fnmatch.fnmatchcase(f, g) for f in changed for g in p["when"])]
    if matched:
        return matched[:MAX_PAGES]
    defaults = [p for p in pages if p.get("default") or not p.get("when")]
    return (defaults or pages)[:MAX_PAGES]


def main(argv):
    with open(argv[1], encoding="utf-8") as f:
        changed = [line.strip() for line in f if line.strip()]
    pages = json.load(sys.stdin)
    print(json.dumps([{"name": p["name"], "path": p["path"]} for p in choose(pages, changed)], separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
