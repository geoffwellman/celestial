# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/registry.sh"
source "$CEL_ROOT/lib/run.sh"   # reviewers_record: the reviewer pass's row
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/gc-parity-base.sh" # GC_PASSES_PARITY_BASE and its runtime

# THE RUST `cel gc` ON ONE FIXTURE (phase R1). One fixture is built and saved,
# and the sweeps run the same sequence:
#   cold   --reap 12 --dry-run with no keep cache
#   warm   the same again, reading the cache it wrote
#   moved  a warm run after: a cached head moved, a PR flipped to MERGED, an
#          entry expired, the forge listing showing a branch updated now
#   blind  a warm run whose forge listing fails
#   real   one sweep without --dry-run
# Each run exits 0 and says what it is; every row's decision, what the real
# sweep removes and keeps, the forge calls a warm run batches, and that a
# failing listing keeps the last good answer are asserted directly. The bash
# gc these tests once compared with was deleted when the port landed (its
# parity was checked then; the frozen tree stays in its old commit). Running
# it doubled every sweep, and on a loaded box the test ran past its limit.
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
# THE PASSES (test_gc_passes_decide_every_row_and_leave_what_they_should): the
# same fixture's reviewer, review-checkout and empty-pane passes, cold and warm
# dry runs, a real one, and a real one while another process holds the reviewer
# launch lock, with each run's exit status, the reviewer and review-checkout
# state a run leaves (asserted below), and what was closed or removed. Rows:
# herdr reviewers idle on a MERGED PR, working
# on a CLOSED one, finished (approved verdict for the head) past and inside
# the stop window, a gone row, an unrecorded live one, one whose PR cannot be
# read; review checkouts merged long ago, recent, with a recorded reviewer,
# a pane in it, a live process in it, dirty, behind a failing forge, and the
# launch lock busy; empty panes clean, labelled, with a child, dirty, outside
# the worktrees and Rex's; and a repo whose batched query and per-call
# lookups both fail. Each row's expected decision is asserted too (the want
# list), so the test is proven to have reached every row.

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

# What is left on disk, sorted: herdr's sink and each worktree git still lists.
_gp_left() { # <file>
  { cat "$GP_SINK"; git -C "$GP_CLONE" worktree list --porcelain | grep '^worktree '; } | LC_ALL=C sort > "$1"
}

# A sweep's decision lines: its stdout without the summary lines, which count them.
_gp_decisions() { grep -v '^gc: ' "$1" | LC_ALL=C sort; }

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
  _gp_left "$o/left"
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

_gp_side() { # <cel> <out dir>
  local cel="$1" o="$2"
  _gp_restore
  mkdir -p "$o"
  _gp_left "$o/fixture-left"
  export GP_FLIP="" GP_FEED="" GP_FEED_FAIL=""
  _gp_sweep "$cel" "$o/cold" --dry-run
  _gp_sweep "$cel" "$o/warm" --dry-run
  _gp_move
  _gp_sweep "$cel" "$o/moved" --dry-run
  export GP_FEED_FAIL=1
  _gp_sweep "$cel" "$o/blind" --dry-run
  export GP_FEED_FAIL="" GP_FLIP=""
  _gp_restore
  _gp_sweep "$cel" "$o/real"
}

test_gc_rust_decides_every_row_and_removes_what_it_should() {
  _gp_fixture || { _gp_teardown; return 1; }
  _gp_side "$CEL_ROOT/bin/cel" "$T/new/r"
  local o="$T/new/r" run want changed
  local -a wants=(
    "kept $GP_WT/merged-outer: claimed"
    "kept $GP_SIB/merged-locked: claimed"
    "kept $GP_SIB/merged-occ: claimed"
    "kept $GP_WT/linked: symlink"
    "kept $GP_SIB/merged-live: live"
    "kept $GP_WT/merged-late: live"
    "kept $GP_WT/merged-unid: unidentified"
    "kept $GP_SIB/local-fm: follow-main owned"
    "kept $GP_SIB/unknown-u: open-pr"
    "would prune stale entry $GP_SIB/gone"
    "kept $GP_SIB/young: stale"
    "parent-missing"
    "would remove w1"
    "would remove orphan ($GP_SIB/merged-d"
    "review checkouts"
  )
  # every sweep exits 0 and says what it is (a dry run says so)
  for run in cold warm moved blind; do
    [ "$(cat "$o/$run/rc")" = 0 ] && [ "$(cat "$o/$run/err")" = "gc: sweeping 1 workspace(s) (dry run)" ] \
      || { echo "$run: exit $(cat "$o/$run/rc"), stderr: $(cat "$o/$run/err")"; _gp_teardown; return 1; }
  done
  [ "$(cat "$o/real/rc")" = 0 ] && [ "$(cat "$o/real/err")" = "gc: sweeping 1 workspace(s)" ] \
    || { echo "real: exit $(cat "$o/real/rc"), stderr: $(cat "$o/real/err")"; _gp_teardown; return 1; }
  # every row reached, with its decision, in every dry run: the cache changes none of them
  for run in cold warm moved blind; do
    for want in "${wants[@]}"; do
      assert_contains "$(cat "$o/$run/out")" "$want" || { echo "$run: no decision '$want'"; _gp_teardown; return 1; }
    done
  done
  # warm decides as cold did; moved and blind differ from cold in one row only, open-e2, whose PR
  # flipped to MERGED (none-c keeps its decision)
  for run in warm moved blind; do
    changed="$(diff <(_gp_decisions "$o/cold/out") <(_gp_decisions "$o/$run/out") | grep '^[<>]')" || true
    if [ "$run" = warm ]; then
      [ -z "$changed" ] || { echo "warm decides differently from cold:"; printf '%s\n' "$changed"; _gp_teardown; return 1; }
    else
      { [ "$(printf '%s\n' "$changed" | grep -c '^[<>]')" -eq 2 ] \
        && assert_contains "$changed" "kept $GP_SIB/open-e2: open-pr" \
        && assert_contains "$changed" "would remove orphan ($GP_SIB/open-e2, PR MERGED"; } \
        || { echo "$run differs from cold by more than open-e2:"; printf '%s\n' "$changed"; _gp_teardown; return 1; }
    fi
  done
  # no dry run changes what is left: each leaves the saved fixture's worktrees and an empty herdr sink
  for run in cold warm moved blind; do
    diff "$o/fixture-left" "$o/$run/left" > "$T/diff" || { echo "$run changed what is left:"; cat "$T/diff"; _gp_teardown; return 1; }
  done
  # the real sweep leaves exactly this set: herdr removes workspace w1, and the four rows the dry runs
  # name for removal or pruning are gone (merged-d, merged-outer/inner, merged-solo, gone); the rest stay
  local -a real_want=(
    "herdr remove w1"
    "worktree $GP_FX/code/widget"
    "worktree $GP_FX/code/widget-wt/closed-f"
    "worktree $GP_FX/code/widget-wt/detached-g"
    "worktree $GP_FX/code/widget-wt/local-0123456789ab"
    "worktree $GP_FX/code/widget-wt/local-fm"
    "worktree $GP_FX/code/widget-wt/merged-live"
    "worktree $GP_FX/code/widget-wt/merged-locked"
    "worktree $GP_FX/code/widget-wt/merged-occ"
    "worktree $GP_FX/code/widget-wt/open-e"
    "worktree $GP_FX/code/widget-wt/open-e2"
    "worktree $GP_FX/code/widget-wt/unknown-u"
    "worktree $GP_FX/code/widget-wt/young"
    "worktree $GP_FX/elsewhere/orphaned"
    "worktree $GP_FX/home/.herdr/worktrees/widget/merged-a"
    "worktree $GP_FX/home/.herdr/worktrees/widget/merged-late"
    "worktree $GP_FX/home/.herdr/worktrees/widget/merged-outer"
    "worktree $GP_FX/home/.herdr/worktrees/widget/merged-unid"
    "worktree $GP_FX/home/.herdr/worktrees/widget/none-c"
    "worktree $GP_FX/home/.herdr/worktrees/widget/open-b"
    "worktree $GP_FX/home/orca/workspaces/widget/Widget"
    "worktree $GP_FX/reviews/widget-pr-71"
    "worktree $GP_FX/workspace/.cel/solo/widget/none-solo"
  )
  printf '%s\n' "${real_want[@]}" | LC_ALL=C sort > "$T/real-want"
  diff "$T/real-want" "$o/real/left" > "$T/diff" || { echo "real sweep left a different set:"; cat "$T/diff"; _gp_teardown; return 1; }
  assert_contains "$(cat "$o/real/out")" "removed orphan $GP_SIB/merged-d" || { _gp_teardown; return 1; }
  [ "$(jq '.rows | length' "$o/cold/cache")" -gt 0 ] || { echo "nothing cached"; _gp_teardown; return 1; }
  # the forge is asked in one batched query; only the listing the batch cannot answer (unknown-u) is asked alone
  [ "$(grep -cx 'api graphql' "$o/warm/gh")" -eq 1 ] && [ "$(grep -cx 'pr list' "$o/warm/gh")" -le 1 ] \
    || { echo "warm sweep's forge calls:"; cat "$o/warm/gh"; _gp_teardown; return 1; }
  [ "$(grep -cx 'pr list' "$o/cold/gh")" -le 1 ] \
    || { echo "worktree PRs asked one by one:"; cat "$o/cold/gh"; _gp_teardown; return 1; }
  _gp_teardown
}

