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

# DASH_SPEED_REPS (default 1), DASH_SPEED_BUDGET (default the file) and DASH_SPEED_JSON let a red proof name another
# budget or keep the samples.
test_speed_buttons_hold_their_ceilings() {
  _speed_box || return 1
  node "$CEL_ROOT/tests/lib/dash-speed.mjs" --box "$T/box" --port 0 --reps "${DASH_SPEED_REPS:-1}" --views laptop --temps first --only buttons --shared-profile \
    --budget "${DASH_SPEED_BUDGET:-$BUDGET_FILE}" --json "${DASH_SPEED_BUTTONS_JSON:-$T/buttons.json}" > "$T/buttons.md"
}
