# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/lib/subagents.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/gateway-caps.sh"
rt_fixture_install  # a lane's first turn reads its mail through `cel inbox` (Rust)

_ws() {
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget"
  _empty_roster "$T/bin"
}
# No fixture reads the live box's core/agent inventory. Tests that need a
# populated roster overwrite this executable or provide their own function.
_empty_roster() { # <bin dir> - an empty herdr roster, first on PATH
  mkdir -p "$1"
  cat > "$1/herdr" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'agent list' ] || exit 1
printf '{"result":{"agents":[]}}\n'
SH
  chmod +x "$1/herdr"
  export PATH="$1:$PATH"
}

# cmd_run dies via die() (exit) on the failure paths below. assert_fails runs
# its argument as a plain function call in this same process, so a bare exit
# would kill the whole test invocation instead of being observed as a failing
# exit status. Route through a subshell to contain it.
_cmd_run_in_subshell() { ( cmd_run "$@" ); }

# An in-process herdr stub delegates the pane probes (and a refused
# start) to the isolated fake, which models a pane whose shell is slow to come
# up. Fast knobs keep the deadline cases quick; the stable-probe count stays 3.
_fake_pane() { PF_NOLOG=1 PF_DIR="${PF_DIR:-$T/pf}" "$CEL_ROOT/tests/lib/fake-herdr" "$@"; }
export CEL_PANE_READY_POLL_MS=5 CEL_PANE_READY_MS=3000 CEL_PANE_READY_STABLE=3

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
# Reviewer mode joins the caller's herdr view (tab "PR reviewer"), injects the
# reviewer role, and resolves a Claude model through the configured gateway.
_ws_review() { _ws; printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"; }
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
# Reviews on Sol/Astra: a Codex-family id goes
# through the gateway's codex provider, never pi's own provider inference.
_reviewer_codex_fixture() {
  _reviewer_gateway_fixture
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-sonnet-5-5"},{"id":"gpt-6.1-sol"},{"id":"gpt-6-astra"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  printf '{}' >"$GWT/state/auth/codex-aaaaaa11-someone@example.invalid-plus.json"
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

# --- products -------------------------------------------------------------
# An orchestrator owns a PRODUCT: one or more repos. `bundle` is declared over
# widget+gadget, `lone` is undeclared and therefore implicit - and an implicit
# product must launch byte-for-byte the way a repo always has.
_ws_products() {
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/repos/gadget" "$T/repos/lone"
  _empty_roster "$T/bin"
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

# --- solo mode ---------------------------------------------------------------
# A solo product's agent is still THE product's agent: same directory, alias,
# mailbox and role-file name (gc keys on role-orchestrator.md), so everything
# that finds "the product" still finds it. What changes is CEL_ROLE (the guard
# reads it) and the role body.
_ws_solo() { # <product> -> a products workspace with that product in solo mode
  _ws_products; source "$CEL_ROOT/lib/mode.sh"
  ( cd "$T" && cmd_mode "$1" solo --no-restart ) >/dev/null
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

# --- a product's lead ----------------------------------------------------------
# A product that opts in (lead: true) gets a standing lead: its own role,
# alias, mailbox and directory, carrying the product it holds the backlog of.
_ws_lead() { # a products workspace whose `bundle` has a lead
  _ws_products
  sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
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

# --- core -----------------------------------------------------------------
# Core is BOX-LEVEL: it coordinates every workspace and therefore stands in
# none. No --workspace is resolved, no policy block is rendered, and its
# launch comes from agents.yaml `defaults.core`. The tests stub that default
# to a plain omp model so no gateway is consulted; the gateway route has its
# own tests below.
_core() {
  CORE="$(mktemp -d)/core"
  _empty_roster "${CORE%/core}/bin"
  _run_core_default() { case "$1" in runtime) echo omp ;; model) echo m/x ;; thinking) echo low ;; esac; }
}

# Core runs on omp through the gateway, on Opus.
test_the_shipped_core_default_is_omp_on_gateway_opus() {
  assert_eq "$(yq -r '.defaults.core.runtime' "$CEL_ROOT/agents.yaml")" omp
  assert_eq "$(yq -r '.defaults.core.model' "$CEL_ROOT/agents.yaml")" anthropic/claude-opus-5-6
  assert_eq "$(yq -r '.defaults.core.via' "$CEL_ROOT/agents.yaml")" gateway
}
test_run_core_needs_no_workspace_and_has_a_dir_of_its_own() {
  _core
  local out; out="$(cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run 2>/dev/null)"
  assert_contains "$out" "workspace create --cwd $CORE --label celestial/core"
  assert_contains "$out" "agent start core --kind omp"
  rm -rf "${CORE%/core}"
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
# A BOX PUTS ITS OWN CORE ON ANOTHER RUNTIME through the `core:` block of its
# box config (keys runtime, model, thinking, via), read key by key over
# agents.yaml `defaults.core` - which every other box keeps. These use the
# real settings reader against an isolated config and gateway.
_core_box() { # <core: block for the box config, or "">
  _reviewer_gateway_fixture
  CORE="$(mktemp -d)/core"
  [ -z "$1" ] || printf '%s\n' "$1" >> "$CEL_CONFIG_FILE"
}
_core_box_clean() { rm -rf "${CORE%/core}"; _ws_gateway_clean; }
_CORE_ON_PI='core:
  runtime: pi
  model: ompgw-claude/claude-opus-5-5
  thinking: medium
  via: gateway'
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
# --- through the gateway --------------------------------------------------
# A profile that says `via: gateway` launches pi against the loopback gateway
# instead of a provider: the model is the gateway's `<provider>/<model>` id
# behind the `ompgw` provider, and the pane gets two env vars. pi sends no
# session identity of its own, so CEL_SESSION_ID is the only thing the
# gateway's balancer can pin an account by (SPIKE-gateway).
_ws_gateway() {
  _ws
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  gw: { runtime: pi, model: codex/gpt-5.5, via: gateway }
YAML
  _gw_state
}
_gw_state() { # an isolated gateway (state, stub, pi root) for the workspace in $T
  GWT_PREVIOUS_CEL_PI_AGENT_DIR_SET="${CEL_PI_AGENT_DIR+x}"
  GWT_PREVIOUS_CEL_PI_AGENT_DIR="${CEL_PI_AGENT_DIR:-}"
  GWT="$(mktemp -d)"; mkdir -p "$GWT/bin"
  # the published ids carry data, as a real box's omp cache gives them
  gw_caps_seams "$GWT" claude-fable-5 claude-haiku-5-5 claude-opus-5-5 claude-sonnet-4-5-20250929 claude-sonnet-4-6 \
    claude-sonnet-5-5 claude-sonnet-5-9 claude-sonnet-6-0 gpt-5.5 gpt-6-astra gpt-6.1-sol
  export CEL_PI_AGENT_DIR="$GWT/pi"
  export CEL_CONFIG_FILE="$GWT/config.yaml"
  printf 'gateway:\n  port: 8317\n' > "$CEL_CONFIG_FILE"
  # the accounts the preflight counts are the proxy's auth-dir files.
  export CEL_GATEWAY_STATE="$GWT/state"
  mkdir -p "$GWT/state/auth"
  printf '{}' > "$GWT/state/auth/codex-aaaaaa11-someone@example.invalid-plus.json"
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready)  exit "${GW_STUB_DOWN:-0}" ;;
  models) printf '%s\n' '{"data":[{"id":"gpt-5.5","context_length":272000,"max_output_tokens":8192}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"; export CEL_GATEWAY_STUB="$GWT/gwstub"
  PATH="$GWT/bin:$PATH"
}
_ws_gateway_clean() {
  rm -rf "$T" "$GWT"
  unset CEL_CONFIG_FILE CEL_GATEWAY_STUB CEL_GATEWAY_STATE CEL_PI_CODEX_CATALOG_FILE CEL_OMP_CODEX_CATALOG_FILE
  if [ -n "${GWT_PREVIOUS_CEL_PI_AGENT_DIR_SET:-}" ]; then
    export CEL_PI_AGENT_DIR="$GWT_PREVIOUS_CEL_PI_AGENT_DIR"
  else
    unset CEL_PI_AGENT_DIR
  fi
  unset GWT_PREVIOUS_CEL_PI_AGENT_DIR_SET GWT_PREVIOUS_CEL_PI_AGENT_DIR
}

_reviewer_gateway_fixture() {
  _ws_gateway
  _reviewer_gateway_stub
}
# THE GATEWAY A REVIEWER'S, A MEMBER'S OR A LEAD'S LAUNCH READS: its stub, key and
# account, in the current gateway state ($GWT, from _gw_state).
_reviewer_gateway_stub() {
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-6"},{"id":"claude-opus-5-5"},{"id":"claude-sonnet-4-5-20250929"},{"id":"claude-sonnet-5-5"},{"id":"claude-sonnet-4-6"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  printf 'reviewer-test-api-key\n' >"$GWT/state/api-key"
  printf '{}' >"$GWT/state/auth/claude-aaaaaa11-someone@example.invalid.json"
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

# --- named pools (cel gateway pools --apply) --------------------------------
# A workspace on gateway Claude for every launch path: pi and omp profiles, a
# sonnet review block, and core (the shipped omp default). The gateway stub
# serves what a real one serves: bare and omp/ ids before pools are applied,
# and only <pool>/<id> after.
_pools_ws() {
  _ws
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  gpi: { runtime: pi, model: claude/claude-opus-5-5, via: gateway }
  gomp: { runtime: omp, model: anthropic/claude-opus-5-5, via: gateway }
review:
  model: sonnet
YAML
  _pools_gateway
}
# The gateway half of the pools fixture on its own, for a test whose workspace
# is built another way (a products workspace, say).
_pools_gateway() {
  _gw_state
  CORE="$(mktemp -d)/core"
  printf 'pools-test-api-key\n' >"$GWT/state/api-key"
  printf '{"type":"claude","account_uuid":"uuid-w","prefix":"omp"}' >"$GWT/state/auth/claude-11111111-w@example.com.json"
  printf '{"type":"claude","account_uuid":"uuid-p","prefix":"omp"}' >"$GWT/state/auth/claude-22222222-p@example.com.json"
  printf '  omp_include_all: true\n' >>"$CEL_CONFIG_FILE"
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models)
    if [ -e "$CEL_GATEWAY_STATE/pools-applied.json" ]; then
      printf '%s\n' '{"data":[{"id":"work/claude-opus-5-6"},{"id":"personal/claude-opus-5-6"},{"id":"work/claude-opus-5-5"},{"id":"personal/claude-opus-5-5"},{"id":"work/claude-sonnet-5-5"},{"id":"personal/claude-sonnet-5-5"},{"id":"work/claude-haiku-5-5"},{"id":"personal/claude-haiku-5-5"},{"id":"work/claude-fable-5"},{"id":"personal/claude-fable-5"}]}'
    else
      printf '%s\n' '{"data":[{"id":"claude-opus-5-6"},{"id":"omp/claude-opus-5-6"},{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"},{"id":"claude-sonnet-5-5"},{"id":"omp/claude-sonnet-5-5"}]}'
    fi ;;
esac
EOS
}
_pools_config() { # [default pool] - work and personal, one account each
  local w p; w="$(printf uuid-w | sha256sum | cut -c1-6)"; p="$(printf uuid-p | sha256sum | cut -c1-6)"
  cat >>"$CEL_CONFIG_FILE" <<EOF
  pools:
    work: { accounts: ["$w"] }
    personal: { accounts: ["$p"] }
EOF
  [ "${1-work}" = "" ] || printf '  default_pool: %s\n  default_overflow: personal\n' "${1-work}" >>"$CEL_CONFIG_FILE"
}
_pools_apply() { printf '{}' >"$GWT/state/pools-applied.json"; }
_pools_clean() { rm -rf "${CORE%/core}"; _ws_gateway_clean; }
_pools_launch() { # <what> [extra args] - one dry-run launch line
  case "$1" in
    core) ( cd /tmp && CEL_CORE_DIR="$CORE" cmd_run core --dry-run "${@:2}" 2>&1 ) ;;
    reviewer) ( cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run "${@:2}" 2>&1 ) ;;
    *) ( cd "$T" && cmd_run orchestrator --repo widget --profile "$1" --dry-run "${@:2}" 2>&1 ) ;;
  esac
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

# --- omp subagent roles, once pools apply ------------------------------------
# An omp launch's subagents take their models from modelRoles in the box's omp
# config (CEL_OMP_AGENT_DIR here). Once pools apply, each omp launch carries a
# per-launch --config overlay naming those roles in the launch's pool, so no
# subagent bills a box-wide celgw/omp or native route. Before apply no overlay
# is written and the launch line is the one it was before pools existed.
_subagent_box() { # the box's omp roles, as the box ships them today
  mkdir -p "$GWT/omp"
  cat >"$GWT/omp/config.yml" <<'YAML'
modelRoles:
  default: celgw/omp/claude-opus-5-5
  task: celgw/omp/claude-haiku-5-5:auto
  tiny: celgw/omp/claude-haiku-5-5:auto
  plan: anthropic/claude-fable-5:auto
  smol: openai-codex/gpt-5.6-sol
  advisor: openai-codex/gpt-5.6-sol
YAML
  cat >"$GWT/catalog.json" <<'JSON'
[{"id":"claude-opus-5-5","name":"Opus 5.5","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":64000,"thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high"]}},
{"id":"claude-sonnet-5-5","name":"Sonnet 5.5","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":64000,"thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high"]}},
{"id":"claude-haiku-5-5","name":"Haiku 5.5","reasoning":false,"input":["text","image"],"contextWindow":200000,"maxTokens":8192},
{"id":"claude-fable-5","name":"Fable 5","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":64000,"thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high"]}}]
JSON
  export CEL_OMP_AGENT_DIR="$GWT/omp" CEL_REX_STATE="$GWT/rex" CEL_OMP_CATALOG_FILE="$GWT/catalog.json"
  _subagent_gateway
}
_subagent_clean() { unset CEL_OMP_AGENT_DIR CEL_REX_STATE CEL_OMP_CATALOG_FILE SUBAGENT_UNSERVED; _pools_clean; }
# The gateway as the box serves it: before pools only bare and omp/ ids; once
# applied, the pooled Claude ids the roles name. SUBAGENT_UNSERVED names one
# pooled id the pool does not serve (the refusal test).
_subagent_gateway() {
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models)
    if [ -e "$CEL_GATEWAY_STATE/pools-applied.json" ]; then
      ids=""
      for m in work/claude-opus-5-5 work/claude-sonnet-5-5 work/claude-haiku-5-5 work/claude-fable-5 personal/claude-opus-5-5 personal/claude-haiku-5-5 personal/claude-fable-5; do
        [ "$m" = "${SUBAGENT_UNSERVED:-}" ] || ids+="{\"id\":\"$m\"},"
      done
      printf '{"data":[%s]}\n' "${ids%,}"
    else
      printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"},{"id":"claude-sonnet-5-5"},{"id":"omp/claude-sonnet-5-5"}]}'
    fi ;;
