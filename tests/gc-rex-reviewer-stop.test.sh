# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/gc-rex-reviewer-retirement-helpers.sh"

# `cel agent stop reviewer --dry-run` says so: eligible because its PR ended;
# then the real run retires it.
test_targeted_rex_reviewer_of_an_ended_pr_without_a_round_dry_runs_then_retires() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_rounds none || return
  local out rc=0
  out="$(_rr_target "$RR_WS" widget 71 1)" || rc=$?
  assert_eq "$rc $(printf '%s' "$out" | jq -r '[.status, .reason] | join(" ")')" '0 eligible pull_request_ended' || { echo "$out"; return 1; }
  _rr_kept || return
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc $(printf '%s' "$out" | jq -r '[.status, .pane] | join(" ")')" "0 retired $RR_PANE" || { echo "$out"; return 1; }
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  _rr_preserved
}

# ...and every other protection holds for it: mail it has not read, a draft
# in its composer (on screen, or only in the runtime's memory), and its own
# verdict recorded after its last finished turn each keep it, touching nothing.
test_targeted_rex_reviewer_of_an_ended_pr_without_a_round_keeps_every_other_protection() {
  needs_proc_children || return 0
  local run condition rounds reason
  for run in '.mail=1@none@pending_reviewer_mail' \
    '.capture|=sub("─\n\n─"; "─\nUnsent user draft\n─")@none@unsent_composer_draft' \
    '.editorDraft="Unsent in-memory draft"@none@composer_not_empty' \
    '.@late@native_stop_not_after_verdict'; do
    IFS=@ read -r condition rounds reason <<< "$run"
    _rr_fixture
    cel_agent_list() { _rr_agents; }
    _rr_set "$condition"
    _rr_rounds "$rounds" || return
    local out rc=0
    out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
    assert_eq "$rc $(printf '%s' "$out" | jq -r '[.status, .reason] | join(" ")')" "3 protected $reason" || { echo "$run: $out"; return 1; }
    _rr_kept || return
    _rr_cleanup
  done
}

# `cel agent stop reviewer` and `cel pr land` share one targeted path.
test_targeted_rex_reviewer_retirement_dry_run_then_retires() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  local out rc=0
  out="$(_rr_target "$RR_WS" widget 71 1)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(printf '%s' "$out" | jq -r .status)" eligible || return
  _rr_kept || return
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(printf '%s' "$out" | jq -r '[.status, .pane] | join(" ")')" "retired $RR_PANE" || return
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  _rr_preserved
}

test_targeted_rex_reviewer_retirement_counts_a_tagged_cargo_target_as_one_cache_entry() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_cargo_target valid
  local out rc=0 packet
  out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .status)" retired || return
  _rr_exited || return
  _rr_preserved || return
  packet="$(printf '%s' "$out" | jq -r .prepared)"
  assert_eq "$(jq -c '[.version, [.artifacts.entries[] | select(.kind == "cache")]]' "$packet")" \
    "[3,[{\"path\":\"rust/target\",\"kind\":\"cache\",\"bytes\":$((1536 * 1024 * 1024 + $(stat -c %s "$RR_CO/rust/target/CACHEDIR.TAG")))}]]" || return
  assert_eq "$(jq '[.artifacts.entries[] | select(.path | startswith("rust/target/"))] | length' "$packet")" 0 || return
  _rr_cleanup
}

test_targeted_rex_reviewer_retirement_inventories_an_untrusted_cargo_tag_and_refuses_past_the_cap() {
  needs_proc_children || return 0
  local kind out rc
  for kind in bad symlink; do
    _rr_fixture
    cel_agent_list() { _rr_agents; }
    _rr_cargo_target "$kind"
    rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "$kind: retired"; return 1; }
    assert_eq "$(printf '%s' "$out" | jq -r .reason)" artifact_byte_inventory_too_large || { echo "$kind: $out"; return 1; }
    _rr_kept || return
    _rr_cleanup
  done
}

test_targeted_rex_reviewer_retirement_counts_a_locked_node_modules_as_one_cache_entry() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_node_modules with
  local out rc=0 packet
  out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .status)" retired || return
  _rr_exited || return
  _rr_preserved || return
  packet="$(printf '%s' "$out" | jq -r .prepared)"
  assert_eq "$(jq -c '[.version, [.artifacts.entries[] | select(.kind == "cache") | [.path, .bytes]]]' "$packet")" '[3,[["node_modules",25000]]]' || return
  _rr_cleanup
}

test_targeted_rex_reviewer_retirement_walks_a_node_modules_with_no_lockfile_and_refuses_past_the_cap() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_node_modules without
  local out rc=0
  out="$(_rr_target "$RR_WS" widget 71 1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "the dry run said eligible: $out"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .reason)" artifact_inventory_too_large || { echo "$out"; return 1; }
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "retired"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .reason)" artifact_inventory_too_large || { echo "$out"; return 1; }
  _rr_kept || return
  _rr_cleanup
}

