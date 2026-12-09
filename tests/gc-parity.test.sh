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
#
# THE PASSES (test_gc_passes_rust_matches_the_bridged_bash): the same
# mechanics against GC_PASSES_PARITY_BASE, the last commit whose reviewer,
# review-checkout and empty-pane passes were bridged bash - cold and warm dry
# runs, a real one, and a real one while another process holds the reviewer
# launch lock - comparing as well each pass's state files (reviewers.json,
# gc-reviewer-unknown/-retire/-stop.json, gc-idle-stop-last.txt,
# gc-review-checkouts.json; their wall-clock fields as "<clock>") and what
# was closed or removed. Rows: herdr reviewers idle on a MERGED PR, working
# on a CLOSED one, finished (approved verdict for the head) past and inside
# the stop window, a gone row, an unrecorded live one, one whose PR cannot be
# read; review checkouts merged long ago, recent, with a recorded reviewer,
# a pane in it, a live process in it, dirty, behind a failing forge, and the
# launch lock busy; empty panes clean, labelled, with a child, dirty, outside
# the worktrees and Rex's; and a repo whose batched query and per-call
# lookups both fail. Each row's expected decision is asserted too (the want
# list), so the comparison is proven to have reached every row.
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
  # its one remote, on GitHub: the Rust side asks its PRs in one batched query
  git -C "$clone" remote add origin git@github.com:someone/widget.git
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
  # first look at merged-late starts a process in it (the live recheck). The
  # Rust side's one batched `api graphql` answers each listing and PR the
  # same way (an unknown-* listing null, so it is asked again per branch);
  # every call is logged to GP_GHLOG.
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1 $2" >> "${GP_GHLOG:-/dev/null}"
_state() { # <branch> -> state, "" for none; fails for unknown-*
  local s=""
  case "$1" in merged-*) s=MERGED;; open-*) s=OPEN;; closed-*) s=CLOSED;; unknown-*) return 1;; esac
  [ "$1" != "$GP_FLIP" ] || s=MERGED
  if [ "$1" = merged-late ] && ! [ -s "$GP_PIDS.late" ]; then
    # every descriptor past 2 closed: the bash gc's registry lock reaches
    # what its gh starts, and a sleep holding it would skip the next sweep
    (cd "$GP_WT/merged-late" || exit
     for f in /proc/$BASHPID/fd/*; do n="${f##*/}"; [ "$n" -le 2 ] || eval "exec $n>&-"; done
     exec sleep 600) >/dev/null 2>&1 &
    printf '%s\n' "$!" > "$GP_PIDS.late"
  fi
  printf '%s' "$s"
}
_nodes() { # <branch> -> the listing's nodes
  local s; s="$(_state "$1")" || return 1
  [ -n "$s" ] || { echo '[]'; return 0; }
  jq -nc --arg s "$s" --arg h "$(git -C "$GP_CLONE" rev-parse "refs/heads/$1")" \
    '[{state:$s,headRefOid:$h,updatedAt:"2026-01-01T00:00:00Z"}]'
}
_feed() { # the feed's nodes, from GP_FEED's "<branch>\t<epoch>" lines
  local b e
  while IFS=$'\t' read -r b e; do
    [ -n "$b" ] || continue
    jq -nc --arg b "$b" --arg t "$(date -u -d "@$e" +%FT%TZ)" '{headRefName:$b,updatedAt:$t}'
  done <<< "$GP_FEED" | jq -sc .
}
case "$1 $2" in
  "pr list") _nodes "$4" || exit 1;;
  "pr view") jq -n --arg h "$(git rev-parse HEAD)" '{state:"MERGED",headRefOid:$h}';;
  "api graphql")
    [ -z "$GP_FEED_FAIL" ] || exit 1
    case " $* " in
      *" --jq "*) [ -z "$GP_FEED" ] || printf '%s\n' "$GP_FEED"; exit 0;;
      *'repository(owner: $owner'*) _feed | jq -c '{data:{repository:{pullRequests:{nodes:.}}}}'; exit 0;;
    esac
    q="${*##*query=}" out='{}' rc=0
    while read -r a kind arg; do
      case "$kind" in
        feed) v="$(_feed | jq -c '{nodes:.}')" ;;
        head) if n="$(_nodes "$arg")"; then v="$(jq -nc --argjson n "$n" '{nodes:$n}')"; else v=null rc=1; fi ;;
        pr) v="$(jq -nc --arg h "$(git rev-parse HEAD)" '{state:"MERGED",headRefOid:$h,closedAt:null,mergedAt:null,number:null,url:null}')" ;;
      esac
      out="$(jq -c --arg a "$a" --argjson v "$v" '.[$a] = $v' <<< "$out")"
    done < <(grep -oE 'a[0-9]+: pullRequests?\((first|headRefName: "[^"]*"|number: [0-9]+)' <<< "$q" \
      | sed -E 's/^(a[0-9]+): pullRequests\(first$/\1 feed/; s/^(a[0-9]+): pullRequests\(headRefName: "(.*)"$/\1 head \2/; s/^(a[0-9]+): pullRequest\(number: (.*)$/\1 pr \2/')
    # one repository here: every alias answered under each repository alias
    jq -nc --argjson o "$out" --args '{data: (reduce $ARGS.positional[] as $r ({}; .[$r] = $o))}' \
      $(grep -oE 'r[0-9]+: repository' <<< "$q" | cut -d: -f1)
    exit "$rc";;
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
  : > "$o/gh"
  GP_GHLOG="$o/gh" "$cel" gc --reap 12 "$@" >"$o/out" 2>"$o/err"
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
  # the Rust side asked the forge in one batched query, not per worktree
  local warm_new warm_old
  warm_new="$(wc -l < "$o/warm/gh")" warm_old="$(wc -l < "$T/old/r/warm/gh")"
  echo "gh processes on a warm dry run: bash $warm_old, Rust $warm_new"
  [ "$warm_new" -lt "$warm_old" ] || { echo "the Rust side did not batch its forge calls"; _gp_teardown; return 1; }
  # only the listing the batch could not answer (unknown-u) is asked alone
  [ "$(grep -cx 'pr list' "$o/cold/gh")" -le 1 ] \
    || { echo "worktree PRs asked one by one:"; cat "$o/cold/gh"; _gp_teardown; return 1; }
  _gp_teardown
}

