# shellcheck shell=bash
# Optional terminal backend. Records belong only to sessions Celestial creates;
# the Rex server's other sessions are never adopted, stopped or garbage-collected.
[ -n "${_CEL_REX:-}" ] && return 0
_CEL_REX=1
# shellcheck source=lib/opencode.sh
. "${BASH_SOURCE[0]%/*}/opencode.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/identity.sh
. "${BASH_SOURCE[0]%/*}/identity.sh"   # cel_agent_marked: an owner's forced upgrade refuses an agent

_rex_state() {
  if [ -n "${CEL_REX_STATE:-}" ]; then printf '%s' "$CEL_REX_STATE"
  elif [ -n "${CEL_TESTING:-}" ]; then printf '%s/cel-rex' "${TMPDIR:-/tmp}"
  else printf '%s/cel/rex' "${XDG_STATE_HOME:-$HOME/.local/state}"; fi
}
# No child - a Rex server, a terminal, apt, a relaunched agent - may inherit a
# launcher, admission or server-generation lock lease.
_rex_close_leases() {
  [ -z "${_RUN_ADMISSION_FD:-}" ] || exec {_RUN_ADMISSION_FD}>&-
  [ -z "${_REX_LAUNCH_FD:-}" ] || exec {_REX_LAUNCH_FD}>&-
  [ -z "${_REX_PRODUCT_FD:-}" ] || exec {_REX_PRODUCT_FD}>&-
  [ -z "${_REX_GEN_FD:-}" ] || exec {_REX_GEN_FD}>&-
}
# A call made under a deadline (_REX_DEADLINE_MS, epoch milliseconds) gets
# only the time left, and none starts once it has passed: a wedged Rex server
# or client cannot stretch a bounded wait. Coreutils timeout, not Rex's own
# --timeout, which bounds each request but not a client that never returns.
# Under the test suite only a fake rex runs (lib/common.sh cel_suite_fence).
_rex_cli() (
  _rex_close_leases
  cel_suite_fence "${CEL_REX_BIN:-rex}" || exit 97
  [ -n "${_REX_DEADLINE_MS:-}" ] || exec "${CEL_REX_BIN:-rex}" "$@"
  left=$(( _REX_DEADLINE_MS - $(_rex_now_ms) ))
  [ "$left" -gt 0 ] || exit 124
  exec timeout -k 1 "$((left / 1000)).$(printf '%03d' $((left % 1000)))" "${CEL_REX_BIN:-rex}" "$@"
)
_rex_now_ms() { local t="${EPOCHREALTIME//[!0-9]/}"; printf '%s' "$((10#$t / 1000))"; }
_rex_file() { printf '%s/%s.json' "$(_rex_state)" "$1"; }
# A REX CALL THAT FAILS KEEPS ITS REASON. The answer goes to _REX_ANS. A failed call
# sets _REX_WHY to the first line it wrote to stderr - Rex's own words, a suite
# fence's refusal, a missing binary's "not found" - so a caller that cannot go on
# says why, rather than "Rex did not answer". rc: the call's.
_rex_call() { # <rex args...>
  local e rc=0
  _REX_ANS="" _REX_WHY=""
  e="$(mktemp)" || { _REX_WHY="no temporary file"; return 1; }
  _REX_ANS="$(_rex_cli "$@" 2>"$e")" || rc=$?
  _REX_WHY="$(head -n 1 -- "$e")"
  rm -f -- "$e"
  return "$rc"
}
# An agent's omp subagent overlay sits beside its receipt: <name>.subagents.yml
# in the same state dir (lib/run.sh _run_subagent_overlay_args writes it on each
# launch; the receipt's restore line names it). It goes with the receipt.
_rex_subagent_overlay() { printf '%s' "${1%.json}.subagents.yml"; } # <receipt> -> its overlay
# <var> <pid>: sets <var> to the start time _rex_pid_start prints, with no subshell (b281); rc 1 when /proc cannot say.
_rex_pid_start_into() {
  local -n _rex_ps_out="$1"
  local _rex_ps_s=""
  _rex_ps_out=""
  { IFS= read -r -d '' _rex_ps_s <"/proc/$2/stat"; } 2>/dev/null || [ -n "$_rex_ps_s" ] || return 1
  _rex_ps_s="${_rex_ps_s##*) }"; set -- $_rex_ps_s; _rex_ps_out="${20}"
}
_rex_pid_start() {
  local _rex_ps=""
  _rex_pid_start_into _rex_ps "$1" && printf '%s' "$_rex_ps"
}
_REX_VALID_JQ='type == "object" and (.name | type == "string") and (.pid | type == "number") and .pid > 1 and (.pid_start | type == "string" and length > 0)'
_rex_receipt_valid() {
  jq -e "$_REX_VALID_JQ" "$1" >/dev/null 2>&1
}
# EVERY RECEIPT IN ONE READ (b263): a tick looks at all of them several times, and
# asked jq half a dozen times about each. One line a receipt, in name order, its
# fields split by \x1f: its path, 1 when it is a receipt (_rex_receipt_valid) and 0
# when not, then its pid, pid_start, scope, session, window, block, cwd, name, agent,
# backend, pane_id and the native session its hook last named. One jq reads them
# all; a file it cannot read ends it, and then each is asked alone. An agent that
# stopped meanwhile has no receipt any more: it has no line, and is no unreadable one.
_REX_LINE_JQ="[input_filename] + (if ($_REX_VALID_JQ) then"' ["1", .pid, .pid_start, (.rex_scope // "session"), (.rex_session // ""),
  (.rex_window // ""), (.rex_block // ""), (.cwd // ""), .name, (.agent // ""), (.backend // ""), (.pane_id // ""),
  ((.agent_session | objects | .value) // "")] else ["0"] end) | map(tostring | gsub("\n"; " ")) | join("\u001f")'
_rex_receipt_lines() {
  local f line i
  local -a files=() lines=()
  for f in "$(_rex_state)"/*.json; do [ -f "$f" ] && files+=("$f"); done
  [ ${#files[@]} -gt 0 ] || return 0
  mapfile -t lines < <(jq -r "$_REX_LINE_JQ" "${files[@]}" 2>/dev/null)
  # each file's own line, and no other: an empty file has none, and one of two records has two
  for i in "${!files[@]}"; do
    [[ "${lines[i]:-}" == "${files[i]}"$'\x1f'* ]] || { lines=(); break; }
  done
  if [ ${#lines[@]} != ${#files[@]} ]; then
    lines=()
    for f in "${files[@]}"; do
      line=""; ! _rex_receipt_valid "$f" || line="$(jq -r "$_REX_LINE_JQ" "$f" 2>/dev/null)" || line=""
      [ -f "$f" ] || continue
      [ -n "$line" ] || line="$f"$'\x1f'0
      [[ "$line" != *$'\n'* ]] || line="$f"$'\x1f'1 # two records: no pid of its own, so not live
      lines+=("$line")
    done
  fi
  [ ${#lines[@]} = 0 ] || printf '%s\n' "${lines[@]}"
}
_rex_live_is() { # <pid> <start>: as _rex_live
  local _rex_pv=""
  [ -n "$1" ] && [ -n "$2" ] && _rex_pid_start_into _rex_pv "$1" && [ "$_rex_pv" = "$2" ]
}
_rex_live() { # record -> prove this is the same process, not a reused PID; a missing or corrupt record is not live
  local pid="" start=""
  IFS=$'\x1f' read -r pid start < <(jq -r '[(.pid // ""), (.pid_start // "")] | map(tostring) | join("\u001f")' "$1" 2>/dev/null) || true
  _rex_live_is "$pid" "$start"
}
# THE RUNTIME REX'S TERMINAL SHOWS FOR A RECEIPT (b158). A receipt's pid goes stale
# while its launch still runs: the runtime is in the block Rex reports for the
# receipt, under another pid. Rex proves the terminal; the process must also carry
# this receipt's launch (CEL_REX_RECORD, set by the launch script and kept through
# the runtime's exec), so a program someone else started in that terminal is never
# taken for the agent. A login shell Rex restored after a restart is not a runtime:
# a dead agent's terminal stays relaunchable. Asks Rex, never the inventory.
_rex_terminal_runtime() { # <receipt> <session> <window|""> <block> -> pid<TAB>start; rc 1 when not proven
  local f="$1" s="$2" w="$3" b="$4" info pid
  info="$(_rex_cli --autostart=false block call process '{}' -s "$s" ${w:+-w "$w"} -b "$b" 2>/dev/null)" || return 1
  jq -e '(.error // null) == null and (.child.pid | type == "number")' <<<"$info" >/dev/null 2>&1 || return 1
  _rex_shell_idle "$info" && return 1
  pid="$(jq -r '.child.pid' <<<"$info")"
  grep -qszxF -- "CEL_REX_RECORD=$f" "/proc/$pid/environ" 2>/dev/null || return 1
  printf '%s\t%s' "$pid" "$(_rex_pid_start "$pid")"
}
_rex_receipt_runtime() { # <receipt> -> pid<TAB>start of its runtime in its own terminal; rc 1 when not proven
  local f="$1" scope s w b
  IFS=$'\t' read -r scope s w b < <(jq -r '[(.rex_scope // "session"), (.rex_session // "-"), (.rex_window // "-"), (.rex_block // "-")]
    | map(if . == "" then "-" else . end) | @tsv' "$f" 2>/dev/null) || return 1
  [ "$s" != - ] && [ "$b" != - ] || return 1
  case "$scope" in
    window) [ "$w" != - ] || return 1 ;;
    session) w="" ;;
    *) return 1 ;;
  esac
  _rex_terminal_runtime "$f" "$s" "$w" "$b"
}
# A receipt's launch is live: its recorded process, or the runtime Rex shows for it. Read only.
_rex_receipt_live() { # <receipt>
  _rex_live "$1" || _rex_receipt_runtime "$1" >/dev/null
}
# THE WRITE: atomic (a temporary file, then a rename). The caller holds the receipt's lock
# in a launch, a steward tick and a close; rex_agent_stop is the one caller that holds none,
# so there a concurrent write to the same receipt in that instant can be lost (the next
# tick re-derives the pid).
_rex_write_pid() { # <receipt> <pid> <start>
  local f="$1" tmp
  tmp="$(mktemp "$(dirname "$f")/.repid.XXXXXX")" || return 1
  chmod 600 "$tmp"
  jq --argjson p "$2" --arg s "$3" '.pid = $p | .pid_start = $s' "$f" > "$tmp" && mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
}
# A RECEIPT'S PID FOLLOWS ITS RUNTIME (b158): where the recorded process is gone and Rex
# shows the launch's runtime in the receipt's terminal, the pid is corrected to it (the
# write rules: _rex_write_pid). 0 live (now or already); 1 not proven.
_rex_follow_runtime() { # <receipt>
  local got pid start
  _rex_live "$1" && return 0
  got="$(_rex_receipt_runtime "$1")" || return 1
  IFS=$'\t' read -r pid start <<<"$got"
  _rex_write_pid "$1" "$pid" "$start"
}
# THE ADMISSION CHECK (cel agent start): live by the pid, or proven by Rex. The
# correction is written only when the receipt's lock is free to take; a launch holding
# it is refused either way.
_rex_admission_live() { # <receipt>
  local f="$1" got pid start fd=""
  _rex_live "$f" && return 0
  got="$(_rex_receipt_runtime "$f")" || return 1
  if { exec {fd}>>"$f.lock"; } 2>/dev/null && flock -n "$fd"; then
    IFS=$'\t' read -r pid start <<<"$got"
    _rex_write_pid "$f" "$pid" "$start" || true
  fi
  [ -z "$fd" ] || exec {fd}>&-
  return 0
}
# THE OCCUPANT OF A DIRECTORY, AS START ADMISSION SEES IT (b158). The inventory reads
# receipts by their pid alone, so a launch whose pid went stale is missing from it; a
# start in that directory asks Rex instead. Read only: a dry run changes nothing.
# -> name<TAB>pane<TAB>status of the first such receipt, or nothing.
_rex_admission_occupant() { # <cwd>
  local cwd="$1" f
  for f in "$(_rex_state)"/*.json; do
    [ -f "$f" ] && [ ! -L "$f" ] && _rex_receipt_valid "$f" || continue
    jq -e --arg c "$cwd" '(.cwd // "") == $c and (.backend // "") == "rex"' "$f" >/dev/null 2>&1 || continue
    _rex_receipt_live "$f" || continue
    jq -r '[((.name // "") | if . == "" then "-" else . end), (.pane_id // ""), ((.agent_status // "") | if . == "" then "unknown" else . end)] | @tsv' "$f"
    return 0
  done
  return 0
}

# WHERE A MANAGED AGENT'S TERMINAL LIVES. A product agent - its orchestrator,
# lead, lanes, PR reviewers and team members - opens a WINDOW named for the
# agent in its product's Rex session (_rex_product_open): rex_scope "window",
# with rex_window, rex_host (that session's label) and product. Core keeps a
# session of its own: rex_scope "session". Either way the agent's own terminal
# is rex_block.
# A MISSING rex_scope IS "session", deliberately: every receipt written before
# scopes existed - each live product agent's and reviewer's - has none, and
# each of them did open a session of its own. Refusing them would hide every
# live agent from the roster. An unknown non-empty scope is still refused.
_REX_SCOPE_JQ='((.rex_scope // "session") as $s
  | if $s == "window" then (.rex_window | type == "string" and length > 0) and (.rex_host | type == "string" and length > 0)
    else $s == "session" end)'

# A standing Rex window stays live when cel stops an idle lane. Only the
# lane's own receipt can vouch for that stop and the save that preceded it.
_rex_sandbox_row() {
  local sid="$1" dir="${XDG_DATA_HOME:-$HOME/.local/share}/cel/sandbox/receipts"
  [[ "$sid" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
  jq -ce --arg id "$sid" 'select(.id == $id and .purpose == "agent")
    | {id, state, agent, session, idle_stop:
        (if .state == "stopped" and .life.stopped_by == "host" and ((.note // "") | startswith("stopped while idle")) then
           if .life.saved.complete == true then "idle"
           elif .life.saved == null then "stopped without a save"
           else "stopped with an incomplete save" end
         else null end)}' "$dir/$sid.json" 2>/dev/null
}

rex_agent_list() { # same roster shape as Herdr; unknown observation never means idle
  local f valid pid start n rows='[]'
  local -a live=() still
  while IFS=$'\x1f' read -r f valid pid start _; do
    [ "$valid" = 1 ] || return 1
    ! _rex_live_is "$pid" "$start" || live+=("$f")
  done < <(_rex_receipt_lines)
  while n=${#live[@]}; [ "$n" -gt 0 ]; do
    rows="$(jq -cs --argjson n "$n" "if length == \$n and all(.[];
        all([.cwd,.agent,.agent_status,.rex_session,.rex_block,.workspace,.role][]; type == \"string\" and length > 0)
        and .backend == \"rex\" and .pane_id == (\"rex/\" + .rex_session + \"/\" + .rex_block) and $_REX_SCOPE_JQ)
      then . else error(\"a live receipt is no roster row\") end" "${live[@]}" 2>/dev/null)" && break
    # an agent that stopped meanwhile is no row; one still there that is none leaves the roster unknown
    rows='[]' still=()
    for f in "${live[@]}"; do [ ! -f "$f" ] || still+=("$f"); done
    [ ${#still[@]} -lt "$n" ] || return 1
    live=(${still[@]+"${still[@]}"})
  done
  # A sandboxed agent's Rex window carries only its launch state: the turn its
  # runtime reports is in the sandbox's receipt (the relay brings it in). Read
  # it there, from the receipt itself as the host's other readers do (run.sh,
  # doctor.sh): a turn that ended on an error shows as one, with its message
  # and the time it ended (the hook's ts), and a sandbox whose turn is not known
  # - stopped, no receipt, one that cannot be read - shows as unknown, never as
  # the launch's working. One unreadable receipt never empties the roster.
  if jq -e 'any(.[]; (.sandbox // "") != "")' <<<"$rows" >/dev/null; then
    local sboxes='[]' sid one
    while IFS= read -r sid; do
      one="$(_rex_sandbox_row "$sid")" || continue
      [ -n "$one" ] && sboxes="$(jq -c --argjson o "$one" '. + [$o]' <<<"$sboxes")"
    done < <(jq -r '[.[].sandbox // empty | strings] | unique | .[]' <<<"$rows")
    # Only the agent's own sandbox, alive (running or stopped: the test run.sh's
    # mail-path check makes), speaks for its row; a destroyed one, or another
    # agent's, leaves the row as Rex has it.
    rows="$(jq -c --argjson s "$sboxes" 'map(. as $row
      | ([$s[] | select(.id == $row.sandbox and .agent == $row.name
          and (.state == "running" or .state == "stopped"))][0]) as $own
      | (if $own.state == "running" then $own.session else null end) as $t
      | if $own == null then $row
        elif $own.idle_stop == "idle" then $row + {agent_status:"idle"}
        else $row + {agent_status: ($t.agent_status // "unknown")}
          + (if $t.agent_status == "error" then {agent_error: {message: ($t.error // ""), since: ($t.ts // 0)}} else {} end)
        end)' <<<"$rows")" || return 1
  fi
  # A turn that ended on an error: its reason, since when, and when it is tried next, from the
  # one table (tools/hooks/turn_errors.py). For host rows only: a sandbox's row keeps the error its receipt
  # has, with no next try, since the table does not act on it. A roster that says "error" nowhere starts no
  # process for it: the steward and the dashboard list the agents all day.
  local at view
  if [[ "$rows" == *'"error"'* ]]; then
    while IFS=$'\t' read -r at view; do
      rows="$(jq -c --argjson i "$at" --argjson v "$(_rex_error_view "$view")" '.[$i].agent_error = $v' <<<"$rows")" || return 1
    done < <(jq -r 'to_entries[] | select(.value.agent_status == "error" and (.value.sandbox // "") == "")
      | "\(.key)\t\(.value | {agent_error, error_count, name, ts, error_since, error_until} | tojson)"' <<<"$rows")
  fi
  jq -cn --argjson a "$rows" '{result:{agents:$a}}'
}

# A SANDBOXED ORCHESTRATOR IS PRESENT (b153). The steward's ensure step must not start a
# host orchestrator beside a product's agent that runs in a sandbox: the roster lists
# only host agents, so the sandbox's own receipt speaks for it. Present while its
# sandbox is running or creating, or stopped and resumable by mail - whether mail can
# resume a stopped one is cel sandbox's own answer (resume_refused: null when it can,
# agentlife::not_resumable's reason when it cannot, the owner's stop included). Gone
# otherwise: destroyed, failed, lost, destroy-requested, or stopped for good.
# One `cel sandbox list --all` (the receipts are host-only; cel sandbox reads them),
# one jq, filtered on the agent and its workspace. Prints one line saying which
# sandbox and why. rc 0 present; 1 gone (the line says why; nothing when it has no
# sandbox); 2 the sandboxes cannot be read.
sandbox_orchestrator_present() { # <agent name> <workspace name>
  local name="$1" ws="$2" out verdict text
  out="$("$CEL_ROOT/bin/cel" sandbox list --all 2>/dev/null)" || return 2
  jq -e 'type == "array"' <<<"$out" >/dev/null 2>&1 || return 2
  IFS=$'\t' read -r verdict text < <(jq -r --arg a "$name" --arg w "$ws" '
    [.[] | select(.purpose == "agent" and .agent == $a and .workspace == $w)] as $m
    | ([$m[] | select(.state == "running" or .state == "creating")][0]) as $live
    | ([$m[] | select(.state == "stopped" and .resume_refused == null)][0]) as $rest
    | if $live then "present\tsandbox \($live.id) is \($live.state)"
      elif $rest then "present\tsandbox \($rest.id) is stopped and resumes by mail"
      elif ($m | length) == 0 then "none\t"
      else "gone\t" + ([$m[] | (.resume_refused // "sandbox \(.id) is \(.state)")][0])
      end' <<<"$out") || true
  case "$verdict" in
    present) printf '%s\n' "$text"; return 0 ;;
    gone) printf '%s\n' "$text"; return 1 ;;
    *) return 1 ;;
  esac
}
# THE TERMINAL A PROCESS STANDS IN, by its block. A window Rex moves to another
# session keeps its block, and the receipt that names the block takes the
# window's new pane; a process started before the move still carries the session
# it was started in, so its readers ask by the block, never by that session.
# -> the pane of the live receipt that names <block>; with none, the environment's
# rex/<session>/<block>; rc 1 when neither says.
rex_terminal_pane() { # <REX_SESSION|""> <REX_BLOCK|""> -> pane
  local s="$1" b="$2" row pid start blk pane
  local -a rows=()
  [ -n "$b" ] || return 1
  mapfile -t rows < <(_rex_receipt_lines)
  for row in ${rows[@]+"${rows[@]}"}; do
    IFS=$'\x1f' read -r _ _ pid start _ _ _ blk _ _ _ _ pane _ <<<"$row"
    [ "$blk" = "$b" ] && _rex_live_is "$pid" "$start" || continue
    printf '%s\n' "$pane"; return 0
  done
  [ -n "$s" ] || return 1
  printf 'rex/%s/%s' "$s" "$b"
}

# PRODUCT SESSIONS. One Rex session per (workspace, product), named for the
# product, whose windows are its agents. Celestial records each one it creates
# or adopts in product-sessions/<workspace>__<product>.json - a folder of its
# own, because rex_agent_list reads every *.json directly under the state dir
# as a receipt. A record is the proof that a session is a product's: a session
# no record names is never settled. A product agent with no record joins its
# orchestrator's session, the one named <product>-orch (_rex_product_join); that
# session is recorded only when cel agent regroup adopts it.
_rex_product_dir() { printf '%s/product-sessions' "$(_rex_state)"; }
rex_product_session_write() { # <workspace> <product> <session> <label> <created|adopted>
  local dir f tmp
  dir="$(_rex_product_dir)"; mkdir -p "$dir"; chmod 700 "$dir"
  f="$dir/$1__$2.json"
  tmp="$(mktemp "$dir/.product.XXXXXX")" || return 1; chmod 600 "$tmp"
  jq -n --arg ws "$1" --arg p "$2" --arg s "$3" --arg l "$4" --arg how "$5" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{workspace:$ws, product:$p, session_id:$s, label:$l, how:$how, at:$at}' > "$tmp" \
    && mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
}
# The session each product record names. A record that cannot be read names none.
rex_product_session_ids() {
  local f
  for f in "$(_rex_product_dir)"/*.json; do
    [ -f "$f" ] || continue
    jq -r 'select(.session_id | type == "string" and length > 0) | .session_id' "$f" 2>/dev/null
  done
}
# SETTLE A PRODUCT SESSION AFTER A CLOSE: the session a close has just left.
# A session no record names is never touched; a recorded
# session Rex no longer has loses its record; one with no window left is killed
# and loses it; one still holding a window (an owner's, a finished agent's)
# stays, record and all. Rex not answering keeps everything. Always rc 0: the
# close it follows has happened, and a settle never fails it.
_rex_product_settle() { # <session>
  local f lk
  f="$(_rex_product_record_of "$1")" || return 0
  exec {lk}>"${f%.json}.lock" || return 0
  flock "$lk" || { exec {lk}>&-; return 0; }
  # the record may have been settled by another while this one waited
  [ "$(jq -r '.session_id // empty' "$f" 2>/dev/null)" = "$1" ] && _rex_product_settle_locked "$f" "$1"
  exec {lk}>&-
  return 0
}
# THE PRODUCT RECORD THAT NAMES A SESSION: its file; rc 1 when no record names it.
_rex_product_record_of() { # <session> -> record path
  local f
  for f in "$(_rex_product_dir)"/*.json; do
    [ -f "$f" ] && [ "$(jq -r '.session_id // empty' "$f" 2>/dev/null)" = "$1" ] && { printf '%s' "$f"; return 0; }
  done
  return 1
}
_rex_product_settle_locked() { # <record> <session>; the caller holds the record's lock
  local f="$1" s="$2" j
  if j="$(_rex_cli --autostart=false session inspect "$s" --json 2>/dev/null)"; then
    jq -e '(.windows // []) | type == "array" and length == 0' <<<"$j" >/dev/null 2>&1 || return 0
    _rex_cli --autostart=false kill "$s" >/dev/null 2>&1 || return 0
    rm -f -- "$f"
    return 0
  fi
  j="$(_rex_cli --autostart=false ls --json 2>/dev/null)" || return 0
  jq -e --arg s "$s" '[(.sessions? // .)[]? | .session_id] | index($s) == null' <<<"$j" >/dev/null 2>&1 && rm -f -- "$f"
  return 0
}

# THE PRODUCT SESSION'S LABEL: the product alone, or <workspace>/<product> when
# another workspace's product session already has that label.
_rex_product_label() { # <workspace> <product> -> label
  local f
  for f in "$(_rex_product_dir)"/*.json; do
    [ -f "$f" ] || continue
    jq -e --arg w "$1" --arg p "$2" '.label == $p and .workspace != $w' "$f" >/dev/null 2>&1 \
      && { printf '%s/%s' "$1" "$2"; return 0; }
  done
  printf '%s' "$2"
}
# THE SESSION A PRODUCT AGENT'S WINDOW JOINS, from one Rex list (<ls json>): the
# session the product record names while Rex lists it; else the orchestrator's own
# session, named <product>-orch, which cel made for the orchestrator before product
# sessions existed and whose windows are the product's agents too. Sets
# _REX_PJ_SESSION and _REX_PJ_LABEL, empty when neither is listed. Read only.
_rex_product_join() { # <workspace> <product> <ls json>
  local rec psess orch="$2-orch" orf osess
  rec="$(_rex_product_dir)/$1__$2.json"
  psess="$(jq -r '.session_id // empty' "$rec" 2>/dev/null || true)"
  _REX_PJ_SESSION="" _REX_PJ_LABEL=""
  if [ -n "$psess" ] && jq -e --arg s "$psess" '[(.sessions? // .)[]? | .session_id] | index($s) != null' <<<"$3" >/dev/null 2>&1; then
    _REX_PJ_SESSION="$psess"
    _REX_PJ_LABEL="$(jq -r '.label // empty' "$rec" 2>/dev/null || true)"
    return 0
  fi
  # THE ORCHESTRATOR'S OWN SESSION: the one its receipt names while Rex lists it. A
  # label proves nothing - after a Rex restart Rex can list one label twice, the
  # first an empty restored shell - so the label is read only when no receipt exists.
  # A receipt is keyed by the agent's name alone: one another workspace wrote is that
  # workspace's orchestrator, and its session (whatever its label) is never joined.
  orf="$(_rex_file "$orch")"
  if [ -e "$orf" ]; then
    [ "$(ws_name "$(jq -r '.workspace // empty' "$orf" 2>/dev/null)" 2>/dev/null)" = "$1" ] || return 0
    osess="$(jq -r '.rex_session // empty' "$orf" 2>/dev/null || true)"
    if [ -n "$osess" ] && jq -e --arg s "$osess" '[(.sessions? // .)[]? | .session_id] | index($s) != null' <<<"$3" >/dev/null 2>&1; then
      _REX_PJ_SESSION="$osess"; _REX_PJ_LABEL="$orch"
    fi
    return 0
  fi
  _REX_PJ_SESSION="$(jq -r --arg o "$orch" 'first((.sessions? // .)[]? | select(.label == $o) | .session_id) // empty' <<<"$3")"
  [ -z "$_REX_PJ_SESSION" ] || _REX_PJ_LABEL="$orch"
  return 0
}
# A PRODUCT AGENT'S WINDOW OPENS IN ITS PRODUCT'S SESSION. Under the product's
# record lock (product-sessions/<ws>__<product>.lock: the lock _rex_product_settle
# takes, so nothing here settles while holding it) the session joined is the one
# _rex_product_join finds in Rex's list; otherwise a new session, named for the
# product, is opened and recorded. Sets _REX_PO_SESSION, _REX_PO_LABEL, _REX_PO_WINDOW
# and _REX_PO_BLOCK.
# 0 opened; 1 Rex did not acknowledge the open (inspect before a retry); 2 Rex
# did not answer whether the product's session is there, so nothing opened; 3 the
# window opened but its record could not be written.
_rex_product_open() { # <workspace> <product> <name> <cwd> <script> [scope words...]
  local ws="$1" product="$2" name="$3" cwd="$4" script="$5" key rec j resp lk rc=0
  shift 5
  _REX_PO_SESSION="" _REX_PO_LABEL="" _REX_PO_WINDOW="" _REX_PO_BLOCK="" _REX_PO_WHY=""
  key="${ws}__${product}"; rec="$(_rex_product_dir)/$key.json"
  mkdir -p "$(_rex_product_dir)"; chmod 700 "$(_rex_product_dir)"
  exec {lk}>"$(_rex_product_dir)/$key.lock" || return 2
  flock -w 60 "$lk" || { exec {lk}>&-; return 2; }
  _REX_PRODUCT_FD="$lk"
  _rex_call ls --json || { rc=2; _REX_PO_WHY="$_REX_WHY"; }
  j="$_REX_ANS"
  if [ "$rc" = 0 ]; then _rex_product_join "$ws" "$product" "$j"; fi
  if [ "$rc" = 0 ] && [ -n "$_REX_PJ_SESSION" ]; then
    _REX_PO_SESSION="$_REX_PJ_SESSION"; _REX_PO_LABEL="$_REX_PJ_LABEL"
    resp="$(_rex_cli window new -s "$_REX_PJ_SESSION" "$name" --cwd "$cwd" --shell=none --keep-open --focus=false --json -- ${@+"$@"} /bin/bash "$script")" \
      && _REX_PO_WINDOW="$(jq -er '.window_id | select(type == "string" and length > 0)' <<<"$resp")" \
      && _REX_PO_BLOCK="$(jq -er '.block_ids[0] | select(type == "string" and length > 0)' <<<"$resp")" || rc=1
  elif [ "$rc" = 0 ]; then
    _REX_PO_LABEL="$(_rex_product_label "$ws" "$product")"
    resp="$(_rex_cli new "$_REX_PO_LABEL" --window "$name" --cwd "$cwd" --shell=none --keep-open --json -- ${@+"$@"} /bin/bash "$script")" \
      && _REX_PO_SESSION="$(jq -er '.session_id' <<<"$resp")" \
      && _REX_PO_BLOCK="$(jq -er '.initial_windows[0].block_ids[0]' <<<"$resp")" \
      && _REX_PO_WINDOW="$(jq -er '.initial_windows[0].window_id | select(type == "string" and length > 0)' <<<"$resp")" || rc=1
    if [ "$rc" = 0 ] && ! rex_product_session_write "$ws" "$product" "$_REX_PO_SESSION" "$_REX_PO_LABEL" created; then rc=3; fi
  fi
  exec {lk}>&-; _REX_PRODUCT_FD=""
  return "$rc"
}
# WHAT A PRODUCT AGENT'S WINDOW WOULD DO, for a dry run: the door _rex_product_open
# takes, read from the record and from Rex without changing either.
_rex_product_plan() { # <name> <workspace> <product> <cwd> <script-line>
  local name="$1" ws="$2" product="$3" cwd="$4" what="$5"
  # THE DRY RUN STILL SHOWS ITS LAUNCH LINE when Rex does not answer: the join cannot
  # be known without Rex, so the line is the new-session one, and the note says why.
  if ! _rex_call --autostart=false ls --json; then
    printf 'rex new %s --window %s --cwd %s --shell=none --keep-open -- <private launch script: %s>\n' \
      "$(_rex_product_label "$ws" "$product")" "$name" "$cwd" "$what"
    printf '(Rex did not answer whether the %s product session is there - %s. The launch asks again and refuses rather than open a second one)\n' \
      "$product" "${_REX_WHY:-no answer}"
    return 0
  fi
  _rex_product_join "$ws" "$product" "$_REX_ANS"
  if [ -n "$_REX_PJ_SESSION" ]; then
    printf 'rex window new -s %s %s --cwd %s --shell=none --focus=false -- <private launch script: %s>\n' "$_REX_PJ_SESSION" "$name" "$cwd" "$what"
    printf '(%s joins the %s product session, which keeps its id and other windows)\n' "$name" "$_REX_PJ_LABEL"
    return 0
  fi
  printf 'rex new %s --window %s --cwd %s --shell=none --keep-open -- <private launch script: %s>\n' \
    "$(_rex_product_label "$ws" "$product")" "$name" "$cwd" "$what"
  printf '(the %s product session opens for %s and is recorded)\n' "$product" "$name"
}

# THE AGENT RUNTIMES, by argv[0], or argv[1] for a script node or bun runs;
# prints the name it matched. One rule for every /proc scan that asks "is this
# an agent?" (run_session_resumers, run_lane_duplicates, the herdr check below).
# A runtime's internal helper is no agent: `omp __omp_worker_daemon` outlives
# the pane that started it, still carrying that pane's HERDR_PANE_ID.
# A PROCESS THAT REWROTE ITS ARGV leaves one string, its words joined by
# spaces (Chrome's helpers do): that string is split into words, and each
# word is named by its own last path part. On 5 Dec 2026 the last path part
# of the WHOLE string was taken instead, and omp's headless Chrome, whose
# argv ends in `--user-data-dir=.../omp.browser.headless.profile`, read as omp.
_cel_argv_words() { # <cmdline-file> -> _CEL_ARGV
  _CEL_ARGV=()
  mapfile -d '' -t _CEL_ARGV 2>/dev/null < "$1" || return 1   # a process gone mid-scan: no agent, no noise
  [ "${#_CEL_ARGV[@]}" != 1 ] || read -r -a _CEL_ARGV <<<"${_CEL_ARGV[0]}"
}
# A word that starts with `-` is an option, never a runtime, whatever path it
# carries (`chrome --user-data-dir=/x/omp`).
_cel_agent_word() { # <argv word> -> the runtime it names
  local n
  case "$1" in -*) return 1 ;; esac
  n="${1##*/}"
  case "$n" in omp|pi|claude|codex|opencode|agy|omp.*|pi.*|cli.js|cli.mjs) printf '%s' "$n" ;; *) return 1 ;; esac
}
cel_agent_argv_name() { # <cmdline-file>
  local -a _CEL_ARGV
  _cel_argv_words "$1" || return 1
  case "${_CEL_ARGV[1]:-}" in __*) return 1 ;; esac
  _cel_agent_word "${_CEL_ARGV[0]:-}" || _cel_agent_word "${_CEL_ARGV[1]:-}"
}
# THE RUNTIME DAEMONS whose whole subtree belongs to no lane - only these, by
# name: omp's worker daemon runs the shared headless browser and its MCP
# servers. Any other `<runtime> __x` process is no agent itself, but what it
# starts is still checked, so a second runtime cannot hide under one.
_CEL_RUNTIME_DAEMONS=(__omp_worker_daemon)
cel_agent_helper_argv() { # <cmdline-file>
  local -a _CEL_ARGV ; local d
  _cel_argv_words "$1" || return 1
  _cel_agent_word "${_CEL_ARGV[0]:-}" >/dev/null || return 1
  for d in "${_CEL_RUNTIME_DAEMONS[@]}"; do [ "${_CEL_ARGV[1]:-}" != "$d" ] || return 0; done
  return 1
}

# Where the box remembers each directory's last native session (cel agent start).
_run_sessions_file() {
  if [ -n "${CEL_ORCH_SESSIONS:-}" ]; then printf '%s' "$CEL_ORCH_SESSIONS"
  elif [ -n "${CEL_TESTING:-}" ]; then printf '%s' "${TMPDIR:-/tmp}/cel-orch-sessions.json"
  else printf '%s' "${XDG_STATE_HOME:-$HOME/.local/state}/cel/orch-sessions.json"; fi
}

# NO HERDR SERVER IS AN EMPTY HERDR ROSTER - when that is provably so. Nothing
# starts the herdr server after a reboot until somebody attaches a client, and
# until then `herdr agent list` exits 1 with the error code server_not_running.
# Read as "unreadable", that refused every admission and so every Rex resume
# for as long as herdr stayed closed: on 29-30 Nov 2026 the steward's resume
# of every Rex agent failed with "agent inventory is unreadable" after two
# reboots, and the agents stayed down 15 hours, until herdr was opened by
# hand. A herdr pane is a terminal of its server, so with no server there is
# no herdr agent - unless something still looks like one (a server mid `herdr
# update --handoff`, a pane process that outlived its server, one whose
# environment was cleared). Then herdr agents may be live, which is unknown,
# and stays unreadable. A SURVIVOR is an agent runtime of this user that is
# neither a live managed Rex launch nor under one, nor in a Rex terminal
# (REX_SESSION), and either carries a herdr pane identity (HERDR_PANE_ID) or
# stands in a managed agent's directory or a directory with a recorded
# session. THE RESIDUAL RISK: a herdr agent run under a name not in
# cel_agent_argv_name (a `node x.js` or `bun run` wrapper), outside those
# directories, with its environment cleared, is not seen. A second copy of
# such an agent is still bounded by run_session_resumers (`--resume`,
# `--session`, or a continue in a directory with a recorded session) and the
# session claim every resume takes. Any other herdr failure is unreadable too.
_herdr_pane_survivor() { # -> 0 when some process may be a live herdr agent
  local proc="${CEL_PROC_ROOT:-/proc}" d f c p hops pid
  local -A dirs=() managed=()
  for f in "$(_rex_state)"/*.json; do
    [ -f "$f" ] || continue
    c="$(jq -r '.cwd // empty' "$f" 2>/dev/null)"; [ -z "$c" ] || dirs[$c]=1
    if _rex_receipt_valid "$f" && _rex_live "$f"; then managed[$(jq -r .pid "$f")]=1; fi
  done
  while IFS= read -r c; do [ -z "$c" ] || dirs[$c]=1; done \
    < <(jq -r 'keys[]?' "$(_run_sessions_file)" 2>/dev/null)
  for d in "$proc"/[0-9]*; do
    pid="${d##*/}"
    [ -z "${managed[$pid]:-}" ] && [ -O "$d/cmdline" ] || continue
    cel_agent_argv_name "$d/cmdline" >/dev/null || continue
    ! grep -qzs '^REX_SESSION=.' "$d/environ" || continue
    if ! grep -qzs '^HERDR_PANE_ID=.' "$d/environ"; then
      c="$(readlink "$d/cwd" 2>/dev/null)" || continue
      [ -n "${dirs[$c]:-}" ] || continue
    fi
    # under a live managed launch (its subagents, its tools) is that launch
    p="$pid" hops=0
    while p="$(awk '$1 == "PPid:" { print $2; exit }' "$proc/$p/status" 2>/dev/null)"; [ -n "$p" ] && [ "$p" -gt 1 ] && [ "$hops" -lt 64 ]; do
      [ -z "${managed[$p]:-}" ] || continue 2
      hops=$((hops + 1))
    done
    return 0
  done
  return 1
}
_herdr_roster() {
  local out rc=0
  out="$(herdr agent list 2>/dev/null)" || rc=$?
  if [ "$rc" = 0 ]; then printf '%s\n' "$out"; return 0; fi
  jq -e '.error.code == "server_not_running"' >/dev/null 2>&1 <<<"$out" || return 1
  ! _herdr_pane_survivor || return 1
  printf '{"result":{"agents":[]}}\n'
}

