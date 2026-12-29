# shellcheck shell=bash
# `cel dash` restart/ensure waits (bounded) for the port to be free, then
# verifies the new server answers - or says so and fails.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/dash.sh"
source "$CEL_ROOT/tests/lib/ports.sh"

_dr_setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/root/bin" "$T/logs"
  # stands in for `cel dash`: an http server answering /api/state, which dies
  # (like the real one) when the port is still taken
  cat >"$T/root/bin/cel" <<'EOF'
#!/usr/bin/env bash
echo $$ >"$(dirname "$0")/../srv.pid"
while [ $# -gt 0 ]; do case "$1" in --port) port="$2"; shift 2 ;; --host) host="$2"; shift 2 ;; *) shift ;; esac; done
exec python3 -c '
import http.server,sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        s.send_response(200);s.end_headers();s.wfile.write(b"{}")
    def log_message(*a): pass
http.server.HTTPServer((sys.argv[1],int(sys.argv[2])),H).serve_forever()' "$host" "$port"
EOF
  chmod +x "$T/root/bin/cel"
  export CEL_ROOT="$T/root" CEL_DASH_LOG_DIR="$T/logs"
  # `_dash_ensure` starts the server on a port named beforehand: a reserved one
  port_reserve PORT || return 1
}

# a listener that does NOT speak http (the old server mid-shutdown), released
# after <secs>
_dr_hold() { # <secs>
  python3 -c '
import socket,sys,time
s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(("127.0.0.1",int(sys.argv[1])));s.listen(1);time.sleep(float(sys.argv[2]))' "$PORT" "$1" &
  HOLD_PID=$!
  local i; for i in $(seq 1 30); do _dash_port_free 127.0.0.1 "$PORT" || break; sleep 0.1; done
}

_dr_down() {
  [ -n "${HOLD_PID:-}" ] && kill "$HOLD_PID" 2>/dev/null || true
  [ -f "$T/root/srv.pid" ] && kill "$(cat "$T/root/srv.pid")" 2>/dev/null || true
  rm -rf "$T"
}

test_dash_ensure_waits_for_a_held_port_then_starts() {
  _dr_setup
  _dr_hold 6
  local out rc=0 t0=$SECONDS
  out="$(CEL_DASH_PORT_WAIT_S=10 _dash_ensure "$PORT" 127.0.0.1 2>&1)" || rc=$?
  [ $((SECONDS - t0)) -ge 1 ] || { echo "did not wait for the held port: $out"; _dr_down; return 1; }
  assert_eq "$rc" "0"
  assert_contains "$out" "started on $PORT"
  curl -sf -m 2 -o /dev/null "http://127.0.0.1:$PORT/api/state" || { echo "new server not answering"; _dr_down; return 1; }
  _dr_down
}

test_dash_ensure_fails_clearly_when_the_port_stays_held() {
  _dr_setup
  _dr_hold 30
  local out rc=0
  out="$(CEL_DASH_PORT_WAIT_S=1 _dash_ensure "$PORT" 127.0.0.1 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "expected non-zero, got 0: $out"; _dr_down; return 1; }
  assert_contains "$out" "port $PORT still in use"
  _dr_down
}

# Stop escalates to KILL, so an old dashboard that ignores SIGTERM is never
# reported as the healthy new server.
test_dash_stop_kills_a_server_that_ignores_term() {
  _dr_setup
  CEL_DASH_CONFIG="{\"port\":$PORT}" bash -c 'trap "" TERM; exec -a "node tools/dash/server.mjs" sleep 60' &
  local pid=$!
  sleep 0.3
  CEL_DASH_PORT_WAIT_S=1 _dash_stop "$PORT" >/dev/null 2>&1
  sleep 0.2
  if kill -0 "$pid" 2>/dev/null; then echo "old dashboard survived the stop"; kill -9 "$pid"; _dr_down; return 1; fi
  _dr_down
}

# Under the suite, stop never signals a server that was not started under the
# suite (such as the box's live dashboard).
test_dash_stop_under_the_suite_spares_a_server_it_did_not_start() {
  _dr_setup
  env -u CEL_TESTING CEL_DASH_CONFIG="{\"port\":$PORT}" bash -c 'exec -a "node tools/dash/server.mjs" sleep 30' &
  local pid=$!
  sleep 0.3
  CEL_DASH_PORT_WAIT_S=1 _dash_stop "$PORT" >/dev/null 2>&1
  if ! kill -0 "$pid" 2>/dev/null; then echo "a test stopped a server it did not start"; _dr_down; return 1; fi
  kill "$pid"; _dr_down
}

# A GATEWAY POOLS APPLY (OR AN UNDO) HOLDS THE LOCK: cel's own restarts of the dashboard wait for it, and the next tick does the restart (b334).
# The lock is held by a background flock; systemctl is a stub that records each call, and its restart starts the stand-in server.
_dr_pools_lock() {
  declare -F gateway_pools_locked >/dev/null || . "${BASH_SOURCE[0]%/*}/../lib/gateway.sh"
  mkdir -p "$CEL_GATEWAY_STATE"
  exec {LOCK_FD}>"$CEL_GATEWAY_STATE/pools.lock"
  flock -x "$LOCK_FD"
  gateway_pools_locked || { echo "the test could not hold the pools lock"; return 1; }
}
_dr_pools_unlock() {
  exec {LOCK_FD}>&-
  gateway_pools_locked && { echo "the pools lock is still held"; return 1; }
  return 0
}
_dr_systemctl_stub() {
  # the unit is running at the start; a stop makes it inactive, as systemd does, and a start or restart makes it active again
  : >"$T/active"
  systemctl() {
    echo "$*" >>"$T/systemctl.log"
    if [ "$1" = --user ] && [ "$2" = is-active ]; then
      if [ -f "$T/active" ]; then echo active; return 0; fi
      echo inactive; return 3
    fi
    if [ "$1" = --user ] && [ "$2" = stop ]; then rm -f "$T/active"; return 0; fi
    if [ "$1" = --user ] && { [ "$2" = restart ] || [ "$2" = start ]; }; then
      : >"$T/active"; "$T/root/bin/cel" --port "$PORT" --host 127.0.0.1 >/dev/null 2>&1 &
    fi
    return 0
  }
}

