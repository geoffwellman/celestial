# shellcheck shell=bash
# `cel hermes`: hand a task to Hermes over A2A, and check on it later (docs/hermes.md).
#
# THE CALLER IS THE PEER. The Hermes box serves A2A on loopback only, and each
# caller holds its own bearer token: one line in ${XDG_CONFIG_HOME:-~/.config}/<alias>/
# hermes-a2a.token, mode 0600, written there by the owner. The alias is `cel inbox
# whoami` - the identity cel decide and cel inbox use. The process must carry its own
# agent role (a missing one proves nothing: cel pr refuses it too), and its launch must
# confirm the identity (cel_launch_identity). It is never a flag or a variable the caller
# sets: cmd_hermes takes no token, no alias and no token path, and refuses one.
#
# THE TOKEN NEVER TOUCHES A COMMAND LINE OR A FILE. It goes to the Hermes box down ssh's stdin, as
# curl's own config beside the JSON body (_hermes_rpc): the box writes nothing for the call.
# Nothing printed, logged or stored carries it: what Hermes sends back is scrubbed
# of it first.
#
# A TASK IS A NEW SESSION unless it continues one: a fresh messageId, no contextId,
# and a first line that titles the session, "Task from <alias>: <title>". SendMessage
# blocks until Hermes replies, or A2A's reply timeout (900 s) marks the task FAILED
# "did not reply in time" - and Hermes keeps working. So every task names a result
# folder on the box, ~/.hermes/a2a-results/<key>/, which the message asks Hermes to
# fill (result.md, then the empty file done), and `get` reads that folder before it
# asks GetTask. A brief over 50 KB is copied to ~/.hermes/a2a-briefs/<key>.md, and
# the message points at it.
#
# THE REPLY IS CAPPED. A SendMessage with no reply within HERMES_SEND_SECS (25 s) returns at
# once as working, its task id not yet known. Each send's text carries its task key on its second
# line. Hermes logs the message in ~/.hermes/a2a_audit.jsonl as an inbound line (peer, task_id, and
# a summary holding the key): send reads that log once, and get <key> reads it again later.
# Read-only, over ssh. The context id comes from Hermes's GetTask reply, not from the log.
#
# THE LOCAL RECORD of each task: ${XDG_DATA_HOME:-~/.local/share}/cel/hermes/<alias>/
# <task>.json, or <key>.json until Hermes has given the task an id. It holds no token.
#
# Two seams, honoured only under the suite (cel_under_suite): CEL_HERMES_SSH and
# CEL_HERMES_SCP name the ssh and scp that reach the box.

# shellcheck source=lib/rt.sh
. "${BASH_SOURCE[0]%/*}/rt.sh"        # cmd_inbox: the mailbox, which is the Rust `cel inbox`
# shellcheck source=lib/identity.sh
. "${BASH_SOURCE[0]%/*}/identity.sh"  # cel_launch_identity: a write acts as its launch

HERMES_URL='http://127.0.0.1:9900/'
HERMES_INLINE_MAX=51200          # a brief over 50 KB is copied to the box, not sent in the message
HERMES_RESULT_MAX=262144         # a result is shown whole up to this many bytes
HERMES_GET_MAX_SECS=120          # GetTask answers at once; a longer wait is a fault, not a task
HERMES_SEND_SECS=25              # send returns within about this long; a task not yet answered by then is a task id not yet known
HERMES_SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3)
HERMES_REPLY_SECS=900            # A2A_REPLY_TIMEOUT on the Hermes box: a longer task is marked FAILED, and Hermes keeps working
HERMES_TIMEOUT_TEXT='did not reply in time'

_hermes_ssh() { # the ssh that reaches the Hermes box: the suite's stand-in, or ssh
  if [ -n "${CEL_TESTING:-}" ] && [ -n "${CEL_HERMES_SSH:-}" ] && cel_under_suite; then
    printf '%s' "$CEL_HERMES_SSH"
  else
    printf ssh
  fi
}
_hermes_scp() { # the same, for a brief copied to the box
  if [ -n "${CEL_TESTING:-}" ] && [ -n "${CEL_HERMES_SCP:-}" ] && cel_under_suite; then
    printf '%s' "$CEL_HERMES_SCP"
  else
    printf scp
  fi
}

