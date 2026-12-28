# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/run-cmd-helpers.sh"

test_append_flag_file_writes_the_body_and_no_arg_holds_a_newline() {
  _ws
  local AGENT_ARGS=() body=$'# Role\n\nline two' a
  _run_agent_args claude orchestrator "$body" 0 "$T"
  assert_eq "${AGENT_ARGS[0]}" "--append-system-prompt-file"
  assert_eq "${AGENT_ARGS[1]}" "$T/.cel/role-orchestrator.md"
  assert_eq "$(cat "$T/.cel/role-orchestrator.md")" "$body"
  for a in "${AGENT_ARGS[@]}"; do
    case "$a" in *$'\n'*) echo "arg contains a newline: $a"; return 1;; esac
  done
  rm -rf "$T"
}

# Core runs on omp through the gateway, on Opus.
test_the_shipped_core_default_is_omp_on_gateway_opus() {
  assert_eq "$(yq -r '.defaults.core.runtime' "$CEL_ROOT/agents.yaml")" omp
  assert_eq "$(yq -r '.defaults.core.model' "$CEL_ROOT/agents.yaml")" anthropic/claude-opus-5-6
  assert_eq "$(yq -r '.defaults.core.via' "$CEL_ROOT/agents.yaml")" gateway
}

# `cel agent start core` hands its argv to the one run path as `cmd_run core`. The run
# library is stubbed so the test sees exactly what the dispatcher passed.
test_cel_core_dispatches_to_cmd_run_core() {
  local root; root="$(mktemp -d)"
  mkdir -p "$root/bin"
  cp "$CEL_ROOT/bin/cel" "$root/bin/cel"
  cp -r "$CEL_ROOT/lib" "$root/lib"
  cp "$CEL_ROOT/VERSION" "$root/" 2>/dev/null || true
  printf 'cmd_run() { printf "%%s\\n" "$@"; }\n' > "$root/lib/run.sh"
  local core
  core="$("$root/bin/cel" agent start core --restart --model x/y --dry-run 2>&1)"
  assert_eq "$core" "$(printf 'core\n--restart\n--model\nx/y\n--dry-run')"
  rm -rf "$root"
}

# Merging pools changes nothing on a box until the owner applies them: with
# gateway.pools set but no pools-applied.json, every launch path - pi, omp,
# reviewer, core - prints the line it printed before pools existed.
test_without_pools_applied_every_launch_line_is_byte_identical_to_todays() {
  _pools_ws
  local what before after
  for what in gpi gomp reviewer core; do
    sed -i '/^  pools:/,$d' "$CEL_CONFIG_FILE"
    before="$(_pools_launch "$what")"
    case "$what" in
      gpi|reviewer) assert_contains "$before" "--model ompgw-claude/claude-" || { _pools_clean; return 1; } ;;
      core) assert_contains "$before" "--model celgw/omp/claude-opus-5-6" || { _pools_clean; return 1; } ;;
      *) assert_contains "$before" "--model celgw/omp/claude-opus-5-5" || { _pools_clean; return 1; } ;;
    esac
    _pools_config
    after="$(_pools_launch "$what")"
    assert_eq "$after" "$before" || { echo "$what changed with pools set but not applied"; _pools_clean; return 1; }
  done
  _pools_clean
}

# Before pools are applied a reviewer's sonnet is the newest BARE id the
# gateway serves: a newer Sonnet listed only under omp/ (or under a pool
# segment) is not what a bare launch is served, so it is never picked.
test_reviewer_sonnet_before_pools_apply_counts_bare_ids_only() {
  _pools_ws; _pools_config
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"claude-sonnet-5-5"},{"id":"omp/claude-sonnet-5-9"},{"id":"work/claude-sonnet-6-0"}]}' ;;
esac
EOS
  local out; out="$(_pools_launch reviewer)"
  assert_contains "$out" "--model ompgw-claude/claude-sonnet-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}

# A reviewer --model that spells a configured pool is refused by name until the
# pools are applied: before that no account carries the pool, and the gateway
# would answer the launch with an unknown model.
test_reviewer_pool_spelled_model_is_refused_until_pools_apply() {
  _pools_ws; _pools_config
  local out rc=0
  out="$(_pools_launch reviewer --model work/claude-sonnet-5-5)" || rc=$?
  [ "$rc" != 0 ] || { echo "a pool-spelled model launched before apply: $out"; _pools_clean; return 1; }
  assert_contains "$out" "pools are not applied on this gateway yet" || { _pools_clean; return 1; }
  _pools_apply
  out="$(_pools_launch reviewer --model work/claude-sonnet-5-5)"
  assert_contains "$out" "--model ompgw-claude/work/claude-sonnet-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}

# a3: once applied, every launch path names its pool - the box default here,
# a pool the explicit --model spells when it spells one.
test_gateway_claude_launch_lines_name_their_pool_once_pools_apply() {
  _pools_ws; _pools_config; _pools_apply
  local out
  out="$(_pools_launch gpi)"; assert_contains "$out" "--model ompgw-claude/work/claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  out="$(_pools_launch gomp)"; assert_contains "$out" "--model celgw/work/claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  out="$(_pools_launch reviewer)"; assert_contains "$out" "--model ompgw-claude/work/claude-sonnet-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  out="$(_pools_launch core)"; assert_contains "$out" "--model celgw/work/claude-opus-5-6" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  out="$(_pools_launch gomp --model celgw/personal/claude-opus-5-5)"
  assert_contains "$out" "--model celgw/personal/claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  # a gateway id that names no pool takes the workspace's: the restart lines an apply prints (tests/gateway-pools-affected.test.sh)
  out="$(_pools_launch gomp --model celgw/claude-opus-5-5)"; assert_contains "$out" "--model celgw/work/claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  out="$(_pools_launch gpi --model ompgw-claude/claude-opus-5-5)"; assert_contains "$out" "--model ompgw-claude/work/claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  # review.pool wins over the box default for reviewers
  printf '  pool: personal\n' >>"$T/workspace.yaml"
  out="$(_pools_launch reviewer)"; assert_contains "$out" "--model ompgw-claude/personal/claude-sonnet-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}

# The unprefixed refusal at launch: a gateway Claude model that resolves to no
# pool, and a stale celgw/omp/<id>, are refused by name before a pane spawns.
test_a_gateway_claude_launch_with_no_pool_is_vetoed_once_pools_apply() {
  _pools_ws; _pools_config ""; _pools_apply
  local out rc=0
  out="$(_pools_launch gpi)" || rc=$?
  [ "$rc" != 0 ] || { echo "a launch with no pool was admitted: $out"; _pools_clean; return 1; }
  assert_contains "$out" "names no pool and gateway.default_pool is unset" || { _pools_clean; return 1; }
  ! grep -q -- '--kind' <<<"$out" || { echo "a vetoed launch reached the pane"; _pools_clean; return 1; }
  rc=0; out="$(_pools_launch core)" || rc=$?
  [ "$rc" != 0 ] || { echo "core with no pool was admitted"; _pools_clean; return 1; }
  printf '  default_pool: work\n' >>"$CEL_CONFIG_FILE"
  rc=0; out="$(_pools_launch gomp --model celgw/omp/claude-opus-5-5)" || rc=$?
  [ "$rc" != 0 ] || { echo "a stale celgw/omp launch was admitted: $out"; _pools_clean; return 1; }
  assert_contains "$out" "'omp' (named in the model) is no pool in gateway.pools"
  _pools_clean
}

test_omp_launch_passes_a_subagent_role_overlay_in_its_pool_once_applied() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_clean; return 1; }
  local ov n; ov="$(_subagent_overlays)"; n="$(grep -c . <<<"$ov")"
  [ "$n" = 1 ] || { echo "$n overlays written, want 1"; _subagent_clean; return 1; }
  grep -qF -- "--config=$ov" "$T/herdr.log" || { echo "the launch does not pass $ov"; _subagent_clean; return 1; }
  # the Claude roles in the launch's pool, plan moved into it; the Codex roles are
  # not named at all: omp keeps the box's own for them
  ! grep -q 'gpt-5' "$ov" || { echo "a Codex role is in the overlay"; _subagent_clean; return 1; }
  assert_eq "$(yq -c '.modelRoles' "$ov" | jq -cS .)" \
    '{"default":"celgw/work/claude-opus-5-5","plan":"celgw/work/claude-fable-5:auto","task":"celgw/work/claude-haiku-5-5:auto","tiny":"celgw/work/claude-haiku-5-5:auto"}' \
    || { _subagent_clean; return 1; }
  assert_eq "$(stat -c %a "$ov")" 600 || { _subagent_clean; return 1; }
  _subagent_clean
}

test_omp_subagent_overlay_names_the_workspace_pool_not_the_box_default() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr
  printf '  workspace_pools:\n    alpha: personal\n' >>"$CEL_CONFIG_FILE"
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_clean; return 1; }
  local ov; ov="$(_subagent_overlays)"
  [ -n "$ov" ] || { echo "no overlay was written"; _subagent_clean; return 1; }
  assert_eq "$(yq -r '.modelRoles.task' "$ov")" celgw/personal/claude-haiku-5-5:auto || { _subagent_clean; return 1; }
  ! grep -q 'celgw/work/' "$ov" || { echo "the box default pool leaked into the overlay"; _subagent_clean; return 1; }
  _subagent_clean
}

# A BOX WITH NO CLAUDE ROLE NAMES NO SUBAGENT ROLE: no overlay is written and no
# --config is passed, so omp keeps the box's own roles as they are.
test_a_box_with_no_claude_role_gets_no_subagent_overlay() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr
  cat >"$GWT/omp/config.yml" <<'YAML'
modelRoles:
  smol: openai-codex/gpt-5.6-sol
  advisor: openai-codex/gpt-5.6-sol
YAML
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_clean; return 1; }
  grep -q 'agent start' "$T/herdr.log" || { echo "the launch did not start"; _subagent_clean; return 1; }
  [ -z "$(_subagent_overlays)" ] || { echo "an overlay was written for a box with no Claude role"; _subagent_clean; return 1; }
  ! grep -q 'subagents.yml' "$T/herdr.log" || { echo "the launch passes a subagent overlay"; _subagent_clean; return 1; }
  _subagent_clean
}

test_without_pools_applied_omp_launch_lines_are_byte_identical() {
  _pools_ws; _pools_config; _subagent_box; _subagent_herdr
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_clean; return 1; }
  [ -z "$(_subagent_overlays)" ] || { echo "an overlay was written before apply"; _subagent_clean; return 1; }
  local before after
  before="$(_pools_launch gomp)"
  sed -i '/^  pools:/,$d' "$CEL_CONFIG_FILE"
  after="$(_pools_launch gomp)"
  assert_eq "$after" "$before" || { _subagent_clean; return 1; }
  assert_contains "$before" "--model celgw/omp/claude-opus-5-5" || { printf '%s\n' "$before"; _subagent_clean; return 1; }
  ! grep -q -- '--config=.*subagents' <<<"$before" || { echo "a subagent overlay is in the line before apply"; _subagent_clean; return 1; }
  _subagent_clean
}

test_a_pi_launch_subagents_inherit_its_parent_pool_model() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr
  _subagent_launch gpi || { cat "$T/launch.out"; _subagent_clean; return 1; }
  grep -qF -- '--model ompgw-claude/work/claude-opus-5-5' "$T/herdr.log" \
    || { echo "the pi launch is not on its pool model"; _subagent_clean; return 1; }
  # cel writes no subagent model for pi: its subagents take the parent's model
  ! grep -rqs 'subagents' "$GWT/pi" || { echo "a pi subagent setting was written"; _subagent_clean; return 1; }
  _subagent_clean
}

# THE SUBAGENT CHECK READS THE GATEWAY'S MODELS: when they cannot be read, the
# launch is refused by name, before any roles file is written or a pane starts.
test_a_subagent_overlay_is_refused_when_the_gateway_models_cannot_be_read() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr
  yq -y -i 'del(.worker_profiles.gomp.via)' "$T/workspace.yaml"
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) exit 1 ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  _subagent_launch gomp && { echo "a launch whose gateway models could not be read was admitted"; _subagent_clean; return 1; }
  assert_contains "$(cat "$T/launch.out")" "the gateway's models could not be read - nothing was launched" \
    || { cat "$T/launch.out"; _subagent_clean; return 1; }
  ! grep -q 'agent start' "$T/herdr.log" || { echo "a pane was started"; _subagent_clean; return 1; }
  [ -z "$(_subagent_overlays)" ] || { echo "an overlay was written"; _subagent_clean; return 1; }
  _subagent_clean
}

