# shellcheck shell=bash
# THE GATEWAY'S OTHER CALLERS (b286, lib/gateway-callers.sh): the programs cel did not start that send Claude requests to the
# gateway, and the requests they sent. The look reads the gateway's log in one pass of awk, and the processes of this user (the
# TCP table, and each environment compared inside the shell). It leaves out cel's own, and says what it cannot tell. Nothing is
# written, nothing is started, and the gateway's key is never printed. Every process, connection and log line here is a fixture.
source "$CEL_ROOT/tests/lib/gateway-helpers.sh"
source "$CEL_ROOT/lib/gateway-callers.sh"

# The box's client key: a fixture, never printed by the look (test_callers_a4_...).
GWC_KEY='fixture-fixture-key'

# A box with the gateway installed, its two pools (work, personal) and the client key in its key file.
_gwc_setup() {
  _gw_setup
  cmd_gateway install --no-start >/dev/null
  _gw_seats_fixture "$(gateway_auth_dir)"
  _gwc_config work
  printf '%s' "$GWC_KEY" >"$(gateway_state_dir)/api-key"
  chmod 600 "$(gateway_state_dir)/api-key"
  : >"$T/pids"
}
# The box config: the gateway's port and its two pools, with the default pool named when one is given.
_gwc_config() { # [default pool]
  local dp=""
  [ -z "${1:-}" ] || dp="  default_pool: $1
  default_overflow: personal"
  _gw_pools_config "  pools:
    work: { accounts: [\"$SEAT1\", \"$SEAT2\"] }
    personal: { accounts: [\"$SOLO\"] }
$dp"
}
_gwc_teardown() {
  local p
  while read -r p; do kill "$p" 2>/dev/null || true; done <"$T/pids"
  _gw_teardown
}

# A live cel agent for the end-to-end tests: a real process of this test (so its receipt is live), its fixture entry holding the
# key and a connection, as a launch the gateway serves holds them, and its Rex receipt.
_gwc_agent() { # <name> <folder>
  local name="$1" folder="$2" pid start s
  sleep 3600 &
  pid=$!
  printf '%s\n' "$pid" >>"$T/pids"
  s="$(cat "/proc/$pid/stat")"; s="${s##*) }"; set -- $s
  start="${20}"
  mkdir -p "$CEL_REX_STATE" "$folder"
  jq -nc --arg n "$name" --arg ws "$folder" --argjson pid "$pid" --arg st "$start" '{name: $n, agent: "pi", cwd: $ws, role: "solo", workspace: $ws,
    product: "alpha", pane_id: ("rex/s/" + $n), backend: "rex", rex_session: "s", rex_block: $n, rex_scope: "session", pid: $pid,
    pid_start: $st, agent_status: "idle", relaunch: ["agent", "start", "solo", "--product", "alpha"]}' >"$CEL_REX_STATE/$name.json"
  _gwc_proc "$pid" 1 pi "$folder" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect "$pid" pi
  _GWC_AGENT_PID="$pid"
}
# The report the look makes for a box whose pools keep work and personal, and whose agents are the rows given (JSON lines).
_gwc_report_for() { # [box rows]
  _gwc_report "$(printf 'work\npersonal')" "" "${1:-}"
}
# The verdict the log scan gives one LCP request for that model ("" for none): what the apply's spelling rule says of it.
_gwc_verdict_of() { # <model or ""> <keep>
  : >"$T/journal.log"
  _gwc_lcp "2026-12-01 09:00:00" c0000001 "lcp:v1:fixture" "$1"
  _gwc_scan "" "$2" <"$T/journal.log" | awk -F'\t' '$1 == "S" && $3 == "other" { print $5 }'
}

# THE SPELLING RULE IS THE APPLY'S. One rule in awk and one in bash decide whether a model spelling is refused once the pools apply:
# both must answer every row of the shared table (tests/fixtures/gateway-spellings.txt), the one the apply's own test reads.
test_callers_awk_verdict_for_every_spelling_is_the_apply_spelling_rule() {
  _gwc_setup
  local keep=$'work\npersonal' s want got bad=""
  while IFS='|' read -r s want; do
    got="$(_gwc_verdict_of "$s" "$keep")"
    [ "$got" = "$want" ] || bad="$bad [$s: log scan says '$got', the table says '$want']"
    [ "$(_gateway_spelling_after_apply "$s" "$keep")" = "$want" ] || bad="$bad [$s: the apply's rule is not '$want']"
  done <"$CEL_ROOT/tests/fixtures/gateway-spellings.txt"
  _gwc_teardown
  [ -z "$bad" ] || { echo "the two rules disagree:$bad"; return 1; }
}

# COUNTED: a Claude request without a pool from a program cel did not start, with its model, and the first and last of them, as far
# back as the log goes. Cel's own (a launch's id, or Claude Code on the omp route) is not counted; a bare Claude id is counted apart;
# a pooled request is served, so not counted; a request the log names no model for is counted as that; and a refusal (the 400 line
# with no selector line) names neither model nor session, so it is not in the requests.
test_callers_counts_claude_requests_without_a_pool_from_programs_cel_did_not_start() {
  _gwc_setup
  _gwc_lcp "2026-12-01 09:14:02" b0000001 "lcp:v1:aaaa" claude-opus-5-5
  _gwc_sel "2026-12-02 10:00:00" b0000002 "lcp:v1:bbbb" claude-opus-5-5
  _gwc_sel "2026-12-27 22:05:51" b0000003 "lcp:v1:cccc" claude-sonnet-5-6
  _gwc_sel "2026-12-20 12:00:00" b0000004 "lcp:v1:dddd" work/claude-opus-5-5
  _gwc_sel "2026-12-21 12:00:00" b0000005 "header:core" claude-opus-5-5
  _gwc_sel "2026-12-21 12:00:01" b0000006 "claude:0123456789" omp/claude-haiku-5-5
  _gwc_sel "2026-12-21 12:00:02" b0000007 "claude:0123456789" claude-sonnet-5-6
  _gwc_sel "2026-12-21 12:00:03" b0000008 "lcp:v1:eeee"
  _gwc_lcp "2026-12-22 08:00:00" b0000009 "lcp:v1:ffff"
  _gwc_sel "2026-12-22 08:00:00" b0000009 "lcp:v1:ffff" claude-opus-5-5
  _gwc_refused "2026-12-23 09:00:00" b000000a
  local rep
  rep="$(_gwc_report_for "")" || { echo "the look failed: $rep"; _gwc_teardown; return 1; }
  local bad=""
  [ "$(jq -r '.requests.count' <<<"$rep")" = 4 ] || bad="$bad [count $(jq -r '.requests.count' <<<"$rep"), want 4]"
  [ "$(jq -c '.requests.models' <<<"$rep")" = '[{"model":"claude-opus-5-5","count":3},{"model":"claude-sonnet-5-6","count":1}]' ] \
    || bad="$bad [models $(jq -c '.requests.models' <<<"$rep")]"
  [ "$(jq -r '.requests.unknown_model' <<<"$rep")" = 1 ] || bad="$bad [unknown $(jq -r '.requests.unknown_model' <<<"$rep")]"
  [ "$(jq -r '.requests.unsure' <<<"$rep")" = 1 ] || bad="$bad [unsure $(jq -r '.requests.unsure' <<<"$rep")]"
  [ "$(jq -r '.requests.first' <<<"$rep")" = "2026-12-01 09:14:02" ] || bad="$bad [first $(jq -r '.requests.first' <<<"$rep")]"
  [ "$(jq -r '.requests.last' <<<"$rep")" = "2026-12-27 22:05:51" ] || bad="$bad [last $(jq -r '.requests.last' <<<"$rep")]"
  [ "$(jq -r '.requests.log_from' <<<"$rep")" = "2026-11-20 08:00:01" ] || bad="$bad [log from $(jq -r '.requests.log_from' <<<"$rep")]"
  _gwc_teardown
  [ -z "$bad" ] || { echo "the requests are wrong:$bad"; echo "$rep"; return 1; }
}

# NAMED: a program running now, which holds the box's key, is named by its unit, with its pid and its folder. Its name is the unit's
# when it runs in one (the service name), not the process's.
test_callers_names_a_program_running_now_by_its_unit_with_its_pid_and_folder() {
  _gwc_setup
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  local rep
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  local bad=""
  [ "$(jq -r '.programs | length' <<<"$rep")" = 1 ] || bad="$bad [programs $(jq -c '.programs' <<<"$rep")]"
  [ "$(jq -r '.programs[0].name' <<<"$rep")" = example-mesh.service ] || bad="$bad [name $(jq -r '.programs[0].name' <<<"$rep")]"
  [ "$(jq -r '.programs[0].pid' <<<"$rep")" = 2001 ] || bad="$bad [pid $(jq -r '.programs[0].pid' <<<"$rep")]"
  [ "$(jq -r '.programs[0].folder' <<<"$rep")" = "$T/mesh" ] || bad="$bad [folder $(jq -r '.programs[0].folder' <<<"$rep")]"
  [ -z "$bad" ] || { echo "the program is wrong:$bad"; return 1; }
}

# NAMED BY ITS PROGRAM when it runs in no unit: the program's own name, and nothing it does not carry.
test_callers_names_a_program_with_no_unit_by_its_program_name() {
  _gwc_setup
  _gwc_proc 2002 1 example-tool "$T/tool" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  local rep
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  [ "$(jq -r '.programs[0].name' <<<"$rep")" = example-tool ] || { echo "named $(jq -c '.programs' <<<"$rep")"; return 1; }
}

# A PROGRAM IS JUDGED BY WHAT IT DOES: a connection to the gateway, or the box's key in its environment, makes it a caller. One with
# neither is not listed. A process that carries the agents' role mark but is no agent of the box is still a program: the mark alone
# does not make it cel's (a server an agent started by hand keeps it).
test_callers_judges_a_program_by_its_connection_or_its_key_and_never_by_its_role_mark_alone() {
  _gwc_setup
  _gwc_proc 2500 1 example-conn "$T/conn" - "HOME=$T"
  _gwc_connect 2500 example-conn
  _gwc_proc 2501 1 example-key "$T/key" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_proc 2502 1 example-idle "$T/idle" - "HOME=$T"
  _gwc_proc 2503 1 example-marked "$T/marked" - "CEL_ROLE=orchestrator" "CEL_INBOX_ME=example-marked" "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2503 example-marked
  local rep names
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  names="$(jq -r '[.programs[].name] | join(",")' <<<"$rep")"
  [ "$names" = "example-conn,example-key,example-marked" ] || { echo "the programs are: [$names]"; return 1; }
}

# LEFT OUT: cel's own. A live agent of `cel agent list` (and the processes under it), a cel unit (the gateway, its door, its proxies),
# and cel itself (the processes under this look) are not programs; a program beside them is.
test_callers_leaves_out_cels_own_agents_cel_units_and_cel_itself() {
  _gwc_setup
  _gwc_proc 2001 1 example-agent "$T/agent" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-agent
  _gwc_proc 2010 2001 example-agent-tool "$T/agent" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2010 example-agent-tool
  _gwc_proc 2100 1 cel-door "$T/door" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2100 cel-door
  _gwc_proc 2110 1 cel-helper "$T/helper" cel-helper.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2110 cel-helper
  _svc_box_record cel-gateway-door p-door
  cat >"$T/bin/herdr" <<'EOF'
#!/bin/sh
case "$*" in
  "pane process-info --pane p-door") printf '%s\n' '{"result":{"process_info":{"foreground_processes":[{"pid":2100}]}}}' ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  _gwc_proc 2200 "$$" example-under-cel "$T/cel" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2200 example-under-cel
  _gwc_proc 2300 1 example-beside "$T/beside" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2300 example-beside
  local rep names
  rep="$(_gwc_report_for "$(_gwc_row example-agent 2001)")"
  _gwc_teardown
  names="$(jq -r '[.programs[].name] | join(",")' <<<"$rep")"
  [ "$names" = example-beside ] || { echo "the programs are: [$names], want [example-beside]"; return 1; }
}

# A SERVICE'S RECORD OUTLIVES ITS PANE: one left from before the service became a unit names a pane that is gone. A closed pane runs
# nothing, so it is not said: a line for it would stand in the owner's sum and in every look for good. Any other answer without a process
# is said, as a service.
test_callers_a_service_record_whose_pane_is_gone_is_not_said_and_one_that_cannot_be_read_is() {
  _gwc_setup
  _svc_box_record example-gone p-gone
  _svc_box_record example-dark p-dark
  cat >"$T/bin/herdr" <<'EOF'
#!/bin/sh
case "$*" in
  "pane process-info --pane p-gone") printf '%s\n' '{"error":{"code":"pane_not_found","message":"pane not found"},"id":"cli:pane:process_info"}' >&2; exit 1 ;;
  *) echo 'no answer from the server' >&2; exit 1 ;;
esac
EOF
  chmod +x "$T/bin/herdr"
  local rep
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  [ "$(jq -c '[.unread[].line]' <<<"$rep")" = '["service example-dark"]' ] || { echo "the unread lines are $(jq -c '.unread' <<<"$rep")"; return 1; }
}