test_targeted_rex_reviewer_retirement_refuses_open_absent_and_herdr_targets() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  local out rc=0
  _rr_set '.prState="OPEN"'
  out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(printf '%s' "$out" | jq -r '[.status, .reason] | join(" ")')" 'protected pull_request_open' || return
  rc=0; out="$(_rr_target "$RR_WS" widget 72 0)" || rc=$?
  assert_eq "$rc" 4 || return
  reviewers_write "$(reviewers_rows | jq 'map(.pane="window:pane" | .backend="herdr")')"
  cel_agent_list() { printf '%s' '{"result":{"agents":[{"pane_id":"window:pane","name":"widget-pr-71-review","agent_status":"idle","cwd":"/fixture","backend":"herdr"}]}}'; }
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 4 || return
  assert_eq "$(printf '%s' "$out" | jq -r .reason)" herdr_reviewer_keeps_gc_path || return
  cel_agent_list() { return 1; }
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 2 || return
  kill -0 "$RR_PID" && [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 0 || return
  _rr_preserved
}

# A REVIEWER WHOSE RUNTIME ALREADY ENDED - here, with its Rex server - has
# nothing left to retire: its PID generation has exited and its terminal is
# gone. `cel agent stop reviewer` used to answer unknown
# (runtime_generation_exited) and keep the row that refused every relaunch
# for the PR; it reconciles it now: the row goes, the evidence stays.
test_stop_reviewer_reconciles_a_reviewer_whose_runtime_and_terminal_are_gone() {
  _rr_fixture
  _rr_no_roster
  _rr_end_runtime
  _rr_set '.sessionGone=true'
  local rc=0
  _rr_stop --dry-run || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(jq -r '[.status, .reason, .terminal] | join(" ")' "$RR_T/stop.out")" 'eligible runtime_already_ended gone' || return
  assert_contains "$(cat "$RR_T/stop.err")" 'would reconcile: runtime already ended' || return
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  rc=0; _rr_stop || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(jq -r '[.status, .reason, .pane] | join(" ")' "$RR_T/stop.out")" "reconciled runtime_already_ended $RR_PANE" || return
  assert_contains "$(cat "$RR_T/stop.err")" 'reconciled: runtime already ended' || return
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  # nothing was closed, and its forge was not asked: there was nothing to retire
  assert_eq "$(jq -s '[.[] | select((.cmd == "rex" and (.args | index("kill"))) or .cmd == "gh")] | length' "$RR_T/calls.jsonl")" 0 || return
  _rr_preserved
}

# A REVIEWER THAT DIED WITH THE BOX: its PID generation exited, and the
# terminal a restarted Rex server restored in its place is still shown -
# holding only the finished program (Rex omits child and foreground and
# records the last exit). `cel agent stop reviewer` (`cel gc
# retire-reviewer`) answered unknown (runtime_generation_exited) and kept the
# row that refused every relaunch; it reconciles it now, its PR still open:
# only the row goes, the receipt, native session and verdict stay, nothing is
# closed, its forge is not asked, and the reconcile is recorded beside the
# retirement proofs.
test_stop_reviewer_reconciles_a_reviewer_whose_runtime_died_with_its_terminal_still_shown() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .prState="OPEN"'
  _rr_no_roster
  _rr_end_runtime
  local rc=0 record
  _rr_stop --dry-run || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason, .terminal] | join(" ")' "$RR_T/stop.out")" 'eligible runtime_already_ended finished 0' || return
  assert_contains "$(cat "$RR_T/stop.err")" 'would reconcile: runtime already ended' || return
  assert_contains "$(cat "$RR_T/stop.err")" 'its terminal shows only its finished program (exit 0)' || return
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  ! compgen -G "$CEL_REX_STATE/retirements/*" >/dev/null || { echo 'a dry run recorded a reconcile'; return 1; }
  rc=0; _rr_stop || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason, .terminal, .pane] | join(" ")' "$RR_T/stop.out")" "reconciled runtime_already_ended finished 0 $RR_PANE" || return
  assert_contains "$(cat "$RR_T/stop.err")" 'reconciled: runtime already ended' || return
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  record="$(jq -r .evidence "$RR_T/stop.out")"
  assert_eq "$record" "$CEL_REX_STATE/retirements/reconciled/$RR_ALIAS-$RR_PID-$RR_PID_START.json" || return
  jq -e --arg n "$RR_NATIVE" --arg h "${RR_NATIVE_BEFORE%% *}" --argjson pid "$RR_PID" \
    '.stage == "reconciled" and .reason == "runtime_already_ended" and .terminal == "finished 0" and .pr == "71"
     and .receipt.identity.pid == $pid and .native.path == $n and .native.sha256 == $h' "$record" >/dev/null || { cat "$record"; return 1; }
  # nothing closed or killed, its forge never asked
  assert_eq "$(jq -s '[.[] | select((.cmd == "rex" and ((.args | index("kill")) or (.args | index("close")))) or .cmd == "gh")] | length' "$RR_T/calls.jsonl")" 0 || return
  _rr_preserved || return
  unset RR_WINDOW
}

