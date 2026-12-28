# shellcheck shell=bash
# cel decide - one queue for every decision an orchestrator needs from the owner.
#
# A decision is a RECORD in the workspace's inbox JSONL, not a question left at
# the end of a chat turn or mixed into root mail: `kind: decision`, addressed
# to `owner`, with structured fields. `list` reads every workspace, `answer`
# resolves it and mails the answer to the asker (its inbox hook wakes it -
# nothing is ever typed into a pane), and the steward stops nagging.
[ -n "${_CEL_DECIDE:-}" ] && return 0
_CEL_DECIDE=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/rex.sh
. "${BASH_SOURCE[0]%/*}/rex.sh"
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"
# shellcheck source=lib/rt.sh
. "${BASH_SOURCE[0]%/*}/rt.sh"   # cmd_inbox: the mailbox, which is the Rust `cel inbox`
# shellcheck source=lib/identity.sh
. "${BASH_SOURCE[0]%/*}/identity.sh"

# ROUTING (people: in workspace.yaml). A question names a topic; the topic is
# a role; the route is the people holding that role for the asker's product,
# else the workspace's owners, computed once at ask time and kept on the
# record as `route: {role, product, people}`. `to` stays "owner", so every
# reader that knew decisions before routing still finds them. With no
# people: (or nobody holding the role and no owner) there is no route and
# nothing below changes: anyone answers, --by is free text.
_DECIDE_TOPICS="product qa design release merge owner"
_decide_topic_role() { # <topic> -> the people role it is routed to
  case "$1" in
    product) printf product-lead ;; merge) printf approver ;;
    qa|design|release|owner) printf '%s' "$1" ;;
    *) return 1 ;;
  esac
}

