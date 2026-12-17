# shellcheck shell=bash
# The Pull requests screen's visuals and checks (tools/dash/pulls.mjs, forge.mjs), against real files, symlinks, git and HTTP.
test_pull_request_visuals_checks_and_summaries_are_bounded_to_the_pr() {
  node --test "$CEL_ROOT/tests/pulls-media.test.mjs"
}
