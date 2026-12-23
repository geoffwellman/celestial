# shellcheck shell=bash
# ONE SUITE AT A TIME ON THIS BOX. On 2026-09-18 six copies of tests/run.sh ran
# at once - four workers rebasing after a merge, one fixing a review finding,
# one finishing a build. Each suite forks yq, node and bun several hundred
# times; on six cores the load reached 190, swap filled, and every suite
# crawled past its timeout, so the workers were about to retry and make it
# worse. The worker cap bounds how many workers exist, not how many gates run.
# These tests prove the runner queues instead.
source "$CEL_ROOT/lib/common.sh"

# A miniature suite of its own: run.sh derives CEL_ROOT from its own path, so a
# copy under a fixture directory runs only the fixture's test files. Two
# seconds of sleep is the whole suite, which is what makes "did they overlap"
# a question a wall clock can answer.
_suite_fixture() {
  T="$(mktemp -d)"
  mkdir -p "$T/tests/lib" "$T/lib"
  cp "$CEL_ROOT/tests/run.sh" "$T/tests/run.sh"
  cp "$CEL_ROOT/tests/lib/assert.sh" "$T/tests/lib/assert.sh"
  cp "$CEL_ROOT/tests/lib/suite-only.sh" "$T/tests/lib/suite-only.sh"
  # the runner asks the kernel who holds the lock through lib/common.sh
  cp "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/renames.sh" "$CEL_ROOT/lib/rustenv.sh" "$T/lib/"
  printf 'test_slow_thing() { sleep 2; }\n' > "$T/tests/slow.test.sh"
  export CEL_SUITE_LOCK="$T/suite.lock"
  # The suite that runs THIS test is itself holding a lock and says so in the
  # environment. Here that inheritance is exactly what is being tested, so the
  # fixture runner starts as an outermost run would.
  unset CEL_SUITE_LOCK_HELD
}

# Block until somebody holds the fixture lock, so a test never races the
# runner's own startup and calls a slow boot "did not take the lock".
_await_held() { # <path> [tries]
  local i=0 max="${2:-100}"
  while [ "$i" -lt "$max" ]; do
    flock -n "$1" -c true >/dev/null 2>&1 || return 0
    sleep 0.1; i=$((i + 1))
  done
  return 1
}
_await_free() { # <path> [tries]
  local i=0 max="${2:-100}"
  while [ "$i" -lt "$max" ]; do
    if flock -n "$1" -c true >/dev/null 2>&1; then return 0; fi
    sleep 0.1; i=$((i + 1))
  done
  return 1
}

# The whole point: two suites started together take about as long as running
# them one after the other, because that is exactly what happens. The second
# one says so rather than appearing hung.
test_a_second_suite_waits_for_the_first_and_says_so() {
  _suite_fixture
  local start; start="$(date +%s)"
  bash "$T/tests/run.sh" > "$T/out1" 2>&1 &
  local p1=$!
  _await_held "$CEL_SUITE_LOCK" || { echo "the first suite never took the lock"; rm -rf "$T"; return 1; }
  bash "$T/tests/run.sh" > "$T/out2" 2>&1 &
  local p2=$!
  wait "$p1"; wait "$p2"
  local elapsed=$(( $(date +%s) - start ))

  local second; second="$(cat "$T/out2")"
  assert_contains "$second" "waiting for the suite lock (held by pid"
  assert_contains "$second" "suite lock acquired after"
  assert_contains "$second" "1 passed, 0 failed"
  assert_contains "$(cat "$T/out1")" "1 passed, 0 failed"
  # sum, not max: two two-second suites cannot both be done in two seconds
  if [ "$elapsed" -lt 4 ]; then
    printf 'the two suites overlapped: %ss for two 2s suites\n' "$elapsed"; rm -rf "$T"; return 1
  fi
  rm -rf "$T"
}

# A lone run is not told anything about a lock nobody else wants.
test_a_lone_suite_says_nothing_about_the_lock() {
  _suite_fixture
  local out; out="$(bash "$T/tests/run.sh" 2>&1)"
  assert_contains "$out" "1 passed, 0 failed"
  case "$out" in *"suite lock"*) echo "a lone run narrated the lock"; rm -rf "$T"; return 1;; esac
  rm -rf "$T"
}

# --no-lock is for the test that tests the lock, and for a human who knows what
# they are doing. It runs while somebody else holds it.
test_no_lock_runs_while_the_lock_is_held() {
  _suite_fixture
  # The holder outlives the test and is killed by it. It was `sleep 10`, and
  # on a box at load 37 the two runs below took longer than that: the holder
  # was gone, the second run proved nothing, and the final `kill` of a dead pid
  # failed under set -e - a silent FAIL with no message, on clean main (CEL-97).
  # AH-261018: the holder inherits every descriptor of this test, including the
  # box build-slot lock the suite runs under (`cel box build-slot -- bash tests/run.sh`).
  # When the test is killed (a suite cancelled by timeout), this `sleep 600`
  # outlives it - and with the slot descriptor still open it STRANDED THE BOX'S
  # ONE BUILD SLOT for ten minutes. The holder closes every descriptor but its
  # own lock (9) before it execs, so an orphan can strand nothing but a fixture.
  ( for _fd in /proc/self/fd/*; do _n="${_fd##*/}"; { [ "$_n" -ge 3 ] && [ "$_n" -ne 9 ] && [ "$_n" -ne 255 ]; } 2>/dev/null && eval "exec $_n>&-" 2>/dev/null; done
    flock 9; exec sleep 600 ) 9>>"$CEL_SUITE_LOCK" &
  local holder=$!
  _await_held "$CEL_SUITE_LOCK" || { echo "the fixture holder never took the lock"; kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  local out; out="$(bash "$T/tests/run.sh" --no-lock 2>&1)"
  assert_contains "$out" "1 passed, 0 failed"
  case "$out" in *"waiting for the suite lock"*) echo "--no-lock still queued"; kill "$holder" 2>/dev/null; rm -rf "$T"; return 1;; esac
  # and so does the environment spelling of the same thing
  _await_held "$CEL_SUITE_LOCK" 1 || { echo "the lock was released before the second run - it would prove nothing"; kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  out="$(CEL_SUITE_LOCK=none bash "$T/tests/run.sh" 2>&1)"
  assert_contains "$out" "1 passed, 0 failed"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  rm -rf "$T"
}

