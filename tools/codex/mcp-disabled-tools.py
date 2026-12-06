#!/usr/bin/env python3
"""Switch tools of one codex MCP server off: mcp-disabled-tools.py CONFIG SERVER TOOL...

Codex has no hook a guard can sit in, so the tools of a server it must not
call are named in that server's own `disabled_tools` list in codex's
config.toml (`[mcp_servers.<server>]`). The file is the user's: the list keeps
the user's entries first and adds the missing ones after them, and the file is
edited only when the result is certain - valid TOML, the server registered
under a plain `[mcp_servers.<server>]` header, and a rewrite that reads back
as the same document with only that list changed. The list is rewritten on
one line; a comment the user wrote inside or after the old list is kept, on
its own line above the new one. Otherwise it is left alone and the reason
goes to stderr (exit 1). A config without the server is not an error: there
is nothing to switch off. Prints what it did, or nothing.
"""
import json
import os
import re
import sys
import tempfile
import tomllib
from pathlib import Path


class Failure(Exception):
    pass


def _array_span(lines, start):
    """The index of the line that closes the array opened on lines[start],
    and every comment written from its `=` to the end of that line."""
    depth, quote, comments = 0, None, []
    for i in range(start, len(lines)):
        line = lines[i].rstrip("\r\n")
        j = line.index("=") + 1 if i == start else 0
        closed = False
        while j < len(line):
            c = line[j]
            if quote:
                if c == "\\" and quote == '"':
                    j += 1
                elif c == quote:
                    quote = None
            elif c in "\"'":
                quote = c
            elif c == "#":
                comments.append(line[j:].rstrip())
                break
            elif depth == 0 and closed:
                pass
            elif c == "[":
                depth += 1
            elif c == "]":
                depth -= 1
                if depth == 0:
                    closed = True
            j += 1
        if closed:
            return i, comments
    raise Failure("its disabled_tools list does not close")


def disable(config, server, tools):
    p = Path(config)
    if not p.exists():
        return ""
    text = p.read_text()
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError:
        raise Failure(f"{config}: not valid TOML; left alone") from None
    entry = data.get("mcp_servers", {}).get(server)
    if entry is None:
        return ""
    have = entry.get("disabled_tools", [])
    if not isinstance(have, list) or not all(isinstance(t, str) for t in have):
        raise Failure(f"{config}: mcp_servers.{server}.disabled_tools is not a list of names; left alone")
    want = have + [t for t in dict.fromkeys(tools) if t not in have]
    if want == have:
        return ""
    lines = text.splitlines(keepends=True)
    header = re.compile(r"^\s*\[\s*mcp_servers\s*\.\s*(\"?)" + re.escape(server) + r"\1\s*\]\s*(#.*)?$")
    heads = [i for i, line in enumerate(lines) if header.match(line.rstrip("\r\n"))]
    if len(heads) != 1:
        raise Failure(f"{config}: {server} is not registered under one plain [mcp_servers.{server}] header; left alone")
    start = heads[0] + 1
    end = next((i for i in range(start, len(lines)) if lines[i].lstrip().startswith("[")), len(lines))
    keys = [i for i in range(start, end) if re.match(r"^\s*disabled_tools\s*=", lines[i])]
    if len(keys) > 1:
        raise Failure(f"{config}: mcp_servers.{server}.disabled_tools is set twice; left alone")
    newline = "\r\n" if lines[heads[0]].endswith("\r\n") else "\n"
    ours = "disabled_tools = [" + ", ".join(json.dumps(t) for t in want) + "]" + newline
    if keys:
        close, comments = _array_span(lines, keys[0])
        lines[keys[0]:close + 1] = [c + newline for c in comments] + [ours]
    else:
        lines.insert(start, ours)
    out = "".join(lines)
    try:
        got = tomllib.loads(out)
    except tomllib.TOMLDecodeError:
        raise Failure(f"{config}: the rewritten file would not be valid TOML; left alone") from None
    data["mcp_servers"][server]["disabled_tools"] = want
    if got != data:
        raise Failure(f"{config}: the rewritten file would not read back as written; left alone")
    fd, tmp = tempfile.mkstemp(dir=p.parent, prefix=p.name + ".cel-")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(out)
        os.chmod(tmp, p.stat().st_mode & 0o7777)
        os.replace(tmp, p)
    except BaseException:
        os.unlink(tmp)
        raise
    return f"codex: {len(want) - len(have)} {server} tool(s) switched off in {config}"


def main(argv):
    if len(argv) < 3:
        print("usage: mcp-disabled-tools.py CONFIG SERVER TOOL...", file=sys.stderr)
        return 2
    try:
        said = disable(argv[0], argv[1], argv[2:])
    except Failure as e:
        print(f"mcp-disabled-tools.py: {e}", file=sys.stderr)
        return 1
    if said:
        print(said)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