_hermes_me() { # <what> -> _HERMES_ME, the caller's alias: cel inbox whoami, confirmed by this process's launch.
  # Not run in $(...): a refusal must print, and only this shell can do that. A missing
  # role proves nothing - an agent can shed its marks (env -u) - so, as cel pr does, the
  # process must carry its own role, and its launch must confirm the identity it names.
  local what="$1" me=""
  [ -n "${CEL_ROLE:-}" ] || die "$what: this process carries no agent role, and a missing role proves nothing - a Hermes token belongs to an agent's own launch. Nothing sent."
  cel_launch_identity "$what"
  [ -n "${CEL_INBOX_ME:-}" ] || die "$what: this launch names no mailbox (CEL_INBOX_ME is unset), and the folder does not say who you are - a Hermes token belongs to an agent launched with its alias. Nothing sent or read."
  me="$(cmd_inbox whoami 2>/dev/null)" || me=""
  [[ "$me" =~ ^[a-z0-9_][a-z0-9_-]{0,63}$ ]] \
    || die "$what: no agent identity for this process (cel inbox whoami says '${me:-nothing}') - a Hermes token belongs to an agent. Nothing sent."
  _HERMES_ME="$me"
}

_hermes_token_file() { printf '%s/%s/hermes-a2a.token' "${XDG_CONFIG_HOME:-$HOME/.config}" "$1"; }
_hermes_data_dir() { printf '%s/cel/hermes/%s' "${XDG_DATA_HOME:-$HOME/.local/share}" "$1"; }
_hermes_result_dir() { printf '~/.hermes/a2a-results/%s' "$1"; } # on the Hermes box, as the message names it
_hermes_result_name() { printf 'a2a-results/%s' "$1"; } # the same folder, named without the owner's Hermes home for output a caller may quote
_hermes_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_hermes_uuid() { # -> a fresh uuid; 1 when none can be read
  local u=""
  { IFS= read -r u < /proc/sys/kernel/random/uuid; } 2>/dev/null || return 1
  [[ "$u" =~ ^[0-9a-f-]{36}$ ]] || return 1
  printf '%s' "$u"
}

_hermes_load_token() { # <alias> <what> -> _HERMES_TOK, the caller's own token; dies without one
  local f tok=""
  f="$(_hermes_token_file "$1")"
  { [ -r "$f" ] && { IFS= read -r tok || [ -n "$tok" ]; } < "$f"; } 2>/dev/null || true
  tok="${tok%$'\r'}"; tok="${tok#"${tok%%[![:space:]]*}"}"; tok="${tok%"${tok##*[![:space:]]}"}"
  [ -n "$tok" ] || die "$2: no Hermes token for $1 - the owner writes it to $f (one line, mode 0600). Nothing sent."
  # curl ends a config line at a carriage return, so one inside the token would cut the header and send no body
  case "$tok" in *[[:cntrl:]]*) die "$2: the Hermes token for $1 has a control character inside it (a carriage return or a tab) - the owner rewrites $f as one plain line. Nothing sent." ;; esac
  _HERMES_TOK="$tok"
}

_hermes_scrub() { # <text> -> the text with this caller's token taken out
  local s="$1"
  if [ -n "${_HERMES_TOK:-}" ]; then s="${s//"$_HERMES_TOK"/<redacted>}"; fi
  printf '%s' "$s"
}

_hermes_remote() { # <remote command> -> its output; nonzero when ssh or the command failed
  "$(_hermes_ssh)" "${HERMES_SSH_OPTS[@]}" hermes "$1" </dev/null
}

