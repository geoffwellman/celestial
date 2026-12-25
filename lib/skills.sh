# shellcheck shell=bash
# cel skills - the Skills screen's verbs (the dashboard runs these with --json
# and shows their answer; the screen reads nothing itself). The contract the
# screen and these verbs share is kept beside the build, not in this repo.
#
# WHERE A SKILL LIVES, AND WHAT MOVING IT MEANS. One copy of each skill, ever:
#   box        ~/.omp/agent/managed-skills/<name>      learned; every omp agent
#   workspace  <ws>/skills/<name>                      learned; that workspace's agents
#   product    <ws>/.cel/products/<p>/skills/<name>    learned; that product's agents
#   off        ~/.local/share/cel/skills/off/<name>    kept; no agent loads it
# plane, vendored and set skills are cel's (core/skills, core/workspace-skills,
# pinned in vendored-skills.yaml): listed and read, never edited, deleted or
# moved here. other is not cel's (~/.agents/skills, ~/.claude/skills): listed.
#
# THE WRITES are owner-only, by the test cel decide uses (_skills_person), and
# run under one lock (~/.local/share/cel/skills/.lock). Each validates first
# (tools/skills/vendor.py frontmatter and check_names, called, not copied) and
# writes nothing when refused. Each write appends one line to
# ~/.local/share/cel/skills/audit.jsonl; a refusal appends nothing. A delete
# moves the folder to ~/.local/share/cel/skills/trash/<name>.<epoch>/ with a
# sidecar <name>.<epoch>.json; trash older than 30 days is pruned by the next write.
[ -n "${_CEL_SKILLS:-}" ] && return 0
_CEL_SKILLS=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/decide.sh
. "${BASH_SOURCE[0]%/*}/decide.sh"
# shellcheck source=lib/link.sh
. "${BASH_SOURCE[0]%/*}/link.sh"

_SKILLS_JSON=0
_SKILLS_MAX_BYTES=262144

_skills_home() { printf '%s' "$HOME/.local/share/cel/skills"; }
_skills_box() { printf '%s' "$HOME/.omp/agent/managed-skills"; }

# Refusals. With --json the refusal is one JSON line on fd 7, the command's
# own stdout, which cmd_skills saves before any command substitution runs: a
# helper called as $(...) can refuse and still reach the caller's stdout. In
# text mode the message goes to stderr. Either way the process exits 1 (inside
# a $(...) or a locked subshell that ends that subshell, and the caller's
# `|| exit 1` carries the refusal out).
_skills_die() { # <name or ""> <message>
  if [ "$_SKILLS_JSON" = 1 ]; then
    jq -nc --arg n "$1" --arg m "$2" '{ok: false, name: $n, message: $m}' >&7
  else
    printf '%s\n' "$2" >&2
  fi
  exit 1
}

_skills_done() { # <name> <scope> <path> <message>
  if [ "$_SKILLS_JSON" = 1 ]; then
    jq -nc --arg n "$1" --arg s "$2" --arg p "$3" --arg m "$4" \
      '{ok: true, name: $n, scope: $s, path: $p, message: $m}'
  else
    printf '%s\n' "$4"
  fi
}

# THE PERSON TEST: the one cel decide applies, its steps called here so the
# refusal says "cel skills". An agent in any mark of its launch is refused; a
# person reaches the verbs from their own shell or from the dashboard's server
# (_decide_from_dashboard).
_skills_person() { # <verb>
  local v
  [ -z "$(cel_agent_role)" ] \
    || _skills_die "" "cel skills $1: an agent does not change skills - the owner does, from his own shell or his dashboard; nothing written"
  for v in $_DECIDE_AGENT_VARS; do
    [ -z "${!v:-}" ] \
      || _skills_die "" "cel skills $1: this process carries $v=${!v} but no agent role - an agent that shed its role is not a person; nothing written"
  done
  _decide_from_dashboard && return 0
  _decide_at_terminal \
    || _skills_die "" "cel skills $1: no terminal on stdin - a person changes skills from their own shell or the dashboard; nothing written"
  _decide_human_chain \
    || _skills_die "" "cel skills $1: $_DECIDE_CHAIN_WHY - a person changes skills from a shell they opened or the dashboard; nothing written"
}

# One lock for every write; a write that cannot get it within 20 s is refused.
_skills_lock() { # <function> <args...>
  mkdir -p "$(_skills_home)" || return 1
  (
    exec 9>>"$(_skills_home)/.lock" && flock -w 20 9 \
      || _skills_die "" "another skills write holds the lock - nothing written"
    "$@"
  )
}

_skills_audit() { # <verb> <name> [from_scope] [to_scope] [source_url]
  local by at
  by="${_SKILLS_BY:-}"
  if [ -z "$by" ]; then
    declare -F cmd_inbox >/dev/null && by="$(cmd_inbox whoami 2>/dev/null || true)"
    [ -n "$by" ] || by="$(id -un)"
    _SKILLS_BY="$by"   # one ask of the mailbox for a bulk write, not one a name
  fi
  at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "$(_skills_home)"
  jq -nc --arg at "$at" --arg by "$by" --arg verb "$1" --arg name "$2" \
    --arg from "${3:-}" --arg to "${4:-}" --arg url "${5:-}" \
    '{at: $at, by: $by, verb: $verb, name: $name}
     + (if $from != "" then {from_scope: $from} else {} end)
     + (if $to != "" then {to_scope: $to} else {} end)
     + (if $url != "" then {source_url: $url} else {} end)' \
    >> "$(_skills_home)/audit.jsonl"
}

# Trash older than 30 days goes, folder and note together. A note that does not read
# is kept and named: it is the only record of what the trash holds, so a broken one is
# for the owner to look at. Called only once a write is going ahead (never before a
# refusal), so a refused write changes nothing.
_skills_prune_trash() {
  local j cut ep
  cut=$(( $(date +%s) - 30 * 86400 ))
  for j in "$(_skills_home)"/trash/*.json; do
    [ -f "$j" ] || continue
    ep="$(jq -r 'if (.epoch | type) == "number" then .epoch else empty end' "$j" 2>/dev/null || true)"
    if [ -z "$ep" ]; then
      echo "cel skills: trash note $(basename -- "$j") does not read; kept - look at it, then delete it by hand" >&2
      continue
    fi
    [ "$ep" -lt "$cut" ] || continue
    rm -rf -- "${j%.json}" "$j"
  done
}

# A write stops after a named step when CEL_SKILLS_STOP_AT names it: the suite's
# crash test. It is never honoured outside the suite (cel_under_suite).
_skills_stop_at() { # <step>
  if [ "${CEL_SKILLS_STOP_AT:-}" = "$1" ] && cel_under_suite; then exit 99; fi
}

_skills_wsdir() { # <ws> -> its directory (registered, with a workspace.yaml)
  local p
  p="$(registry_path "$1" 2>/dev/null)"
  [ -n "$p" ] && [ -f "$p/workspace.yaml" ] \
    || _skills_die "" "no workspace named $1 (cel ws list shows them)"
  printf '%s' "$p"
}

# The workspace a scope names, or nothing (box, off).
_skills_scope_ws() { # <scope>
  case "$1" in
    workspace:*) printf '%s' "${1#workspace:}" ;;
    product:*) local r="${1#product:}"; printf '%s' "${r%%/*}" ;;
  esac
}

# A scope spelled as the owner gives it -> "<parent dir>\t<scope>", the scope
# spelled back. Dies on anything else, or on a workspace or product that does
# not exist. (Two fields, read by parameter expansion: IFS tabs would merge
# the empty ws and product fields of box and off.)
_skills_scope_target() { # <scope>
  local s="$1" ws wsdir p
  case "$s" in
    box) printf '%s\tbox' "$(_skills_box)" ;;
    off) printf '%s\toff' "$(_skills_home)/off" ;;
    workspace:*)
      ws="${s#workspace:}"; [ -n "$ws" ] || _skills_die "" "scope workspace:<ws> names no workspace"
      wsdir="$(_skills_wsdir "$ws")" || exit 1
      printf '%s\tworkspace:%s' "$wsdir/skills" "$ws" ;;
    product:*/*)
      p="${s#product:}"; ws="${p%%/*}"; p="${p#*/}"
      [ -n "$ws" ] && [ -n "$p" ] || _skills_die "" "scope product:<ws>/<product> names one product of one workspace"
      wsdir="$(_skills_wsdir "$ws")" || exit 1
      ws_product_names "$wsdir" | grep -qxF -- "$p" \
        || _skills_die "" "no product $p in workspace $ws (cel ws status lists them)"
      printf '%s\tproduct:%s/%s' "$wsdir/.cel/products/$p/skills" "$ws" "$p" ;;
    *) _skills_die "" "scope is box, workspace:<ws>, product:<ws>/<product> or off" ;;
  esac
}

