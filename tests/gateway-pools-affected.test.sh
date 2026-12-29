# shellcheck shell=bash
# WHAT AN APPLY WOULD STOP SERVING (docs/gateway.md "Applying the pools"). A pipeline run's step, a sandbox agent or a box
# agent keeps the model id it was launched with, and once the pools apply the gateway refuses a bare claude id and a pool
# prefix no pool has. The apply names each of them, and asks the owner first when a run, a sandbox agent or a source it
# cannot read is in the list (never for box agents alone, which it names with the restart each needs). It applies only the
# list that was shown: --confirm <sum>, worked out again right before the first PATCH. A save on an applied box does not
# re-apply past that question. An agent's refusal stays as it is: nothing here restarts or relaunches anything.
source "$CEL_ROOT/tests/lib/gateway-helpers.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"

# Set up a box with pools configured (work: both seats, personal: the solo seat) and no apply yet.
_ga_setup() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gw_two_pools
  _gw_door_bin_stub
  : >"$T/pids"
}
# Stop the sleeping processes the receipts name, then tear the fixture down.
_ga_teardown() {
  local p
  while read -r p; do kill "$p" 2>/dev/null || true; done <"$T/pids"
  _gw_teardown
}
# A live process for a receipt: its pid and start time, read the way lib/rex.sh's _rex_live reads them.
_ga_live() {
  local pid s
  sleep 3600 &
  pid=$!
  printf '%s\n' "$pid" >>"$T/pids"
  s="$(cat "/proc/$pid/stat")"; s="${s##*) }"; set -- $s
  printf '%s %s\n' "$pid" "${20}"
}
# A live Rex receipt: name, runtime, workspace dir, the launch words it restarts with, and the spelling a claude gateway
# launch was sent under (gateway_model, when there is one).
_ga_rex() { # <name> <runtime> <workspace dir> <launch words json array> [gateway_model]
  local pid start
  read -r pid start < <(_ga_live)
  mkdir -p "$CEL_REX_STATE"
  jq -nc --arg n "$1" --arg rt "$2" --arg ws "$3" --argjson rl "$4" --arg gm "${5:-}" --argjson pid "$pid" --arg st "$start" '
    {name: $n, agent: $rt, cwd: $ws, role: "solo", workspace: $ws, product: "alpha", pane_id: ("rex/s/" + $n), backend: "rex",
     rex_session: "s", rex_block: $n, rex_scope: "session", pid: $pid, pid_start: $st, agent_status: "idle", relaunch: $rl}
    | if $gm == "" then . else .gateway_model = $gm end' >"$CEL_REX_STATE/$1.json"
  # A Claude Code process as cel's launch makes it. A row whose receipt names a gateway model (or whose role is bound to a
  # via: gateway profile, d-bound) has the launch of today: one --settings with the gateway's address and the sign-ins emptied.
  # d-route has the launch from before #956: the address in its environment, nothing in --settings. d-own has no gateway: its
  # process is the box's own login.
  if [ "$2" = claude ]; then
    local mdl gw settings=""
    # a restart line that names no model leaves it to the profile; the process has it on its line all the same
    mdl="$(jq -r 'if index("--model") == null then "" else .[index("--model") + 1] end' <<<"$4")"; mdl="${mdl:-${5:-}}"
    gw="$(gateway_client_url)"
    if [ "$1" = d-route ]; then
      _gwc_claude "$pid" "$3" "" "$mdl" "ANTHROPIC_BASE_URL=$gw"
    elif [ -n "${5:-}" ] || [ "$1" = d-bound ]; then
      settings="$(jq -nc --arg b "$gw" '{env: {ANTHROPIC_BASE_URL: $b, ANTHROPIC_AUTH_TOKEN: "", ANTHROPIC_API_KEY: ""}, apiKeyHelper: "true"}')"
      _gwc_claude "$pid" "$3" "$settings" "$mdl"
    else
      _gwc_claude "$pid" "$3" "" "$mdl"
    fi
  fi
}
# The native session of a receipt's agent, with these lines in it; the receipt names it as the hook does.
_ga_session() { # <name> <line>...
  local n="$1" f="$T/$1.jsonl"; shift
  printf '%s\n' "$@" >"$f"
  jq -c --arg f "$f" '.agent_session = {value: $f}' "$CEL_REX_STATE/$n.json" >"$T/r" && mv "$T/r" "$CEL_REX_STATE/$n.json"
}
# An answer of a session, from its running process (a minute from now) or, with a time, from before it began.
_ga_said() { # <provider> <model> [when, as date reads it]
  jq -nc --arg p "$1" --arg m "$2" --arg t "$(date -u -d "${3:-+1 minute}" +%Y-%m-%dT%H:%M:%S.000Z)" \
    '{type: "message", timestamp: $t, message: {role: "assistant", provider: $p, model: $m, content: []}}'
}

# A sandbox's receipt as the sandbox keeps it under XDG_DATA_HOME: its agent, its state and the models its token may use.
_ga_sbx() { # <id> <agent> <state> <models json array> [workspace: alpha by default]
  local d="$XDG_DATA_HOME/cel/sandbox/receipts"
  mkdir -p "$d"
  jq -nc --arg id "$1" --arg a "$2" --arg s "$3" --argjson m "$4" --arg w "${5:-alpha}" '
    {schema: 1, id: $id, owner: $a, workspace: $w, provider: "daytona", purpose: "agent", state: $s, agent: $a,
     caps: {models: $m}, usage: {}, created_at: 1, updated_at: 1, last_active_at: 1, expires_at: 9999999999, idle_secs: 0}' \
    >"$d/$1.json"
}
# The confirm sum of the list an apply would show now (a dry run changes nothing).
_ga_sum() { cmd_gateway pools --apply --dry-run --json | jq -r .confirm; }
_ga_patches() { grep -c 'auth-files/fields' "$T/curl.argv" 2>/dev/null || true; }
_ga_sha() { sha256sum <"$1" | cut -d' ' -f1; }

# THE SPELLING'S FATE. Every spelling a launch can have, against the plan's pools (work and personal keep accounts).
test_gateway_spelling_after_apply_names_each_spelling_the_gateway_would_serve_or_refuse() {
  local keep=$'work\npersonal' row s want got bad=""
  while IFS='|' read -r s want; do
    got="$(_gateway_spelling_after_apply "$s" "$keep")"
    [ "$got" = "$want" ] || bad="$bad [$s: $got, want $want]"
  done <"$CEL_ROOT/tests/fixtures/gateway-spellings.txt"
  [ -z "$bad" ] || { echo "wrong answers:$bad"; return 1; }
}

# A LIVE CLAUDE AGENT ON THE BOX'S OWN LOGIN IS REFUSED, AND THE APPLY CHANGES NOTHING. Its receipt names no gateway and its process
# sends nothing elsewhere, so it is paid for by the box's own login: the dry run refuses, names it, and says what to do; no PATCH is
# sent and no applied file is written. Once it is gone the apply goes ahead.
test_gateway_apply_refuses_a_live_claude_agent_on_the_own_login_and_changes_nothing() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' d js
  d="$(_gw_ws own-ws hustle '')"
  _ga_rex d-own claude "$d" "[$start,\"--model\",\"claude-opus-5-5\"]"
  js="$(cmd_gateway pools --apply --dry-run --json)" || true
  assert_eq "$(jq -c '[.affected.refusals[] | .name]' <<<"$js")" '["d-own"]' || { echo "$js"; _ga_teardown; return 1; }
  assert_contains "$(jq -r '.affected.refusals[0].text' <<<"$js")" "d-own would be paid for by its own login (workspace own-ws; its launch names no profile)" \
    || { echo "$js"; _ga_teardown; return 1; }
  assert_eq "$(jq -r '.applied' <<<"$js")" false || { echo "$js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.agents[] | .name]' <<<"$js")" '[]' || { echo "$js"; _ga_teardown; return 1; }
  [ "$(_ga_patches)" = 0 ] || { echo "a patch was sent"; _ga_teardown; return 1; }
  [ ! -e "$CEL_GATEWAY_STATE/pools-applied.json" ] || { echo "an applied file was written"; _ga_teardown; return 1; }
  rm -f "$CEL_REX_STATE/d-own.json"
  js="$(cmd_gateway pools --apply --dry-run --json)" || true
  assert_eq "$(jq -c '.affected.refusals' <<<"$js")" '[]' || { echo "$js"; _ga_teardown; return 1; }
  _ga_teardown
}

# A RECEIPT THAT SAYS THE GATEWAY AND A PROCESS THAT SAYS THE BOX'S OWN LOGIN: the process wins, the apply refuses, and the row says both.
test_gateway_apply_refuses_a_gateway_receipt_whose_process_is_on_the_own_login_and_says_both() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' d pid js
  d="$(_gw_ws both-ws hustle '')"
  _ga_rex d-both claude "$d" "[$start,\"--model\",\"claude-opus-5-5\"]" claude-opus-5-5
  pid="$(jq -r .pid "$CEL_REX_STATE/d-both.json")"
  _gwc_claude "$pid" "$d" "" "claude-opus-5-5"
  js="$(cmd_gateway pools --apply --dry-run --json)" || true
  assert_eq "$(jq -c '[.affected.refusals[] | .name]' <<<"$js")" '["d-both"]' || { echo "$js"; _ga_teardown; return 1; }
  assert_contains "$(jq -r '.affected.refusals[0].text' <<<"$js")" "Its receipt says it was sent to the gateway, but its process says the box's own login" \
    || { echo "$js"; _ga_teardown; return 1; }
  _ga_teardown
}

