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

# --- the config file ------------------------------------------------------

# CLIProxyAPI HAS NO FLAG-ONLY MODE: the settings below exist only in the file
# `cel gateway install` writes, so each one is asserted BY KEY - an edit that
# drops a line goes red here rather than on a box that quietly serves the LAN.
test_gateway_config_binds_loopback_only() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local f; f="$(gateway_config_file)"
  assert_eq "$(yq -r '.host' "$f")" "127.0.0.1"
  assert_eq "$(yq -r '.port' "$f")" "$(gateway_port)"
  _gw_teardown
}

# THE DEFAULT IS false, AND false MEANS A WORKER SWITCHES ACCOUNT MID-TASK.
# One account for the length of a conversation is the entire point; without
# this the gateway is a worse single account than no gateway at all.
test_gateway_config_turns_session_affinity_on() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(yq -r '.routing["session-affinity"]' "$(gateway_config_file)")" "true"
  _gw_teardown
}

# THE MANAGEMENT API IS ON FOR LOOPBACK ONLY, so the web panel CLIProxyAPI
# serves at /management.html can read and change the vault. Keys checked
# against CLIProxyAPI's config struct (7.3.14 and 8.0.29):
# `remote-management.{allow-remote, secret-key, disable-control-panel}`.
test_gateway_config_enables_management_for_loopback_only() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local f; f="$(gateway_config_file)"
  assert_eq "$(yq -r '.["remote-management"]["allow-remote"]' "$f")" false
  assert_eq "$(yq -r '.["remote-management"]["disable-control-panel"]' "$f")" false
  local k; k="$(gateway_state_dir)/management-key"
  assert_eq "$(stat -c %a "$k")" 600
  assert_eq "$(yq -r '.["remote-management"]["secret-key"]' "$f")" "$(cat "$k")"
  # minted once: a second install keeps the key the panel was opened with
  local before; before="$(cat "$k")"
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(cat "$k")" "$before"
  _gw_teardown

}
test_gateway_config_derives_claude_user_agent_from_installed_version() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(yq -r '.["claude-header-defaults"]["user-agent"]' "$(gateway_config_file)")" \
    "claude-cli/2.1.299 (external, cli)"
  _gw_teardown
}

# THE OWNER'S MODEL CATALOG (gateway.models_catalog, b228): unset, the config has no
# models: block and the gateway takes upstream's catalog; set to a readable absolute file
# or an http(s) URL it is written as models.catalog, and doctor says the gateway no longer
# takes upstream's models; a relative path, or a file that is not there, is not written
# and doctor names it. CLIProxyAPI 8.0.29 reads models.catalog (checked on the box: a
# scratch copy listed the two ids the file adds).
test_gateway_config_writes_the_owners_model_catalog_only_when_set_and_usable() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local f; f="$(gateway_config_file)"
  assert_eq "$(yq -r '.models' "$f")" "null" || { _gw_teardown; return 1; }
  printf '{"claude":[]}\n' >"$T/catalog.json"
  _gw_pools_config "  models_catalog: $T/catalog.json"
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(yq -r '.models.catalog' "$f")" "$T/catalog.json" || { _gw_teardown; return 1; }
  assert_contains "$(gateway_models_catalog_doctor_line)" "the model catalog is $T/catalog.json (gateway.models_catalog), not upstream's"
  _gw_pools_config "  models_catalog: https://example.invalid/models.json"
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(yq -r '.models.catalog' "$f")" "https://example.invalid/models.json" || { _gw_teardown; return 1; }
  _gw_pools_config "  models_catalog: catalog.json"
  cmd_gateway install --no-start >/dev/null 2>&1
  assert_eq "$(yq -r '.models' "$f")" "null" || { _gw_teardown; return 1; }
  assert_contains "$(gateway_models_catalog_doctor_line)" "is neither an absolute file path nor an http(s) URL - not written"
  _gw_pools_config "  models_catalog: $T/nowhere.json"
  cmd_gateway install --no-start >/dev/null 2>&1
  assert_eq "$(yq -r '.models' "$f")" "null" || { _gw_teardown; return 1; }
  assert_contains "$(gateway_models_catalog_doctor_line)" "$T/nowhere.json is not a readable file - not written"
  _gw_pools_config ""
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(yq -r '.models' "$f")" "null" || { _gw_teardown; return 1; }
  assert_eq "$(gateway_models_catalog_doctor_line)" ""
  _gw_teardown
}

# WHILE THE OWNER'S CATALOG IS SET, the steward says so once a day, naming the models upstream does not
# list yet; and the day upstream lists them all, it says the key can come off (b228, the lead's condition).
test_gateway_models_catalog_tick_says_daily_and_when_upstream_catches_up() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  printf '{"claude":[{"id":"claude-opus-5-5"},{"id":"claude-opus-5-6"}]}\n' >"$T/ours.json"
  printf '{"claude":[{"id":"claude-opus-5-5"}]}\n' >"$T/up.json"
  _gw_pools_config "  models_catalog: $T/ours.json"
  local out
  out="$(CEL_GATEWAY_UPSTREAM_CATALOG_URL="$T/up.json" gateway_models_catalog_tick)"
  assert_contains "$out" "upstream does not list claude-opus-5-6 yet" || { _gw_teardown; return 1; }
  assert_contains "$out" "notice	The model gateway reads the owner's catalog, not upstream's" || { _gw_teardown; return 1; }
  # once a day: the next tick says nothing
  assert_eq "$(CEL_GATEWAY_UPSTREAM_CATALOG_URL="$T/up.json" gateway_models_catalog_tick)" "" || { _gw_teardown; return 1; }
  # upstream catches up: a day later, the key can come off
  printf '{"claude":[{"id":"claude-opus-5-5"},{"id":"claude-opus-5-6"}]}\n' >"$T/up.json"
  out="$(CEL_GATEWAY_CATALOG_SAY_S=0 CEL_GATEWAY_UPSTREAM_CATALOG_URL="$T/up.json" gateway_models_catalog_tick)"
  assert_contains "$out" "now lists every model the owner's catalog ($T/ours.json) adds. Remove gateway.models_catalog" || { _gw_teardown; return 1; }
  # an upstream that cannot be read says so and is not tried again within the hour
  out="$(CEL_GATEWAY_CATALOG_SAY_S=0 CEL_GATEWAY_UPSTREAM_CATALOG_URL="$T/nowhere.json" gateway_models_catalog_tick)"
  assert_contains "$out" "could not read upstream's catalog" || { _gw_teardown; return 1; }
  assert_eq "$(CEL_GATEWAY_CATALOG_SAY_S=0 CEL_GATEWAY_UPSTREAM_CATALOG_URL="$T/up.json" gateway_models_catalog_tick)" "" || { _gw_teardown; return 1; }
  # unset: nothing said, and its state goes
  _gw_pools_config ""
  assert_eq "$(gateway_models_catalog_tick)" ""
  [ ! -e "$(gateway_state_dir)/models-catalog.json" ] || { echo "state kept after the key went"; _gw_teardown; return 1; }
  _gw_teardown
}

# The panel is a loopback page; the tunnel line is how a laptop reaches it,
# because it must never be exposed on the tailnet.
test_gateway_panel_prints_the_url_and_the_tunnel_never_the_key() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local p out; p="$(gateway_port)"
  out="$(cmd_gateway panel)"
  assert_contains "$out" "http://127.0.0.1:$p/management.html"
  assert_contains "$out" "ssh -L $p:127.0.0.1:$p"
  assert_eq "$(cmd_gateway panel --json | jq -r '.url')" "http://127.0.0.1:$p/management.html"
  assert_contains "$(cmd_gateway panel --json | jq -r '.ssh')" "ssh -L $p:127.0.0.1:$p"
  local key; key="$(cat "$(gateway_state_dir)/management-key")"
  case "$out$(cmd_gateway install --no-start 2>&1)" in *"$key"*)
    echo "the management key reached stdout"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}

# The vault is not a repository file and never becomes one: a worktree gets
# committed, pushed and read by a reviewer.
test_gateway_auth_dir_is_private_and_outside_every_repo() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local d; d="$(gateway_auth_dir)"
  assert_eq "$(yq -r '.["auth-dir"]' "$(gateway_config_file)")" "$d"
  assert_eq "$(stat -c %a "$d")" 700
  case "$d" in "$CEL_ROOT"/*) echo "the auth-dir is inside the repo"; _gw_teardown; return 1 ;; esac
  # 0600 on the config, because the api-key list lives in it.
  assert_eq "$(stat -c %a "$(gateway_config_file)")" 600
  _gw_teardown
}

# --- the box service ------------------------------------------------------

# ONE SERVICE, not two. omp needed a broker AND a gateway; CLIProxyAPI is one
# process, and a second declaration would be a second thing to be down.
test_gateway_registers_exactly_one_box_service() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(ls "$T/services.d" | wc -l)" 1
  local f="$T/services.d/cel-auth-gateway.json"
  assert_contains "$(jq -r '.cmd' "$f")" "cli-proxy-api"
  assert_eq "$(jq -r '.restart' "$f")" auto
  _gw_teardown
}

# /healthz IS UNAUTHENTICATED, which is the health probe this gateway never
# had: omp's only readable route was /v1/models behind a bearer, so the check
# had to carry the key that unlocks every subscription just to say "up".
test_gateway_service_health_is_unauthenticated_healthz() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local f="$T/services.d/cel-auth-gateway.json"
  assert_contains "$(jq -r '.health' "$f")" "/healthz"
  assert_eq "$(jq -r '.health_auth // ""' "$f")" ""
  ! grep -q "$GW_FIXTURE_SECRET" "$f" \
    || { echo "the api-key is in the service file"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_install_is_idempotent() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local key1 out
  key1="$(cat "$(gateway_state_dir)/api-key")"
  out="$(cmd_gateway install --no-start)"
  assert_eq "$(ls "$T/services.d" | wc -l)" 1
  # The api-key is minted ONCE: a second install that rolled it would log out
  # every pi worker already launched against this gateway.
  assert_eq "$(cat "$(gateway_state_dir)/api-key")" "$key1"
  assert_contains "$out" "supervised"
  _gw_teardown
}

# --- health ---------------------------------------------------------------

test_gateway_ready_reads_healthz_without_a_bearer() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  gateway_ready || { echo "a gateway answering /healthz was reported down"; _gw_teardown; return 1; }
  assert_contains "$(cat "$T/curl.argv")" "/healthz"
  ! grep -q "Authorization" "$T/curl.argv" \
    || { echo "the health probe presented a bearer"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_not_ready_when_healthz_does_not_answer() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  GW_DOWN=1 assert_fails gateway_ready
  _gw_teardown
}

# --- the account table ----------------------------------------------------

# THE AUTH-DIR IS THE ACCOUNT LIST. The management API is off, so the files
# are the only evidence there is - and reading them costs no quota, which
# `omp auth-gateway check --strict` did once per status.
test_gateway_status_lists_accounts_from_the_auth_dir() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_auth_fixture "$(gateway_auth_dir)"
  local out; out="$(cmd_gateway status)"
  assert_contains "$out" "claude"
  assert_contains "$out" "codex"
  assert_contains "$out" "someone@example.invalid"
  assert_contains "$out" "other@example.invalid"
  # the plan only exists in the codex filename
  assert_contains "$out" "plus"
  _gw_teardown
}

test_gateway_status_json_is_a_subscription_row_per_account() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_auth_fixture "$(gateway_auth_dir)"
  local js; js="$(cmd_gateway status --json)"
  assert_eq "$(printf '%s' "$js" | jq -r '.accounts | length')" 2
  assert_eq "$(printf '%s' "$js" | jq -r '.accounts[0].source')" gateway
  assert_eq "$(printf '%s' "$js" | jq -r '.accounts[0].provider')" claude
  assert_eq "$(printf '%s' "$js" | jq -r '.accounts[1].provider')" codex
  assert_eq "$(printf '%s' "$js" | jq -r '.accounts[1].plan')" plus
  assert_eq "$(printf '%s' "$js" | jq -r '.ready')" true
  _gw_teardown
}

test_gateway_usable_count_is_per_provider() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_auth_fixture "$(gateway_auth_dir)"
  assert_eq "$(gateway_usable_count)" 2
  assert_eq "$(gateway_usable_count codex)" 1
  assert_eq "$(gateway_usable_count anthropic)" 0
  _gw_teardown
}

# PRESENT IS NOT USABLE: a credential file the proxy cannot load is still
# listed (it is there) but never counted toward a launch.
test_gateway_unparseable_credential_is_listed_but_not_usable() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_auth_fixture "$(gateway_auth_dir)"
  printf '{"type":"codex","access_tok' > "$(gateway_auth_dir)/codex-e5f6a7b8-broken@example.invalid-plus.json"
  assert_eq "$(gateway_accounts_json | jq '[.[] | select(.provider == "codex")] | length')" 2
  assert_eq "$(gateway_accounts_json | jq -r '.[] | select(.email == "broken@example.invalid") | .ok')" false
  assert_eq "$(gateway_usable_count codex)" 1
  _gw_teardown
}

# THE RULE THE WHOLE FEATURE RESTS ON. The auth files hold live OAuth tokens
# and the config holds the api-key; a status command reads both and must print
# neither.
test_gateway_never_prints_a_secret() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_auth_fixture "$(gateway_auth_dir)"
  local out
  out="$(cmd_gateway install --no-start; cmd_gateway status; cmd_gateway status --json; gateway_doctor_line)"
  ! printf '%s' "$out" | grep -q "$GW_FIXTURE_SECRET" \
    || { echo "a token or api-key reached stdout"; _gw_teardown; return 1; }
  ! grep -q "$GW_FIXTURE_SECRET" "$CEL_CONFIG_FILE" \
    || { echo "a token was written into cel.yaml"; _gw_teardown; return 1; }
  local key; key="$(cat "$(gateway_state_dir)/api-key")"
  ! printf '%s' "$out" | grep -q "$key" \
    || { echo "the gateway api-key reached stdout"; _gw_teardown; return 1; }
  _gw_teardown
}

# --- login ----------------------------------------------------------------

# A login is an interactive OAuth dance with a browser on the other end. Off a
# TTY - a steward tick, a worker, a script - the answer is the instruction,
# not a process hanging on a terminal nobody is looking at.
test_gateway_login_off_a_tty_prints_the_instruction() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local out; out="$(cmd_gateway login claude < /dev/null)"
  assert_contains "$out" "-claude-login"
  assert_contains "$out" "cel quota --refresh"
  [ ! -f "$T/cpa.argv" ] || { echo "a non-interactive login was actually run"; _gw_teardown; return 1; }
  _gw_teardown
}

# A headless box has no browser to hand the callback to, so codex gets the
# device flow instead.
test_gateway_login_codex_names_the_device_flow_without_a_browser() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local out; out="$(cmd_gateway login codex --no-browser < /dev/null)"
  assert_contains "$out" "-codex-device-login"
  assert_contains "$out" "-no-browser"
  _gw_teardown
}

# --- doctor ---------------------------------------------------------------

test_gateway_doctor_line_says_not_installed_when_it_is_not() {
  _gw_setup
  assert_contains "$(gateway_doctor_line)" "not installed"
  _gw_teardown
}

test_gateway_doctor_line_names_the_verb_for_a_provider_with_nothing_usable() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_auth_fixture "$(gateway_auth_dir)"
  local out; out="$(CEL_GATEWAY_WATCH=anthropic gateway_doctor_line)"
  assert_contains "$out" "cel gateway login anthropic"
  _gw_teardown
}

# --- account ids and pools ------------------------------------------------

# CLIProxyAPI names a claude file after its ORGANISATION (the hash in the
# name), so two seats of one organisation share it. Each account's own id is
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

test_gateway_status_gives_two_seats_of_one_organisation_two_ids() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  local js; js="$(cmd_gateway status --json)"
  assert_eq "$(jq -r '[.accounts[] | select(.provider == "claude") | .id] | unique | length' <<<"$js")" 3
  assert_eq "$(jq -r --arg a "$SEAT1" '.accounts[] | select(.id == $a) | .org' <<<"$js")" c0ffee
  assert_eq "$(jq -r --arg a "$SEAT2" '.accounts[] | select(.id == $a) | .org' <<<"$js")" c0ffee
  local out; out="$(cmd_gateway status)"
  assert_contains "$out" "ACCOUNT"
  assert_contains "$out" "ORG"
  assert_contains "$out" "$SEAT1"
  assert_contains "$out" "$SEAT2"
  _gw_teardown
}

# An organisation id names two seats, so it drops neither: the refusal names
# both account ids, and an account id drops exactly its own file.
test_gateway_logout_by_id_drops_one_seat_only() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local d; d="$(gateway_auth_dir)"
  _gw_seats_fixture "$d"
  local out rc=0
  out="$(cmd_gateway logout claude c0ffee 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an organisation id with two seats was dropped"; _gw_teardown; return 1; }
  assert_contains "$out" "$SEAT1"
  assert_contains "$out" "$SEAT2"
  assert_eq "$(ls "$d" | grep -c '^claude-c0ffee11-')" 2
  cmd_gateway logout claude "$SEAT1" >/dev/null 2>&1 || { echo "logout by account id failed"; _gw_teardown; return 1; }
  [ ! -e "$d/claude-c0ffee11-seat-one@example.com.json" ] || { echo "the named seat is still in the vault"; _gw_teardown; return 1; }
  [ -e "$d/claude-c0ffee11-seat-two@example.com.json" ] || { echo "the other seat of the organisation was dropped too"; _gw_teardown; return 1; }
  [ -e "$d/claude-d00d0001-solo@example.com.json" ] || { echo "an unrelated account was dropped"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_pools_not_set_is_valid_and_says_so() {
  _gw_setup
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0
  assert_contains "$POOLS_OUT" "pools are not set"
  assert_eq "$(cmd_gateway pools --check --json | jq -c '[.set, .ok]')" '[false,true]'
  case "$(cmd_gateway status)" in *POOL*) echo "status shows a POOL column with no pools set"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}

test_gateway_pools_valid_config_passes_and_status_names_each_pool() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work
  default_overflow: personal"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0
  assert_contains "$POOLS_OUT" "work"
  assert_contains "$POOLS_OUT" "$SEAT1"
  local js; js="$(cmd_gateway pools --check --json)"
  assert_eq "$(jq -c '[.set, .ok, (.faults | length), .default_pool, .default_overflow]' <<<"$js")" '[true,true,0,"work","personal"]'
  assert_eq "$(cmd_gateway status --json | jq -r --arg a "$SOLO" '.accounts[] | select(.id == $a) | .pool')" personal
  assert_contains "$(cmd_gateway status)" "POOL"
  assert_contains "$(gateway_doctor_line)" "pools: work, personal"
  # The JSON carries emails by design (the owner's own surface, read by the dashboard); the human check must not print one.
  case "$POOLS_OUT" in *@example.com*) echo "the pool check printed an email"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}

test_gateway_pools_refuse_an_unknown_account_naming_its_field() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, ffffff] }"
  _gw_pools_check
  [ "$POOLS_RC" != 0 ] || { echo "an unknown account passed the check"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "gateway.pools.work.accounts[1]: 'ffffff' is no claude account in the vault"
  assert_contains "$(gateway_doctor_line)" "cel gateway pools --check"
  _gw_teardown
}

test_gateway_pools_refuse_an_account_in_two_pools() {
  _gw_setup
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO, $SEAT1] }"
  _gw_pools_check
  [ "$POOLS_RC" != 0 ] || { echo "an account in two pools passed the check"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "gateway.pools.personal.accounts[1]: $SEAT1 is already in gateway.pools.work.accounts[0]"
  _gw_teardown
}

# Two vault files can carry one id: a re-login under another email keeps the
# account_uuid, and files with no uuid fall back to their organisation hash.
# Logout counts FILES: more than one match is refused and nothing is deleted.
test_gateway_logout_refuses_two_uuidless_files_of_one_organisation() {
  _gw_setup
  local d; d="$(gateway_auth_dir)"; mkdir -p "$d"
  printf '{"type":"claude"}\n' >"$d/claude-aaaaaa11-one@example.com.json"
  printf '{"type":"claude"}\n' >"$d/claude-aaaaaa11-two@example.com.json"
  local out rc=0
  out="$(cmd_gateway logout claude aaaaaa 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "two files sharing an id were dropped"; _gw_teardown; return 1; }
  assert_contains "$out" "2 vault files"
  assert_eq "$(ls "$d" | grep -c '^claude-aaaaaa11-')" 2
  case "$out" in *@example.com*) echo "the refusal printed an email"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}

test_gateway_logout_refuses_two_files_sharing_one_account_uuid() {
  _gw_setup
  local d; d="$(gateway_auth_dir)"; mkdir -p "$d"
  printf '{"type":"claude","account_uuid":"uuid-relogin"}\n' >"$d/claude-bbbbbb11-old@example.com.json"
  printf '{"type":"claude","account_uuid":"uuid-relogin"}\n' >"$d/claude-bbbbbb11-new@example.com.json"
  local id; id="$(_gw_acct_id uuid-relogin)"
  local out rc=0
  out="$(cmd_gateway logout claude "$id" 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "two files sharing one account were dropped"; _gw_teardown; return 1; }
  assert_contains "$out" "$id"
  assert_eq "$(ls "$d" | grep -c '^claude-bbbbbb11-')" 2
  _gw_pools_config "  pools:
    work: { accounts: [$id] }"
  _gw_pools_check
  [ "$POOLS_RC" != 0 ] || { echo "a pool account with two vault files passed the check"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "gateway.pools.work.accounts[0]: two vault files share account id $id"
  _gw_teardown
}

# CLIProxyAPI keeps a `<file>.json.lock` beside a vault file. Only `*.json`
# is an account; logging the account out takes its own lock with it.
test_gateway_vault_lock_file_is_no_account_and_goes_with_its_logout() {
  _gw_setup
  local d; d="$(gateway_auth_dir)"; mkdir -p "$d"
  printf '{"type":"claude","account_uuid":"uuid-locked"}\n' >"$d/claude-cccccc11-locked@example.com.json"
  : >"$d/claude-cccccc11-locked@example.com.json.lock"
  local id; id="$(_gw_acct_id uuid-locked)"
  assert_eq "$(cmd_gateway status --json | jq '.accounts | length')" 1
  _gw_pools_config "  pools:
    work: { accounts: [$id] }
  default_pool: work"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0
  cmd_gateway logout claude "$id" >/dev/null 2>&1 || { echo "logout of a locked account was refused"; _gw_teardown; return 1; }
  [ -z "$(ls -A "$d")" ] || { echo "left behind: $(ls -A "$d" | sed 's/-[^-]*@.*//')"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_pools_refuse_an_organisation_id_with_two_accounts() {
  _gw_setup
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "  pools:
    work: { accounts: [c0ffee] }"
  _gw_pools_check
  [ "$POOLS_RC" != 0 ] || { echo "an organisation id passed as an account"; _gw_teardown; return 1; }
  local ids; ids="$(printf '%s\n' "$SEAT1" "$SEAT2" | sort | paste -sd, | sed 's/,/, /')"
  assert_contains "$POOLS_OUT" "gateway.pools.work.accounts[0]: 'c0ffee' is an organisation with 2 accounts ($ids)"
  _gw_teardown
}

