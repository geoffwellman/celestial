# shellcheck shell=bash
# The steward timer's unit text and the doctor verdict on its last tick.
# systemctl is a stub on a prepended PATH that logs argv and prints canned
# `show` output; nothing here touches the live user manager.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward_timer.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"   # `cel steward --install` is the runtime's

_st_setup() {
  T="$(mktemp -d)"
  export CEL_SYSTEMD_DIR="$T/units"; mkdir -p "$CEL_SYSTEMD_DIR" "$T/bin"
  cat > "$T/bin/systemctl" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ST_LOG"
case "$*" in *show*) cat "$ST_SHOW" 2>/dev/null ;; esac
S
  chmod +x "$T/bin/systemctl"
  export ST_LOG="$T/log" ST_SHOW="$T/show" PATH="$T/bin:$PATH"
  export CEL_STEWARD_NOW="$(date -d '2026-10-03 09:00:00' +%s)"
}
_st_teardown() { rm -rf "$T"; }

# A legacy unit: monotonic triggers only, so none survives a manager restart.
_st_old_timer() {
  printf '[Timer]\nOnBootSec=2min\nOnUnitActiveSec=5min\nPersistent=true\n' > "$1"
}

test_generated_timer_fires_in_a_manager_that_never_ran_the_service() {
  _st_setup
  steward_timer_unit 5 > "$T/new.timer"; _st_old_timer "$T/old.timer"
  steward_timer_rearms "$T/new.timer"
  assert_fails steward_timer_rearms "$T/old.timer"
  assert_eq "$(steward_timer_interval "$T/new.timer")" "5"
  _st_teardown
}

test_generated_timer_keeps_the_requested_interval() {
  _st_setup
  steward_timer_unit 7 > "$T/t.timer"
  assert_eq "$(steward_timer_interval "$T/t.timer")" "7"
  _st_teardown
}

test_upgrade_rewrites_a_timer_that_cannot_rearm_and_reloads() {
  _st_setup
  _st_old_timer "$CEL_SYSTEMD_DIR/cel-steward.timer"
  assert_contains "$(steward_timer_upgrade)" "rewrote"
  steward_timer_rearms "$CEL_SYSTEMD_DIR/cel-steward.timer"
  assert_contains "$(cat "$ST_LOG")" "--user daemon-reload"
  # current unit: left alone
  : > "$ST_LOG"
  assert_eq "$(steward_timer_upgrade)" ""
  assert_eq "$(cat "$ST_LOG")" ""
  _st_teardown
}

test_doctor_fails_a_steward_last_tick_older_than_three_intervals() {
  _st_setup
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  printf 'LastTriggerUSec=Fri 2026-10-02 18:51:20 UTC\nNextElapseUSecRealtime=\n' > "$ST_SHOW"
  local out rc=0; out="$(TZ=UTC steward_timer_health)" || rc=$?
  assert_eq "$rc" "1"
  assert_contains "$out" "systemctl --user start cel-steward.service"
  _st_teardown
}

test_doctor_passes_a_fresh_steward_tick() {
  _st_setup
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  printf 'LastTriggerUSec=Sat 2026-10-03 08:58:00 UTC\nNextElapseUSecRealtime=Sat 2026-10-03 09:03:00 UTC\n' > "$ST_SHOW"
  export CEL_STEWARD_NOW="$(TZ=UTC date -d '2026-10-03 09:00:00' +%s)"
  local out; out="$(TZ=UTC steward_timer_health)"
  assert_contains "$out" "last tick 2m ago"
  _st_teardown
}

test_doctor_fails_a_timer_with_no_next_trigger() {
  _st_setup
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  export CEL_STEWARD_NOW="$(TZ=UTC date -d '2026-10-03 09:00:00' +%s)"
  printf 'LastTriggerUSec=Sat 2026-10-03 08:58:00 UTC\nNextElapseUSecRealtime=n/a\n' > "$ST_SHOW"
  assert_fails steward_timer_health
  _st_teardown
}

test_doctor_says_nothing_without_an_installed_timer() {
  _st_setup
  assert_eq "$(steward_timer_health)" ""
  _st_teardown
}

# What the live box reports: an all-monotonic timer leaves the realtime field
# empty and is armed all the same.
test_doctor_reads_a_monotonic_next_elapse_as_armed() {
  _st_setup
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  export CEL_STEWARD_NOW="$(TZ=UTC date -d '2026-10-03 09:00:00' +%s)"
  printf 'LastTriggerUSec=Sat 2026-10-03 08:58:00 UTC\nNextElapseUSecRealtime=\nNextElapseUSecMonotonic=1d 10h 50min\n' > "$ST_SHOW"
  assert_contains "$(TZ=UTC steward_timer_health)" "armed"
  _st_teardown
}

test_doctor_passes_an_armed_timer_that_has_not_ticked_yet() {
  _st_setup
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  printf 'LastTriggerUSec=n/a\nNextElapseUSecRealtime=\nNextElapseUSecMonotonic=1d 2h\n' > "$ST_SHOW"
  assert_contains "$(steward_timer_health)" "armed"
  _st_teardown
}

test_upgrade_fails_when_systemd_does_not_reload() {
  _st_setup
  _st_old_timer "$CEL_SYSTEMD_DIR/cel-steward.timer"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/systemctl"
  local out rc=0; out="$(steward_timer_upgrade)" || rc=$?
  assert_eq "$rc" "1"
  assert_contains "$out" "daemon-reload"
  _st_teardown
}

