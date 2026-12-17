# shellcheck shell=bash
# Bots: config check, guard, rounds with a fake runtime and gateway, housekeeper, templates.
test_bots_config_guard_rounds_and_templates() {
  node --test "$CEL_ROOT/tests/bots.test.mjs"
}