esac
EOS
  chmod +x "$GWT/gwstub"
}
# A herdr that answers the probes a launch makes and starts nothing, so a real
# (not dry) launch runs to its agent start and writes what it writes.
_subagent_herdr() {
  herdr() {
    printf '%s\n' "$*" >>"$T/herdr.log"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create"|"workspace create") printf '{"result":{"workspace_id":"w1","root_pane":{"pane_id":"w1:p1"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
    esac
  }
}
_subagent_launch() { # <profile>: a real orchestrator launch; its output in $T/launch.out
  : >"$T/herdr.log"
  ( cd "$T" && cmd_run orchestrator --repo widget --profile "$1" ) >"$T/launch.out" 2>&1
}
_subagent_overlays() { ls "$CEL_REX_STATE"/*.subagents.yml 2>/dev/null || true; }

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

# The omp orchestrator through the gateway. The model is the
# gateway's per-account-PREFIXED id behind omp's `celgw` provider, the profile's
# thinking level rides unchanged, and the pane's agent dir is pinned to omp's
# own so a pi PI_CODING_AGENT_DIR in the pane cannot redirect omp's models.yml.
_ws_omp_gateway() { # [omp_exclude]
  _ws_gateway
  cat >>"$T/workspace.yaml" <<'YAML'
  ompgw: { runtime: omp, model: anthropic/claude-opus-5-5, thinking: low, via: gateway }
YAML
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  printf 'omp-gw-test-value\n' >"$GWT/state/api-key"
  printf '{"type":"claude","email":"me@personal.invalid"}' >"$GWT/state/auth/claude-11111111-me@personal.invalid.json"
  printf '{"type":"claude","email":"pool@example.invalid","prefix":"omp"}' >"$GWT/state/auth/claude-22222222-pool@example.invalid.json"
  [ -z "${1:-}" ] || printf '  omp_exclude: %s\n' "$1" >>"$CEL_CONFIG_FILE"
  export CEL_OMP_AGENT_DIR="$GWT/omp"
}
_ws_omp_gateway_clean() { unset CEL_OMP_AGENT_DIR; _ws_gateway_clean; }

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

# A LIVE AGENT IN THE PRODUCT'S CWD IS AN ORCHESTRATOR, NAMED OR NOT.
# herdr can clear an agent's name on restart; every surface resolves an
# orchestrator by its roster alias, so an unnamed live one reads as dead and
# would get a second started on top of it. The refusal is here, at the one
# door that starts them.
_run_stub_roster() { # <cwd> <name|->
  mkdir -p "$T/bin"
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "agent list") printf '%s\n' '{"result":{"agents":[{"name":$([ "$2" = "-" ] && printf null || printf '"%s"' "$2"),"agent_status":"idle","pane_id":"wQ:p1","cwd":"$1"}]}}' ;;
  *) printf '{}\n' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  PATH="$T/bin:$PATH"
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

# ONE LOGIN RUNS A PRODUCT (products[].home). On a teammate's login the
# product's agent - main or lane - is refused with the reason and the way
# out, a dry run included; --force says "I mean it".
_ws_home() { # <me|-> -> bundle's home is sam; this login's me: as given
  _ws_solo bundle
  yq -y '.people = [{id: "sam", login: "sam-example"}, {id: "jo", login: "jo-example"}]
    | (.products[] | select(.name == "bundle") | .home) = "sam"' "$T/workspace.yaml" > "$T/w" \
    && mv "$T/w" "$T/workspace.yaml"
  [ "$1" = - ] || printf 'me: %s\n' "$1" > "$T/workspace.local.yaml"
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

# ---------------------------------------------------- the reviewer registry
# A reviewer started by `cel agent start reviewer --repo r --pr n` gets a registry
# row; without it no sweep could see a finished reviewer's idle pane. The row
# is what makes the reviewer collectable; `cel gc` reads it.
_reviewers_fixture() { export CEL_REVIEWERS_STATE="$T/reviewers.json"; }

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

# `cel gc` as a user runs it. Its herdr knows no workspace and no pane (the
# fixtures' herdr executables answer for agents), and its gh answers nothing.
_run_gc() {
  local d="$T/gc-bin" real
  real="$(type -P herdr)"
  mkdir -p "$d"
  cat > "$d/herdr" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "workspace list") printf '{"result":{"workspaces":[]}}' ;;
  "pane list") printf '{"result":{"panes":[]}}' ;;
  *) exec $(printf '%q' "$real") "\$@" ;;
esac
SH
  printf '#!/bin/sh\nexit 1\n' > "$d/gh"
  chmod +x "$d/herdr" "$d/gh"
  PATH="$d:$PATH" "$CEL_ROOT/bin/cel" gc >/dev/null 2>&1
}

# A corrupt registry rebuilt by `cel gc` keeps each live reviewer's
# workspace when its process proves it (CEL_WORKSPACE in the environ of the
# pane's foreground process). Workspace B, holding the same repo and asking
# for the same PR, is refused - it neither reuses nor re-records A's
# reviewer. Unproven, the rebuilt row is nobody's and B is refused all the same.
_reviewers_two_ws_rebuild() { # <proven 0|1> -> T (workspace A), RW_B (workspace B)
  _ws_review; _reviewers_fixture
  . "$CEL_ROOT/lib/registry.sh"
  RW_B="$(mktemp -d)"; cp "$T/workspace.yaml" "$RW_B/"; mkdir -p "$RW_B/repos/widget"
  export CEL_REGISTRY="$T/registry.yaml" CEL_REVIEW_DIR="$T/reviews" CEL_PROC_DIR="$T/proc"
  registry_add alpha "$T" ""; registry_add beta "$RW_B" ""
  local co="$T/reviews/widget-pr-12"; mkdir -p "$co" "$T/proc/4242"
  printf 'CEL_ROLE=reviewer\0CEL_WORKSPACE=%s\0HERDR_PANE_ID=wA:p1\0' "$T" > "$T/proc/4242/environ"
  local info='{}'
  [ "$1" = 0 ] || info='{"result":{"process_info":{"pane_id":"wA:p1","foreground_processes":[{"pid":4242}]}}}'
  cat > "$T/bin/herdr" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "agent list") printf '%s\n' '{"result":{"agents":[{"name":"widget-pr-12-review","agent_status":"idle","pane_id":"wA:p1","cwd":"$co"}]}}' ;;
  "pane process-info") printf '%s\n' '$info' ;;
  *) printf '{}\n' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  printf 'not json' > "$CEL_REVIEWERS_STATE"
  _run_gc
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

# A Rex reviewer of widget#12 recorded in the registry whose runtime died
# (its pid an exited process's), and a Rex that says of its terminal
# <terminal>: gone (no session), finished (still shown, holding only the
# finished program, as a restarted server restores it), running (a program
# runs there) or silent (Rex does not answer).
_rv_dead_rex_reviewer() { # <gone|finished|running|silent>
  _reviewer_gateway_fixture; _reviewers_fixture
  printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  . "$CEL_ROOT/lib/registry.sh"
  export CEL_REGISTRY="$T/registry.yaml"; registry_add alpha "$T" ""
  export CEL_REX_STATE="$T/rex" CEL_GC_RETIRE_STATE="$T/retire.json" CEL_REX_BIN="$T/bin/rex"
  mkdir -m 700 "$CEL_REX_STATE"
  local block='{"session_id":"widget-review","windows":[{"window_id":"w","layers":[{"blocks":[{"block_id":"terminal"}]}]}]}' process
  case "$1" in
    gone) printf '#!/bin/sh\ncase "$*" in *"ls --json"*) echo %s ;; *) exit 1 ;; esac\n' "'{\"sessions\":[]}'" > "$CEL_REX_BIN" ;;
    silent) printf '#!/bin/sh\nexit 1\n' > "$CEL_REX_BIN" ;;
    *) [ "$1" = finished ] && process='{"last_exit":{"exit_code":0}}' || process='{"child":{"pid":1},"foreground":{"pid":1},"last_exit":null}'
      printf '#!/bin/sh\ncase "$*" in *"session inspect widget-review"*) echo %s ;; *"block call process"*) echo %s ;; *) exit 1 ;; esac\n' \
        "'$block'" "'$process'" > "$CEL_REX_BIN" ;;
  esac
  chmod +x "$CEL_REX_BIN"
  local dead
  RV_RECEIPT="$T/rex/widget-pr-12-review.json"
  bash -c 'exit 0' & dead=$!; wait "$dead"
  jq -n --arg ws "$T" --argjson pid "$dead" \
    '{name:"widget-pr-12-review",agent:"pi",cwd:($ws+"/repos/widget"),role:"reviewer",workspace:$ws,repo:"widget",pr:"12",
      pane_id:"rex/widget-review/terminal",backend:"rex",rex_session:"widget-review",rex_block:"terminal",
      pid:$pid,pid_start:"1",agent_status:"idle"}' > "$RV_RECEIPT"
  chmod 600 "$RV_RECEIPT"
  reviewers_record "$T" widget 12 rex/widget-review/terminal widget-pr-12-review
  reviewers_write "$(reviewers_rows | jq 'map(.backend="rex")')"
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
  have flock || return 0
  _ws; _reviewers_fixture
  local err
  err="$( { reviewers_record "$T" widget 71 w1:p3 widget-pr-71-review >/dev/null; printf 'later-stderr\n' >&2; } 2>&1 )"
  assert_contains "$err" later-stderr || { rm -rf "$T"; return 1; }
  assert_eq "$(reviewers_find "$T" widget 71 | jq -r .pane)" w1:p3
  rm -rf "$T"
}

# ------------------------------------------- the reviewer reads the PR's tree
# A reviewer gets a detached checkout AT THE PR'S HEAD, of its own - never the
# orchestrator's checkout, which may sit far behind `main` and bear no
# relationship to the pull request.
_ws_pr_fixture() { # -> origin with main at $BASE_SHA and refs/pull/12/head at $HEAD_SHA
  _reviewer_gateway_fixture
  printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  export CEL_REVIEWERS_STATE="$T/reviewers.json" CEL_REVIEW_DIR="$T/reviews"
  export HERDR_WORKSPACE_ID=w1 HERDR_LOG="$T/herdr.log"
  : > "$HERDR_LOG"
  local g=(git -c user.email=t@t -c user.name=t)
  ORIGIN="$T/origin"; mkdir -p "$ORIGIN"
  git -C "$ORIGIN" init -q -b main
  "${g[@]}" -C "$ORIGIN" commit -q --allow-empty -m base
  BASE_SHA="$(git -C "$ORIGIN" rev-parse HEAD)"
  git -C "$ORIGIN" checkout -q -b pr-head
  "${g[@]}" -C "$ORIGIN" commit -q --allow-empty -m 'the change under review'
  HEAD_SHA="$(git -C "$ORIGIN" rev-parse HEAD)"
  git -C "$ORIGIN" update-ref refs/pull/12/head "$HEAD_SHA"
  git -C "$ORIGIN" checkout -q main
  rm -rf "$T/repos/widget"
  git clone -q "$ORIGIN" "$T/repos/widget"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "agent start") _fake_pane "$@" ;;
      *) : ;;
    esac
  }
  gh() {
    case "$*" in
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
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
# A directory an earlier launch left group-writable is tightened by the next
# launch - when it is this user's, not a symlink, and under the workspace's
# .cel/reviews - and the launch says so. A symlinked one is left alone.
test_reviewer_launch_tightens_its_existing_evidence_and_says_so() {
  _ws_pr_fixture
  mkdir -p "$T/.cel/reviews/pr-12" "$T/elsewhere"
  chmod 775 "$T/.cel/reviews" "$T/.cel/reviews/pr-12" "$T/elsewhere"
  printf 'old role\n' > "$T/.cel/reviews/pr-12/security.role-reviewer.md"; chmod 664 "$T/.cel/reviews/pr-12/security.role-reviewer.md"
  ln -s "$T/elsewhere" "$T/.cel/reviews/pr-12/linked.shots"
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "launch failed: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/.cel/reviews")" 700 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/.cel/reviews/pr-12")" 700 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/.cel/reviews/pr-12/security.role-reviewer.md")" 600 || { rm -rf "$T"; return 1; }
  assert_eq "$(stat -c %a "$T/elsewhere")" 775 || { echo "a symlink's target was changed"; rm -rf "$T"; return 1; }
  assert_contains "$out" "tightened review evidence $T/.cel/reviews/pr-12 from 0775 to 0700" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "left $T/.cel/reviews/pr-12/linked.shots as it is" || { rm -rf "$T"; return 1; }
  reviewer_checkout_release widget 12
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

# ---- panes act as the workspace's GitHub account ------------------
_gh_acct_setup() { # <user> adds GitHub auth to existing T
  printf 'github:\n  user: %s\n' "$1" >> "$T/workspace.yaml"
  mkdir -p "$T/bin"; GH_LOG="$T/gh.log"; : > "$GH_LOG"; export GH_LOG
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s|GH_TOKEN=%s\n' "$*" "${GH_TOKEN-<unset>}" >> "$GH_LOG"
if [ "$1 $2" = "auth token" ]; then
  case "$4" in acct-a) echo tok-a ;; acct-b) echo tok-b ;; *) echo "not logged in: $4" >&2; exit 1 ;; esac
  exit 0
fi
[ "$1 $2" = "pr view" ] && echo '{"number":12,"state":"OPEN","headRefOid":"abc123","baseRefName":"main"}'
exit 0
SH
  chmod +x "$T/bin/gh"; export PATH="$T/bin:$PATH"
}
_ws_gh_acct() { # <user>
  _ws; printf 'review:\n  runtime: omp\n  model: gpt-5.6-sol\n' >> "$T/workspace.yaml"
  _gh_acct_setup "$1"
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
test_launch_refuses_when_the_declared_user_is_not_logged_in() {
  _ws_gh_acct acct-z
  local out; out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --dry-run 2>&1)" && {
    echo "launched as an account that is not logged in"; rm -rf "$T"; return 1; }
  assert_contains "$out" "gh auth login"
  rm -rf "$T"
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

# ---- a helper starts with a clean environment ------------------------------
# A reviewer pane once inherited CLOUDFLARE_API_TOKEN and other owner secrets
# from the shell that launched it. Reviewers and team members now start with
# every inherited variable whose NAME looks like a credential removed, except
# what their own launch line sets and the provider key their profile needs.
# Every value below is a fixture, never a real credential, and no test prints
# an environment: the stand-in runtime records only the variables it is told.
_caller_secrets() { export CLOUDFLARE_API_TOKEN=fixture-cloudflare FOO_TOKEN=fixture-foo AWS_ACCESS_KEY_ID=fixture-aws; }
_caller_secrets_clean() { unset CLOUDFLARE_API_TOKEN FOO_TOKEN AWS_ACCESS_KEY_ID; }
_PROBED="CLOUDFLARE_API_TOKEN FOO_TOKEN AWS_ACCESS_KEY_ID OMP_GATEWAY_TOKEN CEL_SESSION_ID"
_probe_runtime() { # <out-file> <var...>: $T/probe, a runtime stand-in recording only those variables
  local out="$1"; shift
  cat > "$T/probe" <<EOF
#!/usr/bin/env bash
for n in $*; do printf '%s=%s;' "\$n" "\${!n-<unset>}"; done > '$out'
EOF
  chmod +x "$T/probe"
}
_expect_probe() { # NAME=value|NAME=<unset> ... -> what _probe_runtime records for them
  local kv; for kv in "$@"; do printf '%s;' "$kv"; done
}
test_helper_launch_env_drops_secret_names_and_keeps_what_its_line_sets() {
  _ws
  local role line drop="CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID FOO_TOKEN MY_API_KEY DEPLOY_SECRET DB_PASSWORD SIGNING_KEY AWS_REGION OPENROUTER_BASE_URL GH_TOKEN GITHUB_TOKEN ANTHROPIC_API_KEY OPENAI_API_KEY github_token"
  local keep="OMP_GATEWAY_TOKEN CEL_SESSION_ID CEL_ROLE KEEP_ME"
  local -a GATEWAY_ENV=("OMP_GATEWAY_TOKEN=fixture-gateway" "CEL_SESSION_ID=fixture-session")
  local -a seeded=() n
  for n in $drop KEEP_ME; do seeded+=("$n=fixture-$n"); done
  # shellcheck disable=SC2086  # word lists on purpose
  _probe_runtime "$T/got" $drop $keep
  for role in reviewer member; do
    line="$(_run_launch_env "$role" "$T" /r.md "" pi)"
    rm -f "$T/got"
    env "${seeded[@]}" OMP_GATEWAY_TOKEN=fixture-inherited bash -c "$line $T/probe"
    local want=""
    for n in $drop; do want+="$n=<unset>;"; done
    want+="$(_expect_probe OMP_GATEWAY_TOKEN=fixture-gateway CEL_SESSION_ID=fixture-session "CEL_ROLE=$role" KEEP_ME=fixture-KEEP_ME)"
    assert_eq "$(cat "$T/got")" "$want" || { echo "role $role"; rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
# Not gateway-routed: nothing on the line sets the gateway key, so one the
# pane happens to carry is an inherited secret like any other.
test_helper_launch_env_without_the_gateway_drops_an_inherited_gateway_token() {
  _ws
  _probe_runtime "$T/got" OMP_GATEWAY_TOKEN
  local line; line="$(_run_launch_env reviewer "$T" /r.md "" pi)"
  OMP_GATEWAY_TOKEN=fixture-inherited bash -c "$line $T/probe"
  assert_eq "$(cat "$T/got")" "OMP_GATEWAY_TOKEN=<unset>;"
  rm -rf "$T"
}
# A direct (non-gateway) profile authenticates with its provider's key, which
# lives in the pane's environment (env.local): that one name survives.
test_helper_launch_env_keeps_the_provider_key_its_profile_needs() {
  _ws
  _probe_runtime "$T/got" OPENROUTER_API_KEY ANTHROPIC_API_KEY
  local line; line="$(LAUNCH_ENV_KEEP=(OPENROUTER_API_KEY); _run_launch_env member "$T" /r.md "" pi)"
  OPENROUTER_API_KEY=fixture-or ANTHROPIC_API_KEY=fixture-an bash -c "$line $T/probe"
  assert_eq "$(cat "$T/got")" "OPENROUTER_API_KEY=fixture-or;ANTHROPIC_API_KEY=<unset>;"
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
# The workspace's account routing injects GH_TOKEN on the line: that value is
# the one the helper gets, never the caller's.
test_helper_launch_env_keeps_the_workspace_account_token_not_the_callers() {
  _ws_gh_acct acct-b
  _probe_runtime "$T/got" GH_TOKEN GITHUB_TOKEN
  local line; line="$(_run_launch_env reviewer "$T" /r.md "" pi)"
  GH_TOKEN=fixture-caller GITHUB_TOKEN=fixture-caller bash -c "$line $T/probe"
  assert_eq "$(cat "$T/got")" "GH_TOKEN=tok-b;GITHUB_TOKEN=<unset>;"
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
# A REVIEWER'S GIT IS PINNED AT LAUNCH: the git variables that name a program,
# a repository or config are dropped whatever the pane carries, the pager is
# cat, and config from the environment (command-line scope, above any
# repository's own) refuses a bare repository found by walking up from the
# cwd - a PR can commit one, with a config that runs programs - and turns off
# fsmonitor. A member's launch is unchanged.
_RV_GIT_PROBED="GIT_EXTERNAL_DIFF GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND GIT_EXEC_PATH GIT_DIR GIT_WORK_TREE GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG GIT_PAGER PAGER GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_2"
test_reviewer_launch_pins_its_git_environment() {
  _ws
  # shellcheck disable=SC2086
  _probe_runtime "$T/got" $_RV_GIT_PROBED
  local line n; local -a seeded=()
  for n in $_RV_GIT_PROBED; do seeded+=("$n=fixture-$n"); done
  line="$(_run_launch_env reviewer "$T" /r.md "" pi)"
  env "${seeded[@]}" bash -c "$line $T/probe"
  assert_eq "$(cat "$T/got")" "$(_expect_probe GIT_EXTERNAL_DIFF='<unset>' GIT_SSH='<unset>' GIT_SSH_COMMAND='<unset>' GIT_PROXY_COMMAND='<unset>' \
    GIT_EXEC_PATH='<unset>' GIT_DIR='<unset>' GIT_WORK_TREE='<unset>' GIT_NAMESPACE='<unset>' GIT_CONFIG_PARAMETERS='<unset>' GIT_CONFIG='<unset>' \
    GIT_PAGER=cat PAGER=cat GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=explicit \
    GIT_CONFIG_KEY_1=core.fsmonitor GIT_CONFIG_VALUE_1=false GIT_CONFIG_KEY_2=core.pager GIT_CONFIG_VALUE_2=cat)" || { rm -rf "$T"; return 1; }
  line="$(_run_launch_env member "$T" /r.md "" pi)"
  env "${seeded[@]}" bash -c "$line $T/probe"
  case "$(cat "$T/got")" in "GIT_EXTERNAL_DIFF=fixture-GIT_EXTERNAL_DIFF;"*) ;; *) echo "a member's git environment changed"; rm -rf "$T"; return 1;; esac
  rm -rf "$T"
}
# ...and that is what stops a committed bare-repository-shaped directory: a
# reviewer that cds into it and runs git reads none of its config.
test_reviewer_launch_refuses_a_committed_bare_repository() {
  _ws
  local R="$T/checkout" ran="$T/ran"
  git init -q "$R" && git -C "$R" config user.email fixture@example.invalid && git -C "$R" config user.name fixture
  git init -q --bare "$R/evil.git"
  git -C "$R/evil.git" config core.pager "touch $ran"
  git -C "$R/evil.git" config diff.external "touch $ran"
  : > "$R/evil.git/objects/.keep"; : > "$R/evil.git/refs/heads/.keep"
  git -C "$R" add -A && git -C "$R" commit -qm fixture || { rm -rf "$T"; return 1; }
  git -C "$R" ls-files --error-unmatch evil.git/config >/dev/null || { echo "the bare-shaped directory is not committed"; rm -rf "$T"; return 1; }
  cat > "$T/probe" <<EOF
#!/usr/bin/env bash
cd '$R/evil.git' && git config --get core.pager > '$T/got' 2>&1; git log -1 >> '$T/got' 2>&1; true
EOF
  chmod +x "$T/probe"
  # the hole: a plain shell reads the nested repository's config
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 bash -c "$T/probe"
  case "$(cat "$T/got")" in "touch $ran"*) ;; *) echo "fixture: the bare-shaped directory was not read as a repository: $(cat "$T/got")"; rm -rf "$T"; return 1;; esac
  # the reviewer's launch: git refuses it outright
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 bash -c "$(_run_launch_env reviewer "$T" /r.md "" pi) $T/probe"
  case "$(cat "$T/got")" in *"cannot use bare repository"*) ;; *) echo "a reviewer's git read the nested repository: $(cat "$T/got")"; rm -rf "$T"; return 1;; esac
  case "$(cat "$T/got")" in *"touch $ran"*) echo "a reviewer's git read the nested config"; rm -rf "$T"; return 1;; esac
  [ ! -e "$ran" ] || { echo "the nested repository's program ran"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The launch also names the reviewer's own checkout, the one place git -C may
# point (lib/guard.sh _guard_reviewer_git), and builds cargo OUTSIDE it, in
# one target folder its repo's reviewers share (_run_reviewer_cargo_target).
test_reviewer_launch_names_its_checkout() {
  _ws_pr_fixture
  _probe_runtime "$T/agent-env" CEL_REVIEW_CHECKOUT GIT_PAGER CARGO_TARGET_DIR
  local typed_prefix=""
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") typed_prefix="$4" ;;
      "agent start") bash -c "$typed_prefix $T/probe" ;;
      *) : ;;
    esac
  }
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  local co; co="$(reviewer_checkout_path widget 12)"
  assert_eq "$(cat "$T/agent-env")" "$(_expect_probe "CEL_REVIEW_CHECKOUT=$co" GIT_PAGER=cat "CARGO_TARGET_DIR=${XDG_CACHE_HOME:-$HOME/.cache}/cel/target-review-widget")" \
    || { reviewer_checkout_release widget 12; _ws_gateway_clean; return 1; }
  case "${XDG_CACHE_HOME:-$HOME/.cache}/" in "$co"/*) echo "the cargo target is inside the checkout"; reviewer_checkout_release widget 12; _ws_gateway_clean; return 1 ;; esac
  reviewer_checkout_release widget 12
  _ws_gateway_clean
}
# The real launches, end to end through the line typed into the pane.
test_reviewer_launch_never_carries_the_callers_secrets_and_keeps_its_gateway_token() {
  _ws_pr_fixture
  # shellcheck disable=SC2086
  _probe_runtime "$T/agent-env" $_PROBED
  local typed_prefix=""
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") typed_prefix="$4" ;;
      "agent start") bash -c "$typed_prefix $T/probe" ;;
      *) : ;;
    esac
  }
  _caller_secrets
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null
  _caller_secrets_clean
  assert_eq "$(cat "$T/agent-env")" "$(_expect_probe "CLOUDFLARE_API_TOKEN=<unset>" "FOO_TOKEN=<unset>" "AWS_ACCESS_KEY_ID=<unset>" \
    OMP_GATEWAY_TOKEN=reviewer-test-api-key CEL_SESSION_ID=widget-pr-12-review)" \
    || { reviewer_checkout_release widget 12; _ws_gateway_clean; return 1; }
  case "$typed_prefix" in *fixture-*|*reviewer-test-api-key*) echo "a value reached the typed line"; reviewer_checkout_release widget 12; _ws_gateway_clean; return 1;; esac
  reviewer_checkout_release widget 12
  _ws_gateway_clean
}


# ------------------------------------------------------------ pane labels
# The agent name is sanitised and cut to 32 characters, which reads
# badly in the sidebar; every pane the plane starts also gets a free-text label.
_label_len() { LC_ALL=C.UTF-8 awk '{print length($0)}' <<<"$1"; }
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
_label_herdr() { # stub herdr that records argv; FAIL_RENAME makes rename fail
  export HERDR_LOG="$T/herdr.log"; : > "$HERDR_LOG"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "workspace create"|"worktree create") printf '{"result":{"workspace_id":"w7","pane_id":"w7:p1"}}' ;;
      "pane rename"|"tab rename") [ -z "${FAIL_RENAME:-}" ] ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      *) : ;;
    esac
  }
}
_label_check() { # <expected-label>
  local n; n="$(grep -c '^pane rename' "$HERDR_LOG" || true)"
  assert_eq "$n" 1
  assert_contains "$(grep '^pane rename' "$HERDR_LOG")" "$1"
  local r s; r="$(grep -n '^pane rename' "$HERDR_LOG" | cut -d: -f1)"
  s="$(grep -n '^agent start' "$HERDR_LOG" | cut -d: -f1)"
  [ "$r" -lt "$s" ] || { echo "rename after agent start"; return 1; }
  # ...and its tab carries the same text, except a reviewer's,
  # which keeps "PR reviewer".
  if [ -n "${2:-}" ]; then
    assert_eq "$(grep -c '^tab rename' "$HERDR_LOG" || true)" 0
  else
    assert_eq "$(grep -c '^tab rename' "$HERDR_LOG" || true)" 1
    assert_contains "$(grep '^tab rename' "$HERDR_LOG")" "tab rename w7:t1 $1"
  fi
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

# ---------------------------------------------------------------------------
# A PANE IS TYPED INTO ONLY ONCE ITS SHELL OWNS THE FOREGROUND.
# Typing into a pane whose shell is still reading its rc files leaves the
# launch line unsubmitted and the pane agent_pane_busy. These
# cases drive the launcher against an isolated fake herdr whose shell is slow,
# swapped, or absent, and read the outcome from what herdr was actually asked.
_pf_calls() { grep -c "^$1" "$HERDR_LOG" || true; }
_pf_reviewer() { # run the reviewer launch with fake knobs; leaves $out and $rc
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" && rc=0 || rc=$?
}
_pf_no_launch() { # nothing typed, nothing started, nothing recorded
  assert_eq "$(_pf_calls 'pane send-text')" 0
  assert_eq "$(_pf_calls 'agent start')" 0
  assert_fails reviewers_find "$T" widget 12
}
_pf_clean() { reviewer_checkout_release widget 12 2>/dev/null; rm -rf "$T"; }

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

# The real CLI against the fake as an executable on PATH: the non-reviewer
# roles share the one gate, and a restart re-enters the same shell.
_pf_cli_fixture() {
  _ws; mkdir -p "$T/bin"; cp "$CEL_ROOT/tests/lib/fake-herdr" "$T/bin/herdr"
  export HERDR_LOG="$T/herdr.log" PF_DIR="$T/pf" PATH="$T/bin:$PATH"; : > "$HERDR_LOG"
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

# herdr's own prompt predicate also requires the foreground process GROUP to be
# the shell's; a pane that does not report it cannot be proven ready.
test_launch_refuses_a_pane_that_reports_no_foreground_process_group() {
  _ws_pr_fixture; export PF_NO_PGID=1 CEL_PANE_READY_MS=100
  _pf_reviewer
  [ "$rc" -ne 0 ] || { echo "launch went ahead without a foreground group"; _pf_clean; return 1; }
  _pf_no_launch
  unset PF_NO_PGID; export CEL_PANE_READY_MS=3000; _pf_clean
}

# An omp process that STARTS on a non-gateway provider (Codex) can later switch
# to a configured celgw model. The pane therefore needs the gateway client key
# and its own session identity at launch whatever the starting model is: the
# launch environment is the only place omp reads them, and a running process
# cannot be handed them afterwards. Stub boundary: a real loopback HTTP server
# that answers 200 to the box's key and 401 to anything else, probed from the
# environment the launch line actually produces.
_omp_native_auth_stub() { # <state-dir> -> sets STUB_PORT, STUB_PID
  local d="$1"
  cat >"$d/stub.py" <<'PY'
import http.server, sys
key = open(sys.argv[1]).read().strip()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ok = self.headers.get("Authorization", "") == "Bearer " + key
        self.send_response(200 if ok else 401); self.end_headers()
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[2], "w").write(str(s.server_port))
s.serve_forever()
PY
  python3 "$d/stub.py" "$d/state/api-key" "$d/port" & STUB_PID=$!
  local i=0; while [ ! -s "$d/port" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  STUB_PORT="$(cat "$d/port")"
}

_omp_native_launch_probe() { export HERDR_LOG="$T/herdr.log"; : >"$HERDR_LOG" # runs a native-omp solo-agent launch; prints "<http>|<session>|<dir>"
  local typed_prefix=""
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      "workspace create"|"worktree create") printf '{"result":{"workspace_id":"w7","pane_id":"w7:p1"}}' ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") typed_prefix="$4" ;;
      "agent start")
        bash -c "$typed_prefix sh -c 'curl -s -o /dev/null -w \"%{http_code}\" -H \"Authorization: Bearer \${OMP_GATEWAY_TOKEN:-}\" http://127.0.0.1:$STUB_PORT/v1/models; printf \"|%s|%s\" \"\${CEL_SESSION_ID:-}\" \"\${PI_CODING_AGENT_DIR:-}\"'" > "$T/agent-env"
        ;;
      *) : ;;
    esac
  }
  ( cd "$T" && cmd_run orchestrator --repo widget --profile codexomp ) >/dev/null 2>&1
  cat "$T/agent-env" 2>/dev/null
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

_lane_model_setup() {
  _ws_solo bundle
  mkdir -p "$T/.cel/solo/bundle/lane-ui"
  printf 'claude-lane\n' > "$T/.cel/solo/bundle/lane-ui/launch-profile"
  profile_resolve() { PROFILE_RUNTIME=claude; PROFILE_MODEL=claude-opus-5-5; PROFILE_THINKING=medium; [ "$2" != bad ] || PROFILE_VETO=vetoed; }
  _run_agent_start() { :; }; _run_mark_launch() { :; }; pane_label_set() { :; }; tab_label_set() { :; }
  herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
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

# A NEW LANE IS A FOLDER CLAUDE CODE HAS NEVER SEEN. Its folder-trust prompt
# defaults to "No, exit", so the first stray keystroke ended the lane. The
# launch records trust where Claude Code itself reads it (projects[<dir>]
# .hasTrustDialogAccepted in ${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json), for
# the lane's own directory only, before the agent starts - and leaves every
# other byte of meaning in that file alone.
_lane_claude_config() { # -> CLAUDE_CONFIG_DIR under $T, and $T/bin on PATH
  export CLAUDE_CONFIG_DIR="$T/claude-config"; mkdir -p "$CLAUDE_CONFIG_DIR" "$T/bin"
  PATH="$T/bin:$PATH"
}
_lane_dirs() { # -> the lane's directory as given and as resolved, one per line, unique
  local d="$T/.cel/solo/bundle/lane-ui"
  { printf '%s\n' "$d"; (cd "$d" && pwd -P); } | sort -u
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

# ------------------------------------------------ the box agent budget, reviewers
# A NEW reviewer is admitted against the box-wide helper budget; at the limit
# it is refused before any checkout or pane exists. Product agents beside it
# are never counted.
_roster_of() { # <n> [products] -> a roster of n idle helpers (reviewers) and that many product agents
  jq -cn --argjson n "$1" --argjson p "${2:-0}" '{result:{agents:(
    [range($n) | {name:("a\(.)-pr-\(.)-review"), pane_id:("w2:p\(.)"), cwd:"/elsewhere", agent_status:"idle"}]
    + [range($p) | {name:("p\(.)-orch"), pane_id:("w3:p\(.)"), cwd:"/elsewhere", agent_status:"idle"}])}}'
}
test_reviewer_launch_is_refused_at_the_box_agent_budget() {
  _ws_pr_fixture
  export ROSTER; ROSTER="$(_roster_of 8 10)"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") printf '%s\n' "$ROSTER" ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info"|"agent start") _fake_pane "$@" ;;
      *) : ;;
    esac
  }
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "reviewer started over the budget: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "box agent budget: 8 helper agents live, the limit is 8"
  ! grep -q "agent start" "$HERDR_LOG" || { echo "a reviewer process started over the budget"; rm -rf "$T"; return 1; }
  [ ! -e "$(reviewer_checkout_path widget 12)" ] || { echo "a checkout was made for a refused reviewer"; rm -rf "$T"; return 1; }
  # under the limit the same launch is admitted, ten product agents beside it
  ROSTER="$(_roster_of 7 10)"; : > "$HERDR_LOG"
  (cd "$T" && cmd_run reviewer --repo widget --pr 12) >/dev/null 2>&1
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-review"
  reviewer_checkout_release widget 12
  rm -rf "$T"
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
# THE POLICY PICKS THE EXTRA REVIEWERS: a plain `cel agent start reviewer` starts the
# plain reviewer and every extra one whose paths match a file the PR touches,
# and says which and why; one whose paths match nothing is not started.
_ws_extra_policy() {
  cat >> "$T/workspace.yaml" <<'YAML'
  extra:
    - focus: security
      paths: ['lib/auth/**', '**/*token*']
    - focus: db-migration
      paths: ['migrations/**']
YAML
}
test_plain_reviewer_starts_every_extra_reviewer_the_policy_requires() {
  _ws_pr_fixture; _ws_extra_policy
  export PR_FILES='[[{"filename":"lib/auth/login.ts","status":"modified"},{"filename":"README.md","status":"modified"}]]'
  gh() {
    case "$*" in
      *"pulls/12/files"*) printf '%s\n' "$PR_FILES" ;;
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "refused: $out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-review --kind pi" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-review-security --kind pi" || { rm -rf "$T"; return 1; }
  ! grep -q "agent start widget-pr-12-review-db-migra" "$HERDR_LOG" || { echo "started a reviewer no file asked for"; rm -rf "$T"; return 1; }
  assert_contains "$out" 'security reviewer for widget#12: review.extra: lib/auth/login.ts matches "lib/auth/**"' || { rm -rf "$T"; return 1; }
  reviewers_find "$T" widget 12 >/dev/null && reviewers_find "$T" widget 12 security >/dev/null \
    || { echo "the two reviewers are not both recorded"; rm -rf "$T"; return 1; }
  # asked again, both are reused: nothing new starts
  : > "$HERDR_LOG"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") reviewers_rows | jq -c '{result:{agents:[.[] | {name:.agent, pane_id:.pane, cwd:.checkout, agent_status:"idle"}]}}' ;;
      *) : ;;
    esac
  }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "reuse refused: $out"; rm -rf "$T"; return 1; }
  ! grep -q "agent start" "$HERDR_LOG" || { echo "a second call started another reviewer"; rm -rf "$T"; return 1; }
  assert_contains "$out" "security reviewer for widget#12 is already running" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_plain_reviewer_with_no_matching_path_starts_no_extra_one() {
  _ws_pr_fixture; _ws_extra_policy
  gh() {
    case "$*" in
      *"pulls/12/files"*) printf '%s\n' '[[{"filename":"docs/guide.md"}]]' ;;
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
  # a dry run asks the forge nothing and names what the policy could add
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"
  assert_contains "$out" "extra reviewers: review.extra may add db-migration, security" || { rm -rf "$T"; return 1; }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "refused: $out"; rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^agent start' "$HERDR_LOG")" 1 || { rm -rf "$T"; return 1; }
  assert_contains "$out" "no extra reviewer for widget#12: no file it touches matches review.extra (db-migration, security)"
  rm -rf "$T"
}
test_plain_reviewer_refuses_a_malformed_policy_before_starting_anything() {
  _ws_pr_fixture
  printf '  extra:\n    - focus: security\n      path: [lib/**]\n' >> "$T/workspace.yaml"
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a malformed policy started reviewers: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "unknown key(s) path"
  ! grep -q "agent start" "$HERDR_LOG" || { rm -rf "$T"; return 1; }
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

# ------------------------------------------- QA agents (--qa, review.extra kind: qa)
# A QA agent is an extra agent of its own kind: the pr-qa role (it uses the
# change, it does not read it), the qa focus pack, its own alias, checkout,
# role file and registry row, launched as a reviewer (CEL_ROLE=reviewer) and
# told the exact preview and verdict commands for its head.
test_qa_agent_gets_its_role_pack_alias_checkout_and_row() {
  _ws_pr_fixture
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --qa browser 2>&1)" \
    || { echo "qa agent refused: $out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-qa-browser --kind pi" || { rm -rf "$T"; return 1; }
  assert_eq "$(grep -c '^agent start' "$HERDR_LOG")" 1 || { echo "--qa started more than its own agent"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "CEL_INBOX_ME=widget-pr-12-qa-browser" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "CEL_ROLE=reviewer" || { rm -rf "$T"; return 1; }
  local body; body="$(cat "$T/.cel/reviews/pr-12/qa-browser.role-reviewer.md")" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "You do not review the code" || { echo "not the pr-qa role"; rm -rf "$T"; return 1; }
  assert_contains "$body" "# qa focus: browser" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "cel serve preview widget#12 --qa browser --head $HEAD_SHA" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "--by widget-pr-12-qa-browser --qa browser" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "<approved|changes|blocked>" || { rm -rf "$T"; return 1; }
  assert_contains "$body" "--evidence" || { rm -rf "$T"; return 1; }
  local row; row="$(reviewers_find "$T" widget 12 browser qa)" || { echo "no row for the qa agent"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.agent, .kind, .focus] | join(" ")' <<<"$row")" "widget-pr-12-qa-browser qa browser" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r .checkout <<<"$row")" "$T/reviews/widget-pr-12-qa-browser" || { rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$T/reviews/widget-pr-12-qa-browser" rev-parse HEAD)" "$HEAD_SHA" || { rm -rf "$T"; return 1; }
  # neither the plain reviewer's slot nor a review extra's
  assert_fails reviewers_find "$T" widget 12 || { rm -rf "$T"; return 1; }
  assert_fails reviewers_find "$T" widget 12 browser || { rm -rf "$T"; return 1; }
  # its release stops its preview and removes its checkout
  preview_qa_stop() { printf 'qa-preview-stop %s\n' "$*" >> "$HERDR_LOG"; }
  reviewer_checkout_release widget 12 "" browser qa
  [ ! -e "$T/reviews/widget-pr-12-qa-browser" ] || { echo "the qa checkout outlived its release"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "qa-preview-stop widget 12 browser" || { echo "release left the qa preview running"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_qa_agent_flags_are_refused_where_they_do_not_belong() {
  _ws_pr_fixture
  local out rc=0
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --qa security 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a reviewer pack launched as qa: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no qa focus 'security' - have: browser exploratory mobile-device" || { rm -rf "$T"; return 1; }
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --qa browser --focus security 2>&1)" \
    && { echo "--qa and --focus together launched"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--focus and --qa name two different agents" || { rm -rf "$T"; return 1; }
  out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --qa browser --dry-run 2>&1)" \
    && { echo "--qa accepted for an orchestrator"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--qa names a PR's QA agent" || { rm -rf "$T"; return 1; }
  ! grep -q "agent start" "$HERDR_LOG" || { rm -rf "$T"; return 1; }
  # a QA agent is a helper like any reviewer: counted, and held at the budget
  export ROSTER; ROSTER="$(_roster_of 7 | jq -c '.result.agents += [{name:"gizmo-pr-3-qa-browser", pane_id:"w4:p1", cwd:"/elsewhere", agent_status:"idle"}]')"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in "agent list") printf '%s\n' "$ROSTER" ;; *) : ;; esac
  }
  rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --qa browser 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "qa agent started over the budget: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "box agent budget: 8 helper agents live, the limit is 8" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# THE POLICY STARTS QA AGENTS TOO: a plain `cel agent start reviewer` on a PR that
