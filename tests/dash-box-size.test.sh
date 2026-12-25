# shellcheck shell=bash
# The owner's box in numbers (tests/lib/dash-box-size.json, written by tests/lib/dash-box-size.mjs from the live dashboard): the
# refresh reads a dashboard by GET and writes numbers only, and the fixture box (tests/lib/dash-fixture-box.mjs), built to the
# file's counts, is read back through its own dashboard and holds each count at least as large as the file's. The box and
# its refresh are made once for this file and shared by its two tests. The speed check on this box is tests/dash-speed.test.sh.
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/fake-units.sh"
source "$CEL_ROOT/tests/lib/dash-speed-box.sh"

CHECK="$CEL_ROOT/tests/lib/dash-box-size-check.mjs"

# the fixture box, and the refresh of its own dashboard into $BOX_SIZE_FILE: made by the first test that needs them
_box_size_refresh() {
  [ -z "${BOX_SIZE_FILE:-}" ] || return 0
  _speed_box || return 1
  BOX_SIZE_FILE="$T/box-size.json"
  if ! node "$CHECK" --box "$T/box" --out "$BOX_SIZE_FILE" > "$T/refresh.log" 2>&1; then
    cat "$T/refresh.log"; BOX_SIZE_FILE=""; return 1
  fi
}

# The refresh reads a dashboard by GET and writes numbers only: neither the committed file nor the one it wrote here holds text
# of a feed, and both have the same key paths.
test_box_size_refresh_writes_numbers_only() {
  _box_size_refresh || return 1
  local out
  out="$(node "$CHECK" --numbers "$BOX_SIZE_FILE" 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "numbers only"
}

# The fixture box holds the file's counts: read back through its own dashboard, no count is under the file's (the counts
# NOT_MATCHED in dash-box-size.mjs names with the reason excepted).
test_box_size_fixture_holds_the_file_counts() {
  _box_size_refresh || return 1
  local out
  out="$(node "$CHECK" --holds "$BOX_SIZE_FILE" 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "holds"
}
