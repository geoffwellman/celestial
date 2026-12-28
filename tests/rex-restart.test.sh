# shellcheck shell=bash
# --restart of core and of a solo lane standing in Rex, typed as the owner
# types it (no --session-backend, from a Herdr default), through the stateful
# fake Rex (tests/lib/fake-rex) with real runtime processes. A relaunch whose
# terminal never starts its runtime closes that terminal and says how to bring
# the agent back.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/needs.sh"
source "$CEL_ROOT/lib/run.sh"

_rr_setup() {
  RT="$(mktemp -d)"
  export CEL_REX_STATE="$RT/state" CEL_MANIFEST="$RT/agents.yaml" CEL_MANIFEST_CACHE="$RT/cache"
  export FAKE_REX_DIR="$RT/rex" CEL_REX_BIN="$RT/bin/rex" CEL_CORE_DIR="$RT/core" CEL_PROC_ROOT="$RT/proc"
  mkdir -p "$RT/bin" "$RT/ws/repos/widget" "$CEL_REX_STATE" "$CEL_PROC_ROOT"
  cat > "$CEL_MANIFEST" <<YAML
defaults:
  core: { runtime: omp }
agents:
  omp:
    bin: "$RT/bin/runtime"
    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }
    resume: { flag: --resume, value: path }
YAML
  cat > "$RT/ws/workspace.yaml" <<'YAML'
name: alpha
runtime: { orchestrator: omp, worker: omp }
repos:
  - name: widget
    url: git@github.com:acme/widget.git
    mode: solo
policy: { merge: self, pr: required }
YAML
  # The fake Rex, except that while $FAKE_REX_DIR/sabotage names a mode a new
  # terminal (a new session's, or one split beside an old one) runs something
  # else: `nostart` never writes the launch's pid; `deadpid` writes a pid that
  # has already exited; `wedged` is `nostart`, after which every Rex call
  # hangs (a wedged server or client).
  cat > "$RT/bin/rex" <<'SH'