# The asker's product: its launch's CEL_PRODUCT, else the longest declared
# product whose name prefixes the mailbox (<p>-orch, <p>-lead, <p>-<lane>).
_decide_asker_product() { # <wsdir> <asker>
  if [ -n "${CEL_PRODUCT:-}" ]; then printf '%s' "$CEL_PRODUCT"; return 0; fi
  local p best=""
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$2" in "$p"-*) [ "${#p}" -le "${#best}" ] || best="$p" ;; esac
  done < <(ws_product_names "$1" 2>/dev/null)
  printf '%s' "$best"
}

_decide_route() { # <ws> <asker> <topic> -> route json, or nothing
  local wsdir role product holders
  wsdir="$(registry_path "$1" 2>/dev/null || true)"
  [ -n "$wsdir" ] && [ -f "$wsdir/workspace.yaml" ] || return 0
  [ "$(ws_people_json "$wsdir" 2>/dev/null || printf '[]')" != "[]" ] || return 0
  role="$(_decide_topic_role "$3")" || return 0
  product="$(_decide_asker_product "$wsdir" "$2")"
  holders="$(ws_role_holders "$wsdir" "$product" "$role" 2>/dev/null || true)"
  [ -n "$holders" ] || holders="$(ws_role_holders "$wsdir" "$product" owner 2>/dev/null || true)"
  [ -n "$holders" ] || return 0
  jq -nc --arg r "$role" --arg p "$product" --arg h "$holders" \
    '{role: $r, product: (if $p == "" then null else $p end), people: ($h | split("\n") | map(select(. != "")))}'
}

# What THIS LOGIN is to each open decision, the one rule `list`, the
# dashboard and `answer|drop` all read: `me` (its person in that workspace,
# or null), `mine` (unrouted, or routed to me) and `answerable` (unrouted, or
# me holds the route, or me is an owner - workspace-wide or for the route's
# product). An unrouted decision reads topic `owner`.
_decide_annotate() { # <records, one per line> -> the same records, annotated
  local ws wsdir me people
  for ws in $(jq -r '.workspace' <<< "$1" | awk 'NF && !seen[$0]++'); do
    wsdir="$(registry_path "$ws" 2>/dev/null || true)"; me=""; people='[]'
    if [ -n "$wsdir" ] && [ -f "$wsdir/workspace.yaml" ]; then
      me="$(ws_me "$wsdir")"
      people="$(ws_people_json "$wsdir" 2>/dev/null || true)"; [ -n "$people" ] || people='[]'
    fi
    jq -c --arg ws "$ws" --arg me "$me" --argjson people "$people" '
      select(.workspace == $ws) | . as $d
      | (($d.route.people // []) | length > 0) as $routed
      | ($me != "" and (($d.route.people // []) | index($me)) != null) as $held
      | ($me != "" and ([$people[]? | objects | select(.id == $me)
          | ((.roles // []) + ((.products // {})[$d.route.product // ""] // []))[]?] | index("owner")) != null) as $owner
      | $d + {topic: ($d.topic // "owner"), me: (if $me == "" then null else $me end),
              mine: (($routed | not) or $held), answerable: (($routed | not) or $held or $owner)}' <<< "$1"
  done
}

# Who the resolution records, or a refusal. An agent never answers or drops
# an owner question (core relays the owner's word only on an unrouted one),
# and never an owner TO-DO at all: whether he did it, or made it a task, is
# his own word, so core does not relay it either.
# With me: set the answer is recorded under me, and --by may only repeat it;
# a routed question is answered by its people, or by an owner as
# "<id> (owner)". With no me: --by is free text, as before, on an unrouted
# question only.
_decide_by() { # <verb> <record> <--by value or ""> -> by
  local verb="$1" rec="$2" by="$3" ann asker id role me routed where
  ann="$(_decide_annotate "$rec")"
  asker="$(jq -r .asker <<< "$ann")"; id="$(jq -r .id <<< "$ann")"
  routed="$(jq -r '(.route.people // []) | length > 0' <<< "$ann")"
  role="$(cel_agent_role)"
  case "$role" in
    "") ;;
    core)
      [ "$(jq -r '.todo == true' <<< "$ann")" != true ] \
        || die "cel decide $verb: an agent does not answer an owner to-do - $asker waits for the owner himself (task, not_for_me or done is his own word, from his shell, the dashboard or Focus Flow)"
      [ "$routed" = false ] || die "cel decide $verb: an agent does not answer an owner question - $asker waits for a person (core relays the owner's word only on an unrouted one)" ;;
    *) die "cel decide $verb: an agent does not answer an owner $(jq -r 'if .todo == true then "to-do" else "question" end' <<< "$ann") - $asker waits for a person" ;;
  esac
  me="$(jq -r '.me // ""' <<< "$ann")"
  if [ -n "$me" ]; then
    [ -z "$by" ] || [ "$by" = "$me" ] \
      || die "cel decide $verb: --by $by is not this login's person (me: $me) - an answer is recorded under who gave it"
    by="$me"
  fi
  [ -n "$by" ] || by="$(cmd_inbox whoami)"
  if [ "$routed" = true ]; then
    where="$(jq -r '.route | "\(.role)\(if (.product // "") != "" then " for " + .product else "" end) (\(.people | join(", ")))"' <<< "$ann")"
    [ -n "$me" ] || die "cel decide $verb: $id is routed to $where; this login names no person (no me: in its workspace.local.yaml) - only they or an owner answer it"
    jq -e '.answerable' <<< "$ann" >/dev/null \
      || die "cel decide $verb: $id is routed to $where; this login is $me - only they or an owner answer it"
    jq -e --arg m "$me" '.route.people | index($m) != null' <<< "$ann" >/dev/null || by="$me (owner)"
  fi
  printf '%s' "$by"
}

# HOW AN ANSWER WAS GIVEN, recorded on its resolution as `via`, or a
# refusal. Run after _decide_by, so an agent role is already refused and
# only core and a role-less process reach here. THE ABSENCE OF AN AGENT'S
# MARKS IS NOT A PERSON: every path is identified positively.
#   core        core relaying the owner's word (an unrouted question only)
#   dashboard   the cel-dash unit's own node started this cel
#               (_decide_from_dashboard)
#   shell       a terminal on stdin AND an unbroken chain of parents to a
#               session a person opens, through no agent (_decide_human_chain)
#   focus_flow  the cel-decide-bridge unit's own pass, in-process
#               (_decide_answer_as_owner); it never comes through here
# A process with no role that still carries an agent's identity is refused
# first, as `cel backlog` refuses it (_backlog_seat). Same-user limits
# apply; the guard refuses these verbs, pty wrappers around them and the
# _decide_* functions to agents.
_DECIDE_AGENT_VARS='CEL_PRODUCT CEL_INBOX_ME CEL_TEAM CEL_TEAM_ROLE CEL_TEAM_MEMBER'
_decide_via() { # <verb> -> core | dashboard | shell
  local verb="$1" v
  [ "$(cel_agent_role)" != core ] || { printf core; return 0; }
  for v in $_DECIDE_AGENT_VARS; do
    [ -z "${!v:-}" ] || die "cel decide $verb: this process carries $v=${!v} but no agent role - an agent that shed its role is still not a person, however it was detached; nothing recorded"
  done
  if _decide_from_dashboard; then printf dashboard; return 0; fi
  _decide_at_terminal || die "cel decide $verb: no terminal on stdin - a person answers from their own shell, the dashboard or Focus Flow; a piped, detached or background process is not one; nothing recorded"
  _decide_human_chain || die "cel decide $verb: $_DECIDE_CHAIN_WHY - a person answers from a shell they opened (a Rex or herdr pane, ssh, tmux, a terminal), the dashboard or Focus Flow; nothing recorded"
  printf shell
}
_decide_via_json() { jq -nc --arg v "$1" '{via: $v}'; }

# The test seams (CEL_DECIDE_TTY, CEL_PROC_DIR) count only under this
# checkout's own suite (cel_under_suite: decided by the process's ancestry,
# never by a variable), as everywhere else in cel.
# CEL_DECIDE_TTY=1|0 stands in for the terminal a test does not have, and
# with no CEL_PROC_DIR for the person's session too; anywhere else stdin
# decides.
_decide_at_terminal() {
  if [ -n "${CEL_DECIDE_TTY:-}" ] && cel_under_suite; then [ "$CEL_DECIDE_TTY" = 1 ]; return; fi
  [ -t 0 ]
}
_decide_proc() { if [ -n "${CEL_PROC_DIR:-}" ] && cel_under_suite; then printf '%s' "$CEL_PROC_DIR"; else printf /proc; fi; }
_decide_cgroup() { # <proc-root> <pid> -> its cgroup (v2) path
  local l
  { while IFS= read -r l || [ -n "$l" ]; do
      case "$l" in 0::*) printf '%s' "${l#0::}"; return 0 ;; esac
    done < "$1/$2/cgroup"; } 2>/dev/null
  return 1
}
_decide_ppid() { # <proc-root> <pid>
  local s=""
  { read -r s < "$1/$2/stat" || [ -n "$s" ]; } 2>/dev/null || return 1
  s="${s##*) }"; s="${s#* }"; printf '%s' "${s%% *}"
}
_decide_comm() { local c=""; { read -r c < "$1/$2/comm" || [ -n "$c" ]; } 2>/dev/null; printf '%s' "$c"; }
_decide_environ_value() { # <proc-root> <pid> <NAME> -> its non-empty value, else 1
  local item
  { while IFS= read -r -d '' item; do
      case "$item" in "$3="?*) printf '%s' "${item#*=}"; return 0 ;; esac
    done < "$1/$2/environ"; } 2>/dev/null
  return 1
}
_decide_argv() { argv=(); { mapfile -d '' -t argv < "/proc/$1/cmdline"; } 2>/dev/null; }
_decide_arg_is() { # <pid> <argument> <path> -> 0 when the argument, read from <pid>'s cwd, is that file
  local a="$2"
  case "$a" in /*) ;; *) a="/proc/$1/cwd/$a" ;; esac
  [ "$a" -ef "$3" ]
}

# A PERSON'S SESSION. From this cel up, every parent must be outside every
# agent's cgroup (cel-agents.slice: a cgroup survives setsid, a double fork
# and a stripped environment) and the chain must reach a place a person
# opens a shell before anything reparents it: a process that lost its parent
# to init or to the service manager (a subreaper) was detached, and nothing
# vouches for where it came from. The places, by /proc/<pid>/comm - what
# this box's own human shells sit under: a Rex pane (the `rex` server's
# child), a herdr pane (herdr-core), ssh (sshd, sshd-session), a console
# login, tmux or screen, mosh, a desktop terminal. A Rex pane recorded as an
# agent's (a launch receipt naming its block, or its whole session) is not a
# person's. Sets _DECIDE_CHAIN_WHY when it refuses.
_decide_human_entry() {
  case "$1" in
    rex|herdr|herdr-core|sshd|sshd-session|login|"tmux: server"|tmux|screen|SCREEN|mosh-server) return 0 ;;
    gnome-terminal-*|konsole|xterm|alacritty|kitty|wezterm-gui|foot|ptyxis*|tilix) return 0 ;;
  esac
  return 1
}
_decide_human_chain() {
  local proc pid="$$" prev="" cg comm ppid n=0
  proc="$(_decide_proc)"
  if [ "$proc" = /proc ] && [ "${CEL_DECIDE_TTY:-}" = 1 ] && cel_under_suite; then return 0; fi
  while [ "$n" -lt 64 ]; do
    cg="$(_decide_cgroup "$proc" "$pid")" || { _DECIDE_CHAIN_WHY="cannot read process $pid's cgroup"; return 1; }
    case "$cg" in
      */cel-agents.slice/*|*/cel-agent-*)
        if _decide_daemon_scope "$proc" "$cg"; then
          _DECIDE_CHAIN_WHY="process $pid runs in a scope omp's shared services run in too: an agent's own process or a service's, not a person's session"
        else
          _DECIDE_CHAIN_WHY="process $pid runs in an agent's cgroup ($cg)"
        fi
        return 1 ;;
    esac
    comm="$(_decide_comm "$proc" "$pid")"
    if [ "$pid" != "$$" ] && _decide_human_entry "$comm"; then
      _decide_pane_not_agent "$proc" "$comm" "$prev"; return
    fi
    ppid="$(_decide_ppid "$proc" "$pid")" || ppid=""
    if ! [[ "$ppid" =~ ^[0-9]+$ ]] || [ "$ppid" -le 1 ]; then
      _DECIDE_CHAIN_WHY="process $pid was reparented to init before reaching a session a person opened"; return 1
    fi
    if [ "$(_decide_comm "$proc" "$ppid")" = systemd ]; then
      _DECIDE_CHAIN_WHY="process $pid was reparented to the service manager (detached) before reaching a session a person opened"; return 1
    fi
    prev="$pid"; pid="$ppid"; n=$((n + 1))
  done
  _DECIDE_CHAIN_WHY="no session a person opened within 64 parents"
  return 1
}
# omp's worker daemon stays in the scope of the agent that started it, and runs
# every agent's services there: a process in it is an agent's or a service's,
# and the refusal does not say which agent.
_decide_daemon_scope() { # <proc root> <cgroup> -> 0 when omp's worker daemon sits in it
  local dcg
  while IFS= read -r dcg; do [ "$dcg" = "$2" ] && return 0; done < <(_cel_omp_daemon_cgroups "$1")
  return 1
}
_decide_pane_not_agent() { # <proc-root> <entry comm> <pane pid>
  [ "$2" = rex ] && [ -n "$3" ] || return 0
  local blk ses f
  blk="$(_decide_environ_value "$1" "$3" REX_BLOCK)" || blk=""
  ses="$(_decide_environ_value "$1" "$3" REX_SESSION)" || ses=""
  [ -n "$blk$ses" ] || return 0
  # A block a receipt names is that agent's terminal, whatever session it is in
  # now: a window Rex moved keeps its block, and the environment keeps the old one.
  for f in "$(_rex_state)"/*.json; do
    [ -f "$f" ] || continue
    jq -e --arg b "$blk" '$b != "" and .rex_block == $b' "$f" >/dev/null 2>&1 || continue
    _DECIDE_CHAIN_WHY="the Rex pane it runs in is $(jq -r '.name // "an agent"' "$f" 2>/dev/null)'s, an agent's"
    return 1
  done
  # A session a receipt of either scope names is agent territory: a product's
  # windows are its agents', and so is the session a product record names.
  for f in "$(_rex_state)"/*.json; do
    [ -f "$f" ] || continue
    jq -e --arg s "$ses" '$s != "" and .rex_session == $s' "$f" >/dev/null 2>&1 || continue
    _DECIDE_CHAIN_WHY="the Rex pane it runs in is $(jq -r '.name // "an agent"' "$f" 2>/dev/null)'s, an agent's"
    return 1
  done
  if [ -n "$ses" ] && rex_product_session_ids | grep -qxF -- "$ses"; then
    _DECIDE_CHAIN_WHY="the Rex pane it runs in is in a product's session, an agent's"
    return 1
  fi
  return 0
}

# A UNIT'S OWN PROCESS. What systemd says of <unit>: its main pid, its
# cgroup, that it is installed (not a transient unit anyone can start under
# that name with systemd-run) and the program its ExecStart runs. systemctl
# is the system's (cel_tool_bin), never the caller's PATH. <pid> passes when
# it is that main pid, in that cgroup, and the unit runs <root>'s bin/cel. A
# process an agent starts is in the agent's cgroup and is not the main pid.
_decide_unit_props() { # <unit> -> sets _DU_*; 1 when no installed unit is running
  local sc line w
  local -a ws
  _DU_PID=0 _DU_CG="" _DU_TRANSIENT="" _DU_EXEC="" _DU_PATH="" _DU_CWD=""
  sc="$(cel_tool_bin systemctl --system)" || return 1
  while IFS= read -r line; do
    case "$line" in
      MainPID=*) _DU_PID="${line#MainPID=}" ;;
      ControlGroup=*) _DU_CG="${line#ControlGroup=}" ;;
      Transient=*) _DU_TRANSIENT="${line#Transient=}" ;;
      ExecStart=*path=*) _DU_EXEC="${line#*path=}"; _DU_EXEC="${_DU_EXEC%% ;*}" ;;
      WorkingDirectory=*) _DU_CWD="${line#WorkingDirectory=}" ;;
      Environment=*)
        read -r -a ws <<< "${line#Environment=}"
        for w in "${ws[@]}"; do case "$w" in PATH=*) _DU_PATH="${w#PATH=}" ;; esac; done ;;
    esac
  done < <(timeout 5 "$sc" --user show -p MainPID -p ControlGroup -p Transient -p ExecStart \
    -p WorkingDirectory -p Environment -- "$1" 2>/dev/null)
  [[ "$_DU_PID" =~ ^[0-9]+$ ]] && [ "$_DU_PID" -gt 1 ] && [ -n "$_DU_CG" ] && [ "$_DU_TRANSIENT" = no ]
}
_decide_unit_main() { # <unit> <pid> <root>
  _decide_unit_props "$1" || return 1
  [ "$2" = "$_DU_PID" ] && [ "$(_decide_cgroup /proc "$2")" = "$_DU_CG" ] && [ "$_DU_EXEC" -ef "$3/bin/cel" ]
}
_decide_root() { (cd "${BASH_SOURCE[0]%/*}/.." 2>/dev/null && pwd -P); }

# THE DASHBOARD'S OWN CALL. This cel's parent, past any of this checkout's
# cel that started it, is the cel-dash unit's main process: node running
# exactly this checkout's tools/dash/server.mjs (no flag before it, so no
# --require/--import/-r preload), with no NODE_OPTIONS, and the very node
# the unit's PATH runs (a mise shim resolved as mise resolves it there).
_decide_from_dashboard() {
  local root pid="$PPID" n=0
  local -a argv
  root="$(_decide_root)" || return 1
  while [ "$n" -lt 8 ]; do
    _decide_argv "$pid"
    [ "${#argv[@]}" -ge 2 ] && _decide_arg_is "$pid" "${argv[1]}" "$root/bin/cel" || break
    pid="$(_decide_ppid /proc "$pid")" || return 1
    n=$((n + 1))
  done
  _decide_dash_main "$pid" "$root"
}
_decide_dash_main() { # <pid> <root> -> 0 when <pid> is the cel-dash unit's node running <root>'s server
  local pid="$1" root="$2" node
  local -a argv
  _decide_unit_main cel-dash.service "$pid" "$root" || return 1
  _decide_argv "$pid"
  [ "${#argv[@]}" -eq 2 ] && _decide_arg_is "$pid" "${argv[1]}" "$root/tools/dash/server.mjs" || return 1
  ! _decide_environ_value /proc "$pid" NODE_OPTIONS >/dev/null || return 1
  node="$(_decide_unit_node)" && [ "/proc/$pid/exe" -ef "$node" ]
}
_decide_unit_node() { # -> the node the unit's PATH runs
  local n m
  n="$(PATH="$_DU_PATH"; hash -r; type -P node)" || return 1
  m="$(readlink -f -- "$n")" || return 1
  [ "${m##*/}" = mise ] || { printf '%s' "$n"; return 0; }
  (cd "${_DU_CWD:-/}" 2>/dev/null && PATH="$_DU_PATH" timeout 5 "$m" which node 2>/dev/null)
}

# THE BRIDGE'S OWN PASS: this cel is the cel-decide-bridge unit's main
# process (`cel decide bridge tick`, run by its timer from this checkout).
_decide_in_bridge_unit() {
  local root; root="$(_decide_root)" || return 1
  _decide_unit_main cel-decide-bridge.service "$$" "$root"
}

# A decision record as it reads now (jq, over the whole mailbox as $all): a
# re-ask is an `update` naming the record, and its fields win. The card
# fields (happened, choice, if_ignored, group_key) are the asker's current
# card: a re-ask that leaves one out has none. So are `routine` and `notice`
# (cel decide notice, whose writer refuses to touch an open question): an
# ask under a notice's title makes it a question. And `todo`, `action` and
# `link` (cel decide todo): a to-do and a question never share a title while
# open (_decide_ask_write refuses), so a re-ask keeps what it is.
# `decide_first` (cel decide ask --decide-first) is kept as `urgent` is: a
# re-ask that leaves it out does not clear it - the safe way round, since a
# decide-first card is never answered by voice.
_DECIDE_CARD_KEYS='.key == "happened" or .key == "choice" or .key == "if_ignored" or .key == "group_key" or .key == "routine" or .key == "notice" or .key == "todo" or .key == "action" or .key == "link"'
_DECIDE_LATEST_JQ='def _latest_from($u):
  if $u then del(.happened, .choice, .if_ignored, .group_key, .routine, .notice, .todo, .action, .link) + ($u | {title, options, recommended, context, blocks})
      + ($u | with_entries(select('"$_DECIDE_CARD_KEYS"')))
      + (if ($u | has("prs")) then {prs: $u.prs} else {} end) + (if $u.urgent == true then {urgent: true} else {} end)
      + (if $u.decide_first == true then {decide_first: true} else {} end) + {updated: $u.ts} else . end;
def _latest($all): .id as $i
  | _latest_from([$all[] | select(.kind == "update" and .ref == $i and has("title"))] | last);'

# What an option says under its label, everywhere it is shown (list, the
# Focus Flow card): what picking it does, then its tradeoff - the tradeoff
# alone on a record from before effects.
_DECIDE_DETAIL_JQ='def _detail: [(.effect // ""), (.tradeoff // "")] | map(select(. != "")) | join(" - ");'

# THE MAIL COMES FROM CEL (cel inbox export), never from a mailbox file: where
# it is kept is the runtime's own business. Only the kinds a decision is made
# of are asked for: a busy mailbox is mostly status mail (plane's was 6.7 MB,
# its decision lines under 1 MB), and parsing all of it made every list, answer
# and dashboard read take seconds. A torn line (a write cut short) is no record
# and is dropped, never the whole workspace's questions with it.
_DECIDE_READ_KINDS='decision,update,resolution,confirm,defer,return'

# Those records of every mailbox, each line prefixed `[ws] `, from one start of
# the runtime. Status 1 when a mailbox could not be read: it is named on
# stderr, and the others are here all the same.
_decide_all_records() { cmd_inbox export --all-workspaces --kind "$_DECIDE_READ_KINDS"; }
# On stdin such records: the workspaces they are of, and the records of <ws>.
# A name is compared as it is written, never as a pattern.
_decide_records_ws() { awk '{ w = substr($0, 2, index($0, "] ") - 2) } w != "" && !seen[w]++ { print w }'; }
_decide_records_of() { awk -v p="[$1] " 'index($0, p) == 1 { print substr($0, length(p) + 1) }'; }

# The open owner decisions of one workspace, one JSON object per line, oldest
# first, each as its latest version: none when it has no mailbox; a mailbox
# that cannot be read fails it.
decide_open_json() { # <ws>
  local recs
  recs="$(cmd_inbox export --workspace "$1" --if-exists --kind "$_DECIDE_READ_KINDS")" \
    || { [ -z "$recs" ] || printf '%s\n' "$recs" >&2; return 1; }
  [ -n "$recs" ] || return 0
  printf '%s\n' "$recs" | _decide_open_from "$1"
}

# The open decisions in the records on stdin (of the read kinds, one line each), oldest first: the records of <ws>, or of
# every workspace, each line prefixed `[ws] `, when none is named.
_decide_open_from() { # [ws]
  # DEFERRED CARDS (cel decide defer) are not in the queue: this leaves them
  # out, so every reader of the queue (the list, the dashboard, the steward's
  # stale reminder, the Focus Flow mirror) skips them as it should. A caller
  # that must see them too - to find a card by its id, to dedupe a re-ask -
  # sets _DECIDE_DEFERRED=with; =only is the deferred ones alone.
  local dm="${_DECIDE_DEFERRED:-hide}"
  # jq sits in a group that always succeeds: whether a mailbox could be read is the export's to say, and the caller's to keep
  { jq -cnR --arg ws "${1:-}" --arg now "$(date +%s)" --arg dm "$dm" "$_DECIDE_LATEST_JQ"'
    # those among one workspace'"'"'s records
    def _open($ws):
    # date -Is carries a +HH:MM offset that fromdateiso8601 will not parse
    def _epoch: ((try (.[0:19] + "Z" | fromdateiso8601) catch null) // ($now | tonumber))
      - ((try (.[19:] | capture("^(?<s>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2})")
              | (if .s == "+" then 1 else -1 end) * ((.h | tonumber) * 3600 + (.m | tonumber) * 60))
          catch 0) // 0);
    # one pass over the records: the last re-ask and the last confirm of each
    # question, and which are resolved - not a scan of them all per question
    (reduce .[] as $r ({u: {}, c: {}, done: {}, d: {}, r: {}};
      ($r.ref | tostring) as $k
      | if $r.kind == "update" and ($r | has("title")) then .u[$k] = $r
        elif $r.kind == "confirm" then .c[$k] = $r
        elif $r.kind == "resolution" then .done[$k] = true
        # the last defer or return of a card says whether it is deferred now;
        # the last return is kept: when it came back
        elif $r.kind == "defer" then .d[$k] = $r
        elif $r.kind == "return" then (.d[$k] = $r | .r[$k] = $r)
        else . end)) as $ix
    | [ .[] | select(.kind == "decision" and .to == "owner" and has("title"))
        | (.id | tostring) as $i
        | select($ix.done[$i] | not)
        | _latest_from($ix.u[$i])
        # the latest confirm (still needs the owner), counted only
        # when it is newer than the last change to the question
        | $ix.c[$i] as $c
        | (if $c and (($c.ts | _epoch) >= ((.updated // .ts) | _epoch))
           then {confirmed: $c.ts, confirmed_secs: (($now | tonumber) - ($c.ts | _epoch))} else {} end) as $cf
        | . + $cf
        # DEFERRED: put off by the owner until a time or an event. RETURNED: it
        # came back; it is then new to the owner, so its age (and idleness)
        # run from the return, and asked_secs keeps the time since it was
        # first asked. ts is always when it was first asked.
        | $ix.d[$i] as $dd | $ix.r[$i] as $rt
        | ((if $dd != null and $dd.kind == "defer"
           then {deferred: true, deferred_at: $dd.ts, deferred_by: $dd.by, deferred_kind: $dd.until_kind,
                 deferred_until: $dd.until, deferred_back: $dd.back, deferred_until_epoch: ($dd.until_epoch // null),
                 deferred_why: ($dd.why // ""), deferred_id: $dd.id}
           else {} end)
          + (if $rt != null then {returned: $rt.ts, returned_reason: ($rt.reason // "")} else {} end)) as $df
        | . + $df
        | . + {workspace: $ws, urgent: (.urgent == true),
               age_secs: (($now | tonumber) - ((.returned // .ts) | _epoch)),
               asked_secs: (($now | tonumber) - (.ts | _epoch)),
               # since the asker last touched it: a re-ask is not stale
               idle_secs: (($now | tonumber) - ([(.updated // .ts), (.returned // empty)] | map(_epoch) | max))} ]
    | map(select($dm == "with" or ($dm == "only" and .deferred == true) or ($dm != "only" and .deferred != true)));
    if $ws != "" then [inputs | fromjson? | objects] | _open($ws)
    else [inputs | index("] ") as $i | select($i != null) | {w: .[1:$i], r: (.[$i + 2:] | fromjson? | objects)}]
      | [group_by(.w)[] | .[0].w as $w | map(.r) | _open($w)[]] end
    | sort_by(.returned // .ts) | .[]' 2>/dev/null || true; }
}

# Every registered workspace, plus any that holds a mailbox but has not
# reached the registry yet: a question filed there must not be invisible.
_decide_all_ws() {
  local names f; names="$(cmd_inbox workspaces)" || { [ -z "$names" ] || printf '%s\n' "$names" >&2; return 1; }
  { registry_names 2>/dev/null || true; while IFS= read -r f; do
      case "$f" in *.*) continue ;; esac   # x.archive is not a mailbox
      printf '%s\n' "$f"
    done <<< "$names"; } | awk 'NF && !seen[$0]++'
}

# Every workspace's open decisions, oldest first. Status 1 when a mailbox could
# not be read (_decide_all_records names it): the decisions of the others are
# printed first, so a caller that can use a part has it, and none takes it for
# the whole.
decide_all_json() { ( set -o pipefail; _decide_all_records | _decide_open_from ); }

# CHECK-THEN-APPEND UNDER ONE LOCK. Deduping a re-ask and refusing to answer
# a closed question both read the mailbox and then write it; two processes
# (two orchestrators, a double-click, two dashboard tabs) could each read
# "open" before either wrote. One flock per mailbox, held across both steps -
# a separate file from the mailbox's own lock, which the append inside takes
# (`cel inbox append`), so the two do not deadlock.
_decide_locked() { # <ws> <cmd...>
  local dir lock; dir="$(cmd_inbox path --dir)" || return 1
  lock="$dir/$1.decide.lock"; shift
  mkdir -p "$dir"
  if have flock; then ( flock 8; "$@" ) 8>>"$lock"; else "$@"; fi
}

# A record decide forms itself (a question, its update, an answer, a
# withdrawal, a confirmation), filed in <ws>'s mailbox exactly as given by
# the inbox (`cel inbox append`), under the mailbox lock. Lines that must
# land together - a question and the resolution of the one it supersedes -
# are one call, newline-separated, and one write.
_decide_append() { # <ws> <record lines>
  printf '%s\n' "$2" | cmd_inbox append --workspace "$1"
}

# Where a question is filed: --workspace, else the workspace this cwd names.
# Sets _DECIDE_WS, or dies naming <verb>: standing here names none, or the
# box does not know it (registered, or already holding mail) - a typo must
# not create a fresh mailbox no list would ever read.
_decide_where() { # <verb> <--workspace value, or "">
  local where known
  where="$(cmd_inbox path --json ${2:+--workspace "$2"} 2>/dev/null)"
  [ -n "$where" ] || die "cel decide $1: the mailbox cannot be reached (cel inbox path failed)"
  IFS=$'\t' read -r _DECIDE_WS known < <(jq -r '[.workspace // "", (.known | tostring)] | @tsv' <<<"$where")
  [ -n "$_DECIDE_WS" ] || die "cel decide $1: standing here names no workspace - pass --workspace"
  [ "$known" = true ] || die "cel decide $1: no workspace named '$_DECIDE_WS' is registered here (cel ws list)"
}

# THE DECIDE BRIDGE'S FOLDER (lib/decide_bridge.sh): its Focus Flow token, its
# cursor and its state. Host-only - the guard keeps agents out of it
# (lib/guard.sh), best-effort: an agent runs as the same user.
_decide_bridge_dir() { printf '%s/cel/decide-bridge' "${XDG_DATA_HOME:-$HOME/.local/share}"; }

cmd_decide() {
  local sub="${1:-help}"; shift 2>/dev/null || true
  case "$sub" in
    ask)     _decide_ask "$@" ;;
    notice)  _decide_notice "$@" ;;
    todo)    _decide_todo "$@" ;;
    list)    _decide_list "$@" ;;
    answer)  _decide_answer "$@" ;;
    defer)   _decide_defer "$@" ;;
    return)  _decide_return "$@" ;;
    return-due) _decide_return_due "$@" ;;
    drop)    _decide_drop "$@" ;;
    withdraw) _decide_withdraw "$@" ;;
    confirm) _decide_confirm "$@" ;;
    migrate) _decide_migrate "$@" ;;
    bridge)
      # shellcheck source=lib/decide_bridge.sh
      . "${BASH_SOURCE[0]%/*}/decide_bridge.sh"
      cmd_decide_bridge "$@" ;;
    help|--help|-h) _decide_usage ;;
    *) c_err "cel decide: unknown subcommand '$sub'"; _decide_usage; return 2 ;;
  esac
}

_decide_usage() {
  cat <<'EOS'
cel decide - the owner's one queue of decisions, across every workspace

  cel decide ask --title <one line> [--option <label>::<tradeoff>]... [--recommend <n>]
                 --context <what/why, options, recommendation, if unanswered> [--blocks <what waits on it>] [--urgent] [--decide-first] [--workspace w]
                 [--happened <text>] [--choice <one line>] [--effect <n>::<text>]... [--if-ignored <text>] [--group-key <key>]
                 [--supersedes <id>] [--pr <repo>#<num>]... [--topic product|qa|design|release|merge|owner]
      file a question for the owner; prints its id. The asker is who you are
      (cel inbox whoami), never a flag. Re-asking the same title updates the
      open record instead of adding a second one. --urgent is for live risk,
      money, or work that is blocked now: the dashboard sorts it first.
      --decide-first marks a question the owner must decide himself before
      any work starts - backups and restores, secrets, keys and network
      rules, a new kind of personal data, terms, consent or legal wording:
      it is never answered by voice (Talk), only on the dashboard, in Focus
      Flow or from his shell. A re-ask keeps it, as it keeps --urgent.
      --supersedes closes your own older question <id> as replaced by this
      one, in the same write. --context is required: at least 120 characters
      of plain prose (URLs do not count) saying what happened and why it needs
      the owner now, what each option does in practice, what you recommend
      and why, and what happens if nobody answers. --pr links a PR the
      question blocks (repeatable; <repo> is a declared name or owner/name):
      while it is open the steward sends no nudge of any kind about that PR
      (approved, red, changes, ...); once it is closed they resume. --topic (default owner) routes it,
      when the workspace declares people:, to whoever holds that role for
      your product (product-lead, qa, design, release, approver, owner), else
      to its owners; only they, or an owner, may answer it.
      THE CARD the owner decides from: --happened (what happened), --choice
      (the question, one line), --effect <n>::<text> (what picking option <n>
      does in practice - time, cost, what breaks or waits; one per option,
      numbered as the --option flags are), --if-ignored (what happens if
      nobody answers) and --group-key (a key similar asks share, so they can
      be shown as one). Optional for now - ask names the ones a card lacks -
      and a later release requires them. A re-ask is the current card: a
      field it leaves out is gone.
  cel decide todo --title <the task, one line> --happened <what happened, in plain English> [--action <the suggested action>]
                  [--link <https url>] [--pr <repo>#<num>]... [--urgent] [--topic <t>] [--group-key <key>] [--workspace w]
      file an OWNER TO-DO: something only the owner can do, with no choice
      to make - top up a credit, add a key, sign an account. Not a question
      (a real choice: ask) and not a routine notice (nothing to do: notice).
      You mark it a to-do; nothing infers one. --title is the task in his
      words ("Add the production payments key"), --happened says what
      happened and why only he can do it (at least 40 characters of prose;
      a URL does not count), --action the suggested action (a Focus Flow
      task is named after it). Keep the action to one line of at most 160
      characters: a longer one goes whole into the card's text, under "What
      to do", and one over 1900 is refused. It reaches Focus Flow as an
      action card and
      the dashboard as a to-do. He answers it task (made it a task of his),
      not_for_me (with his reason) or done, and you hear `TO-DO "<title>":
      ...`. The asker is who you are, never a flag; the same title while it
      is open updates it, and a question or notice open under that title
      refuses it (withdraw that first). --pr, --urgent, --topic and
      --group-key are as for ask.
  cel decide notice <landed|rebased|restart|session|spend|talk|choice|disk|loop> --title <one line> [--happened <text>] [--group-key <key>] [--workspace w]
      tell the owner something he need not decide - a ROUTINE NOTICE, one
      of those kinds. Use choice for a decision already made within your
      authority, never for something needing the owner's approval. It
      is a card with no options, kept apart from the questions (the
      dashboard hides it behind its routine toggle) and never counted as
      needing him, nor mirrored into Focus Flow; he closes it with drop
      ("already done", "no longer needed"). The sender is who you are, never
      a flag. The same title while it is open updates that notice; under the
      title of your open QUESTION it is refused - withdraw the question first.
  cel decide list [--json] [--deferred] [--workspace w] [--asker <alias>] [--mine | --for <id>] [--topic <t>]
      every open owner decision in every workspace, oldest first, deferred
      cards left out (--deferred lists those instead, soonest back first,
      each with when it returns). A card that came back is new to the queue:
      it sorts and ages from its return ("5m (back; first asked 69d ago)"),
      and --json gives age_secs (since it came back), asked_secs (since it
      was first asked), ts (when it was first asked) and returned. --workspace
      and --asker narrow it (an agent's own questions: --asker <product>-orch).
      --mine (this login's person, me: in workspace.local.yaml) and --for <id>
      keep the ones routed to that person, plus the unrouted ones; --topic
      keeps one topic (an unrouted question is topic owner). One asker's
      asks in one workspace sharing a --group-key (questions apart from
      notices) are one entry: a line with their count,
      each ask under it, then the newest one's card; --json gives each
      group: {key, count, ids} and keeps them together. A notice reads
      NOTICE (<kind>), a to-do TO-DO; to-dos group apart from both.
  cel decide answer <id> <option-number|"free text"|--text <text>|--option <n> [--label <text> [--if-recommended <n>]]> [--by who]
  cel decide answer <id>... --recommended [--by who]
      "go with the recommendation": answers with the option the asker
      recommended. A card with no recommendation (and a to-do) is refused,
      saying so, and nothing is recorded. With several ids, each card is
      answered on its own and reported on its own line; one refusal does not
      stop the others, and the exit status is 1 if any failed.
  cel decide answer <to-do id> task [--name <task>]|not_for_me --reason <why> [--text <more>]|done [--by who]
      digits pick that option when it exists, else they are the answer; resolve it and mail `ANSWER to "<title>": ...` to the asker's inbox.
      --voice <talk-id> goes with --option <n> --label <text>: the owner's
      answer by voice, which only the dashboard's own Talk records (its unit's
      server, after he heard the card and the option read back and said
      yes); a decide-first question or a to-do is refused.
      --label is the label shown beside option <n>: when a re-ask has moved
      the options since, the answer is refused and the question stays open.
      --if-recommended <n> goes with --option <n> --label: the answer is
      refused when the question no longer recommends option <n>, as the
      dashboard's "go with the recommendation" sends it. A re-ask can move the
      recommendation and leave the options, and so the label, as they were.
      A to-do is answered task (made a task of it, named --name, else its
      action or title), not_for_me (--reason, and --text if there is more)
      or done, and its asker gets `TO-DO "<title>": ...`.
      A person answers, never an agent - and a to-do not even core: it is
      the owner's own doing. With me: set the answer is recorded
      as me (--by may only repeat it); a routed question is answered by its
      people, or by an owner, recorded as "<id> (owner)".
      From a shell it needs a terminal on stdin and a session a person opened
      (a Rex or herdr pane, ssh, tmux, a terminal) with no agent between; a
      process that carries an agent's identity (CEL_PRODUCT, CEL_INBOX_ME,
      CEL_TEAM*) is refused. The dashboard answers through its own unit.
      The resolution records how it was given: via shell, dashboard, voice
      (with its talk), focus_flow or core. There is no command-line way to
      record an answer as given in Focus Flow: --via and --answer-id are refused.
  cel decide drop <id>... --why <text> [--by who]
      resolve a question that no longer matters; the asker is told why. Who
      may drop it is who may answer it. Several ids: each on its own line,
      one refusal does not stop the others, exit 1 if any failed.
  cel decide return <id>... [--why <text>] [--by who]
      bring a deferred card back to the queue now, as the steward's tick
      would at its time; its asker is told who brought it back. Who may is
      who may defer; a card already in the queue is refused.
  cel decide defer <id>... --until <when> [--why <text>] [--by who]
      put a card off. <when> is later (3 hours), tomorrow (09:00 next day,
      the box's own time), next-week (Monday 09:00), an ISO time
      (2026-12-20T14:00, or a day alone: 09:00 that day), or an event:
      landed:<repo>#<n>, back when that PR lands. The repo must be declared
      in the card's workspace and the forge must answer for the PR now (a PR
      already landed or closed is refused): a condition the steward cannot
      check is refused here, never accepted and then ignored. The card
      leaves the queue (cel decide list leaves it out; --deferred lists it);
      its asker is told when it comes back; the steward's tick returns it
      (cel decide return-due) - a PR closed without landing brings it back
      too, saying so. Answering, dropping or withdrawing a deferred card
      still works; the asker's same-title re-ask updates it and it stays
      deferred. Who may defer is who may answer: an agent never does. Several
      ids: each on its own line, exit 1 if any failed.
  cel decide return-due [--workspace w]
      one pass of the steward: each deferred card whose time has come, or
      whose PR has landed (or closed), goes back to the queue as new, and its
      asker is told. Writes nothing when nothing is due.
  cel decide withdraw <id> --why <text>
      the ASKER closes its own question (settled in chat, moot after a merge).
      Who you are is derived (cel inbox whoami); nobody else may withdraw it.
  cel decide confirm <id>... [--why <text>]
      the asker (or an orchestrator) says the question still needs the owner;
      the steward's stale reminder skips it for 7 days unless it changes
      or passes 14 days since the last ask or return. Then re-ask it with
      current facts under the same title, or withdraw it.
  cel decide migrate [--apply]
      resolve open steward REMINDER items (never real decisions). A dry run
      unless --apply is given.
  cel decide bridge tick
      one pass of the Focus Flow bridge: the open owner decisions mirrored
      into the owner's Focus Flow Inbox, his answers recorded back. Run by
      the cel-decide-bridge timer; a no-op until the owner writes the Focus
      Flow URL and token into ~/.local/share/cel/decide-bridge/ (url, token).
EOS
}

# Nothing but white space: what a text read from a file still being written
# comes to. A pattern, not =~, so BASH_REMATCH stays the caller's.
_decide_blank() { [[ "$1" != *[![:space:]]* ]]; }

_decide_ask() {
  local title="" recommend="" context="" blocks="" ws="" opts="[]" o label trade urgent=false first=false supersedes="" prs="[]" topic=owner
  local happened="" choice="" ifign="" gkey="" effects="[]"
  while [ $# -gt 0 ]; do
    case "$1" in
      --title) title="$2"; shift 2 ;;
      --option)
        o="$2"; label="${o%%::*}"; trade=""
        ! _decide_blank "$label" || die "cel decide ask: --option needs a label (<label>::<tradeoff>), got '$o' - nothing was sent"
        [ "$label" != "$o" ] && trade="${o#*::}"
        opts="$(jq -c --arg l "$label" --arg t "$trade" '. + [{label: $l, tradeoff: $t}]' <<< "$opts")"
        shift 2 ;;
      --recommend) recommend="$2"; shift 2 ;;
      --context) context="$2"; shift 2 ;;
      --blocks) blocks="$2"; shift 2 ;;
      --urgent) urgent=true; shift ;;
      --decide-first) first=true; shift ;;
      --workspace) ws="$2"; shift 2 ;;
      --supersedes) supersedes="$2"; shift 2 ;;
      --topic) topic="${2:-}"; shift 2 ;;
      --happened) happened="${2:-}"; shift 2 ;;
      --choice) choice="${2:-}"; shift 2 ;;
      --if-ignored) ifign="${2:-}"; shift 2 ;;
      --group-key) gkey="${2:-}"; shift 2 ;;
      # numbered, not a third part of --option: a tradeoff may hold "::"
      --effect)
        [[ "${2:-}" =~ ^([0-9]+)::(.+)$ ]] || die "cel decide ask: --effect takes <option-number>::<what picking it does>, got '${2:-}'"
        effects="$(jq -c --arg n "${BASH_REMATCH[1]}" --arg t "${BASH_REMATCH[2]}" '. + [[($n | tonumber), $t]]' <<< "$effects")"
        shift 2 ;;
      --pr)
        [[ "${2:-}" =~ ^[^#[:space:]]+#[0-9]+$ ]] || die "cel decide ask: --pr takes <repo>#<num>, got '${2:-}'"
        prs="$(jq -c --arg r "$2" '. + [{ref: $r}]' <<< "$prs")"; shift 2 ;;
      *) die "cel decide ask: unknown argument '$1'" ;;
    esac
  done
  ! _decide_blank "$title" || die "cel decide ask: --title is required and cannot be blank - nothing was sent"
  _decide_topic_role "$topic" >/dev/null || die "cel decide ask: --topic must be one of $_DECIDE_TOPICS (got '$topic')"
  # THE OWNER DECIDES FROM THE CARD, so a question without real prose is
  # refused: a URL may ride along, but it does not count toward the minimum.
  local prose
  prose="$(printf '%s' "$context" | sed -E 's#[a-z]+://[^[:space:]]+##g' | tr -s '[:space:]' ' ' | sed -E 's/^ //; s/ $//')"
  if [ "${#prose}" -lt 120 ]; then
    die "cel decide ask: --context needs real substance (at least 120 characters of prose; a bare URL does not count). Say, in plain English: what happened and why it needs the owner now; what each option does in practice (cost, risk, what breaks or waits); what you recommend and why; what happens if nobody answers. A URL may be added on top. Nothing was sent."
  fi
  if [ -n "$recommend" ]; then
    case "$recommend" in *[!0-9]*) die "cel decide ask: --recommend takes an option number" ;; esac
    [ "$recommend" -ge 1 ] && [ "$recommend" -le "$(jq length <<< "$opts")" ] \
      || die "cel decide ask: --recommend $recommend names no option"
  fi
  case "$choice" in *$'\n'*) die "cel decide ask: --choice is one line - the question itself; put the rest in --happened" ;; esac
  case "$gkey" in *$'\n'*) die "cel decide ask: --group-key is one line" ;; esac
  if [ "$effects" != "[]" ]; then
    local n bad; n="$(jq length <<< "$opts")"
    bad="$(jq -r --argjson k "$n" 'map(.[0]) | map(select(. < 1 or . > $k)) | first // empty' <<< "$effects")"
    [ -z "$bad" ] || die "cel decide ask: --effect $bad names no option (this question has $n)"
    bad="$(jq -r 'map(.[0]) | group_by(.) | map(select(length > 1) | .[0]) | first // empty' <<< "$effects")"
    [ -z "$bad" ] || die "cel decide ask: --effect $bad is given twice - one effect per option"
    opts="$(jq -c --argjson e "$effects" 'reduce $e[] as $x (.; .[$x[0] - 1].effect = $x[1])' <<< "$opts")"
  fi
  # OPTIONAL IN THIS RELEASE, so an older caller still files; ask names what
  # its card lacks, so agents learn the shape before it is required.
  local -a missing=()
  [ -n "$happened" ] || missing+=(--happened)
  [ -n "$choice" ] || missing+=(--choice)
  [ -n "$ifign" ] || missing+=(--if-ignored)
  local noeff; noeff="$(jq -r '[to_entries[] | select((.value.effect // "") == "") | .key + 1 | tostring] | join(", ")' <<< "$opts")"
  case "$noeff" in "") ;; *,*) missing+=("--effect (options $noeff)") ;; *) missing+=("--effect (option $noeff)") ;; esac
  local wsname
  _decide_where ask "$ws"; wsname="$_DECIDE_WS"
  local asker; asker="$(cmd_inbox whoami)"
  prs="$(_decide_pr_urls "$wsname" "$prs")"
  # the route is fixed now, at ask time: a later change to people: does not
  # move a question already asked
  local fields route; route="$(_decide_route "$wsname" "$asker" "$topic")"
  fields="$(jq -nc --arg title "$title" --argjson options "$opts" --arg rec "$recommend" \
    --arg context "$context" --arg blocks "$blocks" --arg asker "$asker" --argjson urgent "$urgent" --argjson first "$first" \
    --arg sup "$supersedes" --argjson prs "$prs" --arg topic "$topic" --arg route "$route" \
    --arg happened "$happened" --arg choice "$choice" --arg ifign "$ifign" --arg gkey "$gkey" \
    '{title: $title, options: $options, recommended: (if $rec == "" then null else ($rec | tonumber) end),
      context: $context, blocks: $blocks, asker: $asker, message: $title}
     # urgent only when asked: a re-ask that omits it must not clear it
     + (if $urgent then {urgent: true} else {} end)
     # and decide-first the same way (_DECIDE_LATEST_JQ)
     + (if $first then {decide_first: true} else {} end)
     + (if $sup != "" then {supersedes: $sup} else {} end)
     # always present, even empty: a re-ask is the current word from the asker on
     # which PRs wait, so one that drops --pr must unlink them
     + {prs: $prs}
     + {topic: $topic} + (if $route != "" then {route: ($route | fromjson)} else {} end)
     # the card fields only when given: a record without them is an older one
     + ({happened: $happened, choice: $choice, if_ignored: $ifign, group_key: $gkey} | with_entries(select(.value != "")))')"
  _decide_locked "$wsname" _decide_ask_write "$wsname" "$asker" "$title" "$fields" "$supersedes" || return
  if [ "${#missing[@]}" -gt 0 ]; then
    local m; printf -v m '%s, ' "${missing[@]}"
    c_warn "cel decide ask: this card is missing ${m%, } - the owner decides from these, and a later release requires them (cel decide help)" >&2
  fi
}

