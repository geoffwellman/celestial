# shellcheck shell=bash
# cel review - what a PR's reviewer does to its own checkout.
#
# A REVIEWER'S CHECKOUT FOLLOWS ITS PR. `cel agent start reviewer` makes the checkout
# detached at the PR's head as it was at launch (lib/run.sh
# reviewer_checkout_make). The guard keeps git's checkout, switch and reset
# from a reviewer (lib/guard.sh _guard_reviewer), so after the author pushes
# fixes the reviewer could read the new diff but not run the new head. This
# is the one door that moves it: `cel review sync`, run by the reviewer in
# its own checkout, asks the PR's forge for its current head, fetches it and
# checks out exactly that commit, detached. Nothing else moves: not another
# reviewer's checkout, not a tree with work in it, not a branch.
[ -n "${_CEL_REVIEW:-}" ] && return 0
_CEL_REVIEW=1
# shellcheck source=lib/run.sh
. "${BASH_SOURCE[0]%/*}/run.sh"   # _run_review_dir, _run_reviewer_pr_facts

cmd_review() {
  local verb="${1:-help}"
  [ $# -eq 0 ] || shift
  case "$verb" in
    sync) review_sync "$@" ;;
    help|-h|--help)
      cat <<'EOF'
cel review sync    (a PR's reviewer, in its own checkout) fetch the PR's
                   current head from its forge and check out exactly that
                   commit, detached; prints the head it moved to. Refuses a
                   checkout with uncommitted changes, and any directory but
                   the reviewer's own checkout.
EOF
      ;;
    *) die "cel review: unknown verb '$verb' - cel review sync" ;;
  esac
}

# The checkout the launch named (CEL_REVIEW_CHECKOUT, which no agent's line
# may set - lib/guard.sh _guard_cel_env_tamper) is the only one it moves, and
# only from inside it. Its name says which PR it reads (<repo>-pr-<n>, an
# extra agent's <repo>-pr-<n>-<kind>-<focus>, a retained round's .round.*),
# and it must be a worktree of the workspace's own clone of that repo: the
# fetch uses that clone's origin.
review_sync() {
  [ $# -eq 0 ] || die "cel review sync: takes no arguments - it moves the checkout you stand in, which must be your own"
  [ "${CEL_ROLE:-}" = reviewer ] && [ -n "${CEL_REVIEW_CHECKOUT:-}" ] \
    || die "cel review sync: only a PR's reviewer runs this, in the checkout cel agent start reviewer made for it - nothing moved"
  local wsdir="${CEL_WORKSPACE:-}"
  [ -n "$wsdir" ] && [ -f "$wsdir/workspace.yaml" ] \
    || die "cel review sync: this reviewer's launch names no workspace (CEL_WORKSPACE) - nothing moved"
  local own here top rdir
  own="$(cd -- "$CEL_REVIEW_CHECKOUT" 2>/dev/null && pwd -P)" \
    || die "cel review sync: your checkout $CEL_REVIEW_CHECKOUT is gone - nothing moved"
  _reviewer_entry_lost "$own" \
    && die "cel review sync: $own lost its git worktree entry - the record its .git names is gone. Its folder and files are kept and nothing moved; a lost entry is reported, not rebuilt"
  top="$(git rev-parse --show-toplevel 2>/dev/null)" && here="$(cd -- "$top" 2>/dev/null && pwd -P)" \
    || die "cel review sync: $PWD is not in a checkout - run it in your own, $own; nothing moved"
  [ "$here" = "$own" ] \
    || die "cel review sync: $here is not your checkout - a reviewer moves only its own, $own; nothing moved"
  rdir="$(cd -- "$(_run_review_dir)" 2>/dev/null && pwd -P)" \
    || die "cel review sync: the review directory $(_run_review_dir) is unreadable - nothing moved"
  case "$own" in "$rdir"/*) ;; *) die "cel review sync: $own is not a review checkout under $rdir - nothing moved" ;; esac
  local name="${own##*/}" repo pr
  [[ "$name" =~ ^(.+)-pr-([0-9]+)(-(review|qa)-[A-Za-z0-9_-]+)?(\.round\.[A-Za-z0-9]+)?$ ]] \
    || die "cel review sync: $own is not named for a PR (<repo>-pr-<n>) - nothing moved"
  repo="${BASH_REMATCH[1]}" pr="${BASH_REMATCH[2]}"
  local clone="$wsdir/repos/$repo" ours theirs
  ours="$(git -C "$own" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && theirs="$(git -C "$clone" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && [ "$(cd -- "$ours" && pwd -P)" = "$(cd -- "$theirs" && pwd -P)" ] \
    || die "cel review sync: $own is not a checkout of $clone - nothing moved"
  # Work in the tree is the reviewer's, and a checkout that carries it is not
  # the PR's head: refused, with what is there.
  local dirty
  dirty="$(git -C "$own" status --porcelain 2>/dev/null)" \
    || die "cel review sync: cannot read the state of $own - nothing moved"
  if [ -n "$dirty" ]; then
    printf '%s\n' "$dirty" | head -n 10 >&2
    die "cel review sync: $own has uncommitted changes (above) - nothing moved; remove what you added or changed there, then run it again"
  fi
  local facts head was
  facts="$(_run_reviewer_pr_facts "$wsdir" "$repo" "$pr")" \
    || die "cel review sync: cannot read $repo#$pr from its forge - nothing moved"
  head="${facts%%$'\t'*}"
  [[ "$head" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] \
    || die "cel review sync: the forge's head for $repo#$pr is not a full commit id ('$head') - nothing moved"
  was="$(git -C "$own" rev-parse HEAD 2>/dev/null)" || was=""
  # pull/<n>/head, as at launch: a fork's branch is not in origin at all.
  git -C "$own" fetch -q origin "pull/$pr/head" 2>/dev/null || true
  git -C "$own" cat-file -e "$head^{commit}" 2>/dev/null \
    || die "cel review sync: $head, the head of $repo#$pr, did not arrive from origin (pull/$pr/head) - nothing moved"
  if [ "$was" != "$head" ]; then
    git -C "$own" switch -q --detach "$head" 2>/dev/null \
      || die "cel review sync: could not check out $head in $own - git refused; the checkout is where it was"
  fi
  [ "$(git -C "$own" rev-parse HEAD 2>/dev/null)" = "$head" ] \
    || die "cel review sync: $own is not at $head after the checkout"
  if [ "$was" = "$head" ]; then
    printf 'cel review sync: %s#%s head %s - %s was already there\n' "$repo" "$pr" "$head" "$own"
  else
    printf 'cel review sync: %s#%s head %s - %s moved from %s; review this head and record it with --head %s\n' \
      "$repo" "$pr" "$head" "$own" "${was:0:12}" "$head"
  fi
}
