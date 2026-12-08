# shellcheck shell=bash
# RUNNING STEPS, FROM OUTSIDE (docs/pipelines.md "Running steps"): the real
# `cel pipeline tick` - the steward's run engine - takes a fixture run
# through each step kind with cel's own launchers: an agent step's lane
# started by `cel agent start --sandbox` in a `fake` sandbox (stand-in Rex,
# tmux and runtime: tests/lib/sandbox-agent.sh), a script step's command,
# an owner decision's card through real `cel decide` in the test's mailbox.
# No real agent, sandbox or unit is started. (Each rule on its own, with
# fake hands, is rust/crates/cel-pipeline/tests/steps.rs.)
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/sandbox-agent.sh"

_PS_ID=261208-100000-a1b2

# A run of the pipeline in $1 (YAML), created now, in the workspace at $2 ->
# R, its folder.
_ps_run() { # <pipeline.yaml> <ws>
  R="$2/.cel/runs/widget/$_PS_ID"
  mkdir -p "$R" "$2/.cel/pipelines" || return 1
  printf '%s\n' "$1" >"$2/.cel/pipelines/widget.yaml"
  jq -cn --argjson p "$(yq -c . "$2/.cel/pipelines/widget.yaml")" --arg at "$(date -Is)" \
    '{seq: 1, at: $at, by: "owner", event: "run_created", pipeline: $p, start: "owner", input: {request: "Add a widget"}}' \
    >"$R/events.jsonl"
}
_ps_tick() { (cd "$WS" && "$CEL_ROOT/bin/cel" pipeline tick); }
_ps_events() { jq -sc "[.[] | $1]" "$R/events.jsonl"; }
_ps_mail() { jq -sc "[.[] | $1]" "$CEL_INBOX_DIR/$2.jsonl"; }

# The steward's own environment holds keys a step must never see.
_ps_secrets() { export GH_TOKEN=cel-test-host-gh-secret OMP_GATEWAY_TOKEN=cel-test-host-gateway-secret CEL_TEST_STEWARD_ONLY=cel-test-host-steward; }
_ps_secrets_clean() { unset GH_TOKEN OMP_GATEWAY_TOKEN CEL_TEST_STEWARD_ONLY; }

