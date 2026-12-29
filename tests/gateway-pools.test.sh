# shellcheck shell=bash
# `cel gateway` pools: the apply that writes each workspace's and core's pool and refuses one with no usable account
# or a workspace or core with none, the JSON a dashboard reads, pools set, the logins that are dead, and core.pool.
# The fixtures and stubs are in tests/lib/gateway-helpers.sh; the box, the accounts and the model writers are in
# tests/gateway.test.sh.
source "$CEL_ROOT/tests/lib/gateway-helpers.sh"

# --- applying pools ---------------------------------------------------------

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
  # sorted: the accounts are moved at the same time, so their PATCHes arrive in any order
  local bodies; bodies="$(jq -sSc 'map({(.name): .prefix}) | add' "$T/curl.body")"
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

# --- pools: workspaces, the JSON a dashboard reads, and pools set ----------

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

# b322: the owner's file after an undo, for the page. Carried by the --live read only, and only while the pools are not applied and
# the file wants a line back; the steward's read (no --live) never carries it.
test_gateway_pools_json_live_carries_owner_file_back_only_when_not_applied_and_wanted() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  _gw_two_pools
  export CLAUDE_CONFIG_DIR="$T/claude"; mkdir -p "$CLAUDE_CONFIG_DIR"
  printf '{"env":{"ANTHROPIC_BASE_URL":"%s","ANTHROPIC_DEFAULT_OPUS_MODEL":"work/claude-opus-5-6"}}\n' "$(gateway_url)" >"$CLAUDE_CONFIG_DIR/settings.json"
  local js
  js="$(gateway_pools_json --live)" || { echo "--live failed"; _gw_teardown; return 1; }
  assert_eq "$(jq -r '[.applied, .owner_file_back.wants] | join(" ")' <<<"$js")" "false lines" || { echo "$js"; _gw_teardown; return 1; }
  assert_contains "$(jq -r .owner_file_back.after_block <<<"$js")" '"ANTHROPIC_DEFAULT_OPUS_MODEL": "claude-opus-5-6"' || { _gw_teardown; return 1; }
  assert_eq "$(gateway_pools_json | jq 'has("owner_file_back")')" false || { echo "the steward's read carried it"; _gw_teardown; return 1; }
  assert_eq "$(gateway_pools_json --pools-only | jq 'has("owner_file_back")')" false || { _gw_teardown; return 1; }
  printf '{"env":{"ANTHROPIC_BASE_URL":"%s","ANTHROPIC_DEFAULT_OPUS_MODEL":"claude-opus-5-6"}}\n' "$(gateway_url)" >"$CLAUDE_CONFIG_DIR/settings.json"
  assert_eq "$(gateway_pools_json --live | jq 'has("owner_file_back")')" false || { echo "a file that needs nothing was carried"; _gw_teardown; return 1; }
  # a model of another kind, and the door's address alone, name no pool: there is no line to put back, so nothing is said for good
  local own
  for own in '{"model":"gemini-3","env":{"ANTHROPIC_BASE_URL":"GATEWAY"}}' '{"model":"other/some-model","env":{"ANTHROPIC_BASE_URL":"GATEWAY"}}' '{"env":{"ANTHROPIC_BASE_URL":"DOOR"}}'; do
    own="${own/GATEWAY/$(gateway_url)}"; printf '%s\n' "${own/DOOR/$(gateway_door_url)}" >"$CLAUDE_CONFIG_DIR/settings.json"
    assert_eq "$(gateway_pools_json --live | jq 'has("owner_file_back")')" false || { echo "carried for: $own"; _gw_teardown; return 1; }
  done
  printf '{"env":{"ANTHROPIC_BASE_URL":"%s","ANTHROPIC_DEFAULT_OPUS_MODEL":"work/claude-opus-5-6"}}\n' "$(gateway_url)" >"$CLAUDE_CONFIG_DIR/settings.json"
  mkdir -p "$(gateway_state_dir)"; : >"$(gateway_pools_applied_file)"
  assert_eq "$(gateway_pools_json --live | jq 'has("owner_file_back")')" false || { echo "applied pools carried it"; _gw_teardown; return 1; }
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

