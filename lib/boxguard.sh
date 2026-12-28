# shellcheck shell=bash
# THE BOX SURVIVES MEMORY PRESSURE: nothing heavy starts when the box cannot
# afford it, and an OOM-killed user manager comes back.
#
# Five guards live here, all small and all overridable by env for the suite:
#   - the admission floor: MemAvailable under a floor, or under twice it while
#     the kernel shows real memory stalls (PSI), or - only where PSI cannot be
#     read - with swap mostly used (boxguard_admit);
#   - the warning line: below it the steward warns the product agents and gc
#     stops idle agents sooner (boxguard_pressure);
#   - one heavy build at a time across the box (cel box build-slot -- <cmd>);
#   - a system-level watchdog for the user manager (cel steward guard), which also restarts a stopped steward timer.
#   - the free-space floor for the disk (FREE_FLOOR_GB): a build that would leave less free than it is not started (boxguard_build_room); cel doctor's disk line reads the same floor.
[ -n "${_CEL_BOXGUARD:-}" ] && return 0
_CEL_BOXGUARD=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/rustenv.sh
. "${BASH_SOURCE[0]%/*}/rustenv.sh"

_boxguard_num() { # <value> <default>
  if [[ "${1:-}" =~ ^[0-9]+$ ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi
}
_boxguard_cfg() { # <env value> <section> <key> <default>
  local v="$1"
  [ -n "$v" ] || v="$(cel_config_get "$2" "$3" 2>/dev/null || true)"
  _boxguard_num "$v" "$4"
}

# The memory thresholds: CEL_BOX_<NAME> (else CEL_HOST_<NAME>), then the
# config's `box:` section, then a `host:` section (the one-day-old spelling,
# read until CEL_RENAMES_UNTIL; cel doctor warns while one is left), then the
# default. box wins wherever both are set.
_boxguard_box_cfg() { # <NAME> <key> <default>
  local v
  v="$(cel_box_env "$1")" || v=""
  [ -n "$v" ] || v="$(cel_config_get box "$2" 2>/dev/null || true)"
  [ -n "$v" ] || v="$(cel_config_get host "$2" 2>/dev/null || true)"
  _boxguard_num "$v" "$3"
}

# Thresholds: env first (the suite), then config (box), then the default.
boxguard_min_avail_mb() { _boxguard_box_cfg MIN_AVAIL_MB min_available_mb 3072; }
boxguard_max_swap_pct() { _boxguard_box_cfg MAX_SWAP_PCT max_swap_pct 80; }
boxguard_warn_avail_mb() { _boxguard_box_cfg WARN_AVAIL_MB warn_available_mb 5120; }
boxguard_build_slots() { _boxguard_cfg "${CEL_BUILD_SLOTS:-}" build slots 1; }

# `avail_mb swap_pct` - from the same CEL_MEMINFO seam lib/memory.sh reads.
# Unreadable is UNKNOWN and prints `-1 -1`: no guard may turn "could not ask"
# into "the box is full".
boxguard_read() {
  # The suite never measures the box it happens to run on: only a fixture.
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_MEMINFO:-}" ]; then printf -- '-1 -1\n'; return 0; fi
  awk '
    /^MemTotal:/     { t = $2 }
    /^MemAvailable:/ { a = $2 }
    /^SwapTotal:/    { st = $2 }
    /^SwapFree:/     { sf = $2 }
    END {
      if (t + 0 <= 0) { print "-1 -1"; exit }
      sp = (st + 0 > 0) ? int((st - sf) * 100 / st) : 0
      printf "%d %d\n", a / 1024, sp
    }' "${CEL_MEMINFO:-/proc/meminfo}" 2>/dev/null || printf -- '-1 -1\n'
}

_boxguard_gb() { awk -v mb="$1" 'BEGIN { printf "%.1f", mb / 1024 }'; }

# ── the free-space floor ─────────────────────────────────────────────────────
# THE BOX'S FREE-SPACE FLOOR, one setting for every check that reads it:
# FREE_FLOOR_GB (cel_box_env: CEL_BOX_FREE_FLOOR_GB, else CEL_HOST_FREE_FLOOR_GB),
# in whole GiB (2^30 bytes), read in base 10 (a leading zero is not octal).
# Unset, or not a whole number, it is 20; 0 turns the checks off. cel doctor's
# disk line (box_doctor_line) and both image builds read it here, and nowhere else.
BOXGUARD_GIB=1073741824
BOXGUARD_FREE_FLOOR_GB_DEFAULT=20
boxguard_free_floor_gb() {
  local v
  v="$(cel_box_env FREE_FLOOR_GB)" || v=""
  case "$v" in '' | *[!0-9]*) v=$BOXGUARD_FREE_FLOOR_GB_DEFAULT ;; esac
  printf '%s' "$((10#$v))"
}
# Free bytes on the filesystem holding $HOME; fails when they cannot be read.
boxguard_free_bytes() {
  local n
  n="$(df -P -B1 "$HOME" 2>/dev/null | awk 'NR==2{print $4}')" || n=""
  case "$n" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s' "$n"
}
# A byte count in GiB, to one decimal: "4.0 GiB".
boxguard_gib() { awk -v b="$1" 'BEGIN { printf "%.1f GiB", b / 1073741824 }'; }
# THE ROOM CHECK for a build that will take <bytes>: it goes ahead only when the
# free space it leaves stays at or above the floor. 0 to go ahead; else 1 with
# the reason in one line. Free space that cannot be read never holds a build back.
boxguard_build_room() { # <bytes the build takes>
  local size="$1" floor free
  floor="$(boxguard_free_floor_gb)"
  [ "$floor" -gt 0 ] || return 0
  free="$(boxguard_free_bytes)" || return 0
  [ $((free - size)) -lt $((floor * BOXGUARD_GIB)) ] || return 0
  printf '%s free, and building it (about %s) would leave less than the %s GiB floor (CEL_BOX_FREE_FLOOR_GB)' \
    "$(boxguard_gib "$free")" "$(boxguard_gib "$size")" "$floor"
  return 1
}

# PSI, when the kernel has it: /proc/pressure/memory `avg60` is the share of
# the last minute tasks stalled on memory (`some` = at least one task, `full` =
# every runnable task) - stalls actually happening, which no MemAvailable or
# swap reading can show. Unreadable PSI is no signal. The suite reads only the
# CEL_PSI_MEMORY fixture.
# avg60 is rounded to the nearest whole percent (9.9 reads as 10), not truncated.
boxguard_psi_field() { # some|full -> integer avg60, or return 1 when unreadable
  local f="${CEL_PSI_MEMORY:-}"
  if [ -z "$f" ]; then [ -n "${CEL_TESTING:-}" ] && return 1; f=/proc/pressure/memory; fi
  awk -v k="$1" '$1 == k { for (i = 1; i <= NF; i++) if ($i ~ /^avg60=/) { sub(/avg60=/, "", $i); printf "%d\n", $i + 0.5; found = 1 } }
       END { exit !found }' "$f" 2>/dev/null
}
boxguard_psi_full() { boxguard_psi_field full; }
boxguard_psi_some() { boxguard_psi_field some; }
boxguard_psi_some_pct() { _boxguard_box_cfg PSI_SOME_PCT psi_some_pct 10; }
boxguard_psi_full_pct() { _boxguard_box_cfg PSI_FULL_PCT psi_full_pct 10; }

# 0 = stalling now (some or full avg60 at its threshold), 1 = PSI readable and
# calm, 2 = PSI unreadable. Prints the stall sentence fragment when stalling.
_boxguard_stalls() {
  local some full ok=0
  some="$(boxguard_psi_some)" || some=""
  full="$(boxguard_psi_full)" || full=""
  [ -n "$some$full" ] || return 2
  if [ -n "$some" ] && [ "$some" -ge "$(boxguard_psi_some_pct)" ]; then ok=1; fi
  if [ -n "$full" ] && [ "$full" -ge "$(boxguard_psi_full_pct)" ]; then ok=1; fi
  [ "$ok" -eq 1 ] || return 1
  printf 'memory stalls at some %s%% / full %s%%' "${some:-?}" "${full:-?}"
}

