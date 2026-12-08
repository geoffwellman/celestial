# shellcheck shell=bash
# cel steward - one proactive tick over everything the plane supervises,
# deterministic and token-free. Each tick: collect garbage, sweep every
# registered workspace's review flow and nudge the responsible orchestrator
# when it has stalled, surface blocked agents, and check the plane's own
# servers answer. Nudges are rate-limited per PR through a state file so a
# stuck orchestrator is reminded, not spammed. Keep it running with
# `cel steward --install` (a systemd user timer).
[ -n "${_CEL_STEWARD:-}" ] && return 0
_CEL_STEWARD=1
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/gc.sh
. "${BASH_SOURCE[0]%/*}/gc.sh"
# shellcheck source=lib/box.sh
. "${BASH_SOURCE[0]%/*}/box.sh"
# shellcheck source=lib/pages.sh
. "${BASH_SOURCE[0]%/*}/pages.sh"
# shellcheck source=lib/dash.sh
. "${BASH_SOURCE[0]%/*}/dash.sh"
# shellcheck source=lib/inbox.sh
. "${BASH_SOURCE[0]%/*}/inbox.sh"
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
_steward_state_note() { # <key> <now>: record now unless already recorded
  awk -v k="$1" -v now="$2" '{ print } $1 == k { f = 1 } END { if (f) exit 1; print k, now }'
}
_steward_state_set() { # <key> <value...>: replace the record
  local k="$1"; shift
  awk -v k="$k" -v line="$k $*" '$1 != k { print } END { print line }'
}
_steward_state_add() { # <key> <n>: add n to the record's value
  awk -v k="$1" -v n="$2" '$1 == k { t = $2; next } { print } END { printf "%s %.0f\n", k, t + n }'
}
_steward_state_drop() { # <key>: drop the record; fail when there is none
  awk -v k="$1" '$1 == k { f = 1; next } { print } END { exit !f }'
}

# True (and records the nudge) when this key has not been nudged inside the
# window. Keys carry no spaces: "owner/repo#1".
_steward_due() { # <key>
  _steward_state_edit "$_STEWARD_STATE" _steward_state_due "$1" "$(date +%s)" "$_STEWARD_WINDOW"
}

# THE STEWARD SAYS A THING ONCE. A raise carries a condition key, so a repeat
# lands as an update on the item already open instead of a fresh item.
_steward_raise() { # <ws> <fp> <kind> <message>
  _steward_raise_to "$1" root "$2" "$3" "$4"
}
_steward_raise_to() { # <ws> <to> <fp> <kind> <message>
  cmd_inbox send "$2" "$5" --from steward --workspace "$1" --kind "$4" --fp "$3" \
    >/dev/null 2>&1 || true
}

# ONCE PER CHANGE OF STATE. Some conditions only the owner can change - an
# interactive login - and re-raising them every window says nothing new. This
# raises when no item with the key is open, or when the open item's latest
# word differs from <message>; an unchanged state says nothing. So the message
# must carry the state and nothing that drifts per tick - no percentages, no
# clock times.
_steward_raise_on_change() { # <ws> <fp> <kind> <message>
  local id last
  # a mailbox that does not parse says nothing this tick: unknown is not absent
  id="$(_inbox_open_fp "$1" "$2" steward root)" || return 0
  if [ -n "$id" ]; then
    last="$(jq -r -s --arg i "$id" \
      '[.[] | select(.id == $i or (.kind == "update" and .ref == $i)) | .message] | last // ""' \
      "$(_inbox_file "$1")" 2>/dev/null || true)"
    [ "$last" = "$4" ] && return 0
  fi
  _steward_raise "$@"
}

# ...and takes it down again once its condition stops being true, so the
# backlog does not only grow. A `cleared:` status line goes with it, because an
# item that vanishes silently leaves the operator wondering whether it was
# fixed or merely lost.
# ONE LINE PER CHANGE. Every open item under the key goes in one pass: a
# mailbox from before roll-up holds several, and taking down one per tick said
# `cleared:` every tick until the last was gone. The line goes out only when
# something was resolved - a failed resolve leaves the item open, and the next
# tick tries again rather than having said a false thing.
_steward_clear_ids() { # <ws> <message> <id...>
  local ws="$1" msg="$2"; shift 2
  _steward_clear_ids_to "$ws" root "$msg" "$@"
}
_steward_clear_ids_to() { # <ws> <to> <message> <id...>
  local ws="$1" to="$2" msg="$3" id n=0; shift 3
  for id in "$@"; do
    [ -n "$id" ] || continue
    if cmd_inbox resolve "$id" --by steward --workspace "$ws" >/dev/null 2>&1; then n=$((n + 1)); fi
  done
  [ "$n" -gt 0 ] || return 0
  cmd_inbox send "$to" "cleared: $msg" --from steward --workspace "$ws" --kind status \
    >/dev/null 2>&1 || true
  c_ok "$ws: cleared - $msg"
}