_decide_ask_write() { # <ws> <asker> <title> <fields-json> [supersedes-id]
  local wsname="$1" asker="$2" title="$3" fields="$4" sup="${5:-}" open
  # What is open decides whether this is a new card or an old one's next
  # version: a mailbox that cannot be read is not one with nothing open.
  open="$(_DECIDE_DEFERRED=with decide_open_json "$wsname")" \
    || { c_err "cel decide: the open cards of $wsname cannot be read, so nothing was filed - it could be a second copy of one" >&2; return 1; }
  # SUPERSEDING IS CHECKED BEFORE ANYTHING IS WRITTEN, under the same lock: a
  # refused --supersedes must not leave the new question filed beside the old.
  # Only the asker's own open question in this mailbox can be replaced.
  if [ -n "$sup" ]; then
    jq -e --arg id "$sup" --arg a "$asker" 'select(.id == $id and .asker == $a)' <<< "$open" >/dev/null 2>&1 \
      || { c_err "cel decide ask: --supersedes $sup names no open question of yours in $wsname" >&2; return 1; }
  fi
  # ONE RECORD PER QUESTION: same asker, same title, still open. A to-do and
  # a question (or notice) are different things to the owner and to Focus
  # Flow, so one never turns into the other under a shared title.
  local ref="" was="" now noun=decision
  now="$(jq -r 'if .todo == true then "a to-do" else "a question" end' <<< "$fields")"
  [ "$now" = "a question" ] || noun=to-do
  read -r ref was < <(jq -r --arg a "$asker" --arg t "$title" \
    'select(.asker == $a and .title == $t)
     | "\(.id) \(if .todo == true then "to-do" elif .routine == true then "notice" else "question" end)"' <<< "$open" | sed -n 1p) || true
  case "$now:$was" in
    "a to-do:question"|"a to-do:notice"|"a question:to-do")
      c_err "cel decide $([ "$noun" = to-do ] && printf todo || printf ask): '$title' is open as a $was ($ref) - withdraw it first (cel decide withdraw $ref --why <text>); $now never replaces it" >&2
      return 1 ;;
  esac
  local id; id="$(date +%s%N)"
  # A same-title re-ask updates in place and files no new question, so there
  # is nothing to supersede WITH: refuse rather than leave the old one open.
  if [ -n "$ref" ] && [ -n "$sup" ]; then
    c_err "cel decide ask: '$title' is already open as $ref - a re-ask updates it in place and cannot supersede $sup; withdraw $sup instead" >&2
    return 1
  fi
  if [ -n "$ref" ]; then
    _decide_append "$wsname" "$(jq -c --arg id "$id" --arg ts "$(date -Is)" --arg ref "$ref" --arg from "$asker" \
      '. + {id: $id, ts: $ts, to: "owner", from: $from, kind: "update", ref: $ref}' <<< "$fields")"
    c_ok "updated open $noun $ref in $wsname" >&2
    printf '%s\n' "$ref"; return 0
  fi
  local rec
  rec="$(jq -c --arg id "$id" --arg ts "$(date -Is)" --arg from "$asker" --arg cwd "$PWD" \
    '. + {id: $id, ts: $ts, to: "owner", from: $from, kind: "decision", fp: ("decide:" + .title), cwd: $cwd}' <<< "$fields")"
  if [ -n "$sup" ]; then
    # ONE WRITE: the new question and the old one's resolution land together,
    # so no reader ever sees both open or neither.
    rec="$rec"$'\n'"$(jq -nc --arg id "$(date +%s%N)" --arg ts "$(date -Is)" --arg ref "$sup" \
      --arg by "$asker" --arg new "$id" \
      '{id: $id, ts: $ts, kind: "resolution", ref: $ref, by: $by, to: "owner",
        superseded_by: $new, message: ("superseded by " + $new)}')"
  fi
  _decide_append "$wsname" "$rec"
  c_ok "filed $([ "$noun" = to-do ] && printf 'a to-do' || printf decision) for the owner in $wsname$([ -n "$sup" ] && printf ' (supersedes %s)' "$sup")" >&2
  printf '%s\n' "$id"
}

