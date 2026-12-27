# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/profiles.sh"
source "$CEL_ROOT/lib/run.sh"

# These tests are about resolution, not about which accounts this box is signed
# in to. The credential probe shells out to the real runtime, so it is off here
# and exercised deliberately in its own test with a stub.
export CEL_NO_CREDENTIAL_PROBE=1
# Likewise the quota probe reaches a provider's balance endpoint; off here,
# exercised with a stub in its own tests.
export CEL_NO_QUOTA_PROBE=1

_pws() {
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-profiles/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget" "$T/bin"
  # Profile resolution must not depend on a live core on the caller's box.
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'agent list' ] || exit 1
printf '{"result":{"agents":[]}}\n'
SH
  chmod +x "$T/bin/herdr"
  export PATH="$T/bin:$PATH"
}
_aws() { T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/"
         mkdir -p "$T/repos/widget"; }

_in_subshell() { ( "$@" ); }

# --- the default thinking level ------------------------------------------

# ws-alpha declares no `thinking:`, so it must inherit agents.yaml defaults.
test_thinking_falls_back_to_the_plane_default() {
  _aws; assert_eq "$(ws_thinking "$T")" "$(manifest_default thinking)"; rm -rf "$T"
}
test_workspace_thinking_beats_the_plane_default() {
  _pws; assert_eq "$(ws_thinking "$T")" xhigh; rm -rf "$T"
}

# --- clamping to what a runtime actually accepts ---------------------------

test_clamp_passes_a_level_the_runtime_accepts() {
  assert_eq "$(profile_clamp omp medium)" medium
}
# claude's ladder has no `minimal`, so it must step DOWN to low rather than
# hand claude a level it will reject at launch.
test_clamp_walks_down_to_the_nearest_accepted_level() {
  assert_eq "$(profile_clamp claude minimal)" low
}
# `off` is below everything claude accepts: the weakest it does accept is the
# only honest answer.
test_clamp_below_the_range_uses_the_weakest_accepted() {
  assert_eq "$(profile_clamp claude off)" low
}
# `auto` is not on the ladder at all - unrepresentable, so nothing is emitted
# and the caller omits the flag entirely.
test_clamp_rejects_an_off_ladder_level() {
  assert_fails _in_subshell profile_clamp claude auto
}
test_clamp_fails_for_a_runtime_with_no_thinking_block() {
  assert_fails _in_subshell profile_clamp opencode high
}

# --- rendering the flags each runtime actually spells ----------------------

test_launch_args_render_omps_flag_form() {
  local PROFILE_ARGS; profile_launch_args omp some-model high
  assert_eq "${PROFILE_ARGS[*]}" "--model some-model --thinking high"
}
test_launch_args_render_claudes_effort_flag() {
  local PROFILE_ARGS; profile_launch_args claude claude-opus-5 high
  assert_eq "${PROFILE_ARGS[*]}" "--model claude-opus-5 --effort high"
}
# codex has no thinking FLAG - it takes a config override. Getting this wrong
# means inventing --reasoning-effort and failing at launch.
test_launch_args_render_codexs_config_override() {
  local PROFILE_ARGS; profile_launch_args codex gpt-6-astra xhigh
  assert_eq "${PROFILE_ARGS[*]}" "--model gpt-6-astra -c model_reasoning_effort=xhigh"
}
test_launch_args_are_empty_when_nothing_is_requested() {
  local PROFILE_ARGS; profile_launch_args omp "" ""
  assert_eq "${#PROFILE_ARGS[@]}" 0
}

# --- resolution, including the reachability fallback ----------------------

test_resolve_reads_runtime_model_and_thinking() {
  _pws
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE
  profile_resolve "$T" swap
  assert_eq "$PROFILE_RUNTIME" codex
  assert_eq "$PROFILE_MODEL" gpt-6-astra
  assert_eq "$PROFILE_THINKING" max
  rm -rf "$T"
}
# No `thinking:` on the profile: it inherits the workspace default, not the
# runtime's own.
test_resolve_inherits_the_workspace_thinking_level() {
  _pws
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE
  profile_resolve "$T" inherit
  assert_eq "$PROFILE_THINKING" xhigh
  rm -rf "$T"
}
# THE POINT OF FALLBACK: DEEPSEEK_API_KEY is absent from the fixture's env, so
# the profile must resolve to the OpenRouter route BEFORE a pane is spawned -
# not spawn one that prints an auth error and then idles.
test_resolve_falls_back_when_the_primary_key_is_missing() {
  _pws
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE
  profile_resolve "$T" remote 2>/dev/null
  assert_eq "$PROFILE_MODEL" openrouter/deepseek/deepseek-v4.1-flash
  assert_contains "$PROFILE_NOTE" "DEEPSEEK_API_KEY"
  rm -rf "$T"
}
test_resolve_keeps_the_primary_when_its_key_is_present() {
  _pws
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE
  DEEPSEEK_API_KEY=sk-test profile_resolve "$T" remote 2>/dev/null
  assert_eq "$PROFILE_MODEL" deepseek/deepseek-flash
  assert_eq "$PROFILE_NOTE" ""
  rm -rf "$T"
}
# No fallback declared and no key: we do NOT refuse to start - a warning plus
# the primary is more useful than a dead end, but it must be recorded.
test_resolve_warns_but_proceeds_with_no_reachable_route() {
  _pws
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE
  profile_resolve "$T" stranded 2>/dev/null
  assert_eq "$PROFILE_MODEL" deepseek/deepseek-flash
  assert_contains "$PROFILE_NOTE" unreachable
  rm -rf "$T"
}
# A bare model name names no provider, so there is nothing to check and nothing
# to fall back from.
test_resolve_leaves_a_bare_model_alone() {
  _pws
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE
  profile_resolve "$T" bare
  assert_eq "$PROFILE_MODEL" some-model
  assert_eq "$PROFILE_NOTE" ""
  rm -rf "$T"
}
test_resolve_dies_on_an_unknown_profile() {
  _pws; ( cd "$T" && assert_fails _in_subshell profile_resolve "$T" nope ); rm -rf "$T"
}

# --- cel agent start wiring --------------------------------------------------------

