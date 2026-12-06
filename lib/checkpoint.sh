# shellcheck shell=bash
# THE RISK CHECKPOINT, RECORD-ONLY (factory plan P8; docs/checkpoint.md).
#
#   cel checkpoint record <repo>#<n>   make and record the call on a PR's head
#   cel checkpoint show <repo>#<n>     the calls recorded for a PR, one per head
#   cel checkpoint list                the latest calls, every product
#
# A call is land, ask or block, from the base map's hard floors, process
# signals and a score (rules r1, tools/checkpoint/checkpoint.py). In
# record-only mode a call changes nothing: `cel pr land` records one just
# before it merges and merges whatever the call says, and the record verb
# records a PR that is not landing. The records start the checkpoint's
# learning clock; labelling them against what really happened comes next.
#
# WHAT IS JUDGED, AND FROM WHERE. The diff is git's, between the base
# branch's merge base and the PR's head as the forge serves it
# (refs/pull/<n>/head, which GitHub and Forgejo both serve) - fetched into
# the workspace's own checkout of the repo, never read from an agent's
# worktree. The repo's own rules (.cel/checkpoint/rules.json) are read from
# the base branch's tip, never from the head being judged, and the product's
# overlay from the committed workspace.yaml (products[].checkpoint), never
# from a box's workspace.local.yaml. Both only ADD paths: neither can lower a
# built-in floor.
#
# THE RECORD: one JSON line per call in <ws>/.cel/checkpoint/<product>.jsonl,
# append-only and keyed by the head: a PR's head is called once, and a later
# record or land at the same head shows that call instead of making another.
# Agents read it (show, list, or the file); only this file's two writers -
# the land step and the record verb - write it (lib/guard.sh refuses an
# agent's edit or shell write there).
[ -n "${_CEL_CHECKPOINT:-}" ] && return 0
_CEL_CHECKPOINT=1
# shellcheck source=lib/solo.sh
. "${BASH_SOURCE[0]%/*}/solo.sh"  # _solo_resolve, _solo_forge, the review and author rules land applies
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"

CHECKPOINT_RULES=r1

checkpoint_dir()  { printf '%s/.cel/checkpoint' "$1"; }              # <wsdir>
checkpoint_file() { printf '%s/%s.jsonl' "$(checkpoint_dir "$1")" "$2"; } # <wsdir> <product>

# Every record in a product's file, one compact JSON object a line; a line
# that does not parse is skipped, never fatal - one torn line must not hide
# every other call. _checkpoint_records gives the calls; _checkpoint_lines
# the calls and the land steps that ran out of time (kind "timeout").
_checkpoint_records() { # <file>
  [ -f "$1" ] || return 0
  jq -cR 'fromjson? | select(type == "object" and .kind == "call")' "$1" 2>/dev/null || true
}
_checkpoint_lines() { # <file>
  [ -f "$1" ] || return 0
  jq -cR 'fromjson? | select(type == "object" and (.kind == "call" or .kind == "timeout"))' "$1" 2>/dev/null || true
}

# The call recorded for <repo>#<pr> at <head>, or nothing.
checkpoint_find() { # <file> <repo> <pr> <head>
  _checkpoint_records "$1" | jq -c --arg r "$2" --arg n "$3" --arg h "$4" \
    'select(.repo == $r and (.pr | tostring) == $n and .head == $h)' | head -n 1
}

# A FORGE READ UNDER ITS OWN DEADLINE: lib/solo.sh's function, in a bash of
# its own that `timeout` can end (CEL_CHECKPOINT_FORGE_TIMEOUT, default 20s).
# A read that runs out is unread - the fact is null, never waited for.
_ck_timed() { # <function> <args...>
  timeout -k 2 "${CEL_CHECKPOINT_FORGE_TIMEOUT:-20}" bash -c '. "$CEL_ROOT/lib/solo.sh" && "$@"' ck-forge "$@"
}

