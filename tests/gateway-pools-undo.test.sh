# shellcheck shell=bash
# `cel gateway pools --undo` (b308): one command puts each claude account's prefix back to what it had before the apply,
# names what it cannot tell, says first what it will change, finishes a run that was cut short, and names the agents that
# must be restarted, core first, each with its line. A re-apply keeps the first prefixes. The fixtures and stubs are in
# tests/lib/gateway-helpers.sh.
source "$CEL_ROOT/tests/lib/gateway-helpers.sh"

F1="claude-c0ffee11-seat-one@example.com.json"
F2="claude-c0ffee11-seat-two@example.com.json"
F3="claude-d00d0001-solo@example.com.json"

# The box with the seats and two pools, applied. Prints nothing; rc 1 when the apply fails.
_gu_setup() {
  _gw_setup
  export CLAUDE_CONFIG_DIR="$T/claude"
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  _gw_door_bin_stub
}
_gu_apply() { local out; out="$(cmd_gateway pools --apply 2>&1)" || { printf "%s\n" "$out"; return 1; }; } # its words, when it fails
# His settings file as the apply left it: a model line on the pool, with a token that no output may print (b322).
_gu_owner_pooled() {
  mkdir -p "$CLAUDE_CONFIG_DIR"
  printf '{"model":"work/claude-opus-5-6","env":{"ANTHROPIC_BASE_URL":"%s","ANTHROPIC_AUTH_TOKEN":"%s","ANTHROPIC_DEFAULT_OPUS_MODEL":"work/claude-opus-5-6"}}\n' \
    "$(gateway_url)" "$GW_FIXTURE_SECRET" >"$CLAUDE_CONFIG_DIR/settings.json"
}
_gu_prefix() { jq -r '.prefix // ""' "$(gateway_auth_dir)/$1"; }
_gu_patch_names() { # the names of the PATCHes sent since the file was emptied
  jq -sr '.[].name' "$T/curl.body" 2>/dev/null || true
}
_gu_clear_log() { : >"$T/curl.argv"; : >"$T/curl.body"; }
# A stub that fails every PATCH after the first N, so a run is cut short after N prefixes are put back.
_gu_fail_after() { # <N>
  mv "$T/bin/curl" "$T/bin/curl.stub"
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *auth-files/fields*)
    n=\$(cat "$T/patch.n" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" >"$T/patch.n"
    [ "\$n" -le $1 ] || exit 22 ;;
esac
exec "$T/bin/curl.stub" "\$@"
EOF
  chmod +x "$T/bin/curl"
}
_gu_fail_one() { # <file name>: that PATCH fails, the others go through
  mv "$T/bin/curl" "$T/bin/curl.stub"
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
case "\$*" in *"$1"*auth-files/fields*) printf '%s\n' "\$*" >>"$T/curl.argv"; exit 22 ;; esac   # the body comes before the address
exec "$T/bin/curl.stub" "\$@"
EOF
  chmod +x "$T/bin/curl"
}
_gu_unfail() { mv -f "$T/bin/curl.stub" "$T/bin/curl"; rm -f "$T/patch.n"; }

# A box agent: a live Rex receipt the way cel agent list reads it (a sleeping process holds its pid).
_gu_agent() { # <name> <runtime> <launch words json array> [gateway_model]
  local pid start s n="$1" rt="$2" rl="$3" gm="${4:-}"   # kept: `set --` below replaces the arguments
  sleep 3600 & pid=$!
  printf '%s\n' "$pid" >>"$T/pids"
  s="$(cat "/proc/$pid/stat")"; s="${s##*) }"; set -- $s; start="${20}"
  mkdir -p "$CEL_REX_STATE"
  jq -nc --arg n "$n" --arg rt "$rt" --arg ws "$T" --argjson rl "$rl" --arg gm "$gm" --argjson pid "$pid" --arg st "$start" '
    {name: $n, agent: $rt, cwd: $ws, role: "solo", workspace: $ws, product: "alpha", pane_id: ("rex/s/" + $n), backend: "rex",
     rex_session: "s", rex_block: $n, rex_scope: "session", pid: $pid, pid_start: $st, agent_status: "idle", relaunch: $rl}
    | if $gm == "" then . else .gateway_model = $gm end' >"$CEL_REX_STATE/$n.json"
}

# --- a1: one command puts the prefixes, the config and the record back -----

test_gateway_pools_undo_restores_every_prefix_and_the_config_and_removes_the_record() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" work
  local out rc=0
  out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "undo failed: $out"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" ""
  assert_eq "$(_gu_prefix "$F2")" ""
  assert_eq "$(_gu_prefix "$F3")" ""
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" false
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "the applied file is still there"; _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_undo_file)" ] || { echo "the undo record is still there"; _gw_teardown; return 1; }
  assert_contains "$out" "old names are served again"
  _gw_teardown
}

# --- b322: the owner's file after the undo: its lines are named, in the apply's shape, after the agents; nothing is written ---

# The dry run names the lines to put back and the sessions' words, and changes nothing.
test_gateway_pools_undo_dry_run_names_the_owner_file_lines_and_the_sessions() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_owner_pooled
  local out rc=0
  out="$("$CEL_ROOT/bin/cel" gateway pools --undo --dry-run 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "the dry run failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "Your Claude Code settings file ($CLAUDE_CONFIG_DIR/settings.json) names pool models" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_contains "$out" '"model": "work/claude-opus-5-6"' || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_contains "$out" '"model": "claude-opus-5-6"' || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_contains "$out" '"ANTHROPIC_DEFAULT_OPUS_MODEL": "claude-opus-5-6"' || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_contains "$out" "is started again" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  ! grep -q "$GW_FIXTURE_SECRET" <<<"$out" || { echo "a token was printed"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" work || { _gw_teardown; return 1; }
  _gw_teardown
}

# The real undo names the lines after its own words, ends 0, and leaves his file as it is.
test_gateway_pools_undo_names_the_owner_file_lines_after_the_undo_and_writes_nothing_to_his_file() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_owner_pooled
  local out rc=0 before
  before="$(cat "$CLAUDE_CONFIG_DIR/settings.json")"
  out="$("$CEL_ROOT/bin/cel" gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "undo failed: $out"; _gw_teardown; return 1; }
  assert_contains "${out%%Your Claude Code*}" "old names are served again" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_contains "$out" '"ANTHROPIC_DEFAULT_OPUS_MODEL": "claude-opus-5-6"' || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_eq "$(cat "$CLAUDE_CONFIG_DIR/settings.json")" "$before" || { _gw_teardown; return 1; }
  _gw_teardown
}

# A file that needs nothing says so in one line, and asks for no session.
test_gateway_pools_undo_says_a_file_that_needs_nothing_in_one_line() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  mkdir -p "$CLAUDE_CONFIG_DIR"
  printf '{"env":{"ANTHROPIC_BASE_URL":"%s","ANTHROPIC_DEFAULT_OPUS_MODEL":"claude-opus-5-6"}}\n' "$(gateway_url)" >"$CLAUDE_CONFIG_DIR/settings.json"
  local out
  out="$("$CEL_ROOT/bin/cel" gateway pools --undo --dry-run 2>&1)"
  assert_contains "$out" "Your Claude Code settings file ($CLAUDE_CONFIG_DIR/settings.json) needs nothing after the undo" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  ! grep -q 'is started again' <<<"$out" || { echo "a file that needs nothing names sessions"; _gw_teardown; return 1; }
  _gw_teardown
}