# A REVIEWER WHOSE TERMINAL A REX RESTART RESTORED AS A SHELL: its runtime
# ended with the server, and the restarted server shows its terminal running
# a fresh login shell (last exit null, child and foreground that same shell,
# as seen on the box). `cel agent stop reviewer` reconciles it, recording
# `terminal: restored-shell`. That shell with a program in front of it, or
# with a background job of its own, is not idle: the answer stays unknown and
# the row stays.
test_stop_reviewer_reconciles_a_reviewer_whose_terminal_rex_restored_as_a_shell() {
  needs_proc_children || return 0
  export RR_WINDOW=1 CEL_REX_LOGIN_SHELL=zsh
  _rr_fixture
  _rr_set '.windowScope=true | .prState="OPEN"'
  _rr_no_roster
  _rr_end_runtime
  local idle job rc=0 i
  idle="$(env -u CEL_REX_RECORD sleep 300 >/dev/null 2>&1 & printf '%s' "$!")"
  job="$(env -u CEL_REX_RECORD /bin/sh -c 'sleep 300 & wait' >/dev/null 2>&1 & printf '%s' "$!")"
  for ((i = 0; i < 100; i++)); do [ -z "$(cat /proc/"$job"/task/*/children 2>/dev/null)" ] || break; sleep .05; done
  _rr_restored_shell_reconciles "$idle" "$job" || rc=$?
  { pkill -P "$job"; kill "$idle" "$job"; } 2>/dev/null || true
  unset RR_WINDOW CEL_REX_LOGIN_SHELL
  return "$rc"
}

# Everything else gets the answer it got before, and the row stays: a runtime
# that still runs (the answer of its PR; or, with Rex not answering, never a
# reconcile), and - its runtime ended - a terminal running something after
# it, a terminal whose exit Rex did not record, a Rex that does not answer,
# a receipt that cannot be read.
test_stop_reviewer_keeps_its_answer_while_the_runtime_lives_or_its_end_is_unproven() {
  _rr_fixture
  local rc=0 condition
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN" | .sessionGone=true'
  _rr_stop || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected pull_request_open' || return
  _rr_kept || return
  _rr_no_roster
  _rr_set '.prState="MERGED" | .sessionGone=false | .inspectFailure=true | .listFailure=true'
  rc=0; _rr_stop || rc=$?
  [ "$rc" != 0 ] || { cat "$RR_T/stop.out"; return 1; }
  [ "$(jq -r .status "$RR_T/stop.out")" != reconciled ] || return 1
  _rr_kept || return
  _rr_end_runtime
  for condition in '.replacementAfterExit=true' '.unknownLastExit=true' '.inspectFailure=true | .listFailure=true'; do
    _rr_set '.inspectFailure=false | .listFailure=false | .replacementAfterExit=false | .unknownLastExit=false'
    _rr_set "$condition"
    rc=0; _rr_stop || rc=$?
    assert_eq "$rc" 2 || { echo "$condition"; return 1; }
    assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'unknown runtime_generation_exited' || { echo "$condition"; return 1; }
    assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || { echo "$condition"; return 1; }
    ! grep -q reconcile "$RR_T/stop.err" || { echo "$condition"; return 1; }
  done
  _rr_set '.inspectFailure=false | .listFailure=false'
  printf 'not json\n' > "$RR_RECEIPT"
  rc=0; _rr_stop || rc=$?
  assert_eq "$rc" 2 || return
  [ "$(jq -r .status "$RR_T/stop.out")" = unknown ] || return 1
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  ! compgen -G "$CEL_REX_STATE/retirements/reconciled/*" >/dev/null || return 1
  _rr_preserved
}

