# shellcheck shell=bash
# The backlog's cuts (tools/dash/backlog.mjs): one item whose fields cannot be read is left out of an answer, the others are cut
# as usual (b275, decided with the b276 join): the node unit tests in tools/dash/backlog.test.mjs.
test_dash_backlog_cut_leaves_out_one_unreadable_item_and_keeps_the_rest() {
  local log; log="$(mktemp)"
  node --test "$CEL_ROOT/tools/dash/backlog.test.mjs" >"$log" 2>&1 || { cat "$log"; rm -f "$log"; return 1; }
  assert_contains "$(cat "$log")" "# fail 0" || { cat "$log"; rm -f "$log"; return 1; }
  rm -f "$log"
}
