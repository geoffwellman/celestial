# shellcheck shell=bash
# lib/boxguard.sh - admission by free memory, the warning line, one heavy
# build at a time and the manager watchdog. The box is driven by a
# fixture meminfo through CEL_MEMINFO: a test may not arrange a full box.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/boxguard.sh"

_bg_meminfo() { # <avail-kb> <swap-total-kb> <swap-free-kb>
  T="${T:-$(mktemp -d)}"
  printf 'MemTotal: 25165824 kB\nMemFree: 100000 kB\nMemAvailable: %s kB\nSwapTotal: %s kB\nSwapFree: %s kB\n' \
    "$1" "$2" "$3" > "$T/meminfo"
  export CEL_MEMINFO="$T/meminfo" CEL_CONFIG_FILE="$T/none.yaml"
}

test_boxguard_admits_a_healthy_box() {
  _bg_meminfo 8388608 8388608 8388608
  boxguard_admit || { echo "refused a healthy box"; return 1; }
  rm -rf "$T"
}

test_boxguard_refuses_below_the_free_floor_and_says_so() {
  _bg_meminfo 1048576 8388608 8388608   # 1 GB free
  local out rc=0; out="$(boxguard_admit)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "box memory low: 1.0 GB free, swap 0% - not starting"
  # the floor is an override
  CEL_BOX_MIN_AVAIL_MB=512 boxguard_admit >/dev/null || { echo "override ignored"; return 1; }
  rm -rf "$T"
}

test_boxguard_high_swap_with_plenty_available_admits_and_does_not_warn() {
  _bg_meminfo 11534336 8388608 838860   # 11 GB free, 90% swap used
  boxguard_admit >/dev/null || { echo "refused on swap alone"; return 1; }
  boxguard_pressure && { echo "warned on swap alone"; return 1; }
  rm -rf "$T"
}

test_boxguard_lowish_available_with_high_swap_refuses() {
  _bg_meminfo 4194304 8388608 838860    # 4 GB free (< 2x 3 GB floor), 90% swap
  local out rc=0; out="$(boxguard_admit)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "swap 90%"
  CEL_BOX_MAX_SWAP_PCT=95 boxguard_admit >/dev/null || { echo "swap override ignored"; return 1; }
  rm -rf "$T"
}

test_boxguard_psi_stall_is_pressure() {
  _bg_meminfo 11534336 0 0
  printf 'some avg10=30.00 avg60=25.00 avg300=5.00 total=1\nfull avg10=20.00 avg60=15.00 avg300=3.00 total=1\n' > "$T/psi"
  CEL_PSI_MEMORY="$T/psi" boxguard_pressure || { echo "PSI stall not pressure"; return 1; }
  CEL_PSI_MEMORY="$T/psi" boxguard_admit >/dev/null || { echo "PSI refused admission"; return 1; }
  rm -rf "$T"
}

test_boxguard_unknown_meminfo_admits() {
  CEL_MEMINFO=/nonexistent boxguard_admit || { echo "unknown treated as full"; return 1; }
  CEL_MEMINFO=/nonexistent boxguard_pressure && { echo "unknown treated as pressure"; return 1; }
  return 0
}

test_boxguard_pressure_is_the_warning_line() {
  _bg_meminfo 4194304 0 0               # 4 GB free, warning line 5 GB
  boxguard_pressure || { echo "no pressure at 4 GB"; return 1; }
  CEL_BOX_WARN_AVAIL_MB=2048 boxguard_pressure && { echo "line override ignored"; return 1; }
  rm -rf "$T"
}

# Swap widens the warning only up to 2x the REFUSE floor, never 2x the warning line.
test_boxguard_warning_ignores_cold_swap_above_twice_the_floor() {
  _bg_meminfo 9961472 8388608 1090519   # 9.5 GB free, 87% swap
  printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n' > "$T/psi"
  CEL_PSI_MEMORY="$T/psi" boxguard_pressure && { echo "warned on 9.5 GB free + cold swap"; return 1; }
  _bg_meminfo 4194304 0 0               # 4 GB free
  boxguard_pressure || { echo "no warning at 4 GB"; return 1; }
  _bg_meminfo 5767168 8388608 838860    # 5.5 GB free, 90% swap
  boxguard_pressure || { echo "no warning at 5.5 GB + 90% swap"; return 1; }
  _bg_meminfo 11534336 0 0
  printf 'full avg10=20.00 avg60=15.00 avg300=3.00 total=1\n' > "$T/psi"
  CEL_PSI_MEMORY="$T/psi" boxguard_pressure || { echo "PSI 15% not a warning"; return 1; }
  rm -rf "$T"
}

test_boxguard_warning_text_says_stop_only_when_admission_refuses() {
  _bg_meminfo 4194304 0 0               # 4 GB: warned, still admitted
  local out; out="$(boxguard_warning_text)"
  case "$out" in *"nothing heavy"*) echo "said stop above the floor: $out"; return 1;; esac
  _bg_meminfo 1048576 0 0               # 1 GB: refused
  out="$(boxguard_warning_text)"
  assert_contains "$out" "Start nothing heavy"
  rm -rf "$T"
}

test_build_slot_serialises_heavy_builds() {
  T="$(mktemp -d)"
  export CEL_BUILD_SLOT_DIR="$T/slots" CEL_BUILD_SLOT_POLL=0.1 CEL_CONFIG_FILE="$T/none.yaml"
  local job='printf "start %s\n" "$1" >> "$0"; sleep 0.5; printf "end %s\n" "$1" >> "$0"'
  ( cmd_build_slot -- bash -c "$job" "$T/log" a ) 2>/dev/null &
  sleep 0.1
  ( cmd_build_slot -- bash -c "$job" "$T/log" b ) 2>"$T/err" &
  wait
  assert_eq "$(cat "$T/log" | tr '\n' ' ')" "start a end a start b end b "
  assert_contains "$(cat "$T/err")" "waiting for a build slot"
  rm -rf "$T"
}

test_build_slot_allows_n_concurrent_and_sets_cargo_jobs() {
  T="$(mktemp -d)"
  export CEL_BUILD_SLOT_DIR="$T/slots" CEL_BUILD_SLOTS=2 CEL_CARGO_JOBS=3 CEL_CONFIG_FILE="$T/none.yaml"
  local job='printf "start\n" >> "$0"; sleep 0.4; printf "end\n" >> "$0"'
  ( unset CARGO_BUILD_JOBS; cmd_build_slot -- bash -c "$job" "$T/log" ) &
  ( unset CARGO_BUILD_JOBS; cmd_build_slot -- bash -c "$job" "$T/log" ) &
  wait
  assert_eq "$(head -2 "$T/log" | tr '\n' ' ')" "start start "
  assert_eq "$(unset CARGO_BUILD_JOBS; cmd_build_slot -- bash -c 'printf %s "$CARGO_BUILD_JOBS"')" 3
  # the command's exit status is the slot's
  local rc=0; cmd_build_slot -- false || rc=$?
  assert_eq "$rc" 1
  rm -rf "$T"
}

test_doctor_memory_line_names_free_swap_and_top() {
  _bg_meminfo 4194304 1000 500
  local out; out="$(CEL_BOXGUARD_TOP="$(printf '900\t/w/widget/b1')" boxguard_doctor_line)"
  assert_contains "$out" "memory: 4.0 GB free, swap 50% used"
  assert_eq "$(CEL_BOXGUARD_TOP="$(printf '900\t/w/widget/b1')" boxguard_top_trees 1)" "$(printf '900\t/w/widget/b1')"
  rm -rf "$T"
}

# A heavy command that itself calls build-slot (a make target wrapping cargo)
# must not wait forever on the slot its own caller holds.
test_build_slot_is_reentrant_for_its_holder() {
  T="$(mktemp -d)"
  export CEL_BUILD_SLOT_DIR="$T/slots" CEL_CONFIG_FILE="$T/none.yaml"
  local out
  out="$(timeout 5 bash -c 'source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/boxguard.sh"
    cmd_build_slot -- bash -c "source \"\$CEL_ROOT/lib/common.sh\"; source \"\$CEL_ROOT/lib/boxguard.sh\"; cmd_build_slot -- echo inner"')"
  assert_eq "$out" inner
  rm -rf "$T"
}

# THE BOX'S SETTINGS ARE `box:` IN config.yaml; `host:` (their name for one
# day) is still read for one release, and box wins wherever both set a key.
# In the environment CEL_BOX_* wins over CEL_HOST_*.
test_boxguard_reads_box_config_and_still_a_host_section() {
  T="$(mktemp -d)"
  export CEL_CONFIG_FILE="$T/config.yaml"
  printf 'host:\n  min_available_mb: 1111\n  warn_available_mb: 2222\n' >"$CEL_CONFIG_FILE"
  assert_eq "$(boxguard_min_avail_mb)" 1111 || { rm -rf "$T"; return 1; }
  printf 'box:\n  min_available_mb: 3333\nhost:\n  min_available_mb: 1111\n  warn_available_mb: 2222\n' >"$CEL_CONFIG_FILE"
  assert_eq "$(boxguard_min_avail_mb)" 3333 || { rm -rf "$T"; return 1; }
  assert_eq "$(boxguard_warn_avail_mb)" 2222 || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_HOST_MIN_AVAIL_MB=44 boxguard_min_avail_mb)" 44 || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_BOX_MIN_AVAIL_MB=55 CEL_HOST_MIN_AVAIL_MB=44 boxguard_min_avail_mb)" 55 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# `cel build-slot -- <cmd>` IS NOW `cel box build-slot -- <cmd>`. Reviewers,