# A process the dead runtime started that outlived it (a tool's job) still
# carries its launch: the row stays until that ends too, then it reconciles.
test_stop_reviewer_keeps_a_dead_reviewer_while_a_process_it_started_runs_on() {
  export RR_JOB=1
  _rr_fixture
  _rr_no_roster
  local job rc=0 i
  job="$(cat "$RR_T/job.pid")"
  kill -9 "$RR_PID"; wait "$RR_PID" 2>/dev/null || true
  kill -0 "$job" || return 1
  _rr_stop || rc=$?
  assert_eq "$rc" 2 || { kill "$job"; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'unknown runtime_generation_exited' || { kill "$job"; return 1; }
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || { kill "$job"; return 1; }
  kill "$job"
  for ((i = 0; i < 100; i++)); do [ -e "/proc/$job" ] || break; sleep .05; done
  rc=0; _rr_stop || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out"; return 1; }
  assert_eq "$(jq -r '[.status, .terminal] | join(" ")' "$RR_T/stop.out")" 'reconciled finished 0' || return
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  unset RR_JOB
  _rr_preserved
}

# THE RACE BEHIND THAT TEST'S CI FLAKE. The native side publishes each
# response by rename, over the previous one (the exit answer replaces the
# inspect answer). A poll that opens the old file and re-checks the name after
# the rename must read again, not refuse the whole retirement with
# evidence_changed_during_read. A separate process replaces stale responses
# back to back while the handshake polls, then publishes the real answer.
test_rex_retirement_handshake_reads_through_a_response_replaced_mid_read() {
  needs_proc_children || return 0
  local T; T="$(mktemp -d)"; chmod 700 "$T"
  local rc=0 out
  # A script file, not stdin: retire.mjs runs as a CLI when argv[1] is "-".
  cat > "$T/handshake.mjs" <<'NODE'
import fs from 'node:fs'; import path from 'node:path'; import {spawn} from 'node:child_process'; import {pathToFileURL} from 'node:url';
const [root, dir, node] = process.argv.slice(2);
const {nativeHandshake} = await import(pathToFileURL(path.join(root, 'tools/reviewers/retire.mjs')));
const receipt = path.join(dir, 'reviewer.json'), protocol = `${receipt}.retirement`;
fs.mkdirSync(protocol, {mode: 0o700});
const identity = {name: 'widget-pr-71-review', pid: 4242, pid_start: '7', agent_session: {value: '/native.jsonl'}};
const churner = spawn(node, ['--input-type=module', '-e', `
import fs from 'node:fs';
const [protocol, identity] = [process.argv[1], JSON.parse(process.argv[2])];
const response = protocol + '/response.json';
let n = 0;
const publish = value => { const t = response + '.' + (n++) + '.tmp'; fs.writeFileSync(t, JSON.stringify(value) + '\\n', {mode: 0o600}); fs.renameSync(t, response); };
const stale = {version: 1, type: 'cel-reviewer-retirement-response', phase: 'inspect', nonce: 'stale', pad: 'x'.repeat(60000)};
const until = Date.now() + 2500;
while (Date.now() < until) publish(stale);
const request = JSON.parse(fs.readFileSync(protocol + '/request.json', 'utf8'));
publish({version: 1, type: 'cel-reviewer-retirement-response', phase: request.phase, nonce: request.nonce,
  name: identity.name, pid: identity.pid, pid_start: identity.pid_start, native_session: identity.agent_session.value,
  observed_at: Date.now(), status: 'ready', reason: '', live_leaf: 'leaf', is_idle: true, sdk_pending: false,
  native_turn_active: false, inbox_owed: false, inbox_pending: false, inbox_waking: false, composer_empty: true, exit_committed: false});
`, protocol, JSON.stringify(identity)], {stdio: 'inherit'});
const exited = new Promise(resolve => churner.on('exit', resolve));
try {
  const {response} = await nativeHandshake(receipt, identity, 'inspect', 'the-nonce');
  console.log(`answered ${response.nonce}`);
} catch (error) { console.log(`refused ${error.message}`); }
await exited;
NODE
  out="$("$RR_NODE" "$T/handshake.mjs" "$RR_SOURCE_ROOT" "$T" "$RR_NODE" 2>&1)" || rc=$?
  rm -rf "$T"
  [ "$rc" = 0 ] || { echo "$out"; return 1; }
  assert_eq "$out" 'answered the-nonce'
}

# b231 `--open-pr`: an IDLE reviewer of an OPEN PR is retired on purpose once
# its own verdict is on record. The transcript, the verdict ledger and the
# checkout (uncommitted files included) stay; the row and the receipt go.
test_stop_open_pr_retires_deliberately_and_keeps_transcript_verdicts_and_dirty_checkout() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  _rr_rounds stale || return # its own approval of an older head is still on record
  printf 'uncommitted fix in progress\n' > "$RR_CO/uncommitted-fix.txt"
  local rc=0
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason, .pane] | join(" ")' "$RR_T/stop.out")" "retired pull_request_open_deliberate $RR_PANE" || return
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  assert_eq "$(cat "$RR_CO/uncommitted-fix.txt")" 'uncommitted fix in progress' || return
  _rr_preserved || return
  assert_contains "$(cat "$RR_T/stop.err")" "$RR_NATIVE" || return
  assert_contains "$(cat "$RR_T/stop.err")" "$RR_WS/.cel/solo-reviews.json" || return
  assert_contains "$(cat "$RR_T/stop.err")" "$RR_CO" || return
  _rr_cleanup
}