# ── the passes ───────────────────────────────────────────────────────────────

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
  # a clone whose only remote is on a host gh does not know (a Forgejo one): gh refuses it, so its PR
  # is UNKNOWN - and the Rust side knows without asking. The remote is https, whose host is read from
  # the url. An scp-style remote's host comes from `ssh -G`, and under the fence that refuses the box's
  # systemd ssh drop-in (root-owned, read as nobody's inside the user namespace: "Bad owner"), so the host
  # was unknown there and the clone was asked for after all.
  mkdir -p "$fx/code/tool" "$wt/tool"
  git -C "$fx/code/tool" init -q -b main
  git -C "$fx/code/tool" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$fx/code/tool" update-ref refs/remotes/origin/main HEAD
  git -C "$fx/code/tool" remote add origin https://forgejo.example/geoff/tool.git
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
  # this checkout's runtime, which `current` names; _gpp_restore puts it back
  GPP_NEW_RT="$(readlink "$XDG_DATA_HOME/cel/bin/current")"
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

# What a run leaves on disk, sorted: herdr's sink, each checkout git lists, and the review directory.
_gpp_left() { # <file>
  { cat "$GPP_SINK"; for f in widget gadget; do git -C "$GPP_FX/code/$f" worktree list --porcelain | grep '^worktree ' || :; done
    ls -A "$GPP_RV"; } | LC_ALL=C sort > "$1"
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
  _gpp_left "$o/left"
}

