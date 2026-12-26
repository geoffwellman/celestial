# shellcheck shell=bash
# The steward's systemd user timers - the tick's, and gc's own - the unit text
# they are installed with, whether an installed unit can still fire, and how
# long ago it last did.
#
# Kept apart from lib/steward.sh because `cel doctor` reads all of this and
# must not source the whole tick to do it.
[ -n "${_CEL_STEWARD_TIMER:-}" ] && return 0
_CEL_STEWARD_TIMER=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"

STEWARD_TIMER_UNIT="cel-steward"
STEWARD_FAILED_UNIT="cel-steward-failed"
STEWARD_GC_UNIT="cel-steward-gc"
STEWARD_GC_FAILED_UNIT="cel-steward-gc-failed"
STEWARD_LABELS_UNIT="cel-steward-labels"
STEWARD_LABELS_FAILED_UNIT="cel-steward-labels-failed"
STEWARD_BOTS_UNIT="cel-steward-bots"
STEWARD_BOTS_FAILED_UNIT="cel-steward-bots-failed"

# The tick's service. Three failed ticks in a row file one notice: each
# failure starts cel-steward-failed.service (OnFailure), which counts it in
# %S/cel/steward-failures (cel steward failed), and a tick that succeeds
# clears the count (ExecStartPost runs only after a successful ExecStart).
steward_service_unit() {
  printf '%s' "[Unit]
Description=celestial steward - one proactive tick over the fleet
After=default.target
OnFailure=$STEWARD_FAILED_UNIT.service

[Service]
Type=oneshot
# A login shell, because the tick needs the per-workspace env that carries
# LINEAR_API_KEY. But a NON-INTERACTIVE login shell does not activate mise, so
# node and bun are missing from PATH and every server check fails - the shim
# directory is prepended explicitly rather than relying on shell rc files that
# only run for interactive sessions.
ExecStart=/bin/bash -lc 'export PATH=\"\$HOME/.local/share/mise/shims:\$HOME/.local/bin:\$PATH\"; exec \"$CEL_ROOT/bin/cel\" steward'
ExecStartPost=-/bin/rm -f %S/cel/steward-failures
TimeoutStartSec=600
"
}

steward_failed_unit() {
  printf '%s' "[Unit]
Description=celestial steward - count a failed tick; three in a row file one notice to root

[Service]
Type=oneshot
ExecStart=/bin/bash -lc 'exec \"$CEL_ROOT/bin/cel\" steward failed %S/cel/steward-failures'
TimeoutStartSec=60
"
}

# GC ON ITS OWN TIMER (docs/background-services.md): the gc step a tick used
# to run first, so every other step waited behind it. `cel steward --step gc
# --wait` runs it under the tick's claim - a tick running when it fires is
# waited for, never run beside - with the tick's login shell and PATH. Three
# failed runs in a row file one notice, as the tick's do, on their own count.
# IT WAITS AS LONG AS A TICK MAY RUN: the tick's unit stops it at 600 s
# (TimeoutStartSec), so a timer's tick never outlasts the wait
# (CEL_STEWARD_CLAIM_WAIT=660). A run that still waited the whole time (a run
# by hand held the claim) did nothing: exit 75, a slot skipped - neither a
# failure (SuccessExitStatus: no OnFailure, no count) nor a success (the
# count is cleared only by a run that exits 0). The wait and a sweep fit its
# timeout.
steward_gc_service_unit() {
  printf '%s' "[Unit]
Description=celestial steward - gc, on its own timer, never at the same moment as a tick
After=default.target
OnFailure=$STEWARD_GC_FAILED_UNIT.service

[Service]
Type=oneshot
Environment=CEL_STEWARD_CLAIM_WAIT=660
ExecStart=/bin/bash -lc 'export PATH=\"\$HOME/.local/share/mise/shims:\$HOME/.local/bin:\$PATH\"; exec \"$CEL_ROOT/bin/cel\" steward --step gc --wait'
SuccessExitStatus=75
ExecStopPost=-/bin/sh -c 'test \"\$\$EXIT_STATUS\" != 0 || exec rm -f %S/cel/steward-gc-failures'
TimeoutStartSec=1500
"
}

steward_gc_failed_unit() {
  printf '%s' "[Unit]
Description=celestial steward - count a failed gc run; three in a row file one notice to root

[Service]
Type=oneshot
ExecStart=/bin/bash -lc 'exec \"$CEL_ROOT/bin/cel\" steward failed %S/cel/steward-gc-failures gc'
TimeoutStartSec=60
"
}