test_a_subagent_role_the_pool_does_not_serve_refuses_the_launch_by_name() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr
  export SUBAGENT_UNSERVED=work/claude-haiku-5-5
  _subagent_launch gomp && { echo "a launch with a subagent role the pool does not serve was admitted"; _subagent_clean; return 1; }
  assert_contains "$(cat "$T/launch.out")" "the subagent role task of widget-orch is work/claude-haiku-5-5, which the gateway does not serve in pool work" \
    || { cat "$T/launch.out"; _subagent_clean; return 1; }
  ! grep -q 'agent start' "$T/herdr.log" || { echo "the agent was started"; _subagent_clean; return 1; }
  [ -z "$(_subagent_overlays)" ] || { echo "an overlay was written for the refused launch"; _subagent_clean; return 1; }
  _subagent_clean
}

test_a_pooled_omp_agent_is_refused_in_a_sandbox_and_writes_no_overlay() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr
  ( cd "$T" && cmd_run orchestrator --repo widget --profile gomp --sandbox fake --sandbox-models work/claude-opus-5-5 ) >"$T/launch.out" 2>&1 \
    && { echo "a pooled omp agent went into a sandbox"; _subagent_clean; return 1; }
  assert_contains "$(cat "$T/launch.out")" "nothing was made" || { cat "$T/launch.out"; _subagent_clean; return 1; }
  ! grep -q 'agent start' "$T/herdr.log" || { echo "a pane was started for the sandboxed launch"; _subagent_clean; return 1; }
  [ -z "$(_subagent_overlays)" ] || { echo "an overlay was written for the sandboxed launch"; _subagent_clean; return 1; }
  _subagent_clean
}

# An omp agent with no model names none at the sandbox's proxy, so the model
# check passes it; the pooled-omp refusal is what must stop it.
test_a_model_less_pooled_omp_agent_is_refused_in_a_sandbox_and_writes_no_overlay() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr
  printf 'runtime: { orchestrator: omp }\n' >>"$T/workspace.yaml"
  ( cd "$T" && cmd_run orchestrator --repo widget --sandbox fake --sandbox-models m1 ) >"$T/launch.out" 2>&1 \
    && { echo "a pooled omp agent with no model went into a sandbox"; _subagent_clean; return 1; }
  assert_contains "$(cat "$T/launch.out")" "cannot be carried into a sandbox yet - nothing was made" \
    || { cat "$T/launch.out"; _subagent_clean; return 1; }
  ! grep -q 'agent start' "$T/herdr.log" || { echo "a pane was started for the sandboxed launch"; _subagent_clean; return 1; }
  [ -z "$(_subagent_overlays)" ] || { echo "an overlay was written for the sandboxed launch"; _subagent_clean; return 1; }
  _subagent_clean
}

test_reviewer_row_records_the_pr_and_is_found_and_dropped_again() {
  _ws; _reviewers_fixture
  reviewers_record "$T" widget 71 w1:p3 widget-pr-71-review
  assert_eq "$(reviewers_rows | jq -r length)" 1
  assert_eq "$(reviewers_find "$T" widget 71 | jq -r .pane)" w1:p3
  assert_eq "$(reviewers_find "$T" widget 71 | jq -r .workspace)" "$T"
  assert_fails reviewers_find "$T" widget 72
  reviewers_drop "$T" widget 71
  assert_eq "$(reviewers_rows | jq -r length)" 0
  rm -rf "$T"
}

# The registry is box-wide, and two workspaces may both hold a `widget` with
# a #12. They are two reviews: one workspace's launch must neither find, nor
# replace, nor drop the other's row.
test_reviewer_rows_for_one_repo_and_pr_in_two_workspaces_are_two_reviews() {
  _ws; _reviewers_fixture
  local other="$T/other"; mkdir -p "$other/repos/widget"
  reviewers_record "$T" widget 12 w1:p1 widget-pr-12-review
  reviewers_record "$other" widget 12 w2:p1 widget-pr-12-review
  assert_eq "$(reviewers_rows | jq -r length)" 2 || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_find "$T" widget 12 | jq -r .pane)" w1:p1 || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_find "$other" widget 12 | jq -r .pane)" w2:p1 || { rm -rf "$T"; return 1; }
  reviewers_drop "$T" widget 12
  assert_fails reviewers_find "$T" widget 12 || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_find "$other" widget 12 | jq -r .pane)" w2:p1
  rm -rf "$T"
}

# Rows written before the key carried a workspace are read by where they were
# cut from (`repodir` is <workspace>/repos/<repo>); one with no such evidence
# belongs only to a workspace that has the repo. Recording the key again
# replaces that workspace's legacy row and leaves the other's alone.
test_legacy_reviewer_rows_are_keyed_by_the_workspace_they_were_cut_from() {
  _ws; _reviewers_fixture
  local other="$T/other" bare="$T/bare"; mkdir -p "$other/repos/widget" "$bare"
  printf '%s\n' "$(jq -nc --arg a "$T/repos/widget" --arg b "$other/repos/widget" '[
    {repo:"widget", pr:12, pane:"w1:p1", agent:"widget-pr-12-review", repodir:$a},
    {repo:"widget", pr:12, pane:"w2:p1", agent:"widget-pr-12-review", repodir:$b},
    {repo:"widget", pr:13, pane:"w3:p1", agent:"widget-pr-13-review"}]')" > "$CEL_REVIEWERS_STATE"
  assert_eq "$(reviewers_find "$T" widget 12 | jq -r .pane)" w1:p1 || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_find "$other" widget 12 | jq -r .pane)" w2:p1 || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_find "$T" widget 13 | jq -r .pane)" w3:p1 || { rm -rf "$T"; return 1; }
  assert_fails reviewers_find "$bare" widget 13 || { rm -rf "$T"; return 1; }
  reviewers_record "$T" widget 12 w1:p9 widget-pr-12-review
  assert_eq "$(reviewers_rows | jq -r length)" 3 || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_find "$T" widget 12 | jq -c '[.pane, .workspace]')" "$(jq -nc --arg w "$T" '["w1:p9", $w]')" || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_find "$other" widget 12 | jq -r .pane)" w2:p1
  rm -rf "$T"
}

# A row with no workspace and no repodir (one `cel gc` adopted from the
# roster, say) when TWO registered workspaces hold the repo is neither's: it
# is not found by either, and recording the key in one never deletes it.
test_workspace_less_reviewer_row_is_nobodys_while_two_workspaces_have_the_repo() {
  _ws; _reviewers_fixture
  local b="$T/b"; mkdir -p "$b/repos/widget"
  export CEL_REGISTRY="$T/registry.yaml"
  registry_add alpha "$T" ""; registry_add beta "$b" ""
  printf '%s\n' '[{"repo":"widget","pr":12,"pane":"wA:p1","agent":"widget-pr-12-review"}]' > "$CEL_REVIEWERS_STATE"
  assert_fails reviewers_find "$T" widget 12 || { rm -rf "$T"; return 1; }
  assert_fails reviewers_find "$b" widget 12 || { rm -rf "$T"; return 1; }
  reviewers_record "$b" widget 12 wB:p1 widget-pr-12-review
  assert_eq "$(reviewers_rows | jq -c '[.[] | .pane] | sort')" '["wA:p1","wB:p1"]' || { rm -rf "$T"; return 1; }
  reviewers_drop "$T" widget 12
  assert_eq "$(reviewers_rows | jq -c '[.[] | .pane] | sort')" '["wA:p1","wB:p1"]'
  rm -rf "$T"
}

test_gc_rebuild_keeps_a_proven_workspace_and_another_workspace_cannot_take_the_reviewer() {
  _reviewers_two_ws_rebuild 1
  local out rc=0 rows
  rows="$(reviewers_rows)"
  assert_eq "$(printf '%s' "$rows" | jq -c '[.[] | [.pane, .workspace]]')" "$(jq -nc --arg w "$T" '[["wA:p1", $w]]')" \
    || { rm -rf "$T" "$RW_B"; return 1; }
  out="$(cd "$RW_B" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { printf 'workspace B took over A'"'"'s reviewer: %s\n' "$out" >&2; rm -rf "$T" "$RW_B"; return 1; }
  assert_contains "$out" "belongs to workspace $T" || { rm -rf "$T" "$RW_B"; return 1; }
  assert_eq "$(reviewers_rows)" "$rows"
  rm -rf "$T" "$RW_B"
}

test_gc_rebuild_without_proof_leaves_a_row_another_workspace_cannot_take() {
  _reviewers_two_ws_rebuild 0
  local out rc=0 rows
  rows="$(reviewers_rows)"
  assert_eq "$(printf '%s' "$rows" | jq -c '[.[] | [.pane, (.workspace // "")]]')" '[["wA:p1",""]]' \
    || { rm -rf "$T" "$RW_B"; return 1; }
  out="$(cd "$RW_B" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { printf 'workspace B took over an unattributed reviewer: %s\n' "$out" >&2; rm -rf "$T" "$RW_B"; return 1; }
  assert_contains "$out" "cannot be proven" || { rm -rf "$T" "$RW_B"; return 1; }
  assert_eq "$(reviewers_rows)" "$rows"
  rm -rf "$T" "$RW_B"
}

# A registry that does not parse is UNKNOWN, not empty: read as empty, it
# admits a second reviewer beside one whose row was in it. Nothing is written
# over it, and admission refuses until `cel gc` rebuilds it.
test_reviewer_registry_that_does_not_parse_is_unknown_and_refuses_admission() {
  _ws_review; _reviewers_fixture
  _run_stub_roster "$T/elsewhere" -
  printf 'not json' > "$CEL_REVIEWERS_STATE"
  local rc=0 out
  reviewers_rows >/dev/null || rc=$?
  assert_eq "$rc" 2 || { rm -rf "$T"; return 1; }
  rc=0; reviewers_find "$T" widget 12 >/dev/null || rc=$?
  assert_eq "$rc" 2 || { rm -rf "$T"; return 1; }
  assert_fails reviewers_record "$T" widget 12 w1:p1 widget-pr-12-review 2>/dev/null || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$CEL_REVIEWERS_STATE")" 'not json' || { rm -rf "$T"; return 1; }
  rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --dry-run 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { printf 'admitted a reviewer over an unreadable registry: %s\n' "$out" >&2; rm -rf "$T"; return 1; }
  assert_contains "$out" "reviewer registry"
  rm -rf "$T"
}

# Today a second `cel agent start reviewer --pr 12` gives you two reviewers for one
# PR and no way to tell them apart. One PR, one reviewer.
test_second_reviewer_for_the_same_pr_reuses_the_pane_and_adds_no_row() {
  _ws_review; _reviewers_fixture
  _run_stub_roster "$T/repos/widget" widget-pr-12-review
  reviewers_record "$T" widget 12 wQ:p1 widget-pr-12-review
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run)"
  assert_contains "$out" wQ:p1
  case "$out" in *'tab "PR reviewer"'*) printf 'a second pane was split for one PR\n' >&2; return 1;; esac
  assert_eq "$(reviewers_rows | jq -r length)" 1
  rm -rf "$T"
}

# A Rex reviewer that went by other means (pane off the roster, its PID
# generation exited, no retirement of ours in flight) left a row that refused
# every relaunch for its PR - here Rex does not answer, so `cel agent start
# reviewer` cannot reconcile it itself. gc drops that row - only the row: the
# receipt stays as evidence - and the next `cel agent start reviewer` launches.
test_reviewer_relaunches_after_gc_drops_a_gone_rex_reviewers_row() {
  _rv_dead_rex_reviewer silent
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --dry-run 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a stale Rex row was reused: $out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "not confirmed live" || { _ws_gateway_clean; return 1; }
  _run_gc
  assert_eq "$(reviewers_rows | jq -r length)" 0 || { _ws_gateway_clean; return 1; }
  [ -f "$RV_RECEIPT" ] || { echo "gc removed the Rex receipt"; _ws_gateway_clean; return 1; }
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --dry-run 2>&1)" \
    || { printf 'relaunch refused after gc: %s\n' "$out" >&2; _ws_gateway_clean; return 1; }
  assert_contains "$out" "agent start widget-pr-12-review --kind pi" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# THE SAME BY HAND, WITHOUT WAITING FOR gc: a Rex server restart (or a box
