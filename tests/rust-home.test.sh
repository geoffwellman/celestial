# shellcheck shell=bash
# THE RUST HOMES OF A CEL BUILD UNDER A SCRATCH HOME (lib/rustenv.sh). A cel command run with HOME set to a scratch
# folder used to find no toolchain there, and rustup downloaded one (about 820 MB) each time. Now the homes are this
# user's own (the passwd entry's home), a build uses the toolchain that is installed there, and when it is not there
# the build is refused in words, with nothing downloaded. A real HOME is untouched.
#
# The toolchain is a stand-in: a folder with rustup's own `components` file, under the homes the test names, and a
# stand-in `rustup` and `cargo` on PATH that write what they were run with (their RUSTUP_HOME, CARGO_HOME and HOME)
# to a log. A stand-in rustup that installs anything writes "downloaded" there, which no test may find.
# The passwd entry is a function named getent in the test's own shell, so no test edits the real passwd database.

# A checkout whose rust/ names the pinned toolchain: <ws>/rust-toolchain.toml. The components and target it names
# are the ones the toolchain folder must hold.
_rh_ws() { # <ws dir>
  mkdir -p "$1" && cat > "$1/rust-toolchain.toml" <<'EOF'
[toolchain]
channel = "1.98.1"
profile = "minimal"
components = ["clippy", "rustfmt"]
targets = ["x86_64-unknown-linux-musl"]
EOF
  printf '[package]\nname = "w"\nversion = "0.0.0"\nedition = "2021"\n' > "$1/Cargo.toml"
}

# A toolchain folder under <home>/.rustup with the listed components (rustup's names, as its own components file has them).
_rh_toolchain() { # <home> <channel-host> <component names...>
  local home="$1" tc="$2" d; shift 2
  d="$home/.rustup/toolchains/$tc/lib/rustlib"
  mkdir -p "$d" && printf '%s\n' "$@" > "$d/components"
}
_RH_FULL=(cargo-x86_64-unknown-linux-gnu rustc-x86_64-unknown-linux-gnu clippy-preview-x86_64-unknown-linux-gnu \
  rustfmt-preview-x86_64-unknown-linux-gnu rust-std-x86_64-unknown-linux-gnu rust-std-x86_64-unknown-linux-musl)

# Stand-in rustup and cargo: each writes its name, arguments and homes to <log>. rustup says "downloaded" for an install.
_rh_standins() { # <bin dir> <log>
  mkdir -p "$1" && : > "$2"
  cat > "$1/rustup" <<EOF
#!/bin/bash
printf 'rustup %s RUSTUP_HOME=%s CARGO_HOME=%s HOME=%s\n' "\$*" "\${RUSTUP_HOME-}" "\${CARGO_HOME-}" "\$HOME" >> "$2"
case "\$*" in "toolchain install"*) echo "downloaded" >> "$2" ;; esac
exit 0
EOF
  cat > "$1/cargo" <<EOF
#!/bin/bash
printf 'cargo %s RUSTUP_HOME=%s CARGO_HOME=%s HOME=%s AUTO=%s\n' "\$*" "\${RUSTUP_HOME-}" "\${CARGO_HOME-}" "\$HOME" "\${RUSTUP_AUTO_INSTALL-}" >> "$2"
[ "\$1" != locate-project ] || printf '%s/Cargo.toml\n' "\$PWD"
exit 0
EOF
  chmod 0755 "$1/rustup" "$1/cargo"
}

# Runs <script> in a bash whose HOME is <home>, whose passwd entry names <real>, and whose PATH is <path>.
_rh_in() { # <home> <real> <path> <script> -> the script's status; its output on stdout and stderr
  env -i PATH="$3" HOME="$1" LANG=C CEL_BUILD_SLOT_DIR="$T/slot" TMPDIR="$T" XDG_DATA_HOME="$T/data" \
    REAL_HOME="$2" CEL_ROOT="$CEL_ROOT" T="$T" \
    /bin/bash -c 'getent() { [ "$1" = passwd ] && printf "x:x:%s:%s::%s:/bin/bash\n" "$(id -u)" "$(id -g)" "$REAL_HOME"; }
      . "$CEL_ROOT/lib/common.sh" && . "$CEL_ROOT/lib/rt.sh" && . "$CEL_ROOT/lib/boxguard.sh" && '"$4"
}