# An unreadable file: cel says it cannot tell, and the undo still ends 0 and has undone.
test_gateway_pools_undo_says_it_cannot_tell_about_an_unreadable_file_and_still_undoes() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  mkdir -p "$CLAUDE_CONFIG_DIR"
  # a strange name: said, with no line and no word on sessions that would wait for one
  printf '{"model":"gemini-3","env":{"ANTHROPIC_BASE_URL":"%s"}}\n' "$(gateway_url)" >"$CLAUDE_CONFIG_DIR/settings.json"
  local out rc=0
  out="$("$CEL_ROOT/bin/cel" gateway pools --undo --dry-run 2>&1)" || { echo "$out"; _gw_teardown; return 1; }
  assert_contains "$out" "cannot read the model on model" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  ! grep -q 'until the old lines are back' <<<"$out" || { echo "it speaks of lines it does not give"; _gw_teardown; return 1; }
  # two documents in one file: the JSON of the undo stays whole
  printf '{"model":"work/opus"} {}' >"$CLAUDE_CONFIG_DIR/settings.json"
  assert_eq "$("$CEL_ROOT/bin/cel" gateway pools --undo --dry-run --json | jq -r .owner_file.state)" unreadable || { _gw_teardown; return 1; }
  printf '{ not json' >"$CLAUDE_CONFIG_DIR/settings.json"
  out="$("$CEL_ROOT/bin/cel" gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "undo failed on an unreadable file: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "cel cannot tell" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_contains "$out" "old names are served again" || { printf '%s\n' "$out"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" "" || { _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_undo_file)" ] || { echo "the undo record is still there"; _gw_teardown; return 1; }
  _gw_teardown
}

# The JSON carries the same object under owner_file, and no token.
test_gateway_pools_undo_json_carries_the_owner_file_as_owner_file() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_owner_pooled
  local js rc=0
  js="$("$CEL_ROOT/bin/cel" gateway pools --undo --dry-run --json)" || rc=$?
  [ "$rc" = 0 ] || { echo "json dry run failed: $js"; _gw_teardown; return 1; }
  assert_eq "$(jq -Sc '.owner_file | [.state, .wants, .top_model, .top_after, .after.ANTHROPIC_DEFAULT_OPUS_MODEL]' <<<"$js")" \
    '["ok","lines","work/claude-opus-5-6","claude-opus-5-6","claude-opus-5-6"]' || { echo "$js"; _gw_teardown; return 1; }
  ! grep -q "$GW_FIXTURE_SECRET" <<<"$js" || { echo "a token was printed"; _gw_teardown; return 1; }
  _gw_teardown
}

# --- a2: no model, no dashboard: the door and the models endpoint are not asked ---

test_gateway_pools_undo_needs_no_model_door_or_dashboard() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_clear_log
  local rc=0
  # every model request is refused (the chat paths are not asked at all), and the door does not answer
  GW_DOOR_DOWN=1 cmd_gateway pools --undo --yes >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] || { echo "undo failed with the door down"; _gw_teardown; return 1; }
  ! grep -qE '/v1/(messages|chat|responses)' "$T/curl.argv" || { echo "undo sent a model request"; _gw_teardown; return 1; }
  ! grep -q ':8319' "$T/curl.argv" || { echo "undo asked the door"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" ""
  _gw_teardown
}

# --- the running gateway's switch (measured, claude-facts/q12): the file is not read by a running gateway, the PUT is ---

# On main there is no switch: a plain claude id is still listed after an apply, whatever the file says.
test_gateway_pools_apply_leaves_no_plain_claude_id_served_on_the_running_gateway() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  local names
  names="$(_gateway_models_json_raw | jq -r '.data[].id')"
  ! grep -qx 'claude-opus-5-5' <<<"$names" || { echo "a plain claude id is served after the apply"; _gw_teardown; return 1; }
  assert_contains "$names" "work/claude-opus-5-5"
  assert_eq "$(cat "$T/live-force")" true
  _gw_teardown
}

# The switch refused: nothing patched, nothing applied, no record left behind, rc 1.
test_gateway_pools_apply_with_a_refused_switch_patches_nothing() {
  _gu_setup
  _gu_clear_log
  local rc=0 out
  out="$(GW_SWITCH_FAIL=1 cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an apply with a refused switch reported success"; _gw_teardown; return 1; }
  [ ! -s "$T/curl.body" ] || { echo "a refused switch was followed by a PATCH"; _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] && [ ! -e "$(gateway_pools_applying_file)" ] \
    || { echo "a refused switch left a record"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" ""
  _gw_teardown
}

# The second PATCH fails: the first is put back, the switch goes back, nothing is applied.
test_gateway_pools_apply_a_failed_second_patch_puts_the_first_and_the_switch_back() {
  _gu_setup
  _gu_fail_one "$F2"
  local rc=0 out
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  _gu_unfail
  [ "$rc" != 0 ] || { echo "a failed PATCH reported success"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" ""
  assert_eq "$(cat "$T/live-force")" false
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "a failed apply wrote the applied file"; _gw_teardown; return 1; }
  _gw_teardown
}

# A gateway that takes the PUT and still lists a plain name: the apply is not called applied, and the restart is named.
test_gateway_pools_apply_a_gateway_that_still_lists_a_plain_name_is_not_called_applied() {
  _gu_setup
  local rc=0 out
  out="$(GW_PLAIN_ALWAYS=1 cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an apply the gateway still contradicts was called applied"; _gw_teardown; return 1; }
  assert_contains "$out" "NOT confirmed"
  assert_contains "$out" "a bare claude id is still served (claude-"
  assert_contains "$out" "restart"
  _gw_teardown
}

# The undo: the same three.
test_gateway_pools_undo_with_a_refused_switch_patches_nothing() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_clear_log
  local rc=0
  GW_SWITCH_FAIL=1 cmd_gateway pools --undo --yes >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "an undo with a refused switch reported success"; _gw_teardown; return 1; }
  [ ! -s "$T/curl.body" ] || { echo "a refused switch was followed by a PATCH"; _gw_teardown; return 1; }
  [ -e "$(gateway_pools_undo_file)" ] || { echo "a refused switch lost the undo record"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_pools_undo_a_failed_second_patch_keeps_the_first_and_the_switch_off_and_a_second_run_finishes() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_fail_one "$F2"
  local rc=0
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || rc=$?
  _gu_unfail
  [ "$rc" != 0 ] || { echo "a failed PATCH reported success"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" ""
  assert_eq "$(cat "$T/live-force")" false
  [ -e "$(gateway_pools_undo_file)" ] || { echo "the cut undo kept no record"; _gw_teardown; return 1; }
  rc=0; cmd_gateway pools --undo --yes >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] || { echo "the second run did not finish"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F2")" ""
  [ ! -e "$(gateway_pools_undo_file)" ] || { echo "the finished undo kept its record"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_pools_undo_a_gateway_that_still_lists_a_pool_name_is_not_called_undone() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  local rc=0 out
  out="$(GW_STALE_NAMES="work personal" cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  # the switch took effect, but the gateway still serves the pool names the accounts have left: the look does not pass
  [ "$rc" != 0 ] || { echo "an undo the gateway contradicts was called undone"; _gw_teardown; return 1; }
  assert_contains "$out" "NOT confirmed"
  [ -e "$(gateway_pools_undo_file)" ] || { echo "the unconfirmed undo lost its record"; _gw_teardown; return 1; }
  _gw_teardown
}

# An undo after an apply cut off between the switch and the last PATCH: the record is the apply's own (pools-applying.json).
test_gateway_pools_undo_after_an_apply_cut_between_the_switch_and_the_last_patch_finishes_it() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  mv "$(gateway_pools_applied_file)" "$(gateway_pools_applying_file)"
  jq '.prefix = ""' "$(gateway_auth_dir)/$F2" >"$T/f2.tmp" && mv "$T/f2.tmp" "$(gateway_auth_dir)/$F2"
  local rc=0
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] || { echo "the undo of a cut apply did not finish"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" ""
  assert_eq "$(_gu_prefix "$F3")" ""
  assert_eq "$(cat "$T/live-force")" false
  [ ! -e "$(gateway_pools_applying_file)" ] || { echo "the cut apply's record is still there"; _gw_teardown; return 1; }
  _gw_teardown
}

# --- a3: a dry run says what changes and changes nothing; a refused question changes nothing ---

test_gateway_pools_undo_dry_run_says_what_it_changes_and_changes_nothing() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  local before; before="$(sha256sum <"$(gateway_config_file)")"
  _gu_clear_log
  local out rc=0
  out="$(cmd_gateway pools --undo --dry-run 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "dry run failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "claude $SEAT1: prefix work -> -"
  assert_contains "$out" "dry run: nothing was changed"
  [ ! -s "$T/curl.body" ] || { echo "the dry run sent a PATCH"; _gw_teardown; return 1; }
  [ -e "$(gateway_pools_applied_file)" ] || { echo "the dry run took the record away"; _gw_teardown; return 1; }
  assert_eq "$(sha256sum <"$(gateway_config_file)")" "$before"
  assert_eq "$(_gu_prefix "$F1")" work
  _gw_teardown
}

