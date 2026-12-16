# shellcheck shell=bash
# The dashboard's box figures (tools/dash/box-facts.mjs), the Hosts & spend feed (tools/dash/hosts.mjs) and the
# shell's disk line (tools/dash/shell.mjs), against fixtures in node: tests/lib/dash-hosts-unit.mjs. Its own
# checks name each threshold, edge and bound; this file only runs it and reads its verdict.

test_dash_hosts_units() {
  local out
  out="$(node "$CEL_ROOT/tests/lib/dash-hosts-unit.mjs" 2>&1)" || { printf '%s\n' "$out"; return 1; }
  printf '%s\n' "$out" | tail -1
  [[ "$out" == *" 0 failed"* ]]
}
