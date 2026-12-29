# shellcheck shell=bash
# THE UPDATE HOLD (b293): a quiet period that `cel update` keeps itself, so nobody can install over it by forgetting it.
#
# One JSON file in the update folder, hold.json, written whole and renamed; beside it hold-history.jsonl (placed, changed,
# lifted, ended, despite). A hold has a reason and an end, and its end is at most seven days from when it is placed or
# changed. Past its end it is no hold: `cel update` reads an expired file as none, and the steward takes it down and tells
# each agent that may update, once (_update_hold_sweep). A file that is there and cannot be read is NOT "no hold": every
# update that would change something refuses it and says so.
#
# WHO places or changes one: core, the owner (a person's shell or the dashboard) and the lead of the product that owns the
# plane (<product>-lead). Who lifts one: whoever placed it, core and the owner. The test of who is asking is the one
# `cel decide` uses (lib/decide.sh _decide_via) and the one that says what an agent is (lib/identity.sh cel_agent_marked).
#
# NOT THE SAME AS update.hold, the box config key that pins single agent programs (lib/update.sh _update_held): that one
# leaves an agent alone, this one leaves the whole box alone.
[ -n "${_CEL_UPDATE_HOLD:-}" ] && return 0
_CEL_UPDATE_HOLD=1
_UH_LIB="${BASH_SOURCE[0]%/*}"
# shellcheck source=lib/common.sh
. "$_UH_LIB/common.sh"
# shellcheck source=lib/identity.sh
. "$_UH_LIB/identity.sh"
# shellcheck source=lib/workspace.sh
. "$_UH_LIB/workspace.sh"
# shellcheck source=lib/rt.sh
. "$_UH_LIB/rt.sh"   # cmd_inbox: the mailbox, through the Rust `cel inbox`

_UH_MAX_SECS=$((7 * 86400))
_UH_STATE=none _UH_ID="" _UH_BY="" _UH_AS="" _UH_WHY="" _UH_UNTIL="" _UH_EPOCH=0 _UH_WHO="" _UH_KIND=""
_UH_DESPITE=""

_update_dir() { printf '%s' "${CEL_UPDATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/update}"; }
_uh_file() { printf '%s/hold.json' "$(_update_dir)"; }
_uh_history_file() { printf '%s/hold-history.jsonl' "$(_update_dir)"; }

# The clock. The suite may set it (CEL_UPDATE_HOLD_NOW), as the runtime's skew clock may (lib/rt.sh _rt_now).
_uh_now() {
  if [[ ${CEL_UPDATE_HOLD_NOW:-} =~ ^[0-9]+$ ]] && cel_under_suite; then printf '%s' "$CEL_UPDATE_HOLD_NOW"; else date +%s; fi
}
# An end in the box's own zone, and how long that is from now, in words a person reads.
_uh_when() { date -d "@$1" '+%Y-%m-%d %H:%M %Z'; }
_uh_span() { # <seconds> -> "2 d 3 h", "4 h 20 min", "7 min"
  local s="$1" d h m
  [ "$s" -gt 0 ] || s=0
  d=$((s / 86400)); h=$((s % 86400 / 3600)); m=$((s % 3600 / 60))
  if [ "$d" -gt 0 ]; then printf '%d d %d h' "$d" "$h"
  elif [ "$h" -gt 0 ]; then printf '%d h %d min' "$h" "$m"
  else printf '%d min' "$m"; fi
}

# WHEN THE HOLD ENDS, read the way cel reads a time (lib/afk.sh _afk_parse_until): date(1) reads an ISO timestamp, a time of
# day or "tomorrow 07:30". `+<n>h` and `+<n>d` count from now. A bare HH:MM is the next such time: today while it is still
# ahead, else tomorrow. Anything date(1) cannot read is a refusal, never a guess.
_uh_parse_until() { # <text> -> epoch seconds
  local t="$1" now e n
  [ -n "$t" ] || return 1
  now="$(_uh_now)"
  case "$t" in
    # 10# reads the count as decimal: a leading zero is not octal (+010h is ten hours, +08h is eight)
    +[0-9]*[hH]) n="${t#+}"; n="${n%[hH]}"; [[ $n =~ ^[0-9]+$ ]] || return 1; printf '%s' $((now + 10#$n * 3600)) ;;
    +[0-9]*[dD]) n="${t#+}"; n="${n%[dD]}"; [[ $n =~ ^[0-9]+$ ]] || return 1; printf '%s' $((now + 10#$n * 86400)) ;;
    [0-9][0-9]:[0-9][0-9])
      e="$(date -d "$t" +%s 2>/dev/null)" || return 1
      [ "$e" -gt "$now" ] || e=$((e + 86400))
      printf '%s' "$e" ;;
    *) e="$(date -d "$t" +%s 2>/dev/null)" || return 1; printf '%s' "$e" ;;
  esac
}

