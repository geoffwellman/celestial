# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/registry.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

# PARITY OF THE RUST `cel gc` WITH THE BASH ONE IT REPLACED (phase R1). The
# last commit whose `cel gc` was bash is checked out beside this one, and both
# sweep the same fixture with --dry-run, cold (no keep cache) and then warm:
# their output, the keep cache they write and the summary cel doctor reads
# must be the same, line for line. The fixture has a managed herdr worktree
# that is landed, one that is busy, an orphan with unlanded work, a solo
# worktree merged at its exact head and one with no PR, and a clone outside
# the workspace with landed, open, owner-held, follow-main, detached and stale
# worktrees. Only the forge (gh) and herdr are stubbed. Retire this file when
# gc's rules change on purpose: it pins the port, not the rules.
GC_PARITY_BASE=57428a9b4e164887c8be50d414a09bfa6d5d6fe9

_gp_fixture() {
  T="$(mktemp -d)"
  export HOME="$T/home" CEL_REGISTRY="$T/registry.yaml" XDG_DATA_HOME="$T/data" \
    CEL_REVIEW_DIR="$T/reviews" CEL_REVIEWERS_STATE="$T/reviewers.json" CEL_REX_STATE="$T/rex"
  rt_fixture_install
  local ws="$T/workspace" clone="$T/code/widget" sib="$T/code/widget-wt" wt="$T/home/.herdr/worktrees/widget" b
  mkdir -p "$ws/repos" "$clone" "$sib" "$wt" "$HOME/orca/workspaces/widget" "$T/bin"
  git -C "$clone" init -q -b main
  git -C "$clone" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$clone" update-ref refs/remotes/origin/main HEAD
  git -C "$clone" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  printf 'name: demo\nrepos:\n  - name: widget\n    url: git@github.com:someone/widget.git\n' > "$ws/workspace.yaml"
  ln -s "$clone" "$ws/repos/widget"
  registry_add demo "$ws" ""
  git -C "$clone" worktree add -q -b merged-a "$wt/merged-a"
  git -C "$clone" worktree add -q -b open-b "$wt/open-b"
  git -C "$clone" worktree add -q -b none-c "$wt/none-c"
  git -C "$wt/none-c" -c user.email=t@t -c user.name=t commit -q --allow-empty -m unlanded
  mkdir -p "$ws/.cel/solo/widget"
  git -C "$clone" worktree add -q -b merged-solo "$ws/.cel/solo/widget/merged-solo"
  git -C "$clone" worktree add -q -b none-solo "$ws/.cel/solo/widget/none-solo"
  git -C "$clone" worktree add -q -b merged-d "$sib/merged-d"
  git -C "$clone" worktree add -q -b open-e "$sib/open-e"
  git -C "$clone" worktree add -q -b closed-f "$sib/closed-f"
  printf 'dirty\n' > "$sib/closed-f/wip.txt"
  git -C "$clone" worktree add -q -b owned "$HOME/orca/workspaces/widget/Widget"
  git -C "$clone" worktree add -q --detach "$sib/local-0123456789ab"
  git -C "$clone" worktree add -q --detach "$sib/detached-g"
  git -C "$clone" worktree add -q -b gone "$sib/gone"
  rm -rf "$sib/gone"
  touch -d '30 days ago' "$clone/.git/worktrees/gone/index" "$clone/.git/worktrees/gone/gitdir"
  export GP_WT="$wt" GP_CLONE="$clone"
  # Two managed workspaces: merged-a settled, open-b working.
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2 $3 $4" in
  "workspace list  ") printf '{"result":{"workspaces":[{"workspace_id":"w1"},{"workspace_id":"w2"}]}}';;
  "pane list --workspace w1") jq -n --arg w "$GP_WT/merged-a" '{result:{panes:[{pane_id:"w1:p1",cwd:$w,agent_status:"idle"}]}}';;
  "pane list --workspace w2") jq -n --arg w "$GP_WT/open-b" '{result:{panes:[{pane_id:"w2:p1",cwd:$w,agent_status:"working"}]}}';;
  "pane list  ") printf '{"result":{"panes":[]}}';;
  "agent list  ") printf '{"result":{"agents":[]}}';;
  *) exit 1;;