# At the tick's interval - gc runs as often as it did inside every tick - and
# two minutes after it, so the two rarely meet; when they do, one waits.
# Rearms in any manager as the tick's timer does (steward_timer_unit).
steward_gc_timer_unit() { # <mins>
  printf '%s' "[Unit]
Description=run the celestial steward's gc every ${1}m, between its ticks

[Timer]
OnBootSec=4min
OnActiveSec=3min
OnUnitActiveSec=${1}min
Persistent=true
AccuracySec=30s

[Install]
WantedBy=timers.target
"
}

# Does gc run on its own timer here - cel-steward-gc.timer installed and
# active? Then a tick passes gc by (cel-steward's Gate::GcHere). Not
# installed, stopped, or no systemd: the tick runs gc itself, as it always
# did. Under the suite only a fixture unit directory is asked about.
steward_gc_timer_active() {
  local d; d="$(steward_timer_dir)" || return 1
  [ -e "$d/$STEWARD_GC_UNIT.timer" ] && have systemctl || return 1
  systemctl --user is-active --quiet "$STEWARD_GC_UNIT.timer" >/dev/null 2>&1
}

# THE RISK CHECKPOINT'S LABELS ON THEIR OWN TIMER, as gc's is: `--step checkpoint_labels --wait` runs under the
# tick's claim, so no tick runs beside it. Every CEL_STEWARD_CHECKPOINT_LABELS_SECS (default 3600), two minutes after
# gc's own timer. A tick passes the step by while this timer is active (cel-steward's Step::own_timer). Three failed
# runs in a row file one notice.
steward_labels_service_unit() {
  printf '%s' "[Unit]
Description=celestial steward - the risk checkpoint's labels, on their own timer, never at the same moment as a tick
After=default.target
OnFailure=$STEWARD_LABELS_FAILED_UNIT.service

[Service]
Type=oneshot
Environment=CEL_STEWARD_CLAIM_WAIT=660
ExecStart=/bin/bash -lc 'export PATH=\"\$HOME/.local/share/mise/shims:\$HOME/.local/bin:\$PATH\"; exec \"$CEL_ROOT/bin/cel\" steward --step checkpoint_labels --wait'
SuccessExitStatus=75
ExecStopPost=-/bin/sh -c 'test \"\$\$EXIT_STATUS\" != 0 || exec rm -f %S/cel/steward-labels-failures'
TimeoutStartSec=1500
"
}

steward_labels_failed_unit() {
  printf '%s' "[Unit]
Description=celestial steward - count a failed checkpoint labelling run; three in a row file one notice to root

[Service]
Type=oneshot
ExecStart=/bin/bash -lc 'exec \"$CEL_ROOT/bin/cel\" steward failed %S/cel/steward-labels-failures labels'
TimeoutStartSec=60
"
}

steward_labels_timer_unit() { # <secs>
  printf '%s' "[Unit]
Description=run the celestial steward's risk-checkpoint labels every ${1}s, between its ticks

[Timer]
OnBootSec=6min
OnActiveSec=5min
OnUnitActiveSec=${1}s
Persistent=true
AccuracySec=30s

[Install]
WantedBy=timers.target
"
}

# The labels' interval in seconds: CEL_STEWARD_CHECKPOINT_LABELS_SECS, default 3600 (anything but a positive whole number is the default).
steward_labels_secs() {
  local s="${CEL_STEWARD_CHECKPOINT_LABELS_SECS:-3600}"
  case "$s" in ''|*[!0-9]*|0) s=3600 ;; esac
  printf '%s' "$s"
}

steward_labels_timer_secs() { # <timer-file> -> seconds (empty when it has none)
  sed -n 's/^OnUnitActiveSec=\([0-9][0-9]*\)s$/\1/p' "$1" 2>/dev/null | head -1
}

# Does the labels' timer run here - installed and active? As gc's: then a tick passes the step by.
steward_labels_timer_active() {
  local d; d="$(steward_timer_dir)" || return 1
  [ -e "$d/$STEWARD_LABELS_UNIT.timer" ] && have systemctl || return 1
  systemctl --user is-active --quiet "$STEWARD_LABELS_UNIT.timer" >/dev/null 2>&1
}

