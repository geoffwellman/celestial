# shellcheck shell=bash
# WHERE A CLAUDE CODE GOES (b304). Claude Code takes its address, token and model from its launch's --settings, the project's
# settings.local.json and settings.json, the owner's settings.json and its own shell, in that order (measured on Claude Code
# 2.1.358). cel reads that order in one place (lib/claude-route.sh) and every surface that says where a Claude Code goes takes
# its answer from there. What cannot be read is said as not known, never as the box's own login; no token is ever printed.
source "$CEL_ROOT/tests/lib/gateway-helpers.sh"
source "$CEL_ROOT/lib/claude-route.sh"
source "$CEL_ROOT/lib/quota.sh"

_cr_setup() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  _gw_door_bin_stub
  export CLAUDE_CONFIG_DIR="$T/claude"; mkdir -p "$CLAUDE_CONFIG_DIR"
  : >"$T/pids"
  WS="$(_gw_ws widget hustle '')"
}
_cr_teardown() {
  local p
  while read -r p; do kill "$p" 2>/dev/null || true; done <"$T/pids"
  unset CLAUDE_CONFIG_DIR
  _gw_teardown
}
# A live process for a receipt: its pid and start time, as the Rex receipt reader checks them.
_cr_live() {
  local pid s
  sleep 3600 &
  pid=$!
  printf '%s\n' "$pid" >>"$T/pids"
  s="$(cat "/proc/$pid/stat")"; s="${s##*) }"; set -- $s
  printf '%s %s\n' "$pid" "${20}"
}
# A live Claude Code receipt in workspace <ws>, its launch words <json array> and the gateway model it was sent under (or "").
# Its process is a fixture: _cr_env writes the environment it was given.
_cr_rex() { # <name> <ws> <launch json> [gateway_model]
  local pid start
  read -r pid start < <(_cr_live)
  mkdir -p "$CEL_REX_STATE"
  jq -nc --arg n "$1" --arg ws "$2" --argjson rl "$3" --arg gm "${4:-}" --argjson pid "$pid" --arg st "$start" '
    {name: $n, agent: "claude", cwd: $ws, role: "solo", workspace: $ws, product: "widget", pane_id: ("rex/s/" + $n), backend: "rex",
     rex_session: "s", rex_block: $n, rex_scope: "session", pid: $pid, pid_start: $st, agent_status: "idle", relaunch: $rl}
    | if $gm == "" then . else .gateway_model = $gm end' >"$CEL_REX_STATE/$1.json"
  CR_PID="$pid"
  CR_MODEL="$(jq -r 'if index("--model") == null then "" else .[index("--model") + 1] end' <<<"$3")"
  _cr_env "$pid"
}
# The fixture environment of a process (NUL-separated, as /proc holds it): its items as KEY=VALUE.
_cr_env() { # <pid> [KEY=VALUE...] - its argv carries the --model its launch named (CR_MODEL), its environment the items given
  _gwc_claude "$1" "$T/folder-$1" "" "${CR_MODEL:-}" "${@:2}"
}
_cr_owner() { printf '%s\n' "$1" >"$CLAUDE_CONFIG_DIR/settings.json"; }
_cr_gateway() { printf 'http://127.0.0.1:%s' "$(gateway_port)"; }
_cr_door() { printf 'http://127.0.0.1:%s' "$(gateway_door_port)"; }
_cr_read() { # <cwd> <launch --settings json or ""> <launch --model or ""> <shell json>
  claude_route_read "$1" "$2" "$3" "$4"
}
_cr_secret='sk-ant-SECRET-b304-fixture'

