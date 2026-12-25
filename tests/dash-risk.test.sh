# shellcheck shell=bash
# The Risk page's answers, cut from the checkpoint's whole feed (tools/dash/risk.mjs): the node unit tests in tools/dash/risk.test.mjs.

test_risk_answers_unit() {
  local log; log="$(mktemp)"
  node --test "$CEL_ROOT/tools/dash/risk.test.mjs" >"$log" 2>&1 || { cat "$log"; rm -f "$log"; return 1; }
  rm -f "$log"
}
