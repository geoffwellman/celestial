# shellcheck shell=bash
# cel dash - THE dashboard: one server for the whole box. Gathers
# the static config of every registered workspace (name, repos, services) here
# with the same yq the rest of the plane uses, then hands it to the
# zero-dependency node server as JSON; the server reads live state (herdr, gh)
# itself. Defaults to the tailnet IP - waited for, bounded, while tailscaled
# is still coming up after a boot - else loopback; --host (or the box
# config's dash.host) pins another listener for the private control plane.
[ -n "${_CEL_DASH:-}" ] && return 0
_CEL_DASH=1
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"

# The one port: `dash: port:` in the box config, else 7770. A per-workspace
# `dash.port` in workspace.yaml is named by doctor, never obeyed.
dash_port() {
  local p
  p="$(cel_config_get dash port)"
  [[ "$p" =~ ^[0-9]+$ ]] || p=""
  printf '%s' "${p:-7770}"
}

# Doctor's one warning for workspaces whose workspace.yaml still sets
# `dash.port` - harmless, but it reads as if it still did something.
dash_workspace_port_warning() {
  local ws d p names=""
  for ws in $(registry_names); do
    d="$(registry_path "$ws")" || continue
    [ -n "$d" ] && [ -f "$d/workspace.yaml" ] || continue
    p="$(_wsy "$d" '.dash.port')"
    if [ -n "$p" ] && [ "$p" != null ]; then names+="${names:+, }$ws"; fi
  done
  if [ -n "$names" ]; then
    printf '  dashboard: dash.port in workspace.yaml is ignored since CEL-123 (%s) - remove it; the box config dash.port is the one port\n' "$names"
  fi
  return 0
}

# Where the dashboard answers now: the pinned host (box config dash.host),
# else the tailnet address, else loopback.
dash_host() {
  local h
  h="$(cel_config_get dash host)"
  [ -n "$h" ] || h="$(tailnet_ip)"
  printf '%s' "${h:-127.0.0.1}"
}