# role files and every running agent's habit say the old words, so they must
# run the same command in the same slot, with the same output and exit code,
# and say the new name once on stderr.
test_old_build_slot_runs_the_command_in_the_slot_with_its_exit_code() {
  T="$(mktemp -d)"
  export CEL_BUILD_SLOT_DIR="$T/slots" CEL_CONFIG_FILE="$T/none.yaml"
  local job='printf "%s\n" "held=$CEL_BUILD_SLOT_HELD"; exit 3'
  local new old err rc=0 orc=0
  new="$("$CEL_ROOT/bin/cel" box build-slot -- bash -c "$job" 2>"$T/err")" || rc=$?
  assert_eq "$(cat "$T/err")" "" || { rm -rf "$T"; return 1; }
  old="$("$CEL_ROOT/bin/cel" build-slot -- bash -c "$job" 2>"$T/err")" || orc=$?
  err="$(cat "$T/err")"
  assert_eq "$new" "held=1" || { rm -rf "$T"; return 1; }
  assert_eq "$old" "$new" || { rm -rf "$T"; return 1; }
  assert_eq "$rc" 3 || { rm -rf "$T"; return 1; }
  assert_eq "$orc" 3 || { rm -rf "$T"; return 1; }
  assert_eq "$err" "cel build-slot is now cel box build-slot (old name works until v0.7)" || { rm -rf "$T"; return 1; }
  # and its one-day name, cel host build-slot
  old="$("$CEL_ROOT/bin/cel" host build-slot -- bash -c "$job" 2>"$T/err")" || orc=$?
  assert_eq "$old" "$new" || { rm -rf "$T"; return 1; }
  assert_eq "$orc" 3 || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/err")" "cel host is now cel box (old name works until v0.7)" || { rm -rf "$T"; return 1; }
  # without the -- too, as `cel build-slot cargo test` was written
  assert_eq "$("$CEL_ROOT/bin/cel" build-slot echo plain 2>/dev/null)" plain || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# With box.max_swap_pct at 100 the doubled band cannot fire, so the
# refusal and the doctor sentence must not name one; the floor itself is kept.
test_boxguard_text_names_no_swap_band_when_it_is_disabled() {
  _bg_meminfo 1048576 8388608 838860    # 1 GB free, below any floor
  local out
  out="$(CEL_BOX_MAX_SWAP_PCT=100 boxguard_admit)" && { echo "admitted below the floor"; return 1; }
  ! printf '%s' "$out" | grep -q "swap over" || { echo "named a band that cannot fire: $out"; return 1; }
  assert_contains "$out" "floor"
  out="$(boxguard_admit)" || true
  assert_contains "$out" "swap over"
  _bg_meminfo 3500000 8388608 838860
  CEL_BOX_MAX_SWAP_PCT=100 boxguard_admit >/dev/null || { echo "100% still doubled the floor"; return 1; }
  rm -rf "$T"
}

# Swap fullness alone never raises a line; real PSI stalls do.
_bg_psi() { # <some-avg60> <full-avg60>
  printf 'some avg10=0.00 avg60=%s avg300=0.00 total=1\nfull avg10=0.00 avg60=%s avg300=0.00 total=1\n' "$1" "$2" > "$T/psi"
  export CEL_PSI_MEMORY="$T/psi"
}

test_boxguard_full_swap_calm_psi_admits_and_does_not_warn() {
  _bg_meminfo 5767168 8388608 83886     # 5.5 GB free, 99% swap
  _bg_psi 0.03 0.03
  boxguard_admit >/dev/null || { echo "refused on swap with no stalls"; unset CEL_PSI_MEMORY; return 1; }
  boxguard_pressure && { echo "warned on swap with no stalls"; unset CEL_PSI_MEMORY; return 1; }
  unset CEL_PSI_MEMORY; rm -rf "$T"
}

test_boxguard_full_swap_with_stalls_doubles_the_line() {
  _bg_meminfo 5767168 8388608 83886     # 5.5 GB free, 99% swap
  _bg_psi 12.00 0.00
  local out rc=0; out="$(boxguard_admit)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "memory stalls at some 12%"
  boxguard_pressure || { echo "stalls not a warning"; unset CEL_PSI_MEMORY; return 1; }
  CEL_BOX_PSI_SOME_PCT=20 boxguard_admit >/dev/null || { echo "psi_some_pct override ignored"; unset CEL_PSI_MEMORY; return 1; }
  _bg_psi 0.00 11.00
  boxguard_admit >/dev/null && { echo "full stalls did not double"; unset CEL_PSI_MEMORY; return 1; }
  unset CEL_PSI_MEMORY; rm -rf "$T"
}

test_boxguard_plain_floor_holds_with_any_swap_and_calm_psi() {
  local sf
  for sf in 8388608 83886 0; do
    _bg_meminfo 2621440 8388608 "$sf"   # 2.5 GB free
    _bg_psi 0.00 0.00
    boxguard_admit >/dev/null && { echo "admitted under the floor (swap free $sf)"; unset CEL_PSI_MEMORY; return 1; }
  done
  unset CEL_PSI_MEMORY; rm -rf "$T"
}

test_boxguard_unreadable_psi_keeps_the_swap_rule() {
  _bg_meminfo 5767168 8388608 83886     # 5.5 GB free, 99% swap, no PSI fixture
  boxguard_admit >/dev/null && { echo "no swap fallback at 99%"; return 1; }
  _bg_meminfo 5767168 8388608 8388608   # 5.5 GB free, swap empty
  boxguard_admit >/dev/null || { echo "refused with empty swap"; return 1; }
  CEL_PSI_MEMORY=/nonexistent boxguard_admit >/dev/null || { echo "refused with empty swap, bad PSI path"; return 1; }
  _bg_meminfo 5767168 8388608 83886
  CEL_PSI_MEMORY=/nonexistent boxguard_admit >/dev/null && { echo "unreadable file lost the swap rule"; return 1; }
  CEL_BOX_MAX_SWAP_PCT=100 boxguard_admit >/dev/null || { echo "swap override ignored"; return 1; }
  rm -rf "$T"
}

test_boxguard_doctor_line_names_what_drives_the_verdict() {
  _bg_meminfo 5767168 8388608 83886
  _bg_psi 0.03 0.03
  local out; out="$(boxguard_doctor_line)"
  assert_contains "$out" "no memory stalls"
  assert_contains "$out" "swap is info only"
  _bg_psi 15.00 0.00
  out="$(boxguard_doctor_line)"
  assert_contains "$out" "memory stalls at some 15%"
  unset CEL_PSI_MEMORY; rm -rf "$T"
}

test_boxguard_warning_text_names_the_real_driver() {
  local out
  _bg_meminfo 4194304 0 0               # 4 GB: under the 5 GB warning line
  _bg_psi 0 0
  out="$(boxguard_warning_text)"; assert_contains "$out" "below the 5.0 GB warning line"
  _bg_meminfo 5767168 8388608 83886     # 5.5 GB, 99% swap: stall-doubled band
  _bg_psi 12 0
  out="$(boxguard_warning_text)"; assert_contains "$out" "memory stalls at some 12% / full 0% with under 6.0 GB free"
  _bg_meminfo 20971520 8388608 83886    # 20 GB free: full stalls only, no GB claim
  _bg_psi 0 15
  out="$(boxguard_warning_text)"; assert_contains "$out" "memory stalls at full 15%"
  case "$out" in *"GB free)"*"under"*) echo "claimed a GB band at 20 GB: $out"; unset CEL_PSI_MEMORY; return 1;; esac
  unset CEL_PSI_MEMORY; rm -rf "$T"
}

test_boxguard_psi_rounds_instead_of_truncating() {
  _bg_meminfo 5767168 8388608 83886
  _bg_psi 9.90 0
  boxguard_admit >/dev/null && { echo "9.9 read as under 10"; unset CEL_PSI_MEMORY; return 1; }
  _bg_psi 9.40 0
  boxguard_admit >/dev/null || { echo "9.4 read as 10"; unset CEL_PSI_MEMORY; return 1; }
  unset CEL_PSI_MEMORY; rm -rf "$T"
}

# ---- the root watchdog, in a fake root ---------------------------------------
# CEL_WATCHDOG_FAKE_ROOT prefixes every system path (/etc, /var/lib, /opt,
# /usr/local, /usr/bin, /usr/sbin) and makes the current user play root; both
# lib/boxguard.sh and cel-watchdog honour it only under tests/run.sh. A small
# local repo stands in for the public origin (CEL_WATCHDOG_REPO_URL, suite
# only): `main` holds ON_MAIN, a `side` branch holds OFF_MAIN. The toolchain in
# the fake /opt/cel-rust is laid out as rustup lays it out: one rustup binary,
# with cargo and cargo-clippy as symlinks to it (its proxies), dispatching on
# the name it was run by. As cargo it "builds" a file naming the commit. Stub
# logs go to $T/log; env -i clears the environment, so each stub has its log
# path written into it.
_wd_fake() {
  T="$(mktemp -d)"; R="$T/root"
  mkdir -p "$R/usr/bin" "$R/usr/sbin" "$R/etc/systemd/system" "$R/opt/cel-rust/cargo/bin" "$T/work/rust" "$T/work/bin"
  local g="git -C $T/work -c user.name=t -c user.email=t@example.invalid"
  git init -q -b main "$T/work"
  # NO BACKGROUND MAINTENANCE IN THE STAND-IN. A commit ends by starting a
  # detached `git maintenance run --auto`, whose objects/maintenance.lock comes
  # and goes under the clone below, which copies the folder file by file and
  # dies on a file that left ("failed to copy file to .../maintenance.lock").
  git -C "$T/work" config maintenance.auto false
  printf '[toolchain]\nchannel = "1.98.1"\n' > "$T/work/rust/rust-toolchain.toml"
  # the repo's bin/cel: what root's clone re-execs - it records how it was run
  cat > "$T/work/bin/cel" <<EOF
#!/bin/bash
echo "root-clone cel \$0 \$* sudo_user=\$SUDO_USER cwd=\$PWD" >> "$T/log"
EOF
  chmod 0755 "$T/work/bin/cel"
  $g add -A && $g commit -qm one
  ON_MAIN="$(git -C "$T/work" rev-parse HEAD)"
  $g checkout -q -b side && $g commit -q --allow-empty -m side
  OFF_MAIN="$(git -C "$T/work" rev-parse HEAD)"
  $g checkout -q main
  git clone -q --bare "$T/work" "$T/origin.git"
  # per unit: enable --now makes it active (unless $T/fail-enable), disable
  # --now makes it inactive
  cat > "$R/usr/bin/systemctl" <<EOF
#!/bin/bash
echo "systemctl \$*" >> "$T/log"
u="\${@: -1}"
case "\$*" in
  *"enable --now"*) if [ -e "$T/fail-enable" ]; then echo "Failed to enable unit: \$u is masked" >&2; exit 1; fi; : > "$T/active.\$u" ;;
  *"disable --now"*) rm -f "$T/active.\$u" ;;
  *"is-active"*) [ -f "$T/active.\$u" ] ;;