test_gateway_pools_refuse_an_unknown_default_pool() {
  _gw_setup
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1] }
  default_pool: wrok
  default_overflow: nowhere"
  _gw_pools_check
  [ "$POOLS_RC" != 0 ] || { echo "an unknown default pool passed the check"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "gateway.default_pool: 'wrok' is no pool in gateway.pools"
  assert_contains "$POOLS_OUT" "gateway.default_overflow: 'nowhere' is no pool in gateway.pools"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1] }
  default_pool: work
  default_overflow: work"
  _gw_pools_check
  [ "$POOLS_RC" != 0 ] || { echo "an overflow naming its own pool passed the check"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "gateway.default_overflow: 'work' is gateway.default_pool itself"
  _gw_teardown
}

# --- applying pools ---------------------------------------------------------

_gw_two_pools() { # the seats fixture split into work (both seats) and personal
  _gw_pools_config "  pools:
    work: { accounts: [\"$SEAT1\", \"$SEAT2\"] }
    personal: { accounts: [\"$SOLO\"] }
  default_pool: work
  default_overflow: personal"
}

# a2: each claude account is prefixed with its OWN pool, through the running
# gateway's management API (key on stdin, never a proxy), and nothing else -
# the codex account is never touched. Only then is the applied file written.
test_gateway_pools_apply_prefixes_each_account_with_its_pool_only() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  _gw_door_bin_stub
  local out; out="$(HTTPS_PROXY=http://proxy.example.invalid:3128 cmd_gateway pools --apply 2>&1)" \
    || { echo "apply failed: $out"; _gw_teardown; return 1; }
  assert_eq "$(grep -c 'auth-files/fields' "$T/curl.argv")" 3
  assert_contains "$(grep 'auth-files/fields' "$T/curl.argv")" "--noproxy *"
  assert_eq "$(sort -u "$T/curl.proxyenv")" ""
  local bodies; bodies="$(jq -sc 'map({(.name): .prefix}) | add' "$T/curl.body")"
  assert_eq "$bodies" '{"claude-c0ffee11-seat-one@example.com.json":"work","claude-c0ffee11-seat-two@example.com.json":"work","claude-d00d0001-solo@example.com.json":"personal"}'
  ! grep -q codex "$T/curl.body" || { echo "apply touched the codex account"; _gw_teardown; return 1; }
  local mk; mk="$(cat "$(gateway_state_dir)/management-key")"
  ! grep -qF "$mk" "$T/curl.argv" || { echo "the management key reached argv"; _gw_teardown; return 1; }
  local f; f="$(gateway_pools_applied_file)"
  assert_eq "$(stat -c %a "$f")" 600
  assert_eq "$(jq -c '.pools | map_values(sort)' "$f")" "$(jq -nc --arg a "$SEAT1" --arg b "$SEAT2" --arg s "$SOLO" '{personal: [$s], work: ([$a, $b] | sort)}')"
  case "$out$(cat "$f")" in *@example.com*|*"$GW_FIXTURE_SECRET"*) echo "apply printed an email or a token"; _gw_teardown; return 1 ;; esac
  # the write-back above left every account with its pool's prefix, as the gateway does: a re-apply patches none
  : >"$T/curl.argv"
  out="$(cmd_gateway pools --apply 2>&1)" || { echo "second apply failed: $out"; _gw_teardown; return 1; }
  assert_eq "$(grep -c 'auth-files/fields' "$T/curl.argv")" 0
  _gw_teardown
}

# An account in no pool would serve whatever an agent asks for, and a fault
# is a fault: both refuse the whole apply - no PATCH, no applied file.
test_gateway_pools_apply_refuses_an_unpooled_account_or_a_fault() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "  pools:
    work: { accounts: [\"$SEAT1\", \"$SEAT2\"] }
  default_pool: work"
  local out rc=0
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an unpooled account was applied"; _gw_teardown; return 1; }
  assert_contains "$out" "$SOLO in no pool"
  _gw_pools_config "  pools:
    work: { accounts: [\"$SEAT1\", \"$SEAT2\"] }
    personal: { accounts: [\"$SOLO\"] }
  default_pool: wrok"
  rc=0; out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a faulty config was applied"; _gw_teardown; return 1; }
  assert_contains "$out" "gateway.default_pool: 'wrok' is no pool"
  [ ! -e "$T/curl.argv" ] || ! grep -q 'auth-files/fields' "$T/curl.argv" \
    || { echo "a refused apply sent a PATCH"; _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "a refused apply wrote the applied file"; _gw_teardown; return 1; }
  _gw_teardown
}

# A PATCH that fails leaves the gateway as it was: no applied file, so no
# forced prefix and every launch unchanged.
test_gateway_pools_apply_with_a_failed_patch_writes_nothing() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  sed -i 's|printf .{"status":"ok"}. ;;|exit 22 ;;|' "$T/bin/curl"
  local rc=0; cmd_gateway pools --apply >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "a failed PATCH reported success"; _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "a failed apply wrote the applied file"; _gw_teardown; return 1; }
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" false
  _gw_teardown
}

# The dry run says what would change, account by account, and changes
# nothing: no PATCH, no applied file, the config byte for byte as it was.
test_gateway_pools_apply_dry_run_changes_nothing() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  local before; before="$(sha256sum <"$(gateway_config_file)")"
  local out; out="$(cmd_gateway pools --apply --dry-run 2>&1)" || { echo "dry run failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "claude $SEAT1: prefix - -> work"
  assert_contains "$out" "claude $SOLO: prefix - -> personal"
  assert_contains "$out" "force-model-prefix: true"
  assert_contains "$out" "nothing was changed"
  [ ! -e "$T/curl.argv" ] || ! grep -q 'auth-files/fields' "$T/curl.argv" \
    || { echo "the dry run sent a PATCH"; _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "the dry run wrote the applied file"; _gw_teardown; return 1; }
  assert_eq "$(sha256sum <"$(gateway_config_file)")" "$before"
  _gw_teardown
}

# a3 at the gateway: force-model-prefix follows the applied file and nothing
# else - box config pools alone (and a refresh) leave it false, apply turns it
# true, and removing the file and rewriting the config turns it back.
test_gateway_config_forces_prefixes_only_after_pools_are_applied() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  _gw_door_bin_stub
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" false
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "apply failed"; _gw_teardown; return 1; }
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" true
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" true
  rm -f "$(gateway_pools_applied_file)"
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" false
  _gw_teardown
}

# Pools route by prefix, so the route helpers read them from the box config:
# a pool id is the bare id served by that pool, a different pool is a
# different route, and a segment naming no pool is never stripped.
test_gateway_route_helpers_learn_pools_from_the_box_config() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  assert_eq "$(gateway_model_bare_id celgw/work/claude-opus-5-5)" claude-opus-5-5
  assert_eq "$(gateway_model_bare_id ompgw-claude/personal/claude-opus-5-5)" claude-opus-5-5
  assert_eq "$(gateway_model_bare_id celgw/elsewhere/claude-opus-5-5)" elsewhere/claude-opus-5-5
  assert_eq "$(gateway_model_route celgw/work/claude-opus-5-5 | tr '\t' '|')" "gateway:work|claude-opus-5-5"
  assert_eq "$(gateway_model_route ompgw-claude/work/claude-opus-5-5 | tr '\t' '|')" "gateway:work|claude-opus-5-5"
  assert_eq "$(gateway_model_route work/claude-opus-5-5 | tr '\t' '|')" "gateway:work|claude-opus-5-5"
  assert_eq "$(gateway_model_route celgw/personal/claude-opus-5-5 | tr '\t' '|')" "gateway:personal|claude-opus-5-5"
  assert_eq "$(gateway_model_route celgw/omp/claude-opus-5-5 | tr '\t' '|')" "gateway|claude-opus-5-5"
  assert_eq "$(gateway_pi_provider_for_model work/claude-opus-5-5)" ompgw-claude
  _gw_teardown
}

# --- the pi provider ------------------------------------------------------

# models.json is the OWNER's file: a writer that rebuilt the document from the
# gateway's model list would silently delete providers they added by hand.
test_pi_models_merge_keeps_the_owners_providers() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  cat >"$T/pi/models.json" <<'EOF'
{"providers":{"mine":{"name":"my own","baseUrl":"https://example.invalid/v1","models":[{"id":"m1"}]}}}
EOF
  gateway_pi_models_write "$T/pi/models.json"
  assert_eq "$(jq -r '.providers.mine.baseUrl' "$T/pi/models.json")" "https://example.invalid/v1"
  _gw_teardown
}

# PLAIN MODEL IDS AND THE SESSION HEADER. The ids carry no provider prefix
# (`force-model-prefix` stays false), so nothing in the plane has to cope with
# a three-segment model id; and the per-worker `x-session-id` is the ONLY
# thing affinity can pin an account by, because pi sends no session identity
# of its own.
test_pi_models_block_carries_the_session_header_and_plain_model_ids() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  gateway_pi_models_write "$T/pi/models.json"
  local f="$T/pi/models.json"
  assert_eq "$(jq -r '.providers | has("ompgw")' "$f")" false
  # Codex ids ride the Responses provider, never chat completions.
  assert_eq "$(jq -r '.providers["ompgw-codex"].api' "$f")" openai-responses
  assert_eq "$(jq -r '.providers["ompgw-codex"].models[0].id' "$f")" "gpt-5.5"
  assert_eq "$(jq -r '.providers["ompgw-codex"].models[0].contextWindow' "$f")" 272000
  # Claude models get pi's Anthropic surface, which the gateway serves at
  # /v1/messages - the same accounts, the richer protocol.
  assert_eq "$(jq -r '.providers["ompgw-claude"].baseUrl' "$f")" "http://127.0.0.1:$(gateway_port)"
  assert_eq "$(jq -r '.providers["ompgw-claude"].api' "$f")" anthropic-messages
  assert_eq "$(jq -r '.providers["ompgw-claude"].models[0].id' "$f")" "claude-sonnet-4-6"
  assert_eq "$(jq -r '.providers["ompgw-claude"].headers["x-session-id"]' "$f")" '$CEL_SESSION_ID'
  # The api-key is a VARIABLE NAME: pi expands it in the pane, so no secret
  # is ever in this file.
  assert_eq "$(jq -r '.providers["ompgw-codex"].apiKey' "$f")" '$OMP_GATEWAY_TOKEN'
  local key; key="$(cat "$(gateway_state_dir)/api-key")"
  ! grep -q "$key" "$f" || { echo "the api-key was written into models.json"; _gw_teardown; return 1; }
  _gw_teardown
}
test_pi_models_claude_provider_key_matches_profile_model_id() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  gateway_pi_models_write "$T/pi/models.json"
  local f="$T/pi/models.json" model_id provider_id
  model_id="ompgw-claude/$(jq -r '.providers["ompgw-claude"].models[0].id' "$f")"
  provider_id="$(gateway_pi_provider_for_model "claude-sonnet-4-6")/claude-sonnet-4-6"
  assert_eq "$provider_id" "$model_id"
  assert_eq "$(jq -r '.providers["ompgw-claude"].apiKey' "$f")" '$OMP_GATEWAY_TOKEN'
  _gw_teardown
}

test_pi_models_use_canonical_opus_thinking_capabilities_only() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  gateway_pi_models_write "$T/pi/models.json"
  local f="$T/pi/models.json"
  local opus55='.providers["ompgw-claude"].models[] | select(.id == "claude-opus-5-5")'
  local other_opus='.providers["ompgw-claude"].models[] | select(.id == "claude-opus-4-8")'
  local unknown='.providers["ompgw-claude"].models[] | select(.id == "claude-custom-unknown")'
  assert_eq "$(jq -r "$opus55 | .reasoning" "$f")" true
  assert_eq "$(jq -c "$opus55 | .thinkingLevelMap" "$f")" \
    '{"off":null,"minimal":null,"low":"low","medium":"medium","high":"high","xhigh":"xhigh","max":"max"}'
  assert_eq "$(jq -r "$opus55 | .compat.forceAdaptiveThinking" "$f")" true
  assert_eq "$(jq -r "$opus55 | .compat.supportsMidConvoEffort" "$f")" true
  assert_eq "$(jq -r "$opus55 | .compat.supportsMidConvoSystemMessages" "$f")" true
  assert_eq "$(jq -r "$opus55 | .compat.supportsMidConvoToolChanges" "$f")" true
  assert_eq "$(jq -r "$opus55 | .compat.supportsTemperature" "$f")" false
  assert_eq "$(jq -r "$opus55 | .compat.supportsStrictTools" "$f")" true
  # published with no data: not registered, so no defaults stand in for it
  assert_eq "$(jq -r "[$other_opus] | length" "$f")" 0
  assert_eq "$(jq -r "[$unknown] | length" "$f")" 0
  assert_eq "$(jq -r '.providers["ompgw-codex"].models[] | select(.id == "gpt-5.5") | .reasoning' "$f")" true
  _gw_teardown
}

# Exact entries obtain known capabilities; a published id without its own
# entry is not registered - never given Pi defaults or a sibling's caps.
test_pi_models_project_native_5_5_capabilities_from_bare_ids() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  export GW_MODELS='{"data":[{"id":"claude-sonnet-5-5"},{"id":"claude-opus-5-5"},{"id":"claude-custom-unknown"}]}'
  gateway_pi_models_write "$T/pi/models.json"
  local f="$T/pi/models.json" m
  for m in claude-sonnet-5-5 claude-opus-5-5; do
    local q=".providers[\"ompgw-claude\"].models[] | select(.id == \"$m\")"
    assert_eq "$(jq -r "$q | .contextWindow" "$f")" 1000000
    assert_eq "$(jq -r "$q | .maxTokens" "$f")" 128000
    assert_eq "$(jq -r "$q | .reasoning" "$f")" true
    assert_eq "$(jq -c "$q | .input" "$f")" '["text","image"]'
    assert_eq "$(jq -r "$q | .thinkingLevelMap.medium" "$f")" medium
    assert_eq "$(jq -r "$q | .compat.forceAdaptiveThinking" "$f")" true
  done
  assert_eq "$(jq -c '[.providers[].models[] | select(.id == "claude-custom-unknown")] | length' "$f")" 0
  unset GW_MODELS
  _gw_teardown
}

test_pi_models_audit_exact_published_ids_and_explicit_omissions() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  export GW_MODELS='{"data":[{"id":"claude-sonnet-5-5"},{"id":"claude-sonnet-5-5"},{"id":"gpt-5.5"},{"id":"unsupported-chat"},{"id":"omp/claude-sonnet-5-5"},{"id":"gpt-image-1"},{"id":"claude-retired"}]}'
  local out
  out="$(cmd_gateway pi-models --list --json)" || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '[.models[].id] | join(",")' <<<"$out")" 'claude-sonnet-5-5,gpt-5.5'
  assert_eq "$(jq -r '.omitted | length' <<<"$out")" 3
  assert_eq "$(jq -r '[.missing[].id] | join(",")' <<<"$out")" claude-retired
  assert_eq "$(jq -r '.omitted[] | select(.id == "omp/claude-sonnet-5-5") | .reason' <<<"$out")" 'scoped or aliased model ID'
  assert_eq "$(jq -r '.refreshed' <<<"$out")" false
  [ ! -e "$T/pi/models.json" ] && [ ! -e "$T/pi/models.json.lock" ] || { echo 'audit wrote the registry'; _gw_teardown; return 1; }
  # A single published exact entry must not expand into its catalog siblings.
  export GW_MODELS='{"data":[{"id":"claude-sonnet-5-5"}]}'
  out="$(cmd_gateway pi-models --refresh --json)" || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '.providers | keys | join(",")' "$T/pi/models.json")" ompgw-claude
  assert_eq "$(jq -r '[.providers["ompgw-claude"].models[].id] | join(",")' "$T/pi/models.json")" claude-sonnet-5-5
  assert_eq "$(jq -r '.refreshed' <<<"$out")" true
  unset GW_MODELS
  _gw_teardown
}

