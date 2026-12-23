# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/registry.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

# THE KEEP CACHE (rust/crates/cel-gc/src/cache.rs): a kept worktree is not
# asked about its PR again while nothing it was judged on changed, and nothing
# is ever removed on the cache's word. Driven through `cel gc` as a user runs
# it: one managed herdr worktree, real git, a stub herdr and a stub gh that
# logs every call; GC_FEED is the clone's PR listing by last update
# ("<branch>\t<epoch>" lines), GC_FEED_FAIL makes it fail.
_gcc_fixture() {
  T="$(mktemp -d)"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" XDG_STATE_HOME="$T/state" XDG_DATA_HOME="$T/data"
  rt_fixture_install
  GC_WS="$T/workspace"; GC_WT="$HOME/.herdr/worktrees/widget/task"
  mkdir -p "$GC_WS/.cel" "$T/repo" "$(dirname "$GC_WT")" "$T/bin"
  git -C "$T/repo" init -q
  git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$T/repo" update-ref refs/remotes/origin/main HEAD
  git -C "$T/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$T/repo" worktree add -q -b task "$GC_WT"
  registry_add demo "$GC_WS" ""
  export GC_PR=OPEN GC_FEED="" GC_FEED_FAIL="" GC_LOG="$T/gh.log" GC_SINK="$T/sink" GC_WT
  : > "$GC_LOG"; : > "$GC_SINK"
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[{"workspace_id":"w1"}]}}';;
  "pane list") jq -n --arg w "$GC_WT" '{result:{panes:[{pane_id:"w1:p1",cwd:$w,agent_status:"idle"}]}}';;
  "pane process-info")
    jq -n --argjson shell "$$" '{result:{process_info:{pane_id:"w1:p1",shell_pid:$shell,foreground_process_group_id:0,foreground_processes:[{pid:0}]}}}';;
  "agent list") printf '{"result":{"agents":[]}}';;
  "worktree remove") printf 'herdr remove\n' >> "$GC_SINK";;
  *) exit 1;;
esac
SH
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s %s\n' "$1" "$2" >> "$GC_LOG"
case "$1 $2" in
  "pr list") jq -n --arg s "$GC_PR" '[{state:$s,updatedAt:"2026-01-01T00:00:00Z"}]';;
  "pr view") jq -n --arg s "$GC_PR" '{state:$s,headRefOid:"not-the-local-head"}';;
  "api graphql")
    [ -z "$GC_FEED_FAIL" ] || exit 1
    while IFS=$'\t' read -r b e; do
      [ -z "$b" ] || jq -nc --arg b "$b" --arg t "$(date -u -d "@$e" +%FT%TZ)" '{headRefName:$b,updatedAt:$t}'
    done <<< "$GC_FEED" | jq -sc '{data:{repository:{pullRequests:{nodes:.}}}}';;
  *) exit 1;;
esac
SH
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  export PATH="$T/bin:$PATH"
}
cmd_gc() { "$CEL_ROOT/bin/cel" gc "$@"; }
_gcc_asked() { grep -c '^pr list' "$GC_LOG" || true; }   # how often the PR state was asked

