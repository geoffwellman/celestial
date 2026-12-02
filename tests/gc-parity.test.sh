# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/registry.sh"
source "$CEL_ROOT/lib/run.sh"   # reviewers_record: the reviewer pass's row
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

# PARITY OF THE RUST `cel gc` WITH THE BASH ONE IT REPLACED (phase R1). The
# last commit whose `cel gc` was bash is checked out beside this one. One
# fixture is built and saved; each side starts from that same saved tree and
# runs the same sequence:
#   cold   --reap 12 --dry-run with no keep cache
#   warm   the same again, reading the cache it wrote
#   mixed  a warm run on the cache the OTHER side wrote
#   moved  a warm run after: a cached head moved, a PR flipped to MERGED, an
#          entry expired, the forge listing showing a branch updated now
#   blind  a warm run whose forge listing fails
#   real   one sweep without --dry-run
# and each run's stdout, stderr, exit status, keep cache (entries' read times
# as "<clock>") and cel doctor's summary (less its clock) must be the same
# on both sides; the real run's removals (herdr's and git's) too.
#
# The fixture's rows: managed herdr worktrees landed and busy; herdr orphans
# unlanded, containing another worktree (claimed), symlinked, with an
# unidentified agent in it, and one that a process enters mid-sweep (the live
# recheck); solo worktrees merged at their exact head and with no PR; and a
# clone outside the workspace with worktrees landed, open, closed and dirty,
# owner-held, follow-main (detached and on a local-* branch), detached, locked,
# occupied by a pane, with a live process, behind a forge that fails
# (UNKNOWN), and stale records due, younger than the grace (listed after a
# real prune) and whose parent is gone; a recorded reviewer and a review
# checkout. Only herdr and the forge (gh) are stubbed; /proc is the real one.
# Not here: Samba and unreadable-cwd vetoes, which need another user's
# processes - the shared rule is cargo-tested (cel-gc procs.rs) and the share
# reader stays bash (tests/gc.test.sh).
# Retire this file when gc's rules change on purpose: it pins the port, not
# the rules.
GC_PARITY_BASE=57428a9b4e164887c8be50d414a09bfa6d5d6fe9

