# shellcheck shell=bash
# THE HOLD ON THE POOLS' APPLY (b318): `cel gateway pools hold --why "<reason>"` and `cel gateway pools lift`. While it stands,
# `cel gateway pools --apply` refuses with the reason, a save applies nothing, and the Accounts page says ON HOLD with Apply off.
#
# One JSON file in the gateway's state dir, pools-hold.json {id, placed_at, placed_by, why}, written whole and renamed, and
# pools-hold-history.jsonl beside it (placed, changed, lifted, despite). It has no end: it stands over a restart and an update
# until somebody lifts it. A file that is there and cannot be read is a hold, and says so.
#
# Who places, changes and lifts it: core, the owner, and the lead of the product that owns the plane (the update hold's own test,
# lib/update-hold.sh _uh_who). The owner alone goes past it, in his own shell, with --despite-hold <id>. THE UNDO IS NEVER HELD.
[ -n "${_CEL_GATEWAY_HOLD:-}" ] && return 0
_CEL_GATEWAY_HOLD=1
_GWH_LIB="${BASH_SOURCE[0]%/*}"

gateway_pools_hold_file() { printf '%s/pools-hold.json' "$(gateway_state_dir)"; }

# THE HOLD AS IT STANDS: _GWH_STATE none, held or unreadable, with its fields. An unreadable one has the id "unreadable".
_gwh_read() {
  local f; local -a v=()
  _GWH_STATE=none _GWH_ID="" _GWH_BY="" _GWH_AT="" _GWH_WHY=""
  f="$(gateway_pools_hold_file)"
  [ -e "$f" ] || [ -L "$f" ] || return 0
  mapfile -t v < <(jq -r 'select(type == "object") | [.id, .placed_by, .placed_at, .why]
    | select(all(.[]; type == "string" and length > 0 and (test("\n") | not))) | .[]' "$f" 2>/dev/null) || true
  if [ "${#v[@]}" -ne 4 ] || ! [[ ${v[0]} =~ ^[0-9a-f]{8}$ ]]; then
    _GWH_STATE=unreadable _GWH_ID=unreadable
    return 0
  fi
  _GWH_STATE=held _GWH_ID="${v[0]}" _GWH_BY="${v[1]}" _GWH_AT="${v[2]}" _GWH_WHY="${v[3]}"
}
# The hold in words, the same for the command, the page and doctor (after _gwh_read).
_gwh_words() {
  local by="$_GWH_BY" at
  if [ "$_GWH_STATE" = unreadable ]; then
    printf 'applying the gateway pools is on hold: the hold file %s cannot be read, so who placed it and why is not known, and it counts as a hold until it is lifted' "$(gateway_pools_hold_file)"
    return
  fi
  [ "$by" != owner ] || by="the owner"
  at="$(date -d "$_GWH_AT" '+%Y-%m-%d %H:%M %Z' 2>/dev/null)" || at="$_GWH_AT"
  printf 'applying the gateway pools is on hold: %s (placed by %s, %s). It stands until core, the owner or the plane'"'"'s lead lifts it' "$_GWH_WHY" "$by" "$at"
}
# For `cel gateway pools --json`: null, or {id, by, at, why, text}.
gateway_pools_hold_json() {
  _gwh_read
  [ "$_GWH_STATE" != none ] || { printf null; return 0; }
  jq -nc --arg id "$_GWH_ID" --arg by "$_GWH_BY" --arg at "$_GWH_AT" --arg why "$_GWH_WHY" --arg text "$(_gwh_words)" \
    '{id: $id, by: $by, at: $at, why: $why, text: $text} | map_values(if . == "" then null else . end)'
}

# THE GATE, under the apply's lock and before anything is changed. Args: <the id --despite-hold named, or "">. rc 0 when the apply may
# go on. Going past it says the reason first and is written down.
_gwh_gate() {
  local via=""
  _gwh_read
  if [ "$_GWH_STATE" = none ]; then
    [ -z "$1" ] || { _gwp_err "nothing applied: --despite-hold $1 names no hold, none stands - run it without"; return 1; }
    return 0
  fi
  if [ -z "$1" ]; then
    _gwp_err "nothing applied: $(_gwh_words). The owner alone can go past it, in his own shell: cel gateway pools --apply --despite-hold $_GWH_ID"
    return 1
  fi
  [ "$1" = "$_GWH_ID" ] || { _gwp_err "nothing applied: --despite-hold $1 is not the hold that stands ($_GWH_ID): $(_gwh_words)"; return 1; }
  via="$( (. "$_GWH_LIB/decide.sh" && _decide_via apply) 2>/dev/null)" || via=""
  [ "$via" = shell ] || { _gwp_err "nothing applied: only the owner goes past a hold, at a terminal in his own shell. $(_gwh_words)"; return 1; }
  _gwp_warn "$(_gwh_words)"
  _gwp_say "going past it, as the owner asked (--despite-hold $_GWH_ID)"
  _gwh_history despite "$_GWH_ID" owner "$_GWH_WHY"
}

_gwh_history() { # <event> <id> <by> <why>; a line that cannot be written is said, and fails nothing
  local line
  line="$(jq -nc --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg e "$1" --arg id "$2" --arg by "$3" --arg why "$4" \
    '{at: $at, event: $e, id: $id, by: $by, why: $why}')" \
    && { printf '%s\n' "$line" >>"$(gateway_state_dir)/pools-hold-history.jsonl"; } 2>/dev/null \
    || c_warn "the $1 line could not be written to the hold's history"
  return 0
}
# Who is asking, when he may place and lift a hold; dies otherwise. Prints core, owner or the lead's name.
_gwh_asker() { # <hold|lift>
  (
    . "$_GWH_LIB/update-hold.sh"
    _uh_who "$1"
    local lead; lead="$(_uh_plane_product)"
    case "$_UH_KIND" in
      core | owner) printf '%s' "$_UH_WHO"; exit 0 ;;
      agent) [ -z "$lead" ] || [ "$_UH_WHO" != "$lead-lead" ] || { printf '%s' "$_UH_WHO"; exit 0; } ;;
    esac
    c_err "cel gateway pools $1: only core, the owner and the plane's lead (${lead:-its product}-lead) may - this is ${_UH_WHO:-nobody cel knows (a script, a timer)}; nothing changed" >&2   # stdout is the answer
    exit 1
  )
}
_gwh_locked() { # <function> [args...]
  mkdir -p "$(gateway_state_dir)" || return 1
  ( flock -w 10 9 || exit 1; "$@" ) 9>>"$(gateway_state_dir)/pools-hold.lock"
}
_gwh_place_locked() { # <who> <why>
  local f tmp id event=placed
  f="$(gateway_pools_hold_file)"
  _gwh_read
  if [ "$_GWH_STATE" = none ]; then id="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  elif [ "$_GWH_STATE" = held ]; then id="$_GWH_ID" event=changed
  else c_err "cel gateway pools hold: $(_gwh_words) - lift it first; nothing changed"; return 2; fi
  tmp="$(mktemp "$f.XXXXXX")" || return 1
  jq -nc --arg id "$id" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg by "$1" --arg why "$2" \
    '{id: $id, placed_at: $at, placed_by: $by, why: $why}' >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
  _gwh_history "$event" "$id" "$1" "$2"
}
_gwh_lift_locked() { # <who>
  _gwh_read
  [ "$_GWH_STATE" != none ] || return 0
  rm -f "$(gateway_pools_hold_file)" || return 1
  _gwh_history lifted "$_GWH_ID" "$1" "$_GWH_WHY"
}

