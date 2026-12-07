# shellcheck shell=bash
# Test servers never race for a port (tests/lib/ports.sh): each binds port 0
# and reports the port it got, or holds a reserved port no one else is handed.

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