# THE BOTS ON A TIMER OF THEIR OWN (docs/bots.md, b163): every minute, the PR events looked for
# (tools/bots/prwatch.mjs - a look that fails does not stop the pass) and then one pass over the bots (`cel bot
# tick`). Like gc's, it is a timer beside the tick's, written with it - but NOT under the tick's claim and no steward
# step: a bot's round can take minutes, and the tick must never wait for one. Two passes never overlap: systemd starts
# no second run of a oneshot while one runs, and `cel bot tick` beside a run by hand exits busy on its own lock. No bot
# runs unless the owner turned it on. Three failed passes in a row file one notice; a pass that succeeds clears the count.
steward_bots_service_unit() {
  printf '%s' "[Unit]
Description=celestial bots - one pass a minute: PR events noted, then each bot that is due (cel bot tick)
After=default.target
OnFailure=$STEWARD_BOTS_FAILED_UNIT.service

[Service]
Type=oneshot
ExecStart=/bin/bash -lc 'export PATH=\"\$HOME/.local/share/mise/shims:\$HOME/.local/bin:\$PATH\"; node \"$CEL_ROOT/tools/bots/prwatch.mjs\" || true; exec \"$CEL_ROOT/bin/cel\" bot tick'
ExecStopPost=-/bin/sh -c 'test \"\$\$EXIT_STATUS\" != 0 || exec rm -f %S/cel/steward-bots-failures'
TimeoutStartSec=7200
"
}

steward_bots_failed_unit() {
  printf '%s' "[Unit]
Description=celestial bots - count a failed pass; three in a row file one notice to root

[Service]
Type=oneshot
ExecStart=/bin/bash -lc 'exec \"$CEL_ROOT/bin/cel\" steward failed %S/cel/steward-bots-failures bots'
TimeoutStartSec=60
"
}

# Every minute, rearming in any manager as the tick's timer does (steward_timer_unit).
steward_bots_timer_unit() {
  printf '%s' "[Unit]
Description=run the celestial bots' pass every minute, apart from the steward's tick

[Timer]
OnBootSec=2min
OnActiveSec=1min
OnUnitActiveSec=1min
Persistent=true
AccuracySec=10s

[Install]
WantedBy=timers.target
"
}

# Beside an installed tick, the bots' units are written when any is missing or not as this cel writes them (another
# checkout's cel, an older text): reloaded, enabled and restarted, and one line says so. Silent when there is no tick
# (a box without a steward runs no bots either) or all are current. Only the installed plane writes them (2 from any
# other checkout, writing nothing); under the suite only a fixture unit directory.
steward_bots_timer_upgrade() {
  local d b bs bfs old new=0 files line c run
  d="$(steward_timer_dir)" || return 0
  [ -e "$d/$STEWARD_TIMER_UNIT.timer" ] || return 0
  b="$d/$STEWARD_BOTS_UNIT.timer"; bs="$d/$STEWARD_BOTS_UNIT.service"; bfs="$d/$STEWARD_BOTS_FAILED_UNIT.service"
  [ -e "$b" ] && [ -e "$bs" ] && [ -e "$bfs" ] || new=1
  if [ "$new" = 0 ] && [ "$(cat "$bs")" = "$(steward_bots_service_unit)" ] \
    && [ "$(cat "$bfs")" = "$(steward_bots_failed_unit)" ] && [ "$(cat "$b")" = "$(steward_bots_timer_unit)" ]; then
    return 0
  fi
  old=""; [ "$new" = 1 ] || { old="$(cel_unit_foreign_cels "$bs"; cel_unit_foreign_cels "$bfs")"; old="${old%%$'\n'*}"; }
  if ! cel_box_units_writable; then
    cel_box_units_refusal "the bots' units"
    return 2
  fi
  steward_bots_service_unit > "$bs"; steward_bots_failed_unit > "$bfs"; steward_bots_timer_unit > "$b"
  files="$bs, $b and $bfs"
  if have systemctl; then
    local cmds=(daemon-reload "enable $STEWARD_BOTS_UNIT.timer" "restart $STEWARD_BOTS_UNIT.timer")
    for c in "${cmds[@]}"; do
      # shellcheck disable=SC2086 # a verb and its unit
      if ! systemctl --user $c >/dev/null 2>&1; then
        run="$(printf 'systemctl --user %s && ' "${cmds[@]}")"
        printf 'rewrote %s but systemd did not reload it - run: %s' "$files" "${run% && }"
        return 1
      fi
    done
  fi
  if [ "$new" = 1 ]; then line="wrote $files so the bots run on their own timer, every minute"; else line="rewrote $files"; fi
  [ -z "$old" ] || line="$line - the bots ran $old; now the installed cel"
  printf '%s' "$line"
}

# The user unit directory. Under the suite only a fixture (CEL_SYSTEMD_DIR):
# without one this fails, so no test reads or writes the box's own units -
# a test that ran `env -i ... cel steward guard check` once found the real
# timer, read a stub's empty `show` as "never ticked" and mailed the real root.
steward_timer_dir() {
  if [ -z "${CEL_SYSTEMD_DIR:-}" ] && cel_under_suite; then return 1; fi
  printf '%s' "${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}"
}

