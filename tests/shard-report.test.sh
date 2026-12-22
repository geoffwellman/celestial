# shellcheck shell=bash
# tools/ci/shard-report.sh: a regression shard that runs past its 10-minute mark on main says so, once per run, as a CI
# warning, naming the files that grew against tests/shard-times.txt. It reads the shard's RAW per-test times - what
# tests/run.sh writes to $CEL_TEST_TIMES: "<milliseconds> <file> <test>", many rows per file - sums them per file
# the way CI's "Seconds per file" step does, and never fails the job.

_sr_run() { # <elapsed seconds> <raw test times> <shard-times> -> the report's output, then "@status=<exit>"
  local out rc=0
  out="$(/bin/bash "$CEL_ROOT/tools/ci/shard-report.sh" "$1" "$2" "$3" 2>&1)" || rc=$?
  printf '%s@status=%s' "$out" "$rc"
}

# Raw rows: alpha takes 400 s over three rows, bravo 104 s over two, charlie 95 s over two. Only alpha grew by 30 s or more.
_sr_raw() { # <dir> -> the raw times file, and the recorded shard times beside it
  printf '100\talpha.test.sh\n100\tbravo.test.sh\n100\tcharlie.test.sh\n' > "$1/shard-times.txt"
  printf '150000 alpha.test.sh test_one\n120000 alpha.test.sh test_two\n130000 alpha.test.sh test_three\n' > "$1/test-times"
  printf '60000 bravo.test.sh test_a\n44000 bravo.test.sh test_b\n' >> "$1/test-times"
  printf '50000 charlie.test.sh test_x\n45000 charlie.test.sh test_y\n' >> "$1/test-times"
}

test_shard_over_ten_minutes_names_the_files_that_grew_from_raw_rows() {
  local T; T="$(mktemp -d)"
  _sr_raw "$T"
  local out; out="$(_sr_run 700 "$T/test-times" "$T/shard-times.txt")"
  rm -rf "$T"
  assert_contains "$out" "::warning"
  assert_contains "$out" "alpha.test.sh (+300 s, 100 s -> 400 s)"
  assert_contains "$out" "@status=0"
  case "$out" in *bravo.test.sh*) echo "bravo moved +4 s and must not be named: $out"; return 1 ;; esac
}

test_shard_under_ten_minutes_says_nothing() {
  local T; T="$(mktemp -d)"
  _sr_raw "$T"
  local out; out="$(_sr_run 599 "$T/test-times" "$T/shard-times.txt")"
  rm -rf "$T"
  assert_eq "${out%@status=*}" ""
  assert_contains "$out" "@status=0"
}

test_a_missing_times_file_never_fails_the_shard() {
  local T; T="$(mktemp -d)"
  local out; out="$(_sr_run 700 "$T/no-such-test-times" "$T/no-such-shard-times.txt")"
  rm -rf "$T"
  assert_contains "$out" "@status=0"
}