# THE ORDER. The address and the model each come from the first source that sets it, in the measured order; a top-level key
# named as an env key is ignored; an unreadable file above the one that answers makes the route not known.
test_claude_route_reads_the_measured_order() {
  _cr_setup
  local L='{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:9101","ANTHROPIC_MODEL":"m-launch"},"model":"t-launch"}'
  local P='{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:9102"}}' PL='{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:9103"}}'
  local O='{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:9104"},"model":"t-owner"}'
  local S='{"state":"ok","address":"http://127.0.0.1:9105","env_model":"m-shell","auth":false}'
  mkdir -p "$WS/.claude"
  printf '%s\n' "$PL" >"$WS/.claude/settings.local.json"
  printf '%s\n' "$P" >"$WS/.claude/settings.json"
  _cr_owner "$O"
  local got
  got="$(_cr_read "$WS" "$L" "x" "$S")" || { _cr_teardown; return 1; }
  assert_eq "$(jq -r '[.address, .address_from, .model, .model_from] | join("|")' <<<"$got")" \
    "http://127.0.0.1:9101|launch --settings|x|--model" || { echo "$got"; _cr_teardown; return 1; }
  got="$(_cr_read "$WS" "" "" "$S")"
  assert_eq "$(jq -r '[.address, .address_from] | join("|")' <<<"$got")" "http://127.0.0.1:9103|project settings.local.json" \
    || { _cr_teardown; return 1; }
  rm -f "$WS/.claude/settings.local.json"
  got="$(_cr_read "$WS" "" "" "$S")"
  assert_eq "$(jq -r '[.address, .address_from] | join("|")' <<<"$got")" "http://127.0.0.1:9102|project settings.json" \
    || { _cr_teardown; return 1; }
  rm -f "$WS/.claude/settings.json"
  got="$(_cr_read "$WS" "" "" "$S")"
  assert_eq "$(jq -r '[.address, .address_from, .model, .model_from] | join("|")' <<<"$got")" \
    "http://127.0.0.1:9104|owner settings.json|m-shell|shell" || { echo "$got"; _cr_teardown; return 1; }
  _cr_owner '{"model":"t-owner","env":{}}'
  got="$(_cr_read "$WS" "" "" '{"state":"ok","address":"http://127.0.0.1:9105","env_model":null,"auth":false}')"
  assert_eq "$(jq -r '[.address, .address_from] | join("|")' <<<"$got")" "http://127.0.0.1:9105|shell" || { _cr_teardown; return 1; }
  _cr_teardown
}

# TOP LEVEL KEYS ARE NOT THE ROUTE. An ANTHROPIC_BASE_URL at the top of a settings file sends nothing; the top-level model does
# name the model (after every env source).
test_claude_route_ignores_a_top_level_base_url_and_reads_a_top_level_model() {
  _cr_setup
  _cr_owner '{"ANTHROPIC_BASE_URL":"http://127.0.0.1:9199","model":"t-owner"}'
  local got
  got="$(_cr_read "$WS" "" "" '{"state":"ok","address":null,"env_model":null,"auth":false}')"
  assert_eq "$(jq -r '[.route, .address, .model, .model_from] | join("|")' <<<"$got")" "own||t-owner|owner settings.json" \
    || { echo "$got"; _cr_teardown; return 1; }
  _cr_teardown
}

# A FILE ABOVE THE ANSWER THAT CANNOT BE READ MAKES THE ROUTE NOT KNOWN. The project's local file is broken; the owner's file says
# the gateway. Claude would read the project's file first, so cel does not know where the request goes.
test_claude_route_is_not_known_when_a_file_above_cannot_be_read() {
  _cr_setup
  mkdir -p "$WS/.claude"; printf '{ not json' >"$WS/.claude/settings.local.json"
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\"}}"
  local got
  got="$(_cr_read "$WS" "" "" '{"state":"ok","address":null,"env_model":null,"auth":false}')"
  assert_eq "$(jq -r '[.route, .blocked_by] | join("|")' <<<"$got")" "unknown|project settings.local.json" \
    || { echo "$got"; _cr_teardown; return 1; }
  _cr_teardown
}

# A PROVIDER SWITCH SENDS THE REQUEST AWAY FROM ITS ADDRESS. A settings file that turns on Claude Code's Bedrock switch sends every
# request to that provider whatever its address says, so the route is elsewhere, named by the switch, and no address is shown.
test_claude_route_names_a_provider_switch_as_elsewhere() {
  _cr_setup
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"CLAUDE_CODE_USE_BEDROCK\":\"1\"}}"
  local got
  got="$(_cr_read "$WS" "" "" '{"state":"ok","address":null,"env_model":null,"auth":false}')"
  assert_eq "$(jq -r '[.route, .provider, .address] | join("|")' <<<"$got")" "elsewhere|CLAUDE_CODE_USE_BEDROCK|" \
    || { echo "$got"; _cr_teardown; return 1; }
  _cr_teardown
}