# THE TIMER MUST HAVE A NEXT TRIGGER IN ANY MANAGER, HOWEVER IT STARTED.
# OnBootSec + OnUnitActiveSec + Persistent alone cannot rearm after a user
# manager restarts mid-uptime: OnBootSec has long passed, OnUnitActiveSec has
# no activation in that manager to count from, and Persistent only applies to
# OnCalendar - so list-timers shows NEXT "-" and the steward (and gc with it)
# stops running. Restarting the timer does not rearm it either.
#
# OnActiveSec fires relative to the TIMER's own activation, so every start of
# the timer - boot, manager restart, `systemctl start` - schedules a tick a
# minute later; OnUnitActiveSec then carries the cadence from that tick.
# Chosen over OnCalendar=*:0/N because it keeps any --interval exact (a
# calendar step only divides the hour cleanly for some N) and keeps ticks
# spread rather than every box firing on the same wall-clock minute.
steward_timer_unit() { # <mins>
  printf '%s' "[Unit]
Description=run the celestial steward every ${1}m

[Timer]
OnBootSec=2min
OnActiveSec=1min
OnUnitActiveSec=${1}min
# A tick missed while the box was asleep runs on wake rather than being
# skipped - a ticket moved to the trigger state overnight is still waiting.
Persistent=true
AccuracySec=30s

[Install]
WantedBy=timers.target
"
}

# Does this timer file still get a next elapse when started in a manager that
# booted long ago and never ran the service? Only triggers that do not depend
# on boot time or on a previous activation qualify.
steward_timer_rearms() { # <timer-file>
  [ -r "$1" ] || return 1
  grep -Eq '^[[:space:]]*(OnActiveSec|OnCalendar)[[:space:]]*=[[:space:]]*[^[:space:]]' "$1"
}

steward_timer_interval() { # <timer-file> -> minutes (default 5)
  local m
  m="$(sed -n 's/^[[:space:]]*OnUnitActiveSec[[:space:]]*=[[:space:]]*\([0-9][0-9]*\)min.*/\1/p' "$1" 2>/dev/null | head -1 || true)"
  printf '%s' "${m:-5}"
}

