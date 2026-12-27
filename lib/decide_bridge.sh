# shellcheck shell=bash
# cel decide bridge - the owner's decisions, mirrored into his Focus Flow
# Inbox, and his answers there recorded back (docs/background-services.md).
#
# A HOST SERVICE, NOT AN AGENT: `cel decide bridge tick` is one pass, run
# every minute by the cel-decide-bridge user timer `cel update` installs. It
# does nothing at all until the owner switches it on, in the bridge's own
# folder (_decide_bridge_dir, ~/.local/share/cel/decide-bridge/):
#
#   url     one line: https://<the Focus Flow gateway>
#   token   one line: its bearer token
#
# NOT IN config.yaml: that file is one agents can edit, and a URL there
# would send the real token to, and take "owner answers" from, any server.
# A decide.bridge entry there is ignored (cel doctor says so). The URL must
# be https; plain http only under the suite's own override
# (CEL_DECIDE_BRIDGE_ALLOW_HTTP, honoured only beneath tests/run.sh).
#
# The token goes to curl on its stdin, never on argv or in a log. The guard
# keeps agents out of the folder and out of /proc/<pid>/environ, but an
# agent runs as the same user, so that protection is best-effort, not a hard
# boundary. Beyond it nothing needs to be a secret: an answer reaches a
# mailbox only through this pass, in-process (_decide_answer_as_owner) - no
# `cel decide` argv records one - and it records only what the owner's
# Focus Flow answers say, so a pass started by anyone gains them nothing but
# an early poll.
# Each pass:
#   1. ANSWERS. GET /gateway/inbox/answers?source=celestial&cursor=<c> ->
#      {batches: [{id, seq, closed_at, answers}], cursor, has_more}; each
#      answer to an open question is recorded as the owner, via focus_flow,
#      with its id - an option or words for a question, task (with the
#      Focus Flow task's id and name), not_for_me (his reason) or done for
#      a to-do; one to a closed question is dropped and its card withdrawn
#      (the first answer wins), and an `undone` of an answer we recorded
#      files the same question (or to-do) again and tells its asker and root.
#      The cursor is saved only after a page is applied; an answer seen twice
#      (same id) is recorded once.
#   2. MIRROR. Every open question that is the owner's (unrouted, or routed
#      to this login's person) is a `decision` card, source celestial, ref
#      <decide id>, with its first nine options; every open OWNER TO-DO (cel
#      decide todo: todo: true) of his is an `action` card - its title the
#      task, its summary what happened, `action` the suggested action. Only
#      new or changed ones are
#      posted, 50 a call. What is over a limit of Focus Flow's is cut and says
#      so (_DB_FIT_JQ): one field too long and it refuses the whole card. One
#      refused all the same is tried again when it changes or once a day, and
#      its asker and root are told once (_db_refused). A card whose question
#      closed here is withdrawn.
#      A ROUTINE NOTICE (cel decide notice: routine: true) is never a card -
#      it asks him nothing, and mirrored they would flood his Inbox (and a
#      notice can never replace a question); he sees them on the dashboard.
# Two passes never overlap (flock). A failure is logged once per kind until a
# pass succeeds again, never mailed; while Focus Flow is unreachable the
# bridge backs off (1 minute, doubling to 30). `cel doctor` reads its state.
[ -n "${_CEL_DECIDE_BRIDGE:-}" ] && return 0
_CEL_DECIDE_BRIDGE=1
# shellcheck source=lib/decide.sh
. "${BASH_SOURCE[0]%/*}/decide.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"

_DB_SOURCE=celestial
_DB_BATCH=50          # cards a post (the contract's ceiling)
_DB_PAGES=20          # answer pages a pass
_DB_BACKOFF_MAX=1800  # seconds

# WHAT FOCUS FLOW TAKES, as its own check of a card has it (cardProblems in its
# packages/store-types/src/inbox-cards.ts; tests/lib/fake_focus_flow.py is the
# same check). One field over its limit and the whole card is refused, so what
# is too long is cut with a word that says so. Lengths are JavaScript's: a
# character past U+FFFF, an emoji say, counts as two.
#   _fit($n)            the string in $n, " … (cut)" at its end when cut
#   _text($head; $rest) a summary: $rest whole, $head cut to what is left
#   _action             a to-do's action when it fits, else nothing
_DB_FIT_JQ='
  def _len: [explode[] | if . > 65535 then 2 else 1 end] | add // 0;
  def _fit($n; $word):
    if _len <= $n then .
    elif $n <= ($word | length) then ""
    else (reduce (.[0:$n] | explode[]) as $c ({room: ($n - ($word | length)), kept: []};
        .room -= (if $c > 65535 then 2 else 1 end) | if .room >= 0 then .kept += [$c] else . end)
      | .kept | implode) + $word end;
  def _fit($n): _fit($n; " … (cut)");
  def _text($head; $rest): " … (cut: the rest is in Celestial)" as $word
    | ($rest | _fit(2000; $word)) as $r
    | (if $head != "" and $r != "" then "\n\n" else "" end) as $gap
    | ($head | _fit(2000 - ($gap + $r | _len); $word)) as $h
    | if $h == "" then $r else $h + $gap + $r end;
  def _action: (.action // "") | if . != "" and _len <= 160 then . else "" end;
  def _link: map(select(type == "string" and test("^https://\\S+\\z") and _len <= 1000)) | if length > 0 then {link: .[0]} else {} end;
'

cmd_decide_bridge() {
  # A courtesy, not the control (the guard refuses it too): a pass does
  # only what the owner's answers say.
  local role; role="$(cel_agent_role)"
  [ -z "$role" ] || die "cel decide bridge: the host's own service (the cel-decide-bridge timer) - an agent ($role) does not run it"
  case "${1:-}" in
    tick) [ $# -eq 1 ] || die "usage: cel decide bridge tick"; _db_tick ;;
    *) die "usage: cel decide bridge tick   (one pass; the cel-decide-bridge timer runs it)" ;;
  esac
}

