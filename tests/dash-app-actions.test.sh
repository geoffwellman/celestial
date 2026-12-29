# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/dash-app-helpers.sh"

# THE RUNS SCREEN'S FEEDS, on runs made through the real `cel pipeline`
# (tests/lib/pipeline-sample-run.sh) and read back through it by the real
# server: each run where the CLI says it is, a halted run's card, and a run
# or workspace that is not there refused, never drawn as no runs. A step's
# terminal is its agent's in THE RUN'S workspace: Herdr (a stub here) holds a
# widget-orch standing in another workspace, listed first, and the run's own.
test_dash_app_runs_feed_reads_real_runs_through_cel() {
  export CEL_DASH_AGENTS_TTL_MS=300  # the test swaps the roster stub; presence is read on this short pace
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  mkdir -p "$T/bin" "$T/other/repos/widget" "$SAMPLE_WS/repos/widget"
  _da_roster() { # <row>... : Herdr's agents, each <pane>=<cwd>, all named widget-orch
    local r rows=()
    for r in "$@"; do rows+=("$(jq -cn --arg p "${r%%=*}" --arg c "${r#*=}" '{name: "widget-orch", agent: "omp", agent_status: "working", cwd: $c, pane_id: $p, workspace_id: "w1"}')"); done
    jq -cn '{result: {agents: $ARGS.positional | map(fromjson)}}' --args "${rows[@]}" >"$T/roster.json"
  }
  _da_roster "w2:p1=$T/other/repos/widget" "w1:p1=$SAMPLE_WS/repos/widget"
  cat >"$T/bin/herdr" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  'agent list') cat "$T/roster.json" ;;
  'workspace list') printf '{"result":{"workspaces":[]}}\n' ;;
  'pane read') if [ "\$3" = w1:p1 ]; then echo "the sample run's review"; else echo "another workspace's widget"; fi ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  trap '_da_down' EXIT
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  local i body
  for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/runs?ws=sample")"
    [ "$(jq '.runs | length' <<<"$body")" = 4 ] && break; sleep 0.5
  done
  [ "$(jq '.runs | length' <<<"$body")" = 4 ] || { echo "runs feed: $body"; _da_down; return 1; }
  # live runs (running, waiting, halted) before the finished one
  assert_eq "$(jq -c '[.runs[:3][] | "\(.id):\(.status)"] | sort' <<<"$body")" \
    "$(jq -cn --arg h "$SAMPLE_HALTED" --arg l "$SAMPLE_LIVE" --arg w "$SAMPLE_WAITING" '["\($h):halted", "\($l):running", "\($w):waiting"] | sort')"
  assert_eq "$(jq -r '.runs[3] | "\(.id):\(.status)"' <<<"$body")" "$SAMPLE_DONE:done"
  assert_eq "$(jq -c '[.products[] | "\(.name):\(.pipeline)"], .unavailable' <<<"$body" | tr -d '\n')" '["widget:valid"][]'
  # the waiting run names the card it waits on, the one `cel pipeline` gives
  assert_eq "$(jq -r ".runs[] | select(.id == \"$SAMPLE_WAITING\") | .card" <<<"$body")" "$(_sample_card "$SAMPLE_WAITING")"
  # each row carries its steps' states, who started it, its budget and its active time, read from the same `run list`
  assert_eq "$(jq -c '[.runs[] | ((.steps | length) > 0) and (.start | length > 0) and (.budget_usd != null) and (.active_secs != null)] | unique' <<<"$body")" '[true]'
  assert_eq "$(jq -c ".runs[] | select(.id == \"$SAMPLE_LIVE\") | .steps" <<<"$body")" '["returned","returned","running","pending","pending","pending"]'
  body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/run?ws=sample&product=widget&id=$SAMPLE_LIVE")"
  assert_eq "$(jq -c '[.status, .at, ([.steps[] | "\(.id):\(.state)"] | join(" "))]' <<<"$body")" \
    '["running","review","intake:returned implement:returned review:running qa:pending checkpoint:pending land:pending"]'
  assert_eq "$(jq -r '.steps[] | select(.id == "review") | .agent' <<<"$body")" widget-orch
  assert_eq "$(jq -r '.steps[] | select(.id == "review") | [.takes[] | select(.name == "head") | .from] | .[0]' <<<"$body")" implement
  body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/run?ws=sample&product=widget&id=$SAMPLE_HALTED")"
  assert_eq "$(jq -r .status <<<"$body")" halted
  assert_eq "$(jq -r .halt_card <<<"$body")" "$(_sample_card "$SAMPLE_HALTED")"
  # the review step's terminal: the run's own widget-orch, never the other
  # workspace's listed before it; with only that one, none is shown
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=sample&product=widget&id=$SAMPLE_LIVE&step=review"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.text // empty' <<<"$body")" != "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.agent, .backend, .text, .open.command]' <<<"$body")" '["widget-orch","herdr","the sample run'"'"'s review","herdr pane focus w1:p1"]'
  _da_roster "w2:p1=$T/other/repos/widget"
  for i in $(seq 1 60); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.text // empty' <<<"$body")" = "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.agent, .text, .note, .open]' <<<"$body")" '["widget-orch",null,"widget-orch is not running on this box now.",null]'
  # a run that is not there, and a workspace that is not this box's
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/run?ws=sample&product=widget&id=261208-000000-ffff")" "404"
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/runs?ws=nope")" "400"
  _da_down
}

# A CEL THAT REFUSES TO READ THE RUNS (its runtime and checkout differ) through the real server: the
# refusal is named once, in one sentence, when every unavailable workspace was refused for that reason; the
# dashboard's own workspace, when its config has no name, is named by its folder, never "undefined".
test_dash_app_runs_feed_names_a_cel_refusal_once_and_never_undefined() {
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  mkdir -p "$T/bin" "$T/alpha" "$T/beta" "$T/own"
  printf '#!/usr/bin/env bash\necho "mise WARN: something unrelated" >&2\necho "cel: runtime is 1a2b3c4d5e6f, checkout is 9f8e7d6c5b4a - cel update has not finished; retry once it has (cel update)" >&2\nexit 1\n' >"$T/bin/cel"
  chmod +x "$T/bin/cel"
  printf 'workspaces:\n  alpha: {path: "%s"}\n  beta: {path: "%s"}\n' "$T/alpha" "$T/beta" >"$T/registry.yaml"
  printf 'name: alpha\n' >"$T/alpha/workspace.yaml"
  printf 'name: beta\n' >"$T/beta/workspace.yaml"
  printf 'name: own\n' >"$T/own/workspace.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  # the config names no workspace: the dashboard's own folder is listed as "own", never as an unnamed entry
  CEL_DASH_CEL="$T/bin/cel" _dash_launch "$T/dash.log" \
    "{\"wsdir\":\"$T/own\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[]}" "$T/bin:$PATH" || return 1
  local i body
  for i in $(seq 1 30); do
    curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3
  done
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/runs?ws=all")"
    [ "$(jq '.unavailable | length' <<<"$body")" = 3 ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '.workspaces' <<<"$body")" '["own","alpha","beta"]' || { _da_down; return 1; }
  assert_eq "$(jq -c '.unavailable' <<<"$body")" '["runs:own","runs:alpha","runs:beta"]' || { _da_down; return 1; }
  assert_eq "$(jq -r '.refusal' <<<"$body")" "cel needs updating: runtime is 1a2b3c4d5e6f, checkout is 9f8e7d6c5b4a. Run cel update." || { _da_down; return 1; }
  _da_down
}

# THE SHARED AGENTS PANEL'S FEED, through the real server and a stand-in
# `cel shared list --json`: the box's agents as cel gives them, whatever the
# page's workspace; a box file that is not valid, and a cel that gives no
# answer, each said in cel's words - never drawn as no shared agents. A step
# a shared agent owns has no terminal of its own until its job is launched,
# and its note says so (not "a recurring job").
test_dash_app_shared_feed_reads_cel_shared_list_and_says_what_failed() {
  export CEL_DASH_RUNS_TTL_MS=300
  _da_boot
  local d="$T/bin" body i
  jq '{file, agents}' "$CEL_ROOT/tests/fixtures/dash-v2/shared.json" > "$d/shared.json"
  printf '%s\n' '{"file":"/box/agents.yaml","agents":[],"error":"the box'"'"'s shared agents file (/box/agents.yaml) agents[0].kind: \"judge\" is not reviewer or qa - see cel shared validate"}' > "$d/invalid.json"
  jq -n '{product: "widget", id: "261211-100200-a1b2", status: "running", at: "review", log: [], steps: [
    {id: "review", kind: "agent", lifespan: "long-lived", owner: "shared:reviewer", state: "queued", agent: "widget-pr-7-review"},
    {id: "qa", kind: "agent", lifespan: "long-lived", owner: "shared:qa", state: "pending", agent: null}]}' > "$d/run.json"
  cat > "$d/cel" <<'SH'
