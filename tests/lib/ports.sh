# shellcheck shell=bash
# PORTS FOR TEST SERVERS, WITHOUT RACES.
#
# A "free" port picked by binding port 0, closing the socket and handing the
# number on is free only until the next bind: the kernel gives the same number
# to a parallel test's server, and a test then talks to a server that is not
# its own. No test picks a port that way.
#
# A server the test starts itself binds port 0 and reports the port it got:
# tools/dash and tools/pages given port 0 name it in their "listening" line
# (port_listen starts one and reads it); anything else writes it to a file
# (tests/lib/http-serve.py does, for a plain directory) that port_wait reads.
#
#   port_listen <log> <cmd...>  starts <cmd> in its own session/process group;
#                               sets LISTEN_PORT and LISTEN_PID
#   port_wait <file> [pid]      -> the port on stdout; fails when <pid> dies first
#
# A server something else starts on a port named beforehand (cel dash, a2a, a
# service's declared port), or a port that must have nothing on it, comes from
# port_reserve: a block just below the kernel's ephemeral range, so no bind(0)
# anywhere is handed it, under a lock the calling test holds until it exits, so
# no other test takes it. Call it in the test's own shell, never in $(...): the
# lock lives on a file descriptor of the shell that took it.
#
#   port_reserve <var>       sets <var> to the port
#
# A box whose ephemeral range starts under 10000 leaves no safe block below
# it (the well-known and service ports live there): port_reserve refuses,
# naming the range, rather than pick a low port. PORT_RANGE_FILE (default the
# kernel's ip_local_port_range) is where it reads the range.

[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
port_listen() {
  local log="$1" line; shift
  LISTEN_PORT=""
  # Emptied here, before the server starts: a `>` on the backgrounded command
  # truncates only when that child gets to it, so a log reused from an earlier
  # launch could still show the OLD server's line - and its port, now closed
  # or another server's - to the read below.
  : >"$log"
  setsid "$@" >>"$log" 2>&1 &
  LISTEN_PID=$!
  # No time cap: "alive after N seconds" is not "ready" on a loaded box; the
  # suite's per-test timeout bounds a server that never comes up.
  while kill -0 "$LISTEN_PID" 2>/dev/null; do
    line="$(grep -oE ' on http://[^ ]*:[0-9]+$' "$log" 2>/dev/null | head -1)"
    if [ -n "$line" ]; then LISTEN_PORT="${line##*:}"; return 0; fi
    sleep 0.1
  done
  wait "$LISTEN_PID" 2>/dev/null || true
  echo "server died at boot: $(cat "$log")" >&2; LISTEN_PID=""; return 1
}

port_wait() {
  local f="$1" pid="${2:-}" p i
  for i in $(seq 1 1200); do
    p="$(cat "$f" 2>/dev/null)" || p=""
    if [[ "$p" =~ ^[1-9][0-9]*$ ]]; then printf '%s\n' "$p"; return 0; fi
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      echo "port_wait: the server (pid $pid) died before it listened" >&2; return 1
    fi
    sleep 0.05
  done
  echo "port_wait: no port in $f after 60 s" >&2; return 1
}

PORT_RESERVE_SPAN=4000
port_reserve() {
  local _pr_var="$1" _pr_lo _pr_hi _pr_dir _pr_p _pr_fd _pr_i
  local _pr_range="${PORT_RANGE_FILE:-/proc/sys/net/ipv4/ip_local_port_range}"
  read -r _pr_lo _pr_hi <"$_pr_range" 2>/dev/null || _pr_lo=32768
  if ! [[ "$_pr_lo" =~ ^[0-9]+$ ]] || [ "$_pr_lo" -lt 10000 ]; then
    echo "port_reserve: the ephemeral port range starts at ${_pr_lo:-?} ($_pr_range), under 10000 - no safe block below it; refusing to pick a low port" >&2
    return 1
  fi
  _pr_dir="${TMPDIR:-/tmp}/cel-test-ports"
  mkdir -p "$_pr_dir" 2>/dev/null
  for _pr_i in $(seq 1 500); do
    _pr_p=$(( _pr_lo - 1 - (RANDOM % PORT_RESERVE_SPAN) ))
    exec {_pr_fd}>>"$_pr_dir/$_pr_p" || continue
    # held by this shell from here on; a port something already answers on (a
    # server left over from an earlier run) is skipped, lock and all
    if flock -n "$_pr_fd" 2>/dev/null && ! (exec 3<>"/dev/tcp/127.0.0.1/$_pr_p") 2>/dev/null; then
      printf -v "$_pr_var" '%s' "$_pr_p"
      return 0
    fi
    exec {_pr_fd}>&-
  done
  echo "port_reserve: no free test port below $_pr_lo" >&2; return 1
}