# THE RESTART LINE WORKS AS IT IS PRINTED. A pool this box does not have is taken out of its --model (the launch puts the
# rest on the workspace's pool: tests/run-cmd-rest.test.sh starts these); a model no launch puts on a pool is said to need one.
test_gateway_apply_gives_each_box_agent_a_restart_line_that_works() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' js d b
  _ga_rex a-omp omp "$T/ws-none" "[$start,\"--model\",\"celgw/omp/claude-opus-5-6\",\"--thinking\",\"low\"]"
  _ga_rex b-pi pi "$T/ws-none" "[$start,\"--model\",\"ompgw-claude/claude-opus-5-6\"]"
  _ga_rex c-gone pi "$T/ws-none" "[$start,\"--model\",\"ompgw-claude/gone/claude-opus-5-6\"]"
  _ga_rex d-bare claude "$T/ws-none" "[$start,\"--model\",\"claude-opus-5-5\"]" claude-opus-5-5
  _ga_rex d-gone claude "$T/ws-none" "[$start,\"--model\",\"gone/claude-opus-5-5\"]" gone/claude-opus-5-5
  _ga_rex d-plan claude "$T/ws-none" "[$start,\"--model\",\"opusplan\"]" opusplan
  _ga_rex d-route claude "$T/ws-none" "[$start,\"--model\",\"ompgw-claude/gone/claude-opus-5-5\"]" gone/claude-opus-5-5
  d="$(_gw_ws lane-omp hustle '')"
  # d-bound's role has a gateway profile, so it is on the gateway since before the id was kept.
  b="$(_gw_ws bound hustle $'worker_profiles:\n  gcl: { runtime: claude, model: claude-opus-5-5, via: gateway }\nrole_profiles: { solo: gcl }')"
  _ga_rex d-bound claude "$b" "[$start,\"--model\",\"claude-opus-5-5\"]"
  _ga_rex e-lane omp "$d" '["agent","start","solo","--product","alpha","--lane","e-lane"]'
  printf '{"runtime":"omp","model":"celgw/omp/claude-opus-5-6"}\n' >"$d/launch-model"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -r '.affected.agents[] | .name + ": " + (.text | split("after the apply: ")[1])' <<<"$js" | sort)" "$(cat <<'LINES'
a-omp: cel agent start orchestrator --product alpha --model celgw/claude-opus-5-6 --thinking low --restart
b-pi: cel agent start orchestrator --product alpha --model ompgw-claude/claude-opus-5-6 --restart
c-gone: cel agent start orchestrator --product alpha --model ompgw-claude/claude-opus-5-6 --restart
d-bare: cel agent start orchestrator --product alpha --model claude-opus-5-5 --restart
d-bound: cel agent start orchestrator --product alpha --model claude-opus-5-5 --restart
d-gone: cel agent start orchestrator --product alpha --model claude-opus-5-5 --restart
d-plan: cel agent start orchestrator --product alpha --model opusplan --restart; that line starts it on opusplan again, which is refused, so give it --model with a pool's own id (<pool>/<id>)
d-route: cel agent start orchestrator --product alpha --model ompgw-claude/claude-opus-5-5 --restart
e-lane: cel agent start solo --product alpha --lane e-lane --model celgw/claude-opus-5-6 --restart
LINES
)" || { _ga_teardown; return 1; }
  assert_eq "$(jq -r '.affected.agents[] | select(.name == "a-omp") | .restart' <<<"$js")" \
    "cel agent start orchestrator --product alpha --model celgw/claude-opus-5-6 --thinking low --restart" || { _ga_teardown; return 1; }
  _ga_teardown
}

# A MODEL CHOSEN IN THE SESSION IS WHAT THE AGENT RUNS, whatever its launch line and receipt still name. The line of a-switch
# starts it on a model of the Codex accounts, which the apply does not touch, and its session has been on a claude one since: it
# is listed, and its restart line names the model it is on. b-switch is the other way: its line starts it on a claude model, and its
# session has moved to a Codex id of the gateway, which it holds the key for from before the apply, so it is listed too, on that id.
# c-dark's receipt names no model at all, and its session does: it is listed, not one that cannot be told.
test_gateway_apply_judges_an_agent_by_the_model_its_session_runs() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' js
  _ga_rex a-switch pi "$T/ws-none" "[$start,\"--model\",\"ompgw-codex/gpt-6-sol\"]"
  _ga_session a-switch "$(_ga_said ompgw-codex gpt-6-sol '-2 days')" "$(_ga_said ompgw-claude claude-opus-5-6)"
  _ga_rex b-switch omp "$T/ws-none" "[$start,\"--model\",\"celgw/omp/claude-opus-5-6\"]"
  _ga_session b-switch "$(_ga_said celgw omp/claude-opus-5-6)" "$(_ga_said celgw-codex gpt-6-sol)"
  _ga_rex c-dark pi "$T/ws-none" "[$start]"
  _ga_session c-dark "$(_ga_said ompgw-claude claude-opus-5-6)"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.agents[] | [.name, .model, .restart]] | sort' <<<"$js")" \
    '[["a-switch","ompgw-claude/claude-opus-5-6","cel agent start orchestrator --product alpha --model ompgw-claude/claude-opus-5-6 --restart"],["b-switch","celgw-codex/gpt-6-sol","cel agent start orchestrator --product alpha --model celgw-codex/gpt-6-sol --restart"],["c-dark","ompgw-claude/claude-opus-5-6","cel agent start orchestrator --product alpha --restart"]]' \
    || { _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.unread, .affected.by_line]' <<<"$js")" '[[],null]' || { _ga_teardown; return 1; }
  _ga_teardown
}

# A CODEX AGENT ON THE GATEWAY IS LISTED WITH ITS OWN WORDS (b320 a1): an omp or pi agent whose line starts it on a gateway Codex id holds
# the key it had before the apply, so once the pools apply its requests are refused until it starts again. Its restart line is its own
# launch words, never respelled to a pool (a Codex id has none). An agent on the direct OpenAI route is not refused, and is not listed.
test_gateway_apply_names_a_codex_agent_on_the_gateway_with_its_own_line_and_its_codex_words() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' js
  _ga_rex a-codex omp "$T/ws-none" "[$start,\"--model\",\"celgw-codex/gpt-6-sol\"]" celgw-codex/gpt-6-sol
  _ga_rex b-codex pi "$T/ws-none" "[$start,\"--model\",\"ompgw-codex/gpt-6-sol\"]"
  _ga_rex c-native omp "$T/ws-none" "[$start,\"--model\",\"openai-codex/gpt-6-sol\"]"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.agents[] | [.name, .model, .restart]]' <<<"$js")" \
    '[["a-codex","celgw-codex/gpt-6-sol","cel agent start orchestrator --product alpha --model celgw-codex/gpt-6-sol --restart"],["b-codex","ompgw-codex/gpt-6-sol","cel agent start orchestrator --product alpha --model ompgw-codex/gpt-6-sol --restart"]]' \
    || { echo "$js"; _ga_teardown; return 1; }
  assert_eq "$(jq -r '.affected.agents[] | select(.name == "b-codex") | .text' <<<"$js")" \
    "agent b-codex (workspace ws-none): its Codex requests are refused from then on, since it holds the key from before the apply; restart it after the apply: cel agent start orchestrator --product alpha --model ompgw-codex/gpt-6-sol --restart" \
    || { echo "$js"; _ga_teardown; return 1; }
  _ga_teardown
}

# ONCE THE POOLS APPLY, A CODEX AGENT IS JUDGED BY WHEN ITS PROCESS BEGAN (b320 a1): one that began before the applied record's time still
# holds the key from before, and is listed at a re-apply; one that began after it holds the new key, and is not listed.
test_gateway_apply_with_the_pools_applied_lists_a_codex_agent_started_before_the_apply_and_not_one_after() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' js
  _ga_rex a-old omp "$T/ws-none" "[$start,\"--model\",\"celgw-codex/gpt-6-sol\"]" celgw-codex/gpt-6-sol
  sleep 2
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "the apply failed"; _ga_teardown; return 1; }
  sleep 2
  _ga_rex b-new pi "$T/ws-none" "[$start,\"--model\",\"ompgw-codex/gpt-6-sol\"]"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.agents[].name]' <<<"$js")" '["a-old"]' || { echo "$js"; _ga_teardown; return 1; }
  assert_contains "$(jq -r '.affected.agents[0].text' <<<"$js")" "its Codex requests are refused from then on, since it holds the key from before the apply" \
    || { _ga_teardown; return 1; }
  _ga_teardown
}