_gpp_side() { # <cel> <runtime commit> <out dir>
  local cel="$1" rt="$2" o="$3"
  _gpp_restore "$rt"
  mkdir -p "$o"
  _gpp_left "$o/fixture-left"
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

test_gc_passes_decide_every_row_and_leave_what_they_should() {
  _gpp_fixture || { _gpp_teardown; return 1; }
  _gpp_side "$CEL_ROOT/bin/cel" "$GPP_NEW_RT" "$T/new/r"
  local run
  for run in cold warm real busy; do
    [ "$(cat "$T/new/r/$run/rc")" = 0 ] || { echo "$run exited $(cat "$T/new/r/$run/rc"):"; cat "$T/new/r/$run/err"; _gpp_teardown; return 1; }
  done
  # every row reached, each with its decision, in both dry runs
  local o="$T/new/r" rv="$GPP_RV" want
  local -a wants=(
    "would close the reviewer for widget#81 (PR MERGED, pane w5:p1)"
    "reviewer for widget#82 is working on a CLOSED PR - kept"
    "would close the finished reviewer for widget#83"
    "UNKNOWN: cannot read the state of gadget#91"
    "kept review checkout $rv/widget-pr-73: recent"
    "kept review checkout $rv/widget-pr-82: reviewer"
    "kept review checkout $rv/widget-pr-75: live"
    "kept review checkout $rv/widget-pr-76: live"
    "kept review checkout $rv/widget-pr-78: unique"
    "kept review checkout $rv/gadget-pr-92: unknown"
    "would remove review checkout $rv/widget-pr-71"
    "would close empty pane i1"
    "kept pane i2 "
    "declared"
    "kept pane i3 "
    "running sleep"
    "kept pane i4 "
    "dirty"
    "owner shell"
    "kept pane rex/i6 "
    "kept $GPP_WT/gadget/merged-g: open-pr"
    "kept $GPP_WT/tool/merged-t: open-pr"
  )
  for run in cold warm; do
    for want in "${wants[@]}"; do
      assert_contains "$(cat "$o/$run/out" "$o/$run/err")" "$want" || { echo "$run: no decision '$want'"; _gpp_teardown; return 1; }
    done
    if grep -q 'close the finished reviewer for widget#84' "$o/$run/out" "$o/$run/err"; then
      echo "$run: the reviewer inside its stop window was closed"; _gpp_teardown; return 1
    fi
  done
  # warm (the cache) decides as cold did, and neither dry run changes what is left
  diff <(_gp_decisions "$o/cold/out") <(_gp_decisions "$o/warm/out") > "$T/diff" \
    || { echo "warm decides differently from cold:"; cat "$T/diff"; _gpp_teardown; return 1; }
  for run in cold warm; do
    diff "$o/fixture-left" "$o/$run/left" > "$T/diff" || { echo "$run changed what is left:"; cat "$T/diff"; _gpp_teardown; return 1; }
  done
  # the real sweep leaves exactly this set: herdr closes i1 and the reviewer panes w5:p1 and w5:p3 and
  # no other pane (w5:p2, w5:p4, i2 to i6 and rex/i6 stay open); the review checkouts 71 and 77 and the
  # idle orphans go; every other checkout stays, the kept ones included (73, 75, 76, 78, 81-84, 86, gadget-pr-92)
  local -a real_want=(
    "herdr close i1"
    "herdr close w5:p1"
    "herdr close w5:p3"
    "gadget-pr-92"
    "widget-pr-73"
    "widget-pr-75"
    "widget-pr-76"
    "widget-pr-78"
    "widget-pr-81"
    "widget-pr-82"
    "widget-pr-83"
    "widget-pr-84"
    "widget-pr-86"
    "worktree $GPP_FX/code/gadget"
    "worktree $GPP_FX/code/widget"
    "worktree $GPP_FX/home/.herdr/worktrees/gadget/merged-g"
    "worktree $GPP_FX/home/.herdr/worktrees/idle/dirty"
    "worktree $GPP_FX/reviews/gadget-pr-92"
    "worktree $GPP_FX/reviews/widget-pr-73"
    "worktree $GPP_FX/reviews/widget-pr-75"
    "worktree $GPP_FX/reviews/widget-pr-76"
    "worktree $GPP_FX/reviews/widget-pr-78"
    "worktree $GPP_FX/reviews/widget-pr-81"
    "worktree $GPP_FX/reviews/widget-pr-82"
    "worktree $GPP_FX/reviews/widget-pr-83"
    "worktree $GPP_FX/reviews/widget-pr-84"
    "worktree $GPP_FX/reviews/widget-pr-86"
  )
  printf '%s\n' "${real_want[@]}" | LC_ALL=C sort > "$T/real-want"
  diff "$T/real-want" "$o/real/left" > "$T/diff" || { echo "real sweep left a different set:"; cat "$T/diff"; _gpp_teardown; return 1; }
  grep -qx "worktree $rv/widget-pr-71" "$o/busy/left" || { echo "removed while the launch lock was held"; _gpp_teardown; return 1; }
  assert_contains "$(cat "$o/busy/out")" "busy" || { _gpp_teardown; return 1; }
  # only gadget's refused listing is asked alone; the Forgejo worktree is not asked
  [ "$(grep -cx 'pr list' "$o/cold/gh")" -eq 1 ] \
    || { echo "per-call listings: Rust $(grep -cx 'pr list' "$o/cold/gh")"; _gpp_teardown; return 1; }
  jq -e 'any(.[]; .pr == "86")' "$o/real/reviewers" >/dev/null || { echo "the unrecorded reviewer was not adopted"; _gpp_teardown; return 1; }
  ! jq -e 'any(.[]; .pane == "w5:p9")' "$o/real/reviewers" >/dev/null || { echo "the gone row stayed"; _gpp_teardown; return 1; }
  # what each run leaves on disk: the stop window, the unknown forge answer, review checkouts,
  # the idle stop's record, and each run's stderr
  local head="$GPP_HEAD"
  jq -e --arg k "w5:p3@$head" 'has($k)' "$o/cold/stop" >/dev/null || { echo "cold: widget#83's reviewer is not in the stop state"; _gpp_teardown; return 1; }
  ! jq -e --arg k "w5:p3@$head" 'has($k)' "$o/real/stop" >/dev/null || { echo "real: widget#83's reviewer is still in the stop state after it was closed"; _gpp_teardown; return 1; }
  jq -e 'has("w5:p7 gadget#91")' "$o/real/unknown" >/dev/null || { echo "real: gadget#91's unknown answer was not recorded"; _gpp_teardown; return 1; }
  jq -e --arg k "$rv/widget-pr-73" 'has($k)' "$o/real/checkouts" >/dev/null || { echo "real: the recent review checkout is not recorded"; _gpp_teardown; return 1; }
  grep -q 'widget#83 reviewer' "$o/real/idlelast" || { echo "real: the idle stop did not record widget#83"; _gpp_teardown; return 1; }
  [ "$(cat "$o/cold/err")" = "gc: sweeping 1 workspace(s) (dry run)" ] && [ "$(cat "$o/real/err")" = "gc: sweeping 1 workspace(s)" ] \
    || { echo "stderr: cold $(cat "$o/cold/err"), real $(cat "$o/real/err")"; _gpp_teardown; return 1; }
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
  local fx="$T/fx" ws r rv n i=0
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
  # (no JSON-null file here: before b172 a null stopped the base's scan and the packet after
  # it went uncounted; this checkout reads on past it - retire.test.mjs covers that change)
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
  # The base's own checkout for its bin/cel, and the passes' base runtime,
  # built once (tests/lib/gc-parity-base.sh), installed beside this
  # checkout's.
  gc_parity_base_build "$T/old-build.log" \
    || { echo "the base's runtime did not build:"; tail -20 "$T/old-build.log"; return 1; }
  git clone -q --shared --no-checkout "$CEL_ROOT" "$T/old" \
    && git -C "$T/old" checkout -q --detach "$GC_EVIDENCE_PARITY_BASE" || return 1
  ln -sf "$CEL_ROOT/tests/run.sh" "$T/old/tests/run.sh"
  # THE BASE'S OWN SUITE TEST IS ITS ANCESTRY WALK, which no fenced test can satisfy (the runner is outside
  # the fence's namespaces), so the base's bash helpers would take the system gh and report every PR UNKNOWN.
  # Its tree gets this checkout's live cel_under_suite, appended after its own (the later definition runs).
  sed -n '/^cel_under_suite() {/,/^}/p; /^suite_token_locked() {/,/^}/p' "$CEL_ROOT/lib/common.sh" >> "$T/old/lib/common.sh"
  GPE_NEW_RT="$(readlink "$XDG_DATA_HOME/cel/bin/current")"
  [ "$GPE_NEW_RT" != "$GC_EVIDENCE_PARITY_BASE" ] || { echo "this checkout is the parity base: nothing to compare"; return 1; }
  mkdir -p "$XDG_DATA_HOME/cel/bin/$GC_EVIDENCE_PARITY_BASE" \
    && ln -sfn "$(gc_parity_base_cel)" "$XDG_DATA_HOME/cel/bin/$GC_EVIDENCE_PARITY_BASE/cel" || return 1
  tar -C "$T" -cf "$T/fx.tar" fx
}

_gpe_kill() { local p; for p in $(cat "$GPE_PIDS" 2>/dev/null); do kill "$p" 2>/dev/null; done; rm -f "$GPE_PIDS"; }
_gpe_teardown() { _gpe_kill; rm -rf "$T"; }

_gpe_restore() { # <runtime commit `current` names>
  _gpe_kill
  rm -rf "$GPE_FX" && tar -C "$T" -xf "$T/fx.tar"
  # tar applies the runner's umask: the one packet others can read, again
  chmod 640 "$CEL_REX_STATE/retirements/b-79.json"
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
      "kept review checkout $rv/widget-pr-80: evidence" "kept review checkout $rv/widget-pr-81: evidence" "kept review checkout $rv/widget-pr-90: evidence" \
      "review checkout kept - look at it: $rv/widget-pr-73 (1 untracked or modified: notes.txt)"; do
    assert_contains "$(cat "$o/dry/out" "$o/dry/err")" "$want" || { _gpe_teardown; return 1; }
  done
  for n in 72 74 75 76 77 78 79 82 83 84; do
    assert_contains "$(cat "$o/dry/out" "$o/dry/err")" "would remove review checkout $rv/widget-pr-$n (" || { _gpe_teardown; return 1; }
    ! grep -qx "worktree $rv/widget-pr-$n" "$o/real/left" || { echo "the real run kept widget-pr-$n"; _gpe_teardown; return 1; }
    grep -qx "worktree $rv/widget-pr-$n" "$o/dry/left" || { echo "a dry run removed widget-pr-$n"; _gpe_teardown; return 1; }
  done
  for n in 71 80 81 90; do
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

# ── the last of lib/gc.sh ────────────────────────────────────────────────────
# THE BASH THAT WAS LEFT, AND THE RUST THAT REPLACED IT. Until it was ported,
# lib/gc.sh held `cel gc`'s idle reap, the one targeted reviewer retirement
# (`cel pr land` after its merge, the Rex restore, `cel agent stop reviewer`)
# and cel doctor's gc lines. GC_BASH_PARITY_BASE is the last commit with that
# file; its lib/ is unpacked beside this checkout (nothing to build) and its
# functions run as their callers ran them ($T/old-run.sh), each from the same
# copy of one fixture as this checkout's `cel`:
#   doctor   cel doctor's three gc statements (gc_doctor_line,
#            gc_doctor_reviewer_lines, gc_doctor_repo_lines) and
#            `cel gc doctor-lines`, on states read whole, partly and not at all
#   target   reviewer_retire_target and `cel gc retire-target`: every refusal,
#            each answer of the native proof, the reconcile of a runtime that
#            already ended, the attempt count and the report it sends
#   stop     cmd_reviewer_retire and `cel agent stop reviewer`: its refusals
#            and what it says of each answer
#   reap     _gc_reap and `cel gc --reap`: a first sighting, a dry run and a
#            real one two hours on, over runtimes identified by their launch
#            environment, by a legacy argv stamp and by neither, working,
#            resumed, with a null session, sharing a pane, of another
#            workspace, one that exits on INT and one that never exits
# Each run's exit status, stdout, stderr and what it leaves (the reviewer
# registry, the retirement counts, what it asked of the stubs; for the reap
# its lines, gc-idle.json and who is still running) must be the same. The
# native retirement proof (lib/reviewer-retirement.sh rex_reviewer_retire),
# Rex's word on a terminal, the roster, the inbox and a QA checkout's release
# are the same bash stubs on both sides (here through the bridge's suite
# seam); /proc is the real one, its uptime one fixed reading on both
# (CEL_PROC_DIR here, a `read` of it there). Retire this with the others when
# gc's rules change on purpose.
GC_BASH_PARITY_BASE=5f96b3f3b005f3b1865c4ee74ed97b064289f37f

_gpb_fixture() {
  T="$(cd "$(mktemp -d)" && pwd -P)"
  local fx="$T/fx"
  export HOME="$fx/home" CEL_REGISTRY="$fx/registry.yaml" XDG_DATA_HOME="$fx/data" XDG_STATE_HOME="$fx/state" \
    CEL_REVIEW_DIR="$fx/reviews" CEL_REVIEWERS_STATE="$fx/reviewers.json" CEL_REX_STATE="$fx/rex" \
    CEL_MANIFEST="$fx/agents.yaml" CEL_GC_GRACE=1 CEL_GC_RETIRE_ALERT_ATTEMPTS=2 \
    GPB_FX="$fx" GPB_OLD="$T/old" GPB_STUBS="$T/stubs.sh"
  rt_fixture_install || return 1
  GPB_WS="$fx/ws"
  mkdir -p "$GPB_WS/repos/widget" "$GPB_WS/repos/gadget" "$GPB_WS/.cel" "$fx/rex" "$fx/reviews/widget-pr-71" \
    "$fx/state/cel" "$fx/elsewhere/.cel" "$fx/info" "$fx/bin" "$HOME" "$T/bin"
  printf 'name: demo\nproducts:\n  - name: widget\n    repos: [widget]\nrepos:\n  - name: widget\n    url: git@github.com:someone/widget.git\n  - name: gadget\n    url: git@github.com:someone/gadget.git\n' \
    > "$GPB_WS/workspace.yaml"
  printf 'reviewer role\n' | tee "$GPB_WS/.cel/role-reviewer.md" > "$fx/elsewhere/.cel/role-reviewer.md"
  registry_add demo "$GPB_WS" ""
  { printf 'agents:\n  bash:\n    role_injection: {strategy: append_flag_file, flag: --role-file}\n'
    printf '  pi:\n    role_injection: {strategy: append_flag_file, flag: --append-system-prompt}\n    signal: int\n'; } > "$CEL_MANIFEST"
  # the PR's Rex reviewer: its row, the roster's word on it, and a receipt
  # whose PID generation has exited (this shell's pid, another start)
  reviewers_record "$GPB_WS" widget 71 rex/widget-review/terminal widget-pr-71-review "$fx/reviews/widget-pr-71" "$GPB_WS/repos/widget"
  _gpb_roster "$(_gpb_rex_row rex/widget-review/terminal widget-pr-71-review)"
  jq -n --argjson pid "$$" '{name:"widget-pr-71-review", pid:$pid, pid_start:"1", pane_id:"rex/widget-review/terminal",
    backend:"rex", role:"reviewer", repo:"widget", pr:"71"}' > "$fx/rex/widget-pr-71-review.json"
  chmod 700 "$fx/rex"; chmod 600 "$fx/rex/widget-pr-71-review.json"
  # pi ignores the role path in its argv: a copy of bash under that name
  cp "$(command -v bash)" "$fx/bin/pi"
  printf 'read -r line\n' > "$fx/agent.sh"
  printf 'trap "" INT TERM\nwhile :; do read -r line; done\n' > "$fx/stubborn.sh"
  # herdr: no workspace or pane of its own; each pane's foreground group from
  # info/<pane>
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[]}}';;
  "pane list") printf '{"result":{"panes":[]}}';;
  "agent list") cat "$GPB_FX/roster.json";;
  "pane process-info") cat "$GPB_FX/info/$4" 2>/dev/null || exit 1;;
  *) exit 1;;