# Launch views, repo links and codex's links follow a change of scope at once
# (lib/workspace.sh, lib/link.sh). A launch that comes later sees them; a
# running agent picks the change up at its next start.
_skills_refresh() { # <ws>...
  local w wsdir r
  for w in "$@"; do
    [ -n "$w" ] || continue
    wsdir="$(registry_path "$w" 2>/dev/null)"
    [ -n "$wsdir" ] && [ -f "$wsdir/workspace.yaml" ] || continue
    ws_link_vendored_skills "$wsdir" >/dev/null 2>&1 || true
    while IFS= read -r r; do
      [ -n "$r" ] && [ -d "$wsdir/repos/$r" ] && ws_link_skills "$wsdir" "$wsdir/repos/$r" >/dev/null 2>&1
    done < <(ws_repo_names "$wsdir" 2>/dev/null)
  done
  link_codex_workspace_skills >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------- the catalog
# One python pass over every location. Listing is read-only and timed: about
# 1,600 skills answer well under a second, so each file's frontmatter is read
# once with the C YAML loader and the manifest once. Validation does not use
# this program (see _SKILLS_CHECK_PY).
read -r -d '' _SKILLS_PY <<'PY' || true
import datetime, glob, json, os, re, sys
import yaml

root = os.path.realpath(os.environ["CEL_ROOT"])
home = os.environ["HOME"]
sk_home = os.environ["SK_HOME"]
box = os.environ["SK_BOX"]
LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
def manifest_skills():
    # vendored-skills.yaml's `skills:` map, read with the C loader. Listing needs
    # no checks (tools/skills/vendor.py's load_manifest parses the same file with
    # the pure-Python loader, about 0.4 s); the rules run where skills are written.
    try:
        with open(os.path.join(root, "vendored-skills.yaml"), encoding="utf-8") as f:
            data = yaml.load(f, Loader=LOADER)
    except (OSError, UnicodeDecodeError, yaml.YAMLError):
        return {}
    skills = data.get("skills") if isinstance(data, dict) else None
    return skills if isinstance(skills, dict) else {}
FM = re.compile(r"\A---\n(.*?)\n---[ \t]*(?:\n|\Z)", re.S)


def load_yaml(path):
    try:
        with open(path, encoding="utf-8") as f:
            data = yaml.load(f, Loader=LOADER)
    except (OSError, UnicodeDecodeError, yaml.YAMLError):
        return {}
    return data if isinstance(data, dict) else {}


def frontmatter(md):
    try:
        with open(md, encoding="utf-8") as f:
            text = f.read()
    except (OSError, UnicodeDecodeError):
        return {}
    m = FM.match(text)
    if not m:
        return {}
    try:
        data = yaml.load(m.group(1), Loader=LOADER)
    except yaml.YAMLError:
        return {}
    return data if isinstance(data, dict) else {}


def skill_dirs(base):
    try:
        names = sorted(os.listdir(base))
    except OSError:
        return []
    return [(n, os.path.join(base, n)) for n in names
            if os.path.isfile(os.path.join(base, n, "SKILL.md"))]


def cel_link(d):
    """(folder kind, real folder) when d is a link into a celestial checkout's core/skills or core/workspace-skills, else None."""
    if not os.path.islink(d):
        return None
    real = os.path.realpath(d)
    parent = os.path.dirname(real)
    if os.path.basename(parent) not in ("skills", "workspace-skills"):
        return None
    if os.path.basename(os.path.dirname(parent)) != "core":
        return None
    if not os.path.isfile(os.path.join(os.path.dirname(os.path.dirname(parent)), "bin", "cel")):
        return None
    return os.path.basename(parent), real


def workspaces():
    out = []
    for line in os.environ.get("SK_WSLIST", "").splitlines():
        name, _, path = line.partition("\t")
        if name and path:
            out.append((name, path))
    return out


def locations(wss, only):
    manifest = manifest_skills()
    recs = []

    def add(name, kind, scope, folder, ws=None, product=None, skill_set=None):
        if only is None or name == only:
            recs.append({"name": name, "kind": kind, "scope": scope, "folder": folder,
                         "ws": ws, "product": product, "set": skill_set})

    for n, d in skill_dirs(os.path.join(root, "core", "skills")):
        e = manifest.get(n)
        if isinstance(e, dict) and "set" in e:
            continue
        kind = "vendored" if isinstance(e, dict) else "plane"
        add(n, kind, kind, d)
    for n, d in skill_dirs(os.path.join(root, "core", "workspace-skills")):
        e = manifest.get(n)
        if isinstance(e, dict) and "set" in e:
            add(n, "set", "set", d, skill_set=e["set"])
    for n, d in skill_dirs(box):
        add(n, "learned", "box", d)
    for ws, wp in wss:
        for n, d in skill_dirs(os.path.join(wp, "skills")):
            add(n, "workspace", "workspace:" + ws, d, ws=ws)
        for pd in sorted(glob.glob(os.path.join(wp, ".cel", "products", "*"))):
            p = os.path.basename(pd)
            for n, d in skill_dirs(os.path.join(pd, "skills")):
                add(n, "workspace", "product:%s/%s" % (ws, p), d, ws=ws, product=p)
    for n, d in skill_dirs(os.path.join(sk_home, "off")):
        add(n, "learned", "off", d)
    core_names = {n for base in (os.path.join(root, "core", "skills"), os.path.join(root, "core", "workspace-skills"))
                  for n, _ in skill_dirs(base)}
    seen_other = set()
    for base in (os.path.join(home, ".agents", "skills"), os.path.join(home, ".claude", "skills")):
        for n, d in skill_dirs(base):
            real = os.path.realpath(d)
            if real == root or real.startswith(root + os.sep):
                continue
            link = cel_link(d)
            if link is None:
                # one folder that two runtime dirs reach (a link to the other) is one skill
                if real not in seen_other:
                    seen_other.add(real)
                    add(n, "other", "other", d)
            elif n not in core_names:
                # a link into an installed (or another) checkout is that plane skill, listed once
                core_names.add(n)
                e = manifest.get(n)
                kind = "set" if isinstance(e, dict) and "set" in e else ("vendored" if isinstance(e, dict) else "plane")
                add(n, kind, kind, link[1], skill_set=e.get("set") if kind == "set" else None)
    return recs, manifest


# WHERE EACH SKILL IS SWITCHED OFF: the workspace's skills_off list (scope workspace:<ws>) and each
# product's own (product:<ws>/<p>), from every workspace.yaml. A name that is not a skill name is
# left out here; the launch refuses such a list (lib/workspace.sh ws_skills_off).
SKILL_NAME = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")
OFF = {}


def off_map(wss):
    off = {}

    def names(v):
        return [n for n in (v if isinstance(v, list) else []) if isinstance(n, str) and SKILL_NAME.match(n)]
    for ws, wp in wss:
        data = load_yaml(os.path.join(wp, "workspace.yaml"))
        for n in names(data.get("skills_off")):
            off.setdefault(n, set()).add("workspace:" + ws)
        for p in data.get("products") or []:
            if isinstance(p, dict) and isinstance(p.get("name"), str):
                for n in names(p.get("skills_off")):
                    off.setdefault(n, set()).add("product:%s/%s" % (ws, p["name"]))
        # a bare repo is its own product: its switch is on its repos[] entry, for a repo that no declared product
        # lists and that no declared product is named for (the rule ws_product_of_repo applies)
        declared = [p for p in (data.get("products") or []) if isinstance(p, dict)]
        listed = {r for p in declared for r in (p.get("repos") or []) if isinstance(r, str)}
        # ws_product_of_repo: a repo no declared product lists is its own product when no declared product has its
        # name, or when the one of its name lists no repos; a declared product that lists others does not own it
        bare = {p.get("name") for p in declared if not (p.get("repos") or [])}
        named = {p.get("name") for p in declared}
        for r in data.get("repos") or []:
            if isinstance(r, dict) and isinstance(r.get("name"), str) and r["name"] not in listed \
                    and (r["name"] not in named or r["name"] in bare):
                for n in names(r.get("skills_off")):
                    off.setdefault(n, set()).add("product:%s/%s" % (ws, r["name"]))
    return off


def sets_on(wss):
    on = {}
    for ws, wp in wss:
        sets = load_yaml(os.path.join(wp, "workspace.yaml")).get("skill_sets") or []
        if not isinstance(sets, list):
            continue
        for s in sets:
            if isinstance(s, str):
                taken = on.setdefault(s, [])
                if ws not in taken:
                    taken.append(ws)
    return on


def created_map():
    first = {}
    try:
        with open(os.path.join(sk_home, "audit.jsonl"), encoding="utf-8") as f:
            for line in f:
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                if r.get("verb") == "add" and isinstance(r.get("name"), str):
                    first.setdefault(r["name"], r.get("at"))
    except OSError:
        pass
    return first


def iso(ts):
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# THE DESCRIPTION INDEX (skills/index.json under the cel data folder): a SKILL.md's
# description is read once per version of the file. A file whose inode, size and
# mtime are unchanged keeps it, so a list over ~1,600 skills stats them and reads
# only what changed (opening each file is the cost on a loaded box). A full list
# prunes the entries of skills that are gone; a change is written atomically.
INDEX_PATH = os.path.join(sk_home, "index.json")


def load_index():
    try:
        with open(INDEX_PATH, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


INDEX = load_index()


def load_reads():
    """When each skill was last read by an agent (reads.json, kept by `cel skills reads --scan`)."""
    try:
        with open(os.path.join(sk_home, "reads.json"), encoding="utf-8") as f:
            skills = json.load(f).get("skills")
    except (OSError, ValueError, AttributeError):
        return {}
    return {n: e["last"] for n, e in skills.items() if isinstance(e, dict) and isinstance(e.get("last"), str)} if isinstance(skills, dict) else {}


READS = load_reads()
USED = {}
CHANGED = []


def stamp_of(v):
    """A provenance timestamp as cel writes them (UTC, to the second), or None."""
    if isinstance(v, datetime.datetime):
        if v.tzinfo is not None:
            v = v.astimezone(datetime.timezone.utc)
        return v.strftime("%Y-%m-%dT%H:%M:%SZ")
    return v if isinstance(v, str) else None


def meta_of(md, st):
    """The SKILL.md's description and its x-omp-provenance dates and projects, read once per version of the file."""
    stamp = [st.st_ino, st.st_size, st.st_mtime_ns]
    e = INDEX.get(md)
    if isinstance(e, dict) and e.get("stamp") == stamp and isinstance(e.get("description"), str) and isinstance(e.get("prov"), dict):
        USED[md] = e
        return e
    fm = frontmatter(md)
    desc = fm.get("description") if isinstance(fm.get("description"), str) else ""
    prov = fm.get("x-omp-provenance") if isinstance(fm.get("x-omp-provenance"), dict) else {}
    projects = prov.get("projects") if isinstance(prov.get("projects"), list) else []
    e = {"stamp": stamp, "description": desc,
         "prov": {"created": stamp_of(prov.get("created")), "updated": stamp_of(prov.get("updated")),
                  "projects": [p for p in projects if isinstance(p, str)]}}
    INDEX[md] = e
    USED[md] = e
    CHANGED.append(md)
    return e


def save_index(prune):
    merged = dict(USED) if prune else dict(INDEX)
    if not prune:
        merged.update(USED)
    if not CHANGED and merged.keys() == INDEX.keys():
        return
    tmp = "%s.%d.tmp" % (INDEX_PATH, os.getpid())
    try:
        os.makedirs(sk_home, exist_ok=True)
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(merged, f)
        os.replace(tmp, INDEX_PATH)
    except OSError:
        try:
            os.remove(tmp)
        except OSError:
            pass


def row(rec, sets, created):
    md = os.path.join(rec["folder"], "SKILL.md")
    try:
        st = os.stat(md)
    except OSError:
        return None
    meta = meta_of(md, st)
    desc, prov = meta["description"], meta["prov"]
    kind, scope, ws, product = rec["kind"], rec["scope"], rec["ws"], rec["product"]
    if kind in ("plane", "vendored"):
        loaded, wsl = ["every agent"], []
    elif kind == "set":
        wsl = sets.get(rec["set"], [])
        loaded = ["agents in %s" % w for w in wsl] or ["nobody (off)"]
    elif kind == "other":
        loaded, wsl = ["its own agent (not cel's)"], []
    elif scope == "box":
        loaded, wsl = ["every omp agent"], []
    elif scope == "off":
        loaded, wsl = ["nobody (off)"], []
    elif product:
        loaded, wsl = ["%s's agents" % product], [ws]
    else:
        loaded, wsl = ["agents in %s" % ws], [ws]
    movable = kind in ("learned", "workspace")
    changed = iso(st.st_mtime)
    learned = None
    if movable:
        learned = {"created": prov["created"] or created.get(rec["name"]) or changed,
                   "updated": prov["updated"] or changed, "projects": prov["projects"]}
    # WHICH RUNTIMES A SWITCH OFF REACHES (docs/skills.md "Switching a skill off"). Only a switch proven against the
    # installed runtime is listed as honoured: claude (skillOverrides, in its init event), codex (its skills.config entry,
    # in codex debug prompt-input) and omp (skills.ignoredSkills in its --config overlay, in its system prompt). opencode
    # is NOT PROVEN, and pi and agy have no switch. A learned box skill is read by omp alone. Any other skill (another
    # tool's, or one off the box) has no switch at all.
    if scope == "box":
        honoured, kept_on = ["omp"], []
    elif kind in ("plane", "vendored", "set", "workspace"):
        honoured, kept_on = ["claude", "codex", "omp"], ["pi", "agy", "opencode"]
    else:
        honoured, kept_on = [], []
    return {"name": rec["name"], "description": desc, "kind": kind, "scope": scope,
            "path": rec["folder"], "editable": movable, "deletable": movable, "scopable": movable,
            "loaded_by": loaded, "workspaces": wsl, "changed_at": changed, "bytes": st.st_size,
            "learned": learned, "set": rec["set"], "last_read": READS.get(rec["name"]),
            "off_in": sorted(OFF.get(rec["name"], ())), "offable": bool(honoured or kept_on),
            "off_honoured_by": honoured, "off_not_honoured_by": kept_on}


def set_groups(manifest):
    groups = {}
    for n, e in manifest.items():
        if isinstance(e, dict) and "set" in e:
            groups.setdefault(e["set"], []).append(n)
    return groups


def main():
    mode = sys.argv[1]
    arg = sys.argv[2] if len(sys.argv) > 2 else ""
    wss = workspaces()
    if mode == "sets":
        manifest = manifest_skills()
        on = sets_on(wss)
        print(json.dumps([{"set": s, "skills": sorted(v), "workspaces_on": sorted(on.get(s, []))}
                          for s, v in sorted(set_groups(manifest).items())]))
        return 0
    OFF.update(off_map(wss))
    recs, _ = locations(wss, arg if mode in ("find", "show") else None)
    on = sets_on(wss)
    created = created_map()
    rows = [r for r in (row(x, on, created) for x in recs) if r]
    save_index(mode == "list")
    if mode == "list":
        if arg:
            rows = [r for r in rows if not r["workspaces"] or arg in r["workspaces"]]
        print(json.dumps(sorted(rows, key=lambda r: (r["name"], r["scope"]))))
        return 0
    if mode == "find":
        print(json.dumps(rows))
        return 0
    if mode == "show":
        if len(sys.argv) > 3:
            rows = [r for r in rows if r["path"] == sys.argv[3]]
        if len(rows) != 1:
            print("%d skills named %s" % (len(rows), arg), file=sys.stderr)
            return 3
        r = rows[0]
        with open(os.path.join(r["path"], "SKILL.md"), encoding="utf-8", errors="replace") as f:
            text = f.read()
        files = []
        for dp, dn, fns in os.walk(r["path"]):
            dn.sort()
            for fn in sorted(fns):
                p = os.path.join(dp, fn)
                rel = os.path.relpath(p, r["path"])
                if rel == "SKILL.md":
                    continue
                try:
                    files.append({"path": rel, "bytes": os.path.getsize(p)})
                except OSError:
                    pass
        print(json.dumps(dict(r, text=text, files=files)))
        return 0
    return 2


sys.exit(main())
PY

_skills_catalog() { # <mode> [arg] -> the catalog's JSON on stdout
  local wslist="" n p
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    p="$(registry_path "$n" 2>/dev/null)"
    [ -n "$p" ] && [ -f "$p/workspace.yaml" ] && wslist+="$n"$'\t'"$p"$'\n'
  done < <(registry_names 2>/dev/null)
  CEL_ROOT="$CEL_ROOT" SK_HOME="$(_skills_home)" SK_BOX="$(_skills_box)" SK_WSLIST="$wslist" \
    python3 -c "$_SKILLS_PY" "$@"
}

# --kind <kind> and --path <path> pick one of the places a name is in (show, edit,
# rm, scope). The verb sets them from its flags before it looks the name up.
_skills_pick_arg() { # <--kind|--path> <value>
  case "$1" in
    --kind)
      case "$2" in
        plane|vendored|set|learned|workspace|other) _SKILLS_PICK_KIND="$2" ;;
        *) _skills_die "" "cel skills: --kind is plane, vendored, set, learned, workspace or other - nothing changed" ;;
      esac ;;
    --path) _SKILLS_PICK_PATH="$2" ;;
  esac
}

