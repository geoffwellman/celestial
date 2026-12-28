# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rex.sh"

_claude_native_setup() {
  CN_ROOT="$CEL_ROOT"; CN_DIR="$(mktemp -d)"
  mkdir -p "$CN_DIR/root/bin" "$CN_DIR/state" "$CN_DIR/cwd"
  ln -s "$CN_ROOT/lib" "$CN_DIR/root/lib"
  ln -s "$CN_ROOT/tools" "$CN_DIR/root/tools"
  cat > "$CN_DIR/root/bin/cel" <<'SH'
#!/bin/bash
if [ "$1 $2" = 'inbox read' ]; then
  [ ! -f "$CN_DIR/mail" ] || { cat "$CN_DIR/mail"; : > "$CN_DIR/mail"; }
  exit 0
fi
[ "$1 $2" = 'agent note' ] || exit 1
[ -z "${CN_NOTE_FAIL:-}" ] || exit 1
shift
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rex.sh"
cmd_sessions "$@"
SH
  chmod +x "$CN_DIR/root/bin/cel"
  export CN_DIR CEL_REX_STATE="$CN_DIR/state" CEL_REX_RECORD="$CN_DIR/state/lane.json" CEL_ORCH_SESSIONS="$CN_DIR/sessions.json"
  local pid="${BASHPID:-$$}" start
  start="$(_rex_pid_start "$pid")"
  jq -n --argjson pid "$pid" --arg start "$start" --arg cwd "$CN_DIR/cwd" \
    '{name:"product-lane",agent:"claude",role:"solo",backend:"rex",workspace:$cwd,cwd:$cwd,pid:$pid,pid_start:$start,agent_status:"working"}' > "$CEL_REX_RECORD"
  CN_NATIVE=6b90062c-f7b9-4cf4-859c-6bba6e90df1d
}
_claude_native_input() {
  jq -cn --arg n "$CN_NATIVE" --arg cwd "$CN_DIR/cwd" --arg event "$1" '{session_id:$n,cwd:$cwd,hook_event_name:$event,source:"startup"}'
}
_claude_native_hook() {
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" "${2:-}" <<<"$(_claude_native_input "$1")"
}
_claude_native_down() {
  rm -rf "$CN_DIR"
  unset CN_DIR CEL_REX_STATE CEL_REX_RECORD CEL_ORCH_SESSIONS
}

test_claude_native_hooks_use_real_session_and_runtime_ancestry() {
  _claude_native_setup
  local out
  out="$(_claude_native_hook SessionStart)"
  assert_eq "$out" ''
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" idle
  assert_eq "$(jq -r .agent_session.value "$CEL_REX_RECORD")" "$CN_NATIVE"
  assert_eq "$(jq -c --arg cwd "$CN_DIR/cwd" '.[$cwd]' "$CEL_ORCH_SESSIONS")" "$(jq -cn --arg s "$CN_NATIVE" '{session: $s, runtime: "claude"}')"
  _claude_native_hook UserPromptSubmit
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" working
  _claude_native_hook Stop idle
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" idle
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$(jq '.source="compact"' <<<"$(_claude_native_input SessionStart)")"
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" working
  _claude_native_down
}

test_claude_stop_keeps_working_for_mail_then_reports_idle_without_composer_writes() {
  _claude_native_setup
  local out
  printf 'mail arriving during the turn\n' > "$CN_DIR/mail"
  out="$(CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/inbox-stop.sh" <<<"$(_claude_native_input Stop)")"
  assert_eq "$(jq -r .decision <<<"$out")" block
  assert_contains "$(jq -r .reason <<<"$out")" 'mail arriving during the turn'
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" working
  out="$(CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/inbox-stop.sh" <<<"$(_claude_native_input Stop)")"
  assert_eq "$out" ''
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" idle
  _claude_native_down
}

