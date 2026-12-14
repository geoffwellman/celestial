# shellcheck shell=bash
# RANKING WHAT IS LEFT IN A MAILBOX.
#
# Runs over the UNREAD set only: ranking orders what is waiting, it is not a
# way of living with an unread pile. `cel inbox open --ranked` (Rust) hands
# it that set - the reader's unread records, one JSON line each on stdin, a
# look that moves no cursor - and names the score cache (CEL_TRIAGE_CACHE,
# triage.cache in the inbox folder).
#
# WHAT THE MODEL DOES, AND ONLY THAT: it supplies a LEVEL per message. Counts,
# ages, ordering, the cut and the fallback are the code's. A classifier that
# also decided how many lines to draw would be a classifier whose bad day is
# an operator's missing escalation - so below `triage.min_confidence` a
# message keeps its kind's default rank and an unreachable model degrades to
# the plain kind ordering rather than losing anything.
#
# One request, one `score` question per message: the decisions endpoint
# evaluates every question in a request in parallel, and the messages share no
# state, so a question each is the shape that fits. `score` returns a
# probability-weighted position over ORDERED LEVEL DESCRIPTIONS, which is a
# thing a classifier can do - "rate this 0-3" is not.
[ -n "${_CEL_TRIAGE:-}" ] && return 0
_CEL_TRIAGE=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"

# The levels, concrete and in order. Vague levels ("high", "medium") make a
# classifier guess at the rubric; these say what a person would DO.
#
# They travel as `criteria`, the endpoint's own name for the set; `levels:` is
# rejected with a 400.
TRIAGE_LEVELS='[
  "informational - a person never needs to act",
  "useful context - read when convenient",
  "needs an answer, but not today",
  "blocking work right now - answer first"
]'

# Below the floor the model is guessing, and a guess must not be able to push
# an escalation under a status line. The kind's own default stands instead,
# so the degraded path is the plain kind ordering.
triage_min_confidence() {
  local v; v="$(cel_config_get triage min_confidence)"
  [ -n "$v" ] || v=0.6
  printf '%s' "$v"
}

triage_top_n() {
  local v; v="$(cel_config_get inbox top_n)"
  case "$v" in ''|*[!0-9]*) v=3 ;; esac
  printf '%s' "$v"
}

# One line per scored id: `<id><TAB><rank>`. A FILE, not a process cache: the
# dashboard polls every few seconds and the shell is a fresh process every
# time, so an in-memory cache would be a score per draw - a provider bill per
# operator per day. A message is scored once and never again; ids are
# immutable and so is the text behind them. Where it is is the inbox's to
# say.
_triage_cache_file() {
  printf '%s' "${CEL_TRIAGE_CACHE:?cel inbox open --ranked names the triage cache}"
}

_triage_cached() { # <id> -> rank, or nothing
  local f; f="$(_triage_cache_file)"
  [ -f "$f" ] || return 0
  awk -F'\t' -v id="$1" '$1 == id { print $2; exit }' "$f"
}

_triage_remember() { # <id> <rank>
  local f; f="$(_triage_cache_file)"
  mkdir -p "$(dirname "$f")"
  printf '%s\t%s\n' "$1" "$2" >> "$f"
}

# Where the decisions endpoint is. The `classifier.router` block in config.yaml
# already names a provider, a model and a key for exactly this kind of
# question, so triage reuses it rather than asking an operator to configure a
# second one.
triage_decisions_url() { # <provider> <api>
  [ -n "${2:-}" ] || return 0
  case "$1" in
    typesafe) printf '%s' "$2" ;;
    *) printf '%s' "$2" | sed -E 's#/v1/chat/completions/?$#/alpha/decisions#' ;;
  esac
}

