# shellcheck shell=bash
# PI IS NEVER UPGRADED UNDER A RUNNING PI. pi loads chunks of itself lazily
# (dist/bundle/chunks/<name>-<hash>.js), so an upgrade that replaces its tree
# in place kills every running pi at its next load. `cel update` installs each
# version beside the last (tools/pi/install.sh), new launches get the new one,
# and an old version goes only once no process runs it.
#
# npm, node and pi are stubs in a scratch HOME. The stub pi does what node
# does with pi: it resolves its own real path once, at start, and loads a
# chunk relative to it later. The sessions are real processes, so the
# installer's /proc checks see them as they would see a live pi.
source "$CEL_ROOT/lib/common.sh"
_PSS_REPO="$CEL_ROOT"
source "$_PSS_REPO/lib/update.sh"

PSS_PKG='@earendil-works/pi-coding-agent'

_pss_setup() {
  T="$(mktemp -d)"; PIDS=()
  # the data directory is reached through a symlink, as a box may reach it:
  # /proc names real paths, so the installer must compare real paths
  mkdir -p "$T/home/.local" "$T/real-share"
  ln -s "$T/real-share" "$T/home/.local/share"
  export HOME="$T/home" XDG_DATA_HOME="$T/home/.local/share" XDG_CACHE_HOME="$T/cache"
  export CEL_UPDATE_DIR="$T/updatestate" CEL_CONFIG_FILE="$T/config.yaml" CEL_MANIFEST_CACHE="$T/manifest-cache"
  export MISE_DATA_DIR="$HOME/.local/share/mise" PSS_T="$T" PSS_LATEST="$T/latest"
  # a retired version goes as soon as nothing runs it; the grace has its own test
  export CEL_PI_RETIRE_GRACE=0
  # the box's node, as mise installs it: npm -g writes into it
  export PSS_NODE="$MISE_DATA_DIR/installs/node/24.0.0"
  mkdir -p "$PSS_NODE/bin" "$PSS_NODE/lib/node_modules" "$T/bin" "$HOME/.local/bin"
  # node: a copy of bash, so a session's exe is this node, as a real pi's is
  cp "$(type -P bash)" "$PSS_NODE/bin/node"
  cat > "$T/bin/npm" <<'SH'
#!/usr/bin/env bash
# npm as it upgrades a global: the old tree goes, the new one is written
set -eu
pkg='@earendil-works/pi-coding-agent'
case "$1" in
  view) cat "$PSS_LATEST"; exit 0 ;;
  install) ;;
  *) exit 2 ;;
esac
prefix="$PSS_NODE"; spec=""
while [ $# -gt 0 ]; do
  case "$1" in --prefix) prefix="$2"; shift ;; "$pkg"@*) spec="$1" ;; esac
  shift
done
ver="${spec##*@}"; tree="$prefix/lib/node_modules/$pkg"
printf 'npm install %s into %s\n' "$ver" "$prefix" >> "$PSS_T/log"
rm -rf "$tree"
mkdir -p "$tree/dist/bundle/chunks" "$prefix/bin"
printf '{"name":"%s","version":"%s"}\n' "$pkg" "$ver" > "$tree/package.json"
printf 'chunk %s\n' "$ver" > "$tree/dist/bundle/chunks/anthropic-messages-$ver.js"
cat > "$tree/dist/bundle/cli.js" <<CLI
#!/usr/bin/env node
# node resolves the real path of its entry once, at start
real="\$(readlink -f "\$0")"
case "\${1:-}" in
  --version) echo $ver ;;
  update) # pi's own updater: npm over its tree; extensions and models are not pi
    case "\${2:-}" in
      --extensions|--models) echo "pi \$*" >> "$PSS_T/log" ;;
      *) npm install -g "$pkg@\$(npm view $pkg version)" ;;
    esac ;;
  serve|serve-unnamed) # a session; pi names itself pi, a moment after it starts
    [ "\$1" = serve-unnamed ] || printf pi > /proc/\$\$/comm
    : > "\$2"
    while [ ! -e "\$3" ]; do sleep 0.05; done
    cat "\${real%/*}/chunks/anthropic-messages-$ver.js" > "\$4" 2>&1 || echo "Cannot find module" > "\$4"
    # idle as ONE process (same pid, same environment): a loop's sleep child
    # would outlive a kill of the session for a moment, still carrying its
    # tree, and rightly keep that tree
    exec sleep 600 ;;
  *) echo "pi \$*" >> "$PSS_T/log" ;;