test_gateway_pools_undo_refused_question_changes_nothing() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_clear_log
  local rc=0 out
  out="$(cmd_gateway pools --undo 2>&1 </dev/null)" || rc=$?
  [ "$rc" != 0 ] || { echo "an undo with no confirmation was applied"; _gw_teardown; return 1; }
  [ ! -s "$T/curl.body" ] || { echo "a refused undo sent a PATCH"; _gw_teardown; return 1; }
  [ -e "$(gateway_pools_applied_file)" ] || { echo "a refused undo took the record away"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" work
  _gw_teardown
}

# a3: cut short after the first prefix is back: the second run finishes. Named failures do not stop the others.
test_gateway_pools_undo_a_failed_patch_is_named_the_others_go_on_and_a_second_run_finishes() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_clear_log
  _gu_fail_one "$F2"
  local rc=0 out
  out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a failed PATCH reported success"; _gw_teardown; return 1; }
  assert_contains "$out" "claude $SEAT2: management PATCH failed"
  assert_eq "$(_gu_prefix "$F1")" ""
  assert_eq "$(_gu_prefix "$F3")" ""
  assert_eq "$(_gu_prefix "$F2")" work
  [ -e "$(gateway_pools_undo_file)" ] || { echo "the unfinished undo kept no record"; _gu_unfail; _gw_teardown; return 1; }
  _gu_unfail
  rc=0; out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "the second run did not finish: $out"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F2")" ""
  [ ! -e "$(gateway_pools_undo_file)" ] || { echo "the finished undo kept its record"; _gw_teardown; return 1; }
  _gw_teardown
}

# a3: cut short after the first prefix (the rename is done, the config is not): what is served, then the second run.
test_gateway_pools_undo_cut_after_the_first_prefix_is_finished_by_a_second_run() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_fail_after 1
  local rc=0
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "a cut run reported success"; _gu_unfail; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" ""
  assert_eq "$(_gu_prefix "$F2")" work
  _gu_unfail
  rc=0; cmd_gateway pools --undo --yes >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] || { echo "the second run did not finish"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F2")" ""
  _gw_teardown
}

# a3: cut after the rename and before the config is written: the applied file is gone, the config still forces the
# prefixes, and the second run writes the config and finishes.
test_gateway_pools_undo_cut_after_the_rename_is_finished_by_a_second_run() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  mv "$(gateway_pools_applied_file)" "$(gateway_pools_undo_file)"
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" true
  local rc=0
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] || { echo "the second run did not finish"; _gw_teardown; return 1; }
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" false
  assert_eq "$(_gu_prefix "$F1")" ""
  [ ! -e "$(gateway_pools_undo_file)" ] || { echo "the finished undo kept its record"; _gw_teardown; return 1; }
  _gw_teardown
}

# An undo run again after one that ended is no fault: it says that there is nothing to undo, and changes nothing.
test_gateway_pools_undo_run_again_after_it_ended_says_there_is_nothing_to_undo() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || { echo "the undo failed"; _gw_teardown; return 1; }
  _gu_clear_log
  local rc=0 out
  out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "an undo with nothing to undo is a fault: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "nothing to undo" || { _gw_teardown; return 1; }
  [ ! -s "$T/curl.body" ] || { echo "it sent a change"; _gw_teardown; return 1; }
  # an account in a pool, or the switch on, with no record, is still said as a lost record
  _gu_set_prefix "$F1" work
  rc=0; out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an account in a pool with no record was called nothing to undo"; _gw_teardown; return 1; }
  assert_contains "$out" "no record of an apply" || { _gw_teardown; return 1; }
  _gw_teardown
}

# a3: a record that is missing, or cannot be read, is said, changes nothing, and says what to do by hand.
test_gateway_pools_undo_a_missing_record_changes_nothing_and_says_so() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  rm -f "$(gateway_pools_applied_file)"
  _gu_clear_log
  local rc=0 out
  out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an undo with no record reported success"; _gw_teardown; return 1; }
  assert_contains "$out" "no record of an apply"
  assert_contains "$out" "by hand"
  [ ! -s "$T/curl.body" ] || { echo "an undo with no record sent a PATCH"; _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_pools_undo_an_unreadable_record_changes_nothing_and_says_so() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  printf 'not json\n' >"$(gateway_pools_applied_file)"
  _gu_clear_log
  local rc=0 out
  out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an unreadable record reported success"; _gw_teardown; return 1; }
  assert_contains "$out" "cannot be read"
  assert_contains "$out" "by hand"
  [ -e "$(gateway_pools_applied_file)" ] || { echo "an unreadable record was renamed"; _gw_teardown; return 1; }
  [ ! -s "$T/curl.body" ] || { echo "an unreadable record sent a PATCH"; _gw_teardown; return 1; }
  _gw_teardown
}

# a3: an account changed since the apply, one added since and one gone are named and left alone; the rest are put back.
test_gateway_pools_undo_names_a_changed_an_added_and_a_gone_account_and_guesses_nothing() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  jq '.prefix = "elsewhere"' "$(gateway_auth_dir)/$F1" >"$T/f1.tmp" && mv "$T/f1.tmp" "$(gateway_auth_dir)/$F1"
  printf '{"type":"claude","access_token":"x","account_uuid":"uuid-new","organization_uuid":"org-new"}\n' \
    >"$(gateway_auth_dir)/claude-feedface-new@example.com.json"
  rm -f "$(gateway_auth_dir)/$F3"
  _gu_clear_log
  local rc=0 out
  out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "undo failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "claude $SEAT1: changed since the apply"
  assert_contains "$out" "left alone"
  assert_eq "$(_gu_patch_names)" "$F2"
  assert_eq "$(_gu_prefix "$F1")" elsewhere
  _gw_teardown
}

# --- b309 a4: what is served, read once, for cel doctor and the Accounts page ---

# A plain claude name served while the pools are applied: the served fact names it, and doctor's line names it with the mend.
test_gateway_served_fact_and_doctor_name_a_plain_claude_name_served_on_applied_pools() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  local sv line
  sv="$(GW_PLAIN_ALWAYS=1 gateway_served_json)"
  assert_eq "$(jq -r .state <<<"$sv")" plain
  assert_contains "$(jq -r '.plain | join(" ")' <<<"$sv")" "claude-opus-5-5"
  line="$(GW_PLAIN_ALWAYS=1 gateway_pools_doctor_line)"
  assert_contains "$line" "claude-opus-5-5"
  assert_contains "$line" "cel gateway pools --apply"
  _gw_teardown
}

# No plain name served: the fact is ok and doctor says nothing about it.
test_gateway_served_fact_is_ok_and_quiet_when_no_plain_name_is_served() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  assert_eq "$(jq -r .state <<<"$(gateway_served_json)")" ok
  ! grep -q 'still serves' <<<"$(gateway_pools_doctor_line)" || { echo "doctor names a plain name that is not served"; _gw_teardown; return 1; }
  _gw_teardown
}

# A gateway that does not answer is "not known": never fine, never broken pools.
test_gateway_served_fact_is_unknown_when_the_gateway_does_not_answer() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  assert_eq "$(jq -r .state <<<"$(GW_MODELS_DOWN=1 gateway_served_json)")" unknown
  local line; line="$(GW_MODELS_DOWN=1 gateway_pools_doctor_line)"
  assert_contains "$line" "not known"
  ! grep -q 'still serves' <<<"$line" || { echo "an unanswering gateway is said to serve plain names"; _gw_teardown; return 1; }
  _gw_teardown
}

# The Accounts feed's JSON carries the fact, from the same read the status already makes.
test_gateway_pools_json_carries_the_served_fact_and_a_cut_apply() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  assert_eq "$(GW_PLAIN_ALWAYS=1 cmd_gateway pools --json | jq -r .served.state)" plain
  : >"$(gateway_pools_applying_file)"
  assert_eq "$(cmd_gateway pools --json | jq -r .applying_cut)" true
  rm -f "$(gateway_pools_applying_file)"
  _gw_teardown
}