#!/usr/bin/env bash
d="${0%/*}"
case "$1 $2 $3" in
  'shared list --json')
    case "$(cat "$d/mode" 2>/dev/null)" in
      invalid) cat "$d/invalid.json"; exit 1 ;;
      none) echo "cel shared list: the box's records could not be read" >&2; exit 1 ;;
      *) cat "$d/shared.json" ;;
    esac ;;
  'pipeline run show') cat "$d/run.json" ;;
  *) printf '[]' ;;
esac
SH
  ask() { body="$(curl -sf -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/shared${1:-}")"; }
  ask '?ws=alpha'
  assert_eq "$(jq -c '[[.agents[] | "\(.name):\(.state)"], (.agents[0].jobs | map(.run)), [.agents[0].queue[] | "\(.product):\(.waiting)"], .error, .loading]' <<<"$body")" \
    '[["reviewer:taking jobs","qa:stopped by the owner at 2026-12-08T09:45:00+00:00 (\"box work\")"],["261208-094000-b7c8"],["widget:2","gadget:1"],null,[]]' || { _da_down; return 1; }
  echo invalid > "$d/mode"
  for i in $(seq 1 20); do sleep 0.4; ask; [ "$(jq -r '.error // empty' <<<"$body")" != "" ] && break; done
  assert_eq "$(jq -c '[.agents, .error]' <<<"$body")" \
    '[[],"the box'"'"'s shared agents file (/box/agents.yaml) agents[0].kind: \"judge\" is not reviewer or qa - see cel shared validate"]' || { _da_down; return 1; }
  echo none > "$d/mode"
  for i in $(seq 1 20); do sleep 0.4; ask; [ "$(jq -r '.error' <<<"$body")" = "the box's records could not be read" ] && break; done
  assert_eq "$(jq -c '[.agents, .error]' <<<"$body")" '[[],"the box'"'"'s records could not be read"]' || { _da_down; return 1; }
  # a shared step's terminal: queued, its job's session is not made yet; not
  # queued yet, a session is made for each job
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=alpha&product=widget&id=261211-100200-a1b2&step"
  assert_eq "$(curl -sf -m 20 "$pane=review" | jq -r .note)" \
    "review is queued for shared:reviewer: its job's session is made when the box's dispatcher launches the job."
  assert_eq "$(curl -sf -m 20 "$pane=qa" | jq -r .note)" \
    "Its owner is the shared agent shared:qa: a session is made for each of its jobs, once the step's job is queued and launched."
  _da_down
}

# A FAILED STEP'S OUTPUT IS REDACTED IN THE STEPS PANE: `cel pipeline run output` gives the last lines a failed step's last
# round wrote, on stdout and on stderr; a secret-looking token in either comes back masked, and the raw token appears nowhere in
# the pane's answer. The tokens are built here, so no token-shaped literal is in the repo.
test_dash_app_failed_step_output_is_redacted_in_the_steps_pane() {
  export CEL_DASH_RUNS_TTL_MS=300
  _da_boot
  local d="$T/bin" body i out_tok err_tok id=261219-100000-f00d
  out_tok="sk-$(printf 'o%.0s' {1..24})"
  err_tok="ghp_$(printf 'e%.0s' {1..36})"
  jq -n --arg id "$id" '{product: "widget", id: $id, status: "halted", at: "build", log: [], steps: [
    {id: "build", kind: "script", run: "make widget", lifespan: "one-time", state: "failed", agent: null}]}' > "$d/run.json"
  jq -n --arg id "$id" --arg o "building widget"$'\n'"sent $out_tok" --arg e "push: auth as $err_tok" \
    '{product: "widget", id: $id, step: "build", round: 1, stdout: $o, stderr: $e}' > "$d/output.json"
  cat > "$d/cel" <<'SH'
#!/usr/bin/env bash
d="${0%/*}"
case "$1 $2 $3" in
  'pipeline run show') cat "$d/run.json" ;;
  'pipeline run output') cat "$d/output.json" ;;
  *) printf '[]' ;;
esac
SH
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=alpha&product=widget&id=$id&step=build"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.text // empty' <<<"$body")" != "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.step, .round, .text]' <<<"$body")" \
    '["build",null,"building widget\nsent [redacted]\npush: auth as [redacted]"]' || { _da_down; return 1; }
  assert_eq "$(grep -cF -e "$out_tok" -e "$err_tok" <<<"$body")" 0 || { _da_down; return 1; }
  _da_down
}

# A FAILED AGENT STEP WRITES NO OUTPUT FILE: its pane says so and shows its terminal, if its agent is on the box; the output is read only for a script step
test_dash_app_a_failed_agent_step_says_it_keeps_no_output_file() {
  export CEL_DASH_RUNS_TTL_MS=300
  _da_boot
  local d="$T/bin" body i id=261219-100000-f00d
  jq -n --arg id "$id" '{product: "widget", id: $id, status: "halted", at: "review", log: [], steps: [
    {id: "review", kind: "agent", lifespan: "long-lived", owner: "widget-orch", state: "failed", agent: "widget-orch"}]}' > "$d/run.json"
  cat > "$d/cel" <<'SH'
#!/usr/bin/env bash
d="${0%/*}"
case "$1 $2 $3" in
  'pipeline run show') cat "$d/run.json" ;;
  'pipeline run output') echo "the output of an agent step must not be read" >&2; exit 1 ;;
  *) printf '[]' ;;
esac
SH
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=alpha&product=widget&id=$id&step=review"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.note // empty' <<<"$body")" != "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.step, .note, (.output_note | startswith("An agent step keeps no output file")), .text]' <<<"$body")" \
    '["review","widget-orch is not running on this box now.",true,null]' || { _da_down; return 1; }
  _da_down
}

# A REFUSED OR FAILED OUTPUT READ SAYS WHY: a script step whose output cel refuses names cel's reason, not "wrote no output"
test_dash_app_a_refused_output_read_says_why_there_is_no_output() {
  export CEL_DASH_RUNS_TTL_MS=300
  _da_boot
  local d="$T/bin" body i id=261219-100000-f00d
  jq -n --arg id "$id" '{product: "widget", id: $id, status: "halted", at: "build", log: [], steps: [
    {id: "build", kind: "script", run: "make widget", lifespan: "one-time", state: "failed", agent: null}]}' > "$d/run.json"
  cat > "$d/cel" <<'SH'
#!/usr/bin/env bash
d="${0%/*}"
case "$1 $2 $3" in
  'pipeline run show') cat "$d/run.json" ;;
  'pipeline run output') printf '%s\n' '{"product":"widget","id":"261219-100000-f00d","step":"build","refused":"cel pipeline run output: the output of the run is for the owner only, and this is an agent (widget-orch) - nothing read"}'; exit 1 ;;
  *) printf '[]' ;;
esac
SH
  local pane="http://127.0.0.1:$DASH_PORT/api/v2/run-pane?ws=alpha&product=widget&id=$id&step=build"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "$pane")"
    [ "$(jq -r '.note // empty' <<<"$body")" != "" ] && break; sleep 0.5
  done
  assert_eq "$(jq -r .note <<<"$body")" \
    "cel pipeline run output: the output of the run is for the owner only, and this is an agent (widget-orch) - nothing read" || { _da_down; return 1; }
  _da_down
}

