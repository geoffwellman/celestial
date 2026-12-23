# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/run-cmd-helpers.sh"

test_run_direct_defaults_single_repo_and_injects_no_role() {
  _ws; local out; out="$(cd "$T" && cmd_run --dry-run)"
  assert_contains "$out" "workspace create"
  assert_contains "$out" "widget/direct"
  assert_contains "$out" "--kind claude"
  ! printf '%s' "$out" | grep -q '\.cel/role-'
  rm -rf "$T"
}

test_run_orchestrator_targets_repo() {
  _ws; local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run)"
  assert_contains "$out" "widget/orch"
  assert_contains "$out" "--append-system-prompt"
  rm -rf "$T"
}

test_run_outside_a_workspace_dies() {
  ( cd /tmp && assert_fails _cmd_run_in_subshell --dry-run )
}

# herdr rejects agent names outside [a-z][a-z0-9_-]{0,31}: the `repo/role`
# alias keeps the slash only as the workspace label, never as the agent name.
test_run_agent_start_uses_a_herdr_legal_name() {
  _ws; local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run)"
  assert_contains "$out" "agent start widget-orch"
  rm -rf "$T"
}

# herdr agent start rejects any argument it cannot encode on one line
# (invalid_agent_argument), so multi-line role bodies must travel as files -
# on claude's file flag and on omp's path-taking flag alike.
test_run_role_body_travels_as_a_file_path() {
  _ws; local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run)"
  assert_contains "$out" "--append-system-prompt-file $T/.cel/role-orchestrator.md"
  printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--append-system-prompt $T/.cel/role-orchestrator.md"
  rm -rf "$T"
}

# agents.yaml launch_args ride every launch of that runtime, ahead of the
# role-injection args - claude declares --dangerously-skip-permissions and
# omp declares --auto-approve, so nothing plane-launched stops on prompts.
# The thinking flag sits between them: it is per-launch (a profile can change
# it), the launch args are per-runtime, and the role body always goes last.
test_run_launch_args_precede_role_injection_and_no_prompt_submit_duplicate() {
  _ws; local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run)"
  assert_contains "$out" " -- --dangerously-skip-permissions --settings"
  ! printf '%s' "$out" | grep -q "inbox-drain.sh" || { echo "Claude UserPromptSubmit hook is duplicated in launch settings"; return 1; }
  assert_contains "$out" "inbox-stop.sh"
  assert_contains "$out" 'claude-session.sh'
  assert_contains "$out" 'SessionStart'
  assert_contains "$out" 'UserPromptSubmit'
  printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" " -- --auto-approve --config=$CEL_ROOT/core/omp-orchestrator.yml --no-prewalk --hook $CEL_ROOT/tools/hooks/inbox.omp.ts --hook $CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts --thinking high --append-system-prompt"
  ! printf '%s' "$out" | grep -q 'dangerously' || { echo "omp solo agent got claude launch args"; return 1; }
  rm -rf "$T"
}

test_run_reviewer_targets_review_tab_with_model() {
  _reviewer_gateway_fixture
  printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"
  assert_contains "$out" 'tab "PR reviewer"'
  assert_contains "$out" "agent start widget-pr-12-review --kind pi"
  # review.runtime names claude, and the reviewer runs on pi. Nothing reads the
  # field, so the launch does not comment on it (cel doctor names it).
  case "$out" in *'review.runtime'*) echo "the launch comments on review.runtime"; _ws_gateway_clean; return 1;; esac
  # The guard extension rides too: a reviewer is guarded as `other` (no
  # token, no `cel agent start member`).
  assert_contains "$out" " -- --extension $CEL_ROOT/tools/hooks/inbox.omp.ts --extension $CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts --model ompgw-claude/claude-opus-5-5 --thinking high --append-system-prompt"
  assert_contains "$out" "OMP_GATEWAY_TOKEN="
  ! printf '%s' "$out" | grep -q "workspace create" || { echo "reviewer created a workspace"; return 1; }
  _ws_gateway_clean
}

# A review block holding only a dead key is a declared block, so the launch
# names what is actually missing (a model), not that there is no review block.
test_run_reviewer_on_a_block_of_a_dead_key_only_names_the_missing_model() {
  _reviewer_gateway_fixture
  printf 'review:\n  post: github\n' >> "$T/workspace.yaml"
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --dry-run 2>&1)" || rc=$?
  _ws_gateway_clean
  [ "$rc" -ne 0 ] || { echo "a reviewer with no model launched"; return 1; }
  case "$out" in *"declares no review"*) echo "the declared block is named as missing: $out"; return 1;; esac
  assert_contains "$out" "is unsupported"
}

# A review block that names pi, or only a model, launches without the warning.
test_run_reviewer_on_pi_or_model_only_is_not_warned_about_runtime() {
  local block out
  for block in 'review:\n  runtime: pi\n  model: claude-opus-5-5\n' 'review:\n  model: claude-opus-5-5\n'; do
    _reviewer_gateway_fixture
    printf '%b' "$block" >> "$T/workspace.yaml"
    out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --dry-run 2>&1)" \
      || { printf 'reviewer refused: %s\n' "$out" >&2; _ws_gateway_clean; return 1; }
    assert_contains "$out" "agent start widget-pr-12-review --kind pi" || { _ws_gateway_clean; return 1; }
    case "$out" in *'is ignored'*) echo "warned about a runtime it honours"; _ws_gateway_clean; return 1;; esac
    _ws_gateway_clean
  done
}

test_run_reviewer_requires_pr_and_review_block() {
  _ws_review; ( cd "$T" && assert_fails _cmd_run_in_subshell reviewer --repo widget --dry-run )
  rm -rf "$T"
  _ws; ( cd "$T" && assert_fails _cmd_run_in_subshell reviewer --repo widget --pr 12 --dry-run )
  rm -rf "$T"
}

test_run_agent_name_sanitiser() {
  assert_eq "$(_run_agent_name 'example/orch')" "example-orch"
  assert_eq "$(_run_agent_name 'repo/AH-260901-ws-example-demote')" "repo-ah-260901-ws-example-demote"
  assert_eq "$(_run_agent_name '9lives/x')" "lives-x"
  assert_eq "$(_run_agent_name 'a-very-long-repo-name/with-a-very-long-branch')" \
            "a-very-long-repo-name-with-a-ver"
}

# THE GUARD HOOK: product-agent launches on a runtime that has a guard_hook
# get it, the inbox hook and their own identity.
test_run_loads_the_guard_hook_for_product_agents() {
  _ws; printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
  local out
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--hook $CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts"
  assert_contains "$out" "--hook $CEL_ROOT/tools/hooks/inbox.omp.ts"
  # a product agent reads ITS mailbox wherever it cds to
  assert_contains "$out" "CEL_INBOX_ME=widget-orch"
  rm -rf "$T"
}

# Pi solo agents and reviewers carry the inbox extension and their own
# identity, so mail addressed to the pane's alias wakes it.
test_run_pi_solo_agent_and_reviewer_get_inbox_extension_and_identity() {
  _reviewer_gateway_fixture
  printf 'runtime: { orchestrator: pi }\nreview:\n  runtime: pi\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  local out
  out="$(cd "$T" && cmd_run solo --product widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--extension $CEL_ROOT/tools/hooks/inbox.omp.ts"
  assert_contains "$out" "CEL_INBOX_ME=widget-orch"
  assert_contains "$out" "CEL_INBOX_WS=alpha"
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>/dev/null)"
  assert_contains "$out" "--extension $CEL_ROOT/tools/hooks/inbox.omp.ts"
  assert_contains "$out" "CEL_INBOX_ME=widget-pr-12-review"
  _ws_gateway_clean
}

test_run_pi_reviewer_routes_explicit_model_override_through_gateway() {
  _reviewer_gateway_fixture
  printf 'review:\n  runtime: claude\n  model: sonnet\n' >> "$T/workspace.yaml"
  local out
  if ! out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --model claude-opus-5-5 --dry-run 2>&1)"; then
    printf '%s\n' "$out" >&2
    _ws_gateway_clean
    return 1
  fi
  assert_contains "$out" "--kind pi"
  assert_contains "$out" "--model ompgw-claude/claude-opus-5-5"
  assert_contains "$out" "--extension $CEL_ROOT/tools/hooks/inbox.omp.ts"
  assert_contains "$out" "CEL_INBOX_ME=widget-pr-12-review"
  assert_contains "$out" "OMP_GATEWAY_TOKEN="
  _ws_gateway_clean
}

# Workspace aliases are intentional: resolve them from the configured
# gateway catalog instead of letting pi choose an ambient provider.
test_run_pi_reviewer_resolves_sonnet_from_gateway_catalog() {
  _reviewer_gateway_fixture
  printf 'review:\n  runtime: pi\n  model: sonnet\n' >> "$T/workspace.yaml"
  local out
  if ! out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"; then
    printf '%s\n' "$out" >&2
    _ws_gateway_clean
    return 1
  fi
  assert_contains "$out" "--model ompgw-claude/claude-sonnet-5-5"
  _ws_gateway_clean
}

# review.thinking sets the reviewer's level over the workspace default, and
# --thinking still wins over it.
test_run_reviewer_takes_its_level_from_review_thinking() {
  _reviewer_gateway_fixture
  printf 'thinking: high\nreview:\n  runtime: pi\n  model: opus\n  thinking: low\n' >> "$T/workspace.yaml"
  local out
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)" || { printf '%s\n' "$out" >&2; _ws_gateway_clean; return 1; }
  assert_contains "$out" "--model ompgw-claude/claude-opus-5-6 --thinking low" || { _ws_gateway_clean; return 1; }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --thinking medium --dry-run 2>&1)" || { _ws_gateway_clean; return 1; }
  assert_contains "$out" "--thinking medium" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

test_run_pi_reviewer_resolves_opus_alias_to_gateway_model() {
  _reviewer_gateway_fixture
  printf 'review:\n  runtime: pi\n  model: opus\n' >> "$T/workspace.yaml"
  local out
  if ! out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"; then
    printf '%s\n' "$out" >&2
    _ws_gateway_clean
    return 1
  fi
  assert_contains "$out" "--model ompgw-claude/claude-opus-5-6"
  _ws_gateway_clean
}

test_run_pi_reviewer_preserves_explicit_gateway_model_id() {
  _reviewer_gateway_fixture
  printf 'review:\n  runtime: pi\n  model: sonnet\n' >> "$T/workspace.yaml"
  local out
  if ! out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --model ompgw-claude/claude-sonnet-4-6 --dry-run 2>&1)"; then
    printf '%s\n' "$out" >&2
    _ws_gateway_clean
    return 1
  fi
  assert_contains "$out" "--model ompgw-claude/claude-sonnet-4-6"
  _ws_gateway_clean
}

test_run_pi_reviewer_routes_a_codex_model_through_the_gateway() {
  _reviewer_codex_fixture
  printf 'review:\n  runtime: pi\n  model: gpt-6.1-sol\n' >> "$T/workspace.yaml"
  local out
  if ! out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"; then
    printf '%s\n' "$out" >&2; _ws_gateway_clean; return 1
  fi
  assert_contains "$out" "--kind pi"
  assert_contains "$out" "--model ompgw-codex/gpt-6.1-sol"
  assert_contains "$out" "OMP_GATEWAY_TOKEN="
  assert_contains "$out" "CEL_INBOX_ME=widget-pr-12-review"
  # an explicit --model spelled with the provider says the same thing
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --model ompgw-codex/gpt-6-astra --dry-run 2>&1)" \
    || { printf '%s\n' "$out" >&2; _ws_gateway_clean; return 1; }
  assert_contains "$out" "--model ompgw-codex/gpt-6-astra"
  _ws_gateway_clean
}

test_run_pi_reviewer_refuses_a_codex_model_the_gateway_does_not_publish() {
  _reviewer_codex_fixture
  printf 'review:\n  runtime: pi\n  model: sonnet\n' >> "$T/workspace.yaml"
  local out rc=0
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --model gpt-9-nova --dry-run 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "accepted an unpublished codex model: $out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "does not publish gpt-9-nova"
  _ws_gateway_clean
}

test_run_pi_reviewer_refuses_a_codex_model_with_no_codex_account() {
  _reviewer_codex_fixture
  printf 'review:\n  runtime: pi\n  model: sonnet\n' >> "$T/workspace.yaml"
  rm -f "$GWT"/state/auth/codex-*
  local out rc=0
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --model gpt-6.1-sol --dry-run 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "accepted codex with no account: $out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "no usable codex account"
  _ws_gateway_clean
}

