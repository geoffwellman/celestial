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

# Port 0 is a test seam: outside this checkout's tests/run.sh (here: a server
# orphaned away from it, so no ancestor is the suite) the dashboard's port 0
# still means 7770 and the pages server refuses CEL_PAGES_PORT=0.
test_port_0_is_honoured_only_under_the_suite() {
  local T i; T="$(mktemp -d)"; mkdir -p "$T/home"
  ( HOME="$T/home" CEL_REGISTRY="$T/none.yaml" CEL_INBOX_DIR="$T/inbox" \
    CEL_DASH_CONFIG='{"name":"x","wsdir":"'"$T"'","host":"127.0.0.1","port":0,"repos":[],"services":[]}' \
    node "$CEL_ROOT/tools/dash/server.mjs" >"$T/dash.log" 2>&1 & echo $! >"$T/dash.pid" )
  ( CEL_PAGES_ROOT="$T" CEL_PAGES_PORT=0 CEL_PAGES_HOST=127.0.0.1 \
    node "$CEL_ROOT/tools/pages/server.mjs" >"$T/pages.log" 2>&1 & echo $! >"$T/pages.pid" )
  for i in $(seq 1 200); do grep -q '7770' "$T/dash.log" 2>/dev/null && break; sleep 0.1; done
  for i in $(seq 1 200); do kill -0 "$(cat "$T/pages.pid")" 2>/dev/null || break; sleep 0.1; done
  kill "$(cat "$T/dash.pid")" "$(cat "$T/pages.pid")" 2>/dev/null || true
  assert_contains "$(cat "$T/dash.log")" "127.0.0.1:7770" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/pages.log")" "CEL_PAGES_PORT=0 is a test seam, refused" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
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
