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
  mkdir -p "$T/lib" && cp "$CEL_ROOT/lib/common.sh" "$CEL_ROOT/lib/renames.sh" "$CEL_ROOT/lib/rustenv.sh" "$T/lib/"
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

# A test that stepped aside is in the passed count; the last line says how many did, and nothing when none did.
test_the_summary_counts_the_tests_that_stepped_aside() {
  local T out
  T="$(mktemp -d)"
  _rs_suite "$T" alpha bravo charlie
  out="$(bash "$T/tests/run.sh" 2>&1 | tail -n 1)"
  assert_eq "$out" "3 passed, 0 failed" || { rm -rf "$T"; return 1; }
  printf 'test_bravo_runs() { echo "note: stepped aside: no widget here"; }\ntest_bravo_says() { echo "note: read 3 widgets"; }\n' > "$T/tests/bravo.test.sh"
  printf 'test_charlie_runs() { echo "note: stepped aside: no gadget here"; return 1; }\n' > "$T/tests/charlie.test.sh"
  out="$(bash "$T/tests/run.sh" 2>&1 | tail -n 1)"
  # one that failed is a failure, whatever it said
  assert_eq "$out" "3 passed, 1 failed - 1 of the passed stepped aside and checked nothing" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A test that passes and says SKIP checked nothing: the run shows its words under its name and counts it, on either stream. A word
# that only begins that way, or SKIP within a line, is none.
test_a_passing_tests_skip_is_shown_and_counted_never_dropped() {
  local T out
  T="$(mktemp -d)"
  _rs_suite "$T" alpha bravo
  cat > "$T/tests/alpha.test.sh" <<'SH'
test_alpha_colon() { echo "SKIP: no widget here"; }
test_alpha_stderr() { echo "SKIP (not proof): no gadget here" >&2; }
test_alpha_other() { echo "SKIPPED_ROWS=3"; echo "read 3, SKIP 1"; }
SH
  out="$(bash "$T/tests/run.sh" 2>&1 | sed 's/\x1b\[[0-9;]*m//g')"
  assert_contains "$out" "       note: stepped aside: no widget here" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "       note: stepped aside (not proof): no gadget here" || { rm -rf "$T"; return 1; }
  assert_eq "$(tail -n 1 <<<"$out")" "4 passed, 0 failed - 2 of the passed stepped aside and checked nothing" || { rm -rf "$T"; return 1; }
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

# A part runs its pool files two at a time, and its serial files alone after them. Four 20-second pool files take 40 s
# in a part (two lanes of 20 + 20), and the 30-second serial file takes a part of its own. A half-sum model would have
# put one pool file beside the serial file (30 + 10 < 40 + 0), so this is the two-lane model's partition.
test_a_serial_file_runs_alone_and_the_pool_files_share_the_other_part() {
  local T one two
  T="$(mktemp -d)"
  _rs_suite "$T" suite-lock alpha beta gamma delta
  printf '30\tsuite-lock.test.sh\n20\talpha.test.sh\n20\tbeta.test.sh\n20\tgamma.test.sh\n20\tdelta.test.sh\n' > "$T/tests/shard-times.txt"
  one="$(bash "$T/tests/run.sh" --shard 1/2 --list)"
  two="$(bash "$T/tests/run.sh" --shard 2/2 --list | LC_ALL=C sort | paste -sd' ')"
  rm -rf "$T"
  assert_eq "suite-lock.test.sh" "$one" || return 1
  assert_eq "alpha.test.sh beta.test.sh delta.test.sh gamma.test.sh" "$two"
}

# TWO SETUPS DO NOT SHARE A PART WHILE ANOTHER HAS ROOM. The sandbox image and the gc parity base each cost their part
# once. The two 100-second files that need them go to different parts (sharing one would add both setups to a part the
# other part can take the second file in for 33 s), and the short files then go to the part that has room.
test_two_setups_do_not_land_on_one_part_while_the_other_has_room() {
  local T p1 p2 users1 users2 si=sandbox-image gc=gc-parity-base
  T="$(mktemp -d)"
  _rs_suite "$T" sbx gcp light1 light2 light3 light4
  printf 'image_build() { :; }\n' > "$T/tests/lib/$si.sh"
  printf 'gc_base() { :; }\n' > "$T/tests/lib/$gc.sh"
  printf 'source "$CEL_ROOT/tests/lib/%s.sh"\n' "$si" >> "$T/tests/sbx.test.sh"
  printf 'source "$CEL_ROOT/tests/lib/%s.sh"\n' "$gc" >> "$T/tests/gcp.test.sh"
  printf '100\tsbx.test.sh\n100\tgcp.test.sh\n10\tlight1.test.sh\n10\tlight2.test.sh\n10\tlight3.test.sh\n10\tlight4.test.sh\n' \
    > "$T/tests/shard-times.txt"
  p1="$(bash "$T/tests/run.sh" --shard 1/2 --list)"
  p2="$(bash "$T/tests/run.sh" --shard 2/2 --list)"
  rm -rf "$T"
  users1="$(grep -cE '^(sbx|gcp)\.test\.sh$' <<<"$p1")"
  users2="$(grep -cE '^(sbx|gcp)\.test\.sh$' <<<"$p2")"
  assert_eq "$users1 $users2" "1 1"
}

# THE POOL STARTS LONGEST FIRST, WHATEVER THE PLANNER PLACED FIRST. The planner places the sandbox user (a file that
# needs a setup) first, but the runner starts its pool by time, names breaking ties: the 100-second file starts before
# the 38-second one (no time listed, so the mean), then the 10-second file, then the 5-second sandbox user. One job, so
# the report comes in start order.
test_the_pool_starts_longest_first_even_when_the_planner_places_a_setup_user_first() {
  local T order rc=0
  T="$(mktemp -d)"
  _rs_image_suite "$T"
  _rs_suite "$T" long short
  printf '5\tuses.test.sh\n10\tshort.test.sh\n100\tlong.test.sh\n' > "$T/tests/shard-times.txt"
  CEL_TEST_JOBS=1 _rs_image_run "$T" --no-lock
  [ "$RS_RC" -eq 0 ] || { printf '%s\n' "$RS_OUT"; rm -rf "$T"; return 1; }
  order="$(grep -o 'test_[a-z]*_runs' <<<"$RS_OUT" | paste -sd' ')"
  rm -rf "$T"
  assert_eq "$order" "test_long_runs test_plain_runs test_short_runs test_uses_runs"
}

# A FILE LONGER THAN AN EVEN SHARE SETS ITS PART'S TIME, and the files that fit beside it on its second lane share its
# part. long (100 s) and eight 30-second files: the other part takes six of the eight until its two lanes reach 90 s,
# and the 100-second part takes the last two on its second lane (60 s, under its 100 s).
test_a_file_longer_than_an_even_share_shares_its_part_with_the_files_that_fit_beside_it() {
  local T one two
  T="$(mktemp -d)"
  _rs_suite "$T" long a b c d e f g h
  printf '100\tlong.test.sh\n30\ta.test.sh\n30\tb.test.sh\n30\tc.test.sh\n30\td.test.sh\n30\te.test.sh\n30\tf.test.sh\n30\tg.test.sh\n30\th.test.sh\n' \
    > "$T/tests/shard-times.txt"
  one="$(bash "$T/tests/run.sh" --shard 1/2 --list | LC_ALL=C sort | paste -sd' ')"
  two="$(bash "$T/tests/run.sh" --shard 2/2 --list | LC_ALL=C sort | paste -sd' ')"
  rm -rf "$T"
  assert_eq "$one" "g.test.sh h.test.sh long.test.sh" || return 1
  assert_eq "$two" "a.test.sh b.test.sh c.test.sh d.test.sh e.test.sh f.test.sh"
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

# THE RUNNER BUILDS THE SANDBOX IMAGE ITSELF, OUTSIDE THE FENCE, before a run whose files use it (b185): a build
# from inside a test's network namespace cannot reach the registry. A miniature suite holds the real image helper
# (copied under its own name, which this file never spells out: a file naming it is taken for a user, and its shard
# would build the image for nothing), a docker/sandbox-base/ for its tag, uses.test.sh naming the helper and
# plain.test.sh not. Its docker is a fake on PATH that logs each call - its words, the test it ran in (CEL_SUITE_TEST,
# which the runner sets for each of its tests), its HOME and its proxy - and each test appends "test" to the same log,
# so the log is the order. A run inside a test reuses that test's fence, so the network namespace is the same either
# way; what shows the build is outside the fence is that it is the runner's own child, before any of its tests, with
# its caller's environment (this test's name and HOME), never one of its own tests'.
_rs_image_suite() { # <dir> -> the miniature suite, $1/bin/docker and $1/docker.log
  local T="$1" si=sandbox-image
  _rs_suite "$T" plain
  cp "$CEL_ROOT/tests/lib/$si.sh" "$T/tests/lib/$si.sh"
  mkdir -p "$T/docker/sandbox-base" "$T/bin"
  printf 'FROM scratch\n' > "$T/docker/sandbox-base/Dockerfile"
  printf '# the docker tests use tests/lib/%s.sh\ntest_uses_runs() { printf "test\\n" >> "$RS_DOCKER_DIR/docker.log"; }\n' \
    "$si" > "$T/tests/uses.test.sh"
  : > "$T/docker.log"
  cat > "$T/bin/docker" <<'EOS'
#!/bin/sh
printf '%s|test=%s|home=%s|proxy=%s%s\n' "$*" "${CEL_SUITE_TEST-}" "$HOME" "${HTTPS_PROXY-}" "${https_proxy-}" >> "$RS_DOCKER_DIR/docker.log"
case "$1" in
  info) [ ! -e "$RS_DOCKER_DIR/NODOCKER" ] ;;
  image) [ -e "$RS_DOCKER_DIR/image" ] ;;
  build)
    [ ! -e "$RS_DOCKER_DIR/FAILBUILD" ] || { echo "step 3/9 failed" >&2; exit 1; }
    [ ! -e "$RS_DOCKER_DIR/SLOWBUILD" ] || sleep 30
    : > "$RS_DOCKER_DIR/image"; echo sha256:fake ;;
esac
EOS
  chmod +x "$T/bin/docker"
}
_rs_image_run() { # <dir> <run.sh args...> -> RS_OUT, RS_RC: the miniature suite's runner, with the fake docker first on PATH
  local T="$1"; shift
  RS_RC=0; RS_OUT="$(RS_DOCKER_DIR="$T" PATH="$T/bin:$PATH" bash "$T/tests/run.sh" "$@" 2>&1)" || RS_RC=$?
}