# THE HOLD AS IT STANDS: _UH_STATE is none (no file), held, expired (its end has passed: no hold) or unreadable (a file
# that is there and is not a hold this build can read: never taken for none). A held or expired hold sets its fields.
_uh_read() {
  local f now
  local -a fields=()
  _UH_STATE=none _UH_ID="" _UH_BY="" _UH_AS="" _UH_WHY="" _UH_UNTIL="" _UH_EPOCH=0
  f="$(_uh_file)"
  [ -e "$f" ] || [ -L "$f" ] || return 0
  mapfile -t fields < <(jq -r 'select(type == "object")
      | select((.id | type) == "string" and (.placed_by | type) == "string" and (.until | type) == "string"
               and (.until_epoch | type) == "number")
      | (.id, .placed_by, (.placed_as // ""), (.why // ""), .until, (.until_epoch | tostring))' "$f" 2>/dev/null) || true
  if [ "${#fields[@]}" -ne 6 ] || ! [[ ${fields[0]} =~ ^[0-9a-f]{8}$ ]] || ! [[ ${fields[5]} =~ ^[0-9]+$ ]]; then
    _UH_STATE=unreadable; return 0
  fi
  _UH_ID="${fields[0]}" _UH_BY="${fields[1]}" _UH_AS="${fields[2]}" _UH_WHY="${fields[3]}"
  _UH_UNTIL="${fields[4]}" _UH_EPOCH="${fields[5]}"
  now="$(_uh_now)"
  if [ "$_UH_EPOCH" -le "$now" ]; then _UH_STATE=expired; else _UH_STATE=held; fi
}

# WHO IS ASKING, as cel tells it: core by its role, an agent by any mark of its launch (its mailbox name is the identity,
# as `cel inbox whoami` gives it), a person by _decide_via (a shell or the dashboard; a script or a timer is no one).
# Sets _UH_WHO (core, owner, or the agent's name) and _UH_KIND (core, owner, agent), or both empty.
_uh_who() { # <verb for cel decide's message>
  local kind=""
  _UH_WHO="" _UH_KIND=""
  if [ "$(cel_agent_role)" = core ]; then _UH_WHO=core _UH_KIND=core; return 0; fi
  if cel_agent_marked >/dev/null; then
    _UH_WHO="$(cmd_inbox whoami 2>/dev/null)" || _UH_WHO=""
    [ -z "$_UH_WHO" ] || _UH_KIND=agent
    return 0
  fi
  kind="$( (. "$_UH_LIB/decide.sh" && _decide_via "$1") 2>/dev/null)" || kind=""
  case "$kind" in shell | dashboard) _UH_WHO=owner _UH_KIND=owner ;; esac
}

# THE PLANE'S PRODUCT: the product that owns the repo this checkout is (its origin's name, as workspace.yaml names it), in
# the workspace the checkout is in, or else in the one registered workspace that has this repo under this address: the installed
# plane stands outside every workspace, and the workspace has a clone of its own. Two that have it are no answer, so nobody is
# taken for its lead. Nothing when no workspace on this box has it.
_uh_repo_address() { # <git url> -> host/path, the same for git@host:path, ssh:// and https://
  local u="$1"
  case "$u" in *://*) u="${u#*://}"; u="${u#*@}" ;; *@*:*) u="${u#*@}"; u="${u/://}" ;; *) return 0 ;; esac
  u="${u%/}"; printf '%s' "${u%.git}"
}
_uh_plane_ws() {
  local mine n d u found=""
  ws_of_checkout "$CEL_ROOT" 2>/dev/null && return 0
  mine="$(_uh_repo_address "$(git -C "$CEL_ROOT" remote get-url origin 2>/dev/null)")"
  [ -n "$mine" ] || return 1
  declare -F registry_names >/dev/null || . "${BASH_SOURCE[0]%/*}/registry.sh"
  while IFS= read -r n; do
    d="$(registry_path "$n" 2>/dev/null)"; [ -n "$d" ] && [ -f "$d/workspace.yaml" ] || continue
    while IFS= read -r u; do
      [ "$(_uh_repo_address "$u")" = "$mine" ] || continue
      [ -z "$found" ] || return 1
      found="$d"; break
    done < <(_yqr -r '(.repos // [])[] | .url // empty' "$d/workspace.yaml" 2>/dev/null)
  done < <(registry_names 2>/dev/null)
  [ -n "$found" ] && printf '%s' "$found"
}
_uh_plane_product() {
  local wsdir repo
  wsdir="$(_uh_plane_ws)" || return 0
  repo="$(git -C "$CEL_ROOT" remote get-url origin 2>/dev/null)" || return 0
  repo="${repo##*/}"; repo="${repo%.git}"
  [ -n "$repo" ] || return 0
  ws_product_of_repo "$wsdir" "$repo" 2>/dev/null || true
}
# A product's live lanes: its agents that are neither its orchestrator nor its lead (`cel agent list --json`).
_uh_lanes() { # <product>
  "$CEL_ROOT/bin/cel" agent list --json 2>/dev/null \
    | jq -r --arg p "$1" '.result.agents[]? | select(.product == $p and .name != ($p + "-orch") and .name != ($p + "-lead")) | .name' 2>/dev/null || true
}
# Who may update, to be told: core, the plane product's orchestrator, its lead and its lanes. One mailbox a line.
_uh_recipients() { # <product>
  printf 'root\n'
  [ -z "$1" ] && return 0
  printf '%s-orch\n%s-lead\n' "$1" "$1"
  _uh_lanes "$1"
}
# Told once to each: one mail per recipient, under a condition key that names the hold and the event, so the mail
# is never repeated on a later pass.
_uh_tell() { # <event key> <text>
  local prod ws r
  prod="$(_uh_plane_product)"
  ws="$(_uh_plane_ws)"; [ -z "$ws" ] || ws="$(ws_name "$ws" 2>/dev/null || true)"
  # Without the plane's workspace, the first registered one: the rule cel inbox files root's mail by, and the
  # one the steward names. Lanes and the orchestrator are refused without a name, so this one is always given.
  if [ -z "$ws" ]; then
    declare -F registry_names >/dev/null || . "${BASH_SOURCE[0]%/*}/registry.sh"
    ws="$(registry_names 2>/dev/null | head -n1 || true)"
  fi
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    CEL_SENT_BY_CEL=1 cmd_inbox send "$r" "$2" --from cel-update --kind status --fp "update-hold-$1" \
      ${ws:+--workspace "$ws"} >/dev/null 2>&1 \
      || c_warn "could not tell $r about the update hold - cel update --check shows it"
  done < <(_uh_recipients "$prod")
}

# THE LOCK AND THE WRITES. Every change to the hold, and to its history, runs under one lock, in a subshell of its own.
_uh_edit() { # <function> [args...]
  mkdir -p "$(_update_dir)" || return 1
  ( flock -w 10 9 || exit 1; "$@" ) 9>>"$(_update_dir)/hold.lock"
}
# The hold file, whole: written to a temp file, renamed over the old one. Never torn.
_uh_write() { # <json object>
  local f tmp
  f="$(_uh_file)"
  tmp="$(mktemp "$f.XXXXXX")" || return 1
  if printf '%s\n' "$1" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f"; then return 0; fi
  rm -f "$tmp"; return 1
}
# One line of history: <event> <id> <by> <why> <until> [an object of more fields].
# THE HISTORY NEVER FAILS A CHANGE. The hold file is what counts: once it is written the hold is in place, and a history line
# that cannot be written is said, not turned into "could not write hold.json".
_uh_history() {
  local line
  line="$(jq -nc --arg e "$1" --arg id "$2" --arg by "$3" --arg why "$4" --arg u "$5" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson x "${6:-"{}"}" \
    '{at: $at, event: $e, id: $id, by: $by, why: $why, until: $u} + $x')" \
    || { c_warn "the $1 line of the update hold history could not be built - the hold itself is as it says"; return 0; }
  ( printf '%s\n' "$line" >>"$(_uh_history_file)" ) 2>/dev/null \
    || c_warn "the $1 line could not be written to $(_uh_history_file) - the hold itself is in place; tell whoever keeps the history"
  return 0
}
_uh_new_id() { od -An -N4 -tx1 /dev/urandom | tr -d ' \n'; }

# WHAT A HOLD SAYS, in one line: its id, who placed it and why, and its end in the box's zone and from now.
_uh_by_name() { # <placed_by> -> how a person reads it
  case "$1" in owner) printf 'the owner' ;; core) printf 'core' ;; *) printf '%s' "$1" ;; esac
}
_uh_who_may_lift() { # the words for who can lift the held hold
  _uh_may_lift_words "$_UH_BY"
}
_uh_may_lift_words() { # <placed_by> -> who can lift a hold that person placed
  case "$1" in
    owner) printf 'the owner or core' ;;
    core) printf 'core or the owner' ;;
    *) printf '%s, core or the owner' "$1" ;;
  esac
}
_uh_describe() { # -> the held hold, in words (reads _UH_*)
  printf 'update hold %s, placed by %s, "%s", until %s (%s from now)' "$_UH_ID" "$(_uh_by_name "$_UH_BY")" "$_UH_WHY" \
    "$(_uh_when "$_UH_EPOCH")" "$(_uh_span $((_UH_EPOCH - $(_uh_now))))"
}

