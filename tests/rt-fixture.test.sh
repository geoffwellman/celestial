# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

# tests/run.sh sources every file in the run's shared XDG homes, several at
# once: rt_fixture_install then runs concurrently on one folder and must
# never fail ("ln: ... cel-watchdog: Already exists") nor leave a stray link.
test_rt_fixture_install_is_safe_to_run_concurrently_on_one_folder() {
  local t b i j rc head
  t="$(mktemp -d)"; mkdir -p "$t/rt"
  for b in cel cel-watchdog cel-agent; do printf '#!/bin/sh\n' > "$t/rt/$b"; chmod +x "$t/rt/$b"; done
  head="$(git -C "$CEL_ROOT" rev-parse HEAD)"
  for ((i=0; i<20; i++)); do
    for ((j=0; j<8; j++)); do
      ( CEL_SUITE_RT_BIN="$t/rt/cel" XDG_DATA_HOME="$t/data"; rt_fixture_install 2>>"$t/err" || echo fail >> "$t/fails" ) &
    done
    wait
  done
  rc=0; [ ! -e "$t/fails" ] || rc=1
  [ "$rc" = 0 ] || { echo "concurrent installs failed: $(head -3 "$t/err")"; rm -rf "$t"; return 1; }
  for b in cel cel-watchdog cel-agent; do
    assert_eq "$(readlink "$t/data/cel/bin/$head/$b")" "$t/rt/$b" || { rm -rf "$t"; return 1; }
  done
  assert_eq "$(readlink "$t/data/cel/bin/current")" "$head" || { rm -rf "$t"; return 1; }
  assert_eq "$(find "$t/data" -name '.*' | wc -l)" 0 || { echo "stray temporary links"; rm -rf "$t"; return 1; }
  rm -rf "$t"
}

# Each test file is sourced in its own pid namespace, so two installing at once can have the same pid: a
# neighbour that takes away the file named after our pid must not fail this install.
test_rt_fixture_link_does_not_share_a_pid_named_file() {
  local T; T="$(mktemp -d)"
  ln() { command ln "$@" && command rm -f "$T/.cel.$BASHPID"; }
  local out rc=0; out="$(_rt_fixture_link target "$T/cel" 2>&1)" || rc=$?
  unset -f ln
  assert_eq "$rc $out" "0 " || { rm -rf "$T"; return 1; }
  assert_eq "$(readlink "$T/cel")" "target" || { rm -rf "$T"; return 1; }
  assert_eq "$(ls -A "$T")" "cel" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
