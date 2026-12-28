"""cel's own command units, one per line: `cmd` or `cmd verb` for each live verb.

Read from the same dispatch table the docs check reads (tests/lib/docs_commands.py),
so a command added to bin/cel is in the list the refusal test walks.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import docs_commands  # noqa: E402


def main(cel_root):
    top, verbs, _ = docs_commands.commands(cel_root)
    for cmd in sorted(top):
        if not top[cmd]:
            continue
        live = [v for v in sorted(verbs.get(cmd, {})) if verbs[cmd][v]]
        if not live:
            print(cmd)
        for verb in live:
            print(f"{cmd} {verb}")


if __name__ == "__main__":
    main(sys.argv[1])