# A profile that names a different runtime must change the CLI that is started,
# not just the model - which is why it resolves before the role is injected.
test_run_profile_switches_the_runtime_and_model() {
  _pws
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --profile swap --dry-run 2>/dev/null)"
  assert_contains "$out" "--kind codex"
  assert_contains "$out" "--model gpt-6-astra"
  assert_contains "$out" "-c model_reasoning_effort=max"
  rm -rf "$T"
}
test_run_without_a_profile_still_gets_the_default_thinking_level() {
  _pws
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--kind claude"
  assert_contains "$out" "--effort xhigh"
  rm -rf "$T"
}
test_run_explicit_flags_beat_the_profile() {
  _pws
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget \
                    --profile swap --model gpt-5.6-sol --thinking low --dry-run 2>/dev/null)"
  assert_contains "$out" "--model gpt-5.6-sol"
  assert_contains "$out" "-c model_reasoning_effort=low"
  rm -rf "$T"
}
test_run_dies_on_an_unknown_profile() {
  _pws
  ( cd "$T" && assert_fails _in_subshell cmd_run orchestrator --repo widget --profile nope --dry-run )
  rm -rf "$T"
}

# --- role bindings ---------------------------------------------------------

# THE WHOLE POINT: a product agent is started by the steward or a layout,
# never by hand, so its model has to come from the file rather than from a
# flag someone remembers to type. An orchestrator binding reaches it.
test_role_binding_applies_to_product_agents_without_a_flag() {
  _pws; yq -y -i '.role_profiles.orchestrator = "swap"' "$T/workspace.yaml"
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--kind codex"
  assert_contains "$out" "--model gpt-6-astra"
  rm -rf "$T"
}
# A product agent runs the solo role, so a `solo:` binding reaches it.
test_role_binding_applies_to_solo_agents() {
  _pws; yq -y -i '.role_profiles.solo = "bare"' "$T/workspace.yaml"
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--model some-model"
  rm -rf "$T"
}
# An unbound role keeps the plain `runtime:` behaviour - binding one role must
# not quietly re-point the others.
test_unbound_role_is_untouched_by_bindings() {
  _pws; local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--kind claude"
  ! printf '%s' "$out" | grep -q -- "--model" || { echo "orchestrator picked up a model"; return 1; }
  rm -rf "$T"
}
test_explicit_profile_beats_the_role_binding() {
  _pws; yq -y -i '.role_profiles.orchestrator = "swap"' "$T/workspace.yaml"
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --profile bare --dry-run 2>/dev/null)"
  assert_contains "$out" "--model some-model"
  ! printf '%s' "$out" | grep -q "gpt-6-astra" || { echo "binding beat the flag"; return 1; }
  rm -rf "$T"
}
# A profile bound for its runtime/effort alone must not wipe a model that was
# already resolved from the `review:` block.
test_a_profile_without_a_model_keeps_the_reviewers_model() {
  _pws
  GWT="$(mktemp -d)"
  export CEL_CONFIG_FILE="$GWT/config.yaml"
  printf 'gateway:\n  port: 8317\n' > "$CEL_CONFIG_FILE"
  export CEL_GATEWAY_STATE="$GWT/state"
  mkdir -p "$GWT/state/auth"
  printf '{}' > "$GWT/state/auth/claude-aaaaaa11-someone@example.invalid.json"
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-5"}]}' ;;
esac
EOS
  chmod +x "$GWT/gwstub"
  export CEL_GATEWAY_STUB="$GWT/gwstub"
  printf 'review:\n  runtime: omp\n  model: claude-opus-5-5\n' >> "$T/workspace.yaml"
  local out; out="$(cd "$T" && cmd_run reviewer --repo widget --pr 3 --profile effortonly --dry-run 2>/dev/null)"
  assert_contains "$out" "--model ompgw-claude/claude-opus-5-5"
  assert_contains "$out" "--thinking low"
  rm -rf "$T" "$GWT"
  unset CEL_CONFIG_FILE CEL_GATEWAY_STUB CEL_GATEWAY_STATE
}
test_bindings_are_listed_by_cel_profiles() {
  _pws; local out; out="$(cd "$T" && cmd_profiles 2>/dev/null)"
  assert_contains "$out" "bound by role"
  assert_contains "$out" "$(printf '%-12s -> swap' qa)"
  assert_contains "$out" "$(printf '%-12s -> bare' direct)"
  assert_contains "$out" "Override once: cel agent start solo --product <p> --profile <name>"
  rm -rf "$T"
}
test_no_bindings_says_so() {
  _aws
  printf 'worker_profiles:\n  only: { runtime: omp, model: m }\n' >> "$T/workspace.yaml"
  local out; out="$(cd "$T" && cmd_profiles 2>/dev/null)"
  assert_contains "$out" "No role_profiles"
  rm -rf "$T"
}

# --- credential probe -------------------------------------------------------
# "The env var is set" is NOT "this account gets billed". omp keeps its own
# credential vault and that vault BEATS the environment, so a key exported from
# env.local can be ignored outright. A mismatched runtime credential can bill
# another account even while `cel profiles` reports the route reachable.
_probe_setup() { # <what the stub runtime reports it will use>
  _pws
  STUB="$T/probe.sh"
  printf '#!/usr/bin/env bash\nprintf %%s "%s"\n' "$1" > "$STUB"; chmod +x "$STUB"
  # a manifest whose runtime probes via the stub
  CEL_MANIFEST="$T/agents.yaml"
  yq -y --arg p "$STUB" '.agents.omp.credential_probe = $p' "$CEL_ROOT/agents.yaml" > "$CEL_MANIFEST"
  export CEL_MANIFEST
  unset CEL_NO_CREDENTIAL_PROBE
}
_probe_teardown() { export CEL_NO_CREDENTIAL_PROBE=1; unset CEL_MANIFEST; rm -rf "$T"; }

test_credential_mismatch_is_reported() {
  _probe_setup "a-totally-different-key"
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE
  OPENROUTER_API_KEY=the-workspace-key profile_resolve "$T" remote 2>/dev/null
  assert_contains "$PROFILE_NOTE" "credential mismatch"
  _probe_teardown
}

test_matching_credential_is_silent() {
  _probe_setup "sk-test-openrouter"   # same value the fixture's env map carries
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE
  profile_resolve "$T" remote 2>/dev/null
  ! printf '%s' "$PROFILE_NOTE" | grep -q "credential mismatch" \
    || { echo "warned about a credential that matches"; _probe_teardown; return 1; }
  _probe_teardown
}