# The classifier's route: "<provider><TAB><chat endpoint><TAB><key>", read from the box's
# classifier.router (or the older classifier keys), or nothing when the box has no key or no
# endpoint for the provider. The ranker's decisions call and the risk checkpoint's explanation
# (lib/checkpoint.sh) both post through it, so neither carries a key or a provider of its own.
_triage_route() {
  local provider key_env key api
  provider="$(cel_config_get classifier.router provider)"
  [ -n "$provider" ] || provider=openrouter
  key_env="$(cel_config_get classifier.router key_env)"
  [ -n "$key_env" ] || key_env="$(cel_config_get classifier key_env)"
  [ -n "$key_env" ] || key_env="$(provider_get "$provider" key_env)"
  key="${key_env:+${!key_env:-}}"
  [ -n "$key" ] || key="$(cel_config_get classifier key)"
  [ -n "$key" ] || return 1
  api="$(provider_get "$provider" api)"
  [ -n "$api" ] || return 1
  printf '%s\t%s\t%s' "$provider" "$api" "$key"
}

# The one HTTP call. CEL_TRIAGE_POST names a command to run instead of curl -
# the seam a test drives this through, so the suite never needs a key, a
# network or anybody's credit. Body on stdin, JSON document on stdout.
_triage_post() { # <body on stdin>
  if [ -n "${CEL_TRIAGE_POST:-}" ]; then
    [ -x "${CEL_TRIAGE_POST}" ] || return 1
    "$CEL_TRIAGE_POST" || return 1
    return 0
  fi
  have curl || return 1
  local route provider api key url
  route="$(_triage_route)" || return 1
  IFS=$'\t' read -r provider api key <<<"$route"
  url="$(triage_decisions_url "$provider" "$api")"
  [ -n "$url" ] || return 1
  # Ten seconds, NO RETRIES, exactly as liveness's router: a ranker that
  # retries costs most on the days the provider is unwell, and the fallback is
  # already a working path.
  _triage_bearer_post "${CEL_TRIAGE_TIMEOUT:-10}" "$url" "$key"
}

# THE BEARER KEY NEVER TRAVELS IN CURL'S ARGV (where ps would show it): the headers go in a mode-600 file
# that curl reads with -H @file, removed as curl returns. Body on stdin; curl's status is returned.
_triage_bearer_post() { # <seconds> <url> <key>
  # A subshell, so its traps are its own: the header file goes on EXIT, and on the signals that end the post. The traps
  # are set, and the file's name known, before the file exists, so a signal at any moment leaves no key behind.
  (
    hdr="${TMPDIR:-/tmp}/cel-triage-hdr.$BASHPID.$RANDOM"
    trap 'rm -f "$hdr"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    ( set -C; umask 077; printf 'content-type: application/json\nauthorization: Bearer %s\n' "$3" > "$hdr" ) 2>/dev/null || exit 1
    curl -fsS --max-time "$1" -H "@$hdr" --data-binary @- "$2" 2>/dev/null
  )
}

