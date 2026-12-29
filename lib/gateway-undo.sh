# shellcheck shell=bash
# `cel gateway pools --undo [--dry-run] [--json] [--yes]` (b308, docs/gateway.md "Undoing the pools"): puts each claude
# account's prefix back to the one it had before the apply, switches the running gateway's force-model-prefix off, and names
# the agents that must be restarted. Sourced by lib/gateway.sh's _gateway_pools_cmd. No model, no agent and no dashboard is
# needed: the gateway's management API and the config are enough.
#
# THE ORDER, so the old names come back as early as possible and any step can be cut:
#   1. the lock of an apply or an undo is taken without waiting (lib/gateway.sh gateway_pools_lock_file): a run that holds it is named and
#      nothing changes. The record is read: the first prefix of every account in pools-undo.json, pools-applying.json and
#      pools-applied.json, whichever are there; a missing or unreadable one is said, and nothing changes
#   2. the list is said; a dry run ends here
#   3. the question (a terminal, default no; --yes for a person who types it so)
#   4. ONE write: the record becomes pools-undo.json (the first prefixes of every account in any record), and pools-applying.json and
#      pools-applied.json are removed: neither is left behind, and gateway_pools_applied is false from then on
#   5. the switch: force-model-prefix off on the RUNNING gateway (_gateway_force_prefix_set): a bare id is served from here
#   6. the config is written in the gateway's layout, with the same value (it is not the step that changes it)
#   7. each prefix is put back, one PATCH per account, each done one written down in the record; a PATCH that fails is named
#      and the others go on
#   8. the kept catalog is forgotten and pi's and omp's writers refresh
#   9. THE LOOK: /v1/models is read with a limit until it lists the names of before; only then is the record removed and the
#      undo said done. If the limit passes, the record stays and the last line says what is still served, and to restart.
#
# An account changed since the apply, one added since, and one gone are named and left alone. A second run finds the record
# and finishes the work the first did not: every step is safe to run again.

_GWU_JSON=0 _GWU_REFUSED="" _GWU_ROWS='[]' _GWU_RESTARTS='[]' _GWU_OWNER=null
_gwu_say() { [ "$_GWU_JSON" = 1 ] || printf '%s\n' "$1"; }
_gwu_ok() { [ "$_GWU_JSON" = 1 ] || c_ok "$1"; }
_gwu_err() { if [ "$_GWU_JSON" = 1 ]; then [ -n "$_GWU_REFUSED" ] || _GWU_REFUSED="$1"; else c_err "$1"; fi; }
_gwu_json() { # <rc>
  [ "$_GWU_JSON" = 1 ] || return 0
  jq -nc --argjson ok "$([ "$1" = 0 ] && echo true || echo false)" --argjson accounts "$_GWU_ROWS" \
    --argjson restart "$_GWU_RESTARTS" --arg refused "$_GWU_REFUSED" --argjson owner "$_GWU_OWNER" \
    '{ok: $ok, applied: false, accounts: $accounts, restart: $restart, owner_file: $owner, refused: (if $refused == "" then null else $refused end)}'
}

# The by-hand words, for a record that is missing or unreadable: what to put back, without the command.
_gwu_by_hand() {
  _gwu_say "Put it back by hand, meanwhile: in the management panel (cel gateway panel) put each claude account back to the prefix it had before the apply (none when it had none), then set force-model-prefix to false (cel gateway refresh), and restart the agents cel agent list names."
}

# With no record: is everything as before an apply all the same (an undo that is run again)? Yes only when the running gateway says
# that the switch is off and no account's prefix is the name of a pool. A gateway that does not answer is no yes.
_gwu_nothing_applied() {
  local names vault
  [ "$(_gateway_force_prefix_get)" = false ] || return 1
  names="$(cel_config_get_json gateway pools 2>/dev/null)" && vault="$(_gateway_pools_plan '{"pools":[]}' 2>/dev/null)" || return 1
  jq -e --argjson p "${names:-null}" '(($p // {}) | keys) as $names | all(.[]; .prefix as $x | ($names | index($x)) == null)' <<<"$vault" >/dev/null 2>&1
}