# cel gateway pools hold [--why "<reason>"]: with no reason it says what stands.
gateway_pools_hold() {
  local why="" who rc=0
  case "$#:${1:-}" in
    0:)
      _gwh_read
      if [ "$_GWH_STATE" = none ]; then printf 'no hold stands: the gateway pools may be applied\n'; else printf '%s\n' "$(_gwh_words)"; fi
      return 0 ;;
    2:--why) why="$2" ;;
    1:--why=*) why="${1#--why=}" ;;
    *) die "cel gateway pools hold: want --why \"<reason>\", or nothing to see the hold" ;;
  esac
  [[ "$why" =~ [^[:space:]] ]] || die "cel gateway pools hold: --why needs a reason; nothing changed"
  [[ "$why" != *$'\n'* ]] || die "cel gateway pools hold: a reason is one line; nothing changed"
  who="$(_gwh_asker hold)" || return 1
  _gwh_locked _gwh_place_locked "$who" "$why" || rc=$?
  [ "$rc" = 0 ] || { [ "$rc" = 2 ] || c_err "cel gateway pools hold: could not write $(gateway_pools_hold_file); nothing changed"; return 1; }
  _gwh_read
  c_ok "$(_gwh_words)"
  if gateway_pools_applied; then printf '  the pools are applied already: a save applies nothing until the hold is lifted, and cel gateway pools --undo works as ever\n'; fi
}
gateway_pools_lift() {
  local who
  [ $# -eq 0 ] || die "cel gateway pools lift: takes no arguments"
  _gwh_read
  [ "$_GWH_STATE" != none ] || { c_ok "no hold stands: nothing to lift"; return 0; }
  who="$(_gwh_asker lift)" || return 1
  _gwh_locked _gwh_lift_locked "$who" || { c_err "cel gateway pools lift: could not remove $(gateway_pools_hold_file); nothing changed"; return 1; }
  c_ok "the hold is lifted by $who: the gateway pools may be applied"
}
