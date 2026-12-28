# shellcheck shell=bash
# THE RISK CHECKPOINT, RECORD-ONLY (factory plan P8; docs/checkpoint.md).
#
#   cel checkpoint record <repo>#<n>   make and record the call on a PR's head
#   cel checkpoint show <repo>#<n>     the calls recorded for a PR, one per head
#   cel checkpoint list                the latest calls, every product
#   cel checkpoint labels              the owner's labels on the calls
#   cel checkpoint gate                the gate's numbers, per product
#   cel checkpoint replay              replay the labelled calls under new rules
#
# A call is land, ask or block, from the base map's hard floors, process
# signals and a score (rules r6, tools/checkpoint/checkpoint.py). In
# record-only mode a call changes nothing: `cel pr land` records one just
# before it merges and merges whatever the call says, and the record verb
# records a PR that is not landing. The records start the checkpoint's
# learning clock; the steward's labelling step (checkpoint_label_tick) adds
# what really happened and the owner's label for each call, and replays the
# labelled calls when the rules change. The gate's numbers, the resets and
# the replay are one computation, tools/checkpoint/gate.py, which the
# dashboard's Risk screen reads too.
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
# Agents read it (show, list, labels, or the file); only this file's writers -
# the land step, the record verb and the steward's labelling step - write it
# (lib/guard.sh refuses an agent's edit or shell write there).
[ -n "${_CEL_CHECKPOINT:-}" ] && return 0
_CEL_CHECKPOINT=1
# shellcheck source=lib/solo.sh
. "${BASH_SOURCE[0]%/*}/solo.sh"  # _solo_resolve, _solo_forge, the review and author rules land applies
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/triage.sh
. "${BASH_SOURCE[0]%/*}/triage.sh"  # _triage_route: the classifier's key and chat endpoint, which the explanation posts through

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

# THE QA RECORDING'S STATUS of <repo>#<pr>: one file per workspace folder, repo and PR, in host state. lib/qa-record.sh
# writes it, and the guard keeps agents from writing it (_guard_qa_state_path), so no agent can lift the ui-no-qa floor on
# its own UI PR. The visuals stay in the PR's shots folder and answer nothing.
_qa_status_file() { # <wsdir> <repo> <pr> -> the status file
  printf '%s/cel/qa-record/%s/%s-pr-%s.json' "${XDG_STATE_HOME:-$HOME/.local/state}" "$(printf '%s' "$1" | sha256sum | cut -c1-16)" "$2" "$3"
}
# "ok" or "failed" when the status names this repo and head, else nothing.
_ck_qa_recording() { # <wsdir> <repo> <pr> <head>
  jq -r --arg h "$4" --arg r "$2" 'if (.head // "") == $h and (.repo // "") == $r and (.status == "ok" or .status == "failed") then .status else empty end' \
    "$(_qa_status_file "$1" "$2" "$3")" 2>/dev/null
}

# THE FACTS THE CALL NEEDS FROM THE FORGE, by the rules `cel pr land` applies
# (lib/solo.sh): whose PR it is, its checks and approvals at this head, the
# QA word, review rounds and CI failures on the branch. A fact that cannot be
# read is null - unknown, never a guess.
#
# AND FROM THE PR'S RUN, when it has one (docs/pipelines.md "Review and QA
# in a run"; `cel pipeline verdicts`): QA's outcome there at this head - a
# `fail` is QA failing the head, the gate the qa-fail block floor reads -
# and the review's scope_drift at this head, kept as a signal (`runs`,
# `scope_drift`). A PR with no run, or whose run cannot be read, has these
# null and is judged exactly as before.
checkpoint_facts() { # <wsdir> <repo> <pr> <pr-json> -> facts JSON
  local wsdir="$1" repo="$2" num="$3" pr="$4" author head ref me kind checks approval extra qa reviews runs inrun product rec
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
  runs="null" inrun=null product="$(ws_product_of_repo "$wsdir" "$repo")"
  if [ -n "$product" ] && [ -d "$wsdir/.cel/runs/$product" ]; then
    inrun="$(cd "$wsdir" && timeout -k 2 "${CEL_CHECKPOINT_FORGE_TIMEOUT:-20}" "$CEL_ROOT/bin/cel" pipeline verdicts \
      "$product" "$repo#$num" --head "$head" --json 2>/dev/null \
      | jq -ce 'if (.runs | length) > 0 then {runs, qa: (.qa.outcome // null), scope_drift: (.review.scope_drift // null)} else null end' 2>/dev/null)" \
      || inrun=null
    [ -n "$inrun" ] || inrun=null
  fi
  [ -z "$ref" ] || runs="$(_ck_timed _solo_forge forge_run_list "$wsdir" "$repo" --branch "$ref" --limit 50 2>/dev/null \
    | jq -c '[.[] | select(.state == "failure")] | length' 2>/dev/null)" || runs="null"
  [ -n "$runs" ] || runs=null
  # The QA recording at this head (_ck_qa_recording): "ok" or "failed", else nothing. Only an ok recording at the head
  # counts as a QA result for the ui-no-qa floor.
  rec="$(_ck_qa_recording "$wsdir" "$repo" "$num" "$head")" || rec=""
  jq -nc --arg author "$author" --arg kind "$kind" --arg checks "$checks" --arg approval "$approval" \
    --arg qa "$qa" --argjson rv "${reviews:-null}" --argjson fails "$runs" --argjson afk "$(afk_active && echo true || echo false)" \
    --argjson run "$inrun" --arg rec "$rec" '
    def n: if . == "" then null else . end;
    {author: ($author | n), author_kind: ($kind | n), checks: ($checks | n), approval: ($approval | n),
     qa: (if $run.qa == "fail" then "changes" else ($qa | n) end),
     review_rounds: ($rv.rounds // null), changes_rounds: ($rv.changes // null),
     gate_failures: $fails, afk: $afk, runs: ($run.runs // null), scope_drift: ($run.scope_drift // null), recording: ($rec | n)}'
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
  local repodir="$wsdir/repos/$repo" head base pref bref fetched base_sha mb tmp max rules overlay facts out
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
  # THE CAP: the rules read the diff's text, cut at it after the bodies of the skipped files are left out (checkpoint.py). Land's
  # step has a time budget, so its cap is lower (CEL_CHECKPOINT_LAND_MAX_DIFF, 2 MiB) than the record verb's (CEL_CHECKPOINT_MAX_DIFF, 16 MiB).
  if [ "$via" = land ]; then max="${CEL_CHECKPOINT_LAND_MAX_DIFF:-2097152}"; else max="${CEL_CHECKPOINT_MAX_DIFF:-16777216}"; fi
  _ck_git "$repodir" diff --no-color --no-ext-diff -M "$mb" "$head" > "$tmp/diff" 2>/dev/null \
    || { rm -rf "$tmp"; printf '%s' "git could not diff $mb..$head"; return 1; }
  _ck_git "$repodir" diff --raw --numstat -z -M "$mb" "$head" > "$tmp/names" 2>/dev/null \
    || { rm -rf "$tmp"; printf '%s' "git could not list the files of $mb..$head"; return 1; }
  _checkpoint_base_files "$repodir" "$base_sha" > "$tmp/files"
  _ck_git "$repodir" log --since='30 days ago' -E --grep='^Revert ' --format= --name-only "$base_sha" 2>/dev/null \
    | sort -u > "$tmp/reverted" || : > "$tmp/reverted"
  # THE REPO'S RULES FROM THE BASE BRANCH: the head's copy is never read.
  rules="$(_checkpoint_base_rules "$repodir" "$base_sha")"
  # THE PRODUCT'S OVERLAY FROM THE COMMITTED workspace.yaml.
  overlay="$(checkpoint_overlay "$wsdir" "$product")"
  [ -n "$overlay" ] || overlay=null
  facts="$(checkpoint_facts "$wsdir" "$repo" "$num" "$pr")" || facts='{}'
  facts="$(jq -c --rawfile rv "$tmp/reverted" '. + {reverted_files: ($rv | split("\n") | map(select(. != "")))}' <<<"$facts")"
  out="$(jq -n --arg diff_file "$tmp/diff" --arg names_file "$tmp/names" --argjson max "$max" --rawfile files "$tmp/files" \
      --argjson rules "$rules" --argjson overlay "$overlay" --argjson facts "$facts" \
      --arg repo_dir "$repodir" --arg base_sha "$base_sha" \
      '{diff_file: $diff_file, names_file: $names_file, max: $max, base_files: ($files | split("\n") | map(select(. != ""))),
        repo_rules: $rules, overlay: $overlay, facts: $facts, repo_dir: $repo_dir, base_sha: $base_sha}' \
    | python3 "$CEL_ROOT/tools/checkpoint/checkpoint.py" evaluate)" \
    || { rm -rf "$tmp"; printf '%s' "the checkpoint's rules could not evaluate $repo#$num"; return 1; }
  rm -rf "$tmp"
  jq -c --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ws "$(ws_name "$wsdir")" --arg product "$product" \
    --arg repo "$repo" --argjson pr "$num" --arg head "$head" --arg base "$base" --arg base_sha "$base_sha" \
    --arg mb "$mb" --arg via "$via" --arg by "${CEL_INBOX_ME:-}" --arg role "${CEL_ROLE:-}" \
    --arg author "$(jq -r '.author // ""' <<<"$pr")" --arg title "$(jq -r '.title // ""' <<<"$pr")" \
    --arg branch "$(jq -r '.head_ref // ""' <<<"$pr")" \
    --arg summary "$(jq -r '(.body // "") | split("\n") | map(select(test("\\S"))) | (.[0] // "")' <<<"$pr")" \
    --argjson runs "$(jq -c '.runs // null' <<<"$facts")" '
    def n: if . == "" then null else . end;
    {kind: "call", id: "\($repo)#\($pr)@\($head)", at: $at, workspace: $ws, product: $product,
     repo: $repo, pr: $pr, head: $head, base: $base, base_sha: $base_sha, merge_base: $mb,
     author: ($author | n), title: ($title | n), summary: ($summary | n), mode: "record", via: $via, by: ($by | n),
     branch: (if ($branch | startswith("refs/")) then null else ($branch | n) end),
     role: (if $role == "" then "person" else $role end), runs: $runs}
    + .' <<<"$out"
}

# THE PREVIEW OF THE OPEN PRS OF ONE REPO (cel checkpoint preview; the dashboard's Pull requests cards). Items are
# [{number, head, base}]; the answer is {prs: {<number>: the preview | {error}}}, one entry per item. It records nothing and
# moves no branch: the forge's pull heads are listed once (ls-remote), the heads the checkout lacks and the bases are fetched
# in ONE fetch into refs/cel/checkpoint/preview/* (each ref alone only when that fetch fails), and the judging is one Python
# process over the local objects. Those refs are the preview's own: checkpoint_evaluate, which a landing runs, holds pull-<n>
# and base-<n> beside them, and must never lose one to a preview that ends meanwhile. A head the forge does not list, or
# cannot give, is an error for its PR alone. The status is 1 only when the batch itself cannot be read.
checkpoint_preview_repo() { # <wsdir> <repo> <items JSON> -> the batch's answer JSON
  local wsdir="$1" repo="$2" items="$3" repodir product overlay remote sha ref num head base b bsha bmap input out
  local -a refs=() bases=()
  local -A remote_head=() base_sha=()
  local status=0
  repodir="$wsdir/repos/$repo"
  git -C "$repodir" rev-parse --git-dir >/dev/null 2>&1 || return 1
  jq -e 'type == "array"' <<<"$items" >/dev/null || return 1
  remote="$(_ck_git "$repodir" ls-remote --refs origin 'refs/pull/*/head' 2>/dev/null)" || return 1
  while IFS=$'\t' read -r sha ref; do
    if [[ "$ref" =~ ^refs/pull/([0-9]+)/head$ ]]; then remote_head["${BASH_REMATCH[1]}"]="$sha"; fi
  done <<<"$remote"
  while IFS=$'\t' read -r num head base; do
    [[ "$num" =~ ^[0-9]+$ ]] || continue
    if [[ "$head" =~ ^[0-9a-f]{40}$ ]] && [ -n "${remote_head[$num]:-}" ] && ! _ck_git "$repodir" cat-file -e "$head^{commit}" 2>/dev/null; then
      refs+=("+refs/pull/$num/head:refs/cel/checkpoint/preview/pull-$num")
    fi
    if [[ "$base" =~ ^[A-Za-z0-9._/-]+$ ]] && [[ " ${bases[*]} " != *" $base "* ]]; then
      bases+=("$base")
      refs+=("+refs/heads/$base:refs/cel/checkpoint/preview/base-$base")
    fi
  done < <(jq -r '.[] | [(.number | tostring), (.head // ""), (.base // "")] | @tsv' <<<"$items")
  # --refmap= : only the refs named here. Without it git also moves refs/remotes/origin/<base>, which a landing reads.
  if [ "${#refs[@]}" -gt 0 ] && ! _ck_git "$repodir" fetch -q --no-tags --refmap= origin "${refs[@]}" 2>/dev/null; then
    # one head the forge cannot give must not fail the others: each ref is fetched alone, and one that still fails is left out
    for ref in "${refs[@]}"; do _ck_git "$repodir" fetch -q --no-tags --refmap= origin "$ref" 2>/dev/null || true; done
  fi
  for b in "${bases[@]}"; do
    bsha="$(_ck_git "$repodir" rev-parse -q --verify "refs/cel/checkpoint/preview/base-$b^{commit}" 2>/dev/null)" && base_sha["$b"]="$bsha"
  done
  bmap="$(for b in "${!base_sha[@]}"; do printf '%s\t%s\n' "$b" "${base_sha[$b]}"; done | jq -Rn '[inputs | split("\t")] | map({(.[0]): .[1]}) | add // {}')"
  input="$(jq -c --argjson bs "$bmap" '[.[] | {number: .number, head: (.head // ""), base_sha: ($bs[(.base // "")] // null)}]' <<<"$items")"
  product="$(ws_product_of_repo "$wsdir" "$repo")"
  overlay=null
  [ -z "$product" ] || overlay="$(checkpoint_overlay "$wsdir" "$product")"; [ -n "$overlay" ] || overlay=null
  out="$(jq -n --arg d "$repodir" --arg r "$repo" --argjson o "$overlay" --argjson items "$input" \
      '{repo_dir: $d, repo: $r, overlay: $o, items: $items}' \
    | python3 "$CEL_ROOT/tools/checkpoint/checkpoint.py" preview)" || status=1
  for ref in "${refs[@]}"; do _ck_git "$repodir" update-ref -d "${ref#*:}" 2>/dev/null || true; done
  [ "$status" -eq 0 ] || return 1
  printf '%s\n' "$out"
}

# cel checkpoint preview <repo> [--workspace NAME]: the items [{number, head, base}] on stdin; the batch's answer on stdout.
cmd_checkpoint_preview() {
  local repo="" workspace="" wsdir items
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ -n "${2:-}" ] || die "cel checkpoint preview: --workspace needs a name"; workspace="$2"; shift 2 ;;
      --json) shift ;;
      -*) die "cel checkpoint preview: unknown option $1" ;;
      *) repo="$1"; shift ;;
    esac
  done
  [ -n "$repo" ] || die "usage: cel checkpoint preview <repo> [--workspace NAME] [--json] < items"
  wsdir="$(_checkpoint_ws "$workspace")" || exit 1
  items="$(cat)"
  checkpoint_preview_repo "$wsdir" "$repo" "$items" || die "cel checkpoint preview: the batch for $repo could not be read"
}

# THE BASE BRANCH'S FILES AND REPO RULES AT <base_sha>: the rules come from the base
# only, never from the head being judged (checkpoint_evaluate and the locations read
# for an old call both read them here).
_checkpoint_base_files() { # <repodir> <base_sha> -> one path a line
  _ck_git "$1" ls-tree -r --name-only "$2" 2>/dev/null || true
}
_checkpoint_base_rules() { # <repodir> <base_sha> -> the rules JSON, or null
  local rules
  rules="$(_ck_git "$1" show "$2:.cel/checkpoint/rules.json" 2>/dev/null \
    | jq -c 'if type == "object" then . else null end' 2>/dev/null)" || rules=""
  [ -n "$rules" ] || rules=null
  printf '%s' "$rules"
}