# THE ACCOUNTS, from the record and the vault: one row each, {id, file, pool, pools, before, cur, action, why}. action is restore (a
# PATCH puts its prefix back: it carries a pool that a record put it in, the last or an earlier one, since a re-apply that was cut
# off can leave it on either), already (it is back), or left (changed since the apply, gone, or added since: named, not touched).
_gwu_plan() { # <accounts json: the first prefix of every account in the records>
  local accounts="$1" vault
  vault="$(_gateway_pools_plan '{"pools":[]}')"
  _GWU_ROWS="$(jq -nc --argjson v "$vault" --argjson ra "$accounts" '
    $ra
    | ([$ra[] | . as $a | ([$v[] | select(.id == $a.id)][0]) as $c
        | if $c == null then {id: $a.id, file: null, pool: $a.pool, before: $a.prefix_before, cur: null, action: "left", why: "gone"}
          elif $c.prefix == $a.prefix_before then {id: $a.id, file: $c.file, pool: $a.pool, before: $a.prefix_before, cur: $c.prefix, action: "already", why: ""}
          elif (($a.pools // [$a.pool]) | index($c.prefix)) != null then {id: $a.id, file: $c.file, pool: $a.pool, before: $a.prefix_before, cur: $c.prefix, action: "restore", why: ""}
          else {id: $a.id, file: $c.file, pool: $a.pool, before: $a.prefix_before, cur: $c.prefix, action: "left", why: "changed"} end
        | .pools = ($a.pools // [$a.pool])])
    + [$v[] | . as $c | select(([$ra[].id] | index($c.id)) == null)
        | {id: $c.id, file: $c.file, pool: null, before: null, cur: $c.prefix, action: "left", why: "added"}]')"
}

# The list in words: one line each account that changes or is named.
_gwu_say_list() {
  local id cur before action why
  while IFS=$'\x1f' read -r id cur before action why; do
    case "$action" in
      restore) _gwu_say "claude $id: prefix ${cur:--} -> ${before:--}" ;;
      already) _gwu_say "claude $id: already back at ${before:--}" ;;
      left)
        case "$why" in
          changed) _gwu_say "claude $id: changed since the apply (its prefix is ${cur:--}, not its pool nor ${before:--}): named, left alone" ;;
          gone) _gwu_say "claude $id: gone from the vault since the apply: named, left alone" ;;
          added) _gwu_say "claude $id: added since the apply (prefix ${cur:--}): named, left alone" ;;
        esac ;;
    esac
  done < <(jq -r '.[] | [.id, (.cur // ""), (.before // ""), .action, .why] | join("\u001f")' <<<"$_GWU_ROWS")
}

# Whether the gateway would refuse a model spelling once the pools are off: a pool-spelled claude id whose pool no account
# keeps. Args: <spelling> <kept prefixes, a JSON array>. A bare id, a codex id or an alias is served.
_gwu_refused() {
  local s="$1" pool rc=0
  case "$s" in ""|default) return 1 ;; esac
  case "$s" in celgw/*|celgw-codex/*|ompgw/*|ompgw-claude/*|ompgw-codex/*|gw/*) s="${s#*/}" ;; esac
  case "$s" in omp/*|anthropic/*|claude/*) s="${s#*/}" ;; esac
  case "$s" in */*) pool="${s%%/*}"; s="${s#*/}" ;; *) return 1 ;; esac
  _gateway_claude_id_p "$s" || return 1
  jq -e --arg p "$pool" 'index($p) == null' <<<"$2" >/dev/null || rc=$?
  [ "$rc" != 1 ] # 1 is jq's own "no, it is kept"; a jq that failed is no such answer, so the agent is named
}