test_a_run_using_the_sandbox_image_builds_it_once_outside_the_fence_before_its_tests_and_reuses_it_after() {
  local T build
  T="$(mktemp -d)"
  _rs_image_suite "$T"
  _rs_image_run "$T" --no-lock uses.test.sh
  [ "$RS_RC" -eq 0 ] || { printf '%s\n' "$RS_OUT"; rm -rf "$T"; return 1; }
  assert_contains "$RS_OUT" "sandbox test image: built" || { cat "$T/docker.log"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^build ' "$T/docker.log")" 1 || { cat "$T/docker.log"; rm -rf "$T"; return 1; }
  # before the file's test, and in no test of the run: the runner's own child, with its caller's (this test's) test
  # name and HOME, and without the suite's dead proxy
  assert_eq "$(grep -nE '^build |^test$' "$T/docker.log" | cut -d: -f2- | cut -c1-5 | paste -sd' ')" "build test" \
    || { cat "$T/docker.log"; rm -rf "$T"; return 1; }
  build="$(grep '^build ' "$T/docker.log")"
  assert_contains "$build" "|test=${CEL_SUITE_TEST-}|home=$HOME|proxy=" || { rm -rf "$T"; return 1; }
  case "$build" in *127.0.0.1:9*) echo "the build got the suite's dead proxy: $build"; rm -rf "$T"; return 1 ;; esac
  # present now: looked up, not built again, and the run says so
  : > "$T/docker.log"
  _rs_image_run "$T" --no-lock uses.test.sh
  [ "$RS_RC" -eq 0 ] || { printf '%s\n' "$RS_OUT"; rm -rf "$T"; return 1; }
  assert_contains "$RS_OUT" "sandbox test image: present" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^image inspect ' "$T/docker.log")" 1 || { cat "$T/docker.log"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^build ' "$T/docker.log")" 0 || { cat "$T/docker.log"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_the_sandbox_image_is_not_built_for_a_list_a_shard_check_a_run_that_does_not_use_it_or_without_docker() {
  local T si=sandbox-image
  T="$(mktemp -d)"
  _rs_image_suite "$T"
  _rs_image_run "$T" --no-lock plain.test.sh
  [ "$RS_RC" -eq 0 ] || { printf '%s\n' "$RS_OUT"; rm -rf "$T"; return 1; }
  _rs_image_run "$T" --list
  assert_eq "$(printf '%s\n' "$RS_OUT" | LC_ALL=C sort | paste -sd' ')" "plain.test.sh uses.test.sh" || { rm -rf "$T"; return 1; }
  _rs_image_run "$T" --list --using "tests/lib/$si.sh"
  assert_eq "$RS_OUT" "uses.test.sh" || { rm -rf "$T"; return 1; }
  _rs_image_run "$T" --check-shards 1
  [ "$RS_RC" -eq 0 ] || { printf '%s\n' "$RS_OUT"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/docker.log")" "" || { rm -rf "$T"; return 1; }
  # a run that uses it where Docker is not usable asks docker info alone, and says so
  : > "$T/NODOCKER"
  _rs_image_run "$T" --no-lock uses.test.sh
  [ "$RS_RC" -eq 0 ] || { printf '%s\n' "$RS_OUT"; rm -rf "$T"; return 1; }
  assert_contains "$RS_OUT" "sandbox test image: not built - Docker is not usable here" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -v '^test$' "$T/docker.log" | cut -d'|' -f1)" "info" || { cat "$T/docker.log"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A BUILD THAT FAILS, OR OUTLASTS ITS LIMIT, DOES NOT STOP THE RUN: the run says why in one line and its tests run
