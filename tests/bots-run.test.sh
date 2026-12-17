# shellcheck shell=bash
# Bots that run: when a bot is due, one pass, the owner's verbs, the guard (b163).
test_bots_run_schedule_tick_verbs_and_guard() {
  node --test "$CEL_ROOT/tests/bots-run.test.mjs"
}