# All launch/status/admission consumers share this observation; Herdr remains
# unchanged when there are no managed Rex sessions.
cel_agent_list() {
  local h='{"result":{"agents":[]}}' r
  if have herdr; then
    h="$(_herdr_roster)" || return 1
  fi
  jq -e '.result.agents | type == "array"' >/dev/null 2>&1 <<<"$h" || return 1
  local -a files=("$(_rex_state)"/*.json)
  if [ ! -f "${files[0]:-}" ]; then printf '%s\n' "$h"; return 0; fi
  r="$(rex_agent_list)" || return 1
  jq -cn --argjson h "$h" --argjson r "$r" '$h | .result.agents += $r.result.agents'
}

# <replace>: the pane of the live launch an in-place restart replaces - its
# receipt, and only that one, may still be live.
_rex_preflight() { # name runtime [replace]; checked before anything is created
  local file; file="$(_rex_file "$1")"
  command -v "${CEL_REX_BIN:-rex}" >/dev/null || die 'cel agent start: rex is not on PATH'
  # An agent in a sandbox runs its runtime there, not here (_REX_EXEC).
  [ -n "${_REX_SANDBOX:-}" ] || command -v "$(agent_get "$2" bin)" >/dev/null || die "cel agent start: executable for $2 is unavailable"
  if [ -f "$file" ]; then _rex_receipt_valid "$file" || die "cel agent start: unreadable Rex receipt for $1; refusing to replace it"; fi
  if [ -n "${3:-}" ]; then
    [ -f "$file" ] && _rex_admission_live "$file" && [ "$(jq -r .pane_id "$file")" = "$3" ] \
      || die "cel agent start: $1 no longer runs in $3; nothing was stopped"
  elif [ -f "$file" ] && _rex_admission_live "$file"; then die "cel agent start: $1 already runs in Rex"; fi
  local m
  for m in pending pid replacing; do
    [ ! -e "$file.$m" ] || die "cel agent start: previous Rex launch for $1 is unresolved; inspect rex ls before retrying ($file.$m)"
  done
}

rex_native_session_valid() { # runtime native id
  case "$1" in
    claude|agy) [[ "$2" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] ;;
    opencode) [[ "$2" =~ ^ses_[A-Za-z0-9]+$ ]] ;;
    *) return 1 ;;
  esac
}

# A SUBAGENT'S TRANSCRIPT IS NEVER THE AGENT'S SESSION. omp runs task
# subagents inside the agent's own process - same PID, same hooks - and keeps
# each one's transcript in the parent session's own directory:
#   <sessions>/<stem>.jsonl           the agent's session
#   <sessions>/<stem>/<Task>.jsonl    a subagent it ran
# Recording one would make a restart resume the subagent. Claude's subagents
# never get here (its hook drops payloads carrying an agent_id); pi has no
# in-process subagents, and a separate process fails the reporter-PID check.
native_session_is_subagent() { # native session -> 0 for a subagent transcript
  case "$1" in /*/*.jsonl) [ -f "${1%/*}.jsonl" ] ;; *) return 1 ;; esac
}

# THE NATIVE SESSION A LAUNCH NAMES, proven before anything is created: an
# explicit native resume argument only, never an archived conversation from
# another runtime cast into native identity. Sets _REX_NATIVE.
_rex_launch_native() { # runtime cwd args...
  local rt="$1" cwd="$2"; shift 2
  local a previous="" native_flag="" native_requested=0
  _REX_NATIVE=""
  case "$rt" in claude) native_flag=--resume ;; opencode) native_flag=--session ;; agy) native_flag=--conversation ;; esac
  if [ -n "$native_flag" ]; then
    for a in "$@"; do
      if [ "$previous" = "$native_flag" ]; then _REX_NATIVE="$a"; fi
      case "$a" in "$native_flag") native_requested=1 ;; "$native_flag"=*) _REX_NATIVE="${a#*=}"; native_requested=1 ;; esac
      previous="$a"
    done
    [ -z "$_REX_NATIVE" ] || rex_native_session_valid "$rt" "$_REX_NATIVE" \
      || die "cel agent start: $rt native resume must name its exact native session identity"
  fi
  if [ "$rt" = opencode ] && [ "$native_requested" = 1 ]; then
    # A v2 --session may CREATE a missing ID. Direct callers must carry the
    # same prepared scope as cmd_run; never infer it from an old receipt.
    [ -n "${CEL_OPENCODE_AGENT:-}" ] && [ -n "${AGENT_ROLE_FILE:-}" ] && [ -n "${CEL_OPENCODE_CONFIG_FILE:-}" ] \
      || die 'cel agent start: OpenCode native resume requires the prepared scoped agent/config'
    opencode_validate_config "${CEL_OPENCODE_AGENT#cel-}" "$AGENT_ROLE_FILE" "$CEL_OPENCODE_CONFIG_FILE" \
      || die 'cel agent start: OpenCode native resume scope is not canonical'
    opencode_validate_session "$_REX_NATIVE" "$cwd" "$CEL_OPENCODE_AGENT" "${wsdir:-}" \
      || die 'cel agent start: refusing to publish an absent, mismatched, or unmigrated OpenCode native v2 root'
  fi
}

# The private launch script's environment: the workspace's declared env and
# env.local, not the Rex server's possibly stale login environment, then the
# launch identity pinned again.
_rex_launch_env() { # name cwd
  local name="$1" cwd="$2"
  printf 'export PATH=%q CEL_ROOT=%q\n' "$PATH" "$CEL_ROOT"
  if [ -f "${wsdir:-$cwd}/workspace.yaml" ]; then ws_env_exports "${wsdir:-$cwd}"; fi
  printf 'cd %q\nexport CEL_ROOT=%q\n' "$cwd" "$CEL_ROOT"
  printf 'export CEL_REX_STATE=%q\n' "$(_rex_state)"
  printf 'export CEL_SESSION_BACKEND=rex CEL_AGENT_NAME=%q CEL_REX_RECORD=%q\n' "$name" "$(_rex_file "$name")"
}

# THE LINE THE PRIVATE LAUNCH SCRIPT RUNS: the shared prefix, its runtime
# exec'd only AFTER any GitHub account guard ahead of `env` (keeping that
# guard's exit behavior), the OpenCode launcher, the executable, its argv. A
# dry run prints this (secret words masked) and a restart checks it before it
# stops anything, so neither can show or admit a line other than the one that
# runs. Mode `check` asks the OpenCode launcher to admit it and start nothing.
_rex_launch_line() { # runtime prefix executable run|check args...
  local rt="$1" prefix="$2" bin="$3" mode="$4"; shift 4
  printf '%s ' "${prefix/env CEL_ROLE=/exec env CEL_ROLE=}"
  if [ "$rt" = opencode ]; then
    if [ "$mode" = check ]; then opencode_launch_command check; else opencode_launch_command; fi
  fi
  printf '%q ' "$bin" "$@"
}

# NOTHING IS STOPPED FOR A LINE THAT WILL BE REFUSED. Before a restart stops
# a live agent, its relaunch's own script - the same environment, the same
# line - runs with the OpenCode launcher in --check mode: config, location
# and argv are admitted or refused exactly as the real launch would, and
# nothing native starts. Its refusal prints here, in the caller's terminal.
# Other runtimes have no launcher admission to ask.
rex_launch_check() { # name runtime cwd prefix args...
  local name="$1" rt="$2" cwd="$3" prefix="$4" bin d script rc=0; shift 4
  [ "$rt" = opencode ] || return 0
  _rex_launch_native "$rt" "$cwd" "$@"
  bin="$(command -v "$(agent_get "$rt" bin)")" || die "cel agent start: executable for $rt is unavailable"
  d="$(_rex_state)"; mkdir -p "$d"; chmod 700 "$d"
  # A private file, as the real script: env.local values never ride an argv.
  script="$(mktemp "$d/.check.XXXXXX")" || return 1
  chmod 700 "$script"
  { _rex_launch_env "$name" "$cwd"; _rex_launch_line "$rt" "$prefix" "$bin" check "$@"; printf '\n'; } > "$script"
  ( _rex_close_leases; exec /bin/bash "$script" ) </dev/null >&2 || rc=$?
  rm -f -- "$script"
  return "$rc"
}

# ── each agent in a scope of its own ─────────────────────────────────────────
# A Rex agent's runtime, and everything it starts (builds, test binaries,
# browsers), is a child of the Rex server. Left in the server's cgroup, one
# runaway takes the server with it: on 2026-11-21 an agent's 18 GB test
# binary caused a global OOM, the kernel killed it inside the server's scope,
# and systemd then stopped that scope (a scope's default OOMPolicy is `stop`)
# - the server and every agent's program ended.
#
# So a terminal's command runs through `systemd-run --user --scope`, which
# execs it in place (same PID, so receipts and Rex's child report are
# unchanged) in a scope of its own under cel-agents.slice:
#   - the agent's scope: MemoryMax (the kernel kills the agent's largest
#     process past it), MemorySwapMax (a runaway cannot fill the box's swap
#     first), OOMPolicy (`continue`: only the process the kernel chose dies,
#     the agent lives on; `kill` ends the agent's whole scope; `stop` stops it);
#   - cel-agents.slice: MemoryMax/MemoryHigh across every agent, set on the
#     live slice at each launch (systemctl set-property --runtime), so a
#     config change applies to running agents too.
# Box config `agent_memory:` (MB) overrides each; the defaults come from this
# box's RAM and swap. Refused slice limits only warn: the agent still gets its
# own scope. Only with no systemd-run, or no user manager answering within
# CEL_AGENT_MANAGER_TIMEOUT seconds (5; a wedged manager must not hang a
# launch, a resume or the steward's tick), does it fall back, with a warning,
# to the server's cgroup - the behaviour before.
REX_AGENT_SLICE=cel-agents.slice

_rex_meminfo_mb() { # MemTotal|SwapTotal -> MB; fails when unreadable
  local f="${CEL_MEMINFO:-}"
  # The suite never measures the box it runs on: only a fixture.
  if [ -z "$f" ]; then [ -z "${CEL_TESTING:-}" ] || return 1; f=/proc/meminfo; fi
  awk -v k="$1:" '$1 == k { printf "%d\n", $2 / 1024; found = 1 } END { exit !found }' "$f" 2>/dev/null
}

# Config first (a whole number of MB, at least <min>), else <percent> of the
# box's <MemTotal|SwapTotal>; empty (no limit) when neither can be had. An
# empty <key> is the default alone.
_rex_agent_memory() { # <key> <min> <percent> <MemTotal|SwapTotal>
  local v="" total
  [ -z "$1" ] || v="$(cel_config_get agent_memory "$1" 2>/dev/null || true)"
  if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge "$2" ]; then printf '%s' "$v"; return 0; fi
  total="$(_rex_meminfo_mb "$4")" || return 0
  printf '%s' "$(( total * $3 / 100 ))"
}

# One bounded call to the user manager: rc 124 when it did not answer in time.
_rex_user_manager() { # <systemctl> <args...>
  ( _rex_close_leases
    exec timeout -k 1 "${CEL_AGENT_MANAGER_TIMEOUT:-5}" "$@" ) </dev/null >/dev/null 2>&1
}

# The OOM policy a Rex agent's scope is launched with: the box's agent_memory.oom_policy, and continue when it names none of
# the three. Its own function so the settings screen reads the same answer the launch uses.
_rex_oom_policy() {
  local pol
  pol="$(cel_config_get agent_memory oom_policy 2>/dev/null || true)"
  case "$pol" in continue|kill|stop) ;; *) pol=continue ;; esac
  printf '%s' "$pol"
}
# Sets _REX_SCOPE: the words that go before a terminal's command, or none. Every setting is read before the
# slice, which all running agents share, is touched: 75 (b302, lib/common.sh cel_read_gate) when one could not
# be read, with nothing changed.
_rex_agent_scope() { # <agent name>
  _REX_SCOPE=()
  local run="${CEL_AGENT_SYSTEMD_RUN:-}" ctl="${CEL_AGENT_SYSTEMCTL:-}" why="" pol max swap unit rc smax shigh
  # The suite never reaches the live user manager: only its stand-ins.
  if [ -n "${CEL_TESTING:-}" ] && { [ -z "$run" ] || [ -z "$ctl" ]; }; then return 0; fi
  ctl="${ctl:-systemctl}"
  if ! run="$(command -v "${run:-systemd-run}")"; then why="systemd-run is not installed"
  elif ! _rex_user_manager "$ctl" --user show-environment; then why="no systemd user manager answers"
  fi
  if [ -z "$why" ]; then
    smax="$(_rex_agent_memory slice_max_mb 1 85 MemTotal)"
    shigh="$(_rex_agent_memory slice_high_mb 1 75 MemTotal)"
    # A throttle above the ceiling is not a pair: both take their defaults.
    if [ -n "$smax" ] && [ -n "$shigh" ] && [ "$shigh" -gt "$smax" ]; then
      smax="$(_rex_agent_memory '' 1 85 MemTotal)"; shigh="$(_rex_agent_memory '' 1 75 MemTotal)"
    fi
    local -a slice=()
    [ -z "$smax" ] || slice+=("MemoryMax=${smax}M")
    [ -z "$shigh" ] || slice+=("MemoryHigh=${shigh}M")
    pol="$(_rex_oom_policy)"
    max="$(_rex_agent_memory max_mb 1 40 MemTotal)"
    swap="$(_rex_agent_memory swap_max_mb 0 25 SwapTotal)"
    cel_read_gate || return $?
    rc=0
    [ "${#slice[@]}" = 0 ] || _rex_user_manager "$ctl" --user set-property --runtime "$REX_AGENT_SLICE" "${slice[@]}" || rc=$?
    if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
      why="no systemd user manager answers"
    elif [ "$rc" != 0 ]; then
      c_warn "Rex: the user manager refused $REX_AGENT_SLICE's limits (${slice[*]}) - $1 still gets a scope of its own, but nothing caps all agents together" >&2
    fi
  fi
  if [ -n "$why" ]; then
    c_warn "Rex: $1 runs inside the Rex server's own cgroup ($why) - an out-of-memory kill there can stop the server and end every Rex agent" >&2
    return 0
  fi
  unit="cel-agent-${1//[^A-Za-z0-9_.-]/_}-$(date +%s)-$$"
  _REX_SCOPE=("$run" --user --scope --quiet --collect --unit "$unit" --slice "$REX_AGENT_SLICE" -p "OOMPolicy=$pol")
  [ -z "$max" ] || _REX_SCOPE+=(-p "MemoryMax=${max}M")
  [ -z "$swap" ] || _REX_SCOPE+=(-p "MemorySwapMax=${swap}M")
  _REX_SCOPE+=(--)
}