# AN OPEN QUESTION REWRITTEN BY ITS ASKER UNDER ITS ID, title included (a
# re-ask finds its question by the title, so it cannot change one): the same
# update record a same-title re-ask appends. 1, writing nothing, when the id
# names no open question of this asker. Run under _decide_locked.
_decide_update_write() { # <ws> <asker> <id> <fields-json>
  _DECIDE_DEFERRED=with decide_open_json "$1" | jq -e --arg id "$3" --arg a "$2" 'select(.id == $id and .asker == $a)' >/dev/null 2>&1 || return 1
  _decide_append "$1" "$(jq -c --arg id "$(date +%s%N)" --arg ts "$(date -Is)" --arg ref "$3" --arg from "$2" \
    '. + {id: $id, ts: $ts, to: "owner", from: $from, kind: "update", ref: $ref}' <<< "$4")"
}

# Each --pr gets the PR's URL when the workspace knows the repo, so the
# dashboard card (and the Focus Flow card) can link straight to it. The
# workspace helpers are loaded here, not at the top, because `cel decide`
# otherwise runs without them.
_decide_pr_urls() { # <ws> <prs json [{ref}]> -> the same, each with its url when known
  local prs="$2"
  if [ "$prs" != "[]" ]; then
    # shellcheck source=lib/registry.sh
    . "${BASH_SOURCE[0]%/*}/registry.sh"
    # shellcheck source=lib/workspace.sh
    . "${BASH_SOURCE[0]%/*}/workspace.sh"
    local wsd; wsd="$(registry_path "$1" 2>/dev/null || true)"
    if [ -n "$wsd" ] && [ -f "$wsd/workspace.yaml" ]; then
      local r slug out="[]"
      while IFS= read -r r; do
        slug="$(ws_repo_get "$wsd" "${r%%#*}" url 2>/dev/null \
          | sed -E 's#^git@[^:]+:##; s#^(https?|ssh)://[^/]+/##; s#\.git$##; s#/$##' || true)"
        out="$(jq -c --arg r "$r" --arg s "$slug" '. + [{ref: $r} + (if $s != "" then
          {url: ("https://github.com/" + $s + "/pull/" + ($r | split("#") | last))} else {} end)]' <<< "$out")"
      done < <(jq -r '.[].ref' <<< "$prs")
      prs="$out"
    fi
  fi
  printf '%s' "$prs"
}

