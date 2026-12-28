# shellcheck shell=bash
# cel gateway - the programs cel did not start that send Claude requests to the gateway (b286).
#
# Once the pools apply, a Claude request with no pool is refused. An apply names what it would cut off that cel started (its runs,
# sandbox agents and box agents, lib/gateway.sh). A program cel did not start (a Pi server on this box, say) is named here, so the
# owner confirms it too. Two reads, neither of which writes, starts or sends anything:
#
#   THE REQUESTS: the gateway's journal (the user unit cel-auth-gateway.service; a gateway in a pane keeps none cel can count on),
#   read in one pass of awk. A request that got an account has a selector line (`| session=<who> ... model=<id>`); an LCP line is
#   one too; a refusal before an account was picked is the 400 line of POST /v1/messages, which names neither model nor session.
#   The session word says who asked: header:<name> is a launch of cel's; claude:<id> is omp or Claude Code, cel's omp route when the
#   model is omp/<id>, and otherwise cannot be told apart from a Claude Code pointed at the gateway by hand (counted apart); lcp:<id>
#   is a program that sends neither, and is the one this names. The awk rule refuses a Claude spelling the same way the apply's
#   _gateway_spelling_after_apply does, and tests/gateway-callers.test.sh holds the two to one table.
#
#   THE PROGRAMS: every process of this user that has a connection to the gateway's port (ss -tnpH) or a value in its environment
#   equal to one of the gateway's client keys. The keys are compared inside this shell: no key is hashed, passed to a process, or
#   printed. cel's own are left out: a live agent of `cel agent list --json` (and what stands under it), a cel-* user unit (the
#   gateway, its door and its proxies), and cel itself (what stands under this look). A role mark does not decide it. Of a chain of
#   programs only the topmost is named. Each is named by its unit, else its program, with its pid and its folder.
#
# Nothing here writes, starts a service or prints an environment value or a command line. What the look cannot read is said as an
# unread line (never as none): see _gwc_report.

[ -n "${_CEL_GATEWAY_CALLERS:-}" ] && return 0
_CEL_GATEWAY_CALLERS=1