test_pipeline_steps_an_agent_a_script_and_a_decision_run_through_the_tick() {
  _srun_setup claude || return 1
  WS="$RT/ws"
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_run "$(cat <<'YAML'
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: build
    kind: agent
    lifespan: one-time
    profile: sbx
    runs_on: { sandbox: fake }
    takes: { request: text }
    returns: { pr: pr }
  - id: check
    kind: script
    run: 'env | cut -d= -f1 | sort > "${CEL_HANDOVER%/*}/env-names"; printf "{\"report\": \"%s checked\"}" {pr} > "$CEL_HANDOVER"'
    env: { CHECK_LEVEL: full }
    takes: { pr: pr }
    returns: { report: text }
  - id: ship
    kind: decision
    decision: owner
    takes: { report: text }
    card:
      choice: Ship the widget?
      options:
        - { name: ship, effect: The run ends here as done. }
        - { name: hold, effect: The run is parked with widget-orch. }
    next:
      - { if: answer=hold, to: park }
YAML
)" "$WS" || { _srun_down; return 1; }
  local out agent=widget-a1b2-build-r1 id sbx root key keyfile fp="pipeline:widget:$_PS_ID:build:1"

  # the agent step: its lane started in a fake sandbox by cel agent start,
  # given its step key, then mailed its task
  _ps_secrets
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_secrets_clean; _srun_down; return 1; }
  _ps_secrets_clean
  assert_contains "$out" "widget run $_PS_ID: started build (round 1): its agent $agent in a fake sandbox, given its step key and mailed its task" || { _srun_down; return 1; }
  sbx="$("$CEL_ROOT/bin/cel" sandbox list | jq -r --arg a "$agent" '.[] | select(.owner == $a) | .id')"
  [ -n "$sbx" ] || { echo "no sandbox for $agent"; "$CEL_ROOT/bin/cel" sandbox list; _srun_down; return 1; }
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  # it holds no key of the steward's: none of its files, nor its runtime's
  # environment, has one; it reaches models only through its capped token
  # and the model link at 127.0.0.1:8318
  root="$RT/fake/fake-$sbx/root"
  ! grep -rqF cel-test-host "$root" "$TMUX_FAKE_DIR" \
    || { echo "a host secret reached the sandbox: $(grep -rlF cel-test-host "$root" "$TMUX_FAKE_DIR")"; _srun_down; return 1; }
  grep -q '^ANTHROPIC_AUTH_TOKEN=celsbx_' "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  assert_eq "$(sed -n 2p "$TMUX_FAKE_DIR/observed") $(sed -n 4p "$TMUX_FAKE_DIR/observed")" "$agent http://127.0.0.1:8318" || { _srun_down; return 1; }
  assert_eq "$(_ps_mail "select(.to == \"$agent\") | .from" alpha)" '["steward"]' || { _srun_down; return 1; }
  # its step key: in its sandbox (0600), kept on the host in a folder of its
  # own (0600), and never mailed or logged - the task says where it is
  keyfile="$XDG_DATA_HOME/cel/step-keys/alpha/widget/$_PS_ID/build.1"
  key="$(cat "$keyfile" 2>/dev/null)"
  [ "${#key}" = 32 ] || { echo "no step key kept at $keyfile"; _srun_down; return 1; }
  assert_eq "$(stat -c %a "$keyfile") $(stat -c %a "$root/cel/state/step-key.build.1")" "600 600" || { _srun_down; return 1; }
  assert_eq "$(cat "$root/cel/state/step-key.build.1")" "$key" || { _srun_down; return 1; }
  ! grep -qF "$key" "$CEL_INBOX_DIR/alpha.jsonl" "$R/events.jsonl" || { echo "the step key was mailed or logged"; _srun_down; return 1; }
  assert_contains "$(_ps_mail "select(.to == \"$agent\") | .message" alpha)" "--fp \\\"$fp:\$(cat /cel/state/step-key.build.1)\\\"" || { _srun_down; return 1; }

  # a forger hands over first, as the agent, with the step's condition key
  # but not its step key; then the agent hands over (its relay brings its
  # mail up as itself), its key after the condition key: the agent's is taken
  (cd "$WS" && "$CEL_ROOT/bin/cel" inbox send widget-orch '{"pr": "widget#666"}' --from "$agent" --fp "$fp") >/dev/null 2>&1 \
    || { _srun_down; return 1; }
  (cd "$WS" && "$CEL_ROOT/bin/cel" inbox send widget-orch '{"pr": "widget#7"}' --from "$agent" --fp "$fp:$key") >/dev/null 2>&1 \
    || { _srun_down; return 1; }
  _ps_secrets
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_secrets_clean; _srun_down; return 1; }
  _ps_secrets_clean
  assert_contains "$out" "build: ignored mail $(_ps_mail "select(.fp == \"$fp\") | .id" alpha | jq -r '.[0]') from $agent: its condition key does not carry the step's key" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "build returned its fields" || { _srun_down; return 1; }
  assert_contains "$out" "started check (round 1): its command runs" || { _srun_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_returned" and .step == "build") | .handover.pr')" '["widget#7"]' || { _srun_down; return 1; }
  [ ! -e "$keyfile" ] || { echo "the step key outlived its step"; _srun_down; return 1; }

  # the script: its command ran with exactly its pipeline's environment
  _until "[ -f '$R/steps/check.1/exit' ]" || { _srun_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "check returned its fields" || { echo "$out"; cat "$R/steps/check.1/stderr"; _srun_down; return 1; }
  grep -qx CHECK_LEVEL "$R/steps/check.1/env-names" || { cat "$R/steps/check.1/env-names"; _srun_down; return 1; }
  assert_eq "$(grep -vxE 'CEL_HANDOVER|CHECK_LEVEL|HOME|OLDPWD|PATH|PWD|SHLVL|_' "$R/steps/check.1/env-names")" "" || { _srun_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_returned" and .step == "check") | .handover')" '[{"report":"widget#7 checked"}]' || { _srun_down; return 1; }

  # the decision: one card, the step's, which only a person's answer moves
  assert_contains "$out" "started ship (round 1): a decision for the owner" || { _srun_down; return 1; }
  id="$(_ps_mail 'select(.kind == "decision") | .id' alpha | jq -r '.[0]')"
  assert_eq "$(_ps_mail 'select(.kind == "decision") | [.choice, (.options | map(.label) | join(","))]' alpha)" '[["Ship the widget?","ship,hold"]]' || { _srun_down; return 1; }
  out="$(cd "$WS" && CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" decide answer "$id" --option 1 --by owner 2>&1)" || { echo "$out"; _srun_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "the owner answered card $id \"ship\": ship returned it" || { _srun_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_returned" and .step == "ship") | [.by, .handover.answer]')" '[["owner","ship"]]' || { _srun_down; return 1; }
  assert_eq "$(cd "$WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$_PS_ID" --json | jq -r .status)" done || { _srun_down; return 1; }
  _srun_down
}

# A STEP THAT HANDS OVER WITHOUT A FIELD IT DECLARES FAILS, naming it; the
# run goes to the step's unmatched (park) and the owner gets one card, as
# a limit's, and its product agent is told.
test_pipeline_steps_a_missing_field_fails_the_step_and_parks_the_run_with_one_card() {
  rt_fixture_install || return 1
  WS="$(mktemp -d)"
  trap 'rm -rf "$WS"' EXIT
  export CEL_INBOX_DIR="$WS/inbox"
  mkdir -p "$CEL_INBOX_DIR" && : >"$CEL_INBOX_DIR/demo.jsonl"
  printf 'name: demo\nrepos:\n  - name: widget\n' >"$WS/workspace.yaml"
  _ps_run "$(cat <<'YAML'
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: check
    kind: script
    run: 'printf "{}" > "$CEL_HANDOVER"'
    returns: { report: text }
  - id: land
    kind: script
    run: 'true'
YAML
)" "$WS" || return 1
  local out cards
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  _until "[ -f '$R/steps/check.1/exit' ]" || return 1
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "check failed: its handover does not fit: check returns report (text), and it is missing" || return 1
  assert_contains "$out" "moved check > park: check failed, and goes to its unmatched" || return 1
  assert_eq "$(_ps_events 'select(.event == "step_failed") | .reason')" '["its handover does not fit: check returns report (text), and it is missing"]' || return 1
  # one whole card, filed after the move, through cel decide
  cards="$(_ps_mail 'select(.kind == "decision")' demo)"
  assert_eq "$(jq length <<<"$cards")" 1 || return 1
  assert_eq "$(jq -r '.[0] | [.asker, .group_key, (.options | map(.label) | join(","))] | join(" ")' <<<"$cards")" \
    "widget-orch widget-run-parks go on,retry,stop" || return 1
  assert_eq "$(jq -r '.[0] | [.happened, .choice, .if_ignored, (.options[] | .effect)] | map(length > 20) | all' <<<"$cards")" true || return 1
  assert_contains "$(jq -r '.[0].happened' <<<"$cards")" "check returns report (text), and it is missing" || return 1
  assert_eq "$(_ps_events 'select(.event == "card") | .card')" "$(jq -c '[.[0].id]' <<<"$cards")" || return 1
  # the product agent it is parked with is told
  assert_contains "$(_ps_mail 'select(.to == "widget-orch" and .from == "steward") | .message' demo)" "run $_PS_ID is parked with you" || return 1
  # a second tick files nothing, starts nothing, writes nothing
  local before; before="$(cat "$R/events.jsonl")"
  out="$(_ps_tick 2>&1)" || return 1
  assert_eq "$out" "" || return 1
  assert_eq "$(cat "$R/events.jsonl")" "$before" || return 1
  assert_eq "$(_ps_mail 'select(.kind == "decision")' demo | jq length)" 1 || return 1
  # a person answers stop: the run ends there
  out="$(cd "$WS" && CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" decide answer "$(jq -r '.[0].id' <<<"$cards")" --option 3 --by owner 2>&1)" || { echo "$out"; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "\"stop\": moved park > done" || return 1
  assert_eq "$(_ps_events 'select(.event == "decided") | [.by, .to, .via]')" '[["owner","done","shell"]]'
}