# reset) ended the reviewer, and Rex either took its terminal with it or
# restored it holding only the finished program. `cel agent stop reviewer`
# reconciles it (only its row goes; the receipt stays as evidence, and the
# reconcile is recorded), and the next `cel agent start reviewer` for the PR
# launches a fresh one.
test_reviewer_relaunches_after_stop_reconciles_a_rex_reviewer_whose_runtime_ended() {
  local terminal out rc said
  for terminal in gone finished; do
    _rv_dead_rex_reviewer "$terminal"
    said='its terminal is gone'
    [ "$terminal" = gone ] || said='its terminal shows only its finished program (exit 0)'
    rc=0; out="$("$CEL_ROOT/bin/cel" agent stop reviewer widget#12 --workspace alpha 2>&1)" || rc=$?
    assert_eq "$rc" 0 || { echo "$terminal: $out"; _ws_gateway_clean; return 1; }
    assert_contains "$out" 'reconciled: runtime already ended' || { _ws_gateway_clean; return 1; }
    assert_contains "$out" "$said" || { _ws_gateway_clean; return 1; }
    assert_eq "$(reviewers_rows | jq -r length)" 0 || { _ws_gateway_clean; return 1; }
    [ -f "$RV_RECEIPT" ] || { echo "the reconcile removed the Rex receipt"; _ws_gateway_clean; return 1; }
    compgen -G "$T/rex/retirements/reconciled/widget-pr-12-review-*.json" >/dev/null || { echo "$terminal: no record"; _ws_gateway_clean; return 1; }
    out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --dry-run 2>&1)" \
      || { printf 'relaunch refused after the reconcile: %s\n' "$out" >&2; _ws_gateway_clean; return 1; }
    assert_contains "$out" "agent start widget-pr-12-review --kind pi" || { _ws_gateway_clean; return 1; }
    _ws_gateway_clean
  done
}

# A REVIEWER THAT DIED WITH THE BOX, ITS ROW STILL THERE, ITS TERMINAL STILL
# SHOWN: `cel agent start reviewer` refused it ("not confirmed live; reconcile
# its canonical retirement") until the row was removed by hand. It reconciles
# it itself now, through the same retirement `cel agent stop reviewer` runs,
# and goes on to a fresh one: a dry run says so and previews the launch,
# changing nothing; a real one drops only the row - the receipt and the record
# of the reconcile stay - and goes on to read the PR (whose forge, here, does
# not answer, so it stops there).
test_reviewer_start_reconciles_a_recorded_reviewer_whose_runtime_died_and_starts_afresh() {
  _rv_dead_rex_reviewer finished
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --dry-run 2>&1)" \
    || { printf 'a dead reviewer refused the relaunch: %s\n' "$out" >&2; _ws_gateway_clean; return 1; }
  assert_contains "$out" "its runtime already ended (its terminal shows only its finished program, exit 0) - its row would be reconciled" || { _ws_gateway_clean; return 1; }
  assert_contains "$out" "agent start widget-pr-12-review --kind pi" || { _ws_gateway_clean; return 1; }
  assert_eq "$(reviewers_rows | jq -r length)" 1 || { _ws_gateway_clean; return 1; }
  ! compgen -G "$T/rex/retirements/*" >/dev/null || { echo 'a dry run recorded a reconcile'; _ws_gateway_clean; return 1; }
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  assert_contains "$out" "its row was reconciled" || { echo "$out"; _ws_gateway_clean; return 1; }
  case "$out" in *'not confirmed live'*) echo "refused after its own reconcile: $out"; _ws_gateway_clean; return 1 ;; esac
  assert_eq "$(reviewers_rows | jq -r length)" 0 || { _ws_gateway_clean; return 1; }
  [ -f "$RV_RECEIPT" ] || { echo "the reconcile removed the Rex receipt"; _ws_gateway_clean; return 1; }
  jq -e '.stage == "reconciled" and .terminal == "finished 0" and .receipt.identity.name == "widget-pr-12-review"' \
    "$T"/rex/retirements/reconciled/widget-pr-12-review-*.json >/dev/null || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# Whatever is not provably gone is answered as before, and its row stays: a
# runtime that still runs is reused; a terminal running something, or a Rex
# that does not answer, refuses the relaunch; so does a receipt that cannot be
# read (the live inventory itself cannot be read then).
test_reviewer_start_answers_as_before_a_recorded_reviewer_not_provably_gone() {
  local terminal out rc live
  _rv_dead_rex_reviewer finished
  sleep 300 & live=$!
  jq --argjson pid "$live" --arg s "$(_rex_pid_start "$live")" '.pid = $pid | .pid_start = $s' "$RV_RECEIPT" > "$T/r" && mv "$T/r" "$RV_RECEIPT"
  rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  kill "$live"; wait "$live" 2>/dev/null || true
  assert_eq "$rc" 0 || { echo "$out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "reviewer for widget#12 is already running as widget-pr-12-review in pane rex/widget-review/terminal - reusing it" || { _ws_gateway_clean; return 1; }
  assert_eq "$(reviewers_rows | jq -r length)" 1 || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
  for terminal in running silent unreadable; do
    case "$terminal" in unreadable) _rv_dead_rex_reviewer finished; printf 'not json\n' > "$RV_RECEIPT" ;; *) _rv_dead_rex_reviewer "$terminal" ;; esac
    rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "$terminal: started over it: $out"; _ws_gateway_clean; return 1; }
    case "$terminal" in
      unreadable) assert_contains "$out" "native inventory is unreadable" || { echo "$terminal"; _ws_gateway_clean; return 1; } ;;
      *) assert_contains "$out" "recorded reviewer for widget#12 is not confirmed live, and it could not be reconciled" || { echo "$terminal"; _ws_gateway_clean; return 1; } ;;
    esac
    assert_eq "$(reviewers_rows | jq -r length)" 1 || { echo "$terminal"; _ws_gateway_clean; return 1; }
    ! compgen -G "$T/rex/retirements/reconciled/*" >/dev/null || { echo "$terminal: recorded a reconcile"; _ws_gateway_clean; return 1; }
    _ws_gateway_clean
  done
}

# A read-modify-write with no lock is two reviewers overwriting each other.
# The whole update is held under a lock on the registry, and a registry
# somebody else is holding is REFUSED rather than clobbered.
test_reviewer_registry_update_is_refused_while_another_writer_holds_it() {
  _ws; _reviewers_fixture
  reviewers_record "$T" widget 71 w1:p3 widget-pr-71-review
  local fd; exec {fd}>"$CEL_REVIEWERS_STATE.lock"; flock "$fd"
  ( CEL_REVIEWERS_LOCK_WAIT=1 assert_fails reviewers_record "$T" gadget 99 w1:p9 gadget-pr-99-review )
  exec {fd}>&-
  assert_eq "$(reviewers_rows | jq -r length)" 1
  assert_eq "$(reviewers_find "$T" widget 71 | jq -r .pane)" w1:p3
  rm -rf "$T"
}

# The registry lock silences only its own open. A bare `exec {fd}>lock
# 2>/dev/null` pointed the caller's stderr at /dev/null for the rest of the
# process, so every warning after a registry write vanished.
test_regression_reviewer_registry_write_leaves_later_stderr_visible() {
  _ws; _reviewers_fixture
  local err
  err="$( { reviewers_record "$T" widget 71 w1:p3 widget-pr-71-review >/dev/null; printf 'later-stderr\n' >&2; } 2>&1 )"
  assert_contains "$err" later-stderr || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_find "$T" widget 71 | jq -r .pane)" w1:p3
  rm -rf "$T"
}

test_reviewer_reads_the_prs_own_tree_not_the_orchestrator_checkout() {
  _ws_pr_fixture
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  assert_contains "$(cat "$HERDR_LOG")" "pane send-text w1:p9 env "
  assert_contains "$(cat "$HERDR_LOG")" "CEL_SESSION_ID=widget-pr-12-review"
  local cwd; cwd="$(grep -o -- '--cwd [^ ]*' "$HERDR_LOG" | head -1 | cut -d' ' -f2)"
  [ -n "$cwd" ] || { echo "no pane cwd in the herdr log"; return 1; }
  [ "$cwd" != "$T/repos/widget" ] || { echo "reviewer opened in the orchestrator's checkout"; return 1; }
  assert_eq "$(git -C "$cwd" rev-parse HEAD)" "$HEAD_SHA"
  # ...and it is detached, so nothing in it is a branch anyone could push.
  assert_fails git -C "$cwd" symbolic-ref -q HEAD
  assert_eq "$(reviewers_find "$T" widget 12 | jq -r .checkout)" "$cwd"
  reviewer_checkout_release widget 12
  rm -rf "$T"
}

test_reviewer_refuses_to_start_without_gateway_api_key() {
  _ws_pr_fixture
  rm -f "$CEL_GATEWAY_STATE/api-key"
  local out
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" \
    && { echo "reviewer started without the gateway api key"; reviewer_checkout_release widget 12; rm -rf "$T"; return 1; }
  assert_contains "$out" "gateway API key" \
    || { reviewer_checkout_release widget 12; rm -rf "$T"; return 1; }
  ! grep -q "agent start" "$HERDR_LOG" \
    || { echo "reviewer process started without the gateway api key"; reviewer_checkout_release widget 12; rm -rf "$T"; return 1; }
  reviewer_checkout_release widget 12
  rm -rf "$T"
}

test_reviewer_test_fixture_does_not_mutate_callers_pi_models() {
  local caller_pi; caller_pi="$(mktemp -d)"
  printf '%s\n' '{"providers":{"personal":{"baseUrl":"https://example.invalid"}}}' >"$caller_pi/models.json"
  export CEL_PI_AGENT_DIR="$caller_pi"
  _ws_pr_fixture
  local before; before="$(cat "$caller_pi/models.json")"
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  assert_eq "$(cat "$caller_pi/models.json")" "$before"
  reviewer_checkout_release widget 12
  _ws_gateway_clean
  rm -rf "$caller_pi"
}

test_reviewer_process_inherits_gateway_environment_from_shell_prefix() {
  _ws_pr_fixture
  local typed_prefix=""
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane run")
        shift 3
        bash -c "$*" >/dev/null
        ;;
      "pane send-text") typed_prefix="$4" ;;
      "agent start")
        bash -c "$typed_prefix sh -c 'printf \"%s|%s\" \"\${OMP_GATEWAY_TOKEN:-}\" \"\${CEL_SESSION_ID:-}\"'" > "$T/agent-env"
        ;;
      *) : ;;
    esac
  }
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  assert_eq "$(cat "$T/agent-env")" "reviewer-test-api-key|widget-pr-12-review"
  local models="$GWT/pi/models.json"
  assert_eq "$(jq -r '.providers["ompgw-claude"].apiKey' "$models")" '$OMP_GATEWAY_TOKEN'
  assert_eq "$(jq -r '.providers["ompgw-claude"].api' "$models")" "anthropic-messages"
  assert_eq "$(jq -r '.providers["ompgw-claude"].baseUrl' "$models")" "http://127.0.0.1:8317"
  assert_eq "$(jq -r '.providers["ompgw-claude"].headers["x-session-id"]' "$models")" '$CEL_SESSION_ID'
  assert_eq "$(jq -r '.providers["ompgw-claude"].models[] | select(.id == "claude-opus-5-5") | .id' "$models")" "claude-opus-5-5"
  reviewer_checkout_release widget 12
  rm -rf "$T"
}

# A claim about "main" anchored to a directory is not a claim. The brief names
# the head it is reading and the base it compares against, and says how to tell
# that the head has moved since the pane started.
test_reviewer_brief_names_the_head_sha_and_the_base() {
  _ws_pr_fixture
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  local body; body="$(cat "$T/.cel/reviews/pr-12/role-reviewer.md")"
  assert_contains "$body" "$HEAD_SHA"
  assert_contains "$body" "origin/main"
  assert_contains "$body" "cel pr view widget#12 --json"
  reviewer_checkout_release widget 12
  rm -rf "$T"
}