# THE CHANGE AT A CALL'S HEAD, as git lists it, into <dir>: diff (the whole diff against the merge base the call recorded,
# never cut) and names (git's list of its files, `--raw --numstat -z -M`). Prints the reason and returns 1 when they cannot be
# read; returns 2 when the head's merge base cannot be read in time (_checkpoint_head_base: a head the checkout does not hold
# is fetched once from the forge).
_checkpoint_head_files() { # <wsdir> <call JSON> <dir> -> the reason, or nothing
  local wsdir="$1" call="$2" dir="$3" mb rc repodir head
  mb="$(_checkpoint_head_base "$wsdir" "$call")"; rc=$?
  [ "$rc" -eq 0 ] || { printf '%s' "$mb"; return "$rc"; }
  repodir="$wsdir/repos/$(jq -r .repo <<<"$call")" head="$(jq -r .head <<<"$call")"
  _ck_git "$repodir" diff --no-color --no-ext-diff -M "$mb" "$head" > "$dir/diff" 2>/dev/null \
    || { printf '%s' "git could not diff $mb..$head"; return 1; }
  _ck_git "$repodir" diff --raw --numstat -z -M "$mb" "$head" > "$dir/names" 2>/dev/null \
    || { printf '%s' "git could not list the files of $mb..$head"; return 1; }
}
# THE BASE A CALL'S DIFF IS READ FROM, AT ITS HEAD (the merge base): the head made present in the checkout, fetched once from
# the forge when the checkout does not hold it. Prints the merge base; prints the reason and returns 1 when it cannot be read,
# and 2 when a git read ran out of time.
_checkpoint_head_base() { # <wsdir> <call JSON> -> the merge base
  local wsdir="$1" call="$2" repo num head base_sha mb repodir pref frc=0
  repo="$(jq -r .repo <<<"$call")" num="$(jq -r .pr <<<"$call")" head="$(jq -r .head <<<"$call")"
  base_sha="$(jq -r '.base_sha // ""' <<<"$call")" repodir="$wsdir/repos/$repo"
  git -C "$repodir" rev-parse --git-dir >/dev/null 2>&1 \
    || { printf '%s' "there is no checkout of $repo to read it from"; return 1; }
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || { printf '%s' "the call names no head commit"; return 1; }
  [[ "$base_sha" =~ ^[0-9a-f]{40}$ ]] || { printf '%s' "its base was not recorded"; return 1; }
  if ! _ck_git "$repodir" cat-file -e "$head^{commit}" 2>/dev/null; then
    pref="refs/cel/checkpoint/locate-$num"
    _ck_git "$repodir" fetch -q --no-tags origin "+refs/pull/$num/head:$pref" 2>/dev/null || frc=$?
    _ck_git "$repodir" update-ref -d "$pref" 2>/dev/null
    case "$frc" in
      0) ;;
      124|137) return 2 ;;
      *) printf '%s' "could not fetch refs/pull/$num/head from $repo's origin"; return 1 ;;
    esac
    _ck_git "$repodir" cat-file -e "$head^{commit}" 2>/dev/null \
      || { printf '%s' "this head is no longer on the forge"; return 1; }
  fi
  mb="$(jq -r '.merge_base // ""' <<<"$call")"
  if ! [[ "$mb" =~ ^[0-9a-f]{40}$ ]]; then
    mb="$(_ck_git "$repodir" merge-base "$base_sha" "$head" 2>/dev/null)" || mb=""
  fi
  [ -n "$mb" ] || { printf '%s' "its diff base is not in the checkout"; return 1; }
  printf '%s' "$mb"
}
# A CALL'S DIFF AS THE RULES READ IT, written to <out> and cut at <max> bytes (checkpoint.py cut: the bodies of its skipped files
# are left out first): "true" when it was cut, "false" when not. The reason when it cannot be read (see _checkpoint_head_files).
_checkpoint_head_diff() { # <wsdir> <call JSON> <out> <max bytes> -> "true" or "false"
  local wsdir="$1" call="$2" out="$3" max="$4" tmp reason rc repo base_sha repodir product overlay rules cut
  tmp="$(mktemp -d)" || return 1
  reason="$(_checkpoint_head_files "$wsdir" "$call" "$tmp")"; rc=$?
  if [ "$rc" -ne 0 ]; then rm -rf "$tmp"; printf '%s' "$reason"; return "$rc"; fi
  repo="$(jq -r .repo <<<"$call")" base_sha="$(jq -r '.base_sha // ""' <<<"$call")" repodir="$wsdir/repos/$repo"
  rules="$(_checkpoint_base_rules "$repodir" "$base_sha")"
  product="$(ws_product_of_repo "$wsdir" "$repo")"
  overlay=null
  [ -z "$product" ] || overlay="$(checkpoint_overlay "$wsdir" "$product")"; [ -n "$overlay" ] || overlay=null
  cut="$(jq -nc --arg d "$tmp/diff" --arg n "$tmp/names" --arg o "$out" --argjson max "$max" \
      --argjson rules "$rules" --argjson overlay "$overlay" \
      '{diff_file: $d, names_file: $n, out: $o, max: $max, repo_rules: $rules, overlay: $overlay}' \
    | python3 "$CEL_ROOT/tools/checkpoint/checkpoint.py" cut)" \
    || { rm -rf "$tmp"; printf '%s' "the checkpoint's rules could not cut $repo's diff"; return 1; }
  rm -rf "$tmp"
  jq -r 'if .truncated then "true" else "false" end' <<<"$cut"
}
# THE FILES A CALL'S PR ADDS AT ITS HEAD, one path a line (the files its diff shows as added); the reason when they cannot
# be read (see _checkpoint_head_base).
_checkpoint_added_files() { # <wsdir> <call JSON> -> the paths
  local wsdir="$1" call="$2" mb rc repodir head
  mb="$(_checkpoint_head_base "$wsdir" "$call")"; rc=$?
  [ "$rc" -eq 0 ] || { printf '%s' "$mb"; return "$rc"; }
  repodir="$wsdir/repos/$(jq -r .repo <<<"$call")" head="$(jq -r .head <<<"$call")"
  _ck_git "$repodir" diff --no-color --no-renames --diff-filter=A --name-only "$mb" "$head" 2>/dev/null \
    || { printf '%s' "git could not list what $mb..$head adds"; return 1; }
}
# THE IMAGES AND VIDEO A UI PR ADDS: read once per call from its diff at the head the call was made on (explain.py added
# links each at that head), and kept as a line of kind "diffmedia". The card lists them with the description's own media
# (_checkpoint_card). Only a row that changes UI is read, and only while the step has time left. A diff git cannot list
# (its head no longer served, its base not in the checkout) is kept as an empty list with the reason, so the card is not
# blank for it and nothing reads it again; a git read that runs out of time keeps nothing and is read on a later run.
_checkpoint_diffmedia() { # <wsdir> <file> <rows JSON> [noread] -> rows JSON, each with diffmedia when read
  local wsdir="$1" file="$2" rows="$3" noread="${4:-}" row id media link paths plist rc out="" known
  known="$(_checkpoint_all "$file" | jq -sc 'map(select(.kind == "diffmedia")) | INDEX(.id)')"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id="$(jq -r .id <<<"$row")"
    media="$(jq -c --arg id "$id" '.[$id].media // empty' <<<"$known")"
    if [ -z "$media" ] && [ -z "$noread" ] && [ -z "${_CK_LATE:-}" ] && [ "$(jq -r '.facts.ui == true' <<<"$row")" = true ] \
       && [ "$(( ${_CK_DEADLINE:-0} - EPOCHSECONDS ))" -gt 0 ]; then
      link="$(_checkpoint_link_of "$wsdir" "$row")"
      if [ -n "$link" ]; then
        paths="$(CEL_CHECKPOINT_GIT_TIMEOUT="$(_ck_min "${CEL_CHECKPOINT_GIT_TIMEOUT:-120}" "$(( ${_CK_DEADLINE:-0} - EPOCHSECONDS ))")" \
          _checkpoint_added_files "$wsdir" "$row")"; rc=$?
        case "$rc" in
          0) plist="$(printf '%s\n' "$paths" | jq -Rsc 'split("\n") | map(select(. != ""))')"
             media="$(jq -nc --argjson p "$plist" --arg u "$link" --arg h "$(jq -r .head <<<"$row")" \
               '{paths: $p, pr_url: $u, head: $h}' | python3 "$CEL_ROOT/tools/checkpoint/explain.py" added)" || media=""
             if [ -n "$media" ]; then
               _checkpoint_append "$file" "$(jq -nc --argjson r "$row" --arg at "$(_ck_iso)" --argjson m "$media" \
                 '{kind: "diffmedia", id: $r.id, repo: $r.repo, pr: $r.pr, head: $r.head, at: $at, media: $m}')" \
                 || c_warn "cel checkpoint: could not keep the images of $id in $file" >&2
             fi ;;
          1) _checkpoint_append "$file" "$(jq -nc --argjson r "$row" --arg at "$(_ck_iso)" --arg why "$paths" \
               '{kind: "diffmedia", id: $r.id, repo: $r.repo, pr: $r.pr, head: $r.head, at: $at, media: [], why: $why}')" \
               || c_warn "cel checkpoint: could not keep why $id lists no images in $file" >&2
             media="[]" ;;
          2) _CK_LATE=1 ;;
        esac
      fi
    fi
    if [ -n "$media" ]; then row="$(jq -c --argjson m "$media" '. + {diffmedia: $m}' <<<"$row")"; fi
    out+="${out:+$'\n'}$row"
  done < <(jq -c '.[]' <<<"$rows")
  jq -sc . <<<"$out"
}

# WHERE A CALL'S SIGNALS TRIPPED, READ FROM ITS DIFF AT THE HEAD IT WAS CALLED ON (_checkpoint_head_files): the same change that
# evaluate reads, with the rules and evidence code of tools/checkpoint/checkpoint.py (locate). Prints {cases, ui_paths, truncated}
# and returns 0; prints the reason and returns 1; returns 2 when a git read ran out of time.
_checkpoint_locate_call() { # <wsdir> <call JSON>
  local wsdir="$1" call="$2" repo num base_sha repodir tmp reason rc product overlay cases rules out
  repo="$(jq -r .repo <<<"$call")" num="$(jq -r .pr <<<"$call")" base_sha="$(jq -r '.base_sha // ""' <<<"$call")"
  repodir="$wsdir/repos/$repo"
  tmp="$(mktemp -d)" || return 1
  reason="$(_checkpoint_head_files "$wsdir" "$call" "$tmp")"; rc=$?
  if [ "$rc" -ne 0 ]; then rm -rf "$tmp"; printf '%s' "$reason"; return "$rc"; fi
  _checkpoint_base_files "$repodir" "$base_sha" > "$tmp/files"
  rules="$(_checkpoint_base_rules "$repodir" "$base_sha")"
  product="$(ws_product_of_repo "$wsdir" "$repo")"
  overlay=null
  [ -z "$product" ] || overlay="$(checkpoint_overlay "$wsdir" "$product")"; [ -n "$overlay" ] || overlay=null
  cases="$(jq -c '[(.floors // [] | map(.case)), (.signals.t2_cases // [])] | add | unique' <<<"$call")"
  out="$(jq -n --arg diff_file "$tmp/diff" --arg names_file "$tmp/names" --argjson max "${CEL_CHECKPOINT_LAND_MAX_DIFF:-2097152}" \
      --rawfile files "$tmp/files" --argjson rules "$rules" --argjson overlay "$overlay" --argjson cases "$cases" \
      --arg repo_dir "$repodir" --arg base_sha "$base_sha" \
      '{diff_file: $diff_file, names_file: $names_file, max: $max,
        base_files: ($files | split("\n") | map(select(. != ""))),
        repo_rules: $rules, overlay: $overlay, facts: {}, repo_dir: $repo_dir, base_sha: $base_sha, cases: $cases}' \
    | python3 "$CEL_ROOT/tools/checkpoint/checkpoint.py" locate)" \
    || { rm -rf "$tmp"; printf '%s' "the checkpoint's rules could not read $repo#$num's diff"; return 1; }
  rm -rf "$tmp"
  printf '%s' "$out"
}

