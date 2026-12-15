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
# The ssh stand-in. Its last word is the remote command. The A2A call runs on the box's
# side, under bash, with a curl stand-in on its PATH that keeps what a process list would
# show of it; any other remote command runs under the fake home, where the box's files are.
# The box's temporary folder is $STUB/tmp: a file the box makes for a call is found there.
s="$HERMES_STUB"
printf '%s\n' "$*" >> "$s/argv.log"
last="${*: -1}"
case "$last" in
  *curl*)
    n=$(( $(cat "$s/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$s/calls"
    HERMES_CALL="$n" PATH="$s/box-bin:$PATH" HOME="$s/home" TMPDIR="$s/tmp" bash -c "$last" ;;
  *) HOME="$s/home" TMPDIR="$s/tmp" bash -c "$last" </dev/null ;;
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
  mkdir -p "$STUB/box-bin"
  cat > "$STUB/box-bin/curl" <<'SH'
#!/bin/bash
# The curl stand-in on the Hermes box. Its config and body come on stdin (curl -K -): it keeps
# the argv a process list would show, and what arrived, decoded as curl reads it (the token,
# the body); then it answers from the reply the test set. A test that marks "real" gets the
# real curl, sent to the listener _hf_listen starts, so curl itself reads the config.
s="$HERMES_STUB"; n="$HERMES_CALL"
all="$*"
printf '%s\n' "$all" > "$s/curl-argv.$n"
if [ -e "$s/real" ]; then exec "$HERMES_REAL_CURL" --connect-to "127.0.0.1:9900:127.0.0.1:$(cat "$s/port")" "$@"; fi
cfg="$(cat)"
printf '%s\n' "$cfg" > "$s/curl-config.$n"
printf '%s' "$(printf '%s\n' "$cfg" | sed -n 's/^header = "Authorization: Bearer \(.*\)"$/\1/p')" > "$s/token.$n"
printf '%s' "$(printf '%s\n' "$cfg" | sed -n 's/^data-binary = "\(.*\)"$/\1/p')" | sed 's/\\\\/\x01/g; s/\\"/"/g; s/\x01/\\/g' > "$s/body.$n"
if [ -e "$s/slow" ] && [[ " $all " == *" -m "* ]]; then
  # a reply past the cap: the call gives up with no answer; with "audit" in the file, the box has logged the message,
  # as Hermes's audit() does: the first 500 code points of the text ("summary": text[:500], a2a security.py)
  if grep -q audit "$s/slow"; then
    mkdir -p "$s/home/.hermes"
    jq -cn --arg t "$(jq -r '.params.message.parts[0].text' "$s/body.$n")" --arg p "${HERMES_PEER:-alpha-orch}" \
      '{ts: 1, direction: "inbound", peer: $p, task_id: "task-9", summary: ($t | .[0:500])}' >> "$s/home/.hermes/a2a_audit.jsonl"
  fi
  exit 28
fi
# a connection cut mid-call: the remote shell is killed, so no trap of its own can run
if [ -e "$s/hup" ]; then kill -KILL "$PPID"; exit 137; fi
cat "$s/reply"
SH
  chmod +x "$STUB/box-bin/curl"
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
  STUB="$T/stub"; mkdir -p "$STUB/copied" "$STUB/home" "$STUB/tmp"; export HERMES_STUB="$STUB"
  HERMES_REAL_CURL="$(command -v curl)"; export HERMES_REAL_CURL
  _hf_stubs
  export CEL_HERMES_SSH="$STUB/ssh" CEL_HERMES_SCP="$STUB/scp"
  TOK="tok-$RANDOM$RANDOM$RANDOM"; _hf_token alpha-orch "$TOK"
  BRIEF="$T/brief.md"
  printf '# Compare the widget builds\n\nRead the two builds and say which is faster.\n' > "$BRIEF"
}
# The listener a test marks "real" points the real curl at: one HTTP server on 127.0.0.1 that
# records each POST's Authorization and body in $STUB/received.json, and answers with $STUB/reply.
_hf_listen() {
  cat > "$STUB/listen.py" <<'PY'
import http.server, json, os, sys
stub = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode()
        with open(os.path.join(stub, "received.json"), "a") as f:
            f.write(json.dumps({"auth": self.headers.get("Authorization"), "body": body}) + "\n")
        reply = open(os.path.join(stub, "reply"), "rb").read()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(os.path.join(stub, "port"), "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
  python3 "$STUB/listen.py" "$STUB" >/dev/null 2>&1 &
  HERMES_SRV=$!; export HERMES_SRV
  local i=0
  while [ ! -s "$STUB/port" ] && [ "$i" -lt 50 ]; do /bin/sleep 0.1; i=$((i + 1)); done
  [ -s "$STUB/port" ]
}
_hf_done() { [ -z "${HERMES_SRV:-}" ] || kill "$HERMES_SRV" 2>/dev/null; rm -rf "$T"; }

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

# A carriage return or a tab inside the token would cut curl's header there and send no body: refused,
# naming the file, and nothing goes to Hermes.
test_a_token_with_a_control_character_inside_is_refused_and_nothing_is_sent() {
  _hf || { _hf_done; return 1; }
  _hf_token beta-orch "ab"$'\r'"cd"
  _as beta-orch; _cel_refused send --brief-file "$BRIEF"
  assert_eq "$RC" 1 || { _hf_done; return 1; }
  assert_contains "$OUT" "control character" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "beta-orch/hermes-a2a.token" || { echo "$OUT"; _hf_done; return 1; }
  assert_eq "$(_calls)" 0 || { _hf_done; return 1; }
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

test_a_launch_that_names_no_mailbox_is_refused_even_from_another_products_folder() {
  _hf || { _hf_done; return 1; }
  # a product's folder that cel inbox whoami would name, and a token for the alias it names
  mkdir -p "$T/ws/repos/beta-product"
  printf 'name: ws\n' > "$T/ws/workspace.yaml"
  printf 'workspaces:\n  ws: {path: "%s/ws"}\n' "$T" > "$T/registry.yaml"
  export CEL_REGISTRY="$T/registry.yaml"
  _hf_token beta-product-orch "tok-beta-$RANDOM$RANDOM"
  # the launch and this process name no mailbox: a role alone, and the folder decides
  mkdir -p "$T/proc/$$"; printf 'CEL_ROLE=solo\0' > "$T/proc/$$/environ"
  export CEL_PROC_DIR="$T/proc"
  unset CEL_INBOX_ME
  cd "$T/ws/repos/beta-product" || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel_refused send --brief-file "$BRIEF"
  assert_eq "$RC" 1 || { echo "sent from a folder with no mailbox: $OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "CEL_INBOX_ME" || { echo "$OUT"; _hf_done; return 1; }
  [ "$(_calls)" -eq 0 ] || { echo "a launch with no mailbox reached Hermes"; _hf_done; return 1; }
  _hf_done
}

test_the_token_never_reaches_the_command_line_the_box_runs() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" || { echo "$ERR"; _hf_done; return 1; }
  # what the box's process list would show of the call: the token must not be in it
  if grep -qF -- "$TOK" "$STUB/curl-argv.1"; then
    echo "the token is on the Hermes box's curl command line: $(cat "$STUB/curl-argv.1")"; _hf_done; return 1
  fi
  if grep -qF -- "$TOK" "$STUB/argv.log"; then echo "the token is in the ssh command line"; _hf_done; return 1; fi
  # and the header still carries it, from the config curl was given
  assert_eq "$(cat "$STUB/token.1")" "$TOK" || { _hf_done; return 1; }
  _hf_done
}

test_get_scrubs_a_done_result_that_carries_the_token() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" || { echo "$ERR"; _hf_done; return 1; }
  local key; key="$(jq -r .key "$(_status_dir alpha-orch)/task-1.json")"
  mkdir -p "$(_result_dir "$key")"
  printf 'The build used %s and is faster.\n' "$TOK" > "$(_result_dir "$key")/result.md"
  touch "$(_result_dir "$key")/done"
  _cel get task-1 || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "<redacted>" || { echo "$OUT"; _hf_done; return 1; }
  case "$OUT" in *"$TOK"*) echo "the result printed the token: $OUT"; _hf_done; return 1 ;; esac
  _hf_done
}

test_a_reply_slower_than_the_cap_returns_at_once_and_get_resolves_the_task_from_the_audit_log() {
  _hf || { _hf_done; return 1; }
  : > "$STUB/slow"
  _cel send --brief-file "$BRIEF" --title "slow job" || { echo "$OUT $ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "task id not yet known" || { echo "$OUT"; _hf_done; return 1; }
  local key
  key="$(ls "$(_status_dir alpha-orch)" | head -n1 | sed 's/\.json$//')"
  assert_contains "$OUT" "cel hermes get $key" || { echo "$OUT"; _hf_done; return 1; }
  _text 1 | grep -qF "Task key: $key" || { echo "the message does not carry its key"; _hf_done; return 1; }
  grep -q -- "-m 25" "$STUB/curl-argv.1" || { echo "the call was not capped: $(cat "$STUB/curl-argv.1")"; _hf_done; return 1; }
  # the box logged the message under its key, as Hermes does: no message id on the line
  mkdir -p "$STUB/home/.hermes"
  jq -cn --arg k "$key" '{ts: 1, direction: "inbound", peer: "alpha-orch", task_id: "task-9", summary: ("Task from alpha-orch: slow job\n\nTask key: " + $k)}' >> "$STUB/home/.hermes/a2a_audit.jsonl"
  rm -f "$STUB/slow"
  _reply_get task-9 ctx-9 TASK_STATE_WORKING
  _cel get "$key" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "task-9" || { echo "$OUT"; _hf_done; return 1; }
  [ -f "$(_status_dir alpha-orch)/task-9.json" ] || { echo "no task record after get"; _hf_done; return 1; }
  assert_eq "$(jq -r .context "$(_status_dir alpha-orch)/task-9.json")" ctx-9 || { _hf_done; return 1; }
  [ ! -e "$(_status_dir alpha-orch)/$key.json" ] || { echo "the pending record was kept"; _hf_done; return 1; }
  # a follow-up carries on the context get resolved
  _reply_send task-10 ctx-9 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "follow up" --continue task-9 || { echo "$OUT $ERR"; _hf_done; return 1; }
  assert_eq "$(_body 3 | jq -r .params.message.contextId)" ctx-9 || { _hf_done; return 1; }
  _hf_done
}

test_a_slow_reply_whose_task_the_box_already_logged_is_resolved_by_send_itself() {
  _hf || { _hf_done; return 1; }
  echo audit > "$STUB/slow"
  _cel send --brief-file "$BRIEF" --title "logged" || { echo "$OUT $ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "task task-9" || { echo "$OUT"; _hf_done; return 1; }
  [ -f "$(_status_dir alpha-orch)/task-9.json" ] || { echo "no task record"; _hf_done; return 1; }
  _hf_done
}

# The key fits in what Hermes logs: its audit summary keeps the message's first 500 code points, and
# the longest alias an agent has (32, as cel names it) and title (120) leave the key inside them, so send
# finds the task by it. (The doc's bound, 243, allows a 64-character alias as well.)
test_the_key_fits_in_hermess_audit_summary_with_the_longest_alias_and_title() {
  _hf || { _hf_done; return 1; }
  local me title end
  me="a$(printf 'b%.0s' $(seq 1 31))"; title="$(printf 'T%.0s' $(seq 1 120))"
  _as "$me"; _hf_token "$me" "$TOK"
  echo audit > "$STUB/slow"
  HERMES_PEER="$me" _cel send --brief-file "$BRIEF" --title "$title" || { echo "$OUT $ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "task task-9" || { echo "$OUT"; _hf_done; return 1; }
  end="$(_text 1 | jq -Rs '(index("Task key: ") + 46)')"
  [ "$end" -le 500 ] || { echo "the key ends at character $end, past Hermes's 500"; _hf_done; return 1; }
  _hf_done
}

test_the_output_names_no_hermes_home_path_a_caller_could_quote() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_FAILED "$TIMEOUT_TEXT"
  _cel send --brief-file "$BRIEF" --title "long job" || { echo "$ERR"; _hf_done; return 1; }
  case "$OUT" in *.hermes*) echo "send names the Hermes home: $OUT"; _hf_done; return 1 ;; esac
  _reply_get task-1 ctx-1 TASK_STATE_FAILED "$TIMEOUT_TEXT"
  _cel get task-1 || { echo "$ERR"; _hf_done; return 1; }
  case "$OUT" in *.hermes*) echo "get names the Hermes home: $OUT"; _hf_done; return 1 ;; esac
  _hf_done
}

test_a_refused_send_is_got_as_failed_with_its_reason_and_never_as_working() {
  _hf || { _hf_done; return 1; }
  printf '{"jsonrpc":"2.0","id":1,"error":{"message":"no such agent"}}' > "$STUB/reply"
  _cel_refused send --brief-file "$BRIEF" --title "refused"
  assert_eq "$RC" 1 || { echo "$OUT $ERR"; _hf_done; return 1; }
  local key
  key="$(ls "$(_status_dir alpha-orch)" | head -n1 | sed 's/\.json$//')"
  _cel_refused get "$key"
  assert_eq "$RC" 1 || { echo "get of a refused send: $OUT"; _hf_done; return 1; }
  case "$OUT" in *working*) echo "a refused send reads as working: $OUT"; _hf_done; return 1 ;; esac
  assert_contains "$OUT" "failed" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "no such agent" || { echo "$OUT"; _hf_done; return 1; }
  _hf_done
}