test_run_pi_reviewer_refuses_sonnet_when_catalog_has_no_candidate() {
  _reviewer_gateway_fixture
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-5"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  printf 'review:\n  runtime: pi\n  model: sonnet\n' >> "$T/workspace.yaml"
  local out
  if out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"; then
    echo "reviewer accepted sonnet without a gateway catalog model"; _ws_gateway_clean; return 1
  fi
  assert_contains "$out" "gateway catalog advertises no Claude Sonnet model"
  _ws_gateway_clean
}

# Claude's UserPromptSubmit hook must run on a Claude solo agent, and its
# mailbox identity must be explicit. (Reviewers always run on pi; their
# identity is asserted by the pi reviewer tests above.)
test_run_claude_solo_agent_gets_inbox_delivery_identity() {
  _ws; printf 'runtime: { orchestrator: claude }\n' >> "$T/workspace.yaml"
  local out
  out="$(cd "$T" && cmd_run solo --product widget --dry-run 2>/dev/null)"
  assert_contains "$out" "CEL_INBOX_ME=widget-orch"
  assert_contains "$out" "CEL_INBOX_WS=alpha"
  rm -rf "$T"
}

# OMP prewalk swaps to the smol model after the first edit; a profile names a
# model and the launch must keep it, so EVERY omp launch gets --no-prewalk and
# no other runtime does.
test_run_disables_prewalk_for_every_omp_launch() {
  _ws; printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
  local out
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--no-prewalk"
  rm -rf "$T"
}

test_run_gives_no_prewalk_flag_to_other_runtimes() {
  local rt out
  for rt in pi claude; do
    _ws; printf 'runtime: { orchestrator: %s }\n' "$rt" >> "$T/workspace.yaml"
    out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
    ! printf '%s' "$out" | grep -q -- "--no-prewalk" || { echo "$rt got --no-prewalk"; rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
}

test_run_orchestrator_targets_a_declared_product() {
  _ws_products; local out; out="$(cd "$T" && cmd_run orchestrator --product bundle --dry-run)"
  assert_contains "$out" "--cwd $T/products/bundle"
  assert_contains "$out" "--label bundle/orch"
  assert_contains "$out" "agent start bundle-orch"
  assert_contains "$out" "--append-system-prompt-file $T/.cel/products/bundle/role-orchestrator.md"
  rm -rf "$T"
}

test_run_orchestrator_for_an_implicit_product_is_unchanged() {
  _ws_products; local out; out="$(cd "$T" && cmd_run orchestrator --repo lone --dry-run)"
  assert_contains "$out" "--cwd $T/repos/lone"
  assert_contains "$out" "--label lone/orch"
  assert_contains "$out" "agent start lone-orch"
  assert_contains "$out" "--append-system-prompt-file $T/.cel/role-orchestrator.md"
  rm -rf "$T"
}

# --repo still works for an orchestrator and means "the product this repo is
# in" - so a member repo lands in the product's pane, not one of its own.
test_run_orchestrator_repo_resolves_to_its_product() {
  _ws_products; local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run)"
  assert_contains "$out" "--cwd $T/products/bundle"
  assert_contains "$out" "agent start bundle-orch"
  rm -rf "$T"
}

# The single-repo auto-fill becomes a single-PRODUCT auto-fill: ws-alpha has
# one repo, hence one implicit product, and nothing about it changes.
test_run_orchestrator_autofills_a_lone_product() {
  _ws; local out; out="$(cd "$T" && cmd_run orchestrator --dry-run)"
  assert_contains "$out" "widget/orch"
  rm -rf "$T"
}

# The role body of two products must not overwrite each other, and the name
# must keep ending in role-orchestrator.md: cel gc recognises long-lived
# agents by that substring in the cmdline.
test_run_role_file_is_per_declared_product() {
  _ws_products
  assert_eq "$(_run_role_file "$T" orchestrator bundle)" "$T/.cel/products/bundle/role-orchestrator.md"
  assert_eq "$(_run_role_file "$T" orchestrator lone)" "$T/.cel/role-orchestrator.md"
  assert_eq "$(_run_role_file "$T" orchestrator)" "$T/.cel/role-orchestrator.md"
  rm -rf "$T"
}

test_run_orchestrator_on_a_solo_product_launches_the_solo_agent() {
  _ws_solo bundle
  printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
  local out; out="$(cd "$T" && cmd_run orchestrator --product bundle --dry-run 2>/dev/null)"
  assert_contains "$out" "CEL_ROLE=solo"
  assert_contains "$out" "--cwd $T/products/bundle"
  assert_contains "$out" "agent start bundle-orch"
  assert_contains "$out" "CEL_INBOX_ME=bundle-orch"
  # the guard still rides along: it refuses a solo agent a hand merge
  assert_contains "$out" "orchestrator-guard.omp.ts"
  rm -rf "$T"
}

test_run_solo_body_drops_worker_instructions_and_says_solo() {
  _ws_solo bundle
  local body; body="$(ws_render_role "$T" "$CEL_ROOT/core/roles/solo.md" bundle)"
  assert_contains "$body" "build mode: solo"
  ! printf '%s' "$body" | grep -q -e 'worker runtime:' -e 'max concurrent workers' -e 'investigations are SCOUTS' \
    || { echo "solo body still tells it to delegate"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A product that names no mode is solo: `cel agent start orchestrator` and `cel agent start
# solo` both launch its solo agent, on the solo role body.
test_run_a_product_with_no_mode_launches_solo() {
  _ws_products
  _run_agent_start() { :; }; _run_mark_launch() { :; }; pane_label_set() { :; }; tab_label_set() { :; }
  herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
  local role out f="$T/.cel/products/bundle/role-orchestrator.md"
  for role in orchestrator solo; do
    out="$(cd "$T" && cmd_run "$role" --product bundle --dry-run 2>/dev/null)"
    assert_contains "$out" "CEL_ROLE=solo" || { rm -rf "$T"; return 1; }
    rm -f "$f"
    ( cd "$T" && cmd_run "$role" --product bundle ) >/dev/null 2>&1
    assert_contains "$(cat "$f" 2>/dev/null)" "You are the solo agent for one product" \
      || { echo "cel agent start $role did not launch on solo.md"; rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

test_run_refuses_an_unknown_build_mode() {
  _ws_products
  sed -i 's/^    workers: 2$/    workers: 2\n    mode: sideways/' "$T/workspace.yaml"
  ( cd "$T" && assert_fails _cmd_run_in_subshell orchestrator --product bundle --dry-run )
  ( cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --dry-run )
  rm -rf "$T"
}

test_run_solo_keeps_the_one_agent_per_product_refusal() {
  _ws_solo bundle; _run_stub_roster "$T/products/bundle" bundle-orch
  ( cd "$T" && assert_fails _cmd_run_in_subshell orchestrator --product bundle --dry-run )
  rm -rf "$T"
}

# A LANE: a second solo agent on the same product, for a separate goal - its
# own name, mailbox, directory and role file, beside a live main agent.
test_run_solo_lane_is_its_own_agent_beside_the_main_one() {
  _ws_solo bundle; _run_stub_roster "$T/products/bundle" bundle-orch
  local out; out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run 2>/dev/null)"
  assert_contains "$out" "agent start bundle-ui --kind"
  assert_contains "$out" "workspace create --cwd $T/.cel/solo/bundle/lane-ui"
  assert_contains "$out" "CEL_ROLE=solo"
  assert_contains "$out" "CEL_INBOX_ME=bundle-ui"
  assert_contains "$out" "CEL_PRODUCT=bundle"
  assert_contains "$out" "CEL_LANE=ui"
  assert_contains "$out" "$T/.cel/solo/bundle/lane-ui/role-solo.md"
  rm -rf "$T"
}

test_run_solo_lane_body_names_the_lane_and_its_peers() {
  _ws_solo bundle
  local body; body="$(_run_lane_brief bundle ui bundle-ui)"
  assert_contains "$body" "You are \`bundle-ui\`, lane \`ui\` of \`bundle\`"
  assert_contains "$body" "Land only your own PRs"
  rm -rf "$T"
}

# A PIPELINE RUN'S SANDBOXED LANE is told it has no push and no forge, and that
# committing on its run's branch is how its work leaves the sandbox.
test_run_sandbox_lane_brief_says_work_leaves_as_commits_on_the_run_branch() {
  local body; body="$(_run_sandbox_lane_brief pipeline/260101-120000-a1b2)"
  assert_contains "$body" "you have no push and no forge"
  assert_contains "$body" "only as commits on your run's branch \`pipeline/260101-120000-a1b2\`"
  assert_contains "$body" "Do not push, do not open a PR and do not land"
}

# A SANDBOX ON DAYTONA IS CHECKED AGAINST ITS SNAPSHOT: Daytona reports a
# snapshot by its name, so the sandbox's image is refused when its name is not
# the one the step recorded, and the refusal says both names whole.
test_run_a_daytona_sandbox_made_from_another_snapshot_is_refused_by_name() {
  local sandbox_image="cel-agent-$(printf 'a%.0s' $(seq 64))" why
  why="$(_run_sandbox_image_mismatch '{"id":"sbx1","provider_image":"cel-agent-'"$(printf 'b%.0s' $(seq 64))"'"}')" \
    || { echo "another snapshot was not refused"; return 1; }
  assert_contains "$why" "its provider says sandbox sbx1 runs image cel-agent-$(printf 'b%.0s' $(seq 64)), not $sandbox_image"
  _run_sandbox_image_mismatch '{"id":"sbx1","provider_image":"'"$sandbox_image"'"}' \
    && { echo "the recorded snapshot was refused"; return 1; }
  why="$(_run_sandbox_image_mismatch '{"id":"sbx1","provider_state":"running"}')" || { echo "no image named was not refused"; return 1; }
  assert_contains "$why" "names no image for sandbox sbx1"
  return 0
}

# A KEPT SANDBOX ON A SNAPSHOT THAT IS NOT THE DEFAULT is refused by name. A step
# starts from the default, so a sandbox made before the default moved (a refresh
# or a push) runs the older snapshot, and the reason says which is the default
# now and what moves it.
test_run_a_daytona_sandbox_on_a_snapshot_that_is_not_the_default_names_the_default_and_what_moves_it() {
  local sandbox_image="cel-agent-$(printf 'c%.0s' $(seq 64))" old="cel-agent-$(printf 'a%.0s' $(seq 64))" why
  why="$(_run_sandbox_image_mismatch '{"id":"sbx1","provider_image":"'"$old"'","api":"v0"}')" \
    || { echo "a sandbox on the older snapshot was not refused"; return 1; }
  assert_contains "$why" "runs image $old, not $sandbox_image, the image asked for"
  assert_contains "$why" "a step asks for the default, which a refresh or push moves"
  return 0
}

# One agent per lane, as one per product, and a lane's name must be legal.
test_run_solo_lane_refusals() {
  _ws_solo bundle; _run_stub_roster "$T/.cel/solo/bundle/lane-ui" bundle-ui
  ( cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane ui --dry-run )
  ( cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane orch --dry-run )
  ( cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane 'Bad Name' --dry-run )
  rm -rf "$T"
}

# A lane name that normalises, truncates or spells into another agent's name
# (another lane, a product's -orch, a repo's direct pane or reviewer)
# is refused - the cwd check alone would not see the shared mailbox.
test_run_solo_lane_names_that_would_share_a_name_are_refused() {
  _ws_solo bundle
  local n
  for n in ui- ui--x x-orch-  thirty-two-characters-is-far-too-long; do
    ( cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane "$n" --dry-run ) \
      || { echo "accepted lane '$n'"; rm -rf "$T"; return 1; }
  done
  _run_lane_name_ok() { ( _run_lane_name_free "$T" "$1" "$2" ) >/dev/null 2>&1; }
  ws_product_names() { printf 'bundle\nbundle-api\n'; }
  ws_repo_names() { printf 'widget\nbundle-ui\n'; }
  ! _run_lane_name_ok bundle api-orch || { echo "lane took product bundle-api's agent name"; rm -rf "$T"; return 1; }
  ! _run_lane_name_ok bundle ui-direct || { echo "lane took repo bundle-ui's direct pane name"; rm -rf "$T"; return 1; }
  ! _run_lane_name_ok bundle ui-pr-3-review || { echo "lane took a reviewer's name"; rm -rf "$T"; return 1; }
  _run_lane_name_ok bundle web || { echo "refused a plain lane name"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_run_lead_launches_with_its_role_alias_and_seat() {
  _ws_lead; printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
  local out; out="$(cd "$T" && cmd_run lead --product bundle --dry-run 2>/dev/null)"
  assert_contains "$out" "workspace create --cwd $T/.cel/products/bundle/lead --label bundle/lead" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "agent start bundle-lead --kind omp" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "CEL_ROLE=lead" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "CEL_PRODUCT=bundle" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "CEL_INBOX_ME=bundle-lead" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "$T/.cel/products/bundle/role-lead.md" || { rm -rf "$T"; return 1; }
  # the guard rides along: it is what keeps a lead out of code and landing
  assert_contains "$out" "orchestrator-guard.omp.ts" || { rm -rf "$T"; return 1; }
  # --repo means the product the repo is in, as for the product's agent
  out="$(cd "$T" && cmd_run lead --repo gadget --dry-run 2>/dev/null)"
  assert_contains "$out" "agent start bundle-lead" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The body is the lead's role and its product's facts - never the policy
# block that tells a product agent to build and land.
test_run_lead_body_is_the_lead_role_not_the_builder_policy() {
  _ws_lead
  _run_agent_start() { :; }; _run_mark_launch() { :; }; pane_label_set() { :; }; tab_label_set() { :; }
  herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
  ( cd "$T" && cmd_run lead --product bundle ) >/dev/null 2>&1
  local body; body="$(cat "$T/.cel/products/bundle/role-lead.md" 2>/dev/null)"
  assert_contains "$body" "You are the LEAD of one product" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "You are \`bundle-lead\`" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "The builder is \`bundle-orch\`" || { rm -rf "$T"; return 1; }
  ! printf '%s' "$body" | grep -q -e 'build mode: solo' -e 'land your own PR' \
    || { echo "the lead was handed the builder's policy"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# No lead unless the product asks for one, one per product, and a lane cannot
# take its name.
test_run_lead_refusals() {
  _ws_products
  local out
  out="$( (cd "$T" && cmd_run lead --product bundle --dry-run) 2>&1)" && { echo "started a lead nobody asked for"; rm -rf "$T"; return 1; }
  assert_contains "$out" "bundle has no lead" || { rm -rf "$T"; return 1; }
  ( cd "$T" && assert_fails _cmd_run_in_subshell lead --repo lone --dry-run ) || { rm -rf "$T"; return 1; }
  ( cd "$T" && assert_fails _cmd_run_in_subshell lead --product nosuch --dry-run ) || { rm -rf "$T"; return 1; }
  sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: maybe/' "$T/workspace.yaml"
  out="$( (cd "$T" && cmd_run lead --product bundle --dry-run) 2>&1)" && { echo "took lead: maybe"; rm -rf "$T"; return 1; }
  assert_contains "$out" "lead: maybe - want true or false" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  _ws_lead; _run_stub_roster "$T/.cel/products/bundle/lead" bundle-lead
  ( cd "$T" && assert_fails _cmd_run_in_subshell lead --product bundle --dry-run ) || { rm -rf "$T"; return 1; }
  ( cd "$T" && assert_fails _cmd_run_in_subshell lead --product bundle --lane x --dry-run ) || { rm -rf "$T"; return 1; }
  ( cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane lead --dry-run ) || { rm -rf "$T"; return 1; }
  sed -i 's/^    workers: 2$/    workers: 2\n    mode: fleet/' "$T/workspace.yaml"
  _empty_roster "$T/bin2"
  ( cd "$T" && assert_fails _cmd_run_in_subshell lead --product bundle --dry-run ) || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A lead's Rex relaunch line starts the lead again, never the product agent.
test_run_lead_rex_relaunch_line_names_the_lead() {
  local role=lead product=bundle workspace=alpha
  assert_eq "$(_run_rex_relaunch)" '["agent","start","lead","--product","bundle","--workspace","alpha","--session-backend","rex"]'
}

# A reviewer started by a lane sends its findings to that lane.
test_run_reviewer_solo_brief_names_the_lane_that_asked() {
  _ws_solo bundle
  assert_contains "$(CEL_ROLE=solo CEL_INBOX_ME=bundle-ui _run_reviewer_solo_brief "$T" widget 7)" "send findings and your verdict to \`bundle-ui\`"
  assert_contains "$(CEL_ROLE='' CEL_INBOX_ME='' _run_reviewer_solo_brief "$T" widget 7)" "send findings and your verdict to \`bundle-orch\`"
  rm -rf "$T"
}

test_run_core_needs_no_workspace_and_has_a_dir_of_its_own() {
  _core
  local out; out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run 2>/dev/null)"
  assert_contains "$out" "workspace create --cwd $CORE --label celestial/core"
  assert_contains "$out" "agent start core --kind omp"
  rm -rf "${CORE%/core}"
}

test_run_core_takes_its_model_from_the_manifest_default() {
  _core
  local out; out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run 2>/dev/null)"
  assert_contains "$out" "--model m/x"
  out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --model x/y --thinking high --dry-run 2>/dev/null)"
  assert_contains "$out" "--model x/y"
  assert_contains "$out" "high"
  rm -rf "${CORE%/core}"
}

# The role file must end in role-*.md: cel gc recognises a long-lived agent
# by that substring in its cmdline.
test_run_core_role_travels_as_a_file_beside_the_core_dir() {
  _core
  local out; out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run 2>/dev/null)"
  assert_contains "$out" "$CORE/role-core.md"
  rm -rf "${CORE%/core}"
}

# Guard, inbox hook and the orchestrators' retry overlay; mail is root's in
# every workspace (the hook sweeps them all for an explicit identity).
test_run_core_gets_guard_inbox_and_root_identity() {
  _core
  local out; out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run 2>/dev/null)"
  assert_contains "$out" "--hook $CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts"
  assert_contains "$out" "--hook $CEL_ROOT/tools/hooks/inbox.omp.ts"
  assert_contains "$out" "--config=$CEL_ROOT/core/omp-orchestrator.yml"
  assert_contains "$out" "--no-prewalk"
  assert_contains "$out" "CEL_ROLE=core"
  assert_contains "$out" "CEL_INBOX_ME=root"
  rm -rf "${CORE%/core}"
}

test_run_core_body_carries_no_workspace_policy_block() {
  local body; body="$(_run_core_body)"
  assert_contains "$body" "You are core"
  ! printf '%s' "$body" | grep -q "Workspace policy" \
    || { echo "core got a policy block for a workspace it does not have"; return 1; }
}

# A profile is a per-workspace binding, and core stands in no workspace.
test_run_core_refuses_a_profile_and_workspace_flags() {
  _core
  ( cd /tmp && CEL_CORE_DIR="$CORE" assert_fails _cmd_run_in_subshell core --profile opus-pi --dry-run )
  ( cd /tmp && CEL_CORE_DIR="$CORE" assert_fails _cmd_run_in_subshell core --workspace alpha --dry-run )
  rm -rf "${CORE%/core}"
}

# `via: gateway` takes the omp gateway route an orchestrator profile takes:
# the routed model is launched, and a veto refuses the launch.
test_run_core_via_gateway_launches_the_routed_model() {
  _core
  _run_core_default() { case "$1" in runtime) echo omp ;; model) echo anthropic/claude-x ;; via) echo gateway ;; esac; }
  _profile_gateway_route_omp() { PROFILE_MODEL="celgw/omp/claude-x"; }
  local out; out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run 2>/dev/null)"
  assert_contains "$out" "--model celgw/omp/claude-x"
  _profile_gateway_route_omp() { PROFILE_VETO="the gateway is not answering"; }
  ( cd /tmp && CEL_CORE_DIR="$CORE" assert_fails _cmd_run_in_subshell core --dry-run )
  rm -rf "${CORE%/core}"
}