#!/bin/bash
mode="$(cat "$FAKE_REX_DIR/sabotage" 2>/dev/null)"
[ ! -e "$FAKE_REX_DIR/wedge" ] || exec sleep 8
if { [ "${1:-}" = new ] || [ "${1:-}" = split ]; } && [ -n "$mode" ]; then
  args=(); for a in "$@"; do [ "$a" = -- ] && break; args+=("$a"); done
  pidf="$(compgen -G "$CEL_REX_STATE/*.json.pending" | head -n 1)"; pidf="${pidf%.pending}.pid"
  case "$mode" in
    nostart) exec "$CEL_ROOT/tests/lib/fake-rex" "${args[@]}" -- /bin/true ;;
    wedged) "$CEL_ROOT/tests/lib/fake-rex" "${args[@]}" -- /bin/true; rc=$?; : > "$FAKE_REX_DIR/wedge"; exit "$rc" ;;
    deadpid) exec "$CEL_ROOT/tests/lib/fake-rex" "${args[@]}" -- /bin/sh -c '(exit 0) & p=$!; wait "$p"; printf "%s" "$p" > "$1"' sh "$pidf" ;;
  esac
fi
exec "$CEL_ROOT/tests/lib/fake-rex" "$@"
SH
  # The runtime; while $RT/die exists a new one exits just after it starts
  # (past its launch, before its settle).
  cat > "$RT/bin/runtime" <<SH
#!/bin/bash
[ ! -e "$RT/die" ] || { sleep 0.3; exit 1; }
exec sleep 300
SH
  cat > "$RT/bin/herdr" <<'SH'
#!/bin/bash
[ "$*" = 'agent list' ] || { echo 'unexpected Herdr action' >&2; exit 1; }
printf '{"result":{"agents":[]}}'
SH
  chmod +x "$RT/bin/"*
  RR_OLD_PATH="$PATH"; export PATH="$RT/bin:$PATH"
}
_rr_down() {
  local f p
  for f in "$CEL_REX_STATE"/*.json; do
    [ -f "$f" ] && _rex_live "$f" || continue
    kill "$(jq -r .pid "$f")" 2>/dev/null || true
  done
  for p in $(jq -r '.pids[]?' "$FAKE_REX_DIR/state.json" 2>/dev/null); do pkill -P "$p" 2>/dev/null || true; kill "$p" 2>/dev/null || true; done
  export PATH="$RR_OLD_PATH"
  unset CEL_REX_STATE CEL_MANIFEST CEL_MANIFEST_CACHE FAKE_REX_DIR CEL_REX_BIN CEL_CORE_DIR CEL_PROC_ROOT CEL_REX_LOGIN_SHELL
  rm -rf "$RT"
}
_rr_terminals() { # sessions still holding a terminal
  jq '[.sessions[] | select([.windows[].layers[].blocks[]] | length > 0)] | length' "$FAKE_REX_DIR/state.json"
}
_rr_idle() { # <name>: a live receipt the restart may replace
  local f="$CEL_REX_STATE/$1.json" tmp
  _rex_live "$f" || { echo "$1 is not live in Rex"; return 1; }
  tmp="$(mktemp "$CEL_REX_STATE/.idle.XXXXXX")"
  jq '.agent_status = "idle"' "$f" > "$tmp" && mv "$tmp" "$f"
}
_rr_field() { jq -r "$2" "$CEL_REX_STATE/$1.json"; }
_rr_guests() { # <session> <n>: n reviewer windows, each with a live program, in that session
  local i
  for ((i = 1; i <= $2; i++)); do
    "$CEL_REX_BIN" window new -s "$1" "widget-pr-$i-review" --cwd "$RT" --shell=none --keep-open --focus=false --json -- sleep 300 >/dev/null || return 1
  done
}
_rr_topology() { # <session> -> one line per window: id label blocks...
  jq -r --arg s "$1" '.sessions[] | select(.session_id == $s) | .windows[] | [.window_id, .label, (.layers[].blocks[].block_id)] | join(" ")' "$FAKE_REX_DIR/state.json"
}
_rr_block_alive() { kill -0 "$(jq -r --arg b "$1" '.pids[$b]' "$FAKE_REX_DIR/state.json")" 2>/dev/null; }
_rr_calls_since() { tail -n +"$(( $1 + 1 ))" "$FAKE_REX_DIR/calls"; }

test_rex_core_restart_from_herdr_default_relaunches_in_rex() {
  _rr_setup
  local out old session window block
  out="$(cmd_run core --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rr_idle core || { _rr_down; return 1; }
  old="$(_rr_field core .pid)"; session="$(_rr_field core .rex_session)"
  window="$(_rr_field core .rex_window)"; block="$(_rr_field core .rex_block)"
  out="$( (unset CEL_SESSION_BACKEND; cmd_run core --restart --fresh --dry-run) 2>&1)" || { echo "$out"; _rr_down; return 1; }
  assert_contains "$out" "rex split -s $session -b $block --cwd " || { _rr_down; return 1; }
  assert_contains "$out" "; rex block close -s $session -w $window $block" || { _rr_down; return 1; }
  assert_contains "$out" 'exec env CEL_ROLE=core'
  out="$( (unset CEL_SESSION_BACKEND; cmd_run core --restart --fresh) 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rex_live "$CEL_REX_STATE/core.json" || { echo "$out"; echo 'core is not live after its restart'; _rr_down; return 1; }
  [ "$(_rr_field core .pid)" != "$old" ] || { echo 'core was not relaunched'; _rr_down; return 1; }
  ! kill -0 "$old" 2>/dev/null || { echo 'the old core survived'; _rr_down; return 1; }
  assert_eq "$(_rr_field core '[.rex_session, .rex_window] | @tsv')" "$(printf '%s\t%s' "$session" "$window")" || { _rr_down; return 1; }
  _rr_down
}

# THE COMPLAINT: a product agent whose session also holds its reviewers'
# windows, restarted. It comes back in that same session and its own window -
# same session id, label and window - beside its old terminal, which then
# closes; no `rex new`, so no second session with its label; every reviewer
# window and program is untouched.
test_rex_restart_with_its_session_alive_comes_back_in_place() {
  _rr_setup
  local out old session window oldblock block calls before after
  out="$(cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rr_idle widget-orch || { ls "$CEL_REX_STATE"; _rr_down; return 1; }
  old="$(_rr_field widget-orch .pid)"; session="$(_rr_field widget-orch .rex_session)"
  window="$(_rr_field widget-orch .rex_window)"; oldblock="$(_rr_field widget-orch .rex_block)"
  _rr_guests "$session" 2 || { _rr_down; return 1; }
  before="$(_rr_topology "$session" | grep -v "^$window ")"
  local wl; wl="$(_rr_topology "$session" | grep "^$window ")"; wl="${wl% "$oldblock"}"
  calls="$(wc -l < "$FAKE_REX_DIR/calls")"
  out="$( (unset CEL_SESSION_BACKEND; cd "$RT/ws" && cmd_run solo --product widget --restart --fresh) 2>&1)" || { echo "$out"; _rr_down; return 1; }
  assert_contains "$out" "In place: back in window $window" || { _rr_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo "$out"; echo 'widget-orch is not live after its restart'; _rr_down; return 1; }
  ! kill -0 "$old" 2>/dev/null || { echo 'the old runtime survived'; _rr_down; return 1; }
  block="$(_rr_field widget-orch .rex_block)"
  [ "$block" != "$oldblock" ] || { echo 'no new terminal'; _rr_down; return 1; }
  assert_eq "$(_rr_field widget-orch '[.rex_session, .rex_window, .rex_scope, .rex_reap, .pane_id] | @tsv')" \
    "$(printf '%s\t%s\twindow\tblock\trex/%s/%s' "$session" "$window" "$session" "$block")" || { _rr_down; return 1; }
  # one session; its own window kept, now holding only the new terminal
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 1 || { _rr_down; return 1; }
  assert_eq "$(_rr_topology "$session" | grep "^$window ")" "$wl $block" || { _rr_down; return 1; }
  # the reviewer windows exactly as they were, their programs alive
  after="$(_rr_topology "$session" | grep -v "^$window ")"
  assert_eq "$after" "$before" || { _rr_down; return 1; }
  local b
  for b in $(awk '{ print $3 }' <<<"$after"); do _rr_block_alive "$b" || { echo "reviewer terminal $b was ended"; _rr_down; return 1; }; done
  # split beside the old terminal, then only that terminal closed
  _rr_calls_since "$calls" | grep -q "^new " && { echo 'a new session was opened'; _rr_calls_since "$calls"; _rr_down; return 1; }
  _rr_calls_since "$calls" | grep -qx "split -s $session -b $oldblock --cwd .* --shell=none --keep-open --focus=false --json -- /bin/bash .*" \
    || { echo 'not split beside its old terminal'; _rr_calls_since "$calls"; _rr_down; return 1; }
  _rr_calls_since "$calls" | grep -qx "block close -s $session -w $window $oldblock" \
    || { echo 'its old terminal was not closed'; _rr_calls_since "$calls"; _rr_down; return 1; }
  _rr_calls_since "$calls" | grep -E -q "^(kill|window close) " && { echo 'more than its old terminal was closed'; _rr_calls_since "$calls"; _rr_down; return 1; }
  [ ! -e "$CEL_REX_STATE/widget-orch.json.replacing" ] && [ ! -e "$CEL_REX_STATE/widget-orch.json.pending" ] \
    || { echo 'launch markers left behind'; _rr_down; return 1; }
  _rr_down
}

# OMP'S HELPER OUTLIVES THE AGENT WHOSE OLD SCOPE IT SITS IN (b274). omp keeps one
# worker daemon for the box: an agent's runtime starts it, it takes a session of its
# own and leaves its parent (the user manager is its parent then), and the services
# other agents start through it are its children - all in the first agent's scope. A restart and a stop of that agent end its terminal and its
# runtime, and nothing else in the scope. The stand-in user manager ends the whole
# scope when it is asked to stop or kill it, as the real one would: a stop by scope
# would fail this test.
test_rex_restart_and_stop_of_an_agent_leave_omps_helper_and_its_services_running() {
  _rr_setup
  local out old p why=""
  cat > "$RT/bin/helper" <<SH
#!/bin/bash
echo \$\$ > "$RT/helper.pid"
setsid sleep 300 & echo \$! > "$RT/service.pid"
wait
SH
  cat > "$RT/bin/runtime" <<SH
#!/bin/bash
[ -e "$RT/helper.pid" ] || ( setsid "$RT/bin/helper" </dev/null >/dev/null 2>&1 & )
exec sleep 300
SH
  cat > "$RT/bin/systemctl" <<SH
#!/bin/bash
case " \$* " in
  *" stop "*cel-agent-widget-orch*|*" kill "*cel-agent-widget-orch*) kill \$(cat "$RT/helper.pid" "$RT/service.pid") ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$RT/bin/helper" "$RT/bin/runtime" "$RT/bin/systemctl"
  _rr_helper_up() { # <after what>
    for p in helper service; do
      kill -0 "$(cat "$RT/$p.pid" 2>/dev/null)" 2>/dev/null || { why="omp's $p was ended by $1"; return 1; }
    done
  }
  _rr_end() { kill $(cat "$RT/helper.pid" "$RT/service.pid" 2>/dev/null) 2>/dev/null || true; [ -z "$1" ] || echo "$1"; _rr_down; [ -z "$1" ]; }
  out="$(cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh 2>&1)" || { _rr_end "$out"; return 1; }
  for ((i=0;i<100;i++)); do [ -s "$RT/service.pid" ] && break; sleep 0.05; done
  _rr_helper_up "nothing yet" || { _rr_end "$why"; return 1; }
  _rr_idle widget-orch || { _rr_end 'not live'; return 1; }
  old="$(_rr_field widget-orch .pid)"
  out="$( (unset CEL_SESSION_BACKEND; cd "$RT/ws" && cmd_run solo --product widget --restart --fresh) 2>&1)" || { _rr_end "$out"; return 1; }
  ! kill -0 "$old" 2>/dev/null || { _rr_end 'the old runtime survived its restart'; return 1; }
  _rr_helper_up "the agent's restart" || { _rr_end "$why"; return 1; }
  old="$(_rr_field widget-orch .pid)"
  rex_agent_stop "$(_rr_field widget-orch .pane_id)" || { _rr_end 'the agent did not stop'; return 1; }
  ! kill -0 "$old" 2>/dev/null || { _rr_end 'the runtime survived its stop'; return 1; }
  _rr_helper_up "the agent's stop" || { _rr_end "$why"; return 1; }
  _rr_end ""
}

# A WINDOW AGENT COMES BACK IN ITS OWN WINDOW. A reviewer opened as a window of
# its product agent's session is restarted in place - its next job, named by its
# pane, with no host named - and its new terminal splits beside the old one, in
# that same window of that same session; the old terminal closes. Nothing opens
# a session of its own, and its receipt stays a window's, of the same host.
test_rex_restart_of_a_window_agent_comes_back_in_its_own_window() {
  _rr_setup
  local out S W oldblock oldpid pane block wl calls
  out="$(cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rr_idle widget-orch || { _rr_down; return 1; }
  S="$(_rr_field widget-orch .rex_session)"
  out="$( (env_role=reviewer wsdir="$RT/ws" repo=widget pr=7 _REX_PRODUCT=widget \
    _rex_launch widget-pr-7-review omp "$RT/ws/repos/widget" "widget PR 7" "env CEL_ROLE=reviewer") 2>&1)" \
    || { echo "$out"; _rr_down; return 1; }
  assert_contains "$out" "in the widget product session $S" || { echo "$out"; _rr_down; return 1; }
  W="$(_rr_field widget-pr-7-review .rex_window)"; oldblock="$(_rr_field widget-pr-7-review .rex_block)"
  oldpid="$(_rr_field widget-pr-7-review .pid)"; pane="$(_rr_field widget-pr-7-review .pane_id)"
  wl="$(_rr_topology "$S" | grep "^$W ")"; wl="${wl% "$oldblock"}"
  # Its dry run plans the same: beside its old terminal in its own window.
  out="$(rex_launch_plan widget-pr-7-review "$RT/ws/repos/widget" "widget PR 7" "env CEL_ROLE=reviewer" "$pane" 2>&1)" \
    || { echo "$out"; _rr_down; return 1; }
  assert_contains "$out" "rex split -s $S -b $oldblock " || { echo "$out"; _rr_down; return 1; }
  assert_contains "$out" "comes back in its window $W of Rex session $S" || { echo "$out"; _rr_down; return 1; }
  calls="$(wc -l < "$FAKE_REX_DIR/calls")"
  out="$( (env_role=reviewer wsdir="$RT/ws" repo=widget pr=7 _REX_PRODUCT=widget _REX_REPLACE="$pane" \
    _rex_launch widget-pr-7-review omp "$RT/ws/repos/widget" "widget PR 7" "env CEL_ROLE=reviewer") 2>&1)" \
    || { echo "$out"; _rr_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" || { echo "$out"; echo 'the reviewer is not live after its restart'; _rr_down; return 1; }
  ! kill -0 "$oldpid" 2>/dev/null || { echo 'the old runtime survived'; _rr_down; return 1; }
  block="$(_rr_field widget-pr-7-review .rex_block)"
  [ "$block" != "$oldblock" ] || { echo 'no new terminal'; _rr_down; return 1; }
  assert_eq "$(_rr_field widget-pr-7-review '[.rex_session, .rex_window, .rex_scope, .rex_host] | @tsv')" \
    "$(printf '%s\t%s\twindow\twidget' "$S" "$W")" || { _rr_down; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 1 || { _rr_down; return 1; }
  assert_eq "$(_rr_topology "$S" | grep "^$W ")" "$wl $block" || { _rr_down; return 1; }
  _rr_calls_since "$calls" | grep -q '^new ' && { echo 'a new session was opened'; _rr_calls_since "$calls"; _rr_down; return 1; }
  _rr_calls_since "$calls" | grep -q "^split -s $S -b $oldblock " \
    || { echo 'not split beside its old terminal'; _rr_calls_since "$calls"; _rr_down; return 1; }
  _rr_calls_since "$calls" | grep -qx "block close -s $S -w $W $oldblock" \
    || { echo 'its old terminal was not closed'; _rr_calls_since "$calls"; _rr_down; return 1; }
  assert_contains "$out" "In place: back in window $W" || { echo "$out"; _rr_down; return 1; }
  _rr_down
}

# A turn that ended on an error is carried into the receipt of the restart that replaces the agent: the error, its count
# and its since. A restart is somebody's word that the agent should go on, so the try does not wait for the old pause: it
# is due at once, but for the agent's own spread. A restart into a new conversation carries nothing: it has no cut turn.
test_rex_restart_carries_a_turn_error_into_the_same_session_with_its_try_due_and_not_into_a_new_one() {
  _rr_setup
  local out pane now talk="$RT/talk.jsonl"; : > "$talk"
  out="$( (env_role=reviewer wsdir="$RT/ws" repo=widget pr=7 _REX_PRODUCT=widget \
    _rex_launch widget-pr-7-review omp "$RT/ws/repos/widget" "widget PR 7" "env CEL_ROLE=reviewer") 2>&1)" \
    || { echo "$out"; _rr_down; return 1; }
  pane="$(_rr_field widget-pr-7-review .pane_id)"
  now="$(date +%s)"
  jq --argjson t "$now" --arg n "$talk" '.agent_status="error" | .agent_error="429 rate_limit" | .ts=($t - 60) | .agent_session={value: $n}
    | .error_since=($t - 900) | .error_count=2 | .error_until=($t + 1800)' \
    "$CEL_REX_STATE/widget-pr-7-review.json" > "$RT/receipt.new" && cp "$RT/receipt.new" "$CEL_REX_STATE/widget-pr-7-review.json"
  out="$( (env_role=reviewer wsdir="$RT/ws" repo=widget pr=7 _REX_PRODUCT=widget _REX_REPLACE="$pane" \
    _rex_launch widget-pr-7-review omp "$RT/ws/repos/widget" "widget PR 7" "env CEL_ROLE=reviewer" --resume "$talk") 2>&1)" \
    || { echo "$out"; _rr_down; return 1; }
  assert_eq "$(_rr_field widget-pr-7-review '[.agent_status, .agent_error, .error_count, .error_since] | @tsv')" \
    "$(printf 'error\t429 rate_limit\t2\t%s' "$((now - 900))")" || { _rr_down; return 1; }
  assert_eq "$(_rr_field widget-pr-7-review ".error_until >= $now and .error_until <= $now + 60")" true \
    || { echo "the try waits for the old pause: $(_rr_field widget-pr-7-review .error_until), now $now"; _rr_down; return 1; }
  # and once more, into a new conversation
  pane="$(_rr_field widget-pr-7-review .pane_id)"
  jq --arg n "$talk" '.agent_session={value: $n}' "$CEL_REX_STATE/widget-pr-7-review.json" > "$RT/receipt.new" && cp "$RT/receipt.new" "$CEL_REX_STATE/widget-pr-7-review.json"
  out="$( (env_role=reviewer wsdir="$RT/ws" repo=widget pr=7 _REX_PRODUCT=widget _REX_REPLACE="$pane" \
    _rex_launch widget-pr-7-review omp "$RT/ws/repos/widget" "widget PR 7" "env CEL_ROLE=reviewer") 2>&1)" \
    || { echo "$out"; _rr_down; return 1; }
  assert_eq "$(_rr_field widget-pr-7-review '[.agent_status, has("agent_error"), has("error_count")] | @tsv')" "$(printf 'working\tfalse\tfalse')" \
    || { echo "a new conversation took over the old one's error"; _rr_down; return 1; }
  _rr_down
}

# A relaunch of a dead agent whose session still holds its kept-open terminal
# and its reviewers comes back there too: never a second session.
test_rex_relaunch_of_a_dead_agent_comes_back_into_its_session() {
  _rr_setup
  local out session window oldblock
  out="$(cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  session="$(_rr_field widget-orch .rex_session)"; window="$(_rr_field widget-orch .rex_window)"; oldblock="$(_rr_field widget-orch .rex_block)"
  _rr_guests "$session" 1 || { _rr_down; return 1; }
  local wl; wl="$(_rr_topology "$session" | grep "^$window ")"; wl="${wl% "$oldblock"}"
  kill "$(_rr_field widget-orch .pid)"
  local i; for ((i = 0; i < 50; i++)); do _rex_live "$CEL_REX_STATE/widget-orch.json" || break; sleep 0.1; done
  out="$( (unset CEL_SESSION_BACKEND; cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh) 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo "$out"; _rr_down; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 1 || { _rr_down; return 1; }
  assert_eq "$(_rr_field widget-orch '[.rex_session, .rex_window] | @tsv')" "$(printf '%s\t%s' "$session" "$window")" || { _rr_down; return 1; }
  # its finished old terminal closed, the new one alone in its window
  assert_eq "$(_rr_topology "$session" | grep "^$window ")" "$wl $(_rr_field widget-orch .rex_block)" || { _rr_down; return 1; }
  _rr_down
}

# A REX RESTART LEAVES A SHELL IN EVERY TERMINAL IT RESTORES (seen on the
# box: the same block ids, each running a fresh idle zsh). The relaunch of
# the dead agent comes back beside its old terminal and closes that shell:
# the window keeps its id and label; a split the owner opened in it and a
# reviewer's window stay, and nothing else closes. An old terminal with a
# program in front of its shell, or a background job, is left open, and the
# relaunch says what runs there.
test_rex_relaunch_of_a_dead_agent_closes_its_restored_idle_shell() {
  needs_proc_children || return 0
  local keep out session window oldblock owner wl calls block guests i
  for keep in "" busy bgjob; do
    _rr_setup
    export CEL_REX_LOGIN_SHELL=zsh
    out="$(cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
    session="$(_rr_field widget-orch .rex_session)"; window="$(_rr_field widget-orch .rex_window)"; oldblock="$(_rr_field widget-orch .rex_block)"
    _rr_guests "$session" 1 || { _rr_down; return 1; }
    wl="$(_rr_topology "$session" | grep "^$window ")"; wl="${wl% "$oldblock"}"
    owner="$("$CEL_REX_BIN" split -s "$session" -b "$oldblock" --cwd "$RT" --json -- sleep 300 | jq -r '.block_ids[0]')"
    guests="$(_rr_topology "$session" | grep -v "^$window ")"
    case "$keep" in
      busy) printf vim > "$FAKE_REX_DIR/busy.$oldblock" ;;
      bgjob) : > "$FAKE_REX_DIR/bgjob.$oldblock" ;;
    esac
    "$CEL_REX_BIN" restart
    for ((i = 0; i < 50; i++)); do _rex_live "$CEL_REX_STATE/widget-orch.json" || break; sleep 0.1; done
    calls="$(wc -l < "$FAKE_REX_DIR/calls")"
    out="$( (unset CEL_SESSION_BACKEND; cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh) 2>&1)" || { echo "$out"; _rr_down; return 1; }
    _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo "$out"; _rr_down; return 1; }
    block="$(_rr_field widget-orch .rex_block)"
    assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 1 || { _rr_down; return 1; }
    assert_eq "$(_rr_field widget-orch '[.rex_session, .rex_window] | @tsv')" "$(printf '%s\t%s' "$session" "$window")" || { _rr_down; return 1; }
    # the reviewer's window as it was; the owner's split and its shell alive
    assert_eq "$(_rr_topology "$session" | grep -v "^$window ")" "$guests" || { _rr_down; return 1; }
    _rr_block_alive "$owner" || { echo "the owner's split was ended ($keep)"; _rr_down; return 1; }
    _rr_calls_since "$calls" | grep -E -q "^(kill|window close) " && { echo 'more than a terminal was closed'; _rr_calls_since "$calls"; _rr_down; return 1; }
    if [ -z "$keep" ]; then
      assert_eq "$(_rr_topology "$session" | grep "^$window ")" "$wl $owner $block" || { echo "$out"; _rr_down; return 1; }
      assert_eq "$(_rr_calls_since "$calls" | grep '^block close ')" "block close -s $session -w $window $oldblock" || { _rr_down; return 1; }
      ! grep -q 'left open' <<<"$out" || { echo "$out"; _rr_down; return 1; }
    else
      assert_eq "$(_rr_topology "$session" | grep "^$window ")" "$wl $oldblock $owner $block" || { _rr_down; return 1; }
      _rr_block_alive "$oldblock" || { echo "a $keep shell was ended"; _rr_down; return 1; }
      ! _rr_calls_since "$calls" | grep -q '^block close ' || { _rr_calls_since "$calls"; _rr_down; return 1; }
      case "$keep" in
        busy) assert_contains "$out" "Rex: the old terminal $oldblock of widget-orch in session $session was left open: it runs a program (vim)" || { _rr_down; return 1; } ;;
        bgjob) assert_contains "$out" "Rex: the old terminal $oldblock of widget-orch in session $session was left open: its shell runs a background job" || { _rr_down; return 1; } ;;
      esac
    fi
    _rr_down
  done
}

# Only a session that is gone gets a new one, and that is said.
test_rex_restart_with_its_session_gone_opens_a_new_one_and_says_so() {
  _rr_setup
  local out session
  out="$(cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  session="$(_rr_field widget-orch .rex_session)"
  "$CEL_REX_BIN" kill "$session"
  local i; for ((i = 0; i < 50; i++)); do _rex_live "$CEL_REX_STATE/widget-orch.json" || break; sleep 0.1; done
  out="$( (unset CEL_SESSION_BACKEND; cd "$RT/ws" && cmd_run solo --product widget --restart --fresh --session-backend rex --dry-run) 2>&1)" || { echo "$out"; _rr_down; return 1; }
  assert_contains "$out" "(Rex session $session of widget-orch is gone: it opens in a new session)" || { _rr_down; return 1; }
  assert_contains "$out" 'rex new widget --window widget-orch --cwd ' || { _rr_down; return 1; }
  out="$( (unset CEL_SESSION_BACKEND; cd "$RT/ws" && cmd_run solo --product widget --restart --fresh --session-backend rex) 2>&1)" || { echo "$out"; _rr_down; return 1; }
  assert_contains "$out" "session $session of widget-orch is gone - widget-orch opens in a new session" || { _rr_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo "$out"; _rr_down; return 1; }
  [ "$(_rr_field widget-orch .rex_session)" != "$session" ] || { echo 'not a new session'; _rr_down; return 1; }
  assert_eq "$(_rr_field widget-orch '.rex_reap // "-"')" - || { _rr_down; return 1; }
  grep -q '^new widget --window widget-orch ' "$FAKE_REX_DIR/calls" || { _rr_down; return 1; }
  _rr_down
}

# A RELAUNCH THAT FAILS IN PLACE CLOSES ONLY ITS OWN TERMINAL. Before its old
# terminal closes (its runtime never started), the agent keeps running and
# that is said; after (its runtime died before its settle), its own new
# terminal is reaped - never the session, which still holds the reviewers.
test_rex_restart_in_place_that_fails_closes_only_its_own_terminal() {
  _rr_setup
  local out rc=0 old session window oldblock before
  out="$(cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rr_idle widget-orch || { _rr_down; return 1; }
  old="$(_rr_field widget-orch .pid)"; session="$(_rr_field widget-orch .rex_session)"
  window="$(_rr_field widget-orch .rex_window)"; oldblock="$(_rr_field widget-orch .rex_block)"
  _rr_guests "$session" 2 || { _rr_down; return 1; }
  before="$(_rr_topology "$session")"
  printf nostart > "$FAKE_REX_DIR/sabotage"
  out="$( (unset CEL_SESSION_BACKEND; cd "$RT/ws" && cmd_run solo --product widget --restart --fresh) 2>&1)" || rc=$?
  rm -f "$FAKE_REX_DIR/sabotage"
  [ "$rc" != 0 ] || { echo "a relaunch that never started reported success: $out"; _rr_down; return 1; }
  assert_contains "$out" 'opened but has not started its runtime' || { _rr_down; return 1; }
  assert_contains "$out" "widget-orch was NOT stopped and still runs in rex/$session/$oldblock" || { _rr_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo 'the running agent was stopped'; _rr_down; return 1; }
  assert_eq "$(_rr_field widget-orch .pid)" "$old" || { _rr_down; return 1; }
  assert_eq "$(_rr_topology "$session")" "$before" || { _rr_down; return 1; }
  [ ! -e "$CEL_REX_STATE/widget-orch.json.pending" ] && [ ! -e "$CEL_REX_STATE/widget-orch.json.replacing" ] \
    || { echo 'launch markers left behind'; _rr_down; return 1; }
  ! compgen -G "$CEL_REX_STATE/.launch.*" >/dev/null || { echo 'the private launch script was left behind'; _rr_down; return 1; }
  # Its runtime dies after the launch: the reap closes its new terminal alone.
  : > "$RT/die"; rc=0
  out="$( (unset CEL_SESSION_BACKEND; cd "$RT/ws" && cmd_run solo --product widget --restart --fresh) 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a relaunch that died reported success: $out"; _rr_down; return 1; }
  assert_contains "$out" 'its Rex terminal was closed and nothing of widget-orch is running' || { _rr_down; return 1; }
  assert_contains "$out" 'Bring it back with: cel agent start solo --product widget --workspace alpha --session-backend rex' || { _rr_down; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 1 || { _rr_down; return 1; }
  assert_eq "$(_rr_topology "$session")" "$(grep -v "^$window " <<<"$before")" || { _rr_down; return 1; }
  grep -E -q "^(kill|window close) " "$FAKE_REX_DIR/calls" && { echo 'more than its own terminal was closed'; cat "$FAKE_REX_DIR/calls"; _rr_down; return 1; }
  [ ! -e "$CEL_REX_STATE/widget-orch.json" ] || { echo 'the dead receipt was left'; _rr_down; return 1; }
  _rr_down
}

test_rex_core_restart_whose_terminal_never_starts_leaves_it_running() {
  _rr_setup
  local out rc=0 old
  out="$(cmd_run core --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rr_idle core || { _rr_down; return 1; }
  old="$(_rr_field core .pid)"
  printf nostart > "$FAKE_REX_DIR/sabotage"
  out="$( (unset CEL_SESSION_BACKEND; cmd_run core --restart --fresh) 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a relaunch that never started reported success: $out"; _rr_down; return 1; }
  assert_contains "$out" 'opened but has not started its runtime'
  assert_contains "$out" 'it was closed - core was NOT stopped and still runs in rex/'
  assert_eq "$(_rr_terminals)" 1
  assert_eq "$(_rr_field core .pid)" "$old"
  [ ! -e "$CEL_REX_STATE/core.json.pending" ] || { echo 'launch markers left behind'; _rr_down; return 1; }
  # The terminal never ran its one-shot script, which deletes itself only when
  # run: the abandon removes it.
  ! compgen -G "$CEL_REX_STATE/.launch.*" >/dev/null || { echo 'the private launch script was left behind'; _rr_down; return 1; }
  # Nothing is left to refuse the next restart.
  rm -f "$FAKE_REX_DIR/sabotage"
  out="$( (unset CEL_SESSION_BACKEND; cmd_run core --restart --fresh) 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rex_live "$CEL_REX_STATE/core.json" || { echo 'core did not come back'; _rr_down; return 1; }
  [ "$(_rr_field core .pid)" != "$old" ] || { echo 'core was not relaunched'; _rr_down; return 1; }
  _rr_down
}

# A WEDGED REX CANNOT STRETCH THE ABANDON. Every Rex call there is bounded by
# the abandon's own deadline (CEL_REX_ABANDON_POLLS x 0.2s), so a server or
# client that never answers ends the wait on time: the terminal is reported
# as not closed and the pending markers stay, refusing a blind retry.
test_rex_abandon_with_a_wedged_rex_ends_on_its_deadline() {
  _rr_setup
  local out rc=0 started took
  out="$(cmd_run core --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rr_idle core || { _rr_down; return 1; }
  printf wedged > "$FAKE_REX_DIR/sabotage"
  started="$SECONDS"
  out="$( (unset CEL_SESSION_BACKEND; export CEL_REX_ABANDON_POLLS=5; cmd_run core --restart --fresh) 2>&1)" || rc=$?
  took=$((SECONDS - started))
  rm -f "$FAKE_REX_DIR/wedge"
  [ "$rc" != 0 ] || { echo "a relaunch that never started reported success: $out"; _rr_down; return 1; }
  # 5s waiting for the runtime's pid, then at most 1s of bounded Rex calls.
  [ "$took" -le 9 ] || { echo "the abandon waited ${took}s on a wedged Rex: $out"; _rr_down; return 1; }
  assert_contains "$out" 'opened but has not started its runtime'
  assert_contains "$out" 'could not be closed'
  assert_contains "$out" 'core was NOT stopped'
  [ -e "$CEL_REX_STATE/core.json.pending" ] || { echo 'the pending marker of an unclosed terminal was removed'; _rr_down; return 1; }
  [ -e "$CEL_REX_STATE/core.json" ] || { echo 'the running agent lost its receipt'; _rr_down; return 1; }
  _rr_down
}

test_rex_lane_restart_whose_runtime_died_at_birth_leaves_the_lane_running() {
  _rr_setup
  local out rc=0
  out="$(cd "$RT/ws" && cmd_run solo --product widget --lane ui --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rr_idle widget-ui || { ls "$CEL_REX_STATE"; _rr_down; return 1; }
  printf deadpid > "$FAKE_REX_DIR/sabotage"
  out="$( (unset CEL_SESSION_BACKEND; cd "$RT/ws" && cmd_run solo --product widget --lane ui --restart --fresh) 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a relaunch that died at birth reported success: $out"; _rr_down; return 1; }
  assert_contains "$out" 'exited during startup'
  assert_contains "$out" 'widget-ui was NOT stopped and still runs in rex/'
  _rex_live "$CEL_REX_STATE/widget-ui.json" || { echo 'the lane was stopped'; _rr_down; return 1; }
  assert_eq "$(_rr_terminals)" 1
  _rr_down
}

test_rex_restart_recovery_line_without_a_recorded_relaunch_is_a_hand_restart() {
  local out
  out="$(_REX_RELAUNCH='' product=widget lane=ui solo_forced=1 wsdir=/nonexistent/alpha; ws_name() { printf alpha; }
    _run_restart_back orchestrator widget-ui)"
  assert_eq "$out" 'No relaunch line was recorded for widget-ui: restart it by hand with cel agent start solo --product widget --lane ui --workspace alpha --session-backend rex, adding the profile/model it ran on'
  out="$(_REX_RELAUNCH='' product=widget wsdir=/nonexistent/alpha; ws_name() { printf alpha; }
    _run_restart_back orchestrator widget-orch)"
  assert_eq "$out" 'No relaunch line was recorded for widget-orch: restart it by hand with cel agent start orchestrator --product widget --workspace alpha --session-backend rex, adding the profile/model it ran on'
  # An orchestrator's line always names a product; one this launch could not
  # determine is said so, never silently left out.
  out="$(_REX_RELAUNCH='' product='' wsdir=/nonexistent/alpha; ws_name() { printf alpha; }
    _run_restart_back orchestrator widget-orch)"
  assert_eq "$out" 'No relaunch line was recorded for widget-orch, and its product could not be determined: restart it by hand with cel agent start orchestrator --product <product> --workspace alpha --session-backend rex, naming its product and adding the profile/model it ran on'
  out="$(_REX_RELAUNCH=''; _run_restart_back core core)"
  assert_contains "$out" 'restart it by hand with cel agent start core --session-backend rex'
  out="$(_REX_RELAUNCH='["run","core","--session-backend","rex"]'; _run_restart_back core core)"
  assert_eq "$out" 'Bring it back with: cel agent start core --session-backend rex'
}

# A DEAD RUNTIME SHIM IS REFUSED BEFORE ANYTHING MOVES. The runtime's bin is a
# mise shim with no version behind it (its npm package under a node that is
# no longer active): `command -v` finds it, and it dies at exec. A --restart
# that found out only after stopping the agent closed its terminal and left a
# dead relaunch behind. It is refused first: the live agent keeps running in
# its terminal, Rex is asked to close and open nothing, and a new launch
# opens no session.
_rr_dead_shim() { # the runtime's bin becomes a dead mise shim
  mkdir -p "$RT/mise"
  cat > "$RT/mise/mise" <<'SH'
#!/bin/bash
n="${0##*/}"
if [ "$n" != mise ]; then echo "mise ERROR No version is set for shim: $n" >&2; exit 1; fi
[ "${1:-}" = which ] && { echo "mise ERROR $2 is a mise bin however it is not currently active." >&2; exit 1; }
exit 2
SH
  chmod +x "$RT/mise/mise"
  ln -sfn "$RT/mise/mise" "$RT/bin/runtime"
}