# Rewrite an installed timer that does not rearm itself, and an installed
# service that files nothing when ticks keep failing or that runs a cel other
# than the installed one (a worktree's, from a doctor run there). Beside an
# installed tick, gc's own units are written when any is missing or runs
# another cel, or its timer does not rearm or keeps another interval than the
# tick's: so `cel update`, which ends in doctor, moves a box with the old
# units only onto gc's own timer (until it runs, the tick runs gc). Silent
# and a no-op when no timer is installed or all are already current. ONLY THE
# INSTALLED PLANE WRITES THEM (cel_box_units_writable, lib/common.sh): from any
# other checkout this says so and returns 2, writing nothing - the units it
# would write would run that checkout. Under the suite only a fixture unit
# directory is read or written.
steward_timer_upgrade() {
  local d f s fs g gs gfs l ls lfs files="" what="" old="" gold lold rearm=1 notice=1 tick=0 gc=0 gnew=0 lab=0 lnew=0 fresh=1 mins secs verb line run
  d="$(steward_timer_dir)" || return 0
  f="$d/$STEWARD_TIMER_UNIT.timer"; s="$d/$STEWARD_TIMER_UNIT.service"
  fs="$d/$STEWARD_FAILED_UNIT.service"
  g="$d/$STEWARD_GC_UNIT.timer"; gs="$d/$STEWARD_GC_UNIT.service"
  gfs="$d/$STEWARD_GC_FAILED_UNIT.service"
  l="$d/$STEWARD_LABELS_UNIT.timer"; ls="$d/$STEWARD_LABELS_UNIT.service"
  lfs="$d/$STEWARD_LABELS_FAILED_UNIT.service"
  [ -e "$f" ] || return 0
  steward_timer_rearms "$f" || rearm=0
  [ ! -e "$s" ] || grep -qx "OnFailure=$STEWARD_FAILED_UNIT.service" "$s" || notice=0
  old="$(cel_unit_foreign_cels "$s"; cel_unit_foreign_cels "$fs")"; old="${old%%$'\n'*}"
  { [ "$rearm" = 1 ] && [ "$notice" = 1 ] && [ -z "$old" ]; } || tick=1
  mins="$(steward_timer_interval "$f")"
  [ -e "$g" ] && [ -e "$gs" ] && [ -e "$gfs" ] || gnew=1
  gold="$(cel_unit_foreign_cels "$gs"; cel_unit_foreign_cels "$gfs")"; gold="${gold%%$'\n'*}"
  { [ "$gnew" = 0 ] && [ -z "$gold" ] && steward_timer_rearms "$g" \
    && grep -qx 'SuccessExitStatus=75' "$gs" \
    && [ "$(steward_timer_interval "$g")" = "$mins" ]; } || gc=1
  # Only an explicit install sets the cadence. Upgrades keep the box's timer.
  secs="$(steward_labels_timer_secs "$l" || true)"
  [[ "$secs" =~ ^[1-9][0-9]*$ ]] || secs=3600
  [ -e "$l" ] && [ -e "$ls" ] && [ -e "$lfs" ] || lnew=1
  lold="$(cel_unit_foreign_cels "$ls"; cel_unit_foreign_cels "$lfs")"; lold="${lold%%$'\n'*}"
  { [ "$lnew" = 0 ] && [ -z "$lold" ] && steward_timer_rearms "$l" \
    && grep -qx 'SuccessExitStatus=75' "$ls" \
    && [ "$(steward_labels_timer_secs "$l")" = "$secs" ]; } || lab=1
  [ "$tick" = 1 ] || [ "$gc" = 1 ] || [ "$lab" = 1 ] || return 0
  if ! cel_box_units_writable; then
    cel_box_units_refusal "the steward unit"
    return 2
  fi
  if [ "$rearm" = 0 ]; then
    steward_timer_unit "$mins" > "$f"
    files="$f"; what="so it rearms after a manager restart"; fresh=0
  fi
  if [ "$notice" = 0 ] || [ -n "$old" ]; then
    if [ -e "$s" ]; then steward_service_unit > "$s"; files="${files:+$files and }$s"
    else files="${files:+$files and }$fs"; fi
    steward_failed_unit > "$fs"
    [ "$notice" = 1 ] || what="${what:+$what, and }so three failed ticks in a row file a notice"
    fresh=0
  fi
  if [ "$gc" = 1 ]; then
    steward_gc_service_unit > "$gs"; steward_gc_failed_unit > "$gfs"; steward_gc_timer_unit "$mins" > "$g"
    files="${files:+$files and }$gs, $g and $gfs"
    [ "$gnew" = 0 ] || what="${what:+$what, and }so gc runs on its own timer, between ticks"
    [ "$gnew" = 1 ] || fresh=0
    old="${old:-$gold}"
  fi
  if [ "$lab" = 1 ]; then
    steward_labels_service_unit > "$ls"; steward_labels_failed_unit > "$lfs"; steward_labels_timer_unit "$secs" > "$l"
    files="${files:+$files and }$ls, $l and $lfs"
    [ "$lnew" = 0 ] || what="${what:+$what, and }so the risk checkpoint's labels run on their own timer, between ticks"
    [ "$lnew" = 1 ] || fresh=0
    old="${old:-$lold}"
  fi
  if have systemctl; then
    # A failed reload leaves the manager on the old unit, and a recent tick
    # from it would let the health check pass over a repair never applied.
    # The tick's timer is restarted only when its own units changed: a
    # restart moves its next tick.
    local cmds=(daemon-reload) c
    [ "$tick" = 0 ] || cmds+=("restart $STEWARD_TIMER_UNIT.timer")
    [ "$gc" = 0 ] || cmds+=("enable $STEWARD_GC_UNIT.timer" "restart $STEWARD_GC_UNIT.timer")
    [ "$lab" = 0 ] || cmds+=("enable $STEWARD_LABELS_UNIT.timer" "restart $STEWARD_LABELS_UNIT.timer")
    for c in "${cmds[@]}"; do
      # shellcheck disable=SC2086 # a verb and its unit
      if ! systemctl --user $c >/dev/null 2>&1; then
        run="$(printf 'systemctl --user %s && ' "${cmds[@]}")"
        printf 'rewrote %s but systemd did not reload it - run: %s' "$files" "${run% && }"
        return 1
      fi
    done
  fi
  verb=rewrote; [ "$fresh" = 0 ] || verb=wrote
  line="$verb $files${what:+ $what}"
  [ -z "$old" ] || line="$line - the steward ran $old; now the installed cel"
  printf '%s' "$line"
}

