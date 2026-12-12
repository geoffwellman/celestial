# shellcheck shell=bash
# THE TEST HELPERS RUN ONLY UNDER THE SUITE. A helper in tests/lib that a test sources
# begins with this line, before any of its own code:
#   [ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
# A helper run as a program (CI's build steps, a by-hand sample) is its own tool, and
# the first test skips the line for it. Sourced by a test that tests/run.sh started,
# this file does nothing else. Sourced anywhere else - a probe a builder ran by hand,
# a process a test detached with setsid - it returns 2 and the helper defines nothing:
# the helpers act on the box, and one sourced by hand once launched three real product
# sessions in the box's Rex (2026-12-12). The proof is lib/common.sh's cel_under_suite,
# the ancestry check every other under-suite seam uses, not an inherited variable.
source "${BASH_SOURCE[0]%/*}/../../lib/common.sh"
if ! cel_under_suite; then
  printf '%s: a test helper refuses to run outside the suite (it was sourced by hand), so nothing was defined. Source it from a test that /bin/bash tests/run.sh runs.\n' "${BASH_SOURCE[1]##*/}" >&2
  return 2
fi