# THE GATE (cel update), on the line _update_parse read (_UPD_*; update.sh), before anything is written, fetched or logged.
# A pure look (--check, --check --agents) and a lone --rollback are not refused: they say what stands. Every other line that
# changes something - plain, --skip-agents, --restart-orchestrators, --channel, and the two a running update starts
# (--reconcile, --components) - is refused while a hold stands: the refusal is the last line, with who placed the hold, why,
# until when and who can lift it. The owner alone goes on, by `--despite <id>` that names the hold on a plain update, which
# then records itself (_uh_despite_record). The two children an update starts go on when the update was admitted
# (_UPD_ADMITTED, which the parent gave them). Returns 0 when the update may go on, 1 after the refusal.
_uh_gate() {
  _UH_DESPITE=""
  if [ "$_UPD_MODE" = check ] && [ "$_UPD_OTHER" = 0 ]; then return 0; fi
  if [ "$_UPD_MODE" = rollback ] && [ "$_UPD_NARGS" = 1 ]; then return 0; fi
  _uh_read
  case "$_UH_STATE" in
    unreadable)
      c_err "cel update: refused, nothing changed - the hold file $(_uh_file) is there but cannot be read or parsed, and a hold that cannot be read is never taken for an absent one; fix or remove it by hand (the owner), then rerun"
      return 1 ;;
    held) ;;
    *)
      if [ "$_UPD_HAVE_DESPITE" = 1 ]; then
        c_err "cel update: refused, nothing changed - --despite $_UPD_DESPITE names no hold: none stands"
        return 1
      fi
      return 0 ;;
  esac
  if [ "$_UPD_ADMITTED" = 1 ] && { [ "$_UPD_MODE" = components ] || [ "$_UPD_MODE" = reconcile ]; }; then return 0; fi
  if [ "$_UPD_HAVE_DESPITE" = 1 ]; then
    [ "$_UPD_DESPITE" = "$_UH_ID" ] \
      || { c_err "cel update: refused, nothing changed - --despite $_UPD_DESPITE names no hold: $(_uh_describe) is the one that stands"; return 1; }
    [ "$_UPD_MODE" = update ] \
      || { c_err "cel update: refused, nothing changed - --despite is for an update, not for $_UPD_MODE - $(_uh_describe); $(_uh_who_may_lift) can lift it (cel update lift)"; return 1; }
    _uh_who update
    if [ "$_UH_KIND" != owner ]; then
      c_err "cel update: refused, nothing changed - only the owner updates in spite of a hold, from his own shell or the dashboard - $(_uh_describe); $(_uh_who_may_lift) can lift it (cel update lift)"
      return 1
    fi
    _UH_DESPITE="$_UH_ID"
    return 0
  fi
  _uh_who update
  [ "$_UH_KIND" != owner ] || printf '  the owner can update in spite of it: cel update --despite %s\n' "$_UH_ID" >&2
  c_err "cel update: refused, nothing changed - $(_uh_describe); $(_uh_who_may_lift) can lift it (cel update lift)"
  return 1
}