# (the docker tests then fail with their own message).
test_a_failed_or_overlong_sandbox_image_build_is_reported_and_the_run_goes_on() {
  local T
  T="$(mktemp -d)"
  _rs_image_suite "$T"
  : > "$T/FAILBUILD"
  _rs_image_run "$T" --no-lock uses.test.sh
  [ "$RS_RC" -eq 0 ] || { printf '%s\n' "$RS_OUT"; rm -rf "$T"; return 1; }
  assert_contains "$RS_OUT" "sandbox test image: could not build - step 3/9 failed" || { rm -rf "$T"; return 1; }
  assert_contains "$RS_OUT" "1 passed, 0 failed" || { rm -rf "$T"; return 1; }
  rm -f "$T/FAILBUILD"; : > "$T/SLOWBUILD"
  RS_RC=0; RS_OUT="$(CEL_TEST_IMAGE_TIMEOUT=1 RS_DOCKER_DIR="$T" PATH="$T/bin:$PATH" bash "$T/tests/run.sh" --no-lock uses.test.sh 2>&1)" || RS_RC=$?
  [ "$RS_RC" -eq 0 ] || { printf '%s\n' "$RS_OUT"; rm -rf "$T"; return 1; }
  assert_contains "$RS_OUT" "sandbox test image: could not build - timed out after 1s (CEL_TEST_IMAGE_TIMEOUT)" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The real suite, split as CI splits it (.github/workflows/ci.yml, plan: the
# shard count lives there only).
test_the_suites_ci_shards_pass_the_shard_check() {
  local n out
  n="$(sed -n 's/^ *SHARDS: *\([0-9][0-9]*\).*/\1/p' "$CEL_ROOT/.github/workflows/ci.yml")"
  [ -n "$n" ] || { echo "no SHARDS: in .github/workflows/ci.yml"; return 1; }
  out="$(bash "$CEL_ROOT/tests/run.sh" --check-shards "$n" 2>&1)" || { printf '%s\n' "$out"; return 1; }
}