# touches UI paths starts the plain reviewer and the QA agent, says why, and
# reuses both when asked again.
test_plain_reviewer_starts_the_qa_agents_the_ui_paths_require() {
  _ws_pr_fixture
  cat >> "$T/workspace.yaml" <<'YAML'
  extra:
    - kind: qa
      focus: browser
      paths: ['web/**', '**/*.tsx', '**/*.css']
    - focus: security
      paths: ['lib/auth/**']
YAML
  gh() {
    case "$*" in
      *"pulls/12/files"*) printf '%s\n' '[[{"filename":"src/Login.tsx","status":"modified"},{"filename":"README.md","status":"modified"}]]' ;;
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"
  assert_contains "$out" "extra reviewers: review.extra may add qa browser, security" || { rm -rf "$T"; return 1; }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "refused: $out"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-review --kind pi" || { rm -rf "$T"; return 1; }
  assert_contains "$(cat "$HERDR_LOG")" "agent start widget-pr-12-qa-browser --kind pi" || { rm -rf "$T"; return 1; }
  ! grep -q "agent start widget-pr-12-review-security" "$HERDR_LOG" || { echo "started a reviewer no file asked for"; rm -rf "$T"; return 1; }
  assert_contains "$out" 'browser QA agent for widget#12: review.extra: src/Login.tsx matches "**/*.tsx"' || { rm -rf "$T"; return 1; }
  reviewers_find "$T" widget 12 >/dev/null && reviewers_find "$T" widget 12 browser qa >/dev/null \
    || { echo "the reviewer and the qa agent are not both recorded"; rm -rf "$T"; return 1; }
  : > "$HERDR_LOG"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") reviewers_rows | jq -c '{result:{agents:[.[] | {name:.agent, pane_id:.pane, cwd:.checkout, agent_status:"idle"}]}}' ;;
      *) : ;;
    esac
  }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 2>&1)" || { echo "reuse refused: $out"; rm -rf "$T"; return 1; }
  ! grep -q "agent start" "$HERDR_LOG" || { echo "a second call started another agent"; rm -rf "$T"; return 1; }
  assert_contains "$out" "browser QA agent for widget#12 is already running" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# ITS MODEL: role_profiles.qa, else role_profiles.reviewer, else review.model.