# ONE PROGRAM PER CHAIN: the topmost process that calls stands for the ones under it (a helper of it, a tool shell of it), so a
# program that runs helpers is one line, under the program's own pid and folder.
test_callers_names_only_the_topmost_program_of_a_chain() {
  _gwc_setup
  _gwc_proc 2400 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2400 example-mesh
  _gwc_proc 2401 2400 example-helper "$T/mesh" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2401 example-helper
  _gwc_proc 2402 2401 example-shell "$T/mesh" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  local rep
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  [ "$(jq -c '[.programs[] | .pid]' <<<"$rep")" = "[2400]" ] || { echo "the programs are $(jq -c '.programs' <<<"$rep")"; return 1; }
}

# WHAT TO WRITE IN ITS SETTINGS: a Claude model with the pool before it, with the default pool's real name, and an example from the
# models the log saw from the programs cel did not start. The sentence is one the owner reads, and cel does not change the settings.
test_callers_settings_text_names_the_default_pool_and_a_model_the_log_saw() {
  _gwc_setup
  _gwc_lcp "2026-12-01 09:14:02" b0000011 "lcp:v1:aaaa" claude-opus-5-5
  _gwc_sel "2026-12-02 10:00:00" b0000012 "lcp:v1:bbbb" claude-opus-5-5
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  local rep want got
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  want="example-mesh.service (pid 2001, folder $T/mesh) is running and is not started by cel. Its Claude requests without a pool are refused once the pools apply. Its settings need a Claude model with a pool before it, such as work/claude-opus-5-5; cel does not change them."
  got="$(jq -r '.programs[0].text' <<<"$rep")"
  [ "$got" = "$want" ] || { echo "the text is: [$got]"; return 1; }
}

