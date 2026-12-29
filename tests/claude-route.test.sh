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
_cr_lay() { jq -c --argjson new "$1" '. * $new' "$CLAUDE_CONFIG_DIR/settings.json" >"$T/laid" && cp "$T/laid" "$CLAUDE_CONFIG_DIR/settings.json"; } # the lines cel gave, put into his file as he does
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
  # a roster with no Claude Code in it is empty; one that cannot be read is not known, never empty
  assert_eq "$(_quota_claude_routes '{"result":{"agents":[{"name":"x-orch","agent":"pi","pid":1}]}}')" \
    '{"rows":[],"direct":[],"gateway":[],"other":[]}' || return 1
  assert_eq "$(_quota_claude_routes '{"result":{"agents":[{"name":"x-orch","agent":"pi","cwd":"/w/claude"}]}}')" \
    '{"rows":[],"direct":[],"gateway":[],"other":[]}' || return 1
  assert_eq "$(cel_agent_list() { printf 'not json'; }; _quota_claude_agents)" null || return 1
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget"]' >/dev/null
  _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=work/claude-opus-5-6"
  local out
  out="$(cmd_gateway pools --check 2>&1)" || true
  assert_contains "$out" "claude widget-lead: goes to the gateway directly on pool work; a restart puts it behind the door" || { printf '%s\n' "$out"; _cr_teardown; return 1; }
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

# THE EXACT LINES THAT CHANGE, BEFORE AND AFTER, AND NOTHING ELSE. His own work bills the box default pool (work here), so his omp/
# model becomes work/<id>. The token, the key and the address are in no block, not as dots either: he copies the second one into
# his file, and a dot would go over the secret.
test_list_gives_only_his_lines_that_change_and_never_the_token() {
  _cr_setup
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"ANTHROPIC_AUTH_TOKEN\":\"$_cr_secret\",\"ANTHROPIC_MODEL\":\"omp/claude-opus-5-6\",\"ANTHROPIC_DEFAULT_HAIKU_MODEL\":\"omp/claude-haiku-5-5\"}}"
  local out
  out="$(cmd_gateway pools --apply --dry-run 2>&1)" || true
  case "$out" in *'ANTHROPIC_AUTH_TOKEN"'*|*'........'*|*'ANTHROPIC_BASE_URL"'*) echo "a block holds a line that does not change: $out"; _cr_teardown; return 1 ;; esac
  # his file with the second block laid over it is his file with the new lines, and its token is the one it had
  _cr_lay "$(cmd_gateway pools --apply --dry-run --json | jq -r '.affected.claude[1].block')"
  assert_eq "$(jq -r '.env | [.ANTHROPIC_AUTH_TOKEN, .ANTHROPIC_MODEL, .ANTHROPIC_DEFAULT_HAIKU_MODEL] | join(" ")' "$CLAUDE_CONFIG_DIR/settings.json")" \
    "$_cr_secret work/claude-opus-5-6 work/claude-haiku-5-5" || { _cr_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --apply --dry-run --json | jq -r '.affected.owner_file.wants')" null || { _cr_teardown; return 1; }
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
  _gwc_claude 4321 "$T/owner-folder" "" "" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=claude-opus-5-6"
  one="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$one"; _cr_teardown; return 1; }
  _gwc_claude 4322 "$T/owner-folder" "" "" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=claude-opus-5-6"
  _gwc_claude 4323 "$T/elsewhere" "" "" "ANTHROPIC_BASE_URL=$(_cr_gateway)"
  sed -i 's/ S 1 / S 4322 /' "$T/proc/4323/stat"
  two="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$two"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.claude_sessions[].folder] | unique' <<<"$two")" "[\"$T/owner-folder\"]" || { _cr_teardown; return 1; }
  assert_eq "$(jq -r .confirm <<<"$two")" "$(jq -r .confirm <<<"$one")" || { _cr_teardown; return 1; }
  # and it is in the sum: with none of his sessions the sum is another
  rm -rf "$T"/proc/432[123]
  [ "$(cmd_gateway pools --apply --dry-run --json | jq -r .confirm)" != "$(jq -r .confirm <<<"$one")" ] || { echo "his session is not in the sum"; _cr_teardown; return 1; }
  _cr_teardown
}