# A cut apply's record: doctor says the apply was cut off and names the undo.
test_gateway_pools_doctor_says_a_cut_apply_and_names_the_undo() {
  _gu_setup
  : >"$(gateway_pools_applying_file)"
  local line; line="$(gateway_pools_doctor_line)"
  assert_contains "$line" "an apply was cut off"
  assert_contains "$line" "cel gateway pools --undo"
  _gw_teardown
}

# b309 item 3: the door is brought up before any account moves; a door that does not answer changes nothing.
test_gateway_pools_apply_with_a_door_that_does_not_answer_moves_nothing() {
  _gu_setup
  _gu_clear_log
  local rc=0
  GW_DOOR_DOWN=1 cmd_gateway pools --apply >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || { echo "an apply with a door that does not answer was applied"; _gw_teardown; return 1; }
  [ ! -s "$T/curl.body" ] || { echo "a door that does not answer was followed by a PATCH"; _gw_teardown; return 1; }
  [ ! -e "$T/live-force" ] || [ "$(cat "$T/live-force")" = false ] || { echo "the switch was touched"; _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_applying_file)" ] || { echo "the record was left behind"; _gw_teardown; return 1; }
  _gw_teardown
}

# --- a3 across the apply: a re-apply keeps the first prefixes, so the undo gives every account its first one ---

test_gateway_pools_reapply_keeps_the_first_prefix_and_the_undo_restores_it() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  # move seat two from work to personal and apply again: its prefix was work, its first prefix is none
  _gw_pools_config "  pools:
    work: { accounts: [\"$SEAT1\"] }
    personal: { accounts: [\"$SOLO\", \"$SEAT2\"] }
  default_pool: work
  default_overflow: personal"
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "re-apply failed"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F2")" personal
  assert_eq "$(jq -r --arg id "$SEAT2" '.accounts[] | select(.id == $id) | .prefix_before' "$(gateway_pools_applied_file)")" ""
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || { echo "undo failed"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F2")" ""
  assert_eq "$(_gu_prefix "$F1")" ""
  assert_eq "$(_gu_prefix "$F3")" ""
  _gw_teardown
}

# --- the apply refuses while an undo is in progress, and the pools json says so ---

test_gateway_pools_apply_refuses_while_an_undo_is_in_progress() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  mv "$(gateway_pools_applied_file)" "$(gateway_pools_undo_file)"
  local rc=0 out
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "an apply during an undo was applied"; _gw_teardown; return 1; }
  assert_contains "$out" "undo"
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "an apply during an undo wrote the applied file"; _gw_teardown; return 1; }
  assert_contains "$(cmd_gateway pools --json 2>/dev/null)" "an undo of the gateway pools is in progress"
  _gw_teardown
}

# --- a4: the agents to restart, core first, each with its line respelled for the pools being off ---

# A model chosen in the session is what the agent runs (tests/gateway-pools-affected.test.sh has the apply's half): the line that
# starts it on a Codex model would leave it unnamed, or take the choice back.
test_gateway_pools_undo_judges_an_agent_by_the_model_its_session_runs() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_agent switched pi '["agent","start","switched","--model","ompgw-codex/gpt-6-sol"]'
  jq -nc --arg t "$(date -u -d '+1 minute' +%Y-%m-%dT%H:%M:%S.000Z)" \
    '{type: "message", timestamp: $t, message: {role: "assistant", provider: "ompgw-claude", model: "work/claude-opus-5-5", content: []}}' >"$T/s.jsonl"
  jq -c --arg f "$T/s.jsonl" '.agent_session = {value: $f}' "$CEL_REX_STATE/switched.json" >"$T/r" && mv "$T/r" "$CEL_REX_STATE/switched.json"
  local out rc=0
  out="$(cmd_gateway pools --undo --dry-run 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "dry run failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "cel agent start switched --model ompgw-claude/claude-opus-5-5 --restart" || { _gw_teardown; return 1; }
  _gw_teardown
}

test_gateway_pools_undo_names_each_agent_to_restart_core_first_with_its_own_line() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_agent worker-claude claude '["agent","start","worker-claude","--profile","dev"]' "work/claude-opus-5-5"
  _gu_agent worker-pi pi '["agent","start","worker-pi","--profile","dev","--model","ompgw-claude/work/claude-opus-5-5"]'
  _gu_agent worker-omp omp '["agent","start","worker-omp","--profile","dev","--model","celgw/work/claude-opus-5-5"]'
  _gu_agent core claude '["agent","start","core"]' "work/claude-opus-5-5"
  local out rc=0
  out="$(cmd_gateway pools --undo --dry-run 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "dry run failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "cel agent start worker-claude --profile dev --model claude-opus-5-5 --restart"
  assert_contains "$out" "cel agent start worker-pi --profile dev --model ompgw-claude/claude-opus-5-5 --restart"
  assert_contains "$out" "cel agent start worker-omp --profile dev --model celgw/omp/claude-opus-5-5 --restart"
  local first; first="$(grep -n 'restart' <<<"$out" | head -1)"
  assert_contains "$first" "core"
  _gw_teardown
}

# Through the real command, which runs under set -e as this suite does not (tests/gateway-pools-affected.test.sh has the apply's half):
# agents judged by their launch line were left out of the undo's list there.
test_the_real_undo_command_says_what_the_function_says() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_agent worker-pi pi '["agent","start","worker-pi","--profile","dev","--model","ompgw-claude/work/claude-opus-5-5"]'
  _gu_agent worker-omp omp '["agent","start","worker-omp","--profile","dev","--model","celgw/work/claude-opus-5-5"]'
  _gu_agent worker-codex omp '["agent","start","worker-codex","--model","celgw-codex/gpt-6-sol"]'
  local out fn n rc=0
  out="$("$CEL_ROOT/bin/cel" gateway pools --undo --dry-run 2>&1)" || rc=$?
  fn="$(cmd_gateway pools --undo --dry-run 2>&1)"
  for n in worker-pi worker-omp worker-codex; do assert_contains "$out" "agent $n (workspace" || { echo "$out"; _gw_teardown; return 1; }; done
  assert_eq "$rc $(grep -c 'agent worker' <<<"$out")" "0 3" || { _gw_teardown; return 1; }
  assert_eq "$(grep 'agent worker' <<<"$out")" "$(grep 'agent worker' <<<"$fn")" || { _gw_teardown; return 1; }
  # one that is lost on the way is said, and the undo goes on
  fn="$(_gateway_rows_sessions() { head -1; }; cmd_gateway pools --undo --dry-run 2>&1)" || { echo "refused: $fn"; _gw_teardown; return 1; }
  assert_contains "$fn" "cel agent list shows 3 agents and only 1 could be looked at" || { _gw_teardown; return 1; }
  # a name that cannot be read, a jq that fails on the kept pools, a sandbox receipt that is no JSON: each is said
  fn="$(jq() { [[ "$*" != "-r .name // \"\"" ]] || return 5; command jq "$@"; }; cmd_gateway pools --undo --dry-run 2>&1)" || true
  assert_contains "$fn" "an agent of cel agent list whose name cannot be read" || { _gw_teardown; return 1; }
  fn="$(jq() { [[ "$*" != *'index($p) == null'* ]] || return 5; command jq "$@"; }; cmd_gateway pools --undo --dry-run 2>&1)" || true
  assert_contains "$fn" "agent worker-omp (workspace" || { _gw_teardown; return 1; }
  mkdir -p "$XDG_DATA_HOME/cel/sandbox/receipts"; echo '{' >"$XDG_DATA_HOME/cel/sandbox/receipts/bad-one.json"
  assert_contains "$(cmd_gateway pools --undo --dry-run 2>&1)" "sandbox receipt bad-one.json cannot be read" || { _gw_teardown; return 1; }
  _gw_teardown
}

# An agent list that cannot be read is said, never passed over as "nobody to restart".
test_gateway_pools_undo_says_that_the_agent_list_cannot_be_read() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  local out rc=0
  out="$(_gateway_box_rows() { return 1; }; cmd_gateway pools --undo --dry-run 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "dry run failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "cel agent list cannot be read, so which agents have to be restarted is not known"
  _gw_teardown
}