_gp_fixture() {
  T="$(mktemp -d)"
  local fx="$T/fx"
  export HOME="$fx/home" CEL_REGISTRY="$fx/registry.yaml" XDG_DATA_HOME="$fx/data" XDG_STATE_HOME="$fx/state" \
    CEL_REVIEW_DIR="$fx/reviews" CEL_REVIEWERS_STATE="$fx/reviewers.json" CEL_REX_STATE="$fx/rex"
  rt_fixture_install
  local ws="$fx/workspace" clone="$fx/code/widget" sib="$fx/code/widget-wt" wt="$fx/home/.herdr/worktrees/widget"
  mkdir -p "$ws/repos" "$clone" "$sib" "$wt" "$HOME/orca/workspaces/widget" "$fx/reviews" "$T/bin"
  git -C "$clone" init -q -b main
  git -C "$clone" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$clone" update-ref refs/remotes/origin/main HEAD
  git -C "$clone" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  printf 'name: demo\nrepos:\n  - name: widget\n    url: git@github.com:someone/widget.git\n' > "$ws/workspace.yaml"
  ln -s "$clone" "$ws/repos/widget"
  registry_add demo "$ws" ""
  _gp_wt() { git -C "$clone" worktree add -q "$@"; }
  # herdr's
  _gp_wt -b merged-a "$wt/merged-a"
  _gp_wt -b open-b "$wt/open-b"
  _gp_wt -b none-c "$wt/none-c"
  git -C "$wt/none-c" -c user.email=t@t -c user.name=t commit -q --allow-empty -m unlanded
  _gp_wt -b merged-outer "$wt/merged-outer"
  _gp_wt -b merged-inner "$wt/merged-outer/inner"
  mkdir -p "$fx/plain"; ln -s "$fx/plain" "$wt/linked"
  _gp_wt -b merged-unid "$wt/merged-unid"
  _gp_wt -b merged-late "$wt/merged-late"
  # solo
  mkdir -p "$ws/.cel/solo/widget"
  _gp_wt -b merged-solo "$ws/.cel/solo/widget/merged-solo"
  _gp_wt -b none-solo "$ws/.cel/solo/widget/none-solo"
  # the outside clone's
  _gp_wt -b merged-d "$sib/merged-d"
  _gp_wt -b open-e "$sib/open-e"
  _gp_wt -b open-e2 "$sib/open-e2"
  _gp_wt -b closed-f "$sib/closed-f"
  printf 'dirty\n' > "$sib/closed-f/wip.txt"
  _gp_wt -b owned "$HOME/orca/workspaces/widget/Widget"
  _gp_wt --detach "$sib/local-0123456789ab"
  _gp_wt -b local-fm "$sib/local-fm"
  _gp_wt --detach "$sib/detached-g"
  _gp_wt -b merged-locked "$sib/merged-locked"
  git -C "$clone" worktree lock "$sib/merged-locked"
  _gp_wt -b merged-occ "$sib/merged-occ"
  _gp_wt -b merged-live "$sib/merged-live"
  _gp_wt -b unknown-u "$sib/unknown-u"
  _gp_wt -b gone "$sib/gone"
  _gp_wt -b young "$sib/young"
  mkdir -p "$fx/elsewhere"
  _gp_wt -b orphaned "$fx/elsewhere/orphaned"
  rm -rf "$sib/gone" "$sib/young" "$fx/elsewhere"
  # gone is past the prune grace; young and orphaned (whose parent is gone
  # too) are inside it - a due record whose parent is missing would hold them all
  touch -d '30 days ago' "$clone/.git/worktrees/gone/index" "$clone/.git/worktrees/gone/gitdir"
  # a review checkout and a recorded reviewer
  git -C "$clone" worktree add -q --detach "$fx/reviews/widget-pr-71" HEAD
  reviewers_record "$ws" widget 72 w9:p9 widget-pr-72-review
  export GP_FX="$fx" GP_WT="$wt" GP_SIB="$sib" GP_CLONE="$clone" GP_PIDS="$T/pids" GP_SINK="$T/sink" \
    GP_FEED="" GP_FEED_FAIL="" GP_FLIP=""
  # Two managed workspaces: merged-a settled, open-b working. A pane stands in
  # merged-occ; an agent sits in merged-unid that herdr cannot describe.
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2 $3 $4" in
  "workspace list  ") printf '{"result":{"workspaces":[{"workspace_id":"w1"},{"workspace_id":"w2"}]}}';;
  "pane list --workspace w1") jq -n --arg w "$GP_WT/merged-a" '{result:{panes:[{pane_id:"w1:p1",cwd:$w,agent_status:"idle"}]}}';;
  "pane list --workspace w2") jq -n --arg w "$GP_WT/open-b" '{result:{panes:[{pane_id:"w2:p1",cwd:$w,agent_status:"working"}]}}';;
  "pane list  ") jq -n --arg o "$GP_SIB/merged-occ" '{result:{panes:[{pane_id:"w3:p1",cwd:$o,agent:"x"}]}}';;
  "agent list  ") jq -n --arg u "$GP_WT/merged-unid" '{result:{agents:[{pane_id:"w4:p1",cwd:$u,agent_status:"idle",name:"u"}]}}';;
  "worktree remove --workspace "*) printf 'herdr remove %s\n' "$4" >> "$GP_SINK";;
  *) exit 1;;
