# shellcheck shell=bash
# Retirement owns the exact Rex runtime receipt, never its retained review checkout.
[ -z "${_CEL_REVIEWER_RETIREMENT:-}" ] || return 0
_CEL_REVIEWER_RETIREMENT=1

rex_reviewer_retire() ( # repo pr pane agent dry [repodir] [mode: open-pr|wedged, or none for the plain retirement]
  local repo="${1:-}" pr="${2:-}" pane="${3:-}" agent="${4:-}" dry="${5:-}" repodir="${6:-}" mode="${7:-}"
  local file fd workspace wsname slug forge desc helpers user="" resolved=1 ghbin toolpath
  _rr_unknown() { printf '{"status":"unknown","reason":"%s"}\n' "$1"; exit 2; }
  [[ "$agent" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] && [[ "$pr" =~ ^[1-9][0-9]*$ ]] \
    && [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] && [[ "$dry" =~ ^[01]$ ]] || _rr_unknown invalid_arguments
  case "$mode" in ''|open-pr|wedged) ;; *) _rr_unknown invalid_arguments ;; esac
  file="$(_rex_file "$agent")" || _rr_unknown receipt_path_unavailable
  [ ! -L "$file" ] && [ ! -L "$file.lock" ] || _rr_unknown receipt_unavailable
  exec {fd}>"$file.lock" || _rr_unknown receipt_lock_unavailable
  flock -n "$fd" || _rr_unknown receipt_busy
  wsname="" slug="" forge="" helpers=""
  if [ -f "$file" ]; then
    # Resolution failures still reach proof-only replay. Without a completed
    # proof the helper rejects the invalid policy arguments before any action.
    workspace="$(jq -er '.workspace | select(type == "string" and startswith("/"))' "$file" 2>/dev/null)" || resolved=0
    wsname="$(ws_name "$workspace" 2>/dev/null)" || resolved=0
    # The repo's forge and owner/name, by forge_repo's rules (its declared url,
    # else the checkout's origin): a Forgejo repo's PR is asked of Forgejo.
    desc="$(forge_repo "$workspace" "$repo" "$repodir" 2>/dev/null)" || resolved=0
    forge="$(printf '%s' "$desc" | jq -er '.provider | select(. == "github" or . == "forgejo")' 2>/dev/null)" || resolved=0
    slug="$(printf '%s' "$desc" | jq -er '"\(.owner | strings)/\(.repo | strings)"' 2>/dev/null)" || resolved=0
    helpers="$(agent_owned_children pi 2>/dev/null)" || resolved=0
    helpers="$helpers${helpers:+$'\n'}$(agent_owned_npm_mcp pi 2>/dev/null)" || resolved=0
    if declare -F ws_github_user >/dev/null; then user="$(ws_github_user "$workspace" 2>/dev/null)" || resolved=0; fi
    [ "$resolved" -eq 1 ] || slug="" forge=""
  fi
  # The gh retire.mjs runs with the workspace's token, and the PATH it runs on
  # (gh starts git and a pager through PATH): resolved here, by the same rule
  # as ws_gh (cel_gh_bin, cel_tool_path), and handed over as arguments -
  # retire.mjs reads neither from its environment. Empty when there is no gh:
  # it then refuses to ask GitHub.
  ghbin="$(cel_gh_bin "${CEL_WS_GH_BIN:-}" 2>/dev/null)" || ghbin=""
  toolpath="$(cel_tool_path)"
  # No child or Rex server may inherit launch, GC, or retirement lock leases.
  (
    exec {fd}>&-
    [ -z "${_RUN_ADMISSION_FD:-}" ] || exec {_RUN_ADMISSION_FD}>&-
    [ -z "${_REX_LAUNCH_FD:-}" ] || exec {_REX_LAUNCH_FD}>&-
    [ -z "${lock_fd:-}" ] || exec {lock_fd}>&-
    # A reviewer launched under umask 002 left group-writable evidence, which
    # retire.mjs refuses for good (unsafe_evidence_permissions). Before a real
    # attempt, under the receipt lock, its own evidence is made private when
    # it is this user's and no symlink is in its path - said on stderr - and
    # the check below stays exactly as strict. A dry run changes nothing.
    if [ "$dry" = 0 ] && [ -f "$file" ]; then
      node "$CEL_ROOT/tools/reviewers/private-evidence.mjs" retirement "$file" >&2 || true
    fi
    rsession=""
    [ ! -f "$file" ] || rsession="$(jq -r '.rex_session // empty' "$file" 2>/dev/null)" || rsession=""
    rc=0; node "$CEL_ROOT/tools/reviewers/retire.mjs" "$repo" "$pr" "$pane" "$agent" "$dry" "$file" "$wsname" "$slug" "$helpers" "$user" "$repodir" "$ghbin" "$toolpath" "$forge" "$mode" || rc=$?
    # The window or session this retirement closed leaves its product session to
    # the settle (lib/rex.sh _rex_product_settle); a dry run closes nothing.
    [ "$dry" != 0 ] || [ -z "$rsession" ] || _rex_product_settle "$rsession"
    exit "$rc"
  )
)

