# shellcheck shell=bash
# A FORGE'S WHOLE OPEN LIST IS READ ON STDIN, NEVER AS ONE ARGUMENT (b105, b162). The list is capped at
# 500 rows, not bytes, so about 300 open PRs pass the 128 KiB one argument may be; the readers a
# recurring job and adopt use (lib/pipeline.sh pipeline_job_heads, pipeline_job_issues) must still
# answer then. The forge is a stand-in that returns a long list.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/pipeline.sh"

_pf_ws() {
  T="$(mktemp -d)"
  cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  # 400 rows, each with a long body: well over 128 KiB in all. Every 4th PR is a draft.
  PF_PRS="$(jq -nc '[range(1; 401) | {number: ., head_sha: ("\(.)" | (. * 40)[0:40]), base_ref: "main",
    title: "change \(.)", draft: (. % 4 == 0), body: ("x" * 400)}]')"
  PF_ISSUES="$(jq -nc '[range(1; 401) | {number: ., title: "issue \(.)", body: ("y" * 400)}]')"
  forge_pr_list() { [ "$2" = widget ] && printf '%s' "$PF_PRS" || printf '[]'; }
  forge_issue_list() { [ "$2" = widget ] && printf '%s' "$PF_ISSUES" || printf '[]'; }
}

test_job_heads_reads_a_forge_list_past_one_argument() {
  _pf_ws
  [ "${#PF_PRS}" -gt 131072 ] || { echo "fixture list is only ${#PF_PRS} bytes"; rm -rf "$T"; return 1; }
  local out; out="$(pipeline_job_heads "$T" bundle)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(jq 'length' <<<"$out")" 300 || { rm -rf "$T"; return 1; }       # the drafts are left out
  assert_eq "$(jq -r '.[0] | "\(.pr) \(.base) \(.title)"' <<<"$out")" "widget#1 main change 1" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_job_issues_reads_a_forge_list_past_one_argument() {
  _pf_ws
  [ "${#PF_ISSUES}" -gt 131072 ] || { echo "fixture list is only ${#PF_ISSUES} bytes"; rm -rf "$T"; return 1; }
  local out; out="$(pipeline_job_issues "$T" bundle)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(jq 'length' <<<"$out")" 400 || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '.[399] | "\(.issue) \(.title)"' <<<"$out")" "widget#400 issue 400" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_job_readers_still_refuse_a_list_at_the_cap() {
  _pf_ws
  forge_issue_list() { jq -nc --argjson n "$_PIPELINE_ADOPT_MAX" '[range(0; $n) | {number: ., title: "t"}]'; }
  assert_contains "$(pipeline_job_issues "$T" bundle || true)" "or more open issues"
  rm -rf "$T"
}

# A read killed by its time limit leaves nothing behind (b162): the readers hold no temporary
# file. The forge hangs, the reader is killed as a time limit kills it, and TMPDIR is empty.
_pf_killed_leaves_nothing() { # <reader> <hanging forge function>
  _pf_ws
  mkdir -p "$T/tmp"
  eval "$2() { sleep 3; printf '[]'; }"
  ( export TMPDIR="$T/tmp"; "$1" "$T" bundle >/dev/null 2>&1 ) &
  local pid=$!
  sleep 0.7
  kill -KILL "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null || true
  local left; left="$(ls -A "$T/tmp")"
  [ -z "$left" ] || { echo "a killed $1 left behind: $left"; sleep 3; rm -rf "$T"; return 1; }
  sleep 3; rm -rf "$T"
}
test_job_heads_killed_by_its_time_limit_leaves_no_file() { _pf_killed_leaves_nothing pipeline_job_heads forge_pr_list; }
test_job_issues_killed_by_its_time_limit_leaves_no_file() { _pf_killed_leaves_nothing pipeline_job_issues forge_issue_list; }
