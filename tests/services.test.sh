# shellcheck shell=bash
# `cel services` - one model for everything this box is running on a port:
# the services a workspace declares and the box's own services.d entries.
#
# Nothing here touches the live box. herdr is a stub on a prepended PATH that
# logs its argv, the "service" is a python http server on a free port in a
# fixture directory, and the registry points at a temporary workspace.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/services.sh"
source "$CEL_ROOT/lib/serve.sh"   # serve_adopt_json: what the unledgered-servers report lists
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/ports.sh"
rt_fixture_install  # the steward's service blockers go through `cel inbox` (Rust)

CEL="$CEL_ROOT/bin/cel"

# the stand-in service: <cwd> (or [dir]) served on a port of its own; sets
# SVC_PID and SVC_PORT
_svc_serve() { # <cwd> [dir]
  rm -f "$T/svc.port"
  ( cd "$1" && exec python3 "$CEL_ROOT/tests/lib/http-serve.py" "$T/svc.port" "${2:-$1}" ) &
  SVC_PID=$!
  SVC_PORT="$(port_wait "$T/svc.port" "$SVC_PID")"
}

_svc_setup() { # [service-yaml]
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/alpha/.cel" "$T/alpha/run"
  export CEL_REGISTRY="$T/registry.yaml"
  export CEL_SERVICES_HERDR="$T/bin/herdr"
  export PATH="$T/bin:$PATH"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$CEL_REGISTRY"
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/calls"
case "\$1 \$2" in
  'pane split') printf '{"result":{"pane_id":"w1:p9"}}' ;;
  # A service with no workspace pane is split from the box's own services
  # tab, so the stub has to be able to hand one back (CEL-62).
  'workspace list') printf '{"result":{"workspaces":[]}}' ;;
  'workspace create') printf '{"result":{"root_pane":{"pane_id":"w1:p1"}}}' ;;
  'agent list') printf '{"result":{"agents":[{"cwd":"%s/alpha","pane_id":"w1:p1"}]}}' "$T" ;;
  'pane read')  printf 'last line of the pane\n' ;;
  *) printf '{}' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  : > "$T/calls"
}

_svc_teardown() {
  [ -n "${SVC_PID:-}" ] && kill "$SVC_PID" 2>/dev/null
  rm -rf "$T"
}

# Force the first matching process to precede more data than a pipe holds.
# Under pipefail a writer cut off by the first match appended a second PID, 0.
test_services_json_pid_from_a_large_snapshot_is_one_number() {
  local SVC_PROCS pid
  SVC_PROCS="$(awk 'BEGIN {print "123\t/tmp/service"; for(i=0;i<100000;i++) print "456\t/tmp/other/processes"}')"
  pid="$(set -o pipefail; svc_pid_of_dir /tmp)" || return 1
  assert_eq "$pid" 123
}

# A declared service whose port is answering reads `up`, and `healthy` when
# its `health:` path answers 200. The port, the pid and the memory of the
# process tree in its cwd all come back in one document.
test_services_json_reports_state_port_and_memory() {
  _svc_setup
  _svc_serve "$T/alpha/run" || { _svc_teardown; return 1; }
  local port="$SVC_PORT"
  cat >"$T/alpha/workspace.yaml" <<EOF
name: alpha
services:
  - name: builder
    url: http://127.0.0.1:$port
    cmd: python3 -m http.server $port
    cwd: $T/alpha/run
    health: /
EOF
  local out; out="$("$CEL" services --workspace alpha --json)"
  assert_eq "$(printf '%s' "$out" | jq -r '.[0].name')" builder
  assert_eq "$(printf '%s' "$out" | jq -r '.[0].state')" healthy
  assert_eq "$(printf '%s' "$out" | jq -r '.[0].port')" "$port"
  assert_eq "$(printf '%s' "$out" | jq -r '.[0].pid > 0')" true
  assert_eq "$(printf '%s' "$out" | jq -r '.[0].rss_mb > 0')" true
  # and the human rows say the same thing
  assert_contains "$("$CEL" services --workspace alpha)" "builder"
  _svc_teardown
}

# Nothing is listening: the row is `down` rather than absent, because a
# service you declared and did not start is exactly what you want to see.
test_services_declared_but_dead_is_down() {
  _svc_setup
  # a port nothing may answer on, held for this test: reserved
  local port; port_reserve port || { _svc_teardown; return 1; }
  printf 'name: alpha\nservices:\n  - {name: builder, url: "http://127.0.0.1:%s"}\n' "$port" \
    > "$T/alpha/workspace.yaml"
  local out; out="$("$CEL" services --workspace alpha --json)"
  assert_eq "$(printf '%s' "$out" | jq -r '.[0].state')" down
  _svc_teardown
}

