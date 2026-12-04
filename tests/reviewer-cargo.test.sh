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