esac
CLI
chmod +x "$tree/dist/bundle/cli.js"
ln -sfn "../lib/node_modules/$pkg/dist/bundle/cli.js" "$prefix/bin/pi"
SH
  chmod +x "$T/bin/npm"
  local t; for t in yq jq git flock find grep; do ln -s "$(type -P "$t")" "$T/bin/$t"; done
  # the node's bin first, as mise's shims come first on the box
  export PATH="$PSS_NODE/bin:$HOME/.local/bin:$T/bin:/usr/bin:/bin"
  hash -r
  # what is not under test
  gateway_refresh() { :; }
  _update_pi_extensions() { :; }
  _update_pi_mcp() { :; }
  install_npm_tools() { :; }
}
_pss_down() {
  local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
  unset CEL_UPDATE_DIR CEL_CONFIG_FILE CEL_MANIFEST_CACHE MISE_DATA_DIR PSS_T PSS_LATEST PSS_NODE CEL_PI_RETIRE_GRACE CEL_SYSTEMD_DIR
  rm -rf "$T"
}
# A running pi, started as an agent launch starts it: `pi` on PATH.
_pss_session() { # <name> [serve|serve-unnamed] -> SESSION pid; ready once it has started
  local n="$1" i
  pi "${2:-serve}" "$T/$n.ready" "$T/$n.go" "$T/$n.out" & SESSION=$!
  PIDS+=("$SESSION")
  for i in $(seq 1 100); do [ -e "$T/$n.ready" ] && return 0; sleep 0.05; done
  echo "session $n never started"; return 1
}
_pss_load() { # <name> -> what the session's lazy load read
  local n="$1" i
  : > "$T/$n.go"
  for i in $(seq 1 100); do [ -s "$T/$n.out" ] && break; sleep 0.05; done
  cat "$T/$n.out"
}
_pss_stop() { kill "$1"; wait "$1" 2>/dev/null || true; }
_pss_update() { _update_agents >"$T/update.out" 2>&1 || { cat "$T/update.out"; return 1; }; }

# The incident: pi 1.7.0 is running, cel update brings 1.8.0. The running pi
# still loads its own chunks, a new launch runs 1.8.0, and 1.7.0 is removed
# only once the running pi has exited.
test_a_pi_update_never_replaces_the_tree_a_running_pi_loads() {
  _pss_setup
  install_command pi "$(agent_get pi install)" 1.7.0 >/dev/null || { _pss_down; return 1; }
  _pss_session old || { _pss_down; return 1; }
  local old="$SESSION"
  printf '1.8.0\n' > "$PSS_LATEST"
  _pss_update || { _pss_down; return 1; }
  assert_eq "$(_pss_load old)" "chunk 1.7.0" || { echo "the update replaced the tree of a running pi"; _pss_down; return 1; }
  hash -r
  assert_eq "$(pi --version)" 1.8.0 || { echo "a new launch does not get 1.8.0"; _pss_down; return 1; }
  _pss_session new || { _pss_down; return 1; }
  assert_eq "$(_pss_load new)" "chunk 1.8.0" || { _pss_down; return 1; }
  # still running: another update keeps 1.7.0
  _pss_update || { _pss_down; return 1; }
  [ -d "$XDG_DATA_HOME/cel/tools/pi/1.7.0" ] || { echo "1.7.0 removed while a pi still runs it"; _pss_down; return 1; }
  _pss_stop "$old"
  _pss_update || { _pss_down; return 1; }
  [ ! -e "$XDG_DATA_HOME/cel/tools/pi/1.7.0" ] || { echo "1.7.0 left behind once nothing ran it"; cat "$T/update.out"; _pss_down; return 1; }
  [ -d "$XDG_DATA_HOME/cel/tools/pi/1.8.0" ] || { echo "the current version was removed"; _pss_down; return 1; }
  _pss_down
}