# THE SPELLING A LAUNCH TAKES ONCE THE POOLS ARE OFF, for a line that names a pool: the pool is taken out, and the route is the
# one each runtime's launch writes when the pools are off (lib/profiles.sh): Claude Code the bare id, omp celgw/omp/<id> (its
# omp-scope route), Pi ompgw-claude/<id>.
_gwu_respell() { # <runtime> <spelling>
  local rt="$1" s="$2"
  case "$s" in celgw/*|celgw-codex/*|ompgw/*|ompgw-claude/*|ompgw-codex/*|gw/*) s="${s#*/}" ;; esac
  case "$s" in omp/*|anthropic/*|claude/*) s="${s#*/}" ;; esac
  case "$s" in */*) s="${s#*/}" ;; esac
  case "$rt" in
    claude) printf '%s' "$s" ;;
    omp) printf 'celgw/omp/%s' "$s" ;;
    pi) printf 'ompgw-claude/%s' "$s" ;;
    *) printf '%s' "$s" ;;
  esac
}

# The prefixes the accounts keep after the undo (a JSON array): each restored or already-back account's before, and each left
# account's current prefix. Used for the restart lines.
_gwu_kept() {
  jq -c '[.[] | (if .action == "left" then .cur else .before end) | select(. != null and . != "")] | unique' <<<"$_GWU_ROWS"
}

