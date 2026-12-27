# shellcheck shell=bash
# `cel update` moves the Rust runtime with the checkout (lib/rt.sh,
# docs/runtime.md): it builds the new commit, installs it per commit and
# switches `current`; a failed build puts the checkout back; --rollback
# switches back without building; every run ends with the reconcile pass. A
# fake cargo stands in for the compiler and a throwaway repo for the plane,
# except in the build-cache tests, which need the real cargo; the runtime
# folders live in this test's own HOME (XDG_DATA_HOME under it, as on a box),
# the build cache in its own XDG_CACHE_HOME.
source "$CEL_ROOT/lib/common.sh"

_URT_REPO="$CEL_ROOT"
source "$_URT_REPO/lib/update.sh"

_urt_commit() { # <version> [file-to-add]
  printf '%s\n' "$1" >"$ROOT/VERSION"
  [ -z "${2:-}" ] || printf 'x\n' >"$ROOT/$2"
  git -C "$ROOT" add -A
  git -C "$ROOT" commit -qm "release $1"
  git -C "$ROOT" tag "v$1"
}

_urt_fixture() { # -> T, ROOT, LOG, CARGO_LOG, A (installed commit), B (newest tag); URT_SEAM=1: the plane carries this checkout's bin/cel and lib/
  T="$(mktemp -d)"
  ROOT="$T/root"
  LOG="$T/log" CARGO_LOG="$T/cargo.log"
  : >"$LOG"; : >"$CARGO_LOG"
  export HOME="$T/home" XDG_DATA_HOME="$T/home/.local/share"
  mkdir -p "$HOME"
  git init -q --bare "$T/origin.git"
  git init -q -b main "$ROOT"
  git -C "$ROOT" config user.email t@example.com
  git -C "$ROOT" config user.name tester
  mkdir -p "$ROOT/rust"
  printf '[workspace]\n' >"$ROOT/rust/Cargo.toml"
  printf '[toolchain]\nchannel = "1.98.1"\n' >"$ROOT/rust/rust-toolchain.toml"
  printf '# Changelog\n' >"$ROOT/CHANGELOG.md"
  if [ -n "${URT_SEAM:-}" ]; then
    mkdir -p "$ROOT/bin"
    cp "$_URT_REPO/bin/cel" "$ROOT/bin/cel"
    cp -R "$_URT_REPO/lib" "$ROOT/lib"
  fi
  _urt_commit 0.1.0
  A="$(git -C "$ROOT" rev-parse HEAD)"
  _urt_commit 0.2.0
  B="$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$ROOT" remote add origin "$T/origin.git"
  git -C "$ROOT" push -q origin main --tags
  git -C "$ROOT" reset -q --hard v0.1.0

  # The fake compiler: records how it was called (and where the checkout was
  # meanwhile) and leaves three binaries that report the commit they were
  # built for, and answer `disk` the way a runtime with `cel disk` does
  # (usage, exit 2). rust/BREAK in the built tree makes it fail the way cargo
  # does. It names the workspace for rt_cargo (locate-project) without
  # counting that as a build. URT_BUILD_GATE makes the build wait for that
  # file (it touches <gate>.in once waiting). The binaries' `steward` is a
  # tick: it waits for URT_TICK_GATE when set, then records in URT_TICKS the
  # runtime it is and the commit the checkout is at as it ends.
  mkdir -p "$T/bin"
  cat >"$T/bin/cargo" <<'EOS'
#!/usr/bin/env bash
[ "$1" != locate-project ] || { printf '%s/Cargo.toml\n' "$PWD"; exit 0; }
printf '%s|%s|%s|%s\n' "$PWD" "$CEL_BUILD_COMMIT" "$CARGO_TARGET_DIR" "$*" >>"$CARGO_LOG"
git -C "$CEL_ROOT" rev-parse HEAD >>"$CARGO_LOG.checkout"
[ -z "${URT_BUILD_GATE:-}" ] || { : >"$URT_BUILD_GATE.in"; until [ -e "$URT_BUILD_GATE" ]; do sleep 0.1; done; }
if [ -e BREAK ]; then
  printf '   Compiling cel v0.0.0\nerror[E0425]: cannot find value `boom` in this scope\nerror: could not compile `cel`\n' >&2
  exit 101
fi
out="$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release"
mkdir -p "$out"
# rust/NOSANDBOX: a runtime from before the sandbox units' jobs
if [ -e NOSANDBOX ]; then sb='echo "cel: usage: cel version [--json]" >&2; exit 2'; else sb='echo "usage: cel $1" >&2; exit 2'; fi
st='[ -z "$URT_TICK_GATE" ] || { : >"$URT_TICK_GATE.in"; until [ -e "$URT_TICK_GATE" ]; do sleep 0.1; done; }; [ -z "$URT_NESTED_OUT" ] || { "$CEL_ROOT/bin/cel" gc >"$URT_NESTED_OUT" 2>&1; echo "exit=$?" >>"$URT_NESTED_OUT"; }; [ -z "$URT_TICK_SECS" ] || sleep "$URT_TICK_SECS"; echo "tick runtime='"$CEL_BUILD_COMMIT"' checkout=$(git -C "$CEL_ROOT" rev-parse HEAD)" >>"$URT_TICKS"; exit 0'
for b in cel cel-watchdog cel-agent; do
  printf '#!/bin/sh\ncase "$1" in\n  disk) echo "usage: cel disk <monitor|release-drain|drain|retire>" >&2; exit 2 ;;\n  sandbox-proxy|sandbox-lifecycle) %s ;;\n  steward) %s ;;\n  gc) echo gc-ran >>"$URT_RAN"; exit 0 ;;\nesac\necho %s %s\n' "$sb" "$st" "$b" "$CEL_BUILD_COMMIT" >"$out/$b"
  chmod +x "$out/$b"
done
EOS
  chmod +x "$T/bin/cargo"
  export PATH="$T/bin:$PATH" CARGO_LOG
  export CEL_ROOT="$ROOT" CEL_UPDATE_DIR="$T/updatestate"
  export CEL_CONFIG_FILE="$T/config.yaml" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  export CEL_BUILD_SLOT_DIR="$T/slots"
  _update_reapply() { printf 'reapply\n' >>"$LOG"; }
  _update_components() { return 0; }
  _update_components_fresh() { return 0; }
  _update_safety_settings() { return 0; }
  _update_stale_gateway_env() { :; }
  _update_stale_orchestrators() { :; }
  _update_stale_agents() { :; }
  _update_verify() { printf 'verify\n' >>"$LOG"; }
  _update_before() { :; } # the same doctor, before the install
  # the box at v0.1.0 already runs its own runtime
  rt_ensure || return 1
}
_urt_cleanup() {
  CEL_ROOT="$_URT_REPO"
  unset CEL_CONFIG_FILE CEL_REGISTRY CEL_INBOX_DIR CEL_INBOX_ME CEL_BUILD_SLOT_DIR CEL_SYSTEMD_DIR
  rm -rf "$T"
}
_urt_current() { readlink "$XDG_DATA_HOME/cel/bin/current"; }
_urt_builds() { grep -c . "$CARGO_LOG" || true; }
_urt_wait_for() { # <file> -> 0 once it exists (at most 30s)
  local i
  for i in $(seq 1 300); do [ -e "$1" ] && return 0; sleep 0.1; done
  return 1
}

