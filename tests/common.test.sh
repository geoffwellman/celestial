# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/needs.sh"

test_expand_leading_tilde() {
  assert_eq "$(expand '~/.claude/skills')" "$HOME/.claude/skills"
}

test_expand_leaves_absolute_paths_alone() {
  assert_eq "$(expand '/opt/skills')" "/opt/skills"
}

test_expand_preserves_spaces() {
  assert_eq "$(expand '~/my skills')" "$HOME/my skills"
}

# Manifest values are data, not executable shell substitutions.
test_expand_does_not_execute_substitutions() {
  assert_eq "$(expand '$(echo pwned)')" '$(echo pwned)'
}

test_expand_does_not_glob() {
  assert_eq "$(expand '/etc/*')" '/etc/*'
}

test_have_finds_a_real_binary() {
  have sh || return 1
}

test_have_rejects_a_missing_binary() {
  assert_fails have definitely-not-a-real-binary-xyz
}

test_cel_root_points_at_the_repo() {
  [ -f "$CEL_ROOT/lib/common.sh" ] || return 1
}

test_repo_default_ref_uses_master_when_symbolic_default_is_absent() {
  local T; T="$(mktemp -d)"
  git -C "$T" init -q
  git -C "$T" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$T" update-ref refs/remotes/origin/master HEAD
  assert_eq "$(repo_default_ref "$T")" origin/master
  rm -rf "$T"
}

test_repo_default_ref_refuses_dangling_authoritative_default() {
  local T; T="$(mktemp -d)"
  git -C "$T" init -q
  git -C "$T" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$T" update-ref refs/remotes/origin/main HEAD
  git -C "$T" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/missing
  assert_fails repo_default_ref "$T"
  rm -rf "$T"
}

# `exec {fd}>file 2>/dev/null` (or `exec 8>file 2>/dev/null`) does not just
# hush the open: an exec with no command makes every redirection permanent, so
# the rest of the process writes stderr to /dev/null. The open is braced -
# `{ exec {fd}>file; } 2>/dev/null` - wherever it is silenced.
# A process substitution (`exec {fd}< <(cmd 2>/dev/null)`) silences only cmd.
test_regression_no_exec_redirect_silences_stderr_for_the_rest_of_the_process() {
  local hits
  hits="$(cd "$CEL_ROOT" && git ls-files -z lib bin core tools tests/lib \
    | xargs -0 grep -nE '(^|[^{] )exec +(\{[A-Za-z_][A-Za-z0-9_]*\}|[0-9]+)[<>]+[^;&|]* 2>/dev/null' 2>/dev/null \
    | grep -vE '^[^:]+\.(md|json|css|html|mjs|js|py):|[<>]\(' || true)"
  assert_eq "$hits" ""
}

# A FIXED PATH'S STALE RECORD IS CLEARED BY ITS EXACT PATH, WHICH GIT RESOLVES ITSELF: the folder is gone, the checkout
# was made through a symlink, or the repo writes relative records (worktree.useRelativePaths). A checkout whose folder is
# still there, or whose parent is gone (an unmounted disk comes back with its checkout), keeps its record, and so does
# every record at another path.
_wr_setup() { # -> $T: a repo at $T/repos/widget with one commit, $T/real and $T/link -> $T/real; $WR_HEAD its commit
  T="$(mktemp -d)"
  mkdir -p "$T/real" "$T/repos"
  ln -s "$T/real" "$T/link"
  git init -q "$T/repos/widget"
  git -C "$T/repos/widget" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  WR_HEAD="$(git -C "$T/repos/widget" rev-parse HEAD)"
}
_wr_records() { git -C "$T/repos/widget" worktree list --porcelain | grep -c '^worktree '; }

test_worktree_record_drop_clears_a_record_found_through_a_symlink() {
  _wr_setup
  git -C "$T/repos/widget" worktree add -q --detach "$T/link/wt" "$WR_HEAD" || { rm -rf "$T"; return 1; }
  rm -rf "$T/real/wt"
  _worktree_record_drop "$T/repos/widget" "$T/link/wt"
  assert_eq "$(_wr_records)" 1 || { echo "the symlinked spelling left its record"; rm -rf "$T"; return 1; }
  git -C "$T/repos/widget" worktree add -q --detach "$T/real/wt" "$WR_HEAD" \
    || { echo "the path cannot be checked out again"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_worktree_record_drop_clears_a_record_written_with_relative_paths() {
  needs_git_relative_worktrees || return 0
  _wr_setup
  git -C "$T/repos/widget" config worktree.useRelativePaths true
  git -C "$T/repos/widget" worktree add -q --detach "$T/real/wt" "$WR_HEAD" || { rm -rf "$T"; return 1; }
  case "$(cat "$T/repos/widget/.git/worktrees/wt/gitdir")" in
    /*) echo "the record is absolute: this case did not write a relative one"; rm -rf "$T"; return 1 ;;
  esac
  rm -rf "$T/real/wt"
  _worktree_record_drop "$T/repos/widget" "$T/real/wt"
  assert_eq "$(_wr_records)" 1 || { echo "a relative record was left"; rm -rf "$T"; return 1; }
  git -C "$T/repos/widget" worktree add -q --detach "$T/real/wt" "$WR_HEAD" \
    || { echo "the path cannot be checked out again"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The stale record goes and a live checkout at another path, out of view while the clear runs, keeps its entry.
test_worktree_record_drop_clears_only_its_own_stale_record() {
  _wr_setup
  git -C "$T/repos/widget" worktree add -q --detach "$T/real/gone" "$WR_HEAD" || { rm -rf "$T"; return 1; }
  git -C "$T/repos/widget" worktree add -q --detach "$T/real/live" "$WR_HEAD" || { rm -rf "$T"; return 1; }
  rm -rf "$T/real/gone"; mv "$T/real/live" "$T/real/live.out-of-view"
  _worktree_record_drop "$T/repos/widget" "$T/real/gone"
  mv "$T/real/live.out-of-view" "$T/real/live"
  assert_eq "$(_wr_records)" 2 || { echo "the stale record was not cleared, or another record went"; rm -rf "$T"; return 1; }
  git -C "$T/real/live" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "clearing one record deregistered a live checkout at another path"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_worktree_record_drop_keeps_the_record_of_a_folder_that_is_there() {
  _wr_setup
  git -C "$T/repos/widget" worktree add -q --detach "$T/real/wt" "$WR_HEAD" || { rm -rf "$T"; return 1; }
  _worktree_record_drop "$T/repos/widget" "$T/real/wt"
  _worktree_record_drop "$T/repos/widget" "$T/link/wt"
  assert_eq "$(_wr_records)" 2 || { echo "a record whose folder is there was cleared"; rm -rf "$T"; return 1; }
  git -C "$T/real/wt" rev-parse --git-dir >/dev/null 2>&1 || { echo "the checkout lost its entry"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_worktree_record_drop_keeps_the_record_of_a_folder_whose_parent_is_gone() {
  _wr_setup
  mkdir -p "$T/real/disk"
  git -C "$T/repos/widget" worktree add -q --detach "$T/real/disk/wt" "$WR_HEAD" || { rm -rf "$T"; return 1; }
  rm -rf "$T/real/disk"
  _worktree_record_drop "$T/repos/widget" "$T/real/disk/wt"
  assert_eq "$(_wr_records)" 2 || { echo "a record whose parent is gone was cleared"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