# THE ROUTE IS NAMED BY WHAT SENDS IT: the door, the gateway, somewhere else, or the box's own login - and never with user info or
# a query in the address.
test_claude_route_names_the_door_the_gateway_elsewhere_and_the_own_login() {
  _cr_setup
  local S='{"state":"ok","address":null,"env_model":null,"auth":false}' got
  got="$(_cr_read "$WS" "" "" "{\"state\":\"ok\",\"address\":\"$(_cr_door)\",\"env_model\":null,\"auth\":true}")"
  assert_eq "$(jq -r .route <<<"$got")" door || { _cr_teardown; return 1; }
  got="$(_cr_read "$WS" "" "" "{\"state\":\"ok\",\"address\":\"$(_cr_gateway)\",\"env_model\":null,\"auth\":true}")"
  assert_eq "$(jq -r .route <<<"$got")" gateway || { _cr_teardown; return 1; }
  local at=@ # apart: the publication scan refuses an address with a user in it, a made-up one too
  got="$(_cr_read "$WS" "" "" "{\"state\":\"ok\",\"address\":\"http://user:pw${at}127.0.0.1:9101/v1?key=1\",\"env_model\":null,\"auth\":false}")"
  assert_eq "$(jq -r '[.route, .address] | join("|")' <<<"$got")" "elsewhere|http://127.0.0.1:9101/v1" || { echo "$got"; _cr_teardown; return 1; }
  ! grep -q 'pw\|key=1' <<<"$got" || { echo "user info or query shown: $got"; _cr_teardown; return 1; }
  got="$(_cr_read "$WS" "" "" "$S")"
  assert_eq "$(jq -r .route <<<"$got")" own || { echo "$got"; _cr_teardown; return 1; }
  _cr_teardown
}

# QUOTA SAYS THE ROUTE IT FOUND. An owner file that sends a receipt with no gateway model to the gateway is not "the box's own
# login": the agent is not in the direct list, and it is in the gateway list.
test_quota_does_not_call_an_owner_file_gateway_route_the_own_login() {
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget"]' >/dev/null
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"ANTHROPIC_AUTH_TOKEN\":\"$_cr_secret\",\"ANTHROPIC_MODEL\":\"omp/claude-opus-5-6\"}}"
  local got
  got="$(_quota_claude_agents)" || { _cr_teardown; return 1; }
  assert_eq "$(jq -c '.direct | map(.name)' <<<"$got")" '[]' || { echo "$got"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '.gateway | map(.name)' <<<"$got")" '["widget-lead"]' || { echo "$got"; _cr_teardown; return 1; }
  _cr_teardown
}

# THE ROUTE IS NOT "UNKNOWN" WHEN IT IS KNOWN, AND THE POOLS' CHECK SAYS IT: each Claude Code agent's line names where it goes.
test_pools_check_says_where_each_claude_code_really_goes() {
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget"]' >/dev/null
  _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=work/claude-opus-5-6"
  local out
  out="$(cmd_gateway pools --check 2>&1)" || true
  assert_contains "$out" "claude widget-lead: goes to the gateway directly" || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  _cr_teardown
}

# THE LIST BEFORE THE APPLY NAMES THE OWNER'S FILE AND HIS OWN RUNNING SESSION. A Claude Code the owner runs by hand, sent to the
# gateway by his file on omp/, is named by its folder and its route; the file is named by its path.
test_list_before_apply_names_the_owner_file_and_his_running_session() {
  _cr_setup
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"ANTHROPIC_AUTH_TOKEN\":\"$_cr_secret\",\"ANTHROPIC_MODEL\":\"omp/claude-opus-5-6\"}}"
  mkdir -p "$T/owner-folder"
  _gwc_claude 4321 "$T/owner-folder" "" "" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=omp/claude-opus-5-6"
  _gwc_connect 4321 claude
  local js
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -r '.affected.owner_file.path' <<<"$js")" "$CLAUDE_CONFIG_DIR/settings.json" || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.claude_sessions[] | [.folder, .route]]' <<<"$js")" "[[\"$T/owner-folder\",\"gateway\"]]" \
    || { echo "$js"; _cr_teardown; return 1; }
  _cr_teardown
}

# THE EXACT LINES, BEFORE AND AFTER, TOKEN AS DOTS. His own work bills the box default pool (work here), so his omp/ model becomes
# work/<id>; the token stays and shows as dots; no key is printed.
test_list_gives_his_lines_before_and_after_with_the_token_as_dots() {
  _cr_setup
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"ANTHROPIC_AUTH_TOKEN\":\"$_cr_secret\",\"ANTHROPIC_MODEL\":\"omp/claude-opus-5-6\",\"ANTHROPIC_DEFAULT_HAIKU_MODEL\":\"omp/claude-haiku-5-5\"}}"
  local out
  out="$(cmd_gateway pools --apply --dry-run 2>&1)" || true
  assert_contains "$out" '"ANTHROPIC_AUTH_TOKEN": "........"' || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  assert_contains "$out" '"ANTHROPIC_MODEL": "omp/claude-opus-5-6"' || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  assert_contains "$out" '"ANTHROPIC_MODEL": "work/claude-opus-5-6"' || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  assert_contains "$out" '"ANTHROPIC_DEFAULT_HAIKU_MODEL": "work/claude-haiku-5-5"' || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  ! grep -q "$_cr_secret" <<<"$out" || { echo "the token was printed"; _cr_teardown; return 1; }
  _cr_teardown
}

