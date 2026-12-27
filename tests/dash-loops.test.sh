#!/usr/bin/env bash
# The loop an agent's row shows, read from the steward's state file (tools/dash/loops.mjs): the node unit tests in
# tools/dash/loops.test.mjs.

test_an_agents_row_reads_the_loop_the_steward_keeps() {
  local log; log="$(mktemp)"
  node --test "$CEL_ROOT/tools/dash/loops.test.mjs" >"$log" 2>&1 || { cat "$log"; rm -f "$log"; return 1; }
  rm -f "$log"
}
