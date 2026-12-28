# shellcheck shell=bash
# THE MODEL A SAVED SESSION RUNS (omp and pi native JSONL), for the launch (lib/run.sh) and for the gateway's apply and undo
# (lib/gateway.sh). A session can be on another model than its launch line: the owner chose it there.
[ -n "${_CEL_SESSION_MODEL:-}" ] && return 0
_CEL_SESSION_MODEL=1

# The later in the
# file of its last model_change and its last assistant message's own
# provider/model - a session can switch model without a model_change. Only
# those two count: a model_usage entry is a helper model's call (omp's find
# and title helpers), never the session's own model. The thinking level is
# the last thinking_level_change: its effective level, and what was
# configured when that is set (`auto`). Three lines - model, level,
# configured - or nothing when no model is recorded or the file is unreadable.
# A torn last line (a session mid-write) is skipped, not fatal.
run_session_model() { # <session-file>
  [ -n "$1" ] && [ -r "$1" ] || return 0
  _session_model_of <"$1"
}
_session_model_of() { # [since, as an entry's own timestamp: an older entry names no model]; the session's lines on stdin
  jq -Rrn --arg since "${1:-}" '
    reduce (inputs | fromjson? | select(type == "object")) as $e ({};
      if ($e.type == "model_change" or $e.type == "message") and $since != "" and (($e.timestamp | strings) // "") < $since then .
      elif $e.type == "model_change" then
        (if ($e.model | type) == "string" then $e.model
         elif ($e.modelId | type) == "string" then ([($e.provider | strings), $e.modelId] | join("/"))
         else null end) as $m
        | if $m == null then . else .m = $m end
      elif $e.type == "message" then
        if ($e.message | type) == "object" and $e.message.role == "assistant"
           and ($e.message.model | type) == "string"
        then .m = ([($e.message.provider | strings), $e.message.model] | join("/"))
        else . end
      elif $e.type == "thinking_level_change" then
        .t = (($e.thinkingLevel | strings) // "") | .c = (($e.configured | strings) // "")
      else . end)
    | if .m == null then empty else .m, (.t // ""), (.c // "") end' 2>/dev/null || true
}

# The model the RUNNING process of a session has shown, or nothing. An entry from before the process began says what an earlier
# one ran: a restart on another model leaves the old one as the last entry until the agent's next turn (measured: one and a half
# hours on an idle agent), and until then only the launch says what it runs. Read from the file's end, since a session grows to
# hundreds of MB and the last entry that names a model decides; the whole file is read only when its last part names none at
# all. A part that begins inside a line has a torn first line, which is skipped like a torn last one.
_SESSION_MODEL_TAIL=4194304
session_model_now() { # <session-file> <epoch the process began> -> <provider>/<model>, or nothing
  local out since
  [ -n "$1" ] && [ -f "$1" ] && [ -r "$1" ] && [[ "${2:-}" =~ ^[0-9]+$ ]] || return 0
  since="$(date -u -d "@$2" +%Y-%m-%dT%H:%M:%S 2>/dev/null)" || return 0
  out="$(tail -c "$_SESSION_MODEL_TAIL" "$1" 2>/dev/null | _session_model_of "$since")"
  if [ -z "$out" ] && [ "$(stat -c %s "$1" 2>/dev/null || echo 0)" -gt "$_SESSION_MODEL_TAIL" ] \
     && [ -z "$(tail -c "$_SESSION_MODEL_TAIL" "$1" 2>/dev/null | _session_model_of)" ]; then
    out="$(_session_model_of "$since" <"$1")"
  fi
  printf '%s' "${out%%$'\n'*}"
}