# PRESSURE IS LOW MemAvailable, NOT SWAP, AND SWAP FULLNESS NEVER RAISES A
# LINE BY ITSELF: idle agents' cold pages keep swap near full while PSI reads
# ~0. A swap clause would double both lines permanently. The rule:
#   pressured below <line>  =  avail < line,
#                           or avail < 2*line AND the kernel shows stalls
#                              (PSI some/full avg60 at box.psi_some_pct /
#                              box.psi_full_pct, default 10 each),
#                           or avail < 2*line, PSI UNREADABLE and swap over
#                              box.max_swap_pct (so a box without PSI keeps
#                              its protection).
# High swap with plenty available, or with calm PSI, is doctor info only.
# Admission and the warning line both go through this one helper.
_boxguard_under() { # <avail> <swap> <line-mb>
  [ "$1" -lt "$3" ] && return 0
  [ "$1" -lt $(( $3 * 2 )) ] || return 1
  local rc=0; _boxguard_stalls >/dev/null || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) [ "$2" -gt "$(boxguard_max_swap_pct)" ] ;;
  esac
}

# What drove an under-the-line verdict: the floor itself, or stalls / swap.
_boxguard_driver() { # <avail> <swap> <line-mb>
  local st rc=0
  if [ "$1" -lt "$3" ]; then printf 'free memory is below the floor'; return 0; fi
  st="$(_boxguard_stalls)" || rc=$?
  if [ "$rc" -eq 0 ]; then printf '%s with under %s GB free' "$st" "$(_boxguard_gb $(( $3 * 2 )))"
  elif [ "$rc" -eq 2 ]; then printf 'swap over %s%% with no PSI and under %s GB free' "$(boxguard_max_swap_pct)" "$(_boxguard_gb $(( $3 * 2 )))"
  else printf 'no stall or swap driver'; fi
}

# THE DOUBLED BAND: PSI readable -> it applies only while memory stalls reach
# the thresholds; unreadable -> the swap rule, which is off at box.max_swap_pct
# >= 100 (swap can never exceed 100%), leaving the plain floor and nothing else.
# Every sentence says so instead of naming a band that cannot fire.
_boxguard_band_text() { # "<or X GB while ...>" or nothing
  local pct rc=0; pct="$(boxguard_max_swap_pct)"
  _boxguard_stalls >/dev/null || rc=$?
  if [ "$rc" -eq 2 ]; then
    [ "$pct" -ge 100 ] 2>/dev/null && return 0
    printf ', or %s GB with swap over %s%% (PSI unreadable)' "$(_boxguard_gb $(( $(boxguard_min_avail_mb) * 2 )))" "$pct"
  else
    printf ', or %s GB while memory stalls reach some %s%% / full %s%%' "$(_boxguard_gb $(( $(boxguard_min_avail_mb) * 2 )))" "$(boxguard_psi_some_pct)" "$(boxguard_psi_full_pct)"
  fi
}

# 0 = admit. 1 = refuse, with the plain sentence on stdout.
boxguard_admit() {
  local avail swap min
  read -r avail swap <<<"$(boxguard_read)"
  [ "${avail:--1}" -ge 0 ] || return 0
  min="$(boxguard_min_avail_mb)"
  if _boxguard_under "$avail" "$swap" "$min"; then
    printf 'box memory low: %s GB free, swap %s%% - not starting (%s; floor %s GB free%s; cel doctor names what is holding it)\n' \
      "$(_boxguard_gb "$avail")" "$swap" "$(_boxguard_driver "$avail" "$swap" "$min")" "$(_boxguard_gb "$min")" "$(_boxguard_band_text)"
    return 1
  fi
  return 0
}

# 0 = the box is below the warning line, or inside the stall-doubled floor
# (same _boxguard_under rule as admission), or PSI full stalls reach the line.
boxguard_pressure() {
  local avail swap psi
  read -r avail swap <<<"$(boxguard_read)"
  if psi="$(boxguard_psi_full)" && [ "$psi" -ge "$(boxguard_psi_full_pct)" ]; then
    return 0
  fi
  [ "${avail:--1}" -ge 0 ] || return 1
  # Stalls widen the band only up to 2x the REFUSE floor, never 2x the
  # warning line, so cold swap with plenty free does not warn.
  [ "$avail" -lt "$(boxguard_warn_avail_mb)" ] && return 0
  _boxguard_under "$avail" "$swap" "$(boxguard_min_avail_mb)"
}

# The sentence the steward sends. "Start nothing heavy" only when the box is
# under the admission floor; above it it says what is happening, nothing more.
boxguard_warning_text() { # [what-gc-did]
  local avail swap
  read -r avail swap <<<"$(boxguard_read)"
  local why psi
  if [ "$avail" -lt "$(boxguard_warn_avail_mb)" ]; then
    why="free memory is below the $(_boxguard_gb "$(boxguard_warn_avail_mb)") GB warning line"
  elif psi="$(boxguard_psi_full)" && [ "$psi" -ge "$(boxguard_psi_full_pct)" ] \
      && ! _boxguard_under "$avail" "$swap" "$(boxguard_min_avail_mb)"; then
    why="memory stalls at full ${psi}%"
  else
    why="$(_boxguard_driver "$avail" "$swap" "$(boxguard_min_avail_mb)")"
  fi
  local msg="box memory under the warning line: $(_boxguard_gb "$avail") GB free, swap ${swap}% ($why) - ${1:-no idle agent was stoppable}."
  if ! boxguard_admit >/dev/null; then
    msg="$msg Start nothing heavy until it recovers (the floor is $(_boxguard_gb "$(boxguard_min_avail_mb)") GB free$(_boxguard_band_text))."
  fi
  printf '%s\n' "$msg"
}

# Half the cores, at least one: concurrent full-width cargo builds overload
# the box.
boxguard_cargo_jobs() {
  if [[ "${CEL_CARGO_JOBS:-}" =~ ^[1-9][0-9]*$ ]]; then printf '%s' "$CEL_CARGO_JOBS"; return 0; fi
  local n; n="$(nproc 2>/dev/null || printf 2)"
  n=$(( n / 2 )); [ "$n" -ge 1 ] || n=1
  printf '%s' "$n"
}

# ── one heavy build at a time ────────────────────────────────────────────────
_boxguard_slot_dir() { printf '%s' "${CEL_BUILD_SLOT_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/build-slot}"; }

# Who holds a slot: `slot-N.holder`, written (0600) by the holder once it has
# the lock and removed when its command returns - its pid and that pid's
# kernel start time, when it took the slot, its working directory and a label
# (CEL_BUILD_SLOT_LABEL, else the command's name; never its arguments, which
# can carry anything). A waiter names a holder only while that slot's lock is
# really held and the recorded pid is still the same process (pid and start
# time): a file a dead holder left, or a pid the kernel gave to another
# process since, names nobody.
_boxguard_pid_start() { # <pid> -> its kernel start time (stat field 22)
  local stat f
  read -r stat <"/proc/$1/stat" 2>/dev/null || return 1
  read -ra f <<<"${stat##*) }"
  [[ "${f[19]:-}" =~ ^[0-9]+$ ]] && printf '%s' "${f[19]}"
}
# Written whole or not at all, under a hidden name first: `wait-*` and
# `slot-*.holder` never match it, so no reader sees (or, finding it unreadable,
# removes) a record half written.
_boxguard_slot_record() { # <file> <pid> <label>
  local start tmp="${1%/*}/.${1##*/}.$2.tmp"
  start="$(_boxguard_pid_start "$2")" || return 0
  ( umask 077
    printf '%s\t%s\t%s\t%s\t%s\n' "$2" "$start" "$(date +%s)" "${PWD//[$'\t\n']/ }" "$3" >"$tmp" && mv -f "$tmp" "$1"
  ) 2>/dev/null || rm -f "$tmp"
}
_boxguard_slot_holders() { # <dir> <slots> -> "pid P since HH:MM in DIR: LABEL" lines
  local i fd pid start since cwd label
  for ((i = 0; i < $2; i++)); do
    exec {fd}>"$1/slot-$i.lock" || continue
    if flock -n "$fd"; then exec {fd}>&-; continue; fi   # free now: nobody to name
    exec {fd}>&-
    IFS=$'\t' read -r pid start since cwd label <"$1/slot-$i.holder" 2>/dev/null || continue
    [[ "$pid" =~ ^[0-9]+$ ]] && [ "$(_boxguard_pid_start "$pid")" = "$start" ] || continue
    printf 'pid %s since %s in %s: %s\n' "$pid" "$(date -d "@$since" '+%H:%M' 2>/dev/null || printf '%s' "$since")" "$cwd" "$label"
  done
}