# --- quota preflight ------------------------------------------------------------
# "The key is set" is not "the account can pay". A provider below its floor
# is vetoed BEFORE a pane spawns; a fallback on a solvent provider is taken
# and said aloud; unknown never vetoes.
_quota_setup() { # <deepseek-remaining> <openrouter-remaining>
  _pws
  QSTUB="$T/quota-stub.sh"
  printf '#!/usr/bin/env bash\ncase "$1" in deepseek) echo "%s";; openrouter) echo "%s";; *) echo unknown;; esac\n' "$1" "$2" > "$QSTUB"
  chmod +x "$QSTUB"; export CEL_QUOTA_STUB="$QSTUB"; unset CEL_NO_QUOTA_PROBE
}
_quota_teardown() { export CEL_NO_QUOTA_PROBE=1; unset CEL_QUOTA_STUB; rm -rf "$T"; }

test_quota_below_floor_takes_a_solvent_fallback() {
  _quota_setup 0.5 50
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_VETO PROFILE_ISOLATE
  DEEPSEEK_API_KEY=x profile_resolve "$T" remote 2>/dev/null
  assert_eq "$PROFILE_MODEL" openrouter/deepseek/deepseek-v4.1-flash
  assert_contains "$PROFILE_NOTE" "vetoed: deepseek balance 0.5"
  assert_eq "$PROFILE_VETO" ""
  _quota_teardown
}
test_quota_below_floor_with_no_fallback_is_a_veto() {
  _quota_setup 0.5 50
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_VETO PROFILE_ISOLATE
  DEEPSEEK_API_KEY=x profile_resolve "$T" stranded 2>/dev/null
  assert_contains "$PROFILE_VETO" "below its floor"
  assert_contains "$PROFILE_VETO" "platform.deepseek.com"
  assert_eq "$PROFILE_MODEL" deepseek/deepseek-flash   # route unchanged, caller refuses
  _quota_teardown
}
test_quota_fallback_also_dry_is_a_veto() {
  _quota_setup 0.5 1
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_VETO PROFILE_ISOLATE
  DEEPSEEK_API_KEY=x profile_resolve "$T" remote 2>/dev/null
  assert_contains "$PROFILE_VETO" "below its floor"
  _quota_teardown
}
# A balance we could not read is NOT a reason to refuse work.
test_quota_unknown_never_vetoes() {
  _quota_setup unknown unknown
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_VETO PROFILE_ISOLATE
  DEEPSEEK_API_KEY=x profile_resolve "$T" stranded 2>/dev/null
  assert_eq "$PROFILE_VETO" ""
  assert_eq "$PROFILE_MODEL" deepseek/deepseek-flash
  _quota_teardown
}
test_quota_above_floor_is_untouched() {
  _quota_setup 25 50
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_VETO PROFILE_ISOLATE
  DEEPSEEK_API_KEY=x profile_resolve "$T" remote 2>/dev/null
  assert_eq "$PROFILE_MODEL" deepseek/deepseek-flash
  assert_eq "$PROFILE_NOTE" ""
  assert_eq "$PROFILE_VETO" ""
  _quota_teardown
}
# The refusal reaches the launcher: cel agent start must not start the pane.
test_run_refuses_a_vetoed_profile() {
  _quota_setup 0.5 50
  ( cd "$T" && DEEPSEEK_API_KEY=x assert_fails _in_subshell cmd_run orchestrator --repo widget --profile stranded --dry-run )
  _quota_teardown
}
# A negative balance (an overdrawn account, as DeepSeek reports one) is below any floor.
test_quota_negative_balance_is_vetoed() {
  source "$CEL_ROOT/lib/quota.sh"
  quota_vetoed deepseek -0.24 || { echo "negative balance not vetoed"; return 1; }
  quota_vetoed openrouter 10.6 && { echo "10.6 vetoed against floor 2"; return 1; }
  quota_vetoed openrouter unknown && { echo "unknown vetoed"; return 1; }
  return 0
}

# --- per-repo role bindings ------------------------------------------------
# A workspace's repos are not alike. Re-pointing every orchestrator to change
# one of them is too blunt, and a --profile flag at launch is the thing role
# bindings exist to avoid, so the binding narrows to a repo.
# The fixture's repos block, re-declared with a per-repo binding on `widget`
# and a second repo that has none.
_pws_repo_binding() {
  _pws
  sed -i '/^repos:/,$d' "$T/workspace.yaml"
  cat >> "$T/workspace.yaml" <<'YAML'
repos:
  - name: widget
    url: git@github.com:someone/widget.git
    prefix: WG
    gate: bun test
    role_profiles: { orchestrator: bare }
  - name: other
    url: git@github.com:someone/other.git
    prefix: OT
YAML
}
test_repo_binding_beats_the_workspace_binding() {
  _pws_repo_binding
  assert_eq "$(role_profile_for "$T" orchestrator widget)" bare
  rm -rf "$T"
}
test_repo_without_a_binding_falls_back_to_the_workspace() {
  _pws_repo_binding
  assert_eq "$(role_profile_for "$T" qa widget)" "$(role_profile "$T" qa)"
  rm -rf "$T"
}
test_a_binding_on_one_repo_does_not_reach_another() {
  _pws_repo_binding
  assert_eq "$(role_profile_for "$T" orchestrator other)" "$(role_profile "$T" orchestrator)"
  rm -rf "$T"
}
test_run_applies_the_repo_binding_without_a_flag() {
  _pws_repo_binding
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>/dev/null)"
  assert_contains "$out" "--model some-model"
  rm -rf "$T"
}

