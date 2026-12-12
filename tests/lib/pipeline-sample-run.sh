# shellcheck shell=bash
# SAMPLE RUNS THROUGH THE REAL `cel pipeline`, in a temporary workspace: what
# the dashboard's Runs screen is tested (tests/dash-app.test.sh) and pictured on
# when the box has no run of its own. Each run's first line, run_created, is
# written here as `cel pipeline run start` writes it (the owner's ask), so
# its id is fixed and a test can name it; every line after it is written by
# `cel pipeline tick` (the steward's run engine), from handovers mailed with
# `cel inbox send`.
# No agent, sandbox or command is started, and no card is answered (an agent
# may not answer the owner's): every agent step the runs reach is the
# product agent's, and the finished run ends by a rule.
#
# Sourced (the suite's own XDG homes and runtime, tests/lib/rt-fixture.sh):
#   sample_runs <dir>   makes <dir>/ws (workspace "sample", product widget)
#                       and its runs; sets SAMPLE_WS and SAMPLE_INBOX
# Run as a script, by a person, outside the suite:
#   tests/lib/pipeline-sample-run.sh <dir> [--serve <port>]
#     keeps everything under <dir> (its own data, state and inbox, the
#     installed runtime linked in), and with --serve starts this checkout's
#     dashboard on 127.0.0.1:<port> showing that workspace alone.
#
# The runs, ids fixed so a test can name them:
#   live     at review, round 2 running (review sent it back once)
#   waiting  review saw the change grow past its size: a rule sent it to
#            ask, one card
#   done     review found it out of scope: a rule ended it
#   halted   a line that is not its next event: halted, one card
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
SAMPLE_PRODUCT=widget
SAMPLE_LIVE=261208-090000-a1b2
SAMPLE_WAITING=261208-091000-c3d4
SAMPLE_DONE=261208-080000-e5f6
SAMPLE_HALTED=261208-092000-0b1c

_sample_pipeline() {
  cat <<'YAML'
pipeline: widget
version: 1
about: How a change to widget goes from an ask to main.
start: [owner]
input: { request: text }
output: [pr]
limits: { budget_usd: 6, active_time: 3h, back_edges: 3 }
steps:
  - id: intake
    name: Intake
    kind: agent
    lifespan: long-lived
    owner: product-agent
    about: The product agent turns the ask into a typed handover.
    takes: { request: text }
    returns: { task: text, acceptance_criteria: "criterion[]" }
  - id: implement
    name: Implement
    kind: agent
    lifespan: long-lived
    owner: product-agent
    about: The product agent builds the change on its own branch, test first.
    max_rounds: 3
    timeout: 2h
    takes: { task: text, acceptance_criteria: "criterion[]" }
    returns: { pr: pr, head: sha, summary: text }
  - id: review
    name: Review
    kind: agent
    lifespan: long-lived
    owner: product-agent
    about: The change is reviewed at its exact head.
    takes: { pr: pr, head: sha, acceptance_criteria: "criterion[]" }
    returns: { verdict: approved|changes, findings: "finding[]", scope_drift: none|scope|size }
    next:
      - { if: verdict=changes, to: implement }
      - { if: scope_drift=scope, to: done }
      - { if: scope_drift=size, to: ask }
  - id: qa
    name: QA
    kind: agent
    lifespan: one-time
    about: A short-lived agent checks each criterion in a browser.
    runs_on: { sandbox: daytona, image: platform }
    budget_usd: 1.5
    max_rounds: 2
    takes: { pr: pr, head: sha, acceptance_criteria: "criterion[]" }
    returns: { outcome: pass|fail|untraceable }
    next:
      - { if: outcome=fail, to: implement }
  - id: checkpoint
    name: Risk checkpoint
    kind: decision
    decision: checkpoint
    takes: { pr: pr, head: sha }
  - id: land
    name: Land
    kind: script
    run: cel pr land {pr}
    timeout: 10m
    takes: { pr: pr }
YAML
}