# REVIEW EVIDENCE IS PRIVATE WHATEVER THE UMASK. retire.mjs refuses a reviewer
# whose evidence a group could write (unsafe_evidence_permissions); a box with
# umask 002 made every .cel/reviews/pr-<n>, QA shots directory and the runtime's
# own native session group-writable, so no Rex reviewer could be retired. The
# launch makes them 0700/0600, and the runtime itself starts under umask 077.
test_reviewer_evidence_is_private_under_a_group_writable_umask() {
  _ws_pr_fixture
  local typed_prefix=""
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") typed_prefix="$4" ;;
      "agent start") bash -c "$typed_prefix sh -c umask" > "$T/runtime-umask" ;;
      *) : ;;
    esac
  }
  ( umask 002; cd "$T" && cmd_run reviewer --repo widget --pr 12 && cmd_run reviewer --repo widget --pr 12 --qa browser ) >/dev/null 2>&1
  assert_eq "$(stat -c %a "$T/.cel/reviews")" 700 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/.cel/reviews/pr-12")" 700 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/.cel/reviews/pr-12/role-reviewer.md")" 600 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/.cel/reviews/pr-12/qa-browser.role-reviewer.md")" 600 || { rm -rf "$T"; return 1; }
  local shots="$T/.cel/reviews/pr-12/qa-review-6-widget-browser.shots"
  assert_eq "$(stat -c %a "$shots")" 700 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$shots/$HEAD_SHA")" 700 || { rm -rf "$T"; return 1; }
  assert_contains "$(<"$T/.cel/reviews/pr-12/qa-browser.role-reviewer.md")" "$shots/$HEAD_SHA/" || { rm -rf "$T"; return 1; }
  # what the runtime creates (Pi's session, its task metadata, screenshots)
  assert_eq "$(cat "$T/runtime-umask")" 0077 || { echo "the reviewer runtime does not start under umask 077"; rm -rf "$T"; return 1; }
  reviewer_checkout_release widget 12; reviewer_checkout_release widget 12 "" browser qa
  rm -rf "$T"
}

# A reviewer's pane closes when its PR closes; a checkout that outlives the
# pane is the same litter in a new form.
test_reviewer_checkout_is_removed_when_the_reviewer_is_released() {
  _ws_pr_fixture
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  local cwd; cwd="$(reviewers_find "$T" widget 12 | jq -r .checkout)"
  [ -d "$cwd" ] || { echo "no reviewer checkout was made"; return 1; }
  reviewer_checkout_release widget 12
  [ ! -e "$cwd" ] || { echo "the reviewer's checkout outlived it"; return 1; }
  git -C "$T/repos/widget" worktree list | grep -q "$cwd" \
    && { echo "a worktree registration was left behind"; return 1; }
  rm -rf "$T"
}

# The workspace's name for a repo is a nickname, not a GitHub slug; the PR
# is read from the repo's declared GitHub identity instead.
test_reviewer_asks_github_by_slug_not_local_name() {
  _ws_pr_fixture
  sed -i 's#git@github.com:someone/widget.git#git@github.com:acme/widget-gh.git#' "$T/workspace.yaml"
  GH_LOG="$T/gh.log"; : > "$GH_LOG"
  gh() {
    printf '%s\n' "$*" >> "$GH_LOG"
    case "$*" in
      *"pr view 12 --repo acme/widget-gh "*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  assert_contains "$(cat "$GH_LOG")" "--repo acme/widget-gh"
  assert_eq "$(git -C "$(reviewers_find "$T" widget 12 | jq -r .checkout)" rev-parse HEAD)" "$HEAD_SHA"
  reviewer_checkout_release widget 12
  rm -rf "$T"
}

test_github_slug_from_url_handles_ssh_and_https() {
  assert_eq "$(github_slug_from_url git@github.com:o/r.git)" "o/r"
  assert_eq "$(github_slug_from_url https://github.com/o/r.git)" "o/r"
  assert_eq "$(github_slug_from_url https://github.com/o/r)" "o/r"
  assert_eq "$(github_slug_from_url ssh://git@github.com/o/r.git)" "o/r"
  assert_fails github_slug_from_url https://gitlab.com/o/r.git
  assert_fails github_slug_from_url /tmp/local/origin
}

# The host must BE github.com, not contain it.
test_github_slug_from_url_refuses_lookalike_hosts() {
  assert_fails github_slug_from_url git@evilgithub.com:acme/repo.git
  assert_fails github_slug_from_url https://evilgithub.com/acme/repo.git
  assert_fails github_slug_from_url https://evil.github.com/o/r
  assert_fails github_slug_from_url git@evil.github.com:o/r.git
  assert_fails github_slug_from_url https://gitlab.com/github.com/o/r
  assert_fails github_slug_from_url https://gitlab.com/x/github.com:o/r
  assert_fails github_slug_from_url https://github.com.evil.com/o/r
  assert_fails github_slug_from_url https://github.com/o/r/extra
}

# No declared url: the checkout's origin remote is the identity; an origin
# that names no forge fails closed with the existing error.
test_reviewer_slug_falls_back_to_origin_and_fails_closed() {
  _ws_pr_fixture
  sed -i '/url: git@github.com/d' "$T/workspace.yaml"
  git -C "$T/repos/widget" remote set-url origin https://github.com/acme/from-origin.git
  assert_eq "$(ws_repo_github_slug "$T" widget "$T/repos/widget")" "acme/from-origin"
  git -C "$T/repos/widget" remote set-url origin "$ORIGIN"
  assert_fails ws_repo_github_slug "$T" widget "$T/repos/widget"
  local out; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" && { echo "launched without a slug"; return 1; }
  assert_contains "$out" "cannot read widget#12 from its forge"
  rm -rf "$T"
}

test_every_role_launch_carries_the_token_substitution_not_the_token() {
  _reviewer_gateway_fixture
  printf 'review:\n  runtime: pi\n  model: sonnet\n' >> "$T/workspace.yaml"
  _gh_acct_setup acct-b
  local out role
  for role in "orchestrator --repo widget" "solo --product widget" "reviewer --repo widget --pr 12"; do
    # shellcheck disable=SC2086
    out="$(cd "$T" && cmd_run $role --dry-run 2>&1)"
    assert_contains "$out" 'gh auth token --user acct-b'
    case "$out" in *tok-b*) echo "token value leaked into $role dry run"; _ws_gateway_clean; return 1;; esac
  done
  _ws_gateway_clean
}

test_reviewer_pr_lookup_runs_as_the_workspace_account() {
  _ws_gh_acct acct-b
  assert_eq "$(_run_reviewer_pr_facts "$T" widget 12)" "abc123"$'\t'"main"
  assert_contains "$(grep '^pr view 12 --repo someone/widget --json ' "$GH_LOG")" "|GH_TOKEN=tok-b"
  rm -rf "$T"
}

# A Forgejo repo's reviewer reads the same facts from Forgejo's API, as the
# token owner, and never from gh.
test_reviewer_pr_facts_come_from_forgejo() {
  _ws_gh_acct acct-b
  yq -y '(.repos[] | select(.name == "widget")) |= (.url = "git@forgejo-ct.internal:geoff/gizmo.git" | .forge = "forgejo" | .host = "http://forgejo.internal")' \
    "$T/workspace.yaml" > "$T/w" && mv "$T/w" "$T/workspace.yaml"
  source "$CEL_ROOT/tests/lib/forgejo-stub.sh"; _forgejo_stub "$T"
  : > "$GH_LOG"
  assert_eq "$(_run_reviewer_pr_facts "$T" widget 31)" "$FJ_FIXTURE_HEAD"$'\t'"main" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$FJ_LOG")" "GET http://forgejo.internal/api/v1/repos/geoff/gizmo/pulls/31" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -v '^auth token' "$GH_LOG")" "" || { echo "a Forgejo repo reached gh"; rm -rf "$T"; return 1; }
  # no token, no facts - and the launch refuses rather than review a guess
  rm -f "$XDG_CONFIG_HOME/cel/forge/forgejo.internal.token"
  assert_fails _run_reviewer_pr_facts "$T" widget 31 || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The pane evaluates the token itself, so auth can vanish between cel's
# readiness check and the typed line. Then the agent must NOT start, and the
# pane must say how to fix it.
test_typed_launch_fails_closed_in_the_pane_when_the_token_command_fails() {
  _ws_gh_acct acct-b
  local line; line="$(_run_launch_env solo "$T" /r.md)touch $T/agent-ran"
  # auth disappears after the readiness check
  printf '#!/usr/bin/env bash\necho "no oauth token" >&2; exit 1\n' > "$T/bin/gh"
  local err; err="$(bash -c "$line" 2>&1)" || true
  [ ! -e "$T/agent-ran" ] || { echo "agent started without its account's token"; rm -rf "$T"; return 1; }
  assert_contains "$err" "gh auth login"
  # and with auth present the same line starts it, the token in its env
  printf '#!/usr/bin/env bash\necho tok-b\n' > "$T/bin/gh"
  line="$(_run_launch_env solo "$T" /r.md)sh -c 'printf %s \"\$GH_TOKEN\" > $T/agent-ran'"
  bash -c "$line"
  assert_eq "$(cat "$T/agent-ran")" "tok-b"
  rm -rf "$T"
}

# Product agents and core are NOT changed here: they may legitimately need
# deploy credentials, and narrowing them is the owner's decision
# (docs/architecture.md, "Launch environment by role").
test_product_agent_and_core_launch_env_still_inherit_the_callers_environment() {
  _ws
  _probe_runtime "$T/got" CLOUDFLARE_API_TOKEN
  local role line
  for role in solo orchestrator core direct; do
    line="$(_run_launch_env "$role" "$T" /r.md "" pi)"
    case "$line" in *cel-launch-clean*) echo "$role launch is scrubbed"; rm -rf "$T"; return 1;; esac
    CLOUDFLARE_API_TOKEN=fixture-cloudflare bash -c "$line $T/probe"
    assert_eq "$(cat "$T/got")" "CLOUDFLARE_API_TOKEN=fixture-cloudflare;" || { echo "role $role"; rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

test_pane_label_shapes() {
  assert_eq "$(pane_label reviewer widget 71)" "review · widget #71"
  assert_eq "$(pane_label solo widget)" "widget solo"
  assert_eq "$(pane_label solo bundle/ui)" "bundle/ui solo"
}

test_pane_label_cuts_long_names_to_the_cap() {
  local l
  # on a word boundary where there is one...
  l="$(pane_label solo make-the-widget-and-the-gadget-agree)"
  [ "$(_label_len "$l")" -le "$CEL_PANE_LABEL_MAX" ] || { echo "too long: $l"; return 1; }
  assert_eq "$l" "make-the-widget-and-the-gadget-agree…"
  # ...and mid-word when the name alone is past the cap
  l="$(pane_label solo make-the-widget-and-the-gadget-agree-about-everything)"
  [ "$(_label_len "$l")" -le "$CEL_PANE_LABEL_MAX" ] || { echo "too long: $l"; return 1; }
  assert_eq "$l" "make-the-widget-and-the-gadget-agree-ab…"
}

# A live reviewer whose registry row has gone (pruned, or dropped as
# "gone" under a stale pane id) is still THE reviewer for that PR: it is
# found on the roster by the directory it stands in, reused (its checkout
# kept), and its row is written back.
test_reviewer_with_no_row_but_a_live_pane_in_its_checkout_is_reused_and_recorded() {
  _ws_review; _reviewers_fixture
  export CEL_REVIEW_DIR="$T/reviews"
  local co="$T/reviews/widget-pr-12"; mkdir -p "$co"; : > "$co/keep"
  RC_CO="$co"
  herdr() {
    case "$1 $2" in
      "agent list") jq -nc --arg c "$RC_CO" \
        '{result:{agents:[{pane_id:"w1:p7",name:"widget-pr-12-review",cwd:$c,agent_status:"working"}]}}';;
      # the read-only probe of whose workspace the live reviewer serves
      "pane process-info") return 1;;
      *) printf 'herdr %s\n' "$*" >> "$T/herdr.log"; return 1;;
    esac
  }
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)"
  assert_contains "$out" "reusing"
  assert_eq "$(reviewers_find "$T" widget 12 | jq -r .pane)" w1:p7
  assert_eq "$(reviewers_find "$T" widget 12 | jq -r .checkout)" "$co"
  [ -e "$co/keep" ] || { echo "the live checkout was deleted"; return 1; }
  [ ! -s "$T/herdr.log" ] || { echo "a pane was started: $(cat "$T/herdr.log")"; return 1; }
  unset -f herdr; rm -rf "$T"
}

