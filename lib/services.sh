# shellcheck shell=bash
# cel services - the things this box is RUNNING, as one list.
#
# ONE MODEL, TWO SOURCES. A service is what `services:` declares, and a box
# service is a file in services.d. They share one row shape because they are
# the same question to an operator: something is listening on a port and I
# want to look at it.
[ -n "${_CEL_SERVICES:-}" ] && return 0
_CEL_SERVICES=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/memory.sh
. "${BASH_SOURCE[0]%/*}/memory.sh"

# Overridable so the suite can drive every pane operation against a stub that
# logs its argv: a service is a pane, and a test that cannot see the pane call
# proves nothing about start or stop.
_SERVICES_HERDR="${CEL_SERVICES_HERDR:-herdr}"

svc_state_file() { printf '%s' "$1/.cel/services.json"; }

# --- box services ------------------------------------------------------------
#
# THE SOURCE WITH NO WORKSPACE. Services like the auth broker and gateway
# belong to the BOX - every workspace uses them and none owns them - so they
# live in `services.d`, one JSON file per service with exactly a `services:`
# row's shape, and every consumer that iterates services gets them for free.
#
# 0600 files in a 0700 directory: `env` is where a service's bearer goes, and
# the gateway's bearer grants every subscription in the vault.
svc_box_dir() {
  printf '%s' "${CEL_SERVICES_D:-${XDG_CONFIG_HOME:-$HOME/.config}/cel/services.d}"
}

# State for a box service is the box's, never a workspace's: a pane id written
# into some workspace's .cel/ is lost the moment that workspace is removed,
# and then nothing on this box can stop the service.
svc_box_state_dir() {
  printf '%s' "${CEL_SERVICES_STATE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/services}"
}

svc_box_state_file() { printf '%s' "$(svc_box_state_dir)/$1.json"; }
svc_box_declared() { [ -f "$(svc_box_dir)/$1.json" ]; }