test_dash_app_pipelines_read_check_and_save_through_cel() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local F="$SAMPLE_WS/.cel/pipelines/widget.yaml" good body tok want draft i
  good="$(cat "$F")"
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/pipelines?ws=sample")"
    [ "$(jq -r '.loading | length' <<<"$body")" = 0 ] && break; sleep 0.5
  done
  assert_eq "$(jq -c '[.products[] | "\(.name):\(.pipeline)"]' <<<"$body")" '["widget:valid","gadget:none"]' || { _da_down; return 1; }
  # widget's file as cel reads it: the text as written, the steps as validate reads them
  body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/pipeline?ws=sample&product=widget")"
  assert_eq "$(jq -r .text <<<"$body")" "$good" || { _da_down; return 1; }
  assert_eq "$(jq -c '[.valid, .problems, [.pipeline.steps[].id], .example]' <<<"$body")" \
    "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline validate widget --json | jq -c '[.[0].valid, .[0].problems, [.[0].pipeline.steps[].id], null]')" || { _da_down; return 1; }
  # gadget has none: Celestial's documented example, read by cel
  body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/pipeline?ws=sample&product=gadget")"
  assert_eq "$(jq -c '[.text, (.example.pipeline.steps | map(.id)), (.example.text | split("\n") | index("pipeline: celestial") != null)]' <<<"$body")" \
    '[null,["intake","implement","review","qa","checkpoint","land"],true]' || { _da_down; return 1; }
  # a draft with an unknown key: the same lines `cel pipeline validate` prints for it in that file
  draft="$(sed 's/^    run: cel pr land {pr}$/&\n    colour: blue/' "$F")"
  printf '%s\n' "$draft" >"$F"
  want="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline validate widget 2>&1 | grep -v ': not valid - ')" || true
  printf '%s\n' "$good" >"$F"
  [ -n "$want" ] || { echo "validate found nothing wrong with the draft"; _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/pipeline/check "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 409 || { _da_down; return 1; }
  assert_eq "$(jq -r --arg f "$F" '.problems[] | "\($f): \(.field): \(.reason)"' "$T/body")" "$want" || { _da_down; return 1; }
  # save: refused without the page's token, and while invalid; the file as it was
  assert_eq "$(_da_pl_post /api/v2/pipeline/save "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')")" 403 || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/pipeline/save "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 409 || { _da_down; return 1; }
  assert_eq "$(cat "$F")" "$good" || { _da_down; return 1; }
  # a valid one is written whole, and the feeds read it back
  draft="$(sed 's/budget_usd: 6/budget_usd: 7/' "$F")"
  assert_eq "$(_da_pl_post /api/v2/pipeline/save "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.saved, .valid]' "$T/body")" '[true,true]' || { _da_down; return 1; }
  assert_eq "$(cat "$F")" "$draft" || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/pipeline?ws=sample&product=widget" | jq -c '.pipeline.limits.budget_usd == 7')" true || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # a dashboard an agent started saves nothing: cel refuses its agent
  printf '%s\n' "$good" >"$F"
  CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/pipeline/save "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "widget's pipeline is the owner's to save, and this is an agent (widget-orch) - nothing written" || { _da_down; return 1; }
  assert_eq "$(cat "$F")" "$good" || { _da_down; return 1; }
  # it may still check one
  assert_eq "$(_da_pl_post /api/v2/pipeline/check "$(jq -nc --arg t "$draft" '{ws: "sample", product: "widget", text: $t}')" "$tok")" 200 || { _da_down; return 1; }
  _da_down
}

# START RUN, through the real `cel pipeline run start` and the real server,
# on the sample workspace: the owner's dashboard makes the owner's ask a run
# of widget at its first step, started and written by owner; refused without
# the page's token, for a product with no pipeline file, and when the
# dashboard is an agent's - no run made for any of them.
test_dash_app_pipelines_start_run_through_cel() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local R="$SAMPLE_WS/.cel/runs/widget" ask tok before id i
  ask='{"ws": "sample", "product": "widget", "request": "Export the audit log"}'
  before="$(ls "$R")"
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  # refused without the page's token, and for a product with no file
  assert_eq "$(_da_pl_post /api/v2/pipeline/start "$ask")" 403 || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/pipeline/start '{"ws": "sample", "product": "gadget", "request": "Export the audit log"}' "$tok")" 403 || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "cel pipeline run start: gadget has no pipeline file" || { _da_down; return 1; }
  assert_eq "$(ls "$R")" "$before" || { _da_down; return 1; }
  # the owner's dashboard: a run at widget's first step, his
  assert_eq "$(_da_pl_post /api/v2/pipeline/start "$ask" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  id="$(jq -r .id "$T/body")"
  assert_eq "$(jq -c '[.ws, .product, .at]' "$T/body")" '["sample","widget","intake"]' || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id" --json | jq -c '[.status, .at, .start, .created_by, .input.request]')" \
    '["new","intake","owner","owner","Export the audit log"]' || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # a dashboard an agent started starts nothing: cel refuses its agent
  before="$(ls "$R")"
  CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/pipeline/start "$ask" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "starting a run of widget from an ask is the owner's, and this is an agent (widget-orch) - no run started" || { _da_down; return 1; }
  assert_eq "$(ls "$R")" "$before" || { _da_down; return 1; }
  _da_down
}

# b108: the outcome header a pipeline write's refusal carries. An agent's dashboard asking for a run, or saving a draft,
# is refused by cel in its words (403): the header says `refused`, so the page shows the words and never "not sure".
# (The no-answer case, cel stopped or silent, needs a stub cel and is not checked by this shell test.)
test_dash_app_pipeline_writes_refused_by_cel_say_refused_in_the_outcome_header() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local tok hdr i
  CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  hdr="$(curl -s -m 20 -o /dev/null -D - -X POST -H 'content-type: application/json' -H "x-cel-csrf: $tok" \
    -d '{"ws": "sample", "product": "widget", "request": "Export the audit log"}' "http://127.0.0.1:$DASH_PORT/api/v2/pipeline/start" | tr -d '\r')"
  assert_contains "$hdr" "HTTP/1.1 403" || { echo "$hdr"; _da_down; return 1; }
  assert_contains "$hdr" "x-cel-outcome: refused" || { echo "$hdr"; _da_down; return 1; }
  hdr="$(curl -s -m 20 -o /dev/null -D - -X POST -H 'content-type: application/json' -H "x-cel-csrf: $tok" \
    -d '{"ws": "sample", "product": "widget", "text": "name: widget\n"}' "http://127.0.0.1:$DASH_PORT/api/v2/pipeline/save" | tr -d '\r')"
  assert_contains "$hdr" "HTTP/1.1 403" || { echo "$hdr"; _da_down; return 1; }
  assert_contains "$hdr" "x-cel-outcome: refused" || { echo "$hdr"; _da_down; return 1; }
  _da_down
}

# b108: cel killed while it starts a run gave no answer, so the start may have made the run: 502, and the header says
# `unknown`. CEL_DASH_CEL names a wrapper of cel that kills itself (SIGKILL) on that command; the real cel runs otherwise.
test_dash_app_pipeline_start_killed_before_its_answer_is_marked_unknown() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  printf '#!/usr/bin/env bash\ncase "$*" in *"pipeline run start"*) kill -KILL $$ ;; esac\nexec "%s/bin/cel" "$@"\n' "$CEL_ROOT" >"$T/cel-killed"
  chmod +x "$T/cel-killed"
  trap '_da_down' EXIT
  local tok hdr i
  CEL_DASH_CEL="$T/cel-killed" _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  hdr="$(curl -s -m 60 -o /dev/null -D - -X POST -H 'content-type: application/json' -H "x-cel-csrf: $tok" \
    -d '{"ws": "sample", "product": "widget", "request": "Export the audit log"}' "http://127.0.0.1:$DASH_PORT/api/v2/pipeline/start" | tr -d '\r')"
  assert_contains "$hdr" "HTTP/1.1 502" || { echo "$hdr"; _da_down; return 1; }
  assert_contains "$hdr" "x-cel-outcome: unknown" || { echo "$hdr"; _da_down; return 1; }
  _da_down
}

