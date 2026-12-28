# shellcheck shell=bash
# `cel gateway` - several subscriptions behind one loopback door, served by
# CLIProxyAPI.
#
# Nothing here starts a proxy, contacts an account or touches the owner's
# ~/.pi/agent/models.json: `cli-proxy-api`, `herdr`, `omp` and `curl` are stubs
# on a prepended PATH that log their argv and print canned JSON, the config
# file and the auth-dir are fixtures under mktemp, and the fixture token is
# asserted AGAINST - one api-key unlocks every subscription in the vault, so it
# must never reach stdout, a service file or models.json.
#
# THE OMP STUB IS A TRIPWIRE. No `cel gateway` verb may shell out to omp; if
# one does, the argv log it writes fails the last test in this file rather
# than being discovered on a live box.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/gateway.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/tests/lib/run-cmd-helpers.sh"

GW_FIXTURE_SECRET='gw-fixture-secret-do-not-print'

# The auth-dir as CLIProxyAPI really writes it (SPIKE-cliproxy.report.md):
# one OAuth JSON per account, `claude-<hash>-<email>.json` and
# `codex-<hash>-<email>-<plan>.json`. The plan rides in the codex filename and
# nowhere else, which is why status reads the NAME and not only the contents.

_gw_auth_fixture() { # <dir>
  local d="$1"
  mkdir -p "$d"; chmod 700 "$d"
  cat >"$d/claude-a1b2c3d4-someone@example.invalid.json" <<EOF
{"access_token":"$GW_FIXTURE_SECRET","refresh_token":"$GW_FIXTURE_SECRET",
 "account":{"email_address":"someone@example.invalid","uuid":"aaaaaaaa-1111"}}
EOF
  cat >"$d/codex-9f8e7d6c-other@example.invalid-plus.json" <<EOF
{"access_token":"$GW_FIXTURE_SECRET",
 "account":{"email_address":"other@example.invalid"}}
EOF
  chmod 600 "$d"/*.json
}

_gw_setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/pi"
  export CEL_CONFIG_FILE="$T/config.yaml"
  export CEL_GATEWAY_STATE="$T/state"
  # The registry is a FIXTURE too: pools --check and --json read the box's workspaces from it, never the live one.
  export CEL_REGISTRY="$T/registry.yaml"
  # services.d is a FIXTURE, always: `cel gateway install` registers a box
  # service, and a test that let it write to the real ~/.config/cel/services.d
  # left the live steward sweeping services this suite invented.
  export CEL_SERVICES_D="$T/services.d"
  export CEL_SERVICES_STATE="$T/services-state"
  export CEL_PI_AGENT_DIR="$T/pi"
  export CEL_PI_CODEX_CATALOG_FILE="$T/pi-catalog.json"
  jq -n '
    {off:null,minimal:null,low:"low",medium:"medium",high:"high",xhigh:"xhigh",max:"max"} as $map |
    {supportsMidConvoEffort:true,supportsMidConvoSystemMessages:true,supportsMidConvoToolChanges:true,
     forceAdaptiveThinking:true,supportsTemperature:false,supportsStrictTools:true} as $compat |
    [{id:"gpt-5.5",name:"GPT fixture",api:"openai-responses",contextWindow:272000,maxTokens:128000,reasoning:true,input:["text","image"],thinkingLevelMap:{medium:"medium"}},
     (["claude-sonnet-4-6","claude-opus-5-5","claude-sonnet-5-5"][] |
       {id:.,name:.,api:"anthropic-messages",contextWindow:1000000,maxTokens:128000,reasoning:true,input:["text","image"],thinkingLevelMap:$map,compat:$compat})]
  ' >"$CEL_PI_CODEX_CATALOG_FILE"
  unset CEL_GATEWAY_STUB
  cat >"$T/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'Claude Code 2.1.299'
EOF
  chmod +x "$T/bin/claude"
  cat >"$T/bin/cli-proxy-api" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/cpa.argv"
exit 0
EOF
  # THE TRIPWIRE. Any omp invocation from a gateway verb lands here.
  cat >"$T/bin/omp" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/omp.argv"
exit 0
EOF
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/herdr.argv"
exit 0
EOF
  # The only HTTP this feature does: an unauthenticated GET /healthz and a
  # bearer-authenticated GET /v1/models. The stub records the whole argv so a
  # test can prove what was and was not sent.
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/curl.argv"
url=""
for a in "\$@"; do case "\$a" in http://*|https://*) url="\$a" ;; esac; done
case "\$url" in
  *:8319/healthz) exit "\${GW_DOOR_DOWN:-0}" ;;
  */healthz)   exit "\${GW_DOWN:-0}" ;;
  */v1/models)
    [ -z "\${GW_MODELS_DOWN:-}" ] || exit 22
    if [ -n "\${GW_MODELS:-}" ]; then printf '%s\n' "\$GW_MODELS"; else
    printf '%s\n' '{"data":[{"id":"gpt-5.5","context_length":272000,"max_output_tokens":8192},{"id":"claude-sonnet-4-6","context_length":200000,"max_output_tokens":64000},{"id":"claude-opus-5-5","context_length":1000000,"max_output_tokens":128000},{"id":"claude-opus-4-8","context_length":1000000,"max_output_tokens":128000},{"id":"claude-custom-unknown","context_length":200000,"max_output_tokens":64000}]}'; fi ;;
  */v0/management/auth-files/status)
    : > "$T/patched"
    # CLIProxyAPI's on/off: the PATCH names the file and its disabled flag, and the stub rewrites that file's flag the way the gateway does. GW_STATUS_FAIL makes the gateway refuse the PATCH and leaves the file as it was.
    prev=""; for a in "\$@"; do
      if [ "\$prev" = -d ]; then
        printf '%s\n' "\$a" >> "$T/curl.status.body"
        f="$T/state/auth/\$(printf '%s' "\$a" | jq -r .name)"
        [ -z "\${GW_STATUS_FAIL:-}" ] && [ -f "\$f" ] && jq --argjson d "\$(printf '%s' "\$a" | jq '.disabled')" '.disabled = \$d' "\$f" >"\$f.tmp" && mv "\$f.tmp" "\$f"
      fi
      prev="\$a"; done
    printf '%s\n' "\${http_proxy:-}\${HTTP_PROXY:-}\${https_proxy:-}\${HTTPS_PROXY:-}\${all_proxy:-}\${ALL_PROXY:-}" >> "$T/curl.proxyenv"
    cat >/dev/null
    [ -z "\${GW_STATUS_FAIL:-}" ] || exit 22
    # GW_STATUS_TIMEOUT: the change took effect (above) but the client was cut off before the answer
    [ -z "\${GW_STATUS_TIMEOUT:-}" ] || exit 28
    printf '{"status":"ok"}' ;;
  */v0/management/auth-files)
    # the gateway's own listing, each file's disabled flag as it stands; GW_LIST_DOWN makes it unreadable
    cat >/dev/null
    [ -z "\${GW_LIST_DOWN:-}" ] || exit 22
    # GW_LIST_FAIL_AFTER_PATCH: the listing is unreadable once a PATCH has been sent
    [ -z "\${GW_LIST_FAIL_AFTER_PATCH:-}" ] || [ ! -e "$T/patched" ] || exit 22
    for f in "$T/state/auth"/*.json; do [ -f "\$f" ] || continue; jq -c --arg n "\$(basename "\$f")" '{name: \$n, disabled: (.disabled == true), status: "active"}' "\$f"; done | jq -sc '{files: .}' ;;
  */v0/management/auth-files/fields)
    prev=""; for a in "\$@"; do
      if [ "\$prev" = -d ]; then
        printf '%s\n' "\$a" >> "$T/curl.body"
        # CLIProxyAPI rewrites the auth file a PATCH names; the stub does the same, so a later apply sees the prefix the gateway left.
        f="$T/state/auth/\$(printf '%s' "\$a" | jq -r .name)"
        [ -f "\$f" ] && jq --arg p "\$(printf '%s' "\$a" | jq -r .prefix)" '.prefix = \$p' "\$f" >"\$f.tmp" && mv "\$f.tmp" "\$f"
      fi
      prev="\$a"; done
    printf '%s\n' "\${http_proxy:-}\${HTTP_PROXY:-}\${https_proxy:-}\${HTTPS_PROXY:-}\${all_proxy:-}\${ALL_PROXY:-}" >> "$T/curl.proxyenv"
    cat >/dev/null
    printf '{"status":"ok"}' ;;
  *) exit 7 ;;