# THROUGH THE REAL COMMAND, as the owner runs it. bin/cel runs under set -e and this suite does not: under it the list named no running
# agent at all, with exit code 0, while every test that calls the function saw them named. So on a box with one of each kind the
# command must say, word for word, what the function says.
test_the_real_apply_command_says_what_the_function_says() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' js fn text rc=0
  _ga_rex a-omp omp "$T/ws-none" "[$start,\"--model\",\"celgw/omp/claude-opus-5-6\"]"
  _ga_rex b-pi pi "$T/ws-none" "[$start]"
  _ga_session b-pi "$(_ga_said ompgw-claude claude-opus-5-6)"
  _ga_rex c-codex pi "$T/ws-none" "[$start,\"--model\",\"ompgw-codex/gpt-6-sol\"]"
  _ga_rex d-claude claude "$T/ws-none" "[$start]" claude-opus-5-6
  _ga_rex e-unknown omp "$T/ws-none" "[$start]"
  _ga_rex f-native omp "$T/ws-none" "[$start,\"--model\",\"openai-codex/gpt-6-sol\"]"
  _ga_sbx sbx-1 g-box running '["claude-opus-5-6"]'
  js="$("$CEL_ROOT/bin/cel" gateway pools --apply --dry-run --json 2>"$T/err")" || rc=$?
  fn="$(cmd_gateway pools --apply --dry-run --json 2>/dev/null)"
  assert_eq "$rc $(jq -c '[.affected.agents[].name] | sort' <<<"$js")" '0 ["a-omp","b-pi","c-codex","d-claude"]' \
    || { cut -c1-600 "$T/err"; _ga_teardown; return 1; }
  assert_eq "$(jq -cS '.affected | {runs, sandboxes, agents, unread, by_line}' <<<"$js")" "$(jq -cS '.affected | {runs, sandboxes, agents, unread, by_line}' <<<"$fn")" \
    || { _ga_teardown; return 1; }
  assert_eq "$(jq -r .confirm <<<"$js")" "$(jq -r .confirm <<<"$fn")" || { _ga_teardown; return 1; }
  text="$("$CEL_ROOT/bin/cel" gateway pools --apply --dry-run 2>&1)"
  for rc in a-omp b-pi c-codex d-claude; do assert_contains "$text" "$rc (workspace ws-none)" || { _ga_teardown; return 1; }; done
  assert_contains "$text" "agent e-unknown" && assert_contains "$text" "sandbox sbx-1" || { _ga_teardown; return 1; }
  _ga_teardown
}

# THE LIST BEFORE THE POOLS CAN BE APPLIED (b326), by the real command, for each thing that stands in the way: the reason is said first,
# the list is whole, it ends with 1 and gives no sum, and nothing is sent.
test_the_real_dry_run_shows_its_whole_list_while_the_pools_cannot_be_applied_yet() {
  local start='"agent","start","orchestrator","--product","alpha"' fault why js text rc f
  for fault in "no default pool" "no account works" "a profile without via"; do
    _ga_setup
    _ga_rex a-omp omp "$T/ws-none" "[$start,\"--model\",\"celgw/omp/claude-opus-5-6\"]"
    _ga_rex core pi "$T/ws-none" '["agent","start","core","--model","ompgw-claude/claude-opus-5-6"]'
    _ga_rex d-claude claude "$T/ws-none" "[$start]" claude-opus-5-6
    _ga_sbx sbx-1 g-box running '["claude-opus-5-6"]'
    case "$fault" in
      "no default pool") sed -i '/^ *default_pool:/d' "$CEL_CONFIG_FILE"; why="core.pool: core would get no pool" ;;
      "no account works")
        for f in "$(gateway_auth_dir)"/claude-*.json; do jq -c '.disabled = true' "$f" >"$T/r" && cat "$T/r" >"$f"; done
        why="has no usable account" ;;
      *) _gw_ws alpha hustle "worker_profiles:
  gcl: { runtime: claude, model: claude-opus-5-5 }
role_profiles:
  orchestrator: gcl" >/dev/null; why="profile gcl runs claude on the box's own login" ;;
    esac
    rc=0; js="$("$CEL_ROOT/bin/cel" gateway pools --apply --dry-run --json 2>"$T/err")" || rc=$?
    assert_eq "$rc $(jq -c '[.ok, .confirm, .needs_confirm, ([.affected.agents[].name] | sort), .affected.sandboxes[0].id, .affected.looked.agents]' <<<"$js")" \
      '1 [false,null,false,["a-omp","core","d-claude"],"sbx-1",3]' || { echo "$fault"; cut -c1-600 "$T/err"; _ga_teardown; return 1; }
    assert_contains "$(jq -r .refused <<<"$js")" "THIS CANNOT BE APPLIED NOW, because: " && assert_contains "$(jq -r .refused <<<"$js")" "$why" \
      || { echo "$fault"; _ga_teardown; return 1; }
    # the list carries the reason itself, for the page; and it gives no sum either when an agent could not be looked at besides
    assert_contains "$(jq -r '.affected.refusals[0].text' <<<"$js")" "This cannot be applied now, because: " || { echo "$fault"; _ga_teardown; return 1; }
    js="$(_gateway_rows_sessions() { head -1; }; cmd_gateway pools --apply --dry-run --json 2>/dev/null)" || true
    assert_eq "$(jq -c '[.confirm, (.affected.refusals | length)]' <<<"$js")" '[null,2]' || { echo "$fault"; _ga_teardown; return 1; }
    js="$("$CEL_ROOT/bin/cel" gateway pools --apply --dry-run --json 2>/dev/null)" || true
    text="$("$CEL_ROOT/bin/cel" gateway pools --apply --dry-run 2>&1)" && { echo "$fault: the dry run ended with 0"; _ga_teardown; return 1; }
    assert_contains "$(grep -v '^ *$' <<<"$text" | head -1)" "THIS CANNOT BE APPLIED NOW" || { echo "$fault: $text"; _ga_teardown; return 1; }
    # what hangs on the missing default pool is said, not guessed, and only then
    f=0; [ "$fault" != "no default pool" ] || f=3
    assert_eq "$(jq '[.affected.agents[] | select(.text | contains("no pool is settled for it yet"))] | length' <<<"$js")" "$f" || { echo "$fault"; _ga_teardown; return 1; }
    # the apply itself is refused as it was
    rc=0; "$CEL_ROOT/bin/cel" gateway pools --apply >/dev/null 2>&1 || rc=$?
    assert_eq "$rc $(_ga_patches)" "1 0" || { echo "$fault"; _ga_teardown; return 1; }
    _ga_teardown
  done
}

# A Claude Code agent whose workspace has no pool, on a model with a pool's name: who would pay for it hangs on the default pool. It was
# left out of the list without a word.
test_gateway_apply_says_that_a_claude_agent_with_no_pool_settled_cannot_be_judged() {
  _ga_setup
  sed -i '/^ *default_pool:/d' "$CEL_CONFIG_FILE"
  _ga_rex d-claude claude "$T/ws-none" '["agent","start","orchestrator","--product","alpha"]' work/claude-opus-5-6
  local js; js="$("$CEL_ROOT/bin/cel" gateway pools --apply --dry-run --json 2>/dev/null)" || true
  assert_contains "$(jq -r '.affected.unread[].text' <<<"$js")" "cannot tell about agent d-claude: no pool is settled for its workspace" || { _ga_teardown; return 1; }
  _ga_teardown
}

# A LIST THAT COULD NOT LOOK IS NO LIST: one live record that is no roster row makes cel agent list fail, and the real command says so,
# refuses, and does not end with 0 - the dry run included, and not even with the sum given.
test_the_real_apply_command_refuses_when_the_agents_cannot_be_read() {
  _ga_setup
  local out js rc=0
  _ga_rex a-omp omp "$T/ws-none" '["agent","start","orchestrator","--product","alpha","--model","celgw/omp/claude-opus-5-6"]'
  jq -c 'del(.rex_block)' "$CEL_REX_STATE/a-omp.json" >"$T/r" && mv "$T/r" "$CEL_REX_STATE/a-omp.json"
  js="$("$CEL_ROOT/bin/cel" gateway pools --apply --dry-run --json 2>/dev/null)" || rc=$?
  assert_eq "$rc $(jq -c '[.ok, .affected.refusals[0].name, .affected.looked.text]' <<<"$js")" '1 [false,"the running agents",null]' || { _ga_teardown; return 1; }
  assert_contains "$(jq -r .refused <<<"$js")" "Cel could not look at every running agent (cel agent list cannot be read)" || { _ga_teardown; return 1; }
  rc=0; out="$("$CEL_ROOT/bin/cel" gateway pools --apply --confirm "$(jq -r .confirm <<<"$js")" 2>&1)" || rc=$?
  assert_eq "$rc $(_ga_patches)" "1 0" || { echo "$out"; _ga_teardown; return 1; }
  assert_contains "$out" "nothing applied: Cel could not look at every running agent" || { _ga_teardown; return 1; }
  _ga_teardown
}