_rh_setup() { # sets T, WS, REAL, SCR, BIN, LOG
  T="$(mktemp -d)"; WS="$T/ws/rust"; REAL="$T/real"; SCR="$T/scratch"; BIN="$T/bin"; LOG="$T/log"
  mkdir -p "$REAL" "$SCR"
  _rh_ws "$WS"
  _rh_standins "$BIN" "$LOG"
}

test_a_scratch_home_builds_with_the_boxs_toolchain_and_downloads_nothing() {
  _rh_setup
  _rh_toolchain "$REAL" "1.98.1-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && CARGO_TARGET_DIR='$T/target' rt_cargo build --release" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$LOG"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$LOG")" "cargo build --release RUSTUP_HOME=$REAL/.rustup CARGO_HOME=$REAL/.cargo HOME=$SCR" \
    || { cat "$LOG"; rm -rf "$T"; return 1; }
  ! grep -q downloaded "$LOG" || { echo "a toolchain was downloaded"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CI container whose HOME differs from the passwd home, and holds the pinned toolchain itself: the build uses
# that HOME's own rustup and cargo homes, without a download. The passwd home has none, so it is not the one used.
test_a_toolchain_only_under_a_scratch_home_is_used_without_a_download() {
  _rh_setup
  _rh_toolchain "$SCR" "1.98.1-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && CARGO_TARGET_DIR='$T/target' rt_cargo build --release" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$LOG"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$LOG")" "cargo build --release RUSTUP_HOME=$SCR/.rustup CARGO_HOME=$SCR/.cargo HOME=$SCR" \
    || { cat "$LOG"; rm -rf "$T"; return 1; }
  ! grep -q downloaded "$LOG" || { echo "a toolchain was downloaded"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_scratch_home_without_the_pinned_toolchain_is_refused_in_words_and_nothing_is_downloaded() {
  _rh_setup
  _rh_toolchain "$REAL" "1.90.0-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && CARGO_TARGET_DIR='$T/target' rt_cargo build --release" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "cel: cannot build with the pinned Rust toolchain here: toolchain 1.98.1 is not installed in $REAL/.rustup." \
    || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "Run \`cel setup\` from your own shell (HOME=$REAL)" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "nothing was downloaded" || { rm -rf "$T"; return 1; }
  [ ! -s "$LOG" ] || { echo "a stand-in ran: $(cat "$LOG")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_pinned_toolchain_missing_a_target_or_component_is_refused() {
  _rh_setup
  _rh_toolchain "$REAL" "1.98.1-x86_64-unknown-linux-gnu" cargo-x86_64-unknown-linux-gnu rustc-x86_64-unknown-linux-gnu \
    clippy-preview-x86_64-unknown-linux-gnu rust-std-x86_64-unknown-linux-gnu
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && CARGO_TARGET_DIR='$T/target' rt_cargo build" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "lacks rustfmt rust-std-x86_64-unknown-linux-musl" || { cat "$T/out"; rm -rf "$T"; return 1; }
  [ ! -s "$LOG" ] || { echo "a stand-in ran: $(cat "$LOG")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Under a scratch HOME rustup may never install: a cargo reached through bash -c, make or a proxy sees the setting.
test_a_bash_c_under_a_scratch_home_never_lets_rustup_install() {
  _rh_setup
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && cmd_build_slot -- bash -c 'cargo --version'" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$LOG"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$LOG")" "AUTO=0" || { cat "$LOG"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A real HOME exports nothing: the setting is for a scratch HOME only.
test_a_real_home_does_not_set_the_auto_install_switch() {
  _rh_setup
  _rh_toolchain "$REAL" "1.98.1-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$REAL" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && cmd_build_slot -- cargo --version" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$LOG"; rm -rf "$T"; return 1; }
  grep -q ' AUTO=$' "$LOG" || { echo "the real home set the switch: $(cat "$LOG")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# cargo +nightly: the named toolchain must be installed; the pinned one is not what runs.
test_a_plus_toolchain_that_is_not_installed_is_refused_and_nothing_is_downloaded() {
  _rh_setup
  _rh_toolchain "$REAL" "1.98.1-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && cmd_build_slot -- cargo +nightly --version" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 1 || { cat "$T/out" "$LOG"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "toolchain nightly is not installed" || { cat "$T/out"; rm -rf "$T"; return 1; }
  ! grep -q '^cargo' "$LOG" || { echo "cargo ran"; cat "$LOG"; rm -rf "$T"; return 1; }
  ! grep -q downloaded "$LOG" || { echo "a toolchain was downloaded"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_plus_toolchain_that_is_installed_runs_from_the_homes_that_hold_it() {
  _rh_setup
  _rh_toolchain "$REAL" "nightly-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && cmd_build_slot -- cargo +nightly --version" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$LOG"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$LOG")" "cargo +nightly --version RUSTUP_HOME=$REAL/.rustup" || { cat "$LOG"; rm -rf "$T"; return 1; }
  ! grep -q downloaded "$LOG" || { echo "a toolchain was downloaded"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# rustup commands that would install are not run under a scratch HOME, whatever toolchain is installed.
test_a_rustup_that_would_install_is_refused_under_a_scratch_home() {
  _rh_setup
  _rh_toolchain "$REAL" "1.98.1-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && cmd_build_slot -- rustup toolchain install stable" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 1 || { cat "$T/out" "$LOG"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "would install" || { cat "$T/out"; rm -rf "$T"; return 1; }
  ! grep -q downloaded "$LOG" || { echo "a toolchain was downloaded"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_explicit_rustup_and_cargo_homes_win_over_the_scratch_homes() {
  _rh_setup
  local X="$T/elsewhere/.rustup" Y="$T/elsewhere/.cargo"
  _rh_toolchain "$T/elsewhere" "1.98.1-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && RUSTUP_HOME='$X' CARGO_HOME='$Y' CARGO_TARGET_DIR='$T/target' rt_cargo build" \
    >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$LOG"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$LOG")" "cargo build RUSTUP_HOME=$X CARGO_HOME=$Y HOME=$SCR" || { cat "$LOG"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_an_explicit_rustup_home_keeps_the_other_home_of_the_real_user() {
  _rh_setup
  _rh_toolchain "$REAL" "1.98.1-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && RUSTUP_HOME='$REAL/.rustup' CARGO_TARGET_DIR='$T/target' rt_cargo build" \
    >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$LOG")" "cargo build RUSTUP_HOME=$REAL/.rustup CARGO_HOME=$REAL/.cargo HOME=$SCR" || { cat "$LOG"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_real_home_is_unchanged_and_nothing_is_exported() {
  _rh_setup
  # no toolchain at all: under a real HOME nothing is checked, so the build starts (and rustup, not cel, would decide)
  local rc=0
  _rh_in "$REAL" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && CARGO_TARGET_DIR='$T/target' rt_cargo build" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$LOG")" "cargo build RUSTUP_HOME= CARGO_HOME= HOME=$REAL" || { cat "$LOG"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_scratch_home_with_no_passwd_entry_is_refused_not_guessed() {
  _rh_setup
  local rc=0
  env -i PATH="$BIN:/usr/bin:/bin" HOME="$SCR" LANG=C T="$T" CEL_ROOT="$CEL_ROOT" \
    /bin/bash -c 'getent() { return 2; }; . "$CEL_ROOT/lib/common.sh" && . "$CEL_ROOT/lib/rt.sh" && cd "$T/ws/rust" && CARGO_TARGET_DIR="$T/target" rt_cargo build' \
    >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "set RUSTUP_HOME and CARGO_HOME" || { cat "$T/out"; rm -rf "$T"; return 1; }
  [ ! -s "$LOG" ] || { echo "a stand-in ran: $(cat "$LOG")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_cel_box_build_slot_applies_the_same_homes() {
  _rh_setup
  _rh_toolchain "$REAL" "1.98.1-x86_64-unknown-linux-gnu" "${_RH_FULL[@]}"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && cmd_build_slot -- cargo --version" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$LOG")" "cargo --version RUSTUP_HOME=$REAL/.rustup CARGO_HOME=$REAL/.cargo HOME=$SCR" || { cat "$LOG"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_cel_box_build_slot_refuses_a_cargo_without_the_pinned_toolchain() {
  _rh_setup
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$WS' && cmd_build_slot -- cargo --version" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "toolchain 1.98.1 is not installed" || { cat "$T/out"; rm -rf "$T"; return 1; }
  [ ! -s "$LOG" ] || { echo "a stand-in ran: $(cat "$LOG")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A checkout with no rust-toolchain file above it: the box's default toolchain runs, and rustup's settings.toml
# must name one that is installed (lib/rustenv.sh _rust_default_check). Each refusal is said in words and runs nothing.
_rh_plain_ws() { # <dir>
  mkdir -p "$1" && printf '[package]\nname = "w"\nversion = "0.0.0"\nedition = "2021"\n' > "$1/Cargo.toml"
}
_rh_default_bins() { # <real home> <toolchain>: a stand-in cargo and rustc, executable, under the toolchain
  local d="$1/.rustup/toolchains/$2/bin"
  mkdir -p "$d" && printf '#!/bin/sh\nexit 0\n' > "$d/cargo" && cp "$d/cargo" "$d/rustc" && chmod 0755 "$d/cargo" "$d/rustc"
}

test_a_build_with_no_toolchain_file_and_no_default_named_is_refused_and_nothing_runs() {
  _rh_setup
  local plain="$T/ws/plain"; _rh_plain_ws "$plain"
  mkdir -p "$REAL/.rustup" && printf '[settings]\nversion = "12"\n' > "$REAL/.rustup/settings.toml"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$plain' && CARGO_TARGET_DIR='$T/target' rt_cargo build --release" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "no rust-toolchain file names the compiler above $plain, and $REAL/.rustup names no default toolchain" \
    || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "nothing was downloaded" || { rm -rf "$T"; return 1; }
  [ ! -s "$LOG" ] || { echo "a stand-in ran: $(cat "$LOG")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_build_with_no_toolchain_file_whose_named_default_is_not_installed_is_refused() {
  _rh_setup
  local plain="$T/ws/plain"; _rh_plain_ws "$plain"
  mkdir -p "$REAL/.rustup" && printf 'default_toolchain = "1.99.0-x86_64-unknown-linux-gnu"\n' > "$REAL/.rustup/settings.toml"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$plain' && CARGO_TARGET_DIR='$T/target' rt_cargo build --release" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "the default toolchain 1.99.0-x86_64-unknown-linux-gnu is not installed in $REAL/.rustup" \
    || { cat "$T/out"; rm -rf "$T"; return 1; }
  [ ! -s "$LOG" ] || { echo "a stand-in ran: $(cat "$LOG")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_build_with_no_toolchain_file_runs_the_installed_default_and_downloads_nothing() {
  _rh_setup
  local plain="$T/ws/plain"; _rh_plain_ws "$plain"
  mkdir -p "$REAL/.rustup" && printf 'default_toolchain = "1.99.0-x86_64-unknown-linux-gnu"\n' > "$REAL/.rustup/settings.toml"
  _rh_default_bins "$REAL" "1.99.0-x86_64-unknown-linux-gnu"
  local rc=0
  _rh_in "$SCR" "$REAL" "$BIN:/usr/bin:/bin" "cd '$plain' && CARGO_TARGET_DIR='$T/target' rt_cargo build --release" >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 0 || { cat "$T/out" "$LOG"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$LOG")" "cargo build --release" || { cat "$LOG"; rm -rf "$T"; return 1; }
  ! grep -q downloaded "$LOG" || { echo "a toolchain was downloaded"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
