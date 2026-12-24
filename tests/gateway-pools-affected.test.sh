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
  done <<'ROWS'
claude-opus-5-5|refused
claude-sonnet-4-6|refused
celgw/omp/claude-opus-5-5|refused
celgw/work/claude-opus-5-5|served
celgw/personal/claude-opus-5-5|served
celgw/gone/claude-opus-5-5|refused
ompgw-claude/work/claude-opus-5-5|served
ompgw-claude/claude-opus-5-5|refused
ompgw-claude/gone/claude-opus-5-5|refused
ompgw/claude/claude-opus-5-5|refused
work/claude-opus-5-5|served
gone/claude-opus-5-5|refused
anthropic/claude-opus-5-5|refused
claude/claude-opus-5-5|refused
opus|refused
sonnet[1m]|refused
fable|refused
fable[1m]|refused
opusplan|refused
opusplan[1m]|refused
best|refused
best[1m]|refused
opus[1m]|refused
haiku|refused
haiku[1m]|refused
gpt-5.6-sol|served
celgw/omp/gpt-5.6-sol|served
celgw-codex/gpt-5.6|served
openrouter/deepseek-v4|served
|unknown
default|unknown
ROWS
  [ -z "$bad" ] || { echo "wrong answers:$bad"; return 1; }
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
  # no gateway id on either receipt. Nothing is bound to d-own's role, so it runs on the box's own login, which the apply does
  # not touch: not listed. d-bound's role has a gateway profile, so it is on the gateway since before the id was kept.
  _ga_rex d-own claude "$d" "[$start,\"--model\",\"claude-opus-5-5\"]"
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
  assert_eq "$(jq -c '[.applied, .affected]' <<<"$js")" '[true,{"runs":[],"sandboxes":[],"agents":[],"unread":[]}]' || { _ga_teardown; return 1; }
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