# The balance belongs to the key, not to a provider name or a preceding
# workspace. Exercise the real key loader, request transport, and cache.
test_quota_accounts_are_isolated_and_credentials_stay_out_of_argv() {
  source "$CEL_ROOT/lib/quota.sh"
  local T; T="$(mktemp -d)"
  mkdir -p "$T/alpha" "$T/beta"
  printf 'name: alpha\nenv: {CEL_BALANCE_TEST_KEY: fixture-alpha}\n' > "$T/alpha/workspace.yaml"
  printf 'name: beta\nenv: {CEL_BALANCE_TEST_KEY: fixture-beta}\n' > "$T/beta/workspace.yaml"
  unset CEL_QUOTA_STUB CEL_BALANCE_TEST_KEY
  export CEL_QUOTA_DIR="$T/cache"
  # url, jq, available and the key's variable, as quota_remaining reads them from the manifest in one go
  _quota_facts() { printf 'https://balance.invalid/account\x1f.remaining\x1f\x1fCEL_BALANCE_TEST_KEY\n'; }
  curl() {
    local argv="$*" headers=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -H)
          case "$2" in
            @-) headers="$(cat)" ;;
            Authorization:*) headers="$2" ;;
          esac
          shift 2 ;;
        *) shift ;;
      esac
    done
    jq -nc --arg argv "$argv" --arg headers "$headers" \
      '{argv:$argv, headers:$headers}' >> "$T/requests"
    case "$headers" in
      'Authorization: Bearer fixture-alpha') printf '{"remaining":12}' ;;
      'Authorization: Bearer fixture-beta') printf '{"remaining":34}' ;;
      *) return 1 ;;
    esac
  }
  assert_eq "$(quota_remaining demo "$T/alpha")" 12
  assert_eq "$(quota_remaining demo "$T/beta")" 34
  assert_eq "$(quota_remaining demo "$T/alpha")" 12
  printf 'name: beta\n' > "$T/beta/workspace.yaml"
  assert_eq "$(quota_remaining demo "$T/beta")" unknown
  assert_eq "${CEL_BALANCE_TEST_KEY+set}" ""
  assert_eq "$(jq -sc '[.[].headers]' "$T/requests")" \
    '["Authorization: Bearer fixture-alpha","Authorization: Bearer fixture-beta"]'
  assert_eq "$(jq -s '[.[] | .argv | test("fixture-alpha|fixture-beta")] | any' "$T/requests")" false
  rm -rf "$T"
}

# --- product bindings ------------------------------------------------------
# An orchestrator is launched per PRODUCT, not per repo, so a product binding
# has to be the one that reaches it. Order: product, then repo, then the
# workspace.
_pws_product_binding() {
  T="$(mktemp -d)"
  cat > "$T/workspace.yaml" <<'YAML'
name: profiled
kind: hustle
org: someone
policy: { merge: humans-only, pr: required }
runtime: { orchestrator: claude }
worker_profiles:
  swap: { runtime: codex, model: gpt-6-astra }
  bare: { runtime: omp, model: some-model }
role_profiles: { orchestrator: swap, solo: bare }
products:
  - name: bundle
    repos: [widget, gadget]
    role_profiles: { orchestrator: bare }
repos:
  - name: widget
    url: git@github.com:someone/widget.git
    prefix: WG
    gate: bun test
    role_profiles: { orchestrator: bare }
  - name: gadget
    url: git@github.com:someone/gadget.git
    prefix: WGT
    gate: bun test
YAML
}
test_product_binding_beats_repo_and_workspace() {
  _pws_product_binding
  assert_eq "$(role_profile_for "$T" orchestrator bundle)" bare
  assert_eq "$(role_profile_for "$T" direct bundle)" "$(role_profile "$T" direct)"
  rm -rf "$T"
}
test_repo_binding_beats_the_workspace_when_no_product_matches() {
  _pws_product_binding
  assert_eq "$(role_profile_for "$T" orchestrator widget)" bare
  assert_eq "$(role_profile_for "$T" solo gadget)" "$(role_profile "$T" solo)"
  rm -rf "$T"
}

