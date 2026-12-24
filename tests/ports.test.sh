# shellcheck shell=bash
# Test servers never race for a port (tests/lib/ports.sh): each binds port 0
# and reports the port it got, or holds a reserved port no one else is handed.
source "$CEL_ROOT/tests/lib/ports.sh"

# A box whose ephemeral range starts low has no safe block below it: refused,
# by name, never a low port. A normal range gives a port just below it.
test_port_reserve_refuses_a_low_ephemeral_range() {
  local T p="" err rc=0; T="$(mktemp -d)"
  printf '1024\t65535\n' >"$T/range"
  err="$(PORT_RANGE_FILE="$T/range" port_reserve p 2>&1)" || rc=$?
  assert_eq "$rc $p" "1 " || { rm -rf "$T"; return 1; }
  assert_contains "$err" "starts at 1024" || { rm -rf "$T"; return 1; }
  printf '40000\t60999\n' >"$T/range"
  PORT_RANGE_FILE="$T/range" port_reserve p || { rm -rf "$T"; return 1; }
  [ "$p" -lt 40000 ] && [ "$p" -ge $((40000 - PORT_RESERVE_SPAN)) ] || { echo "reserved $p"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Port 0 is a test seam. Outside this checkout's tests/run.sh (here: a process
# orphaned away from it, so no ancestor is the suite) the dashboard's port 0
# resolves to 7770 and the pages server refuses CEL_PAGES_PORT=0; under it 0
# stays 0. Nothing here listens on a real port: the dashboard's rule is asked
# of listenPort (tools/under-suite.mjs), the function server.mjs binds by, and
# the pages server refuses before it listens. Every process started here is
# stopped however the test ends.
_p0_down() {
  local f p
  for f in "$P0/"*.pid; do
    [ -e "$f" ] || continue; p="$(cat "$f")"
    # only if it is still this test's process, never a pid reused since
    tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -qF "$CEL_ROOT/tools/" && kill -KILL "$p" 2>/dev/null
  done
  rm -rf "$P0"; trap - EXIT
}
_p0_orphan() { # <name> <cmd...>: runs without the suite token; waits for it to exit
  local name="$1"; shift
  ( env -u CEL_SUITE_GRANT "$@" >"$P0/$name.out" 2>&1 & echo $! >"$P0/$name.pid" )
  # no time cap: the suite's per-test timeout bounds it, and the EXIT trap kills it
  while kill -0 "$(cat "$P0/$name.pid")" 2>/dev/null; do sleep 0.1; done
}
test_port_0_is_honoured_only_under_the_suite() {
  P0="$(mktemp -d)"; trap '_p0_down' EXIT
  local probe="import { listenPort } from '$CEL_ROOT/tools/under-suite.mjs'; console.log(listenPort(0, 7770), listenPort(4321, 7770))"
  _p0_orphan dash node --input-type=module -e "$probe"
  assert_eq "$(cat "$P0/dash.out")" "7770 4321" || { _p0_down; return 1; }
  assert_eq "$(node --input-type=module -e "$probe")" "0 4321" || { _p0_down; return 1; }
  # a dashboard told "any port" by hand never takes the live one's: it says so and does not start
  _p0_orphan dashboard env HOME="$P0" CEL_DASH_CONFIG="{\"name\":\"alpha\",\"wsdir\":\"$P0\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" timeout 10 node "$CEL_ROOT/tools/dash/server.mjs"
  assert_contains "$(cat "$P0/dashboard.out")" "port 0 is a test seam, refused" || { _p0_down; return 1; }
  _p0_orphan pages env CEL_PAGES_ROOT="$P0" CEL_PAGES_PORT=0 CEL_PAGES_HOST=127.0.0.1 node "$CEL_ROOT/tools/pages/server.mjs"
  assert_contains "$(cat "$P0/pages.out")" "CEL_PAGES_PORT=0 is a test seam, refused" || { _p0_down; return 1; }
  _p0_down
}

# Two test files' worth of servers, started over and over at the same time,
# each only ever reaches its own: a port picked by binding port 0 and closing
# it would hand one run's number to the other.
test_two_server_test_files_in_parallel_never_reach_each_others_servers() {
  local T a b ra=0 rb=0 lo
  T="$(mktemp -d)"
  bash "$CEL_ROOT/tests/fixtures/ports/boots.sh" "$T/a" 5 >"$T/a.log" 2>&1 & a=$!
  bash "$CEL_ROOT/tests/fixtures/ports/boots.sh" "$T/b" 5 >"$T/b.log" 2>&1 & b=$!
  wait "$a" || ra=$?
  wait "$b" || rb=$?
  assert_eq "$ra $rb" "0 0" || { cat "$T/a.log" "$T/b.log"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/a/done") $(cat "$T/b/done")" "5 5" || { rm -rf "$T"; return 1; }
  if [ -e "$T/a/crosstalk" ] || [ -e "$T/b/crosstalk" ]; then
    cat "$T/a/crosstalk" "$T/b/crosstalk" 2>/dev/null; rm -rf "$T"; return 1
  fi
  # the reserved ports: never one handed to both, all below the kernel's
  # ephemeral range, where no bind(0) lands
  assert_eq "$(sort "$T/a/reserved" "$T/b/reserved" | uniq -d)" "" || { rm -rf "$T"; return 1; }
  read -r lo _ </proc/sys/net/ipv4/ip_local_port_range
  assert_eq "$(awk -v lo="$lo" '$1 >= lo' "$T/a/reserved" "$T/b/reserved")" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