# An update that goes on in spite of the hold is recorded, with the time and the versions, before the plane moves.
_uh_despite_locked() { # <id> <from> <to>
  _uh_history despite "$1" owner "" "" "$(jq -nc --arg f "$2" --arg t "$3" '{from: $f, to: $t}')"
}
_uh_despite_record() { # <to: the version or sha the update moves to>
  [ -n "$_UH_DESPITE" ] || return 0
  _uh_edit _uh_despite_locked "$_UH_DESPITE" "$(cel_build_line)" "$1" \
    || c_warn "the update in spite of hold $_UH_DESPITE could not be written to $(_uh_history_file)"
}

# cel update hold [--why <text> --until <when>]: shows the hold with no arguments; places one, or changes the one standing
# when the same person placed it.
_uh_hold_verb() {
  local why="" until_text="" have_why=0 have_until=0 until_e new_why new_until
  while [ $# -gt 0 ]; do
    case "$1" in
      --why) [ $# -ge 2 ] || die "cel update hold: --why needs a reason"; why="$2"; have_why=1; shift 2 ;;
      --until) [ $# -ge 2 ] || die "cel update hold: --until needs a time"; until_text="$2"; have_until=1; shift 2 ;;
      *) die "cel update hold: unknown argument '$1' (want --why <reason> --until <when>, or nothing to see the hold)" ;;
    esac
  done
  if [ "$have_why" = 0 ] && [ "$have_until" = 0 ]; then _uh_show; return; fi
  _uh_read
  [ "$_UH_STATE" != unreadable ] || die "cel update hold: the hold file $(_uh_file) cannot be read - fix or remove it by hand first; nothing changed"
  _uh_who hold
  local prod; prod="$(_uh_plane_product)"
  if [ "$_UH_KIND" = agent ] && [ -n "$prod" ] && [ "$_UH_WHO" = "$prod-lead" ]; then :
  elif [ "$_UH_KIND" = core ] || [ "$_UH_KIND" = owner ]; then :
  else
    die "cel update hold: only core, the owner and the plane's lead (${prod:-its product}-lead) place or change an update hold - this is ${_UH_WHO:-nobody cel knows (a script, a timer)}; nothing changed"
  fi
  [ "$have_why" = 0 ] || [ -n "$why" ] || die "cel update hold: --why needs a reason"
  [[ "$why" != *$'\n'* ]] || die "cel update hold: a reason is one line"
  if [ "$have_until" = 1 ]; then
    until_e="$(_uh_parse_until "$until_text")" \
      || die "cel update hold: cannot read '--until $until_text' as a time - say +<n>h, +<n>d, HH:MM or an ISO timestamp; nothing changed"
    [ "$until_e" -gt "$(_uh_now)" ] || die "cel update hold: --until $until_text is in the past - a hold ends after now; nothing changed"
    [ "$until_e" -le $(( $(_uh_now) + _UH_MAX_SECS )) ] \
      || die "cel update hold: --until $until_text is more than seven days off - a hold is at most seven days; nothing changed"
  fi
  if [ "$_UH_STATE" = held ]; then
    [ "$_UH_BY" = "$_UH_WHO" ] \
      || die "cel update hold: a hold already stands - $(_uh_describe); only the one who placed it may change it, and $(_uh_who_may_lift) can lift it (cel update lift). Nothing changed"
    new_why="$_UH_WHY"; [ "$have_why" = 0 ] || new_why="$why"
    new_until="$_UH_UNTIL"; [ "$have_until" = 0 ] || new_until="$(_uh_iso "$until_e")"
    _uh_edit _uh_change_locked "$new_why" "$new_until" "${until_e:-$_UH_EPOCH}" "$_UH_WHO" "$_UH_BY" \
      || die "cel update hold: could not write $(_uh_file); nothing changed"
    _uh_tell "$_UH_ID-changed-$(date +%s%N)" "update hold $_UH_ID changed by $_UH_WHO: $(_uh_by_name "$_UH_WHO") now holds cel update until $(_uh_when "${until_e:-$_UH_EPOCH}") ($new_why). cel update lift lifts it (who placed it, core or the owner)."
    c_ok "update hold $_UH_ID changed: until $(_uh_when "${until_e:-$_UH_EPOCH}") (about $(_uh_span $(( ${until_e:-$_UH_EPOCH} - $(_uh_now) )))), reason: $new_why"
    return 0
  fi
  [ "$have_why" = 1 ] || die "cel update hold: a hold needs a reason: --why <text> --until <when>; nothing changed"
  [ "$have_until" = 1 ] || die "cel update hold: a hold needs an end: --until <when> (+<n>h, +<n>d, HH:MM or an ISO timestamp); nothing changed"
  # an expired hold is taken down as the steward takes one down (ended, told once) before a new one takes its file
  [ "$_UH_STATE" != expired ] || _update_hold_sweep
  local id; id="$(_uh_new_id)"
  local placed=0
  _uh_edit _uh_place_locked "$id" "$why" "$until_e" "$_UH_WHO" "$_UH_KIND" || placed=$?
  case "$placed" in
    0) ;;
    2) return 1 ;; # the hold under the lock said why (_uh_place_locked)
    *) c_err "cel update hold: could not write $(_uh_file); nothing changed"; return 1 ;;
  esac
  _uh_tell "$id-placed" "update hold $id placed by $_UH_WHO: cel update is refused on this box until $(_uh_when "$until_e") ($why). cel update lift lifts it (who placed it, core or the owner); cel update hold shows it."
  c_ok "update hold $id placed: cel update is refused until $(_uh_when "$until_e") (about $(_uh_span $((until_e - $(_uh_now))))): $why"
  c_ok "who may lift it: $(_uh_may_lift_words "$_UH_WHO") (cel update lift)"
  # a running update reads the hold again before it moves the plane (_uh_move_refusal), so this says what it will do
  if [ -n "$(_rt_update_pids | head -n1)" ]; then
    printf '  a cel update is running now: if it has not moved the plane yet, it stops before it does; once it is past that point, it finishes\n'
  fi
  printf '  update.hold in the box config pins single agent programs and is not this hold; this is what keeps cel update off the box\n'
}
_uh_iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
_uh_place_locked() { # <id> <why> <epoch> <who> <kind>: 2 when the hold under the lock is not none (said here, nothing written)
  local obj
  # THE LOOK UNDER THE LOCK. The place we took the look at was made before this lock: a hold that landed since is the one that
  # stands, and it is refused as a hold that stood at the look is.
  _uh_read
  case "$_UH_STATE" in
    none) ;;
    held) c_err "cel update hold: a hold already stands - $(_uh_describe); only the one who placed it may change it, and $(_uh_who_may_lift) can lift it (cel update lift). Nothing changed"; return 2 ;;
    expired) c_err "cel update hold: the hold that stood has just run out - nothing changed; run cel update hold again"; return 2 ;;
    unreadable) c_err "cel update hold: the hold file $(_uh_file) cannot be read - fix or remove it by hand first; nothing changed"; return 2 ;;
  esac
  obj="$(jq -nc --arg id "$1" --arg why "$2" --arg u "$(_uh_iso "$3")" --argjson e "$3" --arg by "$4" --arg as "$5" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{id: $id, placed_at: $at, placed_by: $by, placed_as: $as, why: $why, until: $u, until_epoch: $e}')" || return 1
  _uh_write "$obj" || return 1
  _uh_history placed "$1" "$4" "$2" "$(_uh_iso "$3")"
}
_uh_change_locked() { # <why> <until iso> <epoch> <who> <placed_by>
  local obj cur
  _uh_read
  [ "$_UH_STATE" = held ] && [ "$_UH_BY" = "$5" ] || return 1
  cur="$(jq -c --arg why "$1" --arg u "$2" --argjson e "$3" --arg by "$4" '. + {why: $why, until: $u, until_epoch: $e, changed_by: $by}' "$(_uh_file)")" || return 1
  obj="$cur"
  _uh_write "$obj" || return 1
  _uh_history changed "$_UH_ID" "$4" "$1" "$2"
}