esac
EOF
  cat > "$R/usr/sbin/runuser" <<EOF
#!/bin/bash
echo "runuser \$*" >> "$T/log"
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do shift; done; shift
exec "\$@"
EOF
  cat > "$R/opt/cel-rust/cargo/bin/rustup" <<EOF
#!/bin/bash
if [ "\${0##*/}" = cargo ]; then
  echo "cargo \$* cwd=\$PWD commit=\$CEL_BUILD_COMMIT rustup_home=\$RUSTUP_HOME" >> "$T/log"
  out="\$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release"
  mkdir -p "\$out" && printf 'watchdog %s\n' "\$CEL_BUILD_COMMIT" > "\$out/cel-watchdog"
  exit
fi
echo "rustup \$* home=\$RUSTUP_HOME" >> "$T/log"
[ "\$1 \$2" != "toolchain list" ] || printf '1.98.1-x86_64-unknown-linux-gnu\n1.90.0-x86_64-unknown-linux-gnu\n'
EOF
  ln -s rustup "$R/opt/cel-rust/cargo/bin/cargo"
  ln -s rustup "$R/opt/cel-rust/cargo/bin/cargo-clippy"
  chmod 0755 "$R/usr/bin/systemctl" "$R/usr/sbin/runuser" "$R/opt/cel-rust/cargo/bin/rustup"
  chmod -R go-w "$T"
}

# cmd_steward_guard as `sudo cel watchdog <verb>` would run it, from the owner's
# checkout $T/work at <commit>.
_wd_cmd() { # <commit> <verb>
  git -C "$T/work" checkout -q --detach "$1"
  ( export CEL_WATCHDOG_FAKE_ROOT="$R" CEL_WATCHDOG_REPO_URL="$T/origin.git" SUDO_USER="$(id -un)"
    CEL_ROOT="$T/work"; cmd_steward_guard "$2" )
}

# The fake root only exists for a suite user who is not root: as uid 0 every
# path would be the real one (/opt, /var/lib/cel, /etc, /usr/local), so every
# test that uses it says so and stands down first.
_wd_not_as_root() { # <test>
  [ "$(id -u)" = 0 ] || return 1
  echo "note: stepped aside: $1 installs into a fake root, which needs a suite user who is not root"
}
# Every test here that builds the fake root or names it stands down as root -
# a new one that forgets would install into the real system paths.
test_watchdog_every_fake_root_test_stands_down_as_root() {
  local missing
  missing="$(perl -0ne 'while (/^(test_\w+)\(\) \{\n(.*?)^\}\n/msg) { my ($n, $b) = ($1, $2);
      next if $n eq "test_watchdog_every_fake_root_test_stands_down_as_root";
      print "$n\n" if $b =~ /_wd_fake\b|_wd_cmd\b|CEL_WATCHDOG_FAKE_ROOT/ && $b !~ /\A  ! _wd_not_as_root "\$\{FUNCNAME\[0\]\}" \|\| return 0\n/ }' \
    "$CEL_ROOT/tests/boxguard.test.sh")"
  [ -z "$missing" ] || { echo "fake-root tests that would run as root: $missing"; return 1; }
}

_wd_mode_owner() { stat -c '%a %u' "$1"; }

test_watchdog_install_refuses_a_commit_not_on_origin_main() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  local out rc=0; out="$(_wd_cmd "$OFF_MAIN" install 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "installed a commit off origin/main"; return 1; }
  assert_contains "$out" "${OFF_MAIN:0:12} is not on origin/main"
  [ ! -e "$R/usr/local/libexec/cel/cel-watchdog" ] || { echo "a binary was installed"; return 1; }
  [ ! -e "$R/etc/cel/watchdog.conf" ] || { echo "a config was written"; return 1; }
  [ ! -e "$R/etc/systemd/system/cel-steward-guard.service" ] || { echo "a unit was written"; return 1; }
  ! grep -q '^cargo' "$T/log" 2>/dev/null || { echo "built a commit off origin/main"; return 1; }
  rm -rf "$T"
}

test_watchdog_install_builds_root_owned_from_roots_own_clone() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  # the watchdog that came before: unit text only, enabled and active
  : > "$R/etc/systemd/system/cel-manager-watchdog.timer"; : > "$R/etc/systemd/system/cel-manager-watchdog.service"; : > "$R/etc/systemd/system/cel-watchdog.timer"; : > "$R/etc/systemd/system/cel-watchdog.service"
  : > "$T/active.cel-manager-watchdog.timer"
  _wd_cmd "$ON_MAIN" install >/dev/null || { echo "install failed: $(cat "$T/log")"; return 1; }
  local me lib="$R/usr/local/libexec/cel" log sha
  me="$(id -u)"   # plays root in the fake root
  assert_eq "$(_wd_mode_owner "$lib/cel-watchdog")" "755 $me"
  assert_eq "$(_wd_mode_owner "$lib")" "755 $me"
  assert_eq "$(_wd_mode_owner "$R/etc/cel/watchdog.conf")" "644 $me"
  assert_eq "$(_wd_mode_owner "$R/var/lib/cel/watchdog-src")" "755 $me"
  assert_eq "$(cat "$lib/cel-watchdog")" "watchdog $ON_MAIN"
  sha="$(sha256sum < "$lib/cel-watchdog")"
  assert_eq "$(cat "$lib/COMMIT")" "$(printf 'commit %s\nsha256 %s' "$ON_MAIN" "${sha%% *}")"
  assert_eq "$(git -C "$R/var/lib/cel/watchdog-src" rev-parse HEAD)" "$ON_MAIN"
  assert_eq "$(grep -v '^#' "$R/etc/cel/watchdog.conf")" \
    "$(printf 'owner=%s\nuid=%s\ncel_root=%s' "$(id -un)" "$(id -u)" "$T/work")"
  log="$(cat "$T/log")"
  # root's toolchain, root's clone, the watchdog only
  assert_contains "$log" "rustup toolchain install 1.98.1 --profile minimal"
  assert_contains "$log" "home=$R/opt/cel-rust/rustup"
  assert_contains "$log" "rustup toolchain uninstall 1.90.0-x86_64-unknown-linux-gnu"
  assert_contains "$log" "cargo build --release --locked --target x86_64-unknown-linux-musl -p cel-watchdog cwd=$R/var/lib/cel/watchdog-src/rust commit=$ON_MAIN rustup_home=$R/opt/cel-rust/rustup"
  # the unit runs root's copy, never anything in the owner's checkout
  local unit; unit="$(cat "$R/etc/systemd/system/cel-steward-guard.service")"
  assert_contains "$unit" "ExecStart=/usr/local/libexec/cel/cel-watchdog tick"
  case "$unit" in *"$T/work"*|*"$CEL_ROOT"*|*"$HOME"*) echo "the root unit names an owner path: $unit"; return 1;; esac
  assert_contains "$(cat "$R/etc/systemd/system/cel-steward-guard.timer")" "OnUnitActiveSec=1min"
  assert_contains "$log" "systemctl enable --now cel-steward-guard.timer"
  assert_contains "$log" "systemctl disable --now cel-manager-watchdog.timer"
  # the old one went only once the new timer was active
  local en dis
  en="$(grep -n 'enable --now cel-steward-guard.timer' "$T/log" | head -1 | cut -d: -f1)"
  dis="$(grep -n 'disable --now cel-manager-watchdog.timer' "$T/log" | head -1 | cut -d: -f1)"
  [ "$en" -lt "$dis" ] || { echo "the old watchdog was stopped before the new one was enabled: $log"; return 1; }
  [ ! -e "$R/etc/systemd/system/cel-watchdog.timer" ] && [ ! -e "$R/etc/systemd/system/cel-watchdog.service" ] || { echo "the guard's old cel-watchdog units were left behind"; return 1; }
  assert_contains "$log" "systemctl disable --now cel-watchdog.timer"
  [ ! -e "$R/etc/systemd/system/cel-manager-watchdog.timer" ] || { echo "old timer left behind"; return 1; }
  [ ! -e "$T/active.cel-manager-watchdog.timer" ] || { echo "old timer left active"; return 1; }
  rm -rf "$T"
}

# The owner's next step after a half-done install: rustup-init already ran,
# cargo is rustup's proxy symlink. A rerun reuses /opt/cel-rust as it is - no
# second rustup-init - and builds through the proxy.
test_watchdog_install_reuses_a_toolchain_with_rustups_proxy_symlinks() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  local tc="$R/opt/cel-rust" out
  curl() { echo "curl $*" >> "$T/log"; return 1; }
  out="$(_wd_cmd "$ON_MAIN" install 2>&1)" || { unset -f curl; echo "install failed: $out"; return 1; }
  unset -f curl
  [ -L "$tc/cargo/bin/cargo" ] || { echo "the fixture lost its proxy symlink"; return 1; }
  assert_eq "$(readlink "$tc/cargo/bin/cargo")" "rustup"
  ! grep -q '^curl' "$T/log" || { echo "rustup-init was fetched again over an existing toolchain"; return 1; }
  assert_contains "$(cat "$T/log")" "cargo build --release --locked"
  assert_eq "$(cat "$R/usr/local/libexec/cel/cel-watchdog")" "watchdog $ON_MAIN"
  rm -rf "$T"
}

# A symlink is root's only if it is a link of root's to a file of root's,
# writable by nobody else, inside root's toolchain.
_wd_refused_proxy() { # <what> - install must refuse and build nothing
  local out rc=0; out="$(_wd_cmd "$ON_MAIN" install 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "installed through $1"; return 1; }
  assert_contains "$out" "$R/opt/cel-rust/cargo/bin/cargo is not root's"
  ! grep -q '^cargo' "$T/log" 2>/dev/null || { echo "built through $1"; return 1; }
  [ ! -e "$R/usr/local/libexec/cel/cel-watchdog" ] || { echo "a binary was installed through $1"; return 1; }
}