# THE FACTS THE CALL NEEDS FROM THE FORGE, by the rules `cel pr land` applies
# (lib/solo.sh): whose PR it is, its checks and approvals at this head, the
# QA word, review rounds and CI failures on the branch. A fact that cannot be
# read is null - unknown, never a guess.
checkpoint_facts() { # <wsdir> <repo> <pr> <pr-json> -> facts JSON
  local wsdir="$1" repo="$2" num="$3" pr="$4" author head ref me kind checks approval extra qa reviews runs
  author="$(jq -r '.author // ""' <<<"$pr")" head="$(jq -r '.head_sha // ""' <<<"$pr")"
  ref="$(jq -r '.head_ref // ""' <<<"$pr")"
  me="$(_ck_timed _solo_forge forge_whoami "$wsdir" "$repo" 2>/dev/null | jq -r '.login // ""' 2>/dev/null)" || me=""
  if kind="$(solo_pr_author_ok "$wsdir" "$repo" "$author" "$me")"; then :
  elif [ -n "$me" ]; then kind=other
  else kind=""
  fi
  checks="$(_ck_timed _solo_forge forge_pr_checks "$wsdir" "$repo" "$num" 2>/dev/null | jq -r --arg h "$head" '
    if .head_sha != $h then "unknown"
    elif any(.checks[]; .conclusion == "failure" or .conclusion == "error") then "red"
    elif any(.checks[]; .status != "completed") then "pending"
    elif (.checks | length) == 0 then "none"
    else "green" end' 2>/dev/null)" || checks=""
  case "$(_ck_timed solo_plain_approval "$wsdir" "$repo" "$num" "$head" 2>/dev/null)" in
    approved) approval=approved ;; changes) approval=changes ;; *) approval=pending ;;
  esac
  extra="$(_ck_timed solo_extra_approvals "$wsdir" "$repo" "$num" "$head" 2>/dev/null)" || extra=""
  qa="$(jq -r '[(.required // [])[], (.advisory // [])[]] | map(select(.kind == "qa")) |
    if any(.[]; .state == "changes") then "changes" elif any(.[]; .state == "approved") then "approved"
    elif any(.[]; .state == "blocked") then "blocked" elif length > 0 then "pending" else "none" end' <<<"$extra" 2>/dev/null)" || qa=""
  # Rounds as the forge saw them: each head a review approved or asked
  # changes at. Recorded verdicts keep only the latest, so a forge with no
  # reviews says nothing (null).
  reviews="$(_ck_timed _solo_forge forge_pr_reviews "$wsdir" "$repo" "$num" 2>/dev/null | jq -c '
    [.reviews[] | select(.state == "approved" or .state == "changes_requested")] as $r
    | if ($r | length) == 0 then {rounds: null, changes: null}
      else {rounds: ([$r[].head_sha] | unique | length),
            changes: ([$r[] | select(.state == "changes_requested") | .head_sha] | unique | length)} end' 2>/dev/null)" \
    || reviews='{"rounds":null,"changes":null}'
  runs="null"
  [ -z "$ref" ] || runs="$(_ck_timed _solo_forge forge_run_list "$wsdir" "$repo" --branch "$ref" --limit 50 2>/dev/null \
    | jq -c '[.[] | select(.state == "failure")] | length' 2>/dev/null)" || runs="null"
  [ -n "$runs" ] || runs=null
  jq -nc --arg author "$author" --arg kind "$kind" --arg checks "$checks" --arg approval "$approval" \
    --arg qa "$qa" --argjson rv "${reviews:-null}" --argjson fails "$runs" --argjson afk "$(afk_active && echo true || echo false)" '
    def n: if . == "" then null else . end;
    {author: ($author | n), author_kind: ($kind | n), checks: ($checks | n), approval: ($approval | n),
     qa: ($qa | n), review_rounds: ($rv.rounds // null), changes_rounds: ($rv.changes // null),
     gate_failures: $fails, afk: $afk}'
}

# git never asks for a password here (GIT_TERMINAL_PROMPT=0), and every call
# has a deadline (CEL_CHECKPOINT_GIT_TIMEOUT, default 120s).
_ck_git() { # <repodir> <git args...>
  local d="$1"; shift
  GIT_TERMINAL_PROMPT=0 timeout -k 2 "${CEL_CHECKPOINT_GIT_TIMEOUT:-120}" git -C "$d" -c core.quotePath=false "$@"
}

