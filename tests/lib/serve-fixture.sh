# shellcheck shell=bash
# A fake process the serve scan (lib/serve.sh) sees alive: its stat, with a
# start time, under $CEL_SERVE_PROC_ROOT. The scan reports a listed pid only
# while the start time it lists it with is still the pid's own, so a fixture
# row's pid must be alive in the fake /proc. An existing stat is kept.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
serve_fixture_alive() { # <pid...>
  local p
  for p; do
    mkdir -p "$CEL_SERVE_PROC_ROOT/$p"
    [ -e "$CEL_SERVE_PROC_ROOT/$p/stat" ] \
      || printf '%s (x) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 100 0 0\n' "$p" > "$CEL_SERVE_PROC_ROOT/$p/stat"
  done
}