# THE AGENTS TO RESTART, from the box's live agents and the sandboxes, judged on the prefixes kept after the undo. Each line is
# the agent's own launch words with --restart, its --model respelled (_gwu_respell) when the line names a pool. The model its
# session runs comes before the one its line names (_gateway_row_spelling). A lane's model is
# read from its folder's launch-model file by _gateway_row_spelling; the respelled --model on its line is read first (as
# _gateway_row_named reads it). An omp or pi agent on a gateway Codex spelling is named as well, after a completed apply only (the
# Codex key and address are the ones from before it). Sets _GWU_RESTARTS: [{name, core, text}], core first.
# Errexit is off in here (local - puts it back), as in _gateway_affected_compute: under bin/cel's set -e an agent judged by its launch
# line lost its verdict and was left out.
_gwu_restarts() { # <kept prefixes json> <1 when an apply was completed>
  local -; set +e
  local kept="$1" applied="$2" box row name rt kind sp ws wsn to words text out='[]' sid sag sws sst smodels m refused listed looked=0
  local -a ms
  # A list that cannot be read is said: without a word, "no agent named" would read as "no agent to restart".
  box="$(_gateway_box_rows 2>/dev/null)" || { box=""; out="$(jq -c '. + [{name: "", core: 0, text: "cel agent list cannot be read, so which agents have to be restarted is not known: after the undo, look at each agent that runs Claude"}]' <<<"$out")"; }
  listed="$(grep -c . <<<"$box")"
  box="$(_gateway_rows_sessions <<<"$box")"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    looked=$((looked + 1))
    name="$(jq -r '.name // ""' <<<"$row")"; rt="$(jq -r '.agent // ""' <<<"$row")"
    [ "$rt" != codex ] || continue
    if [ -z "$name" ]; then
      out="$(jq -c '. + [{name: "", core: 0, text: "an agent of cel agent list whose name cannot be read: after the undo, look at each agent that runs Claude yourself"}]' <<<"$out")"
      continue
    fi
    [ -z "$(jq -r '.sandbox // ""' <<<"$row")" ] || continue
    IFS=$'\t' read -r kind sp < <(_gateway_row_spelling "$row")
    if [ -z "$kind" ]; then # never left out in silence
      out="$(jq -c --arg n "$name" --argjson c "$([ "$name" = core ] && echo 0 || echo 1)" \
        '. + [{name: $n, core: $c, text: "agent \($n): cel cannot tell which model it runs; if it is refused after the undo, restart it"}]' <<<"$out")"
      continue
    fi
    [ "$kind" = gw ] || continue
    ws="$(jq -r '.workspace // ""' <<<"$row")"; wsn="${ws##*/}"
    if _gateway_codex_spelling_p "$sp"; then
      # A Codex id is never refused by the pools, but an omp or pi agent on the gateway's Codex route holds the key or the address
      # from before the apply, which the undo does not give back. It is named after a completed apply only (a cut one never rewrote
      # the model files), in its own launch words.
      case "$rt" in omp|pi) ;; *) continue ;; esac
      [ "$applied" = 1 ] || continue
      words="$(_gwa_codex_restart "$row")"
      text="agent $name (workspace $wsn): its Codex requests may be refused from then on, since its key or its address is the one from before; restart it${words:+: $words}"
      [ -n "$words" ] || text+=" by hand"
    else
      _gwu_refused "$sp" "$kept" || continue
      to="$(_gwu_respell "$rt" "$sp")"
      words="$(_gwa_restart_of "$row" "$to")"
      if [ -n "$words" ]; then text="agent $name (workspace $wsn): its requests for $sp are refused from then on; restart it on $to: $words"
      else text="agent $name (workspace $wsn): its requests for $sp are refused from then on; start it by hand on $to"; fi
    fi
    out="$(jq -c --arg n "$name" --arg t "$text" --argjson c "$([ "$name" = core ] && echo 0 || echo 1)" \
      '. + [{name: $n, core: $c, text: $t}]' <<<"$out")"
  done <<<"$box"
  while IFS=$'\x1f' read -r sid sag sws sst smodels; do
    [ -n "$sid" ] || continue
    if [ "$sid" = unreadable ]; then
      out="$(jq -c --arg f "$sag" '. + [{name: $f, core: 1, text: "sandbox receipt \($f) cannot be read: cel cannot tell whether its agent is refused after the undo"}]' <<<"$out")"
      continue
    fi
    refused=""
    IFS=, read -ra ms <<<"$smodels"
    for m in "${ms[@]}"; do _gwu_refused "$m" "$kept" && refused="${refused:+$refused, }$m"; done
    [ -n "$refused" ] || continue
    text="sandbox $sid (agent $sag, workspace $sws): its requests for $refused are refused from then on; its work is kept; start it again after the undo"
    out="$(jq -c --arg n "$sid" --arg t "$text" '. + [{name: $n, core: 1, text: $t}]' <<<"$out")"
  done < <(_gateway_sandbox_rows)
  # a failed step above leaves out empty, and a lost agent leaves the count short: said, never a shorter list. The undo is the way
  # back, so it is not refused for it.
  _GWU_RESTARTS="$(jq -ce --argjson a "$looked" --argjson b "$listed" 'if $a == $b then . else . + [{name: "", core: 0,
    text: "cel agent list shows \($b) agents and only \($a) could be looked at: after the undo, look at each agent that runs Claude yourself"}] end | sort_by(.core)' <<<"$out")" \
    || _GWU_RESTARTS='[{"name":"","core":0,"text":"cel could not work out which agents have to be restarted: after the undo, look at each agent that runs Claude yourself"}]'
}
_gwu_say_restarts() {
  [ "$(jq length <<<"$_GWU_RESTARTS")" -gt 0 ] || return 0
  _gwu_say "Restart these agents, core first. Each is refused until it starts on the line shown:"
  while IFS= read -r t; do _gwu_say "  $t"; done < <(jq -r '.[].text' <<<"$_GWU_RESTARTS")
}

