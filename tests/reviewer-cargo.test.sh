# shellcheck shell=bash
# A REVIEWER'S CARGO. Every reviewer of a repo builds into one shared
# CARGO_TARGET_DIR (lib/run.sh _run_reviewer_cargo_target), and cargo takes a
# workspace crate's last compile from any checkout as fresh while this
# checkout's files are older: one PR's review would build and test another
# PR's crates. So a reviewer's plain `cargo` is the plane's shim
# (tools/reviewers/bin/cargo, first on its PATH), which runs the real one
# through rt_cargo (lib/rt.sh). Commands run here under the reviewer's real
# launch prefix (_run_launch_env), as a command it types would.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"
source "${BASH_SOURCE[0]%/*}/lib/cargo-ws.sh" # beside this file, whatever CEL_ROOT names

_rc_as() { # <role> <target dir> <command...> - run under that role's launch prefix, its cargo target set as a reviewer's launch sets it
  local role="$1" tgt="$2"; shift 2
  local -a LAUNCH_ENV_EXTRA=("CARGO_TARGET_DIR=$tgt")
  bash -c "$(_run_launch_env "$role" "$T" /r.md) $(printf '%q ' "$@")"
}

test_reviewer_cargo_is_the_planes_shim_and_only_a_reviewers() {
  T="$(mktemp -d)"
  assert_eq "$(_rc_as reviewer "$T/target" /bin/bash -c 'command -v cargo')" "$CEL_ROOT/tools/reviewers/bin/cargo" || { rm -rf "$T"; return 1; }
  local r
  for r in solo orchestrator root; do
    case "$(_rc_as "$r" "$T/target" /bin/bash -c 'command -v cargo')" in
      "$CEL_ROOT/tools/"*) echo "a $r launch got the reviewer's cargo"; rm -rf "$T"; return 1 ;;
    esac
  done
  rm -rf "$T"
}

# THE SHIM NEVER WAITS FOR A LOCK ITS OWN CALLER HOLDS. A reviewer that runs
# the suite in a checkout from before rt_cargo's re-entrancy marker gets that
# checkout's rt_cargo: it takes the folder's lock (inside cel build-slot) and
# runs `cargo clean` - with the lock's descriptor still open - which is the
# reviewer's shim, the plane's code, whose rt_cargo then waited for that same
# lock forever, holding the box's build slot. A fake cargo that records what
# it ran, where the shim looks for rustup's (CARGO_HOME=$T, so $T/bin). -> T,
# TGT, BIN (the fake's folder), RAN
_rc_fake_cargo() {
  T="$(mktemp -d)" && T="$(cd "$T" && pwd -P)"
  TGT="$T/target" BIN="$T/bin" RAN="$T/ran"
  mkdir -p "$BIN" "$T/ws" "$TGT"
  : >"$T/ws/Cargo.toml"
  cat >"$BIN/cargo" <<EOF
#!/usr/bin/env bash
case "\$1" in
  locate-project) printf '%s/Cargo.toml\n' "\$PWD" ;;
  *) printf '%s\n' "\$*" >>'$RAN' ;;
