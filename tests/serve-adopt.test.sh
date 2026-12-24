# shellcheck shell=bash
# The adopt scan (lib/serve.sh serve_adopt_json) against the scan it replaced.
# _old_serve_adopt_rows and _old_serve_adopt_json below are the committed scan
# (git HEAD, lib/serve.sh), renamed and nothing else: they live only in this file.
# The classifiers they call are the live ones, so the rows are compared as the
# scans give them; the classifiers have their own tests in serve.test.sh.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/serve.sh"
source "$CEL_ROOT/tests/lib/serve-fixture.sh"
_old_serve_adopt_rows() {
  local now unit pid age row mem
  now="$(_serve_now)"
  if [ "${CEL_SERVE_PROC_DATA+x}" = x ]; then
    while IFS=$'\t' read -r pid port rss elapsed cwd command; do
      [ -n "$pid" ] || continue
      jq -cn --argjson pid "$pid" --argjson port "${port:-0}" --argjson mem "$(( ${rss:-0} / 1024 ))" \
        --argjson age "${elapsed:-0}" --arg cwd "$cwd" --arg command "$command" \
        --arg pid_start "$(_serve_pid_start_in "${CEL_SERVE_PROC_ROOT:-/proc}" "$pid")" \
        '{pid:$pid,pid_start:$pid_start,port:$port,memory_mb:$mem,age_seconds:$age,worktree:$cwd,command:$command,managed:false}'
    done <<<"$CEL_SERVE_PROC_DATA"
  else
    local proc cmd cwd listen_pids='' listeners='' owner_uid
    if have ss; then
      listeners="$(ss -H -ltnp 2>/dev/null || true)"
      listen_pids="$(printf '%s\n' "$listeners" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u || true)"
    fi
    while IFS= read -r pid; do
      [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
      proc="/proc/$pid"
      [ -r "$proc/cmdline" ] || continue
      owner_uid="$(awk '/^Uid:/{print $2; exit}' "$proc/status" 2>/dev/null || true)"
      [ "$owner_uid" = "$EUID" ] || continue
      cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
      cwd="$(readlink -f "$proc/cwd" 2>/dev/null || true)"
      [ -n "$cwd" ] || continue
      age="$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
      [[ "$age" =~ ^[0-9]+$ ]] || age=0
      mem="$(awk '/^VmRSS:/{print int($2/1024)}' "$proc/status" 2>/dev/null || printf 0)"
      local port; port="$(printf '%s' "$cmd" | grep -oE -- '--port(=| +)[0-9]+' | grep -oE '[0-9]+$' | sed -n '1p' || true)"
      if [ -z "$port" ] && [ -n "$listeners" ]; then
        port="$(printf '%s\n' "$listeners" | awk -v p="pid=$pid," 'index($0,p) && !found {x=$4; sub(/^.*:/,"",x); print x; found=1}')"
      fi
      jq -cn --argjson pid "$pid" --argjson port "${port:-0}" --argjson mem "$mem" --argjson age "$age" \
        --arg cwd "$cwd" --arg command "$cmd" --arg pid_start "$(_serve_pid_start "$pid")" \
        '{pid:$pid,pid_start:$pid_start,port:$port,memory_mb:$mem,age_seconds:$age,worktree:$cwd,command:$command,managed:false}'
    done <<<"$listen_pids"
  fi
  # the suite's rows, listed as a scan lists them: a pid's start time read
  # from the proc root now, unless the row brings its own
  if [ -n "${CEL_SERVE_ADOPT_DATA:-}" ]; then
    while IFS= read -r row; do
      pid="$(jq -r '.pid // 0' <<<"$row")"
      if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && [ "$(jq -r 'has("pid_start")' <<<"$row")" = false ]; then
        row="$(jq -c --arg s "$(_serve_pid_start_in "${CEL_SERVE_PROC_ROOT:-/proc}" "$pid")" '. + {pid_start:$s}' <<<"$row")"
      fi
      printf '%s\n' "$row"
    done < <(printf '%s\n' "$CEL_SERVE_ADOPT_DATA" | jq -c '.[] | . + {managed:false}')
  fi
  local description execstart
  while IFS= read -r unit; do
    [ -n "$unit" ] || continue
    local short="${unit%.service}"
    [ -f "$(_serve_file "$short")" ] && continue
    # Celestial's own services are the plane, not previews
    # (_serve_cel_own_unit). Any other cel-* name - a cel-serve-* unit it ran
    # for someone, or a unit only named like the plane's - is judged below.
    _serve_cel_own_unit "$short" && continue
    description="$(_serve_systemctl show "$unit" -p Description --value 2>/dev/null || true)"
    execstart="$(_serve_systemctl show "$unit" -p ExecStart --value 2>/dev/null || true)"
    case "$unit $description $execstart" in
      *cel-serve-*|*server*|*preview*|*dev*|*wrangler*|*vite*|*playground*) ;;
      *) continue;;
    esac
    _serve_unit_row "$short" "$execstart"
  done < <(_serve_systemctl list-units --type=service --state=running --plain --no-legend 2>/dev/null | awk '{print $1}')
}
_old_serve_adopt_json() {
  local rows row pid unit id f kind start
  local -a ledger_units=() ledger_starts=()
  local -A ledger_pids=() ledger_names=() covered=()
  # one read of the plane's own services and of the rex server's pid, for this
  # scan (the classifiers below see these locals)
  local _SERVE_OWN_READ='' _SERVE_REX_PID=''
  local -a _SERVE_OWN_UNITS=() _SERVE_OWN_CMDS=()
  _serve_own_load
  mapfile -t ledger_starts < <(_serve_ledgered_pid_starts)
  for f in "$(_serve_state)"/*.json; do
    [ -f "$f" ] || continue
    kind="$(jq -r '.kind // "unit"' "$f" 2>/dev/null)"
    if [ "$kind" = pid ]; then
      pid="$(jq -r '.pid // 0' "$f" 2>/dev/null)"
      [[ "$pid" =~ ^[1-9][0-9]*$ ]] && ledger_pids["$pid"]=1
    else
      unit="$(jq -r '.unit // ""' "$f" 2>/dev/null)"
      if [ -n "$unit" ]; then
        id="${unit%.service}"
        ledger_names["$id"]=1
        ledger_units+=("$unit")
      fi
    fi
  done
  rows="$(_old_serve_adopt_rows | jq -s 'reverse | unique_by(if (.pid // 0) > 0 then "pid:\(.pid)" else "unit:\(.unit)" end)')"
  if [ "${#ledger_starts[@]}" -gt 0 ]; then
    while read -r pid _; do covered["$pid"]=1; done \
      < <(printf '%s' "$rows" | jq -r '.[] | .pid // empty' | _serve_ledgered_descendants "${ledger_starts[@]}")
  fi
  while IFS= read -r row; do
    pid="$(jq -r '.pid // 0' <<<"$row")"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
      [[ -n "${ledger_pids[$pid]:-}" ]] && continue
      [[ -n "${covered[$pid]:-}" ]] && continue
      if [ "${#ledger_units[@]}" -gt 0 ] && _serve_pid_in_ledgered_unit "$pid" "${ledger_units[@]}"; then continue; fi
      # A LOOSE PID IS JUDGED ONLY WHILE IT IS THE PROCESS THAT WAS LISTED: its
      # start time read again now must be the one read when it was listed. One
      # gone since (or never readable - no start time), or another process by
      # now, is dropped: its cgroup and argv can no longer be read, and a unit
      # restarting mid-scan (cel update) left its own service reported as a
      # loose preview. The next scan sees whatever listens there then. A unit
      # row is the unit's, judged by its name.
      if [ -z "$(jq -r '.unit // ""' <<<"$row")" ]; then
        start="$(jq -r '.pid_start // ""' <<<"$row")"
        [ -n "$start" ] && [ "$(_serve_pid_start_in "${CEL_SERVE_PROC_ROOT:-/proc}" "$pid")" = "$start" ] || continue
      fi
    fi
    # a unit row is already judged by its name (and the ignore list); a loose
    # pid is judged here
    if [ -z "$(jq -r '.unit // ""' <<<"$row")" ]; then
      _serve_not_a_preview "$pid" "$(jq -r '.command // ""' <<<"$row")" "$(jq -r '.port // 0' <<<"$row")" && continue
    else
      _serve_ignored "$(jq -r '.command // ""' <<<"$row")" && continue
    fi
    unit="$(jq -r '.unit // ""' <<<"$row")"
    if [ -n "$unit" ]; then
      id="${unit%.service}"
      [[ -n "${ledger_names[$id]:-}" ]] && continue
    fi
    printf '%s\n' "$row"
  done < <(printf '%s\n' "$rows" | jq -c '.[]') |
    jq -s 'map(. + {group:(.unit // .worktree // "unknown")}) | sort_by(-.memory_mb)'
}

# The fixture box: every kind of row the scan judges, on fake processes, units,
# ledger records and config under <dir>. Nothing here touches the live box.
#   pids (PROC_DATA rows): a dev server, a python server, an agent (omp under node),
#     a ledgered pid, a pid whose argv needs escaping, a serve.ignore match, a
#     Hermes-style argv, a pid in Celestial's own unit, a pid in another user unit
#   units: a ledgered unit, a dev server, a preview with no main pid, a non-preview,
#     Celestial's own unit (cel-dash), a server unit with memory
#   the suite's rows (CEL_SERVE_ADOPT_DATA): one new row, one row that repeats a unit
_adopt_proc() { # <dir> <pid> <start>: a fake process with a start time, argv and cgroup
  local p="$1/proc/$2"
  mkdir -p "$p"
  printf '%s (x) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 0 %s 0\n' "$2" "$3" > "$p/stat"
}
_adopt_world() { # <dir>
  local w="$1" pid
  mkdir -p "$w/state" "$w/cg/unitA" "$w/units" "$w/app" "$w/svc"
  export FIXW="$w" LOGF="$w/log" CEL_SERVE_STATE="$w/state" CEL_SERVE_PROC_ROOT="$w/proc" \
    CEL_SERVE_CGROUP_ROOT="$w/cg" CEL_SERVE_SYSTEMCTL="$w/systemctl" CEL_SYSTEMD_DIR="$w/units" \
    CEL_CONFIG_FILE="$w/config.yaml" CEL_SERVICES_STATE="$w/svc"
  printf 'serve:\n  ignore: "ignored-tool"\n' > "$CEL_CONFIG_FILE"
  for pid in 4001 4002 4003 4004 4005 4006 4007 4008 4009; do _adopt_proc "$w" "$pid" 1234; done
  mkdir -p "$w/proc/4008" "$w/proc/4009"
  printf '0::/user.slice/user@1000.service/app.slice/cel-pages.service\n' > "$w/proc/4008/cgroup"
  printf '0::/user.slice/user@1000.service/app.slice/hermes-gateway.service\n' > "$w/proc/4009/cgroup"
  printf '%s' 209715200 > "$w/cg/unitA/memory.current"
  printf '{"name":"demo","unit":"cel-serve-demo.service","kind":"unit","owner":"x"}\n' > "$w/state/demo.json"
  printf '{"name":"pidled","kind":"pid","pid":4004,"pid_start":"1234","owner":"x"}\n' > "$w/state/pidled.json"
  printf '%s\n' "$CEL_SYSTEMD_DIR/cel-dash.service" > "$w/units/cel-dash.service.FragmentPath"
  printf '%s\n' "$CEL_SYSTEMD_DIR/cel-pages.service" > "$w/units/cel-pages.service.FragmentPath"
  _adopt_unit "$w" cel-serve-demo.service "cel serve demo" "/bin/x" 0 ""
  _adopt_unit "$w" vite-dev.service "dev server" "{ path=/usr/bin/vite ; argv[]=/usr/bin/vite --port 9100 }" 4500 unitA
  _adopt_unit "$w" preview-box.service "preview box" "/usr/bin/preview-serve" 0 ""
  _adopt_unit "$w" wiki.service "wiki" "/usr/bin/wiki" 0 ""
  _adopt_unit "$w" cel-dash.service "dashboard server" "/x/cel dash" 4701 ""
  _adopt_unit "$w" box-server.service "box" "{ path=/x/server ; argv[]=/x/server }" 4700 unitA
  printf '%s\n' cel-serve-demo.service vite-dev.service preview-box.service wiki.service cel-dash.service box-server.service \
    | sed 's/$/ loaded active running fixture/' > "$w/units.list"
  export CEL_SERVE_PROC_DATA=$'4001\t5173\t40960\t100\t'"$w/app"$'\tvite --port 5173\n4002\t0\t1024\t50\t'"$w/app"$'\tnode /opt/omp/bin/omp --hook x\n4003\t9000\t2048\t60\t'"$w/app"$'\tpython3 -m http.server 9000\n4004\t7000\t2048\t60\t'"$w/app"$'\tnode /srv/led.js\n4005\t7001\t4096\t70\t'"$w/app"$'\tnode ./weird"name\\x.js --port=7001\n4006\t0\t1024\t40\t'"$w/app"$'\tignored-tool --serve\n4007\t8080\t1024\t30\t'"$w/app"$'\thttp-server /home/u/claude -p 8080\n4008\t0\t1024\t30\t'"$w/app"$'\tnode /srv/pages.js\n4009\t0\t1024\t30\t'"$w/app"$'\tnode /srv/app/server.js'
  export CEL_SERVE_ADOPT_DATA='[{"unit":"adopted.service","pid":4600,"command":"adopted \"cmd\"","port":1234,"memory_mb":5,"age_seconds":9,"worktree":"/w"},{"unit":"vite-dev.service","pid":4500,"command":"dup","port":1,"memory_mb":1,"age_seconds":1,"worktree":"/dup"}]'
  cat > "$w/systemctl" <<'EOF'
#!/bin/bash
# the fixture's user manager: list-units, and show with -p (one value with --value, else Key=value blocks)
printf 'systemctl %s\n' "$*" >> "$FIXW/log"
props=() units=() value=0 list=0
for a in "$@"; do
  case "$a" in
    --user|show) ;;
    list-units) list=1 ;;
    --value) value=1 ;;
    -p) pending=1 ;;
    *) if [ "${pending:-0}" = 1 ]; then props+=("$a"); pending=0; elif [ "$a" != "--type=service" ] && [[ "$a" != --* ]] && [ "$a" != running ]; then units+=("$a"); fi ;;
  esac
done
if [ "$list" = 1 ]; then cat "$FIXW/units.list"; exit 0; fi
[ "$value" = 1 ] || [ ! -f "$FIXW/show-fails" ] || exit 1
for u in "${units[@]}"; do
  [ "$value" = 1 ] || [ ! -f "$FIXW/units/$u.no-block" ] || continue
  if [ "$value" = 1 ]; then
    f="$FIXW/units/$u.${props[0]}"; if [ -f "$f" ]; then v="$(<"$f")"; printf '%s\n' "$v"; else printf '\n'; fi
  else
    for p in "${props[@]}"; do
      if [ "$p" = Id ]; then printf 'Id=%s\n' "$u"; else f="$FIXW/units/$u.$p"; v=''; [ -f "$f" ] && v="$(<"$f")"; printf '%s=%s\n' "$p" "$v"; fi
    done
    printf '\n'
  fi
done
EOF
  chmod +x "$w/systemctl"
}
_adopt_unit() { # <dir> <unit> <description> <execstart> <mainpid> <cgroup-dir>
  local u="$1/units/$2"
  printf '%s' "$3" > "$u.Description"
  printf '%s' "$4" > "$u.ExecStart"
  printf '%s' "$5" > "$u.MainPID"
  if [ -n "$6" ]; then printf '/%s' "$6" > "$u.ControlGroup"; else : > "$u.ControlGroup"; fi
}
_adopt_clean() { unset FIXW LOGF CEL_SERVE_STATE CEL_SERVE_PROC_ROOT CEL_SERVE_CGROUP_ROOT CEL_SERVE_SYSTEMCTL CEL_SYSTEMD_DIR CEL_CONFIG_FILE CEL_SERVICES_STATE CEL_SERVE_PROC_DATA CEL_SERVE_ADOPT_DATA; }

# The rows the committed scan gives on the fixture box, and the rows the scan
# gives now, are the same rows in the same order. age_seconds is read from the
# process table and moves, so it is left out of the comparison (and checked as a
# number on its own).
test_serve_adopt_rows_match_the_committed_scan_row_for_row() {
  local w old new
  w="$(mktemp -d)"; _adopt_world "$w"
  old="$(_old_serve_adopt_json)"
  new="$(serve_adopt_json)"
  assert_eq "$(jq -S 'map(del(.age_seconds))' <<<"$new")" "$(jq -S 'map(del(.age_seconds))' <<<"$old")" || { _adopt_clean; rm -rf "$w"; return 1; }
  assert_eq "$(jq -c 'map(del(.age_seconds)) == map(del(.age_seconds))' <<<"$new")" true || { _adopt_clean; rm -rf "$w"; return 1; }
  assert_eq "$(jq -c '[.[] | (.unit // (.pid | tostring))] | sort' <<<"$new")" \
    '["4001","4003","4005","4007","adopted.service","box-server","preview-box","vite-dev"]' || { _adopt_clean; rm -rf "$w"; return 1; }
  assert_eq "$(jq -r 'all(.age_seconds | type == "number")' <<<"$new")" true || { _adopt_clean; rm -rf "$w"; return 1; }
  _adopt_clean; rm -rf "$w"
}

# A command, or systemd-run's description of one, can hold newlines: the whole
# of it is judged and listed, and no line of it is taken for a property.
test_serve_adopt_reads_a_command_of_several_lines_whole() {
  local w old new
  w="$(mktemp -d)"; _adopt_world "$w"
  _adopt_unit "$w" dev-script.service $'[systemd-run] /bin/sh -c dev\nMainPID=77' $'{ path=/bin/sh ; argv[]=/bin/sh -c cd /srv\nMainPID=99\n\nControlGroup=/nope\nId=wiki.service\nexec dev }' 4500 unitA
  _adopt_unit "$w" dev-spared.service "dev" $'{ path=/bin/sh ; argv[]=/bin/sh -c cd /srv\nexec ignored-tool }' 0 ""
  _adopt_unit "$w" late-word.service "job" $'{ path=/bin/sh ; argv[]=/bin/sh -c cd /srv\nexec wrangler }' 0 ""
  printf '%s loaded active running fixture\n' dev-script.service dev-spared.service late-word.service >> "$w/units.list"
  export CEL_SERVE_ADOPT_DATA='[]'
  old="$(_old_serve_adopt_json | jq -S 'map(del(.age_seconds))')"
  new="$(serve_adopt_json | jq -S 'map(del(.age_seconds))')"
  _adopt_clean; rm -rf "$w"
  assert_eq "$new" "$old" || return 1
  assert_eq "$(jq -c '[.[].unit // empty] | sort' <<<"$new")" '["box-server","dev-script","late-word","preview-box"]'
}

# Any process, unit or record can be gone or broken by the time it is read. The
# command runs under `set -e`: the scan still ends well, with the rest of its rows.
test_serve_adopt_outlives_what_goes_away_while_it_reads() {
  local w out
  w="$(mktemp -d)"; _adopt_world "$w"
  rm -f "$w/cg/unitA/memory.current"; printf '{"kind":"pid",' > "$w/state/zz-torn.json"
  out="$(/bin/bash -c 'set -euo pipefail; . "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/serve.sh"
    _serve_read_cmdline "$FIXW/proc" 1; echo "cmdline [$REPLY]"
    _serve_status_field_into "$FIXW/proc" 1 Uid:; echo "status [$REPLY]"
    _serve_pid_start_into "$FIXW/proc" 1; echo "start [$REPLY]"
    _serve_age_of "$FIXW/proc" 1; echo "age [$REPLY]"
    serve_adopt_json | jq -c "[.[] | .unit // empty] | sort"
    serve_adopt_json | jq -c ".[] | select(.unit == \"box-server\") | .memory_mb"' 2>&1)" || out+=" (ended $?)"
  _adopt_clean; rm -rf "$w"
  assert_eq "$out" $'cmdline []\nstatus []\nstart []\nage [0]\n["adopted.service","box-server","preview-box","vite-dev"]\n0'
}

# A unit systemctl gave nothing for has no command to judge, so serve.ignore
# could not spare it: it is left out, and the listeners are still listed.
test_serve_adopt_leaves_out_a_unit_systemctl_did_not_answer_for() {
  local w part none
  w="$(mktemp -d)"; _adopt_world "$w"; export CEL_SERVE_ADOPT_DATA='[]'
  : > "$w/units/preview-box.service.no-block"
  part="$(serve_adopt_json | jq -c '[.[] | (.unit // (.pid | tostring))] | sort')"
  : > "$w/show-fails"
  none="$(serve_adopt_json | jq -c '[.[] | (.unit // (.pid | tostring))] | sort')"
  _adopt_clean; rm -rf "$w"
  assert_eq "$part" '["4001","4003","4005","4007","box-server","vite-dev"]' || return 1
  assert_eq "$none" '["4001","4003","4005","4007"]'
}

# argv is NUL-separated, and its last word may have no NUL after it: the Hermes
# desktop server is still known by its flag there.
test_serve_adopt_reads_the_last_word_of_an_argv_without_a_nul() {
  local w rc=0 no=0
  w="$(mktemp -d)"; mkdir -p "$w/1" "$w/2"
  printf 'hermes\0--ssh-session-token-file=/x' > "$w/1/cmdline"; printf 'hermes\0--port=1' > "$w/2/cmdline"
  _serve_cmd_has_ssh_flag "$w" 1 || rc=$?; _serve_cmd_has_ssh_flag "$w" 2 || no=$?
  _serve_read_cmdline "$w" 1; rm -rf "$w"
  assert_eq "$rc $no $REPLY" "0 1 hermes --ssh-session-token-file=/x"
}

# Two systemctl calls ask for every unit's properties, however many units there are
# (a few calls per unit was the scan's cost on a busy box). The committed scan
# asked per unit: red there.
test_serve_adopt_asks_systemctl_for_all_units_in_two_shows() {
  local w n rc=0 log
  w="$(mktemp -d)"; _adopt_world "$w"
  serve_adopt_json >/dev/null || rc=$?
  log="$(cat "$w/log" 2>&1)"; n="$(grep -c -- '--user show -p Id' <<<"$log" || true)"
  _adopt_clean; rm -rf "$w"
  [ "$n" = 2 ] || echo "the scan ended $rc, and asked: $log"
  assert_eq "$n" 2
}

# THE PROCESS COUNT OF A SCAN. A box with 60 user units and 60 listening pids
# (the box the scan was too slow on) is built on fake processes and units, and
# every external program the scan could start is a logging shim on PATH that
# then runs the real one: whatever a scan forks by name is counted. (A bash
# $(...) is a fork too and is not counted here; the scan keeps those few.) The
# committed scan started about seven processes for each pid and three for each
# unit; the budget holds the new scan to the fixed cost of the box plus one
# readlink for each unit that has a main pid, so a per-row process cannot creep
# back without this failing.
_adopt_big_world() { # <dir>: 60 listening pids, 60 units (30 with a main pid)
  local w="$1" i pid u
  _adopt_world "$w"
  : > "$w/units.list"
  export CEL_SERVE_PROC_DATA=''
  for ((i = 1; i <= 60; i++)); do
    pid=$((5000 + i)); _adopt_proc "$w" "$pid" 1234
    printf -v u 'unit%02d.service' "$i"
    printf '%s loaded active running fixture\n' "$u" >> "$w/units.list"
    _adopt_unit "$w" "$u" "dev server $i" "/usr/bin/vite --port $((9000 + i))" "$(( i <= 30 ? 6000 + i : 0 ))" ""
    CEL_SERVE_PROC_DATA+="$pid"$'\t'"$((7000 + i))"$'\t'"2048"$'\t'"60"$'\t'"$w/app"$'\t'"node /srv/app$i/server.js --port $((7000 + i))"$'\n'
  done
  printf '%s' "$CEL_SERVE_PROC_DATA" > "$w/proc.data"
  export CEL_SERVE_PROC_DATA="$(cat "$w/proc.data")"
  export CEL_SERVE_ADOPT_DATA='[]'
  printf 'serve:\n  ignore: "nothing-here"\n' > "$CEL_CONFIG_FILE"
}
_adopt_shims() { # <dir> <log>: a logging shim on PATH for each program a scan can start
  local dir="$1" log="$2" n real
  mkdir -p "$dir"
  for n in jq readlink ss basename dirname uname timeout yq awk sed grep tr cut sort ps date cat head tail wc mktemp; do
    real="$(command -v "$n" 2>/dev/null)" || continue
    { printf '#!/bin/bash\n'; printf 'echo %s >> %q\n' "$n" "$log"; printf 'exec %q "$@"\n' "$real"; } > "$dir/$n"
    chmod +x "$dir/$n"
  done
}
test_serve_adopt_starts_a_bounded_number_of_processes_for_a_big_box() {
  local w n rows oldpath
  w="$(mktemp -d)"; _adopt_big_world "$w"
  _adopt_shims "$w/shims" "$w/spawns"
  export SPAWNLOG="$w/spawns"
  oldpath="$PATH"; PATH="$w/shims:$PATH"
  rows="$(serve_adopt_json)"
  PATH="$oldpath"
  n="$(wc -l < "$w/spawns")"
  n=$(( n + $(wc -l < "$w/log") ))
  assert_eq "$(jq 'length' <<<"$rows")" 120 || { _adopt_clean; rm -rf "$w"; return 1; }
  _adopt_clean; rm -rf "$w"
  # budget: the fixed reads (list-units, two shows, the own-unit checks, the ledger
  # and the config, the rex server's status) and one readlink per unit with a pid
  assert_eq "$([ "$n" -le 70 ] && echo ok || echo "too many: $n")" ok
}