# `start` runs the declared cmd in a pane and remembers it; `stop` closes that
# pane. The pane id is the only handle there is - herdr exposes no pid - so
# losing it means a service nobody can stop.
test_services_start_records_a_pane_and_stop_closes_it() {
  _svc_setup
  printf 'name: alpha\nservices:\n  - {name: builder, url: "http://127.0.0.1:4322", cmd: "python3 -m http.server 4322", cwd: "%s/alpha/run", env: {MODE: "dev x"}}\n' "$T" \
    > "$T/alpha/workspace.yaml"
  "$CEL" services start builder --workspace alpha
  assert_eq "$(jq -r '.builder.pane' "$T/alpha/.cel/services.json")" "w1:p9"
  assert_contains "$(cat "$T/calls")" "pane split"
  assert_contains "$(cat "$T/calls")" "pane run"
  # the env value has a space in it and must reach the pane as ONE variable
  assert_contains "$(cat "$T/calls")" "MODE=dev\\ x"
  assert_contains "$("$CEL" services logs builder --workspace alpha)" "last line of the pane"
  "$CEL" services stop builder --workspace alpha
  assert_contains "$(cat "$T/calls")" "pane close w1:p9"
  assert_eq "$(jq -r '.builder // "gone"' "$T/alpha/.cel/services.json")" gone
  _svc_teardown
}

# A herdr whose pane split works but whose `pane run`, `pane close` and
# `pane get` answer as SVC_RUN / SVC_CLOSE / SVC_GET say (ok, fail, gone).
_svc_failing_herdr() {
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/calls"
case "\$1 \$2" in
  'pane split') printf '{"result":{"pane_id":"w1:p9"}}' ;;
  'agent list') printf '{"result":{"agents":[{"cwd":"%s/alpha","pane_id":"w1:p1"}]}}' "$T" ;;
  'pane run')   [ "\${SVC_RUN:-ok}" = ok ] || { echo 'run refused' >&2; exit 1; } ;;
  'pane close') [ "\${SVC_CLOSE:-ok}" = ok ] || { echo 'close refused' >&2; exit 1; } ;;
  'pane get')
    if [ "\${SVC_GET:-ok}" = gone ]; then
      printf '{"error":{"code":"pane_not_found","message":"pane %s not found"}}' "\$3"; exit 1
    fi
    printf '{"result":{"pane":{"pane_id":"%s"}}}' "\$3" ;;
  *) printf '{}' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  printf 'name: alpha\nservices:\n  - {name: builder, url: "http://127.0.0.1:4322", cmd: "python3 -m http.server 4322", cwd: "%s/alpha/run"}\n' "$T" \
    > "$T/alpha/workspace.yaml"
}

# A start whose command never reached the pane did not start anything: it
# fails, records nothing, and closes the empty pane it split.
test_services_start_is_a_failure_when_pane_run_fails() {
  _svc_setup; _svc_failing_herdr
  local out rc=0
  out="$(SVC_RUN=fail "$CEL" services start builder --workspace alpha 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "start exited 0 when pane run failed: $out"; _svc_teardown; return 1; }
  case "$out" in *"builder started"*) echo "start said started: $out"; _svc_teardown; return 1 ;; esac
  assert_eq "$(jq -r '.builder.pane // "none"' "$T/alpha/.cel/services.json" 2>/dev/null || printf none)" none
  assert_contains "$(cat "$T/calls")" "pane close w1:p9"
  _svc_teardown
}

# A stop whose pane would not close keeps the record - the pane id is the only
# handle there is - and says it failed. A pane herdr says is already gone is
# stopped, and its record goes.
test_services_stop_keeps_the_record_when_pane_close_fails() {
  _svc_setup; _svc_failing_herdr
  "$CEL" services start builder --workspace alpha >/dev/null
  local out rc=0
  out="$(SVC_CLOSE=fail "$CEL" services stop builder --workspace alpha 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "stop exited 0 when pane close failed: $out"; _svc_teardown; return 1; }
  case "$out" in *"builder stopped"*) echo "stop said stopped: $out"; _svc_teardown; return 1 ;; esac
  assert_eq "$(jq -r '.builder.pane' "$T/alpha/.cel/services.json")" "w1:p9"
  # ...and a restart does not pretend the old one is gone either
  rc=0; SVC_CLOSE=fail "$CEL" services restart builder --workspace alpha >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { echo "restart exited 0 when its stop failed"; _svc_teardown; return 1; }
  SVC_CLOSE=fail SVC_GET=gone "$CEL" services stop builder --workspace alpha >/dev/null
  assert_eq "$(jq -r '.builder // "gone"' "$T/alpha/.cel/services.json")" gone
  _svc_teardown
}

