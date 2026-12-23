# shellcheck shell=bash
# cel bot - standing agents outside any pipeline (docs/bots.md).
#
#   cel bot validate [<file>...] [--templates] [--json]
#   cel bot templates [--json]
#   cel bot list [--json]
#   cel bot enable|disable|run <id> | add <template|file> [--id <id>] [--workspace <ws>] | set-workspace <id> <ws>   the owner's alone
#   cel bot tick | event <name> | guard <id>                          the box's: a pass, an event, a session's guard
#
# The check, the guard and the round are tools/bots/*.mjs; this only runs them.
[ -n "${_CEL_BOT:-}" ] && return 0
_CEL_BOT=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/identity.sh
. "${BASH_SOURCE[0]%/*}/identity.sh"   # cel_agent_marked

cmd_bot() {
  case "${1:-help}" in
    validate|templates|list)
      command -v node >/dev/null 2>&1 || die "cel bot: node is not installed"
      command -v yq >/dev/null 2>&1 || die "cel bot: yq is not installed"
      exec node "$CEL_ROOT/tools/bots/cli.mjs" "$@" ;;
    enable|disable|run|add|set-workspace|tick|event)
      # THE OWNER'S ALONE: an agent - this process, or a launch above it, carries a role mark
      # (cel_agent_marked) - is refused before anything is read or written.
      local mark; mark="$(cel_agent_marked)" || mark=""
      [ -z "$mark" ] || die "cel bot $1: only the owner turns a bot on or off, runs one, adds one or names its workspace, at his own terminal or the dashboard - an agent does not ($mark). Nothing changed. Ask root"
      command -v node >/dev/null 2>&1 || die "cel bot: node is not installed"
      command -v yq >/dev/null 2>&1 || die "cel bot: yq is not installed"
      exec node "$CEL_ROOT/tools/bots/cli.mjs" "$@" ;;
    guard)
      command -v node >/dev/null 2>&1 || die "cel bot: node is not installed"
      command -v yq >/dev/null 2>&1 || die "cel bot: yq is not installed"
      exec node "$CEL_ROOT/tools/bots/cli.mjs" "$@" ;;
    help|-h|--help)
      printf 'usage: cel bot validate [<file>...] [--templates] [--json] | templates | list (each [--json]) | enable|disable|run <id> | add <template|file> [--id <id>] [--workspace <ws>] | set-workspace <id> <ws> | tick | event <name> | guard <id>\n' ;;
    *) printf 'cel bot: unknown argument %s\nusage: cel bot validate [<file>...] [--templates] [--json] | cel bot templates | cel bot list\n' "'$1'" >&2; exit 2 ;;
  esac
}
