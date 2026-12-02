#!/usr/bin/env python3
"""The dependency fence: every crate named in rust/deny-deps.toml [fence].crates
may reach only the packages in [fence].allowed (the standard library is always
allowed).

The walk follows normal and build dependencies (build scripts run at build
time, as root for the watchdog). Dev-dependencies are not shipped and are not
counted. Every package reached is checked against the allow list:

  - a workspace or path crate (cel-format, cel-proc) is checked and then
    walked, so a dependency added to a shared library is caught on its way
    to root's watchdog;
  - an external crate (registry or git) is checked and not walked: what an
    ALLOWED external crate (serde_json) itself pulls in is exempt.

    tools/rust/deny-deps.py [--manifest-path rust/Cargo.toml] [--metadata FILE]

--metadata reads `cargo metadata --format-version 1` output from FILE instead
of running cargo (the tests use it). A package counts as a path crate when it
is a workspace member or its `source` is null; a package with no `source` key
at all (a hand-written fixture) counts as external. Exit 0 when inside the
fence, 1 with one line per offending dependency path otherwise, 2 on a usage
or read error.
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

    members = set(meta.get("workspace_members") or [])
    name_of = {p["id"]: p["name"] for p in meta["packages"]}
    local = {p["id"] for p in meta["packages"] if p["id"] in members or ("source" in p and p["source"] is None)}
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
        # Breadth-first from the fenced crate; `via` is the path that reached
        # each package, for the report. Each package is visited once.
        seen = {start}
        queue = [(start, [crate])]
        while queue:
            pkg, via = queue.pop(0)
            for dep in edges.get(pkg, []):
                if dep in seen:
                    continue
                seen.add(dep)
                path = via + [name_of[dep]]
                if name_of[dep] not in allowed:
                    bad.append(" -> ".join(path))
                if dep in local:
                    queue.append((dep, path))
    for line in bad:
        print(f"deny-deps: outside the fence: {line}")
    if bad:
        print(f"deny-deps: {', '.join(crates)} may reach only {', '.join(sorted(allowed))} (rust/deny-deps.toml)")
        return 1
    print(f"deny-deps: {', '.join(crates)} inside the fence")
    return 0


if __name__ == "__main__":
    sys.exit(main())
