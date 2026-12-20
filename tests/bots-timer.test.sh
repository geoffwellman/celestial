# shellcheck shell=bash
# The bots' own timer (b163, host slice 2): `cel bot tick` every minute, with the PR events looked for first, on a
# timer of its own beside the steward's - never inside a tick, never under the tick's claim. systemctl is a stub on a
# prepended PATH that logs argv; nothing here touches the live user manager.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward.sh"

_bt_setup() {
  T="$(mktemp -d)"
  export CEL_SYSTEMD_DIR="$T/units"; mkdir -p "$CEL_SYSTEMD_DIR" "$T/bin"
  cat > "$T/bin/systemctl" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BT_LOG"
S
  chmod +x "$T/bin/systemctl"
  export BT_LOG="$T/log" PATH="$T/bin:$PATH"
}
_bt_teardown() { rm -rf "$T"; }
_bt_tick_units() { # an installed, current tick and gc and labels
  local d="$CEL_SYSTEMD_DIR"
  steward_timer_unit 5 > "$d/cel-steward.timer"
  steward_service_unit > "$d/cel-steward.service"; steward_failed_unit > "$d/cel-steward-failed.service"
  steward_gc_timer_unit 5 > "$d/cel-steward-gc.timer"
  steward_gc_service_unit > "$d/cel-steward-gc.service"; steward_gc_failed_unit > "$d/cel-steward-gc-failed.service"
  steward_labels_timer_unit 3600 > "$d/cel-steward-labels.timer"
  steward_labels_service_unit > "$d/cel-steward-labels.service"; steward_labels_failed_unit > "$d/cel-steward-labels-failed.service"
}

# EVERY MINUTE, ON ITS OWN, NEVER IN A TICK: the service looks for PR events (a look that fails does not stop the pass)
# and then runs one pass of the bots; it takes no steward claim and is no steward step, so a long round never holds a
# tick back, and two passes never overlap (systemd starts none while one runs; `cel bot tick` exits busy beside one run
# by hand). The timer rearms in any manager, as the tick's does.
test_bots_timer_runs_a_pass_every_minute_outside_the_tick() {
  local u t
  u="$(steward_bots_service_unit)"; t="$(steward_bots_timer_unit)"
  assert_contains "$u" "node \"$CEL_ROOT/tools/bots/prwatch.mjs\" || true; exec \"$CEL_ROOT/bin/cel\" bot tick'" || return 1
  assert_contains "$u" "OnFailure=cel-steward-bots-failed.service" || return 1
  case "$u" in *"--step"*|*"--wait"*|*CEL_STEWARD_CLAIM_WAIT*) echo "the bots pass is under the tick's claim:"; echo "$u"; return 1 ;; esac
  assert_contains "$t" "OnUnitActiveSec=1min" || return 1
  local f; f="$(mktemp)"; printf '%s' "$t" > "$f"
  steward_timer_rearms "$f" || { echo "the bots timer does not rearm after a manager restart"; rm -f "$f"; return 1; }
  rm -f "$f"
}