# --- via: gateway ---------------------------------------------------------
# A profile may reach its model through the box's auth-gateway rather than a
# provider directly. `cel profiles` has to say so - and has to say how many
# accounts are actually usable, because the whole feature is worthless with
# none and the failure an agent sees is "Unknown model", not "auth expired".
_gws() {
  _aws
  cat >>"$T/workspace.yaml" <<'YAML'
worker_profiles:
  gw: { runtime: pi, model: codex/gpt-5.5, via: gateway }
YAML
  GWT="$(mktemp -d)"; mkdir -p "$GWT/bin"
  export CEL_CONFIG_FILE="$GWT/config.yaml"
  printf 'gateway:\n  port: 8317\n' > "$CEL_CONFIG_FILE"
  # The account list is the proxy's auth-dir, one OAuth JSON per account. Two
  # codex accounts is what makes the "2 accounts usable" line below mean
  # anything.
  export CEL_GATEWAY_STATE="$GWT/state"
  mkdir -p "$GWT/state/auth"
  printf '{}' > "$GWT/state/auth/codex-aaaaaa11-someone@example.invalid-plus.json"
  printf '{}' > "$GWT/state/auth/codex-bbbbbb22-other@example.invalid-plus.json"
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
_gws_clean() { rm -rf "$T" "$GWT"; unset CEL_CONFIG_FILE CEL_GATEWAY_STUB CEL_GATEWAY_STATE; }

test_profiles_marks_a_gateway_profile_with_its_usable_accounts() {
  _gws
  local out; out="$(cd "$T" && cmd_profiles gw 2>&1)"
  assert_contains "$out" "via gateway (2 accounts usable)"
  assert_contains "$out" "ompgw-codex/gpt-5.5"
  _gws_clean
}
test_profile_via_gateway_resolves_to_the_ompgw_model() {
  _gws
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gw >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "ompgw-codex/gpt-5.5"
  assert_eq "$PROFILE_VIA" gateway
  _gws_clean
}
# A dead gateway is a veto, not a warning: the account list behind it is
# unreachable and the pane would idle on an auth error nobody is watching.
test_profile_via_gateway_is_vetoed_when_the_gateway_is_down() {
  _gws
  local out; out="$(cd "$T" && GW_STUB_DOWN=1 cmd_profiles gw 2>&1)"
  assert_contains "$out" "gateway"
  assert_contains "$out" "cel gateway"
  _gws_clean
}

# An OMP profile through the gateway resolves to omp's `celgw`
# provider and the gateway's omp-PREFIXED id, keeps its own thinking level,
# and counts only the accounts in the omp pool - never the personal one.
test_profile_omp_via_gateway_resolves_to_the_prefixed_celgw_model() {
  _gws
  cat >>"$T/workspace.yaml" <<'YAML'
  og: { runtime: omp, model: anthropic/claude-opus-5-5, thinking: low, via: gateway }
YAML
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"}]}' ;;
esac
EOS
  printf '  omp_exclude: me@personal.invalid\n' >>"$CEL_CONFIG_FILE"
  printf '{"type":"claude","email":"me@personal.invalid"}' >"$GWT/state/auth/claude-11111111-me@personal.invalid.json"
  printf '{"type":"claude","email":"a@example.invalid","prefix":"omp"}' >"$GWT/state/auth/claude-22222222-a@example.invalid.json"
  printf '{"type":"claude","email":"b@example.invalid","prefix":"omp"}' >"$GWT/state/auth/claude-33333333-b@example.invalid.json"
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" og >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "celgw/omp/claude-opus-5-5"
  assert_eq "$PROFILE_THINKING" low
  assert_eq "$PROFILE_VETO" ""
  assert_eq "$PROFILE_GATEWAY_ACCOUNTS" 2
  assert_contains "$PROFILE_NOTE" "omp pool"
  _gws_clean
}

# ONCE POOLS ARE APPLIED (cel gateway pools --apply) a gateway Claude profile
# resolves to its pool's id: the box default when the profile names none, its
# own pool: when it does (workspace.local.yaml can set it), and a veto by
# name for a pool the box does not have.
_gws_pools() { # applied: 1 writes the applied file
  _gws
  cat >>"$T/workspace.yaml" <<'YAML'
  gpi: { runtime: pi, model: claude/claude-opus-5-5, via: gateway }
  gomp: { runtime: omp, model: anthropic/claude-opus-5-5, thinking: low, via: gateway }
  gpers: { runtime: pi, model: claude/claude-opus-5-5, via: gateway, pool: personal, overflow: work }
  gbad: { runtime: pi, model: claude/claude-opus-5-5, via: gateway, pool: wrok }
YAML
  local w p; w="$(printf uuid-w | sha256sum | cut -c1-6)"; p="$(printf uuid-p | sha256sum | cut -c1-6)"
  printf '{"type":"claude","account_uuid":"uuid-w"}' >"$GWT/state/auth/claude-11111111-w@example.com.json"
  printf '{"type":"claude","account_uuid":"uuid-w2","disabled":true}' >"$GWT/state/auth/claude-11111111-w2@example.com.json"
  printf '{"type":"claude","account_uuid":"uuid-p"}' >"$GWT/state/auth/claude-22222222-p@example.com.json"
  local w2; w2="$(printf uuid-w2 | sha256sum | cut -c1-6)"
  cat >>"$CEL_CONFIG_FILE" <<EOF
  pools:
    work: { accounts: ["$w", "$w2"] }
    personal: { accounts: ["$p"] }
  default_pool: work
  default_overflow: personal
EOF
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"work/claude-opus-5-5"},{"id":"personal/claude-opus-5-5"},{"id":"gpt-5.5"}]}' ;;
esac
EOS
  [ "${1:-1}" = 0 ] || printf '{}' >"$GWT/state/pools-applied.json"
}
test_profile_pi_via_gateway_resolves_to_its_pool_id() {
  _gws_pools
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gpi >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "ompgw-claude/work/claude-opus-5-5" || { _gws_clean; return 1; }
  assert_eq "$PROFILE_VETO" ""
  assert_eq "$PROFILE_GATEWAY_ACCOUNTS" 1
  assert_contains "$PROFILE_NOTE" "pool work (box default), overflow personal, 1 of 2 accounts usable"
  profile_resolve "$T" gpers >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "ompgw-claude/personal/claude-opus-5-5"
  assert_contains "$PROFILE_NOTE" "pool personal (profile gpers pool:), overflow work"
  profile_resolve "$T" gbad >/dev/null 2>&1
  assert_contains "$PROFILE_VETO" "'wrok' (profile gbad pool:) is no pool in gateway.pools"
  # codex is not pooled: its route is the one it always was
  profile_resolve "$T" gw >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "ompgw-codex/gpt-5.5"
  _gws_clean
}
test_profile_omp_via_gateway_resolves_to_its_pool_id() {
  _gws_pools
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gomp >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "celgw/work/claude-opus-5-5" || { _gws_clean; return 1; }
  assert_eq "$PROFILE_THINKING" low
  assert_eq "$PROFILE_VETO" ""
  assert_contains "$PROFILE_NOTE" "pool work (box default)"
  _gws_clean
}
# A launch that resolves to no pool is refused before a pane spawns: with no
# default pool and no pool: the gateway would answer model_not_found.
test_profile_via_gateway_with_no_pool_is_vetoed_once_pools_apply() {
  _gws_pools
  sed -i '/default_pool:/d; /default_overflow:/d' "$CEL_CONFIG_FILE"
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gpi >/dev/null 2>&1
  assert_contains "$PROFILE_VETO" "names no pool and gateway.default_pool is unset"
  # before apply the same profile resolves exactly as it always did
  rm -f "$GWT/state/pools-applied.json"
  profile_resolve "$T" gpi >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "ompgw-claude/claude-opus-5-5"
  assert_eq "$PROFILE_VETO" ""
  _gws_clean
}

# --- workspace.local.yaml: per-box override --------------------------------
#
# A team box under one login per person, each on a different provider, needs
# the product agents - launched by nobody, so never a --profile flag
# - to route to a model THIS login can reach, without editing the workspace's
# own committed file. workspace.local.yaml is gitignored and sits beside it.

_pws_local() { # writes a workspace.local.yaml into the ws-profiles fixture
  _pws
  cat > "$T/workspace.local.yaml" <<'YAML'
worker_profiles:
  localonly: { runtime: claude, model: claude-sonnet-5 }
role_profiles:
  qa: localonly
YAML
}

