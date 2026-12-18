# shellcheck shell=bash
# THE SUITE NEVER REACHES A LIVE AGENT HOST. A run-cmd.test.sh fixture once let
# a team-member launch fall through to the box's own `rex`: eight real agents
# opened on the live Rex server with their cwd in the run's directory. These
# tests leave the fake off on purpose and stand a "real" binary - a stand-in
# that only records it ran - where the box's would be: the fence must refuse,
# say so, and run none of it.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rex.sh"
source "$CEL_ROOT/lib/run.sh"

# $T/real-bin holds the stand-ins for the box's binaries, outside the fence;
# the fence is $T/fence, so a refusal is recorded there and not in this run's
# own .fence-hits (which would fail this test).
_fence_setup() {
  T="$(mktemp -d)"; T="$(cd "$T" && pwd -P)"
  mkdir -p "$T/real-bin" "$T/fence"
  local b
  for b in rex herdr claude pi sudo; do
    printf '#!/bin/sh\nprintf "%%s %%s\\n" %s "$*" >> %s/real-ran\n' "$b" "$T" > "$T/real-bin/$b"
    chmod +x "$T/real-bin/$b"
  done
  export CEL_SUITE_FENCE="$T/fence"
  PATH="$T/real-bin:$PATH"
}

test_fence_refuses_a_real_rex_and_runs_none_of_it() {
  _fence_setup
  local out rc=0
  out="$(_rex_cli new widget-login-builder --cwd "$T" 2>&1)" || rc=$?
  assert_eq "$rc" 97
  assert_contains "$out" "cel test fence: refused to run rex ($T/real-bin/rex)"
  [ ! -e "$T/real-ran" ] || { echo "the real rex ran: $(cat "$T/real-ran")"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/fence/.fence-hits")" "rex"$'\t'"$T/real-bin/rex"
  # CEL_REX_BIN is no way around it
  rc=0; out="$(CEL_REX_BIN="$T/real-bin/rex" _rex_cli ls 2>&1)" || rc=$?
  assert_eq "$rc" 97
  [ ! -e "$T/real-ran" ] || { echo "the real rex ran: $(cat "$T/real-ran")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_fence_refuses_a_real_herdr_and_an_agent_start_through_it() {
  _fence_setup
  local out rc=0
  # common.sh's herdr is the fence's, while nothing fakes herdr
  out="$(herdr agent list 2>&1)" || rc=$?
  assert_eq "$rc" 97
  assert_contains "$out" "cel test fence: refused to run herdr ($T/real-bin/herdr)"
  rc=0; out="$( (_run_agent_start w1:p1 widget-login-qa claude) 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "cel test fence: refused to run herdr ($T/real-bin/herdr)"
  rc=0; out="$( (_RUN_HERDR="$T/real-bin/herdr" _run_agent_start w1:p1 widget-orch claude) 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "cel agent start: refused to start widget-orch"
  [ ! -e "$T/real-ran" ] || { echo "a real program ran: $(cat "$T/real-ran")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A link is judged where it leads: a test's bin/ that links the box's rex (a
# PATH mirror, say) is the box's rex.
test_fence_follows_a_link_to_the_real_binary() {
  _fence_setup
  mkdir -p "$T/fence/bin"; ln -s "$T/real-bin/rex" "$T/fence/bin/rex"
  local rc=0
  (PATH="$T/fence/bin:$PATH"; _rex_cli ls) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 97
  [ ! -e "$T/real-ran" ] || { echo "the linked real rex ran"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A fake runs: a file under the fence, a shell function.
test_fence_lets_a_fake_run() {
  _fence_setup
  mkdir -p "$T/fence/bin"
  printf '#!/bin/sh\necho fake-rex "$@"\n' > "$T/fence/bin/rex"; chmod +x "$T/fence/bin/rex"
  assert_eq "$(PATH="$T/fence/bin:$PATH" _rex_cli ls)" "fake-rex ls"
  cel_suite_fence "$CEL_ROOT/tests/lib/fake-rex" || { echo "tests/lib/fake-rex was refused"; rm -rf "$T"; return 1; }
  herdr() { echo fake-herdr "$@"; }
  assert_eq "$(herdr agent list)" "fake-herdr agent list"
  [ ! -e "$T/fence/.fence-hits" ] || { echo "a fake was refused: $(cat "$T/fence/.fence-hits")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Outside the suite the fence is off: no CEL_SUITE_FENCE, nothing refused.
test_fence_is_off_without_the_suite() {
  _fence_setup
  unset CEL_SUITE_FENCE
  _rex_cli ls >/dev/null 2>&1
  assert_eq "$(cat "$T/real-ran")" "rex ls"
  rm -rf "$T"
}

# --- the runner ----------------------------------------------------------
# A miniature suite (this checkout's runner and libraries): its tests reach
# for rex, herdr and claude with no fake, and a "real" one first on PATH. Its
# caller lives in Rex (CEL_SESSION_BACKEND=rex, REX_SERVER) and has a live
# runtime directory and bus, none of which may reach a test.
_mini_suite() { # <probe file body> [interpreter, default bash] -> $T/out, $T/rc
  T="$(mktemp -d)"; T="$(cd "$T" && pwd -P)"
  mkdir -p "$T/suite/tests/lib" "$T/real-bin"
  cp "$CEL_ROOT/tests/run.sh" "$T/suite/tests/run.sh"
  cp "$CEL_ROOT/tests/lib/assert.sh" "$T/suite/tests/lib/assert.sh"
  cp "$CEL_ROOT/tests/lib/suite-only.sh" "$T/suite/tests/lib/suite-only.sh"
  cp -r "$CEL_ROOT/lib" "$T/suite/lib"
  cp -r "$CEL_ROOT/bin" "$T/suite/bin"
  local b
  for b in rex herdr claude pi sudo; do
    printf '#!/bin/sh\nprintf "%%s %%s\\n" %s "$*" >> %s/real-ran\n' "$b" "$T" > "$T/real-bin/$b"
    chmod +x "$T/real-bin/$b"
  done
  printf '%s\n' "$1" > "$T/suite/tests/probe.test.sh"
  local rc=0
  PATH="$T/real-bin:$PATH" REAL_T="$T" XDG_RUNTIME_DIR="$T/live-run" DBUS_SESSION_BUS_ADDRESS="unix:path=$T/live-bus" \
    CEL_SESSION_BACKEND=rex REX_SERVER="$T/live-run/rex/server.sock" \
    "${2:-bash}" "$T/suite/tests/run.sh" --no-lock > "$T/out" 2>&1 || rc=$?
  printf '%s' "$rc" > "$T/rc"
}

test_runner_fails_a_test_that_reaches_a_real_program_and_runs_none_of_it() {
  _mini_suite 'test_a_bare_rex() { rex new widget-login-builder --cwd "$PWD" || true; }
test_b_herdr_through_the_libraries() { source "$CEL_ROOT/lib/common.sh"; herdr agent list || true; }
test_c_a_runtime_is_as_absent_as_on_ci() {
  local out rc=0; out="$(claude --version 2>&1)" || rc=$?
  [ "$rc" = 127 ] || { echo "claude answered $rc: $out"; return 1; }
  case "$out" in *"claude is not run under the test suite"*) ;; *) echo "no refusal said: $out"; return 1 ;; esac
}
test_d_no_live_socket() {
  case "$XDG_RUNTIME_DIR" in "$CEL_SUITE_FENCE"/*) ;; *) echo "XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR"; return 1 ;; esac
  [ -z "${DBUS_SESSION_BUS_ADDRESS+x}" ] || { echo "DBUS_SESSION_BUS_ADDRESS leaked"; return 1; }
  [ ! -e "$XDG_CONFIG_HOME/herdr/herdr.sock" ] || { echo "herdr socket linked"; return 1; }
  [ -z "${CEL_SESSION_BACKEND+x}${REX_SERVER+x}" ] || { echo "the caller reached a test: ${CEL_SESSION_BACKEND:-} ${REX_SERVER:-}"; return 1; }
}'
  local out; out="$(sed 's/\x1b\[[0-9;]*m//g' "$T/out")"
  assert_eq "$(cat "$T/rc")" 1 || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  [ ! -e "$T/real-ran" ] || { echo "a real program ran: $(cat "$T/real-ran")"; rm -rf "$T"; return 1; }
  assert_contains "$out" "FAIL test_a_bare_rex"
  assert_contains "$out" "FAIL test_b_herdr_through_the_libraries"
  assert_contains "$out" "ok   test_c_a_runtime_is_as_absent_as_on_ci"
  assert_contains "$out" "ok   test_d_no_live_socket"
  assert_contains "$out" "cel test fence: refused rex new widget-login-builder"
  assert_contains "$out" "FENCE the suite refused 2 call(s)"
  rm -rf "$T"
}

# What a test started in a session of its own (setsid: the dashboard's
# server) is gone when that test ends - not at the end of the run, and
# wherever its cwd is.
test_runner_kills_what_a_test_left_running_when_the_test_ends() {
  _mini_suite 'test_a_leaves_a_server() { ( cd / && exec setsid sleep 300 >/dev/null 2>&1 < /dev/null ) & echo $! > "$REAL_T/pid"; sleep 0.2; }
test_b_finds_it_gone() {
  local pid; pid="$(cat "$REAL_T/pid")"
  ! kill -0 "$pid" 2>/dev/null || { echo "pid $pid outlived its test"; return 1; }
}'
  local out; out="$(sed 's/\x1b\[[0-9;]*m//g' "$T/out")"
  assert_eq "$(cat "$T/rc")" 0 || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "2 passed, 0 failed"
  rm -rf "$T"
}

# ONLY ITS OWN. Two suites run at once (a --no-lock run beside a gate, or a
# gate a test starts), and their tests carry the same file and test numbers:
# the end of one suite's test kills what that test left, never what the
# other suite's test is still using.
test_runner_kills_only_its_own_strays_beside_a_concurrent_suite() {
  local T s bpid i rc=0; T="$(mktemp -d)"; T="$(cd "$T" && pwd -P)"
  for s in a b; do
    mkdir -p "$T/$s/tests/lib"
    cp "$CEL_ROOT/tests/run.sh" "$T/$s/tests/run.sh"
    cp "$CEL_ROOT/tests/lib/assert.sh" "$T/$s/tests/lib/assert.sh"
    cp "$CEL_ROOT/tests/lib/suite-only.sh" "$T/$s/tests/lib/suite-only.sh"
    cp -r "$CEL_ROOT/lib" "$T/$s/lib"
  done
  cat > "$T/a/tests/probe.test.sh" <<'EOF'
test_a_leaves_one() { ( exec setsid sleep 29931 >/dev/null 2>&1 < /dev/null ) & echo $! > "$REAL_T/a.pid"; }
EOF
  cat > "$T/b/tests/probe.test.sh" <<'EOF'
test_b_keeps_its_own() {
  ( exec setsid sleep 300 >/dev/null 2>&1 < /dev/null ) & echo $! > "$REAL_T/b.pid"
  local i; for i in $(seq 600); do [ -e "$REAL_T/a.done" ] && break; sleep 0.1; done
  [ -e "$REAL_T/a.done" ] || { echo "the other suite never finished"; return 1; }
  kill -0 "$(cat "$REAL_T/b.pid")" || { echo "the other suite killed this test's process"; return 1; }
  kill "$(cat "$REAL_T/b.pid")"
}
EOF
  REAL_T="$T" bash "$T/b/tests/run.sh" --no-lock > "$T/b.out" 2>&1 & bpid=$!
  for i in $(seq 300); do [ -s "$T/b.pid" ] && break; sleep 0.1; done
  REAL_T="$T" bash "$T/a/tests/run.sh" --no-lock > "$T/a.out" 2>&1 || true
  : > "$T/a.done"
  wait "$bpid" || rc=$?
  assert_eq "$rc" 0 || { sed 's/\x1b\[[0-9;]*m//g' "$T/b.out"; rm -rf "$T"; return 1; }
  assert_contains "$(sed 's/\x1b\[[0-9;]*m//g' "$T/b.out")" "1 passed, 0 failed"
  # a's pid is a number in a's own pid namespace: its leftover is found by its odd argument
  ! pgrep -f "sleep 29931" >/dev/null || { echo "suite a left its own process"; pkill -f "sleep 29931"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# NOT BASH, STILL BASH. Started by another interpreter (here sh), the runner
# starts itself again in a real bash: a failing test still fails, the
# caller's environment is still dropped, and the tests stand beneath a bash
# runner that cel_under_suite can see.
test_runner_started_by_sh_reexecs_in_bash_and_fails_a_failing_test() {
  _mini_suite 'test_a_fails() { return 1; }
test_b_under_a_real_bash_runner() {
  source "$CEL_ROOT/lib/common.sh"
  cel_under_suite || { echo "no bash runner above this test"; return 1; }
  [ -z "${CEL_SESSION_BACKEND+x}${REX_SERVER+x}" ] || { echo "the caller reached a test"; return 1; }
}' sh
  local out; out="$(sed 's/\x1b\[[0-9;]*m//g' "$T/out")"
  assert_eq "$(cat "$T/rc")" 1 || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "FAIL test_a_fails"
  assert_contains "$out" "ok   test_b_under_a_real_bash_runner"
  assert_contains "$out" "1 passed, 1 failed"
  rm -rf "$T"
}

# Sourced, the runner would change and exit the shell that sourced it (and
# its re-exec would replace that shell): it refuses and runs nothing.
test_runner_refuses_to_be_sourced() {
  _mini_suite 'test_a_ran() { : > "$REAL_T/ran"; }'
  rm -f "$T/ran"
  local out rc=0
  out="$(cd "$T" && bash -c 'source suite/tests/run.sh --no-lock; echo "the sourcing shell went on"' 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "tests/run.sh: run the suite, never source it"
  assert_contains "$out" "the sourcing shell went on"
  [ ! -e "$T/ran" ] || { echo "a sourced runner ran a test"; rm -rf "$T"; return 1; }
  rc=0; out="$(cd "$T" && sh -c '. suite/tests/run.sh' 2>&1)" || rc=$?
  assert_eq "$rc" 2
  assert_contains "$out" "never source it"
  [ ! -e "$T/ran" ] || { echo "a runner sourced by sh ran a test"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- sudo ------------------------------------------------------------------
# Tests of the old `cel watchdog install|uninstall`, run against a copy of
# that code, reached a box's passwordless sudo and removed its live system
# units. Under the suite, sudo is fenced like rex: the libraries' `sudo` and a
# bare one both refuse, record the call and run none of it.
test_fence_refuses_a_real_sudo_and_runs_none_of_it() {
  _fence_setup
  local out rc=0
  # common.sh's sudo is the fence's, while nothing fakes sudo
  out="$(sudo -n true 2>&1)" || rc=$?
  assert_eq "$rc" 97
  assert_contains "$out" "cel test fence: refused to run sudo ($T/real-bin/sudo)"
  assert_contains "$(cat "$T/fence/.fence-hits")" "sudo"$'\t'"$T/real-bin/sudo"
  [ ! -e "$T/real-ran" ] || { echo "the real sudo ran: $(cat "$T/real-ran")"; rm -rf "$T"; return 1; }
  # a fake under the fence runs
  mkdir -p "$T/fence/bin"
  printf '#!/bin/sh\necho fake-sudo "$@"\n' > "$T/fence/bin/sudo"; chmod +x "$T/fence/bin/sudo"
  assert_eq "$(PATH="$T/fence/bin:$PATH"; sudo -n true)" "fake-sudo -n true"
  rm -rf "$T"
}

# The incident, end to end: a mini suite whose tests run `cel watchdog
# install|uninstall` on the bash path with no fake sudo, and sudo bare and
# through the libraries, with a "real" sudo first on the caller's PATH. The
# watchdog commands refuse (they are root's, and never call sudo); every sudo
# call is refused by the fence and fails its test; the real one never runs.
test_runner_fences_sudo_from_cel_watchdog_install() {
  [ "$(id -u)" != 0 ] || return 0
  _mini_suite 'test_a_watchdog_install() { "$CEL_ROOT/bin/cel" watchdog install; }
test_b_watchdog_uninstall() { "$CEL_ROOT/bin/cel" watchdog uninstall; }
test_c_a_bare_sudo() { sudo -n true || true; }
test_d_sudo_through_the_libraries() { source "$CEL_ROOT/lib/common.sh"; sudo -n true || true; }'
  local out; out="$(sed 's/\x1b\[[0-9;]*m//g' "$T/out")"
  assert_eq "$(cat "$T/rc")" 1 || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  [ ! -e "$T/real-ran" ] || { echo "a real program ran: $(cat "$T/real-ran")"; rm -rf "$T"; return 1; }
  assert_contains "$out" "FAIL test_a_watchdog_install"
  assert_contains "$out" "cel steward guard install runs as root"
  assert_contains "$out" "FAIL test_b_watchdog_uninstall"
  assert_contains "$out" "cel steward guard uninstall runs as root"
  assert_contains "$out" "FAIL test_c_a_bare_sudo"
  assert_contains "$out" "FAIL test_d_sudo_through_the_libraries"
  assert_contains "$out" "cel test fence: refused sudo -n true"
  assert_contains "$out" "FENCE the suite refused 2 call(s)"
  rm -rf "$T"
}

# THE PANE PROBES AND THE LAUNCH'S TYPING REACH HERDR ONLY THROUGH THE FENCE.
# agent start checks its herdr with cel_suite_fence, but the pane probes that come
# before it, and the send-text that marks a launch, call the seam (_RUN_HERDR)
# bare: a test that pointed the seam at the box's herdr probed and typed into the
# box's real panes. Each probe below runs inside a suite, under the environment a
# live Rex and a bus would leave (_mini_suite), with a "real" herdr and rex where
# the box's are; none of them may run for a test.
test_a2_a_suite_test_cannot_reach_the_real_herdr_or_rex() {
  _mini_suite 'test_a_pane_probe_asks_the_real_herdr() {
  source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/run.sh"
  _RUN_HERDR="$REAL_T/real-bin/herdr" _run_pane_probe w1:p1 >/dev/null || true
}
test_b_a_launch_types_through_the_real_herdr() {
  source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/run.sh"
  _run_pane_await_shell() { :; }
  _RUN_HERDR="$REAL_T/real-bin/herdr" _run_mark_launch w1:p1 "export WIDGET_NAME=alpha " || true
}
test_c_rex_through_the_libraries_is_refused() {
  source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/rex.sh"
  CEL_REX_BIN="$REAL_T/real-bin/rex" _rex_cli ls >/dev/null || true
}'
  local out; out="$(sed 's/\x1b\[[0-9;]*m//g' "$T/out")"
  [ ! -e "$T/real-ran" ] || { echo "a real program ran for a test: $(cat "$T/real-ran")"; rm -rf "$T"; return 1; }
  # the pane probe discards a herdr call's stderr (its errors are noise), so the fence's
  # message does not reach the test: the refusal is in the run's record, by test and path
  assert_contains "$out" "test_a_pane_probe_asks_the_real_herdr"$'\t'"$T/real-bin/herdr"
  assert_contains "$out" "cel test fence: refused to run $T/real-bin/rex"
  assert_contains "$out" "FAIL test_a_pane_probe_asks_the_real_herdr"
  assert_contains "$out" "FAIL test_b_a_launch_types_through_the_real_herdr"
  assert_contains "$out" "FAIL test_c_rex_through_the_libraries_is_refused"
  rm -rf "$T"
}