# ── a relaunch comes back where it was ───────────────────────────────────────
# A RELAUNCH COMES BACK WHERE ITS TERMINAL IS. When this agent's previous receipt
# - the live one a restart replaces, or a dead one whose kept-open terminal is
# still there - names a terminal Rex still has, the new runtime opens beside it:
# split in the same window (a product agent's) or session, which keep their ids
# and labels. The old terminal closes only after the new one has started (the
# window is never left empty, so Rex never closes it), and before the new runtime
# starts (the script waits for the receipt), so two runtimes never share one
# session file. An agent still in a session of its own stays in it. With no live
# terminal, a product agent opens in its product's session, and an agent with no
# product gets a new window in the session it had, if Rex still has it; a session
# that is gone gets a new one, and that is said.
# A window-scoped receipt names its terminal in its window of the host's
# session: the window stays the host's, so the host comes back with it (the
# third field, empty for a session of its own).
_rex_prev_session() { # <receipt> <name> -> session<TAB>block<TAB>host, when it names a terminal of the agent's own
  local f="$1"
  [ -f "$f" ] && [ ! -L "$f" ] && _rex_receipt_valid "$f" || return 1
  _rex_reconcile_receipt "$f" || true
  jq -er --arg n "$2" "select(.name == \$n and .backend == \"rex\" and $_REX_SCOPE_JQ
    and (.rex_session | type == \"string\" and length > 0) and (.rex_block | type == \"string\" and length > 0))
    | [.rex_session, .rex_block, (if (.rex_scope // \"session\") == \"window\" then .rex_host else \"\" end)] | @tsv" "$f" 2>/dev/null
}
# 0 come back into <session>: _REX_PT_W/_REX_PT_B are the old terminal's
# window and block while Rex still has it there; 1 the session is gone; 2
# Rex did not answer - nothing may be opened. The
# roster is asked as the `rex new` that may follow would ask (a server it
# would start is started), unless <no-autostart> (a dry run starts none).
_rex_place() { # <session> <old-block> [--autostart=false]
  local s="$1" j
  _REX_PT_W=""; _REX_PT_B=""; _REX_PT_WHY=""
  _rex_call ${3:+"$3"} ls --json || { _REX_PT_WHY="$_REX_WHY"; return 2; }
  j="$_REX_ANS"
  jq -e '(.sessions? // .) | type == "array"' <<<"$j" >/dev/null 2>&1 || return 2
  jq -e --arg s "$s" '[(.sessions? // .)[]? | .session_id] | index($s) != null' <<<"$j" >/dev/null 2>&1 || return 1
  _rex_call --autostart=false session inspect "$s" --json || { _REX_PT_WHY="$_REX_WHY"; return 2; }
  j="$_REX_ANS"
  jq -e '(.windows // []) | type == "array"' <<<"$j" >/dev/null 2>&1 || return 2
  _REX_PT_W="$(jq -r --arg b "$2" 'first((.windows // [])[] | select(any(.layers[]?.blocks[]?; .block_id == $b)) | .window_id) // "" | strings' <<<"$j")"
  [ -z "$_REX_PT_W" ] || _REX_PT_B="$2"
}
# WHERE A BLOCK IS, by its id, across every session Rex lists. Rex keeps a block's
# id when its window moves to another session, so a receipt's session can be gone
# or stale while the block is not. Sets _REX_LOC_S and _REX_LOC_W. 0 found; 1 in no
# session; 2 Rex did not answer. A session that closes while the search reads it
# holds no block the search can find, so the search goes on past it.
_rex_locate_block() { # <block> [session to ask first]
  local b="$1" hint="${2:-}" j s insp w
  _REX_LOC_S=""; _REX_LOC_W=""
  if [ -n "$hint" ] && insp="$(_rex_cli --autostart=false session inspect "$hint" --json 2>/dev/null)" \
     && jq -e '(.windows // []) | type == "array"' <<<"$insp" >/dev/null 2>&1; then
    w="$(jq -r --arg b "$b" 'first((.windows // [])[] | select(any(.layers[]?.blocks[]?; .block_id == $b)) | .window_id) // empty' <<<"$insp")"
    [ -z "$w" ] || { _REX_LOC_S="$hint"; _REX_LOC_W="$w"; return 0; }
  fi
  j="$(_rex_cli --autostart=false ls --json 2>/dev/null)" || return 2
  jq -e '(.sessions? // .) | type == "array"' <<<"$j" >/dev/null 2>&1 || return 2
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    if ! insp="$(_rex_cli --autostart=false session inspect "$s" --json 2>/dev/null)"; then
      _rex_session_unlisted "$s" && continue
      return 2
    fi
    jq -e '(.windows // []) | type == "array"' <<<"$insp" >/dev/null 2>&1 || return 2
    w="$(jq -r --arg b "$b" 'first((.windows // [])[] | select(any(.layers[]?.blocks[]?; .block_id == $b)) | .window_id) // empty' <<<"$insp")"
    [ -z "$w" ] || { _REX_LOC_S="$s"; _REX_LOC_W="$w"; return 0; }
  done <<<"$(jq -r '(.sessions? // .)[]? | .session_id' <<<"$j")"
  return 1
}
# A RECEIPT FOLLOWS ITS BLOCK. Rex keeps a block's id when its window moves, so a
# receipt's session and window go stale when a window is moved by hand and the
# session it left is closed. Finds the block by id and rewrites the receipt to
# where it is (session, window and pane); then its pid follows its runtime
# (_rex_follow_runtime, b158). 0 the receipt names the block's place
# (now, or already); 1 the block is in no session (left as recorded); 2 Rex did not
# answer, or the receipt could not be written.
_rex_reconcile_receipt() { # <receipt>
  local f="$1" blk cs cw tmp rc=0
  blk="$(jq -r '.rex_block // empty' "$f" 2>/dev/null)"
  [ -n "$blk" ] || return 1
  cs="$(jq -r '.rex_session // empty' "$f" 2>/dev/null)"; cw="$(jq -r '.rex_window // empty' "$f" 2>/dev/null)"
  _rex_locate_block "$blk" "$cs" || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  if [ "$_REX_LOC_S" = "$cs" ] && { [ "$(jq -r '.rex_scope // "session"' "$f")" != window ] || [ "$_REX_LOC_W" = "$cw" ]; }; then
    _rex_follow_runtime "$f" || true
    return 0
  fi
  tmp="$(mktemp "$(dirname "$f")/.reconcile.XXXXXX")" || return 2
  chmod 600 "$tmp"
  jq --arg s "$_REX_LOC_S" --arg w "$_REX_LOC_W" \
    '.rex_session = $s | .pane_id = ("rex/" + $s + "/" + .rex_block) | (if (.rex_scope // "session") == "window" then .rex_window = $w else . end)' "$f" > "$tmp" \
    && mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 2; }
  _rex_follow_runtime "$f" || true
}
# THE STEWARD'S TICK MAKES EVERY RECEIPT FOLLOW ITS BLOCK. A window Rex moved by
# hand keeps its block, so each tick reconciles every receipt that names one
# (_rex_reconcile_receipt), under the receipt's own locks: a receipt a launch
# holds is skipped and reconciled on a later tick. A block in no session is left
# as recorded and named once - the names given are kept in $(_rex_state)/.unplaced
# (one <receipt><TAB><block> line each), and a block found again leaves that list.
# A named block whose recorded session Rex no longer lists is kept without a scan:
# no session Rex lists can hold it, so such a receipt costs the pass one rex ls,
# not a session inspect per session. The named blocks whose session is still listed
# are looked for together, in one look at each session Rex lists, and one that none
# of them holds is kept: a block not named yet, and one found again, still goes the
# whole way. Rex not answering ends the pass with the list unchanged.
#
# MOST RECEIPTS NEED NOTHING, and that is seen without their locks (b263): one whose
# process is live and whose terminal is where it says, in ONE look at each session
# for the whole pass (_rex_session_blocks), is what _rex_reconcile_receipt would
# leave as it is. Any other goes to it, which looks again for itself.
_rex_follow_receipts() { # [<array name>]: what each session held as this pass read it, for the sweeps of this pass (rex_generation_tick)
  local dir f name blk rc line named keep="" old sess listed="" listed_read=0 looked=0 s row valid pid start scope win at
  local -a rows=()
  local -A _rf_seen=()
  dir="$(_rex_state)"
  named=""; [ -r "$dir/.unplaced" ] && named="$(< "$dir/.unplaced")"
  mapfile -t rows < <(_rex_receipt_lines)
  for row in ${rows[@]+"${rows[@]}"}; do
    IFS=$'\x1f' read -r f valid pid start scope sess win blk _ <<<"$row"
    # the pass is long: an agent may have stopped since its line was read
    [ "$valid" = 1 ] && [ -f "$f" ] && [ ! -L "$f" ] && [ -n "$blk" ] || continue
    name="${f##*/}"; name="${name%.json}"; line="$name"$'\t'"$blk"
    if [ -n "$named" ] && [ -n "$sess" ] && grep -qxF -- "$line" <<<"$named"; then
      [ "$listed_read" = 1 ] || { listed="$(_rex_listed_sessions)" || return 0; listed_read=1; }
      grep -qxF -- "$sess" <<<"$listed" || { keep+="$line"$'\n'; continue; }
      if [ "$looked" = 0 ]; then
        looked=1
        while IFS= read -r s; do
          [ -n "$s" ] && [ -z "${_rf_seen[$s]:-}" ] || continue
          _rf_seen[$s]="$(_rex_session_blocks "$s")" || { looked=failed; break; }
        done <<<"$listed"
      fi
      if [ "$looked" = 1 ] && [[ $'\n'"$(printf '%s\n' "${_rf_seen[@]}")" != *$'\n'"$blk"$'\t'* ]]; then
        keep+="$line"$'\n'; continue
      fi
    fi
    if [ -n "$sess" ] && _rex_live_is "$pid" "$start"; then
      [ -n "${_rf_seen[$sess]+x}" ] || _rf_seen[$sess]="$(_rex_session_blocks "$sess")" || true
      at=$'\n'"$blk"$'\t'; [ "$scope" != window ] || at+="$win"$'\n'
      [[ $'\n'"${_rf_seen[$sess]}"$'\n' != *"$at"* ]] || continue
    fi
    rc=0; ( _regroup_hold "$f" || exit 3; [ -f "$f" ] || exit 0; _rex_reconcile_receipt "$f" ) || rc=$?
    case "$rc" in
      0) ;;
      1) grep -qxF -- "$line" <<<"$named" || c_warn "Rex: $name's terminal $blk is in no Rex session - its receipt is left as recorded, and nothing was moved or closed" >&2
         keep+="$line"$'\n' ;;
      3) grep -qxF -- "$line" <<<"$named" && keep+="$line"$'\n' ;;
      *) return 0 ;;
    esac
  done
  # The sweeps of this pass may take what was read here (b281): a session is skipped only for a live receipt whose
  # block it listed at the read, and reconciling a receipt or restoring a resume never takes a block out of a session.
  if [ -n "${1:-}" ]; then
    local -n held="$1"
    held=()
    if [ "${#_rf_seen[@]}" -gt 0 ]; then
      for s in "${!_rf_seen[@]}"; do held[$s]="${_rf_seen[$s]}"; done
    fi
  fi
  old="$(printf '%s' "$named")"
  [ "$(printf '%s' "$keep")" = "$old" ] && return 0
  if [ -z "$keep" ]; then rm -f -- "$dir/.unplaced"; return 0; fi
  printf '%s' "$keep" > "$dir/.unplaced" || return 0
}
# The terminals in <session>, one <block><TAB><window> a line, each in the first
# window that holds it; nothing, and rc 2, when Rex does not answer with its windows.
_rex_session_blocks() { # <session>
  local j
  j="$(_rex_cli --autostart=false session inspect "$1" --json 2>/dev/null)" && [ -n "$j" ] || return 2
  jq -r '
    reduce ((.windows // [])[] | .window_id as $w | .layers[]?.blocks[]? | {b: (.block_id | tostring), w: $w}) as $x
      ({}; if has($x.b) then . else .[$x.b] = $x.w end)
    | to_entries[] | [.key, .value] | @tsv' <<<"$j" 2>/dev/null || return 2
}
# Whether a live receipt holds one of a session's terminals: <blocks> are the terminals as _rex_session_blocks
# reads them (block TAB window, a line each), <rows> the receipt rows (_rex_receipt_rows). The first row of a block
# is the one _rex_session_idle reads, and a live one makes the session not idle: rc 0 then; 1 when no block says so,
# which is no answer either way (b281).
_rex_rows_busy() { # <blocks> <rows>
  local b w rn rb rs rp rl
  while IFS=$'\t' read -r b w; do
    [ -n "$b" ] || continue
    while IFS=$'\t' read -r rn rb rs rp rl; do
      [ "$rb" = "$b" ] || continue
      [ "$rl" = 1 ] && return 0
      break
    done <<<"$2"
  done <<<"$1"
  return 1
}
# A RESTART OR A LAUNCH IS IN PROGRESS, and the sweep takes no session while one
# is: a receipt a restart has set aside (.replacing), a launch whose receipt is not
# yet published (.pending), or the launch admission (launch.lock, which cel agent
# start holds for the whole of a launch). 0 one is - an admission that cannot be
# opened counts too; 1 none is.
_rex_sweep_held() {
  local d f fd
  d="$(_rex_state)"
  for f in "$d"/*.replacing "$d"/*.pending; do [ -e "$f" ] && return 0; done
  ( exec {fd}>>"$d/launch.lock" && flock -n "$fd" ) || return 0
  return 1
}
# THE SESSIONS REX LISTS, one id a line, from one rex ls. rc 2 when Rex does not
# answer or its answer is no session list.
_rex_listed_sessions() {
  local j
  j="$(_rex_cli --autostart=false ls --json 2>/dev/null)" || return 2
  jq -e '(.sessions? // .) | type == "array"' <<<"$j" >/dev/null 2>&1 || return 2
  jq -r '(.sessions? // .)[]? | .session_id' <<<"$j"
}
# 0 <session> is not in Rex's list now; anything else: it is listed, or Rex did not answer.
_rex_session_unlisted() { # <session>
  local j
  j="$(_rex_cli --autostart=false ls --json 2>/dev/null)" || return 2
  jq -e '(.sessions? // .) | type == "array"' <<<"$j" >/dev/null 2>&1 || return 2
  jq -e --arg s "$1" '[(.sessions? // .)[]? | .session_id] | index($s) == null' <<<"$j" >/dev/null 2>&1
}
# THE STEWARD CLOSES A PRODUCT'S SESSION NO AGENT IS IN. Only a session a product
# record names - one Celestial made for a product - is ever closed; every other Rex
# session is left alone, whatever its windows, since the owner's sessions are not
# Celestial's to close, and costs no Rex call. A product session with no agent's
# terminal in it - none at all, or only the idle shells a Rex restart left in dead
# agents' own terminals, with no resume still owed for them - is closed, and its
# product record is settled. A session holding an owner's terminal, a live agent's
# terminal, or a terminal whose receipt a launch holds, is kept. The sweep takes no
# session while a restart or a launch is in progress (_rex_sweep_held), and each
# session it judges idle is judged again under its locks (_rex_session_close).
# Steady state only: a restart's restore resumes into those shells, so the sweep never runs in a tick that restored.
# A CONNECTED CLIENT DOES NOT KEEP A SESSION. The owner's Rex app is a client of
# every session (rex client inspect lists each session under it, and Rex 1.0.1 has no
# per-session focus field), so a client's presence says nothing about one session.
# An empty product session closes, and the owner is told once (rex_sweep_notice_tick).
_rex_sweep_sessions() { # [<array name>]: what the pass read of each session (_rex_follow_receipts), used and cleared as sessions close
  local s insp rows products listed
  local -a ids=() mine=()
  local -A _no_held=()
  local -n held="${1:-_no_held}"
  products="$(rex_product_session_ids)"
  [ -n "$products" ] || return 0
  _rex_sweep_held && return 0
  listed="$(_rex_listed_sessions)" || return 0
  mapfile -t ids <<<"$listed"
  for s in ${ids[@]+"${ids[@]}"}; do
    [ -n "$s" ] && grep -qxF -- "$s" <<<"$products" && mine+=("$s")
  done
  [ ${#mine[@]} -gt 0 ] || return 0
  rows="$(_rex_receipt_rows)"
  for s in ${mine[@]+"${mine[@]}"}; do
    # a session the pass's receipt check read with a live agent's terminal in it is not idle on these rows, which is
    # all _rex_session_idle decides: it is not inspected again (b281)
    if [ -n "${held[$s]+x}" ] && _rex_rows_busy "${held[$s]}" "$rows"; then continue; fi
    insp="$(_rex_cli --autostart=false session inspect "$s" --json 2>/dev/null)" || continue
    jq -e '(.windows // []) | type == "array"' <<<"$insp" >/dev/null 2>&1 || continue
    _rex_session_idle "$s" "$insp" "$rows" || continue
    _rex_session_close "$s"
    held=()
  done
  return 0
}
# A SANDBOXED LANE'S WINDOW CLOSES ONCE ITS SANDBOX IS GONE AND ITS WORK IS SAVED.
# Rex keeps every agent's terminal after its program ends (--keep-open), and a lane's
# program, `cel sandbox attach <id> --window`, ends when its sandbox is destroyed.
# Closed here only when all of it holds: the sandbox's record says destroyed and its
# last save complete, with no work possible after it; the lane's process is gone; and
# Rex shows the window holding that one terminal with nothing running in it, or only
# the idle shell a Rex restart left (_rex_close_dead_terminal proves it, twice). A
# stopped sandbox's window waits and attaches again; a failed or lost one's, and one
# whose work was not all saved, stays for the owner to read. A receipt whose window is
# already gone goes too, by the same rule. The records are read once, on this host,
# and only when a finished lane is there to judge.
_rex_sweep_sandbox_windows() { # [<array name>]: the pass's sessions as the receipt check read them, cleared when a window closes
  local dir f sbx gone="" re='"sandbox": ?"[^"]'
  local -a lanes=()
  local -A _no_held=()
  local -n held="${1:-_no_held}"
  dir="$(_rex_state)"
  compgen -G "$dir/*.json" >/dev/null || return 0
  # the lanes are looked for first, in the receipts themselves (no process): a pass with none takes no launch lock
  for f in "$dir"/*.json; do
    if [ -r "$f" ] && [[ $(<"$f") =~ $re ]]; then lanes+=("$f"); fi
  done
  [ ${#lanes[@]} -gt 0 ] || return 0
  _rex_sweep_held && return 0
  for f in ${lanes[@]+"${lanes[@]}"}; do
    [ ! -L "$f" ] && _rex_receipt_valid "$f" && ! _rex_live "$f" || continue
    if [ -z "$gone" ]; then
      gone="$(timeout -k 1 "${CEL_REX_SANDBOX_STATUS_SECS:-5}" "$CEL_ROOT/bin/cel" sandbox list --all 2>/dev/null </dev/null \
        | jq -r '.[] | select(.state == "destroyed" and .life.saved.complete == true and .life.saved.working != true) | .id' 2>/dev/null)" || return 0
      [ -n "$gone" ] || return 0
    fi
    sbx="$(_rex_lane_window_close "$f" "$gone")" || continue
    c_ok "the Rex window of $(basename "$f" .json) is closed: its sandbox $sbx is gone and its work is saved" >&2
    # the only way a block leaves a session during the pass: what was read of that session is judged afresh (b281)
    held=()
  done
  return 0
}
# ONE FINISHED LANE'S WINDOW, judged and closed under its receipt's lock, which a launch
# holds while it moves a new receipt in: what was read before the lock is read again.
# The receipt goes only once Rex itself says the window is gone. <gone>: the sandboxes
# that are gone with their work saved, one a line. Prints the lane's. 0 closed.
_rex_lane_window_close() ( # <receipt> <gone>
  f="$1"
  { exec {fd}>>"$f.lock"; } 2>/dev/null && flock -n "$fd" || exit 1
  [ -f "$f" ] && _rex_receipt_valid "$f" && ! _rex_live "$f" || exit 1
  IFS=$'\t' read -r sbx s < <(jq -r '[(.sandbox // ""), (.rex_session // "")] | @tsv' "$f")
  [ -n "$sbx" ] && [ -n "$s" ] && grep -qxF -- "$sbx" <<<"$2" || exit 1
  _rex_close_dead_terminal "$f" || true
  _rex_container_absent "$f" || exit 1
  rm -f -- "$f" "$(_rex_subagent_overlay "$f")"
  _rex_product_settle "$s" >/dev/null 2>&1
  printf '%s' "$sbx"
)
# One line per receipt that names a Rex block: <receipt name>, its block, its
# session, its pid, and 1 when that process is live (_rex_live).
_rex_receipt_rows() {
  local f valid pid start sess blk live
  while IFS=$'\x1f' read -r f valid pid start _ sess _ blk _; do
    [ "$valid" = 1 ] && [ ! -L "$f" ] && [ -n "$blk" ] || continue
    live=0; _rex_live_is "$pid" "$start" && live=1
    f="${f##*/}"; printf '%s\t%s\t%s\t%s\t%s\n' "${f%.json}" "$blk" "$sess" "$pid" "$live"
  done < <(_rex_receipt_lines)
}
# 0 every terminal in <session> is an idle shell a Rex restart left in a dead
# agent's own terminal (_rex_block_runs rc 4), with no resume still owed for that
# agent; 1 anything else - an owner's terminal, a live agent's, a program, an
# unknown answer. <receipt rows>: _rex_receipt_rows.
_rex_session_idle() { # <session> <session inspect json> <receipt rows>
  local s="$1" insp="$2" rows="$3" out p w b row name pid live rc
  local -a lines=()
  # THE PAIRS, ONE WINDOW AND BLOCK A LINE, read whole or not at all. A window with
  # no layers or blocks names an empty block, which the loop refuses; a jq error
  # anywhere leaves no answer, and no answer is never idle.
  out="$(jq -r '(.windows // [])[] | (.window_id // "") as $w
    | ([(.layers // [])[] | (.blocks // [])[] | (.block_id // "")]) as $bs
    | if ($bs | length) == 0 then [$w, ""] else ($bs[] as $b | [$w, $b]) end | @tsv' <<<"$insp")" || return 1
  [ -n "$out" ] || return 0
  mapfile -t lines <<<"$out"
  for p in "${lines[@]}"; do
    IFS=$'\t' read -r w b <<<"$p"
    [ -n "$w" ] && [ -n "$b" ] || return 1
    row="$(awk -F'\t' -v b="$b" '$2 == b { print; exit }' <<<"$rows")"
    [ -n "$row" ] || return 1
    IFS=$'\t' read -r name _ _ pid live <<<"$row"
    [ "$live" = 0 ] || return 1
    if [ -e "$(_rex_owed_dir)/$name.json" ] || [ -e "$(_rex_owed_dir)/$name.tsv" ]; then return 1; fi
    rc=0; _rex_block_runs "$s" "$w" "$b" "$pid" || rc=$?
    [ "$rc" = 4 ] || return 1
  done
  return 0
}
# Closes a session the sweep found idle. The judgement is made again under locks:
# every receipt that names it - by session or by one of its terminals - and the
# product record that names it are locked (never waited for: a launch holds one),
# so a launch that starts meanwhile is refused and the session stays. A product
# agent's window opens under its record's lock (_rex_product_open); a restart holds
# its receipt aside instead, which the sweep waits out (_rex_sweep_held). The record
# is settled under the lock this already holds: _rex_product_settle would block on it.
# The blocks are read as _rex_session_idle reads them - a window with no layers, or a
# layer with no blocks, names none - and whole or not at all: a jq error leaves no
# list, and with no list the session is kept, for a block it missed would go unlocked.
_rex_session_close() { # <session>
  local s="$1" insp rows blocks name blk sess rec wsp prd
  local -a files=()
  insp="$(_rex_cli --autostart=false session inspect "$s" --json 2>/dev/null)" || return 0
  blocks="$(jq -r '(.windows // [])[] | (.layers // [])[] | (.blocks // [])[] | .block_id // empty' <<<"$insp" 2>/dev/null)" || return 0
  rows="$(_rex_receipt_rows)"
  while IFS=$'\t' read -r name blk sess _; do
    [ -n "$name" ] || continue
    if [ "$sess" = "$s" ] || grep -qxF -- "$blk" <<<"$blocks"; then files+=("$(_rex_file "$name")"); fi
  done <<<"$rows"
  rec="$(_rex_product_record_of "$s")" || return 0
  wsp="$(jq -r '.workspace // empty' "$rec" 2>/dev/null)"; prd="$(jq -r '.product // empty' "$rec" 2>/dev/null)"
  (
    local f fd pfd
    for f in ${files[@]+"${files[@]}"}; do exec {fd}>"$f.lock" && flock -n "$fd" || exit 1; done
    exec {pfd}>"${rec%.json}.lock" && flock -n "$pfd" || exit 1
    [ "$(jq -r '.session_id // empty' "$rec" 2>/dev/null)" = "$s" ] || exit 1
    insp="$(_rex_cli --autostart=false session inspect "$s" --json 2>/dev/null)" || exit 1
    jq -e '(.windows // []) | type == "array"' <<<"$insp" >/dev/null 2>&1 || exit 1
    _rex_session_idle "$s" "$insp" "$(_rex_receipt_rows)" || exit 1
    _rex_cli --autostart=false kill "$s" >/dev/null 2>&1 || exit 1
    _rex_product_settle_locked "$rec" "$s"
  ) && { c_ok "closed Rex session $s: no agent is in it" >&2; _rex_sweep_note "$wsp" "$prd" "$s"; }
  return 0
}
# THE OWNER IS TOLD OF A CLOSED SESSION, ONCE. The sweep notes each session it
# closes (<workspace> TAB <product> TAB <session>, in the state dir); the steward's
# notice step takes the notes at its next tick (rex_sweep_notice_tick) and files one
# routine notice per workspace. A tick that closed nothing leaves no note: none is filed.
_rex_sweep_note() { # <workspace> <product> <session>
  mkdir -p "$(_rex_state)" && printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$(_rex_state)/.sweep-closed"
}
# Check for an idle product session without closing it while launches are held.
_rex_sweep_has_idle() {
  local products listed rows s insp
  products="$(rex_product_session_ids)"
  [ -n "$products" ] || return 1
  listed="$(_rex_listed_sessions)" || return 1
  rows="$(_rex_receipt_rows)"
  while IFS= read -r s; do
    grep -qxF -- "$s" <<<"$listed" || continue
    insp="$(_rex_cli --autostart=false session inspect "$s" --json 2>/dev/null)" || continue
    jq -e '(.windows // []) | type == "array"' <<<"$insp" >/dev/null 2>&1 || continue
    _rex_session_idle "$s" "$insp" "$rows" && return 0
  done <<<"$products"
  return 1
}
# Acknowledge only a queued warning, never a newer launch under the same name.
rex_sweep_notice_sent() { # <marker basename> <generation>
  [[ "$1" == *.pending && "$1" != */* ]] || return 1
  local marker="$(_rex_state)/$1"
  [ "$(stat -c '%Y:%i:%z' -- "$marker" 2>/dev/null)" = "$2" ] || return 0
  printf '%s\n' "$2" > "$marker.warned" || return 1
  rm -f -- "$marker.unresolved"
}
rex_sweep_notice_tick() {
  local f taken marker stamp name now dir ws i extra='' first failed clock hold=0 explanation
  local -a markers=() stamps=() spaces=() reasons=()
  f="$(_rex_state)/.sweep-closed"
  for marker in "${f%/*}"/*.pending.warned "${f%/*}"/*.pending.unresolved; do
    [ -f "$marker" ] && [ ! -e "${marker%.*}" ] && rm -f -- "$marker"
  done
  # Never expire a launch on age alone. Remember the file generation, so a
  # later failed attempt for the same agent can be reported in its own right.
  now="$(date +%s)"
  for marker in "${f%/*}"/*.pending; do
    [ -f "$marker" ] || continue
    stamp="$(stat -c '%Y:%i:%z' -- "$marker" 2>/dev/null)" || continue
    (( now - ${stamp%%:*} > 3600 )) || continue
    [ "$(cat -- "$marker.warned" 2>/dev/null || :)" != "$stamp" ] || continue
    # Resolve the whole batch before acknowledging any warning or taking the
    # closed sessions. Old markers lack line two: never guess among workspaces.
    dir="$(awk 'NR == 2 {print; exit}' "$marker")" || dir=''
    if [ -n "$dir" ]; then
      ws="$(ws_name "$dir")" || ws=''
    else
      ws="$(registry_names)" || ws=''
    fi
    explanation=''
    if [[ -z "$ws" || "$ws" == *$'\n'* || "$ws" == *$'\t'* ]]; then
      # Count from the first failed lookup, not from launch. Start every
      # marker's clock in this pass so failures do not queue hour by hour.
      clock="$(_rex_now)"; first=''; failed=''
      IFS=$'\t' read -r first failed 2>/dev/null < "$marker.unresolved" || :
      if [[ "$failed" != "$stamp" || ! "$first" =~ ^[0-9]+$ ]]; then
        first="$clock"; printf '%s\t%s\n' "$first" "$stamp" > "$marker.unresolved" || return 1
      fi
      if (( clock - first < 3600 )); then
        printf 'lookup-failed\t%s\n' "${marker##*/}"
        hold=1; continue
      fi
      # A box-level escalation goes to root like a server failure. With
      # no registry, use a known closed-session mailbox if available.
      ws="$(registry_names 2>/dev/null)" || ws=''; ws="${ws%%$'\n'*}"
      if [ -z "$ws" ] && [ -s "$f" ]; then ws="$(awk -F'\t' 'NF==3 && $1!="" {print $1; exit}' "$f")"; fi
      explanation="Rex could not resolve the workspace for $marker for an hour. Check the workspace registry. "
    else
      rm -f -- "$marker.unresolved"
    fi
    markers+=("$marker"); stamps+=("$stamp"); spaces+=("$ws"); reasons+=("$explanation")
  done
  [ "$hold" = 0 ] || return 0
  if (( ${#markers[@]} )) && _rex_sweep_has_idle; then
    extra=' The sweep found empty sessions.'
  fi
  for i in "${!markers[@]}"; do
    marker="${markers[i]}"; stamp="${stamps[i]}"
    [ "$(stat -c '%Y:%i:%z' -- "$marker" 2>/dev/null)" = "$stamp" ] || continue
    name="${marker##*/}"
    printf 'pending\t%s\t%s\t%s\t%sA Rex launch pending for over an hour holds the sweep and the next launch of %s.%s Check rex ls. If the launch failed, remove %s and launch %s again.\n' \
      "${spaces[i]}" "$name" "$stamp" "${reasons[i]}" "${name%.json.pending}" "$extra" "$marker" "${name%.json.pending}"
  done
  [ -s "$f" ] || return 0
  taken="$f.taken.$$"
  mv -f -- "$f" "$taken" 2>/dev/null || return 0
  cat -- "$taken"
  rm -f -- "$taken"
}
# Rex omits child and foreground once the program has exited.
_REX_FINISHED_JQ='(.error // null) == null and (.child // null) == null and (.foreground // null) == null
  and (.last_exit | type == "object" and (.exit_code | type == "number"))'
# THE SHELL A REX RESTART LEAVES IN A TERMINAL. A restarted Rex server brings
# every saved session back with the same session, window and block ids, each
# terminal running a fresh login shell (seen on the box: last_exit null,
# child and foreground the same zsh, in the agent's old directory). Rex says
# so when: no error, child and foreground both present with the same pid,
# the child named as the user's login shell, and that process has no
# process of its own (/proc/<pid>/task/*/children all empty - one that
# cannot be read is not idle). A program in front, a background job, another
# program, or anything Rex did not say is not this.
_rex_login_shell() { # -> the basename of this user's login shell
  local sh
  if [ -n "${CEL_TESTING:-}" ] && [ -n "${CEL_REX_LOGIN_SHELL:-}" ]; then sh="$CEL_REX_LOGIN_SHELL"
  else sh="$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f7)"; fi
  sh="${sh##*/}"
  [ -n "$sh" ] && printf '%s' "$sh"
}
# 0 <info> is a restored idle shell; else 1, with _REX_KEPT_WHY saying what
# runs there instead.
_rex_shell_idle() { # <process-report-json>
  local sh pid fg name kids
  _REX_KEPT_WHY="Rex did not say what runs in it"
  # One field per value, empty ones kept: a tab is whitespace to read.
  IFS=$'\x1f' read -r pid fg name < <(jq -r 'select(type == "object" and (.error // null) == null)
    | [(.child.pid? // "" | tostring), (.foreground.pid? // "" | tostring), (.foreground.name? // .child.name? // "" | tostring)] | join("\u001f")' <<<"$1" 2>/dev/null)
  [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$fg" =~ ^[0-9]+$ ]] || return 1
  _REX_KEPT_WHY="it runs a program (${name:-unnamed})"
  [ "$fg" = "$pid" ] || return 1
  sh="$(_rex_login_shell)" || return 1
  [ "$(jq -r '.child.name // "" | tostring' <<<"$1")" = "$sh" ] || return 1
  _REX_KEPT_WHY="its shell's processes could not be read"
  local -a f=(/proc/"$pid"/task/*/children)
  kids="$(cat -- "${f[@]}" 2>/dev/null)" || return 1
  _REX_KEPT_WHY="its shell runs a background job"
  [ -z "${kids//[[:space:]]/}" ] || return 1
  _REX_KEPT_WHY=""
}
# 0 Rex reports <pid> as the block's child; 1 a finished program and nothing
# running; 4 a restored idle shell (_rex_shell_idle); 2 anything else, or no
# answer - _REX_KEPT_WHY says which. No <window>: asked of the session.
_rex_block_runs() { # <session> <window|""> <block> <pid|"">
  local info
  _REX_KEPT_WHY="Rex did not say what runs in it"
  info="$(_rex_cli --autostart=false block call process '{}' -s "$1" ${2:+-w "$2"} -b "$3" 2>/dev/null)" || return 2
  if [ -n "$4" ] && jq -e --argjson p "$4" '(.error // null) == null and .child.pid == $p' <<<"$info" >/dev/null 2>&1; then return 0; fi
  jq -e "$_REX_FINISHED_JQ" <<<"$info" >/dev/null 2>&1 && return 1
  _rex_shell_idle "$info" && return 4
  return 2
}
# 0 present, 1 absent (or its session is), 2 unknown.
_rex_block_present() { # <session> <block>
  local j
  if ! j="$(_rex_cli --autostart=false session inspect "$1" --json 2>/dev/null)"; then
    j="$(_rex_cli --autostart=false ls --json 2>/dev/null)" || return 2
    jq -e --arg s "$1" '(.sessions? // .) | type == "array" and ([.[]? | .session_id] | index($s) == null)' <<<"$j" >/dev/null 2>&1 && return 1
    return 2
  fi
  jq -e '(.windows // []) | type == "array"' <<<"$j" >/dev/null 2>&1 || return 2
  jq -e --arg b "$2" 'any((.windows // [])[].layers[]?.blocks[]?; .block_id == $b)' <<<"$j" >/dev/null 2>&1 && return 0
  return 1
}
# A DEAD LAUNCH LEFT NOTHING RUNNING - the test a reviewer's reconcile rests
# on (rust/crates/cel-gc retire.rs), once its PID generation is proven exited:
# Rex says that launch's run in its terminal has ended - the terminal is gone
# (no window of its session holds its block, or the session itself is gone:
# _rex_block_present's 1), or the terminal it still shows holds a finished
# program and nothing running (_REX_FINISHED_JQ: no error, child and
# foreground null or omitted, as Rex leaves them, and a last exit recorded),
# or only the idle login shell a Rex server restart puts in every terminal it
# restores (_rex_shell_idle) - and no process of this user still carries the
# launch (_rex_launch_survivor: a tool, a background job, a watcher that
# outlived it). Prints what Rex said, `gone`, `finished <exit status>` or
# `restored-shell`. Rex not answering (an unknown answer is never gone),
# anything running in the terminal, an exit Rex did not record, a receipt
# that does not name its own terminal, or a survivor: rc 1, nothing printed.
rex_launch_left_nothing() { # <receipt>
  local f="$1" pane scope s w b info said rc=0
  [ -f "$f" ] && [ ! -L "$f" ] && _rex_receipt_valid "$f" || return 1
  IFS=$'\t' read -r pane scope s w b < <(jq -r '[(.pane_id // "-"), (.rex_scope // "session"), (.rex_session // "-"),
    (.rex_window // "-"), (.rex_block // "-")] | map(if . == "" then "-" else . end) | @tsv' "$f" 2>/dev/null)
  [ "$s" != - ] && [ "$b" != - ] && [ "$pane" = "rex/$s/$b" ] || return 1
  _rex_block_present "$s" "$b" || rc=$?
  case "$rc" in
    1) said=gone ;;
    0)
      local -a at=(-s "$s")
      case "$scope" in
        window) [ "$w" != - ] || return 1; at+=(-w "$w") ;;
        session) ;;
        *) return 1 ;;
      esac
      info="$(_rex_cli --autostart=false block call process '{}' "${at[@]}" -b "$b" 2>/dev/null)" || return 1
      if jq -e "$_REX_FINISHED_JQ" <<<"$info" >/dev/null 2>&1; then said="finished $(jq -r '.last_exit.exit_code' <<<"$info")"
      elif _rex_shell_idle "$info"; then said=restored-shell
      else return 1; fi ;;
    *) return 1 ;;
  esac
  ! _rex_launch_survivor "$f" || return 1
  printf '%s' "$said"
}
# A PROCESS STILL CARRIES A LAUNCH when its environment names the launch's
# receipt (CEL_REX_RECORD, set for the runtime and inherited by everything it
# starts). 0 when one is seen - or when no process can be listed at all. A
# process whose environ cannot be read (another user's, a race with its exit)
# is passed over, as is one started with its environment cleared (env -i, a
# cleared setsid): a miss only lets a dead reviewer's row go, never a session.
_rex_launch_survivor() { # <receipt>
  local proc="${CEL_PROC_ROOT:-/proc}"
  local -a environs=("$proc"/[0-9]*/environ)
  [ -e "${environs[0]}" ] || return 0
  grep -qszxF -- "CEL_REX_RECORD=$1" "${environs[@]}"
}
# THE OLD TERMINAL of a relaunch that came back beside it closes only when Rex
# reports it running the receipt's own live runtime (a restart's), or - that
# receipt not live - a finished program or the idle shell a Rex restart left
# there (_rex_block_runs' 1 or 4), proven twice, the second just before the
# close; with a live runtime, closed means that runtime is seen gone. 0
# closed; 3 not proven, nothing closed, _REX_KEPT_WHY says what runs there; 1
# not seen through.
_rex_close_old_block() { # <session> <window> <block> <receipt|"">
  local s="$1" w="$2" b="$3" f="$4" pid="" rc=0 i
  if [ -n "$f" ] && _rex_live "$f"; then pid="$(jq -r .pid "$f")"; fi
  _rex_block_runs "$s" "$w" "$b" "$pid" || rc=$?
  if [ -n "$pid" ] && [ "$rc" != 0 ]; then
    # It may have exited since: then only a finished program or a restored
    # shell will do.
    if _rex_live "$f"; then _REX_KEPT_WHY="the agent it replaces still runs, but Rex does not show it there"; return 3; fi
    pid=""; rc=0; _rex_block_runs "$s" "$w" "$b" "" || rc=$?
  fi
  if [ -z "$pid" ]; then
    [ "$rc" = 1 ] || [ "$rc" = 4 ] || return 3
    rc=0; _rex_block_runs "$s" "$w" "$b" "" || rc=$?
    [ "$rc" = 1 ] || [ "$rc" = 4 ] || return 3
  fi
  _rex_cli --autostart=false block close -s "$s" -w "$w" "$b" >/dev/null 2>&1 || return 1
  _rex_product_settle "$s"
  [ -n "$pid" ] || return 0
  for ((i = 0; i < 50; i++)); do _rex_live "$f" || return 0; sleep 0.1; done
  return 1
}

# WHAT A LAUNCH WOULD DO WITH ITS TERMINAL, for a dry run: the placement the
# launch makes (_rex_place, then a product agent's door, _rex_product_plan), asked
# of Rex read-only. <replace>: the pane of the live agent a restart replaces.
rex_launch_plan() { # <name> <cwd> <label> <script-line> [replace]
  local name="$1" cwd="$2" label="$3" what="$4" replace="${5:-}" prev ps pb ph rc=4 before=""
  if prev="$(_rex_prev_session "$(_rex_file "$name")" "$name")"; then
    IFS=$'\t' read -r ps pb ph <<<"$prev"
    rc=0; _rex_place "$ps" "$pb" --autostart=false || rc=$?
  fi
  if [ "$rc" = 0 ] && [ -n "$_REX_PT_B" ]; then
    if [ -n "${_REX_PRODUCT:-}" ]; then
      # a product agent's window is named for it, also when it comes back in place
      printf 'rex split -s %s -b %s --cwd %s --shell=none --focus=false -- <private launch script: %s>; rex block close -s %s -w %s %s; rex window rename %s %s -s %s\n' \
        "$ps" "$_REX_PT_B" "$cwd" "$what" "$ps" "$_REX_PT_W" "$_REX_PT_B" "$_REX_PT_W" "$name" "$ps"
      printf '(in place: %s comes back in its window %s of Rex session %s, which keeps its id and other windows; the window is named %s)\n' "$name" "$_REX_PT_W" "$ps" "$name"
      return 0
    fi
    printf 'rex split -s %s -b %s --cwd %s --shell=none --focus=false -- <private launch script: %s>; rex block close -s %s -w %s %s\n' \
      "$ps" "$_REX_PT_B" "$cwd" "$what" "$ps" "$_REX_PT_W" "$_REX_PT_B"
    printf '(in place: %s comes back in its window %s of Rex session %s, which keeps its id, label and other windows)\n' "$name" "$_REX_PT_W" "$ps"
    return 0
  fi
  case "$rc" in
    1) printf '(Rex session %s of %s is gone: it opens in a new session)\n' "$ps" "$name" ;;
    2) [ -n "${_REX_PRODUCT:-}" ] || printf '(Rex did not answer whether session %s of %s is still there%s: the launch asks again, and refuses rather than open a second one if it still cannot tell)\n' "$ps" "$name" "${_REX_PT_WHY:+ - $_REX_PT_WHY}" ;;
  esac
  if [ -n "${_REX_PRODUCT:-}" ]; then
    [ -z "$replace" ] || printf '(the agent it replaces stops first: rex block close <owned terminal>)\n'
    _rex_product_plan "$name" "$(ws_name "${wsdir:-$cwd}")" "$_REX_PRODUCT" "$cwd" "$what"
    return 0
  fi
  if [ "$rc" = 0 ]; then
    printf 'rex window new -s %s %s --cwd %s --shell=none --focus=false -- <private launch script: %s>\n' "$ps" "$label" "$cwd" "$what"
    printf '(in place: %s comes back in a new window of Rex session %s, which keeps its id, label and other windows)\n' "$name" "$ps"
    return 0
  fi
  [ -z "$replace" ] || before="rex block close <owned terminal>; $before"
  printf '%srex new %s --cwd %s --window %s --shell=none --keep-open -- <private launch script: %s>\n' "$before" "$name" "$cwd" "$label" "$what"
}

# A product agent names its product in _REX_PRODUCT (a member's team in
# _REX_TEAM): its window opens in that product's Rex session, joined or opened
# under the product's record lock (_rex_product_open). Without one the agent
# opens a session of its own - or comes back into the one it has (above). An
# agent in a sandbox (cel agent start --sandbox) names its
# sandbox in _REX_SANDBOX: its terminal runs `cel sandbox attach <id> --window`, the
# agent's runtime being inside, so no runtime line and no native session here.
# The launch takes the value and clears it, in the caller's scope and in the
# environment too: a sandbox named for one launch never reaches the next one
# (nor the agent it starts); this launch's preflight sees its own copy.
# A restart names the pane of the live agent it replaces in _REX_REPLACE:
# that agent is stopped by this launch - in place, only once its replacement's
# terminal has started; a launch that fails before then leaves it running,
# and says so (it dies: nothing was stopped).
_rex_launch() { # name runtime cwd label envprefix args...
  local name="$1" rt="$2" cwd="$3" label="$4" prefix="$5"; shift 5
  local _REX_NATIVE native="" sandbox="${_REX_SANDBOX:-}" replace="${_REX_REPLACE:-}"
  unset _REX_SANDBOX _REX_REPLACE
  local _REX_SANDBOX="$sandbox"
  if [ -z "$sandbox" ]; then
    _rex_launch_native "$rt" "$cwd" "$@"
    native="$_REX_NATIVE"
  fi
  local d file script resp session block pid start bin window="" host="" product="${_REX_PRODUCT:-}"
  local prev="" ps="" pb="" ph="" place=4 inplace=0 old="" still="" carry='{}'
  local -a _REX_SCOPE=()
  d="$(_rex_state)"; mkdir -p "$d"; chmod 700 "$d"
  file="$(_rex_file "$name")"
  local lock
  exec {lock}>"$file.lock"
  flock -n "$lock" || die "cel agent start: another Rex launch owns $name"
  local _REX_LAUNCH_FD="$lock"
  # The receipt's pid follows its runtime before admission reads it (b158); a first launch has none.
  [ ! -f "$file" ] || _rex_follow_runtime "$file" || true
  _rex_preflight "$name" "$rt" "$replace"
  # b302 (lib/common.sh cel_read_gate): what is read here is asked for while the old receipt is still in its place.
  local wsn=""
  [ -n "$sandbox" ] || bin="$(command -v "$(agent_get "$rt" bin)")"
  [ -z "$product" ] || wsn="$(ws_name "${wsdir:-$cwd}")"
  cel_read_gate || return $?
  [ -z "$replace" ] || still=" - $name was NOT stopped and still runs in $replace"
  if prev="$(_rex_prev_session "$file" "$name")"; then
    IFS=$'\t' read -r ps pb ph <<<"$prev"
    place=0; _rex_place "$ps" "$pb" || place=$?
    case "$place" in
      1) c_warn "Rex: session $ps of $name is gone - $name opens in a new session" ;;
      2) die "cel agent start: Rex did not say whether session $ps of $name is still there${_REX_PT_WHY:+ - $_REX_PT_WHY}; refusing to open a second session for it$still" ;;
    esac
  fi
  script="$(mktemp "$d/.launch.XXXXXX")"; chmod 700 "$script"
  # No secret values in the roster or Rex command arguments. The private
  # one-shot script deletes itself once the terminal has opened it; one the
  # terminal never ran goes with its abandoned launch.
  {
    printf '#!/bin/bash\nset -e\nrm -f -- %q\n' "$script"
    printf 'printf "%%s" "$$" > %q\n' "$file.pid"
    # Wait for the parent to publish the identity before runtime hooks fire.
    printf 'for ((i=0;i<100;i++)); do [ -f %q ] && break; sleep 0.1; done\n' "$file"
    printf '[ -f %q ] || exit 1\n' "$file"
    _rex_launch_env "$name" "$cwd"
    if [ -n "$sandbox" ]; then
      printf 'exec %q sandbox attach %q --window\n' "$CEL_ROOT/bin/cel" "$sandbox"
    else
      _rex_launch_line "$rt" "$prefix" "$bin" run "$@"; printf '\n'
    fi
  } > "$script"
  # The script holds the workspace's env, read as it was written; nothing is stopped or open yet.
  cel_read_gate || { rm -f -- "$script"; return 75; }
  # Pipeline cleanup reads the script on line one. Keep the workspace even
  # when the script has already unlinked itself and no receipt was published.
  printf '%s\n%s\n' "$script" "${wsdir:-$cwd}" > "$file.pending"; chmod 600 "$file.pending"
  # The launch's last reads, the box's memory limits: still nothing is stopped or open.
  _rex_agent_scope "$name" || { rm -f -- "$file.pending" "$script"; return 75; }
  # Only now, with every check behind it, does the receipt go: a refused launch leaves it, a dead agent's too. The
  # replaced one steps aside, so the new script cannot mistake it for its own; every failure before the old agent
  # stops puts it back.
  if [ -n "$replace" ]; then old="$file.replacing"; mv -f -- "$file" "$old"; carry="$(_rex_error_carry "$old" "$@")"; fi
  rm -f "$file"
  if [ "$place" = 0 ] && [ -n "$_REX_PT_B" ]; then
    # In place: the new terminal splits beside the old one, in the window (or
    # session) it came from, which keeps the host it was opened for (empty for a
    # session of its own). A timeout can have opened the terminal: the pending
    # markers stay and a blind retry is refused, as for a new session.
    host="$ph"
    resp="$(_rex_cli split -s "$ps" -b "$_REX_PT_B" --cwd "$cwd" --shell=none --keep-open --focus=false --json -- ${_REX_SCOPE[@]+"${_REX_SCOPE[@]}"} /bin/bash "$script")" \
      || { _rex_unreplace "$old" "$file"; die "cel agent start: Rex launch was not acknowledged; inspect rex window ls -s $ps before retrying ($name)$still"; }
    window="$_REX_PT_W"
    block="$(jq -er '.block_ids[0] | select(type == "string" and length > 0)' <<<"$resp")" \
      || { _rex_unreplace "$old" "$file"; die "Rex returned no terminal identity$still"; }
    session="$ps"; inplace=1
  elif [ -n "$product" ]; then
    # A product agent's window: the product's session, joined or opened under its
    # record lock. The agent it replaces stops first, as for a session of its own.
    if [ -n "$old" ]; then
      if ! _rex_stop_receipt "$old"; then
        _rex_unreplace "$old" "$file"; rm -f -- "$file.pending" "$script"
        die "cel agent start: could not stop Rex terminal $replace"
      fi
      old=""
    fi
    local po=0
    _rex_product_open "$wsn" "$product" "$name" "$cwd" "$script" ${_REX_SCOPE[@]+"${_REX_SCOPE[@]}"} || po=$?
    case "$po" in
      0) ;;
      2) # Rex did not answer before anything was opened: no terminal to find, so
         # the pending marker goes and a retry is safe.
         rm -f -- "$file.pending" "$file.pid" "$script"
         die "cel agent start: Rex did not say whether $product's session is there${_REX_PO_WHY:+ - $_REX_PO_WHY}; refusing to open a second one for $name. Nothing was opened - retry once Rex answers (rex ls)" ;;
      3) die "cel agent start: $name opened in $product's Rex session, but its record could not be written; inspect rex ls before retrying ($name)" ;;
      *) die "cel agent start: Rex launch was not acknowledged; inspect rex ls before retrying ($name)" ;;
    esac
    session="$_REX_PO_SESSION"; window="$_REX_PO_WINDOW"; block="$_REX_PO_BLOCK"; host="$_REX_PO_LABEL"
  elif [ "$place" = 0 ]; then
    # No product (core, a direct agent): a window in its own session, as before.
    host="$ph"
    resp="$(_rex_cli window new -s "$ps" "$label" --cwd "$cwd" --shell=none --keep-open --focus=false --json -- ${_REX_SCOPE[@]+"${_REX_SCOPE[@]}"} /bin/bash "$script")" \
      || { _rex_unreplace "$old" "$file"; die "cel agent start: Rex launch was not acknowledged; inspect rex window ls -s $ps before retrying ($name)$still"; }
    window="$(jq -er '.window_id | select(type == "string" and length > 0)' <<<"$resp")" \
      || { _rex_unreplace "$old" "$file"; die "Rex returned no window identity$still"; }
    block="$(jq -er '.block_ids[0] | select(type == "string" and length > 0)' <<<"$resp")" \
      || { _rex_unreplace "$old" "$file"; die "Rex returned no terminal identity$still"; }
    session="$ps"; inplace=1
  else
    host=""
    # A new session takes nothing of the old one: the replaced agent stops first.
    if [ -n "$old" ]; then
      if ! _rex_stop_receipt "$old"; then
        _rex_unreplace "$old" "$file"; rm -f -- "$file.pending" "$script"
        die "cel agent start: could not stop Rex terminal $replace"
      fi
      old=""
    fi
    if ! resp="$(_rex_cli new "$name" --cwd "$cwd" --window "$label" --shell=none --keep-open --json -- ${_REX_SCOPE[@]+"${_REX_SCOPE[@]}"} /bin/bash "$script")"; then
      # A timeout can have created a session: keep the script and pid receipt,
      # and refuse a blind retry; do not destroy an unobserved session.
      die "cel agent start: Rex launch was not acknowledged; inspect rex ls before retrying ($name)"
    fi
    session="$(jq -er '.session_id' <<<"$resp")" || die 'Rex returned no session identity'
    block="$(jq -er '.initial_windows[0].block_ids[0]' <<<"$resp")" || die 'Rex returned no terminal identity'
    window="$(jq -r '.initial_windows[0].window_id // "" | strings' <<<"$resp")"
  fi
  local i why="" reap=""
  [ "$inplace" = 0 ] || reap=block
  for ((i=0;i<50;i++)); do [ -s "$file.pid" ] && break; sleep 0.1; done
  pid="$(cat "$file.pid" 2>/dev/null)"
  if ! [[ "$pid" =~ ^[0-9]+$ ]]; then why='opened but has not started its runtime'; pid=""
  elif ! start="$(_rex_pid_start "$pid")"; then why='exited during startup'
  fi
  if [ -n "$why" ]; then
    # A LAUNCH THAT NEVER STARTED ITS RUNTIME CLOSES ITS TERMINAL. Its script
    # starts the runtime only once this launch publishes the receipt, which it
    # now never will, so whatever runs there is the script alone; once Rex
    # reports it finished (it gives up within 10s) the terminal closes, and
    # only then is a retry admitted. A terminal that cannot be proven and
    # closed keeps the pending markers: a blind retry stays refused. One that
    # came back in place closes alone: never the session it shares.
    if _rex_launch_abandon "$name" "$session" "$window" "$block" "$host" "$pid" "" "$reap"; then
      rm -f -- "$file.pid" "$file.pending" "$script"
      _rex_unreplace "$old" "$file"; exec {lock}>&-
      [ -z "$old" ] || die "cel agent start: Rex terminal $block in session $session $why ($name); it was closed$still"
      c_err "cel agent start: Rex session $session $why ($name); its terminal was closed"
      return 1
    fi
    _rex_unreplace "$old" "$file"; exec {lock}>&-
    [ -z "$old" ] || die "cel agent start: Rex terminal $block in session $session $why ($name) and could not be closed; inspect rex capture -s $session -b $block, close it, then remove $file.pending before retrying$still"
    c_err "cel agent start: Rex session $session $why ($name) and its terminal could not be closed; inspect rex capture -s $session -b $block, close it, then remove $file.pending before retrying"
    return 2
  fi
  if [ "$inplace" = 1 ] && [ -n "$_REX_PT_B" ]; then
    local orc=0
    _rex_close_old_block "$session" "$window" "$_REX_PT_B" "$old" || orc=$?
    if [ -n "$old" ] && [ "$orc" != 0 ]; then
      # Never two runtimes on one session: the new terminal goes - its script
      # alone runs there, still waiting for its receipt - and the old agent stays.
      local was="$still"
      [ "$orc" = 3 ] || was=" - its terminal $_REX_PT_B was closed but its runtime had not exited"
      if _rex_launch_abandon "$name" "$session" "$window" "$block" "" "$pid" "$start" block; then
        rm -f -- "$file.pid" "$file.pending"
        _rex_unreplace "$old" "$file"; exec {lock}>&-
        die "cel agent start: could not stop $name in $replace; its new terminal $block was closed$was"
      fi
      _rex_unreplace "$old" "$file"; exec {lock}>&-
      die "cel agent start: could not stop $name in $replace, and its new terminal $block could not be closed - close it (rex block close -s $session $block), then remove $file.pending before retrying$was"
    fi
    case "$orc" in
      0) [ -z "$old" ] || rm -f -- "$old"; old="" ;;
      3) c_warn "Rex: the old terminal $_REX_PT_B of $name in session $session was left open: $_REX_KEPT_WHY" ;;
      *) c_warn "Rex: the old terminal $_REX_PT_B of $name in session $session could not be closed - close it (rex block close -s $session $_REX_PT_B)" ;;
    esac
    # A PRODUCT AGENT'S WINDOW IS NAMED FOR IT, also when it comes back in place:
    # a window opened before windows were named for their agents (`<product> solo`)
    # takes the agent's name now. A refusal is said; the agent runs either way.
    if [ -n "$product" ]; then
      _rex_cli --autostart=false window rename "$window" "$name" -s "$session" >/dev/null 2>&1 \
        || c_warn "Rex: window $window of session $session was not named $name (rex window rename $window $name -s $session)"
    fi
  elif [ -n "$old" ]; then
    # Its old terminal was already gone from the session: so is its runtime's.
    if ! _rex_stop_receipt "$old"; then
      _rex_launch_abandon "$name" "$session" "$window" "$block" "" "$pid" "$start" block || true
      rm -f -- "$file.pid" "$file.pending"; _rex_unreplace "$old" "$file"; exec {lock}>&-
      die "cel agent start: could not stop Rex terminal $replace"
    fi
    old=""
  fi
  local tmp; tmp="$(mktemp "$d/.record.XXXXXX")"; chmod 600 "$tmp"
  jq -n --arg name "$name" --arg rt "$rt" --arg cwd "$cwd" --arg session "$session" --arg block "$block" \
    --argjson pid "$pid" --arg start "$start" --arg role "${env_role:-${role:-core}}" --arg workspace "${wsdir:-$cwd}" \
    --arg gateway_model "${_REX_GATEWAY_MODEL:-}" --argjson carry "$carry" \
    --arg repo "${repo:-}" --arg pr "${pr:-}" --arg native "$native" --argjson relaunch "${_REX_RELAUNCH:-null}" \
    --arg window "$window" --arg host "$host" --arg product "$product" --arg team "${_REX_TEAM:-}" --arg sandbox "$sandbox" --arg reap "$reap" --arg inbox "${_REX_INBOX:-}" \
    '{name:$name,agent:$rt,cwd:$cwd,role:$role,workspace:$workspace,repo:$repo,pr:$pr,pane_id:("rex/"+$session+"/"+$block),backend:"rex",rex_session:$session,rex_block:$block,pid:$pid,pid_start:$start,agent_status:(if $sandbox != "" then "unknown" else "working" end)}
      | if $host != "" then .rex_scope="window" | .rex_host=$host else .rex_scope="session" end
      | if $product != "" then .product=$product else . end
      | if $window != "" then .rex_window=$window else . end
      | if $reap != "" then .rex_reap=$reap else . end
      | if $team != "" then .team=$team else . end
      | if $sandbox != "" then .sandbox=$sandbox else . end
      | if $inbox != "" then .inbox=$inbox else . end
      | if $native != "" then .agent_session={value:$native} else . end
      | if $gateway_model != "" then .gateway_model=$gateway_model else . end
      | if $relaunch != null then .relaunch=$relaunch else . end
      | . + $carry' > "$tmp"
  mv "$tmp" "$file"; rm -f "$file.pid" "$file.pending"
  exec {lock}>&-
  _REX_PANE="rex/$session/$block"
  if [ "$inplace" = 0 ] && [ -n "$product" ]; then
    printf 'Rex window: %s in the %s product session %s\nTerminal: %s\n' "$name" "$product" "$session" "$block"
  elif [ -n "$host" ]; then
    printf 'Rex window: %s in Rex session %s\nTerminal: %s\n' "$window" "$session" "$block"
  else
    printf 'Rex session: %s\nTerminal: %s\n' "$session" "$block"
  fi
  [ "$inplace" = 0 ] || printf 'In place: back in window %s of its Rex session, which keeps its id, label and other windows\n' "$window"
}
# The shape of a turn's error for the roster: the reason, since when (the streak's start), when it
# is tried next and whether the table tries it on its own. An unreadable table says unknown, never idle.
_rex_error_view() { # <receipt row>
  local reason count name ts since back plan
  IFS=$'\x1f' read -r reason count name ts since back < <(jq -r '(.ts // 0) as $ts
    | [.agent_error // "unknown", .error_count // 1, .name // "", $ts, .error_since // $ts,
       (if (.error_until // 0) > $ts then .error_until else "" end)] | map(tostring) | join("\u001f")' <<<"$1")
  plan="$(python3 "$CEL_ROOT/tools/hooks/turn_errors.py" plan "$ts" "$count" "$name" "$back" "$reason" 2>/dev/null)" \
    || plan='{"next": 0, "kind": "unknown"}'
  jq -c --arg m "$reason" --argjson since "$since" '{message: $m, since: $since, next, kind}' <<<"$plan"
}
# The error a turn left, for the receipt of the restart that replaces it: a session that starts again keeps it, and
# its try comes (the watcher reads it there). A restart is a word that the agent should go on, so the try is due now,
# but for the agent's own spread, not at the end of the old pause. {} when there is none, or when the launch's
# arguments do not name the session it happened in: a new conversation has no cut turn.
_rex_error_carry() { # <set-aside receipt> <the launch's arguments...>
  local f="$1" a native; shift
  native="$(jq -r 'if .agent_status == "error" then .agent_session.value // "" else "" end' "$f" 2>/dev/null)" || native=""
  if [ -n "$native" ]; then
    for a in "$@"; do
      if [ "$a" = "$native" ] || [ "${a#*=}" = "$native" ]; then
        jq -c --argjson now "$(date +%s)" '{agent_status, agent_session, agent_error, error_since, error_count, error_model, ts, error_until: $now}
          | with_entries(select(.value != null))' "$f" && return 0
      fi
    done
  fi
  printf '{}'
}
# The receipt a restart set aside goes back while its agent was not stopped.
_rex_unreplace() { # <set-aside receipt|""> <receipt>
  [ -z "$1" ] || [ ! -f "$1" ] || mv -f -- "$1" "$2"
}

rex_agent_stop() { # pane id, stop only an exact owned terminal
  local pane="$1" f
  for f in "$(_rex_state)"/*.json; do
    [ -f "$f" ] || continue
    [ "$(jq -r .pane_id "$f")" = "$pane" ] || continue
    _rex_stop_receipt "$f"; return
  done
  return 1
}
_rex_stop_receipt() { # <receipt>
  local f="$1" session block window i
  # The receipt follows its block and its runtime first (b158): a runtime whose pid
  # went stale is still stopped, not cleared as a repurposed terminal.
  _rex_reconcile_receipt "$f" || true
  # A retained terminal may have been repurposed after its runtime exited.
  # Without the original PID identity, clear bookkeeping only.
  if ! _rex_live "$f"; then rm -f "$f" "$(_rex_subagent_overlay "$f")"; return 0; fi
  IFS=$'\t' read -r session block window < <(jq -r '[.rex_session, .rex_block, (.rex_window // "")] | @tsv' "$f")
  # Only this terminal closes, scoped to its recorded window when there is
  # one: never the session, which may hold a product's whole team or tabs
  # the owner added; an empty session shell is left intact too. (A window
  # whose last block closes goes with it.)
  _rex_cli block close -s "$session" ${window:+-w "$window"} "$block" || return 1
  for ((i=0;i<50;i++)); do _rex_live "$f" || { rm -f "$f" "$(_rex_subagent_overlay "$f")"; _rex_product_settle "$session"; return 0; }; sleep 0.1; done
  return 1
}
# A RELAUNCH IS UP ONCE ITS RUNTIME HAS CLEARED ITS OWN ADMISSION, not when
# Rex has opened a terminal for it. The private script starts the runtime only
# after its receipt is published, so every refusal comes after _rex_launch
# returns: an OpenCode launcher refuses after starting its private server
# (server_exited, guard_inactive, models_not_admitted ...) within its own
# deadlines (15s to readiness, 45s for the guard's location boot, 15s each to
# the session check and to model admission). So it is waited for -
# its TUI started, or the runtime gone. Other runtimes have no admission to
# wait for: alive after a second is up. A runtime gone takes its terminal with
# it (_rex_launch_reap): --keep-open would otherwise leave a dead session.
# 0 up, or still admitting when the wait ran out (never killed on a guess);
# 1 exited, its terminal closed; 2 exited, its terminal could not be closed.
rex_launch_settle() { # <name> <runtime>
  local f pid i polls=10 lock rc=0
  f="$(_rex_file "$1")"
  [ "$2" != opencode ] || polls="${CEL_REX_ADMIT_POLLS:-1000}"
  for ((i = 0; i < polls; i++)); do
    _rex_live "$f" || break
    # The receipt's own pid each time: a relaunch mid-wait replaces it.
    pid="$(jq -r .pid "$f" 2>/dev/null)" || return 2
    [ "$2" != opencode ] || ! opencode_launch_admitted "$pid" || return 0
    sleep 0.1
  done
  if _rex_live "$f"; then
    [ "$2" != opencode ] || c_warn "$1 is still running but its launcher has not admitted a TUI yet - look at it before relying on it"
    return 0
  fi
  exec {lock}>"$f.lock" || return 2
  if flock -n "$lock"; then _rex_launch_reap "$f" || rc=2; else rc=2; fi
  exec {lock}>&-
  [ "$rc" = 0 ] && return 1
  return 2
}

# CLOSE A DEAD LAUNCH'S OWN TERMINAL - the session it opened, or its window in
# a host's - once Rex reports its program finished and nothing else in it
# (_rex_close_owned's proofs), retried while Rex catches up with the exit. A
# launch that came back in a session it shares (rex_reap "block") closes its
# own block alone, never that session (_rex_close_launch_block). The
# OpenCode launcher's one refusal line (fixed vocabulary, never native or
# config text) is repeated first: the terminal that showed it is going.
# The whole of it is bounded: each poll's 0.1s wait and as long again for Rex
# to answer, every Rex call within that deadline (_rex_cli).
_rex_launch_reap() { # <receipt> [polls]; the caller holds its lock. 0 closed
  local f="$1" polls="${2:-20}" s b reap i rc=3 _REX_DEADLINE_MS
  _REX_DEADLINE_MS=$(( $(_rex_now_ms) + polls * 200 ))
  IFS=$'\t' read -r s b reap < <(jq -r '[.rex_session, .rex_block, (.rex_reap // "")] | @tsv' "$f")
  { _rex_cli --autostart=false capture -s "$s" -b "$b" 2>/dev/null \
      | grep -o 'OpenCode guarded private launch refused (reason=[A-Za-z0-9_]*)' | tail -n 1 >&2; } || true
  for ((i = 0; i < polls && rc == 3; i++)); do
    rc=0
    if [ "$reap" = block ]; then _rex_close_launch_block "$f" || rc=$?; else _rex_close_owned "$f" || rc=$?; fi
    [ "$rc" != 3 ] || [ "$(_rex_now_ms)" -lt "$_REX_DEADLINE_MS" ] || break
    [ "$rc" != 3 ] || sleep 0.1
  done
  [ "$rc" = 0 ]
}

# The terminal of a launch that wrote no receipt, closed through the same
# proofs as a dead receipt's: a private stand-in receipt with no live
# generation (its pid, if any, never matches the start time "abandoned"),
# never seen by the roster (no .json name). Waits out the script's own 10s.
# With <start>, the script's own live generation instead: Rex reporting that
# script as the terminal's child proves nothing else runs there, so it closes
# at once. <reap>: the receipt's rex_reap.
_rex_launch_abandon() { # name session window block host [pid] [start] [reap]; the caller holds the launch lock
  local f rc=0
  f="$(mktemp "$(_rex_state)/.abandon.XXXXXX")" || return 1
  chmod 600 "$f"
  jq -n --arg name "$1" --arg session "$2" --arg window "$3" --arg block "$4" --arg host "$5" \
    --argjson pid "${6:-${BASHPID:-$$}}" --arg start "${7:-abandoned}" --arg reap "${8:-}" \
    '{name:$name,pid:$pid,pid_start:$start,rex_session:$session,rex_block:$block,pane_id:("rex/"+$session+"/"+$block)}
      | if $host != "" then .rex_scope="window" | .rex_host=$host else .rex_scope="session" end
      | if $window != "" then .rex_window=$window else . end
      | if $reap != "" then .rex_reap=$reap else . end' > "$f" || { rm -f -- "$f"; return 1; }
  _rex_launch_reap "$f" "${CEL_REX_ABANDON_POLLS:-150}" || rc=1
  rm -f -- "$f"
  return "$rc"
}

# CLOSE ONE AGENT'S OWN CONTAINER - the window a reviewer or team member opened
# in its product agent's session, or the session an agent opened for itself -
# and nothing else. The caller proves WHO the agent is (role, team,
# workspace); this proves WHAT closes, first and again just before the close:
#   - the receipt's window (rex_scope window) or session holds exactly one
#     terminal, the receipt's block - a block or window anyone added makes it
#     not only this agent's, and it is protected;
#   - in that terminal Rex reports the receipt's exact live runtime as the
#     child, or - its runtime having exited (dead PID generation) - reports a
#     finished program and nothing running, so closing ends no program.
# Then the container closes, the runtime is seen gone, the container is seen
# absent from Rex, and only then the receipt goes. Never the host session.
# 0 closed; 3 protected, nothing closed; 1 closed but not seen through.
rex_agent_close() { # <receipt>
  local f="$1" lock rc=0
  [ -f "$f" ] && [ ! -L "$f" ] && _rex_receipt_valid "$f" || return 3
  jq -e "(.rex_session | type == \"string\" and length > 0) and (.rex_block | type == \"string\" and length > 0)
    and .pane_id == (\"rex/\" + .rex_session + \"/\" + .rex_block) and $_REX_SCOPE_JQ" "$f" >/dev/null 2>&1 || return 3
  exec {lock}>"$f.lock" || return 1
  flock -n "$lock" || { exec {lock}>&-; return 3; }
  _rex_close_owned "$f" || rc=$?
  exec {lock}>&-
  return "$rc"
}
_rex_container_proven() { # <receipt> <live 0|1>
  local f="$1" live="$2" scope s w b pid j info
  IFS=$'\t' read -r scope s w b pid < <(jq -r '[(.rex_scope // "session"), .rex_session, (.rex_window // "-"), .rex_block, (.pid | tostring)] | @tsv' "$f")
  if [ "$scope" = window ]; then
    j="$(_rex_cli --autostart=false window inspect "$w" -s "$s" --json 2>/dev/null)" || return 1
    jq -e --arg s "$s" --arg w "$w" --arg b "$b" '.session_id == $s and .window_id == $w
      and (.layers | length) == 1 and [.layers[].blocks[]?.block_id] == [$b]' <<<"$j" >/dev/null 2>&1 || return 1
  else
    j="$(_rex_cli --autostart=false session inspect "$s" --json 2>/dev/null)" || return 1
    jq -e --arg s "$s" --arg w "$w" --arg b "$b" '.session_id == $s and (.windows | length) == 1
      and ($w == "-" or .windows[0].window_id == $w) and (.windows[0].layers | length) == 1
      and [.windows[0].layers[].blocks[]?.block_id] == [$b]' <<<"$j" >/dev/null 2>&1 || return 1
    w="-"
  fi
  # Scoped to the window too: Rex answers only for a block that is in it.
  if [ "$w" != - ]; then
    info="$(_rex_cli --autostart=false block call process '{}' -s "$s" -w "$w" -b "$b" 2>/dev/null)" || return 1
  else
    info="$(_rex_cli --autostart=false block call process '{}' -s "$s" -b "$b" 2>/dev/null)" || return 1
  fi
  if [ "$live" = 1 ]; then
    jq -e --argjson p "$pid" '(.error // null) == null and .child.pid == $p' <<<"$info" >/dev/null 2>&1
  else
    jq -e "$_REX_FINISHED_JQ" <<<"$info" >/dev/null 2>&1
  fi
}
# 0 only when Rex answered with a list, and the receipt's window (or session) is not in
# it; anything else - no answer, an answer that is no list - is not proof it is gone.
_rex_container_absent() { # <receipt>
  local scope s w j
  IFS=$'\t' read -r scope s w < <(jq -r '[(.rex_scope // "session"), (.rex_session // ""), (.rex_window // "-")] | @tsv' "$1")
  [ -n "$s" ] || return 1
  ! _rex_session_unlisted "$s" || return 0
  [ "$scope" = window ] && [ "$w" != - ] || return 1
  j="$(_rex_cli --autostart=false window ls -s "$s" --json 2>/dev/null)" || return 1
  jq -e --arg w "$w" '(.windows | type == "array") and ([.windows[] | .window_id] | index($w) == null)' <<<"$j" >/dev/null 2>&1
}
_rex_container_present() { # <receipt> -> 0 present, 1 absent, 2 unknown
  local f="$1" scope s w j
  IFS=$'\t' read -r scope s w < <(jq -r '[(.rex_scope // "session"), .rex_session, (.rex_window // "-")] | @tsv' "$f")
  j="$(_rex_cli --autostart=false ls --json 2>/dev/null)" || return 2
  jq -e --arg s "$s" '[(.sessions? // .)[]? | .session_id] | index($s) != null' <<<"$j" >/dev/null 2>&1 || return 1
  [ "$scope" = window ] || return 0
  j="$(_rex_cli --autostart=false window ls -s "$s" --json 2>/dev/null)" || return 2
  jq -e --arg w "$w" '[.windows[]? | .window_id] | index($w) != null' <<<"$j" >/dev/null 2>&1
}
_rex_close_owned() { # <receipt>; rex_agent_close holds its lock
  local f="$1" live=0 scope s w i prc=0
  _rex_follow_runtime "$f" || true
  ! _rex_live "$f" || live=1
  _rex_container_proven "$f" "$live" || return 3
  IFS=$'\t' read -r scope s w < <(jq -r '[(.rex_scope // "session"), .rex_session, (.rex_window // "-")] | @tsv' "$f")
  # Again, just before the irreversible step.
  if [ "$live" = 1 ]; then _rex_live "$f" || live=0; fi
  _rex_container_proven "$f" "$live" || return 3
  if [ "$scope" = window ]; then
    _rex_cli --autostart=false window close -s "$s" "$w" >/dev/null 2>&1 || return 1
  else
    _rex_cli --autostart=false kill "$s" >/dev/null 2>&1 || return 1
  fi
  if [ "$live" = 1 ]; then
    for ((i = 0; i < 50; i++)); do _rex_live "$f" || break; sleep 0.1; done
    ! _rex_live "$f" || return 1
  fi
  _rex_container_present "$f" || prc=$?
  [ "$prc" = 1 ] || return 1
  rm -f -- "$f"
  rm -f -- "$(_rex_subagent_overlay "$f")"
  _rex_product_settle "$s"
}
# A LAUNCH THAT CAME BACK IN A SESSION IT SHARES (rex_reap "block") closes
# its own block and nothing else: never the session, which holds other
# windows, nor a window's other blocks. Proven first and again just before the
# close - in its recorded window Rex reports the receipt's live runtime as the
# child, or a finished program and nothing running - then the runtime is seen
# gone and the block absent, and only then the receipt goes. A window whose
# last block closes goes with it. 0 closed; 3 not proven; 1 not seen through.
_rex_close_launch_block() { # <receipt>; its caller holds the launch lock
  local f="$1" live=0 s b w pid p="" rc=0 i prc=0
  _rex_follow_runtime "$f" || true
  IFS=$'\t' read -r s b pid w < <(jq -r '[.rex_session, .rex_block, (.pid | tostring), (.rex_window // "")] | @tsv' "$f")
  [ -n "$w" ] || return 3
  if _rex_live "$f"; then live=1; p="$pid"; fi
  _rex_block_runs "$s" "$w" "$b" "$p" || rc=$?
  [ "$rc" = "$((1 - live))" ] || return 3
  if [ "$live" = 1 ] && ! _rex_live "$f"; then live=0; p=""; fi
  rc=0; _rex_block_runs "$s" "$w" "$b" "$p" || rc=$?
  [ "$rc" = "$((1 - live))" ] || return 3
  _rex_cli --autostart=false block close -s "$s" -w "$w" "$b" >/dev/null 2>&1 || return 1
  if [ "$live" = 1 ]; then
    for ((i = 0; i < 50; i++)); do _rex_live "$f" || break; sleep 0.1; done
    ! _rex_live "$f" || return 1
  fi
  _rex_block_present "$s" "$b" || prc=$?
  [ "$prc" = 1 ] || return 1
  rm -f -- "$f"
  _rex_product_settle "$s"
}

# Prove the reporting process descends from this exact launch. An environment
# label or a caller-supplied PID alone does not establish runtime provenance.
rex_reporter_pid() { # -> managed runtime PID, only for its own descendants
  local f="${CEL_REX_RECORD:-}" target p="${BASHPID:-$$}" depth=0 k v
  [ -n "$f" ] && [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f" || return 1
  target="$(jq -r .pid "$f")"
  while [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -gt 1 ] && [ "$depth" -lt 64 ]; do
    if [ "$p" = "$target" ]; then printf '%s' "$target"; return 0; fi
    v=""
    while read -r k v; do [ "$k" != PPid: ] || break; done < "/proc/$p/status" 2>/dev/null
    p="$v"; depth=$((depth+1))
  done
  return 1
}

# A reason as the receipt keeps it: one line, control characters out, cut to the
# fixed length (tools/hooks/turn_errors.py clean). Prints nothing when none is left.
_rex_reason_clean() { # raw reason
  local out
  out="$(python3 "$CEL_ROOT/tools/hooks/turn_errors.py" clean "$1" 2>/dev/null)" \
    || out="$(printf '%s' "$1" | tr '[:cntrl:]' ' ' | tr -s ' ' | cut -c1-300)"
  printf '%s' "$out" | sed 's/^ *//; s/ *$//'
}

# Runtime hooks report native session identity and turn state. Validate the
# reporting PID against the launch receipt; no caller can mark another live
# session idle by guessing its name. A state may carry a number (the nanosecond
# its hook began): the receipt takes each number once and none older than the one
# it has, so a state written twice counts once and a late one changes nothing.
rex_session_note() { # pid state [native session file/id] [error: reason, seconds until the account is back, model, count of error turns] [the state's number]
  local pid="$1" state="$2" native="${3:-}" reason="${4:-}" back="${5:-}" model="${6:-}" count="${7:-}" seq="${8:-}" f="${CEL_REX_RECORD:-}" tmp reporter lock now
  [ -n "$f" ] && [ -f "$f" ] || return 0
  reporter="$(rex_reporter_pid)" || return 1
  [ "$reporter" = "$pid" ] || return 1
  # A subagent's turns are not the agent's: neither its transcript nor its
  # idle/working edges are recorded.
  ! native_session_is_subagent "$native" || return 0
  exec {lock}>"$f.note.lock" || return 1
  flock "$lock" || { exec {lock}>&-; return 1; }
  [ "$(jq -r .pid "$f")" = "$pid" ] && _rex_live "$f" || { exec {lock}>&-; return 1; }
  case "$state" in idle|working|blocked|error) ;; *) exec {lock}>&-; return 1 ;; esac
  [[ "$seq" =~ ^[0-9]*$ ]] || { exec {lock}>&-; return 1; }
  if [ -n "$seq" ] && [ "$(jq -r '.note_seq // "0"' "$f")" -ge "$seq" ]; then exec {lock}>&-; return 0; fi
  # An error turn says what went wrong, in one line, and it must say it.
  if [ "$state" = error ]; then
    reason="$(_rex_reason_clean "$reason")"
    [ -n "$reason" ] || { exec {lock}>&-; return 1; }
  fi
  now="$(date +%s)"
  tmp="$(mktemp "$(_rex_state)/.note.XXXXXX")" || { exec {lock}>&-; return 1; }
  chmod 600 "$tmp"
  local rc=0
  jq --arg s "$state" --arg n "$native" --arg r "$reason" --arg back "$back" --arg m "$model" --arg c "$count" --arg q "$seq" --argjson now "$now" '
    (.error_count // 0) as $prior
    | if $s == "error" then
        .agent_status = "error" | .agent_error = $r | .ts = $now
        | .error_since = (.error_since // $now)
        | .error_count = (if $c != "" then ($c | tonumber) else $prior + 1 end)
        | (if $back == "" then del(.error_until) else .error_until = ($now + ($back | tonumber)) end)
        | (if $m == "" then del(.error_model) else .error_model = $m end)
      elif $s == "idle" then
        .agent_status = "idle" | .ts = $now
        | del(.agent_error, .error_since, .error_count, .error_until, .error_model)
      else
        .agent_status = $s | .ts = $now
        | del(.agent_error, .error_until, .error_model)
      end
    | if $q != "" then .note_seq = $q else . end
    | if $n != "" then .agent_session = {value: $n} else . end' "$f" > "$tmp" && mv "$tmp" "$f" || rc=$?
  rm -f "$tmp"
  exec {lock}>&-
  return "$rc"
}

# ── Rex server generations ───────────────────────────────────────────────────
# A Rex server restart - a package upgrade, `rex server stop`, a crash - ends
# every program in its sessions: every managed runtime dies at once and its
# receipt goes dead, so the roster simply stops listing it. Nothing else would
# notice. Every steward tick records which server instance answers and which
# managed runtimes are live under it (rex_generation_tick). When the instance
# changes, the runtimes that were live under the old one and whose receipts
# are still that same launch - not stopped or retired (both remove the
# receipt), not relaunched since (a new PID) - died with that server, and each
# is resumed ONCE through the `cel agent start` line its own launch recorded: the
# canonical door, with all its refusals, into its saved session, with its
# explicit profile/model/thinking (a lane keeps its remembered choices). The
# new generation is committed BEFORE any resume, so a later tick never
# resumes it again. The one exception is in the restore itself: a resume that
# ran out of TIME - an OpenCode launcher refusing on one of its own timeouts
# (_rex_resume_transient), as a cold box after an upgrade makes it - is run
# once more, after CEL_REX_RESUME_RETRY_SECS (60s, past the 60s session claim
# a failed launch can leave), and only if nothing of that agent is live by
# then. A refusal (guard, auth, a veto, a duplicate) is reported, never retried.
#
# The server that answers after a restart is not the one that went away: a
# client-autostarted server runs with --exit-empty and without the tailnet,
# and it restores every saved session with its windows and terminals under
# the same ids, each terminal running a fresh login shell. So the restore
# (_rex_restore) makes sure a server answers (starting a persistent one when
# none does), turns tailnet serving back on if the old server had it, and
# only then resumes - each agent beside its old terminal, whose shell its
# relaunch closes; the shells left in the old terminals of the agents it did
# not bring back are closed after (_rex_close_restored_shells). A terminal
# no receipt names, or one running anything, is never closed.
#
# Rows: <outcome>\t<name>\t<workspace>\t<detail>, outcome one of
#   resumed        running again; detail is the session it resumed
#   relaunched     a reviewer of a still-open PR, started fresh and briefed
#                  (_rex_restore_reviewers); detail says which PR and head
#   failed         its relaunch ran and did not leave a live runtime (and, when
#                  it was retried, says so); for a reviewer, its fresh launch
#                  or its resume brief failed
#   held           not resumed: no recorded relaunch line (older receipts,
#                  team members), no saved session, a session record that
#                  disagrees with its receipt, no server; a reviewer that
#                  could not be reconciled or whose PR could not be read
#   skipped        stopped, retired, relaunched or still running; a reviewer
#                  whose PR is merged or closed
#   server         a fact about the server (version/API revision, closed shells,
#                  tailnet restored, a server started)
#   server-failed  a server problem a person must fix (tailnet not restored)
_rex_generation_file() { printf '%s/server-generation' "$(_rex_state)"; }

_rex_server_status() { # -> the running server's status JSON; never starts one
  local s
  s="$(_rex_cli --autostart=false server status --json 2>/dev/null)" || return 1
  jq -ce 'select(type == "object" and (.instance_id | type) == "string" and (.instance_id | length) > 0)' <<<"$s" 2>/dev/null
}
_rex_server_status_text() { # -> the running server's `rex server status` text; never starts one
  _rex_cli --autostart=false server status 2>/dev/null
}
_rex_server_instance() {
  local s; s="$(_rex_server_status)" || return 1
  jq -r .instance_id <<<"$s"
}
_rex_tailscale_of() { jq -r '.tailscale.state // "off"' <<<"$1"; } # <status-json>

_rex_live_generation() { # -> [{name,pid,pid_start}] of live launches; rc 1 when unreadable
  local f valid pid start rows=""
  while IFS=$'\x1f' read -r f valid pid start _; do
    [ "$valid" = 1 ] || return 1
    _rex_live_is "$pid" "$start" || continue
    f="${f##*/}"; rows+="${f%.json}"$'\x1f'"$pid"$'\x1f'"$start"$'\n'
  done < <(_rex_receipt_lines)
  printf '%s' "$rows" | jq -Rnc '[inputs | split("\u001f") | {name: .[0], pid: (.[1] | tonumber), pid_start: .[2]}]'
}

# What a later restore needs of this server: who it is, what it ran, whether
# it served the tailnet, and the launches live under it.
_rex_generation_commit() { # <status-json> <live-json>
  local tmp
  tmp="$(mktemp "$(_rex_state)/.generation.XXXXXX")" || return 1
  if jq -n --argjson s "$1" --arg at "$(date -u +%FT%TZ)" --argjson live "$2" \
       '{instance: $s.instance_id, rex_version: ($s.rex_version // ""), api_revision: ($s.api_revision // null),
         tailscale: ($s.tailscale.state // "off"), exit_empty: ($s.exit_empty // null), observed_at: $at, live: $live}' \
       > "$tmp" && mv -f "$tmp" "$(_rex_generation_file)"; then
    return 0
  fi
  rm -f "$tmp"; return 1
}

# One owner of a generation change at a time: the safety net and a managed
# upgrade both hold this for their whole run, and every child closes it.
_rex_generation_lock() {
  exec {_REX_GEN_FD}>>"$(_rex_generation_file).lock" || return 1
  flock -n "$_REX_GEN_FD" && return 0
  exec {_REX_GEN_FD}>&-; _REX_GEN_FD=""; return 1
}
_rex_generation_unlock() {
  [ -z "${_REX_GEN_FD:-}" ] || exec {_REX_GEN_FD}>&-
  _REX_GEN_FD=""
}

_rex_one_line() { tr '\t\n' '  ' | sed 's/  */ /g; s/^ //; s/ $//' | cut -c1-300; }

# A SANDBOXED LANE'S RECORDED LINE NEVER RESUMES ITS SANDBOX WHEN THAT IS NOT
# SAFE: `cel agent start --sandbox` resumes a stopped sandbox, and only mail to
# the agent, or a person's attach, may. The sandbox's state is read from `cel
# sandbox status`, BOUNDED by CEL_REX_SANDBOX_STATUS_SECS (5): a provider that
# does not answer is "cannot tell", never "running". FAILS CLOSED: prints
# nothing only when the sandbox is running or starting; otherwise the reason
# it is held - stopped, or its state could not be read (a timeout, a non-zero
# exit, a reply that is not a state, a provider answer that is not one). Used
# by every relaunch (_rex_resume_veto) and by the memory restart.
_rex_sandbox_hold() { # <receipt> -> nothing when it may go on; else why it is held
  local f="$1" sbx agent secs="${CEL_REX_SANDBOX_STATUS_SECS:-5}" out rc=0 st pst why
  sbx="$(jq -r '.sandbox // ""' "$f")"
  [ -n "$sbx" ] || return 0
  agent="$(basename "$f" .json)"
  out="$(timeout -k 1 "$secs" "$CEL_ROOT/bin/cel" sandbox status "$sbx" 2>/dev/null </dev/null)" || rc=$?
  if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
    why="cel sandbox status did not answer within ${secs}s"
  elif [ "$rc" != 0 ]; then
    why="cel sandbox status exited $rc"
  elif ! jq -e 'type == "object"' <<<"$out" >/dev/null 2>&1; then
    why="cel sandbox status printed no state"
  else
    IFS=$'\t' read -r st pst < <(jq -r '[(.state // ""), (.provider_state // "")] | @tsv' <<<"$out")
    # Gone for good first (a destroyed receipt can still carry a provider's
    # stopped): nothing to mail - a new sandbox is made, not this one resumed.
    case "$st" in
      destroyed|failed|lost)
        printf 'its sandbox %s is %s: a restore does not relaunch it - cel agent start ... --sandbox makes a new one' "$sbx" "$st"
        return 0 ;;
    esac
    if [ "$st" = stopped ] || [ "$pst" = stopped ]; then
      printf 'its sandbox %s is stopped: a restore or restart does not resume it - mail to %s, or cel sandbox attach %s, resumes it' \
        "$sbx" "$agent" "$sbx"
      return 0
    fi
    case "$pst" in
      running|starting) return 0 ;;
      unknown:*) why="its provider said: ${pst#unknown: }" ;;
      "") why="it has no provider state (its receipt says ${st:-nothing})" ;;
      *) why="its provider says $pst" ;;
    esac
  fi
  printf 'its sandbox %s'"'"'s state could not be read (%s): a restore or restart does not risk resuming it - mail to %s, or cel sandbox attach %s, resumes it' \
    "$sbx" "$why" "$agent" "$sbx"
}

# Why a dead launch cannot come back through its own recorded line; empty when it can.
_rex_resume_veto() { # <receipt>
  local f="$1" role repo pr ws cwd want have hold
  if ! jq -e '.relaunch | type == "array" and length > 1 and all(.[]; type == "string")' "$f" >/dev/null 2>&1; then
    role="$(jq -r '.role // ""' "$f")"
    case "$role" in
      reviewer)
        repo="$(jq -r '.repo // ""' "$f")"; pr="$(jq -r '.pr // "" | tostring' "$f")"
        ws="$(ws_name "$(jq -r '.workspace // ""' "$f")" 2>/dev/null || true)"
        printf 'reviewers never resume - if %s#%s is still open: cel agent start reviewer --repo %s --pr %s%s' \
          "$repo" "$pr" "$repo" "$pr" "${ws:+ --workspace $ws}" ;;
      # A member's only door is cel team add (a one-time token), which is
      # the lead's: it opens the member as a window in the lead's session again.
      member)
        printf 'team members never resume - its lead retires and adds it again: cel team retire %s %s, then cel team add %s ...' \
          "$(jq -r '.team // "<feature>"' "$f")" "$(jq -r '.name // ""' "$f")" "$(jq -r '.team // "<feature>"' "$f")" ;;
      *) printf 'its launch predates recorded relaunch lines - resume it by hand once (cel agent start ... --restart), which records one' ;;
    esac
    return 0
  fi
  # A sandboxed lane's line resumes its sandbox when it is stopped or cannot be
  # read, which a restore or a retry must not do: it waits for mail to the agent
  # or a person's attach (docs/sandboxes.md).
  hold="$(_rex_sandbox_hold "$f")"
  if [ -n "$hold" ]; then printf '%s' "$hold"; return 0; fi
  want="$(jq -r '.agent_session.value // ""' "$f")"
  if [ -z "$want" ]; then
    printf 'its runtime never reported a native session, so a relaunch would start a fresh conversation'
    return 0
  fi
  cwd="$(jq -r '.cwd // ""' "$f")"
  have="$(_run_sessions_last "$cwd")"
  [ "$have" = "$want" ] \
    || printf 'the saved session for %s is %s, not its receipt'"'"'s %s - refusing to resume into another conversation' \
      "$cwd" "${have:-nothing}" "$want"
}