# THE ONE ROW for <name>, as JSON. Refuses when none, or when several places hold
# it; then --kind or --path picks one, and the refusal says so.
_skills_one() { # <name>
  local rows n
  rows="$(_skills_catalog find "$1")" || _skills_die "$1" "cel skills: could not read the skills"
  if [ -n "${_SKILLS_PICK_KIND:-}" ]; then
    rows="$(jq -c --arg k "$_SKILLS_PICK_KIND" '[.[] | select(.kind == $k)]' <<< "$rows")"
  fi
  if [ -n "${_SKILLS_PICK_PATH:-}" ]; then
    rows="$(jq -c --arg p "$_SKILLS_PICK_PATH" '[.[] | select(.path == $p)]' <<< "$rows")"
  fi
  n="$(jq 'length' <<< "$rows")"
  case "$n" in
    1) jq -c '.[0]' <<< "$rows" ;;
    0) _skills_die "$1" "no skill named $1${_SKILLS_PICK_KIND:+ of kind $_SKILLS_PICK_KIND}${_SKILLS_PICK_PATH:+ at $_SKILLS_PICK_PATH} (cel skills list shows them)" ;;
    *) _skills_die "$1" "$1 is in $n places ($(jq -r '[.[] | "\(.kind) at \(.path)"] | join("; ")' <<< "$rows")); pass --kind <kind> or --path <path> to pick one; nothing changed" ;;
  esac
}

# THE VALIDATOR: tools/skills/vendor.py's frontmatter and check_names, called on
# a staged copy whose folder is the skill's name. Prints {ok, name,
# description, message}; a refusal says what is wrong, in its own words.
read -r -d '' _SKILLS_CHECK_PY <<'PY' || true
import importlib.util, json, os, shutil, sys
vend, src, stage, want = sys.argv[1:5]
spec = importlib.util.spec_from_file_location("vendor", vend)
v = importlib.util.module_from_spec(spec)
spec.loader.exec_module(v)


def say(ok, msg, name="", desc=""):
    print(json.dumps({"ok": ok, "name": name, "description": desc, "message": msg}))
    sys.exit(0)


try:
    fm = v.frontmatter(src)
except v.Failure as e:
    say(False, str(e).replace(src, "SKILL.md"))
name = fm.get("name")
if want and name != want:
    named = "no name" if name is None else "the name %r" % name
    say(False, "the SKILL.md gives %s, not %r - a skill keeps its folder's name; nothing written" % (named, want))
label = name if isinstance(name, str) and v.NAME.match(name) and len(name) <= v.NAME_MAX else "invalid"
folder = os.path.join(stage, label)
os.makedirs(folder)
dst = os.path.join(folder, "SKILL.md")
shutil.copyfile(src, dst)
try:
    v.check_names([dst])
except v.Failure as e:
    say(False, str(e).replace(dst, "SKILL.md"))
say(True, "", name, fm.get("description"))
PY

_skills_check() { # <SKILL.md> <want name or ""> -> the check's JSON on stdout
  local stage rc
  mkdir -p "$(_skills_home)"
  stage="$(mktemp -d "$(_skills_home)/.stage.XXXXXX")" || return 1
  python3 -c "$_SKILLS_CHECK_PY" "$CEL_ROOT/tools/skills/vendor.py" "$1" "$stage" "${2:-}"
  rc=$?
  rm -rf -- "$stage"
  return $rc
}

# A valid SKILL.md returns its check's JSON; a refused one exits with its message.
_skills_checked() { # <SKILL.md> <want name or "">
  local res
  res="$(_skills_check "$1" "${2:-}")" || _skills_die "${2:-}" "cel skills: could not read the SKILL.md - nothing written"
  if [ "$(jq -r '.ok' <<< "$res")" != true ]; then
    _skills_die "${2:-}" "$(jq -r '.message' <<< "$res")"
  fi
  printf '%s' "$res"
}

