# shellcheck shell=bash
# cel serve: explicitly owned, cgroup-accounted long-running development servers.
#
# A ledgered server lives on a TTL (default 8h) and an idle limit, and the
# steward's serve_sweep step (rust/crates/cel-steward) stops it when either
# runs out - or it is PERMANENT
# (`cel serve adopt <unit|pid> --permanent`): an agent's standing box service,
# such as a product's live app in a persistent user unit that its own
# follow-main unit recreates. A permanent server has no TTL and no idle or
# pressure limit; no sweep stops it (serve_sweep, preview_sweep, the orphan
# reaper), and only `cel serve stop` by its owner or a person ends it. A unit
# is matched by its NAME, so systemd recreating it is the same server; one
# that stays gone past the re-creation window (or a pid that exits) is
# dropped from the registry with one note to its owner - never restarted.
[ -n "${_CEL_SERVE:-}" ] && return 0
_CEL_SERVE=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/memory.sh
. "${BASH_SOURCE[0]%/*}/memory.sh"
# shellcheck source=lib/boxguard.sh
. "${BASH_SOURCE[0]%/*}/boxguard.sh"
# shellcheck source=lib/identity.sh
. "${BASH_SOURCE[0]%/*}/identity.sh"
# shellcheck source=lib/services.sh
. "${BASH_SOURCE[0]%/*}/services.sh"   # svc_cel_units, svc_box_cmds: the plane's own services

_serve_state() { printf '%s' "${CEL_SERVE_STATE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/servers}"; }
_serve_systemctl() { "${CEL_SERVE_SYSTEMCTL:-systemctl}" --user "$@"; }
_serve_systemd_run() { "${CEL_SERVE_SYSTEMD_RUN:-systemd-run}" --user "$@"; }
_serve_now() { if [ -n "${CEL_SERVE_NOW:-}" ]; then printf '%s' "$CEL_SERVE_NOW"; else printf '%(%s)T' -1; fi; }
# A process's start time (stat field 22), read with builtins: it is what tells
# a pid from the same number reused, and `cel fleet` pays for every process.
_serve_pid_start_in() { # <proc-root> <pid>
  local line="" rest
  local -a f=()
  { IFS= read -r line < "$1/$2/stat"; } 2>/dev/null || [ -n "$line" ] || return 0
  rest="${line##*)}"   # comm may hold spaces and ')': fields follow the LAST ')'
  read -ra f <<<"$rest"
  printf '%s' "${f[19]:-}"
}
_serve_pid_start() { _serve_pid_start_in /proc "$1"; }
_serve_rss_mb() { # <pid> -> VmRSS in MB, read with builtins
  local k v rest
  { while read -r k v rest; do
      [ "$k" = VmRSS: ] && { printf '%s' "$((v / 1024))"; return 0; }
    done < "/proc/$1/status"; } 2>/dev/null
  printf 0
}
_serve_mark_request() { # <name>
  local f now
  f="$(_serve_file "$1")"; [ -f "$f" ] || return 1
  now="$(_serve_now)"
  local tmp; tmp="$(mktemp "$(_serve_state)/.request.XXXXXX")"
  jq --argjson at "$now" '.last_request_at=$at' "$f" > "$tmp" && chmod 600 "$tmp" && mv "$tmp" "$f"
}
_serve_name_ok() { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,47}$ ]]; }
_serve_file() { printf '%s/%s.json' "$(_serve_state)" "$1"; }

