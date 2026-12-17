# shellcheck shell=bash
# The risk calls' pictures (tools/dash/pulls.mjs visualsAt): the node unit tests in tools/dash/pulls.test.mjs.
source "$CEL_ROOT/lib/common.sh"

test_risk_media_pulls_unit() {
  local log; log="$(mktemp)"
  node --test "$CEL_ROOT/tools/dash/pulls.test.mjs" >"$log" 2>&1 || { cat "$log"; rm -f "$log"; return 1; }
  rm -f "$log"
}