test_watchdog_install_refuses_a_cargo_symlink_out_of_the_toolchain() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  local bin="$R/opt/cel-rust/cargo/bin"
  mkdir -p "$T/elsewhere" && cp "$bin/rustup" "$T/elsewhere/cargo" && chmod 0755 "$T/elsewhere/cargo"
  rm "$bin/cargo" && ln -s "$T/elsewhere/cargo" "$bin/cargo"
  _wd_refused_proxy "a link out of /opt/cel-rust" || return 1
  # nor by way of a second link that leaves it
  rm "$bin/cargo" && ln -s "$T/elsewhere/hop" "$bin/cargo" && ln -s "$bin/rustup" "$T/elsewhere/hop"
  _wd_refused_proxy "a chain of links through another folder" || return 1
  rm -rf "$T"
}

test_watchdog_install_refuses_a_cargo_symlink_to_a_file_others_can_write() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  local bin="$R/opt/cel-rust/cargo/bin"
  cp "$bin/rustup" "$bin/cargo-real" && chmod 0757 "$bin/cargo-real"
  rm "$bin/cargo" && ln -s cargo-real "$bin/cargo"
  _wd_refused_proxy "a link to a file others can write" || return 1
  chmod 0775 "$bin/cargo-real"
  _wd_refused_proxy "a link to a file its group can write" || return 1
  rm -rf "$T"
}

# ...and every folder from that file up to the toolchain is root's too: a
# folder others can write lets them swap the file under root.
test_watchdog_install_refuses_a_cargo_symlink_into_a_folder_others_can_write() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  local bin="$R/opt/cel-rust/cargo/bin"
  mkdir "$bin/sub" && cp "$bin/rustup" "$bin/sub/cargo-real" && chmod 0755 "$bin/sub/cargo-real"
  rm "$bin/cargo" && ln -s sub/cargo-real "$bin/cargo"
  chmod 0757 "$bin/sub"
  _wd_refused_proxy "a link into a folder others can write" || return 1
  chmod 0775 "$bin/sub"
  _wd_refused_proxy "a link into a folder its group can write" || return 1
  rm -rf "$T"
}

# The folders above root's own (/opt, /var/lib, /usr/local/libexec, / itself)
# are root's and writable by nobody else but root's group, or install refuses
# and names one.
_wd_refused_parent() { # <message part> <what>
  local out rc=0; out="$(_wd_cmd "$ON_MAIN" install 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "installed under $2"; return 1; }
  assert_contains "$out" "$1" || return 1
  ! grep -q '^cargo' "$T/log" 2>/dev/null || { echo "built under $2"; return 1; }
  [ ! -e "$R/usr/local/libexec/cel/cel-watchdog" ] || { echo "a binary was installed under $2"; return 1; }
}

test_watchdog_install_refuses_folders_above_roots_that_are_not_roots() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  chmod 0757 "$R/opt"
  _wd_refused_parent "$R/opt is not root's" "an /opt others can write" || return 1
  chmod 0755 "$R/opt"; chmod 0757 "$R"
  _wd_refused_parent "$R is not root's" "a / others can write" || return 1
  chmod 0755 "$R"
  # owned by someone else: the suite's user plays root, so a folder of the
  # real root's (uid 0, never the suite's user here) is "not root's"
  ln -s /usr/share "$R/usr/local"
  _wd_refused_parent "/usr/share is not root's" "a /usr/local of someone else's" || return 1
  rm -rf "$T"
}

# Group-writable is fine for root's own group (gid 0 holds only root), and
# refused with the fix for any other group - Debian's 2775 root:staff
# /usr/local.
test_watchdog_install_group_writable_folders_above_roots() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  mkdir -p "$R/usr/local" && chmod 2775 "$R/usr/local"   # group: the suite user's, i.e. root's
  _wd_cmd "$ON_MAIN" install >/dev/null 2>&1 || { echo "refused a /usr/local writable only by root's group"; return 1; }
  rm -rf "$T"
  _wd_fake
  mkdir -p "$R/usr/local" && chmod 2775 "$R/usr/local"
  # THE OTHER GROUP IS A PREDICATE. The fence maps only the suite user's own gid, so no folder here can
  # take a second group, and a fake root that names another gid cannot install: its root-owned folders
  # are chowned to that gid, which is unmapped (EINVAL), and install creates /var/lib/cel before it looks
  # at /usr/local. So the rule install applies to every folder above its own (_wd_root_parents_ok) is
  # asked directly. The fake root names another gid for its root (CEL_WATCHDOG_FAKE_ROOT_GID, honoured
  # only under the suite), and the folder, still the suite user's own group, is then another group's
  # to refuse. Nothing is created or chowned here.
  local out rc=0
  out="$( ( export CEL_WATCHDOG_FAKE_ROOT="$R" CEL_WATCHDOG_FAKE_ROOT_GID=0
    _wd_root_parents_ok "$R/usr/local/libexec/cel" ) 2>&1 )" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a /usr/local its other group can write was accepted"; return 1; }
  assert_contains "$out" "$R/usr/local is writable by group $(id -gn)" || return 1
  assert_contains "$out" "run \`sudo chmod g-w $R/usr/local\`" || return 1
  rm -rf "$T"
}

# rustup-init runs with HOME=/var/lib/cel (root's, the one HOME every root
# command gets), not root's passwd home; its sudo check is skipped, not left
# to print errors that read like the install failed.
test_watchdog_rustup_init_skips_its_sudo_check_and_keeps_roots_home() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  local arch stub="$T/stub-init" sum
  case "$(uname -m)" in x86_64|amd64) arch=x64 ;; *) arch=arm64 ;; esac
  printf '#!/bin/bash\necho "rustup-init $* home=$HOME skip=$RUSTUP_INIT_SKIP_SUDO_CHECK rustup_home=$RUSTUP_HOME cargo_home=$CARGO_HOME" >> "%s"\n' "$T/log" > "$stub"
  sum="$(sha256sum < "$stub")"; sum="${sum%% *}"
  printf 'tools:\n  cargo:\n    %s: { url: "https://static.rust-lang.org/rustup/archive/9.9.9/x/rustup-init", sha256: %s }\n' "$arch" "$sum" > "$T/work/agents.yaml"
  mkdir -p "$R/var/lib/cel"
  curl() { while [ "$1" != -o ]; do shift; done; cp "$stub" "$2"; }
  local rc=0; ( export CEL_WATCHDOG_FAKE_ROOT="$R"; _wd_rustup_init "$T/work" ) || rc=$?
  unset -f curl
  [ "$rc" -eq 0 ] || { echo "rustup-init failed: $(cat "$T/log")"; return 1; }
  assert_contains "$(cat "$T/log")" "rustup-init -y --quiet --profile minimal --default-toolchain none --no-modify-path home=$R/var/lib/cel skip=yes rustup_home=$R/opt/cel-rust/rustup cargo_home=$R/opt/cel-rust/cargo"
  rm -rf "$T"
}

# A failing enable never leaves the box without a watchdog: the old units
# stay, enabled and active, and the error says why.
test_watchdog_install_failing_enable_keeps_the_old_watchdog() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  : > "$R/etc/systemd/system/cel-manager-watchdog.timer"; : > "$R/etc/systemd/system/cel-manager-watchdog.service"
  : > "$T/active.cel-manager-watchdog.timer"; : > "$T/fail-enable"
  local out rc=0; out="$(_wd_cmd "$ON_MAIN" install 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "install succeeded with a failing enable"; return 1; }
  assert_contains "$out" "enable --now cel-steward-guard.timer failed: Failed to enable unit: cel-steward-guard.timer is masked"
  [ -e "$R/etc/systemd/system/cel-manager-watchdog.timer" ] && [ -e "$R/etc/systemd/system/cel-manager-watchdog.service" ] \
    || { echo "the old units were removed"; return 1; }
  [ -e "$T/active.cel-manager-watchdog.timer" ] || { echo "the old timer was stopped"; return 1; }
  ! grep -q 'disable --now cel-manager-watchdog' "$T/log" || { echo "the old timer was disabled"; return 1; }
  rm -rf "$T"
}

# THE BOOTSTRAP TRUST ANCHOR: once root has its own clone, the owner's
# checkout never runs as root again - it refuses and names root's copy.
test_watchdog_second_install_from_the_owners_checkout_is_refused() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  _wd_cmd "$ON_MAIN" install >/dev/null || { echo "first install failed: $(cat "$T/log")"; return 1; }
  : > "$T/log"
  local out rc=0; out="$(_wd_cmd "$ON_MAIN" install 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a second install ran the owner's checkout"; return 1; }
  assert_contains "$out" "run: sudo $R/var/lib/cel/watchdog-src/bin/cel watchdog install"
  ! grep -q '^cargo\|^runuser\|^systemctl' "$T/log" || { echo "it ran something: $(cat "$T/log")"; return 1; }
  # and the reminders name root's copy
  assert_contains "$(CEL_WATCHDOG_FAKE_ROOT="$R" _wd_install_cmd)" "sudo $R/var/lib/cel/watchdog-src/bin/cel watchdog install"
  rm -rf "$T"
}

# From root's clone: fetch, check out the owner's commit, then re-exec the
# clone's own bin/cel (here a recorder) with --from-clone <commit>.
test_watchdog_install_from_roots_clone_reexecs_the_clone() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  _wd_cmd "$ON_MAIN" install >/dev/null || { echo "first install failed: $(cat "$T/log")"; return 1; }
  # the owner moves on to a new commit on main
  local g="git -C $T/work -c user.name=t -c user.email=t@example.invalid" next src="$R/var/lib/cel/watchdog-src"
  $g checkout -q main && $g commit -q --allow-empty -m two && next="$(git -C "$T/work" rev-parse HEAD)"
  $g push -q "$T/origin.git" main
  : > "$T/log"
  ( export CEL_WATCHDOG_FAKE_ROOT="$R" CEL_WATCHDOG_REPO_URL="$T/origin.git" SUDO_USER="$(id -un)"
    CEL_ROOT="$src"; cmd_steward_guard install ) || { echo "install from root's clone failed: $(cat "$T/log")"; return 1; }
  assert_eq "$(git -C "$src" rev-parse HEAD)" "$next"
  assert_contains "$(cat "$T/log")" "root-clone cel $src/bin/cel watchdog install --from-clone $next sudo_user=$(id -un) cwd=/"
  ! grep -q '^cargo' "$T/log" || { echo "built before the re-exec"; return 1; }
  # the re-exec'd copy builds and installs, and keeps the owner's checkout in the config
  ( export CEL_WATCHDOG_FAKE_ROOT="$R" SUDO_USER="$(id -un)"
    CEL_ROOT="$src"; cmd_steward_guard install --from-clone "$next" ) >/dev/null || { echo "--from-clone failed: $(cat "$T/log")"; return 1; }
  assert_eq "$(cat "$R/usr/local/libexec/cel/cel-watchdog")" "watchdog $next"
  assert_contains "$(cat "$R/etc/cel/watchdog.conf")" "cel_root=$T/work"
  # a commit the clone is not at is refused
  local out rc=0; out="$( (export CEL_WATCHDOG_FAKE_ROOT="$R" SUDO_USER="$(id -un)"
    CEL_ROOT="$src"; cmd_steward_guard install --from-clone "$ON_MAIN") 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "--from-clone built a commit the clone is not at"; return 1; }
  assert_contains "$out" "root's clone is not at ${ON_MAIN:0:12}"
  rm -rf "$T"
}