# The first account's PATCH fails while the others go through: they are out already, and each is put back.
test_gateway_pools_apply_a_failed_first_patch_puts_the_others_back() {
  _gu_setup
  _gu_fail_one "$F1"
  local rc=0 out
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  _gu_unfail
  [ "$rc" != 0 ] || { echo "a failed PATCH reported success"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")$(_gu_prefix "$F2")$(_gu_prefix "$F3")" ""
  assert_eq "$(cat "$T/live-force")" false
  assert_contains "$out" "every account patched is back as it was"
  [ ! -e "$(gateway_pools_applying_file)" ] || { echo "the record of the apply was left behind"; _gw_teardown; return 1; }
  _gw_teardown
}

# The accounts move at the same time: each PATCH takes a second here, and all three together take less than two.
test_gateway_pools_apply_moves_the_accounts_at_the_same_time() {
  _gu_setup
  mv "$T/bin/curl" "$T/bin/curl.stub"
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
case "\$*" in *auth-files/fields*) date +%s%N >>"$T/patch.times"; sleep 1 ;; esac
exec "$T/bin/curl.stub" "\$@"
EOF
  chmod +x "$T/bin/curl"
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  assert_eq "$(wc -l <"$T/patch.times" | tr -d ' ')" 3
  local first last; first="$(sort -n "$T/patch.times" | head -1)"; last="$(sort -n "$T/patch.times" | tail -1)"
  [ "$(( (last - first) / 1000000 ))" -lt 900 ] || { echo "the last account waited for the first: $(( (last - first) / 1000000 )) ms"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1") $(_gu_prefix "$F2") $(_gu_prefix "$F3")" "work work personal"
  _gw_teardown
}

# a4, a lane: its model is in its folder's launch-model file, not its line; the line gets the respelled --model, which a launch
# reads first, so the restart takes the id the gateway serves.
test_gateway_pools_undo_restarts_a_lane_on_its_respelled_model() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  local lane="$T/lane-one" pid start s
  mkdir -p "$lane"
  printf '{"runtime":"claude","model":"work/claude-opus-5-5"}\n' >"$lane/launch-model"
  sleep 3600 & pid=$!
  printf '%s\n' "$pid" >>"$T/pids"
  s="$(cat "/proc/$pid/stat")"; s="${s##*) }"; set -- $s; start="${20}"
  mkdir -p "$CEL_REX_STATE"
  jq -nc --arg ws "$T" --arg cwd "$lane" --argjson pid "$pid" --arg st "$start" '
    {name: "lane-one", agent: "claude", cwd: $cwd, role: "solo", workspace: $ws, product: "alpha", pane_id: "rex/s/lane-one",
     backend: "rex", rex_session: "s", rex_block: "lane-one", rex_scope: "session", pid: $pid, pid_start: $st,
     agent_status: "idle", relaunch: ["agent", "start", "lane-one", "--lane", "x"]}' >"$CEL_REX_STATE/lane-one.json"
  local out rc=0
  out="$(cmd_gateway pools --undo --dry-run 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "dry run failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "cel agent start lane-one --lane x --model claude-opus-5-5 --restart"
  _gw_teardown
}

# AN OMP OR PI AGENT ON A GATEWAY CODEX ID IS NAMED BY THE UNDO AFTER A COMPLETED APPLY, AND NOT AFTER A CUT ONE (b320 a1): its key or its
# address is the one from before, which the undo does not give back. An apply that was cut off never rewrote the model files, so it names
# nothing of that kind.
test_gateway_pools_undo_names_a_codex_agent_on_the_gateway_after_a_completed_apply_and_not_after_a_cut_one() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_agent cx-pi pi '["agent","start","cx-pi","--model","ompgw-codex/gpt-6-sol"]'
  local out rc=0 ws="${T##*/}"
  out="$(cmd_gateway pools --undo --dry-run 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "dry run failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "agent cx-pi (workspace $ws): its Codex requests may be refused from then on, since its key or its address is the one from before; restart it: cel agent start cx-pi --model ompgw-codex/gpt-6-sol --restart" \
    || { echo "$out"; _gw_teardown; return 1; }
  # the apply cut off before its last step: its record is still pools-applying.json, and pools-applied.json is not there
  mv "$(gateway_pools_applied_file)" "$(gateway_pools_applying_file)"
  out="$(cmd_gateway pools --undo --dry-run 2>&1)" || rc=$?
  assert_contains "$out" "dry run: nothing was changed" || { echo "$out"; _gw_teardown; return 1; }
  case "$out" in *"its Codex requests may be refused"*) echo "a cut apply names the Codex agent: $out"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}

# --- the guard: an agent is refused the undo as it is refused the apply ---

test_guard_refuses_the_pools_undo_to_an_agent() {
  source "$CEL_ROOT/lib/guard.sh"
  _guard_gateway_pools "cel gateway pools --undo" || { echo "--undo is not refused"; return 1; }
  _guard_gateway_pools "cel gateway pools --undo --dry-run" || { echo "--undo --dry-run is not refused"; return 1; }
  return 0
}

# b309 a1 (the lead's ruling): the list the owner sees before he presses says the window in one sentence, in the dry run's text and
# in its JSON (the dashboard's dialog reads the same JSON). The switch is on before any account moves; no account is switched off.
test_gateway_apply_dry_run_says_the_window_in_one_sentence_text_and_json() {
  _gu_setup
  local out js
  out="$(cmd_gateway pools --apply --dry-run 2>&1)" || { echo "dry run failed: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "From the first account moved, the running gateway serves no plain claude name and no name of another pool"
  assert_contains "$out" "15 seconds at most in all"
  js="$(cmd_gateway pools --apply --dry-run --json 2>/dev/null)"
  assert_contains "$(jq -r '.affected.window' <<<"$js")" "15 seconds at most in all"
  _gw_teardown
}

# --- b309: one lock for an apply and an undo; a cut apply is finished by a second apply; the first prefixes survive it ---

# The lock an apply or an undo holds (lib/gateway.sh gateway_pools_lock_file): the test holds it the way a running apply does.
_gu_hold_lock() { exec 9>"$(gateway_state_dir)/pools.lock" && flock -n 9; }
_gu_drop_lock() { exec 9>&-; }
_gu_count() { cat "$1" 2>/dev/null | wc -l | tr -d ' '; }
_gu_set_prefix() { # <file name> <prefix>
  jq --arg p "$2" '.prefix = $p' "$(gateway_auth_dir)/$1" >"$T/prefix.tmp" && mv "$T/prefix.tmp" "$(gateway_auth_dir)/$1"
}
# The state a cut after the first account leaves: the apply's own record, the first account moved, the other two not.
_gu_cut_after_first() {
  _gu_apply || return 1
  mv "$(gateway_pools_applied_file)" "$(gateway_pools_applying_file)"
  _gu_set_prefix "$F2" ""
  _gu_set_prefix "$F3" ""
}
# Every PATCH waits <seconds> before the gateway answers it. Its start is noted in patch.started and its end in patch.ended.
_gu_slow_patches() { # <seconds>
  mv "$T/bin/curl" "$T/bin/curl.stub"
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
case "\$*" in *auth-files/fields*) echo started >>"$T/patch.started"; sleep $1; echo ended >>"$T/patch.ended" ;; esac
exec "$T/bin/curl.stub" "\$@"
EOF
  chmod +x "$T/bin/curl"
  rm -f "$T/patch.started" "$T/patch.ended"
}
_gu_wait_started() { # waits (up to 10 s) for the first PATCH to start
  local i=0
  while [ ! -s "$T/patch.started" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ -s "$T/patch.started" ]
}
_gu_wait_patches_ended() { # <count>: waits (up to 10 s) until that many PATCHes have ended
  local i=0
  while [ "$(_gu_count "$T/patch.ended")" != "$1" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ "$(_gu_count "$T/patch.ended")" = "$1" ]
}
# The cut shows once the lock is free: a probe takes it at once, so this waits (up to 5 s) for the last PATCH's process to close it.
_gu_wait_cut() {
  local i=0
  until [ "$(cmd_gateway pools --json 2>/dev/null | jq -r .applying_cut)" = true ] || [ "$i" -ge 50 ]; do sleep 0.1; i=$((i + 1)); done
  [ "$(cmd_gateway pools --json 2>/dev/null | jq -r .applying_cut)" = true ]
}
# A door's pane: herdr answers the pane split and runs the command given to pane run in the background, as a pane's own shell does
# (it inherits this process's descriptors); the pid of that command is noted in door.pid.
_gu_door_pane() {
  cat >"$T/bin/herdr-door" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "workspace list") printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w-box","label":"cel services"}]}}' ;;
  "pane list") printf '%s\n' '{"result":{"panes":[{"pane_id":"p-box"}]}}' ;;
  "pane split") printf '%s\n' '{"result":{"pane_id":"p-door"}}' ;;
  "pane run") bash -c "\${@: -1}" >/dev/null 2>&1 & echo \$! >"$T/door.pid" ;;
