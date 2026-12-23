# shellcheck shell=bash
# A RUN'S SCRATCH FOLDER GOES WHEN THE RUN ENDS, ON TERM AND ON INT (tests/lib/suite-tmp.sh, which tests/run.sh calls
# as its first step after making the folder). The folder is the one a run's fixtures live in: under TMPDIR, which is
# ~/.cache/cel-tmp on the box. These tests drive the same helper in plain bash processes - a test run cannot start a
# run of its own, since it already sits inside the kernel fence - and read the folder's name back from each process.

# The helper is the block between BEGIN and END SUITE TMP in tests/run.sh; each call writes it out to a file the test
# can source, in the run's own folder.
_st_helper() {
  local h
  h="$(mktemp "${TMPDIR:-/tmp}/suite-tmp-helper.XXXXXX")" || return 1
  sed -n '/^# BEGIN SUITE TMP$/,/^# END SUITE TMP$/p' "$CEL_ROOT/tests/run.sh" > "$h" || return 1
  printf '%s' "$h"
}

# A process that makes a cel-tests folder under <dir>/tmp, writes its name to <dir>/made, then runs <wait command>.
# Its pid is left in _ST_PID.
_st_start() { # <dir> <wait command>
  local d="$1" i
  shift
  mkdir -p "$d/tmp" || return 1
  # INT and TERM at their default disposition: a background job of a non-interactive shell starts with INT ignored
  TMPDIR="$d/tmp" env --default-signal=INT,TERM /bin/bash -c '. "$1" && suite_tmp_make cel-tests && printf "%s" "$TMPDIR" > "$2" && eval "$3"' \
    _ "$(_st_helper)" "$d/made" "$1" >/dev/null 2>&1 &
  _ST_PID=$!
  for i in $(seq 1 200); do [ -s "$d/made" ] && return 0; sleep 0.02; done
  kill "$_ST_PID" 2>/dev/null
  return 1
}

test_a_folder_goes_when_the_process_ends_normally() {
  local d made; d="$(mktemp -d)"; mkdir -p "$d/tmp"
  TMPDIR="$d/tmp" /bin/bash -c '. "$1" && suite_tmp_make cel-tests && printf "%s" "$TMPDIR" > "$2"' \
    _ "$(_st_helper)" "$d/made" || { rm -rf "$d"; return 1; }
  made="$(cat "$d/made")"
  case "${made##*/}" in
    cel-tests.??????) ;;
    *) echo "the process made no run folder: [$made]"; rm -rf "$d"; return 1 ;;
  esac
  [ ! -e "$made" ] || { echo "the folder is left behind: $made"; rm -rf "$d"; return 1; }
  rm -rf "$d"
}

test_a_folder_goes_when_the_process_is_terminated_while_it_waits() {
  local d made; d="$(mktemp -d)"
  _st_start "$d" 'sleep 30 & wait' || { rm -rf "$d"; echo "the process made no folder"; return 1; }
  made="$(cat "$d/made")"
  [ -d "$made" ] || { echo "no folder: $made"; kill "$_ST_PID" 2>/dev/null; rm -rf "$d"; return 1; }
  local rc=0
  kill -TERM "$_ST_PID"; wait "$_ST_PID" 2>/dev/null || rc=$?
  assert_eq "$rc" 143 || { echo "the process did not end by its TERM trap"; rm -rf "$d"; return 1; }
  [ ! -e "$made" ] || { echo "the folder is left behind on TERM: $made"; rm -rf "$d"; return 1; }
  rm -rf "$d"
}

test_a_folder_goes_when_the_process_is_interrupted() {
  local d made; d="$(mktemp -d)"
  _st_start "$d" 'sleep 30 & wait' || { rm -rf "$d"; echo "the process made no folder"; return 1; }
  made="$(cat "$d/made")"
  local rc=0
  kill -INT "$_ST_PID"; wait "$_ST_PID" 2>/dev/null || rc=$?
  assert_eq "$rc" 130 || { echo "the process did not end by its INT trap"; rm -rf "$d"; return 1; }
  [ ! -e "$made" ] || { echo "the folder is left behind on INT: $made"; rm -rf "$d"; return 1; }
  rm -rf "$d"
}

# The window the old run had: a TERM as soon as the folder exists, before the rest of the run's setup. The helper's
# traps are set in the same step that makes the folder, so no TERM can find a folder without its trap.
test_a_folder_goes_when_terminated_at_once_after_it_is_made() {
  local d made; d="$(mktemp -d)"
  _st_start "$d" 'sleep 30 & wait' || { rm -rf "$d"; echo "the process made no folder"; return 1; }
  made="$(cat "$d/made")"
  local rc=0
  kill -TERM "$_ST_PID"; wait "$_ST_PID" 2>/dev/null || rc=$?
  assert_eq "$rc" 143 || { echo "the process did not end by its TERM trap"; rm -rf "$d"; return 1; }
  [ ! -e "$made" ] || { echo "the folder is left behind: $made"; rm -rf "$d"; return 1; }
  rm -rf "$d"
}

test_a_folder_not_named_for_a_run_is_never_removed_by_the_helper() {
  local d made; d="$(mktemp -d)"; mkdir -p "$d/tmp"
  TMPDIR="$d/tmp" /bin/bash -c '. "$1" && suite_tmp_make other && printf "%s" "$TMPDIR" > "$2"' \
    _ "$(_st_helper)" "$d/made" || { rm -rf "$d"; return 1; }
  made="$(cat "$d/made")"
  [ -d "$made" ] || { echo "the helper removed a folder not named for a run: [$made]"; rm -rf "$d"; return 1; }
  rm -rf "$d"
}