esac
SH
  # Every PR by its branch's prefix, at the branch's exact head; none-* has
  # none; unknown-* cannot be asked; GP_FLIP names one branch now MERGED. The
  # first look at merged-late starts a process in it (the live recheck).
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "pr list")
    b="$4" s=""
    case "$b" in merged-*) s=MERGED;; open-*) s=OPEN;; closed-*) s=CLOSED;; unknown-*) exit 1;; esac
    [ "$b" != "$GP_FLIP" ] || s=MERGED
    if [ "$b" = merged-late ] && ! [ -s "$GP_PIDS.late" ]; then
      # every descriptor past 2 closed: the bash gc's registry lock reaches
      # what its gh starts, and a sleep holding it would skip the next sweep
      (cd "$GP_WT/merged-late" || exit
       for f in /proc/$BASHPID/fd/*; do n="${f##*/}"; [ "$n" -le 2 ] || eval "exec $n>&-"; done
       exec sleep 600) >/dev/null 2>&1 &
      printf '%s\n' "$!" > "$GP_PIDS.late"
    fi
    [ -n "$s" ] || { echo '[]'; exit 0; }
    jq -n --arg s "$s" --arg h "$(git -C "$GP_CLONE" rev-parse "refs/heads/$b")" \
      '[{state:$s,headRefOid:$h,updatedAt:"2026-01-01T00:00:00Z"}]';;
  "pr view") jq -n --arg h "$(git rev-parse HEAD)" '{state:"MERGED",headRefOid:$h}';;
  "api graphql") [ -z "$GP_FEED_FAIL" ] || exit 1; [ -z "$GP_FEED" ] || printf '%s\n' "$GP_FEED";;
  *) exit 1;;
esac
SH
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  export PATH="$T/bin:$PATH"
  tar -C "$T" -cf "$T/fx.tar" fx
  # The bash gc, as it last was, beside this checkout; its tests/run.sh is
  # this runner, so its seams trust the stubs exactly as this checkout's do.
  git -C "$CEL_ROOT" cat-file -e "$GC_PARITY_BASE^{commit}" 2>/dev/null \
    || git -C "$CEL_ROOT" fetch -q origin "$GC_PARITY_BASE" 2>/dev/null || true
  mkdir -p "$T/old"
  git -C "$CEL_ROOT" archive "$GC_PARITY_BASE" | tar -x -C "$T/old" || return 1
  ln -sf "$CEL_ROOT/tests/run.sh" "$T/old/tests/run.sh"
}

_gp_kill() {
  local p
  for p in $(cat "$GP_PIDS" "$GP_PIDS.late" 2>/dev/null); do kill "$p" 2>/dev/null; done
  rm -f "$GP_PIDS" "$GP_PIDS.late"
}
_gp_teardown() { _gp_kill; rm -rf "$T"; }

# Back to the saved fixture, with a process standing in merged-live.
_gp_restore() {
  _gp_kill
  rm -rf "$GP_FX" && tar -C "$T" -xf "$T/fx.tar" && : > "$GP_SINK"
  (cd "$GP_SIB/merged-live" && exec sleep 600) >/dev/null 2>&1 &
  printf '%s\n' "$!" > "$GP_PIDS"
}

# One sweep into <out dir>: stdout, stderr, status, the keep cache and doctor's
# summary, and what was removed.
_gp_sweep() { # <cel> <out dir> [gc args...]
  local cel="$1" o="$2"; shift 2
  mkdir -p "$o"
  "$cel" gc --reap 12 "$@" >"$o/out" 2>"$o/err"
  printf '%s\n' "$?" > "$o/rc"
  jq -S '.rows |= map_values(.at |= if test("^[0-9]+$") then "<clock>" else . end)' \
    "$XDG_STATE_HOME/cel/gc-cache.json" > "$o/cache" 2>/dev/null
  jq -S 'del(.at)' "$XDG_STATE_HOME/cel/gc-kept.json" > "$o/kept" 2>/dev/null
  { cat "$GP_SINK"; git -C "$GP_CLONE" worktree list --porcelain | grep '^worktree '; } > "$o/left"
}

# The moved run's changes: a cached head moved, a PR flipped, an entry expired,
# a branch the listing shows updated now.
_gp_move() {
  # the same commit on both sides: a fixed clock
  GIT_AUTHOR_DATE=@1700000000 GIT_COMMITTER_DATE=@1700000000 \
    git -C "$GP_SIB/open-e" -c user.email=t@t -c user.name=t commit -q --allow-empty -m moved
  local f="$XDG_STATE_HOME/cel/gc-cache.json" k tmp
  k="$(jq -r '.rows | keys[]' "$f" | grep -m1 'none-solo')"
  tmp="$(jq --arg k "$k" --arg at "$((EPOCHSECONDS - 30000))" '.rows[$k].at = $at' "$f")" && printf '%s\n' "$tmp" > "$f"
  export GP_FLIP=open-e2 GP_FEED
  GP_FEED="$(printf 'none-c\t%s\nopen-e2\t%s' "$EPOCHSECONDS" "$EPOCHSECONDS")"
}