# A SANDBOXED STEP'S PROFILE ON CLAUDE WITH NO `via: gateway` IS NAMED WITH THE FILE THAT HOLDS THE FIX (b320 a2): its step's launch in the
# sandbox is refused once the pools apply (lib/run.sh _run_box_login_refuse), before anything moves, so the apply stops here, and the line
# says which pipeline uses the profile and which file to add `via: gateway` to. The launch itself is left as it is: it never reaches the
# gateway with a bare id, and it could not take a pooled one either, since its profile has no route.
test_gateway_pools_check_names_the_file_of_a_profile_a_sandboxed_step_uses_without_via_gateway() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  local d; d="$(_gw_ws alpha hustle "profiles:
  sbx: { runtime: claude, model: claude-opus-5-5 }")"
  mkdir -p "$d/.cel/pipelines"
  printf '%s\n' 'pipeline: alpha' 'version: 1' 'steps:' '  - id: implement' '    kind: agent' '    lifespan: one-time' '    profile: sbx' \
    '    runs_on:' '      sandbox: daytona' >"$d/.cel/pipelines/alpha.yaml"
  _gw_two_pools
  _gw_pools_check
  assert_contains "$POOLS_OUT" "profile sbx runs claude on the box's own login (no via: gateway), and alpha uses it (a step of pipeline alpha) - once pools apply its launches are refused; add via: gateway to profile sbx in $d/workspace.yaml" \
    || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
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
  assert_contains "$POOLS_OUT" "workspace.alpha.profiles.gcl: profile gcl runs claude on the box's own login (no via: gateway), and alpha uses it (role_profiles.orchestrator) - once pools apply its launches are refused; add via: gateway to profile gcl in $d/workspace.yaml - stops --apply until fixed" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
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
  assert_eq "$(cmd_gateway pools --json 2>/dev/null | jq -c '[.faults[].field] | sort')" '["workspace.alpha","workspace.alpha.review.pool"]'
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

# A workspace whose settings are the wrong shape, or cannot be produced at all, cannot be checked: the unbilled look
# returns 1 with its reason on stderr. A zero for a look that failed would read as clean.
test_gateway_unbilled_check_says_why_it_could_not_look_for_a_wrong_shape_and_for_no_settings() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local d; d="$(_gw_ws alpha hustle)"
  sed -i 's/^    gate: bun test$/    gate: bun test\n    role_profiles: oops/' "$d/workspace.yaml"
  local rc=0 why
  why="$(_gateway_claude_profile_unbilled alpha "$d" 2>&1 >/dev/null)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$why" "could not be checked for Claude billing" || { _gw_teardown; return 1; }
  rc=0
  why="$(_gateway_claude_profile_unbilled alpha "$T/no-such-workspace" 2>&1 >/dev/null)" || rc=$?
  assert_eq "$rc" 1 || { _gw_teardown; return 1; }
  assert_contains "$why" "its settings cannot be merged" || { _gw_teardown; return 1; }
  _gw_teardown
}

# --- pools: a sign-in reading that fails is said, never read as "none" (b255) -------------------------------
#
# The sign-in reading answers per claude account: ok, needs_login, not_read (no reading has ever been taken for it: a new
# box or a new account - not a failure) or unknown (the reading failed for it). An unknown account is not usable on that
# ground: --check and --json name it, and a pool whose accounts are all dead or unknown refuses the apply.

# The reading file the sign-in reading keeps for one vault credential, by its file name.
_gw_reading_path() { # <auth file name> -> the cache file its reading is kept in
  . "$CEL_ROOT/lib/quota.sh"
  local p a l f
  while IFS=$'\t' read -r p a l f; do
    [ "${f##*/}" = "$1" ] && { _sub_cache_file "$p" "$a" "${f##*/}"; return 0; }
  done < <(_cpa_accounts)
  return 1
}

