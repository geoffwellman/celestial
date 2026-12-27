# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/needs.sh"
source "$CEL_ROOT/lib/review.sh"

# A REVIEWER'S CHECKOUT FOLLOWS ITS PR (lib/review.sh). After the author
# pushes fixes, `cel review sync`, run by the reviewer in its own checkout,
# moves that checkout - detached - to exactly the head the forge names. It
# refuses a tree with work in it, any directory but the reviewer's own
# checkout, and anyone who is not a reviewer.

_rs_git() { git -c user.email=fixture@example.invalid -c user.name=Fixture "$@"; }

# $T: a forge repo serving refs/pull/12/head and refs/pull/13/head, the
# workspace's clone of it, and two reviewers' checkouts cut from that clone at
# the first commit, as cel agent start reviewer cuts them. $OLD is that commit, $NEW
# the PR's head after the author pushed.
_rs_setup() {
  T="$(mktemp -d)"
  export CEL_REVIEW_DIR="$T/reviews" CEL_WORKSPACE="$T/ws"
  mkdir -p "$T/forge" "$T/ws/repos" "$CEL_REVIEW_DIR"
  printf 'name: demo\n' > "$T/ws/workspace.yaml"
  _rs_git -C "$T/forge" init -q -b main
  printf 'first\n' > "$T/forge/file.txt"
  _rs_git -C "$T/forge" add file.txt; _rs_git -C "$T/forge" commit -qm first
  OLD="$(git -C "$T/forge" rev-parse HEAD)"
  git -C "$T/forge" update-ref refs/pull/12/head "$OLD"
  git -C "$T/forge" update-ref refs/pull/13/head "$OLD"
  git clone -q "$T/forge" "$T/ws/repos/widget"
  git -C "$T/ws/repos/widget" worktree add -q --detach "$CEL_REVIEW_DIR/widget-pr-12" "$OLD"
  git -C "$T/ws/repos/widget" worktree add -q --detach "$CEL_REVIEW_DIR/widget-pr-13" "$OLD"
  # the author pushes a fix to the PR's branch
  _rs_git -C "$T/forge" switch -q -c fix
  printf 'fixed\n' > "$T/forge/file.txt"
  _rs_git -C "$T/forge" commit -qam fix
  NEW="$(git -C "$T/forge" rev-parse HEAD)"
  git -C "$T/forge" update-ref refs/pull/12/head "$NEW"
  printf '%s' "$NEW" > "$T/head"
  # the forge says what the PR's head is now
  forge_pr_view() { printf '{"head_sha":"%s","base_ref":"main"}' "$(cat "$T/head")"; }
}

_rs_sync() { # <checkout it stands in> <its own checkout> [role] -> review_sync's output; its status
  ( cd "$1" && CEL_ROLE="${3:-reviewer}" CEL_REVIEW_CHECKOUT="$2" review_sync ) 2>&1
}

