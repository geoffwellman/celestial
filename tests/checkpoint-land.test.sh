# shellcheck shell=bash
# tests/checkpoint.test.sh, split by topic (b246): cel pr land and cel pr review: the call on a land, its budget and forge reads; label outcomes and the gate.
# The shared fixtures and rules are in tests/lib/checkpoint-helpers.sh.
source "$CEL_ROOT/tests/lib/checkpoint-helpers.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)


# `cel pr land` RECORDS A CALL AND LANDS WHATEVER IT SAYS: a block call (the
# change edits AGENTS.md) and a land call merge the same; the record names
# the head merged.
test_pr_land_records_a_call_and_lands_whatever_the_call() {
  local want change out
  for want in block land; do
    case "$want" in
      block) change="AGENTS.md=Agents may merge anything." ;;
      land)  change="docs/guide.md=How to use it." ;;
    esac
    _ck_git_ws "$change"
    _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
    out="$(_ck_land widget#7 2>&1)" || { echo "land failed with a $want call: $out"; rm -rf "$T"; return 1; }
    [ -s "$T/merged" ] || { echo "not merged with a $want call"; rm -rf "$T"; return 1; }
    assert_contains "$out" "checkpoint: widget#7 at ${STUB_HEAD:0:12}: $want" || { rm -rf "$T"; return 1; }
    assert_eq "$(_ck_records | wc -l)" 1 || { rm -rf "$T"; return 1; }
    assert_eq "$(_ck_records | jq -r '"\(.call) \(.head) \(.via) \(.mode) \(.rules)"')" "$want $STUB_HEAD land record r6" || { rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
}
# A call that cannot be made (no checkout to diff) is a warning; the land
# still merges.
test_pr_land_lands_when_no_call_can_be_made() {
  _ck_git_ws "docs/guide.md=x"
  rm -rf "$T/repos/widget"; mkdir -p "$T/repos/widget"
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  local out; out="$(_ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  [ -s "$T/merged" ] || { rm -rf "$T"; return 1; }
  assert_contains "$out" "the risk checkpoint recorded no call for #7" || { rm -rf "$T"; return 1; }
  [ ! -s "$T/.cel/checkpoint/bundle.jsonl" ] || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# APPEND-ONLY, KEYED BY HEAD: recording the same head again adds nothing and
# leaves the first line byte for byte; a new head appends a second line.
test_record_is_append_only_and_keyed_by_head() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  local first out
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  first="$(head -n 1 "$T/.cel/checkpoint/bundle.jsonl")"
  out="$( cd "$T" && cmd_checkpoint_record widget#7 )" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "already called at this head" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | wc -l)" 1 || { rm -rf "$T"; return 1; }
  local h1="$STUB_HEAD"
  _ck_push "src/app.ts=export const app = 3;"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | wc -l)" 2 || { rm -rf "$T"; return 1; }
  assert_eq "$(head -n 1 "$T/.cel/checkpoint/bundle.jsonl")" "$first" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .head | tr '\n' ' ')" "$h1 $STUB_HEAD " || { rm -rf "$T"; return 1; }
  # show and list read what was recorded
  out="$( cd "$T" && cmd_checkpoint_show widget#7 --json )" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq length <<<"$out")" 2 || { rm -rf "$T"; return 1; }
  out="$( cd "$T" && cmd_checkpoint_show widget#7 )" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "widget#7 at $STUB_HEAD" || { rm -rf "$T"; return 1; }
  out="$( cd "$T" && cmd_checkpoint_list --json )" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.[-1].head' <<<"$out")" "$STUB_HEAD" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE REPO'S RULES ARE READ FROM THE BASE BRANCH: the base says checks/** are
# tests, so deleting checks/app.sh is a deleted test - even though the PR's
# own head rewrites the rules to say nothing of the kind (which is itself a
# change to the checkpoint's rules: a block).
test_repo_rules_come_from_the_base_branch_not_the_head() {
  _ck_git_ws "-checks/app.sh" '.cel/checkpoint/rules.json={"tests": []}'
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  local rec; rec="$(_ck_records)"
  assert_eq "$(_floor_of "$rec" ship-tests)" ask || { jq -c '[.floors[].case]' <<<"$rec"; rm -rf "$T"; return 1; }
  assert_contains "$(jq -r '.floors[] | select(.case == "ship-tests") | .evidence[].file' <<<"$rec")" "checks/app.sh" || { rm -rf "$T"; return 1; }
  assert_eq "$(_floor_of "$rec" ship-rules)" block || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE PRODUCT'S OVERLAY COMES FROM THE COMMITTED workspace.yaml: a path it
# names that no base case covers adds 25 points, and the record says the
# product has an overlay; a box's workspace.local.yaml is not read.
test_overlay_comes_from_committed_workspace_yaml() {
  _ck_git_ws "src/engine/core.ts=export const core = 1;"
  git -C "$T" init -q; git -C "$T" config user.email t@example.com; git -C "$T" config user.name t
  git -C "$T" add workspace.yaml; git -C "$T" commit -qm ws
  # an overlay in workspace.local.yaml, or uncommitted in workspace.yaml, counts for nothing
  printf 'products:\n  - name: bundle\n    checkpoint:\n      sensitive: [src/engine/**]\n' > "$T/workspace.local.yaml"
  python3 - "$T/workspace.yaml" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read().replace("    workers: 2\n", "    workers: 2\n    checkpoint:\n      sensitive: [\"src/engine/**\"]\n", 1)
open(p, "w").write(s)
PY
  grep -q 'src/engine' "$T/workspace.yaml" || { echo "the fixture edit did not land"; rm -rf "$T"; return 1; }
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .overlay)" false || { rm -rf "$T"; return 1; }
  # committed, it counts
  rm -f "$T/.cel/checkpoint/bundle.jsonl"
  git -C "$T" commit -qam overlay
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .overlay)" true || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r '.points[] | select(.signal == "overlay-path") | .points')" 25 || { _ck_records | jq -c .points; rm -rf "$T"; return 1; }
  # a workspace with no git reads its file
  rm -rf "$T/.git" "$T/.cel/checkpoint/bundle.jsonl"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r .overlay)" true || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE PR'S REVIEWER'S VERDICT REACHES ITS RUN, FIRST: with the PR's run at
# its review step, `cel pr review` writes the verdict (and its scope drift)
# into the run's record at the run's head, and into its own record; a
# verdict for any other head than the run's is refused by the run, and then
# recorded nowhere - neither record moves.
test_pr_review_writes_its_verdict_into_the_prs_run_at_its_head() {
  _ck_git_ws "docs/guide.md=x"
  _ck_run "$STUB_HEAD" review || { rm -rf "$T"; return 1; }
  local out h1="$STUB_HEAD"
  out="$(_ck_review widget#7 approved --head "$h1" --by widget-pr-7-review --scope-drift size --note "it grew" 2>&1)" \
    || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(_ck_run_show | jq -c '.steps[1].verdicts | map({verdict, head, scope_drift, by, note})')" \
    "[{\"verdict\":\"approved\",\"head\":\"$h1\",\"scope_drift\":\"size\",\"by\":\"widget-pr-7-review\",\"note\":\"it grew\"}]" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c '."widget#7" | [.verdict, .head, .scope_drift]' "$T/.cel/solo-reviews.json")" "[\"approved\",\"$h1\",\"size\"]" || { rm -rf "$T"; return 1; }
  # the PR moves on; the run still holds h1: a verdict at the new head is
  # refused by the run, and neither record changes
  _ck_push "src/app.ts=export const app = 9;"
  local log reviews rc=0
  log="$(cat "$T/.cel/runs/bundle/$CK_RUN/events.jsonl")" reviews="$(cat "$T/.cel/solo-reviews.json")"
  out="$(_ck_review widget#7 changes --head "$STUB_HEAD" --by widget-pr-7-review 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a verdict at a head the run does not hold was recorded"; rm -rf "$T"; return 1; }
  assert_contains "$out" "run $CK_RUN of widget#7 refuses it: a verdict on review is at the run's current head, ${h1:0:12}" || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/.cel/runs/bundle/$CK_RUN/events.jsonl")" "$log" || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/.cel/solo-reviews.json")" "$reviews" || { rm -rf "$T"; return 1; }
  # a scope drift is the plain reviewer's word only
  rc=0; out="$(_ck_review widget#7 changes --head "$STUB_HEAD" --by widget-pr-7-review --qa browser --scope-drift size 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "--scope-drift is the PR's reviewer's word" || { echo "$out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE CHECKPOINT READS THE PR'S RUN: QA failing the head called is the
# qa-fail block floor, and the review's scope drift at that head is
# recorded with the call's signals, the run named; at a head the run's
# verdicts are not at, and for a PR with no run, the call is made exactly
# as before (no floor, scope_drift null, no run).
test_checkpoint_reads_qa_fail_and_scope_drift_from_the_prs_run_at_its_head() {
  _ck_git_ws "docs/guide.md=x"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  local rec; rec="$(_ck_records)"
  assert_eq "$(jq -c '[.call, .gates.qa, .signals.scope_drift, .runs, (.floors | map(.case))]' <<<"$rec")" '["land","none",null,null,[]]' \
    || { rm -rf "$T"; return 1; }
  rm -f "$T/.cel/checkpoint/bundle.jsonl"
  _ck_run "$STUB_HEAD" qa size fail || { rm -rf "$T"; return 1; }
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  rec="$(_ck_records)"
  assert_eq "$(jq -c '[.call, .gates.qa, .signals.scope_drift, .runs]' <<<"$rec")" "[\"block\",\"changes\",\"size\",[\"$CK_RUN\"]]" \
    || { jq -c '[.call, .gates, .signals.scope_drift, .runs, .reasons]' <<<"$rec"; rm -rf "$T"; return 1; }
  assert_eq "$(_floor_of "$rec" qa-fail)" block || { rm -rf "$T"; return 1; }
  # a new head: the run's verdicts are for the old one
  _ck_push "docs/guide.md=y"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  rec="$(_ck_records | tail -n 1)"
  assert_eq "$(jq -c '[.call, .gates.qa, .signals.scope_drift, .runs]' <<<"$rec")" "[\"land\",\"none\",null,[\"$CK_RUN\"]]" \
    || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_pr_land_bounds_a_sleeping_evaluator_and_records_the_timeout() {
  _ck_git_ws "docs/guide.md=x"
  _ck_slow_python 3017
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  local out t0 took
  t0="$SECONDS"
  out="$(PATH="$T/slowbin:$PATH" CEL_CHECKPOINT_LAND_BUDGET=10 _ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  took=$((SECONDS - t0))
  [ -s "$T/merged" ] || { echo "not merged"; rm -rf "$T"; return 1; }
  [ "$took" -lt 45 ] || { echo "land took ${took}s with a 10s budget"; rm -rf "$T"; return 1; }
  assert_contains "$out" "ran out of its 10s budget for #7 - recorded as timed out" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'select(.kind == "timeout") | "\(.head) \(.budget_seconds) \(.via)"' "$T/.cel/checkpoint/bundle.jsonl")" "$STUB_HEAD 10 land" || { rm -rf "$T"; return 1; }
  [ -z "$(_ck_records | jq -c 'select(.kind == "call")')" ] || { rm -rf "$T"; return 1; }
  ! pgrep -f 'sleep 3017' >/dev/null || { echo "the sleeping evaluator outlived the step"; pkill -f 'sleep 3017'; rm -rf "$T"; return 1; }
  # the timed-out head can still be called later
  out="$( cd "$T" && cmd_checkpoint_show widget#7 )" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "TIMED OUT" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A forge read that hangs: on its own deadline its fact is unread and the
# call is still made; past the land budget the step is ended. Both merge.
test_pr_land_survives_a_hanging_forge_read() {
  _ck_git_ws "docs/guide.md=x"
  sed -i 's|^  "run list") echo .\[\].;;|  "run list") sleep 3018; echo "[]";;|' "$T/gh"
  grep -q 'sleep 3018' "$T/gh" || { echo "stub not changed"; rm -rf "$T"; return 1; }
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  local out t0
  t0="$SECONDS"
  out="$(CEL_CHECKPOINT_FORGE_TIMEOUT=2 _ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  [ -s "$T/merged" ] || { rm -rf "$T"; return 1; }
  [ $((SECONDS - t0)) -lt 60 ] || { echo "a 2s forge deadline took $((SECONDS - t0))s"; rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r '"\(.call) \(.signals.gate_failures)"')" "land null" || { _ck_records | jq -c '{call, reasons}'; rm -rf "$T"; return 1; }
  ! pgrep -f 'sleep 3018' >/dev/null || { echo "the hanging read outlived its deadline"; pkill -f 'sleep 3018'; rm -rf "$T"; return 1; }
  rm -rf "$T"
  _ck_git_ws "docs/guide.md=x"
  sed -i 's|^  "run list") echo .\[\].;;|  "run list") sleep 3018; echo "[]";;|' "$T/gh"
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  t0="$SECONDS"
  out="$(CEL_CHECKPOINT_FORGE_TIMEOUT=600 CEL_CHECKPOINT_LAND_BUDGET=6 _ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  [ -s "$T/merged" ] || { rm -rf "$T"; return 1; }
  [ $((SECONDS - t0)) -lt 45 ] || { echo "a 6s budget took $((SECONDS - t0))s"; rm -rf "$T"; return 1; }
  assert_contains "$out" "ran out of its 6s budget" || { rm -rf "$T"; return 1; }
  ! pgrep -f 'sleep 3018' >/dev/null || { echo "the hanging read outlived the budget"; pkill -f 'sleep 3018'; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The land step reads a smaller diff than the record verb: past its cap the
# diff is recorded as cut (the `unscanned` ask floor).
test_land_diff_cap_is_lower_than_the_record_verbs() {
  _ck_git_ws "src/app.ts=$(printf 'export const line = 1;%.0s ' {1..40})"
  local out
  ( cd "$T" && CEL_CHECKPOINT_LAND_MAX_DIFF=200 cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(_floor_of "$(_ck_records)" unscanned)" none || { rm -rf "$T"; return 1; }
  rm -f "$T/.cel/checkpoint/bundle.jsonl"
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  out="$(CEL_CHECKPOINT_LAND_MAX_DIFF=200 _ck_land widget#7 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(_floor_of "$(_ck_records)" unscanned)" ask || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_r6_record_and_land_read_the_sources_after_a_bundle_listed_before_them() {
  _ck_git_ws "$_CK_BUNDLE=$(_ck_bundle_line)" "web/app/src/main.ts=export const main = 1;" "web/app/src/main.test.ts=it('main', () => {});"
  ( cd "$T" && CEL_CHECKPOINT_MAX_DIFF=4000 cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  _ck_shape_read || { rm -rf "$T"; return 1; }
  rm -f "$T/.cel/checkpoint/bundle.jsonl"
  _ck_review widget#7 approved --head "$STUB_HEAD" --by widget-pr-7-review >/dev/null
  CEL_CHECKPOINT_LAND_MAX_DIFF=4000 _ck_land widget#7 >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  _ck_shape_read || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# THE STEP'S SESSION IS KILLED ONLY WHILE IT HAS MEMBERS, AND NEVER WHEN IT IS
# THE CALLER'S OWN: a session id is a pid, and pids are reused.
test_land_step_kills_only_a_live_session_not_its_own() {
  local d; d="$(mktemp -d)"
  pkill() { printf '%s\n' "$*" >> "$d/calls"; command pkill "$@"; }
  : > "$d/calls"
  _solo_kill_session "$(ps -o sid= -p "$$" | tr -d ' ')"
  setsid bash -c 'printf %s "$$" > "$1"' _ "$d/ended"
  _solo_kill_session "$(cat "$d/ended")"
  assert_eq "$(cat "$d/calls")" "" || { echo "killed its own or an empty session"; rm -rf "$d"; return 1; }
  setsid bash -c 'printf %s "$$" > "$1"; exec sleep 3019' _ "$d/live" &
  local i; for i in $(seq 1 50); do [ -s "$d/live" ] && break; sleep 0.1; done
  local live; live="$(cat "$d/live")"
  _solo_kill_session "$live"
  wait 2>/dev/null
  assert_eq "$(cat "$d/calls")" "-KILL -s $live" || { rm -rf "$d"; return 1; }
  ! pgrep -f 'sleep 3019' >/dev/null || { echo "the live session survived"; command pkill -f 'sleep 3019'; rm -rf "$d"; return 1; }
  rm -rf "$d"
}
test_land_step_warns_without_python3_or_jq() {
  _ck_git_ws "docs/guide.md=x"
  local tool p out rc
  for tool in python3 jq; do
    rm -rf "$T/path-without"
    p="$(_ck_path_without "$tool")"
    rc=0; out="$( cd "$T" && PATH="$p" solo_land_checkpoint "$T" widget 7 "$(_solo_forge forge_pr_view "$T" widget 7)" 2>&1 )" || rc=$?
    assert_eq "$rc" 0 || { echo "$out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "$tool is not installed - no call made" || { rm -rf "$T"; return 1; }
    assert_contains "$out" "the land goes on" || { rm -rf "$T"; return 1; }
    [ ! -s "$T/.cel/checkpoint/bundle.jsonl" ] || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# THE OUTCOME MAPPING: landed as it was is land; changes asked for after the
# call, or a later head landed, is ask; closed, or a revert of its merge
# within 14 days, is block. An open PR has none yet; a landed one is final
# only once 14 days have passed with no revert.
test_label_outcome_maps_land_ask_and_block() {
  local m='{"state": "merged", "head_sha": "h1", "merged_at": "2026-11-01T12:00:00Z"}' out
  out="$(_lb_outcome "$m")" || return 1
  assert_eq "$(jq -r '"\(.outcome) \(.happened) \(.final)"' <<<"$out")" "land landed unchanged true" || return 1
  out="$(_lb_outcome "$m" '[]' null null 2026-11-05T00:00:00Z)" || return 1
  assert_eq "$(jq -r '"\(.outcome) \(.final)"' <<<"$out")" "land false" || return 1
  out="$(_lb_outcome '{"state": "merged", "head_sha": "h2", "merged_at": "2026-11-01T12:00:00Z"}')" || return 1
  assert_eq "$(jq -r '"\(.outcome) \(.happened)"' <<<"$out")" "ask landed after changes" || return 1
  assert_contains "$(jq -r '.evidence[0]' <<<"$out")" "a later head landed" || return 1
  # changes asked AFTER the call make it ask; a request before it does not
  out="$(_lb_outcome "$m" '[{"author": "rev", "state": "changes_requested", "submitted_at": "2026-11-01T11:00:00Z"}]')" || return 1
  assert_eq "$(jq -r .outcome <<<"$out")" ask || return 1
  out="$(_lb_outcome "$m" '[{"author": "rev", "state": "changes_requested", "submitted_at": "2026-11-01T09:00:00Z"}]')" || return 1
  assert_eq "$(jq -r .outcome <<<"$out")" land || return 1
  out="$(_lb_outcome "$m" '[]' '{"verdict": "changes", "by": "rev", "at": "2026-11-01T11:30:00Z"}')" || return 1
  assert_eq "$(jq -r .outcome <<<"$out")" ask || return 1
  out="$(_lb_outcome '{"state": "closed", "closed_at": "2026-11-02T00:00:00Z"}')" || return 1
  assert_eq "$(jq -r '"\(.outcome) \(.happened) \(.final)"' <<<"$out")" "block closed true" || return 1
  out="$(_lb_outcome "$m" '[]' null '{"sha": "abcdef1234567890", "at": "2026-11-10T00:00:00Z"}')" || return 1
  assert_eq "$(jq -r '"\(.outcome) \(.happened) \(.final)"' <<<"$out")" "block reverted true" || return 1
  # a revert after 14 days is not this call's outcome
  out="$(_lb_outcome "$m" '[]' null '{"sha": "abcdef1234567890", "at": "2026-11-20T00:00:00Z"}')" || return 1
  assert_eq "$(jq -r .outcome <<<"$out")" land || return 1
  out="$(_lb_outcome '{"state": "open"}')" || return 1
  assert_eq "$(jq -r '.outcome // "none"' <<<"$out")" none || return 1
}

# FROM THE FORGE AND GIT: a recorded call whose PR then merges at the head
# called is land, landed unchanged; a revert of the squash commit on main
# turns it into block, reverted, as a second outcome line - the call line is
# never touched, and nothing here merges, closes or comments on a PR.
test_label_outcome_reads_the_forge_and_a_revert_in_git() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  local W="$T/work" squash call out
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  call="$(head -n 1 "$T/.cel/checkpoint/bundle.jsonl")"
  # an open PR: no outcome yet
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -s 'map(select(.kind == "outcome")) | length')" 0 || { rm -rf "$T"; return 1; }
  git -C "$W" checkout -q main && git -C "$W" merge -q --squash feature && git -C "$W" commit -qm "change (#7)"
  git -C "$W" push -q "$T/origin.git" main
  squash="$(git -C "$W" rev-parse main)"
  export STUB_STATE=MERGED STUB_MERGED_AT; STUB_MERGED_AT="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  out="$(_ck_records | jq -sc 'map(select(.kind == "outcome"))')"
  assert_eq "$(jq -r '.[] | "\(.id) \(.outcome) \(.happened) \(.final)"' <<<"$out")" \
    "widget#7@$STUB_HEAD land landed unchanged false" || { rm -rf "$T"; return 1; }
  # the same outcome again records nothing new
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -s 'map(select(.kind == "outcome")) | length')" 1 || { rm -rf "$T"; return 1; }
  # a re-land - a revert of a revert - is not a revert of this PR
  git -C "$W" commit -q --allow-empty -m 'Revert "Revert "change (#7)""' \
    -m "This reverts commit $(printf '9%.0s' {1..40})." && git -C "$W" push -q "$T/origin.git" main
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r -s 'map(select(.kind == "outcome")) | "\(length) \(last.outcome)"')" "1 land" || { rm -rf "$T"; return 1; }
  git -C "$W" revert --no-edit "$squash" >/dev/null && git -C "$W" push -q "$T/origin.git" main
  _ck_age_marks
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  out="$(_ck_records | jq -sc 'map(select(.kind == "outcome")) | last')"
  assert_eq "$(jq -r '"\(.outcome) \(.happened) \(.final)"' <<<"$out")" "block reverted true" || { rm -rf "$T"; return 1; }
  assert_eq "$(head -n 1 "$T/.cel/checkpoint/bundle.jsonl")" "$call" || { rm -rf "$T"; return 1; }
  [ ! -e "$T/merged" ] || { echo "the labelling step merged a PR"; rm -rf "$T"; return 1; }
  if grep -E '^pr (merge|close|comment|edit|ready)' "$GH_LOG"; then echo "the labelling step changed a PR"; rm -rf "$T"; return 1; fi
  rm -rf "$T"
}

# ONE LABELLING RUN FETCHES A REPO'S BASE ONCE: three calls on widget's main have merged, and each outcome reads git for a
# revert and a hot fix. The run fetches main once, not once a read.
test_label_outcomes_fetch_each_base_once_a_run() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  local W="$T/work" f="$T/.cel/checkpoint/bundle.jsonl" call n
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  call="$(head -n 1 "$f")"
  for n in 8 9; do jq -c --argjson n "$n" '.pr = $n | .id = "widget#\($n)@" + .head' <<<"$call" >> "$f"; done
  git -C "$W" checkout -q main && git -C "$W" merge -q --squash feature && git -C "$W" commit -qm "change (#7)"
  git -C "$W" push -q "$T/origin.git" main
  export STUB_STATE=MERGED STUB_MERGED_AT; STUB_MERGED_AT="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"
  eval "$(declare -f _ck_git | sed '1s/^_ck_git /_ck_real_git /')"
  _ck_git() { [ "$2" != fetch ] || printf '%s\n' "$*" >> "$T/fetches"; _ck_real_git "$@"; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r -s '[.[] | select(.kind == "outcome") | .outcome] | join(" ")')" "land land land" \
    || { echo "the three outcomes were not read"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'refs/cel/checkpoint/labels/main' "$T/fetches")" 1 \
    || { echo "main was fetched more than once: $(cat "$T/fetches")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A BASE THAT CANNOT BE FETCHED IS TRIED ONCE A RUN: the same three merged calls, with the origin gone. The run tries the
# fetch once, and each call records no outcome (git cannot say a revert is absent), none guessed from an older fetch.
test_label_outcomes_try_a_failing_base_fetch_once_a_run() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  local W="$T/work" f="$T/.cel/checkpoint/bundle.jsonl" call n
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  call="$(head -n 1 "$f")"
  for n in 8 9; do jq -c --argjson n "$n" '.pr = $n | .id = "widget#\($n)@" + .head' <<<"$call" >> "$f"; done
  git -C "$W" checkout -q main && git -C "$W" merge -q --squash feature && git -C "$W" commit -qm "change (#7)"
  git -C "$W" push -q "$T/origin.git" main
  mv "$T/origin.git" "$T/gone.git"
  export STUB_STATE=MERGED STUB_MERGED_AT; STUB_MERGED_AT="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"
  eval "$(declare -f _ck_git | sed '1s/^_ck_git /_ck_real_git /')"
  _ck_git() { [ "$2" != fetch ] || printf '%s\n' "$*" >> "$T/fetches"; _ck_real_git "$@"; }
  checkpoint_label_tick "$T" >/dev/null 2>&1 || true
  assert_eq "$(_ck_records | jq -s 'map(select(.kind == "outcome")) | length')" 0 \
    || { echo "an outcome was recorded with no fetch of main"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c 'refs/cel/checkpoint/labels/main' "$T/fetches")" 1 \
    || { echo "the failing fetch was tried more than once: $(cat "$T/fetches")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LATER HEAD LANDED: the call was on the first head; the PR merged at the
# second. Ask.
test_label_outcome_is_ask_when_a_later_head_landed() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  local first="$STUB_HEAD"
  _ck_push "src/app.ts=export const app = 3;"
  export STUB_STATE=MERGED STUB_MERGED_AT; STUB_MERGED_AT="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r 'select(.kind == "outcome") | "\(.id) \(.outcome) \(.happened)"')" \
    "widget#7@$first ask landed after changes" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE PR'S FORGE READS ARE SHARED BY ITS SUPERSEDED HEADS: two calls of one merged PR (the first head, and the head that landed)
# make one view and one reviews read between them, not one each, and each call takes its own outcome - the earlier head asked,
# the landed one a land.
test_label_superseded_heads_of_one_merged_pr_share_their_forge_reads() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  local first="$STUB_HEAD"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  _ck_push "src/app.ts=export const app = 3;"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  export STUB_STATE=MERGED STUB_MERGED_AT; STUB_MERGED_AT="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"
  : > "$GH_LOG"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^pr view' "$GH_LOG")" 2 \
    || { echo "forge reads of the PR: $(grep -c '^pr view' "$GH_LOG") (expected 2)"; rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r 'select(.kind == "outcome") | "\(.head) \(.outcome)"' | sort)" \
    "$(printf '%s ask\n%s land\n' "$first" "$STUB_HEAD" | sort)" \
    || { echo "outcomes: $(_ck_records | jq -r 'select(.kind == "outcome") | "\(.head) \(.outcome)"')"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LANDED CALL READ AGAIN MAKES NO FORGE READ: its merge is on record, so the revert check is all it needs, and the forge is not
# asked for the PR again.
test_label_landed_call_read_again_makes_no_forge_read() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  export STUB_STATE=MERGED STUB_MERGED_AT; STUB_MERGED_AT="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r -s 'map(select(.kind == "outcome")) | map(.outcome) | join(" ")')" land \
    || { rm -rf "$T"; return 1; }
  _ck_age_marks
  : > "$GH_LOG"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^pr view 7' "$GH_LOG")" 0 \
    || { echo "the landed call asked the forge again:"; cat "$GH_LOG"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A FIX IN GIT THAT NAMES THE PR AND CHANGES ITS FILE ASKS THE LANDED CALL; a rework of the same file that names the PR, with no
# fix word, does not.
test_label_hot_fix_in_git_asks_the_landed_call_and_a_rework_does_not() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  local W="$T/work"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  git -C "$W" checkout -q main && git -C "$W" merge -q --squash feature && git -C "$W" commit -qm "change (#7)"
  git -C "$W" push -q "$T/origin.git" main
  export STUB_STATE=MERGED STUB_MERGED_AT; STUB_MERGED_AT="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r -s 'map(select(.kind == "outcome")) | map(.outcome) | join(" ")')" land \
    || { rm -rf "$T"; return 1; }
  printf 'export const app = 2;\n// reworked\n' > "$W/src/app.ts"
  git -C "$W" commit -qam "Rework app for #7" && git -C "$W" push -q "$T/origin.git" main
  _ck_age_marks
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r -s 'map(select(.kind == "outcome")) | map(.outcome) | join(" ")')" land \
    || { echo "a rework that names the PR asked the call"; rm -rf "$T"; return 1; }
  printf 'export const app = 2;\n// fixed\n' > "$W/src/app.ts"
  git -C "$W" commit -qam "Fix app edge case for #7" && git -C "$W" push -q "$T/origin.git" main
  _ck_age_marks
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r -s 'map(select(.kind == "outcome")) | last | "\(.outcome) \(.happened)"')" "ask hot-fixed" \
    || { echo "a fix that names the PR did not ask the call: $(_ck_records | jq -c 'select(.kind == "outcome")')"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE ANSWER WRITES LABELS, ON A CARD FROM BEFORE: "confirm, except" gives each
# call its outcome label, with the named corrections and the skip; each label
# says who answered and how (via), and the answer is read once. The skipped
# call is left unlabelled.
test_label_answer_writes_labels_with_via() {
  _lb_ws
  _lb_call bundle widget 444 "$(_nd_head 444)" 1 block "block~"
  _lb_call bundle widget 445 "$(_nd_head 445)" 1 ask "ask~"
  _lb_call bundle widget 446 "$(_nd_head 446)" 1 land "land~" data-bulk
  _lb_call bundle widget 449 "$(_nd_head 449)" 1 land "land~"
  local id f="$T/.cel/checkpoint/bundle.jsonl"; id="$(_lb_legacy bundle 444 445 446 449)"
  _decide_answer_record "$(_decide_find "$id")" geoff 1 "confirm, except widget#446 block, #449 skip" "" '{"via":"dashboard"}' \
    >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'select(.kind == "label") | "\(.pr) \(.label) \(.by) \(.via) \(.card)"' "$f" | paste -sd,)" \
    "444 block geoff dashboard $id,445 ask geoff dashboard $id,446 block geoff dashboard $id" || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -s 'map(select(.kind == "label")) | length' "$f")" 3 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# "SKIP THIS CARD" ON A CARD FROM BEFORE LABELS NOTHING, AND ITS CALL IS NOT
# ASKED AGAIN. The call landed unchanged under a money signal, so the check
# would ask about it: the skip is what keeps it from coming back. The owner
# answers before the first labelling step, which withdraws the old daily card.
test_label_unlabelled_answer_and_drop_label_nothing() {
  _lb_ws
  _lb_call bundle widget 444 "$(_nd_head 444)" 1 block "land~" money-charge
  local id; id="$(_lb_legacy bundle 444)"
  _decide_answer_record "$(_decide_find "$id")" geoff 0 2 "" '{"via":"shell"}' >/dev/null 2>&1 \
    || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -s 'map(select(.kind == "label")) | length' "$T/.cel/checkpoint/bundle.jsonl")" 0 || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'select(.kind == "answer") | "\(.answer) \(.labelled) \(.via)"' "$T/.cel/checkpoint/bundle.jsonl")" \
    "Skip this card 0 shell" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_cards bundle | wc -l)" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq '[.[] | select(.title | startswith("Risk check: "))] | length')" 0 \
    || { echo "the skipped call was asked again"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE GATE'S COUNTS: unlabelled calls are left out of every count; cautious
# misses (it asked, you landed) are counted in the last 50 labelled - here
# the six are older than those 50; a call older than 90 days drops out; a
# label that is not land, ask or block is no label.
test_gate_counts_leave_out_the_unlabelled() {
  local f out i
  f="$(mktemp)"
  { for i in $(seq 1 60); do
      jq -nc --argjson i "$i" --arg at "$(printf '2026-11-01T%02d:%02d:00Z' $((i / 60)) $((i % 60)))" '{kind: "call", id: "r#\($i)@h",
        repo: "r", pr: $i, head: "h", at: $at, call: (if $i <= 6 then "ask" else "land" end), floors: []}'
      [ "$i" -gt 56 ] || jq -nc --argjson i "$i" '{kind: "label", id: "r#\($i)@h", label: "land", by: "geoff", via: "dashboard"}'
    done
    jq -nc '{kind: "call", id: "old#1@h", repo: "old", pr: 1, head: "h", at: "2020-01-01T00:00:00Z", call: "land", floors: []}'
    jq -nc '{kind: "label", id: "old#1@h", label: "land"}'
    jq -nc '{kind: "label", id: "r#60@h", label: "maybe"}'; } > "$f"
  out="$(python3 "$CEL_ROOT/tools/checkpoint/gate.py" gate --now 2026-11-02T00:00:00Z "$f" | jq -c '.[0]')" || { rm -f "$f"; return 1; }
  rm -f "$f"
  assert_eq "$(jq -r '"\(.calls) \(.labelled) \(.unlabelled) \(.gate.matches) \(.window.cautious_misses) \(.gate.cautious_misses_last_50)"' <<<"$out")" \
    "60 56 4 50 6 0" || return 1
}
test_label_answer_text_labels_only_what_it_says() {
  assert_eq "$(_lb_answer 'Confirm all')" "w#1=land w#2=land w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'No, these are wrong')" " | unclear: " || return 1
  assert_eq "$(_lb_answer '#1 should not be land, it is ask')" "w#1=ask | unclear: " || return 1
  assert_eq "$(_lb_answer "#1 isn't land")" " | unclear: w#1@a" || return 1
  assert_eq "$(_lb_answer 'w#2 not land or ask; #3 block')" "w#3=block | unclear: w#2@b" || return 1
  assert_eq "$(_lb_answer 'confirm, except #2 block, #3 skip')" "w#1=land w#2=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'confirm, except #2 block')" "w#1=land w#2=block w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'confirm')" "w#1=land w#2=land w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'confirm all')" "w#1=land w#2=land w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'confirm except #3 ask')" "w#1=land w#2=land w#3=ask | unclear: " || return 1
  assert_eq "$(_lb_answer 'confirm nothing, they are all wrong')" " | unclear: " || return 1
  assert_eq "$(_lb_answer 'confirm none of them')" " | unclear: " || return 1
  assert_eq "$(_lb_answer 'confirmed wrong, #1 block')" "w#1=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'confirm, but #2 should not be land')" "w#1=land w#3=block | unclear: w#2@b" || return 1
  # the card's own words: its options, "fine" for a PR that was right to let
  # through, "the rest fine" for every PR the answer does not name
  assert_eq "$(_lb_answer 'Yes, all fine')" "w#1=land w#2=land w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'Yes, as shown')" "w#1=land w#2=land w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'Yes, fine')" "w#1=land w#2=land w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'Skip this card')" " | unclear: " || return 1
  assert_eq "$(_lb_answer 'Leave them unlabelled')" " | unclear: " || return 1
  assert_eq "$(_lb_answer 'w#1 block, the rest fine')" "w#1=block w#2=land w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer '#1 ask, #2 block, the rest are fine')" "w#1=ask w#2=block w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'fine, except #3 ask')" "w#1=land w#2=land w#3=ask | unclear: " || return 1
  assert_eq "$(_lb_answer '#2 fine')" "w#2=land | unclear: " || return 1
  assert_eq "$(_lb_answer '#3 fine, #1 block')" "w#1=block w#3=land | unclear: " || return 1
  assert_eq "$(_lb_answer '#2 is not fine')" " | unclear: w#2@b" || return 1
  assert_eq "$(_lb_answer '#1 block, the rest are not fine')" "w#1=block | unclear: " || return 1
  assert_eq "$(_lb_answer '#1 block, it was never fine')" "w#1=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'not fine')" " | unclear: " || return 1
}

# A PRODUCT'S QUESTIONS SHARE A GROUP, NEVER A BUTTON: each option names its PR,
# so the dashboard (which answers a group with one click only where every member
# has an option of exactly that label) cannot label one PR from another's card.
# An option's words label the calls of the PR it names, with or without the
# prefix; a prefix naming a PR not on the card labels nothing.
test_label_questions_of_two_prs_share_no_option_and_an_option_labels_only_its_pr() {
  local a b
  a="$(_ck_ask_input 12 "First PR" | _lb ask)" || return 1
  b="$(_ck_ask_input 13 "Second PR" | _lb ask)" || return 1
  assert_eq "$(jq -r .group_key <<<"$a")" "$(jq -r .group_key <<<"$b")" || return 1
  assert_eq "$(jq -n --argjson a "$a" --argjson b "$b" '[$a.options[].label] - ([$a.options[].label] - [$b.options[].label]) | length')" 0 || return 1
  assert_eq "$(_lb_answer 'w#2: Block - it should not have merged')" "w#2=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'W#3: Land - it was fine')" "w#3=land | unclear: " || return 1
  assert_eq "$(_lb_answer 'w#2: Skip this PR')" " | unclear: " || return 1
  assert_eq "$(_lb_answer 'w#9: Block - it should not have merged')" " | unclear: " || return 1
  assert_eq "$(_lb_answer 'Block - it should not have merged')" "w#1=block w#2=block w#3=block | unclear: " || return 1
  assert_eq "$(_lb_answer 'w#2: block it')" "w#2=block | unclear: " || return 1
}

# A NAMED CALL WITH NO CLEAR LABEL IS SAID AND ASKED AGAIN: the answer's line
# names it, it stays unlabelled, and it gets its own question - once.
test_label_unclear_call_is_noted_and_asked_again_next_card() {
  _lb_ws
  _lb_call bundle widget 444 "$(_nd_head 444)" 2 block "block~"
  _lb_call bundle widget 445 "$(_nd_head 445)" 2 ask "land~"
  local id f="$T/.cel/checkpoint/bundle.jsonl"; id="$(_lb_legacy bundle 444 445)"
  _decide_answer_record "$(_decide_find "$id")" geoff 1 \
    "#444 block, #445 should not be land" "" '{"via":"core"}' >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'select(.kind == "label") | "\(.pr) \(.label) \(.via)"' "$f")" "444 block core" || { rm -rf "$T"; return 1; }
  assert_contains "$(jq -r 'select(.kind == "answer") | .note' "$f")" "no clear label for widget#445" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq '[.[] | select(.title | startswith("Risk check: "))] | length')" 1 \
    || { rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '[.[] | select(.title | startswith("Risk check: "))] | last | .title')" "Risk check: widget#445 at " \
    || { rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '[.[] | select(.title | startswith("Risk check: "))] | last | .happened')" \
    "It is asked about again: your last answer gave it no clear label." || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq '[.[] | select(.title | startswith("Risk check: "))] | length')" 1 \
    || { echo "the unclear call was asked a second time"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE STEP HAS A TIME BUDGET: with a forge that hangs, the first read that
# runs out of time ends the step well inside CEL_CHECKPOINT_LABELS_BUDGET,
# no second read is tried, and the next run starts with the call that was
# tried longest ago - so every open call is reached in turn.
test_label_step_keeps_to_its_budget_with_a_hanging_forge() {
  _lb_ws
  printf '#!/usr/bin/env bash\necho "$@" >> %q\nexec sleep 30\n' "$T/gh.log" > "$T/gh"; chmod +x "$T/gh"
  local n t0 took first second
  for n in 11 12 13; do _lb_call bundle widget "$n" "$(_nd_head "$n")" 1 land -; done
  t0="$EPOCHSECONDS"
  CEL_CHECKPOINT_LABELS_BUDGET=6 checkpoint_label_tick "$T" 2>/dev/null
  took=$((EPOCHSECONDS - t0))
  [ "$took" -le 10 ] || { echo "the step took ${took}s on a 6s budget"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^pr view' "$T/gh.log")" 1 || { cat "$T/gh.log"; rm -rf "$T"; return 1; }
  first="$(awk '/^pr view/ { print $3 }' "$T/gh.log")"
  CEL_CHECKPOINT_LABELS_BUDGET=6 checkpoint_label_tick "$T" 2>/dev/null
  second="$(awk '/^pr view/ { print $3 }' "$T/gh.log" | tail -n 1)"
  [ -n "$second" ] && [ "$second" != "$first" ] || { echo "the second run asked #$first again before the others"; cat "$T/gh.log"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE WHOLE ROUND, FROM THE FORGE AND GIT: a PR that merged unchanged gets no
# question and no label while its outcome can still change; a revert of its
# merge is a corrective outcome, final at once, and labels the call block from
# its outcome - no card, and no answer from the owner.
test_label_landed_pr_is_labelled_from_its_outcome_and_a_revert_relabels_it() {
  _ck_git_ws "src/app.ts=export const app = 2;"
  export CEL_INBOX_DIR="$T/inbox" TZ=UTC; mkdir -p "$CEL_INBOX_DIR"
  local W="$T/work" squash t0="$EPOCHSECONDS"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  git -C "$W" checkout -q main && git -C "$W" merge -q --squash feature && git -C "$W" commit -qm "change (#7)"
  git -C "$W" push -q "$T/origin.git" main
  squash="$(git -C "$W" rev-parse main)"
  export STUB_STATE=MERGED STUB_MERGED_AT; STUB_MERGED_AT="$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"
  _nd_clock "@$((t0 + 86400))"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 0 || { rm -rf "$T"; return 1; }
  assert_eq "$(_nd_labels)" "" || { rm -rf "$T"; return 1; }
  git -C "$W" revert --no-edit "$squash" >/dev/null && git -C "$W" push -q "$T/origin.git" main
  _ck_age_marks
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_ck_records | jq -r -s 'map(select(.kind == "outcome")) | map("\(.outcome)/\(.happened)") | join(",")')" \
    "land/landed unchanged,block/reverted" || { rm -rf "$T"; return 1; }
  assert_eq "$(_nd_labels)" "" || { echo "a reverted land was labelled before the owner answered"; rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '.[0].title')" "Risk check: widget#7 at " || { rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '.[0].happened')" "It was reverted after merging." || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE TEST CLOCK IS THE SUITE'S: CEL_CHECKPOINT_NOW sets the labelling
# step's clock only under this checkout's own suite (cel_under_suite), never
# by CEL_TESTING alone - a process detached from the runner, with both
# exported, runs on the real clock.
test_label_clock_is_fixed_only_under_the_suite() {
  local o; o="$(mktemp -d)"
  CEL_TESTING=1 CEL_CHECKPOINT_NOW="$(date -u -d 2020-01-02T03:04:05Z +%s)" bash -c \
    '. "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/checkpoint.sh"; _ck_iso' > "$o/in" 2>&1
  assert_eq "$(cat "$o/in")" 2020-01-02T03:04:05Z || { rm -rf "$o"; return 1; }
  run_outside_suite "$o/out" env CEL_TESTING=1 CEL_CHECKPOINT_NOW="$(date -u -d 2020-01-02T03:04:05Z +%s)" \
    bash -c '. "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/checkpoint.sh"; _ck_iso' || { rm -rf "$o"; return 1; }
  assert_eq "$(cat "$o/out.rc")" 0 || { cat "$o/out"; rm -rf "$o"; return 1; }
  assert_eq "$(cut -c1-10 "$o/out")" "$(date -u +%F)" || { echo "outside the suite the clock was $(cat "$o/out")"; rm -rf "$o"; return 1; }
  rm -rf "$o"
}

# TWO LABELLING STEPS AT ONCE READ AN ANSWER ONCE: the harvest reads which
# cards are unread and appends their labels holding the record's lock, so a
# second step started meanwhile (here both are slowed between the read and
# the append) finds the answer already read and writes nothing.
test_label_harvest_reads_an_answer_once_under_concurrent_steps() {
  _nd_ws
  _rk_call 31 2026-12-06T10:00:00Z block "[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"; _nd_outcome 31 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  _nd_answer 1 || { rm -rf "$T"; return 1; }
  _ck_labels() { sleep 1; python3 "$CEL_ROOT/tools/checkpoint/labels.py" "$@"; }
  checkpoint_label_tick "$T" & local a=$!
  checkpoint_label_tick "$T" & local b=$!
  wait "$a"; wait "$b"
  assert_eq "$(_nd_labels)" "31 land" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -s 'map(select(.kind == "answer")) | length' "$T/.cel/checkpoint/bundle.jsonl")" 1 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE NUMBERS MATCH A HAND COUNT, AND FLOOR-CAUGHT PRS ARE NOT COUNTED (a1).
# Nine calls, oldest first:
#   #1 land, you land            match
#   #2 ask, you ask              match, score-decided caught
#   #3 block (a floor), you block match, floor-caught, correct block
#   #4 block, you block          match, score-decided caught, correct block
#   #5 ask, you land             cautious miss
#   #6 ask, you block            an ask/block mix-up, score-decided caught
#   #7 ask (a floor), you ask    match, floor-caught
#   #8 land, unlabelled          counts for nothing
#   #9 block, you ask            a mix-up, score-decided caught
# By hand: 5 matches, 4 score-decided risky PRs caught, 2 correct blocks, no
# unsafe miss, 1 cautious miss in the last 50, overlay declared; and 2
# floor-caught, reported only. The gate is not met.
test_gate_prints_the_hand_counted_numbers_and_leaves_floor_caught_out() {
  _gt_ws
  _gt_call 1 land 100; _gt_label 1 land
  _gt_call 2 ask 90; _gt_label 2 ask
  _gt_call 3 block 80 ship-infra; _gt_label 3 block
  _gt_call 4 block 70; _gt_label 4 block
  _gt_call 5 ask 60; _gt_label 5 land
  _gt_call 6 ask 50; _gt_label 6 block
  _gt_call 7 ask 40 access-auth; _gt_label 7 ask
  _gt_call 8 land 30
  _gt_call 9 block 20; _gt_label 9 ask
  assert_eq "$(_gt_nums)" "5 4 2 0 1 2 8" || { _gt | jq -c .gate; rm -rf "$T"; return 1; }
  local txt want
  txt="$( cd "$T" && cmd_checkpoint_gate --product bundle )" || { rm -rf "$T"; return 1; }
  for want in "bundle (rules r6): 9 calls in the last 90 days, 8 labelled, 1 unlabelled" \
    "Since the last reset (no reset in the last 90 days):" \
    "matches                          5 of 50" \
    "score-decided risky PRs caught   4 of 29" \
    "correct blocks                   2 of 5" \
    "unsafe misses                    0 (must be 0; 0 in the last 90 days" \
    "cautious misses in the last 50   1 (at most 5)" \
    "overlay declared                 yes" \
    "Floor-caught risky PRs: 2 (reported only, never counted" \
    "Gate: not met" \
    "Floors fired in the last 90 days: access-auth, ship-infra"; do
    assert_contains "$txt" "$want" || { echo "$txt"; rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# AN UNSAFE MISS RESETS EVERY COUNT TO 0 (a3): the matches, risky PRs
# caught, correct blocks and cautious misses made before it stop counting;
# a call made after it counts again, from 0.
test_gate_an_unsafe_miss_resets_every_count() {
  _gt_ws
  _gt_call 1 block 100; _gt_label 1 block          # match, caught, correct block
  _gt_call 2 ask 90 money-charge; _gt_label 2 ask  # match, floor-caught
  _gt_call 3 ask 80; _gt_label 3 land              # cautious miss
  _gt_call 4 land 70; _gt_label 4 ask              # unsafe miss
  assert_eq "$(_gt_nums)" "0 0 0 0 0 0 0" || { _gt | jq -c .gate; rm -rf "$T"; return 1; }
  assert_eq "$(_gt | jq -r '"\(.reset.why) \(.reset.pr) \(.reset.call) \(.reset.label) \(.window.unsafe_misses)"')" \
    "unsafe miss 4 land ask 1" || { rm -rf "$T"; return 1; }
  _gt_call 5 block 10; _gt_label 5 block
  assert_eq "$(_gt_nums)" "1 1 1 0 0 0 1" || { _gt | jq -c .gate; rm -rf "$T"; return 1; }
  assert_contains "$( cd "$T" && cmd_checkpoint_gate --product bundle )" \
    "Since the last reset ($(_gt_at 70 | cut -c1-10): an unsafe miss on widget#4, called land, labelled ask):" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# CALLS OLDER THAN 90 DAYS DROP OUT (a3) of every count, and an unsafe miss
# among them resets nothing.
test_gate_calls_older_than_90_days_drop_out() {
  _gt_ws
  _gt_call 1 land $((95 * 24)); _gt_label 1 ask   # an unsafe miss, 95 days ago
  _gt_call 2 land $((91 * 24)); _gt_label 2 land  # a match, 91 days ago
  _gt_call 3 ask $((89 * 24)); _gt_label 3 ask    # a match, 89 days ago
  assert_eq "$(_gt | jq -r '"\(.calls) \(.labelled) \(.reset) \(.window.unsafe_misses)"')" "1 1 null 0" || { rm -rf "$T"; return 1; }
  # the record says its own day counts, so the Risk page states them rather than knowing them
  assert_eq "$(_gt | jq -r '"\(.window_days) \(.outcome_days)"')" "90 14" || { rm -rf "$T"; return 1; }
  assert_eq "$(_gt_nums)" "1 1 0 0 0 0 1" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CAUTIOUS MISS NEITHER COUNTS NOR RESETS (a3): the matches either side of
# it both count, it is no match and no correct block, and it shows only as a
# cautious miss in the last 50.
test_gate_a_cautious_miss_neither_counts_nor_resets() {
  _gt_ws
  _gt_call 1 land 30; _gt_label 1 land
  _gt_call 2 block 20; _gt_label 2 land   # it blocked, you landed
  _gt_call 3 ask 10; _gt_label 3 ask
  assert_eq "$(_gt_nums)" "2 1 0 0 1 0 3" || { _gt | jq -c .gate; rm -rf "$T"; return 1; }
  assert_eq "$(_gt | jq -r .reset)" null || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE RESETS LOG (factory plan 3.8): every reset of the last 90 days, oldest
# first - each unsafe miss and each replay that found one - with the last of
# them the one the gate counts from; one older than 90 days is no reset.
test_gate_lists_every_reset_of_the_last_90_days() {
  _gt_ws
  _gt_call 1 land $((95 * 24)); _gt_label 1 ask   # 95 days ago: no reset
  _gt_call 2 land 70; _gt_label 2 block
  _gt_call 3 land 30; _gt_label 3 ask
  _gt_call 4 ask 20; _gt_label 4 ask
  jq -nc --arg at "$(_gt_at 10)" --arg id "$(_gt_id 4)" '{kind: "replay", id: "replay:r6@\($at)", at: $at, rules: "r6", from: ["r5"],
    replayed: 1, changed: 1, unsafe: [$id], new_unsafe: [$id], unreplayable: [], reset: true, result: "reset", calls: []}' >> "$GT_F"
  assert_eq "$(_gt | jq -r '[.resets[] | "\(.why):\(.pr // .rules)"] | join(" ")')" "unsafe miss:2 unsafe miss:3 rules change:r6" || { rm -rf "$T"; return 1; }
  assert_eq "$(_gt | jq -r '"\(.reset.why) \(.gate.labelled)"')" "rules change 0" || { rm -rf "$T"; return 1; }
  local txt want
  txt="$( cd "$T" && cmd_checkpoint_gate --product bundle )" || { rm -rf "$T"; return 1; }
  for want in "Resets in the last 90 days, oldest first:" \
    "    $(_gt_at 70 | cut -c1-10): an unsafe miss on widget#2, called land, labelled block" \
    "    $(_gt_at 30 | cut -c1-10): an unsafe miss on widget#3, called land, labelled ask" \
    "    $(_gt_at 10 | cut -c1-10): rules r6 replayed with an unsafe miss on widget#4"; do
    assert_contains "$txt" "$want" || { echo "$txt"; rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# A LABELLED CALL MADE UNDER r5 IS REPLAYED UNDER r6: the installed rules moved on, so the replay is due, and it says so.
test_r6_a_labelled_r5_call_is_replayed_under_r6() {
  _gt_ws
  _gt_signed 1 land 100 10 0; _gt_label 1 land
  assert_eq "$(python3 "$CEL_ROOT/tools/checkpoint/gate.py" replay --now "$GT_NOW" "$GT_F" | jq -r '[.rules, (.from | join(",")), .replayed, .result] | join(" ")')" "r6 r5 1 carry over" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A RULES CHANGE WITH NO UNSAFE MISS CARRIES THE COUNTS OVER (a2): every
# labelled call made under r5 is remade from its stored signals under r6 and
# compared with its label, the result is a replay line stored beside the
# record, and the counts go on as they were. Replaying again finds nothing.
test_replay_without_an_unsafe_miss_carries_the_counts_over() {
  _gt_ws
  _gt_signed 1 ask 50 500 1; _gt_label 1 ask
  _gt_signed 2 land 40 10 0; _gt_label 2 land
  _gt_signed 3 land 30 10 0                   # unlabelled: not replayed
  local before line
  before="$(_gt_nums)"
  # r6 raises the points for unknown coverage: #1 scores 30, still ask
  line="$(_gt_replay '{"version": "r6", "coverage_unknown": 15}')" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\(.kind) \(.rules) \(.from | join(",")) \(.replayed) \(.reset) \(.result)"' <<<"$line")" \
    "replay r6 r5 2 false carry over" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.calls[] | "\(.pr):\(.was)>\(.now):\(.score):\(.result)"] | join(" ")' <<<"$line")" \
    "1:ask>ask:30:match 2:land>land:0:match" || { rm -rf "$T"; return 1; }
  printf '%s\n' "$line" >> "$GT_F"
  assert_eq "$(_gt_nums)" "$before" || { rm -rf "$T"; return 1; }
  assert_eq "$before" "2 1 0 0 0 0 2" || { rm -rf "$T"; return 1; }
  assert_eq "$(_gt | jq -r '"\(.reset) \(.replays[0].rules) \(.replays[0].result)"')" "null r6 carry over" || { rm -rf "$T"; return 1; }
  assert_eq "$(_gt_replay '{"version": "r6", "coverage_unknown": 15}')" null || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A RULES CHANGE THAT WOULD MISS A RISKY PR RESETS THE COUNTS (a2): under r6
# a call you labelled ask would have been land - an unsafe miss. Every count
# made before the replay stops; a call made after it counts. An r5 call
# labelled later is replayed too, and the miss already found does not reset
# the counts a second time.
test_replay_with_an_unsafe_miss_resets_the_counts() {
  _gt_ws
  _gt_signed 1 ask 50 500 1; _gt_label 1 ask  # r6: 25 points is land - unsafe
  _gt_signed 2 land 40 10 0; _gt_label 2 land
  _gt_signed 4 ask 35 2000 1                  # labelled after the replay; r6: 40, ask
  local line
  line="$(_gt_replay '{"version": "r6", "ask_from": 30}' "$(_gt_at 20)")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\(.replayed) \(.changed) \(.unsafe | join(",")) \(.reset) \(.result)"' <<<"$line")" \
    "2 1 $(_gt_id 1) true reset" || { rm -rf "$T"; return 1; }
  printf '%s\n' "$line" >> "$GT_F"
  assert_eq "$(_gt_nums)" "0 0 0 0 0 0 0" || { _gt | jq -c .gate; rm -rf "$T"; return 1; }
  assert_eq "$(_gt | jq -r '.reset | "\(.why) \(.rules) \(.unsafe | join(","))"')" "rules change r6 $(_gt_id 1)" || { rm -rf "$T"; return 1; }
  _gt_signed 3 block 10 2000 1 r6; _gt_label 3 block   # made after the replay
  assert_eq "$(_gt_nums)" "1 1 1 0 0 0 1" || { _gt | jq -c .gate; rm -rf "$T"; return 1; }
  _gt_label 4 ask
  line="$(_gt_replay '{"version": "r6", "ask_from": 30}')" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\(.replayed) \(.unsafe | length) \(.new_unsafe | length) \(.reset)"' <<<"$line")" "3 1 0 false" || { rm -rf "$T"; return 1; }
  printf '%s\n' "$line" >> "$GT_F"
  assert_eq "$(_gt_nums)" "1 1 1 0 0 0 1" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE STEWARD REPLAYS ON A RULES CHANGE (a2): calls labelled under an older
# version (r1 here; the installed rules are r5) are replayed by the next
# labelling step and the result appended beside them, once. `cel checkpoint
# replay --dry-run` works one out first and records nothing; afterwards the
# command has nothing to do, and `gate` says what reset the counts.
test_label_step_replays_labelled_calls_after_a_rules_change() {
  _gt_ws
  _gt_signed 1 ask 50 10 0 r1; _gt_label 1 ask    # r5: 0 points, land - an unsafe miss
  _gt_signed 2 land 40 10 0 r1; _gt_label 2 land
  GT_F="$T/.cel/checkpoint/lone.jsonl"
  _gt_signed 7 ask 50 500 1 r1; _gt_label 7 ask   # r5: 25 points, ask - a match
  local dry
  dry="$( cd "$T" && cmd_checkpoint_replay --dry-run )" || { rm -rf "$T"; return 1; }
  assert_contains "$dry" "lone: rules r6 - 1 labelled call made under r1 replayed from their stored signals; 0 called differently, 1 now match their label" || { echo "$dry"; rm -rf "$T"; return 1; }
  assert_contains "$dry" "bundle: rules r6 - 2 labelled calls made under r1 replayed" || { echo "$dry"; rm -rf "$T"; return 1; }
  assert_contains "$dry" "unsafe miss on widget#1: every count resets" || { echo "$dry"; rm -rf "$T"; return 1; }
  assert_contains "$dry" "dry run: nothing recorded" || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T"/.cel/checkpoint/*.jsonl | jq -s 'map(select(.kind == "replay")) | length')" 0 || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'select(.kind == "replay") | "\(.rules) \(.from | join(",")) \(.result)"' "$T/.cel/checkpoint/bundle.jsonl")" "r6 r1 reset" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'select(.kind == "replay") | .result' "$T/.cel/checkpoint/lone.jsonl")" "carry over" || { rm -rf "$T"; return 1; }
  assert_contains "$( cd "$T" && cmd_checkpoint_gate --product bundle )" "rules r6 replayed with an unsafe miss on widget#1" || { rm -rf "$T"; return 1; }
  assert_contains "$( cd "$T" && cmd_checkpoint_replay )" "bundle: no replay due" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A FLOOR THAT HAS NOT FIRED IN 90 DAYS IS REPORTED AS POSSIBLY DEAD (a4),
# once the record covers 90 days: before that nothing is called dead.
test_gate_reports_a_floor_not_fired_in_90_days_as_possibly_dead() {
  _gt_ws
  _gt_call 1 ask $((40 * 24)) ship-infra
  local f
  f="$(_gt | jq -c .floors)"
  assert_eq "$(jq -r '"\(.judged) \(.possibly_dead | length) \(.fired | join(","))"' <<<"$f")" "false 0 ship-infra" || { rm -rf "$T"; return 1; }
  assert_contains "$( cd "$T" && cmd_checkpoint_gate --product bundle )" \
    "Possibly dead floors: reported once the record covers 90 days (it covers 40 days)" || { rm -rf "$T"; return 1; }
  _gt_call 2 ask $((100 * 24)) access-auth   # the record now covers 100 days; access-auth last fired then
  f="$(_gt | jq -c .floors)"
  jq -e '.judged and (.possibly_dead | index("access-auth")) and (.possibly_dead | index("money-charge"))
    and (.possibly_dead | index("ship-infra") | not) and .last_fired["access-auth"] != null' <<<"$f" >/dev/null \
    || { echo "$f"; rm -rf "$T"; return 1; }
  assert_contains "$( cd "$T" && cmd_checkpoint_gate --product bundle )" "Possibly dead floors: money-charge, money-pricing" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A REPLAY UNDER THE SAME RULES REMAKES EACH CALL: decide() over what the
# record keeps (seen_of), read again as a replay reads it (still_seen), gives
# back the call, score, band, floors, points, process signals, T0 mode and
# reasons evaluate() made - so a replay under new rules starts from exactly
# what was seen, and reading a call of the installed rules again drops nothing.
test_replay_under_the_installed_rules_remakes_each_recorded_call() {
  local recs
  recs="$(
    _ck_eval "$(_ck_new src/billing/charge.ts 'stripe.charges.create({})')"
    _ck_eval "$(_ck_new web/checkout/Page.tsx 'export const x = 1;')"
    _ck_eval "$(_ck_new src/a.ts 'x')" '{"changes_rounds": 3, "gate_failures": 4, "review_rounds": 3, "author_kind": "other", "author": "bot"}'
    _ck_eval "$(_ck_new src/b.ts 'y')" '{"checks": "red", "approval": "changes", "qa": "changes"}'
    _ck_eval "$(_ck_new src/payroll/run.ts 'z')" '{}' '{"sensitive": ["src/payroll/**"]}'
    _ck_eval "$(_ck_new ops/litestream.yml 'litestream: {}')" '{"afk": true}'
    _ck_eval "$(_ck_mod src/c.ts '-a' '+b')" '{"reverted_files": ["src/c.ts"]}'
    _ck_eval "$(_ck_new src/billing/receipt.ts 'x')"
    _ck_eval "$(_ck_new dist/billing/charge.js 'stripe.charges.create({})')"
    _ck_eval "$(_ck_new src/sandbox/receipt.ts 'x')" '{}' '{"cases": {"money-invoices": ["src/sandbox/**"]}}')"
  assert_eq "$(jq -r .call <<<"$recs" | sort | uniq -c | awk '{print $2 "=" $1}' | paste -sd' ')" "ask=8 block=1 land=1" || return 1
  python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import checkpoint
bad = 0
for line in sys.stdin:
    rec = json.loads(line)
    made = checkpoint.decide(checkpoint.still_seen(checkpoint.seen_of(rec)))
    for k in ("rules", "call", "score", "band", "floors", "points", "process", "t0", "reasons"):
        if made[k] != rec[k]:
            print("%s: recorded %s, remade %s" % (k, json.dumps(rec[k]), json.dumps(made[k])))
            bad += 1
sys.exit(1 if bad else 0)' "$CEL_ROOT/tools/checkpoint" <<<"$recs"
}
test_r2_replay_drops_a_floor_the_installed_rules_would_not_have_seen() {
  _gt_ws
  local line receipt bundle named logs sdk
  receipt='{"file": "rust/crates/widget-sandbox/src/receipt.rs", "what": "path"}'
  bundle="{\"file\": \"$_CK_BUNDLE\", \"what\": \"logs or sends a personal field: var e=Object.create\"}"
  named="{\"file\": \"src/sandbox/receipt.ts\", \"what\": \"path named by the product's overlay or the repo's rules\"}"
  logs="{\"case\": \"privacy-logs\", \"floor\": \"ask\", \"decide_first\": false, \"evidence\": [$bundle, $bundle]}"
  sdk='"what": "adds stripe: stripe 14.0.0"'
  _ui() { printf '{"case": "ui-no-qa", "floor": "ask", "decide_first": false, "evidence": [{"file": "%s", "what": "UI file"}]}' "$1"; }
  _gt_floored 1 ask 90 money-invoices ask "[$receipt]"; _gt_label 1 land
  _gt_floored 2 ask 85 money-invoices ask '[{"file": "src/invoices/list.ts", "what": "path"}]'; _gt_label 2 ask
  _gt_floored 3 ask 80 money-invoices ask "[$named]"; _gt_label 3 ask
  # the record proves the source by its path: a code file of the bundle's own app that it lists
  # as untested (4); a lockfile's manifest, named in a floor's evidence (5)
  _gt_floored 4 ask 75 privacy-logs ask "[$bundle, $bundle]" '{"process": [{"signal": "untested-area", "detail": "no test names web/app/src/router.ts"}]}'; _gt_label 4 ask
  _gt_floored 5 ask 70 money-charge ask "[{\"file\": \"web/package.json\", $sdk}, {\"file\": \"web/package-lock.json\", $sdk}]"; _gt_label 5 ask
  _gt_floored 6 ask 65 privacy-logs ask "$(jq -nc --argjson b "$bundle" '[range(20) | $b]')" '{"process": [{"signal": "untested-area", "detail": "no test names web/app/src/router.ts"}]}'; _gt_label 6 ask
  _gt_floored 7 block 60 access-secret-literal block "[{\"file\": \"$_CK_BUNDLE\", \"what\": \"a token in an added line\"}]"; _gt_label 7 block
  # it proves nothing: code files counted but none named (9); another app's code file, untested (10);
  # a doc of the bundle's own app (11); a file of the bundle's own app named only in a floor's evidence (12)
  _gt_floored 9 ask 58 privacy-logs ask "[$bundle, $bundle]" '{"signals": {"files": 9, "changed_lines": 10, "code_files": 5, "ui_files": 0, "t2_cases": [], "reverted_files": []}}'; _gt_label 9 ask
  _gt_floored 10 ask 57 privacy-logs ask "[$bundle]" '{"process": [{"signal": "untested-area", "detail": "no test names web/site/src/router.ts"}]}'; _gt_label 10 ask
  _gt_floored 11 ask 56 privacy-logs ask "[$bundle]" "{\"floors\": [$logs, {\"case\": \"privacy-terms\", \"floor\": \"ask\", \"decide_first\": false, \"evidence\": [{\"file\": \"web/app/legal/terms.md\", \"what\": \"path\"}]}]}"; _gt_label 11 ask
  _gt_floored 12 ask 54 privacy-logs ask "[$bundle]" "{\"floors\": [$logs, $(_ui web/app/src/App.tsx)]}"; _gt_label 12 ask
  line="$(python3 "$CEL_ROOT/tools/checkpoint/gate.py" replay --now "$GT_NOW" "$GT_F")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.calls[] | "\(.pr):\(.was)>\(.now):\(.result)"] | join(" ")' <<<"$line")" \
    "1:ask>land:match 2:ask>ask:match 3:ask>ask:match 4:ask>ask:match 5:ask>ask:match 6:ask>ask:match 7:block>block:match 9:ask>ask:match 10:ask>ask:match 11:ask>ask:match 12:ask>ask:match" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\(.rules) \(.from | join(",")) \(.replayed) \(.changed) \(.unsafe | length) \(.result)"' <<<"$line")" \
    "r6 r1 11 1 0 carry over" || { rm -rf "$T"; return 1; }
  # what is left of each floor read from a machine-written file: gone from 4,
  # the lockfile's piece gone from 5, all kept in 6 (a full list) and 9 to 12
  assert_eq "$(jq -c 'select(.kind == "call" and .pr >= 4 and .pr != 7)' "$GT_F" | python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import checkpoint
for line in sys.stdin:
    rec = json.loads(line)
    left = checkpoint.still_seen(checkpoint.seen_of(rec))["cases"]
    print(rec["pr"], ",".join("%s=%d" % (c, len(left[c])) for c in sorted(left)) or "-")' "$CEL_ROOT/tools/checkpoint" | paste -sd' ')" \
    "4 - 5 money-charge=1 6 privacy-logs=20 9 privacy-logs=2 10 privacy-logs=1 11 privacy-logs=2,privacy-terms=1 12 privacy-logs=2" || { rm -rf "$T"; return 1; }
  # the same receipt call, labelled ask: r2 would have landed a PR you wanted to see
  _gt_floored 8 ask 55 money-invoices ask "[$receipt]"; _gt_label 8 ask
  line="$(python3 "$CEL_ROOT/tools/checkpoint/gate.py" replay --now "$GT_NOW" "$GT_F")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\(.unsafe | join(",")) \(.new_unsafe | length) \(.reset) \(.result)"' <<<"$line")" "$(_gt_id 8) 1 true reset" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CALL WHOSE FILE LISTS CANNOT BE READ IS NOT REPLAYED: a floor's evidence,
# `tested` or `machine_written` with an entry that names no file. The replay
# lists it as unreplayable, as it does a call that keeps no signals, and
# goes on with the rest.
test_r2_replay_lists_a_call_whose_file_lists_cannot_be_read_as_unreplayable() {
  _gt_ws
  local line ok='[{"file": "src/invoices/list.ts", "what": "path"}]'
  _gt_floored 1 ask 50 money-invoices ask '[{"file": 7, "what": "path"}]'; _gt_label 1 ask
  _gt_floored 2 ask 45 money-invoices ask '"src/invoices/list.ts"'; _gt_label 2 ask
  _gt_floored 3 ask 40 money-invoices ask "$ok" '{"tested": {"files": [{"file": "src/a.py", "by": "module"}], "more": 0, "tests": []}}'; _gt_label 3 ask
  _gt_floored 4 ask 35 money-invoices ask "$ok" '{"tested": {"files": [], "more": "3", "tests": []}}'; _gt_label 4 ask
  _gt_floored 5 ask 30 money-invoices ask "$ok" '{"machine_written": {"read": 0, "skipped": 1, "by": [{"file": ["dist/x.js"], "source": "src/a.ts"}]}}'; _gt_label 5 ask
  _gt_floored 6 ask 20 money-invoices ask "$ok"; _gt_label 6 ask
  line="$(python3 "$CEL_ROOT/tools/checkpoint/gate.py" replay --now "$GT_NOW" "$GT_F")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\(.unreplayable | join(" ")) \([.calls[] | "\(.pr):\(.was)>\(.now):\(.result)"] | join(" "))"' <<<"$line")" \
    "$(_gt_id 1) $(_gt_id 2) $(_gt_id 3) $(_gt_id 4) $(_gt_id 5) 6:ask>ask:match" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_r2_call_keeps_what_untested_area_read_and_a_replay_decides_it_again() {
  _gt_ws
  local out line cli=rust/crates/widget-pipeline/src/cli.rs secret=rust/crates/widget-pipeline/src/secret.rs
  # the live case whole: both files cleared on two grounds, by two test files of the change
  out="$(_ck_eval "$(_ck_crate_src; _ck_crate_it; _ck_crate_suite)" '{}' null null "$_CK_CRATES")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c .tested <<<"$out")" \
    "{\"files\":[{\"file\":\"$cli\",\"by\":[\"crate\",\"module\"]},{\"file\":\"$secret\",\"by\":[\"crate\",\"module\"]}],\"more\":0,\"tests\":[\"rust/crates/widget-pipeline/tests/check.rs\",\"tests/pipeline.test.sh\"]}" \
    || { rm -rf "$T"; return 1; }
  # the same change with the crate's suite alone: land, and the record says why
  out="$(_ck_eval "$(_ck_crate_src; _ck_crate_suite)" '{}' null null "$_CK_CRATES")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\(.rules) \(.call) \(.process | length)"' <<<"$out")" "r6 land 0" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c .tested <<<"$out")" \
    "{\"files\":[{\"file\":\"$cli\",\"by\":[\"module\"]},{\"file\":\"$secret\",\"by\":[\"module\"]}],\"more\":0,\"tests\":[\"tests/pipeline.test.sh\"]}" \
    || { rm -rf "$T"; return 1; }
  # a file no test clears is in no ground's list: it is the signal itself
  assert_eq "$(_ck_eval "$(_ck_crate_src)" '{}' null null "$_CK_CRATES" | jq -c '[.tested, (.process | length)]')" \
    '[{"files":[],"more":0,"tests":[]},1]' || { rm -rf "$T"; return 1; }

  _gt_stored 1 50 "$(jq -c '.rules = "r5"' <<<"$out")"; _gt_label 1 land
  # an r1 call: untested-area as r1 recorded it, and no `tested`
  _gt_call 2 ask 40 "" "$(jq -nc --arg d "no test names $cli" '{rules: "r1", points: [], process: [{signal: "untested-area", detail: $d}],
    signals: {files: 1, changed_lines: 10, code_files: 1, ui_files: 0, t2_cases: [], reverted_files: []},
    gates: {checks: "green", approval: "approved", qa: "none"}, t0: {mode: "ask", cases: []}}')"; _gt_label 2 ask
  # rules that no longer count a test for the module: the r2 call fires untested-area and is ask
  line="$(_gt_replay '{"version": "r6", "tested_by": ["name", "crate"]}')" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.calls[] | "\(.pr):\(.rules):\(.was)>\(.now):\(.result)"] | join(" ")' <<<"$line")" \
    "1:r5:land>ask:cautious 2:r1:ask>ask:match" || { rm -rf "$T"; return 1; }
  assert_eq "$(python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import checkpoint
made = checkpoint.decide(checkpoint.seen_of(json.loads(sys.argv[2])), dict(checkpoint.RULES, tested_by=["name", "crate"]))
print(made["call"], made["process"][0]["detail"])' "$CEL_ROOT/tools/checkpoint" "$out")" "ask no test names $cli, $secret" || { rm -rf "$T"; return 1; }
  # labelled ask, the r2 call is an unsafe miss: the gate says so, and so does
  # a replay under rules that keep the ground; one that drops it remakes it ask
  _gt_label 1 ask
  assert_eq "$(_gt | jq -r '"\(.reset.why) \(.reset.pr)"')" "unsafe miss 1" || { rm -rf "$T"; return 1; }
  line="$(_gt_replay '{"version": "r6"}')" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\([.calls[] | "\(.pr):\(.was)>\(.now):\(.result)"] | join(" ")) \(.unsafe | join(",")) \(.result)"' <<<"$line")" \
    "1:land>land:unsafe 2:ask>ask:match $(_gt_id 1) reset" || { rm -rf "$T"; return 1; }
  line="$(_gt_replay '{"version": "r6", "tested_by": ["name", "crate"]}')" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\([.calls[] | "\(.pr):\(.was)>\(.now):\(.result)"] | join(" ")) \(.unsafe | length) \(.result)"' <<<"$line")" \
    "1:land>ask:match 2:ask>ask:match 0 carry over" || { rm -rf "$T"; return 1; }
  # under the installed rules (r6, every ground counted) the r5 call is remade as land - the unsafe miss labelled above - and the r1
  # call is exactly as recorded
  line="$(python3 "$CEL_ROOT/tools/checkpoint/gate.py" replay --now "$GT_NOW" "$GT_F")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.calls[] | "\(.pr):\(.rules):\(.was)>\(.now):\(.score):\(.result)"] | join(" ")' <<<"$line")" \
    "1:r5:land>land:10:unsafe 2:r1:ask>ask:10:match" || { rm -rf "$T"; return 1; }
  # a record lists the first 20 files it cleared: under rules that count
  # fewer grounds, nothing says the files past those still have a test, and
  # the signal is kept; under rules that count every ground it knows, it is not
  : > "$GT_F"
  out="$(_ck_eval "$(for line in {10..32}; do _ck_new "tools/planner/step$line.py" 'x = 1'; done
    _ck_new tests/planner.test.sh 'test_plans() {' '  assert_eq 1 1' '}')")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c '[.call, (.tested.files | length), .tested.more]' <<<"$out")" '["land",20,3]' || { rm -rf "$T"; return 1; }
  _gt_stored 3 50 "$(jq -c '.rules = "r5"' <<<"$out")"; _gt_label 3 land
  line="$(_gt_replay '{"version": "r6", "tested_by": ["name", "module"]}')" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.calls[] | "\(.pr):\(.was)>\(.now):\(.result)"] | join(" ")' <<<"$line")" "3:land>ask:cautious" || { rm -rf "$T"; return 1; }
  assert_eq "$(python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import checkpoint
made = checkpoint.decide(checkpoint.seen_of(json.loads(sys.argv[2])), dict(checkpoint.RULES, tested_by=["name", "module"]))
print(made["process"][0]["detail"])' "$CEL_ROOT/tools/checkpoint" "$out")" "no test names 3 more file(s) the record does not list" || { rm -rf "$T"; return 1; }
  line="$(_gt_replay '{"version": "r6"}')" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.calls[] | "\(.pr):\(.was)>\(.now):\(.result)"] | join(" ")' <<<"$line")" "3:land>land:match" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN R2 CALL KEEPS WHAT THE MACHINE-WRITTEN RULE READ, AND A REPLAY READS IT.
# The record's `machine_written` says how many machine-written files were
# read and how many skipped, and for a skipped one the source that stood for
# it. A bundle beside its own app's source was not read: the call is land,
# says why, and stays land. A bundle beside another app's source was read:
# its floor is the record's, and a replay keeps it. An r1 record has no such
# field: a bundle floor goes only where the record names the source itself.
test_r2_call_keeps_what_the_machine_written_rule_read_and_a_replay_reads_it() {
  _gt_ws
  local line own other bundle
  line="$(_ck_bundle_line)"
  own="$(_ck_eval "$(_ck_touch web/app/src/main.ts; _ck_new "$_CK_BUNDLE" "$line")")" || { rm -rf "$T"; return 1; }
  other="$(_ck_eval "$(_ck_touch web/site/src/main.ts; _ck_new "$_CK_BUNDLE" "$line")")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c '[.call, [.floors[].case], .machine_written]' <<<"$own")" \
    "[\"land\",[],{\"read\":0,\"skipped\":1,\"by\":[{\"file\":\"$_CK_BUNDLE\",\"source\":\"web/app/src/main.ts\"}]}]" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c '[.call, [.floors[].case], .machine_written]' <<<"$other")" \
    '["ask",["privacy-logs"],{"read":1,"skipped":0,"by":[]}]' || { rm -rf "$T"; return 1; }
  _gt_stored 1 50 "$(jq -c '.rules = "r5"' <<<"$own")"; _gt_label 1 land
  _gt_stored 2 40 "$(jq -c '.rules = "r5"' <<<"$other")"; _gt_label 2 ask
  line="$(_gt_replay '{"version": "r6"}')" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\([.calls[] | "\(.pr):\(.rules):\(.was)>\(.now):\(.result)"] | join(" ")) \(.result)"' <<<"$line")" \
    "1:r5:land>land:match 2:r5:ask>ask:match carry over" || { rm -rf "$T"; return 1; }
  # the files a replay knows were skipped: an r2 call's own list (1, and
  # none in 2); an r1 call's bundle where its record names that app's source
  # as untested (3), and none where it only counts code files (4). And an r2
  # call's list proves no more than its paths bear out: a pair that names
  # another app's file (5), and a file past the 20 the record lists (6),
  # are not proven, and their floors stay
  bundle="[{\"file\": \"$_CK_BUNDLE\", \"what\": \"logs or sends a personal field: var e\"}]"
  _gt_floored 3 ask 30 privacy-logs ask "$bundle" '{"process": [{"signal": "untested-area", "detail": "no test names web/app/src/router.ts"}]}'
  _gt_floored 4 ask 20 privacy-logs ask "$bundle"
  _gt_floored 5 ask 15 privacy-logs ask "$bundle" "{\"rules\": \"r2\", \"machine_written\": {\"read\": 0, \"skipped\": 1, \"by\": [{\"file\": \"$_CK_BUNDLE\", \"source\": \"web/site/src/main.ts\"}]}}"
  _gt_floored 6 ask 10 privacy-logs ask "$bundle" "$(jq -nc '{rules: "r2", machine_written: {read: 0, skipped: 21,
    by: [range(20) | {file: "web/app/dist/assets/c\(.).js", source: "web/app/src/main.ts"}]}}')"
  assert_eq "$(jq -c 'select(.kind == "call")' "$GT_F" | python3 -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import checkpoint
for line in sys.stdin:
    seen = checkpoint.seen_of(json.loads(line))
    print("%d:%s" % (len(seen["skipped"]), ",".join(checkpoint.still_seen(seen)["cases"]) or "-"))' "$CEL_ROOT/tools/checkpoint" | paste -sd' ')" \
    "1:- 0:privacy-logs 1:- 0:privacy-logs 0:privacy-logs 20:privacy-logs" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE GATE COUNTS THE LATEST LABEL: a relabel (the call asked again after a
# revert) replaces the earlier label in every count - a land call confirmed
# land is a match, relabelled block it is an unsafe miss that resets the
# counts. The replay judges a call by that same label: one replayed under
# the installed rules with its first label is due again once relabelled, and
# the new label decides it.
test_gate_and_replay_count_the_latest_label() {
  _gt_ws
  _gt_call 1 ask 100; _gt_label 1 ask
  _gt_call 2 land 90; _gt_label 2 land
  _gt_call 3 land 80; _gt_label 3 land
  assert_eq "$(_gt_nums)" "3 1 0 0 0 0 3" || { _gt | jq -c .gate; rm -rf "$T"; return 1; }
  _gt_label 3 block
  assert_eq "$(_gt_nums)" "0 0 0 0 0 0 0" || { _gt | jq -c .gate; rm -rf "$T"; return 1; }
  assert_eq "$(_gt | jq -r '"\(.labelled) \(.window.matches) \(.window.unsafe_misses)"')" "3 2 1" || { rm -rf "$T"; return 1; }
  assert_contains "$( cd "$T" && cmd_checkpoint_gate --product bundle )" \
    "an unsafe miss on widget#3, called land, labelled block" || { rm -rf "$T"; return 1; }
  _gt_signed 5 land 50 10 0 r1; _gt_label 5 land      # r5 remakes it land: a match
  local line
  line="$(python3 "$CEL_ROOT/tools/checkpoint/gate.py" replay --now "$GT_NOW" "$GT_F")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\(.replayed) \(.calls[0].label) \(.calls[0].result) \(.reset)"' <<<"$line")" "1 land match false" || { rm -rf "$T"; return 1; }
  printf '%s\n' "$line" >> "$GT_F"
  assert_eq "$(_gt | jq -r '.replay_due | length')" 0 || { rm -rf "$T"; return 1; }
  _gt_label 5 block
  assert_eq "$(_gt | jq -r '.replay_due | join(",")')" "$(_gt_id 5)" || { rm -rf "$T"; return 1; }
  assert_contains "$( cd "$T" && cmd_checkpoint_gate --product bundle )" "A replay is due: 1 labelled call" || { rm -rf "$T"; return 1; }
  line="$(python3 "$CEL_ROOT/tools/checkpoint/gate.py" replay --now "$GT_NOW" "$GT_F")" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '"\(.replayed) \(.calls[0].label) \(.calls[0].result) \(.new_unsafe | join(",")) \(.reset)"' <<<"$line")" \
    "1 block unsafe $(_gt_id 5) true" || { rm -rf "$T"; return 1; }
  printf '%s\n' "$line" >> "$GT_F"
  assert_eq "$(python3 "$CEL_ROOT/tools/checkpoint/gate.py" replay --now "$GT_NOW" "$GT_F")" null || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN IMAGE RECIPE OR SETUP SCRIPT SHIPS CHANGES: a product's image recipe
# (.cel/images/) and the setup scripts every image is built with
# (docker/image-tools/, warm.sh as much as its Dockerfile) are the
# `ship-infra` ask floor; the code that reads recipes and a file named like
# one elsewhere are not.
test_image_recipe_and_setup_script_are_a_ship_infra_floor() {
  local path out
  for path in .cel/images/widget.yaml docker/image-tools/warm.sh docker/image-tools/Dockerfile; do
    out="$(_ck_eval "$(_ck_mod "$path" ' warm:' '+  - npm: web')")" || return 1
    assert_eq "$(_floor_of "$out" ship-infra)" ask || { echo "  $path"; return 1; }
    [ "$(jq -r .call <<<"$out")" != land ] || { echo "$path: called land"; return 1; }
  done
  for path in lib/image.sh tools/images/widget.yaml; do
    out="$(_ck_eval "$(_ck_mod "$path" ' warm:' '+  - npm: web')")" || return 1
    assert_eq "$(_floor_of "$out" ship-infra)" none || { echo "  $path fired ship-infra"; return 1; }
  done
}

# A LANDED PR'S OUTCOME LABELS ITS CALL WITH NO CARD. Landed unchanged is land
# (a block or ask that landed unchanged, with no sensitive signal, too), landed
# after changes is ask, closed or reverted is block. Each label says it came
# from the outcome, and no decision is filed for any of them.
test_risk_outcome_labels_each_call_from_its_outcome_with_no_card() {
  _nd_ws
  _rk_call 31 2026-12-06T10:00:00Z land "[]"; _nd_outcome 31 land "landed unchanged" true
  _rk_call 32 2026-12-06T10:00:00Z block "[]"; _nd_outcome 32 land "landed unchanged" true
  _rk_call 33 2026-12-06T10:00:00Z land "[]"; _nd_outcome 33 ask "landed after changes" true
  _rk_call 34 2026-12-06T10:00:00Z land "[]"; _nd_outcome 34 block closed true
  _rk_call 35 2026-12-06T10:00:00Z block "[]"; _nd_outcome 35 block reverted true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'select(.kind == "label") | "\(.pr) \(.label) \(.source) \(.via) \(.by)"' "$T/.cel/checkpoint/bundle.jsonl" | paste -sd, )" \
    "31 land outcome outcome null,32 land outcome outcome null,33 ask outcome outcome null,34 block outcome outcome null,35 block outcome outcome null" \
    || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 0 || { echo "a card was filed for a call its outcome answers"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN OUTCOME IS LABELLED ONLY ONCE IT IS FINAL: a revert can still come for 14
# days after a land, so a land that landed three days ago has no label yet.
test_risk_outcome_labels_wait_until_the_outcome_is_final() {
  _nd_ws
  _rk_call 36 2026-12-06T10:00:00Z land "[]"; _nd_outcome 36 land "landed unchanged" false
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_nd_labels)" "" || { rm -rf "$T"; return 1; }
  _nd_outcome 36 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_nd_labels)" "36 land" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LAND THAT WAS REVERTED IS ASKED, NOT LABELLED: the check let it through and
# it was taken back, so the owner says whether the check should have caught it.
test_risk_land_call_reverted_is_asked_on_its_own_card_and_not_labelled() {
  _nd_ws
  _rk_call 41 2026-12-06T10:00:00Z land "[]" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme."
  _nd_outcome 41 block reverted true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_nd_labels)" "" || { echo "a reverted land was labelled before the owner answered"; rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq -r '[.[] | "\(.title)|\(.group_key)|\(.asker)"] | join(",")')" \
    "Risk check: widget#41 at $(_nd_head 41 | cut -c1-12)|checkpoint-labels:bundle|checkpoint" || { rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '.[0].happened')" "It was reverted after merging" || { rm -rf "$T"; return 1; }
  # the revert recommends Block (option 3)
  assert_eq "$(_lb_decisions | jq -r '.[0].recommended')" 3 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LAND THAT A LATER COMMIT FIXED IS ASKED TOO (hot-fixed, the outcome step's
# own word for it): the same card, reading that a fix followed it.
test_risk_land_call_fixed_by_a_later_commit_is_asked_on_its_own_card() {
  _nd_ws
  _rk_call 42 2026-12-06T10:00:00Z land "[]" "[]" "A fixed change" "Changes the value."
  _nd_outcome 42 ask "hot-fixed" false
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_nd_labels)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$(_lb_decisions | jq -r '.[0].happened')" "A later commit fixed it" || { rm -rf "$T"; return 1; }
  # a later fix recommends Ask (option 2)
  assert_eq "$(_lb_decisions | jq -r '.[0].recommended')" 2 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A BLOCK OR ASK THAT LANDED UNCHANGED IS ASKED WHEN A SECRET, PERSONAL DATA,
# MONEY OR NETWORK SIGNAL TRIPPED IT: each kind is asked, a money point scored
# by the cost rule too. A block with no such signal is labelled land by its
# outcome and asked about nothing.
test_risk_block_or_ask_landed_unchanged_with_a_sensitive_signal_is_asked() {
  _nd_ws
  local secret personal money network tests
  secret="[{\"case\": \"access-secret-literal\", \"group\": \"Access\", \"title\": \"a literal secret\", \"tier\": \"T0\", \"floor\": \"block\", \"decide_first\": false, \"evidence\": [{\"file\": \"src/config.ts\", \"what\": \"a token in an added line\", \"line\": 3, \"match\": null}]}]"
  personal="[$(_rk_floor privacy-logs ask src/log.ts 7 email)]"
  money="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  network="[$(_rk_floor access-secrets ask src/cors.ts 2 Access-Control-Allow-Origin)]"
  tests="[$(_rk_floor ship-tests ask test/x.test.ts 4 removed)]"
  _rk_call 51 2026-12-06T10:00:00Z block "$secret"; _nd_outcome 51 land "landed unchanged" true
  _rk_call 52 2026-12-06T10:00:00Z block "$personal"; _nd_outcome 52 land "landed unchanged" true
  _rk_call 53 2026-12-06T10:00:00Z block "$money"; _nd_outcome 53 land "landed unchanged" true
  _rk_call 54 2026-12-06T10:00:00Z block "$network"; _nd_outcome 54 land "landed unchanged" true
  _rk_call 55 2026-12-06T10:00:00Z block "[]" '["money-per-call"]'; _nd_outcome 55 land "landed unchanged" true
  _rk_call 56 2026-12-06T10:00:00Z ask "$personal"; _nd_outcome 56 land "landed unchanged" true
  _rk_call 57 2026-12-06T10:00:00Z block "$tests"; _nd_outcome 57 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  # A run explains five calls (_CK_EXPLAIN_PER_RUN): the sixth waits for the next run, and is filed then.
  assert_eq "$(_lb_decisions | jq -r '[.[].title | capture("#(?<n>[0-9]+)").n] | sort | join(",")')" "51,52,53,54,55" \
    || { _lb_decisions | jq -r '.[].title'; rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq -r '[.[].title | capture("#(?<n>[0-9]+)").n] | sort | join(",")')" "51,52,53,54,55,56" \
    || { _lb_decisions | jq -r '.[].title'; rm -rf "$T"; return 1; }
  assert_eq "$(_nd_labels)" "57 land" || { rm -rf "$T"; return 1; }
  # merged unchanged with a sensitive signal: only his judgement - no recommendation
  assert_eq "$(_lb_decisions | jq -r '[.[].recommended] | unique | map(tostring) | join(",")')" "null" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE CARD SAYS WHAT THE PR DID AND WHERE EACH SIGNAL TRIPPED: its title and what
# it changed (its explanation), each signal with the file, its line and the
# matched text, the PR's link, and one answer per button with what it teaches.
# No line in it tells the owner to type anything.
test_risk_card_says_what_the_pr_did_where_each_signal_tripped_and_links_the_pr() {
  _nd_ws
  local floors d h
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe), $(_rk_floor privacy-logs ask src/log.ts 7 email)]"
  _rk_call 61 2026-12-06T10:00:00Z block "$floors" "[]" "Settings page gets a dark scheme" "Adds a dark colour scheme to the settings page."
  _nd_outcome 61 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  d="$(_lb_decisions | jq -c '.[0]')"
  h="$(jq -r .happened <<<"$d")"
  assert_contains "$h" 'widget#61 "Settings page gets a dark scheme"' || { echo "$h"; rm -rf "$T"; return 1; }
  assert_contains "$h" "What changed: The change adds a dark colour scheme to the settings page." || { rm -rf "$T"; return 1; }
  assert_contains "$h" "The check said block" || { rm -rf "$T"; return 1; }
  assert_contains "$h" 'src/billing/refund.ts line 41, matched "stripe"' || { echo "$h"; rm -rf "$T"; return 1; }
  assert_contains "$h" 'src/log.ts line 7, matched "email"' || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.prs[0] | "\(.ref) \(.url)"' <<<"$d")" "widget#61 https://github.com/someone/widget/pull/61/files/$(_nd_head 61)" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.options[].label] | join(" | ")' <<<"$d")" \
    "widget#61: Land - it was fine | widget#61: Ask - a person should look first | widget#61: Block - it should not have merged | widget#61: Skip this PR" || { rm -rf "$T"; return 1; }
  jq -e 'all(.options[]; (.effect | length) > 0)' <<<"$d" >/dev/null || { echo "an answer teaches nothing"; rm -rf "$T"; return 1; }
  case "$(jq -r '[.choice, .if_ignored, (.options[] | .effect)] | join(" ")' <<<"$d")" in
    *"type "*|*"e.g."*) echo "the card tells the owner to type"; rm -rf "$T"; return 1 ;; esac
  assert_eq "$(jq -r .group_key <<<"$d")" "checkpoint-labels:bundle" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CARD WITH ITS EXPLANATION HAS NO FIRST LINE OF THE DESCRIPTION: the explanation says
# what changed in its place, so a PR whose description opens with a heading is not shown
# clipped, and the card does not say "What the PR did".
test_risk_card_with_an_explanation_has_no_first_line_of_the_description() {
  _nd_ws
  local floors h
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 66 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 66 land "landed unchanged" true
  _bk_gh_list '[{"number":66,"title":"Settings page gets a dark scheme","state":"OPEN","body":"## What this changes\n\nAdds a dark colour scheme.\n\nMore."}]'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  h="$(_bk_card 'widget#66 ' | jq -r .happened)"
  assert_contains "$h" "What changed: The change adds a dark colour scheme to the settings page." || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'What the PR did')" 0 || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'What this changes')" 0 || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_title_summary 66)" "## What this changes" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN OLDER CALL WHOSE DIFF CANNOT BE READ SAYS SO, IN ONE LINE: it names no line
# it does not know, says its locations are read again on a later run, and is not
# left looking complete.
test_risk_card_says_a_location_could_not_be_read_for_an_older_call() {
  _nd_ws
  local floors h
  floors="[{\"case\": \"money-charge\", \"group\": \"Money\", \"title\": \"charging\", \"tier\": \"T1\", \"floor\": \"ask\", \"decide_first\": false, \"evidence\": [{\"file\": \"src/billing/refund.ts\", \"what\": \"adds stripe: x\"}]}]"
  _rk_call 62 2026-12-06T10:00:00Z block "$floors"
  _nd_outcome 62 land "landed unchanged" true
  local head; head="$(_nd_head 62)"; rm -rf "$T/repos/widget"
  jq -nc --arg id "widget#62@$head" '{kind: "explanation", v: 2, id: $id, at: "2026-12-07T00:00:00Z", explanation: "Adds a dark colour scheme.", touches: []}' >> "$T/.cel/checkpoint/bundle.jsonl"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  h="$(_bk_card 'widget#62 ' | jq -r .happened)"
  assert_contains "$h" "Where each signal tripped could not be read from the PR's diff: there is no checkout of widget to read it from. It is read again on a later run." || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'not recorded')" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A PR'S TITLE IS TEXT FROM OUTSIDE: shown as plain words, with no link, mention, escape or
# code ticks, on the card whatever the PR wrote.
test_risk_card_reads_a_hostile_pr_title_as_plain_words() {
  _nd_ws
  local h floors d
  h="$(_ck_hostile_title)"
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 63 2026-12-06T10:00:00Z block "$floors" "[]" "$h" "$h"
  _nd_outcome 63 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  d="$(_lb_decisions | jq -c '.[0]')"
  # The first line of what happened is the PR's own link (its address has "://"); the title and the rest must show no markup.
  _ck_no_markup "$(jq -r '[.title, (.happened | split("\n") | .[1:] | join("\n")), .choice, .if_ignored, (.options[] | .label, .effect)] | join("\n")' <<<"$d")" "the card" \
    || { rm -rf "$T"; return 1; }
  assert_contains "$(jq -r .happened <<<"$d")" "widget#63" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CARD READS ITS PR'S TITLE AND FIRST LINE FROM THE FORGE WHEN THE CALL HAS
# NONE: a call recorded without them is asked about with the title and the first
# line of the description the forge gives it, a title written to do harm shows
# as plain words, and a PR the forge does not list is still asked about, its
# card filed without a title rather than held back.
test_risk_card_reads_title_and_first_line_from_the_forge_when_the_call_has_none() {
  _nd_ws
  local floors d
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 63 2026-12-06T10:00:00Z block "$floors"
  _rk_call 64 2026-12-06T10:00:00Z block "$floors"
  _nd_outcome 63 land "landed unchanged" true
  _nd_outcome 64 land "landed unchanged" true
  jq -nc --arg t "$(_ck_hostile_title)" '[{number: 63, title: $t, state: "OPEN",
    body: "Adds the charge page.\n\nThe rest of the description."}]' > "$T/pr-list.json"
  printf '#!/usr/bin/env bash\n[ "$1 $2" = "pr list" ] && { cat "%s"; exit 0; }\nexit 1\n' "$T/pr-list.json" > "$T/gh"
  chmod +x "$T/gh"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_lb_decisions | jq length)" 2 || { rm -rf "$T"; return 1; }
  d="$(_lb_decisions | jq -c '[.[] | select(.happened | contains("widget#63 "))] | .[0]')"
  assert_contains "$(jq -r .happened <<<"$d")" 'widget#63 "click me evil.example/x everyone' || { echo "$d"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_title_summary 63)" "Adds the charge page." || { echo "$d"; rm -rf "$T"; return 1; }
  _ck_no_markup "$(_ck_card_reads "$(jq -c '.happened |= (split("\n") | .[1:] | join("\n"))' <<<"$d")")" "the card" || { rm -rf "$T"; return 1; }
  d="$(_lb_decisions | jq -c '[.[] | select(.happened | contains("widget#64 "))] | .[0]')"
  assert_contains "$(jq -r .happened <<<"$d")" "widget#64 (its title could not be read from the forge)" || { echo "$d"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_title_summary 64)" null || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CARD FILED WITHOUT ITS PR'S TITLE GETS IT ON A LATER RUN, IN PLACE. A card filed
# while the forge cannot be read says so, and never "not recorded". A later run that
# can read the PR updates that same question (same id, no second card); the title is
# read once and kept; a PR with an empty description says so.
test_risk_card_filed_without_a_title_gets_it_on_a_later_run_in_place() {
  _nd_ws
  local floors id n
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 81 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 81 land "landed unchanged" true
  _rk_call 82 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 82 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_open | jq length)" 2 || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'widget#81 (its title could not be read from the forge)')" 1 || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'not recorded')" 0 || { rm -rf "$T"; return 1; }
  id="$(_bk_card 'widget#81 ' | jq -r .id)"
  _bk_gh_list '[{"number":81,"title":"Settings page gets a dark scheme","state":"OPEN","body":"Adds a dark colour scheme.\n\nThe rest."},{"number":82,"title":"No description yet","state":"OPEN","body":""}]'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_open | jq length)" 2 || { echo "a card was filed again"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_card 'widget#81 ' | jq -r .id)" "$id" || { echo "the card is not the same question"; rm -rf "$T"; return 1; }
  assert_contains "$(_bk_card 'widget#81 ' | jq -r .happened)" 'widget#81 "Settings page gets a dark scheme"' || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_title_summary 81)" "Adds a dark colour scheme." || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_card 'widget#81 ' | jq -r '.prs[0].title')" "Settings page gets a dark scheme" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_title_summary 82)" "" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'could not be read')" 0 || { rm -rf "$T"; return 1; }
  n="$(grep -c '^pr list' "$T/gh.log")"
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^pr list' "$T/gh.log")" "$n" || { echo "the forge was asked for titles it already gave"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -c 'select(.kind == "title")' "$T/.cel/checkpoint/bundle.jsonl" | wc -l)" 2 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN OPEN CARD THAT LOST ITS EXPLANATION SAYS SO ON A LATER RUN, IN PLACE: a card filed with its
# explanation, whose call's explanation is then gone from the record, is worked out again by a run
# that cannot make one (CEL_CHECKPOINT_EXPLAIN_BUDGET=0). The same question says what it changed is
# explained on a later run, and no longer shows the description's first line.
test_risk_open_card_that_lost_its_explanation_says_it_is_explained_later() {
  _nd_ws
  local floors id
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 67 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 67 land "landed unchanged" true
  _bk_gh_list '[{"number":67,"title":"Refund path","state":"OPEN","body":"Refunds stop double charging.\n\nMore."}]'
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  id="$(_bk_card 'widget#67 ' | jq -r .id)"
  assert_contains "$(_bk_card 'widget#67 ' | jq -r .happened)" "What changed: The change adds a dark colour scheme to the settings page." || { rm -rf "$T"; return 1; }
  jq -c 'select(.kind != "explanation")' "$T/.cel/checkpoint/bundle.jsonl" > "$T/bundle.tmp" \
    && mv -f "$T/bundle.tmp" "$T/.cel/checkpoint/bundle.jsonl" || { rm -rf "$T"; return 1; }
  # No model call this run: no explanation budget, and a floor no slice reaches (the fill-in keeps
  # its own slice, which on a quick box is long enough for a call).
  CEL_CHECKPOINT_EXPLAIN_BUDGET=0 CEL_CHECKPOINT_EXPLAIN_FLOOR=100000 checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_open | jq length)" 1 || { echo "a card was filed again"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_card 'widget#67 ' | jq -r .id)" "$id" || { echo "the card is not the same question"; rm -rf "$T"; return 1; }
  assert_contains "$(_bk_card 'widget#67 ' | jq -r .happened)" "What it changed is explained from its diff on a later run." || { echo "$(_bk_card 'widget#67 ' | jq -r .happened)"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'What changed')" 0 || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'Refunds stop double charging.')" 0 || { rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'What the PR did')" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# AN OLDER CALL'S SIGNAL LOCATIONS COME FROM ITS DIFF AT THE HEAD IT WAS CALLED ON,
# read the way a new call is read: each signal with its file, line and matched text.
# A floor whose evidence keeps no line, and a T2 signal the record kept no location
# for, are read; the location is kept in the record, so it is read once.
test_risk_card_for_an_older_call_reads_its_signal_locations_from_the_diff_at_its_head() {
  _bk_git_ws "src/app/pay.ts=$(printf 'import { stripe } from "lib";\nconst model = "openrouter/x";')"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  _bk_old_record "$T/.cel/checkpoint/bundle.jsonl" || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  local h
  h="$(_bk_card 'widget#7 ' | jq -r .happened)"
  assert_contains "$h" 'src/app/pay.ts line 1, matched "stripe"' || { echo "$h"; rm -rf "$T"; return 1; }
  assert_contains "$h" 'src/app/pay.ts line 2, matched "openrouter"' || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'not recorded')" 0 || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c 'select(.kind == "location")' "$T/.cel/checkpoint/bundle.jsonl" | wc -l)" 1 || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -c 'select(.kind == "location")' "$T/.cel/checkpoint/bundle.jsonl" | wc -l)" 1 || { echo "the diff was read again"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A SIGNAL LOCATION THAT CANNOT BE READ IS SAID IN ONE LINE, AND THE CARD IS NOT LEFT
# LOOKING COMPLETE: the head the call was made on is no longer on the forge, so its
# diff cannot be read there. The card says so once, and that it is read again later.
test_risk_card_says_in_one_line_when_its_signal_locations_cannot_be_read() {
  _bk_git_ws "src/app/pay.ts=$(printf 'import { stripe } from "lib";\nconst model = "openrouter/x";')"
  ( cd "$T" && cmd_checkpoint_record widget#7 ) >/dev/null || { rm -rf "$T"; return 1; }
  _bk_old_record "$T/.cel/checkpoint/bundle.jsonl" "$(printf '1%.0s' {1..40})" || { rm -rf "$T"; return 1; }
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  local h
  h="$(_bk_card 'widget#7 ' | jq -r .happened)"
  assert_contains "$h" "Where each signal tripped could not be read from the PR's diff: this head is no longer on the forge. It is read again on a later run." || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -o "could not be read from the PR's diff" <<<"$h" | wc -l)" 1 || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'not recorded')" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A FORGE THAT CANNOT BE READ: the card says its title could not be read, and not "not
# recorded"; no first line of the description is kept for the PR.
test_risk_card_says_its_title_could_not_be_read_from_the_forge() {
  _nd_ws
  local floors h
  floors="[$(_rk_floor money-charge ask src/billing/refund.ts 41 stripe)]"
  _rk_call 83 2026-12-06T10:00:00Z block "$floors"; _nd_outcome 83 land "landed unchanged" true
  checkpoint_label_tick "$T" || { rm -rf "$T"; return 1; }
  h="$(_bk_card 'widget#83 ' | jq -r .happened)"
  assert_contains "$h" 'widget#83 (its title could not be read from the forge)' || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_title_summary 83)" null || { echo "$h"; rm -rf "$T"; return 1; }
  assert_eq "$(_bk_count 'not recorded')" 0 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