test_run_core_box_config_puts_core_on_pi_through_the_gateway() {
  _core_box "$_CORE_ON_PI"
  local out
  out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run 2>&1)" \
    || { printf 'core refused: %s\n' "$out" >&2; _core_box_clean; return 1; }
  assert_contains "$out" "agent start core --kind pi" || { _core_box_clean; return 1; }
  assert_contains "$out" "--model ompgw-claude/claude-opus-5-5 --thinking medium" || { _core_box_clean; return 1; }
  # the gateway credentials and pi's own agent root ride on the launch line
  assert_contains "$out" "OMP_GATEWAY_TOKEN=****" || { _core_box_clean; return 1; }
  assert_contains "$out" "PI_CODING_AGENT_DIR=$CEL_PI_AGENT_DIR" || { _core_box_clean; return 1; }
  # root's mail, core's guard and identity: the pi extensions, not omp's hooks
  assert_contains "$out" "--extension $CEL_ROOT/tools/hooks/inbox.omp.ts" || { _core_box_clean; return 1; }
  assert_contains "$out" "--extension $CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" || { _core_box_clean; return 1; }
  assert_contains "$out" "CEL_ROLE=core" || { _core_box_clean; return 1; }
  assert_contains "$out" "CEL_INBOX_ME=root" || { _core_box_clean; return 1; }
  assert_contains "$out" "$CORE/role-core.md" || { _core_box_clean; return 1; }
  ! grep -qe '--hook \|--no-prewalk\|omp-orchestrator.yml' <<<"$out" \
    || { echo "pi core got omp-only flags: $out"; _core_box_clean; return 1; }
  _core_box_clean
}

# Key by key: a box that names only the runtime keeps the shipped model,
# thinking and route - the omp spelling of the Claude id reaches pi's gateway
# provider as the same model.
test_run_core_box_runtime_alone_keeps_the_shipped_model_and_thinking() {
  _core_box 'core:
  runtime: pi'
  local out
  out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run 2>&1)" \
    || { printf 'core refused: %s\n' "$out" >&2; _core_box_clean; return 1; }
  assert_contains "$out" "agent start core --kind pi" || { _core_box_clean; return 1; }
  assert_contains "$out" "--model ompgw-claude/claude-opus-5-6 --thinking medium" || { _core_box_clean; return 1; }
  _core_box_clean
}

# No override: the shipped default, omp through the omp gateway route.
test_run_core_without_a_box_override_launches_the_shipped_omp_default() {
  _core_box ''
  _profile_gateway_route_omp() { PROFILE_MODEL="celgw/omp/$PROFILE_MODEL"; }
  local out
  out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run 2>&1)" \
    || { printf 'core refused: %s\n' "$out" >&2; _core_box_clean; return 1; }
  assert_contains "$out" "agent start core --kind omp" || { _core_box_clean; return 1; }
  assert_contains "$out" "--model celgw/omp/claude-opus-5-6 --thinking medium" || { _core_box_clean; return 1; }
  assert_contains "$out" "--hook $CEL_ROOT/tools/hooks/inbox.omp.ts" || { _core_box_clean; return 1; }
  _core_box_clean
}

# An override core cannot launch with is refused by name, before anything moves.
test_run_core_refuses_a_box_override_it_cannot_launch() {
  local block want out
  for block in 'core:\n  runtime: nosuch|is not a runtime this plane knows' \
               'core:\n  runtime: claude|supports on omp and pi only' \
               'core:\n  runtime: pi\n  via: direct|is not a route' \
               'core:\n  runtim: pi|core.runtim in' \
               'core: pi|is not a block'; do
    want="${block#*|}"
    _core_box "$(printf '%b' "${block%%|*}")"
    out="$(cd /tmp && CEL_CORE_DIR="$CORE" _cmd_run_in_subshell core --dry-run 2>&1)" \
      && { echo "core launched with a bad override (${block%%|*}): $out"; _core_box_clean; return 1; }
    assert_contains "$out" "$want" || { _core_box_clean; return 1; }
    case "${out//cel agent start/}" in *"agent start"*) echo "launched anyway: $out"; _core_box_clean; return 1 ;; esac
    _core_box_clean
  done
}

# A RUNTIME SWITCH NEVER RESUMES: the live omp core restarted onto pi starts
# fresh in its own pane, its omp session left where it is.
test_run_core_restart_onto_pi_starts_fresh_in_the_same_pane() {
  _core_box "$_CORE_ON_PI"
  _run_orch_agent() { printf 'core\tw9:p1\tidle\t/s/core.jsonl\tomp\n'; }
  local out
  out="$(have() { return 0; }; cd /tmp && CEL_PROC_ROOT="$(mktemp -d)" CEL_CORE_DIR="$CORE" cmd_run core --restart --dry-run 2>&1)" \
    || { printf 'restart refused: %s\n' "$out" >&2; _core_box_clean; return 1; }
  assert_contains "$out" "herdr pane send-keys w9:p1" || { _core_box_clean; return 1; }
  assert_contains "$out" "agent start core --kind pi --pane w9:p1" || { _core_box_clean; return 1; }
  assert_contains "$out" "core last ran on omp - pi cannot resume that session; starting fresh" || { _core_box_clean; return 1; }
  case "$out" in *"--session /s/core.jsonl"*) echo "pi resumed omp's session: $out"; _core_box_clean; return 1 ;; esac
  _core_box_clean
}

