# shellcheck shell=bash
# Talk's cancel and replace (a1) and the forge's PR states in what is in flight (a2): the node tests in
# tools/dash/talk.test.mjs, which drive the talk's own tools and end route with a stand-in cel.
source "$CEL_ROOT/lib/common.sh"

test_talk_cancel_and_forge_states_unit() {
  local log; log="$(mktemp)"
  node --test "$CEL_ROOT/tools/dash/talk.test.mjs" >"$log" 2>&1 || { cat "$log"; rm -f "$log"; return 1; }
  rm -f "$log"
}
