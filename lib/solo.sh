# shellcheck shell=bash
# cel pr review|land|approvals (was cel solo) - the review record and the merge door for a SOLO product's PRs.
#
# A solo product's PRs are opened directly by its one agent, and the PR itself
# is the key for the two acts on them:
#
#   cel pr review <repo>#<n> approved|changes|blocked --head <sha> --by <alias>
#   cel pr land   <repo>#<n>
#
# `land` proves policy, ownership, an approval for the exact head from every
# reviewer the workspace's review policy requires (the plain reviewer, and
# each extra one review.extra names for the files the PR touches -
# lib/review-policy.sh), no red check, no conflict, and every protected
# check green on that head, using the shared checks in lib/land.sh, and
# merges only that
# head. Protected CI on the exact head is the preferred evidence; when the base
# branch has no required checks, the repo gate runs locally in a clean
# checkout at exactly that head instead (_solo_local_gate).
#
# Both speak to the PR's forge through lib/forge.sh, so a repo on GitHub and
# a repo on Forgejo land the same way; the verdict itself lives here, in
# Celestial's own file, whichever forge serves the repo.
[ -n "${_CEL_SOLO:-}" ] && return 0
_CEL_SOLO=1
# shellcheck source=lib/mode.sh
. "${BASH_SOURCE[0]%/*}/mode.sh"   # _mode_product, ws_build_mode, cmd_run plumbing
# shellcheck source=lib/land.sh
. "${BASH_SOURCE[0]%/*}/land.sh"
# shellcheck source=lib/afk.sh
. "${BASH_SOURCE[0]%/*}/afk.sh"
# shellcheck source=lib/guard.sh
. "${BASH_SOURCE[0]%/*}/guard.sh"  # guard_role_of: who is asking to land
# shellcheck source=lib/forge.sh
. "${BASH_SOURCE[0]%/*}/forge.sh"  # forge_*: the PR, its checks, reviews and merge
# shellcheck source=lib/review-policy.sh
. "${BASH_SOURCE[0]%/*}/review-policy.sh"  # review_extra_required: the extra reviewers a PR needs
# shellcheck source=lib/preview.sh
. "${BASH_SOURCE[0]%/*}/preview.sh"  # _preview_name/_preview_meta: a QA agent's preview record

# Evidence whose name says it is an image must be one: its first bytes are
# that format's signature. Other files (logs, recordings) pass by name.
_solo_evidence_type_ok() { # <file>
  local magic
  magic="$(head -c 12 -- "$1" | od -An -tx1 | tr -d ' \n')"
  case "${1,,}" in
    *.png)         [[ "$magic" == 89504e470d0a1a0a* ]] ;;
    *.jpg|*.jpeg)  [[ "$magic" == ffd8ff* ]] ;;
    *.webp)        [[ "$magic" == 52494646????????57454250 ]] ;;
    *.gif)         [[ "$magic" == 47494638* ]] ;;
    *) return 0 ;;
  esac
}

# One verdict per reviewer of a PR, beside the workspace's other state: the
# plain reviewer's keyed `<repo>#<n>`, an extra agent's `<repo>#<n>/<slot>`
# (`widget#7/review-security`, `widget#7/qa-browser`, lib/review-policy.sh).
# A QA agent's verdict also lists its evidence, copied under
# .cel/qa-evidence/<repo>-pr-<n>/<slot>/ so it outlives the agent's checkout.
_solo_reviews() { printf '%s' "$1/.cel/solo-reviews.json"; }
_solo_review_key() { printf '%s#%s%s' "$1" "$2" "${3:+/$3}"; } # <repo> <pr> [slot]

# Every read-modify-write of the verdict file holds its lock, so two reviewers
# recording at once cannot drop each other's verdict. A file that does not
# parse as an object is NOT silently replaced - that would erase every other
# PR's verdict - it is moved aside to `.corrupt-<time>` and the refusal says so.
_solo_reviews_update() { # <wsdir> <jq args...> <program>
  local wsdir="$1"; shift
  local f; f="$(_solo_reviews "$wsdir")"
  mkdir -p "$(dirname "$f")" || return 1
  (
    flock -w 30 9 || { c_err "cel pr: $f is locked by another review - try again"; exit 1; }
    local cur='{}' tmp
    if [ -s "$f" ]; then
      cur="$(jq -ce 'if type == "object" then . else error("not an object") end' "$f" 2>/dev/null)" || {
        local aside; aside="$f.corrupt-$(date -u +%Y%m%dT%H%M%SZ)"
        mv -f -- "$f" "$aside"
        c_err "cel pr: $f did not parse - moved aside to $aside; nothing recorded, record the verdict again"
        exit 1
      }
    fi
    tmp="$(mktemp "$f.tmp.XXXXXX")" || exit 1
    printf '%s' "$cur" | jq "$@" > "$tmp" && [ -s "$tmp" ] && mv -f -- "$tmp" "$f" \
      || { rm -f -- "$tmp"; exit 1; }
  ) 9>"$f.lock"
}

solo_review_get() { # <wsdir> <repo> <pr> [slot] -> the verdict object, or nothing
  jq -c --arg k "$(_solo_review_key "$2" "$3" "${4:-}")" '.[$k] // empty' "$(_solo_reviews "$1")" 2>/dev/null || true
}

# The repos the solo sweep skips this tick, by <wsdir>|<repo> (set from the native look's _STEWARD_SOLO_QUIET in
# steward-legacy.sh _steward_solo_sweep): the ready list reads it. Empty outside the sweep.
declare -gA _STEWARD_SOLO_SKIP

# THE RULE, IN ONE PLACE. Every answer about whether a PR is approved - the
# plain reviewer's word, one extra agent's state, the extras' object, and a
# reviewer's row in cel pr approvals - is a jq definition here. solo_plain_approval,
# solo_extra_approvals and the approvals batch (cmd_solo_approvals) all run these
# definitions and nothing else, so `cel pr land` and the dashboard cannot disagree.
# The callers gather what the forge and the verdict file say; the definitions
# read nothing.
#   solo_plain($v; $rd; $h)      $v the plain reviewer's verdict record (null when
#                                none), $rd the forge's review decision ("" when
#                                unknown), $h the PR's head
#   solo_st($r; $a; $h)          one extra agent's record $r, its alias $a, the head
#   solo_extras($req; $v; $info; $k; $h)  the matched extra reviewers $req (review_match),
#                                the verdict file $v, each slot's {kind, focus, alias}
#                                $info, the key prefix $k ("<repo>#<n>/"): the object
#                                required, advisory, blocking and ok
#   solo_row($alias; $plain; $x) the reviewers cel pr approvals reports for a PR
_SOLO_RULE_JQ='def solo_plain($v; $rd; $h):
  if ($v | type) == "object" and $v.verdict == "approved" and $v.head == $h then "approved"
  elif $rd == "approved" then "approved"
  elif $rd == "changes_requested" then "changes"
  elif $v == null or $v == false then ""
  elif ($v | type) != "object" then "none"
  elif $v.head != $h then "stale"
  elif $v.verdict == "changes" then "changes"
  else "none" end;