# The lock is held by a descriptor, so process death frees it. No stale-lock
# handling, no PID file to clean up after a suite somebody interrupted.
test_a_killed_suite_frees_the_lock() {
  _suite_fixture
  bash "$T/tests/run.sh" > "$T/out" 2>&1 &
  local p=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$p" 2>/dev/null; rm -rf "$T"; return 1; }
  kill -TERM "$p" 2>/dev/null
  wait "$p" 2>/dev/null || true
  _await_free "$CEL_SUITE_LOCK" || { echo "the lock outlived the suite that held it"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A filtered run still queues: a filter can still be most of the suite, and
# "it is only a few tests" is what everyone says while the load climbs.
test_a_filtered_run_still_takes_the_lock() {
  _suite_fixture
  printf 'test_slow_thing() { sleep 2; }\n' > "$T/tests/slow.test.sh"
  bash "$T/tests/run.sh" slow_thing > "$T/out1" 2>&1 &
  local p1=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$p1" 2>/dev/null; rm -rf "$T"; return 1; }
  local out; out="$(bash "$T/tests/run.sh" slow_thing 2>&1)"
  assert_contains "$out" "waiting for the suite lock (held by pid"
  wait "$p1" 2>/dev/null || true
  rm -rf "$T"
}

# RE-ENTRANT BY INHERITANCE, or the suite deadlocks on itself. A test that
# runs cel-verify runs a gate - all of it INSIDE a suite that is already
# holding the lock. Inner and outer compute the same path (no XDG_RUNTIME_DIR
# on the runner), so the suite waited twenty minutes for itself and the job was
# cancelled. Anything started under a held lock is already inside it: the
# holder exports CEL_SUITE_LOCK_HELD, and everything that would otherwise queue
# reads that and goes straight through.
test_a_suite_started_inside_a_held_lock_does_not_wait() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  # a filter that matches nothing: this is about the lock, not about tests.
  # timeout, because the failure being guarded against is an infinite wait
  printf 'test_inner_run_goes_straight_through() { timeout 15 bash "%s/tests/run.sh" zzz_matches_nothing > "%s/inner.out" 2>&1; }\n' \
    "$T" "$T" > "$T/tests/inner.test.sh"
  local out; out="$(bash "$T/tests/run.sh" 2>&1)"
  assert_contains "$out" "1 passed, 0 failed"
  local inner; inner="$(cat "$T/inner.out")"
  assert_contains "$inner" "0 passed, 0 failed"
  case "$inner" in *"waiting for the suite lock"*) echo "the suite queued behind itself"; rm -rf "$T"; return 1;; esac
  rm -rf "$T"
}

# ...and the holder says so in the environment, which is the whole mechanism.
test_the_holder_exports_the_lock_it_holds() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  printf 'test_env_carries_the_lock() { printf "%%s %%s\\n" "${CEL_SUITE_LOCK_HELD:-unset}" "${CEL_SUITE_LOCK:-unset}" > "%s/env.out"; }\n' \
    "$T" > "$T/tests/env.test.sh"
  bash "$T/tests/run.sh" >/dev/null 2>&1
  assert_eq "$(cat "$T/env.out")" "1 $T/suite.lock"
  rm -rf "$T"
}

