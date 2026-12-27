# shellcheck shell=bash
# THE TEST HELPERS RUN ONLY UNDER THE SUITE. A helper in tests/lib/ that is
# sourced outside tests/run.sh refuses, names the runner and defines nothing: a
# builder's probe that sourced them by hand once launched three real product
# sessions in the box's Rex (2026-12-12). Under the suite they load as before.
# A helper run as a script is its own tool (CI's build steps, a by-hand sample),
# and is not tested here.
#
# run_outside_suite starts a command detached from the runner, so the helpers are
# sourced by a process the suite does not own: the case that must refuse.
source "$CEL_ROOT/tests/lib/outside-suite.sh"

# probe.sh <repo root> <scratch dir>: sources each helper in a bash of its own and
# reports its status and how many of the functions its own file defines exist.
_helpers_probe() {
  cat <<'PROBE'
cd "$1" || exit 2
for f in tests/lib/*.sh; do
  name="${f##*/}"
  fns="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*\(\)' "$f" | tr -d '()')"
  res="$( . "$f" 2>"$2/$name.err"; rc=$?; d=0
          for fn in $fns; do declare -F "$fn" >/dev/null 2>&1 && d=$((d + 1)); done
          printf '%s rc=%s defined=%s\n' "$name" "$rc" "$d" )"
  printf '%s\n' "$res"
done
PROBE
}

# Every helper, sourced outside the suite: status 2, the refusal names the runner,
# and none of the functions its file defines was defined.
test_a1_each_helper_refuses_when_sourced_outside_the_runner() {
  local T n out
  T="$(mktemp -d "$TMPDIR/helpers.XXXXXX")"
  _helpers_probe > "$T/probe.sh"
  run_outside_suite "$T/out" /bin/bash "$T/probe.sh" "$CEL_ROOT" "$T" || { rm -rf "$T"; return 1; }
  n="$(ls "$CEL_ROOT"/tests/lib/*.sh | wc -l)"
  out="$(cat "$T/out")"
  if [ "$(grep -c ' rc=2 defined=0$' <<<"$out")" -ne "$n" ]; then
    printf 'not every helper refused (want %s):\n%s\n' "$n" "$out"; rm -rf "$T"; return 1
  fi
  local missing
  missing="$(grep -L '/bin/bash tests/run.sh' "$T"/*.err || true)"
  if [ -n "$missing" ]; then
    printf 'a refusal does not name the runner:\n%s\n' "$missing"; rm -rf "$T"; return 1
  fi
  rm -rf "$T"
}

# git prints its usage only inside a repo: asked from a folder that is none, the question gets the answer it gets in the checkout.
test_a1c_whether_git_writes_relative_worktrees_does_not_hang_on_the_folder() {
  source "$CEL_ROOT/tests/lib/needs.sh"
  local here=0 there=0
  (cd "$CEL_ROOT" && needs_git_relative_worktrees) > /dev/null || here=$?
  (cd / && needs_git_relative_worktrees) > /dev/null || there=$?
  assert_eq "$there" "$here"
}

# A test that passes for want of a program says so (tests/lib/needs.sh): `|| return 0` alone reads as a test that ran.
test_a1d_no_test_steps_aside_without_a_word() {
  local silent
  silent="$(grep -nE '(^|[ {(!])(command -v|have|type|docker info) [^|;]*\|\| *return 0' "$CEL_ROOT"/tests/*.test.sh || true)"
  [ -z "$silent" ] || { printf 'these return 0 and say nothing of why:\n%s\n' "$silent"; return 1; }
}

# Under the suite a helper sourced by a test loads, as it always did.
test_a1b_a_helper_sourced_under_the_suite_still_loads() {
  source "$CEL_ROOT/tests/lib/assert.sh"
  source "$CEL_ROOT/tests/lib/outside-suite.sh"
  assert_eq "$(type -t assert_eq)" function
  assert_eq "$(type -t run_outside_suite)" function
}
