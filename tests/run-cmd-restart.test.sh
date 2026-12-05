# shellcheck shell=bash
# Restarting an orchestrator keeps its conversation. The session is
# the one herdr recorded for THAT pane - omp's --continue picks the newest
# session in the cwd, and several omp sessions share one cwd on a real box.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"
source "$CEL_ROOT/tests/lib/orch-stub.sh"

_restart() { ( cd "$T/ws" && cmd_run orchestrator --restart "$@" ) 2>&1; }
_new_cmdline() { tr '\0' ' ' < "$PROC/9999/cmdline"; }

test_restart_idle_omp_orchestrator_resumes_herdr_session_in_same_pane() {
  orch_stub_setup omp
  local sess="$T/sessions/abc.jsonl" out
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$sess"
  orch_stub_proc 100 widget-orch "$T/ws" omp --hook "$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts"
  out="$(_restart)" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_contains "$(cat "$HLOG")" "pane send-keys w1:p1"
  assert_contains "$(cat "$HLOG")" "agent start widget-orch --kind omp --pane w1:p1"
  assert_contains "$(_new_cmdline)" "--resume $sess"
  assert_contains "$(_new_cmdline)" "inbox.omp.ts"
  assert_contains "$(_new_cmdline)" "--no-prewalk"
  ! grep -q -- "--continue" "$HLOG" || { echo "used --continue"; orch_stub_teardown; return 1; }
  assert_contains "$out" "inbox hook"
  orch_stub_teardown
}

test_restart_refuses_a_working_orchestrator_and_force_proceeds() {
  orch_stub_setup omp
  orch_stub_roster widget-orch "$T/ws/repos/widget" working "$T/s.jsonl"
  local out
  if out="$(_restart)"; then echo "restarted a working agent"; orch_stub_teardown; return 1; fi
  assert_contains "$out" "working"
  ! grep -q "send-keys" "$HLOG" || { echo "killed a turn"; orch_stub_teardown; return 1; }
  out="$(_restart --force)" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_contains "$(_new_cmdline)" "--resume $T/s.jsonl"
  orch_stub_teardown
}