# A STEP'S KEY IS ITS AGENT'S ALONE: kept in a host-only folder, which the
# guard keeps every agent out of, and printed by `cel pipeline key` to that
# step's agent (by the rule an agent reads only its own mail by) or a
# person - never to another agent. The agent's handover carries it.
test_pipeline_steps_a_step_key_is_given_to_its_own_agent_alone() {
  rt_fixture_install || return 1
  WS="$(mktemp -d)"
  trap 'rm -rf "$WS"' EXIT
  export CEL_INBOX_DIR="$WS/inbox"
  mkdir -p "$CEL_INBOX_DIR" && : >"$CEL_INBOX_DIR/demo.jsonl"
  printf 'name: demo\nrepos:\n  - name: widget\n' >"$WS/workspace.yaml"
  _ps_run "$(cat <<'YAML'
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: plan
    kind: agent
    lifespan: long-lived
    owner: product-agent
    takes: { request: text }
    returns: { task: text }
YAML
)" "$WS" || return 1
  local out key keyfile="$XDG_DATA_HOME/cel/step-keys/demo/widget/$_PS_ID/plan.1" role c
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "started plan (round 1): gave widget-orch its step key and mailed it its task" || return 1
  key="$(cat "$keyfile" 2>/dev/null)"
  [ "${#key}" = 32 ] || { echo "no step key kept at $keyfile"; return 1; }
  assert_contains "$(_ps_mail 'select(.to == "widget-orch" and .from == "steward") | .message' demo)" "\$(cel pipeline key widget $_PS_ID plan)" || return 1

  # its agent gets it; another agent is refused; a person's shell gets any
  _pk() { (cd "$WS" && env -u CEL_ROLE -u CEL_ROLE_FILE -u CEL_INBOX_ME "$@" "$CEL_ROOT/bin/cel" pipeline key widget "$_PS_ID" plan); }
  assert_eq "$(_pk CEL_ROLE=orchestrator CEL_INBOX_ME=widget-orch)" "$key" || return 1
  out="$(_pk CEL_ROLE=solo CEL_INBOX_ME=widget-a1b2-build-r1 2>&1)" && { echo "another agent got the key: $out"; return 1; }
  assert_contains "$out" "plan of widget run $_PS_ID is widget-orch's step, not this agent's (widget-a1b2-build-r1)" || return 1
  assert_eq "$(_pk)" "$key" || return 1

  # no agent reaches the folder itself, however it names it
  source "$CEL_ROOT/lib/guard.sh"
  local -a deny=(
    "cat $keyfile" 'cat ~/.local/share/cel/step-keys/demo/widget/x/plan.1'
    "cd $XDG_DATA_HOME/cel && cat step-k*/*/*/*/*" 'ls "$XDG_DATA_HOME/cel/step-keys"'
    'python3 -c "import os; print(os.listdir(os.path.join(os.environ[\"XDG_DATA_HOME\"], \"cel\", \"step-keys\")))"')
  for role in solo orchestrator root core member other; do
    for c in "${deny[@]}"; do
      case "$(guard_classify "$role" "$c")" in deny*) ;; *) echo "$role allowed: $c"; return 1;; esac
    done
    case "$(guard_classify_read "$role" "$keyfile")" in deny*) ;; *) echo "$role reads a step key"; return 1;; esac
    case "$(guard_classify_path "$role" "$keyfile")" in deny*) ;; *) echo "$role writes a step key"; return 1;; esac
  done
  case "$(guard_classify solo "cel pipeline key widget $_PS_ID plan")" in allow) ;; *) echo "cel pipeline key refused"; return 1;; esac

  # its handover, with the key, is taken; the key goes with its step
  (cd "$WS" && "$CEL_ROOT/bin/cel" inbox send widget-orch '{"task": "Make it blue"}' --from widget-orch --fp "pipeline:widget:$_PS_ID:plan:1:$key") >/dev/null 2>&1 || return 1
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "plan returned its fields" || return 1
  [ ! -e "$keyfile" ] || { echo "the step key outlived its step"; return 1; }
}