# Each refusal names its own condition, and closes nothing: not idle, unread
# mail, and no verdict of its own on record for any head.
test_stop_open_pr_refuses_a_working_reviewer_unread_mail_and_an_unrecorded_verdict() {
  needs_proc_children || return 0
  local run condition reason rc
  for run in 'receipt@reviewer_not_idle' 'mail@pending_reviewer_mail' 'rounds@no_recorded_verdict'; do
    IFS=@ read -r condition reason <<< "$run"
    _rr_fixture
    cel_agent_list() { _rr_agents; }
    _rr_set '.prState="OPEN"'
    case "$condition" in
      receipt) _rr_receipt_set '.agent_status="working"' ;;
      mail) _rr_set '.mail=1' ;;
      rounds) _rr_rounds none || return ;;
    esac
    rc=0; _rr_stop --open-pr || rc=$?
    assert_eq "$rc" 3 || { echo "$run: $(cat "$RR_T/stop.out")"; return 1; }
    assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" "protected $reason" || { echo "$run: $(cat "$RR_T/stop.out")"; return 1; }
    _rr_kept || return
    _rr_no_close || return
    _rr_cleanup
  done
}

# Without the flag an open PR is refused as before, and what is printed names the option.
test_stop_without_the_flag_refuses_an_open_pr_and_names_the_option() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected pull_request_open' || return
  assert_contains "$(cat "$RR_T/stop.err")" '--open-pr' || return
  _rr_kept || return
  _rr_cleanup
}

# A dry run of the deliberate retirement says so, and changes nothing.
test_stop_open_pr_dry_run_changes_nothing() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop --open-pr --dry-run || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'eligible pull_request_open_deliberate' || return
  _rr_kept || return
  _rr_no_close || return
  _rr_cleanup
}

# --open-pr and --wedged are two different retirements: asked together, the
# command refuses and nothing runs.
test_stop_open_pr_and_wedged_are_mutually_exclusive() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop --open-pr --wedged || rc=$?
  assert_eq "$rc" 1 || return
  assert_contains "$(cat "$RR_T/stop.err")" 'at most one of --open-pr and --wedged' || return
  _rr_kept || return
  _rr_cleanup
}

# THE KEPT CHECKOUT SURVIVES A LATER SWEEP: after a deliberate retirement of its
# reviewer while the PR is still open, the sweep (with no row for it) removes
# nothing, the uncommitted work included.
test_open_pr_kept_checkout_survives_a_later_sweep_while_its_pr_is_open() {
  needs_proc_children || return 0
  RR_KEPT=1 _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  _rr_exited || return
  _rr_gc 0 '{"result":{"agents":[]}}'
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  [ -f "$RR_CO/uncommitted-fix.txt" ] || { echo 'the sweep took the uncommitted work'; return 1; }
  git -C "$RR_CO" rev-parse --git-dir >/dev/null 2>&1 || { echo 'the sweep removed the checkout'; return 1; }
  _rr_preserved || return
  _rr_cleanup
}

test_start_after_an_open_pr_retirement_uses_the_configured_model_in_the_kept_checkout() {
  needs_proc_children || return 0
  RR_KEPT=1 _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || return
  _rr_exited || return
  _rr_start_stubs
  rc=0; cmd_run reviewer --repo widget --pr 71 --workspace bundle --session-backend rex >"$RR_T/start.out" 2>&1 || rc=$?
  assert_contains "$(cat "$RR_T/launch.txt" 2>/dev/null)" 'claude-opus-5-6' || { echo "start rc $rc: $(cat "$RR_T/start.out")"; return 1; }
  assert_contains "$(cat "$RR_T/launch.txt")" "$RR_CO" || return
  [ "$(find "$RR_T/state/cel/reviews" -mindepth 1 -maxdepth 1 | wc -l)" = 1 ] || { echo 'a sibling round checkout was cut'; return 1; }
  [ -f "$RR_CO/uncommitted-fix.txt" ] || return 1
  local brief; brief="$(cat "$RR_WS/.cel/reviews/pr-71/role-reviewer.md")"
  assert_contains "$brief" 'Earlier verdicts on this PR' || return
  assert_contains "$brief" 'Fixture review' || return
  # the fixture's checkout is at another commit than the PR's head, with a file of the earlier reviewer's
  assert_contains "$brief" "It is at \`$(git -C "$RR_CO" rev-parse HEAD)\`, NOT at the head" || return
  assert_contains "$brief" 'uncommitted-fix.txt' || return
  # somebody standing in the kept checkout: nothing starts beside them
  cel_agent_list() { jq -cn --arg c "$RR_CO" '{result:{agents:[{pane_id:"rex/other/1",name:"someone",cwd:$c}]}}'; }
  : > "$RR_T/launch.txt"; rc=0
  ( cmd_run reviewer --repo widget --pr 71 --workspace bundle --session-backend rex ) >"$RR_T/start2.out" 2>&1 || rc=$?
  [ "$rc" != 0 ] && [ ! -s "$RR_T/launch.txt" ] || { echo "started in an occupied checkout: $(cat "$RR_T/start2.out")"; return 1; }
  _rr_cleanup
}