# ----------------------------------------------------------------- read verbs
_skills_list() {
  local ws="" json=0 rows n k s l c
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --ws) ws="${2:?cel skills list --ws needs a workspace}"; shift ;;
      --ws=*) ws="${1#--ws=}" ;;
      *) _SKILLS_JSON=$json; _skills_die "" "cel skills list: unknown argument $1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  if [ -n "$ws" ]; then _skills_wsdir "$ws" >/dev/null || exit 1; fi
  rows="$(_skills_catalog list "$ws")" || _skills_die "" "cel skills list: could not read the skills"
  if [ "$json" = 1 ]; then printf '%s\n' "$rows"; return 0; fi
  printf '  %-34s %-10s %-30s %-34s %s\n' NAME KIND SCOPE LOADED CHANGED
  jq -r '.[] | [.name, .kind, .scope, (.loaded_by | join(", ")), .changed_at] | @tsv' <<< "$rows" \
    | while IFS=$'\t' read -r n k s l c; do
        printf '  %-34s %-10s %-30s %-34s %s\n' "$n" "$k" "$s" "$l" "$c"
      done
}

_skills_show() {
  local name="" json=0 row
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --kind|--path) _skills_pick_arg "$1" "${2:?$1 needs a value}"; shift ;;
      --kind=*|--path=*) _skills_pick_arg "${1%%=*}" "${1#*=}" ;;
      -*) _SKILLS_JSON=$json; _skills_die "" "cel skills show: unknown argument $1" ;;
      *) name="$1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  [ -n "$name" ] || _skills_die "" "usage: cel skills show <name> [--json]"
  row="$(_skills_one "$name")" || exit 1
  row="$(_skills_catalog show "$name" "$(jq -r '.path' <<< "$row")")" || _skills_die "$name" "cel skills show: could not read $name"
  if [ "$json" = 1 ]; then printf '%s\n' "$row"; else jq -r '.text' <<< "$row"; fi
}

_skills_sets() {
  local json=0 rows
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      *) _SKILLS_JSON=$json; _skills_die "" "cel skills sets: unknown argument $1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  rows="$(_skills_catalog sets)" || _skills_die "" "cel skills sets: could not read the sets"
  if [ "$json" = 1 ]; then printf '%s\n' "$rows"; return 0; fi
  jq -r '.[] | "\(.set)\tskills: \(.skills | length)\ton in: \(if (.workspaces_on | length) == 0 then "nothing" else (.workspaces_on | join(", ")) end)"' <<< "$rows"
}

# ---------------------------------------------------------------- write verbs
_skills_edit() {
  local name="" file="" json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --file) file="${2:?cel skills edit --file needs a path}"; shift ;;
      --file=*) file="${1#--file=}" ;;
      --kind|--path) _skills_pick_arg "$1" "${2:?$1 needs a value}"; shift ;;
      --kind=*|--path=*) _skills_pick_arg "${1%%=*}" "${1#*=}" ;;
      -*) _SKILLS_JSON=$json; _skills_die "" "cel skills edit: unknown argument $1" ;;
      *) name="$1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  _skills_person edit
  [ -n "$name" ] && [ -n "$file" ] || _skills_die "" "usage: cel skills edit <name> --file <SKILL.md> [--json]"
  [ -f "$file" ] || _skills_die "$name" "cel skills edit $name: $file is not a file - nothing written"
  _skills_lock _skills_edit_locked "$name" "$file"
}

_skills_edit_locked() { # <name> <file>
  local row kind folder scope tmp
  row="$(_skills_one "$1")" || exit 1
  kind="$(jq -r '.kind' <<< "$row")"; folder="$(jq -r '.path' <<< "$row")"; scope="$(jq -r '.scope' <<< "$row")"
  case "$kind" in
    learned|workspace) ;;
    plane|vendored|set)
      _skills_die "$1" "cel skills edit $1: $1 is a $kind skill, refreshed from its pinned source by cel update, so an edit here would be lost - change it by PR" ;;
    other) _skills_die "$1" "cel skills edit $1: $1 is not cel's (its own agent installed it) - edit it there" ;;
  esac
  _skills_checked "$2" "$1" >/dev/null || exit 1
  tmp="$(mktemp "$folder/.SKILL.md.XXXXXX")" || _skills_die "$1" "cel skills edit $1: could not write - nothing written"
  if ! cat -- "$2" > "$tmp" || ! chmod --reference="$folder/SKILL.md" "$tmp" \
    || ! mv -f -- "$tmp" "$folder/SKILL.md"; then
    rm -f -- "$tmp"; _skills_die "$1" "cel skills edit $1: could not write - nothing written"
  fi
  _skills_audit edit "$1"
  _skills_done "$1" "$scope" "$folder" "edited $1 ($scope); agents pick this up at their next start"
}

_skills_rm() {
  local names=() json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --kind|--path) _skills_pick_arg "$1" "${2:?$1 needs a value}"; shift ;;
      --kind=*|--path=*) _skills_pick_arg "${1%%=*}" "${1#*=}" ;;
      -*) _SKILLS_JSON=$json; _skills_die "" "cel skills rm: unknown argument $1" ;;
      *) names+=("$1") ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  _skills_person rm
  [ "${#names[@]}" -gt 0 ] || _skills_die "" "usage: cel skills rm <name>... [--json]"
  _skills_lock _skills_rm_locked "${names[@]}"
}

_skills_rm_locked() { # <name>...
  local n row kind set_name
  local -a rows=()
  # Every name is checked before anything moves: one refusal moves none.
  for n in "$@"; do
    row="$(_skills_one "$n")" || exit 1
    kind="$(jq -r '.kind' <<< "$row")"
    case "$kind" in
      learned|workspace) ;;
      plane|vendored) _skills_die "$n" "cel skills rm $n: $n is a $kind skill, refreshed from its pinned source by cel update; change it by PR - nothing deleted" ;;
      set) set_name="$(jq -r '.set' <<< "$row")"
        _skills_die "$n" "cel skills rm $n: $n is in the $set_name set, pinned in vendored-skills.yaml; turn the set off for a workspace with cel skills set-off - nothing deleted" ;;
      other) _skills_die "$n" "cel skills rm $n: $n is not cel's (its own agent installed it); delete it there - nothing deleted" ;;
    esac
    rows+=("$row")
  done
  _SKILLS_MOVE="$(printf '%s\n' "${rows[@]}")"
  _skills_move_locked
}

# THE MOVE: each row of _SKILLS_MOVE (one place as JSON, a line each) goes to trash by its own folder.
# The caller picked the rows; nothing here looks a name up, so a name held in another place cannot refuse it.
_skills_move_locked() (
  local row n folder scope ep at trash
  local -a moved=() refresh=() rows=()
  # Relink once per affected workspace, even on a refusal or an interrupted
  # batch. This subshell owns the trap and still holds the caller's lock.
  trap 'if [ "${#refresh[@]}" -gt 0 ]; then
    mapfile -t refresh < <(printf "%s\n" "${refresh[@]}" | sort -u)
    _skills_refresh "${refresh[@]}"
  fi' EXIT
  mapfile -t rows <<< "$_SKILLS_MOVE"
  _skills_prune_trash
  trash="$(_skills_home)/trash"
  mkdir -p "$trash" || _skills_die "" "cel skills rm: could not make the trash - nothing deleted"
  for row in "${rows[@]}"; do
    n="$(jq -r '.name' <<< "$row")"; folder="$(jq -r '.path' <<< "$row")"; scope="$(jq -r '.scope' <<< "$row")"
    ep="$(date +%s)"
    while [ -e "$trash/$n.$ep" ] || [ -e "$trash/$n.$ep.json" ]; do ep=$((ep + 1)); done
    at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    # The note goes first. A stop after it leaves the skill in place (restore skips a
    # note with no folder); a stop after the move leaves a folder restore can put back.
    jq -nc --arg name "$n" --argjson epoch "$ep" --arg at "$at" --arg scope "$scope" \
      '{name: $name, epoch: $epoch, deleted_at: $at, scope: $scope}' > "$trash/$n.$ep.json" \
      || _skills_die "$n" "cel skills rm $n: could not write its trash note - nothing deleted"
    _skills_stop_at noted
    if ! mv -- "$folder" "$trash/$n.$ep"; then
      rm -f -- "$trash/$n.$ep.json"
      [ "${#moved[@]}" -gt 0 ] || _skills_die "$n" "cel skills rm $n: could not move it - nothing deleted"
      _skills_die "$n" "cel skills rm $n: could not move it - $(IFS=', '; echo "${moved[*]}") went to trash before it (cel skills restore <name> puts each back); $n and the rest are untouched"
    fi
    moved+=("$n")
    refresh+=("$(_skills_scope_ws "$scope")")
    _skills_stop_at moved
    _skills_audit rm "$n" "$scope" trash
    _skills_done "$n" "$scope" "$trash/$n.$ep" "moved $n to trash; cel skills restore $n puts it back (trash is pruned after 30 days)"
  done
)

_skills_restore() {
  local name="" json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      -*) _SKILLS_JSON=$json; _skills_die "" "cel skills restore: unknown argument $1" ;;
      *) name="$1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  _skills_person restore
  [ -n "$name" ] || _skills_die "" "usage: cel skills restore <name> [--json]"
  _skills_lock _skills_restore_locked "$name"
}