test_local_file_overrides_the_workspace_role_binding() {
  _pws_local
  # base fixture binds qa: swap; the local file must win
  assert_eq "$(role_profile "$T" qa)" localonly
  rm -rf "$T"
}
test_local_file_leaves_an_unmentioned_role_alone() {
  _pws_local
  # base fixture binds direct: bare; local names nothing for it
  assert_eq "$(role_profile "$T" direct)" bare
  rm -rf "$T"
}
test_local_file_adds_a_profile() {
  _pws_local
  profile_exists "$T" localonly || { echo "profile_exists: localonly missing" >&2; rm -rf "$T"; return 1; }
  assert_eq "$(profile_get "$T" localonly model)" claude-sonnet-5
  rm -rf "$T"
}
test_local_file_absent_changes_nothing() {
  _pws
  assert_eq "$(role_profile "$T" qa)" swap
  rm -rf "$T"
}
test_local_override_reaches_a_product_binding() {
  _pws
  cat >> "$T/workspace.yaml" <<'YAML'
products:
  - name: bundle
    repos: [widget]
    role_profiles: { orchestrator: bare }
YAML
  cat > "$T/workspace.local.yaml" <<'YAML'
products:
  - name: bundle
    role_profiles: { orchestrator: swap }
YAML
  assert_eq "$(role_profile_for "$T" orchestrator bundle)" swap
  rm -rf "$T"
}
test_local_override_does_not_reach_a_different_product() {
  _pws
  cat >> "$T/workspace.yaml" <<'YAML'
products:
  - name: bundle
    repos: [widget]
    role_profiles: { orchestrator: bare }
  - name: other
    repos: [widget]
YAML
  cat > "$T/workspace.local.yaml" <<'YAML'
products:
  - name: bundle
    role_profiles: { orchestrator: swap }
YAML
  assert_eq "$(role_profile_for "$T" orchestrator other)" "$(role_profile "$T" orchestrator)"
  rm -rf "$T"
}
test_cel_profiles_marks_a_local_binding() {
  _pws_local
  local out; out="$(cd "$T" && cmd_profiles 2>&1)"
  assert_contains "$out" "$(printf '%-12s -> localonly' qa)"
  assert_contains "$out" "(local)"
  rm -rf "$T"
}
test_cel_profiles_marks_a_local_only_profile() {
  _pws_local
  local out; out="$(cd "$T" && cmd_profiles localonly 2>&1)"
  assert_contains "$out" "(local)"
  rm -rf "$T"
}

# --- multi-entry products[]/repos[] ---------------------------------------
#
# Local products[]/repos[] entries merge BY NAME, not by position: every
# local entry must be reachable wherever it sits in the base list's order.

_pws_products3() {
  _pws
  sed -i '/^repos:/,$d' "$T/workspace.yaml"
  cat >> "$T/workspace.yaml" <<'YAML'
products:
  - name: alpha
    repos: [widget]
    role_profiles: { solo: bare }
  - name: beta
    repos: [widget]
    role_profiles: { solo: bare }
  - name: gamma
    repos: [widget]
repos:
  - name: widget
    url: git@github.com:someone/widget.git
    prefix: WG
    gate: bun test
YAML
}

test_local_override_reaches_every_matched_product_not_only_the_first() {
  _pws_products3
  cat > "$T/workspace.local.yaml" <<'YAML'
products:
  - name: alpha
    role_profiles: { solo: swap }
  - name: beta
    role_profiles: { solo: inherit }
YAML
  assert_eq "$(role_profile_for "$T" solo alpha)" swap
  assert_eq "$(role_profile_for "$T" solo beta)" inherit
  assert_eq "$(role_profile_for "$T" solo gamma)" "$(role_profile "$T" solo)"
  rm -rf "$T"
}

_pws_repos2() {
  _pws
  sed -i '/^repos:/,$d' "$T/workspace.yaml"
  cat >> "$T/workspace.yaml" <<'YAML'
repos:
  - name: widget
    url: git@github.com:someone/widget.git
    prefix: WG
    gate: bun test
    role_profiles: { solo: bare }
  - name: gadget
    url: git@github.com:someone/gadget.git
    prefix: GD
    role_profiles: { solo: bare }
YAML
}

test_local_override_reaches_every_matched_repo_not_only_the_first() {
  _pws_repos2
  cat > "$T/workspace.local.yaml" <<'YAML'
repos:
  - name: widget
    role_profiles: { solo: swap }
  - name: gadget
    role_profiles: { solo: inherit }
YAML
  assert_eq "$(role_profile_for "$T" solo widget)" swap
  assert_eq "$(role_profile_for "$T" solo gadget)" inherit
  rm -rf "$T"
}

# --- same-name profiles: replace whole, never field-merge -----------------
#
# `via:`, `fallback:` and `thinking:` are runtime-specific routing, not
# defaults to inherit across a runtime switch - via especially, since it
# points at the box's shared auth-gateway, the exact credential this file
# exists to let a login avoid.

test_local_profile_replaces_the_whole_body_not_merges_it() {
  T="$(mktemp -d)"
  cat > "$T/workspace.yaml" <<'YAML'
worker_profiles:
  gw: { runtime: pi, model: codex/gpt-5.5, via: gateway, fallback: openrouter/some/model, thinking: high, for: "base desc" }
YAML
  cat > "$T/workspace.local.yaml" <<'YAML'
worker_profiles:
  gw: { runtime: claude, model: claude-sonnet-5 }
YAML
  assert_eq "$(profile_get "$T" gw runtime)" claude
  assert_eq "$(profile_get "$T" gw model)" claude-sonnet-5
  assert_eq "$(profile_get "$T" gw via)" ""
  assert_eq "$(profile_get "$T" gw fallback)" ""
  assert_eq "$(profile_get "$T" gw thinking)" ""
  assert_eq "$(profile_get "$T" gw for)" ""
  rm -rf "$T"
}

# --- a malformed local file must not take the base config down with it ---

test_malformed_local_file_falls_back_to_the_base_workspace() {
  _pws
  printf 'role_profiles: [this is not a mapping\n' > "$T/workspace.local.yaml"
  assert_eq "$(role_profile "$T" qa)" swap
  assert_eq "$(role_profile "$T" direct)" bare
  assert_eq "$(profile_get "$T" swap model)" gpt-6-astra
  rm -rf "$T"
}