test_pi_models_refresh_changes_metadata_only_and_launch_cannot_undo_it() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  cel_config_set gateway models_without_capabilities "claude-opus-4-8 claude-custom-unknown"
  cat >"$T/pi/models.json" <<'EOF'
{"settings":{"keep":true},"providers":{
 "ompgw-codex":{"name":"owner codex","baseUrl":"https://owner.invalid/responses","api":"openai-responses","apiKey":"!private-key-command","headers":{"x-session-id":"!private-session-command","x-owner":"$OWNER_HEADER"},"compat":{"keep":1},"extra":{"keep":2},"models":[{"id":"gpt-5.5","contextWindow":128000,"maxTokens":8192,"reasoning":false,"ownerField":7},{"id":"gpt-retired","contextWindow":17}]},
 "ompgw-claude":{"name":"owner claude","baseUrl":"https://owner.invalid/root","api":"anthropic-messages","apiKey":"$OWNER_KEY","headers":{"x-session-id":"$OWNER_SESSION"},"models":[{"id":"claude-sonnet-4-6","contextWindow":128000,"maxTokens":8192},{"id":"claude-retired","ownerField":9}]},
 "ompgw":{"baseUrl":"https://legacy.invalid","models":[{"id":"legacy-unknown"}]},
 "native":{"baseUrl":"https://native.invalid","apiKey":"!native-command","models":[{"id":"native-model","contextWindow":123}]}}}
EOF
  local before out
  before="$(jq -cS 'del(.providers["ompgw-codex"].models,.providers["ompgw-claude"].models)' "$T/pi/models.json")"
  mkdir -p "$T/pi/sessions"; printf 'native-session-sentinel' >"$T/pi/sessions/retained.jsonl"
  gateway_refresh() { echo 'broad refresh called' >&2; return 1; }
  _gateway_api_key() { echo 'mint helper called' >&2; return 1; }
  out="$(cmd_gateway pi-models --refresh --json)" || { _gw_teardown; return 1; }
  assert_eq "$(jq -cS 'del(.providers["ompgw-codex"].models,.providers["ompgw-claude"].models)' "$T/pi/models.json")" "$before"
  assert_eq "$(jq -c '.providers["ompgw-codex"].models[] | select(.id == "gpt-5.5") | [.contextWindow,.maxTokens,.reasoning,.input,.ownerField]' "$T/pi/models.json")" '[272000,128000,true,["text","image"],7]'
  assert_eq "$(jq -r '.providers["ompgw-claude"].models[] | select(.id == "claude-sonnet-4-6") | .contextWindow' "$T/pi/models.json")" 1000000
  assert_eq "$(jq -r '.providers["ompgw-claude"].models[] | select(.id == "claude-retired") | .ownerField' "$T/pi/models.json")" 9
  assert_eq "$(jq -r '.providers["ompgw-codex"].models[] | select(.id == "gpt-retired") | .contextWindow' "$T/pi/models.json")" 17
  assert_eq "$(cat "$T/pi/sessions/retained.jsonl")" native-session-sentinel
  local stamp; stamp="$(stat -c %i%Y "$T/pi/models.json")"
  gateway_pi_models_write "$T/pi/models.json" || { _gw_teardown; return 1; }
  assert_eq "$(stat -c %i%Y "$T/pi/models.json")" "$stamp"
  assert_eq "$(jq -cS 'del(.providers["ompgw-codex"].models,.providers["ompgw-claude"].models)' "$T/pi/models.json")" "$before"
  _gw_teardown
}

test_pi_models_default_launch_preserves_owner_model_metadata() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  printf '%s' '{"providers":{"ompgw-codex":{"api":"openai-responses","models":[{"id":"gpt-5.5","name":"owner","contextWindow":777,"maxTokens":333,"thinkingLevelMap":{"medium":"owner"},"compat":{"owner":true}},{"id":"legacy-unknown"}]}}}' >"$T/pi/models.json"
  gateway_pi_models_write "$T/pi/models.json" || { _gw_teardown; return 1; }
  # Launch may fill missing metadata, but owner-provided fields always win.
  assert_eq "$(jq -c '.providers["ompgw-codex"].models[] | select(.id == "gpt-5.5") | [.name,.contextWindow,.maxTokens,.thinkingLevelMap,.compat]' "$T/pi/models.json")" '["owner",777,333,{"medium":"owner"},{"owner":true}]'
  assert_eq "$(jq -r '.providers["ompgw-codex"].models[] | select(.id == "legacy-unknown") | .id' "$T/pi/models.json")" legacy-unknown
  _gw_teardown
}

test_pi_models_missing_or_nonprivate_auth_fails_without_mint_or_files() {
  _gw_setup
  _gateway_api_key() { printf mint-called >>"$T/mint-called"; return 1; }
  local out
  out="$(cmd_gateway pi-models --refresh --json 2>&1)" && { echo 'missing auth succeeded'; _gw_teardown; return 1; }
  assert_contains "$out" 'existing private gateway api-key required'
  [ ! -e "$T/state" ] && [ ! -e "$T/pi/models.json" ] && [ ! -e "$T/pi/models.json.lock" ] && [ ! -e "$T/mint-called" ] && [ ! -e "$T/curl.argv" ] || { echo 'missing auth mutated state or contacted gateway'; _gw_teardown; return 1; }
  mkdir -p "$T/state"; printf 'fixture-existing-key' >"$T/state/api-key"; chmod 644 "$T/state/api-key"
  out="$(cmd_gateway pi-models --refresh --json 2>&1)" && { echo 'public key accepted'; _gw_teardown; return 1; }
  [ ! -e "$T/pi/models.json" ] && [ ! -e "$T/curl.argv" ] && [ ! -e "$T/mint-called" ] || { _gw_teardown; return 1; }
  _gw_teardown
}

test_pi_models_get_uses_existing_key_on_stdin_never_argv_or_output() {
  _gw_setup
  mkdir -p "$T/state"; printf 'fixture-existing-key' >"$T/state/api-key"; chmod 600 "$T/state/api-key"
  printf 'gateway:\n  port: 49221\n' >"$CEL_CONFIG_FILE"
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >"$T/curl.argv"
cat >"$T/curl.headers"
printf '%s' '{"data":[{"id":"gpt-5.5"}]}'
EOF
  _gateway_api_key() { printf mint-called >>"$T/mint-called"; return 1; }
  local out; out="$(cmd_gateway pi-models --json)" || { _gw_teardown; return 1; }
  assert_eq "$(cat "$T/curl.headers")" 'Authorization: Bearer fixture-existing-key'
  assert_contains "$(cat "$T/curl.argv")" 'http://127.0.0.1:49221/v1/models -H @-'
  case "$out$(cat "$T/curl.argv")" in *fixture-existing-key*) echo 'key leaked'; _gw_teardown; return 1 ;; esac
  assert_eq "$(cat "$T/state/api-key")" fixture-existing-key
  [ ! -e "$T/mint-called" ] && [ ! -e "$T/pi/models.json" ] || { _gw_teardown; return 1; }
  _gw_teardown
}

# THE GATEWAY'S KEY NEVER GOES TO A PROXY (AH-261118). curl honours
# http_proxy even for 127.0.0.1, and a proxy handed the api-key could spend
# every subscription behind the gateway. Every read that carries it - the
# catalog reads, the read-only OpenCode one, rotate-key's probe, a service
# health check with a bearer for a loopback URL - goes through curl_direct:
# --disable first, --noproxy '*', and no proxy variable in curl's environment.
test_every_gateway_key_read_bypasses_a_proxy() {
  _gw_setup
  # shellcheck source=lib/gateway-rotate.sh
  . "$CEL_ROOT/lib/gateway-rotate.sh"
  mkdir -p "$T/state"; chmod 700 "$T/state"
  printf 'fixture-existing-key-0123456789\n' >"$T/state/api-key"; chmod 600 "$T/state/api-key"
  printf 'gateway:\n  port: 49221\n' >"$CEL_CONFIG_FILE"
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/curl.argv"
printf '[%s]\n' "\${http_proxy:-}\${HTTP_PROXY:-}\${https_proxy:-}\${HTTPS_PROXY:-}\${all_proxy:-}\${ALL_PROXY:-}" >>"$T/curl.proxyenv"
cat >/dev/null
printf '%s' '{"data":[{"id":"gpt-5.5"}]}'
EOF
  chmod +x "$T/bin/curl"
  local p=http://proxy.example.invalid:3128
  export http_proxy=$p HTTP_PROXY=$p https_proxy=$p HTTPS_PROXY=$p all_proxy=$p ALL_PROXY=$p
  _gateway_models_json_raw >/dev/null || { echo "raw read failed"; _gw_teardown; return 1; }
  gateway_models_json_existing >/dev/null || { echo "existing-key read failed"; _gw_teardown; return 1; }
  _gateway_models_json_readonly >/dev/null || { echo "read-only read failed"; _gw_teardown; return 1; }
  _gwr_http_code fixture-existing-key-0123456789 >/dev/null
  svc_health_ok 49221 /healthz 'bearer fixture-existing-key-0123456789' || true
  unset http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY
  assert_eq "$(wc -l <"$T/curl.argv")" 5
  # every one: --disable first (curl honours it nowhere else), then --noproxy
  assert_eq "$(grep -vc '^--disable --noproxy \* ' "$T/curl.argv")" 0
  assert_eq "$(sort -u "$T/curl.proxyenv")" '[]'
  ! grep -q 'fixture-existing-key' "$T/curl.argv" || { echo "the key reached argv"; _gw_teardown; return 1; }
  _gw_teardown
}

test_pi_models_catalog_failure_registers_nothing_and_fails_the_refresh_naming_the_cause() {
  _gw_setup
  mkdir -p "$T/state"; printf 'fixture-existing-key' >"$T/state/api-key"; chmod 600 "$T/state/api-key"
  gateway_pi_catalog_json() { printf '{"error":"Unsupported authoritative OMP cache schema 99 for anthropic (this Celestial reads 13, 14, 15)"}\n' >&2; return 1; }
  local out rc=0; out="$(cmd_gateway pi-models --refresh --json 2>"$T/err")" || rc=$?
  assert_eq "$rc" 3
  assert_eq "$(jq -r '.models | length' <<<"$out")" 0
  assert_eq "$(jq -r '.missing | length' <<<"$out")" 5
  assert_eq "$(jq -r '[.missing[].reason] | unique | join(",")' <<<"$out")" 'Unsupported authoritative OMP cache schema 99 for anthropic (this Celestial reads 13, 14, 15)'
  assert_eq "$(jq -r '.enrichment.available' <<<"$out")" false
  assert_eq "$(jq -r '[.providers[]?.models[]?] | length' "$T/pi/models.json")" 0
  assert_eq "$(cat "$T/state/api-key")" fixture-existing-key
  # Loud, and naming the cause: a bare entry silently costs a live session its
  # context window, output limit and thinking, so none is written.
  assert_contains "$(cat "$T/err")" 'WARNING: Pi capability data unavailable (Unsupported authoritative OMP cache schema 99 for anthropic (this Celestial reads 13, 14, 15))'
  assert_contains "$(cat "$T/err")" 'no capability data for 5 published model(s)'
  # The launch-time write warns the same way, registers nothing and succeeds.
  gateway_pi_models_write "$T/pi/models.json" 2>"$T/err" || { echo 'launch write failed'; _gw_teardown; return 1; }
  assert_contains "$(cat "$T/err")" 'WARNING: Pi capability data unavailable (Unsupported authoritative OMP cache schema 99'
  _gw_teardown
}

test_pi_models_catalog_success_reports_enrichment_available() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local out; out="$(cmd_gateway pi-models --json 2>"$T/err")" || { _gw_teardown; return 1; }
  assert_eq "$(jq -c '.enrichment' <<<"$out")" '{"available":true}'
  ! grep -q WARNING "$T/err" || { echo 'warned with enrichment available'; _gw_teardown; return 1; }
  _gw_teardown
}

# A bare {id} entry written while enrichment was down must not stick: an
# explicit refresh (cel gateway pi-models --refresh, or GATEWAY_PI_WRITE=refresh
# from cel gateway refresh / cel update) replaces it with the enriched entry.
test_pi_models_refresh_enriches_an_existing_bare_entry() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  cel_config_set gateway models_without_capabilities "claude-opus-4-8 claude-custom-unknown"
  local bare='{"providers":{"ompgw-claude":{"api":"anthropic-messages","models":[{"id":"claude-opus-5-5"},{"id":"claude-sonnet-4-6"}]},"ompgw-codex":{"api":"openai-responses","models":[{"id":"gpt-5.5"}]}}}'
  local q='.providers["ompgw-claude"].models[] | select(.id == "claude-opus-5-5") | [.contextWindow,.maxTokens,.reasoning,.thinkingLevelMap.medium,.compat.forceAdaptiveThinking]'
  printf '%s' "$bare" >"$T/pi/models.json"
  cmd_gateway pi-models --refresh >/dev/null 2>&1 || { _gw_teardown; return 1; }
  assert_eq "$(jq -c "$q" "$T/pi/models.json")" '[1000000,128000,true,"medium",true]'
  assert_eq "$(jq -r '.providers["ompgw-codex"].models[] | select(.id == "gpt-5.5") | .contextWindow' "$T/pi/models.json")" 272000
  printf '%s' "$bare" >"$T/pi/models.json"
  GATEWAY_PI_WRITE=refresh gateway_pi_models_write "$T/pi/models.json" 2>/dev/null || { _gw_teardown; return 1; }
  assert_eq "$(jq -c "$q" "$T/pi/models.json")" '[1000000,128000,true,"medium",true]'
  _gw_teardown
}

test_gateway_doctor_reports_unavailable_pi_enrichment_and_bare_published_entries() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  # Published and bare: flagged. Enriched, or bare but no longer published: not.
  printf '%s' '{"providers":{"ompgw-claude":{"models":[{"id":"claude-opus-5-5"},{"id":"claude-retired"},{"id":"claude-sonnet-4-6","contextWindow":1000000}]},"ompgw-codex":{"models":[{"id":"gpt-5.5"}]},"mine":{"models":[{"id":"claude-custom-unknown"}]}}}' >"$T/pi/models.json"
  local out bare; out="$(gateway_doctor_line 2>/dev/null)"
  assert_contains "$out" 'pi models.json: 2 published Claude/Codex chat model(s) without contextWindow (Pi defaults apply): claude-opus-5-5 gpt-5.5 - cel gateway pi-models --refresh'
  bare="$(grep 'pi models.json' <<<"$out")"
  case "$bare" in *claude-retired*|*claude-custom-unknown*) echo "unexpected bare line: $bare"; _gw_teardown; return 1 ;; esac
  case "$out" in *'data unavailable'*) echo "unexpected doctor line: $out"; _gw_teardown; return 1 ;; esac
  printf '%s' '{"providers":{"ompgw-claude":{"models":[{"id":"claude-opus-5-5","contextWindow":1000000}]}}}' >"$T/pi/models.json"
  out="$(gateway_doctor_line 2>/dev/null)"
  case "$out" in *'pi models.json'*|*'data unavailable'*) echo "unexpected doctor line: $out"; _gw_teardown; return 1 ;; esac
  gateway_pi_catalog_json() { printf '{"error":"Unsupported authoritative OMP cache schema 99 for anthropic (this Celestial reads 13, 14, 15)"}\n' >&2; return 1; }
  out="$(gateway_doctor_line 2>/dev/null)"
  assert_contains "$out" 'Pi capability data unavailable (Unsupported authoritative OMP cache schema 99 for anthropic (this Celestial reads 13, 14, 15))'
  _gw_teardown
}

# The audit itself can fail (no readable published catalog, no private key):
# that is one doctor warning naming the cause and the next step, not silence.
# A box without the gateway installed stays quiet about Pi.
test_gateway_doctor_reports_a_failed_pi_model_audit_once() {
  _gw_setup
  local out
  out="$(gateway_doctor_line 2>/dev/null)"
  case "$out" in *Pi*|*pi\ models*) echo "Pi line without an installed gateway: $out"; _gw_teardown; return 1 ;; esac
  cmd_gateway install --no-start >/dev/null
  out="$(GW_MODELS_DOWN=1 gateway_doctor_line 2>/dev/null)"
  assert_eq "$(grep -c 'Pi model audit failed' <<<"$out")" 1
  assert_contains "$out" "gateway: Pi model audit failed (cel gateway pi-models: could not read the published model catalog from $(gateway_url)/v1/models) - cel gateway status, then cel gateway pi-models --list"
  rm -f "$(gateway_state_dir)/api-key"
  out="$(gateway_doctor_line 2>/dev/null)"
  assert_eq "$(grep -c 'Pi model audit failed' <<<"$out")" 1
  assert_contains "$out" 'gateway: Pi model audit failed (cel gateway pi-models: existing private gateway api-key required; authentication was not changed) - cel gateway status, then cel gateway pi-models --list'
  _gw_teardown
}

test_pi_models_provider_helper_recognises_claude_slash_model() {
  assert_eq "$(gateway_pi_provider_for_model "claude/claude-sonnet-4-6")" ompgw-claude
}

# --- capability data from the one source ----------------------------------
#
# THE REAL SHAPES, cut down from a box (tests/fixtures/gateway-capabilities): the
# gateway's /v1/models (ids only - it states no capabilities), OMP's newest
# authoritative cache rows (Codex keyed `openai-codex:models-v2:<ver>`, with
# `audio` input and a `persistent` effort) and Pi's own native catalog rows.
# The Pi helper and omp's writer read them for real; the cache is a real
# sqlite file, and the Pi seam holds what the real helper printed for it.
# Cut down to a few ids per kind (an adaptive and a budget Claude, astra, an id
# the cache has but the gateway no longer publishes, an image model); fields no
# reader uses are dropped and each name is its id.
GW_CAPS="$CEL_ROOT/tests/fixtures/gateway-capabilities"
# The published ids no source on that box describes, as the owner lists them.
GW_CAPS_LISTED='claude-3-5-haiku-20241022, codex-auto-review, gpt-5.6-sol, gpt-6-chat-thinking'
_gw_caps_setup() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  export CEL_OMP_AGENT_DIR="$T/omp"; mkdir -p "$T/omp"
  python3 -c 'import json, sqlite3, sys