test_an_unknown_send_is_got_as_unknown_when_no_audit_line_names_it() {
  _hf || { _hf_done; return 1; }
  printf 'not json\n' > "$STUB/reply"
  _cel_refused send --brief-file "$BRIEF" --title "garbled"
  assert_eq "$RC" 1 || { echo "$OUT $ERR"; _hf_done; return 1; }
  local key
  key="$(ls "$(_status_dir alpha-orch)" | head -n1 | sed 's/\.json$//')"
  _cel_refused get "$key"
  case "$OUT" in *working*) echo "an unknown send reads as working: $OUT"; _hf_done; return 1 ;; esac
  assert_contains "$OUT" "unknown" || { echo "$OUT"; _hf_done; return 1; }
  _hf_done
}

# NO TOKEN IS LEFT ON THE BOX HOWEVER THE CALL ENDS: the token and the body come down the
# connection as curl's config, so the box makes no file for the call. Nothing holds the token
# after a success, a refusal, or a connection cut short (the remote shell killed, no trap runs).
_no_token_on_box() { # -> 0 when no file the box keeps for the call holds the token
  ! grep -rlF -- "$TOK" "$STUB/tmp" "$STUB/home" 2>/dev/null | grep -q .
}
test_no_token_is_left_on_the_box_however_the_call_ends() {
  _hf || { _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "success" || { echo "$ERR"; _hf_done; return 1; }
  _no_token_on_box || { echo "a successful call left the token on the box"; _hf_done; return 1; }
  printf '{"jsonrpc":"2.0","id":1,"error":{"message":"no such agent"}}' > "$STUB/reply"
  _cel_refused send --brief-file "$BRIEF" --title "refused"
  _no_token_on_box || { echo "a refused call left the token on the box"; _hf_done; return 1; }
  : > "$STUB/hup"
  _cel_refused send --brief-file "$BRIEF" --title "cut short"
  rm -f "$STUB/hup"
  _no_token_on_box || { echo "a call cut short left the token on the box"; _hf_done; return 1; }
  _hf_done
}

# A TOKEN WITH A DOUBLE QUOTE OR A BACKSLASH IS SENT EXACTLY: the real curl reads the config the
# call makes, and the listener - the box's side of the call - receives the token and the body as written.
test_a_token_with_a_double_quote_or_a_backslash_is_sent_exactly() {
  _hf || { _hf_done; return 1; }
  local tok='tok"q\x' brief="$T/quoted.md" got
  _hf_token alpha-orch "$tok"
  printf 'Quotes " and back\\slash in the brief.\n' > "$brief"
  _hf_listen || { echo "the listener did not start"; _hf_done; return 1; }
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  touch "$STUB/real"
  _cel send --brief-file "$brief" --title "quoted" || { echo "$OUT $ERR"; _hf_done; return 1; }
  got="$(tail -n 1 "$STUB/received.json")"
  assert_eq "$(jq -r .auth <<< "$got")" "Bearer $tok" || { echo "$got"; _hf_done; return 1; }
  assert_contains "$(jq -r '.body | fromjson | .params.message.parts[0].text' <<< "$got")" 'Quotes " and back\slash in the brief.' || { _hf_done; return 1; }
  _hf_done
}

# THE KEY'S SPAN: the task key is on the message's second line, so with the longest title --title
# takes (120 characters) it still ends within 59 + alias + title characters - the span docs/hermes.md states.
test_a_long_title_keeps_the_task_key_inside_the_span_the_doc_states() {
  _hf || { _hf_done; return 1; }
  local title key text alias=alpha-orch span
  title="$(head -c 120 /dev/zero | tr '\0' 't')"
  _reply_send task-1 ctx-1 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "$title" || { echo "$ERR"; _hf_done; return 1; }
  key="$(jq -r .key "$(_status_dir alpha-orch)/task-1.json")"
  text="$(_text 1)"
  span=$((59 + ${#alias} + ${#title}))
  [[ "${text:0:span}" == *"Task key: $key"* ]] || { echo "the key is not within $span characters: ${text:0:span}"; _hf_done; return 1; }
  _hf_done
}

# CONTINUING STRAIGHT AFTER A SEND: a send whose reply passed the cap knows the task id from the
# box's audit log but not its context, so --continue asks Hermes for the task's context first.
test_continue_straight_after_a_send_that_passed_the_reply_cap_gets_the_context() {
  _hf || { _hf_done; return 1; }
  echo audit > "$STUB/slow"
  _cel send --brief-file "$BRIEF" --title "long job" || { echo "$OUT $ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "task task-9" || { echo "$OUT"; _hf_done; return 1; }
  rm -f "$STUB/slow"
  _reply_get task-9 ctx-9 TASK_STATE_WORKING
  _cel send --brief-file "$BRIEF" --title "follow up" --continue task-9 || { echo "$OUT $ERR"; _hf_done; return 1; }
  assert_eq "$(_body 2 | jq -r .method)" GetTask || { _hf_done; return 1; }
  assert_eq "$(_body 3 | jq -r .params.message.contextId)" ctx-9 || { _hf_done; return 1; }
  assert_eq "$(_calls)" 3 || { _hf_done; return 1; }
  _hf_done
}

test_a_mapped_key_whose_get_task_says_the_reply_timed_out_reads_working_until_a_done_file_reads_done() {
  _hf || { _hf_done; return 1; }
  : > "$STUB/slow"
  _cel send --brief-file "$BRIEF" --title "long job" || { echo "$OUT $ERR"; _hf_done; return 1; }
  local key
  key="$(ls "$(_status_dir alpha-orch)" | head -n1 | sed 's/\.json$//')"
  rm -f "$STUB/slow"
  mkdir -p "$STUB/home/.hermes"
  jq -cn --arg k "$key" '{ts: 1, direction: "inbound", peer: "alpha-orch", task_id: "task-9", summary: ("Task from alpha-orch: long job\n\nTask key: " + $k)}' >> "$STUB/home/.hermes/a2a_audit.jsonl"
  _reply_get task-9 ctx-9 TASK_STATE_FAILED "$TIMEOUT_TEXT"
  _cel get "$key" || { echo "$OUT $ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "working: task task-9" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "A2A stopped waiting at 900 s; Hermes is still on it" || { echo "$OUT"; _hf_done; return 1; }
  case "$OUT" in *"failed:"*) echo "a timed-out reply reads as failed: $OUT"; _hf_done; return 1 ;; esac
  mkdir -p "$(_result_dir "$key")"
  printf 'Build B is faster.\n' > "$(_result_dir "$key")/result.md"
  touch "$(_result_dir "$key")/done"
  _cel get task-9 || { echo "$OUT $ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "done: task task-9" || { echo "$OUT"; _hf_done; return 1; }
  assert_contains "$OUT" "Build B is faster." || { echo "$OUT"; _hf_done; return 1; }
  _hf_done
}

test_a_mapped_key_whose_get_task_says_another_failure_reads_failed_with_its_reason() {
  _hf || { _hf_done; return 1; }
  : > "$STUB/slow"
  _cel send --brief-file "$BRIEF" --title "crashing job" || { echo "$OUT $ERR"; _hf_done; return 1; }
  local key
  key="$(ls "$(_status_dir alpha-orch)" | head -n1 | sed 's/\.json$//')"
  rm -f "$STUB/slow"
  mkdir -p "$STUB/home/.hermes"
  jq -cn --arg k "$key" '{ts: 1, direction: "inbound", peer: "alpha-orch", task_id: "task-9", summary: ("Task from alpha-orch: crashing job\n\nTask key: " + $k)}' >> "$STUB/home/.hermes/a2a_audit.jsonl"
  _reply_get task-9 ctx-9 TASK_STATE_FAILED "the tool crashed"
  _cel_refused get "$key"
  assert_eq "$RC" 1 || { echo "a real failure did not exit 1: $OUT $ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "failed: task task-9: the tool crashed" || { echo "$OUT"; _hf_done; return 1; }
  case "$OUT" in *working*) echo "a real failure reads as working: $OUT"; _hf_done; return 1 ;; esac
  _hf_done
}

test_a_key_logged_under_another_peer_is_not_this_callers_task() {
  _hf || { _hf_done; return 1; }
  : > "$STUB/slow"
  _cel send --brief-file "$BRIEF" --title "mine" || { echo "$OUT $ERR"; _hf_done; return 1; }
  local key
  key="$(ls "$(_status_dir alpha-orch)" | head -n1 | sed 's/\.json$//')"
  rm -f "$STUB/slow"
  mkdir -p "$STUB/home/.hermes"
  jq -cn --arg k "$key" '{ts: 1, direction: "inbound", peer: "beta-orch", task_id: "task-9", summary: ("Task from beta-orch: other\n\nTask key: " + $k)}' >> "$STUB/home/.hermes/a2a_audit.jsonl"
  _cel get "$key" || { echo "$OUT $ERR"; _hf_done; return 1; }
  assert_contains "$OUT" "no task id yet" || { echo "$OUT"; _hf_done; return 1; }
  [ ! -e "$(_status_dir alpha-orch)/task-9.json" ] || { echo "another peer's line mapped the key"; _hf_done; return 1; }
  _hf_done
}
