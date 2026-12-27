# shellcheck shell=bash
# AN AGENT IN A SANDBOX, FROM `cel agent start` (docs/sandboxes.md "Agents"): the
# product agent's runtime runs in a `fake` sandbox, a stand-in Rex opens its
# window (which runs `cel sandbox attach`), and a stand-in tmux plays the
# sandbox's terminal multiplexer. Docker is kept out of reach.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

source "$CEL_ROOT/tests/lib/sandbox-agent.sh"

_srun() { (cd "$RT/ws" && cmd_run orchestrator --repo widget --sandbox fake --sandbox-models m1 "$@" 2>&1); }

test_sandbox_run_starts_the_agent_in_a_sandbox_behind_a_rex_window() {
  _srun_setup || return 1
  local out id rec root
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  assert_contains "$out" "Sandbox: $id (fake)" || { _srun_down; return 1; }
  rec="$CEL_REX_STATE/widget-orch.json"
  assert_eq "$(jq -r .sandbox "$rec")" "$id" || { _srun_down; return 1; }
  # The window is `cel sandbox attach`, which sits in the agent's tmux session.
  _until "grep -q '^attach-session -t agent' '$TMUX_FAKE_DIR/tmux.log'" || { _srun_down; return 1; }
  # Its window holds as `window`: an open window is recorded, and is not use.
  "$CEL_ROOT/bin/cel" sandbox status "$id" | jq -e '(.life.holds // []) | any(.kind == "window")' >/dev/null \
    || { echo "the window holds nothing as window:"; "$CEL_ROOT/bin/cel" sandbox status "$id" | jq -c .life; _srun_down; return 1; }
  root="$RT/fake/fake-$id/root/cel"
  # cel-agent is its `cel`; the checkout is there on its branch; the token is the runtime's alone.
  cmp -s "$root/bin/cel" "$XDG_DATA_HOME/cel/bin/current/cel-agent" || { echo "bin/cel is not the host's cel-agent"; _srun_down; return 1; }
  assert_eq "$(git -C "$root/work" branch --show-current) $(cat "$root/work/README")" "main one" || { _srun_down; return 1; }
  assert_eq "$(stat -c %a "$root/state/model.env")" 600 || { _srun_down; return 1; }
  grep -q '^ANTHROPIC_AUTH_TOKEN=celsbx_' "$root/state/model.env" || { echo "no capped token"; _srun_down; return 1; }
  "$CEL_ROOT/bin/cel" sandbox status "$id" \
    | jq -e '.agent == "widget-orch" and .owner == "widget-orch" and .workspace == "alpha" and .caps.models == ["m1"]' >/dev/null \
    || { echo "receipt:"; "$CEL_ROOT/bin/cel" sandbox status "$id"; _srun_down; return 1; }
  # The runtime runs inside, in the checkout, as the agent, through the tunnel.
  _until "[ -s '$TMUX_FAKE_DIR/observed' ]" || { _srun_down; return 1; }
  assert_eq "$(cat "$TMUX_FAKE_DIR/observed")" "$(printf 'solo\nwidget-orch\n%s\nhttp://127.0.0.1:8318' "$root/work")" || { _srun_down; return 1; }
  # Its role file came in with it: the argument names the sandbox's copy.
  grep -q -- '--append-system-prompt' "$TMUX_FAKE_DIR/args" || { _srun_down; return 1; }
  assert_contains "$(cat "$TMUX_FAKE_DIR/args")" "$root/state/args/" || { _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_reconnect_reuses_the_sandbox_and_never_makes_a_second() {
  _srun_setup || return 1
  local out id rec pid
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  # While its window is up, a second start is refused, not doubled.
  out="$(_srun)" && { echo "a second launch was admitted"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  # The window goes (a dropped client, a Rex restart): the same line reconnects.
  pid="$(jq -r .pid "$rec")"; kill "$pid"
  _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "Sandbox: $id (fake)" || { _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { echo "a second sandbox was made"; _srun_down; return 1; }
  assert_eq "$(jq -r .sandbox "$rec")" "$id" || { _srun_down; return 1; }
  assert_eq "$(grep -c '^new-session' "$TMUX_FAKE_DIR/tmux.log")" 1 || { echo "the running agent was started again"; _srun_down; return 1; }
  # The sandbox stopped meanwhile and its agent ended: resumed, the agent started again, still one sandbox.
  pid="$(jq -r .pid "$rec")"; kill "$pid"
  _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  "$CEL_ROOT/bin/cel" sandbox stop "$id" >/dev/null || { _srun_down; return 1; }
  rm -f "$TMUX_FAKE_DIR/agent"
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .state)" running || { _srun_down; return 1; }
  assert_eq "$(grep -c '^new-session' "$TMUX_FAKE_DIR/tmux.log")" 2 || { _srun_down; return 1; }
  # Its Rex relaunch line says --sandbox, so a restore reconnects too.
  jq -e '.relaunch | index("--sandbox") != null' "$rec" >/dev/null || { echo "the relaunch line lost --sandbox"; _srun_down; return 1; }
  _srun_down
}

# A RESTORE OR A RETRY OF A LANE'S RECORDED LINE NEVER RESUMES ITS SANDBOX: the
# line says --sandbox, and `cel agent start --sandbox` resumes a stopped one. Mail
# to the agent, or a person's attach, resumes it (docs/sandboxes.md).
test_sandbox_run_a_restore_leaves_a_lane_whose_sandbox_is_stopped_stopped() {
  _srun_setup || return 1
  local out id rec pid start
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  pid="$(jq -r .pid "$rec")"; start="$(jq -r .pid_start "$rec")"
  # The runtime reported its native session and it is saved: the line would resume that conversation.
  jq '.agent_session = {value: "sess-restore"}' "$rec" >"$rec.t" && mv -f "$rec.t" "$rec"
  _run_sessions_record "$(jq -r .cwd "$rec")" sess-restore omp
  [[ "$(_rex_resume_veto "$rec")" != *"is stopped"* ]] || { echo "a running sandbox is said to be stopped"; _srun_down; return 1; }
  # Its window ends, and the sandbox stops (idle, or by its owner).
  kill "$pid"
  _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  "$CEL_ROOT/bin/cel" sandbox stop "$id" >/dev/null || { _srun_down; return 1; }
  # The restore's own decision on the launch: held, and it says why - it is not relaunched.
  out="$(_rex_resume_check widget-orch "$pid" "$start")"
  assert_contains "$out" "held" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "sandbox $id is stopped" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .state)" stopped || { _srun_down; return 1; }
  _srun_down
}

# THE STATUS READ FAILS CLOSED: a sandbox whose state cannot be read is held,
# with its own wording (not "is stopped"). The fake provider's injected status
# failure leaves the sandbox running; a relaunch must not go on for want of an answer.
test_sandbox_run_a_sandbox_whose_status_fails_is_held_with_its_own_wording() {
  _srun_setup || return 1
  local out id rec pid start
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  pid="$(jq -r .pid "$rec")"; start="$(jq -r .pid_start "$rec")"
  jq '.agent_session = {value: "sess-restore"}' "$rec" >"$rec.t" && mv -f "$rec.t" "$rec"
  _run_sessions_record "$(jq -r .cwd "$rec")" sess-restore omp
  kill "$pid"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  out="$(export CEL_SANDBOX_FAKE_FAIL=status; _rex_resume_check widget-orch "$pid" "$start")"
  assert_contains "$out" "held" || { echo "relaunch not held: [$out]"; _srun_down; return 1; }
  assert_contains "$out" "its sandbox $id's state could not be read" || { echo "$out"; _srun_down; return 1; }
  [[ "$out" != *"is stopped"* ]] || { echo "said stopped: $out"; _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .provider_state)" running || { _srun_down; return 1; }
  _srun_down
}

# A STATUS READ THAT NEVER ANSWERS IS HELD WITHIN ITS BOUND (CEL_REX_SANDBOX_STATUS_SECS,
# 1 here). The provider's read of the sandbox is a pipe nothing writes until three
# seconds on: an unbounded check waits for it and then relaunches. The writer is
# itself bounded, so a check that does not stop waiting still ends the test.
test_sandbox_run_a_sandbox_whose_status_hangs_is_held_within_the_bound() {
  _srun_setup || return 1
  local out id rec pid start m
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  pid="$(jq -r .pid "$rec")"; start="$(jq -r .pid_start "$rec")"
  jq '.agent_session = {value: "sess-restore"}' "$rec" >"$rec.t" && mv -f "$rec.t" "$rec"
  _run_sessions_record "$(jq -r .cwd "$rec")" sess-restore omp
  kill "$pid"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  m="$RT/fake/fake-$id/meta.json"
  rm -f "$m" && mkfifo "$m" || { _srun_down; return 1; }
  ( sleep 3; /usr/bin/timeout -k 1 10 /bin/sh -c 'printf "{}" > "$1"' _ "$m" ) >/dev/null 2>&1 &
  out="$(export CEL_REX_SANDBOX_STATUS_SECS=1; _rex_resume_check widget-orch "$pid" "$start")"
  assert_contains "$out" "held" || { echo "relaunch not held: [$out]"; _srun_down; return 1; }
  assert_contains "$out" "did not answer within 1s" || { echo "$out"; _srun_down; return 1; }
  _srun_down
}

# A RUNNING SANDBOX IS NOT HELD: its status answers running, and the same
# relaunch goes on (no held row).
test_sandbox_run_a_running_sandbox_is_not_held_by_its_status_read() {
  _srun_setup || return 1
  local out id rec pid start
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  pid="$(jq -r .pid "$rec")"; start="$(jq -r .pid_start "$rec")"
  jq '.agent_session = {value: "sess-restore"}' "$rec" >"$rec.t" && mv -f "$rec.t" "$rec"
  _run_sessions_record "$(jq -r .cwd "$rec")" sess-restore omp
  kill "$pid"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .provider_state)" running || { _srun_down; return 1; }
  out="$(_rex_resume_check widget-orch "$pid" "$start")"
  assert_eq "$out" "" || { echo "a running sandbox was held: [$out]"; _srun_down; return 1; }
  _srun_down
}

# THE MEMORY RESTART NEVER RESUMES A STOPPED SANDBOX: a live agent whose
# sandbox is stopped is refused in one row, and its recorded line does not run.
# Its window's liveness is taken as given: a stopped sandbox ends its window at
# its own pace, and the sandbox check is what is under test.
test_sandbox_run_the_memory_restart_refuses_a_stopped_sandbox_and_runs_nothing() {
  _srun_setup || return 1
  local out id rec m
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  jq -e '(.pane_id // "") != ""' "$rec" >/dev/null || { echo "its receipt names no terminal"; _srun_down; return 1; }
  m="$RT/fake/fake-$id/meta.json"
  jq '.state = "stopped"' "$m" >"$m.t" && mv "$m.t" "$m"
  out="$(_rex_live() { return 0; }; _rex_restart_recorded() { echo LINE-RAN; }; rex_memory_restart widget-orch)"
  assert_eq "${out%%$'\t'*}" refused || { echo "not refused: [$out]"; _srun_down; return 1; }
  assert_contains "$out" "its sandbox $id is stopped" || { echo "$out"; _srun_down; return 1; }
  [[ "$out" != *LINE-RAN* ]] || { echo "the recorded line ran: $out"; _srun_down; return 1; }
  ! grep -q '^resume ' "$RT/fake/calls.log" || { echo "the sandbox was resumed"; _srun_down; return 1; }
  _srun_down
}

# THE MEMORY RESTART REFUSES WHAT IT CANNOT READ: the same refusal when the
# sandbox's state cannot be read, with that wording and no relaunch.
test_sandbox_run_the_memory_restart_refuses_a_sandbox_whose_state_cannot_be_read() {
  _srun_setup || return 1
  local out id rec
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  out="$(export CEL_SANDBOX_FAKE_FAIL=status; _rex_live() { return 0; }; _rex_restart_recorded() { echo LINE-RAN; }; rex_memory_restart widget-orch)"
  assert_eq "${out%%$'\t'*}" refused || { echo "not refused: [$out]"; _srun_down; return 1; }
  assert_contains "$out" "its sandbox $id's state could not be read" || { echo "$out"; _srun_down; return 1; }
  [[ "$out" != *LINE-RAN* ]] || { echo "the recorded line ran: $out"; _srun_down; return 1; }
  _srun_down
}

# A RUNNING SANDBOX'S LINE IS RUN BY THE MEMORY RESTART: nothing holds it.
test_sandbox_run_the_memory_restart_runs_the_line_of_a_running_sandbox() {
  _srun_setup || return 1
  local out
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  out="$(_rex_restart_recorded() { echo LINE-RAN; }; rex_memory_restart widget-orch)"
  assert_eq "$out" LINE-RAN || { echo "$out"; _srun_down; return 1; }
  _srun_down
}

# THE STANDING WINDOW WAITS WHEN ITS SANDBOX STOPS, AND IS ATTACHED AGAIN WHEN
# IT RUNS - THE WINDOW NEVER RESUMES IT: the attach ends (its process ends, as a
# provider's stop ends it), the window stays up and waits on the receipt, the
# lane stays on the agent list while it waits, and the owner's resume brings it back.
# The attach a window runs is its terminal's stand-in (the fake tmux's `sleep 300`), below it in the tree.
_win_attach_pids() { # <window pid> -> the pids of the attach, wherever the window's launch put it
  local c
  for c in $(ps -o pid= --ppid "$1"); do
    ps -o args= -p "$c" | grep -qx 'sleep 300' && echo "$c"
    _win_attach_pids "$c"
  done
}
_win_stop() { # <window pid>: its attach ends, then the window itself
  local p
  for p in $(_win_attach_pids "$1"); do kill "$p" 2>/dev/null; done
  kill "$1" 2>/dev/null
}
test_sandbox_run_a_standing_window_waits_while_its_sandbox_is_stopped_and_attaches_again() {
  export CEL_SANDBOX_WINDOW_POLL_SECS=1 CEL_SANDBOX_WINDOW_RETRY_MAX_SECS=2
  _srun_setup || return 1
  local out id rec pid n p
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  pid="$(jq -r .pid "$rec")"
  _until "grep -q '^attach-session' '$TMUX_FAKE_DIR/tmux.log'" || { _srun_down; return 1; }
  n="$(grep -c '^attach-session' "$TMUX_FAKE_DIR/tmux.log")"
  "$CEL_ROOT/bin/cel" sandbox stop "$id" >/dev/null || { _srun_down; return 1; }
  # The attach ends with its sandbox's stop.
  for p in $(_win_attach_pids "$pid"); do kill "$p"; done
  sleep 3
  _rex_live "$rec" || { echo "the window ended with its sandbox's stop"; _srun_down; return 1; }
  assert_eq "$(grep -c '^attach-session' "$TMUX_FAKE_DIR/tmux.log")" "$n" || { echo "the window attached to a stopped sandbox"; _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .state)" stopped || { _srun_down; return 1; }
  ! grep -q '^resume ' "$RT/fake/calls.log" || { echo "the window resumed its sandbox"; _srun_down; return 1; }
  # The lane is still on the agent list while its window waits.
  rex_agent_list | jq -e '[.result.agents[].name] | index("widget-orch") != null' >/dev/null \
    || { echo "the lane left the agent list while its window waits"; _srun_down; return 1; }
  "$CEL_ROOT/bin/cel" sandbox resume "$id" >/dev/null || { _srun_down; return 1; }
  _until "[ \$(grep -c '^attach-session' '$TMUX_FAKE_DIR/tmux.log') -gt $n ]" || { echo "the window did not attach again"; _srun_down; return 1; }
  _rex_live "$rec" || { echo "the window is gone"; _srun_down; return 1; }
  assert_eq "$(grep -c '^resume ' "$RT/fake/calls.log")" 1 || { echo "the window resumed its sandbox"; _srun_down; return 1; }
  _srun_down
}

# AN ATTACH THAT ENDS WHILE ITS SANDBOX RUNS (a dropped connection) IS ATTACHED
# AGAIN, AFTER A BOUNDED WAIT, AND THE WINDOW STAYS.
test_sandbox_run_a_standing_window_attaches_again_when_its_attach_drops_while_running() {
  export CEL_SANDBOX_WINDOW_POLL_SECS=1 CEL_SANDBOX_WINDOW_RETRY_MAX_SECS=2
  _srun_setup || return 1
  local out rec pid n p
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  rec="$CEL_REX_STATE/widget-orch.json"
  pid="$(jq -r .pid "$rec")"
  _until "grep -q '^attach-session' '$TMUX_FAKE_DIR/tmux.log'" || { _srun_down; return 1; }
  n="$(grep -c '^attach-session' "$TMUX_FAKE_DIR/tmux.log")"
  for p in $(_win_attach_pids "$pid"); do kill "$p"; done
  _until "[ \$(grep -c '^attach-session' '$TMUX_FAKE_DIR/tmux.log') -gt $n ]" || { echo "the window did not attach again"; _srun_down; return 1; }
  _rex_live "$rec" || { echo "the window ended"; _srun_down; return 1; }
  _srun_down
}

# A WINDOW WHOSE SANDBOX IS DESTROYED ENDS, WITH ITS LINE SAYING SO.
test_sandbox_run_a_standing_window_ends_when_its_sandbox_is_destroyed() {
  export CEL_SANDBOX_WINDOW_POLL_SECS=1 CEL_SANDBOX_WINDOW_RETRY_MAX_SECS=2
  _srun_setup || return 1
  local out id rec pid p
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  pid="$(jq -r .pid "$rec")"
  _until "grep -q '^attach-session' '$TMUX_FAKE_DIR/tmux.log'" || { _srun_down; return 1; }
  "$CEL_ROOT/bin/cel" sandbox destroy "$id" --discard >/dev/null 2>&1 || { echo "destroy failed"; _srun_down; return 1; }
  for p in $(_win_attach_pids "$pid"); do kill "$p"; done
  _until "! _rex_live '$rec'" || { echo "the window did not end with its destroyed sandbox"; _srun_down; return 1; }
  _srun_down
}

# TYPING IN THE WINDOW IS USE: bytes on its stdin stamp the sandbox's
# last_active_at (once per 30 seconds); an open window nobody types in is not.
test_sandbox_run_typing_in_a_standing_window_is_use_and_an_idle_one_is_not() {
  _srun_setup || return 1
  local out id before after wpid
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  # An open window with nothing typed in: no stamp.
  { sleep 60; } | "$CEL_ROOT/bin/cel" sandbox attach "$id" --window >/dev/null 2>&1 &
  wpid=$!
  sleep 2
  before="$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .last_active_at)"
  sleep 3
  after="$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .last_active_at)"
  _win_stop "$wpid"
  assert_eq "$after" "$before" || { echo "an untouched window counted as use"; _srun_down; return 1; }
  # Typed in: a stamp.
  { sleep 2; printf x; sleep 60; } | "$CEL_ROOT/bin/cel" sandbox attach "$id" --window >/dev/null 2>&1 &
  wpid=$!
  sleep 1
  before="$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .last_active_at)"
  sleep 4
  after="$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .last_active_at)"
  _win_stop "$wpid"
  [ "$after" -gt "$before" ] || { echo "typing did not count as use ($before -> $after)"; _srun_down; return 1; }
  _srun_down
}

# A WINDOW ON A PSEUDO-TERMINAL, AS UNDER REX: the host terminal is the one
# `script` makes, and the window runs in the foreground with that terminal as its
# stdin and stdout. The attach program is a stand-in that records its terminal
# size at start and on each WINCH ($RT/size.out, one line per read). A background
# step resizes the host terminal, signals the window with SIGWINCH, and ends it
# with SIGTERM. $RT/term says whether the host terminal's settings are what they
# were before the window ran (restored | changed).
_win_pty_run() { # <sandbox id>
  cat > "$RT/size.sh" <<SH
#!/bin/sh
trap 'stty size >> "$RT/size.out"' WINCH
stty size >> "$RT/size.out"
while [ ! -e "$RT/stop" ]; do sleep 0.2; done
SH
  cat > "$RT/run.sh" <<SH
#!/bin/sh
t=\$(tty)
stty rows 30 cols 100
before=\$(stty -g)
(
  i=0; while [ ! -s "$RT/size.out" ] && [ \$i -lt 50 ]; do sleep 0.2; i=\$((i + 1)); done
  stty -F "\$t" rows 40 cols 120
  sleep 1
  kill -WINCH "\$(cat "$RT/wpid")"
  sleep 2
  kill -TERM "\$(cat "$RT/wpid")"
) &
sh -c 'echo \$\$ > "$RT/wpid"; exec setsid "$CEL_ROOT/bin/cel" sandbox attach "$1" --window -- sh "$RT/size.sh"' 2>"$RT/err"
after=\$(stty -g)
if [ "\$before" = "\$after" ]; then echo restored > "$RT/term"; else echo changed > "$RT/term"; fi
touch "$RT/stop"
SH
  script -qfc "sh $RT/run.sh" /dev/null </dev/null >/dev/null 2>&1
}

# A HOST RESIZE REACHES THE ATTACH PROGRAM: the window sizes the sandbox's
# terminal before it signals the program, so the program reads the new size
# when it is told of the resize (not the old one, one resize behind).
test_sandbox_run_a_host_resize_reaches_the_attach_program_at_once() {
  _srun_setup || return 1
  local out id
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  _win_pty_run "$id"
  assert_eq "$(head -1 "$RT/size.out")" "30 100" || { cat "$RT/size.out"; _srun_down; return 1; }
  assert_eq "$(tail -1 "$RT/size.out")" "40 120" || { echo "the program was not told of the new size:"; cat "$RT/size.out"; _srun_down; return 1; }
  _srun_down
}

# A WINDOW KILLED MID-ATTACH RESTORES THE HOST TERMINAL: SIGTERM ends it with
# the owner's terminal as it was (SIGKILL cannot be caught, so it may not).
test_sandbox_run_a_window_ended_by_sigterm_mid_attach_restores_the_host_terminal() {
  _srun_setup || return 1
  local out id
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  _win_pty_run "$id"
  assert_eq "$(cat "$RT/term")" restored || { echo "the host terminal was left changed"; _srun_down; return 1; }
  _srun_down
}

# THE FIRST SECOND OF AN ATTACH IS NOT USE: the terminal's own queries and
# replies arrive as soon as tmux attaches, so keys in that second stamp nothing;
# keys after it do.
test_sandbox_run_keys_in_the_first_second_of_an_attach_are_not_use() {
  _srun_setup || return 1
  local out id base mid after wpid
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  sleep 1
  base="$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .last_active_at)"
  { printf x; sleep 3; printf y; sleep 60; } | "$CEL_ROOT/bin/cel" sandbox attach "$id" --window >/dev/null 2>&1 &
  wpid=$!
  sleep 2
  mid="$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .last_active_at)"
  assert_eq "$mid" "$base" || { echo "a key in the first second counted as use ($base -> $mid)"; _win_stop "$wpid"; _srun_down; return 1; }
  sleep 3
  after="$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .last_active_at)"
  _win_stop "$wpid"
  [ "$after" -gt "$mid" ] || { echo "a key after the first second did not count ($mid -> $after)"; _srun_down; return 1; }
  _srun_down
}

# A DESTROYED SANDBOX IS HELD WITH ITS OWN LINE: a restore does not relaunch it,
# and the line does not say its state could not be read or to mail it.
test_sandbox_run_a_destroyed_sandbox_is_held_with_its_own_line() {
  _srun_setup || return 1
  local out id rec pid start
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  pid="$(jq -r .pid "$rec")"; start="$(jq -r .pid_start "$rec")"
  jq '.agent_session = {value: "sess-restore"}' "$rec" >"$rec.t" && mv -f "$rec.t" "$rec"
  _run_sessions_record "$(jq -r .cwd "$rec")" sess-restore omp
  kill "$pid"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  "$CEL_ROOT/bin/cel" sandbox destroy "$id" --discard >/dev/null 2>&1 || { echo "destroy failed"; _srun_down; return 1; }
  out="$(_rex_resume_check widget-orch "$pid" "$start")"
  assert_contains "$out" "its sandbox $id is destroyed: a restore does not relaunch it" || { echo "$out"; _srun_down; return 1; }
  [[ "$out" != *"could not be read"* ]] || { echo "said it could not be read: $out"; _srun_down; return 1; }
  [[ "$out" != *"mail to"* ]] || { echo "told to mail it: $out"; _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_reconnect_raises_caps_never_lowers_them_and_keeps_the_token() {
  _srun_setup || return 1
  local out id rec sha
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  # An agent's caps: 100M tokens and 100k requests a day.
  "$CEL_ROOT/bin/cel" sandbox status "$id" | jq -e '.caps.max_tokens == 100000000 and .caps.max_requests == 100000 and .caps.window_secs == 86400' >/dev/null \
    || { "$CEL_ROOT/bin/cel" sandbox status "$id" | jq .caps; _srun_down; return 1; }
  sha="$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .token_sha256)"
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  out="$(_srun --sandbox-max-tokens 300000000)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "sandbox $id caps raised: max_tokens 100000000 -> 300000000" || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .caps.max_tokens)" 300000000 || { _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  out="$(_srun --sandbox-max-tokens 5 --sandbox-max-requests 3)" || { echo "$out"; _srun_down; return 1; }
  case "$out" in *"caps raised"*) echo "a lower line said it raised: $out"; _srun_down; return 1 ;; esac
  "$CEL_ROOT/bin/cel" sandbox status "$id" | jq -e '.caps.max_tokens == 300000000 and .caps.max_requests == 100000' >/dev/null \
    || { echo "a lower line lowered the caps"; _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .token_sha256)" "$sha" || { echo "the token changed"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_refuses_what_a_sandbox_agent_cannot_be() {
  _srun_setup || return 1
  local out rc
  rc=0; out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --sandbox fake 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _srun_down; return 1; }
  assert_contains "$out" "--sandbox-models" || { _srun_down; return 1; }
  rc=0; out="$(cd "$RT/ws" && cmd_run reviewer --repo widget --pr 1 --sandbox fake --sandbox-models m1 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _srun_down; return 1; }
  assert_contains "$out" "only a product's agent runs in a sandbox" || { _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { _srun_down; return 1; }
  _srun_down
}

# What a host launch would use goes in with it: a runtime config, the
# workspace's skills folder (its links followed), a --flag=path value; each
# copy is logged and the arguments name the sandbox's copies.
test_sandbox_run_carries_in_the_files_and_folders_a_host_launch_uses() {
  _srun_setup || return 1
  local id root
  printf '{"mcp":"host"}\n' >"$RT/mcp.json"
  mkdir -p "$RT/ws/.cel/skills/skills/demo" "$RT/vendored"
  printf 'the demo skill\n' >"$RT/vendored/SKILL.md"
  ln -s "$RT/vendored/SKILL.md" "$RT/ws/.cel/skills/skills/demo/SKILL.md"
  id="$(cd "$RT/ws" && _run_sandbox_up fake widget-orch alpha widget-orch "$RT/ws/repos/widget" "" omp solo m1 10 10 10 \
    --mcp-config "$RT/mcp.json" --add-dir "$RT/ws/.cel/skills" "--settings=$RT/mcp.json" 2>"$RT/err")" \
    || { cat "$RT/err"; _srun_down; return 1; }
  root="$RT/fake/fake-$id/root/cel"
  cmp -s "$root/state/args/1-mcp.json" "$RT/mcp.json" || { echo "the config did not go in"; _srun_down; return 1; }
  assert_eq "$(cat "$root/state/args/3-skills/skills/demo/SKILL.md")" "the demo skill" || { _srun_down; return 1; }
  [ ! -L "$root/state/args/3-skills/skills/demo/SKILL.md" ] || { echo "a host link went in, not its file"; _srun_down; return 1; }
  cmp -s "$root/state/args/4-mcp.json" "$RT/mcp.json" || { _srun_down; return 1; }
  assert_contains "$(cat "$root/state/launch.sh")" '--add-dir "$CEL_ROOT"/state/args/3-skills' || { _srun_down; return 1; }
  assert_contains "$(cat "$root/state/launch.sh")" '--settings="$CEL_ROOT"/state/args/4-mcp.json' || { cat "$root/state/launch.sh"; _srun_down; return 1; }
  # an omp runtime starts with its built-in `timeout` off, as on the host
  grep -qx 'export PI_DISABLE_TIMEOUT_BUILTIN=1' "$root/state/launch.sh" || { cat "$root/state/launch.sh"; _srun_down; return 1; }
  assert_contains "$(cat "$RT/err")" "copied $RT/ws/.cel/skills into sandbox $id" || { _srun_down; return 1; }
  assert_eq "$(grep -c '^  cel agent start --sandbox: copied ' "$RT/err")" 3 || { cat "$RT/err"; _srun_down; return 1; }
  _srun_down
}

# Keys stay on the host: an argument naming any credential store - the
# gateway key, a workspace's env.local, an agent runtime's login, a cloud or
# registry login, a package registry token - or a folder that holds or leads
# to one refuses the launch before anything is made. Anything else goes in.
test_sandbox_run_refuses_only_what_would_carry_the_hosts_keys() {
  _srun_setup || return 1
  local out rc a h="$RT/home" f
  mkdir -p "$XDG_DATA_HOME/cel/gateway" "$RT/leaky"
  printf 'gw-secret\n' >"$XDG_DATA_HOME/cel/gateway/api-key"
  printf 'LINEAR_API_KEY=x\n' >"$RT/ws/env.local"
  ln -s "$XDG_DATA_HOME/cel/gateway/api-key" "$RT/leaky/key"
  # A home of the test's own, with one secret in each store.
  for f in .claude/.credentials.json .claude/settings.json .pi/agent/auth.json .codex/auth.json .aws/credentials \
    .config/gcloud/credentials.db .docker/config.json .config/op/config .kube/config .npmrc .pypirc; do
    mkdir -p "$h/$(dirname "$f")" && printf 'secret\n' >"$h/$f"
  done
  for a in "--settings=$XDG_DATA_HOME/cel/gateway/api-key" "$RT/ws/env.local" "$RT/leaky" \
    "$h/.claude/.credentials.json" "--auth=$h/.pi/agent/auth.json" "$h/.codex" "$h/.aws/credentials" \
    "$h/.config/gcloud" "$h/.docker" "$h/.config/op/config" "$h/.kube/config" "$h/.npmrc" "--rc=$h/.pypirc"; do
    rc=0; out="$(cd "$RT/ws" && HOME="$h" _run_sandbox_up fake widget-orch alpha widget-orch "$RT/ws/repos/widget" "" omp solo m1 10 10 10 \
      --add-dir "$a" 2>&1)" || rc=$?
    assert_eq "$rc" 1 || { echo "$a was let in"; rm -rf "$XDG_DATA_HOME/cel/gateway"; _srun_down; return 1; }
    assert_contains "$out" "keys stay on the host" || { rm -rf "$XDG_DATA_HOME/cel/gateway"; _srun_down; return 1; }
  done
  rm -rf "$XDG_DATA_HOME/cel/gateway"
  assert_eq "$(_sbx_count)" 0 || { echo "a sandbox was made anyway"; _srun_down; return 1; }
  # A runtime's settings beside its login are not a key: they go in.
  out="$(cd "$RT/ws" && HOME="$h" _run_sandbox_up fake widget-orch alpha widget-orch "$RT/ws/repos/widget" "" omp solo m1 10 10 10 \
    --settings "$h/.claude/settings.json" 2>&1)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "copied $h/.claude/settings.json" || { _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_two_at_once_make_one_sandbox() {
  _srun_setup || return 1
  ( _srun >"$RT/one.out" ) & local a=$!
  ( _srun >"$RT/two.out" ) & local b=$!
  wait "$a" || true; wait "$b" || true
  assert_eq "$(_sbx_count)" 1 || { cat "$RT/one.out" "$RT/two.out"; _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_reconnect_puts_the_current_cel_agent_back() {
  _srun_setup || return 1
  local out id rec
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  kill "$(jq -r .pid "$rec")"
  _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  printf '#!/bin/sh\necho stale\n' >"$RT/fake/fake-$id/root/cel/bin/cel"
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  cmp -s "$RT/fake/fake-$id/root/cel/bin/cel" "$XDG_DATA_HOME/cel/bin/current/cel-agent" \
    || { echo "the stale cel-agent stayed"; _srun_down; return 1; }
  _srun_down
}

# A launch from a shell without XDG_DATA_HOME (a login shell, Rex's relaunch)
# finds the host's cel-agent under $HOME/.local/share, under `set -u` too.
test_sandbox_run_reconnect_without_xdg_data_home() {
  _srun_setup || return 1
  local out id rec data="$XDG_DATA_HOME"
  out="$(_srun)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  kill "$(jq -r .pid "$rec")"
  _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  printf '#!/bin/sh\necho stale\n' >"$RT/fake/fake-$id/root/cel/bin/cel"
  # The same data folder, reached as $HOME/.local/share.
  mkdir -p "$RT/home/.local" && ln -s "$data" "$RT/home/.local/share"
  out="$(HOME="$RT/home" XDG_DATA_HOME="" bash -c 'set -u; unset XDG_DATA_HOME; cd "$1/ws" && source "$2/lib/common.sh" && source "$2/lib/run.sh" \
    && cmd_run orchestrator --repo widget --sandbox fake --sandbox-models m1' _ "$RT" "$CEL_ROOT" 2>&1)" \
    || { echo "$out"; _srun_down; return 1; }
  case "$out" in *"unbound variable"*) echo "$out"; _srun_down; return 1 ;; esac
  cmp -s "$RT/fake/fake-$id/root/cel/bin/cel" "$data/cel/bin/current/cel-agent" \
    || { echo "the stale cel-agent stayed: $out"; _srun_down; return 1; }
  _srun_down
}

# A host terminal the image has never heard of (as Rex's `xterm-rex` is):
# its entry compiled here only, under this test's own TERMINFO.
_srun_odd_term() {
  command -v tic >/dev/null && command -v infocmp >/dev/null || { echo "no tic/infocmp on this host"; return 1; }
  printf 'celtest-term|a terminal only this test knows,\n\tuse=xterm-256color,\n' > "$RT/celtest.src"
  tic -x -o "$RT/terminfo" "$RT/celtest.src" || return 1
  SRUN_OLD_TERM="${TERM:-}"
  export TERMINFO="$RT/terminfo" TERM=celtest-term
}

test_sandbox_run_a_pi_agent_gets_no_host_hook_the_proxys_model_and_its_terminal() {
  _srun_setup pi || return 1
  _srun_odd_term || { _srun_down; return 1; }
  local out id root tok
  out="$(_srun --sandbox-models claude-opus-5-5,m1 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  # No host hook or extension: they are host code. What was left out is
  # said. The one extension is the sandbox's own inbox wake, which cel-agent
  # wrote there - the host's file, byte for byte.
  assert_eq "$(grep -c -x -- '--extension' "$TMUX_FAKE_DIR/args")" 1 || { cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  assert_eq "$(grep -A1 -x -- '--extension' "$TMUX_FAKE_DIR/args" | tail -1)" "$root/state/hooks/inbox.omp.ts" || { _srun_down; return 1; }
  cmp -s "$root/state/hooks/inbox.omp.ts" "$CEL_ROOT/tools/hooks/inbox.omp.ts" || { echo "the in-sandbox hook is not the host's file"; _srun_down; return 1; }
  grep -qx 'CEL_IN_SANDBOX=1' "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  ! grep -q 'tools/hooks' "$TMUX_FAKE_DIR/args" || { echo "a host hook went in"; _srun_down; return 1; }
  assert_contains "$out" "not passed in: --extension $CEL_ROOT/tools/hooks/inbox.omp.ts" || { _srun_down; return 1; }
  assert_contains "$out" "not passed in: --extension $CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" || { _srun_down; return 1; }
  # The model as the proxy serves it, through a provider pi is given inside.
  grep -qx -- '--model' "$TMUX_FAKE_DIR/args" && grep -qx 'cel-proxy/claude-opus-5-5' "$TMUX_FAKE_DIR/args" \
    || { echo "model args:"; cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  ! grep -q 'ompgw' "$TMUX_FAKE_DIR/args" || { echo "the host gateway's provider went in"; _srun_down; return 1; }
  grep -qx "PI_CODING_AGENT_DIR=$root/state/pi" "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  jq -e '.providers["cel-proxy"] | .baseUrl == "http://127.0.0.1:8318" and .api == "anthropic-messages"
      and .apiKey == "$ANTHROPIC_AUTH_TOKEN" and .authHeader == true and .headers == {"x-session-id": "widget-orch"}
      and ([.models[].id] | sort) == ["claude-opus-5-5", "m1"]' "$root/state/pi/models.json" >/dev/null \
    || { echo "models.json:"; cat "$root/state/pi/models.json"; _srun_down; return 1; }
  # The key it names is the capped token, which is on no argument.
  tok="$(sed -n 's/^ANTHROPIC_AUTH_TOKEN=//p' "$root/state/model.env")"
  [ -n "$tok" ] && grep -qx "ANTHROPIC_AUTH_TOKEN=$tok" "$TMUX_FAKE_DIR/env" || { echo "the runtime has not the capped token"; _srun_down; return 1; }
  ! grep -qF "$tok" "$TMUX_FAKE_DIR/args" "$root/state/launch.sh" "$root/state/pi/models.json" || { echo "the token is written out"; _srun_down; return 1; }
  # Its terminal resolves inside: the host's entry compiled into the sandbox,
  # for the runtime and for the window's tmux.
  grep -qx "TERMINFO=$root/state/terminfo" "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  TERMINFO="$root/state/terminfo" infocmp celtest-term >/dev/null || { echo "celtest-term does not resolve in the sandbox's terminfo"; _srun_down; return 1; }
  _until "[ -s '$TMUX_FAKE_DIR/attach.env' ]" || { _srun_down; return 1; }
  assert_eq "$(head -1 "$TMUX_FAKE_DIR/attach.env")" "$root/state/terminfo" || { _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_refuses_a_model_the_capped_token_cannot_use() {
  _srun_setup pi || return 1
  local out
  out="$(_srun --sandbox-models m1 --model ompgw-claude/claude-opus-5-5)" && { echo "launched with a model outside --sandbox-models"; _srun_down; return 1; }
  assert_contains "$out" "--sandbox-models (m1) does not name it" || { _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_a_claude_agent_gets_its_in_sandbox_hooks_not_the_hosts_and_the_plain_model() {
  _srun_setup claude || return 1
  local out id root f settings
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  # The host's hook settings stay out; the one --settings is the sandbox's
  # own, which cel-agent wrote with the hooks it names - the host's files,
  # byte for byte.
  assert_contains "$out" "not passed in: --settings" || { _srun_down; return 1; }
  assert_eq "$(grep -c -x -- '--settings' "$TMUX_FAKE_DIR/args")" 1 || { cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  settings="$(grep -A1 -x -- '--settings' "$TMUX_FAKE_DIR/args" | tail -1)"
  assert_eq "$settings" "$root/state/hooks/claude-settings.json" || { _srun_down; return 1; }
  ! grep -q 'tools/hooks' "$TMUX_FAKE_DIR/args" "$settings" || { echo "a host hook went in"; _srun_down; return 1; }
  jq -e '[.hooks.SessionStart, .hooks.UserPromptSubmit, .hooks.Stop] | all(length > 0)' "$settings" >/dev/null \
    || { cat "$settings"; _srun_down; return 1; }
  for f in claude-idle-mail.py inbox-drain.sh inbox-stop.sh; do
    cmp -s "$root/state/hooks/$f" "$CEL_ROOT/tools/hooks/$f" || { echo "the in-sandbox $f is not the host's file"; _srun_down; return 1; }
  done
  grep -qx 'CEL_IN_SANDBOX=1' "$TMUX_FAKE_DIR/env" || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  # The hooks know the runtime by its pid: launch.sh's own, as it becomes it.
  assert_eq "$(sed -n 's/^CEL_AGENT_PID=//p' "$TMUX_FAKE_DIR/env")" "$(sed -n 's/^PID=//p' "$TMUX_FAKE_DIR/env")" \
    || { cat "$TMUX_FAKE_DIR/env"; _srun_down; return 1; }
  grep -qx -- '--dangerously-skip-permissions' "$TMUX_FAKE_DIR/args" || { _srun_down; return 1; }
  grep -qx 'claude-opus-5-5' "$TMUX_FAKE_DIR/args" || { echo "model args:"; cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_resuming_a_stopped_sandbox_relaunches_with_the_current_launch_and_keeps_its_files() {
  _srun_setup pi || return 1
  local out id root rec p
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  rec="$CEL_REX_STATE/widget-orch.json"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  # As an older cel left it: a launch script of its own, things put in by
  # hand beside the checkout - then the window, the agent and the sandbox
  # stopped.
  printf '#!/bin/bash\necho old launch > "%s/old-ran"\nexec sleep 300\n' "$TMUX_FAKE_DIR" > "$root/state/launch.sh"
  rm -rf "$root/state/pi" "$root/state/terminfo"
  mkdir -p "$root/mail-review" && printf 'keep me\n' > "$root/mail-review/marker"
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  while read -r p; do kill "$p" 2>/dev/null || true; done < "$TMUX_FAKE_DIR/runtime.pids"
  : > "$TMUX_FAKE_DIR/runtime.pids"
  rm -f "$TMUX_FAKE_DIR/agent" "$TMUX_FAKE_DIR/env" "$TMUX_FAKE_DIR/args"
  "$CEL_ROOT/bin/cel" sandbox stop "$id" >/dev/null 2>"$RT/stop.err" || { echo "stop failed: $(cat "$RT/stop.err")"; _srun_down; return 1; }
  # The same line: the same sandbox, resumed, its agent started from the
  # launch this cel writes.
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .state)" running || { _srun_down; return 1; }
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { cat "$TMUX_FAKE_DIR/tmux.log"; _srun_down; return 1; }
  [ ! -e "$TMUX_FAKE_DIR/old-ran" ] || { echo "the old launch script ran"; _srun_down; return 1; }
  grep -qx 'cel-proxy/claude-opus-5-5' "$TMUX_FAKE_DIR/args" || { echo "after the resume, the runtime got:"; cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  # Started again in the sandbox it ran in, it takes up its conversation.
  assert_eq "$(head -1 "$TMUX_FAKE_DIR/args")" --continue || { cat "$TMUX_FAKE_DIR/args"; _srun_down; return 1; }
  [ -s "$root/state/pi/models.json" ] || { echo "no models config after the resume"; _srun_down; return 1; }
  assert_eq "$(cat "$root/mail-review/marker")" "keep me" || { _srun_down; return 1; }
  assert_eq "$(git -C "$root/work" branch --show-current)" main || { _srun_down; return 1; }
  _srun_down
}

# A sandbox its provider stopped on its own is the owner's to resume: the
# agent's line run again does not take it up, and says how it comes back.
test_sandbox_run_a_sandbox_its_provider_stopped_is_not_resumed_by_the_line() {
  _srun_setup pi || return 1
  local out id rec p m rc
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  while read -r p; do kill "$p" 2>/dev/null || true; done < "$TMUX_FAKE_DIR/runtime.pids"
  : > "$TMUX_FAKE_DIR/runtime.pids"
  m="$RT/fake/fake-$id/meta.json"
  jq '.state = "stopped"' "$m" >"$m.t" && mv "$m.t" "$m"
  rc=0; out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || rc=$?
  [ "$rc" != 0 ] || { echo "the line went on with a sandbox its provider stopped: $out"; _srun_down; return 1; }
  assert_contains "$out" "until the owner resumes it" || { _srun_down; return 1; }
  ! grep -q '^resume ' "$RT/fake/calls.log" || { echo "it was resumed"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  _srun_down
}

# A sandbox the owner stopped from his own shell is his to resume: the
# agent's line run again, --restart or not, refuses to take it up.
test_sandbox_run_an_owner_stop_is_not_undone_by_the_line_or_restart() {
  _srun_setup pi || return 1
  local out id rec p rc
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  rec="$CEL_REX_STATE/widget-orch.json"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  while read -r p; do kill "$p" 2>/dev/null || true; done < "$TMUX_FAKE_DIR/runtime.pids"
  : > "$TMUX_FAKE_DIR/runtime.pids"
  env -u CEL_ROLE -u CEL_INBOX_ME -u CEL_SESSION_ID -u CEL_SANDBOX_ID -u CEL_AGENT_NAME -u CEL_AGENT_PID \
    -u CLAUDECODE -u OMPCODE -u PI_SESSION_ID -u CODEX_SANDBOX \
    script -qec "$CEL_ROOT/bin/cel sandbox stop $id" /dev/null </dev/null >"$RT/stop.out" 2>&1 \
    || { cat "$RT/stop.out"; _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .life.stopped_by)" owner || { _srun_down; return 1; }
  for x in "" --restart; do
    rc=0; out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5 $x)" || rc=$?
    [ "$rc" != 0 ] || { echo "the line ${x:-again} took up an owner-stopped sandbox: $out"; _srun_down; return 1; }
    assert_contains "$out" "stopped by the owner" || { _srun_down; return 1; }
  done
  ! grep -q '^resume ' "$RT/fake/calls.log" || { echo "it was resumed"; _srun_down; return 1; }
  _srun_down
}

test_sandbox_run_restart_starts_the_runtime_in_its_sandbox_again() {
  _srun_setup pi || return 1
  local out id root rec first
  local -a line
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  rec="$CEL_REX_STATE/widget-orch.json"
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  first="$(tail -1 "$TMUX_FAKE_DIR/runtime.pids")"
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  # Its tmux session survived: the same line alone keeps the agent as it is...
  out="$(_srun --sandbox-models claude-opus-5-5 --model ompgw-claude/claude-opus-5-5)" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(grep -c '^new-session' "$TMUX_FAKE_DIR/tmux.log")" 1 || { _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  # ...and the steward's fix for a deaf wake (cel-steward `sandbox_fix`):
  # its Rex window closed (above: that only ends `cel sandbox attach`), the
  # Rex relaunch line with --restart. The runtime there starts again, from
  # the launch this cel writes; the fake tmux's kill-session is the runtime's
  # end. The sandbox is the same one, running, with its files: nothing more
  # is made, and nothing is stopped or destroyed.
  mkdir -p "$root/keep" && printf 'keep me\n' > "$root/keep/marker"
  printf 'half done\n' > "$root/work/unsaved"
  mapfile -t line < <(jq -r '.relaunch[]' "$rec")
  assert_eq "${line[*]:0:2}" "agent start" || { _srun_down; return 1; }
  rm -f "$TMUX_FAKE_DIR/env"
  # The line names its workspace, as registered.
  printf 'workspaces:\n  alpha: { path: %s }\n' "$RT/ws" > "$RT/registry.yaml"
  out="$(cd "$RT/ws" && CEL_REGISTRY="$RT/registry.yaml" cmd_run "${line[@]:2}" --restart 2>&1)" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "stopped the runtime in sandbox $id, to start it again" || { _srun_down; return 1; }
  grep -q '^kill-session -t agent' "$TMUX_FAKE_DIR/tmux.log" || { cat "$TMUX_FAKE_DIR/tmux.log"; _srun_down; return 1; }
  assert_eq "$(grep -c '^new-session' "$TMUX_FAKE_DIR/tmux.log")" 2 || { _srun_down; return 1; }
  _until "[ -s '$TMUX_FAKE_DIR/env' ]" || { _srun_down; return 1; }
  [ "$(tail -1 "$TMUX_FAKE_DIR/runtime.pids")" != "$first" ] || { echo "the same runtime"; _srun_down; return 1; }
  # --restart starts it fresh.
  ! grep -qx -- --continue "$TMUX_FAKE_DIR/args" || { echo "--restart continued the conversation"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 1 || { _srun_down; return 1; }
  assert_eq "$(jq -r .sandbox "$rec")" "$id" || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .state)" running || { _srun_down; return 1; }
  assert_eq "$(cat "$root/keep/marker")" "keep me" || { _srun_down; return 1; }
  assert_eq "$(cat "$root/work/unsaved")" "half done" || { _srun_down; return 1; }
  assert_eq "$(grep -c '^create ' "$RT/fake/calls.log")" 1 || { _srun_down; return 1; }
  ! grep -Eq '^(stop|destroy) ' "$RT/fake/calls.log" \
    || { echo "the sandbox itself was touched:"; grep -E '^(stop|destroy) ' "$RT/fake/calls.log"; _srun_down; return 1; }
  _srun_down
}

# A START THAT NAMES AN IMAGE (--sandbox-image: a one-time step started from
# its product's image, docs/agent-images.md "Steps start from it"): the
# sandbox is made from that digest and its provider says it runs it; found
# again running another (its provider swapped it), it is refused in one line
# and left as it is. A tag is not a digest: nothing is made from one.
_srun_digest() { printf 'sha256:%s' "$(head -c 64 /dev/zero | tr '\0' "$1")"; } # <hex digit> -> a digest of it
test_sandbox_run_from_an_image_is_made_from_it_and_refused_once_its_provider_runs_another() {
  _srun_setup || return 1
  local a b out rc id rec meta
  a="$(_srun_digest a)" b="$(_srun_digest b)"
  rc=0; out="$(_srun --sandbox-image cel/widget-code:1a2b3c4d-5e6f7a8b)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "--sandbox-image names an image by its digest (sha256: and 64 hex digits), not 'cel/widget-code:1a2b3c4d-5e6f7a8b'" || { _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { _srun_down; return 1; }
  out="$(_srun --sandbox-image "$a")" || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  # its receipt names the image it was made from, and its provider says it runs it
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r '.life.image + " " + .provider_image')" "$a $a" || { _srun_down; return 1; }
  rec="$CEL_REX_STATE/widget-orch.json"
  jq -e --arg a "$a" '.relaunch | index("--sandbox-image") as $i | $i != null and .[$i + 1] == $a' "$rec" >/dev/null \
    || { echo "the relaunch line lost the image"; jq .relaunch "$rec"; _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  # the same line reconnects to it while it runs that image...
  out="$(_srun --sandbox-image "$a")" || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "Sandbox: $id (fake)" || { _srun_down; return 1; }
  kill "$(jq -r .pid "$rec")"; _until "! _rex_live '$rec'" || { _srun_down; return 1; }
  # ...and is refused once its provider says it runs another
  meta="$RT/fake/fake-$id/meta.json"
  jq -c --arg b "$b" '.image = $b' "$meta" >"$meta.new" && mv "$meta.new" "$meta"
  rc=0; out="$(_srun --sandbox-image "$a")" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "cel agent start --sandbox: refused - its provider says sandbox $id runs image bbbbbbbbbbbb, not aaaaaaaaaaaa; the sandbox is left as it is" || { _srun_down; return 1; }
  assert_eq "$(_sbx_count) $("$CEL_ROOT/bin/cel" sandbox status "$id" | jq -r .state)" "1 running" || { _srun_down; return 1; }
  _srun_down
}

# A provider that boots another image than the one named: the new sandbox is
# refused before anything goes in, and destroyed.
test_sandbox_run_whose_new_sandbox_runs_another_image_is_refused_and_destroyed() {
  _srun_setup || return 1
  local a b out rc id
  a="$(_srun_digest a)" b="$(_srun_digest b)"
  export CEL_SANDBOX_FAKE_BOOTS="$b"
  rc=0; out="$(_srun --sandbox-image "$a")" || rc=$?
  unset CEL_SANDBOX_FAKE_BOOTS
  assert_eq "$rc" 1 || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list --all | jq -r '.[0].id')"
  assert_contains "$out" "cel agent start --sandbox: refused - its provider says sandbox $id runs image bbbbbbbbbbbb, not aaaaaaaaaaaa (sandbox $id destroyed)" || { _srun_down; return 1; }
  assert_eq "$("$CEL_ROOT/bin/cel" sandbox list --all | jq -r '.[0].state')" destroyed || { _srun_down; return 1; }
  [ ! -e "$RT/fake/fake-$id/root/cel/work" ] || { echo "the checkout went into a refused sandbox"; _srun_down; return 1; }
  _srun_down
}

# THE WORKSPACE IS A GIT REPOSITORY OF ITS OWN, as a plane workspace is (it
# holds workspace.yaml), and a lane's folder is inside it: a sandboxed lane's
# checkout must still be the product's repo, never the workspace's.
_srun_workspace_repo() {
  git -C "$RT/ws" init -q -b master && git -C "$RT/ws" add workspace.yaml \
    && git -C "$RT/ws" -c user.name=t -c user.email=t@example.com commit -qm workspace
}

test_sandbox_run_a_sandboxed_lane_checks_out_the_products_repo_not_the_workspace() {
  _srun_setup || return 1
  _srun_workspace_repo || { _srun_down; return 1; }
  local out id root
  out="$(cd "$RT/ws" && cmd_run solo --product widget --lane build --sandbox fake --sandbox-models m1 2>&1)" \
    || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  assert_eq "$(git -C "$root/work" branch --show-current)" main || { echo "its checkout is on $(git -C "$root/work" branch --show-current)"; _srun_down; return 1; }
  assert_eq "$(cat "$root/work/README")" one || { _srun_down; return 1; }
  [ ! -e "$root/work/workspace.yaml" ] || { echo "the workspace's files went in"; _srun_down; return 1; }
  assert_eq "$(git -C "$root/work" rev-parse origin/main)" "$(git -C "$RT/ws/repos/widget" rev-parse origin/main)" \
    || { _srun_down; return 1; }
  _srun_down
}

# A PRODUCT OF SEVERAL REPOS: its sandboxed agent works in the repo it names
# (--repo, one of the product's). With none named, nothing is made and the
# refusal names the repos there are.
test_sandbox_run_a_product_of_several_repos_needs_the_repo_named_and_checks_out_that_one() {
  _srun_setup || return 1
  cat > "$RT/ws/workspace.yaml" <<YAML
name: alpha
runtime: { orchestrator: omp, worker: omp }
repos:
  - name: widget
    url: git@github.com:acme/widget.git
  - name: gizmo
    url: git@github.com:acme/gizmo.git
products:
  - name: duo
    repos: [widget, gizmo]
policy: { merge: self, pr: required }
YAML
  git init -q -b main "$RT/ws/repos/gizmo" && printf 'gizmo\n' > "$RT/ws/repos/gizmo/GIZMO" \
    && git -C "$RT/ws/repos/gizmo" add GIZMO && git -C "$RT/ws/repos/gizmo" commit -qm gizmo \
    && _srun_origin gizmo || { _srun_down; return 1; }
  _srun_workspace_repo || { _srun_down; return 1; }
  local out rc id root
  rc=0; out="$(cd "$RT/ws" && cmd_run solo --product duo --lane build --sandbox fake --sandbox-models m1 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "duo has 2 repos (widget, gizmo): name the one its sandboxed agent works in (--repo)" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { echo "a sandbox was made for a product with no repo named"; _srun_down; return 1; }
  rc=0; out="$(cd "$RT/ws" && cmd_run solo --product duo --lane build --repo nope --sandbox fake --sandbox-models m1 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "nope is not one of duo's repos (widget, gizmo)" || { _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { _srun_down; return 1; }
  out="$(cd "$RT/ws" && cmd_run solo --product duo --lane build --repo gizmo --sandbox fake --sandbox-models m1 2>&1)" \
    || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  assert_eq "$(cat "$root/work/GIZMO")" gizmo || { echo "the named repo did not go in"; _srun_down; return 1; }
  [ ! -e "$root/work/README" ] || { echo "the other repo went in"; _srun_down; return 1; }
  _srun_down
}

# A REPO FOLDER THAT IS NOT ITS OWN CHECKOUT (empty, its .git lost) inside a
# workspace repository that has an origin: refused, nothing made - never the
# workspace's repository found above it.
test_sandbox_run_a_repo_folder_that_is_not_a_checkout_is_refused_not_the_workspace_repo() {
  _srun_setup || return 1
  cat > "$RT/ws/workspace.yaml" <<YAML
name: alpha
runtime: { orchestrator: omp, worker: omp }
repos:
  - name: widget
    url: git@github.com:acme/widget.git
  - name: gizmo
    url: git@github.com:acme/gizmo.git
products:
  - name: duo
    repos: [widget, gizmo]
policy: { merge: self, pr: required }
YAML
  mkdir -p "$RT/ws/repos/gizmo"
  _srun_workspace_repo && git -C "$RT/ws" update-ref refs/remotes/origin/main HEAD \
    && git -C "$RT/ws" update-ref refs/remotes/origin/master HEAD || { _srun_down; return 1; }
  local out rc
  rc=0; out="$(cd "$RT/ws" && cmd_run solo --product duo --lane build --repo gizmo --sandbox fake --sandbox-models m1 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "repos/gizmo is not a git checkout" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { echo "a sandbox was made from the workspace's repository"; _srun_down; return 1; }
  _srun_down
}

# A LANE'S BASE: --base-ref names a branch of the repo's origin, which the
# checkout starts from; one origin does not have is refused before anything is
# made, and --base-ref goes only with a sandbox.
test_sandbox_run_a_lane_starts_from_the_base_ref_it_names_on_origin() {
  _srun_setup || return 1
  git -C "$RT/ws/repos/widget" checkout -q -b feature && printf 'feature\n' > "$RT/ws/repos/widget/README" \
    && git -C "$RT/ws/repos/widget" -c user.name=t -c user.email=t@example.com commit -qam feature \
    && git -C "$RT/ws/repos/widget" push -q origin feature && git -C "$RT/ws/repos/widget" checkout -q main \
    && printf 'local\n' > "$RT/ws/repos/widget/README" && git -C "$RT/ws/repos/widget" -c user.name=t -c user.email=t@example.com commit -qam local \
    || { _srun_down; return 1; }
  _srun_workspace_repo || { _srun_down; return 1; }
  local out rc id root
  rc=0; out="$(cd "$RT/ws" && cmd_run solo --product widget --lane build --base-ref nope --sandbox fake --sandbox-models m1 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "widget has no origin/nope" || { echo "$out"; _srun_down; return 1; }
  assert_eq "$(_sbx_count)" 0 || { _srun_down; return 1; }
  rc=0; out="$(cd "$RT/ws" && cmd_run solo --product widget --lane build --base-ref feature 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _srun_down; return 1; }
  assert_contains "$out" "--base-ref goes with --sandbox" || { _srun_down; return 1; }
  out="$(cd "$RT/ws" && cmd_run solo --product widget --lane build --base-ref feature --sandbox fake --sandbox-models m1 2>&1)" \
    || { echo "$out"; _srun_down; return 1; }
  id="$("$CEL_ROOT/bin/cel" sandbox list | jq -r '.[0].id')"
  root="$RT/fake/fake-$id/root/cel"
  assert_eq "$(git -C "$root/work" branch --show-current)" feature || { _srun_down; return 1; }
  assert_eq "$(cat "$root/work/README")" feature || { _srun_down; return 1; }
  _srun_down
}