test_a_start_refused_after_the_prefix_is_not_retried_and_is_not_a_launch() {
  _ws_pr_fixture; export PF_START_FAIL=1
  _pf_reviewer
  [ "$rc" -ne 0 ] || { echo "a refused agent start was reported as a launch"; _pf_clean; return 1; }
  assert_contains "$out" "NOT retried"
  assert_contains "$out" "never submitted"
  assert_contains "$out" "agent_pane_busy"
  assert_eq "$(_pf_calls 'pane send-text')" 1
  assert_eq "$(_pf_calls 'agent start')" 1
  assert_eq "$(_pf_calls 'pane send-keys')" 0
  assert_fails reviewers_find "$T" widget 12
  case "$out" in *reviewer-test-api-key*|*OMP_GATEWAY_TOKEN=*) echo "the pending launch line leaked"; _pf_clean; return 1;; esac
  unset PF_START_FAIL; _pf_clean
}

test_cli_orchestrator_launch_waits_for_the_shell_then_starts_once() {
  _pf_cli_fixture; export PF_BUSY_GETS=4
  ( cd "$T" && "$CEL_ROOT/bin/cel" agent start orchestrator --repo widget ) >/dev/null 2>&1 \
    || { echo "launch failed: $(cat "$HERDR_LOG")"; return 1; }
  assert_eq "$(_pf_calls 'pane send-text')" 1
  assert_eq "$(_pf_calls 'agent start')" 1
  assert_contains "$(grep '^pane send-text' "$HERDR_LOG")" "CEL_ROLE=solo"
  local typed_at; typed_at="$(grep -n '^pane send-text' "$HERDR_LOG" | cut -d: -f1)"
  local before; before="$(head -n "$typed_at" "$HERDR_LOG" | grep -c '^pane get w7:p1 *$' || true)"
  [ "$before" -ge 7 ] || { echo "typed after only $before probes"; return 1; }
  unset PF_BUSY_GETS; rm -rf "$T"
}

test_cli_product_agents_never_type_into_a_pane_that_is_not_ready() {
  _pf_cli_fixture; export PF_ALWAYS=busy CEL_PANE_READY_MS=120
  local role
  for role in orchestrator solo; do
    ( cd "$T" && "$CEL_ROOT/bin/cel" agent start $role --repo widget ) >/dev/null 2>&1 \
      && { echo "$role launched into a busy pane"; return 1; }
  done
  assert_eq "$(_pf_calls 'pane send-text')" 0
  assert_eq "$(_pf_calls 'agent start')" 0
  unset PF_ALWAYS; export CEL_PANE_READY_MS=3000; rm -rf "$T"
}

# ------------------------------------------- extra reviewers (--focus, review.extra)
# An extra reviewer is a reviewer of its own: its alias and checkout carry
# the focus, the focus pack rides on the reviewer role, its brief records
# with --focus under its own alias, and its row is keyed by the focus too.
test_reviewer_focus_gets_its_pack_alias_checkout_and_row() {
  _ws_pr_fixture
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --focus security 2>&1)" \
    || { echo "focus reviewer refused: $out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-review-security --kind pi" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^agent start' "$HERDR_LOG")" 1 || { echo "--focus started more than its own reviewer"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "CEL_INBOX_ME=widget-pr-12-review-security" || { rm -rf "$T"; return 1; }
  local body; body="$(cat "$T/.cel/reviews/pr-12/security.role-reviewer.md")" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "## Focus: security" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "# reviewer focus: security" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "Trust boundaries" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "--by widget-pr-12-review-security --focus security" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "$HEAD_SHA" || { rm -rf "$T"; return 1; }
  local row; row="$(reviewers_find "$T" widget 12 security)" || { echo "no row for the focus reviewer"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r .agent <<<"$row")" widget-pr-12-review-security || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r .checkout <<<"$row")" "$T/reviews/widget-pr-12-review-security" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$T/reviews/widget-pr-12-review-security" rev-parse HEAD)" "$HEAD_SHA" || { rm -rf "$T"; return 1; }
  # the plain reviewer's slot is a different key: nothing recorded there
  assert_fails reviewers_find "$T" widget 12 || { rm -rf "$T"; return 1; }
  reviewer_checkout_release widget 12 "" security
  [ ! -e "$T/reviews/widget-pr-12-review-security" ] || { echo "the focus checkout outlived its release"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_reviewer_unknown_focus_is_refused_naming_the_packs() {
  _ws_pr_fixture
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --focus speed 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an unknown focus launched: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no reviewer focus 'speed' - have: db-migration performance security" || { rm -rf "$T"; return 1; }
  ! grep -q "agent start" "$HERDR_LOG" || { echo "a reviewer started for an unknown focus"; rm -rf "$T"; return 1; }
  [ ! -e "$T/reviews" ] || [ -z "$(ls -A "$T/reviews")" ] || { echo "a checkout was made for an unknown focus"; rm -rf "$T"; return 1; }
  # --focus belongs to a reviewer
  out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --focus security --dry-run 2>&1)" \
    && { echo "--focus accepted for an orchestrator"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--focus names an extra PR reviewer's focus"
  rm -rf "$T"
}

# A focus reviewer is a helper like any reviewer: counted, and refused at the
# budget - and a live one counts toward it.
test_reviewer_focus_is_held_against_the_box_agent_budget() {
  _ws_pr_fixture
  export ROSTER; ROSTER="$(_roster_of 7 | jq -c '.result.agents += [{name:"gizmo-pr-3-review-security", pane_id:"w4:p1", cwd:"/elsewhere", agent_status:"idle"}]')"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '%s\n' "$ROSTER" ;;
      *) : ;;
    esac
  }
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --focus security 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "focus reviewer started over the budget: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "box agent budget: 8 helper agents live, the limit is 8"
  rm -rf "$T"
}

# The roster names every reviewer, plain and extra: an extra one's focus comes
# from its checkout, whole even when its 32-character name was cut.
test_reviewers_discover_reads_each_reviewers_pr_and_focus() {
  local roster='{"result":{"agents":[
    {"name":"widget-pr-7-review","pane_id":"w1:p1","cwd":"/r/widget-pr-7","agent_status":"idle"},
    {"name":"widget-pr-7-review-security","pane_id":"w1:p2","cwd":"/r/widget-pr-7-review-security","agent_status":"idle"},
    {"name":"celestial-pr-277-review-db-migra","pane_id":"w1:p3","cwd":"/r/celestial-pr-277-review-db-migration.round.Ab12","agent_status":"done"},
    {"name":"widget-orch","pane_id":"w1:p4","cwd":"/x","agent_status":"idle"}]}}'
  assert_eq "$(reviewers_discover "$roster" | awk -F'\t' '{print $1 "#" $2 "@" $3 "[" $7 "]"}' | paste -sd' ' -)" \
    "widget#7@w1:p1[] widget#7@w1:p2[security] celestial#277@w1:p3[db-migration]"
}

# The roster names QA agents too, by the checkout their cut name came from.
test_reviewers_discover_reads_qa_agents_kind_and_focus() {
  local roster='{"result":{"agents":[
    {"name":"widget-pr-7-qa-browser","pane_id":"w1:p1","cwd":"/r/widget-pr-7-qa-browser","agent_status":"idle"},
    {"name":"celestial-pr-277-qa-mobile-devic","pane_id":"w1:p2","cwd":"/r/celestial-pr-277-qa-mobile-device.round.Ab12","agent_status":"done"},
    {"name":"widget-pr-7-review-security","pane_id":"w1:p3","cwd":"/r/widget-pr-7-review-security","agent_status":"idle"}]}}'
  assert_eq "$(reviewers_discover "$roster" | awk -F'\t' '{print $1 "#" $2 "@" $3 "[" $8 ":" $7 "]"}' | paste -sd' ' -)" \
    "widget#7@w1:p1[qa:browser] celestial#277@w1:p2[qa:mobile-device] widget#7@w1:p3[review:security]"
}

# Product agents are never counted and never blocked: a full helper budget
# says nothing to them.
test_product_agent_is_never_held_against_the_helper_budget() {
  _ws
  cat > "$T/bin/herdr" <<SH
#!/usr/bin/env bash
[ "\$*" = 'agent list' ] || exit 1
printf '%s\n' '$(_roster_of 8 10)'
SH
  local out
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>&1)"
  case "$out" in *"box agent budget"*) echo "a product launch was held against the helper budget: $out"; rm -rf "$T"; return 1 ;; esac
  assert_contains "$out" "agent start widget-orch"
  rm -rf "$T"
}

test_member_launch_never_carries_the_callers_secrets() {
  _team_fixture qa
  # shellcheck disable=SC2086
  _probe_runtime "$T/agent-env" $_PROBED
  _member_probe_herdr
  _caller_secrets
  local rc=0
  OMP_GATEWAY_TOKEN=fixture-inherited _member_run >/dev/null || rc=$?
  _caller_secrets_clean
  assert_eq "$rc" 0 || { rm -rf "$T"; return 1; }
  assert_eq "$(cat "$T/agent-env")" "$(_expect_probe "CLOUDFLARE_API_TOKEN=<unset>" "FOO_TOKEN=<unset>" "AWS_ACCESS_KEY_ID=<unset>" \
    "OMP_GATEWAY_TOKEN=<unset>" "CEL_SESSION_ID=<unset>")" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_member_launch_through_the_gateway_keeps_its_gateway_token_and_drops_the_callers_secrets() {
  _team_fixture qa
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  gw: { runtime: pi, model: codex/gpt-5.5, via: gateway }
role_profiles:
  member: gw
YAML
  _gw_state
  printf 'member-test-api-key\n' > "$GWT/state/api-key"
  # shellcheck disable=SC2086
  _probe_runtime "$T/agent-env" $_PROBED
  _member_probe_herdr
  _caller_secrets
  local rc=0
  _member_run >/dev/null || rc=$?
  _caller_secrets_clean
  assert_eq "$rc" 0 || { _ws_gateway_clean; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start $ALIAS --kind pi --pane w1:p9" || { _ws_gateway_clean; return 1; }
  assert_eq "$(cat "$T/agent-env")" "$(_expect_probe "CLOUDFLARE_API_TOKEN=<unset>" "FOO_TOKEN=<unset>" "AWS_ACCESS_KEY_ID=<unset>" \
    OMP_GATEWAY_TOKEN=member-test-api-key "CEL_SESSION_ID=$ALIAS")" || { _ws_gateway_clean; return 1; }
  case "$(cat "$HERDR_LOG")" in *fixture-*|*member-test-api-key*) echo "a value reached the typed line"; _ws_gateway_clean; return 1;; esac
  _ws_gateway_clean
}

# ONE JOB, ONE PRODUCT'S: a job of shared:reviewer launched for widget (in
# alpha) and one for gadget (in beta) each stand in their own product's
# folder - Rex label <name>-j<seq>, checkout <ws>/.cel/shared/reviewer/
# <product>/<seq>/job/review at the job's head, PI_MEMORY_DIR in the job's
# folder, the PR's review alias as inbox, a brief naming the product, the
# agent's about and the product's memory file - and nothing of the other's
# reaches its launch line, brief or memory. A memory file the product has is
# never written over.
test_shared_job_launch_is_its_products_alone_in_each_workspace() {
  _ws_pr_fixture; _shared_box; _shared_gadget_ws; _shared_rex_capture
  _probe_runtime "$T/agent-env" CEL_ROLE CEL_WORKSPACE CEL_INBOX_ME CEL_REVIEW_CHECKOUT PI_MEMORY_DIR CEL_SHARED_AGENT
  local out W="$T/.cel/shared/reviewer/widget" G="$T2/.cel/shared/reviewer/gadget" planted='- widget-planted-convention: the retry loop backs off twice'
  _shared_launching "$T" widget "widget#12@$HEAD_SHA" 3
  _shared_launching "$T2" gadget "gadget#12@$GADGET_HEAD" 4
  printf '# Memory\n%s\n' "$planted" >"$W/MEMORY.md"
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --shared reviewer --session-backend rex 2>&1)" \
    || { echo "widget's job did not launch: $out"; _shared_clean; return 1; }
  out="$(cd "$T2" && _cmd_run_in_subshell reviewer --repo gadget --pr 12 --shared reviewer --session-backend rex 2>&1)" \
    || { echo "gadget's job did not launch: $out"; _shared_clean; return 1; }
  assert_eq "$(cat "$T/launches")" "$(printf 'reviewer-j3\t%s\twidget-pr-12-review\nreviewer-j4\t%s\tgadget-pr-12-review' "$W/3/job/review" "$G/4/job/review")" \
    || { _shared_clean; return 1; }
  assert_eq "$(cat "$T/launch-env")" "$(printf '%s\n%s' \
    "$(_expect_probe CEL_ROLE=reviewer "CEL_WORKSPACE=$T" CEL_INBOX_ME=widget-pr-12-review "CEL_REVIEW_CHECKOUT=$W/3/job/review" "PI_MEMORY_DIR=$W/3/job/pi-memory" CEL_SHARED_AGENT=reviewer)" \
    "$(_expect_probe CEL_ROLE=reviewer "CEL_WORKSPACE=$T2" CEL_INBOX_ME=gadget-pr-12-review "CEL_REVIEW_CHECKOUT=$G/4/job/review" "PI_MEMORY_DIR=$G/4/job/pi-memory" CEL_SHARED_AGENT=reviewer)")" \
    || { _shared_clean; return 1; }
  # each checkout is its own repo's, detached at its job's head
  assert_eq "$(git -C "$W/3/job/review" rev-parse HEAD)" "$HEAD_SHA" || { _shared_clean; return 1; }
  assert_eq "$(git -C "$G/4/job/review" rev-parse HEAD)" "$GADGET_HEAD" || { _shared_clean; return 1; }
  assert_fails git -C "$W/3/job/review" symbolic-ref -q HEAD || { _shared_clean; return 1; }
  # the brief: the product, the agent's about, the memory file, the alias it signs with
  local wb="$W/3/job/role-reviewer.md" gb="$G/4/job/role-reviewer.md"
  assert_contains "$(cat "$wb")" "one job of the shared agent \`shared:reviewer\`, for the product" || { _shared_clean; return 1; }
  assert_contains "$(cat "$wb")" "What shared:reviewer does: Reviews a run's PR at its exact head, for any product." || { _shared_clean; return 1; }
  assert_contains "$(cat "$wb")" "\`$W/MEMORY.md\` is the one memory shared:reviewer keeps for widget" || { _shared_clean; return 1; }
  assert_contains "$(cat "$wb")" "--by widget-pr-12-review" || { _shared_clean; return 1; }
  assert_contains "$(cat "$gb")" "\`$G/MEMORY.md\` is the one memory shared:reviewer keeps for gadget" || { _shared_clean; return 1; }
  # widget's memory stands as it was; gadget's is made with the three sections
  assert_eq "$(cat "$W/MEMORY.md")" "$(printf '# Memory\n%s' "$planted")" || { _shared_clean; return 1; }
  assert_eq "$(grep '^## ' "$G/MEMORY.md")" "$(printf '## Conventions\n## Recurring findings\n## Known flakes')" || { _shared_clean; return 1; }
  # nothing of the other product reaches a job's launch line, brief or memory
  local f
  for f in "$T/line-reviewer-j3" "$wb"; do
    ! grep -qF -e gadget -e "$T2/" -e "$GADGET_HEAD" "$f" || { echo "gadget reached widget's job: $f"; _shared_clean; return 1; }
  done
  for f in "$T/line-reviewer-j4" "$gb" "$G/MEMORY.md"; do
    ! grep -qF -e widget -e "$T/" -e "$HEAD_SHA" -e widget-planted-convention "$f" || { echo "widget reached gadget's job: $f"; _shared_clean; return 1; }
  done
  # a job opens no pane and writes no reviewer row: it is its agent's, not the PR's
  assert_eq "$(reviewers_rows | jq length)" 0 || { _shared_clean; return 1; }
  _shared_clean
}