# ── the passes ───────────────────────────────────────────────────────────────
GC_PASSES_PARITY_BASE=0fc590d19a66a0dfdcd20b4a495895bdc0801fc6

_gpp_fixture() {
  T="$(mktemp -d)"
  local fx="$T/fx" ws clone gclone rv wt h c
  export HOME="$fx/home" CEL_REGISTRY="$fx/registry.yaml" XDG_DATA_HOME="$fx/data" XDG_STATE_HOME="$fx/state" \
    CEL_REVIEW_DIR="$fx/reviews" CEL_REVIEWERS_STATE="$fx/reviewers.json" CEL_REX_STATE="$fx/rex" \
    CEL_GC_LAUNCH_LOCK_WAIT=1 CEL_GC_REVIEWER_STOP_MIN=30 CEL_GC_REVIEWER_STOP_PRESSURE_MIN=30
  rt_fixture_install
  ws="$fx/workspace" clone="$fx/code/widget" gclone="$fx/code/gadget" rv="$fx/reviews" wt="$fx/home/.herdr/worktrees"
  mkdir -p "$ws/repos" "$ws/.cel" "$rv" "$fx/rex" "$wt/idle" "$wt/gadget" "$T/bin" "$fx/state/cel"
  for c in "$clone" "$gclone"; do
    mkdir -p "$c"
    git -C "$c" init -q -b main
    GIT_AUTHOR_DATE=@1700000000 GIT_COMMITTER_DATE=@1700000000 \
      git -C "$c" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
    git -C "$c" update-ref refs/remotes/origin/main HEAD
    git -C "$c" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    git -C "$c" remote add origin "git@github.com:someone/${c##*/}.git"
  done
  h="$(git -C "$clone" rev-parse HEAD)"
  printf 'name: demo\nrepos:\n  - name: widget\n    url: git@github.com:someone/widget.git\n  - name: gadget\n    url: git@github.com:someone/gadget.git\n' > "$ws/workspace.yaml"
  ln -s "$clone" "$ws/repos/widget"; ln -s "$gclone" "$ws/repos/gadget"
  registry_add demo "$ws" ""
  # review checkouts, oldest first in this order
  local n i=0
  for n in 71 73 75 76 77 78 81 82 83 84 86; do
    git -C "$clone" worktree add -q --detach "$rv/widget-pr-$n" "$h"
    touch -d "@$((1700000000 + i))" "$rv/widget-pr-$n"; i=$((i + 1))
  done
  git -C "$gclone" worktree add -q --detach "$rv/gadget-pr-92" HEAD
  printf 'mine\n' > "$rv/widget-pr-78/notes.txt"
  # the empty panes' checkouts, and the failing repo's worktree
  git -C "$clone" worktree add -q -b idle-clean "$wt/idle/clean"
  git -C "$clone" worktree add -q -b idle-busy "$wt/idle/busy"
  git -C "$clone" worktree add -q -b idle-dirty "$wt/idle/dirty"
  printf 'x\n' > "$wt/idle/dirty/wip.txt"
  git -C "$gclone" worktree add -q -b merged-g "$wt/gadget/merged-g"
  # a clone whose only remote is on a host gh does not know (a Forgejo one):
  # gh refuses it, so its PR is UNKNOWN - and the Rust side knows without asking
  mkdir -p "$fx/code/tool" "$wt/tool"
  git -C "$fx/code/tool" init -q -b main
  git -C "$fx/code/tool" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$fx/code/tool" update-ref refs/remotes/origin/main HEAD
  git -C "$fx/code/tool" remote add origin git@forgejo.example:geoff/tool.git
  git -C "$fx/code/tool" worktree add -q -b merged-t "$wt/tool/merged-t"
  # reviewers: recorded rows (85's pane w5:p9 is gone from the roster)
  reviewers_record "$ws" widget 81 w5:p1 widget-pr-81-review "$rv/widget-pr-81" "$ws/repos/widget"
  reviewers_record "$ws" widget 82 w5:p2 widget-pr-82-review "$rv/widget-pr-82" "$ws/repos/widget"
  reviewers_record "$ws" widget 83 w5:p3 widget-pr-83-review "$rv/widget-pr-83" "$ws/repos/widget"
  reviewers_record "$ws" widget 84 w5:p4 widget-pr-84-review "$rv/widget-pr-84" "$ws/repos/widget"
  reviewers_record "$ws" widget 85 w5:p9 widget-pr-85-review "" "$ws/repos/widget"
  reviewers_record "$ws" gadget 91 w5:p7 gadget-pr-91-review "" "$ws/repos/gadget"
  # 83 and 84 approved at the head; 83's quiet clock started two hours ago
  jq -n --arg h "$h" '{"widget#83":{verdict:"approved",head:$h},"widget#84":{verdict:"approved",head:$h}}' > "$ws/.cel/solo-reviews.json"
  export GPP_NOW="$EPOCHSECONDS"
  export CEL_GC_NOW="$GPP_NOW"
  jq -n --arg k "w5:p3@$h" --argjson t "$((GPP_NOW - 7200))" '{($k): $t}' > "$fx/state/cel/gc-reviewer-stop.json"
  # A PR closed long ago is 700 days and half a day before now: the bash and
  # Rust passes read the clock seconds apart, and "Nd ago" must be the same
  # number for both - a fixed date flipped a day between them at midnight UTC.
  export GPP_FX="$fx" GPP_HEAD="$h" GPP_RV="$rv" GPP_WT="$wt" GPP_PIDS="$T/pids" GPP_SINK="$T/sink" \
    GPP_RECENT="$(date -u -d "@$((GPP_NOW - 3600))" +%FT%TZ)" \
    GPP_OLD="$(date -u -d "@$((GPP_NOW - 700 * 86400 - 43200))" +%FT%TZ)"
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[]}}';;
  "agent list")
    jq -n --arg rv "$GPP_RV" '{result:{agents:[
      {pane_id:"w5:p1",name:"widget-pr-81-review",cwd:"\($rv)/widget-pr-81",agent_status:"idle"},
      {pane_id:"w5:p2",name:"widget-pr-82-review",cwd:"\($rv)/widget-pr-82",agent_status:"working"},
      {pane_id:"w5:p3",name:"widget-pr-83-review",cwd:"\($rv)/widget-pr-83",agent_status:"idle"},
      {pane_id:"w5:p4",name:"widget-pr-84-review",cwd:"\($rv)/widget-pr-84",agent_status:"idle"},
      {pane_id:"w5:p6",name:"widget-pr-86-review",cwd:"\($rv)/widget-pr-86",agent_status:"idle"},
      {pane_id:"w5:p7",name:"gadget-pr-91-review",cwd:"\($rv)/gadget-pr-91",agent_status:"idle"},
      {pane_id:"w6:p1",name:"helper",cwd:"\($rv)/widget-pr-75",agent_status:"working"}]}}';;
  "pane list")
    [ "$3" = "" ] || { printf '{"result":{"panes":[]}}'; exit 0; }
    jq -n --arg w "$GPP_WT" --arg h "$HOME" '{result:{panes:[
      {pane_id:"i1",cwd:"\($w)/idle/clean"},
      {pane_id:"i2",cwd:"\($w)/idle/clean",label:"notes"},
      {pane_id:"i3",cwd:"\($w)/idle/busy"},
      {pane_id:"i4",cwd:"\($w)/idle/dirty"},
      {pane_id:"i5",cwd:$h},
      {pane_id:"rex/i6",cwd:"\($w)/idle/clean"},
      {pane_id:"w5:p1",cwd:"x",agent:"pi"}]}}';;
  "pane process-info")
    p="$4" s="$(sed -n 1p "$GPP_PIDS.shells")"
    [ "$p" != i3 ] || s="$(sed -n 2p "$GPP_PIDS.shells")"
    jq -n --arg p "$p" --argjson s "$s" '{result:{process_info:{pane_id:$p,shell_pid:$s,foreground_processes:[{pid:$s,name:"bash"}]}}}';;
  "pane close") printf 'herdr close %s\n' "$3" >> "$GPP_SINK";;
  "worktree remove") printf 'herdr remove %s\n' "$4" >> "$GPP_SINK";;
  *) exit 1;;