# A reviewer's shared cargo target (lib/run.sh _run_reviewer_cargo_target, caches.rs): cel gc keeps it while
# its repo has an open review in the reviewer registry, and removes it once no review of the repo is open
# and nothing in it was written for a day.
_gcc_review_target() { # -> rv: an old build folder of repo x, with a lock file in its profile
  export CEL_REVIEWERS_STATE="$T/reviewers.json"
  rv="${XDG_CACHE_HOME:-$HOME/.cache}/cel/target-review-x"
  mkdir -p "$rv/debug/deps"; : >"$rv/debug/deps/libold-1.rlib"
  find "$rv" -exec touch -h -d '30 days ago' {} +
}
test_gc_keeps_a_reviewers_shared_cargo_target_while_its_repo_has_an_open_review() {
  _gcc_fixture
  local rv
  _gcc_review_target
  printf '[{"repo":"x","pane":"p1","pr":12}]\n' >"$CEL_REVIEWERS_STATE"
  cmd_gc >/dev/null 2>&1
  [ -e "$rv/debug/deps/libold-1.rlib" ] || { echo "cel gc removed a target of a repo with an open review"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The removal side (an idle folder goes, and the line says how much) is proven in caches/tests.rs, under a
# fake /proc: the suite runs each test in a pid namespace of its own, where a sweep refuses and says so.

test_gc_cache_hit_skips_the_pr_recheck() {
  _gcc_fixture
  local out
  cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 1 || { rm -rf "$T"; return 1; }
  [ -s "$XDG_STATE_HOME/cel/gc-cache.json" ] || { echo "no cache written"; rm -rf "$T"; return 1; }
  out="$(cmd_gc 2>&1)"
  assert_eq "$(_gcc_asked)" 1 || { echo "a kept worktree with nothing changed was asked about again"; rm -rf "$T"; return 1; }
  # and it is judged exactly as before
  assert_contains "$out" "1 open-pr" || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$GC_SINK")" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_gc_cache_changed_head_or_default_is_rechecked() {
  _gcc_fixture
  cmd_gc >/dev/null 2>&1
  git -C "$GC_WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m more
  cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 2 || { echo "a new HEAD reused the old answer"; rm -rf "$T"; return 1; }
  git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m main-moved
  git -C "$T/repo" update-ref refs/remotes/origin/main HEAD
  cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 3 || { echo "a moved remote default reused the old answer"; rm -rf "$T"; return 1; }
  cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 3 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The working tree is read every sweep: a staged or untracked change moves no
# ref, and the cache must not stand in for it.
test_gc_cache_index_and_tree_changes_are_judged_every_sweep() {
  _gcc_fixture
  export GC_PR=MERGED
  printf 'x' > "$GC_WT/wip.txt"; git -C "$GC_WT" add wip.txt
  local out
  out="$(cmd_gc 2>&1)"
  assert_contains "$out" "1 unlanded" || { rm -rf "$T"; return 1; }
  out="$(cmd_gc 2>&1)"
  assert_contains "$out" "1 unlanded" || { rm -rf "$T"; return 1; }
  assert_eq "$(_gcc_asked)" 1 || { rm -rf "$T"; return 1; }
  # cleaned without a commit: no ref moved, and it is removable now
  git -C "$GC_WT" rm -q --cached wip.txt; rm -f "$GC_WT/wip.txt"
  cmd_gc >/dev/null 2>&1
  assert_eq "$(cat "$GC_SINK")" "herdr remove" || { echo "a cleaned tree stayed kept on the cache's word"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A cached keep becomes a removal only after the PR and tree are read afresh.
test_gc_cache_never_removes_on_the_cache_word() {
  _gcc_fixture
  GC_PR=OPEN
  cmd_gc >/dev/null 2>&1
  # the cache now claims the PR merged - but the forge still says OPEN
  local f="$XDG_STATE_HOME/cel/gc-cache.json" tmp
  tmp="$(jq '.rows[].state = "MERGED"' "$f")" && printf '%s\n' "$tmp" > "$f"
  local out; out="$(cmd_gc 2>&1)"
  assert_eq "$(cat "$GC_SINK")" "" || { echo "removed on a cached MERGED"; rm -rf "$T"; return 1; }
  assert_eq "$(_gcc_asked)" 2 || { echo "the removal path did not re-ask the forge"; rm -rf "$T"; return 1; }
  assert_contains "$out" "1 open-pr" || { rm -rf "$T"; return 1; }
  # and the cache never records a row that went on to the removal checks
  export GC_PR=MERGED
  cmd_gc >/dev/null 2>&1
  assert_eq "$(cat "$GC_SINK")" "herdr remove" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq '.rows | length' "$f")" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A PR that moved, a listing that cannot reach back far enough, or one that
# failed: the forge is asked again.
test_gc_cache_forge_changes_invalidate() {
  _gcc_fixture
  cmd_gc >/dev/null 2>&1
  export GC_FEED="$(printf 'task\t%s' "$EPOCHSECONDS")"
  cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 2 || { echo "an updated PR on the branch reused the old state"; rm -rf "$T"; return 1; }
  export GC_FEED="$(printf 'other\t%s' "$EPOCHSECONDS")"
  cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 2 || { echo "another branch's PR invalidated this one"; rm -rf "$T"; return 1; }
  export GC_FEED="$(for i in $(seq 1 100); do printf 'b%s\t%s\n' "$i" "$EPOCHSECONDS"; done)"
  cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 3 || { echo "a full page that does not reach back was trusted"; rm -rf "$T"; return 1; }
  export GC_FEED="" GC_FEED_FAIL=1
  cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 4 || { echo "a failed listing was trusted"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# An entry older than the maximum age is read afresh whatever else holds.
test_gc_cache_entries_expire() {
  _gcc_fixture
  cmd_gc >/dev/null 2>&1
  CEL_GC_CACHE_MAX_AGE=0 cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 2 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# An entry dated in the future (a clock that stepped back) is no entry: it
# would move "since" past every PR update and never age out.
test_gc_cache_future_dated_entry_is_read_afresh() {
  _gcc_fixture
  cmd_gc >/dev/null 2>&1
  local f="$XDG_STATE_HOME/cel/gc-cache.json" tmp
  tmp="$(jq --arg at "$((EPOCHSECONDS + 259200))" '.rows[].at = $at' "$f")" && printf '%s\n' "$tmp" > "$f"
  cmd_gc >/dev/null 2>&1
  assert_eq "$(_gcc_asked)" 2 || { echo "a future-dated entry was trusted"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