test_rex_restart_with_a_dead_runtime_shim_stops_nothing() {
  _rr_setup
  local out rc=0 old calls
  out="$(cmd_run core --session-backend rex --fresh 2>&1)" || { echo "$out"; _rr_down; return 1; }
  _rr_idle core || { _rr_down; return 1; }
  old="$(jq -r .pid "$CEL_REX_STATE/core.json")"
  calls="$(wc -l < "$FAKE_REX_DIR/calls")"
  # the launch script has exec'd the runtime (it waits for its receipt first)
  local i; for ((i = 0; i < 100; i++)); do [ "$(cat "/proc/$old/comm" 2>/dev/null)" = sleep ] && break; sleep 0.1; done
  [ "$(cat "/proc/$old/comm" 2>/dev/null)" = sleep ] || { echo 'the runtime never started'; _rr_down; return 1; }
  _rr_dead_shim
  out="$( (unset CEL_SESSION_BACKEND; cmd_run core --restart --fresh) 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a restart onto a dead shim reported success: $out"; _rr_down; return 1; }
  assert_contains "$out" "omp cannot start" || { _rr_down; return 1; }
  assert_contains "$out" "No version is set for shim: runtime" || { _rr_down; return 1; }
  assert_contains "$out" "Nothing was stopped, claimed or launched" || { _rr_down; return 1; }
  assert_contains "$out" "cel setup --agents omp" || { _rr_down; return 1; }
  _rex_live "$CEL_REX_STATE/core.json" || { echo 'the live agent was stopped'; _rr_down; return 1; }
  assert_eq "$(jq -r .pid "$CEL_REX_STATE/core.json")" "$old" || { _rr_down; return 1; }
  # Rex was not asked anything: no terminal closed, no session opened
  assert_eq "$(wc -l < "$FAKE_REX_DIR/calls")" "$calls" || { tail -n +"$((calls + 1))" "$FAKE_REX_DIR/calls"; _rr_down; return 1; }
  assert_eq "$(_rr_terminals)" 1 || { _rr_down; return 1; }
  _rr_down
}