test_a_failing_sign_in_reading_is_said_and_its_account_is_not_usable() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  default_pool: personal
  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO] }
  workspace_pools:
    alpha: work"
  local f; f="$(_gw_reading_path claude-c0ffee11-seat-one@example.com.json)" || { echo "no reading path"; _gw_teardown; return 1; }
  mkdir -p "${f%/*}"; printf '{"provider": "claude", "acc' >"$f"
  local js out rc=0
  js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, [.faults[].field]]' <<<"$js")" '[false,["gateway.pools.work"]]' || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '.faults[0].line' <<<"$js")" "sign-in could not be read" || { _gw_teardown; return 1; }
  assert_eq "$(jq -c --arg a "$SEAT1" '[.accounts[] | select(.id == $a) | [.usable, .sign_in.state]]' <<<"$js")" '[[false,"unknown"]]' || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '[.warnings[] | select(.field == "gateway.sign_in") | .line] | join(" ")' <<<"$js")" "$SEAT1" || { _gw_teardown; return 1; }
  _gw_pools_check
  assert_eq "$POOLS_RC" 1 || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  assert_contains "$POOLS_OUT" "sign-in could not be read" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a pool with no account known to be usable was applied"; _gw_teardown; return 1; }
  assert_contains "$out" "try again" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_contains "$out" "cel quota --refresh" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "a refused apply wrote the applied file"; _gw_teardown; return 1; }
  _gw_teardown
}

# A pool with one known good account still applies, beside an account whose sign-in cannot be read.
test_a_pool_with_one_known_good_account_still_applies_beside_one_whose_sign_in_cannot_be_read() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  default_pool: work
  pools:
    work: { accounts: [$SEAT1, $SOLO] }
    personal: { accounts: [$SEAT2] }
  workspace_pools:
    alpha: work"
  local f; f="$(_gw_reading_path claude-c0ffee11-seat-one@example.com.json)" || { echo "no reading path"; _gw_teardown; return 1; }
  mkdir -p "${f%/*}"; printf 'not json' >"$f"
  local js out rc=0
  js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, (.faults | length)]' <<<"$js")" '[true,0]' || { _gw_teardown; return 1; }
  assert_eq "$(jq -c --arg a "$SEAT1" --arg s "$SOLO" '[(.accounts[] | select(.id == $a) | .usable), (.accounts[] | select(.id == $s) | .usable)]' <<<"$js")" '[false,true]' || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '[.warnings[] | select(.field == "gateway.sign_in") | .line] | join(" ")' <<<"$js")" "$SEAT1" || { _gw_teardown; return 1; }
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  [ -e "$(gateway_pools_applied_file)" ] || { echo "the pool with a known good account was not applied"; _gw_teardown; return 1; }
  _gw_teardown
}

# The reading cannot be made at all (the cache is not a directory): every claude account it would count is unknown.
test_a_sign_in_reading_that_cannot_be_made_is_unknown_for_every_account_it_would_count() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_email_seat_one
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  default_pool: work
  pools:
    work: { accounts: [$SEAT1, $SOLO] }
    personal: { accounts: [$SEAT2] }
  workspace_pools:
    alpha: work"
  local d; d="$(. "$CEL_ROOT/lib/quota.sh"; _sub_cache_dir)"
  # the setup's own reads may have made the folder already
  mkdir -p "${d%/*}"; [ ! -e "$d" ] || mv "$d" "$d.before"; : >"$d"
  local js
  js="$(cmd_gateway pools --json)"
  # a cache that is not a folder also breaks the yaml reads (the registry says so too): the sign-in fault is among the faults
  assert_eq "$(jq -c '.ok' <<<"$js")" 'false' || { _gw_teardown; return 1; }
  assert_contains "$(jq -c '[.faults[].field]' <<<"$js")" "gateway.pools.work" || { _gw_teardown; return 1; }
  assert_eq "$(jq -c '[.accounts[] | select(.provider == "claude" and .disabled == false) | [.id, .usable, .sign_in.state]] | sort' <<<"$js")" \
    "$(jq -nc --arg a "$SEAT1" --arg s "$SOLO" '[[$a,false,"unknown"],[$s,false,"unknown"]] | sort')" || { _gw_teardown; return 1; }
  assert_contains "$(jq -r '[.warnings[] | select(.field == "gateway.sign_in") | .line] | join(" ")' <<<"$js")" "$SOLO" || { _gw_teardown; return 1; }
  _gw_pools_check
  assert_contains "$POOLS_OUT" "could not be read" || { printf '%s\n' "$POOLS_OUT"; _gw_teardown; return 1; }
  _gw_teardown
}

