# shellcheck shell=bash
# cel bot - standing agents outside any pipeline (docs/bots.md).
#
#   cel bot validate [<file>...] [--templates] [--json]
#   cel bot templates [--json]
#   cel bot list [--json]
#
# The check, the guard and the round are tools/bots/*.mjs; this only runs them.
[ -n "${_CEL_BOT:-}" ] && return 0
_CEL_BOT=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"

cmd_bot() {
  case "${1:-help}" in
    validate|templates|list)
      command -v node >/dev/null 2>&1 || die "cel bot: node is not installed"
      command -v yq >/dev/null 2>&1 || die "cel bot: yq is not installed"
      exec node "$CEL_ROOT/tools/bots/cli.mjs" "$@" ;;
    help|-h|--help)
      printf 'usage: cel bot validate [<file>...] [--templates] [--json] | cel bot templates | cel bot list   (each [--json])\n' ;;
    *) printf 'cel bot: unknown argument %s\nusage: cel bot validate [<file>...] [--templates] [--json] | cel bot templates | cel bot list\n' "'$1'" >&2; exit 2 ;;
  esac
}
