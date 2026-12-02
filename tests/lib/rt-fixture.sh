# shellcheck shell=bash
# The real Rust runtime, installed for one test: tests/run.sh builds (or takes
# the box's matching `current`), verifies and copies the binaries into its own
# directory and names the `cel` by CEL_SUITE_RT_BIN. rt_fixture_install links
# that set into this test's $XDG_DATA_HOME/cel/bin/<HEAD>/ and points
# `current` at it - the layout `cel update` leaves - so the test calls a
# ported command through bin/cel exactly as a user does. Nothing outside the
# test's own XDG_DATA_HOME is written.
rt_fixture_install() {
  local head dir src b
  if [ ! -x "${CEL_SUITE_RT_BIN:-}" ]; then
    echo "rt_fixture_install: no built runtime - CEL_SUITE_RT_BIN is unset (tests/run.sh sets it when cargo can build rust/)" >&2
    return 1
  fi
  head="$(git -C "$CEL_ROOT" rev-parse HEAD)" || return 1
  src="${CEL_SUITE_RT_BIN%/*}"
  dir="$XDG_DATA_HOME/cel/bin/$head"
  mkdir -p "$dir" || return 1
  for b in cel cel-watchdog cel-agent; do
    ln -sfn "$src/$b" "$dir/$b" || return 1
  done
  ln -sfn "$head" "$XDG_DATA_HOME/cel/bin/current"
}
