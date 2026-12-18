# shellcheck shell=bash
# RUNNING STEPS, FROM OUTSIDE (docs/pipelines.md "Running steps"): the real
# `cel pipeline tick` - the steward's run engine - takes a fixture run
# through each step kind with cel's own launchers: an agent step's lane
# started by `cel agent start`, on this host or in a `fake` sandbox (stand-in
# Rex, tmux and runtime: tests/lib/sandbox-agent.sh, tests/lib/fake-rex), and
# shut down when its step ends; a script step's command; an owner decision's
# card through real `cel decide` in the test's mailbox. No real agent,
# sandbox or unit is started. (Each rule on its own, with fake hands, is
# rust/crates/cel-pipeline/tests/steps.rs.)
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/sandbox-agent.sh"

_PS_ID=261208-100000-a1b2

# A run of the pipeline in $1 (YAML), created now, in the workspace at $2 ->
# R, its folder.
_ps_run() { # <pipeline.yaml> <ws> [input JSON: the run's input, request by default]
  local input='{"request": "Add a widget"}'
  [ -z "${3:-}" ] || input="$3"
  R="$2/.cel/runs/widget/$_PS_ID"
  mkdir -p "$R" "$2/.cel/pipelines" || return 1
  printf '%s\n' "$1" >"$2/.cel/pipelines/widget.yaml"
  jq -cn --argjson p "$(yq -c . "$2/.cel/pipelines/widget.yaml")" --argjson i "$input" --arg at "$(date -Is)" \
    '{seq: 1, at: $at, by: "owner", event: "run_created", pipeline: $p, start: "owner", input: $i}' \
    >"$R/events.jsonl"
}
_ps_tick() { (cd "$WS" && "$CEL_ROOT/bin/cel" pipeline tick); }
_ps_events() { jq -sc "[.[] | $1]" "$R/events.jsonl"; }
_ps_mail() { jq -sc "[.[] | $1]" "$CEL_INBOX_DIR/$2.jsonl"; }
_ps_wait() { # <file> - until it is there, for up to a minute
  local i
  for i in $(seq 1 600); do [ -e "$1" ] && return 0; sleep 0.1; done
  echo "never there: $1"; return 1
}

# THE STAND-INS OF tests/lib/sandbox-agent.sh, WITH THE STATEFUL FAKE REX
# (tests/lib/fake-rex: sessions that can be inspected and closed, each
# terminal a real process) in place of its one-shot one, so an agent's
# session can be closed as well as opened -> RT, WS. A launch - `rex new`,
# which `cel agent start` waits for - sleeps while $RT/hold-launch is there
# (a minute at most), and fails while $RT/fail-launch is.
_ps_setup() { # [runtime]
  _srun_setup "${1:-claude}" || return 1
  export FAKE_REX_DIR="$RT/rex"
  cat > "$RT/bin/rex" <<'SH'
#!/bin/bash
if [ "${1:-}" = new ]; then
  for _ in $(seq 1 600); do [ -e "${FAKE_REX_DIR%/*}/hold-launch" ] || break; sleep 0.1; done
  [ ! -e "${FAKE_REX_DIR%/*}/fail-launch" ] || { echo "Error: no Rex server answered" >&2; exit 1; }
fi
exec "$CEL_ROOT/tests/lib/fake-rex" "$@"
SH
  chmod +x "$RT/bin/rex"
  WS="$RT/ws"
  # the map `cel agent start` resumes a folder's last session from, the
  # test's own
  export CEL_ORCH_SESSIONS="$RT/orch-sessions.json"
}
_ps_down() {
  local p rc=0
  rm -f "$RT/hold-launch"
  for p in $(jq -r '.pids[]?' "$FAKE_REX_DIR/state.json" 2>/dev/null); do _srun_end "$p" || rc=1; done
  unset FAKE_REX_DIR CEL_ORCH_SESSIONS CEL_FORGE_GH
  _srun_down && return "$rc"
}

# WHAT IS LEFT OF A ONE-TIME AGENT, one line each - nothing once it is shut
# down (docs/pipelines.md "When a step ends"): its runtime, its Rex session
# or any file of its Rex record, its folder, a worktree in it, its row in the
# map `cel agent start` resumes sessions from, its row in `cel agent list`.
_ps_left() { # <agent> <its folder> [<its runtime pid>]
  local a="$1" d="$2" pid="${3:-}" f
  [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null || echo "its runtime $pid still runs"
  jq -e --arg a "$a" 'any(.sessions[]; .label == $a)' "$FAKE_REX_DIR/state.json" >/dev/null 2>&1 && echo "its Rex session"
  for f in "$CEL_REX_STATE/$a".*; do [ ! -e "$f" ] || echo "its Rex record's file $f"; done
  [ ! -e "$d" ] || echo "its folder $d"
  git -C "$WS/repos/widget" worktree list --porcelain | sed -n 's/^worktree //p' | grep -F -- "$d" | sed 's/^/its worktree /'
  jq -e --arg d "$d" 'keys | any(. == $d or startswith($d + "/"))' "$CEL_ORCH_SESSIONS" >/dev/null 2>&1 \
    && echo "its session's row in $CEL_ORCH_SESSIONS"
  (cd "$WS" && "$CEL_ROOT/bin/cel" agent list --json) | jq -e --arg a "$a" 'any(.result.agents[]; .name == $a)' >/dev/null 2>&1 \
    && echo "its row in cel agent list"
  return 0
}
# What its runtime's hook records once it reports its session (`cel agent
# note`): the stand-in runtime runs no hook, so the test writes it.
_ps_session_noted() { # <its folder> <session>
  (. "$CEL_ROOT/lib/run.sh" && _run_sessions_record "$1" "$2" omp)
}

# The steward's own environment holds keys a step must never see.
_ps_secrets() { export GH_TOKEN=cel-test-host-gh-secret OMP_GATEWAY_TOKEN=cel-test-host-gateway-secret CEL_TEST_STEWARD_ONLY=cel-test-host-steward; }
_ps_secrets_clean() { unset GH_TOKEN OMP_GATEWAY_TOKEN CEL_TEST_STEWARD_ONLY; }

# THE FORGE OF A RUN'S PR, stood in: gh, recorded in $RT/forge. Its PR is
# number 12 (the fixture's), listed on its branch once it is opened.
_ps_forge_stub() {
  mkdir -p "$RT/forge" || return 1
  cat >"$RT/forge/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$RT/forge/gh.log"
case "\$1 \$2" in
  "pr create") touch "$RT/forge/opened"; echo "https://github.com/acme/widget/pull/12" ;;
  "pr view") cat "$CEL_ROOT/tests/fixtures/forge/github/pr-view.json" ;;
  "pr list") if [ -e "$RT/forge/opened" ]; then printf '[%s]\n' "\$(cat "$CEL_ROOT/tests/fixtures/forge/github/pr-view.json")"; else echo '[]'; fi ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
SH
  chmod +x "$RT/forge/gh" && export CEL_FORGE_GH="$RT/forge/gh"
}