# --- tools: pi's --tools, per profile ---------------------------------------
# A profile may say which tools pi enables (`tools:`, a list or a comma string
# of +name / -name). It renders as pi's --tools and nothing else: no other
# runtime takes it, no entry is free-form, and the inbox and guard extensions
# still load beside it.
_tws() { # <worker_profiles body for workspace.local.yaml>
  _pws
  printf 'worker_profiles:\n%s\n' "$1" > "$T/workspace.local.yaml"
}
test_a_pi_profile_with_tools_launches_with_pi_tools_flag() {
  _tws '  cm: { runtime: pi, model: some-model, tools: [+codemode] }'
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --profile cm --dry-run 2>&1)" \
    || { printf 'refused: %s\n' "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--kind pi" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "--tools +codemode --model some-model" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "--extension $CEL_ROOT/tools/hooks/inbox.omp.ts" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "--extension $CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
test_profile_tools_takes_a_comma_string_and_joins_a_list() {
  _tws '  s: { runtime: pi, model: m, tools: "+codemode, -ask_question" }
  l: { runtime: pi, model: m, tools: [+codemode, -ask_question] }'
  assert_eq "$(profile_tools "$T" s pi)" "+codemode,-ask_question"
  assert_eq "$(profile_tools "$T" l pi)" "+codemode,-ask_question"
  rm -rf "$T"
}
test_a_profile_without_tools_launches_unchanged() {
  _tws '  plain: { runtime: pi, model: some-model }'
  local out; out="$(cd "$T" && cmd_run orchestrator --repo widget --profile plain --dry-run 2>&1)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "--model some-model" || { rm -rf "$T"; return 1; }
  case "$out" in *--tools*) echo "a profile with no tools: got --tools: $out"; rm -rf "$T"; return 1 ;; esac
  assert_eq "$(profile_tools "$T" plain pi)" ""
  rm -rf "$T"
}
test_tools_on_a_runtime_without_a_tools_flag_is_refused() {
  local rt out
  for rt in omp claude; do
    _tws "  t: { runtime: $rt, model: some-model, tools: [+codemode] }"
    out="$(cd "$T" && _in_subshell cmd_run orchestrator --repo widget --profile t --dry-run 2>&1)" \
      && { echo "tools: launched on $rt: $out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "only pi takes (its --tools) - this profile runs $rt" || { rm -rf "$T"; return 1; }
    case "${out//cel agent start/}" in *"agent start"*) echo "launched anyway: $out"; rm -rf "$T"; return 1 ;; esac
    rm -rf "$T"
  done
}
test_a_bad_tools_entry_is_refused() {
  local entry out
  for entry in '"--no-mcp"' '"+Code Mode"' '"+a;rm -rf x"' '"+"' '{ a: b }'; do
    _tws "  t: { runtime: pi, model: some-model, tools: [$entry] }"
    out="$(cd "$T" && _in_subshell cmd_run orchestrator --repo widget --profile t --dry-run 2>&1)" \
      && { echo "bad tools entry $entry launched: $out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "is not +name or -name" || { rm -rf "$T"; return 1; }
    rm -rf "$T"
  done
}
# A bare name is pi's allowlist form: it replaces the whole tool set (read,
# bash, edit and write gone), and pi refuses it mixed with +/- at launch.
test_a_bare_tools_entry_is_refused() {
  local list out
  for list in '[codemode]' '[+codemode, bash]' '"+codemode,bash"'; do
    _tws "  t: { runtime: pi, model: some-model, tools: $list }"
    out="$(cd "$T" && _in_subshell cmd_run orchestrator --repo widget --profile t --dry-run 2>&1)" \
      && { echo "bare tools entry in $list launched: $out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "is not +name or -name (lowercase letters, digits, _ and -): a bare name would replace pi's whole tool set" \
      || { rm -rf "$T"; return 1; }
    case "${out//cel agent start/}" in *"agent start"*) echo "launched anyway: $out"; rm -rf "$T"; return 1 ;; esac
    rm -rf "$T"
  done
}
test_cel_profiles_lists_a_profiles_tools_and_survives_a_bad_one() {
  _tws '  cm: { runtime: pi, model: some-model, tools: [+codemode] }
  bad: { runtime: omp, model: some-model, tools: [+codemode] }'
  local out; out="$(cd "$T" && cmd_profiles 2>/dev/null)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_contains "$out" "tools: +codemode" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "launch: --tools +codemode --model some-model" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "VETOED: profile 'bad' sets tools:, which only pi takes" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# `worker_profiles:` IS NOW `profiles:` (lib/renames.sh): a workspace may say
# either; both are read for one release, and `profiles:` wins a name both
# declare - in workspace.yaml and in workspace.local.yaml alike.
test_profiles_key_is_read_beside_the_old_worker_profiles_key() {
  T="$(mktemp -d)"; mkdir -p "$T/repos/widget"
  printf 'name: alpha\nrepos:\n  - name: widget\nprofiles:\n  fresh: { runtime: omp, model: m-new }\n  both: { runtime: omp, model: from-profiles }\nworker_profiles:\n  old: { runtime: codex, model: m-old }\n  both: { runtime: omp, model: from-worker }\n' > "$T/workspace.yaml"
  assert_eq "$(profile_names "$T" | sort | tr '\n' ' ')" "both fresh old " || { rm -rf "$T"; return 1; }
  assert_eq "$(profile_get "$T" old model)" m-old || { rm -rf "$T"; return 1; }
  assert_eq "$(profile_get "$T" fresh model)" m-new || { rm -rf "$T"; return 1; }
  assert_eq "$(profile_get "$T" both model)" from-profiles || { rm -rf "$T"; return 1; }
  profile_exists "$T" fresh || { rm -rf "$T"; return 1; }
  # a local file may add either key; its names win over the base's
  printf 'profiles:\n  old: { runtime: omp, model: local-new }\nworker_profiles:\n  extra: { runtime: omp, model: local-old }\n' > "$T/workspace.local.yaml"
  assert_eq "$(profile_get "$T" old model)" local-new || { rm -rf "$T"; return 1; }
  assert_eq "$(profile_get "$T" extra model)" local-old || { rm -rf "$T"; return 1; }
  assert_eq "$(profile_get "$T" both model)" from-profiles || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# --- Claude Code through the gateway ----------------------------------
# A `via: gateway` claude profile reaches the gateway with Claude Code's own
# spelling: the bare id (what a gateway with no pools serves, as today) and,
# once pools are applied, <pool>/<id>. No provider prefix: claude has no
# provider list, only one --model.
_gclaude() {
  _gws
  cat >>"$T/workspace.yaml" <<'YAML'
  gcl: { runtime: claude, model: claude-opus-5-5, via: gateway }
  gclp: { runtime: claude, model: claude-opus-5-5, via: gateway, pool: personal }
  gclspell: { runtime: claude, model: work/claude-opus-5-5, via: gateway }
  gclbad: { runtime: claude, model: gpt-5.5, via: gateway }
  gcln: { runtime: claude, model: claude-opus-5-5 }
YAML
  local w p; w="$(printf uuid-w | sha256sum | cut -c1-6)"; p="$(printf uuid-p | sha256sum | cut -c1-6)"
  printf '{"type":"claude","account_uuid":"uuid-w"}' >"$GWT/state/auth/claude-11111111-w@example.com.json"
  printf '{"type":"claude","account_uuid":"uuid-p"}' >"$GWT/state/auth/claude-22222222-p@example.com.json"
  cat >>"$CEL_CONFIG_FILE" <<EOF
  pools:
    work: { accounts: ["$w"] }
    personal: { accounts: ["$p"] }
  default_pool: work
  default_overflow: personal
EOF
  cat >"$GWT/gwstub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models)
    if [ -e "$CEL_GATEWAY_STATE/pools-applied.json" ]; then
      printf '%s\n' '{"data":[{"id":"work/claude-opus-5-5"},{"id":"personal/claude-opus-5-5"}]}'
    else
      printf '%s\n' '{"data":[{"id":"claude-opus-5-5"},{"id":"omp/claude-opus-5-5"}]}'
    fi ;;
esac
EOS
}
test_profile_claude_via_gateway_is_the_bare_id_before_pools_apply() {
  _gclaude
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gcl >/dev/null 2>&1
  assert_eq "$PROFILE_VETO" "" || { _gws_clean; return 1; }
  assert_eq "$PROFILE_MODEL" "claude-opus-5-5" || { _gws_clean; return 1; }
  assert_eq "$PROFILE_VIA" gateway
  _gws_clean
}
test_profile_claude_via_gateway_resolves_to_its_pool_id_once_applied() {
  _gclaude
  printf '{}' >"$GWT/state/pools-applied.json"
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gcl >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "work/claude-opus-5-5" || { _gws_clean; return 1; }
  assert_eq "$PROFILE_VETO" "" || { _gws_clean; return 1; }
  assert_contains "$PROFILE_NOTE" "pool work (box default)" || { _gws_clean; return 1; }
  profile_resolve "$T" gclp >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "personal/claude-opus-5-5" || { _gws_clean; return 1; }
  _gws_clean
}
# A pool spelled in the model is refused until pools apply: no account carries
# the pool yet, and the gateway would answer the launch with an unknown model.
test_profile_claude_via_gateway_refuses_a_pool_spelled_model_before_apply() {
  _gclaude
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gclspell >/dev/null 2>&1
  assert_contains "$PROFILE_VETO" "pools are not applied on this gateway yet" || { _gws_clean; return 1; }
  _gws_clean
}
# Once applied, a claude route that resolves to no pool is vetoed by name: the
# gateway would refuse the unprefixed id.
test_profile_claude_via_gateway_with_no_pool_is_vetoed_once_applied() {
  _gclaude
  printf '{}' >"$GWT/state/pools-applied.json"
  sed -i '/default_pool:/d; /default_overflow:/d' "$CEL_CONFIG_FILE"
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gcl >/dev/null 2>&1
  assert_contains "$PROFILE_VETO" "names no pool and gateway.default_pool is unset" || { _gws_clean; return 1; }
  case "$PROFILE_MODEL" in ompgw*) echo "a claude route used the pi provider: $PROFILE_MODEL"; _gws_clean; return 1 ;; esac
  _gws_clean
}
# Claude Code takes Claude model ids only; a Codex id on a claude runtime is a
# veto by name, never silently sent to the gateway.
test_profile_claude_via_gateway_serves_claude_models_only() {
  _gclaude
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gclbad >/dev/null 2>&1
  assert_contains "$PROFILE_VETO" "claude via gateway serves claude models only (got 'gpt-5.5')" || { _gws_clean; return 1; }
  _gws_clean
}
# Claude Code through the gateway follows the workspace map like Pi and omp: a
# mapped workspace's claude profile bills its mapped pool, and one that spells
# another pool, in its model or its pool:, is refused by name.
test_profile_claude_via_gateway_follows_the_workspace_map() {
  _gclaude
  printf '  workspace_pools:\n    alpha: personal\n' >>"$CEL_CONFIG_FILE"
  printf '{}' >"$GWT/state/pools-applied.json"
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gcl >/dev/null 2>&1
  assert_eq "$PROFILE_VETO" "" || { _gws_clean; return 1; }
  assert_eq "$PROFILE_MODEL" "personal/claude-opus-5-5" || { _gws_clean; return 1; }
  assert_contains "$PROFILE_NOTE" "pool personal (gateway.workspace_pools)" || { _gws_clean; return 1; }
  profile_resolve "$T" gclspell >/dev/null 2>&1
  assert_contains "$PROFILE_VETO" "alpha's agents bill pool personal (gateway.workspace_pools); this launch names work (named in the model)" || { _gws_clean; return 1; }
  _gws_clean
}

# Once pools apply, a workspace on the map bills its mapped pool through its
# profiles: a profile naming another pool is vetoed by name, and the mapped
# pool is named as the reason the choice is made.
test_profile_pool_follows_the_workspace_map_and_refuses_another() {
  _gws_pools
  printf '  workspace_pools:\n    alpha: work\n' >>"$CEL_CONFIG_FILE"
  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE PROFILE_VETO
  profile_resolve "$T" gpi >/dev/null 2>&1
  assert_eq "$PROFILE_MODEL" "ompgw-claude/work/claude-opus-5-5" || { _gws_clean; return 1; }
  assert_contains "$PROFILE_NOTE" "pool work (gateway.workspace_pools)" || { _gws_clean; return 1; }
  profile_resolve "$T" gpers >/dev/null 2>&1
  assert_contains "$PROFILE_VETO" "alpha's agents bill pool work (gateway.workspace_pools); this launch names personal (profile gpers pool:)" || { _gws_clean; return 1; }
  _gws_clean
}