# THE SAME SENTENCE WITHOUT A DEFAULT POOL, OR A MODEL: the pool is named as one of the box's pools, and the model as a Claude id.
test_callers_settings_text_without_a_default_pool_says_to_name_one() {
  _gwc_setup
  _gwc_config ""
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  local rep got
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  got="$(jq -r '.programs[0].text' <<<"$rep")"
  case "$got" in
    *"such as <pool>/claude-..., where <pool> is one of your pools; cel does not change them."*) ;;
    *) echo "the text is: [$got]"; return 1 ;;
  esac
}

# A PROGRAM NOT RUNNING NOW is counted and not named: its requests are in the number, and it is in no line of programs. The log does
# not say which program sent which request, so it is said once, under the list.
test_callers_a2_a_program_not_running_now_is_counted_and_not_named() {
  _gwc_setup
  _gwc_lcp "2026-12-01 09:14:02" b0000021 "lcp:v1:aaaa" claude-opus-5-5
  local rep
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  [ "$(jq -r '.requests.count' <<<"$rep")" = 1 ] && [ "$(jq -r '.programs | length' <<<"$rep")" = 0 ] \
    || { echo "report: $rep"; return 1; }
}

# A BARE CLAUDE ID IS COUNTED APART AND SAID: a Claude Code pointed at the gateway by hand sends the same id as cel's own, so those
# requests are not in the count of other programs, and the words say why.
test_callers_a2_bare_claude_requests_are_counted_apart_and_said() {
  _gwc_setup
  _gwc_sel "2026-12-21 12:00:02" b0000031 "claude:0123456789" claude-sonnet-5-6
  _gwc_sel "2026-12-21 12:00:03" b0000032 "claude:0123456789" claude-sonnet-5-6
  local rep text
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  text="$(jq -r '.requests.text' <<<"$rep")"
  [ "$(jq -r '.requests.count' <<<"$rep")" = 0 ] && [ "$(jq -r '.requests.unsure' <<<"$rep")" = 2 ] || { echo "report: $rep"; return 1; }
  case "$text" in
    *"No Claude request without a pool came from a program cel did not start"*"A further 2 requests sent a bare Claude id, which the log cannot tell apart from a Claude Code pointed at the gateway by hand."*) ;;
    *) echo "the text is: [$text]"; return 1 ;;
  esac
}

# SAID ONCE, IN ONE PARAGRAPH: what the log and the processes cannot tell is the same paragraph on every list that has the look in it.
test_callers_a2_what_cannot_be_told_is_one_paragraph_under_the_list() {
  _gwc_setup
  _gwc_lcp "2026-12-01 09:14:02" b0000041 "lcp:v1:aaaa" claude-opus-5-5
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  local rep para
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  para="$(jq -r '.cannot_tell' <<<"$rep")"
  case "$para" in
    *"cannot tell from the log which program sent which request."*"not running now, or one on another machine"*"Claude Code pointed at the gateway by hand"*) ;;
    *) echo "the paragraph is: [$para]"; return 1 ;;
  esac
  [ "$(printf '%s' "$para" | grep -c '')" = 1 ] || { echo "the paragraph is not one line of text: [$para]"; return 1; }
}