# THE PRODUCT'S OVERLAY AS COMMITTED: products[].checkpoint from
# workspace.yaml at the workspace repo's HEAD (an uncommitted edit counts
# for nothing); the file itself only when the workspace has no git. Never a
# box's workspace.local.yaml. JSON, or null.
checkpoint_overlay() { # <wsdir> <product>
  local wsdir="$1" src="$1/workspace.yaml" dir tmp out
  if git -C "$wsdir" rev-parse --git-dir >/dev/null 2>&1; then
    # a stable path, so the YAML cache (lib/yaml.sh) keeps one entry per text
    dir="$(checkpoint_dir "$wsdir")"; mkdir -p "$dir" || { echo null; return 0; }
    src="$dir/.committed-workspace.yaml"
    tmp="$(mktemp "$src.XXXXXX")" || { echo null; return 0; }
    if ! _ck_git "$wsdir" show "HEAD:./workspace.yaml" > "$tmp" 2>/dev/null || ! mv -f -- "$tmp" "$src"; then
      rm -f -- "$tmp"; echo null; return 0
    fi
  fi
  out="$(_yqr -c --arg p "$2" '(.products // []) | map(select(.name == $p))[0].checkpoint
    | if type == "object" and length > 0 then . else null end' "$src" 2>/dev/null)" || out=""
  printf '%s\n' "${out:-null}"
}

