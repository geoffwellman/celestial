# shellcheck shell=bash
# THE DISK-HEADROOM CONTROLLER FROM OUTSIDE (docs/disk-headroom.md): the Rust
# `cel disk <mode>` the four timers run, driven as its units drive it, in a
# private HOME with fixture handlers; and the drop-ins `cel setup` writes so
# the timers run it. systemctl is a stub that logs argv; nothing here reaches
# the live user manager, the box's handlers or its disk state.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/install.sh"

# The runtime tests/run.sh built and verified for this checkout
# (CEL_SUITE_RT_BIN). A missing build is a failure, never a skip.
_disk_bin() {
  if [ ! -x "${CEL_SUITE_RT_BIN:-}" ]; then
    echo "no built runtime - CEL_SUITE_RT_BIN is unset (tests/run.sh sets it when cargo can build rust/)" >&2
    return 1
  fi
  printf '%s' "$CEL_SUITE_RT_BIN"
}

# A private HOME holding a pinned fixture handler set and its configuration.
_disk_home() { # -> BIN (the runtime), T, H
  BIN="$(_disk_bin)"
  T="$(mktemp -d)"; H="$T/home"
  mkdir -p "$H/.local/bin" "$H/.config/cel"
  local name sum
  for name in cel-disk-release-drain cel-disk-drain cel-disk-retire; do
    printf '#!/bin/sh\nprintf "%%s %%s\\n" "${0##*/}" "$*" >>"%s/ran"\nenv >"%s/env.${0##*/}"\n' "$T" "$T" >"$H/.local/bin/$name"
    chmod 700 "$H/.local/bin/$name"
  done
  sum() { sha256sum "$H/.local/bin/$1" | cut -d' ' -f1; }
  printf '{"version": 1, "release_queue_issuer": "fixture-producer", "retire_notification_version": 1, "handler_sha256": {"release-drain": "%s", "ordinary-drain": "%s", "preservation-retire": "%s"}}\n' \
    "$(sum cel-disk-release-drain)" "$(sum cel-disk-drain)" "$(sum cel-disk-retire)" >"$H/.config/cel/disk-headroom.json"
  chmod 600 "$H/.config/cel/disk-headroom.json"
}

test_cel_disk_retire_runs_the_pinned_handler_with_the_lane_recipient() {
  _disk_home
  local rc=0
  HOME="$H" CEL_RETIRE_MIN_FREE=0 "$BIN" disk retire >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out"; return 1; }
  assert_eq "$(cat "$T/ran")" "cel-disk-retire --apply"
  grep -qx 'CEL_RETIRE_NOTIFY_RECIPIENT=celestial-disk-cleanup' "$T/env.cel-disk-retire"
  if grep -q '^CEL_RETIRE_MIN_FREE=' "$T/env.cel-disk-retire"; then echo "a smoke hook reached the handler"; return 1; fi
  grep -q '"preservation-retire": {[^}]*"status": "ok"' "$H/.local/state/cel-disk-headroom/status.json"
  grep -q '"kind": "pass"' "$H/.local/state/cel-disk-headroom/receipts.jsonl"
  rm -rf "$T"
}

test_cel_disk_exits_75_while_another_pass_holds_the_lock() {
  _disk_home
  mkdir -p "$H/.local/state/cel-disk-headroom"
  local rc=0 err
  exec 9>"$H/.local/state/cel-disk-headroom/lock"
  flock -n 9
  err="$(HOME="$H" "$BIN" disk monitor 2>&1)" || rc=$?
  exec 9>&-
  assert_eq "$rc" 75
  assert_eq "$err" "disk maintenance already running"
  [ ! -e "$T/ran" ] || { echo "a handler ran under contention"; return 1; }
  [ ! -e "$H/.local/state/cel-disk-headroom/status.json" ] || { echo "contention wrote state"; return 1; }
  rm -rf "$T"
}

test_cel_disk_fails_closed_without_its_configuration() {
  _disk_home
  rm "$H/.config/cel/disk-headroom.json"
  local rc=0 err
  err="$(HOME="$H" "$BIN" disk drain 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$err" "disk headroom FAILED CLOSED: [Errno 2] No such file or directory: '$H/.config/cel/disk-headroom.json'"
  [ ! -e "$T/ran" ] || { echo "a handler ran without configuration"; return 1; }
  rm -rf "$T"
}