# A QA agent's job signs and reads mail as the PR's QA alias, with the QA
# role and its focus pack; its declared kind and focus must be the ones asked.
test_shared_qa_job_launches_as_the_prs_qa_agent_of_its_declared_focus() {
  _ws_pr_fixture; _shared_box; _shared_rex_capture
  _probe_runtime "$T/agent-env" CEL_INBOX_ME PI_MEMORY_DIR CEL_SHARED_AGENT
  local out rc a Q="$T/.cel/shared/qa/widget"
  _shared_launching "$T" widget "widget#12@$HEAD_SHA" 1 qa
  for a in '--shared qa' '--shared qa --qa exploratory' '--shared reviewer --qa browser'; do
    rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 $a --session-backend rex 2>&1)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "launched with $a: $out"; _shared_clean; return 1; }
  done
  assert_contains "$out" "shared:reviewer is a reviewer: its job takes no --qa" || { _shared_clean; return 1; }
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --shared qa --qa browser --session-backend rex 2>&1)" \
    || { echo "the QA job did not launch: $out"; _shared_clean; return 1; }
  assert_eq "$(cat "$T/launches")" "$(printf 'qa-j1\t%s\twidget-pr-12-qa-browser' "$Q/1/job/review")" || { _shared_clean; return 1; }
  assert_eq "$(cat "$T/launch-env")" "$(_expect_probe CEL_INBOX_ME=widget-pr-12-qa-browser "PI_MEMORY_DIR=$Q/1/job/pi-memory" CEL_SHARED_AGENT=qa)" || { _shared_clean; return 1; }
  assert_contains "$(cat "$Q/1/job/role-reviewer.md")" "## QA: browser" || { _shared_clean; return 1; }
  assert_contains "$(cat "$Q/1/job/role-reviewer.md")" "--by widget-pr-12-qa-browser --qa browser" || { _shared_clean; return 1; }
  _shared_clean
}

# Each refusal says why and makes nothing: no launching job, another PR's,
# the PR's own reviewer live, the box budget full, a name the box does not
# declare, one the owner stopped, a model the job would not take from its
# workspace, and --job beside --shared.
test_shared_job_launch_refusals_say_why_and_make_nothing() {
  _ws_review; _reviewers_fixture; _shared_box
  local out rc sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  _refused() { # <expected words> <args...>
    local want="$1"; shift
    rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 "$@" --dry-run 2>&1)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "started ($*): $out"; return 1; }
    assert_contains "$out" "$want" || return 1
  }
  _refused "and it is launching none" --shared reviewer || { rm -rf "$T"; return 1; }
  _shared_launching "$T" widget "widget#7@$sha" 2
  _refused "widget's record of shared:reviewer is launching widget#7@$sha, not widget#12" --shared reviewer || { rm -rf "$T"; return 1; }
  _shared_launching "$T" widget "widget#12@$sha" 3
  _refused "is not a shared agent of this box (declared in $XDG_DATA_HOME/cel/shared/agents.yaml: reviewer, qa)" --shared tester || { rm -rf "$T"; return 1; }
  _refused "runs on this workspace's own reviewer model" --shared reviewer --model claude-opus-5-5 || { rm -rf "$T"; return 1; }
  _refused "--job and --shared" --shared reviewer --job review || { rm -rf "$T"; return 1; }
  CEL_BUDGET_MAX_LIVE_AGENTS=0 _refused "box agent budget: 0 helper agents live, the limit is 0" --shared reviewer || { rm -rf "$T"; return 1; }
  mkdir -p "$XDG_DATA_HOME/cel/shared/reviewer"
  jq -cn '{event:"stopped", by:"owner", at:"2026-12-10T09:00:00Z"}' >"$XDG_DATA_HOME/cel/shared/reviewer/events.jsonl"
  _refused "shared:reviewer was stopped by the owner at 2026-12-10T09:00:00Z" --shared reviewer || { rm -rf "$T"; return 1; }
  rm -f "$XDG_DATA_HOME/cel/shared/reviewer/events.jsonl"
  _run_stub_roster "$T/repos/widget" widget-pr-12-review
  _refused "widget#12's own reviewer widget-pr-12-review is live and reads its mail" --shared reviewer || { rm -rf "$T"; return 1; }
  rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --shared reviewer 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "launched beside the PR's own reviewer: $out"; rm -rf "$T"; return 1; }
  [ ! -e "$T/.cel/shared/reviewer/widget/3" ] || { echo "a refused job made its folder"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_a_refused_claude_launch_stops_writes_and_starts_nothing() {
  _claude_gw_ws; _pools_apply; _box_login_herdr
  local out rc=0
  out="$(cd "$T" && cmd_run orchestrator --repo widget --profile gcln 2>&1)" || rc=$?
  unset -f herdr
  [ "$rc" != 0 ] || { echo "a launch went ahead on the box's own login: $out"; _pools_clean; return 1; }
  assert_contains "$out" "profile gcln has no via: gateway" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  [ ! -s "$T/herdr.log" ] || { echo "a pane call was made for a refused launch: $(cat "$T/herdr.log")"; _pools_clean; return 1; }
  [ ! -e "$T/.cel" ] || { echo "a refused launch wrote $T/.cel"; _pools_clean; return 1; }
  _pools_clean
}

test_mapped_workspaces_bill_their_mapped_pool_and_core_the_box_default() {
  _pools_ws; _pools_config work; _pools_apply
  printf '  workspace_pools:\n    alpha: work\n    beta: personal\n' >>"$CEL_CONFIG_FILE"
  local beta gamma out
  beta="$(_pools_other_ws beta)"; gamma="$(_pools_other_ws gamma)"
  out="$(_pools_launch gomp)"; assert_contains "$out" "--model celgw/work/claude-opus-5-5" || { _pools_clean; return 1; }
  out="$(_pools_launch gpi)"; assert_contains "$out" "--model ompgw-claude/work/claude-opus-5-5" || { _pools_clean; return 1; }
  out="$(_pools_launch reviewer)"; assert_contains "$out" "--model ompgw-claude/work/claude-sonnet-5-5" || { _pools_clean; return 1; }
  out="$(_pools_launch core)"; assert_contains "$out" "--model celgw/work/claude-opus-5-6" || { _pools_clean; return 1; }
  out="$(_pools_launch_in "$beta" gomp)"; assert_contains "$out" "--model celgw/personal/claude-opus-5-5" || { _pools_clean; return 1; }
  out="$(_pools_launch_in "$beta" reviewer)"; assert_contains "$out" "--model ompgw-claude/personal/claude-sonnet-5-5" || { _pools_clean; return 1; }
  out="$(_pools_launch_in "$gamma" gomp)"; assert_contains "$out" "--model celgw/work/claude-opus-5-5" || { _pools_clean; return 1; }
  rm -rf "$(dirname "$beta")" "$(dirname "$gamma")"
  _pools_clean
}

# A profile whose pool: is another pool than its workspace's mapped pool is
# vetoed by name before a pane spawns, and no pane is named in the output.
test_a_profile_pool_that_contradicts_the_workspace_map_is_refused_by_name() {
  _pools_ws
  cat >>"$T/workspace.yaml" <<'YAML'
profiles:
  gother: { runtime: omp, model: anthropic/claude-opus-5-5, via: gateway, pool: personal }
YAML
  _pools_config work; _pools_apply
  printf '  workspace_pools:\n    alpha: work\n' >>"$CEL_CONFIG_FILE"
  local out rc=0
  out="$(_pools_launch gother)" || rc=$?
  [ "$rc" != 0 ] || { echo "a profile naming the other pool was admitted: $out"; _pools_clean; return 1; }
  assert_contains "$out" "alpha's agents bill pool work (gateway.workspace_pools); this launch names personal (profile gother pool:)" || { _pools_clean; return 1; }
  _pools_clean
}

# The same contradiction spelled in a --model: a celgw/<pool>/ id, and a
# reviewer's pool-spelled --model. The mapped pool's own spelling is fine.
test_a_model_spelling_another_pool_is_refused_in_a_mapped_workspace() {
  _pools_ws; _pools_config work; _pools_apply
  printf '  workspace_pools:\n    alpha: work\n' >>"$CEL_CONFIG_FILE"
  local out rc=0
  out="$(_pools_launch gomp --model celgw/personal/claude-opus-5-5)" || rc=$?
  [ "$rc" != 0 ] || { echo "a launch naming personal was admitted in work's workspace: $out"; _pools_clean; return 1; }
  assert_contains "$out" "alpha's agents bill pool work (gateway.workspace_pools); this launch names personal" || { _pools_clean; return 1; }
  rc=0
  out="$(_pools_launch reviewer --model personal/claude-sonnet-5-5)" || rc=$?
  [ "$rc" != 0 ] || { echo "a reviewer naming personal was admitted: $out"; _pools_clean; return 1; }
  assert_contains "$out" "this launch names personal" || { _pools_clean; return 1; }
  out="$(_pools_launch gomp --model celgw/work/claude-opus-5-5)"; assert_contains "$out" "--model celgw/work/claude-opus-5-5" || { _pools_clean; return 1; }
  _pools_clean
}

# A solo lane is a launch like any other: on a product of a workspace the map
# moves to another pool, its lane bills that pool.
test_a_mapped_solo_lane_bills_its_workspaces_pool() {
  _ws_solo bundle
  cat >>"$T/workspace.yaml" <<'YAML'
profiles:
  gomp: { runtime: omp, model: anthropic/claude-opus-5-5, thinking: low, via: gateway }
role_profiles:
  solo: gomp
YAML
  _pools_gateway; _pools_config work; _pools_apply
  printf '  workspace_pools:\n    bundled: personal\n' >>"$CEL_CONFIG_FILE"
  local out; out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run 2>&1)" || { echo "the lane was refused: $out"; _pools_clean; return 1; }
  assert_contains "$out" "--model celgw/personal/claude-opus-5-5" || { _pools_clean; return 1; }
  _pools_clean
}