test_qa_agent_model_is_role_profiles_qa_else_reviewer() {
  _ws_pr_fixture
  cat >> "$T/workspace.yaml" <<'YAML'
worker_profiles:
  rv: { runtime: pi, model: claude-sonnet-5-5 }
  qa-eyes: { runtime: pi, model: claude-sonnet-4-6 }
role_profiles:
  reviewer: rv
  qa: qa-eyes
YAML
  local out
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --qa browser --dry-run 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "claude-sonnet-4-6" || { echo "qa did not take role_profiles.qa"; rm -rf "$T"; return 1; }
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --focus security --dry-run 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "claude-sonnet-5-5" || { echo "a focus reviewer took the qa binding"; rm -rf "$T"; return 1; }
  yq -y -i 'del(.role_profiles.qa)' "$T/workspace.yaml"
  out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --qa browser --dry-run 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "claude-sonnet-5-5" || { echo "qa did not fall back to role_profiles.reviewer"; rm -rf "$T"; return 1; }
  rm -rf "$T"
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

# ------------------------------------------- team members: cel agent start member
# `cel agent start member` is cel team add's launcher. It starts nothing without the
# one-time token cel team add writes, spends it, launches the member row's
# exact identity and confirms the native agent before it says so.
_team_fixture() { # <role> -> $T workspace, team "login", member $ALIAS reserved; $BASE_SHA
  local role="${1:-builder}"
  _ws
  export CEL_REX_STATE="$T/rex" CEL_CONFIG_FILE="$T/config.yaml" CLAUDE_CONFIG_DIR="$T/claude"
  export HERDR_WORKSPACE_ID=w1 HERDR_LOG="$T/herdr.log" CEL_MEMBER_CONFIRM_MS=300
  mkdir -p "$T/rex" "$T/claude"; : > "$HERDR_LOG"
  local g=(git -c user.email=t@t -c user.name=t)
  ORIGIN="$T/origin"; mkdir -p "$ORIGIN"
  git -C "$ORIGIN" init -q -b main
  "${g[@]}" -C "$ORIGIN" commit -q --allow-empty -m base
  BASE_SHA="$(git -C "$ORIGIN" rev-parse HEAD)"
  "${g[@]}" -C "$ORIGIN" commit -q --allow-empty -m 'main moved on'
  rm -rf "$T/repos/widget"; git clone -q "$ORIGIN" "$T/repos/widget"
  ALIAS="widget-login-$role"; TD="$T/.cel/teams/login"
  mkdir -p "$TD/members" "$TD/launch"
  local branch="" wt="" base=""
  if [ "$role" = builder ]; then branch="team/login/builder"; wt="$TD/wt/$ALIAS"; base="$BASE_SHA"; fi
  jq -n --arg a "$ALIAS" --arg r "$role" --arg b "$branch" --arg w "$wt" --arg s "$base" \
    '{feature:"login", product:"widget", workspace:"alpha", lead:"widget-orch", repos:["widget"], state:"open",
      members:[{alias:$a, role:$r, focus:"backend", repo:"widget", branch:$b, worktree:$w, base_sha:$s,
                owns:["src/**"], state:"reserved", model:"", created:"2026-11-08T00:00:00Z"}]}' > "$TD/team.json"
  printf '# Scope packet for %s\nBuild the login backend.\n' "$ALIAS" > "$TD/members/$ALIAS.md"
  _team_token
  printf '[]' > "$T/started.json"
  _team_fixture_herdr
}
# herdr: the roster shows what `agent start` started, in the pane it was given.
_team_fixture_herdr() {
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list")
        [ ! -f "$T/herdr-down" ] || return 1
        jq -c '{result:{agents:.}}' "$T/started.json" ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "agent start")
        _fake_pane "$@" || return 1
        if [ -z "${TEAM_NO_SHOW:-}" ]; then
          jq -c --arg n "$3" --arg p "$7" '. + [{name:$n, pane_id:$p, cwd:"x", agent_status:"idle"}]' \
            "$T/started.json" > "$T/started.tmp" && mv "$T/started.tmp" "$T/started.json"
        fi ;;
      *) : ;;
    esac
  }
}
_team_token() { # a fresh valid token for $ALIAS
  (umask 077; printf '%s\n' "0123456789abcdef0123456789abcdef" > "$TD/launch/$ALIAS.token")
  chmod 600 "$TD/launch/$ALIAS.token"
}
_member_run() { (cd "$T" && cmd_run member --team login --member "$ALIAS") 2>&1; }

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
# The team fixture's herdr, also running the typed line against $T/probe.
_member_probe_herdr() {
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") jq -c '{result:{agents:.}}' "$T/started.json" ;;
      "tab list") printf '{"result":{"tabs":[]}}' ;;
      "tab create") printf '{"result":{"root_pane":{"pane_id":"w1:p9"}}}' ;;
      "pane get"|"pane process-info") _fake_pane "$@" ;;
      "pane send-text") MEMBER_TYPED="$4" ;;
      "agent start")
        _fake_pane "$@" || return 1
        bash -c "$MEMBER_TYPED $T/probe"
        jq -c --arg n "$3" --arg p "$7" '. + [{name:$n, pane_id:$p, cwd:"x", agent_status:"idle"}]' \
          "$T/started.json" > "$T/started.tmp" && mv "$T/started.tmp" "$T/started.json" ;;
      *) : ;;
    esac
  }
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