# A STEP THAT FAILS WHILE AN AGENT IS JUDGED never drops it (errexit is off in the list): a Claude Code agent whose judge says nothing, or
# whose refusal cannot be written down, is a cannot-tell line or a refused apply. Then the same for a refusal that only the second look
# finds, right before the first switch: nothing is sent.
test_gateway_apply_never_drops_an_agent_when_a_step_of_its_judgement_fails() {
  _ga_setup
  declare -F claude_route_judge >/dev/null || . "$CEL_ROOT/lib/claude-route.sh"
  local js out rc=0 start='["agent","start","orchestrator","--product","alpha"]' n _looks="$T/looks" # not f: the apply has its own
  _ga_rex d-own claude "$T/ws-none" "$start"
  js="$(cmd_gateway pools --apply --dry-run --json 2>/dev/null)" || true
  assert_eq "$(jq '.affected.refusals | length' <<<"$js")" 1 || { echo "the control is not refused"; _ga_teardown; return 1; }
  for n in 0 1; do
    js="$(claude_route_judge() { return "$n"; }; cmd_gateway pools --apply --dry-run --json 2>/dev/null)" || true
    assert_eq "$(jq -r '[.affected.unread[].line] | join(",")' <<<"$js")" "agent d-own" || { echo "the judge said nothing, rc $n"; _ga_teardown; return 1; }
  done
  rc=0; js="$(_gwa_claude_row() { _GWA_REFUSALS+=(""); }; cmd_gateway pools --apply --dry-run --json 2>/dev/null)" || rc=$?
  assert_eq "$rc" 1 && assert_contains "$(jq -r .refused <<<"$js")" "the list could not be put together" || { _ga_teardown; return 1; }
  # the name that cannot be read, and a sandbox whose model gets no verdict
  _ga_sbx sbx-1 g-box running '["claude-opus-5-6"]'
  js="$(jq() { [[ "$*" != "-r .name // \"\"" ]] || return 5; command jq "$@"; }; cmd_gateway pools --apply --dry-run --json 2>/dev/null)" || true
  assert_eq "$(jq -r '[.affected.unread[].line] | join(",")' <<<"$js")" "an agent of cel agent list" || { _ga_teardown; return 1; }
  js="$(_gateway_spelling_after_apply() { return 1; }; cmd_gateway pools --apply --dry-run --json 2>/dev/null)" || true
  assert_eq "$(jq -r '[.affected.unread[].line] | join(",")' <<<"$js")" "sandbox sbx-1" || { _ga_teardown; return 1; }
  rm -f "$XDG_DATA_HOME/cel/sandbox/receipts/sbx-1.json"
  : >"$_looks"; rc=0
  out="$(_gwa_claude_row() { echo x >>"$_looks"; if [ "$(grep -c x "$_looks")" = 1 ]; then _GWA_LEFT=1
      else _GWA_REFUSALS+=('{"name":"late","text":"late would be paid for by its own login."}'); fi; }
    cmd_gateway pools --apply 2>&1)" || rc=$?
  assert_eq "$rc $(grep -c x "$_looks") $(_ga_patches)" "1 2 0" || { echo "$out"; _ga_teardown; return 1; }
  assert_contains "$out" "nothing applied: late would be paid for by its own login." || { _ga_teardown; return 1; }
  _ga_teardown
}

# An agent that cel agent list shows and the list lost on the way is the same: refused, with both counts. An empty list says how many it
# looked at, so that it cannot be taken for one that did not look.
test_gateway_apply_says_how_many_agents_it_looked_at_and_refuses_when_one_is_missing() {
  _ga_setup
  local js rc=0 start='"agent","start","orchestrator","--product","alpha"'
  _ga_rex f-native omp "$T/ws-none" "[$start,\"--model\",\"openai-codex/gpt-6-sol\"]"
  _ga_rex g-native omp "$T/ws-none" "[$start,\"--model\",\"openai-codex/gpt-6-sol\"]"
  assert_contains "$("$CEL_ROOT/bin/cel" gateway pools --apply --dry-run 2>&1)" "Looked at 2 running agents, all that cel agent list shows." || { _ga_teardown; return 1; }
  js="$(_gateway_rows_sessions() { head -1; }; cmd_gateway pools --apply --dry-run --json 2>/dev/null)" || rc=$?
  assert_eq "$rc" 1 || { _ga_teardown; return 1; }
  assert_contains "$(jq -r .refused <<<"$js")" "cel agent list shows 2 and only 1 could be looked at" || { _ga_teardown; return 1; }
  # an entry that was made and is not in the list: refused as well, with a list that says so
  _ga_rex a-omp omp "$T/ws-none" "[$start,\"--model\",\"celgw/omp/claude-opus-5-6\"]"
  rc=0; js="$(_gwa_arr_json() { printf '[]'; }; cmd_gateway pools --apply --dry-run --json 2>/dev/null)" || rc=$?
  assert_eq "$rc $(jq -c '[.affected.unread[0].line, (.affected.refusals | length)]' <<<"$js")" '1 ["the running agents",1]' || { _ga_teardown; return 1; }
  assert_contains "$(jq -r .refused <<<"$js")" "the list could not be put together" || { _ga_teardown; return 1; }
  _ga_teardown
}

# A RE-APPLY KEEPS THE FIRST APPLY'S TIME (b320 a1, first_applied_at): an agent started after the first apply and before a second holds the key
# the first gave it, so a third look does not list it; one started before the first apply is still listed.
test_gateway_apply_a_reapply_does_not_make_an_agent_started_between_two_applies_stale() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' js
  _ga_rex a-first omp "$T/ws-none" "[$start,\"--model\",\"celgw-codex/gpt-6-sol\"]" celgw-codex/gpt-6-sol
  sleep 2
  # an agent that starts while the apply runs, before the model files are rewritten, holds the old key: the writers' stub starts one,
  # without the apply's open files, or its process would go on holding the apply's lock
  eval "$(declare -f _gateway_door_refresh_writers | sed '1s/_gateway_door_refresh_writers/_ga_writers/')"
  _gateway_door_refresh_writers() {
    [ -e "$T/window" ] || { : >"$T/window"; sleep 2
      ( for fd in /proc/"$BASHPID"/fd/*; do fd="${fd##*/}"; [ "$fd" -le 2 ] || eval "exec $fd>&-"; done
        _ga_rex a-window omp "$T/ws-none" "[$start,\"--model\",\"celgw-codex/gpt-6-sol\"]" ); }
    _ga_writers
  }
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "the first apply failed"; _ga_teardown; return 1; }
  sleep 2
  _ga_rex b-mid pi "$T/ws-none" "[$start,\"--model\",\"ompgw-codex/gpt-6-sol\"]"
  sleep 2
  cmd_gateway pools --apply >"$T/second" 2>&1 || { echo "the second apply failed"; tail -5 "$T/second"; _ga_teardown; return 1; }
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.agents[].name] | sort' <<<"$js")" '["a-first","a-window"]' \
    || { jq -c '{applied_at, first_applied_at}' "$(gateway_pools_applied_file)"; tail -5 "$T/second"; _ga_teardown; return 1; }
  _ga_teardown
}

# AN OPENCODE PROFILE THAT GOES THROUGH THE GATEWAY IS NAMED, ONCE PER WORKSPACE IT IS IN (b320 a3): OpenCode cannot be started through the
# gateway after the apply yet. It is an agent entry of the list, with its workspace, and it is not in the sum the owner confirms. An OpenCode
# profile on the box's own login, and a pi profile through the gateway, are not named.
test_gateway_apply_names_each_opencode_profile_that_goes_through_the_gateway_and_no_other() {
  _ga_setup
  local before d js
  before="$(_ga_sum)"
  d="$(_gw_ws oc-ws hustle "profiles:
  oc-gw: { runtime: opencode, model: celgw/omp/claude-opus-5-6, via: gateway }
  oc-route: { runtime: opencode, model: ompgw-codex/gpt-6-sol }
  oc-own: { runtime: opencode, model: anthropic/claude-opus-5-6 }
  pi-gw: { runtime: pi, model: ompgw-claude/claude-opus-5-6, via: gateway }")"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.agents[] | [.name, .runtime, .model, .restart]]' <<<"$js")" \
    '[["profile oc-gw","opencode","celgw/omp/claude-opus-5-6",null],["profile oc-route","opencode","ompgw-codex/gpt-6-sol",null]]' \
    || { echo "$js"; _ga_teardown; return 1; }
  assert_eq "$(jq -r '.affected.agents[0].text' <<<"$js")" \
    "profile oc-gw of workspace oc-ws ($d/workspace.yaml): OpenCode cannot be started through the gateway after the apply yet; its agents need another runtime until cel can" \
    || { echo "$js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '.needs_confirm' <<<"$js")" false || { _ga_teardown; return 1; }
  assert_eq "$(_ga_sum)" "$before" || { _ga_teardown; return 1; }
  _ga_teardown
}