test_cel_disk_refuses_an_unknown_mode() {
  BIN="$(_disk_bin)"
  local rc=0 err
  err="$("$BIN" disk sweep 2>&1)" || rc=$?
  assert_eq "$rc" 2
  assert_contains "$err" "usage: cel disk <monitor|release-drain|drain|retire>"
  rc=0; "$BIN" disk >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 2
}

test_cel_disk_describe_cel_prints_the_digests_a_reviewer_pins() {
  BIN="$(_disk_bin)"
  T="$(mktemp -d)"
  mkdir -p "$T/p/bin" "$T/p/lib"
  printf '#!/bin/sh\n' >"$T/p/bin/cel"; chmod 700 "$T/p/bin/cel"
  local f
  for f in run.sh box.sh common.sh zz.sh; do printf '# %s\n' "$f" >"$T/p/lib/$f"; done
  local want_cel want_runtime
  want_cel="$(sha256sum "$T/p/bin/cel" | cut -d' ' -f1)"
  want_runtime="$(cd "$T/p" && for f in bin/cel $(LC_ALL=C ls lib/*.sh); do
      printf '%s\0%s\0' "$f" "$(stat -c %s "$f")"; cat "$f"; done | sha256sum | cut -d' ' -f1)"
  assert_eq "$("$BIN" disk describe-cel "$T/p/bin/cel")" \
    "{\"cel\": \"$T/p/bin/cel\", \"cel_sha256\": \"$want_cel\", \"docker_runtime_sha256\": \"$want_runtime\"}"
  rm "$T/p/lib/run.sh"
  local rc=0
  "$BIN" disk describe-cel "$T/p/bin/cel" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  rm -rf "$T"
}

# --- the unit drop-ins (lib/install.sh) ---

DU_UNITS="cel-disk-monitor:monitor cel-disk-release-drain:release-drain cel-disk-drain:drain cel-disk-retire:retire"

_du_setup() {
  T="$(mktemp -d)"
  export HOME="$T/home" CEL_SYSTEMD_DIR="$T/units" DU_LOG="$T/systemctl.log" DU_SHOW="$T/show" DU_RELOAD_FAIL="$T/reload-fail"
  mkdir -p "$HOME/.local/share/cel/bin/current" "$CEL_SYSTEMD_DIR" "$T/bin"
  # A runtime that has `cel disk` (it prints that usage).
  printf '#!/bin/sh\n[ "$1" = disk ] && echo "usage: cel disk <monitor|release-drain|drain|retire>" >&2\nexit 2\n' >"$HOME/.local/share/cel/bin/current/cel"
  chmod +x "$HOME/.local/share/cel/bin/current/cel"
  cat >"$T/bin/systemctl" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DU_LOG"
case "$*" in
  *show*) cat "$DU_SHOW" 2>/dev/null ;;
  *daemon-reload*) if [ -s "$DU_RELOAD_FAIL" ]; then n="$(cat "$DU_RELOAD_FAIL")"; echo $((n - 1)) >"$DU_RELOAD_FAIL"; exit 1; fi ;;
esac
exit 0
S
  chmod +x "$T/bin/systemctl"
  export PATH="$T/bin:$PATH"
  local u
  for u in $DU_UNITS; do
    u="${u%%:*}"
    printf '[Timer]\nOnUnitActiveSec=10min\n' >"$CEL_SYSTEMD_DIR/$u.timer"
    printf '[Service]\nType=oneshot\nExecStart=%s/.local/bin/%s\n' "$HOME" "$u" >"$CEL_SYSTEMD_DIR/$u.service"
  done
  _du_snap
}

_du_snap() { rm -rf "$T/units.before"; cp -a "$CEL_SYSTEMD_DIR" "$T/units.before"; }
_du_dropin() { printf '%s/%s.service.d/50-headroom.conf' "$CEL_SYSTEMD_DIR" "$1"; }

