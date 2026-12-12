# shellcheck shell=bash
# OUTSIDE THE SUITE, FROM INSIDE IT. "Under the suite" is decided by ancestry
# (lib/common.sh cel_under_suite, cel-inbox under_suite): an ancestor runs
# this checkout's tests/run.sh. A command started with `setsid -f` loses its
# parent at once and is reparented away from the runner - as a script an
# agent starts and detaches would be - so it runs outside the suite, whatever
# its environment says (CEL_SUITE_FENCE included). Its stdin is /dev/null.
#   run_outside_suite <out-file> <cmd...>
# Waits for it; its stdout and stderr land in <out-file>, its status in
# <out-file>.rc. Fails when it does not finish in 20 seconds.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
run_outside_suite() {
  local out="$1" i; shift
  rm -f "$out" "$out.rc"
  setsid -f bash -c '"$@" >"$0" 2>&1 </dev/null; printf "%s" "$?" > "$0.rc.tmp"; mv "$0.rc.tmp" "$0.rc"' "$out" "$@"
  for i in $(seq 1 200); do [ -s "$out.rc" ] && return 0; sleep 0.1; done
  echo "run_outside_suite: $* did not finish" >&2
  return 1
}
