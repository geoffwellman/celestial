# shellcheck shell=bash
# The steward's deferred-card step (lib/steward.sh _steward_decide_return) runs one pass of `cmd_decide return-due`.
# When that pass refuses, the reason must stand in the step's log and the step must say the deferred cards were not
# all looked at: a step that drops the refusal, or ignores its status, would read as "no deferred card is due", which
# is a different answer. The refusal is a mailbox the pass cannot open (mode 000, as tests/steward-kept.test.sh does).
# A damaged line is no refusal: `cel inbox export` passes it through, and the pass goes on.
source "$CEL_ROOT/tests/lib/mail-workspaces.sh"
source "$CEL_ROOT/lib/steward.sh"

test_steward_decide_return_says_why_a_refused_pass_failed() {
  mw_setup || return 1
  mw_registry alpha
  printf 'a mailbox nobody can open\n' >"$MW/inbox/alpha.jsonl"
  chmod 000 "$MW/inbox/alpha.jsonl"
  local log="$MW/log"
  ( _steward_decide_return ) >"$log" 2>&1 || true
  chmod 600 "$MW/inbox/alpha.jsonl"
  assert_contains "$(cat "$log")" "alpha.jsonl" || { echo "no reason on the step's log: $(cat "$log")"; return 1; }
  assert_contains "$(cat "$log")" "not all looked at" || { echo "the step did not say it failed: $(cat "$log")"; return 1; }
}