# THE JOURNAL, ONE PASS. Input: the gateway's log lines. Args (-v): since ("" for all; "YYYY-MM-DD HH:MM:SS" to split the requests
# before it from after it), keep (the pools that keep an account in the plan, space-separated). Output, tab-separated:
#   F <first line's time>            L <last line's time>
#   S <early> <kind> <model|-> <verdict> <count> <first> <last>   one row per (kind, model, verdict) of the requests that got an account
#   X <early> <count> <first> <last>                               refusals before an account (400, POST /v1/messages, no selector)
# kind: other (lcp:, a program cel did not start), unsure (a bare claude id, or no known session), cel (header:, or claude: on omp/).
# verdict: served, refused (a Claude id with no pool, or a pool the plan does not keep: the apply's rule), unknown (no model named).
_GWC_AWK='
function gwstrip(s) {
  if (s ~ /^(celgw|celgw-codex|ompgw|ompgw-claude|ompgw-codex|gw)\//) sub(/^[^\/]*\//, "", s)
  return s
}
function ompstrip(s) {
  if (s ~ /^(omp|anthropic|claude)\//) sub(/^[^\/]*\//, "", s)
  return s
}
function isclaude(b) {
  return (b ~ /^claude(-|$)/ || b ~ /^(opus|sonnet|haiku|fable|opusplan|best)(\[|$)/)
}
function verdict(s,   pool, bare, p) {
  if (s == "" || s == "default") return "unknown"
  s = ompstrip(gwstrip(s))
  p = index(s, "/")
  if (p) { pool = substr(s, 1, p - 1); bare = substr(s, p + 1) } else { pool = ""; bare = s }
  if (!isclaude(bare)) return "served"
  if (pool != "" && (pool in KEEP)) return "served"
  return "refused"
}
function kindof(sess, model) {
  if (sess ~ /^header:/) return "cel"
  if (sess ~ /^claude:/) return (gwstrip(model) ~ /^omp\//) ? "cel" : "unsure"
  if (sess ~ /^lcp:/) return "other"
  return "unsure"
}
function early_of(ts) {
  if (since == "") return "all"
  return (ts < since) ? "before" : "after"
}
function tokval(rest, key,   i, s) {
  i = index(rest, key)
  if (!i) return ""
  s = substr(rest, i + length(key))
  sub(/[ \t].*$/, "", s)
  return s
}
BEGIN {
  n = split(keep, kp, " ")
  for (i = 1; i <= n; i++) if (kp[i] != "") KEEP[kp[i]] = 1
}
{
  line = $0
  if (substr(line, 1, 1) != "[" || substr(line, 21, 1) != "]") next
  ts = substr(line, 2, 19)
  if (length(ts) != 19 || ts !~ /^[0-9: -]+$/) next
  rest = substr(line, 22)
  if (substr(rest, 1, 2) != " [") next
  e = index(rest, "]")
  if (e < 3) next
  id = substr(rest, 3, e - 3)
  if (!seen || ts < first) first = ts
  if (!seen || ts > last) last = ts
  seen = 1
  if (id == "" || id ~ /^-+$/) next
  if (index(rest, "| session=")) {
    if (!(id in SEL)) { SEL[id] = 1; SESS[id] = tokval(rest, " session="); SEL_TS[id] = ts }
    if (!(id in MDL)) { m = tokval(rest, " model="); if (m != "") MDL[id] = m }
  }
  if (index(rest, "] 400 |") && index(rest, "POST") && index(rest, "\"/v1/messages\"")) {
    if (!(id in REF)) REF[id] = ts
  }
}
END {
  if (!seen) exit
  printf "F\t%s\nL\t%s\n", first, last
  for (id in SEL) {
    m = (id in MDL) ? MDL[id] : ""
    mm = (m == "") ? "-" : m
    key = early_of(SEL_TS[id]) SUBSEP kindof(SESS[id], m) SUBSEP mm SUBSEP verdict(m)
    if (!(key in CNT) || SEL_TS[id] < FST[key]) FST[key] = SEL_TS[id]
    if (!(key in CNT) || SEL_TS[id] > LST[key]) LST[key] = SEL_TS[id]
    CNT[key]++
  }
  for (key in CNT) {
    split(key, p, SUBSEP)
    printf "S\t%s\t%s\t%s\t%s\t%d\t%s\t%s\n", p[1], p[2], p[3], p[4], CNT[key], FST[key], LST[key]
  }
  for (id in REF) {
    if (id in SEL) continue
    e = early_of(REF[id])
    XC[e]++
    if (!(e in XF) || REF[id] < XF[e]) XF[e] = REF[id]
    if (!(e in XL) || REF[id] > XL[e]) XL[e] = REF[id]
  }
  for (e in XC) printf "X\t%s\t%d\t%s\t%s\n", e, XC[e], XF[e], XL[e]
}
'

# The journal rows of the log on stdin (see _GWC_AWK). Args: since ("" for all), keep (one pool a line).
_gwc_scan() {
  awk -v since="$1" -v keep="$(printf '%s' "$2" | tr '\n' ' ')" "$_GWC_AWK"
}

# THE GATEWAY'S LOG. Sets _GWC_LOG (its lines) and _GWC_WHY; rc 1 when they cannot be read, with the reason in _GWC_WHY. Only the
# user unit's journal is read: a gateway in a pane keeps no log cel can count on, and that is said, not read as no requests.
_gwc_journal() {
  _GWC_LOG="" _GWC_WHY=""
  if ! _gateway_unit_active; then
    _GWC_WHY="the gateway runs in a pane, so its log is not kept where cel can read it"; return 1
  fi
  have journalctl || { _GWC_WHY="journalctl is not installed"; return 1; }
  _GWC_LOG="$(journalctl --user -u cel-auth-gateway.service -o cat --no-pager 2>/dev/null)" \
    || { _GWC_LOG=""; _GWC_WHY="journalctl did not answer"; return 1; }
  [ -n "$_GWC_LOG" ] || { _GWC_WHY="journalctl gave no lines for it"; return 1; }
}

# THE GATEWAY'S CLIENT KEYS, read from the key files without minting one (_gwr_read_key: owner-only, a regular file). Sets _GWC_KEYS
# (never printed); rc 1 when none can be read. Compared with the environment values in this shell, never hashed.
_gwc_keys() {
  local f k
  _GWC_KEYS=()
  declare -F _gwr_read_key >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/gateway-rotate.sh"
  for f in "$(_gateway_key_file)" "$(_gateway_key_previous_file)" "$(_gateway_key_next_file)"; do
    k="$(_gwr_read_key "$f")" || continue
    [ -n "$k" ] && _GWC_KEYS+=("$k")
  done
  [ "${#_GWC_KEYS[@]}" -gt 0 ]
}

# THE CONNECTIONS TO THE GATEWAY'S PORT in one look at the TCP table (ss -tnpeH, which shows each socket's owner as uid:<n>; root's show
# none): one line each, "<look> <state> <client end> <owner or -> <pid or ->". rc 1 when the table cannot be read.
_gwc_table() { # <port> <look>
  have ss || return 1
  local out
  out="$(ss -tnpeH 2>/dev/null)" || return 1
  awk -v p=":$1" -v look="$2" '
    $5 ~ (p "$") && ($1 == "ESTAB" || ($1 == "CLOSE-WAIT" && $0 ~ /pid=/)) {
      owner = "-"
      if (match($0, /uid:[0-9]+/)) owner = substr($0, RSTART + 4, RLENGTH - 4)
      n = 0; s = $0
      while (match(s, /pid=[0-9]+/)) { print look, $1, $4, owner, substr(s, RSTART + 4, RLENGTH - 4); s = substr(s, RSTART + RLENGTH); n++ }
      if (!n && $1 == "ESTAB") print look, $1, $4, owner, "-"
    }' <<<"$out"
}

# THE PROGRAMS WITH A CONNECTION TO THE GATEWAY'S PORT, read at two looks half a second apart (rc 1 when the TCP table cannot be read). It
# prints the pid of each program NAMED at either look, one a line, so a program that opens a connection per request is listed by name, and
# "?" once when a connection counts that no look names. A connection that is not named at either look counts when:
#   - its owner is root's or another user's (no uid shown, or another): on EITHER look. Those are not this user's to close, and one that
#     is gone by the second look was there;
#   - its owner is this user's: when its own end is still there on the SECOND look. One closed by then was a request that ended while it
#     was read: it says nothing of a program, and counting it would change the list the owner confirmed, again and again on a box whose
#     requests never stop.
_gwc_conns() { # <port>
  local a b me
  a="$(_gwc_table "$1" 1)" || return 1
  sleep 0.5
  b="$(_gwc_table "$1" 2)" || return 1
  me="$(id -u)"
  printf '%s\n%s\n' "$a" "$b" | awk -v me="$me" '
    NF == 0 { next }
    $5 != "-" { if (!($5 in seen)) { seen[$5] = 1; print $5 }; named[$3] = 1; next }
    $4 == me { if ($1 == 2) mine[$3] = 1; next }
    { other[$3] = 1 }
    END {
      c = 0
      for (e in other) if (!(e in named)) c = 1
      for (e in mine) if (!(e in named)) c = 1
      if (c) print "?"
    }'
}


# THE PIDS OF CEL'S LIVE AGENTS, one a line, from `cel agent list --json`'s rows (one JSON object a line): a Rex row's pid, or a
# Herdr pane's foreground process (herdr pane process-info, as box.sh reads it). One whose process cannot be read is "?agent <name>".
# A box service's row (`service: true`, _gwc_box_service_rows) is "?service <name>", and nothing at all when its pane is gone: its record
# outlives the pane, and a closed pane runs nothing (svc_stop reads that answer the same way).
_gwc_agent_pids() { # <rows>
  local row pid pane name out p what
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    pid="$(jq -r '.pid // empty' <<<"$row")"
    if [[ "$pid" =~ ^[0-9]+$ ]]; then printf '%s\n' "$pid"; continue; fi
    name="$(jq -r '.name // "?"' <<<"$row")"
    pane="$(jq -r '.pane_id // empty' <<<"$row")"
    # a row with neither a pid nor a pane names no process at all: its own line in the list says what is not known about it
    [ -n "$pane" ] || continue
    what="$(jq -r 'if .service == true then "service" else "agent" end' <<<"$row")"
    out="$(herdr pane process-info --pane "$pane" </dev/null 2>&1)" || true
    [ "$what" = agent ] || [[ "$out" != *'"pane_not_found"'* ]] || continue
    local found=0
    while IFS= read -r p; do
      [[ "$p" =~ ^[0-9]+$ ]] || continue
      printf '%s\n' "$p"; found=1
    done < <(jq -r '.result.process_info.foreground_processes[]?.pid // empty' <<<"$out" 2>/dev/null)
    [ "$found" = 1 ] || printf '?%s %s\n' "$what" "$name"
  done <<<"$1"
}

# THE PROGRAMS, one TAB line a program: its pid, its name (its unit's service name, else its program's), its folder ("-" when its
# cwd cannot be read). A caller is a process that is not cel's and has a connection to the gateway, or a client key in its
# environment; a chain stands as its topmost caller. Args: the connected pids (_gwc_conns), the agent pids (_gwc_agent_pids). rc 1
# when the process table cannot be read. The keys are _GWC_KEYS (_gwc_keys).
_gwc_procs() { # <connected pids> <agent lines>
  local proc d pid ppid st comm cg unit item v k envk p hops cwd name excl
  local -A PP=() UN=() CM=() CONN=() ENVK=() ENVU=() AG=() EXC=() CALL=() ROOT=()
  declare -F _gwr_proc >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/gateway-rotate.sh"
  proc="$(_gwr_proc)"
  [ -n "$proc" ] && [ -d "$proc" ] || return 1
  while IFS= read -r p; do [[ "$p" =~ ^[0-9]+$ ]] && CONN[$p]=1; done <<<"$1"
  while IFS= read -r p; do [[ "$p" =~ ^[0-9]+$ ]] && AG[$p]=1; done <<<"$2"
  for d in "$proc"/[0-9]*; do
    pid="${d##*/}"
    [[ "$pid" =~ ^[0-9]+$ ]] && [ -O "$d" ] || continue
    { IFS= read -r st; } 2>/dev/null <"$d/stat" || continue
    st="${st##*) }"; st="${st#* }"; ppid="${st%% *}"
    PP[$pid]="$ppid"
    { IFS= read -r comm; } 2>/dev/null <"$d/comm" || comm=""
    CM[$pid]="${comm:--}"
    { IFS= read -r cg; } 2>/dev/null <"$d/cgroup" || cg=""
    unit="${cg##*/}"
    case "$unit" in *.service) UN[$pid]="$unit" ;; esac
    envk=0
    if { : <"$d/environ"; } 2>/dev/null; then
      while IFS= read -r -d '' item; do
        v="${item#*=}"
        for k in "${_GWC_KEYS[@]}"; do [ "$v" = "$k" ] && { envk=1; break; }; done
        [ "$envk" = 0 ] || break
      done 2>/dev/null <"$d/environ"
    else
      ENVU[$pid]=1
    fi
    ENVK[$pid]="$envk"
  done
  # cel's own: the process itself, what stands under it, a live agent and what stands under one, a cel-* unit and what stands under it
  for pid in "${!PP[@]}"; do
    p="$pid"; hops=0; excl=0
    while :; do
      if [ "$p" = "$$" ] || [ -n "${AG[$p]:-}" ] || [[ "${UN[$p]:-}" == cel-* ]]; then excl=1; break; fi
      [ -n "${PP[$p]:-}" ] || break
      p="${PP[$p]}"; hops=$((hops + 1))
      [ "$hops" -lt 64 ] && [ "$p" -gt 1 ] || break
    done
    EXC[$pid]="$excl"
  done
  for pid in "${!PP[@]}"; do
    [ "${EXC[$pid]}" = 0 ] || continue
    if [ -n "${CONN[$pid]:-}" ] || [ "${ENVK[$pid]}" = 1 ]; then CALL[$pid]=1; fi
  done
  # the topmost caller of each chain stands for it
  for pid in "${!CALL[@]}"; do
    p="$pid"; hops=0
    while [ -n "${PP[$p]:-}" ] && [ -n "${CALL[${PP[$p]}]:-}" ] && [ "$hops" -lt 64 ]; do
      p="${PP[$p]}"; hops=$((hops + 1))
    done
    ROOT[$p]=1
  done
  # a process whose environment is not open to its own user (a protected one, such as ssh-agent, or one that has ended): one line, with
  # no pid, for the standing paragraph (cel's own are left out)
  for pid in "${!ENVU[@]}"; do
    [ "${EXC[$pid]:-1}" = 0 ] && { printf '?environ\n'; break; }
  done
  for pid in "${!ROOT[@]}"; do
    cwd="$(readlink "$proc/$pid/cwd" 2>/dev/null)" || cwd=""
    name="${UN[$pid]:-${CM[$pid]}}"
    printf '%s\t%s\t%s\n' "$pid" "$name" "${cwd:--}"
  done | sort -t$'\t' -k2,2 -k1,1n
}

# The requests of the journal rows (list mode: every request, one count). One JSON object: count (Claude requests without a pool
# from a program cel did not start), models ([{model, count}], the most first), unknown_model (requests from such a program that name
# no model), unsure (bare Claude ids), first and last (of the counted), log_from and log_to (the log's own first and last lines).
_GWC_REQ_JQ='
def rows: split("\n") | map(select(length > 0) | split("\t"));
def cnt: (map(.[5] | tonumber) | add) // 0;
rows as $r
| [$r[] | select(.[0] == "S" and .[1] == $early)] as $s
| ($s | map(select(.[2] == "other" and .[4] == "refused"))) as $ref
| {
    count: ($ref | cnt),
    models: ($ref | group_by(.[3]) | map({model: .[0][3], count: (map(.[5] | tonumber) | add)}) | sort_by([-.count, .model])),
    unknown_model: ($s | map(select(.[2] == "other" and .[4] == "unknown")) | cnt),
    unsure: ($s | map(select(.[2] == "unsure" and .[4] == "refused")) | cnt),
    first: (if ($ref | length) == 0 then null else ($ref | map(.[6]) | min) end),
    last: (if ($ref | length) == 0 then null else ($ref | map(.[7]) | max) end),
    log_from: ($r | map(select(.[0] == "F")) | .[0][1]),
    log_to: ($r | map(select(.[0] == "L")) | .[0][1])
  }'
_gwc_requests() { # <rows> <bucket: all, or before (the split a since time makes)> -> the requests object
  jq -Rs -c --arg early "$2" "$_GWC_REQ_JQ" <<<"$1"
}

# THE REFUSALS BEFORE AN ACCOUNT WAS PICKED (the 400 lines, which name neither a model nor a session), one bucket of the split the scan
# made (before or after the since time): {count, first, last}, or null when there are none. Args: the scan rows, the bucket.
_gwc_refused_before() {
  jq -Rs -c --arg b "$2" '
    split("\n") | map(select(length > 0) | split("\t")) | map(select(.[0] == "X" and .[1] == $b))
    | if length == 0 then null
      else {count: (map(.[2] | tonumber) | add), first: (map(.[3]) | min), last: (map(.[4]) | max)} end' <<<"$1"
}

# THE RECORD OF WHAT THE STEWARD MAILED about the gateway's other callers (callers-said.json in the gateway's state dir): the apply it
# was for (applied_at) and whether it has mailed for that apply. It holds no key.
_gwc_said_file() { printf '%s/callers-said.json' "$(gateway_state_dir)"; }

# The steward's sentence about the models programs asked for before the apply, as far back as the log goes. Args: the requests object
# (the before bucket; null when the log could not be read), and the apply's time, local. Empty when there is no log to say it from.
_gwc_before_text() {
  local r="$1" since="$2" lf models
  [ "$r" != null ] || return 0
  lf="$(jq -r '.log_from // ""' <<<"$r")"
  [ -n "$lf" ] || return 0
  if [[ "$lf" > "$since" || "$lf" == "$since" ]]; then
    printf "The gateway's log starts at %s, after the apply, so it does not say which models programs asked for before the apply." "$lf"
    return 0
  fi
  models="$(jq -r '[.models[] | "\(.model) (\(.count))"] | join(", ")' <<<"$r")"
  if [ -z "$models" ]; then
    printf 'Before the apply, as far back as the log goes (to %s), no program cel did not start asked for a Claude model without a pool.' "$lf"
  else
    printf 'Before the apply, as far back as the log goes (to %s), programs cel did not start asked for a Claude model without a pool: %s.' "$lf" "$models"
  fi
}

# The programs of a report (JSON) whose names are given (one a line): "name in folder", joined by commas.
_gwc_program_list() { # <report> <names>
  jq -r --argjson want "$(printf '%s\n' "$2" | jq -Rsc 'split("\n") | map(select(length > 0))')" '
    .programs[] | select(.name as $n | $want | index($n)) | "\(.name) in \(.folder // "a folder that cannot be read")"' <<<"$1" \
    | paste -sd, | sed 's/,/, /g'
}

# The request count in words: "1 Claude request", "4 Claude requests".
_gwc_plural() { # <n> <word>
  if [ "$1" = 1 ]; then printf '%s %s' "$1" "$2"; else printf '%s %ss' "$1" "$2"; fi
}

# The sentence the owner reads about the requests. Args: the requests object (not null).
_gwc_requests_text() { # <requests object>
  local j="$1" n u s from to logfrom mtxt text
  n="$(jq -r '.count' <<<"$j")"; u="$(jq -r '.unknown_model' <<<"$j")"; s="$(jq -r '.unsure' <<<"$j")"
  from="$(jq -r '.first // ""' <<<"$j")"; to="$(jq -r '.last // ""' <<<"$j")"; logfrom="$(jq -r '.log_from // ""' <<<"$j")"
  mtxt="$(jq -r '[.models[] | "\(.model) (\(.count))"] | join(", ")' <<<"$j")"
  if [ "$n" -gt 0 ]; then
    text="$(_gwc_plural "$n" "Claude request") without a pool came from programs cel did not start, in the gateway's log: $mtxt"
    [ "$u" -eq 0 ] || text+=", and $u more whose model the log does not name"
    text+=". The first was $from and the last $to."
  elif [ "$u" -gt 0 ]; then
    text="No Claude request without a pool came from a program cel did not start, in the gateway's log, but $u whose model the log does not name."
  else
    text="No Claude request without a pool came from a program cel did not start, in the gateway's log."
  fi
  text+=" The gateway's log goes back to $logfrom."
  if [ "$s" -gt 0 ]; then
    text+=" A further $(_gwc_plural "$s" "request") sent a bare Claude id, which the log cannot tell apart from a Claude Code pointed at the gateway by hand."
  fi
  printf '%s' "$text"
}

# The settings sentence for one program: a Claude model with a pool before it, the default pool's real name when there is one, and
# an example model from the models the log saw. Args: name, pid, folder, default pool, example model.
_gwc_program_text() {
  local pool="${4:-}" model="${5:-}" ex where=""
  if [ -n "$pool" ]; then ex="$pool/${model:-claude-...}"; else ex="<pool>/${model:-claude-...}"; where=", where <pool> is one of your pools"; fi
  printf '%s (pid %s, folder %s) is running and is not started by cel. Its Claude requests without a pool are refused once the pools apply. Its settings need a Claude model with a pool before it, such as %s%s; cel does not change them.' \
    "$1" "$2" "$3" "$ex" "$where"
}

# The cannot-tell paragraph, said once under the list (a2).
_GWC_CANNOT='Cel cannot tell from the log which program sent which request. A program that is not running now, or one on another machine, is counted in the requests but not named. A Claude Code pointed at the gateway by hand sends a bare Claude id, as cel'"'"'s own Claude Code can, so the log cannot tell those two apart. A program that hides its environment from its own user is not looked at: its key cannot be compared.'

# The unread lines this look has (what it cannot read is said, never shown as none). Each is cel's own words in text.
_GWC_UNREAD=()
_gwc_unread() { # <line> <why>
  _GWC_UNREAD+=("$(jq -nc --arg l "$1" --arg w "$2" '{line: $l, why: $w, text: ("cannot tell about " + $l + ": " + $w)}')")
}
_gwc_arr() { # [entry...] -> a JSON array, [] for none
  if [ "$#" -eq 0 ]; then printf '[]'; else printf '%s\n' "$@" | jq -sc .; fi
}

# THE REPORT. Args: the pools that keep an account in the plan (one a line), the time the requests are split at ("" for none), the
# box's agent rows (one JSON object a line). Prints one JSON object:
#   requests  the requests object (_gwc_requests), or null when the log cannot be read
#   programs  [{name, pid, folder, text}] the programs running now that cel did not start
#   unread    [{line, why, text}] what cannot be read
#   cannot_tell  the paragraph, or null when there is no log, no program and no hidden environment to tell about
# THE BOX'S OWN SERVICES, one row a service ({name, pane_id, service}), for the pane each one runs in. A box service is a pane, not a unit: the
# gateway's door calls the gateway per request, so its pane's process is cel's and is left out, with what stands under it (as an agent is).
_gwc_box_service_rows() {
  local f
  for f in "$(dirname "$(svc_box_state_file x)")"/*.json; do
    [ -f "$f" ] || continue
    jq -c '{name: .name, pane_id: (.pane // empty), service: true}' "$f" 2>/dev/null || true
  done
}

_gwc_report() { # <keep> <since> <agent rows>
  local keep="$1" since="$2" rows="" req="null" refused="null" progs="[]" cannot="" conns="" agents="" procs="" dp="" example="" line u envu=""
  _GWC_UNREAD=()
  if _gwc_journal; then
    rows="$(_gwc_scan "$since" "$keep" <<<"$_GWC_LOG")"
    if grep -q "^F"$'\t' <<<"$rows"; then
      if [ -n "$since" ]; then
        req="$(_gwc_requests "$rows" before)"
        refused="$(_gwc_refused_before "$rows" after)"
      else
        req="$(_gwc_requests "$rows" all)"
      fi
    else
      rows=""
      _gwc_unread "the gateway's log" "its lines have no time on them, so none can be read"
    fi
  else
    _gwc_unread "the gateway's log" "$_GWC_WHY"
  fi
  _gwc_keys || _gwc_unread "the gateway's key" "it cannot be read, so a program that holds it cannot be told"
  if conns="$(_gwc_conns "$(gateway_port)")"; then
    if grep -qx '?' <<<"$conns"; then _gwc_unread "a connection to the gateway" "its program cannot be read"; fi
  else
    conns=""; _gwc_unread "the gateway's connections" "ss did not answer"
  fi
  agents="$(_gwc_agent_pids "$(printf '%s\n%s' "$3" "$(_gwc_box_service_rows)")")"
  while IFS= read -r line; do
    case "$line" in \?*) _gwc_unread "${line#?}" "its process cannot be read, so it may be taken for a program" ;; esac
  done <<<"$agents"
  if procs="$(_gwc_procs "$conns" "$agents")"; then :; else
    procs=""; _gwc_unread "the running programs" "the process list cannot be read"
  fi
  # A HIDDEN ENVIRONMENT IS SAID IN THE PARAGRAPH, NOT AS AN UNREAD LINE: a box with a user session always runs such a process, so the
  # line would never go, and one that comes and goes would move the sum the owner confirms.
  ! grep -qx '?environ' <<<"$procs" || envu=1
  procs="$(grep -v '^?' <<<"$procs" || true)"
  dp="$(cel_config_get gateway default_pool 2>/dev/null)" || dp=""
  if [ "$req" != null ]; then
    example="$(jq -r '.models[0].model // ""' <<<"$req")"
    req="$(jq -c --arg t "$(_gwc_requests_text "$req")" '. + {text: $t}' <<<"$req")"
  fi
  progs="$(while IFS=$'\t' read -r pid name folder; do
      [ -n "$pid" ] || continue
      jq -nc --arg name "$name" --argjson pid "$pid" --arg folder "$folder" \
        --arg text "$(_gwc_program_text "$name" "$pid" "$folder" "$dp" "$example")" \
        '{name: $name, pid: $pid, folder: (if $folder == "-" then null else $folder end), text: $text}'
    done <<<"$procs" | jq -sc .)"
  if [ "$req" != null ] || [ "$progs" != "[]" ] || [ -n "$envu" ]; then cannot="$_GWC_CANNOT"; fi
  jq -nc --argjson requests "$req" --argjson programs "$progs" --argjson unread "$(_gwc_arr "${_GWC_UNREAD[@]+"${_GWC_UNREAD[@]}"}")" \
    --argjson refused "$refused" --arg cannot "$cannot" '{requests: $requests, programs: $programs, unread: $unread, cannot_tell: (if $cannot == "" then null else $cannot end), refused_before_account: $refused}'
}