# NO LINES FOR A FILE THAT DOES NOT SEND TO THE GATEWAY. On his own login, at another address or with another provider an id on a pool
# would be refused, so cel says to leave the file as it is, and asks him for nothing.
test_list_gives_no_lines_for_a_file_that_does_not_send_to_the_gateway() {
  _cr_setup
  local file js want
  while IFS=$'\t' read -r want file; do
    _cr_owner "$file"
    js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
    assert_eq "$(jq -c '[.affected.owner_file.wants, .needs_confirm, (.affected.owner_file | .before == .after and .top_model == .top_after)]' <<<"$js")" \
      '[null,false,true]' || { echo "$file"; _cr_teardown; return 1; }
    assert_eq "$(jq -r '.affected.claude[0].text' <<<"$js")" \
      "Your Claude Code settings file $CLAUDE_CONFIG_DIR/settings.json $want: leave it as it is." || { _cr_teardown; return 1; }
  done <<EOF
names no address, so your shell or your own Claude login decides where it goes. The apply does not touch it	{"model":"opus","env":{"ANTHROPIC_DEFAULT_HAIKU_MODEL":"claude-haiku-5-5"}}
sends to another address, which the apply does not touch	{"model":"opus","env":{"ANTHROPIC_BASE_URL":"https://example.test/v1"}}
sends to another provider (CLAUDE_CODE_USE_BEDROCK), which the apply does not touch	{"model":"opus","env":{"ANTHROPIC_BASE_URL":"$(_cr_gateway)","CLAUDE_CODE_USE_BEDROCK":"1"}}
EOF
  _cr_teardown
}

# HIS WORD IS ASKED FOR WHAT HE HAS TO CHANGE, ONCE. With the lines cel gave him in the file there is nothing left to say yes to.
test_list_asks_for_his_word_until_his_lines_are_on_the_pool() {
  _cr_setup
  local js after
  _cr_owner "{\"model\":\"opus\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\"}}"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.needs_confirm, .affected.owner_file.wants, .affected.claude[0].asks]' <<<"$js")" '[true,"lines",true]' || { _cr_teardown; return 1; }
  after="$(jq -r '.affected.claude[1].block' <<<"$js")"
  assert_eq "$(jq -r .model <<<"$after")" "work/$(gateway_claude_alias_id opus)" || { _cr_teardown; return 1; }
  _cr_lay "$after"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.needs_confirm, .affected.owner_file.wants]' <<<"$js")" '[false,null]' || { echo "$js"; _cr_teardown; return 1; }
  # a file that sends there, with no default pool to name: said, and asked for
  jq '.default_pool = null' <<<"$(gateway_pool_settings_json)" >"$T/none.json"
  gateway_pool_settings_json() { cat "$T/none.json"; }
  _cr_owner "{\"model\":\"opus\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\"}}"
  assert_eq "$(claude_route_owner_report "" | jq -r .wants)" pool || { _cr_teardown; return 1; }
  _cr_teardown
}

# A RE-APPLY THAT WAITS SHOWS HIM HIS LINES, as the apply does: the sum it asks him to confirm holds them.
test_a_waiting_re_apply_shows_the_lines_it_asks_him_to_confirm() {
  _cr_setup
  local out
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "the first apply failed"; _cr_teardown; return 1; }
  _cr_owner "{\"model\":\"opus\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\"}}"
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\",\"$SOLO\"],\"personal\":[]},\"default_pool\":\"work\"}" >"$T/move.json"
  out="$(cmd_gateway pools set --file "$T/move.json" 2>&1)" || true
  assert_contains "$out" "--confirm " || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  assert_contains "$out" "\"model\": \"work/$(gateway_claude_alias_id opus)\"" || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  _cr_teardown
}

