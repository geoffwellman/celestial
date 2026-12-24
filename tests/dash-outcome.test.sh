#!/usr/bin/env bash
# Whether a write that failed was refused or is unknown (tools/dash/outcome.mjs), and land all's state for each: the node unit
# tests in tools/dash/outcome.test.mjs.

test_a_failed_write_says_refused_or_unknown() {
  local log; log="$(mktemp)"
  node --test "$CEL_ROOT/tools/dash/outcome.test.mjs" >"$log" 2>&1 || { cat "$log"; rm -f "$log"; return 1; }
  rm -f "$log"
}