# A box whose pi npm installed under its node, as cel did before: the update
# installs beside it, launches stop reaching it at once, and its files go only
# once no pi started without the launcher is left.
test_the_old_global_pi_goes_only_once_nothing_runs_it() {
  _pss_setup
  PATH="$T/bin:$PATH" npm install -g "$PSS_PKG@1.7.0"
  _pss_session legacy || { _pss_down; return 1; }
  local legacy="$SESSION"
  # one that has not named itself pi yet: `node <...>/pi`
  _pss_session early serve-unnamed || { _pss_down; return 1; }
  local early="$SESSION"
  printf '1.8.0\n' > "$PSS_LATEST"
  _pss_update || { _pss_down; return 1; }
  [ ! -e "$PSS_NODE/bin/pi" ] || { echo "launches still reach the global pi"; _pss_down; return 1; }
  hash -r
  assert_eq "$(pi --version)" 1.8.0 || { _pss_down; return 1; }
  assert_eq "$(_pss_load legacy)" "chunk 1.7.0" || { echo "the global pi's tree went under it"; _pss_down; return 1; }
  [ -d "$PSS_NODE/lib/node_modules/$PSS_PKG" ] || { echo "the global tree went while a pi ran it"; _pss_down; return 1; }
  _pss_stop "$legacy"
  "$_PSS_REPO/tools/pi/install.sh" gc >"$T/gc.out" 2>&1 || { cat "$T/gc.out"; _pss_down; return 1; }
  [ -d "$PSS_NODE/lib/node_modules/$PSS_PKG" ] || { echo "the global tree went under a pi that had not named itself yet"; cat "$T/gc.out"; _pss_down; return 1; }
  assert_eq "$(_pss_load early)" "chunk 1.7.0" || { _pss_down; return 1; }
  _pss_stop "$early"
  "$_PSS_REPO/tools/pi/install.sh" gc >"$T/gc.out" 2>&1 || { cat "$T/gc.out"; _pss_down; return 1; }
  [ ! -e "$PSS_NODE/lib/node_modules/$PSS_PKG" ] || { echo "the global tree stayed once nothing ran it"; cat "$T/gc.out"; _pss_down; return 1; }
  _pss_down
}

# A launcher that resolved a version just before an update switched away from
# it may not have exec'd yet, and carries no marker until it does: a version
# that stopped being current less than the grace ago stays, whatever /proc
# says, and goes at the first collection after.
test_a_version_just_switched_away_from_is_kept_through_the_grace() {
  _pss_setup
  export CEL_PI_RETIRE_GRACE=60
  "$_PSS_REPO/tools/pi/install.sh" install 1.7.0 >/dev/null 2>&1 || { _pss_down; return 1; }
  "$_PSS_REPO/tools/pi/install.sh" install 1.8.0 >"$T/out" 2>&1 || { cat "$T/out"; _pss_down; return 1; }
  [ -d "$XDG_DATA_HOME/cel/tools/pi/1.7.0" ] || { echo "a version launches reached a moment ago was removed"; _pss_down; return 1; }
  assert_contains "$(cat "$T/out")" "pi 1.7.0 kept: launches reached it less than 60s ago" || { _pss_down; return 1; }
  CEL_PI_RETIRE_GRACE=0 "$_PSS_REPO/tools/pi/install.sh" gc >/dev/null 2>&1 || { _pss_down; return 1; }
  [ ! -e "$XDG_DATA_HOME/cel/tools/pi/1.7.0" ] || { echo "1.7.0 stayed past its grace with nothing running it"; _pss_down; return 1; }
  _pss_down
}