esac
SH
  # The forge: someone/gadget fails every way it is asked; widget's PRs by
  # number from one table, its branches with no PR.
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1 $2" >> "${GPP_GHLOG:-/dev/null}"
_pr() { # <repo> <n> -> the PR node, or fail
  local s c=null
  [ "$1" = widget ] || return 1
  case "$2" in
    71|75|76|77|78|81|85) s=MERGED c="\"$GPP_OLD\"";;
    73) s=MERGED c="\"$GPP_RECENT\"";;
    82) s=CLOSED c="\"$GPP_OLD\"";;
    83|84|86) s=OPEN;;
    *) return 1;;
  esac
  jq -nc --arg s "$s" --argjson c "$c" --arg h "$GPP_HEAD" --argjson n "$2" --arg r "$1" \
    '{state:$s,headRefOid:$h,closedAt:$c,mergedAt:(if $s == "MERGED" then $c else null end),number:$n,url:"https://github.com/someone/\($r)/pull/\($n)"}'
}
_origin() { git remote get-url origin 2>/dev/null | sed -E 's|.*/||; s|\.git$||'; }
case "$1 $2" in
  "pr list") [ "$(_origin)" = widget ] || exit 1; echo '[]';;
  "pr view")
    n="$3" repo="${5#*/}" f="${7:-state}"
    _pr "$repo" "$n" | jq -c --arg f "$f" '. as $o | reduce ($f | split(",")[]) as $k ({}; .[$k] = $o[$k])' || exit 1;;
  "api graphql")
    case " $* " in
      *'repository(owner: $owner'*) [ "$(_origin)" = widget ] || exit 1
        echo '{"data":{"repository":{"pullRequests":{"nodes":[]}}}}'; exit 0;;
    esac
    q="${*##*query=}" data='{}' rc=0
    while IFS= read -r blk; do
      rk="${blk%%:*}" name="$(sed -E 's/^[^)]*name: "([^"]*)".*/\1/' <<< "$blk")"
      if [ "$name" != widget ]; then data="$(jq -c --arg r "$rk" '.[$r] = null' <<< "$data")"; rc=1; continue; fi
      o='{}'
      while read -r a kind arg; do
        case "$kind" in
          feed|head) v='{"nodes":[]}' ;;
          pr) v="$(_pr widget "$arg")" || { v=null; rc=1; } ;;
        esac
        o="$(jq -c --arg a "$a" --argjson v "$v" '.[$a] = $v' <<< "$o")"
      done < <(grep -oE 'a[0-9]+: pullRequests?\((first|headRefName: "[^"]*"|number: [0-9]+)' <<< "$blk" \
        | sed -E 's/^(a[0-9]+): pullRequests\(first$/\1 feed/; s/^(a[0-9]+): pullRequests\(headRefName: "(.*)"$/\1 head \2/; s/^(a[0-9]+): pullRequest\(number: (.*)$/\1 pr \2/')
      data="$(jq -c --arg r "$rk" --argjson o "$o" '.[$r] = $o' <<< "$data")"
    done < <(sed -E 's/ (r[0-9]+: repository)/\n\1/g' <<< "$q" | grep -E '^r[0-9]+: repository')
    jq -nc --argjson d "$data" '{data:$d}'
    exit "$rc";;
  *) exit 1;;