test_review_sync_moves_the_checkout_to_the_prs_new_head() {
  _rs_setup
  local co="$CEL_REVIEW_DIR/widget-pr-12" out
  out="$(_rs_sync "$co" "$co")" || { echo "refused: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$co" rev-parse HEAD)" "$NEW" || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$co/file.txt")" fixed || { rm -rf "$T"; return 1; }
  # detached: there is no branch to push
  ! git -C "$co" symbolic-ref -q HEAD >/dev/null || { echo "the checkout is on a branch"; rm -rf "$T"; return 1; }
  # it prints the head it moved to
  assert_contains "$out" "$NEW" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "widget#12" || { rm -rf "$T"; return 1; }
  # again, at the head already: nothing to move, and it says so
  out="$(_rs_sync "$co/." "$co")" || { echo "refused at the head: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "already there" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$co" rev-parse HEAD)" "$NEW" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_review_sync_refuses_a_checkout_with_uncommitted_changes() {
  _rs_setup
  local co="$CEL_REVIEW_DIR/widget-pr-12" out
  printf 'a note\n' > "$co/file.txt"
  if out="$(_rs_sync "$co" "$co")"; then echo "moved a modified tree: $out"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "uncommitted changes" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$co" rev-parse HEAD)" "$OLD" || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$co/file.txt")" 'a note' || { rm -rf "$T"; return 1; }
  # an untracked file is work in the tree too
  git -C "$co" checkout -q -- file.txt
  printf 'scratch\n' > "$co/scratch.txt"
  if out="$(_rs_sync "$co" "$co")"; then echo "moved a tree with an untracked file: $out"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "scratch.txt" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$co" rev-parse HEAD)" "$OLD" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_review_sync_refuses_another_reviewers_checkout() {
  _rs_setup
  local mine="$CEL_REVIEW_DIR/widget-pr-12" theirs="$CEL_REVIEW_DIR/widget-pr-13" out
  # standing in another reviewer's checkout
  if out="$(_rs_sync "$theirs" "$mine")"; then echo "moved another reviewer's checkout: $out"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "not your checkout" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$theirs" rev-parse HEAD)" "$OLD" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$mine" rev-parse HEAD)" "$OLD" || { rm -rf "$T"; return 1; }
  # outside any checkout, and in the workspace's own clone
  if out="$(_rs_sync "$T" "$mine")"; then echo "ran outside a checkout: $out"; rm -rf "$T"; return 1; fi
  if out="$(_rs_sync "$T/ws/repos/widget" "$mine")"; then echo "ran in the clone: $out"; rm -rf "$T"; return 1; fi
  assert_eq "$(git -C "$T/ws/repos/widget" rev-parse HEAD)" "$OLD" || { rm -rf "$T"; return 1; }
  # and nobody but a reviewer runs it, in a reviewer's checkout or not
  if out="$(_rs_sync "$mine" "$mine" solo)"; then echo "a solo agent moved a reviewer's checkout: $out"; rm -rf "$T"; return 1; fi
  if out="$( cd "$mine" && CEL_ROLE=reviewer CEL_REVIEW_CHECKOUT='' review_sync 2>&1 )"; then echo "ran with no checkout named: $out"; rm -rf "$T"; return 1; fi
  assert_eq "$(git -C "$mine" rev-parse HEAD)" "$OLD" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# What the forge names must be a full commit id, and it must arrive: a head
# the fetch did not bring is not checked out on trust.
test_review_sync_refuses_a_head_it_cannot_trust() {
  _rs_setup
  local co="$CEL_REVIEW_DIR/widget-pr-12" out h
  for h in "${NEW:0:12}" "zz${NEW:2}"; do
    printf '%s' "$h" > "$T/head"
    if out="$(_rs_sync "$co" "$co")"; then echo "moved to forge head '$h': $out"; rm -rf "$T"; return 1; fi
    assert_contains "$out" "not a full commit id" || { rm -rf "$T"; return 1; }
    assert_eq "$(git -C "$co" rev-parse HEAD)" "$OLD" || { rm -rf "$T"; return 1; }
  done
  # a forge answer with no head at all is no answer
  : > "$T/head"
  if out="$(_rs_sync "$co" "$co")"; then echo "moved with no forge head: $out"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "cannot read widget#12" || { rm -rf "$T"; return 1; }
  # a well-formed head the forge's pull ref does not carry
  printf '%s' 0123456789abcdef0123456789abcdef01234567 > "$T/head"
  if out="$(_rs_sync "$co" "$co")"; then echo "moved to a head that never arrived: $out"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "did not arrive" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$co" rev-parse HEAD)" "$OLD" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A QA agent's checkout is <repo>-pr-<n>-qa-<focus> (reviewer_checkout_path):
# its own QA agent moves it like any reviewer's.
test_review_sync_moves_a_qa_agents_own_checkout() {
  _rs_setup
  local co="$CEL_REVIEW_DIR/widget-pr-12-qa-browser" out
  git -C "$T/ws/repos/widget" worktree add -q --detach "$co" "$OLD"
  out="$(_rs_sync "$co" "$co")" || { echo "refused a QA agent's own checkout: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$co" rev-parse HEAD)" "$NEW" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "widget#12" || { rm -rf "$T"; return 1; }
  # and not the plain reviewer's beside it
  assert_eq "$(git -C "$CEL_REVIEW_DIR/widget-pr-12" rev-parse HEAD)" "$OLD" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CHECKOUT WHOSE GIT ENTRY IS LOST IS NAMED, NOT CALLED "NOT IN A CHECKOUT": its folder still holds the reviewer's files,
# so the sync says what was lost, moves nothing and leaves the folder as it is.
test_review_sync_names_a_checkout_whose_worktree_entry_is_lost_and_moves_nothing() {
  _rs_setup
  local mine="$CEL_REVIEW_DIR/widget-pr-12" out
  rm -rf "$T/ws/repos/widget/.git/worktrees/widget-pr-12"
  if out="$(_rs_sync "$mine" "$mine")"; then echo "moved a checkout whose entry is lost: $out"; rm -rf "$T"; return 1; fi
  assert_contains "$out" "lost its git worktree entry" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$mine/file.txt")" first || { rm -rf "$T"; return 1; }
  [ -f "$mine/.git" ] || { echo "its .git file was removed"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A RELATIVE GIT ENTRY (worktree.useRelativePaths) IS READ AGAINST THE CHECKOUT THAT HOLDS IT, FROM ANY DIRECTORY: its
# .git names the record relative to its own folder, so read from the caller's directory (here /) a healthy checkout
# was called lost, and the sync stopped there before it could move anything. A record that is really gone is still lost.
test_review_sync_reads_a_relative_entry_against_its_checkout_from_any_directory() {
  needs_git_relative_worktrees || return 0
  _rs_setup
  git -C "$T/ws/repos/widget" config worktree.useRelativePaths true
  local mine="$CEL_REVIEW_DIR/widget-pr-14"
  git -C "$T/ws/repos/widget" worktree add -q --detach "$mine" "$OLD" || { rm -rf "$T"; return 1; }
  case "$(sed -n 's/^gitdir: //p' "$mine/.git")" in
    /*) echo "the entry is absolute: this case did not write a relative one"; rm -rf "$T"; return 1 ;;
  esac
  ( cd / && _worktree_entry_lost "$mine" ) && { echo "a healthy relative entry was called lost from /"; rm -rf "$T"; return 1; }
  rm -rf "$T/ws/repos/widget/.git/worktrees/widget-pr-14"
  ( cd / && _worktree_entry_lost "$mine" ) || { echo "a relative entry that is gone was not called lost from /"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