esac
SH
  # Every PR by its branch's prefix, at the branch's exact head; none-* has none.
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "pr list")
    b="$4" s=""
    case "$b" in merged-*) s=MERGED;; open-*) s=OPEN;; closed-*) s=CLOSED;; esac
    [ -n "$s" ] || { echo '[]'; exit 0; }
    jq -n --arg s "$s" --arg h "$(git -C "$GP_CLONE" rev-parse "refs/heads/$b")" \
      '[{state:$s,headRefOid:$h,updatedAt:"2026-01-01T00:00:00Z"}]';;
  "pr view") jq -n --arg h "$(git rev-parse HEAD)" '{state:"MERGED",headRefOid:$h}';;
  "api graphql") ;;
  *) exit 1;;
esac
SH
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  export PATH="$T/bin:$PATH"
  # The bash gc, as it last was, beside this checkout; its tests/run.sh is
  # this runner, so its seams trust the stubs exactly as this checkout's do.
  git -C "$CEL_ROOT" cat-file -e "$GC_PARITY_BASE^{commit}" 2>/dev/null \
    || git -C "$CEL_ROOT" fetch -q origin "$GC_PARITY_BASE" 2>/dev/null || true
  mkdir -p "$T/old"
  git -C "$CEL_ROOT" archive "$GC_PARITY_BASE" | tar -x -C "$T/old" || return 1
  ln -sf "$CEL_ROOT/tests/run.sh" "$T/old/tests/run.sh"
}

# One sweep: stdout, stderr, the keep cache (sorted, each entry's read time
# as "<clock>") and doctor's summary (less its clock) into <dir>.
_gp_sweep() { # <cel> <state dir> <out dir>
  mkdir -p "$3"
  XDG_STATE_HOME="$2" "$1" gc --reap 12 --dry-run >"$3/out" 2>"$3/err"
  printf '%s\n' "$?" > "$3/rc"
  jq -S '.rows |= map_values(.at |= if test("^[0-9]+$") then "<clock>" else . end)' \
    "$2/cel/gc-cache.json" > "$3/cache" 2>/dev/null
  jq -S 'del(.at)' "$2/cel/gc-kept.json" > "$3/kept" 2>/dev/null
}

_gp_same() { # <a dir> <b dir> <label>
  local f
  for f in rc out err cache kept; do
    if ! diff -u "$1/$f" "$2/$f" > "$T/diff"; then
      echo "$3: bash and Rust differ in $f:"; cat "$T/diff"; return 1
    fi
  done
}

test_gc_rust_dry_run_matches_the_bash_cold_and_warm() {
  _gp_fixture || { rm -rf "$T"; return 1; }
  _gp_sweep "$T/old/bin/cel" "$T/s-old" "$T/old-1"
  _gp_sweep "$CEL_ROOT/bin/cel" "$T/s-new" "$T/new-1"
  _gp_same "$T/old-1" "$T/new-1" cold || { rm -rf "$T"; return 1; }
  _gp_sweep "$T/old/bin/cel" "$T/s-old" "$T/old-2"
  _gp_sweep "$CEL_ROOT/bin/cel" "$T/s-new" "$T/new-2"
  _gp_same "$T/old-2" "$T/new-2" warm || { rm -rf "$T"; return 1; }
  # and it is a real sweep: something removable, something kept for each reason
  assert_contains "$(cat "$T/new-1/out")" "would remove w1" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/new-1/out")" "would prune stale entry" || { rm -rf "$T"; return 1; }
  [ "$(jq '.rows | length' "$T/new-1/cache")" -gt 0 ] || { echo "nothing cached"; rm -rf "$T"; return 1; }
  # a mixed history: each reads the cache the other wrote
  _gp_sweep "$T/old/bin/cel" "$T/s-new" "$T/old-3"
  _gp_sweep "$CEL_ROOT/bin/cel" "$T/s-old" "$T/new-3"
  _gp_same "$T/old-3" "$T/new-3" mixed || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
