# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/registry.sh"
for _l in registry solo manifest orphans box run memory; do source "$CEL_ROOT/lib/$_l.sh"; done # the libraries cel gc's bridge loads
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

# REVIEWER CHECKOUTS GO WHEN THEIR PR IS LONG SETTLED. A finished reviewer's
# checkout is kept (`cel agent start reviewer` brings it back), so nothing removed
# them and they piled up by the hundred. `cel gc` removes one only when every
# fact holds: its PR merged or closed (asked of the repo's own forge; unreadable
# keeps it), more than CEL_REVIEW_CHECKOUT_KEEP_DAYS ago, no recorded reviewer
# of the PR, no pane, process cwd or open file in it, no retained Rex
# retirement packet citing it, and nothing of its own beyond ignored build
# output. Driven through `cel gc` (rust/crates/cel-gc/src/checkouts.rs) on
# real linked worktrees and the real /proc; only herdr (the roster) and gh
# (the forge) are executables stubbed first on PATH. Which own-uid processes
# may be unreadable, and what an smbd occupies, is cargo-tested in procs.rs.
_rc_fixture() { # [forge: github|forgejo]
  T="$(mktemp -d)"
  export HOME="$T/home" CEL_REVIEWERS_STATE="$T/reviewers.json" CEL_REGISTRY="$T/registry.yaml" \
    CEL_REVIEW_DIR="$T/reviews" CEL_REX_STATE="$T/rex" CEL_GC_REVIEW_CHECKOUT_STATE="$T/rc-state.json" \
    XDG_STATE_HOME="$T/state" XDG_DATA_HOME="$T/data"
  unset CEL_REVIEW_CHECKOUT_KEEP_DAYS CEL_GC_REVIEW_CHECKOUT_CAP
  rt_fixture_install
  mkdir -p "$HOME" "$T/ws/repos/widget" "$T/reviews" "$T/ws/.cel/reviews/pr-71" "$T/bin"
  if [ "${1:-github}" = forgejo ]; then
    printf 'name: rcws\nrepos:\n  - name: widget\n    url: git@forgejo.example:acme/widget.git\n    forge: forgejo\n    host: http://forgejo.example\n' > "$T/ws/workspace.yaml"
  else
    printf 'name: rcws\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' > "$T/ws/workspace.yaml"
  fi
  local r="$T/ws/repos/widget"
  git -C "$r" init -q
  printf 'node_modules/\n' > "$r/.gitignore"; printf 'x\n' > "$r/README"
  git -C "$r" add .gitignore README
  git -C "$r" -c user.email=t@t -c user.name=t commit -q -m base
  git -C "$r" update-ref refs/remotes/origin/main HEAD
  registry_add rcws "$T/ws" ""
  # the verdict and evidence that live elsewhere, which nothing here touches
  printf '{"widget#71":{"verdict":"approved","head":"x"}}\n' > "$T/ws/.cel/solo-reviews.json"
  printf 'notes\n' > "$T/ws/.cel/reviews/pr-71/role-reviewer.md"
  # GC_CLOSED_RAW, when set, is the closedAt the forge states verbatim;
  # GC_GH_NUMBER/GC_GH_URL override the PR it names; GC_GH_SIDE runs while
  # the forge is being asked - something changing between the pass's first
  # look and the removal. RC_CO is the checkout a side effect acts on.
  unset GC_CLOSED_RAW GC_GH_NUMBER GC_GH_URL GC_GH_SIDE RC_CO
  export GC_PR_STATE=MERGED GC_CLOSED_DAYS=10 GC_GH="$T/gh" GC_CLONE="$r" T \
    GC_CLOSED_RAW GC_GH_NUMBER GC_GH_URL GC_GH_SIDE RC_CO
  : > "$GC_GH"
  printf '{"result":{"agents":[]}}' > "$T/roster.json"
  # The roster: $T/roster.json; once $T/roster.later exists, every read after
  # the sweep's first gets that instead.
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[]}}';;
  "pane list") printf '{"result":{"panes":[]}}';;
  "agent list")
    if [ -f "$T/roster.later" ] && [ -f "$T/roster.seen" ]; then cat "$T/roster.later"
    else : > "$T/roster.seen"; cat "$T/roster.json"; fi;;
  *) exit 1;;
esac
SH
  # One PR asked by number (`pr view N --repo S --json F`), logged to GC_GH;
  # the batched GraphQL lookup is refused, so the per-PR call answers.
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view") ;;
  *) exit 1;;
esac
printf '%s\n' "$*" >> "$GC_GH"
[ -z "${GC_GH_SIDE:-}" ] || eval "$GC_GH_SIDE"
[ "$GC_PR_STATE" != UNKNOWN ] || exit 1
at="" n="${GC_GH_NUMBER:-$3}"
[ "$GC_PR_STATE" = OPEN ] || at="$(date -u -d "-$GC_CLOSED_DAYS days" +%Y-%m-%dT%H:%M:%SZ)"
[ -z "${GC_CLOSED_RAW+set}" ] || at="$GC_CLOSED_RAW"
jq -n --arg s "$GC_PR_STATE" --arg at "$at" --arg h "$(git -C "$GC_CLONE" rev-parse HEAD)" \
  --argjson n "$n" --arg u "${GC_GH_URL:-https://github.com/acme/widget/pull/$n}" \
  '{state:$s, closedAt:(if $at == "" then null else $at end), mergedAt:(if $s == "MERGED" and $at != "" then $at else null end),
    headRefOid:$h, number:$n, url:$u}'
SH
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  export PATH="$T/bin:$PATH"
}

_rc_checkout() { # <name> -> path: a detached linked worktree, as reviewer_checkout_make makes it
  local p="$T/reviews/$1"
  git -C "$T/ws/repos/widget" worktree add -q --detach "$p" HEAD
  mkdir -p "$p/node_modules/dep"; printf 'build output\n' > "$p/node_modules/dep/index.js"
  printf '%s' "$p"
}

_rc_run() { # <dry 0|1> -> `cel gc`'s output in $T/out; the pass's line in $T/line
  local a=()
  rm -f "$T/roster.seen"
  [ "$1" -eq 0 ] || a=(--dry-run)
  "$CEL_ROOT/bin/cel" gc "${a[@]}" > "$T/out" 2>&1
  grep '^gc: review checkouts:' "$T/out" > "$T/line" || : > "$T/line"
}

# What the pass removed (or would), from its summary line.
_rc_removed() { sed -nE 's/^gc: review checkouts: (would remove|removed) ([0-9]+) .*/\2/p' "$T/line"; }

# The forge lookups this pass made (its fields name closedAt).
_rc_asked() { grep -c 'closedAt' "$GC_GH"; }

