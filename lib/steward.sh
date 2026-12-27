# shellcheck shell=bash
# cel steward's bash half. The tick itself is Rust (rust/crates/cel-steward,
# docs/background-services.md); it runs one bash shell with this file
# sourced and asks it, by name, for what has no Rust step yet: the steps
# lib/steward-legacy.sh holds, the risk checkpoint's labels, the run engine,
# `cel steward --install`, and the helpers the native steps still call -
# the state file's due and stamp gates, a PR nudge, the held decisions, the
# owner cards, herdr's panes and the launches tests replace.
[ -n "${_CEL_STEWARD:-}" ] && return 0
_CEL_STEWARD=1
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/box.sh
. "${BASH_SOURCE[0]%/*}/box.sh"
# shellcheck source=lib/pages.sh
. "${BASH_SOURCE[0]%/*}/pages.sh"
# shellcheck source=lib/dash.sh
. "${BASH_SOURCE[0]%/*}/dash.sh"
# shellcheck source=lib/rt.sh
. "${BASH_SOURCE[0]%/*}/rt.sh"   # cmd_inbox: mail, through the Rust `cel inbox`
# shellcheck source=lib/update-hold.sh
. "${BASH_SOURCE[0]%/*}/update-hold.sh" # _update_hold_sweep: a hold past its end is taken down and told once
# shellcheck source=lib/run.sh
. "${BASH_SOURCE[0]%/*}/run.sh"
# shellcheck source=lib/memory.sh
. "${BASH_SOURCE[0]%/*}/memory.sh"
# shellcheck source=lib/orphans.sh
. "${BASH_SOURCE[0]%/*}/orphans.sh"
# shellcheck source=lib/services.sh
# shellcheck source=lib/serve.sh
. "${BASH_SOURCE[0]%/*}/serve.sh"
. "${BASH_SOURCE[0]%/*}/services.sh"

# Overridable so the pane sweeps can be driven against a stub herdr.
_STEWARD_HERDR="${CEL_STEWARD_HERDR:-herdr}"
_STEWARD_STATE="${CEL_STEWARD_STATE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/steward-state}"
_STEWARD_WINDOW="${CEL_STEWARD_WINDOW:-14400}"   # repeat-nudge window, seconds
# How long root's escalations may sit unread before the native root_unread
# step (rust/crates/cel-steward/src/steps/mailbox.rs) says so; it reads this
# from the bridge shell.
_STEWARD_ROOT_UNREAD_SECS="${CEL_ROOT_UNREAD_SECS:-3600}"

# ONE WRITER AT A TIME, AND NEVER A TORN FILE. Every rewrite of a steward state
# file goes through here: under the file's own lock, <fn> reads the current
# content on stdin and prints the new content, which is published through a
# unique temp file in the same directory and a rename. A non-zero <fn> leaves
# the file as it was and is the return status, so a check and its record (is
# this key due?) are one step that no other writer can get between.
#
# A writer killed between its temp file and the rename leaves the temp behind,
# so each edit first sweeps this file's own leftovers: mktemp's names, and the
# fixed `.tmp` / `.tmp.<pid>` names older code used. Only ones an hour old -
# an edit takes milliseconds - and never a sibling state or lock file.
_steward_state_edit() { # <file> <fn> [args...]
  local f="$1" rc=0 an='[A-Za-z0-9]'; shift
  mkdir -p "$(dirname "$f")" && touch "$f" || return 1
  (
    if have flock; then flock 9 || exit 1; fi
    base="$(basename "$f")"
    find "$(dirname "$f")" -maxdepth 1 -type f -mmin +60 \
      \( -name "$base.$an$an$an$an$an$an" -o -name "$base.tmp" -o -name "$base.tmp.[0-9]*" \) \
      ! -name "$base.lock" -delete 2>/dev/null || true
    tmp="$(mktemp "$f.XXXXXX")" || exit 1
    chmod --reference="$f" "$tmp" 2>/dev/null || true
    "$@" < "$f" > "$tmp" || { st=$?; rm -f "$tmp"; exit "$st"; }
    mv -f "$tmp" "$f" || { rm -f "$tmp"; exit 1; }
  ) 9>>"$f.lock" || rc=$?
  return "$rc"
}

# The edits, each a filter from the old content to the new. A record is one
# line: "<key> <value...>".
_steward_state_due() { # <key> <now> <window>: record now, or fail inside the window
  awk -v k="$1" -v now="$2" -v w="$3" '
    $1 == k { t = $2; next } { print }
    END { if (now - (t + 0) < w) exit 1; print k, now }'
}
_steward_state_set() { # <key> <value...>: replace the record
  local k="$1"; shift
  awk -v k="$k" -v line="$k $*" '$1 != k { print } END { print line }'
}
_steward_state_drop() { # <key>: remove the record
  awk -v k="$1" '$1 != k'
}