esac
exit 0
EOF
  chmod +x "$T/bin/herdr-door"
  # lib/services.sh reads its herdr once, when it is sourced: the variable is set here, and the test puts it back
  _SERVICES_HERDR="$T/bin/herdr-door"
  # the door's port is a fixture port: the box's own door may hold 8319
  _gw_pools_config "  door_port: 18319
  pools:
    work: { accounts: [\"$SEAT1\", \"$SEAT2\"] }
    personal: { accounts: [\"$SOLO\"] }
  default_pool: work"
}
# A runtime with the door: its probe answers the usage line, and any other start stays up (a door outlives the apply that starts it).
_gu_door_outlives() {
  cat >"$T/bin/cel-door" <<'EOS'
#!/usr/bin/env bash
[ "${1:-}" = gateway-door ] && [ "${2:-}" = --probe ] && { echo "usage: cel gateway-door" >&2; exit 2; }
exec sleep 300
EOS
  chmod +x "$T/bin/cel-door"
  CEL_TEST_DOOR_BIN="$T/bin/cel-door"; export CEL_TEST_DOOR_BIN
}

# A second apply from a cut one (cut after the first account): it is allowed, says it finishes the cut apply, and the undo that
# follows gives every account its FIRST prefix (none), not the prefix the cut apply had already moved it to.
test_gateway_pools_second_apply_finishes_a_cut_apply_and_the_undo_gives_the_first_prefixes() {
  _gu_setup
  _gu_cut_after_first || { echo "the cut state could not be made"; _gw_teardown; return 1; }
  local rc=0 out
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "a second apply from a cut one was refused: $out"; _gw_teardown; return 1; }
  case "$out" in *"finishes an apply that was cut off"*) ;; *) echo "it does not say it finishes the cut apply: $out"; _gw_teardown; return 1 ;; esac
  assert_eq "$(_gu_prefix "$F1")" work || { _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F2")" work || { _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F3")" personal || { _gw_teardown; return 1; }
  { [ -e "$(gateway_pools_applied_file)" ] && [ ! -e "$(gateway_pools_applying_file)" ]; } || { echo "the finished apply left the wrong records"; _gw_teardown; return 1; }
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || { echo "the undo failed"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" "" || { _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F2")" "" || { _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F3")" "" || { _gw_teardown; return 1; }
  _gw_teardown
}

# The same after a re-apply over applied pools was cut. The cut re-apply moved an account (G) that the first apply never saw: its
# first prefix (work) is in the cut record only, so a second apply that read the applied record alone would write its current prefix
# (personal) down as the first one, and the undo would leave G on personal.
test_gateway_pools_second_apply_after_a_cut_re_apply_keeps_the_first_prefix_of_an_account_the_first_apply_never_saw() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  local gf="claude-feedface-new@example.com.json" gid rc=0 out
  gid="$(_gw_acct_id uuid-new)"
  printf '{"type":"claude","access_token":"fixture-g","account_uuid":"uuid-new","organization_uuid":"org-new","prefix":"work"}\n' >"$(gateway_auth_dir)/$gf"
  _gw_pools_config "  door_port: 18319
  pools:
    work: { accounts: [\"$SEAT1\", \"$SEAT2\"] }
    personal: { accounts: [\"$SOLO\", \"$gid\"] }
  default_pool: work
  default_overflow: personal"
  jq --arg id "$gid" --arg pool personal '.accounts += [{id: $id, pool: $pool, prefix_before: "work"}]' \
    "$(gateway_pools_applied_file)" >"$(gateway_pools_applying_file)"
  _gu_set_prefix "$gf" personal
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "the second apply was refused: $out"; _gw_teardown; return 1; }
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || { echo "the undo failed"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$gf")" work || { _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" "" || { _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F3")" "" || { _gw_teardown; return 1; }
  _gw_teardown
}

# --- a run that fails removes no record but its own, and says what state it leaves (the review of #966) ---

# The way back after a second apply that failed: the record is still there, the switch is still on, and the undo gives every account
# its first prefix.
_gu_cut_still_undoes() { # <what failed, for the message>
  [ -e "$(gateway_pools_applying_file)" ] || { echo "$1: the record of the first prefixes is gone"; return 1; }
  [ "$(cat "$T/live-force")" = true ] || { echo "$1: the switch is off with an account moved"; return 1; }
  assert_eq "$(_gu_prefix "$F1")" work || return 1
  cmp -s "$(gateway_pools_applying_file)" "$T/record.before" || { echo "$1: the cut apply's record was changed"; return 1; }
  cmd_gateway pools --undo --yes >"$T/undo.out" 2>&1 || { echo "$1: the undo failed: $(cat "$T/undo.out")"; return 1; }
  assert_eq "$(_gu_prefix "$F1")$(_gu_prefix "$F2")$(_gu_prefix "$F3")" "" || return 1
  assert_eq "$(cat "$T/live-force")" false || return 1
}
test_gateway_pools_a_second_apply_that_fails_at_the_door_the_switch_or_a_patch_leaves_the_cut_one_undoable() {
  local how rc out
  for how in door switch patch; do
    _gu_setup
    _gu_cut_after_first || { echo "the cut state could not be made"; _gw_teardown; return 1; }
    cp "$(gateway_pools_applying_file)" "$T/record.before"
    rc=0
    case "$how" in
      door) out="$(GW_DOOR_DOWN=1 cmd_gateway pools --apply 2>&1)" || rc=$? ;;
      switch) out="$(GW_SWITCH_FAIL=1 cmd_gateway pools --apply 2>&1)" || rc=$? ;;
      patch) _gu_fail_one "$F2"; out="$(cmd_gateway pools --apply 2>&1)" || rc=$?; _gu_unfail ;;
    esac
    [ "$rc" != 0 ] || { echo "$how: a failed second apply reported success"; _gw_teardown; return 1; }
    assert_contains "$out" "the apply stays cut off, as it was before this run, until it is finished (apply again) or undone" || { _gw_teardown; return 1; }
    _gu_cut_still_undoes "$how" || { _gw_teardown; return 1; }
    _gw_teardown
  done
}

# A curl that carries out the first <n> requests to the <address> and then fails as a timeout does (28): the gateway did it, cel cannot know.
_gu_carried_out_but_failed() { # <part of the address> <n>
  mv "$T/bin/curl" "$T/bin/curl.stub"
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
case "\$*" in *PUT*"$1"*|*PATCH*"$1"*)
  n=\$(cat "$T/carried.n" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" >"$T/carried.n"
  if [ "\$n" -le $2 ]; then "$T/bin/curl.stub" "\$@"; exit 28; fi ;;
esac
exec "$T/bin/curl.stub" "\$@"
EOF
  chmod +x "$T/bin/curl"
}
# After a request without an answer: all is put back, the record stays, and the undo mends what a late request did all the same.
_gu_late_is_undoable() { # <cel's words>
  assert_contains "$1" "may still be carried out: run cel gateway pools --undo" || return 1
  # cel looked and cannot know more: it says neither that nothing was applied nor that all is settled
  case "$1" in *"nothing applied"*) echo "cel says nothing was applied, which it cannot know: $1"; return 1 ;; esac
  [ -e "$(gateway_pools_applying_file)" ] || { echo "the record is gone, and a late request leaves no way back"; return 1; }
  _gu_set_prefix "$F2" work; echo true >"$T/live-force"   # what the gateway carried out after cel gave up
  cmd_gateway pools --undo --yes >"$T/undo.out" 2>&1 || { echo "the undo failed: $(cat "$T/undo.out")"; return 1; }
  assert_eq "$(_gu_prefix "$F1")$(_gu_prefix "$F2")$(_gu_prefix "$F3")|$(cat "$T/live-force")" "|false" || return 1
  [ ! -e "$(gateway_pools_applying_file)" ] && [ ! -e "$(gateway_pools_undo_file)" ] || { echo "the finished undo left a record"; return 1; }
}
# The switch goes on although its PUT looks failed: it is set back.
test_gateway_pools_apply_sets_back_a_switch_whose_put_landed_but_looked_failed() {
  _gu_setup
  _gu_carried_out_but_failed force-model-prefix 1
  local rc=0 out
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  _gu_unfail
  [ "$rc" != 0 ] || { echo "a failed switch reported success"; _gw_teardown; return 1; }
  [ "$(cat "$T/live-force")" = false ] || { echo "the switch was left on: every plain name is refused ($out)"; _gw_teardown; return 1; }
  _gu_late_is_undoable "$out" || { _gw_teardown; return 1; }
  _gw_teardown
}
# The same, and the setting back looks failed too: the record stays, so the undo it names works.
test_gateway_pools_apply_keeps_the_record_while_the_switch_is_not_known_to_be_back() {
  _gu_setup
  mv "$T/bin/curl" "$T/bin/curl.stub"
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *PUT*'"value": true'*force-model-prefix*) "$T/bin/curl.stub" "\$@"; exit 28 ;;
  *PUT*force-model-prefix*) exit 28 ;;