# ---------------------------------------------- member_retire: the exact pane
_retire_fixture() { # $ALIAS live in w1:p9, its process carrying <env...> (@T@ = the workspace)
  _team_fixture builder
  jq -cn --arg a "$ALIAS" '[{name:$a, pane_id:"w1:p9", cwd:"x", agent_status:"idle"}]' > "$T/started.json"
  export CEL_PROC_DIR="$T/proc"; mkdir -p "$CEL_PROC_DIR/777"
  local e
  { printf '%s\0' HERDR_PANE_ID=w1:p9; for e in "$@"; do printf '%s\0' "${e//@T@/$T}"; done; } > "$CEL_PROC_DIR/777/environ"
  herdr() {
    printf '%s\n' "$*" >> "$HERDR_LOG"
    case "$1 $2" in
      "agent list") jq -c '{result:{agents:.}}' "$T/started.json" ;;
      "pane process-info") printf '{"result":{"process_info":{"pane_id":"w1:p9","shell_pid":4242,"foreground_process_group_id":777,"foreground_processes":[{"pid":777}]}}}' ;;
      "pane close") printf '[]' > "$T/started.json" ;;
      *) : ;;
    esac
  }
}
test_member_retire_closes_the_proven_pane() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  local out rc=0
  out="$(member_retire "$T" login "$ALIAS" 2>&1)" || rc=$?
  assert_eq "$rc" 0
  assert_contains "$(cat "$HERDR_LOG")" "pane close w1:p9"
  # already gone is not an error
  rc=0; member_retire "$T" login "$ALIAS" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0
  rm -rf "$T"
}
test_member_retire_refuses_an_unproven_pane() {
  local env
  for env in "CEL_TEAM_MEMBER=widget-login-qa" "CEL_TEAM=other"; do
    _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder" "$env"
    local out rc=0
    out="$(member_retire "$T" login "$ALIAS" 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { rm -rf "$T"; return 1; }
    assert_contains "$out" "cannot be proven"
    ! grep -q "pane close" "$HERDR_LOG" || { echo "closed an unproven pane ($env)"; rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
  # a reviewer's process in that pane is not the member either
  _retire_fixture CEL_ROLE=reviewer CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  assert_eq "$(member_retire "$T" login "$ALIAS" >/dev/null 2>&1; echo $?)" 1
  rm -rf "$T"
}
test_member_retire_keeps_an_unpushed_worktree_and_removes_a_pushed_one() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  local wt="$TD/wt/$ALIAS" out g=(git -c user.email=t@t -c user.name=t)
  git -C "$T/repos/widget" worktree add -q -b team/login/builder "$wt" "$BASE_SHA"
  "${g[@]}" -C "$wt" commit -q --allow-empty -m 'member work'
  out="$(member_retire "$T" login "$ALIAS" 2>&1)"
  assert_contains "$out" "kept worktree $wt (1 commit(s) origin does not have)"
  [ -d "$wt" ] || { echo "an unpushed worktree was removed"; rm -rf "$T"; return 1; }
  git -C "$wt" push -q origin team/login/builder 2>/dev/null
  printf 'scratch\n' > "$wt/dirty.txt"
  out="$(member_retire "$T" login "$ALIAS" 2>&1)"
  assert_contains "$out" "uncommitted changes"
  rm -f "$wt/dirty.txt"
  out="$(member_retire "$T" login "$ALIAS" 2>&1)"
  [ ! -e "$wt" ] || { echo "a clean pushed worktree was kept: $out"; rm -rf "$T"; return 1; }
  ! git -C "$T/repos/widget" show-ref --verify -q refs/heads/team/login/builder \
    || { echo "the pushed local branch was kept"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A launch that failed after its worktree was cut leaves a checkout at the
# base with nothing origin lacks: retiring it removes the worktree AND the
# branch, so a relaunch is not refused for "branch exists".
test_member_retire_cleans_a_worktree_still_at_its_base() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  printf '[]' > "$T/started.json"
  local wt="$TD/wt/$ALIAS" out
  git -C "$T/repos/widget" worktree add -q -b team/login/builder "$wt" "$BASE_SHA"
  out="$(member_retire "$T" login "$ALIAS" 2>&1)"
  [ ! -e "$wt" ] || { echo "a worktree at its base was kept: $out"; rm -rf "$T"; return 1; }
  ! git -C "$T/repos/widget" show-ref --verify -q refs/heads/team/login/builder \
    || { echo "the base-only branch was kept"; rm -rf "$T"; return 1; }
  _team_token; jq '.members[0].state = "reserved"' "$TD/team.json" > "$TD/t" && mv "$TD/t" "$TD/team.json"
  _team_fixture_herdr
  local rc=0; _member_run >/dev/null || rc=$?
  assert_eq "$rc" 0
  rm -rf "$T"
}
test_member_retire_keep_never_touches_the_worktree() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  local wt="$TD/wt/$ALIAS" out rc=0
  git -C "$T/repos/widget" worktree add -q -b team/login/builder "$wt" "$BASE_SHA"
  out="$(member_retire "$T" login "$ALIAS" --keep 2>&1)" || rc=$?
  assert_eq "$rc" 0
  assert_contains "$(cat "$HERDR_LOG")" "pane close w1:p9"
  assert_contains "$out" "kept worktree $wt (--keep)"
  [ -d "$wt" ] || { echo "--keep removed the worktree"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_member_retire_refuses_when_the_inventory_is_unreadable() {
  _retire_fixture CEL_ROLE=member CEL_WORKSPACE=@T@ CEL_TEAM=login "CEL_TEAM_MEMBER=widget-login-builder"
  herdr() { printf '%s\n' "$*" >> "$HERDR_LOG"; return 1; }
  local out rc=0
  out="$(member_retire "$T" login "$ALIAS" 2>&1)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "unreadable"
  rm -rf "$T"
}

# THE REPO REVIEWER (docs/pipelines.md "The repo reviewer"): widget's
# pipeline, its recurring job `review` with role <role> (default reviewer).
_repo_reviewer_pipeline() { # <ws> [role]
  mkdir -p "$1/.cel/pipelines"
  cat >"$1/.cel/pipelines/widget.yaml" <<YAML
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: land
    kind: script
    run: 'true'
recurring:
  - id: review
    trigger: pr_head
    role: ${2:-reviewer}
YAML
}
# Its job record says it is launching <key> (asked for by <author>).
_repo_reviewer_launching() { # <ws> <key> [author]
  local d="$1/.cel/recurring/widget/review"
  mkdir -p "$d"
  jq -cn --arg k "$2" --arg a "${3:-}" '{event:"queued", key:$k, what:"w", at:"2026-12-09T10:00:00Z"} + (if $a != "" then {author:$a} else {} end)' >>"$d/events.jsonl"
  jq -cn --arg k "$2" '{event:"launching", key:$k, seq:1, what:"w", at:"2026-12-09T10:00:01Z"}' >>"$d/events.jsonl"
}

# A plain `cel agent start reviewer` of a PR whose product has a repo
# reviewer queues the PR at its head as one of its jobs, naming the agent
# that asked - and opens no pane and writes no reviewer row.
test_repo_reviewer_takes_the_plain_review_queued_with_its_author_and_no_pane() {
  _ws_pr_fixture; _repo_reviewer_pipeline "$T"
  local out rc=0 ev="$T/.cel/recurring/widget/review/events.jsonl"
  out="$(cd "$T" && CEL_ROLE=solo CEL_INBOX_ME=widget-lane _cmd_run_in_subshell reviewer --repo widget --pr 12 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "queued widget#12@$HEAD_SHA for widget-job-review" || { _ws_gateway_clean; return 1; }
  ! grep -qE '^(tab create|agent start)' "$HERDR_LOG" || { echo "a pane was opened for the PR: $(cat "$HERDR_LOG")"; _ws_gateway_clean; return 1; }
  assert_eq "$(reviewers_rows | jq length)" 0 || { _ws_gateway_clean; return 1; }
  assert_eq "$(jq -c 'select(.event == "queued") | [.key, .author, .base]' "$ev")" "[\"widget#12@$HEAD_SHA\",\"widget-lane\",\"main\"]" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# A product with no repo reviewer - its pipeline's recurring job is a lane -
# still gets the PR's own reviewer pane, recorded as before.
test_repo_reviewer_absent_the_plain_review_opens_its_own_pane() {
  _ws_pr_fixture; _repo_reviewer_pipeline "$T" solo
  ( cd "$T" && cmd_run reviewer --repo widget --pr 12 ) >/dev/null 2>&1 || { echo "the PR's own reviewer did not start"; _ws_gateway_clean; return 1; }
  grep -q '^tab create' "$HERDR_LOG" || { echo "no pane opened"; _ws_gateway_clean; return 1; }
  assert_eq "$(reviewers_find "$T" widget 12 | jq -r .agent)" widget-pr-12-review || { _ws_gateway_clean; return 1; }
  [ ! -e "$T/.cel/recurring/widget/review/events.jsonl" ] || { echo "a job was queued"; _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# A PR whose own reviewer is still live keeps it: no session of the repo
# reviewer may read that reviewer's mailbox beside it.
test_repo_reviewer_leaves_a_pr_to_its_own_live_reviewer() {
  _ws_review; _reviewers_fixture; _repo_reviewer_pipeline "$T"
  _run_stub_roster "$T/repos/widget" widget-pr-12-review
  reviewers_record "$T" widget 12 wQ:p1 widget-pr-12-review
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 12 --dry-run 2>&1)"
  assert_contains "$out" "reusing it" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" wQ:p1 || { rm -rf "$T"; return 1; }
  ! printf '%s' "$out" | grep -q 'would be queued' || { echo "queued beside a live reviewer: $out"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# `--job` starts only the review its job record is launching: another PR's,
# or none, is refused; and so is one whose PR's own reviewer is live.
test_repo_reviewer_job_launch_refuses_another_pr_none_and_a_live_own_reviewer() {
  _ws_review; _reviewers_fixture; _repo_reviewer_pipeline "$T"
  local out rc=0 sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --job review --dry-run 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "started with no job launching: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "it is launching none" || { rm -rf "$T"; return 1; }
  _repo_reviewer_launching "$T" "widget#7@$sha"
  rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --job review --dry-run 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "started another PR's review: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "is launching widget#7@$sha, not widget#12" || { rm -rf "$T"; return 1; }
  _repo_reviewer_launching "$T" "widget#12@$sha"
  _run_stub_roster "$T/repos/widget" widget-pr-12-review
  rc=0; out="$(cd "$T" && _cmd_run_in_subshell reviewer --repo widget --pr 12 --job review 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "started beside the PR's own reviewer: $out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "own reviewer widget-pr-12-review is live" || { rm -rf "$T"; return 1; }
  [ ! -e "$T/.cel/solo/widget/lane-job-review/review" ] || { echo "a checkout was made"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# What a review's screen matches (lib/pipeline.sh pipeline_job_reviewed):
# each line of its PR's diff and of the mail its review alias sent since it
# started - its findings - and nobody else's mail, nor its own from before.
test_repo_reviewer_screen_text_holds_its_diff_and_the_findings_it_mailed() {
  _ws
  local g=(git -c user.email=t@t -c user.name=t) o="$T/origin" head out
  mkdir -p "$o" && git -C "$o" init -q -b main
  printf 'base\n' >"$o/a.txt" && git -C "$o" add a.txt && "${g[@]}" -C "$o" commit -q -m base
  git -C "$o" checkout -q -b change
  printf 'base\nthe one line this change adds to a.txt\n' >"$o/a.txt" && "${g[@]}" -C "$o" commit -q -am change
  head="$(git -C "$o" rev-parse HEAD)"; git -C "$o" checkout -q main
  rm -rf "$T/repos/widget"; git clone -q "$o" "$T/repos/widget"
  export CEL_INBOX_DIR="$T/inbox"; mkdir -p "$CEL_INBOX_DIR"
  {
    jq -cn '{id:"1", ts:"2099-01-01T00:00:00Z", to:"widget-orch", from:"widget-pr-12-review", kind:"status", message:"finding: the retry loop in a.txt never backs off"}'
    jq -cn '{id:"2", ts:"2099-01-01T00:00:01Z", to:"widget-orch", from:"widget-pr-13-review", kind:"status", message:"another PR finding that must not count here"}'
    jq -cn '{id:"3", ts:"1970-01-01T00:00:01Z", to:"widget-orch", from:"widget-pr-12-review", kind:"status", message:"an older finding from before this review began"}'
  } >"$CEL_INBOX_DIR/$(ws_name "$T").jsonl"
  out="$( . "$CEL_ROOT/lib/pipeline.sh" && pipeline_job_reviewed "$T" widget 12 "$head" main 1000 )" \
    || { echo "no text: $out"; unset CEL_INBOX_DIR; rm -rf "$T"; return 1; }
  assert_eq "$(jq -c '.text' <<<"$out")" '["the one line this change adds to a.txt","finding: the retry loop in a.txt never backs off"]' \
    || { unset CEL_INBOX_DIR; rm -rf "$T"; return 1; }
  unset CEL_INBOX_DIR; rm -rf "$T"
}

# A SHARED AGENT'S JOB (docs/shared-agents.md "A job's session"): the box
# declares shared:reviewer and shared:qa (focus browser).
_shared_box() {
  mkdir -p "$XDG_DATA_HOME/cel/shared"
  cat >"$XDG_DATA_HOME/cel/shared/agents.yaml" <<'YAML'
version: 1
agents:
  - name: reviewer
    kind: reviewer
    about: Reviews a run's PR at its exact head, for any product.
  - name: qa
    kind: qa
    focus: browser
    about: Uses the change at its head in a browser.
YAML
}
# <product>'s record of shared:<agent> in workspace <ws> says it is
# launching job <seq>, <key>.
_shared_launching() { # <ws> <product> <key> <seq> [agent]
  local d="$1/.cel/shared/${5:-reviewer}/$2"
  mkdir -p "$d"
  jq -cn --arg k "$3" '{event:"queued", run:"r1", step:"review", round:1, key:$k, at:"2026-12-10T10:00:00Z"}' >>"$d/events.jsonl"
  jq -cn --arg k "$3" --argjson s "$4" '{event:"launching", key:$k, seq:$s, at:"2026-12-10T10:00:01Z"}' >>"$d/events.jsonl"
}
# A second workspace, beta, after _ws_pr_fixture's alpha: its one repo (and
# product) gadget, whose PR 12 is at $GADGET_HEAD; the stand-in forge answers
# for both.
_shared_gadget_ws() {
  T2="$(mktemp -d)"
  sed -e 's/^name: alpha/name: beta/' -e 's/widget/gadget/g' "$T/workspace.yaml" >"$T2/workspace.yaml"
  local g=(git -c user.email=t@t -c user.name=t) o="$T2/origin"
  mkdir -p "$o" && git -C "$o" init -q -b main
  "${g[@]}" -C "$o" commit -q --allow-empty -m 'gadget base'
  git -C "$o" checkout -q -b pr-head
  "${g[@]}" -C "$o" commit -q --allow-empty -m 'the gadget change under review'
  GADGET_HEAD="$(git -C "$o" rev-parse HEAD)"
  git -C "$o" update-ref refs/pull/12/head "$GADGET_HEAD"
  git -C "$o" checkout -q main
  git clone -q "$o" "$T2/repos/gadget"
  gh() {
    case "$*" in
      *"pr view"*gadget*|*gadget*"pr view"*) jq -n --arg h "$GADGET_HEAD" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *"pr view"*) jq -n --arg h "$HEAD_SHA" '{number:12, state:"OPEN", headRefOid:$h, baseRefName:"main"}' ;;
      *) return 1 ;;
    esac
  }
}
# Rex stands in: each launch appends its name, folder and inbox to
# $T/launches, its whole line (prefix and arguments) to $T/line-<name>, and
# what its runtime starts with ($T/probe, _probe_runtime) to $T/launch-env.
_shared_rex_capture() {
  _rex_preflight() { :; }
  _rex_launch() {
    printf '%s\t%s\t%s\n' "$1" "$3" "${_REX_INBOX:-}" >>"$T/launches"
    printf '%s\n' "$5 ${*:6}" >"$T/line-$1"
    bash -c "$5 $T/probe" && cat "$T/agent-env" >>"$T/launch-env" && printf '\n' >>"$T/launch-env"
    _REX_PANE=rex/s1/b1
  }
}
_shared_clean() { rm -rf "$T2"; _ws_gateway_clean; }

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

# --- Claude Code through the gateway ---------------------
# A `via: gateway` claude profile launches with Claude Code's gateway env: the
# base URL and the key as a launch-scoped substitution (never written), one
# generated --settings JSON that keeps the runtime's three hooks and carries
# the route's model env, and --model spelled the way the gateway serves it.
_claude_gw_ws() {
  _ws
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  gcl: { runtime: claude, model: claude-opus-5-5, via: gateway }
  gclspell: { runtime: claude, model: work/claude-opus-5-5, via: gateway }
  gcln: { runtime: claude, model: claude-opus-5-5 }
YAML
  _gw_state
  printf 'claude-test-api-key\n' >"$GWT/state/api-key"
  printf '{"type":"claude","account_uuid":"uuid-w","prefix":"omp"}' >"$GWT/state/auth/claude-11111111-w@example.com.json"
  printf '{"type":"claude","account_uuid":"uuid-p","prefix":"omp"}' >"$GWT/state/auth/claude-22222222-p@example.com.json"
  printf '  omp_include_all: true\n' >>"$CEL_CONFIG_FILE"
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models)
    if [ -e "$CEL_GATEWAY_STATE/pools-applied.json" ]; then
      printf '%s\n' '{"data":[{"id":"work/claude-opus-5-5"},{"id":"personal/claude-opus-5-5"},{"id":"work/claude-haiku-5-5"},{"id":"work/claude-sonnet-5-5"},{"id":"work/claude-fable-5"}]}'
    else
      printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"}]}'
    fi ;;
esac
EOS
  _pools_config
  CORE="$(mktemp -d)/core"
}
_claude_launch() { # <profile> [args] - one dry-run launch line, the workspace is $T
  ( cd "$T" && cmd_run orchestrator --repo widget --profile "$1" --dry-run "${@:2}" 2>&1 )
}

# Applied: the pool's model, the gateway's URL and the key as a substitution.
test_claude_gateway_launch_names_the_pool_model_and_the_gateway_env() {
  _claude_gw_ws; _pools_apply
  local out; out="$(_claude_launch gcl)"
  assert_contains "$out" "--model work/claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "ANTHROPIC_BASE_URL=http://127.0.0.1:8319" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -q 'ANTHROPIC_BASE_URL=http://127.0.0.1:8317' <<<"$out" || { echo "an applied launch still names the gateway: $out"; _pools_clean; return 1; }
  assert_contains "$out" "ANTHROPIC_AUTH_TOKEN=****" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -q 'ompgw-claude' <<<"$out" || { echo "a claude launch used the pi route: $out"; _pools_clean; return 1; }
  _pools_clean
}

# Quota reads the actual launch, not a profile that might change afterwards.
test_claude_gateway_launch_hands_rex_the_resolved_model_for_quota() {
  _claude_gw_ws; _pools_apply
  _rex_preflight() { :; }
  _rex_launch() {
    printf '%s\n' "${_REX_CLAUDE_GATEWAY_MODEL:-none}" > "$T/receipt-model"
    printf '%s\n' "${*:6}" > "$T/args"
    _REX_PANE=rex/s1/b1
  }
  local out
  out="$(cd "$T" && _cmd_run_in_subshell orchestrator --repo widget --profile gcl --session-backend rex 2>&1)" \
    || { echo "$out"; _pools_clean; return 1; }
  assert_eq "$(cat "$T/receipt-model")" work/claude-opus-5-5 &&
    assert_contains "$(cat "$T/args")" '--model work/claude-opus-5-5' || { _pools_clean; return 1; }
  _pools_clean
}

# Before apply the bare id is what the gateway serves, exactly as today.
test_claude_gateway_launch_before_apply_keeps_the_bare_model() {
  _claude_gw_ws
  local out; out="$(_claude_launch gcl)"
  assert_contains "$out" "--model claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "ANTHROPIC_AUTH_TOKEN=****" || { _pools_clean; return 1; }
  ! grep -q 'work/claude' <<<"$out" || { echo "pool named before apply: $out"; _pools_clean; return 1; }
  _pools_clean
}

# Exactly one --settings, the static hooks unchanged, the route's env
# inside it - and the aliases name the same pool, so none leaves it.
test_claude_gateway_settings_keep_the_three_hooks_and_carry_the_route_env() {
  _claude_gw_ws; _pools_apply
  local out; out="$(_claude_launch gcl)"
  [ "$(grep -o -- '--settings' <<<"$out" | wc -l)" -eq 1 ] || { echo "not exactly one --settings: $out"; _pools_clean; return 1; }
  local hook
  for hook in SessionStart UserPromptSubmit 'claude-session.sh watch' 'inbox-stop.sh'; do
    assert_contains "$out" "$hook" || { _pools_clean; return 1; }
  done
  assert_contains "$out" "ANTHROPIC_DEFAULT_OPUS_MODEL" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "work/claude-opus-5-6" || { _pools_clean; return 1; }
  assert_contains "$out" "ANTHROPIC_DEFAULT_HAIKU_MODEL" || { _pools_clean; return 1; }
  assert_contains "$out" "work/claude-haiku-5-5" || { _pools_clean; return 1; }
  assert_contains "$out" "ANTHROPIC_DEFAULT_FABLE_MODEL" || { _pools_clean; return 1; }
  assert_contains "$out" "x-session-id" || { _pools_clean; return 1; }
  _pools_clean
}

# A pool-spelled claude model is refused before apply, by name (as a reviewer's
# is): the gateway serves no pool yet.
test_claude_gateway_pool_spelled_model_is_refused_before_apply() {
  _claude_gw_ws
  local out rc=0
  out="$(_claude_launch gclspell)" || rc=$?
  [ "$rc" != 0 ] || { echo "a pool-spelled claude launch was admitted before apply: $out"; _pools_clean; return 1; }
  assert_contains "$out" "pools are not applied on this gateway yet" || { _pools_clean; return 1; }
  _pools_clean
}

# Fail closed: applied, a claude launch that resolves to no pool does not spawn.
test_claude_gateway_launch_without_a_pool_is_vetoed_once_applied() {
  _claude_gw_ws; _pools_apply
  sed -i '/default_pool:/d; /default_overflow:/d' "$CEL_CONFIG_FILE"
  local out rc=0
  out="$(_claude_launch gcl)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude launch with no pool was admitted: $out"; _pools_clean; return 1; }
  assert_contains "$out" " claude-opus-5-5 names no pool and gateway.default_pool is unset" || { printf "%s\n" "$out"; _pools_clean; return 1; }
  ! grep -q -- '--kind' <<<"$out" || { echo "a vetoed claude launch reached the pane"; _pools_clean; return 1; }
  _pools_clean
}

# A claude profile with no via: keeps today's launch exactly while the pools are
# set but not applied: no gateway words, the one static --settings argument. Once
# they apply its launch is refused - the box's own login belongs to no pool
# (test_a_claude_launch_without_via_is_refused_once_pools_apply).
test_claude_profile_without_via_is_byte_identical_until_pools_apply() {
  _claude_gw_ws
  local before after
  before="$(_claude_launch gcln)"
  ! grep -q -E 'ANTHROPIC_|ompgw|celgw' <<<"$before" || { echo "a non-gateway claude launch carries gateway words: $before"; _pools_clean; return 1; }
  [ "$(grep -o -- '--settings' <<<"$before" | wc -l)" -eq 1 ] || { echo "not exactly one --settings: $before"; _pools_clean; return 1; }
  assert_contains "$before" "--model claude-opus-5-5" || { _pools_clean; return 1; }
  _pools_apply
  after="$(_claude_launch gcln)" && { echo "a non-gateway claude launch was admitted once pools applied: $after"; _pools_clean; return 1; }
  assert_contains "$after" "profile gcln has no via: gateway" || { printf '%s\n' "$after"; _pools_clean; return 1; }
  _pools_clean
}

# --- the box's own claude login, once pools apply ---------------------------
# A claude launch with no `via: gateway` runs on the box's own Claude login, which
# no pool holds. Once the pools apply it is refused before anything moves - no role
# file, session claim, stop or pane - and the refusal names the agent, the profile,
# the workspace and its pool, with the fix as its last line (a restart that is
# refused keeps that line as its reason). A dry run refuses it the same way.
# A herdr that makes no pane and logs every call but the roster's: a refused
# launch must leave that log empty.
_box_login_herdr() {
  : >"$T/herdr.log"
  herdr() {
    case "$1 $2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      *) printf 'herdr %s\n' "$*" >>"$T/herdr.log"; return 1 ;;
    esac
  }
}
test_a_claude_launch_without_via_is_refused_once_pools_apply_and_names_the_fix() {
  _claude_gw_ws; _pools_apply
  local out rc=0
  out="$(_claude_launch gcln)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude launch on the box's own login was admitted once pools applied: $out"; _pools_clean; return 1; }
  assert_contains "$out" "cel agent start orchestrator: widget-orch would run claude on the box's own login: profile gcln has no via: gateway" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "workspace alpha bills pool work (gateway.default_pool)" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_eq "$(tail -n 1 <<<"$out")" "Nothing was stopped, claimed, written or started. Fix: add \`via: gateway\` to profile gcln in $T/workspace.yaml, then run this again." \
    || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -q -- '--kind' <<<"$out" || { echo "a refused launch printed a launch line: $out"; _pools_clean; return 1; }
  _pools_clean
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
test_a_claude_restart_without_via_is_refused_before_the_running_agent_is_stopped() {
  _claude_gw_ws; _pools_apply; _box_login_herdr
  local orig; orig="$(declare -f _run_orch_agent)"
  _run_orch_agent() { printf 'widget-orch\tw9:p1\tidle\t/s/orch.jsonl\tclaude\n'; }
  local out rc=0
  out="$(cd "$T" && cmd_run orchestrator --repo widget --profile gcln --restart 2>&1)" || rc=$?
  eval "$orig"; unset -f herdr
  [ "$rc" != 0 ] || { echo "a restart went ahead on the box's own login: $out"; _pools_clean; return 1; }
  assert_contains "$out" "profile gcln has no via: gateway" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  [ ! -s "$T/herdr.log" ] || { echo "the running agent was touched: $(cat "$T/herdr.log")"; _pools_clean; return 1; }
  _pools_clean
}
test_a_claude_lane_without_via_is_refused_once_pools_apply() {
  _ws_products
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  ccl: { runtime: claude, model: claude-opus-5-5 }
YAML
  _pools_gateway; _pools_config; _pools_apply
  local out rc=0
  out="$(cd "$T" && cmd_run solo --product bundle --lane ui --profile ccl --dry-run 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude lane on the box's own login was admitted once pools applied: $out"; _pools_clean; return 1; }
  assert_contains "$out" "cel agent start solo: bundle-ui would run claude on the box's own login: profile ccl has no via: gateway" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "workspace bundled bills pool work (gateway.default_pool)" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}
test_a_claude_team_member_without_via_is_refused_before_its_worktree_is_made() {
  _team_fixture builder
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  ccl: { runtime: claude, model: claude-opus-5-5 }
role_profiles:
  team-builder: ccl
YAML
  _pools_gateway; _pools_config; _pools_apply
  local out rc=0
  out="$(_member_run)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude member on the box's own login was admitted once pools applied: $out"; _pools_clean; rm -rf "$T"; return 1; }
  assert_contains "$out" "cel agent start member: $ALIAS would run claude on the box's own login: profile ccl has no via: gateway" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  [ ! -e "$TD/wt/$ALIAS" ] || { echo "a worktree was made for a refused member"; _pools_clean; return 1; }
  ! grep -q 'agent start' "$HERDR_LOG" || { echo "an agent started for a refused member"; _pools_clean; return 1; }
  _pools_clean
}
# THE CHECK AND THE LAUNCH AGREE. Once pools apply, `cmd_gateway pools --json`
# lists a profile in its unbilled list exactly when a launch that binds it is
# refused on the box's own login. Each binding a launch takes its profile from
# (solo, orchestrator, lead, member, lane) has its own test over the rows that
# separate the cases: the profile's runtime claude, none (the runtime the launch
# defaults to, claude in this workspace) or omp, and via gateway or none. A row the
# check misses, or one it lists that the launch takes, is the bug.
#
# The workspace is built once per binding and each row rewrites only its profile
# lines from that base (a dry run writes nothing). A member's launch is real and
# writes its team state, so a member's rows rebuild the team.
_binding_table_setup() { # <binding> - the workspace, its registry, pools applied
  if [ "$1" = member ]; then _team_fixture builder
  else
    _ws_solo bundle
    herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
    [ "$1" != lead ] || sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
  fi
  cp "$T/workspace.yaml" "$T/.table-base.yaml"
  export CEL_REGISTRY="$T/registry.yaml"; registry_add "$(ws_name "$T")" "$T" ""
  _pools_gateway; _pools_config; _pools_apply
}
_binding_table() { # <binding> - every row of one binding: the check and the launch agree
  local binding="$1" P=gtab runtime via body out rc listed refused tag fails=""
  [ "$binding" = member ] || _binding_table_setup "$binding"
  for runtime in claude empty omp; do
    for via in gateway none; do
      tag="$binding/$runtime/$via"
      [ "$binding" != member ] || _binding_table_setup member
      cp "$T/.table-base.yaml" "$T/workspace.yaml"
      body=""
      [ "$runtime" = empty ] || body="runtime: $runtime"
      if [ "$runtime" = omp ]; then body="${body:+$body, }model: celgw/claude-opus-5-5"; else body="${body:+$body, }model: claude-opus-5-5"; fi
      [ "$via" = none ] || body="${body:+$body, }via: gateway"
      printf 'worker_profiles:\n  %s: { %s }\n' "$P" "$body" >>"$T/workspace.yaml"
      case "$binding" in
        solo|orchestrator|lead) printf 'role_profiles:\n  %s: %s\n' "$binding" "$P" >>"$T/workspace.yaml" ;;
        member) printf 'role_profiles:\n  member: %s\n' "$P" >>"$T/workspace.yaml" ;;
        lane) mkdir -p "$T/.cel/solo/bundle/lane-ui"; printf '%s\n' "$P" >"$T/.cel/solo/bundle/lane-ui/launch-profile" ;;
      esac
      rc=0
      case "$binding" in
        member) out="$(_member_run)" || rc=$? ;;
        solo|lane) out="$(cd "$T" && cmd_run solo --product bundle --lane ui --dry-run 2>&1)" || rc=$? ;;
        orchestrator) out="$(cd "$T" && cmd_run orchestrator --product bundle --dry-run 2>&1)" || rc=$? ;;
        lead) out="$(cd "$T" && cmd_run lead --product bundle --dry-run 2>&1)" || rc=$? ;;
      esac
      listed=0
      jq -e --arg s ".profiles.$P" '[.unbilled[].field | endswith($s)] | any' <<<"$(cmd_gateway pools --json 2>/dev/null)" >/dev/null && listed=1
      refused=0; grep -q "would run claude on the box's own login" <<<"$out" && refused=1
      [ "$listed" = "$refused" ] || fails+="$tag: the check lists it $listed, the launch refuses it $refused"$'\n'
      if [ "$refused" = 1 ]; then
        [ "$rc" != 0 ] || fails+="$tag: refused but rc 0"$'\n'
      else
        # an omp launch can fail on its own catalog check (omp's models.yml), which
        # is not the refusal: only a claude launch must be admitted with rc 0
        [ "$rc" = 0 ] || [ "$runtime" = omp ] || fails+="$tag: admitted but rc $rc: $(tail -n 2 <<<"$out")"$'\n'
      fi
      [ "$binding" != member ] || _pools_clean
    done
  done
  [ "$binding" = member ] || _pools_clean
  [ -z "$fails" ] || { printf '%s' "$fails"; return 1; }
}
test_claude_binding_table_solo_check_and_launch_agree() { _binding_table solo; }
test_claude_binding_table_orchestrator_check_and_launch_agree() { _binding_table orchestrator; }
test_claude_binding_table_lead_check_and_launch_agree() { _binding_table lead; }
test_claude_binding_table_member_check_and_launch_agree() { _binding_table member; }
test_claude_binding_table_lane_check_and_launch_agree() { _binding_table lane; }
# A profile with no via: and an explicit gateway Claude model is the route the
# model names: once pools apply, each general launch path admits it (the refusal
# reads PROFILE_VIA, which the explicit model sets).
test_claude_explicit_gateway_model_is_admitted_without_via_on_each_launch() {
  local what out rc fails=""
  for what in orchestrator lead direct; do
    _ws_solo bundle; export CEL_REGISTRY="$T/registry.yaml"; registry_add bundled "$T" ""
    herdr() { printf '{"result":{"workspace_id":"w9","pane_id":"w9:p1","agents":[]}}\n'; }
    [ "$what" != lead ] || sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
    printf 'worker_profiles:\n  gcln: { runtime: claude, model: claude-opus-5-5 }\n' >>"$T/workspace.yaml"
    _pools_gateway; _pools_config; _pools_apply
    rc=0
    case "$what" in
      orchestrator) out="$(cd "$T" && cmd_run orchestrator --product bundle --profile gcln --model ompgw-claude/claude-opus-5-5 --dry-run 2>&1)" || rc=$? ;;
      lead) out="$(cd "$T" && cmd_run lead --product bundle --profile gcln --model ompgw-claude/claude-opus-5-5 --dry-run 2>&1)" || rc=$? ;;
      direct) out="$(cd "$T" && cmd_run --repo widget --profile gcln --model ompgw-claude/claude-opus-5-5 --dry-run 2>&1)" || rc=$? ;;
    esac
    grep -q "would run claude on the box's own login" <<<"$out" && fails+="$what: refused an explicit gateway model without via"$'\n'
    [ "$rc" = 0 ] || fails+="$what: rc $rc: $(tail -n 2 <<<"$out")"$'\n'
    _pools_clean
  done
  [ -z "$fails" ] || { printf '%s' "$fails"; return 1; }
}
# A team member's own gateway model (cel team add --model) takes the same route
# the general path gives it: its profile has no via:, and the member is admitted.
test_claude_member_explicit_gateway_model_is_admitted_without_via() {
  _team_fixture builder
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  ccl: { runtime: claude, model: claude-opus-5-5 }
role_profiles:
  team-builder: ccl
YAML
  jq --arg a "$ALIAS" '(.members[] | select(.alias == $a)).model = "ompgw-claude/claude-opus-5-5"' "$TD/team.json" > "$TD/t" && mv "$TD/t" "$TD/team.json"
  _pools_gateway; _pools_config; _pools_apply
  local out rc=0
  out="$(_member_run)" || rc=$?
  grep -q "would run claude on the box's own login" <<<"$out" && { echo "a member with an explicit gateway model was refused: $out"; _pools_clean; return 1; }
  [ "$rc" = 0 ] || { echo "the member launch failed (rc $rc): $out"; _pools_clean; return 1; }
  _pools_clean
}
test_a_claude_sandbox_launch_without_via_is_refused_before_the_sandbox_is_made() {
  _claude_gw_ws; _pools_apply
  local out rc=0
  out="$(cd "$T" && cmd_run orchestrator --repo widget --profile gcln --sandbox local-docker --sandbox-models claude-opus-5-5 --dry-run 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude sandbox launch on the box's own login was admitted: $out"; _pools_clean; return 1; }
  assert_contains "$out" "would run claude in sandbox local-docker" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}