test_pipeline_steps_an_agent_a_script_and_a_decision_run_through_the_tick() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_run "$(cat <<'YAML'
pipeline: widget
version: 1
input: { request: text, task: text, base_ref: ref, owned_files: "glob[]" }
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: build
    kind: agent
    lifespan: one-time
    profile: sbx
    runs_on: { sandbox: fake }
    takes: { request: text, task: text, base_ref: ref, owned_files: "glob[]" }
    returns: { pr: pr, branch: ref, head: sha, summary: text }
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
)" "$WS" '{"request": "Add a widget", "task": "Add a widget", "base_ref": "main", "owned_files": ["widget.txt"]}' || { _ps_down; return 1; }
_ps_forge_stub || { _ps_down; return 1; }
  local out agent=widget-a1b2-build-r1 id sbx root key keyfile fp="pipeline:widget:$_PS_ID:build:1" tip
  local ldir="$R/steps/build.1/launch" edir="$R/steps/build.1/end"

  # the agent step: its lane's launch - cel agent start, in a fake sandbox -
  # is started detached from the tick; once that has ended well, the next
  # tick gives the agent its step key and mails it its task
  _ps_secrets
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_secrets_clean; _ps_down; return 1; }
  _ps_secrets_clean
  assert_contains "$out" "widget run $_PS_ID: started build (round 1): its agent $agent is starting in a fake sandbox" || { _ps_down; return 1; }
  _ps_wait "$ldir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$ldir/exit")" 0 || { cat "$ldir/stdout" "$ldir/stderr"; _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "widget run $_PS_ID: build: its agent $agent is up in a fake sandbox, given its step key and mailed its task" || { _ps_down; return 1; }
  sbx="$("$CEL_ROOT/bin/cel" sandbox list | jq -r --arg a "$agent" '.[] | select(.owner == $a) | .id')"
  [ -n "$sbx" ] || { echo "no sandbox for $agent"; "$CEL_ROOT/bin/cel" sandbox list; _ps_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox resolve "$sbx" | jq -r .receipt.branch)" "pipeline/$_PS_ID" || { _ps_down; return 1; }
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _ps_down; return 1; }
  # it holds no key of the steward's: none of its files, nor its runtime's
  # environment, has one; it reaches models only through its capped token
  # and the model link at 127.0.0.1:8318
  root="$RT/fake/fake-$sbx/root"
  ! grep -rqF cel-test-host "$root" "$TMUX_FAKE_DIR" \
    || { echo "a host secret reached the sandbox: $(grep -rlF cel-test-host "$root" "$TMUX_FAKE_DIR")"; _ps_down; return 1; }
  grep -q '^ANTHROPIC_AUTH_TOKEN=celsbx_' "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _ps_down; return 1; }
  assert_eq "$(sed -n 2p "$TMUX_FAKE_DIR/observed") $(sed -n 4p "$TMUX_FAKE_DIR/observed")" "$agent http://127.0.0.1:8318" || { _ps_down; return 1; }
  assert_eq "$(_ps_mail "select(.to == \"$agent\") | .from" alpha)" '["steward"]' || { _ps_down; return 1; }
  # its step key: in its sandbox (0600), kept on the host in a folder of its
  # own (0600), and never mailed or logged - the task says where it is
  keyfile="$XDG_DATA_HOME/cel/step-keys/alpha/widget/$_PS_ID/build.1"
  key="$(cat "$keyfile" 2>/dev/null)"
  [ "${#key}" = 32 ] || { echo "no step key kept at $keyfile"; _ps_down; return 1; }
  assert_eq "$(stat -c %a "$keyfile") $(stat -c %a "$root/cel/state/step-key.build.1")" "600 600" || { _ps_down; return 1; }
  assert_eq "$(cat "$root/cel/state/step-key.build.1")" "$key" || { _ps_down; return 1; }
  ! grep -qF "$key" "$CEL_INBOX_DIR/alpha.jsonl" "$R/events.jsonl" || { echo "the step key was mailed or logged"; _ps_down; return 1; }
  assert_contains "$(_ps_mail "select(.to == \"$agent\") | .message" alpha)" "--fp \\\"$fp:\$(cat /cel/state/step-key.build.1)\\\"" || { _ps_down; return 1; }

  # what it leaves in its sandbox: a commit on the run's branch, which the
  # sandbox was launched on (its work folder, the product's repo at base)
  assert_eq "$(git -C "$root/cel/work" rev-parse --abbrev-ref HEAD)" "pipeline/$_PS_ID" || { _ps_down; return 1; }
  printf 'two\n' >"$root/cel/work/widget.txt" && git -C "$root/cel/work" add widget.txt \
    && git -C "$root/cel/work" -c user.name=t -c user.email=t@example.com commit -qm two || { _ps_down; return 1; }
  tip="$(git -C "$root/cel/work" rev-parse HEAD)"

  # a forger hands over first, as the agent, with the step's condition key
  # but not its step key; then the agent hands over (its relay brings its
  # mail up as itself), its key after the condition key: the agent's is taken
  (cd "$WS" && "$CEL_ROOT/bin/cel" inbox send widget-orch '{"pr": "widget#666"}' --from "$agent" --fp "$fp") >/dev/null 2>&1 \
    || { _ps_down; return 1; }
  (cd "$WS" && "$CEL_ROOT/bin/cel" inbox send widget-orch '{"pr": "widget#99", "summary": "Add the widget"}' --from "$agent" --fp "$fp:$key") >/dev/null 2>&1 \
    || { _ps_down; return 1; }
  _ps_secrets
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_secrets_clean; _ps_down; return 1; }
  _ps_secrets_clean
  assert_contains "$out" "build: ignored mail $(_ps_mail "select(.fp == \"$fp\") | .id" alpha | jq -r '.[0]') from $agent: its condition key does not carry the step's key" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build returned its fields" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "started check (round 1): its command runs" || { _ps_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_returned" and .step == "build") | .handover.pr')" '["widget#12"]' || { _ps_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_returned" and .step == "build") | .handover.head')" "[\"$tip\"]" || { _ps_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_returned" and .step == "build") | .handover.branch')" "[\"pipeline/$_PS_ID\"]" || { _ps_down; return 1; }
  ! git -C "$WS/repos/widget" rev-parse -q --verify "refs/heads/pipeline/$_PS_ID" >/dev/null \
    || { echo "a local ref of the brought-out branch was left in the repo"; _ps_down; return 1; }
  [ ! -e "$keyfile" ] || { echo "the step key outlived its step"; _ps_down; return 1; }

  # its step has ended, so its agent is shut down, detached as it was
  # started: its sandbox destroyed - once its work is saved to the host,
  # as cel sandbox destroy saves it - its session closed, its folder gone
  assert_contains "$out" "build: its round 1 has ended, so its agent $agent is shut down" || { echo "$out"; _ps_down; return 1; }
  _ps_wait "$edir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$edir/exit")" 0 || { cat "$edir/stdout" "$edir/stderr"; _ps_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox list --all | jq -r --arg i "$sbx" '.[] | select(.id == $i) | .state')" destroyed || { _ps_down; return 1; }
  assert_eq "$(git -C "$WS/repos/widget" rev-parse -q --verify "refs/cel-sandbox/$sbx/heads/pipeline/$_PS_ID")" "$tip" \
    || { echo "its sandbox went without its work saved"; _ps_down; return 1; }
  [ ! -e "$CEL_REX_STATE/$agent.json" ] || { echo "its session's record is still there"; _ps_down; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 0 || { _ps_down; return 1; }
  [ ! -e "$WS/.cel/solo/widget/lane-a1b2-build-r1" ] || { echo "its folder is still there"; _ps_down; return 1; }

  # the script: its command ran with exactly its pipeline's environment
  _until "[ -f '$R/steps/check.1/exit' ]" || { _ps_down; return 1; }
  # the step ends on its own clock: the tick that started it may already have taken it in, so
  # what the engine said is that tick's words and the next one's together
  local said="$out"
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  out="$said
$out"
  assert_contains "$out" "check returned its fields" || { echo "$out"; cat "$R/steps/check.1/stderr"; _ps_down; return 1; }
  grep -qx CHECK_LEVEL "$R/steps/check.1/env-names" || { cat "$R/steps/check.1/env-names"; _ps_down; return 1; }
  assert_eq "$(grep -vxE 'CEL_HANDOVER|CHECK_LEVEL|HOME|OLDPWD|PATH|PWD|SHLVL|_' "$R/steps/check.1/env-names")" "" || { _ps_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_returned" and .step == "check") | .handover')" '[{"report":"widget#12 checked"}]' || { _ps_down; return 1; }

  # the decision: one card, the step's, which only a person's answer moves
  assert_contains "$out" "started ship (round 1): a decision for the owner" || { _ps_down; return 1; }
  id="$(_ps_mail 'select(.kind == "decision") | .id' alpha | jq -r '.[0]')"
  assert_eq "$(_ps_mail 'select(.kind == "decision") | [.choice, (.options | map(.label) | join(","))]' alpha)" '[["Ship the widget?","ship,hold"]]' || { _ps_down; return 1; }
  out="$(cd "$WS" && CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" decide answer "$id" --option 1 --by owner 2>&1)" || { echo "$out"; _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "the owner answered card $id \"ship\": ship returned it" || { _ps_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_returned" and .step == "ship") | [.by, .handover.answer]')" '[["owner","ship"]]' || { _ps_down; return 1; }
  assert_eq "$(cd "$WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$_PS_ID" --json | jq -r .status)" done || { _ps_down; return 1; }
  _ps_down
}

# A ONE-STEP RUN OF A SANDBOXED IMPLEMENT: its input is the task, the base
# and the files it may change (its intake's owned files).
_ps_implement_pipeline() {
  cat <<'YAML'
pipeline: widget
version: 1
start: [owner]
input: { task: text, base_ref: ref, owned_files: "glob[]" }
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: implement
    kind: agent
    lifespan: one-time
    profile: sbx
    runs_on: { sandbox: fake }
    takes: { task: text, base_ref: ref, owned_files: "glob[]" }
    returns: { pr: pr, branch: ref, head: sha, summary: text }
YAML
}

# THE RUN UP TO ITS AGENT'S HANDOVER: the implement step's agent is up in its
# fake sandbox, which is on the run's branch, and its task is mailed. Sets
# PS_AGENT, PS_SBX and PS_ROOT (the sandbox's root).
_ps_implement_up() {
  local out ldir="$R/steps/implement.1/launch"
  PS_AGENT="widget-a1b2-implement-r1"
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "started implement (round 1): its agent $PS_AGENT is starting in a fake sandbox" || return 1
  _ps_wait "$ldir/exit" || return 1
  assert_eq "$(cat "$ldir/exit")" 0 || { cat "$ldir/stdout" "$ldir/stderr"; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "implement: its agent $PS_AGENT is up in a fake sandbox, given its step key and mailed its task" || return 1
  PS_SBX="$("$CEL_ROOT/bin/cel" sandbox list | jq -r --arg a "$PS_AGENT" '.[] | select(.owner == $a) | .id')"
  [ -n "$PS_SBX" ] || { echo "no sandbox for $PS_AGENT"; return 1; }
  PS_ROOT="$RT/fake/fake-$PS_SBX/root"
  assert_eq "$(git -C "$PS_ROOT/cel/work" rev-parse --abbrev-ref HEAD)" "pipeline/$_PS_ID" || return 1
}

# THE AGENT HANDS ITS IMPLEMENT STEP OVER with the JSON $1, under the step's
# condition key and its own step key (as the agent's own mail carries them).
_ps_hand_over() { # <handover JSON>
  local key fp="pipeline:widget:$_PS_ID:implement:1"
  key="$(cat "$XDG_DATA_HOME/cel/step-keys/alpha/widget/$_PS_ID/implement.1" 2>/dev/null)"
  [ "${#key}" = 32 ] || { echo "no step key kept for implement"; return 1; }
  (cd "$WS" && "$CEL_ROOT/bin/cel" inbox send widget-orch "$1" --from "$PS_AGENT" --fp "$fp:$key") >/dev/null 2>&1
}

# THE STEP HAS FAILED AND ITS AGENT IS SHUT DOWN, KEEPING ITS SANDBOX: the
# sandbox is not destroyed - its work stays in it, to be saved when it idles -
# and no PR was opened for the branch.
_ps_failed_and_kept() {
  local edir="$R/steps/implement.1/end" st
  _ps_tick >/dev/null 2>&1
  _ps_wait "$edir/exit" || return 1
  assert_eq "$(cat "$edir/exit")" 0 || { cat "$edir/stdout" "$edir/stderr"; return 1; }
  st="$("$CEL_ROOT/bin/cel" sandbox list --all | jq -r --arg i "$PS_SBX" '.[] | select(.id == $i) | .state')"
  [ -n "$st" ] && [ "$st" != destroyed ] || { echo "its sandbox $PS_SBX went ($st) with its work"; return 1; }
  [ ! -e "$RT/forge/opened" ] || { echo "a PR was opened for a branch that was not brought out"; return 1; }
}

# A sandboxed implement step whose agent makes NO commit on the run's branch:
# its branch cannot be brought out, the step fails naming the branch, and its
# sandbox is kept.
test_pipeline_steps_a_sandboxed_step_with_no_commits_fails_naming_its_branch_and_keeps_its_sandbox() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_run "$(_ps_implement_pipeline)" "$WS" '{"task": "Add a widget", "base_ref": "main", "owned_files": ["widget.txt"]}' || { _ps_down; return 1; }
  _ps_forge_stub || { _ps_down; return 1; }
  _ps_implement_up || { _ps_down; return 1; }
  _ps_hand_over '{"pr": "widget#99", "summary": "Nothing to add"}' || { _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "implement failed: its branch could not be brought out: no commits: pipeline/$_PS_ID has none beyond origin/main in sandbox $PS_SBX" \
    || { echo "$out"; _ps_down; return 1; }
  _ps_kept_pointers "$out" "$PS_SBX" || { _ps_down; return 1; }
  _ps_failed_and_kept || { _ps_down; return 1; }
  _ps_down
}

# A sandboxed implement step whose work is on ANOTHER branch of the sandbox:
# the run's branch has none, so the step fails naming the branch the work is
# on, and its sandbox is kept.
test_pipeline_steps_a_sandboxed_step_whose_work_is_on_another_branch_fails_naming_both() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_run "$(_ps_implement_pipeline)" "$WS" '{"task": "Add a widget", "base_ref": "main", "owned_files": ["widget.txt"]}' || { _ps_down; return 1; }
  _ps_forge_stub || { _ps_down; return 1; }
  _ps_implement_up || { _ps_down; return 1; }
  git -C "$PS_ROOT/cel/work" checkout -q -b feature \
    && printf 'two\n' >"$PS_ROOT/cel/work/widget.txt" && git -C "$PS_ROOT/cel/work" add widget.txt \
    && git -C "$PS_ROOT/cel/work" -c user.name=t -c user.email=t@example.com commit -qm two || { _ps_down; return 1; }
  _ps_hand_over "{\"pr\": \"widget#99\", \"branch\": \"pipeline/$_PS_ID\", \"summary\": \"Add the widget\"}" || { _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "implement failed: its branch could not be brought out: wrong branch: sandbox $PS_SBX's work is on feature, not pipeline/$_PS_ID, the run's branch" \
    || { echo "$out"; _ps_down; return 1; }
  _ps_kept_pointers "$out" "$PS_SBX" || { _ps_down; return 1; }
  _ps_failed_and_kept || { _ps_down; return 1; }
  _ps_down
}

# A sandboxed implement step whose commit touches a file its run did not
# allow: cel sandbox collect refuses it in its own words, the step fails with
# them, and its sandbox is kept.
test_pipeline_steps_a_sandboxed_step_whose_bring_out_collect_refuses_fails_in_its_words() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_run "$(_ps_implement_pipeline)" "$WS" '{"task": "Add a widget", "base_ref": "main", "owned_files": ["widget.txt"]}' || { _ps_down; return 1; }
  _ps_forge_stub || { _ps_down; return 1; }
  _ps_implement_up || { _ps_down; return 1; }
  printf 'two\n' >"$PS_ROOT/cel/work/other.txt" && git -C "$PS_ROOT/cel/work" add other.txt \
    && git -C "$PS_ROOT/cel/work" -c user.name=t -c user.email=t@example.com commit -qm two || { _ps_down; return 1; }
  _ps_hand_over "{\"pr\": \"widget#99\", \"summary\": \"Add the widget\"}" || { _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "implement failed: its branch could not be brought out: cel sandbox collect: refused: paths outside the allowed set (widget.txt): other.txt" \
    || { echo "$out"; _ps_down; return 1; }
  _ps_kept_pointers "$out" "$PS_SBX" || { _ps_down; return 1; }
  _ps_failed_and_kept || { _ps_down; return 1; }
  _ps_down
}

# A BRING-OUT REFUSAL NAMES ITS KEPT SANDBOX, AND THE OWNER'S TWO WAYS OUT OF
# IT: cel sandbox collect brings it out by hand, cel sandbox destroy --discard
# throws its work away. Nothing else destroys a kept sandbox.
_ps_kept_pointers() { # <refusal> <sandbox id>
  assert_contains "$1" "sandbox $2 is kept with its work" || return 1
  assert_contains "$1" "cel sandbox collect $2 --repo " || return 1
  assert_contains "$1" " --pr-base main " || return 1
  assert_contains "$1" "cel sandbox destroy $2 --discard" || return 1
}

# origin/main moves on, as a fetch of the product's repo sees it (a land, a
# reviewer's fetch): a commit of its own pushed to the origin, fetched here.
_ps_main_moves() {
  local m="$RT/main-mover"
  rm -rf "$m" && git clone -q -b main "$RT/origin/widget.git" "$m" \
    && git -C "$m" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m 'main moves on' \
    && git -C "$m" push -q origin main \
    && git -C "$WS/repos/widget" fetch -q origin
}

# THE ENGINE'S OWN LAUNCH OF A ROUND of the run's branch (pipeline_launch: cel
# agent start in a fake sandbox, on the run's branch, cut from origin/main) ->
# PS_AGENT, PS_SBX and PS_ROOT (the sandbox's root).
_ps_launch_round() { # <lane>
  local out
  PS_AGENT="widget-$1"
  out="$(cd "$WS" && . "$CEL_ROOT/lib/pipeline.sh" && pipeline_launch "$WS" widget "$1" sbx fake \
    --repo widget --base-ref main --sandbox-branch "pipeline/$_PS_ID")" || { echo "$out"; return 1; }
  PS_SBX="$("$CEL_ROOT/bin/cel" sandbox list | jq -r --arg a "$PS_AGENT" '.[] | select(.owner == $a) | .id')"
  [ -n "$PS_SBX" ] || { echo "no sandbox for $PS_AGENT: $out"; return 1; }
  PS_ROOT="$RT/fake/fake-$PS_SBX/root"
  assert_eq "$(git -C "$PS_ROOT/cel/work" rev-parse --abbrev-ref HEAD)" "pipeline/$_PS_ID" || return 1
}

# THE SANDBOX'S WORK: a commit of its own on the run's branch, in its work folder.
_ps_sandbox_commit() { # <file> <subject>
  printf '%s\n' "$2" >"$PS_ROOT/cel/work/$1" && git -C "$PS_ROOT/cel/work" add "$1" \
    && git -C "$PS_ROOT/cel/work" -c user.name=t -c user.email=t@example.com commit -qm "$2"
}

# THE ENGINE'S BRING-OUT of the run's branch from agent $1's sandbox, with the
# implement step's owned file: pipeline_bring_out's answer, or its refusal.
_ps_bring_out() { # <agent>
  local body="$RT/body.md"
  printf 'Add the widget\n' >"$body"
  (cd "$WS" && . "$CEL_ROOT/lib/pipeline.sh" && pipeline_bring_out "$WS" widget "$1" "" "pipeline/$_PS_ID" main "Add the widget" "$body" widget.txt)
}

# ROUND 1 OF THE RUN, BROUGHT OUT, AND ITS SANDBOX DESTROYED as its step's
# shutdown destroys it (saving its work to the host first): the run's branch is
# on origin, and no sandbox of its first round is left.
_ps_round_one() {
  local out
  _ps_launch_round a1b2-implement-r1 || return 1
  _ps_sandbox_commit widget.txt two || return 1
  out="$(_ps_bring_out widget-a1b2-implement-r1)" || { echo "$out"; return 1; }
  assert_eq "$(jq -r .pr <<<"$out")" widget#12 || return 1
  "$CEL_ROOT/bin/cel" sandbox destroy "$PS_SBX" >/dev/null || return 1
}

# THE BASE MOVES ON WHILE THE STEP WORKS: origin/main is no longer the commit
# the run's branch was cut from, and the bring-out brings the branch out all the
# same, against the commit it was cut from.
test_pipeline_steps_a_bring_out_still_brings_out_after_origin_main_moves_on() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_forge_stub || { _ps_down; return 1; }
  local out
  _ps_launch_round a1b2-implement-r1 || { _ps_down; return 1; }
  _ps_sandbox_commit widget.txt two || { _ps_down; return 1; }
  _ps_main_moves || { _ps_down; return 1; }
  out="$(_ps_bring_out widget-a1b2-implement-r1)" || { echo "$out"; _ps_down; return 1; }
  assert_eq "$(jq -r .pr <<<"$out")" widget#12 || { _ps_down; return 1; }
  assert_eq "$(jq -r .head <<<"$out")" "$(git -C "$PS_ROOT/cel/work" rev-parse HEAD)" || { _ps_down; return 1; }
  ! git -C "$WS/repos/widget" rev-parse -q --verify "refs/heads/pipeline/$_PS_ID" >/dev/null \
    || { echo "a local ref of the brought-out branch was left in the repo"; _ps_down; return 1; }
  _ps_down
}

# A LATER ROUND IS BROUGHT OUT AFTER ORIGIN/MAIN MOVED ON BETWEEN THE ROUNDS: it
# starts from the run's branch on origin, which was cut from the base before
# main moved, and its bring-out collects against that base, not origin/main.
test_pipeline_steps_a_later_round_is_brought_out_after_origin_main_moves_on_between_rounds() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_forge_stub || { _ps_down; return 1; }
  local out
  _ps_round_one || { _ps_down; return 1; }
  _ps_main_moves || { _ps_down; return 1; }
  _ps_launch_round a1b2-implement-r2 || { _ps_down; return 1; }
  _ps_sandbox_commit widget.txt three || { _ps_down; return 1; }
  out="$(_ps_bring_out widget-a1b2-implement-r2)" || { echo "$out"; _ps_down; return 1; }
  assert_eq "$(jq -r .pr <<<"$out")" widget#12 || { _ps_down; return 1; }
  assert_eq "$(jq -r .head <<<"$out")" "$(git -C "$PS_ROOT/cel/work" rev-parse HEAD)" || { _ps_down; return 1; }
  assert_eq "$(git -C "$RT/origin/widget.git" rev-parse "refs/heads/pipeline/$_PS_ID")" "$(jq -r .head <<<"$out")" || { _ps_down; return 1; }
  assert_eq "$(grep -c '^pr create ' "$RT/forge/gh.log")" 1 || { echo "a second PR was opened"; _ps_down; return 1; }
  _ps_down
}