# A PASSWORD IN AN ADDRESS IS NO ARGUMENT OF A PROCESS: any program of the box may read those. jq is wrapped, and writes down
# what it is called with, for an address in the launch's settings, a project file, the owner's file and a live environment.
test_a_password_in_an_address_reaches_no_command_line() {
  _cr_setup
  local real addr; real="$(command -v jq)"
  mkdir -p "$T/seen" "$WS/.claude"
  printf '#!/bin/bash\nprintf "%%s\\n" "$@" >>%q\nexec %q "$@"\n' "$T/seen/argv" "$real" >"$T/seen/jq"; chmod +x "$T/seen/jq"
  addr="$(printf 'http://me:%s%s127.0.0.1:9101/v1?key=%s' "$_cr_secret" @ "$_cr_secret")"
  printf '{"env":{"ANTHROPIC_BASE_URL":"%s"}}' "$addr" >"$WS/.claude/settings.json"
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$addr\"}}"
  _gwc_claude 4321 "$WS" "" "" "ANTHROPIC_BASE_URL=$addr"
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget"]' >/dev/null
  _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$addr"
  ( export PATH="$T/seen:$PATH"; hash -r
    claude_route_read "$WS" "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$addr\"}}" "" '{"state":"absent"}'
    claude_route_of_pid 4321 "$WS"; claude_route_owner_report work; claude_route_project_report "$WS"
    cmd_gateway pools --apply --dry-run --json; cmd_gateway pools --check ) >"$T/seen/out" 2>&1 || true
  [ -s "$T/seen/argv" ] || { echo "the wrapped jq was not used"; _cr_teardown; return 1; }
  ! grep -qF "$_cr_secret" "$T/seen/argv" || { echo "in an argument:"; grep -F "$_cr_secret" "$T/seen/argv" | sed "s/$_cr_secret/<the password>/g" | head -3; _cr_teardown; return 1; }
  ! grep -qF "$_cr_secret" "$T/seen/out" || { echo "the password was printed"; _cr_teardown; return 1; }
  _cr_teardown
}

# AN ALIAS IS WHAT ITS LINE SAYS. A gateway agent on opus asks for the id its ANTHROPIC_DEFAULT_OPUS_MODEL names: another pool's is
# refused, its own is left alone, and with no line it is a bare id, which the gateway refuses from then on (listed).
test_an_alias_is_judged_by_the_id_its_line_names() {
  _cr_setup
  local js line want
  while read -r line want; do
    _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget","--model","opus"]' >/dev/null
    if [ "$line" = - ]; then _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_gateway)"
    else _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_DEFAULT_OPUS_MODEL=$line"; fi
    js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
    assert_eq "$(jq -c '[(.affected.refusals | length), (.affected.agents | length)]' <<<"$js")" "$want" || { echo "opus as $line"; _cr_teardown; return 1; }
  done <<'EOF'
personal/claude-opus-5-6 [1,0]
work/claude-opus-5-6 [0,0]
- [0,1]
EOF
  _cr_teardown
}

# AN AGENT THAT TAKES ITS MODEL FROM HIS FILE IS JUDGED ON HIS NEW LINES TOO. Refused by the gateway today, it would work again once
# he has changed them, on his pool: another account would pay for its work, so the apply refuses and says so.
test_apply_refuses_an_agent_that_his_new_lines_would_move_to_his_pool() {
  _cr_setup
  local js
  _cr_owner "{\"model\":\"opus\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\"}}"
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget"]' >/dev/null
  jq '.workspace_pools = {widget: "personal"}' <<<"$(gateway_pool_settings_json)" >"$T/mapped.json"
  gateway_pool_settings_json() { cat "$T/mapped.json"; }
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_contains "$(jq -r '.affected.refusals[0].text // ""' <<<"$js")" \
    "widget-lead would be paid for by pool work once your settings file has its new lines, and its workspace bills personal" || { jq -c '.affected | {refusals, agents, unread}' <<<"$js"; _cr_teardown; return 1; }
  _cr_teardown
}

# THE GATEWAY'S BACKWARDS FORM IS READ AS THE ID IT MEANS. The gateway lists to Claude Code every id that does not begin with
# claude- as claude-fable-5-dd- and the id written backwards, and /model saves that. In the owner's file it gets the line its id
# would get, and the same form of an id on the pool, which /model writes once he has chosen it, asks him for nothing more.
_cr_backwards() { printf 'claude-fable-5-dd-%s' "$(rev <<<"$1")"; }
test_a_model_the_gateway_wrote_backwards_is_read_as_the_id_it_means() {
  _cr_setup
  local js after
  assert_eq "$(_cr_backwards omp/claude-opus-5-6)" "claude-fable-5-dd-6-5-supo-edualc/pmo" || { _cr_teardown; return 1; }
  _cr_owner "{\"model\":\"$(_cr_backwards omp/claude-opus-5-6)[1m]\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\"}}"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -r .affected.owner_file.wants <<<"$js")" lines || { _cr_teardown; return 1; }
  after="$(jq -r '.affected.claude[1].block' <<<"$js")"
  assert_eq "$(jq -r .model <<<"$after")" "work/claude-opus-5-6[1m]" || { _cr_teardown; return 1; }
  # his file with the lines, and the model as /model saves it
  _cr_lay "$(jq -c --arg m "$(_cr_backwards work/claude-opus-5-6)" '.model = $m' <<<"$after")"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.needs_confirm, .affected.owner_file.wants]' <<<"$js")" '[false,null]' || { echo "$js"; _cr_teardown; return 1; }
  # a model that is not Claude loses its omp/, which no account carries after the apply, and is on no pool
  _cr_owner "{\"model\":\"$(_cr_backwards omp/gpt-6-sol)\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\"}}"
  assert_eq "$(claude_route_owner_report work | jq -r .top_after)" gpt-6-sol || { _cr_teardown; return 1; }
  _cr_teardown
}