esac
exec "$T/bin/curl.stub" "\$@"
EOF
  chmod +x "$T/bin/curl"
  local rc=0 out
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  _gu_unfail
  [ "$rc" != 0 ] || { echo "a failed switch reported success"; _gw_teardown; return 1; }
  assert_contains "$out" "The switch may be on" || { _gw_teardown; return 1; }
  [ -e "$(gateway_pools_applying_file)" ] || { echo "the record is gone, and the undo refuses without it"; _gw_teardown; return 1; }
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || { echo "the undo failed"; _gw_teardown; return 1; }
  assert_eq "$(cat "$T/live-force")" false || { _gw_teardown; return 1; }
  _gw_teardown
}
# A PATCH the gateway carried out and then answered as failed: that account is put back too.
test_gateway_pools_apply_puts_back_an_account_whose_patch_landed_but_looked_failed() {
  _gu_setup
  _gu_carried_out_but_failed auth-files/fields 1
  local rc=0 out
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  _gu_unfail
  [ "$rc" != 0 ] || { echo "a failed PATCH reported success"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")$(_gu_prefix "$F2")$(_gu_prefix "$F3")" "" || { echo "$out"; _gw_teardown; return 1; }
  assert_eq "$(cat "$T/live-force")" false || { _gw_teardown; return 1; }
  _gu_late_is_undoable "$out" || { _gw_teardown; return 1; }
  _gw_teardown
}

# A cut apply is finished after an account was given another pool, and that run gets no answer: a late request leaves the account in a
# pool that only this run knew. Its record stays, so the undo still gives every account its first prefix.
test_gateway_pools_undo_restores_an_account_a_late_request_put_in_a_pool_only_the_finishing_run_knew() {
  _gu_setup
  _gu_cut_after_first || { echo "the cut state could not be made"; _gw_teardown; return 1; }
  jq -nc --arg a "$SEAT1" --arg b "$SEAT2" --arg c "$SOLO" '{pools: {work: [$b, $c], personal: [$a]}, default_pool: "work"}' >"$T/move.json"
  cmd_gateway pools set --file "$T/move.json" >"$T/set.out" 2>&1 || { echo "the save failed: $(cat "$T/set.out")"; _gw_teardown; return 1; }
  _gu_carried_out_but_failed auth-files/fields 1
  local rc=0 out
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  _gu_unfail
  [ "$rc" != 0 ] || { echo "a failed PATCH reported success"; _gw_teardown; return 1; }
  assert_contains "$out" "may still be carried out: run cel gateway pools --undo" || { _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" work || { echo "$out"; _gw_teardown; return 1; }
  _gu_set_prefix "$F1" personal   # the late request
  rc=0; out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "the undo did not end: $out"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")$(_gu_prefix "$F2")$(_gu_prefix "$F3")" "" || { echo "$out"; _gw_teardown; return 1; }
  _gw_teardown
}

# A re-apply that was to move an account from one pool to another, cut before that account's PATCH: it still carries the pool of the
# apply before. That is no change of the owner's: the undo gives it its first prefix, and its look passes.
test_gateway_pools_undo_restores_an_account_that_a_cut_re_apply_left_on_its_earlier_pool() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  local rc=0 out
  jq --arg id "$SEAT2" '.accounts |= map(if .id == $id then .pool = "personal" else . end)' "$(gateway_pools_applied_file)" >"$(gateway_pools_applying_file)"
  out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "the undo did not end: $out"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")$(_gu_prefix "$F2")$(_gu_prefix "$F3")" "" || { echo "$out"; _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_undo_file)" ] || { echo "the finished undo kept its record"; _gw_teardown; return 1; }
  _gw_teardown
}
# An account the owner put on another pool's name himself is left alone, and that name being served does not keep the undo open.
test_gateway_pools_undo_ends_though_an_account_it_leaves_alone_carries_a_pool_name() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_set_prefix "$F3" work
  local rc=0 out
  out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "the undo did not end: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "changed since the apply" || { _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")$(_gu_prefix "$F2")|$(_gu_prefix "$F3")" "|work" || { _gw_teardown; return 1; }
  [ ! -e "$(gateway_pools_undo_file)" ] || { echo "the finished undo kept its record"; _gw_teardown; return 1; }
  _gw_teardown
}
# The config written while an apply is cut off keeps the switch on: a gateway that starts from it serves no plain name.
test_gateway_config_written_during_a_cut_apply_keeps_the_switch_on() {
  _gu_setup
  _gu_cut_after_first || { echo "the cut state could not be made"; _gw_teardown; return 1; }
  _gateway_config_write || { echo "the config could not be written"; _gw_teardown; return 1; }
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" true || { _gw_teardown; return 1; }
  cmd_gateway pools --undo --yes >/dev/null 2>&1 || { echo "the undo failed"; _gw_teardown; return 1; }
  assert_eq "$(yq -r '.["force-model-prefix"]' "$(gateway_config_file)")" false || { _gw_teardown; return 1; }
  _gw_teardown
}

# An apply while another apply (or an undo) holds the lock is refused: nothing is changed and the running one is named.
test_gateway_pools_apply_while_another_runs_is_refused_and_changes_nothing() {
  _gu_setup
  _gu_hold_lock || { echo "the test could not hold the lock"; _gw_teardown; return 1; }
  _gu_clear_log
  local rc=0 out
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  _gu_drop_lock
  [ "$rc" != 0 ] || { echo "an apply while another runs was applied"; _gw_teardown; return 1; }
  case "$out" in *"an apply (or an undo) is running"*) ;; *) echo "the refusal does not name the run: $out"; _gw_teardown; return 1 ;; esac
  [ ! -s "$T/curl.body" ] || { echo "a refused apply sent a PATCH"; _gw_teardown; return 1; }
  { [ ! -e "$(gateway_pools_applied_file)" ] && [ ! -e "$(gateway_pools_applying_file)" ]; } || { echo "a refused apply wrote a record"; _gw_teardown; return 1; }
  _gw_teardown
}

# A LOOK AT THE LOCK IS NO APPLY THAT RUNS: the dashboard, doctor and the steward ask whether it is held, each for a moment, and an
# apply that begins in that moment goes on.
test_gateway_pools_apply_is_not_refused_for_a_look_at_the_lock() {
  _gu_setup
  mkdir -p "$(gateway_state_dir)"; : >"$(gateway_pools_lock_file)"
  flock -s "$(gateway_pools_lock_file)" sleep 0.4 &
  local look=$! rc=0 out
  sleep 0.1
  _gateway_pools_lock_take || rc=$?
  _gateway_pools_lock_release
  wait "$look" || true
  [ "$rc" = 0 ] || { echo "a look at the lock was taken for an apply that runs"; _gw_teardown; return 1; }
  _gw_teardown
}