test_claude_native_hook_ignores_invalid_foreign_and_subagent_identity() {
  _claude_native_setup
  local original payload
  original="$(cat "$CEL_REX_RECORD")"
  payload="$(_claude_native_input SessionStart)"
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$(jq '.agent_id="subagent"' <<<"$payload")"
  assert_eq "$(cat "$CEL_REX_RECORD")" "$original"
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$(jq '.cwd="/"' <<<"$payload")"
  assert_eq "$(cat "$CEL_REX_RECORD")" "$original"
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$(jq '.session_id="not-native"' <<<"$payload")"
  assert_eq "$(cat "$CEL_REX_RECORD")" "$original"
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<'not-json'
  assert_eq "$(cat "$CEL_REX_RECORD")" "$original"
  # A real but unrelated PID cannot be impersonated with an environment label.
  sleep 60 & local unrelated=$!
  local start; start="$(_rex_pid_start "$unrelated")"
  jq --argjson pid "$unrelated" --arg start "$start" '.pid=$pid | .pid_start=$start' <<<"$original" > "$CEL_REX_RECORD"
  _claude_native_hook SessionStart
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" working
  assert_eq "$(jq 'has("agent_session")' "$CEL_REX_RECORD")" false
  kill "$unrelated"; wait "$unrelated" 2>/dev/null || true
  _claude_native_down
}

test_claude_stop_failure_on_the_host_keeps_only_the_strict_reason_and_its_time() {
  _claude_native_setup
  local payload
  payload="$(jq -c '. + {error: "rate_limit", last_assistant_message: "API Error: Request rejected (429) · All credentials for model claude-opus-5-5 are cooling down (last error: rate_limit_error: the secret prompt text fixture-token-7f3)"}' <<<"$(_claude_native_input StopFailure)")"
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$payload"
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" error || { _claude_native_down; return 1; }
  assert_eq "$(jq -r .agent_error "$CEL_REX_RECORD")" "429 rate_limit" || { _claude_native_down; return 1; }
  assert_eq "$(jq -r '.ts | type' "$CEL_REX_RECORD")" number || { _claude_native_down; return 1; }
  assert_eq "$(jq -r .error_count "$CEL_REX_RECORD")" 1 || { _claude_native_down; return 1; }
  if grep -q 'secret prompt\|fixture-token-7f3' "$CEL_REX_RECORD"; then
    echo "the receipt keeps a part of the message body"; _claude_native_down; return 1
  fi
  _claude_native_down
}

test_claude_stop_failure_reads_a_400_that_arrives_as_unknown_by_its_api_error_text() {
  _claude_native_setup
  local payload
  payload="$(jq -c '. + {error: "unknown", last_assistant_message: "API Error: 400 {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"the secret prompt text\"}}"}' <<<"$(_claude_native_input StopFailure)")"
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$payload"
  assert_eq "$(jq -r .agent_error "$CEL_REX_RECORD")" "400 invalid_request_error" || { _claude_native_down; return 1; }
  if grep -q 'secret prompt' "$CEL_REX_RECORD"; then echo "the receipt keeps the message body"; _claude_native_down; return 1; fi
  _claude_native_down
}

test_claude_stop_failure_text_that_does_not_begin_with_api_error_is_never_read() {
  _claude_native_setup
  local payload
  payload="$(jq -c '. + {error: "rate_limit", last_assistant_message: "Please run /login with fixture-token-7f3"}' <<<"$(_claude_native_input StopFailure)")"
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$payload"
  assert_eq "$(jq -r .agent_error "$CEL_REX_RECORD")" rate_limit || { _claude_native_down; return 1; }
  if grep -q 'fixture-token-7f3' "$CEL_REX_RECORD"; then echo "the receipt keeps the text"; _claude_native_down; return 1; fi
  _claude_native_down
}

test_claude_failed_state_note_is_kept_for_the_watcher_and_a_newer_state_replaces_it() {
  _claude_native_setup
  local payload pending="$CEL_REX_RECORD.pending-state"
  payload="$(jq -c '. + {error: "rate_limit", last_assistant_message: "API Error: Request rejected (429)"}' <<<"$(_claude_native_input StopFailure)")"
  CN_NOTE_FAIL=1 CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$payload"
  [ -f "$pending" ] || { echo "the refused note is not kept"; _claude_native_down; return 1; }
  assert_eq "$(jq -r .state "$pending")" error || { _claude_native_down; return 1; }
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" working || { _claude_native_down; return 1; }
  _claude_native_hook Stop idle
  [ ! -e "$pending" ] || { echo "a newer state did not replace the kept one"; _claude_native_down; return 1; }
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" idle
  _claude_native_down
}