# THE LINK A CARD OPENS: a GitHub pull request's own address, pinned to the head the check judged (its files
# at that head); another forge's address as the forge gave it.
_checkpoint_link() { # <PR address or ""> <head> -> the link
  if [[ "$1" =~ ^https://github\.com/[^/]+/[^/]+/pull/[0-9]+$ ]]; then printf '%s/files/%s' "$1" "$2"; else printf '%s' "$1"; fi
}
# THE LINK OF A ROW'S PR: the address the forge gave its title line, else GitHub's address for the repo
# (_checkpoint_pr_url); nothing when neither is known.
_checkpoint_link_of() { # <wsdir> <row JSON> -> the link, or nothing
  local base
  base="$(jq -r '.pr_url // empty' <<<"$2")"
  [ -n "$base" ] || base="$(_checkpoint_pr_url "$1" "$(jq -r .repo <<<"$2")" "$(jq -r .pr <<<"$2")")"
  _checkpoint_link "$base" "$(jq -r .head <<<"$2")"
}
# A CARD IS FILED WITH ALL ITS PARTS: its link, its explanation and, for a PR that changes UI, the answer on its
# screenshots and video (an empty list is the answer "none"). A row without them waits for a later run.
_checkpoint_fileable() { # <wsdir> <row JSON> -> status 0 when the card has all its parts
  [ -n "$(_checkpoint_link_of "$1" "$2")" ] || return 1
  jq -e '((.explanation.explanation // "") != "") and ((.facts.ui != true) or (.media != null))' <<<"$2" >/dev/null
}

# THE EXPLANATIONS THE RECORD KEEPS: one line of kind "explanation" per call, its id the call's own (head
# included), the latest winning. Read as {call id: {explanation, touches, model, unplaced}}. Only lines of this
# release's shape count (_CK_EXPLAIN_V): an older line - cut mid-sentence, its touches uncapped - reads as no
# explanation, so its call is explained again (within _CK_EXPLAIN_PER_RUN) and its open card worked out again.
_CK_EXPLAIN_V=2
_checkpoint_explanations() { # <file> -> {call id: {explanation, touches, model, unplaced}}
  _checkpoint_all "$1" | jq -sc --argjson v "$_CK_EXPLAIN_V" '
    map(select(.kind == "explanation" and (.v // 1) == $v)) | INDEX(.id) | map_values({explanation, touches, model, unplaced})'
}

# THE EXPLANATION MODEL: one chat completion on the box's classifier route (lib/triage.sh _triage_route: its
# provider, key and chat endpoint), within <seconds>; the answer's JSON on stdout. CEL_CHECKPOINT_EXPLAIN_POST
# names a command to run instead of curl - the seam a test drives this through, so the suite never needs a key,
# a network or anybody's credit.
_checkpoint_model_post() { # <seconds> <body on stdin> -> the answer's JSON; the request's own status (28: ran out of time)
  local route api key
  if [ -n "${CEL_CHECKPOINT_EXPLAIN_POST:-}" ]; then
    [ -x "$CEL_CHECKPOINT_EXPLAIN_POST" ] || return 1
    "$CEL_CHECKPOINT_EXPLAIN_POST"
    return
  fi
  have curl || return 1
  route="$(_triage_route)" || return 1
  IFS=$'\t' read -r _ api key <<<"$route"
  _triage_bearer_post "$1" "$api" "$key"
}

# The explanation's model and data-collection setting, as the box config holds them. Their own functions so the settings
# screen reads the same answers the explanation uses.
_checkpoint_explain_model() { cel_config_get checkpoint explain_model; }
_checkpoint_explain_data_collection() { cel_config_get checkpoint explain_data_collection; }

# ONE CALL'S EXPLANATION, MADE NOW: the diff at its head (cut at _CK_EXPLAIN_MAX_DIFF), the prompt
# (explain.py prompt: tools/checkpoint/explain.txt, then the PR's text, the signals and the diff), the model's
# answer, checked with every sensitive path named (explain.py parse). Prints {explanation, touches, model} and
# returns 0. Otherwise prints the reason and returns 1 (the diff, the prompt or the answer cannot be read: the call
# is recorded with its reason and backed off), 2 (a git read ran out of time), 3 (the model refused, or the box has
# no key) or 4 (the model ran out of time: the rest of the run still tries). The request asks OpenRouter for data
# collection denied unless checkpoint.explain_data_collection says allow.
_checkpoint_explain_call() { # <wsdir> <row JSON> <seconds left> -> the explanation JSON
  local wsdir="$1" row="$2" left="$3" tmp trunc rc model dc body answer text parsed
  model="$(_checkpoint_explain_model)"
  [ -n "$model" ] || model=deepseek/deepseek-v4.1-flash
  dc="$(_checkpoint_explain_data_collection)"
  [ "$dc" = allow ] || dc=deny
  tmp="$(mktemp -d)" || return 1
  trunc="$(CEL_CHECKPOINT_GIT_TIMEOUT="$(_ck_min "${CEL_CHECKPOINT_GIT_TIMEOUT:-120}" "$left")" \
    _checkpoint_head_diff "$wsdir" "$row" "$tmp/diff" "$_CK_EXPLAIN_MAX_DIFF")"; rc=$?
  if [ "$rc" -ne 0 ]; then rm -rf "$tmp"; printf '%s' "$trunc"; return "$rc"; fi
  jq -nc --argjson row "$row" --rawfile diff "$tmp/diff" --argjson trunc "$trunc" \
    '{row: $row, diff: $diff, truncated: $trunc}' | python3 "$CEL_ROOT/tools/checkpoint/explain.py" prompt > "$tmp/prompt" \
    || { rm -rf "$tmp"; printf '%s' "its prompt could not be made"; return 1; }
  body="$(jq -nc --arg m "$model" --arg dc "$dc" --rawfile p "$tmp/prompt" \
    '{model: $m, temperature: 0, provider: {data_collection: $dc}, messages: [{role: "user", content: $p}]}')"
  answer="$(printf '%s' "$body" | _checkpoint_model_post "$(_ck_min "${CEL_CHECKPOINT_EXPLAIN_TIMEOUT:-45}" "$left")")"; rc=$?
  if [ "$rc" -ne 0 ]; then rm -rf "$tmp"; [ "$rc" -eq 28 ] && return 4; return 3; fi
  text="$(jq -r '.choices[0].message.content // empty' <<<"$answer" 2>/dev/null)"
  parsed="$(jq -nc --arg a "$text" --argjson row "$row" '{answer: $a, row: $row}' \
    | python3 "$CEL_ROOT/tools/checkpoint/explain.py" parse)" \
    || { rm -rf "$tmp"; printf '%s' "the explanation model's answer could not be read"; return 1; }
  rm -rf "$tmp"
  jq -c --arg model "$model" '. + {model: $model}' <<<"$parsed"
}

# THE RUN'S COUNTS AND FLAGS (checkpoint_label_all), in a folder the run's phases share. Each phase runs a product in a
# subshell, so a variable set there is gone when the subshell ends; a mark written to the folder is not. A mark is a
# line in the file of its name, so a count is that file's lines.
_checkpoint_run_count() { # <name> -> the marks the run has of that name
  if [ -f "$_CK_RUN/$1" ]; then wc -l < "$_CK_RUN/$1"; else echo 0; fi
}
_checkpoint_run_has() { [ -f "$_CK_RUN/$1" ]; } # <name>
_checkpoint_run_mark() { printf '%s\n' "$1" >> "$_CK_RUN/$1"; } # <name>: one more
# The step says why a call's card could not be explained: once a run; the next run says it again if it still holds.
_checkpoint_explain_failed() { # <why>
  _checkpoint_run_has warned && return 0
  _checkpoint_run_mark warned
  c_warn "cel checkpoint: $1 - the call waits, and is asked about again on a later run" >&2
}

# THE EXPLANATION BUDGET, AND A CALL THAT CANNOT BE EXPLAINED. The explanation step has its own time
# (CEL_CHECKPOINT_EXPLAIN_BUDGET seconds from the start of the labelling step, default 120): the labelling deadline
# does not limit it. A model call is never started with less than CEL_CHECKPOINT_EXPLAIN_FLOOR seconds left (default
# 20). A call whose explanation cannot be made - its diff unreadable, its answer unreadable - is recorded with its
# reason (kind explain_failed) and backed off: asked again after _CK_EXPLAIN_BACKOFF seconds, at most _CK_EXPLAIN_TRIES
# times, so such calls cannot take every slot of a run.
_CK_EXPLAIN_BACKOFF=21600
_CK_EXPLAIN_TRIES=3
_checkpoint_explain_refused() { # <file> <row JSON> <why>
  _checkpoint_append "$1" "$(jq -nc --argjson r "$2" --arg why "$3" --arg at "$(_ck_iso)" --argjson epoch "$(_ck_now)" \
    '{kind: "explain_failed", id: $r.id, repo: $r.repo, pr: $r.pr, head: $r.head, why: $why, at: $at, epoch: $epoch}')" \
    || c_warn "cel checkpoint: could not keep why $(jq -r .id <<<"$2") has no explanation in $1" >&2
}
# A CALL WHOSE TRIES ARE USED UP (_CK_EXPLAIN_TRIES explain_failed records) is not asked again: its card says what it
# changed could not be explained (labels.py), and nothing says a later run will. The failures are read once a run of
# rows: {call id: {n: failures, last: epoch of the latest}}.
_checkpoint_explain_failures() { # <file> -> {call id: {n, last}}
  _checkpoint_all "$1" | jq -sc '[.[] | select(.kind == "explain_failed")] | group_by(.id)
    | map({key: .[0].id, value: {n: length, last: (map(.epoch) | max)}}) | from_entries'
}
_checkpoint_explain_gave_up() { # <failures JSON> <call id> -> status 0 when its tries are used up for good
  jq -e --arg id "$2" --argjson tries "$_CK_EXPLAIN_TRIES" '(.[$id].n // 0) >= $tries' <<<"$1" >/dev/null
}
_checkpoint_explain_backed_off() { # <failures JSON> <call id> <epoch now> -> status 0 when the call is not to be asked yet
  jq -e --arg id "$2" --argjson now "$3" --argjson tries "$_CK_EXPLAIN_TRIES" --argjson wait "$_CK_EXPLAIN_BACKOFF" '
    .[$id] as $f | $f != null and ($f.n >= $tries or ($now - $f.last) < $wait)' <<<"$1" >/dev/null
}

# THE EXPLANATIONS OF A ROW OF CALLS: each row gets the explanation its call has in the record; a call with none
# gets one made now, within the explanation budget - at most _CK_EXPLAIN_PER_RUN a run, only while the budget lasts
# and at least the floor is left, not once the model has refused this run, and not while the call is backed off. A
# row whose explanation cannot be made comes back with explanation null, so its card is not filed. With <noexplain>
# only the record's own explanations are used.
_checkpoint_explained() { # <wsdir> <file> <rows JSON> [noexplain] -> rows JSON, each with explanation or null
  local wsdir="$1" file="$2" rows="$3" noexplain="${4:-}" cached fails row id ex out="" left rc now gave
  cached="$(_checkpoint_explanations "$file")"
  fails="$(_checkpoint_explain_failures "$file")"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id="$(jq -r .id <<<"$row")"
    ex="$(jq -c --arg id "$id" '.[$id] // empty' <<<"$cached")"
    left=$(( ${_CK_EXPLAIN_UNTIL:-0} - EPOCHSECONDS )) now="$(_ck_now)"
    if [ -z "$ex" ] && [ -z "$noexplain" ] && [ "$(_checkpoint_run_count explain)" -lt "$_CK_EXPLAIN_PER_RUN" ] \
       && ! _checkpoint_run_has down && [ "$left" -ge "${CEL_CHECKPOINT_EXPLAIN_FLOOR:-20}" ] \
       && ! _checkpoint_explain_backed_off "$fails" "$id" "$now"; then
      ex="$(_checkpoint_explain_call "$wsdir" "$row" "$left")"; rc=$?
      case "$rc" in
        0) _checkpoint_append "$file" "$(jq -c --arg at "$(_ck_iso)" --argjson r "$row" --argjson v "$_CK_EXPLAIN_V" \
             '{kind: "explanation", v: $v, id: $r.id, repo: $r.repo, pr: $r.pr, head: $r.head, at: $at} + .' <<<"$ex")" \
             || c_warn "cel checkpoint: could not keep the explanation of $id in $file" >&2 ;;
        1) _checkpoint_explain_refused "$file" "$row" "$ex"; _checkpoint_explain_failed "no explanation could be made for $id: $ex"; ex=""
           fails="$(jq -c --arg id "$id" --argjson now "$now" '.[$id] = {n: ((.[$id].n // 0) + 1), last: $now}' <<<"$fails")" ;;
        2) _CK_LATE=1; _checkpoint_explain_failed "a git read ran out of time before $id was explained"; ex="" ;;
        3) _checkpoint_run_mark down; _checkpoint_explain_failed "no explanation could be made: the explanation model did not answer (or the box has no key)"; ex="" ;;
        4) _checkpoint_explain_failed "the explanation model ran out of time on $id - the other calls are still tried"; ex="" ;;
      esac
      case "$rc" in 0|3|4) _checkpoint_run_mark explain ;; esac
    fi
    # A call whose tries are used up says so on its card: what it changed could not be explained (never a later run).
    gave=false
    if [ -z "$ex" ] && _checkpoint_explain_gave_up "$fails" "$id"; then gave=true; fi
    row="$(jq -c --argjson e "${ex:-null}" --argjson g "$gave" '. + {explanation: $e, unexplained: ($e == null and $g)}' <<<"$row")"
    out+="${out:+$'\n'}$row"
  done < <(jq -c '.[]' <<<"$rows")
  jq -sc . <<<"$out"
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
  [ -n "$product" ] || { c_err "cel checkpoint: $repo belongs to no product - no call made"; return 1; }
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
  [ -n "$product" ] || return 1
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

# ── LABELS: WHAT REALLY HAPPENED, AND THE OWNER'S WORD ON IT ────────────────
# (factory plan 3.5; docs/checkpoint.md "Labels"). Three more kinds of line
# beside the calls, every one appended and none editing a call:
#   outcome  what happened to the called head, derived from the forge and
#            git: landed as it was -> land; changes asked for after the call,
#            or a later head landed -> ask; closed, or its merge reverted
#            within 14 days -> block. A later line for the same id wins: a
#            revert after a land is a corrective outcome line.
#   card     a question about one PR: its decide id, the day, and the call it
#            asks about with the outcome it had then.
#   label    one call's label: label (land|ask|block), by, via, at, note, card,
#            and source - owner (your answer) or outcome (taken from the
#            outcome, by nobody). Later wins, so a relabel replaces the earlier.
#   answer   that a question's answer (or its drop) was read, so it is read once.
#   title    a PR's title and first line, read from the forge for a question's
#            call that was recorded without them.
#   location where a call's signals tripped, read from its diff at its head for a card's call whose
#            record kept no line for them (one a call, kept once; see _checkpoint_located).
# Unlabelled calls count for nothing. Writer: the steward's labelling step
# (checkpoint_label_tick); nothing here merges, closes or holds a PR.
_ck_labels() { python3 "$CEL_ROOT/tools/checkpoint/labels.py" "$@"; }
_ck_gate() { python3 "$CEL_ROOT/tools/checkpoint/gate.py" "$@"; }
declare -gA _CK_FETCHED=()
declare -gA _CK_PR=() _CK_REVIEWS=() _CK_REVERT=() _CK_HOT=()

_checkpoint_all() { # <file> -> every record, any kind, one compact line each; status 1 when the file cannot be read
  [ -f "$1" ] || return 0
  jq -cR 'fromjson? | select(type == "object" and (.kind | type) == "string")' "$1" 2>/dev/null
}

# Appends lines under the file's lock, all of them or none. Inside
# _checkpoint_locked on the same file the lock is already held, so the lines
# are written straight away.
_checkpoint_append() { # <file> <JSON lines>
  [ -n "$2" ] || return 0
  if [ "${_CK_LOCKED:-}" = "$1" ]; then printf '%s\n' "$2" >> "$1"; return; fi
  mkdir -p "$(dirname "$1")" || return 1
  ( exec 9>>"$1.lock" && flock -w "${_CK_APPEND_WAIT:-10}" 9 && printf '%s\n' "$2" >> "$1" )
}

# Runs <fn> holding the record's lock, so what it reads and what it then
# appends are one step no other writer gets between: two labelling steps at
# once (a slow tick and the next, or a tick and a manual run) never both
# read an answer as unread, nor both find no card for today.
_checkpoint_locked() { # <file> <fn> [args...]
  local f="$1"; shift
  mkdir -p "$(dirname "$f")" || return 1
  ( exec 9>>"$f.lock" && flock -w 60 9 || exit 1
    _CK_LOCKED="$f"
    "$@" )
}

_ck_gitdate() { date -u -d "@$1" '+%Y-%m-%d %H:%M:%S +0000'; } # <epoch>

# A REVERT OF THE MERGE WITHIN 14 DAYS, from the base branch as the
# workspace's own checkout fetches it: a commit saying "This reverts commit
# <X>" where X is the merged head or the squash commit naming "(#<n>)", or one
# whose subject is `Revert "... (#<n>)"`. {sha, at} of the first, or null;
# fails when git cannot say.
_checkpoint_revert() { # <wsdir> <repo> <pr> <base> <merged_at> <merged_head>
  local repodir="$1/repos/$2" num="$3" base="$4" head="$6" ref e cands alt line
  [ -n "$base" ] && [ -n "$5" ] || return 1
  git -C "$repodir" rev-parse --git-dir >/dev/null 2>&1 || return 1
  e="$(date -u -d "$5" +%s 2>/dev/null)" || return 1
  ref="refs/cel/checkpoint/labels/$base"
  _ck_fetch_base "$repodir" "$base" || return
  cands="$(_ck_git "$repodir" log --first-parent -F --grep="(#$num)" --format=%H \
    --since="$(_ck_gitdate $((e - 86400)))" --until="$(_ck_gitdate $((e + 86400)))" "$ref" 2>/dev/null)" || return 1
  alt="$(printf '%s\n' "$head" $cands | grep -E '^[0-9a-f]{40}$' | sort -u | paste -sd'|')"
  [ -n "$alt" ] || alt=0000000000000000000000000000000000000000
  # the title anchored whole - `Revert "<title> (#n)"`, with the revert PR's
  # own `(#m)` after it - so a revert of that revert (a re-land) is not one
  line="$(_ck_git "$repodir" log -E --grep="This reverts commit ($alt)" \
    --grep="^Revert \"[^\"]*\\(#$num\\)\"( \\(#[0-9]+\\))?\$" \
    --format='%H %cI' --since="$(_ck_gitdate "$e")" --until="$(_ck_gitdate $((e + 14 * 86400)))" "$ref" 2>/dev/null)" || return 1
  line="$(tail -n 1 <<<"$line")"
  if [ -z "$line" ]; then echo null; else jq -nc --arg s "${line%% *}" --arg a "${line#* }" '{sha: $s, at: $a}'; fi
}

# WHAT HAPPENED TO ONE CALL'S HEAD (tools/checkpoint/labels.py outcome): the
# PR's state from the forge, the reviews and the recorded verdict when it
# merged, and git for a revert. Once a merge is on record only git is asked
# again (a revert can still come), and a hot-fix is read only while the outcome
# may still be a land. A fact that cannot be read means no outcome this time
# (status 1), never a guess; a read that ran out of time is status 2, so the
# caller stops asking. An open PR's outcome is null. The calls of one PR share
# their reads within a run (_CK_PR and _CK_REVIEWS: the forge's view and reviews;
# _CK_REVERT and _CK_HOT: the git reads of its landing), so a PR's superseded
# heads ask once. The outcome goes to stdout, and the caller reads the memos in
# this shell, so it must not run this in a $( ) subshell.
checkpoint_outcome() { # <wsdir> <call JSON> [prior outcome JSON] -> outcome JSON
  local wsdir="$1" call="$2" prior="${3:-}" repo num base key rk pr='{}' reviews=null verdict=null revert=null hot=null mat="" mhead="" rc
  repo="$(jq -r .repo <<<"$call")" num="$(jq -r .pr <<<"$call")" base="$(jq -r '.base // ""' <<<"$call")"
  key="$repo#$num"
  [ -z "$prior" ] || { mat="$(jq -r '.merged_at // ""' <<<"$prior")" mhead="$(jq -r '.merged_head // ""' <<<"$prior")"; }
  if [ -z "$mat" ]; then
    prior=""
    if [ "${_CK_PR[$key]+set}" != set ]; then
      pr="$(_ck_timed _solo_forge forge_pr_view "$wsdir" "$repo" "$num" 2>/dev/null)"; rc=$?
      _CK_PR[$key]="$pr"
      [ "$rc" = 0 ] || { _ck_late "$rc"; return; }
    fi
    pr="${_CK_PR[$key]}"
    [ -n "$pr" ] || return 1
    if [ "$(jq -r '.state // ""' <<<"$pr")" = merged ]; then
      mat="$(jq -r '.merged_at // ""' <<<"$pr")" mhead="$(jq -r '.head_sha // ""' <<<"$pr")"
      [ -n "$base" ] || base="$(jq -r '.base_ref // ""' <<<"$pr")"
      if [ "${_CK_REVIEWS[$key]+set}" != set ]; then
        _CK_REVIEWS[$key]="$(_ck_timed _solo_forge forge_pr_reviews "$wsdir" "$repo" "$num" 2>/dev/null)"; rc=$?
        [ "$rc" = 0 ] || { _ck_late "$rc"; return; }
      fi
      reviews="$(jq -ce '.reviews | if type == "array" then . else error("no") end' <<<"${_CK_REVIEWS[$key]}" 2>/dev/null)" || return 1
      verdict="$(solo_review_get "$wsdir" "$repo" "$num")"
      [ -n "$verdict" ] || verdict=null
    fi
  fi
  if [ -n "$mat" ]; then
    # The base is fetched here, in this shell, once a run: the git reads below run in subshells, which inherit the mark.
    [ -n "$base" ] && _ck_fetch_base "$wsdir/repos/$repo" "$base" || return
    rk="$key $base $mat $mhead"
    if [ "${_CK_REVERT[$rk]+set}" = set ]; then revert="${_CK_REVERT[$rk]}"
    else revert="$(_checkpoint_revert "$wsdir" "$repo" "$num" "$base" "$mat" "$mhead")" || return; _CK_REVERT[$rk]="$revert"; fi
    # labels.py takes a hot-fix only for a landing it calls a land: a call whose outcome is known to be otherwise needs no read.
    if [ -z "$prior" ] || [ "$(jq -r '.outcome // ""' <<<"$prior")" = land ]; then
      if [ "${_CK_HOT[$rk]+set}" = set ]; then hot="${_CK_HOT[$rk]}"
      else hot="$(_checkpoint_hotfix "$wsdir" "$repo" "$num" "$base" "$mat" "$mhead")" || return; _CK_HOT[$rk]="$hot"; fi
    fi
  fi
  jq -n --argjson call "$call" --argjson prior "${prior:-null}" --argjson pr "$pr" --argjson reviews "$reviews" \
    --argjson verdict "$verdict" --argjson revert "$revert" --argjson hotfix "$hot" --arg now "$(_ck_iso)" \
    '{call: $call, prior: $prior, pr: $pr, reviews: $reviews, verdict: $verdict, revert: $revert, hotfix: $hotfix, now: $now}' \
    | _ck_labels outcome
}