_hermes_cfg_quote() { # <text> -> it as one double-quoted curl config value, with \ and " escaped
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  printf '"%s"' "$s"
}
_hermes_rpc() { # <max seconds, or empty> <JSON body> -> Hermes's reply
  # The token and the body go down ssh's stdin as the config of one curl call (-K -). Nothing
  # is written on the Hermes box for the call, so a connection cut short leaves nothing behind,
  # and neither the token nor the body is on a command line.
  local max="$1" body="$2" cmd cfg
  cmd="curl -s"
  if [ -n "$max" ]; then cmd+=" -m $max"; fi
  cmd+=" -K - -X POST '${HERMES_URL}'"
  cfg="header = $(_hermes_cfg_quote "Authorization: Bearer $_HERMES_TOK")"$'\n'
  cfg+='header = "Content-Type: application/json"'$'\n'
  cfg+='header = "A2A-Version: 1.0"'$'\n'
  cfg+="data-binary = $(_hermes_cfg_quote "$body")"$'\n'
  printf '%s' "$cfg" | "$(_hermes_ssh)" "${HERMES_SSH_OPTS[@]}" hermes "$cmd"
}

_hermes_local_state() { # <A2A state> <status text> -> done, working, failed or unknown
  case "$1" in
    TASK_STATE_COMPLETED) printf done ;;
    TASK_STATE_FAILED) case "$2" in *"$HERMES_TIMEOUT_TEXT"*) printf working ;; *) printf failed ;; esac ;;
    TASK_STATE_CANCELED|TASK_STATE_REJECTED) printf failed ;;
    TASK_STATE_SUBMITTED|TASK_STATE_WORKING|TASK_STATE_INPUT_REQUIRED|TASK_STATE_AUTH_REQUIRED) printf working ;;
    *) printf unknown ;;
  esac
}