def solo_st($r; $a; $h):
  if ($r | type) != "object" or (($r.by // "") != $a) then "missing"
  elif $r.head != $h then "stale"
  elif $r.verdict == "approved" then "approved"
  elif $r.verdict == "changes" then "changes"
  elif $r.verdict == "blocked" then "blocked"
  else "missing" end;
def solo_extras($req; $v; $info; $k; $h):
  ([$req[].slot]) as $rs
  | { required: [$req[] | ($v[$k + .slot]) as $r | $info[.slot] as $i
                 | . + {alias: $i.alias, verdict: $r, state: solo_st($r; $i.alias; $h)}
                 + (if $i.unstartable then {unstartable: $i.unstartable} else {} end)],
      advisory: [$v | to_entries[] | select(.key | startswith($k)) | (.key | ltrimstr($k)) as $s
                 | select($rs | index($s) | not) | $info[$s] as $i
                 | {kind: $i.kind, slot: $s, focus: $i.focus, alias: $i.alias, verdict: .value, state: solo_st(.value; $i.alias; $h)}] }
  | .blocking = [.advisory[] | select(.state == "changes")]
  | .ok = (all(.required[]; .state == "approved") and (.blocking | length) == 0);
def solo_row($alias; $plain; $x):
  ([{alias: $alias, kind: "review", focus: null, required: true, why: "every pull request", state: $plain}]
   + [$x.required[] | {alias, kind, focus, required: true, why: review_why, state}]
   + [$x.advisory[] | {alias, kind, focus, required: false, why: "started by hand", state}]);'
# Every definition the rule needs, in one program prefix: the extra-reviewer
# match and its why, then the rule.
_SOLO_JQ="$_REVIEW_JQ_GLOB$_REVIEW_JQ_MATCH$_REVIEW_JQ_WHY$_SOLO_RULE_JQ"

# THE PLAIN REVIEWER'S WORD (solo_plain): `approved` when its recorded verdict
# approves exactly that head or the forge's own review decision is an approval,
# else `changes` (a change request at that head, or the forge's), `stale` (a
# verdict for another head), `none`, or nothing when no verdict is on record.
# The forge is asked only when the recorded verdict does not already approve the
# head - first with no forge decision, which settles the approved case alone.
_solo_plain() { # <verdict-record-or-empty> <forge-decision> <head> -> the word
  jq -nr --argjson v "${1:-null}" --arg rd "$2" --arg h "$3" "$_SOLO_JQ"'solo_plain($v; $rd; $h)'
}
solo_plain_approval() { # <wsdir> <repo> <pr> <head> -> approved|changes|stale|none|""
  local v word
  v="$(solo_review_get "$1" "$2" "$3")"
  word="$(_solo_plain "$v" "" "$4")"
  if [ "$word" != approved ]; then
    word="$(_solo_plain "$v" "$(_solo_forge forge_pr_reviews "$1" "$2" "$3" 2>/dev/null | jq -r '.decision // ""' 2>/dev/null)" "$4")"
  fi
  printf '%s' "$word"
}

# THE EXTRA AGENTS' WORD ON <head>, by the review policy as it stands now
# and the files the PR touches now (review_extra_required) - never by what
# was started. Extra reviewers and QA agents alike (lib/review-policy.sh);
# a QA agent's `blocked` (it could not run the change) is never an approval.
# One object:
#   required  each extra agent the policy requires: its match (kind, slot,
#             focus, because, files), its alias, its recorded verdict (or
#             null) and `state`: approved | changes | blocked | stale (a
#             verdict for another head) | missing (none, or one recorded by
#             anyone but that agent)
#   advisory  each extra agent with a verdict on record that the policy
#             does not require (started by hand with --focus or --qa):
#             kind, slot, focus, alias, verdict, state
#   blocking  the advisory ones whose verdict is `changes` at <head>: a
#             specialist's finding at the head being merged is a finding,
#             whoever asked for the specialist (an advisory `blocked` says
#             nothing about the change, and holds nothing up)
#   ok        every required one approved <head>, and nothing blocks
# A policy, file list or verdict file that cannot be read fails (status 1,
# the reason on stderr): absence of evidence is not an approval.
solo_extra_approvals() { # <wsdir> <repo> <pr> <head> -> JSON
  local wsdir="$1" repo="$2" pr="$3" head="$4" req f verdicts='{}' slots s info='{}' kind focus clash
  req="$(_solo_forge review_extra_required "$wsdir" "$repo" "$pr")" || return 1
  f="$(_solo_reviews "$wsdir")"
  if [ -s "$f" ]; then
    verdicts="$(jq -ce 'if type == "object" then . else error("not an object") end' "$f" 2>/dev/null)" \
      || { printf '%s does not parse - no verdict on record can be read\n' "$f" >&2; return 1; }
  fi
  # The verdict file reaches jq by a file: it holds every PR's verdicts and
  # passes one argument's 128 KiB (MAX_ARG_STRLEN) on a busy workspace.
  slots="$(jq -nr --argjson req "$req" --slurpfile vs <(printf '%s' "$verdicts") --arg k "$(_solo_review_key "$repo" "$pr")/" '
    $vs[0] as $v | ([$req[].slot] + [$v | keys[] | select(startswith($k)) | ltrimstr($k)]) | unique[]')" || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    kind="$(review_slot_kind "$s")" focus="$(review_slot_focus "$s")"
    # A reviewer whose alias is cut into another's can never be started
    # (cel agent start reviewer refuses it), so nothing can ever satisfy its slot.
    clash="$(review_alias_free "$repo" "$pr" "$focus" "$kind")" || true
    info="$(jq -c --arg s "$s" --arg k "$kind" --arg f "$focus" --arg a "$(review_alias "$repo" "$pr" "$focus" "$kind")" \
      --arg c "$clash" '.[$s] = {kind: $k, focus: $f, alias: $a} + (if $c != "" then {unstartable: $c} else {} end)' <<<"$info")"
  done <<<"$slots"
  jq -nc --argjson req "$req" --slurpfile vs <(printf '%s' "$verdicts") --argjson in "$info" \
    --arg k "$(_solo_review_key "$repo" "$pr")/" --arg h "$head" "$_SOLO_JQ"'
    solo_extras($req; $vs[0]; $in; $k; $h)'
}

# What an extra agent is, in a refusal: `focus security` for a reviewer,
# `qa browser` for a QA agent.
_SOLO_JQ_WHAT='def extra_what: if .kind == "qa" then "qa \(.focus)" else "focus \(.focus)" end;
  def extra_start($repo; $n): if .kind == "qa" then "cel agent start reviewer --repo \($repo) --pr \($n) --qa \(.focus)"
    else "cel agent start reviewer --repo \($repo) --pr \($n) --focus \(.focus)" end;'

# What each extra agent that stands in the way still owes, one line each,
# with the command that starts it (or reuses it, when it is live).
solo_extra_gaps() { # <extra-approvals-json> <repo> <pr> <head>
  printf '%s' "$1" | jq -r --arg repo "$2" --arg n "$3" --arg h "${4:0:12}" "$_REVIEW_JQ_WHY$_SOLO_JQ_WHAT"'
    (.required[] | select(.state != "approved") | extra_start($repo; $n) as $start
       | "\(.alias) (\(extra_what); \(review_why)) "
         + (if .unstartable then "can never be started, so this PR cannot land: \(.unstartable). Shorten the repo name in workspace.yaml (or move the PR to a repo with a shorter one), or drop \(.focus) from review.extra for these paths"
            elif .state == "changes" then "asked for changes at \($h) - address its findings, push, and ask it to re-review the new head (cel inbox send \(.alias))"
            elif .state == "blocked" then "could not run the change at \($h): \(.verdict.note // "no reason given") - fix what stopped it (the repo'"'"'s preview: in workspace.yaml, the box) and ask it to try again (cel inbox send \(.alias)); blocked is not an approval"
            elif .state == "stale" then "has a verdict for head \((.verdict.head // "?")[0:12]), not \($h) - ask it to re-review the current head, or start it: \($start)"
            elif (.verdict | type) == "object" then "has no verdict of its own (the one on record is by \(.verdict.by // "nobody")) - start it: \($start)"
            else "has recorded no verdict - start it: \($start)" end)),
      (.blocking[] | "\(.alias) (\(extra_what); started by hand, not required by policy) asked for changes at \($h) - a finding at the head being merged blocks it: address it, push, and ask it to re-review")'
}

# solo_pr_author_ok and solo_pr_author_hint live in lib/workspace.sh: the one rule that cel pr review, cel pr land, the
# steward's lists, the risk checkpoint, and the preview and QA recorder all ask.
# The authors whose open PRs are ours, as a forge's PR list takes them: the
# account as @me, then each listed login. Read into an array by the callers
# (mapfile), never word-split: a login is data, not a pattern.
solo_pr_list_authors() { # <wsdir> <repo> -> one author a line
  printf '@me\n'
  ws_repo_pr_authors "$1" "$2" 2>/dev/null || true
}

# OUR OPEN PRS ON A REPO: one list per author (solo_pr_list_authors), merged
# by number, newest first (highest number first, as each forge lists them).
# solo_owned_prs_load reads them into _SOLO_OWNED (lib/forge.sh's PR shape)
# and, for a GitHub repo, _SOLO_OWNED_GH (gh's own fields, with the
# reviewDecision, statusCheckRollup, reviews and createdAt the steward's
# review sweep reads) - the same one gh call per author feeds both.
# A list is handed to jq on its stdin, never as an argument: a GitHub PR row is
# about 10 KB, and one argument over 128 KiB (some 14 PRs by one author) fails
# with "Argument list too long", which hid the repo's PRs from the steward.
# An author whose list cannot be read is skipped with a warning; the others
# still count. Only when no list could be read is the repo unreadable
# (status 1). A list is never what a land acts on: `cel pr land` re-reads
# the PR it is given.
# ONE LISTING PER REPO PER STEWARD TICK: the tick sets _SOLO_OWNED_REUSE=1
# and clears the maps (solo_owned_prs_reset), and a load then answers from
# what this shell already read - so it must run in the tick's own shell, not
# in a $(...) or a <(...), for the reviews sweep, the ready-to-land list and
# the changes nudges to share it. Without the flag every load reads afresh.
declare -gA _SOLO_OWNED=() _SOLO_OWNED_GH=()
_SOLO_GH_SWEEP_FIELDS=createdAt,reviewDecision,statusCheckRollup,reviews
solo_owned_prs_reset() { _SOLO_OWNED=(); _SOLO_OWNED_GH=(); _FORGE_REPO_KEPT=(); _FORGE_REPO_KEPT_PARTS=(); }
solo_owned_prs_load() { # <wsdir> <repo> -> status 0 readable, 1 not
  local wsdir="$1" repo="$2" key="$1|$2"
  [ "${_SOLO_OWNED_REUSE:-0}" != 1 ] || forge_repo_keep "$wsdir" "$repo" "$wsdir/repos/$repo" || true
  if [ "${_SOLO_OWNED_REUSE:-0}" = 1 ] && [ -n "${_SOLO_OWNED[$key]+set}" ]; then
    [ -n "${_SOLO_OWNED[$key]}" ]; return
  fi
  local desc provider="" slug="" a one next all='[]' read=0
  local -a authors=()
  mapfile -t authors < <(solo_pr_list_authors "$wsdir" "$repo")
  # the repo's provider and slug: the tick's kept answer, else forge_repo
  if _forge_repo_held "$wsdir" "$repo" "$wsdir/repos/$repo"; then
    IFS=$'\t' read -r provider slug <<<"$_FORGE_HELD_PARTS"
  elif desc="$(forge_repo "$wsdir" "$repo" "$wsdir/repos/$repo" 2>/dev/null)" && _forge_repo_parts "$desc"; then
    IFS=$'\t' read -r provider slug <<<"$_FORGE_PARTS"
  fi
  for a in "${authors[@]}"; do
    [ -n "$a" ] || continue
    if [ "$provider" = github ]; then
      one="$(_solo_forge _forge_gh "$wsdir" pr list --repo "$slug" --state open --author "$a" --limit 50 \
        --json "$_FORGE_GH_PR_FIELDS,$_SOLO_GH_SWEEP_FIELDS" 2>/dev/null)"
    else
      one="$(_solo_forge forge_pr_list "$wsdir" "$repo" open --author "$a" --limit 50 2>/dev/null)"
    fi && next="$({ printf '%s\n' "$all"; printf '%s\n' "$one"; } | jq -cs '.[0] as $all | .[1] as $o
        | if ($o | type) == "array" and all($o[]; (.number | type) == "number")
          then $all + $o else error("not a list of pull requests") end' 2>/dev/null)" \
      || { c_warn "cel: could not list $repo's open PRs by $a - skipped this time; the other authors' still count" >&2; continue; }
    all="$next" read=1
  done
  _SOLO_OWNED[$key]="" _SOLO_OWNED_GH[$key]=""
  [ "$read" = 1 ] || return 1
  all="$(jq -c 'unique_by(.number) | reverse' <<<"$all")" || return 1
  if [ "$provider" = github ]; then
    _SOLO_OWNED[$key]="$(jq -c "$_FORGE_JQ_GH"' map(gh_pr)' <<<"$all")" || { _SOLO_OWNED[$key]=""; return 1; }
    _SOLO_OWNED_GH[$key]="$all"
  else
    _SOLO_OWNED[$key]="$all"
  fi
}
# THE STEWARD'S ONE QUERY PER ACCOUNT (rust/crates/cel-steward/src/forge.rs):
# the tick lists every GitHub repo's open PRs in one GraphQL query per gh
# account, and cuts each repo's own in Rust: <forge> is the PRs as this file's
# gh_pr gives them, and <gh> the same PRs in gh's `pr list --json` fields, one
# of each number, newest first (jq's unique_by | reverse). Both are kept here
# exactly as solo_owned_prs_load keeps a listing, so every load after it in
# this tick answers from them. Assigned, never parsed: the cut is Rust's, and
# a repo the cut could not make is never handed over (the load lists it itself).
solo_owned_prs_put() { # <wsdir> <repo> <forge-prs-json> <gh-prs-json>
  _SOLO_OWNED[$1|$2]="$3" _SOLO_OWNED_GH[$1|$2]="$4"
}
solo_owned_prs() { # <wsdir> <repo> -> JSON array (lib/forge.sh's PR shape)
  solo_owned_prs_load "$1" "$2" || return 1
  printf '%s\n' "${_SOLO_OWNED[$1|$2]}"
}
# gh's own fields for a GitHub repo's PRs, as solo_owned_prs_load last read
# them in this shell; status 1 (nothing printed) for a repo it could not read
# or that is not on GitHub. Load first.
solo_owned_prs_github() { # <wsdir> <repo> -> JSON array
  [ -n "${_SOLO_OWNED_GH[$1|$2]:-}" ] || return 1
  printf '%s\n' "${_SOLO_OWNED_GH[$1|$2]}"
}

# The job name of .github/workflows/publication-scan.yml, the scan of a pushed branch. A cancelled run of it is no verdict
# (a newer push superseded it, or it was stopped): it must not keep a green PR off the ready list. A red or still-running
# one still counts, as every check does; land refuses a red one, and waits for a running one.
_SOLO_PUSH_SCAN_CHECK="Scan a pushed branch (publication and credentials)"

# THE PLAIN REVIEWER'S WORD FOR A REPO'S PRS, IN ONE JQ (b263). The listing a
# steward tick already holds names the forge's review decision too, so its PRs are
# judged together by solo_plain - the rule solo_plain_approval runs, in the same
# order - and not by a `gh pr view` and several jq each. One line for each PR that is
# not a draft, not conflicting and has a full head, and may be approved: its word,
# number, head and the PR. The word is `approved`, or `ask` when no recorded verdict
# approves the head and no listing held names a decision: outside a tick, and on
# Forgejo, whose list carries none.
_solo_plain_words() { # <wsdir> <repo> <prs-json>
  local f held='[]'
  f="$(_solo_reviews "$1")"; [ -r "$f" ] || f=/dev/null
  [ "${_SOLO_OWNED_REUSE:-0}" != 1 ] || held="${_SOLO_OWNED_GH[$1|$2]:-[]}"
  printf '%s\n%s\n' "$3" "$held" | jq -rs --rawfile v "$f" --arg k "$2#" "$_FORGE_JQ_GH$_SOLO_JQ"'
    ($v | try fromjson catch null | if type == "object" then . else {} end) as $v
    | (.[1] | map(select(has("reviewDecision")) | {key: (.number | tostring), value: ({reviewDecision} | gh_reviews.decision)}) | from_entries) as $rd
    | .[0][]? | select(.draft == false and .mergeable != "conflicting")
    | select((.head_sha // "") | test("^[0-9a-f]{40}$"))
    | (.number | tostring) as $n | $v[$k + $n] as $r
    | (if solo_plain($r; ""; .head_sha) == "approved" then "approved"
       elif $rd | has($n) then solo_plain($r; $rd[$n]; .head_sha)
       else "ask" end) as $w
    | select($w == "approved" or $w == "ask")
    | [$w, $n, .head_sha, tojson] | join("\t")' 2>/dev/null || true
}

# A solo product's PRs that `cel pr land` would merge right now - by the
# same rules, never looser, or the steward would nag about a PR land refuses:
# merge: self, the PR opened by this workspace's account on its forge or by
# an author repos[].pr_authors lists (solo_owned_prs), open,
# not a draft, not conflicting, every check concluded and none red, approved
# at its exact current head by every reviewer the review policy requires (the
# plain one - the forge's review decision or the recorded verdict - and each
# extra one, solo_extra_approvals: the rule `cel pr land` applies), and
# land_ci_gate passing (every required check green on that
# head). GitHub and Forgejo repos alike, through lib/forge.sh. One
# `<repo><TAB><pr><TAB><head>` line each. The steward nudges the product's
# agent with these; it never lands them itself. A forge that cannot be read
# yields nothing for that repo (an author whose list cannot be read, nothing
# for that author: solo_owned_prs_load) - silence, never a guess.
solo_ready_prs() { # <wsdir> <product>
  local wsdir="$1" product="$2" repo prs pr num head checks word
  [ "$(ws_policy "$wsdir" merge)" = self ] || return 0
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    [ -z "${_STEWARD_SOLO_SKIP[$wsdir|$repo]+x}" ] || continue
    prs="$(solo_owned_prs "$wsdir" "$repo" 2>/dev/null)" || continue
    while IFS=$'\t' read -r word num head pr; do
      [ "$word" = approved ] || [ "$(solo_plain_approval "$wsdir" "$repo" "$num" "$head")" = approved ] || continue
      solo_extra_approvals "$wsdir" "$repo" "$num" "$head" 2>/dev/null | jq -e '.ok' >/dev/null 2>&1 || continue
      checks="$(_solo_forge forge_pr_checks "$wsdir" "$repo" "$num" 2>/dev/null)" || continue
      printf '%s' "$checks" | jq -e --arg h "$head" --arg scan "$_SOLO_PUSH_SCAN_CHECK" '.head_sha == $h and (.checks | length > 0)
        and all(.checks[]; .status == "completed" and (.conclusion == "success" or .conclusion == "skipped" or .conclusion == "neutral"
          or (.conclusion == "cancelled" and .name == $scan)))' >/dev/null 2>&1 \
        || continue
      land_ci_gate "$wsdir" "$repo" "$pr" >/dev/null || continue
      printf '%s\t%s\t%s\n' "$repo" "$num" "$head"
    done < <(_solo_plain_words "$wsdir" "$repo" "$prs")
  done < <(ws_product_repos "$wsdir" "$product")
}

# THE WORKSPACE A SOLO COMMAND ACTS IN, checked in this process (a statement, never in $( )): the
# named one, else the cwd's, else the launch's. A refusal says so on stderr with status 1.
_solo_workspace_check() { # <workspace-or-empty>
  if [ -n "$1" ]; then registry_require "$1" >/dev/null
  elif ! ws_current >/dev/null; then
    [ -n "${CEL_INBOX_WS:-}" ] || die_err "cel pr: not inside a workspace (cd into one, or pass --workspace <name>)"
    registry_require "$CEL_INBOX_WS" >/dev/null
  fi
}

# `<repo>#<n>` or a bare `<n>` when the product has exactly one repo. Sets
# SOLO_WSDIR, SOLO_PRODUCT, SOLO_REPO, SOLO_PR; refuses a repo that is not in
# a solo product.
_solo_resolve() { # <ref> <workspace-or-empty>
  local ref="$1" workspace="$2" repo="" pr=""
  if [ -n "$workspace" ]; then
    SOLO_WSDIR="$(registry_require "$workspace")" || exit 1
  elif ! SOLO_WSDIR="$(ws_current)"; then
    [ -n "${CEL_INBOX_WS:-}" ] || die_err "cel pr: not inside a workspace (cd into one, or pass --workspace <name>)"
    SOLO_WSDIR="$(registry_require "$CEL_INBOX_WS")" || exit 1
  fi
  case "$ref" in
    *#*) repo="${ref%%#*}"; pr="${ref#*#}" ;;
    *)   pr="$ref" ;;
  esac
  [[ "$pr" =~ ^[0-9]+$ ]] || die "cel pr: '$ref' is not <repo>#<pr-number>"
  if [ -z "$repo" ]; then
    local product; product="$(_mode_product "$SOLO_WSDIR")"
    [ -n "$product" ] || die_err "cel pr: which repo? write it as <repo>#$pr"
    local -a rs; mapfile -t rs < <(ws_product_repos "$SOLO_WSDIR" "$product")
    [ "${#rs[@]}" -eq 1 ] || die_err "cel pr: product '$product' has ${#rs[@]} repos - write it as <repo>#$pr"
    repo="${rs[0]}"
  fi
  ws_repo_names "$SOLO_WSDIR" | grep -qxF "$repo" \
    || die_err "cel pr: '$repo' is not a repo of workspace '$(ws_name "$SOLO_WSDIR")'"
  SOLO_PRODUCT="$(ws_product_of_repo "$SOLO_WSDIR" "$repo")"
  [ -n "$SOLO_PRODUCT" ] || die_err "cel pr: '$repo' belongs to no product (workspace.yaml: a product of that name lists other repos)"
  [ "$(ws_build_mode "$SOLO_WSDIR" "$SOLO_PRODUCT")" = solo ] \
    || die_err "cel pr: '$repo' belongs to '$SOLO_PRODUCT', which is not in solo mode (workspace.yaml; cel mode $SOLO_PRODUCT solo)"
  SOLO_REPO="$repo"; SOLO_PR="$pr"
}

# Forge calls go through gh as GH when a caller (a test) set it,
# as lib/land.sh's do.
_solo_forge() { CEL_FORGE_GH="${GH:-gh}" "$@"; }

cmd_solo_review() { # <ref> <approved|changes|blocked> --head <sha> --by <alias> [--focus F | --qa F [--evidence FILE]...] [--scope-drift D] [--note T] [--workspace W]
  local usage="usage: cel pr review <repo>#<pr> <approved|changes|blocked> --head <full-40-char-sha> --by <reviewer-alias> [--focus FOCUS | --qa FOCUS [--evidence FILE]...] [--scope-drift none|scope|size|non_convergence] [--note TEXT] [--workspace NAME]"
  [ $# -ge 2 ] || die "$usage"
  # THE AUTHOR DOES NOT APPROVE ITS OWN WORK. A solo agent wrote the PR; a
  # verdict it recorded itself would make the review a formality and let it
  # land unreviewed code. Its reviewer pane records the verdict.
  [ "${CEL_ROLE:-}" != solo ] \
    || die "cel pr review: a solo agent does not review its own PR - its reviewer (cel agent start reviewer --repo <repo> --pr <n>) records the verdict"
  # Nor does the product's lead: it judges an item against its criteria
  # (cel backlog accept|reject), never the code review.
  [ "${CEL_ROLE:-}" != lead ] \
    || die "cel pr review: a product lead does not review code - it judges acceptance with cel backlog accept|reject; the PR's reviewer records the review verdict"
  local ref="$1" verdict="$2"; shift 2
  local by="" note="" workspace="" head="" head_given=0 focus="" qa="" drift=""
  local -a evidence=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --by)        [ $# -ge 2 ] || die "$usage"; by="$2"; shift 2 ;;
      --note)      [ $# -ge 2 ] || die "$usage"; note="$2"; shift 2 ;;
      --head)      [ $# -ge 2 ] || die "$usage"; head="$2"; head_given=1; shift 2 ;;
      --focus)     [ $# -ge 2 ] || die "$usage"; focus="$2"; shift 2 ;;
      --qa)        [ $# -ge 2 ] || die "$usage"; qa="$2"; shift 2 ;;
      --evidence)  [ $# -ge 2 ] || die "$usage"; evidence+=("$2"); shift 2 ;;
      --scope-drift) [ $# -ge 2 ] || die "$usage"; drift="$2"; shift 2 ;;
      --workspace) [ $# -ge 2 ] || die "$usage"; workspace="$2"; shift 2 ;;
      *) die "cel pr review: unknown argument: $1" ;;
    esac
  done
  # Attributed, and
  # bound to the exact commit the reviewer read - never inferred.
  case "$verdict" in approved|changes|blocked) ;; *) die "cel pr review: verdict must be approved, changes or blocked (got: $verdict)";; esac
  [ -z "$focus" ] || [ -z "$qa" ] || die "cel pr review: --focus and --qa name two different agents (an extra reviewer, a QA agent) - give the one you are. Nothing recorded"
  # BLOCKED is a QA agent's word: it could not run the change (no preview
  # declared, a build that will not start, no browser). A code reviewer can
  # always read the code, so it has no such verdict.
  [ "$verdict" != blocked ] || [ -n "$qa" ] \
    || die "cel pr review: blocked is a QA agent's verdict (--qa) - it could not run the change; a reviewer reads the code and says approved or changes. Nothing recorded"
  [ "${#evidence[@]}" -eq 0 ] || [ -n "$qa" ] \
    || die "cel pr review: --evidence is a QA agent's (--qa) - a reviewer's findings travel by inbox. Nothing recorded"
  # SCOPE DRIFT is the plain reviewer's word on how far the change has
  # drifted from its handover (docs/pipelines.md "Review and QA in a run").
  if [ -n "$drift" ]; then
    [ -z "$focus$qa" ] || die "cel pr review: --scope-drift is the PR's reviewer's word, not an extra reviewer's or a QA agent's (--focus, --qa). Nothing recorded"
    case "$drift" in none|scope|size|non_convergence) ;;
      *) die "cel pr review: --scope-drift is none, scope, size or non_convergence (got: $drift). Nothing recorded" ;; esac
  fi
  [ -n "$by" ] || die "cel pr review: --by <reviewer-alias> is required - an unattributed verdict is not a review"
  [ "$head_given" -eq 1 ] || die "cel pr review: --head <full-40-char-commit-sha> is required - the verdict covers the commit you reviewed"
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "cel pr review: --head must be a full 40-character lowercase commit SHA (got: '$head')"
  _solo_resolve "$ref" "$workspace"
  cel_assert_reviewer_identity "$by" "$SOLO_WSDIR" "$SOLO_REPO" "$SOLO_PR" \
    || die "cel pr review: caller does not match the reviewer identity - nothing recorded"
  # AN EXTRA REVIEWER'S VERDICT IS ITS OWN, from the reviewer launched for
  # that focus: `cel pr land` counts it only from exactly that alias, so it
  # is recorded only by a caller whose launch line said it is that reviewer
  # (CEL_ROLE=reviewer, CEL_INBOX_ME the alias). AND A REVIEWER SIGNS ONLY AS
  # ITSELF: on the plain slot too, a caller launched as a reviewer must give
  # --by equal to its own mailbox, so a focus reviewer cannot write the plain
  # verdict under the plain alias. On herdr this identity is the launch
  # environment - the same trust as the author guard above, which any process
  # on the box could imitate; a Rex reviewer is bound to its PR and alias by
  # cel_assert_reviewer_identity (its receipt).
  local slot="" f k
  if [ -n "$focus" ]; then
    review_focus_valid "$focus" || die "cel pr review: $(review_focus_refusal "$focus") - nothing recorded"
    [ "$by" = "$(review_alias "$SOLO_REPO" "$SOLO_PR" "$focus")" ] \
      || die "cel pr review: the $focus reviewer of $SOLO_REPO#$SOLO_PR is $(review_alias "$SOLO_REPO" "$SOLO_PR" "$focus"), not '$by' - nothing recorded"
    [ "${CEL_ROLE:-}" = reviewer ] && [ "${CEL_INBOX_ME:-}" = "$by" ] \
      || die "cel pr review: a $focus verdict is recorded by the reviewer started for it (cel agent start reviewer --repo $SOLO_REPO --pr $SOLO_PR --focus $focus), from its own pane - nothing recorded"
    slot="$(review_slot "$focus")"
  elif [ -n "$qa" ]; then
    # A QA AGENT'S VERDICT, by the same rule: only from the QA agent started
    # for that focus, under its alias (lib/review-policy.sh).
    review_focus_valid "$qa" qa || die "cel pr review: $(review_focus_refusal "$qa" qa) - nothing recorded"
    [ "$by" = "$(review_alias "$SOLO_REPO" "$SOLO_PR" "$qa" qa)" ] \
      || die "cel pr review: the $qa QA agent of $SOLO_REPO#$SOLO_PR is $(review_alias "$SOLO_REPO" "$SOLO_PR" "$qa" qa), not '$by' - nothing recorded"
    [ "${CEL_ROLE:-}" = reviewer ] && [ "${CEL_INBOX_ME:-}" = "$by" ] \
      || die "cel pr review: a $qa QA verdict is recorded by the QA agent started for it ($(review_start_cmd "$SOLO_REPO" "$SOLO_PR" "$qa" qa)), from its own pane - nothing recorded"
    slot="$(review_slot "$qa" qa)"
  else
    for k in $REVIEW_KINDS; do
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        [ "$by" != "$(review_alias "$SOLO_REPO" "$SOLO_PR" "$f" "$k")" ] || {
          [ "$k" = qa ] && die "cel pr review: $by is the $f QA agent - record its verdict with --qa $f. Nothing recorded"
          die "cel pr review: $by is the $f reviewer - record its verdict with --focus $f. Nothing recorded"
        }
      done < <(review_focus_names "$k")
    done
    if [ "${CEL_ROLE:-}" = reviewer ] && [ -n "${CEL_INBOX_ME:-}" ]; then
      [ "$by" = "$CEL_INBOX_ME" ] \
        || die "cel pr review: you are $CEL_INBOX_ME, not '$by' - a reviewer records only its own verdict (an extra reviewer's with --focus, a QA agent's with --qa). Nothing recorded"
    fi
  fi
  # A QA VERDICT SHOWS WHAT IT SAW. `approved` and `changes` carry at least
  # one evidence file (a screenshot, a recording, a log): a regular file, not
  # a symlink, not empty, an image in fact when its name says png/jpg/webp/gif,
  # and named with the head it shows. And they stand on a run of that head:
  # this slot's own preview (`cel serve preview --qa <focus> --head <sha>`, its
  # record's qa and head) must be on record when the verdict is. `blocked`
  # says why in --note instead.
  local h12="${head:0:12}" e
  if [ -n "$qa" ]; then
    [ "$verdict" != blocked ] || [ -n "$note" ] \
      || die "cel pr review: a blocked verdict says why - --note \"<what stopped you running the change>\". Nothing recorded"
    if [ "$verdict" != blocked ]; then
      [ "${#evidence[@]}" -gt 0 ] \
        || die "cel pr review: a QA $verdict verdict needs --evidence <file> (a screenshot or recording of what you saw, named with the head it shows, e.g. login-$h12.png). Nothing recorded"
      local pmeta; pmeta="$(_preview_meta "$(_preview_name "$SOLO_REPO" "$SOLO_PR" "$qa")")"
      jq -e --arg q "$qa" --arg h "$head" '.qa == $q and .head == $h' "$pmeta" >/dev/null 2>&1 \
        || die "cel pr review: no $qa QA preview of $SOLO_REPO#$SOLO_PR at $h12 is on record - a QA $verdict is of the head you ran: $(printf 'cel serve preview %s#%s --qa %s --head %s' "$SOLO_REPO" "$SOLO_PR" "$qa" "$head"), then record (or record blocked, saying why it would not run). Nothing recorded"
    fi
    for e in "${evidence[@]}"; do
      [ ! -L "$e" ] || die "cel pr review: evidence $e is a symlink - pass the file itself. Nothing recorded"
      [ -f "$e" ] || die "cel pr review: evidence $e is not a file. Nothing recorded"
      [ -s "$e" ] || die "cel pr review: evidence $e is empty. Nothing recorded"
      case "${e##*/}" in
        *"$h12"*) ;;
        *) die "cel pr review: evidence ${e##*/} is not named with the head it shows ($h12) - name each file with the head you ran. Nothing recorded" ;;
      esac
      _solo_evidence_type_ok "$e" || die "cel pr review: evidence ${e##*/} is not the image its name says it is. Nothing recorded"
    done
  fi

  if [ "$verdict" = approved ]; then
    # AN APPROVAL IS ONLY EVER FOR THE PR'S CURRENT REMOTE HEAD, on a PR this
    # workspace's account opened or an author repos[].pr_authors lists
    # (solo_pr_author_ok). The forge validates; it never supplies the SHA.
    local pr me author state rhead
    me="$(_solo_forge forge_whoami "$SOLO_WSDIR" "$SOLO_REPO")" \
      || die "cel pr review: cannot establish the account this workspace acts as on $SOLO_REPO's forge (see above) - an approval is not recorded unverified"
    me="$(printf '%s' "$me" | jq -r '.login // ""')"
    pr="$(_solo_forge forge_pr_view "$SOLO_WSDIR" "$SOLO_REPO" "$SOLO_PR")" || die "cel pr review: cannot read $SOLO_REPO#$SOLO_PR from its forge - nothing recorded"
    author="$(printf '%s' "$pr" | jq -r '.author // ""')"
    state="$(printf '%s' "$pr" | jq -r '.state // ""')"
    rhead="$(printf '%s' "$pr" | jq -r '.head_sha // ""')"
    solo_pr_author_ok "$SOLO_WSDIR" "$SOLO_REPO" "$author" "$me" >/dev/null \
      || die "cel pr review: #$SOLO_PR was opened by '${author:-?}', not this workspace's account ('${me:-?}') nor an author repos[].pr_authors lists - nothing recorded; $(solo_pr_author_hint "$SOLO_REPO" "$author")"
    [ "$state" = open ] || die "cel pr review: #$SOLO_PR is ${state:-in no known state}, not open - nothing recorded"
    [ "$rhead" = "$head" ] \
      || die "cel pr review: --head $head is not #$SOLO_PR's current head (${rhead:-unknown}) - re-review the current head. Nothing recorded"
  fi

  # The evidence is copied beside the verdict - the bytes, never a link - with
  # its sha256 and size: the QA agent's checkout and preview go when it is
  # retired, its evidence does not. Directories 0700 and files 0600, whatever
  # the umask, like the review evidence it came from.
  local evjson='[]'
  if [ "${#evidence[@]}" -gt 0 ]; then
    local evdir="$SOLO_WSDIR/.cel/qa-evidence/$SOLO_REPO-pr-$SOLO_PR/$slot" dest sum size
    mkdir -p -- "$SOLO_WSDIR/.cel" && (umask 077 && mkdir -p -- "$evdir") || die "cel pr review: could not create $evdir - nothing recorded"
    for e in "${evidence[@]}"; do
      dest="$evdir/${e##*/}"
      if [ "$(readlink -f -- "$e")" != "$(readlink -f -- "$dest" 2>/dev/null)" ]; then
        rm -f -- "$dest"
        (umask 077 && cp --no-dereference -- "$e" "$dest") && chmod 600 -- "$dest" \
          || die "cel pr review: could not copy $e to $evdir - nothing recorded"
      fi
      sum="$(sha256sum -- "$dest" | cut -d' ' -f1)" size="$(stat -c %s -- "$dest")"
      evjson="$(jq -c --arg p "$dest" --arg s "$sum" --argjson n "$size" '. + [{path:$p, sha256:$s, size:$n}]' <<<"$evjson")"
    done
  fi
  # THE PR'S RUN HEARS IT FIRST. A plain verdict on a PR whose run is at a
  # review step goes into that run's record too, through `cel pipeline
  # verdict` (the run's lock and checks): the run takes it only at its
  # current head, and when it refuses, nothing is recorded here either - so
  # the run's record and this one never disagree. This record stays what
  # `cel pr land` proves a head by; a PR of a product with no runs is as it
  # was, and `cel pipeline` is not asked.
  if [ -z "$slot" ] && [ -d "$SOLO_WSDIR/.cel/runs/$SOLO_PRODUCT" ]; then
    local -a pv=(pipeline verdict "$SOLO_PRODUCT" "$SOLO_REPO#$SOLO_PR" "$verdict" --head "$head" --by "$by")
    [ -z "$note" ] || pv+=(--note "$note")
    [ -z "$drift" ] || pv+=(--scope-drift "$drift")
    local ran
    ran="$(cd "$SOLO_WSDIR" && "$CEL_ROOT/bin/cel" "${pv[@]}" 2>&1)" \
      || die "cel pr review: ${ran#cel pipeline verdict: }"
  fi
  _solo_reviews_update "$SOLO_WSDIR" --arg k "$(_solo_review_key "$SOLO_REPO" "$SOLO_PR" "$slot")" --arg v "$verdict" --arg by "$by" \
    --arg note "$note" --arg head "$head" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson ev "$evjson" --arg qa "$qa" \
    --arg drift "$drift" \
    '.[$k] = ({verdict:$v, by:$by, note:$note, head:$head, at:$at} + (if $qa != "" then {evidence:$ev} else {} end)
              + (if $drift != "" then {scope_drift:$drift} else {} end))' \
    || die "cel pr review: could not write $(_solo_reviews "$SOLO_WSDIR")"
  c_ok "$SOLO_REPO#$SOLO_PR reviewed: $verdict by $by${focus:+ ($focus)}${qa:+ (qa $qa${evidence[0]:+, ${#evidence[@]} evidence file(s)})} (head ${head:0:12})"
}