test_restart_with_no_session_recorded_starts_fresh_and_says_so() {
  orch_stub_setup omp
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle ""
  local out; out="$(_restart)" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_contains "$out" "starting fresh"
  ! _new_cmdline | grep -q -- "--resume" || { echo "resumed nothing"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

test_plain_run_over_absent_orchestrator_resumes_last_recorded_session() {
  orch_stub_setup omp
  printf '{"result":{"agents":[]}}\n' > "$T/roster.json"
  _run_sessions_record "$T/ws/repos/widget" "$T/old.jsonl"
  local out
  out="$( (cd "$T/ws" && cmd_run orchestrator --dry-run) 2>&1)"
  assert_contains "$out" "--resume $T/old.jsonl"
  out="$( (cd "$T/ws" && cmd_run orchestrator --dry-run --fresh) 2>&1)"
  ! printf '%s' "$out" | grep -q -- "--resume" || { echo "--fresh resumed"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

test_reviewers_never_resume() {
  orch_stub_setup omp
  printf '{"result":{"agents":[]}}\n' > "$T/roster.json"
  _run_sessions_record "$T/ws/repos/widget" "$T/old.jsonl"
  local out
  export CEL_CONFIG_FILE="$T/gateway-config"
  printf 'gateway:\n  port: 8317\n' > "$CEL_CONFIG_FILE"
  export CEL_GATEWAY_STATE="$T/gateway"
  mkdir -p "$T/gateway/auth"
  printf '{}' > "$T/gateway/auth/claude-aaaaaa11-someone@example.invalid.json"
  cat >"$T/gateway-stub" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ready) exit 0 ;;
  models) printf '%s\n' '{"data":[{"id":"claude-opus-5-5"}]}' ;;
esac
EOS
  chmod +x "$T/gateway-stub"
  export CEL_GATEWAY_STUB="$T/gateway-stub"
  printf 'review:\n  runtime: omp\n  model: claude-opus-5-5\n' >> "$T/ws/workspace.yaml"
  out="$( (cd "$T/ws" && cmd_run reviewer --repo widget --pr 7 --dry-run) 2>&1)"
  ! printf '%s' "$out" | grep -q -- "--resume" || { echo "reviewer resumed"; orch_stub_teardown; return 1; }
  unset CEL_CONFIG_FILE CEL_GATEWAY_STATE CEL_GATEWAY_STUB
  orch_stub_teardown
}


# A restart chosen by cwd would take the FIRST omp in the checkout - another
# session in another pane - and relaunch it as the orchestrator.
test_restart_chooses_the_named_agent_among_two_in_one_cwd() {
  orch_stub_setup omp
  orch_stub_roster_two "$T/ws/repos/widget" "" widget-orch
  local out; out="$(_restart)" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_contains "$(cat "$HLOG")" "pane send-keys w2:p1"
  ! grep -q "w1:p1" "$HLOG" || { echo "touched the other pane"; orch_stub_teardown; return 1; }
  assert_contains "$(_new_cmdline)" "--resume $T/second.jsonl"
  orch_stub_teardown
}

test_restart_refuses_two_unnamed_agents_in_one_cwd_and_lists_them() {
  orch_stub_setup omp
  orch_stub_roster_two "$T/ws/repos/widget" "" ""
  local out
  if out="$(_restart)"; then echo "picked one"; orch_stub_teardown; return 1; fi
  assert_contains "$out" "w1:p1"
  assert_contains "$out" "w2:p1"
  assert_contains "$out" "second.jsonl"
  assert_contains "$out" "--pane"
  ! grep -q "send-keys" "$HLOG" || { echo "sent keys"; orch_stub_teardown; return 1; }
  # the operator names one
  out="$(_restart --pane w2:p1)" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_contains "$(cat "$HLOG")" "agent start widget-orch --kind omp --pane w2:p1"
  orch_stub_teardown
}

test_restart_never_relaunches_a_pane_whose_agent_has_another_name() {
  orch_stub_setup omp
  orch_stub_roster_two "$T/ws/repos/widget" gadget-orch widget-orch
  local out
  if out="$(_restart --pane w1:p1)"; then echo "relaunched gadget-orch's pane"; orch_stub_teardown; return 1; fi
  assert_contains "$out" "gadget-orch"
  ! grep -q "send-keys" "$HLOG" || { echo "sent keys"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

# A restart sets the pane label again.
test_restart_relabels_the_pane() {
  orch_stub_setup omp
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$T/s.jsonl"
  _restart >/dev/null || true
  assert_contains "$(grep '^pane rename' "$HLOG")" "pane rename w1:p1 widget solo"
  assert_contains "$(grep '^tab rename' "$HLOG")" "tab rename w1:t1 widget solo"
  orch_stub_teardown
}

# Two processes resuming ONE session file (say an old pane that lost its herdr
# name and a fresh `cel agent start orchestrator`) both answer mail, with contradicting
# replies. A process already resuming the file is refused by pane, whatever
# herdr thinks its name is.
_resumer() { # <pid> <pane> <session>
  mkdir -p "$PROC/$1"
  printf '%s\0' omp --resume "$3" > "$PROC/$1/cmdline"
  printf 'HERDR_PANE_ID=%s\0' "$2" > "$PROC/$1/environ"
}

test_run_orchestrator_refuses_a_session_another_pane_is_resuming() {
  orch_stub_setup omp
  printf '{"result":{"agents":[]}}\n' > "$T/roster.json"
  _run_sessions_record "$T/ws/repos/widget" "$T/old.jsonl"
  _resumer 4242 w7:p4 "$T/old.jsonl"
  local out
  if out="$( (cd "$T/ws" && cmd_run orchestrator --dry-run) 2>&1)"; then
    echo "launched over a live resumer: $out"; orch_stub_teardown; return 1
  fi
  assert_contains "$out" "w7:p4"
  assert_contains "$out" "$T/old.jsonl"
  out="$( (cd "$T/ws" && cmd_run orchestrator --dry-run --force) 2>&1)" \
    || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_contains "$out" "--resume $T/old.jsonl"
  orch_stub_teardown
}

# `claude -c` (any runtime's -c/--continue) takes its directory's newest
# conversation: in an agent's directory, the session recorded for it. On 30
# Nov 2026 one typed into a shell Rex had restored ran on a lane's
# conversation unseen, and the lane's resume started a second writer beside
# it. It is a resumer of that session now: the resume is refused, by its pane.
test_run_orchestrator_refuses_while_a_continue_holds_the_directory_session() {
  orch_stub_setup omp
  printf '{"result":{"agents":[]}}\n' > "$T/roster.json"
  _run_sessions_record "$T/ws/repos/widget" "$T/old.jsonl"
  mkdir -p "$PROC/4270"
  printf '%s\0' claude -c > "$PROC/4270/cmdline"
  ln -sfn "$T/ws/repos/widget" "$PROC/4270/cwd"
  printf 'REX_SESSION=session:old\0REX_BLOCK=block:old\0' > "$PROC/4270/environ"
  local out
  if out="$( (cd "$T/ws" && cmd_run orchestrator --dry-run) 2>&1)"; then
    echo "resumed beside a continue on the same session: $out"; orch_stub_teardown; return 1
  fi
  assert_contains "$out" "another live process is already resuming $T/old.jsonl"
  assert_contains "$out" "rex/session:old/block:old"
  # doctor: two processes on one session, once the registered one runs too
  source "$CEL_ROOT/lib/doctor.sh"
  _resumer 4271 w1:p1 "$T/old.jsonl"
  local rc=0; out="$(doctor_shared_session_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "pid 4270"
  orch_stub_teardown
}

# codex's -c is --config, and a continue in a directory with no recorded
# session names no session: neither is counted.
test_session_resumers_count_a_continue_only_where_it_names_a_session() {
  orch_stub_setup omp
  _run_sessions_record "$T/ws/repos/widget" "$T/old.jsonl"
  mkdir -p "$PROC/4280" "$PROC/4281" "$T/elsewhere"
  printf '%s\0' codex -c model=x > "$PROC/4280/cmdline"; ln -sfn "$T/ws/repos/widget" "$PROC/4280/cwd"
  printf '%s\0' omp --continue > "$PROC/4281/cmdline"; ln -sfn "$T/elsewhere" "$PROC/4281/cwd"
  : > "$PROC/4280/environ"; : > "$PROC/4281/environ"
  assert_eq "$(run_session_resumers)" ""
  ln -sfn "$T/ws/repos/widget" "$PROC/4281/cwd"
  assert_eq "$(run_session_resumers)" "$(printf '%s\t4281\t-' "$T/old.jsonl")"
  orch_stub_teardown
}

# A continue is an OPTION of a runtime that continues: the same runtimes the
# resumer scan counts as agents (a node/bun-run cli.js too), before `--` and
# before the first positional; a word right after an option is its value.
test_continue_argv_is_an_option_of_a_runtime_that_continues() {
  local T f argv; T="$(mktemp -d)"; f="$T/cmdline"
  _c() { printf '%s\0' "$@" > "$f"; }
  for argv in 'claude -c' 'claude --model opus --continue' 'node /x/cli.js -c' 'bun /x/cli.mjs --model m -c' \
              'omp --thinking=low -c' 'claude -p x --foo -c'; do
    # shellcheck disable=SC2086
    _c $argv
    _run_is_continue_argv "$f" || { echo "missed a continue: $argv"; rm -rf "$T"; return 1; }
  done
  for argv in 'codex -c model=x' 'opencode run -c' 'claude -- -c' 'claude prompt -c' 'node /x/other.js -c' \
              'agy -c' 'claude --resume abc' 'vim -c'; do
    # shellcheck disable=SC2086
    _c $argv
    if _run_is_continue_argv "$f"; then echo "counted as a continue: $argv"; rm -rf "$T"; return 1; fi
  done
  rm -rf "$T"
}

test_restart_refuses_when_a_second_pane_resumes_the_same_session() {
  orch_stub_setup omp
  local sess="$T/sessions/abc.jsonl" out
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$sess"
  _resumer 4243 w9:p2 "$sess"
  if out="$(_restart)"; then echo "restarted beside a live resumer"; orch_stub_teardown; return 1; fi
  assert_contains "$out" "w9:p2"
  orch_stub_teardown
}

test_restart_ignores_its_own_pane_resuming_the_session() {
  orch_stub_setup omp
  local sess="$T/sessions/abc.jsonl" out
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$sess"
  _resumer 4244 w1:p1 "$sess"
  out="$(_restart)" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_contains "$(_new_cmdline)" "--resume $sess"
  orch_stub_teardown
}

test_doctor_flags_two_live_processes_on_one_session() {
  orch_stub_setup omp
  source "$CEL_ROOT/lib/doctor.sh"
  _resumer 4245 w7:p4 "$T/one.jsonl"
  _resumer 4246 w8:p1 "$T/one.jsonl"
  _resumer 4247 w8:p2 "$T/two.jsonl"
  local out rc=0; out="$(doctor_shared_session_lines 2>&1)" || rc=$?
  assert_eq "$rc" "1"
  assert_contains "$out" "$T/one.jsonl"
  assert_contains "$out" "w7:p4"
  assert_contains "$out" "w8:p1"
  ! printf '%s' "$out" | grep -q two.jsonl || { echo "flagged a single resumer"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}


# Something that merely mentions --resume (a grep, an
# editor) is not an agent resuming the session.
test_session_resumers_ignore_processes_that_are_not_agents() {
  orch_stub_setup omp
  mkdir -p "$PROC/4251"
  printf '%s\0' grep -- --resume "$T/old.jsonl" > "$PROC/4251/cmdline"
  printf 'HERDR_PANE_ID=w7:p4\0' > "$PROC/4251/environ"
  _resumer 4252 w8:p1 "$T/old.jsonl"
  local out; out="$(run_session_resumers)"
  ! printf '%s' "$out" | grep -q 4251 || { echo "counted grep: $out"; orch_stub_teardown; return 1; }
  assert_contains "$out" "4252"
  orch_stub_teardown
}

# A launcher and the agent it starts both carry --session (OpenCode's TUI
# child): one holder. Two unrelated processes on the same session: two.
test_session_resumers_count_a_child_of_the_holder_once_but_separate_holders_twice() {
  orch_stub_setup omp
  _resumer 4300 w8:p1 "$T/old.jsonl"; printf 'PPid:\t50\n' > "$PROC/4300/status"
  _resumer 4301 w8:p1 "$T/old.jsonl"; printf 'PPid:\t4300\n' > "$PROC/4301/status"
  local out; out="$(run_session_resumers)"
  assert_eq "$(printf '%s\n' "$out" | grep -c "$T/old.jsonl")" 1
  assert_contains "$out" "4300"
  _resumer 4400 w9:p1 "$T/old.jsonl"; printf 'PPid:\t60\n' > "$PROC/4400/status"
  out="$(run_session_resumers)"
  assert_eq "$(printf '%s\n' "$out" | grep -c "$T/old.jsonl")" 2
  # a descendant of the holder in ANOTHER pane is a second writer
  _resumer 4302 w7:p2 "$T/old.jsonl"; printf 'PPid:\t4301\n' > "$PROC/4302/status"
  out="$(run_session_resumers)"
  assert_eq "$(printf '%s\n' "$out" | grep -c "$T/old.jsonl")" 3
  assert_contains "$out" "4302"
  orch_stub_teardown
}

# Two launches racing before either agent is in /proc. The
# first claims the session; the second, inside the claim window, is refused.
test_session_claim_refuses_a_second_launch_inside_the_window() {
  orch_stub_setup omp
  export CEL_ORCH_SESSIONS="$T/sessions.json"
  _run_session_claim "$T/old.jsonl" || { echo "first claim refused"; orch_stub_teardown; return 1; }
  if _run_session_claim "$T/old.jsonl" 2>/dev/null; then echo "second claim granted"; orch_stub_teardown; return 1; fi
  _run_session_claim "$T/other.jsonl" || { echo "unrelated session refused"; orch_stub_teardown; return 1; }
  CEL_SESSION_CLAIM_SECS=0 _run_session_claim "$T/old.jsonl" || { echo "expired claim still held"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

# A claim store whose lock is held past the wait is unknown, not free: the
# claim fails closed (rc 2) and writes nothing, and the launch is refused.
test_session_claim_under_a_held_lock_is_fail_safe() {
  orch_stub_setup omp
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$T/s.jsonl"
  local f lock hfd rc=0 out
  f="$(_run_session_claim_file "$T/s.jsonl")"
  mkdir -p "$(dirname "$f")"; lock="$(dirname "$f")/.lock"
  exec {hfd}>"$lock"; flock "$hfd"
  CEL_SESSION_CLAIM_LOCK_WAIT=1 _run_session_claim "$T/s.jsonl" || rc=$?
  if out="$(CEL_SESSION_CLAIM_LOCK_WAIT=1 _restart)"; then
    exec {hfd}>&-; echo "launched without the claim lock: $out"; orch_stub_teardown; return 1
  fi
  exec {hfd}>&-
  assert_eq "$rc" 2
  [ ! -e "$f" ] || { echo "claimed without the lock: $(cat "$f")"; orch_stub_teardown; return 1; }
  assert_contains "$out" "session claim store is unavailable"
  orch_stub_teardown
}

# A same-pane relaunch refreshes the claim; the older launch's failure trap
# must not delete that newer claim, only its own.
test_session_release_of_a_superseded_claim_is_fail_safe() {
  orch_stub_setup omp
  export CEL_ORCH_SESSIONS="$T/sessions.json"
  local f old new
  f="$(_run_session_claim_file "$T/old.jsonl")"
  _run_session_claim "$T/old.jsonl" w1:p1 || { echo "first claim refused"; orch_stub_teardown; return 1; }
  old="$_RUN_SESSION_CLAIM_TOKEN"
  _run_session_claim "$T/old.jsonl" w1:p1 || { echo "same-pane claim refused"; orch_stub_teardown; return 1; }
  new="$_RUN_SESSION_CLAIM_TOKEN"
  [ -n "$old" ] && [ "$old" != "$new" ] || { echo "claims not token-bound: '$old' '$new'"; orch_stub_teardown; return 1; }
  _run_session_release "$T/old.jsonl" "$old"
  [ -e "$f" ] || { echo "stale release deleted the newer claim"; orch_stub_teardown; return 1; }
  if _run_session_claim "$T/old.jsonl" w2:p1; then echo "newer claim no longer held"; orch_stub_teardown; return 1; fi
  _run_session_release "$T/old.jsonl" "$new"
  [ ! -e "$f" ] || { echo "owner release left its claim"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

# A box with no flock(1) claims as it did before the lock existed: unlocked,
# but still one claim per session - no lock binary is not a held lock.
test_session_claim_with_no_flock_still_claims_and_releases() {
  orch_stub_setup omp
  source "$CEL_ROOT/tests/lib/no-flock.sh"
  export CEL_ORCH_SESSIONS="$T/sessions.json"
  local f tok rc=0 path; f="$(_run_session_claim_file "$T/old.jsonl")"; path="$(no_flock_path "$T")"
  PATH="$path" _run_session_claim "$T/old.jsonl" w1:p1 || rc=$?
  assert_eq "$rc" 0
  tok="$_RUN_SESSION_CLAIM_TOKEN"
  rc=0; PATH="$path" _run_session_claim "$T/old.jsonl" w2:p1 || rc=$?
  assert_eq "$rc" 1
  PATH="$path" _run_session_release "$T/old.jsonl" "$tok"
  [ ! -e "$f" ] || { echo "release without flock left the claim"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

# A launch that fails after claiming its session gives the claim
# back, so a retry a few seconds later is not refused for sixty of them.
test_failed_restart_releases_its_session_claim() {
  orch_stub_setup omp
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$T/s.jsonl"
  touch "$T/fail-start"
  local out
  if out="$(_restart)"; then echo "a failed start succeeded"; orch_stub_teardown; return 1; fi
  rm -f "$T/fail-start" "$T/gone"
  out="$(_restart)" || { echo "retry refused: $out"; orch_stub_teardown; return 1; }
  assert_contains "$(_new_cmdline)" "--resume $T/s.jsonl"
  orch_stub_teardown
}

# Restarting the same pane twice in a minute is the pane replacing
# itself, not a second resumer; its own claim must not refuse it.
test_restart_of_the_same_pane_is_not_refused_by_its_own_claim() {
  orch_stub_setup omp
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$T/s.jsonl"
  local out
  out="$(_restart)" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  # the agent it started runs in that pane, as herdr's would
  printf 'HERDR_PANE_ID=w1:p1\0' >> "$PROC/9999/environ"
  rm -f "$T/gone"
  out="$(_restart)" || { echo "second restart refused: $out"; orch_stub_teardown; return 1; }
  orch_stub_teardown
}

# A lane recorded on omp and restarted onto another runtime (Claude) never
# resumes the omp transcript: the restart starts fresh, and says so.
test_restart_onto_another_runtime_starts_fresh_instead_of_resuming() {
  orch_stub_setup claude
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$T/sessions/abc.jsonl" omp
  local out; out="$(_restart)" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_contains "$(cat "$HLOG")" "agent start widget-orch --kind claude --pane w1:p1"
  ! _new_cmdline | grep -q -- "--resume" || { echo "resumed an omp session into claude: $(_new_cmdline)"; orch_stub_teardown; return 1; }
  assert_contains "$out" "last ran on omp"
  assert_contains "$out" "starting fresh"
  orch_stub_teardown
}

# The Rex lane in the report: the receipt names the omp runtime; restarting
# it onto claude replaces the same terminal without resuming that file.
test_rex_lane_restart_onto_claude_does_not_resume_the_omp_receipt() {
  orch_stub_setup claude
  local out
  out="$(
    _run_orch_agent() { printf 'widget-solo\trex/session:fixture/block:fixture\tidle\t%s\tomp\n' "$ORCH_STUB_T/s/parent.jsonl"; }
    AGENT_ARGS=()
    _run_resume_resolve orchestrator widget-solo "$T/ws/repos/widget" claude '' 1 0 0 1 relaunch adopt 2>&1
    printf 'RESUME=%s RESTART=%s ARGS=%s\n' "$RESUME_SESSION" "$RESTART_PANE" "${AGENT_ARGS[*]}"
  )" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_eq "$(printf '%s\n' "$out" | tail -1)" "RESUME= RESTART=rex/session:fixture/block:fixture ARGS="
  ! printf '%s' "$out" | grep -q -- "--resume" || { echo "resumed: $out"; orch_stub_teardown; return 1; }
  assert_contains "$out" "starting fresh"
  orch_stub_teardown
}

# Over an absent agent the session map supplies the session; it carries the
# runtime that wrote it, and only that runtime resumes it.
test_run_over_absent_agent_never_resumes_another_runtimes_session() {
  orch_stub_setup claude
  printf '{"result":{"agents":[]}}\n' > "$T/roster.json"
  local out cwd="$T/ws/repos/widget" native=6b90062c-f7b9-4cf4-859c-6bba6e90df1d
  _run_sessions_record "$cwd" "$T/old.jsonl" omp
  out="$( (cd "$T/ws" && cmd_run orchestrator --dry-run) 2>&1)"
  ! printf '%s' "$out" | grep -q -- "--resume" || { echo "resumed omp into claude: $out"; orch_stub_teardown; return 1; }
  assert_contains "$out" "starting fresh"
  assert_eq "$(_run_sessions_last "$cwd")" "$T/old.jsonl"
  # A record written before runtimes were kept: an omp path is still no
  # Claude session id.
  jq -n --arg c "$cwd" --arg s "$T/old.jsonl" '{($c): $s}' > "$CEL_ORCH_SESSIONS"
  out="$( (cd "$T/ws" && cmd_run orchestrator --dry-run) 2>&1)"
  ! printf '%s' "$out" | grep -q -- "--resume" || { echo "resumed a legacy omp record into claude: $out"; orch_stub_teardown; return 1; }
  # The same runtime still resumes its own session.
  _run_sessions_record "$cwd" "$native" claude
  out="$( (cd "$T/ws" && cmd_run orchestrator --dry-run) 2>&1)"
  assert_contains "$out" "--resume $native"
  orch_stub_teardown
}

# A receipt that captured a subagent transcript before capture refused them
# resumes the session that ran the subagent, never the subagent's file.
test_restart_over_a_recorded_subagent_transcript_resumes_its_parent_session() {
  orch_stub_setup omp
  local parent="$T/sessions/2026-11-02T00-00-00-000Z_01abc.jsonl" sub out
  sub="${parent%.jsonl}/WidgetSyncTask.jsonl"
  mkdir -p "${parent%.jsonl}"; : > "$parent"; : > "$sub"
  orch_stub_roster widget-orch "$T/ws/repos/widget" idle "$sub"
  out="$(_restart)" || { printf '%s\n' "$out"; orch_stub_teardown; return 1; }
  assert_contains "$(_new_cmdline)" "--resume $parent "
  ! _new_cmdline | grep -q WidgetSyncTask || { echo "resumed the subagent: $(_new_cmdline)"; orch_stub_teardown; return 1; }
  assert_eq "$(_run_sessions_last "$T/ws/repos/widget")" "$parent"
  orch_stub_teardown
}