# A LOG THAT CANNOT BE READ IS SAID, AND SHOWS NO COUNT: a gateway in a pane keeps no unit log; a journal that does not answer, and
# one that gives no lines, are each named as cannot tell, with requests null - never a count of none.
test_callers_a2_an_unreadable_log_is_said_and_shows_no_count() {
  _gwc_setup
  local rep bad="" why
  touch "$T/unit.inactive"
  rep="$(_gwc_report_for "")"
  why="$(jq -r '.unread[] | select(.line == "the gateway'"'"'s log") | .why' <<<"$rep")"
  [ "$(jq -c '.requests' <<<"$rep")" = null ] || bad="$bad [a pane shows a count]"
  case "$why" in *"runs in a pane"*) ;; *) bad="$bad [pane why: $why]" ;; esac
  [ ! -e "$T/journalctl.argv" ] || bad="$bad [the journal was asked for a pane's gateway]"
  rm -f "$T/unit.inactive"
  touch "$T/journal.fail"
  rep="$(_gwc_report_for "")"
  why="$(jq -r '.unread[] | select(.line == "the gateway'"'"'s log") | .why' <<<"$rep")"
  [ "$(jq -c '.requests' <<<"$rep")" = null ] || bad="$bad [a failed journal shows a count]"
  case "$why" in *"did not answer"*) ;; *) bad="$bad [journal why: $why]" ;; esac
  rm -f "$T/journal.fail"
  : >"$T/journal.log"
  rep="$(_gwc_report_for "")"
  why="$(jq -r '.unread[] | select(.line == "the gateway'"'"'s log") | .why' <<<"$rep")"
  [ "$(jq -c '.requests' <<<"$rep")" = null ] || bad="$bad [an empty journal shows a count]"
  case "$why" in *"no lines"*) ;; *) bad="$bad [empty why: $why]" ;; esac
  _gwc_teardown
  [ -z "$bad" ] || { echo "the log is not said:$bad"; return 1; }
}

# THE PROCESSES AND THE CONNECTIONS THAT CANNOT BE READ ARE SAID: a process table that is missing, and a TCP table that does not answer,
# are each an unread line, never the answer that no program is running.
test_callers_a2_unreadable_processes_or_connections_are_said_not_shown_as_none() {
  _gwc_setup
  local rep bad="" lines
  export CEL_PROC_DIR="$T/no-such-proc"
  rep="$(_gwc_report_for "")"
  export CEL_PROC_DIR="$T/proc"
  lines="$(jq -r '[.unread[].line] | join("|")' <<<"$rep")"
  case "$lines" in *"the running programs"*) ;; *) bad="$bad [procs: $lines]" ;; esac
  touch "$T/ss.fail"
  rep="$(_gwc_report_for "")"
  lines="$(jq -r '[.unread[].line] | join("|")' <<<"$rep")"
  case "$lines" in *"the gateway's connections"*) ;; *) bad="$bad [ss: $lines]" ;; esac
  rm -f "$T/ss.fail"
  _gwc_teardown
  [ -z "$bad" ] || { echo "not said:$bad"; return 1; }
}

# THE KEY IS NEVER PRINTED, LOGGED OR KEPT (a4): a fixture key in the key file and in a program's environment and an agent's. The
# look and its JSON and its dry run print nothing of it, and no file written after the look holds it: the look compares it inside
# the shell and writes nothing.
test_callers_a4_the_key_is_in_no_output_and_no_file_the_look_writes() {
  _gwc_setup
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  _gwc_agent example-agent "$T/agent"
  _gwc_lcp "2026-12-01 09:14:02" b0000051 "lcp:v1:aaaa" claude-opus-5-5
  touch "$T/marker"
  sleep 1
  local out
  out="$(cmd_gateway pools --apply --dry-run 2>&1)" || true
  printf '%s\n' "$out" >"$T/out.text"
  cmd_gateway pools --apply --dry-run --json >"$T/out.json" 2>&1 || true
  _gwc_report_for "$(_gwc_row example-agent "$_GWC_AGENT_PID")" >"$T/out.report" 2>&1 || true
  local written leaked=""
  written="$(find "$T" -type f -newer "$T/marker" -print | sort)"
  if [ -n "$written" ]; then
    while IFS= read -r f; do grep -qF -- "$GWC_KEY" "$f" && leaked="$leaked $f"; done <<<"$written"
  fi
  grep -q 'example-mesh.service' "$T/out.report" || { echo "the look did not name the program"; _gwc_teardown; return 1; }
  _gwc_teardown
  [ -z "$leaked" ] || { echo "the key is in:$leaked"; return 1; }
}

# THE STEWARD'S LOOK (a3): gateway_callers_tick (lib/gateway.sh), relayed by the steward's step gateway_callers. Once pools are
# applied it mails core the refusals before an account was picked since the apply, and the programs cel did not start that call the
# gateway for Claude. It mails once per apply, at the first refusal since it. Its record of what it mailed
# (callers-said.json in the gateway's state dir) holds no key.
_gwc_applied() { # <applied at, UTC ISO>
  jq -nc --arg at "$1" '{applied_at: $at, pools: {work: ["aaaaaa"], personal: ["bbbbbb"]}}' >"$(gateway_pools_applied_file)"
}
_gwc_local() { date -d "@$1" '+%Y-%m-%d %H:%M:%S'; }
_gwc_notices() { grep -c $'^mail\t' <<<"$1" || true; }
# THE STEWARD'S SIDE OF A MAIL: the look prints it, and the steward records it once the mailbox took it. The look alone writes no record.
_gwc_tick() {
  local out at
  out="$(gateway_callers_tick 2>&1)" || true
  at="$(awk -F'\t' '$1 == "mail" { print $2; exit }' <<<"$out")"
  [ -z "$at" ] || gateway_callers_mailed "$at"
  printf '%s\n' "$out"
}