# THE OWNER'S CLAUDE CODE FILE AFTER THE UNDO (b322): what it needs once the plain names are served again (claude_route_owner_back, asked
# on the prefixes kept), read only. A look that fails is "cannot tell", and never changes the undo. Sets _GWU_OWNER (JSON).
_gwu_owner_look() { # <kept prefixes json>
  declare -F claude_route_owner_back >/dev/null || . "${BASH_SOURCE[0]%/*}/claude-route.sh"
  _GWU_OWNER="$(claude_route_owner_back "$1" 2>/dev/null)" && [ -n "$_GWU_OWNER" ] \
    || _GWU_OWNER='{"path":null,"state":"unreadable","wants":null}'
}
# The file in words: one line when it needs nothing or cannot be read; otherwise the old lines, the new ones in the apply's shape, the
# keys cel cannot read, and what the open sessions need.
_gwu_say_owner() {
  local -; set +e # a word that cannot be said never ends an undo that is done
  local path st wants l sessions
  path="$(jq -r '.path // ""' <<<"$_GWU_OWNER")"; st="$(jq -r '.state // ""' <<<"$_GWU_OWNER")"
  wants="$(jq -r '.wants // ""' <<<"$_GWU_OWNER")"
  case "$st" in
    absent) _gwu_say "Your Claude Code settings file ($path) needs nothing: there is no such file."; return 0 ;;
    unreadable) _gwu_say "Your Claude Code settings file${path:+ ($path)} cannot be read, so cel cannot tell which of its lines the undo leaves wrong."; return 0 ;;
  esac
  if [ -z "$wants" ]; then _gwu_say "Your Claude Code settings file ($path) needs nothing after the undo: its lines are served as they are."; return 0; fi
  if [ "$(jq -r .before_block <<<"$_GWU_OWNER")" != "{}" ]; then
    if [ "$wants" = door ]; then
      _gwu_say "Your Claude Code settings file ($path) sends to the gateway's door, which refuses plain names. Its address and its key go back to the gateway's too (key $(jq -r '.key.name // "apiKeyHelper"' <<<"$_GWU_OWNER"): the key is not shown here). These lines are now:"
    else
      _gwu_say "Your Claude Code settings file ($path) names pool models that the gateway serves only with their pool. These lines are now:"
    fi
    while IFS= read -r l; do _gwu_say "  $l"; done < <(jq -r .before_block <<<"$_GWU_OWNER")
    _gwu_say "Put back these lines, and leave every other line as it is:"
    while IFS= read -r l; do _gwu_say "  $l"; done < <(jq -r .after_block <<<"$_GWU_OWNER")
  fi
  if [ "$(jq '.strange | length' <<<"$_GWU_OWNER")" -gt 0 ]; then
    _gwu_say "Cel cannot read the model on $(jq -r '.strange | join(", ")' <<<"$_GWU_OWNER"), so it gives no line for it: check it by hand."
  fi
  # with no line to put back, no session waits for one
  [ "$(jq -r .before_block <<<"$_GWU_OWNER")" != "{}" ] || return 0
  sessions="$(jq -r .sessions <<<"$_GWU_OWNER")"
  _gwu_say "$sessions"
}

# A PATCH that is done, written down in the record (the accounts put back so far).
_gwu_mark_done() { # <undo file> <account id>
  local tmp
  tmp="$(mktemp "$1.XXXXXX")" || return 1
  jq --arg id "$2" '.done = ((.done // []) + [$id] | unique)' "$1" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$1" \
    || { rm -f "$tmp"; return 1; }
}

# THE UNDO'S RECORD, written whole (0600): the accounts' first prefixes (an accounts array), as one undo reads them.
_gwu_write_record() { # <undo file> <accounts json>
  local tmp
  tmp="$(mktemp "$1.XXXXXX")" || return 1
  jq -nc --argjson a "$2" '{accounts: $a}' >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$1" \
    || { rm -f "$tmp"; return 1; }
}

_gwu_ask() {
  local ans=""
  printf 'Undo the gateway pools now? [y/N] ' >&2
  IFS= read -r ans || ans=""
  case "$ans" in y|Y|yes|Yes|YES) return 0 ;; esac
  return 1
}

