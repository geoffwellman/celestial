#!/usr/bin/env bash
# The Rust move's success measures (docs/runtime.md), measured the same way
# before and after every phase. Read-only: it reads /proc, the user cgroups and
# git, and writes one JSON file.
#
#   tools/baseline/measure.sh [--window SECONDS] [--interval SECONDS]
#                             [--out-dir DIR] [--repo DIR] [--since-days N]
#
# Defaults: a 1800-second (30-minute) window, a 0.5 s process poll, out-dir
# ~/.local/share/cel/baseline, the checkout this script lives in, 30 days of
# history. Writes <out-dir>/<YYYY-MM-DD>-<short commit>.json and prints its path.
#
# Per component (steward, gc, inbox watchers, idle-mail checker, disk
# controller, sandbox units), over the window:
#   - pss_kib: summed PSS (smaps_rollup) of its processes, mean and max over
#     the samples;
#   - processes_started: processes first seen during the window, attributed by
#     cgroup (a unit's own cgroup) or by parent tree (a descendant of one of
#     its processes). Polled, so a process that lives shorter than the poll is
#     missed - the box-wide fork count (/proc/stat) is beside it for scale;
#   - cpu_seconds: from each of its cgroups' cpu.stat (a oneshot's cgroup is
#     read until it goes, so its last poll interval is missed), else from its
#     processes' utime+stime as last seen;
#   - steward_steps: null until the steward records its steps (R1);
#   - fixes_30d: commits touching its files, tagged "language bug" or "rule
#     change" by subject keywords, with tools/baseline/fix-tags.txt overriding.
set -euo pipefail
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec python3 - "$here" "$@" <<'PY'
import argparse, datetime, json, os, re, subprocess, sys, time