serve_start() { # <name> <owner> <workspace> <ttl-seconds> <port> -- <command...>
  local name="$1" owner="$2" ws="$3" ttl="$4" port="$5"; shift 5
  [ "${1:-}" = -- ] && shift || die 'cel serve start: expected -- before command'
  [ $# -gt 0 ] || die 'cel serve start: command required'
  _serve_name_ok "$name" || die 'cel serve start: invalid name'
  [[ "$ttl" =~ ^[1-9][0-9]*$ ]] || die 'cel serve start: ttl must be positive seconds'
  [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -le 65535 ] || die 'cel serve start: invalid port'
  [[ "$owner" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || die 'cel serve start: invalid owner'
  [[ "$ws" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || die 'cel serve start: invalid workspace'
  local d unit worktree now tmp cmd f
  d="$(_serve_state)"; mkdir -p "$d"; chmod 700 "$d"
  f="$(_serve_file "$name")"
  [ ! -e "$f" ] || die "cel serve start: $name already recorded"
  unit="cel-serve-$name"; worktree="${CEL_SERVE_WORKTREE:-$(pwd -P)}"; now="$(_serve_now)"
  printf -v cmd '%q ' "$@"
  # A transient unit of this name that is still LOADED blocks systemd-run
  # ("already loaded or has a fragment file"): a server that was stopped and
  # exited non-zero (a dev server killed by SIGTERM does) stays loaded as
  # failed. A running one is refused; a dead one is cleared. New units are
  # collected even when they fail, so the next start has a free name.
  if _serve_systemctl is-active --quiet "$unit.service" 2>/dev/null; then
    die "cel serve start: $unit is still running - cel serve stop $name first"
  fi
  _serve_systemctl reset-failed "$unit.service" >/dev/null 2>&1 || true
  # THE LEDGER ROW COMES FIRST. Only a ledgered server may be stopped, so a
  # unit launched before its record was written could outlive a failed write
  # with nothing able to stop it. The record is published (no-clobber: a
  # concurrent start of the same name loses here, before it launches) and the
  # unit launched second; a launch that fails takes its record back.
  tmp="$(mktemp "$d/.serve.XXXXXX")" || die "cel serve start: cannot write the ledger in $d"
  if ! jq -n --arg name "$name" --arg unit "$unit" --arg owner "$owner" --arg workspace "$ws" \
      --arg worktree "$worktree" --argjson started "$now" --argjson ttl "$ttl" --argjson port "$port" \
      --arg command "$cmd" '{name:$name,unit:$unit,owner:$owner,workspace:$workspace,worktree:$worktree,started_at:$started,ttl_seconds:$ttl,port:$port,last_request_at:$started,command:$command}' > "$tmp" \
    || ! chmod 600 "$tmp"; then
    rm -f "$tmp"; die "cel serve start: could not write the ledger record for $name - nothing started"
  fi
  if ! ln "$tmp" "$f" 2>/dev/null; then
    rm -f "$tmp"; die "cel serve start: $name already recorded"
  fi
  rm -f "$tmp"
  _serve_systemd_run --unit="$unit" --property="WorkingDirectory=$worktree" \
    --property="MemoryAccounting=yes" --property="CollectMode=inactive-or-failed" \
    --property="Description=cel serve $name ($owner, $ws)" \
    -- /bin/bash -lc "$cmd" || { rm -f "$f"; die "cel serve start: could not start $unit"; }
}

_serve_cgroup_memory() { # <unit> -> memory current MB
  local path
  path="$(_serve_systemctl show -p ControlGroup --value "${1%.service}.service" 2>/dev/null || true)"
  [ -n "$path" ] || { printf 0; return; }
  awk '{print int($1/1048576)}' "${CEL_SERVE_CGROUP_ROOT:-/sys/fs/cgroup}${path}/memory.current" 2>/dev/null || printf 0
}

# EVERY RECORD, AT A CONSTANT COST: `cel fleet` and the dashboard read this on
# their budgeted paths. One jq reads all the records, one batched `systemctl
# show` names every unit's cgroup, memory and pid identity are read with
# builtins, and one jq assembles the answer. No record, no process at all. A
# record that does not parse is skipped.
serve_list_json() {
  local d now records='' line kind unit pid start i=0 mems='' path mb out id cur='' f
  local -a rows=() ids=()
  local -A cg=()
  d="$(_serve_state)"
  compgen -G "$d/*.json" >/dev/null || { printf '[]\n'; return 0; }
  now="$(_serve_now)"
  # the records as one array, then one line per record (fields split by
  # US: a tab is whitespace to `read`, and empty fields would collapse)
  local prog='. as $r | ($r | tojson), ($r[] | [(.kind // "unit"), (.unit // ""), ((.pid // 0) | tostring), (.pid_start // "")] | join("\u001f"))'
  out="$(jq -rn "[inputs] | $prog" "$d"/*.json 2>/dev/null)" \
    || out="$(for f in "$d"/*.json; do jq -c . "$f" 2>/dev/null; done | jq -rs "$prog")"
  { IFS= read -r records; while IFS= read -r line; do rows+=("$line"); done; } <<<"$out"
  [ -n "$records" ] || { printf '[]\n'; return 0; }
  for line in "${rows[@]}"; do
    IFS=$'\x1f' read -r kind unit pid start <<<"$line"
    [ "$kind" = pid ] || [ -z "$unit" ] || ids+=("${unit%.service}.service")
  done
  if [ "${#ids[@]}" -gt 0 ]; then
    while IFS= read -r line; do
      case "$line" in
        Id=*) cur="${line#Id=}" ;;
        ControlGroup=*) [ -z "$cur" ] || cg[$cur]="${line#ControlGroup=}" ;;
      esac
    done < <(_serve_systemctl show -p Id -p ControlGroup "${ids[@]}" 2>/dev/null)
  fi
  for line in "${rows[@]}"; do
    IFS=$'\x1f' read -r kind unit pid start <<<"$line"
    mb=0
    if [ "$kind" = pid ]; then
      if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && [ -n "$start" ] && [ "$(_serve_pid_start "$pid")" = "$start" ]; then mb="$(_serve_rss_mb "$pid")"; fi
    elif [ -n "$unit" ]; then
      id="${unit%.service}.service"; path="${cg[$id]:-}"
      if [ -n "$path" ]; then
        mb=""; { read -r mb < "${CEL_SERVE_CGROUP_ROOT:-/sys/fs/cgroup}$path/memory.current"; } 2>/dev/null || true
        if [[ "$mb" =~ ^[0-9]+$ ]]; then mb=$((mb / 1048576)); else mb=0; fi
      fi
    fi
    mems="$mems$i"$'\t'"$mb"$'\n'
    i=$((i + 1))
  done
  jq -n --argjson r "$records" --arg mems "$mems" --argjson now "$now" '
    ($mems | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: (.[1] | tonumber)}) | from_entries) as $m
    | [$r | to_entries[] | .value + {
        age_seconds: ($now - (.value.started_at // $now) + ((.value.initial_age_seconds // 0) | if type == "number" then . else 0 end)),
        memory_mb: ($m[.key | tostring] // 0), managed: true, permanent: (.value.permanent == true)}]
    | sort_by(-.memory_mb)'
}

serve_unit_stop() { # <unit> -- require exact durable ledger ownership
  local unit="$1" id f
  [[ "$unit" =~ ^[a-zA-Z0-9_.@-]{1,160}$ ]] || return 1
  for f in "$(_serve_state)"/*.json; do
    [ -f "$f" ] || continue
    [ "$(jq -r '.unit // ""' "$f" 2>/dev/null)" = "$unit" ] || continue
    id="$unit"; [[ "$id" == *.service ]] || id="$id.service"
    # A server that already exited on its own was collected
    # (CollectMode=inactive-or-failed): stop says "not loaded", and that IS
    # stopped - otherwise its record could never be cleared. A unit still
    # loaded that refuses to stop is a real failure.
    if ! _serve_systemctl stop "$id" 2>/dev/null; then
      [ "$(_serve_systemctl show -p LoadState --value "$id" 2>/dev/null)" = not-found ] || return 1
    fi
    # a server that exits non-zero on SIGTERM is left failed and loaded
    _serve_systemctl reset-failed "$id" >/dev/null 2>&1 || true
    return 0
  done
  return 1
}

# Whether a user unit is there: `present` (active, or on its way up or down),
# `gone` (not loaded, or loaded and inactive or failed) or `unknown` - a user
# manager that cannot be asked is never read as a unit that is gone.
_serve_unit_state() { # <unit> -> present | gone | unknown
  local id="${1%.service}.service" out line load='' active=''
  out="$(_serve_systemctl show "$id" -p LoadState -p ActiveState 2>/dev/null)" || { printf unknown; return 0; }
  while IFS= read -r line; do
    case "$line" in LoadState=*) load="${line#*=}" ;; ActiveState=*) active="${line#*=}" ;; esac
  done <<<"$out"
  if [ "$load" = not-found ]; then printf gone; return 0; fi
  case "$active" in
    active|activating|reloading|deactivating|refreshing) printf present ;;
    inactive|failed) printf gone ;;
    *) printf unknown ;;
  esac
}
# Whether a unit is dead for good: not loaded at all, or loaded but inactive
# (or failed) with no main pid. A user manager that cannot answer is not dead.
_serve_unit_dead() { # <unit>
  local id="${1%.service}.service" out line load='' active='' main=''
  out="$(_serve_systemctl show "$id" -p LoadState -p ActiveState -p MainPID 2>/dev/null)" || return 1
  while IFS= read -r line; do
    case "$line" in LoadState=*) load="${line#*=}" ;; ActiveState=*) active="${line#*=}" ;; MainPID=*) main="${line#*=}" ;; esac
  done <<<"$out"
  [ "$load" = not-found ] && return 0
  case "$active" in inactive|failed) [ -z "$main" ] || [ "$main" = 0 ] ;; *) return 1 ;; esac
}
# Whether a pid record's process is still the one registered: same pid, same
# start time. A pid that exited, or whose number another process now holds,
# is not.
_serve_pid_live() { # <row>
  local pid start
  pid="$(jq -r '.pid // 0' <<<"$1")"; start="$(jq -r '.pid_start // ""' <<<"$1")"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && [ -n "$start" ] && [ "$(_serve_pid_start "$pid")" = "$start" ]
}
# Who a server is registered to: the owner of the record naming this unit (by
# its unit, whatever the record is called) or this pid. Status 1: nobody's.
_serve_registered_owner() { # <unit|pid> -> owner
  local f
  if [[ "$1" =~ ^[0-9]+$ ]]; then
    f="$(_serve_file "pid-$1")"
    [ -f "$f" ] || return 1
    jq -r '.owner // ""' "$f" 2>/dev/null; return 0
  fi
  for f in "$(_serve_state)"/*.json; do
    [ -f "$f" ] || continue
    jq -er --arg u "${1%.service}" 'select((.kind // "unit") != "pid" and ((.unit // "") | sub("\\.service$"; "")) == $u) | .owner // ""' "$f" 2>/dev/null && return 0
  done
  return 1
}

# Every registered permanent server, as `pid <n> <start>` or `unit <name>` lines, for
# the sweeps that must never touch one (lib/orphans.sh). Read with builtins
# first: no record that mentions `permanent`, no process.
serve_permanent_ids() {
  local f body
  for f in "$(_serve_state)"/*.json; do
    [ -f "$f" ] || continue
    body=""; IFS= read -r -d '' body < "$f" 2>/dev/null || true
    [[ "$body" == *'"permanent"'* ]] || continue
    jq -r 'select(.permanent == true) | if (.kind // "unit") == "pid" then "pid \(.pid) \(.pid_start // "")" else "unit \(.unit)" end' "$f" 2>/dev/null || true
  done
}

# A PERMANENT SERVER IS ITS OWNER'S, OR A PERSON'S, to register and to stop: a
# registration shields it from every sweep, and only its owner or a person
# can undo it. A person's own shell (no agent launch above it, lib/identity.sh
# cel_agent_role) may act for any owner; an agent only as the alias its launch
# fixed (CEL_INBOX_ME, checked against the launch's environ), and only when
# that alias is the owner. An agent that shed CEL_ROLE is still an agent, and
# proves no alias - refused. The sweeps never come here: they skip it.
_serve_owner_or_person() { # <verb> <owner> <what> -> dies unless the caller may
  local verb="$1" owner="$2" what="$3" role
  role="$(cel_agent_role)"
  [ -n "$role" ] || return 0
  [ -n "${CEL_ROLE:-}" ] && [ -n "${CEL_INBOX_ME:-}" ] \
    || die "cel serve $verb: $what - an agent acts only for itself, and this agent ($role) does not say which alias it is; nothing changed"
  cel_launch_identity "cel serve $verb"
  [ "$(cel_alias_norm "$CEL_INBOX_ME")" = "$(cel_alias_norm "$owner")" ] \
    || die "cel serve $verb: $what - an agent acts only for itself, not as $CEL_INBOX_ME for $owner; nothing changed"
}
_serve_stop_authorised() { # <row>
  [ "$(jq -r '.permanent // false' <<<"$1")" = true ] || return 0
  local name owner
  name="$(jq -r '.name // ""' <<<"$1")"; owner="$(jq -r '.owner // ""' <<<"$1")"
  _serve_owner_or_person stop "$owner" "$name is a permanent server of $owner, and only its owner or a person stops it"
}

serve_stop() { # <name|unit|pid>
  local id="$1" f unit row kind pid
  if _serve_name_ok "$id" && [ -f "$(_serve_file "$id")" ]; then
    f="$(_serve_file "$id")"
  elif [[ "$id" =~ ^cel-serve-([A-Za-z0-9][A-Za-z0-9_.-]{0,47})$ ]] && [ -f "$(_serve_file "${BASH_REMATCH[1]}")" ]; then
    f="$(_serve_file "${BASH_REMATCH[1]}")"
  elif [[ "$id" =~ ^[0-9]+$ ]]; then
    f="$(_serve_file "pid-$id")"
  else
    die 'cel serve stop: only a ledgered server can be stopped'
  fi
  [ -f "$f" ] || die 'cel serve stop: server is not ledgered'
  row="$(jq -c . "$f")"; kind="$(jq -r '.kind // "unit"' <<<"$row")"
  _serve_stop_authorised "$row"
  # A server already gone leaves only its registration: clear that and signal
  # nothing - a reused pid belongs to some other process now.
  if [ "$kind" = pid ]; then
    pid="$(jq -r '.pid' <<<"$row")"
    if ! _serve_pid_live "$row"; then
      rm -f "$f"
      printf 'pid-%s was already gone (or its pid was reused); registration removed, nothing was stopped\n' "$pid"
      return 0
    fi
    kill -TERM "$pid" || return $?
    rm -f "$f"
    return 0
  else
    unit="$(jq -r '.unit' <<<"$row")"
    if _serve_unit_dead "$unit"; then
      rm -f "$f"
      printf '%s (unit %s) was already gone; registration removed, nothing was stopped\n' "$(jq -r '.name // ""' <<<"$row")" "$unit"
      return 0
    fi
    serve_unit_stop "$unit" || return $?
    rm -f "$f"
  fi
}

# One running user unit as an adopt row: its main pid, the port that pid
# listens on, its cgroup's memory, age and working directory.
_serve_unit_row() { # <unit> [execstart]
  local short="${1%.service}" execstart="${2-}" mainpid mem cwd='' age=0 port=0
  [ $# -ge 2 ] || execstart="$(_serve_systemctl show "$short.service" -p ExecStart --value 2>/dev/null || true)"
  mainpid="$(_serve_systemctl show "$short.service" -p MainPID --value 2>/dev/null || printf 0)"
  [[ "$mainpid" =~ ^[0-9]+$ ]] || mainpid=0
  mem="$(_serve_cgroup_memory "$short")"
  if [ "$mainpid" -gt 0 ]; then
    cwd="$(readlink -f "${CEL_SERVE_PROC_ROOT:-/proc}/$mainpid/cwd" 2>/dev/null || true)"
    age="$(ps -o etimes= -p "$mainpid" 2>/dev/null | tr -d ' ' || true)"
    [[ "$age" =~ ^[0-9]+$ ]] || age=0
    port="$(ss -H -ltnp 2>/dev/null | awk -v p="pid=$mainpid," 'index($0,p) && !found {x=$4; sub(/^.*:/,"",x); print x; found=1}')"
    [[ "$port" =~ ^[0-9]+$ ]] || port=0
  fi
  jq -cn --arg unit "$short" --arg command "$execstart" --arg cwd "$cwd" \
    --argjson pid "$mainpid" --argjson mem "$mem" --argjson age "$age" --argjson port "$port" \
    '{unit:$unit,pid:(if $pid==0 then null else $pid end),port:$port,memory_mb:$mem,age_seconds:$age,worktree:$cwd,command:$command,managed:false}'
}

# THE SCAN'S BUILDING BLOCKS. A scan reads /proc with builtins only: a process
# per row is what made it cost seconds. Results are left in REPLY (or _js, a
# JSON string), since a $(...) is a process too. A process can end between any
# two reads: a file that is gone reads as empty, and never ends a `set -e` caller.
_serve_read_cmdline() { # <proc> <pid> -> REPLY: argv joined by spaces, as tr '\0' ' ' made it
  local part=''
  REPLY=''
  while IFS= read -r -d '' part; do REPLY+="$part "; done 2>/dev/null < "$1/$2/cmdline" || true
  [ -n "$part" ] && REPLY+="$part"
  return 0
}
_serve_pid_start_into() { # <proc> <pid> -> REPLY: the start time (stat field 22), empty when unreadable
  local line='' rest
  local -a f=()
  { IFS= read -r line < "$1/$2/stat"; } 2>/dev/null || true
  rest="${line##*)}"; read -ra f <<<"$rest"
  REPLY="${f[19]:-}"
  return 0
}
_serve_age_of() { # <proc> <pid> -> REPLY: whole seconds since the process started, 0 when unknown
  local line='' rest up ip fp now start
  local -a f=()
  REPLY=0
  { IFS= read -r line < "$1/$2/stat"; } 2>/dev/null || return 0
  rest="${line##*)}"; read -ra f <<<"$rest"
  [[ "${f[19]:-}" =~ ^[0-9]+$ ]] || return 0
  { read -r up _ < /proc/uptime; } 2>/dev/null || return 0
  ip="${up%%.*}"; fp="${up#*.}00"; fp="${fp:0:2}"
  # USER_HZ is 100 on every Linux: a stat start time is in centiseconds
  now=$(( 10#$ip * 100 + 10#$fp )); start=$(( 10#${f[19]} ))
  if (( now > start )); then REPLY=$(( (now - start) / 100 )); fi
  return 0
}
_serve_status_field_into() { # <proc> <pid> <Key:> -> REPLY: that line's value in /proc/<pid>/status, empty when absent
  local k v _
  REPLY=''
  while read -r k v _; do
    if [ "$k" = "$3" ]; then REPLY="$v"; return 0; fi
  done 2>/dev/null < "$1/$2/status" || true
  return 0
}
_serve_cmd_has_ssh_flag() { # <proc> <pid> -> 0 when its argv has the flag _cel_hermes_desktop_server reads
  local part=''
  while IFS= read -r -d '' part || [ -n "$part" ]; do # the last one may have no NUL after it
    [[ "$part" == --ssh-session-token-file* ]] && return 0
  done 2>/dev/null < "$1/$2/cmdline"
  return 1
}
# Properties of many units from ONE systemctl: each unit's block, as printed
# after its Id= line, into the associative array named <array>. A value can hold
# newlines (a script in an argv), so a block starts only at an Id= line that
# follows an empty line and names a unit asked for and not met yet. A unit
# systemctl gave no block for gets no entry.
_serve_show_into() { # <array> <property,...> <unit...>
  local -n _blocks="$1"
  local props=() p u line cur='' blank=1
  local -A left=()
  for p in ${2//,/ }; do props+=(-p "$p"); done
  shift 2
  for u in "$@"; do left[$u]=1; done
  while IFS= read -r line; do
    u="${line#Id=}"
    if [ "$blank" = 1 ] && [ "$u" != "$line" ] && [ -n "$u" ] && [ -n "${left[$u]:-}" ]; then
      cur="$u"; left[$u]=''; _blocks[$u]=''; blank=0
      continue
    fi
    blank=0; [ -n "$line" ] || blank=1
    [ -z "$cur" ] || _blocks[$cur]+="$line"$'\n'
  done < <(_serve_systemctl show -p Id "${props[@]}" "$@" 2>/dev/null)
  for u in "${!_blocks[@]}"; do
    while [[ "${_blocks[$u]}" == *$'\n' ]]; do _blocks[$u]="${_blocks[$u]%$'\n'}"; done
  done
}
# A JSON string literal for <string>, in _js: quotes, backslashes and control
# characters escaped, the rest as it is.
_serve_jstr() {
  local s="$1" out='' i c
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"; s="${s//$'\t'/\\t}"; s="${s//$'\r'/\\r}"
  if [[ "$s" == *[[:cntrl:]]* ]]; then
    for ((i = 0; i < ${#s}; i++)); do
      c="${s:i:1}"
      if [[ "$c" == [[:cntrl:]] ]]; then printf -v c '\\u%04x' "'$c"; fi
      out+="$c"
    done
    s="$out"
  fi
  _js="\"$s\""
}
# One candidate row of the scan, before the classifiers judge it. The arrays
# are serve_adopt_json's locals (dynamic scope): a key given again replaces the
# row it had, so the last row for a key wins, as the scan's unique_by always did.
_serve_cand() { # <key> <pid> <unit> <command> <pid_start> <port> <json>
  local i
  if [ -n "${cidx[$1]+x}" ]; then i="${cidx[$1]}"; else i="${#ck[@]}"; cidx[$1]="$i"; fi
  ck[i]="$1"; cp[i]="$2"; cu[i]="$3"; cc[i]="$4"; cs[i]="$5"; cport[i]="$6"; cj[i]="$7"
}
# A pid's row: <pid> <port> <memory MB> <age> <cwd> <command> <pid start>
_serve_pid_row() {
  local row jw jc js
  _serve_jstr "$5"; jw="$_js"
  _serve_jstr "$6"; jc="$_js"
  _serve_jstr "$7"; js="$_js"
  printf -v row '{"pid":%s,"pid_start":%s,"port":%s,"memory_mb":%s,"age_seconds":%s,"worktree":%s,"command":%s,"managed":false}' \
    "$1" "$js" "$2" "$3" "$4" "$jw" "$jc"
  _serve_cand "pid:$1" "$1" "" "$6" "$7" "$2" "$row"
}

# CELESTIAL'S OWN UNITS: the user services cel installs and runs as the plane,
# and the box services it declares (lib/services.sh svc_cel_units). One by
# name is the plane only when systemd loaded it from the unit file cel writes
# for it (its FragmentPath), never by the name alone: anything can
# `systemd-run --user --unit=cel-x` a dev server. The names are read once per
# scan (serve_adopt_json scopes the memo).
_SERVE_OWN_READ=''
_SERVE_OWN_UNITS=()
_SERVE_OWN_CMDS=()
_serve_own_load() {
  [ -n "$_SERVE_OWN_READ" ] && return 0
  mapfile -t _SERVE_OWN_UNITS < <(svc_cel_units)
  mapfile -t _SERVE_OWN_CMDS < <(svc_box_cmds)
  _SERVE_OWN_READ=1
}
_serve_cel_own_unit() { # <unit> -> 0 when it is one of cel's own, loaded from cel's unit file
  local u="${1%.service}" n frag
  _serve_own_load
  for n in "${_SERVE_OWN_UNITS[@]}"; do
    [ "$u" = "$n" ] || continue
    frag="$(_serve_systemctl show "$u.service" -p FragmentPath --value 2>/dev/null)"
    [ "$frag" = "${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}/$u.service" ]
    return
  done
  return 1
}
# A box service run outside a unit (in its pane) is known by its command: the
# whole command line services.d declares for it, not a word of it.
_serve_box_service_cmd() { # <command> -> 0 when it is a declared box service's
  local c="${1%"${1##*[![:space:]]}"}" d
  _serve_own_load
  for d in "${_SERVE_OWN_CMDS[@]}"; do [ "$c" = "$d" ] && return 0; done
  return 1
}

# THE REX SERVER hosts every agent's session and listens on the tailnet for its
# clients (`--extra-listen tailnet://:7878`). It runs in whatever directory it
# was started from, so its directory says nothing; it is the box's, never a
# preview. Known by what it is: the rex binary running `server run` or `server
# start`, or the pid `rex server status` names - asked once per scan, never
# starting a server (and, under the suite, only of a fake rex). Anything else
# named rex is judged like any other process.
_SERVE_REX_PID=''
_serve_rex_server() { # <pid> <command>
  local a0 a1 a2 rex="${CEL_REX_BIN:-rex}"
  read -r a0 a1 a2 _ <<<"$2"
  if [ "${a0##*/}" = rex ] && [ "$a1" = server ]; then
    case "$a2" in run|start) return 0 ;; esac
  fi
  if [ -z "$_SERVE_REX_PID" ]; then
    _SERVE_REX_PID=-
    if [ -z "${CEL_SUITE_FENCE:-}" ] || [ -n "${CEL_REX_BIN:-}" ] && cel_suite_fence "$rex"; then
      _SERVE_REX_PID="$(timeout 5 "$rex" --autostart=false server status --json 2>/dev/null | jq -r '.pid // empty' 2>/dev/null || true)"
      [[ "$_SERVE_REX_PID" =~ ^[1-9][0-9]*$ ]] || _SERVE_REX_PID=-
    fi
  fi
  [ "$1" = "$_SERVE_REX_PID" ]
}

_serve_cgroup_is_ledgered_unit() { # <cgroup-path> <unit...>
  local cgroup="$1" unit
  shift
  for unit in "$@"; do
    unit="${unit%.service}"
    case "$cgroup" in *"/$unit.service"|*"/$unit.service/"*) return 0;; esac
  done
  return 1
}
_serve_pid_in_ledgered_unit() { # <pid> <unit...>
  local pid="$1" cgroup='' a b c
  shift
  { while IFS=: read -r a b c _; do
      if [ "$a" = 0 ]; then cgroup="$c"; break; fi
    done < "${CEL_SERVE_PROC_ROOT:-/proc}/$pid/cgroup"; } 2>/dev/null
  [ -n "$cgroup" ] && _serve_cgroup_is_ledgered_unit "$cgroup" "$@"
}
# The user service a pid runs inside: one of the user manager's own services,
# never a session scope and never a system service.
_serve_pid_unit() { # <pid> -> unit name, or status 1
  local line cg='' part
  { while IFS= read -r line; do
      case "$line" in 0::*) cg="${line#0::}"; break ;; esac
    done < "${CEL_SERVE_PROC_ROOT:-/proc}/$1/cgroup"; } 2>/dev/null
  case "$cg" in */user@*.service/*) cg="${cg#*/user@*.service/}" ;; *) return 1 ;; esac
  local IFS=/
  for part in $cg; do
    case "$part" in ?*.service) printf '%s' "${part%.service}"; return 0 ;; esac
  done
  return 1
}

