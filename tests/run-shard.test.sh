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
  cp "$CEL_ROOT/tests/lib/suite-only.sh" "$T/tests/lib/suite-only.sh"
  mkdir -p "$T/lib" && cp "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/renames.sh" "$T/lib/"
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
  [ "$rc" -eq 1 ] || { echo "an empty shard exited $rc, not 1"; rm -rf "$T"; return 1; }
  # the check takes a count of shards and the whole suite; --using takes a file
  for spec in 0 x 1/2 '' 04; do
    rc=0; bash "$T/tests/run.sh" --check-shards "$spec" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || { echo "--check-shards '$spec' exited $rc, not 2"; rm -rf "$T"; return 1; }
  done
  rc=0; bash "$T/tests/run.sh" --check-shards 1 --shard 1/1 >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || { echo "--check-shards with --shard exited $rc, not 2"; rm -rf "$T"; return 1; }
  rc=0; bash "$T/tests/run.sh" --list --using tests/lib/nothing-here.sh >/dev/null 2>&1 || rc=$?
  rm -rf "$T"
  [ "$rc" -eq 2 ] || { echo "--using a missing file exited $rc, not 2"; return 1; }
}

# THE SHARD CHECK SEES EVERY TEST FILE, not only the files the splitter is
# given: a test under another name, in another folder or in another
# language is in no shard, so it would never run in CI. It fails the check
# until it is a tests/*.test.sh or tests/run.sh says how it runs.
test_the_shard_check_fails_on_a_test_file_that_is_in_no_shard() {
  local T out rc f
  T="$(mktemp -d)"
  _rs_suite "$T" alpha bravo charlie
  printf '30\talpha.test.sh\n' > "$T/tests/shard-times.txt"
  printf 'helper() { :; }\n' > "$T/tests/lib/kit.sh"
  mkdir -p "$T/tests/fixtures/ws" && printf 'x\n' > "$T/tests/fixtures/ws/workspace.yaml"
  out="$(bash "$T/tests/run.sh" --check-shards 2 2>&1)" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "3 files, each in exactly one of 2 shards" || { rm -rf "$T"; return 1; }
  for f in delta.test.mjs echo_test.sh sub/foxtrot.test.sh lib/golf.test.sh fixtures/hotel.test.py; do
    mkdir -p "$(dirname "$T/tests/$f")"; printf 'test_x() { :; }\n' > "$T/tests/$f"
    rc=0; out="$(bash "$T/tests/run.sh" --check-shards 2 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || { echo "the check passed with tests/$f in no shard"; printf '%s\n' "$out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "tests/$f is in no shard" || { rm -rf "$T"; return 1; }
    rm -f "$T/tests/$f"
  done
  out="$(bash "$T/tests/run.sh" --check-shards 2 2>&1)" || { printf '%s\n' "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# CI BUILDS THE SANDBOX IMAGE ONLY FOR A SHARD THAT USES IT: one whose
# `--list --using <the image helper in tests/lib>` is not empty
# (.github/workflows/ci.yml). A test that reaches the helper through another
# - a lib file, a fixture sourcing a lib file - uses it as surely as one that
# sources it, and its shard must build it. (The helper here is a stand-in by
# another name: a file naming the real one is taken for a user, and would
# have this file's own shard build the image for nothing.)
test_a_test_reaching_the_sandbox_image_through_a_lib_file_lands_in_a_shard_that_builds_it() {
  local T n i part users want rc img=tests/lib/image.sh
  T="$(mktemp -d)"
  _rs_suite "$T" direct vialib deep plain1 plain2 plain3 plain4
  printf 'image_build() { :; }\n' > "$T/$img"
  mkdir -p "$T/tests/fixtures"
  printf 'source "$CEL_ROOT/tests/lib/image.sh"\n' > "$T/tests/lib/docker-kit.sh"
  printf '. "$CEL_ROOT/tests/lib/docker-kit.sh"\n' > "$T/tests/fixtures/deep-kit.sh"
  printf 'source "$CEL_ROOT/tests/lib/image.sh"\n' >> "$T/tests/direct.test.sh"
  printf 'source "$CEL_ROOT/tests/lib/docker-kit.sh"\n' >> "$T/tests/vialib.test.sh"
  printf 'source "$CEL_ROOT/tests/fixtures/deep-kit.sh"\n' >> "$T/tests/deep.test.sh"
  printf '# shellcheck source=tests/lib/assert.sh\n' >> "$T/tests/plain1.test.sh"
  printf '40\tdirect.test.sh\n30\tvialib.test.sh\n20\tdeep.test.sh\n10\tplain1.test.sh\n' > "$T/tests/shard-times.txt"
  assert_eq "$(bash "$T/tests/run.sh" --list --using "$img" | LC_ALL=C sort | paste -sd' ')" \
    "deep.test.sh direct.test.sh vialib.test.sh" || { rm -rf "$T"; return 1; }
  for n in 1 2 3; do
    for i in $(seq 1 "$n"); do
      part="$(bash "$T/tests/run.sh" --shard "$i/$n" --list)"
      users="$(bash "$T/tests/run.sh" --shard "$i/$n" --list --using "$img" | LC_ALL=C sort | paste -sd' ')"
      want="$(grep -xE 'direct.test.sh|vialib.test.sh|deep.test.sh' <<<"$part" | LC_ALL=C sort | paste -sd' ')"
      assert_eq "$want" "$users" || { echo "shard $i/$n"; rm -rf "$T"; return 1; }
    done
  done
  # a run of a part that uses nothing of it runs nothing, and says so
  rc=0; bash "$T/tests/run.sh" --no-lock plain2.test.sh --using "$img" >/dev/null 2>&1 || rc=$?
  rm -rf "$T"
  [ "$rc" -eq 1 ] || { echo "a run that used nothing exited $rc, not 1"; return 1; }
}

# The real suite, split as CI splits it (.github/workflows/ci.yml, plan: the
# shard count lives there only).
test_the_suites_ci_shards_pass_the_shard_check() {
  local n out
  n="$(sed -n 's/^ *SHARDS: *\([0-9][0-9]*\).*/\1/p' "$CEL_ROOT/.github/workflows/ci.yml")"
  [ -n "$n" ] || { echo "no SHARDS: in .github/workflows/ci.yml"; return 1; }
  out="$(bash "$CEL_ROOT/tests/run.sh" --check-shards "$n" 2>&1)" || { printf '%s\n' "$out"; return 1; }
}