here = sys.argv[1]
ap = argparse.ArgumentParser(prog="measure.sh")
ap.add_argument("--window", type=float, default=1800)
ap.add_argument("--interval", type=float, default=0.5)
ap.add_argument("--sample-every", type=float, default=10, help="seconds between PSS/CPU samples")
ap.add_argument("--out-dir", default=os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"), "cel", "baseline"))
ap.add_argument("--repo", default=os.path.dirname(os.path.dirname(here)))
ap.add_argument("--since-days", type=int, default=30)
ap.add_argument("--proc", default="/proc")
ap.add_argument("--cgroup-root", default="/sys/fs/cgroup")
a = ap.parse_args(sys.argv[2:])
PROC = a.proc

# name -> (cgroup substrings, cmdline regex, files whose commits count)
COMPONENTS = {
<<<<<<< HEAD
    "steward": (["/cel-steward.service"], r"(^|/)cel steward( |$)", ["lib/steward.sh", "lib/steward-legacy.sh", "lib/steward_timer.sh"]),
    "gc": (["/cel-gc"], r"(^|/)cel gc( |$)", ["lib/gc.sh", "lib/orphans.sh"]),
=======
    "steward": (["/cel-steward.service"], r"(^|/)cel steward( |$)", ["lib/steward.sh", "lib/steward_timer.sh"]),
    "gc": (["/cel-gc"], r"(^|/)cel gc( |$)", ["rust/crates/cel-gc/", "lib/orphans.sh"]),
>>>>>>> 555f2f88 (gc tests off the deleted bash: retirement tests call cel gc retire-target, retire-reviewer and doctor-lines; doctor's gc lines are doctor_gc_lines, with a test of its warning; a descendant folder vetoes a removal (cargo); parity of the last gc.sh with the Rust (doctor lines, retire targets, stop reviewer, idle reap); docs, usage, comments, measure.sh, changelog)
    "inbox_watchers": ([], r"(^|/)cel inbox (watch|wait)( |$)", ["lib/inbox.sh", "lib/inbox-migrate.sh"]),
    "idle_mail_checker": ([], r"claude-idle-mail", ["tools/hooks/claude-session.sh"]),
    "disk_controller": (["/cel-disk-"], r"disk-headroom/controller\.py|(^|/)cel disk( |$)", ["tools/disk-headroom/", "rust/crates/cel-disk/"]),
    "sandbox_units": (["/cel-sandbox"], r"(^|/)cel(-agent)? sandbox( |$)", ["rust/crates/cel-sandbox/"]),
}
LANG_WORDS = re.compile(r"quot|word.?split|pipefail|set -e|subshell|\bIFS\b|unbound|glob|sigpipe|exit code|\btrap\b|descriptor|\bfd\b|race|flock|escap|hang|leak|zombie|orphan process|timeout", re.I)


def read(p):
    try:
        with open(p, "rb") as f:
            return f.read()
    except OSError:
        return None


def proc_info(pid):
    stat = read(f"{PROC}/{pid}/stat")
    if not stat:
        return None
    s = stat.decode(errors="replace")
    rest = s[s.rfind(")") + 2:].split()
    cmd = (read(f"{PROC}/{pid}/cmdline") or b"").replace(b"\0", b" ").decode(errors="replace").strip()
    cg = (read(f"{PROC}/{pid}/cgroup") or b"").decode(errors="replace").strip().split("::")[-1]
    # strip interpreter words so "bash /path/bin/cel inbox watch" reads "/path/bin/cel inbox watch"
    words = cmd.split()
    while words and os.path.basename(words[0]) in ("bash", "sh", "python3", "python", "env", "node"):
        words = words[1:]
    return {"ppid": int(rest[1]), "start": int(rest[19]), "cpu": (int(rest[11]) + int(rest[12])), "cmd": " ".join(words), "cgroup": cg}


def classify(info, owner_of_parent):
    for name, (cgs, rx, _) in COMPONENTS.items():
        if any(c in info["cgroup"] for c in cgs):
            return name, "cgroup"
    for name, (_, rx, _) in COMPONENTS.items():
        if re.search(rx, info["cmd"]):
            return name, "cmdline"
    if owner_of_parent:
        return owner_of_parent, "parent tree"
    return None, None


def pss_kib(pid):
    t = read(f"{PROC}/{pid}/smaps_rollup")
    if not t:
        return 0
    m = re.search(rb"^Pss:\s+(\d+) kB", t, re.M)
    return int(m.group(1)) if m else 0


def cg_usage_usec(cg):
    t = read(os.path.join(a.cgroup_root, cg.lstrip("/"), "cpu.stat"))
    if not t:
        return None
    m = re.search(rb"^usage_usec (\d+)", t, re.M)
    return int(m.group(1)) if m else None


def forks_total():
    t = read(f"{PROC}/stat") or b""
    m = re.search(rb"^processes (\d+)", t, re.M)
    return int(m.group(1)) if m else 0


tick = os.sysconf("SC_CLK_TCK")
known = {}      # (pid, start) -> component or None
pre = set()     # present at the start
seen_cpu = {}   # (pid, start) -> (component, cpu ticks)
cg_last = {}    # (component, cgroup) -> usage_usec at the last poll
cg_acc = {}     # (component, cgroup) -> usage of earlier runs of that unit
cg_first = {}   # (component, cgroup) -> usage at first sight, when already running at start
started = {n: 0 for n in COMPONENTS}
started_by = {n: {"cgroup": 0, "cmdline": 0, "parent tree": 0} for n in COMPONENTS}
pss = {n: [] for n in COMPONENTS}


def poll(first=False, sample=False):
    pids = [int(d) for d in os.listdir(PROC) if d.isdigit()]
    infos = {}
    for pid in pids:
        i = proc_info(pid)
        if i:
            infos[pid] = i
    # parents first, so a child inherits its parent's component in one pass
    by_key = {}
    for pid in sorted(infos, key=lambda p: infos[p]["start"]):
        i = infos[pid]
        key = (pid, i["start"])
        if key not in known:
            pk = (i["ppid"], infos[i["ppid"]]["start"]) if i["ppid"] in infos else None
            comp, how = classify(i, known.get(pk) if pk else None)
            known[key] = comp
            if first:
                pre.add(key)
            elif comp:
                started[comp] += 1
                started_by[comp][how] += 1
        comp = known[key]
        by_key[key] = comp
        if comp:
            seen_cpu[key] = (comp, i["cpu"])
            if i["cgroup"]:
                u = cg_usage_usec(i["cgroup"])
                if u is not None and any(c in i["cgroup"] for c in COMPONENTS[comp][0]):
                    ck = (comp, i["cgroup"])
                    if first and ck not in cg_first:
                        cg_first[ck] = u
                    last = cg_last.get(ck)
                    if last is not None and u < last:  # the unit ran again: a new cgroup
                        cg_acc[ck] = cg_acc.get(ck, 0) + last
                    cg_last[ck] = u
    if sample:
        tot = {n: 0 for n in COMPONENTS}
        for (pid, st), comp in by_key.items():
            if comp:
                tot[comp] += pss_kib(pid)
        for n in COMPONENTS:
            pss[n].append(tot[n])


def git(*args):
    return subprocess.run(["git", "-C", a.repo, *args], capture_output=True, text=True).stdout


def fixes():
    overrides = {}
    path = os.path.join(here, "fix-tags.txt")
    if os.path.exists(path):
        for line in open(path):
            line = line.split("#", 1)[0].strip()
            if line:
                sha, tag = line.split()[:2]
                overrides[sha] = tag
    out = {}
    for name, (_, _, files) in COMPONENTS.items():
        rows = []
        log = git("log", f"--since={a.since_days}.days", "--no-merges", "--format=%H\t%s", "--", *files)
        for line in log.splitlines():
            sha, subj = line.split("\t", 1)
            tag = next((t.replace("-", " ") if t != "not-a-fix" else t for p, t in overrides.items() if sha.startswith(p)), None)
            how = "override" if tag else "keywords"
            tag = tag or ("language bug" if LANG_WORDS.search(subj) else "rule change")
            if tag == "not-a-fix":
                continue
            rows.append({"commit": sha[:12], "subject": subj, "tag": tag, "tagged_by": how})
        out[name] = {
            "files": files,
            "commits": len(rows),
            "language_bug": sum(r["tag"] == "language bug" for r in rows),
            "rule_change": sum(r["tag"] == "rule change" for r in rows),
            "list": rows,
        }
    return out


t0 = time.monotonic()
forks0 = forks_total()
poll(first=True, sample=True)
next_sample = t0 + a.sample_every
while True:
    now = time.monotonic()
    if now - t0 >= a.window:
        break
    time.sleep(min(a.interval, max(0.0, a.window - (now - t0))))
    s = time.monotonic() >= next_sample
    if s:
        next_sample += a.sample_every
    poll(sample=s)
poll(sample=True)
elapsed = time.monotonic() - t0

components = {}
for n in COMPONENTS:
    cg_secs = sum(cg_acc.get(k, 0) + v - cg_first.get(k, 0) for k, v in cg_last.items() if k[0] == n) / 1e6
    proc_secs = sum(c for k, (comp, c) in seen_cpu.items() if comp == n and k not in pre) / tick
    samples = pss[n]
    components[n] = {
        "pss_kib": {"mean": round(sum(samples) / len(samples)) if samples else 0, "max": max(samples) if samples else 0, "samples": len(samples)},
        "processes_started": started[n],
        "processes_started_by": started_by[n],
        "processes_live_at_end": sum(1 for k, c in known.items() if c == n and os.path.exists(f"{PROC}/{k[0]}")),
        "cpu_seconds": round(cg_secs if cg_secs > 0 else proc_secs, 3),
        "cpu_source": "cgroup cpu.stat" if cg_secs > 0 else "process utime+stime",
        "steward_steps": None,
    }
fx = fixes()
for n in COMPONENTS:
    components[n]["fixes_30d"] = fx[n]

commit = git("rev-parse", "HEAD").strip()
doc = {
    "schema": 1,
    "taken_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "commit": commit,
    "window_seconds": round(elapsed, 1),
    "poll_interval_seconds": a.interval,
    "box_forks_in_window": forks_total() - forks0,
    "notes": [
        "processes_started is polled: a process shorter than the poll interval is missed; box_forks_in_window is exact and box-wide",
        "steward_steps is null until the steward records per-step timings (R1)",
    ],
    "components": components,
}
os.makedirs(a.out_dir, exist_ok=True)
out = os.path.join(a.out_dir, f"{datetime.date.today().isoformat()}-{commit[:7] or 'nogit'}.json")
tmp = out + ".tmp"
with open(tmp, "w") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
os.replace(tmp, out)
print(out)
PY