esac
SH
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  PATH="$T/bin:$PATH"; export PATH
  # The base's `cel gc` is already Rust (its passes bridged): its own checkout
  # (a shared clone, HEAD the base) and its own runtime build, kept between
  # runs in rust/target/gc-passes-parity, installed beside this checkout's.
  git -C "$CEL_ROOT" cat-file -e "$GC_PASSES_PARITY_BASE^{commit}" 2>/dev/null \
    || git -C "$CEL_ROOT" fetch -q origin "$GC_PASSES_PARITY_BASE" 2>/dev/null || true
  git clone -q --shared --no-checkout "$CEL_ROOT" "$T/old" \
    && git -C "$T/old" checkout -q --detach "$GC_PASSES_PARITY_BASE" || return 1
  ln -sf "$CEL_ROOT/tests/run.sh" "$T/old/tests/run.sh"
  local tgt="$CEL_ROOT/rust/target/gc-passes-parity"
  ( cd "$T/old/rust" && CEL_BUILD_COMMIT="$GC_PASSES_PARITY_BASE" CARGO_TARGET_DIR="$tgt" \
      "$CEL_ROOT/bin/cel" box build-slot -- cargo build -q --locked --manifest-path Cargo.toml -p cel --bin cel ) >"$T/old-build.log" 2>&1 \
    || { echo "the base's runtime did not build:"; tail -20 "$T/old-build.log"; return 1; }
  # Installed in the saved fixture, beside this checkout's own: every restore
  # brings both back, and `current` names the side's (_gpp_restore). This
  # checkout at the base itself would compare the new runtime with itself.
  GPP_NEW_RT="$(readlink "$XDG_DATA_HOME/cel/bin/current")"
  [ "$GPP_NEW_RT" != "$GC_PASSES_PARITY_BASE" ] || { echo "this checkout is the parity base: nothing to compare"; return 1; }
  mkdir -p "$XDG_DATA_HOME/cel/bin/$GC_PASSES_PARITY_BASE" \
    && ln -sfn "$tgt/debug/cel" "$XDG_DATA_HOME/cel/bin/$GC_PASSES_PARITY_BASE/cel" || return 1
  tar -C "$T" -cf "$T/fx.tar" fx
}

_gpp_kill() {
  local p
  for p in $(cat "$GPP_PIDS" 2>/dev/null); do kill "$p" 2>/dev/null; done
  rm -f "$GPP_PIDS" "$GPP_PIDS.shells"
}
_gpp_teardown() { _gpp_kill; rm -rf "$T"; }

# Back to the saved fixture: a process living in widget-pr-76, a childless
# "shell" for the empty panes and one with a child.
_gpp_restore() { # <runtime commit `current` names>
  _gpp_kill
  rm -rf "$GPP_FX" && tar -C "$T" -xf "$T/fx.tar" && : > "$GPP_SINK"
  ln -sfn "$1" "$XDG_DATA_HOME/cel/bin/current"
  (cd "$GPP_RV/widget-pr-76" && exec sleep 600) >/dev/null 2>&1 &
  printf '%s\n' "$!" >> "$GPP_PIDS"
  (cd / && exec sleep 600) >/dev/null 2>&1 &
  printf '%s\n' "$!" >> "$GPP_PIDS"; printf '%s\n' "$!" > "$GPP_PIDS.shells"
  (cd / && exec bash -c 'sleep 600; true') >/dev/null 2>&1 &
  printf '%s\n' "$!" >> "$GPP_PIDS"; printf '%s\n' "$!" >> "$GPP_PIDS.shells"
  sleep 0.2
}

