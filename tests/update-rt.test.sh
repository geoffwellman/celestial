# shellcheck shell=bash
# `cel update` moves the Rust runtime with the checkout (lib/rt.sh,
# docs/runtime.md): it builds the new commit, installs it per commit and
# switches `current`; a failed build puts the checkout back; --rollback
# switches back without building; every run ends with the reconcile pass. A
# fake cargo stands in for the compiler and a throwaway repo for the plane;
# the runtime folders live in this test's own HOME (XDG_DATA_HOME under it, as
# on a box), the build cache in its own XDG_CACHE_HOME.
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

_urt_fixture() { # -> T, ROOT, LOG, CARGO_LOG, A (installed commit), B (newest tag)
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
  _urt_commit 0.1.0
  A="$(git -C "$ROOT" rev-parse HEAD)"
  _urt_commit 0.2.0
  B="$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$ROOT" remote add origin "$T/origin.git"
  git -C "$ROOT" push -q origin main --tags
  git -C "$ROOT" reset -q --hard v0.1.0

  # The fake compiler: records how it was called and leaves three binaries
  # that report the commit they were built for, and answer `disk` the way a
  # runtime with `cel disk` does (usage, exit 2). rust/BREAK in the checkout
  # makes it fail the way cargo does.
  mkdir -p "$T/bin"
  cat >"$T/bin/cargo" <<'EOS'
#!/usr/bin/env bash
printf '%s|%s|%s|%s\n' "$PWD" "$CEL_BUILD_COMMIT" "$CARGO_TARGET_DIR" "$*" >>"$CARGO_LOG"
if [ -e BREAK ]; then
  printf '   Compiling cel v0.0.0\nerror[E0425]: cannot find value `boom` in this scope\nerror: could not compile `cel`\n' >&2
  exit 101
fi
out="$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release"
mkdir -p "$out"
for b in cel cel-watchdog cel-agent; do
  printf '#!/bin/sh\n[ "$1" = disk ] && { echo "usage: cel disk <monitor|release-drain|drain|retire>" >&2; exit 2; }\necho %s %s\n' "$b" "$CEL_BUILD_COMMIT" >"$out/$b"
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
  _update_stale_gateway_env() { :; }
  _update_stale_orchestrators() { :; }
  _update_stale_agents() { :; }
  _update_verify() { printf 'verify\n' >>"$LOG"; }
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
  # plain cargo, from rust/ (so rustup reads its toolchain file), in the build
  # slot, its output in our cache - never inside the checkout
  assert_eq "$(tail -1 "$CARGO_LOG")" \
    "$ROOT/rust|$B|$XDG_CACHE_HOME/cel/target|build --release --locked --target x86_64-unknown-linux-musl --manifest-path Cargo.toml" \
    || { _urt_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" status --porcelain)" "" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

test_update_rt_failed_build_resets_the_checkout_and_keeps_current() {
  _urt_fixture || { _urt_cleanup; return 1; }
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
  assert_contains "$out" 'back at' || { _urt_cleanup; return 1; }
  # nothing after the build ran: no re-apply, no doctor
  assert_eq "$(cat "$LOG")" "" || { _urt_cleanup; return 1; }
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
  rt_gc_target 0 >/dev/null
  [ ! -e "$target/x86_64-unknown-linux-musl/release/deps/libold-1.rlib" ] || { echo "old cache entry kept"; _urt_cleanup; return 1; }
  [ -x "$target/x86_64-unknown-linux-musl/release/cel" ] || { echo "gc removed a final binary"; _urt_cleanup; return 1; }
  _urt_cleanup
}

# A box without cargo must still update while nothing is ported: the code it
# updates to is what `cel setup` uses to install the toolchain.
_urt_no_cargo() { # -> a PATH and HOME under which no cargo can be found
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
  assert_contains "$out" "back at" || { _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$A" || { _urt_cleanup; return 1; }
  _urt_cleanup
}

# --- the reconcile pass ---

# The box's four disk timers with the drop-ins the retired Python installer
# left, that controller's wrapper, and a stub systemctl that logs argv and
# reports the sandbox units enabled and active once `enable --now` ran.
_urt_disk_box() {
  export CEL_SYSTEMD_DIR="$T/units" URT_SYSTEMCTL_LOG="$T/systemctl.log" URT_STATE="$T"
  mkdir -p "$CEL_SYSTEMD_DIR" "$HOME/.local/bin"
  : >"$URT_SYSTEMCTL_LOG"
  cat >"$T/bin/systemctl" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$URT_SYSTEMCTL_LOG"
case "$*" in
  *is-active*) if [ -e "$URT_STATE/started" ]; then echo active; else echo inactive; exit 3; fi ;;
  *is-enabled*) if [ -e "$URT_STATE/started" ]; then echo enabled; else echo disabled; exit 1; fi ;;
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
  awk '{print} /^  _update_disk_units$/{print "  printf '"'"'new step: runtime %s\\n'"'"' \"$(rt_runtime_commit)\" >>\"$URT_MARK\""}' \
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

# The pass converges: the first one after a switch installs and restarts
# what it must; the second, with nothing changed, writes nothing and
# restarts nothing.
test_update_rt_reconcile_twice_changes_nothing_the_second_time() {
  _urt_fixture || { _urt_cleanup; return 1; }
  _urt_disk_box
  mkdir -p "$XDG_DATA_HOME/cel/gateway"
  printf 'gw-key\n' >"$XDG_DATA_HOME/cel/gateway/api-key"
  mkdir -p "$ROOT/systemd"
  cp "$_URT_REPO"/systemd/cel-sandbox-proxy.service "$_URT_REPO"/systemd/cel-sandbox-lifecycle.service "$ROOT/systemd/"
  git -C "$ROOT" add -A
  git -C "$ROOT" commit -qm 'the sandbox units'
  local c out rc=0 before
  c="$(git -C "$ROOT" rev-parse HEAD)"
  out="$(cmd_update --reconcile 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_current)" "$c" || { _urt_cleanup; return 1; }
  _urt_dropins_on_cel_disk || { _urt_cleanup; return 1; }
  cmp -s "$ROOT/systemd/cel-sandbox-proxy.service" "$CEL_SYSTEMD_DIR/cel-sandbox-proxy.service" || { echo "sandbox units not installed"; _urt_cleanup; return 1; }
  grep -q -- '--user enable --now cel-sandbox-proxy.service cel-sandbox-lifecycle.service' "$URT_SYSTEMCTL_LOG" \
    || { echo "sandbox units not started:"; cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  grep -qx -- '--user try-restart cel-sandbox-proxy.service' "$URT_SYSTEMCTL_LOG" \
    || { echo "current moved but the Rust units were not restarted:"; cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1; }
  before="$(_urt_state)"
  : >"$URT_SYSTEMCTL_LOG"
  rc=0; out="$(cmd_update --reconcile 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _urt_cleanup; return 1; }
  assert_eq "$(_urt_state)" "$before" || { echo "the second pass rewrote something"; _urt_cleanup; return 1; }
  if grep -Eq -- '(^| )(restart|try-restart|reload|daemon-reload|start|stop|enable)( |$)' "$URT_SYSTEMCTL_LOG"; then
    echo "the second pass acted on units:"; cat "$URT_SYSTEMCTL_LOG"; _urt_cleanup; return 1
  fi
  assert_eq "$(_urt_builds)" 2 || { echo "the second pass built"; _urt_cleanup; return 1; }
  _urt_cleanup
}