# TWO SIGN-INS WITH ONE EMAIL HAVE TWO SIGN-IN READINGS (b256). One person in two organisations is two
# vault files that share an email and carry no uuid. Their readings were kept under the email, so one
# sign-in read the other's: the dead login could pass as usable, and the good one could be refused.
test_the_pools_sign_in_is_per_file_when_two_sign_ins_share_an_email() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  local d; d="$(gateway_auth_dir)"; mkdir -p "$d"; chmod 700 "$d"
  printf '{"type":"claude","access_token":"%s","email":"ana@alpha.test"}\n' "$GW_FIXTURE_SECRET" >"$d/claude-aaaa1111-ana@alpha.test.json"
  printf '{"type":"claude","access_token":"%s","email":"ana@alpha.test"}\n' "$GW_FIXTURE_SECRET" >"$d/claude-bbbb2222-ana@alpha.test.json"
  chmod 600 "$d"/*.json
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  # the gateway id of a file with no uuid is its organisation's hash: aaaa11 and bbbb22
  _gw_pools_config "  default_pool: work
  pools:
    work: { accounts: [aaaa11, bbbb22] }
  workspace_pools:
    alpha: work"
  local f1 f2 r
  r="$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)"
  f1="$(_gw_reading_path claude-aaaa1111-ana@alpha.test.json)" || { echo "no reading path for the dead sign-in"; _gw_teardown; return 1; }
  f2="$(_gw_reading_path claude-bbbb2222-ana@alpha.test.json)" || { echo "no reading path for the good sign-in"; _gw_teardown; return 1; }
  mkdir -p "${f1%/*}"
  jq -nc '{provider: "claude", account: "ana@alpha.test", label: "ana@alpha.test", source: "cliproxy", windows: [],
    extra: {state: "needs_login", reason: "needs login: cel gateway login claude"}}' > "$f1"
  jq -nc --arg r "$r" '{provider: "claude", account: "ana@alpha.test", label: "ana@alpha.test", source: "cliproxy",
    windows: [{name: "5h", scope: null, used_pct: 16, resets_at: $r}], extra: {state: "enabled", reason: ""}}' > "$f2"
  local js; js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.accounts[] | select(.id == "aaaa11") | [.sign_in.state, .usable]]' <<<"$js")" '[["needs_login",false]]' || { _gw_teardown; return 1; }
  assert_eq "$(jq -c '[.accounts[] | select(.id == "bbbb22") | [.sign_in.state, .usable]]' <<<"$js")" '[["ok",true]]' || { _gw_teardown; return 1; }
  _gw_teardown
}

# A new account, never read, is not a failure: no fault, no warning, usable as its credential says, and the apply goes through.
test_a_new_account_never_read_is_not_a_fault_and_the_apply_goes_through() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_door_bin_stub
  _gw_ws alpha hustle >/dev/null
  _gw_pools_config "  default_pool: personal
  pools:
    work: { accounts: [$SEAT1] }
    personal: { accounts: [$SOLO, $SEAT2] }
  workspace_pools:
    alpha: work"
  local js
  js="$(cmd_gateway pools --json)"
  assert_eq "$(jq -c '[.ok, (.faults | length), (.warnings | map(select(.field == "gateway.sign_in")) | length)]' <<<"$js")" '[true,0,0]' || { _gw_teardown; return 1; }
  assert_eq "$(jq -c --arg a "$SEAT1" '[.accounts[] | select(.id == $a) | [.usable, .sign_in.state]]' <<<"$js")" '[[true,"not_read"]]' || { _gw_teardown; return 1; }
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "apply refused a new account that was never read"; _gw_teardown; return 1; }
  _gw_teardown
}