# NOTHING BEFORE THE APPLY: no pools applied, the look starts no read of the gateway's log, its unit or the sockets, and says nothing.
test_callers_steward_look_is_silent_and_reads_nothing_while_no_pools_are_applied() {
  _gwc_setup
  local out reads=""
  out="$(_gwc_tick)" || true
  [ ! -e "$T/journalctl.argv" ] && [ ! -e "$T/systemctl.argv" ] || reads="the journal or the unit was asked"
  _gwc_teardown
  [ -z "$out" ] || { echo "the look said: $out"; return 1; }
  [ -z "$reads" ] || { echo "$reads"; return 1; }
}

# THE MAIL: after the apply, the refusals before an account was picked since then (the count, in the words the owner reads), the
# program running now by its name and folder, and the sentence about the model. The key is in no output and no file the look writes.
test_callers_steward_mails_the_refusals_since_the_apply_and_the_programs_with_no_key() {
  _gwc_setup
  local now out notice bad=""
  now="$(date +%s)"
  _gwc_applied "$(date -u -d "@$((now - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_lcp "$(_gwc_local $((now - 7200)))" b0000701 "lcp:v1:aaaa" claude-opus-5-5
  _gwc_refused "$(_gwc_local $((now - 60)))" b0000702
  _gwc_refused "$(_gwc_local $((now - 30)))" b0000703
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  out="$(_gwc_tick)" || true
  notice="$(grep $'^mail\t' <<<"$out" | head -1)"
  case "$notice" in *"refused 2 Claude requests before an account was picked"*) ;; *) bad="$bad [the count]" ;; esac
  case "$notice" in *"example-mesh.service"*"$T/mesh"*) ;; *) bad="$bad [the program and its folder]" ;; esac
  case "$notice" in *"The log does not tell which model a refused request named"*) ;; *) bad="$bad [the model sentence]" ;; esac
  case "$notice" in *"claude-opus-5-5 (1)"*) ;; *) bad="$bad [the model asked before the apply]" ;; esac
  grep -q $'^say\twarn\t' <<<"$out" || bad="$bad [no warn line]"
  grep -qF "$GWC_KEY" <<<"$out" && bad="$bad [the key is in the output]"
  [ ! -f "$(_gwc_said_file)" ] || grep -qF "$GWC_KEY" "$(_gwc_said_file)" && bad="$bad [the key is in the record]"
  _gwc_teardown
  [ -z "$bad" ] || { echo "the look is wrong:$bad"; echo "$out"; return 1; }
}

# ONE MAIL PER APPLY, AT THE FIRST REFUSAL: a program running with nothing refused is not mailed. The first refusal after the apply
# mails once, with the programs running then. Later refusals and a new program mail nothing: the apply's one mail is spent.
test_callers_steward_mails_once_at_the_first_refusal_and_never_again_for_the_apply() {
  _gwc_setup
  local now first second third bad=""
  now="$(date +%s)"
  _gwc_applied "$(date -u -d "@$((now - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  _gwc_lcp "$(_gwc_local $((now - 7200)))" b0000801 "lcp:v1:aaaa" claude-opus-5-5
  first="$(_gwc_tick)" || true
  _gwc_refused "$(_gwc_local $((now - 60)))" b0000802
  second="$(_gwc_tick)" || true
  _gwc_refused "$(_gwc_local $((now - 30)))" b0000803
  _gwc_proc 2002 1 example-mesh-two "$T/mesh-two" example-mesh-two.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2002 example-mesh-two
  third="$(_gwc_tick)" || true
  [ "$(_gwc_notices "$first")" = 0 ] || bad="$bad [a program with nothing refused is not mailed]"
  [ "$(_gwc_notices "$second")" = 1 ] || bad="$bad [the first refusal is mailed once]"
  case "$(grep $'^mail\t' <<<"$second")" in *"example-mesh.service"*) ;; *) bad="$bad [the mail names the program running then]" ;; esac
  [ "$(_gwc_notices "$third")" = 0 ] || bad="$bad [later refusals and a new program mail nothing]"
  _gwc_teardown
  [ -z "$bad" ] || { echo "the looks are wrong:$bad"; return 1; }
}

# THE MODELS BEFORE THE APPLY, AS FAR BACK AS THE LOG GOES: a program cel did not start that asked for a Claude model with no pool
# before the apply is named with its count, and the mail says how far back the log reaches.
test_callers_steward_mail_names_the_models_asked_before_the_apply() {
  _gwc_setup
  local now out bad=""
  now="$(date +%s)"
  _gwc_applied "$(date -u -d "@$((now - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  _gwc_lcp "$(_gwc_local $((now - 7200)))" b0000811 "lcp:v1:aaaa" claude-opus-5-5
  _gwc_refused "$(_gwc_local $((now - 60)))" b0000812
  out="$(_gwc_tick)" || true
  _gwc_teardown
  case "$(grep $'^mail\t' <<<"$out")" in *"claude-opus-5-5 (1)"*) ;; *) bad="$bad [the model asked before the apply, with its count]" ;; esac
  case "$(grep $'^mail\t' <<<"$out")" in *"as far back as the log goes"*) ;; *) bad="$bad [how far back the log reaches]" ;; esac
  [ -z "$bad" ] || { echo "the mail is wrong:$bad"; echo "$out"; return 1; }
}

# A PROGRAM THAT ASKED ONLY WITH A POOL BEFORE THE APPLY is not a model asked without a pool: the mail says none was, as far back as the
# log goes.
test_callers_steward_mail_says_no_program_asked_without_a_pool_before_the_apply_when_none_did() {
  _gwc_setup
  local now out bad=""
  now="$(date +%s)"
  _gwc_applied "$(date -u -d "@$((now - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  _gwc_lcp "$(_gwc_local $((now - 7200)))" b0000821 "lcp:v1:aaaa" work/claude-opus-5-5
  _gwc_refused "$(_gwc_local $((now - 60)))" b0000822
  out="$(_gwc_tick)" || true
  _gwc_teardown
  case "$(grep $'^mail\t' <<<"$out")" in *"no program cel did not start asked for a Claude model without a pool"*) ;; *) bad="$bad [none before the apply, as far back as the log goes]" ;; esac
  [ -z "$bad" ] || { echo "the mail is wrong:$bad"; echo "$out"; return 1; }
}