_gpp_sweep() { # <cel> <out dir> [gc args...]
  local cel="$1" o="$2" s="$XDG_STATE_HOME/cel" f rc=0; shift 2
  mkdir -p "$o"; : > "$o/gh"
  # its own session: the base's sweep signals its process group on the way out
  GPP_GHLOG="$o/gh" setsid -w "$cel" gc "$@" >"$o/out" 2>"$o/err" || rc=$?
  printf '%s\n' "$rc" > "$o/rc"
  # a state file a run did not write reads as empty on both sides
  _gpp_jq() { jq -S "$1" "$2" > "$3" 2>/dev/null || : > "$3"; }
  _gpp_jq '.rows |= map_values(.at |= if test("^[0-9]+$") then "<clock>" else . end)' "$s/gc-cache.json" "$o/cache"
  _gpp_jq 'del(.at)' "$s/gc-kept.json" "$o/kept"
  _gpp_jq 'map(.started_at = "<clock>")' "$CEL_REVIEWERS_STATE" "$o/reviewers"
  _gpp_jq 'map_values(.since = "<clock>")' "$s/gc-reviewer-unknown.json" "$o/unknown"
  _gpp_jq 'map_values(if .since then .since = "<clock>" else . end)' "$s/gc-reviewer-retire.json" "$o/retire"
  _gpp_jq . "$s/gc-reviewer-stop.json" "$o/stop"
  _gpp_jq 'map_values(.at = "<clock>")' "$s/gc-review-checkouts.json" "$o/checkouts"
  cat "$s/gc-idle-stop-last.txt" > "$o/idlelast" 2>/dev/null || : > "$o/idlelast"
  { cat "$GPP_SINK"; for f in widget gadget; do git -C "$GPP_FX/code/$f" worktree list --porcelain | grep '^worktree ' || :; done
    ls -a "$GPP_RV"; } > "$o/left"
}

_gpp_side() { # <cel> <runtime commit> <out dir>
  local cel="$1" rt="$2" o="$3"
  _gpp_restore "$rt"
  _gpp_sweep "$cel" "$o/cold" --dry-run
  _gpp_sweep "$cel" "$o/warm" --dry-run
  _gpp_restore "$rt"
  _gpp_sweep "$cel" "$o/real"
  # another launch holds the reviewer launch lock throughout
  _gpp_restore "$rt"
  flock "$CEL_REX_STATE/launch.lock" sleep 600 >/dev/null 2>&1 &
  printf '%s\n' "$!" >> "$GPP_PIDS"; sleep 0.2
  _gpp_sweep "$cel" "$o/busy"
}

test_gc_passes_rust_matches_the_bridged_bash() {
  _gpp_fixture || { _gpp_teardown; return 1; }
  # each side runs its own commit's runtime, never the other's
  local b="$XDG_DATA_HOME/cel/bin"
  [ -x "$b/$GC_PASSES_PARITY_BASE/cel" ] && [ -x "$b/$GPP_NEW_RT/cel" ] \
    && ! cmp -s "$b/$GC_PASSES_PARITY_BASE/cel" "$b/$GPP_NEW_RT/cel" \
    || { echo "the two sides do not each have their own runtime"; _gpp_teardown; return 1; }
  _gpp_side "$T/old/bin/cel" "$GC_PASSES_PARITY_BASE" "$T/old/r"
  _gpp_side "$CEL_ROOT/bin/cel" "$GPP_NEW_RT" "$T/new/r"
  local run f
  for run in cold warm real busy; do
    for f in rc out err cache kept reviewers unknown retire stop idlelast checkouts left; do
      if ! diff -u "$T/old/r/$run/$f" "$T/new/r/$run/$f" > "$T/diff"; then
        echo "$run: bash and Rust differ in $f:"; cat "$T/diff"
        echo "-- bash stderr:"; tail -n 30 "$T/old/r/$run/err"; echo "-- Rust stderr:"; tail -n 30 "$T/new/r/$run/err"
        _gpp_teardown; return 1
      fi
    done
  done
  # every row reached, each with its decision
  local o="$T/new/r" rv="$GPP_RV" want
  for want in "would close the reviewer for widget#81 (PR MERGED, pane w5:p1)" \
      "reviewer for widget#82 is working on a CLOSED PR - kept" \
      "would close the finished reviewer for widget#83" \
      "UNKNOWN: cannot read the state of gadget#91" \
      "kept review checkout $rv/widget-pr-73: recent" "kept review checkout $rv/widget-pr-82: reviewer" \
      "kept review checkout $rv/widget-pr-75: live" "kept review checkout $rv/widget-pr-76: live" \
      "kept review checkout $rv/widget-pr-78: unique" "kept review checkout $rv/gadget-pr-92: unknown" \
      "would remove review checkout $rv/widget-pr-71" \
      "would close empty pane i1" "kept pane i2 " "declared" "kept pane i3 " "running sleep" \
      "kept pane i4 " "dirty" "owner shell" "kept pane rex/i6 " \
      "kept $GPP_WT/gadget/merged-g: open-pr" "kept $GPP_WT/tool/merged-t: open-pr"; do
    assert_contains "$(cat "$o/cold/out" "$o/cold/err")" "$want" || { _gpp_teardown; return 1; }
  done
  if grep -q 'close the finished reviewer for widget#84' "$o/cold/out" "$o/cold/err"; then
    echo "the reviewer inside its stop window was closed"; _gpp_teardown; return 1
  fi
  for want in "herdr close w5:p1" "herdr close w5:p3" "herdr close i1"; do
    assert_contains "$(cat "$o/real/left")" "$want" || { _gpp_teardown; return 1; }
  done
  ! grep -qx "worktree $rv/widget-pr-71" "$o/real/left" || { echo "the long-merged checkout stayed"; _gpp_teardown; return 1; }
  grep -qx "worktree $rv/widget-pr-71" "$o/busy/left" || { echo "removed while the launch lock was held"; _gpp_teardown; return 1; }
  assert_contains "$(cat "$o/busy/out")" "busy" || { _gpp_teardown; return 1; }
  # only gadget's refused listing is asked alone; the Forgejo worktree is not asked
  [ "$(grep -cx 'pr list' "$o/cold/gh")" -eq 1 ] && [ "$(grep -cx 'pr list' "$T/old/r/cold/gh")" -ge 2 ] \
    || { echo "per-call listings: bash $(grep -cx 'pr list' "$T/old/r/cold/gh"), Rust $(grep -cx 'pr list' "$o/cold/gh")"; _gpp_teardown; return 1; }
  jq -e 'any(.[]; .pr == "86")' "$o/real/reviewers" >/dev/null || { echo "the unrecorded reviewer was not adopted"; _gpp_teardown; return 1; }
  ! jq -e 'any(.[]; .pane == "w5:p9")' "$o/real/reviewers" >/dev/null || { echo "the gone row stayed"; _gpp_teardown; return 1; }
  _gpp_teardown
}