_gp_side() { # <cel> <out dir> <the other side's cold cache, or empty>
  local cel="$1" o="$2"
  _gp_restore
  export GP_FLIP="" GP_FEED="" GP_FEED_FAIL=""
  _gp_sweep "$cel" "$o/cold" --dry-run
  cp "$XDG_STATE_HOME/cel/gc-cache.json" "$o/cold.cache.json"
  _gp_sweep "$cel" "$o/warm" --dry-run
  if [ -n "$3" ]; then
    cp "$3" "$XDG_STATE_HOME/cel/gc-cache.json"
    _gp_sweep "$cel" "$o/mixed" --dry-run
  fi
  _gp_move
  _gp_sweep "$cel" "$o/moved" --dry-run
  export GP_FEED_FAIL=1
  _gp_sweep "$cel" "$o/blind" --dry-run
  export GP_FEED_FAIL="" GP_FLIP=""
  _gp_restore
  _gp_sweep "$cel" "$o/real"
}

_gp_same() { # <run>
  local f
  for f in rc out err cache kept left; do
    if ! diff -u "$T/old/r/$1/$f" "$T/new/r/$1/$f" > "$T/diff"; then
      echo "$1: bash and Rust differ in $f:"; cat "$T/diff"; return 1
    fi
  done
}

test_gc_rust_matches_the_bash_on_every_row() {
  _gp_fixture || { _gp_teardown; return 1; }
  _gp_side "$T/old/bin/cel" "$T/old/r" ""
  _gp_side "$CEL_ROOT/bin/cel" "$T/new/r" "$T/old/r/cold.cache.json"
  # the mixed run on the bash side reads the cache the Rust side wrote
  _gp_restore
  export GP_FLIP="" GP_FEED="" GP_FEED_FAIL=""
  _gp_sweep "$T/old/bin/cel" "$T/old/r/discard" --dry-run
  cp "$T/new/r/cold.cache.json" "$XDG_STATE_HOME/cel/gc-cache.json"
  _gp_sweep "$T/old/bin/cel" "$T/old/r/mixed" --dry-run
  local run
  for run in cold warm mixed moved blind real; do _gp_same "$run" || { _gp_teardown; return 1; }; done
  # and every row was reached: each reason, a removal of each kind, the prune
  local o="$T/new/r"
  for want in "kept $GP_WT/merged-outer: claimed" "kept $GP_SIB/merged-locked: claimed" \
      "kept $GP_SIB/merged-occ: claimed" "kept $GP_WT/linked: symlink" "kept $GP_SIB/merged-live: live" \
      "kept $GP_WT/merged-late: live" "kept $GP_WT/merged-unid: unidentified" "kept $GP_SIB/local-fm: follow-main owned" \
      "kept $GP_SIB/unknown-u: open-pr" "would prune stale entry $GP_SIB/gone" "kept $GP_SIB/young: stale" \
      "parent-missing" "would remove w1" "would remove orphan ($GP_SIB/merged-d" "review checkouts"; do
    assert_contains "$(cat "$o/cold/out")" "$want" || { _gp_teardown; return 1; }
  done
  assert_contains "$(cat "$o/real/left")" "herdr remove w1" || { _gp_teardown; return 1; }
  ! grep -qx "worktree $GP_SIB/merged-d" "$o/real/left" || { echo "real run removed nothing"; _gp_teardown; return 1; }
  grep -qx "worktree $GP_SIB/young" "$o/real/left" || { echo "a stale record inside its grace was pruned"; _gp_teardown; return 1; }
  [ "$(jq '.rows | length' "$o/cold/cache")" -gt 0 ] || { echo "nothing cached"; _gp_teardown; return 1; }
  # the flipped PR, re-asked because the listing shows it moved, is landed now
  assert_contains "$(cat "$o/moved/out")" "would remove orphan ($GP_SIB/open-e2" || { _gp_teardown; return 1; }
  _gp_teardown
}
