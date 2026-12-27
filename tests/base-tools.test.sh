# shellcheck shell=bash
# Node is a base tool the owner selects through mise (`node = "lts"` in the
# global mise config). Celestial records the same alias, so `cel setup` on a
# box without node writes `node@lts`, never a fixed older release, and an
# installed node with its mise selection is retained; `cel update` has no
# base-tool step and leaves the mise config byte for byte.

_bt_setup() {
  T="$(mktemp -d)"; LOG="$T/mise.log"; : > "$LOG"
  export HOME="$T/home" BT_T="$T"
  mkdir -p "$HOME/.config/mise" "$T/bin"
  printf '[tools]\nbun = "latest"\nnode = "lts"\n' > "$HOME/.config/mise/config.toml"
  export CEL_MANIFEST="$CEL_ROOT/agents.yaml" CEL_MANIFEST_CACHE="$T/cache"
  local b
  # every base tool but node is present; nothing real installs or downloads
  for b in gh bun lazygit herdr cli-proxy-api cargo x86_64-linux-musl-gcc; do
    printf '#!/bin/sh\n[ "$1" != --version ] || echo "%s version 2.100.0 (fixture)"\n' "$b" > "$T/bin/$b"
  done
  cat > "$T/bin/mise" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BT_T/mise.log"
if [ "$1 $2" = "use -g" ]; then
  printf '[tools]\nbun = "latest"\nnode = "%s"\n' "${3#node@}" > "$HOME/.config/mise/config.toml"
  printf '#!/bin/sh\necho v0\n' > "$BT_T/bin/node"; chmod +x "$BT_T/bin/node"
fi
SH
  chmod +x "$T/bin"/*
  ln -s "$(type -P yq)" "$T/bin/yq"
  export PATH="$T/bin:/usr/bin:/bin"
  source "$CEL_ROOT/lib/common.sh"
  source "$CEL_ROOT/lib/manifest.sh"
  source "$CEL_ROOT/lib/install.sh"
}

test_node_base_tool_follows_the_lts_alias() {
  assert_eq "$(yq -r '.base_tools.node.version' "$CEL_ROOT/agents.yaml")" lts
}

test_setup_installs_a_missing_node_as_lts_through_mise() {
  _bt_setup
  install_base >/dev/null 2>&1 || { echo "install_base failed"; return 1; }
  assert_eq "$(cat "$LOG")" 'use -g node@lts' || return 1
  assert_eq "$(sed -n 's/^node = //p' "$HOME/.config/mise/config.toml")" '"lts"' || return 1
  rm -rf "$T"
}

test_setup_retains_an_installed_node_and_its_mise_config() {
  _bt_setup
  printf '#!/bin/sh\necho v24.22.3\n' > "$T/bin/node"; chmod +x "$T/bin/node"
  local sum; sum="$(cksum < "$HOME/.config/mise/config.toml")"
  install_base >/dev/null 2>&1 || { echo "install_base failed"; return 1; }
  assert_eq "$(cat "$LOG")" '' || return 1
  assert_eq "$(cksum < "$HOME/.config/mise/config.toml")" "$sum" || return 1
  rm -rf "$T"
}

# The musl release build compiles C in its crates (the SQLite store's) with
# x86_64-linux-musl-gcc: setup installs musl-tools when it is missing, and
# nothing when it is there.
test_setup_installs_musl_tools_when_the_musl_compiler_is_missing() {
  _bt_setup
  printf '#!/bin/sh\necho v24.22.3\n' > "$T/bin/node"; chmod +x "$T/bin/node"
  rm -f "$T/bin/x86_64-linux-musl-gcc"
  # the system's programs, minus any musl compiler this host has (cp skips a
  # directory or a dangling link in /usr/bin and says so: not this test's concern)
  mkdir -p "$T/sys"; cp -s /usr/bin/* "$T/sys/" 2>/dev/null || true
  rm -f "$T/sys/x86_64-linux-musl-gcc" "$T/sys/musl-gcc"
  export PATH="$T/bin:$T/sys"
  sudo() { printf '%s\n' "$*" >> "$BT_T/sudo.log"; }
  install_base >/dev/null 2>&1 || { echo "install_base failed"; return 1; }
  assert_eq "$(cat "$T/sudo.log")" 'apt-get install -y musl-tools' || return 1
  : > "$T/sudo.log"
  printf '#!/bin/sh\n' > "$T/bin/x86_64-linux-musl-gcc"; chmod +x "$T/bin/x86_64-linux-musl-gcc"
  install_base >/dev/null 2>&1 || { echo "install_base failed"; return 1; }
  assert_eq "$(cat "$T/sudo.log")" '' || return 1
  unset -f sudo
  rm -rf "$T"
}

# A jq that says <version> and works as the real one: what setup and doctor
# go by is the version.
_bt_jq() { # <file> <what --version prints>
  printf '#!/bin/sh\n[ "$1" != --version ] || { echo "%s"; exit 0; }\nexec %q "$@"\n' "$2" "$BT_REAL_JQ" > "$1"
  chmod +x "$1"
}

# <what the installed jq's --version prints> [what the pinned one's does] ->
# BT_OUT and BT_RC of setup's base tools, BT_GOT the jq downloads it made
_bt_setup_jq() {
  _bt_setup
  BT_REAL_JQ="$(type -P jq)"
  printf '#!/bin/sh\necho v24.22.3\n' > "$T/bin/node"; chmod +x "$T/bin/node"
  _bt_jq "$T/bin/jq" "$1"
  _bt_jq "$T/pinned" "${2:-jq-1.8.1}"
  local sum; sum="$(sha256sum "$T/pinned" | cut -d' ' -f1)"
  yq -y --arg s "$sum" '.base_tools.jq.assets |= map_values(.sha256 = $s)' "$CEL_ROOT/agents.yaml" > "$T/agents.yaml"
  export CEL_MANIFEST="$T/agents.yaml"
  printf '#!/bin/sh\necho "$2" >> "$BT_T/curl.log"\ncp "$BT_T/pinned" "$4"\n' > "$T/bin/curl"; chmod +x "$T/bin/curl"
  : > "$T/curl.log"
  BT_RC=0; BT_OUT="$(install_base 2>&1)" || BT_RC=$?
  BT_GOT="$(cat "$T/curl.log")"
}

test_setup_puts_the_pinned_jq_before_one_too_old() {
  _bt_setup_jq jq-1.6
  assert_eq "$BT_RC" 0 || { echo "$BT_OUT"; return 1; }
  assert_contains "$BT_OUT" "jq 1.6 ($T/bin/jq) is too old: cel needs 1.7 or newer. Putting jq 1.8.1 in ~/.local/bin" || return 1
  assert_contains "$BT_GOT" "https://github.com/jqlang/jq/releases/download/jq-1.8.1/jq-linux-" || return 1
  assert_eq "$("$HOME/.local/bin/jq" --version) $("$T/bin/jq" --version)" "jq-1.8.1 jq-1.6" || return 1
  # and the next setup has nothing left to do
  : > "$T/curl.log"
  BT_OUT="$(install_base 2>&1)" || { echo "$BT_OUT"; return 1; }
  assert_eq "$(cat "$T/curl.log")" "" || return 1
  [[ "$BT_OUT" != *"too old"* ]] || { echo "$BT_OUT"; return 1; }
  rm -rf "$T"
}

test_setup_keeps_a_jq_new_enough_and_says_nothing_of_its_version() {
  local v
  for v in jq-1.7 jq-1.7.1 jq-1.8.1 jq-1.10 jq-2.0; do
    _bt_setup_jq "$v"
    assert_eq "$BT_RC:$BT_GOT" 0: || { echo "$v: $BT_OUT"; return 1; }
    [[ "$BT_OUT" != *"cel needs"* ]] || { echo "$v: $BT_OUT"; return 1; }
    rm -rf "$T"
  done
}

test_setup_fails_by_name_when_the_jq_it_installed_is_still_too_old() {
  _bt_setup_jq jq-1.5 jq-1.6
  assert_eq "$BT_RC" 1 || { echo "$BT_OUT"; return 1; }
  assert_contains "$BT_OUT" "jq 1.6 ($HOME/.local/bin/jq) is too old: cel needs 1.7 or newer, and installing 1.8.1 did not change that" || return 1
  rm -rf "$T"
}

test_doctor_is_red_for_a_jq_too_old_and_says_how_to_get_one() {
  _bt_setup
  BT_REAL_JQ="$(type -P jq)"
  printf '#!/bin/sh\necho v24.22.3\n' > "$T/bin/node"; chmod +x "$T/bin/node"
  printf '#!/bin/sh\necho git version 2\n' > "$T/bin/git"; chmod +x "$T/bin/git"
  source "$CEL_ROOT/lib/doctor.sh"
  local out rc v
  for v in jq-1.6 jq-1.5-1-a5b5cbe; do
    _bt_jq "$T/bin/jq" "$v"
    rc=0; out="$(doctor_base_tool_lines 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "$out"; return 1; }
    assert_contains "$out" "jq ${v:3:3} ($T/bin/jq) is too old: cel needs 1.7 or newer. Fix: cel setup (it puts a newer one in ~/.local/bin" || return 1
    assert_eq "$(grep -c jq- <<<"$out")" 0 || { echo "$out"; return 1; }
  done
  _bt_jq "$T/bin/jq" "another jq 9"
  rc=0; out="$(doctor_base_tool_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1 && assert_contains "$out" "jq ($T/bin/jq) names no version cel can read: cel needs jq 1.7 or newer" || return 1
  for v in jq-1.7 jq-1.7.1 jq-1.10 jq-2.0; do
    _bt_jq "$T/bin/jq" "$v"
    out="$(doctor_base_tool_lines 2>&1)" || { echo "$v: $out"; return 1; }
    [[ "$out" != *"cel needs"* ]] || { echo "$v: $out"; return 1; }
  done
  rm -rf "$T"
}

test_update_components_leave_an_lts_mise_config_alone() {
  _bt_setup
  printf '#!/bin/sh\necho v24.22.3\n' > "$T/bin/node"; chmod +x "$T/bin/node"
  export CEL_CONFIG_FILE="$T/config.yaml" CEL_UPDATE_DIR="$T/update"
  source "$CEL_ROOT/lib/update.sh"
  local sum; sum="$(cksum < "$HOME/.config/mise/config.toml")"
  # (its npm tools step fails here - this fixture has no npm - which is not
  # what is under test)
  _update_components >/dev/null 2>&1 || true
  assert_eq "$(cat "$LOG")" '' || { echo "cel update ran mise"; return 1; }
  assert_eq "$(cksum < "$HOME/.config/mise/config.toml")" "$sum" || return 1
  rm -rf "$T"
}