# THE RECORD OF A RECONCILE (rust/crates/cel-gc retire.rs): a reviewer whose
# runtime had already ended loses only its registry row, and this says why,
# beside the retirement proofs, as <rex state>/retirements/reconciled/<alias>-
# <pid>-<pid start>.json (private; a folder of its own, so nothing that reads
# a retirement's proofs by its <alias>-<pid>- name takes it for one): the basis
# (runtime_already_ended), its receipt whole with its hash (a fresh launch for
# the PR writes over the receipt file), what Rex said of its terminal, and its
# native session as it was left (path, hash, size). The receipt, the native
# session, the checkout and the verdicts are never touched. One launch has one
# record: a second reconcile of it keeps the first. Prints the record's path;
# non-zero and nothing written when it cannot be made.
rex_reconcile_record() { # <receipt> <repo> <pr> <pane> <terminal>
  local f="$1" dir d file tmp native nhash="" nsize=""
  [ -f "$f" ] && [ ! -L "$f" ] && _rex_receipt_valid "$f" || return 1
  dir="$(_rex_state)/retirements/reconciled"
  (umask 077 && mkdir -p -- "$dir") || return 1
  for d in "${dir%/*}" "$dir"; do
    [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ] && [ "$(stat -c %a -- "$d")" = 700 ] || return 1
  done
  file="$dir/$(jq -r '"\(.name)-\(.pid)-\(.pid_start)"' "$f").json"
  if [ -f "$file" ] && [ ! -L "$file" ]; then printf '%s' "$file"; return 0; fi
  native="$(jq -r '.agent_session.value // "" | strings' "$f")"
  if [ -n "$native" ] && [ -f "$native" ] && [ ! -L "$native" ]; then
    nhash="$(sha256sum < "$native")" && nsize="$(stat -c %s -- "$native")" || return 1
  else native=""; fi
  tmp="$(umask 077 && mktemp "$dir/.record.XXXXXX")" || return 1
  if jq -n --slurpfile r "$f" --arg path "$f" --arg hash "$(sha256sum < "$f")" --arg repo "$2" --arg pr "$3" \
      --arg pane "$4" --arg terminal "$5" --arg native "$native" --arg nhash "$nhash" --arg nsize "$nsize" \
      --arg at "$(date -u +%FT%TZ)" \
      '{version: 1, stage: "reconciled", reason: "runtime_already_ended", at: $at, repo: $repo, pr: $pr, pane: $pane,
        receipt: {path: $path, sha256: ($hash | split(" ")[0]), identity: $r[0]}, terminal: $terminal,
        native: (if $native == "" then null else {path: $native, sha256: ($nhash | split(" ")[0]), size: ($nsize | tonumber)} end)}' \
      > "$tmp" && mv -f -- "$tmp" "$file"; then
    printf '%s' "$file"
  else
    rm -f -- "$tmp"; return 1
  fi
}

