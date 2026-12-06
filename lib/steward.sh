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

# Where a <name>-orch actually stands, for the cwd fallbacks below. A DECLARED
# product has its own directory under products/; an implicit one is only a
# repo. Telling them apart by reading workspace.yaml is not available here -
# identity in this plane is derived from paths, deliberately - so the
# directory's existence is the test. Both sweeps call this rather than
# spelling the choice out twice, which is how the two of them drifted before.
_steward_orch_dir() { # <wsdir> <name>
  local wsdir="$1" name="$2" p="${2%-orch}"
  [ "$p" != "$name" ] || return 0
  if [ -d "$wsdir/products/$p" ]; then printf '%s/products/%s' "$wsdir" "$p"
  else printf '%s/repos/%s' "$wsdir" "$p"; fi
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
# Names are matched literally, never as patterns.
_steward_owner_card() { # <ws> <agent> <product> -> "<id>\t<title>" or nothing
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  decide_open_json "$1" | jq -r --arg a "$2" --arg p "$3" '
    def literal: ascii_downcase | gsub("(?<c>[.*+?^$()\\[\\]{}|\\\\])"; "\\\(.c)");
    ("(^|[^a-z0-9-])" + ($a | literal) + "($|[^a-z0-9-])") as $agent
    | ("(^|[^a-z0-9-])" + ($p | literal) + "\\s+(orch|orchestrator|solo\\s+agent)($|[^a-z0-9-])") as $main
    | select([(.title // ""), (.blocks // "")] | map(ascii_downcase) | any(test($agent) or test($main)))
    | [.id, .title] | @tsv' 2>/dev/null | head -n1
}

_steward_orchestrators() { # <agents-json>
  local agents_json="$1" ws wsdir p want live mode src card
  # An empty roster means herdr did not answer, not that every orchestrator
  # died - launching one per product on a transport failure would fill the box
  # with duplicate orchestrators.
  [ "$(printf '%s' "$agents_json" | jq -r '[.result.agents[]?] | length' 2>/dev/null || printf 0)" -gt 0 ] || return 0
  for ws in $(registry_names); do
    wsdir="$(registry_path "$ws")" || continue
    [ -f "$wsdir/workspace.yaml" ] || continue
    for p in $(ws_product_names "$wsdir"); do
      # THE SAME RESOLVED VALUE `up` ACTS ON: both ask ws_orchestrator_mode, so
      # `cel ws up` and the steward never disagree. Only `auto` is ever
      # started: a product started deliberately, or not at all, must never be
      # started behind the operator's back.
      IFS=$'\t' read -r mode src <<< "$(ws_orchestrator_mode "$wsdir" "$p")"
      want="$(_run_agent_name "$p-orch")"
      if [ "$mode" != auto ]; then
        # Nobody asked for this one to be started, so its absence is not a
        # fault - any fault raised earlier comes down with a sentence that
        # says what is actually true.
        _steward_clear "$ws" "orch-ensure-$p" \
          "$ws/$p is set to manual; nothing will start it automatically ($mode via $src)"
        continue
      fi
      # NOT THIS LOGIN'S TO START (products[].home names another person, or
      # this login names none): somebody else's product is not a fault, so
      # nothing is said or raised - and a start fault raised before the home
      # was set comes down.
      if ! ws_product_home_check "$wsdir" "$p" >/dev/null; then
        _steward_clear "$ws" "orch-ensure-$p" \
          "$ws/$p runs on another login (products[].home: $(ws_product_home "$wsdir" "$p")) - this box does not start $want"
        continue
      fi
      live="$(printf '%s' "$agents_json" | jq -r --arg n "$want" \
        '[.result.agents[]? | select(.name == $n)] | length')"
      # It came back: whatever the steward raised about it is no longer true.
      [ "$live" = "0" ] || { _steward_clear "$ws" "orch-ensure-$p" "$want is back on the roster"; continue; }
      # An orchestrator that crash-loops would otherwise be relaunched every
      # tick, which is a fork bomb at five-minute cadence. Half an hour.
      _STEWARD_WINDOW=1800 _steward_due "orch-ensure-$ws-$p" || continue
      if _steward_launch_orch "$p" "$ws"; then
        c_ok "started $want - $ws/$p resolves orchestrator: auto (via $src) and had no live pane (retried at most every 30m)"
        _steward_clear "$ws" "orch-ensure-$p" "$want was started again"
      else
        card="$(_steward_owner_card "$ws" "$want" "$p")"
        if [ -n "$card" ]; then
          # The owner has the question; root gains nothing from the alarm too,
          # and one already raised comes down saying why.
          c_warn "$want will not start for $ws/$p and waits on owner decision ${card%%$'\t'*} - no alert while that card is open"
          _steward_clear "$ws" "orch-ensure-$p" \
            "$want will not start, and that waits on open owner decision ${card%%$'\t'*} (${card#*$'\t'}) - no alert while the card is open"
        else
          c_err "could not start $want for $ws/$p - cel agent start orchestrator --product $p --workspace $ws (retried at most every 30m)"
          # Once per change: the retry every half hour is not news to root.
          _steward_raise_on_change "$ws" "orch-ensure-$p" blocked \
            "steward: $ws/$p resolves orchestrator: auto (via $src) and $want will not start - cel agent start orchestrator --product $p --workspace $ws"
        fi
      fi
    done
  done
  _steward_leads "$agents_json"
}

# A PRODUCT'S LEAD IS KEPT UP THE SAME WAY, beside its product's agent:
# where the product opts in (products[].lead: true) AND its agent is one the
# steward keeps up (orchestrator: auto, on this login) - ws_lead_wanted, the
# rule `cel ws up` follows too. Every other product is left alone: nothing is
# started, said or raised, and a start fault raised while it had a lead comes
# down. The same half-hour retry window and owner-card quiet as above.
#
# The launch is its own function so tests can replace it.
_steward_launch_lead() { # <product> <workspace>
  cel agent start lead --product "$1" --workspace "$2" >/dev/null 2>&1
}

_steward_leads() { # <agents-json>
  local agents_json="$1" ws wsdir p want live card
  # An empty roster is no evidence that a lead died (see above).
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

# THE ORCHESTRATORS' OWN POOL. The orchestrators run
# `omp --model anthropic/...` on omp's OWN Anthropic credentials, not the
# gateway, so the per-account sweep above - which reads whichever copy answers
# best - can call an account healthy while omp's copy of it is dead. So the
# pool is judged as a pool: ONE item to root when every live credential is at
# or above the threshold on its unscoped 5h or 7d window, resolved when that
# stops being true. Read from `omp usage --json` - no model call.
#
# A DISABLED CREDENTIAL IS ITS OWN ITEM, SAID ONCE PER CHANGE. It comes back
# only when the owner runs `omp login anthropic` at a terminal; nothing a tick
# does changes it. `orch-pool-login` is raised when the set of disabled
# credentials changes and taken down when it is empty.
_steward_orch_pool() {
  # shellcheck source=lib/quota.sh
  command -v _sub_omp_usage >/dev/null 2>&1 || . "$CEL_ROOT/lib/quota.sh"
  local ws; ws="$(registry_names | head -n1)"
  [ -n "$ws" ] || return 0
  local raw; raw="$(_sub_omp_usage)"
  [ -n "$raw" ] || return 0
  local warn="${CEL_ORCH_POOL_WARN_PCT:-85}" verdict hot dead
  verdict="$(printf '%s' "$raw" | jq -c --argjson warn "$warn" '
    def anth: ((.provider // "") | ascii_downcase) as $p | $p == "anthropic" or $p == "claude";
    [(.reports // [])[]? | select(anth)
     | {who: (.metadata.email // .metadata.accountId // "?"),
        pct: ([(.limits // [])[]? | select(type == "object")
               | select((.scope.tier // null) == null and (.scope.modelId // null) == null)
               | select((.window.id // .scope.windowId // "") as $w | $w == "5h" or $w == "7d")
               | (.amount.usedFraction // 0) * 100] | max // 0)}] as $live
    | ([(.disabledCredentials // [])[]? | select(anth) | (.email // .accountId // "?")] | unique) as $dead
    | ($live | length > 0 and all(.pct >= $warn)) as $hot
    | {hot: (if $hot then "every live credential is at or above \($warn)% of its 5h or 7d window ("
                + ($live | map("\(.who) \(.pct | floor)%") | join(", ")) + ")" else "" end),
       dead: ($dead | join(", "))}' 2>/dev/null || true)"
  # An unreadable answer is NO EVIDENCE, not headroom: clearing on it would
  # take down a true warning the first time omp changed its document shape.
  [ -n "$verdict" ] || return 0
  hot="$(printf '%s' "$verdict" | jq -r '.hot')"
  dead="$(printf '%s' "$verdict" | jq -r '.dead')"
  if [ -n "$hot" ]; then
    c_warn "orchestrator pool: $hot"
    _steward_due "orch-pool" && _steward_raise "$ws" orch-pool blocked \
      "steward: the orchestrators' Claude pool (omp's anthropic credentials) is nearly out - $hot. When it is spent, orchestrator turns wait for the reset." || true
  else
    _steward_clear "$ws" orch-pool "the orchestrators' Claude pool has headroom again"
  fi
  if [ -n "$dead" ]; then
    c_warn "orchestrator pool: disabled in omp: $dead - re-login with: omp login anthropic"
    _steward_raise_on_change "$ws" orch-pool-login blocked \
      "steward: omp has disabled the orchestrators' anthropic credential(s) $dead - orchestrators run without them until the owner signs back in at a terminal: omp login anthropic" || true
  else
    _steward_clear "$ws" orch-pool-login "omp's anthropic credentials are all signed in again"
  fi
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

# THE QUEUE IS VISIBLE OR IT IS A HANG. The suite takes a box-wide lock
# (tests/run.sh), so a worker whose gate is queued behind another suite looks,
# from outside, exactly like a worker that died - and killing the holder would
# lose both runs. So the steward watches the lock itself: held far longer than
# any suite takes, and root is told who has it and for how long. It NEVER
# kills it.
_STEWARD_SUITE_HOLD_WARN_SECS="${CEL_SUITE_HOLD_WARN_SECS:-1800}"

_steward_suite_lock_path() {
  if [ -n "${CEL_SUITE_LOCK:-}" ]; then printf '%s' "$CEL_SUITE_LOCK"; return 0; fi
  if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ]; then
    printf '%s/cel-suite.lock' "$XDG_RUNTIME_DIR"; return 0
  fi
  printf '%s/cel-suite-%s.lock' "${TMPDIR:-/tmp}" "${UID:-0}"
}

# THE HOLDER RECORD (tests/run.sh writes it beside the lock): pid, its kernel
# start time, the caller's mailbox and workspace, the checkout, the files
# asked for and when it took the lock. It counts only when it describes the
# process holding the lock now - the live holder's pid, with the same start
# time - so a record a killed run left behind, whose pid the kernel has since
# reused, names nobody. Sets the caller's agent, hws, wt, files and rsince.
_steward_suite_holder() { # <record> <pid> <start-ticks>
  local k v rpid="" rstart=""
  [ -f "$1" ] || return 1
  while IFS='=' read -r k v; do
    case "$k" in
      pid) rpid="$v" ;; start) rstart="$v" ;; agent) agent="$v" ;;
      workspace) hws="$v" ;; worktree) wt="$v" ;; files) files="$v" ;; since) rsince="$v" ;;
    esac
  done < "$1" 2>/dev/null
  [ "$rpid" = "$2" ] && [ -n "$rstart" ] && [ "$rstart" = "$3" ]
}

# A RECORD WHOSE RUN IS GONE NAMES NOBODY, EVER AGAIN: its pid no longer
# exists, or now belongs to a process with another start time. It is dropped,
# held lock or not, so it cannot be read as anybody's later.
_steward_suite_record_prune() { # <record> <proc-root>
  local k v rpid="" rstart="" first=""
  [ -f "$1" ] || return 0
  while IFS='=' read -r k v; do
    case "$k" in pid) rpid="$v" ;; start) rstart="$v" ;; esac
  done < "$1" 2>/dev/null
  [[ "$rpid" =~ ^[1-9][0-9]*$ ]] || return 0
  if [ -r "$2/$rpid/stat" ]; then
    [ -z "$rstart" ] || [ "$(_serve_pid_start_in "$2" "$rpid")" = "$rstart" ] && return 0
  fi
  # still the same record: a run that has just written its own is not dropped
  { IFS= read -r first < "$1"; } 2>/dev/null
  [ "$first" = "pid=$rpid" ] && rm -f -- "$1"
  return 0
}

_steward_ticks_epoch() { # <proc-root> <start-ticks> -> the epoch second the process started
  local k v btime="" clk
  { while read -r k v; do [ "$k" = btime ] && { btime="$v"; break; }; done < "$1/stat"; } 2>/dev/null
  [[ "$btime" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ ]] || return 0
  clk="$(getconf CLK_TCK 2>/dev/null)" || clk=100
  [[ "$clk" =~ ^[1-9][0-9]*$ ]] || clk=100
  printf '%s' "$(( btime + $2 / clk ))"
}

# WHEN THE HOLD BEGAN. The kernel says when the holder STARTED, which is when it
# took the lock unless it queued for it first. So the steward keeps what it saw
# last tick in $_STEWARD_STATE.suite-holder, "<pid:start|-|?> <since> <looked>":
# the same holder as last tick keeps its since; one that had already started
# when the steward last looked and saw it not holding is dated from now, when
# it was first seen holding; any other from its start. Records this look.
_steward_suite_held_since() { # <state> <key> <start-epoch|""> <now> -> since
  local pk="" ps="" pl="" since
  { read -r pk ps pl < "$1"; } 2>/dev/null || true
  if [ "$pk" = "$2" ] && [[ "$ps" =~ ^[0-9]+$ ]]; then since="$ps"
  elif [ -n "$3" ] && ! { [[ "$pl" =~ ^[0-9]+$ ]] && [ "$pl" -ge "$3" ]; }; then since="$3"
  else since="$4"; fi
  printf '%s %s %s\n' "$2" "$since" "$4" > "$1" 2>/dev/null || true
  printf '%s' "$since"
}

# The holder's mailbox lives in its own workspace: the one its launch named, if
# this box knows it, else the registered workspace its checkout is under.
_steward_suite_holder_ws() { # <named-ws> <worktree>
  local ws p
  if [ -n "$1" ] && [ -n "$(registry_path "$1" 2>/dev/null)" ]; then printf '%s' "$1"; return 0; fi
  [ -n "$2" ] || return 0
  for ws in $(registry_names); do
    p="$(registry_path "$ws" 2>/dev/null)" || continue
    [ -n "$p" ] || continue
    case "$2/" in "${p%/}/"*) printf '%s' "$ws"; return 0 ;; esac
  done
}

# AN EMPTY MARKER is one an older steward left after telling root in every
# workspace; it becomes those recipients, so their items are taken down where
# they were raised - whichever path (clear, or a raise that appends) sees it.
_steward_suite_marker_expand() { # <marker>
  local ws
  [ -f "$1" ] && [ ! -s "$1" ] || return 0
  for ws in $(registry_names); do printf '%s\troot\n' "$ws"; done > "$1"
}

_steward_suite_lock() {
  local path ws to proc="${CEL_SERVE_PROC_ROOT:-/proc}" now
  path="$(_steward_suite_lock_path)"
  [ "$path" = none ] && return 0
  have flock || return 0
  now="$(date +%s)"
  local raised="$_STEWARD_STATE.suite-lock" seen="$_STEWARD_STATE.suite-holder"
  _steward_suite_record_prune "$path.holder" "$proc"

  # Free, or gone entirely: whatever was said about it is no longer true. The
  # file surviving an unheld lock is normal - it is the descriptor that holds
  # it, not the file - so its existence, contents and age prove nothing. The
  # clear goes to whoever was told, one line each, recorded in $raised as
  # "<ws>\t<mailbox>" when the alert went out.
  if [ ! -f "$path" ] || flock -n "$path" -c true >/dev/null 2>&1; then
    printf -- '- - %s\n' "$now" > "$seen" 2>/dev/null || true
    [ -f "$raised" ] || return 0
    _steward_suite_marker_expand "$raised"
    while IFS=$'\t' read -r ws to; do
      [ -n "$ws" ] && [ -n "$to" ] || continue
      _steward_clear "$ws" suite-lock "the suite lock is free again - gates are no longer queued" "$to"
    done < "$raised"
    rm -f "$raised"
    return 0
  fi

  # WHO HOLDS IT IS THE KERNEL'S ANSWER, NOT THE FILE'S. On 2026-11-19 the
  # alert said "held 1083m by pid 3632120 (worktree unknown)": the file's pid,
  # gone, dated by the file's eighteen-hour-old mtime - while another tool's
  # `flock <lockfile> bun test`, started minutes before, held the lock and had
  # written nothing. So the holder is the process the kernel says holds it
  # (suite_lock_live_holder), dated from its start or from first sight.
  local live pid="?" start="" sepoch="" since age
  if live="$(suite_lock_live_holder "$path" "$proc")"; then
    pid="${live%% *}"; start="${live#* }"
    sepoch="$(_steward_ticks_epoch "$proc" "$start")"
  fi
  since="$(_steward_suite_held_since "$seen" "$pid${start:+:$start}" "$sepoch" "$now")"

  # Whose run, where and doing what, from the holder record when it is this
  # holder's - and since when, in its own word: a run queues before it holds.
  local agent="" hws="" wt="" files="" rsince="" ows="" msg cwd cmd owner record=0
  if [ "$pid" != "?" ] && _steward_suite_holder "$path.holder" "$pid" "$start"; then
    record=1
    [[ "$rsince" =~ ^[0-9]+$ ]] && [ "$rsince" -le "$now" ] && since="$rsince"
  fi
  age=$(( now - since ))
  [ "$age" -ge "$_STEWARD_SUITE_HOLD_WARN_SECS" ] || return 0

  if [ "$record" -eq 1 ]; then
    local who="pid $pid"
    [ -z "$agent" ] || who="$agent (pid $pid)"
    # The record is the holder's own words: each field is capped, so a long
    # path or filter cannot swell every mailbox it lands in.
    : "${wt:=unknown}" "${files:=all}"
    msg="steward: suite lock held $(( age / 60 ))m by $who in worktree ${wt:0:200}, running ${files:0:200} - every other gate on this box is queued behind it. Nothing has been killed; check whether that run is still making progress."
    [ -z "$agent" ] || ows="$(_steward_suite_holder_ws "$hws" "$wt")"
  elif [ "$pid" != "?" ]; then
    # Not a run this plane started: named by its pid, command and directory,
    # and told to whoever owns that directory as well as root.
    agent=""
    cwd="$(readlink -f "$proc/$pid/cwd" 2>/dev/null)" || cwd=""
    cmd="$(tr '\0\n' '  ' < "$proc/$pid/cmdline" 2>/dev/null)" || cmd=""
    cmd="${cmd% }"
    [ -n "$cmd" ] || { IFS= read -r cmd < "$proc/$pid/comm"; } 2>/dev/null || cmd="?"
    local where="${cwd:-unknown}"
    msg="steward: suite lock held $(( age / 60 ))m by pid $pid (${cmd:0:120}) in ${where:0:200} - no tests/run.sh holder record - every other gate on this box is queued behind it. Nothing has been killed; check whether that run is still making progress."
    if [ -n "$cwd" ]; then
      owner="$(_serve_dir_owner "$cwd")"
      case "$owner" in ""|*" outside") ;; *) ows="${owner%% *}"; agent="${owner#* }" ;; esac
    fi
  else
    agent=""
    msg="steward: suite lock held $(( age / 60 ))m by a process the kernel does not name (no /proc/locks or fdinfo entry holds $path) - every other gate on this box is queued behind it. Nothing has been killed."
  fi
  c_warn "$msg"
  # Once per window, not once per tick: the steward says a thing once, and a
  # suite that is going to take an hour will still be there in five minutes.
  _steward_due suite-lock || return 0
  # The lock is the box's, not any workspace's: root hears it once, in the
  # box's first workspace, and the holder hears it in its own mailbox.
  # Recipients accumulate until the lock is free: a later window with a
  # different holder must not forget the mailbox the first one was told in.
  local first line; first="$(registry_names | sed -n 1p)"
  local -a tell=()
  [ -z "$first" ] || tell+=("$first"$'\t'root)
  if [ -n "$ows" ]; then
    line="$ows"$'\t'"$(_inbox_sanitise "$agent")"
    [ "$line" = "${tell[0]:-}" ] || tell+=("$line")
  fi
  _steward_suite_marker_expand "$raised"
  touch "$raised"
  for line in "${tell[@]}"; do
    grep -qxF -- "$line" "$raised" 2>/dev/null || printf '%s\n' "$line" >> "$raised"
  done
  for line in "${tell[@]}"; do
    _steward_raise_to "${line%%$'\t'*}" "${line#*$'\t'}" suite-lock status "$msg"
  done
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

_steward_servers() {
  # ONE dashboard for the box, ensured once - never one per
  # workspace; the old per-workspace ports are its redirects, not servers.
  # SUBSHELL, not a bare call. cmd_dash reports missing prerequisites with
    # die(), and die() is `exit 1` - which `||` cannot catch, because an exit
    # is not a non-zero return. A single missing tool (node absent from PATH
    # under systemd) would otherwise end the whole tick here, silently
    # skipping everything after it: ready tickets, the share sweep, the
    # update check.
  ( cmd_dash --ensure ) >/dev/null 2>&1 \
    || c_err "dash (port $(dash_port)) is down and would not start - cel dash --ensure"
  # Expired public shares are swept, not merely refused: a token dir left on
  # disk is a document sitting in an internet-reachable root.
  local pubroot; pubroot="$(_pages_public_root)"
  if [ -d "$pubroot" ]; then
    local d m exp n=0
    for d in "$pubroot"/*/; do
      d="${d%/}"; m="$d/.share.json"
      [ -f "$m" ] || continue
      exp="$(jq -r '.expires // empty' "$m" 2>/dev/null)"
      [ -n "$exp" ] || continue
      if [ "$(date -u -d "$exp" +%s 2>/dev/null || printf 9999999999)" -lt "$(date -u +%s)" ]; then
        rm -rf "$d" && n=$((n+1))
      fi
    done
    [ "$n" -gt 0 ] && c_ok "swept $n expired public share(s)"
  fi

  # The pages servers are box services with no owning pane, so warning about
  # them was useless - the steward brings them back instead.
  cmd_pages --ensure >/dev/null 2>&1 || c_err "pages server is down and would not start - cel pages --ensure"
  cmd_pages --public --ensure >/dev/null 2>&1 || c_err "public pages server is down and would not start - cel pages --public --ensure"
}

# ORPHANED TEST SERVERS HAVE NO OWNER TO NOTICE THEM. A server booted by a
# repo's suite inside a gate run that was killed mid-flight outlives it,
# parented to init - and may hold an inherited ledger lock that blocks every
# delegation command on that workspace. A server in a worktree is not a pane,
# not an agent and not a box service, so only this sweep names it. Age comes
# from the listing rather than being read again here so the sweep can be
# tested without a real server.
_steward_server_procs() { # "<pid> <age-seconds> <port> <cwd>" per pages/dash server
  local pid cmd cwd age port
  for pid in $(pgrep -u "$(id -u)" -f 'tools/(pages|dash)/server\.mjs' 2>/dev/null || true); do
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)" || continue
    case "$cmd" in *tools/pages/server.mjs*|*tools/dash/server.mjs*) ;; *) continue;; esac
    cwd="$(readlink -f "/proc/$pid/cwd" 2>/dev/null)" || continue
    age="$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')" || continue
    [ -n "$cwd" ] && [[ "$age" =~ ^[0-9]+$ ]] || continue
    port="$(printf '%s' "$cmd" | grep -oE '(--port|PORT=)[ =]?[0-9]+' | grep -oE '[0-9]+$' | head -n1 || true)"
    printf '%s %s %s %s\n' "$pid" "$age" "${port:-?}" "$cwd"
  done
}

_steward_orphan_servers() { # <agents-json>
  local agents="$1" root pid age port cwd live
  printf '%s' "$agents" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 || return 0
  root="${CEL_WORKTREE_ROOT:-$HOME/.herdr/worktrees}"
  while read -r pid age port cwd; do
    [ -n "${pid:-}" ] || continue
    # Only worktrees. The servers under CEL_ROOT are this box's own services,
    # kept alive on purpose by _steward_servers, and are never touched here.
    case "$cwd" in "$root"/*) ;; *) continue;; esac
    # A worktree with a live agent still owns its servers, whatever their age:
    # a worker running its own suite is the normal case, not an orphan.
    live="$(printf '%s' "$agents" | jq -r --arg d "$cwd" \
      '[.result.agents[]? | select((.cwd // "") == $d or (($d + "/") | startswith((.cwd // "\u0000") + "/")))] | length' 2>/dev/null || printf 0)"
    [ "${live:-0}" -eq 0 ] || continue
    if [ "$age" -ge 3600 ]; then
      if kill -TERM "$pid" 2>/dev/null; then
        c_warn "reaped orphaned test server pid $pid (port $port, $((age / 60))m old) in $cwd - its worktree has no agent"
      else
        c_warn "orphaned test server pid $pid (port $port) in $cwd would not die - kill it by hand"
      fi
    else
      c_warn "orphaned test server pid $pid (port $port, $((age / 60))m old) in $cwd - its worktree has no agent"
    fi
  done < <(_steward_server_procs)
}

# MEMORY: THE STEWARD SAYS SOMETHING BEFORE THE BOX DOES.
#
# A runaway test server or a forgotten session is otherwise invisible until the
# kernel picks something to kill, and what it picks is never what anyone would
# have chosen. Two warnings, and NO KILLING: the steward reports, the
# orchestrator decides. A sweep that reaped a worker mid-gate would destroy the
# work it was measuring, and the one number it has is an attribution by cwd,
# not proof of who is at fault.

# Every tree the steward knows about, largest first, as `name<TAB>mb`. One
# /proc walk for the whole sweep, as in lib/fleet.sh: the snapshot is what
# keeps this cheap enough to run every five minutes.
_steward_mem_trees() { # -> name<TAB>mb, biggest first
  _steward_mem_trees_raw | sort -t"$(printf '\t')" -k2,2nr
}

_steward_mem_trees_raw() {
  local ws wsdir p d mb
  for ws in $(registry_names); do
    wsdir="$(registry_path "$ws")" || continue
    [ -f "$wsdir/workspace.yaml" ] || continue
    for p in $(ws_product_names "$wsdir" 2>/dev/null); do
      d="$(_steward_orch_dir "$wsdir" "$p-orch")"
      [ -n "$d" ] && [ -d "$d" ] || continue
      mb="$(mem_tree_rss_mb "$d")"
      [ "${mb:-0}" -gt 0 ] && printf '%s-orch\t%s\n' "$p" "$mb"
    done
  done
  # ORPHANS ARE A TREE TOO, even though no pane owns them: the line exists to
  # answer "what is holding the memory", and orphaned processes can be the
  # true answer.
  local on omb
  read -r on omb <<<"$(orphans_list 2>/dev/null | orphans_totals)"
  [ "${on:-0}" -gt 0 ] && [ "${omb:-0}" -gt 0 ] && printf 'orphans\t%s\n' "$omb"
  printf ''
}

# THE WARNING LINE. Below it the orchestrators - the ones who can
# stop what they started - hear about it once per condition, rolled up
# (one fp per workspace, re-sent at most once per _steward_due window), naming
# the biggest consumers grouped by worktree. Admission (lib/boxguard.sh)
# refuses new launches lower down; this is the earlier word.
_steward_mem_pressure_warn() { # <avail-mb>
  # ONCE PER CONDITION: the orchestrators hear it on entering
  # pressure and not again until the box has recovered and fallen back in.
  local flag="${_STEWARD_STATE%/*}/mem-pressure.on"
  if ! boxguard_pressure; then rm -f "$flag" 2>/dev/null; return 0; fi
  local avail swap top="" mb dir ws wsdir p acted server_rows server_top
  read -r avail swap <<<"$(boxguard_read)"
  while IFS=$'\t' read -r mb dir; do
    [ -n "$dir" ] && top="$top${top:+, }${dir#"$HOME"/.herdr/worktrees/} $(mem_human "$mb")"
  done < <(boxguard_top_trees 5 2>/dev/null || true)
  server_rows="$(serve_list_json 2>/dev/null || printf '[]')"
  server_top="$(printf '%s' "$server_rows" | jq -r '.[0:5][] | "\(.name) \(.memory_mb)M"' | paste -sd', ' -)"
  top="${top}${server_top:+; top servers: $server_top}"
  # The finished reviewers gc's last sweep closed - all of it is what was stopped.
  acted="$(grep . "$(_gc_idle_stop_last)" 2>/dev/null | paste -sd';' - || true)"
  acted="${acted:+gc closed finished reviewers: $acted}"
  local msg; msg="steward: $(boxguard_warning_text "$acted") Biggest worktrees: ${top:-none attributable}."
  c_warn "$msg"
  [ -f "$flag" ] && return 0
  mkdir -p "${flag%/*}" 2>/dev/null; : > "$flag" 2>/dev/null || true
  for ws in $(registry_names); do
    wsdir="$(registry_path "$ws")" || continue
    for p in $(ws_product_names "$wsdir" 2>/dev/null); do
      cmd_inbox send "$p-orch" "$msg" --from steward --workspace "$ws" --kind status \
        --fp mem-pressure >/dev/null 2>&1 || true
    done
  done
}

_steward_memory() {
  local total avail used
  read -r total avail used <<<"$(mem_box)"
  # A box that cannot be measured is not a box in crisis. mem_box prints zeroes
  # for an unreadable meminfo, and a sweep that treated "could not ask" as 0 MB
  # available would raise a blocker every tick on a perfectly healthy box.
  [ "${total:-0}" -gt 0 ] || return 0
  mem_tree_snapshot
  local availpct=$(( avail * 100 / total )) ws
  # HYSTERESIS, 10% to raise and 15% to clear. A single threshold on a box
  # hovering at it would post and resolve the same item every tick.
  if [ "$availpct" -lt 10 ]; then
    # Servers have their own cgroup attribution; include them beside process
    # trees. Listed only here: they are only ever named in this message.
    local tracked untracked servers server_top
    tracked="$(serve_list_json 2>/dev/null || printf '[]')"
    untracked="$(serve_adopt_json 2>/dev/null || printf '[]')"
    servers="$(jq -cn --argjson tracked "$tracked" --argjson untracked "$untracked" '$tracked + ($untracked | map(. + {owner:"unledgered"})) | sort_by(-.memory_mb)')"
    server_top="$(printf '%s' "$servers" | jq -r '.[0:5][] | "\(.name // .unit // ("pid:"+(.pid|tostring))) \(.memory_mb)M[\(.owner // "unledgered")]"' | paste -sd', ' -)"
    local trees top="" name mb n=0
    trees="$(_steward_mem_trees)"
    while IFS=$'\t' read -r name mb; do
      [ -n "$name" ] || continue
      top="$top${top:+, }$name $(mem_human "$mb")"
      n=$((n + 1)); [ "$n" -ge 3 ] && break
    done <<<"$trees"
    local msg
    msg="steward: box memory low: $(mem_human "$avail") of $(mem_human "$total") available - the largest trees: ${top:-none this sweep can see}. Top servers: ${server_top:-none}. Collect or let something go; nothing here has been killed."
    c_err "$msg"
    # The box is one box, but root's mailbox is per workspace - as with a
    # provider account shared by two workspaces, the condition key makes it one
    # rolled-up item in each rather than a fresh one every tick.
    for ws in $(registry_names); do _steward_raise "$ws" mem-box blocked "$msg"; done
  elif [ "$availpct" -ge 15 ]; then
    for ws in $(registry_names); do
      _steward_clear "$ws" mem-box "box memory is back to $(mem_human "$avail") of $(mem_human "$total") available"
    done
  fi

  _steward_mem_pressure_warn "$avail"

  mem_tree_snapshot_clear
}

# THE ORPHANS, ONCE PER TICK, AND ONE LINE ABOUT IT.
#
# Unlike every other sweep in this file, this one ACTS: the memory sweep
# reports and never kills, because what it is looking at is a worker mid-gate
# whose work a kill would destroy. Nothing in the four orphan classes has any
# work to lose - a watcher for an agent that exited, a fixture whose worktree
# was deleted, a shell on a pty nobody can reach, a runner whose suite was
# killed - and left alone they accumulate for days.
#
# ONE ROLLED-UP LINE, AND ONLY WHEN SOMETHING WENT. `reaped 6 orphans (2
# watchers, 3 fixtures, 1 shell), 410 MB` is a sentence somebody reads; an item
# per reaped pid is the litter moved from /proc to root's mailbox. And a tick
# that reaped nothing says nothing at all.
#
# ONCE PER BOX, AND ONCE PER CHANGE. The orphans are the box's, not a
# workspace's, so the line goes to the first registered workspace's root
# mailbox only, as the subscription items do; posted to every workspace, root
# read each reap four times. And every reap rolled up into one item shown as
# "x45" under the latest line, which read as that line repeating every cycle.
# So a reap that says what the last one said posts nothing, and the mail
# carries the classes, not the megabytes, which differ every time a fixture
# is taken - the journal line keeps the size.
_steward_orphans() {
  local rows line ws
  rows="$(orphans_list 2>/dev/null)" || return 0
  [ -n "$rows" ] || return 0
  local class pid rss age cwd args
  while IFS=$'\t' read -r class pid rss age cwd args; do
    [ -n "$class" ] || continue
    _orphans_kill "$class" "$pid"
  done <<<"$rows"
  line="$(printf '%s\n' "$rows" | orphans_reaped_line)"
  [ -n "$line" ] || return 0
  c_warn "$line"
  ws="$(registry_names | head -n1)"
  [ -n "$ws" ] || return 0
  _steward_raise_on_change "$ws" orphans status \
    "steward: ${line%, * MB} - processes with no owner (reparented watchers, fixtures whose worktree is gone, shells on dead ptys). cel gc --orphans --dry-run shows what a sweep would take."
  return 0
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

# OLDER LAUNCH LINES: report once per orchestrator and difference - ONCE PER
# CHANGE, not once per build. Every `cel update` is a new build, and a
# difference it did not change (the same agent, pid and diff: the detail
# names the pid it read) said again after each one is noise. One key per
# agent: a new difference replaces its old key, and is news.
# An open owner card suppresses only the agent it names; closing the card
# makes an unresolved difference actionable again.
_steward_stale_orchestrators() {
  # shellcheck source=lib/version.sh
  . "${BASH_SOURCE[0]%/*}/version.sh"
  local dir marker build rows fresh ws msg key seen agent why restart card actionable covered wsrows
  dir="${CEL_UPDATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/update}"; marker="$dir/orch-stale-reported"
  build="$(cel_build_sha)"
  rows="$(run_stale_orchestrators)"
  [ -n "$rows" ] || return 0
  # Keys are agent<TAB>ws<TAB>difference. A marker from before this carried
  # the build in front; its keys are kept without it, so the update that
  # brings this in does not say an unchanged difference once more.
  seen="$(awk -F '\t' 'NF == 4 { print $2 "\t" $3 "\t" $4; next } NF == 3' "$marker" 2>/dev/null || true)"
  actionable=""; covered=""
  while IFS=$'\t' read -r agent ws why restart; do
    [ -n "$agent" ] || continue
    card="$(_steward_owner_card "$ws" "$agent" "${agent%-orch}")"
    if [ -n "$card" ]; then
      covered+="$agent"$'\t'"$ws"$'\n'
      # Forget its report while covered: closing the card must make the
      # still-stale launch actionable again.
      seen="$(printf '%s\n' "$seen" | awk -F '\t' -v a="$agent" -v w="$ws" '$1 != a || $2 != w')"
      c_warn "$agent waits on owner decision ${card%%$'\t'*} - no launch-line alert while that card is open"
      continue
    fi
    actionable+="$agent"$'\t'"$ws"$'\t'"$why"$'\t'"$restart"$'\n'
  done <<< "$rows"
  fresh=""
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    printf '%s\n' "$seen" | grep -qxF -- "$key" && continue
    fresh="$fresh$key"$'\n'
  done < <(printf '%s' "$actionable" | cut -f1-3)
  for ws in $(printf '%s\n' "$rows" | cut -f2 | sort -u); do
    [ -n "$ws" ] || continue
    wsrows="$(printf '%s' "$actionable" | awk -F '\t' -v w="$ws" '$2 == w')"
    if [ -z "$wsrows" ]; then
      _steward_clear "$ws" orch-stale "stale launch differences in $ws wait on open owner decisions - no launch-line alert while those cards are open"
      continue
    fi
    msg="$(printf '%s\n' "$wsrows" | awk -F '\t' '{
      printf "%s%s runs an older launch line (%s)", (n++ ? "; " : ""), $1, $3 }')"
    msg="$msg - $(printf '%s\n' "$wsrows" | awk -F '\t' '{ printf "%s%s", (n++ ? "; " : ""), $4 }')"
    if [ -n "$(printf '%s' "$fresh" | awk -F '\t' -v w="$ws" '$2 == w')" ]; then
      c_warn "$msg"
      _steward_raise "$ws" orch-stale status "steward: after the update to $build, $msg"
    elif [ -n "$(printf '%s' "$covered" | awk -F '\t' -v w="$ws" '$2 == w')" ] &&
         [ -n "$(_inbox_open_fp "$ws" orch-stale steward root)" ]; then
      # An aggregate already open must stop naming a newly covered agent,
      # without silencing another agent or repeating an unchanged warning.
      _steward_raise_on_change "$ws" orch-stale status "steward: after the update to $build, $msg"
    fi
  done
  mkdir -p "$dir" 2>/dev/null || return 0
  # A fresh key replaces every older key of its agent.
  { [ -z "$seen" ] || printf '%s\n' "$seen" | FRESH="$fresh" awk -F '\t' '
      BEGIN { n = split(ENVIRON["FRESH"], l, "\n")
              for (i = 1; i <= n; i++) if (l[i] != "") { split(l[i], k, "\t"); gone[k[1] "\t" k[2]] = 1 } }
      NF && !(($1 "\t" $2) in gone)'
    printf '%s' "$fresh"; } > "$marker.tmp" && mv -f "$marker.tmp" "$marker"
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
# lib/rex.sh decides and acts (rex_generation_tick, rex_upgrade_round); this
# says what happened, once: ONE summary to root per restart or upgrade, and a
# note to each resumed agent, whose background shells, subagents and servers
# ended with the old server. The Rex server is box-wide, so the summary goes
# to the root mailbox of the first workspace it touched (core reads them all).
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

_steward_rex_summary() { # <headline> <rows> -> the message
  local msg="$1" rows="$2" o label list
  for o in server-failed server resumed failed held skipped; do
    list="$(awk -F '\t' -v o="$o" '$1 == o {
      if (o ~ /^server/) printf "%s%s", (n++ ? "; " : ""), $4
      else { printf "%s%s", (n++ ? "; " : ""), $2; if (o != "resumed") printf " (%s)", $4 } }' <<<"$rows")"
    [ -n "$list" ] || continue
    case "$o" in
      server-failed) label="Rex server NEEDS ATTENTION" ;;
      server)  label="Rex server" ;;
      resumed) label="Resumed in their saved sessions and alive" ;;
      failed)  label="FAILED to resume" ;;
      held)    label="Not resumed" ;;
      skipped) label="Left alone" ;;
    esac
    msg+=" $label: $list."
  done
  printf '%s' "$msg"
}

_steward_rex_report() { # <headline> <rows> <what happened, for the agents>
  # Never `status`: status to root is telemetry nobody reads, and every agent
  # the root coordinates was just restarted under it.
  local rows="$2" ws kind=escalation name p n
  ws="$(_steward_rex_ws "$rows")"
  if awk -F '\t' '$1 == "failed" || $1 == "held" || $1 == "server-failed" { f = 1 } END { exit !f }' <<<"$rows"; then kind=blocked; fi
  local msg; msg="$(_steward_rex_summary "$1" "$rows")"
  if [ "$kind" = blocked ]; then c_err "$msg"; else c_ok "$msg"; fi
  [ -z "$ws" ] || cmd_inbox send root "$msg" --from steward --workspace "$ws" --kind "$kind" >/dev/null 2>&1 || true
  while IFS=$'\t' read -r _ name p _; do
    n="$(ws_name "$p" 2>/dev/null || true)"
    [ -n "$n" ] || continue
    cmd_inbox send "$name" "steward: $3, which ended your runtime; you were resumed in your saved session. Anything running then - subagents, background shells, gates, dev servers - was killed: re-check it and rerun only what is still needed." \
      --from steward --workspace "$n" --kind status >/dev/null 2>&1 || true
  done < <(awk -F '\t' '$1 == "resumed"' <<<"$rows")
}

# The safety net: a restart this plane did not drive (see rex_generation_tick),
# and the later tries of the resumes it still owes.
_steward_rex_generation() {
  local out rc=0 kind old new cause rows headline
  out="$(rex_generation_tick)" || rc=$?
  [ "$rc" != 2 ] || c_warn "a Rex receipt is unreadable - Rex restart detection skipped this tick"
  [ -n "$out" ] || return 0
  IFS=$'\t' read -r kind old new cause <<<"$(sed -n 1p <<<"$out")"
  rows="$(sed 1d <<<"$out")"
  if [ "$kind" = owed ]; then _steward_rex_owed "$rows"; return 0; fi
  # Every restart gets its server facts logged; root hears only when an agent
  # was affected or the server needs a person.
  awk -F '\t' '$1 == "server" { print "the Rex server restarted: " $4 }' <<<"$rows" | while IFS= read -r l; do c_ok "$l"; done
  if ! awk -F '\t' '$1 != "server" { f = 1 } END { exit !f }' <<<"$rows"; then
    c_ok "the Rex server restarted ($old -> $new); no managed agent was live under it"; return 0
  fi
  # Said as what happened: a reboot is not a Rex restart, and no server at
  # all is neither.
  if [ "$cause" = boot ]; then
    headline="steward: the box restarted (booted $(date -d "@$(awk '$1 == "btime" { print $2 }' /proc/stat)" '+%d %b %H:%M' 2>/dev/null)), and the Rex server with it (instance $old -> ${new/#-/none answering}), ending every program in its sessions."
  elif [ "$new" = - ]; then
    headline="steward: no Rex server was running - the last one (instance $old) had ended with every program in its sessions."
  else
    headline="steward: the Rex server restarted outside the managed upgrade (instance $old -> $new), ending every program in its sessions."
  fi
  _steward_rex_report "$headline" "$rows" "the Rex server restarted"
}

# THE LATER TRIES. Each one is logged; root hears only when one brought an
# agent back (with what is still owed) - a try that failed again is what the
# agents-down item (_steward_rex_agents_down) already says.
_steward_rex_owed() { # <rows>
  local rows="$1" outcome name ws detail
  while IFS=$'\t' read -r outcome name ws detail; do
    case "$outcome" in
      resumed) c_ok "resumed $name on a later try after a Rex restart" ;;
      failed|held) c_warn "the resume of $name after a Rex restart is still owed: $detail" ;;
      skipped) c_ok "$name: $detail" ;;
      server) c_ok "Rex server: $detail" ;;
      server-failed) c_err "Rex server: $detail" ;;
    esac
  done <<<"$rows"
  awk -F '\t' '$1 == "resumed" { f = 1 } END { exit !f }' <<<"$rows" || return 0
  _steward_rex_report "steward: retried the resumes still owed after a Rex restart." "$rows" "an earlier Rex server restart"
}

# AGENTS THE PLANE COULD NOT BRING BACK, said to root once. Every resume still
# owed after a Rex restart (rex_resume_owed) that has been owed for
# CEL_REX_DOWN_ALERT_SECS (600) or more is named in ONE root item - why, since
# when, and the line that brings it back by hand. The item is updated only
# when that list or a reason changes (nothing in it drifts per tick), and comes
# down with a `cleared:` line once nothing is owed. The dashboard shows it
# (an open `blocked` item is an incident) and `cel doctor` lists the same
# debts (doctor_rex_owed_lines).
_steward_rex_agents_down() {
  local ws rows now name w since last attempts reason line list="" n=0
  ws="$(_steward_rex_ws)"; [ -n "$ws" ] || return 0
  rows="$(rex_resume_owed)"
  now="$(_rex_now)"
  while IFS=$'\t' read -r name w since last attempts reason line; do
    [ -n "$name" ] && [[ "$since" =~ ^[0-9]+$ ]] || continue
    [ $((now - since)) -ge "${CEL_REX_DOWN_ALERT_SECS:-600}" ] || continue
    n=$((n + 1))
    list+="${list:+; }$name (down since $(date -d "@$since" '+%d %b %H:%M' 2>/dev/null || printf '%s' "$since"): $reason${line:+ - by hand: cel $line}"
  done <<<"$rows"
  if [ "$n" = 0 ]; then
    _steward_clear "$ws" rex-agents-down "every agent whose resume after a Rex restart was owed is back, or no longer the steward's to resume"
    return 0
  fi
  local msg="steward: $n managed agent(s) have stayed down after a Rex restart and are not back: $list. The steward keeps retrying (every tick for the first ${CEL_REX_RESUME_FAST_SECS:-600}s after the failure, then every ${CEL_REX_RESUME_SLOW_SECS:-1800}s) and never admits a second copy; this item clears when they are back. One meant to stay down: cel agent owed --drop <name>."
  c_err "$msg"
  _steward_raise_on_change "$ws" rex-agents-down blocked "$msg"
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

# A BLOCKED UPGRADE IS SAID ONCE PER VERSION. Its reason lists the agents and
# sessions in the way, and that list changes whenever a reviewer comes or goes:
# keyed on the message, root heard it again every round of normal PR flow. The
# record is "rex-upgrade-blocked <version> <first-blocked-epoch> <stage>": root
# hears when a version is first blocked (stage 0) and once more when it has been
# blocked for a day (stage 1, an update on the same item), and nothing in
# between. A new version replaces an older version's open item. The record
# outlives the item: a block that clears and comes back for the same version is
# not news. It goes when that version, or a later one, is installed.
# THE WORD IS SENT BEFORE IT IS RECORDED: a send that fails records nothing,
# so the next round says it again instead of believing root was told.
_steward_rex_blocked() { # <ws> <version> <why>
  local ver since stage now msg id ids
  read -r ver since stage < <(awk '$1 == "rex-upgrade-blocked" { r = $2 " " $3 " " $4 } END { print r }' "$_STEWARD_STATE" 2>/dev/null || true) || true
  now="$(date +%s)"
  case "$since" in ''|*[!0-9]*) since="$now" ;; esac
  if [ "$ver" != "$2" ]; then
    # The older version's item says nothing true any more; the new one says it
    # all. A mailbox that does not parse says nothing this round, and records
    # nothing, so the next round says it. The old items go first - every one,
    # as a pre-roll-up mailbox can hold several - or the new word would land on
    # one as an update and go down with it.
    ids="$(_inbox_open_fp_ids "$1" rex-upgrade-blocked steward root)" || return 0
    for id in $ids; do cmd_inbox resolve "$id" --by steward --workspace "$1" >/dev/null 2>&1 || true; done
    msg="steward: rex $2 is available, but the managed upgrade will not restart the Rex server: $3"
    set -- "$1" "$2" "$now" 0 "$msg"
  elif [ "${stage:-0}" = 0 ] && [ $((now - since)) -ge 86400 ]; then
    msg="steward: rex $2 has been blocked for over a day - the managed upgrade still will not restart the Rex server: $3"
    set -- "$1" "$2" "$since" 1 "$msg"
  else
    return 0
  fi
  cmd_inbox send root "$5" --from steward --workspace "$1" --kind blocked --fp rex-upgrade-blocked \
    >/dev/null 2>&1 || return 0
  _steward_state_edit "$_STEWARD_STATE" _steward_state_set rex-upgrade-blocked "$2" "$3" "$4" || true
}

# No round output: no newer rex from its origin - or apt could not say. Only an
# installed version at or past the blocked one takes the block down.
_steward_rex_installed() { # <ws>
  local ver inst
  read -r ver _ < <(awk '$1 == "rex-upgrade-blocked" { r = $2 } END { print r }' "$_STEWARD_STATE" 2>/dev/null || true) || true
  [ -n "$ver" ] || return 0
  IFS=$'\t' read -r inst _ _ < <(_rex_policy_versions) || return 0
  [ -n "$inst" ] && [ "$inst" != "(none)" ] && dpkg --compare-versions "$inst" ge "$ver" || return 0
  _steward_clear "$1" rex-upgrade-blocked "rex $inst is installed"
  _steward_forget rex-upgrade-blocked
}

# The managed upgrade; `cel agent rex-upgrade` runs one round by hand.
_steward_rex_upgrade() {
  local out status a b c rows ws
  out="$(rex_upgrade_round)" || true
  ws="$(_steward_rex_ws)"
  if [ -z "$out" ]; then
    [ -z "$ws" ] || _steward_rex_installed "$ws"
    return 0
  fi
  IFS=$'\t' read -r status a b c <<<"$(sed -n 1p <<<"$out")"
  rows="$(sed 1d <<<"$out")"
  case "$status" in
    waiting)
      c_warn "rex $a is available; the managed upgrade skipped this round: $b"
      # The reason CODE (4th field, see rex_upgrade_round), never the words,
      # says whether the round got past every blocking check. Only those that
      # did clear the block; any other code, or none, leaves it as it was.
      case "$c" in
        busy|admission|record) [ -z "$ws" ] || _steward_clear "$ws" rex-upgrade-blocked "the rex $a upgrade is no longer blocked: $b" ;;
        *) ;;
      esac ;;
    blocked)
      c_err "rex $a is available; the managed upgrade is blocked: $b"
      [ -z "$ws" ] || _steward_rex_blocked "$ws" "$a" "$b" ;;
    failed)
      # Nothing was stopped: said once per state, not every round.
      c_err "the managed rex upgrade to $a failed: $b"
      [ -z "$ws" ] || {
        _steward_clear "$ws" rex-upgrade-blocked "the rex $a upgrade is no longer blocked"
        _steward_raise_on_change "$ws" rex-upgrade-failed blocked \
          "steward: the managed rex upgrade to $a failed and nothing was restarted: $b"
      } ;;
    upgraded)
      _steward_forget rex-upgrade-blocked
      [ -z "$ws" ] || { _steward_clear "$ws" rex-upgrade-blocked "rex was upgraded to $b"; _steward_clear "$ws" rex-upgrade-failed "rex was upgraded to $b"; }
      _steward_rex_report "steward: upgraded rex $a -> $b while every Rex agent was idle; $c." "$rows" "rex was upgraded and its server restarted" ;;
  esac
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
_steward_preview_sweep() { ( . "${BASH_SOURCE[0]%/*}/preview.sh"; preview_sweep ) || true; }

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

# ── idle build-tool daemons ──────────────────────────────────────────────────
#
# A Gradle daemon or Kotlin compile daemon (by main class,
# _serve_build_daemon_class; a GradleWorkerMain is a short-lived child of a
# daemon and never reported) holds hundreds of MB long after its build. One is
# IDLE when it has no live child other than another such daemon (a Gradle
# daemon starts the Kotlin daemon as its child), its CPU time (utime+stime) grew by less than
# CEL_BUILD_DAEMON_IDLE_CPU_SECONDS (default 2) since the previous tick, and it
# has been alive more than CEL_BUILD_DAEMON_IDLE_MIN minutes (default 30). The
# first tick that sees a daemon has no CPU history, so says nothing of it.
# Reported ONCE per pid+start - a reused pid is another daemon; busy and then
# idle again is the same one - to its owner: the CEL_INBOX_ME of the nearest
# ancestor that carries one, else the daemon's own (the environment of what
# started the build), else the agent whose directory it runs in
# (_serve_dir_owner: repo, lane, product, workspace root), else root. Only that
# one variable is read from any environ. A Gradle daemon's cwd is
# ~/.gradle/daemon/<version>, not the project: the project is the directory of
# a gradlew ancestor when there is one, else "its project". Nothing is stopped
# or signalled. A send to the owner that fails goes to root instead, once; when
# root's fails too it is offered again next tick.
# State, one line per live daemon, pruned of every other pid each tick:
#   <pid>:<start-ticks> <cpu-ticks> <seen-uptime> <idle-since-uptime|-> <reported 0|1>
_steward_build_daemons_state() { printf '%s' "${CEL_STEWARD_STATE:-$_STEWARD_STATE}.build-daemons"; }
_steward_inbox_me_of() { # <proc-pid-dir> -> its CEL_INBOX_ME; nothing else of the environ is kept
  local e
  { while IFS= read -r -d '' e || [ -n "$e" ]; do
      case "$e" in
        CEL_INBOX_ME=*)
          e="${e#CEL_INBOX_ME=}"
          [[ "$e" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && { printf '%s' "$e"; return 0; }
          return 1 ;;
      esac
    done < "$1/environ"; } 2>/dev/null
  return 1
}
_steward_gradlew_dir() { # <proc-pid-dir> -> the project a gradlew process runs for
  local a cwd n=0
  cwd="$(readlink -f "$1/cwd" 2>/dev/null)" && [ -n "$cwd" ] || return 1
  { while IFS= read -r -d '' a || [ -n "$a" ]; do
      n=$((n + 1))
      case "$a" in
        org.gradle.wrapper.GradleWrapperMain) printf '%s' "$cwd"; return 0 ;;
      esac
      # the script itself, or an interpreter's first argument - never a later word
      [ "$n" -le 2 ] || continue
      case "$a" in
        gradlew) printf '%s' "$cwd"; return 0 ;;
        /*/gradlew) a="${a%/gradlew}" ;;
        */gradlew) a="$cwd/${a%/gradlew}" ;;
        *) continue ;;
      esac
      readlink -f "$a" 2>/dev/null || printf '%s' "$a"
      return 0
    done < "$1/cmdline"; } 2>/dev/null
  return 1
}
_steward_build_daemon_report() { # <proc> <pid> <Gradle|Kotlin> <idle-min> <start-ticks>; uses the caller's ppid_of
  local proc="$1" pid="$2" kind="$3" idle="$4" p n=0 me="" holder="" project="" cwd rss=0 k v owner ws mbox how msg root_ws
  root_ws="$(registry_names 2>/dev/null | head -n1)"
  [ -n "$root_ws" ] || return 1
  cwd="$(readlink -f "$proc/$pid/cwd" 2>/dev/null)" && [ -n "$cwd" ] || cwd="?"
  { while read -r k v _; do
      [ "$k" = VmRSS: ] && [[ "$v" =~ ^[0-9]+$ ]] && { rss=$((v / 1024)); break; }
    done < "$proc/$pid/status"; } 2>/dev/null
  p="${ppid_of[$pid]:-}"
  while [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -gt 1 ] && [ "$n" -lt 64 ]; do
    n=$((n + 1))
    if [ -z "$me" ] && me="$(_steward_inbox_me_of "$proc/$p")"; then holder="$p"; fi
    if [ "$kind" = Gradle ] && [ -z "$project" ]; then project="$(_steward_gradlew_dir "$proc/$p")" || project=""; fi
    [ -n "$me" ] && { [ "$kind" != Gradle ] || [ -n "$project" ]; } && break
    p="${ppid_of[$p]:-}"
  done
  if [ -z "$me" ] && me="$(_steward_inbox_me_of "$proc/$pid")"; then holder="$pid"; fi
  if [ -n "$me" ]; then
    # the mailbox's workspace: the one the holder (or the project) is in
    mbox="$me"
    owner="$(_serve_dir_owner "${project:-$(readlink -f "$proc/$holder/cwd" 2>/dev/null)}")"
    case "$owner" in ""|*" outside") ws="$root_ws" ;; *) ws="${owner%% *}" ;; esac
  else
    owner="$(_serve_dir_owner "${project:-$cwd}")"
    case "$owner" in ""|*" outside") ws="$root_ws"; mbox=root ;; *) ws="${owner%% *}"; mbox="${owner#* }" ;; esac
  fi
  local check="kill $pid (check it is still a GradleDaemon / KotlinCompileDaemon first)"
  if [ "$kind" = Gradle ]; then how="./gradlew --stop in ${project:-its project} or $check"; else how="$check"; fi
  msg="steward: idle $kind daemon pid $pid, $rss MB, idle $idle min, cwd $cwd: stop it with $how. Nothing was stopped."
  # one inbox item per daemon: a shared fingerprint would fold a second idle
  # daemon into the first's open item
  local fp="idle-build-daemon-$pid-$5"
  cmd_inbox send "$mbox" "$msg" --from steward --workspace "$ws" --kind status --fp "$fp" >/dev/null 2>&1 && return 0
  # a mailbox that does not exist would refuse every tick forever: root is
  # told once instead, and that is the report
  if [ "$mbox" != root ] \
     && cmd_inbox send root "$msg (Not delivered to $mbox, so sent to root.)" --from steward --workspace "$root_ws" --kind status --fp "$fp" >/dev/null 2>&1; then
    return 0
  fi
  c_warn "idle $kind daemon pid $pid: note not delivered to $mbox ($ws) or root - retried next tick"
  return 1
}
_steward_build_daemons() {
  local proc="${CEL_SERVE_PROC_ROOT:-/proc}" up clk min cpu_s file d pid line a0 cls key age idle since rep out="" tmp
  local k c s i r
  local -a f=() daemons=()
  local -A ppid_of=() live_kids=() kind_of=() cpu_of=() start_of=() p_cpu=() p_seen=() p_since=() p_rep=()
  local comm kid busy preloaded=''
  { IFS=' .' read -r up _ < "$proc/uptime"; } 2>/dev/null || return 0
  [[ "$up" =~ ^[0-9]+$ ]] || return 0
  clk="$(getconf CLK_TCK 2>/dev/null)" || clk=100
  [[ "$clk" =~ ^[1-9][0-9]*$ ]] || clk=100
  min="${CEL_BUILD_DAEMON_IDLE_MIN:-30}"; [[ "$min" =~ ^[0-9]+$ ]] || min=30
  cpu_s="${CEL_BUILD_DAEMON_IDLE_CPU_SECONDS:-2}"; [[ "$cpu_s" =~ ^[0-9]+$ ]] || cpu_s=2
  file="$(_steward_build_daemons_state)"
  for d in "$proc"/[0-9]*; do
    pid="${d##*/}"; [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
    line=""; { IFS= read -r line < "$d/stat"; } 2>/dev/null || continue
    comm="${line#*(}"; comm="${comm%)*}"
    line="${line##*) }"; read -r -a f <<<"$line"
    [ "${#f[@]}" -ge 20 ] && [[ "${f[1]}" =~ ^[0-9]+$ && "${f[11]}" =~ ^[0-9]+$ && "${f[12]}" =~ ^[0-9]+$ && "${f[19]}" =~ ^[0-9]+$ ]] || continue
    ppid_of[$pid]="${f[1]}"
    case "${f[0]}" in Z|X|x) ;; *) live_kids[${f[1]}]+=" $pid" ;; esac
    # cmdline is read only for a java process (stat's comm), not every pid
    [ "$comm" = java ] || continue
    a0=""; { IFS= read -r -d '' a0 < "$d/cmdline"; } 2>/dev/null
    [ "${a0##*/}" = java ] || continue
    cls="$(_serve_build_daemon_class "$pid" "")" || continue
    case "$cls" in
      org.gradle.launcher.daemon.bootstrap.GradleDaemon) kind_of[$pid]=Gradle ;;
      org.jetbrains.kotlin.daemon.KotlinCompileDaemon) kind_of[$pid]=Kotlin ;;
      *) continue ;;
    esac
    cpu_of[$pid]=$((f[11] + f[12])); start_of[$pid]="${f[19]}"
    daemons+=("$pid")
  done
  if [ -f "$file" ]; then
    while read -r k c s i r; do
      [[ "$k" =~ ^[0-9]+:[0-9]+$ && "$c" =~ ^[0-9]+$ && "$s" =~ ^[0-9]+$ ]] || continue
      p_cpu[$k]="$c"; p_seen[$k]="$s"; p_since[$k]="$i"; p_rep[$k]="$r"
    done < "$file"
  fi
  for pid in "${daemons[@]}"; do
    key="$pid:${start_of[$pid]}"; since=-; idle=0
    rep="${p_rep[$key]:-0}"; [ "$rep" = 1 ] || rep=0
    # a live child is a build in progress - unless it is itself a daemon (a
    # Gradle daemon starts the Kotlin daemon as its child); a worker is not
    busy=""
    for kid in ${live_kids[$pid]:-}; do [ -n "${kind_of[$kid]:-}" ] || { busy=1; break; }; done
    if [ -n "${p_cpu[$key]:-}" ] && [ -z "$busy" ] \
       && [ $((cpu_of[$pid] - p_cpu[$key])) -lt $((cpu_s * clk)) ]; then
      idle=1; since="${p_since[$key]:-}"
      [[ "$since" =~ ^[0-9]+$ ]] || since="${p_seen[$key]}"
    fi
    age=$((up - start_of[$pid] / clk))
    if [ "$idle" = 1 ] && [ "$rep" = 0 ] && [ "$age" -gt $((min * 60)) ]; then
      # this tick's repos and common dirs, read here, once, not in each
      # report's owner subshell
      [ -n "$preloaded" ] || { _serve_owner_preload; preloaded=1; }
      _steward_build_daemon_report "$proc" "$pid" "${kind_of[$pid]}" $(((up - since) / 60)) "${start_of[$pid]}" && rep=1
    fi
    out+="$key ${cpu_of[$pid]} $up $since $rep"$'\n'
  done
  [ -n "$out" ] || [ -s "$file" ] || return 0
  mkdir -p "$(dirname "$file")" && tmp="$(mktemp "$file.XXXXXX")" || return 0
  printf '%s' "$out" > "$tmp" && mv -f "$tmp" "$file" || rm -f "$tmp"
}