# Starts and stops of DIFFERENT services in one workspace at once must not
# lose each other's records.
test_services_state_survives_concurrent_updates() {
  _svc_setup
  local i
  for i in $(seq 1 16); do _svc_pane_record "$T/alpha" "svc$i" "w1:p$i" & done
  wait
  assert_eq "$(jq 'length' "$T/alpha/.cel/services.json")" 16
  for i in $(seq 1 8); do _svc_pane_forget "$T/alpha" "svc$i" & done
  wait
  assert_eq "$(jq -c 'keys | sort' "$T/alpha/.cel/services.json")" \
    "$(printf '%s\n' svc9 svc10 svc11 svc12 svc13 svc14 svc15 svc16 | jq -Rcs 'split("\n") | map(select(. != "")) | sort')"
  _svc_teardown
}

# The port is the handle, so a URL the parser cannot read is 0, never a
# fragment of the host.
test_services_port_of_url_reads_ipv6_userinfo_and_defaults() {
  assert_eq "$(svc_port_of_url 'http://127.0.0.1:4322')" 4322
  assert_eq "$(svc_port_of_url 'http://[::1]/')" 80
  assert_eq "$(svc_port_of_url 'https://[::1]')" 443
  assert_eq "$(svc_port_of_url 'http://[::1]:8080/x')" 8080
  local ui="user:x"   # userinfo with a colon, assembled so no URL literal carries one
  assert_eq "$(svc_port_of_url "http://$ui@host/")" 80
  assert_eq "$(svc_port_of_url "http://$ui@host:9000/")" 9000
  assert_eq "$(svc_port_of_url 'http://host?a=b:c')" 80
  assert_eq "$(svc_port_of_url 'http://host:/')" 80
  assert_eq "$(svc_port_of_url 'http://host:abc/')" 0
}

# A name+url entry - the shape every workspace.yaml already has - stays valid
# and is OBSERVE-ONLY: there is nothing to start, and saying so is better than
# starting something arbitrary.
test_services_without_cmd_are_observe_only() {
  _svc_setup
  printf 'name: alpha\nservices:\n  - {name: docs, url: "http://127.0.0.1:9/"}\n' > "$T/alpha/workspace.yaml"
  local out; out="$("$CEL" services start docs --workspace alpha 2>&1)"
  assert_contains "$out" "observe-only"
  assert_eq "$(printf '%s' "$("$CEL" services --workspace alpha --json)" | jq -r '.[0].observe_only')" true
  _svc_teardown
}

# `reach` is the laptop's answer. A loopback port is not reachable over the
# tailnet, so the row carries the dashboard's proxy URL when the dashboard is
# up, and nothing invented when it is not.
test_services_reach_is_the_dash_proxy_url() {
  _svc_setup
  # the one dashboard's port comes from the box config; a workspace's own
  # dash.port is ignored
  export CEL_CONFIG_FILE="$T/config.yaml"
  _svc_serve "$T/alpha/run" || { _svc_teardown; return 1; }
  printf 'dash:\n  port: %s\n' "$SVC_PORT" >"$CEL_CONFIG_FILE"
  printf 'name: alpha\nservices:\n  - {name: docs, url: "http://127.0.0.1:4322/"}\n' \
    > "$T/alpha/workspace.yaml"
  CEL_DASH_HOST=127.0.0.1 assert_contains \
    "$(CEL_DASH_HOST=127.0.0.1 "$CEL" services --workspace alpha --json | jq -r '.[0].reach')" \
    "/svc/4322/"
  _svc_teardown
}

# --- box services ------------------------------------------------------------
#
# A box service belongs to the box, not to a workspace: the auth broker and
# gateway run for every workspace at once. `services.d` is the seam - one JSON
# file per service, the same shape as a `services:` row.

_svc_box_setup() { # writes a fixture services.d and box state dir
  _svc_setup
  export CEL_SERVICES_D="$T/services.d"
  export CEL_SERVICES_STATE="$T/state/services"
  mkdir -p "$CEL_SERVICES_D"
}

# Outside any workspace there is still something to say: from ~ the box's own
# services are all there is to look at.
test_host_services_are_listed_outside_any_workspace() {
  _svc_box_setup
  printf '{"name":"cel-auth-broker","url":"http://127.0.0.1:47311","cmd":"omp auth-broker serve","health":"/"}\n' \
    > "$CEL_SERVICES_D/cel-auth-broker.json"
  local out; out="$(cd "$T" && "$CEL" services 2>&1)"
  assert_contains "$out" "services - box"
  assert_contains "$out" "cel-auth-broker"
  local js; js="$(cd "$T" && "$CEL" services --json)"
  assert_eq "$(printf '%s' "$js" | jq -r '.[0].workspace')" box
  _svc_teardown
}