# THE REPO'S OWN GATE, AT EXACTLY THE HEAD BEING MERGED. Used only when the
# base branch gates nothing, so CI cannot stand in. It runs in a checkout of
# this repo whose HEAD is that commit with nothing modified, staged or
# untracked - the solo agent's own worktree for the branch (its dependencies
# installed). No such checkout is a
# refusal, never a guess. The commit is also fetched from the forge as the
# PR's own ref (refs/pull/<n>/head, which GitHub and Forgejo both serve): the
# head the gate passes must be the head the forge would merge. Prints the
# merge-body line on success, the reason on failure.
_solo_local_gate() { # <wsdir> <repo> <pr> <head> <gate>
  local wsdir="$1" repo="$2" pr="$3" head="$4" gate="$5" repodir wt="" w h rc=0 t0 secs
  repodir="$wsdir/repos/$repo"
  # WHICH checkout: the one the caller stands in when it qualifies (the solo
  # agent's prepared worktree, dependencies installed), else the first other
  # qualifying one - never a reviewer's read-only checkout, which has no
  # dependencies and belongs to the review.
  local here; here="$(git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || true)"
  local -a cands=()
  while read -r w h; do
    [ "$h" = "$head" ] || continue
    # a reviewer's checkout, the repo reviewer's (docs/pipelines.md "The repo
    # reviewer") or a shared agent's job's (docs/shared-agents.md)
    case "$w" in */cel/reviews/*|*/.cel/solo/*/lane-job-*/review|*/.cel/shared/*/*/*/job/review) continue ;; esac
    # nothing modified, staged or untracked (ignored build output is fine):
    # anything else could change the gate's outcome at "exactly this head"
    [ -z "$(git -C "$w" status --porcelain 2>/dev/null)" ] || continue
    if [ -n "$here" ] && [ "$(readlink -f "$w")" = "$(readlink -f "$here")" ]; then cands=("$w" "${cands[@]}"); else cands+=("$w"); fi
  done < <(git -C "$repodir" worktree list --porcelain 2>/dev/null | awk '/^worktree /{w=$2} /^HEAD /{print w, $2}')
  wt="${cands[0]:-}"
  [ -n "$wt" ] || { printf '%s' "no clean checkout of $repo is at $head - the base branch gates nothing, so the repo gate (\`$gate\`) must run at exactly that head: check it out (your branch worktree, nothing modified or untracked) and land again"; return 1; }
  [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" = "$head" ] || { printf '%s' "$wt moved off $head"; return 1; }
  local pref="refs/cel/land/pull-$pr" fetched
  git -C "$repodir" fetch -q origin "+refs/pull/$pr/head:$pref" 2>/dev/null \
    || { printf '%s' "could not fetch refs/pull/$pr/head from $repo's origin - nothing proves the forge would merge $head"; return 1; }
  fetched="$(git -C "$repodir" rev-parse "$pref" 2>/dev/null)"
  git -C "$repodir" update-ref -d "$pref" 2>/dev/null || true
  [ "$fetched" = "$head" ] \
    || { printf '%s' "the forge's refs/pull/$pr/head is ${fetched:-nothing}, not $head - the PR moved; land again"; return 1; }
  c_warn "cel pr land: the base branch gates nothing - running the repo gate \`$gate\` in $wt at ${head:0:12}" >&2
  t0="$(date +%s)"
  ( cd "$wt" && timeout "${CEL_SOLO_GATE_TIMEOUT:-5400}" bash -c "$gate" ) >&2 || rc=$?
  secs=$(( $(date +%s) - t0 ))
  [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" = "$head" ] || { printf '%s' "the checkout moved off $head while the gate ran - nothing proven"; return 1; }
  [ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ] \
    || { printf '%s' "the gate changed files in $wt (git status is not clean afterwards) - what passed is not $head; make the gate leave the tree as it found it"; return 1; }
  [ "$rc" -eq 0 ] || { printf '%s' "the repo gate (\`$gate\`) did not pass at $head (exit $rc after ${secs}s) - a red gate is a finding, not a formality"; return 1; }
  printf 'Gate: local `%s` passed on %s (%ss; base branch has no required checks)' "$gate" "$head" "$secs"
}

# A NAME IN THE MERGE RECORD IS ONE TOKEN. Lander and reviewer names go into
# the squash message's trailers and the PR comment, so a newline in one would
# forge a trailer. A name with a control character, or with nothing usable,
# is refused (rc 1); a login-shaped one ([A-Za-z0-9._-], as GitHub and
# Forgejo logins and Celestial's aliases are) is kept as it is; anything else
# goes through the alias rule (cel_alias_norm).
_solo_land_name() { # <name> -> the name to record
  local n
  case "$1" in ""|*[[:cntrl:]]*) return 1 ;; esac
  if [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then printf '%s' "$1"; return 0; fi
  n="$(cel_alias_norm "$1")"
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

# A forge's merge error is the forge's text, not ours, and it goes on a public
# PR page: a URL carrying credentials, $HOME, an absolute or `~` path, a
# `token=`/`password:`/`Bearer` value, and any long hex or base64-like run
# (a token, a key) are replaced with a placeholder. Fails when it cannot run.
_solo_redact_forge_reason() { # <text>
  printf '%s' "$1" | python3 -c '
import os, re, sys
s = sys.stdin.read()
s = re.sub(r"\b[A-Za-z][A-Za-z0-9+.-]*://[^\s/@]*@\S*", "<url>", s)
home = os.environ.get("HOME", "").rstrip("/")
if len(home) > 1: s = s.replace(home, "<home>")
s = re.sub(r"(?i)\b(authorization)(\s*[=:]\s*|\s+)(?:(?:bearer|basic|token|digest)\s+)?\S+", r"\1\2<redacted>", s)
s = re.sub(r"(?i)(\w*(?:token|secret|password|passwd|api[_-]?key))(\s*[=:]\s*|\s+)(?!<redacted>)\S+", r"\1\2<redacted>", s)
s = re.sub(r"(?i)\b(bearer|basic)\s+(?!<redacted>)\S+", r"\1 <redacted>", s)
s = re.sub(r"(^|[\s(\x27\"=,\[])(?:~|<home>)?/[A-Za-z0-9._~@%+-][^\s\x27\")\],]*", r"\1<path>", s)
s = re.sub(r"(^|[\s(\x27\"=,\[])(?:~|<home>)(?=[\s\x27\"),\]]|$)", r"\1<path>", s)
s = re.sub(r"\b[0-9A-Fa-f]{32,}\b", "<hex>", s)
s = re.sub(r"[A-Za-z0-9+/_-]{32,}={0,2}", "<redacted>", s)
sys.stdout.write(s)
'
}

# WHAT THE STEP LEFT IN ITS SESSION IS KILLED - and only that. The step's
# session id is its leader's pid, and once the step is reaped that pid can be
# reused, so <sid> is killed only while it still has members (checked just
# before the kill), and never when it is this shell's own session. A step
# that ended with nothing left behind kills nothing.
_solo_kill_session() { # <sid>
  local sid="$1" own
  [[ "$sid" =~ ^[1-9][0-9]*$ ]] || return 0
  own="$(ps -o sid= -p "$$" 2>/dev/null | tr -d ' ')"
  [ -n "$own" ] && [ "$sid" != "$own" ] || return 0
  [ -n "$(ps -s "$sid" -o pid= 2>/dev/null)" ] || return 0
  pkill -KILL -s "$sid" 2>/dev/null || true
}

# THE RISK CHECKPOINT'S STEP IN A LAND, RECORD-ONLY (lib/checkpoint.sh,
# docs/checkpoint.md): the call on the head about to merge is recorded, so the
# checkpoint's learning clock runs on every PR. It NEVER refuses and never
# changes what happens next - always status 0:
#   - it has a time budget (CEL_CHECKPOINT_LAND_BUDGET, default 60s) for all
#     of it: forge reads, git, the rules. Out of time, it is ended and the
#     land goes on; the record says the step timed out, nothing is dropped.
#   - it runs in a session of its own, and whatever it started that is still
#     there when it ends - in time or not - is killed with it.
#   - a call that cannot be made (no checkout, no python3 or jq, the forge
#     unreadable) is a warning.
solo_land_checkpoint() { # <wsdir> <repo> <pr> <pr-json>
  local budget="${CEL_CHECKPOINT_LAND_BUDGET:-60}" rc=0 sidf sid head
  [[ "$budget" =~ ^[1-9][0-9]*$ ]] || budget=60
  sidf="$(mktemp)" || { c_warn "cel pr land: the risk checkpoint could not start (no temporary file) - record-only, so the land goes on"; return 0; }
  timeout -k 5 "$budget" setsid bash -c 'printf %s "$$" > "$1"; shift; . "$CEL_ROOT/lib/checkpoint.sh" && checkpoint_record "$@"' \
    cel-checkpoint "$sidf" "$1" "$2" "$3" land "$4" || rc=$?
  sid="$(cat "$sidf" 2>/dev/null)"; rm -f "$sidf"
  _solo_kill_session "$sid"
  case "$rc" in
    0) ;;
    124|137)
      head="$(jq -r '.head_sha // ""' <<<"$4" 2>/dev/null)" || head=""
      if ( . "$CEL_ROOT/lib/checkpoint.sh" && checkpoint_record_timeout "$1" "$2" "$3" "$head" land "$budget" ) 2>/dev/null; then
        c_warn "cel pr land: the risk checkpoint ran out of its ${budget}s budget for #$3 - recorded as timed out; record-only, so the land goes on"
      else
        c_warn "cel pr land: the risk checkpoint ran out of its ${budget}s budget for #$3, and the timeout could not be recorded - record-only, so the land goes on"
      fi ;;
    *) c_warn "cel pr land: the risk checkpoint recorded no call for #$3 (see above) - record-only, so the land goes on" ;;
  esac
  return 0
}