# cel setup on a box whose pi npm put under its node, before this: the same
# version goes side by side and launches move to the launcher; the version is
# not changed.
test_setup_moves_a_legacy_pi_to_the_launcher_at_its_own_version() {
  _pss_setup
  PATH="$T/bin:$PATH" npm install -g "$PSS_PKG@1.7.0"
  printf '#!/usr/bin/env bash\necho 9.9.9\n' > "$T/bin/claude"; chmod +x "$T/bin/claude"
  install_agents pi >"$T/setup.out" 2>&1 || { cat "$T/setup.out"; _pss_down; return 1; }
  grep -qF '# cel pi launcher' "$HOME/.local/bin/pi" || { echo "setup left pi off the launcher"; cat "$T/setup.out"; _pss_down; return 1; }
  hash -r
  assert_eq "$(command -v pi)" "$HOME/.local/bin/pi" || { _pss_down; return 1; }
  assert_eq "$(pi --version)" 1.7.0 || { echo "setup changed pi's version"; _pss_down; return 1; }
  _pss_down
}

# cel doctor names a pi found before the launcher, on its own PATH and on the
# PATH a cel user unit gives what it starts.
test_doctor_warns_when_pi_does_not_resolve_to_the_launcher() {
  _pss_setup
  source "$_PSS_REPO/lib/doctor.sh"
  local out
  PATH="$T/bin:$PATH" npm install -g "$PSS_PKG@1.7.0"
  out="$(doctor_pi_launcher_lines 2>&1)"
  assert_contains "$out" "pi runs from $PSS_NODE/bin/pi, not cel's launcher" || { _pss_down; return 1; }
  "$_PSS_REPO/tools/pi/install.sh" install 1.8.0 >/dev/null 2>&1 || { _pss_down; return 1; }
  hash -r
  export CEL_SYSTEMD_DIR="$T/units"; mkdir -p "$CEL_SYSTEMD_DIR" "$T/other"
  printf '#!/bin/sh\n' > "$T/other/pi"; chmod +x "$T/other/pi"
  printf '[Service]\nEnvironment="PATH=%s:$HOME/.local/bin:/usr/bin"\n' "$T/other" > "$CEL_SYSTEMD_DIR/cel-shadowed.service"
  printf '[Service]\nExecStart=/bin/bash -lc '\''export PATH="$HOME/.local/bin:%s:$PATH"; exec x'\''\n' "$T/other" > "$CEL_SYSTEMD_DIR/cel-steward.service"
  out="$(doctor_pi_launcher_lines 2>&1)"
  assert_contains "$out" "cel-shadowed.service: pi on its PATH is $T/other/pi, not cel's launcher" || { _pss_down; return 1; }
  case "$out" in *cel-steward.service*|*"pi on this PATH"*|*"pi runs from"*) echo "a pi that resolves to the launcher was warned about: $out"; _pss_down; return 1 ;; esac
  _pss_down
}

# `pi update` of pi itself would replace a tree in place: the launcher sends
# it to cel update. Updating extensions or model catalogs goes through.
test_the_launcher_refuses_pi_updating_itself() {
  _pss_setup
  install_command pi "$(agent_get pi install)" 1.8.0 >/dev/null || { _pss_down; return 1; }
  hash -r
  local a rc out
  for a in "" "--self" "--all" "self" "pi" "--force"; do
    rc=0; out="$(pi update $a 2>&1)" || rc=$?
    assert_eq "$rc" 2 || { echo "pi update $a was not refused"; _pss_down; return 1; }
    assert_contains "$out" "Run: cel update" || { _pss_down; return 1; }
  done
  pi update --extensions || { _pss_down; return 1; }
  assert_contains "$(cat "$T/log")" "pi update --extensions" || { _pss_down; return 1; }
  _pss_down
}