# THE CALL ON ONE HEAD: the evaluation's JSON plus where it came from, ready
# to record. Prints the reason and fails when the diff cannot be read.
checkpoint_evaluate() { # <wsdir> <product> <repo> <pr> <pr-json> <via> -> record JSON
  local wsdir="$1" product="$2" repo="$3" num="$4" pr="$5" via="$6"
  local repodir="$wsdir/repos/$repo" head base pref bref fetched base_sha mb tmp max size truncated=false rules overlay facts out
  head="$(jq -r '.head_sha // ""' <<<"$pr")" base="$(jq -r '.base_ref // ""' <<<"$pr")"
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || { printf '%s' "$repo#$num reports no head commit - nothing to call"; return 1; }
  [ -n "$base" ] || { printf '%s' "$repo#$num reports no base branch - nothing to diff against"; return 1; }
  git -C "$repodir" rev-parse --git-dir >/dev/null 2>&1 \
    || { printf '%s' "no checkout of $repo at $repodir - the diff is read from the workspace's own checkout"; return 1; }
  pref="refs/cel/checkpoint/pull-$num" bref="refs/cel/checkpoint/base-$num"
  if ! _ck_git "$repodir" fetch -q --no-tags origin "+refs/pull/$num/head:$pref" "+refs/heads/$base:$bref" 2>/dev/null; then
    _ck_git "$repodir" update-ref -d "$pref" 2>/dev/null; _ck_git "$repodir" update-ref -d "$bref" 2>/dev/null
    printf '%s' "could not fetch refs/pull/$num/head and $base from $repo's origin"; return 1
  fi
  fetched="$(_ck_git "$repodir" rev-parse "$pref" 2>/dev/null)" base_sha="$(_ck_git "$repodir" rev-parse "$bref" 2>/dev/null)"
  _ck_git "$repodir" update-ref -d "$pref" 2>/dev/null; _ck_git "$repodir" update-ref -d "$bref" 2>/dev/null
  [ "$fetched" = "$head" ] || { printf '%s' "the forge's refs/pull/$num/head is ${fetched:-nothing}, not $head - the PR moved; call it again"; return 1; }
  mb="$(_ck_git "$repodir" merge-base "$base_sha" "$head" 2>/dev/null)" \
    || { printf '%s' "$head and $base share no history - nothing to diff"; return 1; }
  tmp="$(mktemp -d)" || return 1
  # The diff, cut at its size cap: a cut diff is never read as complete
  # (an ask floor says so). Land's step has a time budget, so its cap is
  # lower (CEL_CHECKPOINT_LAND_MAX_DIFF, 2 MiB) than the record verb's
  # (CEL_CHECKPOINT_MAX_DIFF, 16 MiB).
  if [ "$via" = land ]; then max="${CEL_CHECKPOINT_LAND_MAX_DIFF:-2097152}"; else max="${CEL_CHECKPOINT_MAX_DIFF:-16777216}"; fi
  _ck_git "$repodir" diff --no-color --no-ext-diff -M "$mb" "$head" > "$tmp/diff" 2>/dev/null \
    || { rm -rf "$tmp"; printf '%s' "git could not diff $mb..$head"; return 1; }
  size="$(stat -c %s "$tmp/diff")"
  if [ "$size" -gt "$max" ]; then truncate -s "$max" "$tmp/diff"; truncated=true; fi
  _ck_git "$repodir" ls-tree -r --name-only "$base_sha" > "$tmp/files" 2>/dev/null || : > "$tmp/files"
  _ck_git "$repodir" log --since='30 days ago' -E --grep='^Revert ' --format= --name-only "$base_sha" 2>/dev/null \
    | sort -u > "$tmp/reverted" || : > "$tmp/reverted"
  # THE REPO'S RULES FROM THE BASE BRANCH: the head's copy is never read.
  rules="$(_ck_git "$repodir" show "$base_sha:.cel/checkpoint/rules.json" 2>/dev/null \
    | jq -c 'if type == "object" then . else null end' 2>/dev/null)" || rules=""
  [ -n "$rules" ] || rules=null
  # THE PRODUCT'S OVERLAY FROM THE COMMITTED workspace.yaml.
  overlay="$(checkpoint_overlay "$wsdir" "$product")"
  [ -n "$overlay" ] || overlay=null
  facts="$(checkpoint_facts "$wsdir" "$repo" "$num" "$pr")" || facts='{}'
  facts="$(jq -c --rawfile rv "$tmp/reverted" '. + {reverted_files: ($rv | split("\n") | map(select(. != "")))}' <<<"$facts")"
  out="$(jq -n --rawfile diff "$tmp/diff" --rawfile files "$tmp/files" --argjson rules "$rules" \
      --argjson overlay "$overlay" --argjson facts "$facts" --argjson truncated "$truncated" \
      --arg repo_dir "$repodir" --arg base_sha "$base_sha" \
      '{diff: $diff, truncated: $truncated, base_files: ($files | split("\n") | map(select(. != ""))),
        repo_rules: $rules, overlay: $overlay, facts: $facts, repo_dir: $repo_dir, base_sha: $base_sha}' \
    | python3 "$CEL_ROOT/tools/checkpoint/checkpoint.py" evaluate)" \
    || { rm -rf "$tmp"; printf '%s' "the checkpoint's rules could not evaluate $repo#$num"; return 1; }
  rm -rf "$tmp"
  jq -c --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ws "$(ws_name "$wsdir")" --arg product "$product" \
    --arg repo "$repo" --argjson pr "$num" --arg head "$head" --arg base "$base" --arg base_sha "$base_sha" \
    --arg mb "$mb" --arg via "$via" --arg by "${CEL_INBOX_ME:-}" --arg role "${CEL_ROLE:-}" \
    --arg author "$(jq -r '.author // ""' <<<"$pr")" '
    def n: if . == "" then null else . end;
    {kind: "call", id: "\($repo)#\($pr)@\($head)", at: $at, workspace: $ws, product: $product,
     repo: $repo, pr: $pr, head: $head, base: $base, base_sha: $base_sha, merge_base: $mb,
     author: ($author | n), mode: "record", via: $via, by: ($by | n), role: (if $role == "" then "person" else $role end)}
    + .' <<<"$out"
}

# One line for a call: what it is and why.
checkpoint_line() { # <record JSON>
  jq -r '"\(.repo)#\(.pr) at \(.head[0:12]): \(.call) (score \(.score), rules \(.rules), \(.mode) only)"
    + (if (.reasons | length) > 0 then " - " + (.reasons[0:3] | join("; ")) else " - no floor, no process signal, no points" end)' <<<"$1"
}