# Inside a workspace the box rows come AFTER the workspace's own: the question
# an operator is asking there is about the workspace first.
test_host_services_follow_the_workspace_rows_inside_a_workspace() {
  _svc_box_setup
  printf 'name: alpha\nservices:\n  - {name: builder, url: "http://127.0.0.1:4322"}\n' > "$T/alpha/workspace.yaml"
  printf '{"name":"cel-auth-gateway","port":47411,"cmd":"omp auth-gateway serve"}\n' \
    > "$CEL_SERVICES_D/cel-auth-gateway.json"
  local js; js="$("$CEL" services --workspace alpha --json)"
  assert_eq "$(printf '%s' "$js" | jq -r '.[0].name')" builder
  assert_eq "$(printf '%s' "$js" | jq -r '.[0].workspace')" alpha
  assert_eq "$(printf '%s' "$js" | jq -r '.[1].name')" cel-auth-gateway
  assert_eq "$(printf '%s' "$js" | jq -r '.[1].workspace')" box
  # a bare `port:` is a url: the port is the handle everything else keys off
  assert_eq "$(printf '%s' "$js" | jq -r '.[1].port')" 47411
  assert_contains "$("$CEL" services --workspace alpha)" "services - box"
  _svc_teardown
}

# `env` on a box service carries the broker's bearer, which grants every
# subscription on the box. It is masked wherever the rows are rendered - the
# dash card reads this same JSON.
test_box_service_json_masks_secret_env_values() {
  _svc_box_setup
  printf '{"name":"cel-auth-gateway","port":47411,"env":{"OMP_AUTH_BROKER_TOKEN":"super-secret-value","MODE":"dev"}}\n' \
    > "$CEL_SERVICES_D/cel-auth-gateway.json"
  local js; js="$(cd "$T" && "$CEL" services --json)"
  assert_eq "$(printf '%s' "$js" | jq -r '.[0].env.OMP_AUTH_BROKER_TOKEN')" '***'
  assert_eq "$(printf '%s' "$js" | jq -r '.[0].env.MODE')" dev
  ! printf '%s' "$js" | grep -q 'super-secret-value' \
    || { echo "a secret env value reached cel services --json"; _svc_teardown; return 1; }
  _svc_teardown
}

# Starting a box service goes through exactly the same path as a workspace
# one, and its state lands under the box's own directory: a box service whose
# pane id was written into some workspace's .cel/ would be lost the moment
# that workspace was removed.
test_box_service_start_records_state_off_any_workspace() {
  _svc_box_setup
  printf '{"name":"cel-auth-broker","port":47311,"cmd":"omp auth-broker serve","cwd":"%s"}\n' "$T" \
    > "$CEL_SERVICES_D/cel-auth-broker.json"
  ( cd "$T" && "$CEL" services start cel-auth-broker )
  assert_eq "$(jq -r '.pane' "$CEL_SERVICES_STATE/cel-auth-broker.json")" "w1:p9"
  assert_contains "$(cat "$T/calls")" "pane run"
  [ ! -f "$T/alpha/.cel/services.json" ] \
    || { echo "a box service wrote its state into a workspace"; _svc_teardown; return 1; }
  ( cd "$T" && "$CEL" services stop cel-auth-broker )
  assert_contains "$(cat "$T/calls")" "pane close w1:p9"
  [ ! -f "$CEL_SERVICES_STATE/cel-auth-broker.json" ] \
    || { echo "stop left the box service state behind"; _svc_teardown; return 1; }
  _svc_teardown
}

# The steward sweep supervises box services, which no workspace declares. Two
# down ticks raise ONE rolled-up blocker - to root in the first registered
# workspace, never a `box` mailbox no agent reads - `restart: auto` restarts
# once, and the blocker clears when the service answers again.
test_steward_sweep_watches_box_services() {
  _svc_box_setup
  source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left
  export CEL_INBOX_DIR="$T/inbox"
  export CEL_STEWARD_STATE="$T/steward-state"
  printf '#!/usr/bin/env bash\necho "[]"\n' > "$T/bin/gh"; chmod +x "$T/bin/gh"
  _svc_tick() { "$CEL" steward --step services >/dev/null 2>&1; }
  printf '{"name":"cel-auth-broker","port":47311,"cmd":"omp auth-broker serve","cwd":"%s","health":"/","restart":"auto"}\n' "$T" \
    > "$CEL_SERVICES_D/cel-auth-broker.json"
  _svc_tick
  assert_eq "$(cmd_inbox open --fp "service-box-cel-auth-broker" --from steward --for root --workspace alpha | tail -n1)" ""
  _svc_tick
  local id; id="$(cmd_inbox open --fp "service-box-cel-auth-broker" --from steward --for root --workspace alpha | tail -n1)"
  [ -n "$id" ] || { echo "two down ticks raised no blocker to root for a box service"; _svc_teardown; return 1; }
  assert_eq "$(cmd_inbox open --fp "service-box-cel-auth-broker" --from steward --for root --workspace box | tail -n1)" ""
  # a third down tick updates the open item: still one
  _svc_tick
  assert_eq "$(cmd_inbox open --fp "service-box-cel-auth-broker" --from steward --for root --workspace alpha | wc -l)" 1
  assert_contains "$(cat "$T/calls")" "pane run"   # restart: auto, exactly once
  # ...and it comes back: a real server on the declared port, and the blocker
  # is resolved rather than left for someone to wonder about.
  _svc_serve "$T" || { _svc_teardown; return 1; }
  printf '{"name":"cel-auth-broker","port":%s,"cmd":"omp auth-broker serve","cwd":"%s","health":"/","restart":"auto"}\n' "$SVC_PORT" "$T" \
    > "$CEL_SERVICES_D/cel-auth-broker.json"
  _svc_tick
  assert_eq "$(cmd_inbox open --fp "service-box-cel-auth-broker" --from steward --for root --workspace alpha | tail -n1)" ""
  _svc_teardown
}