# ── the retirement evidence, read once per sweep ─────────────────────────────
# THE REVIEW-CHECKOUT PASS READS EVERY RETAINED REX RETIREMENT PACKET ONCE PER
# SWEEP, where it read them all again for each settled checkout (on a busy box
# ~0.3-1s each, for over a hundred checkouts: most of a sweep). Its decisions
# must not move: GC_PASSES_PARITY_BASE, whose review-checkout pass (bridged
# bash then) asked once per checkout - as every commit did until this one,
# and the base the passes above build already - runs beside this one on
# copies of one fake box, and each run's
# status, stdout, stderr, review-checkout state, doctor's summary and what was
# left on disk must be the same byte for byte. The review checkouts are all
# known settled ten days ago, so the pass's first look reads what each holds
# (the read this changes), but one gc has never seen, whose first look asks
# the forge and whose final check asks about it alone. Rows: cited by a
# packet; cited and dirty; cited only by packets that do not count (another
# agent, a cwd or artifacts cwd that is not the checkout, a receipt elsewhere,
# a retired one, an unknown version or stage, one others can read); cited
# after a file that is not JSON (passed over); cited after one that is JSON
# null (the scan stops there - before it counts, after it does not; Node
# lists the packets sorted by name, whatever the filesystem's order); cited
# by nothing; and the unseen one, cited. Runs: a dry run and a real one (each
# side's sweeps take most of the test's time limit; what a directory that is
# not private leaves counted is node-tested, tools/reviewers/retire.test.mjs).
# One more packet on this side alone shows the comparison sees a difference.
GC_EVIDENCE_PARITY_BASE="$GC_PASSES_PARITY_BASE"

_gpe_packet() { # <file name> <checkout> [jq edit]: a retained prepared packet citing it
  jq -n --arg c "$2" --arg r "$CEL_REX_STATE/widget-review.json" \
    "{version:1, stage:\"prepared\", identity:{backend:\"rex\", role:\"reviewer\", agent:\"pi\", name:\"widget-review\", cwd:\$c},
      checkout:{path:\$c}, artifacts:{cwd:\$c}, receipt:{path:\$r}} ${3:+| $3}" > "$CEL_REX_STATE/retirements/$1"
  chmod 600 "$CEL_REX_STATE/retirements/$1"
}