test_rex_launch_with_a_dead_runtime_shim_opens_no_session() {
  _rr_setup
  _rr_dead_shim
  local out rc=0
  out="$(cd "$RT/ws" && cmd_run solo --product widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo "a launch onto a dead shim reported success: $out"; _rr_down; return 1; }
  assert_contains "$out" "No version is set for shim: runtime" || { _rr_down; return 1; }
  [ ! -s "$FAKE_REX_DIR/calls" ] || { echo "Rex was called:"; cat "$FAKE_REX_DIR/calls"; _rr_down; return 1; }
  ! compgen -G "$CEL_REX_STATE/*.json*" >/dev/null || { echo 'launch markers left behind'; ls "$CEL_REX_STATE"; _rr_down; return 1; }
  _rr_down
}

# The first claim of a session finds no claim file: that is said nothing
# about (it read as a missing session-claims directory on every launch).
test_first_session_claim_prints_nothing() {
  local t err rc=0
  t="$(mktemp -d)"
  err="$( (export CEL_ORCH_SESSIONS="$t/state/orch-sessions.json"; _run_session_claim /x/session.jsonl rex/s/b && _run_session_release /x/session.jsonl "$_RUN_SESSION_CLAIM_TOKEN") 2>&1 >/dev/null)" || rc=$?
  assert_eq "$rc" 0 || { rm -rf "$t"; return 1; }
  assert_eq "$err" "" || { rm -rf "$t"; return 1; }
  err="$( (export CEL_ORCH_SESSIONS="$t/state/orch-sessions.json"; _run_session_release /x/other.jsonl tok) 2>&1 >/dev/null)"
  assert_eq "$err" "" || { rm -rf "$t"; return 1; }
  rm -rf "$t"
}