# A box service's `health:` may be a whole URL, not a path - `cel gateway
# install` writes one - and the broker and the gateway both answer 401 to an
# unauthenticated read, so the check must present the declared bearer.
test_health_accepts_a_full_url_and_a_declared_bearer() {
  _svc_box_setup
  mkdir -p "$T/srv/v1"; printf '{}' > "$T/srv/v1/models"
  _svc_serve "$T" "$T/srv" || { _svc_teardown; return 1; }
  local port="$SVC_PORT"
  svc_health_ok "$port" "http://127.0.0.1:$port/v1/models" \
    || { echo "a full health url was not read"; _svc_teardown; return 1; }
  # and with a bearer the declaration names by command rather than by value
  svc_health_ok "$port" "http://127.0.0.1:$port/v1/models" 'bearer $(echo fixture-token)' \
    || { echo "a declared bearer was not presented"; _svc_teardown; return 1; }
  _svc_teardown
}

# A box service defaults to $HOME as its cwd, and the memory of the process
# tree under a cwd is how every other row is measured - which for $HOME is
# every process this user has. Reporting the whole box as one service's
# footprint is worse than reporting nothing.
test_box_service_in_home_reports_no_process_tree_memory() {
  _svc_box_setup
  printf '{"name":"cel-auth-broker","port":47311}\n' > "$CEL_SERVICES_D/cel-auth-broker.json"
  local js; js="$(cd "$T" && "$CEL" services --json)"
  assert_eq "$(printf '%s' "$js" | jq -r '.[0].rss_mb')" 0
  _svc_teardown
}

# THE PLANE'S OWN SERVICES AND THE REX SERVER ARE NOT UNLEDGERED SERVERS, and
# they are known by what they are, never by their port. Not reported: the Rex
# server (its `server run` argv, in its own scope, wherever it was started -
# or the pid `rex server status` names), `cel a2a-serve` and the sandbox
# proxy in the units cel wrote for them, and a box service (services.d) running
# its declared command. Reported: an ordinary node dev server, a node on the
# A2A service's own port, a `cel dash` someone ran in a login session, and a
# rex that is not the server.
test_unledgered_servers_exclude_the_planes_services_and_rex_by_identity() {
  _svc_box_setup
  export CEL_SERVE_STATE="$T/servers" CEL_SERVE_PROC_ROOT="$T/proc" CEL_SERVE_SYSTEMCTL="$T/systemctl"
  export CEL_CONFIG_FILE="$T/config.yaml" CEL_SERVE_PROC_DATA='' CEL_SYSTEMD_DIR="$T/units" CEL_REX_BIN="$T/bin/rex"
  _ul_down() {
    unset CEL_SERVE_STATE CEL_SERVE_PROC_ROOT CEL_SERVE_SYSTEMCTL CEL_CONFIG_FILE CEL_SERVE_PROC_DATA \
      CEL_SYSTEMD_DIR CEL_REX_BIN CEL_SERVE_ADOPT_DATA CEL_SERVICES_D CEL_SERVICES_STATE
    _svc_teardown
  }
  mkdir -p "$CEL_SERVE_STATE" "$CEL_SERVE_PROC_ROOT" "$T/frag"
  printf '{}\n' > "$CEL_CONFIG_FILE"
  # `show <unit> -p FragmentPath --value` answers from $T/frag/<unit>; no unit is listed
  cat > "$CEL_SERVE_SYSTEMCTL" <<EOF
#!/usr/bin/env bash
[ "\$2 \$5" = "show FragmentPath" ] && cat "$T/frag/\$3" 2>/dev/null
exit 0
EOF
  # the Rex server, asked who it is, names pid 4102
  cat > "$CEL_REX_BIN" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "--autostart=false server status --json" ] && printf '{"pid":4102,"instance_id":"i"}\n'