# A LATER ROUND THAT COMMITTED NOTHING HAS NO COMMITS: the commits its branch
# already has on origin are the round's start, not its work, so it is refused
# beyond origin/<branch>, and its sandbox is kept.
test_pipeline_steps_a_later_round_that_committed_nothing_fails_with_no_commits_beyond_its_start() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_forge_stub || { _ps_down; return 1; }
  local out
  _ps_round_one || { _ps_down; return 1; }
  _ps_launch_round a1b2-implement-r2 || { _ps_down; return 1; }
  out="$(_ps_bring_out widget-a1b2-implement-r2)" && { echo "a round that committed nothing was brought out: $out"; _ps_down; return 1; }
  assert_contains "$out" "no commits: pipeline/$_PS_ID has none beyond origin/pipeline/$_PS_ID in sandbox $PS_SBX" || { echo "$out"; _ps_down; return 1; }
  _ps_kept_pointers "$out" "$PS_SBX" || { _ps_down; return 1; }
  assert_eq "$(grep -c '^pr create ' "$RT/forge/gh.log")" 1 || { _ps_down; return 1; }
  _ps_down
}

# A RUN'S BRANCH WITH NO BASE ON RECORD IS REFUSED, NOT GUESSED: its base is the
# commit its sandbox was made from, recorded then. origin/main is not put in its
# place, and the refusal names its sandbox.
test_pipeline_steps_a_branch_with_no_base_on_record_is_refused_and_its_sandbox_named() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_forge_stub || { _ps_down; return 1; }
  local out
  _ps_launch_round a1b2-implement-r1 || { _ps_down; return 1; }
  _ps_sandbox_commit widget.txt two || { _ps_down; return 1; }
  git -C "$WS/repos/widget" update-ref -d "refs/cel-sandbox/bases/pipeline/$_PS_ID"
  ! git -C "$WS/repos/widget" rev-parse -q --verify "refs/cel-sandbox/bases/pipeline/$_PS_ID" >/dev/null \
    || { echo "the base on record was not removed"; _ps_down; return 1; }
  out="$(_ps_bring_out widget-a1b2-implement-r1)" && { echo "a branch with no base on record was brought out: $out"; _ps_down; return 1; }
  assert_contains "$out" "keeps no record of the base commit pipeline/$_PS_ID was cut from" || { echo "$out"; _ps_down; return 1; }
  _ps_kept_pointers "$out" "$PS_SBX" || { _ps_down; return 1; }
  [ ! -e "$RT/forge/opened" ] || { echo "a PR was opened for a branch with no base on record"; _ps_down; return 1; }
  _ps_down
}

# A REFUSAL WITH NO ALLOW-LIST NAMES ITS SANDBOX TOO, AND HOW TO BRING IT OUT:
# the step takes no owned_files, so no path of its branch may be brought out.
test_pipeline_steps_a_bring_out_with_no_allow_list_names_its_sandbox() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_forge_stub || { _ps_down; return 1; }
  local out
  _ps_launch_round a1b2-implement-r1 || { _ps_down; return 1; }
  _ps_sandbox_commit widget.txt two || { _ps_down; return 1; }
  out="$(cd "$WS" && . "$CEL_ROOT/lib/pipeline.sh" && pipeline_bring_out "$WS" widget widget-a1b2-implement-r1 "" "pipeline/$_PS_ID" main "Add the widget" "$RT/body.md")" \
    && { echo "a branch with no allow-list was brought out: $out"; _ps_down; return 1; }
  assert_contains "$out" "no allow-list: its takes name no owned_files" || { echo "$out"; _ps_down; return 1; }
  _ps_kept_pointers "$out" "$PS_SBX" || { _ps_down; return 1; }
  _ps_down
}

# A STEP WHOSE BRANCH COULD NOT BE BROUGHT OUT SHUTS ITS AGENT DOWN AND KEEPS ITS
# SANDBOX: the shutdown says so, with the sandbox's id, and nothing says it is gone.
test_pipeline_steps_a_shut_down_agent_whose_sandbox_is_kept_names_it() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_launch_round a1b2-implement-r1 || { _ps_down; return 1; }
  local out rc=0 st
  out="$(cd "$WS" && . "$CEL_ROOT/lib/pipeline.sh" && pipeline_end_agent "$WS" widget a1b2-implement-r1 --keep-sandbox 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "widget-a1b2-implement-r1 is shut down" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "its sandbox $PS_SBX is kept with its work" || { echo "$out"; _ps_down; return 1; }
  case "$out" in *"no session, sandbox"*) echo "a kept sandbox is said to be gone: $out"; _ps_down; return 1 ;; esac
  st="$("$CEL_ROOT/bin/cel" sandbox list --all | jq -r --arg i "$PS_SBX" '.[] | select(.id == $i) | .state')"
  [ -n "$st" ] && [ "$st" != destroyed ] || { echo "its sandbox $PS_SBX went ($st)"; _ps_down; return 1; }
  _ps_down
}

# A STEP THAT HANDS OVER WITHOUT A FIELD IT DECLARES FAILS, naming it; the
# run goes to the step's unmatched (park) and the owner gets one card, as
# a limit's, and its product agent is told.
# The hold's cleanup, run on every way out of the case (its return, and a signal): every process
# the holder stopped is continued and the holder is killed, so a test that fails, times out or
# is killed leaves no stopped tick and no loop behind.
_ps_hold_cleanup() {
  local p
  # every step ends in `|| true`: the suite runs a test under errexit, and a tick that has
  # already ended must not end the cleanup
  if [ -n "${_PS_STOPPED:-}" ] && [ -f "$_PS_STOPPED" ]; then
    for p in $(cat "$_PS_STOPPED"); do kill -CONT "$p" 2>/dev/null || true; done
  fi
  if [ -n "${_PS_HOLDER:-}" ]; then
    kill "$_PS_HOLDER" 2>/dev/null || true
    wait "$_PS_HOLDER" 2>/dev/null || true
  fi
  _PS_HOLDER=""
  return 0
}
_ps_missing_field_case() { # [hold: the starting tick is stopped until its step has ended]
  local rc=0
  _PS_HOLDER=""; _PS_STOPPED=""
  trap '_ps_hold_cleanup; rm -rf "$WS"' EXIT
  trap '_ps_hold_cleanup; rm -rf "$WS"; exit 130' INT
  trap '_ps_hold_cleanup; rm -rf "$WS"; exit 143' TERM
  _ps_missing_field_body "$@" || rc=$?
  _ps_hold_cleanup
  return $rc
}
_ps_missing_field_body() {
  local hold="${1:-}"
  rt_fixture_install || return 1
  WS="$(mktemp -d)"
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
  local out first cards
  if [ -n "$hold" ]; then
    # the window a loaded box opens by itself: the step has run and ended before the tick that
    # started it has written that it did. The tick is stopped (SIGSTOP) the moment its step's
    # folder is made - the step's own process is its child's, and runs on - and let go a second
    # later, by which time the step has ended; that same tick then collects it, as its pass
    # goes round again. The pids it stopped are kept in a file the cleanup reads. The wait for
    # the folder is bounded: a tick that never makes it ends the loop (and the assertions below
    # say the forcing did not happen).
    _PS_STOPPED="$WS/stopped.pids"; : >"$_PS_STOPPED"
    (
      end=$((SECONDS + 10))
      until [ -d "$R/steps/check.1" ] || [ "$SECONDS" -ge "$end" ]; do sleep 0.001; done
      for p in $(pgrep -f 'pipeline tick'); do
        # THE PID IS WRITTEN BEFORE THE STOP: a holder killed (the test's wall limit) between
        # the two would leave a stopped tick no cleanup knows of. CONT on a pid that was
        # never stopped does nothing.
        [ "$(readlink "/proc/$p/cwd" 2>/dev/null)" = "$WS" ] && { echo "$p" >>"$_PS_STOPPED"; kill -STOP "$p" 2>/dev/null; }
      done
      sleep 1
      for p in $(cat "$_PS_STOPPED"); do kill -CONT "$p" 2>/dev/null; done
    ) & _PS_HOLDER=$!
  fi
  first="$(_ps_tick 2>&1)" || { echo "$first"; return 1; }
  _until "[ -f '$R/steps/check.1/exit' ]" || return 1
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  if [ -n "$hold" ]; then
    wait "$_PS_HOLDER" 2>/dev/null; _PS_HOLDER=""
    # the forcing happened: the tick was stopped, and it was that tick - not the next one - that
    # took the step in. Without these the test could pass having forced nothing.
    [ -s "$_PS_STOPPED" ] || { echo "the hold stopped no tick: nothing was forced"; return 1; }
    assert_contains "$first" "check failed: its handover does not fit" || { echo "the starting tick did not take its step in"; return 1; }
    case "$out" in *"check failed"*) echo "the second tick took the step in: the window was not forced"; return 1 ;; esac
  fi
  # The step ends on its own clock, so either tick may be the one that takes it in: what the
  # engine said is the two ticks' words together (the second says nothing of what the first did).
  out="$first
$out"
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

