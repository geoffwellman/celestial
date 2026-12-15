# shellcheck shell=bash
# named-only: the dashboard's speed budgets (b108). Not a regression test: a measurement with its own
# job (ci.yml `speed`) and time limit (CEL_TEST_TIMEOUT). It runs only when named (tests/run.sh
# dash-speed.test.sh), never in the shards. Every screen cold (the server restarted before each one,
# so its first ask is the start's), every navigation and button warm, measured in a real browser
# against a scratch dashboard (tests/lib/dash-speed.mjs), held to tests/dash-speed.budgets.json. A
# screen or button over its budget fails the run.
#   SPEED_ROOT   the checkout whose dashboard is measured (default this one; a before table names another)
#   SPEED_FROM   an older checkout that saves the copies: the first open after an install is measured too
#   SPEED_OUT    where the run keeps its tables and JSON
#   SPEED_WIDTHS, SPEED_REPS  desktop,phone and 3 by default
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/ports.sh"
source "$CEL_ROOT/tests/lib/fake-units.sh"
source "$CEL_ROOT/tests/lib/dash-speed-fixture.sh"
rt_fixture_install  # `cel decide` is the Rust runtime (lib/rt.sh)

test_dash_speed_every_screen_and_button_is_within_its_budget() {
  T="$(mktemp -d)"
  trap '_speed_down' EXIT
  local port reps widths root rc=0 budget
  reps="${SPEED_REPS:-3}"
  widths="${SPEED_WIDTHS:-desktop,phone}"
  root="${SPEED_ROOT:-$CEL_ROOT}"
  budget="$CEL_ROOT/tests/dash-speed.budgets.json"
  port_reserve port
  dash_speed_fixture "$T" "$port" || { echo "the scratch dashboard fixture did not lay out"; _speed_down; return 1; }
  dash_speed_start "$root" "$T" "$port" || { echo "the scratch dashboard did not start"; _speed_down; return 1; }
  # cold: every screen is the first ask after a server start, from the copies the start has
  /usr/bin/timeout 2400 node "$CEL_ROOT/tests/lib/dash-speed.mjs" "http://127.0.0.1:$port" \
    --reps "$reps" --widths "$widths" --only screens --serve "$T/serve" --root "$root" \
    --budget "$budget" --json "$T/cold.json" > "$T/cold.out" 2>&1 || rc=$?
  # warm: navigation and every button, on a server that has answered
  /usr/bin/timeout 2400 node "$CEL_ROOT/tests/lib/dash-speed.mjs" "http://127.0.0.1:$port" \
    --reps "$reps" --widths "$widths" --only nav,buttons \
    --budget "$budget" --json "$T/warm.json" > "$T/warm.out" 2>&1 || rc=$?
  echo "cold: every screen, the server started before it"; cat "$T/cold.out"
  echo "warm: navigation and every button"; cat "$T/warm.out"
  # the first open after an install: the older checkout saves the copies, this one starts from them
  if [ -n "${SPEED_FROM:-}" ]; then
    /usr/bin/timeout 2400 node "$CEL_ROOT/tests/lib/dash-speed.mjs" "http://127.0.0.1:$port" \
      --reps "$reps" --widths desktop --only first-open --serve "$T/serve" --root "$root" --from "$SPEED_FROM" \
      --budget "$budget" --json "$T/first.json" > "$T/first.out" 2>&1 || rc=$?
    echo "first open after an install: a server on $SPEED_FROM saved the copies, this build starts from them"; cat "$T/first.out"
  fi
  if [ -n "${SPEED_OUT:-}" ]; then mkdir -p "$SPEED_OUT" && cp "$T"/*.json "$T"/*.out "$SPEED_OUT"/; fi
  _speed_down
  [ "$rc" -eq 0 ] || { echo "a screen or button is over its budget, or was not pressed (see above)"; return 1; }
}

_speed_down() {
  [ -n "${T:-}" ] && dash_speed_stop "$T"
  [ -n "${T:-}" ] && rm -rf "$T"
  T=""; trap - EXIT
}