esac
EOF
  chmod +x "$T/bin/cli-proxy-api" "$T/bin/omp" "$T/bin/herdr" "$T/bin/curl"
  PATH="$T/bin:$PATH"
}
_gw_teardown() {
  rm -rf "$T"
  unset CEL_CONFIG_FILE CEL_GATEWAY_STATE CEL_PI_AGENT_DIR CEL_SERVICES_D CEL_SERVICES_STATE CEL_PI_CODEX_CATALOG_FILE
}

# 6 hex of sha256 of the file's account_uuid (codex: account_id).
_gw_acct_id() { printf '%s' "$1" | sha256sum | cut -c1-6; }
_gw_seats_fixture() { # <dir>
  local d="$1"
  mkdir -p "$d"; chmod 700 "$d"
  printf '{"type":"claude","access_token":"%s","account_uuid":"uuid-seat-one","organization_uuid":"org-shared"}\n' \
    "$GW_FIXTURE_SECRET" >"$d/claude-c0ffee11-seat-one@example.com.json"
  printf '{"type":"claude","access_token":"%s","account_uuid":"uuid-seat-two","organization_uuid":"org-shared","disabled":true}\n' \
    "$GW_FIXTURE_SECRET" >"$d/claude-c0ffee11-seat-two@example.com.json"
  printf '{"type":"claude","access_token":"%s","account_uuid":"uuid-solo","organization_uuid":"org-solo"}\n' \
    "$GW_FIXTURE_SECRET" >"$d/claude-d00d0001-solo@example.com.json"
  printf '{"type":"codex","access_token":"%s","account_id":"acct-codex"}\n' \
    "$GW_FIXTURE_SECRET" >"$d/codex-9f8e7d6c-coder@example.com-plus.json"
  chmod 600 "$d"/*.json
  SEAT1="$(_gw_acct_id uuid-seat-one)"; SEAT2="$(_gw_acct_id uuid-seat-two)"; SOLO="$(_gw_acct_id uuid-solo)"
}
_gw_pools_config() { # <yaml under gateway:> - keeps the installed port
  local port; port="$(gateway_port)"
  printf 'gateway:\n  port: %s\n%s\n' "$port" "$1" >"$CEL_CONFIG_FILE"
}
_gw_pools_check() { # -> output in POOLS_OUT, rc in POOLS_RC
  POOLS_RC=0; POOLS_OUT="$(cmd_gateway pools --check 2>&1)" || POOLS_RC=$?
}


# A workspace on this box for the pools checks: the alpha fixture renamed and
# given a kind, registered in this test's own registry.
_gw_ws() { # <name> <kind> [workspace.yaml lines to append] -> its dir
  local d="$T/ws-$1"
  mkdir -p "$d"
  cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$d/workspace.yaml"
  sed -i "s/^name: alpha\$/name: $1/; s/^kind: hustle\$/kind: $2/" "$d/workspace.yaml"
  [ -z "${3:-}" ] || printf '%s\n' "$3" >>"$d/workspace.yaml"
  declare -F registry_add >/dev/null || . "$CEL_ROOT/lib/registry.sh"
  registry_add "$1" "$d" ""
  printf '%s' "$d"
}

# --- a workspace that cannot be checked --------------------------------------
# Once the pools are checked, a workspace whose settings cannot be read is a fault, not a clean
# workspace: --check names it in plain words, --json counts it, --apply refuses, and a Claude launch
# from it is refused once the pools apply. Each fixture is a registered workspace of this box.

_guc_fixture() { # a gateway with two pools; no workspace yet
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work"
}

# A workspace whose repo names a role_profiles that is not a map (it is string): the wrong shape.
_guc_shape() {
  local d; d="$(_gw_ws shape hustle)"
  sed -i 's/^    gate: bun test$/    gate: bun test\n    role_profiles: oops/' "$d/workspace.yaml"
}

# A workspace.yaml that is not YAML at all.
_guc_unreadable() {
  local d; d="$(_gw_ws unread hustle)"
  printf 'repos: [oops\n' >"$d/workspace.yaml"
}

# A registered workspace whose folder is gone.
_guc_gone() {
  local d; d="$(_gw_ws gone hustle)"
  rm -rf "$d"
}

test_pools_check_names_a_workspace_whose_role_profiles_is_the_wrong_shape() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null; _guc_shape
  _gw_pools_check
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.shape: shape could not be checked - role_profiles of repo widget is not a map (it is string)" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  case "$POOLS_OUT" in *jq*) echo "a jq error reached the owner: $POOLS_OUT"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}

test_pools_check_names_a_workspace_yaml_that_cannot_be_read_or_parsed() {
  _guc_fixture; _guc_unreadable
  _gw_pools_check
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.unread: unread could not be checked - its workspace.yaml cannot be read or parsed as YAML" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_check_names_a_registered_workspace_whose_folder_is_missing() {
  _guc_fixture; _guc_gone
  _gw_pools_check
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.gone: gone could not be checked - its folder" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "is missing" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_json_counts_an_unchecked_workspace_as_a_fault() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null; _guc_shape
  local js; js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -r .ok <<<"$js")" false || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '[.faults[] | select(.field == "workspace.shape") | .line] | join("")' <<<"$js")" "could not be checked" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_apply_refuses_while_a_workspace_cannot_be_checked() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null; _guc_shape
  local out rc=0
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_contains "$out" "could not be checked" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  [ ! -e "$CEL_GATEWAY_STATE/pools-applied.json" ] || { echo "the pools were applied anyway"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_check_says_so_when_the_registry_cannot_be_read() {
  _guc_fixture
  printf 'workspaces: [oops\n' >"$CEL_REGISTRY"
  _gw_pools_check
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "the workspace registry cannot be read, so no workspace is checked" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_check_passes_when_every_workspace_can_be_checked() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

test_a_claude_launch_from_an_unchecked_workspace_is_refused_once_pools_apply() {
  _guc_fixture; _guc_shape
  local d out rc=0; d="$(registry_path shape)"
  printf '{}' >"$CEL_GATEWAY_STATE/pools-applied.json"
  out="$( _run_box_login_refuse shape-orch orchestrator "$d" gcl claude gateway 2>&1 )" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude launch from an unchecked workspace was admitted: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "workspace.shape: shape could not be checked - role_profiles of repo widget is not a map (it is string)" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  _gw_teardown
}

test_a_non_claude_launch_from_an_unchecked_workspace_is_not_refused() {
  _guc_fixture; _guc_shape
  local d out rc=0; d="$(registry_path shape)"
  printf '{}' >"$CEL_GATEWAY_STATE/pools-applied.json"
  out="$( _run_box_login_refuse shape-orch orchestrator "$d" "" omp "" 2>&1 )" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  _gw_teardown
}

test_a_claude_launch_from_a_checked_workspace_is_not_refused_as_unchecked() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null
  local d out rc=0; d="$(registry_path alpha)"
  printf '{}' >"$CEL_GATEWAY_STATE/pools-applied.json"
  out="$( _run_box_login_refuse alpha-orch orchestrator "$d" gcl claude gateway 2>&1 )" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  _gw_teardown
}

# --- review round 2 (#844): pipelines, lanes, folders, runtime, local overlay, save, refusal line -----------

_guc_profile_claude() { # a claude profile with no via: gateway, bound to the orchestrator of workspace <dir>
  printf '%s\n' 'worker_profiles:' '  opus: { runtime: claude, model: claude-opus-5-5 }' 'role_profiles:' '  orchestrator: opus' >>"$1/workspace.yaml"
}

test_pools_check_names_a_pipeline_whose_step_is_not_a_map() {
  _guc_fixture; local d; d="$(_gw_ws alpha hustle)"; _guc_profile_claude "$d"
  mkdir -p "$d/.cel/pipelines"; printf 'steps:\n  - plain\n  - profile: opus\n' >"$d/.cel/pipelines/p1.yaml"
  _gw_pools_check
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha: alpha could not be checked - pipeline p1.yaml: step 1 is not a map" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_check_names_a_pipeline_whose_root_is_a_list() {
  _guc_fixture; local d; d="$(_gw_ws alpha hustle)"; _guc_profile_claude "$d"
  mkdir -p "$d/.cel/pipelines"; printf -- '- profile: opus\n' >"$d/.cel/pipelines/p2.yaml"
  _gw_pools_check
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "pipeline p2.yaml is not a map" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_check_names_an_unreadable_lane_launch_profile() {
  _guc_fixture; local d; d="$(_gw_ws alpha hustle)"; _guc_profile_claude "$d"
  mkdir -p "$d/.cel/solo/prod/lane-a"; printf 'opus\n' >"$d/.cel/solo/prod/lane-a/launch-profile"
  chmod 000 "$d/.cel/solo/prod/lane-a/launch-profile"
  _gw_pools_check
  chmod 600 "$d/.cel/solo/prod/lane-a/launch-profile"
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha: alpha could not be checked - the launch-profile of lane prod/a cannot be read" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_check_names_an_unlistable_pipelines_folder() {
  _guc_fixture; local d; d="$(_gw_ws alpha hustle)"
  mkdir -p "$d/.cel/pipelines"; chmod 000 "$d/.cel/pipelines"
  _gw_pools_check
  chmod 700 "$d/.cel/pipelines"
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha: alpha could not be checked - the .cel/pipelines folder cannot be listed" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_check_names_a_runtime_that_is_not_a_map_and_leaks_no_jq_error() {
  _guc_fixture; local d; d="$(_gw_ws alpha hustle)"
  sed -i 's/^runtime: .*$/runtime: oops/' "$d/workspace.yaml"
  local err; _gw_pools_check
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha: alpha could not be checked - runtime is not a map (it is string)" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  case "$POOLS_OUT" in *jq*) echo "a jq error reached the owner: $POOLS_OUT"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}

test_a_broken_workspace_local_yaml_is_a_warning_and_leaves_the_check_passing() {
  _guc_fixture; local d; d="$(_gw_ws alpha hustle)"
  printf 'role_profiles: [oops\n' >"$d/workspace.local.yaml"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha: its workspace.local.yaml is not YAML, so its overrides are ignored; checked with workspace.yaml alone" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --json | jq -c '[.ok, [.faults[].field]]')" '[true,[]]' || { _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_set_saves_past_a_workspace_that_cannot_be_checked() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null; _guc_shape
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\"],\"personal\":[\"$SOLO\"]},\"default_pool\":\"work\"}" >"$T/keep.json"
  local js rc=0
  js="$(cmd_gateway pools set --file "$T/keep.json" --json)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$js"; _gw_teardown; return 1; }
  assert_eq "$(jq -c '[.ok, .saved]' <<<"$js")" '[true,true]' || { printf '%s\n' "$js"; _gw_teardown; return 1; }
  assert_contains "$(jq -r '[.warnings[].line] | join(" ")' <<<"$js")" "workspace.shape: shape could not be checked" || { printf '%s\n' "$js"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_check_with_no_pools_configured_names_it_but_faults_nothing() {
  _gw_setup; cmd_gateway install --no-start >/dev/null; _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null; _guc_shape
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "could not be checked" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

test_a_refused_claude_launch_ends_with_the_workspace_and_key_sentence() {
  _guc_fixture; _guc_shape
  local d out rc=0 last; d="$(registry_path shape)"
  printf '{}' >"$CEL_GATEWAY_STATE/pools-applied.json"
  out="$( _run_box_login_refuse shape-orch orchestrator "$d" gcl claude gateway 2>&1 )" || rc=$?
  [ "$rc" != 0 ] || { echo "a claude launch from an unchecked workspace was admitted"; _gw_teardown; return 1; }
  last="$(printf '%s\n' "$out" | tail -n 1)"
  assert_contains "$last" "workspace.shape: shape could not be checked - role_profiles of repo widget is not a map (it is string)" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  _gw_teardown
}

# --- a broken overlay, as the launch sees it (Main's rule) ---------------------------------------------
# The committed workspace.yaml binds the orchestrator to gcl (claude via the gateway). A workspace.local.yaml
# that names gcln (claude, no via:) is broken, so the merge ignores it: the launch resolves to gcl and is not
# refused. Once the overlay is mended, its gcln binding is in the merged view and the box-login rule refuses it.

_b254_gateway_launch_fixture() { # the run-cmd fixture: pools applied, the orchestrator bound to gcl
  _claude_gw_ws
  printf 'role_profiles:\n  orchestrator: gcl\n' >>"$T/workspace.yaml"
  _pools_apply
}

test_a_broken_overlay_that_named_a_claude_profile_does_not_refuse_the_committed_launch() {
  _b254_gateway_launch_fixture
  printf 'role_profiles: [\n  orchestrator: gcln\n' >"$T/workspace.local.yaml"
  local out rc=0
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>&1)" || rc=$?
  if [ "$rc" != 0 ] || [[ "$out" == *"box's own login"* ]]; then
    echo "a launch with a broken overlay was refused, or named the overlay's claude profile: rc=$rc: $out"
    _ws_gateway_clean; return 1
  fi
  # the committed profile gcl is via the gateway: its launch carries the gateway door's base URL, which the
  # box's own login (gcln, no via:) never does. gcl and gcln share a model, so the route is what tells them apart.
  assert_contains "$out" "\"ANTHROPIC_BASE_URL\":\"http://127.0.0.1:8319\"" || { printf '%s\n' "$out"; _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

test_mending_the_overlay_brings_back_the_box_login_refusal() {
  _b254_gateway_launch_fixture
  printf 'role_profiles:\n  orchestrator: gcln\n' >"$T/workspace.local.yaml"
  local out rc=0
  out="$(cd "$T" && cmd_run orchestrator --repo widget --dry-run 2>&1)" || rc=$?
  if [ "$rc" = 0 ]; then echo "a mended overlay naming a claude profile with no via: was admitted: $out"; _ws_gateway_clean; return 1; fi
  assert_contains "$out" "would run claude on the box's own login: profile gcln has no via: gateway" || { printf '%s\n' "$out"; _ws_gateway_clean; return 1; }
  _ws_gateway_clean
}

# --- review round 3 (#844): the real command, and lane folders -----------------------------------------------

# `cel gateway pools --json` feeds the Accounts screen, and bin/cel runs under set -euo pipefail: a look that says no
# must not end the command. The other tests call the function without those options, so this one runs bin/cel.
test_the_real_pools_json_command_answers_for_every_workspace_that_cannot_be_checked() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null
  local js rc d
  _guc_json() { # <what> <field> <words>: bin/cel answers, is not ok, and names the field with the words
    rc=0; js="$("$CEL_ROOT/bin/cel" gateway pools --json 2>/dev/null)" || rc=$?
    [ "$rc" = 0 ] && [ "$(jq -r .ok <<<"$js" 2>/dev/null)" = false ] \
      && [[ "$(jq -r --arg f "$2" '[.faults[] | select(.field == $f) | .line] | join(" ")' <<<"$js")" == *"$3"* ]] \
      || { echo "$1: rc $rc, answered: ${js:-nothing}"; return 1; }
  }
  rc=0; js="$("$CEL_ROOT/bin/cel" gateway pools --json 2>/dev/null)" || rc=$?
  { [ "$rc" = 0 ] && [ "$(jq -r .ok <<<"$js")" = true ]; } || { echo "a sound box: rc $rc, answered: ${js:-nothing}"; _gw_teardown; return 1; }
  d="$(_gw_ws lanes hustle)"; mkdir -p "$d/.cel/pipelines"; printf -- '- profile: opus\n' >"$d/.cel/pipelines/p.yaml"
  _guc_json "a pipeline of the wrong shape" workspace.lanes "pipeline p.yaml is not a map" || { _gw_teardown; return 1; }
  _guc_shape
  _guc_json "a key of the wrong shape" workspace.shape "could not be checked" || { _gw_teardown; return 1; }
  _guc_gone
  _guc_json "a missing folder" workspace.gone "is missing" || { _gw_teardown; return 1; }
  printf 'workspaces: [oops\n' >"$CEL_REGISTRY"
  _guc_json "an unreadable registry" workspace.registry "cannot be read" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_pools_check_names_a_lane_folder_that_cannot_be_opened() {
  _guc_fixture; local d; d="$(_gw_ws alpha hustle)"; _guc_profile_claude "$d"
  mkdir -p "$d/.cel/solo/prod/lane-a"; printf 'opus\n' >"$d/.cel/solo/prod/lane-a/launch-profile"
  chmod 000 "$d/.cel/solo/prod/lane-a"
  local why wrc=0 look lrc=0
  why="$(_gateway_settings_why "$d")" || wrc=$?
  look="$(_gateway_claude_profile_unbilled alpha "$d" 2>&1)" || lrc=$?
  _gw_pools_check
  chmod 700 "$d/.cel/solo/prod/lane-a"
  assert_eq "$wrc $lrc $POOLS_RC" "1 1 1" || { printf '%s\n%s\n%s\n' "$why" "$look" "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$look" "the folder of lane prod/a cannot be listed" || { _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha: alpha could not be checked - the folder of lane prod/a cannot be listed" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

# --- b255: a failing sign-in reading through bin/cel, which runs under errexit: --json answers every failing case ----

test_the_real_pools_json_command_answers_when_a_sign_in_reading_cannot_be_read() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null
  local js rc=0 f d p a l pth
  _guc_sign_in() { # <what>: bin/cel answers rc 0 with JSON, and says in a warning that a sign-in could not be read
    rc=0; js="$("$CEL_ROOT/bin/cel" gateway pools --json 2>/dev/null)" || rc=$?
    [ "$rc" = 0 ] && jq -e '.warnings | type == "array"' <<<"$js" >/dev/null 2>&1 \
      && [[ "$(jq -r '[.warnings[] | select(.field == "gateway.sign_in") | .line] | join(" ")' <<<"$js")" == *"could not be read"* ]] \
      || { echo "$1: rc $rc, answered: ${js:-nothing}"; return 1; }
  }
  f=""
  while IFS=$'\t' read -r p a l pth; do
    if [ "${pth##*/}" = "claude-c0ffee11-seat-one@example.com.json" ]; then f="$(. "$CEL_ROOT/lib/quota.sh"; _sub_cache_file "$p" "$a" "${pth##*/}")"; fi
  done < <(. "$CEL_ROOT/lib/quota.sh"; _cpa_accounts)
  [ -n "$f" ] || { echo "no reading path for seat one"; _gw_teardown; return 1; }
  mkdir -p "${f%/*}"; printf 'not json' >"$f"
  _guc_sign_in "a reading that is not JSON" || { _gw_teardown; return 1; }
  rm -f "$f"
  d="$(. "$CEL_ROOT/lib/quota.sh"; _sub_cache_dir)"
  rm -rf "$d"; mkdir -p "${d%/*}"; : >"$d"
  _guc_sign_in "a cache that is not a directory" || { _gw_teardown; return 1; }
  _gw_teardown
}

