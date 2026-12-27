# shellcheck shell=bash
# The yaml-json cache (lib/yaml.sh): a read is a use that cel gc counts, and a reader whose entry a gc pass
# removes under it makes the entry again. The removal is the one a gc pass makes (rust/crates/cel-gc
# caches.rs): an entry out of its name, then gone. Its age rule is in the Rust tests.

source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/yaml.sh"
source "$CEL_ROOT/lib/config.sh"

# THE BOX CONFIG, PARSED ONCE (b263). Warmed, a shell and its subshells read it with no yq and give yq's own
# answers; an edit is seen at once; and nothing of it, a key least of all, is written anywhere.
test_config_warmed_reads_answer_as_yq_does_without_starting_it() {
  _yc_setup || return 1
  local real warm f="$T/config.yaml" k
  real="$(command -v yq)"
  mkdir -p "$T/bin"
  printf '#!/bin/sh\necho x >> "%s/yq.log"\nexec "%s" "$@"\n' "$T" "$real" >"$T/bin/yq"; chmod +x "$T/bin/yq"
  printf 'classifier:\n  key: sk-test-secret\n  tries: 3\n  on: false\n  who: "a: b"\npools:\n  work: {accounts: [x, "y z"]}\nbare: text\n' >"$f"
  export CEL_CONFIG_FILE="$f"
  _yc_all() {
    for k in "classifier key" "classifier tries" "classifier on" "classifier who" "classifier none" "pools work" "bare word" "gone x"; do
      # shellcheck disable=SC2086
      printf '%s=[%s][%s]\n' "$k" "$(cel_config_get $k)" "$(cel_config_get_json $k)"
    done
  }
  local PATH="$T/bin:$PATH" cold
  cold="$(_yc_all)"; : >"$T/yq.log"
  cel_config_warm
  assert_eq "$(wc -l <"$T/yq.log")" 1 || { _yc_down; return 1; }
  warm="$(_yc_all)"
  assert_eq "$warm" "$cold" || { _yc_down; return 1; }
  assert_eq "$(wc -l <"$T/yq.log")" 1 || { echo "a warmed read started yq"; _yc_down; return 1; }
  assert_contains "$warm" 'classifier key=[sk-test-secret]["sk-test-secret"]' || { _yc_down; return 1; }
  # an edit of the same length, and its time put back
  touch -r "$f" "$T/when"; sed -i 's/tries: 3/tries: 4/' "$f"; touch -r "$T/when" "$f"
  assert_eq "$(cel_config_get classifier tries)" 4 || { echo "an edit was not seen"; _yc_down; return 1; }
  # another file, and none
  printf 'classifier:\n  tries: 9\n' >"$T/other.yaml"
  assert_eq "$(CEL_CONFIG_FILE="$T/other.yaml" cel_config_get classifier tries)" 9 || { _yc_down; return 1; }
  rm "$f"
  assert_eq "$(cel_config_get classifier tries)" "" || { _yc_down; return 1; }
  if grep -rq 'sk-test-secret' "$CEL_YAML_CACHE"; then echo "the key was written to the cache"; _yc_down; return 1; fi
  # a file that does not parse is remembered as nothing
  printf 'a: [\n' >"$f"; cel_config_warm
  assert_eq "$(cel_config_get a b)" "" || { _yc_down; return 1; }
  ! cel_config_get_json a b || { echo "an unreadable config answered"; _yc_down; return 1; }
  unset CEL_CONFIG_FILE
  _yc_down
}

_yc_setup() { # -> T: a fresh cache folder and a workspace with a YAML file
  T="$(mktemp -d)"
  export CEL_YAML_CACHE="$T/yaml-json"
  mkdir -p "$T/ws" "$CEL_YAML_CACHE"
  printf 'role_profiles:\n  x: 1\nname: demo\n' >"$T/ws/workspace.yaml"
}

_yc_down() { rm -rf "$T"; unset CEL_YAML_CACHE; }