# MAKE AND RECORD THE CALL. Prints the call; when this head was already
# called, prints that call and records nothing (status 0 either way). Fails,
# saying why, when the call cannot be made - the caller decides what that
# means (`cel pr land` warns and lands).
checkpoint_record() { # <wsdir> <repo> <pr> <via: land|record> [pr-json]
  local wsdir="$1" repo="$2" num="$3" via="$4" pr="${5:-}" product file head rec why line existing t
  # python3 runs the rules and jq reads everything: without them no call is
  # made, and the caller warns (`cel pr land` lands as before).
  for t in python3 jq git; do
    have "$t" || { c_err "cel checkpoint: $t is not installed - no call made"; return 1; }
  done
  product="$(ws_product_of_repo "$wsdir" "$repo")"
  file="$(checkpoint_file "$wsdir" "$product")"
  if [ -z "$pr" ]; then
    pr="$(_ck_timed _solo_forge forge_pr_view "$wsdir" "$repo" "$num" 2>/dev/null)" \
      || { c_err "cel checkpoint: cannot read $repo#$num from its forge - no call made"; return 1; }
  fi
  head="$(jq -r '.head_sha // ""' <<<"$pr")"
  existing="$(checkpoint_find "$file" "$repo" "$num" "$head")"
  if [ -n "$existing" ]; then
    printf 'checkpoint: %s - already called at this head (%s, via %s); nothing new recorded\n' \
      "$(checkpoint_line "$existing")" "$(jq -r .at <<<"$existing")" "$(jq -r .via <<<"$existing")"
    return 0
  fi
  rec="$(checkpoint_evaluate "$wsdir" "$product" "$repo" "$num" "$pr" "$via")" \
    || { why="$rec"; c_err "cel checkpoint: ${why:-the call could not be made} - nothing recorded"; return 1; }
  mkdir -p "$(dirname "$file")" || return 1
  # Append-only, one line, under the file's lock; the head is checked again
  # inside it, so two writers at once still leave one call per head.
  line="$(
    exec 9>>"$file.lock" || { echo "no lock file"; exit 1; }
    flock -w 10 9 || { echo "locked"; exit 1; }
    existing="$(checkpoint_find "$file" "$repo" "$num" "$head")"
    if [ -n "$existing" ]; then printf 'dup\t%s' "$existing"; exit 0; fi
    printf '%s\n' "$rec" >> "$file" || { echo "unwritable"; exit 1; }
    printf 'new'
  )" || { c_err "cel checkpoint: could not append to $file ($line) - nothing recorded"; return 1; }
  case "$line" in
    dup$'\t'*) rec="${line#dup$'\t'}"
               printf 'checkpoint: %s - already called at this head; nothing new recorded\n' "$(checkpoint_line "$rec")" ;;
    *) printf 'checkpoint: %s - recorded\n' "$(checkpoint_line "$rec")" ;;
  esac
}

# A LAND STEP THAT RAN OUT OF TIME IS RECORDED, not dropped: one line of
# kind "timeout" for the head, beside the calls. It is not a call, so the
# head can still be called later (`cel checkpoint record`).
checkpoint_record_timeout() { # <wsdir> <repo> <pr> <head> <via> <budget-seconds>
  local wsdir="$1" repo="$2" num="$3" head="$4" via="$5" budget="$6" product file rec
  product="$(ws_product_of_repo "$wsdir" "$repo")" || return 1
  file="$(checkpoint_file "$wsdir" "$product")"
  mkdir -p "$(dirname "$file")" || return 1
  rec="$(jq -nc --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ws "$(ws_name "$wsdir")" --arg product "$product" \
    --arg repo "$repo" --argjson pr "$num" --arg head "$head" --arg via "$via" --argjson budget "$budget" \
    --arg by "${CEL_INBOX_ME:-}" '
    {kind: "timeout", id: "\($repo)#\($pr)@\($head)", at: $at, workspace: $ws, product: $product,
     repo: $repo, pr: $pr, head: $head, mode: "record", via: $via, by: (if $by == "" then null else $by end),
     status: "timed out", budget_seconds: $budget}')" || return 1
  ( exec 9>>"$file.lock" && flock -w 5 9 && printf '%s\n' "$rec" >> "$file" )
}

