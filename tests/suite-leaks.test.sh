# shellcheck shell=bash
# THE RUN READS THE REAL AGENT HOSTS BACK. Once a run is over, the runner reads the
# box's Rex and herdr, and the agent runtimes' processes (/proc), for anything a
# suite left in its folders (cel-tests.*): a session or agent whose label or record
# names one, and an omp, claude, pi, opencode, codex or agy whose working folder is
# one. Each is named and fails the run. The reads are read only and take seconds.
#
# These tests stand a fake rex and a fake herdr where the box's are (first on the
# caller's PATH, which is where the runner resolves them), so nothing real is read.

# A mini suite (this checkout's runner, one probe) run with the caller's PATH and
# environment: the fakes in it are what the runner's check reads.
_leak_mini() { # <probe body> -> $M/out (its report), $M/rc (its status)
  M="$(mktemp -d "$TMPDIR/leak.XXXXXX")"; M="$(cd "$M" && pwd -P)"
  mkdir -p "$M/suite/tests/lib"
  cp "$CEL_ROOT/tests/run.sh" "$M/suite/tests/run.sh"
  cp "$CEL_ROOT/tests/lib/assert.sh" "$M/suite/tests/lib/assert.sh"
  cp "$CEL_ROOT/tests/lib/suite-only.sh" "$M/suite/tests/lib/suite-only.sh"
  cp -r "$CEL_ROOT/lib" "$M/suite/lib"
  printf '%s\n' "$1" > "$M/suite/tests/probe.test.sh"
  local rc=0
  /bin/bash "$M/suite/tests/run.sh" --no-lock > "$M/out" 2>&1 || rc=$?
  printf '%s' "$rc" > "$M/rc"
}

# The fakes first on PATH, with their state under <dir>.
_leak_hosts() { # <dir>
  mkdir -p "$1/host-bin"
  ln -s "$CEL_ROOT/tests/lib/fake-rex" "$1/host-bin/rex"
  ln -s "$CEL_ROOT/tests/lib/fake-herdr" "$1/host-bin/herdr"
  export PATH="$1/host-bin:$PATH" FAKE_REX_DIR="$1/fake-rex" PF_DIR="$1/pf" PF_NOLOG=1
}

# A run that left nothing on the real hosts passes, and reports nothing.
test_a3b_a_clean_run_passes_the_check() {
  local F
  F="$(mkdir -p "$TMPDIR/leak-clean" && cd "$TMPDIR/leak-clean" && pwd -P)"
  _leak_hosts "$F"
  _leak_mini 'test_probe() { :; }'
  local out; out="$(sed 's/\x1b\[[0-9;]*m//g' "$M/out")"
  assert_eq "$(cat "$M/rc")" 0 || { printf '%s\n' "$out"; return 1; }
  case "$out" in *LEAK*) printf '%s\n' "$out"; echo "a clean run was reported"; return 1 ;; esac
}

# A run that left a rex session named for its folder, and a runtime's process in
# that folder, is named by both and fails, and its own test still passed. The probe
# leaves them in its own run's folder ($TMPDIR inside the mini suite), the runtime
# started as a real leak would escape the per-test kill: its own session (setsid)
# and none of the run's environment (env -i).
test_a3_a_run_names_a_leaked_rex_session_and_runtime_and_fails() {
  local H
  H="$(mkdir -p "$TMPDIR/leak-hosts" && cd "$TMPDIR/leak-hosts" && pwd -P)"
  _leak_hosts "$H"
  # a runtime's process: a script named as the runtime is (a copy of coreutils'
  # sleep answers to its own name), which keeps the name pi while it sleeps. The
  # probe names the fake rex by its path: inside the mini suite a bare rex is the
  # fence's, and this checkout's fake is not the mini suite's own.
  _leak_mini "test_probe() {
    local F; F=\"\$(mkdir -p \"\$TMPDIR/widget\" && cd \"\$TMPDIR/widget\" && pwd -P)\"
    '$CEL_ROOT/tests/lib/fake-rex' new \"\$F\" --cwd \"\$F\" --json -- sleep 300 >/dev/null
    printf '#!/bin/sh\nsleep 300\n' > \"\$F/pi\"; chmod +x \"\$F/pi\"
    ( cd \"\$F\" && exec env -i PATH=/usr/bin:/bin setsid ./pi ) </dev/null >/dev/null 2>&1 &
    sleep 0.3
  }"
  local out; out="$(sed 's/\x1b\[[0-9;]*m//g' "$M/out")"
  [ "$(cat "$M/rc")" != 0 ] || { printf '%s\n' "$out"; echo "a run that left a session and a runtime passed"; return 1; }
  assert_contains "$out" "LEAK" || return 1
  assert_contains "$out" "/widget\" is registered in the box's Rex, named for this run's folder" || return 1
  # The mini run stands inside this test's fence and reuses it (a fence cannot be made inside one on
  # this box, and the run says so): its test's processes live as long as this test does, so the
  # runtime the test left behind is named, as the session is.
  assert_contains "$out" "this run stands inside the fence of the test that started it" || return 1
  assert_contains "$out" "(pi) runs in this run's folder: " || return 1
  assert_contains "$out" "ok   test_probe"
}

# Another run's leftovers are that run's to report: a session and a runtime in a
# sibling suite folder (a neighbour's nested runner, a crashed run) do not fail a
# clean run beside them.
test_a3c_a_clean_run_is_not_failed_for_another_runs_leftovers() {
  local H D
  H="$(mkdir -p "$TMPDIR/leak-decoy-hosts" && cd "$TMPDIR/leak-decoy-hosts" && pwd -P)"
  D="$(mkdir -p "$TMPDIR/cel-tests.decoy/widget" && cd "$TMPDIR/cel-tests.decoy/widget" && pwd -P)"
  _leak_hosts "$H"
  rex new "$D" --cwd "$D" --json -- sleep 300 >/dev/null
  printf '#!/bin/sh\necho $$ > "%s/pid"\nsleep 300\n' "$D" > "$D/pi"; chmod +x "$D/pi"
  ( cd "$D" && exec ./pi ) </dev/null >/dev/null 2>&1 &
  local i=0; while [ ! -s "$D/pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  _leak_mini 'test_probe() { :; }'
  kill "$(cat "$D/pid")" 2>/dev/null || true
  local out; out="$(sed 's/\x1b\[[0-9;]*m//g' "$M/out")"
  assert_eq "$(cat "$M/rc")" 0 || { printf '%s\n' "$out"; return 1; }
  case "$out" in *LEAK*) printf '%s\n' "$out"; echo "a clean run was failed for another run's leftovers"; return 1 ;; esac
}

# A RUNTIME A TEST LEAVES DIES WITH THAT TEST'S PID NAMESPACE. The first test starts a process that writes a marker a
# second later, in its own session (outside the runner's process group, so only the namespace can end it), and returns.
# The second test, run after it, waits past that second and checks the marker is not there: the first test's namespace
# ended with the first test. Without a pid namespace per test the process writes the marker and the second test fails.
test_a3d_a_process_a_test_leaves_is_killed_with_its_pid_namespace() {
  setsid bash -c 'sleep 1; : > "$1"' _ "$TMPDIR/leak-pidns-marker" </dev/null >/dev/null 2>&1 &
}
test_a3e_a_later_test_finds_no_process_an_earlier_one_left() {
  sleep 3
  [ ! -e "$TMPDIR/leak-pidns-marker" ] || { echo "a process the earlier test left wrote its marker: no pid namespace ended it"; return 1; }
}