# cel doctor's core line: the resolved settings and where each came from.
test_run_core_settings_line_names_each_settings_source() {
  _core_box ''
  local line
  line="$(run_core_settings_line)" || { echo "$line"; _core_box_clean; return 1; }
  assert_contains "$line" "runtime omp, model anthropic/claude-opus-5-6, thinking medium, via gateway" || { _core_box_clean; return 1; }
  assert_contains "$line" "runtime, model, thinking, via from agents.yaml defaults.core" || { _core_box_clean; return 1; }
  printf 'core:\n  runtime: pi\n  model: ompgw-claude/claude-opus-5-5\n' >> "$CEL_CONFIG_FILE"
  line="$(run_core_settings_line)" || { echo "$line"; _core_box_clean; return 1; }
  assert_contains "$line" "runtime pi, model ompgw-claude/claude-opus-5-5, thinking medium, via gateway" || { _core_box_clean; return 1; }
  assert_contains "$line" "runtime, model from the box config $CEL_CONFIG_FILE core:; thinking, via from agents.yaml defaults.core" || { _core_box_clean; return 1; }
  printf '  via: carrier-pigeon\n' >> "$CEL_CONFIG_FILE"
  line="$(run_core_settings_line)" && { echo "a core that cannot launch read as fine: $line"; _core_box_clean; return 1; }
  assert_contains "$line" "core cannot launch" || { _core_box_clean; return 1; }
  _core_box_clean
}

# ONE CORE PER BOX: a live agent in core's directory refuses a second launch;
# --restart relaunches the live one in its own pane on its own session.
test_run_core_refuses_a_second_core_and_restarts_the_live_one() {
  _core
  _run_live_agent_in_cwd() { printf 'core\tw9:p1\tidle\n'; }
  local out
  out="$(cd /tmp && CEL_CORE_DIR="$CORE" _cmd_run_in_subshell core --dry-run 2>&1)" \
    && { echo "a second core was launched: $out"; rm -rf "${CORE%/core}"; return 1; }
  assert_contains "$out" "already live"
  # herdr is absent in CI, and the live-agent lookup only runs when it is there
  _run_orch_agent() { printf 'core\tw9:p1\tidle\t/s/core.jsonl\n'; }
  out="$(have() { return 0; }; cd /tmp && CEL_PROC_ROOT="$(mktemp -d)" CEL_CORE_DIR="$CORE" cmd_run core --restart --dry-run 2>/dev/null)"
  assert_contains "$out" "herdr pane send-keys w9:p1"
  assert_contains "$out" "agent start core --kind omp --pane w9:p1"
  assert_contains "$out" "--resume /s/core.jsonl"
  rm -rf "${CORE%/core}"
}

test_run_solo_agent_via_gateway_claude_model_and_token_env_match_written_provider() {
  _ws_gateway
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  gw: { runtime: pi, model: claude/claude-sonnet-4-6, via: gateway }
YAML
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-sonnet-4-6"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  export CEL_PI_AGENT_DIR="$GWT/pi"
  printf '{}' >"$GWT/state/auth/claude-aaaaaa11-someone@example.invalid.json"
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --profile gw --dry-run 2>&1)"
  assert_contains "$out" "--model ompgw-claude/claude-sonnet-4-6"
  assert_contains "$out" "OMP_GATEWAY_TOKEN="
  _ws_gateway_clean
}

test_run_gateway_env_reads_api_key_for_pi() {
  T="$(mktemp -d)"
  export CEL_GATEWAY_STATE="$T/gateway"
  mkdir -p "$CEL_GATEWAY_STATE" "$T/bin"
  printf 'pi-test-value\n' >"$CEL_GATEWAY_STATE/api-key"
  cat >"$T/bin/omp" <<EOF
#!/usr/bin/env bash
printf '%s\n' 'omp-test-value' >> "$T/omp.log"
printf '%s\n' 'omp-test-value'
EOF
  chmod +x "$T/bin/omp"
  local old_path="$PATH" output omp_calls=""
  export PATH="$T/bin:$PATH" PROFILE_VIA=gateway
  local -a GATEWAY_ENV=()
  _run_gateway_env pi pi-agent
  output="$(bash -c "env ${GATEWAY_ENV[*]} printenv OMP_GATEWAY_TOKEN")"
  [ ! -f "$T/omp.log" ] || omp_calls="$(cat "$T/omp.log")"
  PATH="$old_path"
  unset PROFILE_VIA CEL_GATEWAY_STATE
  rm -rf "$T"
  assert_eq "$output" "pi-test-value"
  assert_eq "$omp_calls" ""
}

# omp reads the SAME file-backed CLIProxyAPI key as pi, never
# `omp auth-gateway token` (a retired broker's token the gateway rejects with 401).
test_run_gateway_env_reads_api_key_for_omp_and_never_calls_omp() {
  T="$(mktemp -d)"
  export CEL_GATEWAY_STATE="$T/gateway"
  mkdir -p "$CEL_GATEWAY_STATE" "$T/bin"
  printf 'omp-gw-test-value\n' >"$CEL_GATEWAY_STATE/api-key"
  cat >"$T/bin/omp" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/omp.log"
printf '%s\n' 'broker-token'
EOF
  chmod +x "$T/bin/omp"
  local old_path="$PATH" output omp_calls=""
  export PATH="$T/bin:$PATH" PROFILE_VIA=gateway
  local -a GATEWAY_ENV=()
  _run_gateway_env omp omp-agent
  output="$(bash -c "env ${GATEWAY_ENV[*]} sh -c 'printf \"%s|%s\" \"\$OMP_GATEWAY_TOKEN\" \"\$CEL_SESSION_ID\"'")"
  [ ! -f "$T/omp.log" ] || omp_calls="$(cat "$T/omp.log")"
  PATH="$old_path"
  unset PROFILE_VIA CEL_GATEWAY_STATE
  rm -rf "$T"
  assert_eq "$output" "omp-gw-test-value|omp-agent"
  assert_eq "$omp_calls" ""
}

test_run_omp_solo_agent_via_gateway_uses_the_prefixed_model_and_keeps_thinking() {
  _ws_omp_gateway "me@personal.invalid"
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --profile ompgw --dry-run 2>&1)"
  assert_contains "$out" "--model celgw/omp/claude-opus-5-5"
  assert_contains "$out" "--thinking low"
  assert_contains "$out" "OMP_GATEWAY_TOKEN=****"
  ! printf '%s' "$out" | grep -q 'auth-gateway' || { echo "omp launch still uses the broker token"; _ws_omp_gateway_clean; return 1; }
  ! printf '%s' "$out" | grep -q 'ompgw-claude' || { echo "omp launch still rewrites to ompgw-claude"; _ws_omp_gateway_clean; return 1; }
  # A dry run is a preview: no models.yml for a launch that never happened.
  [ ! -e "$GWT/omp/models.yml" ] || { echo "dry run wrote models.yml"; _ws_omp_gateway_clean; return 1; }
  _ws_omp_gateway_clean
}

# The omp launch pins omp's own agent dir whatever the pane carries, and
# reads the real key file.
test_run_omp_gateway_env_pins_the_omp_agent_dir() {
  _ws_omp_gateway "me@personal.invalid"
  export PROFILE_VIA=gateway
  local -a GATEWAY_ENV=()
  _run_profile_gateway_setup omp omp-agent 1 0
  local line; line="$(_run_launch_env solo "$T" /r.md "" omp)"
  local out; out="$(PI_CODING_AGENT_DIR=/elsewhere/pi CEL_PI_AGENT_DIR=/elsewhere/pi bash -c "$line sh -c 'printf \"%s|%s\" \"\$PI_CODING_AGENT_DIR\" \"\$OMP_GATEWAY_TOKEN\"'")"
  unset PROFILE_VIA
  assert_eq "$out" "$GWT/omp|omp-gw-test-value"
  _ws_omp_gateway_clean
}

# No configured exclusion is a VETO, not a widened pool.
test_run_omp_solo_agent_via_gateway_is_vetoed_without_an_exclusion() {
  _ws_omp_gateway
  ( cd "$T" && assert_fails _cmd_run_in_subshell orchestrator --repo widget --profile ompgw --dry-run )
  _ws_omp_gateway_clean
}

# An excluded account carrying the omp prefix is in omp's pool right now.
test_run_omp_solo_agent_via_gateway_is_vetoed_when_personal_is_prefixed() {
  _ws_omp_gateway "me@personal.invalid"
  printf '{"type":"claude","email":"me@personal.invalid","prefix":"omp"}' >"$GWT/state/auth/claude-11111111-me@personal.invalid.json"
  local out; out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --profile ompgw --dry-run 2>&1)" && { echo "launched with personal in the pool"; _ws_omp_gateway_clean; return 1; }
  assert_contains "$out" "cel gateway omp-scope"
  _ws_omp_gateway_clean
}

# A model the gateway does not publish under the omp prefix is refused by
# name - never swapped for another model.
test_run_omp_solo_agent_via_gateway_is_vetoed_when_the_prefixed_model_is_missing() {
  _ws_omp_gateway "me@personal.invalid"
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"omp/claude-sonnet-4-6"}]}' ;;
esac
EOS
  local out; out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --profile ompgw --dry-run 2>&1)" && { echo "launched without the model"; _ws_omp_gateway_clean; return 1; }
  assert_contains "$out" "omp/claude-opus-5-5"
  _ws_omp_gateway_clean
}

# A dry run is a PREVIEW. models.json is the owner's file and writing it for a
# launch that never happened is a side effect nobody asked for.
test_run_solo_agent_via_gateway_writes_no_models_json_on_a_dry_run() {
  _ws_gateway
  export CEL_PI_AGENT_DIR="$GWT/pi"
  ( cd "$T" && cmd_run orchestrator --repo widget --profile gw --dry-run >/dev/null 2>&1 )
  [ ! -e "$GWT/pi/models.json" ] || { echo "a dry run wrote models.json"; unset CEL_PI_AGENT_DIR; _ws_gateway_clean; return 1; }
  unset CEL_PI_AGENT_DIR
  _ws_gateway_clean
}

# Gateway down means every account behind it is unreachable, and a pane that
# starts against a dead provider looks exactly like an agent thinking hard.
test_run_solo_agent_via_gateway_dies_when_the_gateway_is_down() {
  _ws_gateway
  ( cd "$T" && GW_STUB_DOWN=1 assert_fails _cmd_run_in_subshell orchestrator --repo widget --profile gw --dry-run )
  _ws_gateway_clean
}

# THE LAUNCHER MARKS ITS CHILDREN. A runtime that rewrites its own argv (pi
# sets process.title) leaves `cel gc` nothing to recognise in /proc/<pid>/cmdline,
# so ownership travels in the environment instead, where exec fixes it for the
# life of the process. `herdr agent start` has no --env option, so the three
# variables are typed as an `env K=V ...` PREFIX to the launch line - set for
# that command only, never exported into the pane's shell for good.
test_run_solo_agent_launch_carries_role_rolefile_and_workspace() {
  _ws; local out; out="$(cd "$T" && cmd_run solo --product widget --dry-run)"
  assert_contains "$out" "CEL_ROLE=solo"
  assert_contains "$out" "CEL_ROLE_FILE=$T/.cel/role-orchestrator.md"
  assert_contains "$out" "CEL_WORKSPACE=$T"
  rm -rf "$T"
}

test_run_orchestrator_is_marked_too() {
  _ws
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run)"
  assert_contains "$out" "CEL_ROLE=solo"
  assert_contains "$out" "CEL_ROLE_FILE=$T/.cel/role-orchestrator.md"
  rm -rf "$T"
}

# The values are a role name and two paths - nothing here is a secret, and the
# preview is worthless if it hides what the pane will actually carry.
test_run_dry_run_shows_the_prefix_ahead_of_the_agent_command() {
  _ws; local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run)"
  assert_contains "$out" "env CEL_ROLE=solo"
  rm -rf "$T"
}

test_run_orchestrator_refuses_a_duplicate_over_a_live_agent() {
  _ws; _run_stub_roster "$T/repos/widget" widget-orch
  ( cd "$T" && assert_fails _cmd_run_in_subshell orchestrator --repo widget --dry-run )
  rm -rf "$T"
}

test_run_orchestrator_refuses_over_an_unnamed_live_agent_too() {
  _ws; _run_stub_roster "$T/repos/widget" -
  ( cd "$T" && assert_fails _cmd_run_in_subshell orchestrator --repo widget --dry-run )
  rm -rf "$T"
}