esac
SH
  chmod +x "$T/bin/herdr"
  export PATH="$T/bin:$PATH"
  cat > "$GPB_STUBS" <<'SH'
cel_agent_list() { [ ! -e "$GPB_FX/roster.fail" ] || return 1; cat "$GPB_FX/roster.json"; }
rex_reviewer_retire() { printf 'retire %s\n' "$*" >> "$GPB_FX/asked"; cat "$GPB_FX/answer.json"; return "$(cat "$GPB_FX/answer.rc")"; }
rex_pane_block_gone() { printf 'gone? %s\n' "$*" >> "$GPB_FX/asked"; [ -e "$GPB_FX/block-gone" ]; }
# The reconcile's word from Rex now (rex_launch_left_nothing), asked of the
# receipt: the same question, the same record of it.
rex_launch_left_nothing() { printf 'gone? %s\n' "$(jq -r .pane_id "$1")" >> "$GPB_FX/asked"; [ -e "$GPB_FX/block-gone" ] && printf gone; }
reviewer_checkout_release() { printf 'release %s\n' "$*" >> "$GPB_FX/asked"; }
cmd_inbox() { printf 'inbox %s\n' "$*" >> "$GPB_FX/asked"; }
SH
  # The base's bash, each function as its callers ran it, the stubs last.
  cat > "$T/old-run.sh" <<'SH'