# b108: serve stop with the server list failing: the stop is never sent, so 502 says `refused` and cel's words are the reason.
# CEL_DASH_CEL names a wrapper that fails every `serve` command (the list the stop checks first).
test_dash_app_serve_stop_with_the_server_list_failing_is_marked_refused() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  printf '#!/usr/bin/env bash\ncase "$*" in serve*) exit 1 ;; esac\nexec "%s/bin/cel" "$@"\n' "$CEL_ROOT" >"$T/cel-no-servers"
  chmod +x "$T/cel-no-servers"
  trap '_da_down' EXIT
  local tok hdr i body
  CEL_DASH_CEL="$T/cel-no-servers" _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  hdr="$(curl -s -m 60 -o "$T/body" -D - -X POST -H 'content-type: application/json' -H "x-cel-csrf: $tok" \
    -d '{"action":"serve.stop","target":"shop-demo","args":{"ws":"sample","started_at":1,"permanent":false}}' "http://127.0.0.1:$DASH_PORT/api/v2/act" | tr -d '\r')"
  body="$(cat "$T/body")"
  assert_contains "$hdr" "HTTP/1.1 502" || { echo "$hdr"; _da_down; return 1; }
  assert_contains "$hdr" "x-cel-outcome: refused" || { echo "$hdr"; _da_down; return 1; }
  assert_contains "$body" "Could not check the running servers." || { echo "$body"; _da_down; return 1; }
  _da_down
}

# b108: a draft cel refuses in its own words on save (502 with `error`): the header says `refused`, so the page shows
# the reason and never a not-sure. CEL_DASH_CEL names a wrapper that answers that one save with an error.
test_dash_app_pipeline_save_refused_by_cel_is_marked_refused() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  {
    printf '#!/usr/bin/env bash\n'
    cat <<'WRAP'
case "$*" in *"pipeline save"*) echo '{"error":"the file is locked by its owner"}'; exit 1 ;; esac
WRAP
    printf 'exec "%s/bin/cel" "$@"\n' "$CEL_ROOT"
  } >"$T/cel-locked"
  chmod +x "$T/cel-locked"
  trap '_da_down' EXIT
  local tok hdr i body
  CEL_DASH_CEL="$T/cel-locked" _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  hdr="$(curl -s -m 60 -o "$T/body" -D - -X POST -H 'content-type: application/json' -H "x-cel-csrf: $tok" \
    -d '{"ws": "sample", "product": "widget", "text": "name: widget\n"}' "http://127.0.0.1:$DASH_PORT/api/v2/pipeline/save" | tr -d '\r')"
  body="$(cat "$T/body")"
  assert_contains "$hdr" "HTTP/1.1 502" || { echo "$hdr"; _da_down; return 1; }
  assert_contains "$hdr" "x-cel-outcome: refused" || { echo "$hdr"; _da_down; return 1; }
  assert_contains "$body" "the file is locked by its owner" || { echo "$body"; _da_down; return 1; }
  _da_down
}

# STOP RUN, through the real `cel pipeline run stop` and the real server, on the sample workspace: the owner's dashboard
# ends a run - its record says so (a stopped event by owner, via the dashboard) and the run is done; refused without the
# page's token, and when the dashboard is an agent's the run goes on, nothing written.
test_dash_app_run_stop_through_cel() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local id id2 tok i stop
  id="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run start widget --request 'Export the audit log' --json | jq -r .id)" || { _da_down; return 1; }
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  stop="$(jq -nc --arg id "$id" '{ws: "sample", product: "widget", id: $id}')"
  # refused without the page's token: the run stays as it was
  assert_eq "$(_da_pl_post /api/v2/run/stop "$stop")" 403 || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id" --json | jq -r .status)" new || { _da_down; return 1; }
  # the owner's dashboard ends it: done, its record says so, by owner, via the dashboard, with no card
  assert_eq "$(_da_pl_post /api/v2/run/stop "$stop" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(jq -r .said "$T/body")" "the owner ended widget run $id" || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id" --json | jq -r '[.status, ([.log[] | select(.event == "stopped") | "\(.by)/\(.via)/\(.card)"] | join(","))] | join(" ")')" \
    "done owner/dashboard/" || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # a dashboard an agent started stops nothing: cel refuses its agent, and the run goes on
  id2="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run start widget --request 'Add a widget' --json | jq -r .id)" || { _da_down; return 1; }
  CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/run/stop "$(jq -nc --arg id2 "$id2" '{ws: "sample", product: "widget", id: $id2}')" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "stopping widget run $id2 is the owner's, and this is an agent (widget-orch) - nothing stopped" || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id2" --json | jq -r .status)" new || { _da_down; return 1; }
  _da_down
}

# A RUN THAT ENDED WHILE THE DASHBOARD WAS DOWN (b272): a Runs copy from before the restart may still show it running, but the stop
# is read live: cel says the run is done already, the dashboard passes that on, and the run's record gains no second stop.
test_dash_app_run_stop_ends_nothing_once_the_run_ended_while_the_dashboard_was_down() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local id tok i stop
  id="$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run start widget --request 'Export the audit log' --json | jq -r .id)" || { _da_down; return 1; }
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # the run ends while the dashboard is down: its owner stops it through cel itself
  (cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run stop widget "$id" --json >/dev/null) || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id" --json | jq -r .status)" done || { _da_down; return 1; }
  _dash_launch "$T/dash2.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  stop="$(jq -nc --arg id "$id" '{ws: "sample", product: "widget", id: $id}')"
  local code; code="$(curl -s -m 60 -o "$T/body" -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-cel-csrf: $tok" \
    -d "$stop" "http://127.0.0.1:$DASH_PORT/api/v2/run/stop")"
  assert_eq "$code $(jq -r .said "$T/body")" "200 widget run $id is done already: nothing to end" || { _da_down; return 1; }
  assert_eq "$(cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$id" --json | jq -r '[.status, ([.log[] | select(.event == "stopped") | .via] | length)] | join(" ")')" "done 1" \
    || { echo "the run's record gained a stop"; _da_down; return 1; }
  _da_down
}

test_dash_app_land_all_is_csrf_guarded_owner_only_and_lands_through_cel() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local log="$T/landed.log" body tok i
  # the dashboard sends all of its cel calls through this stand-in: only a land is recorded and answered, in the
  # shape `cel pr land` really has - its result line, then the reviewer's retirement line after a landing, and on
  # a Forgejo repo over plain http a token notice on stderr on every call; widget#9 is refused. Every other call is
  # the real cel's.
  cat >"$T/cel-standin" <<EOF
#!/usr/bin/env bash
if [ "\$1" = pr ] && [ "\$2" = land ]; then
  echo "\$*" >>"$log"
  echo "forge: token sent unencrypted to forgejo.internal - plain http is declared for this repo" >&2
  if [ "\$3" = 'widget#9' ]; then
    echo "  ✗ cel pr land: #9 is not approved (review decision=none, recorded verdict=changes)" >&2
    exit 1
  fi
  echo "  ✓ landed \$3 on sample/widget (approved via verdict by widget-pr-review)"
  echo "  ✓ retired the Rex reviewer for \$3 (pane 3); native evidence and checkout kept"
  exit 0
fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$T/cel-standin"
  body='{"prs":[{"ws":"sample","repo":"widget","number":7},{"ws":"sample","repo":"widget","number":9},{"ws":"sample","repo":"widget","number":7}]}'
  CEL_DASH_CEL="$T/cel-standin" _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || return 1
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  # refused without the page's token, and nothing lands
  assert_eq "$(_da_land_post "$body")" 403 || { _da_down; return 1; }
  [ ! -e "$log" ] || { echo "a PR landed without the token"; _da_down; return 1; }
  # the owner's dashboard: each PR once, in turn, through cel pr land, with cel's words for each
  assert_eq "$(_da_land_post "$body" "$tok")" 202 || { cat "$T/body"; _da_down; return 1; }
  _da_land_until '.run.done' || { _da_down; return 1; }
  assert_eq "$(jq -c '.run.prs | map([.ref, .state, .said])' "$T/body")" '[["widget#7","landed","landed widget#7 on sample/widget (approved via verdict by widget-pr-review)"],["widget#9","refused","#9 is not approved (review decision=none, recorded verdict=changes)"]]' || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(cat "$log")" "$(printf 'pr land widget#7 --workspace sample\npr land widget#9 --workspace sample')" || { _da_down; return 1; }
  # a PR in a workspace the box does not know is refused before any land
  assert_eq "$(_da_land_post '{"prs":[{"ws":"nowhere","repo":"widget","number":3}]}' "$tok")" 400 || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "unknown workspace 'nowhere'" || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # a dashboard an agent started lands nothing: landing is the owner's act from his own dashboard
  rm -f "$log"
  CEL_ROLE=solo CEL_INBOX_ME=widget-orch CEL_DASH_CEL="$T/cel-standin" _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$PATH" || { _da_down; return 1; }
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_land_post "$body" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "land all approved is the owner's, and this dashboard is an agent's (CEL_ROLE=solo) - nothing landed" || { _da_down; return 1; }
  [ ! -e "$log" ] || { echo "an agent's dashboard landed a PR"; _da_down; return 1; }
  _da_down
}