# --- the door's launch words (b89 a5b) -------------------------------------
# Before pools apply, the claude words are the gateway's and its key file's,
# exactly as they were: no door in the launch line.
test_before_pools_apply_the_claude_words_name_the_gateway_and_its_key_file() {
  _claude_gw_ws
  _run_gateway_env claude gcl 1
  assert_eq "$_GATEWAY_CLAUDE_BASE" "http://127.0.0.1:8317" || { _pools_clean; return 1; }
  assert_eq "$_GATEWAY_CLAUDE_TOKEN_FILE" "$(_gateway_key_file)" || { _pools_clean; return 1; }
  assert_eq "${GATEWAY_ENV[*]}" "CEL_SESSION_ID=gcl" || { _pools_clean; return 1; }
  _pools_clean
}

# Applied, the words name the door and the launch's workspace door token FILE:
# the pane reads the token when it starts, and the value is in no launch word.
test_applied_claude_words_name_the_door_and_the_workspace_token_file_never_its_value() {
  _claude_gw_ws; _pools_apply
  gateway_door_token_ensure alpha || { _pools_clean; return 1; }
  local tok; tok="$(cat "$(gateway_door_token_file alpha)")"
  PROFILE_POOL_WS=alpha _run_gateway_env claude gcl 1 || { _pools_clean; return 1; }
  assert_eq "$_GATEWAY_CLAUDE_BASE" "http://127.0.0.1:8319" || { _pools_clean; return 1; }
  assert_eq "$_GATEWAY_CLAUDE_TOKEN_FILE" "$(gateway_door_token_file alpha)" || { _pools_clean; return 1; }
  assert_eq "${GATEWAY_ENV[*]}" "CEL_SESSION_ID=gcl" || { _pools_clean; return 1; }
  ! grep -qF "$tok" <<<"${GATEWAY_ENV[*]} $_GATEWAY_CLAUDE_BASE $_GATEWAY_CLAUDE_TOKEN_FILE" || { echo "the door token is in the launch words"; _pools_clean; return 1; }
  _pools_clean
}

# What a claude gateway launch hands over is the whole route, before and after the apply: the address, a helper that prints the
# token and nothing else, and every other sign-in or provider emptied, so that no settings file adds one.
test_a_claude_gateway_launch_leaves_no_part_of_its_route_to_a_settings_file() {
  _claude_gw_ws
  local fail=0 applied file s tok
  for applied in 0 1; do
    if [ "$applied" = 1 ]; then
      _pools_apply; gateway_door_token_ensure alpha || fail=1
      file="$(gateway_door_token_file alpha)"
    else file="$(_gateway_key_file)"; fi
    tok="$(cat "$file")"
    s="$(PROFILE_POOL_WS=alpha; GATEWAY_ENV=(); AGENT_ARGS=(--settings '{"hooks":{"Stop":[]}}')
      _run_gateway_env claude gcl 1 && _run_claude_settings claude-opus-5-5 1 && printf '%s' "${AGENT_ARGS[1]}")" || fail=1
    assert_eq "$(jq -r .env.ANTHROPIC_BASE_URL <<<"$s")" "$(gateway_client_url)" || fail=1
    assert_eq "$(jq -c '[.env | .ANTHROPIC_AUTH_TOKEN, .ANTHROPIC_API_KEY, .CLAUDE_CODE_OAUTH_TOKEN, .CLAUDE_CODE_USE_BEDROCK, .CLAUDE_CODE_USE_VERTEX, .CLAUDE_CODE_USE_FOUNDRY,
      .CLAUDE_CODE_USE_MANTLE, .CLAUDE_CODE_USE_ANTHROPIC_AWS, .CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD] | unique' <<<"$s")" '[""]' || fail=1
    assert_eq "$(sh -c "$(jq -r .apiKeyHelper <<<"$s")"; printf .)" "$tok." || { echo "the helper prints something else than the token"; fail=1; }
    ! grep -qF -- "$tok" <<<"$s" || { echo "the token is in the settings"; fail=1; }
    assert_eq "$(jq -c .hooks <<<"$s")" '{"Stop":[]}' || fail=1
  done
  _pools_clean
  return "$fail"
}

# Claude Code reads a resumed session's address and token from the settings of now, so a resume must hand them over again: the
# settings of a first launch, byte for byte. (_run_resume_resolve stands in for a saved session here.)
test_a_resumed_claude_gateway_launch_passes_the_settings_of_a_first_launch() {
  _claude_gw_ws; _pools_apply
  local first again id=0a1b2c3d-0000-4000-8000-000000000001
  _claude_settings_of() { grep -o -- '--settings .*apiKeyHelper.*' <<<"$1" | sed "s/ --resume.*//; s/ --model .*//"; }
  first="$(_claude_launch gcl)" || { echo "the first launch: $first"; _pools_clean; return 1; }
  [ -n "$(_claude_settings_of "$first")" ] || { echo "no route in the first launch's settings: $first"; _pools_clean; return 1; }
  _run_resume_resolve() { RESUME_SESSION="$id"; RESTART_PANE=""; AGENT_ARGS+=(--resume "$id"); }
  again="$(_claude_launch gcl)" || { echo "the resumed launch: $again"; _pools_clean; return 1; }
  assert_contains "$again" "--resume $id" || { _pools_clean; return 1; }
  assert_eq "$(_claude_settings_of "$again")" "$(_claude_settings_of "$first")" || { _pools_clean; return 1; }
  _pools_clean
}

# A token file that is there and empty would start an agent that is not logged in: refused, as a missing one is.
test_a_claude_gateway_launch_with_an_empty_token_file_is_refused() {
  _claude_gw_ws; _pools_apply
  gateway_door_token_ensure alpha || { _pools_clean; return 1; }
  : >"$(gateway_door_token_file alpha)"
  local out rc=0
  out="$(PROFILE_POOL_WS=alpha _run_gateway_env claude gcl 1 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an empty token file was taken"; _pools_clean; return 1; }
  assert_contains "$out" "token file is missing, empty, or unreadable" || { _pools_clean; return 1; }
  _pools_clean
}

# The dry-run launch line carries the door's URL and the token's file, and the
# token's value is in no line the launch prints.
test_applied_dry_launch_line_never_carries_the_door_token() {
  _claude_gw_ws; _pools_apply
  gateway_door_token_ensure alpha || { _pools_clean; return 1; }
  local tok out; tok="$(cat "$(gateway_door_token_file alpha)")"
  out="$(_claude_launch gcl)"
  assert_contains "$out" "\"ANTHROPIC_BASE_URL\":\"http://127.0.0.1:8319\"" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -qF "$tok" <<<"$out" || { echo "the door token is in the launch line: $out"; _pools_clean; return 1; }
  _pools_clean
}

# Fail closed: applied, a launch whose door does not answer is refused before a
# pane spawns - it never falls back to the raw key on the gateway.
test_applied_launch_is_refused_before_a_pane_when_the_door_is_down() {
  _claude_gw_ws; _pools_apply
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  door) exit 1 ;;
  models) printf '%s\n' '{"data":[{"id":"work/claude-opus-5-5"},{"id":"work/claude-haiku-5-5"},{"id":"work/claude-sonnet-5-5"},{"id":"work/claude-fable-5"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  local out rc=0
  : > "$T/herdr.log"
  herdr() {
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      *) printf 'herdr %s\n' "$*" >> "$T/herdr.log"; return 1 ;;
    esac
  }
  out="$(cd "$T" && cmd_run orchestrator --repo widget --profile gcl 2>&1)" || rc=$?
  unset -f herdr
  [ "$rc" != 0 ] || { echo "a launch went ahead with the door down: $out"; _pools_clean; return 1; }
  assert_contains "$out" "the gateway door is not answering on http://127.0.0.1:8319" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  [ ! -s "$T/herdr.log" ] || { echo "a pane call was made for a refused launch: $(cat "$T/herdr.log")"; _pools_clean; return 1; }
  _pools_clean
}

# A QA RUN'S AGENT AND A SHARED AGENT'S JOB OPEN IN THE PRODUCT SESSION OF THEIR
# REPO (design answer 5), as a reviewer does: the repo reviewer's job, a shared
# reviewer's job, a shared QA job and a plain QA run each reach the Rex launch
# naming the product their repo belongs to.
test_qa_runs_and_shared_and_repo_jobs_name_their_repos_product_for_rex() {
  _ws_pr_fixture; _shared_box; _repo_reviewer_pipeline "$T"
  _rex_preflight() { :; }
  _rex_launch() { printf '%s\t%s\n' "$1" "${_REX_PRODUCT:-}" >>"$T/products"; _REX_PANE=rex/s1/b1; }
  _shared_launching "$T" widget "widget#12@$HEAD_SHA" 1 qa
  local out
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --shared qa --qa browser --session-backend rex 2>&1)" \
    || { echo "the QA job did not launch: $out"; _shared_clean; return 1; }
  _shared_launching "$T" widget "widget#12@$HEAD_SHA" 2
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --shared reviewer --session-backend rex 2>&1)" \
    || { echo "the shared reviewer job did not launch: $out"; _shared_clean; return 1; }
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --qa browser --session-backend rex 2>&1)" \
    || { echo "the QA run did not launch: $out"; _shared_clean; return 1; }
  _repo_reviewer_launching "$T" "widget#12@$HEAD_SHA"
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --job review --session-backend rex 2>&1)" \
    || { echo "the repo reviewer job did not launch: $out"; _shared_clean; return 1; }
  assert_eq "$(cat "$T/products")" "$(printf 'qa-j1\twidget\nreviewer-j2\twidget\nwidget-pr-12-qa-browser\twidget\nwidget-job-review\twidget')" \
    || { _shared_clean; return 1; }
  _shared_clean
}

# A PR reviewer is one of its product's agents: a reviewer of a product's repo
# launches with that product's skills view (its own skills, which the workspace's
# do not carry), and a reviewer of a repo outside any product gets no such view.
test_a_reviewer_launches_with_its_products_skills_view_not_another_products() {
  _reviewer_gateway_fixture
  cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/repos/gadget" "$T/repos/lone"
  printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  mkdir -p "$T/.cel/products/bundle/skills/bundle-only" "$T/skills/ws-shared"
  printf -- '---\nname: bundle-only\ndescription: Bundle skill.\n---\nbody\n' > "$T/.cel/products/bundle/skills/bundle-only/SKILL.md"
  printf -- '---\nname: ws-shared\ndescription: Workspace skill.\n---\nbody\n' > "$T/skills/ws-shared/SKILL.md"
  ws_link_vendored_skills "$T" >/dev/null 2>&1
  local view out_w out_l
  view="$(ws_product_view_dir "$T" bundle)/skills"
  out_w="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)" \
    || { printf '%s\n' "$out_w" >&2; _ws_gateway_clean; return 1; }
  assert_contains "$out_w" "$view" || { _ws_gateway_clean; return 1; }
  out_l="$(cd "$T" && cmd_run reviewer --repo lone --pr 12 --dry-run 2>&1)" \
    || { printf '%s\n' "$out_l" >&2; _ws_gateway_clean; return 1; }
  if [[ "$out_l" == *"$view"* ]]; then
    echo "a reviewer of lone's repo got bundle's skills view"; _ws_gateway_clean; return 1
  fi
  _ws_gateway_clean
}