test_run_orchestrator_force_starts_anyway() {
  _ws; _run_stub_roster "$T/repos/widget" -
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run --force)"
  assert_contains "$out" "agent start widget-orch"
  rm -rf "$T"
}

# A live agent somewhere else is not this product's orchestrator.
test_run_orchestrator_ignores_a_live_agent_in_another_cwd() {
  _ws; _run_stub_roster "$T/elsewhere" -
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run)"
  assert_contains "$out" "agent start widget-orch"
  rm -rf "$T"
}

test_run_refuses_a_product_whose_home_is_another_login() {
  _ws_home jo
  local role out
  for role in orchestrator solo; do
    out="$(cd "$T" && _cmd_run_in_subshell "$role" --product bundle --dry-run 2>&1)" \
      && { echo "cel agent start $role started sam's product on jo's login: $out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "cel agent start: bundle runs on sam's login (products[].home: sam); this login is jo - ask sam, or pass --force" \
      || { rm -rf "$T"; return 1; }
  done
  out="$(cd "$T" && _cmd_run_in_subshell solo --product bundle --lane ui --dry-run 2>&1)" \
    && { echo "a lane started on the wrong login: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "this login is jo - ask sam, or pass --force"
  # --repo resolves to the product, and is refused the same way
  out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --dry-run 2>&1)" \
    && { echo "--repo routed around the home: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "products[].home: sam"
  # an implicit product with no home is untouched
  out="$(cd "$T" && cmd_run orchestrator --repo lone --dry-run 2>/dev/null)"
  assert_contains "$out" "agent start lone-orch"
  rm -rf "$T"
}

test_run_refuses_a_homed_product_on_a_login_with_no_me() {
  _ws_home -
  local out
  out="$(cd "$T" && _cmd_run_in_subshell solo --product bundle --dry-run 2>&1)" \
    && { echo "a login with no me: started a homed product: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "bundle runs on sam's login (products[].home: sam)"
  assert_contains "$out" "or pass --force"
  rm -rf "$T"
}

# A me: committed to workspace.yaml names nobody's login - not with no local
# file, not beside a local file without me:, and not when the local file
# fails the merge and the merged view falls back to workspace.yaml alone.
test_run_a_committed_me_never_makes_this_the_home_login() {
  _ws_home -
  printf 'me: sam\n' >> "$T/workspace.yaml"
  local local_file out
  for local_file in - 'role_profiles: { solo: x }' 'role_profiles: []'; do
    rm -f "$T/workspace.local.yaml"
    [ "$local_file" = - ] || printf '%s\n' "$local_file" > "$T/workspace.local.yaml"
    out="$(cd "$T" && _cmd_run_in_subshell solo --product bundle --dry-run 2>&1)" \
      && { echo "a committed me: started sam's product ($local_file): $out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "this login names no person" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

test_run_force_and_the_home_login_start_a_homed_product() {
  _ws_home jo
  local out
  out="$(cd "$T" && cmd_run solo --product bundle --dry-run --force 2>/dev/null)"
  assert_contains "$out" "agent start bundle-orch"
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run --force 2>/dev/null)"
  assert_contains "$out" "agent start bundle-ui"
  printf 'me: sam\n' > "$T/workspace.local.yaml"
  out="$(cd "$T" && cmd_run solo --product bundle --dry-run 2>/dev/null)"
  assert_contains "$out" "agent start bundle-orch"
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run 2>/dev/null)"
  assert_contains "$out" "agent start bundle-ui"
  rm -rf "$T"
}

# With no people:, home: or me: anywhere, every login starts every product as
# before - a me: alone changes nothing either.
test_run_without_home_keys_is_unchanged() {
  _ws_solo bundle
  local out
  out="$(cd "$T" && cmd_run solo --product bundle --dry-run 2>/dev/null)"
  assert_contains "$out" "agent start bundle-orch"
  printf 'me: jo\n' > "$T/workspace.local.yaml"
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run 2>/dev/null)"
  assert_contains "$out" "agent start bundle-ui"
  rm -rf "$T"
}

test_launch_env_without_github_block_is_unchanged() {
  _ws
  assert_eq "$(CEL_CARGO_JOBS=3 _run_launch_env solo "$T" /r.md)" "env CEL_ROLE=solo CEL_WORKSPACE=$T CEL_ROLE_FILE=/r.md $(_run_launch_path) "
  rm -rf "$T"
}

# THE AGENT'S PATH IS THE PLANE'S WHOEVER LAUNCHES IT (2026-11-16: the steward,
# a systemd unit that never read the owner's rc, resumed agents with no
# $CEL_ROOT/bin and `cel` was not found). The launch line a Herdr pane types,
# run by a shell whose PATH lacks the plane's directories and repeats others:
# $CEL_ROOT/bin and its Linear bin lead, the caller's own follow in order,
# every directory `cel shellenv` adds is there, and each appears once.
test_launch_line_puts_the_plane_on_path_first_whatever_the_callers_path() {
  _ws
  mkdir -p "$T/a" "$T/b"
  local got want d dup
  got="$(PATH="$T/a:/usr/bin:$T/b:/bin:$T/a" /bin/bash -c "$(_run_launch_env solo "$T" /r.md)"' /bin/bash -c '"'"'printf %s "$PATH"'"'")"
  assert_eq "$(cut -d: -f1-2 <<<"$got")" "$CEL_ROOT/bin:$CEL_ROOT/core/skills/linear/bin"
  # every directory a login shell's `cel shellenv` puts on PATH (from /, in no
  # workspace, so its `cel ws env` hook adds nothing)
  want="$(cd / && PATH=/usr/bin:/bin /bin/bash -c 'eval "$1"; printf %s "$PATH"' _ "$("$CEL_ROOT/bin/cel" shellenv)")"
  for d in ${want//:/ } "$HOME/.local/bin"; do
    case ":$got:" in *":$d:"*) ;; *) echo "missing $d from the agent's PATH: $got"; rm -rf "$T"; return 1 ;; esac
  done
  assert_contains ":$got:" ":$T/a:/usr/bin:$T/b:/bin:"
  dup="$(tr : '\n' <<<"$got" | sort | uniq -d)"
  [ -z "$dup" ] || { echo "duplicated on the agent's PATH: $dup"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE CALLER'S PRECEDENCE STANDS: a directory ahead of ~/.local/bin (a pinned
# toolchain, a workspace PATH, a fake) stays ahead of it, so a runtime the line
# names bare is still the caller's; ~/.local/bin and mise shims are appended
# only when the caller's PATH lacks them, and never moved when it has them.
test_launch_line_keeps_a_callers_directory_ahead_of_local_bin() {
  _ws
  mkdir -p "$T/pinned"
  local got
  got="$(PATH="$T/pinned:$HOME/.local/bin:/usr/bin:/bin" /bin/bash -c "$(_run_launch_env solo "$T" /r.md)"' /bin/bash -c '"'"'printf %s "$PATH"'"'")"
  assert_contains ":$got:" ":$T/pinned:$HOME/.local/bin:/usr/bin:/bin:" || { rm -rf "$T"; return 1; }
  got="$(PATH="$T/pinned:/usr/bin:/bin" /bin/bash -c "$(_run_launch_env solo "$T" /r.md)"' /bin/bash -c '"'"'printf %s "$PATH"'"'")"
  assert_eq "${got##*:}" "$HOME/.local/bin" || { rm -rf "$T"; return 1; }
  assert_contains ":$got:" ":$T/pinned:/usr/bin:/bin:" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A CEL_ROOT or HOME with a space in it is one directory, quoted through the
# typed line and the step's own splitting (on ':' only).
test_launch_line_handles_a_cel_root_and_home_with_spaces() {
  local d; d="$(mktemp -d)"
  mkdir -p "$d/plane root/bin" "$d/my home/.local/share/mise/shims"
  local line got
  line="$(CEL_ROOT="$d/plane root" HOME="$d/my home" _run_launch_path)"
  got="$(PATH="/usr/bin:/bin" /bin/bash -c "env $line"' /bin/bash -c '"'"'printf %s "$PATH"'"'")"
  assert_eq "$got" "$d/plane root/bin:$d/plane root/core/skills/linear/bin:/usr/bin:/bin:$d/my home/.local/share/mise/shims:$d/my home/.local/bin" \
    || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}

test_launch_refuses_when_the_declared_user_is_not_logged_in() {
  _ws_gh_acct acct-z
  local out; out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --dry-run 2>&1)" && {
    echo "launched as an account that is not logged in"; rm -rf "$T"; return 1; }
  assert_contains "$out" "gh auth login"
  rm -rf "$T"
}

test_run_provider_key_env_names_only_a_direct_keyed_provider() {
  assert_eq "$(_run_provider_key_env openrouter/deepseek/deepseek-v4-flash "")" OPENROUTER_API_KEY
  assert_eq "$(_run_provider_key_env deepseek/deepseek-chat "")" DEEPSEEK_API_KEY
  assert_eq "$(_run_provider_key_env openrouter/deepseek/deepseek-v4-flash gateway)" ""
  assert_eq "$(_run_provider_key_env openai-codex/gpt-5.5 "")" ""
  assert_eq "$(_run_provider_key_env sonnet "")" ""
  assert_eq "$(_run_provider_key_env "" "")" ""
}

test_run_labels_the_solo_pane() {
  _ws; _label_herdr
  ( cd "$T" && cmd_run orchestrator --repo widget ) >/dev/null 2>&1; _label_check "widget solo"
  rm -rf "$T"
}

test_run_labels_the_reviewer_pane() {
  _ws_pr_fixture; _label_herdr
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null 2>&1
  _label_check "review · widget #12" keep-tab
  reviewer_checkout_release widget 12
  rm -rf "$T"
}

test_run_failed_rename_still_launches() {
  _ws; _label_herdr
  local out; out="$( cd "$T" && FAIL_RENAME=1 cmd_run orchestrator --repo widget 2>&1 )" || { echo "launch failed: $out"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-orch"
  rm -rf "$T"
}

# A spent Claude budget answers 429 with retry-after-ms around 5.5M,
# and omp's default retry.maxDelayMs (300000) refuses that wait, stopping the
# orchestrator's turn until a human types. The product agents on omp carry a
# --config overlay raising it past a 5h reset.
test_run_omp_orchestrators_wait_out_a_spent_budget() {
  _ws; printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
  local out ov="$CEL_ROOT/core/omp-orchestrator.yml"
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--config=$ov"
  # and the overlay itself holds at least six hours
  assert_eq "$(yq -r '.retry.maxDelayMs >= 21600000' "$ov")" true
  rm -rf "$T"
}

test_launch_waits_for_a_slow_shell_then_types_the_prefix_exactly_once() {
  _ws_pr_fixture; export PF_BUSY_GETS=6
  _pf_reviewer
  assert_eq "$rc" 0
  assert_eq "$(_pf_calls 'pane send-text')" 1
  assert_eq "$(_pf_calls 'agent start')" 1
  # every probe before the text was typed, and at least BUSY + STABLE of them
  local typed_at; typed_at="$(grep -n '^pane send-text' "$HERDR_LOG" | cut -d: -f1)"
  local before; before="$(head -n "$typed_at" "$HERDR_LOG" | grep -c '^pane get w1:p9 *$' || true)"
  [ "$before" -ge 9 ] || { echo "typed after only $before readiness probes"; _pf_clean; return 1; }
  assert_eq "$(reviewers_find "$T" widget 12 | jq -r .pane)" w1:p9
  unset PF_BUSY_GETS; _pf_clean
}

test_launch_ready_pane_carries_role_and_inbox_environment() {
  _ws_pr_fixture
  local typed=""
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") typed="$4" ;;
      "agent start") printf '%s' "$typed" > "$T/typed" ;;
    esac
  }
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  local t; t="$(cat "$T/typed")"
  assert_contains "$t" "CEL_ROLE=reviewer"
  assert_contains "$t" "CEL_WORKSPACE=$T"
  assert_contains "$t" "CEL_INBOX_ME=widget-pr-12-review"
  assert_contains "$t" "OMP_GATEWAY_TOKEN="
  _pf_clean
}

test_launch_past_the_deadline_types_nothing_starts_nothing_records_nothing() {
  _ws_pr_fixture; export PF_ALWAYS=busy CEL_PANE_READY_MS=150
  _pf_reviewer
  [ "$rc" -ne 0 ] || { echo "launch succeeded on a pane whose shell never came up"; _pf_clean; return 1; }
  assert_contains "$out" "shell does not own the foreground"
  case "$out" in *reviewer-test-api-key*) echo "the gateway key leaked"; _pf_clean; return 1;; esac
  _pf_no_launch
  unset PF_ALWAYS; export CEL_PANE_READY_MS=3000; _pf_clean
}

