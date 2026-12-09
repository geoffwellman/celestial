# shellcheck shell=bash
# THE BASH HALF OF THE RUST RUNTIME'S BRIDGE (rust/crates/cel-proc/src/
# bridge.rs). A ported job (`cel steward`, `cel gc`) that still needs bash
# functions starts ONE bash with lib/common.sh, its own library and this file
# sourced, under bin/cel's `set -euo pipefail`, and asks it to run them one at
# a time, in the job's order. The functions share this shell's state exactly
# as they shared the bash job's.
#
# A request on stdin, NUL-separated: <mode> <n> <NAME=VALUE x n> <argc> <argv>.
# The answer on fd 3: "R<status>" NUL <stdout> NUL. Modes:
#   call   out="$(argv)" in an if       callq  the same, stderr discarded
#   cond   argv in an if, stdout ours   run    argv as a plain statement:
#                                              errexit applies, as to a step
#   get    the value of variable argv[0]
# argv[0] is always a name the Rust job wrote; nothing here evaluates text.
# EVERY CALL RUNS WITH stdin FROM /dev/null AND fd 3 CLOSED: what it starts
# can neither read the request pipe (a hung tick) nor hold the answer pipe
# open after the job ends (a background child would keep the job, and the
# tick's claim, alive). Only the answer itself is written to fd 3.
[ -n "${_CEL_BRIDGE:-}" ] && return 0
_CEL_BRIDGE=1

# THE SUITE'S STUBS. Under tests/run.sh only (cel_under_suite), a test may
# name a file of bash function overrides in CEL_BRIDGE_TEST_STUBS; it is
# sourced here, after every library the job sourced, so the bash helpers a
# ported job asks through the bridge are the test's own - as a test of the
# bash job overrode them in its own shell.
if [ -n "${CEL_BRIDGE_TEST_STUBS:-}" ] && cel_under_suite; then
  # shellcheck source=/dev/null
  . "$CEL_BRIDGE_TEST_STUBS"
fi

# argv with each NAME=VALUE set (and exported) for its duration only, as
# `NAME=VALUE fn` sets it.
_cel_bridge_env() { # <n> <NAME=VALUE...> <argv...>
  local _b_k="$1"; shift
  while [ "$_b_k" -gt 0 ]; do local "$1"; export "${1%%=*}"; shift; _b_k=$((_b_k - 1)); done
  "$@"
}

# Three shapes a bash job wrote around a call, for the job that now asks it:
# <text> as the function's input, as `printf '%s\n' "$text" | fn` gave it;
# a call with its output thrown away that still runs in this shell, as
# `fn >/dev/null 2>&1 || ...` did (an `exit` inside ends the job, as it did);
# and a call run in <dir>, as `(cd "$dir" && fn ...)` did (in a subshell:
# use it as a `call`, never a `run`, or the bridge itself moves).
cel_bridge_feed() { # <text> <fn> [args...]
  local _b_in="$1"; shift
  "$@" <<<"$_b_in"
}
cel_bridge_quiet() { # <fn> [args...]
  "$@" >/dev/null 2>&1
}
cel_bridge_in() { # <dir> <fn> [args...]
  local _b_d="$1"; shift
  cd -- "$_b_d" && "$@"
}
# The directories `"$dir"/<pattern>` names, one per line, in the shell's glob
# order - sorted by the locale's collation, as `for d in "$dir"/*/*` gives
# them - for a job whose bash walked a glob. `compgen -G` is no substitute:
# bash 5.3 sorts its matches, but CI's bash 5.2 gave them in listing order.
cel_bridge_dirs() { # <dir> <pattern, no spaces>
  local _b_d
  # shellcheck disable=SC2086 # the pattern is globbed, as the job's was
  for _b_d in "$1"/$2; do [ ! -d "$_b_d" ] || printf '%s\n' "$_b_d"; done
}

cel_bridge_serve() {
  local _b_mode _b_n _b_c _b_x _b_out _b_rc
  local -a _b_env _b_argv
  while IFS= read -r -d '' _b_mode && IFS= read -r -d '' _b_n; do
    _b_env=() _b_argv=()
    while [ "$_b_n" -gt 0 ]; do IFS= read -r -d '' _b_x || return 1; _b_env+=("$_b_x"); _b_n=$((_b_n - 1)); done
    IFS= read -r -d '' _b_c || return 1
    while [ "$_b_c" -gt 0 ]; do IFS= read -r -d '' _b_x || return 1; _b_argv+=("$_b_x"); _b_c=$((_b_c - 1)); done
    _b_out="" _b_rc=0
    case "$_b_mode" in
      call) if _b_out="$(_cel_bridge_env "${#_b_env[@]}" "${_b_env[@]}" "${_b_argv[@]}" </dev/null 3>&-)"; then :; else _b_rc=$?; fi ;;
      callq) if _b_out="$(_cel_bridge_env "${#_b_env[@]}" "${_b_env[@]}" "${_b_argv[@]}" </dev/null 3>&- 2>/dev/null)"; then :; else _b_rc=$?; fi ;;
      cond) if _cel_bridge_env "${#_b_env[@]}" "${_b_env[@]}" "${_b_argv[@]}" </dev/null 3>&-; then :; else _b_rc=$?; fi ;;
      run) _cel_bridge_env "${#_b_env[@]}" "${_b_env[@]}" "${_b_argv[@]}" </dev/null 3>&- ;;
      get) _b_out="${!_b_argv[0]-}" ;;
      *) return 2 ;;
    esac
    printf 'R%s\0%s\0' "$_b_rc" "$_b_out" >&3
  done
}
