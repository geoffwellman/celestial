# shellcheck shell=bash
# `cel agent`: one noun for starting, listing, watching and talking to agents.
#
#   cel agent start <role> [...]      start an agent pane (was cel run <role>;
#                                     core: was cel core)
#   cel agent restart <role> [...]    the same, relaunched on its session
#                                     (cel agent start <role> --restart)
#   cel agent stop reviewer <repo>#<pr> [...]
#                                     retire a PR's reviewer (was cel sessions
#                                     retire-reviewer)
#   cel agent list [--json]           live Herdr and Rex agents, each with its
#                                     class (was cel sessions)
#   cel agent list --orchestrators [--json]
#                                     orchestrators and their session files
#                                     (was cel drive list)
#   cel agent tail|send ...           an orchestrator's conversation, and mail
#                                     to it as owner (was cel drive tail|send)
#   cel agent runtimes                agent CLIs, install status, injection
#                                     (was cel agents)
#   cel agent rex-upgrade|owed|note   Rex upkeep (was cel sessions ...)
#
# Each verb runs exactly the code the old name ran; the old names still work,
# with a warning, until the release lib/renames.sh names.
[ -n "${_CEL_AGENT:-}" ] && return 0
_CEL_AGENT=1

_agent_usage() {
  cat <<'EOS'
usage: cel agent start <role> [...]          start an agent pane (no role: Direct mode)
       cel agent restart <role> [...]        relaunch it on its session (start ... --restart)
       cel agent stop reviewer <repo>#<pr> [--focus f | --qa f] [--workspace w] [--dry-run] [--open-pr | --wedged]
       cel agent list [--json]               live Herdr and Rex agents, each with its class
       cel agent list --orchestrators [--json]
       cel agent tail <orch> [--json] [--follow] [--since <entry-id>]
       cel agent send <orch> <message> [--workspace w] [--json]
       cel agent runtimes                    agent CLIs, install status, injection strategy
       cel agent rex-upgrade [--check | --force] | owed [--drop <name>] | note <pid> <state> <session>
       cel agent regroup [--dry-run] | --undo <record>  move running agents into their product's Rex session (no restart)
EOS
}

cmd_agent() {
  local verb="${1:-}"
  [ $# -eq 0 ] || shift
  case "$verb" in
    start)    . "$CEL_ROOT/lib/run.sh"; cmd_run "$@" ;;
    restart)  [ $# -ge 1 ] && [ "${1#-}" = "$1" ] || die "usage: cel agent restart <role> [--force] [--pane p] [...]"
              local role="$1"; shift
              . "$CEL_ROOT/lib/run.sh"; cmd_run "$role" --restart "$@" ;;
    stop)     [ "${1:-}" = reviewer ] || die "cel agent stop: only a PR's reviewer is stopped here (cel agent stop reviewer <repo>#<pr>); cel ws down stops a workspace's agents"
              shift
              exec "$CEL_ROOT/bin/cel" gc retire-reviewer "$@" ;;
    list)     case "${1:-}" in
                --orchestrators) shift; . "$CEL_ROOT/lib/drive.sh"; cmd_drive list "$@" ;;
                --all) . "$CEL_ROOT/lib/drive.sh"; cmd_drive list "$@" ;;
                *) . "$CEL_ROOT/lib/rex.sh"; cmd_sessions "$@" ;;
              esac ;;
    tail|send) . "$CEL_ROOT/lib/drive.sh"; cmd_drive "$verb" "$@" ;;
    runtimes) cmd_agents "$@" ;;
    rex-upgrade|owed|note) . "$CEL_ROOT/lib/rex.sh"; cmd_sessions "$verb" "$@" ;;
    regroup)  . "$CEL_ROOT/lib/rex.sh"; cmd_regroup "$@" ;;
    help|-h|--help|"") _agent_usage ;;
    *) _agent_usage >&2; die "cel agent: unknown verb '$verb'" ;;
  esac
}