# ── declared services ────────────────────────────────────────────────────────
#
# A service with a `health:` path is the only thing on this box that can be
# asked, rather than guessed at, whether it is working - so it is asked, once
# per tick. ONE down tick is a restart, a deploy, a laptop lid; TWO CONSECUTIVE
# down ticks is a service that is not coming back on its own, and that is the
# point at which root hears about it. The count lives beside the nudge state
# because it is the same kind of fact: what was true last time this ran.
# RESOLVED PER CALL, never captured at source time. The suite points
# CEL_STEWARD_STATE at a fixture AFTER sourcing this file; a path frozen when
# the library loaded would make every test count down-ticks in the real box's
# state file.
_steward_svc_state() {
  printf '%s' "${CEL_STEWARD_SVC_STATE:-${CEL_STEWARD_STATE:-$_STEWARD_STATE}.services}"
}

_steward_svc_read() { # <key> -> "<down-count> <restarted>"
  local f; f="$(_steward_svc_state)"
  awk -v k="$1" '$1 == k { c = $2; r = $3 } END { printf "%d %d", c + 0, r + 0 }' "$f" 2>/dev/null \
    || printf '0 0'
}

_steward_svc_write() { # <key> <down-count> <restarted>
  _steward_state_edit "$(_steward_svc_state)" _steward_state_set "$1" "$2" "$3"
}