cmd_solo_land() { # <ref> [--workspace W]
  [ $# -ge 1 ] || die "usage: cel pr land <repo>#<pr> [--workspace NAME]"
  # Landing is the solo agent's (or a person's) act, never a reviewer's: the
  # reviewer judges, it does not merge what it judged.
  case "${CEL_ROLE:-}" in
    reviewer|lead) die "cel pr land: a ${CEL_ROLE} does not merge - the product's agent lands an approved PR" ;;
  esac
  # A merge's checks and its reviewer's retirement are this checkout's code:
  # never run them through the update window (lib/rt.sh).
  # shellcheck source=lib/rt.sh
  . "$CEL_ROOT/lib/rt.sh"
  rt_require_current "cel pr land"
  local ref="$1" workspace=""; shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ $# -ge 2 ] || die "cel pr land: --workspace needs a value"; workspace="$2"; shift 2 ;;
      *) die "cel pr land: unknown argument: $1" ;;
    esac
  done
  _solo_resolve "$ref" "$workspace"
  # a read-only repo is landed by no agent (repos[].read_only); a person's own land is not refused here
  ws_repo_read_only_refuse "pr land" "$SOLO_WSDIR" "$SOLO_REPO" || exit 1
  local wsdir="$SOLO_WSDIR" num="$SOLO_PR" desc provider forge slug
  desc="$(forge_repo "$wsdir" "$SOLO_REPO" "$wsdir/repos/$SOLO_REPO")" || die "cel pr land: cannot resolve the forge for '$SOLO_REPO'"
  provider="$(printf '%s' "$desc" | jq -r .provider)"
  slug="$(printf '%s' "$desc" | jq -r '"\(.owner)/\(.repo)"')"
  case "$provider" in github) forge=GitHub ;; forgejo) forge=Forgejo ;; *) forge="$provider" ;; esac

  local me
  me="$(_solo_forge forge_whoami "$wsdir" "$SOLO_REPO")" \
    || die "cel pr land: refusing to act for workspace '$(ws_name "$wsdir")': the account it acts as on $forge cannot be established (see above)"
  me="$(printf '%s' "$me" | jq -r '.login // ""')"
  [ "$(ws_policy "$wsdir" merge)" = self ] \
    || die "cel pr land: this workspace's policy.merge is humans-only - tell the owner #$num is ready; do not merge it"

  local pr; pr="$(_solo_forge forge_pr_view "$wsdir" "$SOLO_REPO" "$num")" || die "cel pr land: no PR #$num on $slug ($forge)"
  local author head author_kind
  author="$(printf '%s' "$pr" | jq -r '.author // ""')"
  head="$(printf '%s' "$pr" | jq -r '.head_sha // ""')"
  author_kind="$(solo_pr_author_ok "$wsdir" "$SOLO_REPO" "$author" "$me")" \
    || die "cel pr land: #$num was opened by '$author', not this workspace's account ('$me') nor an author repos[].pr_authors lists - someone else's PR is theirs to land; $(solo_pr_author_hint "$SOLO_REPO" "$author")"
  [ "$(printf '%s' "$pr" | jq -r .state)" = open ] || die "cel pr land: #$num is not open"
  [ "$(printf '%s' "$pr" | jq -r .draft)" = false ] || die "cel pr land: #$num is still a draft"
  [ -n "$head" ] || die "cel pr land: #$num reports no head commit - cannot pin the merge to a reviewed head. Nothing merged."
  # A UI PR's QA recording running at this head is waited for, bounded and said (lib/qa-record.sh qa_wait_for_recording);
  # otherwise, and after the wait, land goes on as it did.
  # shellcheck source=lib/qa-record.sh
  . "$CEL_ROOT/lib/qa-record.sh"
  qa_wait_for_recording "$wsdir" "$SOLO_REPO" "$num" "$head"
  # WHO SAYS THIS IS APPROVED: the forge's own review decision where it can;
  # where the author would have to approve their own PR, the recorded
  # verdict - for this exact head. Either way the approvers are named: the
  # recorded verdict's reviewer when it approved this head, and the accounts
  # whose latest review the forge counted.
  local reviews rd rv review_by="" review_note="" approved_via="" forge_by=""
  reviews="$(_solo_forge forge_pr_reviews "$wsdir" "$SOLO_REPO" "$num")" || die "cel pr land: cannot read #$num's reviews from $forge. Nothing merged."
  rd="$(printf '%s' "$reviews" | jq -r '.decision // "none"')"
  rv="$(solo_review_get "$wsdir" "$SOLO_REPO" "$num")"
  if [ "$(printf '%s' "$rv" | jq -r '.verdict // ""')" = approved ] && [ "$(printf '%s' "$rv" | jq -r '.head // ""')" = "$head" ]; then
    review_by="$(printf '%s' "$rv" | jq -r '.by // ""')"
    review_note="$(printf '%s' "$rv" | jq -r '.note // ""')"
  fi
  if [ "$rd" = approved ]; then
    approved_via="$forge approval"
    # one login a line: a login carrying a control character (a newline would
    # split it into two "names") refuses the land rather than be split
    forge_by="$(printf '%s' "$reviews" | jq -r '[.reviews[] | select((.author // "") != "")] | group_by(.author)
      | map(last | select(.state == "approved") | .author) | .[]
      | if test("[[:cntrl:]]") then error("a reviewer login carries a control character") else . end')" \
      || die "cel pr land: a $forge reviewer login on #$num carries a control character - it cannot be named in the merge record. Nothing merged."
  elif [ -n "$review_by" ]; then
    approved_via="verdict by $review_by ($forge cannot approve a PR its own author would review)"
  elif [ "$(printf '%s' "$rv" | jq -r '.verdict // ""')" = approved ]; then
    die "cel pr land: the recorded approval is for head $(printf '%s' "$rv" | jq -r '.head // "?"' | cut -c1-12), but #$num is at ${head:0:12} - the PR moved since its review; re-review it. Nothing merged."
  else
    die "cel pr land: #$num is not approved (review decision=$rd, recorded verdict=$(printf '%s' "$rv" | jq -r '.verdict // "none"' 2>/dev/null || printf none))"
  fi

  # AND EVERY EXTRA AGENT THE POLICY REQUIRES - extra reviewers and QA
  # agents, from the files the PR touches now, not from whoever was started.
  # Each counts only by a verdict its own alias recorded for exactly this
  # head (a QA agent's `blocked` never counts); one started by hand (--focus
  # or --qa, not required) is advisory, except that its `changes` at this
  # head blocks (solo_extra_approvals).
  local extra extra_err gaps
  extra_err="$(mktemp)"
  extra="$(solo_extra_approvals "$wsdir" "$SOLO_REPO" "$num" "$head" 2>"$extra_err")" \
    || { local why; why="$(head -c 600 "$extra_err")"; rm -f "$extra_err"
         die "cel pr land: ${why:-the review policy could not be read} - nothing proves #$num has every review the workspace requires. Nothing merged."; }
  rm -f "$extra_err"
  if ! printf '%s' "$extra" | jq -e '.ok' >/dev/null; then
    gaps="$(solo_extra_gaps "$extra" "$SOLO_REPO" "$num" "$head" | sed 's/^/  - /')"
    die "cel pr land: #$num at ${head:0:12} lacks a review the workspace's policy requires:
$gaps
Nothing merged."
  fi
  local extra_by
  extra_by="$(printf '%s' "$extra" | jq -r "$_SOLO_JQ_WHAT"'.required[] | "Reviewed-by: \(.alias) (approved, \(extra_what))"')"
  [ -z "$extra_by" ] || approved_via="$approved_via, and $(printf '%s' "$extra" | jq -r '[.required[].alias] | join(", ")')"

  # The latest run of each check, from the forge.
  local checks; checks="$(_solo_forge forge_pr_checks "$wsdir" "$SOLO_REPO" "$num")" || die "cel pr land: cannot read #$num's checks from $forge. Nothing merged."
  local red; red="$(printf '%s' "$checks" | jq '[.checks[] | select(.conclusion == "failure" or .conclusion == "error")] | length')"
  [ "$red" = 0 ] || die "cel pr land: #$num has $red failing check(s) - a red check is a finding, not a formality"
  # A latest run still going is not green yet (a re-run, a slow suite).
  local pending; pending="$(printf '%s' "$checks" | jq -r '[.checks[] | select(.status != "completed") | (.name // "?")] | join(", ")')"
  [ -z "$pending" ] || die "cel pr land: #$num still has check(s) running: $pending - land once they finish. Nothing merged."
  [ "$(printf '%s' "$pr" | jq -r .mergeable)" != conflicting ] \
    || die "cel pr land: #$num has conflicts - rebase it, then land again"
  # CI stands in for the gate when the base branch's required checks are all
  # green on this head. When the base branch gates nothing at all, the repo's
  # own gate (workspace.yaml `gate:`) runs instead, in a clean checkout at
  # exactly this head.
  local gate_body gate_out rc=0
  gate_out="$(mktemp)"
  land_ci_gate "$wsdir" "$SOLO_REPO" "$pr" > "$gate_out" || rc=$?
  gate_body="$(cat "$gate_out")"; rm -f "$gate_out"
  if [ "$rc" -ne 0 ]; then
    local gate; gate="$(ws_repo_get "$wsdir" "$SOLO_REPO" gate)"; [ "$gate" = null ] && gate=""
    [ "${LAND_CI_UNPROTECTED:-0}" = 1 ] && [ -n "$gate" ] || die "cel pr land: $gate_body. Nothing merged."
    gate_body="$(_solo_local_gate "$wsdir" "$SOLO_REPO" "$num" "$head" "$gate")" \
      || die "cel pr land: $gate_body. Nothing merged."
  fi

  # THE RISK CHECKPOINT, RECORD-ONLY: bounded, never refuses (solo_land_checkpoint).
  solo_land_checkpoint "$wsdir" "$SOLO_REPO" "$num" "$pr"

  # WHO LANDED IT AND WHO APPROVED IT. The forge shows every land as merged by
  # the workspace's account - the owner's token - whichever agent ran it. So
  # the squash message names them as git trailers in its last paragraph (the
  # review note, free text, in a paragraph of its own above them), and the PR
  # page says the same in a comment. Decided before AFK admits anything or
  # anything is posted: a name that cannot be recorded refuses the land with
  # nothing begun. The lander is the alias the launch gave this agent
  # (CEL_INBOX_ME) only when it runs in a role that lands (solo, or an
  # orchestrator); a shell with no role is a person, recorded as the forge
  # account by hand, whatever alias its environment carries; any other role is
  # named by fixed text, never by environment text.
  local lander by_hand="" l a w name trailers="" reviewers
  local -a who=()
  case "${CEL_ROLE:-}" in
    "") lander="$(_solo_land_name "$me")" || die "cel pr land: the forge account $(printf '%q' "$me") cannot be named in the merge record - nothing merged"
        by_hand=1 ;;
    solo|orchestrator)
      if [ -n "${CEL_INBOX_ME:-}" ]; then
        lander="$(_solo_land_name "$CEL_INBOX_ME")" \
          || die "cel pr land: this agent's alias $(printf '%q' "$CEL_INBOX_ME") cannot be named in the merge record (a control character, or nothing usable) - nothing merged"
      else
        lander="an unnamed agent"
      fi ;;
    *) lander="an unnamed agent" ;;
  esac
  if [ -n "$review_by" ]; then
    name="$(_solo_land_name "$review_by")" \
      || die "cel pr land: the recorded reviewer $(printf '%q' "$review_by") cannot be named in the merge record - re-record the review under its alias. Nothing merged."
    trailers+="Reviewed-by: $name (approved)"$'\n'; who+=("$name")
  fi
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    name="$(_solo_land_name "$l")" || die "cel pr land: the $forge reviewer $(printf '%q' "$l") cannot be named in the merge record - nothing merged"
    trailers+="Reviewed-by: $name (approved on $forge)"$'\n'
    [[ " ${who[*]} " == *" $name "* ]] || who+=("$name")
  done <<<"$forge_by"
  # @tsv escapes any control character in the policy's focus text
  while IFS=$'\t' read -r a w; do
    [ -n "$a" ] || continue
    name="$(_solo_land_name "$a")" || die "cel pr land: the extra reviewer $(printf '%q' "$a") cannot be named in the merge record - nothing merged"
    trailers+="Reviewed-by: $name (approved, $w)"$'\n'
    [[ " ${who[*]} " == *" $name "* ]] || who+=("$name")
  done < <(printf '%s' "$extra" | jq -r "$_SOLO_JQ_WHAT"'.required[] | [.alias, extra_what] | @tsv')
  # A PR the workspace's account did not open says whose it was, and why that
  # was allowed (the login matched ws_repo_pr_authors' login shape already).
  [ "$author_kind" != listed ] || trailers+="PR-author: $author (allowed by repos[].pr_authors)"$'\n'
  trailers+="Landed-by: $lander (cel pr land${by_hand:+, by hand})"$'\n'"$gate_body"
  local body="${review_note:+$review_note$'\n\n'}$trailers"
  local bad; bad="$(land_body_hygiene "$body")" || die "cel pr land: could not run the hygiene check on the commit body - nothing was merged"
  [ -z "$bad" ] || die "cel pr land: the commit body (the review note, or a name in it) carries a ticket-shaped token the hygiene scan rejects: $(printf '%s' "$bad" | tr '\n' ' ')- re-record the review without it. Nothing was merged."
  reviewers="$(printf '%s, ' "${who[@]}")"; reviewers="${reviewers%, }"
  local said="checks green" as="$lander${by_hand:+ (by hand)}"
  case "$gate_body" in "Gate: local"*) said="checks green, repo gate passed at that head" ;; esac

  # AFK admits here and records after the merge, saying whether it went through.
  if afk_active; then
    local afk_ev
    afk_ev="$(jq -n --arg ws "$(ws_name "$wsdir")" --arg slug "$slug" --arg num "$num" --arg via "$approved_via" \
      --arg gate "$(case "$gate_body" in "Gate: local"*) printf pass;; *) printf ci;; esac)" \
      '{review:"approved", checks:"green", gate:$gate, mergeable:true, author:"solo",
        workspace:$ws, pr:$num, slug:$slug, approved_via:$via}')"
    afk_begin land "$afk_ev" "$slug#$num (solo) - approved via $approved_via, checks green" \
      || die "cel pr land: AFK did not authorise this merge - see the refusal above. Nothing was merged."
  fi

  # The PR page's copy of the record, part of the land AFK (when on) has just
  # admitted: `(attempting)` just before the merge, and a follow-up if the
  # forge refuses it, so the page never says "landing" over a PR that did not
  # land. A refused comment is reported and never stops the merge - the
  # trailers carry the record either way.
  _solo_forge forge_pr_comment "$wsdir" "$SOLO_REPO" "$num" \
    "Landing as $as via cel pr land (attempting): approved by ${reviewers:-a $forge reviewer} at $head, $said." >/dev/null \
    || c_warn "cel pr land: could not post the landing comment on #$num (see above) - merging anyway; the merge commit's Landed-by trailer still names the lander"
  # MERGE ONLY THE HEAD THAT WAS CHECKED: the forge refuses if it moved since.
  # A request that failed after it was sent (2) may have merged with its answer
  # lost, so the PR is read back and that decides (b260); it is never sent again.
  local merge_err why raw_why="" merge_rc=0 became=open; merge_err="$(mktemp)"
  _solo_forge forge_pr_merge "$wsdir" "$SOLO_REPO" "$num" "$head" "$body" >/dev/null 2>"$merge_err" || merge_rc=$?
  if [ "$merge_rc" -ne 0 ]; then
    # the forge's reason: its first line that is not the plain-http notice
    raw_why="$(grep -v '^forge: token sent unencrypted' "$merge_err" | grep -m1 . | tr -d '[:cntrl:]')" || raw_why=""
    why="$(printf '%s' "$raw_why" | cut -c1-300)"
    [ "$merge_rc" -ne 2 ] || became="$(_solo_land_read_back "$wsdir" "$SOLO_REPO" "$num")"
  fi
  rm -f "$merge_err"
  if [ "$merge_rc" -ne 0 ] && [ "$became" = "merged $head" ]; then
    c_warn "the merge of #$num gave no clear answer${why:+ ($why)}, so the PR was read back: it is merged at $head. Its branch may still be on $forge."
    merge_rc=0
  elif [ "$merge_rc" -ne 0 ] && { [ "$became" = unknown ] || [ "$became" = merged-nohead ]; }; then
    local seen="the PR could not be read back"
    [ "$became" = unknown ] || seen="the PR reads as merged with no head named, so it may not be what was checked"
    afk_end partial "the merge gave no clear answer and $seen"
    forge_pr_mark_changed "$wsdir" "$SOLO_REPO"
    _solo_forge forge_pr_comment "$wsdir" "$SOLO_REPO" "$num" \
      "Not known whether this landed: $forge gave no clear answer to the merge of $head by $as via cel pr land, and $seen. The merge is not tried again." >/dev/null \
      || c_warn "cel pr land: could not post the not-known comment on #$num (see above)"
    # the head is in the line for the dashboard: a PR it later reads as merged is this land's only at that head
    c_err "cel pr land: it is not known whether #$num landed at $head: the merge gave no clear answer${why:+ ($why)} and $seen. Look at the PR before you land it again; nothing here retries a merge"
    exit "$SOLO_LAND_UNSURE"
  elif [ "$merge_rc" -ne 0 ] && [[ "$became" = merged\ * ]]; then
    afk_end failed "the PR was merged at another head than the one checked"
    forge_pr_mark_changed "$wsdir" "$SOLO_REPO"
    # the follow-up to `(attempting)`, as for a refusal
    _solo_forge forge_pr_comment "$wsdir" "$SOLO_REPO" "$num" \
      "Not landed by $as via cel pr land: this PR is merged at ${became#merged }, not at $head, the head that was checked." >/dev/null \
      || c_warn "cel pr land: could not post the merged-elsewhere comment on #$num (see above)"
    c_err "cel pr land: #$num is merged, but at ${became#merged }, not at the head this land checked ($head) - look at what is on its base branch"
    exit "$SOLO_LAND_ELSEWHERE"
  fi
  if [ "$merge_rc" -ne 0 ]; then
    afk_end failed "the merge did not go through"
    # The reason goes on a public page: anything token- or path-shaped is
    # taken out first, and a comment the squash body's own hygiene scan
    # would reject is posted without the reason at all.
    local said_why="" note bad
    # Redacted whole, then cut: a cut first could split a token past the patterns.
    [ -z "$raw_why" ] || said_why="$(_solo_redact_forge_reason "$raw_why" | cut -c1-300)" || said_why=""
    note="Not landed: $forge refused the merge of $head by $as via cel pr land${said_why:+ ($said_why)}. Nothing was merged."
    if [ -n "$said_why" ] && { ! bad="$(land_body_hygiene "$note")" || [ -n "$bad" ]; }; then
      note="Not landed: $forge refused the merge of $head by $as via cel pr land. Nothing was merged."
    fi
    _solo_forge forge_pr_comment "$wsdir" "$SOLO_REPO" "$num" "$note" >/dev/null \
      || c_warn "cel pr land: could not post the not-landed comment on #$num (see above)"
    die "cel pr land: merge of #$num failed${why:+ ($why)} - check the PR page; nothing here retries a merge"
  fi
  afk_end completed "merged"
  forge_pr_mark_changed "$wsdir" "$SOLO_REPO"
  c_ok "landed $SOLO_REPO#$num on $slug (approved via $approved_via)"
  _solo_land_retire_reviewer "$wsdir" "$SOLO_REPO" "$num" \
    "$(printf '%s' "$extra" | jq -r '[.required[].slot, .advisory[].slot] | unique[]')"
}