# AN ANSWER FROM BEFORE THE RESTART IS NOT WHAT IT RUNS: the session of an agent that was restarted on its pool ends on the old
# model until its next turn, and it is not listed again for it.
test_gateway_apply_takes_no_model_from_before_the_process_began() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' js
  _ga_rex b-pi pi "$T/ws-none" "[$start,\"--model\",\"ompgw-claude/claude-opus-5-6\"]" ompgw-claude/work/claude-opus-5-6
  _ga_session b-pi "$(_ga_said ompgw-claude claude-opus-5-6 '-1 hour')"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.agents, .affected.unread]' <<<"$js")" '[[],[]]' || { _ga_teardown; return 1; }
  # and the owner is told that its line had to answer, in the JSON and on the terminal, which asks him nothing for it
  assert_eq "$(jq -r '[.affected.by_line, .needs_confirm] | map(tostring) | join("|")' <<<"$js")" \
    "Judged by the launch line, since no answer of the session since the agent started can be read: b-pi. A model chosen there since then is not seen.|false" || { _ga_teardown; return 1; }
  assert_contains "$(cmd_gateway pools --apply --dry-run 2>&1)" "since no answer of the session since the agent started can be read: b-pi." || { _ga_teardown; return 1; }
  _ga_teardown
}

# A LONG SESSION IS READ FROM ITS END, and whole only when its last part names no model.
test_a_sessions_model_is_found_behind_a_long_tail_without_one() {
  _ga_setup
  . "$CEL_ROOT/lib/session-model.sh"
  local f="$T/long.jsonl" pad
  pad="$(printf '{"type":"custom","data":"%0600000d"}' 0)"
  { _ga_said ompgw-claude claude-opus-5-6; for _ in 1 2 3 4 5 6 7 8; do printf '%s\n' "$pad"; done; } >"$f"
  assert_eq "$(session_model_now "$f" "$(date +%s)")" ompgw-claude/claude-opus-5-6 || { _ga_teardown; return 1; }
  _ga_said ompgw-codex gpt-6-sol >>"$f"
  assert_eq "$(session_model_now "$f" "$(date +%s)")" ompgw-codex/gpt-6-sol || { _ga_teardown; return 1; }
  assert_eq "$(session_model_now "$f" "$(date -d '+1 hour' +%s)")" "" || { _ga_teardown; return 1; }
  _ga_teardown
}

# APPLIED TWICE, WITH THE RESTART BETWEEN: an agent restarted from its line is not listed again. Its words still name no pool;
# its receipt does (tests/run-cmd-agents.test.sh: a launch hands Rex the pooled model), and it is judged by that.
test_gateway_apply_does_not_list_an_agent_again_once_it_was_restarted_onto_its_pool() {
  _ga_setup
  local start='"agent","start","orchestrator","--product","alpha"' js d lane='["agent","start","solo","--product","alpha","--lane","c-lane"]'
  _ga_rex a-omp omp "$T/ws-none" "[$start,\"--model\",\"celgw/omp/claude-opus-5-6\"]"
  _ga_rex b-pi pi "$T/ws-none" "[$start,\"--model\",\"ompgw-claude/claude-opus-5-6\"]"
  d="$(_gw_ws lane-twice hustle '')"
  _ga_rex c-lane pi "$d" "$lane"
  printf '{"runtime":"pi","model":"ompgw-claude/claude-opus-5-6"}\n' >"$d/launch-model"
  js="$(cmd_gateway pools --apply --json)" || { echo "the first apply failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.applied, [.affected.agents[].name]]' <<<"$js")" '[true,["a-omp","b-pi","c-lane"]]' || { _ga_teardown; return 1; }
  # restarted from those lines
  _ga_rex a-omp omp "$T/ws-none" "[$start,\"--model\",\"celgw/claude-opus-5-6\"]" celgw/work/claude-opus-5-6
  _ga_rex b-pi pi "$T/ws-none" "[$start,\"--model\",\"ompgw-claude/claude-opus-5-6\"]" ompgw-claude/work/claude-opus-5-6
  _ga_rex c-lane pi "$d" "$lane" ompgw-claude/work/claude-opus-5-6
  js="$(cmd_gateway pools --apply --json)" || { echo "the second apply failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.applied, (.affected | {runs, sandboxes, agents, unread})]' <<<"$js")" '[true,{"runs":[],"sandboxes":[],"agents":[],"unread":[]}]' || { _ga_teardown; return 1; }
  # its pool is gone from the settings: listed, with a line that starts it on the pool its workspace has now
  _ga_rex a-omp omp "$T/ws-none" "[$start,\"--model\",\"celgw/gone/claude-opus-5-6\"]" celgw/gone/claude-opus-5-6
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.agents[] | [.name, .model, .restart]]' <<<"$js")" \
    '[["a-omp","celgw/gone/claude-opus-5-6","cel agent start orchestrator --product alpha --model celgw/claude-opus-5-6 --restart"]]' || { _ga_teardown; return 1; }
  _ga_teardown
}

# A box agent whose launch the apply would refuse is LISTED BY NAME with the restart it needs, and nothing is asked for it:
# the apply goes ahead. An agent on a served spelling is not listed at all.
test_gateway_apply_lists_a_box_agent_by_name_with_its_restart_and_asks_nothing_for_it() {
  _ga_setup
  _ga_rex alpha-lane claude "$T/ws-none" '["agent","start","solo","--product","alpha","--lane","lane","--session-backend","rex","--model","claude-opus-5-5"]' claude-opus-5-5
  _ga_rex alpha-served claude "$T/ws-none" '["agent","start","solo","--product","alpha","--lane","served","--session-backend","rex"]' "work/claude-opus-5-5"
  local js; js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[[.affected.agents[].name], .affected.runs, .affected.sandboxes, .affected.unread, .affected.agents[0].restart]' <<<"$js")" \
    '[["alpha-lane"],[],[],[],"cel agent start solo --product alpha --lane lane --session-backend rex --model claude-opus-5-5 --restart"]'
  assert_eq "$(jq -r '.needs_confirm' <<<"$js")" false
  local out rc=0
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(_ga_patches)" 3
  assert_contains "$out" "alpha-lane"
  assert_contains "$out" "--restart"
  case "$out" in *alpha-served*) echo "an agent on a served spelling was listed"; _ga_teardown; return 1 ;; esac
  _ga_teardown
}

# A sandbox agent the apply would break: without a terminal and without --confirm the apply refuses, changes nothing, says
# how to confirm, and its JSON carries the list and the sum to confirm. Nothing is patched.
test_gateway_apply_with_a_sandbox_it_would_break_refuses_without_a_terminal_and_says_how_to_confirm() {
  _ga_setup
  _ga_sbx sbx-one alpha-lane running '["claude-opus-5-5"]'
  local out rc=0 js sum
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "sbx-one"
  assert_contains "$out" "--confirm"
  [ "$(_ga_patches)" = 0 ] || { echo "a refused apply sent a PATCH"; _ga_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "a refused apply wrote the applied file"; _ga_teardown; return 1; }
  rc=0; js="$(cmd_gateway pools --apply --json)" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(jq -c '[.ok, .applied, .affected.sandboxes[0].id, .affected.runs, .needs_confirm]' <<<"$js")" '[false,false,"sbx-one",[],true]'
  assert_contains "$(jq -r '.refused' <<<"$js")" "--confirm"
  sum="$(jq -r .confirm <<<"$js")"
  assert_eq "${#sum}" 16
  assert_eq "$sum" "$(_ga_sum)"
  _ga_teardown
}

# --confirm <sum> applies the list that was shown, and only that: the PATCHes go out, the applied file is written, and the
# sandbox agent is left as it is (nothing relaunches it, so its refusal stays until its owner starts it again).
test_gateway_apply_confirm_applies_the_shown_list_and_leaves_the_agent_as_it_is() {
  _ga_setup
  _ga_sbx sbx-one alpha-lane running '["claude-opus-5-5"]'
  local sum before rc=0
  sum="$(_ga_sum)"
  before="$(_ga_sha "$XDG_DATA_HOME/cel/sandbox/receipts/sbx-one.json")"
  cmd_gateway pools --apply --confirm "$sum" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(_ga_patches)" 3
  [ -e "$(gateway_pools_applied_file)" ] || { echo "a confirmed apply did not write the applied file"; _ga_teardown; return 1; }
  assert_eq "$(_ga_sha "$XDG_DATA_HOME/cel/sandbox/receipts/sbx-one.json")" "$before"
  _ga_teardown
}

# A sum that is not the list's (a typo, or the list moved on since it was shown) applies nothing: no PATCH, the applied file
# unwritten, and the answer names the list as it is now with its sum.
test_gateway_apply_with_a_sum_for_a_list_that_changed_applies_nothing_and_shows_the_new_list() {
  _ga_setup
  _ga_sbx sbx-one alpha-lane running '["claude-opus-5-5"]'
  local js rc=0
  js="$(cmd_gateway pools --apply --json --confirm 0000000000000000)" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(jq -c '[.applied, .list_changed, .affected.sandboxes[0].id]' <<<"$js")" '[false,true,"sbx-one"]'
  assert_eq "$(jq -r .confirm <<<"$js")" "$(_ga_sum)"
  [ "$(_ga_patches)" = 0 ] || { echo "a changed list was patched"; _ga_teardown; return 1; }
  _ga_teardown
}

