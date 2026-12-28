# shellcheck shell=bash
# The set-up the suites about mail to a workspace that is not there share (inbox-unregistered,
# inbox-strays, doctor-strays): a throwaway home, data, cache and inbox, a registry the test writes,
# and a folder that is no workspace to run cel from. The runtime is installed under this test's own
# data home (rt_fixture_install), so nothing outside it is written.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

# mw_setup -> MW: a fresh box for one test.
mw_setup() {
  MW="$(mktemp -d)"
  export HOME="$MW/home" XDG_DATA_HOME="$MW/data" XDG_CACHE_HOME="$MW/cache" \
    XDG_STATE_HOME="$MW/state" XDG_CONFIG_HOME="$MW/config" \
    CEL_INBOX_DIR="$MW/inbox" CEL_REGISTRY="$MW/registry.yaml"
  unset CEL_INBOX_WS CEL_INBOX_ME CEL_ROLE CEL_ROLE_FILE CEL_PRODUCT CEL_WORKSPACE CEL_OUTBOX_DIR
  mkdir -p "$HOME" "$MW/data" "$MW/cache" "$MW/state" "$MW/config" "$MW/inbox" "$MW/empty"
  rt_fixture_install || return 1
}

# mw_registry <name>... -> the registry the test writes, its workspaces in that order (none: an empty one).
mw_registry() {
  local n
  if [ "$#" -eq 0 ]; then
    printf 'workspaces: {}\n' >"$CEL_REGISTRY"
    return 0
  fi
  {
    printf 'workspaces:\n'
    for n in "$@"; do printf '  %s:\n    path: %s\n' "$n" "$MW/ws-$n"; done
  } >"$CEL_REGISTRY"
}

# mw_cel <args...>: cel from the folder that is no workspace; the caller redirects its output.
mw_cel() { ( cd "$MW/empty" && /bin/bash "$CEL_ROOT/bin/cel" "$@" ); }
