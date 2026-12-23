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