# cel pr land's exits that are not 1, which says the PR was not landed: 3, it is not known whether it was; 4, the PR is
# merged, but not at the head this land checked.
SOLO_LAND_UNSURE=3
SOLO_LAND_ELSEWHERE=4
# WHAT BECAME OF A MERGE REQUEST THAT FAILED, as the forge says when the PR is read back: `merged <head>`, `open` (or
# `closed`), `merged-nohead` when it is merged but the forge names no head, which establishes nothing about this land, or
# `unknown` when it could not be read. A PR read as open is read again after a few seconds, because a request whose answer
# was lost may still be merging; the last read stands, and one merged at a named head ends the wait.
_solo_land_read_back() { # <wsdir> <repo> <pr>
  local pause pr said=unknown
  for pause in ${CEL_LAND_READ_BACK_PAUSES:-1 3 6}; do
    sleep "$pause"
    pr="$(_solo_forge forge_pr_view "$1" "$2" "$3" 2>/dev/null)" || { said=unknown; continue; }
    said="$(printf '%s' "$pr" | jq -r 'if .state == "merged" and (.head_sha // "") != "" then "merged \(.head_sha)" elif .state == "merged" then "merged-nohead" elif .state == "open" or .state == "closed" then .state else "unknown" end' 2>/dev/null)" || said=unknown
    case "$said" in "merged "*) break ;; "") said=unknown ;; esac
  done
  printf '%s\n' "$said"
}