# A LOG THAT STARTS AFTER THE APPLY does not reach back to the apply: the mail says it does not say which models were asked before.
test_callers_steward_mail_says_the_log_does_not_reach_back_to_the_apply() {
  _gwc_setup
  local now out bad=""
  now="$(date +%s)"
  _gwc_applied "$(date -u -d "@$((now - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  : >"$T/journal.log"
  _gwc_refused "$(_gwc_local $((now - 60)))" b0000831
  out="$(_gwc_tick)" || true
  _gwc_teardown
  case "$(grep $'^mail\t' <<<"$out")" in *"after the apply, so it does not say which models"*) ;; *) bad="$bad [the log starts after the apply]" ;; esac
  [ -z "$bad" ] || { echo "the mail is wrong:$bad"; echo "$out"; return 1; }
}

# THE RECORD IS WRITTEN ONLY ONCE THE MAILBOX TOOK THE MAIL: the look prints the mail and writes no record of it by itself.
test_callers_steward_look_writes_no_record_of_its_mail_by_itself() {
  _gwc_setup
  local now out bad=""
  now="$(date +%s)"
  _gwc_applied "$(date -u -d "@$((now - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_refused "$(_gwc_local $((now - 60)))" b0000841
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  out="$(gateway_callers_tick 2>&1)" || true
  [ "$(_gwc_notices "$out")" = 1 ] || bad="$bad [the look prints one mail]"
  [ ! -e "$(_gwc_said_file)" ] || bad="$bad [the look wrote the record before the mailbox took the mail]"
  _gwc_teardown
  [ -z "$bad" ] || { echo "the look is wrong:$bad"; return 1; }
}

# A CONNECTION IN FIN-WAIT WITH NO OWNER IS NEITHER A PROGRAM NOR AN UNREAD LINE: an orphan the kernel is closing has no process to read.
test_callers_a_fin_wait_connection_with_no_owner_is_neither_a_program_nor_unread() {
  _gwc_setup
  # the state as ss names it, its number apart: written whole it reads as a ticket's id to the publication scan
  printf '%s-1 0 0 127.0.0.1:40001 127.0.0.1:%s\n' FIN-WAIT "$(gateway_port)" >>"$T/ss.out"
  local rep texts
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  texts="$(jq -r '[.unread[].text] | join(" ")' <<<"$rep")"
  case "$texts" in *"a connection to the gateway"*) echo "the orphan is unread: $texts"; return 1 ;; esac
  [ "$(jq -r '.programs | length' <<<"$rep")" = 0 ] || { echo "the orphan is named"; return 1; }
}

# THE OWNER'S SUM IS STEADY WHEN ONE PROGRAM OF A NAME RESTARTS: the same two programs, one with a new pid, give the same sum.
test_callers_sum_is_steady_when_one_program_of_a_name_restarts() {
  _gwc_setup
  _gwc_proc 2001 1 example-mesh "$T/mesh-b" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  _gwc_proc 2002 1 example-mesh "$T/mesh-a" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2002 example-mesh
  local first second
  first="$(cmd_gateway pools --apply --dry-run --json | jq -r .confirm)"
  rm -rf "$T/proc/2001"
  : >"$T/ss.out"
  _gwc_proc 2003 1 example-mesh "$T/mesh-b" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2003 example-mesh
  _gwc_connect 2002 example-mesh
  second="$(cmd_gateway pools --apply --dry-run --json | jq -r .confirm)"
  _gwc_teardown
  [ -n "$first" ] && [ "$first" != null ] || { echo "no sum was given"; return 1; }
  [ "$first" = "$second" ] || { echo "the sum moved after a restart: $first vs $second"; return 1; }
}

# A PROGRAM THAT HIDES ITS ENVIRONMENT IS SAID IN THE PARAGRAPH, AND NOWHERE ELSE: every box with a user session runs some ((sd-pam),
# ssh-agent), so an unread line for them would stand for ever and ask for a confirmation each time. A process that has ended and waits for
# its parent shows the same unreadable file, and comes and goes: neither moves the sum the owner confirms.
_gwc_hide_env() { rm -f "$T/proc/$1/environ"; ln -s "$T/nowhere" "$T/proc/$1/environ"; } # <pid>
test_callers_a_hidden_environment_is_said_in_the_paragraph_and_is_no_unread_line() {
  _gwc_setup
  _gwc_proc 2400 1 example-hidden "$T/hidden" - "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_hide_env 2400
  local rep para
  rep="$(_gwc_report_for "")"
  _gwc_teardown
  [ "$(jq -c '[.unread, .programs]' <<<"$rep")" = '[[],[]]' ] || { echo "it is an unread line or a program: $rep"; return 1; }
  para="$(jq -r '.cannot_tell // ""' <<<"$rep")"
  case "$para" in *"hides its environment from its own user is not looked at"*) ;; *) echo "the paragraph does not say it: $para"; return 1 ;; esac
  case "$para" in *2400*) echo "a pid is in the paragraph: $para"; return 1 ;; esac
}
test_callers_hidden_and_ended_processes_do_not_move_the_sum() {
  _gwc_setup
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  local first second
  first="$(cmd_gateway pools --apply --dry-run --json | jq -r .confirm)"
  _gwc_proc 2400 1 example-hidden "$T/hidden" -; _gwc_hide_env 2400
  _gwc_proc 2401 1 example-ended "$T/ended" -; _gwc_hide_env 2401
  sed -i 's/) S /) Z /' "$T/proc/2401/stat"
  second="$(cmd_gateway pools --apply --dry-run --json | jq -r .confirm)"
  _gwc_teardown
  [ -n "$first" ] && [ "$first" != null ] || { echo "no sum was given"; return 1; }
  [ "$first" = "$second" ] || { echo "the sum moved: $first vs $second"; return 1; }
}