# Who waits for a slot: `wait-<pid>`, the same record as a holder's, written
# when a build starts waiting and removed when it gets one. Counted only
# while that process lives (pid and start time); a record a waiter that died
# left behind is removed as it is counted.
boxguard_slot_waiters() { # [dir] -> how many builds wait for a slot now
  local dir="${1:-$(_boxguard_slot_dir)}" f pid start n=0
  for f in "$dir"/wait-*; do
    [ -f "$f" ] || continue
    IFS=$'\t' read -r pid start _ <"$f" 2>/dev/null || { rm -f -- "$f"; continue; }
    if [[ "$pid" =~ ^[0-9]+$ ]] && [ "$(_boxguard_pid_start "$pid")" = "$start" ]; then
      n=$((n + 1))
    else
      rm -f -- "$f"
    fi
  done
  printf '%s\n' "$n"
}

# How many of the slots are held now.
boxguard_slots_held() { # [dir] [slots]
  local dir="${1:-$(_boxguard_slot_dir)}" slots="${2:-$(boxguard_build_slots)}" i fd n=0
  for ((i = 0; i < slots; i++)); do
    [ -e "$dir/slot-$i.lock" ] || continue
    exec {fd}>"$dir/slot-$i.lock" || continue
    if flock -n "$fd"; then :; else n=$((n + 1)); fi
    exec {fd}>&-
  done
  printf '%s\n' "$n"
}

# THE WAIT NAMES WHO IS IN FRONT, AND KEEPS NAMING IT. The first line comes
# at once and a reminder every CEL_BUILD_SLOT_REPEAT seconds (55: under a
# minute even with the poll's own sleep), each asking again, since the holder
# may have changed. A caller that captures this command's output (tests/run.sh
# keeps cargo's for its report) can name a descriptor in CEL_BUILD_SLOT_SAY_FD
# for these lines, so a queued run does not look hung; otherwise stderr.
_boxguard_slot_waiting() { # <dir> <slots> <first|again>
  local held="" line fd="${CEL_BUILD_SLOT_SAY_FD:-2}"
  while IFS= read -r line; do held+="${held:+; }$line"; done < <(_boxguard_slot_holders "$1" "$2")
  [[ "$fd" =~ ^[0-9]+$ ]] && { true >&"$fd"; } 2>/dev/null || fd=2
  if [ "$3" = first ]; then
    printf 'build-slot: waiting for a build slot (%s in use box-wide%s) - not starting a second heavy build\n' "$2" "${held:+, held by $held}" >&"$fd"
  else
    printf 'build-slot: still waiting for a build slot (%s in use box-wide%s)\n' "$2" "${held:+, held by $held}" >&"$fd"
  fi
}

cmd_build_slot() { # [--] <cmd...>
  [ "${1:-}" = "--" ] && shift
  [ $# -gt 0 ] || die "usage: cel box build-slot -- <command...>   (one heavy build at a time across the box)"
  # THE RUST HOMES: whatever runs here finds the box's toolchain, and a cargo, rustc or rustup is
  # refused under a scratch HOME unless that toolchain is installed - never downloaded.
  case "${1##*/}" in
    cargo|rustc|rustup) rust_toolchain_check "$PWD" "$@" || return 1 ;;
    *) rust_homes || return 1 ;;
  esac
  # RE-ENTRANT: a heavy command that itself calls build-slot (a make target
  # wrapping cargo) already holds a slot through its caller; waiting for
  # another would deadlock at one slot.
  if [ -n "${CEL_BUILD_SLOT_HELD:-}" ]; then "$@"; return; fi
  local dir slots i fd="" said=0 label hf wf="" repeat="${CEL_BUILD_SLOT_REPEAT:-55}" last=0
  [[ "$repeat" =~ ^[1-9][0-9]*$ ]] || repeat=55
  dir="$(_boxguard_slot_dir)"; mkdir -p "$dir" || die "build-slot: cannot create $dir"
  slots="$(boxguard_build_slots)"; [ "$slots" -ge 1 ] || slots=1
  label="${CEL_BUILD_SLOT_LABEL:-${1##*/}}"; label="${label//[^A-Za-z0-9 ._+-]/_}"; label="${label:0:80}"
  while :; do
    for ((i = 0; i < slots; i++)); do
      exec {fd}>"$dir/slot-$i.lock" || continue
      if flock -n "$fd"; then
        [ -n "$wf" ] && rm -f -- "$wf"
        [ -n "${CARGO_BUILD_JOBS:-}" ] || export CARGO_BUILD_JOBS="$(boxguard_cargo_jobs)"
        hf="$dir/slot-$i.holder"
        # The command inherits the descriptor, so the slot is held exactly as
        # long as the build (and anything it forked) runs. Its holder record
        # goes when it returns, while the slot is still ours.
        local rc=0
        ( trap 'rm -f -- "$hf"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
          _boxguard_slot_record "$hf" "$BASHPID" "$label"
          CEL_BUILD_SLOT_HELD=1 "$@" ) || rc=$?
        rm -f -- "$hf"
        exec {fd}>&-
        return "$rc"
      fi
      exec {fd}>&-
    done
    if [ "$said" -eq 0 ]; then
      _boxguard_slot_waiting "$dir" "$slots" first
      said=1; last="$SECONDS"
      wf="$dir/wait-$BASHPID"
      _boxguard_slot_record "$wf" "$BASHPID" "$label"
    elif [ $(( SECONDS - last )) -ge "$repeat" ]; then
      _boxguard_slot_waiting "$dir" "$slots" again
      last="$SECONDS"
    fi
    sleep "${CEL_BUILD_SLOT_POLL:-2}"
  done
}

# ── the steward guard (root) ─────────────────────────────────────────────────
# Nothing restarts the user manager when the OOM-killer takes it, and a user
# unit cannot watch its own manager, so a SYSTEM timer (cel-steward-guard)
# runs root's own `cel-watchdog tick` every minute (docs/background-services.md,
# "The steward guard"). Each tick also asks the owner's manager whether the
# steward's timer still fires, and hands a stopped or stale one to the owner's
# `cel steward guard check` (lib/steward_timer.sh), which restarts it and files
# one notice. Its command was `cel watchdog` and its units cel-watchdog (and,
# before them, the unit-text cel-manager-watchdog); the binary, its config and
# root's clone keep their names. ROOT NEVER RUNS WHAT THE OWNER CAN WRITE:
#   - `sudo cel steward guard install` builds that binary in root's own clone
#     (/var/lib/cel/watchdog-src, fetched over HTTPS from the public repo) at
#     the owner's commit, only once that commit is on origin/main, with root's
#     own toolchain (/opt/cel-rust) and an empty environment;
#   - the owner's checkout is read only through runuser, as the owner;
#   - the tick reads only root-owned /etc/cel/watchdog.conf, and runs the
#     owner's `cel` only through runuser.
# Run as the owner, install and uninstall never call sudo: they print the
# exact command for the owner to run.
# The suite runs all of it in a fake root: CEL_WATCHDOG_FAKE_ROOT prefixes
# every system path and the current user plays root. It, and
# CEL_WATCHDOG_REPO_URL, are honoured only under tests/run.sh and never as root.
BOXGUARD_WD_UNIT=cel-steward-guard
# the units this one replaces: the guard's old name, and the unit-text watchdog
_BOXGUARD_WD_OLDS=(cel-watchdog cel-manager-watchdog)
_BOXGUARD_WD_EXEC=/usr/local/libexec/cel/cel-watchdog
_BOXGUARD_WD_REPO=https://github.com/geoffwellman/celestial.git
_BOXGUARD_WD_TARGET=x86_64-unknown-linux-musl