# THE MERGE ENDS THE REVIEW. That PR's Rex reviewers - the plain one and each
# extra one (reviewer or QA agent) with a verdict or a policy requirement -
# are retired through the one targeted path (`cel gc retire-target`):
# the same native proof and graceful shutdown `cel gc` uses, never a blind
# close. It is not part of the land's result - the PR is merged whatever
# happens here - and a reviewer kept now (mid-turn, mail owed, proof
# unknown) is retried by every `cel gc` sweep. An unknown answer here is the
# first attempt of the count gc carries on: a reason that keeps coming back
# reaches the product agent, once. A Herdr reviewer, or none, is left to that
# sweep as before. A retirement that could not run at all - no runtime
# built, or one that is not this checkout's - says so and why: the merge
# stands, and `cel gc` retires the reviewer once it runs.
_solo_retire_target() { # <wsdir> <repo> <pr> <dry 0|1> [focus] [kind]
  "$CEL_ROOT/bin/cel" gc retire-target "$@"
}
_solo_land_retire_reviewer() { # <wsdir> <repo> <pr> [slot, one per line]
  local out rc reason pane slot who focus kind owner errf err status
  local -a slots=("")
  while IFS= read -r slot; do [ -z "$slot" ] || slots+=("$slot"); done <<<"${4:-}"
  for slot in "${slots[@]}"; do
    rc=0 focus="" kind=""
    [ -z "$slot" ] || { kind="$(review_slot_kind "$slot")"; focus="$(review_slot_focus "$slot")"; }
    who="$2#$3${slot:+ ($([ "$kind" = qa ] && printf 'qa ')$focus)}"
    errf="$(mktemp)" || errf=/dev/null
    if [ -n "$slot" ]; then
      out="$(_solo_retire_target "$1" "$2" "$3" 0 "$focus" "$kind" 2>"$errf")" || rc=$?
    else
      out="$(_solo_retire_target "$1" "$2" "$3" 0 2>"$errf")" || rc=$?
    fi
    err="$(head -n1 "$errf" 2>/dev/null)" || err=""
    status="$(printf '%s' "$out" | jq -r '.status // empty | strings' 2>/dev/null)" || status=""
    if [ -z "$status" ]; then
      [ "$errf" = /dev/null ] || rm -f "$errf"
      c_warn "reviewer retirement for $who could not run: ${err:-it gave no answer} - \`cel gc\` retires it once it can"
      continue
    fi
    [ ! -s "$errf" ] || cat "$errf" >&2
    [ "$errf" = /dev/null ] || rm -f "$errf"
    reason="$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)" || reason=""
    pane="$(printf '%s' "$out" | jq -r '.pane // empty' 2>/dev/null)" || pane=""
    case "$rc" in
      0) if [ "$(printf '%s' "$out" | jq -r '.status // ""' 2>/dev/null)" = reconciled ]; then
           c_ok "reconciled the Rex reviewer for $who${pane:+ (pane $pane)}: its runtime had already ended; its row dropped, native evidence and checkout kept"
         else c_ok "retired the Rex reviewer for $who${pane:+ (pane $pane)}; native evidence and checkout kept"; fi ;;
      4) : ;;
      3) c_warn "kept the reviewer for $who: ${reason:-protected} - \`cel gc\` retires it once it settles" ;;
      *) owner="$(ws_repo_pr_owner "$1" "$2" 2>/dev/null || printf root)"
         c_warn "reviewer retirement for $who is incomplete: ${reason:-unknown} - \`cel gc\` retries it every tick and tells $owner if it keeps failing" ;;
    esac
  done
  return 0
}


