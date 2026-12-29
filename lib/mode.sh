# shellcheck shell=bash
# cel mode - how a product is built. `solo` is the only mode: one agent plans,
# builds and ships the product itself, with whatever its runtime offers (its
# own worktrees and subagents included). A product that declares no mode is
# solo; a product set to any other value is refused at launch until
# `cel mode <p> solo` moves it over.
#
# The setting lives in workspace.yaml (lib/workspace.sh ws_build_mode).
# Changing it here also restarts the product's live agent on the SAME
# session, so the conversation carries over. The restart waits for the agent
# to finish its turn: an agent can switch its own mode, and its reply is not
# cut off.
[ -n "${_CEL_MODE:-}" ] && return 0
_CEL_MODE=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/run.sh
. "${BASH_SOURCE[0]%/*}/run.sh"

# Which product a bare `cel mode` means. An agent launched for a product
# carries its mailbox (`<product>-orch`) from the launch, which is the most
# reliable answer from inside its pane; a person standing in a product or repo
# directory means that one; a workspace of one product means that one.
_mode_product() { # <wsdir> -> product, or nothing
  local wsdir="$1" p rel
  # A lane's mailbox is <product>-<lane>, so the launch says the product.
  if [ -n "${CEL_PRODUCT:-}" ] && { [ -z "${CEL_INBOX_WS:-}" ] || [ "$CEL_INBOX_WS" = "$(ws_name "$wsdir")" ]; } \
     && ws_product_names "$wsdir" | grep -qxF "$CEL_PRODUCT"; then
    printf '%s' "$CEL_PRODUCT"; return 0
  fi
  if [ -n "${CEL_INBOX_ME:-}" ] && [ "${CEL_INBOX_ME%-orch}" != "$CEL_INBOX_ME" ] \
     && { [ -z "${CEL_INBOX_WS:-}" ] || [ "$CEL_INBOX_WS" = "$(ws_name "$wsdir")" ]; }; then
    p="${CEL_INBOX_ME%-orch}"
    ws_product_names "$wsdir" | grep -qxF "$p" && { printf '%s' "$p"; return 0; }
  fi
  rel="${PWD#"$wsdir"/}"
  case "$rel" in
    products/*) p="${rel#products/}"; printf '%s' "${p%%/*}"; return 0 ;;
    repos/*)    p="${rel#repos/}"; ws_product_of_repo "$wsdir" "${p%%/*}"; return 0 ;;
  esac
  local -a ps; mapfile -t ps < <(ws_product_names "$wsdir")
  [ "${#ps[@]}" -eq 1 ] && printf '%s' "${ps[0]}"
  return 0
}

# Write `mode` on the product's own entry: products[] for a declared product,
# repos[] for an implicit one - the same place ws_build_mode reads.
#
# AS ONE LINE, NOT A ROUND-TRIP. workspace.yaml is written by hand and
# commented heavily; a `yq -Y` round-trip moves comments and loses alignment
# and flow style to set one key. So the text is edited in place: inside the
# block of the `- name: <product>` item under the right top-level key, an
# existing `mode:` line is replaced, otherwise one is inserted right after the
# name line at the item's key indentation. A flow-style item (`- { name: x }`)
# is refused rather than rewritten.
#
# The result must equal the original with exactly this one key set, compared
# as plain data, or nothing is written. The write replaces the file a symlink
# points at, never the link, and keeps a missing final newline missing.
#
# NEVER OVER SOMEONE ELSE'S EDIT. cel mode writers queue on one lock, and the
# edit is made from a snapshot: if the file no longer matches it right before
# the rename (the owner saved meanwhile), or the lock cannot be had, nothing
# is written and it returns 2. A box without flock(1) skips only the lock.
_mode_write() { # <wsdir> <product> <mode> -> 0 written, 1 refused, 2 changed underneath
  local f tmp key snap fd="" rc=0
  f="$(readlink -f "$1/workspace.yaml")" || return 1
  if ws_product_declared "$1" "$2"; then key=products; else key=repos; fi
  if have flock; then
    mkdir -p "$1/.cel" && exec {fd}>"$1/.cel/workspace.lock" || return 2
    flock -w "${CEL_MODE_WRITE_LOCK_WAIT:-10}" "$fd" || { exec {fd}>&-; return 2; }
  fi
  snap="$(mktemp)" || { [ -z "$fd" ] || exec {fd}>&-; return 1; }
  tmp="$(mktemp "$f.cel-mode.XXXXXX")" || { rm -f -- "$snap"; [ -z "$fd" ] || exec {fd}>&-; return 1; }
  cat -- "$f" > "$snap" || { rm -f -- "$snap" "$tmp"; [ -z "$fd" ] || exec {fd}>&-; return 1; }
  if awk -v sect="$key" -v name="$2" -v mode="$3" '
    function ind(s) { match(s, /^ */); return RLENGTH }
    function noise(s) { return s ~ /^[ \t]*$/ || s ~ /^[ \t]*#/ }
    function strip(v) { sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v)
                        if (v ~ /^".*"$/ || v ~ /^\x27.*\x27$/) v = substr(v, 2, length(v) - 2)
                        return v }
    { L[NR] = $0 }
    END {
      # 1. the `- name: <name>` line of the item, inside the top-level section
      insect = 0; s = 0
      for (i = 1; i <= NR; i++) {
        # a top-level key opens or closes the section; a `- ` at column 0 is an
        # item of an unindented sequence (`products:\n- name: a`), not a key
        if (!noise(L[i]) && ind(L[i]) == 0 && L[i] !~ /^-/) insect = (L[i] ~ ("^" sect ":[ \t]*(#.*)?$"))
        if (!insect) continue
        if (L[i] ~ /^[ \t]*-[ \t]*\{/ && L[i] ~ ("name:[ \t]*[\"\x27]?" name "[\"\x27]?[ \t]*[,}]")) exit 3
        if (L[i] ~ /^[ \t]*-[ \t]+name:/) {
          v = L[i]; sub(/^[ \t]*-[ \t]+name:[ \t]*/, "", v)
          if (strip(v) == name) { s = i; break }
        }
      }
      if (!s) exit 3
      dash = ind(L[s]); match(L[s], /^[ \t]*-[ \t]+/); pad = sprintf("%" RLENGTH "s", "")
      # 2. the item ends at the next real line at or left of its dash
      e = NR + 1
      for (i = s + 1; i <= NR; i++) if (!noise(L[i]) && ind(L[i]) <= dash) { e = i; break }
      # 3. replace its own `mode:` line, keeping a trailing comment, else insert
      m = 0
      for (i = s + 1; i < e; i++) if (L[i] ~ ("^" pad "mode:")) { m = i; break }
      for (i = 1; i <= NR; i++) {
        if (i == m) {
          c = ""; if (match(L[i], /[ \t]+#.*$/)) c = substr(L[i], RSTART)
          print pad "mode: " mode c; continue
        }
        print L[i]
        if (i == s && !m) print pad "mode: " mode
      }
    }' "$snap" > "$tmp" \
     && { [ -z "$(tail -c1 "$snap")" ] || truncate -s -1 "$tmp"; } \
     && [ "$(yq -cS --arg k "$key" --arg n "$2" --arg m "$3" \
            '(.[$k][] | select(.name == $n)).mode = $m' "$snap")" = "$(yq -cS . "$tmp")" ]; then
    chmod --reference="$f" "$tmp" 2>/dev/null || true
    if cmp -s -- "$snap" "$f"; then mv -f -- "$tmp" "$f" || rc=1; else rc=2; fi
  else
    rc=1
  fi
  rm -f -- "$tmp" "$snap"
  [ -z "$fd" ] || exec {fd}>&-
  return "$rc"
}

# THE PRODUCT'S OWN AGENT, by name AND directory. Any agent standing in the
# product directory is not enough: for an implicit product that directory is
# the repo checkout, where a human's own pane may stand too, and restarting it
# would be restarting the wrong thing. Prints its status; returns 1 when no
# such agent is live and 2 when herdr could not be asked - silence from the
# observer is not evidence that the agent is gone.
_mode_agent_status() { # <wsdir> <product> [lane]
  local name cwd roster
  if [ -n "${3:-}" ]; then
    name="$(_run_agent_name "$2/$3")"; cwd="$(ws_solo_dir "$1" "$2")/lane-$3"
  else
    name="$(_run_agent_name "$2/orch")"; cwd="$(ws_product_dir "$1" "$2")"
  fi
  have jq || return 2
  roster="$(cel_agent_list 2>/dev/null)" || return 2
  printf '%s' "$roster" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 || return 2
  printf '%s' "$roster" | jq -er --arg n "$name" --arg c "$cwd" \
    '[.result.agents[] | select(.name == $n and (.cwd // "") == $c)][0] | select(.agent_status) | "\(.agent_status) \(.pid_start // "")"' 2>/dev/null \
    || return 1
}

# The restart, detached from whoever asked: when the product's own agent runs
# `cel mode`, it is mid-turn, and restarting it then would kill the turn that
# asked. A transient user unit outlives the caller and has its own cgroup (a
# plain `setsid` would die with a steward tick's unit - lib/dash.sh); without
# systemd it falls back to setsid.
#
# ONE PENDING RESTART PER PRODUCT, AND IT IS NEVER STOPPED. Stopping an earlier
# waiter could kill a restart already half done (exit keys sent, relaunch not
# yet), leaving the pane dead. A pending one is left alone instead: the
# relaunch reads `mode:` when it fires, so it lands on the latest word anyway.
# The waiter also holds a per-product lock, so the
# setsid fallback cannot double-restart either.
_mode_unit() { # <ws> <product>
  printf 'cel-mode-%s-%s' "$1" "$2" | tr -c 'A-Za-z0-9_.-' '-'
}
# Run <cmd...> detached from the caller as user unit <unit> (setsid without
# systemd). 0 scheduled, 3 when that unit is already running.
_mode_detach() { # <unit> <cmd...>
  local unit="$1"; shift
  if [ -n "${CEL_TESTING:-}" ] && [ -n "${CEL_MODE_LAUNCH:-}" ]; then
    "$CEL_MODE_LAUNCH" "$@"; return $?
  fi
  if have systemd-run && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user is-active --quiet "$unit.service" 2>/dev/null && return 3
    local -a envs=(--setenv=PATH="$PATH" --setenv=HOME="$HOME" --setenv=CEL_ROOT="$CEL_ROOT")
    [ -z "${HERDR_SOCKET_PATH:-}" ] || envs+=(--setenv=HERDR_SOCKET_PATH="$HERDR_SOCKET_PATH")
    [ -z "${CEL_REGISTRY:-}" ] || envs+=(--setenv=CEL_REGISTRY="$CEL_REGISTRY")
    systemd-run --user --quiet --collect --unit "$unit" "${envs[@]}" "$@" && return 0
  fi
  setsid nohup "$@" >/dev/null 2>&1 < /dev/null &
}
_mode_schedule_restart() { # <wsdir> <product> [lane] -> 0 scheduled, 3 one already pending
  local ws; ws="$(ws_name "$1")"
  # `.lane-` keeps a lane's unit apart from the main agent of a product that
  # happens to be named <product>-<lane>.
  _mode_detach "$(_mode_unit "$ws" "$2${3:+.lane-$3}")" "$CEL_ROOT/bin/cel" mode --restart-when-idle "$2" \
    ${3:+--lane "$3"} --workspace "$ws"
}

# The waiter itself. Relaunches an agent once it has been `idle` or `done`
# for two consecutive polls - a turn has gaps between tool calls, and one
# quiet sample in the middle of one is not the end of it. Anything else is not
# quiet: `working` is a turn, and `blocked` is a pending approval the owner
# has not answered, which a restart would throw away. The relaunch never
# passes --force, so `cel agent start --restart` itself still refuses a working agent.
# Gives up after a bound and says so: a waiter must never outlive its reason.
# The status command prints the agent's status and, where it is known, the
# start time of its program: rc 1 means not live, rc 2 means herdr could not
# be asked.
# IT ENDS AS DONE WHEN THE AGENT CAME BACK ANOTHER WAY: a program that was started after this waiter is the restart that was asked for
# (the owner's own line with --force, say), and a second one would cut off what the agent has begun since.
# A RELAUNCH THAT IS REFUSED IS TRIED AGAIN, up to three times more, each after a pause and two new quiet looks: nobody is there to
# read a detached waiter's words, and the common refusal passes by itself (a session that was started less than a minute ago is not
# started again yet, _run_session_claim). When it does not come in the end, _MODE_WHY says why, for the one who asked (_mode_not_back).
_MODE_WHY=""
_mode_when_quiet() { # <lock-file> <name> <then-what> -- <status cmd...> -- <relaunch cmd...>
  local lock="$1" name="$2" then="$3"; shift 3; [ "${1:-}" = -- ] && shift
  local -a st=() re=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do st+=("$1"); shift; done
  [ $# -gt 0 ] && shift; re=("$@")
  local status born mine rc quiet=0 waited=0 tries=0 gone=0 said; _MODE_WHY=""
  mine="$BASHPID"; mine="$(_shim_pid_start "$mine")" || mine=""   # not inside $( ): BASHPID is that subshell's there
  local poll="${CEL_MODE_POLL_SECS:-5}" limit="${CEL_MODE_WAIT_SECS:-7200}" again="${CEL_MODE_AGAIN_SECS:-30}"
  mkdir -p "$(dirname "$lock")"
  exec 8>"$lock"
  flock -n 8 || { c_warn "a restart of $name is already pending"; return 0; }
  while [ "$waited" -lt "$limit" ]; do
    rc=0; status="$("${st[@]}")" || rc=$?
    read -r status born <<<"$status" || true
    if [ "$rc" = 0 ] && [[ "$born" =~ ^[0-9]+$ && "$mine" =~ ^[0-9]+$ ]] && [ "$born" -gt "$mine" ]; then
      c_ok "$name was started again meanwhile - nothing left to do"; _MODE_WHY=""; return 0
    fi
    case "$rc" in
      1) # one look without it is no answer: another restart of it may be between the end of the old one and the start of the new
         gone=$((gone + 1)); quiet=0
         if [ "$gone" -lt 2 ]; then sleep "$again"; waited=$((waited + again)); continue; fi
         c_warn "$name is not live any more - $then"; _MODE_WHY="${_MODE_WHY:+$_MODE_WHY; }it is not running any more"; return 0 ;;
      2) quiet=0 ;;   # the observer stuttered: ask again, decide nothing
      *) gone=0
         case "$status" in idle|done|error) quiet=$((quiet + 1)) ;; *) quiet=0 ;; esac ;;
    esac
    if [ "$quiet" -ge 2 ]; then
      rc=0; said="$(mktemp)" || return 1
      "${re[@]}" >"$said" 2>&1 || rc=$?
      cat "$said"
      if [ "$rc" = 0 ]; then rm -f "$said"; _MODE_WHY=""; return 0; fi
      # the line it was refused with (die), else its last one: without colours, and nothing else of what a launch prints
      _MODE_WHY="$(sed 's/\x1b\[[0-9;]*m//g; s/^[[:space:]]*//; s/[[:space:]]*$//' "$said" | awk 'NF { last = $0 } /^✗ / { die = $0 } END { print (die != "" ? substr(die, index(die, " ") + 1) : last) }' | cut -c1-400)"
      rm -f "$said"; [ -n "$_MODE_WHY" ] || _MODE_WHY="the start failed without a word (exit $rc)"
      tries=$((tries + 1))
      [ "$tries" -lt 4 ] || return "$rc"
      c_warn "$name was not restarted (try $tries of 4) - trying again in ${again}s"
      quiet=0; sleep "$again"; waited=$((waited + again))
      continue
    fi
    sleep "$poll"; waited=$((waited + poll))
  done
  c_err "$name was not idle within ${limit}s - not restarted; $then"
  _MODE_WHY="${_MODE_WHY:+$_MODE_WHY; then }it was busy the whole time ($((limit / 60)) minutes)"
  return 1
}
# A RESTART THAT WAS PROMISED AND DID NOT COME IS SAID WHERE IT IS SEEN WITHOUT THE AGENT: the owner gets a to-do for core, since
# nobody else can start it; core gets a mail for any other agent. With the reason and the line that starts it by hand.
_mode_not_back() { # <name> <why> <line> [the agent's workspace]
  local ws="${4:-}"; declare -F registry_names >/dev/null || . "$CEL_ROOT/lib/registry.sh"
  [ -n "$ws" ] || ws="$(registry_names 2>/dev/null | head -n1 || true)"
  if [ "$1" = core ]; then
    CEL_ROLE=core "$CEL_ROOT/bin/cel" decide todo ${ws:+--workspace "$ws"} --urgent --title "Core did not restart" \
      --happened "The restart of core that was asked for did not come. The reason cel gives: $2." \
      --action "Run this in your own terminal: $3. Only if that refuses because core 'is working', run it with --force at the end; that cuts off whatever core is doing." >/dev/null
  else
    CEL_SENT_BY_CEL=1 "$CEL_ROOT/bin/cel" inbox send root "The restart of $1 that was asked for did not come. The reason: $2. To start it by hand: $3" \
      --from cel-mode --kind status ${ws:+--workspace "$ws"} >/dev/null
  fi || c_err "could not say that $1 did not restart: $2"
}
# THE RELAUNCH IS A PROCESS OF ITS OWN: a refusal inside it (die) ends that process and not the waiter, which has to try again or to
# tell; and it runs under its own errexit, which a function called with `|| rc=$?` would lose.
_mode_start() { "$CEL_ROOT/bin/cel" agent start "$@" 8>&-; } # 8: the waiter's lock, not for what it starts
_mode_relaunch() { # <wsdir> <product> [lane]
  # From the workspace directory, so no registry lookup stands between the
  # waiter and the one launch path that picks the role from `mode:`.
  if [ -n "${3:-}" ]; then ( cd "$1" && _mode_start solo --product "$2" --lane "$3" --restart )
  else ( cd "$1" && _mode_start orchestrator --product "$2" --restart ); fi
}
_mode_restart_when_idle() { # <wsdir> <product> [lane]
  local who="$2-orch" lock="$1/.cel/mode-restart-$2.lock" line="cel agent start orchestrator --product $2 --restart" rc=0
  [ -z "${3:-}" ] || { who="$(_run_agent_name "$2/$3")"; lock="$1/.cel/mode-restart-$2.lane-$3.lock"; line="cel agent start solo --product $2 --lane $3 --restart"; }
  _mode_when_quiet "$lock" "$who" "the new mode applies at its next launch" \
    -- _mode_agent_status "$1" "$2" ${3:+"$3"} -- _mode_relaunch "$1" "$2" ${3:+"$3"} || rc=$?
  [ -z "$_MODE_WHY" ] || _mode_not_back "$who" "$_MODE_WHY" "$line --workspace $(ws_name "$1")" "$(ws_name "$1")"
  return "$rc"
}