# cel update lift [--why <text>]: whoever placed the hold, core or the owner takes it down.
_uh_lift_verb() {
  local why="" have_why=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --why) [ $# -ge 2 ] || die "cel update lift: --why needs a reason"; why="$2"; have_why=1; shift 2 ;;
      *) die "cel update lift: unknown argument '$1' (want --why <reason>)" ;;
    esac
  done
  _uh_read
  case "$_UH_STATE" in
    none | expired) c_ok "no update hold stands - nothing to lift"; return 0 ;;
    unreadable) die "cel update lift: the hold file $(_uh_file) cannot be read - fix or remove it by hand; nothing changed" ;;
  esac
  _uh_who lift
  if [ "$_UH_KIND" != core ] && [ "$_UH_KIND" != owner ] && { [ "$_UH_KIND" != agent ] || [ "$_UH_WHO" != "$_UH_BY" ]; }; then
    die "cel update lift: only $(_uh_who_may_lift) lift $(_uh_describe) - this is ${_UH_WHO:-nobody cel knows}; nothing changed"
  fi
  local old="$_UH_ID" lrc=0
  _uh_edit _uh_lift_locked "$old" "$_UH_WHO" "$why" "$_UH_WHY" || lrc=$?
  case "$lrc" in
    0) ;;
    # nothing removed under the lock: the hold this lift named is gone, and no lift is told
    2) _uh_read
       if [ "$_UH_STATE" = held ]; then
         c_warn "update hold $old was not lifted: it is no longer the one that stands - $(_uh_describe) stands (cel update lift lifts it)"
         return 1
       fi
       c_ok "no update hold stands - nothing to lift"; return 0 ;;
    *) die "cel update lift: could not write $(_uh_file); nothing changed" ;;
  esac
  _uh_tell "$old-lifted" "update hold $old lifted by $_UH_WHO${why:+: $why}. cel update is open again on this box."
  c_ok "update hold $old lifted by $_UH_WHO - cel update is open again"
}
# 2 when nothing was removed (the hold changed since the look): the caller tells no lift
_uh_lift_locked() { # <id> <who> <why> <placed reason>
  _uh_read
  [ "$_UH_STATE" = held ] && [ "$_UH_ID" = "$1" ] || return 2
  rm -f "$(_uh_file)" || return 1
  _uh_history lifted "$1" "$2" "$3" "" "{\"placed_reason\": $(jq -nc --arg r "$4" '$r')}"
}