# The retired reviewer read a ROUND checkout, and an older retirement kept the plain path: the start goes
# to the round, the one kept last, with its files and the earlier verdicts.
test_start_after_an_open_pr_retirement_goes_to_the_round_checkout_kept_last() {
  needs_proc_children || return 0
  RR_KEPT=1 RR_ROUND=.round.Ab12Cd _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0 base="${RR_CO%.round.*}"
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  _rr_exited || return
  git -C "$RR_WS/repos/widget" worktree add -q --detach "$base" HEAD
  jq -n --arg c "$base" '{at:"2026-01-01T00:00:00.000Z",openPr:true,repo:"widget",pr:71,checkout:$c}' > "$CEL_REX_STATE/retirements/older.retired.json"
  _rr_start_stubs
  assert_eq "$(_run_reviewer_kept_checkout widget 71 "" review)" "$RR_CO" || return
  rc=0; cmd_run reviewer --repo widget --pr 71 --workspace bundle --session-backend rex >"$RR_T/start.out" 2>&1 || rc=$?
  assert_contains "$(cat "$RR_T/launch.txt" 2>/dev/null)" "$RR_CO" || { echo "start rc $rc: $(cat "$RR_T/start.out")"; return 1; }
  assert_eq "$(find "$RR_T/state/cel/reviews" -mindepth 1 -maxdepth 1 | wc -l)" 2 || { echo 'another round checkout was cut'; return 1; }
  assert_contains "$(cat "$RR_WS/.cel/reviews/pr-71/role-reviewer.md")" 'Earlier verdicts on this PR' || return
  # the round gone, the older one is what is left
  rm -rf "$RR_CO"
  assert_eq "$(_run_reviewer_kept_checkout widget 71 "" review)" "$base" || return
  _rr_cleanup
}

# An --open-pr retirement interrupted before its last proof, and finished by a second run, is still found
# as a kept checkout.
test_stop_open_pr_finished_on_a_rerun_still_names_the_kept_checkout() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  cp -p "$RR_RECEIPT" "$RR_T/receipt.kept"; cp -p "$CEL_REVIEWERS_STATE" "$RR_T/rows.kept"
  local rc=0 f
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || return
  _rr_exited || return
  f="$(ls "$CEL_REX_STATE"/retirements/*.retired.json)"
  rm "$f"; cp -p "$RR_T/receipt.kept" "$RR_RECEIPT"; cp -p "$RR_T/rows.kept" "$CEL_REVIEWERS_STATE"
  rc=0; _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -c '[.recoveredFromPrepared, .openPr, .repo, .pr, .checkout]' "$f")" "[true,true,\"widget\",71,\"$RR_CO\"]" || return
  assert_eq "$(jq -r .openPr "$RR_T/stop.out")" true || return
  _rr_cleanup
}