# A FIX OF A LANDED PR (labels.py outcome's hot-fixed): the base's first commit
# within 14 days after the landing whose message names the PR (a fix word and
# its #n) and that changes a file the landing changed. Prints {sha, at, subject}
# as JSON, or null when there is none; status 1 when git cannot say. The landing
# is the base's own (#n) commit nearest the merge.
_checkpoint_hotfix() { # <wsdir> <repo> <pr> <base> <merged_at> <merged_head>
  local repodir="$1/repos/$2" num="$3" base="$4" e ref land touched rec sha at subject
  [ -n "$base" ] && [ -n "$5" ] || return 1
  git -C "$repodir" rev-parse --git-dir >/dev/null 2>&1 || return 1
  e="$(date -u -d "$5" +%s 2>/dev/null)" || return 1
  ref="refs/cel/checkpoint/labels/$base"
  _ck_fetch_base "$repodir" "$base" || return
  land="$(_ck_git "$repodir" log --first-parent -F --grep="(#$num)" --format=%H \
    --since="$(_ck_gitdate $((e - 86400)))" --until="$(_ck_gitdate $((e + 86400)))" "$ref" 2>/dev/null | head -n 1)" || return 1
  [ -n "$land" ] || { printf 'null'; return 0; }
  touched="$(_ck_git "$repodir" show --name-only --format= "$land" 2>/dev/null)" || return 1
  # Git matches the fix word and the PR's number over each whole message, so only the commits that match both are read here.
  while IFS= read -r -d $'\x1e' rec || [ -n "$rec" ]; do
    rec="${rec#$'\n'}"; rec="${rec%$'\n'}"
    [ -n "$rec" ] || continue
    sha="${rec%%$'\x1f'*}"; rec="${rec#*$'\x1f'}"
    at="${rec%%$'\x1f'*}"; rec="${rec#*$'\x1f'}"
    subject="${rec%%$'\x1f'*}"
    [ "$sha" != "$land" ] || continue
    comm -12 <(sort -u <<<"$touched") <(_ck_git "$repodir" show --name-only --format= "$sha" 2>/dev/null | sort -u) \
      | grep -q . || continue
    jq -nc --arg sha "$sha" --arg at "$at" --arg subject "$subject" '{sha: $sha, at: $at, subject: $subject}'
    return 0
  done < <(_ck_git "$repodir" log --first-parent --regexp-ignore-case --extended-regexp --all-match \
    --grep='(^|[^a-z])(fix|fixes|fixed|hotfix|hot-fix|repair|repairs|repaired)([^a-z]|$)' \
    --grep="#$num([^0-9]|\$)" --format='%x1e%H%x1f%cI%x1f%s' \
    --since="$(_ck_gitdate $((e + 1)))" --until="$(_ck_gitdate $((e + 14 * 86400)))" "$ref" 2>/dev/null)
  printf 'null'
}
# THE BASE, FETCHED ONCE A RUN: to refs/cel/checkpoint/labels/<base>, unless _CK_FETCHED says this run has it. The revert and
# hot-fix reads run in subshells, so a mark they set is lost; checkpoint_outcome fetches the base in the run's own shell first, and its
# mark is what they inherit. A fetch that fails is marked too, so the run's later reads fail at once (git cannot say)
# instead of fetching again; one that ran out of time is not (status 2, and the caller stops asking).
_ck_fetch_base() { # <repodir> <base>
  local rc=0
  case "${_CK_FETCHED["$1 $2"]:-}" in 1) return 0 ;; failed) return 1 ;; esac
  _ck_git "$1" fetch -q --no-tags origin "+refs/heads/$2:refs/cel/checkpoint/labels/$2" 2>/dev/null || rc=$?
  case "$rc" in
    0) _CK_FETCHED["$1 $2"]=1 ;;
    124|137) return 2 ;;
    *) _CK_FETCHED["$1 $2"]=failed; return 1 ;;
  esac
}
# A read's status: 2 when `timeout` ended it (124, or 137 after its KILL), else 1.
_ck_late() { case "$1" in 124|137) return 2 ;; *) return 1 ;; esac; }
_ck_min() { if [ "$1" -lt "$2" ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
# A read is started only with this many seconds left (the outcome step): a forge read takes about two seconds, so a read
# started with less is cut off, and its try is spent for nothing.
_CK_READ_MIN=3
# How long a call whose outcome is known and not final waits between its reads: CEL_CHECKPOINT_RECHECK_SECS (default 8 hours).
_ck_recheck() { local r="${CEL_CHECKPOINT_RECHECK_SECS:-28800}"; [[ "$r" =~ ^[0-9]+$ ]] || r=28800; printf '%s' "$r"; }
# How long a call with no outcome waits after a try before it is read first again: CEL_CHECKPOINT_RETRY_SECS (default 2 hours).
_ck_retry() { local r="${CEL_CHECKPOINT_RETRY_SECS:-7200}"; [[ "$r" =~ ^[0-9]+$ ]] || r=7200; printf '%s' "$r"; }

# The labelling step's clock: now, or CEL_CHECKPOINT_NOW (epoch seconds) only
# under this checkout's own suite (cel_under_suite - never CEL_TESTING alone,
# which a unit's environment could carry). _ck_iso is it as UTC ISO;
# _ck_since is 90 days before it, since when a call still counts (factory
# plan 3.6).
_ck_now() {
  if [ -n "${CEL_CHECKPOINT_NOW:-}" ] && cel_under_suite; then printf '%s' "$CEL_CHECKPOINT_NOW"; else printf '%(%s)T' -1; fi
}
_ck_iso() { date -u -d "@$(_ck_now)" +%Y-%m-%dT%H:%M:%SZ; }
_ck_since() { date -u -d "@$(( $(_ck_now) - 90 * 86400 ))" +%Y-%m-%dT%H:%M:%SZ; }

# THE OUTCOMES, UNDER A DEADLINE: every call in the window, of every product
# given, whose outcome is not yet final gets one derived, and a line when it
# differs from the last one recorded. The calls are read in three groups: first a
# call with no outcome that was not tried within CEL_CHECKPOINT_RETRY_SECS (default
# 2 hours); then a call with a known outcome whose re-check is due, once its last
# try is CEL_CHECKPOINT_RECHECK_SECS old (default 8 hours); last a call with no
# outcome that was tried within the retry window. So a call whose read keeps timing
# out is tried again once each retry window, and it never holds back a due re-check
# in two runs in a row. Within each group the least recently tried goes first (the
# folder's .labels-checked.json says when each call was last tried - call id ->
# epoch - and a call with no mark counts as tried longest ago). A call's try is on disk before its read starts, and
# each outcome is kept as it is read, so a run killed during a read keeps the try.
# A read is started only with _CK_READ_MIN seconds left: one started with less is
# cut off and spends its try for nothing. The marks are kept for every call still
# open in the window. Each forge read and git call gets no more than the time left;
# the first that runs out of time ends the loop - a forge that is down is not asked
# thirty more times.
_checkpoint_outcomes() { # <wsdir> <deadline epoch> <file>...
  local wsdir="$1" deadline="$2"; shift 2
  local seen outf item f call prior out at left now recheck retry rc=0 ok=0 checked='{}' cid
  local -a items=() all=()
  _CK_LATE=""
  _CK_PR=() _CK_REVIEWS=() _CK_REVERT=() _CK_HOT=()
  seen="$(checkpoint_dir "$wsdir")/.labels-checked.json"
  if [ -s "$seen" ]; then
    checked="$(jq -c 'if type == "object" then . else {} end' "$seen" 2>/dev/null)" || checked='{}'
  fi
  at="$(_ck_iso)"
  now="$EPOCHSECONDS"
  recheck="$(_ck_recheck)" retry="$(_ck_retry)"
  # A run killed mid-read (SIGKILL cannot be trapped) leaves its scratch file. No live run keeps one for an hour (the step's
  # budget is minutes), so a later run removes any that old.
  find "${seen%/*}" -maxdepth 1 -name '.labels-checked.json.out.*' -mmin +60 -delete 2>/dev/null || true
  outf="$(mktemp "$seen.out.XXXXXX")" || return 1
  mapfile -t all < <(for f in "$@"; do
      _checkpoint_all "$f" | jq -c --arg f "$f" --arg since "$(_ck_since)" -s '
        (map(select(.kind == "outcome")) | reduce .[] as $o ({}; .[$o.id] = $o)) as $o
        | .[] | select(.kind == "call" and .at >= $since and (($o[.id].final // false) | not))
        | {file: $f, call: ., prior: $o[.id]}'
    done | jq -sc --slurpfile ck <(printf '%s\n' "$checked") --argjson now "$now" --argjson retry "$retry" '$ck[0] as $ck
      | sort_by([(if .prior != null then 1 elif ($ck[.call.id] == null or $now - $ck[.call.id] >= $retry) then 0 else 2 end),
                 ($ck[.call.id] // 0), .call.at]) | .[]')
  # A known outcome whose re-check is not due is dropped here, in one pass, not one call at a time in the loop below. Every open
  # call's mark is kept at the end, due or not.
  if [ "${#all[@]}" -gt 0 ]; then
    mapfile -t items < <(printf '%s\n' "${all[@]}" | jq -c --slurpfile ck <(printf '%s\n' "$checked") --argjson now "$now" --argjson recheck "$recheck" '
      $ck[0] as $ck | select(.prior == null or $ck[.call.id] == null or ($now - $ck[.call.id] >= $recheck))')
  fi
  for item in "${items[@]}"; do
    f="$(jq -r .file <<<"$item")" call="$(jq -c .call <<<"$item")" prior="$(jq -c '.prior // empty' <<<"$item")"
    cid="$(jq -r .id <<<"$call")"
    left=$((deadline - EPOCHSECONDS))
    if [ "$left" -lt "$_CK_READ_MIN" ]; then
      c_warn "cel checkpoint: the labelling step's time budget ran out - the remaining outcomes are read next time"
      _CK_LATE=1
      break
    fi
    checked="$(jq -c --arg id "$cid" --argjson t "$EPOCHSECONDS" '.[$id] = $t' <<<"$checked")"
    _ck_keep_seen "$seen" "$checked" || rc=1
    ok=0
    CEL_CHECKPOINT_FORGE_TIMEOUT="$(_ck_min "${CEL_CHECKPOINT_FORGE_TIMEOUT:-20}" "$left")" \
      CEL_CHECKPOINT_GIT_TIMEOUT="$(_ck_min "${CEL_CHECKPOINT_GIT_TIMEOUT:-120}" "$left")" \
      checkpoint_outcome "$wsdir" "$call" "$prior" > "$outf" || ok=$?
    if [ "$ok" = 2 ]; then
      c_warn "cel checkpoint: a forge or git read ran out of time - no more outcomes this time"
      _CK_LATE=1
      break
    fi
    [ "$ok" = 0 ] || continue
    out="$(cat "$outf")"
    if [ "$(jq -r '.outcome // ""' <<<"$out")" != "" ] \
       && ! jq -e --argjson p "${prior:-null}" '$p != null and [.outcome, .happened, .final] == [$p.outcome, $p.happened, $p.final]' \
         <<<"$out" >/dev/null; then
      # The append's lock wait is bounded by the step's time, never past the 10 s it has alone.
      left=$((deadline - EPOCHSECONDS))
      _CK_APPEND_WAIT="$(_ck_min 10 "$(( left > 1 ? left : 1 ))")" \
        _checkpoint_append "$f" "$(jq -c --argjson c "$call" --arg at "$at" '
        {kind: "outcome", id: $c.id, repo: $c.repo, pr: $c.pr, head: $c.head, at: $at}
        + {outcome, happened, final, evidence, merged_at, merged_head}' <<<"$out")" || rc=1
    fi
  done
  rm -f -- "$outf"
  # The marks are kept for the calls still open in the window only: a final call's mark is never read again.
  if [ "${#all[@]}" -gt 0 ]; then
    checked="$(printf '%s\n' "${all[@]}" | jq -nc --slurpfile ck <(printf '%s\n' "$checked") '
      (reduce inputs.call.id as $id ({}; .[$id] = true)) as $open
      | $ck[0] | with_entries(select($open[.key]))')"
  fi
  _ck_keep_seen "$seen" "$checked" || rc=1
  return "$rc"
}
# THE MARKS OF WHEN EACH CALL WAS LAST TRIED, kept whole in the file beside the record.
_ck_keep_seen() { # <file> <marks JSON>
  local tmp
  tmp="$(mktemp "$1.XXXXXX" 2>/dev/null)" || return 1
  { printf '%s\n' "$2" > "$tmp" && mv -f -- "$tmp" "$1"; } || { rm -f -- "$tmp"; return 1; }
}

# THE OWNER'S ANSWERS: each card not yet read whose decision is resolved.
# An answer gives labels (labels.py answer): the first option ("Yes, all
# fine"; "Confirm all" on a card from before) every call the label its
# outcome stands for; typed text only the calls it names, with the
# label it clearly gives each (and, when it confirms the rest - "confirm",
# "yes ...", "... the rest fine" - every other call's). A named call with no
# clear label is `unclear` - noted, and asked again on the next card. "Skip
# this card" ("Leave them
# unlabelled", a drop or a withdrawal labels nothing. The label carries who
# answered and how (the resolution's by and via). A call whose outcome
# changed after the card was filed (it was reverted) takes no label from
# that card: its prefill is no longer what happened, and a later card asks
# it again with the corrected one.
_checkpoint_harvest() { # <wsdir> <file>
  local wsdir="$1" file="$2" ws resolutions card res lab lines="" now outs
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  ws="$(ws_name "$wsdir")"; [ -n "$ws" ] || return 1
  # The mailbox's resolutions, read once for every card. One that cannot be
  # read fails the harvest: it is not a mailbox with no answers.
  resolutions="$(cmd_inbox export --workspace "$ws" --if-exists --kind resolution)" || return 1
  [ -n "$resolutions" ] || return 0
  now="$(_ck_iso)"
  outs="$(_checkpoint_all "$file" | jq -sc 'map(select(.kind == "outcome")) | reduce .[] as $o ({}; .[$o.id] = [$o.outcome, $o.happened])')"
  while IFS= read -r card; do
    [ -n "$card" ] || continue
    res="$(printf '%s\n' "$resolutions" | jq -cR --arg id "$(jq -r .id <<<"$card")" 'fromjson? | select(.kind == "resolution" and .ref == $id)' 2>/dev/null | tail -n 1)"
    [ -n "$res" ] || continue
    if jq -e 'has("answer")' <<<"$res" >/dev/null; then
      lab="$(jq -nc --argjson c "$card" --argjson r "$res" '{answer: $r.answer, calls: $c.calls}' | _ck_labels answer)" || continue
    else
      lab='{"labels":[],"skipped":[],"unclear":[],"unknown":[]}'
    fi
    lines+="${lines:+$'\n'}$(jq -c --argjson c "$card" --argjson r "$res" --arg at "$now" --slurpfile o <(printf '%s\n' "$outs") '
      $o[0] as $o | ($c.calls | INDEX(.id)) as $calls
      | ([$c.calls[] | select(($o[.id] // [.outcome, .happened]) != [.outcome, .happened]) | .id]) as $changed
      | .labels |= map(select(.id as $i | $changed | index($i) | not))
      | ((.labels[] | $calls[.id] as $x
          | {kind: "label", id, repo: $x.repo, pr: $x.pr, head: $x.head, label: .label, by: $r.by,
             via: ($r.via // "unknown"), source: "owner", at: $at, note: $r.answer, card: $c.id}),
         {kind: "answer", card: $c.id, at: $at, by: $r.by, via: ($r.via // "unknown"),
          answer: ($r.answer // null), dropped: ($r.dropped // $r.withdrawn // null),
          labelled: (.labels | length), skipped, unclear, unknown, changed: $changed,
          note: (if (.unclear | length) > 0 or (.unknown | length) > 0 or ($changed | length) > 0 then
            ([(if (.unclear | length) > 0 then "no clear label for " + ([.unclear[] | $calls[.] | "\(.repo)#\(.pr)"] | join(", "))
                + " - left unlabelled and asked again on the next card" else empty end),
              (if ($changed | length) > 0 then "reverted since this card: " + ([$changed[] | $calls[.] | "\(.repo)#\(.pr)"] | join(", "))
                + " - not labelled from it; a later card asks it again" else empty end),
              (if (.unknown | length) > 0 then "not on this card: " + (.unknown | join(", ")) else empty end)] | join("; "))
            else null end)})' <<<"$lab")"
  done < <(_checkpoint_all "$file" | jq -sc '
    (map(select(.kind == "answer") | .card)) as $read
    | .[] | select(.kind == "card" and ([.id] | inside($read) | not))')
  _checkpoint_append "$file" "$lines"
}

# THE TITLES, FIRST LINES, LINKS AND SCREENSHOTS A CARD'S ROWS STILL LACK. A PR is read from the forge
# once and kept as a line of kind "title" (one per PR, the latest winning): its title, the first line of
# its description, its own address and the screenshots, video and attachments its description links
# (media). A line with its address and media completes a row; an older one, from before those were kept,
# fills only the title and first line it has. A row still needs a read while its title or first line is
# blank, its address is unknown, or its PR changes UI and its screenshots are not known. The reads are one
# list per repo - its PRs changed since the day before the oldest of them, 300 at most - within the step's
# deadline only, and not at all once a read ran out of time. A row the list does not give, or a list that
# cannot be read, is unread; a row no read reached is pending, and its card says which. Each row comes back
# with title, summary, pr_url, media and their states. With <noread> nothing is read: only the kept lines
# are applied.
_CK_TITLE_NEED='def need: ((.title_state // "") != "read" and (((.title // "") == "") or ((.summary // "") == "")))
  or ((.pr_url // "") == "") or (.facts.ui == true and (.media_state // "") != "read");'
_CK_TITLE_APPLY='def complete: has("url") and has("media");
  map(. as $r | ($t[0][$r.repo + "#" + ($r.pr | tostring)]) as $f
    | if $f == null then .
      else . + {title: (if (.title // "") == "" then $f.title else .title end),
                summary: (if (.summary // "") == "" then $f.summary else .summary end)}
        + (if ($f | complete) then {title_state: "read", pr_url: $f.url, media: $f.media, media_state: "read"} else {} end)
      end)'
# A TITLE RECORD FROM ONE FORGE PR OBJECT: its title, first line, address and the media its description
# links (explain.py media, the body included). One JSON line; nothing when the object is not a PR.
_checkpoint_title_rec() { # <repo> <at> <PR object JSON> -> the title record
  local media
  media="$(jq -c '[{number, body, url}]' <<<"$3" | python3 "$CEL_ROOT/tools/checkpoint/explain.py" media 2>/dev/null)" || media="{}"
  jq -c --arg r "$1" --arg at "$2" --argjson media "$media" '
    {kind: "title", v: 2, repo: $r, pr: .number, title: (.title // ""), url: (.url // null),
     summary: ((.body // "") | split("\n") | map(select(test("\\S"))) | (.[0] // "")),
     media: ($media[(.number | tostring)] // []), at: $at}' <<<"$3" 2>/dev/null
}
_checkpoint_titled() { # <wsdir> <file> <rows JSON> [noread] -> rows JSON
  local wsdir="$1" file="$2" rows="$3" noread="${4:-}" repo since prs left rc known legacy want missing one n rec p tmap
  local lines="" attempted='[]'
  # A title record names the read that wrote it. A record of v 2 is known. An older record is known
  # when it has a first line (its title and first line are trusted as they are). An older record with no
  # first line - kept as read by a release that did not read a forge's body - is not known: its PR is
  # read again, and a card whose re-read does not give a first line keeps the text it had. A known
  # record without the PR's address and media fills the title and first line only (_CK_TITLE_APPLY).
  known="$(_checkpoint_all "$file" | jq -sc 'map(select(.kind == "title" and (.v == 2 or (.summary // "") != ""))) | INDEX(.repo + "#" + (.pr | tostring))')"
  legacy="$(_checkpoint_all "$file" | jq -sc 'map(select(.kind == "title" and .v != 2)) | INDEX(.repo + "#" + (.pr | tostring))')"
  rows="$(jq -c --slurpfile t <(printf '%s\n' "$known") "$_CK_TITLE_APPLY" <<<"$rows")"
  if [ -z "$noread" ]; then
    while IFS=$'\t' read -r repo since; do
      [ -n "$repo" ] && [ -z "${_CK_LATE:-}" ] || break
      left=$(( ${_CK_DEADLINE:-0} - EPOCHSECONDS ))
      [ "$left" -gt 0 ] || break
      attempted="$(jq -c --arg r "$repo" '. + [$r]' <<<"$attempted")"
      prs="$(CEL_CHECKPOINT_FORGE_TIMEOUT="$(_ck_min "${CEL_CHECKPOINT_FORGE_TIMEOUT:-20}" "$left")" \
        _ck_timed _solo_forge forge_pr_list "$wsdir" "$repo" all --since "$(date -d "$since -1 day" +%F)" --limit 300 2>/dev/null)" \
        || { rc=$?; case "$rc" in 124|137) _CK_LATE=1 ;; esac; continue; }
      want="$(jq -c --arg r "$repo" "$_CK_TITLE_NEED"'[.[] | select(.repo == $r and need) | .pr] | unique' <<<"$rows")"
      # Every PR read is kept, an empty description too: a PR with no description is read, and said so.
      while IFS= read -r p; do
        rec="$(_checkpoint_title_rec "$repo" "$(_ck_iso)" "$p")" && [ -n "$rec" ] || continue
        lines+="${lines:+$'\n'}$rec"
      done < <(jq -c --argjson want "$want" '.[] | select((.number as $n | $want | index($n)) != null)' <<<"$prs" 2>/dev/null)
      # THE LIST HOLDS THE NEWEST PRS ONLY: a wanted PR it does not hold is read on its own view,
      # at most five a call, each only while the deadline lasts. A view that cannot be read leaves
      # the PR unread, as the list does. A view carries its description too, so its media is read
      # from it as from the list's.
      missing="$(jq -c --argjson want "$want" '[.[].number] as $have | [$want[] | select(. as $n | $have | index($n) == null)]' <<<"$prs")"
      while IFS= read -r n; do
        [ -n "$n" ] || continue
        left=$(( ${_CK_DEADLINE:-0} - EPOCHSECONDS ))
        [ "$left" -gt 0 ] && [ -z "${_CK_LATE:-}" ] || break
        one="$(CEL_CHECKPOINT_FORGE_TIMEOUT="$(_ck_min "${CEL_CHECKPOINT_FORGE_TIMEOUT:-20}" "$left")" \
          _ck_timed _solo_forge forge_pr_view "$wsdir" "$repo" "$n" 2>/dev/null)" \
          || { rc=$?; case "$rc" in 124|137) _CK_LATE=1 ;; esac; continue; }
        if rec="$(_checkpoint_title_rec "$repo" "$(_ck_iso)" "$(jq -c --argjson n "$n" '. + {number: $n}' <<<"$one" 2>/dev/null)")" \
           && [ -n "$rec" ]; then
          lines+="${lines:+$'\n'}$rec"
        fi
      done < <(jq -r '.[]' <<<"$missing" | head -n 5)
    done < <(jq -r "$_CK_TITLE_NEED"'[.[] | select(need)] | group_by(.repo)[] | [.[0].repo, (map((.at // "")[0:10]) | min)] | @tsv' <<<"$rows")
    _checkpoint_append "$file" "$lines" || lines=""
  fi
  tmap="$(jq -sc 'INDEX(.repo + "#" + (.pr | tostring))' <<<"$lines")"
  rows="$(jq -c --slurpfile t <(printf '%s\n' "$tmap") "$_CK_TITLE_APPLY" <<<"$rows")"
  rows="$(jq -c --argjson att "$attempted" '
    map(. as $r | (($att | index($r.repo)) != null) as $tried
      | if (.title_state // "") == "" and (((.title // "") == "") or ((.summary // "") == "")) and $tried
          then . + {title_state: "unread"} else . end
      | if .facts.ui == true and (.media_state // "") == "" and $tried
          then . + {media_state: "unread"} else . end)' <<<"$rows")"
  # A legacy title record (one a release before v 2 kept) still names its PR's title, and its first
  # line when it has one. A row that no read gave a title keeps the title it has, and is not marked
  # read: its first line stays unknown.
  jq -c --slurpfile g <(printf '%s\n' "$legacy") '
    $g[0] as $g | map(. as $r | ($g[$r.repo + "#" + ($r.pr | tostring)]) as $l
      | if $l == null or (.title_state // "") == "read" then . else
          . + {title: (if (.title // "") == "" then ($l.title // "") else .title end),
               summary: (if (.summary // "") == "" then ($l.summary // "") else .summary end)} end)' <<<"$rows"
}

# The card's fields as the owner's decision holds them (lib/decide.sh).
_checkpoint_dfields() { # <ws> <fields JSON>
  jq -c --arg route "$(_decide_route "$1" checkpoint owner)" '
    {title, options, recommended, context, blocks: "", asker: "checkpoint", message: .title, prs: (.prs // []), topic: "owner"}
    + (if $route != "" then {route: ($route | fromjson)} else {} end)
    + {happened, choice, if_ignored, group_key}' <<<"$2"
}

# THE SIGNAL LOCATIONS A CARD'S ROWS NEED, FROM THE DIFF AT EACH CALL'S HEAD. A row
# whose signals need nothing (labels.py call) passes unchanged; one whose location is
# kept as a line of kind "location" (one a call, so read once) has it; the rest are
# read now (_checkpoint_locate_call) and kept. Each row comes back with locations:
# {state: "read", cases, ui_paths, truncated}, {state: "unread", why}, or
# {state: "pending"} when no read reached it within the deadline. With <noread>,
# nothing is read.
_checkpoint_located() { # <wsdir> <file> <rows JSON> [noread] -> rows JSON
  local wsdir="$1" file="$2" rows="$3" noread="${4:-}" row id loc state why rc left out="" known
  known="$(_checkpoint_all "$file" | jq -sc 'map(select(.kind == "location")) | INDEX(.id)')"
  rows="$(_checkpoint_facts "$rows")"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    if [ "$(jq -r '.facts.location' <<<"$row")" != true ]; then
      out+="${out:+$'\n'}$row"
      continue
    fi
    id="$(jq -r .id <<<"$row")" why=""
    loc="$(jq -c --arg id "$id" '.[$id] // empty' <<<"$known")"
    if [ -n "$loc" ]; then
      state=read
    else
      left=$(( ${_CK_DEADLINE:-0} - EPOCHSECONDS ))
      if [ -n "$noread" ] || [ -n "${_CK_LATE:-}" ] || [ "$left" -le 0 ]; then
        state=pending
      else
        loc="$(CEL_CHECKPOINT_GIT_TIMEOUT="$(_ck_min "${CEL_CHECKPOINT_GIT_TIMEOUT:-120}" "$left")" \
          _checkpoint_locate_call "$wsdir" "$row")"; rc=$?
        case "$rc" in
          0) state=read
             _checkpoint_append "$file" "$(jq -c --argjson r "$row" --arg at "$(_ck_iso)" \
               '{kind: "location", id: $r.id, repo: $r.repo, pr: $r.pr, head: $r.head, at: $at, cases, ui_paths, truncated}' \
               <<<"$loc")" || c_warn "cel checkpoint: could not keep the locations of $id in $file" >&2 ;;
          2) state=pending; _CK_LATE=1 ;;
          *) state=unread; why="$loc"; loc="" ;;
        esac
      fi
    fi
    case "$state" in
      read)   row="$(jq -c --argjson r "$row" '$r + {locations: ({state: "read"} + {cases, ui_paths, truncated})}' <<<"$loc")" ;;
      unread) row="$(jq -nc --argjson r "$row" --arg why "$why" '$r + {locations: {state: "unread", why: $why}}')" ;;
      *)      row="$(jq -nc --argjson r "$row" '$r + {locations: {state: "pending"}}')" ;;
    esac
    out+="${out:+$'\n'}$row"
  done < <(jq -c '.[]' <<<"$rows")
  jq -sc . <<<"$out"
}

# THE DECISION'S FIELDS FOR ONE CALL'S QUESTION (labels.py ask), from its row with
# the titles and locations as far as they are known. A stored explanation's touches are worked out again from the
# row (explain.py card): the paths its signals tripped on are named as the rules now name them, and no model is asked.
_checkpoint_card() { # <wsdir> <product> <row JSON> -> the decision's fields
  local wsdir="$1" product="$2" row="$3" fields link touches
  link="$(_checkpoint_link_of "$wsdir" "$row")"
  if jq -e '.explanation != null' <<<"$row" >/dev/null; then
    touches="$(jq -c '{row: ., touches: .explanation.touches}' <<<"$row" | python3 "$CEL_ROOT/tools/checkpoint/explain.py" card)" \
      || return 1
    row="$(jq -c --argjson t "$touches" '.explanation += {touches: $t.touches, unplaced: $t.unplaced}' <<<"$row")"
  fi
  fields="$(jq -c --arg p "$product" --arg url "$link" '
    {call: (. + {t2_cases: (.signals.t2_cases // [])}), product: $p, url: $url, title: (.title // ""),
     why: .why, title_state: (.title_state // null), locations: (.locations // null),
     explanation: (.explanation // null), unexplained: (.unexplained == true), ui: (.facts.ui == true),
     media: (if .media == null and .diffmedia == null then null else (((.media // []) + (.diffmedia // [])) | reduce .[] as $m ([]; if any(.[]; .url == $m.url) then . else . + [$m] end) | .[0:12]) end)}' <<<"$row" \
    | _ck_labels ask)" || return 1
  _checkpoint_dfields "$(ws_name "$wsdir")" "$fields"
}

# THE OPEN CARDS' ROTATION, beside the record (.cards-checked.json): seq, a counter that goes up once for each pass that tried
# an open card (a read or a redraw; a run can count twice), and per card the seq of the pass that last tried it.
_checkpoint_tried_read() { # <wsdir> -> {seq, cards}
  local out
  out="$(jq -c 'select(type == "object" and (.cards | type) == "object")' "$(checkpoint_dir "$1")/.cards-checked.json" 2>/dev/null)" || out=""
  if [ -n "$out" ]; then printf '%s' "$out"; else printf '%s' '{"seq":0,"cards":{}}'; fi
}
_checkpoint_tried_write() { # <wsdir> <rotation JSON>
  local f tmp
  f="$(checkpoint_dir "$1")/.cards-checked.json"
  mkdir -p "$(dirname "$f")" || return 1
  tmp="$(mktemp "$f.XXXXXX")" || return 1
  { printf '%s\n' "$2" > "$tmp" && mv -f -- "$tmp" "$f"; } || { rm -f -- "$tmp"; return 1; }
}

# THE FACTS OF EACH ROW'S CALL (labels.py call): whether its signals' locations need
# reading, and why it is asked (or the reason its card's text already gives). One run
# does the lot. When that run fails - a call labels.py cannot read - each call is run
# alone, and a call that still fails gets no facts (no location, no reason) while the
# others go on. A row that has its facts already passes.
_checkpoint_facts() { # <rows JSON> -> rows JSON, each with facts {location, why}
  local rows="$1" n i one facts
  jq -e 'all(.[]; has("facts"))' <<<"$rows" >/dev/null && { printf '%s' "$rows"; return 0; }
  n="$(jq length <<<"$rows")"
  facts="$(jq -c . <<<"$rows" | _ck_labels call 2>/dev/null)" \
    && jq -e --argjson n "$n" 'type == "array" and length == $n' <<<"$facts" >/dev/null || {
      facts="[]"
      for ((i = 0; i < n; i++)); do
        one="$(jq -c ".[$i]" <<<"$rows" | _ck_labels call 2>/dev/null)" \
          && jq -e 'type == "object"' <<<"$one" >/dev/null || one='{"location": false, "why": null, "ui": false}'
        facts="$(jq -c --argjson o "$one" '. + [$o]' <<<"$facts")"
      done
    }
  jq -c --argjson f "$facts" 'to_entries | map(.value + {facts: $f[.key]})' <<<"$rows"
}

# ONE LINE PER ROW, IN ORDER: the fingerprint of what its card is rendered from (the row less its rotation, with the
# salt: product, workspace, routing and the hashes of the rule files that word a card), then its card id.
_checkpoint_fps() { # <salt> <rows JSON> -> "fingerprint<TAB>card id" per row
  local cid canon h
  jq -rc --arg s "$1" '.[] | .card_id + "\t" + (del(.tried, .blank) + {salt: $s} | tojson)' <<<"$2" \
    | while IFS=$'\t' read -r cid canon; do
        read -r h _ < <(printf '%s' "$canon" | sha256sum)
        printf '%s\t%s\n' "$h" "$cid"
      done
}

# THE SALT A FINGERPRINT IS KEPT UNDER: the product, the workspace, its routing and the hashes of the rule files that word a
# card. A change to any of them moves every open card's fingerprint.
_checkpoint_salt() { # <wsdir> <product> -> the salt
  local ws route lh eh
  ws="$(ws_name "$1")"
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  route="$(_decide_route "$ws" checkpoint owner)"
  read -r lh _ < <(sha256sum "$CEL_ROOT/tools/checkpoint/labels.py")
  read -r eh _ < <(cat "$CEL_ROOT/tools/checkpoint/explain.py" "$CEL_ROOT/tools/checkpoint/checkpoint.py" \
    "$CEL_ROOT/tools/release/hygiene.py" | sha256sum)
  printf '%s|%s|%s|%s|%s' "$2" "$ws" "$route" "$lh" "$eh"
}
# THE RENDERS A RUN HAS TRIED, noted in the run's folder: a card one phase rendered (or tried to) is not rendered again by
# another phase of the same run, whether that render worked or not.
_ck_render_noted() { [ -z "${_CK_RUN:-}" ] || printf '%s\n' "$1" >> "$_CK_RUN/rendered"; }
_ck_renders_tried() { # -> the card ids this run has tried to render, a JSON array
  if [ -n "${_CK_RUN:-}" ] && [ -f "$_CK_RUN/rendered" ]; then jq -Rsc 'split("\n") | map(select(. != ""))' "$_CK_RUN/rendered"
  else printf '[]'; fi
}
# THE OPEN CARDS WHOSE TEXT MAY HAVE MOVED, in the order given (least recently tried first): the rows that are not blank, whose
# fingerprint differs from the one kept for the card, and that no render of this run has tried. The fingerprint is worked out
# from the rows' file records (the enrichment a render reads: nothing from the forge, git or the model). Each comes back as
# {fingerprint, row}, the row as a render takes it.
_checkpoint_moved() { # <wsdir> <product> <file> <rows JSON> -> [{fingerprint, row}]
  local wsdir="$1" product="$2" file="$3" nb salt fps kept
  nb="$(jq -c '[.[] | select(.blank != true)]' <<<"$4")"
  [ "$(jq length <<<"$nb")" -gt 0 ] || { printf '[]'; return 0; }
  nb="$(_checkpoint_titled "$wsdir" "$file" "$nb" noread)"
  nb="$(_checkpoint_located "$wsdir" "$file" "$nb" noread)"
  nb="$(_checkpoint_diffmedia "$wsdir" "$file" "$nb" noread)"
  nb="$(_checkpoint_explained "$wsdir" "$file" "$nb" noexplain)"
  salt="$(_checkpoint_salt "$wsdir" "$product")"
  fps="$(_checkpoint_fps "$salt" "$nb" | jq -Rsc 'split("\n") | map(select(. != "") | split("\t") | {key: .[1], value: .[0]}) | from_entries')"
  kept="$(_checkpoint_tried_read "$wsdir" | jq -c '.rendered // {}')"
  jq -c --argjson f "$fps" --argjson k "$kept" --argjson done "$(_ck_renders_tried)" '
    map(. as $r | ($f[$r.card_id]) as $fp
      | select(($done | index($r.card_id)) == null and $k[$r.card_id] != $fp)
      | {fingerprint: $fp, row: $r})' <<<"$nb"
}

# ONE OPEN CARD WORKED OUT AGAIN: where its text differs, the question is updated under
# its own id (decide's update: the title it was asked under and the owner's urgency are
# kept); where it does not, nothing is written.
_checkpoint_render_card() { # <wsdir> <product> <ws> <open JSON> <row JSON>
  local cid dfields cur
  cid="$(jq -r .card_id <<<"$5")"
  dfields="$(_checkpoint_card "$1" "$2" "$5")" || return 1
  cur="$(jq -c --arg id "$cid" '.[$id] // null' <<<"$4")"
  jq -e --argjson c "$cur" '$c != null and $c.happened == .happened and $c.prs == .prs' <<<"$dfields" >/dev/null && return 0
  _decide_locked "$3" _decide_update_write "$3" checkpoint "$cid" "$dfields"
}

# THE OPEN CARDS OF A PRODUCT, ONE ROW EACH (a JSON array): the facts their calls give, the
# reason each is asked (its card line's, else its call's, else the one its text already shows),
# and blank: its PR's title, first line or signal locations are still unread. Nothing is read
# from the forge or from git here.
_checkpoint_blank_rows() { # <wsdir> <product> <file> -> rows JSON; status 1 when a read fails (the mailbox or the record)
  local wsdir="$1" product="$2" file="$3" ws dopen all open chk rows titles locs gave dm ex
  ws="$(ws_name "$wsdir")"
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  dopen="$(_DECIDE_DEFERRED=with decide_open_json "$ws")" || return 1
  open="$(jq -sc '[.[] | select(.asker == "checkpoint") | {key: .id, value: {happened, prs}}] | from_entries' <<<"$dopen")" || return 1
  all="$(_checkpoint_all "$file")" || return 1
  chk="$(_checkpoint_tried_read "$wsdir")"
  rows="$(jq -sc --argjson open "$open" --arg p "$product" --slurpfile k <(printf '%s\n' "$chk") '
    $k[0] as $k | (map(select(.kind == "call")) | INDEX(.id)) as $calls
    | [.[] | select(.kind == "card" and .product == $p and ($open[.id] != null)) | . as $card
        | ($calls[$card.calls[0].id] // null) as $c | select($c != null)
        | $c + {card_id: $card.id, card_at: $card.at, why: ($card.why // null), outcome: $card.calls[0].outcome,
                happened: $card.calls[0].happened, shown: ($open[$card.id].happened // ""), tried: ($k.cards[$card.id] // 0)}]
    | sort_by([.tried, .card_at])' <<<"$all")" || return 1
  rows="$(_checkpoint_facts "$rows")" || return 1
  # A card line with no reason (an older release's, or one whose call no longer gives one)
  # gets the reason its call gives, else the one its text already shows; a card that kept one keeps it.
  rows="$(jq -c 'map(del(.shown) | .why = (.why // .facts.why))' <<<"$rows")" || return 1
  titles="$(jq -sc 'map(select(.kind == "title" and (.v == 2 or (.summary // "") != ""))) | INDEX(.repo + "#" + (.pr | tostring))' <<<"$all")" || return 1
  locs="$(jq -sc 'map(select(.kind == "location")) | INDEX(.id)' <<<"$all")" || return 1
  ex="$(_checkpoint_explanations "$file")" || return 1
  # The calls whose tries are used up are not blank: no read will explain them any more.
  gave="$(jq -sc --argjson n "$_CK_EXPLAIN_TRIES" '
    [.[] | select(.kind == "explain_failed")] | group_by(.id) | map(select(length >= $n) | {key: .[0].id, value: true}) | from_entries' <<<"$all")" || return 1
  dm="$(jq -sc 'map(select(.kind == "diffmedia")) | INDEX(.id)' <<<"$all")" || return 1
  jq -c --slurpfile t <(printf '%s\n' "$titles") --slurpfile l <(printf '%s\n' "$locs") --slurpfile e <(printf '%s\n' "$ex") \
    --slurpfile g <(printf '%s\n' "$gave") --slurpfile d <(printf '%s\n' "$dm") '
    $t[0] as $t | $l[0] as $l | $e[0] as $e | $g[0] as $g | $d[0] as $d
    | map((.repo + "#" + (.pr | tostring)) as $pk
      | . + {blank: ((($t[$pk] == null) and (((.title // "") == "") or ((.summary // "") == "")))
                     or ((.facts.location == true) and ($l[.id] == null))
                     or (($e[.id] == null) and ($g[.id] != true))
                     or ((.facts.ui == true) and ($d[.id] == null))
                     or ((.facts.ui == true) and ((($t[$pk] // {}) | (has("url") and has("media"))) | not)))})' <<<"$rows"
}

# THE OPEN CARDS' BLANKS AND THE OPEN CARDS WORKED OUT AGAIN, IN TWO MODES (checkpoint_label_all). "plain" works out again the
# open cards whose text has moved (_checkpoint_moved: the fingerprint kept in .cards-checked.json as "rendered" no longer
# matches), within the labelling's time: an unchanged card costs no process. "blanks" is the fill-in: it fills in the open cards
# filed with a blank (a card whose PR's title, first line or signal locations could not be read says so, and nothing went back
# to it), reading for at most five a product a run (_CK_BACKFILL_CARDS, the bound on what one run spends on the forge and on git;
# each read is made only while the step's deadline lasts), the least recently tried first. Then it works out again the moved
# cards the labelling did not reach, least recently tried first, while the step's deadline lasts. A card a render of the run
# has tried is not rendered again in it, and a render is a try, as a read is, so the cards left over are first on the next run.
# A question the owner has answered is not open, so it is never touched.
_CK_BACKFILL_CARDS=5
# THE EXPLANATIONS ONE LABELLING RUN ASKS THE MODEL FOR (at most this many, each within the step's
# deadline), and the diff a prompt carries, in bytes: the rest is said cut.
_CK_EXPLAIN_PER_RUN=5
_CK_EXPLAIN_MAX_DIFF=98304
_checkpoint_backfill() { # <wsdir> <product> <file> <plain|blanks> <rows JSON, as _checkpoint_blank_rows gave them> [moved JSON]
  local mode="$4"
  local wsdir="$1" product="$2" file="$3" ws open chk rows row salt moved newchk newrend seq
  local rc=0 n=0 i cid fp readj
  local -a reads=() touched=() rrows rfps mrows
  local -A fresh=()
  ws="$(ws_name "$wsdir")"
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  open="$(_DECIDE_DEFERRED=with decide_open_json "$ws")" || return 1
  open="$(jq -sc '[.[] | select(.asker == "checkpoint") | {key: .id, value: {happened, prs}}] | from_entries' <<<"$open")" || return 1
  chk="$(_checkpoint_tried_read "$wsdir")"
  # The rows are read once, by the caller; only those whose card is still open are worked on here (under the lock).
  rows="$(jq -c --argjson open "$open" '[.[] | select($open[.card_id] != null)]' <<<"$5")"
  # The fill-in reads the blanks: at most _CK_BACKFILL_CARDS, each only while the deadline lasts. A blank card this run does not
  # read is left alone: it keeps the text its last attempt wrote (worked out again now, an attempted read would read "not read yet").
  if [ "$mode" = blanks ]; then
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      [ "$(jq -r .blank <<<"$row")" = true ] || continue
      { [ "$n" -lt "$_CK_BACKFILL_CARDS" ] && [ -z "${_CK_LATE:-}" ] && [ "$(( ${_CK_DEADLINE:-0} - EPOCHSECONDS ))" -gt 0 ]; } || continue
      reads+=("$row")
      n=$((n + 1))
    done < <(jq -c '.[]' <<<"$rows")
  fi
  readj="$(printf '%s\n' "${reads[@]}" | jq -sc .)"
  if [ "${#reads[@]}" -gt 0 ]; then
    readj="$(_checkpoint_titled "$wsdir" "$file" "$readj")"
    readj="$(_checkpoint_located "$wsdir" "$file" "$readj")"
    readj="$(_checkpoint_diffmedia "$wsdir" "$file" "$readj")"
    readj="$(_checkpoint_explained "$wsdir" "$file" "$readj")"
  fi
  salt="$(_checkpoint_salt "$wsdir" "$product")"
  # Every card read this run is worked out (the reads are bounded above).
  mapfile -t rrows < <(jq -c '.[]' <<<"$readj")
  mapfile -t rfps < <(_checkpoint_fps "$salt" "$readj")
  for i in "${!rrows[@]}"; do
    fp="${rfps[i]%%$'\t'*}" cid="${rfps[i]#*$'\t'}"
    _ck_render_noted "$cid"
    if _checkpoint_render_card "$wsdir" "$product" "$ws" "$open" "${rrows[i]}"; then fresh[$cid]=$fp; else rc=1; fi
    touched+=("$cid")
  done
  # The cards whose text has moved, each worked out again while the deadline lasts. Worked out after the reads, so they see
  # what the reads wrote; a product the fill-in took for its moved cards alone brings the set its planning worked out (the
  # reads, of blanks only, cannot change it). A card the deadline does not reach keeps its fingerprint, so it is first in
  # line on the next run.
  moved="[]"
  if [ "$(( ${_CK_DEADLINE:-0} - EPOCHSECONDS ))" -gt 0 ]; then
    if [ -n "${6:-}" ]; then moved="$(jq -c --argjson open "$open" '[.[] | select($open[.row.card_id] != null)]' <<<"$6")"
    else moved="$(_checkpoint_moved "$wsdir" "$product" "$file" "$rows")" || { rc=1; moved="[]"; }
    fi
  fi
  mapfile -t mrows < <(jq -c '.[]' <<<"$moved")
  for row in "${mrows[@]}"; do
    [ "$(( ${_CK_DEADLINE:-0} - EPOCHSECONDS ))" -gt 0 ] || break
    fp="$(jq -r .fingerprint <<<"$row")"
    cid="$(jq -r .row.card_id <<<"$row")"
    _ck_render_noted "$cid"
    if _checkpoint_render_card "$wsdir" "$product" "$ws" "$open" "$(jq -c .row <<<"$row")"; then fresh[$cid]=$fp; else rc=1; fi
    touched+=("$cid")
  done
  # The fingerprints kept: those of open cards (a card answered or withdrawn drops out), with this run's renders.
  newrend="$(for cid in "${!fresh[@]}"; do printf '%s\t%s\n' "$cid" "${fresh[$cid]}"; done \
    | jq -Rsc --argjson o "$open" --argjson old "$(jq -c '.rendered // {}' <<<"$chk")" '
        (split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[1]}) | add // {}) as $new
        | ($old | with_entries(select(.key as $k | $o | has($k)))) + $new')"
  if [ "${#touched[@]}" -gt 0 ]; then seq="$(( $(jq -r '.seq // 0' <<<"$chk") + 1 ))"; else seq="$(jq -r '.seq // 0' <<<"$chk")"; fi
  newchk="$(jq -c --argjson s "$seq" --argjson rend "$newrend" \
    --argjson ids "$(printf '%s\n' "${touched[@]}" | jq -Rsc 'split("\n") | map(select(. != ""))')" '
      (if ($ids | length) > 0 then .seq = $s | reduce $ids[] as $i (.; .cards[$i] = $s) else . end)
      | .rendered = $rend' <<<"$chk")"
  [ "$newchk" = "$chk" ] || _checkpoint_tried_write "$wsdir" "$newchk" || rc=1
  return "$rc"
}

# THE OLD DAILY CARDS ARE WITHDRAWN, ONCE: an open "Risk check review" card of
# the checkpoint, filed before this release, is withdrawn with the reason. Only an
# open one is: an answered card still labels its calls, and a withdrawn card's
# calls wait for the questions below like any other call.
_checkpoint_withdraw_legacy() { # <wsdir>
  local ws id why open rc=0
  ws="$(ws_name "$1")"
  why="The risk check no longer files one card a day. A PR that needs your answer now gets its own card, with what it did and where each signal tripped. This card is withdrawn, not answered: its calls are labelled from their outcomes or asked about on their own cards."
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  open="$(_DECIDE_DEFERRED=with decide_open_json "$ws")" || return 1
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    _decide_locked "$ws" _decide_withdraw_locked "$ws" "$id" checkpoint "$why" >/dev/null 2>&1 || rc=1
  done < <(jq -r 'select(.asker == "checkpoint" and ((.title // "") | startswith("Risk check review"))) | .id' <<<"$open")
  return "$rc"
}

# A PR's web link on GitHub; nothing for a repo that is not on GitHub.
_checkpoint_pr_url() { # <wsdir> <repo> <pr>
  local slug
  slug="$(ws_repo_github_slug "$1" "$2" 2>/dev/null)" || return 0
  [ -n "$slug" ] && printf 'https://github.com/%s/pull/%s' "$slug" "$3"
  return 0
}

# A PRODUCT'S CALLS, ONE BY ONE (labels.py plan). A call whose final outcome
# labels it gets that label from the outcome (source "outcome", by nobody). A
# call the outcome cannot answer - a land reverted or hot-fixed, a block or ask
# that landed unchanged with a sensitive signal - is asked about on its own card:
# one decision per PR, under the product's group key, filed once. A call stays on
# the card it is on until the owner answers or drops it; a card withdrawn
# unanswered does not hold its calls back.
_checkpoint_questions() { # <wsdir> <product> <file>
  local wsdir="$1" product="$2" file="$3" ws answered open input plan labs asks askrows rc=0
  # The ask path's reads (the title, first line, link and media a card needs) run on the EXPLANATION budget, not the
  # labelling deadline: a labelling step always uses up its 60 seconds on outcomes, and a card needs these parts to be filed.
  local _CK_DEADLINE="${_CK_EXPLAIN_UNTIL:-0}" _CK_LATE=""
  ws="$(ws_name "$wsdir")"
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  answered="$(cmd_inbox export --workspace "$ws" --if-exists --kind resolution)" || return 1
  answered="$(jq -cR 'fromjson? | select(.kind == "resolution" and (has("withdrawn") | not) and (has("answer") or has("dropped"))) | .ref' <<< "$answered")" || return 1
  # with no answer here every open card would look unfiled, and be filed again
  open="$(_DECIDE_DEFERRED=with decide_open_json "$ws")" || return 1
  open="$(jq -sc '[.[] | select(.asker == "checkpoint") | .id]' <<<"$open")" || return 1
  # The answered refs grow with the workspace's mailbox, so they reach jq as a file, never as one argument (128 KiB at most).
  input="$(_checkpoint_all "$file" | jq -cs --argjson open "$open" --arg since "$(_ck_since)" \
    --slurpfile answered <(printf '%s\n' "$answered") '
    (map(select(.kind == "outcome")) | reduce .[] as $o ({}; .[$o.id] = $o)) as $o
    | (map(select(.kind == "label")) | reduce .[] as $l ({}; .[$l.id] = {label: $l.label, source: ($l.source // "owner")})) as $lab
    | ([.[] | select(.kind == "answer") | (.unclear // [])[]] | unique) as $unclear
    | ([$unclear[] as $u | select(([.[] | select(.kind == "card" and ((.calls // []) | map(.id) | index($u)) != null)] | length) == 1) | $u]) as $again
    | ([.[] | select(.kind == "card") | select((.id as $i | ($open + $answered) | index($i)) != null) | .calls[].id]) as $asked
    | {calls: [.[] | select(.kind == "call" and .at >= $since) | . as $c | ($o[$c.id] // {}) as $oc
        | {id: $c.id, repo: $c.repo, pr: $c.pr, head: $c.head, at: $c.at, call: $c.call,
           floors: ($c.floors // []), t2_cases: ($c.signals.t2_cases // []),
           outcome: ($oc.outcome // null), happened: ($oc.happened // null), final: ($oc.final // false)}],
       labels: $lab, asked: ($asked - $again), again: $again}')" || return 1
  plan="$(_ck_labels plan <<<"$input")" || return 1
  labs="$(_checkpoint_all "$file" | jq -cs --argjson plan "$plan" --arg now "$(_ck_iso)" '
    (map(select(.kind == "call")) | INDEX(.id)) as $calls
    | [$plan.labels[] | . as $l | ($calls[$l.id] // null) as $c | select($c != null)
       | {kind: "label", id: $l.id, repo: $c.repo, pr: $c.pr, head: $c.head, label: $l.label,
          by: null, via: "outcome", source: "outcome", at: $now, note: $l.happened}] | .[]')"
  [ -z "$labs" ] || _checkpoint_append "$file" "$labs" || rc=1
  asks="$(jq -c '.asks' <<<"$plan")"
  [ "$(jq length <<<"$asks")" -gt 0 ] || return "$rc"
  askrows="$(_checkpoint_all "$file" | jq -cs --argjson asks "$asks" '
    (map(select(.kind == "outcome")) | reduce .[] as $o ({}; .[$o.id] = $o)) as $o
    | (map(select(.kind == "call")) | INDEX(.id)) as $calls
    | [$asks[] | . as $a | $calls[$a.id] + {why: $a.why, outcome: ($o[$a.id].outcome // null),
        happened: ($o[$a.id].happened // null)}]')"
  askrows="$(_checkpoint_facts "$askrows")"
  askrows="$(_checkpoint_titled "$wsdir" "$file" "$askrows")"
  askrows="$(_checkpoint_located "$wsdir" "$file" "$askrows")"
  askrows="$(_checkpoint_diffmedia "$wsdir" "$file" "$askrows")"
  askrows="$(_checkpoint_explained "$wsdir" "$file" "$askrows")"
  _checkpoint_keep_rows "$wsdir" "$product" "$file" "$askrows" || rc=1
  return "$rc"
}

# THE ASKS' ROWS, KEPT FOR THE RUN: a product's read and explained rows wait in the run's folder (cards.jsonl), and their
# cards are filed by _checkpoint_file_cards after every workspace's asks. Filing makes no read and no model call, but it
# takes time (the card's text, a decision write), and that time must not come out of the next product's explanation budget.
# Each kept line carries how many cards each of its calls was on when its asks were worked out (under the record's lock), so
# the filing can tell a card another labelling step filed for the same call in between.
_checkpoint_keep_rows() { # <wsdir> <product> <file> <rows JSON>
  local seen
  [ "$(jq length <<<"$4")" -gt 0 ] || return 0
  seen="$(_ck_card_counts "$3" "$4")" || return 1
  jq -c --arg w "$1" --arg p "$2" --arg f "$3" --argjson seen "$seen" \
    '{wsdir: $w, product: $p, file: $f, seen: $seen, rows: .}' <<<"$4" >> "$_CK_RUN/cards.jsonl"
}
# The counts cover only the rows' own calls: a map of every carded call would grow with the record, past what one argument holds.
_ck_card_counts() { # <file> <rows JSON> -> {call id: the cards it is on}, for the rows' calls
  _checkpoint_all "$1" | jq -cs --argjson ids "$(jq -c 'map(.id | tostring)' <<<"$2")" '
    reduce (.[] | select(.kind == "card") | (.calls // [])[].id | tostring | select(. as $i | $ids | index($i))) as $i
      ({}; .[$i] += 1)'
}
# THE KEPT ROWS' CARDS (phase 2b of checkpoint_label_all): each kept product's rows are filed (_checkpoint_file_rows).
_checkpoint_file_cards() {
  local line rc=0
  local -a kept=()
  [ -f "$_CK_RUN/cards.jsonl" ] || return 0
  mapfile -t kept < "$_CK_RUN/cards.jsonl"
  for line in "${kept[@]}"; do
    _checkpoint_locked "$(jq -r .file <<<"$line")" _checkpoint_file_rows "$line" \
      || { c_warn "cel checkpoint: could not file $(jq -r .product <<<"$line")'s risk cards"; rc=1; }
  done
  return "$rc"
}
# ONE PRODUCT'S KEPT ROWS, FILED: <one kept line, as _checkpoint_keep_rows wrote it>. Each row with all its parts is filed as
# its card (_checkpoint_fileable), with the decision written and the card line appended to the product's record. A call
# that is on more cards now than when its asks were worked out was filed meanwhile by another labelling step: not again.
_checkpoint_file_rows() { # <kept line JSON>
  local wsdir product file ws row dfields title id now rc=0
  local -a rows=()
  wsdir="$(jq -r .wsdir <<<"$1")" product="$(jq -r .product <<<"$1")" file="$(jq -r .file <<<"$1")"
  ws="$(ws_name "$wsdir")"
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  now="$(_ck_card_counts "$file" "$(jq -c .rows <<<"$1")")" || return 1
  mapfile -t rows < <(jq -c --argjson now "$now" '.seen as $s | .rows[] | select(($now[.id | tostring] // 0) <= ($s[.id | tostring] // 0))' <<<"$1")
  for row in "${rows[@]}"; do
    # A CARD IS FILED WITH ALL ITS PARTS (_checkpoint_fileable): a call without its link, its explanation or, for a PR that changes UI, its screenshots' answer waits, and is asked about again on a later run.
    _checkpoint_fileable "$wsdir" "$row" || continue
    dfields="$(_checkpoint_card "$wsdir" "$product" "$row")" || { rc=1; continue; }
    title="$(jq -r .title <<<"$dfields")"
    id="$(_decide_locked "$ws" _decide_ask_write "$ws" checkpoint "$title" "$dfields" 2>/dev/null)" \
      && [ -n "$id" ] || { rc=1; continue; }
    _checkpoint_append "$file" "$(jq -c --arg id "$id" --arg d "$(date -d "@$(_ck_now)" +%F)" --arg at "$(_ck_iso)" \
      --arg ws "$ws" --arg p "$product" --arg t "$title" '
      {kind: "card", id: $id, day: $d, at: $at, workspace: $ws, product: $p, title: $t, why: .why,
       calls: [{id, repo, pr, head, outcome, happened}]}' <<<"$row")" || rc=1
  done
  return "$rc"
}

# A REPLAY ON A RULES CHANGE (tools/checkpoint/gate.py replay). The rules
# are versioned (r6; each call records the version it was made under). When
# a labelled call of the last 90 days was made under another version and no
# replay under the installed rules covered it yet, every such call is remade
# from its stored signals under the installed rules and compared with its
# label: no new unsafe miss, the counts carry over; otherwise they reset. The
# result is one line of kind "replay", worked out and appended under the
# file's lock, so two runs never replay the same calls twice. Prints it;
# nothing when no replay is due. --dry-run works it out and records nothing.
checkpoint_replay() { # <file> [--dry-run]
  local file="$1" dry="${2:-}"
  [ -f "$file" ] || return 0
  if [ "$dry" = --dry-run ]; then
    _ck_gate replay "$file" | jq -c 'select(. != null)'
    return "${PIPESTATUS[0]}"
  fi
  ( exec 9>>"$file.lock" && flock -w 10 9 || exit 1
    line="$(_ck_gate replay "$file")" || exit 1
    [ "$line" != null ] || exit 0
    printf '%s\n' "$line" >> "$file" && printf '%s\n' "$line" )
}

# THE STEP'S LABELLING, ASKS AND FILL-IN, FOR EVERY WORKSPACE TOGETHER (the steward's tick), in three phases. Each
# workspace and each product gets its fair share of the time its phase has left (_ck_share).
#   1. LABELLING, to a deadline a third of the step's time before its end: each workspace's outcomes, labels, replay and
#      plain re-render of its open cards (_checkpoint_label_ws). The deadline is shared out by workspace, in turn: a
#      workspace whose forge never answers takes only its share, and the next one's outcomes are still read this run.
#   2. ASKS, on the explanation budget (CEL_CHECKPOINT_EXPLAIN_BUDGET seconds from the start of the step, default
#      120): each workspace's share of it, in turn (_checkpoint_asks_ws), and within a workspace each product's share.
#      The budget covers an ask's reads and model calls, not its card's writes: the cards are filed after every
#      workspace's asks (_checkpoint_file_cards), so one product's writes cannot take the next product's share.
#      A slow forge or git read here cannot cost any workspace its outcomes.
#   3. FILL-IN: the open cards' blanks and moved cards, product by product, on the fill-in slice (a third of the labelling time,
#      taken after the asks), or to the end of the explanation budget when the asks left some of it unused. Each product is read
#      once (_checkpoint_blank_rows). The products with a blank, or with a card whose text has moved, are filled in the one
#      waiting longest first, each given its share of what is left; within a product, its blanks are read first, then its moved
#      cards are worked out again.
# The explanations a run asks the model for are counted over the whole run, across these subshells (_CK_EXPLAIN_PER_RUN).
# The worst case is the labelling time, then the explanation budget, then the fill-in slice, each plus the one read
# already under way when its clock ends.
checkpoint_label_all() { # <deadline epoch> <wsdir>...
  local deadline="$1" share lab fill xb xend per i n p file wsdir line last rows ws moved rc=0
  local -a todo=() prot=()
  shift
  n=$#
  have python3 && have jq || { c_warn "cel checkpoint: python3 and jq are needed to label calls - nothing done"; return 1; }
  # shellcheck source=lib/decide.sh
  . "${BASH_SOURCE[0]%/*}/decide.sh"
  # THE RUN'S FOLDER (_CK_RUN): one per run, named by its process, under one fixed folder per user. A run removes its own
  # when it ends, and sweeps any whose process is gone, so a run killed at its deadline leaves its folder only until the
  # next run. No lock: a lock this shell held would pass to every process the run starts, and one that outlives the run
  # (a detached git gc) would hold back the runs after it.
  local runs="${XDG_STATE_HOME:-$HOME/.local/state}/cel/checkpoint-run" d
  mkdir -p "$runs" || return 1
  # A pid a finished run had can be in use again; its folder then waits until that process ends (a few empty files).
  for d in "$runs"/*; do
    [ -d "$d" ] && ! kill -0 "${d##*/}" 2>/dev/null && rm -rf -- "$d"
  done
  _CK_RUN="$runs/$BASHPID"
  rm -rf -- "$_CK_RUN" && mkdir -- "$_CK_RUN" || return 1
  # THE DECISIONS ARE READ ONCE PER WORKSPACE, BEFORE ANY PHASE: a workspace whose mailbox cannot be read sits the whole
  # run out - its labels read the owner's answers, its asks would file again the cards it cannot see are open, and its
  # fill-in reads its open cards. It is one owner item for the workspace, not one per product.
  local -a ok=()
  for wsdir in "$@"; do
    ws="$(ws_name "$wsdir")"
    if decide_open_json "$ws" >/dev/null; then
      _checkpoint_readfail_note "$wsdir" mailbox 0 "the open decisions of $ws"
      ok+=("$wsdir")
    else
      _checkpoint_readfail_note "$wsdir" mailbox 1 "the open decisions of $ws"
      c_warn "cel checkpoint: could not read the open decisions of $ws - its calls wait for a later run"
      rc=1
    fi
  done
  set -- "${ok[@]}"
  n=$#
  share=$(( (deadline - EPOCHSECONDS) / 3 ))
  [ "$share" -gt 0 ] || share=0
  lab=$(( deadline - share ))
  i=0
  for wsdir in "$@"; do
    per=$(( (lab - EPOCHSECONDS) / (n - i) ))
    [ "$per" -gt 0 ] || per=0
    _checkpoint_label_ws "$wsdir" "$(( EPOCHSECONDS + per ))" || rc=1
    i=$(( i + 1 ))
  done
  xb="${CEL_CHECKPOINT_EXPLAIN_BUDGET:-120}"; [[ "$xb" =~ ^[0-9]+$ ]] || xb=120
  xend=$(( EPOCHSECONDS + xb ))
  i=0
  for wsdir in "$@"; do
    per=$(( (xend - EPOCHSECONDS) / (n - i) ))
    [ "$per" -gt 0 ] || per=0
    _CK_EXPLAIN_UNTIL=$(( EPOCHSECONDS + per ))
    _checkpoint_asks_ws "$wsdir" || rc=1
    i=$(( i + 1 ))
  done
  # THE KEPT ROWS' CARDS: filed after every workspace's asks, so their writes take none of a product's explanation budget.
  _checkpoint_file_cards || rc=1
  fill=$(( EPOCHSECONDS + share ))
  [ "$xend" -le "$fill" ] || fill="$xend"
  for wsdir in "$@"; do
    ws="$(ws_name "$wsdir")"
    mapfile -t prot < <(_checkpoint_rotation "$wsdir")
    for line in "${prot[@]}"; do
      IFS=$'\t' read -r last p file <<<"$line"
      if rows="$(_checkpoint_blank_rows "$wsdir" "$p" "$file")"; then
        _checkpoint_readfail_note "$wsdir" "$p" 0 "$p's open risk cards"
      else
        _checkpoint_readfail_note "$wsdir" "$p" 1 "$p's open risk cards"
        c_warn "cel checkpoint: could not read $p's open risk cards in $ws - they wait for a later run"
        rc=1
        continue
      fi
      # A product with a blank is filled in. One without joins the fill-in when a card's text has moved (_checkpoint_moved: the
      # same rows, not read again, and no card a render of this run has tried), worked out only while the fill-in has time,
      # and that set goes on to the fill-in so it is not worked out twice.
      moved=""
      if [ "$(jq '[.[] | select(.blank)] | length' <<<"$rows")" -eq 0 ]; then
        [ "$(( fill - EPOCHSECONDS ))" -gt 0 ] || continue
        moved="$(_checkpoint_moved "$wsdir" "$p" "$file" "$rows")" \
          || { c_warn "cel checkpoint: could not tell which of $p's open risk cards in $ws have changed"; rc=1; continue; }
        [ "$(jq length <<<"$moved")" -gt 0 ] || continue
      fi
      todo+=("$last"$'\t'"$wsdir"$'\t'"$p"$'\t'"$file"$'\t'"$rows"$'\t'"$moved")
    done
  done
  if [ "${#todo[@]}" -gt 0 ]; then mapfile -t todo < <(printf '%s\n' "${todo[@]}" | sort -s -t $'\t' -k1,1n); fi
  for i in "${!todo[@]}"; do
    IFS=$'\t' read -r last wsdir p file rows moved <<<"${todo[i]}"
    per="$(_ck_share $(( fill - EPOCHSECONDS )) $(( ${#todo[@]} - i )))"
    _CK_LATE="" _CK_DEADLINE=$(( EPOCHSECONDS + per )) _CK_EXPLAIN_UNTIL=$(( EPOCHSECONDS + per ))
    _checkpoint_locked "$file" _checkpoint_backfill "$wsdir" "$p" "$file" blanks "$rows" "$moved" \
      || { c_warn "cel checkpoint: could not fill in $p's open risk cards"; rc=1; }
  done
  rm -rf -- "$_CK_RUN"; _CK_RUN=""
  return "$rc"
}

# One workspace's products that have a record: "product<TAB>file" per product.
_checkpoint_products() { # <wsdir>
  local p file
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    file="$(checkpoint_file "$1" "$p")"
    [ -f "$file" ] || continue
    printf '%s\t%s\n' "$p" "$file"
  done < <(ws_product_names "$1")
}

# THE PRODUCTS OF A WORKSPACE IN TURN ORDER: "last<TAB>product<TAB>file" a line each, the product that has waited longest for
# an explanation first. Its last is the epoch of its latest explanation or failed one (0 for none): a product whose calls
# were not explained (a window too short, a refusal) stays first until one is, and ties keep the workspace's order.
_checkpoint_rotation() { # <wsdir>
  local p file
  while IFS=$'\t' read -r p file; do
    printf '%s\t%s\t%s\n' "$(_checkpoint_all "$file" | jq -s 'map(select(.kind == "explanation" or .kind == "explain_failed") | (.at | fromdateiso8601?) // 0) | max // 0')" "$p" "$file"
  done < <(_checkpoint_products "$1") | sort -s -t $'\t' -k1,1n
}
# A PHASE'S SHARE FOR ONE PRODUCT (the explanation window, the fill-in): its fair part of the time left among the products
# still to go, and at least one call's floor when the time allows, so the product first in line can make a call when its
# fair part is less than that. The time it does not use goes on to the next product.
_ck_share() { # <seconds left> <products still to go> -> seconds
  local left="$1" n="$2" fair low
  [ "$left" -gt 0 ] || { echo 0; return; }
  fair=$(( left / n ))
  low="$(_ck_min "${CEL_CHECKPOINT_EXPLAIN_FLOOR:-20}" "$left")"
  if [ "$fair" -ge "$low" ]; then echo "$fair"; else echo "$low"; fi
}
# A READ OF THE OPEN CARDS THAT FAILS, COUNTED RUN BY RUN (.cards-checked.json "readfail"), under the key of what failed: a
# product, or the workspace's mailbox (one item for the workspace, not one per product). A failure on two runs in a row tells
# the owner once, as the steward raises a fault (_steward_raise, to root); a read that works again clears it (_steward_clear).
# Every failed read is named in the log by checkpoint_label_all.
_checkpoint_readfail_note() { # <wsdir> <key: a product, or mailbox> <failed: 1 or 0> <what it is, for the owner>
  local wsdir="$1" key="$2" failed="$3" what="$4" chk n new ws
  chk="$(_checkpoint_tried_read "$wsdir")"
  n="$(jq -r --arg k "$key" '.readfail[$k] // 0' <<<"$chk")"
  if [ "$failed" = 1 ]; then new=$(( n + 1 )); else new=0; fi
  if [ "$new" != "$n" ]; then
    _checkpoint_tried_write "$wsdir" "$(jq -c --arg k "$key" --argjson n "$new" '.readfail = ((.readfail // {}) + {($k): $n})' <<<"$chk")" \
      || c_warn "cel checkpoint: could not keep the count of failed reads for $what"
  fi
  ws="$(ws_name "$wsdir")"
  # shellcheck source=lib/steward-legacy.sh
  . "${BASH_SOURCE[0]%/*}/steward-legacy.sh"
  if [ "$failed" = 1 ] && [ "$new" = 2 ]; then
    _steward_raise "$ws" "checkpoint-read-$key" blocked "The risk checkpoint could not read $what on two runs in a row (see the steward log). It waits until it can."
  elif [ "$failed" = 0 ] && [ "$n" -gt 0 ]; then
    _steward_clear "$ws" "checkpoint-read-$key" "the risk checkpoint reads $what again"
  fi
}

# One workspace's LABELLING (phase 1 of checkpoint_label_all, to <deadline>): its outcomes, then each product's
# harvested answers and replay, then the plain re-render of its open cards. Its questions are _checkpoint_asks_ws.
_checkpoint_label_ws() { # <wsdir> <deadline epoch>
  local wsdir="$1" p file i rc=0 rows
  local -a files=() prods=() pl=()
  _CK_FETCHED=() _CK_DEADLINE="$2" _CK_LATE=""
  _checkpoint_withdraw_legacy "$wsdir" || { c_warn "cel checkpoint: could not withdraw the old daily risk cards"; rc=1; }
  mapfile -t pl < <(_checkpoint_products "$wsdir")
  for i in "${!pl[@]}"; do
    prods+=("${pl[i]%%$'\t'*}") files+=("${pl[i]#*$'\t'}")
  done
  [ "${#files[@]}" -gt 0 ] || return "$rc"
  _checkpoint_outcomes "$wsdir" "$2" "${files[@]}" || { c_warn "cel checkpoint: could not record every outcome in $(checkpoint_dir "$wsdir")"; rc=1; }
  for i in "${!files[@]}"; do
    _checkpoint_locked "${files[$i]}" _checkpoint_harvest "$wsdir" "${files[$i]}" || { c_warn "cel checkpoint: could not record ${prods[$i]}'s labels in ${files[$i]}"; rc=1; }
    checkpoint_replay "${files[$i]}" >/dev/null || { c_warn "cel checkpoint: could not replay ${prods[$i]}'s labelled calls in ${files[$i]}"; rc=1; }
  done
  for i in "${!files[@]}"; do
    rows="$(_checkpoint_blank_rows "$wsdir" "${prods[$i]}" "${files[$i]}")" || { c_warn "cel checkpoint: could not work out again ${prods[$i]}'s open risk cards - their plain re-render waits for a later run"; rc=1; continue; }
    _checkpoint_locked "${files[$i]}" _checkpoint_backfill "$wsdir" "${prods[$i]}" "${files[$i]}" plain "$rows" \
      || { c_warn "cel checkpoint: could not work out again ${prods[$i]}'s open risk cards"; rc=1; }
  done
  return "$rc"
}

# One workspace's ASKS (phase 2 of checkpoint_label_all): each product's questions - the labels its outcomes give,
# the ask rows' titles, links, media, signal locations and explanations. They read the forge and git and call the
# explanation model, so they run on the explanation budget, never on the labelling deadline. The rows are kept for the
# run, and their cards are filed afterwards (_checkpoint_file_cards).
# THE WORKSPACE'S BUDGET IS SHARED OUT BY PRODUCT (_ck_share, against the workspace's end in _CK_EXPLAIN_UNTIL): the
# product that has waited longest for an explanation goes first, and each product gets its fair part of what is left.
_checkpoint_asks_ws() { # <wsdir>
  local wsdir="$1" i n rc=0 p file ends="${_CK_EXPLAIN_UNTIL:-0}"
  local -a order=()
  local _CK_EXPLAIN_UNTIL
  _CK_FETCHED=()
  mapfile -t order < <(_checkpoint_rotation "$wsdir")
  n=${#order[@]}
  for (( i = 0; i < n; i++ )); do
    IFS=$'\t' read -r _ p file <<<"${order[i]}"
    _CK_EXPLAIN_UNTIL=$(( EPOCHSECONDS + $(_ck_share $(( ends - EPOCHSECONDS )) $(( n - i ))) ))
    _checkpoint_locked "$file" _checkpoint_questions "$wsdir" "$p" "$file" \
      || { c_warn "cel checkpoint: could not label or ask about $p's calls"; rc=1; }
  done
  return "$rc"
}

# One workspace's labelling and fill-in (checkpoint_label_all for that workspace alone).
checkpoint_label_tick() { # <wsdir> [deadline epoch]
  checkpoint_label_all "${2:-$(checkpoint_labels_deadline)}" "$1"
}
checkpoint_labels_deadline() { # -> the epoch the labelling step stops reading at
  local b="${CEL_CHECKPOINT_LABELS_BUDGET:-120}"
  [[ "$b" =~ ^[0-9]+$ ]] || b=120
  printf '%s' "$((EPOCHSECONDS + b))"
}

# Which workspace a command acts on: --workspace, else the one this
# directory is in, else the agent's own.
_checkpoint_ws() { # <workspace-or-empty> -> wsdir
  if [ -n "$1" ]; then registry_require "$1"; return; fi
  ws_current && return 0
  [ -n "${CEL_INBOX_WS:-}" ] || die_err "cel checkpoint: not inside a workspace (cd into one, or pass --workspace <name>)"
  registry_require "$CEL_INBOX_WS"
}

cmd_checkpoint_record() { # [--workspace W] [--json] [--] <repo>#<n>
  local usage="usage: cel checkpoint record [--workspace NAME] [--json] [--] <repo>#<n>"
  local ref="" workspace="" json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ $# -ge 2 ] || die "$usage"; workspace="$2"; shift 2 ;;
      --json) json=1; shift ;;
      # after --, the PR alone: a name that starts with - is not an option
      --) shift; [ $# -eq 1 ] && [ -z "$ref" ] || die "$usage"; ref="$1"; shift ;;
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

# The records a labels, gate or replay command reads: --product's, else every
# product's in the workspace. Sets _CK_FILES, one record path per product.
_checkpoint_targets() { # <workspace-or-empty> <product-or-empty>
  local wsdir p
  wsdir="$(_checkpoint_ws "$1")" || exit 1
  local -a products=()
  if [ -n "$2" ]; then products=("$2"); else mapfile -t products < <(ws_product_names "$wsdir"); fi
  _CK_FILES=()
  for p in "${products[@]}"; do [ -z "$p" ] || _CK_FILES+=("$(checkpoint_file "$wsdir" "$p")"); done
}
_checkpoint_args() { # <usage> <args...>: --product, --workspace, --json, and --dry-run where usage names it
  local usage="$1"; shift
  _CK_PRODUCT="" _CK_WORKSPACE="" _CK_JSON=0 _CK_DRY=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ $# -ge 2 ] || die "$usage"; _CK_WORKSPACE="$2"; shift 2 ;;
      --product) [ $# -ge 2 ] || die "$usage"; _CK_PRODUCT="$2"; shift 2 ;;
      --json) _CK_JSON=1; shift ;;
      --dry-run) [[ "$usage" == *--dry-run* ]] || die "$usage"; _CK_DRY=--dry-run; shift ;;
      *) die "$usage" ;;
    esac
  done
}

# THE LABELLED SET (tools/checkpoint/gate.py gate): per product, the calls of
# the last 90 days with what happened and the owner's label, and what the
# labels came to in those days - matches, cautious misses, unsafe misses,
# risky PRs caught (score-decided and, reported only, floor-caught), correct
# blocks. Unlabelled calls count for nothing. The gate's own counts, since
# the last reset, are `cel checkpoint gate`.
cmd_checkpoint_labels() { # [--product P] [--workspace W] [--json]
  _checkpoint_args "usage: cel checkpoint labels [--product NAME] [--workspace NAME] [--json]" "$@"
  have python3 || die "cel checkpoint labels: python3 is not installed"
  _checkpoint_targets "$_CK_WORKSPACE" "$_CK_PRODUCT"
  local all
  all="$(_ck_gate gate "${_CK_FILES[@]}")" || die "cel checkpoint labels: could not read the labels"
  if [ "$_CK_JSON" = 1 ]; then printf '%s\n' "$all"; return 0; fi
  jq -r '.[] | if .unreadable then "\(.product): its record cannot be read (\(.file))" else
    "\(.product): \(.calls) calls in the last \(.window_days) days - \(.labelled) labelled, \(.unlabelled) unlabelled (unlabelled calls count for nothing)",
    "  matches \(.window.matches), cautious misses \(.window.cautious_misses), unsafe misses \(.window.unsafe_misses), ask/block mix-ups \(.window.other_misses)",
    "  risky PRs caught: \(.window.score_decided_caught) score-decided, \(.window.floor_caught) floor-caught (reported only); correct blocks \(.window.correct_blocks)",
    "  the gate counts only the calls made since the last reset: cel checkpoint gate",
    (.rows[] | select(.window) | "  \(.at)  \(.repo)#\(.pr) at \(.head[0:12])  called \(.call)  "
      + (if .outcome then "\(.happened) (\(.outcome))" else "no outcome yet" end) + "  "
      + (if .label then "labelled \(.label) by \(.by // "?") via \(.via // "?") - \(.result)\(if .class then ", " + .class else "" end)"
           + (if .counted then "" else " (before the last reset)" end)
         else "unlabelled" end))
  end' <<<"$all"
}

# THE GATE (tools/checkpoint/gate.py gate; factory plan 3.6), per product,
# everything since the last reset: matches, score-decided risky PRs caught,
# correct blocks, unsafe misses, cautious misses in the last 50, whether the
# product has an overlay - and, reported only, floor-caught risky PRs. Then
# every reset of the last 90 days, the floors that have not fired in 90 days,
# the replays, and a replay due.
cmd_checkpoint_gate() { # [--product P] [--workspace W] [--json]
  _checkpoint_args "usage: cel checkpoint gate [--product NAME] [--workspace NAME] [--json]" "$@"
  have python3 || die "cel checkpoint gate: python3 is not installed"
  _checkpoint_targets "$_CK_WORKSPACE" "$_CK_PRODUCT"
  local all
  all="$(_ck_gate gate "${_CK_FILES[@]}")" || die "cel checkpoint gate: could not count the gate"
  if [ "$_CK_JSON" = 1 ]; then printf '%s\n' "$all"; return 0; fi
  jq -r 'def many($n; $w): "\($n) \($w)\(if $n == 1 then "" else "s" end)"; def refs: map(split("@")[0]) | join(", ");
    def reset: if .why == "unsafe miss" then "\(.at[0:10]): an unsafe miss on \(.repo)#\(.pr), called \(.call), labelled \(.label)"
      else "\(.at[0:10]): rules \(.rules) replayed with an unsafe miss on \(.unsafe | refs)" end;
    .[] | if .unreadable then "\(.product): its record cannot be read (\(.file))" else
    .gate as $g | .needs as $need | .floors as $f |
    "\(.product) (rules \(.rules)): \(many(.calls; "call")) in the last \(.window_days) days, \(.labelled) labelled, \(.unlabelled) unlabelled - unlabelled calls count for nothing",
    "  Since the last reset (" + (if .reset == null then "no reset in the last \(.window_days) days" else (.reset | reset) end) + "):",
    "    matches                          \($g.matches) of \($need.matches)",
    "    score-decided risky PRs caught   \($g.score_decided_caught) of \($need.score_decided_caught)",
    "    correct blocks                   \($g.correct_blocks) of \($need.correct_blocks)",
    "    unsafe misses                    \($g.unsafe_misses) (must be 0; \(.window.unsafe_misses) in the last \(.window_days) days, each a reset)",
    "    cautious misses in the last 50   \($g.cautious_misses_last_50) (at most \($need.cautious_misses_last_50))",
    "    overlay declared                 " + (if $g.overlay then "yes" else "no - a product with no overlay cannot leave record-only" end),
    "  Floor-caught risky PRs: \($g.floor_caught) (reported only, never counted: a floor catches them by construction)",
    "  Gate: " + (if $g.met then "met" else "not met" end),
    (if (.resets | length) == 0 then "  Resets in the last \(.window_days) days: none" else
      "  Resets in the last \(.window_days) days, oldest first:", (.resets[] | "    " + reset) end),
    "  Floors fired in the last \($f.dead_after_days) days: " + (if ($f.fired | length) == 0 then "none" else ($f.fired | join(", ")) end),
    "  Possibly dead floors: " + (if ($f.judged | not) then "reported once the record covers \($f.dead_after_days) days (it covers \(many($f.watched_days; "day")))"
        elif ($f.possibly_dead | length) == 0 then "none - every floor fired in the last \($f.dead_after_days) days"
        else "\($f.possibly_dead | join(", ")) (not fired in the last \($f.dead_after_days) days)" end),
    (if (.replays | length) == 0 then "  Replays: none" else
      (.replays[] | "  Replay \(.at[0:10]) under rules \(.rules): \(many(.replayed; "labelled call")) made under \(.from | join(", ")), \(.changed) called differently; "
        + (if .reset then "unsafe miss on \(.new_unsafe | refs) - every count reset" else "no new unsafe miss - the counts carried over" end)) end),
    (if (.replay_due | length) > 0 then "  A replay is due: \(many(.replay_due | length; "labelled call")) made under other rules (cel checkpoint replay, or the steward'"'"'s next labelling step)" else empty end)
  end' <<<"$all"
}

# A REPLAY NOW (checkpoint_replay), per product: what it found, and whether
# the counts carry over or reset. --dry-run records nothing.
cmd_checkpoint_replay() { # [--product P] [--workspace W] [--dry-run] [--json]
  _checkpoint_args "usage: cel checkpoint replay [--product NAME] [--workspace NAME] [--dry-run] [--json]" "$@"
  have python3 || die "cel checkpoint replay: python3 is not installed"
  _checkpoint_targets "$_CK_WORKSPACE" "$_CK_PRODUCT"
  local f p line all="[]"
  for f in "${_CK_FILES[@]}"; do
    p="$(basename "$f" .jsonl)"
    line="$(checkpoint_replay "$f" ${_CK_DRY:+"$_CK_DRY"})" || die "cel checkpoint replay: could not replay $p's labelled calls"
    all="$(jq -c --arg p "$p" --argjson r "${line:-null}" '. + [{product: $p, replay: $r}]' <<<"$all")"
  done
  if [ "$_CK_JSON" = 1 ]; then printf '%s\n' "$all"; return 0; fi
  jq -r --arg dry "$_CK_DRY" 'def refs: map(split("@")[0]) | join(", ");
    def many($n; $w): "\($n) \($w)\(if $n == 1 then "" else "s" end)";
    .[] | if .replay == null then
      "\(.product): no replay due - every labelled call of the last 90 days was made under the installed rules, or replayed under them already"
    else .replay as $r |
      "\(.product): rules \($r.rules) - \(many($r.replayed; "labelled call")) made under \($r.from | join(", ")) replayed from their stored signals; \($r.changed) called differently, \($r.matches) now match their label",
      (if $r.reset then "  unsafe miss on \($r.new_unsafe | refs): every count resets - only calls made after this replay count"
       else "  no new unsafe miss: the counts carry over" end),
      (if ($r.unreplayable | length) > 0 then "  not replayable, no signals stored: \($r.unreplayable | refs)" else empty end),
      (if $dry != "" then "  dry run: nothing recorded" else empty end)
    end' <<<"$all"
}

cmd_checkpoint() {
  case "${1:-}" in
    record) shift; cmd_checkpoint_record "$@" ;;
    preview) shift; cmd_checkpoint_preview "$@" ;;
    show)   shift; cmd_checkpoint_show "$@" ;;
    list)   shift; cmd_checkpoint_list "$@" ;;
    labels) shift; cmd_checkpoint_labels "$@" ;;
    gate)   shift; cmd_checkpoint_gate "$@" ;;
    replay) shift; cmd_checkpoint_replay "$@" ;;
    ""|help|-h|--help)
      cat <<'EOS'
usage: cel checkpoint record [--workspace NAME] [--json] [--] <repo>#<n>
       cel checkpoint show <repo>#<n> [--workspace NAME] [--json]
       cel checkpoint list [--product NAME] [--workspace NAME] [--limit N] [--json]
       cel checkpoint labels [--product NAME] [--workspace NAME] [--json]
       cel checkpoint gate [--product NAME] [--workspace NAME] [--json]
       cel checkpoint replay [--product NAME] [--workspace NAME] [--dry-run] [--json]

The risk checkpoint, record-only: a call (land, ask or block) on a PR's head,
recorded once per head in <ws>/.cel/checkpoint/<product>.jsonl. `cel pr land`
records one before it merges and merges whatever it says. Once a day the
steward asks the owner, one card per product, to confirm what happened to
yesterday's calls; `labels` shows his labels, `gate` the gate's numbers since
the last reset. When the rules change, `replay` (or the steward's next
labelling step) remakes every labelled call under the new rules: the counts
carry over, or reset on an unsafe miss.
docs/checkpoint.md
EOS
      ;;
    *) die "cel checkpoint: unknown verb '$1' (record, show, list, labels, gate, replay)" ;;
  esac
}