test_launch_refuses_a_pane_an_agent_already_occupies() {
  _ws_pr_fixture; export PF_ALWAYS=agent CEL_PANE_READY_MS=100
  _pf_reviewer
  [ "$rc" -ne 0 ] || { echo "launch went ahead over a live agent"; _pf_clean; return 1; }
  assert_contains "$out" "an agent already runs in it"
  _pf_no_launch
  unset PF_ALWAYS; export CEL_PANE_READY_MS=3000; _pf_clean
}

test_launch_fails_closed_when_herdr_cannot_describe_the_pane() {
  _ws_pr_fixture; export PF_ALWAYS=blind CEL_PANE_READY_MS=100
  _pf_reviewer
  [ "$rc" -ne 0 ] || { echo "launch went ahead on a pane herdr could not describe"; _pf_clean; return 1; }
  _pf_no_launch
  unset PF_ALWAYS; export CEL_PANE_READY_MS=3000; _pf_clean
}

test_launch_refuses_when_the_pane_changes_owner_while_waiting() {
  _ws_pr_fixture; export PF_BUSY_GETS=50 PF_SWAP_TERMINAL_AT=3
  _pf_reviewer
  [ "$rc" -ne 0 ] || { echo "launch went ahead after the terminal was replaced"; _pf_clean; return 1; }
  assert_contains "$out" "changed owner"
  _pf_no_launch
  unset PF_BUSY_GETS PF_SWAP_TERMINAL_AT; _pf_clean
}

test_launch_refuses_to_start_when_the_shell_changes_after_the_prefix_is_typed() {
  _ws_pr_fixture; export PF_SWAP_SHELL_ON_SEND=1
  _pf_reviewer
  [ "$rc" -ne 0 ] || { echo "launch succeeded after the shell was replaced"; _pf_clean; return 1; }
  assert_contains "$out" "changed after the launch line was typed"
  assert_eq "$(_pf_calls 'pane send-text')" 1
  assert_eq "$(_pf_calls 'agent start')" 0
  assert_eq "$(_pf_calls 'pane send-keys')" 0
  assert_fails reviewers_find "$T" widget 12
  case "$out" in *reviewer-test-api-key*) echo "the gateway key leaked"; _pf_clean; return 1;; esac
  unset PF_SWAP_SHELL_ON_SEND; _pf_clean
}

# herdr's own prompt predicate also requires the foreground process GROUP to be
# the shell's; a pane that does not report it cannot be proven ready.
test_launch_refuses_a_pane_that_reports_no_foreground_process_group() {
  _ws_pr_fixture; export PF_NO_PGID=1 CEL_PANE_READY_MS=100
  _pf_reviewer
  [ "$rc" -ne 0 ] || { echo "launch went ahead without a foreground group"; _pf_clean; return 1; }
  _pf_no_launch
  unset PF_NO_PGID; export CEL_PANE_READY_MS=3000; _pf_clean
}

test_run_native_omp_start_still_gets_gateway_credentials_for_later_switch() {
  _ws_gateway
  cat >>"$T/workspace.yaml" <<'YAML'
  codexomp: { runtime: omp, model: openai-codex/gpt-6.1-sol, thinking: low }
YAML
  export CEL_OMP_AGENT_DIR="$GWT/omp"
  printf 'omp-native-key\n' >"$GWT/state/api-key"
  _omp_native_auth_stub "$GWT"
  local out; out="$(_omp_native_launch_probe)"
  kill "$STUB_PID" 2>/dev/null; wait "$STUB_PID" 2>/dev/null || true
  unset CEL_OMP_AGENT_DIR
  _ws_gateway_clean
  assert_contains "$out" "200|"
  assert_contains "$out" "|widget-orch|"
  assert_contains "$out" "/omp"
}

test_run_native_omp_start_without_a_gateway_still_launches_without_credentials() {
  _ws_gateway
  cat >>"$T/workspace.yaml" <<'YAML'
  codexomp: { runtime: omp, model: openai-codex/gpt-6.1-sol, thinking: low }
YAML
  : >"$CEL_CONFIG_FILE"   # no gateway configured on this box
  rm -f "$GWT/state/api-key"
  local -a GATEWAY_ENV=(stale)
  local PROFILE_VIA=""
  _run_profile_gateway_setup omp omp-agent 1 1 || { _ws_gateway_clean; return 1; }
  local n="${#GATEWAY_ENV[@]}"
  _ws_gateway_clean
  assert_eq "$n" "0"
}

test_run_native_omp_start_with_an_empty_key_file_launches_without_credentials() {
  _ws_gateway
  : >"$GWT/state/api-key"
  local -a GATEWAY_ENV=()
  local PROFILE_VIA=""
  _run_profile_gateway_setup omp omp-agent 1 1 || { _ws_gateway_clean; return 1; }
  local n="${#GATEWAY_ENV[@]}"
  _ws_gateway_clean
  assert_eq "$n" "0"
}

test_run_native_pi_start_gets_no_gateway_credentials() {
  _ws_gateway
  printf 'k\n' >"$GWT/state/api-key"
  local -a GATEWAY_ENV=()
  local PROFILE_VIA=""
  _run_profile_gateway_setup pi pi-agent 1 1
  local n="${#GATEWAY_ENV[@]}"
  _ws_gateway_clean
  assert_eq "$n" "0"
}

test_run_required_gateway_with_missing_key_still_refuses() {
  _ws_gateway
  rm -f "$GWT/state/api-key"
  local PROFILE_VIA=gateway
  ( _run_profile_gateway_setup omp omp-agent 1 0 ) >/dev/null 2>&1 && { _ws_gateway_clean; echo "required gateway launched without a key"; return 1; }
  _ws_gateway_clean
}

# A lane comes back on the profile it was launched with when restarted
# without one.
test_run_solo_lane_restart_keeps_its_launch_profile() {
  _ws_solo bundle
  mkdir -p "$T/.cel/solo/bundle/lane-ui"; printf 'mylaneprof\n' > "$T/.cel/solo/bundle/lane-ui/launch-profile"
  profile_resolve() { PROFILE_RUNTIME=claude; PROFILE_MODEL=picked-$2; PROFILE_THINKING=low; }
  local out; out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run 2>/dev/null)"
  assert_contains "$out" "picked-mylaneprof"
  rm -rf "$T"
}

# Only an explicit, resolvable --profile is remembered; a dry run, a vetoed
# profile and the workspace default write nothing.
test_run_solo_lane_remembers_only_an_explicit_resolved_profile() {
  _ws_solo bundle
  local f="$T/.cel/solo/bundle/lane-ui/launch-profile"
  _run_agent_start() { :; }; _run_mark_launch() { :; }; pane_label_set() { :; }; tab_label_set() { :; }
  herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
  profile_resolve() { PROFILE_RUNTIME=claude; PROFILE_MODEL=m-$2; PROFILE_THINKING=low; [ "$2" != bad ] || PROFILE_VETO=vetoed; }
  ( cd "$T" && cmd_run solo --product bundle --lane ui --profile p1 --dry-run ) >/dev/null 2>&1
  [ ! -e "$f" ] || { echo "dry run wrote the profile"; rm -rf "$T"; return 1; }
  ( cd "$T" && cmd_run solo --product bundle --lane ui ) >/dev/null 2>&1
  [ ! -e "$f" ] || { echo "the workspace default was pinned: $(cat "$f")"; rm -rf "$T"; return 1; }
  ( cd "$T" && cmd_run solo --product bundle --lane ui --profile p1 ) >/dev/null 2>&1
  assert_eq "$(cat "$f" 2>/dev/null)" p1
  ( cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane ui --profile bad ) >/dev/null 2>&1
  assert_eq "$(cat "$f")" p1
  ( cd "$T" && cmd_run solo --product bundle --lane ui --profile p2 ) >/dev/null 2>&1
  assert_eq "$(cat "$f")" p2
  rm -rf "$T"
}

test_run_solo_lane_keeps_explicit_model_but_not_workspace_defaults() {
  _lane_model_setup
  local f="$T/.cel/solo/bundle/lane-ui/launch-model" out
  (cd "$T" && cmd_run solo --product bundle --lane ui --model claude-sonnet-5-5) >/dev/null 2>&1
  assert_eq "$(jq -r '.runtime + ":" + .model' "$f")" 'claude:claude-sonnet-5-5'
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --restart --dry-run 2>&1)"
  assert_contains "$out" '--model claude-sonnet-5-5'
  assert_contains "$out" '--kind claude'
  (cd "$T" && cmd_run solo --product bundle --lane ui --profile replacement) >/dev/null 2>&1
  [ ! -e "$f" ] || { echo 'new explicit profile kept the old model'; return 1; }
  assert_eq "$(cat "$T/.cel/solo/bundle/lane-ui/launch-profile")" replacement
  (cd "$T" && cmd_run solo --product bundle --lane ui --profile replacement --model claude-sonnet-5-5) >/dev/null 2>&1
  assert_eq "$(jq -r .model "$f")" claude-sonnet-5-5
  rm -rf "$T"
}

test_run_solo_lane_invalid_dry_and_failed_launch_do_not_replace_choices() {
  _lane_model_setup
  local f="$T/.cel/solo/bundle/lane-ui/launch-model" before
  _run_lane_choices_commit "$T/.cel/solo/bundle/lane-ui" '' claude-sonnet-5-5 claude 0
  before="$(cat "$f")"
  (cd "$T" && cmd_run solo --product bundle --lane ui --model claude-opus-5-5 --dry-run) >/dev/null 2>&1
  assert_eq "$(cat "$f")" "$before"
  (cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane ui --model not-a-claude-model) >/dev/null 2>&1
  assert_eq "$(cat "$f")" "$before"
  (cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane ui --profile bad) >/dev/null 2>&1
  assert_eq "$(cat "$f")" "$before"
  _run_agent_start() { return 9; }
  (cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane ui --profile replacement --model claude-opus-5-5) >/dev/null 2>&1
  assert_eq "$(cat "$f")" "$before"
  assert_eq "$(cat "$T/.cel/solo/bundle/lane-ui/launch-profile")" claude-lane
  _run_restart_in_place() { return 9; }
  _run_resume_resolve() { RESUME_SESSION=''; RESTART_PANE=rex/session/block; }
  (cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane ui --restart --model claude-opus-5-5) >/dev/null 2>&1
  assert_eq "$(cat "$f")" "$before"
  rm -rf "$T"
}

test_run_solo_lane_bare_rex_restart_keeps_native_runtime_and_model() {
  _lane_model_setup
  local out
  _run_lane_choices_commit "$T/.cel/solo/bundle/lane-ui" '' claude-sonnet-5-5 claude 0
  _run_resume_resolve() { RESUME_SESSION=6b90062c-f7b9-4cf4-859c-6bba6e90df1d; RESTART_PANE=rex/session/block; }
  _run_restart_in_place() {
    printf '%s %s %s\n' "$2" "$9" "${AGENT_ARGS[*]}"
  }
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --restart --dry-run 2>&1)"
  assert_contains "$out" 'rex/session/block claude'
  assert_contains "$out" '--model claude-sonnet-5-5'
  rm -rf "$T"
}

# A LANE'S REX RELAUNCH LINE NAMES ITS PROFILE: the one named at launch, or,
# launched without one, the one the lane remembers - so the line a Rex
# restore runs, and the steward's fix for an agent in a sandbox, says what it
# runs on. Naming the profile the lane already keeps is no new choice: a
# model the lane remembers (a live switch, --remember-current-model) stands.
# A workspace default is never pinned in it.
test_run_solo_lane_rex_relaunch_line_names_its_profile() {
  _lane_model_setup
  local cwd="$T/.cel/solo/bundle/lane-ui" out
  _rex_preflight() { :; }
  _rex_launch() { printf 'relaunch=%s\nargs=%s\n' "$_REX_RELAUNCH" "${*:6}"; }
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --session-backend rex --profile claude-lane 2>&1)"
  assert_contains "$out" '"--lane","ui","--workspace","'"$(ws_name "$T")"'","--session-backend","rex","--profile","claude-lane"]' || { rm -rf "$T"; return 1; }
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --session-backend rex 2>&1)"
  assert_contains "$out" '"--profile","claude-lane"]' || { rm -rf "$T"; return 1; }
  # Its remembered model survives the line naming the same profile...
  _run_lane_choices_commit "$cwd" '' claude-sonnet-5-5 claude 0
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --session-backend rex --profile claude-lane 2>&1)"
  assert_contains "$out" '--model claude-sonnet-5-5' || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r .model "$cwd/launch-model" 2>/dev/null)" claude-sonnet-5-5 || { rm -rf "$T"; return 1; }
  case "$out" in *'"--model"'*) echo "the lane's model was pinned in its line: $out"; rm -rf "$T"; return 1 ;; esac
  # ...and a lane on the workspace default names no profile.
  rm -f "$cwd/launch-profile" "$cwd/launch-model"
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --session-backend rex 2>&1)"
  assert_contains "$out" 'relaunch=["agent","start","solo"' || { echo "$out"; rm -rf "$T"; return 1; }
  case "$out" in *'"--profile"'*) echo "a workspace default was pinned: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}