_sample_cel() { (cd "$SAMPLE_WS" && "$CEL_ROOT/bin/cel" "$@"); }
_sample_tick() { _sample_cel pipeline tick >/dev/null || { echo "sample_runs: cel pipeline tick failed" >&2; return 1; }; }
_sample_create() { # <id> <request>
  local d="$SAMPLE_WS/.cel/runs/$SAMPLE_PRODUCT/$1"
  mkdir -p "$d" || return 1
  jq -cn --argjson p "$(yq -c . "$SAMPLE_WS/.cel/pipelines/$SAMPLE_PRODUCT.yaml")" --arg at "$(date -Is)" --arg r "$2" \
    '{seq: 1, at: $at, by: "owner", event: "run_created", pipeline: $p, start: "owner", input: {request: $r}}' >"$d/events.jsonl"
}
# The product agent hands over round <round> of <step>: its handover mailed
# to widget-orch with the step's condition key and step key, as its task
# says, then a tick takes it in and moves the run.
_sample_hand() { # <run> <step> <round> <json>
  local key
  key="$(cat "$XDG_DATA_HOME/cel/step-keys/sample/$SAMPLE_PRODUCT/$1/$2.$3" 2>/dev/null)"
  [ -n "$key" ] || { echo "sample_runs: $2 of $1 has no step key - did the tick start it?" >&2; return 1; }
  _sample_cel inbox send widget-orch "$4" --from widget-orch --workspace sample --fp "pipeline:$SAMPLE_PRODUCT:$1:$2:$3:$key" >/dev/null || return 1
  _sample_tick
}
_sample_card() { # <run> -> the card it waits on
  _sample_cel pipeline run show "$SAMPLE_PRODUCT" "$1" --json | jq -r '.card // .halt_card // empty'
}

_SAMPLE_CRITERIA='[{"id":"a1","text":"The report downloads as CSV"},{"id":"a2","text":"Its columns match the table"}]'
_SAMPLE_HEAD1=4f2a9c1e0b7d3a5f6c8e9d0a1b2c3d4e5f607182
_SAMPLE_HEAD2=9b7d3e0f1a2c4b6d8e0f1a3c5b7d9e1f2a4c6b8d