_rc_gone() { # <path>: removed from disk AND from the clone's worktree list
  [ ! -e "$1" ] || { echo "$1 still on disk"; return 1; }
  ! command git -C "$T/ws/repos/widget" worktree list --porcelain | grep -qxF "worktree $1" \
    || { echo "$1 still registered as a worktree"; return 1; }
}

test_rc_removes_a_merged_checkout_closed_longer_ago_than_the_window() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  _rc_run 0
  _rc_gone "$co" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_eq "$(_rc_removed)" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  ! grep -q '(~0)' "$T/line" || { echo "no space counted"; cat "$T/line"; rm -rf "$T"; return 1; }
  # (its age: the pass's clock is read before the forge is asked, so 9 or 10 days)
  assert_contains "$(cat "$T/out")" "removed review checkout $co (widget#71 MERGED " || { cat "$T/out"; rm -rf "$T"; return 1; }
  grep -qE 'MERGED (9|10)d ago, ~[0-9.]+K freed\)$' "$T/out" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$GC_GH")" "pr view 71 --repo acme/widget" || { rm -rf "$T"; return 1; }
  # the verdict file and the evidence directory are untouched
  assert_eq "$(cat "$T/ws/.cel/solo-reviews.json")" '{"widget#71":{"verdict":"approved","head":"x"}}' || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/ws/.cel/reviews/pr-71/role-reviewer.md")" notes || { rm -rf "$T"; return 1; }
  # only answers about checkouts still here are remembered
  assert_eq "$(cat "$CEL_GC_REVIEW_CHECKOUT_STATE")" '{}' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rc_closed_unmerged_pr_counts_as_settled_too() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71-review-security)"
  GC_PR_STATE=CLOSED
  _rc_run 0
  _rc_gone "$co" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rc_keeps_an_open_prs_checkout() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  GC_PR_STATE=OPEN
  _rc_run 0
  [ -d "$co" ] || { echo "an open PR's checkout was removed"; rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/line")" "gc: review checkouts: removed 0 (~0), kept 1 (1 open-pr)" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" ", 0 review checkouts removed (~0 freed)" || { cat "$T/out"; rm -rf "$T"; return 1; }
  # what the forge said is remembered, keyed by the checkout
  assert_eq "$(jq -r --arg k "$co" '.[$k].state' "$CEL_GC_REVIEW_CHECKOUT_STATE")" OPEN || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rc_keeps_a_checkout_whose_pr_closed_inside_the_window() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  GC_CLOSED_DAYS=1
  _rc_run 0
  [ -d "$co" ] || { echo "a PR closed a day ago lost its checkout"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 recent" || { cat "$T/out"; rm -rf "$T"; return 1; }
  # the window is the knob: at 0 days the same checkout goes
  : > "$CEL_GC_REVIEW_CHECKOUT_STATE"
  CEL_REVIEW_CHECKOUT_KEEP_DAYS=0 _rc_run 0
  _rc_gone "$co" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rc_keeps_a_checkout_a_process_stands_in_or_holds_a_file_open() {
  _rc_fixture
  local co p how
  for how in cwd fd; do
    co="$(_rc_checkout "widget-pr-7$([ "$how" = cwd ] && echo 1 || echo 2)")"
    if [ "$how" = cwd ]; then ( cd "$co" && exec sleep 30 ) >/dev/null 2>&1 & p=$!
    else ( cd / && exec sleep 30 < "$co/README" ) >/dev/null 2>&1 & p=$!; fi
    sleep 0.3
    _rc_run 0
    kill "$p" 2>/dev/null; wait "$p" 2>/dev/null || true
    [ -d "$co" ] || { echo "$how: removed under a live process"; cat "$T/out"; rm -rf "$T"; return 1; }
    assert_contains "$(cat "$T/line")" "1 live" || { echo "$how"; cat "$T/out"; rm -rf "$T"; return 1; }
    command git -C "$T/ws/repos/widget" worktree remove --force "$co"
  done
  rm -rf "$T"
}

test_rc_keeps_a_checkout_a_pane_stands_in_or_a_reviewer_is_recorded_for() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  jq -nc --arg c "$co/src" '{result:{agents:[{pane_id:"w1:p9",name:"editor",cwd:$c,agent_status:"working"}]}}' > "$T/roster.json"
  _rc_run 0
  [ -d "$co" ] || { echo "removed under a pane"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 live" || { cat "$T/out"; rm -rf "$T"; return 1; }
  # a reviewer at work elsewhere, recorded for the PR
  jq -nc --arg c "$T/ws" '{result:{agents:[{pane_id:"w1:p3",name:"widget-pr-71-review",cwd:$c,agent_status:"working"}]}}' > "$T/roster.json"
  reviewers_record "$T/ws" widget 71 w1:p3 widget-pr-71-review "$co"
  _rc_run 0
  [ -d "$co" ] || { echo "removed under a recorded reviewer"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 reviewer" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_eq "$(_rc_asked)" 0 || { echo "the forge was asked for a checkout already kept"; rm -rf "$T"; return 1; }
  # an unreadable roster proves nothing: kept
  reviewers_write '[]'; printf '{"oops":true}' > "$T/roster.later"
  _rc_run 0
  [ -d "$co" ] || { echo "removed on an unreadable roster"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "review checkouts: the agent roster is unreadable - every one kept" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" ", review checkouts kept (the agent roster is unreadable)" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rc_keeps_a_checkout_a_retained_rex_retirement_packet_cites() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  _rc_packet "$co" widget-pr-71-review
  _rc_run 0
  [ -d "$co" ] || { echo "removed a checkout a retirement packet cites"; cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 evidence" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A FOLDER OF PACKETS GC CANNOT READ IN FULL JUDGES NOTHING. Here the folder is readable by
# others (unsafe, so refused whole): the one checkout is still kept, as evidence, and gc says
# once that it could not read the packets - not "no packet cites it".
test_rc_keeps_every_checkout_when_the_retirement_packets_cannot_be_read_in_full() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  _rc_packet "$co" widget-pr-71-review
  # the packet is for another checkout: only a failed read could keep this one
  mv "$T/rex/retirements/widget-pr-71-review.json" "$T/rex/retirements/other.json"
  sed -i "s#$co#$T/elsewhere#g" "$T/rex/retirements/other.json"
  chmod 755 "$T/rex/retirements"
  _rc_run 0
  chmod 700 "$T/rex/retirements"
  [ -d "$co" ] || { echo "removed a checkout while the packets could not be read"; cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 evidence" || { cat "$T/out"; rm -rf "$T"; return 1; }
  [ "$(grep -c 'could not be read in full' "$T/out")" = 1 ] || { echo "not said exactly once"; cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE PER-CHECKOUT VETO FAILS CLOSED TOO. "Not cited" is something retire.mjs says out loud
# (`clear`); a node that is missing (127), a script that fails to run or throws (1), or one
# killed says nothing, and the checkout stays - in gc's final check and in the land/close
# path (_reviewer_worktree_drop). Each case is red on a status-only veto.
test_rc_keeps_the_checkout_when_the_one_checkout_lookup_cannot_run() {
  local mode co
  for mode in 'exit 127' 'exit 1' 'kill -KILL $$'; do
    _rc_fixture
    co="$(_rc_checkout widget-pr-71)"
    printf '#!/usr/bin/env bash\ncase "${1##*/}" in retire.mjs) %s;; esac\nexec "%s" "$@"\n' "$mode" "$(command -v node)" > "$T/bin/node"
    chmod +x "$T/bin/node"
    _rc_run 0
    [ -d "$co" ] || { echo "removed a checkout when the lookup could not run ($mode)"; cat "$T/out"; rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
  # with a working lookup and no packet the same pass removes it (the control)
  _rc_fixture
  co="$(_rc_checkout widget-pr-71)"
  _rc_run 0
  _rc_gone "$co" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rc_land_and_close_keep_a_checkout_when_the_lookup_cannot_run() {
  local mode co
  source "$CEL_ROOT/lib/reviewer-retirement.sh"
  for mode in 'exit 127' 'exit 1' 'kill -KILL $$' 'none'; do
    _rc_fixture
    co="$(_rc_checkout widget-pr-71)"
    if [ "$mode" = none ]; then
      # retire.mjs cannot load: CEL_ROOT names a folder without it
      mkdir -p "$T/empty-root"
      ( CEL_ROOT="$T/empty-root" _reviewer_worktree_drop "$T/ws/repos/widget" "$co" ) >/dev/null 2>&1 && { echo "dropped with no retire.mjs"; rm -rf "$T"; return 1; }
    else
      printf '#!/usr/bin/env bash\ncase "${1##*/}" in retire.mjs) %s;; esac\nexec "%s" "$@"\n' "$mode" "$(command -v node)" > "$T/bin/node"
      chmod +x "$T/bin/node"
      _reviewer_worktree_drop "$T/ws/repos/widget" "$co" >/dev/null 2>&1 && { echo "dropped when the lookup could not run ($mode)"; rm -rf "$T"; return 1; }
    fi
    [ -d "$co" ] || { echo "removed ($mode)"; rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
  # the control: a lookup that works and finds no packet lets it go
  _rc_fixture
  co="$(_rc_checkout widget-pr-71)"
  _reviewer_worktree_drop "$T/ws/repos/widget" "$co" >/dev/null 2>&1 || { echo "the control was kept"; rm -rf "$T"; return 1; }
  _rc_gone "$co" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rc_keeps_a_checkout_whose_pr_state_cannot_be_read() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  GC_PR_STATE=UNKNOWN
  _rc_run 0
  [ -d "$co" ] || { echo "removed on an unreadable PR"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 unknown" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A FORGEJO REPO'S PR IS ASKED OF FORGEJO (forge_pr_view as the workspace),
# never of gh, whose mirror numbers other PRs the same; the answer must name
# exactly this owner/name and PR.
test_rc_resolves_a_forgejo_repo_through_its_forge() {
  local url co
  for url in http://forgejo.example/acme/widget/pulls/71 http://forgejo.example/other/widget/pulls/71; do
    _rc_fixture forgejo
    co="$(_rc_checkout widget-pr-71)"
    export GC_FJ="$T/fj" GC_FJ_URL="$url"; : > "$GC_FJ"
    cat > "$T/stubs.sh" <<'SH'
forge_pr_view() {
  printf '%s\n' "$*" >> "$GC_FJ"
  jq -nc --arg u "$GC_FJ_URL" --arg at "$(date -u -d '-10 days' +%Y-%m-%dT%H:%M:%SZ)" \
    '{number:71, state:"merged", head_sha:"1111111111111111111111111111111111111111", head_ref:"feature", url:$u, merged_at:$at, closed_at:$at}'
}
SH
    CEL_BRIDGE_TEST_STUBS="$T/stubs.sh" _rc_run 0
    assert_eq "$(cat "$GC_GH")" "" || { echo "gh was asked"; rm -rf "$T"; return 1; }
    assert_eq "$(sort -u "$GC_FJ")" "$T/ws widget 71" || { rm -rf "$T"; return 1; }
    case "$url" in
      */acme/*) _rc_gone "$co" || { cat "$T/out"; rm -rf "$T"; return 1; } ;;
      *) [ -d "$co" ] || { echo "removed on another repository's PR"; rm -rf "$T"; return 1; } ;;
    esac
    rm -rf "$T"
  done
}

# NOTHING UNIQUE IS LOST. Ignored build output goes with the checkout; a file
# of its own - untracked or modified - keeps it, and the pass names it.
test_rc_keeps_and_lists_a_checkout_with_files_of_its_own() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  printf 'my notes\n' > "$co/notes.txt"
  _rc_run 0
  [ -e "$co/notes.txt" ] || { echo "an untracked file was deleted"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "review checkout kept - look at it: $co (1 untracked or modified: notes.txt)" \
    || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm "$co/notes.txt"; printf 'changed\n' > "$co/README"
  _rc_run 0
  assert_eq "$(cat "$co/README")" changed || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "README" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# ONE PASS IS BOUNDED: at most CEL_GC_REVIEW_CHECKOUT_CAP checkouts are asked
# of the forge (and so removed) per pass, oldest first; the rest wait.
test_rc_one_pass_asks_and_removes_at_most_the_cap() {
  _rc_fixture
  local a b c
  a="$(_rc_checkout widget-pr-71)"; touch -d '-3 days' "$a"
  b="$(_rc_checkout widget-pr-72)"; touch -d '-2 days' "$b"
  c="$(_rc_checkout widget-pr-73)"; touch -d '-1 days' "$c"
  CEL_GC_REVIEW_CHECKOUT_CAP=2 _rc_run 0
  assert_eq "$(_rc_removed)" 2 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_eq "$(_rc_asked)" 2 || { rm -rf "$T"; return 1; }
  _rc_gone "$a" && _rc_gone "$b" || { rm -rf "$T"; return 1; }
  [ -d "$c" ] || { echo "the newest went first"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 deferred" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# What the forge said is remembered so the cap is spent on news: an open PR is
# asked again after an hour, a recent close not until its window has passed.
# Removal itself never rests on the memory - it is always a fresh answer.
test_rc_remembers_open_and_recent_answers_between_passes() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  GC_PR_STATE=OPEN
  _rc_run 0; _rc_run 0
  assert_eq "$(_rc_asked)" 1 || { rm -rf "$T"; return 1; }
  GC_PR_STATE=MERGED GC_CLOSED_DAYS=1
  jq '.[].at -= 7200' "$CEL_GC_REVIEW_CHECKOUT_STATE" > "$T/s" && mv "$T/s" "$CEL_GC_REVIEW_CHECKOUT_STATE"
  _rc_run 0; _rc_run 0
  assert_eq "$(_rc_asked)" 2 || { rm -rf "$T"; return 1; }
  [ -d "$co" ] || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_rc_dry_run_removes_nothing_writes_nothing_and_says_what_would_go() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-71)"
  _rc_run 1
  [ -d "$co" ] || { echo "a dry run removed a checkout"; rm -rf "$T"; return 1; }
  [ ! -e "$CEL_GC_REVIEW_CHECKOUT_STATE" ] || { echo "a dry run wrote state"; rm -rf "$T"; return 1; }
  assert_eq "$(_rc_removed)" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "would remove review checkout $co (widget#71 MERGED " || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" ", 1 review checkouts would be removed (~" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A DRY RUN READS THE PACKETS ONCE, NOT ONCE PER CANDIDATE. Four standing checkouts whose
# reviews are retired and whose PRs ended are all candidates; the bridge's retire.mjs is
# started once for the pass's read and at most once more for the final check - never once per
# candidate (the final check of each asked it, and 150 candidates took minutes). A `node` first
# on PATH logs each retire.mjs it starts.
test_rc_dry_run_reads_the_retirement_packets_once_for_all_its_candidates() {
  _rc_fixture
  local real n co i
  real="$(command -v node)"
  printf '#!/usr/bin/env bash\ncase "${1##*/}" in retire.mjs) printf "%%s\\n" "$2" >> "$T/node.log";; esac\nexec "%s" "$@"\n' "$real" > "$T/bin/node"
  chmod +x "$T/bin/node"
  : > "$T/node.log"
  for n in 71 72 73 74; do
    co="$(_rc_checkout widget-pr-$n)"
    _rc_packet "$co" "widget-pr-$n-packet"
    jq '. + {version:3, remote:{state:"MERGED"}, tasks:{root:"x", files:[]}}' "$T/rex/retirements/widget-pr-$n-packet.json" > "$T/p.json" \
      && (umask 077 && cat "$T/p.json" > "$T/rex/retirements/widget-pr-$n-packet.json")
    jq -n --arg p "$T/rex/retirements/widget-pr-$n-packet.json" '{version:1, stage:"retired", prepared:$p, processesExited:true, artifactsPreserved:true}' \
      > "$T/rex/retirements/widget-pr-$n.retired.json"
    chmod 600 "$T/rex/retirements/widget-pr-$n.retired.json"
    # known merged long ago, so what each holds is read first
    jq --arg k "$co" --argjson c "$(( $(date +%s) - 864000 ))" '. + {($k): {state:"MERGED", at:0, closed:$c}}' \
      "${CEL_GC_REVIEW_CHECKOUT_STATE}" > "$T/st.json" 2>/dev/null || jq -n --arg k "$co" --argjson c "$(( $(date +%s) - 864000 ))" '{($k): {state:"MERGED", at:0, closed:$c}}' > "$T/st.json"
    cp "$T/st.json" "$CEL_GC_REVIEW_CHECKOUT_STATE"
  done
  local before; before="$(find "$T/rex" -type f | sort | xargs cat | sha256sum)"
  _rc_run 1
  assert_eq "$(_rc_removed)" 4 || { cat "$T/out"; rm -rf "$T"; return 1; }
  [ "$before" = "$(find "$T/rex" -type f | sort | xargs cat | sha256sum)" ] || { echo "a dry run changed the packets"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^--checkout-preserved$' "$T/node.log")" 0 || { cat "$T/node.log"; rm -rf "$T"; return 1; }
  [ "$(grep -c '^--checkouts-preserved$' "$T/node.log")" -ge 1 ] && [ "$(wc -l < "$T/node.log")" -le 2 ] \
    || { echo "the packets were read $(wc -l < "$T/node.log") times for 4 candidates:"; cat "$T/node.log"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

_rc_packet() { # <checkout> <file name>: a retained Rex retirement packet citing it
  (umask 077 && mkdir -p "$T/rex/retirements")
  jq -n --arg c "$1" --arg r "$T/rex/widget-pr-71-review.json" \
    '{version:1, stage:"prepared", identity:{backend:"rex", role:"reviewer", agent:"pi", name:"widget-pr-71-review", cwd:$c},
      checkout:{path:$c}, artifacts:{cwd:$c}, receipt:{path:$r}}' > "$T/rex/retirements/$2.json"
  chmod 600 "$T/rex/retirements/$2.json"
}

# EVERY VETO IS ASKED AGAIN RIGHT BEFORE THE REMOVE. The pass reads a checkout
# once to choose it (here: already known merged long ago, so what it holds is
# read before the forge is asked), then spends a forge lookup; whatever
# appears in that window - a file, a commit, a retirement packet, a reviewer
# row, a process, a symlink in its place - keeps it. The side effect runs in
# the gh stub, a process of its own: what it needs is ready made.
test_rc_every_veto_is_taken_again_adjacent_to_the_removal() {
  local c co want
  for c in 'late.txt|unique' 'commit|unique' 'packet|evidence' 'row|reviewer' 'process|live' 'symlink|unresolved'; do
    _rc_fixture
    co="$(_rc_checkout widget-pr-71)"; RC_CO="$co"
    jq -n --arg k "$co" --argjson c "$(( $(date +%s) - 864000 ))" '{($k): {state:"MERGED", at:0, closed:$c}}' > "$CEL_GC_REVIEW_CHECKOUT_STATE"
    want="${c#*|}"
    case "${c%%|*}" in
      late.txt) GC_GH_SIDE='printf "mine\n" > "$RC_CO/late.txt"' ;;
      commit)   GC_GH_SIDE='git -C "$RC_CO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m mine' ;;
      packet)   (_rc_packet "$co" late && mv "$T/rex/retirements/late.json" "$T/late.json")
                GC_GH_SIDE='mv "$T/late.json" "$T/rex/retirements/late.json"' ;;
      row)      CEL_REVIEWERS_STATE="$T/late-rows.json" reviewers_record "$T/ws" widget 71 w1:p3 widget-pr-71-review "$co"
                GC_GH_SIDE='cp "$T/late-rows.json" "$CEL_REVIEWERS_STATE"' ;;
      process)  GC_GH_SIDE='( cd "$RC_CO" && exec sleep 30 ) >/dev/null 2>&1 & printf "%s" "$!" > "$T/late.pid"; sleep 0.3' ;;
      symlink)  GC_GH_SIDE='mv "$RC_CO" "$RC_CO.real" && ln -s "$RC_CO.real" "$RC_CO"' ;;
    esac
    rm -f "$T/late.pid"
    _rc_run 0
    [ ! -s "$T/late.pid" ] || kill "$(cat "$T/late.pid")" 2>/dev/null || true
    assert_eq "$(_rc_asked)" 1 || { echo "$c: the forge was not asked"; cat "$T/out"; rm -rf "$T"; return 1; }
    assert_eq "$(_rc_removed)" 0 || { echo "$c: removed"; cat "$T/out"; rm -rf "$T"; return 1; }
    if [ "${c%%|*}" = symlink ]; then [ -d "$co.real" ] || { echo "symlink: target removed"; rm -rf "$T"; return 1; }
    else [ -d "$co" ] && [ ! -L "$co" ] || { echo "$c: checkout gone"; rm -rf "$T"; return 1; }; fi
    assert_contains "$(cat "$T/line")" "1 $want" || { echo "$c"; cat "$T/out"; rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
}

# A CLOSE TIME IS AN INSTANT THE FORGE STATED. `date -d` would read "now",
# "@0" or "1 year ago", and Forgejo's zero time as ancient; none of those, an
# empty one, a date alone or one before 2000 is a close time: kept. A real
# ISO-8601 instant with an offset is one.
test_rc_only_an_iso_close_time_from_2000_on_counts() {
  local raw co
  for raw in '0001-01-01T00:00:00Z' '' 'now' '@0' '1 year ago' '2026-11-01' '1999-12-31T00:00:00Z' 'junk'; do
    _rc_fixture
    co="$(_rc_checkout widget-pr-71)"
    GC_CLOSED_RAW="$raw"
    _rc_run 0
    [ -d "$co" ] || { echo "removed on closedAt '$raw'"; rm -rf "$T"; return 1; }
    assert_contains "$(cat "$T/line")" "1 unknown" || { echo "'$raw'"; cat "$T/out"; rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
  _rc_fixture
  co="$(_rc_checkout widget-pr-71)"
  GC_CLOSED_RAW="$(TZ=Pacific/Auckland date -d '-10 days' +%Y-%m-%dT%H:%M:%S%:z)"
  _rc_run 0
  _rc_gone "$co" || { echo "an offset ISO time was refused: $GC_CLOSED_RAW"; cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A REVIEWER STARTING NOW WINS. The final check and the remove hold the lock
# `cel agent start` holds while it starts an agent (<rex state>/launch.lock): while a
# launch holds it past CEL_GC_LAUNCH_LOCK_WAIT, the checkout is kept as busy.
test_rc_a_launch_in_progress_keeps_the_checkout() {
  _rc_fixture
  local co p; co="$(_rc_checkout widget-pr-71)"
  (umask 077 && mkdir -p "$T/rex")
  ( exec 9>>"$T/rex/launch.lock"; flock 9; exec sleep 30 ) >/dev/null 2>&1 & p=$!
  sleep 0.3
  CEL_GC_LAUNCH_LOCK_WAIT=1 _rc_run 0
  kill "$p" 2>/dev/null; wait "$p" 2>/dev/null || true
  [ -d "$co" ] || { echo "removed while a launch held the lock"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 busy" || { cat "$T/out"; rm -rf "$T"; return 1; }
  _rc_run 0
  _rc_gone "$co" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# GC ON ITS OWN TIMER NEVER ACTS BESIDE A TICK STEP. cel-steward-gc.timer
# runs `cel steward --step gc --wait`, under the tick's claim: a steward step
# holding it - here one bringing a reviewer for widget#71 back in its
# long-settled checkout, whose row, pane and process land a moment after the
# step begins - is waited for, and gc then finds that reviewer and keeps the
# checkout. The same sweep run beside the step, outside the claim (`cel gc`,
# as by hand), takes the checkout in that moment: what the claim prevents.
test_rc_gc_on_its_own_timer_waits_for_a_step_bringing_a_reviewer_back() {
  local co step mode rc src
  for mode in claim beside; do
    _rc_fixture
    co="$(_rc_checkout widget-pr-71)"; RC_CO="$co"
    jq -n --arg k "$co" --argjson c "$(( $(date +%s) - 864000 ))" '{($k): {state:"MERGED", at:0, closed:$c}}' > "$CEL_GC_REVIEW_CHECKOUT_STATE"
    export RC_MODE="$mode"
    cat > "$T/stubs.sh" <<'SH'
declare -F reviewers_record >/dev/null || . "$CEL_ROOT/lib/run.sh"
_steward_lane_duplicates() {
  : > "$T/step.started"
  # beside the claim, the sweep is let run first; under it nothing else runs
  if [ "$RC_MODE" = beside ]; then
    local i=0; until [ -e "$T/gc.done" ] || [ "$i" -ge 300 ]; do sleep 0.1; i=$((i + 1)); done
  else sleep 1; fi
  reviewers_record "$T/ws" widget 71 w1:p3 widget-pr-71-review "$RC_CO"
  jq -nc --arg c "$RC_CO" '{result:{agents:[{pane_id:"w1:p3",name:"widget-pr-71-review",cwd:$c,agent_status:"working"}]}}' > "$T/roster.json"
  ( cd "$RC_CO" && exec sleep 30 ) >/dev/null 2>&1 &
  printf '%s' "$!" > "$T/reviewer.pid"
}
SH
    CEL_BRIDGE_TEST_STUBS="$T/stubs.sh" "$CEL_ROOT/bin/cel" steward --step lane_duplicates > "$T/step.out" 2>&1 &
    step=$!
    until [ -e "$T/step.started" ] || ! kill -0 "$step" 2>/dev/null; do sleep 0.05; done
    rc=0
    if [ "$mode" = claim ]; then "$CEL_ROOT/bin/cel" steward --step gc --wait > "$T/out" 2>&1 || rc=$?
    else "$CEL_ROOT/bin/cel" gc --reap 12 > "$T/out" 2>&1 || rc=$?; fi
    : > "$T/gc.done"
    src=0; wait "$step" || src=$?
    [ ! -s "$T/reviewer.pid" ] || kill "$(cat "$T/reviewer.pid")" 2>/dev/null || true
    assert_eq "$rc" 0 || { echo "$mode"; cat "$T/out"; rm -rf "$T"; return 1; }
    grep '^gc: review checkouts:' "$T/out" > "$T/line" || : > "$T/line"
    if [ "$mode" = claim ]; then
      assert_eq "$src" 0 || { echo "the step failed"; cat "$T/step.out"; rm -rf "$T"; return 1; }
      assert_contains "$(cat "$T/out")" "\`cel steward --step lane_duplicates\` is already running (pid " \
        || { cat "$T/out"; rm -rf "$T"; return 1; }
      assert_contains "$(cat "$T/out")" ") - this one waits for it, up to 300s" \
        || { cat "$T/out"; rm -rf "$T"; return 1; }
      [ -d "$co" ] || { echo "gc removed the checkout a step was bringing a reviewer back in"; cat "$T/out"; rm -rf "$T"; return 1; }
      assert_eq "$(cat "$T/line")" "gc: review checkouts: removed 0 (~0), kept 1 (1 reviewer)" || { cat "$T/out"; rm -rf "$T"; return 1; }
    else
      _rc_gone "$co" || { echo "beside the step, gc did not take the checkout - the hazard is not shown"; cat "$T/out"; rm -rf "$T"; return 1; }
      assert_eq "$(_rc_removed)" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
    fi
    rm -rf "$T"
  done
  unset RC_MODE
}

# GITHUB'S ANSWER MUST BE THIS PR, as Forgejo's must: its number, and its url
# ending in /<owner>/<name>/pull/<n>.
test_rc_a_github_answer_naming_another_pr_or_repo_keeps_the_checkout() {
  local c co
  for c in 'number|72' 'url|https://github.com/acme/other/pull/71' 'url|https://github.com/acme/widget/pull/711'; do
    _rc_fixture
    co="$(_rc_checkout widget-pr-71)"
    case "${c%%|*}" in number) GC_GH_NUMBER="${c#*|}" ;; url) GC_GH_URL="${c#*|}" ;; esac
    _rc_run 0
    [ -d "$co" ] || { echo "$c: removed"; rm -rf "$T"; return 1; }
    assert_contains "$(cat "$T/line")" "1 unknown" || { echo "$c"; cat "$T/out"; rm -rf "$T"; return 1; }
    assert_contains "$(cat "$GC_GH")" "number,url" || { rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
}

# A PRIVATE CLONE (no worktree of the repo's clone) is named by its directory
# alone, so it goes only when it proves it is that PR's: HEAD at or behind the
# PR's head, or cloned from the repo. One that cannot is kept and named.
test_rc_a_private_clone_goes_only_when_it_is_the_prs() {
  _rc_fixture
  local ok other
  ok="$T/reviews/widget-pr-75"
  git clone -q "$T/ws/repos/widget" "$ok"
  other="$T/reviews/widget-pr-76"
  git init -q "$other"
  git -C "$other" -c user.email=t@t -c user.name=t commit -q --allow-empty -m elsewhere
  git -C "$other" update-ref refs/remotes/origin/main HEAD
  git -C "$other" remote add origin git@github.com:someone/else.git
  _rc_run 0
  [ ! -e "$ok" ] || { echo "the PR's own clone was kept"; cat "$T/out"; rm -rf "$T"; return 1; }
  [ -d "$other/.git" ] || { echo "a clone not proven to be the PR's was removed"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 unproven" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "look at it: $other (a private clone neither at widget#76's head nor cloned from widget)" \
    || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Names gc cannot attribute to one declared repo's PR are kept, unresolved.
test_rc_a_checkout_it_cannot_name_is_kept() {
  _rc_fixture
  local co; co="$(_rc_checkout widget-pr-071)"
  mkdir -p "$T/reviews/notes"
  _rc_run 1
  [ -d "$co" ] || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "  kept review checkout $T/reviews/notes: unresolved" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "kept 2 (2 unresolved)" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_eq "$(_rc_asked)" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A REVIEWER'S DROP PRUNES NO ONE ELSE. `git worktree prune` deregisters a linked worktree whose folder the
# pruning process cannot see, and the test fence hides every other checkout's folder. Retiring one reviewer's
# checkout must leave every other checkout's entry, including one that is out of view for the drop.
test_rc_retiring_one_checkout_keeps_another_checkouts_entry_while_its_folder_is_out_of_view() {
  _rc_fixture
  local co other
  co="$(_rc_checkout widget-pr-71)"
  other="$(_rc_checkout widget-pr-72)"
  source "$CEL_ROOT/lib/reviewer-retirement.sh"
  mv "$other" "$other.out-of-view"
  _reviewer_worktree_drop "$T/ws/repos/widget" "$co" >/dev/null 2>&1 \
    || { echo "the drop kept its own checkout"; mv "$other.out-of-view" "$other"; rm -rf "$T"; return 1; }
  mv "$other.out-of-view" "$other"
  git -C "$other" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "retiring one checkout pruned another checkout's entry"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A ROW CEL GC ADOPTED MAY HAVE NO REPO FOLDER: the checkout names its own repo, so its record goes with it.
test_rc_a_drop_with_no_repo_folder_clears_the_checkouts_own_record() {
  _rc_fixture
  local co
  co="$(_rc_checkout widget-pr-73)"
  source "$CEL_ROOT/lib/reviewer-retirement.sh"
  _reviewer_worktree_drop "" "$co" >/dev/null 2>&1 || { echo "the drop kept its own checkout"; rm -rf "$T"; return 1; }
  [ ! -e "$co" ] || { echo "the checkout is still there"; rm -rf "$T"; return 1; }
  git -C "$T/ws/repos/widget" worktree list --porcelain | grep -qx "worktree $co" \
    && { echo "its record was left behind"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CHECKOUT WHOSE GIT ENTRY IS LOST (lib/common.sh _worktree_entry_lost): its folder and files are there, and the admin
# folder its .git names is gone. Git can no longer say whose it is or what it holds, so cel's own retirement record
# says whose, and what it holds is compared with the commit that record names. The repo's lockfile is committed beside
# node_modules, so that folder is regenerable and not compared; everything else is.
_rc_lost_base() { # -> the repo's HEAD after a commit of that lockfile
  local r="$T/ws/repos/widget"
  printf '{}\n' > "$r/package.json"; printf 'lock\n' > "$r/bun.lock"
  printf 'target/\n*.log\n' >> "$r/.gitignore"
  git -C "$r" add package.json bun.lock .gitignore
  git -C "$r" -c user.email=t@t -c user.name=t commit -q -m 'lockfile beside node_modules'
  git -C "$r" rev-parse HEAD
}
_rc_lost_checkout() { # <name> -> path: a checkout as reviewer_checkout_make makes it, its git record then removed
  local p gd
  p="$(_rc_checkout "$1")"
  gd="$(sed -n 's/^gitdir: //p' "$p/.git")"
  rm -rf "$gd"
  printf '%s' "$p"
}
_rc_retired_packet() { # <checkout> <reviewer alias> <head> [done]: the reviewer's retained packet for <checkout>, its retirement completed when a 4th argument is given
  (umask 077 && mkdir -p "$T/rex/retirements")
  local f="$T/rex/retirements/$2.json" h
  jq -n --arg c "$1" --arg n "$2" --arg r "$T/rex/$2.json" --arg ws "$T/ws" --arg head "$3" \
    '{version:3, stage:"prepared", identity:{backend:"rex", role:"reviewer", agent:"pi", name:$n, workspace:$ws, repo:"widget", pr:71, cwd:$c},
      checkout:{path:$c}, artifacts:{cwd:$c}, receipt:{path:$r}, remote:{state:"MERGED", headRefOid:$head}, tasks:{files:[]}}' > "$f"
  chmod 600 "$f"
  [ -z "${4:-}" ] || {
    h="$(sha256sum "$f" | cut -d' ' -f1)"
    jq -n --arg p "$f" --arg h "$h" \
      '{version:1, stage:"retired", prepared:$p, preparedHash:$h, processesExited:true, sessionAbsent:true, nativePrefixPreserved:true, artifactsPreserved:true}' \
      > "$T/rex/retirements/$2.retired.json"
    chmod 600 "$T/rex/retirements/$2.retired.json"
  }
}
_rc_expect_kept() { # <checkout> <reason>: the pass kept it, for that reason, and removed nothing
  _rc_run 0
  [ -e "$1" ] || { echo "removed, expected kept for $2"; cat "$T/out"; return 1; }
  assert_eq "$(_rc_removed)" 0 || { cat "$T/out"; return 1; }
  assert_contains "$(cat "$T/line")" "1 $2" || { cat "$T/out"; return 1; }
}
_rc_snap() { # every name, and every file's hash, under the retirement state and the reviews folder
  { find "$T/rex" "$T/reviews" "$T/ws" -print | sort; find "$T/rex" "$T/reviews" -type f -exec sha256sum {} + | sort; } | sha256sum
}

# A SETTLED LOST-ENTRY CHECKOUT THAT MATCHES ITS COMMIT GOES, like a healthy one: its folder is removed, its
# retirement evidence stays, and the summary says what it freed.
test_rc_removes_a_settled_lost_entry_checkout_matching_its_commit() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  _rc_run 0
  _rc_gone "$co" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_eq "$(_rc_removed)" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "removed review checkout $co (widget#71 MERGED " || { cat "$T/out"; rm -rf "$T"; return 1; }
  [ -f "$T/rex/retirements/widget-pr-71-review.json" ] && [ -f "$T/rex/retirements/widget-pr-71-review.retired.json" ] \
    || { echo "the retirement evidence was removed"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE SAME LOST-ENTRY CHECKOUT IS KEPT, AND SAYS WHY, when any one of these holds.
test_rc_keeps_a_lost_entry_checkout_whose_file_changed() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  printf 'changed\n' > "$co/README"
  _rc_expect_kept "$co" differs || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "README (changed)" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_rc_keeps_a_lost_entry_checkout_with_an_extra_file() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  printf 'my notes\n' > "$co/notes.txt"
  _rc_expect_kept "$co" differs || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "notes.txt (extra)" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_rc_keeps_a_lost_entry_checkout_whose_retirement_did_not_complete() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head"
  _rc_expect_kept "$co" unfinished || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_rc_keeps_a_lost_entry_checkout_no_retirement_record_names() {
  _rc_fixture
  local co; _rc_lost_base >/dev/null; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_expect_kept "$co" unrecorded || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_rc_keeps_a_lost_entry_checkout_whose_pr_is_open() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  GC_PR_STATE=OPEN
  _rc_expect_kept "$co" open-pr || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_rc_keeps_a_lost_entry_checkout_a_process_stands_in() {
  _rc_fixture
  local head co p rc=0; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  ( cd "$co" && exec sleep 30 ) >/dev/null 2>&1 & p=$!
  sleep 0.3
  _rc_expect_kept "$co" live || rc=1
  kill "$p" 2>/dev/null; wait "$p" 2>/dev/null || true
  [ "$rc" -eq 0 ] || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_rc_keeps_a_lost_entry_checkout_that_is_a_symlink() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  mv "$co" "$co.real" && ln -s "$co.real" "$co"
  _rc_run 0
  [ -d "$co.real" ] && [ -L "$co" ] || { echo "the link or its target moved"; cat "$T/out"; rm -rf "$T"; return 1; }
  assert_eq "$(_rc_removed)" 0 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 link" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_rc_keeps_a_lost_entry_checkout_whose_recorded_commit_is_not_found() {
  _rc_fixture
  local co; _rc_lost_base >/dev/null; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review 0123456789abcdef0123456789abcdef01234567 done
  _rc_expect_kept "$co" no-commit || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_rc_keeps_a_lost_entry_checkout_inside_the_keep_window() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  GC_CLOSED_DAYS=1
  _rc_expect_kept "$co" recent || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A DRY RUN OF A LOST-ENTRY CHECKOUT SAYS WHAT WOULD GO AND WRITES NOTHING: no folder, no evidence, no index.
test_rc_lost_entry_dry_run_removes_nothing_and_writes_nothing() {
  _rc_fixture
  local head co before; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  before="$(_rc_snap)"
  _rc_run 1
  [ -d "$co" ] || { echo "a dry run removed a lost-entry checkout"; cat "$T/out"; rm -rf "$T"; return 1; }
  assert_eq "$(_rc_removed)" 1 || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "would remove review checkout $co (widget#71 MERGED " || { cat "$T/out"; rm -rf "$T"; return 1; }
  [ "$before" = "$(_rc_snap)" ] || { echo "a dry run changed the state"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A PACKET THAT CANNOT BE READ MAY NAME THE CHECKOUT. Its file name carries the reviewer's alias, and so the PR it is for.
# An unreadable packet for this PR keeps the checkout, and says why: its record may be the one that disagrees.
test_rc_keeps_a_lost_entry_checkout_when_an_unreadable_packet_for_its_pr_may_name_it() {
  local mode head co
  for mode in badmode badjson; do
    _rc_fixture
    head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
    _rc_retired_packet "$co" widget-pr-71-review "$head" done
    if [ "$mode" = badmode ]; then chmod 644 "$T/rex/retirements/widget-pr-71-review.json"
    else printf '{"version":' > "$T/rex/retirements/widget-pr-71-review.json"; fi
    _rc_expect_kept "$co" evidence || { echo "$mode"; rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
}

# AN UNREADABLE PACKET SHOWN TO BE ANOTHER PR'S DOES NOT KEEP THIS CHECKOUT FOR EVER: its file name is for PR 72.
test_rc_removes_a_lost_entry_checkout_past_an_unreadable_packet_for_another_pr() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  printf '{"version":' > "$T/rex/retirements/widget-pr-72-review.json"
  _rc_run 0
  _rc_gone "$co" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A PROCESS THAT ENTERS THE CHECKOUT WHILE ITS FILES ARE COMPARED KEEPS IT. The comparison is the node call
# rex_reviewer_checkout_matches_head; a node shim starts a process in the folder just before that call runs, so the
# process is there for the comparison deterministically, and the live checks must come after it, before the remove.
test_rc_keeps_a_lost_entry_checkout_a_process_enters_during_the_comparison() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  export REAL_NODE RC_CO="$co"; REAL_NODE="$(command -v node)"
  cat > "$T/bin/node" <<'SH'
#!/usr/bin/env bash
if [ "$2" = --checkout-matches-head ] && [ ! -e "$T/entered" ]; then
  : > "$T/entered"
  ( cd "$RC_CO" && exec sleep 30 ) >/dev/null 2>&1 & echo "$!" > "$T/entered.pid"
  sleep 0.3
fi
exec "$REAL_NODE" "$@"
SH
  chmod +x "$T/bin/node"
  _rc_run 0
  [ ! -s "$T/entered.pid" ] || kill "$(cat "$T/entered.pid")" 2>/dev/null || true
  [ -d "$co" ] || { echo "removed under a process that entered during the comparison"; cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 live" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LOST CHECKOUT HOLDING ONLY IGNORED BUILD FOLDERS GOES: a cargo target dir (tagged) and its node_modules.
test_rc_removes_a_lost_entry_checkout_holding_only_ignored_build_folders() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  mkdir -p "$co/target/debug"
  printf 'Signature: 8a477f597d28d172789f06886806bc55\n' > "$co/target/CACHEDIR.TAG"
  printf 'bin\n' > "$co/target/debug/app"
  _rc_run 0
  _rc_gone "$co" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN IGNORED FILE OUTSIDE THOSE FOLDERS IS THE CHECKOUT'S OWN: it keeps it, and the summary names it.
test_rc_keeps_a_lost_entry_checkout_with_an_ignored_file_outside_the_build_folders() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  printf 'log\n' > "$co/debug.log"
  _rc_expect_kept "$co" differs || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "debug.log (extra)" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A RETARGETED LINK THAT THE COMMIT TRACKS KEEPS THE CHECKOUT: the link now names another file.
test_rc_keeps_a_lost_entry_checkout_whose_tracked_link_was_retargeted() {
  _rc_fixture
  local head co r="$T/ws/repos/widget"
  _rc_lost_base >/dev/null
  ln -s README "$r/link"; git -C "$r" add link; git -C "$r" -c user.email=t@t -c user.name=t commit -q -m link
  head="$(git -C "$r" rev-parse HEAD)"
  co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  ln -sfn .gitignore "$co/link"
  _rc_expect_kept "$co" differs || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "link (changed)" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A MODE CHANGE ON A TRACKED FILE KEEPS THE CHECKOUT: the file is executable, the commit's is not.
test_rc_keeps_a_lost_entry_checkout_whose_tracked_file_changed_mode() {
  _rc_fixture
  local head co; head="$(_rc_lost_base)"; co="$(_rc_lost_checkout widget-pr-71)"
  _rc_retired_packet "$co" widget-pr-71-review "$head" done
  chmod +x "$co/README"
  _rc_expect_kept "$co" differs || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "README (changed)" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN UNREADABLE PACKET THAT MAY NAME ONE CHECKOUT KEEPS THAT CHECKOUT, AND NO OTHER. A bad packet for PR 70 (sorted
# before PR 71, which is removable) must not stop 71, nor an ordinary removable checkout sorted after it.
test_rc_a_bad_packet_for_one_pr_keeps_only_that_checkout() {
  _rc_fixture
  local head a b c
  head="$(_rc_lost_base)"
  a="$(_rc_lost_checkout widget-pr-70)"; touch -d '-3 days' "$a"
  b="$(_rc_lost_checkout widget-pr-71)"; touch -d '-2 days' "$b"
  c="$(_rc_checkout widget-pr-72)"; touch -d '-1 days' "$c"
  _rc_retired_packet "$b" widget-pr-71-review "$head" done
  printf '{"version":' > "$T/rex/retirements/widget-pr-70-review.json"
  _rc_run 0
  _rc_gone "$b" || { echo "71 was kept by a packet for 70"; cat "$T/out"; rm -rf "$T"; return 1; }
  [ -d "$a" ] || { echo "70 was removed under its unreadable packet"; cat "$T/out"; rm -rf "$T"; return 1; }
  _rc_gone "$c" || { echo "an ordinary checkout behind 70 was kept"; cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "1 evidence" || { cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "$a" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE SAME FOR AN ORDINARY REMOVABLE CHECKOUT SORTED AFTER THE BAD PACKET'S: a healthy checkout of PR 72 goes.
test_rc_a_bad_packet_for_one_pr_does_not_stop_an_ordinary_checkout_after_it() {
  _rc_fixture
  local a c
  _rc_lost_base >/dev/null
  a="$(_rc_lost_checkout widget-pr-70)"; touch -d '-3 days' "$a"
  (umask 077 && mkdir -p "$T/rex/retirements")
  printf '{"version":' > "$T/rex/retirements/widget-pr-70-review.json"
  c="$(_rc_checkout widget-pr-72)"; touch -d '-1 days' "$c"
  _rc_run 0
  _rc_gone "$c" || { echo "an ordinary checkout after an unreadable packet was kept"; cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN UNREADABLE PACKET NAMING NO PR MAY NAME ANY LOST CHECKOUT: every lost checkout is kept, with the reason, and an
# ordinary removable checkout is not.
test_rc_a_bad_packet_naming_no_pr_keeps_every_lost_checkout_and_no_ordinary_one() {
  _rc_fixture
  local head l1 l2 c
  head="$(_rc_lost_base)"
  l1="$(_rc_lost_checkout widget-pr-71)"; touch -d '-3 days' "$l1"
  l2="$(_rc_lost_checkout widget-pr-73)"; touch -d '-2 days' "$l2"
  _rc_retired_packet "$l1" widget-pr-71-review "$head" done
  printf '{"version":' > "$T/rex/retirements/unlabelled.json"
  c="$(_rc_checkout widget-pr-72)"; touch -d '-1 days' "$c"
  _rc_run 0
  [ -d "$l1" ] && [ -d "$l2" ] || { echo "a lost checkout was removed under an unreadable packet"; cat "$T/out"; rm -rf "$T"; return 1; }
  _rc_gone "$c" || { echo "an ordinary checkout was kept by an unreadable packet naming no PR"; cat "$T/out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/line")" "2 evidence" || { cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A RETIREMENT FOLDER THAT CANNOT BE READ IN FULL STILL KEEPS EVERY CHECKOUT, lost or not, and says so once.
test_rc_an_unreadable_retirement_folder_keeps_every_checkout() {
  _rc_fixture
  local head l c
  head="$(_rc_lost_base)"
  l="$(_rc_lost_checkout widget-pr-71)"; touch -d '-3 days' "$l"
  _rc_retired_packet "$l" widget-pr-71-review "$head" done
  c="$(_rc_checkout widget-pr-72)"; touch -d '-1 days' "$c"
  chmod 755 "$T/rex/retirements"
  _rc_run 0
  chmod 700 "$T/rex/retirements"
  [ -d "$l" ] && [ -d "$c" ] || { echo "a checkout was removed while the folder could not be read"; cat "$T/out"; rm -rf "$T"; return 1; }
  [ "$(grep -c 'could not be read in full' "$T/out")" = 1 ] || { echo "not said once"; cat "$T/out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