test_dash_app_land_all_refuses_an_agents_dashboard_by_its_launch_and_admits_the_owners_named_reader() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local log="$T/landed.log" P="$T/proc" body tok ppid
  cat >"$T/cel-standin" <<EOF
#!/usr/bin/env bash
if [ "\$1" = pr ] && [ "\$2" = land ]; then
  echo "\$*" >>"$log"
  echo "  ✓ landed \$3 on sample/widget (approved via verdict by widget-pr-review)"
  exit 0
fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$T/cel-standin"
  body='{"prs":[{"ws":"sample","repo":"widget","number":7}]}'
  # the owner's dashboard naming his reader: CEL_INBOX_ME in its own environment, nothing above it marked - it lands
  CEL_INBOX_ME=owner CEL_PROC_DIR="$P" _da_land_dash "$T/owner-dash.log" || { _da_down; return 1; }
  ppid="$(_da_parent_of "$DASH_PID")"
  _da_proc_entry "$P" "$ppid" 1 HOME=/home/owner SHELL=/bin/zsh
  assert_eq "$(_da_land_post "$body" "$tok")" 202 || { cat "$T/body"; _da_down; return 1; }
  _da_land_until '.run.done' || { _da_down; return 1; }
  assert_eq "$(cat "$log" 2>/dev/null)" "pr land widget#7 --workspace sample" || { _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # an agent that shed its own marks before starting the dashboard: its launch, the parent, carries CEL_ROLE
  rm -rf "$P" "$log"
  CEL_PROC_DIR="$P" _da_land_dash "$T/shed-dash.log" || { _da_down; return 1; }
  ppid="$(_da_parent_of "$DASH_PID")"
  _da_proc_entry "$P" "$ppid" 1 CEL_ROLE=solo CEL_PRODUCT=widget
  assert_eq "$(_da_land_post "$body" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "land all approved is the owner's, and this dashboard is an agent's (CEL_ROLE=solo) - nothing landed" || { _da_down; return 1; }
  [ ! -e "$log" ] || { echo "a dashboard under an agent's launch landed a PR"; _da_down; return 1; }
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  # the mark two processes up, past an unmarked shell: CEL_INBOX_ME on a launch above is a mark
  rm -rf "$P"
  CEL_PROC_DIR="$P" _da_land_dash "$T/deep-dash.log" || { _da_down; return 1; }
  ppid="$(_da_parent_of "$DASH_PID")"
  _da_proc_entry "$P" "$ppid" 4242 HOME=/home/owner
  _da_proc_entry "$P" 4242 1 CEL_INBOX_ME=widget-orch
  assert_eq "$(_da_land_post "$body" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "this dashboard is an agent's (CEL_INBOX_ME=widget-orch) - nothing landed" || { _da_down; return 1; }
  [ ! -e "$log" ] || { echo "a dashboard under an agent's launch landed a PR"; _da_down; return 1; }
  _da_down
}

# LAND ALL LANDS ON THE SERVER, ONE PR AT A TIME, AND KEEPS WHAT IT DID: the POST that starts it answers at once and its
# connection is gone; the landing goes on, each PR's result read by a later GET as it comes; a second Land all while one
# runs is refused and starts nothing; once done, a GET still says what landed and what did not.
test_dash_app_land_all_lands_on_the_server_one_at_a_time_and_keeps_its_state_past_the_connection() {
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  trap '_da_down' EXIT
  local log="$T/landed.log" body tok
  # widget#7 lands at once; widget#9 is held until the test says go, then refused as cel refuses it
  cat >"$T/cel-standin" <<EOF
#!/usr/bin/env bash
if [ "\$1" = pr ] && [ "\$2" = land ]; then
  echo "\$*" >>"$log"
  if [ "\$3" = 'widget#9' ]; then
    for i in \$(seq 1 150); do [ -e "$T/go" ] && break; sleep 0.2; done
    echo "  ✗ cel pr land: #9 is not approved (review decision=none, recorded verdict=changes)" >&2
    exit 1
  fi
  echo "  ✓ landed \$3 on sample/widget (approved via verdict by widget-pr-review)"
  echo "  ✓ retired the Rex reviewer for \$3 (pane 3); native evidence and checkout kept"
  exit 0
fi
exec "$CEL_ROOT/bin/cel" "\$@"
EOF
  chmod +x "$T/cel-standin"
  _da_land_dash "$T/dash.log" || { _da_down; return 1; }
  # nothing has run since the dashboard started
  assert_eq "$(_da_land_get)" 200 || { _da_down; return 1; }
  assert_eq "$(jq -c .run "$T/body")" null || { _da_down; return 1; }
  # the POST answers at once with the run it started, and its connection closes
  body='{"prs":[{"ws":"sample","repo":"widget","number":7},{"ws":"sample","repo":"widget","number":9}]}'
  assert_eq "$(_da_land_post "$body" "$tok")" 202 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.run.done, (.run.prs | map(.ref))]' "$T/body")" '[false,["widget#7","widget#9"]]' || { _da_down; return 1; }
  # read again over a new connection: widget#7's result as it came, widget#9 landing now
  _da_land_until '.run.prs[1].state == "landing"' || { _da_down; return 1; }
  assert_eq "$(jq -c '[.run.done, (.run.prs | map([.ref, .state, .said]))]' "$T/body")" \
    '[false,[["widget#7","landed","landed widget#7 on sample/widget (approved via verdict by widget-pr-review)"],["widget#9","landing",""]]]' || { _da_down; return 1; }
  # a second Land all while one runs: refused, nothing started
  assert_eq "$(_da_land_post '{"prs":[{"ws":"sample","repo":"widget","number":11}]}' "$tok")" 409 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "a Land all approved is already landing (1 of 2 done, started " || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "- it goes on, and nothing new started" || { _da_down; return 1; }
  touch "$T/go"
  _da_land_until '.run.done' || { _da_down; return 1; }
  assert_eq "$(jq -c '.run.prs | map([.ref, .state, .said])' "$T/body")" \
    '[["widget#7","landed","landed widget#7 on sample/widget (approved via verdict by widget-pr-review)"],["widget#9","refused","#9 is not approved (review decision=none, recorded verdict=changes)"]]' || { _da_down; return 1; }
  assert_eq "$(jq -r '.run.finished | type' "$T/body")" string || { _da_down; return 1; }
  assert_eq "$(cat "$log")" "$(printf 'pr land widget#7 --workspace sample\npr land widget#9 --workspace sample')" || { _da_down; return 1; }
  _da_down
}

test_dash_app_accounts_feed_passes_named_fields_and_cel_quotas_pool_usage() {
  _da_boot || return 1
  _da_acc_standin
  # the first read can find cel quota still being read on a loaded box (loading: ["usage"]), or its first run
  # failed there (unavailable: ["usage"], tried again by the next ask); read until neither, as the screen does,
  # then judge the answer
  local body i
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
    [ "$(jq -c '[.loading, .unavailable]' <<<"$body")" = '[[],[]]' ] && break
    sleep 0.5
  done
  assert_eq "$(jq -c '[.loading, .unavailable, .error]' <<<"$body")" '[[],[],null]' || { _da_down; return 1; }
  # no token, key, vault path or the box's secret reaches the page
  assert_eq "$(grep -c 'SECRET' <<<"$body")" 0 || { _da_down; return 1; }
  assert_eq "$(jq -r '[.. | objects | keys[]] | map(select(. == "token" or . == "api_key" or . == "file" or . == "secret")) | length' <<<"$body")" 0 || { _da_down; return 1; }
  assert_eq "$(jq -c '[.set, .applied, [.pools[].name], [.accounts[] | select(.provider == "claude") | .pool]]' <<<"$body")" \
    '[true,false,["work","personal"],["work","work","personal","personal",null]]' || { _da_down; return 1; }
  assert_eq "$(jq -c '[.workspaces[] | [.name, .pool, .from]]' <<<"$body")" '[["alpha","work","map"],["bundle","personal","map"],["beta","personal","box default"]]' || { _da_down; return 1; }
  # the pools' usage: cel quota's own .pools, passed on unchanged
  assert_eq "$(jq -c '.usage.pools' <<<"$body")" "$("$T/bin/cel" quota --json | jq -c '.pools')" || { _da_down; return 1; }
  assert_eq "$(jq -c '[.usage.pools[] | [.name, .state]]' <<<"$body")" '[["work","free"],["personal","full"]]' || { _da_down; return 1; }
  _da_down
}

