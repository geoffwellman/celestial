# shellcheck shell=bash
# The dashboard's buttons on the fixture box (b108): one new-profile press per button on the laptop view, its visible and
# confirmed times held to the ceilings in the budget file (3 times the budgets of b108). The measurement is
# tests/lib/dash-speed.mjs.
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/fake-units.sh"

BUDGET_FILE="$CEL_ROOT/tests/lib/dash-speed-budget.json"

_speed_box() {
  T="$(mktemp -d)"
  mkdir -p "$T/box"
  node "$CEL_ROOT/tests/lib/dash-fixture-box.mjs" "$T/box" >/dev/null || return 1
  export DASH_SPEED_UNITS="$T/units"; fake_units_install "$T/box/bin" "$DASH_SPEED_UNITS"
  export XDG_DATA_HOME="$T/box/home/.local/share"
  rt_fixture_install || return 1
}

# DASH_SPEED_REPS (default 1), DASH_SPEED_BUDGET (default the file), DASH_SPEED_BUTTONS_JSON (the samples) and DASH_SPEED_BUTTONS
# (a comma list of button ids: a run of some, for a red proof) let a red proof name another budget, keep the samples or pick buttons.
# DASH_SPEED_STANDIN_DELAY_MS makes each stand-in's answer wait that long (see dash-speed-standin.mjs).
test_speed_buttons_hold_their_ceilings() {
  _speed_box || return 1
  local only=() rc=0 want
  [ -z "${DASH_SPEED_BUTTONS:-}" ] || only=(--buttons "$DASH_SPEED_BUTTONS")
  node "$CEL_ROOT/tests/lib/dash-speed.mjs" --box "$T/box" --port 0 --reps "${DASH_SPEED_REPS:-1}" --views laptop --temps first --only buttons --shared-profile \
    --budget "${DASH_SPEED_BUDGET:-$BUDGET_FILE}" --json "${DASH_SPEED_BUTTONS_JSON:-$T/buttons.json}" "${only[@]}" > "$T/buttons.md" || rc=$?
  # the stand-ins answer only the calls the timed buttons make: a call they refuse is written down, and fails the test
  if [ -s "$T/box/fixtures/standin-refused.log" ]; then
    echo "the cel stand-ins were sent calls they refuse:"; cat "$T/box/fixtures/standin-refused.log"; return 1
  fi
  # and each of the four restart, land, stop and save made its call when every button is run
  if [ -z "${DASH_SPEED_BUTTONS:-}" ]; then
    for want in "agent start orchestrator" "pr land " "serve stop widget-demo" "subagents set plan claude-opus-5-5"; do
      grep -q "^$want" "$T/box/fixtures/standin-calls.log" || { echo "no call of the stand-ins begins: $want"; rc=1; }
    done
  fi
  return $rc
}

# The stand-ins answer the four calls the buttons make, with cel's words and status, and refuse any other argument of those verbs.
# The fixture box's cel wrapper sends these verbs to them. Their neighbours (subagents unset, serve preview without --stop,
# agent stop) still reach the box's real cel, on the fixture's own state; no timed button sends one.
test_speed_stand_ins_refuse_any_other_call() {
  _speed_box || return 1
  local fx="$T/box/fixtures" cel="$T/box/bin/cel" ref out rc
  local stand=(env FX="$fx" CEL_NODE="$(command -v node)" CEL_STANDIN="$CEL_ROOT/tests/lib/dash-speed-standin.mjs")
  rc=0; out="$("${stand[@]}" "$cel" serve preview alpha#1 --stop 2>&1)" || rc=$?
  assert_eq "$rc" 2; assert_contains "$(cat "$fx/standin-refused.log")" "serve preview alpha#1 --stop"
  rc=0; out="$("${stand[@]}" "$cel" subagents set plan claude-opus-5-5 --check --json 2>&1)" || rc=$?
  assert_eq "$rc" 2; assert_contains "$out" "refused"
  rc=0; out="$("${stand[@]}" "$cel" pr land widget#999 --workspace alpha 2>&1)" || rc=$?
  assert_eq "$rc" 2; assert_contains "$(cat "$fx/standin-refused.log")" "pr land widget#999"
  # an approved PR lands with cel's words, and the call is written down; nothing else is
  ref="$(jq -r '[.[] | select(.state == "approved")][0].ref' "$fx/approvals.json")"
  out="$("${stand[@]}" "$cel" pr land "$ref" --workspace alpha 2>&1)"; rc=$?
  assert_eq "$rc" 0; assert_contains "$out" "landed $ref on alpha/"
  assert_contains "$(cat "$fx/standin-calls.log")" "pr land $ref --workspace alpha"
}
