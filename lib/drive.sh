# shellcheck shell=bash
# `cel agent`: see and drive an orchestrator from one shared core.
#
# list/tail/receipt read the agent inventory (`cel agent list --json`: Herdr and
# managed Rex agents alike) and the session files (tools/drive/cli.mjs).
# send is MAIL and only mail: `cel inbox send --kind owner --from owner`, then
# the omp inbox hook delivers it at the next idle point with an empty
# composer, or as soon as a busy turn ends. Never `herdr agent prompt`, never
# keys - those type over half-written drafts and can leave prompts sitting
# unsubmitted in a composer.
[ -n "${_CEL_DRIVE:-}" ] && return 0
_CEL_DRIVE=1
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"

_drive_ws_map() { # -> "name<TAB>path" per registered workspace
  local n
  for n in $(registry_names 2>/dev/null || true); do
    printf '%s\t%s\n' "$n" "$(registry_path "$n" 2>/dev/null || true)"
  done
}

_drive_node() { # <subcommand> [args...]
  command -v node >/dev/null || die "cel agent needs node"
  CEL_DRIVE_WS="$(_drive_ws_map)" node --no-warnings "$CEL_ROOT/tools/drive/cli.mjs" "$@"
}

_drive_usage() {
  cat <<'EOS'
cel agent - see and talk to orchestrators without touching their panes

  cel agent list --orchestrators [--json]                 orchestrators, Herdr or Rex: name,
                                          status, runtime, workspace, product,
                                          session file (--json: and backend)
  cel agent list --all [--json]                           every agent with a conversation (lead, lane, core, reviewer)
  cel agent tail <agent> [--json] [--follow] [--since <entry-id>]
                                          the conversation, normalised and
                                          redacted; --follow survives a restart
  cel agent send <orch> <message> [--workspace w] [--json]
                                          mail from owner; delivered by the
                                          inbox hook when the agent is idle
                                          with an empty composer
  cel inbox receipt <id> [--json]         queued -> delivered -> in-conversation
EOS
}

_drive_send() { # <orch> <message> [--workspace w] [--json]
  [ $# -ge 2 ] || die "usage: cel agent send <orch> <message> [--workspace w] [--json]"
  local orch="$1" msg="$2" ws="" json=0; shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) ws="$2"; shift 2 ;;
      --json) json=1; shift ;;
      *) die "cel agent send: unknown argument '$1'" ;;
    esac
  done
  # The target must be a live orchestrator the inventory knows, whichever
  # backend holds it: a typo must not create a mailbox nobody will ever open.
  local info
  info="$(_drive_node find "$orch")" || die "cel agent send: refusing - '$orch' is not a running orchestrator"
  [ -n "$ws" ] || ws="$(jq -r '.workspace // ""' <<<"$info")"
  [ -n "$ws" ] || die "cel agent send: cannot tell $orch's workspace; pass --workspace"
  # shellcheck source=lib/rt.sh
  . "${BASH_SOURCE[0]%/*}/rt.sh"
  local id
  # as typed, not through cmd_inbox: the owner's name is the owner's to use, and an agent that runs this is refused it
  id="$("$CEL_ROOT/bin/cel" inbox send "$orch" "$msg" --from owner --kind owner --workspace "$ws")" \
    || { printf '%s\n' "$id" >&2; die "cel agent send: mail failed"; }   # its reason is on stdout, where the id would be
  if [ "$json" -eq 1 ]; then
    jq -nc --arg id "$id" --arg to "$orch" --arg ws "$ws" '{id: $id, to: $to, workspace: $ws, state: "queued"}'
  else
    printf '%s\n' "$id"
  fi
}

cmd_drive() {
  local sub="${1:-help}"; [ $# -gt 0 ] && shift
  case "$sub" in
    list|tail|receipt) _drive_node "$sub" "$@" ;;
    send) _drive_send "$@" ;;
    help|-h|--help) _drive_usage ;;
    *) _drive_usage >&2; die "cel agent: unknown subcommand '$sub'" ;;
  esac
}