# A relaunch line recorded before the P2 renames starts `run`; it is read as
# today's `cel agent start` (lib/renames.sh), so it is shown and run by its new
# name. A jq function for every reader of .relaunch.
REX_RELAUNCH_JQ='def relaunch_words: if .[0] == "run" then ["agent", "start"] + .[1:] else . end;'

# Runs the receipt's recorded `cel agent start` line, with [args] after it. REX_AUTOSTART=false: a server
# started from a steward tick would live in the tick's cgroup and die with it.
_rex_relaunch() { # <receipt> [args...]
  local -a argv=()
  mapfile -d '' -t argv < <(jq -j "$REX_RELAUNCH_JQ"' .relaunch | relaunch_words | .[] | ., "\u0000"' "$1")
  [ "${#argv[@]}" -gt 1 ] || return 1
  argv+=("${@:2}")
  (
    _rex_close_leases
    REX_AUTOSTART=false exec "$CEL_ROOT/bin/cel" "${argv[@]}"
  ) </dev/null
}

# A row when this launch is NOT to be relaunched; nothing when it is.
_rex_resume_check() { # <name> <pid> <pid-start>
  local name="$1" pid="$2" start="$3" f ws veto
  f="$(_rex_file "$name")"
  if [ ! -f "$f" ]; then
    printf 'skipped\t%s\t\tstopped or retired since (its receipt is gone)\n' "$name"; return 0
  fi
  if ! _rex_receipt_valid "$f"; then
    printf 'held\t%s\t\tits receipt is unreadable\n' "$name"; return 0
  fi
  ws="$(jq -r '.workspace // ""' "$f")"
  if [ "$(jq -r '.pid | tostring' "$f")" != "$pid" ] || [ "$(jq -r '.pid_start' "$f")" != "$start" ]; then
    printf 'skipped\t%s\t%s\trelaunched since\n' "$name" "$ws"; return 0
  fi
  if _rex_live "$f"; then
    printf 'skipped\t%s\t%s\tstill running\n' "$name" "$ws"; return 0
  fi
  if compgen -G "$(_rex_state)/retirements/$name-$pid-$start-*.json" >/dev/null; then
    printf 'skipped\t%s\t%s\tits retirement had begun\n' "$name" "$ws"; return 0
  fi
  veto="$(_rex_resume_veto "$f")"
  [ -z "$veto" ] || printf 'held\t%s\t%s\t%s\n' "$name" "$ws" "$(_rex_one_line <<<"$veto")"
}

# The OpenCode launcher's one refusal line (fixed vocabulary) in some output.
_rex_refusal_line() { grep -o 'OpenCode guarded private launch refused (reason=[A-Za-z0-9_]*)' <<<"$1" | tail -n 1; }

# A RESUME THAT RAN OUT OF TIME, not one that was refused: the OpenCode
# launcher gave up waiting on its own server (readiness, the guard's location
# boot, a request, model admission). A cold box after an upgrade, with every
# agent relaunching at once, does that; the same line a minute later works.
# Anything else - a guard, auth, scope or session refusal, a veto, a duplicate,
# an unacknowledged Rex launch - is not this.
_rex_resume_transient() { # <detail>
  local re='OpenCode guarded private launch refused \(reason=(server_not_ready|admission_timeout|guard_not_loaded|models_not_admitted|[a-z]+_request_timeout)\)'
  [[ "$1" =~ $re ]]
}