test_pipeline_steps_a_missing_field_fails_the_step_and_parks_the_run_with_one_card() {
  _ps_missing_field_case
}
test_pipeline_steps_a_step_that_ends_before_its_starting_tick_has_written_its_start_is_taken_in_by_that_tick() {
  _ps_missing_field_case hold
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

# THE HANDOVER A STEP PROMPT GIVES, RUN AS IT IS WRITTEN: the command line the agent's task gives (cel inbox send <product>-orch,
# its message first, then --fp with the condition key and the step's own key) runs in the agent's shell, with the built runtime
# and this test's scratch inbox. The mail lands with that fp, and the engine takes it: the step returns its fields.
test_pipeline_steps_the_handover_command_a_step_prompt_gives_runs_as_written_and_lands() {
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
  local out key line landed fp="pipeline:widget:$_PS_ID:plan:1"
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "started plan (round 1): gave widget-orch its step key and mailed it its task" || return 1
  key="$(cat "$XDG_DATA_HOME/cel/step-keys/demo/widget/$_PS_ID/plan.1" 2>/dev/null)"
  [ "${#key}" = 32 ] || { echo "no step key kept for plan"; return 1; }
  line="$(_ps_mail 'select(.to == "widget-orch" and .from == "steward") | .message' demo | jq -r '.[0]' \
    | sed -n 's/^  \(cel inbox send widget-orch .*\)$/\1/p')"
  [ -n "$line" ] || { echo "the task gives no handover command"; return 1; }
  # the agent's shell runs the line as it is written: the built cel on its PATH, this workspace, its own mailbox
  out="$(cd "$WS" && env CEL_ROLE=orchestrator CEL_INBOX_ME=widget-orch PATH="$CEL_ROOT/bin:$PATH" /bin/bash -c "$line" 2>&1)" \
    || { echo "the handover command was refused: $out"; return 1; }
  landed="$(_ps_mail "select(.to == \"widget-orch\" and .fp == \"$fp:$key\")" demo)"
  assert_eq "$(jq length <<<"$landed")" 1 || { echo "the handover did not land with its fp: $landed"; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "plan returned its fields" || return 1
}

# A ONE-TIME AGENT'S LAUNCH NEVER HOLDS THE TICK: `cel agent start` runs
# detached, so a tick with a launch that sleeps is back at once, well inside
# its 20s, and a later tick picks up the launched agent. WHEN ITS STEP ENDS
# THE AGENT IS SHUT DOWN, leaving no session and no worktree - what it had
# not committed kept in the repo. The product's own agent, long-lived, whose
# step ended before it, is left as it is.
test_pipeline_steps_a_slow_launch_holds_no_tick_and_the_agent_goes_when_its_step_ends() {
  _ps_setup omp || return 1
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
  - id: build
    kind: agent
    lifespan: one-time
    takes: { task: text }
    returns: { head: sha }
YAML
)" "$WS" || { _ps_down; return 1; }
  local out agent=widget-a1b2-build-r1 keys="$XDG_DATA_HOME/cel/step-keys/alpha/widget/$_PS_ID" t0 took before orch pid tip
  local ldir="$R/steps/build.1/launch" edir="$R/steps/build.1/end" lanedir="$WS/.cel/solo/widget/lane-a1b2-build-r1"
  local repo="$WS/repos/widget"

  # the product's agent, in a session of its own, does its step. The
  # workspace names no session backend: build's agent gets a Rex session all
  # the same, the one its shutdown can close
  out="$(cd "$WS" && "$CEL_ROOT/bin/cel" agent start solo --product widget --session-backend rex 2>&1)" || { echo "$out"; _ps_down; return 1; }
  orch="$(jq -r .pid "$CEL_REX_STATE/widget-orch.json")"
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "started plan (round 1): gave widget-orch its step key and mailed it its task" || { _ps_down; return 1; }
  (cd "$WS" && "$CEL_ROOT/bin/cel" inbox send widget-orch '{"task": "Make it blue"}' --from widget-orch \
    --fp "pipeline:widget:$_PS_ID:plan:1:$(cat "$keys/plan.1")") >/dev/null 2>&1 || { _ps_down; return 1; }

  # build's launch sleeps (for a minute, unless let go): the tick that
  # starts it does not wait for it
  : >"$RT/hold-launch"
  t0="$(date +%s)"
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  took=$(( $(date +%s) - t0 ))
  assert_contains "$out" "plan returned its fields" || { _ps_down; return 1; }
  assert_contains "$out" "started build (round 1): its agent $agent is starting" || { _ps_down; return 1; }
  [ "$took" -lt 20 ] || { echo "a tick with a launch that sleeps took ${took}s: over its 20s"; _ps_down; return 1; }
  _ps_wait "$ldir/pid" || { _ps_down; return 1; }
  [ ! -e "$ldir/exit" ] && kill -0 "$(cat "$ldir/pid")" 2>/dev/null || { echo "the launch did not sleep"; _ps_down; return 1; }
  # while it sleeps, a tick has nothing to do, writes nothing and is as quick;
  # the agent has no key and no task yet
  before="$(cat "$R/events.jsonl")"
  t0="$(date +%s)"
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  took=$(( $(date +%s) - t0 ))
  assert_eq "$out" "" || { _ps_down; return 1; }
  assert_eq "$(cat "$R/events.jsonl")" "$before" || { _ps_down; return 1; }
  [ "$took" -lt 20 ] || { echo "a tick beside a launch that sleeps took ${took}s"; _ps_down; return 1; }
  [ ! -e "$ldir/exit" ] || { echo "the launch ended while it was held"; _ps_down; return 1; }
  assert_eq "$(_ps_mail "select(.to == \"$agent\")" alpha | jq length)" 0 || { _ps_down; return 1; }
  [ ! -e "$keys/build.1" ] || { echo "a step key was kept for an agent not yet up"; _ps_down; return 1; }

  # the launch ends well: the next tick gives the agent its key and its task
  rm -f "$RT/hold-launch"
  _ps_wait "$ldir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$ldir/exit")" 0 || { cat "$ldir/stdout" "$ldir/stderr"; _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build: its agent $agent is up, given its step key and mailed its task" || { echo "$out"; _ps_down; return 1; }
  assert_eq "$(_ps_mail "select(.to == \"$agent\") | .from" alpha)" '["steward"]' || { _ps_down; return 1; }
  assert_contains "$(_ps_mail "select(.to == \"$agent\") | .message" alpha)" "refs/cel-step/$agent/" || { _ps_down; return 1; }
  pid="$(jq -r .pid "$CEL_REX_STATE/$agent.json")"
  kill -0 "$pid" 2>/dev/null && [ -d "$lanedir" ] || { echo "the agent is not up in its folder"; _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_eq "$out" "" || { _ps_down; return 1; }
  # `cel agent list` says each one's class: the product's agent is its
  # product's, build's is one-time
  out="$(cd "$WS" && "$CEL_ROOT/bin/cel" agent list --json)" || { echo "$out"; _ps_down; return 1; }
  assert_eq "$(jq -c '[.result.agents[] | [.name, .class]] | sort' <<<"$out")" \
    "[[\"$agent\",\"one-time\"],[\"widget-orch\",\"product\"]]" || { _ps_down; return 1; }
  out="$(cd "$WS" && "$CEL_ROOT/bin/cel" agent list)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "$agent"$'\tone-time\trex\t' || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" $'widget-orch\tproduct\trex\t' || { echo "$out"; _ps_down; return 1; }
  # each one's runtime has reported its session, as its hook does
  _ps_session_noted "$lanedir" "$RT/sessions/$agent.jsonl" \
    && _ps_session_noted "$(jq -r .cwd "$CEL_REX_STATE/widget-orch.json")" "$RT/sessions/widget-orch.jsonl" || { _ps_down; return 1; }

  # what it leaves in its folder: a worktree on a branch of its own, one
  # commit on it, one file not committed
  git -C "$repo" worktree add -q -b feat "$lanedir/feat" && printf 'two\n' >"$lanedir/feat/f" \
    && git -C "$lanedir/feat" add f && git -C "$lanedir/feat" -c user.name=t -c user.email=t@example.com commit -qm two \
    && printf 'three\n' >"$lanedir/feat/g" || { _ps_down; return 1; }
  tip="$(git -C "$lanedir/feat" rev-parse HEAD)"
  # the step agent's and the product agent's overlays, as their launches left them
  printf 'modelRoles:\n' >"$CEL_REX_STATE/$agent.subagents.yml" \
    && printf 'modelRoles:\n' >"$CEL_REX_STATE/widget-orch.subagents.yml" || { _ps_down; return 1; }

  # it hands over: its step has ended, and it is shut down
  (cd "$WS" && "$CEL_ROOT/bin/cel" inbox send widget-orch "{\"head\": \"$tip\"}" --from "$agent" \
    --fp "pipeline:widget:$_PS_ID:build:1:$(cat "$keys/build.1")") >/dev/null 2>&1 || { _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build returned its fields" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build: its round 1 has ended, so its agent $agent is shut down" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "moved build > done" || { _ps_down; return 1; }
  _ps_wait "$edir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$edir/exit")" 0 || { cat "$edir/stdout" "$edir/stderr"; _ps_down; return 1; }
  # nothing of it is left: no process, session, record, folder or worktree
  assert_eq "$(_ps_left "$agent" "$lanedir" "$pid")" "" || { _ps_down; return 1; }
  assert_eq "$(git -C "$repo" worktree list --porcelain | grep -c '^worktree ')" 1 || { git -C "$repo" worktree list; _ps_down; return 1; }
  # its work is in the repo: its branch, and what it had not committed
  assert_eq "$(git -C "$repo" rev-parse feat)" "$tip" || { _ps_down; return 1; }
  local wip
  wip="refs/cel-step/$agent/feat-$(printf feat | sha256sum | cut -c1-8)-wip"
  assert_eq "$(git -C "$repo" rev-parse "$wip^")" "$tip" || { _ps_down; return 1; }
  assert_eq "$(git -C "$repo" show "$wip:g")" three || { _ps_down; return 1; }
  # the product's agent, whose step ended before: its runtime, its product's session (named widget)
  # and the session it resumes, as they were
  kill -0 "$orch" 2>/dev/null && [ -f "$CEL_REX_STATE/widget-orch.json" ] || { echo "the product's agent was shut down"; _ps_down; return 1; }
  [ -e "$CEL_REX_STATE/widget-orch.subagents.yml" ] || { echo "the product's agent's overlay went"; _ps_down; return 1; }
  assert_eq "$(jq -r '[.sessions[].label] | join(",")' "$FAKE_REX_DIR/state.json")" widget || { _ps_down; return 1; }
  assert_eq "$(jq -r '[.[] | .session] | join(",")' "$CEL_ORCH_SESSIONS")" "$RT/sessions/widget-orch.jsonl" || { _ps_down; return 1; }
  # and the shutdown itself takes no name but a step's own lane: asked for
  # the product's agent, its lead or a recurring job's agent, it refuses and
  # closes nothing
  local l rc
  for l in orch lead job-reviewer; do
    rc=0
    out="$(cd "$WS" && bash -c '. "$CEL_ROOT/lib/pipeline.sh" && pipeline_end_agent "$@"' cel-end "$WS" widget "$l" 2>&1)" || rc=$?
    assert_eq "$rc" 2 || { echo "$out"; _ps_down; return 1; }
    assert_contains "$out" "'$l' is not a one-time step's lane, so nothing is shut down" || { _ps_down; return 1; }
  done
  kill -0 "$orch" 2>/dev/null && [ -f "$CEL_REX_STATE/widget-orch.json" ] || { echo "the product's agent was shut down by name"; _ps_down; return 1; }
  # the run is finished: a later tick has nothing left to do for it
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_eq "$out" "" || { _ps_down; return 1; }
  [ -f "$R/agents-ended" ] || { echo "the finished run's agents are not marked ended"; _ps_down; return 1; }
  _ps_down
}

# A SHARED JOB'S OMP SUBAGENT OVERLAY GOES WITH THE JOB: its launch wrote
# <job agent>.subagents.yml in the Rex state dir, and ending the job removes it.
test_pipeline_steps_a_shared_jobs_subagent_overlay_goes_when_the_job_ends() {
  local T ov
  T="$(mktemp -d)" || return 1
  mkdir -p "$T/rex" "$T/ws"
  ov="$T/rex/job-reviewer-j3.subagents.yml"
  printf 'modelRoles:\n' >"$ov" || { rm -rf "$T"; return 1; }
  CEL_REX_STATE="$T/rex" CEL_REX_BIN=/bin/false /bin/bash -c '. "$CEL_ROOT/lib/pipeline.sh" && pipeline_end_job "$@"' cel-end "$T/ws" widget job-reviewer 3 >/dev/null 2>&1 \
    || { echo "the job did not end"; rm -rf "$T"; return 1; }
  [ ! -e "$ov" ] || { echo "the job's overlay is left"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# TWO WORKTREES OF ONE NAME IN AN AGENT'S FOLDER EACH KEEP THEIR WORK: what
# each held uncommitted, and a detached HEAD, is kept under a ref of its own
# (its name and its path's hash), neither written over the other's - and
# only then is the worktree removed.
test_pipeline_steps_two_worktrees_of_one_name_each_keep_their_uncommitted_work() {
  local T repo lane agent=widget-a1b2-build-r1 d h out base refs
  T="$(mktemp -d)" || return 1
  repo="$T/repo" lane="$T/lane-a1b2-build-r1"
  git init -q "$repo" && printf 'one\n' >"$repo/f" && git -C "$repo" add f \
    && git -C "$repo" -c user.name=t -c user.email=t@example.com commit -qm one || { rm -rf "$T"; return 1; }
  base="$(git -C "$repo" rev-parse HEAD)"
  mkdir -p "$lane/a" "$lane/b"
  for d in a b; do
    git -C "$repo" worktree add -q --detach "$lane/$d/wt" && printf 'from %s\n' "$d" >"$lane/$d/wt/note" || { rm -rf "$T"; return 1; }
  done
  for d in a b; do
    # shellcheck source=lib/pipeline.sh
    out="$(. "$CEL_ROOT/lib/pipeline.sh" && _pipeline_drop_worktree "$repo" "$lane/$d/wt" "$agent" "$lane" 2>&1)" \
      || { echo "$d/wt was kept: $out"; rm -rf "$T"; return 1; }
    [ ! -e "$lane/$d/wt" ] || { echo "$d/wt is still there"; rm -rf "$T"; return 1; }
  done
  refs="$(git -C "$repo" for-each-ref --format='%(refname)' "refs/cel-step/$agent/")"
  assert_eq "$(grep -c . <<<"$refs")" 4 || { echo "$refs"; rm -rf "$T"; return 1; }
  for d in a b; do
    h="$(printf '%s' "$d/wt" | sha256sum | cut -c1-8)"
    assert_eq "$(git -C "$repo" show "refs/cel-step/$agent/wt-$h-wip:note" 2>&1)" "from $d" || { echo "$refs"; rm -rf "$T"; return 1; }
    assert_eq "$(git -C "$repo" rev-parse "refs/cel-step/$agent/wt-$h-wip^" 2>&1)" "$base" || { rm -rf "$T"; return 1; }
    assert_eq "$(git -C "$repo" rev-parse "refs/cel-step/$agent/wt-$h-head" 2>&1)" "$base" || { rm -rf "$T"; return 1; }
    assert_contains "$(git -C "$repo" log -1 --format=%s "refs/cel-step/$agent/wt-$h-wip")" "in its worktree $d/wt " || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# A LAUNCH THAT FAILS FAILS ITS STEP WITH THE LAUNCH'S REASON at the tick
# after, and AN AGENT WHOSE PROCESS IS GONE fails it at the next tick,
# without waiting for its timeout: each time the run goes to the step's
# unmatched and waits there on one card, and what is left of the agent goes.
test_pipeline_steps_a_failed_launch_and_an_agent_that_is_gone_fail_the_step_with_one_card() {
  _ps_setup omp || return 1
  _ps_run "$(cat <<'YAML'
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: build
    kind: agent
    lifespan: one-time
    unmatched: ask
    takes: { request: text }
    returns: { head: sha }
YAML
)" "$WS" || { _ps_down; return 1; }
  local out a1=widget-a1b2-build-r1 a2=widget-a1b2-build-r2 pid cards i
  # the workspace's mailbox is there, as a registered workspace's is: no
  # agent of it has started yet to make it
  mkdir -p "$CEL_INBOX_DIR" && : >"$CEL_INBOX_DIR/alpha.jsonl" || { _ps_down; return 1; }

  # its launch fails: nothing the tick waited for, and the step fails with
  # what cel agent start said
  : >"$RT/fail-launch"
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "started build (round 1): its agent $a1 is starting" || { _ps_down; return 1; }
  _ps_wait "$R/steps/build.1/launch/exit" || { _ps_down; return 1; }
  [ "$(cat "$R/steps/build.1/launch/exit")" != 0 ] || { echo "the launch did not fail"; _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build failed: its agent $a1 could not be started: cel agent start exited " || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "moved build > ask: build failed, and goes to its unmatched" || { _ps_down; return 1; }
  cards="$(_ps_mail 'select(.kind == "decision")' alpha)" || { echo "$out"; _ps_down; return 1; }
  assert_eq "$(jq length <<<"$cards")" 1 || { _ps_down; return 1; }
  assert_contains "$(jq -r '.[0].happened' <<<"$cards")" "its step build failed: its agent $a1 could not be started: cel agent start exited " || { _ps_down; return 1; }
  _ps_wait "$R/steps/build.1/end/exit" || { _ps_down; return 1; }
  # its launch made nothing to keep, and nothing of it is left
  assert_eq "$(cat "$R/steps/build.1/end/exit")" 0 || { cat "$R/steps/build.1/end/stderr"; _ps_down; return 1; }
  assert_eq "$(_ps_left "$a1" "$WS/.cel/solo/widget/lane-a1b2-build-r1")" "" || { _ps_down; return 1; }
  rm -f "$RT/fail-launch"

  # a person answers retry: a new agent, which comes up
  out="$(cd "$WS" && CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" decide answer "$(jq -r '.[0].id' <<<"$cards")" --option 2 --by owner 2>&1)" \
    || { echo "$out"; _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "started build (round 2): its agent $a2 is starting" || { echo "$out"; _ps_down; return 1; }
  _ps_wait "$R/steps/build.2/launch/exit" || { _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build: its agent $a2 is up, given its step key and mailed its task" \
    || { echo "$out"; cat "$R/steps/build.2/launch/stdout"; _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_eq "$out" "" || { _ps_down; return 1; }

  # its process goes, with nothing handed over: the next tick fails the
  # step - an hour before its timeout would
  pid="$(jq -r .pid "$CEL_REX_STATE/$a2.json")"
  _ps_session_noted "$WS/.cel/solo/widget/lane-a1b2-build-r2" "$RT/sessions/$a2.jsonl" || { _ps_down; return 1; }
  kill "$pid" 2>/dev/null || true
  for i in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build failed: its agent $a2 is gone, and it has not handed over: no process of it runs on this host any more" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build: its round 2 has ended, so its agent $a2 is shut down" || { _ps_down; return 1; }
  assert_contains "$out" "moved build > ask: build failed, and goes to its unmatched" || { _ps_down; return 1; }
  # one card for this wait, as for the last; a later tick files no more
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  cards="$(_ps_mail 'select(.kind == "decision")' alpha)"
  assert_eq "$(jq length <<<"$cards")" 2 || { _ps_down; return 1; }
  assert_contains "$(jq -r '.[1].happened' <<<"$cards")" "its agent $a2 is gone, and it has not handed over" || { _ps_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "card")' | jq length)" 2 || { _ps_down; return 1; }
  # what was left of it is gone too
  _ps_wait "$R/steps/build.2/end/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$R/steps/build.2/end/exit")" 0 || { cat "$R/steps/build.2/end/stderr"; _ps_down; return 1; }
  assert_eq "$(_ps_left "$a2" "$WS/.cel/solo/widget/lane-a1b2-build-r2" "$pid")" "" || { _ps_down; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 0 || { _ps_down; return 1; }
  _ps_down
}

# A STEP THAT TIMES OUT WHILE ITS AGENT'S LAUNCH STILL RUNS IS NOT SHUT DOWN
# UNDER THAT LAUNCH: `cel agent start` would make the agent after a shutdown
# that found nothing, and leave it for ever. The tick waits for the launch
# to end, and then shuts down the agent it made.
test_pipeline_steps_an_agent_whose_step_timed_out_under_its_launch_is_shut_down_once_it_is_up() {
  _ps_setup omp || return 1
  _ps_run "$(cat <<'YAML'
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: build
    kind: agent
    lifespan: one-time
    timeout: 1m
    unmatched: ask
    takes: { request: text }
    returns: { head: sha }
YAML
)" "$WS" || { _ps_down; return 1; }
  local out agent=widget-a1b2-build-r1 pid
  local ldir="$R/steps/build.1/launch" edir="$R/steps/build.1/end" lanedir="$WS/.cel/solo/widget/lane-a1b2-build-r1"
  mkdir -p "$CEL_INBOX_DIR" && : >"$CEL_INBOX_DIR/alpha.jsonl" || { _ps_down; return 1; }

  # its launch sleeps, and its timeout passes under it (its record's times
  # moved back two minutes): the step fails, and nothing is shut down
  : >"$RT/hold-launch"
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "started build (round 1): its agent $agent is starting" || { echo "$out"; _ps_down; return 1; }
  _ps_wait "$ldir/pid" || { _ps_down; return 1; }
  jq -c --arg at "$(date -Is -d '2 minutes ago')" '.at = $at' "$R/events.jsonl" >"$R/events.moved" \
    && mv "$R/events.moved" "$R/events.jsonl" || { _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build failed: build did not hand over within its timeout of 1m (steps.build.timeout)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "moved build > ask: build failed, and goes to its unmatched" || { echo "$out"; _ps_down; return 1; }
  [ ! -e "$ldir/exit" ] || { echo "the launch ended while it was held"; _ps_down; return 1; }
  [[ "$out" != *"its round 1 has ended"* ]] && [ ! -e "$edir" ] || { echo "it was shut down under its launch: $out"; _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  [ ! -e "$ldir/exit" ] || { echo "the launch ended while it was held"; _ps_down; return 1; }
  [[ "$out" != *"its round 1 has ended"* ]] && [ ! -e "$edir" ] || { echo "it was shut down under its launch: $out"; _ps_down; return 1; }

  # the launch ends, the agent made: it is up, with its session and folder
  rm -f "$RT/hold-launch"
  _ps_wait "$ldir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$ldir/exit")" 0 || { cat "$ldir/stdout" "$ldir/stderr"; _ps_down; return 1; }
  pid="$(jq -r .pid "$CEL_REX_STATE/$agent.json")"
  kill -0 "$pid" 2>/dev/null && [ -d "$lanedir" ] || { echo "the launch made no agent"; _ps_down; return 1; }
  # the next tick shuts it down: nothing of it is left
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build: its round 1 has ended, so its agent $agent is shut down" || { echo "$out"; _ps_down; return 1; }
  _ps_wait "$edir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$edir/exit")" 0 || { cat "$edir/stdout" "$edir/stderr"; _ps_down; return 1; }
  assert_eq "$(_ps_left "$agent" "$lanedir" "$pid")" "" || { _ps_down; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 0 || { _ps_down; return 1; }
  # it was never given a key or a task
  assert_eq "$(_ps_mail "select(.to == \"$agent\")" alpha | jq length)" 0 || { _ps_down; return 1; }
  _ps_down
}

# A RECURRING JOB, FROM OUTSIDE (docs/pipelines.md "Recurring jobs"): the
# real tick, a stand-in forge (a gh that lists the open PRs and reads
# nothing else) and the stand-in Rex and runtime. Each new PR head is one
# job, however many ticks see it, in a FRESH session of the job's agent
# (lane job-reviewer): never the last job's conversation, though that one is
# on record to resume; its memory file is kept. The owner closes it from its
# own terminal: a later head is skipped, nothing starts it, and that is said
# once.
test_pipeline_steps_a_recurring_job_is_a_fresh_session_each_head_and_one_the_owner_stopped_stays_down() {
  _ps_setup omp || return 1
  mkdir -p "$WS/.cel/pipelines" "$CEL_INBOX_DIR" && : >"$CEL_INBOX_DIR/alpha.jsonl" || { _ps_down; return 1; }
  cat >"$WS/.cel/pipelines/widget.yaml" <<'YAML'
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: land
    kind: script
    run: 'true'
recurring:
  - id: reviewer
    about: Reviews each PR at its exact head.
    trigger: pr_head
YAML
  cat >"$RT/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_REX_DIR%/*}/gh.log"
[ "$1 $2" = "pr list" ] || { echo "the stand-in forge only lists PRs: $*" >&2; exit 9; }
cat "${FAKE_REX_DIR%/*}/prs.json"
SH
  chmod +x "$RT/gh"
  export CEL_FORGE_GH="$RT/gh"
  _ps_prs() { # <n>:<head>...
    local a; local -a o=()
    for a in "$@"; do o+=("$(jq -cn --argjson n "${a%%:*}" --arg h "${a#*:}" \
      '{number: $n, title: "Change \($n)", state: "OPEN", headRefOid: $h, headRefName: "c\($n)", baseRefName: "main",
        author: {login: "octo"}, isDraft: false, mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", url: "u", labels: []}')"); done
    jq -cs . <<<"$(printf '%s\n' "${o[@]}")" >"$RT/prs.json"
  }
  local out agent=widget-job-reviewer jd="$WS/.cel/recurring/widget/reviewer" lanedir="$WS/.cel/solo/widget/lane-job-reviewer"
  local pid1 pid2 h1 h2=cccccccccccccccccccccccccccccccccccccccc
  h1=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  local down='{ unset CEL_FORGE_GH; _ps_down; }'

  # first seen: PR 1, already open, fires nothing
  _ps_prs 1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "widget job reviewer: first seen: 1 trigger already there fires nothing" || { eval "$down"; return 1; }
  # PR 2 opens: one job, its agent started; and ticks while it starts start nothing more
  _ps_prs 1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "2:$h1"
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "widget job reviewer: started widget#2@$h1" || { echo "$out"; eval "$down"; return 1; }
  _ps_wait "$jd/1/launch/exit" || { eval "$down"; return 1; }
  assert_eq "$(cat "$jd/1/launch/exit")" 0 || { cat "$jd/1/launch/stdout" "$jd/1/launch/stderr"; eval "$down"; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "widget#2@$h1: its agent $agent is up in a fresh session, and mailed its job" || { echo "$out"; eval "$down"; return 1; }
  pid1="$(jq -r .pid "$CEL_REX_STATE/$agent.json")"
  ! grep -qx -- --resume "$TMUX_FAKE_DIR/args" || { echo "its first session resumed one"; eval "$down"; return 1; }
  assert_eq "$(_ps_mail "select(.to == \"$agent\") | [.from, .fp]" alpha)" '[["steward","recurring:widget:reviewer:1"]]' || { eval "$down"; return 1; }
  # it is long-lived, in its own folder, with its memory file
  assert_eq "$(cd "$WS" && "$CEL_ROOT/bin/cel" agent list --json | jq -r --arg a "$agent" '.result.agents[] | select(.name == $a) | .class')" long-lived \
    || { eval "$down"; return 1; }
  printf '# Memory\n- the clock test is flaky\n' >"$lanedir/MEMORY.md"

  # it reports its session, reads its job, and is idle: its job is done
  jq --arg s "$RT/sessions/job-1.jsonl" '.agent_status = "idle" | .agent_session = {value: $s}' "$CEL_REX_STATE/$agent.json" >"$RT/r.json" \
    && cat "$RT/r.json" >"$CEL_REX_STATE/$agent.json" && _ps_session_noted "$lanedir" "$RT/sessions/job-1.jsonl" || { eval "$down"; return 1; }
  (cd "$WS" && CEL_INBOX_ME="$agent" "$CEL_ROOT/bin/cel" inbox read --for "$agent" --workspace alpha) >/dev/null || { eval "$down"; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "widget#2@$h1 is done: its agent read its job and is idle" || { echo "$out"; eval "$down"; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_eq "$out" "" || { eval "$down"; return 1; }

  # PR 2's next head: a second job, in a fresh session - not the first
  # job's, which is on record to resume
  _ps_prs 1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "2:$h2"
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "widget job reviewer: started widget#2@$h2" || { echo "$out"; eval "$down"; return 1; }
  _ps_wait "$jd/2/launch/exit" || { eval "$down"; return 1; }
  assert_eq "$(cat "$jd/2/launch/exit")" 0 || { cat "$jd/2/launch/stdout" "$jd/2/launch/stderr"; eval "$down"; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "widget#2@$h2: its agent $agent is up in a fresh session, and mailed its job" || { echo "$out"; eval "$down"; return 1; }
  pid2="$(jq -r .pid "$CEL_REX_STATE/$agent.json")"
  [ "$pid2" != "$pid1" ] && ! kill -0 "$pid1" 2>/dev/null || { echo "the first job's session ($pid1) was not replaced: $pid2"; eval "$down"; return 1; }
  ! grep -qx -- --resume "$TMUX_FAKE_DIR/args" || { echo "its second session resumed the first: $(cat "$TMUX_FAKE_DIR/args")"; eval "$down"; return 1; }
  assert_eq "$(cat "$lanedir/MEMORY.md")" "$(printf '# Memory\n- the clock test is flaky')" || { eval "$down"; return 1; }
  assert_eq "$(_ps_mail "select(.to == \"$agent\") | .fp" alpha)" '["recurring:widget:reviewer:1","recurring:widget:reviewer:2"]' || { eval "$down"; return 1; }

  # the owner closes it from its own terminal, mid-job
  kill "$pid2" 2>/dev/null
  _until '! kill -0 "$pid2" 2>/dev/null' || { eval "$down"; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "widget#2@$h2 ended before it was done: its agent was stopped by the owner" || { echo "$out"; eval "$down"; return 1; }
  # PR 3 and then PR 4 open: each skipped, nothing starts it, said once
  _ps_prs 1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "2:$h2" 3:dddddddddddddddddddddddddddddddddddddddd
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "skipped widget#3@dddddddddddddddddddddddddddddddddddddddd" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "told widget-orch, once" || { echo "$out"; eval "$down"; return 1; }
  _ps_prs 1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "2:$h2" 3:dddddddddddddddddddddddddddddddddddddddd 4:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
  out="$(_ps_tick 2>&1)$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "skipped widget#4@eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee" || { echo "$out"; eval "$down"; return 1; }
  assert_eq "$(_ps_mail 'select(.to == "widget-orch" and .from == "steward") | .message' alpha | jq length)" 1 || { eval "$down"; return 1; }
  assert_contains "$(_ps_mail 'select(.to == "widget-orch") | .message' alpha)" "was stopped by the owner" || { eval "$down"; return 1; }
  [ ! -e "$jd/3" ] || { echo "a stopped agent was started again"; eval "$down"; return 1; }
  assert_eq "$(cd "$WS" && "$CEL_ROOT/bin/cel" agent list --json | jq --arg a "$agent" '[.result.agents[] | select(.name == $a)] | length')" 0 || { eval "$down"; return 1; }
  assert_eq "$(jq -sc '[.[] | select(.event == "skipped") | .key]' "$jd/events.jsonl")" \
    '["widget#3@dddddddddddddddddddddddddddddddddddddddd","widget#4@eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"]' || { eval "$down"; return 1; }
  # and the forge was only read
  ! grep -v '^pr list ' "$RT/gh.log" || { echo "the forge was asked more than a list"; eval "$down"; return 1; }
  eval "$down"
}

# A SHARED AGENT'S JOB, FROM OUTSIDE (docs/shared-agents.md "How a job
# runs"): the real `cel pipeline tick` queues a run's shared review step in
# widget's record of shared:reviewer, and `cel pipeline run show` says where
# it stands; the real `cel shared tick` - the box's dispatcher, over the
# registered workspaces - writes nothing while the box's budget refuses it
# (said once), then makes widget's memory file from the one template, keeps
# it as the job's baseline and starts the real `cel agent start reviewer
# --shared` detached; that launch's own refusal (the stand-in forge answers
# nothing) fails the step on the next run engine pass, and its job's folder
# is swept while the memory file stays.
test_pipeline_steps_a_shared_agents_job_is_queued_dispatched_and_ended_through_the_real_commands() {
  _ps_setup omp || return 1
  local H=7777777777777777777777777777777777777777 rec box out before at
  rec="$WS/.cel/shared/reviewer/widget"
  box="$XDG_DATA_HOME/cel/shared"
  R="$WS/.cel/runs/widget/$_PS_ID"
  mkdir -p "$R" "$box" "$CEL_INBOX_DIR" && : >"$CEL_INBOX_DIR/alpha.jsonl" || { _ps_down; return 1; }
  printf 'review:\n  model: claude-opus-5-5\n' >>"$WS/workspace.yaml"
  cat >"$box/agents.yaml" <<'YAML'
version: 1
agents:
  - name: reviewer
    kind: reviewer
    about: Reviews a run's PR at its exact head, for any product.
YAML
  export CEL_REGISTRY="$RT/registry.yaml"
  printf 'workspaces:\n  alpha: {path: %s}\n' "$WS" >"$CEL_REGISTRY"
  printf '#!/usr/bin/env bash\necho "the stand-in forge answers nothing: $*" >&2\nexit 9\n' >"$RT/gh" && chmod +x "$RT/gh"
  export CEL_FORGE_GH="$RT/gh"
  local down='{ unset CEL_REGISTRY CEL_FORGE_GH; _ps_down; }'
  jq -cn --arg at "$(date -Is)" --arg h "$H" '{seq: 1, at: $at, by: "owner", event: "run_created", start: "owner",
      input: {pr: "widget#7", head: $h},
      pipeline: {pipeline: "widget", version: 1, start: ["owner"], input: {pr: "pr", head: "sha"},
        limits: {budget_usd: 5, active_time: "2h"},
        steps: [{id: "review", kind: "agent", lifespan: "long-lived", owner: "shared:reviewer",
          takes: {pr: "pr", head: "sha"}, returns: {verdict: "approved|changes"}}]}}' >"$R/events.jsonl" \
    || { eval "$down"; return 1; }

  # queued by the run engine, in the run and in widget's record
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "queued review (round 1) for shared:reviewer: its job judges widget#7@$H as widget-pr-7-review" \
    || { eval "$down"; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_queued") | [.by, .step, .agent, .inbox]')" \
    '[["steward","review","shared:reviewer","widget-pr-7-review"]]' || { eval "$down"; return 1; }
  assert_eq "$(jq -sc '[.[] | [.event, .pr, .head, .inbox]]' "$rec/events.jsonl")" \
    "[[\"queued\",\"widget#7\",\"$H\",\"widget-pr-7-review\"]]" || { eval "$down"; return 1; }
  at="$(jq -r 'select(.event == "step_queued") | .at[11:16]' "$R/events.jsonl")"
  out="$(cd "$WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$_PS_ID")" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "review: queued for shared:reviewer since $at, 1st of 1 waiting" || { echo "$out"; eval "$down"; return 1; }
  # its step's time has not started: no active time while it waits
  assert_eq "$(cd "$WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$_PS_ID" --json | jq -c '[.steps[0].state, .steps[0].active_secs]')" \
    '["queued",0]' || { eval "$down"; return 1; }

  # the box's budget refuses: nothing written, said once, shown on the run
  before="$(cat "$rec/events.jsonl")"
  out="$(CEL_BUDGET_MAX_LIVE_AGENTS=0 "$CEL_ROOT/bin/cel" shared tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "shared:reviewer: launches no job now: box agent budget: 0 helper agents live, the limit is 0" \
    || { eval "$down"; return 1; }
  out="$(CEL_BUDGET_MAX_LIVE_AGENTS=0 "$CEL_ROOT/bin/cel" shared tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_eq "$out" "" || { eval "$down"; return 1; }
  assert_eq "$(cat "$rec/events.jsonl")" "$before" || { eval "$down"; return 1; }
  [ ! -e "$rec/MEMORY.md" ] && [ ! -e "$rec/1" ] || { echo "a refused launch left something"; eval "$down"; return 1; }
  assert_contains "$(cd "$WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$_PS_ID")" \
    "review: shared:reviewer launches no job now: box agent budget: 0 helper agents live" || { eval "$down"; return 1; }

  # admitted: job 1, its memory file made from the one template and kept as
  # its baseline, and its launch started detached
  out="$("$CEL_ROOT/bin/cel" shared tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "shared:reviewer: alpha's widget: launched job reviewer-j1 for review (round 1) of run $_PS_ID (widget#7@$H" \
    || { eval "$down"; return 1; }
  assert_eq "$(jq -sc '[.[] | select(.event == "launching") | [.key, .seq]]' "$rec/events.jsonl")" "[[\"widget#7@$H\",1]]" \
    || { eval "$down"; return 1; }
  assert_eq "$(jq -sc '[.[] | .event]' "$box/reviewer/events.jsonl")" '["held","launched","admitted"]' || { eval "$down"; return 1; }
  assert_eq "$(grep '^## ' "$rec/MEMORY.md")" "$(printf '## Conventions\n## Recurring findings\n## Known flakes')" || { eval "$down"; return 1; }
  assert_contains "$(cat "$rec/MEMORY.md")" "When a job ends, cel takes" || { eval "$down"; return 1; }
  cmp -s "$rec/MEMORY.md" "$rec/1/memory.before" || { echo "its baseline is not its memory file as it started"; eval "$down"; return 1; }
  _ps_wait "$rec/1/launch/exit" || { eval "$down"; return 1; }
  # the launch itself took the job its record was launching, and refused at the forge
  assert_contains "$(cat "$rec/1/launch/stdout" "$rec/1/launch/stderr" 2>/dev/null)" "cannot read widget#7 from its forge - nothing started" \
    || { cat "$rec/1/launch/"*; eval "$down"; return 1; }
  # nothing more launches while it is widget's one job
  out="$("$CEL_ROOT/bin/cel" shared tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_eq "$out" "" || { eval "$down"; return 1; }

  # the run engine fails the step with the launch's own words, and sweeps
  # the job: its folder goes, widget's memory file stays
  printf -- '- widget-convention: tests run per crate\n' >>"$rec/MEMORY.md"
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "started review (round 1), and it failed: its job's session reviewer-j1 could not be started: cel agent start reviewer exited" \
    || { eval "$down"; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_failed") | .step')" '["review"]' || { eval "$down"; return 1; }
  assert_eq "$(jq -sc '[.[] | .event]' "$rec/events.jsonl")" '["queued","launching","failed"]' || { eval "$down"; return 1; }
  _ps_wait "$R/steps/review.1/end/exit" || { _ps_tick; eval "$down"; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  [ ! -e "$rec/1" ] || { echo "its job's folder is left: $(find "$rec/1")"; eval "$down"; return 1; }
  assert_contains "$(cat "$rec/MEMORY.md")" "widget-convention: tests run per crate" || { eval "$down"; return 1; }
  # and nothing launches it again
  out="$("$CEL_ROOT/bin/cel" shared tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_eq "$out" "" || { eval "$down"; return 1; }
  [ ! -e "$rec/2" ] || { echo "it was launched again"; eval "$down"; return 1; }
  eval "$down"
}

# THE OWNER STOPS AND STARTS A SHARED AGENT, AND LISTS IT, FROM OUTSIDE
# (docs/shared-agents.md "Stop and start", "Listing"): with widget's and
# gadget's review steps queued for shared:reviewer by the real `cel pipeline
# tick`, an agent's `cel shared stop` or `start` is refused and writes
# nothing; the owner's stop is in the agent's box record, `cel shared tick`
# launches nothing (said once), both runs' `cel pipeline run show` say what
# they wait for, each product's agent is mailed once over two ticks, and
# `cel shared list` says it is stopped, with both products' queues - naming
# a workspace whose record cannot be read, and giving the rest. Once the
# owner starts it again, the next tick launches a job.
test_pipeline_steps_the_owner_stops_starts_and_lists_a_shared_agent_through_the_real_commands() {
  _ps_setup omp || return 1
  local H=7777777777777777777777777777777777777777 G=8888888888888888888888888888888888888888 box out rc p id pr h
  local GID=261208-100001-c3d4
  box="$XDG_DATA_HOME/cel/shared"
  mkdir -p "$box" "$CEL_INBOX_DIR" "$RT/beta/.cel/shared/reviewer/doohickey" && : >"$CEL_INBOX_DIR/alpha.jsonl" || { _ps_down; return 1; }
  printf 'review:\n  model: claude-opus-5-5\n' >>"$WS/workspace.yaml"
  printf 'version: 1\nagents:\n  - name: reviewer\n    kind: reviewer\n' >"$box/agents.yaml"
  export CEL_REGISTRY="$RT/registry.yaml"
  printf 'workspaces:\n  alpha: {path: %s}\n' "$WS" >"$CEL_REGISTRY"
  printf '#!/usr/bin/env bash\necho "the stand-in forge answers nothing: $*" >&2\nexit 9\n' >"$RT/gh" && chmod +x "$RT/gh"
  export CEL_FORGE_GH="$RT/gh"
  local down='{ unset CEL_REGISTRY CEL_FORGE_GH; _ps_down; }'
  for p in "widget $_PS_ID widget#7 $H" "gadget $GID gadget#3 $G"; do
    read -r p id pr h <<<"$p"
    mkdir -p "$WS/.cel/runs/$p/$id" || { eval "$down"; return 1; }
    jq -cn --arg at "$(date -Is)" --arg p "$p" --arg pr "$pr" --arg h "$h" '{seq: 1, at: $at, by: "owner", event: "run_created", start: "owner",
        input: {pr: $pr, head: $h},
        pipeline: {pipeline: $p, version: 1, start: ["owner"], input: {pr: "pr", head: "sha"},
          limits: {budget_usd: 5, active_time: "2h"},
          steps: [{id: "review", kind: "agent", lifespan: "long-lived", owner: "shared:reviewer",
            takes: {pr: "pr", head: "sha"}, returns: {verdict: "approved|changes"}}]}}' >"$WS/.cel/runs/$p/$id/events.jsonl" \
      || { eval "$down"; return 1; }
  done
  out="$(_ps_tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "queued review (round 1) for shared:reviewer: its job judges gadget#3@$G" || { eval "$down"; return 1; }

  # an agent's stop and start are refused, and write nothing
  rc=0; out="$(CEL_ROLE=solo CEL_INBOX_ME=widget-orch "$CEL_ROOT/bin/cel" shared stop reviewer --note mine 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "stopping shared:reviewer is the owner's, and this is an agent (widget-orch) - nothing done" || { eval "$down"; return 1; }
  [ ! -e "$box/reviewer/events.jsonl" ] || { echo "an agent's stop wrote: $(cat "$box/reviewer/events.jsonl")"; eval "$down"; return 1; }

  # the owner's stop
  out="$("$CEL_ROOT/bin/cel" shared stop reviewer --note 'box work' 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "stopped shared:reviewer: it takes no job from any product until you start it again (cel shared start reviewer)" || { eval "$down"; return 1; }
  assert_eq "$(jq -sc '[.[] | [.event, .by, .note]]' "$box/reviewer/events.jsonl")" '[["stopped","owner","box work"]]' || { eval "$down"; return 1; }
  rc=0; out="$(CEL_ROLE=solo CEL_INBOX_ME=widget-orch "$CEL_ROOT/bin/cel" shared start reviewer 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; eval "$down"; return 1; }
  assert_eq "$(jq -sc '[.[] | .event]' "$box/reviewer/events.jsonl")" '["stopped"]' || { eval "$down"; return 1; }

  # the dispatcher launches nothing, said once
  out="$("$CEL_ROOT/bin/cel" shared tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" 'shared:reviewer: launches no job now: the owner stopped it at' || { eval "$down"; return 1; }
  out="$("$CEL_ROOT/bin/cel" shared tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_eq "$out" "" || { eval "$down"; return 1; }
  [ ! -e "$WS/.cel/shared/reviewer/widget/1" ] && [ ! -e "$WS/.cel/shared/reviewer/gadget/1" ] || { echo "a job launched while stopped"; eval "$down"; return 1; }

  # both runs say what they wait for; each product's agent is told once
  for p in "widget $_PS_ID" "gadget $GID"; do
    read -r p id <<<"$p"
    out="$(cd "$WS" && "$CEL_ROOT/bin/cel" pipeline run show "$p" "$id")" || { echo "$out"; eval "$down"; return 1; }
    assert_contains "$out" 'review: waiting for shared:reviewer, which the owner stopped at' || { echo "$out"; eval "$down"; return 1; }
    assert_contains "$out" '("box work"): it takes no job from any product until he starts it again (cel shared start reviewer)' || { echo "$out"; eval "$down"; return 1; }
  done
  _ps_tick >/dev/null 2>&1 && _ps_tick >/dev/null 2>&1 || { eval "$down"; return 1; }
  for p in widget gadget; do
    assert_eq "$(_ps_mail "select(.to == \"$p-orch\" and .from == \"steward\") | .message" alpha | jq length)" 1 || { eval "$down"; return 1; }
    assert_contains "$(_ps_mail "select(.to == \"$p-orch\") | .message" alpha)" "shared:reviewer, a shared agent of this box, was stopped by the owner" || { eval "$down"; return 1; }
  done

  # the list: stopped, both products' queues, and a workspace it cannot read
  printf 'workspaces:\n  alpha: {path: %s}\n  beta: {path: %s}\n' "$WS" "$RT/beta" >"$CEL_REGISTRY"
  printf 'not an event\n{}\n' >"$RT/beta/.cel/shared/reviewer/doohickey/events.jsonl"
  out="$("$CEL_ROOT/bin/cel" shared list --json 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_eq "$(jq -c '.agents[0] | [.name, (.state | startswith("stopped by the owner at")), .stopped.note, .jobs, [.queue[] | [.ws, .product, .waiting]], .recent]' <<<"$out")" \
    '["reviewer",true,"box work",[],[["alpha","gadget",1],["alpha","widget",1]],[]]' || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$(jq -r '.agents[0].unread[]' <<<"$out")" "beta's record of doohickey could not be read" || { echo "$out"; eval "$down"; return 1; }
  out="$("$CEL_ROOT/bin/cel" shared list 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" 'shared:reviewer (reviewer, 1 at a time) - stopped by the owner at' || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "  waiting: alpha's gadget 1, the oldest since" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "  not read: beta's record of doohickey could not be read" || { echo "$out"; eval "$down"; return 1; }
  printf 'workspaces:\n  alpha: {path: %s}\n' "$WS" >"$CEL_REGISTRY"

  # started again: the next tick launches a job
  out="$("$CEL_ROOT/bin/cel" shared start reviewer 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "started shared:reviewer again" || { eval "$down"; return 1; }
  assert_eq "$(jq -sc '[.[] | [.event, .by]]' "$box/reviewer/events.jsonl")" '[["stopped","owner"],["held",null],["started","owner"]]' || { eval "$down"; return 1; }
  out="$("$CEL_ROOT/bin/cel" shared tick 2>&1)" || { echo "$out"; eval "$down"; return 1; }
  assert_contains "$out" "launched job reviewer-j1 for review (round 1)" || { eval "$down"; return 1; }
  _ps_wait "$(ls -d "$WS"/.cel/shared/reviewer/*/1 | head -1)/launch/exit" || { eval "$down"; return 1; }
  eval "$down"
}

# A WORKSPACE WITH A PIPELINE FILE BUT NO RUNS AND NO RECURRING JOBS - which
# the steward now ticks, as it has a .cel/pipelines folder - gets nothing from
# a tick: it says nothing, asks no forge, starts nothing and writes nothing.
test_pipeline_steps_a_tick_with_no_runs_and_no_recurring_jobs_does_nothing() {
  rt_fixture_install || return 1
  WS="$(mktemp -d)"
  trap 'rm -rf "$WS"' EXIT
  export CEL_INBOX_DIR="$WS/inbox"
  mkdir -p "$CEL_INBOX_DIR" "$WS/.cel/pipelines" "$WS/bin" && : >"$CEL_INBOX_DIR/demo.jsonl"
  printf 'name: demo\nrepos:\n  - name: widget\n' >"$WS/workspace.yaml"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/gh.log"\nexit 9\n' "$WS" >"$WS/bin/gh" && chmod +x "$WS/bin/gh"
  cat >"$WS/.cel/pipelines/widget.yaml" <<'YAML'
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: land
    kind: script
    run: 'true'
YAML
  local before out
  before="$(cd "$WS" && find . | sort)"
  out="$(cd "$WS" && CEL_FORGE_GH="$WS/bin/gh" "$CEL_ROOT/bin/cel" pipeline tick 2>&1)" || { echo "$out"; return 1; }
  assert_eq "$out" "" || return 1
  assert_eq "$(cd "$WS" && find . | sort)" "$before" || return 1
  assert_eq "$(cat "$CEL_INBOX_DIR/demo.jsonl")" "" || return 1
  out="$(cd "$WS" && "$CEL_ROOT/bin/cel" pipeline tick --json)" || { echo "$out"; return 1; }
  assert_eq "$(jq -c '[.runs, .jobs]' <<<"$out")" '[[],[]]' || return 1
  assert_eq "$(cd "$WS" && find . | sort)" "$before"
}

# A STEP THAT PASSES ITS TIMEOUT FAILS, the reason naming the step and the
# timeout; its command is stopped; the run goes to the step's unmatched and
# waits there on the usual one card.
test_pipeline_steps_a_command_past_its_timeout_is_stopped_and_the_run_parks_with_one_card() {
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
    run: 'sleep 300'
    timeout: 1m
  - id: land
    kind: script
    run: 'true'
YAML
)" "$WS" || return 1
  local out pid old cards before i
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "started check (round 1): its command runs" || return 1
  _ps_wait "$R/steps/check.1/pid" || return 1
  pid="$(cat "$R/steps/check.1/pid")"
  # inside its timeout it runs on
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_eq "$out" "" || return 1
  kill -0 "$pid" 2>/dev/null || { echo "its command is not running"; return 1; }

  # two minutes on (its record's times moved back): past its timeout
  old="$(date -Is -d '2 minutes ago')"
  jq -c --arg at "$old" '.at = $at' "$R/events.jsonl" >"$R/events.moved" && mv "$R/events.moved" "$R/events.jsonl" || return 1
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$out" "check failed: check did not end within its timeout of 1m (steps.check.timeout): it started at $old, 2m ago; its command was stopped" || return 1
  assert_contains "$out" "moved check > park: check failed, and goes to its unmatched" || return 1
  # its command, and what it started, is stopped
  for i in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  ! kill -0 "$pid" 2>/dev/null || { echo "its command still runs"; kill -KILL -- "-$pid"; return 1; }
  [ -z "$(pgrep -g "$pid" 2>/dev/null)" ] || { echo "something its command started still runs"; kill -KILL -- "-$pid"; return 1; }
  # one whole card, filed after the move, the step and its timeout in it
  cards="$(_ps_mail 'select(.kind == "decision")' demo)"
  assert_eq "$(jq length <<<"$cards")" 1 || return 1
  assert_contains "$(jq -r '.[0].happened' <<<"$cards")" "its step check failed: check did not end within its timeout of 1m (steps.check.timeout)" || return 1
  assert_eq "$(jq -r '.[0] | [.asker, .group_key, (.options | map(.label) | join(","))] | join(" ")' <<<"$cards")" \
    "widget-orch widget-run-parks go on,retry,stop" || return 1
  assert_eq "$(_ps_events 'select(.event == "card") | .card')" "$(jq -c '[.[0].id]' <<<"$cards")" || return 1
  # its active time stopped when it failed
  before="$(cd "$WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$_PS_ID" --json | jq .active_secs)"
  # a later tick files nothing, starts nothing and writes nothing
  out="$(_ps_tick 2>&1)" || { echo "$out"; return 1; }
  assert_eq "$out" "" || return 1
  assert_eq "$(_ps_mail 'select(.kind == "decision")' demo | jq length)" 1 || return 1
  sleep 1
  assert_eq "$(cd "$WS" && "$CEL_ROOT/bin/cel" pipeline run show widget "$_PS_ID" --json | jq .active_secs)" "$before"
}

# A STEP IN HOST DOCKER STARTS FROM ITS PRODUCT'S IMAGE (docs/agent-images.md
# "Steps start from it"; the suite's fake sandbox stands in for local-docker,
# a written record for `cel image build`'s promotion): its step_started
# records the image's tag and digest, the repo SHA it was built from and the
# setup scripts' hash; its sandbox is made from that digest, and how long
# the launch took is said once the agent is up.
_ps_hex() { head -c "$2" /dev/zero | tr '\0' "$1"; } # <digit> <n> -> n of it
_ps_image() { # <digest> - widget's current code image
  mkdir -p "$XDG_DATA_HOME/cel/images/widget"
  jq -n --arg d "$1" --arg c "0f1e2d3c4b5a$(_ps_hex 7 28)" --arg s "$(_ps_hex 9 64)" --arg r "1a2b3c4d$(_ps_hex 0 56)" \
    '{product: "widget", variant: "code", previous: null, candidates: [],
      current: {tag: "cel/widget-code:1a2b3c4d-5e6f7a8b", kept: "cel/widget-code:kept-\($d[7:19])", digest: $d,
        tools: "cel/tools-code:0123456789ab", repo: "widget", commit: $c, recipe_sha256: $r, setup_sha256: $s,
        built_at: "2026-12-09T00:00:00Z", promoted_at: "2026-12-09T00:05:00Z", smoke: []}}' \
    >"$XDG_DATA_HOME/cel/images/widget/code.json"
}
_PS_IMAGE_PIPELINE='pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: build
    kind: agent
    lifespan: one-time
    profile: sbx
    runs_on: { sandbox: fake, image: code }
    unmatched: ask
    takes: { request: text }
    returns: { pr: pr }'
test_pipeline_steps_an_agent_in_host_docker_starts_from_its_products_image_and_records_it() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_run "$_PS_IMAGE_PIPELINE" "$WS" || { _ps_down; return 1; }
  local out agent=widget-a1b2-build-r1 sbx d ldir="$R/steps/build.1/launch"
  d="sha256:$(_ps_hex a 64)"
  _ps_image "$d"
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "started build (round 1): its agent $agent is starting in a fake sandbox from its code image cel/widget-code:1a2b3c4d-5e6f7a8b (aaaaaaaaaaaa), built from widget 0f1e2d3c4b5a" || { _ps_down; return 1; }
  # its run record says what it started from: the image's tag and digest,
  # the repo SHA and the setup scripts' hash
  assert_eq "$(_ps_events 'select(.event == "step_started") | .image' | jq -cS .)" \
    "$(jq -cS '[.current | {tag, digest, repo, commit, setup_sha256}]' "$XDG_DATA_HOME/cel/images/widget/code.json")" || { _ps_down; return 1; }
  _ps_wait "$ldir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$ldir/exit")" 0 || { cat "$ldir/stdout" "$ldir/stderr"; _ps_down; return 1; }
  # its sandbox was made from that digest, and its provider says it runs it
  sbx="$("$CEL_ROOT/bin/cel" sandbox list | jq -r --arg a "$agent" '.[] | select(.owner == $a) | .id')"
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$sbx" | jq -r '.life.image + " " + .provider_image')" "$d $d" || { _ps_down; return 1; }
  # once it is up: how long its launch took (the timing a real host's
  # launch from an image gives the same line)
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  [[ "$out" =~ build:\ its\ agent\ $agent\ is\ up\ in\ a\ fake\ sandbox,\ given\ its\ step\ key\ and\ mailed\ its\ task\ \(it\ started\ in\ [0-9]+\.[0-9]s\) ]] \
    || { echo "no launch time said: $out"; _ps_down; return 1; }
  _ps_down
}

# ...and a sandbox whose provider runs another image than the one recorded
# is refused: the launch fails naming both, the sandbox goes, and the step
# fails to its unmatched with one card. A step with no current image of its
# variant starts from the general image, and says so.
test_pipeline_steps_an_agent_whose_sandbox_runs_another_image_is_refused() {
  _ps_setup claude || return 1
  printf 'profiles:\n  sbx: { runtime: claude, model: m1 }\n' >>"$WS/workspace.yaml"
  _ps_run "$_PS_IMAGE_PIPELINE" "$WS" || { _ps_down; return 1; }
  mkdir -p "$CEL_INBOX_DIR" && : >"$CEL_INBOX_DIR/alpha.jsonl" || { _ps_down; return 1; }
  local out agent=widget-a1b2-build-r1 a b sbx ldir="$R/steps/build.1/launch"
  a="sha256:$(_ps_hex a 64)" b="sha256:$(_ps_hex b 64)"
  _ps_image "$a"
  export CEL_SANDBOX_FAKE_BOOTS="$b"
  out="$(_ps_tick 2>&1)" || { echo "$out"; unset CEL_SANDBOX_FAKE_BOOTS; _ps_down; return 1; }
  _ps_wait "$ldir/exit" || { unset CEL_SANDBOX_FAKE_BOOTS; _ps_down; return 1; }
  unset CEL_SANDBOX_FAKE_BOOTS
  [ "$(cat "$ldir/exit")" != 0 ] || { echo "a sandbox running $b was not refused"; _ps_down; return 1; }
  sbx="$("$CEL_ROOT/bin/cel" sandbox list --all | jq -r --arg a "$agent" '.[] | select(.owner == $a) | .id')"
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build failed: its agent $agent could not be started: cel agent start exited 1: " || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "cel agent start --sandbox: refused - its provider says sandbox $sbx runs image bbbbbbbbbbbb, not aaaaaaaaaaaa (sandbox $sbx destroyed)" \
    || { echo "$out"; cat "$ldir/stderr"; _ps_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$sbx" | jq -r .state)" destroyed || { _ps_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_started") | .image.digest')" "[\"$a\"]" || { _ps_down; return 1; }
  assert_eq "$(_ps_mail 'select(.kind == "decision")' alpha | jq length)" 1 || { _ps_down; return 1; }
  # no current image: the next round starts from the general image, and says so
  rm -f "$XDG_DATA_HOME/cel/images/widget/code.json"
  out="$(cd "$WS" && CEL_DECIDE_TTY=1 "$CEL_ROOT/bin/cel" decide answer "$(_ps_mail 'select(.kind == "decision") | .id' alpha | jq -r '.[0]')" --option 2 --by owner 2>&1)" \
    || { echo "$out"; _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "started build (round 2): its agent widget-a1b2-build-r2 is starting in a fake sandbox from the general image: widget has no current code image (cel image build widget --variant code)" \
    || { echo "$out"; _ps_down; return 1; }
  assert_eq "$(_ps_events 'select(.event == "step_started") | has("image")')" '[true,false]' || { _ps_down; return 1; }
  _ps_wait "$R/steps/build.2/launch/exit" || { _ps_down; return 1; }
  _ps_down
}

# A SANDBOXED STEP NAMES THE REPO ITS AGENT WORKS IN, and starts from the base
# its run names - the base_ref an earlier step handed over: the sandbox's
# checkout is that branch of that repo, and the other repo's files are not in
# it (docs/pipelines.md "Where a step runs").
test_pipeline_steps_a_sandboxed_step_checks_out_the_repo_it_names_at_the_base_its_run_names() {
  _ps_setup claude || return 1
  cat >"$WS/workspace.yaml" <<YAML
name: alpha
runtime: { orchestrator: claude, worker: claude }
profiles:
  sbx: { runtime: claude, model: m1 }
repos:
  - name: widget
    url: git@github.com:acme/widget.git
  - name: gizmo
    url: git@github.com:acme/gizmo.git
products:
  - name: widget
    repos: [widget, gizmo]
policy: { merge: self, pr: required }
YAML
  git init -q -b main "$WS/repos/gizmo" && printf 'gizmo\n' >"$WS/repos/gizmo/GIZMO" \
    && git -C "$WS/repos/gizmo" add GIZMO && git -C "$WS/repos/gizmo" -c user.name=t -c user.email=t@example.com commit -qm gizmo \
    && git -C "$WS/repos/gizmo" checkout -q -b feature && printf 'feature\n' >"$WS/repos/gizmo/FEATURE" \
    && git -C "$WS/repos/gizmo" add FEATURE && git -C "$WS/repos/gizmo" -c user.name=t -c user.email=t@example.com commit -qm feature \
    && git -C "$WS/repos/gizmo" checkout -q main && _srun_origin gizmo \
    && git -C "$WS/repos/gizmo" push -q origin feature || { _ps_down; return 1; }
  _ps_run "$(cat <<'YAML'
pipeline: widget
version: 1
limits: { budget_usd: 5, active_time: 2h }
steps:
  - id: prep
    kind: script
    run: 'printf "{\"base_ref\": \"feature\"}" > "$CEL_HANDOVER"'
    returns: { base_ref: ref }
  - id: build
    kind: agent
    lifespan: one-time
    profile: sbx
    runs_on: { sandbox: fake }
    repo: gizmo
    takes: { base_ref: ref }
    returns: { pr: pr }
YAML
)" "$WS" || { _ps_down; return 1; }
  local out agent=widget-a1b2-build-r1 sbx root ldir="$R/steps/build.1/launch"
  _ps_secrets
  for _ in $(seq 1 100); do
    out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_secrets_clean; _ps_down; return 1; }
    sbx="$("$CEL_ROOT/bin/cel" sandbox list | jq -r --arg a "$agent" '.[] | select(.owner == $a) | .id')"
    [ -z "$sbx" ] || break
    sleep 0.2
  done
  _ps_secrets_clean
  [ -n "$sbx" ] || { echo "no sandbox for $agent: $out"; _ps_down; return 1; }
  _ps_wait "$ldir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$ldir/exit")" 0 || { cat "$ldir/stdout" "$ldir/stderr"; _ps_down; return 1; }
  root="$RT/fake/fake-$sbx/root/cel"
  assert_eq "$(git -C "$root/work" branch --show-current)" "pipeline/$_PS_ID" || { echo "its checkout is on $(git -C "$root/work" branch --show-current)"; _ps_down; return 1; }
  assert_eq "$(cat "$root/work/FEATURE")" feature || { _ps_down; return 1; }
  [ ! -e "$root/work/README" ] || { echo "widget's files went in"; _ps_down; return 1; }
  _ps_down
}

# A SANDBOXED AGENT WHOSE STEP TIMES OUT UNDER ITS OWN RUNNING AGENT: the step
# fails, and its agent is shut down once it has - its sandbox destroyed, its
# session closed and its folder gone - so nothing of the lane is left.
test_pipeline_steps_a_sandboxed_agent_whose_step_times_out_is_shut_down_and_nothing_is_left() {
  _ps_setup claude || return 1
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
    timeout: 1m
    unmatched: ask
    takes: { request: text }
    returns: { pr: pr }
YAML
)" "$WS" || { _ps_down; return 1; }
  local out agent=widget-a1b2-build-r1 sbx ldir="$R/steps/build.1/launch" edir="$R/steps/build.1/end"
  local lanedir="$WS/.cel/solo/widget/lane-a1b2-build-r1"
  mkdir -p "$CEL_INBOX_DIR" && : >"$CEL_INBOX_DIR/alpha.jsonl" || { _ps_down; return 1; }
  _ps_secrets
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_secrets_clean; _ps_down; return 1; }
  _ps_secrets_clean
  _ps_wait "$ldir/exit" || { _ps_down; return 1; }
  sbx="$("$CEL_ROOT/bin/cel" sandbox list | jq -r --arg a "$agent" '.[] | select(.owner == $a) | .id')"
  [ -n "$sbx" ] || { echo "no sandbox for $agent"; _ps_down; return 1; }
  # its timeout passes while the agent is up (the record's times moved back)
  jq -c --arg at "$(date -Is -d '2 minutes ago')" '.at = $at' "$R/events.jsonl" >"$R/events.moved" \
    && mv "$R/events.moved" "$R/events.jsonl" || { _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "build failed: build did not hand over within its timeout of 1m (steps.build.timeout)" || { echo "$out"; _ps_down; return 1; }
  # the same tick ends the round: its agent is shut down as the step ends
  assert_contains "$out" "build: its round 1 has ended, so its agent $agent is shut down" || { echo "$out"; _ps_down; return 1; }
  _ps_wait "$edir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$edir/exit")" 0 || { cat "$edir/stdout" "$edir/stderr"; _ps_down; return 1; }
  assert_eq "$(_ps_left "$agent" "$lanedir")" "" || { _ps_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox list --all | jq -r --arg i "$sbx" '.[] | select(.id == $i) | .state')" destroyed || { _ps_down; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 0 || { _ps_down; return 1; }
  _ps_down
}

# A HALTED RUN ENDS THE AGENTS ITS STEPS LAUNCHED: a record with a line out of
# its sequence halts the run, which then moves on nothing - and the sandboxed
# agent its step started is shut down as a stopped step's is, nothing of it
# left behind.
test_pipeline_steps_a_halted_run_shuts_down_the_agent_its_step_launched() {
  _ps_setup claude || return 1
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
YAML
)" "$WS" || { _ps_down; return 1; }
  local out agent=widget-a1b2-build-r1 sbx ldir="$R/steps/build.1/launch" edir="$R/steps/build.1/end"
  local lanedir="$WS/.cel/solo/widget/lane-a1b2-build-r1"
  _ps_secrets
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_secrets_clean; _ps_down; return 1; }
  _ps_secrets_clean
  _ps_wait "$ldir/exit" || { _ps_down; return 1; }
  assert_eq "$(cat "$ldir/exit")" 0 || { cat "$ldir/stdout" "$ldir/stderr"; _ps_down; return 1; }
  _until "[ -s '$TMUX_FAKE_DIR/observed' ]" || { _ps_down; return 1; }
  sbx="$("$CEL_ROOT/bin/cel" sandbox list | jq -r --arg a "$agent" '.[] | select(.owner == $a) | .id')"
  [ -n "$sbx" ] || { echo "no sandbox for $agent"; _ps_down; return 1; }
  # a line of its record out of sequence: the run is halted and moves on nothing
  tail -n1 "$R/events.jsonl" | jq -c '.seq = 999' >>"$R/events.jsonl" || { _ps_down; return 1; }
  out="$(_ps_tick 2>&1)" || { echo "$out"; _ps_down; return 1; }
  assert_contains "$out" "halted: its record has a problem" || { echo "$out"; _ps_down; return 1; }
  _ps_wait "$edir/exit" || { echo "$out"; _ps_down; return 1; }
  assert_eq "$(cat "$edir/exit")" 0 || { cat "$edir/stdout" "$edir/stderr"; _ps_down; return 1; }
  assert_eq "$(_ps_left "$agent" "$lanedir")" "" || { _ps_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox list --all | jq -r --arg i "$sbx" '.[] | select(.id == $i) | .state')" destroyed || { _ps_down; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 0 || { _ps_down; return 1; }
  _ps_down
}