# AN OWNER TO-DO (`cel decide todo`): something only the owner can do, with
# no choice to make - top up a credit, add a key, sign an account. The asker
# marks it; nothing infers one from a question's shape. It is a decision
# record (`kind: decision`, to owner, so every reader of the queue finds it)
# with `todo: true` and no options; its context is what happened. It reaches
# Focus Flow as an `action` card (lib/decide_bridge.sh) and is answered
# task, not_for_me or done (_decide_answer_todo) - by a person, never an
# agent, core included.
_DECIDE_TODO_MIN=40
# The longest action filed. Focus Flow's card holds 2000 characters of text,
# and an action is steps to follow: never cut, so one that cannot fit whole is
# refused here, to the one who can shorten it.
_DECIDE_ACTION_MAX=1900
_decide_todo() {
  local title="" happened="" action="" link="" ws="" urgent=false prs="[]" topic=owner gkey=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --urgent) urgent=true; shift; continue ;;
      --title|--happened|--action|--link|--pr|--topic|--group-key|--workspace)
        [ $# -ge 2 ] || die "cel decide todo: $1 takes a value" ;;
      *) die "cel decide todo: unknown argument '$1' (the asker is who you are, never a flag)" ;;
    esac
    case "$1" in
      --title) title="$2" ;;
      --happened) happened="$2" ;;
      --action) action="$2" ;;
      --link) link="$2" ;;
      --topic) topic="$2" ;;
      --group-key) gkey="$2" ;;
      --workspace) ws="$2" ;;
      --pr)
        [[ "$2" =~ ^[^#[:space:]]+#[0-9]+$ ]] || die "cel decide todo: --pr takes <repo>#<num>, got '$2'"
        prs="$(jq -c --arg r "$2" '. + [{ref: $r}]' <<< "$prs")" ;;
    esac
    shift 2
  done
  ! _decide_blank "$title" || die "cel decide todo: --title is required and cannot be blank - the task, in the owner's words. Nothing was sent."
  case "$title$action$gkey" in *$'\n'*) die "cel decide todo: --title, --action and --group-key are one line each" ;; esac
  if [ "${#action}" -gt $((_DECIDE_ACTION_MAX / 2)) ]; then
    # counted as Focus Flow counts, whatever this shell's locale: an emoji is
    # two there, and one here
    local n; n="$(jq -rn --arg a "$action" '[$a | explode[] | if . > 65535 then 2 else 1 end] | add')"
    [ "$n" -le "$_DECIDE_ACTION_MAX" ] \
      || die "cel decide todo: --action is $n characters, and Focus Flow has room for $_DECIDE_ACTION_MAX - shorten it. Nothing was sent."
  fi
  # THE OWNER ACTS ON WHAT HAPPENED, so a to-do without it in plain words is
  # refused: a URL may ride along, but it does not count toward the minimum.
  local prose
  prose="$(printf '%s' "$happened" | sed -E 's#[a-z]+://[^[:space:]]+##g' | tr -s '[:space:]' ' ' | sed -E 's/^ //; s/ $//')"
  [ "${#prose}" -ge "$_DECIDE_TODO_MIN" ] \
    || die "cel decide todo: --happened needs plain English (at least $_DECIDE_TODO_MIN characters of prose; a bare URL does not count): what happened, and why only the owner can do this. A URL may be added on top. Nothing was sent."
  [ -z "$link" ] || [[ "$link" =~ ^https://[^[:space:]]+$ ]] || die "cel decide todo: --link takes one https:// URL, got '$link'"
  _decide_topic_role "$topic" >/dev/null || die "cel decide todo: --topic must be one of $_DECIDE_TOPICS (got '$topic')"
  local wsname
  _decide_where todo "$ws"; wsname="$_DECIDE_WS"
  local asker; asker="$(cmd_inbox whoami)"
  prs="$(_decide_pr_urls "$wsname" "$prs")"
  local fields route; route="$(_decide_route "$wsname" "$asker" "$topic")"
  fields="$(jq -nc --arg title "$title" --arg happened "$happened" --arg action "$action" --arg link "$link" \
    --arg asker "$asker" --argjson urgent "$urgent" --argjson prs "$prs" --arg topic "$topic" \
    --arg route "$route" --arg gkey "$gkey" \
    '{title: $title, options: [], recommended: null, context: $happened, blocks: "", asker: $asker, message: $title}
     + (if $urgent then {urgent: true} else {} end)
     + {prs: $prs}
     + {topic: $topic} + (if $route != "" then {route: ($route | fromjson)} else {} end)
     + {todo: true, happened: $happened}
     + ({action: $action, link: $link, group_key: $gkey} | with_entries(select(.value != "")))')"
  _decide_locked "$wsname" _decide_ask_write "$wsname" "$asker" "$title" "$fields" ""
}

# A ROUTINE NOTICE (`cel decide notice`): filed by `cel inbox notice`, the
# one writer of notices, so the steward and cel sandbox (Rust, with no bash
# behind them) file the same record. The sender is who you are, as for ask.
_decide_notice() {
  local a
  for a in "$@"; do
    case "$a" in --from|--from=*) die "cel decide notice: the sender is who you are (cel inbox whoami), never a flag" ;; esac
  done
  [ $# -ge 1 ] && [ "${1#-}" = "$1" ] || die "usage: cel decide notice <kind> --title <one line> [--happened <text>] [--group-key <key>] [--workspace w]"
  cmd_inbox notice "$@"
}

# ASKS SHARING A KEY ARE ONE ENTRY (cel decide ask --group-key) - one
# asker's, in one workspace, all questions, all routine notices or all
# to-dos: a key is no hiding place, so another asker's ask under it, or a
# question under a notice's or a to-do's key, stays an entry of its own.
# Every keyed record of the list as
# narrowed carries `group: {key, count, ids}` (ids oldest first), and the
# group sits together at its oldest ask's place. A record with no key keeps
# its place and gets no `group`.
_DECIDE_GROUP_JQ='def _gkey: [.workspace, .asker, (.routine == true), (.todo == true), .group_key] | tojson;
  def _grouped: to_entries | map(.value + {_i: .key})
  | ([.[] | select((.group_key // "") != "")] | group_by(_gkey)
      | map({key: (.[0] | _gkey), value: {at: (map(._i) | min), ids: map(.id)}})
      | from_entries) as $g
  | map(if (.group_key // "") != "" then $g[_gkey] as $x
        | . + {group: {key: .group_key, count: ($x.ids | length), ids: $x.ids}, _o: [$x.at, ._i]}
      else . + {_o: [._i, ._i]} end)
  | sort_by(._o) | map(del(._i, ._o));'

# The list as text: one entry per record, or per group - a line with the
# group's count, each ask under it, then the newest ask's card.
_DECIDE_TEXT_JQ='def _age: if . >= 86400 then "\(. / 86400 | floor)d" elif . >= 3600 then "\(. / 3600 | floor)h" else "\(. / 60 | floor)m" end;
  def _agetxt: (.age_secs | _age) + (if .returned then " (back; first asked \(.asked_secs | _age) ago)" else "" end);
  def _tags: (if .deferred == true then "DEFERRED " else "" end) + (if .urgent then "URGENT " else "" end) + (if .decide_first == true then "DECIDE FIRST " else "" end)
    + (if .routine == true then "NOTICE (\(.notice // "routine")) " else "" end)
    + (if .todo == true then "TO-DO " else "" end);
  def _body($grouped):
    (if .deferred == true then "    deferred until \(.deferred_back)\(if (.deferred_why // "") != "" then " - " + .deferred_why else "" end)" else empty end),
    (if .returned and (.returned_reason // "") != "" then "    came back: \(.returned_reason)" else empty end),
    (if ((.route.people // []) | length) > 0 then
      "    routed to \(.route.role)\(if (.route.product // "") != "" then " for " + .route.product else "" end) (\(.route.people | join(", ")))" else empty end),
    (if (.happened // "") != "" then "    happened: \(.happened)" else empty end),
    (if (.choice // "") != "" then "    choice: \(.choice)" else empty end),
    ((.recommended // 0) as $r | (.options // []) | to_entries[]
      | (.value | _detail) as $d
      | "    \(.key + 1). \(.value.label)\(if $d != "" then " - " + $d else "" end)\(if .key + 1 == $r then "  (recommended)" else "" end)"),
    (if (.action // "") != "" then "    action: \(.action)" else empty end),
    (if (.link // "") != "" then "    link: \(.link)" else empty end),
    (if (.if_ignored // "") != "" then "    if ignored: \(.if_ignored)" else empty end),
    (if ($grouped | not) and (.group_key // "") != "" then "    group: \(.group_key)" else empty end),
    (if (.blocks // "") != "" then "    blocks: \(.blocks)" else empty end),
    # a notice says it once: its context is what happened, or its title
    (if (.context // "") != "" and .context != (.happened // "") and (.routine != true or .context != .title)
      then "    context: \(.context)" else empty end);
  INDEX(.id) as $by
  | .[]
  | if (.group.count // 1) > 1 then
      if .id == .group.ids[0] then
        "[group \(.group.key)] \(.workspace) \(.asker) \(.group.count) \(if .routine == true then "notices" elif .todo == true then "to-dos" else "asks" end), oldest \(_agetxt)",
        (.group.ids[] | $by[.] | "    [\(.id)] \(.asker) \(_agetxt): \(_tags)\(.title)"),
        ($by[.group.ids[-1]] | _body(true))
      else empty end
    else
      "[\(.id)] \(.workspace) \(.asker) \(_agetxt): \(_tags)\(.title)", _body(false)
    end'

_decide_list() {
  local json=0 ws="" asker="" mine=0 for="" topic="" deferred=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      --deferred) deferred=1; shift ;;
      --workspace) ws="${2:-}"; shift 2 ;;
      --asker) asker="${2:-}"; shift 2 ;;
      --mine) mine=1; shift ;;
      --for) for="${2:-}"; [ -n "$for" ] || die "cel decide list: --for takes a person id"; shift 2 ;;
      --topic) topic="${2:-}"; shift 2 ;;
      *) die "cel decide list: unknown argument '$1'" ;;
    esac
  done
  [ -z "$topic" ] || _decide_topic_role "$topic" >/dev/null \
    || die "cel decide list: --topic must be one of $_DECIDE_TOPICS (got '$topic')"
  [ "$mine" -eq 0 ] || [ -z "$for" ] || die "cel decide list: --mine and --for are one filter - pick one"
  if [ "$mine" -eq 1 ]; then
    local w d names named=0
    names="${ws:-$(_decide_all_ws)}" || die "cel decide list --mine: the workspaces with mail cannot be read"
    for w in $names; do
      d="$(registry_path "$w" 2>/dev/null || true)"
      [ -z "$d" ] || [ -z "$(ws_me "$d")" ] || { named=1; break; }
    done
    [ "$named" -eq 1 ] || die "cel decide list --mine: this login names no person (no me: in its workspace.local.yaml) - use --for <id>"
  fi
  # One workspace is read alone: another's mailbox is nothing to it.
  local all rc=0 show=hide; [ "$deferred" -eq 0 ] || show=only
  if [ -n "$ws" ]; then all="$(_DECIDE_DEFERRED="$show" decide_open_json "$ws")" || rc=1
  else all="$(_DECIDE_DEFERRED="$show" decide_all_json)" || rc=1; fi
  [ "$rc" -eq 0 ] || c_err "cel decide list: a mailbox could not be read, so this is not every decision" >&2
  # Narrowed to one workspace and/or one asker: an agent's own questions.
  if [ -n "$all" ] && { [ -n "$ws" ] || [ -n "$asker" ]; }; then
    all="$(jq -c --arg w "$ws" --arg a "$asker" \
      'select(($w == "" or .workspace == $w) and ($a == "" or .asker == $a))' <<< "$all")"
  fi
  [ -z "$all" ] || all="$(_decide_annotate "$all")"
  # Narrowed to a person (routed to them, or to nobody) and/or a topic.
  if [ -n "$all" ] && { [ "$mine" -eq 1 ] || [ -n "$for" ] || [ -n "$topic" ]; }; then
    all="$(jq -c --argjson mine "$mine" --arg f "$for" --arg t "$topic" '
      select(($mine == 0 or .mine)
        and ($f == "" or ((.route.people // []) | length == 0) or ((.route.people // []) | index($f)) != null)
        and ($t == "" or .topic == $t))' <<< "$all")"
  fi
  # deferred: the ones back soonest first, an event with no time last
  if [ "$deferred" -eq 1 ] && [ -n "$all" ]; then
    all="$(jq -cs 'sort_by(.deferred_until_epoch // 99999999999) | .[]' <<< "$all")"
  fi
  [ -z "$all" ] || all="$(jq -cs "$_DECIDE_GROUP_JQ"' _grouped | .[]' <<< "$all")"
  if [ "$json" -eq 1 ]; then [ -z "$all" ] || printf '%s\n' "$all"; return "$rc"; fi
  local where=" in any workspace"; [ -z "$ws" ] || where=" in $ws"
  if [ -z "$all" ]; then
    [ "$rc" -ne 0 ] || c_ok "no $([ "$deferred" -eq 1 ] && printf 'deferred' || printf 'open') owner decisions${asker:+ from $asker}$where" >&2
    return "$rc"
  fi
  jq -rs "$_DECIDE_DETAIL_JQ$_DECIDE_TEXT_JQ" <<< "$all"
  return "$rc"
}

# The record for <id> in whichever workspace holds it. Nothing when none does;
# status 1 when it was not found and a mailbox could not be read: it may be there.
_decide_find() { # <id> -> record json
  local all rec rc=0
  all="$(_DECIDE_DEFERRED=with decide_all_json)" || rc=1
  rec="$(jq -c --arg id "$1" 'select(.id == $id)' <<< "$all" | sed -n 1p)"
  if [ -n "$rec" ]; then printf '%s\n' "$rec"; return 0; fi
  [ "$rc" -eq 0 ] || c_err "cel decide: $1 is in no mailbox that could be read, and one could not be" >&2
  return "$rc"
}

# Resolve the record and mail the asker. One function so answer and drop
# cannot drift apart on what "closed" means. [extra-json] is merged into the
# resolution (the bridge's via and answer_id).
_decide_close() { # <record> <by> <field> <value> <message-to-asker> [extra-json] [option label]
  local ws; ws="$(jq -r .workspace <<< "$1")"
  _decide_locked "$ws" _decide_close_locked "$@"
}

# THE QUESTION AN ANSWER NAMES MAY HAVE MOVED SINCE IT WAS READ: a re-ask
# updates the options in place. An answer given as option <n> with the label
# shown beside it is refused when <n> now says something else (or is gone).
_decide_label_changed() { # <id> <n> <label now, or empty> <label given> -> the refusal
  local now='gone'; [ -z "$3" ] || now="now \"$3\""
  printf 'cel decide answer: the question changed - option %s of %s is %s, not "%s" - look again and choose' "$2" "$1" "$now" "$4"
}

# A re-ask moved the recommendation the owner was shown (the options, and so the label, may be unchanged): cel says
# what it recommends now and records nothing. <option it was recommended as> <record as it is now>
_decide_rec_changed() {
  local now_n now_label now_said
  now_n="$(jq -r '.recommended // empty' <<< "$2")"
  now_label=""; [ -z "$now_n" ] || now_label="$(jq -r --argjson n "$now_n" 'if $n >= 1 then (.options[$n - 1].label // empty) else empty end' <<< "$2")"
  if [ -z "$now_n" ]; then now_said="recommends nothing"
  elif [ -n "$now_label" ]; then now_said="recommends option $now_n \"$now_label\""
  else now_said="recommends option $now_n, which is gone"; fi
  printf 'cel decide answer: the question changed - it recommended option %s, and now %s - look again and choose' "$1" "$now_said"
}

_decide_close_locked() {
  local rec="$1" by="$2" field="$3" value="$4" msg="$5" extra="${6:-}" n="${7:-}" label="${8:-}" ifrec="${9:-}" ws id asker cur now now_rec
  [ -n "$extra" ] || extra='{}'
  ws="$(jq -r .workspace <<< "$rec")"; id="$(jq -r .id <<< "$rec")"; asker="$(jq -r .asker <<< "$rec")"
  # still open NOW, under the lock: whoever got here first answered it
  cur="$(_DECIDE_DEFERRED=with decide_open_json "$ws" | jq -c --arg id "$id" 'select(.id == $id)' 2>/dev/null | sed -n 1p)"
  [ -n "$cur" ] || { c_err "cel decide: $id was already answered or dropped" >&2; return 1; }
  # and, for an answer by option and label, still asking what it asked when read
  if [ -n "$label" ]; then
    now="$(jq -r --argjson n "$n" '.options[$n - 1].label // ""' <<< "$cur")"
    [ "$now" = "$label" ] || { c_err "$(_decide_label_changed "$id" "$n" "$now" "$label")" >&2; return 1; }
  fi
  # and, for a recommendation the owner was shown, still recommending that option: a re-ask can move the recommendation
  # with the options, and so the label, unchanged
  if [ -n "$ifrec" ]; then
    now_rec="$(jq -r '.recommended // empty' <<< "$cur")"
    [ "$now_rec" = "$ifrec" ] || { c_err "$(_decide_rec_changed "$ifrec" "$cur")" >&2; return 1; }
  fi
  _decide_append "$ws" "$(jq -nc --arg id "$(date +%s%N)" --arg ts "$(date -Is)" --arg ref "$id" \
    --arg by "$by" --arg k "$field" --arg v "$value" --argjson x "$extra" \
    '{id: $id, ts: $ts, kind: "resolution", ref: $ref, by: $by, to: "owner", message: ("resolved by " + $by)} + {($k): $v} + $x')"
  cmd_inbox send "$asker" "$msg" --from "$by" --workspace "$ws" --kind status >/dev/null 2>&1 \
    || c_warn "resolved $id but could not mail $asker in $ws" >&2
  c_ok "$id resolved; told $asker in $ws" >&2
}

_decide_answer() {
  local ra
  for ra in "$@"; do
    [ "$ra" != --recommended ] || { _decide_answer_recommended "$@"; return; }
  done
  [ $# -ge 2 ] || die "usage: cel decide answer <id> <option-number|\"free text\"|--text <text>|--option <n> [--label <text>]> [--by who]"
  local id="$1" ans="" by="" label="" free=0 voice="" ifrec="" a; shift
  # An answer the owner gave in Focus Flow is recorded by the decide bridge's
  # own pass, in-process (_decide_answer_as_owner) - never from a command line.
  for a in "$@"; do
    case "$a" in
      --via|--via=*|--answer-id|--answer-id=*)
        die "cel decide answer: $a is not an option - the owner's Focus Flow answers are recorded by the decide bridge alone (its timer), never from a command line" ;;
      --voice|--voice=*) voice=1 ;;
    esac
  done
  local rec; rec="$(_decide_find "$id")" || exit 1
  # an owner to-do has its own three answers, never given by voice
  if [ -n "$rec" ] && [ "$(jq -r '.todo == true' <<< "$rec")" = true ]; then
    [ -z "$voice" ] || die "cel decide answer: $id is an owner to-do - it is answered task, not_for_me or done on the dashboard's Decisions screen, in Focus Flow or from your shell, never by voice; nothing recorded"
    _decide_answer_todo "$rec" "$@"; return
  fi
  voice=""
  # --option <n> is strict (the dashboard's buttons): a number naming no
  # option is refused rather than recorded as the text "9".
  if [ "$1" = --text ]; then free=1; ans="${2:-}"; shift 2 || true
  elif [ "$1" = --option ]; then free=2; ans="${2:-}"; shift 2 || true
  else ans="$1"; shift; fi
  [ -n "$ans" ] || die "cel decide answer: an answer is required"
  while [ $# -gt 0 ]; do
    case "$1" in
      --by) by="$2"; shift 2 ;;
      # the talk the owner answered in (lib/decide.sh _decide_voice)
      --voice) voice="${2:-}"; [ -n "$voice" ] || die "cel decide answer: --voice takes the talk's id"; shift 2 ;;
      --label) label="${2:-}"; [ -n "$label" ] || die "cel decide answer: --label takes the label shown beside the option"; shift 2 ;;
      --if-recommended) ifrec="${2:-}"; case "$ifrec" in *[!0-9]*|"") die "cel decide answer: --if-recommended takes the option number the page showed as recommended" ;; esac; shift 2 ;;
      *) die "cel decide answer: unknown argument '$1'" ;;
    esac
  done
  [ -z "$label" ] || [ "$free" -eq 2 ] || die "cel decide answer: --label goes with --option <n> - the label shown beside that number"
  if [ -n "$ifrec" ]; then
    { [ "$free" -eq 2 ] && [ -n "$label" ] && [ -z "$voice" ]; } \
      || die "cel decide answer: --if-recommended goes with --option <n> --label <text>, and never by voice; nothing recorded"
    # going with the recommendation answers the recommended option itself: any other option would be recorded as
    # recommended on a card that never recommended it (the checkpoint learns from that flag)
    [ "$ifrec" = "$ans" ] \
      || die "cel decide answer: --if-recommended $ifrec is not the option answered (--option $ans) - going with the recommendation answers the recommended option; nothing recorded"
  fi
  [ -n "$rec" ] || die "cel decide answer: no open owner decision with id $id"
  # a refusal is die's line, captured here: printed as die prints it
  by="$(_decide_by answer "$rec" "$by")" || { printf '%s\n' "$by"; exit 1; }
  local via; via="$(_decide_via answer)" || { printf '%s\n' "$via"; exit 1; }
  if [ -n "$voice" ]; then
    _decide_voice "$rec" "$free" "$label" "$voice" "$via"
    _decide_answer_record "$rec" "$by" "$free" "$ans" " by voice in talk $voice" "$(jq -nc --arg t "$voice" '{via: "voice", talk: $t}')" "$label"
    return
  fi
  local extra; extra="$(_decide_via_json "$via")"
  # an answer that went with the recommendation says so, as the recommendation verb records it
  [ -z "$ifrec" ] || extra="$(jq -c '. + {recommended: true}' <<< "$extra")"
  _decide_answer_record "$rec" "$by" "$free" "$ans" "" "$extra" "$label" "$ifrec"
}

# SEVERAL CARDS AT ONCE (defer, drop and answer --recommended take many ids).
# Each card is handled on its own, in a subshell of its own - a die in one is
# that card's refusal, not the end of the run - and reported on its own line;
# the exit status is 1 when any failed. Every card's write is the single
# card's: under the mailbox lock, authorised as a single answer is.
_decide_batch() { # <verb> <function of one id> <id>...
  local verb="$1" fn="$2" id out r line bad=0 n=0; shift 2
  for id in "$@"; do
    n=$((n + 1))
    # read as a condition, so a caller's set -e never ends the batch at the first refusal
    if out="$( ( "$fn" "$id" ) 2>&1 )"; then r=0; else r=$?; fi
    line="$(printf '%s\n' "$out" | sed -E $'s/\x1b\\[[0-9;]*m//g; s/^[[:space:]]*(✓|✗|!)[[:space:]]*//' | awk 'NF' | tail -n1)"
    line="${line#cel decide $verb: }"; line="${line#cel decide answer: }"
    if [ "$r" -eq 0 ]; then
      line="${line#"$id" }"
      case "$out" in *"could not mail"*) line="$line (the asker could not be mailed)" ;; esac
      printf '%s: %s\n' "$id" "$line"
    else
      bad=$((bad + 1))
      printf '%s: refused - %s\n' "$id" "${line:-no reason given}"
    fi
  done
  if [ "$bad" -gt 0 ]; then
    c_err "cel decide $verb: $bad of $n failed; the others are done" >&2
    return 1
  fi
}

# "GO WITH YOUR RECOMMENDATION": the option the asker recommended, answered as
# the person's own, in one move. A card with none is refused, saying so.
_decide_answer_recommended() {
  local ids=() by="" a
  while [ $# -gt 0 ]; do
    case "$1" in
      --recommended) shift ;;
      --by) by="${2:-}"; shift 2 || true ;;
      --voice|--voice=*|--text|--option|--label|--via|--via=*|--answer-id|--answer-id=*)
        die "cel decide answer: --recommended is the whole answer - it goes with ids and --by only" ;;
      -*) die "cel decide answer: unknown argument '$1'" ;;
      *) ids+=("$1"); shift ;;
    esac
  done
  [ "${#ids[@]}" -ge 1 ] || die "usage: cel decide answer <id>... --recommended [--by who]"
  for a in "${ids[@]}"; do
    case "$a" in *[!0-9]*|"") die "cel decide answer: --recommended takes card ids, got '$a' - it is the whole answer, not an option or text" ;; esac
  done
  _DD_BY="$by"
  if [ "${#ids[@]}" -eq 1 ]; then _decide_recommended_one "${ids[0]}"; else _decide_batch answer _decide_recommended_one "${ids[@]}"; fi
}

_decide_recommended_one() { # <id>, with _DD_BY set
  local id="$1" by="$_DD_BY" rec n label via
  rec="$(_decide_find "$id")" || exit 1
  [ -n "$rec" ] || die "cel decide answer: no open owner decision with id $id"
  [ "$(jq -r '.todo == true' <<< "$rec")" != true ] \
    || die "cel decide answer: $id is an owner to-do - it has no recommendation; it is answered task, not_for_me or done"
  n="$(jq -r '.recommended // empty' <<< "$rec")"
  label=""; [ -z "$n" ] || label="$(jq -r --argjson n "$n" 'if $n >= 1 then (.options[$n - 1].label // empty) else empty end' <<< "$rec")"
  [ -n "$label" ] || die "cel decide answer: $id has no recommendation - nothing recorded; choose an option yourself"
  by="$(_decide_by answer "$rec" "$by")" || { printf '%s\n' "$by"; exit 1; }
  via="$(_decide_via answer)" || { printf '%s\n' "$via"; exit 1; }
  _decide_answer_record "$rec" "$by" 2 "$n" ", taking your recommendation" \
    "$(jq -nc --arg v "$via" '{via: $v, recommended: true}')" "$label"
}

# DEFERRING A CARD. `cel decide defer <id>... --until <when> [--why t]`: the
# card leaves the queue and comes back at a time or when an event happens,
# the steward's tick doing the returning (_decide_return_due). The record
# (kind: defer, an ADDED kind - no existing record changes) keeps when and
# why: until_kind time|event, until (an ISO time, or the event), until_epoch
# for a time, back (the same in words) and why. Who may defer is who may
# answer: _decide_by and _decide_via, as for drop - an agent never defers
# its own card for the owner.
#
# EVENTS: only `landed:<repo>#<n>` - back when that PR lands. It is the one
# condition the steward can check with a single cheap, honest read (the
# forge's own word, the same read every PR sweep makes). "CI is green" or
# "the agent is done" would need judgement or a guess; a condition cannot be
# checked is refused here, never accepted and ignored. The repo must be
# declared in the card's workspace and the forge must answer for the PR now.
# A PR that is closed without landing brings the card back too, saying so,
# so a card is never hidden for good by a PR that will not land.
_decide_now() { if [ -n "${CEL_DECIDE_NOW:-}" ] && cel_under_suite; then printf '%s' "$CEL_DECIDE_NOW"; else date +%s; fi; }

# <spec> -> _DW_EPOCH, _DW_BACK, or 1 with _DW_WHY
_decide_when() {
  local s="$1" now e dow add
  now="$(_decide_now)"; _DW_EPOCH="" _DW_BACK="" _DW_WHY=""
  case "$s" in
    later) e=$((now + 10800)) ;;
    tomorrow) e="$(date -d "$(date -d "@$now" +%F) +1 day 09:00" +%s)" ;;
    next-week)
      dow="$(date -d "@$now" +%u)"; add=$((8 - dow))
      e="$(date -d "$(date -d "@$now" +%F) +$add day 09:00" +%s)" ;;
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9])
      e="$(date -d "$s 09:00" +%s 2>/dev/null)" || { _DW_WHY="'$s' is not a time"; return 1; } ;;
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][T\ ][0-9][0-9]:[0-9][0-9]*)
      [[ "$s" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[T\ ][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|[+-][0-9]{2}(:?[0-9]{2})?)?$ ]] \
        || { _DW_WHY="'$s' is not a time"; return 1; }
      e="$(date -d "$s" +%s 2>/dev/null)" || { _DW_WHY="'$s' is not a time"; return 1; } ;;
    *) _DW_WHY="'$s' is not a time or an event - use later, tomorrow, next-week, an ISO time (2026-12-20T14:00) or landed:<repo>#<n>"; return 1 ;;
  esac
  [ "$e" -gt "$now" ] || { _DW_WHY="'$s' is in the past"; return 1; }
  _DW_EPOCH="$e"; _DW_BACK="$(date -d "@$e" '+%a %d %b %H:%M')"
}

# A PR's state on its forge: open, merged or closed. A test replaces it.
_decide_pr_state() { # <ws> <repo> <n>
  local wsdir; wsdir="$(registry_path "$1" 2>/dev/null)" && [ -f "$wsdir/workspace.yaml" ] || return 1
  # shellcheck source=lib/forge.sh
  . "${BASH_SOURCE[0]%/*}/forge.sh"
  forge_pr_view "$wsdir" "$2" "$3" 2>/dev/null | jq -er '.state'
}

_decide_defer() {
  local ids=() until="" why="" by=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --until) until="${2:-}"; shift 2 || true ;;
      --why) why="${2:-}"; shift 2 || true ;;
      --by) by="${2:-}"; shift 2 || true ;;
      -*) die "cel decide defer: unknown argument '$1'" ;;
      *) ids+=("$1"); shift ;;
    esac
  done
  [ "${#ids[@]}" -ge 1 ] && [ -n "$until" ] \
    || die "usage: cel decide defer <id>... --until <later|tomorrow|next-week|ISO time|landed:<repo>#<n>> [--why <text>] [--by who]"
  case "$why" in *$'\n'*) die "cel decide defer: --why is one line" ;; esac
  _DD_UNTIL="$until" _DD_WHY="$why" _DD_BY="$by" _DW_EPOCH="" _DW_BACK=""
  case "$until" in
    landed:*) ;;
    *) _decide_when "$until" || die "cel decide defer: $_DW_WHY" ;;
  esac
  if [ "${#ids[@]}" -eq 1 ]; then _decide_defer_one "${ids[0]}"; else _decide_batch defer _decide_defer_one "${ids[@]}"; fi
}