EOF
  chmod +x "$CEL_SERVE_SYSTEMCTL" "$CEL_REX_BIN"
  printf '%s\n' "$T/units/cel-a2a.service" > "$T/frag/cel-a2a.service"
  printf '%s\n' "$T/units/cel-sandbox-proxy.service" > "$T/frag/cel-sandbox-proxy.service"
  printf '{"name":"cel-auth-gateway","port":47411,"cmd":"cli-proxy-api --config /g/config.yaml"}\n' \
    > "$CEL_SERVICES_D/cel-auth-gateway.json"
  local app="/user.slice/user-1000.slice/user@1000.service/app.slice" login="/user.slice/user-1000.slice/session-4.scope"
  local cel="/home/u/.local/share/cel/bin/current/cel" p
  _ul_live() { # <pid> <cgroup>
    local d="$CEL_SERVE_PROC_ROOT/$1"; mkdir -p "$d"
    printf '%s (x) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 700 0 0\n' "$1" > "$d/stat"
    printf '0::%s\n' "$2" > "$d/cgroup"
  }
  _ul_row() { # <pid> <port> <cwd> <command>
    jq -cn --argjson pid "$1" --argjson port "$2" --arg w "$3" --arg c "$4" \
      '{pid:$pid,pid_start:"700",port:$port,memory_mb:1,age_seconds:2400,worktree:$w,command:$c}'
  }
  _ul_live 4101 "$app/cel-rex-server-1796609643.scope"
  _ul_live 4103 "$app/cel-a2a.service"
  _ul_live 4104 "$app/cel-sandbox-proxy.service"
  for p in 4102 4105 4106 4107 4108 4109; do _ul_live "$p" "$login"; done
  CEL_SERVE_ADOPT_DATA="$(jq -sc . <<<"$(_ul_row 4101 7878 /home/u/ws/plane "/usr/bin/rex server run --listen unix:///run/rex.sock --extra-listen tailnet://:7878 ")
$(_ul_row 4102 7879 /home/u "/opt/rex/libexec/rex-serverd --tailnet ")
$(_ul_row 4103 7790 /home/u "$cel a2a-serve ")
$(_ul_row 4104 8318 /home/u "$cel sandbox-proxy ")
$(_ul_row 4105 47411 /home/u "cli-proxy-api --config /g/config.yaml ")
$(_ul_row 4106 5173 /home/u/ws/app "node vite.js --port 5173 ")
$(_ul_row 4107 7790 /home/u/ws/app "node server.js ")
$(_ul_row 4108 9000 /home/u/ws/app "$cel dash --port 9000 ")
$(_ul_row 4109 9100 /home/u/ws/app "rex share --port 9100 ")")"
  export CEL_SERVE_ADOPT_DATA
  local out; out="$(serve_adopt_json)"
  assert_eq "$(printf '%s' "$out" | jq -c '[.[].pid] | sort')" '[4106,4107,4108,4109]' || { _ul_down; return 1; }
  _ul_down
}

# --- starting a service is a pane split, and a split needs a direction -------
#
# herdr's `pane split` requires a DIRECTION and a TARGET pane and prints its
# usage otherwise.
#
# This stub is the real CLI's contract: refuse a split without a direction and
# a target, exactly as herdr does, and log argv so a test can read what was
# asked for.
_svc_strict_herdr() {
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/calls"
case "\$1 \$2" in
  'pane split')
    dir=""; target=""
    shift 2
    while [ \$# -gt 0 ]; do
      case "\$1" in
        --direction) dir="\$2"; shift 2 ;;
        --pane) target="\$2"; shift 2 ;;
        --current) target=current; shift ;;
        --cwd|--ratio|--env) shift 2 ;;
        --no-focus|--focus) shift ;;
        -*) shift ;;
        *) target="\$1"; shift ;;
      esac
    done
    if [ -z "\$dir" ] || [ -z "\$target" ]; then
      printf 'usage: herdr pane split [<pane_id>|--pane ID|--current] --direction right|down [...]\n' >&2
      exit 2
    fi
    printf '{"result":{"pane":{"pane_id":"w1:p9"},"pane_id":"w1:p9"}}' ;;
  # Two unrelated product workspaces exist and one of them is FOCUSED. A
  # bare \`tab create\` would land in the focused one - herdr's ambient
  # behaviour - so the stub records it as a tab in wAA, where a
  # \`cel ws reset\` of that product would take every box service with it.
  'workspace list')
    [ -f "$T/ws-list-err" ] && { cat "$T/ws-list-err" >&2; exit 1; }
    svc=""
    [ -f "$T/svc-ws" ] && svc=',{"workspace_id":"wSV","label":"cel services","focused":false}'
    printf '{"result":{"workspaces":[{"workspace_id":"wAA","label":"bundle/orch","focused":true},{"workspace_id":"wBB","label":"widget/orch","focused":false}%s]}}' "\$svc" ;;
  'workspace create')
    [ -f "$T/ws-create-err" ] && { cat "$T/ws-create-err" >&2; exit 1; }
    touch "$T/svc-ws"
    printf '{"result":{"workspace":{"workspace_id":"wSV"},"tab":{"tab_id":"wSV:t1"},"root_pane":{"pane_id":"wSV:p1"}}}' ;;
  'tab list')   cat "$T/tabs.json" 2>/dev/null || printf '{"result":{"tabs":[]}}' ;;
  'tab create') printf '{"result":{"root_pane":{"pane_id":"wAA:p8"}}}' ;;
  'pane list')
    case "\$*" in
      *'--workspace wSV'*) [ -f "$T/svc-ws" ] && printf '{"result":{"panes":[{"pane_id":"wSV:p1","workspace_id":"wSV"}]}}' || printf '{"result":{"panes":[]}}' ;;
      *'--workspace'*) printf '{"result":{"panes":[]}}' ;;
      *) printf '{"result":{"panes":[{"pane_id":"wAA:p1","workspace_id":"wAA"},{"pane_id":"wBB:p1","workspace_id":"wBB"}]}}' ;;
    esac ;;
  'agent list')
    [ -f "$T/agent-list-err" ] && { cat "$T/agent-list-err" >&2; exit 1; }
    cat "$T/agents.json" 2>/dev/null || printf '{"result":{"agents":[]}}' ;;
  'pane read')  printf 'last line of the pane\n' ;;
  *) printf '{}' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
}