_hermes_title_of() { # <text> -> its first line that is not blank, markdown marks off, 80 characters at most
  local l
  while IFS= read -r l; do
    l="${l#"${l%%[![:space:]#]*}"}"; l="${l%"${l##*[![:space:]]}"}"
    if [ -n "$l" ]; then printf '%s' "${l:0:80}"; return 0; fi
  done <<< "$1"
  printf 'task'
}

# Records are written whole and atomically, 0600: _hermes_put from jq's output
# for a filter, _hermes_edit from an existing record and the same filter.
_hermes_put() { # <file> <jq options and filter>
  local f="$1" tmp; shift
  tmp="$(mktemp "${f%/*}/.rec.XXXXXX")" || die "cel hermes: cannot write a record in ${f%/*}"
  if jq -n "$@" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f"; then return 0; fi
  rm -f "$tmp"; die "cel hermes: cannot write $f"
}
_hermes_edit() { # <file> <jq options and filter>
  local f="$1" tmp; shift
  tmp="$(mktemp "${f%/*}/.rec.XXXXXX")" || die "cel hermes: cannot update a record in ${f%/*}"
  if jq "$@" "$f" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f"; then return 0; fi
  rm -f "$tmp"; die "cel hermes: cannot update $f"
}
_hermes_mark() { # <record> <local state> [A2A state]: the state as last checked
  local f="$1" st="$2" a2a="${3:-}"
  [ -f "$f" ] || return 0
  _hermes_edit "$f" --arg st "$st" --arg a2a "$a2a" --arg now "$(_hermes_now)" \
    '.state = $st | (if $a2a == "" then . else .a2a_state = $a2a end) | .updated_at = $now'
}
_hermes_dir_for() { # <alias> -> its record folder, made private; 1 when it cannot be made
  local d; d="$(_hermes_data_dir "$1")"
  ( umask 077; mkdir -p "$d" ) || return 1
  printf '%s' "$d"
}
_hermes_find() { # <alias> <id> -> the record of that caller's task, by task id, key or context id; 1 when none
  local d f
  d="$(_hermes_data_dir "$1")"
  for f in "$d"/*.json; do
    [ -f "$f" ] || continue
    if jq -e --arg id "$2" '.task == $id or .key == $id or .context == $id' "$f" >/dev/null 2>&1; then
      printf '%s' "$f"; return 0
    fi
  done
  return 1
}

_hermes_audit_lookup() { # <task key> <alias> -> the task id Hermes logged for that key's inbound message, read-only; 1 while the log does not name it
  local key="$1" me="$2" found task
  [[ "$key" =~ ^[0-9a-f-]{36}$ ]] || return 1
  found="$(_hermes_remote "grep -F -- '$key' \"\$HOME/.hermes/a2a_audit.jsonl\" 2>/dev/null")" || true
  [ -n "$found" ] || return 1
  task="$(printf '%s\n' "$found" | jq -rR --arg me "$me" --arg key "$key" \
    'fromjson? | select(.direction == "inbound" and .peer == $me and ((.summary // "") | contains("Task key: " + $key))) | .task_id // empty' 2>/dev/null | tail -n1)"
  [[ "$task" =~ ^[A-Za-z0-9._:-]{1,160}$ ]] || return 1
  printf '%s' "$task"
}
_hermes_fail() { # <record or ""> <state> <message>: say why, keep what was recorded, and stop
  local f="$1" st="$2" m
  m="$(_hermes_scrub "$3")"
  if [ -n "$f" ] && [ -f "$f" ]; then
    _hermes_edit "$f" --arg st "$st" --arg err "$m" --arg now "$(_hermes_now)" \
      '.state = $st | .error = $err | .updated_at = $now'
  fi
  die "$m"
}

_hermes_task_context() { # <record> <task> -> _HERMES_CTX, the task's context from Hermes's GetTask, kept in the record; dies when Hermes cannot be asked
  local f="$1" id="$2" body reply
  _HERMES_CTX=""
  body="$(jq -cn --arg id "$id" '{jsonrpc: "2.0", id: 1, method: "GetTask", params: {id: $id}}')"
  reply="$(_hermes_rpc "$HERMES_GET_MAX_SECS" "$body")" || die "cel hermes send --continue: could not reach Hermes for task $id - try again. Nothing sent."
  jq -e 'type == "object"' <<< "$reply" >/dev/null 2>&1 || return 0
  _HERMES_CTX="$(jq -r '(.result.task // .result).contextId // empty' <<< "$reply")"
  if [ -n "$_HERMES_CTX" ]; then _hermes_edit "$f" --arg ctx "$_HERMES_CTX" --arg now "$(_hermes_now)" '.context = $ctx | .updated_at = $now'; fi
}
_hermes_send() {
  local brief="" title="" cont="" prev="" ctx="" a
  local me dir rec key mid sent content text body reply task rctx a2a msg art local_state rpc_rc
  local pointer=0 bytes hit
  while [ "$#" -gt 0 ]; do
    a="$1"
    case "$a" in
      --brief-file) [ "$#" -ge 2 ] || die "cel hermes send: --brief-file takes a file"; brief="$2"; shift 2 ;;
      --brief-file=*) brief="${a#*=}"; shift ;;
      --title) [ "$#" -ge 2 ] || die "cel hermes send: --title takes a line of text"; title="$2"; shift 2 ;;
      --title=*) title="${a#*=}"; shift ;;
      --continue) [ "$#" -ge 2 ] || die "cel hermes send: --continue takes a task or context id"; cont="$2"; shift 2 ;;
      --continue=*) cont="${a#*=}"; shift ;;
      --token*|--alias*|--as|--as=*|--from|--from=*|--agent|--agent=*|--for|--for=*|--who|--who=*)
        die "cel hermes send: $a - cel hermes takes no token and no other agent's name: it speaks for you, as cel inbox whoami says who you are. Nothing sent." ;;
      *) die "cel hermes send: unknown argument '$a' - the flags are --brief-file, --title and --continue. Nothing sent." ;;
    esac
  done

  _hermes_me "cel hermes send"; me="$_HERMES_ME"
  _hermes_load_token "$me" "cel hermes send"
  [ -n "$brief" ] || die "cel hermes send: --brief-file <file> is required - the brief is the task. Nothing sent."
  [ -f "$brief" ] && [ -r "$brief" ] || die "cel hermes send: $brief is not a readable file. Nothing sent."
  brief="$(readlink -f -- "$brief")"
  case "${brief##*/}" in hermes-a2a*) die "cel hermes send: $brief is a Hermes token file. Nothing sent." ;; esac
  bytes="$(wc -c < "$brief")"; bytes="${bytes//[!0-9]/}"
  [ "${bytes:-0}" -gt 0 ] || die "cel hermes send: $brief is empty. Nothing sent."
  content="$(< "$brief")"
  [[ "$content" != *"$_HERMES_TOK"* ]] || die "cel hermes send: the brief carries this agent's Hermes token. Nothing sent."

  if [ -z "$title" ]; then title="$(_hermes_title_of "$content")"; fi
  title="${title#"${title%%[![:space:]]*}"}"; title="${title%"${title##*[![:space:]]}"}"
  [ -n "$title" ] || die "cel hermes send: the title is empty. Nothing sent."
  [[ "$title" != *[[:cntrl:]]* ]] || die "cel hermes send: --title is one line of plain text. Nothing sent."
  [ "${#title}" -le 120 ] || die "cel hermes send: --title is at most 120 characters. Nothing sent."

  if [ -n "$cont" ]; then
    [[ "$cont" =~ ^[A-Za-z0-9._:-]{1,160}$ ]] || die "cel hermes send --continue: '$cont' is not a task or context id. Nothing sent."
    hit="$(_hermes_find "$me" "$cont")" || die "cel hermes send --continue $cont: not one of your tasks ($me). Nothing sent."
    ctx="$(jq -r '.context // empty' "$hit")"
    prev="$(jq -r '.task // empty' "$hit")"
    if [ -z "$ctx" ]; then
      [ -n "$prev" ] || die "cel hermes send --continue $cont: that send has no task id yet - run cel hermes get $cont first. Nothing sent."
      _hermes_task_context "$hit" "$prev"
      ctx="$_HERMES_CTX"
      [ -n "$ctx" ] || die "cel hermes send --continue $cont: Hermes gave task $prev no context to continue. Nothing sent."
    fi
  fi

  dir="$(_hermes_dir_for "$me")" || die "cel hermes send: cannot make its record folder. Nothing sent."
  key="$(_hermes_uuid)" && mid="$(_hermes_uuid)" || die "cel hermes send: cannot make an id. Nothing sent."
  sent="$(_hermes_now)"
  rec="$dir/$key.json"
  _hermes_put "$rec" --arg key "$key" --arg title "$title" --arg sent "$sent" \
    --arg res "$(_hermes_result_dir "$key")" --arg prev "$prev" \
    '{key: $key, task: null, context: null, title: $title, sent_at: $sent, state: "sending",
      result: $res, continues: (if $prev == "" then null else $prev end)}'

  if [ "$bytes" -gt "$HERMES_INLINE_MAX" ]; then
    pointer=1
    _hermes_remote 'mkdir -p ~/.hermes/a2a-briefs' \
      || _hermes_fail "$rec" failed "cel hermes send: could not make ~/.hermes/a2a-briefs on the Hermes box. Nothing sent."
    "$(_hermes_scp)" -q -o BatchMode=yes "$brief" "hermes:.hermes/a2a-briefs/$key.md" </dev/null \
      || _hermes_fail "$rec" failed "cel hermes send: could not copy the brief to the Hermes box. Nothing sent."
  fi

  text="Task from $me: $title"$'\n'"Task key: $key"$'\n\n'"This task comes from $me, a product's orchestrator on the Celestial box, over A2A. It is a session of its own: do the work it asks for here."$'\n'
  if [ -n "$prev" ]; then text+="It continues task $prev in the same session."$'\n'; fi
  text+=$'\n'
  if [ "$pointer" = 1 ]; then
    text+="The full brief is at ~/.hermes/a2a-briefs/$key.md on this box (it was too long for one message). Read all of it before you start."$'\n\n'
  else
    text+="--- brief ---"$'\n'"$content"$'\n'"--- end of brief ---"$'\n\n'
  fi
  text+="When you are finished, write your complete result to ~/.hermes/a2a-results/$key/result.md (run mkdir -p on that folder first), then create the empty file ~/.hermes/a2a-results/$key/done. Create done only once result.md is complete: $me reads it as your answer, and it may come long after this message's reply."

  body="$(jq -cn --arg text "$text" --arg mid "$mid" --arg ctx "$ctx" \
    '{jsonrpc: "2.0", id: 1, method: "SendMessage",
      params: {message: ({role: "ROLE_USER", parts: [{text: $text, mediaType: "text/plain"}], messageId: $mid}
        + (if $ctx == "" then {} else {contextId: $ctx} end))}}')"

  rpc_rc=0
  reply="$(_hermes_rpc "$HERMES_SEND_SECS" "$body")" || rpc_rc=$?
  if [ "$rpc_rc" = 28 ]; then
    # No reply within the cap: Hermes may have the message and be working on it. Its audit log
    # names the task under this send's key once it has logged the message: look there once, read-only.
    if task="$(_hermes_audit_lookup "$key" "$me")"; then
      _hermes_put "$dir/$task.json" --arg task "$task" --arg key "$key" --arg ctx "$ctx" --arg title "$title" \
        --arg sent "$sent" --arg res "$(_hermes_result_dir "$key")" --arg prev "$prev" --arg now "$(_hermes_now)" \
        '{task: $task, key: $key, context: (if $ctx == "" then null else $ctx end), title: $title, sent_at: $sent,
          state: "working", a2a_state: null, result: $res, continues: (if $prev == "" then null else $prev end),
          error: null, updated_at: $now}'
      rm -f -- "$rec"
      printf 'task %s\n' "$task"
      printf 'session: Task from %s: %s\n' "$me" "$title"
      printf 'state: working\n'
      printf 'check back with: cel hermes get %s\n' "$task"
      return 0
    fi
    _hermes_edit "$rec" --arg now "$(_hermes_now)" '.state = "working" | .updated_at = $now'
    printf 'task id not yet known: Hermes gave no reply within %s s, so it may have the message and be working on it\n' "$HERMES_SEND_SECS"
    printf 'session: Task from %s: %s\n' "$me" "$title"
    printf 'state: working\n'
    printf 'check back with: cel hermes get %s\n' "$key"
    return 0
  fi
  if [ "$rpc_rc" != 0 ]; then
    _hermes_fail "$rec" unknown "cel hermes send: no answer from Hermes over A2A (ssh or its server failed). The task may or may not have arrived; its result folder would be $(_hermes_result_name "$key")."
  fi
  if ! jq -e 'type == "object"' <<< "$reply" >/dev/null 2>&1; then
    _hermes_fail "$rec" unknown "cel hermes send: Hermes answered with something that is not JSON. Nothing recorded as sent."
  fi
  if jq -e 'has("error")' <<< "$reply" >/dev/null 2>&1; then
    _hermes_fail "$rec" failed "cel hermes send: Hermes refused the task: $(jq -r '.error.message // "no reason given"' <<< "$reply")"
  fi
  task="$(jq -r '(.result.task // .result).id // empty' <<< "$reply")"
  [[ "$task" =~ ^[A-Za-z0-9._:-]{1,160}$ ]] \
    || _hermes_fail "$rec" unknown "cel hermes send: Hermes answered without a usable task id. Nothing recorded as sent."
  rctx="$(jq -r '(.result.task // .result).contextId // empty' <<< "$reply")"
  if [ -n "$rctx" ]; then ctx="$rctx"; fi
  a2a="$(jq -r '(.result.task // .result).status.state // empty' <<< "$reply")"
  msg="$(jq -r '[(.result.task // .result).status.message.parts[]?.text] | join("\n")' <<< "$reply")"
  art="$(jq -r '[(.result.task // .result).artifacts[]?.parts[]?.text] | join("\n")' <<< "$reply")"
  local_state="$(_hermes_local_state "$a2a" "$msg")"

  _hermes_put "$dir/$task.json" --arg task "$task" --arg key "$key" --arg ctx "$ctx" --arg title "$title" \
    --arg sent "$sent" --arg state "$local_state" --arg a2a "$a2a" --arg res "$(_hermes_result_dir "$key")" \
    --arg prev "$prev" --arg err "$([ "$local_state" = failed ] && _hermes_scrub "$msg")" --arg now "$(_hermes_now)" \
    '{task: $task, key: $key, context: (if $ctx == "" then null else $ctx end), title: $title, sent_at: $sent,
      state: $state, a2a_state: $a2a, result: $res, continues: (if $prev == "" then null else $prev end),
      error: (if $err == "" then null else $err end), updated_at: $now}'
  rm -f -- "$rec"

  printf 'task %s\n' "$task"
  printf 'session: Task from %s: %s\n' "$me" "$title"
  case "$local_state" in
    done)
      printf 'state: done\n'
      printf '%s\n' "$(_hermes_scrub "${art:-$msg}")" ;;
    working)
      printf 'state: working\n'
      if [[ "$msg" == *"$HERMES_TIMEOUT_TEXT"* ]]; then
        printf 'its A2A reply timed out (%s s); Hermes keeps working on it and writes its result to %s on the box\n' "$HERMES_REPLY_SECS" "$(_hermes_result_name "$key")"
      elif [ "$a2a" = TASK_STATE_INPUT_REQUIRED ]; then
        printf 'Hermes asks: %s\n' "$(_hermes_scrub "$msg")"
      fi
      printf 'check back with: cel hermes get %s\n' "$task" ;;
    failed)
      printf 'state: failed: %s\n' "$(_hermes_scrub "${msg:-$a2a}")"
      return 1 ;;
    *)
      printf 'state: unknown (A2A state %s)\n' "$(_hermes_scrub "$a2a")" ;;
  esac
  return 0
}