# EVERY LINE HE IS GIVEN IS ONE THE GATEWAY SERVES AFTER THE APPLY, whatever stood there: what another runtime puts before an id,
# and a level behind an alias, came out as they were, and cel could say that the file has its lines already.
test_his_lines_after_the_apply_are_served_ones_whatever_he_typed() {
  _cr_setup
  local said want got opus; opus="$(gateway_claude_alias_id opus)"
  while read -r said want; do
    _cr_owner "$(jq -nc --arg u "$(_cr_gateway)" --arg m "$said" '{model: $m, env: {ANTHROPIC_BASE_URL: $u, CLAUDE_CODE_SUBAGENT_MODEL: $m}}')"
    got="$(claude_route_owner_report work | jq -r '[.top_after, .after.CLAUDE_CODE_SUBAGENT_MODEL, (.strange | length)] | join(" ")')"
    assert_eq "$got" "$want $want 0" || { echo "from $said"; _cr_teardown; return 1; }
    case "$(claude_route_billing gateway "$want" work)" in pool:*|unpooled) ;; *) echo "$want is not served after the apply"; _cr_teardown; return 1 ;; esac
  done <<EOF
celgw/claude-opus-5-6 work/claude-opus-5-6
ompgw-claude/claude-opus-5-6[1m] work/claude-opus-5-6[1m]
ompgw/claude/claude-opus-5-6(high) work/claude-opus-5-6(high)
celgw/omp/claude-opus-5-6 work/claude-opus-5-6
celgw/personal/claude-opus-5-6 personal/claude-opus-5-6
omp/work/claude-opus-5-6 work/claude-opus-5-6
omp/celgw/claude-opus-5-6 work/claude-opus-5-6
work/omp/claude-opus-5-6 work/claude-opus-5-6
celgw/work/omp/claude-opus-5-6[1m] work/claude-opus-5-6[1m]
work/opus work/$opus
celgw/work/opus work/$opus
work/opus[1m] work/$opus[1m]
work/opus(high)[1m] work/$opus(high)[1m]
personal/opus personal/$opus
work/omp/opus work/$opus
work/gpt-6-sol(high) gpt-6-sol(high)
opus(high) work/$opus(high)
opus(high)[1m] work/$opus(high)[1m]
omp/gpt-6-sol gpt-6-sol
gpt-6-sol(high) gpt-6-sol(high)
EOF
  _cr_teardown
}

# A POOL IN FRONT OF AN ALIAS OR OF ANOTHER PREFIX IS NO POOL'S REQUEST: the gateway lists full ids only and serves it to nobody.
test_a_pool_before_an_alias_or_a_prefix_is_served_to_nobody() {
  _cr_setup
  local said want
  while read -r said want; do
    assert_eq "$(claude_route_billing gateway "$said" work)" "$want" || { echo "$said"; _cr_teardown; return 1; }
  done <<'EOF'
work/opus gone
work/opus(high)[1m] gone
celgw/personal/sonnet gone
work/omp/claude-opus-5-6 gone
work/gpt-6-sol gone
work/who-knows strange
work/claude-fable-5-dd- strange
work/claude-opus-5-6 pool:work
celgw/personal/claude-opus-5-6(high)[1m] pool:personal
EOF
  _cr_teardown
}

