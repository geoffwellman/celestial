# shellcheck shell=bash
# THE SESSION TAG OF A LAUNCHED AGENT (b287; lib/run.sh _run_gateway_env). The gateway keeps one account per tag, so an agent's tag
# is its own name, whoever launched it. Agents start agents, so every launch here is made from one whose own tag is `core`.
# The launch lines are dry runs with the masks taken off, so a line shows the words the pane would get; a key is only ever the
# name of its file there.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/tests/lib/run-cmd-helpers.sh"

_tag_launcher() { export CEL_SESSION_ID=core; _run_gateway_env_mask() { :; }; }
# Every role on <runtime>: pi through the gateway, or omp on a provider of its own, which gets the gateway's words for a later switch.
_tag_profiles() { # <pi|omp>
  local p
  case "$1" in
    pi) p='{ runtime: pi, model: claude/claude-opus-5-5, via: gateway }' ;;
    omp) p='{ runtime: omp, model: openai-codex/gpt-5.5 }' ;;
  esac
  sed -i '/^review:$/,$d' "$T/workspace.yaml"
  cat >>"$T/workspace.yaml" <<YAML
worker_profiles:
  tagged: $p
role_profiles: { orchestrator: tagged, solo: tagged, lead: tagged, member: tagged }
review: { runtime: pi, model: sonnet }
YAML
}
_tag_is() { # <kind> <the agent's name>
  local out tag
  out="$(_skv_run "$1")" || { printf '%s was refused:\n%s\n' "$1" "$out"; return 1; }
  tag="$(grep -oE 'CEL_SESSION_ID=[^ ]+' <<<"$out" | sort -u)"
  assert_eq "$1 $tag" "$1 CEL_SESSION_ID=$2"
}

test_a_products_agents_send_their_own_names_whoever_launched_them() {
  local rt
  for rt in pi omp; do
    _skv_fixture; _skv_solo
    sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
    _tag_profiles "$rt"; _tag_launcher
    _tag_is orchestrator bundle-orch && _tag_is lane bundle-web && _tag_is lead bundle-lead \
      || { echo "on $rt"; _ws_gateway_clean; return 1; }
    _ws_gateway_clean
  done
}

test_reviewers_and_the_agents_of_a_job_send_their_own_names() {
  _skv_fixture; _skv_records; _tag_profiles pi; _tag_launcher
  _tag_is reviewer widget-pr-12-review && _tag_is reviewer-qa widget-pr-12-qa-browser && _tag_is reviewer-focus widget-pr-12-review-security \
    && _tag_is reviewer-job bundle-job-review && _tag_is reviewer-shared reviewer-j3 && _tag_is reviewer-shared-qa qa-j4 \
    || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

test_a_team_member_sends_its_own_name() {
  local rt
  for rt in pi omp; do
    _skv_member; _tag_profiles "$rt"; _tag_launcher
    _tag_is member "$ALIAS" || { echo "on $rt"; _ws_gateway_clean; return 1; }
    _ws_gateway_clean
  done
}

# The same agent started again, by another launcher and by none, sends the tag it had: the gateway leaves it on its account.
test_a_restarted_lane_keeps_its_tag_whoever_restarts_it() {
  _skv_fixture; _skv_solo; _tag_profiles pi; _tag_launcher
  mkdir -p "$T/.cel/solo/bundle/lane-web"
  _run_orch_agent() { printf 'bundle-web\tw9:p1\tidle\t/s/lane.jsonl\tpi\n'; }
  local by out
  for by in core celestial-orch ''; do
    out="$(have() { return 0; }; cd "$T" && CEL_SESSION_ID="$by" CEL_PROC_ROOT="$(mktemp -d)" \
      cmd_run solo --product bundle --lane web --restart --dry-run 2>&1)" || { printf 'restart refused: %s\n' "$out"; _ws_gateway_clean; return 1; }
    assert_contains "$out" "--session /s/lane.jsonl" || { _ws_gateway_clean; return 1; }
    assert_eq "[$by] $(grep -oE 'CEL_SESSION_ID=[^ ]+' <<<"$out" | sort -u)" "[$by] CEL_SESSION_ID=bundle-web" || { _ws_gateway_clean; return 1; }
  done
  _ws_gateway_clean
}