# Which workspace a command acts on: --workspace, else the one this
# directory is in, else the agent's own.
_checkpoint_ws() { # <workspace-or-empty> -> wsdir
  if [ -n "$1" ]; then registry_require "$1"; return; fi
  ws_current && return 0
  [ -n "${CEL_INBOX_WS:-}" ] || die "cel checkpoint: not inside a workspace (cd into one, or pass --workspace <name>)"
  registry_require "$CEL_INBOX_WS"
}

cmd_checkpoint_record() { # <repo>#<n> [--workspace W] [--json]
  local usage="usage: cel checkpoint record <repo>#<n> [--workspace NAME] [--json]"
  local ref="" workspace="" json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ $# -ge 2 ] || die "$usage"; workspace="$2"; shift 2 ;;
      --json) json=1; shift ;;
      -*) die "$usage" ;;
      *) [ -z "$ref" ] || die "$usage"; ref="$1"; shift ;;
    esac
  done
  [ -n "$ref" ] || die "$usage"
  _solo_resolve "$ref" "$workspace"
  local pr state
  pr="$(_ck_timed _solo_forge forge_pr_view "$SOLO_WSDIR" "$SOLO_REPO" "$SOLO_PR")" \
    || die "cel checkpoint record: cannot read $SOLO_REPO#$SOLO_PR from its forge"
  state="$(jq -r '.state // ""' <<<"$pr")"
  [ "$state" = open ] || die "cel checkpoint record: $SOLO_REPO#$SOLO_PR is $state - a call is made on an open PR, before its outcome"
  if [ "$json" = 1 ]; then
    checkpoint_record "$SOLO_WSDIR" "$SOLO_REPO" "$SOLO_PR" record "$pr" >&2 || exit 1
    checkpoint_find "$(checkpoint_file "$SOLO_WSDIR" "$SOLO_PRODUCT")" "$SOLO_REPO" "$SOLO_PR" "$(jq -r .head_sha <<<"$pr")"
  else
    checkpoint_record "$SOLO_WSDIR" "$SOLO_REPO" "$SOLO_PR" record "$pr" || exit 1
  fi
}

_checkpoint_show_one() { # <record JSON>
  if [ "$(jq -r .kind <<<"$1")" = timeout ]; then
    jq -r '"\(.repo)#\(.pr) at \(.head) - TIMED OUT: the \(.via) step ran out of its \(.budget_seconds)s budget at \(.at); no call was made"' <<<"$1"
    return 0
  fi
  jq -r '
    "\(.repo)#\(.pr) at \(.head) - \(.call | ascii_upcase), score \(.score) (band \(.band))",
    "  \(.mode) only, rules \(.rules), called \(.at) via \(.via)\(if .by then " by " + .by else "" end); base \(.base) at \(.base_sha[0:12])",
    (if (.floors | length) == 0 then "  floors: none" else "  floors:" end),
    (.floors[] | "    \(.floor)\(if .decide_first then " (decide first)" else "" end)  \(.case) - \(.title)"
       + (if (.evidence | length) > 0 then "\n" + ([.evidence[0:3][] | "      \(.file): \(.what)"] | join("\n")) else "" end)),
    (if (.process | length) == 0 then "  process signals: none" else "  process signals:" end),
    (.process[] | "    \(.signal) - \(.detail)"),
    (if (.points | length) == 0 then "  points: none" else "  points:" end),
    (.points[] | "    +\(.points)  \(.signal) - \(.detail)"),
    "  T0 cases: \(if (.t0.cases | length) == 0 then "none" else (.t0.cases | join(", ")) + " (" + .t0.mode + ")" end)",
    "  gates at the call: checks \(.gates.checks // "unknown"), approval \(.gates.approval // "unknown"), qa \(.gates.qa // "unknown")",
    "  product overlay: \(if .overlay then "yes" else "none (this product cannot leave record-only)" end)",
    (if (.signals.suppressions_added | length) > 0 then "  suppression comments added (ignored): \(.signals.suppressions_added | length)" else empty end)' <<<"$1"
}