_skills_restore_locked() { # <name>
  local n="$1" j best="" bestep=-1 ep scope rows target parent
  for j in "$(_skills_home)"/trash/*.json; do
    [ -f "$j" ] && [ -d "${j%.json}" ] || continue   # a note with no folder names nothing
    jq -e '(.epoch | type) == "number"' "$j" >/dev/null 2>&1 || continue
    [ "$(jq -r '.name' "$j" 2>/dev/null)" = "$n" ] || continue
    ep="$(jq -r '.epoch' "$j")"
    if [ "$ep" -gt "$bestep" ]; then best="$j"; bestep="$ep"; fi
  done
  [ -n "$best" ] || _skills_die "$n" "cel skills restore $n: nothing named $n is in trash"
  scope="$(jq -r '.scope' "$best")"
  rows="$(_skills_catalog find "$n")" || _skills_die "$n" "cel skills restore $n: could not read the skills"
  [ "$(jq 'length' <<< "$rows")" = 0 ] \
    || _skills_die "$n" "cel skills restore $n: the name is taken now ($(jq -r '[.[].scope] | join(", ")' <<< "$rows")) - nothing restored"
  target="$(_skills_scope_target "$scope")" || exit 1
  parent="${target%%$'\t'*}"
  mkdir -p "$parent" || _skills_die "$n" "cel skills restore $n: could not make $parent - nothing restored"
  [ ! -e "$parent/$n" ] || _skills_die "$n" "cel skills restore $n: $parent/$n exists - nothing restored"
  _skills_prune_trash
  mv -- "${best%.json}" "$parent/$n" || _skills_die "$n" "cel skills restore $n: could not move it back - nothing restored"
  rm -f -- "$best"
  _skills_audit restore "$n" trash "$scope"
  _skills_refresh "$(_skills_scope_ws "$scope")"
  _skills_done "$n" "$scope" "$parent/$n" "restored $n to $scope"
}

_skills_scope() {
  local name="" to="" json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --kind|--path) _skills_pick_arg "$1" "${2:?$1 needs a value}"; shift ;;
      --kind=*|--path=*) _skills_pick_arg "${1%%=*}" "${1#*=}" ;;
      -*) _SKILLS_JSON=$json; _skills_die "" "cel skills scope: unknown argument $1" ;;
      *) if [ -z "$name" ]; then name="$1"; else to="$1"; fi ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  _skills_person scope
  [ -n "$name" ] && [ -n "$to" ] \
    || _skills_die "" "usage: cel skills scope <name> box|workspace:<ws>|product:<ws>/<product>|off [--json]"
  _skills_lock _skills_scope_locked "$name" "$to"
}

_skills_scope_locked() { # <name> <scope>
  local n="$1" row kind from folder target parent res
  row="$(_skills_one "$n")" || exit 1
  kind="$(jq -r '.kind' <<< "$row")"; from="$(jq -r '.scope' <<< "$row")"; folder="$(jq -r '.path' <<< "$row")"
  case "$kind" in
    learned|workspace) ;;
    *) _skills_die "$n" "cel skills scope $n: $n is a $kind skill; its place is set by cel update, not moved here - nothing moved" ;;
  esac
  target="$(_skills_scope_target "$2")" || exit 1
  parent="${target%%$'\t'*}"
  to="${target#*$'\t'}"
  [ "$to" != "$from" ] || _skills_die "$n" "cel skills scope $n: it is already $from - nothing moved"
  [ ! -e "$parent/$n" ] || _skills_die "$n" "cel skills scope $n: $parent/$n exists - nothing moved"
  res="$(_skills_checked "$folder/SKILL.md" "$n")" || exit 1
  _skills_prune_trash
  mkdir -p "$parent" || _skills_die "$n" "cel skills scope $n: could not make $parent - nothing moved"
  mv -- "$folder" "$parent/$n" || _skills_die "$n" "cel skills scope $n: could not move it - nothing moved"
  _skills_audit scope "$n" "$from" "$to"
  _skills_refresh "$(_skills_scope_ws "$from")" "$(_skills_scope_ws "$to")"
  _skills_done "$n" "$to" "$parent/$n" "moved $n from $from to $to; agents pick this up at their next start"
}

# ADD: --file <SKILL.md> or --url <https GitHub blob, tree or raw URL>; --scope
# (default box); --check reads or fetches and validates, and writes nothing.
_skills_add() {
  local file="" url="" scope="box" check=0 json=0 inc res name desc text
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --check) check=1 ;;
      --file) file="${2:?cel skills add --file needs a path}"; shift ;;
      --file=*) file="${1#--file=}" ;;
      --url) url="${2:?cel skills add --url needs a URL}"; shift ;;
      --url=*) url="${1#--url=}" ;;
      --scope) scope="${2:?cel skills add --scope needs a scope}"; shift ;;
      --scope=*) scope="${1#--scope=}" ;;
      *) _SKILLS_JSON=$json; _skills_die "" "cel skills add: unknown argument $1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  if { [ -n "$file" ] && [ -n "$url" ]; } || { [ -z "$file" ] && [ -z "$url" ]; }; then
    _skills_die "" "cel skills add: give one of --file <SKILL.md> or --url <URL>"
  fi
  [ "$check" = 1 ] || _skills_person add
  _skills_scope_target "$scope" >/dev/null || exit 1
  mkdir -p "$(_skills_home)" || _skills_die "" "cel skills add: could not make the skills folder - nothing written"
  inc="$(_skills_home)/.incoming.$$"
  # the download is removed however the add ends, a signal during the fetch or check included
  # shellcheck disable=SC2064 # the path is fixed now, on purpose
  trap "rm -f -- $(printf '%q' "$inc")" EXIT
  trap 'exit 130' INT TERM HUP
  if [ -n "$file" ]; then
    [ -f "$file" ] || _skills_die "" "cel skills add: $file is not a file - nothing written"
    cp -- "$file" "$inc" || _skills_die "" "cel skills add: could not read $file - nothing written"
  else
    _skills_fetch "$url" "$inc"
  fi
  res="$(_skills_checked "$inc" "")" || { rm -f -- "$inc"; exit 1; }
  name="$(jq -r '.name' <<< "$res")"; desc="$(jq -r '.description' <<< "$res")"
  if [ "$check" = 1 ]; then
    text="$(cat -- "$inc")"
    rm -f -- "$inc"
    if [ "$json" = 1 ]; then
      jq -nc --arg n "$name" --arg d "$desc" --arg t "$text" \
        --arg m "checked: $name is valid - nothing written" \
        '{ok: true, name: $n, description: $d, text: $t, message: $m}'
    else
      printf 'name: %s\ndescription: %s\n\n%s\n' "$name" "$desc" "$text"
      printf 'checked: %s is valid - nothing written\n' "$name"
    fi
    return 0
  fi
  _skills_lock _skills_add_locked "$inc" "$name" "$scope" "$url" || { rm -f -- "$inc"; exit 1; }
  rm -f -- "$inc"
}

# Reads an https SKILL.md (or a GitHub folder's) into <out>, size-capped. Only
# https is fetched, and only from GitHub or raw.githubusercontent.com. The fetch
# is curl; CEL_SKILLS_CURL names a stub under the suite only (cel_under_suite).
_skills_fetch() { # <url> <out>
  local u="$1" out="$2" path raw curl="curl"
  case "$u" in
    https://*) ;;
    *) _skills_die "" "cel skills add: only https URLs are fetched; $u is not one - nothing written" ;;
  esac
  u="${u%%[?#]*}"
  case "$u" in
    https://github.com/*/blob/*)
      path="${u#https://github.com/}"; raw="https://raw.githubusercontent.com/${path/\/blob\//\/}" ;;
    https://github.com/*/tree/*)
      path="${u#https://github.com/}"; path="${path/\/tree\//\/}"; path="${path%/}"
      raw="https://raw.githubusercontent.com/$path/SKILL.md" ;;
    https://raw.githubusercontent.com/*) raw="$u" ;;
    *) _skills_die "" "cel skills add: give a GitHub blob, tree or raw URL of a SKILL.md or its folder - nothing written" ;;
  esac
  [[ "$raw" == */SKILL.md ]] || _skills_die "" "cel skills add: that URL is not a SKILL.md or its folder - nothing written"
  if [ -n "${CEL_SKILLS_CURL:-}" ] && cel_under_suite; then curl="$CEL_SKILLS_CURL"; fi
  # The body is read through a pipe that stops one byte past the cap, so an over-cap
  # response is cut off as it passes the cap, with or without a Content-Length (curl's
  # --max-filesize reads only that). The size is checked first: the cut makes curl fail.
  local fetched=1
  ( set -o pipefail; "$curl" -fsSL --proto '=https' --tlsv1.2 --max-time 30 --max-filesize "$_SKILLS_MAX_BYTES" \
      "$raw" 2>/dev/null | head -c "$((_SKILLS_MAX_BYTES + 1))" > "$out" ) || fetched=0
  if [ "$(wc -c < "$out")" -gt "$_SKILLS_MAX_BYTES" ]; then
    rm -f -- "$out"; _skills_die "" "cel skills add: $raw is larger than $_SKILLS_MAX_BYTES bytes - nothing written"
  fi
  if [ "$fetched" = 0 ]; then
    rm -f -- "$out"; _skills_die "" "cel skills add: could not fetch $raw - nothing written"
  fi
}

_skills_add_locked() { # <incoming> <name> <scope> <url>
  local inc="$1" n="$2" scope="$3" url="$4" target parent folder tmp to
  [ "$(_skills_catalog find "$n" | jq 'length')" = 0 ] \
    || _skills_die "$n" "cel skills add: $n is taken ($(_skills_catalog find "$n" | jq -r '[.[].scope] | join(", ")')) - nothing written"
  target="$(_skills_scope_target "$scope")" || exit 1
  parent="${target%%$'\t'*}"; to="${target#*$'\t'}"
  _skills_prune_trash
  folder="$parent/$n"
  mkdir -p "$parent" || _skills_die "$n" "cel skills add: could not make $parent - nothing written"
  mkdir -- "$folder" 2>/dev/null || _skills_die "$n" "cel skills add: $folder exists - nothing written"
  tmp="$(mktemp "$folder/.SKILL.md.XXXXXX")" || { rmdir -- "$folder"; _skills_die "$n" "cel skills add: could not write - nothing written"; }
  if ! cat -- "$inc" > "$tmp" || ! chmod 0644 "$tmp" || ! mv -f -- "$tmp" "$folder/SKILL.md"; then
    rm -rf -- "$folder"; _skills_die "$n" "cel skills add: could not write - nothing written"
  fi
  _skills_audit add "$n" "" "$to" "$url"
  _skills_refresh "$(_skills_scope_ws "$to")"
  _skills_done "$n" "$to" "$folder" "added $n to $to; agents pick it up at their next start"
}