# A NEW PROFILE ON THE SAME RUNTIME RESUMES: a pi lane restarted onto another
# pi profile (here one with tools: [+codemode]) comes back in its own pane on
# its own session, with the new profile's flags - only a runtime switch
# starts fresh (_run_resume_foreign).
test_run_solo_lane_pi_profile_change_resumes_with_the_new_tools() {
  _ws_solo bundle
  printf 'worker_profiles:\n  plain-pi: { runtime: pi, model: some-model }\n  pi-cm: { runtime: pi, model: some-model, thinking: medium, tools: [+codemode] }\n' \
    > "$T/workspace.local.yaml"
  mkdir -p "$T/.cel/solo/bundle/lane-ui"
  printf 'plain-pi\n' > "$T/.cel/solo/bundle/lane-ui/launch-profile"
  _run_orch_agent() { printf 'bundle-ui\tw9:p1\tidle\t/s/lane.jsonl\tpi\n'; }
  local out
  out="$(have() { return 0; }; cd "$T" && CEL_PROC_ROOT="$(mktemp -d)" cmd_run solo --product bundle --lane ui --profile pi-cm --restart --dry-run 2>&1)" \
    || { printf 'restart refused: %s\n' "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "agent start bundle-ui --kind pi --pane w9:p1" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "--session /s/lane.jsonl" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "--tools +codemode --model some-model --thinking medium" || { rm -rf "$T"; return 1; }
  case "$out" in *"starting fresh"*) echo "a same-runtime profile change started fresh: $out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}

test_run_solo_lane_remember_current_model_is_bounded_and_never_launches() {
  _lane_model_setup
  local cwd="$T/.cel/solo/bundle/lane-ui" out pid="${BASHPID:-$$}" start
  export CEL_REX_STATE="$T/rex"
  mkdir -p "$CEL_REX_STATE" "$T/proc/$pid"
  start="$(_rex_pid_start "$pid")"
  jq -n --arg cwd "$cwd" --argjson pid "$pid" --arg start "$start" \
    '{name:"bundle-ui",agent:"claude",role:"solo",backend:"rex",cwd:$cwd,pid:$pid,pid_start:$start}' > "$CEL_REX_STATE/bundle-ui.json"
  printf 'claude\0--model\0claude-sonnet-5-5\0' > "$T/proc/$pid/cmdline"
  _run_proc_root() { printf '%s/proc' "$T"; }
  _run_agent_start() { echo 'must not launch' >&2; return 1; }
  _run_live_agent_in_cwd() { echo 'must not inspect Herdr' >&2; return 1; }
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --model claude-sonnet-5-5 --remember-current-model "$pid" --dry-run)"
  assert_contains "$out" 'no restart'
  [ ! -e "$cwd/launch-model" ] || return 1
  (cd "$T" && cmd_run solo --product bundle --lane ui --model claude-sonnet-5-5 --remember-current-model "$pid") >/dev/null
  assert_eq "$(jq -r .model "$cwd/launch-model")" claude-sonnet-5-5
  (cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane ui --model claude-opus-5-5 --remember-current-model "$pid") >/dev/null 2>&1
  assert_eq "$(jq -r .model "$cwd/launch-model")" claude-sonnet-5-5
  (cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane ui --model claude-sonnet-5-5 --remember-current-model "$pid" --restart) >/dev/null 2>&1
  unset CEL_REX_STATE
  rm -rf "$T"
}

test_run_solo_lane_claude_pretrusts_only_its_directory_before_start() {
  _lane_model_setup; _lane_claude_config
  local f="$CLAUDE_CONFIG_DIR/.claude.json" d
  printf '%s\n' '{"numStartups":7,"firstStartTime":12345678901234567890,"projects":{"/elsewhere":{"allowedTools":["Bash"],"hasTrustDialogAccepted":false}},"userID":"u-1"}' > "$f"
  chmod 600 "$f"
  _run_agent_start() { jq -c .projects "$CLAUDE_CONFIG_DIR/.claude.json" > "$T/projects-at-start"; }
  (cd "$T" && cmd_run solo --product bundle --lane ui) >/dev/null 2>&1 || { echo 'the lane did not launch'; return 1; }
  [ -s "$T/projects-at-start" ] || { echo 'the agent was never started'; return 1; }
  while IFS= read -r d; do
    assert_eq "$(jq -r --arg d "$d" '.[$d].hasTrustDialogAccepted' "$T/projects-at-start")" true
  done < <(_lane_dirs)
  # that directory and nothing else: not its parents, not the workspace
  assert_eq "$(jq -r '.projects | keys | length' "$f")" "$(( $(_lane_dirs | wc -l) + 1 ))"
  assert_eq "$(jq -c '.projects["/elsewhere"]' "$f")" '{"allowedTools":["Bash"],"hasTrustDialogAccepted":false}'
  assert_eq "$(jq -c 'del(.projects)' "$f")" '{"numStartups":7,"firstStartTime":12345678901234567890,"userID":"u-1"}'
  assert_eq "$(stat -c %a "$f")" 600
  # replaced by rename: no temporary file or lock left beside it
  assert_eq "$(ls -A "$CLAUDE_CONFIG_DIR")" .claude.json
  rm -rf "$T"
}

# An entry Claude Code already keeps for the directory keeps its other fields;
# a second launch over an already trusted lane does not rewrite the file.
test_run_solo_lane_claude_trust_keeps_an_existing_entry_and_is_idempotent() {
  _lane_model_setup; _lane_claude_config
  local f="$CLAUDE_CONFIG_DIR/.claude.json" d before
  mkdir -p "$T/.cel/solo/bundle/lane-ui"
  d="$(cd "$T/.cel/solo/bundle/lane-ui" && pwd -P)"
  jq -n --arg d "$d" '{projects: {($d): {lastSessionId: "s-1", hasTrustDialogAccepted: false}}}' > "$f"
  (cd "$T" && cmd_run solo --product bundle --lane ui) >/dev/null 2>&1 || { echo 'the lane did not launch'; return 1; }
  assert_eq "$(jq -c --arg d "$d" '.projects[$d]' "$f")" '{"lastSessionId":"s-1","hasTrustDialogAccepted":true}'
  before="$(stat -c %i "$f")"
  (cd "$T" && cmd_run solo --product bundle --lane ui --restart) >/dev/null 2>&1
  assert_eq "$(stat -c %i "$f")" "$before"
  rm -rf "$T"
}

# Claude Code serialises its own writes of that file with the lock directory
# <file>.lock. A held lock, or a file that is not a JSON object, is never
# written over: the launch is refused before any agent starts.
test_run_solo_lane_claude_trust_refuses_a_held_lock_or_unreadable_config() {
  _lane_model_setup; _lane_claude_config
  local f="$CLAUDE_CONFIG_DIR/.claude.json"
  printf '{"userID":"u-1"}\n' > "$f"
  mkdir "$f.lock"
  _run_agent_start() { touch "$T/started"; }
  (cd "$T" && CEL_CLAUDE_LOCK_WAIT_MS=100 assert_fails _cmd_run_in_subshell solo --product bundle --lane ui) >/dev/null 2>&1
  [ ! -e "$T/started" ] || { echo 'started over a held lock'; return 1; }
  assert_eq "$(cat "$f")" '{"userID":"u-1"}'
  [ -d "$f.lock" ] || { echo "removed Claude Code's lock"; return 1; }
  rmdir "$f.lock"
  printf 'not json\n' > "$f"
  (cd "$T" && assert_fails _cmd_run_in_subshell solo --product bundle --lane ui) >/dev/null 2>&1
  [ ! -e "$T/started" ] || { echo 'started over an unreadable config'; return 1; }
  assert_eq "$(cat "$f")" 'not json'
  assert_eq "$(ls -A "$CLAUDE_CONFIG_DIR")" .claude.json
  rm -rf "$T"
}

# AND ITS GOAL REACHES IT. Mail for a Claude lane is delivered by the
# UserPromptSubmit hook, which fires only on a submitted turn - and a freshly
# started Claude session has none, so a brief sent before the first launch sat
# unread and the lane reported no goal. A fake claude here models both
# failures: it exits at the trust prompt, and it only runs the hook for a first
# prompt on its command line.
test_run_solo_lane_claude_first_turn_delivers_mail_sent_before_launch() {
  _lane_model_setup; _lane_claude_config
  export CEL_INBOX_DIR="$T/inbox" CEL_REGISTRY="$T/registry.yaml" FAKE_CLAUDE_OUT="$T/claude-out"
  mkdir -p "$CEL_INBOX_DIR"
  printf 'workspaces:\n  bundled:\n    path: %s\n' "$T" > "$CEL_REGISTRY"
  printf '%s\n' '{"id":"item-1","ts":"2026-11-02T09:00:00Z","from":"root","to":"bundle-ui","kind":"message","message":"goal: build the export page"}' > "$CEL_INBOX_DIR/bundled.jsonl"
  cat > "$T/bin/claude" <<'SH'
#!/usr/bin/env bash
prompt=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dangerously-skip-permissions) shift ;;
    --settings|--append-system-prompt-file|--model|--effort|--resume) shift 2 ;;
    -*) echo "fake claude: unknown option $1" > "$FAKE_CLAUDE_OUT"; exit 2 ;;
    *) prompt="$1"; shift ;;
  esac
done
[ "$(jq -r --arg d "$(pwd -P)" '.projects[$d].hasTrustDialogAccepted' "${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json" 2>/dev/null)" = true ] \
  || { echo 'trust prompt: No, exit' > "$FAKE_CLAUDE_OUT"; exit 1; }
[ -n "$prompt" ] || { echo 'idle: no turn was submitted' > "$FAKE_CLAUDE_OUT"; exit 0; }
{ printf 'turn: %s\n' "$prompt"; bash "$CEL_ROOT/tools/hooks/inbox-drain.sh" </dev/null; } > "$FAKE_CLAUDE_OUT"
SH
  chmod +x "$T/bin/claude"
  _run_mark_launch() { printf '%s' "$2" > "$T/prefix"; }
  _run_agent_start() {
    shift 3
    ( cd "$T/.cel/solo/bundle/lane-ui" && eval "$(cat "$T/prefix") claude \"\$@\"" )
  }
  (cd "$T" && cmd_run solo --product bundle --lane ui) >/dev/null 2>&1
  local out; out="$(cat "$FAKE_CLAUDE_OUT" 2>/dev/null)"
  assert_contains "$out" 'turn: '
  assert_contains "$out" 'goal: build the export page'
  rm -rf "$T"
}

# The first turn is for a FRESH Claude lane only: a resumed session already
# holds its goal, another runtime has its own inbox delivery, and a dry run
# writes nothing (it says what it would trust).
test_run_solo_lane_first_turn_and_trust_only_where_they_apply() {
  _lane_model_setup; _lane_claude_config
  local out
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run 2>&1)"
  [ ! -e "$CLAUDE_CONFIG_DIR/.claude.json" ] || { echo 'a dry run wrote the Claude config'; return 1; }
  assert_contains "$out" "hasTrustDialogAccepted"
  assert_contains "$out" "cel inbox read"
  _run_agent_start() { shift 3; printf '%s\n' "$@" > "$T/args"; }
  (
    _run_resume_resolve() { RESUME_SESSION=6b90062c-f7b9-4cf4-859c-6bba6e90df1d; RESTART_PANE=""; AGENT_ARGS+=(--resume "$RESUME_SESSION"); }
    cd "$T" && cmd_run solo --product bundle --lane ui
  ) >/dev/null 2>&1
  assert_eq "$(tail -1 "$T/args")" 6b90062c-f7b9-4cf4-859c-6bba6e90df1d
  rm -f "$CLAUDE_CONFIG_DIR/.claude.json" "$T/args"
  profile_resolve() { PROFILE_RUNTIME=omp; PROFILE_MODEL=some-model; PROFILE_THINKING=medium; }
  (cd "$T" && cmd_run solo --product bundle --lane ui --profile omp-lane) >/dev/null 2>&1
  [ -s "$T/args" ] || { echo 'the omp lane did not launch'; return 1; }
  [ ! -e "$CLAUDE_CONFIG_DIR/.claude.json" ] || { echo 'an omp lane wrote the Claude config'; return 1; }
  ! grep -q 'cel inbox read' "$T/args" || { echo 'an omp lane got a Claude first turn'; return 1; }
  rm -rf "$T"
}

