# shellcheck shell=bash
# THE STEWARD STEPS THAT ARE STILL BASH: the solo sweep, the team sweep and
# the duplicate-runtime check (lib.rs STEPS in rust/crates/cel-steward runs
# them by name through the tick's bridge shell). Every other step is native.
# Here are the three and the helpers only they use; what they share with the
# native steps' bridge calls (the state file's edits, _steward_due,
# _steward_pr_nudge, the held decisions) stays in lib/steward.sh, which
# sources this file.
[ -n "${_CEL_STEWARD_LEGACY:-}" ] && return 0
_CEL_STEWARD_LEGACY=1

# The state edits only these steps make (lib/steward.sh _steward_state_edit).
_steward_state_note() { # <key> <now>: record now unless already recorded
  awk -v k="$1" -v now="$2" '{ print } $1 == k { f = 1 } END { if (f) exit 1; print k, now }'
}
_steward_state_drop() { # <key>: drop the record; fail when there is none
  awk -v k="$1" '$1 == k { f = 1; next } { print } END { exit !f }'
}

_steward_forget() { # <key>
  _steward_state_edit "$_STEWARD_STATE" _steward_state_drop "$1" || true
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
  local ids id last
  # a mailbox that does not parse says nothing this tick: unknown is not absent
  ids="$(cmd_inbox open --fp "$2" --from steward --for root --workspace "$1")" || return 0
  id="${ids##*$'\n'}"
  if [ -n "$id" ]; then
    # a mailbox that cannot be exported says nothing this tick either: unknown is not absent
    last="$(set -o pipefail; cmd_inbox export --workspace "$1" 2>/dev/null | jq -r -s --arg i "$id" \
      '[.[] | select(.id == $i or (.kind == "update" and .ref == $i)) | .message] | last // ""' 2>/dev/null)" || return 0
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
  local to="${4:-root}" ids; ids="$(cmd_inbox open --fp "$2" --from steward --for "$to" --workspace "$1")" || return 0
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086 # ids are digits, one per line
  _steward_clear_ids_to "$1" "$to" "$3" $ids
}

# A NUDGE IS MAIL. Every recipient gets a rate-limited inbox
# message; the runtime controls when it can be delivered to an agent turn.
_steward_nudge() { # <mailbox> <workspace> <key> <message>
  _steward_due "$3" || return 0
  _steward_mail "$@" || return 0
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
  _STEWARD_SOLO_SKIP=()
  # THE REPOS THE NATIVE LOOK SAYS ARE QUIET (rust/crates/cel-steward/src/steps/solo.rs), one <wsdir>|<repo> a line: skipped below
  while IFS= read -r key; do [ -z "$key" ] || _STEWARD_SOLO_SKIP["$key"]=1; done <<<"${_STEWARD_SOLO_QUIET:-}"
  for ws in $(registry_names); do
    wsdir="$(registry_path "$ws")" || continue
    [ -f "$wsdir/workspace.yaml" ] || continue
    for product in $(ws_product_names "$wsdir"); do
      [ "$(ws_build_mode "$wsdir" "$product")" = solo ] || continue
      # read here, in this shell, so the lists below (each in its own
      # subshell) reuse this tick's one listing per repo (solo_owned_prs_load)
      if [ "${_SOLO_OWNED_REUSE:-0}" = 1 ]; then
        while IFS= read -r repo; do
          # the repo's review policy too (review-policy.sh review_extra_entries): kept for this tick's subshells
          [ -z "$repo" ] || [ -n "${_STEWARD_SOLO_SKIP[$wsdir|$repo]+x}" ] || { solo_owned_prs_load "$wsdir" "$repo" || true; review_extra_entries "$wsdir" "$repo" >/dev/null 2>&1 || true; }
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
  _STEWARD_SOLO_SKIP=()
}