esac
EOF
  chmod +x "$BIN/cargo"
}
# An rt_cargo as #393 shipped it: the folder's lock taken, no marker, the
# descriptor left open for cargo.
_rc_old_rt_cargo() { # <cargo args...>
  ( exec {fd}>>"$TGT/.cel-checkout.lock" && flock "$fd" || exit 1
    unset CEL_RT_CARGO_HELD
    cd "$T/ws" && cargo "$@" )
}
test_reviewer_cargo_under_an_old_rt_cargo_holding_the_lock_does_not_wait_for_it() {
  _rc_fake_cargo
  local rc=0
  ( export PATH="$CEL_ROOT/tools/reviewers/bin:$BIN:$PATH" CARGO_TARGET_DIR="$TGT" CARGO_HOME="$T"
    timeout 20 bash -c "$(declare -f _rc_old_rt_cargo); T='$T' TGT='$TGT'; _rc_old_rt_cargo clean --workspace" ) || rc=$?
  assert_eq "$rc" 0 || { echo "the shim under an old rt_cargo waited for its caller's lock (124: timed out)"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$RAN")" "clean --workspace" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# ... while a lock another process holds - another reviewer's build - is still
# waited for: the fence stays.
test_reviewer_cargo_still_waits_for_a_lock_another_build_holds() {
  _rc_fake_cargo
  local t0 rc=0
  flock "$TGT/.cel-checkout.lock" sleep 3 &
  sleep 0.5
  t0=$SECONDS
  ( cd "$T/ws" && PATH="$CEL_ROOT/tools/reviewers/bin:$BIN:$PATH" CARGO_TARGET_DIR="$TGT" CARGO_HOME="$T" timeout 20 cargo test ) || rc=$?
  wait
  assert_eq "$rc" 0 || { rm -rf "$T"; return 1; }
  [ $((SECONDS - t0)) -ge 2 ] || { echo "the shim did not wait for another build's lock"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$RAN")" "test" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE REAL CARGO IS RUSTUP'S, wherever the launch came from. A reviewer's
# launch PATH is its caller's (a Rex script, the steward's unit), which need
# not hold ~/.cargo/bin: the shim, having stepped past itself, found no cargo.
# A box whose only cargo is rustup's, in a HOME of its own and a PATH without
# it: a reviewer's `cel build-slot -- cargo test`, from a repo outside this
# one, reaches that cargo through the shim. -> T, FAKE (the cargo's log)
_rc_rustup_only_box() {
  T="$(mktemp -d)" && T="$(cd "$T" && pwd -P)"
  FAKE="$T/ran"
  mkdir -p "$T/home/.cargo/bin" "$T/repo"
  : >"$T/repo/Cargo.toml"
  cat >"$T/home/.cargo/bin/cargo" <<EOF
#!/usr/bin/env bash
case "\$1" in
  locate-project) printf '%s/Cargo.toml\n' "\$PWD" ;;
  *) printf '%s %s\n' "\$0" "\$*" >>'$FAKE' ;;
esac
EOF
  chmod +x "$T/home/.cargo/bin/cargo"
}
_rc_rustup_only() { # <command...> - as a reviewer on that box, its CARGO_HOME left to the launch (the passwd home's)
  ( unset CARGO_HOME
    export HOME="$T/home" PATH=/usr/bin:/bin
    _rc_as reviewer "$T/target" "$@" )
}
# As a reviewer whose launch names its own CARGO_HOME: the fixture's $T/home/.cargo (an explicit variable wins).
_rc_explicit_home() { # <command...>
  ( export CARGO_HOME="$T/home/.cargo" HOME="$T/home" PATH=/usr/bin:/bin
    _rc_as reviewer "$T/target" "$@" )
}
test_reviewer_cargo_reaches_rustups_cargo_in_the_build_slot() {
  _rc_rustup_only_box
  _rc_explicit_home /bin/bash -c "cd '$T/repo' && cel build-slot -- cargo test --locked" || { cat "$FAKE" 2>/dev/null; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$FAKE" 2>/dev/null)" "$T/home/.cargo/bin/cargo test --locked" || { rm -rf "$T"; return 1; }
  # rustup's folder is on the reviewer's PATH, after the shim's
  case ":$(_rc_explicit_home /bin/bash -c 'printf %s "$PATH"'):" in
    *":$CEL_ROOT/tools/reviewers/bin:"*":$T/home/.cargo/bin:"*) ;;
    *) echo "the reviewer's PATH does not hold rustup's folder after the shim's"; rm -rf "$T"; return 1 ;;
  esac
  # CARGO_HOME, when the launch has one, is where rustup put it
  mv "$T/home/.cargo" "$T/cargo-home"; : >"$FAKE"
  ( unset CARGO_HOME; export CARGO_HOME="$T/cargo-home" HOME="$T/home" PATH=/usr/bin:/bin
    _rc_as reviewer "$T/target" /bin/bash -c "cd '$T/repo' && cargo test" ) || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$FAKE")" "$T/cargo-home/bin/cargo test" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# No cargo at all: the shim says where it looked, and fails.
test_reviewer_cargo_without_any_cargo_says_so() {
  _rc_rustup_only_box
  rm -f "$T/home/.cargo/bin/cargo"
  local out rc=0
  out="$(_rc_explicit_home /bin/bash -c "cd '$T/repo' && cargo test" 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a reviewer without cargo succeeded"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no cargo for this reviewer" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "$T/home/.cargo/bin" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A scratch HOME with CARGO_HOME unset (no launch names one): the reviewer's shim reaches the cargo of the passwd home
# (getent, here a fixture's own home - never this box's real one), and its default toolchain runs, nothing downloaded.
test_reviewer_cargo_with_a_scratch_home_and_no_cargo_home_reaches_the_passwd_homes_cargo() {
  _rc_rustup_only_box
  local ph="$T/passwd-home" def="stable-x86_64-unknown-linux-gnu"
  mkdir -p "$T/fakebin" "$ph/.cargo/bin" "$ph/.rustup/toolchains/$def/bin"
  printf 'default_toolchain = "%s"\n' "$def" >"$ph/.rustup/settings.toml"
  printf '#!/bin/sh\n' >"$ph/.rustup/toolchains/$def/bin/rustc"
  printf '#!/bin/sh\n' >"$ph/.rustup/toolchains/$def/bin/cargo"
  cat >"$ph/.cargo/bin/cargo" <<EOF
#!/usr/bin/env bash
case "\$1" in
  locate-project) printf '%s/Cargo.toml\n' "\$PWD" ;;
  *) printf '%s %s\n' "\$0" "\$*" >>'$FAKE' ;;
esac
EOF
  chmod +x "$ph/.cargo/bin/cargo" "$ph/.rustup/toolchains/$def/bin/rustc" "$ph/.rustup/toolchains/$def/bin/cargo"
  cat >"$T/fakebin/getent" <<EOF
#!/bin/sh
[ "\$1" = passwd ] && printf 'fixture:x:%s:%s::%s:/bin/sh\n' "\$(id -u)" "\$(id -g)" '$ph'
EOF
  chmod +x "$T/fakebin/getent"
  ( unset CARGO_HOME RUSTUP_HOME RUSTUP_TOOLCHAIN
    export HOME="$T/home" PATH="$T/fakebin:/usr/bin:/bin"
    _rc_as reviewer "$T/target" /bin/bash -c "cd '$T/repo' && cargo test" ) || { cat "$FAKE" 2>/dev/null; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$FAKE" 2>/dev/null)" "$ph/.cargo/bin/cargo test" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Two PRs of one repo, each in its own reviewer's checkout: PR 2's (state
# start_time) made first, then PR 1's (state wip). -> T, TGT (their shared
# target folder)
_rc_prs() {
  T="$(mktemp -d)" TGT="$T/target-review-widget"
  cargo_ws_env || return 1
  local repo="$T/repo" pr1 pr2
  git init -q -b main "$repo" && git -C "$repo" config user.email t@example.com && git -C "$repo" config user.name tester
  cargo_ws_write "$repo/rust" start_time && git -C "$repo" add -A && git -C "$repo" commit -qm pr-2 || return 1
  pr2="$(git -C "$repo" rev-parse HEAD)"
  cargo_ws_write "$repo/rust" wip && git -C "$repo" commit -qam pr-1 || return 1
  pr1="$(git -C "$repo" rev-parse HEAD)"
  git clone -q "$repo" "$T/pr-2" && git -C "$T/pr-2" checkout -q --detach "$pr2" || return 1
  git clone -q "$repo" "$T/pr-1" && git -C "$T/pr-1" checkout -q --detach "$pr1"
}

# PR 1's reviewer builds its own cel-proc ("wip"); PR 2's plain `cargo build`
# must then build PR 2's code - not take PR 1's crates because PR 2's files
# are older than their compile. Outside a workspace the shim is plain cargo.
test_reviewer_cargo_never_builds_another_prs_crates() {
  _rc_prs || { rm -rf "$T"; return 1; }
  _rc_as reviewer "$TGT" /bin/bash -c "cd '$T/pr-1/rust' && CEL_BUILD_COMMIT=review cargo build --quiet" || { rm -rf "$T"; return 1; }
  assert_eq "$("$TGT/debug/cel")" "cel review wip" || { rm -rf "$T"; return 1; }
  _rc_as reviewer "$TGT" /bin/bash -c "cd '$T/pr-2/rust' && CEL_BUILD_COMMIT=review cargo build --quiet" || { rm -rf "$T"; return 1; }
  assert_eq "$("$TGT/debug/cel")" "cel review start_time" || { rm -rf "$T"; return 1; }
  assert_eq "$(_rc_as reviewer "$TGT" /bin/bash -c "cd '$T' && cargo --version")" "$(cd "$T" && cargo --version)" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A reviewer that runs the suite: tests/run.sh builds through rt_cargo, whose
# own `cargo` calls then find the reviewer's shim on PATH. The shim must not
# fence again (it would wait for the lock its caller holds); the build still
# gets this checkout's crates.
test_reviewer_cargo_inside_rt_cargo_is_the_real_cargo() {
  _rc_prs || { rm -rf "$T"; return 1; }
  _rc_as reviewer "$TGT" /bin/bash -c "cd '$T/pr-1/rust' && CEL_BUILD_COMMIT=review cargo build --quiet" || { rm -rf "$T"; return 1; }
  _rc_as reviewer "$TGT" timeout 60 /bin/bash -c ". '$CEL_ROOT/lib/rt.sh' && cd '$T/pr-2/rust' && CEL_BUILD_COMMIT=review rt_cargo build --quiet" \
    || { echo "rt_cargo under a reviewer's PATH failed or hung"; rm -rf "$T"; return 1; }
  assert_eq "$("$TGT/debug/cel")" "cel review start_time" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The one build-slot command a reviewer's guard lets through (lib/guard.sh
# _guard_reviewer_slots), `cel build-slot -- cargo ...`, runs that same
# cargo: the slot finds the shim on the reviewer's PATH.
test_reviewer_cargo_in_the_build_slot_is_the_shim() {
  _rc_prs || { rm -rf "$T"; return 1; }
  _rc_as reviewer "$TGT" /bin/bash -c "cd '$T/pr-1/rust' && CEL_BUILD_COMMIT=review cel build-slot -- cargo build --quiet" || { rm -rf "$T"; return 1; }
  assert_eq "$("$TGT/debug/cel")" "cel review wip" || { rm -rf "$T"; return 1; }
  _rc_as reviewer "$TGT" /bin/bash -c "cd '$T/pr-2/rust' && CEL_BUILD_COMMIT=review cel build-slot -- cargo build --quiet" || { rm -rf "$T"; return 1; }
  assert_eq "$("$TGT/debug/cel")" "cel review start_time" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