# AN ALIAS IN HIS FILE BECOMES THE ID IT STANDS FOR: the gateway serves work/claude-opus-5-6, never work/opus. opusplan stays, and
# the alias lines it goes through are there on the pool.
test_list_gives_an_alias_of_his_as_the_id_it_stands_for() {
  _cr_setup
  local js
  _cr_owner "{\"model\":\"opus[1m]\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"CLAUDE_CODE_SUBAGENT_MODEL\":\"haiku\"}}"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '.affected.owner_file | [.top_after, .after.CLAUDE_CODE_SUBAGENT_MODEL, .after.ANTHROPIC_DEFAULT_OPUS_MODEL]' <<<"$js")" \
    "[\"work/$(gateway_claude_alias_id opus)[1m]\",\"work/$(gateway_claude_alias_id haiku)\",\"work/$(gateway_claude_alias_id opus)\"]" || { echo "$js"; _cr_teardown; return 1; }
  _cr_owner "{\"model\":\"opusplan\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\"}}"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '.affected.owner_file | [.top_after, .after.ANTHROPIC_DEFAULT_SONNET_MODEL]' <<<"$js")" \
    "[\"opusplan\",\"work/$(gateway_claude_alias_id sonnet)\"]" || { echo "$js"; _cr_teardown; return 1; }
  _cr_teardown
}

# A second session of his in the same folder, and a claude that a claude started, change neither the list's sum nor its folders.
test_list_sum_does_not_change_with_a_second_session_in_a_folder() {
  _cr_setup
  local one two
  mkdir -p "$T/owner-folder" "$T/elsewhere"
  _gwc_claude 4321 "$T/owner-folder" "" "" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=work/claude-opus-5-6"
  one="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$one"; _cr_teardown; return 1; }
  _gwc_claude 4322 "$T/owner-folder" "" "" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=work/claude-opus-5-6"
  _gwc_claude 4323 "$T/elsewhere" "" "" "ANTHROPIC_BASE_URL=$(_cr_gateway)"
  sed -i 's/ S 1 / S 4322 /' "$T/proc/4323/stat"
  two="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$two"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.claude_sessions[].folder] | unique' <<<"$two")" "[\"$T/owner-folder\"]" || { _cr_teardown; return 1; }
  assert_eq "$(jq -r .confirm <<<"$two")" "$(jq -r .confirm <<<"$one")" || { _cr_teardown; return 1; }
  _cr_teardown
}

# The address is said and compared without what is private in it, and localhost is this box.
test_an_address_is_shown_without_its_user_info_and_localhost_is_this_box() {
  _cr_setup
  local got
  assert_eq "$(_claude_route_shown "$(_cr_gateway | sed 's/127.0.0.1/localhost/')/?k=1")" "$(_cr_gateway)" || { _cr_teardown; return 1; }
  mkdir -p "$WS/.claude"
  printf '{"env":{"ANTHROPIC_BASE_URL":"https://me:%s%sexample.test/v1?k=%s"}}' "$_cr_secret" @ "$_cr_secret" >"$WS/.claude/settings.json"
  got="$(claude_route_project_report "$WS")"
  assert_eq "$(jq -r .address <<<"$got")" "https://example.test/v1" || { _cr_teardown; return 1; }
  ! grep -q "$_cr_secret" <<<"$got" || { echo "a secret in an address was printed"; _cr_teardown; return 1; }
  _cr_teardown
}