# A SAVE ON AN APPLIED BOX APPLIES UNDER THE SAME LOCK: while another run holds it the save stays and nothing is applied; afterwards
# the same save goes through, and starts the door although it was not the apply command that asked.
test_gateway_pools_a_save_on_an_applied_box_applies_under_the_lock() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  local rc=0 out
  jq -nc --arg a "$SEAT1" --arg b "$SEAT2" --arg c "$SOLO" '{pools: {work: [$a], personal: [$b, $c]}, default_pool: "work"}' >"$T/move.json"
  _gu_hold_lock || { echo "the test could not hold the lock"; _gw_teardown; return 1; }
  _gu_clear_log
  out="$(cmd_gateway pools set --file "$T/move.json" 2>&1)" || rc=$?
  _gu_drop_lock
  [ "$rc" != 0 ] || { echo "a save applied beside a run: $out"; _gw_teardown; return 1; }
  assert_contains "$out" "an apply (or an undo) is running - nothing was applied" || { _gw_teardown; return 1; }
  [ ! -s "$T/curl.body" ] || { echo "a save beside a run sent a PATCH"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F2")" work || { _gw_teardown; return 1; }
  rc=0; out="$(cmd_gateway pools set --file "$T/move.json" 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "the save afterwards failed: $out"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F2")" personal || { _gw_teardown; return 1; }
  gateway_pools_locked && { echo "the save left the lock held"; _gw_teardown; return 1; }
  _gw_teardown
}

# An undo while an apply holds the lock is refused the same way: the applied record stays, nothing is put back.
test_gateway_pools_undo_while_an_apply_runs_is_refused_and_changes_nothing() {
  _gu_setup
  _gu_apply || { echo "apply failed"; _gw_teardown; return 1; }
  _gu_hold_lock || { echo "the test could not hold the lock"; _gw_teardown; return 1; }
  _gu_clear_log
  local rc=0 out
  out="$(cmd_gateway pools --undo --yes 2>&1)" || rc=$?
  _gu_drop_lock
  [ "$rc" != 0 ] || { echo "an undo while an apply runs was done"; _gw_teardown; return 1; }
  case "$out" in *"an apply (or an undo) is running"*) ;; *) echo "the refusal does not name the run: $out"; _gw_teardown; return 1 ;; esac
  [ ! -s "$T/curl.body" ] || { echo "a refused undo sent a PATCH"; _gw_teardown; return 1; }
  { [ -e "$(gateway_pools_applied_file)" ] && [ ! -e "$(gateway_pools_undo_file)" ]; } || { echo "a refused undo moved the record"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" work || { _gw_teardown; return 1; }
  _gw_teardown
}

# A second apply while the first one really runs (its PATCHes are slow) is refused, and the first one ends well.
test_gateway_pools_a_second_apply_while_the_first_runs_is_refused_and_the_first_ends_well() {
  _gu_setup
  _gu_slow_patches 2
  ( cmd_gateway pools --apply >"$T/first.out" 2>&1; echo "$?" >"$T/first.rc" ) &
  local first=$! before rc=0 out
  _gu_wait_started || { echo "the first apply never started a PATCH"; wait "$first"; _gw_teardown; return 1; }
  before="$(_gu_count "$T/patch.started")"
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  wait "$first" || true
  [ "$rc" != 0 ] || { echo "a second apply while the first runs was applied"; _gw_teardown; return 1; }
  case "$out" in *"an apply (or an undo) is running"*) ;; *) echo "the refusal does not name the run: $out"; _gw_teardown; return 1 ;; esac
  [ "$(_gu_count "$T/patch.started")" = "$before" ] || { echo "a refused apply sent a PATCH"; _gw_teardown; return 1; }
  [ "$(cat "$T/first.rc")" = 0 ] || { echo "the first apply did not end well: $(cat "$T/first.out")"; _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F1")" work || { _gw_teardown; return 1; }
  assert_eq "$(_gu_prefix "$F3")" personal || { _gw_teardown; return 1; }
  _gw_teardown
}

# An apply that is killed while its PATCHes run: the lock is still held by those PATCHes, so the cut is not shown; once the last one is
# over the lock is free and the cut is shown.
test_gateway_pools_a_killed_apply_holds_the_lock_while_its_patches_run_and_is_cut_only_after() {
  _gu_setup
  _gu_slow_patches 3
  ( cmd_gateway pools --apply >/dev/null 2>&1 ) &
  local apid=$!
  _gu_wait_started || { echo "the apply never started a PATCH"; kill -9 "$apid" 2>/dev/null; _gw_teardown; return 1; }
  kill -9 "$apid" 2>/dev/null || true
  wait "$apid" 2>/dev/null || true
  local held
  held="$(cmd_gateway pools --json | jq -r .applying_cut)"
  [ "$held" = false ] || { echo "the cut is shown while the killed apply's PATCHes still hold the lock: $held"; _gw_teardown; return 1; }
  _gu_wait_patches_ended 3 || { echo "the PATCHes did not end"; _gw_teardown; return 1; }
  _gu_wait_cut || { echo "the cut is not shown once its PATCHes are over"; _gw_teardown; return 1; }
  _gw_teardown
}

# A process that outlives a killed apply holds no lock: the door the apply started (in its own pane, inheriting nothing) does not keep
# the next apply out. The next apply finishes the cut one and is not refused as running.
test_gateway_pools_a_door_started_by_an_apply_holds_no_lock_when_the_apply_is_killed() {
  local saved_herdr="$_SERVICES_HERDR" rc=0
  _gu_door_case || rc=$?
  _SERVICES_HERDR="$saved_herdr"
  return "$rc"
}
_gu_door_case() {
  _gu_setup
  _gu_door_outlives
  _gu_door_pane
  _gu_slow_patches 3
  ( cmd_gateway pools --apply >/dev/null 2>&1 ) &
  local apid=$!
  _gu_wait_started || { echo "the apply never started a PATCH"; kill -9 "$apid" 2>/dev/null; _gw_teardown; return 1; }
  kill -9 "$apid" 2>/dev/null || true
  wait "$apid" 2>/dev/null || true
  [ -s "$T/door.pid" ] || { echo "the door was not started, so this cannot tell"; _gw_teardown; return 1; }
  _gu_wait_patches_ended 3 || { echo "the PATCHes did not end"; kill "$(cat "$T/door.pid")" 2>/dev/null; _gw_teardown; return 1; }
  _gu_wait_cut || { echo "the cut is not shown: the door holds the lock or the PATCHes still run"; kill "$(cat "$T/door.pid")" 2>/dev/null; _gw_teardown; return 1; }
  # the stand-in herdr does not say which process its pane runs, so the list asks about the door; it is confirmed, as the owner would
  local rc=0 out sum
  sum="$(cmd_gateway pools --apply --dry-run --json | jq -r .confirm)"
  out="$(cmd_gateway pools --apply --confirm "$sum" 2>&1)" || rc=$?
  kill -0 "$(cat "$T/door.pid")" 2>/dev/null || { echo "the door had ended, so this cannot tell"; _gw_teardown; return 1; }
  kill "$(cat "$T/door.pid")" 2>/dev/null || true
  [ "$rc" = 0 ] || { echo "the door keeps the next apply out: $out"; _gw_teardown; return 1; }
  case "$out" in *"is running"*) echo "the next apply is refused as running: $out"; _gw_teardown; return 1 ;; esac
  _gw_teardown
}

# THE WORDS: both ways out, the same words in the dry run's window sentence, the json warning and the doctor line.
test_gateway_cut_apply_names_both_ways_out_in_the_same_words_everywhere() {
  _gu_setup
  local way="until it is finished (apply again) or undone (cel gateway pools --undo)" out js line bad=""
  out="$(cmd_gateway pools --apply --dry-run 2>&1)" || true
  case "$out" in *"If the apply is cut off, that lasts $way."*) ;; *) bad="$bad [window]" ;; esac
  : >"$(gateway_pools_applying_file)"
  js="$(cmd_gateway pools --json 2>/dev/null)"
  case "$(jq -r '[.warnings[].line] | join("|")' <<<"$js")" in *"$way"*) ;; *) bad="$bad [json]" ;; esac
  line="$(gateway_pools_doctor_line)"
  case "$line" in *"$way"*) ;; *) bad="$bad [doctor]" ;; esac
  _gw_teardown
  [ -z "$bad" ] || { echo "the words are not the same:$bad"; return 1; }
}