# One notice to root, in the box's first registered workspace, under a fixed
# key: an open item with the key takes it, so one condition is one item.
# Under the suite it is sent only into the suite's own data home: an inbox
# under the box's real one (~/.local/share of the passwd home - where a test
# that dropped its XDG_DATA_HOME, as `env -i` does, would send it) is refused.
# _steward_timer_send says whether the inbox took it (a notice that must not
# be lost - lib/rt.sh rt_skew_note - is tried again until it does).
_steward_timer_notice() { _steward_timer_send "$@" || true; }
_steward_timer_send() { # <key> <message>
  local ws
  if cel_under_suite && ! _steward_timer_notice_isolated; then
    printf 'steward: notice %s not sent - under the suite its inbox would be the box'\''s own\n' "$1" >&2
    return 1
  fi
  # shellcheck source=lib/registry.sh
  . "${BASH_SOURCE[0]%/*}/registry.sh"
  ws="$(registry_names 2>/dev/null | head -n1)" || ws=""
  [ -n "$ws" ] || return 1
  CEL_SENT_BY_CEL=1 "$CEL_ROOT/bin/cel" inbox send root "$2" --from steward --workspace "$ws" --kind blocked --fp "$1" >/dev/null 2>&1
}
_steward_timer_notice_isolated() { # -> 0 when the inbox a notice goes to is not the box's real one
  local home inbox real
  home="$(cel_passwd_home)" || return 1
  real="$(readlink -m -- "$home/.local/share")"
  inbox="$(readlink -m -- "${CEL_INBOX_DIR:-${XDG_DATA_HOME:-${HOME:-$home}/.local/share}/cel/inbox}")"
  case "$inbox/" in "$real"/*) return 1 ;; esac
}

# ...and takes it down once a later check finds the condition gone: every open
# item under the key, then one `cleared:` line (lib/steward-legacy.sh _steward_clear,
# for callers outside the steward). Nothing open, nothing said; the same
# fence under the suite as the notice.
_steward_timer_resolve() { # <key> <message>
  local ws ids id n=0
  if cel_under_suite && ! _steward_timer_notice_isolated; then return 0; fi
  # shellcheck source=lib/registry.sh
  . "${BASH_SOURCE[0]%/*}/registry.sh"
  ws="$(registry_names 2>/dev/null | head -n1)" || ws=""
  [ -n "$ws" ] || return 0
  ids="$("$CEL_ROOT/bin/cel" inbox open --fp "$1" --from steward --for root --workspace "$ws" 2>/dev/null)" || return 0
  for id in $ids; do
    if CEL_SENT_BY_CEL=1 "$CEL_ROOT/bin/cel" inbox resolve "$id" --by steward --workspace "$ws" >/dev/null 2>&1; then n=$((n + 1)); fi
  done
  [ "$n" -gt 0 ] || return 0
  CEL_SENT_BY_CEL=1 "$CEL_ROOT/bin/cel" inbox send root "cleared: $2" --from steward --workspace "$ws" --kind status >/dev/null 2>&1 || true
}

# `cel steward failed <counter-file> [gc|labels|bots]` (internal, cel-steward-failed.service;
# with gc, cel-steward-gc-failed.service; with labels, cel-steward-labels-failed.service; with bots,
# cel-steward-bots-failed.service): one more failed tick (or gc, labels or bots run); the third in a row
# files one notice. The
# count is cleared by the next one that succeeds (the service's ExecStartPost). Ticks
# refused because the runtime is not the checkout's are named by the refused ticks
# themselves, with the reason (lib/rt.sh rt_skew_note): while that skew is recorded, this
# notice, which could not say why, is not filed.
cmd_steward_failed() { # <counter-file> [gc|labels|bots]
  [ -n "${1:-}" ] && { [ $# -eq 1 ] || { [ $# -eq 2 ] && { [ "$2" = gc ] || [ "$2" = labels ] || [ "$2" = bots ]; }; }; } \
    || die "usage: cel steward failed <counter-file> [gc|labels|bots] (internal: $STEWARD_FAILED_UNIT.service, $STEWARD_GC_FAILED_UNIT.service, $STEWARD_LABELS_FAILED_UNIT.service, $STEWARD_BOTS_FAILED_UNIT.service)"
  local f="$1" n
  mkdir -p "${f%/*}" || return 1
  n="$(cat "$f" 2>/dev/null || true)"; [[ "$n" =~ ^[0-9]+$ ]] || n=0
  n=$((n + 1))
  printf '%s\n' "$n" > "$f"
  [ "$n" -eq 3 ] || return 0
  # shellcheck source=lib/rt.sh
  . "${BASH_SOURCE[0]%/*}/rt.sh"
  [ ! -e "$(rt_skew_file)" ] || return 0
  if [ "${2:-}" = gc ]; then
    _steward_timer_notice steward-gc-failing \
      "steward: its last 3 gc runs failed in a row - read journalctl --user -u $STEWARD_GC_UNIT. The next gc run that succeeds clears the count."
    return 0
  fi
  if [ "${2:-}" = labels ]; then
    _steward_timer_notice steward-labels-failing \
      "steward: its last 3 checkpoint labelling runs failed in a row - read journalctl --user -u $STEWARD_LABELS_UNIT. The next run that succeeds clears the count."
    return 0
  fi
  if [ "${2:-}" = bots ]; then
    _steward_timer_notice steward-bots-failing \
      "steward: its last 3 bots passes failed in a row - read journalctl --user -u $STEWARD_BOTS_UNIT. The next pass that succeeds clears the count."
    return 0
  fi
  _steward_timer_notice steward-tick-failing \
    "steward: its last 3 ticks failed in a row - read journalctl --user -u $STEWARD_TIMER_UNIT. The next tick that succeeds clears the count."
}

# How long a just-restarted timer counts as repaired: its OnActiveSec=1min
# (+30s accuracy) first tick, with room to spare. Restarting leaves
# LastTriggerUSec as it was, so without this the next once-a-minute guard tick
# would see the same old trigger, restart the timer again and reset its
# countdown - and the timer might never fire. tick.rs REPAIR_GRACE_SECS too.
STEWARD_TIMER_REPAIR_GRACE=180

# `cel steward guard check` (internal): root's guard tick found the steward's
# timer stopped or its last tick old, and asks here, as the owner. The verdict
# is steward_timer_health's (three intervals, or no next trigger); a failing
# one is repaired by restarting the timer - its OnActiveSec ticks a minute
# later - with one notice to root per stale episode (keyed by the last
# trigger the timer had, which no restart moves). A timer active for under
# STEWARD_TIMER_REPAIR_GRACE seconds and armed is that repair still pending:
# left alone. Healthy, or no timer installed: nothing.
steward_guard_check() {
  local d line rc out ae next mono now le
  d="$(steward_timer_dir)" || return 0
  [ -e "$d/$STEWARD_TIMER_UNIT.timer" ] || return 0
  rc=0; line="$(steward_timer_health)" || rc=$?
  case "$rc" in
    0) return 0 ;;
    # systemd said nothing about the timer: not evidence it stopped
    2) printf 'steward guard: %s - nothing restarted\n' "$line" >&2; return 0 ;;
  esac
  out="$(systemctl --user show "$STEWARD_TIMER_UNIT.timer" -p ActiveEnterTimestamp -p LastTriggerUSec -p NextElapseUSecRealtime -p NextElapseUSecMonotonic 2>/dev/null || true)"
  ae="$(_steward_timer_epoch "$(printf '%s\n' "$out" | sed -n 's/^ActiveEnterTimestamp=//p' | head -1)")"
  le="$(_steward_timer_epoch "$(printf '%s\n' "$out" | sed -n 's/^LastTriggerUSec=//p' | head -1)")"
  next="$(printf '%s\n' "$out" | sed -n 's/^NextElapseUSecRealtime=//p' | head -1)"
  mono="$(printf '%s\n' "$out" | sed -n 's/^NextElapseUSecMonotonic=//p' | head -1)"
  case "$next" in n/a|0) next="" ;; esac
  case "$mono" in 0|infinity|n/a) mono="" ;; esac
  # test-only seam, honoured only under the suite
  now=""; [ -n "${CEL_TESTING:-}" ] && now="${CEL_STEWARD_NOW:-}"
  [ -n "$now" ] || now="$(date +%s)"
  if [ -n "$ae" ] && [ $((now - ae)) -lt "$STEWARD_TIMER_REPAIR_GRACE" ] && [ -n "$next$mono" ]; then
    return 0
  fi
  steward_timer_upgrade >/dev/null || true
  if systemctl --user restart "$STEWARD_TIMER_UNIT.timer" >/dev/null 2>&1; then
    _steward_timer_notice "steward-timer-stale-${le:-never}" "steward guard: ${line%% - *}. I restarted $STEWARD_TIMER_UNIT.timer; its next tick is due within a minute."
    printf 'steward guard: %s - restarted %s.timer\n' "${line%% - *}" "$STEWARD_TIMER_UNIT"
    return 0
  fi
  _steward_timer_notice "steward-timer-stale-${le:-never}" "steward guard: ${line%% - *}, and restarting $STEWARD_TIMER_UNIT.timer failed - repair it by hand: ${line##*[Rr]epair: }"
  printf 'steward guard: %s - could not restart %s.timer\n' "${line%% - *}" "$STEWARD_TIMER_UNIT" >&2
  return 1
}

# systemd timestamp ("<Day> YYYY-MM-DD HH:MM:SS <TZ>") -> epoch; empty for
# n/a, 0 or unparseable.
_steward_timer_epoch() {
  case "$1" in ""|n/a|0) return 0 ;; esac
  date -d "$1" +%s 2>/dev/null || true
}

# The doctor verdict on the steward's last tick - with gc, on gc's last run
# from its own timer. Prints one line and returns 1 when it is a failure: a
# tick older than three intervals, or a timer with no next trigger at all.
# Prints nothing when no timer is installed. A `show` that fails or names no
# LastTriggerUSec is UNKNOWN (2): "never ticked" needs systemd to say so.
steward_timer_health() { # [gc|labels]
  local unit="$STEWARD_TIMER_UNIT" who=steward ev=tick evd=ticked
  [ "${1:-}" != gc ] || unit="$STEWARD_GC_UNIT" who="steward gc" ev=run evd=run
  local d f; d="$(steward_timer_dir)" || return 0
  [ "${1:-}" != labels ] || unit="$STEWARD_LABELS_UNIT" who="steward labels" ev=run evd=run
  f="$d/$unit.timer"
  if [ ! -e "$f" ]; then
    [ "${1:-}" = labels ] && [ -e "$d/$STEWARD_TIMER_UNIT.timer" ] || return 0
    printf '%s.timer missing - repair: cel steward --install && systemctl --user restart %s.timer' "$unit" "$unit"
    return 1
  fi
  have systemctl || return 0
  local mins out last next mono now le ne age repair src=0 secs interval
  mins="$(steward_timer_interval "$f")"
  secs=$((mins * 60)) interval="${mins}m"
  if [ "${1:-}" = labels ]; then
    secs="$(steward_labels_timer_secs "$f")"
    [[ "$secs" =~ ^[1-9][0-9]*$ ]] || secs=3600
    interval="${secs}s"
  fi
  repair="systemctl --user start $unit.service && systemctl --user restart $unit.timer"
  out="$(systemctl --user show "$unit.timer" -p LastTriggerUSec -p NextElapseUSecRealtime -p NextElapseUSecMonotonic -p SubState 2>/dev/null)" || src=$?
  if grep -Eq '^SubState=(failed|dead)$' <<<"$out"; then
    printf '%s timer stopped or failed - repair: %s' "$who" "$repair"; return 1
  fi
  if [ "$src" -ne 0 ] || ! grep -q '^LastTriggerUSec=' <<<"$out"; then
    printf '%s timer state unknown - systemctl --user show %s.timer gave no answer' "$who" "$unit"
    return 2
  fi
  last="$(printf '%s\n' "$out" | sed -n 's/^LastTriggerUSec=//p' | head -1)"
  next="$(printf '%s\n' "$out" | sed -n 's/^NextElapseUSecRealtime=//p' | head -1)"
  # test-only seam, honoured only under the suite
  now=""; [ -n "${CEL_TESTING:-}" ] && now="${CEL_STEWARD_NOW:-}"
  [ -n "$now" ] || now="$(date +%s)"
  # A timer with only monotonic triggers (this one) reports its next elapse
  # in NextElapseUSecMonotonic and leaves the realtime field empty; either
  # being set means the timer will fire.
  mono="$(printf '%s\n' "$out" | sed -n 's/^NextElapseUSecMonotonic=//p' | head -1)"
  le="$(_steward_timer_epoch "$last")"; ne="$(_steward_timer_epoch "$next")"
  case "$mono" in ""|0|infinity|n/a) mono="" ;; esac
  # While a tick is running systemd reports the next elapse as infinity; the
  # timer rearms when the service finishes, so a running tick is armed.
  printf '%s\n' "$out" | grep -qx 'SubState=running' && mono=running
  # Never ticked in this manager but armed is a fresh install or a manager
  # that just restarted with a unit that rearms - not a failure yet.
  if [ -z "$le" ] && { [ -n "$ne" ] || [ -n "$mono" ]; }; then
    printf '%s timer armed, no %s yet in this systemd manager' "$who" "$ev"; return 0
  fi
  if [ -z "$le" ]; then
    printf '%s has never %s in this systemd manager - repair: %s' "$who" "$evd" "$repair"; return 1
  fi
  age=$(( now - le ))
  if [ "$age" -gt $(( 3 * secs )) ]; then
    printf '%s last %s %sm ago (interval %s) - the timer is not firing. Repair: %s' \
      "$who" "$ev" "$((age / 60))" "$interval" "$repair"
    return 1
  fi
  if [ -z "$ne" ] && [ -z "$mono" ]; then
    printf '%s timer has no next trigger - repair: %s' "$who" "$repair"; return 1
  fi
  printf '%s last %s %sm ago, timer armed' "$who" "$ev" "$((age / 60))"
}