_db_now() { # test seam honoured only under the suite
  if [ -n "${CEL_TESTING:-}" ] && [ -n "${CEL_DECIDE_BRIDGE_NOW:-}" ]; then printf '%s' "$CEL_DECIDE_BRIDGE_NOW"; else date +%s; fi
}
_db_url_file() { printf '%s/url' "$(_decide_bridge_dir)"; }
_db_token_file() { printf '%s/token' "$(_decide_bridge_dir)"; }
_db_url() { # the folder's url file, first line, trimmed
  local u=""
  { IFS= read -r u || [ -n "$u" ]; } < "$(_db_url_file)" 2>/dev/null || true
  u="${u%$'\r'}"; u="${u#"${u%%[![:space:]]*}"}"; u="${u%"${u##*[![:space:]]}"}"
  printf '%s' "$u"
}
# A decide.bridge entry in config.yaml: from before the URL moved, or planted.
_db_config_yaml_entry() { [ -n "$(cel_config_get decide bridge)" ]; }

_db_tick() {
  local dir
  [ -e "$(_db_url_file)" ] || return 0   # not switched on: nothing at all
  dir="$(_decide_bridge_dir)"
  ( umask 077; mkdir -p "$dir" ) || die "cel decide bridge: cannot make $dir"
  chmod 700 "$dir" 2>/dev/null || true
  have flock || die "cel decide bridge: flock is required"
  ( flock -n 9 || { printf 'cel decide bridge: a pass is still running - this one skips\n' >&2; exit 0; }
    _db_pass "$dir" ) 9>>"$dir/lock"
}

# One pass, under the lock. A failure it handled is in status.json and
# logged once; the pass still exits 0, so the timer does not log it again.
_db_pass() { # <dir>
  _DB_DIR="$1"; _DB_FAILED=0; _DB_NOW="$(_db_now)"
  local until; until="$(jq -r '.backoff_until // 0' "$1/status.json" 2>/dev/null || true)"
  [[ "$until" =~ ^[0-9]+$ ]] || until=0
  [ "$_DB_NOW" -ge "$until" ] || return 0
  _DB_TMP="$(mktemp -d "$1/tmp.XXXXXX")" || die "cel decide bridge: cannot write in $1"
  trap 'rm -rf "$_DB_TMP"' EXIT
  if _db_config; then
    jq -c 'if type == "object" then . else {} end | .cards = (.cards // {})' "$1/state.json" > "$_DB_TMP/state.json" 2>/dev/null \
      || printf '{"cards":{}}\n' > "$_DB_TMP/state.json"
    _db_answers && _db_mirror
  fi
  _db_finish
  return 0
}

_db_config() { # -> sets _DB_URL, _DB_TOKEN_FILE from the bridge's folder
  local url re='^https?://[^[:space:]"\\]+$'; url="$(_db_url)"
  case "$url" in
    https://?*) ;;
    http://?*)
      if ! { [ "${CEL_DECIDE_BRIDGE_ALLOW_HTTP:-}" = 1 ] && cel_under_suite; }; then
        _db_fail config "the Focus Flow URL in $(_db_url_file) must be https://, not plain http - nothing was sent"; return 1
      fi ;;
    *) _db_fail config "$(_db_url_file) holds no https:// URL - write the Focus Flow gateway's URL there"; return 1 ;;
  esac
  [[ "$url" =~ $re ]] || { _db_fail config "the Focus Flow URL in $(_db_url_file) is not one URL"; return 1; }
  [ -r "$(_db_token_file)" ] && [ -s "$(_db_token_file)" ] \
    || { _db_fail config "the Focus Flow token file $(_db_token_file) is missing or empty"; return 1; }
  _DB_URL="${url%/}"; _DB_TOKEN_FILE="$(_db_token_file)"
}

# --- status: what cel doctor reads ------------------------------------------

_db_status_set() { # <jq filter> [jq args...]
  local f="$_DB_DIR/status.json" cur
  cur="$(jq -c 'if type == "object" then . else {} end' "$f" 2>/dev/null || true)"
  [ -n "$cur" ] || cur='{}'
  jq -c "${@:2}" --arg now "$_DB_NOW" "$1" <<< "$cur" > "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"
}

# A failure, said once per kind until a pass succeeds again: the journal
# gets one line, status.json the latest.
_db_fail() { # <kind> <message>
  _DB_FAILED=1
  if [ "$(jq -r --arg k "$1" '(.logged // []) | index($k) != null' "$_DB_DIR/status.json" 2>/dev/null)" != true ]; then
    printf 'cel decide bridge: %s\n' "$2" >&2
  fi
  _db_status_set '.logged = (((.logged // []) + [$k]) | unique) | .last_error = {kind: $k, message: $m, at: ($now | tonumber)}' \
    --arg k "$1" --arg m "$2"
}