test_dash_restart_is_refused_while_a_pools_apply_runs() {
  _dr_setup
  export CEL_GATEWAY_STATE="$T/gateway" CEL_SYSTEMD_DIR="$T/units"
  mkdir -p "$T/units"; printf '[Unit]\n' >"$T/units/cel-dash.service"
  _dr_systemctl_stub
  _dr_pools_lock
  local out rc=0
  out="$(_dash_restart "$PORT" 127.0.0.1 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _dr_pools_unlock; _dr_down; return 1; }
  assert_contains "$out" "an apply (or an undo) of the gateway pools is running - the dashboard is left as it is until it has ended" || { _dr_pools_unlock; _dr_down; return 1; }
  if grep -q 'stop\|restart' "$T/systemctl.log" 2>/dev/null; then echo "the dashboard was stopped or restarted: $(cat "$T/systemctl.log")"; _dr_pools_unlock; _dr_down; return 1; fi
  _dr_pools_unlock; _dr_down
}

test_dash_ensure_leaves_the_dashboard_while_a_pools_apply_runs_and_restarts_it_on_the_next_tick() {
  _dr_setup
  export CEL_GATEWAY_STATE="$T/gateway" CEL_SYSTEMD_DIR="$T/units"
  mkdir -p "$T/units"; printf 'an older unit\n' >"$T/units/cel-dash.service"
  _dr_systemctl_stub
  _dr_pools_lock
  local out rc=0
  out="$(_dash_ensure "$PORT" 127.0.0.1 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _dr_pools_unlock; _dr_down; return 1; }
  assert_contains "$out" "an apply (or an undo) of the gateway pools is running - the dashboard is left as it is until it has ended" || { _dr_pools_unlock; _dr_down; return 1; }
  if grep -q 'stop\|restart' "$T/systemctl.log" 2>/dev/null; then echo "stopped or restarted while the apply runs: $(cat "$T/systemctl.log")"; _dr_pools_unlock; _dr_down; return 1; fi
  [ -f "$T/logs/restart-pending" ] || { echo "no pending restart was kept"; _dr_pools_unlock; _dr_down; return 1; }
  _dr_pools_unlock
  rc=0; out="$(_dash_ensure "$PORT" 127.0.0.1 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _dr_down; return 1; }
  grep -q 'restart' "$T/systemctl.log" || { echo "the next tick did not restart it: $(cat "$T/systemctl.log")"; _dr_down; return 1; }
  [ ! -f "$T/logs/restart-pending" ] || { echo "the pending restart was not cleared"; _dr_down; return 1; }
  _dr_down
}

# refused under the lock, then restarted by `cel dash --restart` once the apply has ended, then a tick: the owed restart was that one,
# so the tick does not restart the dashboard a second time (b334)
test_dash_restart_by_hand_after_a_refusal_leaves_no_second_restart_for_the_tick() {
  _dr_setup
  export CEL_GATEWAY_STATE="$T/gateway" CEL_SYSTEMD_DIR="$T/units"
  mkdir -p "$T/units"; printf 'an older unit\n' >"$T/units/cel-dash.service"
  _dr_systemctl_stub
  _dr_pools_lock
  _dash_restart "$PORT" 127.0.0.1 >/dev/null 2>&1 || true
  [ -f "$T/logs/restart-pending" ] || { echo "the refusal kept no pending restart"; _dr_pools_unlock; _dr_down; return 1; }
  _dr_pools_unlock
  _dash_restart "$PORT" 127.0.0.1 >/dev/null 2>&1 || true
  [ ! -f "$T/logs/restart-pending" ] || { echo "the restart by hand left the pending flag"; _dr_down; return 1; }
  : >"$T/systemctl.log"
  _dash_ensure "$PORT" 127.0.0.1 >/dev/null 2>&1 || true
  if grep -q 'restart' "$T/systemctl.log" 2>/dev/null; then echo "the tick restarted it again: $(cat "$T/systemctl.log")"; _dr_down; return 1; fi
  _dr_down
}

# A FRESH START CLEARS THE OWED RESTART (b334 round): a pending restart that a fresh start has already carried out is not owed twice.
test_dash_ensure_fresh_start_clears_the_pending_flag_so_the_next_tick_starts_nothing() {
  _dr_setup
  export CEL_GATEWAY_STATE="$T/gateway" CEL_SYSTEMD_DIR="$T/units"
  mkdir -p "$T/units" "$T/logs"; printf 'an older unit\n' >"$T/units/cel-dash.service"
  _dr_systemctl_stub
  rm -f "$T/active"
  : >"$T/logs/restart-pending"
  _dash_ensure "$PORT" 127.0.0.1 >/dev/null 2>&1 || true
  [ ! -f "$T/logs/restart-pending" ] || { echo "the fresh start left the pending flag"; _dr_down; return 1; }
  : >"$T/systemctl.log"
  _dash_ensure "$PORT" 127.0.0.1 >/dev/null 2>&1 || true
  if grep -q 'start\|restart' "$T/systemctl.log" 2>/dev/null; then echo "the next tick started it again: $(cat "$T/systemctl.log")"; _dr_down; return 1; fi
  _dr_down
}
