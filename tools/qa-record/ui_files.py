#!/usr/bin/env python3
"""Which of a PR's changed paths are UI, by the risk checkpoint's own rule (tools/checkpoint/checkpoint.py).

    ui_files.py [overlay-json] < paths

Reads repo-relative paths, one per line, and prints the UI ones. The overlay is the product's checkpoint block from
the committed workspace.yaml, as lib/checkpoint.sh passes it (its `ui:` globs add to the built-in rule). Nothing is
decided here: the rule lives in one place, and a recording and the risk call read the same answer.
"""
import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "checkpoint"))
import checkpoint  # noqa: E402  the path classes and their UI rule, one definition for the call and this


def main(argv):
    overlay = json.loads(argv[1]) if len(argv) > 1 and argv[1] not in ("", "null") else None
    paths = checkpoint.Paths(checkpoint._extra(overlay, None))
    for line in sys.stdin:
        p = line.strip()
        if p and paths.ui_file(p):
            print(p)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