# A LEAKED PROCESS MUST NOT LEAK THE LOCK WITH IT. This runner already tolerates
# tests that leave a setsid process behind - that is why it kills process
# groups - but such a process inherits every descriptor, and one of them is now
# the box's suite lock. Held by an orphan, it blocks every gate on the box long
# after the run that produced it has finished, which is exactly the outage this
# ticket set out to prevent.
test_a_leaked_test_process_does_not_keep_the_lock() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  printf 'test_leaks_a_process() { setsid sleep 30 >/dev/null 2>&1 & }\n' > "$T/tests/leak.test.sh"
  bash "$T/tests/run.sh" >/dev/null 2>&1
  _await_free "$CEL_SUITE_LOCK" 20 || { echo "an orphan kept the suite lock"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LOCK ON A DESCRIPTOR IS HELD BY EVERY CHILD THAT INHERITS IT. On
# 2026-09-19, hours after the lock landed, every gate on the box queued behind
# it for eighteen minutes and the holder was a `sleep 1800` with ppid 1: a
# background process that had inherited the runner's lock descriptor and kept
# the lock alive long after the runner was gone. This is CEL-12's ledger-lock
# bug in a second place - bash cannot mark a descriptor close-on-exec, so every
# child the runner starts must be spawned with the descriptor closed. The
# runner starts children before it ever reaches a test: it sources each file to
# check it, and again to list its test functions.
test_a_process_leaked_before_the_tests_run_does_not_keep_the_lock() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  # backgrounded at SOURCE time, so it is a child of the runner's own
  # source-check and function-listing shells, not of any test
  printf 'setsid sleep 30 >/dev/null 2>&1 &\ntest_nothing() { :; }\n' > "$T/tests/src.test.sh"
  bash "$T/tests/run.sh" >/dev/null 2>&1
  _await_free "$CEL_SUITE_LOCK" 20 || { echo "a process the runner started kept the suite lock"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The first line names the holder well enough to go and look: pid, the time it
# started, and the directory it is running in. Sixteen agent sessions on a box
# is too many for "pid 972217" on its own to mean anything.
test_the_lock_file_names_its_holders_pid_time_and_cwd() {
  _suite_fixture
  ( cd "$T" && bash "$T/tests/run.sh" > "$T/out" 2>&1 ) &
  local p=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$p" 2>/dev/null; rm -rf "$T"; return 1; }
  sleep 0.3
  local first; first="$(sed -n 1p "$CEL_SUITE_LOCK")"
  case "$first" in
    [0-9]*" "[0-9][0-9]:[0-9][0-9]" "/*) ;;
    *) printf 'lock file first line is not "<pid> <HH:MM> <cwd>": [%s]\n' "$first"; kill "$p" 2>/dev/null; rm -rf "$T"; return 1;;
  esac
  assert_contains "$first" "$T"
  wait "$p" 2>/dev/null || true
  rm -rf "$T"
}

# AND A PRIVATE RECORD BESIDE THE LOCK SAYS WHOSE RUN IT IS: the agent's
# mailbox (read before the runner drops the caller's CEL_* identity), the
# checkout's top level rather than whatever subdirectory it started in, the
# files it was asked for, and the pid's kernel start time so a reader can tell
# this run from a later process that reuses the pid. It goes with the run.
test_the_holder_record_names_the_agent_worktree_and_files_and_goes_with_the_run() {
  _suite_fixture
  git -C "$T" init -q
  ( cd "$T/tests" && CEL_INBOX_ME=beta-orch CEL_INBOX_WS=beta exec bash "$T/tests/run.sh" slow.test.sh > "$T/out" 2>&1 ) &
  local p=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$p" 2>/dev/null; rm -rf "$T"; return 1; }
  sleep 0.5
  local rec="$CEL_SUITE_LOCK.holder"
  [ -f "$rec" ] || { echo "no holder record beside the lock"; kill "$p" 2>/dev/null; rm -rf "$T"; return 1; }
  local body start; body="$(cat "$rec")"
  start="$(cut -d' ' -f22 "/proc/$p/stat")"
  assert_eq "$(stat -c %a "$rec")" "600"
  assert_contains "$body" "pid=$p"
  assert_contains "$body" "start=$start"
  assert_contains "$body" "agent=beta-orch"
  assert_contains "$body" "workspace=beta"
  assert_contains "$body" "worktree=$T"$'\n'
  assert_contains "$body" "files=slow.test.sh"
  assert_contains "$body" "since="
  wait "$p" 2>/dev/null || true
  assert_contains "$(cat "$T/out")" "1 passed, 0 failed"
  [ ! -e "$rec" ] || { echo "the holder record outlived the run"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A wait that has gone on long enough to be a problem says who to go and ask.
# The one-line "waiting" notice is printed once at the start and then the run
# is silent; after CEL_SUITE_WAIT_WARN seconds it says it again, with the
# holder's directory, so an operator does not have to read the lock file.
test_a_long_wait_names_the_live_holder() {
  _suite_fixture
  ( flock 9; printf '%s 03:04 /tmp/a-checkout\n' "$BASHPID" > "$CEL_SUITE_LOCK"; exec sleep 4 ) 9>>"$CEL_SUITE_LOCK" &
  local holder=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  local out; out="$(CEL_SUITE_WAIT_WARN=1 bash "$T/tests/run.sh" 2>&1)"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  assert_contains "$out" "still waiting for the suite lock - held by pid"
  assert_contains "$out" "since 03:04 (/tmp/a-checkout)"
  rm -rf "$T"
}

# THE RUNTIME BUILD WAITS IN THE BOX'S BUILD SLOT, AND SAYS WHO IS IN FRONT
# (F34c). cargo's output is kept for the report, but the slot's waiting lines
# are not kept with it: the holder is named within five seconds and named
# again while the wait lasts. The fixture checkout has a runtime to build, a
# `cel` that only runs `box build-slot` (reminding every second, not every
# 55) and a cargo that is never reached.
_suite_rust_fixture() {
  _suite_fixture
  mkdir -p "$T/rust" "$T/bin" "$T/fakebin" "$T/data"
  : > "$T/rust/Cargo.toml"
  cp "$CEL_ROOT/lib/boxguard.sh" "$T/lib/"
  printf 'rt_cargo() { echo "fixture: no runtime build"; return 1; }\n' > "$T/lib/rt.sh"
  printf '#!/bin/sh\nexit 1\n' > "$T/fakebin/cargo"
  cat > "$T/bin/cel" <<'EOF'
#!/usr/bin/env bash
# fixture cel: `box build-slot` only, reminding every second
CEL_ROOT="$(cd "$(dirname "$0")/.." && pwd)"; export CEL_ROOT
. "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/boxguard.sh"
shift 2
export CEL_BUILD_SLOTS=1 CEL_BUILD_SLOT_POLL=0.2 CEL_BUILD_SLOT_REPEAT=1
cmd_build_slot "$@"
EOF
  chmod +x "$T/bin/cel" "$T/fakebin/cargo"
  git -C "$T" init -q
  git -C "$T" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null \
    commit -q --allow-empty -m fixture
}
test_a_runtime_build_waiting_for_the_build_slot_names_the_holder_at_once_and_again() {
  _suite_rust_fixture
  local slots="$T/data/cel/build-slot"
  # the holder closes every inherited descriptor, so a killed test strands
  # no lock of the suite's own
  ( for _fd in /proc/self/fd/*; do _n="${_fd##*/}"; { [ "$_n" -ge 3 ] && [ "$_n" -ne 255 ]; } 2>/dev/null && eval "exec $_n>&-" 2>/dev/null; done
    . "$CEL_ROOT/lib/boxguard.sh"; cd "$T" || exit 1
    CEL_BUILD_SLOT_DIR="$slots" CEL_BUILD_SLOTS=1 CEL_BUILD_SLOT_POLL=0.1 CEL_BUILD_SLOT_LABEL="fixture holder" cmd_build_slot -- \
      bash -c 'for _ in $(seq 1 300); do [ -e "$0" ] && exit 0; sleep 0.1; done' "$T/release" ) >/dev/null 2>&1 &
  local holder=$! hpid=""
  for _ in $(seq 1 50); do [ -s "$slots/slot-0.holder" ] && break; sleep 0.1; done
  hpid="$(cut -f1 "$slots/slot-0.holder" 2>/dev/null)"
  [ -n "$hpid" ] || { echo "the fixture holder never took the slot"; touch "$T/release"; wait "$holder"; rm -rf "$T"; return 1; }
  XDG_DATA_HOME="$T/data" PATH="$T/fakebin:$PATH" bash "$T/tests/run.sh" slow.test.sh > "$T/out" 2>&1 &
  local run=$! t0=$SECONDS first="" again=""
  while [ $(( SECONDS - t0 )) -lt 20 ]; do
    [ -n "$first" ] || ! grep -qF "waiting for a build slot (1 in use box-wide, held by pid $hpid since " "$T/out" || first=$(( SECONDS - t0 ))
    grep -qF "still waiting for a build slot (1 in use box-wide, held by pid $hpid since " "$T/out" && { again=1; break; }
    sleep 0.1
  done
  touch "$T/release"; wait "$run"; wait "$holder"
  local out; out="$(cat "$T/out")"
  [ -n "$first" ] && [ "$first" -le 5 ] || { echo "no holder line within 5s (${first:-never}): $out"; rm -rf "$T"; return 1; }
  [ -n "$again" ] || { echo "the holder was not named again: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" " in $T: fixture holder)" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "1 passed, 0 failed" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# An agent restarted by the steward has no ~/.cargo/bin on its PATH, and the
# guard refuses a line that sets PATH for the suite. The runtime is looked for
# where rustup puts cargo, as the installer's own build does.
test_a_filtered_run_finds_cargo_in_the_home_folder_when_the_path_lacks_it() {
  _suite_rust_fixture
  mkdir -p "$T/home/.cargo/bin"
  mv "$T/fakebin/cargo" "$T/home/.cargo/bin/cargo"
  local d path="" out IFS=:
  # the system folders stay whatever they hold, so the run keeps its tools
  for d in $PATH; do case "$d" in /usr/bin|/bin) path="${path:+$path:}$d" ;; *) [ -x "$d/cargo" ] || path="${path:+$path:}$d" ;; esac; done
  unset IFS
  out="$(HOME="$T/home" XDG_DATA_HOME="$T/data" PATH="$path" bash "$T/tests/run.sh" slow.test.sh 2>&1)" || true
  case "$out" in *"cargo not found"*) printf 'cargo in the home folder was not found:\n%s\n' "$out"; rm -rf "$T"; return 1 ;; esac
  # the fixture's cargo builds nothing: reaching the build is the proof
  assert_contains "$out" "no runtime for tests/lib/rt-fixture.sh: cargo build failed" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "1 passed, 0 failed" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE FILE IS NOT THE HOLDER. The lock file can name a pid long gone - another
