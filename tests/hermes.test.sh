# shellcheck shell=bash
# `cel hermes` (lib/hermes.sh): a task handed to Hermes over A2A, and checked on.
# The Hermes box is a stand-in. CEL_HERMES_SSH and CEL_HERMES_SCP name stubs
# that log what they were given. A remote command that is not the A2A call runs
# under a fake home, so the result folder a message names is a real folder that
# a test fills in; the A2A call answers with the reply the test set. The caller
# is a real `cel` with its real runtime, so `cel inbox whoami` names the alias.
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

TIMEOUT_TEXT="[agent did not reply in time]"

_hf_stubs() { # the ssh and scp stand-ins, in $STUB
  cat > "$STUB/ssh" <<'SH'
#!/bin/bash
# The ssh stand-in. Its last word is the remote command. The A2A call (a curl)
# takes the token from the first line of stdin and the body after it; any other
# remote command runs under the fake home, where the Hermes box's files are.
s="$HERMES_STUB"
printf '%s\n' "$*" >> "$s/argv.log"
last="${*: -1}"
case "$last" in
  *curl*)
    n=$(( $(cat "$s/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$s/calls"
    IFS= read -r tok; printf '%s' "$tok" > "$s/token.$n"
    cat > "$s/body.$n"
    cat "$s/reply" ;;
  *) HOME="$s/home" bash -c "$last" </dev/null ;;
esac
SH
  cat > "$STUB/scp" <<'SH'
#!/bin/bash
# The scp stand-in: the source is the word before the destination.
s="$HERMES_STUB"
src="${*: -2:1}"; dst="${*: -1}"; name="${dst##*/}"
printf '%s\n' "$*" >> "$s/scp.log"
cp -- "$src" "$s/copied/$name"
mkdir -p "$s/home/.hermes/a2a-briefs"; cp -- "$src" "$s/home/.hermes/a2a-briefs/$name"
SH
  chmod +x "$STUB/ssh" "$STUB/scp"
}

_hf_token() { # <alias> <token> -> that alias's Hermes token file, one line, 0600
  mkdir -p "$XDG_CONFIG_HOME/$1"
  ( umask 077; printf '%s\n' "$2" > "$XDG_CONFIG_HOME/$1/hermes-a2a.token" )
}
# This process is an agent launched as <alias>: the launch's environ, which cel reads
# for its parent, says so, and this process's own environment says the same.
_as() {
  mkdir -p "$T/proc/$$"
  printf 'CEL_ROLE=solo\0CEL_INBOX_ME=%s\0' "$1" > "$T/proc/$$/environ"
  export CEL_ROLE=solo CEL_INBOX_ME="$1" CEL_PROC_DIR="$T/proc"
}

# One test's homes and stand-ins: T, STUB, TOK (the caller alpha-orch's token)
# and BRIEF, a short brief. The runtime is installed, so `cel inbox whoami` works.
_hf() {
  T="$(mktemp -d)"
  export HOME="$T/home" XDG_DATA_HOME="$T/data" XDG_CONFIG_HOME="$T/config"
  mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME"
  rt_fixture_install || return 1
  _as alpha-orch
  STUB="$T/stub"; mkdir -p "$STUB/copied" "$STUB/home"; export HERMES_STUB="$STUB"
  _hf_stubs
  export CEL_HERMES_SSH="$STUB/ssh" CEL_HERMES_SCP="$STUB/scp"
  TOK="tok-$RANDOM$RANDOM$RANDOM"; _hf_token alpha-orch "$TOK"
  BRIEF="$T/brief.md"
  printf '# Compare the widget builds\n\nRead the two builds and say which is faster.\n' > "$BRIEF"
}
_hf_done() { rm -rf "$T"; }

# `cel hermes <args>` as the caller: OUT, ERR and RC.
_cel() {
  local rc=0
  "$CEL_ROOT/bin/cel" hermes "$@" >"$T/out" 2>"$T/err" || rc=$?
  RC=$rc
  OUT="$(cat "$T/out")"; ERR="$(cat "$T/err")"
  return "$rc"
}
# A call the test expects to be refused: RC holds the status it got.
_cel_refused() { _cel "$@" || true; }

# A Task as Hermes shapes it, and the reply to SendMessage (wrapped) and GetTask (bare).
_task() { # <id> <context> <A2A state> [status text] -> a Task
  jq -cn --arg id "$1" --arg ctx "$2" --arg st "$3" --arg tx "${4:-}" \
    '{id: $id, contextId: $ctx, status: ({state: $st} + (if $tx == "" then {} else {message: {role: "ROLE_AGENT", parts: [{text: $tx}]}} end))}'
}
_reply_send() { printf '{"jsonrpc":"2.0","id":1,"result":{"task":%s}}' "$(_task "$@")" > "$STUB/reply"; }
_reply_get() { printf '{"jsonrpc":"2.0","id":1,"result":%s}' "$(_task "$@")" > "$STUB/reply"; }

_body() { jq -c . "$STUB/body.$1"; } # the request body the stub received for the nth A2A call
_text() { _body "$1" | jq -r '.params.message.parts[0].text'; }
_calls() { cat "$STUB/calls" 2>/dev/null || echo 0; }
_result_dir() { printf '%s/home/.hermes/a2a-results/%s' "$STUB" "$1"; }
_status_dir() { printf '%s/cel/hermes/%s' "$XDG_DATA_HOME" "$1"; }

test_send_starts_a_new_session_each_time_with_a_fresh_message_and_no_context() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "compare builds" || { echo "$ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "task task-1" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "Task from alpha-orch: compare builds" || { echo "$OUT"; _hf_done; return 1; }
  _reply_send task-2 ctx-2 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "compare builds again" || { echo "$ERR"; _hf_done; return 1; }
  local a b
  a="$(_body 1)"; b="$(_body 2)"
  assert_eq "$(jq -r .method <<< "$a")" SendMessage || { _hf_done; return 1; }
  assert_eq "$(jq -r .params.message.role <<< "$a")" ROLE_USER || { _hf_done; return 1; }
  assert_eq "$(_text 1 | head -n1)" "Task from alpha-orch: compare builds" || { _hf_done; return 1; }
  assert_eq "$(jq -r '.params.message | has("contextId")' <<< "$a")" false || { _hf_done; return 1; }
  assert_eq "$(jq -r '.params.message | has("contextId")' <<< "$b")" false || { _hf_done; return 1; }
  local m1 m2
  m1="$(jq -r .params.message.messageId <<< "$a")"; m2="$(jq -r .params.message.messageId <<< "$b")"
  [[ "$m1" =~ ^[0-9a-f]{8}-[0-9a-f-]{27}$ ]] || { echo "messageId is not a fresh uuid: $m1"; _hf_done; return 1; }
  [ "$m1" != "$m2" ] || { echo "two sends reused one messageId"; _hf_done; return 1; }
  _hf_done
}

test_continue_sends_the_context_of_that_task_and_refuses_one_that_is_not_yours() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "first" || { echo "$ERR"; _hf_done; return 1; }
  _reply_send task-2 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "second" --continue task-1 || { echo "$ERR"; _hf_done; return 1; }
  assert_eq "$(_body 2 | jq -r .params.message.contextId)" ctx-1 || { _hf_done; return 1; }
  _reply_send task-3 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "third" --continue ctx-1 || { echo "$ERR"; _hf_done; return 1; }
  assert_eq "$(_body 3 | jq -r .params.message.contextId)" ctx-1 || { _hf_done; return 1; }
  # another caller's task is not one to continue, and an unknown id is refused
  mkdir -p "$(_status_dir beta-orch)"
  printf '{"task":"task-9","context":"ctx-9","key":"k9","state":"done"}\n' > "$(_status_dir beta-orch)/task-9.json"
  _cel_refused send --brief-file "$BRIEF" --continue task-9
  assert_eq "$RC" 1 || { _hf_done; return 1; }
  assert_contains "$OUT" "not one of your tasks" || { echo "$OUT"; _hf_done; return 1; }
  _cel_refused send --brief-file "$BRIEF" --continue task-404
  assert_eq "$RC" 1 || { _hf_done; return 1; }
  assert_eq "$(_calls)" 3 || { echo "a refused --continue reached Hermes"; _hf_done; return 1; }
  _hf_done
}

