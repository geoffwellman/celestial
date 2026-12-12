# shellcheck shell=bash
# The real Rust runtime, installed for one test: tests/run.sh builds (or takes
# the box's matching `current`), verifies and copies the binaries into its own
# directory and names the `cel` by CEL_SUITE_RT_BIN. rt_fixture_install links
# that set into this test's $XDG_DATA_HOME/cel/bin/<HEAD>/ and points
# `current` at it - the layout `cel update` leaves - so the test calls a
# ported command through bin/cel exactly as a user does. Nothing outside the
# test's own XDG_DATA_HOME is written.
#
# Every file is sourced first in the run's shared XDG homes, several at once,
# so this runs concurrently on the same folder. `ln -sfn` is unlink-then-
# symlink and two of them race ("Already exists"); each link is made under a
# name of this process's own and renamed into place, which is atomic.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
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
    _rt_fixture_link "$src/$b" "$dir/$b" || return 1
  done
  _rt_fixture_link "$head" "$XDG_DATA_HOME/cel/bin/current"
}
_rt_fixture_link() { # <target> <link>
  local tmp="${2%/*}/.${2##*/}.$BASHPID"
  ln -sfn "$1" "$tmp" && mv -fT "$tmp" "$2" || { rm -f "$tmp"; return 1; }
}