# cel update hold with no arguments: the hold that stands, the expired one as ended, or none; and the one line that says the
# box config's update.hold is another thing.
_uh_show() {
  _uh_read
  case "$_UH_STATE" in
    none) printf 'no update hold stands - cel update may run\n' ;;
    expired) printf 'no update hold stands (hold %s ended %s)\n' "$_UH_ID" "$(_uh_when "$_UH_EPOCH")" ;;
    unreadable) printf 'the hold file %s cannot be read: cel update is refused until it is fixed or removed by hand\n' "$(_uh_file)" ;;
    held)
      printf '%s\n' "$(_uh_describe)"
      printf '  it can be lifted by %s (cel update lift); the owner alone can update in spite of it: cel update --despite %s\n' \
        "$(_uh_who_may_lift)" "$_UH_ID" ;;
  esac
  printf '  update.hold in the box config pins single agent programs and is not this hold\n'
}
# cel update --check: the hold named before the rest, once.
_uh_check_line() {
  _uh_read
  case "$_UH_STATE" in
    held) c_warn "$(_uh_describe) - cel update is refused until then; $(_uh_who_may_lift) can lift it (cel update lift)" ;;
    unreadable) c_err "the hold file $(_uh_file) cannot be read - cel update is refused until it is fixed" ;;
  esac
  return 0
}
# --rollback goes on in spite of a hold (a repair), and says so.
_uh_rollback_line() {
  _uh_read
  case "$_UH_STATE" in
    held) c_warn "update hold: $(_uh_describe) stands - the rollback goes on, as a repair" ;;
    unreadable) c_warn "the hold file $(_uh_file) cannot be read - the rollback goes on, as a repair" ;;
  esac
  return 0
}
# cel version's one line, and cel doctor's: the hold that stands, or the file that cannot be read.
_uh_version_line() {
  _uh_read
  case "$_UH_STATE" in
    held) printf '%s - cel update lift (%s)\n' "$(_uh_describe)" "$(_uh_who_may_lift)" ;;
    unreadable) printf 'the hold file %s cannot be read - cel update is refused until it is fixed\n' "$(_uh_file)" ;;
  esac
  return 0
}
_uh_doctor_line() {
  local line
  line="$(_uh_version_line)"
  [ -z "$line" ] || c_warn "$line"
  return 0
}