test_run_member_refuses_without_a_launch_token() {
  _team_fixture builder
  rm -f "$TD/launch/$ALIAS.token"
  local out rc=0
  out="$(_member_run)" || rc=$?
  [ "$rc" != 0 ] || { echo "a member started without a token: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no launch token"
  ! grep -q "agent start" "$HERDR_LOG" || { echo "an agent started without a token"; rm -rf "$T"; return 1; }
  [ ! -e "$TD/wt/$ALIAS" ] || { echo "a worktree was made without a token"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_run_member_refuses_an_invalid_token_and_spends_it() {
  _team_fixture qa
  local out rc
  chmod 644 "$TD/launch/$ALIAS.token"
  rc=0; out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "mode-600"
  [ ! -e "$TD/launch/$ALIAS.token" ] || { echo "a refused token was not spent"; rm -rf "$T"; return 1; }
  _team_token; touch -d '20 minutes ago' "$TD/launch/$ALIAS.token"
  rc=0; out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "older than 600s"
  (umask 077; printf 'not-a-token\n' > "$TD/launch/$ALIAS.token")
  rc=0; out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "does not hold a token"
  ln -s /etc/hostname "$TD/launch/$ALIAS.token"
  rc=0; out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "not a regular file"
  ! grep -q "agent start" "$HERDR_LOG" || { echo "an agent started on an invalid token"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_run_member_spends_the_token_once() {
  _team_fixture qa
  local out rc=0
  out="$(_member_run)" || rc=$?
  assert_eq "$rc" 0
  [ ! -e "$TD/launch/$ALIAS.token" ] || { echo "the token survived its launch"; rm -rf "$T"; return 1; }
  ls "$TD/launch" | grep -q . && { echo "the launch dir kept a spent token: $(ls "$TD/launch")"; rm -rf "$T"; return 1; }
  # the same call again has nothing to spend
  rc=0; out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "no launch token"
  rm -rf "$T"
}

# THE GATE THAT STARTED EIGHT REAL AGENTS. A caller living in Rex exports
# CEL_SESSION_BACKEND=rex; it reached these fixtures, which fake herdr but not
# rex, and the member opened on the live Rex server. Under the suite's fence a
# rex that is no test's fake is refused before it runs: here a stand-in for the
# box's rex, outside this test's own fence, records whether it ran.
test_run_member_in_rex_with_no_fake_rex_is_refused_by_the_suite_fence() {
  _team_fixture builder
  mkdir -p "$T/fence" "$T/real-bin"
  printf '#!/bin/sh\necho "$*" >> %s/real-rex-ran\n' "$T" > "$T/real-bin/rex"; chmod +x "$T/real-bin/rex"
  local out rc=0
  out="$(CEL_SUITE_FENCE="$T/fence" CEL_SESSION_BACKEND=rex PATH="$T/real-bin:$PATH" _member_run)" || rc=$?
  [ "$rc" != 0 ] || { echo "a member launched into Rex with no fake rex: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel test fence: refused to run rex ($T/real-bin/rex)" || { rm -rf "$T"; return 1; }
  [ ! -e "$T/real-rex-ran" ] || { echo "the box's rex ran: $(cat "$T/real-rex-ran")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_run_member_builder_gets_its_worktree_at_base_sha() {
  _team_fixture builder
  local out rc=0 wt
  out="$(_member_run)" || rc=$?
  assert_eq "$rc" 0
  wt="$TD/wt/$ALIAS"
  assert_eq "$(git -C "$wt" symbolic-ref --short HEAD)" "team/login/builder"
  assert_eq "$(git -C "$wt" rev-parse HEAD)" "$BASE_SHA"
  [ "$BASE_SHA" != "$(git -C "$T/repos/widget" rev-parse origin/main)" ] || { echo "fixture: base equals main"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "tab create --workspace w1 --label team login --cwd $wt"
  rm -rf "$T"
}

test_run_member_env_mailbox_and_identity_are_exact() {
  _team_fixture builder
  local out rc=0 sent
  out="$(_member_run)" || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(printf '%s\n' "$out" | tail -1)" "member $ALIAS pane w1:p9"
  sent="$(grep '^pane send-text w1:p9 ' "$HERDR_LOG")"
  local kv
  for kv in "CEL_ROLE=member" "CEL_WORKSPACE=$T" "CEL_TEAM=login" "CEL_TEAM_ROLE=builder" \
            "CEL_TEAM_MEMBER=$ALIAS" "CEL_INBOX_ME=$ALIAS" "CEL_INBOX_WS=alpha" "CEL_PRODUCT=widget" \
            "CEL_TEAM_BRANCH=team/login/builder" "CEL_ROLE_FILE=$TD/members/$ALIAS.role-member.md"; do
    assert_contains "$sent " " $kv " || { rm -rf "$T"; return 1; }
  done
  assert_contains "$(cat "$HERDR_LOG")" "agent start $ALIAS --kind claude --pane w1:p9"
  # the role is the scope packet, and no product-agent policy block rides with it
  assert_eq "$(cat "$TD/members/$ALIAS.role-member.md")" "$(cat "$TD/members/$ALIAS.md")"
  # a Claude member's new directory is trusted before it starts
  assert_eq "$(jq -r --arg d "$TD/wt/$ALIAS" '.projects[$d].hasTrustDialogAccepted' "$CLAUDE_CONFIG_DIR/.claude.json")" true
  rm -rf "$T"
}

test_run_member_read_only_role_stands_in_the_team_dir() {
  _team_fixture qa
  local rc=0
  _member_run >/dev/null || rc=$?
  assert_eq "$rc" 0
  assert_contains "$(cat "$HERDR_LOG")" "tab create --workspace w1 --label team login --cwd $TD "
  [ ! -e "$TD/wt" ] || { echo "a qa member got a worktree"; rm -rf "$T"; return 1; }
  assert_contains "$(grep '^pane send-text' "$HERDR_LOG")" "CEL_TEAM_ROLE=qa"
  rm -rf "$T"
}

test_run_member_is_admitted_against_the_team_budget() {
  _team_fixture qa
  jq -cn '[range(4) | {name:("widget-x-qa-\(.)"), pane_id:("w1:p\(. + 1)"), cwd:"/w/.cel/teams/x", agent_status:"idle"}]' > "$T/started.json"
  local out rc=0
  out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "4 team members live, the limit is 4"
  ! grep -q "agent start" "$HERDR_LOG" || { echo "a member started over the budget"; rm -rf "$T"; return 1; }
  # unknown inventory refuses too
  _team_token; touch "$T/herdr-down"
  rc=0; out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "unreadable"
  rm -rf "$T"
}

test_run_member_launches_only_a_reserved_row() {
  _team_fixture qa
  jq '.members[0].state = "ready"' "$TD/team.json" > "$TD/t" && mv "$TD/t" "$TD/team.json"
  local out rc=0
  out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "not reserved"
  _team_token; jq '.members[0].state = "reserved" | .state = "closed"' "$TD/team.json" > "$TD/t" && mv "$TD/t" "$TD/team.json"
  rc=0; out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "not open"
  rm -rf "$T"
}

test_run_member_builder_branch_must_be_the_teams() {
  _team_fixture builder
  jq '.members[0].branch = "main"' "$TD/team.json" > "$TD/t" && mv "$TD/t" "$TD/team.json"
  local out rc=0
  out="$(_member_run)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "want team/login/<name>"
  [ ! -e "$TD/wt/$ALIAS" ] || { echo "a worktree was made on a foreign branch"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A BUILDER'S FIXED PATH IS CUT AGAIN AFTER ITS FOLDER WAS REMOVED BEHIND CEL'S BACK: cel cut it with `worktree add -b`, so the
# team branch is still there, pinned by the stale record (git branch -D refuses it). The record goes and the branch, with the
# builder's commit, is checked out at the path again. Another checkout of the repo, out of view meanwhile, keeps its entry.
test_run_member_builder_worktree_is_cut_again_after_its_folder_was_removed_and_keeps_another_entry() {
  _team_fixture builder
  local repo="$T/repos/widget" wt="$TD/wt/$ALIAS" other="$T/reviews/widget-pr-9" rc=0 work
  mkdir -p "$TD/wt" "$T/reviews"
  git -C "$repo" worktree add -q -b team/login/builder "$wt" "$BASE_SHA" || { rm -rf "$T"; return 1; }
  git -C "$wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "the builder's work" || { rm -rf "$T"; return 1; }
  work="$(git -C "$wt" rev-parse HEAD)"; rm -rf "$wt"
  git -C "$repo" worktree add -q --detach "$other" "$BASE_SHA" || { rm -rf "$T"; return 1; }
  mv "$other" "$other.out-of-view"
  ( _run_member_worktree "$repo" "$wt" team/login/builder "$BASE_SHA" 0 ) >/dev/null 2>&1 || rc=$?
  mv "$other.out-of-view" "$other"
  [ "$rc" -eq 0 ] || { echo "the member's worktree was not cut again at $wt"; rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$wt" rev-parse HEAD)" "$work" || { echo "the builder's commit was lost"; rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$wt" symbolic-ref --short HEAD)" team/login/builder || { rm -rf "$T"; return 1; }
  git -C "$other" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "the member's fixed path pruned another checkout's entry"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A TEAM BRANCH WITH NO RECORD AT THE MEMBER'S PATH (a retired member's, kept on purpose) is still refused, and nothing is made.
test_run_member_builder_branch_without_its_record_is_still_refused() {
  _team_fixture builder
  local repo="$T/repos/widget" wt="$TD/wt/$ALIAS" out rc=0
  git -C "$repo" branch team/login/builder "$BASE_SHA" || { rm -rf "$T"; return 1; }
  out="$( ( _run_member_worktree "$repo" "$wt" team/login/builder "$BASE_SHA" 0 ) 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "a branch with no record here was reused"; rm -rf "$T"; return 1; }
  assert_contains "$out" "already exists" || { rm -rf "$T"; return 1; }
  [ ! -e "$wt" ] || { echo "a worktree was made"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_run_member_unconfirmed_start_is_exit_3() {
  _team_fixture qa
  local out rc=0
  out="$(TEAM_NO_SHOW=1 _member_run)" || rc=$?
  assert_eq "$rc" 3
  assert_contains "$out" "unconfirmed"
  rm -rf "$T"
}

test_run_member_dry_run_spends_nothing_and_shows_the_launch() {
  _team_fixture builder
  local out
  out="$(cd "$T" && cmd_run member --team login --member "$ALIAS" --dry-run 2>&1)"
  assert_contains "$out" "worktree add -b team/login/builder $TD/wt/$ALIAS $BASE_SHA"
  assert_contains "$out" 'herdr tab "team login"'
  assert_contains "$out" "CEL_TEAM_MEMBER=$ALIAS"
  [ -e "$TD/launch/$ALIAS.token" ] || { echo "a dry run spent the token"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Runtime and profile: role_profiles.team-<role>, else role_profiles.member,
# else the workspace default.
test_run_member_profile_resolution() {
  _team_fixture qa
  local out
  out="$(cd "$T" && cmd_run member --team login --member "$ALIAS" --dry-run 2>&1)"
  assert_contains "$out" "--kind claude"
  cat >> "$T/workspace.yaml" <<'YAML'
worker_profiles:
  om: { runtime: omp }
role_profiles: { member: om }
YAML
  out="$(cd "$T" && cmd_run member --team login --member "$ALIAS" --dry-run 2>&1)"
  assert_contains "$out" "--kind omp"
  assert_contains "$out" "--hook $CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts"
  # the role's own binding beats the member-wide one
  cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/workspace.yaml"
  printf 'role_profiles: { member: om, team-qa: cl }\nworker_profiles:\n  om: { runtime: omp }\n  cl: { runtime: claude }\n' >> "$T/workspace.yaml"
  out="$(cd "$T" && cmd_run member --team login --member "$ALIAS" --dry-run 2>&1)"
  assert_contains "$out" "--kind claude"
  rm -rf "$T"
}

test_run_team_and_member_flags_belong_to_member_only() {
  _ws
  assert_fails _cmd_run_in_subshell orchestrator --repo widget --team login --dry-run
  rm -rf "$T"
}