# A reading that is JSON but whose extra is not a map is not "no login dead": it is unknown.
test_the_real_pools_json_command_says_a_reading_whose_extra_is_not_a_map_is_unknown() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null
  local f="" p a l pth rc=0 js
  while IFS=$'\t' read -r p a l pth; do
    if [ "${pth##*/}" = "claude-c0ffee11-seat-one@example.com.json" ]; then f="$(. "$CEL_ROOT/lib/quota.sh"; _sub_cache_file "$p" "$a" "${pth##*/}")"; fi
  done < <(. "$CEL_ROOT/lib/quota.sh"; _cpa_accounts)
  [ -n "$f" ] || { echo "no reading path for seat one"; _gw_teardown; return 1; }
  mkdir -p "${f%/*}"; printf '{"provider":"claude","account":"x","extra":"x"}' >"$f"
  js="$("$CEL_ROOT/bin/cel" gateway pools --json 2>/dev/null)" || rc=$?
  { [ "$rc" = 0 ] && [[ "$(jq -r '[.warnings[] | select(.field == "gateway.sign_in") | .line] | join(" ")' <<<"$js")" == *"could not be read"* ]]; } \
    || { echo "rc $rc, answered: ${js:-nothing}"; _gw_teardown; return 1; }
  _gw_teardown
}