test_flags_that_name_a_token_or_another_agent_are_refused() {
  _hf || { _hf_done; return 1; }
  local rc=0
  _cel_refused send --brief-file "$BRIEF" --token "$TOK"; [ "$RC" -ne 0 ] || rc=1
  _cel_refused send --brief-file "$BRIEF" --alias beta-orch; [ "$RC" -ne 0 ] || rc=1
  _cel_refused send --brief-file "$BRIEF" --as beta-orch; [ "$RC" -ne 0 ] || rc=1
  _cel_refused send --brief-file "$BRIEF" --from beta-orch; [ "$RC" -ne 0 ] || rc=1
  _cel_refused send --brief-file "$BRIEF" --token-file "$XDG_CONFIG_HOME/alpha-orch/hermes-a2a.token"; [ "$RC" -ne 0 ] || rc=1
  [ "$rc" -eq 0 ] || { echo "a token or alias flag was accepted: $OUT $ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "takes no token" || { echo "$OUT"; _hf_done; return 1; }
  [ "$(_calls)" -eq 0 ] || { echo "a refused flag reached Hermes"; _hf_done; return 1; }
  _hf_done
}

test_the_token_is_the_callers_own_from_its_identity() {
  _hf || { _hf_done; return 1; }
  _hf_token beta-orch "tok-beta-$RANDOM$RANDOM"
  local beta; beta="$(cat "$XDG_CONFIG_HOME/beta-orch/hermes-a2a.token")"
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" || { echo "$ERR"; _hf_done; return 1; }
  assert_eq "$(cat "$STUB/token.1")" "$TOK" || { _hf_done; return 1; }
  _as beta-orch; _cel send --brief-file "$BRIEF" || { echo "$ERR"; _hf_done; return 1; }
  assert_eq "$(cat "$STUB/token.2")" "$beta" || { _hf_done; return 1; }
  # a caller with no Hermes token of its own is refused, and nothing is sent
  _as gamma-orch; _cel_refused send --brief-file "$BRIEF"
  assert_eq "$RC" 1 || { _hf_done; return 1; }
  assert_contains "$OUT" "no Hermes token for gamma-orch" || { echo "$OUT"; _hf_done; return 1; }
  assert_eq "$(_calls)" 2 || { _hf_done; return 1; }
  _hf_done
}

test_an_agent_cannot_speak_as_another_alias_than_its_launch() {
  _hf || { _hf_done; return 1; }
  _hf_token beta-orch "tok-beta-$RANDOM$RANDOM"
  # launched as alpha-orch, this process says it is beta-orch: refused, as cel's writing verbs refuse it
  mkdir -p "$T/proc/$$"
  printf 'CEL_ROLE=solo\0CEL_INBOX_ME=alpha-orch\0' > "$T/proc/$$/environ"
  export CEL_PROC_DIR="$T/proc"
  CEL_ROLE=solo CEL_INBOX_ME=beta-orch _cel_refused send --brief-file "$BRIEF"
  assert_eq "$RC" 1 || { _hf_done; return 1; }
  assert_contains "$OUT" "its launch" || { echo "OUT=[$OUT] ERR=[$ERR]"; _hf_done; return 1; }
  [ "$(_calls)" -eq 0 ] || { echo "a spoofed identity reached Hermes"; _hf_done; return 1; }
  _hf_done
}

test_cel_hermes_never_takes_a_token_path_or_a_brief_that_carries_one() {
  _hf || { _hf_done; return 1; }
  _cel_refused get "$XDG_CONFIG_HOME/alpha-orch/hermes-a2a.token"
  assert_eq "$RC" 1 || { _hf_done; return 1; }
  _cel_refused send --brief-file "$XDG_CONFIG_HOME/alpha-orch/hermes-a2a.token"
  assert_eq "$RC" 1 || { _hf_done; return 1; }
  assert_contains "$OUT" "Hermes token file" || { echo "$OUT"; _hf_done; return 1; }
  printf 'notes, with the token in them: %s\n' "$TOK" > "$T/leak.md"
  _cel_refused send --brief-file "$T/leak.md"
  assert_eq "$RC" 1 || { _hf_done; return 1; }
  assert_contains "$OUT" "carries this agent's Hermes token" || { echo "$OUT"; _hf_done; return 1; }
  [ "$(_calls)" -eq 0 ] || { echo "a token path or a leaking brief reached Hermes"; _hf_done; return 1; }
  _hf_done
}

test_the_token_never_reaches_argv_output_logs_or_the_status_file() {
  _hf || { _hf_done; return 1; }
  # a Hermes that echoes the token back in its reply must not show it either
  printf '{"jsonrpc":"2.0","id":1,"result":{"task":{"id":"task-1","contextId":"ctx-1","status":{"state":"TASK_STATE_FAILED","message":{"role":"ROLE_AGENT","parts":[{"text":"%s %s"}]}}}}}' "$TIMEOUT_TEXT" "$TOK" > "$STUB/reply"
  _cel send --brief-file "$BRIEF" --title "leak check" || { echo "$ERR"; _hf_done; return 1; }
  local all="$T/all"; : > "$all"
  printf '%s\n%s\n' "$OUT" "$ERR" >> "$all"
  _reply_get task-1 ctx-1 TASK_STATE_FAILED "the tool crashed after $TOK"
  _cel_refused get task-1
  printf '%s\n%s\n' "$OUT" "$ERR" >> "$all"
  _cel list
  printf '%s\n%s\n' "$OUT" "$ERR" >> "$all"
  cat "$STUB/argv.log" "$STUB/scp.log" "$STUB"/body.* "$(_status_dir alpha-orch)"/*.json >> "$all" 2>/dev/null || true
  if grep -qF -- "$TOK" "$all"; then
    echo "the caller's token appeared in output, argv, a body or the status file"; _hf_done; return 1
  fi
  assert_contains "$(cat "$all")" "<redacted>" || { echo "the echoed token was not scrubbed"; _hf_done; return 1; }
  _hf_done
}

test_send_reports_a_reply_timeout_as_working_and_says_how_to_check_back() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_FAILED "$TIMEOUT_TEXT"
  _cel send --brief-file "$BRIEF" --title "long job"
  assert_eq "$RC" 0 || { echo "$ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "state: working" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "cel hermes get task-1" || { echo "$OUT"; _hf_done; return 1; }
  _hf_done
}

test_get_says_done_with_the_result_once_the_result_folder_is_written_after_the_timeout() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_FAILED "$TIMEOUT_TEXT"
  _cel send --brief-file "$BRIEF" --title "long job" || { echo "$ERR"; _hf_done; return 1; }
  local key; key="$(jq -r .key "$(_status_dir alpha-orch)/task-1.json")"
  _cel get task-1
  assert_eq "$RC" 0 || { echo "$ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "working" || { echo "$OUT"; _hf_done; return 1; }
  mkdir -p "$(_result_dir "$key")"
  printf 'Build B is faster.\n' > "$(_result_dir "$key")/result.md"
  touch "$(_result_dir "$key")/done"
  _reply_get task-1 ctx-1 TASK_STATE_FAILED "$TIMEOUT_TEXT"
  _cel get task-1
  assert_eq "$RC" 0 || { echo "$ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "done: task task-1" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "Build B is faster." || { echo "$OUT"; _hf_done; return 1; }
  _hf_done
}

test_get_says_working_while_hermes_is_still_at_work_and_failed_for_a_real_failure() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" || { echo "$ERR"; _hf_done; return 1; }
  _reply_get task-1 ctx-1 TASK_STATE_WORKING
  _cel get task-1
  assert_eq "$RC" 0 || { _hf_done; return 1; }
  assert_contains "$OUT" "working" || { echo "$OUT"; _hf_done; return 1; }
  _reply_get task-1 ctx-1 TASK_STATE_FAILED "the tool crashed"
  _cel_refused get task-1
  assert_eq "$RC" 1 || { echo "a real failure was not reported as failed: $OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "failed: task task-1: the tool crashed" || { echo "$OUT"; _hf_done; return 1; }
  _hf_done
}

test_the_status_file_holds_the_task_context_title_sent_at_state_and_result_path() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "status fields" || { echo "$ERR"; _hf_done; return 1; }
  local f="$(_status_dir alpha-orch)/task-1.json"
  [ -f "$f" ] || { echo "no status file at $f"; _hf_done; return 1; }
  jq -e '.task == "task-1" and .context == "ctx-1" and .title == "status fields"
    and (.sent_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")) and .state == "working"
    and (.result | startswith("~/.hermes/a2a-results/")) and (.key | length > 0)' "$f" >/dev/null \
    || { echo "status file: $(cat "$f")"; _hf_done; return 1; }
  _hf_done
}

test_list_shows_the_callers_own_tasks_from_their_status_files() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "first one" || { _hf_done; return 1; }
  _reply_send task-2 ctx-2 TASK_STATE_COMPLETED
  _cel send --brief-file "$BRIEF" --title "second one" || { _hf_done; return 1; }
  mkdir -p "$(_status_dir beta-orch)"
  printf '{"task":"task-9","context":"ctx-9","key":"k9","state":"done","sent_at":"2026-12-01T00:00:00Z","title":"not yours"}\n' > "$(_status_dir beta-orch)/task-9.json"
  _cel list || { echo "$ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "task-1" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "first one" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "task-2" || { echo "$OUT"; _hf_done; return 1; }
  case "$OUT" in *task-9*|*"not yours"*) echo "another caller's task is listed"; _hf_done; return 1 ;; esac
  _hf_done
}

test_get_finds_a_send_that_was_interrupted_before_its_task_id_was_known_by_its_key() {
  _hf || { _hf_done; return 1; }
  mkdir -p "$(_status_dir alpha-orch)"
  local k=6f1c2a3b-4d5e-4f60-8a7b-9c0d1e2f3a4b
  printf '{"key":"%s","task":null,"context":null,"title":"killed send","sent_at":"2026-12-13T09:00:00Z","state":"sending","result":"~/.hermes/a2a-results/%s"}\n' "$k" "$k" \
    > "$(_status_dir alpha-orch)/$k.json"
  mkdir -p "$(_result_dir "$k")"
  printf 'Found it.\n' > "$(_result_dir "$k")/result.md"; touch "$(_result_dir "$k")/done"
  _cel get "$k"
  assert_eq "$RC" 0 || { echo "$ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "Found it." || { echo "$OUT"; _hf_done; return 1; }
  _hf_done
}

test_a_brief_over_50_kb_is_copied_whole_and_the_message_points_at_it() {
  _hf || { _hf_done; return 1; }
  head -c 61440 /dev/zero | tr '\0' 'x' > "$T/big.md"
  printf '\n' >> "$T/big.md"
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$T/big.md" --title "big brief" || { echo "$ERR"; _hf_done; return 1; }
  local key name
  key="$(jq -r .key "$(_status_dir alpha-orch)/task-1.json")"
  name="$(ls "$STUB/copied")"
  assert_eq "$name" "$key.md" || { _hf_done; return 1; }
  cmp -s "$STUB/copied/$name" "$T/big.md" || { echo "the copied brief is not the whole brief"; _hf_done; return 1; }
  _text 1 | grep -qF -- "~/.hermes/a2a-briefs/$key.md" || { echo "the message does not point at the copied brief"; _hf_done; return 1; }
  [ "$(wc -c < "$STUB/body.1")" -lt 4096 ] || { echo "the big brief went inline"; _hf_done; return 1; }
  _hf_done
}

test_a_brief_under_50_kb_is_sent_inline_in_the_message() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "small brief" || { echo "$ERR"; _hf_done; return 1; }
  [ ! -e "$STUB/scp.log" ] || { echo "a small brief was copied"; _hf_done; return 1; }
  _text 1 | grep -qF "Read the two builds and say which is faster." || { echo "the brief is not in the message"; _hf_done; return 1; }
  _hf_done
}

test_a_process_that_sheds_its_agent_role_is_refused_even_with_an_identity() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  # the identity is still alpha-orch, and its launch still says so: but a missing role proves nothing
  unset CEL_ROLE
  _cel_refused send --brief-file "$BRIEF"
  assert_eq "$RC" 1 || { _hf_done; return 1; }
  assert_contains "$OUT" "no agent role" || { echo "$OUT"; _hf_done; return 1; }
  [ "$(_calls)" -eq 0 ] || { echo "a process without its role reached Hermes"; _hf_done; return 1; }
  _hf_done
}