_gpe_fixture() {
  T="$(mktemp -d)"
  local fx="$T/fx" ws r rv n i=0 tgt
  export HOME="$fx/home" CEL_REGISTRY="$fx/registry.yaml" XDG_DATA_HOME="$fx/data" XDG_STATE_HOME="$fx/state" \
    CEL_REVIEW_DIR="$fx/reviews" CEL_REVIEWERS_STATE="$fx/reviewers.json" CEL_REX_STATE="$fx/rex" \
    CEL_GC_LAUNCH_LOCK_WAIT=1
  unset CEL_REVIEW_CHECKOUT_KEEP_DAYS CEL_GC_REVIEW_CHECKOUT_CAP CEL_GC_REVIEW_CHECKOUT_STATE
  rt_fixture_install
  ws="$fx/workspace" r="$fx/code/widget" rv="$fx/reviews"
  mkdir -p "$ws/repos" "$r" "$rv" "$HOME" "$T/bin" "$XDG_STATE_HOME/cel"
  (umask 077 && mkdir -p "$CEL_REX_STATE/retirements")
  git -C "$r" init -q -b main
  printf 'node_modules/\n' > "$r/.gitignore"; git -C "$r" add .gitignore
  GIT_AUTHOR_DATE=@1700000000 GIT_COMMITTER_DATE=@1700000000 \
    git -C "$r" -c user.email=t@t -c user.name=t commit -q -m base
  git -C "$r" update-ref refs/remotes/origin/main HEAD
  git -C "$r" remote add origin git@github.com:acme/widget.git
  printf 'name: demo\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' > "$ws/workspace.yaml"
  ln -s "$r" "$ws/repos/widget"
  registry_add demo "$ws" ""
  # review checkouts, oldest first in this order, each with ignored build output
  for n in 71 72 73 74 75 76 77 78 79 80 81 82 83 84 90; do
    git -C "$r" worktree add -q --detach "$rv/widget-pr-$n" HEAD
    mkdir -p "$rv/widget-pr-$n/node_modules"; printf 'x\n' > "$rv/widget-pr-$n/node_modules/x.js"
    touch -d "@$((1700000000 + i))" "$rv/widget-pr-$n"; i=$((i + 1))
  done
  printf 'mine\n' > "$rv/widget-pr-73/notes.txt"
  # A PR closed long ago: one fixed instant, so both sides read the same one.
  export GPE_FX="$fx" GPE_RV="$rv" GPE_CLONE="$r" GPE_PIDS="$T/pids" \
    GPE_CLOSED="$(date -u -d "@$((EPOCHSECONDS - 10 * 86400))" +%FT%TZ)"
  jq -n --arg rv "$rv" --argjson c "$((EPOCHSECONDS - 10 * 86400))" \
    '[range(71; 85)] | map({key: "\($rv)/widget-pr-\(.)", value: {state: "MERGED", at: 0, closed: $c}}) | from_entries' \
    > "$XDG_STATE_HOME/cel/gc-review-checkouts.json"
  _gpe_packet a-71.json "$rv/widget-pr-71"
  _gpe_packet a-73.json "$rv/widget-pr-73"
  _gpe_packet a-90.json "$rv/widget-pr-90"
  _gpe_packet b-74.json "$rv/widget-pr-74" '.identity.agent = "claude"'
  _gpe_packet b-75.json "$rv/widget-pr-75" '.identity.cwd = "/elsewhere"'
  _gpe_packet b-76.json "$rv/widget-pr-76" '.receipt.path = "/elsewhere/widget-review.json"'
  _gpe_packet b-77.retired.json "$rv/widget-pr-77"
  _gpe_packet b-78.json "$rv/widget-pr-78" '.version = 99'
  _gpe_packet b-79.json "$rv/widget-pr-79"; chmod 640 "$CEL_REX_STATE/retirements/b-79.json"
  _gpe_packet b-82.json "$rv/widget-pr-82" '.stage = "retired"'
  _gpe_packet b-83.json "$rv/widget-pr-83" '.artifacts.cwd = "/elsewhere"'
  printf 'not json\n' > "$CEL_REX_STATE/retirements/c-bad.json"; chmod 600 "$CEL_REX_STATE/retirements/c-bad.json"
  _gpe_packet d-80.json "$rv/widget-pr-80"
  printf 'null\n' > "$CEL_REX_STATE/retirements/m-null.json"; chmod 600 "$CEL_REX_STATE/retirements/m-null.json"
  _gpe_packet z-81.json "$rv/widget-pr-81"
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[]}}';;
  "pane list") printf '{"result":{"panes":[]}}';;
  "agent list") printf '{"result":{"agents":[]}}';;
  *) exit 1;;
esac
SH
  # One PR asked by number; the batched GraphQL lookup is refused, so the
  # per-PR call answers: every PR merged at GPE_CLOSED.
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = "pr view" ] || exit 1
jq -n --arg at "$GPE_CLOSED" --arg h "$(git -C "$GPE_CLONE" rev-parse HEAD)" --argjson n "$3" \
  '{state:"MERGED", closedAt:$at, mergedAt:$at, headRefOid:$h, number:$n, url:"https://github.com/acme/widget/pull/\($n)"}'
SH
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  PATH="$T/bin:$PATH"; export PATH
  # The base's own checkout and runtime build, kept between runs in
  # rust/target/gc-passes-parity (the passes' base: one build), installed
  # beside this checkout's.
  git -C "$CEL_ROOT" cat-file -e "$GC_EVIDENCE_PARITY_BASE^{commit}" 2>/dev/null \
    || git -C "$CEL_ROOT" fetch -q origin "$GC_EVIDENCE_PARITY_BASE" 2>/dev/null || true
  git clone -q --shared --no-checkout "$CEL_ROOT" "$T/old" \
    && git -C "$T/old" checkout -q --detach "$GC_EVIDENCE_PARITY_BASE" || return 1
  ln -sf "$CEL_ROOT/tests/run.sh" "$T/old/tests/run.sh"
  tgt="$CEL_ROOT/rust/target/gc-passes-parity"
  ( cd "$T/old/rust" && CEL_BUILD_COMMIT="$GC_EVIDENCE_PARITY_BASE" CARGO_TARGET_DIR="$tgt" \
      "$CEL_ROOT/bin/cel" box build-slot -- cargo build -q --locked --manifest-path Cargo.toml -p cel --bin cel ) >"$T/old-build.log" 2>&1 \
    || { echo "the base's runtime did not build:"; tail -20 "$T/old-build.log"; return 1; }
  GPE_NEW_RT="$(readlink "$XDG_DATA_HOME/cel/bin/current")"
  [ "$GPE_NEW_RT" != "$GC_EVIDENCE_PARITY_BASE" ] || { echo "this checkout is the parity base: nothing to compare"; return 1; }
  mkdir -p "$XDG_DATA_HOME/cel/bin/$GC_EVIDENCE_PARITY_BASE" \
    && ln -sfn "$tgt/debug/cel" "$XDG_DATA_HOME/cel/bin/$GC_EVIDENCE_PARITY_BASE/cel" || return 1
  tar -C "$T" -cf "$T/fx.tar" fx
}