# THE END, BY THE STEWARD (lib/steward.sh _steward_update_hold, one step of each tick). A hold past its end is taken down,
# its history says ended, and each agent that may update is told once. A quiet box spends nothing: no file, no work.
_update_hold_sweep() {
  local d f id
  # a box with no hold does no work here: the path is built without a subshell (_update_dir's default, as the steward's quiet pass counts forks)
  d="${CEL_UPDATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/update}"
  f="$d/hold.json"
  [ -e "$f" ] || [ -L "$f" ] || return 0
  _uh_read
  [ "$_UH_STATE" = expired ] || return 0
  id="$_UH_ID"
  local erc=0
  _uh_edit _uh_end_locked "$id" || erc=$?
  # nothing removed under the lock (a newer hold stands, or this one is gone): no "ended" is told
  [ "$erc" = 0 ] || return 0
  _uh_tell "$id-ended" "update hold $id has ended: cel update is open again on this box (it ran until $(_uh_when "$_UH_EPOCH"))."
  c_ok "update hold $id ended; told each agent that may update"
}
_uh_end_locked() { # <id>: the hold file goes, if it is still this hold and still expired; 2 when it removed nothing
  _uh_read
  [ "$_UH_STATE" = expired ] && [ "$_UH_ID" = "$1" ] || return 2
  _uh_history ended "$1" steward "" "$_UH_UNTIL" "{\"placed_reason\": $(jq -nc --arg r "$_UH_WHY" '$r')}"
  rm -f "$(_uh_file)"
}