# As root, bin/cel runs only `cel watchdog ...`, and only after re-executing
# itself in an environment of its own. CEL_AS_ROOT=1 takes the root path as
# this user (it only restricts).
test_watchdog_root_refuses_every_other_command() {
  local c out rc
  for c in version doctor "inbox read" "run core"; do
    rc=0; out="$(CEL_AS_ROOT=1 "$CEL_ROOT/bin/cel" $c 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "cel $c ran as root"; return 1; }
    assert_contains "$out" "cel: run as your own user; only 'cel steward guard ...' runs as root"
  done
  CEL_AS_ROOT=1 "$CEL_ROOT/bin/cel" watchdog print >/dev/null || { echo "cel watchdog print refused as root"; return 1; }
  # the new name runs as root too (the old one says the new name once), and
  # no other steward word does
  local new old err T; T="$(mktemp -d)"
  new="$(CEL_AS_ROOT=1 "$CEL_ROOT/bin/cel" steward guard print)" || { echo "cel steward guard print refused as root"; rm -rf "$T"; return 1; }
  assert_contains "$new" "# --- cel-steward-guard.timer" || { rm -rf "$T"; return 1; }
  old="$(CEL_AS_ROOT=1 "$CEL_ROOT/bin/cel" watchdog print 2>"$T/err")"; err="$(cat "$T/err")"; rm -rf "$T"
  assert_eq "$old" "$new" || return 1
  assert_eq "$err" "cel watchdog is now cel steward guard (old name works until v0.7)" || return 1
  for c in "steward" "steward guard check" "steward failed x" "steward --install"; do
    rc=0; out="$(CEL_AS_ROOT=1 "$CEL_ROOT/bin/cel" $c 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "cel $c ran as root"; return 1; }
  done
}

# `cel steward guard` (root's) and `cel steward failed` stay in bash: every
# other steward word goes to the Rust runtime, and root never runs that.
test_steward_guard_is_never_handed_to_the_runtime() {
  ( unset CEL_RT_TEST_PORTED; source "$CEL_ROOT/lib/rt.sh"
    rt_ported steward || { echo "cel steward is not ported"; exit 1; }
    rt_ported steward --no-gc || { echo "cel steward --no-gc is not ported"; exit 1; }
    ! rt_ported steward guard install || { echo "cel steward guard was handed to Rust"; exit 1; }
    ! rt_ported steward failed x || { echo "cel steward failed was handed to Rust"; exit 1; } )
}

# Run as the owner, install never calls sudo: it prints the exact command.
test_steward_guard_install_as_owner_prints_the_sudo_command() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  local out rc=0 R
  out="$("$CEL_ROOT/bin/cel" steward guard install 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "never calls sudo itself" || return 1
  assert_contains "$out" "    sudo " || return 1
  # the words in it: this checkout's for a first install; root's clone's own
  # after that - `watchdog` from before the rename, `steward guard` once it has it
  R="$(mktemp -d)"
  assert_eq "$(CEL_WATCHDOG_FAKE_ROOT="$R" _wd_install_cmd)" "sudo $CEL_ROOT/bin/cel steward guard install" || { rm -rf "$R"; return 1; }
  mkdir -p "$R/var/lib/cel/watchdog-src/.git" "$R/var/lib/cel/watchdog-src/lib" "$R/etc/cel"
  : > "$R/etc/cel/watchdog.conf"
  assert_eq "$(CEL_WATCHDOG_FAKE_ROOT="$R" _wd_install_cmd)" "sudo $R/var/lib/cel/watchdog-src/bin/cel watchdog install" || { rm -rf "$R"; return 1; }
  printf '  "watchdog=steward guard"\n' > "$R/var/lib/cel/watchdog-src/lib/renames.sh"
  assert_eq "$(CEL_WATCHDOG_FAKE_ROOT="$R" _wd_install_cmd)" "sudo $R/var/lib/cel/watchdog-src/bin/cel steward guard install" || { rm -rf "$R"; return 1; }
  rm -rf "$R"
}

# The re-exec's marker (_CEL_ROOT_ENV) is no way past the clean environment:
# one handed in with anything else - here the owner's HOME and XDG dirs, as
# sudo -E or env_keep would leave them - is refused before anything runs. The
# same command without it re-executes cleanly and runs.
test_watchdog_root_refuses_a_forged_clean_environment_marker() {
  local h out rc=0
  h="$(mktemp -d)"
  out="$(_CEL_ROOT_ENV=1 HOME="$h" XDG_DATA_HOME="$h/.local/share" CEL_AS_ROOT=1 "$CEL_ROOT/bin/cel" watchdog print 2>&1)" || rc=$?
  rm -rf "$h"
  assert_eq "$rc" 1 || { echo "a forged marker ran root's cel: $out"; return 1; }
  assert_contains "$out" "refusing to run as root" || return 1
  case "$out" in *ExecStart=*) echo "it printed the unit anyway: $out"; return 1 ;; esac
  CEL_AS_ROOT=1 "$CEL_ROOT/bin/cel" watchdog print >/dev/null || { echo "cel watchdog print refused without the marker"; return 1; }
}

# The owner's HOME and XDG dirs are what sudo may leave in root's
# environment. A runtime planted there is read by the owner's own `cel
# watchdog status` (it matches root's copy) and never by root's (no match).
test_watchdog_root_startup_ignores_the_owners_home() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  _wd_cmd "$ON_MAIN" install >/dev/null || { echo "install failed: $(cat "$T/log")"; return 1; }
  local h="$T/ownerhome" out
  mkdir -p "$h/.local/share/cel/bin/planted"
  cp "$R/usr/local/libexec/cel/cel-watchdog" "$h/.local/share/cel/bin/planted/cel-watchdog"
  ln -s planted "$h/.local/share/cel/bin/current"
  out="$(HOME="$h" XDG_DATA_HOME="$h/.local/share" CEL_WATCHDOG_FAKE_ROOT="$R" "$CEL_ROOT/bin/cel" watchdog status 2>&1)" || true
  assert_contains "$out" "match: yes" || { echo "the owner's status did not read the planted runtime"; return 1; }
  out="$(HOME="$h" XDG_DATA_HOME="$h/.local/share" CEL_AS_ROOT=1 CEL_WATCHDOG_FAKE_ROOT="$R" "$CEL_ROOT/bin/cel" watchdog status 2>&1)" || true
  assert_contains "$out" "match: no" || { echo "root's startup read the owner's HOME: $out"; return 1; }
  rm -rf "$T"
}

test_watchdog_uninstall_removes_binary_config_clone_and_toolchain() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  _wd_cmd "$ON_MAIN" install >/dev/null || { echo "install failed"; return 1; }
  _wd_cmd "$ON_MAIN" uninstall >/dev/null || { echo "uninstall failed"; return 1; }
  local p
  for p in usr/local/libexec/cel etc/cel/watchdog.conf var/lib/cel/watchdog-src var/lib/cel/watchdog-target \
    opt/cel-rust etc/systemd/system/cel-steward-guard.service etc/systemd/system/cel-steward-guard.timer; do
    [ ! -e "$R/$p" ] || { echo "$p left behind"; return 1; }
  done
  assert_contains "$(cat "$T/log")" "systemctl disable --now cel-steward-guard.timer"
  _wd_cmd "$ON_MAIN" uninstall >/dev/null || { echo "second uninstall failed"; return 1; }
  rm -rf "$T"
}

# Neither reads the live /var/lib/cel: a box where the owner has run sudo cel
# watchdog install (even half-way) has root's clone there, and the advice
# then names it instead of $CEL_ROOT.
test_watchdog_install_needs_root() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  local out rc=0
  out="$(unset CEL_WATCHDOG_FAKE_ROOT; _wd_installed_once() { return 1; }; cmd_steward_guard install 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "installed without root"; return 1; }
  assert_contains "$out" "sudo $CEL_ROOT/bin/cel steward guard install"
}

test_watchdog_print_shows_the_unit() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  local out r; r="$(mktemp -d)"
  out="$(CEL_WATCHDOG_FAKE_ROOT="$r" cmd_steward_guard print)"; rm -rf "$r"
  assert_contains "$out" "ExecStart=/usr/local/libexec/cel/cel-watchdog tick"
  assert_contains "$out" "OnUnitActiveSec=1min"
  assert_contains "$out" "sudo $CEL_ROOT/bin/cel steward guard install"
  case "$(printf '%s\n' "$out" | grep '^Exec')" in *"$CEL_ROOT"*|*"$HOME"*) echo "a root unit line names an owner path: $out"; return 1;; esac
}

