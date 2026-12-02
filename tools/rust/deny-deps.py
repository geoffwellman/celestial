#!/usr/bin/env python3
"""The dependency fence: every crate named in rust/deny-deps.toml [fence].crates
may depend - directly or through anything it pulls in, build dependencies
included - only on the packages in [fence].allowed (the standard library is
always allowed). Dev-dependencies are not shipped and are not counted.

    tools/rust/deny-deps.py [--manifest-path rust/Cargo.toml] [--metadata FILE]

--metadata reads `cargo metadata --format-version 1` output from FILE instead
of running cargo (the tests use it). Exit 0 when inside the fence, 1 with one
line per offending dependency path otherwise, 2 on a usage or read error.
"""
import argparse
import json
import os
import subprocess
import sys
import tomllib


def main() -> int:
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifest-path", default=os.path.join(root, "rust", "Cargo.toml"))
    ap.add_argument("--metadata")
    ap.add_argument("--fence", default=None, help="the deny-deps.toml (default: beside the manifest)")
    a = ap.parse_args()
    fence_path = a.fence or os.path.join(os.path.dirname(a.manifest_path), "deny-deps.toml")
    try:
        with open(fence_path, "rb") as f:
            fence = tomllib.load(f)["fence"]
        crates, allowed = list(fence["crates"]), set(fence["allowed"])
        if a.metadata:
            with open(a.metadata) as f:
                meta = json.load(f)
        else:
            out = subprocess.run(
                ["cargo", "metadata", "--format-version", "1", "--locked", "--manifest-path", a.manifest_path],
                check=True, capture_output=True, text=True,
                cwd=os.path.dirname(os.path.abspath(a.manifest_path)),
            ).stdout
            meta = json.loads(out)
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as e:
        print(f"deny-deps: cannot read the fence or the metadata: {e}", file=sys.stderr)
        return 2

    name_of = {p["id"]: p["name"] for p in meta["packages"]}
    edges = {}
    for node in meta["resolve"]["nodes"]:
        edges[node["id"]] = [
            d["pkg"] for d in node.get("deps", [])
            if any(k.get("kind") in (None, "build") for k in d.get("dep_kinds", [{}]))
        ]
    by_name = {v: k for k, v in name_of.items()}

    bad = []
    for crate in crates:
        start = by_name.get(crate)
        if start is None:
            bad.append(f"{crate}: not in the workspace")
            continue
        seen, stack = set(), [(start, crate)]
        while stack:
            pid, path = stack.pop()
            for dep in edges.get(pid, []):
                if dep in seen:
                    continue
                seen.add(dep)
                name = name_of[dep]
                via = f"{path} -> {name}"
                if name not in allowed:
                    bad.append(via)
                stack.append((dep, via))
    for line in bad:
        print(f"deny-deps: outside the fence: {line}")
    if bad:
        print(f"deny-deps: {', '.join(crates)} may depend only on {', '.join(sorted(allowed))} (rust/deny-deps.toml)")
        return 1
    print(f"deny-deps: {', '.join(crates)} inside the fence")
    return 0


if __name__ == "__main__":
    sys.exit(main())