_wd_fake_root() {
  if [ -n "${CEL_WATCHDOG_FAKE_ROOT:-}" ] && [ "$(id -u)" != 0 ] && cel_under_suite; then
    printf '%s' "$CEL_WATCHDOG_FAKE_ROOT"
  fi
}
_wd_path() { printf '%s%s' "$(_wd_fake_root)" "$1"; }
# uid:gid of whoever plays root: root itself, or the suite's user. The fake root may name another gid
# for its root (CEL_WATCHDOG_FAKE_ROOT_GID, honoured only under the fake root): the fence maps just the
# suite user's own gid, so a folder of another group is only expressible that way.
_wd_root_ids() { if [ -n "$(_wd_fake_root)" ]; then printf '%s:%s' "$(id -u)" "${CEL_WATCHDOG_FAKE_ROOT_GID:-$(id -g)}"; else printf '0:0'; fi; }
# The system directories only (the fake root's first, in the suite).
_wd_sys_path() { local r; r="$(_wd_fake_root)"; printf '%s/usr/sbin:/usr/bin:/sbin:/bin' "${r:+$r/usr/sbin:$r/usr/bin:}"; }
_wd_repo_url() {
  if [ -n "${CEL_WATCHDOG_REPO_URL:-}" ] && cel_under_suite; then printf '%s' "$CEL_WATCHDOG_REPO_URL"
  else printf '%s' "$_BOXGUARD_WD_REPO"; fi
}
# THE BOOTSTRAP TRUST ANCHOR. The first install runs the owner's checkout as
# root: nothing root-owned exists yet to run instead. Once an install has
# completed (root's clone and /etc/cel/watchdog.conf both exist), only root's
# own clone runs as root: the owner's checkout refuses and names that copy.
_wd_root_cel() { printf '%s/bin/cel' "$(_wd_path /var/lib/cel/watchdog-src)"; }
_wd_installed_once() { [ -d "$(_wd_path /var/lib/cel/watchdog-src)/.git" ] && [ -f "$(_wd_path /etc/cel/watchdog.conf)" ]; }
# The words root's clone answers to as root: `steward guard` once it has the
# rename (its lib/renames.sh row), `watchdog` while it is a clone from before.
_wd_root_verb() {
  if grep -qx '  "watchdog=steward guard"' "$(_wd_path /var/lib/cel/watchdog-src)/lib/renames.sh" 2>/dev/null; then
    printf 'steward guard'
  else
    printf watchdog
  fi
}
_wd_install_cmd() {
  if _wd_installed_once; then printf 'sudo %s %s install' "$(_wd_root_cel)" "$(_wd_root_verb)"
  else printf 'sudo %s/bin/cel steward guard install' "$CEL_ROOT"; fi
}
# Is this command running from root's own clone?
_wd_running_root_clone() {
  local a b
  a="$(cd "$CEL_ROOT" 2>/dev/null && pwd -P)" && b="$(cd "$(_wd_path /var/lib/cel/watchdog-src)" 2>/dev/null && pwd -P)" && [ "$a" = "$b" ]
}
# One key of root's own config; fails unless the file is root's.
_wd_conf_get() { # <key>
  local f v; f="$(_wd_path /etc/cel/watchdog.conf)"
  _wd_root_owned "$f" || return 1
  v="$(sed -n "s/^$1=//p" "$f" | head -1)"
  [ -n "$v" ] && printf '%s' "$v"
}

boxguard_wd_service_text() {
  printf '%s' "[Unit]
Description=celestial steward guard: restart the owner's user manager if it died (then its dashboard and pages), and the steward's timer if it stopped firing
After=systemd-user-sessions.service

[Service]
Type=oneshot
ExecStart=$_BOXGUARD_WD_EXEC tick
TimeoutStartSec=120
"
}

boxguard_wd_timer_text() {
  printf '%s' "[Unit]
Description=celestial steward guard: root's watch on the owner's user manager and steward timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
"
}

# One field (`commit` or `sha256`) of root's COMMIT file; fails when absent.
_wd_commit_field() { # <field>
  local v
  v="$(sed -n "s/^$1 //p" "$(_wd_path "${_BOXGUARD_WD_EXEC%/*}")/COMMIT" 2>/dev/null | head -1)"
  [ -n "$v" ] && printf '%s' "$v"
}
# A unit this one replaces, still installed: its name, or fails.
_wd_old_installed() {
  local u d; d="$(_wd_path /etc/systemd/system)"
  for u in "${_BOXGUARD_WD_OLDS[@]}"; do
    if [ -e "$d/$u.timer" ] || [ -e "$d/$u.service" ]; then printf '%s' "$u"; return 0; fi
  done
  return 1
}
_wd_unit_installed() { [ -e "$(_wd_path /etc/systemd/system)/$BOXGUARD_WD_UNIT.timer" ]; }
_wd_sha() { local s; s="$(sha256sum < "$1" 2>/dev/null)" && printf '%s' "${s%% *}"; }