# THE LAST LOOK BEFORE THE PLANE MOVES (update.sh _update_move, called under the switch lock, before the checkout moves). A hold
# that stands now, or a file that cannot be read, stops the update: nothing has moved, and what was fetched or built stays in
# place. An accepted --despite names THIS hold's id and goes on; another hold placed since stops it too. A rollback does not
# come here. After the move nothing stops an update: half an update is worse than a whole one. 0 when the move may go on.
_uh_move_refusal() {
  _uh_read
  case "$_UH_STATE" in
    none | expired) return 0 ;;
    held)
      if [ -n "$_UH_DESPITE" ] && [ "$_UH_DESPITE" = "$_UH_ID" ]; then return 0; fi
      c_err "cel update: refused, nothing changed - $(_uh_describe); $(_uh_who_may_lift) can lift it (cel update lift) - it was placed while this update ran, so the plane did not move; what was fetched or built stays in place"
      return 1 ;;
    *)
      c_err "cel update: refused, nothing changed - the hold file $(_uh_file) cannot be read or parsed; it was not so when this update began, so the plane did not move; what was fetched or built stays in place. Fix or remove it by hand (the owner), then rerun"
      return 1 ;;
  esac
}

# A ROLLBACK TO A BUILD THAT KNOWS NO HOLD (update.sh _update_rollback). A build with no lib/update-hold.sh never reads hold.json,
# so the next plain cel update of anybody would install over a hold that stands. A rollback still goes on under a hold (it is
# a repair), and says so: before the move each agent that may update is told once, by this code, which still knows the hold;
# and the output's last line says it again. 0 when a rollback to <commit> strands a hold; the hold is kept in _UH_STRAND_*.
_uh_rollback_strands() { # <commit>
  _uh_read
  case "$_UH_STATE" in held | unreadable) ;; *) return 1 ;; esac
  git -C "$CEL_ROOT" cat-file -e "$1:lib/update-hold.sh" 2>/dev/null && return 1
  _UH_STRAND_STATE="$_UH_STATE" _UH_STRAND_ID="$_UH_ID" _UH_STRAND_EPOCH="$_UH_EPOCH"
  return 0
}
_uh_rollback_strand_mail() { # before the move: told once to each agent that may update (fingerprint update-hold-<id>-rollback)
  if [ "$_UH_STRAND_STATE" = held ]; then
    _uh_tell "$_UH_STRAND_ID-rollback" "hold $_UH_STRAND_ID is no longer kept by cel, because the box goes back to a build that knows no holds: do not run cel update until $(_uh_when "$_UH_STRAND_EPOCH"), whatever it says."
  else
    _uh_tell "unreadable-rollback" "the update hold file $(_uh_file) cannot be read, and the box goes back to a build that knows no holds: do not run cel update until it is fixed by hand, whatever it says."
  fi
}
_uh_rollback_last_line() { # after the move: the rollback's own last line, after "rolled back to"
  if [ "$_UH_STRAND_STATE" = held ]; then
    c_warn "update hold $_UH_STRAND_ID is no longer kept by cel, because the box is at a build that knows no holds: do not run cel update until $(_uh_when "$_UH_STRAND_EPOCH"), whatever it says"
  else
    c_warn "the update hold file $(_uh_file) cannot be read, and the box is at a build that knows no holds: do not run cel update until it is fixed by hand, whatever it says"
  fi
}

# cel setup installs the runtime of the checkout when the installed one is another commit (lib/install.sh setup_runtime).
# Under a hold that is an install of another version, and it is refused; a runtime that already is the checkout's is not.
_uh_install_refused() { # -> 0 when a hold stands and no other version may be installed (says why)
  _uh_read
  case "$_UH_STATE" in
    held) c_err "cel setup: the runtime is not installed while an update hold stands - $(_uh_describe); nothing installed (cel update lift lifts it)"; return 0 ;;
    unreadable) c_err "cel setup: the hold file $(_uh_file) cannot be read - the runtime is not installed until it is fixed"; return 0 ;;
  esac
  return 1
}
