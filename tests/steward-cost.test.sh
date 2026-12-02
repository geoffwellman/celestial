# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward.sh"

# What a tick costs - each step's `steward step <name> <ms>ms` line on stderr,
# and a failing step's status ending the tick - is the Rust tick's
# (rust/crates/cel-steward), checked through `cel steward` in
# tests/steward.test.sh: test_steward_tick_logs_each_step_on_stderr and
# test_steward_tick_ends_at_a_failing_step.

# What the tick does with a stamp-gated step (rust/crates/cel-steward,
# Tick::run): asks _steward_every_due, runs the step, and records it with
# _steward_every_done only when it succeeded.
_cost_every() { # <name> <cmd...>
  local name="$1" rc=0; shift
  _steward_every_due "$name" || return 0
  "$@" || rc=$?
  [ "$rc" -ne 0 ] || _steward_every_done "$name"
  return "$rc"
}

# The stamp-gated hygiene steps run on the first tick, are skipped inside
# their interval, and say so, and run again once it has passed.
test_steward_every_runs_first_then_after_its_interval() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/state" _STEWARD_HYGIENE_SECS=1800 out
  _cost_count() { printf 'x' >> "$T/runs"; }
  out="$(_cost_every hygiene _cost_count 2>&1)"
  assert_eq "$(cat "$T/runs" 2>/dev/null)" "x" || { echo "the first tick did not run it"; rm -rf "$T"; return 1; }
  [[ "$out" != *skipped* ]] || { echo "a step that ran said it was skipped: $out"; rm -rf "$T"; return 1; }
  out="$(_cost_every hygiene _cost_count 2>&1)"
  assert_eq "$(cat "$T/runs")" "x" || { echo "ran again inside its interval"; rm -rf "$T"; return 1; }
  assert_eq "$out" "steward step hygiene skipped (runs every 1800s)" || { rm -rf "$T"; return 1; }
  # another step's stamp is its own
  _cost_every other _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xx" || { rm -rf "$T"; return 1; }
  # the interval passes
  printf 'hygiene %s\nother %s\n' "$((EPOCHSECONDS - 1801))" "$EPOCHSECONDS" > "$T/state.every"
  _cost_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xxx" || { echo "did not run after its interval"; rm -rf "$T"; return 1; }
  _cost_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xxx" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A stamp that cannot be kept never silences a step.
test_steward_every_runs_when_the_stamp_cannot_be_written() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/missing/dir/state" _STEWARD_HYGIENE_SECS=1800
  : > "$T/missing"   # a file where the directory would be
  _cost_count() { printf 'x' >> "$T/runs"; }
  _cost_every hygiene _cost_count 2>/dev/null
  _cost_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xx" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A stamp dated in the future (a clock that stepped back) never skips a step.
test_steward_every_runs_past_a_future_stamp() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/state" _STEWARD_HYGIENE_SECS=1800
  _cost_count() { printf 'x' >> "$T/runs"; }
  printf 'hygiene %s\n' "$((EPOCHSECONDS + 30 * 86400))" > "$T/state.every"
  _cost_every hygiene _cost_count 2>/dev/null
  assert_eq "$(cat "$T/runs" 2>/dev/null)" "x" || { echo "a future stamp skipped the step"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The stamp is written only after the step succeeded: asking whether it is
# due never stamps it, so one that failed (never marked done) runs again on
# the next tick.
test_steward_every_reruns_a_failed_step_next_tick() {
  local T; T="$(mktemp -d)"
  local _STEWARD_STATE="$T/state" _STEWARD_HYGIENE_SECS=1800 rc=0
  _cost_fail() { printf 'x' >> "$T/runs"; return 2; }
  _cost_every hygiene _cost_fail 2>/dev/null || rc=$?
  assert_eq "$rc" 2 || { rm -rf "$T"; return 1; }
  _cost_every hygiene _cost_fail 2>/dev/null || true
  assert_eq "$(cat "$T/runs")" "xx" || { echo "a failed step was stamped"; rm -rf "$T"; return 1; }
  _cost_ok() { printf 'y' >> "$T/runs"; }
  _cost_every hygiene _cost_ok 2>/dev/null
  _cost_every hygiene _cost_ok 2>/dev/null
  assert_eq "$(cat "$T/runs")" "xxy" || { echo "a succeeded step was not stamped"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