# WHETHER A REPO'S SOLO PASS RUNS AT ALL IS THE NATIVE LOOK'S (rust/crates/cel-steward/src/steps/solo.rs): the tick runs
# this sweep only when that look says some repo may owe, and names the repos it says are quiet in _STEWARD_SOLO_QUIET
# (`<wsdir>|<repo>` a line). Those are skipped here: no listing is read for them and no forge call is made.
# The changes verdicts the full pass reads: one `<num>\t<head>` line per `changes` verdict at a 40-hex head, for <repo>#.
_SOLO_CHANGES_JQ='if type == "object" then . else error("not an object") end
  | to_entries[] | select((.key | startswith($p)) and (.key | ltrimstr($p) | test("^[0-9]+$"))
                        and .value.verdict? == "changes" and ((.value.head? // "") | test("^[0-9a-f]{40}$")))
  | [(.key | ltrimstr($p)), .value.head] | @tsv'
_steward_solo_changes_key() { printf 'solo-changes-%s-%s-%s-%s' "$1" "$2" "$3" "${4:0:12}"; } # <ws> <repo> <pr> <head>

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
    [ -z "${_STEWARD_SOLO_SKIP[$wsdir|$repo]+x}" ] || continue
    pending=()
    while IFS=$'\t' read -r num vhead; do
      [ -n "$num" ] || continue
      _steward_pr_held "$ws" "$wsdir" "$repo" "$num" && continue
      _steward_state_has "$(_steward_solo_changes_key "$ws" "$repo" "$num" "$vhead")" && continue
      _steward_state_within "solo-changes-idle-$ws-$repo-$num-${vhead:0:12}" 86400 && continue
      pending+=("$num $vhead")
    done < <(printf '%s' "$verdicts" | jq -r --arg p "$repo#" "$_SOLO_CHANGES_JQ" 2>/dev/null || true)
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
_STEWARD_TEAM_KEEP_MAX=3600
_STEWARD_TEAM_LIB="${BASH_SOURCE[0]}"
_STEWARD_KEYS=()
_steward_team_sweep() {
  local ws wsdir dir feature out lead age kind a b c now k
  local -A bad
  printf -v now '%(%s)T' -1
  for ws in $(registry_names); do
    wsdir="$(registry_path "$ws")" || continue
    bad=()
    for dir in "$wsdir/.cel/teams"/*/; do
      dir="${dir%/}"; feature="${dir##*/}"
      # a directory without a team.json is not a team (yet)
      [ -e "$dir/team.json" ] || continue
      _steward_team_answer "$ws" "$dir" "$feature" "$now"; out="$_TEAM_OUT"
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
      # every field is non-empty ("-" for an unknown time or repo): IFS tab is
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
    _steward_keys_with "team-bad/$ws/"
    for k in "${_STEWARD_KEYS[@]}"; do
      feature="${k#"team-bad/$ws/"}"
      [ -z "${bad["$feature"]:-}" ] || continue
      _steward_clear "$ws" "team-bad-$feature" "team $feature in $ws is gone (no team.json any more)"
      _steward_forget "$k"
    done
  done
}

# One team's files, read into what the sweep acts on: `bad\t<why>` alone, or
# `lead\t<alias>`, then `reserved\t<alias>\t<since-epoch|->\t<role>` per overdue
# reservation and `stale\t<repo>\t<candidate>\t<verdicts>` per repo.
# events.jsonl is append-only, so its last line can be one still being
# written: an unparseable line is passed over, never a reason to stop.
_steward_team_read() { # <dir> <feature> <now>
  local dir="$1" team events verdicts='[]' body
  team="$(jq -c . "$dir/team.json" 2>/dev/null)" && [ -n "$team" ] \
    || { printf 'bad\tteam.json does not parse'; return 0; }
  if [ -s "$dir/verdicts.json" ]; then
    verdicts="$(jq -c 'if type == "array" then . elif type == "object" then [.[]] else error("no") end' "$dir/verdicts.json" 2>/dev/null)" \
      || { printf 'bad\tverdicts.json does not parse'; return 0; }
  fi
  # events.jsonl: an absent file is no events; one that cannot be read is a failed read (a torn last line is passed over).
  # The one jq that reads it cannot be followed by a second, whose failure would read as no events at all.
  events='[]'
  if [ -e "$dir/events.jsonl" ]; then
    events="$(jq -cRn '[inputs | fromjson? | select(type == "object")]' "$dir/events.jsonl" 2>/dev/null)" && [ -n "$events" ] \
      || { printf 'bad\tevents.jsonl could not be read'; return 0; }
  fi
  # ONE JQ, NO PROCESS SUBSTITUTION (b281): the team, the events and the verdicts are three JSON texts on its input, read in
  # turn. A failure of that jq is the read's failure: its partial output is dropped, never said as an answer.
  body="$(jq -rn --arg feature "$2" --argjson now "$3" --argjson max "$_STEWARD_TEAM_RESERVED_SECS" '
    def ep: if type == "number" then . elif type == "string"
      then (sub("\\.[0-9]+"; "") | sub("[+]00:?00$"; "Z") | (try fromdateiso8601 catch null)) else null end;
    def bad($w): "bad\t" + $w;
    input as $tm | input as $ev | input as $vs | $tm
    | if type != "object" then bad("team.json is not an object")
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
          | "stale\t\(.[0].repo | if . == "" then "-" else . end)\t\($cand[.[0].repo])\t"
            + (map("\(.role // "?")\(if (.focus | type) == "string" and .focus != "" then "/" + .focus else "" end) \(.verdict // "?") at \(.head[0:12])") | join(", ")))
      end),
      (([.members[] | select(.state == "reserved") | . as $m
          | ([$ev[] | select(.type == "member.reserved" and (.data.alias? // "") == $m.alias) | .ts] | last) as $rts
          | (($rts | ep) // ($m.created | ep)) as $since
          | select($since != null and ($now - $since) < $max) | ($since + $max | floor)] | min) as $t
        | "until\t\(if $t == null then "-" else ($t | tostring) end)")
    end' 2>/dev/null <<< "$team"$'\n'"$events"$'\n'"$verdicts")" \
    && [ -n "$body" ] || { printf 'bad\tteam.json could not be read'; return 0; }
  printf '%s\n' "$body"
}

# THE TEAM'S ANSWER IS KEPT (b281 part 6). What the sweep nudges about is a function of the team's own files, and of the
# clock only where a reservation comes due: a member overdue at a known moment. So an answer is kept under the change time,
# size and inode of each file it reads (team.json, verdicts.json, events.jsonl; `-` when one is absent) and of this file (the
# program), and the reserved window. It is used only while those read the same and the clock is before the earliest moment a
# reservation not yet overdue comes due, and an hour at most (review.rs held_until). A read that failed is never kept, and
# nor is one whose files changed in the second it was read: the stamp would then match a later change made in that same second.
# Each record is one state line: `team-read/<ws>/<feature> <until> <stamp> <body>`, the body's tabs as \x1f, its newlines as
# \x1e and a \x1d at its end (so no space in it is lost to `read`). A body with those bytes in it is never kept.
_steward_team_stamp() { # <dir>: _TEAM_STAMP (the stamps, then the window), _TEAM_NEWEST (the newest change time); 1 when an input cannot be read
  local dir="$1" f t s i n=0 j
  local -a paths=() lines=() present=() fs=(team.json verdicts.json events.jsonl)
  for f in "${fs[@]}"; do
    if [ -e "$dir/$f" ]; then
      [ -r "$dir/$f" ] || return 1
      paths+=("$dir/$f"); present+=(1)
    else
      present+=(0)
    fi
  done
  paths+=("$_STEWARD_TEAM_LIB")
  local st
  st="$(stat -L -c '%Z %s %i' -- "${paths[@]}" 2>/dev/null)" || return 1
  mapfile -t lines <<< "$st"
  [ "${#lines[@]}" -eq "${#paths[@]}" ] || return 1
  _TEAM_STAMP="" _TEAM_NEWEST=0
  for j in 0 1 2; do
    if [ "${present[j]}" = 1 ]; then
      read -r t s i <<< "${lines[n]}"; n=$((n + 1))
      _TEAM_STAMP+="$t:$s:$i,"
      [ "$t" -le "$_TEAM_NEWEST" ] || _TEAM_NEWEST="$t"
    else
      _TEAM_STAMP+="-,"
    fi
  done
  read -r t s i <<< "${lines[n]}"
  _TEAM_STAMP+="$t:$s:$i|$_STEWARD_TEAM_RESERVED_SECS"
  [ "$t" -le "$_TEAM_NEWEST" ] || _TEAM_NEWEST="$t"
}
_steward_team_recorded() { # <key>: _TEAM_REC, the value of the key's last record in the state file; 1 when there is none
  local name rest found=0
  _TEAM_REC=""
  [ -r "$_STEWARD_STATE" ] || return 1
  while read -r name rest || [ -n "$name" ]; do
    if [ "$name" = "$1" ]; then _TEAM_REC="$rest"; found=1; fi
  done < "$_STEWARD_STATE"
  [ "$found" = 1 ]
}
_steward_team_enc() { # <body>: _TEAM_ENC, the body on one line (see above)
  local s="$1"
  s="${s//$'\t'/$'\x1f'}"; s="${s//$'\n'/$'\x1e'}"
  _TEAM_ENC="$s"$'\x1d'
}
_steward_team_put() { # the state file on stdin, the record of TEAM_KEY replaced by TEAM_LINE (ENVIRON: no escape processing)
  awk 'BEGIN { k = ENVIRON["TEAM_KEY"] } $1 != k { print } END { print ENVIRON["TEAM_LINE"] }'
}
_steward_keys_with() { # <prefix>: _STEWARD_KEYS, the state file's keys that start with it (builtins only)
  local name _rest
  _STEWARD_KEYS=()
  [ -r "$_STEWARD_STATE" ] || return 0
  while read -r name _rest || [ -n "$name" ]; do
    [[ "$name" == "$1"* ]] && _STEWARD_KEYS+=("$name")
  done < "$_STEWARD_STATE"
  return 0
}
# _TEAM_OUT: the team's answer as _steward_team_read says it (its body, without the until line), kept or read now.
_steward_team_answer() { # <ws> <dir> <feature> <now>
  local ws="$1" dir="$2" feature="$3" now="$4" key stamp newest stampable=0 expiry rec_stamp enc body="" ln read_until=""
  key="team-read/$ws/$feature"
  if _steward_team_stamp "$dir"; then stampable=1; fi
  stamp="$_TEAM_STAMP" newest="$_TEAM_NEWEST"
  if [ "$stampable" = 1 ] && _steward_team_recorded "$key"; then
    read -r expiry rec_stamp enc <<< "$_TEAM_REC"
    if [ "$rec_stamp" = "$stamp" ] && [[ "$expiry" =~ ^[0-9]+$ ]] && [ "$now" -lt "$expiry" ] \
      && [[ "$enc" == *$'\x1d' ]]; then
      enc="${enc%$'\x1d'}"; enc="${enc//$'\x1f'/$'\t'}"; _TEAM_OUT="${enc//$'\x1e'/$'\n'}"
      return 0
    fi
  fi
  _TEAM_OUT="$(_steward_team_read "$dir" "$feature" "$now")"
  while IFS= read -r ln; do
    case "$ln" in
      until$'\t'*) read_until="${ln#until$'\t'}" ;;
      *) body+="$ln"$'\n' ;;
    esac
  done <<< "$_TEAM_OUT"
  _TEAM_OUT="${body%$'\n'}"
  # a read that failed, or whose inputs moved in the second it was read, is not kept
  [ "$stampable" = 1 ] && [ "$newest" -lt "$now" ] && { [ "$read_until" = - ] || [[ "$read_until" =~ ^[0-9]+$ ]]; } \
    && [ -n "$_TEAM_OUT" ] && [ "${_TEAM_OUT%%$'\t'*}" != bad ] || return 0
  case "$_TEAM_OUT" in *$'\x1d'*|*$'\x1e'*|*$'\x1f'*) return 0 ;; esac
  # the answer is read again at the reservation's due moment, and an hour on at the latest
  expiry=$((now + _STEWARD_TEAM_KEEP_MAX))
  if [[ "$read_until" =~ ^[0-9]+$ ]] && [ "$read_until" -lt "$expiry" ]; then expiry="$read_until"; fi
  _steward_team_enc "$_TEAM_OUT"
  TEAM_KEY="$key" TEAM_LINE="$key $expiry $stamp $_TEAM_ENC" \
    _steward_state_edit "$_STEWARD_STATE" _steward_team_put || true
}

# ── which workspace hears about the box ──────────────────────────────────────
# The Rex server is box-wide, so what the steward says about it goes to the
# root mailbox of the first workspace it touched (core reads them all) - the
# rule the native Rex steps keep (rust/crates/cel-steward/src/steps/rex.rs).
#
# `| sed -n 1p`, NEVER `| head -1`, on anything that can be long. bin/cel runs
# under `set -euo pipefail`: when `head` closes the pipe after one line the
# producer takes SIGPIPE, the pipeline's status is 141, and `set -e` ends the
# tick right there - silently - once the input passes a pipe buffer in size.
# sed reads to the end and exits 0.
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
_steward_twice_runtimes() { # [ws]: the workspace the summary goes to (_steward_lane_duplicates reads it once)
  local ws="${1:-}" rows name cwd reg pid pane argv list="" msg
  [ -n "$ws" ] || ws="$(_steward_rex_ws)"; [ -n "$ws" ] || return 0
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

# THE STEP THE TICK RUNS AS lane_duplicates (rust/crates/cel-steward lib.rs names
# it by this function): the agents that run twice, then the omp agents whose own
# model calls fail. Both read the same Rex receipts.
_steward_lane_duplicates() {
  local ws
  ws="$(_steward_rex_ws)"; [ -n "$ws" ] || return 0
  _steward_twice_runtimes "$ws" || true
  _steward_omp_failures "$ws"
}

# AN OMP AGENT WHOSE MODEL CALLS FAIL (b223, run_omp_failures): its models.yml did
# not load, so every custom provider is off, or a call found no API key. One open
# item for the set of such agents, updated only when the set changes, cleared
# once no agent is failing within the window. Names the restart in place on its
# saved session and model; never a clock time, so the item does not drift.
_steward_omp_failures() { # [ws]: the workspace the summary goes to (_steward_lane_duplicates reads it once)
  local ws="${1:-}" rows name role cause restart list="" msg
  [ -n "$ws" ] || ws="$(_steward_rex_ws)"; [ -n "$ws" ] || return 0
  if ! rows="$(run_omp_failures)"; then
    c_warn "a Rex receipt is unreadable - the omp model-call check skipped this tick"; return 0
  fi
  if [ -z "$rows" ]; then
    _steward_clear "$ws" agent-omp-models "no omp agent is failing its model calls any more"
    return 0
  fi
  while IFS=$'\t' read -r name role cause restart; do
    [ -n "$name" ] || continue
    list+="${list:+; }$name ($role): $cause - restart it in place on its saved session and model: $restart"
  done <<<"$rows"
  msg="steward: an omp agent's model calls are failing - $list. Restart it in place; its session and model are kept."
  c_err "$msg"
  _steward_raise_on_change "$ws" agent-omp-models blocked "$msg"
}