# The units as the Python installer left them: its drop-ins, one with an
# unusual mode.
_du_python_dropins() {
  local u
  for u in $DU_UNITS; do
    u="${u%%:*}"
    mkdir -p "$CEL_SYSTEMD_DIR/$u.service.d"
    printf '# Managed by Celestial disk-headroom installer. Standalone scripts remain unchanged.\n[Service]\nExecStart=\nExecStart="%s/.local/bin/cel-disk-headroom" run\n' "$HOME" >"$(_du_dropin "$u")"
  done
  chmod 640 "$(_du_dropin cel-disk-drain)"
  _du_snap
}

_du_unchanged() { diff -r "$T/units.before" "$CEL_SYSTEMD_DIR" >/dev/null || { echo "units changed:"; diff -r "$T/units.before" "$CEL_SYSTEMD_DIR"; return 1; }; }
_du_modes() { find "$CEL_SYSTEMD_DIR" -type f -printf '%P %m\n' | sort; }

test_disk_units_point_the_four_timers_at_cel_disk() {
  _du_setup
  install_disk_units >/dev/null
  local pair u mode
  for pair in $DU_UNITS; do
    u="${pair%%:*}" mode="${pair#*:}"
    assert_eq "$(grep -c '^ExecStart=' "$(_du_dropin "$u")")" 2
    grep -qx 'ExecStart=' "$(_du_dropin "$u")"
    grep -qx "ExecStart=%h/.local/share/cel/bin/current/cel disk $mode" "$(_du_dropin "$u")"
    grep -qx 'TimeoutStartSec=2460' "$(_du_dropin "$u")"
    grep -qx 'KillMode=control-group' "$(_du_dropin "$u")"
    grep -qx 'SuccessExitStatus=75' "$(_du_dropin "$u")"
    grep -qx 'UMask=0077' "$(_du_dropin "$u")"
    grep -qxF "Environment=\"CEL_ROOT=$CEL_ROOT\"" "$(_du_dropin "$u")"
    # Names and schedules are the timers' own; only ExecStart changes.
    cmp -s "$CEL_SYSTEMD_DIR/$u.timer" "$T/units.before/$u.timer"
    cmp -s "$CEL_SYSTEMD_DIR/$u.service" "$T/units.before/$u.service"
  done
  assert_eq "$(grep -c 'daemon-reload' "$DU_LOG")" 1
  if grep -Eq '(^| )(start|stop|restart|enable|disable|try-restart)( |$)' "$DU_LOG"; then
    echo "a unit was toggled:"; cat "$DU_LOG"; return 1
  fi
  # Idempotent: nothing to rewrite, nothing to reload.
  cp -a "$CEL_SYSTEMD_DIR" "$T/units.after"
  install_disk_units >/dev/null
  diff -r "$T/units.after" "$CEL_SYSTEMD_DIR"
  assert_eq "$(grep -c 'daemon-reload' "$DU_LOG")" 1
  rm -rf "$T"
}