_decide_defer_one() { # <id>, with _DD_UNTIL _DD_WHY _DD_BY (and _DW_EPOCH _DW_BACK for a time) set
  local id="$1" by="$_DD_BY" rec ws via until_json
  rec="$(_decide_find "$id")" || exit 1
  [ -n "$rec" ] || die "cel decide defer: no open owner decision with id $id"
  by="$(_decide_by defer "$rec" "$by")" || { printf '%s\n' "$by"; exit 1; }
  via="$(_decide_via defer)" || { printf '%s\n' "$via"; exit 1; }
  ws="$(jq -r .workspace <<< "$rec")"
  case "$_DD_UNTIL" in
    landed:*)
      local ev="${_DD_UNTIL#landed:}" repo num state wsdir
      [[ "$ev" =~ ^([^#[:space:]]+)#([0-9]+)$ ]] || die "cel decide defer: '$_DD_UNTIL' is not landed:<repo>#<number>"
      repo="${BASH_REMATCH[1]}" num="$((10#${BASH_REMATCH[2]}))"
      wsdir="$(registry_path "$ws" 2>/dev/null || true)"
      [ -n "$wsdir" ] && [ -f "$wsdir/workspace.yaml" ] && ws_repo_names "$wsdir" 2>/dev/null | grep -qxF -- "$repo" \
        || die "cel decide defer: $repo is not a repo declared in workspace $ws - the steward could not check whether $repo#$num has landed, so $id is not deferred on it"
      state="$(_decide_pr_state "$ws" "$repo" "$num")" \
        || die "cel decide defer: $repo#$num cannot be read from its forge now - the steward could not check it, so $id is not deferred on it"
      case "$state" in
        open) ;;
        merged) die "cel decide defer: $repo#$num has already landed - $id would come straight back; answer it instead" ;;
        *) die "cel decide defer: $repo#$num is closed without landing - it never will; $id is not deferred on it" ;;
      esac
      until_json="$(jq -nc --arg u "landed:$repo#$num" '{until_kind: "event", until: $u, back: ("when " + $u[7:] + " lands")}')" ;;
    *)
      until_json="$(jq -nc --arg u "$(date -d "@$_DW_EPOCH" -Is)" --argjson e "$_DW_EPOCH" --arg b "$_DW_BACK" \
        '{until_kind: "time", until: $u, until_epoch: $e, back: $b}')" ;;
  esac
  _decide_locked "$ws" _decide_defer_locked "$rec" "$by" "$until_json" "$_DD_WHY" "$via"
}