# WHO MAY COUNT A REVIEWER'S MAIL. An agent reads only its own mail
# (docs/inbox.md); the one exception is the count retirement asks before it
# closes a reviewer (retire.mjs: pending_reviewer_mail), which `cel pr land`
# and `cel agent stop reviewer` ask as the product's agent: a plain `cel inbox
# count --for <reviewer>` - a number, no message, no cursor moved - by the
# agent that owns the reviewer's pull request. The reviewer's own Rex receipt
# (a regular file of this user's, role reviewer, named for it) names the repo
# and PR the alias is the reviewer of, and <mailbox> is that repo's PR owner
# (ws_repo_pr_owner: a declared lane, else <product>-orch) or its product's
# agent. Who owns the repo is the CALLER's word, never the receipt's: <wsdir>
# is the workspace the caller's own launch named (CEL_WORKSPACE), the receipt
# must name that same directory (both resolved), and only that workspace.yaml
# is read - a receipt pointing at a workspace.yaml of its own choosing names
# no owner. The receipt is read from this user's Rex state; CEL_REX_STATE
# moves it only under the test suite (CEL_TESTING). cel-inbox (ident.rs
# count_refused) and the guard (_guard_inbox_for) both ask this, so they
# cannot disagree.
reviewer_count_owner() { # <reviewer alias> <mailbox> <caller's wsdir> -> 0 when that mailbox owns the reviewer
  local who="$1" own="$2" mine file row repo pr ws product state
  [[ "$who" =~ ^[a-z0-9][a-z0-9_-]*$ ]] && [ -n "$own" ] && [[ "${3:-}" == /* ]] || return 1
  mine="$(realpath -e -- "$3" 2>/dev/null)" && [ -f "$mine/workspace.yaml" ] || return 1
  if [ -n "${CEL_TESTING:-}" ]; then state="$(_rex_state)"
  else state="${XDG_STATE_HOME:-$HOME/.local/state}/cel/rex"; fi
  file="$state/$who.json"
  [ -f "$file" ] && [ ! -L "$file" ] && [ -O "$file" ] || return 1
  row="$(jq -er --arg n "$who" 'select(type == "object" and .name == $n and .role == "reviewer"
      and (.repo | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]*$"))
      and (.pr | tostring | test("^[1-9][0-9]*$"))
      and (.workspace | type == "string" and startswith("/")))
    | [.repo, (.pr | tostring), .workspace] | @tsv' "$file" 2>/dev/null)" || return 1
  IFS=$'\t' read -r repo pr ws <<< "$row"
  [ "$(realpath -e -- "$ws" 2>/dev/null)" = "$mine" ] || return 1
  # the alias is this PR's reviewer's: <repo>/pr-<n>-review[-<focus>] or
  # <repo>/pr-<n>-qa-<focus>, as cel_alias_norm cut it
  [[ "$who" == "$(cel_alias_norm "$repo/pr-$pr-review")"* || "$who" == "$(cel_alias_norm "$repo/pr-$pr-qa")"* ]] || return 1
  product="$(ws_product_of_repo "$mine" "$repo")" && [ -n "$product" ] || return 1
  [ "$own" = "$(cel_alias_norm "$(ws_repo_pr_owner "$mine" "$repo")")" ] || [ "$own" = "$(cel_alias_norm "$product-orch")" ]
}

# Deletion veto, fail closed. A prepared packet protects evidence even if close
# failed; this function never authorizes a close or approves a review round.
# Exit 0 = KEPT; exit 1 = NOT cited, and only then it prints `clear`. "Not cited"
# is the one answer retire.mjs must say out loud: node missing, a script that
# cannot load or throws, a lookup that was killed - nothing on stdout - all keep
# the checkout. A folder of packets it could not read in full keeps it too and
# prints `unknown <why>`, so gc can say so once. Callers that cannot rely on the
# status (a bridge) compare the output with `clear`. It is not read-only: before
# it answers it settles the packets of finished reviews (retire.mjs
# settleCompleted: copies their task files beside the packet and writes a
# .settled.json, at most 50 packets a call) unless --dry is given.
rex_reviewer_checkout_preserved() ( # <checkout> [--dry]: --dry writes nothing
  { [ $# -eq 1 ] || { [ $# -eq 2 ] && [ "$2" = --dry ]; }; } || return 0
  local out
  out="$(node "$CEL_ROOT/tools/reviewers/retire.mjs" --checkout-preserved "$1" "$(_rex_state)" ${2:+"$2"} 2>/dev/null)" || out=""
  if [ "$out" = clear ]; then printf 'clear'; return 1; fi
  case "$out" in "unknown "*) printf '%s' "$out" ;; esac
  return 0
)

# The same veto for every checkout at once: the paths a retained packet cites,
# one JSON array (empty when none) - or, when the packets could not be read in
# full, an object {"unknown": <why>} that gc takes for "keep everything". It
# settles finished reviews' packets first, as above, unless --dry. One read of
# the packets for a whole gc pass, where asking per checkout read them all
# once per checkout.
rex_reviewer_checkouts_preserved() ( # [--dry]: --dry writes nothing
  { [ $# -eq 0 ] || { [ $# -eq 1 ] && [ "$1" = --dry ]; }; } || return 1
  exec node "$CEL_ROOT/tools/reviewers/retire.mjs" --checkouts-preserved "$(_rex_state)" ${1:+"$1"}
)

# A CHECKOUT WHOSE GIT ENTRY IS LOST has no git to say whose it is: its retained packets do. Prints the packets that
# name <checkout> as JSON - {"records": [...]} with each one's workspace, repo, PR, retired head and whether its retirement
# completed - or {"blocked": <why>} when an unreadable packet may name this checkout (only it is kept), or {"unknown": <why>}
# when the packets cannot be read in full (every checkout is kept). --dry writes nothing (retire.mjs retiredCheckout).
rex_reviewer_retired_checkout() ( # <checkout> [--dry]
  exec node "$CEL_ROOT/tools/reviewers/retire.mjs" --retired-checkout "$(_rex_state)" "$1" ${2:+"$2"}
)
# What the commit a lost-entry checkout's retirement recorded holds, against that checkout's files: JSON {"status": ...}
# (match, differs, no-commit or unreadable). Nothing is written (retire.mjs checkoutMatchesHead).
rex_reviewer_checkout_matches_head() ( # <checkout> <repodir> <head>
  exec node "$CEL_ROOT/tools/reviewers/retire.mjs" --checkout-matches-head "$1" "$2" "$3"
)