# <ref>... answered together, in a fixed number of processes whatever the number
# of refs (for a repo with no extra reviewers declared; see below). Each distinct
# key (a repo, or none for a bare number) is resolved once; each repo's review
# policy is read once and each workspace's verdict file once; a repo with several
# refs has its open PRs read in ONE forge query (forge_prefetch_open; when that
# fails, each ref of the repo is `unknown` with `unread: true`, and none is read
# on its own), and the
# views and reviews that read holds are taken from its file in jq. A PR the read
# does not hold (a closed one, one past the read's limit, every PR of a forge
# with no such read) is read on its own, eight at a time (CEL_APPROVALS_JOBS); a
# PR's file list is read the same way when the repo's policy declares extra
# reviewers, because only the per-PR list keeps the old names of renamed files.
# The rule (_SOLO_JQ) then decides every ref in ONE jq program. A ref that fails
# is `unknown` or `n/a` on its own line, never a drop of the rest: each step
# decides each ref under its own `try`, so data that breaks one ref's step makes
# that ref unknown, and the answer is completed from the refs at the end, so a
# step that fails whole leaves every ref unknown, never missing. The work files
# are NDJSON, one value a line, in $tmp; each step is one jq over all the refs.
cmd_solo_approvals() { # <ref>... [--workspace W] [--json]
  local usage="usage: cel pr approvals <repo>#<pr>... [--workspace NAME] [--json]"
  local workspace="" json=0 ref all key n r w g gk kk c i rp wd f ent err s kind focus f_
  local -a refs=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ $# -ge 2 ] || die "$usage"; workspace="$2"; shift 2 ;;
      --json) json=1; shift ;;
      -*) die "$usage" ;;
      *) refs+=("$1"); shift ;;
    esac
  done
  [ "${#refs[@]}" -gt 0 ] || die "$usage"
  # THE WORKSPACE IS NAMED ONCE, HERE: its refusal is the command's own, on stderr with status 1. Each
  # ref below is resolved with its refusal dropped, so without this an unknown workspace would read as
  # every PR being n/a - an answer that is no answer.
  _solo_workspace_check "$workspace"
  local jobs="${CEL_APPROVALS_JOBS:-8}" tmp
  [[ "$jobs" =~ ^[1-9][0-9]*$ ]] || jobs=8
  tmp="$(mktemp -d)" || die "cel pr approvals: no temporary folder"
  # Stopped part way (the dashboard's limit, a TERM): the reads stop with it
  # (one already started runs to its end, into a folder then gone), and the
  # folder goes.
  trap 'kill $(jobs -pr) 2>/dev/null; rm -rf -- "$tmp"; exit 143' TERM
  trap 'kill $(jobs -pr) 2>/dev/null; rm -rf -- "$tmp"; exit 130' INT
  mkdir -p "$tmp/fv" "$tmp/fr" "$tmp/ff"
  for f_ in pfs ents ws fv fr ff slotinfo; do : > "$tmp/$f_.ndjson"; done
  # 1. Each distinct key resolved once: kmap maps a key to its group g (one repo
  # of one workspace) and its workspace w. A ref whose key does not resolve, or
  # whose number is not one, is n/a.
  local -A kseen=() gi=() wi=()
  local -a gw=() gr=() ww=()
  local kmap='{}'
  for ref in "${refs[@]}"; do
    case "$ref" in *#*) key="${ref%%#*}" ;; *) key="" ;; esac
    kk="k:$key"
    [ -z "${kseen[$kk]+x}" ] || continue
    kseen[$kk]=1
    r="$(_solo_resolve "${key:+$key#}1" "$workspace" 2>/dev/null && printf '%s\t%s' "$SOLO_WSDIR" "$SOLO_REPO")" || r=""
    [ -n "$r" ] || continue
    wd="${r%%$'\t'*}"; rp="${r#*$'\t'}"
    gk="$wd"$'\t'"$rp"
    if [ -z "${gi[$gk]+x}" ]; then gi[$gk]=${#gw[@]}; gw+=("$wd"); gr+=("$rp"); fi
    if [ -z "${wi[$wd]+x}" ]; then wi[$wd]=${#ww[@]}; ww+=("$wd"); fi
    kmap="$(jq -nc --argjson m "$kmap" --arg k "$key" --arg wd "$wd" --arg rp "$rp" \
      --argjson g "${gi[$gk]}" --argjson w "${wi[$wd]}" '$m + {($k): {g: $g, w: $w, wsdir: $wd, repo: $rp}}')"
  done
  jq -nc --args --argjson km "$kmap" '$ARGS.positional | to_entries[] | (.key + 1) as $i | .value as $ref
    | ($ref | index("#")) as $p
    | (if $p == null then "" else $ref[0:$p] end) as $key
    | (if $p == null then $ref else $ref[($p + 1):] end) as $n
    | ($km[$key]) as $m
    | {i: $i, ref: $ref, n: $n, ok: (($m != null) and ($n | test("^[0-9]+$"))), g: $m.g, w: $m.w,
       wsdir: $m.wsdir, repo: $m.repo, rref: (if $m != null then "\($m.repo)#\($n)" else null end)}' \
    "${refs[@]}" > "$tmp/refs.ndjson"
  # 2. The open PRs of each repo with several refs, read once, the repos at once.
  while read -r c g; do
    [ "$c" -ge 2 ] || continue
    ( rc=0; _solo_forge forge_prefetch_open "${gw[g]}" "${gr[g]}" "$tmp/pf$g" || rc=$?
      [ "$rc" != 3 ] || jq -nc --argjson g "$g" --rawfile why "$tmp/pf$g.why" '{g: $g, why: $why}' > "$tmp/unread$g" ) &
  done < <(jq -r 'select(.ok) | .g' "$tmp/refs.ndjson" | sort -n | uniq -c)
  # 3. Each repo's review policy once, and each workspace's verdict file once (a
  # file that does not parse is named, and no verdict is read from it).
  for ((g = 0; g < ${#gw[@]}; g++)); do
    if ent="$(review_extra_entries "${gw[g]}" "${gr[g]}" 2>"$tmp/ent.err")"; then
      printf '%s' "${ent:-[]}" | jq -c --argjson g "$g" '{g: $g, ok: true, entries: .}' >> "$tmp/ents.ndjson"
    else
      jq -nc --argjson g "$g" --arg e "$(cat "$tmp/ent.err")" '{g: $g, ok: false, err: $e}' >> "$tmp/ents.ndjson"
    fi
  done
  for ((w = 0; w < ${#ww[@]}; w++)); do
    f="$(_solo_reviews "${ww[w]}")"
    if [ ! -s "$f" ]; then
      jq -nc --argjson w "$w" '{w: $w, ok: true, v: {}}' >> "$tmp/ws.ndjson"
    elif jq -e 'type == "object"' "$f" >/dev/null 2>&1; then
      jq -c --argjson w "$w" '{w: $w, ok: true, v: .}' "$f" >> "$tmp/ws.ndjson"
    else
      jq -nc --argjson w "$w" --arg e "$f does not parse - no verdict on record can be read" '{w: $w, ok: false, v: {}, err: $e}' >> "$tmp/ws.ndjson"
    fi
  done
  wait
  for ((g = 0; g < ${#gw[@]}; g++)); do
    f="$tmp/pf$g/${gr[g]//\//_}.json"
    [ -s "$f" ] && jq -c --argjson g "$g" '{g: $g, prs: .}' "$f" >> "$tmp/pfs.ndjson"
  done
  : > "$tmp/unread.ndjson"
  cat "$tmp"/unread[0-9]* >> "$tmp/unread.ndjson" 2>/dev/null || true
  # 4. The views the open-PR read does not hold, read one by one; never those of
  # a repo whose read failed.
  jq -r --slurpfile pfs "$tmp/pfs.ndjson" --slurpfile unread "$tmp/unread.ndjson" '
    def pfget($g; $n): ([$pfs[] | select(.g == $g) | .prs[$n] // empty] | first) // null;
    select(.ok) | select(.g as $g | any($unread[]; .g == $g) | not) | select((pfget(.g; .n) | .view) == null) | "\(.i)\t\(.wsdir)\t\(.repo)\t\(.n)"' \
    "$tmp/refs.ndjson" > "$tmp/fetchv.tsv"
  while IFS=$'\t' read -r i wd rp n; do
    while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do wait -n || true; done
    ( out="$(_solo_forge forge_pr_view "$wd" "$rp" "$n" 2>/dev/null)" && [ -n "$out" ] \
        && printf '%s' "$out" | jq -c --argjson i "$i" '{i: $i, ok: true, d: .}' > "$tmp/fv/$i.json" ) &
  done < "$tmp/fetchv.tsv"
  wait
  cat "$tmp"/fv/*.json > "$tmp/fv.ndjson" 2>/dev/null || true
  # 5. Heads, and what each ref still needs read: its reviews where neither the
  # open-PR read nor its verdict already answers them, its files where the
  # policy declares extra reviewers. Every ref is one object: stage na or unknown
  # (said, with its reason), or check (its head, and the reads it needs).
  jq -c -n --slurpfile refs "$tmp/refs.ndjson" --slurpfile pfs "$tmp/pfs.ndjson" --slurpfile fv "$tmp/fv.ndjson" \
    --slurpfile ws "$tmp/ws.ndjson" --slurpfile ents "$tmp/ents.ndjson" --slurpfile unread "$tmp/unread.ndjson" '
    def pfget($g; $n): ([$pfs[] | select(.g == $g) | .prs[$n] // empty] | first) // null;
    def fvrec($i): ([$fv[] | select(.i == $i and .ok == true) | .d] | first) // null;
    def vrec($w): ([$ws[] | select(.w == $w)] | first) // {ok: false, err: "no verdict file was read", v: {}};
    def ent($g): ([$ents[] | select(.g == $g)] | first) // {ok: false, err: "the review policy was not read"};
    [ $refs[] | . as $r
      | try (if $r.ok != true then {i: $r.i, ref: $r.ref, stage: "na", reason: "not a pull request of a solo product in this workspace"}
        elif any($unread[]; .g == $r.g) then {i: $r.i, ref: $r.ref, stage: "unknown", rref: $r.rref, head: null, unread: true,
          reason: "the one read of the open pull requests of \($r.repo) failed - \($r.rref) was not read: \(first($unread[] | select(.g == $r.g) | .why))"}
        else
          (pfget($r.g; $r.n)) as $pf
          | (if $pf != null and $pf.view != null then $pf.view else fvrec($r.i) end) as $view
          | if $view == null then {i: $r.i, ref: $r.ref, stage: "unknown", rref: $r.rref, head: null, reason: "cannot read \($r.rref) from its forge"}
            else ($view.head_sha // "") as $h
              | if $h == "" then {i: $r.i, ref: $r.ref, stage: "unknown", rref: $r.rref, head: null, reason: "\($r.rref) reports no head commit"}
                else
                  (vrec($r.w)) as $vr
                  | (if $vr.ok == true then ($vr.v[$r.rref] // null) else null end) as $v
                  | (($v | type) == "object" and $v.verdict == "approved" and $v.head == $h) as $appr
                  | (if $pf != null and $pf.reviews != null then "pf" elif $appr then "none" else "fetch" end) as $rv
                  | (ent($r.g)) as $e
                  | {i: $r.i, ref: $r.ref, stage: "check", rref: $r.rref, g: $r.g, w: $r.w, repo: $r.repo, n: $r.n,
                     wsdir: $r.wsdir, head: $h, rv: $rv,
                     need_files: (($e.ok == true) and ((($e.entries // []) | length) > 0))}
                end
            end
        end)
        catch {i: $r.i, ref: $r.ref, stage: "unknown", rref: ($r.rref // $r.ref), head: null,
               reason: "cannot decide \($r.rref // $r.ref): \(.)"} ] | .[]' > "$tmp/p2.ndjson"
  jq -r 'select(.stage == "check" and .rv == "fetch") | "\(.i)\t\(.wsdir)\t\(.repo)\t\(.n)"' "$tmp/p2.ndjson" > "$tmp/fetchr.tsv"
  jq -r 'select(.stage == "check" and .need_files) | "\(.i)\t\(.wsdir)\t\(.repo)\t\(.n)"' "$tmp/p2.ndjson" > "$tmp/fetchf.tsv"
  # 6. The reviews the open-PR read does not hold, and the files of each PR whose
  # repo declares extra reviewers, one by one. A file list that cannot be read
  # says why, as solo_extra_approvals did: the forge's own words first.
  while IFS=$'\t' read -r i wd rp n; do
    while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do wait -n || true; done
    ( out="$(_solo_forge forge_pr_reviews "$wd" "$rp" "$n" 2>/dev/null)" && [ -n "$out" ] \
        && printf '%s' "$out" | jq -c --argjson i "$i" '{i: $i, ok: true, d: .}' > "$tmp/fr/$i.json" ) &
  done < "$tmp/fetchr.tsv"
  while IFS=$'\t' read -r i wd rp n; do
    while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do wait -n || true; done
    ( if out="$(_solo_forge forge_pr_files "$wd" "$rp" "$n" 2>"$tmp/ff/$i.err")" && [ -n "$out" ]; then
        printf '%s' "$out" | jq -c --argjson i "$i" '{i: $i, ok: true, d: .}' > "$tmp/ff/$i.json"
      else
        err="$({ cat "$tmp/ff/$i.err"; printf 'cannot read the files %s#%s touches from its forge - which extra reviewers it needs is unknown' "$rp" "$n"; })"
        jq -nc --argjson i "$i" --arg e "$err" '{i: $i, ok: false, err: $e}' > "$tmp/ff/$i.json"
      fi ) &
  done < "$tmp/fetchf.tsv"
  wait
  cat "$tmp"/fr/*.json > "$tmp/fr.ndjson" 2>/dev/null || true
  cat "$tmp"/ff/*.json > "$tmp/ff.ndjson" 2>/dev/null || true
  # 7. Which extra reviewers each PR needs (review_match, the policy's own rule),
  # and its slots (the ones required, and any a verdict is on record for), or
  # the reason it cannot be decided.
  jq -c -n --slurpfile p2 "$tmp/p2.ndjson" --slurpfile ents "$tmp/ents.ndjson" --slurpfile ws "$tmp/ws.ndjson" \
    --slurpfile ff "$tmp/ff.ndjson" "$_REVIEW_JQ_GLOB$_REVIEW_JQ_MATCH"'
    def ent($g): ([$ents[] | select(.g == $g)] | first) // {ok: false, err: "the review policy was not read"};
    def vrec($w): ([$ws[] | select(.w == $w)] | first) // {ok: false, err: "no verdict file was read", v: {}};
    def ffrec($i): ([$ff[] | select(.i == $i)] | first) // null;
    [ $p2[] | . as $p
      | try (if $p.stage != "check" then $p
        else (ent($p.g)) as $e
          | (if $e.ok != true then {ok: false, err: $e.err}
             elif (($e.entries | length) == 0) then {ok: true, req: []}
             else (ffrec($p.i)) as $f
               | if $f == null then {ok: false, err: "cannot read the files \($p.rref) touches from its forge - which extra reviewers it needs is unknown"}
                 elif $f.ok != true then {ok: false, err: $f.err}
                 else {ok: true, req: review_match($e.entries; $f.d.files)} end
             end) as $m
          | if $m.ok != true then {i: $p.i, ref: $p.ref, stage: "unknown", rref: $p.rref, head: $p.head, reason: $m.err}
            else (vrec($p.w)) as $vr
              | if $vr.ok != true then {i: $p.i, ref: $p.ref, stage: "unknown", rref: $p.rref, head: $p.head, reason: $vr.err}
                else {i: $p.i, ref: $p.ref, stage: "ok", rref: $p.rref, repo: $p.repo, n: $p.n, g: $p.g, w: $p.w, head: $p.head,
                      req: $m.req,
                      slots: ([$m.req[].slot] + [$vr.v | keys[] | select(startswith("\($p.rref)/")) | ltrimstr("\($p.rref)/")] | unique)}
                end
            end
        end)
        catch {i: $p.i, ref: $p.ref, stage: "unknown", rref: ($p.rref // $p.ref), head: $p.head,
               reason: "cannot decide which reviewers \($p.rref // $p.ref) needs: \(.)"} ] | .[]' > "$tmp/p3.ndjson"
  # 8. Each slot's kind, focus, alias and clash: the naming rule's own answers
  # (review_alias, review_alias_free), never re-derived here.
  jq -r 'select(.stage == "ok") | . as $p | .slots[] | "\($p.i)\t\(.)\t\($p.repo)\t\($p.n)"' "$tmp/p3.ndjson" > "$tmp/slots.tsv"
  while IFS=$'\t' read -r i s rp n; do
    kind="$(review_slot_kind "$s")"; focus="$(review_slot_focus "$s")"
    c="$(review_alias_free "$rp" "$n" "$focus" "$kind")" || true
    jq -nc --argjson i "$i" --arg s "$s" --arg k "$kind" --arg f "$focus" \
      --arg a "$(review_alias "$rp" "$n" "$focus" "$kind")" --arg c "$c" \
      '{i: $i, slot: $s, info: ({kind: $k, focus: $f, alias: $a} + (if $c != "" then {unstartable: $c} else {} end))}' >> "$tmp/slotinfo.ndjson"
  done < "$tmp/slots.tsv"
  # 9. Each ok ref's plain reviewer alias, the naming rule's answer for all of them at once.
  jq -r 'select(.ok) | "\(.i)\t\(.repo)\t\(.n)"' "$tmp/refs.ndjson" > "$tmp/alias.tsv"
  printf '%s' "$(while IFS=$'\t' read -r i rp n; do printf '%s\t' "$i"; review_alias "$rp" "$n"; printf '\n'; done < "$tmp/alias.tsv")" \
    | jq -Rc 'select(length > 0) | split("\t") | {i: (.[0] | tonumber), alias: .[1]}' > "$tmp/aliases.ndjson"
  # 10. THE RULE, for every ref in one jq program: the plain word, the extras and
  # the reviewers (_SOLO_JQ, the definitions solo_plain_approval and
  # solo_extra_approvals run too).
  all="$(jq -c -n --slurpfile p3 "$tmp/p3.ndjson" --slurpfile pfs "$tmp/pfs.ndjson" --slurpfile fr "$tmp/fr.ndjson" \
    --slurpfile ws "$tmp/ws.ndjson" --slurpfile si "$tmp/slotinfo.ndjson" --slurpfile al "$tmp/aliases.ndjson" "$_SOLO_JQ"'
    def pfget($g; $n): ([$pfs[] | select(.g == $g) | .prs[$n] // empty] | first) // null;
    def frec($i): ([$fr[] | select(.i == $i and .ok == true) | .d] | first) // null;
    def vrec($w): ([$ws[] | select(.w == $w)] | first) // {ok: false, v: {}};
    def slotmap($i): [$si[] | select(.i == $i) | {key: .slot, value: .info}] | from_entries;
    def aliasof($i): ([$al[] | select(.i == $i) | .alias] | first) // "";
    def unk($ref; $why; $h; $st): {ref: $ref, head: (if $h == null or $h == "" then null else $h end), state: $st, reason: $why, reviewers: []};
    [ $p3[] | . as $p
      | {i: $p.i} + (try (if $p.stage == "na" then {ref: $p.ref, head: null, state: "n/a", reason: $p.reason, reviewers: []}
        elif $p.stage == "unknown" then unk($p.rref; $p.reason; $p.head; "unknown") + (if $p.unread == true then {unread: true} else {} end)
        else ($p.head) as $h
          | ($p.rref) as $ref
          | (pfget($p.g; $p.n)) as $pf
          | (if $pf != null and $pf.reviews != null then ($pf.reviews.decision // "")
             else ((frec($p.i) | .decision) // "") end) as $rd
          | (vrec($p.w).v) as $vobj
          | (solo_plain(($vobj[$ref] // null); $rd; $h)) as $plain
          | (solo_extras($p.req; $vobj; slotmap($p.i); "\($ref)/"; $h)) as $x
          | (solo_row(aliasof($p.i); $plain; $x)) as $rv
          | {ref: $ref, head: $h, reason: null, reviewers: $rv,
             state: (if any($rv[]; .state == "changes") then "changes"
                     elif $plain == "approved" and $x.ok then "approved" else "pending" end)}
        end)
        catch unk($p.rref // $p.ref; "cannot decide \($p.rref // $p.ref): \(.)"; $p.head; "unknown")) ]' 2>/dev/null)" || all=""
  # Every ref asked has its line, in the order asked: one a step lost is unknown.
  [ -n "$all" ] || all='[]'
  all="$(printf '%s' "$all" | jq -c --slurpfile refs "$tmp/refs.ndjson" '
    (reduce .[] as $x ({}; .[$x.i | tostring] = $x)) as $by
    | [ $refs[] | . as $r
        | ($by[$r.i | tostring] // {ref: ($r.rref // $r.ref), head: null, state: "unknown",
             reason: "the answer for \($r.rref // $r.ref) could not be decided", reviewers: []})
        | del(.i) ]' 2>/dev/null)" || all=""
  [ -n "$all" ] || all="$(jq -nc --args '[$ARGS.positional[] | {ref: ., head: null, state: "unknown",
    reason: "the answer for \(.) could not be read", reviewers: []}]' "${refs[@]}")"
  trap - TERM INT
  rm -rf -- "$tmp"
  if [ "$json" = 1 ]; then printf '%s\n' "$all"; return 0; fi
  printf '%s' "$all" | jq -r '.[] | "\(.ref)\(if .head then " at " + .head[0:12] else "" end): \(.state)\(if .reason then " - " + .reason else "" end)",
    (.reviewers[] | "  \(.alias)\(if .focus then " (" + (if .kind == "qa" then "qa " else "" end) + .focus + ")" else "" end)  \(.state)  \(if .required then "required: " else "advisory: " end)\(.why)")'

}

cmd_solo() {
  case "${1:-}" in
    review)    shift; cmd_solo_review "$@" ;;
    land)      shift; cmd_solo_land "$@" ;;
    approvals) shift; cmd_solo_approvals "$@" ;;
    *) die "usage: cel pr review <repo>#<pr> approved|changes|blocked --head <sha> --by <alias> [--focus F | --qa F [--evidence FILE]...] | cel pr land <repo>#<pr> | cel pr approvals <repo>#<pr>... [--json]" ;;
  esac
}
