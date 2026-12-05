# shellcheck shell=bash
# Work at risk: what losing a worktree would cost.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/stall.sh"

_srepo() { # a worktree with an origin and a branch
  T="$(mktemp -d)"
  git -C "$T" init -q -b main 2>/dev/null
  git -C "$T" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$T" update-ref refs/remotes/origin/main HEAD
  git -C "$T" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$T" checkout -q -b WG-1-feature
}
test_a_clean_pushed_worktree_has_nothing_at_risk() {
  _srepo
  git -C "$T" update-ref refs/remotes/origin/WG-1-feature HEAD
  assert_eq "$(stall_work_at_risk "$T")" ""
  rm -rf "$T"
}
# A branch never pushed has work only in this checkout.
test_an_unpushed_branch_counts_every_commit_as_at_risk() {
  _srepo
  printf 'x\n' > "$T/a.test.ts"; git -C "$T" add -A
  git -C "$T" -c user.email=t@t -c user.name=t commit -q -m "failing test"
  assert_contains "$(stall_work_at_risk "$T")" "unpushed=1"
  rm -rf "$T"
}
test_uncommitted_files_count_as_at_risk() {
  _srepo
  git -C "$T" update-ref refs/remotes/origin/WG-1-feature HEAD
  printf 'wrapper\n' > "$T/chrome-wrapper.ts"
  assert_contains "$(stall_work_at_risk "$T")" "dirty=1"
  rm -rf "$T"
}
# An agent's report is not work at risk. result.md is written at the end and
# never committed, so counting it made every finished worker look endangered.
test_the_agents_own_report_is_not_work_at_risk() {
  _srepo
  git -C "$T" update-ref refs/remotes/origin/WG-1-feature HEAD
  mkdir -p "$T/.agent"; printf 'done\n' > "$T/.agent/result.md"
  assert_eq "$(stall_work_at_risk "$T")" ""
  printf 'real code\n' > "$T/src.ts"
  assert_contains "$(stall_work_at_risk "$T")" "dirty=1"
  rm -rf "$T"
}
test_a_missing_worktree_has_nothing_at_risk() {
  assert_eq "$(stall_work_at_risk /nonexistent/worktree)" ""
}