test_disk_units_replace_the_python_installers_dropins() {
  _du_setup; _du_python_dropins
  install_disk_units >/dev/null
  grep -qx 'ExecStart=%h/.local/share/cel/bin/current/cel disk drain' "$(_du_dropin cel-disk-drain)"
  if grep -q cel-disk-headroom "$CEL_SYSTEMD_DIR"/*.service.d/*.conf; then echo "an old drop-in survived"; return 1; fi
  rm -rf "$T"
}

test_disk_units_leave_an_operator_dropin_alone() {
  _du_setup
  mkdir -p "$CEL_SYSTEMD_DIR/cel-disk-retire.service.d"
  printf 'operator owned\n' >"$(_du_dropin cel-disk-retire)"
  _du_snap
  local rc=0 out
  out="$(install_disk_units 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "$(_du_dropin cel-disk-retire)"
  _du_unchanged
  rm -rf "$T"
}

test_disk_units_refuse_a_later_execstart_override() {
  _du_setup
  mkdir -p "$CEL_SYSTEMD_DIR/cel-disk-monitor.service.d"
  printf '[Service]\nExecStart=\nExecStart=/old/monitor\n' >"$CEL_SYSTEMD_DIR/cel-disk-monitor.service.d/90-override.conf"
  _du_snap
  local rc=0 out
  out="$(install_disk_units 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "later drop-in"
  _du_unchanged
  # A commented ExecStart is not an override.
  printf '[Service]\n# ExecStart=/old/monitor\n' >"$CEL_SYSTEMD_DIR/cel-disk-monitor.service.d/90-override.conf"
  install_disk_units >/dev/null
  rm -rf "$T"
}

test_disk_units_refuse_a_manager_loaded_later_override() {
  _du_setup
  mkdir -p "$T/manager"
  printf '[Service]\nExecStart=/old/runtime\n' >"$T/manager/95-runtime.conf"
  printf 'DropInPaths=%s\n' "$T/manager/95-runtime.conf" >"$DU_SHOW"
  local rc=0 out
  out="$(install_disk_units 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "$T/manager/95-runtime.conf"
  _du_unchanged
  rm -rf "$T"
}

test_disk_units_restore_every_dropin_and_mode_when_reload_fails() {
  _du_setup; _du_python_dropins
  local modes; modes="$(_du_modes)"
  echo 1 >"$DU_RELOAD_FAIL"
  local rc=0 out
  out="$(install_disk_units 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "restored"
  _du_unchanged
  assert_eq "$(_du_modes)" "$modes"
  assert_eq "$(grep -c 'daemon-reload' "$DU_LOG")" 2
  rm -rf "$T"
}

test_disk_units_restore_written_dropins_when_a_write_fails() {
  _du_setup; _du_python_dropins
  rm "$(_du_dropin cel-disk-monitor)"
  _du_snap
  chmod 555 "$CEL_SYSTEMD_DIR/cel-disk-retire.service.d"
  local rc=0
  install_disk_units >/dev/null 2>&1 || rc=$?
  chmod 755 "$CEL_SYSTEMD_DIR/cel-disk-retire.service.d"
  assert_eq "$rc" 1
  _du_unchanged
  rm -rf "$T"
}

test_disk_units_wait_for_a_running_disk_pass() {
  _du_setup
  mkdir -p "$HOME/.local/state/cel-disk-headroom"
  exec 9>"$HOME/.local/state/cel-disk-headroom/lock"
  flock -n 9
  local rc=0 out
  out="$(install_disk_units 2>&1)" || rc=$?
  exec 9>&-
  assert_eq "$rc" 1
  assert_contains "$out" "disk pass is running"
  _du_unchanged
  rm -rf "$T"
}

test_disk_units_skip_a_box_without_the_timers_or_the_runtime() {
  _du_setup
  rm "$CEL_SYSTEMD_DIR"/*.service
  _du_snap
  install_disk_units >/dev/null
  _du_unchanged
  [ ! -e "$DU_LOG" ] || { echo "systemctl ran:"; cat "$DU_LOG"; return 1; }
  rm -rf "$T"
  _du_setup
  rm "$HOME/.local/share/cel/bin/current/cel"
  local out
  out="$(install_disk_units 2>&1)"
  assert_contains "$out" "runtime"
  _du_unchanged
  rm -rf "$T"
}

# The command a service's drop-in runs: ExecStart's executable, %h expanded.
_du_target() { sed -n 's/^ExecStart=\(.\+\)$/\1/p' "$(_du_dropin "$1")" | sed 's/^"\([^"]*\)".*/\1/; s/ .*//; s|^%h|'"$HOME"'|'; }

test_cel_update_moves_python_dropins_to_cel_disk_and_the_target_runs() {
  local real; real="$(_disk_bin)"
  _du_setup; _du_python_dropins
  ln -sfn "$real" "$HOME/.local/share/cel/bin/current/cel"
  source "$CEL_ROOT/lib/update.sh"
  # Only the disk timers are under test here.
  setup_sandbox_units() { :; }; sandbox_units_park() { :; }; boxguard_wd_update_note() { :; }; install_decide_bridge_units() { :; }
  rt_ensure() { return 0; }; rt_units_follow_current() { :; }
  _update_reconcile >/dev/null
  local pair u target rc out
  for pair in $DU_UNITS; do
    u="${pair%%:*}"
    grep -qx "ExecStart=%h/.local/share/cel/bin/current/cel disk ${pair#*:}" "$(_du_dropin "$u")"
    target="$(_du_target "$u")"
    [ -x "$target" ] || { echo "$u runs a missing $target"; return 1; }
  done
  # What a timer tick starts: the real runtime's `cel disk`, here failing
  # closed only because this private HOME has no configuration.
  rc=0; out="$(HOME="$HOME" "$(_du_target cel-disk-monitor)" disk monitor 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "disk headroom FAILED CLOSED"
  rm -rf "$T"
}

test_rollback_to_a_runtime_without_cel_disk_points_the_timers_back_at_python() {
  _du_setup
  install_disk_units >/dev/null
  printf '#!/bin/sh\necho "usage: cel version [--json]" >&2\nexit 2\n' >"$HOME/.local/share/cel/bin/current/cel"
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/cel-disk-headroom"; chmod +x "$HOME/.local/bin/cel-disk-headroom"
  source "$CEL_ROOT/lib/update.sh"
  # Only the disk timers are under test here.
  setup_sandbox_units() { :; }; sandbox_units_park() { :; }; boxguard_wd_update_note() { :; }; install_decide_bridge_units() { :; }
  rt_ensure() { return 0; }; rt_units_follow_current() { :; }
  _update_reconcile >/dev/null
  grep -qxF "ExecStart=\"$HOME/.local/bin/cel-disk-headroom\" handler ordinary-drain" "$(_du_dropin cel-disk-drain)"
  grep -qxF "ExecStart=\"$HOME/.local/bin/cel-disk-headroom\" run" "$(_du_dropin cel-disk-monitor)"
  local pair
  for pair in $DU_UNITS; do [ -x "$(_du_target "${pair%%:*}")" ]; done
  # Forward again: back to cel disk.
  printf '#!/bin/sh\n[ "$1" = disk ] && echo "usage: cel disk <monitor|release-drain|drain|retire>" >&2\nexit 2\n' >"$HOME/.local/share/cel/bin/current/cel"
  _update_reconcile >/dev/null
  grep -qx 'ExecStart=%h/.local/share/cel/bin/current/cel disk drain' "$(_du_dropin cel-disk-drain)"
  rm -rf "$T"
}

test_rollback_without_cel_disk_or_python_keeps_the_dropins_and_says_so() {
  _du_setup
  install_disk_units >/dev/null
  _du_snap
  printf '#!/bin/sh\nexit 2\n' >"$HOME/.local/share/cel/bin/current/cel"
  local out; out="$(install_disk_units 2>&1)"
  assert_contains "$out" "no cel disk"
  _du_unchanged
  rm -rf "$T"
}

test_cel_update_says_how_to_finish_when_the_switch_is_refused_and_fails_the_pass() {
  _du_setup; _du_python_dropins
  mkdir -p "$HOME/.local/state/cel-disk-headroom"
  exec 9>"$HOME/.local/state/cel-disk-headroom/lock"; flock -n 9
  source "$CEL_ROOT/lib/update.sh"
  # Only the disk timers are under test here.
  setup_sandbox_units() { :; }; sandbox_units_park() { :; }; boxguard_wd_update_note() { :; }; install_decide_bridge_units() { :; }
  rt_ensure() { return 0; }; rt_units_follow_current() { :; }
  local out rc=0
  out="$(_update_reconcile 2>&1)" || rc=$?
  exec 9>&-
  assert_eq "$rc" 1
  assert_contains "$out" "finish later with: cel setup"
  _du_unchanged
  rm -rf "$T"
}

# A box rolled forward to `cel disk`, with a kept runtime folder <commit>
# from before it.
_du_rollback_box() {
  _du_setup
  export XDG_DATA_HOME="$HOME/.local/share"
  install_disk_units >/dev/null
  OLD=0123456789abcdef0123456789abcdef01234567
  mkdir -p "$XDG_DATA_HOME/cel/bin/$OLD"
  printf '#!/bin/sh\necho "usage: cel version [--json]" >&2\nexit 2\n' >"$XDG_DATA_HOME/cel/bin/$OLD/cel"
  chmod +x "$XDG_DATA_HOME/cel/bin/$OLD/cel"
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/cel-disk-headroom"; chmod +x "$HOME/.local/bin/cel-disk-headroom"
  source "$CEL_ROOT/lib/update.sh"
  # Only the disk timers are under test here.
  setup_sandbox_units() { :; }; boxguard_wd_update_note() { :; }
}

test_rollback_past_cel_disk_points_the_timers_at_python_before_the_switch() {
  _du_rollback_box
  _update_disk_before_rollback "$OLD" >/dev/null
  grep -qxF "ExecStart=\"$HOME/.local/bin/cel-disk-headroom\" run" "$(_du_dropin cel-disk-monitor)"
  rm -rf "$T"
}

test_rollback_past_cel_disk_refuses_while_a_disk_pass_holds_the_lock() {
  _du_rollback_box
  _du_snap
  mkdir -p "$HOME/.local/state/cel-disk-headroom"
  exec 9>"$HOME/.local/state/cel-disk-headroom/lock"; flock -n 9
  local rc=0 out
  out="$(_update_disk_before_rollback "$OLD" 2>&1)" || rc=$?
  exec 9>&-
  assert_eq "$rc" 1
  assert_contains "$out" "rollback stopped"
  assert_contains "$out" "break all four timers"
  _du_unchanged
  rm -rf "$T"
}

test_rollback_to_a_runtime_with_cel_disk_leaves_the_dropins() {
  _du_rollback_box
  _du_snap
  printf '#!/bin/sh\n[ "$1" = disk ] && echo "usage: cel disk <monitor|release-drain|drain|retire>" >&2\nexit 2\n' >"$XDG_DATA_HOME/cel/bin/$OLD/cel"
  _update_disk_before_rollback "$OLD" >/dev/null
  _du_unchanged
  rm -rf "$T"
}

test_disk_units_a_failed_mkdir_removes_nothing_it_did_not_create() {
  _du_setup
  mkdir -p "$CEL_SYSTEMD_DIR/cel-disk-retire.service.d"
  printf '[Service]\nNice=5\n' >"$CEL_SYSTEMD_DIR/cel-disk-retire.service.d/10-operator.conf"
  _du_snap
  chmod 555 "$CEL_SYSTEMD_DIR"
  local rc=0
  install_disk_units >/dev/null 2>&1 || rc=$?
  chmod 755 "$CEL_SYSTEMD_DIR"
  assert_eq "$rc" 1
  _du_unchanged
  rm -rf "$T"
}

test_disk_units_compare_dropin_names_in_byte_order() {
  _du_setup
  mkdir -p "$CEL_SYSTEMD_DIR/cel-disk-drain.service.d"
  # "50-Override" sorts before "50-headroom" in byte order (as systemd reads
  # them) though after it in many locales: it is not a later override.
  printf '[Service]\nExecStart=\nExecStart=/old\n' >"$CEL_SYSTEMD_DIR/cel-disk-drain.service.d/50-Override.conf"
  LC_ALL=en_US.UTF-8 install_disk_units >/dev/null
  grep -qx 'ExecStart=%h/.local/share/cel/bin/current/cel disk drain' "$(_du_dropin cel-disk-drain)"
  rm -rf "$T"
}

# A DISK ALERT IS DELIVERED THROUGH THE RUST INBOX. The controller's notice
# (controller.rs `notify`) runs `$CEL_ROOT/bin/cel inbox send <recipient>
# <message> --from celestial-disk-cleanup --workspace <the one its reader reads>
# --kind status|escalation` with stdout and stderr on one pipe, and counts it
# delivered only when that exits 0 and the output holds `queued for <recipient>
# in <that workspace>`. Here is that exact call, through bin/cel to the ported
# `cel inbox`, for both recipients.
test_disk_alert_is_acknowledged_by_the_rust_inbox() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  local r kind out rc
  for r in celestial-disk-cleanup root; do
    kind=status; [ "$r" = root ] && kind=escalation
    rc=0
    out="$(CEL_INBOX_DIR="$T/inbox" "$CEL_ROOT/bin/cel" inbox send "$r" "[disk maintenance] available=1B" \
      --from celestial-disk-cleanup --workspace plane --kind "$kind" 2>&1)" || rc=$?
    assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "queued for $r in plane" || { rm -rf "$T"; return 1; }
    assert_eq "$(jq -r --arg r "$r" 'select(.to == $r) | "\(.from) \(.kind) \(.message)"' "$T/inbox/plane.jsonl")" \
      "celestial-disk-cleanup $kind [disk maintenance] available=1B" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