test_a_claude_launch_with_via_gateway_is_admitted_once_pools_apply_as_before() {
  _claude_gw_ws; _pools_apply
  local out rc=0
  out="$(_claude_launch gcl)" || rc=$?
  [ "$rc" = 0 ] || { echo "a gateway claude launch was refused once pools applied: $out"; _pools_clean; return 1; }
  assert_contains "$out" "--model work/claude-opus-5-5" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  ! grep -q "box's own login" <<<"$out" || { echo "a gateway launch named the box's login: $out"; _pools_clean; return 1; }
  _pools_clean
}

# A launch that names no profile runs the workspace's default runtime, which is
# claude when it says none (ws-alpha says claude): with pools applied that is the
# box's own login too, and the refusal says which role keys to bind.
test_a_claude_launch_with_no_profile_is_refused_once_pools_apply() {
  _claude_gw_ws; _pools_apply
  local out rc=0
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a profile-less claude launch was admitted once pools applied: $out"; _pools_clean; return 1; }
  assert_contains "$out" "widget-orch would run claude on the box's own login: it names no profile, and claude is the default runtime for orchestrator" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "bind a profile with via: gateway to it (role_profiles.solo or role_profiles.orchestrator) in $T/workspace.yaml" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  _pools_clean
}

# --- pools by workspace: the map is strict ---------------------------------
# A workspace on the map bills its mapped pool, whoever launches for it; a
# launch that names another pool is refused by name. An unmapped workspace and
# core keep the order they always had (the spelled pool, the profile's, then
# the box default).
_pools_other_ws() { # <name> -> a dir holding a copy of the launch workspace, renamed
  local d; d="$(mktemp -d)/$1"; mkdir -p "$d/repos/widget"
  sed "s/^name: alpha\$/name: $1/" "$T/workspace.yaml" >"$d/workspace.yaml"
  printf '%s' "$d"
}
_pools_launch_in() { # <dir> <profile|reviewer> [args] - one dry-run launch line from <dir>
  local dir="$1" what="$2"; shift 2
  if [ "$what" = reviewer ]; then
    ( cd "$dir" && cmd_run reviewer --repo widget --pr 12 --dry-run "$@" 2>&1 )
  else
    ( cd "$dir" && cmd_run orchestrator --repo widget --profile "$what" --dry-run "$@" 2>&1 )
  fi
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
  _run_gateway_env claude gcl 1 sess-before
  assert_eq "${GATEWAY_ENV[0]}" "ANTHROPIC_BASE_URL=http://127.0.0.1:8317" || { _pools_clean; return 1; }
  assert_eq "${GATEWAY_ENV[1]}" "ANTHROPIC_AUTH_TOKEN=\"\$(cat '$(_gateway_key_file)')\"" || { _pools_clean; return 1; }
  _pools_clean
}