# WHAT IS NOT A PREVIEW, though it listens on a port. "Every process of mine
# with a TCP listener" includes live agent runtimes and standing gateways, and
# adopting puts a thing on a TTL that stops it. Refused here:
#   - coding-agent runtimes (omp, pi, claude, codex, opencode, by argv[0], or
#     argv[1] for a node/bun script);
#   - build-tool daemons (Gradle daemon and workers, Kotlin compile daemon,
#     Metals), by exact main class (_serve_build_daemon);
#   - a process inside a running user SERVICE whose name the unit pass below
#     would not offer (hermes-gateway, cel-dash, ...): services are judged as
#     units, by name, never as loose pids;
#   - owner-managed Hermes desktop SSH servers, by executable and NUL argv;
#   - Celestial's own services and the Rex server, by what they are - one of
#     the plane's units, a declared box service's command, the rex server
#     (_serve_cel_own_unit, _serve_box_service_cmd, _serve_rex_server) -
#     never by the port: a `cel` or `node` that is none of them is judged;
#   - anything whose command contains an entry of box config `serve.ignore`
#     (comma-separated substrings) - the operator's own standing tools.
_serve_ignored() { # <command> -> 0 when box config serve.ignore matches it
  local ignore pat
  if [ -n "${_SERVE_IGNORE_SET:-}" ]; then
    ignore="$_SERVE_IGNORE"
  else
    ignore="$(cel_config_get serve ignore 2>/dev/null || true)"
    # read once per scan: serve_adopt_json declares the memo as its own local
    if [ "${_SERVE_IGNORE_SET+x}" = x ]; then _SERVE_IGNORE="$ignore"; _SERVE_IGNORE_SET=1; fi
  fi
  local IFS=,
  for pat in $ignore; do
    pat="${pat#"${pat%%[![:space:]]*}"}"; pat="${pat%"${pat##*[![:space:]]}"}"
    [ -n "$pat" ] && [[ "$1" == *"$pat"* ]] && return 0
  done
  return 1
}
_serve_agent_argv() { # <command> -> 0 when it is an agent runtime (omp, pi, claude, ...)
  local a0 a1 n
  read -r a0 a1 _ <<<"$1"
  n="${a0##*/}"
  # argv[1] names the program only when argv[0] is a script host; for
  # anything else it is an argument (`http-server ~/claude` is a preview).
  case "$n" in node|nodejs|bun|deno|python|python3*) n="${a1##*/}" ;; esac
  case "$n" in omp|pi|claude|codex|opencode|agy|omp.*|pi.*) return 0 ;; esac
  return 1
}
# AN AGENT'S VERIFICATION BROWSER. A harness (omp's
# `__omp_worker_daemon_broker`, pi, claude, opencode) drives a headless Chrome
# that listens on a loopback DevTools port; it is a tool of that agent, not a
# preview, and `cel serve adopt` is the wrong answer for it. Only a Chrome or
# Chromium binary qualifies - a dev server an agent started is still a dev
# server - and only when an ancestor is an agent runtime, or when the one port
# it was seen on is its own --remote-debugging-port (or it debugs over a
# pipe). An orphaned one, its agent gone, is left to lib/orphans.sh, whose
# rules are unchanged: reaped when its directory is gone, kept otherwise.
_serve_agent_browser() { # <pid> <command> <port>
  local pid="$1" cmd="$2" port="$3" a0 n p depth=0 key val rest arg part proc="${CEL_SERVE_PROC_ROOT:-/proc}"
  local -a argv
  read -r -a argv <<<"$cmd"
  a0="${argv[0]:-}"
  n="${a0##*/}"
  case "$n" in chrome|chromium|chromium-browser|google-chrome*|chrome-headless-shell|headless_shell) ;; *) return 1 ;; esac
  for arg in "${argv[@]}"; do
    case "$arg" in
      --remote-debugging-pipe) return 0 ;;
      --remote-debugging-port=*)
        p="${arg#*=}"
        { [ "$p" = 0 ] || [ "$p" = "$port" ]; } && return 0 ;;
    esac
  done
  p="$pid"
  while [ "$depth" -lt 32 ]; do
    depth=$((depth + 1)); n=''
    while IFS=$'\t' read -r key val rest; do
      [ "$key" = PPid: ] && { n="$val"; break; }
    done < "$proc/$p/status" 2>/dev/null
    [[ "$n" =~ ^[1-9][0-9]*$ ]] && [ "$n" != 1 ] || return 1
    p="$n"; arg=''
    while IFS= read -r -d '' part || [ -n "$part" ]; do arg="$arg$part "; done < "$proc/$p/cmdline" 2>/dev/null
    _serve_agent_argv "$arg" && return 0
  done
  return 1
}
# A BUILD TOOL'S DAEMON. Gradle's daemon, its worker processes and the Kotlin
# compile daemon listen on random loopback ports for as long as a build keeps
# them warm; they are build machinery, not previews. Judged by the MAIN CLASS
# of a `java` process - the first argument after the JVM options and their
# values (`-m mod/cls` names it too) - never by the java binary alone, and
# never by a class name appearing later as a program argument: a Spring Boot
# app or any `java -jar app.jar` is still a server. argv comes NUL-split from
# /proc/<pid>/cmdline so quoted arguments stay whole; the space-joined command
# is the fallback only when that is unreadable. Metals is the Scala language
# server. _serve_build_daemon_class prints the main class it matched (the
# steward's idle-daemon check tells Gradle from Kotlin by it).
_serve_build_daemon() { _serve_build_daemon_class "$@" >/dev/null; }
_serve_build_daemon_class() { # <pid> <command> -> the daemon's main class
  local arg cls='' i=1 f="${CEL_SERVE_PROC_ROOT:-/proc}/$1/cmdline"
  local -a argv=()
  if [[ "$1" =~ ^[1-9][0-9]*$ ]] && [ -r "$f" ]; then
    mapfile -d '' -t argv < "$f" 2>/dev/null
  fi
  [ "${#argv[@]}" -gt 0 ] || read -r -a argv <<<"$2"
  [ "${argv[0]##*/}" = java ] || return 1
  while [ "$i" -lt "${#argv[@]}" ]; do
    arg="${argv[$i]}"; i=$((i + 1))
    case "$arg" in
      -jar|--jar) return 1 ;;
      -m|--module) cls="${argv[$i]:-}"; cls="${cls#*/}"; break ;;
      --module=*) cls="${arg#*=}"; cls="${cls#*/}"; break ;;
      -cp|-classpath|--class-path|-p|--module-path|--upgrade-module-path|--add-modules|\
      --add-opens|--add-exports|--add-reads|--patch-module|--limit-modules|--source)
        i=$((i + 1)) ;;
      -*|@*) ;;
      *) cls="$arg"; break ;;
    esac
  done
  case "$cls" in
    org.gradle.launcher.daemon.bootstrap.GradleDaemon|\
    worker.org.gradle.process.internal.worker.GradleWorkerMain|\
    org.gradle.process.internal.worker.GradleWorkerMain|\
    org.jetbrains.kotlin.daemon.KotlinCompileDaemon|\
    scala.meta.metals.Main) printf '%s\n' "$cls"; return 0 ;;
  esac
  return 1
}
# THE SUITE'S OWN CANARY IS NOT A SERVER. tests/run.sh starts one loopback
# listener in a fork of its own, so its parent is the runner, and its argv names
# the canary file under the runner's cel-tests.* temp dir (the runner reads its
# port from there to refuse it). It lives as long as that run; reported, it was
# a new report on every run. Exact: the argv names <dir>/cel-tests.<x>/.canary-port,
# or the listener's direct parent's argv names tests/run.sh. Nothing else
# (another python3, a canary-named file outside a cel-tests dir, a server a
# test starts from its own subprocess) is skipped on that account.
_serve_suite_canary() { # <pid> <command> -> 0 when it is the suite's canary
  local pid="$1" cmd="$2" proc="${CEL_SERVE_PROC_ROOT:-/proc}" line rest ppid parent
  local -a f=()
  [[ "$cmd" =~ (^|[[:space:]])[^[:space:]]*/cel-tests\.[^/[:space:]]+/\.canary-port([[:space:]]|$) ]] && return 0
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  line=''; { IFS= read -r line < "$proc/$pid/stat"; } 2>/dev/null || true
  rest="${line##*)}"; read -ra f <<<"$rest"; ppid="${f[1]:-}"
  [[ "$ppid" =~ ^[1-9][0-9]*$ ]] || return 1
  _serve_read_cmdline "$proc" "$ppid"; parent="$REPLY"
  [[ "$parent" =~ (^|[[:space:]])[^[:space:]]*tests/run\.sh([[:space:]]|$) ]]
}
_serve_not_a_preview() { # <pid> <command> [port]
  local pid="$1" cmd="$2" cg unit exe a b c proc="${CEL_SERVE_PROC_ROOT:-/proc}"
  _serve_suite_canary "$pid" "$cmd" && return 0
  _serve_agent_argv "$cmd" && return 0
  _serve_build_daemon "$pid" "$cmd" && return 0
  _serve_box_service_cmd "$cmd" && return 0
  if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
    _serve_agent_browser "$pid" "$cmd" "${3:-0}" && return 0
    _serve_rex_server "$pid" "$cmd" && return 0
    # the hermes signature is in the argv: the exe is asked for only when that
    # argv carries the flag the signature reads (the only argv it can accept)
    if _serve_cmd_has_ssh_flag "$proc" "$pid"; then
      exe="$(readlink "$proc/$pid/exe" 2>/dev/null || true)"
      _cel_hermes_desktop_server "$exe" "$proc/$pid/cmdline" && return 0
    fi
    cg=''
    { while IFS=: read -r a b c _; do
        if [ "$a" = 0 ]; then cg="$c"; break; fi
      done < "$proc/$pid/cgroup"; } 2>/dev/null
    unit="${cg##*/}"
    # only services of the user's own manager - a system service (a CI
    # runner, sshd) says nothing about what the process inside it serves.
    case "$cg" in
      */user@*.service/*.service)
        _serve_cel_own_unit "$unit" && return 0
        case "$unit" in cel-*|*server*|*preview*|*dev*|*wrangler*|*vite*|*playground*) ;; *) return 0 ;; esac ;;
    esac
  fi
  _serve_ignored "$cmd"
}

# A REGISTERED SERVER COVERS ITS DESCENDANTS. A server registered by pid (a
# bun API that starts Vite, say) has children listening on their own ports;
# they are that server's, not new unledgered ones. A candidate is covered when
# its ancestor chain (ppid from /proc/<pid>/stat, at most 32 levels) reaches a
# registered pid whose start time is the one its record holds - a pid number
# reused by another process covers nothing. One pass over every candidate,
# all of it with builtins: each ancestor's answer is remembered so a shared
# ancestor is read once. A covered answer is remembered as the DISTANCE (hops)
# to the registered pid, and reused only while the whole chain stays within
# the cap; "not covered" is remembered only from a walk that really ended (pid
# 1, no ppid, an unreadable stat), never from one the cap cut short - so the
# verdict never depends on the order candidates come in. (A registered unit
# covers whatever runs in its cgroup: _serve_pid_in_ledgered_unit.) Prints
# `<candidate> <registered-pid>` for each covered candidate.
_serve_ledgered_descendants() { # <pid:start...> ; candidate pids on stdin
  local proc="${CEL_SERVE_PROC_ROOT:-/proc}" pid p line rest depth dist reg i n
  local -A start=() dist_of=() reg_of=() dead=()
  local -a f chain
  for p in "$@"; do start["${p%%:*}"]="${p#*:}"; done
  [ "${#start[@]}" -gt 0 ] || return 0
  while IFS= read -r pid; do
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
    chain=(); dist=''; reg=''; depth=0
    line=''; { IFS= read -r line < "$proc/$pid/stat"; } 2>/dev/null || true
    rest="${line##*)}"; read -ra f <<<"$rest"; p="${f[1]:-}"
    while :; do
      if ! [[ "$p" =~ ^[1-9][0-9]*$ ]] || [ "$p" = 1 ]; then
        for i in "${chain[@]}"; do dead["$i"]=1; done; break
      fi
      [ "$depth" -lt 32 ] || break          # truncated: remember nothing negative
      depth=$((depth + 1))
      [ -z "${dead[$p]:-}" ] || { for i in "${chain[@]}"; do dead["$i"]=1; done; break; }
      if [ -n "${dist_of[$p]:-}" ]; then dist="${dist_of[$p]}"; reg="${reg_of[$p]}"; break; fi
      chain+=("$p")
      line=''; { IFS= read -r line < "$proc/$p/stat"; } 2>/dev/null || true
      if [ -z "$line" ]; then for i in "${chain[@]}"; do dead["$i"]=1; done; break; fi
      rest="${line##*)}"; read -ra f <<<"$rest"
      if [ -n "${start[$p]:-}" ] && [ "${f[19]:-}" = "${start[$p]}" ]; then dist=0; reg="$p"; break; fi
      p="${f[1]:-}"
    done
    [ -n "$dist" ] || continue
    # chain[i] sits at depth i+1; the match (or cached ancestor) at $depth
    n="${#chain[@]}"
    for ((i = 0; i < n; i++)); do
      dist_of["${chain[$i]}"]=$((depth - i - 1 + dist)); reg_of["${chain[$i]}"]="$reg"
    done
    [ $((depth + dist)) -le 32 ] && printf '%s %s\n' "$pid" "$reg"
  done
  return 0
}
# Every server registered by pid, as `pid:start` (records without a start
# time cover no descendants: nothing proves the pid is still theirs).
_serve_ledgered_pid_starts() {
  local f
  for f in "$(_serve_state)"/*.json; do
    [ -f "$f" ] || continue
    jq -r 'select(.kind == "pid" and ((.pid // 0) | tostring | test("^[1-9][0-9]*$")) and ((.pid_start // "") | tostring | test("^[0-9]+$"))) | "\(.pid):\(.pid_start)"' "$f" 2>/dev/null || true
  done
}
# The registered server a pid is covered by - an ancestor registered by pid,
# or the registered unit whose cgroup it runs in - by its record name.
_serve_covering_server() { # <pid> -> name, or status 1
  local pid="$1" reg _x f u
  local -a starts=()
  mapfile -t starts < <(_serve_ledgered_pid_starts)
  if [ "${#starts[@]}" -gt 0 ] && read -r _x reg < <(printf '%s\n' "$pid" | _serve_ledgered_descendants "${starts[@]}") && [ -n "$reg" ]; then
    for f in "$(_serve_state)"/*.json; do
      [ -f "$f" ] || continue
      jq -er --argjson p "$reg" 'select(.kind == "pid" and .pid == $p) | .name // "pid-\($p)"' "$f" 2>/dev/null && return 0
    done
    printf 'pid-%s' "$reg"; return 0
  fi
  for f in "$(_serve_state)"/*.json; do
    [ -f "$f" ] || continue
    u="$(jq -r 'select((.kind // "unit") != "pid") | .unit // ""' "$f" 2>/dev/null)"
    [ -n "$u" ] && _serve_pid_in_ledgered_unit "$pid" "$u" && { jq -r '.name // .unit' "$f"; return 0; }
  done
  return 1
}

serve_adopt_json() {
  local proc="${CEL_SERVE_PROC_ROOT:-/proc}" d f out prog line tag a b rest listeners=''
  local pid port mem age cwd cmd start key unit short path mbv row i re_port='--port(=| +)([0-9]+)'
  local -a ledger_units=() ledger_starts=() ck=() cp=() cu=() cc=() cs=() cport=() cj=() keep=() pids=() listen=() want=()
  local -A ledger_pids=() ledger_names=() covered=() cidx=() port_of=() seen=()
  # one read of the plane's own services and of the rex server's pid, for this
  # scan: the classifiers see these locals, so nothing outlives the scan
  local _SERVE_OWN_READ='' _SERVE_REX_PID='' _SERVE_IGNORE_SET='' _SERVE_IGNORE=''
  local -a _SERVE_OWN_UNITS=() _SERVE_OWN_CMDS=()
  _serve_own_load
  d="$(_serve_state)"
  # 1. the ledger: one jq reads every record; a file that does not parse is
  # read on its own and skipped, as the records always were
  prog='if (.kind // "unit") == "pid" then ["P", ((.pid // 0) | tostring), ((.pid_start // "") | tostring)] else ["U", ((.unit // "") | tostring)] end | @tsv'
  if compgen -G "$d/*.json" >/dev/null; then
    out="$(jq -r "$prog" "$d"/*.json 2>/dev/null)" \
      || out="$(for f in "$d"/*.json; do [ -f "$f" ] && jq -r "$prog" "$f" 2>/dev/null; done)" || true
    while IFS=$'\t' read -r tag a b; do
      if [ "$tag" = P ]; then
        if [[ "$a" =~ ^[1-9][0-9]*$ ]]; then
          ledger_pids["$a"]=1
          [[ "$b" =~ ^[0-9]+$ ]] && ledger_starts+=("$a:$b")
        fi
      elif [ -n "$a" ]; then
        ledger_names["${a%.service}"]=1
        ledger_units+=("$a")
      fi
    done <<<"$out"
  fi
  # 2. the listeners, once: each pid's port is the first line that names it
  have ss && listeners="$(ss -H -ltnp 2>/dev/null || true)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    read -r _ _ _ a _ <<<"$line"
    port="${a##*:}"; rest="$line"
    while [[ "$rest" =~ pid=([0-9]+), ]]; do
      pid="${BASH_REMATCH[1]}"
      rest="${rest#*pid=$pid,}"
      [ -n "${port_of[$pid]+x}" ] || port_of[$pid]="$port"
      if [ -z "${seen[$pid]+x}" ]; then seen[$pid]=1; listen+=("$pid"); fi
    done
  done <<<"$listeners"
  # 3. the pids that listen, as this user's processes with a cwd. Candidates
  # are added in the order the scan always had: pids, the suite's rows, units
  if [ "${CEL_SERVE_PROC_DATA+x}" = x ]; then
    while IFS=$'\t' read -r pid port mem age cwd cmd; do
      [ -n "$pid" ] || continue
      _serve_pid_start_into "$proc" "$pid"; start="$REPLY"
      [[ "$port" =~ ^[0-9]+$ ]] || port=0
      [[ "$mem" =~ ^[0-9]+$ ]] || mem=0
      _serve_pid_row "$pid" "$port" "$(( mem / 1024 ))" "${age:-0}" "$cwd" "$cmd" "$start"
    done <<<"$CEL_SERVE_PROC_DATA"
  else
    for pid in "${listen[@]}"; do
      [ -r "$proc/$pid/cmdline" ] || continue
      _serve_status_field_into "$proc" "$pid" Uid:
      [ "$REPLY" = "$EUID" ] || continue
      _serve_read_cmdline "$proc" "$pid"; cmd="$REPLY"
      cwd="$(readlink -f "$proc/$pid/cwd" 2>/dev/null || true)"
      [ -n "$cwd" ] || continue
      _serve_age_of "$proc" "$pid"; age="$REPLY"
      _serve_status_field_into "$proc" "$pid" VmRSS:
      mem=0; [[ "$REPLY" =~ ^[0-9]+$ ]] && mem=$(( REPLY / 1024 ))
      port=''
      [[ "$cmd" =~ $re_port ]] && port="${BASH_REMATCH[2]}"
      if [ -z "$port" ] && [ -n "$listeners" ]; then port="${port_of[$pid]:-}"; fi
      [[ "$port" =~ ^[0-9]+$ ]] || port=0
      _serve_pid_start_into "$proc" "$pid"; start="$REPLY"
      _serve_pid_row "$pid" "$port" "$mem" "$age" "$cwd" "$cmd" "$start"
    done
  fi
  # the suite's own rows (CEL_SERVE_ADOPT_DATA: a test seam), read as a scan reads them
  if [ -n "${CEL_SERVE_ADOPT_DATA:-}" ]; then
    while IFS= read -r row; do
      pid="$(jq -r '.pid // 0' <<<"$row")"
      if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && [ "$(jq -r 'has("pid_start")' <<<"$row")" = false ]; then
        _serve_pid_start_into "$proc" "$pid"
        row="$(jq -c --arg s "$REPLY" '. + {pid_start:$s}' <<<"$row")"
      fi
      unit="$(jq -r '.unit // ""' <<<"$row")"
      if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then key="pid:$pid"; else key="unit:$unit"; fi
      _serve_cand "$key" "$pid" "$unit" "$(jq -r '.command // ""' <<<"$row")" \
        "$(jq -r '.pid_start // ""' <<<"$row")" "$(jq -r '.port // 0' <<<"$row")" "$row"
    done < <(printf '%s\n' "$CEL_SERVE_ADOPT_DATA" | jq -c '.[] | . + {managed:false}')
  fi
  # 4. the running user units, asked for their properties in two systemctl calls
  # for all of them: the numbers, which hold no newline, and the text, which
  # can (ExecStart is printed last, so all after it is the command). A unit
  # either call gave nothing for is left out: with no command to judge,
  # serve.ignore could not spare it. Celestial's own services are the
  # plane, not previews (_serve_cel_own_unit); a cel-serve-* unit it ran for
  # someone, or one only named like the plane's, is judged below.
  while read -r unit _; do
    [ -n "$unit" ] || continue
    short="${unit%.service}"
    [ -f "$d/$short.json" ] && continue
    _serve_cel_own_unit "$short" && continue
    want+=("$unit")
  done < <(_serve_systemctl list-units --type=service --state=running --plain --no-legend 2>/dev/null)
  if [ "${#want[@]}" -gt 0 ]; then
    local -A text=() nums=()
    local desc exe
    _serve_show_into text Description,ExecStart "${want[@]}"
    _serve_show_into nums MainPID,ControlGroup "${want[@]}"
    for unit in "${want[@]}"; do
      [ -n "${text[$unit]:-}" ] && [ -n "${nums[$unit]:-}" ] || continue
      rest=$'\n'"${text[$unit]}"
      desc="${rest%%$'\n'ExecStart=*}"; exe=''
      if [ "$desc" != "$rest" ]; then exe="${rest#*$'\n'ExecStart=}"; exe="${exe//$'\n'ExecStart=/$'\n'}"; fi
      desc="${desc#$'\n'Description=}"
      case "$unit $desc $exe" in
        *cel-serve-*|*server*|*preview*|*dev*|*wrangler*|*vite*|*playground*) ;;
        *) continue ;;
      esac
      short="${unit%.service}"
      pid=0; path=''
      while IFS= read -r line; do
        case "$line" in MainPID=*) pid="${line#*=}" ;; ControlGroup=*) path="${line#*=}" ;; esac
      done <<<"${nums[$unit]}"
      [[ "$pid" =~ ^[0-9]+$ ]] || pid=0
      mem=0
      if [ -n "$path" ]; then
        mbv=''; { read -r mbv < "${CEL_SERVE_CGROUP_ROOT:-/sys/fs/cgroup}$path/memory.current"; } 2>/dev/null || true
        [[ "$mbv" =~ ^[0-9]+$ ]] && mem=$(( mbv / 1048576 ))
      fi
      cwd=''; port=0; age=0
      if [ "$pid" -gt 0 ]; then
        cwd="$(readlink -f "$proc/$pid/cwd" 2>/dev/null || true)"
        _serve_age_of "$proc" "$pid"; age="$REPLY"
        port="${port_of[$pid]:-0}"; [[ "$port" =~ ^[0-9]+$ ]] || port=0
      fi
      _serve_jstr "$short"; a="$_js"
      _serve_jstr "$cwd"; b="$_js"
      _serve_jstr "$exe"; rest="$_js"
      if [ "$pid" -gt 0 ]; then key="pid:$pid"; tag="$pid"; else key="unit:$short"; tag=null; fi
      printf -v row '{"unit":%s,"pid":%s,"port":%s,"memory_mb":%s,"age_seconds":%s,"worktree":%s,"command":%s,"managed":false}' \
        "$a" "$tag" "$port" "$mem" "$age" "$b" "$rest"
      _serve_cand "$key" "$pid" "$short" "$exe" "" "$port" "$row"
    done
  fi
  # 5. the classifiers, one candidate at a time, as the scan always judged them
  for ((i = 0; i < ${#ck[@]}; i++)); do
    [[ "${cp[i]}" =~ ^[1-9][0-9]*$ ]] && pids+=("${cp[i]}")
  done
  if [ "${#ledger_starts[@]}" -gt 0 ] && [ "${#pids[@]}" -gt 0 ]; then
    while read -r pid _; do covered["$pid"]=1; done \
      < <(printf '%s\n' "${pids[@]}" | _serve_ledgered_descendants "${ledger_starts[@]}")
  fi
  for ((i = 0; i < ${#ck[@]}; i++)); do
    pid="${cp[i]}"; unit="${cu[i]}"; cmd="${cc[i]}"; port="${cport[i]}"; start="${cs[i]}"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
      [[ -n "${ledger_pids[$pid]:-}" ]] && continue
      [[ -n "${covered[$pid]:-}" ]] && continue
      if [ "${#ledger_units[@]}" -gt 0 ] && _serve_pid_in_ledgered_unit "$pid" "${ledger_units[@]}"; then continue; fi
      # A LOOSE PID IS JUDGED ONLY WHILE IT IS THE PROCESS THAT WAS LISTED: its
      # start time read again now must be the one read when it was listed.
      if [ -z "$unit" ]; then
        _serve_pid_start_into "$proc" "$pid"
        [ -n "$start" ] && [ "$REPLY" = "$start" ] || continue
      fi
    fi
    if [ -z "$unit" ]; then
      _serve_not_a_preview "$pid" "$cmd" "$port" && continue
    else
      _serve_ignored "$cmd" && continue
      [[ -n "${ledger_names[${unit%.service}]:-}" ]] && continue
    fi
    keep+=("$i")
  done
  for i in "${keep[@]}"; do printf '%s\n' "${cj[i]}"; done |
    jq -s 'map(. + {group:(.unit // .worktree // "unknown")}) | sort_by([-.memory_mb, (if (.pid // 0) > 0 then "pid:\(.pid)" else "unit:\(.unit)" end)])'
}
# OMP'S SERVICES IN THE LIST. A server an agent starts through omp's worker
# daemon is unledgered, as a server started by hand is, and `cel serve list`
# shows it beside the ledgered ones: NAME is the service's name, OWNER the
# agent that started it (omp's shared services when that cannot be told), and
# TTL says unledgered. The owner is `cel process-owner`'s answer, never the
# scope the daemon sits in; what the agent of that scope runs itself is no
# service, and not listed. The rows are the adopt scan's; adopting one is still
# `cel serve adopt`'s to do.
_serve_owner_bin() { printf '%s' "${CEL_PROCESS_OWNER_BIN:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/bin/current/cel}"; }
serve_omp_rows() {
  local cel row pid line owner kind svc daemon port mem age cmd name
  cel="$(_serve_owner_bin)"
  [ -x "$cel" ] || return 0
  while IFS= read -r row; do
    pid="$(jq -r '.pid // 0' <<<"$row")"
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
    line="$(CEL_PROC="${CEL_SERVE_PROC_ROOT:-/proc}" "$cel" process-owner "$pid" 2>/dev/null)" || continue
    IFS=$'\t' read -r owner kind svc daemon <<<"$line"
    [ "$daemon" = daemon ] && [ "$kind/$svc" != agent/- ] || continue
    IFS=$'\x1f' read -r port mem age cmd < <(jq -r '[((.port // 0) | tostring), (((.memory_mb // 0) | tostring) + "M"), (((.age_seconds // 0) | tostring) + "s"), (.command // "")] | join("\u001f")' <<<"$row")
    name="$svc"; [ -n "$name" ] && [ "$name" != - ] || name="pid:$pid"
    printf '%-24s %-18s %-12s %-7s %-10s %-14s %-10s %s\n' "$name" "$owner" - "$port" "$mem" "$age" unledgered -
    [ -z "$cmd" ] || printf '  runs %s\n' "$cmd"
  done < <(serve_adopt_json | jq -c '.[]' 2>/dev/null)
}
# EXPLICIT ADOPTION ONLY. A TTL adoption takes a row `cel serve adopt` lists:
# the classifier above is what keeps agents and standing services off a clock
# that stops them. A PERMANENT one (ttl `permanent`) is never stopped by
# anything but its owner or a person, so only a person or the owner itself
# registers it (_serve_owner_or_person), and a server already registered is
# never re-registered to anyone else. It may name any running user unit
# outright (not Celestial's own `cel-*` services), wherever it runs - the
# record keeps its WorkingDirectory and ExecStart, and `cel serve list` shows
# them, so a person can see what was shielded. A pid inside a user service
# registers that UNIT, so the unit recreated under its name - a new pid - is
# still the registered server. An empty port takes the one seen.
serve_adopt() { # <unit|pid> <owner> <workspace> <ttl-seconds|permanent> <port|""> [why]
  local target="$1" owner="$2" ws="$3" ttl="$4" port="$5" why="${6:-}" rows row='' id unit='' pid='' now f tmp initial_age permanent=false
  if [[ "$target" =~ ^pid:([1-9][0-9]*)$ ]]; then target="${BASH_REMATCH[1]}"; fi
  if [ "$ttl" = permanent ]; then permanent=true; ttl=null
  else [[ "$ttl" =~ ^[1-9][0-9]*$ ]] || die 'cel serve adopt: invalid ttl seconds'
  fi
  { [ -z "$port" ] || { [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -le 65535 ]; }; } || die 'cel serve adopt: invalid port'
  [[ "$owner" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || die 'cel serve adopt: invalid owner'
  [[ "$ws" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || die 'cel serve adopt: invalid workspace'
  [[ "$target" =~ ^[0-9]+$ ]] || target="${target%.service}"
  if [ "$permanent" = true ]; then
    _serve_owner_or_person adopt "$owner" "registering $target as a permanent server of $owner"
    if [[ "$target" =~ ^[0-9]+$ ]] && unit="$(_serve_pid_unit "$target")"; then target="$unit"; fi
  fi
  unit=''
  local prev
  if prev="$(_serve_registered_owner "$target")"; then
    [ "$(cel_alias_norm "$prev")" = "$(cel_alias_norm "$owner")" ] \
      || die "cel serve adopt: $target is already registered to $prev - it is never re-registered to anyone else; $prev or a person stops it with cel serve stop"
    die 'cel serve adopt: already ledgered'
  fi
  rows="$(serve_adopt_json)"
  row="$(printf '%s' "$rows" | jq -ce --arg target "$target" '[.[] | select((.unit // "") == $target or ((.pid // 0) | tostring) == $target)] | .[0] // empty')" || row=''
  if [ -z "$row" ]; then
    if [[ "$target" =~ ^[1-9][0-9]*$ ]]; then
      local by
      by="$(_serve_covering_server "$target")" && die "cel serve adopt: $target is already covered by registered server $by"
    fi
    [ "$permanent" = true ] && ! [[ "$target" =~ ^[0-9]+$ ]] && _serve_name_ok "$target" \
      || die 'cel serve adopt: target is not a running unledgered server'
    case "$target" in cel-serve-*) ;; cel-*) die "cel serve adopt: $target is one of Celestial's own services, not a server to register" ;; esac
    [ "$(_serve_unit_state "$target")" = present ] || die "cel serve adopt: $target is not a running user unit"
    row="$(_serve_unit_row "$target")"
  fi
  if [[ "$target" =~ ^[0-9]+$ ]]; then
    pid="$target"; id="pid-$pid"; unit=''
  else
    unit="$target"; id="$unit"; _serve_name_ok "$id" || die 'cel serve adopt: unit name cannot be ledgered'
  fi
  _serve_name_ok "$id" || die 'cel serve adopt: invalid identifier'
  [ -n "$port" ] || port="$(jq -r '.port // 0' <<<"$row")"
  [[ "$port" =~ ^[0-9]+$ ]] || port=0
  initial_age="$(jq -r '.age_seconds // 0' <<<"$row")"; [[ "$initial_age" =~ ^[0-9]+$ ]] || initial_age=0
  f="$(_serve_file "$id")"; [ ! -e "$f" ] || die 'cel serve adopt: already ledgered'
  now="$(_serve_now)"; mkdir -p "$(_serve_state)"; chmod 700 "$(_serve_state)"; tmp="$(mktemp "$(_serve_state)/.adopt.XXXXXX")"
  local wd=''
  [ -z "$unit" ] || wd="$(_serve_systemctl show "$unit.service" -p WorkingDirectory --value 2>/dev/null || true)"
  [ -n "$wd" ] || wd="$(jq -r '.worktree // ""' <<<"$row")"
  jq -n --arg name "$id" --arg unit "$unit" --arg owner "$owner" --arg workspace "$ws" \
    --arg worktree "$(jq -r '.worktree // ""' <<<"$row")" --arg command "$(jq -r '.command // ""' <<<"$row")" --arg wd "$wd" \
    --argjson pid "${pid:-0}" --argjson started "$now" --argjson ttl "$ttl" --argjson port "$port" --argjson initial_age "$initial_age" \
    --arg pid_start "$(jq -r '.pid_start // ""' <<<"$row")" --argjson permanent "$permanent" --arg why "$why" \
    --arg kind "$([ -n "$pid" ] && printf pid || printf unit)" \
    '{name:$name,unit:$unit,kind:$kind,pid:(if $kind == "pid" then $pid else null end),pid_start:$pid_start,owner:$owner,workspace:$workspace,worktree:$worktree,working_directory:$wd,command:$command,started_at:$started,initial_age_seconds:$initial_age,ttl_seconds:$ttl,permanent:$permanent,port:$port,last_request_at:$started}
     + (if $why == "" then {} else {why:$why} end)' > "$tmp"
  chmod 600 "$tmp"; mv "$tmp" "$f"
}

serve_request() { _serve_mark_request "$1"; }

# WHO IS TOLD ABOUT A SERVER: the agent whose directory it runs in, asked in
# this order:
#  1. a product's own directory is its agent's; a lane's directory the lane's;
#  2. a directory inside a git work tree is known by the repository it is a
#     checkout of, not by its path - a repo symlinked into <ws>/repos/<repo>
#     (its checkout lives elsewhere), a worktree of it anywhere, a solo
#     worktree: when its common git dir is that of a registered workspace's
#     repos/<repo>, it is the repo's PR owner (ws_repo_pr_owner: the lane a
#     repo declares, else its product's agent);
#  3. a repo's repos[].owns_paths (committed workspace.yaml only): globs, ~/
#     the home dir, a relative one under the workspace (ws_owns_glob); a dir
#     a glob matches, or one under it, is the repo's. The longest glob wins;
#  4. a dir no git identity placed whose path is a repo's real root (repos/
#     <repo> with every symlink resolved) or under it, or a sibling of it
#     named "<real root>" plus a KNOWN suffix, alone or followed by a dash -
#     -wt, -worktrees, -local[-*], -data[-*], -release[-*]: the worktree,
#     data and release dirs a repo's tooling puts beside it,
#     ~/code/slot-studio-wt or -local-cf-data next to ~/code/slot-studio - is
#     that repo's. Any other "<root>-..." is another project (app-other-
#     project, app-database and app-release-notes are not app's); owns_paths
#     claims it if it is the repo's. The longest root wins: a repo checked out
#     at <root>-data beats <root>'s "-data-*" for dirs in <root>-data;
#  5. inside a workspace: repos/<repo> is the repo's owner, .cel/solo/
#     <product>/... the product's agent, anything else that workspace's root;
#  6. anything outside every workspace is root of the box's first workspace
#     in registry order, said with a third word, "outside".
# A git call that cannot answer in 2s (a hung mount) is no git identity: the
# path rules decide. An empty or missing dir has none either (git -C '' would
# answer for the steward's own cwd), and an empty path matches no path rule.
_serve_git_common() { # <dir> -> the resolved common git dir of the work tree <dir> is in
  local c
  [ -n "$1" ] && [ -d "$1" ] || return 1
  local -a git=(git -C "$1" rev-parse --is-inside-work-tree --path-format=absolute --git-common-dir)
  command -v timeout >/dev/null 2>&1 && git=(timeout 2 "${git[@]}")
  c="$("${git[@]}" 2>/dev/null)" || return 1
  # a bare repo, or a .git dir, is no work tree
  [ "${c%%$'\n'*}" = true ] || return 1
  c="${c#*$'\n'}"
  [ -n "$c" ] || return 1
  readlink -f "$c" 2>/dev/null || printf '%s\n' "$c"
}
# Each workspace's repos/<repo> common dirs, and each workspace's repos (one
# line each: <repo> TAB <real root> [TAB <owns_paths glob>]...), read once per
# tick: the unledgered report and the idle build-daemon note call
# _serve_owner_preload before they resolve any owner, in the calling shell, so
# the _serve_dir_owner subshells after it ask yq and git nothing again.
declare -gA _SERVE_REPO_COMMON=() _SERVE_WS_REPOS=()
_serve_repo_common() { # <dir> -> memoised _serve_git_common (empty: none)
  [ "${_SERVE_REPO_COMMON[$1]+x}" = x ] || _SERVE_REPO_COMMON[$1]="$(_serve_git_common "$1" || true)"
  printf '%s' "${_SERVE_REPO_COMMON[$1]}"
}
_serve_ws_repos_load() { # <wsdir> - fills _SERVE_WS_REPOS[<wsdir>] unless read this tick
  [ "${_SERVE_WS_REPOS[$1]+x}" != x ] || return 0
  local r rest out=''
  while IFS=$'\t' read -r r rest; do
    [ -n "$r" ] || continue
    out+="$r"$'\t'"$(readlink -f "$1/repos/$r" 2>/dev/null || printf '%s' "$1/repos/$r")${rest:+$'\t'$rest}"$'\n'
  done < <(_yqr -r '.repos // [] | .[] | select((.name | type) == "string" and (.name | length) > 0)
      | [.name] + ((.owns_paths // []) | if type == "array" then map(strings | select(length > 0)) else [] end)
      | @tsv' "$1/workspace.yaml" 2>/dev/null)
  _SERVE_WS_REPOS[$1]="$out"
}
_serve_owner_preload() { # empties both memos and reads this tick's
  local w wd r
  _SERVE_REPO_COMMON=(); _SERVE_WS_REPOS=()
  for w in $(registry_names 2>/dev/null); do
    wd="$(registry_path "$w")" && [ -n "$wd" ] || continue
    wd="$(readlink -f "$wd" 2>/dev/null || printf '%s' "$wd")"
    _serve_ws_repos_load "$wd"
    while IFS=$'\t' read -r r _; do [ -z "$r" ] || _serve_repo_common "$wd/repos/$r" >/dev/null; done <<<"${_SERVE_WS_REPOS[$wd]}"
  done
}
_serve_dir_owner() { # <dir> -> "<ws> <mailbox>" | "<first-ws> root outside"
  local dir="${1%/}" ws wsdir rel p rest repo common i root sib g len best=-1 bi='' br=''
  local -a names=() dirs=() globs=()
  for ws in $(registry_names 2>/dev/null); do
    wsdir="$(registry_path "$ws")" && [ -n "$wsdir" ] || continue
    wsdir="$(readlink -f "$wsdir" 2>/dev/null || printf '%s' "$wsdir")"
    names+=("$ws"); dirs+=("$wsdir")
    _serve_ws_repos_load "$wsdir"
  done
  [ "${#names[@]}" -gt 0 ] || return 0
  case "$dir" in /?*) ;; *) printf '%s root outside\n' "${names[0]}"; return 0 ;; esac
  for i in "${!names[@]}"; do
    ws="${names[$i]}"; wsdir="${dirs[$i]}"
    case "$dir" in "$wsdir"/*) ;; *) continue ;; esac
    rel="${dir#"$wsdir"/}"
    case "$rel" in
      products/*) p="${rel#products/}"; p="${p%%/*}"
        ws_product_names "$wsdir" 2>/dev/null | grep -qxF -- "$p" && { printf '%s %s-orch\n' "$ws" "$p"; return 0; } ;;
      .cel/solo/?*/lane-?*) p="${rel#.cel/solo/}"; rest="${p#*/}"; rest="${rest%%/*}"; p="${p%%/*}"
        ws_product_names "$wsdir" 2>/dev/null | grep -qxF -- "$p" && { printf '%s %s\n' "$ws" "$(cel_alias_norm "$p/${rest#lane-}")"; return 0; } ;;
    esac
  done
  if common="$(_serve_git_common "$dir")"; then
    for i in "${!names[@]}"; do
      while IFS=$'\t' read -r repo _; do
        [ -n "$repo" ] && [ "$(_serve_repo_common "${dirs[$i]}/repos/$repo")" = "$common" ] || continue
        printf '%s %s\n' "${names[$i]}" "$(ws_repo_pr_owner "${dirs[$i]}" "$repo")"; return 0
      done <<<"${_SERVE_WS_REPOS[${dirs[$i]}]}"
    done
  fi
  # owns_paths, else real roots and their "<root>-" siblings: the longest match
  for i in "${!names[@]}"; do
    while IFS=$'\t' read -r repo root rest; do
      [ -n "$repo" ] && [ -n "$rest" ] || continue
      IFS=$'\t' read -r -a globs <<<"$rest"
      for g in "${globs[@]}"; do
        g="$(ws_owns_glob "${dirs[$i]}" "$g")"; [ -n "$g" ] || continue
        # shellcheck disable=SC2053 # the glob is a pattern on purpose
        [[ "$dir" == $g || "$dir" == $g/* ]] || continue
        [ "${#g}" -gt "$best" ] && { best="${#g}"; bi="$i"; br="$repo"; }
      done
    done <<<"${_SERVE_WS_REPOS[${dirs[$i]}]}"
  done
  if [ -z "$br" ]; then
    for i in "${!names[@]}"; do
      while IFS=$'\t' read -r repo root _; do
        [ -n "$repo" ] && [ "${root%/}" != "" ] || continue
        root="${root%/}"
        case "$dir" in
          "$root"|"$root"/*) len="${#root}" ;;
          "$root"-*) sib="${dir#"$root"}"; sib="${sib%%/*}"
            case "$sib" in -wt|-worktrees|-local|-local-*|-data|-data-*|-release|-release-*) len="$(( ${#root} + 1 ))" ;; *) continue ;; esac ;;
          *) continue ;;
        esac
        [ "$len" -gt "$best" ] && { best="$len"; bi="$i"; br="$repo"; }
      done <<<"${_SERVE_WS_REPOS[${dirs[$i]}]}"
    done
  fi
  [ -z "$br" ] || { printf '%s %s\n' "${names[$bi]}" "$(ws_repo_pr_owner "${dirs[$bi]}" "$br")"; return 0; }
  for i in "${!names[@]}"; do
    ws="${names[$i]}"; wsdir="${dirs[$i]}"
    case "$dir" in "$wsdir"|"$wsdir"/*) ;; *) continue ;; esac
    rel="${dir#"$wsdir"}"; rel="${rel#/}"
    case "$rel" in
      repos/?*) repo="${rel#repos/}"; repo="${repo%%/*}"
        ws_repo_names "$wsdir" 2>/dev/null | grep -qxF -- "$repo" && { printf '%s %s\n' "$ws" "$(ws_repo_pr_owner "$wsdir" "$repo")"; return 0; } ;;
      .cel/solo/?*) p="${rel#.cel/solo/}"; p="${p%%/*}"
        ws_product_names "$wsdir" 2>/dev/null | grep -qxF -- "$p" && { printf '%s %s-orch\n' "$ws" "$p"; return 0; } ;;
    esac
    printf '%s root\n' "$ws"; return 0
  done
  printf '%s root outside\n' "${names[0]}"
}


cmd_serve() {
  local action="${1:-}"; [ $# -gt 0 ] && shift
  case "$action" in
    start)
      local name="${1:-}" owner='' ws='' ttl=28800 port=0
      [ $# -gt 0 ] && shift
      while [ $# -gt 0 ]; do
        case "$1" in
          --owner) owner="${2:-}"; shift 2;;
          --workspace) ws="${2:-}"; shift 2;;
          --ttl) ttl="${2:-}"; shift 2; ttl="${ttl%h}"; [[ "$ttl" =~ ^[0-9]+$ ]] || die 'cel serve start: bad ttl'; ttl=$((ttl * 3600));;
          --port) port="${2:-}"; shift 2;;
          --) shift; serve_start "$name" "$owner" "$ws" "$ttl" "$port" -- "$@"; return $?;;
          *) die "cel serve start: unexpected argument $1";;
        esac
      done
      die 'cel serve start: expected -- <command>';;
    list)
      if [ "${1:-}" = --json ]; then serve_list_json; else
        printf '%-24s %-18s %-12s %-7s %-10s %-14s %-10s %s\n' NAME OWNER WORKSPACE PORT MEMORY AGE TTL LAST-REQUEST
        # a permanent server also says where it runs and what: what a
        # registration shields from every sweep is in view of a person
        serve_list_json | jq -r '.[] | [.name,.owner,.workspace,(.port|tostring),((.memory_mb|tostring)+"M"),((.age_seconds|tostring)+"s"),(if .permanent then "permanent" else ((.ttl_seconds // 0) / 3600 | floor | tostring) + "h" end),((.last_request_at // .started_at) as $at | if $at == null then "-" else ((now - $at)|floor|tostring) + "s ago" end),(if .permanent then "dir \(.working_directory // .worktree // "?")  runs \(.command // "?")" else "" end)] | map(tostring | gsub("[\u001f\n]"; " ")) | join("\u001f")' \
          | while IFS=$'\x1f' read -r name owner ws port mem age ttl last detail; do
            printf '%-24s %-18s %-12s %-7s %-10s %-14s %-10s %s\n' "$name" "$owner" "$ws" "$port" "$mem" "$age" "$ttl" "$last"
            [ -z "$detail" ] || printf '  %s\n' "$detail"
          done
        serve_omp_rows
      fi;;
    stop) [ $# -eq 1 ] || die 'cel serve stop <name|unit|pid>'; serve_stop "$1";;
    adopt)
      if [ "${1:-}" = --json ]; then serve_adopt_json
      elif [ $# -eq 0 ]; then
        serve_adopt_json | jq -r '.[] | "\(.unit // "pid:\(.pid)") group=\(.group) \(.memory_mb)MB \(.age_seconds)s port=\(.port // 0) \(.worktree // "")"'
      else
        local target="$1" owner='' ws='' ttl='' port='' permanent=0 why=''
        shift
        while [ $# -gt 0 ]; do
          case "$1" in
            --owner) owner="${2:-}"; shift 2;;
            --workspace) ws="${2:-}"; shift 2;;
            --ttl) ttl="${2:-}"; shift 2; ttl="${ttl%h}"; [[ "$ttl" =~ ^[0-9]+$ ]] || die 'cel serve adopt: bad ttl'; ttl=$((ttl*3600));;
            --permanent) permanent=1; shift;;
            --why) why="${2:-}"; shift 2;;
            --port) port="${2:-}"; shift 2;;
            *) die "cel serve adopt: unexpected argument $1";;
          esac
        done
        [ -n "$owner" ] && [ -n "$ws" ] || die 'cel serve adopt <unit|pid> --owner <alias> --workspace <ws> [--ttl 8h | --permanent] [--port N] [--why "..."]'
        if [ "$permanent" = 1 ]; then
          [ -z "$ttl" ] || die 'cel serve adopt: --permanent has no TTL - give --ttl or --permanent, not both'
          ttl=permanent
        fi
        serve_adopt "$target" "$owner" "$ws" "${ttl:-28800}" "$port" "$why"
      fi;;
    request) [ $# -eq 1 ] || die 'cel serve request <name>'; serve_request "$1";;
    *) die 'usage: cel serve start|list|stop|adopt';;
  esac
}
