# shellcheck shell=bash
# The yaml-json cache (lib/yaml.sh): a read is a use that cel gc counts, and a reader whose entry a gc pass
# removes under it makes the entry again. The removal is the one a gc pass makes (rust/crates/cel-gc
# caches.rs): an entry out of its name, then gone. Its age rule is in the Rust tests.

source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/yaml.sh"

_yc_setup() { # -> T: a fresh cache folder and a workspace with a YAML file
  T="$(mktemp -d)"
  export CEL_YAML_CACHE="$T/yaml-json"
  mkdir -p "$T/ws" "$CEL_YAML_CACHE"
  printf 'role_profiles:\n  x: 1\nname: demo\n' >"$T/ws/workspace.yaml"
}

_yc_down() { rm -rf "$T"; unset CEL_YAML_CACHE; }

# The entry the cache holds for a file (its path), made if it is not there: the same call a read makes.
_yc_entry() { # <file>
  /bin/bash -c 'source "$1"; source "$2"; _yaml_json "$3"' _ "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/yaml.sh" "$1"
}

test_yaml_cache_a_read_is_a_use_that_is_recorded_on_the_entry() {
  _yc_setup || return 1
  local e then now at
  e="$(_yc_entry "$T/ws/workspace.yaml")" || { _yc_down; return 1; }
  # an entry last used a month ago, as gc sees it
  then=$(( $(date +%s) - 30 * 86400 ))
  touch -a -d "@$then" -- "$e" || { _yc_down; return 1; }
  # a read in a process of its own (no memo from this shell): the use is recorded
  assert_eq "$(/bin/bash -c 'source "$1"; source "$2"; _yqr -r .name "$3"' _ "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/yaml.sh" "$T/ws/workspace.yaml")" demo \
    || { _yc_down; return 1; }
  # On a noatime mount a read records no access time at all (the mount says so, and no read can change
  # that): the assertion is skipped there, and the entry is then made again once a week, which is harmless.
  if findmnt -T "$T" -no OPTIONS | grep -qw noatime; then
    echo "access-time assertion skipped: $T is on a noatime mount, where a read records no access time"
  else
    now="$(date +%s)"
    at="$(stat -c %X -- "$e")"
    [ $(( now - at )) -lt 120 ] || { echo "a read left the entry last used $(( now - at )) s ago"; _yc_down; return 1; }
  fi
  _yc_down
}

# A HIT STARTS NO PROCESS FOR ITS USE. The use is the shell's own read of the entry (_yaml_mark), so a PATH
# shim that logs every touch sees none from a hit. (The hit's key still runs md5sum and cksum as before.)
test_yaml_cache_a_hit_starts_no_touch_for_its_use() {
  _yc_setup || return 1
  local shim log got
  _yc_entry "$T/ws/workspace.yaml" >/dev/null || { _yc_down; return 1; }
  shim="$T/shim"; log="$T/touch.log"; mkdir -p "$shim"
  printf '#!/bin/sh\necho touch >>"%s"\nexec /usr/bin/touch "$@"\n' "$log" >"$shim/touch"
  chmod 0755 "$shim/touch"
  got="$(PATH="$shim:$PATH" /bin/bash -c 'source "$1/lib/common.sh"; source "$1/lib/yaml.sh"; _yqr -r .name "$2"' _ "$CEL_ROOT" "$T/ws/workspace.yaml")"
  assert_eq "$got" demo || { _yc_down; return 1; }
  [ ! -s "$log" ] || { echo "a cache hit started touch $(wc -l <"$log") time(s)"; _yc_down; return 1; }
  _yc_down
}

# A reader whose entry is removed between its path being given out and its open: the entry is made again
# and the read answers. The removal happens once, under the reader's first look at the entry.
test_yaml_cache_a_reader_whose_entry_is_removed_under_it_makes_it_again() {
  _yc_setup || return 1
  local got
  eval "$(declare -f _yaml_json | sed '1s/^_yaml_json/_yaml_json_real/')"
  _yaml_json() {
    local p
    p="$(_yaml_json_real "$@")" || return 1
    if [ ! -e "$T/removed-once" ]; then
      : >"$T/removed-once"
      rm -f -- "$p"
    fi
    printf '%s' "$p"
  }
  got="$(_yqr -r .name "$T/ws/workspace.yaml")"
  assert_eq "$got" demo || { unset -f _yaml_json; _yc_down; return 1; }
  [ -s "$(_yaml_json_real "$T/ws/workspace.yaml")" ] || { echo "the entry was not made again"; unset -f _yaml_json; _yc_down; return 1; }
  unset -f _yaml_json
  _yc_down
}

# The same through the merged view of a workspace with a local file: the base entry is removed under the
# merge, and the merged answer is still the right one.
test_yaml_cache_a_merged_read_whose_base_entry_is_removed_still_answers() {
  _yc_setup || return 1
  printf 'me: w9\n' >"$T/ws/workspace.local.yaml"
  local got
  eval "$(declare -f _yaml_json | sed '1s/^_yaml_json/_yaml_json_real/')"
  _yaml_json() {
    local p
    p="$(_yaml_json_real "$@")" || return 1
    if [ ! -e "$T/removed-once" ] && [ "$1" = "$T/ws/workspace.yaml" ]; then
      : >"$T/removed-once"
      rm -f -- "$p"
    fi
    printf '%s' "$p"
  }
  got="$(_yqr_ws -r .me "$T/ws")"
  assert_eq "$got" w9 || { unset -f _yaml_json; _yc_down; return 1; }
  [ -s "$(_yaml_json_real "$T/ws/workspace.yaml")" ] || { echo "the base entry was not made again"; unset -f _yaml_json; _yc_down; return 1; }
  unset -f _yaml_json
  _yc_down
}

# A writer mid-write has its temp file beside the entry and no entry yet: the reader makes the entry from
# the text, not from the temp, and leaves the temp as it is.
test_yaml_cache_a_writer_mid_write_is_never_read_as_the_entry() {
  _yc_setup || return 1
  local e tmp
  e="$(_yc_entry "$T/ws/workspace.yaml")" || { _yc_down; return 1; }
  rm -f -- "$e"
  tmp="$e.tmp.Ab3dE9"
  printf '{"name":"half' >"$tmp"
  assert_eq "$(_yqr -r .name "$T/ws/workspace.yaml")" demo || { _yc_down; return 1; }
  [ "$(cat -- "$tmp")" = '{"name":"half' ] || { echo "the writer's temp file was changed"; _yc_down; return 1; }
  _yc_down
}