_skills_set() { # on|off <set> --ws <ws>
  local onoff="$1" set="" ws="" json=0 wsdir out
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --ws) ws="${2:?cel skills set-$onoff --ws needs a workspace}"; shift ;;
      --ws=*) ws="${1#--ws=}" ;;
      -*) _SKILLS_JSON=$json; _skills_die "" "cel skills set-$onoff: unknown argument $1" ;;
      *) set="$1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  _skills_person "set-$onoff"
  [ -n "$set" ] && [ -n "$ws" ] || _skills_die "" "usage: cel skills set-$onoff <set> --ws <workspace> [--json]"
  if ! python3 "$CEL_ROOT/tools/skills/vendor.py" set "$set" >/dev/null 2>&1; then
    _skills_die "$set" "cel skills set-$onoff: no skill set $set (cel skills sets lists them)"
  fi
  wsdir="$(_skills_wsdir "$ws")" || exit 1
  _skills_lock _skills_switch_ws "$wsdir" _skills_set_locked "$onoff" "$set" "$ws" "$wsdir"
}

_skills_set_locked() { # <on|off> <set> <ws> <wsdir>
  local onoff="$1" set="$2" ws="$3" wsdir="$4" cur new has
  cur="$(_yqr -c '.skill_sets // []' "$wsdir/workspace.yaml")" \
    || _skills_die "$set" "cel skills set-$onoff: could not read $ws's workspace.yaml - nothing written"
  has="$(jq --arg s "$set" 'index($s) != null' <<< "$cur")"
  if [ "$onoff" = on ]; then
    [ "$has" = false ] || { _skills_done "$set" "workspace:$ws" "$wsdir" "$set is already on in $ws - nothing changed"; return 0; }
    new="$(jq -c --arg s "$set" '. + [$s]' <<< "$cur")"
  else
    [ "$has" = true ] || { _skills_done "$set" "workspace:$ws" "$wsdir" "$set is already off in $ws - nothing changed"; return 0; }
    new="$(jq -c --arg s "$set" 'map(select(. != $s))' <<< "$cur")"
  fi
  _skills_prune_trash
  # in place, as a skill's own switch is written: a YAML round-trip would delete every comment in the file
  _skills_list_edit "$set" "set-$onoff" "$wsdir/workspace.yaml" _yaml_set_top_key "$wsdir/workspace.yaml" skill_sets "$new"
  _skills_audit "set-$onoff" "$set" "" "workspace:$ws"
  _skills_refresh "$ws"
  if [ "$onoff" = on ]; then
    _skills_done "$set" "workspace:$ws" "$wsdir" "$set is on in $ws; its agents get it at their next start"
  else
    _skills_done "$set" "workspace:$ws" "$wsdir" "$set is off in $ws; its agents lose it at their next start"
  fi
}

# ------------------------------------------------- a skill switched off, per place
# `cel skills off|on <name> --ws <ws> [--product <p>]` leaves a skill out of one workspace's agents, or
# one product's: the place's skills_off list in workspace.yaml holds the name, and the launch reads that
# list (lib/workspace.sh ws_skills_off, lib/run.sh _run_skills_off_args). A workspace's switch reaches its
# products' launches too; a product's switch is that product's alone. Nothing is linked or moved.
_skills_switch() { # off|on <name> --ws <ws> [--product <p>] [--json]
  local onoff="$1" name="" ws="" product="" json=0 wsdir row scope kind rws rp
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --ws) ws="${2:?cel skills $onoff --ws needs a workspace}"; shift ;;
      --ws=*) ws="${1#--ws=}" ;;
      --product) product="${2:?cel skills $onoff --product needs a product}"; shift ;;
      --product=*) product="${1#--product=}" ;;
      -*) _SKILLS_JSON=$json; _skills_die "" "cel skills $onoff: unknown argument $1" ;;
      *) name="$1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  _skills_person "$onoff"
  [ -n "$name" ] && [ -n "$ws" ] || _skills_die "" "usage: cel skills $onoff <name> --ws <workspace> [--product <product>] [--json]"
  wsdir="$(_skills_wsdir "$ws")" || exit 1
  if [ -n "$product" ] && ! ws_product_names "$wsdir" | grep -qxF -- "$product"; then
    _skills_die "$name" "cel skills $onoff: no product $product in workspace $ws (cel ws status lists them)"
  fi
  row="$(_skills_one "$name")" || exit 1
  scope="$(jq -r .scope <<< "$row")"; kind="$(jq -r .kind <<< "$row")"
  [ "$scope" != off ] || _skills_die "$name" "cel skills $onoff: $name is kept in the off folder and loaded by no agent, so there is no launch to switch off - nothing changed"
  [ "$kind" != other ] || _skills_die "$name" "cel skills $onoff: $name is not cel's - it is listed only - nothing changed"
  case "$scope" in
    workspace:*)
      rws="${scope#workspace:}"
      [ "$rws" = "$ws" ] || _skills_die "$name" "cel skills $onoff: $name is workspace $rws's own skill and reaches that workspace's agents only - nothing changed" ;;
    product:*)
      rws="${scope#product:}"; rp="${rws#*/}"; rws="${rws%%/*}"
      [ "$rws" = "$ws" ] && [ "$rp" = "$product" ] \
        || _skills_die "$name" "cel skills $onoff: $name is product $rws/$rp's own skill and reaches that product's agents only (--ws $rws --product $rp) - nothing changed" ;;
  esac
  _skills_lock _skills_switch_ws "$wsdir" _skills_switch_locked "$onoff" "$name" "$ws" "$product" "$wsdir" "$row"
}

# THE WORKSPACE LOCK, the one lib/mode.sh takes for its own edit of workspace.yaml (.cel/workspace.lock, the same
# wait). Taken inside the skills lock, in that order everywhere: nothing takes the skills lock while holding the
# workspace lock. It is taken before the file is read and held through the write, so a mode change and a skill
# switch cannot each write from a copy the other has already changed.
_skills_switch_ws() { # <wsdir> <function> <args...>
  local wsdir="$1"; shift
  mkdir -p "$wsdir/.cel" || _skills_die "" "cannot make $wsdir/.cel - nothing written"
  (
    if have flock; then
      exec {fd}>"$wsdir/.cel/workspace.lock" \
        && flock -w "${CEL_MODE_WRITE_LOCK_WAIT:-10}" "$fd" \
        || _skills_die "" "$(basename "$wsdir") is being edited (its workspace lock is held) - nothing written"
    fi
    "$@"
  )
}

# The words of a space-separated list, as a sentence list: "a", "a and b", "a, b and c".
_skills_words() { # <"a b c"> -> "a, b and c"
  # shellcheck disable=SC2206 # the names are single words
  local -a w=($1)
  local n="${#w[@]}" i out=""
  for ((i = 0; i < n; i++)); do
    if [ "$i" -eq 0 ]; then out="${w[i]}"
    elif [ "$i" -eq $((n - 1)) ]; then out+=" and ${w[i]}"
    else out+=", ${w[i]}"; fi
  done
  printf '%s' "$out"
}

# THE LIST EDIT, with the editor's own reason: its stderr is the message cel skills shows and sends in --json, so a
# CRLF file, a flow list or a second document says what to do, not a generic failure. Its "refused: " prefix goes.
_skills_list_edit() { # <name> <verb> <file> <editor function> <editor args...>
  local name="$1" verb="$2" file="$3" err="" rc=0 msg
  shift 3
  err="$("$@" 2>&1 1>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] && return 0
  msg="${err#refused: }"
  [ -n "$msg" ] || msg="could not write $file"
  _skills_die "$name" "cel skills $verb: $msg"
}

_skills_switch_locked() { # <off|on> <name> <ws> <product or ""> <wsdir> <row JSON>
  local onoff="$1" name="$2" ws="$3" product="$4" wsdir="$5" row="$6" where cur new has ws_has tmp inherited honoured kept msg
  where="workspace:$ws"; [ -z "$product" ] || where="product:$ws/$product"
  cur="$(_yqr -c '.skills_off // []' "$wsdir/workspace.yaml")" \
    || _skills_die "$name" "cel skills $onoff: could not read $ws's workspace.yaml - nothing written"
  ws_has="$(jq --arg s "$name" 'index($s) != null' <<< "$cur")"
  if [ -n "$product" ]; then
    # the product's own list, read from the same entry the write edits: products[] when declared, else the bare
    # repo's repos[] entry
    local key=products
    ws_product_declared "$wsdir" "$product" || key=repos
    cur="$(_yqr -c --arg p "$product" --arg k "$key" '((.[$k] // []) | map(select(.name == $p)))[0].skills_off // []' "$wsdir/workspace.yaml")" \
      || _skills_die "$name" "cel skills $onoff: could not read $product's entry in $ws's workspace.yaml - nothing written"
  fi
  has="$(jq --arg s "$name" 'index($s) != null' <<< "$cur")"
  # a product's agents also leave out what their workspace holds off
  inherited=false; [ -z "$product" ] || inherited="$ws_has"
  honoured="$(jq -r '.off_honoured_by | join(" ")' <<< "$row")"; kept="$(jq -r '.off_not_honoured_by | join(" ")' <<< "$row")"
  if [ "$onoff" = off ]; then
    if [ "$has" = true ]; then _skills_done "$name" "$where" "$wsdir" "$name is already off in $where - nothing changed"; return 0; fi
    new="$(jq -c --arg s "$name" '. + [$s]' <<< "$cur")"
    if [ -n "$honoured" ]; then
      msg="$name is off in $where: $(_skills_words "$honoured") agents leave it out at their next start"
    else
      msg="$name is off in $where, but no switch for it is proven on any runtime yet"
    fi
    [ -z "$kept" ] || msg+=". Still loaded by $(_skills_words "$kept") agents, where the switch is not proven or absent"
    msg+="."
  else
    if [ "$has" = false ]; then
      if [ "$inherited" = true ]; then
        _skills_done "$name" "$where" "$wsdir" "$name is already on in $where, but it is off in $ws, so $where's agents still leave it out - nothing changed"
      else
        _skills_done "$name" "$where" "$wsdir" "$name is already on in $where - nothing changed"
      fi
      return 0
    fi
    new="$(jq -c --arg s "$name" 'map(select(. != $s))' <<< "$cur")"
    msg="$name is on in $where; its agents get it back at their next start"
    [ "$inherited" != true ] || msg+=". It stays off in $ws, so $where's agents still leave it out"
    msg+="."
  fi
  _skills_prune_trash
  # THE WRITE IS IN PLACE. workspace.yaml is hand-written and commented: a YAML round-trip would delete every
  # comment, so the one list is edited in the text (lib/yaml.sh _yaml_set_item_key / _yaml_set_top_key), and a
  # write whose proof fails - the data or any other line changed - is refused, writing nothing.
  if [ -n "$product" ]; then
    # a declared product keeps its list on products[]; a bare repo (an implicit product) on repos[], where its
    # mode, home and lead already are (lib/mode.sh _mode_write chooses the same place)
    if ws_product_declared "$wsdir" "$product"; then
      _skills_list_edit "$name" "$onoff" "$wsdir/workspace.yaml" _yaml_set_item_key "$wsdir/workspace.yaml" products "$product" skills_off "$new"
    else
      _skills_list_edit "$name" "$onoff" "$wsdir/workspace.yaml" _yaml_set_item_key "$wsdir/workspace.yaml" repos "$product" skills_off "$new"
    fi
  else
    _skills_list_edit "$name" "$onoff" "$wsdir/workspace.yaml" _yaml_set_top_key "$wsdir/workspace.yaml" skills_off "$new"
  fi
  _skills_audit "$onoff" "$name" "" "$where"
  _skills_done "$name" "$where" "$wsdir" "$msg"
}