# WHAT ROOT RUNS OF THE GUARD'S SOURCE. The guard's code differs from root's copy also when only code changed that
# root never reaches, and only the owner can refresh that copy, so he is asked only for what matters. Left out:
#   - the check that a process is under tests/run.sh, the functions named here: `tick` asks it only when it is NOT
#     root (`euid != 0 && under_suite()`). One of them named anywhere else fails the comparison;
#   - a test module that ends its file, whole-line comments and blank lines;
#   - the workspace's list of crates.
# Everything else counts: every other line and file of the crate, the compiler and the workspace's build settings.
# What could change root's build from outside those (a dependency, a build step, a file taken in) is not followed:
# with any of it in either commit, nothing can be told (_wd_root_whole).
_BOXGUARD_WD_SUITE_FNS='under_suite|under_suite_with|lock_held|lock_held_by|parent_pid|is_suite_runner'
_wd_root_part() { # <repo> <commit> <file> -> its lines that root runs; fails when that cannot be told
  local text rest
  text="$(git -C "$1" show "$2:$3" 2>/dev/null)" || return 1
  case "$3" in
    rust/Cargo.toml) awk '/^members = \[/ { skip = 1 } !skip && !/^[ \t]*(#|$)/ { print } skip && /\]/ { skip = 0 }' <<<"$text"; return 0 ;;
    */Cargo.toml) awk '!/^[ \t]*(#|$)/' <<<"$text"; return 0 ;;
    *.rs) ;;
    *) printf '%s\n' "$text"; return 0 ;;
  esac
  text="$(awk -v fns="$_BOXGUARD_WD_SUITE_FNS" '
    BEGIN { n = split(fns, f, "|"); for (i = 1; i <= n; i++) drop[f[i]] = 1 }
    { line[NR] = $0 }
    # a quote left open runs a text over several lines, where `//` is no comment: then every line counts
    { q = $0; if (q !~ /^[ \t]*\/\//) { gsub(/\\"/, "", q); gsub(/\x27"\x27/, "", q); if (gsub(/"/, "", q) % 2) open = 1 } }
    END {
      end = NR; while (end > 0 && line[end] ~ /^[ \t]*$/) end--
      if (open) { for (i = 1; i <= end; i++) print line[i]; exit }
      for (i = 1; i < end; i++) if (line[i] == "#[cfg(test)]" && line[i + 1] == "mod tests {") {
        for (j = i + 2; j < end && line[j] != "}"; j++) ;
        if (j == end && line[j] == "}") end = i - 1
        break
      }
      for (i = 1; i <= end; i++) {
        l = line[i]
        if (l ~ /^[ \t]*\/\// || l ~ /^[ \t]*$/) continue
        name = l; sub(/^pub(\([a-z]+\))? /, "", name)
        if (name ~ /^fn [a-z_]+\(/) {
          sub(/^fn /, "", name); sub(/\(.*/, "", name)
          if (name in drop) {
            if (l ~ /\{.*\}[ \t]*$/) continue
            # to its closing brace; another item before that means its end was not seen
            for (i++; i <= end && line[i] != "}"; i++) if (line[i] ~ /^[a-z#]/ && line[i] !~ /^where/) exit 3
            if (i > end) exit 3
            continue
          }
        }
        print l
      }
    }' <<<"$text")" || return 1
  # `under_suite` is also the name of a plain yes or no in choose_root, so of that one only a call counts. Not one
  # pipe: a `grep -q` that ends early would end the first grep too, and under pipefail read as "not named".
  rest="$(grep -vxF '        let suite = fake.is_some() && euid != 0 && under_suite();' <<<"$text" || true)"
  if grep -qE "\b(${_BOXGUARD_WD_SUITE_FNS#under_suite|})\b|\bunder_suite\(" <<<"$rest"; then return 1; fi
  printf '%s\n' "$text"
}
# Whether what root runs of <commit> is all in the files compared: nothing said, or why that cannot be told. Read
# whole at both commits, not only where they differ: a crate it is built from, a file it takes in or a caller of the
# suite's functions can be the same in both while what it leads to changed.
_wd_root_whole() { # <repo> <commit>
  local f files text d=rust/crates/cel-watchdog
  files="$(git -C "$1" ls-tree -r --name-only "$2" -- "$d" 2>/dev/null)" || { printf 'git could not list its files'; return 1; }
  # only what the manifest holds today; any other line may name a dependency, a build step or a file elsewhere
  git -C "$1" show "$2:$d/Cargo.toml" 2>/dev/null | awk '
    /^[ \t]*(#|$)/ { next }
    /^\[/ { part = $0; if (part != "[package]" && part != "[[bin]]" && part != "[dependencies]") bad = 1; next }
    part == "[package]" && /^(name|version|edition|rust-version|license|publish|description)(\.workspace)? = / { next }
    part == "[[bin]]" && (/^name = / || $0 == "path = \"src/main.rs\"") { next }
    { bad = 1 }
    END { exit (bad || !NR) }' || { printf 'its Cargo.toml has a dependency or a build setting that is not followed'; return 1; }
  while IFS= read -r f; do
    case "$f" in
      "$d/build.rs") printf 'it has a build step (build.rs)'; return 1 ;;
      *.rs) ;;
      *) continue ;;
    esac
    text="$(_wd_root_part "$1" "$2" "$f")" || { printf 'which part of %s root runs' "${f##*/}"; return 1; }
    if grep -qE '\binclude(_str|_bytes)?!|\bpath *= *"' <<<"$text"; then printf '%s takes in another file' "${f##*/}"; return 1; fi
  done <<<"$files"
}
# What differs between two commits in what root runs: 0 and nothing, or 1 and the files with the newest change's
# subject, or 2 and why it cannot be told.
_wd_root_differs() { # <repo> <root's commit> <checkout's commit>
  local f a b files diff="" c why
  local -a paths=(rust/crates/cel-watchdog .cargo rust/.cargo rust/rust-toolchain rust/rust-toolchain.toml rust/Cargo.toml) changed=()
  for c in "$2" "$3"; do
    git -C "$1" cat-file -e "$c^{commit}" 2>/dev/null || { printf 'this checkout does not hold commit %s' "${c:0:12}"; return 2; }
    git -C "$1" cat-file -e "$c:rust/crates/cel-watchdog/src/main.rs" 2>/dev/null || { printf 'commit %s has no such program' "${c:0:12}"; return 2; }
    why="$(_wd_root_whole "$1" "$c")" || { printf '%s, at commit %s' "$why" "${c:0:12}"; return 2; }
  done
  files="$(git -C "$1" diff --name-only --no-renames "$2" "$3" -- "${paths[@]}" 2>/dev/null)" || { printf 'git could not compare them'; return 2; }
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if git -C "$1" cat-file -e "$2:$f" 2>/dev/null && git -C "$1" cat-file -e "$3:$f" 2>/dev/null; then
      { a="$(_wd_root_part "$1" "$2" "$f")" && b="$(_wd_root_part "$1" "$3" "$f")"; } \
        || { printf 'which part of %s root runs' "${f##*/}"; return 2; }
      [ "$a" != "$b" ] || continue
    fi
    changed+=("$f"); diff="$diff${diff:+, }${f##*/}"
  done <<<"$files"
  [ "${#changed[@]}" -gt 0 ] || return 0
  c="$(git -C "$1" log -1 --format=%s "$2..$3" -- "${changed[@]}" 2>/dev/null || true)"
  printf '%s%s' "$diff" "${c:+ (${c:0:140})}"
  return 1
}

# cel doctor: `steward guard: <commit> sha <short>, checkout: <commit>, ...`: `match: yes` when root's copy is the
# binary the owner's checkout builds (cel-watchdog embeds no commit, so the same code builds the same bytes at any
# commit), `fit for use` when it differs only in what root never runs, else `match: no`, what differs and the command.
# Before that, root's program itself: there, root's alone, and still the one its install recorded. 0 when it is
# fit and installed under the guard's own units.
boxguard_wd_doctor_line() { # <owner's cel-watchdog> <checkout commit>
  local c s old exe have why="" rc=0
  if ! c="$(_wd_commit_field commit)" || ! s="$(_wd_commit_field sha256)"; then
    if old="$(_wd_old_installed)"; then printf 'steward guard: an old watchdog (%s), not the guard - run: %s' "$old" "$(_wd_install_cmd)"
    else printf 'steward guard: not installed - run: %s (one-time owner command)' "$(_wd_install_cmd)"; fi
    return 1
  fi
  exe="$(_wd_path "$_BOXGUARD_WD_EXEC")"
  if [ ! -e "$exe" ]; then why="root's program is missing"
  elif ! _wd_root_owned "$exe"; then why="root's program can be changed by someone other than root"
  elif ! have="$(_wd_sha "$exe" 2>/dev/null)"; then why="root's program cannot be read, so it is not known to be fit"
  elif [ "$have" != "$s" ]; then why="root's program is not the one that was installed (sha ${have:0:12}, recorded ${s:0:12})"; fi
  [ -z "$why" ] || { printf 'steward guard: %s: %s - run: %s' "${c:0:12}" "$why" "$(_wd_install_cmd)"; return 1; }
  printf 'steward guard: %s sha %s, checkout: %s, ' "${c:0:12}" "${s:0:12}" "${2:0:12}"
  if [ "$(_wd_sha "$1" 2>/dev/null)" = "$s" ]; then printf 'match: yes'
  else
    why="$(_wd_root_differs "$CEL_ROOT" "$c" "$2")" || rc=$?
    case "$rc" in
      0) printf 'fit for use: it differs only in what never runs as root (its test-suite check, tests, comments)' ;;
      1) printf 'match: no - what root runs differs: %s' "$why" ;;
      *) printf 'match: no - what differs cannot be told: %s' "$why" ;;
    esac
  fi
  if ! _wd_unit_installed && old="$(_wd_old_installed)"; then
    printf ' - still under its old unit name %s, which cannot restart a stopped steward timer - run: %s' "$old" "$(_wd_install_cmd)"
    return 1
  fi
  [ "$rc" -eq 0 ] || { printf ' - run: %s' "$(_wd_install_cmd)"; return 1; }
}

# cel update, after installing a runtime: one line when root's guard is not fit
# for use, as doctor judges it, or still runs under an old unit name.
# Silent when root has none (cel doctor says so) or the checkout built none.
boxguard_wd_update_note() { # <owner's cel-watchdog> <checkout commit>
  if [ -f "$1" ] && _wd_commit_field sha256 >/dev/null; then
    boxguard_wd_doctor_line "$1" "${2:-}" >/dev/null || c_warn "steward guard out of date: run $(_wd_install_cmd)"
  elif _wd_old_installed >/dev/null; then
    c_warn "steward guard out of date: run $(_wd_install_cmd)"
  fi
  return 0
}

# Owned by whoever plays root, and writable by nobody else.
_wd_root_owned() { # <path>
  local st ids; st="$(stat -c '%u %a' -- "$1" 2>/dev/null)" || return 1
  ids="$(_wd_root_ids)"
  [ "${st%% *}" = "${ids%%:*}" ] && (( (8#${st##* } & 8#022) == 0 ))
}
# Every existing folder above <path> (resolved), up to and including <top>,
# passes <check> (default _wd_root_owned). Otherwise prints the first that
# does not (or <path> itself, resolved, when it is not under <top>).
_wd_root_parents() { # <path> <top> [<check>]
  local p top check="${3:-_wd_root_owned}"; p="$(readlink -m -- "$1")"; top="$(readlink -m -- "$2")"
  while [ "$p" != / ]; do
    p="$(dirname -- "$p")"
    [ ! -e "$p" ] || "$check" "$p" || { printf '%s' "$p"; return 1; }
    [ "$p" != "$top" ] || return 0
  done
  readlink -m -- "$1"; return 1
}
# A system folder above root's own: root's and writable by nobody else, except
# root's own group (gid 0 holds only root). Debian's 2775 root:staff /usr/local
# fails: anyone in staff could plant /usr/local/libexec/cel before root.
_wd_root_above() { # <dir>
  local st u g m ids; st="$(stat -c '%u %g %a' -- "$1" 2>/dev/null)" || return 1
  read -r u g m <<< "$st"; ids="$(_wd_root_ids)"
  [ "$u" = "${ids%%:*}" ] && (( (8#$m & 8#002) == 0 )) && { (( (8#$m & 8#020) == 0 )) || [ "$g" = "${ids##*:}" ]; }
}
# Root's, or one of rustup's proxies (cargo -> rustup): a link of root's whose
# target is one hop away, inside <dir>, a file of root's itself, and in
# folders of root's all the way up to <dir>.
_wd_root_owned_in() { # <path> <dir>
  [ -L "$1" ] || { _wd_root_owned "$1"; return; }
  local u ids t d
  u="$(stat -c '%u' -- "$1" 2>/dev/null)" || return 1
  ids="$(_wd_root_ids)"
  [ "$u" = "${ids%%:*}" ] || return 1
  t="$(readlink -- "$1")" || return 1
  [[ "$t" == /* ]] || t="$(dirname -- "$1")/$t"
  [ -f "$t" ] && [ ! -L "$t" ] || return 1
  t="$(readlink -e -- "$t")" && d="$(readlink -e -- "$2")" || return 1
  [[ "$t" == "$d"/* ]] && _wd_root_owned "$t" && _wd_root_parents "$t" "$d" >/dev/null
}
# Dies, naming the folder and what to do, unless every folder above <dir> is
# root's.
_wd_root_parents_ok() { # <dir>
  local bad st u grp m ids
  bad="$(_wd_root_parents "$1" "$(_wd_path /)" _wd_root_above)" && return 0
  st="$(stat -c '%u %G %a' -- "$bad" 2>/dev/null)"; read -r u grp m <<< "$st"; ids="$(_wd_root_ids)"
  if [ "$u" = "${ids%%:*}" ] && [ -n "$m" ] && (( (8#$m & 8#002) == 0 )); then
    die "cel steward guard install: $bad is writable by group $grp (Debian ships /usr/local this way), so anyone in $grp could plant what root runs from $1: run \`sudo chmod g-w $bad\` and rerun"
  fi
  die "cel steward guard install: $bad is not root's, or others can write to it (it holds $1) - fix it first"
}
# A folder of root's: created 0755, or accepted only if it already is root's;
# either way only under folders of root's.
_wd_root_dir() { # <dir>
  _wd_root_parents_ok "$1"
  if [ -e "$1" ] || [ -L "$1" ]; then
    { [ -d "$1" ] && [ ! -L "$1" ] && _wd_root_owned "$1"; } \
      || die "cel steward guard install: $1 exists and is not a root-owned folder - remove it first"
  else
    { mkdir -p -m 0755 "$1" && chown "$(_wd_root_ids)" "$1"; } || die "cel steward guard install: cannot create $1"
  fi
}
# A root-owned 0644 file, replaced by one rename.
_wd_write() { # <file> <content>
  local tmp="$1.new.$$"
  { printf '%s\n' "$2" > "$tmp" && chown "$(_wd_root_ids)" "$tmp" && chmod 0644 "$tmp" && mv -fT "$tmp" "$1"; } \
    || { rm -f "$tmp"; die "cel steward guard install: cannot write $1"; }
}
# Root's commands run with an empty environment: nothing the caller exported
# (RUSTFLAGS, RUSTC_WRAPPER, GIT_*, a PATH of the owner's) reaches them.
_wd_env() {
  env -i PATH="$(_wd_sys_path)" HOME="$(_wd_path /var/lib/cel)" LANG=C GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 "$@"
}
_wd_rust_env() {
  local tc; tc="$(_wd_path /opt/cel-rust)"
  env -i PATH="$tc/cargo/bin:$(_wd_sys_path)" HOME="$(_wd_path /var/lib/cel)" LANG=C \
    RUSTUP_HOME="$tc/rustup" CARGO_HOME="$tc/cargo" "$@"
}

# Root's rustup, from the rustup-init pinned (URL and sha256) in agents.yaml
# AT THE VERIFIED COMMIT - never the owner's ~/.cargo/bin/rustup.
_wd_rustup_init() { # <root's clone>
  local arch pin url sum tmp
  case "$(uname -m)" in x86_64|amd64) arch=x64 ;; aarch64|arm64) arch=arm64 ;; *) die "cel steward guard install: no pinned rustup for $(uname -m)" ;; esac
  pin="$(awk -v a="$arch" '
    /^  cargo:/ { c = 1; next }
    c && /^  [^ ]/ { c = 0 }
    c && $1 == a":" {
      u = $0; sub(/.*url: *"/, "", u); sub(/".*/, "", u)
      s = $0; sub(/.*sha256: */, "", s); sub(/[^0-9a-f].*/, "", s)
      print u, s; exit
    }' "$1/agents.yaml" 2>/dev/null)"
  url="${pin% *}"; sum="${pin##* }"
  [[ "$url" == https://static.rust-lang.org/* && "$sum" =~ ^[0-9a-f]{64}$ ]] \
    || die "cel steward guard install: no pinned rustup-init for $arch in agents.yaml"
  # in a folder of root's, from /: nothing here runs where the owner can write
  cd / || die "cel steward guard install: cannot cd /"
  tmp="$(mktemp -d -p "$(_wd_path /var/lib/cel)")" || die "cel steward guard install: no temporary folder"
  if ! curl -fsSL --proto '=https' --tlsv1.2 -o "$tmp/rustup-init" "$url" \
    || [ "$(_wd_sha "$tmp/rustup-init")" != "$sum" ]; then
    rm -rf "$tmp"; die "cel steward guard install: could not download rustup-init with the pinned sha256 ($url)"
  fi
  chmod 0755 "$tmp/rustup-init"
  # Its sudo check compares HOME with root's passwd home and, under -y, only
  # prints errors. HOME=/var/lib/cel is deliberate (root's, like every root
  # command here) and RUSTUP_HOME/CARGO_HOME keep rustup out of any HOME.
  _wd_rust_env RUSTUP_INIT_SKIP_SUDO_CHECK=yes "$tmp/rustup-init" -y --quiet --profile minimal --default-toolchain none --no-modify-path >/dev/null \
    || { rm -rf "$tmp"; die "cel steward guard install: rustup-init failed"; }
  rm -rf "$tmp"
}

# Root's toolchain at the compiler the commit pins; every other one removed.
_wd_toolchain() { # <root's clone>
  local tc ch p t
  tc="$(_wd_path /opt/cel-rust)"
  ch="$(sed -n 's/^channel *= *"\([^"]*\)".*/\1/p' "$1/rust/rust-toolchain.toml" 2>/dev/null | head -1)"
  [[ "$ch" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "cel steward guard install: cannot read the pinned compiler from rust/rust-toolchain.toml"
  _wd_root_dir "$tc"
  [ -x "$tc/cargo/bin/rustup" ] || _wd_rustup_init "$1"
  for p in "$tc/cargo" "$tc/cargo/bin" "$tc/cargo/bin/rustup" "$tc/cargo/bin/cargo"; do
    _wd_root_owned_in "$p" "$tc" || die "cel steward guard install: $p is not root's - remove $tc and rerun"
  done
  _wd_rust_env rustup toolchain install "$ch" --profile minimal -c clippy -c rustfmt -t "$_BOXGUARD_WD_TARGET" >/dev/null \
    || die "cel steward guard install: rustup could not install $ch with $_BOXGUARD_WD_TARGET"
  while read -r t _; do
    case "$t" in "$ch"-*) ;; *-*-*-*) _wd_rust_env rustup toolchain uninstall "$t" >/dev/null || c_warn "could not remove root's old toolchain $t" ;; esac
  done < <(_wd_rust_env rustup toolchain list 2>/dev/null)
}

# Root's clone at <commit>, fetched read-only; refused unless the commit is on
# origin/main. Sets _WD_COMMIT to the full commit (not printed: die's message
# must reach the owner, not a command substitution).
_wd_fetch_checkout() { # <commit, full or abbreviated>
  local src full
  src="$(_wd_path /var/lib/cel/watchdog-src)"
  _wd_root_dir "$(_wd_path /var/lib/cel)"
  if [ -e "$src" ]; then
    { [ -d "$src/.git" ] && _wd_root_owned "$src"; } || die "cel steward guard install: $src is not root's clone - remove it first"
    _wd_env git -C "$src" remote set-url origin "$(_wd_repo_url)" \
      && _wd_env git -C "$src" fetch --quiet --prune origin \
      || die "cel steward guard install: cannot fetch $(_wd_repo_url)"
  else
    _wd_env git clone --quiet --no-checkout "$(_wd_repo_url)" "$src" || die "cel steward guard install: cannot clone $(_wd_repo_url)"
  fi
  full="$(_wd_env git -C "$src" rev-parse --verify --quiet "$1^{commit}" 2>/dev/null)" || full="$1"
  { [[ "$full" =~ ^[0-9a-f]{40}$ ]] && _wd_env git -C "$src" merge-base --is-ancestor "$full" origin/main 2>/dev/null; } \
    || die "cel steward guard install: ${1:0:12} is not on origin/main - root builds only reviewed commits: land it (or check out main) and rerun"
  _wd_env git -C "$src" -c advice.detachedHead=false checkout --quiet --force --detach "$full" \
    && _wd_env git -C "$src" clean -fdxq || die "cel steward guard install: cannot check out ${full:0:12}"
  _WD_COMMIT="$full"
}

# `sudo cel steward guard install`, as root. Three entries:
#   - from the owner's checkout: the FIRST install only (the bootstrap trust
#     anchor); afterwards it refuses and names root's clone;
#   - from root's clone, `install [<commit>]`: fetch origin, check out the
#     owner's commit (default: the one the configured checkout is on, read as
#     the owner), then re-exec root's freshly checked-out copy;
#   - that re-exec, `install --from-clone <commit>`: build and install.
_wd_install() { # [<commit> | --from-clone <commit>]
  local PATH ids owner uid commit src cel_root
  PATH="$(_wd_sys_path)"; umask 022
  ids="$(_wd_root_ids)"
  # Run as the owner it never escalates: it prints the exact command, and the
  # owner runs it (sudo asks the owner, not cel).
  if [ "$(id -u)" != "${ids%%:*}" ]; then
    c_err "cel steward guard install runs as root, and cel never calls sudo itself - run it yourself:"
    printf '    %s\n' "$(_wd_install_cmd)"
    exit 1
  fi
  src="$(_wd_path /var/lib/cel/watchdog-src)"
  if ! _wd_running_root_clone; then
    _wd_installed_once && die "cel steward guard install: root has its own clone now, and only that copy runs as root - run: sudo $(_wd_root_cel) $(_wd_root_verb) install"
    [ "$#" -eq 0 ] || die "cel steward guard install: the first install takes no arguments - it builds the commit $CEL_ROOT is on"
    owner="${SUDO_USER:-}"
    [ -n "$owner" ] || die "cel steward guard install: run it with sudo from the owner's account, so it knows whose manager to watch: $(_wd_install_cmd)"
    [[ "$owner" =~ ^[a-z_][a-z0-9_.-]*$ ]] || die "cel steward guard install: $owner is not a plain user name"
    uid="$(id -u "$owner" 2>/dev/null)" || die "cel steward guard install: no user $owner"
    [ "$uid" != 0 ] || die "cel steward guard install: the owner is never root - run it with sudo from the owner's account"
    [[ "$CEL_ROOT" == /* && "$CEL_ROOT" != *$'\n'* && "$CEL_ROOT" != *..* && "$CEL_ROOT" != *=* ]] \
      || die "cel steward guard install: $CEL_ROOT is not a plain absolute path"
    # The owner's commit, read AS THE OWNER: root runs nothing in that tree.
    commit="$(runuser -u "$owner" -- git -C "$CEL_ROOT" rev-parse HEAD 2>/dev/null)"
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "cel steward guard install: cannot read the commit $CEL_ROOT is on"
    _wd_fetch_checkout "$commit"; commit="$_WD_COMMIT"
    _wd_build_install "$owner" "$uid" "$CEL_ROOT" "$commit"
    return
  fi
  # Root's clone: whose manager, and which checkout, come from root's config.
  { owner="$(_wd_conf_get owner)" && uid="$(_wd_conf_get uid)" && cel_root="$(_wd_conf_get cel_root)"; } \
    || die "cel steward guard install: no root-owned $(_wd_path /etc/cel/watchdog.conf) - run sudo $(_wd_root_cel) $(_wd_root_verb) uninstall, then the first install from your checkout"
  [ -z "${SUDO_USER:-}" ] || [ "$SUDO_USER" = "$owner" ] || die "cel steward guard install: this watchdog watches $owner, not $SUDO_USER"
  if [ "${1:-}" = --from-clone ]; then
    commit="${2:-}"
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "cel steward guard install: --from-clone takes a full commit"
    [ "$(_wd_env git -C "$src" rev-parse HEAD 2>/dev/null)" = "$commit" ] || die "cel steward guard install: root's clone is not at ${commit:0:12}"
    _wd_env git -C "$src" merge-base --is-ancestor "$commit" origin/main 2>/dev/null \
      || die "cel steward guard install: ${commit:0:12} is not on origin/main"
    _wd_build_install "$owner" "$uid" "$cel_root" "$commit"
    return
  fi
  [ "$#" -le 1 ] || die "usage: sudo $(_wd_root_cel) $(_wd_root_verb) install [<commit>]"
  commit="${1:-}"
  [ -n "$commit" ] || commit="$(runuser -u "$owner" -- git -C "$cel_root" rev-parse HEAD 2>/dev/null)"
  [[ "$commit" =~ ^[0-9a-f]{7,40}$ ]] || die "cel steward guard install: cannot read the commit $cel_root is on - pass one: sudo $(_wd_root_cel) $(_wd_root_verb) install <commit>"
  _wd_fetch_checkout "$commit"; commit="$_WD_COMMIT"
  # Re-exec root's copy at that commit, in a clean environment, so the build
  # and install below run the reviewed code, not the code that fetched it.
  local -a keep=(PATH="$PATH" HOME="$(_wd_path /var/lib/cel)" LANG=C SUDO_USER="$owner")
  if [ -n "$(_wd_fake_root)" ]; then
    keep+=(CEL_WATCHDOG_FAKE_ROOT="$CEL_WATCHDOG_FAKE_ROOT")
    [ -z "${CEL_WATCHDOG_REPO_URL:-}" ] || keep+=(CEL_WATCHDOG_REPO_URL="$CEL_WATCHDOG_REPO_URL")
  fi
  [ -z "${CEL_SUITE_FENCE:-}" ] || keep+=(CEL_SUITE_FENCE="$CEL_SUITE_FENCE")
  [ -z "${CEL_SUITE_GRANT:-}" ] || keep+=(CEL_SUITE_GRANT="$CEL_SUITE_GRANT")
  cd / || die "cel steward guard install: cannot cd /"
  exec env -i "${keep[@]}" "$src/bin/cel" $(_wd_root_verb) install --from-clone "$commit"
}

# Toolchain, build, binary, COMMIT, config, units - from root's clone, which
# _wd_fetch_checkout left at <commit>. The binary, its COMMIT, the config and
# the units are each replaced by one rename, and the old unit-text watchdog
# is removed only once the new timer is active: a failure at any step leaves
# the box with the watchdog it had.
_wd_build_install() { # <owner> <uid> <cel_root> <commit>
  local owner="$1" uid="$2" cel_root="$3" commit="$4" ids src tgt lib built sha units out
  ids="$(_wd_root_ids)"; lib="$(_wd_path "${_BOXGUARD_WD_EXEC%/*}")"
  src="$(_wd_path /var/lib/cel/watchdog-src)"; tgt="$(_wd_path /var/lib/cel/watchdog-target)"
  _wd_root_parents_ok "$lib"   # before the build: nothing built goes under someone else's folder
  _wd_toolchain "$src"
  _wd_root_dir "$tgt"
  ( cd "$src/rust" && _wd_rust_env CARGO_TARGET_DIR="$tgt" CEL_BUILD_COMMIT="$commit" CARGO_BUILD_JOBS="$(boxguard_cargo_jobs)" \
      cargo build --release --locked --target "$_BOXGUARD_WD_TARGET" -p cel-watchdog ) \
    || die "cel steward guard install: the build failed at ${commit:0:12} (above); nothing was installed"
  built="$tgt/$_BOXGUARD_WD_TARGET/release/cel-watchdog"
  [ -s "$built" ] || die "cel steward guard install: the build left no $built"

  _wd_root_dir "$lib"
  { install -o "${ids%%:*}" -g "${ids##*:}" -m 0755 "$built" "$lib/.cel-watchdog.new" \
      && mv -fT "$lib/.cel-watchdog.new" "$lib/cel-watchdog"; } \
    || { rm -f "$lib/.cel-watchdog.new"; die "cel steward guard install: cannot install $lib/cel-watchdog"; }
  sha="$(_wd_sha "$lib/cel-watchdog")"
  _wd_write "$lib/COMMIT" "$(printf 'commit %s\nsha256 %s' "$commit" "$sha")"
  _wd_root_dir "$(_wd_path /etc/cel)"
  _wd_write "$(_wd_path /etc/cel/watchdog.conf)" \
    "$(printf "# written by sudo cel steward guard install; the only file root's cel-watchdog tick reads\nowner=%s\nuid=%s\ncel_root=%s" "$owner" "$uid" "$cel_root")"

  # New units first; the old ones go only once the new timer is active.
  units="$(_wd_path /etc/systemd/system)"
  _wd_write "$units/$BOXGUARD_WD_UNIT.service" "$(boxguard_wd_service_text)"
  _wd_write "$units/$BOXGUARD_WD_UNIT.timer" "$(boxguard_wd_timer_text)"
  out="$(systemctl daemon-reload 2>&1)" || die "cel steward guard install: daemon-reload failed: $out"
  out="$(systemctl enable --now "$BOXGUARD_WD_UNIT.timer" 2>&1)" \
    || die "cel steward guard install: enable --now $BOXGUARD_WD_UNIT.timer failed: $out - any old watchdog is left running"
  systemctl is-active --quiet "$BOXGUARD_WD_UNIT.timer" \
    || die "cel steward guard install: $BOXGUARD_WD_UNIT.timer is not active - any old watchdog is left running"
  local old
  for old in "${_BOXGUARD_WD_OLDS[@]}"; do
    [ -e "$units/$old.timer" ] || [ -e "$units/$old.service" ] || continue
    systemctl disable --now "$old.timer" >/dev/null 2>&1 || true
    rm -f "$units/$old.timer" "$units/$old.service"
    systemctl daemon-reload >/dev/null 2>&1 || true
  done
  c_ok "steward guard ${commit:0:12} installed (sha256 ${sha:0:12}, $lib/cel-watchdog); $BOXGUARD_WD_UNIT.timer active"
}

# `sudo cel steward guard uninstall`: the units (this one and the ones it
# replaced), the binary, the config, root's clone, its build folder and toolchain.
_wd_uninstall() {
  local PATH ids units u
  PATH="$(_wd_sys_path)"
  ids="$(_wd_root_ids)"
  [ "$(id -u)" = "${ids%%:*}" ] || die "cel steward guard uninstall runs as root, and never calls sudo itself - run: sudo $CEL_ROOT/bin/cel steward guard uninstall"
  units="$(_wd_path /etc/systemd/system)"
  for u in "$BOXGUARD_WD_UNIT" "${_BOXGUARD_WD_OLDS[@]}"; do
    [ -e "$units/$u.timer" ] || [ -e "$units/$u.service" ] || continue
    systemctl disable --now "$u.timer" >/dev/null 2>&1 || true
    rm -f "$units/$u.timer" "$units/$u.service"
  done
  systemctl daemon-reload >/dev/null 2>&1 || true
  rm -rf "$(_wd_path "${_BOXGUARD_WD_EXEC%/*}")" "$(_wd_path /var/lib/cel/watchdog-src)" \
    "$(_wd_path /var/lib/cel/watchdog-target)" "$(_wd_path /opt/cel-rust)"
  rm -f "$(_wd_path /etc/cel/watchdog.conf)"
  rmdir "$(_wd_path /etc/cel)" "$(_wd_path /var/lib/cel)" 2>/dev/null || true
  c_ok "steward guard removed (units, binary, config, clone, build folder, toolchain)"
}

cmd_steward_guard() { # [status|print|install|uninstall|check]
  case "${1:-status}" in
    print)
      printf '# the steward guard: %s builds %s and writes these to /etc/systemd/system\n' "$(_wd_install_cmd)" "$_BOXGUARD_WD_EXEC"
      printf '# --- %s.service\n' "$BOXGUARD_WD_UNIT"; boxguard_wd_service_text
      printf '# --- %s.timer\n' "$BOXGUARD_WD_UNIT"; boxguard_wd_timer_text
      ;;
    install) shift; _wd_install "$@" ;;
    uninstall) _wd_uninstall ;;
    status)
      # shellcheck source=lib/rt.sh
      . "${BASH_SOURCE[0]%/*}/rt.sh"
      local line
      if line="$(boxguard_wd_doctor_line "$(rt_bin_dir)/cel-watchdog" "$(rt_checkout_commit 2>/dev/null || true)")"; then c_ok "$line"
      else c_warn "$line"; return 1; fi
      ;;
    # internal: root's tick hands a stopped or stale steward timer here,
    # through runuser, as the owner (lib/steward_timer.sh)
    check)
      shift; [ $# -eq 0 ] || die "cel steward guard check: takes no arguments"
      # root's hand-off (runuser, an empty environment) sets no HOME; the
      # owner's units live under it, so it is the owner's passwd home
      if [ -z "${HOME:-}" ]; then
        HOME="$(getent passwd "$(id -un)" | cut -d: -f6)"
        [ -n "$HOME" ] || die "cel steward guard check: no HOME, and none in passwd for $(id -un)"
        export HOME
      fi
      # shellcheck source=lib/steward_timer.sh
      . "${BASH_SOURCE[0]%/*}/steward_timer.sh"
      steward_guard_check ;;
    *) die "cel steward guard: want status, print, install, uninstall or check" ;;
  esac
}

# One line for cel doctor: free, swap, the thresholds and the PSI/swap note.
boxguard_doctor_line() {
  local avail swap
  read -r avail swap <<<"$(boxguard_read)"
  if [ "${avail:--1}" -lt 0 ]; then printf 'memory: unknown (meminfo unreadable)'; return 0; fi
  local st rc=0 note
  st="$(_boxguard_stalls)" || rc=$?
  case "$rc" in
    0) note="$st - floors doubled" ;;
    1) note="no memory stalls (PSI some $(boxguard_psi_some || echo n/a)% / full $(boxguard_psi_full || echo n/a)%); swap is info only" ;;
    *) note="PSI unreadable: swap counts only under $(_boxguard_gb $(( $(boxguard_min_avail_mb) * 2 ))) GB" ;;
  esac
  printf 'memory: %s GB free, swap %s%% used (warning under %s GB; admission floor %s GB; %s)' \
    "$(_boxguard_gb "$avail")" "$swap" "$(_boxguard_gb "$(boxguard_warn_avail_mb)")" "$(_boxguard_gb "$(boxguard_min_avail_mb)")" "$note"
}

# Largest consumers grouped by worktree: `mb<TAB>dir` biggest first.
boxguard_top_trees() { # [n]
  local n="${1:-3}"
  [ -n "${CEL_BOXGUARD_TOP:-}" ] && { printf '%s\n' "$CEL_BOXGUARD_TOP" | head -n "$n"; return 0; }
  local p cwd rss rel rest base="$HOME/.herdr/worktrees"
  for p in /proc/[0-9]*; do
    cwd="$(readlink "$p/cwd" 2>/dev/null)" || continue
    case "$cwd" in "$HOME"/.herdr/worktrees/*/*) ;; *) continue ;; esac
    rel="${cwd#"$base"/}"; rest="${rel#*/}"
    cwd="$base/${rel%%/*}/${rest%%/*}"
    rss="$(awk '/^VmRSS:/{print $2}' "$p/status" 2>/dev/null)"
    [ -n "$rss" ] && printf '%s\t%s\n' "$rss" "$cwd"
  done | awk -F'\t' '{s[$2]+=$1} END {for (d in s) printf "%d\t%s\n", s[d]/1024, d}' \
       | sort -t"$(printf '\t')" -k1,1nr | head -n "$n"
}