# <line-receipt>: whose recorded line to run (default the live receipt).
_rex_relaunch_one() { # <name> <old-pid> [line-receipt] -> resumed|failed row
  local name="$1" pid="$2" f src ws out refusal rc=0
  f="$(_rex_file "$name")"; src="${3:-$f}"; ws="$(jq -r '.workspace // ""' "$src")"
  out="$(_rex_relaunch "$src" 2>&1)" || rc=$?
  if [ "$rc" = 0 ] && [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f" \
     && [ "$(jq -r '.pid | tostring' "$f")" != "$pid" ]; then
    printf 'resumed\t%s\t%s\t%s\n' "$name" "$ws" "$(jq -r '.agent_session.value // ""' "$f" | _rex_one_line)"
  else
    refusal="$(_rex_refusal_line "$out")"
    out="$(printf '%s\n' "${refusal:-$out}" | grep -v '^[[:space:]]*$' | tail -n 1 | _rex_one_line)"
    printf 'failed\t%s\t%s\t%s\n' "$name" "$ws" "${out:-its relaunch left no live runtime (exit $rc)}"
  fi
}

# A runtime that starts and then dies is a failure, not a resume. An OpenCode
# launcher refuses AFTER `cel agent start` returns, so it is waited for until it
# admits its TUI or exits (rex_launch_settle, which closes a dead launch's
# terminal and repeats its refusal line, kept here as the detail).
_rex_resume_confirm() { # <rows> -> rows
  local row outcome name ws detail f out src checked=""
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\t' read -r outcome name ws detail <<<"$row"
    f="$(_rex_file "$name")"
    if [ "$outcome" = resumed ] && [ "$(jq -r '.agent // ""' "$f" 2>/dev/null)" = opencode ]; then
      src=0; out="$(rex_launch_settle "$name" opencode 2>&1 >/dev/null)" || src=$?
      if [ "$src" != 0 ]; then
        out="$(_rex_refusal_line "$out")"
        row="$(printf 'failed\t%s\t%s\t%s' "$name" "$ws" "${out:-its OpenCode launcher exited before admitting a TUI}")"
        [ "$src" = 1 ] || row+="; its Rex terminal $(jq -r '.pane_id // "?"' "$f" 2>/dev/null) could not be closed (close it before resuming it)"
      fi
    fi
    checked+="$row"$'\n'
  done <<<"$1"
  if grep -q '^resumed' <<<"$checked"; then sleep "${CEL_REX_RESUME_SETTLE_SECS:-15}"; fi
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\t' read -r outcome name ws detail <<<"$row"
    f="$(_rex_file "$name")"
    if [ "$outcome" = resumed ] && ! { [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f"; }; then
      row="$(printf 'failed\t%s\t%s\tit started, then exited within %ss' "$name" "$ws" "${CEL_REX_RESUME_SETTLE_SECS:-15}")"
    fi
    printf '%s\n' "$row"
  done <<<"$checked"
}

# THE ONE RETRY of a resume that ran out of time, through the same recorded
# line, read from the receipt as it was before the first attempt (closing a
# dead launch's terminal removes its receipt). Never a duplicate, never into
# another conversation: it is left alone when it is live again, when its
# receipt is no longer the failed attempt's (<after>: its pid then, or "-"
# for none - a relaunch or stop since), when its retirement has begun, or
# when its resume would now be vetoed (its saved session changed). The line's
# own duplicate and session-claim refusals still stand behind this.
_rex_resume_retry() { # <name> <receipt-before-first-attempt> <after> -> one row
  local name="$1" snap="$2" after="$3" f ws now="-" veto
  f="$(_rex_file "$name")"; ws="$(jq -r '.workspace // ""' "$snap")"
  if [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f"; then
    printf 'skipped\t%s\t%s\trunning again before its retry, so not relaunched\n' "$name" "$ws"; return 0
  fi
  [ ! -f "$f" ] || now="$(jq -r '.pid // "?" | tostring' "$f" 2>/dev/null || printf '?')"
  if [ "$now" != "$after" ]; then
    printf 'skipped\t%s\t%s\trelaunched or stopped since its failed attempt, so not retried\n' "$name" "$ws"; return 0
  fi
  if compgen -G "$(_rex_state)/retirements/$name-[0-9]*-*.json" >/dev/null; then
    printf 'skipped\t%s\t%s\tits retirement had begun before its retry\n' "$name" "$ws"; return 0
  fi
  veto="$(_rex_resume_veto "$snap")"
  if [ -n "$veto" ]; then
    printf 'held\t%s\t%s\tnot retried: %s\n' "$name" "$ws" "$(_rex_one_line <<<"$veto")"; return 0
  fi
  _rex_relaunch_one "$name" "$(jq -r '.pid | tostring' "$snap")" "$snap"
}

# THE RECORDED LINE WITH --restart, AND WHAT BECAME OF IT: the one restart the
# steward runs on an agent, live or dead. A live one over the memory limit
# (rex_memory_restart) names its terminal - `--pane`, the in-place Rex restart
# (_run_restart_in_place). A dead one (rex_death_restart) has no live terminal
# to replace, so no pane: the launch comes back into the agent's own Rex
# session by itself (_rex_prev_session), beside its dead terminal, which then
# closes. Either way `--restart` resumes the saved native session, and the
# line names the profile, model and thinking its owner chose. `fresh` (the
# memory ceiling's second restart, when the saved session alone was over the
# limit) adds `--fresh`: the same window, a new session. One row:
# restarted<TAB><native session> | refused<TAB><why> (the old runtime still
# runs, untouched) | failed<TAB><why> (nothing of it runs).
_rex_restart_recorded() { # <name> <old-pid> <old-pid-start> [pane] [fresh]
  local name="$1" pid="$2" start="$3" pane="${4:-}" fresh="${5:-}" f out rc=0 row
  f="$(_rex_file "$name")"
  out="$(_rex_relaunch "$f" --restart ${fresh:+--fresh} ${pane:+--pane "$pane"} 2>&1)" || rc=$?
  if [ "$rc" = 0 ] && [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f" \
     && [ "$(jq -r '.pid | tostring' "$f")" != "$pid" ]; then
    row="$(_rex_resume_confirm "$(jq -r --arg n "$name" '[ "resumed", $n, (.workspace // "-"), (.agent_session.value // "") ] | @tsv' "$f")")"
    case "$row" in
      resumed$'\t'*) printf 'restarted\t%s\n' "${row##*$'\t'}"; return 0 ;;
      *) printf 'failed\t%s\n' "${row##*$'\t'}"; return 0 ;;
    esac
  fi
  out="$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1 | _rex_one_line)"
  if [ "$(_rex_pid_start "$pid")" = "$start" ]; then
    printf 'refused\t%s\n' "${out:-its relaunch line refused (exit $rc)}"
  else
    printf 'failed\t%s\n' "${out:-its relaunch left no live runtime (exit $rc)}"
  fi
}

# THE MEMORY RESTART (the steward's mem_restart step, cel-steward
# src/steps/mem_restart.rs): a live agent restarted in place through its own
# recorded line with `--restart --pane <its terminal>` - the in-place Rex
# restart (_run_restart_in_place), back in its own session and window, into
# its saved native session (`--restart` resumes it; resuming frees what a long
# run grew). `cel agent start --restart` refuses a working agent itself.
# `fresh` starts a new session in the same window instead (`--restart
# --fresh`): the memory ceiling's restart when the saved session did not give
# the memory back; the steward then points the agent at its handoff. One
# row: restarted<TAB><native session> | refused<TAB><why> (its runtime still
# runs, untouched) | failed<TAB><why> (nothing of it runs) | gone<TAB><why>
# (stopped or retired since the steward looked: nothing was done).
rex_memory_restart() { # <name> [fresh]
  local name="$1" f pid start pane hold
  f="$(_rex_file "$name")"
  if ! { [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f"; }; then
    printf 'gone\tit was stopped since (no live receipt)\n'; return 0
  fi
  IFS=$'\t' read -r pid start pane < <(jq -r '[(.pid | tostring), .pid_start, (.pane_id // "")] | @tsv' "$f")
  # Without its terminal the restart cannot be in place: never a bare --pane.
  if [ -z "$pane" ]; then
    printf 'refused\tits receipt names no Rex terminal (pane_id), so it cannot be restarted in place\n'; return 0
  fi
  # A sandboxed lane's line would resume its sandbox were it stopped or unreadable: refused, nothing run.
  hold="$(_rex_sandbox_hold "$f")"
  if [ -n "$hold" ]; then printf 'refused\t%s\n' "$(_rex_one_line <<<"$hold")"; return 0; fi
  _rex_restart_recorded "$name" "$pid" "$start" "$pane" "${2:+fresh}"
}

# ── an agent that died ───────────────────────────────────────────────────────
# WHAT BECAME OF A LAUNCH THE STEWARD SAW ALIVE AND NO LONGER FINDS (its
# dead_agents step, cel-steward src/steps/dead.rs). On 8 Dec 2026 the kernel
# killed a product agent's runtime for memory; the roster stopped listing it
# and nothing else noticed for four hours and forty minutes.
# A STOP IS NOT A DEATH, AND A STOP RECORDS ITSELF. `cel ws down`, `cel agent
# stop` and a retirement remove the receipt (_rex_stop_receipt,
# _rex_close_owned) or leave a retirement record. A person who ends the
# runtime in its own terminal leaves that there: Rex reports the terminal's
# last exit as 0 (`/exit`) or 130 (Ctrl-C), or the terminal is closed, or it
# now runs something else. A launch in flight holds the receipt's lock. A
# runtime that died - killed for memory, a crash - leaves its receipt, its
# kept-open terminal and any other exit status. One row:
#   stopped<TAB><why>   not a death: nothing is said
#   gone<TAB><why>      its receipt is gone. Before a death was reported that
#                       is a stop; after, it says nothing new - a relaunch
#                       that dies starting up removes its receipt as well
#   owed<TAB><why>      it ended with its Rex server and its resume is owed:
#                       the Rex steps own that (rex_agents_down)
#   unknown<TAB><why>   it cannot be told now; asked again next tick
#   dead<TAB><how it ended><TAB><pid><TAB><pid-start><TAB><workspace dir>
#     <TAB><product><TAB><why it cannot be resumed automatically><TAB><line>
#     (`cel <line>` resumes it; `-` for a field with nothing in it; pid and
#     pid-start are the receipt's, which a relaunch since may have changed)
rex_death_check() { # <name> <pid> <pid-start>
  local name="$1" pid="$2" start="$3" f lock s b rc=0 info end how ws product veto line
  f="$(_rex_file "$name")"
  if [ ! -f "$f" ]; then
    printf 'gone\tits receipt is gone: it was stopped or retired\n'; return 0
  fi
  if ! _rex_receipt_valid "$f"; then printf 'unknown\tits Rex receipt is unreadable\n'; return 0; fi
  # A restart or a relaunch by hand, right now, is nobody's death.
  if exec {lock}>>"$f.lock"; then
    if ! flock -n "$lock"; then exec {lock}>&-; printf 'unknown\ta launch of it is in progress\n'; return 0; fi
    exec {lock}>&-
  fi
  # Relaunched since the steward last saw it: that launch is judged as itself.
  pid="$(jq -r '.pid | tostring' "$f")"; start="$(jq -r '.pid_start' "$f")"
  if _rex_admission_live "$f"; then printf 'unknown\tit is running again (pid %s)\n' "$(jq -r '.pid | tostring' "$f")"; return 0; fi
  if compgen -G "$(_rex_state)/retirements/$name-$pid-$start-*.json" >/dev/null; then
    printf 'stopped\tits retirement had begun\n'; return 0
  fi
  if [ -f "$(_rex_owed_dir)/$name.tsv" ] && [ -f "$(_rex_owed_dir)/$name.json" ]; then
    printf 'owed\tit ended with its Rex server and its resume is owed (cel agent owed)\n'; return 0
  fi
  IFS=$'\t' read -r s b < <(jq -r '[(.rex_session // "" | if . == "" then "-" else . end), (.rex_block // "" | if . == "" then "-" else . end)] | @tsv' "$f")
  _rex_block_present "$s" "$b" || rc=$?
  case "$rc" in
    0) ;;
    1) printf 'stopped\tits Rex terminal was closed\n'; return 0 ;;
    *) printf 'unknown\tRex did not say whether its terminal is still there\n'; return 0 ;;
  esac
  info="$(_rex_cli --autostart=false block call process '{}' -s "$s" -b "$b" 2>/dev/null)" \
    || { printf 'unknown\tRex did not say what its terminal last ran\n'; return 0; }
  end="$(jq -r 'if type != "object" or (.error // null) != null then ""
    elif (.child // null) != null or (.foreground // null) != null then "running"
    elif (.last_exit | type) != "object" then "?"
    elif (.last_exit.signal // null) != null then "signal \(.last_exit.signal)"
    elif (.last_exit.exit_code | type) == "number" then (.last_exit.exit_code | tostring)
    else "?" end' <<<"$info" 2>/dev/null)" || end=""
  case "$end" in
    '') printf 'unknown\tRex did not say what its terminal last ran\n'; return 0 ;;
    running) printf 'stopped\tits terminal now runs something else\n'; return 0 ;;
    0) printf 'stopped\tits runtime exited cleanly (exit status 0): it was closed from its own terminal\n'; return 0 ;;
    130) printf 'stopped\tits runtime was interrupted from its own terminal (exit status 130, Ctrl-C)\n'; return 0 ;;
    '?') how='its runtime is gone and its terminal reports no exit status' ;;
    signal\ *) how="its runtime was killed by ${end}" ;;
    *) how="its runtime ended with exit status $end"
       if [[ "$end" =~ ^[0-9]+$ ]] && [ "$end" -gt 128 ] && [ "$end" -lt 193 ]; then how+=" (killed by signal $((end - 128)))"; fi ;;
  esac
  ws="$(jq -r '.workspace // "" | if . == "" then "-" else . end' "$f")"
  product="$(jq -r "$REX_RELAUNCH_JQ"' (.relaunch // []) | relaunch_words as $r
    | ([$r | to_entries[] | select(.value == "--product") | .key][0]) as $i
    | if $i == null then "-" else ($r[$i + 1] // "-") end' "$f" 2>/dev/null)" || product=-
  line="$(jq -r "$REX_RELAUNCH_JQ"' (.relaunch // []) | relaunch_words | join(" ")' "$f" 2>/dev/null)" || line=""
  if [ -z "$line" ] && [ "$(jq -r '.role // ""' "$f")" = core ]; then line='agent start core --session-backend rex'; fi
  veto="$(_rex_resume_veto "$f" | _rex_one_line)" || veto=""
  printf 'dead\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$how" "$pid" "$start" "$ws" "${product:--}" "${veto:--}" "${line:--}"
}

# THE DEATH RESTART: a dead launch brought back through the restart the
# memory restart runs (_rex_restart_recorded) - its own recorded line with
# `--restart`, into its saved native session, on the model that line names.
# Checked first as every resume of a dead launch is (_rex_resume_check): never
# a launch stopped, retired, relaunched or running since, never into another
# conversation. One row: restarted<TAB><native session><TAB><pid><TAB><pid-start>
# | gone<TAB><why> (no longer that dead launch: nothing was done) |
# held<TAB><why> (it cannot be resumed through its line) | failed<TAB><why>.
rex_death_restart() { # <name> <pid> <pid-start>
  local name="$1" row f
  row="$(_rex_resume_check "$name" "$2" "$3")"
  if [ -n "$row" ]; then
    case "$row" in
      skipped$'\t'*) printf 'gone\t%s\n' "${row##*$'\t'}" ;;
      *) printf 'held\t%s\n' "${row##*$'\t'}" ;;
    esac
    return 0
  fi
  row="$(_rex_restart_recorded "$name" "$2" "$3")"
  f="$(_rex_file "$name")"
  case "$row" in
    restarted$'\t'*)
      if [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f"; then
        printf '%s\t%s\t%s\n' "$row" "$(jq -r '.pid | tostring' "$f")" "$(jq -r '.pid_start' "$f")"
      else
        printf 'failed\tit started, then exited\n'
      fi ;;
    *) printf '%s\n' "${row/#refused$'\t'/failed$'\t'}" ;;
  esac
}

# journalctl, bounded (CEL_JOURNAL_SECS, 10), its errors dropped; under the
# test suite only a test's own fake runs (lib/common.sh CEL_SUITE_FENCE).
_rex_journalctl() {
  local p
  p="$(type -P journalctl)" || return 1
  if [ -n "${CEL_SUITE_FENCE:-}" ]; then
    case "$(readlink -f -- "$p" 2>/dev/null)" in "$CEL_SUITE_FENCE"/*) ;; *) return 1 ;; esac
  fi
  timeout -k 1 "${CEL_JOURNAL_SECS:-10}" "$p" "$@" 2>/dev/null
}

# OMP'S WORKER DAEMON, BY ITS SCOPE. The cgroup path (after `0::`) of each
# running `omp __omp_worker_daemon`, one per line. A daemon outlives the agent
# that started it and keeps that agent's old scope, and every service any agent
# starts through it runs there too, so such a scope is no single agent's. The
# Rust side reads the same fact for `cel doctor` (cel-proc started.rs `Owners`).
_cel_omp_daemon_cgroups() { # <proc root>
  local d a0 a1 l cg
  for d in "$1"/[0-9]*; do
    a0=""; a1=""
    { IFS= read -r -d '' a0; IFS= read -r -d '' a1; } < "$d/cmdline" 2>/dev/null || true
    [ "$a1" = __omp_worker_daemon ] || continue
    case "${a0##*/}" in omp|omp.*) ;; *) continue ;; esac
    cg=""
    { while IFS= read -r l; do case "$l" in 0::*) cg="${l#0::}"; break ;; esac; done < "$d/cgroup"; } 2>/dev/null
    [ -n "$cg" ] && printf '%s\n' "$cg"
  done
  return 0
}

# THE OUT-OF-MEMORY RECORD OF A DEAD LAUNCH, from journald, as one line, or
# nothing. First the kernel's own (`journalctl -k`): the last "Killed
# process" line since <since> that names the launch's pid, or follows an
# `oom-kill:` line naming the agent's scope (cel-agent-<name>-..., lib/rex.sh
# _rex_agent_scope - the kernel may kill a child of the runtime). A login that
# may not read the kernel's log gets none, so then the user manager's own word
# on that scope ("The kernel OOM killer killed some processes in this unit").
# No journal, no access, nothing found: nothing, and no failure.
# A SCOPE OMP'S DAEMON SITS IN also runs services other agents started, so a
# kill there may be one of theirs. The record says so, and is not dropped: it
# may as well be this agent's own child. The launch's own pid needs no such
# word, and a kill of it is the record whatever else was killed after it.
rex_oom_line() { # <name> <pid> <since: epoch seconds>
  local name="$1" pid="$2" since="$3" unit scope line="" proc=/proc cg held="" which
  [[ "$since" =~ ^[0-9]+$ ]] || return 0
  cel_under_suite && proc="${CEL_PROC_DIR:-/proc}"
  # this agent's scope, cel-agent-<name>-<epoch>-<pid>.scope - never the scope
  # of an agent whose name only starts the same way
  unit="cel-agent-${name//[^A-Za-z0-9_.-]/_}-"
  scope="${unit//./[.]}[0-9]+-[0-9]+[.]scope"
  while IFS= read -r cg; do [[ "$cg" =~ /${scope}$ ]] && held+="${cg##*/} "; done < <(_cel_omp_daemon_cgroups "$proc")
  # each awk prints "shared" or "own", then the line
  which='function shared(  i) { for (i = 1; i <= n; i++) if (index($0, d[i])) return 1; return 0 }
    BEGIN { n = split(held, d, " ") } END { if (hit != "") print (theirs ? "shared " : "own ") hit }'
  line="$(_rex_journalctl -k --no-pager -o short-iso --since "@$since" | awk -v pid="$pid" -v scope="/$scope" -v held="$held" "$which"'
    /oom-kill:/ { scoped = ($0 ~ scope); both = shared(); next }
    /Killed process/ {
      if (index($0, "Killed process " pid " (") > 0) { hit = $0; theirs = 0; mine = 1 }
      else if (scoped && !(both && mine)) { hit = $0; theirs = both }
      scoped = 0
    }')" || line=""
  if [ -z "$line" ]; then
    line="$(_rex_journalctl --user --no-pager -o short-iso --since "@$since" -u "${unit}*.scope" \
      | awk -v said="$scope: .*OOM killer" -v held="$held" "$which"' $0 ~ said { hit = $0; theirs = shared() }')" || line=""
  fi
  [ -n "$line" ] || return 0
  local note=""
  [ "${line%% *}" = own ] || note=" (omp's shared services run in that scope too: it may have been a server another agent started)"
  # "<time> <host> <source>: <message>" without the host
  printf '%s%s\n' "$(printf '%s' "${line#* }" | sed -E 's/^([^ ]+) [^ ]+ /\1 /' | _rex_one_line)" "$note"
}

# THE SHELLS A REX RESTART LEFT IN DEAD AGENTS' OWN TERMINALS. A restarted
# server restores every saved terminal running a fresh login shell. A resumed
# agent's relaunch closes its own beside it (_rex_close_old_block); this
# closes the rest - a held agent's or a team member's, a failed resume's, and
# any a relaunch left. Only the block a dead receipt itself records (its
# rex_block, in its window or session: provenance - a terminal no receipt
# names is the owner's and is never looked at), only while Rex shows there
# the idle shell or a finished program (_rex_block_runs' 4 or 1), proven
# twice, the second just before the close. A block the agent's live receipt
# names is never touched; an agent with no live runtime must have no process
# still carrying its launch (_rex_launch_survivor). Only the block closes -
# its window goes with its last block, never a session. stdin: <name>\t<its
# dead receipt> (as it was before the restore's attempts). Prints a `server`
# row of what it closed and one of what it kept and why.
_rex_close_restored_shells() {
  local name f cur s w b rc closed="" kept=""
  while IFS=$'\t' read -r name f; do
    [ -n "$name" ] && [ -f "$f" ] && _rex_receipt_valid "$f" && ! _rex_live "$f" || continue
    # a session-scoped receipt has no window: the empty field is kept
    IFS=$'\x1f' read -r s w b < <(jq -r '[(.rex_session // "" | strings), (.rex_window // "" | strings), (.rex_block // "" | strings)] | join("\u001f")' "$f")
    [ -n "$s" ] && [ -n "$b" ] && [ "$(jq -r '.pane_id // ""' "$f")" = "rex/$s/$b" ] || continue
    cur="$(_rex_file "$name")"
    if [ -f "$cur" ] && _rex_receipt_valid "$cur" && _rex_live "$cur"; then
      [ "$(jq -r '.pane_id // ""' "$cur")" != "rex/$s/$b" ] || continue
    elif _rex_launch_survivor "$cur"; then
      kept+="${kept:+, }$name (a process its launch started still runs)"; continue
    fi
    rc=0; _rex_block_present "$s" "$b" || rc=$?
    case "$rc" in
      1) continue ;;
      2) kept+="${kept:+, }$name (Rex did not say whether it is still there)"; continue ;;
    esac
    rc=0; _rex_block_runs "$s" "$w" "$b" "" || rc=$?
    if [ "$rc" = 1 ] || [ "$rc" = 4 ]; then rc=0; _rex_block_runs "$s" "$w" "$b" "" || rc=$?; fi
    if [ "$rc" != 1 ] && [ "$rc" != 4 ]; then kept+="${kept:+, }$name ($_REX_KEPT_WHY)"; continue; fi
    _rex_cli --autostart=false block close -s "$s" ${w:+-w "$w"} "$b" >/dev/null 2>&1 || true
    _rex_product_settle "$s"
    rc=0; _rex_block_present "$s" "$b" || rc=$?
    if [ "$rc" = 1 ]; then closed+="${closed:+, }$name"
    else kept+="${kept:+, }$name (its close was not seen through - close it: rex block close -s $s $b)"; fi
  done
  [ -z "$closed" ] || printf 'server\tshells\t\tclosed the shell a Rex restart left in the old terminal of: %s\n' "$closed"
  [ -z "$kept" ] || printf 'server\tshells\t\tkept the old terminal of: %s\n' "$kept"
  return 0
}

# A REVIEWER'S OR A LANE'S OWN DEAD TERMINAL, by its receipt - never by its label, which
# another session may carry: the window its receipt names in its product
# agent's session (rex_scope window, the shape a reviewer has), or the
# session it opened for itself (session). Closed only while that window or
# session holds exactly the receipt's block, Rex reports nothing running in
# it (a finished program, or the idle shell a Rex restart leaves there:
# _rex_shell_idle) and the receipt's PID generation has exited - proven
# twice, the second just before the close. The receipt stays: it is the
# reviewer's evidence. 0 closed; 1 not proven, or nothing there to close.
_rex_close_dead_terminal() { # <receipt>
  local f="$1" scope s w
  _rex_dead_terminal_proven "$f" && _rex_dead_terminal_proven "$f" || return 1
  IFS=$'\t' read -r scope s w < <(jq -r '[(.rex_scope // "session"), .rex_session, (.rex_window // "-")] | @tsv' "$f")
  if [ "$scope" = window ]; then _rex_cli --autostart=false window close -s "$s" "$w" >/dev/null 2>&1
  else _rex_cli --autostart=false kill "$s" >/dev/null 2>&1; fi
}
_rex_dead_terminal_proven() { # <receipt>
  local f="$1" scope s w b j info
  [ -f "$f" ] && _rex_receipt_valid "$f" && ! _rex_live "$f" || return 1
  IFS=$'\t' read -r scope s w b < <(jq -r '[(.rex_scope // "session"), (.rex_session // ""), (.rex_window // "-"), (.rex_block // "")] | @tsv' "$f")
  [ -n "$s" ] && [ -n "$b" ] || return 1
  if [ "$scope" = window ]; then
    [ "$w" != - ] || return 1
    j="$(_rex_cli --autostart=false window inspect "$w" -s "$s" --json 2>/dev/null)" || return 1
    jq -e --arg s "$s" --arg w "$w" --arg b "$b" '.session_id == $s and .window_id == $w
      and (.layers | length) == 1 and [.layers[].blocks[]?.block_id] == [$b]' <<<"$j" >/dev/null 2>&1 || return 1
    info="$(_rex_cli --autostart=false block call process '{}' -s "$s" -w "$w" -b "$b" 2>/dev/null)" || return 1
  else
    j="$(_rex_cli --autostart=false session inspect "$s" --json 2>/dev/null)" || return 1
    jq -e --arg s "$s" --arg w "$w" --arg b "$b" '.session_id == $s and (.windows | length) == 1
      and ($w == "-" or .windows[0].window_id == $w) and (.windows[0].layers | length) == 1
      and [.windows[0].layers[].blocks[]?.block_id] == [$b]' <<<"$j" >/dev/null 2>&1 || return 1
    info="$(_rex_cli --autostart=false block call process '{}' -s "$s" -b "$b" 2>/dev/null)" || return 1
  fi
  jq -e "$_REX_FINISHED_JQ" <<<"$info" >/dev/null 2>&1 || _rex_shell_idle "$info"
}

# A SERVER THAT ANSWERS, serving the tailnet if the old one did. A server
# started here is persistent (not --exit-empty) and in its own scope. Prints
# server rows; sets _REX_STATUS and _REX_STARTED. rc 1 when none answers.
_rex_server_ready() { # <tailscale-state-before>
  local before="$1" s="" i state first why
  _REX_STATUS=""; _REX_STARTED=0
  s="$(_rex_server_status)" || s=""
  if [ -z "$s" ]; then
    if ! why="$(rex_extra_listen 2>&1 >/dev/null)"; then printf 'server-failed\trex\t\t%s\n' "$why"; return 1; fi
    _rex_server_start "$before" >/dev/null 2>&1 || true
    _rex_wait_instance "" 1 >/dev/null || { printf 'server-failed\trex\t\tno Rex server answered, and starting one failed\n'; return 1; }
    s="$(_rex_server_status)" || { printf 'server-failed\trex\t\tthe started Rex server stopped answering\n'; return 1; }
    _REX_STARTED=1
    printf 'server\trex\t\tstarted a persistent Rex server (none was answering)\n'
  fi
  state="$(_rex_tailscale_of "$s")"
  if [ "$before" = running ] && [ "$state" != running ]; then
    first="$state"
    _rex_cli --autostart=false server tailscale on >/dev/null 2>&1 || true
    for ((i = 0; i < ${CEL_REX_SERVER_WAIT_TENTHS:-300}; i++)); do
      s="$(_rex_server_status)" || s=""
      state="$(_rex_tailscale_of "${s:-null}")"
      [ "$state" != running ] || break
      sleep 0.1
    done
    if [ "$state" = running ]; then
      printf 'server\ttailscale\t\ttailnet serving restored (the new server came up %s)\n' "$first"
    else
      printf 'server-failed\ttailscale\t\tthe old server served the tailnet; this one is still %s after rex server tailscale on\n' "$state"
    fi
    [ -n "$s" ] || return 1
  fi
  _REX_STATUS="$s"
}

# THE RESTORE after any restart. stdin: the launches live under the old server
# (<name> <pid> <pid-start>); <old> its generation record. Classifies them,
# makes sure a server answers, commits the new generation, then resumes each
# one (beside its old terminal, which its relaunch closes) and confirms it
# stayed alive, retrying once a resume that only ran out of time
# (_rex_resume_transient). With no server, nothing is committed, so the
# launches wait for the next one. Then the shells the restart left in the
# old terminals of the rest - held, members, failed resumes - are closed
# (_rex_close_restored_shells). Whatever it could not bring back stays owed
# (_rex_owed_note) and later ticks retry it (_rex_resume_owed). The reviewers
# that died with the server come last, once the product agents are back
# (_rex_restore_reviewers).
_rex_restore() { # <old-generation-json>
  local out snap
  # The receipts as they are before any attempt, for a retry's line.
  snap="$(mktemp -d "$(_rex_state)/.resume.XXXXXX")" || snap=""
  out="$(_rex_restore_pass "$1" "$snap")"
  [ -z "$out" ] || printf '%s\n' "$out"
  _rex_owed_note "$out" "$snap"
  [ -z "$snap" ] || rm -rf -- "$snap"
}

_rex_restore_pass() { # <old-generation-json> <snapshot-dir|"">
  local old="$1" snap="$2" name pid start row todo="" rows="" f ws outcome detail retry="" first
  local reviewers="" rvheld="" shells=""
  while IFS=$'\t' read -r name pid start; do
    [ -n "$name" ] || continue
    row="$(_rex_resume_check "$name" "$pid" "$start")"
    if [ -z "$row" ]; then todo+="$name"$'\t'"$pid"$'\n'
    elif [[ "$row" == held$'\t'* ]] && [ "$(jq -r '.role // ""' "$(_rex_file "$name")" 2>/dev/null)" = reviewer ]; then
      # Not resumable, as every reviewer: its row stays as it is until the
      # reviewers' own pass runs, and is said unchanged if that never does.
      reviewers+="$name"$'\n'; rvheld+="$row"$'\n'
    else
      printf '%s\n' "$row"
      [[ "$row" != held$'\t'* ]] || shells+="$name"$'\t'"$(_rex_file "$name")"$'\n'
    fi
  done
  if ! _rex_server_ready "$(jq -r '.tailscale // "off"' <<<"$old")"; then
    while IFS=$'\t' read -r name pid; do
      [ -z "$name" ] || printf 'held\t%s\t%s\tno Rex server answered; it resumes when one does\n' \
        "$name" "$(jq -r '.workspace // ""' "$(_rex_file "$name")")"
    done <<<"$todo"
    printf '%s' "$rvheld"
    return 0
  fi
  printf 'server\tversion\t\trex %s, API revision %s -> rex %s, API revision %s\n' \
    "$(jq -r 'if (.rex_version // "") == "" then "?" else .rex_version end' <<<"$old")" \
    "$(jq -r '.api_revision // "?"' <<<"$old")" \
    "$(jq -r '.rex_version // "?"' <<<"$_REX_STATUS")" "$(jq -r '.api_revision // "?"' <<<"$_REX_STATUS")"
  # ONCE needs the record first: without it a later tick would resume these
  # again, so nothing is relaunched when the generation cannot be written.
  local live=""
  if ! live="$(_rex_live_generation)" || ! _rex_generation_commit "$_REX_STATUS" "$live"; then
    while IFS=$'\t' read -r name pid; do
      [ -z "$name" ] || printf 'held\t%s\t%s\tthe new Rex server generation could not be recorded, so nothing was resumed\n' \
        "$name" "$(jq -r '.workspace // ""' "$(_rex_file "$name")")"
    done <<<"$todo"
    printf '%s' "$rvheld"
    return 0
  fi
  # The receipts as they are before any attempt, for a retry's line.
  while IFS=$'\t' read -r name pid; do
    [ -n "$name" ] || continue
    [ -z "$snap" ] || cp -- "$(_rex_file "$name")" "$snap/$name.json" 2>/dev/null || true
    rows+="$(_rex_relaunch_one "$name" "$pid")"$'\n'
  done <<<"$todo"
  rows="$(_rex_resume_confirm "$rows")"
  # A first attempt whose dead terminal stayed open is never retried: a retry
  # would open a second one.
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\t' read -r outcome name ws detail <<<"$row"
    if [ "$outcome" = failed ] && _rex_resume_transient "$detail" && [[ "$detail" != *'could not be closed'* ]] \
       && [ -n "$snap" ] && [ -f "$snap/$name.json" ]; then
      f="$(_rex_file "$name")"; pid="-"
      [ ! -f "$f" ] || pid="$(jq -r '.pid // "?" | tostring' "$f" 2>/dev/null || printf '?')"
      retry+="$row"$'\t'"$pid"$'\n'
    else
      printf '%s\n' "$row"
    fi
  done <<<"$rows"
  # THE COST to the steward tick: one wait (CEL_REX_RESUME_RETRY_SECS, 60s),
  # then at most CEL_REX_RESUME_RETRY_MAX (3) relaunches started within
  # CEL_REX_RESUME_RETRY_BUDGET_SECS (300s) of it, then their confirmation
  # (each OpenCode launcher up to ~100s, mostly overlapping, plus the 15s
  # settle) - about 3 minutes, at worst about 7. A retry past the cap is
  # reported as failed.
  if [ -n "$retry" ]; then
    sleep "${CEL_REX_RESUME_RETRY_SECS:-60}"
    local started="$SECONDS" count=0 after
    rows=""
    while IFS=$'\t' read -r outcome name ws detail after; do
      [ -n "$name" ] || continue
      if [ "$count" -ge "${CEL_REX_RESUME_RETRY_MAX:-3}" ] \
         || [ $((SECONDS - started)) -ge "${CEL_REX_RESUME_RETRY_BUDGET_SECS:-300}" ]; then
        printf 'failed\t%s\t%s\t%s - retry skipped: restore time cap\n' "$name" "$ws" "$detail"
        continue
      fi
      count=$((count + 1))
      rows+="$(_rex_resume_retry "$name" "$snap/$name.json" "$after")"$'\n'
    done <<<"$retry"
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      IFS=$'\t' read -r outcome name ws detail <<<"$row"
      if [ "$outcome" = failed ]; then
        first="$(awk -F '\t' -v n="$name" '$2 == n { print $4; exit }' <<<"$retry")"
        row+=" - retried once, ${CEL_REX_RESUME_RETRY_SECS:-60}s after its first attempt also failed ($first)"
      fi
      printf '%s\n' "$row"
    done <<<"$(_rex_resume_confirm "$rows")"
  fi
  # The receipts as they were, for the shells left in their old terminals.
  while IFS=$'\t' read -r name pid; do
    [ -n "$name" ] || continue
    f="$(_rex_file "$name")"
    [ -z "$snap" ] || [ ! -f "$snap/$name.json" ] || f="$snap/$name.json"
    shells+="$name"$'\t'"$f"$'\n'
  done <<<"$todo"
  _rex_close_restored_shells <<<"$shells"
  _rex_restore_reviewers "$reviewers"
}

# `cel <args>` as the restore runs it: no lock lease inherited, no Rex server
# autostarted from a steward tick (it would die with the tick's cgroup).
_rex_cel() (
  _rex_close_leases
  REX_AUTOSTART=false exec "$CEL_ROOT/bin/cel" "$@"
) </dev/null