# One JSON object per box service, in the shape `_svc_declared` yields. Its
# kind and workspace say "box" (for one day they said "host"; every reader
# here and in tools/dash still takes either). A bare
# `port:` is accepted because box services are loopback by construction and
# repeating http://127.0.0.1: in every file is a typo waiting to happen.
_svc_box() {
  local d f; d="$(svc_box_dir)"
  [ -d "$d" ] || return 0
  for f in "$d"/*.json; do
    [ -f "$f" ] || continue
    jq -c --arg fb "$(basename "$f" .json)" --arg home "$HOME" '{
        name: (.name // $fb),
        url: (.url // (if (.port // "") != "" then "http://127.0.0.1:" + (.port|tostring) else "" end)),
        cmd: (.cmd // ""), cwd: (if (.cwd // "") != "" then .cwd else $home end),
        health: (.health // ""), health_auth: (.health_auth // ""),
        restart: (.restart // ""), env: (.env // {}),
        kind: "box", workspace: "box", ticket: ""
      }' "$f" 2>/dev/null || true
  done
}

# Write one, tight and atomically. The caller hands over the row it wants on
# disk; the permissions are not the caller's to get wrong.
svc_box_write() { # <name> <json-spec>
  local d f tmp; d="$(svc_box_dir)"
  mkdir -p "$d"; chmod 700 "$d" 2>/dev/null || true
  f="$d/$1.json"
  tmp="$(mktemp "$d/.svc.XXXXXX")"
  chmod 600 "$tmp"
  printf '%s\n' "$2" > "$tmp" && mv "$tmp" "$f"
  chmod 600 "$f"
}

# --- Celestial's own services ------------------------------------------------
#
# THE PLANE'S OWN SERVICES ARE KNOWN BY WHAT THEY ARE, never by the port they
# hold: a port is whatever someone bound. They are the user units cel installs
# and runs - the A2A service, the sandbox proxy and lifecycle (lib/rt.sh), the
# dashboard (lib/dash.sh), the pages servers (lib/pages.sh), the gateway and
# its LAN transport (cel gateway install), the decide bridge (lib/install.sh)
# and the steward - and the box services declared above (services.d), by
# their names and their commands. Every view that asks "is this a server
# somebody should own?" (lib/serve.sh: the unledgered report, `cel serve
# adopt`) asks this; anything else named `cel`, or `node`, is not one of them.
SVC_CEL_UNITS=(cel-a2a cel-sandbox-proxy cel-sandbox-lifecycle cel-dash cel-pages cel-pages-public
  cel-auth-gateway cel-gateway-lan cel-decide-bridge cel-steward)
svc_cel_units() { # -> the plane's own unit names, then the box services', one per line
  printf '%s\n' "${SVC_CEL_UNITS[@]}"
  _svc_box | jq -r '.name // empty' 2>/dev/null || true
}
svc_box_cmds() { # -> each box service's declared command, one per line
  _svc_box | jq -r '.cmd // "" | select(. != "")' 2>/dev/null || true
}

# A PORT IS THE HANDLE. Everything below - listening, health, the proxy path,
# the row an operator clicks - keys off the port in the declared url, so a url
# without one (http://host/path) is taken as the scheme's default rather than
# guessed at. Userinfo and a bracketed IPv6 host are skipped; a port that is
# not a number is 0, never a fragment of the host.
svc_port_of_url() { # <url>
  local u="${1:-}" hostport port=""
  [ -n "$u" ] || { printf 0; return 0; }
  hostport="${u#*://}"; hostport="${hostport%%[/?#]*}"; hostport="${hostport##*@}"
  case "$hostport" in
    \[*\]:*) port="${hostport##*\]:}" ;;
    \[*) ;;
    *:*) port="${hostport##*:}" ;;
  esac
  [ -n "$port" ] || case "$u" in https://*) port=443 ;; *) port=80 ;; esac
  case "$port" in *[!0-9]*) port=0 ;; esac
  printf '%s' "$port"
}

# Listening means something accepted a connection. Deliberately /dev/tcp, in
# bash itself: reaching for nc or lsof would make "is it up" depend on what a
# given box happens to have installed, and this is the question every row asks.
svc_listening() { # <port>
  local p="${1:-0}"
  [ "$p" -gt 0 ] 2>/dev/null || return 1
  (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null
}

# A value a service declaration may name rather than hold: `$NAME` or
# `$(one command)`, so a bearer is read at launch and never sits on disk. The
# pattern is narrow on purpose - no quotes, semicolons, backticks or pipes.
_svc_value_is_dynamic() { # <declared value>
  printf '%s' "${1:-}" | grep -Eq '^\$[A-Za-z_][A-Za-z0-9_]*$|^\$\([A-Za-z0-9_][A-Za-z0-9_./ -]*\)$'
}

_svc_shell_value() { # <declared value> -> the value, expanded if it is such a form
  local v="${1:-}"
  if _svc_value_is_dynamic "$v"; then
    eval "printf '%s' \"$v\"" 2>/dev/null || true
    return 0
  fi
  printf '%s' "$v"
}

# UP IS NOT HEALTHY. A dev server binds its port long before it can answer,
# and a process wedged mid-compile keeps the socket open - so a declared
# `health:` path is asked, with a short budget: a probe that can block for
# thirty seconds turns one sick service into a dashboard that will not draw.
#
# The declaration may be a path OR a whole URL, and it may name a bearer: the
# broker and the gateway answer 401 to an unauthenticated read. The token
# rides stdin, never argv - a bearer in a command line is a bearer in `ps` -
# and a bearer for a loopback URL never goes through a proxy (curl_direct).
svc_health_ok() { # <port> <health path or url> [auth: "bearer <value-or-$(cmd)>"]
  local p="${1:-0}" h="${2:-}" auth="${3:-}" url tok
  [ -n "$h" ] || return 1
  case "$h" in
    http://*|https://*) url="$h" ;;
    /*) url="http://127.0.0.1:$p$h" ;;
    *)  url="http://127.0.0.1:$p/$h" ;;
  esac
  if [ -n "$auth" ]; then
    tok="$(_svc_shell_value "${auth#bearer }")"
    if [ -n "$tok" ]; then
      if url_is_loopback "$url"; then
        printf 'Authorization: Bearer %s\n' "$tok" \
          | curl_direct -sf -m 2 -o /dev/null "$url" -H @- 2>/dev/null
      else
        printf 'Authorization: Bearer %s\n' "$tok" \
          | curl -sf -m 2 -o /dev/null "$url" -H @- 2>/dev/null
      fi
      return $?
    fi
  fi
  curl -sf -m 2 -o /dev/null "$url" 2>/dev/null
}

# The first process whose cwd is inside the service's directory. herdr exposes
# no pid for a pane, so the cwd is the only handle there is - the same
# attribution lib/memory.sh makes: a process that chdirs elsewhere leaves the tree.
# One /proc walk per snapshot, not one per service: a readlink fork per process
# per row took seconds. The snapshot is a plain string; each lookup greps it.
SVC_PROCS="${SVC_PROCS:-}"
svc_proc_snapshot() { # pid TAB cwd, this user's processes only
  local me; me="$(id -un)"
  SVC_PROCS="$({ ls -l /proc/[0-9]*/cwd 2>/dev/null || true; } \
    | awk -v me="$me" '$3 == me { i = NF - 2; p = $i; sub(/.*\/proc\//, "", p); sub(/\/cwd$/, "", p); print p "\t" $NF }')"
}
svc_proc_snapshot_clear() { SVC_PROCS=""; }