_decide_defer_locked() { # <record> <by> <until-json> <why> <via>
  local rec="$1" by="$2" u="$3" why="$4" via="$5" ws id asker title cur was back
  ws="$(jq -r .workspace <<< "$rec")"; id="$(jq -r .id <<< "$rec")"; asker="$(jq -r .asker <<< "$rec")"; title="$(jq -r .title <<< "$rec")"
  cur="$(_DECIDE_DEFERRED=with decide_open_json "$ws" | jq -c --arg id "$id" 'select(.id == $id)' 2>/dev/null | sed -n 1p)"
  [ -n "$cur" ] || { c_err "cel decide defer: $id was already answered or dropped" >&2; return 1; }
  was="$(jq -r '.deferred == true' <<< "$cur")"
  back="$(jq -r .back <<< "$u")"
  _decide_append "$ws" "$(jq -nc --arg id "$(date +%s%N)" --arg ts "$(date -Is)" --arg ref "$id" --arg by "$by" \
    --arg why "$why" --arg via "$via" --argjson u "$u" \
    '{id: $id, ts: $ts, kind: "defer", ref: $ref, by: $by, to: "owner", via: $via, message: ("deferred by " + $by + ": " + $u.back)}
     + $u + (if $why != "" then {why: $why} else {} end)')"
  cmd_inbox send "$asker" "DEFERRED \"$title\" (decision $id): the owner put it off$([ "$was" = true ] && printf ' again') until $back. It goes back to his queue then, and you will be told. There is nothing to do now.${why:+ His reason: $why}" \
    --from "$by" --workspace "$ws" --kind status >/dev/null 2>&1 \
    || c_warn "deferred $id but could not mail $asker in $ws" >&2
  c_ok "$id deferred until $back; told $asker in $ws" >&2
}

# THE STEWARD'S PASS (cel decide return-due, run by its tick): each deferred
# card whose time has come, or whose PR has landed or closed, goes back to the
# queue - a `return` record, so it is new to the owner (its age runs from the
# return, ts keeps when it was first asked) - and its asker is told once. A
# PR the forge cannot answer for now keeps its card deferred until next tick.
_decide_return_due() {
  local only="" ws rec id kind until_e ev state now reason all n=0 rc=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) only="${2:-}"; shift 2 || true ;;
      *) die "cel decide return-due: unknown argument '$1'" ;;
    esac
  done
  if [ -n "$only" ] && [ -z "$(registry_path "$only" 2>/dev/null)" ]; then
    die_err "cel decide return-due: no workspace named '$only' is registered here - cel ws list shows the names"
  fi
  now="$(_decide_now)"
  # a mailbox that cannot be read is named, and its cards wait for the next
  # pass; the others' are returned. Only a workspace with a defer is looked at.
  all="$(_decide_all_records)" || rc=1
  local -A seen=()
  for ws in ${only:-$({ grep -E '"kind" *: *"defer"' <<< "$all" || true; } | _decide_records_ws)}; do
    while IFS= read -r rec; do
      [ -n "$rec" ] || continue
      id="$(jq -r .id <<< "$rec")"; kind="$(jq -r '.deferred_kind // ""' <<< "$rec")"; reason=""
      if [ "$kind" = time ]; then
        until_e="$(jq -r '.deferred_until_epoch // 0' <<< "$rec")"
        [ "$until_e" -gt "$now" ] || reason="its time has come"
      elif [ "$kind" = event ]; then
        ev="$(jq -r '.deferred_until // ""' <<< "$rec")"; ev="${ev#landed:}"
        if [[ "$ev" =~ ^([^#]+)#([0-9]+)$ ]]; then
          if [ -z "${seen["$ws $ev"]+set}" ]; then
            seen["$ws $ev"]="$(_decide_pr_state "$ws" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" 2>/dev/null || printf unknown)"
          fi
          case "${seen["$ws $ev"]}" in
            merged) reason="$ev landed" ;;
            closed) reason="$ev was closed without landing" ;;
          esac
        fi
      fi
      [ -n "$reason" ] || continue
      _decide_locked "$ws" _decide_return_locked "$ws" "$id" "$(jq -r .deferred_id <<< "$rec")" "$reason" </dev/null && n=$((n + 1))
    done < <(_decide_records_of "$ws" <<< "$all" | _DECIDE_DEFERRED=only _decide_open_from "$ws")
  done
  [ "$n" -eq 0 ] || c_ok "returned $n deferred card(s) to the queue" >&2
  return "$rc"
}

# A PERSON BRINGS ONE BACK EARLY (cel decide return <id>...): as the steward's
# pass does, but now, and said to be his. Who may is who may defer.
_decide_return() {
  local ids=() why="" by=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --why) why="${2:-}"; shift 2 || true ;;
      --by) by="${2:-}"; shift 2 || true ;;
      -*) die "cel decide return: unknown argument '$1'" ;;
      *) ids+=("$1"); shift ;;
    esac
  done
  [ "${#ids[@]}" -ge 1 ] || die "usage: cel decide return <id>... [--why <text>] [--by who]"
  case "$why" in *$'\n'*) die "cel decide return: --why is one line" ;; esac
  _DR_WHY="$why" _DR_BY="$by"
  if [ "${#ids[@]}" -eq 1 ]; then _decide_return_one "${ids[0]}"; else _decide_batch return _decide_return_one "${ids[@]}"; fi
}

_decide_return_one() { # <id>, with _DR_WHY _DR_BY set
  local id="$1" by rec ws reason
  rec="$(_decide_find "$id")" || exit 1
  [ -n "$rec" ] || die "cel decide return: no open owner decision with id $id"
  [ "$(jq -r '.deferred == true' <<< "$rec")" = true ] || die "cel decide return: $id is not deferred - it is already in the queue"
  by="$(_decide_by return "$rec" "$_DR_BY")" || { printf '%s\n' "$by"; exit 1; }
  _decide_via return >/dev/null || exit 1
  ws="$(jq -r .workspace <<< "$rec")"
  reason="brought back by $by${_DR_WHY:+: $_DR_WHY}"
  _decide_locked "$ws" _decide_return_locked "$ws" "$id" "$(jq -r .deferred_id <<< "$rec")" "$reason" "$by" \
    || die "cel decide return: $id was answered, dropped or deferred again meanwhile - nothing changed"
  c_ok "$id is back in the queue; told $(jq -r .asker <<< "$rec") in $ws" >&2
}

_decide_return_locked() { # <ws> <id> <defer record id> <reason> [by, the steward when not given]
  local ws="$1" id="$2" did="$3" reason="$4" by="${5:-steward}" cur asker title
  # still deferred NOW, by the same defer: an answer or a newer defer got here first
  cur="$(_DECIDE_DEFERRED=only decide_open_json "$ws" | jq -c --arg id "$id" --arg d "$did" 'select(.id == $id and .deferred_id == $d)' 2>/dev/null | sed -n 1p)"
  [ -n "$cur" ] || return 1
  asker="$(jq -r .asker <<< "$cur")"; title="$(jq -r .title <<< "$cur")"
  _decide_append "$ws" "$(jq -nc --arg id "$(date +%s%N)" --arg ts "$(date -Is)" --arg ref "$id" --arg why "$reason" --arg by "$by" \
    '{id: $id, ts: $ts, kind: "return", ref: $ref, by: $by, to: "owner", reason: $why, message: ("back in the queue: " + $why)}')" || return 1
  cmd_inbox send "$asker" "BACK \"$title\" (decision $id): it is back in the owner's queue as a new card - $reason. Nothing to do unless it changes." \
    --from "$by" --workspace "$ws" --kind status >/dev/null 2>&1 \
    || c_warn "returned $id but could not mail $asker in $ws" >&2
}

# THE OWNER'S ANSWER BY VOICE (docs/talk.md, tools/dash/talk.mjs): `cel
# decide answer <id> --option <n> --label <text> --voice <talk>`, recorded
# `via: voice` with the talk's id. Only the dashboard's own server records
# one (_decide_via said dashboard: the cel-dash unit's main process started
# this cel), and only after its Talk read the card and the option back and
# heard the owner say yes - that server checks it, this cannot. An option
# with the label he heard, never words, so a re-ask since is refused
# (_decide_label_changed). A decide-first question is never answered by
# voice, whatever asks.
_decide_voice() { # <record> <free> <label> <talk> <via>
  local rec="$1" free="$2" label="$3" talk="$4" via="$5" id
  id="$(jq -r .id <<< "$rec")"
  [[ "$talk" =~ ^[0-9a-f]{8}$ ]] || die "cel decide answer: --voice takes the talk's id (8 hex characters)"
  [ "$free" -eq 2 ] && [ -n "$label" ] \
    || die "cel decide answer: by voice the answer is --option <n> --label <the label read back to the owner>, never words; nothing recorded"
  [ "$(jq -r '.decide_first == true' <<< "$rec")" != true ] \
    || die "cel decide answer: $id is decide-first - it is never answered by voice; the owner answers it on the dashboard's Decisions screen, in Focus Flow or from his shell; nothing recorded"
  [ "$via" = dashboard ] \
    || die "cel decide answer: --voice is recorded only by the dashboard's own Talk (the cel-dash unit's server), and this is $via; nothing recorded"
}