# cel doctor and cel update compare the owner's fresh build with root's.
test_watchdog_doctor_and_update_compare_with_roots_copy() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  local out rc
  export CEL_WATCHDOG_FAKE_ROOT="$R"
  out="$(boxguard_wd_doctor_line "$T/none" "$ON_MAIN")" && { echo "not installed read as fine"; unset CEL_WATCHDOG_FAKE_ROOT; return 1; }
  assert_contains "$out" "steward guard: not installed"
  : > "$R/etc/systemd/system/cel-manager-watchdog.timer"
  assert_contains "$(boxguard_wd_update_note "$T/none" 2>&1)" "steward guard out of date: run sudo"
  rm -f "$R/etc/systemd/system/cel-manager-watchdog.timer"
  ( unset CEL_WATCHDOG_FAKE_ROOT; _wd_cmd "$ON_MAIN" install >/dev/null ) || { echo "install failed"; unset CEL_WATCHDOG_FAKE_ROOT; return 1; }
  cp "$R/usr/local/libexec/cel/cel-watchdog" "$T/mine"
  out="$(boxguard_wd_doctor_line "$T/mine" "$OFF_MAIN")" || { echo "a matching copy warned: $out"; unset CEL_WATCHDOG_FAKE_ROOT; return 1; }
  assert_contains "$out" "steward guard: ${ON_MAIN:0:12} sha "
  assert_contains "$out" "checkout: ${OFF_MAIN:0:12}, match: yes"
  assert_eq "$(boxguard_wd_update_note "$T/mine" 2>&1)" ""
  echo changed > "$T/mine"
  rc=0; out="$(boxguard_wd_doctor_line "$T/mine" "$OFF_MAIN")" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "match: no"
  assert_contains "$(boxguard_wd_update_note "$T/mine" 2>&1)" "steward guard out of date: run sudo"
  unset CEL_WATCHDOG_FAKE_ROOT; rm -rf "$T"
}

# WHAT DOCTOR ASKS THE OWNER FOR (b299). Root's copy, installed from commit GF_A of a checkout that holds the real
# crate, judged against the same checkout with one thing changed. _gf_change <subject> <command...> commits it as GF_B.
_gf_fake() {
  _wd_fake
  _wd_cmd "$ON_MAIN" install >/dev/null || { echo "install failed: $(cat "$T/log")"; return 1; }
  GF="$T/checkout"; GF_SRC="$GF/rust/crates/cel-watchdog/src"; GF_BIN="$R/usr/local/libexec/cel/cel-watchdog"
  mkdir -p "$GF/rust/crates"; cp -R "$CEL_ROOT/rust/crates/cel-watchdog" "$GF/rust/crates/"
  cp "$CEL_ROOT/rust/Cargo.toml" "$CEL_ROOT/rust/rust-toolchain.toml" "$GF/rust/"
  git init -q -b main "$GF"; git -C "$GF" config maintenance.auto false
  _gf_commit "first"; GF_A="$(git -C "$GF" rev-parse HEAD)"; GF_FIRST="$GF_A"
  printf 'commit %s\nsha256 %s\n' "$GF_A" "$(sha256sum < "$GF_BIN" | cut -d' ' -f1)" > "$R/usr/local/libexec/cel/COMMIT"
  echo "another build" > "$T/mine"
}
_gf_commit() { git -C "$GF" add -A && git -C "$GF" -c user.name=t -c user.email=t@example.invalid commit -qm "$1"; }
_gf_change() { # <subject> <command...>
  git -C "$GF" reset -q --hard "$GF_A"
  "${@:2}" || { echo "the change was not made: $1"; return 1; }
  _gf_commit "$1" || { echo "nothing changed: $1"; return 1; }
  GF_B="$(git -C "$GF" rev-parse HEAD)"
}
_gf_base() { # <command...>: root's copy is installed from the first commit with this done to it
  git -C "$GF" reset -q --hard "$GF_FIRST"
  "$@" && _gf_commit "root's copy" || { echo "the base was not made: $*"; return 1; }
  GF_A="$(git -C "$GF" rev-parse HEAD)"
  sed -i "s/^commit .*/commit $GF_A/" "$R/usr/local/libexec/cel/COMMIT"
}
_gf_line() { # -> doctor's line in GF_OUT, its status in GF_RC
  GF_RC=0; GF_OUT="$(CEL_ROOT="$GF" CEL_WATCHDOG_FAKE_ROOT="$R" boxguard_wd_doctor_line "${1:-$T/mine}" "${GF_B:-$GF_A}")" || GF_RC=$?
}
_gf_fit() { # <what>
  _gf_line; [ "$GF_RC" = 0 ] && [[ "$GF_OUT" == *"fit for use"* && "$GF_OUT" != *"run:"* ]] \
    || { echo "$1 asked the owner for something: $GF_OUT"; return 1; }
  [ -z "$(CEL_ROOT="$GF" CEL_WATCHDOG_FAKE_ROOT="$R" boxguard_wd_update_note "$T/mine" "$GF_B" 2>&1)" ] \
    || { echo "$1: cel update asked the owner"; return 1; }
}
_gf_unfit() { # <what> <what the line must say>
  _gf_line; [ "$GF_RC" = 1 ] && [[ "$GF_OUT" != *"fit for use"* && "$GF_OUT" != *"match: yes"* && "$GF_OUT" == *"$2"* && "$GF_OUT" == *"run: sudo "* ]] \
    || { echo "$1: want '$2' and the command, got (status $GF_RC): $GF_OUT"; return 1; }
  [ "$(grep -c . <<<"$GF_OUT")" = 1 ] || { echo "$1: more than one line"; return 1; }
  [[ "$(CEL_ROOT="$GF" CEL_WATCHDOG_FAKE_ROOT="$R" boxguard_wd_update_note "$T/mine" "$GF_B" 2>&1)" == *"out of date: run sudo"* ]] \
    || { echo "$1: cel update said nothing"; return 1; }
}

test_guard_that_differs_only_in_what_root_never_runs_is_fit() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _gf_fake || return 1
  _gf_change "the suite check" sed -i 's/"-E", "200"/"-E", "201"/; s/== Some(200)/== Some(201)/' "$GF_SRC/sys.rs" && _gf_fit "a change to the suite check" || return 1
  _gf_change "a comment" sed -i '1i // one more line of comment\n' "$GF_SRC/tick.rs" && _gf_fit "a comment" || return 1
  _gf_change "a test" sed -i 's/^mod tests {$/mod tests {\n    const MORE: u8 = 1;/' "$GF_SRC/conf.rs" && _gf_fit "a test" || return 1
  _gf_change "another crate" sed -i 's/^members = \[$/members = [\n    "crates\/more",/' "$GF/rust/Cargo.toml" && _gf_fit "a new crate in the workspace" || return 1
  rm -rf "$T"
}

test_guard_that_differs_in_what_root_runs_says_what_and_the_command() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _gf_fake || return 1
  _gf_change "Waits longer for the manager" sed -i '0,/^    let /s//    let _more = 1;\n    let /' "$GF_SRC/tick.rs" \
    && _gf_unfit "a change to the tick" "what root runs differs: tick.rs (Waits longer for the manager)" || return 1
  _gf_change "Who may be root" sed -i 's/None if euid == 0 =>/None if euid <= 1 =>/' "$GF_SRC/sys.rs" \
    && _gf_unfit "a change beside the suite check" "what root runs differs: sys.rs" || return 1
  _gf_change "A new file" cp "$GF_SRC/conf.rs" "$GF_SRC/more.rs" && _gf_unfit "a new file" "more.rs" || return 1
  _gf_change "Code after the tests" sed -i '$a fn late() {}' "$GF_SRC/conf.rs" && _gf_unfit "code after the test module" "conf.rs" || return 1
  _gf_change "Another compiler" sed -i 's/^channel = .*/channel = "9.9.9"/' "$GF/rust/rust-toolchain.toml" && _gf_unfit "another compiler" "rust-toolchain.toml" || return 1
  _gf_change "Another profile" sed -i 's/^panic = .*/panic = "unwind"/' "$GF/rust/Cargo.toml" && _gf_unfit "another release profile" "Cargo.toml" || return 1
  _gf_change "Its own profile" sed -i 's/^\[profile.release\]$/[profile.release.package.cel-watchdog]\nopt-level = 1\n\n&/' "$GF/rust/Cargo.toml" \
    && _gf_unfit "a profile of its own" "what root runs differs: Cargo.toml" || return 1
  _gf_change "Another edition" sed -i 's/^edition = .*/edition = "2024"/' "$GF/rust/Cargo.toml" && _gf_unfit "another edition" "what root runs differs: Cargo.toml" || return 1
  _gf_change "Build settings at the top" _gf_cargo_config && _gf_unfit "a .cargo at the top of the repo" "what root runs differs: config.toml" || return 1
  # a suite function on one line ends there, not at the next function's brace
  _gf_base sed -i 's/^pub fn choose_root(/fn parent_pid() {}\n&/' "$GF_SRC/sys.rs" || return 1
  _gf_change "Who may be root, again" sed -i 's/None if euid == 0 =>/None if euid <= 1 =>/' "$GF_SRC/sys.rs" \
    && _gf_unfit "a change after a one-line suite function" "what root runs differs: sys.rs" || return 1
  rm -rf "$T"
}

_gf_cargo_config() { mkdir -p "$GF/.cargo" && printf '[build]\nrustflags = ["-O"]\n' > "$GF/.cargo/config.toml"; }

test_guard_whose_difference_cannot_be_judged_is_never_called_fit() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _gf_fake || return 1
  _gf_change "Root asks the suite check" sed -i 's/fake.is_some() \&\& euid != 0 \&\& under_suite()/fake.is_some() \&\& under_suite()/' "$GF_SRC/sys.rs" \
    && _gf_unfit "the suite check asked as root" "cannot be told" || return 1
  _gf_change "Its lock used elsewhere" sed -i '/^fn main/a \    let _ = sys::lock_held;' "$GF_SRC/main.rs" \
    && _gf_unfit "a suite function used elsewhere" "cannot be told" || return 1
  _gf_change "A dependency" sed -i '$a serde_json = "1"' "$GF/rust/crates/cel-watchdog/Cargo.toml" && _gf_unfit "a dependency" "cannot be told" || return 1
  GF_B=0123456789abcdef0123456789abcdef01234567; _gf_unfit "a commit the checkout does not hold" "does not hold commit 0123456789ab" || return 1
  # what leads out of the files compared is in both commits, and only what it leads to changes
  local d toml="$GF/rust/crates/cel-watchdog/Cargo.toml"
  _gf_other() { mkdir -p "$GF/rust/crates/cel-proc/src" && echo "// ${RANDOM}${RANDOM}" > "$GF/rust/crates/cel-proc/src/lib.rs"; }
  for d in '$a cel-proc = { path = "../cel-proc" }' '$a cel-proc.path = "../cel-proc"' '$a [dependencies.cel-proc]\npath = "../cel-proc"' \
    '1i dependencies.cel-proc.path = "../cel-proc"' '$a [target."cfg(unix)".dependencies]\ncel-proc = { path = "../cel-proc" }' \
    's/^publish.workspace = true$/&\nbuild = "..\/cel-proc\/src\/lib.rs"/' 's/^path = "src.main.rs"$/path = "..\/cel-proc\/src\/lib.rs"/'; do
    _gf_base sed -i "$d" "$toml" || return 1
    _gf_change "Only the other crate" _gf_other && _gf_unfit "another crate, by: $d" "cannot be told" || return 1
  done
  for d in 'const X: \&str = include_str!("../../cel-proc/src/lib.rs");' '#[path = "../../cel-proc/src/lib.rs"]\nmod other;'; do
    _gf_base sed -i "s|^fn main() |$d\n&|" "$GF_SRC/main.rs" || return 1
    _gf_change "Only the file taken in" _gf_other && _gf_unfit "a file taken in, by: $d" "main.rs takes in another file" || return 1
  done
  _gf_base sed -i '/^fn main/a \    let _ = sys::lock_held;' "$GF_SRC/main.rs" || return 1
  _gf_change "Only the function's body" sed -i 's/"-E", "200"/"-E", "201"/; s/== Some(200)/== Some(201)/' "$GF_SRC/sys.rs" \
    && _gf_unfit "a suite function root already uses" "which part of main.rs root runs" || return 1
  rm -rf "$T"
}