_dash_ws_config() { # <wsdir> -> one workspace's JSON
  yq -c --arg wsdir "$1" '{
    name: .name,
    wsdir: $wsdir,
    # slug: git@host:owner/name.git or https://host/owner/name -> owner/name
    repos: [(.repos // [])[] | select((has("read_only") and .read_only != false) | not) | {name: .name,
      slug: ((.url // "") | sub("^git@[^:]+:"; "") | sub("^https?://[^/]+/"; "") | sub("\\.git$"; ""))}],
    services: (.services // []),
    linearTeams: ([(.repos // [])[].linear_team // empty] | unique),
    # the state that means "build this", so the board can say so instead of
    # naming a state this team may not even have
    triggerState: (.tickets.trigger_state // "")
  }' "$1/workspace.yaml"
}

_dash_config() { # <port> <host> -> JSON on stdout
  local port="$1" host="$2" ws d build commit list=""
  build="v$(tr -d '[:space:]' < "$CEL_ROOT/VERSION" 2>/dev/null || printf '?') $(git -C "$CEL_ROOT" rev-parse --short HEAD 2>/dev/null || printf 'nogit')"
  commit="$(git -C "$CEL_ROOT" rev-parse HEAD 2>/dev/null || true)"
  for ws in $(registry_names); do
    d="$(registry_path "$ws")" || continue
    [ -n "$d" ] && [ -f "$d/workspace.yaml" ] || continue
    list+="$(_dash_ws_config "$d")"$'\n'
  done
  printf '%s' "$list" | jq -sc --argjson port "$port" --arg host "$host" --arg build "$build" --arg commit "$commit" '{
      # the first workspace is the default wherever a page shows one
      name: (.[0].name // ""), wsdir: (.[0].wsdir // ""), repos: (.[0].repos // []),
      port: $port, host: $host, build: $build, commit: $commit,
      workspaces: .
    }'
}

# The dashboard is a box service like the pages servers: nothing owns its
# pane, so `--ensure` starts it only when its port is not already answering,
# and the steward calls it every tick so a dead dashboard comes back.
_dash_log_dir() { printf '%s' "${CEL_DASH_LOG_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/logs}"; }
# Its record that it is waiting for the tailnet address (tailnet_wait), one
# per port, beside its log.
_dash_wait_file() { printf '%s/dash-%s.waiting' "$(_dash_log_dir)" "$1"; }

# Is anything listening on host:port? A bash /dev/tcp connect, so a server
# mid-shutdown that still holds the port but no longer answers http counts.
# A connect that HANGS (a full backlog nobody accepts) is held too: only a
# refused connection means free.
_dash_port_free() { # <host> <port> -> 0 when nothing accepts a connection
  local rc=0
  timeout 2 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null || rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]
}

# Does a dashboard answer on host:port? /api/session is a constant answer, not
# the heavy state feed, and 10 s is a busy box, not a dead one: a short probe
# under load reports a running dashboard DOWN and --ensure starts a second one.
_dash_answers() { # <host> <port>
  curl -sf -m "${CEL_DASH_PROBE_S:-10}" -o /dev/null "http://$1:$2/api/session"
}

# WHICH COMMIT A DASHBOARD SERVES: its /api/version, or - from a server older
# than that endpoint - the build line its page carries (<meta name="cel-build">,
# whose last word is a short sha). Empty when it says neither.
dash_served_commit() { # <host> <port>
  local v=""
  v="$(curl -sf -m "${CEL_DASH_PROBE_S:-10}" "http://$1:$2/api/version" 2>/dev/null | jq -r '.commit // empty' 2>/dev/null)" || v=""
  if [ -z "$v" ]; then
    v="$(curl -sf -m "${CEL_DASH_PROBE_S:-10}" "http://$1:$2/" 2>/dev/null \
      | sed -n 's/.*<meta name="cel-build" content="[^"]* \([0-9a-f]\{7,40\}\)".*/\1/p' | head -n1)" || v=""
  fi
  printf '%s' "$v"
}

# The commit the box's dashboard must serve: the installed plane's. The unit
# runs the installed cel (lib/common.sh), whichever checkout restarted it.
# Empty when the installed plane cannot be told.
_dash_want_commit() {
  local r
  r="$(cel_installed_root 2>/dev/null)" || return 0
  git -C "$r" rev-parse HEAD 2>/dev/null || true
}

_dash_same_commit() { # <served: full or short sha> <want: full sha>
  [ "${#1}" -ge 7 ] && [ "${2#"$1"}" != "$2" ]
}

# Wait (bounded, CEL_DASH_PORT_WAIT_S, default 15 s) for the port to come
# free. A restart that starts the new server while the old one still holds it
# dies with EADDRINUSE and nothing retries.
_dash_wait_port_free() { # <host> <port>
  local host="$1" port="$2" bound="${CEL_DASH_PORT_WAIT_S:-15}" t0=$SECONDS
  while ! _dash_port_free "$host" "$port"; do
    [ $((SECONDS - t0)) -lt "$bound" ] || return 1
    sleep 0.25
  done
  return 0
}

# THE DASHBOARD IS A SYSTEMD USER SERVICE. setsid leaves the session but NOT
# the cgroup: forked from the steward's oneshot unit (or any systemd-run
# context), the dashboard is killed when the tick finishes. An installed unit
# has its own cgroup, restarts on failure, and carries a fixed PATH (without
# it node is not found under systemd and it exits 1 silently).
# overridable only so an on-box check can run beside the live unit
DASH_UNIT="${CEL_DASH_UNIT:-cel-dash}"
_dash_unit_dir() { printf '%s' "${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}"; }

# Is there a user manager to hand the dashboard to? Under the suite only a
# fixture unit dir (with a stub systemctl) counts - never the live manager.
_dash_have_unit() {
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_SYSTEMD_DIR:-}" ]; then return 1; fi
  have systemctl || return 1
  systemctl --user show-environment >/dev/null 2>&1
}

# PATH is FIXED, like the steward unit's, never the caller's: the steward and
# a shell carry different PATHs, and baking in whichever ran last would make
# the file differ every tick and the unit rewrite (and restart) every time.
# A host is baked in only when one is pinned: the tailnet address is chosen
# by the server as it starts (tailnet_bind_host), so a boot that has none yet
# waits for it rather than crash-looping on an address that is not there.
dash_unit_text() { # <port> <pinned host, or empty> <workdir> <log>
  printf '%s' "[Unit]
Description=celestial dashboard (one for the box)
After=network-online.target

[Service]
Type=simple
WorkingDirectory=$3
Environment=\"PATH=$HOME/.local/share/mise/shims:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin\"
ExecStart=$CEL_ROOT/bin/cel dash --port $1${2:+ --host $2}
Restart=on-failure
RestartSec=3
StandardOutput=append:$4
StandardError=append:$4

[Install]
WantedBy=default.target
"
}

# Write the unit (only when it changed) and reload the manager. Port and host
# are baked into ExecStart, so a changed `dash.port` rewrites it. Sets
# _DASH_UNIT_CHANGED=1 when it wrote, so ensure restarts a running unit -
# `start` on an active unit is a no-op and would keep the old port. Only the
# installed plane writes it (lib/common.sh): from any other checkout a
# changed unit is left as it is, said, and this fails.
_DASH_UNIT_CHANGED=0
_dash_unit_install() { # <port> <pinned host, or empty> <log>
  local dir f wd new
  dir="$(_dash_unit_dir)"; f="$dir/$DASH_UNIT.service"
  wd="$(registry_path "$(registry_names | head -n1)" 2>/dev/null || true)"
  [ -n "$wd" ] && [ -d "$wd" ] || wd="$HOME"
  new="$(dash_unit_text "$1" "$2" "$wd" "$3")"
  if [ ! -f "$f" ] || [ "$(cat "$f")" != "$new" ]; then
    if ! cel_box_units_writable; then
      c_warn "dash: $(cel_box_units_refusal "$DASH_UNIT.service")"
      return 1
    fi
    mkdir -p "$dir"
    printf '%s\n' "$new" >"$f"
    _DASH_UNIT_CHANGED=1
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
  cel_unit_enable "$DASH_UNIT.service" "$_DASH_UNIT_CHANGED"
}

# _DASH_WAITING=1 when ensure found (or started) a dashboard that waits for
# the tailnet address and answers nowhere yet.
_DASH_WAITING=0
# THE DASHBOARD IS NOT RESTARTED WHILE A GATEWAY POOLS APPLY RUNS (b334). The apply is the dashboard's own child in the owner's session: a
# restart of the unit ends it, and an apply cut off leaves some accounts moved and others not. So cel's own restarts wait while the pools'
# lock is held (an apply, or an undo of one). A restart that waited leaves a pending flag, and the next tick does it.
_DASH_APPLY_WORDS='an apply (or an undo) of the gateway pools is running - the dashboard is left as it is until it has ended'
_dash_pending_file() { printf '%s/restart-pending' "$(_dash_log_dir)"; }
_dash_pools_running() {
  declare -F gateway_pools_locked >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  gateway_pools_locked
}
_dash_hold_for_pools() { # <unit restart? 1|0>: says it, and keeps a unit restart for the next tick
  c_warn "dash: $_DASH_APPLY_WORDS"
  if [ "$1" -eq 1 ]; then mkdir -p "$(_dash_log_dir)"; : >"$(_dash_pending_file)"; fi
  return 0
}
_dash_ensure() { # <port> [pinned host] - none: the tailnet address, else loopback
  local port="$1" pin="${2:-}" host log unit=0 moved="" wait="" wpid
  host="${pin:-$(dash_host)}"
  log="$(_dash_log_dir)/dash.log"
  [ -n "$pin" ] || wait="$(_dash_wait_file "$port")"
  mkdir -p "$(_dash_log_dir)"
  _dash_have_unit && unit=1
  _DASH_UNIT_CHANGED=0; _DASH_WAITING=0
  # a refused write starts the box's own unit as it is, when there is one
  if [ "$unit" -eq 1 ] && ! _dash_unit_install "$port" "$pin" "$log"; then
    [ -f "$(_dash_unit_dir)/$DASH_UNIT.service" ] || unit=0
  fi
  # a restart that a lock held back is still owed (the unit install above resets the flag)
  if [ -f "$(_dash_pending_file)" ]; then _DASH_UNIT_CHANGED=1; fi
  if [ "$_DASH_UNIT_CHANGED" -eq 1 ] \
    && [ "$(systemctl --user is-active "$DASH_UNIT.service" 2>/dev/null || true)" = active ]; then
    if _dash_pools_running; then _dash_hold_for_pools 1; return 0; fi
    systemctl --user stop "$DASH_UNIT.service" >/dev/null 2>&1 || true
    if ! _dash_wait_port_free "$host" "$port"; then
      c_err "dash: port $port still in use after ${CEL_DASH_PORT_WAIT_S:-15}s - not restarting $DASH_UNIT.service"
      return 1
    fi
    systemctl --user restart "$DASH_UNIT.service" >/dev/null 2>&1 \
      || { c_err "dash: systemctl --user restart $DASH_UNIT.service failed - see $log"; return 1; }
    rm -f "$(_dash_pending_file)"
    local j; for j in $(seq 1 20); do
      sleep 0.5
      _dash_answers "$host" "$port" \
        && { c_ok "dash restarted on $port as $DASH_UNIT.service (unit changed)"; return 0; }
      if [ -n "$wait" ] && wpid="$(tailnet_waiter "$wait")"; then
        c_ok "dash restarted as $DASH_UNIT.service (unit changed, pid $wpid), waiting for the tailnet address before it listens on $port"
        _DASH_WAITING=1; return 0
      fi
    done
    c_err "dash did not come up on $port after the unit changed - see $log"
    return 1
  fi
  if _dash_answers "$host" "$port"; then
    c_ok "dash already serving on $port"
    return 0
  fi
  # WAITING FOR THE TAILNET ADDRESS: a dashboard started before tailscaled
  # had one (a boot) waits for it and answers nowhere meanwhile. That is not
  # down, and a second one beside it would race it for the port.
  if [ -n "$wait" ] && wpid="$(tailnet_waiter "$wait")"; then
    c_ok "dash: waiting for the tailnet address before it listens on $port (pid $wpid) - not starting a second one"
    _DASH_WAITING=1; return 0
  fi
  # ON LOOPBACK WHILE THE TAILNET ADDRESS IS THERE: a dashboard that started
  # before tailscaled had an address (a boot) settled on 127.0.0.1, where no
  # other device reaches it. It is stopped and started again below, on the
  # address it would have chosen had there been one.
  if [ -z "$pin" ] && [ "$host" != 127.0.0.1 ] && _dash_answers 127.0.0.1 "$port"; then
    if _dash_pools_running; then _dash_hold_for_pools 0; return 0; fi
    c_warn "dash: serving on 127.0.0.1:$port only - moving it to the tailnet address $host"
    [ "$unit" -eq 0 ] || systemctl --user stop "$DASH_UNIT.service" >/dev/null 2>&1 || true
    _dash_stop "$port" >/dev/null || { c_err "dash: the dashboard on 127.0.0.1:$port would not stop - not moving it"; return 1; }
    moved=" on the tailnet address $host"
  fi
  if ! _dash_wait_port_free "$host" "$port"; then
    c_err "dash: port $port still in use after ${CEL_DASH_PORT_WAIT_S:-15}s and not answering as a dashboard - not starting (what holds it: ss -ltnp | grep :$port)"
    return 1
  fi
  local pid="" i
  if [ "$unit" -eq 1 ]; then
    systemctl --user start "$DASH_UNIT.service" >/dev/null 2>&1 \
      || { c_err "dash: systemctl --user start $DASH_UNIT.service failed - see $log and journalctl --user -u $DASH_UNIT"; return 1; }
  else
    # No user manager (a container, a plain laptop session): fork instead,
    # choosing its own address as the unit's server does.
    local -a at=()
    [ -z "$pin" ] || at=(--host "$pin")
    setsid nohup "$CEL_ROOT/bin/cel" dash --port "$port" ${at[@]+"${at[@]}"} \
      >>"$log" 2>&1 &
    pid=$!
  fi
  # a fresh start is the restart a lock held back: it runs the new code, so the next tick must not start the dashboard again
  rm -f "$(_dash_pending_file)"
  for i in $(seq 1 20); do
    sleep 0.5
    _dash_answers "$host" "$port" \
      && { c_ok "dash started on $port$moved$([ "$unit" -eq 1 ] && printf ' as %s.service' "$DASH_UNIT") (log: $log)"; return 0; }
    if [ -n "$wait" ] && wpid="$(tailnet_waiter "$wait")"; then
      c_ok "dash started$([ "$unit" -eq 1 ] && printf ' as %s.service' "$DASH_UNIT") (pid $wpid), waiting for the tailnet address before it listens on $port (log: $log)"
      _DASH_WAITING=1; return 0
    fi
    [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null || break
  done
  c_err "dash did not come up on $port - see $log"
  return 1
}

# `--ensure` leaves a running server alone, which is exactly wrong after an
# update: the old code keeps serving until someone notices. `--restart` stops
# the dashboard - matched by the server.mjs path plus a port in its own
# CEL_DASH_CONFIG, never by a bare pkill that would also take a worktree's
# test server down - and then ensures as usual.
_dash_stop() { # <port>...
  local port pid env pids=""
  for pid in $(pgrep -f 'tools/dash/server\.mjs' 2>/dev/null); do
    env="$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | grep -E '^(CEL_DASH_CONFIG|CEL_TESTING)=' || true)"
    # A TEST NEVER STOPS A SERVER IT DID NOT START: under the suite only a
    # server whose environ carries CEL_TESTING counts, so a test can never
    # match the box's live dashboard.
    if [ -n "${CEL_TESTING:-}" ]; then
      case "$env" in *CEL_TESTING=*) ;; *) continue ;; esac
    fi
    for port in "$@"; do
      case "$env" in *'"port":'"$port"[,}]*)
        kill "$pid" 2>/dev/null && { c_ok "stopped dash on $port (pid $pid)"; pids+=" $pid"; }
        break ;;
      esac
    done
  done
  # and one still waiting for the tailnet address, which is no node server
  # yet (under the suite, only one the suite started)
  for port in "$@"; do
    pid="$(tailnet_waiter "$(_dash_wait_file "$port")")" || continue
    if [ -n "${CEL_TESTING:-}" ]; then
      tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | grep -q '^CEL_TESTING=' || continue
    fi
    kill "$pid" 2>/dev/null && { c_ok "stopped dash waiting for the tailnet address on $port (pid $pid)"; pids+=" $pid"; }
  done
  # and wait for them to be gone (bounded): a killed node can hold its
  # listener for a moment, and the next start would hit EADDRINUSE
  # A server that outlives TERM past the bound is KILLed: otherwise ensure
  # would find the OLD one still answering and call the restart a success.
  local t0=$SECONDS left=0
  for pid in $pids; do
    while kill -0 "$pid" 2>/dev/null && [ $((SECONDS - t0)) -lt "${CEL_DASH_PORT_WAIT_S:-15}" ]; do sleep 0.2; done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null; sleep 0.3
      kill -0 "$pid" 2>/dev/null && { c_err "dash (pid $pid) survived SIGKILL"; left=1; }
    fi
  done
  return "$left"
}

# A restart is done when the dashboard serves the installed commit, not when
# its port answers: a server that answers on the old code is the failure
# this exists to catch (an update left it on 685e4ed for a day).
_dash_restart() { # <port> [pinned host]
  # refused while an apply or an undo of the gateway pools runs (cel update says so and leaves the dashboard as it is)
  if _dash_pools_running; then
    mkdir -p "$(_dash_log_dir)"; : >"$(_dash_pending_file)"
    c_err "dash: $_DASH_APPLY_WORDS"
    return 1
  fi
  # this restart is the one the pending tick would have done: it is not owed twice
  rm -f "$(_dash_pending_file)"
  # The unit first (a stop is the switch from a transient or forked server to
  # the installed one), then anything forked outside it; the port-free wait
  # in ensure still covers a listener that lingers.
  if _dash_have_unit; then
    systemctl --user stop "$DASH_UNIT.service" >/dev/null 2>&1 || true
  fi
  _dash_stop "$1" || { c_err "dash: the old server would not stop - not restarting"; return 1; }
  _dash_ensure "$1" "${2:-}" || return 1
  # a dashboard waiting for the tailnet address serves nothing to ask yet; it
  # was started just now, from the installed plane
  [ "$_DASH_WAITING" = 0 ] || return 0
  local want served host="${2:-$(dash_host)}"
  want="$(_dash_want_commit)"
  [ -n "$want" ] || return 0
  served="$(dash_served_commit "$host" "$1")"
  if _dash_same_commit "$served" "$want"; then
    c_ok "dash serves the installed commit ${want:0:12}"
    return 0
  fi
  served="${served:0:12}"
  c_err "dash: restarted, but it serves ${served:-a build that does not name its commit} - the installed plane is ${want:0:12}"
  return 1
}

cmd_dash() { # [--port n] [--host h] [--ensure] [--restart]
  local port="" host="" ensure=0 restart=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --port)      port="$2"; shift 2 ;;
      --host)      host="$2"; shift 2 ;;
      --ensure)    ensure=1; shift ;;
      --restart)   restart=1; shift ;;
      --workspace) die "cel dash: there is one dashboard for the box now - drop --workspace (the page's workspace filter picks one)" ;;
      *) die "cel dash: unknown argument '$1' (want --port, --host, --ensure, --restart)" ;;
    esac
  done
  have node || die "cel dash: node is not on PATH"
  have yq   || die "cel dash: yq is not on PATH"
  [ -n "$port" ] || port="$(dash_port)"
  # pinned: --host, else the box config's dash.host; empty: the tailnet address
  [ -n "$host" ] || host="$(cel_config_get dash host)"
  [ "$restart" -eq 1 ] && { _dash_restart "$port" "$host"; return $?; }
  [ "$ensure" -eq 1 ] && { _dash_ensure "$port" "$host"; return $?; }
  [ -n "$host" ] || host="$(tailnet_bind_host "cel dash" "$(_dash_wait_file "$port")")"

  # The dashboard runs with the workspaces' env, exactly like a pane started
  # inside one - that is how LINEAR_API_KEY (env.local) reaches the server
  # without the key ever being written into config or a repo. Loaded last to
  # first, so where two workspaces set the same name the first one wins.
  local ws d wsdirs=()
  for ws in $(registry_names); do
    d="$(registry_path "$ws")" || continue
    [ -n "$d" ] && wsdirs=("$d" "${wsdirs[@]}")
  done
  for d in "${wsdirs[@]}"; do
    # shellcheck disable=SC1090
    eval "$(ws_env_exports "$d" 2>/dev/null)" || true
  done
  # CEL_DASH_TRUSTED_ORIGINS admits exact additional http(s) origins.
  # Mutations require X-Cel-CSRF from GET /api/session. Automation may instead
  # supply CEL_DASH_CSRF_TOKEN before startup; never put it in workspace.yaml.
  CEL_DASH_CONFIG="$(_dash_config "$port" "$host")" \
  CEL_EFFECTS_DIR="${CEL_EFFECTS_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/vendor/canvasui}" \
  CEL_INBOX_DIR="$(printf '%s' "${CEL_INBOX_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox}")" \
    exec node "$CEL_ROOT/tools/dash/server.mjs"
}