# REVIEWERS AFTER A RESTART. A reviewer never resumes, and the row its launch
# recorded outlives its runtime: `cel agent start reviewer` refuses a relaunch
# while a recorded reviewer of the PR is not confirmed live, unless that one
# reconciles. So each reviewer that died with the server is, once the product
# agents are back:
#   - RECONCILED, by the one targeted retirement (`cel gc retire-target`,
#     rust/crates/cel-gc retire.rs): its PID generation has exited and Rex
#     says its run in its terminal ended (rex_launch_left_nothing) - the dead
#     terminal its own receipt names (its window, or its session) is closed
#     first when Rex proves nothing runs there - a finished program, or the
#     idle shell the restart restored in it (_rex_close_dead_terminal),
#     which the summary lists - never a session found by label; a terminal
#     still shown holding only the finished program is ended too - so only
#     its registry row goes; its checkout, native session and verdicts stay,
#     and the reconcile is recorded. One that cannot be proven ended is held.
#   - ASKED OF ITS FORGE (`cel pr view`): a merged or closed PR's review is
#     over and it is left alone, saying so; one that cannot be read is held,
#     with the line that brings it back by hand.
#   - RELAUNCHED for an open PR through the canonical door (`cel agent start
#     reviewer`, every refusal of it standing), and BRIEFED by inbox from the
#     PR's product agent to re-read the PR and continue at its current head.
# A launch or a brief that fails is a `failed` row, in the summary - never
# silent - and never owed: a reviewer has no recorded line to resume through.
_rex_restore_reviewers() { # <names, one per line>
  local name f ws wsname repo pr pane oldpid slot focus kind veto rr rc status view state head line from brief out again fl closed=""
  local -a args names
  [ -n "${1:-}" ] || return 0
  mapfile -t names <<<"$1"
  for name in "${names[@]}"; do
    [ -n "$name" ] || continue
    f="$(_rex_file "$name")"
    IFS=$'\x1f' read -r ws repo pr pane oldpid < <(jq -r '[.workspace // "", .repo // "", (.pr // "" | tostring), .pane_id // "", (.pid | tostring)] | join("\u001f")' "$f")
    veto="$(_rex_resume_veto "$f" | _rex_one_line)"
    wsname="$(ws_name "$ws" 2>/dev/null)" || wsname=""
    # Which of the PR's reviewers it is, by its own name: the plain one, an
    # extra reviewer (review-<focus>) or a QA agent (qa-<focus>).
    slot="${name#"$repo-pr-$pr-"}" focus="" kind=review
    if [ "$slot" != review ]; then kind="$(review_slot_kind "$slot")"; focus="$(review_slot_focus "$slot")"; fi
    if [ -z "$wsname" ] || [ -z "$repo" ] || [ "$(review_alias "$repo" "$pr" "$focus" "$kind")" != "$name" ]; then
      printf 'held\t%s\t%s\t%s\n' "$name" "$ws" "$veto"; continue
    fi
    # Started again already - the plain reviewer's launch starts the extra
    # ones its PR needs - it is only briefed.
    again=0
    [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f" && [ "$(jq -r '.pid | tostring' "$f")" != "$oldpid" ] && again=1
    if [ "$again" = 0 ]; then
      if _rex_close_dead_terminal "$f"; then closed+="${closed:+, }$name"; fi
      rc=0; rr="$(_rex_cel gc retire-target "$ws" "$repo" "$pr" 0 "$focus" "$kind" 2>/dev/null)" || rc=$?
      status="$(jq -r '.status // "" | strings' <<<"${rr:-null}" 2>/dev/null)" || status=""
      case "$rc:$status" in
        0:reconciled|0:retired) ;;
        # Nothing recorded for it: nothing to reconcile, once Rex says its run ended too.
        4:absent) [ "$(jq -r '.reason // ""' <<<"$rr")" = no_reviewer_for_pull_request ] && [ -f "$f" ] && _rex_receipt_valid "$f" \
                    && ! _rex_live "$f" && rex_launch_left_nothing "$f" >/dev/null || rc=5 ;;
        *) rc=5 ;;
      esac
      if [ "$rc" = 5 ]; then
        fl=""
        [ -z "$focus" ] || fl=" --$([ "$kind" = qa ] && printf qa || printf focus) $focus"
        printf 'held\t%s\t%s\tits runtime ended with the server, but it could not be reconciled (%s), so it was not relaunched - by hand: cel agent stop reviewer %s#%s%s --workspace %s, then cel agent start reviewer --repo %s --pr %s%s --workspace %s --session-backend rex\n' \
          "$name" "$ws" "$(jq -r '.reason // "no answer"' <<<"${rr:-null}" 2>/dev/null | _rex_one_line)" "$repo" "$pr" "$fl" "$wsname" "$repo" "$pr" "$fl" "$wsname"
        continue
      fi
    fi
    # On Rex, said outright: the steward runs outside any agent's terminal,
    # where the default backend (herdr) has no pane to open one in.
    args=(agent start reviewer --repo "$repo" --pr "$pr" --workspace "$wsname" --session-backend rex)
    if [ -n "$focus" ]; then
      if [ "$kind" = qa ]; then args+=(--qa "$focus"); else args+=(--focus "$focus"); fi
    fi
    line="cel ${args[*]}"
    view="$(_rex_cel pr view "$repo#$pr" --json --workspace "$wsname" 2>/dev/null)" || view=""
    state="" head=""
    IFS=$'\x1f' read -r state head < <(jq -r 'if type == "object" then [(.state // "" | strings), (.head_sha // "" | strings)] else ["", ""] end | join("\u001f")' <<<"${view:-null}" 2>/dev/null) || true
    case "$state" in
      merged|closed)
        printf 'skipped\t%s\t%s\t%s#%s is %s, so its review is over and it was not relaunched (its runtime ended with the server; its row was reconciled, its evidence kept)\n' \
          "$name" "$ws" "$repo" "$pr" "$state"
        continue ;;
      open) [[ "$head" =~ ^[0-9a-f]{40}$ ]] || state="" ;;
      *) state="" ;;
    esac
    if [ -z "$state" ]; then
      printf 'held\t%s\t%s\tits runtime ended with the server and its row was reconciled, but %s#%s could not be read from its forge, so it was not relaunched - if it is still open: %s\n' \
        "$name" "$ws" "$repo" "$pr" "$line"
      continue
    fi
    if [ "$again" = 0 ]; then
      rc=0; out="$(_rex_cel "${args[@]}" 2>&1)" || rc=$?
      # The plain reviewer's launch also starts the extra ones its PR needs,
      # and one of those may refuse: this reviewer counts as started when it
      # is live.
      if ! { [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f" && [ "$(jq -r '.pid | tostring' "$f")" != "$oldpid" ]; }; then
        out="$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1 | _rex_one_line)"
        printf 'failed\t%s\t%s\tthe fresh reviewer for open %s#%s did not start: %s - by hand: %s\n' \
          "$name" "$ws" "$repo" "$pr" "${out:-its launch left no live runtime (exit $rc)}" "$line"
        continue
      fi
    fi
    from="$(ws_product_of_repo "$ws" "$repo" 2>/dev/null)" || from=""
    if [ -n "$from" ]; then from="$(cel_alias_norm "$from-orch")"; else from=root; fi   # no product owns the repo: the owner
    brief="$from: the Rex server restarted and ended your earlier review of $repo#$pr, so you were started again in a new session that remembers none of it. Re-read the PR from the start - its description, its whole diff, and the review comments and verdicts already on it (cel pr view $repo#$pr, cel pr reviews $repo#$pr) - then continue the review at the current head, $head, and record your verdict for that head as usual."
    rc=0; out="$(CEL_SENT_BY_CEL=1 _rex_cel inbox send "$name" "$brief" --from "$from" --workspace "$wsname" 2>&1)" || rc=$?
    if [ "$rc" != 0 ]; then
      out="$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1 | _rex_one_line)"
      printf 'failed\t%s\t%s\tthe fresh reviewer for open %s#%s started, but its resume brief was not sent (%s) - tell it to re-read the PR and continue at %s: cel inbox send %s "..." --workspace %s\n' \
        "$name" "$ws" "$repo" "$pr" "${out:-exit $rc}" "${head:0:12}" "$name" "$wsname"
      continue
    fi
    printf 'relaunched\t%s\t%s\t%s#%s is open: started fresh, briefed by %s to re-read the PR and continue at %s\n' \
      "$name" "$ws" "$repo" "$pr" "$from" "${head:0:12}"
  done
  [ -z "$closed" ] || printf 'server\tshells\t\tclosed the old terminal a Rex restart left of the reviewers: %s\n' "$closed"
}

# ── resumes still owed ───────────────────────────────────────────────────────
# A RESUME THAT FAILED IS NOT GIVEN UP ON. The restore commits the new
# generation before it relaunches anything (ONCE), so a launch whose resume
# failed was never looked at again: on 29 Nov 2026 every Rex agent's resume
# was refused ("agent inventory is unreadable") on the one tick after a
# reboot, and nothing retried them. Each one the restore (or a managed
# upgrade) could not bring back is now OWED: the receipt it was relaunched
# from and one line of bookkeeping, under <state>/resume-owed:
#   <name>.json  the receipt before the first attempt - whose recorded line
#                every retry runs (closing a dead launch's terminal removes the
#                live receipt)
#   <name>.tsv   since<TAB>last<TAB>attempts<TAB>after<TAB>reason - first
#                owed, last tried (epoch), tries, the receipt's pid after the
#                last try ("-" for none), the last reason in one line
# A row that brings it back, or says it is no longer the plane's to resume
# (live again, relaunched or stopped by someone else, retiring, vetoed), pays
# the debt off.
_rex_owed_dir() { printf '%s/resume-owed' "$(_rex_state)"; }
_rex_now() { # epoch seconds; CEL_REX_NOW pins it under the suite
  if [ -n "${CEL_TESTING:-}" ] && [ -n "${CEL_REX_NOW:-}" ]; then printf '%s' "$CEL_REX_NOW"; else printf '%(%s)T' -1; fi
}
_rex_owed_drop() { local d; d="$(_rex_owed_dir)"; rm -f -- "$d/$1.json" "$d/$1.tsv"; }

# AN OPERATOR'S STOP CANCELS WHAT IS OWED - and only an operator's: `cel
# sessions owed --drop`, `cel ws down`, a team member's retirement. Never
# rex_agent_stop or rex_agent_close: a retry's own relaunch line (`cel agent start
# ... --restart`) stops the dead launch's terminal through them, and a debt
# dropped there would vanish the moment that relaunch failed. Taken under the
# generation lock, so it never lands inside a steward's retry pass. rc 1 when
# the lock could not be had within CEL_REX_OWED_LOCK_WAIT (60s).
rex_owed_cancel() { # <name>...
  local fd n
  exec {fd}>>"$(_rex_generation_file).lock" || return 1
  flock -w "${CEL_REX_OWED_LOCK_WAIT:-60}" "$fd" || { exec {fd}>&-; return 1; }
  for n in "$@"; do _rex_owed_drop "$n"; done
  exec {fd}>&-
}

# The resumes owed to launches of one workspace, by name.
rex_owed_names_in() { # <wsdir>
  local f
  for f in "$(_rex_owed_dir)"/*.json; do
    [ -f "$f" ] || continue
    [ "$(jq -r '.workspace // ""' "$f" 2>/dev/null)" = "$1" ] && basename "$f" .json
  done
  return 0
}

_rex_owed_note() { # <restore/retry rows> [snapshot-dir]
  local row outcome name ws detail dir f now since attempts after tmp snap="${2:-}"
  dir="$(_rex_owed_dir)"; now="$(_rex_now)"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\t' read -r outcome name ws detail <<<"$row"
    case "$outcome" in
      # A reviewer's failed fresh launch is said in the summary; it has no
      # recorded line a retry could resume it through.
      failed) [ "$(jq -r '.role // ""' "$(_rex_file "$name")" 2>/dev/null)" != reviewer ] || continue ;;
      # not tried: the server or the record was missing - still owed
      held) case "$detail" in 'no Rex server answered'*|'the new Rex server generation could not be recorded'*) ;;
              *) _rex_owed_drop "$name"; continue ;; esac ;;
      resumed|skipped) _rex_owed_drop "$name"; continue ;;
      *) continue ;;
    esac
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    mkdir -p "$dir" && chmod 700 "$dir" || continue
    f="$(_rex_file "$name")"
    since="" attempts=0
    if [ -f "$dir/$name.json" ] && [ -f "$dir/$name.tsv" ]; then
      IFS=$'\t' read -r since _ attempts _ _ < "$dir/$name.tsv" || true
    elif [ -n "$snap" ] && [ -f "$snap/$name.json" ]; then
      cp -- "$snap/$name.json" "$dir/$name.json" || continue
    elif [ -f "$f" ] && _rex_receipt_valid "$f"; then
      cp -- "$f" "$dir/$name.json" || continue
    else
      continue   # no line to relaunch it from
    fi
    [[ "$since" =~ ^[0-9]+$ ]] || since="$now"
    [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
    [ "$outcome" = held ] || attempts=$((attempts + 1))
    after="-"; [ ! -f "$f" ] || after="$(jq -r '.pid // "?" | tostring' "$f" 2>/dev/null || printf '?')"
    tmp="$(mktemp "$dir/.owed.XXXXXX")" || continue
    printf '%s\t%s\t%s\t%s\t%s\n' "$since" "$now" "$attempts" "$after" "$(_rex_one_line <<<"$detail")" > "$tmp" \
      && mv -f "$tmp" "$dir/$name.tsv" || rm -f "$tmp"
  done <<<"$1"
}

# Every resume still owed: name<TAB>workspace<TAB>since<TAB>last<TAB>attempts<TAB>reason<TAB>line
# (`cel <line>` brings it back by hand).
rex_resume_owed() {
  local dir f name since last attempts after reason
  dir="$(_rex_owed_dir)"
  for f in "$dir"/*.tsv; do
    [ -f "$f" ] || continue
    name="$(basename "$f" .tsv)"
    [ -f "$dir/$name.json" ] || continue
    ! _rex_owed_back "$name" || continue
    IFS=$'\t' read -r since last attempts after reason < "$f" || continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$(jq -r '.workspace // ""' "$dir/$name.json" 2>/dev/null)" \
      "$since" "$last" "$attempts" "$reason" \
      "$(jq -r "$REX_RELAUNCH_JQ"' .relaunch // [] | relaunch_words | join(" ")' "$dir/$name.json" 2>/dev/null)"
  done
}

# Back already (someone brought it up by hand): nothing is owed any more.
_rex_owed_back() { # <name>
  local f; f="$(_rex_file "$1")"
  [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f"
}

# THE RETRY of what is owed, on a later tick: every tick for
# CEL_REX_RESUME_FAST_SECS (600) after it was first owed, then at most every
# CEL_REX_RESUME_SLOW_SECS (1800), for as long as it is owed. Each try is
# _rex_resume_retry, so never a duplicate - left alone when it is live again,
# when its receipt is no longer the failed attempt's (relaunched or stopped
# by someone since), when its retirement began - and never into another
# conversation (vetoed again). The recorded line's own admission still stands
# behind every try: an unreadable inventory, a live resumer of its session or
# a session claim refuses it exactly as before, and it stays owed.
# A SERVER FIRST: with none answering one is started (_rex_server_ready, a
# persistent server in a scope of its own) - but only when no managed launch
# is live. A live launch with no answering server is a server this client
# cannot reach (hung, timing out, its socket gone), and a second server beside
# it would be committed as the generation over its agents: the tries are held
# instead, still owed. A server started here is recorded as the generation
# before anything is relaunched under it, so the next tick does not take it
# for a restart; it restored the saved sessions, so after the tries the
# shells it left in these agents' old terminals are closed, as the restore
# closes them (_rex_close_restored_shells). Prints the server's rows and each
# try's.
_rex_resume_owed() {
  local dir f name since last attempts after reason now due="" rows="" tailnet shells=""
  dir="$(_rex_owed_dir)"
  [ -d "$dir" ] || return 0
  now="$(_rex_now)"
  for f in "$dir"/*.tsv; do
    [ -f "$f" ] || continue
    name="$(basename "$f" .tsv)"
    [ -f "$dir/$name.json" ] || { rm -f -- "$f"; continue; }
    if _rex_owed_back "$name"; then
      printf 'skipped\t%s\t%s\trunning again, so its owed resume is settled\n' "$name" "$(jq -r '.workspace // ""' "$dir/$name.json")"
      _rex_owed_drop "$name"; continue
    fi
    IFS=$'\t' read -r since last attempts after reason < "$f" || continue
    [[ "$since" =~ ^[0-9]+$ ]] && [[ "$last" =~ ^[0-9]+$ ]] || continue
    if [ $((now - since)) -lt "${CEL_REX_RESUME_FAST_SECS:-600}" ] \
       || [ $((now - last)) -ge "${CEL_REX_RESUME_SLOW_SECS:-1800}" ]; then
      due+="$name"$'\t'"$after"$'\n'
    fi
  done
  [ -n "$due" ] || return 0
  local live="" hold=0 why='no Rex server answered; it resumes when one does'
  if ! _rex_server_status >/dev/null; then
    if ! live="$(_rex_live_generation)"; then
      hold=1 why='no Rex server answered, and a Rex receipt is unreadable - no server was started'
    elif [ "$(jq 'length' <<<"$live")" != 0 ]; then
      hold=1 why='no Rex server answered, but a managed launch is still live (a server this client cannot reach) - no second server was started'
    fi
  fi
  tailnet="$(jq -r '.tailscale // "off"' "$(_rex_generation_file)" 2>/dev/null)" || tailnet=off
  if [ "$hold" = 1 ] || ! _rex_server_ready "${tailnet:-off}"; then
    while IFS=$'\t' read -r name after; do
      [ -z "$name" ] || rows+="$(printf 'held\t%s\t%s\t%s' \
        "$name" "$(jq -r '.workspace // ""' "$dir/$name.json")" "$why")"$'\n'
    done <<<"$due"
    printf '%s' "$rows"; _rex_owed_note "$rows"
    return 0
  fi
  if [ "$_REX_STARTED" = 1 ]; then
    if ! live="$(_rex_live_generation)" || ! _rex_generation_commit "$_REX_STATUS" "$live"; then
      while IFS=$'\t' read -r name after; do
        [ -z "$name" ] || rows+="$(printf 'held\t%s\t%s\tthe new Rex server generation could not be recorded, so nothing was resumed' \
          "$name" "$(jq -r '.workspace // ""' "$dir/$name.json")")"$'\n'
      done <<<"$due"
      printf '%s' "$rows"; _rex_owed_note "$rows"
      return 0
    fi
  fi
  while IFS=$'\t' read -r name after; do
    [ -n "$name" ] || continue
    rows+="$(_rex_resume_retry "$name" "$dir/$name.json" "$after")"$'\n'
  done <<<"$due"
  rows="$(_rex_resume_confirm "$rows")"
  printf '%s\n' "$rows"
  if [ "$_REX_STARTED" = 1 ]; then
    while IFS=$'\t' read -r name after; do
      [ -z "$name" ] || shells+="$name"$'\t'"$dir/$name.json"$'\n'
    done <<<"$due"
    _rex_close_restored_shells <<<"$shells"
  fi
  _rex_owed_note "$rows"
}

# THE LAST SERVER'S LAUNCHES ARE ALL GONE: no managed launch is live, and at
# least one recorded live under that server is dead with its receipt still
# that launch. A reboot, or a server that ended and that nothing started
# again. A live launch means a server is running that this client cannot
# reach - nothing is started then. rc 2 when a receipt is unreadable.
_rex_generation_orphaned() { # <generation-json>
  local live name pid start f n=0
  live="$(_rex_live_generation)" || return 2
  [ "$(jq 'length' <<<"$live")" = 0 ] || return 1
  while IFS=$'\t' read -r name pid start; do
    [ -n "$name" ] || continue
    f="$(_rex_file "$name")"
    [ -f "$f" ] || continue
    [ "$(jq -r '.pid | tostring' "$f")" = "$pid" ] && [ "$(jq -r '.pid_start' "$f")" = "$start" ] || continue
    n=$((n + 1))
  done < <(jq -r '.live[]? | [.name, (.pid | tostring), .pid_start] | @tsv' <<<"$1")
  [ "$n" -gt 0 ]
}

# A REBOOT IS NOT A REX RESTART: "boot" when the box started after the old
# generation was last observed (a tick commits it every few minutes), else
# nothing. CEL_REX_BTIME pins the boot time under the suite.
_rex_restart_cause() { # <old-generation-json>
  local seen boot
  seen="$(jq -r '.observed_at // "" | if . == "" then empty else (fromdateiso8601? // empty) end' <<<"$1" 2>/dev/null)"
  if [ -n "${CEL_TESTING:-}" ] && [ -n "${CEL_REX_BTIME:-}" ]; then boot="$CEL_REX_BTIME"
  else boot="$(awk '$1 == "btime" { print $2 }' /proc/stat 2>/dev/null)"; fi
  [[ "$seen" =~ ^[0-9]+$ ]] && [[ "$boot" =~ ^[0-9]+$ ]] && [ "$boot" -gt "$seen" ] && printf boot
  return 0
}

# THE SAFETY NET, for restarts nobody announced. Prints nothing unless the
# server instance changed since the last tick; then a header row
# "generation\t<old>\t<new>[\tboot]" and the restore's rows (boot: the box
# itself restarted). The first observation has no previous generation to
# compare with.
# NO ANSWERING SERVER is no evidence of a restart (and asking with autostart
# would start one) - unless every launch the last server ran is dead (a
# reboot that nothing started Rex after): then the restore starts a server
# before it resumes them, under the header "generation\t<old>\t-[\tboot]".
# With no change, the resumes still owed are retried when due, under the
# header "owed\t<instance|->\t-".
rex_generation_tick() {
  local status cur now prev old out rc=0 cause
  local -A seen_pass=()
  [ -d "$(_rex_state)" ] && command -v "${CEL_REX_BIN:-rex}" >/dev/null 2>&1 || return 0
  _rex_generation_lock || return 0
  _rex_follow_receipts seen_pass
  prev="$(jq -c 'select(type == "object" and (.instance | type) == "string" and (.live | type) == "array")' \
    "$(_rex_generation_file)" 2>/dev/null || true)"
  old="$(jq -r '.instance // ""' <<<"${prev:-null}")"
  if ! status="$(_rex_server_status)"; then
    if [ -n "$prev" ]; then _rex_generation_orphaned "$prev" || rc=$?; else rc=1; fi
    case "$rc" in
      0)
        cause="$(_rex_restart_cause "$prev")"
        printf 'generation\t%s\t-%s\n' "$old" "${cause:+$'\t'$cause}"
        jq -r '.live[] | [.name, (.pid | tostring), .pid_start] | @tsv' <<<"$prev" | _rex_restore "$prev" ;;
      2) _rex_generation_unlock; return 2 ;;
      *)
        out="$(_rex_resume_owed)"
        [ -z "$out" ] || printf 'owed\t-\t-\n%s\n' "$out" ;;
    esac
    _rex_generation_unlock
    return 0
  fi
  cur="$(jq -r .instance_id <<<"$status")"
  if ! now="$(_rex_live_generation)"; then _rex_generation_unlock; return 2; fi
  if [ -z "$prev" ] || [ "$old" = "$cur" ]; then
    _rex_generation_commit "$status" "$now" || { _rex_generation_unlock; return 1; }
    out="$(_rex_resume_owed)"
    [ -z "$out" ] || printf 'owed\t%s\t-\n%s\n' "$cur" "$out"
    _rex_sweep_sandbox_windows seen_pass
    _rex_sweep_sessions seen_pass
    _rex_generation_unlock; return 0
  fi
  cause="$(_rex_restart_cause "$prev")"
  printf 'generation\t%s\t%s%s\n' "$old" "$cur" "${cause:+$'\t'$cause}"
  jq -r '.live[] | [.name, (.pid | tostring), .pid_start] | @tsv' <<<"$prev" | _rex_restore "$prev"
  _rex_generation_unlock
}

# ── keeping Rex current ──────────────────────────────────────────────────────
# The rex package comes from pkgs.superlogical.com, which unattended-upgrades
# does not cover, and upgrading it under live sessions killed every Rex agent
# once. rex_upgrade_round is the managed path: only when apt offers a NEWER rex
# from that origin, only when every live managed Rex agent is idle and can be
# resumed canonically (else the round is skipped and retried later - a busy
# agent is never restarted), it records them, upgrades, restarts the server if
# the package did not, resumes each one in its saved session and checks it is
# alive. The steward runs a round at most every 30 minutes.
#
# AN OWNER'S ORDER TO UPGRADE NOW (`cel agent rex-upgrade --force`, which
# runs the round with CEL_REX_UPGRADE_FORCE=1) skips two checks and nothing
# else: it does not wait for busy agents (each is resumed in its saved
# session, mid-turn work and all) and live reviewers do not block it (the
# restore relaunches the reviewers of still-open PRs fresh, with a brief).
# An agent that cannot be resumed, a session Celestial does not manage, an
# unreadable receipt or session list still refuse it. It is the owner's alone,
# from the owner's own terminal: a round asked for by an agent - any mark of
# an agent's launch on it or a process above it (cel_agent_marked, the rule
# `cel inbox --for` applies) - forces nothing and changes nothing, and the
# guard refuses an agent's line that asks (lib/guard.sh
# _guard_rex_upgrade_force). The limit is that rule's: a same-user process
# that sheds every mark and detaches from its launch looks like a person.
#
# Seams for tests; the real ones touch apt, sudo and systemd, so a suite that
# forgot to replace one finds no candidate and changes nothing on the box.
_rex_apt_policy() { [ -n "${CEL_TESTING:-}" ] || LC_ALL=C apt-cache policy rex 2>/dev/null; }
_rex_apt_upgrade() { # <exact vetted version>
  [ -z "${CEL_TESTING:-}" ] || { echo 'refusing a real apt upgrade under tests' >&2; return 1; }
  [ -n "${1:-}" ] || return 1
  ( _rex_close_leases
    exec sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install --only-upgrade -y -q "rex=$1" ) </dev/null
}
_rex_server_stop() {
  [ -z "${CEL_TESTING:-}" ] || [ -n "${CEL_REX_BIN:-}" ] || return 1
  _rex_cli --autostart=false server stop </dev/null
}
# The box's extra Rex listeners: config.yaml `rex.extra_listen:`, a list of
# Rex endpoints (e.g. tailnet://:7878, the host tailscaled's own addresses),
# each passed to every server cel starts as --extra-listen. Each must be one
# endpoint word - scheme://..., no spaces, quotes or shell characters - since
# it is handed to a command line. -> one endpoint per line; rc 1, with a
# plain line on stderr, when the key is not such a list.
_REX_ENDPOINT_RE='^[a-z][a-z0-9+.-]*://[][A-Za-z0-9._~:/@%+=,-]+$'
rex_extra_listen() {
  local json item f
  f="$(cel_config_file)"
  json="$(cel_config_get_json rex extra_listen)" || { echo "Rex server start refused: $f is unreadable, so rex.extra_listen is unknown" >&2; return 1; }
  [ -n "$json" ] || return 0
  local -a eps=()
  while IFS= read -r item; do
    case "$item" in
      '!list') echo "Rex server start refused: rex.extra_listen in $f must be a list of Rex endpoints" >&2; return 1 ;;
      '='*) [[ "${item#=}" =~ $_REX_ENDPOINT_RE ]] && { eps+=("${item#=}"); continue; } ;;
    esac
    echo "Rex server start refused: rex.extra_listen in $f has ${item#?}, which is not one Rex endpoint (scheme://..., no spaces or shell characters)" >&2
    return 1
  done < <(jq -r 'if type != "array" then "!list" else .[] | if type == "string" and (test("\n") | not) then "=" + . else "!" + tojson end end' <<<"$json")
  [ "${#eps[@]}" = 0 ] || printf '%s\n' "${eps[@]}"
}
# A persistent server (not --exit-empty, unlike client autostart), serving the
# tailnet when the old one did and on every rex.extra_listen endpoint, in its
# own transient scope - never the caller's cgroup: a server started from the
# steward's oneshot unit would be killed when the tick ends.
# OOMPolicy=continue: an out-of-memory kill of a process in the scope is that
# one process, never a stop of the scope (the default for a scope), which ends
# the server and every session with it. Every server cel starts is started
# from these words. rc 1 when rex.extra_listen refuses it.
_rex_server_start_argv() { # <tailscale-state-before> -> one word per line
  local -a flags=()
  local eps ep
  eps="$(rex_extra_listen)" || return 1
  [ "${1:-}" != running ] || flags=(--tailscale)
  while IFS= read -r ep; do [ -z "$ep" ] || flags+=(--extra-listen "$ep"); done <<<"$eps"
  local want
  want="$(_rex_log_level_wanted)" || want=keep
  if [ "$want" = warn ]; then
    if _rex_binary_has_log_level "${CEL_REX_BIN:-rex}" start; then flags+=(--log-level "$REX_LOG_LEVEL")
    else echo "Rex's log level: ${CEL_REX_BIN:-rex} has no --log-level, so the server starts without it" >&2; fi
  fi
  printf '%s\n' systemd-run --user --scope --quiet --collect --unit "cel-rex-server-$(date +%s)" \
    -p OOMPolicy=continue -- "${CEL_REX_BIN:-rex}" server start ${flags[@]+"${flags[@]}"}
}
_rex_server_start() { # <tailscale-state-before>
  [ -z "${CEL_TESTING:-}" ] || return 1
  cel_suite_fence "${CEL_REX_BIN:-rex}" || return 1
  local words
  words="$(_rex_server_start_argv "${1:-}")" || return 1
  local -a argv=()
  mapfile -t argv <<<"$words"
  ( _rex_close_leases
    exec "${argv[@]}" ) </dev/null
}

# ── Rex's log level (b253) ───────────────────────────────────────────────────
# Rex writes one INFO line per control request - about 280 a second on the box,
# nearly all block.method - and a systemd unit's stderr reaches syslog, which
# grew about 10 GB a day. cel asks for warnings and errors only: `--log-level
# warn` on every server it starts (_rex_server_start_argv) and on the owner's
# unit. Rex reads the level at its start only, so the unit's setting waits for
# the next Rex restart (the managed upgrade, or core's), which ends every
# session; nothing here restarts it.
#
# Rex reads no environment variable or config key for the level, so the unit's
# ExecStart is the only place. The owner's drop-in is edited in place: the
# command keeps every argument, the file keeps every other line, a line that
# already names --log-level is left as it is, and the file is copied first under
# the cel state folder. A unit whose command is only the package's gets cel's
# own drop-in instead. Anything else - several commands, a server that is not
# `rex server run`, quoting - is refused and named, untouched. A second run
# changes nothing.
REX_LOG_LEVEL=warn
_rex_unit_dir() { printf '%s/rex.service.d' "${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}"; }
# The unit file systemd really loads for rex.service (its FragmentPath: a full
# override in ~/.config or /etc replaces the package's). rc 1 when systemctl
# does not answer or names none: cel then changes nothing.
_rex_loaded_unit() {
  have systemctl || return 1
  # An empty answer with rc 0 is no unit at all (rc 1 is no answer).
  systemctl --user show rex.service -p FragmentPath --value 2>/dev/null
}
_rex_unit_copies() { printf '%s/cel/rex-unit' "${XDG_STATE_HOME:-$HOME/.local/state}"; }
# The effective command of one unit file: the uncommented ExecStart= lines after
# its last empty reset, as "<line number>\t<whole line>" (systemd's own rule).
_rex_unit_effective() {
  awk '
    /^[[:space:]]*ExecStart[[:space:]]*=/ {
      v = $0; sub(/^[^=]*=[ \t]*/, "", v); sub(/[ \t]+$/, "", v)
      if (v == "") n = 0; else { n++; cmd[n] = NR "\t" $0 }
    }
    END { for (i = 1; i <= n; i++) print cmd[i] }' "$1"
}
_rex_is_server_run() { [[ "$1" =~ ^([^[:space:]]*/)?rex[[:space:]]+server[[:space:]]+run([[:space:]]|$) ]]; }
_rex_has_log_level() { [[ "$1" =~ (^|[[:space:]])--log-level([[:space:]=]|$) ]]; }
# Whether the binary names --log-level in its own help (within 3 seconds): an
# older rex refuses the flag, so cel never writes it into a command that binary
# runs. A binary that does not answer in time does not name it.
# rc 0 only when the binary answers its help and the help does not name the flag; no answer proves nothing.
_rex_binary_lacks_log_level() { # <binary>
  local out
  if [ -n "${CEL_TESTING:-}" ] && [ "$1" != "${CEL_REX_BIN:-}" ]; then return 1; fi
  out="$(/usr/bin/timeout 3 "$1" server run --help 2>/dev/null || true)"
  [ -n "$out" ] && ! grep -q -- '--log-level' <<<"$out"
}
_rex_binary_has_log_level() { # <binary> <run|start>
  local out
  # Under the suite only the stand-in named by CEL_REX_BIN is ever run.
  if [ -n "${CEL_TESTING:-}" ] && [ "$1" != "${CEL_REX_BIN:-}" ]; then return 1; fi
  out="$(/usr/bin/timeout 3 "$1" server "$2" --help 2>&1 || true)"
  grep -q -- '--log-level' <<<"$out"
}
# The box config's rex.log_level: warn (the default: cel writes and passes
# --log-level warn) or keep (cel neither writes nor passes it, so the owner's
# own level stands). Anything else, or a config that cannot be read, is rc 1
# with the reason on stderr.
_rex_log_level_wanted() {
  local json v
  json="$(cel_config_get_json rex log_level)" || { echo "Rex's log level: the box config cannot be read, so rex.log_level is unknown" >&2; return 1; }
  [ -n "$json" ] || { printf 'warn'; return 0; }
  v="$(jq -r . <<<"$json" 2>/dev/null)" || v=""
  case "$v" in
    warn|keep) printf '%s' "$v" ;;
    *) echo "Rex's log level: rex.log_level in $(cel_config_file) must be warn or keep, not $json" >&2; return 1 ;;
  esac
}
_rex_log_refuse() { c_warn "Rex's log level: $* - left as it was"; }
# The --log-level a command line names (one argument per line on stdin), info when none.
_rex_cmdline_log_level() {
  awk 'prev == "--log-level" { lv = $0; prev = ""; next } /^--log-level=/ { lv = substr($0, 13); prev = ""; next } { prev = $0 } END { print (lv == "" ? "info" : lv) }'
}
# The running server's command line, one argument per line; rc 1 when unreadable.
_rex_server_cmdline() { # <pid>
  [ -r "/proc/$1/cmdline" ] || return 1
  tr '\0' '\n' < "/proc/$1/cmdline"
}
# Writes the log level into the owner's Rex unit (or cel's own drop-in beside a
# package-only unit). --dry-run prints exactly what would change, as a diff, and
# writes nothing. Quiet when the unit already has the setting. rc 1 when it
# refuses or cannot write; a failed daemon-reload puts the file back as it was.
# Writes the log level into the owner's Rex unit, under a lock on the state
# folder: two runs at once never both read the line before either writes it.
rex_log_level_units() { # [--dry-run]
  local lock rc=0
  lock="$(_rex_unit_copies).lock"
  mkdir -p "${lock%/*}" 2>/dev/null || { _rex_log_refuse "cannot create ${lock%/*}"; return 1; }
  ( flock -w 30 9 || { _rex_log_refuse "another cel is changing the Rex unit; try again"; exit 1; }
    _rex_log_level_units "$@" || { rc=$?; _rex_log_level_withdraw "$@"; exit "$rc"; } ) 9>"$lock" || rc=$?
  return "$rc"
}
# A REFUSAL LEAVES NOTHING OF CEL'S IN FORCE. cel's own drop-in holds the command as it was when cel wrote it, and
# overrides the unit. Once cel cannot tell what Rex should run (a wrapped or quoted command, a rex without the flag,
# ...), a drop-in from an earlier run would keep the old command, and the owner's arguments would be lost, or Rex
# would not start, at its next restart. So it goes; the owner's own command then runs as he wrote it. Only a plain
# file with cel's own first line is removed.
_rex_log_level_withdraw() { # [--dry-run]
  local ours; ours="$(_rex_unit_dir)/00-cel-log-level.conf"
  [ -f "$ours" ] && [ ! -L "$ours" ] || return 0
  [[ "$(head -n 1 "$ours" 2>/dev/null)" == "# Written by cel (b253)"* ]] || return 0
  if [ "${1:-}" = --dry-run ]; then echo "would remove $ours (cel's own drop-in: the unit's own command takes over)"; return 0; fi
  rm -f "$ours" || { c_warn "Rex's log level: cannot remove $ours, which holds an older command - remove it by hand before Rex restarts"; return 0; }
  if have systemctl && ! systemctl --user daemon-reload >/dev/null 2>&1; then
    c_warn "Rex's log level: removed cel's own drop-in $ours, but systemd did not reload: it keeps the old command until it does - run systemctl --user daemon-reload before Rex restarts"
    return 0
  fi
  c_warn "Rex's log level: removed cel's own drop-in $ours, so the unit's own command runs as it is written"
}
# Records a file before a change, so a failed reload puts it back. An absent
# file is recorded as absent and removed again on undo.
_rex_txn_snap() { # <file>
  local f="$1" bak=""
  if [ -e "$f" ]; then
    mkdir -p "$(_rex_unit_copies)" || return 1
    bak="$(_rex_unit_copies)/${f##*/}.$(date +%s).$$.$RANDOM.bak"
    cp -p "$f" "$bak" || return 1
  fi
  tfile+=("$f"); tbak+=("$bak")
}
_rex_txn_undo() {
  local i
  for i in "${!tfile[@]}"; do
    if [ -n "${tbak[$i]}" ]; then cp -p "${tbak[$i]}" "${tfile[$i]}" || true
    else rm -f "${tfile[$i]}"; fi
  done
}
# THE ONE RULE. cel's own drop-in is never an input. Each run works out the
# command that would run WITHOUT it - the owner's drop-in when he has one, else
# the unit systemd loads (FragmentPath) - decides what should be on disk, and
# makes the disk match: the flag on the owner's line; cel's own drop-in with that
# command and the flag; or nothing (rex.log_level keep, or a command that already
# names a level, in which case cel's drop-in goes). Quiet when the disk already
# matches. A refusal changes nothing of the owner's, and cel's own drop-in goes
# (_rex_log_level_withdraw).
_rex_log_level_units() { # [--dry-run]
  local dry=0 dir ours f loaded bfile bsrc bline bcmd bin want line newline tmp body
  local ours_now="" owner_change=0 ours_must_be=0 ours_must_go=0 desired verb
  local -a owners=() effl=() tfile=() tbak=()
  [ "${1:-}" = --dry-run ] && dry=1
  # Under the suite only a fixture unit folder (CEL_SYSTEMD_DIR) is touched.
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_SYSTEMD_DIR:-}" ]; then return 0; fi
  want="$(_rex_log_level_wanted)" || return 1
  dir="$(_rex_unit_dir)"; ours="$dir/00-cel-log-level.conf"
  # A linked folder or drop-in is never followed: cel names it and changes nothing.
  [ -L "$dir" ] && { _rex_log_refuse "$dir is a link"; return 1; }
  for f in "$dir"/*.conf; do
    [ -L "$f" ] && { _rex_log_refuse "$f is a link, so cel leaves it and the unit as they are"; return 1; }
  done

  # The command that would run without cel's own drop-in.
  for f in "$dir"/*.conf; do
    [ -f "$f" ] || continue
    [ "$f" = "$ours" ] && continue
    [ -z "$(_rex_unit_effective "$f")" ] || owners+=("$f")
  done
  if [ "${#owners[@]}" -gt 1 ]; then
    _rex_log_refuse "${#owners[@]} drop-ins set ExecStart (${owners[*]}), so cel cannot tell which command Rex runs"; return 1
  fi
  if have systemctl; then
    loaded="$(systemctl --user show rex.service -p DropInPaths --value 2>/dev/null || true)"
    for f in $loaded; do
      [ "${f%/*}" = "$dir" ] && continue
      if [ -f "$f" ] && [ -n "$(_rex_unit_effective "$f")" ]; then
        _rex_log_refuse "the manager loads another ExecStart from $f"; return 1
      fi
    done
  fi
  if [ "${#owners[@]}" = 1 ]; then
    bfile="${owners[0]}"; bsrc=owner
  else
    bfile="$(_rex_loaded_unit)" || { _rex_log_refuse "systemctl --user does not say which unit Rex loads (FragmentPath), so the unit is left as it is"; return 1; }
    # no rex.service at all: nothing to set, and nothing to say unless a drop-in of cel's is left over
    [ -n "$bfile" ] || { _rex_log_level_withdraw "$@"; return 0; }
    [ -f "$bfile" ] || { _rex_log_refuse "$bfile, the unit Rex loads, is not a file"; return 1; }
    bsrc=unit
  fi
  effl=()
  mapfile -t effl < <(_rex_unit_effective "$bfile")
  [ "${#effl[@]}" = 1 ] || { _rex_log_refuse "$bfile has ${#effl[@]} ExecStart commands after its reset; cel changes a unit with exactly one"; return 1; }
  bline="${effl[0]%%$'\t'*}"; bcmd="${effl[0]#*$'\t'}"; bcmd="${bcmd#*=}"
  bcmd="${bcmd#"${bcmd%%[![:space:]]*}"}"; bcmd="${bcmd%"${bcmd##*[![:space:]]}"}"
  if ! _rex_is_server_run "$bcmd" || [[ "$bcmd" == *[\"\']* || "$bcmd" == *\\ || "$bcmd" == *";"* ]]; then
    _rex_log_refuse "the command is not one plain 'rex server run' line ($bcmd)"; return 1
  fi

  # What should be on disk.
  # A line that names a level is left as it is, whoever wrote it. When the rex it runs answers and does not know the
  # flag, that line keeps Rex from starting: only the owner may change it, so it is named every time.
  if _rex_has_log_level "$bcmd" && _rex_binary_lacks_log_level "${bcmd%% *}"; then
    c_warn "Rex's log level: $bfile starts ${bcmd%% *} with --log-level, which that rex does not know, so Rex would not start - take --log-level out of that line"
  fi
  if _rex_has_log_level "$bcmd" || [ "$want" = keep ]; then desired=none
  elif [ "$bsrc" = owner ]; then desired=owner
  else desired=unit
  fi
  bin="${bcmd%% *}"
  if [ "$desired" != none ] && ! _rex_binary_has_log_level "$bin" run; then
    _rex_log_refuse "$bin (the unit's rex) does not name --log-level in server run --help, so the unit is left as it is"; return 1
  fi
  body="$(printf '%s\n' "# Written by cel (b253): Rex logs warnings and errors only, so its per-request INFO lines stay out of syslog." '[Service]' 'ExecStart=' "ExecStart=$bcmd --log-level $REX_LOG_LEVEL")"
  [ -f "$ours" ] && ours_now="$(cat "$ours")"
  [ "$desired" = unit ] && [ "$ours_now" != "$body" ] && ours_must_be=1
  [ "$desired" != unit ] && [ -e "$ours" ] && ours_must_go=1
  [ "$desired" = owner ] && owner_change=1
  if [ "$owner_change" = 0 ] && [ "$ours_must_be" = 0 ] && [ "$ours_must_go" = 0 ]; then
    [ "$dry" = 1 ] && { if [ "$want" = keep ]; then echo "would change nothing: rex.log_level is keep"; else echo "would change nothing: the unit already names --log-level $(_rex_cmdline_log_level < <([ "$desired" = unit ] && echo "--log-level=$REX_LOG_LEVEL" || tr ' ' '\n' <<<"$bcmd"))"; fi; }
    return 0
  fi

  if [ "$dry" = 1 ]; then
    if [ "$owner_change" = 1 ]; then
      line="$(sed -n "${bline}p" "$bfile")"; newline="$line --log-level $REX_LOG_LEVEL"
      tmp="$(mktemp)" || return 1
      NEW="$newline" LN="$bline" awk '{ if (NR == ENVIRON["LN"]) print ENVIRON["NEW"]; else print }' "$bfile" > "$tmp"
      echo "would edit $bfile (line $bline; nothing else changes):"
      diff -u "$bfile" "$tmp" | tail -n +3 || true
      rm -f "$tmp"
      echo "would keep a copy of the file under $(_rex_unit_copies)"
    fi
    [ "$ours_must_go" = 1 ] && echo "would remove $ours (cel's own drop-in: the unit's own command takes over)"
    if [ "$ours_must_be" = 1 ]; then
      verb=rewrite; [ -e "$ours" ] || verb=create
      echo "would $verb $ours:"; printf '%s\n' "$body" | sed 's/^/+/'
    fi
    return 0
  fi

  mkdir -p "$dir" || return 1
  if [ "$owner_change" = 1 ]; then
    _rex_txn_snap "$bfile" || { _rex_log_refuse "cannot copy $bfile"; return 1; }
    line="$(sed -n "${bline}p" "$bfile")"; newline="$line --log-level $REX_LOG_LEVEL"
    tmp="$(mktemp "$bfile.XXXXXX")" || { _rex_txn_undo; return 1; }
    NEW="$newline" LN="$bline" awk '{ if (NR == ENVIRON["LN"]) print ENVIRON["NEW"]; else print }' "$bfile" > "$tmp" \
      && chmod --reference="$bfile" "$tmp" && mv -f "$tmp" "$bfile" || { rm -f "$tmp"; _rex_txn_undo; _rex_log_refuse "cannot write $bfile"; return 1; }
  fi
  if [ "$ours_must_go" = 1 ] || [ "$ours_must_be" = 1 ]; then
    _rex_txn_snap "$ours" || { _rex_txn_undo; _rex_log_refuse "cannot copy $ours"; return 1; }
  fi
  if [ "$ours_must_go" = 1 ]; then rm -f "$ours" || { _rex_txn_undo; return 1; }; fi
  if [ "$ours_must_be" = 1 ]; then
    tmp="$(mktemp "$dir/.cel-log-level.XXXXXX")" || { _rex_txn_undo; return 1; }
    printf '%s\n' "$body" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$ours" || { rm -f "$tmp"; _rex_txn_undo; _rex_log_refuse "cannot write $ours"; return 1; }
  fi
  if have systemctl && ! systemctl --user daemon-reload >/dev/null 2>&1; then
    _rex_txn_undo
    have systemctl && systemctl --user daemon-reload >/dev/null 2>&1 || true
    _rex_log_refuse "systemctl --user daemon-reload failed, so the unit files were put back as they were"
    return 1
  fi
  if [ "$owner_change" = 1 ]; then
    c_ok "Rex's log level: $bfile now runs rex server run with --log-level $REX_LOG_LEVEL (a copy of the file as it was is in $(_rex_unit_copies))"
  elif [ "$ours_must_be" = 1 ]; then
    c_ok "Rex's log level: $ours runs $bcmd with --log-level $REX_LOG_LEVEL"
  else
    c_ok "Rex's log level: removed cel's own drop-in $ours; the unit's own command runs as it did"
  fi
  c_warn "Rex reads the level at its next start, so the running server keeps logging at info until then; the managed Rex upgrade or core's restart applies it and ends every Rex session. Nothing here restarts it."
  return 0
}

_REX_ORIGIN=pkgs.superlogical.com

# -> "<installed>\t<candidate>\t<origin-ok 0|1>" from apt's policy. The
# candidate counts only when one of its sources is https on exactly the
# origin host - never a host that merely contains the name.
_rex_policy_versions() {
  _rex_apt_policy | awk -v origin="$_REX_ORIGIN" '
    $1 == "Installed:" { inst = $2; next }
    $1 == "Candidate:" { cand = $2; next }
    /^ (\*\*\*)? +[^ ]+ +-?[0-9]+$/ { v = ($1 == "***") ? $2 : $1; next }
    $1 ~ /^-?[0-9]+$/ && $2 ~ /^https:\/\// {
      host = substr($2, 9); sub(/\/.*/, "", host)
      if (v == cand && host == origin) ok = 1
    }
    END { printf "%s\t%s\t%d\n", inst, cand, ok + 0 }'
}