# Root's program itself, whatever its record says and whatever this checkout builds.
test_guard_changed_by_hand_missing_or_unreadable_is_never_called_fit() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _gf_fake || return 1
  GF_B="$GF_A"; cp "$GF_BIN" "$T/mine"
  _gf_line; [ "$GF_RC" = 0 ] && [[ "$GF_OUT" == *"match: yes"* ]] || { echo "an untouched copy warned: $GF_OUT"; return 1; }
  chmod 0775 "$GF_BIN"; _gf_unfit "a copy others may write" "can be changed by someone other than root" || return 1
  chmod 0000 "$GF_BIN"; _gf_unfit "a copy that cannot be read" "cannot be read" || return 1
  chmod 0755 "$GF_BIN"; echo "one more line" >> "$GF_BIN"; _gf_unfit "a copy changed by hand" "is not the one that was installed" || return 1
  rm -f "$GF_BIN"; _gf_unfit "a missing copy" "is missing" || return 1
  rm -rf "$T"
}

# Builds cel-watchdog alone, as root's install does, into a fresh target
# folder, in the box's own build slot (a test's XDG_DATA_HOME is private).
# Prints the binary's path.
_wd_cargo_build() { # <rust dir> <target dir> <commit>
  ( cd "$1" && CEL_BUILD_COMMIT="$3" CARGO_TARGET_DIR="$2" \
      CEL_BUILD_SLOT_DIR="${CEL_BUILD_SLOT_DIR:-$HOME/.local/share/cel/build-slot}" \
      cmd_build_slot -- cargo build --quiet --release --locked --target x86_64-unknown-linux-musl -p cel-watchdog ) >&2 \
    || return 1
  printf '%s/x86_64-unknown-linux-musl/release/cel-watchdog' "$2"
}
# The suite's own build of this checkout (the whole workspace, as cel update
# builds it), when tests/run.sh made one.
_wd_suite_watchdog() { [ -x "${CEL_SUITE_RT_BIN%/*}/cel-watchdog" ] && printf '%s' "${CEL_SUITE_RT_BIN%/*}/cel-watchdog"; }

# THE REBUILD-ONLY-WHEN-CHANGED RULE. cel update compares the sha256 of the
# owner's build with root's, so two clean builds of the same watchdog code
# must agree: in separate target folders, from checkouts at different paths
# (root's clone is not the owner's), and at different commits (the binary
# embeds none). If this ever fails, cel update must switch to comparing the
# watchdog's source-tree hash instead (docs/background-services.md, "The root watchdog").
test_watchdog_build_is_reproducible() {
  T="$(mktemp -d)"
  mkdir -p "$T/elsewhere"
  ( cd "$CEL_ROOT" && tar --exclude=./rust/target -cf - ./rust ) | tar -xf - -C "$T/elsewhere"
  local a b
  a="$(_wd_cargo_build "$CEL_ROOT/rust" "$T/a" 1111111111111111111111111111111111111111)" || { echo "first build failed"; return 1; }
  b="$(_wd_cargo_build "$T/elsewhere/rust" "$T/b" 2222222222222222222222222222222222222222)" || { echo "second build failed"; return 1; }
  local sa sb sw w
  sa="$(sha256sum < "$a")"; sb="$(sha256sum < "$b")"
  assert_eq "${sb%% *}" "${sa%% *}" || { echo "cel-watchdog does not build reproducibly"; return 1; }
  # and the owner's whole-workspace build (what cel update compares) agrees
  if w="$(_wd_suite_watchdog)"; then
    sw="$(sha256sum < "$w")"
    assert_eq "${sw%% *}" "${sa%% *}" || { echo "the workspace build of cel-watchdog differs from the -p build"; return 1; }
  fi
  rm -rf "$T"
}

# The real tick, in the fake root: a down manager is started and the owner's
# cel runs through runuser; an answering one, or an active unit, is left be;
# a config others can write is refused before anything runs.
test_watchdog_tick_hands_off_through_runuser() {
  ! _wd_not_as_root "${FUNCNAME[0]}" || return 0
  _wd_fake
  local bin me uid out rc
  bin="$(_wd_suite_watchdog)" || bin="$(_wd_cargo_build "$CEL_ROOT/rust" "$T/target" "$ON_MAIN")" || { echo "build failed"; return 1; }
  me="$(id -un)"; uid="$(id -u)"
  mkdir -p "$R/etc/cel" "$T/plane/bin"
  printf '#!/bin/bash\necho "cel $* as $(id -un) runtime $XDG_RUNTIME_DIR" >> "%s/handoff"\n' "$T" > "$T/plane/bin/cel"
  chmod 0755 "$T/plane/bin/cel"
  printf 'owner=%s\nuid=%s\ncel_root=%s\n' "$me" "$uid" "$T/plane" > "$R/etc/cel/watchdog.conf"
  printf 'root:x:0:0::/root:/bin/sh\n%s:x:%s:%s::/nonexistent:/bin/sh\n' "$me" "$uid" "$(id -g)" > "$R/etc/passwd"
  chmod -R go-w "$R"
  # the manager is down: is-system-running says offline until start
  cat > "$R/usr/bin/systemctl" <<EOF
#!/bin/bash
echo "systemctl \$*" >> "$T/log"
case "\$*" in
  *is-system-running*) if [ -f "$T/up" ]; then echo running; else echo offline; fi ;;
  *is-active*) [ -f "$T/up" ] || [ -f "$T/hung" ] ;;
  "start user@$uid.service") : > "$T/up" ;;
  *) exit 1 ;;
esac
EOF
  out="$(CEL_WATCHDOG_FAKE_ROOT="$R" "$bin" tick 2>&1)" || { echo "tick failed: $out"; return 1; }
  assert_contains "$(cat "$T/log")" "systemctl --user -M $me@ is-system-running"
  assert_contains "$(cat "$T/log")" "systemctl start user@$uid.service"
  assert_contains "$(cat "$T/log")" "runuser -u $me -- /usr/bin/env XDG_RUNTIME_DIR=/run/user/$uid $T/plane/bin/cel dash --ensure"
  assert_eq "$(cat "$T/handoff")" "$(printf 'cel dash --ensure as %s runtime /run/user/%s\ncel pages --ensure as %s runtime /run/user/%s' "$me" "$uid" "$me" "$uid")"
  # up: nothing started, nothing handed off
  : > "$T/log"; rm -f "$T/handoff"
  CEL_WATCHDOG_FAKE_ROOT="$R" "$bin" tick >/dev/null 2>&1 || { echo "tick failed with the manager up"; return 1; }
  ! grep -q 'start\|runuser' "$T/log" || { echo "acted on an answering manager: $(cat "$T/log")"; return 1; }
  # active but silent: never restarted
  rm -f "$T/up"; : > "$T/hung"; : > "$T/log"
  out="$(CEL_WATCHDOG_FAKE_ROOT="$R" "$bin" tick 2>&1)" || { echo "tick failed on a hung manager"; return 1; }
  assert_contains "$out" "left alone"
  ! grep -q 'start\|runuser' "$T/log" || { echo "restarted an active manager: $(cat "$T/log")"; return 1; }
  # a config whose uid is not the owner's in /etc/passwd is refused
  rm -f "$T/hung"; : > "$T/log"
  printf 'root:x:0:0::/root:/bin/sh\n%s:x:%s:%s::/nonexistent:/bin/sh\n' "$me" "$((uid + 1))" "$(id -g)" > "$R/etc/passwd"
  rc=0; out="$(CEL_WATCHDOG_FAKE_ROOT="$R" "$bin" tick 2>&1)" || rc=$?
  assert_eq "$rc" 2
  assert_contains "$out" "the config says $uid - refused"
  [ ! -s "$T/log" ] || { echo "ran something with a uid/owner mismatch: $(cat "$T/log")"; return 1; }
  printf 'root:x:0:0::/root:/bin/sh\n%s:x:%s:%s::/nonexistent:/bin/sh\n' "$me" "$uid" "$(id -g)" > "$R/etc/passwd"
  # a config the owner could rewrite is never read as root
  chmod 0666 "$R/etc/cel/watchdog.conf"
  rc=0; out="$(CEL_WATCHDOG_FAKE_ROOT="$R" "$bin" tick 2>&1)" || rc=$?
  assert_eq "$rc" 2
  assert_contains "$out" "writable by no one else"
  [ ! -s "$T/log" ] || { echo "ran something with an untrusted config: $(cat "$T/log")"; return 1; }
  rm -rf "$T"
}

