# shellcheck shell=bash
# `cel gateway`: the box's config file and service, the account table, login and doctor, the account ids and the
# pools' config checks, the Pi and omp model writers, the door, and the account switch. The fixtures and stubs are in
# tests/lib/gateway-helpers.sh; the pools' apply, workspace map and dead-login checks are in tests/gateway-pools.test.sh.
source "$CEL_ROOT/tests/lib/gateway-helpers.sh"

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

# --- the door (b89 a5b): the client URL, the policy, the service, the writers -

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

# --- cel gateway account on|off: one account's switch, read back from the gateway ---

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

# Turning off the last account that may work, whose sign-in could not be read, says it may be the last one: the warning is
# not dropped just because nothing is known about it (launches still use it).
test_gateway_account_off_on_a_last_account_whose_sign_in_is_unknown_says_so() {
  _gw_account_setup
  _gw_ws bundle personal >/dev/null
  _gw_pools_config "  pools:
    work: { accounts: [$SEAT1, $SEAT2] }
    personal: { accounts: [$SOLO] }
  default_pool: work
  workspace_pools:
    bundle: personal"
  local f
  f="$(. "$CEL_ROOT/lib/quota.sh"; while IFS=$'\t' read -r p a l pth; do if [ "${pth##*/}" = "claude-d00d0001-solo@example.com.json" ]; then _sub_cache_file "$p" "$a" "${pth##*/}"; fi; done < <(_cpa_accounts); true)"
  [ -n "$f" ] || { echo "no reading path for solo"; _gw_teardown; return 1; }
  mkdir -p "${f%/*}"; printf 'not json' >"$f"
  : >"$(gateway_pools_applied_file)"
  local js rc=0
  js="$(cmd_gateway account off "$SOLO" --json)" || rc=$?
  assert_eq "$rc" 0 || { _gw_teardown; return 1; }
  assert_eq "$(jq -r '.warnings | join(" | ")' <<<"$js")" \
    "$(jq -r '.unknown_last | sub("POOL"; "personal") | sub("NAMES"; "bundle")' "$CEL_ROOT/tests/fixtures/account-questions.json")" || { printf '%s\n' "$js"; _gw_teardown; return 1; }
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

# The question is true by provider, pooled, applied and on or off: every row of the shared table, through the verb.
test_gateway_account_questions_match_the_shared_table() {
  local table="$CEL_ROOT/tests/fixtures/account-questions.json" n i row
  n="$(jq '.cases | length' "$table")"
  for ((i = 0; i < n; i++)); do
    row="$(jq -c ".cases[$i]" "$table")"
    _gw_question_case "$row" || { echo "the question for $(jq -r .id <<<"$row") is not the table's"; return 1; }
  done
}