# tool's `flock <lockfile> bun test` writes nothing to it - so the waiting lines
# name the process the kernel says holds the lock (suite_lock_live_holder):
# its pid, command and directory, and never the file's pid.
test_the_waiting_lines_name_the_live_holder_not_the_pid_in_the_file() {
  _suite_fixture
  mkdir -p "$T/elsewhere"
  printf '4194303 03:04 /tmp/a-checkout\n' > "$CEL_SUITE_LOCK"
  ( cd "$T/elsewhere" && flock 9 && exec sleep 6 ) 9>>"$CEL_SUITE_LOCK" &
  local holder=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  local _i; for _i in $(seq 1 50); do [ "$(cat "/proc/$holder/comm" 2>/dev/null)" = sleep ] && break; sleep 0.1; done
  local out; out="$(CEL_SUITE_WAIT_WARN=1 bash "$T/tests/run.sh" 2>&1)"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  assert_contains "$out" "waiting for the suite lock (held by pid $holder (sleep) since "
  assert_contains "$out" "still waiting for the suite lock - held by pid $holder (sleep) since "
  assert_contains "$out" "($(cd "$T/elsewhere" && pwd -P))"
  case "$out" in *4194303*|*a-checkout*|*leaked*) echo "the waiting lines named the file's pid: $out"; rm -rf "$T"; return 1;; esac
  rm -rf "$T"
}