# BESIDE AN INSTALLED TICK, `cel update` (doctor) WRITES THE BOTS' UNITS: reloaded, enabled and started; run again,
# nothing is written. With no tick installed, nothing at all - a box without a steward runs no bots either.
test_upgrade_writes_bots_timer_beside_a_tick_and_only_then() {
  _bt_setup
  local d="$CEL_SYSTEMD_DIR" out
  out="$(steward_bots_timer_upgrade)" || { echo "upgrade failed: $out"; _bt_teardown; return 1; }
  assert_eq "$out" "" || { _bt_teardown; return 1; }
  assert_eq "$(ls -A "$d")" "" || { _bt_teardown; return 1; }
  _bt_tick_units
  out="$(steward_bots_timer_upgrade)" || { echo "upgrade failed: $out"; _bt_teardown; return 1; }
  assert_eq "$out" "wrote $d/cel-steward-bots.service, $d/cel-steward-bots.timer and $d/cel-steward-bots-failed.service so the bots run on their own timer, every minute" \
    || { _bt_teardown; return 1; }
  assert_eq "$(cat "$d/cel-steward-bots.service")" "$(steward_bots_service_unit)" || { _bt_teardown; return 1; }
  assert_eq "$(cat "$BT_LOG")" "$(printf -- '--user daemon-reload\n--user enable cel-steward-bots.timer\n--user restart cel-steward-bots.timer')" \
    || { _bt_teardown; return 1; }
  : > "$BT_LOG"
  assert_eq "$(steward_bots_timer_upgrade)" "" || { _bt_teardown; return 1; }
  assert_eq "$(cat "$BT_LOG")" "" || { _bt_teardown; return 1; }
  # the tick's own upgrade is untouched by the bots' units
  assert_eq "$(steward_timer_upgrade)" "" || { _bt_teardown; return 1; }
  # a unit that runs another checkout's cel is rewritten
  sed -i "s#$CEL_ROOT#/elsewhere/celestial#g" "$d/cel-steward-bots.service"
  out="$(steward_bots_timer_upgrade)" || { _bt_teardown; return 1; }
  assert_contains "$out" "rewrote $d/cel-steward-bots.service" || { _bt_teardown; return 1; }
  assert_eq "$(cat "$d/cel-steward-bots.service")" "$(steward_bots_service_unit)" || { _bt_teardown; return 1; }
  _bt_teardown
}

# `cel steward --install` STARTS THE BOTS' TIMER WITH THE TICK'S, and --remove takes it away with the rest.
test_install_starts_the_bots_timer_and_remove_takes_it() {
  _bt_setup
  local d="$CEL_SYSTEMD_DIR" out rc=0 u
  out="$(_steward_install 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _bt_teardown; return 1; }
  for u in cel-steward-bots.service cel-steward-bots.timer cel-steward-bots-failed.service; do
    [ -e "$d/$u" ] || { echo "no $u: $out"; _bt_teardown; return 1; }
  done
  assert_contains "$(cat "$BT_LOG")" "--user enable --now cel-steward-bots.timer" || { _bt_teardown; return 1; }
  assert_contains "$out" "bots timer installed - every minute" || { _bt_teardown; return 1; }
  : > "$BT_LOG"
  rc=0; out="$(_steward_install --remove 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _bt_teardown; return 1; }
  assert_eq "$(ls -A "$d")" "" || { _bt_teardown; return 1; }
  assert_contains "$(cat "$BT_LOG")" "--user disable --now cel-steward-bots.timer" || { _bt_teardown; return 1; }
  _bt_teardown
}

# THREE FAILED PASSES IN A ROW FILE ONE NOTICE; a pass that succeeds clears the count.
test_bots_timer_counts_failed_passes() {
  _bt_setup
  local u f failed post s
  u="$(steward_bots_service_unit)"; f="$(steward_bots_failed_unit)"
  _steward_timer_notice() { printf '%s|%s\n' "$1" "$2" >> "$T/notices"; }
  failed="$(sed -n "s/.* steward failed \([^']*\)'.*/\1/p" <<<"$f")"
  post="$(sed -n 's/^ExecStopPost=-//p' <<<"$u")"; post="${post//%S/$T/state}"; post="${post//\$\$/\$}"
  for s in 1 1 1 0; do
    # shellcheck disable=SC2086 # its counter file and its name
    [ "$s" = 0 ] || cmd_steward_failed ${failed//%S/$T/state}
    ( export EXIT_STATUS="$s"; eval "$post" )
  done
  assert_eq "$(wc -l < "$T/notices" | tr -d ' ')" 1 || { _bt_teardown; return 1; }
  assert_contains "$(cat "$T/notices")" "steward-bots-failing|steward: its last 3 bots passes failed in a row" || { _bt_teardown; return 1; }
  [ ! -e "$T/state/cel/steward-bots-failures" ] || { echo "a pass that succeeded left the count"; _bt_teardown; return 1; }
  _bt_teardown
}