# THE DOCTOR'S LINE: one dashboard, where it is, and whether it answers. More
# than one dash server running is named too - the extras are leftovers.
dash_doctor_line() {
  local port host n want served
  port="$(dash_port)"; host="$(dash_host)"
  if _dash_answers "$host" "$port"; then
    printf '  dashboard: one for the box, http://%s:%s - up\n' "$host" "$port"
    # Up on the code the box no longer has: the page and its server drift
    # apart, and a screen whose feed changed shape shows nothing. Found on
    # the installed commit, the notice an update left root about it
    # (lib/update.sh _update_dash_restart) is taken down.
    want="$(_dash_want_commit)"
    if [ -n "$want" ]; then
      served="$(dash_served_commit "$host" "$port")"
      if _dash_same_commit "$served" "$want"; then
        declare -F _steward_timer_resolve >/dev/null || . "${BASH_SOURCE[0]%/*}/steward_timer.sh"
        _steward_timer_resolve dash-not-current "the dashboard serves the installed commit ${want:0:12}"
      else
        served="${served:0:12}"
        c_warn "dashboard: serving ${served:-a build that does not name its commit}, the installed plane is ${want:0:12} - restart it: cel dash --restart"
      fi
    fi
  else
    printf '  dashboard: one for the box, http://%s:%s - DOWN (cel dash --ensure)\n' "$host" "$port"
  fi
  if _dash_have_unit; then
    local act en
    act="$(systemctl --user is-active "$DASH_UNIT.service" 2>/dev/null || true)"
    en="$(systemctl --user is-enabled "$DASH_UNIT.service" 2>/dev/null || true)"
    printf '  %s.service: %s, %s%s\n' "$DASH_UNIT" "${act:-unknown}" "${en:-not installed}" \
      "$([ "$act" = active ] || printf ' (cel dash --ensure)')"
  fi
  n="$(pgrep -u "$(id -u)" -f "$CEL_ROOT/tools/dash/server\\.mjs" 2>/dev/null | grep -c . || true)"
  if [ "${n:-0}" -gt 1 ]; then
    printf '  %s dashboard servers running, want one - cel dash --restart stops the old per-workspace ones\n' "$n"
  fi
  dash_workspace_port_warning
  return 0
}