# And when the kernel names nobody this runner can see and the pid in the file
# is gone, the lock is held by something that inherited the descriptor - the
# 2026-09-19 outage exactly. Saying "leaked" rather than naming a process that
# no longer exists is the difference between an operator waiting and an
# operator fixing it. (Here the runner's lookup names nobody; lib/common.sh
# itself stays, since the test helpers' guard loads it.)
test_a_long_wait_says_when_the_recorded_holder_is_dead() {
  _suite_fixture
  printf 'suite_lock_live_holder() { return 1; }\n' >> "$T/lib/common.sh"
  ( flock 9; printf '4194303 03:04 /tmp/a-checkout\n' > "$CEL_SUITE_LOCK"; exec sleep 4 ) 9>>"$CEL_SUITE_LOCK" &
  local holder=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  local out; out="$(CEL_SUITE_WAIT_WARN=1 bash "$T/tests/run.sh" 2>&1)"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  assert_contains "$out" "still waiting for the suite lock - held by a dead pid 4194303 - the lock leaked; see cel doctor"
  rm -rf "$T"
}

_await_file_line() { # <path> - until a holder has written its line into the lock file
  local i=0; while [ ! -s "$1" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
}

# A HOLDER LOOKUP THAT HANGS costs the waiter its bound and nothing more. A
# wedged NFS or FUSE mount can block fuser, a /proc walk or a readlink; the
# lookup has CEL_SUITE_HOLDER_LOOKUP seconds, its whole process group is killed
# on expiry, the waiting line falls back to the file - and the waiter goes on
# to take the lock once it is freed.
test_a_hung_holder_lookup_is_bounded_and_the_lock_is_still_taken() {
  _suite_fixture
  cat >> "$T/lib/common.sh" <<EOF
suite_lock_live_holder() { sleep 60 & printf '%s\n' "\$!" >> '$T/stub.pids'; wait; }
EOF
  ( flock 9; printf '%s 03:04 /tmp/a-checkout\n' "$BASHPID" > "$CEL_SUITE_LOCK"; exec sleep 6 ) 9>>"$CEL_SUITE_LOCK" &
  local holder=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  _await_file_line "$CEL_SUITE_LOCK"
  local t0; t0="$(date +%s)"
  CEL_SUITE_HOLDER_LOOKUP=1 CEL_SUITE_WAIT_WARN=1 bash "$T/tests/run.sh" > "$T/out" 2>&1 &
  local runner=$! i=0
  until grep -q 'waiting for the suite lock' "$T/out" 2>/dev/null; do
    sleep 0.1; i=$((i + 1)); [ "$i" -lt 100 ] || break
  done
  local first=$(( $(date +%s) - t0 ))
  wait "$runner" 2>/dev/null || true
  local total=$(( $(date +%s) - t0 )) out; out="$(cat "$T/out")"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  # bound 1s, a second's grace for the kill, and slack for a loaded box
  [ "$first" -le 4 ] || { echo "the first waiting line took ${first}s behind a hung lookup"; rm -rf "$T"; return 1; }
  [ "$total" -le 30 ] || { echo "the run took ${total}s behind a hung lookup"; rm -rf "$T"; return 1; }
  assert_contains "$out" "waiting for the suite lock (held by pid $holder since 03:04)"
  assert_contains "$out" "still waiting for the suite lock - held by pid $holder since 03:04 (/tmp/a-checkout)"
  assert_contains "$out" "suite lock acquired after"
  assert_contains "$out" "1 passed, 0 failed"
  local p
  for p in $(cat "$T/stub.pids" 2>/dev/null); do
    kill -0 "$p" 2>/dev/null && { echo "the hung lookup's child $p outlived its bound"; kill "$p"; rm -rf "$T"; return 1; }
  done
  [ -s "$T/stub.pids" ] || { echo "the stub lookup never ran"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE LOCK FILE THE HOLDER OPENED IS GONE FROM UNDER IT: deleted (its
# descriptor reads "<name> (deleted)") or renamed (it reads the new name),
# while the lock path is another name for the same inode, so the waiter still
# queues. No descriptor on the lock path holds it, the kernel names nobody,
# and the waiting lines fall back to the file's line.
test_a_deleted_lock_file_name_falls_back_to_the_file_line() {
  _suite_fixture
  : > "$T/held-name"; ln "$T/held-name" "$CEL_SUITE_LOCK"
  ( flock 9; printf '%s 03:04 /tmp/a-checkout\n' "$BASHPID" > "$CEL_SUITE_LOCK"; rm -f "$T/held-name"; exec sleep 4 ) 9>>"$T/held-name" &
  local holder=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  _await_file_line "$CEL_SUITE_LOCK"
  local i=0; while [ -e "$T/held-name" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  local out; out="$(CEL_SUITE_WAIT_WARN=1 bash "$T/tests/run.sh" 2>&1)"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  assert_contains "$out" "waiting for the suite lock (held by pid $holder since 03:04)"
  assert_contains "$out" "still waiting for the suite lock - held by pid $holder since 03:04 (/tmp/a-checkout)"
  assert_contains "$out" "1 passed, 0 failed"
  rm -rf "$T"
}
test_a_renamed_lock_file_falls_back_to_the_file_line() {
  _suite_fixture
  : > "$T/old-name"
  ( flock 9; printf '%s 03:04 /tmp/a-checkout\n' "$BASHPID" > "$T/old-name"
    mv "$T/old-name" "$T/renamed" && ln "$T/renamed" "$CEL_SUITE_LOCK"; exec sleep 4 ) 9>>"$T/old-name" &
  local holder=$!
  local i=0; while [ ! -s "$CEL_SUITE_LOCK" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  _await_held "$CEL_SUITE_LOCK" || { kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  local out; out="$(CEL_SUITE_WAIT_WARN=1 bash "$T/tests/run.sh" 2>&1)"
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  assert_contains "$out" "waiting for the suite lock (held by pid $holder since 03:04)"
  assert_contains "$out" "still waiting for the suite lock - held by pid $holder since 03:04 (/tmp/a-checkout)"
  assert_contains "$out" "1 passed, 0 failed"
  rm -rf "$T"
}

# `cel doctor` is where a box-wide problem gets named, and a leaked suite lock
# is box-wide: it blocks every gate on the box. It is a leak when the process
# HOLDING it - the kernel's answer, never the pid the file still names - is
# running somewhere that is not a checkout: a suite runs from inside one, a
# `sleep` that inherited the descriptor does not.
test_doctor_names_a_leaked_suite_lock_and_nothing_else() {
  source "$CEL_ROOT/lib/doctor.sh"
  T="$(mktemp -d)"
  export CEL_SUITE_LOCK="$T/suite.lock"
  : > "$CEL_SUITE_LOCK"
  assert_eq "$(doctor_suite_lock_line)" ""

  # nobody holds it: nothing to say, whatever the file still names
  printf '4194303 03:04 /tmp/a-checkout\n' > "$CEL_SUITE_LOCK"
  assert_eq "$(doctor_suite_lock_line)" ""

  ( cd "$T" && flock 9 && exec sleep 5 ) 9>>"$CEL_SUITE_LOCK" &
  local holder=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  local _i; for _i in $(seq 1 50); do [ "$(cat "/proc/$holder/comm" 2>/dev/null)" = sleep ] && break; sleep 0.1; done
  local line; line="$(doctor_suite_lock_line)"
  assert_contains "$line" "suite lock leaked (pid $holder, sleep 5)"
  assert_contains "$line" "cel gc --orphans"
  case "$line" in *4194303*) echo "doctor named the stale pid in the file: $line"; kill "$holder"; rm -rf "$T"; return 1;; esac
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true

  # a live runner, in a checkout, holding it for as long as its suite takes:
  # that is the lock working, and doctor says nothing about it - even before
  # it has written a word into the file
  : > "$CEL_SUITE_LOCK"
  ( cd "$CEL_ROOT" && flock 9 && exec sleep 5 ) 9>>"$CEL_SUITE_LOCK" &
  holder=$!
  _await_held "$CEL_SUITE_LOCK" || { kill "$holder" 2>/dev/null; rm -rf "$T"; return 1; }
  assert_eq "$(doctor_suite_lock_line)" ""
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  unset CEL_SUITE_LOCK
  rm -rf "$T"
}

# ---- CEL-97: one test cannot hold the box ------------------------------------
# On 2026-10-04 the suite lock was held for eighty minutes by one run stuck in
# a single test whose server child never exited; two workers' suites and a land
# queued behind it. Each test now has a wall limit, and its whole process group
# - the servers it started included - goes when the limit does.
test_a_test_past_its_wall_limit_is_a_timeout_and_its_children_go() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  cat > "$T/tests/hang.test.sh" <<EOF
test_a_hangs() { sleep 29917 & sleep 300; }
test_b_runs_after() { :; }
EOF
  local out rc=0 t0; t0="$(date +%s)"
  out="$(CEL_TEST_TIMEOUT=2 bash "$T/tests/run.sh" --no-lock 2>&1)" || rc=$?
  [ "$(( $(date +%s) - t0 ))" -lt 30 ] || { echo "the limit did not bound the test"; rm -rf "$T"; return 1; }
  [ "$rc" -ne 0 ] || { echo "a timed-out test passed the suite"; rm -rf "$T"; return 1; }
  assert_contains "$out" "test_a_hangs"
  assert_contains "$out" "timed out after 2s"
  assert_contains "$out" "test_b_runs_after"
  assert_contains "$out" "1 passed, 1 failed"
  # the child's pid is a number in the test's own pid namespace, so it is found by its odd argument
  sleep 0.5
  ! pgrep -f "sleep 29917" >/dev/null || { echo "the hung test's child survived"; pkill -f "sleep 29917"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Files run in parallel must reach the same verdicts as one after another.
test_a_parallel_run_reports_the_same_results_as_a_serial_one() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  local n
  for n in 1 2 3 4 5; do
    printf 'test_f%s_passes() { sleep 0.2; }\ntest_f%s_fails() { false; }\n' "$n" "$n" > "$T/tests/f$n.test.sh"
  done
  local serial parallel
  serial="$(CEL_TEST_JOBS=1 bash "$T/tests/run.sh" --no-lock 2>&1 | grep -E 'ok|FAIL|passed' | sort)"
  parallel="$(CEL_TEST_JOBS=4 bash "$T/tests/run.sh" --no-lock 2>&1 | grep -E 'ok|FAIL|passed' | sort)"
  assert_contains "$serial" "5 passed, 5 failed"
  assert_eq "$parallel" "$serial"
  rm -rf "$T"
}

# A file name selects that file's tests, all of them, and nothing else.
test_a_test_file_name_runs_exactly_that_file() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  printf 'test_one_a() { :; }\ntest_one_b() { :; }\n' > "$T/tests/one.test.sh"
  printf 'test_two_a() { false; }\n' > "$T/tests/two.test.sh"
  local out rc=0
  out="$(bash "$T/tests/run.sh" --no-lock one.test.sh 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "2 passed, 0 failed"
  rm -rf "$T"
}
test_a_test_file_name_matching_no_file_fails() {
  _suite_fixture
  local out rc=0
  out="$(bash "$T/tests/run.sh" --no-lock nope.test.sh 2>&1)" || rc=$?
  rm -rf "$T"
  [ "$rc" -ne 0 ] || { echo "a missing test file passed the run"; return 1; }
  assert_contains "$out" "no test file named nope.test.sh"
}

# ---- CEL-100: the watchdog does not outlive its test --------------------------
# On 2026-10-04 one worker's suite left 385 `sleep 120` processes on PID 1: the
# watchdog's bash was killed when its test finished, its sleep was not. A run
# with a unique limit is the marker - after it, no sleep of that length remains.
test_quick_tests_leave_no_watchdog_sleep_behind() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  # Many instant tests across parallel files: a test that ends before its
  # watchdog has even started is the race CI hit on a3f687d.
  local f i
  for f in 1 2 3 4; do
    for i in $(seq 1 15); do printf 'test_q%s_%s() { :; }\n' "$f" "$i"; done > "$T/tests/quick$f.test.sh"
  done
  # Unique per run, so concurrent suites cannot see each other's tests in flight.
  local limit=$(( 40000 + $$ % 20000 )) out
  out="$(CEL_TEST_JOBS=4 CEL_TEST_TIMEOUT=$limit bash "$T/tests/run.sh" --no-lock 2>&1)" || true
  assert_contains "$out" "60 passed"
  # Bounded: a group already signalled may take a moment to be reaped.
  # Neither a sleep of that length nor a timeout carrying it may outlive the run.
  i=0; while pgrep -f "(^sleep $limit\$)|(timeout -k 1 $limit )" >/dev/null && [ "$i" -lt 20 ]; do sleep 0.1; i=$((i+1)); done
  local left; left="$(pgrep -f "(^sleep $limit\$)|(timeout -k 1 $limit )" | wc -l)"
  pkill -f "(^sleep $limit\$)|(timeout -k 1 $limit )" 2>/dev/null || true
  assert_eq "$left" "0"
  rm -rf "$T"
}

# NO SUITE RUNS UNDER A HOOK. Every process beneath the runner is trusted
# with the test seams (lib/common.sh cel_under_suite), so a BASH_ENV or ENV
# file - which every bash the suite starts would source - stops the runner
# before it takes the lock or runs a test. The file has run once, in the
# runner itself, by then; it never runs again beneath it.
test_the_runner_refuses_to_start_under_a_hook() {
  _suite_fixture
  local out rc var
  printf 'test_marks_that_it_ran() { : > "%s/ran"; }\n' "$T" > "$T/tests/slow.test.sh"
  printf 'echo hook >> "%s/hook.log"\n' "$T" > "$T/hook.sh"
  for var in BASH_ENV ENV; do
    rc=0; out="$(env "$var=$T/hook.sh" bash "$T/tests/run.sh" --no-lock 2>&1)" || rc=$?
    [ "$rc" -eq 2 ] || { echo "$var: exit $rc: $out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "refusing to run with BASH_ENV or ENV set" || { rm -rf "$T"; return 1; }
    assert_contains "$out" "No test ran" || { rm -rf "$T"; return 1; }
    [ ! -e "$T/ran" ] || { echo "$var: a test ran under the hook"; rm -rf "$T"; return 1; }
  done
  # BASH_ENV ran once, in the runner that then stopped; ENV is never read by
  # a non-interactive bash
  assert_eq "$(wc -l < "$T/hook.log")" 1 || { rm -rf "$T"; return 1; }
  # an empty value is still set, and still refused
  rc=0; BASH_ENV= bash "$T/tests/run.sh" --no-lock >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || { echo "an empty BASH_ENV was let through"; rm -rf "$T"; return 1; }
  # and a plain run is untouched
  out="$(bash "$T/tests/run.sh" --no-lock 2>&1)"
  assert_contains "$out" "1 passed, 0 failed" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ---- AH-261208: a runner that dies without a result -----------------------------
# On 2026-12-08 a suite held the box-wide lock for 4h51m doing nothing: one
# file's runner had died without writing its result, and the parallel scheduler
# waited for that result 0.2s at a time, forever. A dead runner is a failed
# file; the run reports it, finishes, and lets the lock go. Bounded here by
# `timeout`, so the old runner fails this test instead of hanging it.
test_a_runner_that_dies_without_a_result_fails_its_file_and_the_run_ends() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  # The probe stands in its own pid namespace (tests/run.sh --fence-ns), so it cannot
  # reach its runner: it says it is ready, and this test, which sees the whole nested
  # run, kills the runner of that file - the process between the run and the test.
  printf 'test_kills_its_runner() { : > "%s/ready"; sleep 30; }\n' "$T" > "$T/tests/dies.test.sh"
  printf 'test_other_passes() { :; }\n' > "$T/tests/fine.test.sh"
  local out rc=0 start elapsed run mini p i=0 q
  start="$(date +%s)"
  CEL_TEST_JOBS=2 timeout -k 1 30 bash "$T/tests/run.sh" > "$T/run.out" 2>&1 & run=$!
  until [ -e "$T/ready" ] || [ "$i" -ge 300 ]; do sleep 0.05; i=$((i + 1)); done
  [ -e "$T/ready" ] || { echo "the probe never started"; cat "$T/run.out"; kill "$run" 2>/dev/null; rm -rf "$T"; return 1; }
  mini="$(pgrep -P "$run" | head -1)"
  p="$(pgrep -f "dies.test.sh" | head -1)"
  while [ -n "$p" ] && [ "$p" -gt 1 ]; do
    q="$(awk '{print $4}' "/proc/$p/stat")"
    [ "$q" = "$mini" ] && break
    p="$q"
  done
  [ "$q" = "$mini" ] && [ -n "$mini" ] || { echo "no runner for the probe found (mini $mini)"; kill "$run" 2>/dev/null; rm -rf "$T"; return 1; }
  kill -KILL "$p"
  wait "$run" || rc=$?
  out="$(cat "$T/run.out")"
  elapsed=$(( $(date +%s) - start ))
  [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ] || { printf 'the run hung on a dead runner (%ss):\n%s\n' "$elapsed" "$out"; rm -rf "$T"; return 1; }
  [ "$rc" -eq 1 ] || { printf 'exit %s:\n%s\n' "$rc" "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "runner for dies.test.sh exited without a result (exit 137)" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "1 passed, 1 failed" || { rm -rf "$T"; return 1; }
  [ "$elapsed" -lt 15 ] || { echo "a dead runner took ${elapsed}s to report"; rm -rf "$T"; return 1; }
  _await_free "$CEL_SUITE_LOCK" 20 || { echo "the suite lock outlived the run"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The agent host that started a run can be killed under it; every file the
# run then opens fails, its scratch folder included. A run that cannot write
# a dead runner's result must stop, not look for that result for ever.
test_a_run_that_cannot_write_its_results_stops_and_frees_the_lock() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  # the results folder sits at the top of the run's scratch folder; the test's
  # parent is `timeout`, and timeout's parent is this file's runner. ONE file
  # only: a second file's runner writes into the results folder while this
  # test removes it, and on a loaded box the removal then failed ("Directory
  # not empty"), the test stopped before its kill, and the run ended normally
  # (seen in CI, 2026-12-08). Two jobs still pick the parallel loop.
  cat > "$T/tests/dies.test.sh" <<'EOF'
test_loses_the_results_folder_and_its_runner() {
  local d="$TMPDIR"
  until [ -d "$d/.results" ] || [ "$d" = / ]; do d="$(dirname "$d")"; done
  rm -rf "$d/.results"
  kill -KILL "$(awk '{print $4}' "/proc/$PPID/stat")"; sleep 1
}
EOF
  local out rc=0
  out="$(CEL_TEST_JOBS=2 timeout -k 1 30 bash "$T/tests/run.sh" 2>&1)" || rc=$?
  [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ] || { printf 'the run went on looking for a result it could not write:\n%s\n' "$(printf '%s' "$out" | tail -n 5)"; rm -rf "$T"; return 1; }
  [ "$rc" -eq 1 ] || { printf 'exit %s:\n%s\n' "$rc" "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "the suite cannot write its results under" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "the suite lock is freed" || { rm -rf "$T"; return 1; }
  _await_free "$CEL_SUITE_LOCK" 20 || { echo "the suite lock outlived the run"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Checking a file sources it in a child before any test runs. A process that
# file leaves running at its top level must not keep the runner waiting on
# that child's output after the child itself is gone.
test_a_process_left_by_a_files_top_level_does_not_hold_its_runner() {
  _suite_fixture
  rm -f "$T/tests/slow.test.sh"
  local hold=$(( 60000 + $$ % 20000 ))
  printf 'sleep %s &\ntest_after_a_leak() { :; }\n' "$hold" > "$T/tests/leaks.test.sh"
  local out rc=0
  out="$(CEL_TEST_JOBS=2 timeout -k 1 30 bash "$T/tests/run.sh" --no-lock 2>&1)" || rc=$?
  pkill -f "^sleep $hold\$" 2>/dev/null || true
  [ "$rc" -eq 0 ] || { printf 'exit %s:\n%s\n' "$rc" "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "1 passed, 0 failed" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