# A clean kept checkout moves to the PR's head before its new reviewer reads it; one with files stays put.
test_kept_checkout_moves_to_the_head_only_when_nothing_is_uncommitted() {
  source "$CEL_ROOT/lib/run.sh"
  local T old new; T="$(mktemp -d)"
  git init -q "$T/r"; g() { git -C "$T/r" -c user.email=f@example.invalid -c user.name=F "$@"; }
  g commit -q --allow-empty -m one; old="$(g rev-parse HEAD)"
  g commit -q --allow-empty -m two; new="$(g rev-parse HEAD)"
  g worktree add -q --detach "$T/k" "$old"
  echo mine > "$T/k/note.txt"
  _run_reviewer_kept_sync "$T/k" 71 "$new"
  assert_eq "$(git -C "$T/k" rev-parse HEAD) $(cat "$T/k/note.txt")" "$old mine" || { rm -rf "$T"; return 1; }
  assert_contains "$(_run_reviewer_kept_brief "$T/k" "$new")" "$old" || { rm -rf "$T"; return 1; }
  rm "$T/k/note.txt"
  _run_reviewer_kept_sync "$T/k" 71 "$new"
  assert_eq "$(git -C "$T/k" rev-parse HEAD)" "$new" || { rm -rf "$T"; return 1; }
  assert_eq "$(_run_reviewer_kept_brief "$T/k" "$new")" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# b230 `--wedged`: a reviewer stuck 'working' on a PR that merged is ended by
# closing its own Rex block, and the existing reconcile drops only its row.
# Its receipt, checkout, native session and verdicts stay; the evidence is
# saved first, owner-only, with the PR's state and head and the last progress.
test_stop_wedged_merged_pr_closes_its_block_keeps_session_and_names_evidence() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  local rc=0 ev
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'reconciled runtime_already_ended' || return
  _rr_exited || return
  [ -f "$RR_RECEIPT" ] || { echo 'the receipt was removed'; return 1; }
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  _rr_preserved || return
  assert_eq "$(jq -s '[.[] | select(.cmd=="rex" and (.args|index("block")) != null and (.args|index("close")) != null)] | length' "$RR_T/calls.jsonl")" 1 || return
  assert_eq "$(jq -s '[.[] | select(.cmd=="rex" and (.args|index("kill")) != null)] | length' "$RR_T/calls.jsonl")" 0 || return
  ev="$(ls "$CEL_REX_STATE"/retirements/wedged-*.json 2>/dev/null | head -1)"
  [ -n "$ev" ] || { echo 'no wedged evidence was saved'; return 1; }
  assert_eq "$(stat -c %a "$ev")" 600 || return
  assert_eq "$(jq -r '[.pullRequest.state, .pullRequest.headRefOid, .receipt.copy.name] | join(" ")' "$ev")" "MERGED $RR_HEAD $RR_ALIAS" || return
  jq -e '.progress.at == "2026-01-01T00:02:00.000Z" and (.progress.source | type == "string" and length > 0)' "$ev" >/dev/null || { echo "progress not recorded: $(cat "$ev")"; return 1; }
  assert_contains "$(cat "$RR_T/stop.err")" 'MERGED' || return
  assert_contains "$(cat "$RR_T/stop.err")" '2026-01-01' || return
  _rr_cleanup
}

# Recent progress - an entry written just now - keeps it: refused, and nothing is closed.
test_stop_wedged_refuses_recent_progress_and_closes_nothing() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  jq -nc --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{type:"message",id:"fresh",parentId:"final",timestamp:$t,message:{role:"assistant",content:[{type:"text",text:"still reading"}],stopReason:"toolUse"}}' >> "$RR_NATIVE"
  local rc=0
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 3 || { cat "$RR_T/stop.out"; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected recent_progress' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

# It resumes after the first look, while the forge is asked again: its log moved, its receipt did not.
test_stop_wedged_refuses_a_reviewer_that_resumed_just_before_the_close() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  _rr_set '.resumesAtSecondRead=true'
  local rc=0
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 3 || { cat "$RR_T/stop.out"; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected recent_progress' || return
  _rr_no_close || return
  _rr_cleanup
}

# An open PR is refused for --wedged too.
test_stop_wedged_refuses_an_open_pr() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge OPEN
  local rc=0
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected pull_request_open' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

# An idle reviewer is not wedged: refused, and the refusal points at the plain stop.
test_stop_wedged_refuses_an_idle_reviewer_and_points_at_the_plain_stop() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  _rr_receipt_set '.agent_status="idle"'
  local rc=0
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected reviewer_idle_not_wedged' || return
  assert_contains "$(cat "$RR_T/stop.err")" 'retire it with the plain command: cel agent stop reviewer widget#71' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

# A dry run of --wedged answers from the same proofs and writes nothing: no
# evidence record, no close, the receipt byte-identical.
test_stop_wedged_dry_run_changes_nothing() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  local before rc=0
  before="$(sha256sum "$RR_RECEIPT")"
  _rr_stop --wedged --dry-run || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'eligible wedged_runtime' || return
  assert_eq "$(sha256sum "$RR_RECEIPT")" "$before" || return
  _rr_no_close || return
  _rr_no_wedge_evidence || return
  _rr_kept || return
  _rr_cleanup
}

# THE SESSION LOG MOVED: its folder is gone, so the log found under the
# sessions root by its session id is read, its last entry counts, and the
# answer says the log is unwritable at the place the receipt records.
test_stop_wedged_reads_a_moved_session_log_under_the_sessions_root_and_says_so() {
  needs_proc_children || return 0
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  mkdir -p "$RR_T/pi/sessions/moved" && mv "$RR_NATIVE" "$RR_T/pi/sessions/moved/native.jsonl" && rmdir "$(dirname "$RR_NATIVE")"
  local rc=0 ev
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_contains "$(cat "$RR_T/stop.err")" 'unwritable session log' || return
  ev="$(ls "$CEL_REX_STATE"/retirements/wedged-*.json 2>/dev/null | head -1)"
  [ -n "$ev" ] || { echo 'no wedged evidence was saved'; return 1; }
  assert_eq "$(jq -r '[.progress.unwritableSessionLog, .progress.path] | join(" ")' "$ev")" "true $RR_T/pi/sessions/moved/native.jsonl" || return
  _rr_exited || return
  _rr_cleanup
}