# A NEW APPLY IS A NEW MAIL: the same programs after a later apply are named again.
test_callers_steward_mails_again_for_a_new_apply() {
  _gwc_setup
  local now first second bad=""
  now="$(date +%s)"
  _gwc_applied "$(date -u -d "@$((now - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_refused "$(_gwc_local $((now - 60)))" b0000811
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  first="$(_gwc_tick)" || true
  _gwc_applied "$(date -u -d "@$((now - 600))" +%Y-%m-%dT%H:%M:%SZ)"
  second="$(_gwc_tick)" || true
  _gwc_teardown
  [ "$(_gwc_notices "$first")" = 1 ] || bad="$bad [the first apply is mailed]"
  [ "$(_gwc_notices "$second")" = 1 ] || bad="$bad [the later apply is mailed again]"
  [ -z "$bad" ] || { echo "the looks are wrong:$bad"; return 1; }
}

# NOTHING TO SAY: after the apply, with no refusal since and no program running, no mail is sent and no record is kept.
test_callers_steward_mails_nothing_when_nothing_was_refused_and_no_program_runs() {
  _gwc_setup
  local now out
  now="$(date +%s)"
  _gwc_applied "$(date -u -d "@$((now - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  out="$(_gwc_tick)" || true
  local read_log=""
  [ -e "$T/journalctl.argv" ] || read_log="the look did not read the gateway's log, so it did not run"
  _gwc_teardown
  [ -z "$read_log" ] || { echo "$read_log: $out"; return 1; }
  [ "$(_gwc_notices "$out")" = 0 ] || { echo "a mail was sent: $out"; return 1; }
}

# --- b309 a5: the steward's mail for a cut apply: once per cut, none while an apply runs, again when the first could not be sent ---

# A cut apply's record (pools-applying.json) made at <applied at, UTC ISO>, with no applied record beside it.
_gwc_cut() { jq -nc --arg at "$1" '{applied_at: $at, pools: {work: ["aaaaaa"], personal: ["bbbbbb"]}, accounts: []}' >"$(gateway_pools_applying_file)"; }
# An apply that is running holds the lock for as long as its descriptor is open (lib/gateway.sh gateway_pools_lock_file).
_gwc_hold_lock() { exec 9>"$(gateway_state_dir)/pools.lock" && flock -n 9; }
test_callers_steward_mails_a_cut_apply_once_and_none_while_an_apply_runs() {
  _gwc_setup
  local at out_running out_first out_again bad=""
  at="$(date -u -d "@$(( $(date +%s) - 600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_cut "$at"
  _gwc_hold_lock || { echo "the test could not hold the lock"; _gwc_teardown; return 1; }
  out_running="$(gateway_callers_tick 2>&1)" || true
  exec 9>&-
  out_first="$(_gwc_tick)" || true
  out_again="$(_gwc_tick)" || true
  _gwc_teardown
  [ "$(_gwc_notices "$out_running")" = 0 ] || bad="$bad [a running apply is mailed]"
  [ "$(_gwc_notices "$out_first")" = 1 ] || bad="$bad [the cut is not mailed once]"
  case "$(grep $'^mail\t' <<<"$out_first")" in *"was cut off"*) ;; *) bad="$bad [the mail does not say the apply was cut off]" ;; esac
  [ "$(_gwc_notices "$out_again")" = 0 ] || bad="$bad [the cut is mailed twice]"
  [ -z "$bad" ] || { echo "the mail for a cut is wrong:$bad"; return 1; }
}
test_callers_steward_mails_a_cut_apply_again_when_the_first_mail_could_not_be_sent() {
  _gwc_setup
  local at out_first out_second bad=""
  at="$(date -u -d "@$(( $(date +%s) - 600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_cut "$at"
  out_first="$(gateway_callers_tick 2>&1)" || true
  out_second="$(gateway_callers_tick 2>&1)" || true
  _gwc_teardown
  [ "$(_gwc_notices "$out_first")" = 1 ] || bad="$bad [the first look does not mail the cut]"
  [ "$(_gwc_notices "$out_second")" = 1 ] || bad="$bad [a mail that was not taken is not tried again]"
  [ -z "$bad" ] || { echo "the retry is wrong:$bad"; return 1; }
}
test_callers_steward_mails_a_new_cut_apply_again() {
  _gwc_setup
  local now out_first out_second bad=""
  now="$(date +%s)"
  _gwc_cut "$(date -u -d "@$((now - 900))" +%Y-%m-%dT%H:%M:%SZ)"
  out_first="$(_gwc_tick)" || true
  _gwc_cut "$(date -u -d "@$((now - 300))" +%Y-%m-%dT%H:%M:%SZ)"
  out_second="$(_gwc_tick)" || true
  _gwc_teardown
  [ "$(_gwc_notices "$out_first")" = 1 ] || bad="$bad [the first cut is not mailed]"
  [ "$(_gwc_notices "$out_second")" = 1 ] || bad="$bad [a new cut is not mailed]"
  [ -z "$bad" ] || { echo "the new cut is not mailed:$bad"; return 1; }
}

# A CUT RE-APPLY DOES NOT MAKE THE APPLY'S OWN MAIL GO OUT TWICE: the two mails have a record each.
test_callers_steward_mails_an_apply_once_though_a_re_apply_was_cut_off_between() {
  _gwc_setup
  local now first cut after bad=""
  now="$(date +%s)"
  _gwc_applied "$(date -u -d "@$((now - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  _gwc_refused "$(_gwc_local $((now - 60)))" b0000811
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "OMP_GATEWAY_TOKEN=$GWC_KEY"
  _gwc_connect 2001 example-mesh
  first="$(_gwc_tick)" || true
  _gwc_cut "$(date -u -d "@$((now - 300))" +%Y-%m-%dT%H:%M:%SZ)"
  cut="$(_gwc_tick)" || true
  rm -f "$(gateway_pools_applying_file)"
  after="$(_gwc_tick)" || true
  _gwc_teardown
  [ "$(_gwc_notices "$first")" = 1 ] || bad="$bad [the apply is not mailed]"
  [ "$(_gwc_notices "$cut")" = 1 ] || bad="$bad [the cut is not mailed]"
  [ "$(_gwc_notices "$after")" = 0 ] || bad="$bad [the apply is mailed twice]"
  [ -z "$bad" ] || { echo "the mails are wrong:$bad"; return 1; }
}

# --- b309 a7: the connections that are counted as unnamed (lib/gateway-callers.sh _gwc_conns): the owner, and two looks ---

# The TCP table at the two looks: ss answers its first call with the first text and its second with the second, each a line of
# ss -tnpeH. A connection of this user is one whose owner is this user's uid; root's and another user's show another or no uid.
_gwc_looks() { # <look one> <look two>
  printf '%s' "$1" >"$T/ss.look1"; printf '%s' "$2" >"$T/ss.look2"; rm -f "$T/ss.n"
  cat >"$T/bin/ss" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/ss.argv"
n=\$(cat "$T/ss.n" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" >"$T/ss.n"
if [ "\$n" -le 1 ]; then cat "$T/ss.look1"; else cat "$T/ss.look2"; fi
exit 0
EOF
  chmod +x "$T/bin/ss"
}
_gwc_ss_unnamed() { # <client port> [owner uid, none for root]
  printf 'ESTAB 0 0 127.0.0.1:%s 127.0.0.1:%s%s\n' "$1" "$(gateway_port)" "${2:+ uid:$2}"
}
_gwc_ss_named() { # <client port> <pid> <program>
  printf 'ESTAB 0 0 127.0.0.1:%s 127.0.0.1:%s users:(("%s",pid=%s,fd=7))\n' "$1" "$(gateway_port)" "$3" "$2"
}
_gwc_unread_of() { jq -r '[.unread[].line] | join("|")' <<<"$1"; }
_gwc_named_of() { jq -r '[.programs[].name] | join("|")' <<<"$1"; }

# ROOT'S CONNECTION, GONE BY THE SECOND LOOK: a connection with no owner shown (root's) counts when it is there at either look.
test_callers_a_connection_of_root_counts_when_it_is_there_on_either_look() {
  _gwc_setup
  _gwc_looks "$(_gwc_ss_unnamed 40201)" ""
  local rep; rep="$(_gwc_report_for "")"
  _gwc_teardown
  case "$(_gwc_unread_of "$rep")" in *"a connection to the gateway"*) ;; *) echo "root's connection is dropped: [$(_gwc_unread_of "$rep")]"; return 1 ;; esac
}
# ANOTHER USER'S CONNECTION, GONE BY THE SECOND LOOK: counts on either look as root's does.
test_callers_a_connection_of_another_user_counts_when_it_is_there_on_either_look() {
  _gwc_setup
  _gwc_looks "$(_gwc_ss_unnamed 40202 4242)" ""
  local rep; rep="$(_gwc_report_for "")"
  _gwc_teardown
  case "$(_gwc_unread_of "$rep")" in *"a connection to the gateway"*) ;; *) echo "another user's connection is dropped: [$(_gwc_unread_of "$rep")]"; return 1 ;; esac
}
# ONE OF OURS THAT IS GONE BY THE SECOND LOOK: a request that ended while it was read is not counted.
test_callers_one_of_ours_that_is_gone_by_the_second_look_is_not_counted() {
  _gwc_setup
  _gwc_looks "$(_gwc_ss_unnamed 40203 "$(id -u)")" ""
  local rep; rep="$(_gwc_report_for "")"
  _gwc_teardown
  [ -z "$(_gwc_unread_of "$rep")" ] || { echo "a connection that closed is counted: [$(_gwc_unread_of "$rep")]"; return 1; }
}
# ONE OF OURS THAT STAYS: still there on the second look, it is counted.
test_callers_one_of_ours_that_stays_is_counted() {
  _gwc_setup
  _gwc_looks "$(_gwc_ss_unnamed 40204 "$(id -u)")" "$(_gwc_ss_unnamed 40204 "$(id -u)")"
  local rep; rep="$(_gwc_report_for "")"
  _gwc_teardown
  case "$(_gwc_unread_of "$rep")" in *"a connection to the gateway"*) ;; *) echo "a connection that stays is not counted: [$(_gwc_unread_of "$rep")]"; return 1 ;; esac
}
# ONE OF OURS THAT IS THERE ONLY ON THE SECOND LOOK: a connection still open at the second look is counted, whatever the first saw.
test_callers_one_of_ours_that_is_there_only_on_the_second_look_is_counted() {
  _gwc_setup
  _gwc_looks "" "$(_gwc_ss_unnamed 40205 "$(id -u)")"
  local rep; rep="$(_gwc_report_for "")"
  _gwc_teardown
  case "$(_gwc_unread_of "$rep")" in *"a connection to the gateway"*) ;; *) echo "a connection open at the second look is not counted: [$(_gwc_unread_of "$rep")]"; return 1 ;; esac
}
# A PROGRAM NAMED ON THE SECOND LOOK ONLY: its connection was unnamed at the first look, and it is listed by name, not as unread. It
# holds no key of the gateway in its environment, so nothing but that connection can name it.
test_callers_a_program_named_on_the_second_look_only_is_listed_by_name() {
  _gwc_setup
  _gwc_proc 2001 1 example-mesh "$T/mesh" example-mesh.service "LANG=C"
  _gwc_looks "$(_gwc_ss_unnamed 40206 "$(id -u)")" "$(_gwc_ss_named 40206 2001 example-mesh)"
  local rep; rep="$(_gwc_report_for "")"
  _gwc_teardown
  [ "$(_gwc_named_of "$rep")" = example-mesh.service ] || { echo "the program named on the second look is not listed: [$(_gwc_named_of "$rep")]"; return 1; }
  case "$(_gwc_unread_of "$rep")" in *"a connection to the gateway"*) echo "the named connection is unread"; return 1 ;; esac
}