rows = json.load(open(sys.argv[2]))
with sqlite3.connect(sys.argv[1]) as db:
 db.execute("CREATE TABLE model_cache (provider_id TEXT, version INTEGER, updated_at INTEGER, authoritative INTEGER, models TEXT)")
 db.executemany("INSERT INTO model_cache VALUES (?, ?, ?, ?, ?)", [(r["provider"], r["version"], r["updated"], r["authoritative"], json.dumps(r["models"])) for r in rows])' \
    "$T/omp/models.db" "$GW_CAPS/model-cache-rows.json" || return 1
  local pkg="$T/pi-pkg/node_modules/@earendil-works/pi-coding-agent" ai
  ai="$pkg/node_modules/@earendil-works/pi-ai"
  mkdir -p "$pkg/dist/bundle" "$ai/dist/providers/data"
  printf '{"name":"@earendil-works/pi-coding-agent","type":"module"}' >"$pkg/package.json"
  printf '{"name":"@earendil-works/pi-ai","type":"module","exports":{".":{"import":"./dist/index.js"}}}' >"$ai/package.json"
  : >"$pkg/dist/bundle/cli.js"; : >"$ai/dist/index.js"
  cp "$GW_CAPS"/pi-native/*.json "$ai/dist/providers/data/"
  node "$CEL_ROOT/tools/pi/codex-catalog.mjs" "$pkg/dist/bundle/cli.js" "$T/omp/models.db" >"$CEL_PI_CODEX_CATALOG_FILE" 2>"$T/helper.err" \
    || { echo "the Pi helper refused the real cache: $(cat "$T/helper.err")"; return 1; }
  export GW_MODELS; GW_MODELS="$(jq -c . "$GW_CAPS/v1-models.json")"
}
_gw_caps_teardown() { unset GW_MODELS CEL_OMP_AGENT_DIR; _gw_teardown; }

# The published ids a runtime must carry with data: Codex chat ids and Claude
# ids (omp: its omp/<claude id> spellings), not image models, not listed.
_gw_caps_wanted() { # <pi|omp>
  jq -c --arg rt "$1" --argjson l "$(gateway_models_without_caps_json)" --arg re "$GATEWAY_CODEX_ID_RE" --arg img "$GATEWAY_IMAGE_ID_RE" '
    [.data[].id | select(if $rt == "omp" and startswith("omp/") then (sub("^omp/"; "") | startswith("claude-") and (IN($l[]) | not))
      else (contains("/") | not) and (if $rt == "pi" then startswith("claude-") else false end or (test($re) and (test($img) | not))) and (IN($l[]) | not) end)]
    | unique' "$GW_CAPS/v1-models.json"
}

# a1: after a refresh every published Codex chat id and Claude id carries its
# context window, max output, reasoning and thinking levels - gpt-6.3-astra
# included, with what the cache says for it, and every Codex one thinks.
test_refresh_gives_every_published_claude_and_codex_id_its_cached_capabilities() {
  _gw_caps_setup || { _gw_caps_teardown; return 1; }
  cel_config_set gateway models_without_capabilities "$GW_CAPS_LISTED"
  GATEWAY_PI_WRITE=refresh gateway_pi_models_write "$T/pi/models.json" || { echo "pi refresh failed: $GATEWAY_PI_MISSING"; _gw_caps_teardown; return 1; }
  GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$T/omp/models.yml" || { echo "omp refresh failed: $GATEWAY_OMP_MISSING"; _gw_caps_teardown; return 1; }
  local want pi omp
  want="$(_gw_caps_wanted pi)"
  assert_contains "$want" '"gpt-6.3-astra"' || { _gw_caps_teardown; return 1; }
  pi="$(jq -c '[.providers["ompgw-codex", "ompgw-claude"].models[]
    | select(.contextWindow > 0 and .maxTokens > 0 and .reasoning == true
             and ([.thinkingLevelMap[]? | select(. != null)] | length) > 0) | .id] | unique' "$T/pi/models.json")"
  assert_eq "$(jq -nc --argjson w "$want" --argjson h "$pi" '$w - $h')" '[]' || { _gw_caps_teardown; return 1; }
  assert_eq "$(jq -c '[.providers[].models[] | select(has("contextWindow") | not) | .id]' "$T/pi/models.json")" '[]' || { _gw_caps_teardown; return 1; }
  assert_eq "$(jq -c '.providers["ompgw-codex"].models[] | select(.id == "gpt-6.3-astra") | [.contextWindow, .maxTokens, .reasoning, .input, .thinkingLevelMap]' "$T/pi/models.json")" \
    '[272000,128000,true,["text","image"],{"off":null,"minimal":"low","low":"low","medium":"medium","high":"high","xhigh":"xhigh","max":"max"}]' || { _gw_caps_teardown; return 1; }
  want="$(_gw_caps_wanted omp)"
  omp="$(yq -c '[.providers["celgw-codex", "celgw"].models[]
    | select(.contextWindow > 0 and .maxTokens > 0 and .reasoning == true and (.thinking.efforts | length) > 0) | .id] | unique' "$T/omp/models.yml")"
  assert_eq "$(jq -nc --argjson w "$want" --argjson h "$omp" '$w - $h')" '[]' || { _gw_caps_teardown; return 1; }
  assert_eq "$(yq -c '[.providers[].models[] | select(has("contextWindow") | not) | .id]' "$T/omp/models.yml")" '[]' || { _gw_caps_teardown; return 1; }
  # omp writes only the efforts it reads (b223): Codex's `persistent` is dropped, or omp 19.4.11 refuses the file.
  assert_eq "$(yq -c '.providers["celgw-codex"].models[] | select(.id == "gpt-6.3-astra") | [.contextWindow, .maxTokens, .reasoning, .thinking.mode, .thinking.efforts]' "$T/omp/models.yml")" \
    '[272000,128000,true,"effort",["low","medium","high","xhigh","max"]]'
  _gw_caps_teardown
}

# a2: a published id no source describes fails the refresh LOUDLY - non-zero,
# naming it and what to do - and nothing is written over: no entry with
# defaults, and an entry already there (a hand fix) is kept byte for byte.
# Doctor says the same one line. Listed by the owner, it passes and doctor
# reports it once as his choice; a listed id no longer published is named.
test_refresh_fails_naming_an_id_with_no_data_and_keeps_every_entry() {
  _gw_caps_setup || { _gw_caps_teardown; return 1; }
  cel_config_set gateway models_without_capabilities "$GW_CAPS_LISTED"
  GATEWAY_PI_WRITE=refresh gateway_pi_models_write "$T/pi/models.json" || { _gw_caps_teardown; return 1; }
  GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$T/omp/models.yml" || { _gw_caps_teardown; return 1; }
  # a hand fix for the made-up id, the way an entry got patched by hand
  jq '.providers["ompgw-codex"].models += [{"id":"gpt-9-made-up","contextWindow":400000,"maxTokens":64000,"reasoning":true}]' \
    "$T/pi/models.json" >"$T/pi.tmp" && mv "$T/pi.tmp" "$T/pi/models.json"
  cp "$T/pi/models.json" "$T/pi.before"; cp "$T/omp/models.yml" "$T/omp.before"
  GW_MODELS="$(jq -c '.data += [{"id":"gpt-9-made-up","object":"model","created":1,"owned_by":"openai"}]' <<<"$GW_MODELS")"
  local out rc=0 advice='Start omp once so its catalog refreshes, then cel gateway refresh; if you never use it, add it to gateway.models_without_capabilities'
  out="$(cmd_gateway pi-models --refresh 2>&1 >/dev/null)" || rc=$?
  assert_eq "$rc" 3 || { _gw_caps_teardown; return 1; }
  assert_contains "$out" 'no capability data for 1 published model(s): gpt-9-made-up - not registered, existing entries kept.' || { _gw_caps_teardown; return 1; }
  assert_contains "$out" "$advice" || { _gw_caps_teardown; return 1; }
  cmp -s "$T/pi/models.json" "$T/pi.before" || { echo "pi models.json changed"; _gw_caps_teardown; return 1; }
  rc=0; GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$T/omp/models.yml" || rc=$?
  assert_eq "$rc" 3 || { _gw_caps_teardown; return 1; }
  assert_eq "$(jq -c '[.[].id]' <<<"$GATEWAY_OMP_MISSING")" '["gpt-9-made-up"]' || { _gw_caps_teardown; return 1; }
  cmp -s "$T/omp/models.yml" "$T/omp.before" || { echo "omp models.yml changed"; _gw_caps_teardown; return 1; }
  # the refresh cel update runs: non-zero, the id named once for both runtimes
  rc=0; out="$(gateway_refresh 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _gw_caps_teardown; return 1; }
  assert_eq "$(grep -c 'no capability data for 1 published model(s): gpt-9-made-up' <<<"$out")" 1 || { _gw_caps_teardown; return 1; }
  cmp -s "$T/pi/models.json" "$T/pi.before" && cmp -s "$T/omp/models.yml" "$T/omp.before" \
    || { echo "the refresh wrote over an entry"; _gw_caps_teardown; return 1; }
  out="$(gateway_doctor_line 2>/dev/null)"
  assert_eq "$(grep -c 'no capability data' <<<"$out")" 1 || { _gw_caps_teardown; return 1; }
  assert_contains "$out" "gpt-9-made-up - not registered, existing entries kept. $advice" || { _gw_caps_teardown; return 1; }
  # listed by the owner: the refresh passes, doctor says it once as his choice
  cel_config_set gateway models_without_capabilities "$GW_CAPS_LISTED, gpt-9-made-up, gpt-0-retired"
  rc=0; out="$(gateway_refresh 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _gw_caps_teardown; return 1; }
  out="$(gateway_doctor_line 2>/dev/null)"
  case "$out" in *'no capability data'*) echo "a listed id was reported missing: $out"; _gw_caps_teardown; return 1 ;; esac
  assert_eq "$(grep -c "unregistered by the owner's choice (gateway.models_without_capabilities):.*gpt-9-made-up" <<<"$out")" 1 || { _gw_caps_teardown; return 1; }
  assert_contains "$out" 'gateway.models_without_capabilities lists gpt-0-retired, which the gateway no longer publishes' || { _gw_caps_teardown; return 1; }
  _gw_caps_teardown
}

# The owner hears of a newly published id with no data once, from the tick
# that first sees it - not on every tick, and not for a new id that has data.
test_catalog_tick_notices_a_newly_published_id_without_data_once() {
  _gw_caps_setup || { _gw_caps_teardown; return 1; }
  cel_config_set gateway models_without_capabilities "$GW_CAPS_LISTED"
  local out
  gateway_catalog_tick >/dev/null
  GW_MODELS="$(jq -c '.data += [{"id":"gpt-9-made-up"}]' <<<"$GW_MODELS")"
  out="$(gateway_catalog_tick)"
  assert_eq "$(grep -c "^notice"$'\t'"A newly published model has no capability data"$'\t'".*gpt-9-made-up" <<<"$out")" 1 || { _gw_caps_teardown; return 1; }
  out="$(gateway_catalog_tick)"
  case "$out" in *notice*) echo "noticed again: $out"; _gw_caps_teardown; return 1 ;; esac
  # a new id the cache describes says nothing: drop astra, then publish it again
  GW_MODELS="$(jq -c '.data |= map(select(.id != "gpt-6.3-astra"))' <<<"$GW_MODELS")"
  jq -c '{ids: [.ids[] | select(. != "gpt-6.3-astra")]}' "$(_gateway_catalog_file)" >"$T/cat.tmp" && mv "$T/cat.tmp" "$(_gateway_catalog_file)"
  GW_MODELS="$(jq -c '.data += [{"id":"gpt-6.3-astra"}]' <<<"$GW_MODELS")"
  out="$(gateway_catalog_tick)"
  case "$out" in *notice*) echo "noticed an id with data: $out"; _gw_caps_teardown; return 1 ;; esac
  _gw_caps_teardown
}

# A pool's id (<pool>/<claude id>, once pools are applied) is its base id served
# by that pool: it carries the base id's data in both files, and it is never
# reported as an id of its own with no data.
test_refresh_gives_a_pooled_id_its_base_ids_capabilities() {
  _gw_caps_setup || { _gw_caps_teardown; return 1; }
  _gw_seats_fixture "$(gateway_auth_dir)"; _gw_two_pools
  cel_config_set gateway models_without_capabilities "$GW_CAPS_LISTED"
  GW_MODELS="$(jq -c '.data += [{"id":"work/claude-opus-5-5"},{"id":"personal/claude-haiku-4-5-20251001"}]' <<<"$GW_MODELS")"
  GATEWAY_PI_WRITE=refresh gateway_pi_models_write "$T/pi/models.json" || { echo "pi refresh failed: $GATEWAY_PI_MISSING"; _gw_caps_teardown; return 1; }
  GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$T/omp/models.yml" || { echo "omp refresh failed: $GATEWAY_OMP_MISSING"; _gw_caps_teardown; return 1; }
  local q='[.contextWindow, .maxTokens, .reasoning, .thinking.efforts]' pool want
  for pool in work/claude-opus-5-5 personal/claude-haiku-4-5-20251001; do
    want="$(jq -c --arg b "${pool#*/}" ".[] | select(.provider == \"anthropic\") | .models[] | select(.id == \$b) | $q" "$GW_CAPS/model-cache-rows.json")"
    assert_contains "$want" '[' || { _gw_caps_teardown; return 1; }
    assert_eq "$(yq -c ".providers.celgw.models[] | select(.id == \"$pool\") | $q" "$T/omp/models.yml")" "$want" || { _gw_caps_teardown; return 1; }
  done
  q='[.contextWindow, .maxTokens, .reasoning, .thinkingLevelMap]'
  assert_eq "$(jq -c ".providers[\"ompgw-claude\"].models[] | select(.id == \"work/claude-opus-5-5\") | $q" "$T/pi/models.json")" \
    "$(jq -c ".providers[\"ompgw-claude\"].models[] | select(.id == \"claude-opus-5-5\") | $q" "$T/pi/models.json")" || { _gw_caps_teardown; return 1; }
  assert_eq "$GATEWAY_PI_MISSING$GATEWAY_OMP_MISSING" '[][]' || { _gw_caps_teardown; return 1; }
  _gw_caps_teardown
}

# An id that LOSES its data (the cache no longer describes it, or cannot be
# read) keeps the entry an earlier refresh wrote, byte for byte, and is named.
# A launch on it still starts: its entry is still there.
test_an_id_that_loses_its_data_keeps_its_entry_and_is_named() {
  _gw_caps_setup || { _gw_caps_teardown; return 1; }
  cel_config_set gateway models_without_capabilities "$GW_CAPS_LISTED"
  GATEWAY_PI_WRITE=refresh gateway_pi_models_write "$T/pi/models.json" || { _gw_caps_teardown; return 1; }
  GATEWAY_PI_WRITE=refresh gateway_omp_models_write "$T/omp/models.yml" || { _gw_caps_teardown; return 1; }
  cp "$T/pi/models.json" "$T/pi.before"; cp "$T/omp/models.yml" "$T/omp.before"
  # the cache loses everything it said
  rm -f "$T/omp/models.db"; printf '[]' >"$CEL_PI_CODEX_CATALOG_FILE"
  local out rc=0
  out="$(gateway_omp_models_write "$T/omp/models.yml" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "a launch's omp write failed: $out"; _gw_caps_teardown; return 1; }
  assert_contains "$out" 'gpt-6.3-astra' || { _gw_caps_teardown; return 1; }
  gateway_omp_registered celgw-codex/gpt-6.3-astra "$T/omp/models.yml" || { echo "astra's entry is gone"; _gw_caps_teardown; return 1; }
  gateway_pi_models_write "$T/pi/models.json" || { echo "a launch's pi write failed"; _gw_caps_teardown; return 1; }
  cmp -s "$T/pi/models.json" "$T/pi.before" && cmp -s "$T/omp/models.yml" "$T/omp.before" \
    || { echo "a launch wrote over an entry"; _gw_caps_teardown; return 1; }
  rc=0; out="$(gateway_refresh 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _gw_caps_teardown; return 1; }
  assert_eq "$(grep -c 'no capability data for .*claude-opus-5-5.*gpt-6.3-astra.* - not registered, existing entries kept' <<<"$out")" 1 || { echo "$out"; _gw_caps_teardown; return 1; }
  cmp -s "$T/pi/models.json" "$T/pi.before" && cmp -s "$T/omp/models.yml" "$T/omp.before" \
    || { echo "the refresh wrote over an entry"; _gw_caps_teardown; return 1; }
  _gw_caps_teardown
}

# --- the omp provider -----------------------------------------------------