_hermes_get() {
  [ "$#" -eq 1 ] || die "usage: cel hermes get <task>"
  local id="$1" me f task key rdir probe probe_out first rest second content body reply st msg art local_state st0 rctx
  [[ "$id" =~ ^[A-Za-z0-9._:-]{1,160}$ ]] || die "cel hermes get: '$id' is not a task id"
  _hermes_me "cel hermes get"; me="$_HERMES_ME"
  _hermes_load_token "$me" "cel hermes get"
  f="$(_hermes_find "$me" "$id")" || die "cel hermes get $id: not one of your tasks ($me)"
  task="$(jq -r '.task // empty' "$f")"
  key="$(jq -r '.key // empty' "$f")"
  [[ "$key" =~ ^[0-9a-f-]{36}$ ]] || die "cel hermes get: the record for $id has no usable key"
  rdir="$(_hermes_result_name "$key")"

  # Hermes's result folder first: a finished task fills it whatever became of its reply.
  probe="d=\"\$HOME/.hermes/a2a-results/$key\"; if [ -e \"\$d/done\" ]; then echo DONE; if [ -e \"\$d/result.md\" ]; then echo RESULT; head -c $HERMES_RESULT_MAX \"\$d/result.md\"; else echo NO_RESULT; fi; else echo NOT_DONE; fi"
  probe_out="$(_hermes_remote "$probe")" || die "cel hermes get: could not reach the Hermes box to look for the result - try again"
  first="${probe_out%%$'\n'*}"
  rest=""
  if [[ "$probe_out" == *$'\n'* ]]; then rest="${probe_out#*$'\n'}"; fi
  case "$first" in
    DONE)
      second="${rest%%$'\n'*}"
      content=""
      if [[ "$rest" == *$'\n'* ]]; then content="${rest#*$'\n'}"; fi
      _hermes_mark "$f" done
      if [ "$second" = RESULT ]; then
        printf 'done: task %s\n' "${task:-$key}"
        printf 'result (on the Hermes box, %s/result.md):\n' "$rdir"
        printf '%s\n' "$(_hermes_scrub "$content")"
      else
        printf 'done: task %s - Hermes wrote no result.md (its folder is %s on the Hermes box)\n' "${task:-$key}" "$rdir"
      fi
      return 0 ;;
    NOT_DONE) ;;
    *) die "cel hermes get: the Hermes box answered in a form this does not read" ;;
  esac
  if [ -z "$task" ]; then
    st0="$(jq -r '.state // empty' "$f")"
    if [ "$st0" = failed ]; then
      printf 'failed: %s was refused before Hermes gave it a task id: %s\n' "$key" "$(_hermes_scrub "$(jq -r '.error // "no reason given"' "$f")")"
      return 1
    fi
    if ! task="$(_hermes_audit_lookup "$key" "$me")"; then
      if [ "$st0" = working ]; then
        printf 'working: no task id yet for %s - Hermes has not logged its message; check back with: cel hermes get %s\n' "$key" "$key"
      else
        printf 'unknown: %s has no task id, and no line of the Hermes audit log names it, so it may not have arrived; check back with: cel hermes get %s\n' "$key" "$key"
      fi
      return 0
    fi
    _hermes_edit "$f" --arg task "$task" --arg now "$(_hermes_now)" '.task = $task | .updated_at = $now'
    mv -f -- "$f" "${f%/*}/$task.json" || die "cel hermes get: cannot name the record for task $task"
    f="${f%/*}/$task.json"
  fi

  body="$(jq -cn --arg id "$task" '{jsonrpc: "2.0", id: 1, method: "GetTask", params: {id: $id}}')"
  reply="$(_hermes_rpc "$HERMES_GET_MAX_SECS" "$body")" || die "cel hermes get: could not reach Hermes for task $task - try again"
  if ! jq -e 'type == "object"' <<< "$reply" >/dev/null 2>&1; then
    die "cel hermes get: Hermes answered task $task with something that is not JSON"
  fi
  if jq -e 'has("error")' <<< "$reply" >/dev/null 2>&1; then
    msg="$(jq -r '.error.message // "no reason given"' <<< "$reply")"
    _hermes_mark "$f" failed
    printf 'failed: task %s: Hermes does not know it - %s\n' "$task" "$(_hermes_scrub "$msg")"
    return 1
  fi
  st="$(jq -r '(.result.task // .result).status.state // empty' <<< "$reply")"
  msg="$(jq -r '[(.result.task // .result).status.message.parts[]?.text] | join("\n")' <<< "$reply")"
  art="$(jq -r '[(.result.task // .result).artifacts[]?.parts[]?.text] | join("\n")' <<< "$reply")"
  local_state="$(_hermes_local_state "$st" "$msg")"
  rctx="$(jq -r '(.result.task // .result).contextId // empty' <<< "$reply")"
  if [ -n "$rctx" ]; then _hermes_edit "$f" --arg ctx "$rctx" '.context = $ctx'; fi
  _hermes_mark "$f" "$local_state" "$st"
  case "$local_state" in
    done)
      printf 'done: task %s - Hermes wrote no result.md; its reply:\n' "$task"
      printf '%s\n' "$(_hermes_scrub "${art:-$msg}")"
      return 0 ;;
    working)
      if [[ "$msg" == *"$HERMES_TIMEOUT_TEXT"* ]]; then
        printf 'working: task %s (A2A stopped waiting at %s s; Hermes is still on it)\n' "$task" "$HERMES_REPLY_SECS"
        printf 'its result will be in %s on the box once Hermes writes done\n' "$rdir"
      else
        printf 'working: task %s is still running on Hermes (state %s)\n' "$task" "$(_hermes_scrub "$st")"
        if [ "$st" = TASK_STATE_INPUT_REQUIRED ] && [ -n "$msg" ]; then printf 'Hermes asks: %s\n' "$(_hermes_scrub "$msg")"; fi
      fi
      printf 'check back with: cel hermes get %s\n' "$task"
      return 0 ;;
    failed)
      printf 'failed: task %s: %s\n' "$task" "$(_hermes_scrub "${msg:-$st}")"
      return 1 ;;
    *)
      printf 'unknown: task %s is in state %s\n' "$task" "$(_hermes_scrub "$st")"
      return 0 ;;
  esac
}

_hermes_list() {
  [ "$#" -eq 0 ] || die "usage: cel hermes list"
  local me d f lines=""
  _hermes_me "cel hermes list"; me="$_HERMES_ME"
  d="$(_hermes_data_dir "$me")"
  for f in "$d"/*.json; do
    [ -f "$f" ] || continue
    lines+="$(jq -r '"\(.sent_at // "")\t\(.task // ("(sending " + .key + ")"))\t\(.state)\t\(.title // "")"' "$f")"$'\n'
  done
  if [ -z "$lines" ]; then
    printf 'no tasks yet\n'
    return 0
  fi
  printf '%s' "$lines" | sort | while IFS=$'\t' read -r sent id st title; do
    printf '%s  %-8s  %s  %s\n' "$id" "$st" "$sent" "$title"
  done
}

cmd_hermes() { # send | get | list - docs/hermes.md
  case "${1:-}" in
    send) shift; _hermes_send "$@" ;;
    get) shift; _hermes_get "$@" ;;
    list) shift; _hermes_list "$@" ;;
    *) die "usage: cel hermes send --brief-file <file> [--title <t>] [--continue <task>] | get <task> | list" ;;
  esac
}