# TWO HOOKS, FINISHING OUT OF ORDER. The prompt's hook is slow; the turn has failed at once, and that note was refused and kept.
# The older hook must not take its place, write "working" and remove it: the error would be lost and the agent working for good.
test_claude_a_slow_older_hook_never_takes_the_place_of_a_newer_kept_error() {
  _claude_native_setup
  local payload pending="$CEL_REX_RECORD.pending-state"
  payload="$(jq -c '. + {error: "unknown", last_assistant_message: "API Error: 400 invalid_request_error"}' <<<"$(_claude_native_input StopFailure)")"
  CN_NOTE_FAIL=1 CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$payload"
  # the kept error is newer than the hook that ends now
  jq -c '.seq = "9000000000000000000"' "$pending" > "$pending.t" && mv "$pending.t" "$pending"
  _claude_native_hook UserPromptSubmit
  [ -f "$pending" ] || { echo "the newer error is gone"; _claude_native_down; return 1; }
  assert_eq "$(jq -r '[.state, .error] | join(" ")' "$pending")" "error 400 invalid_request_error" || { _claude_native_down; return 1; }
  # one that another runtime left is no newer state of this one
  jq -c '.pid_start = "1"' "$pending" > "$pending.t" && mv "$pending.t" "$pending"
  _claude_native_hook Stop idle
  [ ! -e "$pending" ] || { echo "another runtime's note stood in the way"; _claude_native_down; return 1; }
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" idle || { _claude_native_down; return 1; }
  _claude_native_down
}

test_claude_idle_at_session_start_keeps_an_error_and_a_turn_that_ends_well_clears_it() {
  _claude_native_setup
  local payload
  payload="$(jq -c '. + {error: "rate_limit", last_assistant_message: "API Error: Request rejected (429)"}' <<<"$(_claude_native_input StopFailure)")"
  CEL_ROOT="$CN_DIR/root" bash "$CN_ROOT/tools/hooks/claude-session.sh" <<<"$payload"
  _claude_native_hook SessionStart
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" error || { _claude_native_down; return 1; }
  assert_eq "$(jq -r .agent_error "$CEL_REX_RECORD")" "429 rate_limit" || { _claude_native_down; return 1; }
  assert_eq "$(jq -r .error_count "$CEL_REX_RECORD")" 1 || { _claude_native_down; return 1; }
  _claude_native_hook UserPromptSubmit
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" working || { _claude_native_down; return 1; }
  assert_eq "$(jq -r .error_count "$CEL_REX_RECORD")" 1 || { _claude_native_down; return 1; }
  _claude_native_hook Stop idle
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" idle || { _claude_native_down; return 1; }
  assert_eq "$(jq -r '[has("agent_error"), has("error_count"), has("error_since")] | any' "$CEL_REX_RECORD")" false || { _claude_native_down; return 1; }
  _claude_native_down
}

# THE HOOK AND THE WATCHER MAY WRITE ONE STATE TWICE, AND LATE. The note carries the number the hook took when it began:
# the same number again changes nothing (one failure is one), and an older one never goes over a newer.
test_claude_a_state_written_twice_counts_once_and_a_late_one_does_not_go_over_a_newer() {
  _claude_native_setup
  local cel="$CN_DIR/root/bin/cel" pid; pid="$(jq -r .pid "$CEL_REX_RECORD")"
  _cn_note() { CEL_ROOT="$CN_DIR/root" "$cel" agent note "$pid" "$1" "$CN_NATIVE" "$2" "" "" "" "$3"; }
  _cn_note error "429 rate_limit" 1000000000000000005
  _cn_note error "429 rate_limit" 1000000000000000005 || { echo "the second write of one state was refused"; _claude_native_down; return 1; }
  assert_eq "$(jq -r .error_count "$CEL_REX_RECORD")" 1 || { echo "one failure was counted twice"; _claude_native_down; return 1; }
  _cn_note idle "" 1000000000000000007
  _cn_note working "" 1000000000000000006
  assert_eq "$(jq -r .agent_status "$CEL_REX_RECORD")" idle || { echo "a late note went over a newer one"; _claude_native_down; return 1; }
  _claude_native_down
}

test_the_host_note_records_the_time_of_every_note() {
  _claude_native_setup
  _claude_native_hook SessionStart
  assert_eq "$(jq -r '.ts | type' "$CEL_REX_RECORD")" number
  _claude_native_down
}