# Applied, the words name the door and the launch's workspace door token FILE:
# the pane reads the token when it starts, and the value is in no launch word.
test_applied_claude_words_name_the_door_and_the_workspace_token_file_never_its_value() {
  _claude_gw_ws; _pools_apply
  gateway_door_token_ensure alpha || { _pools_clean; return 1; }
  local tok; tok="$(cat "$(gateway_door_token_file alpha)")"
  PROFILE_POOL_WS=alpha _run_gateway_env claude gcl 1 sess-after || { _pools_clean; return 1; }
  assert_eq "${GATEWAY_ENV[0]}" "ANTHROPIC_BASE_URL=http://127.0.0.1:8319" || { _pools_clean; return 1; }
  assert_eq "${GATEWAY_ENV[1]}" "ANTHROPIC_AUTH_TOKEN=\"\$(cat '$(gateway_door_token_file alpha)')\"" || { _pools_clean; return 1; }
  ! grep -qF "$tok" <<<"${GATEWAY_ENV[*]}" || { echo "the door token is in the launch words"; _pools_clean; return 1; }
  ! grep -qF "$(cat "$(_gateway_key_file)")" <<<"${GATEWAY_ENV[*]}" || { echo "the gateway key is in the launch words"; _pools_clean; return 1; }
  _pools_clean
}

# The dry-run launch line carries the door's URL and the masked token, and the
# token's value is in no line the launch prints.
test_applied_dry_launch_line_never_carries_the_door_token() {
  _claude_gw_ws; _pools_apply
  gateway_door_token_ensure alpha || { _pools_clean; return 1; }
  local tok out; tok="$(cat "$(gateway_door_token_file alpha)")"
  out="$(_claude_launch gcl)"
  assert_contains "$out" "ANTHROPIC_BASE_URL=http://127.0.0.1:8319" || { printf '%s\n' "$out"; _pools_clean; return 1; }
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

# --- a launch's skills view is its product's, whichever kind of launch -------------
# The products workspace (bundle: widget and gadget; lone, an implicit product of its
# own), a skill of bundle's, one of lone's and one of the workspace's, with every view
# linked as ws sync links them. A launch's dry run names the view it gets.
_skv_skill() { # <folder> <name>
  mkdir -p "$1"
  printf -- '---\nname: %s\ndescription: %s skill.\n---\nbody\n' "$2" "$2" > "$1/SKILL.md"
}

# An undeclared repo, added to the products workspace's repos, with its checkout.
_skv_repo() { # <name>
  sed -i "s/^repos:\$/repos:\n  - name: $1\n    url: git@github.com:someone\/$1.git\n    prefix: UN\n    gate: bun test/" "$T/workspace.yaml"
  mkdir -p "$T/repos/$1"
}
_skv_products() { # the products workspace in $T, its skills and their views
  cp "$CEL_ROOT/tests/fixtures/ws-products/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/repos/gadget" "$T/repos/lone"
  printf 'review:\n  runtime: claude\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  _skv_skill "$T/.cel/products/bundle/skills/bundle-only" bundle-only
  _skv_skill "$T/.cel/products/lone/skills/lone-only" lone-only
  _skv_skill "$T/skills/ws-shared" ws-shared
  ws_link_vendored_skills "$T" >/dev/null 2>&1
  # A product's launch asks Rex where its window goes: a Rex with no session, as a box
  # with no product session has. Without it the launch reaches the suite's fence.
  mkdir -p "$T/bin"
  printf '#!/bin/sh\ncase "$*" in *"ls --json"*) echo %s ;; *) exit 1 ;; esac\n' "'{\"sessions\":[]}'" > "$T/bin/rex"
  chmod +x "$T/bin/rex"; export CEL_REX_BIN="$T/bin/rex"
}
_skv_fixture() { _reviewer_gateway_fixture; _skv_products; }
_skv_solo() { # bundle in solo mode: its solo agent, its lanes, and its direct panes
  source "$CEL_ROOT/lib/mode.sh"
  ( cd "$T" && cmd_mode bundle solo --no-restart ) >/dev/null 2>&1
}
_skv_lead() { # bundle has a lead
  sed -i 's/^    orchestrator: auto$/    orchestrator: auto\n    lead: true/' "$T/workspace.yaml"
  printf 'runtime: { orchestrator: omp }\n' >> "$T/workspace.yaml"
}
# The records the repo reviewer's job and the shared agents' jobs launch: widget's PR 12
# at one head, for bundle.
_skv_records() {
  local k="widget#12@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" d="$T/.cel/recurring/bundle/review"
  _shared_box
  _shared_launching "$T" bundle "$k" 3 reviewer
  _shared_launching "$T" bundle "$k" 4 qa
  mkdir -p "$d"
  jq -cn --arg k "$k" '{event:"queued", key:$k, what:"w", at:"2026-12-09T10:00:00Z"}' >> "$d/events.jsonl"
  jq -cn --arg k "$k" '{event:"launching", key:$k, seq:1, what:"w", at:"2026-12-09T10:00:01Z"}' >> "$d/events.jsonl"
}
# A team member of bundle: a reader on widget, its row, scope packet and launch token,
# made by the team fixture and moved to bundle.
_skv_member() {
  _team_fixture qa
  _gw_state
  _reviewer_gateway_stub
  _skv_products
  jq '.product = "bundle"' "$TD/team.json" > "$TD/team.json.tmp" && mv "$TD/team.json.tmp" "$TD/team.json"
}
# One kind of launch's dry run, as the launch line it names.
_skv_kind() { # <kind>
  case "$1" in
    direct-repo)        cmd_run --repo widget --dry-run ;;
    direct-gadget)      cmd_run --repo gadget --dry-run ;;
    direct-lone)        cmd_run --repo lone --dry-run ;;
    orchestrator)       cmd_run orchestrator --product bundle --dry-run ;;
    lead)               cmd_run lead --product bundle --dry-run ;;
    lane)               cmd_run solo --product bundle --lane web --dry-run ;;
    reviewer)           cmd_run reviewer --repo widget --pr 12 --dry-run ;;
    reviewer-qa)        cmd_run reviewer --repo widget --pr 12 --qa browser --dry-run ;;
    reviewer-focus)     cmd_run reviewer --repo widget --pr 12 --focus security --dry-run ;;
    reviewer-job)       cmd_run reviewer --repo widget --pr 12 --job review --dry-run ;;
    reviewer-shared)    cmd_run reviewer --repo widget --pr 12 --shared reviewer --session-backend rex --dry-run ;;
    reviewer-shared-qa) cmd_run reviewer --repo widget --pr 12 --shared qa --qa browser --session-backend rex --dry-run ;;
    member)             cmd_run member --team login --member "$ALIAS" --dry-run ;;
    direct-mismatch)        cmd_run --product bundle --repo lone --dry-run ;;
    orchestrator-mismatch)  cmd_run orchestrator --product bundle --repo lone --dry-run ;;
    lead-mismatch)          cmd_run lead --product bundle --repo lone --dry-run ;;
    direct-matching)        cmd_run --product bundle --repo gadget --dry-run ;;
    orchestrator-matching)  cmd_run orchestrator --product bundle --repo gadget --dry-run ;;
    direct-same-name)       cmd_run --repo bundle --dry-run ;;
    reviewer-same-name)     cmd_run reviewer --repo bundle --pr 12 --dry-run ;;
    orchestrator-same-name) cmd_run orchestrator --repo bundle --dry-run ;;
    direct-alpha)           cmd_run --repo alpha --dry-run ;;
  esac
}
_skv_run() { ( cd "$T" && _skv_kind "$1" ) 2>&1; } # <kind> -> its dry run; its status is the launch's
# The launch names <view> as its one skills view: no other view the workspace has (its
# products', the workspace's) appears in its dry run.
_skv_only() { # <dry run> <view> -> 0 when <view> is the only skills view it names
  local v
  for v in "$T/.cel/products/bundle/launch-skills" "$T/.cel/products/lone/launch-skills" "$T/.cel/skills"; do
    if [ "$v" = "$2" ]; then
      [[ "$1" == *"$v"* ]] || { echo "names no skills view $v"; return 1; }
    elif [[ "$1" == *"$v"* ]]; then
      echo "names $v, not $2"; return 1
    fi
  done
  return 0
}

