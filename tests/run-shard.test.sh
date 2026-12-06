# shellcheck shell=bash
# tests/run.sh --shard i/n: CI runs the suite as parallel parts, and a part
# that drops a file, or two parts that both run one, is a gate that silently
# tests less (or twice) than it says. Every file must land in exactly one
# part, the same part on every machine, balanced by tests/shard-times.txt.

# A miniature suite: its own runner, one passing test per file, a times file.
_rs_suite() { # <dir> <file>... - each file "name" becomes tests/name.test.sh
  local T="$1" f; shift
  mkdir -p "$T/tests/lib"
  cp "$CEL_ROOT/tests/run.sh" "$T/tests/run.sh"
  cp "$CEL_ROOT/tests/lib/assert.sh" "$T/tests/lib/assert.sh"
  for f in "$@"; do
    printf 'test_%s_runs() { :; }\n' "${f//-/_}" > "$T/tests/$f.test.sh"
  done
}

_rs_parts() { # <dir> <n> - every part's list, "<i> <file>" per line
  local i
  for i in $(seq 1 "$2"); do
    bash "$1/tests/run.sh" --shard "$i/$2" --list | sed "s/^/$i /" || return 1
  done
}

test_every_file_lands_in_exactly_one_shard_and_always_the_same_one() {
  local T n parts again
  T="$(mktemp -d)"
  _rs_suite "$T" alpha bravo charlie delta echo foxtrot golf
  printf '# seconds\tfile\n40\talpha.test.sh\n5\tbravo.test.sh\n30\tcharlie.test.sh\n' > "$T/tests/shard-times.txt"
  for n in 1 2 3 4 7; do
    parts="$(_rs_parts "$T" "$n")" || { rm -rf "$T"; return 1; }
    # the parts together are the whole suite, each file once
    assert_eq "$(bash "$T/tests/run.sh" --list | LC_ALL=C sort)" \
      "$(printf '%s\n' "$parts" | awk '{print $2}' | LC_ALL=C sort)" || { rm -rf "$T"; return 1; }
    assert_eq "" "$(printf '%s\n' "$parts" | awk '{print $2}' | LC_ALL=C sort | uniq -d)" || { rm -rf "$T"; return 1; }
    again="$(_rs_parts "$T" "$n")"
    assert_eq "$parts" "$again" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

test_shards_balance_by_recorded_seconds_not_file_count() {
  local T one two
  T="$(mktemp -d)"
  _rs_suite "$T" heavy light1 light2 light3 light4
  printf '100\theavy.test.sh\n10\tlight1.test.sh\n10\tlight2.test.sh\n10\tlight3.test.sh\n10\tlight4.test.sh\n' \
    > "$T/tests/shard-times.txt"
  one="$(bash "$T/tests/run.sh" --shard 1/2 --list)"
  two="$(bash "$T/tests/run.sh" --shard 2/2 --list | LC_ALL=C sort | paste -sd' ')"
  rm -rf "$T"
  # the 100-second file outweighs the four 10-second ones together
  assert_eq "heavy.test.sh" "$one" || return 1
  assert_eq "light1.test.sh light2.test.sh light3.test.sh light4.test.sh" "$two"
}

test_a_shard_runs_only_its_own_files() {
  local T mine out rc=0 f
  T="$(mktemp -d)"
  _rs_suite "$T" alpha bravo charlie delta
  mine="$(bash "$T/tests/run.sh" --shard 2/2 --list)"
  out="$(bash "$T/tests/run.sh" --no-lock --shard 2/2 2>&1)" || rc=$?
  rm -rf "$T"
  [ "$rc" -eq 0 ] || { printf '%s\n' "$out"; return 1; }
  assert_contains "$out" "$(printf '%s\n' "$mine" | wc -l | tr -d ' ') passed, 0 failed" || return 1
  for f in alpha bravo charlie delta; do
    case $'\n'"$mine"$'\n' in
      *$'\n'"$f.test.sh"$'\n'*) assert_contains "$out" "test_${f}_runs" || return 1 ;;
      *) case "$out" in *"test_${f}_runs"*) echo "shard 2/2 ran $f.test.sh, which is not in it"; return 1 ;; esac ;;
    esac
  done
}

test_a_malformed_shard_is_refused_before_anything_runs() {
  local T spec rc
  T="$(mktemp -d)"
  _rs_suite "$T" alpha
  for spec in 0/4 5/4 1/0 x/2 1/2/3 2 ''; do
    rc=0; bash "$T/tests/run.sh" --shard "$spec" --list >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || { echo "--shard '$spec' exited $rc, not 2"; rm -rf "$T"; return 1; }
  done
  # more parts than files: a part with nothing in it is a failure, not a pass
  rc=0; bash "$T/tests/run.sh" --shard 2/2 --list >/dev/null 2>&1 || rc=$?
  rm -rf "$T"
  [ "$rc" -eq 1 ] || { echo "an empty shard exited $rc, not 1"; return 1; }
}

# The real suite, split as CI splits it (.github/workflows/ci.yml, plan).
test_the_suites_four_ci_shards_are_the_whole_suite() {
  local all parts
  all="$(bash "$CEL_ROOT/tests/run.sh" --list | LC_ALL=C sort)"
  parts="$(_rs_parts "$CEL_ROOT" 4 | awk '{print $2}' | LC_ALL=C sort)"
  assert_eq "$all" "$parts"
}