_steward_clear() { # <ws> <fp> <message> [to=root]
  local to="${4:-root}" ids; ids="$(_inbox_open_fp_ids "$1" "$2" steward "$to")" || return 0
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086 # ids are digits, one per line
  _steward_clear_ids_to "$1" "$to" "$3" $ids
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

# DEAD PANES. A STALLED WORKER item names the pane the operator
# would go and look at; when that pane no longer exists on the box there is
# nothing left to act on, and the item is pure noise in a mailbox someone has
# to read. Cleared once per tick, and only when herdr actually answered -
# an unreachable herdr is not evidence that every pane died.
_steward_clear_dead_panes() {
  local panes; panes="$(_steward_panes)"
  [ -n "$panes" ] || return 0
  local ws id pane
  for ws in $(registry_names); do
    while IFS=$'\t' read -r id pane; do
      [ -n "$id" ] && [ -n "$pane" ] || continue
      # Herdr pane discovery says nothing about a Rex session's existence.
      case "$pane" in rex/*) continue;; esac
      if printf '%s\n' "$panes" | grep -qxF "$pane"; then continue; fi
      _steward_clear_ids "$ws" "pane gone" "$id"
    done < <(cmd_inbox open --for root --workspace "$ws" --json 2>/dev/null \
      | jq -r 'select(.from == "steward")
               | select(.message | startswith("STALLED WORKER"))
               | [.id, ((.message | capture("^STALLED WORKER [^(]*\\((?<p>[^)]*)\\)") | .p) // "")]
               | @tsv' 2>/dev/null || true)
  done
}

# A NUDGE IS MAIL. Every recipient gets a rate-limited inbox
# message; the runtime controls when it can be delivered to an agent turn.
_steward_nudge() { # <mailbox> <workspace> <key> <message>
  _steward_due "$3" || return 0
  _steward_mail "$@" || return 0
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
  owner="$(ws_repo_pr_owner "$wsdir" "$repo")"
  lane="$(ws_repo_lane "$wsdir" "$repo")"
  _steward_pr_held "$ws" "$wsdir" "$repo" "$pr" && return 0
  _steward_due "$key" || return 0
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

# Starting an orchestrator is MECHANICAL, so the steward does it rather than
# root. Root started them by hand and produced duplicate panes bound to
# hand-made workspaces nobody could tell apart; a product declaring
# `orchestrator: auto` is a standing instruction to have one, which is the
# same shape as "this workspace declares a dashboard port".
#
# The launch is its own function so tests can replace it: calling `cel agent start`
# for real would open a pane on the live box.
_steward_launch_orch() { # <product> <workspace>
  cel agent start orchestrator --product "$1" --workspace "$2" >/dev/null 2>&1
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
# decide notice) asks the owner nothing, so it holds no alert.
_steward_owner_card() { # <ws> <agent> <product> -> "<id>\t<title>" or nothing
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  decide_open_json "$1" | jq -r --arg a "$2" --arg p "$3" '
    def literal: ascii_downcase | gsub("(?<c>[.*+?^$()\\[\\]{}|\\\\])"; "\\\(.c)");
    ("(^|[^a-z0-9-])" + ($a | literal) + "($|[^a-z0-9-])") as $agent
    | ("(^|[^a-z0-9-])" + ($p | literal) + "\\s+(orch|orchestrator|solo\\s+agent)($|[^a-z0-9-])") as $main
    | select(.routine != true)
    | select([(.title // ""), (.blocks // "")] | map(ascii_downcase) | any(test($agent) or test($main)))
    | [.id, .title] | @tsv' 2>/dev/null | head -n1
}

# A PRODUCT'S LEAD IS KEPT UP THE SAME WAY, beside its product's agent (the
# native orchestrators step asks this once it is done): where the product
# opts in (products[].lead: true) AND its agent is one the steward keeps up
# (orchestrator: auto, on this login) - ws_lead_wanted, the rule `cel ws up`
# follows too. Every other product is left alone: nothing is started, said or
# raised, and a start fault raised while it had a lead comes down. The same
# half-hour retry window and owner-card quiet as the product's agent.
#
# The launch is its own function so tests can replace it.
_steward_launch_lead() { # <product> <workspace>
  cel agent start lead --product "$1" --workspace "$2" >/dev/null 2>&1
}

_steward_leads() { # <agents-json>
  local agents_json="$1" ws wsdir p want live card
  # An empty roster means herdr did not answer, not that a lead died.
  [ "$(printf '%s' "$agents_json" | jq -r '[.result.agents[]?] | length' 2>/dev/null || printf 0)" -gt 0 ] || return 0
  for ws in $(registry_names); do
    wsdir="$(registry_path "$ws")" || continue
    [ -f "$wsdir/workspace.yaml" ] || continue
    for p in $(ws_product_names "$wsdir"); do
      want="$(_run_agent_name "$p-lead")"
      if ! ws_lead_wanted "$wsdir" "$p"; then
        _steward_clear "$ws" "lead-ensure-$p" \
          "$ws/$p's lead is not this box's to keep up (no lead: true, its agent is not orchestrator: auto, or it runs on another login) - nothing starts $want"
        continue
      fi
      live="$(printf '%s' "$agents_json" | jq -r --arg n "$want" \
        '[.result.agents[]? | select(.name == $n)] | length')"
      [ "$live" = "0" ] || { _steward_clear "$ws" "lead-ensure-$p" "$want is back on the roster"; continue; }
      _STEWARD_WINDOW=1800 _steward_due "lead-ensure-$ws-$p" || continue
      if _steward_launch_lead "$p" "$ws"; then
        c_ok "started $want - $ws/$p has lead: true and orchestrator: auto, and its lead had no live pane (retried at most every 30m)"
        _steward_clear "$ws" "lead-ensure-$p" "$want was started again"
      else
        card="$(_steward_owner_card "$ws" "$want" "$p")"
        if [ -n "$card" ]; then
          c_warn "$want will not start for $ws/$p and waits on owner decision ${card%%$'\t'*} - no alert while that card is open"
          _steward_clear "$ws" "lead-ensure-$p" \
            "$want will not start, and that waits on open owner decision ${card%%$'\t'*} (${card#*$'\t'}) - no alert while the card is open"
        else
          c_err "could not start $want for $ws/$p - cel agent start lead --product $p --workspace $ws (retried at most every 30m)"
          _steward_raise_on_change "$ws" "lead-ensure-$p" blocked \
            "steward: $ws/$p has lead: true and orchestrator: auto, and $want will not start - cel agent start lead --product $p --workspace $ws"
        fi
      fi
    done
  done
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
    cel agent start solo --product "$1" --lane "$3" --workspace "$2" --restart >/dev/null 2>&1
  else
    cel agent start orchestrator --product "$1" --workspace "$2" --restart >/dev/null 2>&1
  fi
}

_steward_forget() { # <key>
  _steward_state_edit "$_STEWARD_STATE" _steward_state_drop "$1" || true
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
  local ws ref repo num wsdir
  _STEWARD_HELD=()
  while IFS=$'\t' read -r ws ref; do
    [[ "$ref" =~ ^(.+)#([0-9]+)$ ]] || continue
    repo="${BASH_REMATCH[1]}" num="$((10#${BASH_REMATCH[2]}))"
    wsdir="$(registry_path "$ws" 2>/dev/null)" && [ -f "$wsdir/workspace.yaml" ] || wsdir=""
    _STEWARD_HELD["$(_steward_repo_id "$ws" "$wsdir" "$repo")#$num"]="$ws"
  done < <(decide_all_json 2>/dev/null | jq -r '.workspace as $w | .prs[]?.ref | strings | [$w, .] | @tsv' 2>/dev/null || true)
  _STEWARD_HELD_READ=1
}

_steward_pr_held() { # <ws> <wsdir> <repo> <pr>
  [ "${_STEWARD_HELD_REUSE:-0}" = 1 ] && [ "$_STEWARD_HELD_READ" = 1 ] || _steward_held_prs_load
  [ -n "${_STEWARD_HELD["$(_steward_repo_id "$1" "$2" "$3")#$4"]+set}" ]
}
# "LEAVE IT" IS SAYABLE. A `superseded` or `hold` label tells the steward to
# stop nudging about a PR (e.g. one whose code reached main through others).
# A jq definition over a PR's label NAMES (the review sweep, now native in
# rust/crates/cel-steward/src/steps/review.rs, keeps the same rule).
_STEWARD_JQ_LEFT_ALONE='def left_alone: any(.[]?; strings | ascii_downcase | . == "superseded" or . == "hold");'

# A SOLO PRODUCT'S READY PRS. The review sweep (rust/crates/cel-steward/src/
# steps/review.rs) nudges about changes requested and red checks; what can still
# stall is the last step: a PR approved at its head with every check green,
# waiting on its own agent to land it. That agent is told once per head (the
# key carries it, so a new push is a new fact); the steward never lands it.
#
# AND ITS PRS SENT BACK. A solo PR's reviewer records its verdict with `cel
# solo review` in the workspace's .cel/solo-reviews.json, and that verdict
# never reaches the forge - so a `changes` verdict is invisible to the review
# sweep, and an agent that missed the reviewer's mail leaves the PR
# sitting. The PR's own agent is told once per head when the verdict on
# record is `changes` at the PR's CURRENT head: a push since means the verdict
# no longer covers the head (nothing to say until the reviewer records the new
# one), and a `changes` verdict at the new head is a new key, a new nudge.
# Neither goes out while an open owner decision links the PR
# (_steward_pr_held), and a `changes` verdict is silenced by a
# `hold`/`superseded` label too.
#
# Both go to whoever owns the repo's PRs - the product's agent, or the lane
# the repo declares, handed back while it is not running (_steward_pr_nudge);
# with no readable roster the lane's mailbox keeps them.
_steward_solo_sweep() { # [agents-json]
  local agents_json="${1:-}" ws wsdir product repo pr head by note
  # shellcheck source=lib/solo.sh
  . "${BASH_SOURCE[0]%/*}/solo.sh"
  # read in this shell, so the lists' subshells below inherit it
  if [ "${_STEWARD_HELD_REUSE:-0}" != 1 ]; then _steward_held_prs_load; local _STEWARD_HELD_REUSE=1; fi
  for ws in $(registry_names); do
    wsdir="$(registry_path "$ws")" || continue
    [ -f "$wsdir/workspace.yaml" ] || continue
    for product in $(ws_product_names "$wsdir"); do
      [ "$(ws_build_mode "$wsdir" "$product")" = solo ] || continue
      # read here, in this shell, so the lists below (each in its own
      # subshell) reuse this tick's one listing per repo (solo_owned_prs_load)
      if [ "${_SOLO_OWNED_REUSE:-0}" = 1 ]; then
        while IFS= read -r repo; do
          [ -z "$repo" ] || solo_owned_prs_load "$wsdir" "$repo" || true
        done < <(ws_product_repos "$wsdir" "$product")
      fi
      while IFS=$'\t' read -r repo pr head; do
        [ -n "$pr" ] || continue
        # ONCE PER HEAD, NOT ONCE PER WINDOW: the default dedup window is four
        # hours, which would re-mail the same fact all day while the PR sits.
        _STEWARD_WINDOW=999999999 _steward_pr_nudge "$wsdir" "$ws" "$repo" "$pr" "$head" "$agents_json" "solo-ready-$ws-$repo-$pr-${head:0:12}" \
          "steward: $repo#$pr is approved at its current head and every check is green - land it: cel pr land $repo#$pr"
      done < <(solo_ready_prs "$wsdir" "$product")
      [ -s "$(_solo_reviews "$wsdir")" ] || continue
      while IFS=$'\t' read -r repo pr head by note; do
        [ -n "$pr" ] || continue
        _STEWARD_WINDOW=999999999 _steward_pr_nudge "$wsdir" "$ws" "$repo" "$pr" "$head" "$agents_json" "$(_steward_solo_changes_key "$ws" "$repo" "$pr" "$head")" \
          "steward: $repo#$pr has a recorded \`changes\` verdict from $by at its current head ${head:0:12}${note:+ (\"$note\")} and nothing was pushed since - address it on the PR's branch, push, and ask $by to re-review the new head."
      done < <(_steward_solo_changes "$ws" "$wsdir" "$product")
    done
  done
}

_steward_solo_changes_key() { printf 'solo-changes-%s-%s-%s-%s' "$1" "$2" "$3" "${4:0:12}"; } # <ws> <repo> <pr> <head>

# Read-only looks at the steward's state, for a check that must come BEFORE
# a forge call: is the key recorded at all / recorded inside <window> seconds?
_steward_state_has() { # <key>
  [ -f "$_STEWARD_STATE" ] && awk -v k="$1" '$1 == k { f = 1 } END { exit !f }' "$_STEWARD_STATE"
}
_steward_state_within() { # <key> <window>
  [ -f "$_STEWARD_STATE" ] && awk -v k="$1" -v now="$(date +%s)" -v w="$2" \
    '$1 == k { t = $2 } END { exit !(t != "" && now - t < w) }' "$_STEWARD_STATE"
}

# The open PRs of <product> whose recorded solo verdict is `changes` at their
# current head, one `<repo>\t<pr>\t<head>\t<by>\t<note>` line each.
#
# THE FORGE IS ASKED ONLY ABOUT WHAT COULD STILL BE NEWS. A nudge needs the
# PR's head to equal the verdict's, so the nudge key is known from the verdict
# file alone: a verdict already nudged at its head, held by an open owner decision,
# or set aside in the last day costs no forge call. Only for the rest is the
# repo's open-PR list read (forge_pr_list, either forge - heads never come
# from a branch), once per repo. A verdict whose PR is not open, is a draft,
# has moved on, carries a `hold`/`superseded` label, or already carries the
# same changes request on GitHub (the review sweep's to say) is set aside for
# a day (`solo-changes-idle-*`): long-merged PRs whose old verdicts linger in
# the file cost one list a day, not one a tick.
# A verdict file that does not parse is said, never read as "no verdicts".
_steward_solo_changes() { # <ws> <wsdir> <product>
  local ws="$1" wsdir="$2" product="$3" f verdicts repo prs num vhead pr by note idle
  local -a pending
  f="$(_solo_reviews "$wsdir")"
  [ -s "$f" ] || return 0
  verdicts="$(jq -ce 'if type == "object" then . else error("not an object") end' "$f" 2>/dev/null)" \
    || { c_warn "$f does not parse - no solo changes-verdict nudges for $ws this tick" >&2; return 0; }
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    pending=()
    while IFS=$'\t' read -r num vhead; do
      [ -n "$num" ] || continue
      _steward_pr_held "$ws" "$wsdir" "$repo" "$num" && continue
      _steward_state_has "$(_steward_solo_changes_key "$ws" "$repo" "$num" "$vhead")" && continue
      _steward_state_within "solo-changes-idle-$ws-$repo-$num-${vhead:0:12}" 86400 && continue
      pending+=("$num $vhead")
    done < <(printf '%s' "$verdicts" | jq -r --arg p "$repo#" '
      to_entries[] | select((.key | startswith($p)) and (.key | ltrimstr($p) | test("^[0-9]+$"))
                            and .value.verdict? == "changes" and ((.value.head? // "") | test("^[0-9a-f]{40}$")))
      | [(.key | ltrimstr($p)), .value.head] | @tsv' 2>/dev/null || true)
    [ "${#pending[@]}" -gt 0 ] || continue
    prs="$(solo_owned_prs "$wsdir" "$repo" 2>/dev/null)" || continue
    for pr in "${pending[@]}"; do
      num="${pr%% *}" vhead="${pr#* }"
      idle="solo-changes-idle-$ws-$repo-$num-${vhead:0:12}"
      if ! printf '%s' "$prs" | jq -e --argjson n "$num" --arg h "$vhead" "$_STEWARD_JQ_LEFT_ALONE"'
           any(.[]?; .number == $n and .draft == false and .head_sha == $h and ((.labels // []) | left_alone | not))' >/dev/null 2>&1 \
         || _steward_forge_changes_at "$wsdir" "$repo" "$num" "$vhead"; then
        _STEWARD_WINDOW=86400 _steward_due "$idle" || true
        continue
      fi
      IFS=$'\t' read -r by note < <(printf '%s' "$verdicts" | jq -r --arg k "$repo#$num" '.[$k] as $r
        | [(if ($r.by | type) == "string" and $r.by != "" then $r.by else "its reviewer" end),
           (($r.note // "") | tostring | gsub("[\t\n\r]+"; " ") | .[0:200])] | @tsv') || true
      printf '%s\t%s\t%s\t%s\t%s\n' "$repo" "$num" "$vhead" "$by" "$note"
    done
  done < <(ws_product_repos "$wsdir" "$product")
}

# True when <repo> is on GitHub and its PR's own reviews request changes at
# <head> - the condition the review sweep's `<slug>#<n>-changes` nudge mails
# about (the PR has passed the same owner-card and label checks there and
# here). The recorded verdict is then the same finding, said once.
_steward_forge_changes_at() { # <wsdir> <repo> <pr> <head>
  [ "$(forge_repo "$1" "$2" "$1/repos/$2" 2>/dev/null | jq -r '.provider // ""' 2>/dev/null)" = github ] || return 1
  _solo_forge forge_pr_reviews "$1" "$2" "$3" 2>/dev/null | jq -e --arg h "$4" \
    '.decision == "changes_requested" and any(.reviews[]?; .state == "changes_requested" and .head_sha == $h)' >/dev/null 2>&1
}

# FEATURE TEAMS (`cel team ...`, lib/team.sh). The steward reads each team's
# own files - <wsdir>/.cel/teams/<feature>/team.json, events.jsonl and
# verdicts.json - and nothing else: no ledger, no branch names. Two things
# stall a team that nobody inside it will notice, and its lead (team.json
# `lead`, else `<product>-orch`) is told about each once:
#   - a member still `reserved` ten minutes after its reservation (the latest
#     member.reserved event for it, else its row's `created`): `cel team add`
#     never confirmed the launch, so whether an agent runs is unknown. Keyed
#     on the reservation time, so a new reservation is a new fact.
#   - a specialist verdict for a head older than its repo's candidate (the
#     latest candidate.updated event): it no longer covers what would land.
#     Only each role/focus's latest verdict for the repo counts - one already
#     at the candidate leaves nothing stale. Keyed on the candidate head, so
#     the next candidate re-arms it.
# It retires, relaunches and closes nothing: the lead decides. A closed team
# is history and says nothing.
#
# A team.json or verdicts.json that does not parse, or lacks the fields the
# sweep reads, is not a team the steward can supervise - and silence would
# read as a healthy team - so root is told, once per change, and the item is
# taken down when the files read cleanly again, or when the team (its
# team.json, its directory, the whole teams folder) is gone: the steward's
# state remembers each team it raised (`team-bad/<ws>/<feature>`), so a
# removal is noticed even though nothing is left on disk to read.
_STEWARD_TEAM_RESERVED_SECS="${CEL_TEAM_RESERVED_SECS:-600}"
_steward_team_sweep() {
  local ws wsdir dir feature out lead age kind a b c now k
  local -A bad
  now="$(date +%s)"
  for ws in $(registry_names); do
    wsdir="$(registry_path "$ws")" || continue
    bad=()
    for dir in "$wsdir/.cel/teams"/*/; do
      dir="${dir%/}"; feature="${dir##*/}"
      # a directory without a team.json is not a team (yet)
      [ -e "$dir/team.json" ] || continue
      out="$(_steward_team_read "$dir" "$feature" "$now")"
      if [ "${out%%$'\t'*}" = bad ]; then
        out="${out#bad$'\t'}"; bad["$feature"]=1
        c_err "team $ws/$feature: $out - not supervised this tick"
        _steward_raise_on_change "$ws" "team-bad-$feature" blocked \
          "steward: team $feature in $ws: $out ($dir) - the steward cannot supervise this team until it reads cleanly; nothing was retired or changed"
        _steward_state_edit "$_STEWARD_STATE" _steward_state_note "team-bad/$ws/$feature" "$now" || true
        continue
      fi
      if _steward_state_has "team-bad/$ws/$feature"; then
        _steward_clear "$ws" "team-bad-$feature" "team $feature in $ws reads cleanly again"
        _steward_forget "team-bad/$ws/$feature"
      fi
      lead=""
      # every field is non-empty ("-" for an unknown time): IFS tab is
      # whitespace to `read`, so an empty field would shift the next one
      while IFS=$'\t' read -r kind a b c; do
        case "$kind" in
          lead) lead="$a" ;;
          reserved)
            if [ "$b" != - ]; then age="for $(( (now - b) / 60 ))m"; else age="with no reservation time on record"; fi
            _STEWARD_WINDOW=999999999 _steward_nudge "$lead" "$ws" "team-reserved-$ws-$feature-$a-$b" \
              "steward: team $feature: member $a ($c) has been reserved $age - cel team add never confirmed its launch, so whether it is running is unknown. Look (cel team status $feature), then retire it (cel team retire $feature $a) or add it again; the steward retires nothing." ;;
          stale)
            _STEWARD_WINDOW=999999999 _steward_nudge "$lead" "$ws" "team-stale-$ws-$feature-${a// /_}-${b:0:12}" \
              "steward: team $feature: $a's candidate is now ${b:0:12}, but these verdicts are for older heads: $c - they do not cover what would land. Ask for fresh verdicts on ${b:0:12} (cel team status $feature); the steward retires nothing." ;;
        esac
      done <<< "$out"
    done
    # raised once, and no longer here to read: the item comes down
    while read -r k _; do
      feature="${k#"team-bad/$ws/"}"
      [ -z "${bad["$feature"]:-}" ] || continue
      _steward_clear "$ws" "team-bad-$feature" "team $feature in $ws is gone (no team.json any more)"
      _steward_forget "$k"
    done < <(awk -v p="team-bad/$ws/" 'index($1, p) == 1' "$_STEWARD_STATE" 2>/dev/null || true)
  done
}

