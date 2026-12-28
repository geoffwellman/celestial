#!/usr/bin/env bash
# Claude 2.1.312 command hook: native stdin identity plus proven Rex ancestry.
# No output or input injection: status reporting never touches the composer.
set -uo pipefail
seq="$(date +%s%N)" # this hook's number: the order in which the hooks began (note_state below)
CEL_ROOT="${CEL_ROOT:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd)}"
[ -n "${CEL_REX_RECORD:-}" ] && [ -f "$CEL_REX_RECORD" ] || exit 0
[ -x "$CEL_ROOT/bin/cel" ] || exit 0
payload="$(cat)" || exit 0
fields="$(jq -er '
  select(type == "object" and ((.agent_id // "") == ""))
  | . as $payload
  | [.session_id, .cwd, .hook_event_name]
  | select(all(.[]; type == "string" and length > 0 and (test("[[:cntrl:]]") | not)))
  | . + [($payload.transcript_path // "")]
  | @tsv' <<<"$payload" 2>/dev/null)" || exit 0
IFS=$'\t' read -r native cwd event transcript <<<"$fields"
[[ "$native" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || exit 0
case "$event" in
  SessionStart)
    case "$(jq -r '.source // empty' <<<"$payload")" in
      startup|resume|clear) state=idle ;;
      compact) state=working ;;
      *) exit 0 ;;
    esac ;;
  UserPromptSubmit) state=working ;;
  # A turn that ended on an API error: Claude Code sends StopFailure, not Stop.
  StopFailure) state=error ;;
  # Stop's inbox handler decides whether this is really idle or continuing.
  Stop) case "${1:-}" in idle|working) state="$1" ;; *) exit 0 ;; esac ;;
  *) exit 0 ;;
esac
source "$CEL_ROOT/lib/rex.sh"
jq -e '.agent == "claude" and .backend == "rex"' "$CEL_REX_RECORD" >/dev/null 2>&1 || exit 0
record_cwd="$(jq -r '.cwd // empty' "$CEL_REX_RECORD")" || exit 0
[ -n "$record_cwd" ] && [ "$cwd" -ef "$record_cwd" ] || exit 0
pid="$(rex_reporter_pid)" || exit 0

# A state the note could not be written with is kept beside the receipt, and
# written again by the watcher until it is written (claude-idle-mail.py,
# flush_pending_state). The file names the runtime that owes it, so it is
# dropped with that runtime. Two states owed at once: the newer replaces the
# older. A newer note that is written removes the file, unless a newer state
# has been kept meanwhile. The state's number is the moment this hook began
# ($seq): the watcher may write the same state at the same time, and hooks may
# finish out of order, so the receipt takes each number once and none that is
# older than the one it has (lib/rex.sh rex_session_note).
note_state() { # state native [reason until model]
  local pending="$CEL_REX_RECORD.pending-state" start body cur
  start="$(jq -r '.pid_start // ""' "$CEL_REX_RECORD" 2>/dev/null)" || start=""
  body="$(jq -cn --argjson pid "$pid" --arg start "$start" --arg seq "$seq" --arg state "$1" --arg native "$2" \
    --arg error "${3:-}" --arg until "${4:-}" --arg model "${5:-}" \
    '{pid: $pid, pid_start: $start, seq: $seq, state: $state, native: $native, error: $error, until: $until, model: $model}')" || return 0
  printf '%s\n' "$body" > "$pending.$$" && mv "$pending.$$" "$pending" || return 0
  if "$CEL_ROOT/bin/cel" agent note "$pid" "$1" "$2" "${3:-}" "${4:-}" "${5:-}" "" "$seq" >/dev/null 2>&1; then
    cur="$(jq -r '.seq // 0' "$pending" 2>/dev/null)" || cur=0
    [ "${cur:-0}" -le "$seq" ] && rm -f "$pending"
  fi
  return 0
}

if [ "$state" = error ]; then
  # Claude's words about the failure: only the strict parts (tools/hooks/turn_errors.py)
  # reach the receipt. A helper that cannot run still writes the error, as unknown.
  error="$(jq -r '.error // empty' <<<"$payload")"
  text="$(jq -r '.last_assistant_message // empty' <<<"$payload")"
  shown="$(python3 "$CEL_ROOT/tools/hooks/turn_errors.py" reason-claude "$error" "$text" 2>/dev/null)" || shown=''
  [ -n "$shown" ] || shown='{"reason":"unknown","model":null,"until":null}'
  reason="$(jq -r '.reason // "unknown"' <<<"$shown")"
  back="$(jq -r '.until // ""' <<<"$shown")"
  model="$(jq -r '.model // ""' <<<"$shown")"
  note_state error "$native" "$reason" "$back" "$model"
# A session that starts again keeps the error it is in: only a turn that ends well clears it.
elif [ "$state" = idle ] && [ "$event" = SessionStart ] \
    && [ "$(jq -r '.agent_status // empty' "$CEL_REX_RECORD")" = error ]; then
  :
else
  note_state "$state" "$native"
fi

# SessionStart binds the idle watcher to this exact native conversation and
# receipt PID. Re-ensure at later boundaries if the watcher previously exited.
# Missing native peer support is reported, never replaced with terminal input.
if [ "${1:-}" = watch ] && [ -n "${CEL_INBOX_ME:-}" ] && [ -n "${CEL_INBOX_WS:-}" ]; then
  exec python3 "$CEL_ROOT/tools/hooks/claude-idle-mail.py" run "$native" "$pid" "$transcript"
fi
