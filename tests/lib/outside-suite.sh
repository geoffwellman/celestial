# shellcheck shell=bash
# OUTSIDE THE SUITE, FROM INSIDE IT. "Under the suite" is decided by the token the runner
# hands its processes (CEL_SUITE_GRANT; lib/common.sh cel_under_suite, cel-inbox
# under_suite). A command started here has the token taken out of its environment
# (and is detached with `setsid -f`, as a script an agent starts and detaches
# would be), so it runs outside the suite, whatever else its environment says
# (CEL_SUITE_FENCE included). Its stdin is /dev/null.
#   run_outside_suite <out-file> <cmd...>
# Waits for it; its stdout and stderr land in <out-file>, its status in
# <out-file>.rc. Fails when it does not finish in 20 seconds.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
run_outside_suite() {
  local out="$1" i; shift
  rm -f "$out" "$out.rc"
  setsid -f env -u CEL_SUITE_GRANT bash -c '"$@" >"$0" 2>&1 </dev/null; printf "%s" "$?" > "$0.rc.tmp"; mv "$0.rc.tmp" "$0.rc"' "$out" "$@"
  for i in $(seq 1 200); do [ -s "$out.rc" ] && return 0; sleep 0.1; done
  echo "run_outside_suite: $* did not finish" >&2
  return 1
}