# The list moving between the question and the first PATCH: a sandbox starts while the apply is checking the gateway. The
# sum is worked out again right before the PATCH, so nothing is applied and the new list is shown.
test_gateway_apply_when_the_list_moves_before_the_first_patch_applies_nothing() {
  _ga_setup
  _ga_sbx sbx-one alpha-lane running '["claude-opus-5-5"]'
  local sum
  sum="$(_ga_sum)"
  mkdir -p "$T/pending"
  jq -nc '{schema: 1, id: "sbx-two", owner: "beta-lane", workspace: "alpha", provider: "daytona", purpose: "agent", state: "running",
    agent: "beta-lane", caps: {models: ["claude-sonnet-4-6"]}, usage: {}, created_at: 1, updated_at: 1, last_active_at: 1,
    expires_at: 9999999999, idle_secs: 0}' >"$T/pending/sbx-two.json"
  mv "$T/bin/curl" "$T/bin/curl.stub"
  cat >"$T/bin/curl" <<EOF
#!/usr/bin/env bash
# the first call of the apply (the gateway's health check) lands a new sandbox receipt, as a launch would
if [ ! -e "$T/moved" ]; then : >"$T/moved"; cp "$T/pending/sbx-two.json" "$XDG_DATA_HOME/cel/sandbox/receipts/sbx-two.json"; fi
exec "$T/bin/curl.stub" "\$@"
EOF
  chmod +x "$T/bin/curl"
  local js rc=0
  js="$(cmd_gateway pools --apply --json --confirm "$sum")" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(jq -c '[.applied, .list_changed]' <<<"$js")" '[false,true]'
  assert_eq "$(jq -c '[.affected.sandboxes[].id] | sort' <<<"$js")" '["sbx-one","sbx-two"]'
  [ "$(_ga_patches)" = 0 ] || { echo "the moved list was patched"; _ga_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "the moved list wrote the applied file"; _ga_teardown; return 1; }
  _ga_teardown
}

# On a terminal the apply prints what it would break and asks one plain question, default no: an empty answer applies
# nothing, a yes applies the list shown.
test_gateway_apply_asks_on_a_terminal_and_the_default_is_no() {
  _ga_setup
  _ga_sbx sbx-one alpha-lane running '["claude-opus-5-5"]'
  local cmd="$CEL_ROOT/bin/cel gateway pools --apply" out
  out="$(printf '\n' | script -qfec "$cmd" /dev/null 2>&1)" || true
  assert_contains "$out" "sbx-one"
  assert_contains "$out" "[y/N]"
  [ "$(_ga_patches)" = 0 ] || { echo "an empty answer patched"; _ga_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "an empty answer wrote the applied file"; _ga_teardown; return 1; }
  out="$(printf 'y\n' | script -qfec "$cmd" /dev/null 2>&1)" || true
  [ "$(_ga_patches)" = 3 ] || { echo "a yes did not apply the shown list (PATCHes: $(_ga_patches)): $out"; _ga_teardown; return 1; }
  _ga_teardown
}

# A source the apply cannot read is named with why, and asked about, not reported as "none": a sandbox receipt that is not
# JSON. (A registered workspace whose folder is gone is a fault the check already refuses, and is said there.)
test_gateway_apply_names_a_source_it_cannot_read_and_asks_instead_of_reporting_none() {
  _ga_setup
  mkdir -p "$XDG_DATA_HOME/cel/sandbox/receipts"
  printf '{not json' >"$XDG_DATA_HOME/cel/sandbox/receipts/bad-one.json"
  local js rc=0
  js="$(cmd_gateway pools --apply --json)" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(jq -c '[.needs_confirm, .applied]' <<<"$js")" '[true,false]'
  assert_eq "$(jq -c '[.affected.unread[].line]' <<<"$js")" '["sandbox receipt bad-one.json"]'
  assert_contains "$(jq -r '.affected.unread[0].why' <<<"$js")" "not JSON"
  [ "$(_ga_patches)" = 0 ] || { echo "an unread source was patched past"; _ga_teardown; return 1; }
  _ga_teardown
}

# A dry run says what it would break, box agents by name with their restart, and changes nothing: no PATCH, no applied file,
# the config byte for byte as it was.
test_gateway_apply_dry_run_names_what_it_would_break_and_changes_nothing() {
  _ga_setup
  _ga_sbx sbx-one alpha-lane running '["claude-opus-5-5"]'
  _ga_rex alpha-lane claude "$T/ws-none" '["agent","start","solo","--product","alpha","--lane","lane","--session-backend","rex","--model","claude-opus-5-5"]' claude-opus-5-5
  local before out rc=0
  before="$(_ga_sha "$CEL_CONFIG_FILE")"
  out="$(cmd_gateway pools --apply --dry-run 2>&1)" || rc=$?
  assert_eq "$rc" 0
  assert_contains "$out" "sbx-one"
  assert_contains "$out" "alpha-lane"
  assert_contains "$out" "--restart"
  assert_contains "$out" "nothing was changed"
  [ "$(_ga_patches)" = 0 ] || { echo "the dry run sent a PATCH"; _ga_teardown; return 1; }
  [ ! -e "$(gateway_pools_applied_file)" ] || { echo "the dry run wrote the applied file"; _ga_teardown; return 1; }
  assert_eq "$(_ga_sha "$CEL_CONFIG_FILE")" "$before"
  _ga_teardown
}

# A save on an applied box does not re-apply past the question: the save is kept, the applied pools keep their old
# membership, and the answer says what the re-apply would break and how to apply it. Nothing is patched by the save.
test_gateway_pools_set_on_an_applied_box_keeps_the_save_and_waits_for_the_apply_when_a_run_would_break() {
  _ga_setup
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "first apply failed"; _ga_teardown; return 1; }
  _ga_sbx sbx-one alpha-lane running '["personal/claude-opus-5-5"]'
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\",\"$SOLO\"],\"personal\":[]},\"default_pool\":\"work\"}" >"$T/move.json"
  local patches js rc=0
  patches="$(_ga_patches)"
  js="$(cmd_gateway pools set --file "$T/move.json" --json)" || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(jq -c '[.ok, .saved, .applied, .apply_waits, .affected.sandboxes[0].id]' <<<"$js")" '[true,true,true,true,"sbx-one"]'
  assert_eq "$(jq -r '.confirm' <<<"$js")" "$(_ga_sum)"
  assert_eq "$(_ga_patches)" "$patches"
  assert_eq "$(jq -c '.pools.personal' "$(gateway_pools_applied_file)")" "[\"$SOLO\"]"
  local out
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\",\"$SOLO\"],\"personal\":[]},\"default_pool\":\"work\"}" >"$T/move.json"
  out="$(cmd_gateway pools set --file "$T/move.json" 2>&1)" || true
  assert_contains "$out" "cel gateway pools --apply --confirm"
  _ga_teardown
}

# An agent may not apply, with --confirm or without: it is refused in the owner's words, nothing is patched, and the
# sandbox receipt is untouched.
test_gateway_apply_is_refused_to_an_agent_with_a_confirm_as_without_one() {
  _ga_setup
  _ga_sbx sbx-one alpha-lane running '["claude-opus-5-5"]'
  local sum before rc=0 out
  sum="$(_ga_sum)"
  before="$(_ga_sha "$XDG_DATA_HOME/cel/sandbox/receipts/sbx-one.json")"
  out="$(CEL_ROLE=worker cmd_gateway pools --apply --confirm "$sum" 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "owner"
  rc=0; CEL_ROLE=worker cmd_gateway pools --apply >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  [ "$(_ga_patches)" = 0 ] || { echo "an agent's apply sent a PATCH"; _ga_teardown; return 1; }
  assert_eq "$(_ga_sha "$XDG_DATA_HOME/cel/sandbox/receipts/sbx-one.json")" "$before"
  _ga_teardown
}

# A pipeline run in progress is read through the run's own record: `cel pipeline run list --json` finds it in the
# workspace, `show` names its running step and that step's agent, and the agent's receipt gives the spelling it was sent
# under. The run is listed with its step and the time its step stops (its start plus its time limit, when known).
test_gateway_apply_names_a_pipeline_run_in_progress_with_its_step_and_what_happens_to_it() {
  _ga_setup
  rt_fixture_install || { echo "no built runtime to read the run with"; _ga_teardown; return 1; }
  sample_runs "$T/samples" || { echo "the sample runs did not make"; _ga_teardown; return 1; }
  declare -F registry_add >/dev/null || . "$CEL_ROOT/lib/registry.sh"
  registry_add sample "$SAMPLE_WS" ""
  local agent
  agent="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show "$SAMPLE_PRODUCT" "$SAMPLE_LIVE" --json | jq -r '[.steps[] | select(.state == "running") | .agent][0]')"
  [ -n "$agent" ] && [ "$agent" != null ] || { echo "the live run has no running agent step"; _ga_teardown; return 1; }
  _ga_rex "$agent" claude "$SAMPLE_WS" '["agent","start","orchestrator","--product","widget","--session-backend","rex","--model","claude-opus-5-5"]' claude-opus-5-5
  local js rc=0
  js="$(cmd_gateway pools --apply --dry-run --json)" || rc=$?
  assert_eq "$rc" 0
  assert_eq "$(jq -c '[.affected.runs[].id, .affected.runs[0].agent]' <<<"$js")" "[\"$SAMPLE_LIVE\",\"$agent\"]"
  assert_contains "$(jq -r '.affected.runs[0].text' <<<"$js")" "its Claude requests are refused from then on"
  assert_contains "$(jq -r '.affected.runs[0].text' <<<"$js")" "its work is kept"
  rc=0; js="$(cmd_gateway pools --apply --json)" || rc=$?
  assert_eq "$rc" 1
  assert_eq "$(jq -c '[.applied, .needs_confirm]' <<<"$js")" '[false,true]'
  [ "$(_ga_patches)" = 0 ] || { echo "a run that would break was patched past"; _ga_teardown; return 1; }
  _ga_teardown
}

