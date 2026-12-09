#!/usr/bin/env bash
# The classifier as a command, so every runtime adapter asks the SAME rules:
#   guard-classify.sh command <cwd> <shell command>   -> allow | deny <reason>
#                     (a human's CEL_GUARD_ALLOW_ONCE=1 one-off is decided here too;
#                     asked by omp itself, a bare timeout, time, bash or sh is
#                     refused first, whatever the role - guard_omp_own_process)
#   guard-classify.sh path    <cwd> <file path>       -> allow | deny <reason>  (a write)
#   guard-classify.sh read    <cwd> <file path>       -> allow | deny <reason>
#   guard-classify.sh search  <cwd> <contents|names> <depth: all or N> <root count> <root>... [<pattern>...]
#                                                    -> allow | deny <reason>
#                     (a runtime's own search or list tool, judged by the read
#                     tool's rules - guard_classify_search)
#   guard-classify.sh mcp     <cwd> <tool name> <arguments JSON> -> allow | deny <reason>
#                     (an MCP call: REA's tools that run a program are judged
#                     as the shell line they amount to, the rest allowed)
# Every adapter runs it for a shell command, under its own deadline: the
# claude hook (orchestrator-guard.sh, which also sources lib/guard.sh for the
# native edit and read tools), omp/pi (TypeScript inside the agent process)
# and OpenCode. That costs a few milliseconds per tool call and buys one
# source of truth for what an orchestrator may do. ITS OWN FAILURE IS NOT A VERDICT: a
# policy that will not load or a mode it does not know exits 2 with the reason
# on stderr and prints nothing, so an adapter can tell "the classifier broke"
# from "allow" and apply its own failure policy to it.
set -uo pipefail
CEL_ROOT="${CEL_ROOT:-$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)}"
# shellcheck source=lib/guard.sh
. "$CEL_ROOT/lib/guard.sh" 2>/dev/null || { printf 'guard-classify: cannot load %s/lib/guard.sh\n' "$CEL_ROOT" >&2; exit 2; }
mode="${1:-}"; cwd="${2:-$PWD}"; arg="${3:-}"
case "$mode" in
  command|path|read|search|mcp) ;;
  *) printf 'guard-classify: unknown mode %q (want command, path, read, search or mcp)\n' "$mode" >&2; exit 2 ;;
esac
role="$(guard_role_of "$cwd")"
# Where the pane stands: a builder's bare `git push` and a relative edit path
# are resolved against it (lib/guard.sh).
_GUARD_CWD="$cwd"
case "$mode" in
  command)
    own=""
    ! _guard_caller_is_omp || own="$(guard_omp_own_process "$arg")"
    if [ -n "$own" ]; then printf '%s' "$own"
    elif guard_override_honoured "$role" "$arg"; then printf allow
    else guard_classify "$role" "$arg"; fi ;;
  path)    guard_classify_path "$role" "$arg" ;;
  read)    guard_classify_read "$role" "$arg" ;;
  search)  shift 2; guard_classify_search "$role" "$@" ;;
  mcp)     guard_classify_mcp "$role" "$arg" "${4:-}" ;;
esac
exit 0