# -> "<installed>\t<candidate>" when apt offers a newer rex from its own origin.
rex_upgrade_candidate() {
  local inst cand ok
  IFS=$'\t' read -r inst cand ok < <(_rex_policy_versions) || return 1
  [ -n "$inst" ] && [ "$inst" != "(none)" ] && [ -n "$cand" ] && [ "$cand" != "(none)" ] || return 1
  [ "$ok" = 1 ] && dpkg --compare-versions "$cand" gt "$inst" || return 1
  printf '%s\t%s\n' "$inst" "$cand"
}

# Every live managed Rex launch, with what the upgrade needs to know about it.
# Sets _REX_PLAN (TSV name/pid/pid-start), _REX_BUSY (names not idle),
# _REX_HELD ("name: why" for launches that could not be resumed),
# _REX_REVIEWERS (live reviewers: never resumed, so a restart would end their
# runtime; the restore relaunches those of open PRs fresh) and _REX_FOREIGN
# (sessions on the server that are neither a live managed launch's nor a recorded
# product session: a server stop would end them, and nothing would bring them
# back). rc 1 when a receipt is unreadable, 2 when the server's session list is.
_rex_upgrade_plan() {
  local f name status veto managed='' j sid stop
  _REX_PLAN=""; _REX_BUSY=""; _REX_HELD=""; _REX_REVIEWERS=""; _REX_FOREIGN=""
  for f in "$(_rex_state)"/*.json; do
    [ -f "$f" ] || continue
    _rex_receipt_valid "$f" || return 1
    _rex_live "$f" || continue
    name="$(basename "$f" .json)"
    sid="$(jq -r '.sandbox // empty' "$f")"; stop=''
    if [ -n "$sid" ]; then
      stop="$(_rex_sandbox_row "$sid" | jq -r --arg n "$name" 'select(.agent == $n) | .idle_stop // empty')" || stop=''
    fi
    # Keep it in the snapshot for restored-shell cleanup. Restore still checks
    # the normal veto: only mail or an attach may wake a stopped sandbox.
    if [ -n "$stop" ]; then status="$stop"; veto=''
    else status="$(jq -r '.agent_status // "unknown"' "$f")"; veto="$(_rex_resume_veto "$f")"; fi
    [ "$status" = idle ] || [ "$status" = error ] || _REX_BUSY+="${_REX_BUSY:+, }$name ($status)"
    if [ -n "$veto" ] && [ "$(jq -r '.role // ""' "$f")" = reviewer ]; then
      _REX_REVIEWERS+="${_REX_REVIEWERS:+, }$name (would be lost; retires when its PR merges)"
    elif [ -n "$veto" ]; then
      _REX_HELD+="${_REX_HELD:+; }$name: $(_rex_one_line <<<"$veto")"
    fi
    _REX_PLAN+="$(jq -r --arg n "$name" '[$n, (.pid | tostring), .pid_start] | @tsv' "$f")"$'\n'
    managed+="$(jq -r '.rex_session // ""' "$f")"$'\n'
  done
  # A recorded product session is the product's, whether or not a live agent is in it.
  managed+="$(rex_product_session_ids)"$'\n'
  # No server answering has no sessions to end.
  _rex_server_status >/dev/null || return 0
  j="$(_rex_cli --autostart=false ls --json 2>/dev/null)" || return 2
  _REX_FOREIGN="$(jq -r --arg m "$managed" '($m | split("\n") | map(select(length > 0))) as $ids
    | [(.sessions? // .)[] | select(.session_id as $s | $ids | any(. == $s) | not)
       | "\(.label // "unlabelled") (\(.session_id))"] | sort | join(", ")' <<<"$j" 2>/dev/null)" || return 2
}

_rex_wait_instance() { # <instance-to-leave|""> <present 0|1> -> instance; bounded
  local i id
  for ((i = 0; i < ${CEL_REX_SERVER_WAIT_TENTHS:-300}; i++)); do
    id="$(_rex_server_instance || true)"
    if [ "$2" = 1 ] && [ -n "$id" ] && [ "$id" != "$1" ]; then printf '%s' "$id"; return 0; fi
    if [ "$2" = 0 ] && [ -z "$id" ]; then return 0; fi
    sleep 0.1
  done
  return 1
}

# One round. Output, first line:
#   (nothing)                      no newer rex from its origin
#   waiting\t<candidate>\t<why>\t<code>
#                                  skipped; the next round retries. <code> says
#                                  how far the round got, for code to act on
#                                  (the <why> is for people and may be reworded):
#                                    precheck   another server change held the
#                                               lock; no blocking check ran
#                                    busy       every blocking check passed; an
#                                               agent stayed busy
#                                    admission  every blocking check passed;
#                                               launch admission was not had
#                                    rechecked  the re-check under admission
#                                               found something changed
#                                    record     every check passed; the agents
#                                               to restore could not be recorded
#   blocked\t<candidate>\t<why>[\t<code>]
#                                  skipped until a person acts (an agent that could
#                                  not be resumed, a session Celestial does not
#                                  manage, an unreadable receipt or session list).
#                                  <code> "reviewers": live reviewers are all that
#                                  is in the way - each retires when its PR merges
#   failed\t<candidate>\t<why>     apt did not install it; nothing was stopped
#   upgraded\t<from>\t<to>\t<who restarted the server>[\t<forced>]
#                                  <forced>: an owner's --force went past these
#                                  busy agents and live reviewers
# then, after an upgrade, the restore's server and agent rows (see above).
rex_upgrade_round() {
  local versions inst cand old cur restarted out rc=0 deadline lock force=0 forced="" role
  command -v "${CEL_REX_BIN:-rex}" >/dev/null 2>&1 || return 0
  versions="$(rex_upgrade_candidate)" || return 0
  IFS=$'\t' read -r inst cand <<<"$versions"
  # Read once, and never handed down: the agents this round relaunches
  # inherit its environment.
  [ "${CEL_REX_UPGRADE_FORCE:-}" != 1 ] || force=1
  unset CEL_REX_UPGRADE_FORCE
  if [ "$force" = 1 ]; then
    role="$(cel_agent_marked)" || role=""
    if [ -n "$role" ]; then
      printf 'waiting\t%s\t--force is an owner'"'"'s order from the owner'"'"'s own terminal, and an agent (%s) asked for it - nothing was forced or changed\tprecheck\n' "$cand" "$role"
      return 0
    fi
  fi
  mkdir -p "$(_rex_state)"; chmod 700 "$(_rex_state)"
  if ! _rex_generation_lock; then
    printf 'waiting\t%s\tanother Rex server change is in progress\tprecheck\n' "$cand"; return 0
  fi
  # Nothing changes before every live agent is idle and resumable. Busy
  # agents get a bounded wait; an unresumable one skips the round at once.
  deadline=$((SECONDS + ${CEL_REX_UPGRADE_IDLE_SECS:-120}))
  local prc
  while :; do
    prc=0; _rex_upgrade_plan || prc=$?
    if [ "$prc" != 0 ]; then
      _rex_generation_unlock
      if [ "$prc" = 2 ]; then printf 'blocked\t%s\tthe Rex session list is unreadable - nothing was changed\n' "$cand"
      else printf 'blocked\t%s\ta Rex receipt is unreadable - nothing was changed\n' "$cand"; fi
      return 0
    fi
    if [ -n "$_REX_HELD" ]; then
      _rex_generation_unlock
      printf 'blocked\t%s\tthese Rex agents could not be resumed after a server restart: %s%s\n' "$cand" "$_REX_HELD" \
        "${_REX_REVIEWERS:+; and these live reviewers: $_REX_REVIEWERS}"; return 0
    fi
    # A server stop ends EVERY session, and only managed launches come back.
    if [ -n "$_REX_FOREIGN" ]; then
      _rex_generation_unlock
      printf 'blocked\t%s\tthe Rex server holds sessions Celestial does not manage, which a restart would end: %s%s\n' "$cand" "$_REX_FOREIGN" \
        "${_REX_REVIEWERS:+; and these live reviewers: $_REX_REVIEWERS}"; return 0
    fi
    # A live reviewer never resumes: a restart would end its review. Nothing a
    # person does sooner changes that, so the code says so (the steward says
    # it once, not again for every rex version that comes out meanwhile).
    if [ -n "$_REX_REVIEWERS" ] && [ "$force" = 0 ]; then
      _rex_generation_unlock
      printf 'blocked\t%s\ta restart would end these live reviewers: %s\treviewers\n' "$cand" "$_REX_REVIEWERS"; return 0
    fi
    [ -n "$_REX_BUSY" ] && [ "$force" = 0 ] || break
    if [ "$SECONDS" -ge "$deadline" ]; then
      _rex_generation_unlock
      printf 'waiting\t%s\tnot every Rex agent went idle within %ss: %s\tbusy\n' "$cand" "${CEL_REX_UPGRADE_IDLE_SECS:-120}" "$_REX_BUSY"; return 0
    fi
    sleep "${CEL_REX_UPGRADE_POLL_SECS:-10}"
  done
  # No Celestial launch may start between the last idle check and the stop.
  exec {lock}>>"$(_rex_state)/launch.lock" || { _rex_generation_unlock; printf 'waiting\t%s\tlaunch admission is unavailable\tadmission\n' "$cand"; return 0; }
  if ! flock -w 60 "$lock"; then
    exec {lock}>&-; _rex_generation_unlock
    printf 'waiting\t%s\tanother agent launch holds admission\tadmission\n' "$cand"; return 0
  fi
  local _RUN_ADMISSION_FD="$lock"
  if ! _rex_upgrade_plan || [ -n "$_REX_HELD$_REX_FOREIGN" ] || { [ "$force" = 0 ] && [ -n "$_REX_BUSY$_REX_REVIEWERS" ]; }; then
    exec {lock}>&-; _rex_generation_unlock
    if [ "$force" = 1 ]; then out="${_REX_HELD:-${_REX_FOREIGN:-unreadable inventory}}"
    else out="${_REX_BUSY:-${_REX_HELD:-${_REX_FOREIGN:-${_REX_REVIEWERS:-unreadable inventory}}}}"; fi
    printf 'waiting\t%s\tsomething changed at the last check: %s\trechecked\n' "$cand" "$out"; return 0
  fi
  if [ "$force" = 1 ] && [ -n "$_REX_BUSY$_REX_REVIEWERS" ]; then
    forced="forced by the owner past"
    [ -z "$_REX_BUSY" ] || forced+=" busy agents: $_REX_BUSY"
    [ -z "$_REX_REVIEWERS" ] || forced+="${_REX_BUSY:+;} live reviewers: ${_REX_REVIEWERS// (would be lost; retires when its PR merges)/}"
  fi
  local oldstatus oldrec=""
  oldstatus="$(_rex_server_status || true)"
  old="$(jq -r '.instance_id // ""' <<<"${oldstatus:-null}")"
  # RECORDED BEFORE ANYTHING CAN END THEM: these exact launches, and what the
  # server was (version, API revision, tailnet), are the generation to restore.
  # If this run dies part-way, the safety net finds them dead under whichever
  # server answers next and restores them itself.
  if [ -n "$oldstatus" ]; then
    _rex_generation_commit "$oldstatus" "$(printf '%s' "$_REX_PLAN" \
      | jq -Rcs '[split("\n")[] | select(length > 0) | split("\t") | {name: .[0], pid: (.[1] | tonumber), pid_start: .[2]}]')" \
      || { exec {lock}>&-; _rex_generation_unlock; printf 'waiting\t%s\tcould not record the Rex agents to restore\trecord\n' "$cand"; return 0; }
    oldrec="$(cat "$(_rex_generation_file)")"
  fi
  # Exactly the version vetted above, never whatever apt resolves by then.
  out="$(_rex_apt_upgrade "$cand" 2>&1)" || rc=$?
  IFS=$'\t' read -r cur _ _ < <(_rex_policy_versions)
  if [ "$rc" != 0 ] || [ "$cur" != "$cand" ]; then
    exec {lock}>&-; _rex_generation_unlock
    printf 'failed\t%s\tapt did not install it (exit %s, installed %s): %s\n' "$cand" "$rc" "${cur:-?}" \
      "$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -n 1 | _rex_one_line)"
    return 0
  fi
  # The package restarts only its system units; a per-user server keeps the
  # old binary until it is restarted, which is done here, never mid-turn, and
  # into a persistent server that serves the tailnet if the old one did. A
  # rex.extra_listen that refuses the new server's start leaves the old one
  # running rather than stopping it for a start that cannot happen.
  cur="$(_rex_server_instance || true)"
  local why=""
  if [ -n "$cur" ] && [ "$cur" != "$old" ]; then
    restarted="the server had already restarted"
  elif [ -n "$cur" ] && ! why="$(rex_extra_listen 2>&1 >/dev/null)"; then
    restarted="cel did not restart the server - $why"
  else
    restarted="cel restarted the server"
    if [ -n "$cur" ]; then
      _rex_server_stop >/dev/null 2>&1 || true
      _rex_wait_instance "$cur" 0 || true
    fi
    _rex_server_start "$(_rex_tailscale_of "${oldstatus:-null}")" >/dev/null 2>&1 || true
    _rex_wait_instance "$old" 1 >/dev/null || true
  fi
  exec {lock}>&-; unset _RUN_ADMISSION_FD
  [ -n "$oldrec" ] || oldrec='{}'
  printf 'upgraded\t%s\t%s\t%s%s\n' "$inst" "$cand" "$restarted" "${forced:+$'\t'$forced}"
  printf '%s' "$_REX_PLAN" | _rex_restore "$oldrec"
  _rex_generation_unlock
}

# AN AGENT'S CLASS (docs/sessions-herdr-and-rex.md "Agent classes"): how long
# it lives, read from what it is - its role, its name and the folder it stands
# in - so every row of `cel agent list` has one, Herdr's as well as Rex's:
#   core        core
#   product     a product's own agent, which keeps its resumable session: the
#               product agent (<product>-orch), its lead, and a lane the owner
#               started
#   long-lived  a recurring job's agent (docs/pipelines.md "Recurring jobs"),
#               lane job-<id>: its role, its folder and its memory file outlive
#               its jobs, and each job is a fresh session
#   one-time    an agent made for one piece of work and gone when it ends: a
#               pipeline step's (lane <run's 4 hex>-<step>-r<round>), a PR's
#               reviewer or QA agent, a team member, a direct pane
# A step's lane and a job's lane are told apart by name alone: these two
# patterns are the only definition (lib/pipeline.sh shuts down only the first).
CEL_STEP_LANE_RE='^[0-9a-f]{4}-[a-z0-9]+(-[a-z0-9]+)*-r[0-9]+$'
CEL_JOB_LANE_PREFIX=job-
_CEL_AGENT_CLASS_JQ='def agent_class:
  (((.cwd // "") | [capture("/\\.cel/solo/[^/]+/lane-(?<l>[^/]+)(/|$)").l] | first) // "") as $lane
  | (.role // "") as $r | (.name // "") as $n
  | if $r == "core" or $n == "core" then "core"
    elif $lane != "" then
      (if ($lane | test($step_lane)) then "one-time" elif ($lane | startswith($job_lane)) then "long-lived" else "product" end)
    elif $r == "solo" or $r == "orchestrator" or $r == "lead" or ($n | test("-(orch|lead)$")) then "product"
    else "one-time" end;'
# The roster (cel_agent_list) with each agent's class, through jq <filter>.
cel_agent_classed() { # <jq filter over the roster, agent_class defined>
  local roster
  roster="$(cel_agent_list)" || return 1
  jq "${@:2}" --arg step_lane "$CEL_STEP_LANE_RE" --arg job_lane "$CEL_JOB_LANE_PREFIX" \
    "$_CEL_AGENT_CLASS_JQ $1" <<<"$roster"
}

# The roster as `cel agent list --json --resources` gives it: the same rows as the plain list, each with what it
# costs the box and bills. memory_mb is its folder's whole process tree (PSS, RSS fallback), in whole megabytes and at
# least 1 when any memory is found; null when no process of its folder was found, and always null for a sandboxed
# agent (its box-side shells are not its memory); started is when its process began, in unix seconds; pool is the gateway pool its
# workspace bills (gateway.workspace_pools), null when none; pool_applied says whether that pool refuses anyone
# yet (cel gateway pools --apply). The plain list does none of these reads: every screen polls it.
# THE MODEL AN AGENT RUNS: the model named by the newest assistant message of its session file (the conversation it is
# in, so a switch shows), else the --model its launch was given (its receipt's relaunch line). Nothing when neither says.
_rex_session_model() { # session file -> its newest assistant message's model
  [ -f "$1" ] || return 0
  { tail -c 262144 "$1" 2>/dev/null | grep '"role":"assistant"' | grep -o '"model":"[^"]*"' | tail -1 | sed 's/^"model":"//; s/"$//'; } || true
}
# The model id without the gateway prefix a launch names it by (celgw/omp/, celgw/, omp/, gw/): every row shows the same bare id.
_rex_bare_model() { # <model> -> the bare id
  local m="$1"
  m="${m#celgw/omp/}"; m="${m#celgw/}"; m="${m#omp/}"; m="${m#gw/}"
  printf '%s' "$m"
}

cel_agent_enriched() {
  local roster pids names models wp st mem applied
  roster="$(cel_agent_list)" || return 1
  . "$CEL_ROOT/lib/memory.sh"
  . "$CEL_ROOT/lib/gateway.sh"
  . "$CEL_ROOT/lib/profiles.sh"
  mem_tree_snapshot
  mem="$(jq -r '[.result.agents[] | .cwd // empty] | unique[]' <<<"$roster" | while IFS= read -r d; do
    d="${d%/}"
    kb="$(printf '%s\n' "$MEM_SNAPSHOT" | awk -F'\t' -v d="$d" '$2 == d || index($2, d "/") == 1 { kb += $1; n++ } END { if (n) printf "%d", (kb > 0 && kb < 1024) ? 1 : kb / 1024 }')"
    if [ -n "$kb" ]; then jq -cn --arg d "$d" --argjson m "$kb" '{($d): $m}'; fi
  done | jq -cs 'add // {}')"
  mem_tree_snapshot_clear
  pids="$(jq -r '[.result.agents[] | .pid // empty | tostring] | join(",")' <<<"$roster")"
  st='{}'
  [ -n "$pids" ] && st="$(ps -o pid=,etimes= -p "$pids" 2>/dev/null | jq -Rsc --argjson now "$(date +%s)" 'split("\n") | map(select(length > 0) | split(" ") | map(select(length > 0)) | {key: .[0], value: ($now - (.[1] | tonumber))}) | from_entries')" || st='{}'
  names="$({ registry_names 2>/dev/null || true; } | while IFS= read -r n; do
    jq -cn --arg n "$n" --arg p "$(registry_path "$n")" '{($p): $n}'
  done | jq -cs 'add // {}')"
  # The model is the bare id: a gateway prefix a launch names (celgw/omp/, celgw/, omp/, gw/) is not part of it. Its source,
  # first that answers: the session's newest assistant message, the launch's --model, the first --sandbox-models id of a
  # sandboxed launch, then the model of the profile the launch named (a profile with no model of its own gives none).
  models="$(jq -r 'def arg($f): (.relaunch // []) as $a | ($a | index($f)) as $i | (if $i == null then "" else ($a[$i + 1] // "") end) | if . == "" then "-" else . end;
      .result.agents[] | [.name, ((.agent_session | if type == "object" then .value else . end) // "" | if . == "" then "-" else . end),
      (.workspace // "" | if . == "" then "-" else . end), arg("--model"), arg("--profile"), arg("--sandbox-models")] | @tsv' <<<"$roster" \
    | while IFS=$'\t' read -r n sess ws launched profile sbx; do
      [ "$sess" = - ] && sess=""
      [ "$launched" = - ] && launched=""
      m="$(_rex_session_model "$sess")"
      [ -n "$m" ] || m="$launched"
      if [ -z "$m" ] && [ "$sbx" != - ]; then m="${sbx%%,*}"; m="${m//[[:space:]]/}"; fi
      if [ -z "$m" ] && [ "$profile" != - ] && [ "$ws" != - ]; then m="$(profile_get "$ws" "$profile" model 2>/dev/null || true)"; fi
      m="$(_rex_bare_model "$m")"
      if [ -n "$m" ]; then jq -cn --arg n "$n" --arg m "$m" '{($n): $m}'; fi
    done | jq -cs 'add // {}')"
  wp="$(cel_config_get_json gateway workspace_pools)"
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$wp" || wp='{}'
  if gateway_pools_applied; then applied=true; else applied=false; fi
  jq -c --arg step_lane "$CEL_STEP_LANE_RE" --arg job_lane "$CEL_JOB_LANE_PREFIX" \
    --argjson mem "$mem" --argjson st "$st" --argjson names "$names" --argjson wp "$wp" --argjson applied "$applied" \
    --argjson models "$models" \
    "$_CEL_AGENT_CLASS_JQ"'.result.agents |= map(. + {class: agent_class,
      memory_mb: (if (.sandbox // "") != "" then null else ($mem[.cwd // ""] // null) end),
      started: (if (.pid | type) == "number" then ($st[(.pid | tostring)] // null) else null end),
      pool: (($names[.workspace // ""] // null) as $w | if $w == null then null else ($wp[$w] // null) end),
      pool_applied: $applied,
      model: ($models[.name] // null)})' <<<"$roster"
}


cmd_sessions() {
  case "${1:-}" in
    note)
      [ $# -ge 4 ] && [ $# -le 9 ] || die 'sessions note: pid state native-session [reason until-seconds model count number]'
      . "$CEL_ROOT/lib/run.sh"
      rex_session_note "$2" "$3" "$4" "${5:-}" "${6:-}" "${7:-}" "${8:-}" "${9:-}" || return $?
      if [ -n "$4" ] && [ -n "${CEL_REX_RECORD:-}" ] && [ -f "$CEL_REX_RECORD" ]; then
        case "$(jq -r .role "$CEL_REX_RECORD")" in
          core|orchestrator|solo|lead) _run_sessions_record "$(jq -r .cwd "$CEL_REX_RECORD")" "$4" "$(jq -r '.agent // empty' "$CEL_REX_RECORD")" ;;
        esac
      fi ;;
    retire-reviewer)
      shift
      exec "$CEL_ROOT/bin/cel" gc retire-reviewer "$@" ;;
    rex-upgrade)
      shift
      . "$CEL_ROOT/lib/steward.sh"
      case "${1:-}" in
        --check)
          local versions
          if versions="$(rex_upgrade_candidate)"; then
            printf 'rex %s is installed; %s is available from %s\n' "${versions%%$'\t'*}" "${versions#*$'\t'}" "$_REX_ORIGIN"
          else
            printf 'no newer rex from %s\n' "$_REX_ORIGIN"
          fi
          _rex_upgrade_plan || die 'cel agent rex-upgrade: a Rex receipt or the Rex session list is unreadable'
          printf 'busy: %s\nnot resumable: %s\nlive reviewers a restart would end: %s\nunmanaged sessions a restart would end: %s\n' \
            "${_REX_BUSY:-none}" "${_REX_HELD:-none}" "${_REX_REVIEWERS:-none}" "${_REX_FOREIGN:-none}" ;;
        # One round now: the steward's own step, under its tick claim.
        '') exec "$CEL_ROOT/bin/cel" steward --step rex_upgrade ;;
        # The owner's "upgrade now": the same step, past busy agents and
        # live reviewers only (rex_upgrade_round). Never an agent's to give.
        --force)
          [ $# = 1 ] || die 'usage: cel agent rex-upgrade [--check | --force]'
          local mark; mark="$(cel_agent_marked)" || mark=""
          [ -z "$mark" ] || die "cel agent rex-upgrade --force: forcing a Rex upgrade is the owner's order, from the owner's own terminal - this runs under an agent ($mark, on this process or a launch above it); nothing changed (cel agent rex-upgrade --check is open to agents)"
          CEL_REX_UPGRADE_FORCE=1 exec "$CEL_ROOT/bin/cel" steward --step rex_upgrade ;;
        *) die 'usage: cel agent rex-upgrade [--check | --force]' ;;
      esac ;;
    --json) shift; case " $* " in *" --resources "*) cel_agent_enriched ;; *) cel_agent_classed '.result.agents |= map(. + {class: agent_class})' -c ;; esac ;;
    owed) shift; _rex_owed_cmd "$@" ;;
    '') cel_agent_classed '.result.agents[] | [ .name, agent_class, (.backend // "herdr"), .agent, (if (.agent_error | type) == "object" then "error since \(.agent_error.since | todate): \(.agent_error.message | gsub("[\\t\\n\\r]"; " "))\(if .agent_error.kind == "stops" then " - not tried on its own" elif (.agent_error.next // 0) > 0 then " - next try \(.agent_error.next | todate)" else "" end)" else (.agent_status // "unknown") end), .pane_id ] | @tsv' -r ;;
    *) die 'usage: cel agent list [--json] | owed [--drop <name>] | retire-reviewer <repo>#<pr> [--focus F | --qa F] [--workspace W] [--dry-run] | rex-upgrade [--check | --force]' ;;
  esac
}

# `cel agent owed`: the resumes the steward still owes after a Rex restart
# and keeps retrying; `--drop <name>` cancels one (an agent meant to stay
# down). The drop waits for the generation lock, so it never lands in the
# middle of a steward's retry that would write the debt back.
_rex_owed_cmd() {
  local rows name ws since last attempts reason line
  case "${1:-}" in
    '')
      rows="$(rex_resume_owed)"
      if [ -z "$rows" ]; then printf 'no resume is owed\n'; return 0; fi
      while IFS=$'\t' read -r name ws since last attempts reason line; do
        printf '%s  down since %s, %s tries: %s\n    by hand: cel %s\n    stop retrying: cel agent owed --drop %s\n' \
          "$name" "$(date -d "@$since" '+%d %b %H:%M' 2>/dev/null || printf '%s' "$since")" "$attempts" "$reason" "$line" "$name"
      done <<<"$rows" ;;
    --drop)
      [ $# = 2 ] && [[ "$2" =~ ^[A-Za-z0-9._-]+$ ]] || die 'usage: cel agent owed --drop <name>'
      [ -f "$(_rex_owed_dir)/$2.tsv" ] || die "cel agent owed: no resume is owed to $2"
      line="$(jq -r "$REX_RELAUNCH_JQ"' .relaunch // [] | relaunch_words | join(" ")' "$(_rex_owed_dir)/$2.json" 2>/dev/null)"
      rex_owed_cancel "$2" || die 'cel agent owed: a steward pass holds the Rex generation lock - retry in a minute'
      c_ok "the steward will not resume $2${line:+ - bring it back by hand with: cel $line}" ;;
    *) die 'usage: cel agent owed [--drop <name>]' ;;
  esac
}

rex_current_agent() { # exact managed Rex ancestor; never trust a backend env label
  local f p k v target depth
  for f in "$(_rex_state)"/*.json; do
    [ ! -f "$f" ] || _rex_receipt_valid "$f" || return 2
    [ -f "$f" ] && _rex_live "$f" || continue
    target="$(jq -r .pid "$f")"; p="$$"; depth=0
    while [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -gt 1 ] && [ "$depth" -lt 64 ]; do
      if [ "$p" = "$target" ]; then cat "$f"; return 0; fi
      v=""
      while read -r k v; do [ "$k" != PPid: ] || break; done < "/proc/$p/status" 2>/dev/null
      p="$v"; depth=$((depth+1))
    done
  done
  return 1
}

cel_assert_reviewer_identity() { # by workspace repo pr
  local identity rc=0
  identity="$(rex_current_agent)" || rc=$?
  if [ "$rc" = 0 ]; then
    jq -e --arg by "$1" --arg ws "$2" --arg repo "${3:-}" --arg pr "${4:-}" \
      '.role == "reviewer" and (.inbox // .name) == $by and .workspace == $ws and .repo == $repo and (.pr | tostring) == $pr' <<<"$identity" >/dev/null \
      || die 'only this PR reviewer may record its Rex verdict'
    return 0
  fi
  [ "$rc" != 2 ] || die 'Rex session identity is unreadable; no verdict recorded'
  [ "${CEL_SESSION_BACKEND:-}" != rex ] || die 'cannot prove the calling Rex reviewer identity; no verdict recorded'
  return 0
}

# ── cel agent regroup (design section 6) ─────────────────────────────────────
# Gathers each product's live Rex agents into that product's one session. Nothing
# restarts: a window moves with its blocks (rex window move --to), so each process
# keeps its PID, start time, native session and model. Under the generation lock
# (no restore or upgrade meanwhile) and the launch admission lock (no launch
# meanwhile); each agent's receipt is locked (-n: an agent mid-launch is skipped
# and named) while its window moves and its receipt is rewritten. The plan is
# recorded before anything changes; a dry run writes nothing. The first surprise
# stops the run and names the undo line.
_regroup_dir() { printf '%s/regroup' "$(_rex_state)"; }
_regroup_save() { # <file> <json>
  local tmp; mkdir -p "$(dirname "$1")" && chmod 700 "$(dirname "$1")" || return 1
  tmp="$(mktemp "$(dirname "$1")/.regroup.XXXXXX")" || return 1; chmod 600 "$tmp"
  printf '%s\n' "$2" > "$tmp" && mv -f -- "$tmp" "$1" || { rm -f -- "$tmp"; return 1; }
}
_regroup_ls() { # -> Rex's session list (never starts a server); rc 1 when it did not answer
  _rex_cli --autostart=false ls --json 2>/dev/null | jq -ce '(.sessions? // .) | select(type == "array")' 2>/dev/null
}
_regroup_listed() { # <session> <ls json> -> 0 when Rex lists it
  jq -e --arg s "$1" 'any(.[]; .session_id == $s)' <<<"$2" >/dev/null 2>&1
}
_regroup_window() { # <session inspect json> <block> -> _RG_W (window id, "" when none), _RG_WL (its label)
  IFS=$'\x1f' read -r _RG_W _RG_WL < <(jq -r --arg b "$2" 'first(.windows[]? | select(any(.layers[]?.blocks[]?; .block_id == $b))) // {}
    | [(.window_id // ""), (.label // "")] | join("\u001f")' <<<"$1" 2>/dev/null)
  _RG_W="${_RG_W:-}"; _RG_WL="${_RG_WL:-}"
}
# The product a receipt's agent belongs to: the product its launch recorded, else
# what its role and folder name (a reviewer's repo's product, a team's product, a
# solo agent's product folder or name). "" for core, the root and anything else.
_regroup_product() { # <workspace dir> <name> <role> <repo> <cwd> <team> <recorded product>
  local wsd="$1" name="$2" role="$3" repo="$4" cwd="$5" team="$6" p
  [ -z "$7" ] || { printf '%s' "$7"; return 0; }
  case "$role" in core|root) return 0 ;; esac
  [ "$name" != core ] || return 0
  case "$role" in
    reviewer) [ -n "$repo" ] && ws_product_of_repo "$wsd" "$repo" ;;
    member)
      p="$(jq -r '.product // empty' "$wsd/.cel/teams/$team/team.json" 2>/dev/null)" || p=""
      if [ -n "$p" ]; then printf '%s' "$p"; elif [ -n "$repo" ]; then ws_product_of_repo "$wsd" "$repo"; fi ;;
    orchestrator|solo|lead)
      if [[ "$cwd" =~ /\.cel/solo/([^/]+)/ ]]; then printf '%s' "${BASH_REMATCH[1]}"
      elif [[ "$name" =~ ^(.+)-(orch|lead)$ ]]; then printf '%s' "${BASH_REMATCH[1]}"; fi ;;
  esac
  return 0
}
# The live agents that belong to a product, as receipts, into _RG_AGENTS. An
# unreadable receipt or an unreadable roster refuses (rc 1): nothing is planned.
_regroup_gather() {
  local rows row name wsd role repo cwd team recprod prod wsn
  rows="$(rex_agent_list)" || return 1
  _RG_AGENTS='[]'
  while IFS= read -r row; do
    name="$(jq -r .name <<<"$row")"; wsd="$(jq -r .workspace <<<"$row")"
    role="$(jq -r '.role // ""' <<<"$row")"; repo="$(jq -r '.repo // ""' <<<"$row")"
    cwd="$(jq -r '.cwd // ""' <<<"$row")"; team="$(jq -r '.team // ""' <<<"$row")"
    recprod="$(jq -r '.product // ""' <<<"$row")"
    prod="$(_regroup_product "$wsd" "$name" "$role" "$repo" "$cwd" "$team" "$recprod")"
    [ -n "$prod" ] || continue
    wsn="$(ws_name "$wsd" 2>/dev/null)" || wsn=""
    [ -n "$wsn" ] || continue
    row="$(jq -c --arg p "$prod" --arg w "$wsn" --arg d "$wsd" '. + {product_of: $p, wsname: $w, wsdir: $d}' <<<"$row")"
    _RG_AGENTS="$(jq -c --argjson a "$row" '. + [$a]' <<<"$_RG_AGENTS")"
  done < <(jq -c '.result.agents[]' <<<"$rows")
}
# One product: its session (the one its record names while Rex lists it, else
# the orchestrator's, else the lead's, else the oldest lane's, adopted and renamed
# to the product's label) and each agent's move. Appends to _RG_PRODUCTS and
# _RG_MOVES. rc 1 refuses the whole run: a member whose session or terminal Rex
# cannot show.
_regroup_plan_group() { # <workspace name> <product>
  local wsn="$1" prod="$2" mem m name sess rsess blk insp sl wsd recf rs S="" how="" label="" adopter="" action mv moves_g='[]' g rc nb
  mem="$(jq -c --arg w "$wsn" --arg p "$prod" '[.[] | select(.wsname == $w and .product_of == $p)]' <<<"$_RG_AGENTS")"
  wsd="$(jq -r '.[0].wsdir' <<<"$mem")"
  recf="$(_rex_product_dir)/${wsn}__${prod}.json"
  rs="$(jq -r '.session_id // empty' "$recf" 2>/dev/null)" || rs=""
  if [ -n "$rs" ] && _regroup_listed "$rs" "$_RG_LS"; then
    S="$rs"; how=joined; label="$(jq -r '.label // empty' "$recf" 2>/dev/null)"
  else
    adopter="$(jq -r --arg p "$prod" '([.[] | select(.name == ($p + "-orch"))] + [.[] | select(.role == "lead")]
      + sort_by(.pid_start | tonumber? // 0))[0].name // empty' <<<"$mem")"
    [ -n "$adopter" ] || { c_err "cel agent regroup: $prod has no agent to adopt its session - nothing changed"; return 1; }
    S="$(jq -r --arg a "$adopter" '.[] | select(.name == $a) | .rex_session' <<<"$mem")"
    how=adopted; label="$(_rex_product_label "$wsn" "$prod")"
  fi
  while IFS= read -r m; do
    name="$(jq -r .name <<<"$m")"; sess="$(jq -r .rex_session <<<"$m")"; blk="$(jq -r .rex_block <<<"$m")"
    rsess="$sess"; insp=""; _RG_W=""
    if _regroup_listed "$sess" "$_RG_LS"; then
      insp="$(_rex_cli --autostart=false session inspect "$sess" --json 2>/dev/null)" \
        && jq -e '(.windows // []) | type == "array"' <<<"$insp" >/dev/null 2>&1 \
        || { c_err "cel agent regroup: Rex did not show session $sess of $name - nothing changed"; return 1; }
      _regroup_window "$insp" "$blk"
    fi
    if [ -z "$_RG_W" ]; then
      # Rex keeps a block's id when its window moves, so the receipt's session may be gone or stale:
      # the block's own id says where it is now.
      rc=0; _rex_locate_block "$blk" || rc=$?
      case "$rc" in
        0) ;;
        1) c_warn "skipped $name: its block is in no Rex session (its window is gone) - repair it by hand, then run regroup again"; continue ;;
        *) c_err "cel agent regroup: Rex did not answer while finding $name's terminal - nothing changed"; return 1 ;;
      esac
      sess="$_REX_LOC_S"
      insp="$(_rex_cli --autostart=false session inspect "$sess" --json 2>/dev/null)" \
        && jq -e '(.windows // []) | type == "array"' <<<"$insp" >/dev/null 2>&1 \
        || { c_err "cel agent regroup: Rex did not show session $sess of $name - nothing changed"; return 1; }
      _regroup_window "$insp" "$blk"
      [ -n "$_RG_W" ] || { c_err "cel agent regroup: $name's terminal is not in its session $sess - nothing changed"; return 1; }
    fi
    nb="$(jq -r --arg w "$_RG_W" '[(.windows // [])[] | select(.window_id == $w) | .layers[]?.blocks[]?.block_id] | length' <<<"$insp")"
    sl="$(jq -r '.label // ""' <<<"$insp")"
    if [ "$nb" != 1 ]; then
      if [ "$sess" = "$S" ]; then
        c_warn "skipped $name: its window holds another block as well (an owner's pane) - rename its window by hand"
      else
        c_warn "skipped $name: its window holds another block as well (an owner's pane), and a window move would carry it, so session $sess ($sl) stays - move $name by hand, then run regroup again"
      fi
      continue
    fi
    if [ "$sess" = "$S" ]; then
      # already in the product session: nothing to move, unless its receipt still names a gone session
      if [ "$(jq -r '.rex_scope // "session"' <<<"$m")" != session ] && [ "$rsess" = "$sess" ]; then continue; fi
      action=in_place
    else
      action=move
      # each session a move leaves, with every window in it: the plan says which it empties
      _RG_FROM="$(jq -c --arg s "$sess" --arg l "$sl" --argjson w "$(jq -c '[(.windows // [])[].window_id]' <<<"$insp")" \
        '.[$s] = {label: $l, windows: $w}' <<<"$_RG_FROM")"
    fi
    mv="$(jq -cn --arg name "$name" --arg f "$(_rex_file "$name")" --arg action "$action" --arg prod "$prod" \
      --arg wsn "$wsn" --arg wsd "$wsd" --arg role "$(jq -r '.role // ""' <<<"$m")" --arg blk "$blk" \
      --argjson pid "$(jq '.pid' <<<"$m")" --arg start "$(jq -r .pid_start <<<"$m")" \
      --arg fs "$sess" --arg fl "$sl" --arg fw "$_RG_W" --arg fwl "$_RG_WL" --arg rs "$rsess" \
      --arg fsc "$(jq -r '.rex_scope // "session"' <<<"$m")" \
      --arg fh "$(jq -r '.rex_host // ""' <<<"$m")" --argjson fp "$(jq -c '.product // null' <<<"$m")" \
      --arg fpane "$(jq -r .pane_id <<<"$m")" --arg ts "$S" --arg tl "$label" \
      '{name: $name, receipt: $f, action: $action, product: $prod, workspace: $wsn, wsdir: $wsd, role: $role,
        block: $blk, pid: $pid, pid_start: $start, done: false, receipt_session: $rs,
        from: {session: $fs, label: $fl, window: $fw, window_label: $fwl, scope: $fsc,
               host: (if $fh == "" then null else $fh end), product: $fp, pane: $fpane},
        to: {session: $ts, label: $tl, window: null, window_label: $name}}')"
    moves_g="$(jq -c --argjson x "$mv" '. + [$x]' <<<"$moves_g")"
  done < <(jq -c '.[]' <<<"$mem")
  [ "$(jq length <<<"$moves_g")" != 0 ] || return 0
  # the adopted session's label before: Rex's own, also when its adopter was skipped
  sl="$(jq -r --arg s "$S" 'first(.[] | select(.session_id == $s) | .label) // ""' <<<"$_RG_LS")"
  g="$(jq -cn --arg w "$wsn" --arg d "$wsd" --arg p "$prod" --arg s "$S" --arg l "$label" --arg how "$how" \
    --arg a "$adopter" --arg sl "$sl" --arg rf "$recf" \
    '{workspace: $w, workspace_dir: $d, product: $p, session: $s, label: $l, how: $how,
      adopter: (if $a == "" then null else $a end), session_label_before: (if $how == "adopted" then $sl else null end), record: $rf}')"
  _RG_PRODUCTS="$(jq -c --argjson x "$g" '. + [$x]' <<<"$_RG_PRODUCTS")"
  _RG_MOVES="$(jq -c --argjson x "$moves_g" '. + $x' <<<"$_RG_MOVES")"
}
# Rewrites a receipt to its product session's window: the one the block is in.
_regroup_receipt() { # <receipt> <session> <window> <host label> <product>
  local f="$1" tmp
  tmp="$(mktemp "$(dirname "$f")/.regroup.XXXXXX")" || return 1; chmod 600 "$tmp"
  jq --arg s "$2" --arg w "$3" --arg h "$4" --arg p "$5" \
    '.rex_session = $s | .pane_id = ("rex/" + $s + "/" + .rex_block) | .rex_scope = "window"
      | .rex_window = $w | .rex_host = $h | .product = $p' "$f" > "$tmp" && mv -f -- "$tmp" "$f" \
    || { rm -f -- "$tmp"; return 1; }
}
# Puts a receipt back as it was before the regroup: in <session>, its scope, host
# and product as they were (a window's receipt names <window>).
_regroup_unreceipt() { # <receipt> <session> <product|""> <scope> <host> <window>
  local f="$1" tmp
  tmp="$(mktemp "$(dirname "$f")/.regroup.XXXXXX")" || return 1; chmod 600 "$tmp"
  jq --arg s "$2" --arg p "$3" --arg sc "$4" --arg h "$5" --arg w "$6" \
    '.rex_session = $s | .pane_id = ("rex/" + $s + "/" + .rex_block)
      | (if $sc == "window" then .rex_scope = "window" | .rex_host = $h | .rex_window = $w
         else .rex_scope = "session" | del(.rex_window, .rex_host) end)
      | (if $p == "" then del(.product) else .product = $p end)' "$f" > "$tmp" \
    && mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
}
# A reviewer's registry row names its pane: it follows the window.
_regroup_registry() { # <old pane> <new pane>
  local rows
  [ "$1" != "$2" ] || return 0
  rows="$(reviewers_rows)" || return 1
  jq -e --arg p "$1" 'any(.[]; .pane == $p)' <<<"$rows" >/dev/null 2>&1 || return 0
  reviewers_update --arg o "$1" --arg n "$2" 'map(if .pane == $o then .pane = $n else . end)'
}
# Holds an agent's receipt lock (never waits: a launch holds it) and its note lock.
# Runs inside the caller's subshell, so its descriptors close with it.
_regroup_hold() { # <receipt> -> 0 held; 2 busy (named by the caller)
  { exec {_RG_RL}>"$1.lock"; } 2>/dev/null || return 1
  flock -n "$_RG_RL" || return 2
  { exec {_RG_NL}>"$1.note.lock"; } 2>/dev/null || return 1
  flock -w 10 "$_RG_NL" || return 2
}
# One agent's move (or its window, when it is already the session's own), in a
# subshell that holds the receipt locks. Prints the window it ends in on stdout.
# rc 0 done; 2 skipped, nothing changed for it; 1 a Rex step failed (said).
_regroup_act_in() { # <index>
  local i="$1" name f pid start blk action S label prod oldpane oldsess rsess W NW rc=0
  IFS=$'\x1f' read -r name f pid start blk action S label prod oldpane oldsess rsess < <(jq -r --argjson i "$i" \
    '.moves[$i] | [.name, .receipt, (.pid | tostring), .pid_start, .block, .action, .to.session, .to.label, .product, .from.pane, .from.session, (.receipt_session // "")] | join("\u001f")' <<<"$_RG_REC")
  _regroup_hold "$f" || rc=$?
  case "$rc" in
    0) ;;
    2) c_warn "skipped $name: it is mid-launch (its receipt is locked) - run regroup again once it has started"; return 2 ;;
    *) c_err "cel agent regroup: could not lock $name's receipt"; return 1 ;;
  esac
  if ! _rex_live "$f" || [ "$(jq -r .pid "$f")" != "$pid" ] || [ "$(jq -r .rex_block "$f")" != "$blk" ] \
     || [ "$(jq -r .rex_session "$f")" != "$rsess" ]; then
    c_warn "skipped $name: its receipt changed since the plan - run regroup again"; return 2
  fi
  if [ "$action" = move ]; then
    _rex_place "$oldsess" "$blk" --autostart=false; W="$_REX_PT_W"
    [ -n "$W" ] || { c_err "cel agent regroup: $name's terminal is no longer in $oldsess"; return 1; }
    _rex_cli --autostart=false window move "$W" -s "$oldsess" --to "$S" >/dev/null 2>&1 \
      || { c_err "cel agent regroup: Rex refused to move $name's window $W"; return 1; }
    _regroup_note "$i" moved || { c_err "cel agent regroup: $name's window moved but the record could not be written - stopping here, undo puts it back"; return 1; }
  fi
  _rex_place "$S" "$blk" --autostart=false; NW="$_REX_PT_W"
  [ -n "$NW" ] || { c_err "cel agent regroup: $name's terminal is not in $S after its window moved"; return 1; }
  _rex_block_runs "$S" "$NW" "$blk" "$pid" \
    || { c_err "cel agent regroup: Rex does not report $name's pid $pid as its terminal's child"; return 1; }
  _regroup_receipt "$f" "$S" "$NW" "$label" "$prod" || { c_err "cel agent regroup: $name's receipt could not be written"; return 1; }
  _regroup_registry "$oldpane" "rex/$S/$blk" || { c_err "cel agent regroup: the reviewer registry could not be updated for $name"; return 1; }
  _rex_cli --autostart=false window rename "$NW" "$name" -s "$S" >/dev/null 2>&1 \
    || { c_err "cel agent regroup: Rex refused to rename $name's window"; return 1; }
  printf '%s' "$NW" >&3
}
# Settles a session an agent left: closed when it holds no window at all, kept
# (and said) when an owner's or a dead agent's window is still in it. rc 0 only
# when this closed it.
_regroup_settle() { # <session> <its label>
  local O="$1" L="$2" ls insp
  ls="$(_regroup_ls)" || return 1
  _regroup_listed "$O" "$ls" || return 1
  if insp="$(_rex_cli --autostart=false session inspect "$O" --json 2>/dev/null)" \
     && jq -e '(.windows // []) | type == "array"' <<<"$insp" >/dev/null 2>&1; then
    if jq -e '(.windows // []) | length == 0' <<<"$insp" >/dev/null 2>&1; then
      _rex_cli --autostart=false kill "$O" >/dev/null 2>&1 || { c_warn "left empty session $O ($L): Rex refused to close it"; return 1; }
      _rex_product_settle "$O"
      c_ok "closed session $O ($L), which no window was left in"
      return 0
    fi
    c_ok "kept session $O ($L): it still holds $(jq '(.windows // []) | length' <<<"$insp") window(s) no move took (an owner's, a skipped agent's or a finished agent's)"
  else
    c_warn "kept session $O ($L): Rex did not say what it holds"
  fi
  return 1
}
# A session this regroup closed goes in its record: its undo reopens it.
_regroup_closed() { # <session> <label>
  _RG_REC="$(cat -- "$_RG_RECFILE")" || return 1
  _RG_REC="$(jq -c --arg s "$1" --arg l "$2" '.closed = ((.closed // []) + [{session: $s, label: $l}])' <<<"$_RG_REC")"
  _regroup_save "$_RG_RECFILE" "$_RG_REC"
}
# The product record, written under its lock (the one _rex_product_open takes).
_regroup_product_record() { # <workspace name> <product> <session> <label>
  local lk rc=0
  mkdir -p "$(_rex_product_dir)" && chmod 700 "$(_rex_product_dir)" || return 1
  exec {lk}>"$(_rex_product_dir)/${1}__${2}.lock" || return 1
  flock -w 60 "$lk" || { exec {lk}>&-; return 1; }
  rex_product_session_write "$1" "$2" "$3" "$4" adopted || rc=1
  exec {lk}>&-
  return "$rc"
}
# A FACT ABOUT ONE MOVE, WRITTEN AS IT HAPPENS. An agent's step runs in a
# subshell, so it writes the record file itself; the parent reloads the file
# before it marks anything, so no write is lost.
_regroup_note() { # <index> <key: moved|done|undone>
  local cur
  cur="$(cat -- "$_RG_RECFILE")" || return 1
  _regroup_save "$_RG_RECFILE" "$(jq -c --argjson i "$1" --arg k "$2" '.moves[$i][$k] = true' <<<"$cur")"
}
_regroup_mark() { # <index> <window id|""> <done|undone> [session an undo put it in]
  local key="$3"
  _RG_REC="$(cat -- "$_RG_RECFILE")"
  _RG_REC="$(jq -c --argjson i "$1" --arg w "$2" --arg k "$key" --arg u "${4:-}" \
    '.moves[$i][$k] = true | (if $w != "" then .moves[$i].to.window = $w else . end)
     | (if $u != "" then .moves[$i].undo_session = $u else . end)' <<<"$_RG_REC")"
  _regroup_save "$_RG_RECFILE" "$_RG_REC"
}
_regroup_stop() { # <why> -> 1, with what is done and the way back
  local n m
  _RG_REC="$(cat -- "$_RG_RECFILE" 2>/dev/null)" || _RG_REC="$_RG_REC"
  n="$(jq '[.moves[] | select(.done == true)] | length' <<<"$_RG_REC" 2>/dev/null)" || n=0
  m="$(jq '[.moves[] | select(.moved == true and (.done // false) == false)] | length' <<<"$_RG_REC" 2>/dev/null)" || m=0
  c_err "cel agent regroup: stopped - $1. $n agent(s) moved; $m moved but not finished (undo puts them back); nothing else was changed. Undo: cel agent regroup --undo $_RG_RECFILE"
  return 1
}
_regroup_print_plan() {
  local g m s l n k
  while IFS= read -r g; do
    [ "$(jq -r .how <<<"$g")" = adopted ] && printf 'would rename session %s to %s and record it as the %s product session\n' \
      "$(jq -r .session <<<"$g")" "$(jq -r .label <<<"$g")" "$(jq -r .product <<<"$g")"
  done < <(jq -c '.[]' <<<"$_RG_PRODUCTS")
  while IFS= read -r m; do
    if [ "$(jq -r .action <<<"$m")" = move ]; then
      printf 'would move %s from session %s into %s (its pid %s unchanged)\n' "$(jq -r .name <<<"$m")" \
        "$(jq -r .from.session <<<"$m")" "$(jq -r .to.label <<<"$m")" "$(jq -r .pid <<<"$m")"
    else
      printf 'would give %s its window in %s (its pid %s unchanged)\n' "$(jq -r .name <<<"$m")" \
        "$(jq -r .to.label <<<"$m")" "$(jq -r .pid <<<"$m")"
    fi
  done < <(jq -c '.[]' <<<"$_RG_MOVES")
  # each session the moves leave: closed when every window in it moves, else kept
  while IFS=$'\x1f' read -r s l n k; do
    [ -n "$s" ] || continue
    if [ "$k" = 0 ]; then
      printf 'would close session %s (%s): each of its %s window(s) moves\n' "$s" "$l" "$n"
    else
      printf 'would keep session %s (%s): %s window(s) in it do not move (an owner'"'"'s, a skipped agent'"'"'s or a finished agent'"'"'s)\n' "$s" "$l" "$k"
    fi
  done < <(jq -r --argjson m "$_RG_MOVES" 'to_entries[] | .key as $s
      | ([$m[] | select(.action == "move" and .from.session == $s) | .from.window]) as $mv
      | [$s, .value.label, ($mv | length | tostring), ((.value.windows - $mv) | length | tostring)] | join("\u001f")' <<<"$_RG_FROM")
}
_regroup_execute() {
  local g m i n rc NW O
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    _rex_cli --autostart=false session rename "$(jq -r .session <<<"$g")" "$(jq -r .label <<<"$g")" >/dev/null 2>&1 \
      || { _regroup_stop "Rex refused to rename session $(jq -r .session <<<"$g") to $(jq -r .label <<<"$g")"; return 1; }
    _regroup_product_record "$(jq -r .workspace <<<"$g")" "$(jq -r .product <<<"$g")" "$(jq -r .session <<<"$g")" "$(jq -r .label <<<"$g")" \
      || { _regroup_stop "the $(jq -r .product <<<"$g") product record could not be written"; return 1; }
    c_ok "renamed session $(jq -r .session_label_before <<<"$g") to $(jq -r .label <<<"$g"), the $(jq -r .product <<<"$g") product's session"
  done < <(jq -c '.[] | select(.how == "adopted")' <<<"$_RG_PRODUCTS")
  n="$(jq length <<<"$_RG_MOVES")"
  for ((i = 0; i < n; i++)); do
    rc=0; NW="$(_regroup_act_in "$i" 3>&1 >&2)" || rc=$?
    case "$rc" in
      0) _regroup_mark "$i" "$NW" done
         c_ok "moved $(jq -r ".moves[$i].name" <<<"$_RG_REC") into the $(jq -r ".moves[$i].product" <<<"$_RG_REC") session $(jq -r ".moves[$i].to.session" <<<"$_RG_REC") (its pid $(jq -r ".moves[$i].pid" <<<"$_RG_REC") unchanged)" ;;
      2) ;;
      *) _regroup_stop "a Rex step for $(jq -r ".moves[$i].name" <<<"$_RG_REC") failed (said above)"; return 1 ;;
    esac
  done
  while IFS=$'\x1f' read -r O L; do
    [ -n "$O" ] || continue
    if _regroup_settle "$O" "$L"; then
      _regroup_closed "$O" "$L" || { _regroup_stop "session $O was closed, but the record could not say so"; return 1; }
    fi
  done < <(jq -r '[.moves[] | select(.done == true and .action == "move") | {s: .from.session, l: .from.label}] | unique_by(.s)[] | [.s, .l] | join("\u001f")' <<<"$_RG_REC")
  return 0
}
# cel agent regroup [--dry-run] | --undo <record>
cmd_regroup() {
  local dry=0 undo="" rc=0
  # A reviewer's product is its repo's (ws_product_of_repo, lib/workspace.sh) and
  # the reviewer registry follows each moved window (reviewers_rows and
  # reviewers_update, lib/run.sh, which loads workspace.sh). `cel agent regroup`
  # loads only this file, so they come in here.
  # shellcheck source=lib/run.sh
  declare -F reviewers_update >/dev/null 2>&1 || . "$CEL_ROOT/lib/run.sh"
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) dry=1; shift ;;
      --undo) [ $# -ge 2 ] && [ -n "$2" ] || die 'usage: cel agent regroup [--dry-run] | --undo <record>'; undo="$2"; shift 2 ;;
      *) die "usage: cel agent regroup [--dry-run] | --undo <record> (unknown: $1)" ;;
    esac
  done
  [ -z "$undo" ] || [ "$dry" = 0 ] || die 'usage: cel agent regroup --undo <record> takes no --dry-run'
  local _RUN_ADMISSION_FD=""
  _rex_generation_lock || { c_err 'cel agent regroup: a Rex server step holds the generation lock - retry in a minute; nothing changed'; return 1; }
  exec {_RUN_ADMISSION_FD}>>"$(_rex_state)/launch.lock" \
    && flock -w 60 "$_RUN_ADMISSION_FD" \
    || { c_err 'cel agent regroup: an agent launch holds admission - retry; nothing changed'; _rex_generation_unlock; return 1; }
  if [ -n "$undo" ]; then _regroup_undo "$undo" || rc=$?
  else _regroup_run "$dry" || rc=$?; fi
  exec {_RUN_ADMISSION_FD}>&-
  _rex_generation_unlock
  return "$rc"
}
_regroup_run() { # <dry 0|1>
  local dry="$1" wsn prod
  _RG_AGENTS='[]'; _RG_PRODUCTS='[]'; _RG_MOVES='[]'; _RG_FROM='{}'
  _RG_LS="$(_regroup_ls)" || { c_err 'cel agent regroup: Rex did not answer (rex ls) - nothing changed'; return 1; }
  _regroup_gather || { c_err 'cel agent regroup: a Rex receipt cannot be read - nothing changed'; return 1; }
  while IFS=$'\x1f' read -r wsn prod; do
    _regroup_plan_group "$wsn" "$prod" || return 1
  done < <(jq -r '.[] | [.wsname, .product_of] | join("\u001f")' <<<"$_RG_AGENTS" | sort -u)
  if [ "$(jq length <<<"$_RG_MOVES")" = 0 ]; then
    printf 'nothing to regroup: every live product agent is in its product session\n'; return 0
  fi
  if [ "$dry" = 1 ]; then _regroup_print_plan; return 0; fi
  _RG_RECFILE="$(_regroup_dir)/$(date -u +%Y%m%dT%H%M%SZ)-$$.json"
  _RG_REC="$(jq -cn --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson p "$_RG_PRODUCTS" --argjson m "$_RG_MOVES" \
    '{at: $at, products: $p, moves: $m, undone: null}')"
  _regroup_save "$_RG_RECFILE" "$_RG_REC" || { c_err 'cel agent regroup: the plan could not be recorded - nothing changed'; return 1; }
  printf 'record of this regroup: %s\n' "$_RG_RECFILE"
  _regroup_execute || return 1
  printf 'undo: cel agent regroup --undo %s\n' "$_RG_RECFILE"
}
# Undoes one recorded regroup: each adopted session back to its label, each moved
# agent's window back into the session it left - that very session while Rex
# still lists it, else one session reopened under its label for every agent that
# left it (a new id: Rex cannot bring an id back, and the undo says so) - each
# receipt and registry row to where it is now, the product records it made dropped.
# Prints "<session><0x1f><how>" on fd 3, how: in_place, back, reopened or joined
# (into <into>, the session reopened for an earlier agent that left the same one,
# in this run or an earlier run of the same undo). <into> with its placeholder is a
# session an earlier run opened and recorded but put no agent in: it is reopened for
# this agent, and its placeholder goes once the agent's window is in it.
_regroup_undo_act() { # <index> [into] [its placeholder window]; rc 0 done, 2 skipped, 1 stopped
  local i="$1" into="${2:-}" W0="${3:-}" name f pid blk action to_s from_s from_l from_wl from_p from_pane from_sc from_h
  local to_pane newS="" W NW="" how insp rc=0
  IFS=$'\x1f' read -r name f pid blk action to_s from_s from_l from_wl from_p from_pane from_sc from_h < <(jq -r --argjson i "$i" \
    '.moves[$i] | [.name, .receipt, (.pid | tostring), .block, .action, .to.session, .from.session, .from.label, .from.window_label,
      (.from.product // ""), (.from.pane // ""), (.from.scope // "session"), (.from.host // "")] | join("\u001f")' <<<"$_RG_REC")
  to_pane="rex/$to_s/$blk"
  _regroup_hold "$f" || rc=$?
  case "$rc" in 0) ;; 2) c_warn "skipped $name: its launch is still running - undo it by hand"; return 2 ;; *) return 1 ;; esac
  # a moved agent whose receipt was not rewritten still names its old pane
  if ! _rex_live "$f" || [ "$(jq -r .pid "$f")" != "$pid" ] || { [ "$(jq -r .pane_id "$f")" != "$to_pane" ] && [ "$(jq -r .pane_id "$f")" != "$from_pane" ]; }; then
    c_warn "skipped $name: it is not where this regroup put it (relaunched since?) - left as it is"; return 2
  fi
  _rex_place "$to_s" "$blk" --autostart=false; W="$_REX_PT_W"
  if [ "$action" = in_place ]; then
    [ -n "$W" ] || { c_err "cel agent regroup --undo: $name's terminal is no longer in $to_s"; return 1; }
    _rex_cli --autostart=false window rename "$W" "$from_wl" -s "$to_s" >/dev/null 2>&1 \
      || { c_err "cel agent regroup --undo: Rex refused to rename $name's window"; return 1; }
    _regroup_unreceipt "$f" "$to_s" "$from_p" "$from_sc" "$from_h" "$W" || { c_err "cel agent regroup --undo: $name's receipt could not be written"; return 1; }
    printf '%s\x1fin_place' "$to_s" >&3; return 0
  fi
  if [ -n "$into" ]; then newS="$into"; how=joined; [ -z "$W0" ] || how=reopened
  elif _regroup_listed "$from_s" "$_RG_LS"; then newS="$from_s"; how=back
  fi
  # an earlier run of this undo moved the window there, then stopped: it is not moved again
  if [ -z "$W" ] && [ -n "$newS" ]; then _rex_place "$newS" "$blk" --autostart=false; NW="$_REX_PT_W"; fi
  [ -n "$W$NW" ] || { c_err "cel agent regroup --undo: $name's terminal is no longer in $to_s"; return 1; }
  if [ -z "$newS" ]; then
    _regroup_undo_open "$i" "$name" "$from_l" "$(jq -r '.cwd // ""' "$f")" || return 1
    newS="$_RG_US"; W0="$_RG_UW"; how=reopened
  fi
  if [ -n "$W" ]; then
    _rex_cli --autostart=false window move "$W" -s "$to_s" --to "$newS" >/dev/null 2>&1 \
      || { c_err "cel agent regroup --undo: Rex refused to move $name's window"; _regroup_undo_drop "$newS" "$W0"; return 1; }
    _rex_place "$newS" "$blk" --autostart=false; NW="$_REX_PT_W"
    [ -n "$NW" ] || { c_err "cel agent regroup --undo: $name's terminal is not in session $newS"; _regroup_undo_drop "$newS" "$W0"; return 1; }
  fi
  _rex_block_runs "$newS" "$NW" "$blk" "$pid" \
    || { c_err "cel agent regroup --undo: Rex does not report $name's pid $pid as its terminal's child"; return 1; }
  if [ -n "$W0" ] && ! _rex_cli --autostart=false window close -s "$newS" "$W0" >/dev/null 2>&1; then
    # an earlier run of this undo closed it already
    insp="$(_rex_cli --autostart=false session inspect "$newS" --json 2>/dev/null)" \
      && jq -e --arg w "$W0" '(.windows // []) | type == "array" and all(.[]; .window_id != $w)' <<<"$insp" >/dev/null 2>&1 \
      || { c_err "cel agent regroup --undo: Rex refused to close the placeholder window of $newS"; return 1; }
  fi
  _rex_cli --autostart=false window rename "$NW" "$from_wl" -s "$newS" >/dev/null 2>&1 \
    || { c_err "cel agent regroup --undo: Rex refused to rename $name's window"; return 1; }
  _regroup_unreceipt "$f" "$newS" "$from_p" "$from_sc" "$from_h" "$NW" || { c_err "cel agent regroup --undo: $name's receipt could not be written"; return 1; }
  _regroup_registry "$to_pane" "rex/$newS/$blk" || { c_err "cel agent regroup --undo: the reviewer registry could not be updated for $name"; return 1; }
  printf '%s\x1f%s' "$newS" "$how" >&3
}
# A SESSION AN UNDO STEP OPENS IS ITS OWN BEFORE ANYTHING IS PUT IN IT. The record names
# the placeholder window the step will open it with (.moves[i].undo_pending.window_label,
# for this record and move) before `rex new` is asked, then the session and that window
# once Rex answers. So a step that fails, or dies, at any point after Rex opened the
# session leaves the record naming it - by id, or else by its one window, the placeholder,
# when the answer never came - and the undo run again puts the agents in that session
# rather than opening a second one under the same label. A step that fails closes the
# session again while it holds only its placeholder, so a failed step leaves none.
_regroup_undo_pend() { # <index> <placeholder label> [session] [placeholder window]
  local cur
  cur="$(cat -- "$_RG_RECFILE")" || return 1
  _regroup_save "$_RG_RECFILE" "$(jq -c --argjson i "$1" --arg l "$2" --arg s "${3:-}" --arg w "${4:-}" \
    '.moves[$i].undo_pending = ({window_label: $l} + (if $s == "" then {} else {session: $s, window: $w} end))' <<<"$cur")"
}
_regroup_undo_open() { # <index> <name> <session label> <cwd> -> _RG_US (session), _RG_UW (placeholder window); rc 1 said
  local T resp ls
  T="cel-undo-$(basename "$_RG_RECFILE" .json)-$1"
  _RG_US=""; _RG_UW=""
  _regroup_undo_pend "$1" "$T" || { c_err "cel agent regroup --undo: the record could not be written before a session was opened for $2"; return 1; }
  if ! resp="$(_rex_cli --autostart=false new "$3" --cwd "$4" --window "$T" --shell=none --keep-open --json -- /bin/true)" \
     || ! _RG_US="$(jq -er '.session_id' <<<"$resp")" || ! _RG_UW="$(jq -er '.initial_windows[0].window_id' <<<"$resp")"; then
    c_err "cel agent regroup --undo: Rex did not open a session for $2"
    # Rex may have opened it all the same, its answer lost
    ls="$(_regroup_ls)" && _regroup_undo_find "$ls" "$3" "$T" && _regroup_undo_drop "$_RG_US" "$_RG_UW"
    return 1
  fi
  _regroup_undo_pend "$1" "$T" "$_RG_US" "$_RG_UW" \
    || { c_err "cel agent regroup --undo: the record could not name session $_RG_US, opened for $2"; _regroup_undo_drop "$_RG_US" "$_RG_UW"; return 1; }
}
# The session a step opened under <label> whose id never reached the record: the one
# whose only window is the placeholder this undo labelled for that step.
_regroup_undo_find() { # <ls json> <session label> <placeholder label> -> _RG_US, _RG_UW; rc 1 none
  local s insp
  _RG_US=""; _RG_UW=""
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    insp="$(_rex_cli --autostart=false session inspect "$s" --json 2>/dev/null)" || continue
    _RG_UW="$(jq -r --arg l "$3" '(.windows // []) | select(length == 1 and .[0].label == $l) | .[0].window_id // empty' <<<"$insp" 2>/dev/null)"
    [ -z "$_RG_UW" ] || { _RG_US="$s"; return 0; }
  done < <(jq -r --arg l "$2" '.[] | select(.label == $l) | .session_id' <<<"$1")
  return 1
}
# Closes a session a failed step opened while it holds only its placeholder window.
_regroup_undo_drop() { # <session> <placeholder window|"">
  local insp
  [ -n "$2" ] || return 0
  insp="$(_rex_cli --autostart=false session inspect "$1" --json 2>/dev/null)" \
    && jq -e --arg w "$2" '[(.windows // [])[].window_id] == [$w]' <<<"$insp" >/dev/null 2>&1 || return 0
  _rex_cli --autostart=false kill "$1" >/dev/null 2>&1 \
    || c_warn "left session $1, opened by this undo: Rex refused to close it - the undo run again puts the agents in it"
}
# A RERUN JOINS THE SESSION AN EARLIER RUN REOPENED. An undo that skipped an agent or
# stopped part-way leaves the record open, and the owner runs it again. Each move put
# back into a reopened session records that session (.undo_session), so the rerun
# puts the rest of the agents that left the same closed session beside them, while
# Rex lists it. A session an earlier run opened but put no agent in (.undo_pending)
# is the one the rerun reopens for them. When that session is gone too, one new
# session is opened and recorded.
_regroup_undo() { # <record>
  local rec n i rc g S sl wsn prod out skipped=0 name fs fl to how why us uw ul
  local -A reopened=() placeholder=()
  case "$1" in */*) rec="$1" ;; *) rec="$(_regroup_dir)/$1" ;; esac
  rec="$(realpath -m -- "$rec")"
  case "$rec" in "$(_regroup_dir)"/*) ;; *) c_err "cel agent regroup --undo: $1 is not in the regroup folder $(_regroup_dir) - nothing changed"; return 1 ;; esac
  [ -f "$rec" ] || { c_err "cel agent regroup --undo: no record $1 - nothing changed"; return 1; }
  _RG_RECFILE="$rec"; _RG_REC="$(cat -- "$rec")"
  jq -e . >/dev/null 2>&1 <<<"$_RG_REC" || { c_err "cel agent regroup --undo: $rec does not parse - nothing changed"; return 1; }
  jq -e '.undone == null' >/dev/null 2>&1 <<<"$_RG_REC" || { c_err "cel agent regroup --undo: $rec was already undone"; return 1; }
  _RG_LS="$(_regroup_ls)" || { c_err 'cel agent regroup --undo: Rex did not answer (rex ls) - nothing changed'; return 1; }
  # an agent's own session first; a session a step opened, with its placeholder, after
  while IFS=$'\x1f' read -r fs fl us uw ul; do
    [ -n "$fs" ] && [ -z "${reopened[$fs]:-}" ] || continue
    _regroup_listed "$fs" "$_RG_LS" && continue
    if [ -n "$us" ]; then
      _regroup_listed "$us" "$_RG_LS" && { reopened[$fs]="$us"; placeholder[$fs]="$uw"; }
    elif _regroup_undo_find "$_RG_LS" "$fl" "$ul"; then
      reopened[$fs]="$_RG_US"; placeholder[$fs]="$_RG_UW"
    fi
  done < <(jq -r '([.moves[] | select(.undone == true and (.undo_session // "") != "") | [.from.session, .from.label, .undo_session, "", ""]]
      + [.moves[] | select(.undone != true and .undo_pending != null)
         | [.from.session, .from.label, (.undo_pending.session // ""), (.undo_pending.window // ""), .undo_pending.window_label]])[]
      | join("\u001f")' <<<"$_RG_REC")
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    S="$(jq -r .session <<<"$g")"; sl="$(jq -r .session_label_before <<<"$g")"
    if _regroup_listed "$S" "$_RG_LS"; then
      _rex_cli --autostart=false session rename "$S" "$sl" >/dev/null 2>&1 \
        || { _regroup_stop "Rex refused to rename session $S back to $sl"; return 1; }
      c_ok "renamed session $S back to $sl"
    fi
  done < <(jq -c '.products[] | select(.how == "adopted")' <<<"$_RG_REC")
  n="$(jq '.moves | length' <<<"$_RG_REC")"
  for ((i = 0; i < n; i++)); do
    # a moved agent is undone whether or not its move finished (moved, or done)
    jq -e --argjson i "$i" '(.moves[$i].done == true or .moves[$i].moved == true) and (.moves[$i].undone // false) == false' >/dev/null <<<"$_RG_REC" || continue
    IFS=$'\x1f' read -r name fs fl < <(jq -r --argjson i "$i" '.moves[$i] | [.name, .from.session, .from.label] | join("\u001f")' <<<"$_RG_REC")
    rc=0; out="$(_regroup_undo_act "$i" "${fs:+${reopened[$fs]:-}}" "${fs:+${placeholder[$fs]:-}}" 3>&1 >&2)" || rc=$?
    case "$rc" in
      0) IFS=$'\x1f' read -r to how <<<"$out"
         us=""; case "$how" in reopened|joined) us="$to" ;; esac
         [ -z "$fs" ] || placeholder[$fs]=""
         _regroup_mark "$i" "" undone "$us"
         case "$how" in
           in_place) c_ok "gave $name its window back as it was, in session $to" ;;
           back) c_ok "moved $name back into its session $to ($fl)" ;;
           joined) c_ok "moved $name back into session $to ($fl), beside the others that left $fs" ;;
           reopened)
             reopened[$fs]="$to"
             why="its session $fs is gone"
             jq -e --arg s "$fs" 'any(.closed[]?; .session == $s)' >/dev/null 2>&1 <<<"$_RG_REC" && why="this regroup closed its session $fs"
             c_ok "moved $name back into session $to, reopened as $fl: $why, and Rex cannot bring a session id back" ;;
         esac ;;
      2) skipped=1 ;;
      *) _regroup_stop "an undo step for $name failed (said above)"; return 1 ;;
    esac
  done
  if [ "$skipped" = 1 ]; then
    c_warn "undo is not complete: an agent was skipped (said above). The product record is kept and this record stays open - repair the skipped agent by hand, then run the undo again"
  else
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      rm -f -- "$(_rex_product_dir)/$(jq -r .workspace <<<"$g")__$(jq -r .product <<<"$g").json"
    done < <(jq -c '.products[] | select(.how == "adopted")' <<<"$_RG_REC")
    _RG_REC="$(jq -c --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.undone = $at' <<<"$_RG_REC")"
    _regroup_save "$_RG_RECFILE" "$_RG_REC" || return 1
  fi
  printf 'undone: %s\n' "$rec"
  [ "$skipped" = 0 ] || return 1
}