# A WORKTREE WHOSE FOLDER IS ALREADY GONE IS DROPPED WITHOUT PRUNING ANOTHER CHECKOUT: the drop finds nothing to remove for
# that record, and it deregisters no other worktree of the repo, not even one that is out of view while it runs.
test_pipeline_steps_dropping_a_missing_worktree_keeps_another_checkouts_entry() {
  local T repo lane other
  T="$(mktemp -d)" || return 1
  repo="$T/repo" lane="$T/lane-a1b2-build-r1"
  git init -q "$repo" && printf 'one\n' >"$repo/f" && git -C "$repo" add f \
    && git -C "$repo" -c user.name=t -c user.email=t@example.com commit -qm one || { rm -rf "$T"; return 1; }
  mkdir -p "$lane/gone" "$T/reviews"
  git -C "$repo" worktree add -q --detach "$lane/gone/wt" && rm -rf "$lane/gone/wt" || { rm -rf "$T"; return 1; }
  other="$T/reviews/widget-pr-9"
  git -C "$repo" worktree add -q --detach "$other" || { rm -rf "$T"; return 1; }
  mv "$other" "$other.out-of-view"
  (. "$CEL_ROOT/lib/pipeline.sh" && _pipeline_drop_worktree "$repo" "$lane/gone/wt" widget-a1b2-build-r1 "$lane") >/dev/null 2>&1 \
    || { echo "the missing worktree was kept"; mv "$other.out-of-view" "$other"; rm -rf "$T"; return 1; }
  mv "$other.out-of-view" "$other"
  git -C "$other" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "dropping a missing worktree pruned another checkout's entry"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LANE'S END DROPS ITS OWN CHECKOUT AND PRUNES NO ONE ELSE: another checkout of the same repo, out of view while the end
# runs, keeps its entry. The sandbox lister is a stub under a fixture CEL_ROOT; nothing here reaches the box.
test_pipeline_steps_a_lane_end_keeps_another_checkouts_entry_while_its_folder_is_out_of_view() {
  local T repo ws lane=a1b2-build-r1 other
  T="$(mktemp -d)" || return 1
  ws="$T/ws"; repo="$ws/repos/widget"
  mkdir -p "$repo" "$ws/.cel/solo/widget/lane-$lane" "$T/rex" "$T/root/bin" "$T/reviews" || { rm -rf "$T"; return 1; }
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' > "$ws/workspace.yaml"
  printf '#!/bin/bash\necho "[]"\n' > "$T/root/bin/cel" && chmod +x "$T/root/bin/cel" || { rm -rf "$T"; return 1; }
  git init -q "$repo" && git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base \
    || { rm -rf "$T"; return 1; }
  git -C "$repo" worktree add -q --detach "$ws/.cel/solo/widget/lane-$lane/wt" || { rm -rf "$T"; return 1; }
  other="$T/reviews/widget-pr-9"
  git -C "$repo" worktree add -q --detach "$other" || { rm -rf "$T"; return 1; }
  mv "$other" "$other.out-of-view"
  ( . "$CEL_ROOT/lib/pipeline.sh" && CEL_ROOT="$T/root" CEL_REX_STATE="$T/rex" CEL_REX_BIN=/bin/false \
      pipeline_end_agent "$ws" widget "$lane" ) >/dev/null 2>&1
  mv "$other.out-of-view" "$other"
  git -C "$other" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "a lane's end pruned another checkout's entry"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A SHARED JOB'S END DROPS ITS OWN CHECKOUTS AND PRUNES NO ONE ELSE: the job's checkout goes, and another checkout of the same
# repo, out of view while the end runs, keeps its entry.
test_pipeline_steps_a_shared_jobs_end_keeps_another_checkouts_entry_while_its_folder_is_out_of_view() {
  local T ws repo job other
  T="$(mktemp -d)" || return 1
  ws="$T/ws"; repo="$ws/repos/widget"; job="$ws/.cel/shared/job-reviewer/widget/3"
  mkdir -p "$repo" "$job" "$T/rex" "$T/reviews" || { rm -rf "$T"; return 1; }
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' > "$ws/workspace.yaml"
  git init -q "$repo" && git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base \
    || { rm -rf "$T"; return 1; }
  git -C "$repo" worktree add -q --detach "$job/wt" || { rm -rf "$T"; return 1; }
  other="$T/reviews/widget-pr-9"
  git -C "$repo" worktree add -q --detach "$other" || { rm -rf "$T"; return 1; }
  mv "$other" "$other.out-of-view"
  CEL_REX_STATE="$T/rex" CEL_REX_BIN=/bin/false /bin/bash -c '. "$CEL_ROOT/lib/pipeline.sh" && pipeline_end_job "$@"' \
    cel-end "$ws" widget job-reviewer 3 >/dev/null 2>&1
  mv "$other.out-of-view" "$other"
  git -C "$other" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "a shared job's end pruned another checkout's entry"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A LANE'S MISSING WORKTREE GOES WITH ITS RECORD, SO ITS PATH CAN BE CUT AGAIN: a worktree whose folder was removed behind
# cel's back is dropped with the record it leaves, and a new worktree is made at that path. Another checkout of the repo, out of
# view meanwhile, keeps its entry.
test_pipeline_steps_a_lane_missing_worktree_record_is_cleared_so_its_path_can_be_cut_again() {
  local T repo lane other
  T="$(mktemp -d)" || return 1
  repo="$T/repo" lane="$T/lane-a1b2-build-r1"
  git init -q "$repo" && printf 'one\n' >"$repo/f" && git -C "$repo" add f \
    && git -C "$repo" -c user.name=t -c user.email=t@example.com commit -qm one || { rm -rf "$T"; return 1; }
  mkdir -p "$lane/gone" "$T/reviews"
  git -C "$repo" worktree add -q --detach "$lane/gone/wt" && rm -rf "$lane/gone/wt" || { rm -rf "$T"; return 1; }
  other="$T/reviews/widget-pr-9"
  git -C "$repo" worktree add -q --detach "$other" || { rm -rf "$T"; return 1; }
  mv "$other" "$other.out-of-view"
  (. "$CEL_ROOT/lib/pipeline.sh" && _pipeline_drop_worktree "$repo" "$lane/gone/wt" widget-a1b2-build-r1 "$lane") >/dev/null 2>&1 \
    || { echo "the missing worktree was kept"; mv "$other.out-of-view" "$other"; rm -rf "$T"; return 1; }
  git -C "$repo" worktree add -q --detach "$lane/gone/wt" \
    || { echo "its path cannot be cut again after the drop"; mv "$other.out-of-view" "$other"; rm -rf "$T"; return 1; }
  mv "$other.out-of-view" "$other"
  git -C "$other" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "dropping a missing worktree pruned another checkout's entry"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}