sample_runs() { # <dir> - mail goes to the inbox the environment names (a test's CEL_INBOX_DIR, else its data home's)
  SAMPLE_WS="$1/ws"
  SAMPLE_INBOX="${CEL_INBOX_DIR:-$XDG_DATA_HOME/cel/inbox}"
  mkdir -p "$SAMPLE_WS/.cel/pipelines" "$SAMPLE_INBOX" || return 1
  : >>"$SAMPLE_INBOX/sample.jsonl"
  printf 'name: sample\nproducts:\n  - name: widget\n    repos: [widget]\nrepos:\n  - name: widget\n' >"$SAMPLE_WS/workspace.yaml"
  _sample_pipeline >"$SAMPLE_WS/.cel/pipelines/$SAMPLE_PRODUCT.yaml"
  _sample_cel pipeline validate "$SAMPLE_PRODUCT" >/dev/null || { echo "sample_runs: the sample pipeline does not validate" >&2; return 1; }
  local id task impl1 impl2
  task="$(jq -cn --argjson c "$_SAMPLE_CRITERIA" '{task: "Export the report as CSV", acceptance_criteria: $c}')"
  impl1="$(jq -cn --arg h "$_SAMPLE_HEAD1" '{pr: "widget#7", head: $h, summary: "Adds Export CSV to the report"}')"
  impl2="$(jq -cn --arg h "$_SAMPLE_HEAD2" '{pr: "widget#7", head: $h, summary: "Streams the rows instead of buffering them"}')"

  # done: review found the change out of scope, and a rule ended the run
  _sample_create "$SAMPLE_DONE" "Rename the settings page" || return 1
  # waiting: review saw it grow past its size, its card unanswered
  _sample_create "$SAMPLE_WAITING" "Add a dark mode to the settings page" || return 1
  # live: review sends it back once; round 2 of review is running
  _sample_create "$SAMPLE_LIVE" "Export the report as CSV" || return 1
  _sample_tick || return 1
  for id in "$SAMPLE_DONE" "$SAMPLE_WAITING" "$SAMPLE_LIVE"; do
    _sample_hand "$id" intake 1 "$task" || return 1
    _sample_hand "$id" implement 1 "$impl1" || return 1
  done
  _sample_hand "$SAMPLE_DONE" review 1 '{"verdict":"approved","findings":[],"scope_drift":"scope"}' || return 1
  _sample_hand "$SAMPLE_WAITING" review 1 '{"verdict":"approved","findings":[],"scope_drift":"size"}' || return 1
  _sample_hand "$SAMPLE_LIVE" review 1 \
    '{"verdict":"changes","findings":[{"severity":"major","text":"The export buffers every row before it sends one","place":"lib/export.ts"}],"scope_drift":"none"}' || return 1
  _sample_hand "$SAMPLE_LIVE" implement 2 "$impl2" || return 1

  # halted: a line that is not its next event, appended as a bad edit would
  _sample_create "$SAMPLE_HALTED" "Retire the legacy importer" || return 1
  printf '%s\n' "{\"seq\":3,\"at\":\"$(date -Is)\",\"by\":\"steward\",\"event\":\"cost\",\"usd\":1}" \
    >>"$SAMPLE_WS/.cel/runs/$SAMPLE_PRODUCT/$SAMPLE_HALTED/events.jsonl"
  _sample_tick || return 1
  local want
  for want in "$SAMPLE_LIVE running" "$SAMPLE_WAITING waiting" "$SAMPLE_DONE done" "$SAMPLE_HALTED halted"; do
    [ "$(_sample_cel pipeline run show "$SAMPLE_PRODUCT" "${want% *}" --json | jq -r .status)" = "${want#* }" ] \
      || { echo "sample_runs: run ${want% *} is not ${want#* }" >&2; return 1; }
  done
}

# As a script: everything under <dir>, the installed runtime linked in.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  [ $# -ge 1 ] || { echo "usage: $0 <dir> [--serve <port>]" >&2; exit 2; }
  dir="$(mkdir -p "$1" && cd "$1" && pwd)" || exit 1
  CEL_ROOT="$(cd "${BASH_SOURCE[0]%/*}/../.." && pwd)"
  current="$(readlink -f "${XDG_DATA_HOME:-$HOME/.local/share}/cel/bin/current")"
  [ -x "$current/cel" ] || { echo "no installed runtime at $current" >&2; exit 1; }
  export XDG_DATA_HOME="$dir/data" XDG_STATE_HOME="$dir/state" XDG_CONFIG_HOME="$dir/config"
  # the layout `cel update` leaves: bin/<commit>/ and `current` naming it
  commit="${current##*/}"
  mkdir -p "$XDG_DATA_HOME/cel/bin/$commit" "$XDG_STATE_HOME" "$XDG_CONFIG_HOME"
  for b in cel cel-watchdog cel-agent; do ln -sfn "$current/$b" "$XDG_DATA_HOME/cel/bin/$commit/$b"; done
  ln -sfn "$commit" "$XDG_DATA_HOME/cel/bin/current"
  sample_runs "$dir" || exit 1
  echo "sample runs of widget in $SAMPLE_WS"
  if [ "${2:-}" = --serve ]; then
    port="${3:?--serve takes a port}"
    printf 'workspaces:\n  sample: {path: "%s"}\n' "$SAMPLE_WS" >"$dir/registry.yaml"
    export CEL_REGISTRY="$dir/registry.yaml"
    echo "dashboard: http://127.0.0.1:$port/runs"
    exec env CEL_DASH_CONFIG="{\"name\":\"sample\",\"wsdir\":\"$SAMPLE_WS\",\"host\":\"127.0.0.1\",\"port\":$port,\"repos\":[{\"name\":\"widget\"}],\"services\":[]}" \
      node "$CEL_ROOT/tools/dash/server.mjs"
  fi
fi