# cel dies in node: the page names the error, not node's version, and the log has the whole of it
test_dash_app_accounts_names_the_error_of_a_crashed_command() {
  _da_boot || return 1
  printf 'const status = undefined;\nprocess.stderr.write("api_key=aaaabbbb11112222\\n");\nconsole.log(status.pools);\n' > "$T/crash.mjs"
  printf '#!/usr/bin/env bash\ncase "$*" in "gateway pools"*) exec "%s" "%s" ;; esac\nprintf "[]"\n' "$DA_NODE" "$T/crash.mjs" | _dash_stub cel
  local body i
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
    [ "$(jq -r '.error // ""' <<<"$body")" != "" ] && break
    sleep 0.3
  done
  assert_eq "$(jq -r .error <<<"$body")" "TypeError: Cannot read properties of undefined (reading 'pools')" || { _da_down; return 1; }
  local line; line="$(grep 'failed: cel gateway pools: exit 1:' "$T/dash.log" | head -1)"
  assert_contains "$line" "crash.mjs:3" || { tail -5 "$T/dash.log"; _da_down; return 1; }
  assert_contains "$line" "api_key=[redacted]" || { _da_down; return 1; }
  _da_down
}

test_dash_app_accounts_save_and_apply_go_through_cel_and_keep_the_state_on_a_refusal() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" draft
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  draft='{"pools":{"work":["a21332","51ac05","fa863d"],"personal":["61e9a2","0a1b2c"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work","bundle":"personal"}}'
  # a save without the page's token is refused by the dashboard, nothing written
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft")" 403 || { _da_down; return 1; }
  # an invalid draft: cel's faults in its words, nothing written
  assert_eq "$(_da_pl_post /api/v2/accounts/save '{"pools":{"work":["a21332","nope"]}}' "$tok")" 409 || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "'nope' is no claude account in the vault" || { _da_down; return 1; }
  # apply while fa863d is in no pool: cel refuses in its words, nothing applied
  assert_eq "$(_da_pl_post /api/v2/accounts/apply "" "$tok")" 403 || { _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "claude account fa863d is in no pool" || { _da_down; return 1; }
  assert_eq "$(jq -c '[.applied, (.config.pools.work | length)]' "$st")" '[false,2]' || { _da_down; return 1; }
  # a valid save: the feed reads it back; apply then applies it
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.saved, .ok]' "$T/body")" '[true,true]' || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.pools[] | select(.name == "work") | [.accounts[].id]]')" '[["a21332","51ac05","fa863d"]]' || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/apply "" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.applied, .ok]' "$T/body")" '[true,true]' || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '.applied')" true || { _da_down; return 1; }
  _da_down
}

# The apply's question reads cel's own list through the real route: apply-plan passes cel's dry run on as it answers and changes
# nothing; a sum for a list that is no longer the one shown is refused with the list as it now stands, nothing applied; the
# sum of the list shown applies.
test_dash_app_accounts_apply_question_reads_cels_list_and_a_moved_list_applies_nothing() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" draft
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  draft='{"pools":{"work":["a21332","51ac05","fa863d"],"personal":["61e9a2","0a1b2c"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work","bundle":"personal"}}'
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  # the list an apply would stop serving, as cel's dry run answers it: the stand-in has none, and its sum is fixed
  assert_eq "$(_da_pl_post /api/v2/accounts/apply-plan "" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.ok, .applied, .affected, .confirm, .needs_confirm, .list_changed]' "$T/body")" \
    '[true,false,{"runs":[],"sandboxes":[],"agents":[],"unread":[],"programs":[],"requests":null,"cannot_tell":null,"by_line":null,"looked":null,"window":null,"claude":[],"refusals":[]},"0123456789abcdef",false,false]' || { _da_down; return 1; }
  assert_eq "$(jq -c .applied "$st")" false || { _da_down; return 1; }
  # a sum for a list that is no longer the one shown: nothing applied, and the answer carries the list as it now stands
  assert_eq "$(_da_pl_post /api/v2/accounts/apply '{"confirm":"ffffffffffffffff"}' "$tok")" 409 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.applied, .list_changed, .confirm]' "$T/body")" '[false,true,"0123456789abcdef"]' || { _da_down; return 1; }
  assert_eq "$(jq -c .applied "$st")" false || { _da_down; return 1; }
  # the sum of the list shown: applied
  assert_eq "$(_da_pl_post /api/v2/accounts/apply '{"confirm":"0123456789abcdef"}' "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.applied, .ok]' "$T/body")" '[true,true]' || { _da_down; return 1; }
  _da_down
}

# THE PROGRAMS CEL DID NOT START, AS CEL SAYS THEM (b286): the page passes on each program by its name, pid and folder, the requests the
# gateway log shows and what cannot be told, and words none of them. The stand-in answers the list its state file holds.
test_dash_app_accounts_apply_plan_passes_on_a_program_the_requests_and_what_cannot_be_told() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" draft list
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  draft='{"pools":{"work":["a21332","51ac05","fa863d"],"personal":["61e9a2","0a1b2c"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work","bundle":"personal"}}'
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  list='{"looked":{"agents":4,"text":"Looked at 4 running agents, all that cel agent list shows."},"runs":[],"sandboxes":[],"agents":[],"unread":[],"programs":[{"name":"example-mesh.service","pid":2001,"folder":"/home/someone/mesh","text":"example-mesh.service (pid 2001, folder /home/someone/mesh) is running."}],"requests":{"count":3,"models":[{"model":"claude-opus-5-5","count":3}],"unknown_model":0,"unsure":0,"first":"2026-12-01 09:14:02","last":"2026-12-27 22:05:51","log_from":"2026-11-20 08:00:01","text":"3 Claude requests without a pool came from programs cel did not start."},"cannot_tell":"Cel cannot tell from the log which program sent which request."}'
  jq --argjson l "$list" '.list = $l' "$st" >"$st.next" && mv "$st.next" "$st" || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/apply-plan "" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '.affected | [.programs[0].name, .programs[0].pid, .programs[0].folder, .requests.count, .requests.models[0].model, .cannot_tell, .looked.text]' "$T/body")" \
    '["example-mesh.service",2001,"/home/someone/mesh",3,"claude-opus-5-5","Cel cannot tell from the log which program sent which request.","Looked at 4 running agents, all that cel agent list shows."]' || { cat "$T/body"; _da_down; return 1; }
  # a list that cel refuses the apply for comes through as a list with its refusals (the page then offers no Apply), not as an error
  jq '.list.refusals = [{name: "the running agents", text: "Cel could not look at every running agent."}] | .list.looked = {agents: 0, text: null}' "$st" >"$st.next" && mv "$st.next" "$st" || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/apply-plan "" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.ok, .refused, .affected.refusals, .affected.looked.text]' "$T/body")" \
    '[false,"nothing applied: Cel could not look at every running agent.",[{"text":"Cel could not look at every running agent."}],null]' || { cat "$T/body"; _da_down; return 1; }
  _da_down
}

# An applied box whose re-apply waits for the owner's word: the save's answer carries apply_waits, cel's list and its sum, and
# the feed says the same (so the page keeps saying the saved pools are not in force yet after a reload). Apply puts them in force,
# and the feed no longer waits.
test_dash_app_accounts_save_on_an_applied_box_that_waits_carries_apply_waits_in_answer_and_feed() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" draft
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  draft='{"pools":{"work":["a21332","51ac05","fa863d"],"personal":["61e9a2","0a1b2c"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work","bundle":"personal"}}'
  # the stand-in's state file is made by the first read; it is then set to an applied box whose re-apply waits
  curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/accounts"
  jq '.applied = true | .waits = true' "$st" >"$st.next" && mv "$st.next" "$st" || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.saved, .applied, .apply_waits, .confirm, (.affected | type)]' "$T/body")" '[true,true,true,"0123456789abcdef","object"]' || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.applied, .apply_waits]')" '[true,true]' || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/apply "" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.applied, .apply_waits]')" '[true,false]' || { _da_down; return 1; }
  _da_down
}