# A threshold that is not digits refuses before anything is read or closed.
test_stop_wedged_refuses_an_invalid_threshold() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  local rc=0
  CEL_REVIEWER_WEDGED_MIN=2x _rr_stop --wedged || rc=$?
  [ "$rc" != 0 ] || { echo 'accepted a threshold of 2x'; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'unknown wedged_threshold_invalid' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

# The plain sweep and `cel pr land` still refuse a wedged-looking reviewer: a
# reviewer that is working is never retired by either, and --wedged is not on
# their path.
test_wedged_shape_is_still_refused_by_gc_and_pr_land() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  _rr_gc
  _rr_kept || return
  local rc=0
  _rr_target "$RR_WS" widget 71 0 >"$RR_T/land.out" 2>/dev/null || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/land.out")" 'protected reviewer_not_idle' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

# A reviewer's window moved by hand into the product's session (its id and block
# kept), and the session it left closed: its receipt and row still name that
# session. Rex has its block, so the reviewer retires that block.
test_targeted_rex_reviewer_follows_its_window_when_its_session_was_closed() {
  needs_proc_children || return 0
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .movedBlock=true'
  cel_agent_list() { _rr_agents; }
  local out rc=0
  out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(printf '%s' "$out" | jq -r '[.status, .pane] | join(" ")')" "retired $RR_PANE" || return
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(jq -r '.windowAbsent // false' "$RR_T/boundary.json")" true || return
  _rr_preserved || return
  unset RR_WINDOW
  _rr_cleanup
}

# A reviewer whose block Rex holds in no session at all is refused, named, and
# nothing is closed or rewritten: the follow finds no block to move to, and Rex
# refuses the close of a session it no longer has.
test_targeted_rex_reviewer_whose_block_is_in_no_session_is_refused_and_named() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .sessionGone=true'
  cel_agent_list() { _rr_agents; }
  local out rc=0 before
  before="$(sha256sum "$RR_RECEIPT")"
  out="$(_rr_target "$RR_WS" widget 71 0 2>/dev/null)" || rc=$?
  [ "$rc" != 0 ] || { echo 'a reviewer whose block is in no session was retired'; return 1; }
  printf '%s' "$out" | jq -e '.status != "retired" and (.reason | type == "string" and length > 0)' >/dev/null \
    || { echo "refusal is not named: $out"; return 1; }
  assert_eq "$(sha256sum "$RR_RECEIPT")" "$before" || return
  assert_eq "$(jq -r '.windowAbsent // false' "$RR_T/boundary.json")" false || return
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  [ "$(jq -s '[.[] | select(.cmd=="rex" and (.args|index("kill")))] | length' "$RR_T/calls.jsonl")" = 0 ] || return 1
  _rr_preserved || return
  unset RR_WINDOW
  _rr_cleanup
}

# A DRY RUN WRITES NOTHING. A reviewer whose window moved by hand is followed to
# its block for the dry run's answer only: its receipt stays byte-identical.
test_targeted_rex_reviewer_dry_run_of_a_moved_window_leaves_its_receipt_as_it_was() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .movedBlock=true'
  cel_agent_list() { _rr_agents; }
  local before
  before="$(sha256sum "$RR_RECEIPT")"
  _rr_target "$RR_WS" widget 71 1 >/dev/null 2>&1 || true
  assert_eq "$(sha256sum "$RR_RECEIPT")" "$before" || return
  unset RR_WINDOW
  _rr_cleanup
}

# A MOVED REVIEWER THAT FAILS A LATER PROOF KEEPS ITS RECEIPT AS IT WAS. An extra
# terminal in its window refuses the retirement after the block has been
# followed: the refusal leaves the receipt byte-identical and the reviewer running.
test_targeted_rex_reviewer_refused_after_its_window_moved_keeps_its_receipt() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .movedBlock=true | .extraBlock=true'
  cel_agent_list() { _rr_agents; }
  local before out
  before="$(sha256sum "$RR_RECEIPT")"
  out="$(_rr_target "$RR_WS" widget 71 0 2>/dev/null)" || true
  printf '%s' "$out" | jq -e '.status != "retired"' >/dev/null || { echo "retired past an extra terminal: $out"; return 1; }
  assert_eq "$(sha256sum "$RR_RECEIPT")" "$before" || return
  _rr_kept || return
  unset RR_WINDOW
  _rr_cleanup
}
