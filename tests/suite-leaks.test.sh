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
# that folder, is named by both and fails, and its own test still passed.
test_a3_a_run_names_a_leaked_rex_session_and_runtime_and_fails() {
  local F
  F="$(mkdir -p "$TMPDIR/leak-fixture/repos/widget" && cd "$TMPDIR/leak-fixture" && pwd -P)"
  _leak_hosts "$F"
  # the session a leaked test leaves in rex, its label naming the folder it runs in
  rex new "$F/repos/widget" --cwd "$F/repos/widget" --json -- sleep 300 >/dev/null
  # a runtime's process in that folder: a script named as the runtime is. A copy of
  # coreutils' sleep does not run under another name (it answers to its own), so the
  # script sleeps; it keeps the name pi while it runs
  printf '#!/bin/sh\nsleep 300\necho done\n' > "$F/repos/widget/pi"; chmod +x "$F/repos/widget/pi"
  ( cd "$F/repos/widget" && exec ./pi 300 ) </dev/null >/dev/null 2>&1 &
  local pid=$!
  sleep 0.3
  _leak_mini 'test_probe() { :; }'
  kill "$pid" 2>/dev/null || true
  local out; out="$(sed 's/\x1b\[[0-9;]*m//g' "$M/out")"
  [ "$(cat "$M/rc")" != 0 ] || { printf '%s\n' "$out"; echo "a run that left a session and a runtime passed"; return 1; }
  assert_contains "$out" "LEAK"
  assert_contains "$out" "rex session \"$F/repos/widget\""
  assert_contains "$out" "(pi) runs in a suite folder: $F/repos/widget"
  assert_contains "$out" "ok   test_probe"
}