# Score every message that has no cached rank, in ONE request. Reads JSON
# lines on stdin, writes nothing but the cache.
_triage_score() { # <json-lines on stdin>
  local pending body doc
  pending="$(cat)"
  [ -n "$pending" ] || return 0
  # Every pending id gets exactly ONE cache line before this returns: a real
  # rank when the model gave a confident answer, the fallback marker '-' when
  # it did not - below the floor, unreachable, or failing. '-' means "the kind
  # default stands for this id" and is what stops a message the model is unsure
  # about, or a box with no reachable model, from being re-posted on every
  # ten-second redraw. It is distinct from an UNSCORED id, which has no line at
  # all and is asked once. Without it the two leaks this closes each spent a
  # whole redraw interval in a doomed or repeated call: a below-floor answer
  # wrote nothing and was re-asked forever, and a failed post did the same.
  local all_ids; all_ids="$(printf '%s\n' "$pending" | jq -r '.id')"
  body="$(printf '%s\n' "$pending" | jq -sc --argjson levels "$TRIAGE_LEVELS" \
    --arg model "$(cel_config_get classifier.router model)" '
    {model: $model,
     state: {messages: map({id: .id, kind: .kind, from: .from, ts: .ts, message: .message})},
     questions: (map({key: ("m_" + .id),
                      value: {type: "score",
                              instructions: ("How much does this message need the operator right now? "
                                             + .kind + " from " + .from + ": " + .message),
                              criteria: $levels}}) | from_entries)}')"
  if ! doc="$(printf '%s' "$body" | _triage_post)" || [ -z "$doc" ]; then
    # Unreachable, failing or empty answer: remember the fallback for all of
    # them so the doomed call is made at most once, not once per draw.
    local mid
    while IFS= read -r mid; do
      [ -n "$mid" ] && _triage_remember "$mid" '-'
    done <<< "$all_ids"
    return 1
  fi
  # The endpoint spells an answer several ways depending on the provider in
  # front of it. Read defensively: an unreadable or below-floor answer is
  # ABSENT, and absent means the kind's default stands - recorded as '-' so the
  # message is not asked about again.
  local floor; floor="$(triage_min_confidence)"
  local scored; scored="$(printf '%s' "$doc" | jq -r --argjson floor "$floor" '
    (.answers // {}) | to_entries[]
    | .key as $k | .value as $a
    | ((if ($a | type) == "object" then ($a.score // $a.value // $a.level) else $a end) | tonumber?) as $v
    | ((if ($a | type) == "object" then ($a.confidence // $a.probability // 1) else 1 end) | tonumber?) as $c
    | select($v != null and $c != null and $c >= $floor)
    | [($k | sub("^m_"; "")), ($v | round)] | @tsv' 2>/dev/null || true)"
  local mid rank
  while IFS= read -r mid; do
    [ -n "$mid" ] || continue
    rank="$(printf '%s\n' "$scored" | awk -F'\t' -v id="$mid" '$1 == id { print $2; exit }')"
    if [ -n "$rank" ]; then
      _triage_remember "$mid" "$rank"
    else
      _triage_remember "$mid" '-'
    fi
  done <<< "$all_ids"
}

# The unread mail on stdin, each item carrying a `rank`, highest first.
# THE ORDERING IS THE CODE'S: rank descending, then oldest first, so the line
# at the top is the most urgent thing that has been waiting longest.
triage_ranked() { # <unread records on stdin>
  local items; items="$(cat)"
  [ -n "$items" ] || return 0
  local cached unscored id
  unscored=""
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    cached="$(_triage_cached "$id")"
    [ -n "$cached" ] || unscored="$unscored$id
"
  done < <(printf '%s\n' "$items" | jq -r '.id')
  if [ -n "$unscored" ]; then
    printf '%s\n' "$items" \
      | jq -c --arg ids "$unscored" '. as $m | select(($ids | split("\n")) | index($m.id))' \
      | _triage_score || true
  fi
  # One pass over the cache in jq rather than a shell loop per message: a
  # mailbox with hundreds of unread items is exactly the case this exists for.
  # Unscored kinds fall back to what they mean: a blocker is somebody stopped,
  # a decision or an escalation wants an answer, status wants nothing.
  local cache raw; cache="$(_triage_cache_file)"
  raw="$(cat "$cache" 2>/dev/null || true)"
  printf '%s\n' "$items" | jq -sc --arg raw "$raw" '
    ($raw | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: (.[1] | tonumber? // null)})
      | from_entries) as $ranks
    | map(. + {rank: ($ranks[.id]
        // (if .kind == "blocked" then 3
            elif .kind == "decision" or .kind == "escalation" then 2
            elif .kind == "update" then 1 else 0 end))})
    | sort_by([(0 - .rank), .ts, .id])
    | .[]'
}

# The top `inbox.top_n`, one line each, then `and N more`. The cut is here,
# not in the model: a ranker that also decided how much to show would be able
# to hide something by scoring it low AND shortening the list.
triage_render() { # [json] <unread records on stdin>
  local json="${1:-0}" n top ranked
  ranked="$(triage_ranked)" || return 1
  [ -n "$ranked" ] || return 0
  if [ "$json" = 1 ]; then printf '%s\n' "$ranked"; return 0; fi
  top="$(triage_top_n)"
  n="$(printf '%s\n' "$ranked" | grep -c . || true)"
  printf '%s\n' "$ranked" | head -n "$top" \
    | jq -r '"\(.rank) [\(.ts[11:16]) \(.kind) from \(.from)] \(.message)"'
  [ "${n:-0}" -gt "$top" ] && printf 'and %s more\n' "$(( n - top ))"
  return 0
}