test_doctor_reads_a_tick_in_progress_as_armed() {
  _st_setup
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  export CEL_STEWARD_NOW="$(TZ=UTC date -d '2026-10-03 09:00:00' +%s)"
  printf 'LastTriggerUSec=Sat 2026-10-03 08:59:00 UTC\nNextElapseUSecRealtime=\nNextElapseUSecMonotonic=infinity\nSubState=running\n' > "$ST_SHOW"
  TZ=UTC steward_timer_health >/dev/null
  _st_teardown
}

# THREE FAILED TICKS IN A ROW FILE ONE NOTICE. The service names the counter
# (OnFailure=cel-steward-failed.service) and clears it after a tick that
# succeeds (ExecStartPost); `cel steward failed` counts, and only the third
# in a row says anything.
test_steward_service_counts_failures_and_clears_them_on_success() {
  _st_setup
  local s; s="$(steward_service_unit)"
  assert_contains "$s" "OnFailure=cel-steward-failed.service"
  assert_contains "$s" "ExecStartPost=-/bin/rm -f %S/cel/steward-failures"
  assert_contains "$(steward_failed_unit)" "steward failed %S/cel/steward-failures"
  _steward_timer_notice() { printf '%s|%s\n' "$1" "$2" >> "$T/notices"; }
  cmd_steward_failed "$T/state/cel/steward-failures"
  cmd_steward_failed "$T/state/cel/steward-failures"
  [ ! -e "$T/notices" ] || { echo "a notice before the third failure"; _st_teardown; return 1; }
  cmd_steward_failed "$T/state/cel/steward-failures"
  cmd_steward_failed "$T/state/cel/steward-failures"
  assert_eq "$(wc -l < "$T/notices" | tr -d ' ')" 1 || { _st_teardown; return 1; }
  assert_contains "$(cat "$T/notices")" "steward-tick-failing|steward: its last 3 ticks failed in a row" || { _st_teardown; return 1; }
  # a success clears the count (the unit's ExecStartPost); three more file again
  rm -f "$T/state/cel/steward-failures"; : > "$T/notices"
  cmd_steward_failed "$T/state/cel/steward-failures"
  assert_eq "$(cat "$T/notices")" "" || { _st_teardown; return 1; }
  _st_teardown
}