mode="$1"; shift
# bin/cel's options for `cel agent stop reviewer`
[ "$mode" != stop ] || set -euo pipefail
export CEL_ROOT="$GPB_OLD"
. "$CEL_ROOT/lib/common.sh"
. "$CEL_ROOT/lib/gc.sh"
. "$GPB_STUBS"
case "$mode" in
  # `out="$(reviewer_retire_target ...)" || rc=$?` (lib/solo.sh, lib/rex.sh)
  target) rc=0; reviewer_retire_target "$@" || rc=$?; exit "$rc" ;;
  stop) cmd_reviewer_retire "$@" ;;
  # lib/doctor.sh's gc statements as they were
  doctor)
    gcline="$(gc_doctor_line)"
    [ -z "$gcline" ] || c_warn "$gcline"
    while IFS= read -r gcline; do [ -z "$gcline" ] || c_warn "$gcline"; done < <(gc_doctor_reviewer_lines)
    while IFS= read -r gcline; do [ -z "$gcline" ] || c_ok "$gcline"; done < <(gc_doctor_repo_lines) ;;
  # <hours> <dry>: the sweep's reap as `cel gc` asked it through its bridge,
  # the uptime GPB_UPTIME
  reap)
    read() { if [ "$*" = "-r now ignored" ]; then now="$GPB_UPTIME" ignored=0; return 0; fi; builtin read "$@"; }
    gc_bridge_init "$2"
    _gc_reap "$1" "$2" "$(cel_agent_list)" "$(registry_names)"
    printf 'gc: %s agents reaped\n' "$reaped" ;;
esac
SH
  git -C "$CEL_ROOT" cat-file -e "$GC_BASH_PARITY_BASE^{commit}" 2>/dev/null \
    || git -C "$CEL_ROOT" fetch -q origin "$GC_BASH_PARITY_BASE" 2>/dev/null || true
  mkdir -p "$T/old/tests"
  git -C "$CEL_ROOT" archive "$GC_BASH_PARITY_BASE" lib bin core tools agents.yaml | tar -x -C "$T/old" || return 1
  [ -f "$T/old/lib/gc.sh" ] || { echo "the base has no lib/gc.sh"; return 1; }
  ln -sf "$CEL_ROOT/tests/run.sh" "$T/old/tests/run.sh"
  tar -C "$T" -cf "$T/fx.tar" fx
}
_gpb_teardown() { _gpb_kill; rm -rf "$T"; }
_gpb_restore() { _gpb_kill; rm -rf "$GPB_FX" && tar -C "$T" -xf "$T/fx.tar"; }
_gpb_rex_row() { # <pane> <alias>: a Rex reviewer the roster lists, idle
  jq -nc --arg p "$1" --arg n "$2" --arg c "$GPB_FX/reviews/widget-pr-71" '{pane_id:$p, name:$n, agent:"pi", cwd:$c, agent_status:"idle", backend:"rex"}'
}
_gpb_roster() { # <row JSON...>
  jq -nc '{result:{agents:$ARGS.positional | map(fromjson)}}' --args "$@" > "$GPB_FX/roster.json"
}
_gpb_answer() { # <rc> <native proof's answer>
  printf '%s\n' "$2" > "$GPB_FX/answer.json"; printf '%s\n' "$1" > "$GPB_FX/answer.rc"
}
_gpb_retire_file() { printf '%s/cel/gc-reviewer-retire.json' "$XDG_STATE_HOME"; }

# The fixture as one case finds it; every case's native proof answers
# `retired` unless it says otherwise.
_gpb_case() { # <case>
  local f; f="$(_gpb_retire_file)"
  _gpb_answer 0 '{"status":"retired","reason":"runtime_exited_session_absent_evidence_preserved"}'
  case "$1" in
    roster-fails) : > "$GPB_FX/roster.fail" ;;
    registry-unreadable) printf 'not json\n' > "$CEL_REVIEWERS_STATE" ;;
    herdr) reviewers_write "$(reviewers_rows | jq 'map(.pane = "w1:p1" | del(.backend))')"
      _gpb_roster '{"pane_id":"w1:p1","name":"widget-pr-71-review","agent":"pi","cwd":"/fixture","agent_status":"idle"}' ;;
    two) reviewers_write "$(reviewers_rows | jq '. + [.[0] | .pane = "rex/widget-two/terminal"]')" ;;
    no-alias) reviewers_write "$(reviewers_rows | jq 'map(.agent = "")')" ;;
    retired) # a count the retirement ends
      jq -n '{"rex/widget-review/terminal widget-pr-71-review widget#71": {pane:"rex/widget-review/terminal",
        agent:"widget-pr-71-review", repo:"widget", pr:"71", since:1700000000, attempts:3, reason:"x", reported:false}}' > "$f" ;;
    qa) reviewers_record "$GPB_WS" widget 71 rex/widget-qa/terminal widget-pr-71-qa-browser "" "" "" browser qa
      _gpb_roster "$(_gpb_rex_row rex/widget-review/terminal widget-pr-71-review)" "$(_gpb_rex_row rex/widget-qa/terminal widget-pr-71-qa-browser)" ;;
    protected) _gpb_answer 3 '{"status":"protected","reason":"pending_reviewer_mail"}' ;;
    unknown) # the second attempt of two: reported
      _gpb_answer 2 '{"status":"unknown","reason":"unknown_pi_footer"}'
      jq -n '{"rex/widget-review/terminal widget-pr-71-review widget#71": {pane:"rex/widget-review/terminal",
        agent:"widget-pr-71-review", repo:"widget", pr:"71", since:1700000000, attempts:1, reason:"unknown_pi_footer", reported:false}}' > "$f" ;;
    not-json) _gpb_answer 0 'oops' ;;
    eligible) _gpb_answer 0 '{"status":"eligible","reason":"ready"}' ;;
    ended|ended-shown)
      _gpb_answer 2 '{"status":"unknown","reason":"runtime_generation_exited"}'
      [ "$1" = ended-shown ] || : > "$GPB_FX/block-gone" ;;
    elsewhere) # a row naming no workspace (none recorded, no repodir to tell
      # it by), and another workspace has the repo
      mkdir -p "$GPB_FX/other/repos/widget"
      printf 'name: other\nrepos:\n  - name: widget\n    url: git@github.com:someone/widget.git\n' > "$GPB_FX/other/workspace.yaml"
      registry_add other "$GPB_FX/other" ""
      reviewers_write "$(reviewers_rows | jq 'map(del(.workspace, .repodir))')"
      _gpb_roster '{"pane_id":"rex/widget-review/terminal","name":"widget-pr-71-review","agent":"pi","cwd":"/nowhere","agent_status":"gone","backend":"rex"}' ;;
  esac
}

# What one run leaves, beside its status and output.
_gpb_left() { # <out dir>
  jq -S 'if type == "array" then map(.started_at = "<clock>") else . end' "$CEL_REVIEWERS_STATE" > "$1/rows" 2>/dev/null || cp "$CEL_REVIEWERS_STATE" "$1/rows"
  jq -S 'map_values(if (.since | type) == "number" and .since != 1700000000 then .since = "<clock>" else . end)' \
    "$(_gpb_retire_file)" > "$1/retire" 2>/dev/null || : > "$1/retire"
  cat "$GPB_FX/asked" > "$1/asked" 2>/dev/null || : > "$1/asked"
}
_gpb_same() { # <case dir>: the first difference, said
  local f
  for f in rc out err rows retire asked; do
    if ! diff -u "$1/old/$f" "$1/new/$f" > "$T/diff"; then
      echo "${1##*/}: the bash and the Rust differ in $f:"; cat "$T/diff"; return 1
    fi
  done
}
# A reconcile now also says what Rex said of the terminal and where the
# reconcile was recorded - keys the bash never had. The rest of its answer is
# compared as before.
_gpb_without_reconcile_record() { # <out file>
  local t
  grep -q '"runtime_already_ended"' "$1" || return 0
  t="$(jq -rR 'if test("\"runtime_already_ended\"") then (fromjson | del(.terminal, .evidence) | tojson) else . end' "$1")" || return 1
  printf '%s\n' "$t" > "$1"
}