# A cache whose folder cannot be searched (its parent is closed to us) is not "never read": it cannot be looked at, so unknown.
test_the_real_pools_json_command_says_a_sign_in_cache_whose_parent_cannot_be_searched_is_unknown() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null
  local d parent rc=0 js
  d="$(. "$CEL_ROOT/lib/quota.sh"; _sub_cache_dir)"
  mkdir -p "$d"; parent="${d%/*}"
  chmod 000 "$parent"
  js="$("$CEL_ROOT/bin/cel" gateway pools --json 2>/dev/null)" || rc=$?
  chmod 700 "$parent"
  { [ "$rc" = 0 ] && [[ "$(jq -r '[.warnings[] | select(.field == "gateway.sign_in") | .line] | join(" ")' <<<"$js")" == *"could not be read"* ]]; } \
    || { echo "rc $rc, answered: ${js:-nothing}"; _gw_teardown; return 1; }
  _gw_teardown
}

# An agent launches on an account whose sign-in cel could not read, so a bot does too - in that pool and in every other one.
# Asked of routeOf, which decides: a pool cel knows is dead still stops every bot, as any other fault does.
test_a_bot_runs_on_an_account_whose_sign_in_could_not_be_read() {
  _guc_fixture; _gw_ws alpha hustle >/dev/null; _gw_ws beta personal >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work
  workspace_pools:
    beta: personal"
  : >"$(gateway_pools_applied_file)"
  local f="" p a l pth out
  _guc_route() { # <workspace> -> the pool its bot bills, or the refusal
    /bin/bash "$CEL_ROOT/tools/bots/host.sh" pool "$1" >"$T/facts.json" 2>"$T/facts.err" || { cat "$T/facts.err"; return 0; }
    node --input-type=module -e '
      const { readFileSync } = await import("node:fs");
      const { routeOf } = await import(process.argv[1]);
      try { const r = routeOf(JSON.parse(readFileSync(process.argv[2], "utf8")), { workspace: process.argv[3], model: "claude-sonnet-5-5" });
        console.log(r.pool || JSON.stringify(r) + " " + (r.message || "")); } catch (e) { console.log(e.message); }' \
      "$CEL_ROOT/tools/bots/session.mjs" "$T/facts.json" "$1" 2>&1
  }
  while IFS=$'\t' read -r p a l pth; do
    if [ "${pth##*/}" = "claude-c0ffee11-seat-one@example.com.json" ]; then f="$(. "$CEL_ROOT/lib/quota.sh"; _sub_cache_file "$p" "$a" "${pth##*/}")"; fi
  done < <(. "$CEL_ROOT/lib/quota.sh"; _cpa_accounts)
  [ -n "$f" ] || { echo "no reading path for seat one"; _gw_teardown; return 1; }
  # seat two is switched off in the fixture, so seat one is all that pool work has
  mkdir -p "${f%/*}"; printf 'not json' >"$f"
  assert_eq "$(_guc_route alpha)" work || { _gw_teardown; return 1; }
  assert_eq "$(_guc_route beta)" personal || { _gw_teardown; return 1; }
  f="$(gateway_auth_dir)/claude-c0ffee11-seat-one@example.com.json"
  jq '.disabled = true' "$f" >"$f.new" && mv "$f.new" "$f"
  out="$(_guc_route alpha)"
  assert_contains "$out" "gateway.pools has a fault" || { _gw_teardown; return 1; }
  assert_contains "$out" "pool work has no usable account" || { _gw_teardown; return 1; }
  _gw_teardown
}