# ------------------------------------------------- reads, and the monthly clear-out
# WHEN A SKILL WAS LAST READ is kept in ~/.local/share/cel/skills/reads.json, from the
# agents' session logs (tools/skills/reads.py). Nothing else records a use. `list` shows it
# as last_read. `audit` names the learned skills not read for 60 days (CEL_SKILLS_UNREAD_DAYS)
# and what the learned list costs each agent in prompt tokens. Once a month one card asks
# the owner; ONLY his answer moves anything, and to trash (30 days, restorable).
_SKILLS_CARD_MOVE="Move them to trash"
_SKILLS_CARD_KEEP="Keep them"

_skills_py() { SK_HOME="$(_skills_home)" python3 "$CEL_ROOT/tools/skills/reads.py" "$@"; }
# now, as a stamp; CEL_SKILLS_NOW fixes it for the suite's tests (reads.py reads it too)
_skills_stamp() { if [ -n "${CEL_SKILLS_NOW:-}" ] && cel_under_suite; then date -u -d "@$CEL_SKILLS_NOW" +%Y-%m-%dT%H:%M:%SZ; else date -u +%Y-%m-%dT%H:%M:%SZ; fi; }
_skills_days() { printf '%s' "${CEL_SKILLS_UNREAD_DAYS:-60}"; }
# Both callers (ask and apply) hold the skills write lock from the card read through rename.
_skills_state_file() { printf '%s/audit-state.json' "$(_skills_home)"; }
_skills_state() { jq -c 'select(type == "object")' "$(_skills_state_file)" 2>/dev/null | sed -n 1p | grep . || printf '{}'; }
_skills_state_put() { # <jq filter> [jq args...]: the state, changed, written whole
  local f tmp new; f="$(_skills_state_file)"
  mkdir -p "$(_skills_home)"
  new="$(_skills_state | jq -c "${@}")" || return 1
  tmp="$f.$$.tmp"; printf '%s\n' "$new" > "$tmp" && mv -f -- "$tmp" "$f"
}

_skills_reads() {
  local scan=0 json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --scan) scan=1 ;;
      --json) json=1 ;;
      *) _SKILLS_JSON=$json; _skills_die "" "cel skills reads: unknown argument $1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  local out
  if [ "$scan" = 1 ]; then
    mkdir -p "$(_skills_home)"
    out="$( ( exec 9>>"$(_skills_home)/reads.lock"; flock -w 120 9 && _skills_py scan ) 2>&1)" \
      || _skills_die "" "cel skills reads: the scan failed: $out"
  else
    out="$(jq -c '{scanned_at: (.scanned_at // null), since: (.since // null), logs: (.logs // 0), skills_read: ((.skills // {}) | length)}' "$(_skills_home)/reads.json" 2>/dev/null)" \
      || out='{"scanned_at":null,"since":null,"logs":0,"skills_read":0}'
  fi
  if [ "$json" = 1 ]; then printf '%s\n' "$out"; else
    jq -r '"reads: \(.skills_read) skills read, from \(.logs) logs since \(.since // "never"); last scan \(.scanned_at // "never")"' <<< "$out"
  fi
}

# The card's record (audit-state.json) with where it stands: open, moved, kept or dropped. Status 1 when
# its mailbox cannot be read: an unreadable answer is not an open card.
_skills_card_now() { # -> JSON {} or the card with .state
  local st card ws id res
  st="$(_skills_state)"; card="$(jq -c '.card // empty' <<< "$st")"
  [ -n "$card" ] || { printf '{}'; return 0; }
  [ -z "$(jq -r '.state // empty' <<< "$card")" ] || { printf '%s' "$card"; return 0; }
  ws="$(jq -r .ws <<< "$card")"; id="$(jq -r .id <<< "$card")"
  res=""
  if [ -n "$ws" ]; then
    res="$(cmd_inbox export --workspace "$ws" --if-exists --kind resolution)" \
      || { printf 'cel skills audit: the mailbox of %s cannot be read - the card is not known\n' "$ws" >&2; return 1; }
    res="$(jq -cR --arg id "$id" 'fromjson? | select(.kind == "resolution" and .ref == $id)' <<< "$res" 2>/dev/null | tail -n 1)"
  fi
  if [ -z "$res" ]; then jq -c '. + {state: "open"}' <<< "$card"
  else jq -c --argjson r "$res" '. + {state: "answered", answer: ($r.answer // null), answered_at: ($r.ts // null), dropped: ($r.dropped // $r.withdrawn // null)}' <<< "$card"; fi
}

_skills_review() {
  local days json=0 tick=0 ask=0 apply=0 ws="" rows out card
  days="$(_skills_days)"
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --days) days="${2:?cel skills audit --days needs a number}"; shift ;;
      --ws) ws="${2:?cel skills audit --ws needs a workspace}"; shift ;;
      --tick) tick=1 ;;
      --ask) ask=1 ;;
      --apply) apply=1 ;;
      *) _SKILLS_JSON=$json; _skills_die "" "cel skills audit: unknown argument $1" ;;
    esac
    shift
  done
  _SKILLS_JSON=$json
  case "$days" in ''|*[!0-9]*) _skills_die "" "cel skills audit: --days is a whole number of days" ;; esac
  [ "$days" -ge 1 ] || _skills_die "" "cel skills audit: --days is at least 1"
  local notes=()
  if [ "$tick" = 1 ]; then
    _skills_reads --scan >/dev/null 2>&1 || notes+=("the session logs could not be scanned")
  fi
  if [ "$tick" = 1 ] || [ "$apply" = 1 ]; then
    notes+=("$(_skills_lock _skills_review_apply "$days" "$tick")")
  fi
  rows="$(_skills_catalog list "")" || _skills_die "" "cel skills audit: could not read the skills"
  out="$(printf '%s' "$rows" | _skills_py audit --days "$days")" || _skills_die "" "cel skills audit: could not work it out"
  if [ "$tick" = 1 ] || [ "$ask" = 1 ]; then
    local due=0
    [ "$ask" = 0 ] || due=1
    # a timer files it once a calendar month
    if [ "$tick" = 1 ] && [ "$(jq -r '.card.month // ""' <<< "$(_skills_state)")" != "$(date -u +%Y-%m)" ]; then due=1; fi
    [ "$due" = 0 ] || notes+=("$(_skills_lock _skills_review_ask "$out" "$ws")")
  fi
  card="$(set -o pipefail; _skills_card_now | jq -c 'del(.names, .paths)')" || _skills_die "" "cel skills audit: could not read the card's mailbox"
  out="$(jq -c --argjson c "$card" --argjson notes "$(printf '%s\n' "${notes[@]:-}" | jq -R . | jq -sc 'map(select(. != ""))')" \
    '. + {card: (if $c == {} then null else $c end), notes: $notes}' <<< "$out")"
  if [ "$json" = 1 ]; then printf '%s\n' "$out"; return 0; fi
  jq -r '"\(.count) of \(.learned) learned skills not read in \(.days) days. Learned list: ~\(.cost.agent.now) tokens an agent now, ~\(.cost.agent.after) after a clear-out (\(.cost.per_token_chars) characters a token).",
         (.unread[:10][] | "  \(.name)  \(.scope)  last read \(.last_read // "never seen")"),
         (.notes[] | "note: " + .)' <<< "$out"
}