# True (and records the nudge) when this key has not been nudged inside the
# window. Keys carry no spaces: "owner/repo#1".
# A key recorded inside its window is not due, and its record is not rewritten:
# read with bash's own builtins, this answers with no process at all, where the
# edit below starts find, mktemp, awk and mv to say the same. Only a plain whole
# time and window are read here; anything else is left to the edit, which reads
# them as awk does. The answer is the edit's: the last record of the key decides.
_steward_due_recorded() { # <key> <now> <window>: 0 when the key is recorded inside the window
  local name val t="" found=0
  [[ "$2" =~ ^[0-9]+$ && "$3" =~ ^[0-9]+$ ]] || return 1
  [ -r "$_STEWARD_STATE" ] || return 1
  while read -r name val _ || [ -n "$name" ]; do
    if [ "$name" = "$1" ]; then t="$val"; found=1; fi
  done < "$_STEWARD_STATE"
  [ "$found" = 1 ] && [[ "$t" =~ ^[0-9]+$ ]] || return 1
  (( $2 - t < $3 ))
}
_steward_due() { # <key>
  local now
  printf -v now '%(%s)T' -1
  _steward_due_recorded "$1" "$now" "$_STEWARD_WINDOW" && return 1
  _steward_state_edit "$_STEWARD_STATE" _steward_state_due "$1" "$(date +%s)" "$_STEWARD_WINDOW"
}

# Every pane herdr can see, one per line. Empty means herdr did not answer,
# and the caller must treat that as no evidence rather than as a dead box.
_steward_panes() {
  local ids w
  ids="$("$_STEWARD_HERDR" workspace list 2>/dev/null \
    | jq -r '.result.workspaces[]?.workspace_id // empty' 2>/dev/null || true)"
  if [ -n "$ids" ]; then
    for w in $ids; do
      "$_STEWARD_HERDR" pane list --workspace "$w" 2>/dev/null \
        | jq -r '.result.panes[]?.pane_id // empty' 2>/dev/null || true
    done
  fi
}

_steward_mail() { # <mailbox> <workspace> <key> <message> - sent now, no window; 1 when the send failed
  local kind=status
  case "$3" in *-blocked) kind=blocked ;; esac
  if cmd_inbox send "$1" "$4" --from steward --workspace "$2" --kind "$kind" >/dev/null 2>&1; then
    c_ok "mailed $1: $4"
  else
    c_warn "wanted to mail $1 (inbox send failed): $4"
    return 1
  fi
}

# A PR'S NUDGE GOES TO WHOEVER OWNS THE REPO'S PRS (ws_repo_pr_owner,
# lib/workspace.sh): the product's agent, or the lane a repo declares
# (repos[].lane). Every per-PR nudge of the review and solo sweeps comes
# through here - and none goes out, or is recorded, while an open owner
# decision links the PR (_steward_pr_held).
#
# A LANE THAT IS NOT RUNNING HANDS IT BACK. Mail to a lane nobody runs would
# sit unread, so the nudge goes to the product's agent instead - and the
# first one for each head says why (the lane, that it is not running, how to
# start it), so the re-route is never silent and never repeated for a head.
# The note counts as said only once a send carrying it succeeded: a failed
# send leaves it owed to the next nudge for that head.
# Running is run_lane_running (lib/run.sh). A roster that could not be read
# proves nothing: the lane's mailbox, which keeps the mail until it starts.
_steward_pr_nudge() { # <wsdir> <ws> <repo> <pr> <head> <agents-json> <key> <message>
  local wsdir="$1" ws="$2" repo="$3" pr="$4" head="$5" agents="$6" key="$7" msg="$8"
  local owner lane product note="" rc=0
  _steward_pr_held "$ws" "$wsdir" "$repo" "$pr" && return 0
  _steward_due "$key" || return 0
  owner="$(ws_repo_pr_owner "$wsdir" "$repo")"
  lane="$(ws_repo_lane "$wsdir" "$repo")"
  if [ -n "$lane" ]; then
    product="$(ws_product_of_repo "$wsdir" "$repo")"
    run_lane_running "$wsdir" "$product" "$lane" "$agents" || rc=$?
    if [ "$rc" = 1 ]; then
      note="lane-down-$ws-$repo-$pr-${head:0:12}"
      if _steward_state_has "$note"; then
        note=""
      else
        msg="$msg [$repo#$pr is lane $owner's (repos[].lane), and $owner is not running, so its PR nudges come to you: start it (cel agent start solo --product $product --lane $lane) or act on it yourself. Said once per head.]"
      fi
      owner="$product-orch"
    fi
  fi
  _steward_mail "$owner" "$ws" "$key" "$msg" || return 0
  [ -z "$note" ] || _STEWARD_WINDOW=999999999 _steward_due "$note" || true
}