# The fence follows workspace and path crates, so a dependency added to a
# shared library cannot reach root's watchdog unchecked; only what an allowed
# EXTERNAL crate pulls in is exempt.
_wd_meta() { # <extra edge "from:to", or empty>
  jq -n --arg extra "$1" '
    def pkg($n; $src): {id: ("p+" + $n), name: $n, source: $src};
    def dep($n): {pkg: ("p+" + $n), dep_kinds: [{kind: null}]};
    ($extra | split(":")) as $e
    | { packages: [pkg("cel-watchdog"; null), pkg("cel-agent"; null), pkg("cel-format"; null), pkg("cel-proc"; null),
                   pkg("cel-steward"; null), pkg("serde_json"; "registry+x"), pkg("itoa"; "registry+x"), pkg("libc"; "registry+x")],
        workspace_members: ["p+cel-watchdog", "p+cel-agent", "p+cel-format", "p+cel-proc", "p+cel-steward"],
        resolve: { nodes: ([
          {id: "p+cel-watchdog", deps: [dep("cel-format")]},
          {id: "p+cel-agent", deps: [dep("cel-format"), dep("cel-proc")]},
          {id: "p+cel-format", deps: [dep("serde_json")]},
          {id: "p+cel-proc", deps: []}, {id: "p+cel-steward", deps: [dep("libc")]},
          {id: "p+serde_json", deps: [dep("itoa")]}, {id: "p+itoa", deps: []}, {id: "p+libc", deps: []} ]
          | map(if ($e | length) == 2 and .id == ("p+" + $e[0]) then .deps += [dep($e[1])] else . end)) } }'
}

test_watchdog_fence_follows_path_crates() {
  T="$(mktemp -d)"
  local out rc
  _wd_meta "" > "$T/ok.json"
  out="$(python3 "$CEL_ROOT/tools/rust/deny-deps.py" --metadata "$T/ok.json" 2>&1)" \
    || { echo "an in-fence graph (serde_json's own itoa aside) was refused: $out"; return 1; }
  _wd_meta "cel-proc:libc" > "$T/deep.json"
  rc=0; out="$(python3 "$CEL_ROOT/tools/rust/deny-deps.py" --metadata "$T/deep.json" 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "cel-agent -> cel-proc -> libc"
  _wd_meta "cel-format:cel-steward" > "$T/local.json"
  rc=0; out="$(python3 "$CEL_ROOT/tools/rust/deny-deps.py" --metadata "$T/local.json" 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "cel-watchdog -> cel-format -> cel-steward"
  assert_contains "$out" "cel-watchdog -> cel-format -> cel-steward -> libc"
  rm -rf "$T"
}

# A waiter names what it waits behind: the holder's pid, since when, where
# and what it runs - the command's name, never its arguments. The record is
# private (0600) and goes when the command returns.
_bg_holder() { cut -f1 "$T/slots/slot-0.holder"; }
test_build_slot_wait_names_the_live_holder_by_name_only() {
  T="$(mktemp -d)"
  export CEL_BUILD_SLOT_DIR="$T/slots" CEL_BUILD_SLOT_POLL=0.1 CEL_CONFIG_FILE="$T/none.yaml"
  local pid
  ( cd "$T" && cmd_build_slot -- bash -c 'sleep 1' widget-secret-token ) 2>/dev/null &
  for _ in $(seq 1 30); do [ -s "$T/slots/slot-0.holder" ] && break; sleep 0.1; done
  pid="$(_bg_holder)"
  assert_eq "$(stat -c %a "$T/slots/slot-0.holder")" 600 || { rm -rf "$T"; return 1; }
  ! grep -q widget-secret-token "$T/slots/slot-0.holder" || { echo "the holder record carries the command's arguments"; rm -rf "$T"; return 1; }
  ( cmd_build_slot -- true ) 2>"$T/err"
  wait
  assert_contains "$(cat "$T/err")" "waiting for a build slot (1 in use box-wide, held by pid $pid since " || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/err")" " in $T: bash) - not starting" || { rm -rf "$T"; return 1; }
  ! grep -q widget-secret-token "$T/err" || { echo "the wait line carries the command's arguments"; rm -rf "$T"; return 1; }
  [ ! -e "$T/slots/slot-0.holder" ] || { echo "the holder record outlived its command"; rm -rf "$T"; return 1; }
  # a label, when the caller gives one
  ( cd "$T" && CEL_BUILD_SLOT_LABEL="cel runtime build" cmd_build_slot -- sleep 1 ) 2>/dev/null &
  for _ in $(seq 1 30); do [ -s "$T/slots/slot-0.holder" ] && break; sleep 0.1; done
  ( cmd_build_slot -- true ) 2>"$T/err"
  wait
  assert_contains "$(cat "$T/err")" " in $T: cel runtime build) - not starting" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A record is never seen half written: until it is whole, no file a reader's
# `wait-*` or `slot-*.holder` matches exists (a counter finding an unreadable
# one removes it, and the waiter then waits unrecorded).
test_build_slot_record_is_never_visible_half_written() {
  T="$(mktemp -d)"
  mkdir -p "$T/slots"
  local seen
  seen="$(
    mv() { compgen -G "$T/slots/wait-*" || true; compgen -G "$T/slots/slot-*.holder" || true; command mv "$@"; }
    _boxguard_slot_record "$T/slots/wait-$$" "$$" "image fixture code"
    _boxguard_slot_record "$T/slots/slot-0.holder" "$$" "other build"
  )"
  assert_eq "$seen" "$T/slots/wait-$$" || { echo "visible before whole: $seen"; rm -rf "$T"; return 1; }
  assert_eq "$(cut -f5 "$T/slots/wait-"*)" "image fixture code" || { rm -rf "$T"; return 1; }
  assert_eq "$(cut -f5 "$T/slots/slot-0.holder")" "other build" || { rm -rf "$T"; return 1; }
  assert_eq "$(ls -A "$T/slots" | grep -c tmp)" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A long wait keeps naming its holder (F34c): the first line at once, then a
# reminder every CEL_BUILD_SLOT_REPEAT seconds, asked again. A caller that
# keeps the command's output gets them on the descriptor it names instead.
test_build_slot_wait_repeats_the_holder_on_the_named_descriptor() {
  T="$(mktemp -d)"
  export CEL_BUILD_SLOT_DIR="$T/slots" CEL_BUILD_SLOT_POLL=0.1 CEL_CONFIG_FILE="$T/none.yaml"
  ( cd "$T" && CEL_BUILD_SLOT_LABEL="fixture holder" cmd_build_slot -- \
      bash -c 'for _ in $(seq 1 300); do [ -e "$0" ] && exit 0; sleep 0.1; done' "$T/release" ) 2>/dev/null &
  for _ in $(seq 1 30); do [ -s "$T/slots/slot-0.holder" ] && break; sleep 0.1; done
  local pid; pid="$(_bg_holder)"
  ( CEL_BUILD_SLOT_REPEAT=1 CEL_BUILD_SLOT_SAY_FD=3 cmd_build_slot -- echo built ) 3>"$T/say" 2>"$T/err" >"$T/out" &
  local w=$!
  for _ in $(seq 1 50); do grep -q 'still waiting' "$T/say" 2>/dev/null && break; sleep 0.1; done
  touch "$T/release"; wait "$w"; wait
  assert_contains "$(cat "$T/say")" "waiting for a build slot (1 in use box-wide, held by pid $pid since " || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/say")" "still waiting for a build slot (1 in use box-wide, held by pid $pid since " || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/say")" " in $T: fixture holder)" || { rm -rf "$T"; return 1; }
  [ ! -s "$T/err" ] || { echo "the waiting lines went to stderr: $(cat "$T/err")"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/out")" built || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A record is trusted only while its slot's lock is really held, and only for
# the same process (pid and kernel start time): a record a dead holder left,
# a pid the kernel has given to another process, or a record for a slot that
# is free names nobody.
test_build_slot_holder_record_names_nobody_unless_proven() {
  T="$(mktemp -d)"
  export CEL_BUILD_SLOT_DIR="$T/slots" CEL_BUILD_SLOT_POLL=0.1 CEL_CONFIG_FILE="$T/none.yaml"
  mkdir -p "$T/slots"
  local start me="$BASHPID"
  start="$(_boxguard_pid_start "$me")"
  # a live pid that is another process than the one recorded (reused pid)
  printf '%s\t1\t0\t/nowhere\tgone\n' "$me" >"$T/slots/slot-0.holder"
  ( exec 9>"$T/slots/slot-0.lock"; flock 9; sleep 1 ) &
  sleep 0.2
  ( cmd_build_slot -- true ) 2>"$T/err"
  wait
  assert_eq "$(cat "$T/err")" "build-slot: waiting for a build slot (1 in use box-wide) - not starting a second heavy build" || { rm -rf "$T"; return 1; }
  # the right process, but nobody holds the slot
  printf '%s\t%s\t0\t/nowhere\tgone\n' "$me" "$start" >"$T/slots/slot-0.holder"
  assert_eq "$(_boxguard_slot_holders "$T/slots" 1)" "" || { rm -rf "$T"; return 1; }
  # the right process holding the slot: named
  ( exec 9>"$T/slots/slot-0.lock"; flock 9; sleep 1 ) &
  sleep 0.2
  assert_contains "$(_boxguard_slot_holders "$T/slots" 1)" "pid $me since " || { rm -rf "$T"; return 1; }
  wait
  rm -rf "$T"
}

# Interrupted (TERM to the build's process group), the holder still takes its
# record with it. (INT is trapped the same way; a test cannot send it: a
# background job starts with SIGINT ignored, which bash cannot trap.)
test_build_slot_holder_record_goes_when_the_build_is_interrupted() {
  T="$(mktemp -d)"
  export CEL_BUILD_SLOT_DIR="$T/slots" CEL_CONFIG_FILE="$T/none.yaml"
  local sig group
  for sig in TERM; do
    setsid bash -c 'source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/boxguard.sh"; cmd_build_slot -- sleep 30' 2>/dev/null &
    group=$!
    for _ in $(seq 1 30); do [ -s "$T/slots/slot-0.holder" ] && break; sleep 0.1; done
    [ -s "$T/slots/slot-0.holder" ] || { echo "$sig: no holder record"; rm -rf "$T"; return 1; }
    kill -s "$sig" -- "-$group"
    for _ in $(seq 1 30); do [ ! -e "$T/slots/slot-0.holder" ] && break; sleep 0.1; done
    [ ! -e "$T/slots/slot-0.holder" ] || { echo "$sig: the record outlived the interrupted build"; kill -9 -- "-$group" 2>/dev/null; rm -rf "$T"; return 1; }
    wait "$group" 2>/dev/null || true
  done
  rm -rf "$T"
}