# File the month's card, once. -> one line for the notes: what was done, or nothing.
_skills_review_ask() { # <audit json> <ws or "">
  local a="$1" ws="$2" st days count title ctx ex cost opts fields route rec id month cur
  st="$(_skills_state)"
  month="$(date -u +%Y-%m)"
  # one card at a time: a card not yet answered stands, and no second one is filed beside it
  case "$(jq -r '.card.id // ""' <<< "$st")" in
    "") ;;
    *) cur="$(_skills_card_now)" || { printf 'the card could not be read; no second one filed'; return 0; }
       [ "$(jq -r '.state // "" ' <<< "$cur")" != open ] || { printf 'the %s card is still open; no second one filed' "$(jq -r '.card.month' <<< "$st")"; return 0; } ;;
  esac
  days="$(jq -r .days <<< "$a")"; count="$(jq -r .count <<< "$a")"
  [ "$count" -gt 0 ] || { printf 'no learned skill is unread for %s days; no card' "$days"; return 0; }
  [ -n "$ws" ] || ws="$(registry_names 2>/dev/null | sed -n 1p)"
  [ -n "$ws" ] || { printf 'no workspace is registered to file the card in'; return 0; }
  ex="$(jq -r '[.unread[:5][] | .name] | join(", ")' <<< "$a")"
  cost="$(jq -r '"\(.cost.agent.now) tokens now, about \(.cost.agent.after) after"' <<< "$a")"
  title="Learned skills not read in $days days"
  ctx="$count of the $(jq -r .learned <<< "$a") learned skills have not been read by any agent in $days days, for example $ex. Every agent carries the learned list in its prompt, about $cost (estimated at $(jq -r .cost.per_token_chars <<< "$a") characters a token). Moving them to trash takes them out of the prompt and keeps them for 30 days, and the Skills screen restores any of them in one click. Keeping them leaves the list as it is and asks again in $days days. Nothing moves until you answer."
  opts="$(jq -nc --arg m "$_SKILLS_CARD_MOVE" --arg k "$_SKILLS_CARD_KEEP" --arg d "$days" --arg c "$count" '[
    {label: $m, tradeoff: "Smaller prompts for every agent; any of them comes back from trash for 30 days.", effect: ("Moves all " + $c + " to trash now. Restorable for 30 days.")},
    {label: $k, tradeoff: "The list and its token cost stay as they are.", effect: ("Changes nothing. These skills are not asked about again for " + $d + " days.")}]')"
  route="$(_decide_route "$ws" skills owner 2>/dev/null || true)"
  fields="$(jq -nc --arg title "$title" --argjson options "$opts" --arg context "$ctx" --arg route "$route" --arg days "$days" --arg count "$count" \
    --arg rec "$([ "$(jq -r '.reads.covered_days // 0' <<< "$a")" -ge "$days" ] && echo 1 || echo 2)" \
    '{title: $title, options: $options, recommended: ($rec | tonumber), context: $context, blocks: "", asker: "skills", message: $title, prs: [], topic: "owner"}
     + (if $route != "" then {route: ($route | fromjson)} else {} end)
     + {happened: ($count + " learned skills have not been read in " + $days + " days."), choice: "Move the unread learned skills to trash?",
        if_ignored: "Nothing moves. The card stays open and no second one is filed."}')"
  id="$(_decide_locked "$ws" _decide_ask_write "$ws" skills "$title" "$fields" 2>/dev/null)" && [ -n "$id" ] \
    || { printf 'the card could not be filed'; return 0; }
  mkdir -p "$(_skills_home)" && printf '%s\n%s\n' "$st" "$a" | jq -cs --arg id "$id" --arg ws "$ws" --arg m "$month" --arg at "$(_skills_stamp)" --arg d "$days" --arg n "$count" \
    '.[0] + {card: {id: $id, ws: $ws, month: $m, filed_at: $at, days: ($d | tonumber), count: ($n | tonumber), names: [.[1].unread[].name], paths: [.[1].unread[].path]}}' \
    > "$(_skills_state_file).$$.tmp" && mv -f -- "$(_skills_state_file).$$.tmp" "$(_skills_state_file)"
  printf 'filed the card for %s skills (decision %s)' "$count" "$id"
}

# An answered card's move that has not happened says why, on the card, until a pass moves them.
_skills_card_waits() { # <why>
  _skills_state_put '.card.reason = $r | .card.reason_at = $at' --arg r "$1" --arg at "$(_skills_stamp)"
}

# The owner's answer to the card, done. Move: every skill the card named that is still unread goes to
# trash in one write, each by its own folder (a same-named skill in another place is not on the card); one
# read since the card was filed keeps it out. Keep: their clock starts again.
_skills_review_apply() { # <days> <tick: 1 when a timer runs it and a refusal is no error>
  local card now answer names rows keep=() n at moved why
  now="$(_skills_card_now)" || { printf 'the card could not be read'; return 1; }
  [ "$(jq -r '.state // ""' <<< "$now")" = answered ] || { [ "$(jq -r '.state // ""' <<< "$now")" != open ] || printf 'the card is waiting for the owner'; return 0; }
  [ -z "$(jq -r '.applied // empty' <<< "$now")" ] || return 0
  answer="$(jq -r '.answer // ""' <<< "$now")"
  names="$(jq -c '.names' <<< "$now")"
  at="$(_skills_stamp)"
  if [ "$answer" = "$_SKILLS_CARD_KEEP" ]; then
    _skills_state_put 'reduce .card.names[] as $name (. ; .kept[$name] = $at) | .card.state = "kept" | .card.done_at = $at | .card.applied = true' --arg at "$at" || { printf 'could not record the keep answer'; return 1; }
    printf 'kept %s skills; they are not asked about for %s days' "$(jq 'length' <<< "$names")" "$1"
    return 0
  fi
  if [ "$answer" != "$_SKILLS_CARD_MOVE" ]; then
    _skills_state_put '.card.state = "dropped" | .card.done_at = $at | .card.applied = true' --arg at "$at"
    printf 'the card was closed without a choice; nothing moved'
    return 0
  fi
  # moving is the owner's: a timer that is no person leaves the answer for the dashboard's own pass
  if ! ( _skills_person "audit --apply" ) >/dev/null 2>&1 7>/dev/null; then
    # An attempted move already recorded what happened. A timer that cannot
    # retry it has no new information and must not replace that explanation.
    if jq -e 'has("moved") and .reason != null' <<< "$now" >/dev/null; then
      jq -r .reason <<< "$now"
      return 0
    fi
    why="waiting for the dashboard or his shell to do it"
    _skills_card_waits "$why"
    printf 'the owner answered; %s (cel skills audit --apply)' "$why"
    return 0
  fi
  rows="$(_skills_catalog list "")" || { _skills_card_waits "the skills could not be read"; printf 'the skills could not be read; nothing moved'; return 0; }
  # by path: each place the card named that is still unread; a skill of the same name elsewhere is not on the card
  mapfile -t keep < <(printf '%s\n%s\n' "$(jq -c '.paths // []' <<< "$now")" "$rows" \
    | jq -c -s --arg filed "$(jq -r .filed_at <<< "$now")" '.[0] as $paths | .[1][]
      | select(.path as $p | any($paths[]; . == $p)) | select(.kind == "learned" or .kind == "workspace") | select(.scope != "off")
      | select((.last_read // "") <= $filed)')
  local total; total="$(jq '.moved // 0' <<< "$now")"
  if [ "${#keep[@]}" -eq 0 ]; then
    _skills_state_put '.card.state = "moved" | .card.moved //= 0 | .card.done_at = $at | .card.applied = true | del(.card.reason, .card.reason_at)' --arg at "$at"
    printf 'moved %s in all; none of the skills on the card was left to move' "$total"; return 0
  fi
  # the rows ride in a shell variable, never the environment or an argument: a list of 1,600 is past what a process may be handed
  # Already under _skills_lock. Count receipts separately from error text.
  if moved="$(
    _SKILLS_MOVE="$(printf '%s\n' "${keep[@]}")"
    _SKILLS_JSON=0
    _skills_done() { printf 'skill moved\n'; }
    _skills_move_locked 2>&1
  )"; then
    _skills_audit "audit-clear" "${#keep[@]} skills" >/dev/null 2>&1 || true
    total=$((total + ${#keep[@]}))
    _skills_state_put '.card.state = "moved" | .card.moved = ($n | tonumber) | .card.done_at = $at | .card.applied = true | del(.card.reason, .card.reason_at)' --arg n "$total" --arg at "$at"
    printf 'moved %s skill%s to trash on the owner'"'"'s answer; each is restorable for 30 days' "$total" "$([ "$total" = 1 ] || printf s)"
  else
    local done_count
    done_count="$(grep -cx 'skill moved' <<< "$moved" || :)"
    why="moved $((total + done_count)) to trash in all; $((${#keep[@]} - done_count)) not moved: $(tail -n 1 <<< "$moved")"
    _skills_state_put '.card.moved = $total | .card.reason = $r | .card.reason_at = $at' --argjson total "$((total + done_count))" --arg r "$why" --arg at "$at"
    printf '%s' "$why"
  fi
}

_skills_usage() {
  cat <<'USAGE'
  cel skills list [--ws <ws>] [--json]     every skill cel can see: kind, scope, loaded by, changed
  cel skills show <name> [--json]          its SKILL.md text (--json: the row, text and other files)
  cel skills sets [--json]                 the vendored skill sets, and the workspaces each is on in
  cel skills edit <name> --file <SKILL.md> [--json]    owner: replace a learned or workspace skill's text
  cel skills rm <name>... [--json]         owner: move learned or workspace skills to trash
  cel skills restore <name> [--json]       owner: put the newest trashed <name> back where it was
  cel skills scope <name> <scope> [--json] owner: move a skill to box, workspace:<ws>, product:<ws>/<product> or off
  cel skills add --file <SKILL.md> [--scope <scope>] [--check] [--json]
  cel skills add --url <https GitHub URL> [--scope <scope>] [--check] [--json]
                                           owner: add a skill (--check validates and writes nothing)
  cel skills reads [--scan] [--json]       when each skill was last read by an agent (omp, Claude, Pi); --scan reads the new session logs
  cel skills audit [--days N] [--json]     the learned skills nobody read for N days (60), what the learned list costs, the trash
  cel skills audit --tick|--ask|--apply    the monthly card: --ask files it, --apply (owner) moves the answered card's skills to trash, --tick does both when due
  cel skills set-on|set-off <set> --ws <ws> [--json]   owner: a vendored set for one workspace
  cel skills off|on <name> --ws <ws> [--product <p>] [--json]   owner: leave a skill out of one workspace's (or one product's) agents
  cel skills show|edit|rm|scope ... --kind <kind> or --path <path>   picks one place when a name is in several
USAGE
}

cmd_skills() { # <verb> [args] - see _skills_usage
  local sub="${1:-}"
  # fd 7 is the command's own stdout, kept for refusals made inside $(...).
  exec 7>&1
  [ $# -eq 0 ] || shift
  case "$sub" in
    list) _skills_list "$@" ;;
    show) _skills_show "$@" ;;
    sets) _skills_sets "$@" ;;
    edit) _skills_edit "$@" ;;
    rm) _skills_rm "$@" ;;
    restore) _skills_restore "$@" ;;
    scope) _skills_scope "$@" ;;
    reads) _skills_reads "$@" ;;
    audit) _skills_review "$@" ;;
    add) _skills_add "$@" ;;
    set-on) _skills_set on "$@" ;;
    set-off) _skills_set off "$@" ;;
    off) _skills_switch off "$@" ;;
    on) _skills_switch on "$@" ;;
    ""|help|-h|--help) _skills_usage ;;
    *) _skills_die "" "unknown: cel skills $sub (list|show|sets|edit|rm|restore|scope|reads|audit|add|set-on|set-off|off|on)" ;;
  esac
}