# A vault with a PERSONAL claude account the omp orchestrator must never use,
# two pool accounts, and a personal codex account. The email is matched in the
# filename AND in the JSON, case-insensitively, so a file whose name lost the
# address still cannot slip into the omp pool.
_gw_omp_vault() { # <dir>
  local d="$1"
  mkdir -p "$d"; chmod 700 "$d"
  printf '{"type":"claude","email":"Me@Personal.invalid","access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/claude-11111111-me@personal.invalid.json"
  printf '{"type":"claude","email":"pool-a@example.invalid","access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/claude-22222222-pool-a@example.invalid.json"
  printf '{"type":"claude","account":{"email_address":"me@personal.invalid"},"access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/claude-33333333-renamed.json"
  printf '{"type":"claude","email":"pool-b@example.invalid","prefix":"omp","access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/claude-44444444-pool-b@example.invalid.json"
  printf '{"type":"codex","email":"me@personal.invalid","access_token":"%s"}' "$GW_FIXTURE_SECRET" \
    >"$d/codex-55555555-me@personal.invalid-plus.json"
  chmod 600 "$d"/*.json
}

# The catalog omp itself resolved for its built-in anthropic provider: the
# thinking MODE lives only here (`omp models --json` flattens it to levels),
# and a guessed mode is how pi earned its thinking.type.disabled 400s.
_gw_omp_catalog() { # <file>
  cat >"$1" <<'EOF'
[{"id":"claude-sonnet-4-6","name":"Claude Sonnet 4.6","reasoning":true,"input":["text","image"],
  "contextWindow":1000000,"maxTokens":128000,
  "thinking":{"mode":"anthropic-adaptive","efforts":["low","medium","high"],"prefixBinding":true},
  "compat":{"officialEndpoint":true},"baseUrl":"https://api.anthropic.com/v1"}]
EOF
}

# THE EXCLUSION FAILS CLOSED. With no excluded identity configured the pool
# would be every claude account in the vault, personal included - the exact
# widening the orchestrator was moved off its direct creds to avoid.
test_gateway_omp_scope_refuses_without_an_exclusion() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_omp_vault "$(gateway_auth_dir)"
  assert_fails gateway_omp_scope_plan
  _gw_teardown
}

# The owner can include the personal account deliberately: only the literal
# `gateway.omp_include_all: true` lifts the empty-exclusion refusal. Absent or
# malformed values (yes, 1, True-ish typos) stay closed.
test_gateway_omp_scope_opt_in_must_be_explicit_true() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_omp_vault "$(gateway_auth_dir)"
  local v
  for v in yes 1 on '""' maybe; do
    cel_config_set gateway omp_include_all "$v"
    assert_fails gateway_omp_scope_plan
    assert_fails gateway_omp_scope_check
  done
  _gw_teardown
}

test_gateway_omp_scope_opt_in_includes_every_claude_account() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_omp_vault "$(gateway_auth_dir)"
  cel_config_set gateway omp_include_all true
  local plan; plan="$(gateway_omp_scope_plan)"
  assert_eq "$(jq -r '[.[] | select(.excluded)] | length' <<<"$plan")" 0
  assert_eq "$(jq -r '[.[] | select(.action == "add")] | map(.file) | join(",")' <<<"$plan")" \
    "claude-11111111-me@personal.invalid.json,claude-22222222-pool-a@example.invalid.json,claude-33333333-renamed.json"
  ! jq -e '.[] | select(.file | startswith("codex"))' <<<"$plan" >/dev/null \
    || { echo "codex reached the omp plan"; _gw_teardown; return 1; }
  gateway_omp_scope_check >/dev/null || { echo "opt-in check failed"; _gw_teardown; return 1; }
  gateway_omp_scope_apply >/dev/null || { echo "opt-in apply failed"; _gw_teardown; return 1; }
  assert_eq "$(grep -c 'auth-files/fields' "$T/curl.argv")" 3
  _gw_teardown
}

# Exclusions still win over the opt-in: it only permits an EMPTY list.
test_gateway_omp_scope_opt_in_keeps_configured_exclusions() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_omp_vault "$(gateway_auth_dir)"
  cel_config_set gateway omp_include_all true
  cel_config_set gateway omp_exclude "pool-a@example.invalid"
  local plan; plan="$(gateway_omp_scope_plan)"
  assert_eq "$(jq -r '[.[] | select(.excluded)] | map(.file) | join(",")' <<<"$plan")" \
    "claude-22222222-pool-a@example.invalid.json"
  local f; f="$(gateway_auth_dir)/claude-22222222-pool-a@example.invalid.json"
  jq '.prefix = "omp"' "$f" >"$f.t" && mv "$f.t" "$f"
  assert_fails gateway_omp_scope_check
  _gw_teardown
}

# The plan names pool accounts only: personal-by-filename and
# personal-by-JSON-only are both out, and codex is not in the omp pool at all.
test_gateway_omp_scope_plan_excludes_the_personal_account_by_name_and_by_content() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_omp_vault "$(gateway_auth_dir)"
  cel_config_set gateway omp_exclude "me@personal.invalid"
  local plan; plan="$(gateway_omp_scope_plan)"
  assert_eq "$(jq -r '[.[] | select(.action == "add")] | map(.file) | join(",")' <<<"$plan")" \
    "claude-22222222-pool-a@example.invalid.json"
  assert_eq "$(jq -r '[.[] | select(.action == "keep")] | map(.file) | join(",")' <<<"$plan")" \
    "claude-44444444-pool-b@example.invalid.json"
  assert_eq "$(jq -r '[.[] | select(.excluded)] | length' <<<"$plan")" 2
  ! jq -e '.[] | select(.file | startswith("codex"))' <<<"$plan" >/dev/null \
    || { echo "codex reached the omp plan"; _gw_teardown; return 1; }
  ! grep -q "$GW_FIXTURE_SECRET" <<<"$plan" || { echo "a token reached the plan"; _gw_teardown; return 1; }
  _gw_teardown
}

# An excluded account that already carries the prefix is in the omp pool NOW,
# so the check fails and apply takes it out.
test_gateway_omp_scope_check_fails_when_an_excluded_account_is_prefixed() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_omp_vault "$(gateway_auth_dir)"
  cel_config_set gateway omp_exclude "me@personal.invalid"
  gateway_omp_scope_check >/dev/null || { echo "clean vault failed the check"; _gw_teardown; return 1; }
  assert_eq "$(gateway_omp_scoped_count)" 1
  local f; f="$(gateway_auth_dir)/claude-33333333-renamed.json"
  jq '.prefix = "omp"' "$f" >"$f.t" && mv "$f.t" "$f"
  assert_fails gateway_omp_scope_check
  assert_eq "$(jq -r '[.[] | select(.action == "remove")] | map(.file) | join(",")' <<<"$(gateway_omp_scope_plan)")" \
    "claude-33333333-renamed.json"
  _gw_teardown
}

# APPLY GOES THROUGH THE RUNNING GATEWAY, never a second writer on the vault:
# CLIProxyAPI rewrites these files itself on every token refresh, and its
# management PATCH serialises with that. The management key rides stdin.
test_gateway_omp_scope_apply_patches_only_pool_accounts_through_management() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_omp_vault "$(gateway_auth_dir)"
  cel_config_set gateway omp_exclude "me@personal.invalid"
  # the management key never goes to a proxy: the variables are dropped and
  # curl is told --noproxy '*'
  http_proxy=http://proxy.example.invalid:3128 HTTPS_PROXY=http://proxy.example.invalid:3128 \
    ALL_PROXY=http://proxy.example.invalid:3128 gateway_omp_scope_apply >/dev/null \
    || { echo "apply failed"; _gw_teardown; return 1; }
  assert_contains "$(grep 'auth-files/fields' "$T/curl.argv")" "--noproxy *"
  assert_eq "$(sort -u "$T/curl.proxyenv")" ""
  local argv; argv="$(cat "$T/curl.argv")"
  assert_contains "$argv" "/v0/management/auth-files/fields"
  assert_eq "$(grep -c 'auth-files/fields' "$T/curl.argv")" 1
  assert_contains "$(cat "$T/curl.body")" '"name":"claude-22222222-pool-a@example.invalid.json"'
  assert_contains "$(cat "$T/curl.body")" '"prefix":"omp"'
  ! grep -q 'personal' "$T/curl.body" || { echo "apply touched the personal account"; _gw_teardown; return 1; }
  local mk; mk="$(cat "$(gateway_state_dir)/management-key")"
  ! grep -qF "$mk" "$T/curl.argv" || { echo "the management key reached argv"; _gw_teardown; return 1; }
  _gw_teardown
}

# omp's models.yml: the gateway's PREFIXED claude ids only, metadata copied
# from omp's own catalog (allowed keys only), key and session as ENV NAMES.
test_gateway_omp_models_yml_carries_prefixed_ids_and_no_secret() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  export GW_MODELS='{"data":[{"id":"claude-sonnet-4-6"},{"id":"omp/claude-sonnet-4-6"},{"id":"omp/claude-unknown-9"},{"id":"gpt-5.5"}]}'
  _gw_omp_catalog "$T/cat.json"
  mkdir -p "$T/omp"
  printf 'providers:\n  mine:\n    baseUrl: https://example.invalid\n    apiKey: MINE\n' >"$T/omp/models.yml"
  gateway_omp_models_write "$T/omp/models.yml" "$T/cat.json" || { echo "write failed"; _gw_teardown; return 1; }
  local f="$T/omp/models.yml" p='.providers.celgw'
  assert_eq "$(yq -r '.providers.mine.baseUrl' "$f")" "https://example.invalid"
  assert_eq "$(yq -r "$p.baseUrl" "$f")" "http://127.0.0.1:$(gateway_port)"
  assert_eq "$(yq -r "$p.api" "$f")" anthropic-messages
  assert_eq "$(yq -r "$p.apiKey" "$f")" OMP_GATEWAY_TOKEN
  assert_eq "$(yq -r "$p.headers[\"x-session-id\"]" "$f")" CEL_SESSION_ID
  # No model substitution: the unknown id has no omp metadata and is dropped,
  # the plain id and the codex id are other clients' and never listed.
  assert_eq "$(yq -r "[$p.models[].id] | join(\",\")" "$f")" "omp/claude-sonnet-4-6"
  assert_eq "$(yq -r "$p.models[0].thinking.mode" "$f")" anthropic-adaptive
  assert_eq "$(yq -r "$p.models[0].thinking | has(\"prefixBinding\")" "$f")" false
  assert_eq "$(yq -r "$p.models[0] | has(\"compat\")" "$f")" false
  assert_eq "$(yq -r "$p.models[0].contextWindow" "$f")" 1000000
  local key; key="$(cat "$(gateway_state_dir)/api-key")"
  ! grep -qF "$key" "$f" || { echo "the api-key was written into models.yml"; _gw_teardown; return 1; }
  unset GW_MODELS
  _gw_teardown
}

# The pi contract is unchanged: omp-scoped ids are omp's, and must not leak
# into pi's openai-completions block as `omp/claude-*` models.
test_pi_models_skip_the_omp_scoped_ids() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  export GW_MODELS='{"data":[{"id":"gpt-5.5"},{"id":"claude-sonnet-4-6"},{"id":"omp/claude-sonnet-4-6"}]}'
  gateway_pi_models_write "$T/pi/models.json"
  assert_eq "$(jq -r '[.providers[].models[].id] | sort | join(",")' "$T/pi/models.json")" "claude-sonnet-4-6,gpt-5.5"
  unset GW_MODELS
  _gw_teardown
}

# Once pools are applied the gateway lists <pool>/<id> and no bare claude id.
# Each pool's ids are omp's to name (celgw/<pool>/<id>), metadata from omp's
# catalog under the BARE id; an id with no metadata is still dropped, and a
# segment that is no configured pool is not omp's.
test_omp_models_yml_lists_each_pools_ids() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  export GW_MODELS='{"data":[{"id":"work/claude-sonnet-4-6"},{"id":"personal/claude-sonnet-4-6"},{"id":"work/claude-unknown-9"},{"id":"elsewhere/claude-sonnet-4-6"},{"id":"gpt-5.5"}]}'
  _gw_omp_catalog "$T/cat.json"
  mkdir -p "$T/omp"
  gateway_omp_models_write "$T/omp/models.yml" "$T/cat.json" || { echo "write failed"; unset GW_MODELS; _gw_teardown; return 1; }
  local f="$T/omp/models.yml" p='.providers.celgw'
  assert_eq "$(yq -r "[$p.models[].id] | join(\",\")" "$f")" "work/claude-sonnet-4-6,personal/claude-sonnet-4-6"
  assert_eq "$(yq -r "[$p.models[].contextWindow] | unique | join(\",\")" "$f")" 1000000
  assert_eq "$(yq -r "[$p.models[].thinking.mode] | unique | join(\",\")" "$f")" anthropic-adaptive
  unset GW_MODELS
  _gw_teardown
}

# pi registers each pool's id under ompgw-claude with the BARE id's metadata:
# a bare entry would fall back to Pi's 128K default and overflow a session.
test_pi_models_register_pool_ids_with_the_bare_ids_metadata() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  export GW_MODELS='{"data":[{"id":"gpt-5.5"},{"id":"work/claude-opus-5-5"},{"id":"personal/claude-opus-5-5"},{"id":"elsewhere/claude-opus-5-5"}]}'
  gateway_pi_models_write "$T/pi/models.json" || { echo "write failed"; unset GW_MODELS; _gw_teardown; return 1; }
  local f="$T/pi/models.json"
  assert_eq "$(jq -r '[.providers["ompgw-claude"].models[].id] | join(",")' "$f")" "work/claude-opus-5-5,personal/claude-opus-5-5"
  assert_eq "$(jq -r '[.providers["ompgw-claude"].models[].contextWindow] | unique | join(",")' "$f")" 1000000
  assert_eq "$(jq -r '[.providers["ompgw-claude"].models[].reasoning] | unique | join(",")' "$f")" true
  gateway_pi_registered ompgw-claude/work/claude-opus-5-5 "$f" || { echo "the pool id is not registered"; unset GW_MODELS; _gw_teardown; return 1; }
  # a segment that is no pool stays omitted, said as such
  assert_contains "$(gateway_pi_models_audit_json | jq -c .omitted)" '"id":"elsewhere/claude-opus-5-5"'
  unset GW_MODELS
  _gw_teardown
}

# --- omp is gone ----------------------------------------------------------

# One CLIProxyAPI service is the gateway. omp stays on the box as an AGENT
# RUNTIME, but nothing under `cel gateway` may call it - two credential vaults
# is the failure this design avoids.
test_no_gateway_verb_invokes_omp() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_auth_fixture "$(gateway_auth_dir)"
  cmd_gateway status >/dev/null
  cmd_gateway status --json >/dev/null
  cmd_gateway login claude </dev/null >/dev/null
  gateway_doctor_line >/dev/null
  gateway_pi_models_write "$T/pi/models.json" >/dev/null
  [ ! -f "$T/omp.argv" ] \
    || { echo "a gateway verb still called omp: $(cat "$T/omp.argv")"; _gw_teardown; return 1; }
  # omp at a command position (a line start, after ; & | ( or a keyword), not
  # the word in a message that tells the owner to start it
  ! grep -nE '(^|[;&|(`]|\$\(|\b(then|do|else|exec|command))[[:space:]]*"?omp"?([[:space:]]|$)' "$CEL_ROOT/lib/gateway.sh" | grep -vE '^[0-9]+:[[:space:]]*#' | grep -q . \
    || { echo "lib/gateway.sh still runs omp"; _gw_teardown; return 1; }
  _gw_teardown
}

# --- the pinned release ---------------------------------------------------

# THE PIN HAS A FLOOR. Below 8.0.22, CLIProxyAPI benches a Claude credential
# until the MONTHLY BILLING RESET when one 429 carries an overage claim
# (upstream #6465), and 8.0.17/8.0.25 fix two more cooldown faults of the same
# family (#6415, #6545). A pin rolled back below 8.0.22 goes red here.
test_gateway_pinned_release_is_at_least_8_0_22() {
  local v; v="$(yq -r '.base_tools["cli-proxy-api"].version' "$CEL_ROOT/agents.yaml")"
  assert_eq "$(printf '%s\n8.0.22\n' "$v" | sort -V | head -1)" "8.0.22"
}

# Both assets are the same release as the version, and every digest is a
# sha256 - a bumped version over a stale URL would install the old binary.
test_gateway_pinned_assets_match_the_version() {
  local e; e="$(yq -c '.base_tools["cli-proxy-api"]' "$CEL_ROOT/agents.yaml")"
  local v; v="$(jq -r '.version' <<<"$e")"
  local arch
  for arch in x64 arm64; do
    assert_contains "$(jq -r ".assets.$arch.url" <<<"$e")" "/download/v$v/CLIProxyAPI_${v}_linux_"
    assert_eq "$(jq -r ".assets.$arch.member" <<<"$e")" cli-proxy-api
    [[ "$(jq -r ".assets.$arch.sha256" <<<"$e")" =~ ^[0-9a-f]{64}$ ]] \
      || { echo "$arch sha256 is not a digest"; return 1; }
  done
}

# --- pools: workspaces, the JSON a dashboard reads, and pools set ----------
#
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

# A workspace whose settings are the wrong shape cannot be checked: the unbilled check returns jq's own
# status for it, as it did before the reader moved to a descriptor, and 0 only when the settings cannot be
# produced at all (no file). A zero for a check that failed would read as clean.
test_gateway_unbilled_check_returns_jq_status_for_wrong_shape_and_zero_for_no_settings() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local d; d="$(_gw_ws alpha hustle)"
  sed -i 's/^    gate: bun test$/    gate: bun test\n    role_profiles: oops/' "$d/workspace.yaml"
  local rc=0
  _gateway_claude_profile_unbilled alpha "$d" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 5 || { _gw_teardown; return 1; }
  rc=0
  _gateway_claude_profile_unbilled alpha "$T/no-such-workspace" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { _gw_teardown; return 1; }
  _gw_teardown
}

# A map to an unknown pool is a fault naming its field; a workspace this box
# does not have is a warning only - the owner may map before creating it.
test_gateway_pools_workspace_map_faults_an_unknown_pool_and_warns_on_an_unknown_workspace() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  local bind="worker_profiles:
  gw: { runtime: claude, model: claude-opus-5-5, via: gateway }
role_profiles:
  orchestrator: gw"
  _gw_ws alpha hustle "$bind" >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  workspace_pools:
    alpha: nope
    ghost: work"
  _gw_pools_check
  [ "$POOLS_RC" != 0 ] || { echo "a map to an unknown pool passed the check"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "gateway.workspace_pools.alpha: 'nope' is no pool in gateway.pools"
  assert_contains "$POOLS_OUT" "gateway.workspace_pools.ghost: no workspace named ghost on this box"
  local js; js="$(cmd_gateway pools --check --json)"
  assert_eq "$(jq -c '[.faults[].field]' <<<"$js")" '["gateway.workspace_pools.alpha"]'
  assert_eq "$(jq -c '[.warnings[].field]' <<<"$js")" '["gateway.workspace_pools.ghost"]'
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  workspace_pools:
    alpha: work
    ghost: personal"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0
  assert_contains "$POOLS_OUT" "gateway.workspace_pools.ghost: no workspace named ghost on this box"
  _gw_teardown
}

# The JSON a dashboard reads: accounts with their pool, the pools and their
# members, every workspace on the box with its mapped pool, the pool it gets
# and where that comes from, and whether pools are applied. Read-only, so an
# agent may read it, and it exits 0 even with faults.
test_gateway_pools_json_gives_accounts_workspaces_and_applied_for_a_dashboard() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  # the fixture's claude orchestrator binds no profile, so each would warn (its bare repo):
  # bind a gateway profile, so these assertions are about the pools and not the warning
  local bind="worker_profiles:
  gw: { runtime: claude, model: claude-opus-5-5, via: gateway }
role_profiles:
  orchestrator: gw"
  _gw_ws alpha hustle "$bind" >/dev/null
  _gw_ws beta personal "$bind" >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  workspace_pools:
    alpha: work"
  local js rc=0
  js="$(cmd_gateway pools --json)" || rc=$?
  assert_eq "$rc" 0
  # the one warning is beta, off the map and falling to the box default pool (named by the check, not a fault)
  assert_eq "$(jq -c '[.set, .ok, .applied, (.faults | length), (.warnings | length), .default_pool, .default_overflow]' <<<"$js")" '[true,true,false,0,1,"personal",null]'
  assert_eq "$(jq -c '[.pools[] | [.name, ([.accounts[].id] | sort)]]' <<<"$js")" "$(jq -nc --arg a "$SEAT1" --arg b "$SEAT2" --arg s "$SOLO" '[["work", ([$a, $b] | sort)], ["personal", [$s]]]')"
  assert_eq "$(jq -c --arg a "$SEAT2" '[.accounts[] | select(.id == $a) | [.provider, .pool, .usable]]' <<<"$js")" '[["claude","work",false]]'
  assert_eq "$(jq -c --arg s "$SOLO" '[.accounts[] | select(.id == $s) | [.pool, .usable]]' <<<"$js")" '[["personal",true]]'
  assert_eq "$(jq -c '[.accounts[] | select(.provider == "codex") | .pool]' <<<"$js")" '[null]'
  assert_eq "$(jq -c '[.workspaces | sort_by(.name)[] | [.name, .kind, .mapped, .pool, .from]]' <<<"$js")" '[["alpha","hustle","work","work","map"],["beta","personal",null,"personal","box default"]]'
  case "$js" in *"$GW_FIXTURE_SECRET"*) echo "the json carried a token"; _gw_teardown; return 1 ;; esac
  CEL_ROLE=worker cmd_gateway pools --json >/dev/null || { echo "an agent could not read the pools"; _gw_teardown; return 1; }
  # no default pool: a workspace nothing maps has no pool, and says where that comes from
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work"
  js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.workspaces | sort_by(.name)[] | [.mapped, .pool, .from]]' <<<"$js")" '[["work","work","map"],[null,null,"none"]]'
  # every workspace and core must have a pool before apply: give beta one and core its own
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work
    beta: personal
core:
  pool: work"
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "apply failed"; _gw_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --json | jq -r .applied)" true
  # not set: every claude account is still listed, with no pool
  _gw_pools_config ""
  js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.set, .pools, (.accounts | length), ([.workspaces[].from] | unique)]' <<<"$js")" '[false,[],4,["none"]]'
  _gw_teardown
}

# --- pools: a workspace or core that would get no pool refuses the apply -----
#
# With gateway.pools set, each workspace on the box gets a pool (its map, else
# gateway.default_pool), and so does core (core.pool, else the default). One that
# would get none is a fault: apply, its dry run and --apply --json refuse and
# change nothing, and --check and --json name each with the two ways out. A save
# may leave one until the pools are applied, so the owner can map it; once they
# are applied a save re-applies, and refuses the same.
_gw_no_pool_fixture() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_ws beta personal >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work"
}

test_gateway_pools_apply_refuses_while_a_workspace_or_core_would_get_no_pool() {
  _gw_no_pool_fixture
  local before; before="$(sha256sum <"$CEL_CONFIG_FILE")"
  local out rc=0 js
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an apply with a workspace on no pool was applied"; _gw_teardown; return 1; }
  assert_contains "$out" "beta would get no pool"
  assert_contains "$out" "core would get no pool"
  rc=0; out="$(cmd_gateway pools --apply --dry-run 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a dry run with a workspace on no pool passed"; _gw_teardown; return 1; }
  assert_contains "$out" "beta would get no pool"
  rc=0; js="$(cmd_gateway pools --apply --json)" || rc=$?
  [ "$rc" != 0 ] || { echo "--apply --json with a workspace on no pool passed"; _gw_teardown; return 1; }
  assert_eq "$(jq -c '[.ok, .applied, .changed]' <<<"$js")" '[false,false,[]]'
  assert_contains "$(jq -r .refused <<<"$js")" "beta would get no pool"
  assert_contains "$(jq -r .refused <<<"$js")" "core would get no pool"
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "a refused apply wrote the applied file"; _gw_teardown; return 1; }
  if [ -e "$T/curl.argv" ] && grep -q 'auth-files/fields' "$T/curl.argv"; then
    echo "a refused apply sent a PATCH"; _gw_teardown; return 1
  fi
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before"
  _gw_teardown
}

# A core pool set in agents.yaml defaults.core is core's pool, as a launch reads it
# (run.sh _run_core_default): the check must not call core pool-less. None is shipped.
test_gateway_pools_check_honours_a_core_pool_set_in_agents_yaml_defaults() {
  _gw_no_pool_fixture
  yq -y '.defaults.core.pool = "work"' "$CEL_ROOT/agents.yaml" >"$T/agents.yaml" || { _gw_teardown; return 1; }
  export CEL_MANIFEST="$T/agents.yaml" CEL_MANIFEST_CACHE="$T/manifest-cache"
  _gw_pools_check
  assert_contains "$POOLS_OUT" "beta would get no pool"
  case "$POOLS_OUT" in *"core would get no pool"*) echo "core has defaults.core.pool and was called pool-less: $POOLS_OUT"; unset CEL_MANIFEST CEL_MANIFEST_CACHE; _gw_teardown; return 1 ;; esac
  assert_eq "$(jq -c '[.faults[].field]' <<<"$(cmd_gateway pools --json)")" '["gateway.workspace_pools.beta"]'
  unset CEL_MANIFEST CEL_MANIFEST_CACHE
  _gw_teardown
}

# The check and the JSON name each one, with the two ways out, and the JSON
# carries it as a fault (ok false) and in unpooled.
test_gateway_pools_check_and_json_name_each_workspace_and_core_that_would_get_no_pool() {
  _gw_no_pool_fixture
  _gw_pools_check
  assert_eq "$POOLS_RC" 1
  assert_contains "$POOLS_OUT" "gateway.workspace_pools.beta: beta would get no pool - map it to a pool in gateway.workspace_pools, or set gateway.default_pool"
  assert_contains "$POOLS_OUT" "core.pool: core would get no pool - set core.pool, or set gateway.default_pool"
  local js; js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, .applied]' <<<"$js")" '[false,false]'
  assert_eq "$(jq -c '[.faults[].field] | sort' <<<"$js")" '["core.pool","gateway.workspace_pools.beta"]'
  assert_eq "$(jq -c '[.unpooled[].field] | sort' <<<"$js")" '["core.pool","gateway.workspace_pools.beta"]'
  assert_eq "$(jq -c '[.workspaces | sort_by(.name)[] | [.name, .pool, .from]]' <<<"$js")" '[["alpha","work","map"],["beta",null,"none"]]'
  _gw_teardown
}

# Once every workspace and core has a pool, the apply goes ahead; a box default
# alone gives every one of them a pool, so nothing is a fault.
test_gateway_pools_apply_goes_ahead_once_every_workspace_and_core_has_a_pool() {
  _gw_no_pool_fixture
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work
    beta: personal
core:
  pool: work"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "apply refused with every workspace and core on a pool"; _gw_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --json | jq -r .applied)" true
  _gw_teardown
}

test_gateway_pools_a_box_default_gives_every_workspace_and_core_a_pool() {
  _gw_no_pool_fixture
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal"
  local js; js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, (.faults | length), (.unpooled | length)]' <<<"$js")" '[true,0,0]'
  _gw_teardown
}

# A save may leave a workspace or core on no pool while the pools are not
# applied (the owner maps it next, and Apply stays refused). Once applied, a save
# re-applies, so a draft that would leave one on no pool is refused, and the
# config stays as it was.
test_gateway_pools_save_may_leave_a_workspace_unpooled_until_apply_but_refuses_once_applied() {
  _gw_no_pool_fixture
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\"],\"personal\":[\"$SOLO\"]},\"workspace_pools\":{\"alpha\":\"work\",\"beta\":\"personal\"}}" >"$T/map.json"
  local out rc=0
  out="$(cmd_gateway pools set --file "$T/map.json" 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "a save that maps beta was refused before apply: $out"; _gw_teardown; return 1; }
  assert_eq "$(yq -r '.gateway.workspace_pools.beta' "$CEL_CONFIG_FILE")" personal
  assert_contains "$out" "core would get no pool"
  printf 'core:\n  pool: work\n' >>"$CEL_CONFIG_FILE"
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "apply refused once beta and core had pools"; _gw_teardown; return 1; }
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\"],\"personal\":[\"$SOLO\"]},\"workspace_pools\":{\"alpha\":\"work\"}}" >"$T/unmap.json"
  local before; before="$(sha256sum <"$CEL_CONFIG_FILE")"
  local js; rc=0; js="$(cmd_gateway pools set --file "$T/unmap.json" --json)" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(jq -c '[.ok, .saved]' <<<"$js")" '[false,false]'
  assert_contains "$(jq -r .refused <<<"$js")" "beta would get no pool"
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before"
  _gw_teardown
}

# pools set writes only the gateway pool keys: the other keys and sections of
# the box config keep their values and their comments, the file stays 0600,
# and a key the input leaves out is removed.
test_gateway_pools_set_writes_only_the_pool_keys_and_keeps_the_rest_of_the_config() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  default_overflow: work
  workspace_pools:
    alpha: work
classifier:
  provider: example-provider   # a comment the writer keeps"
  local port; port="$(yq -r '.gateway.port' "$CEL_CONFIG_FILE")"
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\"],\"personal\":[\"$SOLO\"]},\"default_pool\":\"work\"}" >"$T/pools.json"
  cmd_gateway pools set --file "$T/pools.json" >/dev/null || { echo "a valid set was refused"; _gw_teardown; return 1; }
  assert_eq "$(yq -r '.classifier.provider' "$CEL_CONFIG_FILE")" example-provider
  assert_contains "$(cat "$CEL_CONFIG_FILE")" "  provider: example-provider   # a comment the writer keeps"
  assert_eq "$(yq -r '.gateway.port' "$CEL_CONFIG_FILE")" "$port"
  assert_eq "$(yq -r '.gateway.default_pool' "$CEL_CONFIG_FILE")" work
  assert_eq "$(yq -r '.gateway.default_overflow' "$CEL_CONFIG_FILE")" null
  assert_eq "$(yq -r '.gateway.workspace_pools' "$CEL_CONFIG_FILE")" null
  assert_eq "$(yq -c '.gateway.pools' "$CEL_CONFIG_FILE" | jq -cS .)" "$(jq -nc --arg a "$SEAT1" --arg b "$SEAT2" --arg s "$SOLO" '{work: {accounts: [$a, $b]}, personal: {accounts: [$s]}}' | jq -cS .)"
  assert_eq "$(stat -c %a "$CEL_CONFIG_FILE")" 600
  _gw_teardown
}

# Invalid input is refused with the same words --check gives, and nothing is
# written: the config is byte for byte what it was.
test_gateway_pools_set_refuses_invalid_settings_in_the_checks_words_and_writes_nothing() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO] }"
  local before; before="$(sha256sum <"$CEL_CONFIG_FILE")"
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"ffffff\"]},\"default_pool\":\"nowhere\"}" >"$T/bad.json"
  local js rc=0
  js="$(cmd_gateway pools set --file "$T/bad.json" --json)" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(jq -c '[.ok, .saved]' <<<"$js")" '[false,false]'
  assert_contains "$(jq -r '.refused' <<<"$js")" "nothing saved"
  assert_contains "$(jq -r '[.faults[].line] | join(" | ")' <<<"$js")" "gateway.pools.work.accounts[1]: 'ffffff' is no claude account in the vault"
  assert_contains "$(jq -r '[.faults[].line] | join(" | ")' <<<"$js")" "gateway.default_pool: 'nowhere' is no pool in gateway.pools"
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before"
  rc=0
  local out; out="$(cmd_gateway pools set --file "$T/bad.json" 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "gateway.pools.work.accounts[1]: 'ffffff' is no claude account in the vault"
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before"
  _gw_teardown
}

# An agent may not save or apply the pools - the owner does that from his own
# shell - but may check a draft and read the JSON.
test_gateway_pools_set_is_refused_to_an_agent_but_its_check_and_dry_run_are_open() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO] }
  default_pool: work"
  local before; before="$(sha256sum <"$CEL_CONFIG_FILE")"
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\"],\"personal\":[\"$SOLO\"]},\"default_pool\":\"personal\"}" >"$T/in.json"
  local js rc=0
  js="$(CEL_ROLE=worker cmd_gateway pools set --file "$T/in.json" --json)" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(jq -c '[.ok, .saved]' <<<"$js")" '[false,false]'
  assert_contains "$(jq -r '.refused' <<<"$js")" "owner"
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before"
  rc=0; CEL_ROLE=worker cmd_gateway pools set --file "$T/in.json" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  rc=0; js="$(CEL_ROLE=worker cmd_gateway pools set --check --file "$T/in.json" --json)" || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(jq -c '[.ok, .saved]' <<<"$js")" '[true,false]'
  rc=0; CEL_ROLE=worker cmd_gateway pools set --dry-run --file "$T/in.json" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before"
  rc=0; CEL_ROLE=worker cmd_gateway pools --apply >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "an agent applied the pools"; _gw_teardown; return 1; }
  _gw_teardown
}

# Once applied, a save re-applies: the account whose pool changed is patched
# (and only it), the applied file follows the new membership, and the JSON
# lists what changed.
test_gateway_pools_set_reapplies_when_applied_and_lists_what_changed() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  _gw_two_pools
  _gw_door_bin_stub
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "first apply failed"; _gw_teardown; return 1; }
  local patches; patches="$(grep -c 'auth-files/fields' "$T/curl.argv")"
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\",\"$SOLO\"],\"personal\":[]},\"default_pool\":\"work\"}" >"$T/move.json"
  local js rc=0
  js="$(cmd_gateway pools set --file "$T/move.json" --json)" || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(jq -c '[.ok, .saved, .applied]' <<<"$js")" '[true,true,true]'
  assert_eq "$(jq -c '.changed' <<<"$js")" "$(jq -nc --arg s "$SOLO" '["claude \($s): prefix personal -> work"]')"
  assert_eq "$(( $(grep -c 'auth-files/fields' "$T/curl.argv") - patches ))" 1
  assert_eq "$(tail -1 "$T/curl.body" | jq -r '[.name, .prefix] | join(" ")')" "claude-d00d0001-solo@example.com.json work"
  assert_eq "$(jq -c '.pools.work | sort' "$(gateway_pools_applied_file)")" "$(printf '%s\n' "$SEAT1" "$SEAT2" "$SOLO" | sort | jq -Rsc 'split("\n")[:-1]')"
  _gw_teardown
}

# --dry-run changes nothing, even when pools are applied: no config write, no
# applied-file write, no management PATCH.
test_gateway_pools_set_dry_run_writes_nothing_even_when_applied() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  _gw_two_pools
  _gw_door_bin_stub
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "apply failed"; _gw_teardown; return 1; }
  local before_cfg before_applied patches
  before_cfg="$(sha256sum <"$CEL_CONFIG_FILE")"
  before_applied="$(sha256sum <"$(gateway_pools_applied_file)")"
  patches="$(grep -c 'auth-files/fields' "$T/curl.argv")"
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\",\"$SOLO\"],\"personal\":[]},\"default_pool\":\"work\"}" >"$T/move.json"
  local js rc=0
  js="$(cmd_gateway pools set --dry-run --file "$T/move.json" --json)" || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(jq -c '[.ok, .saved]' <<<"$js")" '[true,false]'
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before_cfg"
  assert_eq "$(sha256sum <"$(gateway_pools_applied_file)")" "$before_applied"
  assert_eq "$(grep -c 'auth-files/fields' "$T/curl.argv")" "$patches"
  _gw_teardown
}

# A workspace profile that names a pool or overflow other than its workspace's
# mapped pool is a fault in --check and in pools set, naming the workspace,
# the profile, the mapped pool and the contradicting one.
test_gateway_pools_check_faults_a_workspace_profile_that_contradicts_its_mapped_pool() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle "worker_profiles:
  gpers: { runtime: pi, model: claude/claude-opus-5-5, via: gateway, pool: personal }
  gover: { runtime: pi, model: claude/claude-opus-5-5, via: gateway, pool: work, overflow: personal }" >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work
  workspace_pools:
    alpha: work"
  _gw_pools_check
  [ "$POOLS_RC" != 0 ] || { echo "a profile that contradicts its workspace passed the check"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha.profiles.gpers.pool: alpha's agents bill pool work (gateway.workspace_pools); profile gpers names pool personal"
  assert_contains "$POOLS_OUT" "workspace.alpha.profiles.gover.overflow: alpha's agents bill pool work (gateway.workspace_pools); profile gover names overflow personal"
  assert_eq "$(cmd_gateway pools --json | jq -c '[.faults[].field] | sort')" '["workspace.alpha.profiles.gover.overflow","workspace.alpha.profiles.gpers.pool"]'
  local before; before="$(sha256sum <"$CEL_CONFIG_FILE")"
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\"],\"personal\":[\"$SOLO\"]},\"default_pool\":\"work\",\"workspace_pools\":{\"alpha\":\"work\"}}" >"$T/same.json"
  local js rc=0
  js="$(cmd_gateway pools set --file "$T/same.json" --json)" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(jq -c '[.ok, .saved]' <<<"$js")" '[false,false]'
  assert_contains "$(jq -r '[.faults[].line] | join(" ")' <<<"$js")" "profile gpers names pool personal"
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before"
  _gw_teardown
}

# A claude profile that a workspace uses (a role binding, a pipeline step or
# recurring job, a lane's launch-profile) with no `via: gateway` is a fault of the
# pools: once they apply, every launch of it is refused, so --check names it, and
# --apply refuses until it is fixed. Nothing named by no one is in use, and a
# reviewer's binding is none (a reviewer runs on pi through the gateway).
test_gateway_pools_check_names_a_claude_profile_in_use_without_via_gateway() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  local d; d="$(_gw_ws alpha hustle "worker_profiles:
  gcl: { runtime: claude, model: claude-opus-5-5 }
role_profiles:
  orchestrator: gcl")"
  assert_eq "$(cmd_gateway pools --json | jq -c '[.faults[].field]')" '[]' || { _gw_teardown; return 1; }
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha.profiles.gcl: profile gcl runs claude on the box's own login (no via: gateway), and alpha uses it (role_profiles.orchestrator) - once pools apply its launches are refused; add via: gateway to profile gcl - stops --apply until fixed" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --json | jq -c '[[.faults[].field], [.unbilled[].field]]')" '[[],["workspace.alpha.profiles.gcl"]]' || { _gw_teardown; return 1; }
  # a save is not blocked by it: the warning is said and the settings are written
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\"],\"personal\":[\"$SOLO\"]},\"default_pool\":\"work\"}" >"$T/keep.json"
  local js rc=0
  js="$(cmd_gateway pools set --file "$T/keep.json" --json)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$js"; _gw_teardown; return 1; }
  assert_eq "$(jq -c '[.ok, .saved]' <<<"$js")" '[true,true]' || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '[.warnings[].field] | join(" ")' <<<"$js")" "workspace.alpha.profiles.gcl" || { _gw_teardown; return 1; }
  # apply refuses, and changes nothing
  local before; before="$(sha256sum <"$CEL_CONFIG_FILE")"
  local out rc=0
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$out" "workspace.alpha.profiles.gcl" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before" || { _gw_teardown; return 1; }
  rc=0
  out="$(cmd_gateway pools --apply --dry-run 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$out" "workspace.alpha.profiles.gcl" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  # the dashboard's Apply shows one line, so that line names the profile
  assert_contains "$(cmd_gateway pools --apply --json 2>/dev/null | jq -r .refused)" "profile gcl runs claude" || { echo "the refusal names no profile"; _gw_teardown; return 1; }
  ! gateway_pools_applied || { echo "the apply went through with the fault"; _gw_teardown; return 1; }
  sed -i 's/model: claude-opus-5-5 }/model: claude-opus-5-5, via: gateway }/' "$d/workspace.yaml"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  case "$POOLS_OUT" in *"stops --apply"*) echo "a fixed profile still stops the apply"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}
test_gateway_pools_check_names_no_claude_profile_nothing_uses_or_a_reviewer_binds() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle "worker_profiles:
  gdecl: { runtime: claude, model: claude-opus-5-5 }
  grev: { runtime: claude, model: claude-opus-5-5 }
role_profiles:
  reviewer: grev" >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --json | jq -c '[.faults[].field]')" '[]' || { _gw_teardown; return 1; }
  _gw_teardown
}
# A product agent with no profile bound on claude runs on the box's own login
# once pools apply, so --check warns before the apply (a warning only: the apply
# goes through, and the owner binds the profile when he is ready).
test_gateway_pools_check_names_a_product_agent_on_claude_with_no_profile_bound() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  local d; d="$(_gw_ws alpha hustle "products:
  - name: beta")"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools: { alpha: work, nowhere: work }
  default_pool: work"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha.products[beta]: product beta would launch on claude with no profile bound" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  case "$POOLS_OUT" in *"stops --apply"*) echo "an unbound product stopped the apply"; _gw_teardown; return 1 ;; esac
  # a bare repo is a product too, and is named; its own binding, on its repos[] entry, counts
  assert_contains "$POOLS_OUT" "workspace.alpha.products[widget]: product widget would launch" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --json | jq '[.warnings[].line | select(test("no profile bound.*no profile bound|on this box.*no profile bound"))] | length')" 0 || { echo "two warnings ran together"; _gw_teardown; return 1; }
  cp "$d/workspace.yaml" "$T/was.yaml"
  yq -y '.repos[0].role_profiles = {solo: "gbound"} | .worker_profiles.gbound = {runtime: "claude", model: "claude-opus-5-5", via: "gateway"}' "$T/was.yaml" >"$d/workspace.yaml"
  _gw_pools_check
  case "$POOLS_OUT" in *"products[widget]"*) echo "a bound bare repo still warns"; _gw_teardown; return 1 ;; esac
  assert_contains "$POOLS_OUT" "workspace.alpha.products[beta]" || { _gw_teardown; return 1; }
  cp "$T/was.yaml" "$d/workspace.yaml"
  printf '%s\n' "worker_profiles:" "  gbound: { runtime: claude, model: claude-opus-5-5, via: gateway }" "role_profiles:" "  solo: gbound" >>"$d/workspace.yaml"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  case "$POOLS_OUT" in *"would launch on claude"*) echo "a bound product still warns"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}
test_gateway_pools_check_names_a_claude_profile_a_pipeline_or_a_lane_names() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  local d; d="$(_gw_ws alpha hustle "worker_profiles:
  gpipe: { runtime: claude, model: claude-opus-5-5 }
  glane: { runtime: claude, model: claude-opus-5-5 }")"
  mkdir -p "$d/.cel/pipelines" "$d/.cel/solo/alpha/lane-ui"
  cat >"$d/.cel/pipelines/alpha.yaml" <<'YAML'
pipeline: alpha
version: 1
steps:
  - id: build
    kind: agent
    lifespan: one-time
    profile: gpipe
YAML
  printf 'glane\n' >"$d/.cel/solo/alpha/lane-ui/launch-profile"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --json | jq -c '[.unbilled[].field] | sort')" '["workspace.alpha.profiles.glane","workspace.alpha.profiles.gpipe"]' || { _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "uses it (a step of pipeline alpha)" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "uses it (a lane (alpha/ui) launch-profile)" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

# THE POOLS READ COSTS THE SAME WHATEVER A WORKSPACE'S PROFILE COUNT. The
# dashboard reads it every 30 s with a page open: a mapped workspace with 14
# profiles starts no more jq or md5sum processes than one with 2, and the last
# profile's contradiction is still named.
test_gateway_pools_json_process_starts_do_not_grow_with_a_workspaces_profiles() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  local d n prof="worker_profiles:"
  for n in 1 2; do prof="$prof
  p$n: { runtime: pi, model: claude/claude-opus-5-5, via: gateway, pool: work }"; done
  d="$(_gw_ws alpha hustle "$prof")"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work
  workspace_pools:
    alpha: work"
  mkdir -p "$T/shim"
  local tool real
  for tool in jq md5sum; do
    real="$(command -v "$tool")"
    printf '#!/usr/bin/env bash\necho %s >> "%s/starts.log"\nexec "%s" "$@"\n' "$tool" "$T" "$real" > "$T/shim/$tool"
    chmod +x "$T/shim/$tool"
  done
  : > "$T/starts.log"
  ( PATH="$T/shim:$PATH" gateway_pools_json >/dev/null ) || { _gw_teardown; return 1; }
  local small_jq small_md5; small_jq="$(grep -c '^jq$' "$T/starts.log")"; small_md5="$(grep -c '^md5sum$' "$T/starts.log")"
  for n in $(seq 3 13); do prof="$prof
  p$n: { runtime: pi, model: claude/claude-opus-5-5, via: gateway, pool: work }"; done
  prof="$prof
  p14: { runtime: pi, model: claude/claude-opus-5-5, via: gateway, pool: work, overflow: personal }"
  cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$d/workspace.yaml"
  printf '%s\n' "$prof" >> "$d/workspace.yaml"
  : > "$T/starts.log"
  local js; js="$(PATH="$T/shim:$PATH" gateway_pools_json)" || { _gw_teardown; return 1; }
  local big_jq big_md5; big_jq="$(grep -c '^jq$' "$T/starts.log")"; big_md5="$(grep -c '^md5sum$' "$T/starts.log")"
  # the second read may start fewer (a cache the first one filled), never more
  [ "$big_jq" -le "$small_jq" ] && [ "$big_md5" -le "$small_md5" ] \
    || { echo "starts with 2 profiles: jq $small_jq, md5sum $small_md5; with 14: jq $big_jq, md5sum $big_md5"; _gw_teardown; return 1; }
  assert_eq "$(jq -c '[.faults[].field]' <<<"$js")" '["workspace.alpha.profiles.p14.overflow"]' || { _gw_teardown; return 1; }
  _gw_teardown
}

# A mapped workspace whose directory is not there yet (the owner maps before he
# creates it) is a warning, never a crash: the dashboard read still answers, exit
# 0, with kind null and the pool it would get.
test_gateway_pools_json_reads_a_mapped_workspace_whose_directory_is_missing() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  printf 'workspaces:\n  ghost: {path: "%s/nowhere"}\n' "$T" >"$CEL_REGISTRY"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    ghost: work"
  local js rc=0
  js="$("$CEL_ROOT/bin/cel" gateway pools --json)" || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(jq -c '.workspaces' <<<"$js")" '[{"name":"ghost","kind":null,"mapped":"work","pool":"work","from":"map"}]'
  assert_eq "$(jq -c '[.set,.applied,(.pools|type),(.accounts|type),(.faults|type),(.warnings|type)]' <<<"$js")" '[true,false,"array","array","array","array"]'
  _gw_teardown
}

# A workspace's own review pool: that names another pool than its mapped one is a
# fault, as the launch would refuse it, and it is named with both pools.
test_gateway_pools_check_faults_a_review_pool_that_contradicts_its_mapped_pool() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle "review:
  pool: personal" >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work
  default_pool: personal"
  _gw_pools_check
  [ "$POOLS_RC" != 0 ] || { echo "a review pool that contradicts its workspace passed the check"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "workspace.alpha.review.pool: alpha's agents bill pool work (gateway.workspace_pools); review names pool personal"
  assert_eq "$(cmd_gateway pools --json | jq -c '[.faults[].field]')" '["workspace.alpha.review.pool"]'
  # a profiles: that is not a map takes no profile lines with it, and never the review's
  local d; d="$(registry_path alpha)"
  printf 'profiles: [1, 2]\n' >> "$d/workspace.yaml"
  assert_eq "$(cmd_gateway pools --json 2>/dev/null | jq -c '[.faults[].field]')" '["workspace.alpha.review.pool"]'
  _gw_teardown
}

# A launch whose workspace is unknown cannot be given a pool by guessing: once
# pools apply it is refused. The core caller ("-", a box-level launch) takes
# the box default.
test_gateway_pool_for_refuses_a_launch_whose_workspace_is_unknown_and_gives_core_the_default() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  local rc=0
  gateway_pool_for "" "ompgw-claude/claude-opus-5-5" "" "" "profile gpi" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$GATEWAY_POOL_VETO" "cannot tell which workspace"
  gateway_pool_for - "ompgw-claude/claude-opus-5-5" "" "" "core.pool" || { echo "core was refused"; _gw_teardown; return 1; }
  assert_eq "$GATEWAY_POOL" work
  _gw_teardown
}

# --- the door (b89 a5b): the client URL, the policy, the service, the writers -
# Once pools apply, clients reach the gateway through the door (cel gateway-door)
# with their workspace's door token. Before they apply, none of this exists.
_gw_door_config() { # the seats fixture's two pools, and the workspace map
  _gw_two_pools
  printf '  workspace_pools:\n    acme: work\n    blue: personal\n' >>"$CEL_CONFIG_FILE"
}
_gw_door_bin_stub() { # a runtime that has the door: its probe answers the usage line
  cat >"$T/bin/cel-door" <<'EOS'
#!/usr/bin/env bash
[ "${1:-}" = gateway-door ] && [ "${2:-}" = --probe ] && { echo "usage: cel gateway-door" >&2; exit 2; }
exit 9
EOS
  chmod +x "$T/bin/cel-door"
  CEL_TEST_DOOR_BIN="$T/bin/cel-door"
  export CEL_TEST_DOOR_BIN
}

# The port defaults to 8319 (not the gateway's 8317, nor the sandbox proxy's
# 8318), and a configured gateway.door_port wins. The client URL is the gateway
# until pools apply, and the door after.
test_gateway_door_port_defaults_to_8319_and_the_client_url_is_the_door_once_applied() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  assert_eq "$(gateway_door_port)" 8319 || { _gw_teardown; return 1; }
  assert_eq "$(gateway_client_url)" "$(gateway_url)" || { _gw_teardown; return 1; }
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_config
  assert_eq "$(gateway_client_url)" "$(gateway_url)" || { _gw_teardown; return 1; }
  printf '{}' >"$(gateway_pools_applied_file)"
  assert_eq "$(gateway_client_url)" "http://127.0.0.1:8319" || { _gw_teardown; return 1; }
  printf 'gateway:\n  port: 8317\n  door_port: 8420\n' >"$CEL_CONFIG_FILE"
  assert_eq "$(gateway_door_port)" 8420 || { _gw_teardown; return 1; }
  _gw_teardown
}

# One token per workspace, minted once, in a 0600 file. The policy maps each
# token's SHA-256 to its workspace and that workspace's mapped pool (core and an
# unmapped workspace have none), and it holds no token.
test_gateway_door_policy_maps_each_workspace_token_to_its_pool_and_holds_no_token() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_config
  gateway_door_token_ensure acme || { echo "acme's token was not written"; _gw_teardown; return 1; }
  gateway_door_token_ensure blue || { _gw_teardown; return 1; }
  gateway_door_token_ensure - || { _gw_teardown; return 1; }
  ! gateway_door_token_ensure 'bad name' 2>/dev/null || { echo "a workspace name with a space got a token"; _gw_teardown; return 1; }
  local pol vhs_tok
  pol="$(gateway_door_policy_file)"
  assert_eq "$(stat -c %a "$pol")" 600 || { _gw_teardown; return 1; }
  vhs_tok="$(cat "$(gateway_door_token_file acme)")"
  assert_eq "$(stat -c %a "$(gateway_door_token_file acme)")" 600 || { _gw_teardown; return 1; }
  assert_eq "$(jq -c '.pools | sort' "$pol")" '["personal","work"]' || { _gw_teardown; return 1; }
  assert_eq "$(jq -c --arg s "$(printf '%s' "$vhs_tok" | sha256sum | cut -d' ' -f1)" \
    '.callers[] | select(.sha256 == $s) | {workspace, pool}' "$pol")" '{"workspace":"acme","pool":"work"}' \
    || { _gw_teardown; return 1; }
  assert_eq "$(jq -c '.callers[] | select(.workspace == "-") | .pool' "$pol")" null || { _gw_teardown; return 1; }
  ! grep -qF "$vhs_tok" "$pol" || { echo "the policy holds a raw door token"; _gw_teardown; return 1; }
  _gw_teardown
}

# Applying starts the door as a box service the steward supervises (health and
# restart: auto), with its policy written; the door's own probe must answer the
# usage line, so a runtime from before the door refuses the apply.
test_gateway_pools_apply_starts_the_door_as_a_steward_watched_service() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_config
  _gw_door_bin_stub
  local out; out="$(cmd_gateway pools --apply 2>&1)" || { echo "apply failed: $out"; _gw_teardown; return 1; }
  local svc="$CEL_SERVICES_D/cel-gateway-door.json"
  assert_eq "$(jq -r .restart "$svc")" auto || { _gw_teardown; return 1; }
  assert_eq "$(jq -r .health "$svc")" http://127.0.0.1:8319/healthz || { _gw_teardown; return 1; }
  assert_contains "$(jq -r .cmd "$svc")" "gateway-door --state $(gateway_state_dir) --port 8319" || { _gw_teardown; return 1; }
  [ -f "$(gateway_door_policy_file)" ] || { echo "apply wrote no door policy"; _gw_teardown; return 1; }
  _gw_teardown
}

# A door that does not answer refuses the apply: nothing is marked applied, so
# every launch keeps today's route rather than a door that is not there.
test_gateway_pools_apply_is_refused_when_the_door_does_not_answer() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_config
  _gw_door_bin_stub
  local out rc=0
  out="$(GW_DOOR_DOWN=1 cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an apply with no door reported success"; _gw_teardown; return 1; }
  assert_contains "$out" "the gateway door is not answering on http://127.0.0.1:8319" || { _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "the applied file was written without a door"; _gw_teardown; return 1; }
  _gw_teardown
}

# INERT before apply: no door service, no door policy, and no door line in the
# status or the doctor - with the pools set, the same words as before.
test_before_pools_apply_there_is_no_door_service_policy_or_line() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_config
  [ ! -e "$CEL_SERVICES_D/cel-gateway-door.json" ] || { echo "a door service exists before apply"; _gw_teardown; return 1; }
  [ ! -e "$(gateway_door_policy_file)" ] || { echo "a door policy exists before apply"; _gw_teardown; return 1; }
  ! cmd_gateway status | grep -q door || { echo "status names a door before apply"; _gw_teardown; return 1; }
  ! gateway_doctor_line | grep -q door || { echo "the doctor names a door before apply"; _gw_teardown; return 1; }
  _gw_teardown
}

# Applied, the status and the doctor say the door is up on its port, and the
# pi and OMP writers point their providers at it (the pi file is refreshed by
# the apply itself: a launch alone keeps the URL a provider was written with).
test_after_pools_apply_status_doctor_and_the_pi_writer_name_the_door() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_config
  _gw_door_bin_stub
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "apply failed"; _gw_teardown; return 1; }
  assert_contains "$(cmd_gateway status)" "door     http://127.0.0.1:8319  ready" || { _gw_teardown; return 1; }
  assert_contains "$(gateway_doctor_line)" "gateway door: ready on http://127.0.0.1:8319" || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '.providers["ompgw-codex"].baseUrl // empty' "$CEL_PI_AGENT_DIR/models.json")" "http://127.0.0.1:8319/v1" || { _gw_teardown; return 1; }
  _gw_teardown
}

# --- pools: a pool with no usable account refuses the apply -----------
#
# A pool some workspace maps to, or defaults to, whose accounts are all disabled
# or need login would refuse every request from those workspaces. Apply (and its
# dry run and --json) refuses and names the pool, its accounts and the workspaces;
# nothing is applied. A pool only cooling or full for its window is usable: usage
# never decides this, so a pool with one usable account never blocks.
test_gateway_pools_apply_refuses_a_pool_whose_accounts_are_all_unusable() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_ws beta personal >/dev/null
  _gw_pools_config "  default_pool: personal
  pools:
    work: { accounts: [$SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work"
  local before out rc=0 js; before="$(sha256sum <"$CEL_CONFIG_FILE")"
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a pool of disabled accounts was applied"; _gw_teardown; return 1; }
  assert_contains "$out" "pool work has no usable account ($SEAT2 (disabled))"
  assert_contains "$out" "would refuse every request from alpha"
  rc=0; out="$(cmd_gateway pools --apply --dry-run 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a dry run of a dead pool passed"; _gw_teardown; return 1; }
  rc=0; js="$(cmd_gateway pools --apply --json)" || rc=$?
  [ "$rc" != 0 ] || { echo "--apply --json of a dead pool passed"; _gw_teardown; return 1; }
  assert_eq "$(jq -c '[.ok, .applied, .changed]' <<<"$js")" '[false,false,[]]'
  assert_contains "$(jq -r .refused <<<"$js")" "pool work has no usable account"
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "a refused apply wrote the applied file"; _gw_teardown; return 1; }
  if [ -e "$T/curl.argv" ] && grep -q 'auth-files/fields' "$T/curl.argv"; then
    echo "a refused apply sent a PATCH"; _gw_teardown; return 1
  fi
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before"
  # the JSON carries it as a fault on the pool, for the screen to show beside it
  js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.faults[].field]' <<<"$js")" '["gateway.pools.work"]'
  assert_eq "$(jq -c '[.unpooled[].field]' <<<"$js")" '["gateway.pools.work"]'
  _gw_pools_check
  assert_eq "$POOLS_RC" 1
  _gw_teardown
}

test_gateway_pools_apply_is_not_blocked_by_a_pool_that_has_a_usable_account_or_no_workspace() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  # work holds a usable account (a cooling or full one is usable too: usage is not read here) and a disabled one
  _gw_pools_config "  default_pool: work
  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work"
  local js; js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, (.faults | length)]' <<<"$js")" '[true,0]'
  # a pool of only a disabled account that no workspace maps to is a warning, not a refusal
  _gw_pools_config "  default_pool: personal
  pools:
    work: { accounts: [$SEAT2] }
    personal: { accounts: [$SOLO, $SEAT1] }
  workspace_pools:
    alpha: personal"
  js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, (.faults | length)]' <<<"$js")" '[true,0]'
  assert_contains "$(jq -r '.warnings[].line' <<<"$js")" "gateway.pools.work: no usable account"
  _gw_teardown
}

# --- pools: an account whose login is dead is unusable, one word everywhere, core counts ---
# Home shows an account whose provider rejected its token as needing a login again; its pool must not
# count it. The last quota reading says so (needs_login); nothing here reads a provider.
_gw_login_dead() { # <seat email> - the cached quota reading that says its login is dead, taken three hours ago
  . "$CEL_ROOT/lib/quota.sh"
  local f; f="$(_sub_cache_file claude "$1")"; mkdir -p "${f%/*}"
  jq -nc --arg a "$1" '{provider: "claude", account: $a, label: $a, source: "cliproxy", windows: [], extra: {state: "needs_login", reason: "needs login: cel gateway login claude"}}' >"$f"
  touch -d '3 hours ago' "$f"
}
test_gateway_pools_apply_refuses_a_pool_whose_only_account_needs_login() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  local f; f="$(gateway_auth_dir)/claude-c0ffee11-seat-one@example.com.json"
  jq '. + {email: "seat-one@example.com"}' "$f" >"$f.new" && mv "$f.new" "$f" && chmod 600 "$f"
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  default_pool: personal
  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work"
  # before the dead login is known the pool is usable
  assert_eq "$(cmd_gateway pools --json | jq -c '[.ok, (.faults | length)]')" '[true,0]' || { _gw_teardown; return 1; }
  _gw_login_dead seat-one@example.com
  local js out rc=0; js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, [.faults[].field]]' <<<"$js")" '[false,["gateway.pools.work"]]' || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '.faults[0].line' <<<"$js")" "($SEAT1 (needs login, read 3 h ago - cel quota --refresh re-reads it))" || { _gw_teardown; return 1; }
  # the account reads as unusable everywhere it is listed, and the pool names it once
  assert_eq "$(jq -c '[.accounts[] | select(.id == "'"$SEAT1"'") | .usable]' <<<"$js")" '[false]' || { _gw_teardown; return 1; }
  assert_eq "$(jq -c '[.warnings[] | select(.line | test("no usable account"))] | length' <<<"$js")" 0 || { echo "the dead pool is said twice"; _gw_teardown; return 1; }
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a pool of an expired login was applied"; _gw_teardown; return 1; }
  assert_contains "$out" "pool work has no usable account" || { _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "wrote the applied file"; _gw_teardown; return 1; }
  _gw_teardown
}

test_a_pool_no_workspace_uses_is_a_note_once_and_core_on_a_dead_default_pool_is_refused() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  # work (the default pool, so core's) holds only a disabled account; alpha is mapped to personal
  _gw_pools_config "  default_pool: work
  pools:
    work: { accounts: [$SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: personal"
  local js; js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, [.faults[].field]]' <<<"$js")" '[false,["gateway.pools.work"]]' || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '.faults[0].line' <<<"$js")" "every request from core" || { _gw_teardown; return 1; }
  # with core on its own live pool, the same dead pool is only a note, once
  printf 'core:\n  pool: personal\n' >>"$CEL_CONFIG_FILE"
  js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, (.faults | length), ([.warnings[] | select(.line | test("no usable account"))] | length)]' <<<"$js")" '[true,0,1]' || { echo "$(jq -c .warnings <<<"$js")"; _gw_teardown; return 1; }
  _gw_teardown
}

_gw_email_seat_one() { # the seat-one credential names its email, as a logged-in one does: the pools read the vault by it
  local f; f="$(gateway_auth_dir)/claude-c0ffee11-seat-one@example.com.json"
  jq '. + {email: "seat-one@example.com"}' "$f" >"$f.new" && mv "$f.new" "$f" && chmod 600 "$f"
}
_gw_spent_reading() { # <seat email> - a live reading: the five-hour window at 100%, resetting in two hours
  . "$CEL_ROOT/lib/quota.sh"
  local f r; f="$(_sub_cache_file claude "$1")"; mkdir -p "${f%/*}"
  r="$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)"
  jq -nc --arg a "$1" --arg r "$r" '{provider: "claude", account: $a, label: $a, source: "cliproxy",
    windows: [{name: "5h", scope: null, used_pct: 100, resets_at: $r}], extra: {state: "enabled", reason: ""}}' >"$f"
}

# A needs-login fault names the reading it stands on: how old that reading is, and that `cel quota --refresh` re-reads it.
test_a_needs_login_fault_says_how_old_its_reading_is_and_that_quota_refresh_re_reads_it() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_email_seat_one
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  default_pool: personal
  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work"
  _gw_login_dead seat-one@example.com
  local js; js="$(cmd_gateway pools --json)"
  assert_contains "$(jq -r '.faults[0].line' <<<"$js")" "($SEAT1 (needs login, read 3 h ago - cel quota --refresh re-reads it))" || { _gw_teardown; return 1; }
  assert_contains "$(gateway_pools_doctor_line)" "cel quota --refresh re-reads it" || { _gw_teardown; return 1; }
  _gw_teardown
}

# A login that completes settles the reading it answers: the account it signed in is no longer dead, and the pools
# count it at once, with no read. The login runs on a terminal (script); CLIProxyAPI's stub writes the account's
# credential as a login does.
test_a_login_that_succeeds_settles_the_needs_login_reading_of_the_account_it_signed_in() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_email_seat_one
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  default_pool: personal
  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work"
  _gw_login_dead seat-one@example.com
  assert_eq "$(cmd_gateway pools --json | jq -c '[.ok, (.faults | length)]')" '[false,1]' || { _gw_teardown; return 1; }
  local f; f="$(gateway_auth_dir)/claude-c0ffee11-seat-one@example.com.json"
  cat >"$T/bin/cli-proxy-api" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/cpa.argv"
jq '.access_token = "fresh-after-login"' "$f" >"$f.new" && mv "$f.new" "$f" && chmod 600 "$f"
exit 0
EOF
  script -qec "$CEL_ROOT/bin/cel gateway login claude" /dev/null </dev/null >"$T/login.out" 2>&1 || true
  assert_contains "$(cat "$T/cpa.argv" 2>/dev/null)" "-claude-login" || { echo "the login did not run: $(cat "$T/login.out")"; _gw_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --json | jq -c '[.ok, (.faults | length), [.accounts[] | select(.id == "'"$SEAT1"'") | .usable]]')" '[true,0,[true]]' || { _gw_teardown; return 1; }
  _gw_teardown
}

# A pool whose only account is at its limit (a window spent until it resets) is usable: the limit is for that window,
# the pool still serves the account, and Apply goes through. Usage never refuses a pool.
test_a_pool_whose_only_account_is_at_its_limit_is_not_refused_and_apply_goes_through() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_email_seat_one
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  default_pool: personal
  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO, $SEAT2] }
  workspace_pools:
    alpha: work"
  _gw_spent_reading seat-one@example.com
  assert_eq "$(cmd_gateway pools --json | jq -c '[.ok, (.faults | length), [.pools[] | select(.name == "work") | .accounts[0].usable]]')" '[true,0,[true]]' || { _gw_teardown; return 1; }
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "apply refused a pool that is only at its limit"; _gw_teardown; return 1; }
  [ -e "$(gateway_pools_applied_file)" ] || { echo "apply went ahead but did not record the applied pools"; _gw_teardown; return 1; }
  _gw_teardown
}

# --- cel gateway account on|off: one account's switch, read back from the gateway ---

_gw_account_setup() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
}

test_gateway_account_off_switches_one_account_and_reads_it_back() {
  _gw_account_setup
  local js rc=0 solo_file mk
  solo_file="$(gateway_auth_dir)/claude-d00d0001-solo@example.com.json"
  js="$(cmd_gateway account off "$SOLO" --json)" || rc=$?
  assert_eq "$rc" 0 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '[.ok, .action, .id, .disabled, .changed, .refused] | map(tostring) | join(" ")' <<<"$js")" "true off $SOLO true true null" || { _gw_teardown; return 1; }
  assert_eq "$(jq -r .name "$T/curl.status.body")" claude-d00d0001-solo@example.com.json || { _gw_teardown; return 1; }
  assert_eq "$(jq -r .disabled "$T/curl.status.body")" true || { _gw_teardown; return 1; }
  assert_contains "$(grep 'auth-files/status' "$T/curl.argv")" "--noproxy *" || { _gw_teardown; return 1; }
  mk="$(cat "$(gateway_state_dir)/management-key")"
  ! grep -qF "$mk" "$T/curl.argv" || { echo "the management key reached argv"; _gw_teardown; return 1; }
  assert_eq "$(jq -r .disabled "$solo_file")" true || { _gw_teardown; return 1; }
  assert_eq "$(jq -r .disabled "$(gateway_auth_dir)/claude-c0ffee11-seat-one@example.com.json")" null || { _gw_teardown; return 1; }
  js="$(cmd_gateway account on "$SOLO" --json)" || rc=$?
  assert_eq "$(jq -r '[.disabled, .changed] | map(tostring) | join(" ")' <<<"$js")" "false true" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_account_refuses_an_unknown_id_in_words_and_sends_nothing() {
  _gw_account_setup
  local out js rc=0
  out="$(cmd_gateway account off ffffff 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$out" "no account ffffff in the vault" || { _gw_teardown; return 1; }
  js="$(cmd_gateway account off ffffff --json 2>/dev/null)" || true
  assert_contains "$(jq -r .refused <<<"$js")" "no account ffffff in the vault" || { _gw_teardown; return 1; }
  [ ! -e "$T/curl.status.body" ] || { echo "an unknown id sent a PATCH"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_account_refuses_while_the_gateway_is_down() {
  _gw_account_setup
  local out rc=0
  out="$(GW_DOWN=1 cmd_gateway account off "$SOLO" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$out" "not answering" || { _gw_teardown; return 1; }
  [ ! -e "$T/curl.status.body" ] || { echo "a down gateway got a PATCH"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_account_refuses_a_switch_to_the_state_it_already_has() {
  _gw_account_setup
  local out rc=0
  out="$(cmd_gateway account on "$SEAT1" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$out" "already on - nothing changed" || { _gw_teardown; return 1; }
  [ ! -e "$T/curl.status.body" ] || { echo "an unchanged state sent a PATCH"; _gw_teardown; return 1; }
  _gw_teardown
}

# When the gateway refuses the PATCH, the answer is what the gateway still says, not what was asked.
test_gateway_account_reports_what_the_gateway_still_says_when_the_change_fails() {
  _gw_account_setup
  local js rc=0
  js="$(GW_STATUS_FAIL=1 cmd_gateway account off "$SOLO" --json)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '[.ok, .disabled, .changed] | map(tostring) | join(" ")' <<<"$js")" "false false false" || { _gw_teardown; return 1; }
  assert_contains "$(jq -r .refused <<<"$js")" "still on" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_account_refuses_when_the_gateway_list_cannot_be_read() {
  _gw_account_setup
  local out rc=0
  out="$(GW_LIST_DOWN=1 cmd_gateway account off "$SOLO" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$out" "could not read" || { _gw_teardown; return 1; }
  [ ! -e "$T/curl.status.body" ] || { echo "an unreadable list sent a PATCH"; _gw_teardown; return 1; }
  _gw_teardown
}

# An agent may not switch an account, but may check it: --check reads the state and sends nothing.
test_gateway_account_switch_is_the_owners_but_an_agent_may_check_it() {
  _gw_account_setup
  local out js rc=0
  out="$(CEL_ROLE=worker cmd_gateway account off "$SOLO" 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$out" "owner" || { _gw_teardown; return 1; }
  [ ! -e "$T/curl.status.body" ] || { echo "an agent sent a PATCH"; _gw_teardown; return 1; }
  rc=0; js="$(CEL_ROLE=worker cmd_gateway account off "$SOLO" --check --json)" || rc=$?
  assert_eq "$rc" 0 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '[.ok, .changed, .disabled] | map(tostring) | join(" ")' <<<"$js")" "true false false" || { _gw_teardown; return 1; }
  [ ! -e "$T/curl.status.body" ] || { echo "--check sent a PATCH"; _gw_teardown; return 1; }
  _gw_teardown
}

# Turning off the last usable account of a pool a workspace uses names who will be refused, before the change is made.
test_gateway_account_off_on_the_last_usable_account_of_a_pool_says_who_will_be_refused() {
  _gw_account_setup
  _gw_ws bundle personal >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work
  workspace_pools:
    bundle: personal"
  local js rc=0
  # a refusal is only a refusal once the pools are applied: the warning is asked of an applied box
  : >"$(gateway_pools_applied_file)"
  js="$(cmd_gateway account off "$SOLO" --json)" || rc=$?
  assert_eq "$rc" 0 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r .changed <<<"$js")" true || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '.warnings | join(" | ")' <<<"$js")" "last usable account in personal" || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '.warnings | join(" | ")' <<<"$js")" "bundle will be refused" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_account_on_while_pools_are_not_applied_warns_every_agent_can_use_it() {
  _gw_account_setup
  local js rc=0
  js="$(cmd_gateway account on "$SEAT2" --json)" || rc=$?
  assert_eq "$rc" 0 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r .disabled <<<"$js")" false || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '.warnings | join(" | ")' <<<"$js")" "every agent on this box can use this account, whatever its pool" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_account_switches_a_codex_account_too() {
  _gw_account_setup
  local cid js rc=0
  cid="$(_gw_acct_id acct-codex)"
  js="$(cmd_gateway account off "$cid" --json)" || rc=$?
  assert_eq "$rc" 0 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '[.provider, .disabled] | join(" ")' <<<"$js")" "codex true" || { _gw_teardown; return 1; }
  assert_eq "$(jq -r .name "$T/curl.status.body")" codex-9f8e7d6c-coder@example.com-plus.json || { _gw_teardown; return 1; }
  _gw_teardown
}

# --- core.pool: saved with the pools, validated by the same check, kept when absent, cleared by null -------------

test_gateway_pools_set_core_pool_sets_clears_and_keeps_core_and_its_other_keys() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  workspace_pools:
    alpha: work
core:
  model: claude-opus-5-5   # a key the writer keeps
  pool: personal
classifier:
  provider: example-provider   # kept too"
  local P='"pools":{"work":["'"$SEAT1"'","'"$SEAT2"'"],"personal":["'"$SOLO"'"]},"default_pool":"personal"'
  printf '{%s,"core_pool":"work"}' "$P" >"$T/set.json"
  cmd_gateway pools set --file "$T/set.json" >/dev/null || { echo "setting core_pool work was refused"; _gw_teardown; return 1; }
  assert_eq "$(yq -r .core.pool "$CEL_CONFIG_FILE")" work || { _gw_teardown; return 1; }
  assert_contains "$(cat "$CEL_CONFIG_FILE")" "  model: claude-opus-5-5   # a key the writer keeps" || { _gw_teardown; return 1; }
  assert_eq "$(yq -r .classifier.provider "$CEL_CONFIG_FILE")" example-provider || { _gw_teardown; return 1; }
  printf '{%s}' "$P" >"$T/set2.json"
  cmd_gateway pools set --file "$T/set2.json" >/dev/null || { echo "a save without core_pool was refused"; _gw_teardown; return 1; }
  assert_eq "$(yq -r .core.pool "$CEL_CONFIG_FILE")" work || { echo "an absent core_pool changed core.pool"; _gw_teardown; return 1; }
  printf '{%s,"core_pool":null}' "$P" >"$T/set3.json"
  cmd_gateway pools set --file "$T/set3.json" >/dev/null || { echo "clearing core_pool was refused"; _gw_teardown; return 1; }
  assert_eq "$(yq -r .core.pool "$CEL_CONFIG_FILE")" null || { _gw_teardown; return 1; }
  assert_eq "$(yq -r .core.model "$CEL_CONFIG_FILE")" claude-opus-5-5 || { _gw_teardown; return 1; }
  assert_contains "$(cat "$CEL_CONFIG_FILE")" "  model: claude-opus-5-5   # a key the writer keeps" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_pools_set_refuses_a_core_pool_that_is_no_pool_and_writes_nothing() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal"
  local before rc=0 js
  before="$(sha256sum <"$CEL_CONFIG_FILE")"
  printf '{"pools":{"work":["%s","%s"],"personal":["%s"]},"default_pool":"personal","core_pool":"nope"}' "$SEAT1" "$SEAT2" "$SOLO" >"$T/bad.json"
  js="$(cmd_gateway pools set --file "$T/bad.json" --json)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '[.faults[].line] | join(" | ")' <<<"$js")" "core.pool: 'nope' is no pool in gateway.pools" || { _gw_teardown; return 1; }
  assert_eq "$(sha256sum <"$CEL_CONFIG_FILE")" "$before" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_pools_json_reports_core_pool_and_where_it_comes_from() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work
core:
  pool: personal"
  assert_eq "$(cmd_gateway pools --json | jq -c .core)" '{"pool":"personal","from":"core.pool"}' || { _gw_teardown; return 1; }
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work"
  assert_eq "$(cmd_gateway pools --json | jq -c .core)" '{"pool":"work","from":"box default"}' || { _gw_teardown; return 1; }
  printf 'defaults:\n  core:\n    pool: personal\n' >"$T/agents.yaml"
  CEL_MANIFEST="$T/agents.yaml" CEL_MANIFEST_CACHE="$T/manifest-cache"
  assert_eq "$(cmd_gateway pools --json | jq -c .core)" '{"pool":"personal","from":"agents.yaml default"}' || { unset CEL_MANIFEST CEL_MANIFEST_CACHE; _gw_teardown; return 1; }
  unset CEL_MANIFEST CEL_MANIFEST_CACHE
  _gw_teardown
}

# A workspace off the map falls to the box default pool: the check names it as a warning, and apply still goes ahead.
test_gateway_pools_check_names_a_workspace_off_the_map_that_falls_to_the_box_default() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  _gw_ws beta personal >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  workspace_pools:
    alpha: work"
  _gw_pools_check
  assert_eq "$POOLS_RC" 0 || { _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "gateway.workspace_pools.beta: beta is not on gateway.workspace_pools - it bills the box default pool personal" || { _gw_teardown; return 1; }
  local js; js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -r '[.warnings[].field] | index("gateway.workspace_pools.beta") != null' <<<"$js")" true || { _gw_teardown; return 1; }
  assert_eq "$(jq -r .ok <<<"$js")" true || { _gw_teardown; return 1; }
  cmd_gateway pools --apply --dry-run >/dev/null 2>&1 || { echo "an unmapped workspace stopped the apply"; _gw_teardown; return 1; }
  _gw_teardown
}

# core.pool is reported whether or not pools are set: a save must never see it as absent and clear it.
test_gateway_pools_json_reports_a_configured_core_pool_even_with_pools_unset() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_pools_config "core:
  pool: personal"
  assert_eq "$(cmd_gateway pools --json | jq -c .core)" '{"pool":"personal","from":"core.pool"}' || { _gw_teardown; return 1; }
  _gw_teardown
}

# The answer after a change says what is true: read back as asked, read back as not asked, or not read back at all.
test_gateway_account_says_unknown_when_the_list_fails_after_the_change() {
  _gw_account_setup
  local js rc=0
  js="$(GW_LIST_FAIL_AFTER_PATCH=1 cmd_gateway account off "$SOLO" --json)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '[.ok, .changed, .sent, .read_back, .disabled] | map(tostring) | join(" ")' <<<"$js")" "false false true unknown null" || { _gw_teardown; return 1; }
  assert_contains "$(jq -r .refused <<<"$js")" "may have changed" || { _gw_teardown; return 1; }
  assert_eq "$(jq -r .disabled "$(gateway_auth_dir)/claude-d00d0001-solo@example.com.json")" true || { _gw_teardown; return 1; }
  _gw_teardown
}

# A PATCH whose answer never arrives, though the gateway took the change, reads back as asked.
test_gateway_account_a_timeout_that_took_effect_reads_back_as_asked() {
  _gw_account_setup
  local js rc=0
  js="$(GW_STATUS_TIMEOUT=1 cmd_gateway account off "$SOLO" --json)" || rc=$?
  assert_eq "$rc" 0 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '[.ok, .changed, .sent, .read_back, .disabled] | map(tostring) | join(" ")' <<<"$js")" "true true true as_asked true" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_account_a_refused_change_reads_back_as_not_asked() {
  _gw_account_setup
  local js rc=0
  js="$(GW_STATUS_FAIL=1 cmd_gateway account off "$SOLO" --json)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '[.ok, .changed, .sent, .read_back, .disabled] | map(tostring) | join(" ")' <<<"$js")" "false false true not_as_asked false" || { _gw_teardown; return 1; }
  _gw_teardown
}

# One row of tests/fixtures/account-questions.json, run through the real verb: its question is the row's, in its words.
_gw_question_case() { # <row json> -> 0 when the verb asks the row's question
  local c="$1" provider pooled applied on id verb js f
  provider="$(jq -r .provider <<<"$c")"; pooled="$(jq -r .pooled <<<"$c")"
  applied="$(jq -r .applied <<<"$c")"; on="$(jq -r .on <<<"$c")"
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  if [ "$provider" = claude ] && [ "$pooled" = false ]; then
    _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
  workspace_pools:
    alpha: work"
    id="$SOLO"
    f="$(gateway_auth_dir)/claude-d00d0001-solo@example.com.json"
  elif [ "$provider" = codex ]; then
    _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  workspace_pools:
    alpha: work"
    id="$(_gw_acct_id acct-codex)"
    f="$(gateway_auth_dir)/codex-9f8e7d6c-coder@example.com-plus.json"
  else
    _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: personal
  workspace_pools:
    alpha: work"
    id="$SEAT1"; [ "$on" = false ] || id="$SEAT2"
    f=""
  fi
  # turning on needs the account off: the fixtures are on, so the row's own starting state is made here
  if [ "$on" = true ] && [ -n "$f" ]; then
    jq '.disabled = true' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
  fi
  [ "$applied" != true ] || : >"$(gateway_pools_applied_file)"
  verb=off; [ "$on" = true ] && verb=on
  js="$(cmd_gateway account "$verb" "$id" --json)" || true
  assert_eq "$(jq -c .lines <<<"$js")" "$(jq -c .lines <<<"$c")" || { _gw_teardown; return 1; }
  assert_eq "$(jq -c .warnings <<<"$js")" "$(jq -c .warnings <<<"$c")" || { _gw_teardown; return 1; }
  _gw_teardown
}

# The question is true by provider, pooled, applied and on or off: every row of the shared table, through the verb.
test_gateway_account_questions_match_the_shared_table() {
  local table="$CEL_ROOT/tests/fixtures/account-questions.json" n i row
  n="$(jq '.cases | length' "$table")"
  for ((i = 0; i < n; i++)); do
    row="$(jq -c ".cases[$i]" "$table")"
    _gw_question_case "$row" || { echo "the question for $(jq -r .id <<<"$row") is not the table's"; return 1; }
  done
}

# core launches on core.pool, else the agents.yaml default, never the box default pool: a dead default-core pool
# refuses core even while the box default pool is live.
test_core_on_a_dead_manifest_default_pool_is_refused_though_the_box_default_pool_is_live() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_ws alpha hustle >/dev/null
  printf 'defaults:\n  core:\n    pool: work\n' >"$T/agents.yaml"
  CEL_MANIFEST="$T/agents.yaml" CEL_MANIFEST_CACHE="$T/manifest-cache"
  _gw_pools_config "  default_pool: personal
  pools:
    work: { accounts: [$SEAT2] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: personal"
  local js; js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, [.faults[].field]]' <<<"$js")" '[false,["gateway.pools.work"]]' || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '.faults[0].line' <<<"$js")" "every request from core" || { _gw_teardown; return 1; }
  _gw_teardown
}