# THE LIST NAMES EACH CLAUDE AGENT ON THE BOX'S OWN LOGIN BY ITS PROFILE. A Claude agent on a profile with no via: gateway is named
# with its workspace, its profile and the file that holds the fix; one on a profile with via: gateway is not; an omp agent is not.
test_list_names_a_claude_agent_on_a_profile_with_no_via_gateway() {
  _cr_setup
  printf '%s\n' 'worker_profiles:' '  plain: { runtime: claude, model: claude-opus-5-5 }' \
    '  door: { runtime: claude, model: claude-opus-5-5, via: gateway }' '  omp-p: { runtime: omp, model: omp/gpt-5-6 }' >>"$WS/workspace.yaml"
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget","--profile","plain"]' >/dev/null
  _cr_rex widget-door "$WS" '["agent","start","solo","--product","widget","--profile","door"]' >/dev/null
  _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_door)"
  _cr_rex widget-omp "$WS" '["agent","start","solo","--product","widget","--profile","plain"]' >/dev/null
  jq '.agent = "omp"' "$CEL_REX_STATE/widget-omp.json" >"$T/omp.json" && mv "$T/omp.json" "$CEL_REX_STATE/widget-omp.json"
  local js
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.refusals[] | [.name, .profile, .workspace]]' <<<"$js")" '[["widget-lead","plain","widget"]]' \
    || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -r '.affected.refusals[0].file | endswith("/workspace.yaml")' <<<"$js")" true || { echo "$js"; _cr_teardown; return 1; }
  assert_contains "$(jq -r '.affected.refusals[0].text' <<<"$js")" "widget-lead would run claude on the box's own login: profile plain has no via: gateway" \
    || { echo "$js"; _cr_teardown; return 1; }
  _cr_teardown
}

# THE APPLY REFUSES A WORK AGENT THAT THE BOX'S OWN LOGIN WOULD PAY FOR. No route is sent by its launch or any file: it is on the
# box's own (personal) login. Nothing is patched.
test_apply_refuses_a_work_agent_the_box_login_would_pay_for() {
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget","--model","claude-opus-5-5"]' >/dev/null
  local out rc=0
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "the apply went ahead: $out"; _cr_teardown; return 1; }
  assert_contains "$out" "widget-lead would be paid for by its own login" || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  [ ! -e "$T/curl.body" ] || { echo "a patch was sent"; _cr_teardown; return 1; }
  _cr_teardown
}

# THE APPLY REFUSES A GATEWAY ROUTE ASKED FOR ANOTHER POOL'S ID. The owner's file (or the launch) sends to the gateway with
# personal/<id> while the workspace bills work.
test_apply_refuses_a_gateway_route_asked_for_another_pools_id() {
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget","--model","personal/claude-opus-5-6"]' >/dev/null
  _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_gateway)"
  local out rc=0
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "the apply went ahead: $out"; _cr_teardown; return 1; }
  assert_contains "$out" "widget-lead would be paid for by pool personal, and its workspace bills work" || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  _cr_teardown
}

# THE RIGHT POOL, ASKED FOR DIRECTLY, IS NEITHER REFUSED NOR LISTED. The account is the workspace's own and the apply changes nothing for it.
test_apply_does_not_name_an_agent_already_on_its_own_pool() {
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget","--model","work/claude-opus-5-6"]' >/dev/null
  _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_gateway)"
  local out rc=0
  out="$(cmd_gateway pools --apply --dry-run 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "the dry run was refused: $out"; _cr_teardown; return 1; }
  case "$out" in *widget-lead*) echo "it was named: $out"; _cr_teardown; return 1 ;; esac
  _cr_teardown
}

# A ROUTE NOT KNOWN IS UNREAD, NEVER REFUSED: the owner's file cannot be read and the process's environment cannot be read.
test_apply_treats_a_route_not_known_as_unread_not_refused() {
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget"]' >/dev/null
  rm -f "$CEL_PROC_DIR/$CR_PID/environ"
  printf '{ not json' >"$CLAUDE_CONFIG_DIR/settings.json"
  local js rc=0
  js="$(cmd_gateway pools --apply --dry-run --json)" || rc=$?
  assert_eq "$rc" 0 || { echo "$js"; _cr_teardown; return 1; }
  assert_contains "$(jq -r '.affected.unread[].text' <<<"$js")" "widget-lead" || { echo "$js"; _cr_teardown; return 1; }
  rc=0; cmd_gateway pools --apply >/dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ] || [ ! -e "$T/curl.body" ] || { echo "a patch was sent"; _cr_teardown; return 1; }
  _cr_teardown
}

# NO TOKEN IN ANY OUTPUT. The owner's file holds a key; the list, the pools' check and the quota reading never print it.
test_no_claude_route_surface_prints_a_token() {
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget"]' >/dev/null
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"ANTHROPIC_AUTH_TOKEN\":\"$_cr_secret\",\"ANTHROPIC_MODEL\":\"omp/claude-opus-5-6\"}}"
  local all
  all="$(cmd_gateway pools --apply --dry-run 2>&1; cmd_gateway pools --apply --dry-run --json 2>&1; cmd_gateway pools --check 2>&1; _quota_claude_agents 2>&1)"
  ! grep -q "$_cr_secret" <<<"$all" || { echo "a token was printed"; _cr_teardown; return 1; }
  _cr_teardown
}
