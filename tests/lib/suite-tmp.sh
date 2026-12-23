# shellcheck shell=bash
# THE SCRATCH FOLDER OF A TEST RUN. tests/run.sh makes one per run under TMPDIR (~/.cache/cel-tmp on the box) and
# its fixtures live in it. suite_tmp_make makes it and exports it as TMPDIR; from that moment the folder goes when the
# process ends by any route - its exit, a TERM (143) or an INT (130) - so a run ended during its own setup leaves
# nothing either. Only a folder named cel-tests.* is ever removed here. A SIGKILL cannot run the trap: cel gc sweeps
# what that leaves a day later (rust/crates/cel-gc/src/scratch.rs).
#   suite_tmp_make <name> [<exit command>]   the folder is <TMPDIR>/<name>.XXXXXX; the command runs before each removal
suite_tmp_remove() {
  case "${TMPDIR##*/}" in cel-tests.*) rm -rf -- "$TMPDIR" ;; esac
}
suite_tmp_make() {
  local d extra="${2:-:}"
  d="$(mktemp -d "${TMPDIR:-/tmp}/$1.XXXXXX")" || return 1
  export TMPDIR="$d"
  trap "$extra; suite_tmp_remove" EXIT
  trap "$extra; suite_tmp_remove; exit 143" TERM
  trap "$extra; suite_tmp_remove; exit 130" INT
}