_svc_split_args() { # the argv of the last `pane split`
  grep '^pane split' "$T/calls" | tail -1 || true
}

# A box service has no workspace pane to sit under, so it needs a home of its
# own: `cel` finds or creates the services workspace and splits from a pane in
# it. The split must carry a direction and a target or herdr refuses it.
test_box_service_split_names_a_direction_and_a_target() {
  _svc_box_setup
  _svc_strict_herdr
  printf '{"name":"cel-auth-gateway","port":47411,"cmd":"omp auth-gateway serve","cwd":"%s"}\n' "$T" \
    > "$CEL_SERVICES_D/cel-auth-gateway.json"
  ( cd "$T" && "$CEL" services start cel-auth-gateway )
  assert_eq "$(jq -r '.pane' "$CEL_SERVICES_STATE/cel-auth-gateway.json")" "w1:p9"
  local args; args="$(_svc_split_args)"
  assert_contains "$args" "--direction"
  assert_contains "$args" "--pane"
  _svc_teardown
}

# A box service belongs to the box, not to whichever product workspace the
# operator is focused on: a tab there would die with a `cel ws reset` of that
# product. The home is a dedicated herdr workspace found by its label and
# created if absent.
test_box_service_lands_in_the_dedicated_services_workspace() {
  _svc_box_setup
  _svc_strict_herdr
  printf '{"name":"cel-auth-broker","port":47311,"cmd":"omp auth-broker serve","cwd":"%s"}\n' "$T" \
    > "$CEL_SERVICES_D/cel-auth-broker.json"
  ( cd "$T" && HERDR_PANE_ID=wAA:p1 HERDR_WORKSPACE_ID=wAA "$CEL" services start cel-auth-broker )
  assert_contains "$(grep '^workspace create' "$T/calls" || true)" "--label cel services"
  assert_contains "$(_svc_split_args)" "--pane wSV:p1"
  assert_contains "$(_svc_split_args)" "--direction down"
  [ -z "$(grep '^tab create' "$T/calls" || true)" ] \
    || { echo "a tab was created in the ambient workspace"; _svc_teardown; return 1; }
  _svc_teardown
}

# The second box service reuses that same workspace: no duplicate workspace,
# no tab, and a split from the services workspace's own pane.
test_second_box_service_reuses_the_services_workspace() {
  _svc_box_setup
  _svc_strict_herdr
  local n
  for n in cel-auth-broker cel-auth-gateway; do
    printf '{"name":"%s","port":1,"cmd":"omp %s serve","cwd":"%s"}\n' "$n" "$n" "$T" \
      > "$CEL_SERVICES_D/$n.json"
  done
  ( cd "$T" && HERDR_PANE_ID= "$CEL" services start cel-auth-broker )
  ( cd "$T" && HERDR_PANE_ID= "$CEL" services start cel-auth-gateway )
  assert_eq "$(grep -c '^workspace create' "$T/calls")" 1
  assert_eq "$(grep -c '^tab create' "$T/calls" || true)" 0
  assert_contains "$(_svc_split_args)" "--pane wSV:p1"
  _svc_teardown
}

# Lookup and create refusals carry herdr's own stderr.
test_services_workspace_lookup_refusal_reports_herdr() {
  _svc_box_setup
  _svc_strict_herdr
  printf 'error: herdr socket not reachable\n' > "$T/ws-list-err"
  printf '{"name":"cel-auth-gateway","port":1,"cmd":"x","cwd":"%s"}\n' "$T" > "$CEL_SERVICES_D/cel-auth-gateway.json"
  local out; out="$(cd "$T" && "$CEL" services start cel-auth-gateway 2>&1 || true)"
  assert_contains "$out" "herdr socket not reachable"
  [ -z "$(grep '^workspace create' "$T/calls" || true)" ] \
    || { echo "created a workspace after a failed lookup"; _svc_teardown; return 1; }
  _svc_teardown
}