# cel gateway pools --undo: see the header. rc 0 only when the look says the names are back, or a dry run is valid.
gateway_pools_undo() { # [--dry-run] [--json] [--yes]
  # THE LOCK first, before anything is read: an apply or an undo that runs holds it, and this one changes nothing beside it. Released
  # on every return. When this undo is killed, a PATCH of it that is still out keeps the lock until it is over (gateway_pools_lock_file).
  local rc=0 json=0 a
  for a in "$@"; do [ "$a" = --json ] && json=1; done
  if ! _gateway_pools_lock_take; then
    _GWU_JSON=$json _GWU_REFUSED="" _GWU_ROWS='[]' _GWU_RESTARTS='[]'
    _gwu_err "an apply (or an undo) is running - nothing changed; it ends by itself"
    _gwu_json 1; return 1
  fi
  _gwu_run "$@" || rc=$?
  _gateway_pools_lock_release
  return "$rc"
}
_gwu_run() { # [--dry-run] [--json] [--yes]
  local dry=0 json=0 yes=0 a role rc=0 u f applying accounts resume=0 applied=0 todo kept row id file before body mk
  while [ $# -gt 0 ]; do
    a="$1"
    case "$a" in
      --dry-run) dry=1 ;;
      --json) json=1 ;;
      --yes) yes=1 ;;
      *) return 2 ;;
    esac
    shift
  done
  _GWU_JSON=$json _GWU_REFUSED="" _GWU_ROWS='[]' _GWU_RESTARTS='[]'
  role="$(_gateway_pools_agent)"
  if [ -n "$role" ]; then
    _gwu_err "undoing the gateway pools is the owner's, from his own shell - an agent ($role) may not"
    _gwu_json 1; return 1
  fi
  u="$(gateway_pools_undo_file)"; f="$(gateway_pools_applied_file)"; applying="$(gateway_pools_applying_file)"
  resume=0; [ -f "$u" ] && resume=1
  # an apply was completed when its applied record is there, or when this undo finishes one that was begun: only then were the
  # model files rewritten, so only then are the Codex agents named (_gwu_restarts)
  applied=0; { [ "$resume" = 1 ] || [ -f "$f" ]; } && applied=1
  if [ "$resume" = 0 ] && [ ! -f "$f" ] && [ ! -f "$applying" ]; then
    if _gwu_nothing_applied; then
      _gwu_ok "nothing to undo: no apply is recorded, the gateway serves plain claude names and no account is in a pool"
      _gwu_json 0; return 0
    fi
    _gwu_err "no record of an apply ($f is missing) - nothing changed. $(_gwu_by_hand)"
    _gwu_json 1; return 1
  fi
  # THE FIRST PREFIXES OF EVERY ACCOUNT in any record there is (an undo in progress, the apply's, the applied one): one row each, the
  # first record's row for an account in two. A record that cannot be read changes nothing.
  accounts="$(_gateway_pools_first_rows "$u" "$applying" "$f")" \
    || { _gwu_err "a record of the apply cannot be read ($u, $applying or $f) - nothing changed. $(_gwu_by_hand)"; _gwu_json 1; return 1; }
  _gwu_plan "$accounts"
  if [ "$resume" = 1 ]; then _gwu_say "An undo was cut short: finishing it (the accounts already back are not touched again)."; fi
  _gwu_say_list
  todo="$(jq '[.[] | select(.action == "restore")] | length' <<<"$_GWU_ROWS")"
  kept="$(_gwu_kept)"
  _gwu_owner_look "$kept"
  if [ "$dry" = 1 ]; then
    _gwu_say "then: switch force-model-prefix off on the running gateway, write the config, put back $todo prefix(es), forget the kept model catalog, then read the served names and remove $u once they are the names of before"
    _gwu_restarts "$kept" "$applied"
    _gwu_say_restarts
    _gwu_say_owner
    _gwu_say "dry run: nothing was changed"
    _gwu_json 0
    return 0
  fi
  if [ "$todo" -gt 0 ] && [ "$yes" != 1 ]; then
    if [ "$json" != 1 ] && [ -t 0 ]; then
      _gwu_ask || { _gwu_err "nothing changed: you did not confirm the undo"; _gwu_json 1; return 1; }
    else
      _gwu_err "nothing changed: the undo needs your word - say yes on a terminal, or pass --yes"
      _gwu_json 1; return 1
    fi
  fi
  gateway_ready || { _gwu_err "the gateway is not answering on $(gateway_url) - nothing changed (cel gateway status)"; _gwu_json 1; return 1; }
  mk="$(_gateway_mgmt_key)"
  [ -n "$mk" ] || { _gwu_err "no management key - cel gateway install"; _gwu_json 1; return 1; }
  # ONE WRITE, then the two others go: the undo's record holds the first prefixes of every account in any record (above), so neither
  # the applied nor the apply's record is needed. gateway_pools_applied is false from here on.
  if [ "$resume" = 0 ] || [ -f "$f" ] || [ -f "$applying" ]; then
    _gwu_write_record "$u" "$accounts" || { _gwu_err "could not write $u - nothing changed"; _gwu_json 1; return 1; }
  fi
  rm -f "$f" "$applying"
  # THE SWITCH on the running gateway, before the prefixes go back: a bare id is served from here.
  if ! _gateway_force_prefix_set false; then
    _gwu_err "the undo is NOT finished: $_GFP_WHY - run cel gateway pools --undo again"
    _gwu_json 1; return 1
  fi
  _gwu_ok "force-model-prefix is off on the running gateway: a bare claude id is served from now on; the accounts' own prefixes come back next"
  # THE CONFIG, in the gateway's layout, with the same value the switch set.
  if ! _gateway_config_write; then
    _gwu_err "could not rewrite $(gateway_config_file) - the undo is not finished: cel gateway pools --undo again"
    _gwu_json 1; return 1
  fi
  # the bodies are worked out before the first curl: nothing but the curl runs between two accounts
  local -a ui=() uf=() ub=() ubefore=()
  local i_ f_ b_ bd_ prc
  while IFS=$'\x1f' read -r i_ f_ b_ bd_; do
    ui+=("$i_"); uf+=("$f_"); ubefore+=("$b_"); ub+=("$bd_")
  done < <(jq -r '.[] | select(.action == "restore") | [.id, .file, (.before // ""), ({name: .file, prefix: (.before // "")} | tojson)] | join("\u001f")' <<<"$_GWU_ROWS")
  for ((k = 0; k < ${#ui[@]}; k++)); do
    # curl_direct (lib/common.sh): the management key goes on stdin, never argv or a proxy
    prc=0
    printf 'Authorization: Bearer %s\n' "$mk" \
      | curl_direct -sf -m 10 -X PATCH -H @- -H 'Content-Type: application/json' \
          -d "${ub[k]}" "$(gateway_url)/v0/management/auth-files/fields" >/dev/null 2>&1 || prc=$?
    if [ "$prc" = 0 ]; then
      _gwu_mark_done "$u" "${ui[k]}" || _gwu_err "claude ${ui[k]}: back, but the record did not say so"
      _gwu_ok "claude ${ui[k]}: prefix back to ${ubefore[k]:--}"
    else
      _gwu_err "claude ${ui[k]}: management PATCH failed ($(_gateway_patch_why "$prc")) - named; the others go on"
      rc=1
    fi
  done
  if [ "$rc" != 0 ]; then
    _gwu_err "the undo is NOT finished: $u is kept - run cel gateway pools --undo again to finish it"
    _gwu_json 1; return 1
  fi
  gateway_catalog_forget
  _gateway_door_refresh_writers
  # THE LOOK: the undo is said done only when the gateway serves the names of before.
  if _gateway_served_look undone "$_GWU_ROWS"; then
    rm -f "$u"
    _gwu_ok "undone: the old names are served again - a bare claude id, and each account's own prefix"
    _gwu_restarts "$kept" "$applied"
    _gwu_say_restarts
    _gwu_say_owner
    _gwu_json 0
    return 0
  fi
  _gwu_err "undo NOT confirmed: the gateway still serves $_GLOOK_WHY - restart it ($(_gateway_restart_cmd)) and run cel gateway pools --undo again; $u is kept"
  _gwu_json 1; return 1
}
