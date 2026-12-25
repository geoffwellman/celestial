# shellcheck shell=bash
# The dashboard's speed on the fixture box (b108): every route and button is listed (coverage), the fixture is the owner's
# box size as the dashboard reads it, the budget rules hold, and the screens hold their budgets (bytes, requests before
# first content, first content's time ceiling). The buttons are in tests/dash-speed-buttons.test.sh.
# The measurement is tests/lib/dash-speed.mjs; the budgets are one file, tests/lib/dash-speed-budget.json (how to change
# them is in it). Each test has the suite's own 120 s limit.
#
# THE TABLE: test_speed_writes_the_table runs only when DASH_SPEED_TABLE names the markdown file to write (with
# DASH_SPEED_TEMPS, DASH_SPEED_REPS, DASH_SPEED_VIEWS, DASH_SPEED_ONLY and DASH_SPEED_JSON). CI does not set it; it is
# run by name, with CEL_TEST_TIMEOUT raised: /bin/bash tests/run.sh speed_writes_the_table.
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/fake-units.sh"

BUDGET_FILE="$CEL_ROOT/tests/lib/dash-speed-budget.json"

# A fixture box for this test, with the runtime installed into its own XDG folder (what cel update leaves), and the
# stand-in for systemd that lets the measured server be the owner's dashboard (asTheDashboard in dash-speed.mjs).
_speed_box() {
  T="$(mktemp -d)"
  mkdir -p "$T/box"
  node "$CEL_ROOT/tests/lib/dash-fixture-box.mjs" "$T/box" >/dev/null || return 1
  export DASH_SPEED_UNITS="$T/units"; fake_units_install "$T/box/bin" "$DASH_SPEED_UNITS"
  export XDG_DATA_HOME="$T/box/home/.local/share"
  rt_fixture_install || return 1
}

test_speed_every_route_and_button_is_measured_or_named() {
  local out
  out="$(node "$CEL_ROOT/tests/lib/dash-speed-coverage.mjs" "$CEL_ROOT" 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "routes measured"
}

# A new button is found whatever it says: one with a label some other screen already has, one with no fixed label, a switch.
test_speed_a_new_button_is_a_gap_whatever_its_label() {
  T="$(mktemp -d)"
  mkdir -p "$T/tools/dash/app" "$T/tests/lib"
  cp -r "$CEL_ROOT/tools/dash/app/src" "$T/tools/dash/app/src"
  cp "$CEL_ROOT/tools/dash/server.mjs" "$T/tools/dash/"
  cp "$CEL_ROOT/tests/lib/dash-speed-controls.json" "$T/tests/lib/"
  local screen="$T/tools/dash/app/src/screens/Hosts.tsx" new out rc
  cp "$screen" "$T/kept.tsx"
  node "$CEL_ROOT/tests/lib/dash-speed-coverage.mjs" "$T" >/dev/null || return 1
  for new in '<Button onClick={() => void post("/api/v2/act")}>Save</Button>' '<button onClick={() => void post("/api/v2/act")}>{name}</button>' \
             '<Switch aria-label={`Use ${name}`} checked={on} onCheckedChange={flip}><SwitchThumb /></Switch>'; do
    { cat "$T/kept.tsx"; printf 'export const Probe = () => %s\n' "$new"; } > "$screen"
    rc=0; out="$(node "$CEL_ROOT/tests/lib/dash-speed-coverage.mjs" "$T" 2>&1)" || rc=$?
    assert_eq "$rc" 1; assert_contains "$out" "screens/Hosts.tsx: button"
  done
}

test_speed_box_is_the_owners_size_as_the_dashboard_reads_it() {
  _speed_box || return 1
  local out
  out="$(node "$CEL_ROOT/tests/lib/dash-speed-counts.mjs" --box "$T/box" 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" '"backlog_open":55'
  assert_contains "$out" '"open_prs":190'
  assert_contains "$out" '"decisions":30'
  assert_contains "$out" '"skills_learned":1700'
}

test_speed_budget_rules_turn_red_only_over_the_margin() {
  local out
  out="$(node "$CEL_ROOT/tests/lib/dash-speed-unit.mjs" 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "ok"
}

# The CI check, screens: one new-profile load per screen on the laptop view (a shared profile, so the check fits its
# time), held to the budget file. DASH_SPEED_REPS (default 1), DASH_SPEED_BUDGET (default the file) and DASH_SPEED_JSON
# let a red proof name another budget or keep the samples.
test_speed_screens_hold_their_budgets() {
  _speed_box || return 1
  node "$CEL_ROOT/tests/lib/dash-speed.mjs" --box "$T/box" --port 0 --reps "${DASH_SPEED_REPS:-1}" --views laptop --temps first --only screens --shared-profile \
    --budget "${DASH_SPEED_BUDGET:-$BUDGET_FILE}" --json "${DASH_SPEED_JSON:-$T/screens.json}" > "$T/screens.md"
}

# The table for the brief (see the header). DASH_SPEED_BUTTONS names some buttons only (a comma list, as in dash-speed-buttons.test.sh).
test_speed_writes_the_table() {
  [ -n "${DASH_SPEED_TABLE:-}" ] || return 0
  _speed_box || return 1
  local only=()
  [ -z "${DASH_SPEED_BUTTONS:-}" ] || only=(--buttons "$DASH_SPEED_BUTTONS")
  node "$CEL_ROOT/tests/lib/dash-speed.mjs" --box "$T/box" --port 0 --reps "${DASH_SPEED_REPS:-5}" \
    --views "${DASH_SPEED_VIEWS:-laptop,phone}" --temps "${DASH_SPEED_TEMPS:-cold,first,warm}" --only "${DASH_SPEED_ONLY:-screens,buttons}" \
    --json "${DASH_SPEED_JSON:-$T/speed.json}" --md "$DASH_SPEED_TABLE" "${only[@]}" > /dev/null
}