test_gc_bash_parity_doctor_lines() {
  _gpb_fixture || { _gpb_teardown; return 1; }
  local c o kept retire at rc side
  at="$((EPOCHSECONDS - 3630))"
  for c in none whole unreadable odd; do
    for side in old new; do
      _gpb_restore
      kept="$XDG_STATE_HOME/cel/gc-kept.json" retire="$(_gpb_retire_file)"
      case "$c" in
        whole)
          jq -n --argjson at "$at" '{owner:1, unidentified:2, at:$at, dry:true, repos:[
            {label:"demo/widget", clone:"/c/widget", total:1, removed:0, pruned:1, review:0, kept:[{r:"open-pr", n:1}], dry:true}, 3,
            {label:"demo/gadget", clone:"/c/gadget", total:4, removed:2, pruned:2, review:1, kept:[], dry:false}]}' > "$kept"
          jq -n '{"a":{status:"protected", agent:"widget-pr-71-review", pane:"rex/a/t", repo:"widget", pr:"71", since:86400, reason:"pending_reviewer_mail"},
            "b":{status:"unknown", agent:"x", repo:"widget", pr:"72", since:1, attempts:2},
            "c":{status:"protected", agent:"", pane:"rex/c/t", repo:"widget", pr:"73", since:1700000000, reason:"native_turn_active"},
            "d":[1],
            "e":{status:"protected", agent:"y", repo:"widget", pr:"74", since:"later", reason:"r"},
            "f":{status:"protected", agent:"z", repo:"widget", pr:"75", since:1, reason:"after the stop"}}' > "$retire" ;;
        unreadable) printf 'not json\n' > "$kept"; printf '[1]\n' > "$retire" ;;
        odd) printf '{"unidentified":2.5,"at":"soon","repos":[{"label":"x"}]}\n' > "$kept"; printf '{"a":{"status":"protected"}}\n' > "$retire" ;;
      esac
      o="$T/doctor/$c/$side"; mkdir -p "$o"; rc=0
      if [ "$side" = old ]; then /bin/bash "$T/old-run.sh" doctor > "$o/out" 2> "$o/err" || rc=$?
      else "$CEL_ROOT/bin/cel" gc doctor-lines > "$o/out" 2> "$o/err" || rc=$?; fi
      printf '%s\n' "$rc" > "$o/rc"; _gpb_left "$o"
    done
    _gpb_same "$T/doctor/$c" || { _gpb_teardown; return 1; }
    echo "doctor $c: rc $(cat "$T/doctor/$c/new/rc"), $(wc -l < "$T/doctor/$c/new/out") line(s) - same"
  done
  # every kind of line reached
  o="$T/doctor/whole/new/out"
  for c in "gc: 2 worktrees unidentified - cel gc --dry-run to see them" \
      "Rex reviewer widget-pr-71-review for widget#71 kept since 02 Jan 00:00 UTC: pending_reviewer_mail" \
      "Rex reviewer  for widget#73 kept since" "last gc sweep 60m ago, a dry run: demo/widget (/c/widget): 1 worktree, 0 would be removed, 1 stale entry would be pruned; kept 1 open-pr" \
      "demo/gadget (/c/gadget): 4 worktrees, 2 removed, 2 stale entries pruned, 1 left to the review-checkout pass"; do
    assert_contains "$(cat "$o")" "$c" || { _gpb_teardown; return 1; }
  done
  ! grep -q 'after the stop' "$o" || { echo "a reviewer past an unreadable since was listed"; _gpb_teardown; return 1; }
  _gpb_teardown
}

test_gc_bash_parity_retire_target() {
  _gpb_fixture || { _gpb_teardown; return 1; }
  local line c dry pr focus kind o side rc
  local -a args
  for line in "roster-fails 0" "registry-unreadable 0" "none 0 99" "herdr 0" "two 0" "no-alias 0" "retired 0" \
      "retired 1" "qa 0 71 browser qa" "protected 0" "unknown 0" "not-json 0" "eligible 0" "eligible 1" \
      "ended 0" "ended 1" "ended-shown 0" "elsewhere 0"; do
    read -r c dry pr focus kind <<<"$line"
    args=("$GPB_WS" widget "${pr:-71}" "$dry")
    [ -z "$focus" ] || args+=("$focus" "$kind")
    for side in old new; do
      _gpb_restore; _gpb_case "$c"
      o="$T/target/$c-$dry/$side"; mkdir -p "$o"; rc=0
      if [ "$side" = old ]; then /bin/bash "$T/old-run.sh" target "${args[@]}" > "$o/out" 2> "$o/err" || rc=$?
      else CEL_BRIDGE_TEST_STUBS="$GPB_STUBS" "$CEL_ROOT/bin/cel" gc retire-target "${args[@]}" > "$o/out" 2> "$o/err" || rc=$?; fi
      [ "$side" = old ] || _gpb_without_reconcile_record "$o/out"
      printf '%s\n' "$rc" > "$o/rc"; _gpb_left "$o"
    done
    _gpb_same "$T/target/$c-$dry" || { _gpb_teardown; return 1; }
    echo "target $c dry=$dry: rc $(cat "$T/target/$c-$dry/new/rc") $(jq -r '[.status, .reason] | join(" ")' "$T/target/$c-$dry/new/out" 2>/dev/null | tail -n1) - same"
  done
  # every case reached its own decision: <case>/<what it left>|<what it says>
  o="$T/target"
  for line in "roster-fails-0/out|native_inventory_unreadable" "none-0/out|no_reviewer_for_pull_request" \
      "herdr-0/out|herdr_reviewer_keeps_gc_path" "two-0/out|multiple_reviewers_for_pull_request" \
      "no-alias-0/out|reviewer_identity_missing" "retired-0/out|\"status\":\"retired\"" \
      "qa-0/asked|release widget 71 rex/widget-qa/terminal" "protected-0/retire|\"status\": \"protected\"" \
      "unknown-0/asked|could not be retired: unknown_pi_footer - 2 attempts since" \
      "not-json-0/out|invalid native retirement response" "eligible-0/out|native retirement phase did not match its result" \
      "eligible-1/out|\"status\":\"eligible\"" "ended-0/out|\"status\":\"reconciled\"" \
      "ended-1/out|\"status\":\"eligible\",\"reason\":\"runtime_already_ended\"" \
      "ended-shown-0/out|runtime_generation_exited" "elsewhere-0/out|no_reviewer_for_pull_request"; do
    c="${line%%|*}"
    assert_contains "$(cat "$o/${c%%/*}/new/${c#*/}")" "${line#*|}" || { _gpb_teardown; return 1; }
  done
  [ "$(jq length "$o/retired-0/new/rows")" = 0 ] && [ "$(jq length "$o/ended-1/new/rows")" = 1 ] \
    || { echo "a retirement or a dry reconcile left the wrong rows"; _gpb_teardown; return 1; }
  _gpb_teardown
}

