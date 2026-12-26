# shellcheck shell=bash
# Start a test dashboard on a port it really owns.
#
# The server binds port 0 and its own "listening" line names the port the
# kernel gave it (port_listen, tests/lib/ports.sh): no port is picked
# beforehand, so a parallel test can neither take it first nor answer in its
# place. Ready means that line, never "alive after N seconds": under load node
# took longer than an old 9 s probe to load, a test sent SIGUSR2 before the
# handler was installed, and the default action killed the server.
#
#   _dash_launch <log> <config> <path> [script]
#     <config> is the server's CEL_DASH_CONFIG with "port":0; sets DASH_PORT
#     and DASH_PID. [script] is what node runs, tools/dash/server.mjs unless given.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
source "${BASH_SOURCE[0]%/*}/ports.sh"
_dash_launch() {
  local log="$1" cfg="$2" path="$3" script="${4:-$CEL_ROOT/tools/dash/server.mjs}"
  # Its own session/process group, so a teardown can stop the server AND the
  # CLIs it spawned (cel, gh): killing only the server left a mid-run child
  # writing under the fixture while it was being removed.
  CEL_DASH_CONFIG="$cfg" PATH="$path" port_listen "$log" node "$script" || { DASH_PORT=""; DASH_PID=""; return 1; }
  DASH_PORT="$LISTEN_PORT"; DASH_PID="$LISTEN_PID"
}

# Stop the server and everything it started, and return only when none is left.
_dash_stop_group() { # <pid>   (the pid is also the process-group id: see _dash_launch)
  local pid="${1:-}" i
  [ -n "$pid" ] || return 0
  kill -TERM -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
  for i in $(seq 1 50); do kill -0 -- "-$pid" 2>/dev/null || break; sleep 0.1; done
  kill -KILL -- "-$pid" 2>/dev/null || true
  for i in $(seq 1 50); do kill -0 -- "-$pid" 2>/dev/null || break; sleep 0.1; done
  wait "$pid" 2>/dev/null || true
}

# A stand-in program swapped while the dashboard runs it: written beside and renamed over. Written in place, a start in that
# moment fails ("Text file busy") or reads half a script; moved away first, a start in that moment finds none. A stand-in the
# new one calls is copied (cp -p), not moved.
_dash_swap() { cat > "$1.new" && chmod +x "$1.new" && mv -f "$1.new" "$1"; } # <file>, the script on stdin
_dash_stub() { _dash_swap "$T/bin/$1"; } # <name>, the script on stdin
# The talk status with its read in. A fresh server that has not read it within the page's wait answers that it is loading,
# with no products and no spend: a test that took that for the answer failed on a slow machine.
_dash_talk_status() { # [<query>, as ?ws=alpha]
  local i b
  for i in $(seq 1 150); do
    b="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/talk/status${1:-}")" || return 1
    jq -e '(.loading // []) == []' <<<"$b" >/dev/null && break
    sleep 0.1
  done
  printf '%s\n' "$b"
}