_steward_services() {
  local ws
  for ws in $(registry_names); do
    _steward_services_for "$ws" "$(registry_path "$ws" || true)"
  done
  # ...and the box's own: the services no workspace declares, which is the
  # whole reason services.d exists.
  _steward_services_for box ""
}

# One workspace, or the box when <ws> is `box` and <wsdir> is empty. A box
# service's blocker goes to root in the first registered workspace (as the
# build-daemon and unledgered-server reports do): no agent reads a `box`
# mailbox, so a blocker raised there was heard by nobody.
_steward_services_for() { # <ws> <wsdir>
  local ws="$1" wsdir="$2" e name url health hauth restart port key count restarted msg last note where mws="$1"
  if [ "$ws" != box ]; then
    [ -n "$wsdir" ] || return 0
    [ -f "$wsdir/workspace.yaml" ] || return 0
  else
    mws="$(registry_names 2>/dev/null | head -n1)"; [ -n "$mws" ] || mws=box
  fi
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    health="$(printf '%s' "$e" | jq -r '.health // ""')"
    # No health path, no opinion. A port that is merely open is not evidence
    # a service works, and raising a blocker on a guess is how a watcher
    # earns the right to be ignored.
    [ -n "$health" ] || continue
    name="$(printf '%s' "$e" | jq -r '.name')"
    url="$(printf '%s' "$e" | jq -r '.url')"
    restart="$(printf '%s' "$e" | jq -r '.restart // ""')"
    port="$(svc_port_of_url "$url")"
    key="$ws/$name"
    read -r count restarted <<<"$(_steward_svc_read "$key")"
    hauth="$(printf '%s' "$e" | jq -r '.health_auth // ""')"
    if svc_listening "$port" && svc_health_ok "$port" "$health" "$hauth"; then
      _steward_svc_write "$key" 0 0
      [ "${count:-0}" -ge 2 ] && _steward_clear "$mws" "service-$ws-$name" \
        "$name is answering on :$port again"
      continue
    fi
    count=$((count + 1))
    note=""
    if [ "$count" -ge 2 ] && [ "$restart" = auto ] && [ "${restarted:-0}" -eq 0 ]; then
      # ONE restart per condition, not one per tick. A service that dies on
      # start would otherwise be restarted every five minutes forever, and
      # the blocker would never say anything a human could act on.
      ( svc_restart "$wsdir" "$name" ) >/dev/null 2>&1 || true
      restarted=1
      note=" I restarted it once (restart: auto) and it did not come back."
    fi
    _steward_svc_write "$key" "$count" "$restarted"
    [ "$count" -ge 2 ] || { c_warn "$ws: $name did not answer on :$port (first miss)"; continue; }
    last="$(svc_last_log_line "$wsdir" "$name" 2>/dev/null || true)"
    # A box service is addressed without --workspace, because it has none and
    # a copy-pasted command that names one would fail in front of whoever is
    # trying to fix it at 2am.
    where=" --workspace $ws"; [ "$ws" = box ] && where=""
    msg="steward: service $name ($ws) is down - nothing answered $health on :$port for two consecutive ticks.${note} Last line of its pane: ${last:-nothing to read}. Start it with 'cel services start $name$where' or read it with 'cel services logs $name$where'."
    c_err "$msg"
    _steward_raise "$mws" "service-$ws-$name" blocked "$msg"
  done < <(if [ "$ws" = box ]; then _svc_box; else _svc_declared "$wsdir"; fi)
}