# What b294 changed on purpose: a refusal about the workspace or its repo is on standard error (the bash wrote it to
# standard output), and an unknown workspace name is refused with a reason (the bash ended without a word). Put back
# where the bash had them, so that the rest compares; found on standard output, they are a failure.
_gpb_refusals_as_the_bash() { # <case folder>
  local moved='reviewer retirement requires --workspace outside\|reviewer retirement: repo is not in the requested workspace'
  ! grep -q "$moved" "$1/out" || { echo "a refusal about the workspace is on standard output"; return 1; }
  grep "$moved" "$1/err" >> "$1/out"
  sed -i -e "/$moved/d" -e "/workspace 'nosuch' is not in the registry/d" "$1/err"
}

test_gc_bash_parity_stop_reviewer() {
  _gpb_fixture || { _gpb_teardown; return 1; }
  local line c where n=0 o side rc dir
  local -a args
  for line in "retired|out|" "retired|out|widget" "retired|out|widget#x --workspace demo" "retired|out|widget#71 --bogus" \
      "retired|out|widget#71" "retired|out|widget#71 --workspace nosuch" "retired|out|nope#71 --workspace demo" \
      "retired|out|widget#71 --focus Bad --workspace demo" "retired|out|widget#99 --workspace demo" \
      "herdr|out|widget#71 --workspace demo" "retired|out|widget#71 --workspace demo" "retired|ws|widget#71" \
      "protected|out|widget#71 --workspace demo --dry-run" "ended|out|widget#71 --workspace demo --dry-run" \
      "ended|out|widget#71 --workspace demo" "qa|out|widget#71 --qa browser --workspace demo"; do
    IFS='|' read -r c where n <<<"$line"
    read -r -a args <<<"$n"
    n="$(printf '%s' "$line" | tr -c 'a-z0-9-' '_')"
    dir="$T"; [ "$where" = out ] || dir="$GPB_WS"
    for side in old new; do
      _gpb_restore; _gpb_case "$c"
      o="$T/stop/$n/$side"; mkdir -p "$o"; rc=0
      if [ "$side" = old ]; then (cd "$dir" && exec /bin/bash "$T/old-run.sh" stop "${args[@]}") > "$o/out" 2> "$o/err" || rc=$?
      else (cd "$dir" && CEL_BRIDGE_TEST_STUBS="$GPB_STUBS" exec "$CEL_ROOT/bin/cel" agent stop reviewer "${args[@]}") > "$o/out" 2> "$o/err" || rc=$?; fi
      [ "$side" = old ] || _gpb_without_reconcile_record "$o/out"
      # the two flags the bash never had (b230, b231) are the usage line's only new words
      [ "$side" = old ] || sed -i '/usage: cel agent stop reviewer/s/ \[--open-pr | --wedged\]$//' "$o/out" "$o/err"
      [ "$side" = old ] || _gpb_refusals_as_the_bash "$o" || { _gpb_teardown; return 1; }
      printf '%s\n' "$rc" > "$o/rc"; _gpb_left "$o"
    done
    _gpb_same "$T/stop/$n" || { _gpb_teardown; return 1; }
    echo "stop ${line#*|}: rc $(cat "$T/stop/$n/new/rc"), $(cat "$T/stop/$n/new/out" "$T/stop/$n/new/err" | tr '\n' ' ' | head -c 90) - same"
  done
  for line in "usage: cel agent stop reviewer" "reviewer retirement requires --workspace outside a registered workspace" \
      "reviewer retirement: repo is not in the requested workspace" "reviewer retirement: no unique recorded reviewer target" \
      "Herdr reviewers retain their canonical GC path" "would reconcile: runtime already ended" "reconciled: runtime already ended"; do
    grep -rqF -- "$line" "$T/stop" || { echo "no stop case said: $line"; _gpb_teardown; return 1; }
  done
  _gpb_teardown
}