# THE RUN'S STEP ON A GATEWAY CODEX ID IS NAMED IN THE CODEX WORDS (b320 a1): the step's agent holds the key from before the apply, so the run
# line says its Codex requests are refused, not its Claude ones.
test_gateway_apply_names_a_pipeline_run_on_a_codex_id_in_the_codex_words() {
  _ga_setup
  rt_fixture_install || { echo "no built runtime to read the run with"; _ga_teardown; return 1; }
  sample_runs "$T/samples" || { echo "the sample runs did not make"; _ga_teardown; return 1; }
  declare -F registry_add >/dev/null || . "$CEL_ROOT/lib/registry.sh"
  registry_add sample "$SAMPLE_WS" ""
  local agent js
  agent="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show "$SAMPLE_PRODUCT" "$SAMPLE_LIVE" --json | jq -r '[.steps[] | select(.state == "running") | .agent][0]')"
  [ -n "$agent" ] && [ "$agent" != null ] || { echo "the live run has no running agent step"; _ga_teardown; return 1; }
  _ga_rex "$agent" omp "$SAMPLE_WS" '["agent","start","orchestrator","--product","widget","--session-backend","rex","--model","celgw-codex/gpt-6-sol"]' celgw-codex/gpt-6-sol
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_contains "$(jq -r '.affected.runs[0].text' <<<"$js")" \
    "its Codex requests are refused from then on, since it holds the key from before the apply" || { echo "$js"; _ga_teardown; return 1; }
  case "$(jq -r '.affected.runs[0].text' <<<"$js")" in *"Claude requests"*) echo "the run names Claude"; _ga_teardown; return 1 ;; esac
  _ga_teardown
}

# A lane keeps its model in <its folder>/launch-model, never in its relaunch words (run.sh _run_lane_choices_commit). Its spelling
# is that file's model when the file is for the lane's runtime. A file that cannot be read or parsed, or names no model, is cannot
# tell (never fine). A file for another runtime is not this lane's model, so the profile decides.
test_gateway_apply_reads_a_lane_launch_model_before_its_profile() {
  _ga_setup
  local d js
  d="$(_gw_ws lane-folder hustle $'worker_profiles:\n  cx: { runtime: pi, model: gpt-5.6-sol, via: gateway }')"
  _ga_rex lane-pi pi "$d" '["agent","start","solo","--product","alpha","--lane","lane-pi","--session-backend","rex","--profile","cx"]'
  printf '{"runtime":"pi","model":"ompgw-claude/claude-opus-5-6"}\n' >"$d/launch-model"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[[.affected.agents[].name], [.affected.agents[].model], .affected.unread]' <<<"$js")" \
    '[["lane-pi"],["ompgw-claude/claude-opus-5-6"],[]]' || { _ga_teardown; return 1; }
  # a launch puts the remembered model, which names no pool, on the workspace's own: the line alone is the way out
  assert_eq "$(jq -r '.affected.agents[0].text' <<<"$js")" \
    "agent lane-pi (workspace ${d##*/}): its Claude requests are refused from then on; restart it after the apply: cel agent start solo --product alpha --lane lane-pi --session-backend rex --profile cx --restart" || { _ga_teardown; return 1; }
  printf 'not json {\n' >"$d/launch-model"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_contains "$(jq -r '.affected.unread[0].text' <<<"$js")" "cannot tell about agent lane-pi" || { _ga_teardown; return 1; }
  assert_eq "$(jq -c '.affected.agents' <<<"$js")" '[]' || { _ga_teardown; return 1; }
  rm -f "$d/launch-model"; mkdir "$d/launch-model"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_contains "$(jq -r '.affected.unread[0].text' <<<"$js")" "cannot tell about agent lane-pi" || { _ga_teardown; return 1; }
  rm -rf "$d/launch-model"
  printf '{"runtime":"claude","model":"ompgw-claude/claude-opus-5-6"}\n' >"$d/launch-model"
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.affected.agents, .affected.unread]' <<<"$js")" '[[],[]]' || { _ga_teardown; return 1; }
  _ga_teardown
}