svc_pid_of_dir() { # <dir> -> pid, or 0
  local dir="${1:-}" snap
  dir="${dir%/}"
  [ -n "$dir" ] && [ -d "$dir" ] || { printf 0; return 0; }
  snap="$SVC_PROCS"
  [ -n "$snap" ] || { svc_proc_snapshot; snap="$SVC_PROCS"; }
  # A first match can come before a pipe's worth of other processes. Feed
  # awk directly so its early exit cannot break a writer and append a second
  # PID via pipefail. Emit one validated PID or the missing-process sentinel.
  awk -F'\t' -v d="$dir" '
    $2 == d || index($2, d "/") == 1 { pid = $1; exit }
    END { print (pid ~ /^[0-9]+$/ ? pid : 0) }' <<< "$snap"
}

svc_uptime_secs() { # <pid>
  local pid="${1:-0}" s
  [ "$pid" -gt 0 ] 2>/dev/null || { printf 0; return 0; }
  s="$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
  printf '%s' "${s:-0}"
}

# REACH IS THE WHOLE POINT. Dev servers and previews listen on 127.0.0.1,
# which from a remote laptop is the laptop. The dashboard binds the tailnet IP,
# so the address that works from there is the dash's proxy path - and only
# when the dash is up, because a URL that 404s is worse than the loopback one
# an operator can tunnel. One dashboard serves the box, so every workspace's
# services reach through the same port; <wsdir> stays in the signature for its callers.
svc_reach() { # <wsdir> <port>
  local port="${2:-0}" dport host
  [ "$port" -gt 0 ] 2>/dev/null || return 0
  # shellcheck source=lib/dash.sh
  . "${BASH_SOURCE[0]%/*}/dash.sh"
  dport="$(dash_port)"
  svc_listening "$dport" || return 0
  host="${CEL_DASH_HOST:-$(dash_host)}"
  printf 'http://%s:%s/svc/%s/' "$host" "$dport" "$port"
}