# ONLY THE ALIASES HE HAS NO LINE FOR ARE CALLED REFUSED: the lines he has on the pool already go on being served.
test_the_words_name_only_the_aliases_without_a_line() {
  _cr_setup
  local env text
  env="$(jq -nc --arg u "$(_cr_gateway)" --arg o "work/$(gateway_claude_alias_id opus)" --arg s "work/$(gateway_claude_alias_id sonnet)" --arg h "work/$(gateway_claude_alias_id haiku)" \
    '{ANTHROPIC_BASE_URL: $u, ANTHROPIC_DEFAULT_OPUS_MODEL: $o, ANTHROPIC_DEFAULT_SONNET_MODEL: $s, ANTHROPIC_DEFAULT_HAIKU_MODEL: $h}')"
  _cr_owner "$(jq -nc --argjson e "$env" '{env: $e}')"
  text="$(cmd_gateway pools --apply --dry-run --json | jq -r '.affected.claude[0].text')"
  assert_eq "$text" "Your Claude Code settings file $CLAUDE_CONFIG_DIR/settings.json sends to the gateway and has no line for the alias fable: it is refused from then on." \
    || { _cr_teardown; return 1; }
  _cr_owner "$(jq -nc --arg u "$(_cr_gateway)" '{env: {ANTHROPIC_BASE_URL: $u}}')"
  text="$(cmd_gateway pools --apply --dry-run --json | jq -r '.affected.claude[0].text')"
  assert_contains "$text" "has no lines for the aliases opus, sonnet, haiku and fable: they are refused from then on." || { _cr_teardown; return 1; }
  _cr_teardown
}