# A failed steward launch says its LAST LINE on the tick's stderr and nothing
# else: a refusal ends with its reason and its fix (lib/run.sh
# _run_box_login_refuse), so the tick says why an agent did not start or restart.
_steward_launch_quiet() { # <cel agent start arguments...>
  local out rc=0
  out="$(cel agent start "$@" 2>&1)" || rc=$?
  [ "$rc" = 0 ] || [ -z "$out" ] || printf '%s\n' "$(tail -n 1 <<<"$out")" >&2
  return "$rc"
}

# Starting an orchestrator is MECHANICAL, so the steward does it rather than
# root. Root started them by hand and produced duplicate panes bound to
# hand-made workspaces nobody could tell apart; a product declaring
# `orchestrator: auto` is a standing instruction to have one, which is the
# same shape as "this workspace declares a dashboard port".
#
# The launch is its own function so tests can replace it: calling `cel agent start`
# for real would open a pane on the live box.
_steward_launch_orch() { # <product> <workspace>
  _steward_launch_quiet orchestrator --product "$1" --workspace "$2"
}

# AN ALERT THE OWNER ALREADY HOLDS A CARD FOR IS NOT AN ALERT. An orchestrator
# that will not start because it waits on an owner answer (a profile only the
# owner may reroute) was re-raised to root every half hour for days beside
# the open `cel decide` card that already asked the owner.
# A card carries no structured link to an agent - only to PRs (`--pr`) - so
# the link is what the asker wrote, and it is read narrowly: an open card in
# the same workspace whose title or blocks names the agent as a name of its
# own (`widget-orch`, but not `big-widget-orch` or `widget-orchestrator`), or
# names the product's own agent - the product as a name of its own followed
# directly by "orch", "orchestrator" or "solo agent" ("Restore Widget solo
# agent ..."). "Widget lane builder agent" names another agent of the
# product, and `widget-lane-orch` another agent altogether: neither matches.
# Names are matched literally, never as patterns. A routine notice (cel
# decide notice) asks the owner nothing, so it holds no alert. A card the owner
# put off (cel decide defer) still covers its agent: he chose to look later, so
# alerting and nudging about the same thing meanwhile would undo the deferral.
_steward_owner_card() { # <ws> <agent> <product> -> "<id>\t<title>" or nothing
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  _DECIDE_DEFERRED=with decide_open_json "$1" | jq -r --arg a "$2" --arg p "$3" '
    def literal: ascii_downcase | gsub("(?<c>[.*+?^$()\\[\\]{}|\\\\])"; "\\\(.c)");
    ("(^|[^a-z0-9-])" + ($a | literal) + "($|[^a-z0-9-])") as $agent
    | ("(^|[^a-z0-9-])" + ($p | literal) + "\\s+(orch|orchestrator|solo\\s+agent)($|[^a-z0-9-])") as $main
    | select(.routine != true)
    | select([(.title // ""), (.blocks // "")] | map(ascii_downcase) | any(test($agent) or test($main)))
    | [.id, .title] | @tsv' 2>/dev/null | head -n1
}

# A PRODUCT'S LEAD IS KEPT UP beside its product's agent by the native
# orchestrators step (rust/crates/cel-steward/src/steps/orch.rs). Its launch
# is its own function so tests can replace it.
_steward_launch_lead() { # <product> <workspace>
  _steward_launch_quiet lead --product "$1" --workspace "$2"
}

# A resumed orchestrator or solo lane without the canonical launch contract (a
# bare `omp --resume=<file>` after a herdr restart) cannot receive inbox
# hooks; one whose hook is loaded but whose `cel inbox watch --parent` child
# is gone (deaf) cannot either. Restart it through `cel agent start --restart` only
# when its composer is provably empty - losing a typed draft is worse than a
# missed wake; otherwise root is told, once.
#
# Its own functions so tests can replace them: a real restart opens a pane.
_steward_restart_orch() { # <product> <workspace> [lane]
  if [ -n "${3:-}" ]; then
    _steward_launch_quiet solo --product "$1" --lane "$3" --workspace "$2" --restart
  else
    _steward_launch_quiet orchestrator --product "$1" --workspace "$2" --restart
  fi
}

# WAITING ON THE OWNER HOLDS EVERY NUDGE. A PR linked to an open owner
# decision with `cel decide ask --pr <repo>#<n>` is blocked on the owner, not
# on its agent: no steward nudge about it - approved/land it, changes, red,
# no ticket, any per-PR one - goes out while the question is open, and none
# is recorded, so the first tick after it is answered or withdrawn nudges as
# usual. Every per-PR nudge comes through _steward_pr_nudge, which asks
# _steward_pr_held; a sweep may ask it earlier to save a forge call.
# Only the explicit link counts: free text naming "#7" is too loose to
# identify a PR. A link from ANY workspace's open decision counts, matched on
# the repo's identity (_steward_repo_id), never on a nickname.
#
# ONE READ PER TICK: the tick loads every open decision once
# (_steward_held_prs_load, in its own shell so the sweeps' subshells inherit
# it) and sets _STEWARD_HELD_REUSE=1; without the flag every ask reads afresh.
declare -gA _STEWARD_HELD=()
_STEWARD_HELD_READ=0

# A repo's identity, `owner/name` lower-cased, from any form `--pr` accepts:
# a declared name (through <ws>'s url for it), owner/name[.git], or a remote
# url - scp, ssh or http(s), GitHub or Forgejo. The forge host is not part of
# it: `--pr owner/name#n` names none. A bare name <ws> declares no url for is
# that workspace's own, `<ws>:<name>`, and matches nothing elsewhere.
_steward_repo_id() { # <ws> <wsdir-or-empty> <repo as written> -> identity
  local ws="$1" wsdir="$2" r="$3" url=""
  if [[ "$r" != */* && "$r" != *:* ]]; then
    [ -z "$wsdir" ] || url="$(ws_repo_get "$wsdir" "$r" url 2>/dev/null || true)"
    [ -n "$url" ] || { printf '%s:%s' "$ws" "${r,,}"; return 0; }
    r="$url"
  fi
  if [[ "$r" =~ ^[A-Za-z][A-Za-z0-9+.-]*://([^/@]*@)?[^/]+/(.*)$ ]]; then
    r="${BASH_REMATCH[2]}"
  elif [[ "$r" =~ ^[^/@:]+@[^/:]+:(.*)$ ]]; then
    r="${BASH_REMATCH[1]}"
  fi
  r="${r%/}"; r="${r%.git}"
  printf '%s' "${r,,}"
}

# Every PR an open owner decision links, in any workspace with a mailbox, as
# `<identity>#<n>` keys of _STEWARD_HELD.
_steward_held_prs_load() {
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  local ws ref repo num wsdir id key
  # ASKED ONCE, NOT ONCE PER PR (b281 part 6): a workspace's folder and each of its repos' identities are read once for
  # the whole load, however many decided PRs name them. Both answers are what the read would give again in this pass.
  local -A wsdirs=() ids=()
  _STEWARD_HELD=()
  while IFS=$'\t' read -r ws ref; do
    [[ "$ref" =~ ^(.+)#([0-9]+)$ ]] || continue
    repo="${BASH_REMATCH[1]}" num="$((10#${BASH_REMATCH[2]}))"
    if [ -z "${wsdirs[$ws]+set}" ]; then
      wsdir="$(registry_path "$ws" 2>/dev/null)" && [ -f "$wsdir/workspace.yaml" ] || wsdir=""
      wsdirs["$ws"]="$wsdir"
    fi
    wsdir="${wsdirs[$ws]}"
    key="$ws"$'\x1f'"$repo"
    if [ -z "${ids[$key]+set}" ]; then ids["$key"]="$(_steward_repo_id "$ws" "$wsdir" "$repo")"; fi
    id="${ids[$key]}"
    _STEWARD_HELD["$id#$num"]="$ws"
  done < <(_DECIDE_DEFERRED=with decide_all_json 2>/dev/null | jq -r '.workspace as $w | .prs[]?.ref | strings | [$w, .] | @tsv' 2>/dev/null || true)
  _STEWARD_HELD_READ=1
}

_steward_pr_held() { # <ws> <wsdir> <repo> <pr>
  [ "${_STEWARD_HELD_REUSE:-0}" = 1 ] && [ "$_STEWARD_HELD_READ" = 1 ] || _steward_held_prs_load
  [ -n "${_STEWARD_HELD["$(_steward_repo_id "$1" "$2" "$3")#$4"]+set}" ]
}

# A read-only look at the steward's state, for a check that must come BEFORE
# a forge call: is the key recorded at all?
_steward_state_has() { # <key>
  local name
  [ -r "$_STEWARD_STATE" ] || return 1
  while read -r name _ || [ -n "$name" ]; do
    [ "$name" = "$1" ] && return 0
  done < "$_STEWARD_STATE"
  return 1
}

_STEWARD_UNIT="cel-steward"
# shellcheck source=lib/steward_timer.sh
. "${BASH_SOURCE[0]%/*}/steward_timer.sh"   # steward_timer_unit
_steward_unit_dir() { printf '%s' "${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}"; }
# `cel steward --install` - the thing that actually makes the steward proactive.
#
# Every trigger the steward owns (a Linear ticket moved into the workspace's
# trigger state, a stalled review, a mailbox nobody is draining, a dashboard
# that fell over) is documented as "the steward notices", and none of it
# happens unless something runs a tick.
#
# A systemd USER TIMER rather than a herdr pane running `while true`, because
# the steward's whole job is to be running when nobody is watching. A pane
# loop dies with the herdr session and takes the watcher with it silently.
# The timer survives logout and reboot, and `journalctl --user -u cel-steward`
# keeps the history. gc, and the risk checkpoint's labels, get a timer of their own
# beside it, at the same interval (the labels' is CEL_STEWARD_CHECKPOINT_LABELS_SECS)
# (lib/steward_timer.sh): gc used to run first in every tick, and every other step waited behind it.
_steward_install() { # [--interval MIN] [--remove]
  local mins=5 remove=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --interval) mins="$2"; shift 2 ;;
      --remove)   remove=1; shift ;;
      *) die "cel steward --install: unknown argument '$1'" ;;
    esac
  done
  have systemctl || die "cel steward --install: systemd --user is required (on a box without it, run 'cel steward' from cron or a supervised loop)"
  # The units name this checkout's cel and outlive it: only the installed
  # plane writes them (lib/common.sh), and under the suite only a fixture dir.
  cel_box_units_writable \
    || die "cel steward --install: $(cel_box_units_refusal "the steward unit") - run it as the installed cel"
  local d; d="$(_steward_unit_dir)"; mkdir -p "$d"

  if [ "$remove" -eq 1 ]; then
    systemctl --user disable --now "$_STEWARD_UNIT.timer" >/dev/null 2>&1 || true
    systemctl --user disable --now "$STEWARD_GC_UNIT.timer" >/dev/null 2>&1 || true
    systemctl --user disable --now "$STEWARD_LABELS_UNIT.timer" >/dev/null 2>&1 || true
    systemctl --user disable --now "$STEWARD_BOTS_UNIT.timer" >/dev/null 2>&1 || true
    rm -f "$d/$_STEWARD_UNIT.service" "$d/$_STEWARD_UNIT.timer" "$d/$STEWARD_FAILED_UNIT.service" \
      "$d/$STEWARD_GC_UNIT.service" "$d/$STEWARD_GC_UNIT.timer" "$d/$STEWARD_GC_FAILED_UNIT.service" \
      "$d/$STEWARD_LABELS_UNIT.service" "$d/$STEWARD_LABELS_UNIT.timer" "$d/$STEWARD_LABELS_FAILED_UNIT.service" \
      "$d/$STEWARD_BOTS_UNIT.service" "$d/$STEWARD_BOTS_UNIT.timer" "$d/$STEWARD_BOTS_FAILED_UNIT.service"
    systemctl --user daemon-reload >/dev/null 2>&1 || true
    c_ok "removed the $_STEWARD_UNIT timers (the tick's, gc's, the labels' and the bots')"
    return 0
  fi

  # the tick's service, and the one that counts its failures (lib/steward_timer.sh)
  steward_service_unit > "$d/$_STEWARD_UNIT.service"
  steward_failed_unit > "$d/$STEWARD_FAILED_UNIT.service"

  steward_timer_unit "$mins" > "$d/$_STEWARD_UNIT.timer"

  # gc's own, as often as the tick, between ticks
  steward_gc_service_unit > "$d/$STEWARD_GC_UNIT.service"
  steward_gc_failed_unit > "$d/$STEWARD_GC_FAILED_UNIT.service"
  steward_gc_timer_unit "$mins" > "$d/$STEWARD_GC_UNIT.timer"
  # the risk checkpoint's labels, on their own timer (lib/steward_timer.sh)
  steward_labels_service_unit > "$d/$STEWARD_LABELS_UNIT.service"
  steward_labels_failed_unit > "$d/$STEWARD_LABELS_FAILED_UNIT.service"
  steward_labels_timer_unit "$(steward_labels_secs)" > "$d/$STEWARD_LABELS_UNIT.timer"
  # the bots' pass, every minute, on its own timer and never under the tick's claim (lib/steward_timer.sh)
  steward_bots_service_unit > "$d/$STEWARD_BOTS_UNIT.service"
  steward_bots_failed_unit > "$d/$STEWARD_BOTS_FAILED_UNIT.service"
  steward_bots_timer_unit > "$d/$STEWARD_BOTS_UNIT.timer"

  systemctl --user daemon-reload || die "cel steward --install: systemctl daemon-reload failed"
  systemctl --user enable --now "$_STEWARD_UNIT.timer" \
    || die "cel steward --install: could not enable $_STEWARD_UNIT.timer"
  c_ok "steward timer installed - every ${mins}m (systemctl --user list-timers | grep $_STEWARD_UNIT)"
  # Not started, gc stays in the tick (cel-steward Gate::GcHere): nothing is
  # lost, it only keeps the tick long.
  if systemctl --user enable --now "$STEWARD_GC_UNIT.timer"; then
    c_ok "gc timer installed - every ${mins}m, between ticks ($STEWARD_GC_UNIT.timer)"
  else
    c_warn "gc's own timer did not start - each tick runs gc until it does (systemctl --user status $STEWARD_GC_UNIT.timer)"
  fi
  if systemctl --user enable --now "$STEWARD_LABELS_UNIT.timer"; then
    c_ok "labels timer installed - every $(steward_labels_secs)s, between ticks ($STEWARD_LABELS_UNIT.timer)"
  else
    c_warn "the labels' own timer did not start - each tick runs them until it does (systemctl --user status $STEWARD_LABELS_UNIT.timer)"
  fi
  # Only bots the owner turned on run; with none, a pass reads the bots folder and ends.
  if systemctl --user enable --now "$STEWARD_BOTS_UNIT.timer"; then
    c_ok "bots timer installed - every minute, apart from the tick ($STEWARD_BOTS_UNIT.timer)"
  else
    c_warn "the bots' timer did not start - no bot runs on its own until it does (systemctl --user status $STEWARD_BOTS_UNIT.timer)"
  fi
  # Without lingering the timer stops when the last session closes, which
  # would reproduce the pane-loop failure this exists to avoid.
  if ! loginctl show-user "$USER" -p Linger 2>/dev/null | grep -q 'Linger=yes'; then
    c_warn "user lingering is off - the timer stops when you log out. Enable with: sudo loginctl enable-linger $USER"
  fi
}

# THE RISK CHECKPOINT'S LABELS (lib/checkpoint.sh checkpoint_label_tick), for
# every workspace with a checkpoint record: what happened to each call, the
# owner's answers read back as labels, a replay of the labelled calls when
# the rules changed, and once a day per product one card asking him to
# confirm yesterday's calls (and any reverted since a card). Hourly
# (CEL_STEWARD_CHECKPOINT_LABELS_SECS; its own timer when one is installed,
# lib/steward_timer.sh), within one time budget for every
# workspace together (CEL_CHECKPOINT_LABELS_BUDGET, default 120s); best effort
# - what it cannot read now it reads next time, so it never ends the tick. It
# merges, closes and holds nothing.
_steward_checkpoint_labels() {
  (
    # shellcheck source=lib/checkpoint.sh
    . "${BASH_SOURCE[0]%/*}/checkpoint.sh"
    local ws wsdir
    local -a dirs=()
    for ws in $(registry_names 2>/dev/null); do
      wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
      [ -d "$(checkpoint_dir "$wsdir")" ] || continue
      dirs+=("$wsdir")
    done
    # Every workspace is labelled first, then the open cards' blanks are filled in on the time
    # labelling leaves (checkpoint_label_all): one workspace's labelling cannot starve another's.
    checkpoint_label_all "$(checkpoint_labels_deadline)" "${dirs[@]}" \
      || c_warn "steward: the risk checkpoint's labelling did not finish - it runs again next time"
  ) || true
}

# THE RUN ENGINE (docs/pipelines.md "Moving runs", "Running steps",
# "Recurring jobs"), for every workspace with run records or pipelines:
# first the runs A2A tasks that name a product ask for are started (`cel a2a
# start-runs`, docs/a2a.md "A task for a product is a run"), so this pass
# takes them on; then `cel pipeline tick` in each, one pass over every run
# under its own lock - its step run by its kind and its handover checked,
# moved by its pipeline's rules, parked at its limits, halted when its
# record has problems, each waiting or halted run with one card - and then
# over its pipelines' recurring jobs, each trigger a job in a fresh session
# of its long-lived agent. Then the box's dispatcher (`cel shared tick`,
# docs/shared-agents.md "How a job runs"), once for the whole box: each
# shared agent's jobs, which those passes queued, launched in their
# products' turns. Its pass keeps to its own 20 seconds - no lock is waited
# for past them - and is stopped at 60 (a launch or a read already begun may
# take its 30 past the cap). Best effort: what it cannot do now it does next
# tick, so it never ends the tick.
# A WORKSPACE WITH NOTHING TO TICK IS NOT TICKED (b281 part 6): `cel pipeline tick` reads the runs folder's
# runs, and with none in it (and no pipelines folder, whose recurring jobs are time-based) it does nothing and
# says nothing. _steward_pipeline_work asks that from the directory listing alone, with no process started.
_steward_pipeline_work() { # <wsdir>: 0 when the workspace has a pipelines folder, or any entry in its runs folder
  local d="$1"
  [ -d "$d/.cel/pipelines" ] && return 0
  [ -d "$d/.cel/runs" ] || return 1
  # a path a glob would read as a pattern is ticked: compgen cannot match its own path literally
  case "$d" in *[\*\?\[\\]*) return 0 ;; esac
  compgen -G "$d/.cel/runs/*" >/dev/null || compgen -G "$d/.cel/runs/.[!.]*" >/dev/null \
    || compgen -G "$d/.cel/runs/..?*" >/dev/null
}
_steward_pipeline_runs() {
  local ws wsdir agents
  "$CEL_ROOT/bin/cel" a2a start-runs \
    || c_warn "steward: the runs A2A tasks ask for were not all started - they are started next tick"
  for ws in $(registry_names 2>/dev/null); do
    wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
    _steward_pipeline_work "$wsdir" || continue
    ( cd "$wsdir" && "$CEL_ROOT/bin/cel" pipeline tick ) \
      || c_warn "steward: the run engine did not pass over every run in $ws - it runs again next tick"
  done
  # THE SHARED DISPATCHER WITH NO AGENTS FILE IS NOT STARTED (b281 part 6): `cel shared tick` reads the box's agents
  # file (the same path the Rust side reads) and, with none, launches nothing and says nothing. A file that is there,
  # even one that does not parse, is read as before.
  agents="${XDG_DATA_HOME:-$HOME/.local/share}/cel/shared/agents.yaml"
  if [ -e "$agents" ] || [ -L "$agents" ]; then
    /usr/bin/timeout --kill-after=5 60 "$CEL_ROOT/bin/cel" shared tick \
      || c_warn "steward: the shared agents' dispatcher did not pass over every agent - it runs again next tick"
  fi
  return 0
}

# DEFERRED OWNER CARDS COME BACK (cel decide defer): one pass of `cel decide
# return-due` - a card whose time has come, or whose PR has landed or closed,
# goes back to the owner's queue as new and its asker is told. Best effort: a
# PR the forge cannot answer for now is looked at again next tick, and it
# never ends the tick.
_steward_decide_return() {
  ( . "${BASH_SOURCE[0]%/*}/decide.sh" && cmd_decide return-due >/dev/null ) \
    || c_warn "steward: the deferred owner cards were not all looked at - they are next tick"
}

# A PRODUCT IMAGE WHOSE LOCKFILES CHANGED IS REBUILT (lib/image.sh
# image_steward_tick, docs/agent-images.md "The steward rebuilds it"): each
# tick, every current image's default branch fetched and compared, and one
# that changed gets one `cel image build`, detached from the tick - which
# builds it in the build slot, smoke-tests it and promotes it. Best effort:
# it never ends the tick.
_steward_images() {
  ( . "${BASH_SOURCE[0]%/*}/image.sh" && image_steward_tick ) || true
}

# THE QA RECORDING (lib/qa-record.sh qa_record_tick, docs in that file): each open UI PR's head gets its before and
# after shots and a short video once, the job detached and one at a time box-wide; a PR that changes no UI is marked
# checked. Best effort: it never ends the tick, and it never waits for a recording.
_steward_qa_record() {
  ( . "${BASH_SOURCE[0]%/*}/qa-record.sh" && qa_record_tick ) || true
}

# THE UPDATE HOLD'S END (b293, lib/update-hold.sh _update_hold_sweep): every tick. A box with no hold has no file, and the
# sweep looks at nothing and starts nothing; a hold past its end is taken down, its history says ended, and each agent that
# may update is told once. It never ends the tick.
_steward_update_hold() { _update_hold_sweep || true; }

# AT MOST EVERY CEL_STEWARD_HYGIENE_SECS (default 1800: six ticks), through a
# stamp file beside the state: a step whose stamp is missing - the first tick -
# older than that, or dated in the future (a clock that stepped back) runs and
# is timed; one inside its interval is skipped, and says so. The tick (`cel
# steward`, rust/crates/cel-steward) asks _steward_every_due before such a
# step and calls _steward_every_done only once the step SUCCEEDED: one that
# failed or was killed runs again next tick. A stamp that cannot be read or
# written never skips a step.
_STEWARD_HYGIENE_SECS="${CEL_STEWARD_HYGIENE_SECS:-1800}"
_steward_every_due() { # <name> -> 0 when the step runs now; 1, and says so, inside its interval
  local f="$_STEWARD_STATE.every"
  if [ -f "$f" ] && awk -v k="$1" -v now="$EPOCHSECONDS" -v w="$_STEWARD_HYGIENE_SECS" \
      '$1 == k { t = $2 } END { exit !(t != "" && t + 0 <= now + 0 && now - t < w) }' "$f" 2>/dev/null; then
    printf 'steward step %s skipped (runs every %ss)\n' "$1" "$_STEWARD_HYGIENE_SECS" >&2
    return 1
  fi
  return 0
}
_steward_every_done() { # <name>
  _steward_state_edit "$_STEWARD_STATE.every" _steward_state_set "$1" "$EPOCHSECONDS" || true
}

# THE TAILNET THAT NEVER CAME. cel pages and cel dash wait for the tailnet
# address as they start (tailnet_bind_host), the servers step moves either
# onto it once it is there, and the A2A service takes it by itself as soon as
# it can. When tailscaled is up or starting and the box has had no address
# for CEL_TAILNET_WAIT_S (default 600 s), the owner is told once which of the
# box's services that bind it are on loopback or waiting for it; the record
# (`tailnet-absent <since> <said>` in the state file) goes when an address
# appears, so the next loss is told again. It prints what its step
# (rust/crates/cel-steward/src/steps/boot.rs) says, as gateway_catalog_tick
# does: `say <ok|warn|err> <line>`, `notice <title> <what happened>`.
tailnet_binds_tick() {
  local since said now="$EPOCHSECONDS" list
  read -r since said < <(awk '$1 == "tailnet-absent" { print $2, $3 }' "$_STEWARD_STATE" 2>/dev/null) || true
  if [ -n "$(tailnet_ip)" ] || ! tailnet_expected; then
    [ -z "$since" ] || _steward_state_edit "$_STEWARD_STATE" _steward_state_drop tailnet-absent || true
    [ "${said:-0}" != 1 ] \
      || printf 'say\tok\tthe box has a tailnet address again - the servers step moves cel pages and cel dash onto it\n'
    return 0
  fi
  [[ "${since:-}" =~ ^[0-9]+$ ]] || { since="$now"; said=0; }
  [ "${said:-0}" != 1 ] || return 0
  if [ $((now - since)) -lt "${CEL_TAILNET_WAIT_S:-600}" ]; then
    _steward_state_edit "$_STEWARD_STATE" _steward_state_set tailnet-absent "$since" 0 || true
    return 0
  fi
  _steward_state_edit "$_STEWARD_STATE" _steward_state_set tailnet-absent "$since" 1 || true
  list="$(_tailnet_bound_services | paste -sd ';' | sed 's/;/; /g')"
  [ -n "$list" ] || return 0
  printf 'say\twarn\tno tailnet address for %s minutes - on loopback or waiting: %s\n' "$(((now - since) / 60))" "$list"
  printf 'notice\tThis box has no tailnet address\ttailscaled is up or starting, but this box has had no tailnet address for %s minutes (since %s), so no other device reaches these: %s. Once tailscaled has an address the steward moves cel pages and cel dash onto it within a tick, and the others take it themselves. If it does not come: tailscale status, then sudo systemctl restart tailscaled.\n' \
    "$(((now - since) / 60))" "$(date -d "@$since" +%H:%M)" "$list"
}

# Every service on this box that binds the tailnet address, as it stands
# while there is none, one "<service> - <where>" a line: cel pages and cel
# dash when nothing pins their host, each Rex tailnet listener rex.extra_listen
# names, and the gateway's LAN socket when its user unit listens on a tailnet
# address (read under the suite only of a fixture's systemctl).
_tailnet_bound_services() {
  local p ep a
  if [ -z "${CEL_PAGES_HOST:-}" ]; then
    p="$(_pages_port)"
    if curl -sf -m 3 -o /dev/null "http://127.0.0.1:$p/"; then printf 'cel pages - on 127.0.0.1:%s only\n' "$p"
    elif tailnet_waiter "$(_pages_wait_file "$p")" >/dev/null; then printf 'cel pages - waiting for the address before it listens on :%s\n' "$p"
    else printf 'cel pages - not serving on :%s\n' "$p"; fi
  fi
  if [ -z "$(cel_config_get dash host)" ]; then
    p="$(dash_port)"
    if _dash_answers 127.0.0.1 "$p"; then printf 'cel dash - on 127.0.0.1:%s only\n' "$p"
    elif tailnet_waiter "$(_dash_wait_file "$p")" >/dev/null; then printf 'cel dash - waiting for the address before it listens on :%s\n' "$p"
    else printf 'cel dash - not serving on :%s\n' "$p"; fi
  fi
  while IFS= read -r ep; do
    case "$ep" in
      tailnet://*) printf "Rex's tailnet listener %s - a Rex server started with it exits until the address appears\n" "$ep" ;;
    esac
  done < <(rex_extra_listen 2>/dev/null || true)
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_SYSTEMD_DIR:-}" ]; then return 0; fi
  have systemctl || return 0
  while read -r a _; do
    [ -n "$a" ] && tailnet_addr_p "${a%:*}" || continue
    printf "the gateway's LAN socket (cel-gateway-lan.socket) - %s waits for the address\n" "$a"
  done < <(systemctl --user show cel-gateway-lan.socket -p Listen --value 2>/dev/null || true)
}

# The steps that are still bash, with the helpers only they use.
# shellcheck source=lib/steward-legacy.sh
. "${BASH_SOURCE[0]%/*}/steward-legacy.sh"