test_services_workspace_create_refusal_reports_herdr() {
  _svc_box_setup
  _svc_strict_herdr
  printf 'error: workspace limit reached\n' > "$T/ws-create-err"
  printf '{"name":"cel-auth-gateway","port":1,"cmd":"x","cwd":"%s"}\n' "$T" > "$CEL_SERVICES_D/cel-auth-gateway.json"
  local out; out="$(cd "$T" && "$CEL" services start cel-auth-gateway 2>&1 || true)"
  assert_contains "$out" "workspace limit reached"
  _svc_teardown
}

# A workspace's own service still lands under that workspace's pane.
test_workspace_service_split_still_targets_the_workspace_pane() {
  _svc_setup
  _svc_strict_herdr
  printf '{"result":{"agents":[{"cwd":"%s/alpha","pane_id":"w2:p3"}]}}' "$T" > "$T/agents.json"
  printf 'name: alpha\nservices:\n  - {name: builder, cmd: "python3 -m http.server 4322", cwd: "%s/alpha/run"}\n' "$T" \
    > "$T/alpha/workspace.yaml"
  "$CEL" services start builder --workspace alpha
  local args; args="$(_svc_split_args)"
  assert_contains "$args" "--pane w2:p3"
  assert_contains "$args" "--direction down"
  _svc_teardown
}

# A workspace service whose workspace pane cannot be resolved fails loudly,
# naming the workspace. It never falls back to the box services home: a
# transient `agent list` miss would otherwise start it in the wrong place.
test_workspace_service_without_a_workspace_pane_fails_naming_it() {
  _svc_setup
  _svc_strict_herdr
  printf '{"result":{"agents":[]}}' > "$T/agents.json"
  printf 'name: alpha\nservices:\n  - {name: builder, cmd: "python3 -m http.server 4322", cwd: "%s/alpha/run"}\n' "$T" \
    > "$T/alpha/workspace.yaml"
  local out rc=0
  out="$("$CEL" services start builder --workspace alpha 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "start succeeded without a workspace pane"; _svc_teardown; return 1; }
  assert_contains "$out" "$T/alpha"
  [ -z "$(grep -E '^(workspace create|pane split)' "$T/calls" || true)" ] \
    || { echo "fell back to the box services home"; _svc_teardown; return 1; }
  _svc_teardown
}

# Two concurrent box-service starts produce ONE services home: the
# lookup-then-create is serialised, so the second waits and finds the first's.
test_concurrent_box_starts_create_one_services_home() {
  _svc_box_setup
  _svc_strict_herdr
  # Slow the create so both starts would look before either creates.
  sed -i "s|  'workspace create')|  'workspace create') sleep 1;|" "$T/bin/herdr"
  local n
  for n in cel-auth-broker cel-auth-gateway; do
    printf '{"name":"%s","port":1,"cmd":"omp %s serve","cwd":"%s"}\n' "$n" "$n" "$T" \
      > "$CEL_SERVICES_D/$n.json"
  done
  ( cd "$T" && HERDR_PANE_ID= "$CEL" services start cel-auth-broker >/dev/null 2>&1 ) &
  ( cd "$T" && HERDR_PANE_ID= "$CEL" services start cel-auth-gateway >/dev/null 2>&1 ) &
  wait
  assert_eq "$(grep -c '^workspace create' "$T/calls")" 1
  _svc_teardown
}

# When herdr refuses, say what herdr said: a paraphrase hides the cause.
test_a_refused_split_reports_herdrs_own_message() {
  _svc_box_setup
  _svc_strict_herdr
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/calls"
case "\$1 \$2" in
  'pane split') printf 'error: pane w1:p1 is too small to split\n' >&2; exit 2 ;;
  'workspace create') printf '{"result":{"root_pane":{"pane_id":"w1:p1"}}}' ;;
  *) printf '{}' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  printf '{"name":"cel-auth-gateway","port":47411,"cmd":"omp auth-gateway serve","cwd":"%s"}\n' "$T" \
    > "$CEL_SERVICES_D/cel-auth-gateway.json"
  local out; out="$(cd "$T" && "$CEL" services start cel-auth-gateway 2>&1 || true)"
  assert_contains "$out" "too small to split"
  _svc_teardown
}

# When `herdr agent list` itself refuses, the operator is told what
# herdr said - not "no herdr pane found", which sends them looking for an agent
# that may be running fine.
test_workspace_service_reports_herdrs_agent_list_refusal() {
  _svc_setup
  _svc_strict_herdr
  printf 'error: herdr socket not reachable\n' > "$T/agent-list-err"
  printf 'name: alpha\nservices:\n  - {name: builder, cmd: "python3 -m http.server 4322", cwd: "%s/alpha/run"}\n' "$T" \
    > "$T/alpha/workspace.yaml"
  local out; out="$("$CEL" services start builder --workspace alpha 2>&1 || true)"
  assert_contains "$out" "herdr socket not reachable"
  _svc_teardown
}