# Every declared service, one JSON object per line, before any liveness is
# asked. `services:` entries of the old name+url shape stay valid - they
# simply carry no cmd, and a service without a cmd is observe-only.
_svc_declared() { # <wsdir>
  [ -n "${1:-}" ] && [ -f "$1/workspace.yaml" ] || return 0
  _yqr -c --arg ws "$(ws_name "$1")" '.services // [] | .[] | {
      name: (.name // ""), url: (.url // ""), cmd: (.cmd // ""), cwd: (.cwd // ""),
      health: (.health // ""), health_auth: (.health_auth // ""),
      restart: (.restart // ""), env: (.env // {}),
      kind: "declared", workspace: $ws, ticket: ""
    }' "$1/workspace.yaml" 2>/dev/null || true
}

# THE ENUMERATOR, and the reason box services cost every consumer nothing.
# Workspace rows first, then the box's own: inside a workspace the workspace's
# services are the question being asked and the box's are context underneath.
_svc_all() { # [wsdir]
  _svc_declared "${1:-}"
  _svc_box
}

svc_entry() { # [wsdir] <name> -> the declaration, empty if unknown
  _svc_all "${1:-}" | jq -c --arg n "$2" 'select(.name == $n)' | head -1
}

# A secret in a rendered row is a secret on someone's screen and in whatever
# they pasted it into, so rows carry the KEYS of `env` and not the values that
# look like credentials. The name match is deliberately broad: a value wrongly
# masked costs nobody anything, a bearer printed once has to be rotated.
_SVC_MASK_ENV='with_entries(.value = (if (.key | test("TOKEN|SECRET|KEY|PASSWORD"; "i")) then "***" else .value end))'

# The full document: declaration joined to what is actually true right now.
svc_rows() { # [wsdir] -> JSON array
  local d="${1:-}" e name url cmd cwd health hauth port pid rss up state reach pane
  mem_tree_snapshot
  svc_proc_snapshot
  _svc_all "$d" | while IFS= read -r e; do
    [ -n "$e" ] || continue
    name="$(printf '%s' "$e" | jq -r '.name')"
    url="$(printf '%s' "$e" | jq -r '.url')"
    cmd="$(printf '%s' "$e" | jq -r '.cmd')"
    cwd="$(printf '%s' "$e" | jq -r '.cwd')"
    health="$(printf '%s' "$e" | jq -r '.health')"
    hauth="$(printf '%s' "$e" | jq -r '.health_auth // ""')"
    port="$(svc_port_of_url "$url")"
    state=down
    if svc_listening "$port"; then
      state=up
      [ -n "$health" ] && svc_health_ok "$port" "$health" "$hauth" && state=healthy
    fi
    pid=0; rss=0; up=0
    # A box service's cwd defaults to $HOME, and "the memory of the process
    # tree under this cwd" is then every process this user has: reporting the
    # whole box as one service's footprint is worse than reporting nothing.
    if [ "$state" != down ] && [ -n "$cwd" ] && [ "${cwd%/}" != "${HOME%/}" ]; then
      pid="$(svc_pid_of_dir "$cwd")"
      rss="$(mem_tree_rss_mb "$cwd")"
      up="$(svc_uptime_secs "$pid")"
    fi
    reach=""
    [ -n "$d" ] && reach="$(svc_reach "$d" "$port")"
    pane="$(printf '%s' "$e" | jq -r '.pane // ""')"
    [ -n "$pane" ] || pane="$(svc_pane "$d" "$name")"
    printf '%s' "$e" | jq -c \
      --argjson port "${port:-0}" --arg state "$state" --argjson pid "${pid:-0}" \
      --argjson rss "${rss:-0}" --argjson up "${up:-0}" --arg reach "$reach" --arg pane "$pane" \
      '. + {port: $port, state: $state, pid: $pid, rss_mb: $rss, uptime_secs: $up,
            reach: (if $reach == "" then .url else $reach end), pane: $pane,
            observe_only: ((.kind == "declared" or .kind == "box" or .kind == "host") and (.cmd == "")),
            env: ((.env // {}) | '"$_SVC_MASK_ENV"')}'
  done | jq -s '.'
  mem_tree_snapshot_clear
  svc_proc_snapshot_clear
}

# --- the pane a service runs in ---------------------------------------------
#
# A started service is a pane and nothing else: no pid file, no daemon, no
# state this plane has to reconcile with the kernel. `.cel/services.json` holds
# the pane id because that is the only handle herdr gives, and a service whose
# pane id is lost is a service nobody can stop.

svc_pane() { # [wsdir] <name>
  local f
  # The box's own state is asked first and by name, because a box service is
  # answerable from anywhere - including from outside every workspace, which
  # is where an operator stands when they ask about the gateway.
  f="$(svc_box_state_file "$2")"
  if [ -f "$f" ]; then jq -r '.pane // ""' "$f" 2>/dev/null || true; return 0; fi
  [ -n "${1:-}" ] || return 0
  f="$(svc_state_file "$1")"
  [ -f "$f" ] || return 0
  jq -r --arg n "$2" '.[$n].pane // ""' "$f" 2>/dev/null || true
}

# One file per box service under the box's own data directory: the pane herdr
# gave us, when it started, and the log to read. `pid` is a courtesy for
# whoever opens the file by hand and is 0 when nothing could be attributed -
# herdr exposes no pid for a pane, and inventing one would be a lie a later
# reader acts on.
_svc_box_record() { # <name> <pane>
  local f; f="$(svc_box_state_file "$1")"
  mkdir -p "$(dirname "$f")"; chmod 700 "$(dirname "$f")" 2>/dev/null || true
  jq -n --arg n "$1" --arg p "$2" --arg at "$(date -u +%FT%TZ)" \
    '{name: $n, pane: $p, pid: 0, started: $at, log: ("pane:" + $p)}' > "$f"
}

# A workspace's services.json is one document for all its services, so each
# read-modify-write holds a lock beside it and publishes through a private
# temp file: concurrent starts and stops of different services must not
# lose each other's records.
_svc_state_update() { # <wsdir> <jq args...>
  local f fd rc=0; f="$(svc_state_file "$1")"; shift
  mkdir -p "$(dirname "$f")"
  if have flock && exec {fd}>>"$f.lock"; then flock "$fd"; else fd=""; fi
  _svc_state_write "$f" "$@" || rc=$?
  [ -z "$fd" ] || exec {fd}>&-
  return "$rc"
}
_svc_state_write() { # <file> <jq args...>
  local f="$1" tmp; shift
  [ -f "$f" ] || printf '{}\n' > "$f"
  tmp="$(mktemp "$f.XXXXXX")" || return 1
  jq "$@" "$f" > "$tmp" && mv "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}

_svc_pane_record() { # <wsdir|box> <name> <pane>
  if [ "$1" = box ]; then _svc_box_record "$2" "$3"; return 0; fi
  _svc_state_update "$1" --arg n "$2" --arg p "$3" --arg at "$(date -u +%FT%TZ)" \
    '.[$n] = {pane: $p, started: $at}'
}

_svc_pane_forget() { # <wsdir|box> <name>
  if [ "$1" = box ]; then rm -f "$(svc_box_state_file "$2")"; return 0; fi
  [ -f "$(svc_state_file "$1")" ] || return 0
  _svc_state_update "$1" --arg n "$2" 'del(.[$n])'
}

# The workspace's own pane, so a service appears beside the workspace it
# belongs to rather than wherever the operator happened to be standing.
# Answers through globals, like _svc_box_home_pane: a refused `agent list` is
# herdr's own words in _SVC_WS_ERR, not a silent "no pane".
_SVC_WS_PANE=""
_SVC_WS_ERR=""
_svc_ws_pane() { # <wsdir> -> _SVC_WS_PANE, or "" and _SVC_WS_ERR
  local resp rc=0 errf
  _SVC_WS_PANE=""; _SVC_WS_ERR=""
  errf="$(mktemp)"
  resp="$("$_SERVICES_HERDR" agent list 2>"$errf")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    _SVC_WS_ERR="$(tr '\n' ' ' <"$errf")"
    [ -n "$_SVC_WS_ERR" ] || _SVC_WS_ERR="herdr agent list exited $rc"
  fi
  rm -f "$errf"
  _SVC_WS_PANE="$(printf '%s' "$resp" \
    | jq -r --arg d "$1" '[.result.agents[]? | select(.cwd == $d)][0].pane_id // empty' 2>/dev/null || true)"
}

# WHERE A BOX SERVICE LIVES. A service with no workspace has no pane to sit
# under, and herdr's `pane split` requires both a direction AND a target.
# `--current` is not the answer - the steward runs from a systemd timer where
# there is no current pane. Nor is a bare `tab create`: herdr puts that tab in
# whichever workspace is FOCUSED, where a `cel ws reset` of that product would
# kill the service. Box services get a dedicated herdr WORKSPACE labelled
# `cel services`, looked up by that label and created (unfocused) only when
# absent. No product lifecycle touches it.
_SVC_BOX_WS_LABEL="cel services"

# _svc_box_home_pane answers through globals rather than stdout: when it fails
# the caller wants herdr's own words, and a message printed from a command
# substitution is a message lost.
_SVC_TAB_PANE=""
_SVC_TAB_ERR=""

_svc_box_home_pane() { # <cwd> -> 0 and _SVC_TAB_PANE, or 1 and _SVC_TAB_ERR
  local cwd="$1" ws pane resp
  _SVC_TAB_PANE=""; _SVC_TAB_ERR=""
  if ! resp="$("$_SERVICES_HERDR" workspace list 2>&1)"; then
    _SVC_TAB_ERR="workspace list failed: $(printf '%s' "$resp" | tr '\n' ' ')"
    return 1
  fi
  ws="$(printf '%s' "$resp" | jq -r --arg l "$_SVC_BOX_WS_LABEL" \
    '[.result.workspaces[]? | select(.label == $l)][0].workspace_id // empty' 2>/dev/null || true)"
  if [ -n "$ws" ]; then
    # The last pane in the workspace: services stack down in the order they
    # were started, so the newest one is the one with room beneath it.
    if ! resp="$("$_SERVICES_HERDR" pane list --workspace "$ws" 2>&1)"; then
      _SVC_TAB_ERR="pane list --workspace $ws failed: $(printf '%s' "$resp" | tr '\n' ' ')"
      return 1
    fi
    pane="$(printf '%s' "$resp" | jq -r --arg w "$ws" \
      '[.result.panes[]? | select((.workspace_id // $w) == $w)] | last | .pane_id // empty' 2>/dev/null || true)"
    [ -n "$pane" ] && { _SVC_TAB_PANE="$pane"; return 0; }
    _SVC_TAB_ERR="workspace '$_SVC_BOX_WS_LABEL' ($ws) has no pane to split from"
    return 1
  fi
  resp="$("$_SERVICES_HERDR" workspace create --label "$_SVC_BOX_WS_LABEL" --cwd "$cwd" --no-focus 2>&1 || true)"
  pane="$(printf '%s' "$resp" | jq -r '.result.root_pane.pane_id // empty' 2>/dev/null || true)"
  if [ -z "$pane" ]; then
    _SVC_TAB_ERR="workspace create failed: $(printf '%s' "$resp" | tr '\n' ' ')"
    return 1
  fi
  _SVC_TAB_PANE="$pane"
}

# The lookup-then-create above is SERIALISED: two box starts at once (the
# steward and an operator) would both see no home and both create one. The
# lock is a flock on a file in the box state dir; without flock, unlocked.
_svc_box_home_locked() { # <cwd>
  local dir fd rc=0
  dir="$(svc_box_state_dir)"
  if ! have flock || ! mkdir -p "$dir" 2>/dev/null; then
    _svc_box_home_pane "$1"; return
  fi
  exec {fd}>"$dir/.home.lock" || { _svc_box_home_pane "$1"; return; }
  flock "$fd"
  _svc_box_home_pane "$1" || rc=$?
  exec {fd}>&-
  return "$rc"
}

svc_start() { # [wsdir] <name>
  local d="${1:-}" name="$2" e cmd cwd kind store
  e="$(svc_entry "$d" "$name")"
  [ -n "$e" ] || { c_err "no service '$name' in this workspace or in $(svc_box_dir)"; return 1; }
  kind="$(printf '%s' "$e" | jq -r '.kind')"
  [ "$kind" != host ] || kind=box
  store="$d"; [ "$kind" = box ] && store=box
  cmd="$(printf '%s' "$e" | jq -r '.cmd')"
  if [ -z "$cmd" ]; then
    c_warn "$name is observe-only: it declares a url and no cmd, so there is nothing here to start"
    return 0
  fi
  local existing; existing="$(svc_pane "$d" "$name")"
  [ -n "$existing" ] && { c_ok "$name is already running in $existing"; return 0; }
  cwd="$(printf '%s' "$e" | jq -r '.cwd')"
  [ -n "$cwd" ] || cwd="${d:-$HOME}"

  # The env map is SHELL-QUOTED before it joins the command line, exactly as
  # `try` does it: `herdr pane run` takes one command line, so an unquoted
  # value with a space in it becomes two words - the second read as a program
  # to run - and a `$`, backtick or `;` out of workspace.yaml would execute.
  local -a envs=(); local k v
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    if ! printf '%s' "$k" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*$'; then
      c_warn "$name: skipping env entry with an invalid variable name: $k"
      continue
    fi
    v="$(printf '%s' "$e" | jq -r --arg k "$k" '.env[$k] | tostring')"
    # A dynamic value (`$NAME` / `$(one command)`) passes through unquoted so
    # the pane expands it itself - how `cel gateway install` names a bearer
    # (`$(omp auth-broker token)`) without the definition ever holding one.
    if _svc_value_is_dynamic "$v"; then
      envs+=("$k=$v")
    else
      envs+=("$(printf '%s=%q' "$k" "$v")")
    fi
  done < <(printf '%s' "$e" | jq -r '.env // {} | keys[]' 2>/dev/null || true)

  # EVERY split names a direction and a target. A workspace service sits under
  # its workspace's pane; everything else goes to the box's `cel services` workspace.
  # A WORKSPACE service never falls back to the box home: a transient
  # `agent list` miss would start it in the wrong place, silently.
  local target=""
  if [ "$kind" != box ] && [ -n "$d" ]; then
    _svc_ws_pane "$d"
    target="$_SVC_WS_PANE"
    [ -n "$target" ] || [ -z "$_SVC_WS_ERR" ] || {
      c_err "$name: herdr agent list refused - herdr said: $_SVC_WS_ERR"
      return 1
    }
    [ -n "$target" ] || {
      c_err "$name: no herdr pane found for workspace $d - is its agent running? (not starting it in the box services home)"
      return 1
    }
  else
    _svc_box_home_locked "$cwd" || true
    target="$_SVC_TAB_PANE"
  fi
  [ -n "$target" ] || {
    c_err "$name: no pane to split from - herdr said: ${_SVC_TAB_ERR:-nothing at all}"
    return 1
  }
  local resp pane
  # stderr is CAPTURED, not discarded: herdr's refusal (often its usage line)
  # is the only diagnosis there is.
  resp="$("$_SERVICES_HERDR" pane split --pane "$target" --direction down \
    --cwd "$cwd" --no-focus 2>&1 || true)"
  pane="$(printf '%s' "$resp" | jq -r '.. | .pane_id? // empty' 2>/dev/null | head -1 || true)"
  [ -n "$pane" ] || {
    c_err "$name: herdr refused the pane split - herdr said: $(printf '%s' "$resp" | tr '\n' ' ')"
    return 1
  }
  local runline="$cmd"
  [ "${#envs[@]}" -eq 0 ] || runline="env ${envs[*]} $cmd"
  # A command that never reached the pane started nothing: no record, no
  # success, and the empty pane just split goes again.
  if ! "$_SERVICES_HERDR" pane run "$pane" "$runline" >/dev/null 2>&1; then
    "$_SERVICES_HERDR" pane close "$pane" >/dev/null 2>&1 \
      || c_warn "$name: could not close the empty pane $pane - close it by hand"
    c_err "$name: herdr could not run the command in $pane - not started"
    return 1
  fi
  _svc_pane_record "$store" "$name" "$pane" || {
    c_err "$name: started in $pane but its pane could not be recorded - stop it with: herdr pane close $pane"
    return 1
  }
  c_ok "$name started in $pane"
}

svc_stop() { # [wsdir] <name>
  local d="${1:-}" name="$2" pane e store
  pane="$(svc_pane "$d" "$name")"
  e="$(svc_entry "$d" "$name")"
  store="$d"
  case "$(printf '%s' "$e" | jq -r '.kind // ""' 2>/dev/null || true)" in box|host) store=box ;; esac
  if [ -z "$pane" ]; then
    pane="$(printf '%s' "$e" | jq -r '.pane // ""' 2>/dev/null || true)"
  fi
  [ -n "$pane" ] || { c_warn "$name is not running under a pane this plane started"; return 0; }
  # The pane id is the only handle there is: it is forgotten only once the
  # pane is closed, or herdr says the pane no longer exists.
  if ! "$_SERVICES_HERDR" pane close "$pane" >/dev/null 2>&1; then
    case "$("$_SERVICES_HERDR" pane get "$pane" 2>&1)" in
      *'"pane_not_found"'*) ;;
      *) c_err "$name: could not close pane $pane - it is still recorded; close it by hand or retry"
         return 1 ;;
    esac
  fi
  _svc_pane_forget "$store" "$name"
  c_ok "$name stopped ($pane)"
}

# OPEN IT. The `open_service` intent lands here:
# the reach URL is opened on the box AND printed, because the operator is
# usually on a laptop looking at this through herdr, where a printed URL is a
# clickable OSC 8 link and an xdg-open on this box is a window nobody sees.
svc_open() { # <wsdir> <name>
  local d="$1" name="$2" row
  row="$(svc_rows "$d" | jq -c --arg n "$name" '.[] | select(.name == $n)' | head -1)"
  [ -n "$row" ] || { c_err "no service '$name' in this workspace"; return 1; }
  local url; url="$(printf '%s' "$row" | jq -r '.reach // .url // ""')"
  [ -n "$url" ] || { c_err "$name has no URL to open"; return 1; }
  have xdg-open && ( xdg-open "$url" >/dev/null 2>&1 & ) || true
  printf '%s\n' "$url"
}

svc_restart() { # <wsdir> <name>
  # A stop that failed leaves the old pane running and recorded; starting
  # again would only report it as already running.
  local out
  out="$(svc_stop "$1" "$2" 2>&1)" || { printf '%s\n' "$out"; return 1; }
  svc_start "$1" "$2"
}

# The last sixty lines of the pane. A service that will not start says why in
# its own output, and making someone find the pane first is the reason nobody
# reads it.
svc_logs() { # <wsdir> <name> [lines]
  local d="$1" name="$2" lines="${3:-60}" pane
  pane="$(svc_pane "$d" "$name")"
  [ -n "$pane" ] || pane="$(svc_entry "$d" "$name" | jq -r '.pane // ""' 2>/dev/null || true)"
  # The warning rides STDERR: the steward's services step puts this output inside a
  # steward blocker, and a warning captured as a log line is a message that
  # quotes the plane to itself instead of quoting the service.
  [ -n "$pane" ] || { c_warn "$name has no pane on this box - nothing to read" >&2; return 0; }
  "$_SERVICES_HERDR" pane read "$pane" --source detection --lines "$lines" 2>/dev/null || true
}

# --- rendering ---------------------------------------------------------------

svc_uptime_human() { # <secs>
  local s="${1:-0}"
  [ "$s" -gt 0 ] 2>/dev/null || { printf -- '-'; return 0; }
  if [ "$s" -lt 3600 ]; then printf '%dm' "$((s / 60))"; else printf '%dh' "$((s / 3600))"; fi
}

svc_rows_text() { # <json array on stdin>
  local name state port rss up reach ticket dot
  while IFS=$'\t' read -r name state port rss up reach ticket; do
    [ -n "$name" ] || continue
    case "$state" in healthy|up) dot='●';; *) dot='○';; esac
    printf '  %s %-14s %-8s %-7s %-6s %-5s %s%s\n' \
      "$dot" "$name" "$state" ":$port" "$(mem_human "$rss")" \
      "$(svc_uptime_human "$up")" "$reach" "${ticket:+   ($ticket)}"
  done < <(jq -r '.[] | [.name, .state, .port, .rss_mb, .uptime_secs, .reach, .ticket] | @tsv')
}