# A box with no pools: the owner's first save builds the split from the screen's own
# draft, through the real server and the stand-in cel, which reads it back as the feed.
test_dash_app_accounts_save_from_no_pools_builds_the_split_through_cel() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" draft
  printf '{"config":{},"applied":false}' > "$st"
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.set, .pools, .default_pool, [.workspaces[] | .pool]]')" '[false,[],null,[null,null,null]]' || { _da_down; return 1; }
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  draft='{"pools":{"work":["a21332","51ac05"],"personal":["61e9a2","fa863d"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work","bundle":"personal","beta":"personal"}}'
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.saved, .ok]' "$T/body")" '[true,true]' || { _da_down; return 1; }
  assert_eq "$(jq -c '[.config.pools, .config.default_pool, .config.workspace_pools]' "$st")" \
    "$(jq -c '[.pools, .default_pool, .workspace_pools]' <<<"$draft")" || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.set, [.pools[] | [.name, [.accounts[].id]]], .default_pool, [.workspaces[] | [.name, .pool, .from]]]')" \
    '[true,[["work",["a21332","51ac05"]],["personal",["61e9a2","fa863d"]]],"personal",[["alpha","work","map"],["bundle","personal","map"],["beta","personal","map"]]]' || { _da_down; return 1; }
  _da_down
}

# A cel quota that keeps failing, and takes longer than an ask waits: each ask starts it again, and the page must hear
# that it failed, not that it is being read for ever (b269). Once a run works, its usage is served.
test_dash_app_accounts_feed_says_usage_failed_while_it_is_tried_again() {
  _da_boot || return 1
  _da_acc_standin
  cp -p "$T/bin/cel" "$T/bin/cel-acc"
  _dash_stub cel <<EOF
#!/usr/bin/env bash
if [ "\$1" = quota ] && [ ! -e "$T/quota-ok" ]; then sleep 1.6; exit 1; fi
exec "$T/bin/cel-acc" "\$@"
EOF
  local body i
  for i in $(seq 1 20); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
    [ "$(jq -c '.unavailable | index("usage") != null' <<<"$body")" = true ] && break
  done
  for i in 1 2 3 4; do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
    assert_eq "$(jq -c '[(.loading | index("usage")), (.unavailable | map(select(. == "usage"))), .usage]' <<<"$body")" '[null,["usage"],null]' || { _da_down; return 1; }
  done
  : >"$T/quota-ok"
  for i in $(seq 1 40); do
    body="$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts")"
    [ "$(jq -c '.usage != null' <<<"$body")" = true ] && break; sleep 0.3
  done
  assert_eq "$(jq -c '[(.loading | index("usage")), (.unavailable | index("usage")), (.usage.pools | length > 0)]' <<<"$body")" '[null,null,true]' || { _da_down; return 1; }
  _da_down
}

test_dash_app_accounts_save_and_apply_refused_for_an_agent_session() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" before
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/accounts"
  before="$(cat "$st")"
  # the dashboard is an agent's: cel refuses that agent, and nothing is written
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  CEL_DASH_CEL="$T/bin/cel" CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[],\"build\":\"v9.9.9 abc1234\"}" \
    "$PATH" || { _da_down; return 1; }
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  local draft='{"pools":{"work":["a21332","51ac05","fa863d"],"personal":["61e9a2","0a1b2c"]},"default_pool":"personal","default_overflow":null,"workspace_pools":{"alpha":"work"}}'
  assert_eq "$(_da_pl_post /api/v2/accounts/save "$draft" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "gateway pools are the owner's, and this is an agent (widget-orch) - nothing written" || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/apply "" "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "this is an agent (widget-orch)" || { _da_down; return 1; }
  assert_eq "$(cat "$st")" "$before" || { _da_down; return 1; }
  # reading the screen's feed stays open to it
  assert_eq "$(curl -s -m 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DASH_PORT/api/v2/accounts")" 200 || { _da_down; return 1; }
  _da_down
}

# The Accounts switch: cel's own verb through the real server. The page's token is needed, the id is checked before cel is
# asked, cel's words come back, and the feed reads the switch back.
test_dash_app_account_switch_goes_through_cel_and_refuses_a_missing_token_and_a_bad_id() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json"
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"a21332","on":false}')" 403 || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"a;rm -rf","on":false}' "$tok")" 400 || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"a21332","on":false}' "$tok")" 200 || { cat "$T/body"; _da_down; return 1; }
  assert_eq "$(jq -c '[.ok, .disabled, .changed, .refused]' "$T/body")" '[true,true,true,null]' || { _da_down; return 1; }
  assert_eq "$(jq -c '.disabled' "$st")" '{"a21332":true}' || { _da_down; return 1; }
  assert_eq "$(curl -s -m 20 "http://127.0.0.1:$DASH_PORT/api/v2/accounts" | jq -c '[.accounts[] | select(.id == "a21332") | .disabled]')" '[true]' || { _da_down; return 1; }
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"nope","on":false}' "$tok")" 409 || { _da_down; return 1; }
  assert_contains "$(jq -r .refused "$T/body")" "no account nope in the vault" || { _da_down; return 1; }
  _da_down
}

test_dash_app_account_switch_is_refused_for_an_agent_started_dashboard() {
  _da_boot || return 1
  _da_acc_standin
  local tok st="$T/home/accounts-gateway.json" before
  curl -s -m 20 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/v2/accounts"
  before="$(cat "$st")"
  _dash_stop_group "$DASH_PID"; DASH_PID=""
  CEL_DASH_CEL="$T/bin/cel" CEL_ROLE=solo CEL_INBOX_ME=widget-orch _dash_launch "$T/agent-dash.log" \
    "{\"name\":\"alpha\",\"wsdir\":\"$T/alpha\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[],\"services\":[],\"build\":\"v9.9.9 abc1234\"}" \
    "$PATH" || { _da_down; return 1; }
  tok="$(curl -sf "http://127.0.0.1:$DASH_PORT/api/session" | jq -r .csrfToken)"
  assert_eq "$(_da_pl_post /api/v2/accounts/switch '{"id":"a21332","on":false}' "$tok")" 403 || { cat "$T/body"; _da_down; return 1; }
  assert_contains "$(cat "$T/body")" "an account switch is the owner's, and this dashboard is an agent's (CEL_ROLE=solo) - nothing changed" || { _da_down; return 1; }
  assert_eq "$(cat "$st")" "$before" || { _da_down; return 1; }
  _da_down
}