cmd_checkpoint_show() { # <repo>#<n> [--workspace W] [--json]
  local usage="usage: cel checkpoint show <repo>#<n> [--workspace NAME] [--json]"
  local ref="" workspace="" json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ $# -ge 2 ] || die "$usage"; workspace="$2"; shift 2 ;;
      --json) json=1; shift ;;
      -*) die "$usage" ;;
      *) [ -z "$ref" ] || die "$usage"; ref="$1"; shift ;;
    esac
  done
  [ -n "$ref" ] || die "$usage"
  _solo_resolve "$ref" "$workspace"
  local all
  all="$(_checkpoint_lines "$(checkpoint_file "$SOLO_WSDIR" "$SOLO_PRODUCT")" \
    | jq -sc --arg r "$SOLO_REPO" --arg n "$SOLO_PR" 'map(select(.repo == $r and (.pr | tostring) == $n))')"
  if [ "$json" = 1 ]; then printf '%s\n' "$all"; return 0; fi
  [ "$(jq length <<<"$all")" -gt 0 ] || { printf 'no call recorded for %s#%s yet (cel checkpoint record %s#%s)\n' \
    "$SOLO_REPO" "$SOLO_PR" "$SOLO_REPO" "$SOLO_PR"; return 0; }
  local rec
  while IFS= read -r rec; do _checkpoint_show_one "$rec"; done < <(jq -c '.[]' <<<"$all")
}

cmd_checkpoint_list() { # [--product P] [--workspace W] [--limit N] [--json]
  local usage="usage: cel checkpoint list [--product NAME] [--workspace NAME] [--limit N] [--json]"
  local workspace="" product="" limit=30 json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ $# -ge 2 ] || die "$usage"; workspace="$2"; shift 2 ;;
      --product) [ $# -ge 2 ] || die "$usage"; product="$2"; shift 2 ;;
      --limit) [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || die "$usage"; limit="$2"; shift 2 ;;
      --json) json=1; shift ;;
      *) die "$usage" ;;
    esac
  done
  local wsdir p all
  wsdir="$(_checkpoint_ws "$workspace")" || exit 1
  local -a products=()
  if [ -n "$product" ]; then products=("$product"); else mapfile -t products < <(ws_product_names "$wsdir"); fi
  all="$(for p in "${products[@]}"; do [ -z "$p" ] || _checkpoint_lines "$(checkpoint_file "$wsdir" "$p")"; done \
    | jq -sc --argjson n "$limit" 'sort_by(.at) | .[-$n:]')"
  if [ "$json" = 1 ]; then printf '%s\n' "$all"; return 0; fi
  [ "$(jq length <<<"$all")" -gt 0 ] || { printf 'no calls recorded yet in %s\n' "$(ws_name "$wsdir")"; return 0; }
  jq -r '.[] | [.at, "\(.repo)#\(.pr)", .head[0:12], (.call // "timed-out"),
    (if .kind == "timeout" then "budget \(.budget_seconds)s" else "score \(.score)" end),
    (if (.floors // [] | length) > 0 then ([.floors[].case] | join(",")) else "-" end), .via] | @tsv' <<<"$all" | column -t -s $'\t'
}

cmd_checkpoint() {
  case "${1:-}" in
    record) shift; cmd_checkpoint_record "$@" ;;
    show)   shift; cmd_checkpoint_show "$@" ;;
    list)   shift; cmd_checkpoint_list "$@" ;;
    ""|help|-h|--help)
      cat <<'EOS'
usage: cel checkpoint record <repo>#<n> [--workspace NAME] [--json]
       cel checkpoint show <repo>#<n> [--workspace NAME] [--json]
       cel checkpoint list [--product NAME] [--workspace NAME] [--limit N] [--json]

The risk checkpoint, record-only: a call (land, ask or block) on a PR's head,
recorded once per head in <ws>/.cel/checkpoint/<product>.jsonl. `cel pr land`
records one before it merges and merges whatever it says. docs/checkpoint.md
EOS
      ;;
    *) die "cel checkpoint: unknown verb '$1' (record, show, list)" ;;
  esac
}