_db_backoff() {
  _db_status_set '.backoff_secs = ([([((.backoff_secs // 0) * 2), 60] | max), ($max | tonumber)] | min)
    | .backoff_until = ($now | tonumber) + .backoff_secs' --arg max "$_DB_BACKOFF_MAX"
}

_db_finish() {
  _db_status_set '.last_tick = ($now | tonumber)'
  [ "$_DB_FAILED" = 0 ] || return 0
  if [ "$(jq -r '.last_error != null' "$_DB_DIR/status.json" 2>/dev/null)" = true ]; then
    printf 'cel decide bridge: working again\n' >&2
  fi
  _db_status_set '.last_ok = ($now | tonumber) | .last_error = null | .logged = [] | .backoff_secs = 0 | .backoff_until = 0'
}

# --- Focus Flow --------------------------------------------------------------

# One request. The token is read from its file into curl's config on stdin,
# so it is in no argv and no log. Sets _DB_CODE (000: no answer); the body is
# $_DB_TMP/out. 0 on a 2xx.
_db_http() { # <method> <path> [body file]
  local tok="" code
  { IFS= read -r tok || [ -n "$tok" ]; } < "$_DB_TOKEN_FILE" 2>/dev/null || true
  tok="${tok%$'\r'}"; tok="${tok//\\/\\\\}"; tok="${tok//\"/\\\"}"
  local -a a=(-sS --max-time 30 -o "$_DB_TMP/out" -w '%{http_code}' -X "$1" -K -)
  [ -z "${3:-}" ] || a+=(-H 'Content-Type: application/json' --data-binary "@$3")
  : > "$_DB_TMP/out"
  code="$(printf 'header = "Authorization: Bearer %s"\n' "$tok" | curl "${a[@]}" "$_DB_URL$2" 2>"$_DB_TMP/err" 9>&-)" || true
  [[ "$code" =~ ^[0-9]{3}$ ]] || code=000
  _DB_CODE="$code"
  [[ "$code" == 2?? ]]
}

_db_http_fail() { # <what> - the last request failed: say it (once per kind) and back off
  local err
  case "$_DB_CODE" in
    000) err="$(sed -n 1p "$_DB_TMP/err" 2>/dev/null | cut -c1-200)"
         _db_fail unreachable "Focus Flow is unreachable while $1 (${err:-no answer}) - backing off" ;;
    401|403) _db_fail auth "Focus Flow refused the token (HTTP $_DB_CODE) while $1 - check $(_db_token_file)" ;;
    429|5??) _db_fail unreachable "Focus Flow answered HTTP $_DB_CODE while $1 - backing off" ;;
    *) err="$(jq -r '.error // empty' "$_DB_TMP/out" 2>/dev/null | cut -c1-200 || true)"
       _db_fail refused "Focus Flow refused $1: HTTP $_DB_CODE${err:+ ($err)}" ;;
  esac
  _db_backoff
}

_db_uri() { jq -rn --arg v "$1" '$v | @uri'; }

_db_save_state() {
  cp "$_DB_TMP/state.json" "$_DB_DIR/state.json.tmp" && mv -f "$_DB_DIR/state.json.tmp" "$_DB_DIR/state.json"
}
_db_state() { # <jq filter> [jq args...] - change the working state
  jq -c "${@:2}" "$1" "$_DB_TMP/state.json" > "$_DB_TMP/state.new" && mv -f "$_DB_TMP/state.new" "$_DB_TMP/state.json"
}
# Its card goes from the Inbox in this pass's mirror step (a question closed
# here is withdrawn; one still open is posted again).
_db_mark_withdraw() { _db_state '.cards[$r] = ((.cards[$r] // {}) | .hash = "")' --arg r "$1"; }

# --- 1. answers --------------------------------------------------------------