test_update_rt_builds_installs_and_switches() {
  _urt_fixture || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$A" || { _urt_cleanup; return 1; }
  local out rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$B" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$B" || { _urt_cleanup; return 1; }
  local b
  for b in cel cel-watchdog cel-agent; do
    assert_eq "$("$XDG_DATA_HOME/cel/bin/current/$b")" "$b $B" || { _urt_cleanup; return 1; }
  done
  [ -x "$XDG_DATA_HOME/cel/bin/$A/cel" ] || { echo "the previous runtime folder was not kept"; _urt_cleanup; return 1; }
  # plain cargo, from rust/ of a copy of the commit (so rustup reads its
  # toolchain file), in the build slot, its output in our cache - never
  # inside the checkout, which had not moved yet
  assert_eq "$(tail -1 "$CARGO_LOG")" \
    "$XDG_CACHE_HOME/cel/rt-src/rust|$B|$XDG_CACHE_HOME/cel/target|build --release --locked --target x86_64-unknown-linux-musl --manifest-path Cargo.toml" \
    || { _urt_cleanup; return 1; }
  assert_eq "$(tail -1 "$CARGO_LOG.checkout")" "$A" || { echo "the checkout moved before its runtime was built"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" status --porcelain)" "" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# A FAILED BUILD MOVES NOTHING (backlog b58): the checkout never left the
# installed commit while the new one built, both it and `current` stay where
# they were, the failure is named, and the steward ticks on as before.
test_update_rt_a_failed_build_moves_nothing_and_the_steward_runs_on() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  git -C "$ROOT" checkout -q main 2>/dev/null || true
  git -C "$ROOT" reset -q --hard v0.2.0
  printf 'x\n' >"$ROOT/rust/BREAK"
  git -C "$ROOT" add -A
  git -C "$ROOT" commit -qm 'release 0.3.0 that does not build'
  printf '0.3.0\n' >"$ROOT/VERSION"; git -C "$ROOT" commit -qam v0.3.0; git -C "$ROOT" tag v0.3.0
  git -C "$ROOT" push -q origin main --tags
  git -C "$ROOT" reset -q --hard v0.1.0
  local out rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$A" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$A" || { _urt_cleanup; return 1; }
  assert_contains "$out" 'cannot find value `boom`' || { echo "$out"; _urt_cleanup; return 1; }
  assert_contains "$out" 'nothing moved' || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(sort -u "$CARGO_LOG.checkout")" "$A" || { echo "the checkout moved while the runtime built"; _urt_cleanup; return 1; }
  # nothing after the build ran: no re-apply, no doctor
  assert_eq "$(cat "$LOG")" "" || { _urt_cleanup; return 1; }
  export URT_TICKS="$T/ticks"
  out="$("$ROOT/bin/cel" steward 2>&1)" || { echo "the steward was refused after a failed build: $out"; _urt_cleanup; return 1; }
  assert_eq "$(cat "$URT_TICKS")" "tick runtime=$A checkout=$A" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# THE STEWARD KEEPS TICKING THROUGH AN UPDATE (backlog b58): the new commit's
# runtime is built from a copy of it while the checkout and `current` stay
# put, so a tick during a slow build runs on the installed runtime, against
# that runtime's own checkout, and succeeds; the next one runs on the new pair.
test_update_rt_a_tick_during_a_slow_build_runs_on_the_installed_runtime() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  export URT_TICKS="$T/ticks" URT_BUILD_GATE="$T/build-go" CEL_UPDATE_INPROC=1
  ( cmd_update >"$T/update.out" 2>&1; echo "$?" >"$T/update.rc" ) &
  local upd=$! out rc=0
  if ! _urt_wait_for "$URT_BUILD_GATE.in"; then
    echo "the build never started"; cat "$T/update.out"
    touch "$URT_BUILD_GATE"; wait "$upd"; _urt_cleanup; return 1
  fi
  out="$("$ROOT/bin/cel" steward 2>&1)" || rc=$?
  touch "$URT_BUILD_GATE"
  wait "$upd"
  assert_eq "$rc" 0 || { echo "a tick during the build was refused: $out"; _urt_cleanup; return 1; }
  assert_eq "$(cat "$URT_TICKS")" "tick runtime=$A checkout=$A" || { _urt_cleanup; return 1; }
  assert_eq "$(cat "$T/update.rc")" 0 || { cat "$T/update.out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$B" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$B" || { _urt_cleanup; return 1; }
  "$ROOT/bin/cel" steward >/dev/null 2>&1 || { echo "the tick after the update failed"; _urt_cleanup; return 1; }
  assert_eq "$(tail -1 "$URT_TICKS")" "tick runtime=$B checkout=$B" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# THE SWITCH IS ONE STEP (backlog b58): a tick in flight when the build ends
# finishes on the pair it started with - the update waits for it before it
# moves anything, then moves the checkout and `current` together.
test_update_rt_the_switch_waits_for_a_tick_in_flight() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  export URT_TICKS="$T/ticks" URT_TICK_GATE="$T/tick-go" CEL_UPDATE_INPROC=1
  "$ROOT/bin/cel" steward >"$T/tick.out" 2>&1 &
  local tick=$! upd rc=0
  _urt_wait_for "$URT_TICK_GATE.in" || { echo "the tick never started"; cat "$T/tick.out"; touch "$URT_TICK_GATE"; wait "$tick"; _urt_cleanup; return 1; }
  ( cmd_update >"$T/update.out" 2>&1; echo "$?" >"$T/update.rc" ) &
  upd=$!
  _urt_wait_for "$XDG_DATA_HOME/cel/bin/$B/cel" || { echo "the new runtime was never installed"; touch "$URT_TICK_GATE"; wait "$tick" "$upd"; _urt_cleanup; return 1; }
  sleep 1
  local head cur
  head="$(git -C "$ROOT" rev-parse HEAD)" cur="$(_urt_current)"
  touch "$URT_TICK_GATE"
  wait "$tick" || rc=$?
  wait "$upd"
  assert_eq "$head $cur" "$A $A" || { echo "the update moved while a tick ran"; _urt_cleanup; return 1; }
  assert_eq "$rc" 0 || { cat "$T/tick.out"; _urt_cleanup; return 1; }
  assert_eq "$(cat "$URT_TICKS")" "tick runtime=$A checkout=$A" || { _urt_cleanup; return 1; }
  assert_eq "$(cat "$T/update.rc")" 0 || { cat "$T/update.out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD) $(_urt_current)" "$B $B" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# ...and a tick that starts while the switch is under way waits for it, then
# runs on the new pair: never the moved checkout's bash on the old runtime.
test_update_rt_a_tick_that_starts_during_the_switch_runs_on_the_new_pair() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  export URT_TICKS="$T/ticks"
  { rt_build "$B" && rt_install_folder "$B"; } >/dev/null 2>&1 || { echo "could not build $B"; _urt_cleanup; return 1; }
  local f lk tick ran
  f="$(rt_switch_lock_file)"
  exec {lk}>>"$f" && flock -x "$lk" || { echo "could not take $f"; _urt_cleanup; return 1; }
  "$ROOT/bin/cel" steward >"$T/tick.out" 2>&1 {lk}>&- &
  tick=$!
  sleep 1
  ran="$(cat "$URT_TICKS" 2>/dev/null || true)"
  git -C "$ROOT" merge --ff-only -q "$B" {lk}>&-
  rt_switch "$B" {lk}>&-
  exec {lk}>&-
  wait "$tick" || { cat "$T/tick.out"; _urt_cleanup; return 1; }
  assert_eq "$ran" "" || { echo "a tick ran while the switch was under way: $ran"; _urt_cleanup; return 1; }
  assert_eq "$(cat "$URT_TICKS")" "tick runtime=$B checkout=$B" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# CONTINUOUS OVERLAP: ticks that overlap one another keep the
# switch lock held with no gap, and a shared lock is granted while an exclusive
# one waits, so an update that only waited would never switch. It must still
# install within its bound: the ticks in flight finish, and a tick that starts
# while it waits does not run.
test_update_rt_an_update_installs_under_continuously_overlapping_ticks() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  export URT_TICKS="$T/ticks" URT_TICK_SECS=1 CEL_RT_SWITCH_WAIT=5 CEL_UPDATE_INPROC=1
  # one tick every 0.2s, each running for 1s: one is always in flight
  ( while [ ! -e "$T/stop" ]; do "$ROOT/bin/cel" steward >/dev/null 2>&1 & sleep 0.2; done; wait ) &
  local loop=$! upd t0=$SECONDS rc
  sleep 1
  ( cmd_update >"$T/update.out" 2>&1; echo "$?" >"$T/update.rc" ) &
  upd=$!
  wait "$upd"
  touch "$T/stop"
  wait "$loop"
  rc="$(cat "$T/update.rc" 2>/dev/null)"
  assert_eq "$rc" 0 || { echo "the update did not install: $(cat "$T/update.out")"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$B" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$B" || { _urt_cleanup; return 1; }
  [ $((SECONDS - t0)) -lt 15 ] || { echo "the update took $((SECONDS - t0))s against a 5s wait"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# An update that has built the new runtime and waits for a tick in flight (held
# at URT_TICK_GATE): $_URT_TICK is that tick, $_URT_UPD the update.
_urt_update_waits_behind_a_tick() {
  export URT_TICKS="$T/ticks" URT_TICK_GATE="$T/tick-go" CEL_UPDATE_INPROC=1
  "$ROOT/bin/cel" steward >"$T/tick.out" 2>&1 &
  _URT_TICK=$!
  _urt_wait_for "$URT_TICK_GATE.in" || { echo "the tick never started: $(cat "$T/tick.out")"; return 1; }
  ( cmd_update >"$T/update.out" 2>&1; echo "$?" >"$T/update.rc" ) &
  _URT_UPD=$!
  _urt_wait_for "$XDG_DATA_HOME/cel/bin/$B/cel" || { echo "the new runtime was never built: $(cat "$T/update.out")"; return 1; }
  sleep 2 # built; by now the update is waiting for the tick
}
# Lets the tick in flight end, then waits for it and for the update.
_urt_finish_update() {
  touch "$URT_TICK_GATE"
  wait "$_URT_TICK" 2>/dev/null || true
  wait "$_URT_UPD" 2>/dev/null || true
}
# Kills a process and everything it started. The update runs in a subshell of
# its own (cmd_update), and that subshell is the one that holds the intent.
_urt_kill_tree() { # <pid>
  local p
  for p in /proc/[0-9]*; do
    [ "$(awk '{print $4}' "$p/stat" 2>/dev/null)" = "$1" ] && _urt_kill_tree "${p#/proc/}"
  done
  kill -9 "$1" 2>/dev/null || true
}

# A TICK THAT STARTS WHILE AN UPDATE WAITS IS SKIPPED, NOT QUEUED:
# it runs nothing and waits for nothing. A timer's tick exits 0, as a tick the
# steward's claim refuses does (a refused tick is no failure); a --step run exits
# 75, having done nothing. The first run after the switch does the work the
# skipped one would have.
test_update_rt_a_tick_that_starts_while_an_update_waits_is_skipped_then_runs_after_it() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  _urt_update_waits_behind_a_tick || { _urt_finish_update; _urt_cleanup; return 1; }
  local out rc=0 t0=$SECONDS
  out="$(URT_TICK_GATE= "$ROOT/bin/cel" steward 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "a tick during the update's wait: $out"; _urt_finish_update; _urt_cleanup; return 1; }
  assert_contains "$out" skipped || { _urt_finish_update; _urt_cleanup; return 1; }
  rc=0
  out="$(URT_TICK_GATE= "$ROOT/bin/cel" steward --step gc 2>&1)" || rc=$?
  assert_eq "$rc" 75 || { echo "a --step run during the update's wait: $out"; _urt_finish_update; _urt_cleanup; return 1; }
  [ $((SECONDS - t0)) -lt 10 ] || { echo "the skipped ticks waited $((SECONDS - t0))s"; _urt_finish_update; _urt_cleanup; return 1; }
  assert_eq "$(cat "$URT_TICKS" 2>/dev/null)" "" || { _urt_finish_update; _urt_cleanup; return 1; }
  _urt_finish_update
  assert_eq "$(cat "$T/update.rc")" 0 || { cat "$T/update.out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$B" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$B" || { _urt_cleanup; return 1; }
  assert_eq "$(cat "$URT_TICKS")" "tick runtime=$A checkout=$A" || { echo "a skipped tick ran: $(cat "$URT_TICKS")"; _urt_cleanup; return 1; }
  URT_TICK_GATE= "$ROOT/bin/cel" steward >/dev/null 2>&1 || { echo "the tick after the update failed"; _urt_cleanup; return 1; }
  assert_eq "$(tail -1 "$URT_TICKS")" "tick runtime=$B checkout=$B" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# A TICK NESTED IN A RUNNING TICK NEVER WAITS OR SKIPS: the steward
# runs gc inside itself. That run shares the switch lock the tick already holds,
# so it runs there and then, while an update waits, as it always has.
test_update_rt_a_tick_nested_in_a_running_tick_runs_while_an_update_waits() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  export URT_NESTED_OUT="$T/nested.out"
  _urt_update_waits_behind_a_tick || { _urt_finish_update; _urt_cleanup; return 1; }
  _urt_finish_update
  assert_eq "$(grep -c skipped "$URT_NESTED_OUT" 2>/dev/null || true)" 0 || { cat "$URT_NESTED_OUT" 2>/dev/null; _urt_cleanup; return 1; }
  assert_eq "$(tail -n1 "$URT_NESTED_OUT" 2>/dev/null)" "exit=0" || { cat "$URT_NESTED_OUT" 2>/dev/null; _urt_cleanup; return 1; }
  assert_eq "$(cat "$T/update.rc")" 0 || { cat "$T/update.out"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# THE INTENT GOES WITH THE UPDATE: an update whose processes die while it waits
# for the tick in flight takes the intent with them, so nothing it left behind
# keeps the ticks out, and the next tick runs at once.
test_update_rt_the_ticks_run_once_a_waiting_update_is_killed() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  _urt_update_waits_behind_a_tick || { _urt_finish_update; _urt_cleanup; return 1; }
  _urt_kill_tree "$_URT_UPD"
  wait "$_URT_UPD" 2>/dev/null || true
  local out rc=0
  out="$(URT_TICK_GATE= "$ROOT/bin/cel" steward 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_finish_update; _urt_cleanup; return 1; }
  assert_eq "$(grep -c skipped <<<"$out" || true)" 0 || { echo "a dead update still kept a tick out: $out"; _urt_finish_update; _urt_cleanup; return 1; }
  assert_eq "$(cat "$URT_TICKS")" "tick runtime=$A checkout=$A" || { _urt_finish_update; _urt_cleanup; return 1; }
  _urt_finish_update
  _urt_cleanup
}

# A STEWARD OR GC COMMAND THAT IS NO TICK IS NOT SKIPPED WHILE AN UPDATE WAITS:
# it waits for the switch, then runs on the new pair. `cel gc retire-target` (rex
# and solo retire a reviewer with it) and `cel steward --install` used to exit at
# once with nothing run.
test_update_rt_wait_gc_retire_runs_after_the_switch() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  _urt_update_waits_behind_a_tick || { _urt_finish_update; _urt_cleanup; return 1; }
  ( rc=0; URT_TICK_GATE= URT_RAN="$T/ran" "$ROOT/bin/cel" gc retire-target w r 1 >"$T/gc.out" 2>&1 || rc=$?; echo "$rc" >"$T/gc.rc" ) &
  local gc=$!
  sleep 2
  [ ! -e "$T/gc.rc" ] || { echo "gc retire-target exited during the wait: $(cat "$T/gc.out")"; _urt_finish_update; wait "$gc" 2>/dev/null || true; _urt_cleanup; return 1; }
  _urt_finish_update
  wait "$gc" 2>/dev/null || true
  assert_eq "$(cat "$T/gc.rc" 2>/dev/null)" 0 || { echo "gc retire-target: $(cat "$T/gc.out")"; _urt_cleanup; return 1; }
  assert_eq "$(cat "$T/ran" 2>/dev/null)" gc-ran || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$B" || { _urt_cleanup; return 1; }
  _urt_cleanup
}
test_update_rt_wait_steward_install_runs_after_the_switch() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  _urt_update_waits_behind_a_tick || { _urt_finish_update; _urt_cleanup; return 1; }
  ( rc=0; URT_TICK_GATE= "$ROOT/bin/cel" steward --install >"$T/install.out" 2>&1 || rc=$?; echo "$rc" >"$T/install.rc" ) &
  local inst=$!
  sleep 2
  [ ! -e "$T/install.rc" ] || { echo "steward --install exited during the wait: $(cat "$T/install.out")"; _urt_finish_update; wait "$inst" 2>/dev/null || true; _urt_cleanup; return 1; }
  _urt_finish_update
  wait "$inst" 2>/dev/null || true
  assert_eq "$(cat "$T/install.rc" 2>/dev/null)" 0 || { echo "steward --install: $(cat "$T/install.out")"; _urt_cleanup; return 1; }
  assert_eq "$(tail -1 "$URT_TICKS")" "tick runtime=$B checkout=$B" || { _urt_cleanup; return 1; }
  _urt_cleanup
}
# A FAILED TICK IS COUNTED WHILE AN UPDATE WAITS: `cel steward failed` is the
# unit's counter. It is not a command the switch holds back, and it never waits.
test_update_rt_wait_failed_tick_is_counted() {
  URT_SEAM=1 _urt_fixture || { _urt_cleanup; return 1; }
  _urt_update_waits_behind_a_tick || { _urt_finish_update; _urt_cleanup; return 1; }
  local out rc=0
  out="$(URT_TICK_GATE= "$ROOT/bin/cel" steward failed "$T/steward-failures" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "steward failed during the wait: $out"; _urt_finish_update; _urt_cleanup; return 1; }
  assert_eq "$(grep -c skipped <<<"$out" || true)" 0 || { echo "steward failed was skipped: $out"; _urt_finish_update; _urt_cleanup; return 1; }
  assert_eq "$(cat "$T/steward-failures" 2>/dev/null)" 1 || { echo "the failed tick was not counted"; _urt_finish_update; _urt_cleanup; return 1; }
  _urt_finish_update
  assert_eq "$(cat "$T/update.rc" 2>/dev/null)" 0 || { cat "$T/update.out"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# A SKEW THAT LASTS IS NAMED ONCE (backlog b58): when the checkout and the
# runtime stay apart for 15 minutes, a refused tick sends root one plain
# warning saying why - not again while the cause is the same, again when it
# changes, and afresh for the next skew once this one has cleared. The
# failed-tick count's own notice, which cannot say why, stays quiet.
test_update_rt_a_skew_over_15_minutes_warns_root_once_naming_why() {
  _urt_fixture || { _urt_cleanup; return 1; }
  source "$_URT_REPO/lib/steward_timer.sh"
  _steward_timer_send() { printf '%s|%s\n' "$1" "$2" >>"$T/notices"; }
  _urt_tick_at() { # <now> -> 0 when the tick was refused
    ! ( CEL_RT_NOW="$1" rt_check_version steward ) >/dev/null 2>&1
  }
  _urt_notices() { if [ -e "$T/notices" ]; then grep -c . "$T/notices"; else echo 0; fi; }
  local now dummy C
  now="$(date +%s)"
  git -C "$ROOT" reset -q --hard "$B" # moved by hand, with no cel update
  _urt_tick_at "$now" && _urt_tick_at $((now + 600)) || { echo "a skewed tick ran"; _urt_cleanup; return 1; }
  cmd_steward_failed "$T/fails"; cmd_steward_failed "$T/fails"; cmd_steward_failed "$T/fails"
  assert_eq "$(_urt_notices)" 0 || { cat "$T/notices"; _urt_cleanup; return 1; }
  _urt_tick_at $((now + 960))
  assert_eq "$(_urt_notices)" 1 || { cat "$T/notices" 2>/dev/null; _urt_cleanup; return 1; }
  assert_contains "$(cat "$T/notices")" "runtime-skew-${A:0:12}-${B:0:12}|steward: no tick has run for 16 minutes" || { cat "$T/notices"; _urt_cleanup; return 1; }
  assert_contains "$(cat "$T/notices")" "no cel update is running" || { cat "$T/notices"; _urt_cleanup; return 1; }
  _urt_tick_at $((now + 1260))
  assert_eq "$(_urt_notices)" 1 || { echo "repeated while unchanged"; cat "$T/notices"; _urt_cleanup; return 1; }
  # a cel update of this plane starts: a new cause, named
  bash -c 'sleep 30; :' "$ROOT/bin/cel" update &
  dummy=$!
  sleep 0.3
  _urt_tick_at $((now + 1500))
  kill "$dummy" 2>/dev/null || true; wait "$dummy" 2>/dev/null || true
  assert_eq "$(_urt_notices)" 2 || { cat "$T/notices"; _urt_cleanup; return 1; }
  assert_contains "$(tail -1 "$T/notices")" "cel update (pid $dummy" || { cat "$T/notices"; _urt_cleanup; return 1; }
  # it clears: the runtime catches up and the steward runs again
  rt_ensure >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  ( CEL_RT_NOW=$((now + 1600)) rt_check_version steward ) || { echo "a tick was refused once the two matched"; _urt_cleanup; return 1; }
  # the next skew is warned about afresh: a commit that does not build,
  # checked out by hand, names its build's failure
  printf 'x\n' >"$ROOT/rust/BREAK"
  git -C "$ROOT" add -A; git -C "$ROOT" commit -qm 'does not build'
  C="$(git -C "$ROOT" rev-parse HEAD)"
  ! rt_ensure >/dev/null 2>&1 || { echo "a broken commit built"; _urt_cleanup; return 1; }
  _urt_tick_at $((now + 1700)); _urt_tick_at $((now + 2700))
  assert_eq "$(_urt_notices)" 3 || { cat "$T/notices"; _urt_cleanup; return 1; }
  assert_contains "$(tail -1 "$T/notices")" "runtime-skew-${B:0:12}-${C:0:12}|" || { cat "$T/notices"; _urt_cleanup; return 1; }
  assert_contains "$(tail -1 "$T/notices")" "the runtime build for ${C:0:12} failed" || { cat "$T/notices"; _urt_cleanup; return 1; }
  assert_contains "$(tail -1 "$T/notices")" 'cannot find value `boom`' || { cat "$T/notices"; _urt_cleanup; return 1; }
  _urt_cleanup
}

test_update_rt_rollback_switches_without_rebuilding() {
  _urt_fixture || { _urt_cleanup; return 1; }
  cmd_update >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$B" || { _urt_cleanup; return 1; }
  local n out rc=0
  n="$(_urt_builds)"
  out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$A" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$A" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_builds)" "$n" || { echo "rollback ran cargo"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# A rollback to a build of the same mailbox protocol gives a switched workspace's closed mail files (mode 000) back the
# mode an older build reads them with: a build from before closed files opens them with a plain open, which fails. The
# mailbox, archive and cursor go to 0444 with their bytes unchanged; another workspace's writable mailbox is left alone;
# the workspace's name is said. A rollback with nothing closed says nothing about closed mail files.
test_update_rt_rollback_gives_closed_mail_files_back_the_mode_an_older_build_reads() {
  _urt_fixture || { _urt_cleanup; return 1; }
  local f="$ROOT/rust/crates/cel-format/src/build.rs" I="$T/inbox" old new out n
  export CEL_INBOX_DIR="$I"; mkdir -p "${f%/*}" "$I" "$CEL_UPDATE_DIR"
  git -C "$ROOT" reset -q --hard v0.2.0
  printf 'pub const MAILBOX_PROTOCOL: u32 = 2;\n' >"$f"
  git -C "$ROOT" add -A; git -C "$ROOT" commit -qm "protocol 2, older"
  old="$(git -C "$ROOT" rev-parse HEAD)"
  printf 'pub const MAILBOX_PROTOCOL: u32 = 2;\n// newer\n' >"$f"
  git -C "$ROOT" add -A; git -C "$ROOT" commit -qm "protocol 2, newer"
  new="$(git -C "$ROOT" rev-parse HEAD)"
  rt_ensure >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  printf '{}\n' >"$I/widget.jsonl"; printf '{}\n' >"$I/widget.archive.jsonl"; printf '{}\n' >"$I/widget.ana.cursor"
  printf '{}\n' >"$I/alpha.jsonl"
  chmod 000 "$I/widget.jsonl" "$I/widget.archive.jsonl" "$I/widget.ana.cursor"
  chmod 0644 "$I/alpha.jsonl"
  printf '%s\n' "$old" >"$CEL_UPDATE_DIR/previous"
  out="$(cmd_update --rollback 2>&1)" || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$old" || { _urt_cleanup; return 1; }
  for n in widget.jsonl widget.archive.jsonl widget.ana.cursor; do
    assert_eq "$(stat -c %a "$I/$n")" 444 "$n is 0444 after the rollback" || { echo "$out"; _urt_cleanup; return 1; }
    assert_eq "$(cat "$I/$n")" "{}" "$n keeps its bytes" || { _urt_cleanup; return 1; }
  done
  assert_eq "$(stat -c %a "$I/alpha.jsonl")" 644 "another workspace's writable mailbox is left alone" || { _urt_cleanup; return 1; }
  assert_contains "$out" "widget" || { echo "$out"; _urt_cleanup; return 1; }
  # with nothing closed the rollback says nothing about closed mail files
  chmod 0444 "$I/widget.jsonl" "$I/widget.archive.jsonl" "$I/widget.ana.cursor"
  git -C "$ROOT" reset -q --hard "$new"
  printf '%s\n' "$old" >"$CEL_UPDATE_DIR/previous"
  out="$(cmd_update --rollback 2>&1)" || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$old" || { _urt_cleanup; return 1; }
  case "$out" in *"closed mail"*) echo "said about closed mail files with none closed: $out"; _urt_cleanup; return 1 ;; esac
  _urt_cleanup
}

# A rollback killed right after the move leaves the older build in place, and that build has no code to open a closed
# file: so the files were already opened when the plane moved.
test_update_rt_a_rollback_killed_after_the_move_leaves_no_closed_mail_file() {
  _urt_fixture || { _urt_cleanup; return 1; }
  local f="$ROOT/rust/crates/cel-format/src/build.rs" I="$T/inbox" old rc=0 n
  export CEL_INBOX_DIR="$I"; mkdir -p "${f%/*}" "$I" "$CEL_UPDATE_DIR"
  git -C "$ROOT" reset -q --hard v0.2.0
  printf 'pub const MAILBOX_PROTOCOL: u32 = 2;\n' >"$f"
  git -C "$ROOT" add -A; git -C "$ROOT" commit -qm "protocol 2, older"
  old="$(git -C "$ROOT" rev-parse HEAD)"
  printf 'pub const MAILBOX_PROTOCOL: u32 = 2;\n// newer\n' >"$f"
  git -C "$ROOT" add -A; git -C "$ROOT" commit -qm "protocol 2, newer"
  rt_ensure >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  printf '%s\n' "$old" >"$CEL_UPDATE_DIR/previous"
  for n in widget.jsonl widget.archive.jsonl widget.ana.cursor; do printf '{}\n' >"$I/$n"; chmod 000 "$I/$n"; done
  ( eval "_urt_real_move() $(declare -f _update_move | tail -n +2)"
    _update_move() { _urt_real_move "$@"; exit 9; } # killed right after it
    cmd_update --rollback ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 9 || { _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$old" || { _urt_cleanup; return 1; }
  for n in widget.jsonl widget.archive.jsonl widget.ana.cursor; do
    assert_eq "$(stat -c %a "$I/$n")" 444 "$n is open to the older build" || { _urt_cleanup; return 1; }
  done
  _urt_cleanup
}

# A build of an older mailbox protocol would show a switched workspace's sealed files as its mail: it is not rolled back
# to until that mail is in the files again. A build that reads the store is.
test_update_rt_rollback_stops_before_a_build_that_cannot_read_a_switched_workspaces_mail() {
  _urt_fixture || { _urt_cleanup; return 1; }
  local f="$ROOT/rust/crates/cel-format/src/build.rs" I="$T/inbox" old new p out rc
  export CEL_INBOX_DIR="$I"; mkdir -p "${f%/*}" "$I" "$CEL_UPDATE_DIR"
  git -C "$ROOT" reset -q --hard v0.2.0
  for p in 1 2; do
    mkdir -p "${f%/*}"; printf 'pub const MAILBOX_PROTOCOL: u32 = %s;\n' "$p" >"$f"
    git -C "$ROOT" add -A; git -C "$ROOT" commit -qm "protocol $p"
    [ "$p" = 2 ] || old="$(git -C "$ROOT" rev-parse HEAD)"
  done
  new="$(git -C "$ROOT" rev-parse HEAD)"
  rt_ensure >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  printf '{}\n' >"$I/widget.jsonl"; printf '{}\n' >"$I/alpha.jsonl"; printf '{}\n' >"$I/widget.archive.jsonl"
  chmod 0444 "$I/widget.jsonl" "$I/widget.archive.jsonl"
  printf '%s\n' "$old" >"$CEL_UPDATE_DIR/previous"
  rc=0; out="$(cmd_update --rollback 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "rolled back: $out"; _urt_cleanup; return 1; }
  assert_contains "$out" "the mail files of widget are sealed" || { _urt_cleanup; return 1; }
  assert_contains "$out" "cel store back widget; then roll back" || { _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$new" || { _urt_cleanup; return 1; }
  # in the box's own folder while the caller names another; through a link; and with this build's protocol unreadable
  local own="${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox" how
  chmod 0644 "$I/widget.jsonl"; mkdir -p "$own"
  printf '{}\n' >"$T/kept.jsonl"; chmod 0444 "$T/kept.jsonl"
  for how in own link unread; do
    case "$how" in
      own) cp -p "$T/kept.jsonl" "$own/gadget.jsonl" ;;
      link) ln -s "$T/kept.jsonl" "$I/gadget.jsonl" ;;
      unread) cp -p "$T/kept.jsonl" "$I/gadget.jsonl"; : >"$f" ;;
    esac
    out="$(_update_mail_before_rollback "$old" 2>&1)" && { echo "$how: went on"; _urt_cleanup; return 1; }
    assert_contains "$out" "cel store back gadget; then roll back" || { _urt_cleanup; return 1; }
    rm -f "$own/gadget.jsonl" "$I/gadget.jsonl"; git -C "$ROOT" checkout -q -- "$f"
  done
  chmod 0644 "$I/widget.jsonl" "$I/widget.archive.jsonl"
  out="$(cmd_update --rollback 2>&1)" || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$old" || { _urt_cleanup; return 1; }
  # from one build that reads the store to another, with a workspace in it
  git -C "$ROOT" reset -q --hard "$new"; _urt_commit 0.4.0
  chmod 0444 "$I/widget.jsonl"; printf '%s\n' "$new" >"$CEL_UPDATE_DIR/previous"
  out="$(cmd_update --rollback 2>&1)" || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$new" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# The way back is recorded before the plane moves: an update killed right
# after the move still rolls back to the commit it came from, never to the
# one before the update before it.
test_update_rt_an_update_killed_after_the_move_rolls_back_one_update() {
  _urt_fixture || { _urt_cleanup; return 1; }
  cmd_update >/dev/null 2>&1 || { _urt_cleanup; return 1; } # A -> B
  git -C "$ROOT" checkout -q main 2>/dev/null || true
  _urt_commit 0.3.0
  local C rc=0 out
  C="$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$ROOT" push -q origin main --tags
  git -C "$ROOT" reset -q --hard "$B"
  ( eval "_urt_real_move() $(declare -f _update_move | tail -n +2)"
    _update_move() { _urt_real_move "$@"; exit 9; } # killed right after it
    cmd_update ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 9 || { _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD) $(_urt_current)" "$C $C" || { _urt_cleanup; return 1; }
  out="$(cmd_update --rollback 2>&1)" || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$B" || { echo "rolled back past the update it undoes"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$B" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

test_update_rt_rollback_rebuilds_only_a_pruned_folder() {
  _urt_fixture || { _urt_cleanup; return 1; }
  cmd_update >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  rm -rf "${XDG_DATA_HOME:?}/cel/bin/$A"
  local n
  n="$(_urt_builds)"
  cmd_update --rollback >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$A" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_builds)" "$((n + 1))" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

test_update_rt_up_to_date_box_gets_its_missing_runtime() {
  _urt_fixture || { _urt_cleanup; return 1; }
  git -C "$ROOT" reset -q --hard v0.2.0
  rm -rf "${XDG_DATA_HOME:?}/cel/bin"
  cmd_update >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$B" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

test_update_rt_keeps_five_folders_and_gc_prunes_the_cache_behind_them() {
  _urt_fixture || { _urt_cleanup; return 1; }
  local i c target="$XDG_CACHE_HOME/cel/target"
  mkdir -p "$target/x86_64-unknown-linux-musl/release/deps"
  : >"$target/x86_64-unknown-linux-musl/release/deps/libold-1.rlib"
  touch -d '2 days ago' "$target/x86_64-unknown-linux-musl/release/deps/libold-1.rlib"
  # nothing is pruned before five installs exist
  assert_eq "$(rt_gc_target 0)" "" || { _urt_cleanup; return 1; }
  for i in 3 4 5 6 7 8; do
    _urt_commit "0.$i.0"
    rt_ensure >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  done
  c="$(git -C "$ROOT" rev-parse HEAD)"
  assert_eq "$(_urt_current)" "$c" || { _urt_cleanup; return 1; }
  assert_eq "$(rt_folders | grep -c .)" 5 || { ls "$XDG_DATA_HOME/cel/bin"; _urt_cleanup; return 1; }
  [ ! -e "$XDG_DATA_HOME/cel/bin/$A" ] || { echo "the oldest folder was kept"; _urt_cleanup; return 1; }
  # a dry run names it and removes nothing; the real pass removes only what
  # predates the oldest kept install
  assert_contains "$(rt_gc_target 1)" "1 entries older than the last 5 runtime installs would be removed" || { _urt_cleanup; return 1; }
  [ -e "$target/x86_64-unknown-linux-musl/release/deps/libold-1.rlib" ] || { _urt_cleanup; return 1; }
  # a reviewer's shared target (lib/run.sh _run_reviewer_cargo_target) is not
  # this cache: as old, it survives
  local rv="$XDG_CACHE_HOME/cel/target-review-x/debug/deps"
  mkdir -p "$rv"; : >"$rv/libold-1.rlib"; touch -d '2 days ago' "$rv/libold-1.rlib"
  rt_gc_target 0 >/dev/null
  [ ! -e "$target/x86_64-unknown-linux-musl/release/deps/libold-1.rlib" ] || { echo "old cache entry kept"; _urt_cleanup; return 1; }
  [ -x "$target/x86_64-unknown-linux-musl/release/cel" ] || { echo "gc removed a final binary"; _urt_cleanup; return 1; }
  [ -e "$rv/libold-1.rlib" ] || { echo "gc pruned a reviewer's shared cargo target"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# A box without cargo must still update while nothing is ported: the code it
# updates to is what `cel setup` uses to install the toolchain.
_urt_no_cargo() { # -> a PATH and HOME under which no cargo can be found
  export CARGO_HOME="$T/no-cargo-home" # explicit, so the passwd home's cargo (lib/rustenv.sh) is not what is found
  rm -f "$T/bin/cargo"
  mkdir -p "$T/home"
  export HOME="$T/home" PATH="/usr/bin:/bin"
}

test_update_rt_without_cargo_updates_and_warns_while_nothing_is_ported() {
  _urt_fixture || { _urt_cleanup; return 1; }
  local keep_home="$HOME" keep_path="$PATH" out rc=0
  RT_PORTED=() # the rule for a table with nothing in it
  _urt_no_cargo
  out="$(cmd_update 2>&1)" || rc=$?
  HOME="$keep_home" PATH="$keep_path"
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$B" || { _urt_cleanup; return 1; }
  assert_contains "$out" "runtime not built: cargo not found, run cel setup" || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$A" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

test_update_rt_without_cargo_fails_and_resets_once_a_command_is_ported() {
  _urt_fixture || { _urt_cleanup; return 1; }
  local keep_home="$HOME" keep_path="$PATH" out rc=0
  RT_PORTED=("rtprobe")
  _urt_no_cargo
  out="$(cmd_update 2>&1)" || rc=$?
  HOME="$keep_home" PATH="$keep_path"
  assert_eq "$rc" 1 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$A" || { _urt_cleanup; return 1; }
  assert_contains "$out" "cargo not found: run cel setup" || { echo "$out"; _urt_cleanup; return 1; }
  assert_contains "$out" "nothing moved" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$A" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# --- the build cache across checkouts (the real cargo) ---

# THE CACHE `cel update` BUILDS INTO IS NOT ITS ALONE: the suite builds
# whichever checkout runs it into the same folder (a reviewer's at an old PR
# head, a worker's), and anyone may build a `git archive` there by hand. These
# tests build the real, tiny workspace of tests/lib/cargo-ws.sh with the real
# cargo:
#   v0.3.0 (O)  state comm
#   v0.4.0 (P)  state start_time   <- the plane, built
#   v0.5.0 (C)  no Rust change     <- what cel update pulls
#   W           P in state wip: a worker's checkout
source "${BASH_SOURCE[0]%/*}/lib/cargo-ws.sh" # beside this file, whatever CEL_ROOT names
_urt_cargo_fixture() { # -> as _urt_fixture, plus O P C W; the plane at P with its runtime built
  _urt_fixture || return 1
  rm -f "$T/bin/cargo"
  cargo_ws_env || return 1
  rm -rf "$ROOT/rust"
  cargo_ws_write "$ROOT/rust" comm || return 1
  _urt_commit 0.3.0; O="$(git -C "$ROOT" rev-parse HEAD)"
  cargo_ws_write "$ROOT/rust" start_time || return 1
  _urt_commit 0.4.0; P="$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$ROOT" checkout -q -b wip
  cargo_ws_write "$ROOT/rust" wip || return 1
  git -C "$ROOT" commit -qam wip; W="$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$ROOT" checkout -q main
  _urt_commit 0.5.0; C="$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$ROOT" push -q origin --tags
  git -C "$ROOT" reset -q --hard v0.4.0
  rt_ensure >/dev/null 2>&1 || { rt_build; return 1; }
  assert_eq "$("$XDG_DATA_HOME/cel/bin/current/cel")" "cel $P start_time"
}
# Another checkout of the plane's repo at <commit>, made now, built into the
# plane's cache as tests/run.sh built every checkout it ran in: the runtime's
# own cargo build, by plain cargo (or by <runner>).
_urt_other_build() { # <commit> [runner]
  rm -rf "$T/other"
  git clone -q "$ROOT" "$T/other" && git -C "$T/other" checkout -q --detach "$1" || return 1
  ( cd "$T/other/rust" && CEL_BUILD_COMMIT="$1" CARGO_TARGET_DIR="$XDG_CACHE_HOME/cel/target" \
      "${2:-cargo}" build --quiet --release --locked --target x86_64-unknown-linux-musl --manifest-path Cargo.toml )
}
_urt_proc_rlib() { stat -c '%i %y' "$XDG_CACHE_HOME"/cel/target/x86_64-unknown-linux-musl/release/deps/libcel_proc-*.rlib; }

# 9f925aa: the checkout from before Proc::start_time compiled cel-proc last,
# after the plane's files were written, so cargo took that rlib for the
# plane's; the binaries, compiled again for the new commit, called a method it
# lacks, and the update rolled back.
test_update_rt_a_build_from_another_checkout_does_not_fail_the_update() {
  _urt_cargo_fixture || { _urt_cleanup; return 1; }
  _urt_other_build "$O" || { _urt_cleanup; return 1; }
  local out rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$C" || { _urt_cleanup; return 1; }
  assert_eq "$("$XDG_DATA_HOME/cel/bin/current/cel")" "cel $C start_time" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# The quiet case: a worker's cel-proc has the same methods, so everything
# links - and without the fence the installed runtime ran the worker's code.
test_update_rt_never_installs_another_checkouts_crates() {
  _urt_cargo_fixture || { _urt_cleanup; return 1; }
  _urt_other_build "$W" || { _urt_cleanup; return 1; }
  cmd_update >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  assert_eq "$("$XDG_DATA_HOME/cel/bin/current/cel")" "cel $C start_time" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# The fence costs nothing while one checkout builds: the plane's rebuild of the
# same commit compiles nothing. A checkout that builds through rt_cargo, as the
# suite does now, records itself, and the plane's next build replaces its
# crates.
test_update_rt_cache_recompiles_only_after_another_checkout_built() {
  _urt_cargo_fixture || { _urt_cleanup; return 1; }
  local before
  before="$(_urt_proc_rlib)"
  rt_build || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_proc_rlib)" "$before" || { echo "the same checkout's rebuild compiled cel-proc again"; _urt_cleanup; return 1; }
  _urt_other_build "$W" rt_cargo || { _urt_cleanup; return 1; }
  assert_eq "$(cat "$XDG_CACHE_HOME/cel/target/.cel-checkout")" "$(cd "$T/other/rust" && pwd -P)"$'\n'"$W" || { _urt_cleanup; return 1; }
  cmd_update >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  assert_eq "$("$XDG_DATA_HOME/cel/bin/current/cel")" "cel $C start_time" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# A checkout put back at the same path with old mtimes (cp -p, rsync -a, an
# archive) and another commit: the path is the recorded one, and cargo sees
# files older than its last compile. The commit is not, so the workspace's
# crates are compiled again from what is there now. (`cel update` builds from
# its own copy, rt_src_dir; the suite builds a checkout in place, like this.)
_urt_plane_build() {
  ( cd "$ROOT/rust" && CEL_BUILD_COMMIT="$(git -C "$ROOT" rev-parse HEAD)" CARGO_TARGET_DIR="$XDG_CACHE_HOME/cel/target" \
      rt_cargo build --quiet --release --locked --target x86_64-unknown-linux-musl --manifest-path Cargo.toml )
}
test_update_rt_cache_recompiles_a_same_path_checkout_at_another_commit() {
  _urt_cargo_fixture || { _urt_cleanup; return 1; }
  _urt_plane_build || { _urt_cleanup; return 1; }
  git -C "$ROOT" checkout -q --detach "$W"
  find "$ROOT/rust" -type f -exec touch -d '1 hour ago' {} +
  _urt_plane_build || { _urt_cleanup; return 1; }
  assert_eq "$("$XDG_CACHE_HOME/cel/target/x86_64-unknown-linux-musl/release/cel")" "cel $W wip" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# THE FOLDER'S LOCK ENDS WITH THE BUILD, not with whatever the build started: a
# test that leaves a child running (a server, a sleep) must not keep every
# later build of the folder waiting.
test_update_rt_cache_lock_is_not_held_by_a_child_the_build_leaves() {
  local d rc=0
  d="$(mktemp -d)"; mkdir -p "$d/bin" "$d/ws"
  cat >"$d/bin/cargo" <<'EOS'
#!/usr/bin/env bash
[ "$1" != locate-project ] || { printf '%s/Cargo.toml\n' "$PWD"; exit 0; }
sleep 30 </dev/null >/dev/null 2>&1 &
printf '%s\n' "$!" >"$CHILD_PID"
EOS
  chmod +x "$d/bin/cargo"
  ( cd "$d/ws" && PATH="$d/bin:$PATH" CARGO_TARGET_DIR="$d/target" CHILD_PID="$d/child" rt_cargo test ) || { rm -rf "$d"; return 1; }
  flock -n "$d/target/.cel-checkout.lock" true || rc=$?
  kill "$(cat "$d/child")" 2>/dev/null
  rm -rf "$d"
  assert_eq "$rc" 0 || { echo "a child the build left holds the folder's lock"; return 1; }
}

# A fake cargo that records what it ran, in a folder of its own. -> D (the
# folder: bin/, ws/, target/, ran)
_urt_lock_fixture() {
  D="$(mktemp -d)" && D="$(cd "$D" && pwd -P)"
  mkdir -p "$D/bin" "$D/ws" "$D/target"
  cat >"$D/bin/cargo" <<EOS
#!/usr/bin/env bash
[ "\$1" != locate-project ] || { printf '%s/Cargo.toml\n' "\$PWD"; exit 0; }
printf '%s\n' "\$*" >>'$D/ran'
EOS
  chmod +x "$D/bin/cargo"
  : >"$D/target/.cel-checkout.lock"
}

# THE CALLER'S LOCK IS KNOWN BY THE FILE, not by its name: a caller that took
# it through another name for the same file (a hard link) holds the same
# lock, and waiting for it is the same deadlock.
test_update_rt_cache_lock_a_caller_holds_under_another_name_is_not_waited_for() {
  _urt_lock_fixture
  ln "$D/target/.cel-checkout.lock" "$D/alias.lock"
  local rc=0
  ( exec {fd}>>"$D/alias.lock" && flock "$fd" || exit 1
    cd "$D/ws" && PATH="$D/bin:$PATH" CARGO_TARGET_DIR="$D/target" CEL_RT_CARGO_LOCK_WAIT=600 \
      timeout 20 bash -c '. "$1" && rt_cargo test' _ "$_URT_REPO/lib/rt.sh" ) || rc=$?
  assert_eq "$rc" 0 || { echo "rt_cargo waited for the lock its caller holds through a hard link"; rm -rf "$D"; return 1; }
  assert_eq "$(cat "$D/ran")" test || { rm -rf "$D"; return 1; }
  rm -rf "$D"
}

# A BUILD THAT HANGS MUST NOT HOLD THE FOLDER, and with it the build slot,
# cel update and every ported command, forever: the wait is bounded
# (CEL_RT_CARGO_LOCK_WAIT seconds, 30 minutes by default) and its end says
# who holds the lock.
test_update_rt_cache_lock_wait_is_bounded_and_names_the_holder() {
  _urt_lock_fixture
  flock -o "$D/target/.cel-checkout.lock" sleep 60 </dev/null >/dev/null 2>&1 &
  local holder=$! out rc=0 t0
  sleep 0.5
  t0=$SECONDS
  out="$(cd "$D/ws" && PATH="$D/bin:$PATH" CARGO_TARGET_DIR="$D/target" CEL_RT_CARGO_LOCK_WAIT=2 \
    timeout 20 bash -c '. "$1" && rt_cargo test' _ "$_URT_REPO/lib/rt.sh" 2>&1)" || rc=$?
  local took=$((SECONDS - t0))
  pkill -P "$holder" 2>/dev/null || true; kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || { echo "rc=$rc: the wait was not bounded"; rm -rf "$D"; return 1; }
  [ "$took" -le 10 ] || { echo "gave up after ${took}s"; rm -rf "$D"; return 1; }
  [ ! -e "$D/ran" ] || { echo "cargo ran without the lock"; rm -rf "$D"; return 1; }
  assert_contains "$out" "$D/target" || { rm -rf "$D"; return 1; }
  assert_contains "$out" "sleep 60" || { echo "the holder's command is not named"; rm -rf "$D"; return 1; }
  assert_contains "$out" "CEL_RT_CARGO_LOCK_WAIT" || { rm -rf "$D"; return 1; }
  rm -rf "$D"
}

# --- the reconcile pass ---

# The box's four disk timers with the drop-ins the retired Python installer
# left, that controller's wrapper, a gateway key, and a stub systemctl that
# logs argv and reports the sandbox units enabled and active once
# `enable --now` ran (until `disable --now`).
_urt_disk_box() {
  export CEL_SYSTEMD_DIR="$T/units" URT_SYSTEMCTL_LOG="$T/systemctl.log" URT_STATE="$T"
  mkdir -p "$CEL_SYSTEMD_DIR" "$HOME/.local/bin" "$XDG_DATA_HOME/cel/gateway"
  printf 'gw-key\n' >"$XDG_DATA_HOME/cel/gateway/api-key"
  : >"$URT_SYSTEMCTL_LOG"
  cat >"$T/bin/systemctl" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$URT_SYSTEMCTL_LOG"
case "$*" in
  *is-active*) if [ -e "$URT_STATE/started" ]; then echo active; else echo inactive; exit 3; fi ;;
  *is-enabled*) if [ -e "$URT_STATE/started" ]; then echo enabled; else echo disabled; exit 1; fi ;;
  *'disable --now'*) rm -f "$URT_STATE/started" ;;
  *'enable --now'*) : >"$URT_STATE/started" ;;
esac
exit 0
EOS
  chmod +x "$T/bin/systemctl"
  printf '#!/bin/sh\n' >"$HOME/.local/bin/cel-disk-headroom"
  chmod +x "$HOME/.local/bin/cel-disk-headroom"
  local pair u
  for pair in $DISK_UNITS; do
    u="${pair%%:*}"
    printf '[Service]\nType=oneshot\n' >"$CEL_SYSTEMD_DIR/$u.service"
    mkdir -p "$CEL_SYSTEMD_DIR/$u.service.d"
    disk_unit_dropin_python "${pair#*:}" >"$CEL_SYSTEMD_DIR/$u.service.d/$DISK_DROPIN"
  done
}
_urt_dropins_on_cel_disk() {
  local pair
  for pair in $DISK_UNITS; do
    grep -qx "ExecStart=%h/.local/share/cel/bin/current/cel disk ${pair#*:}" \
      "$CEL_SYSTEMD_DIR/${pair%%:*}.service.d/$DISK_DROPIN" \
      || { echo "${pair%%:*} does not run cel disk:"; cat "$CEL_SYSTEMD_DIR/${pair%%:*}.service.d/$DISK_DROPIN"; return 1; }
  done
}
# Every file the pass may write, with its inode and mtime: a rewrite of
# identical bytes still shows.
_urt_state() { find "$CEL_SYSTEMD_DIR" "$XDG_DATA_HOME/cel" -printf '%p %i %T@ %m\n' | sort; }
# How often <unit> was restarted, by either verb.
_urt_restarts() { grep -Ecx -- "--user (try-)?restart $1" "$URT_SYSTEMCTL_LOG" || true; }
_urt_stamp() { cat "$XDG_DATA_HOME/cel/bin/.units-runtime" 2>/dev/null; }
# A commit on the checkout that brings the sandbox units -> its sha.
_urt_sandbox_commit() {
  mkdir -p "$ROOT/systemd"
  cp "$_URT_REPO"/systemd/cel-sandbox-proxy.service "$_URT_REPO"/systemd/cel-sandbox-lifecycle.service "$ROOT/systemd/"
  git -C "$ROOT" add -A
  git -C "$ROOT" commit -qm 'the sandbox units'
  git -C "$ROOT" rev-parse HEAD
}

# The box after an update that pulled `cel disk` but ran the code from before
# it: nothing left to pull, `current` has `cel disk`, the drop-ins still run
# Python. The next update moves them - under bin/cel's pipefail, where
# `cel disk` prints its usage and exits 2.
test_update_rt_nothing_to_pull_still_moves_python_dropins_to_cel_disk() {
  _urt_fixture || { _urt_cleanup; return 1; }
  git -C "$ROOT" reset -q --hard v0.2.0
  rt_ensure >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  _urt_disk_box
  local out rc=0
  out="$(set -o pipefail; cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_contains "$out" "Celestial is current at v0.2.0" || { echo "$out"; _urt_cleanup; return 1; }
  _urt_dropins_on_cel_disk || { echo "$out"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# A step the pulled commit adds to the pass runs in the update that pulls it:
# the pass is the new bin/cel's (`cel update --reconcile`), not the code this
# process loaded before the pull.
test_update_rt_a_step_the_pull_adds_runs_in_the_same_update() {
  _urt_fixture || { _urt_cleanup; return 1; }
  export URT_MARK="$T/mark"
  git -C "$ROOT" reset -q --hard v0.2.0
  mkdir -p "$ROOT/bin"
  cp "$_URT_REPO/bin/cel" "$ROOT/bin/cel"
  cp -R "$_URT_REPO/lib" "$ROOT/lib"
  awk '{print} /^  _update_disk_units /{print "  printf '"'"'new step: runtime %s\\n'"'"' \"$(rt_runtime_commit)\" >>\"$URT_MARK\""}' \
    "$_URT_REPO/lib/update.sh" >"$ROOT/lib/update.sh"
  grep -q URT_MARK "$ROOT/lib/update.sh" || { echo "the fixture step was not added"; _urt_cleanup; return 1; }
  _urt_commit 0.3.0
  local c; c="$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$ROOT" push -q origin main --tags
  git -C "$ROOT" reset -q --hard v0.1.0
  local out rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$c" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$c" || { _urt_cleanup; return 1; }
  assert_eq "$(cat "$URT_MARK" 2>/dev/null)" "new step: runtime $c" || { echo "$out"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# The pass converges: the first one after a switch installs and starts what
# it must; the second, with nothing changed, writes nothing and restarts
# nothing.
test_update_rt_reconcile_twice_changes_nothing_the_second_time() {
  _urt_fixture || { _urt_cleanup; return 1; }
  _urt_disk_box
  local c out rc=0 before
  c="$(_urt_sandbox_commit)"
  out="$(cmd_update --reconcile 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$c" || { _urt_cleanup; return 1; }
  _urt_dropins_on_cel_disk || { _urt_cleanup; return 1; }
  cmp -s "$ROOT/systemd/cel-sandbox-proxy.service" "$CEL_SYSTEMD_DIR/cel-sandbox-proxy.service" || { echo "sandbox units not installed"; _urt_cleanup; return 1; }
  grep -q -- '--user enable --now cel-sandbox-proxy.service cel-sandbox-lifecycle.service' "$URT_SYSTEMCTL_LOG" \
    || { echo "sandbox units not started:"; cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  # started by this pass, so already on `current`: no restart on top
  assert_eq "$(_urt_restarts cel-sandbox-proxy.service)" 0 || { cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_stamp)" "$c" || { _urt_cleanup; return 1; }
  before="$(_urt_state)"
  : >"$URT_SYSTEMCTL_LOG"
  rc=0; out="$(cmd_update --reconcile 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_state)" "$before" || { echo "the second pass rewrote something"; _urt_cleanup; return 1; }
  if grep -Eq -- '(^| )(restart|try-restart|reload|daemon-reload|start|stop|enable|disable)( |$)' "$URT_SYSTEMCTL_LOG"; then
    echo "the second pass acted on units:"; cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1
  fi
  assert_eq "$(_urt_builds)" 2 || { echo "the second pass built"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# Staleness is the box's state, not this run's: an update that died right
# after the switch left the units on the old runtime, and the next update -
# with nothing to pull - restarts them, once.
test_update_rt_units_left_on_an_old_runtime_are_restarted_once_by_the_next_update() {
  _urt_fixture || { _urt_cleanup; return 1; }
  _urt_disk_box
  git -C "$ROOT" reset -q --hard v0.2.0
  local c1 c2 out rc=0
  c1="$(_urt_sandbox_commit)"
  cmd_update >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_stamp)" "$c1" || { _urt_cleanup; return 1; }
  printf 'x\n' >"$ROOT/later"
  git -C "$ROOT" add -A
  git -C "$ROOT" commit -qm later
  c2="$(git -C "$ROOT" rev-parse HEAD)"
  rt_ensure >/dev/null 2>&1 || { _urt_cleanup; return 1; } # ...and the update died here
  assert_eq "$(_urt_current)" "$c2" || { _urt_cleanup; return 1; }
  : >"$URT_SYSTEMCTL_LOG"
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_contains "$out" "Celestial is current at v0.2.0" || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_restarts cel-sandbox-proxy.service)" 1 || { cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_restarts cel-sandbox-lifecycle.service)" 1 || { cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_stamp)" "$c2" || { _urt_cleanup; return 1; }
  : >"$URT_SYSTEMCTL_LOG"
  cmd_update >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_restarts cel-sandbox-proxy.service)" 0 || { cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# A pull that both moves `current` and changes the proxy's unit restarts the
# running proxy once, not once for the unit and again for the runtime.
test_update_rt_a_pull_that_changes_the_proxy_unit_restarts_it_once() {
  _urt_fixture || { _urt_cleanup; return 1; }
  _urt_disk_box
  git -C "$ROOT" reset -q --hard v0.2.0
  local c1 c2 out rc=0
  c1="$(_urt_sandbox_commit)"
  cmd_update >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  printf '# a changed unit\n' >>"$ROOT/systemd/cel-sandbox-proxy.service"
  _urt_commit 0.3.0
  c2="$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$ROOT" push -q origin main --tags
  git -C "$ROOT" reset -q --hard "$c1"
  : >"$URT_SYSTEMCTL_LOG"
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$c2" || { _urt_cleanup; return 1; }
  cmp -s "$ROOT/systemd/cel-sandbox-proxy.service" "$CEL_SYSTEMD_DIR/cel-sandbox-proxy.service" || { echo "proxy unit not rewritten"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_restarts cel-sandbox-proxy.service)" 1 || { cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_restarts cel-sandbox-lifecycle.service)" 1 || { cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# A pulled bin/cel that cannot run the pass (broken, or from before
# --reconcile) does not leave the box unreconciled: this update runs its own
# pass instead, and says so.
test_update_rt_a_pulled_bin_cel_that_cannot_reconcile_falls_back_in_process() {
  _urt_fixture || { _urt_cleanup; return 1; }
  _urt_disk_box
  git -C "$ROOT" reset -q --hard v0.2.0
  mkdir -p "$ROOT/bin"
  printf '#!/bin/sh\necho "cel update: unknown argument" >&2\nexit 1\n' >"$ROOT/bin/cel"
  chmod +x "$ROOT/bin/cel"
  _urt_commit 0.3.0
  local c; c="$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$ROOT" push -q origin main --tags
  git -C "$ROOT" reset -q --hard v0.1.0
  local out rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$c" || { _urt_cleanup; return 1; }
  assert_contains "$out" "the pulled bin/cel could not run the reconcile pass (exit 1) - running this update's own pass instead" || { echo "$out"; _urt_cleanup; return 1; }
  _urt_dropins_on_cel_disk || { echo "$out"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# A rollback to a runtime without `cel sandbox-proxy`/`sandbox-lifecycle`
# stops their units instead of restarting them onto it, and says sandboxes
# are unavailable; moving forward again starts them.
test_update_rt_rollback_to_a_runtime_without_sandbox_jobs_stops_their_units() {
  _urt_fixture || { _urt_cleanup; return 1; }
  _urt_disk_box
  git -C "$ROOT" reset -q --hard v0.2.0
  printf 'x\n' >"$ROOT/rust/NOSANDBOX"
  git -C "$ROOT" add -A
  git -C "$ROOT" commit -qm 'before the sandbox jobs'
  local old new out rc=0
  old="$(git -C "$ROOT" rev-parse HEAD)"
  rt_ensure >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  git -C "$ROOT" rm -q rust/NOSANDBOX
  new="$(_urt_sandbox_commit)"
  mkdir -p "$CEL_UPDATE_DIR"
  printf '%s\n' "$old" >"$CEL_UPDATE_DIR/previous"
  _update_reconcile >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  [ -e "$T/started" ] || { echo "the units did not start on the new runtime"; _urt_cleanup; return 1; }
  : >"$URT_SYSTEMCTL_LOG"
  out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$old" || { _urt_cleanup; return 1; }
  assert_contains "$out" "sandboxes are unavailable on this version" || { echo "$out"; _urt_cleanup; return 1; }
  grep -qx -- '--user disable --now cel-sandbox-proxy.service cel-sandbox-lifecycle.service' "$URT_SYSTEMCTL_LOG" \
    || { echo "the units were not stopped:"; cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_restarts cel-sandbox-proxy.service)" 0 || { cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_restarts cel-sandbox-lifecycle.service)" 0 || { cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  # stopped stays stopped, quietly
  : >"$URT_SYSTEMCTL_LOG"
  out="$(_update_reconcile 2>&1)" || { echo "$out"; _urt_cleanup; return 1; }
  if grep -q 'disable' "$URT_SYSTEMCTL_LOG" || [[ $out == *unavailable* ]]; then echo "parked twice: $out"; _urt_cleanup; return 1; fi
  # forward again
  git -C "$ROOT" reset -q --hard "$new"
  : >"$URT_SYSTEMCTL_LOG"
  _update_reconcile >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$new" || { _urt_cleanup; return 1; }
  grep -q -- '--user enable --now cel-sandbox-proxy.service cel-sandbox-lifecycle.service' "$URT_SYSTEMCTL_LOG" \
    || { echo "moving forward did not start the units:"; cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# A refused disk switch fails the pass, so the update reports incomplete.
test_update_rt_a_refused_disk_switch_leaves_the_update_incomplete() {
  _urt_fixture || { _urt_cleanup; return 1; }
  git -C "$ROOT" reset -q --hard v0.2.0
  rt_ensure >/dev/null 2>&1 || { _urt_cleanup; return 1; }
  _urt_disk_box
  mkdir -p "$HOME/.local/state/cel-disk-headroom"
  local out rc=0
  exec 9>"$HOME/.local/state/cel-disk-headroom/lock"; flock -n 9
  out="$(cmd_update 2>&1)" || rc=$?
  exec 9>&-
  assert_eq "$rc" 1 || { echo "$out"; _urt_cleanup; return 1; }
  assert_contains "$out" "finish later with: cel setup" || { echo "$out"; _urt_cleanup; return 1; }
  assert_contains "$out" "update incomplete" || { echo "$out"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# `cel update` waiting behind the build slot says so where its caller sees
# it, naming what holds the slot - not inside the build's log, which only a
# failure prints.
test_update_rt_build_waiting_for_the_slot_says_so_and_names_the_holder() {
  _urt_fixture || { _urt_cleanup; return 1; }
  local err="$T/update.err" rc=0 holder update pid
  # The holder keeps the slot until told to let go ($T/release).
  ( . "$_URT_REPO/lib/boxguard.sh"; cd "$T" && cmd_build_slot -- bash -c 'until [ -e "$0" ]; do sleep 0.1; done' "$T/release" ) &
  holder=$!
  for _ in $(seq 1 50); do [ -s "$CEL_BUILD_SLOT_DIR/slot-0.holder" ] && break; sleep 0.1; done
  pid="$(cut -f1 "$CEL_BUILD_SLOT_DIR/slot-0.holder")"
  ( CEL_BUILD_SLOT_POLL=0.2 cmd_update >/dev/null 2>"$err" ) &
  update=$!
  for _ in $(seq 1 300); do grep -q "waiting for a build slot" "$err" 2>/dev/null && break; sleep 0.1; done
  touch "$T/release"
  wait "$holder" || true
  wait "$update" || rc=$?
  assert_eq "$rc" 0 || { cat "$err"; _urt_cleanup; return 1; }
  # named by its command's name: its arguments (here the release path) never
  assert_contains "$(cat "$err")" "build-slot: waiting for a build slot (1 in use box-wide, held by pid $pid since " || { _urt_cleanup; return 1; }
  assert_contains "$(cat "$err")" " in $T: bash) - not starting a second heavy build" || { _urt_cleanup; return 1; }
  ! grep -qF "$T/release" "$err" || { echo "the wait line carries the holder's arguments"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$B" || { _urt_cleanup; return 1; }
  _urt_cleanup
}