# Runs a timer's service from its unit text as systemd would, the run ending
# with <status>: one that is no success (0, or what SuccessExitStatus names)
# starts its OnFailure unit (the failed unit's `cel steward failed <counter>
# <name>`), and ExecStopPost runs either way, EXIT_STATUS set.
_st_timer_run() { # <service unit text> <failed unit text> <exit status>
  local u="$1" f="$2" s="$3" post failed
  failed="$(sed -n "s/.* steward failed \([^']*\)'.*/\1/p" <<<"$f")"
  # shellcheck disable=SC2086 # its counter file and its name
  [[ " 0 $(sed -n 's/^SuccessExitStatus=//p' <<<"$u") " == *" $s "* ]] \
    || cmd_steward_failed ${failed//%S/$T/state}
  post="$(sed -n 's/^ExecStopPost=-//p' <<<"$u")"
  post="${post//%S/$T/state}"; post="${post//\$\$/\$}"
  [ -z "$post" ] || ( export EXIT_STATUS="$s"; eval "$post" )
}
_st_gc_run() { _st_timer_run "$1" "$(steward_gc_failed_unit)" "$2"; } # <gc service unit text> <exit status>

# A GC RUN THAT ONLY WAITED OUT THE CLAIM SKIPPED ITS SLOT (exit 75): it files
# no notice and leaves the count as it was; three real failures in a row
# still file one, and a run that succeeds clears the count. And it waits
# longer than a tick may run, so a timer's tick never makes it skip.
test_gc_service_counts_real_failures_not_a_skipped_slot() {
  _st_setup
  local u w; u="$(steward_gc_service_unit)"
  _steward_timer_notice() { printf '%s|%s\n' "$1" "$2" >> "$T/notices"; }
  _st_gc_run "$u" 1; _st_gc_run "$u" 75; _st_gc_run "$u" 75; _st_gc_run "$u" 1
  [ ! -e "$T/notices" ] || { echo "a skipped slot counted as a failure:"; cat "$T/notices"; _st_teardown; return 1; }
  _st_gc_run "$u" 1
  assert_eq "$(wc -l < "$T/notices" | tr -d ' ')" 1 || { _st_teardown; return 1; }
  assert_contains "$(cat "$T/notices")" "steward-gc-failing|steward: its last 3 gc runs failed in a row" || { _st_teardown; return 1; }
  _st_gc_run "$u" 0
  [ ! -e "$T/state/cel/steward-gc-failures" ] || { echo "a run that succeeded left the count"; _st_teardown; return 1; }
  : > "$T/notices"; _st_gc_run "$u" 1; _st_gc_run "$u" 1
  assert_eq "$(cat "$T/notices")" "" || { _st_teardown; return 1; }
  w="$(sed -n 's/^Environment=CEL_STEWARD_CLAIM_WAIT=//p' <<<"$u")"
  [ "${w:-0}" -gt "$(steward_service_unit | sed -n 's/^TimeoutStartSec=//p')" ] \
    || { echo "gc waits ${w:-300} s, less than a tick may run"; _st_teardown; return 1; }
  [ "$(sed -n 's/^TimeoutStartSec=//p' <<<"$u")" -gt "$w" ] || { echo "gc's wait does not fit its own timeout"; _st_teardown; return 1; }
  _st_teardown
}

# An installed service from before files nothing when ticks keep failing:
# doctor and update rewrite it, and write the counter's unit beside it.
test_upgrade_rewrites_a_service_without_its_failure_notice() {
  _st_setup
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  printf '[Unit]\nDescription=old\n[Service]\nExecStart=/bin/true\n' > "$CEL_SYSTEMD_DIR/cel-steward.service"
  assert_contains "$(steward_timer_upgrade)" "so three failed ticks in a row file a notice"
  assert_contains "$(cat "$CEL_SYSTEMD_DIR/cel-steward.service")" "OnFailure=cel-steward-failed.service"
  [ -e "$CEL_SYSTEMD_DIR/cel-steward-failed.service" ] || { echo "no failure unit"; _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user daemon-reload"
  : > "$ST_LOG"
  assert_eq "$(steward_timer_upgrade)" ""
  assert_eq "$(cat "$ST_LOG")" ""
  _st_teardown
}

# GC'S OWN TIMER IS INSTALLED, STARTED AND REMOVED WITH THE TICK'S, at the
# tick's interval: gc runs as often as it did inside every tick.
test_install_writes_gc_units_beside_the_tick_at_its_interval_and_remove_takes_both() {
  _st_setup
  local d="$CEL_SYSTEMD_DIR" out rc=0 u
  export XDG_DATA_HOME="$T/data"; rt_fixture_install || { _st_teardown; return 1; }
  out="$("$CEL_ROOT/bin/cel" steward --install --interval 7 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _st_teardown; return 1; }
  for u in cel-steward.service cel-steward.timer cel-steward-failed.service \
      cel-steward-gc.service cel-steward-gc.timer cel-steward-gc-failed.service; do
    [ -e "$d/$u" ] || { echo "no $u: $out"; _st_teardown; return 1; }
  done
  assert_eq "$(steward_timer_interval "$d/cel-steward.timer")" 7 || { _st_teardown; return 1; }
  assert_eq "$(steward_timer_interval "$d/cel-steward-gc.timer")" 7 || { _st_teardown; return 1; }
  steward_timer_rearms "$d/cel-steward-gc.timer" || { echo "gc's timer would not rearm"; _st_teardown; return 1; }
  assert_eq "$(cat "$d/cel-steward-gc.service")" "$(steward_gc_service_unit)" || { _st_teardown; return 1; }
  assert_contains "$(cat "$d/cel-steward-gc.service")" "exec \"$CEL_ROOT/bin/cel\" steward --step gc --wait'" || { _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user enable --now cel-steward-gc.timer" || { _st_teardown; return 1; }
  assert_contains "$out" "gc timer installed - every 7m, between ticks" || { _st_teardown; return 1; }
  : > "$ST_LOG"
  rc=0; out="$("$CEL_ROOT/bin/cel" steward --install --remove 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _st_teardown; return 1; }
  assert_eq "$(ls -A "$d")" "" || { _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user disable --now cel-steward-gc.timer" || { _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user disable --now cel-steward.timer" || { _st_teardown; return 1; }
  _st_teardown
}

# A BOX WITH THE TICK'S UNITS ONLY - current ones - gets gc's own beside them
# from `cel update` (it ends in doctor, which runs this): written at the
# tick's interval, the manager reloaded, gc's timer enabled and started, the
# tick's timer not restarted (that would move its next tick). Run again,
# nothing is written. A gc timer at another interval than the tick's is
# brought back to it. From a checkout that is not the installed plane,
# nothing is written.
test_upgrade_writes_gc_units_beside_a_tick_that_has_none() {
  _st_setup
  local d="$CEL_SYSTEMD_DIR" out rc=0
  steward_timer_unit 10 > "$d/cel-steward.timer"
  steward_service_unit > "$d/cel-steward.service"; steward_failed_unit > "$d/cel-steward-failed.service"
  CEL_INSTALLED_ROOT="$T/plane" steward_timer_upgrade >/dev/null || rc=$?
  assert_eq "$rc" 2 || { _st_teardown; return 1; }
  [ ! -e "$d/cel-steward-gc.timer" ] || { echo "a worktree checkout wrote gc's timer"; _st_teardown; return 1; }
  # the labels' units are current already: this test pins gc's upgrade alone (the labels' own upgrade is its test)
  steward_labels_service_unit > "$d/cel-steward-labels.service"; steward_labels_failed_unit > "$d/cel-steward-labels-failed.service"
  steward_labels_timer_unit 3600 > "$d/cel-steward-labels.timer"
  out="$(steward_timer_upgrade)" || { echo "upgrade failed: $out"; _st_teardown; return 1; }
  assert_eq "$out" "wrote $d/cel-steward-gc.service, $d/cel-steward-gc.timer and $d/cel-steward-gc-failed.service so gc runs on its own timer, between ticks" \
    || { _st_teardown; return 1; }
  assert_eq "$(steward_timer_interval "$d/cel-steward-gc.timer")" 10 || { _st_teardown; return 1; }
  assert_eq "$(cat "$d/cel-steward-gc.service")" "$(steward_gc_service_unit)" || { _st_teardown; return 1; }
  assert_eq "$(cat "$d/cel-steward-gc-failed.service")" "$(steward_gc_failed_unit)" || { _st_teardown; return 1; }
  assert_eq "$(cat "$ST_LOG")" "$(printf -- '--user daemon-reload\n--user enable cel-steward-gc.timer\n--user restart cel-steward-gc.timer')" \
    || { _st_teardown; return 1; }
  : > "$ST_LOG"
  assert_eq "$(steward_timer_upgrade)" "" || { _st_teardown; return 1; }
  assert_eq "$(cat "$ST_LOG")" "" || { _st_teardown; return 1; }
  steward_gc_timer_unit 5 > "$d/cel-steward-gc.timer"
  assert_contains "$(steward_timer_upgrade)" "rewrote $d/cel-steward-gc.service" || { _st_teardown; return 1; }
  assert_eq "$(steward_timer_interval "$d/cel-steward-gc.timer")" 10 || { _st_teardown; return 1; }
  _st_teardown
}

# Exercise the command's timer loop, not just its health helper. Other checks
# can also fail on a test box, so require the labels diagnostic itself.
test_doctor_reports_a_failed_labels_timer() {
  _st_setup
  local out rc=0
  steward_labels_timer_unit 300 > "$CEL_SYSTEMD_DIR/cel-steward-labels.timer"
  printf 'SubState=failed\n' > "$ST_SHOW"
  printf 'agents: {}\n' > "$T/agents.yaml"
  printf 'workspaces: {}\n' > "$T/registry.yaml"
  # No remote version check or login checks against a real account.
  local tool
  ln -s /bin/true "$T/bin/git"
  for tool in gh claude herdr; do
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/$tool"
    chmod +x "$T/bin/$tool"
  done
  out="$(CEL_MANIFEST="$T/agents.yaml" CEL_REGISTRY="$T/registry.yaml" SHELL=/bin/bash "$CEL_ROOT/bin/cel" doctor 2>&1)" || rc=$?
  _st_teardown
  [ "$rc" != 0 ] && assert_contains "$out" 'steward labels timer stopped or failed' && assert_contains "$out" 'restart cel-steward-labels.timer'
}

test_doctor_labels_health() {
  _st_setup
  local state out rc
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  export CEL_STEWARD_NOW="$(date -ud '2026-10-03 09:00:00' +%s)"
  for state in missing failed dead waiting; do
    if [ "$state" != missing ]; then steward_labels_timer_unit 300 > "$CEL_SYSTEMD_DIR/cel-steward-labels.timer"; fi
    printf 'SubState=%s\nLastTriggerUSec=Sat 2026-10-03 08:%s:00 UTC\nNextElapseUSecMonotonic=1h\n' "$state" "$([ "$state" = waiting ] && echo 40 || echo 59)" > "$ST_SHOW"
    rc=0; out="$(TZ=UTC steward_timer_health labels)" || rc=$?
    assert_eq "$rc" 1 && assert_contains "$out" 'restart cel-steward-labels.timer' || { _st_teardown; return 1; }
  done
  _st_teardown
}

# A stale gc run fails with a repair command. No timer says nothing.
test_doctor_judges_gc_timer_by_its_last_run() {
  _st_setup
  local out rc=0
  assert_eq "$(steward_timer_health gc)" "" || { _st_teardown; return 1; }
  steward_gc_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward-gc.timer"
  export CEL_STEWARD_NOW="$(TZ=UTC date -d '2026-10-03 09:00:00' +%s)"
  printf 'LastTriggerUSec=Sat 2026-10-03 08:40:00 UTC\nNextElapseUSecMonotonic=1d 2h\n' > "$ST_SHOW"
  out="$(TZ=UTC steward_timer_health gc)" || rc=$?
  assert_eq "$rc" 1 || { _st_teardown; return 1; }
  assert_eq "$out" "steward gc last run 20m ago (interval 5m) - the timer is not firing. Repair: systemctl --user start cel-steward-gc.service && systemctl --user restart cel-steward-gc.timer" \
    || { _st_teardown; return 1; }
  printf 'LastTriggerUSec=Sat 2026-10-03 08:58:00 UTC\nNextElapseUSecMonotonic=1d 2h\n' > "$ST_SHOW"
  assert_eq "$(TZ=UTC steward_timer_health gc)" "steward gc last run 2m ago, timer armed" || { _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user show cel-steward-gc.timer" || { _st_teardown; return 1; }
  _st_teardown
}

# THE LABELS' OWN TIMER (cel-steward-labels.timer) IS INSTALLED, STARTED AND
# REMOVED WITH THE TICK'S: it runs the risk checkpoint's labels every
# CEL_STEWARD_CHECKPOINT_LABELS_SECS (default 3600), between the ticks.
test_install_writes_labels_timer_units_beside_the_tick_and_remove_takes_them() {
  _st_setup
  local d="$CEL_SYSTEMD_DIR" out rc=0 u
  export XDG_DATA_HOME="$T/data"; rt_fixture_install || { _st_teardown; return 1; }
  out="$("$CEL_ROOT/bin/cel" steward --install 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _st_teardown; return 1; }
  for u in cel-steward-labels.service cel-steward-labels.timer cel-steward-labels-failed.service; do
    [ -e "$d/$u" ] || { echo "no $u: $out"; _st_teardown; return 1; }
  done
  assert_eq "$(cat "$d/cel-steward-labels.timer")" "$(steward_labels_timer_unit 3600)" || { _st_teardown; return 1; }
  assert_eq "$(cat "$d/cel-steward-labels.service")" "$(steward_labels_service_unit)" || { _st_teardown; return 1; }
  assert_contains "$(cat "$d/cel-steward-labels.service")" "exec \"$CEL_ROOT/bin/cel\" steward --step checkpoint_labels --wait'" || { _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user enable --now cel-steward-labels.timer" || { _st_teardown; return 1; }
  assert_contains "$out" "labels timer installed - every 3600s, between ticks" || { _st_teardown; return 1; }
  : > "$ST_LOG"
  rc=0; out="$("$CEL_ROOT/bin/cel" steward --install --remove 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _st_teardown; return 1; }
  assert_eq "$(ls -A "$d")" "" || { _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user disable --now cel-steward-labels.timer" || { _st_teardown; return 1; }
  _st_teardown
}

# A TICK'S UNITS AND GC'S, CURRENT, GET THE LABELS' TIMER FROM `cel update`
# (doctor runs this): written at the labels interval, the manager reloaded,
# the timer enabled and restarted; run again, nothing is written. A labels
# timer keeps its installed interval.
test_upgrade_writes_labels_timer_units_beside_a_tick_that_has_none() {
  _st_setup
  local d="$CEL_SYSTEMD_DIR" out
  steward_timer_unit 10 > "$d/cel-steward.timer"
  steward_service_unit > "$d/cel-steward.service"; steward_failed_unit > "$d/cel-steward-failed.service"
  steward_gc_timer_unit 10 > "$d/cel-steward-gc.timer"
  steward_gc_service_unit > "$d/cel-steward-gc.service"; steward_gc_failed_unit > "$d/cel-steward-gc-failed.service"
  out="$(steward_timer_upgrade)" || { echo "upgrade failed: $out"; _st_teardown; return 1; }
  assert_eq "$out" "wrote $d/cel-steward-labels.service, $d/cel-steward-labels.timer and $d/cel-steward-labels-failed.service so the risk checkpoint's labels run on their own timer, between ticks" \
    || { _st_teardown; return 1; }
  assert_eq "$(steward_labels_timer_secs "$d/cel-steward-labels.timer")" 3600 || { _st_teardown; return 1; }
  assert_eq "$(cat "$ST_LOG")" "$(printf -- '--user daemon-reload\n--user enable cel-steward-labels.timer\n--user restart cel-steward-labels.timer')" \
    || { _st_teardown; return 1; }
  : > "$ST_LOG"
  assert_eq "$(steward_timer_upgrade)" "" || { _st_teardown; return 1; }
  assert_eq "$(cat "$ST_LOG")" "" || { _st_teardown; return 1; }
  steward_labels_timer_unit 900 > "$d/cel-steward-labels.timer"
  assert_eq "$(CEL_STEWARD_CHECKPOINT_LABELS_SECS=120 steward_timer_upgrade)" "" || { _st_teardown; return 1; }
  assert_eq "$(steward_timer_upgrade)" "" || { _st_teardown; return 1; }
  assert_eq "$(steward_labels_timer_secs "$d/cel-steward-labels.timer")" 900 || { _st_teardown; return 1; }
  _st_teardown
}

# A LABELS RUN THAT ONLY WAITED OUT THE CLAIM (exit 75) IS NO FAILURE, as gc's
# is: three real failures in a row file one notice, and a run that succeeds
# clears the count. It waits longer than a tick may run, and its wait fits its
# own timeout.
test_labels_timer_service_counts_real_failures_not_a_skipped_slot() {
  _st_setup
  local u f w; u="$(steward_labels_service_unit)"; f="$(steward_labels_failed_unit)"
  _steward_timer_notice() { printf '%s|%s\n' "$1" "$2" >> "$T/notices"; }
  _st_timer_run "$u" "$f" 1; _st_timer_run "$u" "$f" 75; _st_timer_run "$u" "$f" 75; _st_timer_run "$u" "$f" 1
  [ ! -e "$T/notices" ] || { echo "a skipped slot counted as a failure:"; cat "$T/notices"; _st_teardown; return 1; }
  _st_timer_run "$u" "$f" 1
  assert_eq "$(wc -l < "$T/notices" | tr -d ' ')" 1 || { _st_teardown; return 1; }
  assert_contains "$(cat "$T/notices")" "steward-labels-failing|steward: its last 3 checkpoint labelling runs failed in a row" || { _st_teardown; return 1; }
  _st_timer_run "$u" "$f" 0
  [ ! -e "$T/state/cel/steward-labels-failures" ] || { echo "a run that succeeded left the count"; _st_teardown; return 1; }
  w="$(sed -n 's/^Environment=CEL_STEWARD_CLAIM_WAIT=//p' <<<"$u")"
  [ "${w:-0}" -gt "$(steward_service_unit | sed -n 's/^TimeoutStartSec=//p')" ] || { echo "labels wait ${w:-300} s, less than a tick may run"; _st_teardown; return 1; }
  [ "$(sed -n 's/^TimeoutStartSec=//p' <<<"$u")" -gt "$w" ] || { echo "labels' wait does not fit its own timeout"; _st_teardown; return 1; }
  _st_teardown
}

_st_path_without_cel() { # -> $PATH minus every directory holding a cel
  local d out="" IFS=:
  for d in $PATH; do [ -x "$d/cel" ] || out="${out:+$out:}$d"; done
  printf '%s' "$out"
}

# ONLY THE INSTALLED PLANE WRITES THE BOX'S STEWARD UNITS. A doctor run from
# a worktree once rewrote the box's unit to run that worktree's cel, and the
# steward ran it for two days. From any checkout but the installed one, an
# old unit is left exactly as it is, and doctor is told why (2, a warning).
test_a_worktree_checkout_writes_no_steward_unit() {
  _st_setup
  local d="$CEL_SYSTEMD_DIR" before out rc=0
  _st_old_timer "$d/cel-steward.timer"
  printf '[Unit]\nDescription=old\n[Service]\nExecStart=/bin/true\n' > "$d/cel-steward.service"
  before="$(cat "$d"/*)"
  export CEL_INSTALLED_ROOT="$T/plane"
  out="$(steward_timer_upgrade)" || rc=$?
  assert_eq "$rc" "2" || { _st_teardown; return 1; }
  assert_eq "$out" "not rewriting the steward unit from a non-installed checkout ($CEL_ROOT)" || { _st_teardown; return 1; }
  assert_eq "$(cat "$d"/*)" "$before" || { _st_teardown; return 1; }
  [ ! -e "$d/cel-steward-failed.service" ] || { echo "wrote the failure unit"; _st_teardown; return 1; }
  assert_eq "$(cat "$ST_LOG" 2>/dev/null)" "" || { _st_teardown; return 1; }
  _st_teardown
}

# The repair: from the installed plane, a steward unit (and its failure
# counter's) that runs a worktree's cel is rewritten to run the installed one,
# and says what it ran. Run again, the now-current units are left untouched.
test_the_installed_plane_repairs_a_steward_unit_running_a_worktree() {
  _st_setup
  local d="$CEL_SYSTEMD_DIR" wt="$T/solo/celestial/CEL-AH-x" out
  steward_timer_unit 5 > "$d/cel-steward.timer"
  CEL_ROOT="$wt" steward_service_unit > "$d/cel-steward.service"
  CEL_ROOT="$wt" steward_failed_unit > "$d/cel-steward-failed.service"
  out="$(steward_timer_upgrade)" || { echo "upgrade failed: $out"; _st_teardown; return 1; }
  assert_contains "$out" "the steward ran $wt/bin/cel; now the installed cel" || { _st_teardown; return 1; }
  assert_eq "$(cat "$d/cel-steward.service")" "$(steward_service_unit)" || { _st_teardown; return 1; }
  assert_eq "$(cat "$d/cel-steward-failed.service")" "$(steward_failed_unit)" || { _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user daemon-reload" || { _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user restart cel-steward.timer" || { _st_teardown; return 1; }
  # already current: nothing written, nothing reloaded
  local before; before="$(stat -c '%n %i %y' "$d"/*)"; : > "$ST_LOG"
  assert_eq "$(steward_timer_upgrade)" "" || { _st_teardown; return 1; }
  assert_eq "$(stat -c '%n %i %y' "$d"/*)" "$before" || { _st_teardown; return 1; }
  assert_eq "$(cat "$ST_LOG")" "" || { _st_teardown; return 1; }
  _st_teardown
}

# WHICH CHECKOUT IS THE INSTALLED PLANE, outside the suite: the `cel` on PATH
# when it is not a linked worktree; with none on PATH (systemd runs a unit's
# cel by path), the running checkout - never a linked worktree. The suite's
# seams (CEL_INSTALLED_ROOT, writing into CEL_SYSTEMD_DIR) hold only under
# this checkout's own suite, never on CEL_TESTING alone: a CEL_TESTING leaked
# into a unit's environment must not open the box's units to a worktree.
# Outside the suite is a copy of common.sh with no tests/run.sh beside it.
test_the_installed_plane_is_the_cel_on_path_else_a_checkout_that_is_no_worktree() {
  _st_setup
  local g="git -c user.name=t -c user.email=t@example.invalid"
  git init -q "$T/repo" && $g -C "$T/repo" commit -q --allow-empty -m init \
    && git -C "$T/repo" worktree add -q "$T/wt" 2>/dev/null \
    || { echo "fixture worktree not made"; _st_teardown; return 1; }
  mkdir -p "$T/plane/bin" "$T/out/lib"; printf '#!/bin/sh\n' > "$T/plane/bin/cel"; chmod +x "$T/plane/bin/cel"
  cp "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/renames.sh" "$T/out/lib/"
  local bare; bare="$(_st_path_without_cel)"
  (
    unset CEL_TESTING CEL_INSTALLED_ROOT _CEL_COMMON _CEL_RENAMES
    source "$T/out/lib/common.sh"
    if cel_under_suite; then echo "the copy still counts as under the suite"; exit 1; fi
    PATH="$bare"
    CEL_ROOT="$T/repo" cel_box_units_writable || { echo "a main checkout with no cel on PATH was refused"; exit 1; }
    if CEL_ROOT="$T/wt" cel_box_units_writable; then echo "a linked worktree was taken as installed"; exit 1; fi
    # the seams, outside the suite: CEL_TESTING and CEL_INSTALLED_ROOT name
    # the worktree, a unit dir is set - still not the installed plane
    if CEL_TESTING=1 CEL_INSTALLED_ROOT="$T/wt" CEL_ROOT="$T/wt" cel_box_units_writable; then
      echo "CEL_TESTING outside the suite made a worktree the installed plane"; exit 1
    fi
    assert_fails env CEL_TESTING=1 CEL_INSTALLED_ROOT="$T/wt" CEL_ROOT="$T/wt" bash -c 'source "$1"; cel_installed_root' _ "$T/out/lib/common.sh" || exit 1
    PATH="$T/plane/bin:$bare"
    CEL_ROOT="$T/plane" cel_box_units_writable || { echo "the cel on PATH was refused"; exit 1; }
    if CEL_ROOT="$T/repo" cel_box_units_writable; then echo "a checkout other than the cel on PATH was taken as installed"; exit 1; fi
    PATH="$T/wt/bin:$bare"; mkdir -p "$T/wt/bin"; printf '#!/bin/sh\n' > "$T/wt/bin/cel"; chmod +x "$T/wt/bin/cel"
    CEL_ROOT="$T/repo" cel_box_units_writable || { echo "a worktree first on PATH made the main checkout uninstalled"; exit 1; }
  ) || { _st_teardown; return 1; }
  _st_teardown
}

# THE GUARD'S CHECK (root's tick hands a stopped or stale timer here): a
# timer that has stopped firing is restarted, with one notice; a healthy one,
# or none installed, is left alone and says nothing.
test_steward_guard_check_restarts_a_stopped_timer_with_one_notice() {
  _st_setup
  CEL_STEWARD_NOW="$(TZ=UTC date -d '2026-10-03 09:00:00' +%s)"
  _steward_timer_notice() { printf '%s|%s\n' "$1" "$2" >> "$T/notices"; }
  # none installed
  steward_guard_check
  assert_eq "$(cat "$ST_LOG" 2>/dev/null)" "" || { _st_teardown; return 1; }
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  # healthy: a tick two minutes ago, armed
  printf 'LastTriggerUSec=Sat 2026-10-03 08:58:00 UTC\nNextElapseUSecRealtime=Sat 2026-10-03 09:03:00 UTC\n' > "$ST_SHOW"
  TZ=UTC steward_guard_check
  case "$(cat "$ST_LOG")" in *restart*) echo "restarted a healthy timer"; _st_teardown; return 1 ;; esac
  [ ! -e "$T/notices" ] || { echo "noticed a healthy timer"; _st_teardown; return 1; }
  # killed: a recent tick, but no next trigger
  printf 'LastTriggerUSec=Sat 2026-10-03 08:58:00 UTC\nNextElapseUSecRealtime=n/a\n' > "$ST_SHOW"
  local out; out="$(TZ=UTC steward_guard_check)"
  assert_contains "$out" "restarted cel-steward.timer" || { _st_teardown; return 1; }
  assert_contains "$(cat "$ST_LOG")" "--user restart cel-steward.timer" || { _st_teardown; return 1; }
  assert_contains "$(cat "$T/notices")" "steward-timer-stale-$(TZ=UTC date -d '2026-10-03 08:58:00' +%s)|steward guard: steward timer has no next trigger. I restarted cel-steward.timer" || { _st_teardown; return 1; }
  # stale: the last tick over three intervals ago
  printf 'LastTriggerUSec=Sat 2026-10-03 08:40:00 UTC\nNextElapseUSecRealtime=Sat 2026-10-03 09:03:00 UTC\n' > "$ST_SHOW"
  assert_contains "$(TZ=UTC steward_guard_check)" "steward last tick 20m ago" || { _st_teardown; return 1; }
  _st_teardown
}

# A RESTART IS A REPAIR IN PROGRESS. Restarting leaves LastTriggerUSec as it
# was, and the first tick comes a minute later: a timer that became active
# under three minutes ago, armed, is left alone - the next guard tick must not
# restart it again (resetting its countdown) or file another notice. Past the
# grace with still no tick, it is restarted again, under the same episode's
# notice key.
test_steward_guard_check_leaves_a_just_restarted_timer_alone() {
  _st_setup
  CEL_STEWARD_NOW="$(TZ=UTC date -d '2026-10-03 09:00:00' +%s)"
  _steward_timer_notice() { printf '%s|%s\n' "$1" "$2" >> "$T/notices"; }
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  printf 'LastTriggerUSec=Sat 2026-10-03 08:40:00 UTC\nActiveEnterTimestamp=Sat 2026-10-03 08:59:00 UTC\nNextElapseUSecMonotonic=1min\n' > "$ST_SHOW"
  assert_eq "$(TZ=UTC steward_guard_check)" "" || { _st_teardown; return 1; }
  case "$(cat "$ST_LOG")" in *restart*) echo "restarted a timer whose repair is pending"; _st_teardown; return 1 ;; esac
  [ ! -e "$T/notices" ] || { echo "noticed a pending repair"; _st_teardown; return 1; }
  # past the grace, still no tick: restarted again, same episode key
  printf 'LastTriggerUSec=Sat 2026-10-03 08:40:00 UTC\nActiveEnterTimestamp=Sat 2026-10-03 08:56:00 UTC\nNextElapseUSecMonotonic=1min\n' > "$ST_SHOW"
  assert_contains "$(TZ=UTC steward_guard_check)" "restarted cel-steward.timer" || { _st_teardown; return 1; }
  assert_contains "$(cat "$T/notices")" "steward-timer-stale-$(TZ=UTC date -d '2026-10-03 08:40:00' +%s)|" || { _st_teardown; return 1; }
  _st_teardown
}

# Root's hand-off runs `runuser ... env XDG_RUNTIME_DIR=... cel steward guard
# check` with no HOME: the check takes the owner's passwd home, never dies on
# an unset HOME (which once exited 0 having checked nothing).
test_steward_guard_check_runs_without_home() {
  _st_setup
  local out rc=0
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  printf 'LastTriggerUSec=n/a\nNextElapseUSecMonotonic=1min\n' > "$ST_SHOW"
  out="$(env -i PATH="$T/bin:/usr/sbin:/usr/bin:/sbin:/bin" LANG=C CEL_TESTING=1 ST_LOG="$ST_LOG" ST_SHOW="$ST_SHOW" \
    CEL_SYSTEMD_DIR="$CEL_SYSTEMD_DIR" XDG_DATA_HOME="$XDG_DATA_HOME" XDG_CONFIG_HOME="$XDG_CONFIG_HOME" \
    XDG_STATE_HOME="$XDG_STATE_HOME" XDG_CACHE_HOME="$XDG_CACHE_HOME" \
    "$CEL_ROOT/bin/cel" steward guard check 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _st_teardown; return 1; }
  case "$out" in *unbound*|*HOME*) echo "$out"; _st_teardown; return 1 ;; esac
  assert_contains "$(cat "$ST_LOG")" "--user show cel-steward.timer" || { _st_teardown; return 1; }
  _st_teardown
}

# A SUITE RUN NEVER REACHES THE BOX'S STEWARD. A test once ran `env -i ... cel
# steward guard check`, which dropped the fixture unit directory and the
# suite's XDG homes: the check found the box's real timer, read the stub's
# empty `show` as "never ticked", and mailed the real root twice. Under the
# suite, with no fixture unit directory nothing asks systemd at all, and a
# notice whose inbox would be under the box's real data home is not sent.
test_a_suite_run_cannot_reach_the_box_steward_units_or_inbox() {
  _st_setup
  local out rc=0
  out="$(env -i PATH="$T/bin:/usr/sbin:/usr/bin:/sbin:/bin" LANG=C ST_LOG="$ST_LOG" ST_SHOW="$ST_SHOW" \
    "$CEL_ROOT/bin/cel" steward guard check 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _st_teardown; return 1; }
  assert_eq "$(cat "$ST_LOG" 2>/dev/null)" "" || { echo "asked systemd about the box's own timer"; _st_teardown; return 1; }
  ( unset CEL_SYSTEMD_DIR; d="$(steward_timer_dir)" ) && { echo "steward_timer_dir answered without a fixture"; _st_teardown; return 1; }
  # the notice: a stub cel stands in, so a broken fence mails nobody real
  mkdir -p "$T/root/bin" "$T/alpha"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\n' "$T/sent" > "$T/root/bin/cel"; chmod +x "$T/root/bin/cel"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" > "$T/registry.yaml"
  local real; real="$(cel_passwd_home)/.local/share"
  ( export CEL_ROOT="$T/root" CEL_REGISTRY="$T/registry.yaml"; unset CEL_INBOX_DIR
    ( unset XDG_DATA_HOME; HOME="${real%/.local/share}"; _steward_timer_notice k1 m ) 2>/dev/null
    ( XDG_DATA_HOME="$real"; _steward_timer_notice k2 m ) 2>/dev/null
    ( CEL_INBOX_DIR="$real/cel/inbox"; _steward_timer_notice k3 m ) 2>/dev/null
    [ ! -e "$T/sent" ] || { echo "a notice under the suite went to the box's real inbox:"; cat "$T/sent"; exit 1; }
    XDG_DATA_HOME="$T/data" _steward_timer_notice k4 m
    assert_contains "$(cat "$T/sent" 2>/dev/null)" "inbox send root m --from steward --workspace alpha --kind blocked --fp k4"
  ) || { _st_teardown; return 1; }
  _st_teardown
}

# UNKNOWN IS NOT "NEVER TICKED". A `systemctl show` that fails, or answers
# without a LastTriggerUSec, says nothing about the timer: health says it is
# unknown (2, a doctor warning), and the guard's check restarts nothing and
# files no notice.
test_an_unanswered_show_is_unknown_not_never_ticked() {
  _st_setup
  _steward_timer_notice() { printf '%s|%s\n' "$1" "$2" >> "$T/notices"; }
  steward_timer_unit 5 > "$CEL_SYSTEMD_DIR/cel-steward.timer"
  local out rc show
  for show in absent empty; do
    rm -f "$ST_SHOW"; [ "$show" = absent ] || : > "$ST_SHOW"
    rc=0; out="$(steward_timer_health)" || rc=$?
    assert_eq "$rc" 2 || { echo "show $show: $out"; _st_teardown; return 1; }
    assert_contains "$out" "steward timer state unknown" || { _st_teardown; return 1; }
    : > "$ST_LOG"
    rc=0; out="$(steward_guard_check 2>&1)" || rc=$?
    assert_eq "$rc" 0 || { _st_teardown; return 1; }
    assert_contains "$out" "nothing restarted" || { _st_teardown; return 1; }
    case "$(cat "$ST_LOG")" in *restart*) echo "restarted on an unanswered show ($show)"; _st_teardown; return 1 ;; esac
    [ ! -e "$T/notices" ] || { echo "noticed an unanswered show ($show)"; _st_teardown; return 1; }
  done
  _st_teardown
}