# One agent name, two live sandboxes in the run's workspace: an old codex one (sorted first) and a running Claude one. The run's
# step is refused and names the Claude sandbox. The sandbox loop does not drop it because its agent name ran: only a sandbox named
# with a run is left out of that loop.
test_gateway_apply_judges_every_sandbox_of_a_runs_agent_and_names_the_refused_one() {
  _ga_setup
  rt_fixture_install || { echo "no built runtime to read the run with"; _ga_teardown; return 1; }
  sample_runs "$T/samples" || { echo "the sample runs did not make"; _ga_teardown; return 1; }
  declare -F registry_add >/dev/null || . "$CEL_ROOT/lib/registry.sh"
  registry_add sample "$SAMPLE_WS" ""
  local agent js rc=0
  agent="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show "$SAMPLE_PRODUCT" "$SAMPLE_LIVE" --json | jq -r '[.steps[] | select(.state == "running") | .agent][0]')"
  [ -n "$agent" ] && [ "$agent" != null ] || { echo "the live run has no running agent step"; _ga_teardown; return 1; }
  _ga_sbx sbx-codex-old "$agent" stopped '["gpt-5.6-sol"]' sample
  _ga_sbx sbx-live-claude "$agent" running '["claude-opus-5-5"]' sample
  js="$(cmd_gateway pools --apply --dry-run --json)" || rc=$?
  assert_eq "$rc" 0 || { echo "$js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[[.affected.runs[] | [.id, .agent, .sandbox, .model]], .affected.sandboxes]' <<<"$js")" \
    "[[[\"$SAMPLE_LIVE\",\"$agent\",\"sbx-live-claude\",\"claude-opus-5-5\"]],[]]" || { _ga_teardown; return 1; }
  _ga_teardown
}

# The same agent name with no run: each receipt is judged on its own, so the Claude sandbox is listed and the codex one is not.
test_gateway_apply_lists_each_sandbox_of_an_agent_name_on_its_own_when_no_run_uses_it() {
  _ga_setup
  _ga_sbx sbx-codex-old alpha-lane stopped '["gpt-5.6-sol"]'
  _ga_sbx sbx-live-claude alpha-lane running '["claude-opus-5-5"]'
  local js
  js="$(cmd_gateway pools --apply --dry-run --json)" || { echo "dry run failed: $js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[[.affected.sandboxes[].id], .affected.runs]' <<<"$js")" '[["sbx-live-claude"],[]]' || { _ga_teardown; return 1; }
  _ga_teardown
}

# The confirm sum leaves out each sandbox's state. A sandbox that goes idle and stops changes the state the JSON shows, not the list
# the owner was shown: the sum is the same, and the list he confirmed still applies.
test_gateway_apply_confirm_sum_leaves_a_sandbox_state_out_so_an_idle_stop_is_not_a_changed_list() {
  _ga_setup
  _ga_sbx sbx-one alpha-lane running '["claude-opus-5-5"]'
  local before after js rc=0 r="$XDG_DATA_HOME/cel/sandbox/receipts/sbx-one.json"
  before="$(_ga_sum)"
  jq '.state = "stopped"' "$r" >"$T/sbx-one.stopped" && mv "$T/sbx-one.stopped" "$r"
  after="$(_ga_sum)"
  assert_eq "$after" "$before" || { _ga_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --apply --dry-run --json | jq -c '.affected.sandboxes[0].state')" '"stopped"' || { _ga_teardown; return 1; }
  js="$(cmd_gateway pools --apply --json --confirm "$before")" || rc=$?
  assert_eq "$rc" 0 || { echo "$js"; _ga_teardown; return 1; }
  assert_eq "$(jq -c '[.list_changed, .applied]' <<<"$js")" '[false,true]' || { _ga_teardown; return 1; }
  _ga_teardown
}

# The status says whether a re-apply waits: pools applied and a claude account in the plan whose prefix is not its pool. Not applied:
# false. A save that moves an account while a sandbox is running keeps the re-apply waiting: true. A save with nothing running
# re-applies, and it is false again.
test_gateway_pools_json_says_apply_waits_when_applied_and_a_prefix_would_change() {
  _ga_setup
  assert_eq "$(cmd_gateway pools --json | jq -c .apply_waits)" false || { _ga_teardown; return 1; }
  cmd_gateway pools --apply >/dev/null 2>&1 || { echo "first apply failed"; _ga_teardown; return 1; }
  assert_eq "$(cmd_gateway pools --json | jq -c .apply_waits)" false || { _ga_teardown; return 1; }
  _ga_sbx sbx-one alpha-lane running '["personal/claude-opus-5-5"]'
  printf '%s' "{\"pools\":{\"work\":[\"$SEAT1\",\"$SEAT2\",\"$SOLO\"],\"personal\":[]},\"default_pool\":\"work\"}" >"$T/move.json"
  cmd_gateway pools set --file "$T/move.json" --json >/dev/null 2>&1 || true
  assert_eq "$(cmd_gateway pools --json | jq -c '[.applied, .apply_waits]')" '[true,true]' || { _ga_teardown; return 1; }
  rm -f "$XDG_DATA_HOME/cel/sandbox/receipts/sbx-one.json"
  cmd_gateway pools set --file "$T/move.json" --json >/dev/null 2>&1 || true
  assert_eq "$(cmd_gateway pools --json | jq -c '[.applied, .apply_waits]')" '[true,false]' || { _ga_teardown; return 1; }
  _ga_teardown
}

# A PROGRAM RUNNING NOW THAT CEL DID NOT START, BESIDE ONE OF CEL'S AGENTS (b286 a1). The list names the program by its unit, with its
# pid and its folder, and what to write in its settings. Cel's agent, which holds the key too, is not named. The list says how many Claude
# requests without a pool came from programs cel did not start, with their models, first and last, and says what it cannot tell, once.
test_gateway_apply_lists_one_program_running_now_beside_one_cel_agent_and_says_what_it_cannot_tell() {
  _ga_setup
  local key agent_pid pid text js
  key="$(cat "$(gateway_state_dir)/api-key")"
  _ga_rex example-agent pi "$T/ws-agent" '["agent","start","solo","--product","alpha","--model","work/claude-opus-5-5"]'
  agent_pid="$(jq -r .pid "$CEL_REX_STATE/example-agent.json")"
  _gwc_proc "$agent_pid" 1 pi "$T/ws-agent" - "OMP_GATEWAY_TOKEN=$key"
  _gwc_connect "$agent_pid" pi
  pid=2001
  _gwc_proc "$pid" 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$key"
  _gwc_connect "$pid" example-mesh
  _gwc_lcp "2026-12-01 09:14:02" b0000101 "lcp:v1:aaaa" claude-opus-5-5
  _gwc_lcp "2026-12-02 10:00:00" b0000102 "lcp:v1:bbbb" claude-opus-5-5
  _gwc_sel "2026-12-27 22:05:51" b0000103 "lcp:v1:cccc" claude-opus-5-5
  text="$(cmd_gateway pools --apply --dry-run 2>&1)" || { echo "the dry run failed: $text"; _ga_teardown; return 1; }
  assert_contains "$text" "example-mesh.service (pid $pid, folder $T/mesh) is running and is not started by cel. Its Claude requests without a pool are refused once the pools apply. Its settings need a Claude model with a pool before it, such as work/claude-opus-5-5; cel does not change them." \
    || { _ga_teardown; return 1; }
  assert_contains "$text" "3 Claude requests without a pool came from programs cel did not start, in the gateway's log: claude-opus-5-5 (3). The first was 2026-12-01 09:14:02 and the last 2026-12-27 22:05:51. The gateway's log goes back to 2026-11-20 08:00:01." \
    || { _ga_teardown; return 1; }
  assert_eq "$(grep -c 'Cel cannot tell from the log' <<<"$text")" 1 || { _ga_teardown; return 1; }
  case "$text" in *"example-agent (pid"*|*"example-agent is running"*) echo "the cel agent is named as a program"; _ga_teardown; return 1 ;; esac
  js="$(cmd_gateway pools --apply --dry-run --json)"
  assert_eq "$(jq -c '[(.affected.programs | length), .affected.programs[0].name, .affected.programs[0].pid, .needs_confirm]' <<<"$js")" \
    "[1,\"example-mesh.service\",$pid,true]" || { echo "$js"; _ga_teardown; return 1; }
  _ga_teardown
}

# THE OWNER'S WORD ON A PROGRAM (b286 a1): with a program running that cel did not start, the apply asks for the sum of the list it was
# shown. Without the sum it changes nothing and says so; with the sum shown, it applies that list.
test_gateway_apply_with_a_program_running_now_needs_the_owner_word_and_applies_only_the_list_shown() {
  _ga_setup
  local key sum out rc=0
  key="$(cat "$(gateway_state_dir)/api-key")"
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$key"
  _gwc_connect 2001 example-mesh
  sum="$(_ga_sum)"
  out="$(cmd_gateway pools --apply 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _ga_teardown; return 1; }
  assert_contains "$out" "--confirm $sum" || { _ga_teardown; return 1; }
  assert_eq "$(_ga_patches)" 0 || { _ga_teardown; return 1; }
  rc=0
  out="$(cmd_gateway pools --apply --confirm "$sum" 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _ga_teardown; return 1; }
  assert_eq "$(_ga_patches)" 3 || { echo "patches: $(_ga_patches)"; _ga_teardown; return 1; }
  _ga_teardown
}

# THE SUM IS THE LIST'S WORDS, NOT ITS CHURN (b286 a1). A program is confirmed by its name and its folder: the same program under a new
# pid, with more requests in the log, is the same list, so the sum holds. A program in another folder is a changed list, so the sum moves.
test_gateway_apply_sum_names_a_program_by_name_and_folder_and_not_by_its_pid_or_its_request_count() {
  _ga_setup
  local key s1 s2 s3
  key="$(cat "$(gateway_state_dir)/api-key")"
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$key"
  _gwc_connect 2001 example-mesh
  s1="$(_ga_sum)"
  rm -rf "$T/proc/2001"
  _gwc_proc 2002 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$key"
  _gwc_connect 2002 example-mesh
  _gwc_lcp "2026-12-01 09:14:02" b0000201 "lcp:v1:aaaa" claude-opus-5-5
  s2="$(_ga_sum)"
  assert_eq "$s2" "$s1" || { echo "a new pid and a request moved the sum: $s1 -> $s2"; _ga_teardown; return 1; }
  rm -rf "$T/proc/2002"
  _gwc_proc 2003 1 example-mesh "$T/mesh-two" example-mesh.service "OMP_GATEWAY_TOKEN=$key"
  s3="$(_ga_sum)"
  [ "$s3" != "$s1" ] || { echo "a program in another folder did not move the sum"; _ga_teardown; return 1; }
  _ga_teardown
}

# A LOG THAT CANNOT BE READ IS SAID ON THE LIST (b286 a2): a gateway in a pane keeps no unit log. The list says so as an unread line, shows
# no count of requests, and asks for the owner's word. Nothing reads as none.
test_gateway_apply_a_log_that_cannot_be_read_is_an_unread_line_and_shows_no_count() {
  _ga_setup
  touch "$T/unit.inactive"
  local text js
  text="$(cmd_gateway pools --apply --dry-run 2>&1)" || { echo "$text"; _ga_teardown; return 1; }
  assert_contains "$text" "cannot tell about the gateway's log: the gateway runs in a pane, so its log is not kept where cel can read it" \
    || { _ga_teardown; return 1; }
  case "$text" in *"Claude requests without a pool came from"*|*"No Claude request without a pool"*) echo "a count is shown: $text"; _ga_teardown; return 1 ;; esac
  js="$(cmd_gateway pools --apply --dry-run --json)"
  assert_eq "$(jq -c '[.affected.requests, .affected.cannot_tell, .needs_confirm]' <<<"$js")" '[null,null,true]' || { echo "$js"; _ga_teardown; return 1; }
  _ga_teardown
}

# THE KEY IS NOT IN THE LIST, ITS JSON OR ITS REFUSAL, OR IN ANY FILE THE LOOK WRITES (b286 a4): the fixture key is in a program's environment
# and an agent's; the text, the JSON and a refused apply hold none of it, and nothing written after the look holds it either.
test_gateway_apply_list_shows_no_key_in_its_text_its_json_or_its_refusal() {
  _ga_setup
  local key o="$T/look" written leaked=""
  key="$(cat "$(gateway_state_dir)/api-key")"
  _ga_rex example-agent pi "$T/ws-agent" '["agent","start","solo","--product","alpha","--model","work/claude-opus-5-5"]'
  local agent_pid; agent_pid="$(jq -r .pid "$CEL_REX_STATE/example-agent.json")"
  _gwc_proc "$agent_pid" 1 pi "$T/ws-agent" - "OMP_GATEWAY_TOKEN=$key"
  _gwc_connect "$agent_pid" pi
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$key"
  _gwc_connect 2001 example-mesh
  _gwc_lcp "2026-12-01 09:14:02" b0000301 "lcp:v1:aaaa" claude-opus-5-5
  touch "$T/marker"; sleep 1
  cmd_gateway pools --apply --dry-run >"$o.text" 2>&1 || true
  cmd_gateway pools --apply --dry-run --json >"$o.json" 2>&1 || true
  cmd_gateway pools --apply --json >"$o.refusal" 2>&1 || true
  grep -q 'example-mesh.service' "$o.text" || { echo "the list does not name the program"; _ga_teardown; return 1; }
  written="$(find "$T" -type f -newer "$T/marker" -print | sort)"
  while IFS= read -r f; do [ -n "$f" ] && grep -qF -- "$key" "$f" && leaked="$leaked $f"; done <<<"$written"
  _ga_teardown
  [ -z "$leaked" ] || { echo "the key is in:$leaked"; return 1; }
}