# THE CANVAS VIEW, in a real browser against the real server and `cel`: the
# sample workspace's gadget has no file, so its canvas draws Celestial's
# documented example (six steps, the end nodes, each rule labelled, the
# back-edges with their limit) and fits 1280 wide; an edit made on the canvas
# from the keyboard is checked by the real `cel pipeline save --check`, and
# the problem lands on the rule it names. CEL_DASH_SHOTS keeps the pictures.
test_dash_app_pipeline_canvas_draws_the_example_and_cel_checks_an_edit() {
  needs_chrome || return 0
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  # the page's other feeds ask Herdr and gh: stand-ins with nothing to say
  mkdir -p "$T/bin"
  printf '#!/usr/bin/env bash\nprintf "{\\"result\\":{\\"agents\\":[],\\"panes\\":[],\\"workspaces\\":[]}}"\n' >"$T/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' >"$T/bin/gh"
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  trap '_da_down' EXIT
  _dash_launch "$T/dash.log" \
    "{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":0,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
    "$T/bin:$PATH" || return 1
  local i out chrome
  for i in $(seq 1 30); do curl -sf -m 1 -o /dev/null "http://127.0.0.1:$DASH_PORT/api/session" && break; sleep 0.3; done
  mkdir -p "$T/shots"
  chrome="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  out="$(CEL_TEST_CHROME="$chrome" node "$CEL_ROOT/tests/lib/dash-pipeline-canvas.mjs" "http://127.0.0.1:$DASH_PORT" sample/gadget "$T/shots" --edit)" \
    || { echo "the browser run failed: $out"; _da_down; return 1; }
  if printf '%s' "$out" | jq -e .skip >/dev/null 2>&1; then
    echo "SKIP: $(printf '%s' "$out" | jq -r .skip) - set CEL_TEST_CHROME" >&2
    _da_down
    [ -z "${CI:-}" ] && return 2
    return 1
  fi
  echo "canvas: $out" >&2
  if [ -n "${CEL_DASH_SHOTS:-}" ]; then cp "$T"/shots/canvas-*.png "$CEL_DASH_SHOTS"/ 2>/dev/null || true; fi
  j() { printf '%s' "$out" | jq -r "$@"; }
  assert_eq "$(j -c .errors)" "[]" || { _da_down; return 1; }
  assert_eq "$(j .name)" "Canvas of gadget's pipeline" || { _da_down; return 1; }
  assert_eq "$(j -c '[.steps[] | split(":")[0]]')" '["Step 1, Intake (intake)","Step 2, Implement (implement)","Step 3, Review (review)","Step 4, QA (qa)","Step 5, Risk checkpoint (checkpoint)","Step 6, Land (land)"]' || { _da_down; return 1; }
  assert_eq "$(j '.steps[1]')" "Step 2, Implement (implement): agent, runs sandbox · daytona · code image" || { _da_down; return 1; }
  assert_eq "$(j -c .ends)" '["End: ask, a decision card for you","End: park, parked with the product agent","End: done, the run ends"]' || { _da_down; return 1; }
  assert_eq "$(j '.rules[0]')" "From Review, if verdict=changes, to Implement; goes back at most 3 times (implement's max_rounds)" || { _da_down; return 1; }
  assert_eq "$(j '.rules | length')" 6 || { _da_down; return 1; }
  assert_eq "$(j .implicit)" 12 || { _da_down; return 1; }
  assert_eq "$(j .fits)" true || { _da_down; return 1; }
  for i in light dark; do
    [ "$(j ".contrast.$i.low >= 4.5")" = true ] || { echo "$i text contrast $(j -c ".contrast.$i")"; _da_down; return 1; }
  done
  # the edit, from the keyboard: cel's own words on the rule, focus back on it
  assert_eq "$(j .dialog)" "A rule of Review, to implement" || { _da_down; return 1; }
  assert_eq "$(j .focusBack)" "steps.review.next[0]" || { _da_down; return 1; }
  assert_eq "$(j .invalid)" true || { _da_down; return 1; }
  assert_contains "$(j .problem)" "steps.review.next[0].if: \"maybe\" is not one of verdict's choices" || { _da_down; return 1; }
  assert_contains "$(j .status)" "Changed review's rule: if verdict=maybe, to implement." || { _da_down; return 1; }
  assert_eq "$(j .connect)" "Connect: a new rule" || { _da_down; return 1; }
  # nothing was written: gadget still has no file
  [ ! -e "$SAMPLE_WS/.cel/pipelines/gadget.yaml" ] || { echo "the canvas wrote gadget's file"; _da_down; return 1; }
  _da_down
}

test_dash_app_a_page_open_across_a_restart_still_acts() {
  needs_chrome || return 0
  source "$CEL_ROOT/tests/lib/rt-fixture.sh"
  source "$CEL_ROOT/tests/lib/pipeline-sample-run.sh"
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  mkdir -p "$T/bin"
  printf '#!/usr/bin/env bash\nprintf "{\\"result\\":{\\"agents\\":[]}}"\n' >"$T/bin/herdr"
  printf '#!/usr/bin/env bash\nprintf "[]"\n' >"$T/bin/gh"
  chmod +x "$T/bin/herdr" "$T/bin/gh"
  export CEL_INBOX_DIR="$T/inbox"
  sample_runs "$T" || { rm -rf "$T"; return 1; }
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\n  - name: gadget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  # a fixed port, reserved: the restarted server must answer the origin the page holds
  port_reserve PORT || { rm -rf "$T"; return 1; }
  DTR_CFG="{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":$PORT,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}"
  DA_CHROME="${CEL_TEST_CHROME:-$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tests/lib/dash-browser.mjs'; console.log(findChrome())")}"
  trap '_da_down' EXIT
  local rc shown
  _dtr_case app; rc=$?
  if [ "$rc" = 3 ]; then echo "SKIP: no headless chrome on this box - set CEL_TEST_CHROME" >&2; _da_down; [ -z "${CI:-}" ] && return 2; return 1; fi
  [ "$rc" = 0 ] || { _da_down; return 1; }
  shown="$(tail -n 1 "$T/out.app" | jq -r .shown)"
  echo "app: $shown" >&2
  assert_contains "$shown" "Valid: " || { _da_down; return 1; }
  _dtr_case classic || { _da_down; return 1; }
  assert_eq "$(tail -n 1 "$T/out.classic" | jq -c '[.ok, .shown]')" '[false,"unknown action"]' || { _da_down; return 1; }
  _da_down
}

# The Bots table at 1280, 1512 and 1920, and on a phone (360): every control of every row (a bot's switch, Run now, Details and Set workspace, a
# template's Add from template) sits whole inside the screen and inside the table's own scroller, the table and the page do not
# scroll sideways, no cell of three words or more is set a word to a line, and no leaf sticks out of its cell. Both schemes.
test_dash_app_bots_actions_stay_in_view_at_1280_1512_1920_and_360() {
  needs_chrome || return 0
  _da_boot
  CONTRAST_ONLY=bots,bots-1280,bots-1920,bots-360 CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/b.json"
  assert_eq "$(jq -c .errors "$T/b.json")" "[]" || { _da_down; return 1; }
  local v s got
  for v in bots bots-1280 bots-1920 bots-360; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, fit: (.botsFit // null | if . == null then null else {controls, cut, tableSideways, pageSideways, wordPerLine, spills} end)}' "$T/b.json")"
      assert_eq "$got" '{"error":null,"fit":{"controls":18,"cut":[],"tableSideways":false,"pageSideways":false,"wordPerLine":[],"spills":[]}}' || { echo "$v $s: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# The Hosts cards at 1440 and 1280, both schemes: no two cards overlap, no card's content sticks out of it, and the page does not scroll sideways.
test_dash_app_hosts_cards_fit_at_1440_and_1280() {
  needs_chrome || return 0
  _da_boot
  CONTRAST_ONLY=hosts,hosts-1280 CEL_TEST_CHROME="$DA_CHROME" node "$CEL_ROOT/tests/lib/dash-app-contrast.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-v2" > "$T/g.json"
  assert_eq "$(jq -c .errors "$T/g.json")" "[]" || { _da_down; return 1; }
  local v s got
  for v in hosts hosts-1280; do
    for s in light dark; do
      got="$(jq -c --arg v "$v" --arg s "$s" '.views[] | select(.view == $v and .scheme == $s)
        | {error, measured: ((.geometry.cards // 0) > 0), overlaps: (.geometry.overlaps // []), spills: (.geometry.spills // []), overflowX: (.geometry.page_overflow_x // null), tallRows: (.geometry.rows_tall // null), evenCards: ((.geometry.card_height_spread // 999) <= 1), weekSpills: (.geometry.week_spills // null)}' "$T/g.json")"
      assert_eq "$got" '{"error":null,"measured":true,"overlaps":[],"spills":[],"overflowX":0,"tallRows":[],"evenCards":true,"weekSpills":0}' || { echo "$v $s: $got"; _da_down; return 1; }
    done
  done
  _da_down
}

# Every route of the app at a phone's width (360 and 375): no page scrolls sideways. A route that does names its widest element
# outside any scroll box, so the failure says what to fix. The fixture holds the long rows phones meet: a recurring job with a
# long name, an account with a long email and pool, every skill kind, a host with every bar.
test_dash_app_every_route_fits_a_phone_at_360_and_375() {
  needs_chrome || return 0
  _da_boot
  local p; p="$(node "$CEL_ROOT/tests/lib/dash-app-phone.mjs" "http://127.0.0.1:$DASH_PORT" "$CEL_ROOT/tests/fixtures/dash-phone" "$CEL_ROOT/tests/fixtures/dash-v2")"
  local over; over="$(jq -c '[.errors, (.results | map(select(.over == true or .error != null) | {route, width, doc, cut, widest, error}))]' <<<"$p")"
  assert_eq "$over" '[[],[]]' || { echo "$over" | cut -c1-4000; _da_down; return 1; }
  _da_down
}