# One team's files, read into what the sweep acts on: `bad\t<why>` alone, or
# `lead\t<alias>`, then `reserved\t<alias>\t<since-epoch|->\t<role>` per overdue
# reservation and `stale\t<repo>\t<candidate>\t<verdicts>` per repo.
# events.jsonl is append-only, so its last line can be one still being
# written: an unparseable line is passed over, never a reason to stop.
_steward_team_read() { # <dir> <feature> <now>
  local dir="$1" team events verdicts='[]'
  team="$(jq -c . "$dir/team.json" 2>/dev/null)" && [ -n "$team" ] \
    || { printf 'bad\tteam.json does not parse'; return 0; }
  if [ -s "$dir/verdicts.json" ]; then
    verdicts="$(jq -c 'if type == "array" then . elif type == "object" then [.[]] else error("no") end' "$dir/verdicts.json" 2>/dev/null)" \
      || { printf 'bad\tverdicts.json does not parse'; return 0; }
  fi
  events="$(jq -cR 'fromjson? | select(type == "object")' "$dir/events.jsonl" 2>/dev/null | jq -cs . 2>/dev/null)"
  [ -n "$events" ] || events='[]'
  printf '%s' "$team" | jq -r --arg feature "$2" --argjson now "$3" --argjson max "$_STEWARD_TEAM_RESERVED_SECS" \
    --argjson ev "$events" --argjson vs "$verdicts" '
    def ep: if type == "number" then . elif type == "string"
      then (sub("\\.[0-9]+"; "") | sub("[+]00:?00$"; "Z") | (try fromdateiso8601 catch null)) else null end;
    def bad($w): "bad\t" + $w;
    if type != "object" then bad("team.json is not an object")
    elif .feature != $feature then bad("team.json names feature \(.feature | tojson), not its directory")
    elif (.product | type) != "string" or .product == "" then bad("team.json has no product")
    elif (.members | type) != "array" then bad("team.json has no members list")
    elif any(.members[]; type != "object" or (.alias | type) != "string" or .alias == "" or (.state | type) != "string")
      then bad("a team.json member has no alias or state")
    elif any($vs[]; type != "object" or (.repo | type) != "string" or (.head | type) != "string")
      then bad("a verdicts.json entry has no repo or head")
    else
      "lead\t\(if (.lead | type) == "string" and .lead != "" then .lead else .product + "-orch" end)",
      (if (.state // "open") == "closed" then empty else
        (.members[] | select(.state == "reserved") | . as $m
          | ([$ev[] | select(.type == "member.reserved" and (.data.alias? // "") == $m.alias) | .ts] | last) as $rts
          | (($rts | ep) // ($m.created | ep)) as $since
          | select($since == null or ($now - $since) >= $max)
          | "reserved\t\($m.alias)\t\(if $since == null then "-" else ($since | floor) end)\t\($m.role // "?")"),
        ((reduce ($ev[] | select(.type == "candidate.updated" and (.data.repo? | type) == "string"
                                  and (.data.head? | type) == "string")) as $e
            ({}; .[$e.data.repo] = $e.data.head)) as $cand
          | [$vs[] | select($cand[.repo] != null)]
          | group_by([.repo, (.role // ""), (.focus // "")]) | map(sort_by(.at | ep // 0) | last)
          | map(select(.head != $cand[.repo])) | group_by(.repo)[]
          | "stale\t\(.[0].repo)\t\($cand[.[0].repo])\t"
            + (map("\(.role // "?")\(if (.focus | type) == "string" and .focus != "" then "/" + .focus else "" end) \(.verdict // "?") at \(.head[0:12])") | join(", ")))
      end)
    end' 2>/dev/null || printf 'bad\tteam.json could not be read'
}

# WHAT AN OPEN ITEM QUOTES, KEPT (AH-261116). A subscription item names a
# window and the reset it is waiting for. Once that reset has passed, the item
# is about a window that is over: what it says is no longer true, and the
# repeat window that kept it quiet spoke for that window too. So each raise
# keeps the reset it quotes (`cite-<key> <epoch> <window>`), and the first
# tick past it forgets both - the item is then taken down, or re-raised AT ONCE
# when a fresh reading of the new window is over the line.
_steward_cite() { # <key> [epoch] [window]: what the item just raised quotes; none forgets it
  if [ -n "${2:-}" ]; then
    _steward_state_edit "$_STEWARD_STATE" _steward_state_set "cite-$1" "$2" "${3:--}" || true
  elif _steward_state_has "cite-$1"; then
    _steward_forget "cite-$1"
  fi
}
# Once the reset the open item quoted has passed: prints its window (`-` when
# it named none), forgets the quote and the item's repeat window, returns 0.
_steward_cite_passed() { # <key>
  local r="" w=""
  read -r r w < <(awk -v k="cite-$1" '$1 == k { r = $2; w = $3 } END { print r, w }' "$_STEWARD_STATE" 2>/dev/null) || true
  case "$r" in ''|*[!0-9]*) return 1 ;; esac
  [ "$r" -le "$(date +%s)" ] || return 1
  _steward_forget "$1"; _steward_forget "cite-$1"
  printf '%s' "${w:--}"
}

# THE SUBSCRIPTIONS, once per account per tick.
#
# The two windows the fleet actually runs on are invisible until they stop it:
# a Claude or Codex five-hour window at 100% refuses every worker on that
# account and says nothing anywhere an operator looks. So a window over the
# warning threshold is a rolled-up `status` and a spent one is a `blocked`,
# both keyed per account so a condition that persists lands as an update on
# the item that is already open rather than as a fresh one every tick.
#
# A SUBSCRIPTION IS THE BOX'S, NOT A WORKSPACE'S. There is one Claude account
# behind every workspace on this machine, so the item goes to the first
# registered workspace's root mailbox - saying it once per box, not once per
# workspace.
#
# A WINDOW THAT HAS RESET HAS NO NUMBER (_SUB_RESET_JQ in lib/quota.sh): it
# never speaks for the account, and once the reset an open item quoted has
# passed, that item comes down even when the fresh read fails - "reset, no
# fresh reading" - and is raised again only on a fresh reading over the line.
#
# A LAST-KNOWN WINDOW SPEAKS (lib/quota.sh _sub_carry_last): when the read
# fails, a window still running keeps its last number, and a week spent to
# 100% is still a blocker - said as the last known reading, with when it was
# read - until a reading says otherwise.
_steward_subscriptions() {
  # shellcheck source=lib/quota.sh
  . "$CEL_ROOT/lib/quota.sh"
  local ws; ws="$(registry_names | head -n1)"
  [ -n "$ws" ] || return 0
  local warn="${CEL_SUB_WARN_PCT:-80}"
  local p a t key doc worst wname resets at stale readat lk gone
  while IFS=$'\t' read -r p a t; do
    [ -n "$p" ] || continue
    key="sub-$p-$a"
    doc="$(subscription_usage "$p" "$t" "$a" 2>/dev/null || true)"
    [ -n "$doc" ] || continue
    gone="$(_steward_cite_passed "$key")" || gone=""
    # ONE LINE PER ACCOUNT, so the tightest window speaks for it: two lines
    # about one account is the same fact twice, and the operator acts on the
    # shorter reset either way. Only a window with a number speaks.
    IFS=$'\t' read -r worst wname resets at stale readat <<< "$(printf '%s' "$doc" | jq -r "$_SUB_RESET_JQ"'
      sub_row_now
      | ([(.windows // [])[] | select(type == "object" and .reset != true and .used_pct != null)]
       | sort_by(-.used_pct) | first) as $w
      | [($w.used_pct // -1), ($w.name // "-"), ($w.resets_at // "-"),
         (($w.resets_at // null) | sub_epoch | if . == null then "-" else floor end),
         ($w.stale == true), ($w.read_at // "-")]
      | @tsv' 2>/dev/null || true)"
    [ "$resets" = - ] && resets=""
    [ "$at" = - ] && at=""
    lk=""
    [ "$stale" = true ] && lk=", last known reading at $(sub_reset_human "${readat#-}") - the account could not be read since"
    case "$worst" in
      ''|-1)
        # Nothing with a number - the read failed, or every window reset. That
        # is no evidence about a window still running, so an open item stays;
        # but one whose quoted window is over comes down, once.
        [ -n "$gone" ] && _steward_clear "$ws" "$key" \
          "$p $a: ${gone/#-/its window} reset, no fresh reading - the window it warned about is over"
        continue ;;
    esac

    local pct; pct="$(printf '%.0f' "$worst" 2>/dev/null || printf 0)"
    if [ "$pct" -ge 100 ]; then
      c_err "$p $a: $wname window is spent (100%$lk) - workers on that account are VETOED until it resets at $(sub_reset_human "$resets")"
      if _steward_due "$key"; then
        _steward_raise "$ws" "$key" blocked \
          "steward: the $p subscription $a has spent its $wname window (100%$lk). Delegations routed there will refuse until it resets at $(sub_reset_human "$resets")."
        _steward_cite "$key" "$at" "$wname"
      fi
    elif [ "$pct" -ge "$warn" ]; then
      c_warn "$p $a: $wname window at $pct%$lk (resets $(sub_reset_human "$resets"))"
      if _steward_due "$key"; then
        _steward_raise "$ws" "$key" status \
          "steward: the $p subscription $a is at $pct% of its $wname window${lk:+ (${lk#, })}, resetting at $(sub_reset_human "$resets"). Work routed there will start refusing at 100%."
        _steward_cite "$key" "$at" "$wname"
      fi
    else
      # Back under the threshold: the steward takes its own item down rather
      # than leaving someone to work out whether a day-old warning still holds.
      _steward_clear "$ws" "$key" "$p $a is back to $pct% of its $wname window - routes to it are clear"
      _steward_cite "$key"
    fi
  done < <(_subscription_accounts)
}

# ON PACE FOR THE CAP. The per-account sweep above speaks at 80% of a
# window; by then a weekly window can already be a day from empty, and the
# question the owner asks is earlier - "at this week's pace, does anything run
# out before it resets?". So ONE item to root, keyed `usage-pace`, naming every
# account that will (quota_at_risk: projected >= 100% before the reset, or a
# window at 95%), updated in place while it stays true and resolved when the
# pace no longer gets there. Read from the cached list - the steward never
# asks a provider for this.
#
# A RESET THE ITEM QUOTED HAS PASSED (AH-261116): the list reads such a window
# as reset with no number, so it is never quoted; the open item is re-raised
# at once with what is still at risk, or comes down - and a fresh reading of
# the new window over the line raises it again without waiting out the
# repeat window.
#
# AN ACCOUNT NOBODY CAN READ IS NOT FORECAST (AH-261118). Its last known
# number, hours old, is a floor and not a pace: the item says instead that it
# has not been read since then, why, and what to do (quota_unread) - and stays
# open on that alone until a reading comes back.
_steward_usage_pace() {
  # shellcheck source=lib/quota.sh
  command -v quota_unread >/dev/null 2>&1 || . "$CEL_ROOT/lib/quota.sh"
  local ws; ws="$(registry_names | head -n1)"
  [ -n "$ws" ] || return 0
  local gone; gone="$(_steward_cite_passed usage-pace)" || gone=""
  local subs; subs="$(subscription_list --cached 2>/dev/null || true)"
  # no cached reading is no evidence: leave whatever is open alone - unless
  # what it quoted is over
  if [ -z "$subs" ] || [ "$subs" = "[]" ]; then
    [ -n "$gone" ] && _steward_clear "$ws" usage-pace "the window it named has reset, with no fresh reading since"
    return 0
  fi
  local at risk unread msg
  at="$(printf '%s' "$subs" | quota_at_risk)"
  risk="$(printf '%s' "$at" | jq -r '
    map("\(.who) (\(.provider) \(.window)\(if .scope then " " + .scope else "" end): " + (.say // "\(.used_pct)% \(if .last_known then "at the last known reading (read \(.read_at // "?"))" else "now" end), ~\(.projected_pct)% at reset\(if .resets then " " + .resets else "" end)") + ")")
    | join("; ")' 2>/dev/null || true)"
  unread="$(printf '%s' "$subs" | quota_unread | jq -r '
    map("\(.who) (\(.provider)) not read since \(.read_at // "unknown time"): \(.why) (last known \(.last | join(", ")))")
    | join("; ")' 2>/dev/null || true)"
  if [ -n "$risk" ] || [ -n "$unread" ]; then
    [ -z "$risk" ] || c_warn "usage on pace for a cap: $risk"
    [ -z "$unread" ] || c_warn "usage not read: $unread"
    if _steward_due "usage-pace"; then
      msg="steward:"
      [ -z "$risk" ] || msg="$msg on this week's pace an account hits its cap before it resets - $risk. Move work off it or expect refusals."
      [ -z "$unread" ] || msg="$msg $unread."
      _steward_raise "$ws" usage-pace status "$msg"
      _steward_cite usage-pace "$(printf '%s' "$at" | jq -r '[.[].reset_epoch | numbers] | min // empty' 2>/dev/null || true)"
    fi
  else
    _steward_clear "$ws" usage-pace "no account is on pace to hit its cap before it resets"
    _steward_cite usage-pace
  fi
}

# AFK IS A MODE WITH AN HOUR ON IT, and the steward is the thing still running
# when that hour passes. A `--until` in the past means the factory has ALREADY
# stopped acting on its own - nothing here is an emergency - but an AFK left on
# reads to every surface like authorisation that is still live, and the person
# who could turn it off is the one who is not looking. So it is raised, once per
# condition through the fingerprint rather than once per tick.
_steward_afk_sweep() {
  # shellcheck source=lib/afk.sh
  . "${BASH_SOURCE[0]%/*}/afk.sh"
  local s msg ws
  # ...and taken down when it stops being true.
  if ! afk_expired; then
    for ws in $(registry_names); do _steward_clear "$ws" afk-expired "AFK is no longer expired-and-on"; done
    return 0
  fi
  s="$(afk_state_json)"
  msg="steward: AFK expired at $(printf '%s' "$s" | jq -r '(.until // .until_text)') and is still on. Nothing autonomous is happening any more - an expired AFK reads as off - but the switch is still up: cel afk off (cel afk log for what was done while it was on)."
  c_warn "$msg"
  for ws in $(registry_names); do _steward_raise "$ws" afk-expired status "$msg"; done
}

# THE BOX ITSELF, ON A CADENCE - NOT EVERY TICK. The steward runs every five
# minutes; a `docker image prune` per tick is its own kind of waste, spending
# disk churn and daemon time on a box whose litter accumulates over days. Six
# hours is the interval at which a sweep still has something to take. Bytes
# freed go into the steward's own state, so "how much has the janitor
# actually reclaimed" is a question with an answer.
_steward_box() {
  # _steward_due reads this window from the enclosing scope; a local here is
  # the whole of the override, and the box key cannot collide with a PR key
  # because those always contain a '#'.
  local _STEWARD_WINDOW="${CEL_STEWARD_BOX_WINDOW:-21600}"
  _steward_due box-sweep || return 0
  box_sweep 0 || true   # a failed docker delete is already warned; still count what was freed
  local freed=$(( ${BOX_FREED_DOCKER:-0} + ${BOX_FREED_CACHES:-0} + ${BOX_FREED_OURS:-0} ))
  local total=0
  _steward_state_edit "$_STEWARD_STATE" _steward_state_add box-freed-bytes "$freed" || true
  total="$(awk '$1=="box-freed-bytes"{t=$2} END{printf "%.0f", t+0}' "$_STEWARD_STATE" 2>/dev/null || printf 0)"
  c_ok "box: $(box_human "$freed") freed this sweep, $(box_human "$total") since this state file began"
  return 0
}

_STEWARD_UNIT="cel-steward"
# shellcheck source=lib/steward_timer.sh
. "${BASH_SOURCE[0]%/*}/steward_timer.sh"   # steward_timer_unit
# A MAILBOX NOBODY READS MUST NOT BE ABLE TO SWALLOW AN ESCALATION.
#
# A root mailbox can take hundreds of messages with nothing obliged to open
# it: core, which reads it, is a process that may not be running, and
# `lib/inbox.sh` raises a desktop notification for the blocking kinds only.
#
# So the steward escalates the FACT, once per workspace, rolled up on
# `root-unread-<ws>` and self-clearing: a `blocked` item, which is the kind
# that already takes the notification path. It names the count and the oldest
# sender, because "you have mail" is not a reason to go and look.
#
# Mail FROM the steward is excluded from the count on purpose: its own alarm
# would otherwise be the alarm's evidence, and the condition could never clear.
_STEWARD_ROOT_UNREAD_SECS="${CEL_ROOT_UNREAD_SECS:-3600}"
_steward_root_unread() {
  local ws n oldest_secs oldest_from reader rc
  for ws in $(registry_names); do
    local f; f="$(_inbox_file "$ws")"
    [ -s "$f" ] || continue
    # Only what a person must answer, decide or unblock. Status is the
    # ledger's job.
    # A mailbox that does not parse is unknown: neither "read" (which would
    # clear the item) nor news. Said in the log; nothing raised or cleared.
    local unread waiting
    if ! unread="$(inbox_unread_json "$ws" root 2>/dev/null)"; then
      c_warn "$ws: root's mailbox $f is corrupt - its unread mail is unknown"
      continue
    fi
    waiting="$(printf '%s' "$unread" \
      | jq -sc --argjson age "$_STEWARD_ROOT_UNREAD_SECS" --arg now "$(date -Is)" '
          [ .[] | select(.kind == "escalation" or .kind == "decision" or .kind == "blocked")
                | select(.from != "steward") ]
          | sort_by(.ts)' 2>/dev/null || printf '[]')"
    n="$(printf '%s' "$waiting" | jq -r 'length' 2>/dev/null || printf 0)"
    if [ "${n:-0}" -eq 0 ]; then
      _steward_clear "$ws" "root-unread-$ws" "root's mail in $ws has been read"
      continue
    fi
    oldest_secs="$(inbox_oldest_unread_secs "$ws" root 'escalation|decision|blocked')" || continue
    [ "${oldest_secs:-0}" -ge "$_STEWARD_ROOT_UNREAD_SECS" ] || continue
    # herdr unreachable is NOT evidence that nobody is reading - the same rule
    # as `cel inbox prune` and the orchestrator sweep. Unknown says nothing
    # this tick.
    reader="$(inbox_reader_of "$ws" root)"; rc=$?
    [ "$rc" -eq 2 ] && continue
    if [ -n "$reader" ]; then
      _steward_clear "$ws" "root-unread-$ws" "$reader is reading root's mail in $ws again"
      continue
    fi
    oldest_from="$(printf '%s' "$waiting" | jq -r '.[0].from // "someone"')"
    _steward_raise "$ws" "root-unread-$ws" blocked \
      "steward: $n unread escalation(s)/decision(s) in $ws addressed to root and nobody is reading that mailbox - oldest is $((oldest_secs / 60))m old, from $oldest_from. Start core (cel agent start core), or read it with 'cel inbox open --for root --workspace $ws --ranked'."
    c_warn "$ws: root has $n unread, oldest $((oldest_secs / 60))m, nobody reading it"
  done
}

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
# keeps the history.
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
    rm -f "$d/$_STEWARD_UNIT.service" "$d/$_STEWARD_UNIT.timer" "$d/$STEWARD_FAILED_UNIT.service"
    systemctl --user daemon-reload >/dev/null 2>&1 || true
    c_ok "removed the $_STEWARD_UNIT timer"
    return 0
  fi

  # the tick's service, and the one that counts its failures (lib/steward_timer.sh)
  steward_service_unit > "$d/$_STEWARD_UNIT.service"
  steward_failed_unit > "$d/$STEWARD_FAILED_UNIT.service"

  steward_timer_unit "$mins" > "$d/$_STEWARD_UNIT.timer"

  systemctl --user daemon-reload || die "cel steward --install: systemctl daemon-reload failed"
  systemctl --user enable --now "$_STEWARD_UNIT.timer" \
    || die "cel steward --install: could not enable $_STEWARD_UNIT.timer"
  c_ok "steward timer installed - every ${mins}m (systemctl --user list-timers | grep $_STEWARD_UNIT)"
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
# (CEL_STEWARD_CHECKPOINT_LABELS_SECS), within one time budget for every
# workspace together (CEL_CHECKPOINT_LABELS_BUDGET, default 60s); best effort
# - what it cannot read now it reads next time, so it never ends the tick. It
# merges, closes and holds nothing.
_steward_checkpoint_labels() {
  (
    # shellcheck source=lib/checkpoint.sh
    . "${BASH_SOURCE[0]%/*}/checkpoint.sh"
    local ws wsdir deadline
    deadline="$(checkpoint_labels_deadline)"
    for ws in $(registry_names 2>/dev/null); do
      wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
      [ -d "$(checkpoint_dir "$wsdir")" ] || continue
      checkpoint_label_tick "$wsdir" "$deadline" || c_warn "steward: the risk checkpoint's labelling did not finish in $ws - it runs again next time"
    done
  ) || true
}

# THE RUN ENGINE (docs/pipelines.md "Moving runs", "Running steps"), for
# every workspace with run records: `cel pipeline tick` in each, one pass
# over every run under its own lock - its step run by its kind and its
# handover checked, moved by its pipeline's rules, parked at its limits,
# halted when its record has problems, each waiting or halted run with one
# card. Best effort: what it cannot do now it does next tick, so it never
# ends the tick.
_steward_pipeline_runs() {
  local ws wsdir
  for ws in $(registry_names 2>/dev/null); do
    wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
    [ -d "$wsdir/.cel/runs" ] || continue
    ( cd "$wsdir" && "$CEL_ROOT/bin/cel" pipeline tick ) \
      || c_warn "steward: the run engine did not pass over every run in $ws - it runs again next tick"
  done
  return 0
}

# Is this box behind its latest release? The steward is the only thing that
# asks on its own, so it is also the only thing that can tell the dashboard:
# the marker file it writes here is what the dash build chip reads per request,
# hours after the dashboard booted. Removing it when current matters as much as
# writing it - a stale chip would nag about an update that already landed.
_steward_update_check() {
  # shellcheck source=lib/version.sh
  . "${BASH_SOURCE[0]%/*}/version.sh"
  # shellcheck source=lib/config.sh
  . "${BASH_SOURCE[0]%/*}/config.sh"
  local v latest dir chan
  dir="${CEL_UPDATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/update}"
  chan="$(cel_config_get update channel)"
  case "$chan" in main) ;; *) chan=release ;; esac

  # On the main channel the tag never moves, so "a new release is out" never
  # fires however far behind the box is. What it needs to hear is the
  # distance and the sha its build came from.
  if [ "$chan" = main ]; then
    local n ws
    git -C "$CEL_ROOT" fetch -q origin main 2>/dev/null || true
    n="$(cel_commits_behind_main)"
    if [ "$n" -gt 0 ] 2>/dev/null; then
      mkdir -p "$dir"
      printf 'main+%s %s\n' "$n" "$(cel_build_sha)" >"$dir/available"
      c_warn "$n new commits on celestial main since $(cel_build_line) - run: cel update --check"
      # A STATUS line, and exactly one: nobody has to ANSWER "there are new
      # commits" - the dashboard shows it and the operator runs the command when
      # they feel like it. A decision or a blocker would sit in root's open
      # list waiting on a human who owes it nothing. The once-a-day window
      # around this check is what keeps it to one line.
      for ws in $(registry_names 2>/dev/null); do
        _steward_raise "$ws" cel-update status \
          "steward: $n new commits on celestial main since your build ($(cel_build_sha)) - cel update --check lists them, cel update takes them"
      done
    else
      rm -f "$dir/available"
      for ws in $(registry_names 2>/dev/null); do
        _steward_clear "$ws" cel-update "celestial is level with main again"
      done
    fi
    return 0
  fi

  v="$(cel_version)"; latest="$(cel_latest_remote_version)"
  if [ -n "$latest" ] && cel_version_lt "$v" "$latest"; then
    mkdir -p "$dir"
    printf '%s\n' "$latest" >"$dir/available"
    c_warn "celestial v$latest is out (installed v$v) - run: cel update"
  else
    rm -f "$dir/available"
  fi
  return 0
}

# `| sed -n 1p`, NEVER `| head -1`, on anything that can be long. bin/cel runs
# under `set -euo pipefail`: when `head` closes the pipe after one line the
# producer takes SIGPIPE, the pipeline's status is 141, and `set -e` ends the
# tick right there - silently - once the input passes a pipe buffer in size.
# sed reads to the end and exits 0.
# THE DASHBOARD'S MEMORY OF THE BOX. The dashboard draws load over a day and
# which worker was running, waiting or idle when - and herdr answers only
# "now" while the ledger records only state changes a person made. So each
# tick appends one line (load, memory, swap, every pane's status) to a small
# ring, trimmed to the newest CEL_SAMPLES_KEEP lines. Cheap by design: /proc
# and the agent list the tick already fetched.
_steward_sample() { # <agents-json>
  local f="${CEL_SAMPLES_FILE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/samples.jsonl}" keep="${CEL_SAMPLES_KEEP:-2000}"
  local load mem swap
  load="$(awk '{print $1}' /proc/loadavg 2>/dev/null || printf 0)"
  mem="$(awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{if(t>0) printf "%.1f", (t-a)*100/t; else print 0}' /proc/meminfo 2>/dev/null || printf 0)"
  swap="$(awk '/^SwapTotal/{t=$2} /^SwapFree/{f=$2} END{if(t>0) printf "%.1f", (t-f)*100/t; else print 0}' /proc/meminfo 2>/dev/null || printf 0)"
  mkdir -p "$(dirname "$f")"
  printf '%s' "$1" | jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson load "${load:-0}" --argjson mem "${mem:-0}" --argjson swap "${swap:-0}" \
    '{ts: $ts, load: $load, mem_pct: $mem, swap_pct: $swap,
      panes: [(.result.agents // [])[] | {cwd: .cwd, status: .agent_status}]}' >> "$f" 2>/dev/null || return 0
  if [ "$(wc -l < "$f")" -gt "$keep" ]; then
    tail -n "$keep" "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  fi
}

# ── Rex server restarts and upgrades ─────────────────────────────────────────
# The rex_generation, rex_upgrade and rex_agents_down steps are native (rust/
# crates/cel-steward/src/steps/rex.rs). The Rex server is box-wide, so what
# the steward says about it goes to the root mailbox of the first workspace it
# touched (core reads them all) - the rule the native steps keep, and the
# one _steward_lane_duplicates below still asks here.
_steward_rex_ws() { # [rows] -> workspace name for root's summary
  local p n first=""
  while IFS=$'\t' read -r _ _ p _; do
    [ -n "$p" ] || continue
    n="$(ws_name "$p" 2>/dev/null || true)"
    [ -z "$n" ] || first="$(printf '%s\n%s\n' "$first" "$n" | sed '/^$/d' | sort | sed -n 1p)"
  done <<<"${1:-}"
  [ -n "$first" ] || first="$(registry_names 2>/dev/null | sed -n 1p)"
  printf '%s' "$first"
}

# AN AGENT THAT RUNS TWICE, said to root once (run_lane_duplicates): a second
# runtime the plane did not start stands in a managed agent's directory beside
# its registered one, and both act on its work and its conversation. Updated
# only when the set changes; cleared when none is left.
_steward_lane_duplicates() {
  local ws rows name cwd reg pid pane argv list="" msg
  ws="$(_steward_rex_ws)"; [ -n "$ws" ] || return 0
  if ! rows="$(run_lane_duplicates)"; then
    c_warn "a Rex receipt is unreadable - the duplicate-runtime check skipped this tick"; return 0
  fi
  if [ -z "$rows" ]; then
    _steward_clear "$ws" agent-duplicate "no managed agent has a second runtime any more"
    return 0
  fi
  while IFS=$'\t' read -r name cwd reg pid pane argv; do
    [ -n "$name" ] || continue
    list+="${list:+; }$name in $cwd: registered pid $reg, and also pid $pid ($argv) in ${pane:--}"
  done <<<"$rows"
  msg="steward: an agent runs twice - a runtime Celestial did not start stands in a managed agent's directory beside its registered runtime, and both act on its work: $list. Check the unregistered one has nothing in flight and close it; never the registered one."
  c_err "$msg"
  _steward_raise_on_change "$ws" agent-duplicate blocked "$msg"
}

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

# The YAML every sweep reads - the registry, the manifest, each workspace's
# workspace.yaml and its local overlay - converted once in the tick's bridge
# shell (lib/yaml.sh _yaml_json), so the subshells the sweeps start inherit it
# instead of hashing each file again on every read. A file edited since still
# reads its new text.
_steward_yaml_warm() {
  local ws wsdir f
  for f in "$CEL_REGISTRY" "${CEL_MANIFEST:-}"; do
    [ -n "$f" ] && [ -f "$f" ] && { _yaml_json "$f" >/dev/null 2>&1 || true; }
  done
  for ws in $(registry_names 2>/dev/null); do
    wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
    for f in "$wsdir/workspace.yaml" "$wsdir/workspace.local.yaml"; do
      [ -f "$f" ] && { _yaml_json "$f" >/dev/null 2>&1 || true; }
    done
  done
  return 0
}

# The tick's last step: keep the fleet cache warm so the first dashboard read
# after an idle spell serves a recent board. One detached refill, only when
# stale; the tick never waits on it.
_steward_fleet_cache_warm() { ( . "${BASH_SOURCE[0]%/*}/fleet.sh" && fleet_cache_warm ) || true; }