# THE REAP'S RUNTIMES, one per pane in its own folder: <label> <comm> <pane
# and folder> <how it is marked: env, argv, none, other> [stubborn].
_gpb_spawn() {
  local d="$GPB_FX/wt/$3" role="$GPB_WS/.cel/role-reviewer.md" script="$GPB_FX/agent.sh"
  local -a env=(env --default-signal=INT "HERDR_PANE_ID=gpb:$3") argv
  mkdir -p "$d"
  [ "${5:-}" != stubborn ] || script="$GPB_FX/stubborn.sh"
  case "$4" in
    env) env+=("CEL_ROLE_FILE=$role" "CEL_WORKSPACE=$GPB_WS") ;;
    other) env+=("CEL_ROLE_FILE=$GPB_FX/elsewhere/.cel/role-reviewer.md" "CEL_WORKSPACE=$GPB_FX/elsewhere") ;;
  esac
  if [ "$2" = pi ]; then argv=("$GPB_FX/bin/pi" "$script"); else argv=(bash "$script"); fi
  [ "$4" != argv ] || argv+=(--role-file "$role")
  # --default-signal=INT: an async child of this shell has INT ignored
  (cd "$d" && exec "${env[@]}" "${argv[@]}") < "$GPB_FX/input" > /dev/null 2>&1 &
  printf '%s %s %s %s\n' "$1" "$!" "$2" "$3" >> "$GPB_FX/pids"
}
_gpb_kill() {
  local l p r
  if [ -f "${GPB_FX:-/nonexistent}/pids" ]; then
    while read -r l p r; do kill -9 "$p" 2>/dev/null || :; done < "$GPB_FX/pids"
  fi
  [ -z "${GPB_IN:-}" ] || { exec {GPB_IN}>&-; GPB_IN=""; }
  return 0
}
_gpb_row() { # <pane> <runtime> <status> <session JSON> <seq>
  jq -nc --arg p "gpb:$1" --arg c "$GPB_FX/wt/$1" --arg rt "$2" --arg s "$3" --argjson v "$4" --argjson q "$5" \
    '{pane_id:$p, name:("widget-" + ($p | ltrimstr("gpb:"))), agent:$rt, cwd:$c, agent_status:$s, terminal_id:("t-" + $p), state_change_seq:$q, agent_session:{value:$v}}'
}
_gpb_agents() { # <p7's seq>
  _gpb_roster "$(_gpb_row p1 pi idle '"s1"' 4)" "$(_gpb_row p2 bash idle '"s2"' 4)" "$(_gpb_row p3 pi working '"s3"' 4)" \
    "$(_gpb_row p4 pi idle '"s4"' 4)" "$(_gpb_row p5 pi idle '"s5"' 4)" "$(_gpb_row p6 pi idle null 4)" \
    "$(_gpb_row p7 pi idle '"s7"' "$1")" "$(_gpb_row p8 pi idle '"s8"' 4)" "$(_gpb_row p10 pi idle '"s10"' 4)"
}
_gpb_reap_restore() {
  local l p rt pane i
  _gpb_restore
  # no reviewer here: the sweep's reviewer pass has nothing to do
  reviewers_write '[]'; rm -f "$CEL_REX_STATE/widget-pr-71-review.json"
  mkfifo "$GPB_FX/input"; exec {GPB_IN}<>"$GPB_FX/input"
  : > "$GPB_FX/pids"
  _gpb_spawn P1 pi p1 env; _gpb_spawn P2 bash p2 argv; _gpb_spawn P3 pi p3 env; _gpb_spawn P4 pi p4 none
  _gpb_spawn P5 pi p5 env stubborn; _gpb_spawn P6 pi p6 env; _gpb_spawn P7 pi p7 env
  _gpb_spawn P8a pi p8 env; _gpb_spawn P8b pi p8 env; _gpb_spawn P10 pi p10 other
  : > "$GPB_FX/labels.sed"
  while read -r l p rt pane; do
    for ((i=0;i<200;i++)); do [ "$(cat "/proc/$p/comm" 2>/dev/null)" = "$rt" ] && break; sleep 0.01; done
    printf 's/pid %s /pid %s /g\ns/"pid":"%s"/"pid":"%s"/g\n' "$p" "$l" "$p" "$l" >> "$GPB_FX/labels.sed"
  done < "$GPB_FX/pids"
  # each pane's foreground group: its runtime alone, beside a shell (p8: two)
  while read -r pane; do
    awk -v p="$pane" '$4 == p {print $2}' "$GPB_FX/pids" \
      | jq -sc --arg p "gpb:$pane" '{result:{process_info:{pane_id:$p, shell_pid:1, foreground_process_group_id:.[0], foreground_processes:map({pid:.})}}}' \
      > "$GPB_FX/info/gpb:$pane"
  done < <(awk '{print $4}' "$GPB_FX/pids" | sort -u)
  _gpb_agents 4
}
# This checkout's proc root for the reap: the real /proc's processes of this
# user, its uptime <seconds>.
_gpb_proc() {
  local p="$T/proc" d; local -a own=()
  rm -rf "$p"; mkdir -p "$p/sys/kernel/random"
  cp /proc/sys/kernel/random/boot_id "$p/sys/kernel/random/boot_id"
  printf '%s.00 0.00\n' "$1" > "$p/uptime"
  for d in /proc/[0-9]*; do [ ! -O "$d" ] || own+=("$d"); done
  ln -s -t "$p" "${own[@]}"
}
_gpb_reap_run() { # <old|new> <out dir> <uptime> <dry 0|1>
  local o="$2" rc=0 l p r
  local -a dry=()
  [ "$4" = 0 ] || dry=(--dry-run)
  mkdir -p "$o"
  if [ "$1" = old ]; then GPB_UPTIME="$3" /bin/bash "$T/old-run.sh" reap 1 "$4" > "$o/raw" 2> "$o/err" || rc=$?
  else
    _gpb_proc "$3"
    CEL_PROC_DIR="$T/proc" CEL_BRIDGE_TEST_STUBS="$GPB_STUBS" "$CEL_ROOT/bin/cel" gc --reap 1 "${dry[@]}" > "$o/raw" 2> "$o/err" || rc=$?
  fi
  printf '%s\n' "$rc" > "$o/rc"
  { grep -E 'would reap idle|reaped idle|did not exit' "$o/raw" || :
    sed -n 's/.*[ ,]\([0-9][0-9]*\) agents reaped.*/gc: \1 agents reaped/p' "$o/raw"; } | sed -f "$GPB_FX/labels.sed" > "$o/out"
  # each clock as written - its key's own text - less the start times
  { jq -r '.idle | to_entries[] | "\(.key) \(.value)"' "$XDG_STATE_HOME/cel/gc-idle.json" 2>/dev/null || :; } \
    | sed -e 's/"start":"[0-9]*"/"start":"<start>"/' -f "$GPB_FX/labels.sed" | sort > "$o/idle"
  sleep 0.3   # a TERM delivered, not yet acted on
  while read -r l p r; do
    case "$(cut -d' ' -f3 "/proc/$p/stat" 2>/dev/null)" in ''|Z|X) printf '%s gone\n' "$l" ;; *) printf '%s running\n' "$l" ;; esac
  done < "$GPB_FX/pids" > "$o/left"
}
_gpb_reap_side() { # <old|new>
  local o="$T/reap/$1"
  _gpb_reap_restore
  _gpb_reap_run "$1" "$o/first" 100000 0
  # two hours on, and p7 resumed: herdr's sequence moved on
  _gpb_agents 5
  _gpb_reap_run "$1" "$o/dry" 107200 1
  _gpb_reap_run "$1" "$o/real" 107200 0
  _gpb_kill
}

test_gc_bash_parity_idle_reap() {
  _gpb_fixture || { _gpb_teardown; return 1; }
  _gpb_reap_side old
  _gpb_reap_side new
  local run f
  for run in first dry real; do
    for f in rc out idle left; do
      if ! diff -u "$T/reap/old/$run/$f" "$T/reap/new/$run/$f" > "$T/diff"; then
        echo "$run: the bash and the Rust differ in $f:"; cat "$T/diff"
        echo "-- bash stderr:"; tail -n 20 "$T/reap/old/$run/err"; echo "-- Rust stderr:"; tail -n 20 "$T/reap/new/$run/err"
        _gpb_teardown; return 1
      fi
    done
    echo "reap $run: $(tr '\n' ';' < "$T/reap/new/$run/out") $(grep -c running "$T/reap/new/$run/left") running - same"
  done
  # every runtime got its own decision
  local o="$T/reap/new"
  assert_eq "$(cat "$o/first/out")" "gc: 0 agents reaped" || { _gpb_teardown; return 1; }
  assert_eq "$(grep -c . "$o/first/idle")" 5 || { cat "$o/first/idle"; _gpb_teardown; return 1; }
  for f in "would reap idle plane pid P1 after 7200 observed idle seconds" "would reap idle plane pid P2 after 7200" \
      "would reap idle plane pid P5 after 7200" "would reap idle plane pid P6 after 7200" "gc: 4 agents reaped" \
      "reaped idle plane pid P1 after 7200 observed idle seconds" "reaped idle plane pid P2 after 7200" \
      "reaped idle plane pid P6 after 7200" "idle plane pid P5 did not exit - kept" "gc: 3 agents reaped"; do
    assert_contains "$(cat "$o/dry/out" "$o/real/out")" "$f" || { _gpb_teardown; return 1; }
  done
  [ "$(grep -c 'reap idle' "$o/dry/out")" = 4 ] && [ "$(grep -c 'reaped idle' "$o/real/out")" = 3 ] \
    || { cat "$o/dry/out" "$o/real/out"; _gpb_teardown; return 1; }
  assert_eq "$(tr '\n' ' ' < "$o/real/left")" "P1 gone P2 gone P3 running P4 running P5 running P6 gone P7 running P8a running P8b running P10 running " \
    || { _gpb_teardown; return 1; }
  # the resumed runtime's clock started again; the stubborn one's ended
  assert_contains "$(cat "$o/real/idle")" '"pid":"P7"' || { _gpb_teardown; return 1; }
  assert_eq "$(grep -c . "$o/real/idle")" 1 || { cat "$o/real/idle"; _gpb_teardown; return 1; }
  _gpb_teardown
}