cmd_mode() { # [product] [solo] [--workspace w] [--no-restart]
  local product="" want="" workspace="" restart=1 when_idle=0 lane=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) workspace="$2"; shift 2 ;;
      --no-restart) restart=0; shift ;;
      --restart-when-idle) when_idle=1; shift ;;
      --lane) lane="$2"; shift 2 ;;
      solo) want="$1"; shift ;;
      -h|--help)
        printf 'usage: cel mode [<product>] [solo] [--workspace <w>] [--no-restart]\n'
        return 0 ;;
      -*) die "cel mode: unknown argument '$1'" ;;
      *) [ -z "$product" ] || die "cel mode: one product at a time (got '$product' and '$1')"
         product="$1"; shift ;;
    esac
  done

  local wsdir
  if [ -n "$workspace" ]; then
    wsdir="$(registry_require "$workspace")" || exit 1
  elif ! wsdir="$(ws_current)"; then
    [ -n "${CEL_INBOX_WS:-}" ] || die_err "cel mode: not inside a workspace (cd into one, or pass --workspace <name>)"
    wsdir="$(registry_require "$CEL_INBOX_WS")" || exit 1
  fi
  [ -n "$product" ] || product="$(_mode_product "$wsdir")"
  [ -n "$product" ] || die_err "cel mode: which product? ($(ws_product_names "$wsdir" | paste -sd' ' -))"
  ws_product_names "$wsdir" | grep -qxF "$product" \
    || die_err "cel mode: '$product' is not a product of workspace '$(ws_name "$wsdir")' ($(ws_product_names "$wsdir" | paste -sd' ' -))"

  if [ "$when_idle" -eq 1 ]; then
    _mode_restart_when_idle "$wsdir" "$product" ${lane:+"$lane"}; return $?
  fi

  local have_mode; have_mode="$(ws_build_mode "$wsdir" "$product")"
  if [ -z "$want" ]; then
    printf '%s: %s\n' "$product" "$have_mode"
    return 0
  fi
  if [ "$have_mode" = "$want" ]; then
    c_ok "$product is already $want"
    return 0
  fi

  local wrc=0; _mode_write "$wsdir" "$product" "$want" || wrc=$?
  [ "$wrc" -ne 2 ] \
    || die "cel mode: $wsdir/workspace.yaml changed while this edit was being made, or another cel mode is writing it - nothing was written; run it again"
  [ "$wrc" -eq 0 ] \
    || die "cel mode: could not set mode on '$product' in $wsdir/workspace.yaml - the entry is in a layout this edits only by hand (a flow-style \`{ name: ... }\` item), or the edit would have changed more than that key. Nothing was written; add \`mode: $want\` to its entry yourself"
  [ "$(ws_build_mode "$wsdir" "$product")" = "$want" ] \
    || die "cel mode: wrote $wsdir/workspace.yaml but it still reads '$(ws_build_mode "$wsdir" "$product")' for $product"
  c_ok "$product: $have_mode -> $want (workspace.yaml)"

  local rc=0; _mode_agent_status "$wsdir" "$product" >/dev/null || rc=$?
  if [ "$rc" -eq 1 ]; then
    printf '  %s-orch is not live - %s starts as %s at its next launch\n' "$product" "$product" "$want"
  elif [ "$restart" -eq 0 ]; then
    printf '  %s-orch keeps its current role until it is restarted (--no-restart)\n' "$product"
  else
    # rc 2 (herdr unreadable) still schedules: the waiter asks again, and it is
    # the waiter, not this call, that decides whether anything is restarted.
    rc=0; _mode_schedule_restart "$wsdir" "$product" || rc=$?
    case "$rc" in
      0) printf '  %s-orch restarts as %s on the same session once it is idle\n' "$product" "$want" ;;
      3) printf '  a restart of %s-orch is already pending; it will start it as %s\n' "$product" "$want" ;;
      *) die "cel mode: could not schedule the restart - run: cel agent start orchestrator --product $product --restart" ;;
    esac
  fi
}