# A MODEL NAME THAT CEL CANNOT READ IS NEVER PASSED OVER: the list says that it cannot tell, and the apply refuses, whether the name
# is in the owner's file (any of its model lines), in a session of his, or on an agent. In his file, a pool that is not there is too.
test_a_model_name_cel_cannot_read_refuses_the_apply() {
  _cr_setup
  local js file odd said
  while read -r odd file; do
    _cr_owner "$(jq -c --arg u "$(_cr_gateway)" '.env.ANTHROPIC_BASE_URL = $u' <<<"$file")"
    js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
    assert_eq "$(jq -c '[(.affected.refusals | length), .affected.owner_file.strange, (.affected.claude | length)]' <<<"$js")" "[1,[\"$odd\"],0]" || { echo "$file"; _cr_teardown; return 1; }
    case "$odd" in nopool/*) said="on a pool that this gateway does not have" ;; *) said="a model name that cel cannot read" ;; esac
    assert_contains "$(jq -r '.affected.refusals[0].text' <<<"$js")" "settings.json asks for $odd, $said" || { _cr_teardown; return 1; }
    ! cmd_gateway pools --apply --confirm "$(jq -r .confirm <<<"$js")" >/dev/null 2>&1 || { echo "applied with $file"; _cr_teardown; return 1; }
  done <<'EOF'
claude-fable-5-dd- {"model":"claude-fable-5-dd-"}
work/claude-fable-5-dd- {"model":"work/claude-fable-5-dd-"}
work/who-knows {"env":{"ANTHROPIC_MODEL":"work/who-knows"}}
nopool/claude-opus-5-6 {"model":"nopool/claude-opus-5-6"}
who-knows {"model":"opus","env":{"ANTHROPIC_SMALL_FAST_MODEL":"who-knows"}}
who-knows {"env":{"CLAUDE_CODE_SUBAGENT_MODEL":"claude-fable-5-dd-swonk-ohw"}}
EOF
  rm -f "$CLAUDE_CONFIG_DIR/settings.json"; mkdir -p "$T/owner-folder"
  _gwc_claude 4321 "$T/owner-folder" "" "" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=who-knows"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_contains "$(jq -r '.affected.refusals[0].text // ""' <<<"$js")" "Your Claude Code in $T/owner-folder asks for who-knows, a model name that cel cannot read" || { echo "$js"; _cr_teardown; return 1; }
  rm -rf "$T/proc/4321"
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget"]' >/dev/null
  _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=who-knows"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
  assert_contains "$(jq -r '.affected.refusals[0].text // ""' <<<"$js")" "widget-lead asks for who-knows, a model name that cel cannot read" || { echo "$js"; _cr_teardown; return 1; }
  _cr_teardown
}

# An agent is judged by the id behind the form too: refused on another pool's, cut on omp/ and on a pool that is not there, left
# alone on its own pool's and on a model that is in no pool, which the gateway serves as before.
test_an_agent_on_a_backwards_id_is_judged_by_the_id_it_means() {
  _cr_setup
  local js model want
  while read -r model want; do
    _cr_rex widget-lead "$WS" "[\"agent\",\"start\",\"solo\",\"--product\",\"widget\",\"--model\",\"$model\"]" >/dev/null
    _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_gateway)" "ANTHROPIC_MODEL=$model"
    js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "$js"; _cr_teardown; return 1; }
    assert_eq "$(jq -c '[(.affected.refusals | length), (.affected.agents | length)]' <<<"$js")" "$want" || { echo "on $model"; _cr_teardown; return 1; }
  done <<EOF
$(_cr_backwards personal/claude-opus-5-6) [1,0]
$(_cr_backwards work/claude-opus-5-6) [0,0]
$(_cr_backwards omp/claude-opus-5-6) [0,1]
$(_cr_backwards nopool/claude-opus-5-6) [0,1]
nopool/claude-opus-5-6[1m] [0,1]
$(_cr_backwards gpt-6-sol) [0,0]
gpt-6-sol [0,0]
claude-opus-5-6 [0,1]
EOF
  _cr_teardown
}

# omp/ is the gateway's own route, on no pool: the pools' check and quota do not call it one.
test_an_omp_model_is_on_no_pool() {
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget","--model","omp/claude-opus-5-6"]' >/dev/null
  _cr_env "$CR_PID" "ANTHROPIC_BASE_URL=$(_cr_gateway)"
  local out; out="$(cmd_gateway pools --check 2>&1)" || true
  assert_contains "$out" "claude widget-lead: goes to the gateway directly on no pool" || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  assert_eq "$(_quota_claude_agents | jq -c '.gateway | map(.pool)')" '[null]' || { _cr_teardown; return 1; }
  _cr_teardown
}

# The address is said and compared without what is private in it, and localhost is this box.
test_an_address_is_shown_without_its_user_info_and_localhost_is_this_box() {
  _cr_setup
  local got addr want at=@
  _crs() { jq -rn --arg a "$1" "$_CLAUDE_ROUTE_SHOWN_JQ"' $a | shown // "none"'; }
  assert_eq "$(_crs "$(_cr_gateway | sed 's/127.0.0.1/localhost/')/?k=1")" "$(_cr_gateway)" || { _cr_teardown; return 1; }
  while read -r addr want; do
    assert_eq "$(_crs "$addr")" "$want" || { _cr_teardown; return 1; }
  done <<EOF
me:pw${at}127.0.0.1:1/v1 127.0.0.1:1/v1
http://me:p${at}w${at}example.test/ http://example.test
http://me:p?w${at}example.test/v1 http://example.test/v1
https://example.test:8/v1/?a=me${at}b https://example.test:8/v1
EOF
  assert_eq "$(_crs "http://me:p/w${at}example.test")" "an address that cel does not show" || { _cr_teardown; return 1; }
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

# ANOTHER PROVIDER, OR ANOTHER ADDRESS, PAYS: refused too, and each is named once.
test_apply_refuses_a_work_agent_another_provider_or_address_would_pay_for() {
  _cr_setup
  _cr_rex widget-lead "$WS" '["agent","start","solo","--product","widget"]' >/dev/null
  local out why set
  while IFS=$'\t' read -r set why; do
    _cr_env "$CR_PID" "$set"
    out="$(cmd_gateway pools --apply 2>&1)" && { echo "the apply went ahead: $out"; _cr_teardown; return 1; }
    assert_contains "$out" "widget-lead would be paid for by $why (workspace " || { printf '%s\n' "$out"; _cr_teardown; return 1; }
  done <<'EOF'
CLAUDE_CODE_USE_BEDROCK=1	another provider (CLAUDE_CODE_USE_BEDROCK)
ANTHROPIC_BASE_URL=http://example.test/v1	an address that is neither the gateway nor its door
EOF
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

# --- b322: his file after an undo (claude_route_owner_back, asked on the prefixes the undo keeps) ---

# A POOL NO ACCOUNT KEEPS COMES OFF HIS LINES. The pool's name goes; the id stays, with a level in brackets and [1m] behind it; a
# model on a kept pool stays as it is. His token is in no output.
test_owner_back_takes_an_unkept_pool_off_his_lines_and_keeps_brackets() {
  _cr_setup
  _cr_owner "{\"model\":\"work/claude-opus-5-6[1m]\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"ANTHROPIC_AUTH_TOKEN\":\"$_cr_secret\",\"ANTHROPIC_DEFAULT_OPUS_MODEL\":\"work/claude-opus-5-6(high)[1m]\",\"ANTHROPIC_DEFAULT_HAIKU_MODEL\":\"personal/claude-haiku-5-5\",\"ANTHROPIC_DEFAULT_SONNET_MODEL\":\"claude-sonnet-5-6\"}}"
  local out
  out="$(claude_route_owner_back '[]')" || { echo "$out"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.state, .wants, .top_model, .top_after]' <<<"$out")" '["ok","lines","work/claude-opus-5-6[1m]","claude-opus-5-6[1m]"]' || { echo "$out"; _cr_teardown; return 1; }
  assert_eq "$(jq -Sc '[.before, .after]' <<<"$out")" \
    '[{"ANTHROPIC_DEFAULT_HAIKU_MODEL":"personal/claude-haiku-5-5","ANTHROPIC_DEFAULT_OPUS_MODEL":"work/claude-opus-5-6(high)[1m]"},{"ANTHROPIC_DEFAULT_HAIKU_MODEL":"claude-haiku-5-5","ANTHROPIC_DEFAULT_OPUS_MODEL":"claude-opus-5-6(high)[1m]"}]' \
    || { echo "$out"; _cr_teardown; return 1; }
  ! grep -q "$_cr_secret" <<<"$out" || { echo "the token was printed"; _cr_teardown; return 1; }
  _cr_teardown
}

# A POOL THE GATEWAY STILL SERVES STAYS, AND ONLY THE LINE ON A POOL NO ACCOUNT KEEPS CHANGES.
test_owner_back_keeps_a_pool_the_gateway_still_serves() {
  _cr_setup
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"ANTHROPIC_DEFAULT_OPUS_MODEL\":\"work/claude-opus-5-6\",\"ANTHROPIC_DEFAULT_SONNET_MODEL\":\"personal/claude-sonnet-5-6\"}}"
  local out
  out="$(claude_route_owner_back '["work"]')" || { echo "$out"; _cr_teardown; return 1; }
  assert_eq "$(jq -Sc '[.wants, .before, .after]' <<<"$out")" \
    '["lines",{"ANTHROPIC_DEFAULT_SONNET_MODEL":"personal/claude-sonnet-5-6"},{"ANTHROPIC_DEFAULT_SONNET_MODEL":"claude-sonnet-5-6"}]' || { echo "$out"; _cr_teardown; return 1; }
  _cr_teardown
}

# AN ALIAS AND A PLAIN ID STAY AS THEY ARE. A pool in front of an alias goes like any other pool: the alias is what is left.
test_owner_back_leaves_an_alias_and_a_plain_id_and_takes_the_pool_off_an_alias() {
  _cr_setup
  _cr_owner "{\"model\":\"opus\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"ANTHROPIC_DEFAULT_OPUS_MODEL\":\"opus[1m]\",\"ANTHROPIC_DEFAULT_HAIKU_MODEL\":\"claude-haiku-5-5\"}}"
  local out
  out="$(claude_route_owner_back '[]')" || { echo "$out"; _cr_teardown; return 1; }
  assert_eq "$(jq -Sc '[.wants, .before, .after, .top_model, .top_after]' <<<"$out")" '[null,{},{},"opus","opus"]' || { echo "$out"; _cr_teardown; return 1; }
  _cr_owner "{\"model\":\"personal/opus\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\"}}"
  out="$(claude_route_owner_back '[]')" || { echo "$out"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.wants, .top_model, .top_after]' <<<"$out")" '["lines","personal/opus","opus"]' || { echo "$out"; _cr_teardown; return 1; }
  _cr_teardown
}

# A FILE ON THE DOOR NEEDS ITS ADDRESS AND ITS KEY BACK TOO, since the door refuses a plain name. The address is shown; the key is
# named, and the helper that prints it is in no output.
test_owner_back_sends_a_door_file_back_to_the_gateway_address_and_key_not_shown() {
  _cr_setup
  _cr_owner "{\"apiKeyHelper\":\"cat /home/owner/door-token-secret-path\",\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_door)\",\"ANTHROPIC_DEFAULT_OPUS_MODEL\":\"work/claude-opus-5-6\"}}"
  local out
  out="$(claude_route_owner_back '[]')" || { echo "$out"; _cr_teardown; return 1; }
  assert_eq "$(jq -Sc '[.wants, .before.ANTHROPIC_BASE_URL, .after.ANTHROPIC_BASE_URL, .key.name]' <<<"$out")" \
    "[\"door\",\"$(_cr_door)\",\"$(_cr_gateway)\",\"apiKeyHelper\"]" || { echo "$out"; _cr_teardown; return 1; }
  assert_contains "$(jq -r .after_block <<<"$out")" "\"ANTHROPIC_BASE_URL\": \"$(_cr_gateway)\"" || { echo "$out"; _cr_teardown; return 1; }
  ! grep -q 'door-token-secret-path' <<<"$out" || { echo "the key's helper was printed"; _cr_teardown; return 1; }
  _cr_teardown
}

# A FILE THAT DOES NOT SEND TO THE GATEWAY OR ITS DOOR IS NOT CHANGED BY AN UNDO: its own login, another address and another provider
# name nothing.
test_owner_back_names_nothing_for_a_file_that_does_not_send_to_the_gateway_or_its_door() {
  _cr_setup
  local file out
  while IFS= read -r file; do
    _cr_owner "$file"
    out="$(claude_route_owner_back '[]')" || { echo "$out"; _cr_teardown; return 1; }
    assert_eq "$(jq -Sc '[.state, .wants, .before, .after, .strange, .key]' <<<"$out")" '["ok",null,{},{},[],null]' \
      || { echo "$file: $out"; _cr_teardown; return 1; }
  done <<EOF
{"model":"work/opus","env":{"ANTHROPIC_DEFAULT_OPUS_MODEL":"work/claude-opus-5-6"}}
{"model":"work/opus","env":{"ANTHROPIC_BASE_URL":"https://example.test/v1","ANTHROPIC_DEFAULT_OPUS_MODEL":"work/claude-opus-5-6"}}
{"env":{"ANTHROPIC_BASE_URL":"$(_cr_gateway)","CLAUDE_CODE_USE_BEDROCK":"1","ANTHROPIC_DEFAULT_OPUS_MODEL":"work/claude-opus-5-6"}}
EOF
  _cr_teardown
}

# A NAME CEL CANNOT READ IS STRANGE: named, with no line given for it. The other lines still come.
test_owner_back_names_a_name_cel_cannot_read_and_gives_it_no_line() {
  _cr_setup
  _cr_owner "{\"env\":{\"ANTHROPIC_BASE_URL\":\"$(_cr_gateway)\",\"ANTHROPIC_DEFAULT_OPUS_MODEL\":\"personal/claude-fable-5-dd-0\",\"ANTHROPIC_DEFAULT_HAIKU_MODEL\":\"personal/claude-haiku-5-5\"}}"
  local out
  out="$(claude_route_owner_back '[]')" || { echo "$out"; _cr_teardown; return 1; }
  assert_eq "$(jq -Sc '[.wants, .strange, (.after | has("ANTHROPIC_DEFAULT_OPUS_MODEL")), .after.ANTHROPIC_DEFAULT_HAIKU_MODEL]' <<<"$out")" \
    '["strange",["ANTHROPIC_DEFAULT_OPUS_MODEL"],false,"claude-haiku-5-5"]' || { echo "$out"; _cr_teardown; return 1; }
  _cr_teardown
}

# ABSENT AND UNREADABLE ARE SAID AS THEY ARE AND NAME NOTHING: an absent file needs nothing; an unreadable one is one cel cannot tell about.
test_owner_back_says_absent_and_unreadable_and_names_nothing() {
  _cr_setup
  local out
  rm -f "$CLAUDE_CONFIG_DIR/settings.json"
  out="$(claude_route_owner_back '[]')" || { echo "$out"; _cr_teardown; return 1; }
  assert_eq "$(jq -c '[.state, .wants]' <<<"$out")" '["absent",null]' || { echo "$out"; _cr_teardown; return 1; }
  local bad
  for bad in '{ not json' '{"model":"work/opus"} {}' '[]' ''; do
    printf '%s' "$bad" >"$CLAUDE_CONFIG_DIR/settings.json"
    out="$(claude_route_owner_back '[]')" || { echo "$out"; _cr_teardown; return 1; }
    assert_eq "$(jq -c '[.state, .wants]' <<<"$out")" '["unreadable",null]' || { echo "$bad: $out"; _cr_teardown; return 1; }
  done
  _cr_teardown
}