# THE OWNER'S ANSWER IN FOCUS FLOW (lib/decide_bridge.sh). Not a cel decide
# verb and reached by no argv: the bridge's pass calls it in-process, with
# what the owner's Focus Flow answer says. Recorded as him (me:, else
# owner), via focus_flow, with the answer's id; only a question that is his
# (unrouted, or routed to this login's person). Being called is not proof:
# it records only inside the cel-decide-bridge unit's own pass
# (_decide_in_bridge_unit), so `bash -c '. lib/decide.sh;
# _decide_answer_as_owner ...'` records nothing.
_decide_answer_as_owner() { # <id> --option <n>|--text <text>|--todo <outcome json> <answer-id>
  local id="$1" mode="$2" ans="$3" aid="$4" free rec ann by
  _decide_in_bridge_unit || die "cel decide: an owner's Focus Flow answer is recorded only by the cel-decide-bridge unit's own pass, and this process is not it; nothing recorded"
  case "$mode" in --option) free=2 ;; --text) free=1 ;; --todo) free=todo ;; *) die "_decide_answer_as_owner: --option, --text or --todo" ;; esac
  [ -n "$ans" ] && [ -n "$aid" ] || die "_decide_answer_as_owner: an answer and its id are required"
  rec="$(_decide_find "$id")" || exit 1
  [ -n "$rec" ] || die "cel decide: no open owner decision with id $id"
  ann="$(_decide_annotate "$rec")"
  jq -e .mine <<< "$ann" >/dev/null || die "cel decide: $id is routed to someone other than the owner"
  by="$(jq -r '.me // "owner"' <<< "$ann")"
  local extra; extra="$(jq -nc --arg a "$aid" '{via: "focus_flow", answer_id: $a}')"
  if [ "$(jq -r '.todo == true' <<< "$rec")" = true ]; then
    [ "$free" = todo ] || die "cel decide: $id is an owner to-do - its answer is task, not_for_me or done"
    _decide_todo_record "$rec" "$by" "$ans" " via Focus Flow" "$extra"
  else
    [ "$free" != todo ] || die "cel decide: $id is a question, not a to-do"
    _decide_answer_record "$rec" "$by" "$free" "$ans" " via Focus Flow" "$extra"
  fi
}

# A TO-DO ANSWERED FROM A SHELL OR THE DASHBOARD: task (made a task of it,
# named --name, else its suggested action, else its title), not_for_me
# (--reason, which the asker reads, and --text when there is more) or done.
# Who answers is decided as for a question (_decide_by, _decide_via), and an
# agent - core too - is refused. Only the bridge records a Focus Flow task's
# id: none is taken here.
_decide_answer_todo() { # <record> <task [--name n]|not_for_me --reason r [--text t]|done> [--by who]
  local rec="$1" outcome="${2:-}" name="" reason="" text="" by="" id
  id="$(jq -r .id <<< "$rec")"
  case "$outcome" in
    task|not_for_me|done) shift 2 ;;
    *) die "cel decide answer: $id is an owner to-do - answer it task [--name <task>], not_for_me --reason <why> [--text <more>] or done (not '$outcome')" ;;
  esac
  while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || die "cel decide answer: $1 takes a value"
    case "$1:$outcome" in
      --name:task) name="$2" ;;
      --reason:not_for_me) reason="$2" ;;
      --text:not_for_me) text="$2" ;;
      --by:*) by="$2" ;;
      *) die "cel decide answer: $1 is not an option of a to-do's $outcome answer" ;;
    esac
    shift 2
  done
  [ "$outcome" != not_for_me ] || [ -n "$reason" ] \
    || die "cel decide answer: not_for_me needs --reason <why it is not yours to do> - $(jq -r .asker <<< "$rec") reads it"
  [ -n "$name" ] || name="$(jq -r 'if (.action // "") != "" then .action else .title end' <<< "$rec")"
  by="$(_decide_by answer "$rec" "$by")" || { printf '%s\n' "$by"; exit 1; }
  local via; via="$(_decide_via answer)" || { printf '%s\n' "$via"; exit 1; }
  _decide_todo_record "$rec" "$by" "$(jq -nc --arg o "$outcome" --arg n "$name" --arg r "$reason" --arg t "$text" '
    {outcome: $o}
    + (if $o == "task" then {task: {name: $n}} else {} end)
    + (if $o == "not_for_me" then {reason: $r} + (if $t != "" then {text: $t} else {} end) else {} end)')" \
    "" "$(_decide_via_json "$via")"
}

# A TO-DO'S ANSWER, however it was given. <outcome> is {outcome: "task",
# task: {name, id?}} | {outcome: "not_for_me", reason, text?} | {outcome:
# "done"}; it is kept on the resolution beside a readable `answer`, and the
# asker hears `TO-DO "<title>": <answer>`.
_decide_todo_record() { # <record> <by> <outcome json> <" via ..."> <extra-json>
  local rec="$1" by="$2" o="$3" id title said
  id="$(jq -r .id <<< "$rec")"; title="$(jq -r .title <<< "$rec")"
  said="$(jq -r '
    if .outcome == "task" then "made a task: \(.task.name)" + (if (.task.id // "") != "" then " (Focus Flow task \(.task.id))" else "" end)
    elif .outcome == "not_for_me" then "not for me" + (if (.reason // "") != "" then ": \(.reason)" else "" end)
      + (if (.text // "") != "" then " - \(.text)" else "" end)
    elif .outcome == "done" then "done"
    else error("no such to-do answer") end' <<< "$o")" || die "cel decide: an owner to-do is answered task, not_for_me or done"
  _decide_close "$rec" "$by" answer "$said" "TO-DO \"$title\": $said (to-do $id, from $by$4)" \
    "$(jq -c --argjson x "$5" '. + $x' <<< "$o")"
}

_decide_answer_record() { # <record> <by> <free: 0|1 text|2 option> <answer> <" via ..."> <extra-json> [option label] [recommendation it was shown]
  local rec="$1" by="$2" free="$3" ans="$4" label="${7:-}" ifrec="${8:-}" id
  id="$(jq -r .id <<< "$rec")"
  # All digits is an option number only when that option exists; otherwise
  # it is the answer itself ("2026"). --text says so outright.
  local text="$ans" picked=""
  if [ "$free" -eq 2 ]; then
    case "$ans" in *[!0-9]*) die "cel decide answer: --option takes a number" ;; esac
    text="$(jq -r --argjson n "$ans" 'if $n >= 1 then (.options[$n - 1].label // empty) else empty end' <<< "$rec")"
    [ -n "$text" ] || die "cel decide answer: decision $id has no option $ans"
    [ -z "$label" ] || [ "$text" = "$label" ] || die "$(_decide_label_changed "$id" "$ans" "$text" "$label")"
  elif [ "$free" -eq 0 ]; then
    case "$ans" in
      *[!0-9]*) ;;
      *) picked="$(jq -r --argjson n "$ans" 'if $n >= 1 then (.options[$n - 1].label // empty) else empty end' <<< "$rec")"
         [ -n "$picked" ] && text="$picked" ;;
    esac
  fi
  local title; title="$(jq -r .title <<< "$rec")"
  _decide_close "$rec" "$by" answer "$text" "ANSWER to \"$title\": $text (decision $id, from $by$5)" "$6" "$ans" "$label" "$ifrec"
}

_decide_drop() {
  [ $# -ge 1 ] || die "usage: cel decide drop <id>... --why <text> [--by who]"
  local ids=() why="" by=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --why) why="${2:-}"; shift 2 || true ;;
      --by) by="${2:-}"; shift 2 || true ;;
      -*) die "cel decide drop: unknown argument '$1'" ;;
      *) ids+=("$1"); shift ;;
    esac
  done
  [ "${#ids[@]}" -ge 1 ] || die "usage: cel decide drop <id>... --why <text> [--by who]"
  [ -n "$why" ] || die "cel decide drop: --why is required"
  _DD_WHY="$why" _DD_BY="$by"
  if [ "${#ids[@]}" -eq 1 ]; then _decide_drop_one "${ids[0]}"; else _decide_batch drop _decide_drop_one "${ids[@]}"; fi
}

_decide_drop_one() { # <id>, with _DD_WHY and _DD_BY set
  local id="$1" why="$_DD_WHY" by="$_DD_BY"
  local rec; rec="$(_decide_find "$id")" || exit 1
  [ -n "$rec" ] || die "cel decide drop: no open owner decision with id $id"
  by="$(_decide_by drop "$rec" "$by")" || { printf '%s\n' "$by"; exit 1; }
  local via; via="$(_decide_via drop)" || { printf '%s\n' "$via"; exit 1; }
  local title; title="$(jq -r .title <<< "$rec")"
  _decide_close "$rec" "$by" dropped "$why" "DROPPED \"$title\": $why (decision $id, by $by)" "$(_decide_via_json "$via")"
}

# THE ASKER CAN CLOSE ITS OWN QUESTION: it is the one party that knows when a
# question was settled elsewhere or made moot. Identity is derived, never a
# flag: --by here would let anyone close anyone's question.
_decide_withdraw() {
  [ $# -ge 1 ] || die "usage: cel decide withdraw <id> --why <text>"
  local id="$1" why=""; shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --why) why="$2"; shift 2 ;;
      *) die "cel decide withdraw: unknown argument '$1'" ;;
    esac
  done
  [ -n "$why" ] || die "cel decide withdraw: --why is required"
  local me; me="$(cmd_inbox whoami)"
  local rec; rec="$(_decide_find "$id")" || exit 1
  [ -n "$rec" ] || die "cel decide withdraw: no open owner decision with id $id"
  [ "$(jq -r .asker <<< "$rec")" = "$me" ] \
    || die "cel decide withdraw: $id was asked by $(jq -r .asker <<< "$rec"), not $me - only the asker may withdraw it"
  local ws; ws="$(jq -r .workspace <<< "$rec")"
  _decide_locked "$ws" _decide_withdraw_locked "$ws" "$id" "$me" "$why"
}

_decide_withdraw_locked() { # <ws> <id> <asker> <why>
  _DECIDE_DEFERRED=with decide_open_json "$1" | jq -e --arg id "$2" 'select(.id == $id)' >/dev/null 2>&1 \
    || { c_err "cel decide: $2 was already answered or dropped" >&2; return 1; }
  # no mail: the asker is the one closing it
  _decide_append "$1" "$(jq -nc --arg id "$(date +%s%N)" --arg ts "$(date -Is)" --arg ref "$2" \
    --arg by "$3" --arg why "$4" \
    '{id: $id, ts: $ts, kind: "resolution", ref: $ref, by: $by, to: "owner",
      withdrawn: $why, message: ("withdrawn by " + $by + ": " + $why)}')"
  c_ok "$2 withdrawn" >&2
}

# "STILL NEEDED" IS REMEMBERED. A `confirm` record names the decision; the
# stale sweep skips it for a week unless it changes or needs a fresh ask.
_decide_confirm() {
  local ids=() why=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --why) why="${2:-}"; shift 2 ;;
      -*) die "cel decide confirm: unknown argument '$1'" ;;
      *) ids+=("$1"); shift ;;
    esac
  done
  [ "${#ids[@]}" -ge 1 ] || die "usage: cel decide confirm <id>... [--why <text>]"
  local me; me="$(cmd_inbox whoami)"
  local id rec asker ws rc=0
  for id in "${ids[@]}"; do
    rec="$(_decide_find "$id")" || { rc=1; continue; }
    if [ -z "$rec" ]; then c_err "cel decide confirm: no open owner decision with id $id" >&2; rc=1; continue; fi
    asker="$(jq -r .asker <<< "$rec")"
    case "$me" in
      "$asker"|root|*-orch) ;;
      *) c_err "cel decide confirm: $id was asked by $asker, not $me" >&2; rc=1; continue ;;
    esac
    ws="$(jq -r .workspace <<< "$rec")"
    _decide_append "$ws" "$(jq -nc --arg id "$(date +%s%N)" --arg ts "$(date -Is)" \
      --arg ref "$id" --arg by "$me" --arg why "$why" \
      '{id: $id, ts: $ts, kind: "confirm", ref: $ref, by: $by, to: "owner", message: ("still needed, per " + $by)}
       + (if $why != "" then {why: $why} else {} end)')" || { rc=1; continue; }
    c_ok "$id confirmed as still needing the owner" >&2
  done
  return "$rc"
}

# REMINDERS ARE NOT DECISIONS. Older stewards filed their nags as open
# `blocked` items; this resolves them. Recognised by sender AND text, so a real
# steward alarm (a stalled worker, an exhausted provider) stays open.
_DECIDE_REMINDER_RE='UNRESOLVED decision|open decision\(s\)|in your celestial inbox|^REMINDER|REMINDER for'
_decide_migrate() {
  local apply=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --apply) apply=1; shift ;;
      --dry-run) apply=0; shift ;;
      *) die "cel decide migrate: unknown argument '$1'" ;;
    esac
  done
  local ws names mail n=0 id to msg rc=0
  names="$(_decide_all_ws)" || { c_err "cel decide migrate: the workspaces with mail cannot be read - nothing is migrated" >&2; return 1; }
  for ws in $names; do
    mail="$(cmd_inbox export --workspace "$ws" --if-exists --kind decision,blocked,resolution)" \
      || { c_err "cel decide migrate: the mailbox of $ws cannot be read - nothing is migrated there: $mail" >&2; rc=1; continue; }
    while IFS=$'\t' read -r id to msg; do
      [ -n "$id" ] || continue
      n=$((n + 1))
      if [ "$apply" -eq 1 ]; then
        if cmd_inbox resolve "$id" --by cel-decide-migrate --workspace "$ws" </dev/null >/dev/null 2>&1; then
          printf 'resolved [%s] %s %s: %s\n' "$ws" "$id" "$to" "$msg"
        else
          c_warn "could not resolve [$ws] $id (cel inbox resolve $id --workspace $ws says why)" >&2
        fi
      else
        printf 'would resolve [%s] %s %s: %s\n' "$ws" "$id" "$to" "$msg"
      fi
    done < <(printf '%s\n' "$mail" | jq -rs --arg re "$_DECIDE_REMINDER_RE" '
        ([.[] | select(.kind == "resolution") | .ref]) as $done
        | .[] | select(.kind == "decision" or .kind == "blocked")
        | select(.from == "steward")
        | select((.fp // "" | startswith("remind-")) or ((.message // "") | test($re)))
        | select([.id] | inside($done) | not)
        | [.id, .to, ((.message // "") | split("\n")[0] | .[0:120])] | @tsv' 2>/dev/null || true)
  done
  if [ "$apply" -eq 1 ]; then c_ok "resolved $n reminder item(s)" >&2
  else c_ok "$n reminder item(s) would be resolved - rerun with --apply" >&2; fi
  return "$rc"
}