cmd_services() { # [start|stop|restart|logs|open <name>] [--workspace w] [--json]
  have jq || die "cel services: jq is not on PATH"
  local verb="" name="" workspace="" json=0
  case "${1:-}" in
    start|stop|restart|logs|open) verb="$1"; shift; name="${1:-}"; [ -n "$name" ] || die "cel services $verb: which service?"; shift || true ;;
  esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) workspace="$2"; shift 2 ;;
      --json)      json=1; shift ;;
      *) die "cel services: unknown argument '$1' (want --workspace, --json)" ;;
    esac
  done
  local wsdir=""
  if [ -n "$workspace" ]; then
    wsdir="$(registry_require "$workspace")" || exit 1
  else
    # Outside a workspace is not an error: from ~ the box's own services -
    # the gateway, the broker - are all there is to look at.
    wsdir="$(ws_current || true)"
  fi
  if [ -z "$wsdir" ] && [ -z "$(_svc_box)" ]; then
    die_err "cel services: not inside a workspace and no box services in $(svc_box_dir) (cd into one, or pass --workspace <name>)"
  fi

  case "$verb" in
    start)   svc_start   "$wsdir" "$name"; return $? ;;
    stop)    svc_stop    "$wsdir" "$name"; return $? ;;
    restart) svc_restart "$wsdir" "$name"; return $? ;;
    logs)    svc_logs    "$wsdir" "$name"; return $? ;;
    open)    svc_open    "$wsdir" "$name"; return $? ;;
  esac

  local rows; rows="$(svc_rows "$wsdir")"
  if [ "$json" -eq 1 ]; then printf '%s\n' "$rows"; return 0; fi
  local n; n="$(printf '%s' "$rows" | jq 'length')"
  if [ "${n:-0}" -eq 0 ]; then
    c_warn "no services declared in $(ws_name "$wsdir")"
    return 0
  fi
  # Two blocks, because they answer two different questions: what this
  # workspace runs, and what this box runs on everyone's behalf.
  local wsrows boxrows
  wsrows="$(printf '%s' "$rows" | jq -c '[.[] | select(.workspace != "box" and .workspace != "host")]')"
  boxrows="$(printf '%s' "$rows" | jq -c '[.[] | select(.workspace == "box" or .workspace == "host")]')"
  if [ "$(printf '%s' "$wsrows" | jq 'length')" -gt 0 ]; then
    c_hd "services - $(ws_name "$wsdir")"
    printf '%s' "$wsrows" | svc_rows_text
  fi
  if [ "$(printf '%s' "$boxrows" | jq 'length')" -gt 0 ]; then
    c_hd "services - box"
    printf '%s' "$boxrows" | svc_rows_text
  fi
}