# THE MEMO FILE IS PRIVATE AND WHOLE (b281): it is written as an entry is, through a temp file of its own that is renamed
# into place, so it is 0600 whatever the umask, and no temp file is left beside it.
test_yaml_cache_the_memo_file_is_private_and_leaves_no_temp() {
  _yc_setup || return 1
  local f="$T/ws/workspace.yaml" mm mode left
  _yc_entry "$f" >/dev/null || { _yc_down; return 1; }
  mm="$CEL_YAML_CACHE/memo-${f//\//%}"
  [ -f "$mm" ] || { echo "no memo file was written" >&2; _yc_down; return 1; }
  mode="$(stat -c %a "$mm")"
  assert_eq "$mode" 600 || { _yc_down; return 1; }
  left="$(find "$CEL_YAML_CACHE" -name '*.tmp.*' | wc -l)"
  assert_eq "$left" 0 || { _yc_down; return 1; }
  _yc_down
}

# ANOTHER PROCESS TAKES AN ENTRY FOR ITS OWN TEXT ONLY (b281): a fresh process converts a file and leaves its memo file; the
# same file edited in place, at the same size, must read as its new text in a fresh process, never as the old entry; and a
# fresh process that reads the same text again gets the entry for it.
test_yaml_cache_another_process_takes_an_entry_for_its_own_text_only() {
  _yc_setup || return 1
  local f="$T/ws/workspace.yaml" got again
  _yc_entry "$f" >/dev/null || { _yc_down; return 1; }
  printf 'role_profiles:\n  x: 2\nname: demo\n' >"$f"
  got="$(_yc_entry "$f")" || { _yc_down; return 1; }
  assert_eq "$(jq -r '.role_profiles.x' "$got")" 2 || { _yc_down; return 1; }
  again="$(_yc_entry "$f")" || { _yc_down; return 1; }
  assert_eq "$again" "$got" || { _yc_down; return 1; }
  _yc_down
}

# A CACHE THAT CANNOT BE WRITTEN STILL ANSWERS (b281): the entry is there, its memo file is not and cannot be made. The read gives
# the entry, also in a caller that ends at the first failed command.
test_yaml_cache_a_memo_that_cannot_be_written_does_not_end_the_read() {
  _yc_setup || return 1
  local f="$T/ws/workspace.yaml" got again
  got="$(_yc_entry "$f")" || { _yc_down; return 1; }
  rm -f "$CEL_YAML_CACHE/memo-"*
  again="$(/bin/bash -c 'set -e; source "$1"; source "$2"; mktemp() { return 1; }; _yaml_json "$3" >/dev/null; printf "%s" "$_YAML_JSON_PATH"' \
    _ "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/yaml.sh" "$f")" || { echo "the read ended the caller"; _yc_down; return 1; }
  assert_eq "$again" "$got" || { _yc_down; return 1; }
  _yc_down
}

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
    echo "note: the access time was not checked: $T is on a noatime mount, where a read records none"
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
    _YAML_JSON_PATH="$p"   # as _yaml_json leaves it
    printf '%s' "$p"
  }
  got="$(_yqr -r .name "$T/ws/workspace.yaml")"
  assert_eq "$got" demo || { unset -f _yaml_json; _yc_down; return 1; }
  [ -s "$(_yaml_json_real "$T/ws/workspace.yaml")" ] || { echo "the entry was not made again"; unset -f _yaml_json; _yc_down; return 1; }
  unset -f _yaml_json
  _yc_down
}

# A read that is given no path fails: it does not open the entry the shell read last, which is another file's.
test_yaml_cache_a_read_given_no_path_never_answers_with_another_files_entry() {
  _yc_setup || return 1
  local got
  printf 'name: other\n' >"$T/other.yaml"
  got="$(_yaml_pin _yaml_json "$T/other.yaml" || exit 1
    _yaml_json() { return 0; }
    if _yqr -r .name "$T/ws/workspace.yaml"; then echo answered; else echo failed; fi)"
  assert_eq "$got" failed || { _yc_down; return 1; }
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
    _YAML_JSON_PATH="$p"   # as _yaml_json leaves it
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