_gpe_kill() { local p; for p in $(cat "$GPE_PIDS" 2>/dev/null); do kill "$p" 2>/dev/null; done; rm -f "$GPE_PIDS"; }
_gpe_teardown() { _gpe_kill; rm -rf "$T"; }

_gpe_restore() { # <runtime commit `current` names>
  _gpe_kill
  rm -rf "$GPE_FX" && tar -C "$T" -xf "$T/fx.tar"
  ln -sfn "$1" "$XDG_DATA_HOME/cel/bin/current"
}

_gpe_sweep() { # <cel> <out dir> [gc args...]
  local cel="$1" o="$2" rc=0; shift 2
  mkdir -p "$o"
  # its own session: the base's sweep signals its process group on the way out
  setsid -w "$cel" gc "$@" >"$o/out" 2>"$o/err" || rc=$?
  printf '%s\n' "$rc" > "$o/rc"
  jq -S 'map_values(.at = "<clock>")' "$XDG_STATE_HOME/cel/gc-review-checkouts.json" > "$o/checkouts" 2>/dev/null || : > "$o/checkouts"
  jq -S 'del(.at)' "$XDG_STATE_HOME/cel/gc-kept.json" > "$o/kept" 2>/dev/null || : > "$o/kept"
  { git -C "$GPE_CLONE" worktree list --porcelain | grep '^worktree ' || :; ls -a "$GPE_RV"; } > "$o/left"
}

_gpe_side() { # <cel> <runtime commit> <out dir>
  local cel="$1" rt="$2" o="$3"
  _gpe_restore "$rt"; _gpe_sweep "$cel" "$o/dry" --reap 12 --dry-run
  _gpe_restore "$rt"; _gpe_sweep "$cel" "$o/real" --reap 12
}

_gpe_same() { # <base's run dir> <this checkout's run dir>: the first difference, said
  local f
  for f in rc out err checkouts kept left; do
    if ! diff -u "$1/$f" "$2/$f" > "$T/diff"; then
      echo "${2##*/}: the base and this checkout differ in $f:"; cat "$T/diff"; return 1
    fi
  done
}

test_gc_reads_the_retirement_evidence_once_and_decides_as_before() {
  _gpe_fixture || { _gpe_teardown; return 1; }
  _gpe_side "$T/old/bin/cel" "$GC_EVIDENCE_PARITY_BASE" "$T/old/r"
  _gpe_side "$CEL_ROOT/bin/cel" "$GPE_NEW_RT" "$T/new/r"
  local run o="$T/new/r" rv="$GPE_RV" n want
  for run in dry real; do
    _gpe_same "$T/old/r/$run" "$o/$run" || { echo "-- base stderr:"; tail -n 20 "$T/old/r/$run/err"; _gpe_teardown; return 1; }
    echo "$run: rc $(cat "$o/$run/rc"), $(wc -l < "$o/$run/out") out, $(wc -l < "$o/$run/err") err, $(wc -l < "$o/$run/left") left - same"
  done
  # every row reached, each with its decision
  for want in "kept review checkout $rv/widget-pr-71: evidence" "kept review checkout $rv/widget-pr-73: unique" \
      "kept review checkout $rv/widget-pr-80: evidence" "kept review checkout $rv/widget-pr-90: evidence" \
      "review checkout kept - look at it: $rv/widget-pr-73 (1 untracked or modified: notes.txt)"; do
    assert_contains "$(cat "$o/dry/out" "$o/dry/err")" "$want" || { _gpe_teardown; return 1; }
  done
  for n in 72 74 75 76 77 78 79 81 82 83 84; do
    assert_contains "$(cat "$o/dry/out" "$o/dry/err")" "would remove review checkout $rv/widget-pr-$n (" || { _gpe_teardown; return 1; }
    ! grep -qx "worktree $rv/widget-pr-$n" "$o/real/left" || { echo "the real run kept widget-pr-$n"; _gpe_teardown; return 1; }
    grep -qx "worktree $rv/widget-pr-$n" "$o/dry/left" || { echo "a dry run removed widget-pr-$n"; _gpe_teardown; return 1; }
  done
  for n in 71 80 90; do
    grep -qx "worktree $rv/widget-pr-$n" "$o/real/left" || { echo "the real run removed cited widget-pr-$n"; _gpe_teardown; return 1; }
  done
  # A planted difference: one more packet, on this side only, citing 72.
  _gpe_restore "$GPE_NEW_RT"; _gpe_packet a-72.json "$rv/widget-pr-72"
  _gpe_sweep "$CEL_ROOT/bin/cel" "$o/planted" --reap 12 --dry-run
  if _gpe_same "$T/old/r/dry" "$o/planted" > "$T/planted"; then
    echo "a packet planted on one side went unseen by the comparison"; _gpe_teardown; return 1
  fi
  assert_contains "$(cat "$T/planted")" "planted: the base and this checkout differ in out:" || { cat "$T/planted"; _gpe_teardown; return 1; }
  assert_contains "$(cat "$T/planted")" "+  kept review checkout $rv/widget-pr-72: evidence" || { cat "$T/planted"; _gpe_teardown; return 1; }
  echo "planted: $(grep -c '^[-+] ' "$T/planted") line(s) differ, first: $(grep -m1 '^[-+] ' "$T/planted")"
  _gpe_teardown
}