# A direct launch of a product's repo is one of its product's agents: its dry run
# names the product's view. On main it named the workspace's view.
test_skills_view_a_direct_launch_of_a_repo_is_its_products_view() {
  _skv_fixture
  local out
  out="$(_skv_run direct-repo)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  # and its role file is the product's direct role file
  assert_contains "$out" "$T/.cel/products/bundle/role-direct.md" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
# A direct launch in a solo product's repo (its agent's pane beside the solo agent)
# names the product's view too.
test_skills_view_a_direct_launch_in_a_solo_product_is_its_products_view() {
  _skv_fixture; _skv_solo
  local out
  out="$(_skv_run direct-gadget)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
test_skills_view_the_solo_agent_and_its_lane_are_their_products_view() {
  _skv_fixture; _skv_solo
  local k out
  for k in orchestrator lane; do
    out="$(_skv_run "$k")" || { echo "$k: $out"; _ws_gateway_clean; return 1; }
    _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { echo "$k"; _ws_gateway_clean; return 1; }
  done
  _ws_gateway_clean
}
test_skills_view_a_products_lead_is_its_products_view() {
  _skv_fixture; _skv_solo; _skv_lead
  local out
  out="$(_skv_run lead)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
test_skills_view_a_pr_reviewer_qa_agent_and_extra_reviewer_are_their_products_view() {
  _skv_fixture
  local k out
  for k in reviewer reviewer-qa reviewer-focus; do
    out="$(_skv_run "$k")" || { echo "$k: $out"; _ws_gateway_clean; return 1; }
    _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { echo "$k"; _ws_gateway_clean; return 1; }
  done
  _ws_gateway_clean
}
test_skills_view_a_repo_reviewer_job_is_its_products_view() {
  _skv_fixture; _skv_records
  local out
  out="$(_skv_run reviewer-job)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
test_skills_view_a_shared_agents_job_and_its_qa_job_are_their_products_view() {
  _skv_fixture; _skv_records
  local k out
  for k in reviewer-shared reviewer-shared-qa; do
    out="$(_skv_run "$k")" || { echo "$k: $out"; _ws_gateway_clean; return 1; }
    _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { echo "$k"; _ws_gateway_clean; return 1; }
  done
  _ws_gateway_clean
}
test_skills_view_a_team_member_is_its_products_view() {
  _skv_member
  local out
  out="$(_skv_run member)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
# A launch that names a repo or a product the workspace does not have keeps the
# workspace's own set (fail closed): it names the workspace's view and no product's.
test_skills_view_a_launch_with_no_known_product_keeps_the_workspace_set() {
  _skv_fixture
  local out
  out="$(cd "$T" && cmd_run --repo nosuch --dry-run 2>&1)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/skills" || { _ws_gateway_clean; return 1; }
  assert_contains "$out" "$T/.cel/role-direct.md" || { _ws_gateway_clean; return 1; }
  out="$(cd "$T" && cmd_run --product nosuch --repo widget --dry-run 2>&1)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
# --product names a product, and a --repo that product does not list is refused before
# anything starts: the product's skills would reach that repo's checkout. The refusal
# names the product's repos. A reviewer is its repo's product whatever --product says,
# so it is not refused here.
test_skills_view_a_product_refuses_a_repo_it_does_not_list() {
  _skv_fixture
  local k out
  for k in direct-mismatch orchestrator-mismatch lead-mismatch; do
    out="$(_skv_run "$k")" && { echo "$k launched under bundle: $out"; _ws_gateway_clean; return 1; }
    assert_contains "$out" "lone is not one of bundle's repos (widget, gadget)" \
      || { echo "$k: $out"; _ws_gateway_clean; return 1; }
  done
  # The same refusal for a real launch, which must start nothing: no agent, no pane.
  local log="$T/herdr.log"
  : > "$log"
  herdr() { printf '%s\n' "$*" >> "$log"; case "$1 $2" in "agent list") printf '{"result":{"agents":[]}}' ;; *) : ;; esac; }
  out="$(cd "$T" && _cmd_run_in_subshell --product bundle --repo lone 2>&1)" \
    && { echo "a real direct launch under bundle started: $out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "lone is not one of bundle's repos (widget, gadget)" \
    || { _ws_gateway_clean; return 1; }
  grep -Eq '^(agent|tab|pane) ' "$log" \
    && { echo "a refused launch reached herdr: $(cat "$log")"; _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
# An undeclared repo named like a declared product, which that product does not list, is
# in no product: its direct launch and its reviewer get the workspace's set alone (not
# bundle's), and an orchestrator, which has no product to be the agent of, is refused.
test_skills_view_an_unlisted_repo_named_like_a_product_is_in_no_product() {
  _skv_fixture; _skv_repo bundle
  local out
  out="$(_skv_run direct-same-name)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/skills" || { echo "direct"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "$T/.cel/role-direct.md" || { _ws_gateway_clean; return 1; }
  out="$(_skv_run reviewer-same-name)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/skills" || { echo "reviewer"; _ws_gateway_clean; return 1; }
  out="$(_skv_run orchestrator-same-name)" && { echo "an orchestrator for bundle's name launched: $out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "bundle is in no product" || { echo "$out"; _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
# A matching --product and --repo still launches with the product's view.
test_skills_view_a_matching_product_and_repo_keeps_the_products_view() {
  _skv_fixture; _skv_solo
  local k out
  for k in direct-matching orchestrator-matching; do
    out="$(_skv_run "$k")" || { echo "$k: $out"; _ws_gateway_clean; return 1; }
    _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { echo "$k"; _ws_gateway_clean; return 1; }
  done
  _ws_gateway_clean
}
# A repo no declared product lists is its own implicit product: its launch names that
# product's view (lone's own skill). Unchanged by the product rules.
test_skills_view_an_unlisted_repo_is_its_own_implicit_product() {
  _skv_fixture
  local out
  out="$(_skv_run direct-lone)" || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/lone/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
# A workspace with no products: each repo is its own implicit product with no skills of
# its own, so its launch names the workspace's set. Unchanged by the product rules.
test_skills_view_a_workspace_with_no_declared_products_names_its_own_set() {
  _ws
  _skv_skill "$T/skills/ws-shared" ws-shared
  ws_link_vendored_skills "$T" >/dev/null 2>&1
  local out
  out="$(cd "$T" && cmd_run --repo widget --dry-run 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "$T/.cel/skills" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "$T/.cel/role-direct.md" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# A declared product that lists no repos owns the repo named after it (ws_product_repos):
# that is its own repo, so its launch names its view. The line the same-name rule keeps.
test_skills_view_a_product_that_lists_no_repos_owns_the_repo_named_after_it() {
  _skv_fixture; _skv_repo alpha
  sed -i 's/^products:$/products:\n  - name: alpha/' "$T/workspace.yaml"
  _skv_skill "$T/.cel/products/alpha/skills/alpha-only" alpha-only
  ws_link_vendored_skills "$T" >/dev/null 2>&1
  local out
  out="$(_skv_run direct-alpha)" || { echo "$out"; _ws_gateway_clean; return 1; }
  assert_contains "$out" "$T/.cel/products/alpha/launch-skills" || { _ws_gateway_clean; return 1; }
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
# A one-time step's agent (pipeline_launch: a lane of its product's solo agent, which
# the step's run starts) names its product's view.
test_skills_view_a_one_time_steps_solo_worker_is_its_products_view() {
  _skv_fixture; _skv_solo
  local out
  out="$( . "$CEL_ROOT/lib/pipeline.sh" && pipeline_launch "$T" bundle step "" "" --dry-run 2>&1 )" \
    || { echo "$out"; _ws_gateway_clean; return 1; }
  _skv_only "$out" "$T/.cel/products/bundle/launch-skills" || { _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}
# --- subagent task classes (cel subagents, b92) ------------------------------
# The box config's `subagents:` section names a model per task class, as a box
# default and per-workspace overrides (<workspace>.<class>). Every omp launch
# writes them into its modelRoles overlay, and every Claude Code launch into its
# subagent env, in the launch's pool; Pi subagents use their parent's model.
_classes_registry() { printf 'workspaces:\n  alpha: {path: "%s"}\n' "$T" >"$GWT/registry.yaml"; export CEL_REGISTRY="$GWT/registry.yaml"; }
_classes_config() { # appended after the gateway section
  cat >>"$CEL_CONFIG_FILE" <<'YAML'
subagents:
  scout: claude-haiku-5-5
  plan: claude-fable-5:auto
  alpha.routine: claude-sonnet-5-5
YAML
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

test_a_claude_code_launch_writes_the_class_models_into_its_subagent_env_in_its_pool() {
  _claude_gw_ws; _pools_apply; _classes_config
  local out; out="$(_claude_launch gcl)"
  assert_contains "$out" "CLAUDE_CODE_SUBAGENT_MODEL" || { printf '%s\n' "$out"; _pools_clean; return 1; }
  assert_contains "$out" "work/claude-sonnet-5-5" || { _pools_clean; return 1; }
  # scouting is the haiku alias's model, still in the pool
  assert_contains "$out" "ANTHROPIC_DEFAULT_HAIKU_MODEL" || { _pools_clean; return 1; }
  ! grep -q 'celgw\|[^/]claude-haiku-5-5' <<<"$(grep -o 'ANTHROPIC_DEFAULT_HAIKU_MODEL[^,}]*' <<<"$out")" || { echo "haiku alias left the pool"; _pools_clean; return 1; }
  _pools_clean
}

test_without_classes_the_claude_and_omp_launch_lines_are_unchanged() {
  _claude_gw_ws; _pools_apply
  local out; out="$(_claude_launch gcl)"
  ! grep -q CLAUDE_CODE_SUBAGENT_MODEL <<<"$out" || { echo "a class env without classes"; _pools_clean; return 1; }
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

# The verb: validated against the workspace's pool, owner only, nothing written when refused.
test_cel_subagents_set_refuses_a_model_the_pool_does_not_serve_and_names_the_class() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_registry
  export CEL_DECIDE_TTY=1
  local before out rc=0; before="$(cat "$CEL_CONFIG_FILE")"
  out="$(cmd_subagents set scout claude-nope-9 --json 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an unserved model was accepted"; _subagent_clean; return 1; }
  assert_contains "$out" "class scout" || { _subagent_clean; return 1; }
  assert_contains "$out" "does not serve claude-nope-9 in pool work, the pool of workspace alpha" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { echo "a refused set wrote"; _subagent_clean; return 1; }
  rc=0; out="$(cmd_subagents set nonsense claude-haiku-5-5 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "no task class named nonsense" || { _subagent_clean; return 1; }
  rc=0; out="$(cmd_subagents set scout gpt-5 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "not a Claude model id" || { _subagent_clean; return 1; }
  # a good default, then a workspace override, are written and read back
  cmd_subagents set scout claude-haiku-5-5 >/dev/null || { echo "a good default was refused"; _subagent_clean; return 1; }
  cmd_subagents set routine claude-sonnet-5-5 --ws alpha >/dev/null || { _subagent_clean; return 1; }
  assert_eq "$(cmd_subagents list --json | jq -c '[.default.scout, .workspaces[0].models.routine, .workspaces[0].overrides.routine]')" '["claude-haiku-5-5","claude-sonnet-5-5","claude-sonnet-5-5"]' || { _subagent_clean; return 1; }
  # check: a saved class naming a model a workspace's pool lacks is refused with the class named
  cmd_subagents check >"$T/chk" 2>&1 || { echo "a good config failed check: $(cat "$T/chk")"; _subagent_clean; return 1; }
  printf 'subagents:\n  alpha.plan: claude-nope-9\n' >>"$CEL_CONFIG_FILE"
  rc=0; out="$(cmd_subagents check 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "class plan: claude-nope-9" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  unset CEL_DECIDE_TTY
  _subagent_clean
}

test_cel_subagents_set_refuses_an_agent_and_writes_nothing() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_registry
  export CEL_DECIDE_TTY=1
  local before out role; before="$(cat "$CEL_CONFIG_FILE")"
  for role in solo orchestrator lead reviewer; do
    out="$(CEL_ROLE=$role cmd_subagents set scout claude-haiku-5-5 --json 2>&1)" && { echo "$role was allowed"; _subagent_clean; return 1; }
    assert_contains "$out" "an agent does not change subagent models" || { _subagent_clean; return 1; }
  done
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { _subagent_clean; return 1; }
  CEL_ROLE=solo cmd_subagents set scout claude-haiku-5-5 --check >/dev/null || { echo "--check refused"; _subagent_clean; return 1; }
  assert_contains "$(cmd_subagents spend)" "cannot be shown" || { _subagent_clean; return 1; }
  unset CEL_DECIDE_TTY
  _subagent_clean
}

test_cel_subagents_unset_takes_a_model_back_out_and_an_agent_cannot() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_registry
  export CEL_DECIDE_TTY=1
  cmd_subagents set scout claude-haiku-5-5 >/dev/null || { _subagent_clean; return 1; }
  cmd_subagents set routine claude-haiku-5-5 --ws alpha >/dev/null || { _subagent_clean; return 1; }
  cmd_subagents set plan claude-fable-5 >/dev/null || { _subagent_clean; return 1; }
  # an agent is refused and nothing changes
  local before out rc=0; before="$(cat "$CEL_CONFIG_FILE")"
  out="$(CEL_ROLE=solo cmd_subagents unset scout --json 2>&1)" && { echo "an agent unset a class"; _subagent_clean; return 1; }
  assert_contains "$out" "an agent does not change subagent models" || { _subagent_clean; return 1; }
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { _subagent_clean; return 1; }
  # the override goes: the workspace follows the default again, and the other keys stay
  cmd_subagents unset routine --ws alpha --json | jq -e '.ok == true' >/dev/null || { _subagent_clean; return 1; }
  ! grep -q 'alpha.routine' "$CEL_CONFIG_FILE" || { echo "the override is still in the file"; _subagent_clean; return 1; }
  grep -q 'scout: claude-haiku-5-5' "$CEL_CONFIG_FILE" && grep -q 'plan: claude-fable-5' "$CEL_CONFIG_FILE" || { echo "another key was lost"; _subagent_clean; return 1; }
  # the default goes
  cmd_subagents unset scout >/dev/null || { _subagent_clean; return 1; }
  assert_eq "$(cmd_subagents list --json | jq -c '[.default.scout, .default.plan, .workspaces[0].models.scout]')" '[null,"claude-fable-5",null]' || { _subagent_clean; return 1; }
  # nothing to remove, and an unknown class, are refused in words with nothing changed
  out="$(cmd_subagents unset scout 2>&1)" && { echo "removed what was not there"; _subagent_clean; return 1; }
  assert_contains "$out" "has no box default to remove" || { _subagent_clean; return 1; }
  out="$(cmd_subagents unset nonsense 2>&1)" && { _subagent_clean; return 1; }
  assert_contains "$out" "no task class named nonsense" || { _subagent_clean; return 1; }
  CEL_ROLE=solo cmd_subagents unset plan --check >/dev/null || { echo "--check refused"; _subagent_clean; return 1; }
  unset CEL_DECIDE_TTY
  _subagent_clean
}

# A yq shim on PATH logs every call. The box config's subagents section is read through yq, so the count of those
# reads is what a list or a launch costs: one read, however many workspaces there are.
_subagent_yq_shim() {
  local real; real="$(command -v yq)"
  mkdir -p "$GWT/yqbin"
  cat >"$GWT/yqbin/yq" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$GWT/yq.log"
exec "$real" "\$@"
SH
  chmod +x "$GWT/yqbin/yq"
  : >"$GWT/yq.log"
  export PATH="$GWT/yqbin:$PATH"
}
_subagent_yq_off() { export PATH="${PATH#"$GWT/yqbin:"}"; }
_subagent_section_reads() { grep -c subagents "$GWT/yq.log" || true; }

test_cel_subagents_list_reads_the_config_section_once_whatever_the_workspace_count() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_config
  printf 'workspaces:\n  alpha: {path: "%s"}\n  beta: {path: "%s"}\n  gamma: {path: "%s"}\n' "$T" "$T" "$T" >"$GWT/registry.yaml"
  export CEL_REGISTRY="$GWT/registry.yaml"
  _subagent_yq_shim
  local out; out="$(cmd_subagents list --json)" || { _subagent_yq_off; _subagent_clean; return 1; }
  _subagent_yq_off
  assert_eq "$(jq -c '[.workspaces[].name, .default.scout, .workspaces[0].models.routine]' <<<"$out")" '["alpha","beta","gamma","claude-haiku-5-5","claude-sonnet-5-5"]' || { _subagent_clean; return 1; }
  assert_eq "$(_subagent_section_reads)" 1 || { echo "the subagents section was read $(_subagent_section_reads) times for three workspaces, want 1"; _subagent_clean; return 1; }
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

test_cel_subagents_names_a_set_pool_as_not_applied_until_pools_apply() {
  _pools_ws; _pools_config; _subagent_box; _classes_registry
  assert_eq "$(cmd_subagents list --json | jq -c '.workspaces[0] | [.pool, .pool_set]')" '[null,"work"]' || { _subagent_clean; return 1; }
  assert_contains "$(cmd_subagents list)" "pool work (set, not applied)" || { _subagent_clean; return 1; }
  _pools_apply
  assert_eq "$(cmd_subagents list --json | jq -c '.workspaces[0] | [.pool, .pool_set]')" '["work","work"]' || { _subagent_clean; return 1; }
  local out; out="$(cmd_subagents list)"
  assert_contains "$out" "pool work" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  ! grep -q 'not applied' <<<"$out" || { echo "applied pools still say not applied"; _subagent_clean; return 1; }
  _subagent_clean
}

test_cel_subagents_checks_a_workspace_name_as_written_not_as_a_pattern() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box
  printf 'workspaces:\n  planeXscout: {path: "%s"}\n' "$T" >"$GWT/registry.yaml"
  export CEL_REGISTRY="$GWT/registry.yaml"
  local out rc=0
  out="$(cmd_subagents set scout claude-haiku-5-5 --ws plane.scout --check 2>&1)" || rc=$?
  [ "$rc" != 0 ] && assert_contains "$out" "no workspace named plane.scout" || { printf '%s\n' "$out"; _subagent_clean; return 1; }
  _subagent_clean
}

test_cel_subagents_unset_takes_out_a_quoted_override_and_leaves_a_near_miss() {
  _pools_ws; _pools_config; _pools_apply; _subagent_box; _classes_registry
  export CEL_DECIDE_TTY=1
  printf 'subagents:\n  "alpha.routine": claude-sonnet-5-5\n  alphaXroutine: claude-opus-5-5\n' >>"$CEL_CONFIG_FILE"
  cmd_subagents unset routine --ws alpha --json | jq -e '.ok == true' >/dev/null || { unset CEL_DECIDE_TTY; _subagent_clean; return 1; }
  ! grep -q 'alpha\.routine' "$CEL_CONFIG_FILE" || { echo "the quoted override is still in the file"; unset CEL_DECIDE_TTY; _subagent_clean; return 1; }
  grep -qF 'alphaXroutine: claude-opus-5-5' "$CEL_CONFIG_FILE" || { echo "a near-miss key was lost"; unset CEL_DECIDE_TTY; _subagent_clean; return 1; }
  assert_eq "$(cmd_subagents list --json | jq -c '.workspaces[0].overrides')" '{}' || { unset CEL_DECIDE_TTY; _subagent_clean; return 1; }
  unset CEL_DECIDE_TTY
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