_db_answers() {
  local cursor="" page=0 more=true next a
  local -a answers
  [ ! -f "$_DB_DIR/cursor" ] || { IFS= read -r cursor || true; } < "$_DB_DIR/cursor"
  while [ "$more" = true ] && [ "$page" -lt "$_DB_PAGES" ]; do
    page=$((page + 1))
    # no cursor yet: Focus Flow answers with none, and the cursor to start from
    _db_http GET "/gateway/inbox/answers?source=$_DB_SOURCE${cursor:+&cursor=$(_db_uri "$cursor")}" \
      || { _db_http_fail "reading answers"; return 1; }
    cp "$_DB_TMP/out" "$_DB_TMP/answers.json"
    if ! jq -e 'type == "object" and (.cursor | type) == "string" and (.batches | type) == "array"' "$_DB_TMP/answers.json" >/dev/null 2>&1; then
      _db_fail protocol "Focus Flow's answers are not {batches, cursor, has_more} - nothing applied"; _db_backoff; return 1
    fi
    mapfile -t answers < <(jq -c --arg s "$_DB_SOURCE" '
      .batches[] | ((.id // "") | tostring) as $b | (.answers // [])[]
      | select(type == "object" and (.source // $s) == $s) | . + {_batch: $b}' "$_DB_TMP/answers.json")
    for a in "${answers[@]}"; do
      _db_apply "$a" || return 1
    done
    _db_save_state
    if [ -n "${CEL_TESTING:-}" ] && [ "${CEL_DECIDE_BRIDGE_CRASH:-}" = after-apply ]; then exit 70; fi
    next="$(jq -r .cursor "$_DB_TMP/answers.json")"
    more="$(jq -r '.has_more == true' "$_DB_TMP/answers.json")"
    { printf '%s\n' "$next" > "$_DB_DIR/cursor.tmp" && mv -f "$_DB_DIR/cursor.tmp" "$_DB_DIR/cursor"; } \
      || { _db_fail state "cannot save the answers cursor in $_DB_DIR"; return 1; }
    cursor="$next"
  done
}

# Where a decide id lives, open or not: {ws, open, answer_id, via, answer,
# reasked}; nothing when no mailbox has it. Not found while a mailbox could
# not be read is a failure, not an absence: the answer must not be taken for
# a question this box does not hold.
_db_lookup() { # <id>
  local ws r all rc=0
  all="$(_decide_all_records)" || rc=1
  # only the workspaces with a line that names the id
  for ws in $({ grep -F "\"$1\"" <<< "$all" || true; } | _decide_records_ws); do
    r="$(_decide_records_of "$ws" <<< "$all" | { jq -cs --arg id "$1" --arg ws "$ws" '
      (map(select(.kind == "decision" and .to == "owner" and .id == $id)) | first) as $d
      | if $d == null then empty else
          (map(select(.kind == "resolution" and .ref == $id)) | first) as $r
          | {ws: $ws, open: ($r == null), answer_id: ($r.answer_id // ""), via: ($r.via // ""),
             answer: ($r.answer // ""), by: ($r.by // ""),
             reasked: any(.[]; .kind == "decision" and .reasked_from == $id)} end' 2>/dev/null || true; })"
    [ -z "$r" ] || { printf '%s\n' "$r"; return 0; }
  done
  return "$rc"
}

# One of the owner's answers. 1 only when it could not be applied and must be
# tried again (the cursor stays); everything else is settled here.
_db_apply() { # <answer json>
  local a="$1" ref ans aid info rec kind
  ref="$(jq -r '.ref // "" | tostring' <<< "$a")"; ans="$(jq -r '.answer // ""' <<< "$a")"
  [ -n "$ref" ] || return 0
  aid="$(jq -r 'if (.id // "" | tostring) != "" then (.id | tostring) else "\(._batch):\(.ref):\(.answered_at // "")" end' <<< "$a")"
  info="$(_db_lookup "$ref")" || { _db_fail apply "could not read the mailbox to find $ref - left unapplied"; return 1; }
  case "$ans" in
    undone) _db_undone "$ref" "$info"; return ;;
    option|text) kind=decision ;;
    task|not_for_me|done) kind=action ;;
    *) _db_fail answer "the answer '$ans' to $ref is not one a decision or action card gets - left unapplied"; return 0 ;;
  esac
  if [ -z "$info" ]; then
    printf 'cel decide bridge: dropped a Focus Flow answer to %s, a question this box does not hold\n' "$ref" >&2
    _db_mark_withdraw "$ref"; return 0
  fi
  if [ "$(jq -r .open <<< "$info")" != true ]; then
    # this very answer, recorded by a pass that did not get to save its cursor
    if [ "$(jq -r .answer_id <<< "$info")" = "$aid" ]; then _db_state 'del(.cards[$r])' --arg r "$ref"; return 0; fi
    printf 'cel decide bridge: dropped a late Focus Flow answer to %s - it was closed here first\n' "$ref" >&2
    _db_mark_withdraw "$ref"; return 0
  fi
  rec="$(_decide_find "$ref")" || { _db_fail apply "could not read the mailbox to find $ref - left unapplied"; return 1; }
  if [ "$(_decide_annotate "$rec" | jq -r .mine)" != true ]; then
    printf 'cel decide bridge: dropped a Focus Flow answer to %s - it is routed to someone other than the owner\n' "$ref" >&2
    _db_mark_withdraw "$ref"; return 0
  fi
  # a question's card is a decision, a to-do's an action: an answer of the
  # other kind is not his answer to this one
  if [ "$(jq -r 'if .todo == true then "action" else "decision" end' <<< "$rec")" != "$kind" ]; then
    _db_fail answer "the answer '$ans' to $ref is not one its $(jq -r 'if .todo == true then "action" else "decision" end' <<< "$rec") card gets - left unapplied"
    return 0
  fi
  local -a pick=()
  if [ "$ans" = option ]; then
    local n label cur=""
    n="$(jq -r '.option // "" | tostring' <<< "$a")"; label="$(jq -r '.label // ""' <<< "$a")"
    # as the card had it: a label over Focus Flow's limit was cut there
    [[ "$n" =~ ^[1-9][0-9]{0,2}$ ]] && cur="$(jq -r --argjson n "$n" "$_DB_FIT_JQ"'.options[$n - 1].label // "" | _fit(120)' <<< "$rec")"
    # the option he saw is the one recorded; when the question changed under
    # it, the label he picked is recorded as his words
    if [ -n "$cur" ] && { [ -z "$label" ] || [ "$label" = "$cur" ]; }; then pick=(--option "$n")
    elif [ -n "$label" ]; then pick=(--text "$label")
    else _db_fail answer "the owner's option '$n' names no option of $ref - left unapplied"; return 0; fi
  elif [ "$ans" = text ]; then
    local t; t="$(jq -r '.text // ""' <<< "$a")"
    [ -n "$t" ] || { _db_fail answer "an empty text answer to $ref - left unapplied"; return 0; }
    pick=(--text "$t")
  else
    # The contract's shapes: Make Task carries task {id, name}, Not for Me a
    # reason. One without them is malformed - nothing is recorded or mailed
    # (a missing task name is not: it is named after the action the card had,
    # else the title).
    local bad
    bad="$(jq -r '
      if .answer == "task" and (((.task | objects | .id) // "") | tostring) == "" then "a Make Task with no task id"
      elif .answer == "not_for_me" and ((.reason // "") | if type == "string" then gsub("\\s"; "") else "" end) == "" then "a Not for Me with no reason"
      else "" end' <<< "$a")"
    [ -z "$bad" ] || { _db_fail answer "$bad for $ref is malformed - left unapplied"; return 0; }
    # Make Task: the task Focus Flow made, by its id and name; Not for Me:
    # his reason and any words; Already Done: nothing more
    pick=(--todo "$(jq -c --argjson r "$rec" "$_DB_FIT_JQ"'
      {outcome: .answer}
      + (if .answer == "task" then {task: {name: ((.task.name // "") | tostring | if . != "" then . else ($r | _action | if . != "" then . else $r.title end) end),
          id: (.task.id | tostring)}} else {} end)
      + (if .answer == "not_for_me" then {reason: (.reason | tostring)}
          + ((.text // "") | if . != "" then {text: .} else {} end) else {} end)' <<< "$a")")
  fi
  if ( _decide_answer_as_owner "$ref" "${pick[@]}" "$aid" ) </dev/null >/dev/null 2>"$_DB_TMP/apply.err"; then
    printf 'cel decide bridge: recorded the owner'"'"'s Focus Flow answer to %s\n' "$ref" >&2
    # answered there: its card has nothing left to withdraw
    _db_state 'del(.cards[$r])' --arg r "$ref"
    return 0
  fi
  # answered here in the meantime: the first answer wins
  info="$(_db_lookup "$ref")" || info=""
  if [ -n "$info" ] && [ "$(jq -r .open <<< "$info")" != true ]; then
    printf 'cel decide bridge: dropped a late Focus Flow answer to %s - it was closed here first\n' "$ref" >&2
    _db_mark_withdraw "$ref"; return 0
  fi
  _db_fail apply "could not record the owner's answer to $ref: $(tail -n 1 "$_DB_TMP/apply.err" | cut -c1-200)"
  return 1
}

# He took an answer back after its batch was sent; in his Inbox the card is
# open again. Nothing reopens silently here: an answer we recorded has its
# question (or to-do) filed again (its asker and root told), and the old card
# goes.
_db_undone() { # <id> <lookup json>
  [ -n "$2" ] || return 0
  [ "$(jq -r .open <<< "$2")" != true ] || return 0   # never recorded: still open, still mirrored
  if [ "$(jq -r .via <<< "$2")" = focus_flow ] && [ "$(jq -r .reasked <<< "$2")" != true ]; then
    local ws; ws="$(jq -r .ws <<< "$2")"
    _decide_locked "$ws" _db_refile "$ws" "$1" "$(jq -r .answer <<< "$2")" "$(jq -r .by <<< "$2")" \
      || { _db_fail apply "could not file $1 again after the owner took his answer back"; return 1; }
  fi
  _db_mark_withdraw "$1"
}

_db_refile() { # <ws> <id> <the answer taken back> <who gave it> - under the decide lock
  local mail new rec title asker msg
  mail="$(cmd_inbox export --workspace "$1" --kind "$_DECIDE_READ_KINDS")" || return 1
  # filed again already (a pass that did not save its cursor)
  ! printf '%s\n' "$mail" | jq -se --arg id "$2" 'any(.[]; .kind == "decision" and .reasked_from == $id)' >/dev/null 2>&1 || return 0
  rec="$(printf '%s\n' "$mail" | jq -cs --arg id "$2" "$_DECIDE_LATEST_JQ"' . as $all
    | [.[] | select(.kind == "decision" and .to == "owner" and .id == $id)] | first | if . then _latest($all) else empty end')"
  [ -n "$rec" ] || return 1
  new="$(date +%s%N)"
  _decide_append "$1" "$(jq -c --arg id "$new" --arg ts "$(date -Is)" --arg ref "$2" '
    {id: $id, ts: $ts, to: "owner", from: .asker, kind: "decision", fp: ("decide:" + .title),
     title, options, recommended, context, blocks, asker, message: .title,
     prs: (.prs // []), topic: (.topic // "owner"), reasked_from: $ref}
    + (if .urgent == true then {urgent: true} else {} end)
    + (if .route then {route} else {} end)
    + (if .cwd then {cwd} else {} end)
    + with_entries(select('"$_DECIDE_CARD_KEYS"'))' <<< "$rec")" || return 1
  title="$(jq -r .title <<< "$rec")"; asker="$(jq -r .asker <<< "$rec")"
  local noun; noun="$(jq -r 'if .todo == true then "to-do" else "decision" end' <<< "$rec")"
  msg="the owner took back his Focus Flow answer to \"$title\" ($noun $2; it was: $3) - it is asked again as $noun $new"
  cmd_inbox send "$asker" "UNDONE: $msg; wait for his new answer" --from "$4" --workspace "$1" --kind status </dev/null >/dev/null 2>&1 \
    || printf 'cel decide bridge: filed %s again but could not mail %s in %s\n' "$2" "$asker" "$1" >&2
  if [ "$asker" != root ]; then
    cmd_inbox send root "UNDONE ($asker's $([ "$noun" = to-do ] && printf to-do || printf question)): $msg" --from "$4" --workspace "$1" --kind status </dev/null >/dev/null 2>&1 \
      || printf 'cel decide bridge: filed %s again but could not mail root in %s\n' "$2" "$1" >&2
  fi
  printf 'cel decide bridge: the owner took back his answer to %s - filed again as %s\n' "$2" "$new" >&2
}

# --- 2. mirror ---------------------------------------------------------------

_db_mirror() {
  local open m="$_DB_TMP/mirror.json" h="$_DB_TMP/hashes.json"
  open="$(decide_all_json)" || { _db_fail mirror "a mailbox cannot be read - the Focus Flow cards are not mirrored this pass"; return 1; }
  [ -z "$open" ] || open="$(_decide_annotate "$open")"
  # The owner's own: unrouted, or routed to this login's person - and a
  # question or a to-do, never a routine notice. A decision
  # card takes 0-9 options (none: he answers in words); past nine, the first
  # nine go (the recommended one always among them), words are allowed, and
  # the summary says the rest are here. A label too long for Focus Flow is
  # whole in its option's detail.
  # A card has no fields for what happened, the choice or what happens if
  # ignored: they make its summary, in that order (what happened in place of
  # the context, which a record from before them still shows); an option's
  # effect is its detail (_DECIDE_DETAIL_JQ). What happened is cut to fit,
  # never the choice. A TO-DO is an action card: the task its title, what
  # happened its summary, the suggested action its `action`, its --link (else
  # its first PR) its link. An action too long for Focus Flow is steps, often a
  # command to paste, and half of one is worse than none: it goes whole at the
  # end of the summary, and the card has no `action`, so Focus Flow names the
  # task after its title.
  printf '%s\n' "$open" | jq -sc --arg s "$_DB_SOURCE" "$_DECIDE_DETAIL_JQ$_DB_FIT_JQ"'
    map(select(type == "object" and .mine == true and .routine != true))
    | {cards: [.[]
       | (if (.happened // "") != "" then .happened else (.context // "") end) as $head
       | {source: $s, ref: .id, title: (.title | _fit(200)), asker: (.asker | _fit(80)), urgent: (.urgent == true)}
         + (if (.blocks // "") != "" then {blocks: (.blocks | _fit(200))} else {} end)
         + if .todo == true then
             _action as $a
             | _text($head; if $a == "" and (.action // "") != "" then "What to do:\n" + .action else "" end) as $sum
             | {kind: "action"}
               + (if $sum != "" then {summary: $sum} else {} end)
               + (if $a != "" then {action: $a} else {} end)
               + ([.link, .prs[]?.url] | _link)
           else
             ((.options // []) | length) as $n
             | (.recommended | if type == "number" and . >= 1 and . <= $n then . else null end) as $r
             | [(.choice // "" | select(. != "") | "The choice: " + .), (.if_ignored // "" | select(. != "") | "If ignored: " + .),
                (if $n > 9 then "(\($n - 9) more option\(if $n == 10 then "" else "s" end) in Celestial: cel decide list.)" else empty end)] as $rest
             | _text($head; $rest | join("\n\n")) as $sum
             | {kind: "decision", allow_text: true,
                options: [(.options // []) | to_entries | (if ($r // 0) > 9 then .[0:8] + [.[$r - 1]] else .[0:9] end)[]
                  | .value.label as $l | ($l | _fit(120)) as $short
                  | ([(if $short != $l then $l else empty end), (.value | _detail | select(. != ""))] | join(" - ")) as $d
                  | {id: ((.key + 1) | tostring), label: $short} + (if $d != "" then {detail: ($d | _fit(400))} else {} end)]}
               + (if $r then {recommended: ($r | tostring)} else {} end)
               + (if $sum != "" then {summary: $sum} else {} end)
               + ([.prs[]?.url] | _link)
           end]}' > "$m" \
    || { _db_fail state "could not read the open decisions"; return 1; }
  # one content hash per card, in one sha256sum
  mkdir -p "$_DB_TMP/c"
  jq -cS '.cards[]' "$m" | awk -v d="$_DB_TMP/c" '{ f = d "/" (NR - 1); print > f; close(f) }'
  { ( cd "$_DB_TMP/c" && sha256sum -- * 2>/dev/null ) || true; } | awk '{ print $2 "\t" $1 }' \
    | jq -Rn --slurpfile m "$m" '[inputs | split("\t") | {key: $m[0].cards[.[0] | tonumber].ref, value: .[1]}] | from_entries' > "$h"
  # new or changed: posted, 50 a call. One Focus Flow refused as invalid
  # waits for a change, or a day - never every pass.
  jq -c --slurpfile h "$h" --slurpfile st "$_DB_TMP/state.json" --argjson now "$_DB_NOW" \
    '[.cards[] | ($st[0].cards[.ref]) as $c
      | select($c == null or $c.hash != $h[0][.ref] or (($c.invalid // null) != null and ($now - ($c.at // 0)) >= 86400))]' \
    "$m" > "$_DB_TMP/post.json"
  local total off=0 bad
  total="$(jq length "$_DB_TMP/post.json")"
  while [ "$off" -lt "$total" ]; do
    jq -c --argjson o "$off" --argjson n "$_DB_BATCH" '{cards: .[$o:($o + $n)]}' "$_DB_TMP/post.json" > "$_DB_TMP/body.json"
    _db_http POST /gateway/inbox/cards "$_DB_TMP/body.json" || { _db_http_fail "posting cards"; return 1; }
    cp "$_DB_TMP/out" "$_DB_TMP/posted.json"
    _db_state '($resp[0] // {}) as $p | $h[0] as $h
      | reduce ($p.posted // [])[] as $c (.; ($c.ref | tostring) as $k | if $h[$k] then .cards[$k] = {hash: $h[$k]} else . end)
      | reduce ($p.skipped // [])[] as $c (.; ($c.ref | tostring) as $k
          | if $h[$k] and ($c.reason == "answered" or $c.reason == "invalid")
            then .cards[$k] = ({hash: $h[$k]}
              + (if $c.reason == "invalid" then {invalid: ($c.error // "invalid"), at: ($now | tonumber)} else {} end))
            else . end)' --slurpfile resp "$_DB_TMP/posted.json" --slurpfile h "$h" --arg now "$_DB_NOW"
    _db_save_state
    while IFS= read -r bad; do
      [ -z "$bad" ] || printf 'cel decide bridge: Focus Flow refused decision %s - counted in cel doctor, posted again when it changes or in a day\n' "$bad" >&2
    done < <(jq -r '(.skipped // [])[] | select(.reason == "invalid") | "\(.ref) as invalid (\(.error // "no reason given"))"' "$_DB_TMP/posted.json" 2>/dev/null)
    off=$((off + _DB_BATCH))
  done
  # closed here (answered, dropped, withdrawn, superseded), or no longer the
  # owner's to answer: withdrawn
  local ref
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    _db_http DELETE "/gateway/inbox/cards/$_DB_SOURCE/$(_db_uri "$ref")" || { _db_http_fail "withdrawing card $ref"; return 1; }
    _db_state 'del(.cards[$r])' --arg r "$ref"
    _db_save_state
  done < <(jq -r --slurpfile h "$h" '.cards | keys[] | select($h[0][.] == null)' "$_DB_TMP/state.json")
  printf '%s\n' "$open" | jq -sc --slurpfile st "$_DB_TMP/state.json" '
    [.[] | select(type == "object") | $st[0].cards[.id].invalid as $why | select($why != null)
     | {ref: .id, ws: .workspace, asker, title, what: (if .todo == true then "to-do" else "question" end),
        why: ($why | tostring | gsub("\\s+"; " ") | .[0:300])}]' > "$_DB_TMP/refused.json" \
    || { _db_fail state "could not read which cards Focus Flow refused"; return 1; }
  _db_status_set 'del(.unmirrored, .unmirrored_ids) | .refused = $refused[0] | .invalid = ($refused[0] | length) | .mirrored = (($h[0] | length) - .invalid)' \
    --slurpfile h "$h" --slurpfile refused "$_DB_TMP/refused.json"
  _db_refused
}

# A QUESTION OR A TO-DO FOCUS FLOW REFUSED is one the owner never sees on his
# phone, while its asker waits for him (b283: sixteen to-dos, for up to three
# weeks, said only in this service's log). Its asker and root hear it once for
# each reason, as an open item under one key; when the card gets through it is
# taken down and said to be through, and when it closes here it just goes.
# state.json's `told` is who was told what: {<ref>: {ws, what, title, to:
# {<mailbox>: <reason>}}}.
_db_refused() {
  local ref ws to why msg what title through ids id
  while IFS=$'\x1f' read -r ref ws to why what title msg; do
    [ -n "$ref" ] || continue
    if cmd_inbox send "$to" "$msg" --from decide-bridge --workspace "$ws" --kind blocked --fp "decide-refused:$ref" </dev/null >/dev/null 2>&1; then
      _db_state '.told[$r] = ((.told[$r] // {}) + {ws: $ws, what: $what, title: $title} | .to[$to] = $why)' \
        --arg r "$ref" --arg ws "$ws" --arg what "$what" --arg title "$title" --arg to "$to" --arg why "$why"
    else
      _db_fail mail "could not tell $to in $ws that Focus Flow refused $ref"
    fi
  done < <(jq -r --slurpfile st "$_DB_TMP/state.json" '
    .[] | (.title | gsub("\\s+"; " ")) as $t | . as $c | ([.asker, "root"] | unique[]) as $to
    | select($st[0].told[$c.ref].to[$to] != $c.why)
    | [.ref, .ws, $to, .why, .what, $t,
       "The owner does not see " + (if $to == .asker then "your" else "\(.asker)'"'"'s" end) + " \(.what) \"\($t)\" (\(.ref)) on his phone: Focus Flow refused it (\(.why)). It is still in cel decide list and on the dashboard. "
       + (if $to == .asker then "Put that right and ask it again under the same title, or withdraw it: cel decide withdraw \(.ref) --why <text>."
          else "\(.asker) is told too. If what cel sends breaks a rule of Focus Flow'"'"'s, that is for celestial to mend." end)]
    | join("\u001f")' "$_DB_TMP/refused.json")
  while IFS=$'\x1f' read -r ref ws to what title through; do
    [ -n "$ref" ] || continue
    # a mailbox that cannot be read says nothing: tried again next pass
    ids="$(cmd_inbox open --fp "decide-refused:$ref" --from decide-bridge --for "$to" --workspace "$ws" </dev/null 2>/dev/null)" || continue
    for id in $ids; do
      cmd_inbox resolve "$id" --by decide-bridge --workspace "$ws" </dev/null >/dev/null 2>&1 || continue 2
    done
    if [ "$through" = true ] && [ -n "$ids" ]; then
      cmd_inbox send "$to" "cleared: Focus Flow has the $what \"$title\" ($ref) now; the owner sees it on his phone." \
        --from decide-bridge --workspace "$ws" --kind status </dev/null >/dev/null 2>&1 || true
    fi
    _db_state 'del(.told[$r].to[$to]) | if .told[$r].to == {} then del(.told[$r]) else . end' --arg r "$ref" --arg to "$to"
  done < <(jq -r --slurpfile refused "$_DB_TMP/refused.json" '
    .cards as $cards | (.told // {}) | to_entries[] | .key as $ref
    | select(any($refused[0][]; .ref == $ref) | not)
    | .value as $v | ($v.to | keys[]) | [$ref, $v.ws, ., $v.what, $v.title, ($cards[$ref] != null | tostring)] | join("\u001f")' "$_DB_TMP/state.json")
  _db_save_state
}

# --- cel doctor ----------------------------------------------------------------

# The cards Focus Flow refuses, one line each and five at most: every one is
# something the owner does not see on his phone. A line of their own, with
# nothing in it that moves by itself, since cel update compares the red lines
# from before it with those after.
decide_bridge_refused_lines() {
  [ -e "$(_db_url_file)" ] || return 0
  jq -r '(.refused // []) as $r
    | ($r[0:5][] | "decide bridge: the owner does not see \(.asker)'"'"'s \(.what) \"\(.title | gsub("\\s+"; " "))\" (\(.ref), in \(.ws)) in Focus Flow, which refused it: \(.why)"),
      (if ($r | length) > 5 then "decide bridge: and more that Focus Flow refused" else empty end)' \
    "$(_decide_bridge_dir)/status.json" 2>/dev/null || true
}

# One line; 1 when it is a warning (a failure, no pass in 10 minutes, or a
# decide.bridge entry in config.yaml, which the bridge ignores).
decide_bridge_doctor_line() {
  local f now line rc=0 ignored=""
  if _db_config_yaml_entry; then
    ignored="; decide.bridge in $(cel_config_file) is ignored - the URL and token live in $(_decide_bridge_dir)/ (url, token); remove that entry"
    rc=1
  fi
  if [ ! -e "$(_db_url_file)" ]; then
    printf 'decide bridge: not configured (write the Focus Flow URL to %s and its token to %s)%s' \
      "$(_db_url_file)" "$(_db_token_file)" "$ignored"
    return "$rc"
  fi
  f="$(_decide_bridge_dir)/status.json"; now="$(_db_now)"
  if [ ! -s "$f" ]; then
    printf 'decide bridge: configured, no pass yet - is its timer running? systemctl --user status cel-decide-bridge.timer%s' "$ignored"
    return 1
  fi
  line="$(jq -r --argjson now "$now" '
    def ago($t): (($now - $t) | if . < 120 then "\(.)s" elif . < 7200 then "\(. / 60 | floor)m" else "\(. / 3600 | floor)h" end) + " ago";
    "decide bridge: Focus Flow, last pass " + ago(.last_tick // 0) + ", \(.mirrored // 0) card(s) mirrored"
    + (if (.invalid // 0) > 0 then ", \(.invalid) refused as invalid (posted again when changed, or daily)" else "" end)
    + (if .last_error then "; last error (\(.last_error.kind), " + ago(.last_error.at) + "): \(.last_error.message)" else "" end)
    + (if (.backoff_until // 0) > $now then "; backing off \((.backoff_until - $now) / 60 | ceil)m" else "" end)
    + (if ($now - (.last_tick // 0)) > 600 then "; no pass in 10 minutes - systemctl --user status cel-decide-bridge.timer" else "" end)' "$f" 2>/dev/null)" \
    || { printf 'decide bridge: its status file %s is unreadable' "$f"; return 1; }
  jq -e --argjson now "$now" '.last_error == null and ($now - (.last_tick // 0)) <= 600' "$f" >/dev/null 2>&1 || rc=1
  printf '%s%s' "$line" "$ignored"
  return "$rc"
}