# The Skills screen's Loaded by (cel skills list --json) against the launch dry runs,
# for every kind of launch and every skill: a view carries a skill exactly when Loaded
# by claims the launch. A product's skill is loaded by its product's agents (every kind
# of launch of that product, and no other's); a workspace's skill by the workspace's
# agents (a product's agents carry the workspace's skills too).
test_skills_loaded_by_matches_the_launch_dry_runs() {
  _skv_member; _skv_solo; _skv_lead; _skv_records
  export CEL_REGISTRY="$T/registry.yaml" CEL_MANIFEST="$CEL_ROOT/agents.yaml" CEL_MANIFEST_CACHE="$T/cache"
  printf 'workspaces:\n  bundled: {path: "%s"}\n' "$T" > "$CEL_REGISTRY"
  local rows k out prod view s carried loaded claimed fails=""
  rows="$( cd "$T" && "$CEL_ROOT/bin/cel" skills list --json 2>&1 )" || { echo "$rows"; _ws_gateway_clean; return 1; }
  assert_eq "$(jq -c '.[] | select(.name == "bundle-only") | .loaded_by' <<<"$rows")" '["bundle'"'"'s agents"]' || { _ws_gateway_clean; return 1; }
  assert_eq "$(jq -c '.[] | select(.name == "lone-only") | .loaded_by' <<<"$rows")" '["lone'"'"'s agents"]' || { _ws_gateway_clean; return 1; }
  assert_eq "$(jq -c '.[] | select(.name == "ws-shared") | .loaded_by' <<<"$rows")" '["agents in bundled"]' || { _ws_gateway_clean; return 1; }
  for k in direct-repo direct-gadget direct-lone orchestrator lead lane reviewer reviewer-qa reviewer-focus reviewer-job reviewer-shared reviewer-shared-qa member; do
    prod=bundle; [ "$k" != direct-lone ] || prod=lone
    out="$(_skv_run "$k")" || { echo "$k: $out"; _ws_gateway_clean; return 1; }
    view=""
    case "$out" in
      *"$T/.cel/products/$prod/launch-skills"*) view="$T/.cel/products/$prod/launch-skills" ;;
      *"$T/.cel/skills"*) view="$T/.cel/skills" ;;
    esac
    for s in bundle-only lone-only ws-shared; do
      carried=no; [ -z "$view" ] || [ ! -f "$view/skills/$s/SKILL.md" ] || carried=yes
      loaded="$(jq -r --arg s "$s" '.[] | select(.name == $s) | .loaded_by | join(", ")' <<<"$rows")"
      claimed=no
      case ", $loaded, " in *", ${prod}'s agents, "*|*", agents in bundled, "*) claimed=yes ;; esac
      [ "$carried" = "$claimed" ] || fails+="$k: $s is carried=$carried, Loaded by says [$loaded]"$'\n'
    done
  done
  if [ -n "$fails" ]; then printf '%s' "$fails"; _ws_gateway_clean; return 1; fi
  _ws_gateway_clean
}

test_omp_launch_writes_the_workspaces_task_class_models_into_its_pool() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr; _classes_config
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_clean; return 1; }
  local ov; ov="$(_subagent_overlays)"
  [ -n "$ov" ] || { echo "no overlay"; _subagent_clean; return 1; }
  # scout -> smol (its Codex box value replaced), routine -> task (alpha's override), plan stays a class model;
  # the roles no class names keep the box's own
  assert_eq "$(yq -c '.modelRoles' "$ov" | jq -cS .)" \
    '{"default":"celgw/work/claude-opus-5-5","plan":"celgw/work/claude-fable-5:auto","smol":"celgw/work/claude-haiku-5-5","task":"celgw/work/claude-sonnet-5-5","tiny":"celgw/work/claude-haiku-5-5:auto"}' \
    || { _subagent_clean; return 1; }
  _subagent_clean
}

test_a_personal_workspaces_class_models_are_served_by_the_personal_pool() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr; _classes_config
  sed -i '/alpha.routine/d' "$CEL_CONFIG_FILE"   # the personal pool serves no sonnet in this fixture
  sed -i 's/^  default_overflow: personal$/  default_overflow: personal\n  workspace_pools:\n    alpha: personal/' "$CEL_CONFIG_FILE"
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_clean; return 1; }
  local ov; ov="$(_subagent_overlays)"
  assert_eq "$(yq -r '.modelRoles.smol' "$ov")" celgw/personal/claude-haiku-5-5 || { cat "$T/launch.out" "$ov" "$CEL_CONFIG_FILE"; _subagent_clean; return 1; }
  ! grep -q 'celgw/work/' "$ov" || { echo "the work pool leaked into a personal agent's subagents"; _subagent_clean; return 1; }
  _subagent_clean
}

test_before_apply_an_omp_launch_with_classes_names_them_on_omps_own_route() {
  _pools_ws; _pools_config; _subagent_box; _subagent_herdr; _classes_config
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_clean; return 1; }
  local ov; ov="$(_subagent_overlays)"
  [ -n "$ov" ] || { echo "no overlay before apply"; _subagent_clean; return 1; }
  assert_eq "$(yq -c '.modelRoles' "$ov" | jq -cS .)" \
    '{"plan":"celgw/omp/claude-fable-5:auto","smol":"celgw/omp/claude-haiku-5-5","task":"celgw/omp/claude-sonnet-5-5"}' || { _subagent_clean; return 1; }
  _subagent_clean
}

# With no classes Claude Code's subagents run on the agent's own model: the launch names none, and empties the setting, so that a
# model in the owner's own settings file does not stand there (b320).
test_without_classes_a_claude_launch_names_no_subagent_model_and_empties_the_setting() {
  _claude_gw_ws; _pools_apply
  local out; out="$(_claude_launch gcl)"
  assert_eq "$(grep -oE 'CLAUDE_CODE_SUBAGENT_MODEL[\\": ]*[a-z/0-9.-]*' <<<"$out" | tr -d '\\": ' | sort -u)" CLAUDE_CODE_SUBAGENT_MODEL || { _pools_clean; return 1; }
  _pools_clean
}

# omp too: with no `subagents:` section an applied omp launch names exactly the box's own roles in its
# pool (no class role added, none replaced), and before apply it writes no overlay at all.
test_without_classes_the_omp_overlay_is_the_box_roles_alone_and_nothing_is_written_before_apply() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_clean; return 1; }
  local ov; ov="$(_subagent_overlays)"
  assert_eq "$(yq -c '.modelRoles' "$ov" | jq -cS .)" \
    '{"default":"celgw/work/claude-opus-5-5","plan":"celgw/work/claude-fable-5:auto","task":"celgw/work/claude-haiku-5-5:auto","tiny":"celgw/work/claude-haiku-5-5:auto"}' \
    || { _subagent_clean; return 1; }
  rm -f "$ov"; rm -f "$GWT/state/pools-applied.json"
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_clean; return 1; }
  [ -z "$(_subagent_overlays)" ] || { echo "an overlay was written before apply with no classes"; _subagent_clean; return 1; }
  _subagent_clean
}

test_a_pi_launch_names_no_class_model_its_subagents_follow_the_parent() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr; _classes_config
  _subagent_launch gpi || { cat "$T/launch.out"; _subagent_clean; return 1; }
  [ -z "$(_subagent_overlays)" ] || { echo "a pi launch got an omp overlay"; _subagent_clean; return 1; }
  grep -qF -- '--model ompgw-claude/work/claude-opus-5-5' "$T/herdr.log" || { echo "pi's model changed"; _subagent_clean; return 1; }
  ! grep -q 'claude-haiku\|claude-fable' "$T/herdr.log" || { echo "a class model reached a pi launch"; _subagent_clean; return 1; }
  _subagent_clean
}

test_a_subagent_omp_launch_reads_the_config_section_once() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _subagent_herdr; _classes_config
  _subagent_yq_shim
  _subagent_launch gomp || { cat "$T/launch.out"; _subagent_yq_off; _subagent_clean; return 1; }
  _subagent_yq_off
  assert_eq "$(_subagent_section_reads)" 1 || { echo "the launch read the subagents section $(_subagent_section_reads) times, want 1"; _subagent_clean; return 1; }
  _subagent_clean
}

# A dotted key is one literal key: plane.scout is not planeXscout, for a set or an unset.
test_subagent_config_keys_match_a_dotted_key_literally() {
  local d; d="$(mktemp -d)"
  printf 'subagents:\n  planeXscout: claude-a\n  plane.scout: claude-b\n' >"$d/config.yaml"
  CEL_CONFIG_FILE="$d/config.yaml" cel_config_set subagents plane.scout claude-c || { rm -rf "$d"; return 1; }
  assert_eq "$(yq -c '.subagents' "$d/config.yaml")" '{"planeXscout":"claude-a","plane.scout":"claude-c"}' || { rm -rf "$d"; return 1; }
  CEL_CONFIG_FILE="$d/config.yaml" cel_config_unset subagents plane.scout || { rm -rf "$d"; return 1; }
  assert_eq "$(yq -c '.subagents' "$d/config.yaml")" '{"planeXscout":"claude-a"}' || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}

# A quoted key is the same key: a set replaces its line, and no second line is written beside it.
test_subagent_config_set_replaces_a_quoted_key_in_place() {
  local d; d="$(mktemp -d)"
  printf 'subagents:\n  "plane.scout": claude-q\n  other: claude-o\n' >"$d/config.yaml"
  CEL_CONFIG_FILE="$d/config.yaml" cel_config_set subagents plane.scout claude-new || { rm -rf "$d"; return 1; }
  assert_eq "$(grep -c 'plane.scout' "$d/config.yaml")" 1 || { cat "$d/config.yaml"; rm -rf "$d"; return 1; }
  assert_eq "$(yq -c '.subagents' "$d/config.yaml")" '{"plane.scout":"claude-new","other":"claude-o"}' || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}

test_cel_help_names_the_subagents_unset_verb() {
  assert_contains "$("$CEL_ROOT/bin/cel" help 2>&1)" "cel subagents unset <class>"
}

test_a_sandboxed_omp_launch_before_pools_apply_says_the_subagent_models_are_not_carried() {
  _pools_ws; _pools_config; _subagent_box; _subagent_herdr; _classes_config
  local err; err="$(AGENT_ARGS=(); _run_subagent_overlay_args omp gomp alpha claude-opus-5-5 work "" "" 0 1 2>&1)" || true
  assert_eq "$(grep -c 'not carried into a sandbox' <<<"$err")" 1 || { printf '%s\n' "$err"; _subagent_clean; return 1; }
  local c; for c in scout routine plan; do assert_contains "$err" "$c" || { printf '%s\n' "$err"; _subagent_clean; return 1; }; done
  _subagent_clean
}

# A box default is checked against core's pool too: core takes the default of each class, and a default
# core's pool does not serve would stop core's next launch.
test_a_box_default_core_s_pool_does_not_serve_is_refused_and_named() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_registry
  export CEL_DECIDE_TTY=1
  printf 'core:\n  pool: personal\n' >>"$CEL_CONFIG_FILE"
  # work serves sonnet in this fixture, personal does not
  local before out rc=0; before="$(cat "$CEL_CONFIG_FILE")"
  out="$(cmd_subagents set routine claude-sonnet-5-5 --json 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a default core's pool lacks was accepted"; _subagent_clean; return 1; }
  assert_contains "$out" "class routine" || { _subagent_clean; return 1; }
  assert_contains "$out" "refused for core" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  assert_contains "$out" "pool personal, core's pool" || { _subagent_clean; return 1; }
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { _subagent_clean; return 1; }
  # a workspace override of the same class is not core's: it is accepted
  cmd_subagents set routine claude-sonnet-5-5 --ws alpha >/dev/null || { echo "an override was refused for core's pool"; _subagent_clean; return 1; }
  # a saved default core cannot serve is caught by check, naming the class
  printf 'subagents:\n  quick: claude-sonnet-5-5\n' >>"$CEL_CONFIG_FILE"
  rc=0; out="$(cmd_subagents check 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "class quick: claude-sonnet-5-5 - the gateway does not serve claude-sonnet-5-5 in pool personal, core's pool" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  unset CEL_DECIDE_TTY
  _subagent_clean
}
