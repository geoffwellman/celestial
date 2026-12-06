# shellcheck shell=bash
# Rex server restarts (the safety net) and the managed rex upgrade, against a
# fake Rex server, fake apt and a fake `cel` that plays the canonical launch.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/steward.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # the steward's alerts to root go through `cel inbox` (Rust)

_rg_setup() {
  RT="$(mktemp -d)"
  export CEL_REX_STATE="$RT/state" CEL_REX_BIN="$RT/bin/rex" CEL_ORCH_SESSIONS="$RT/sessions.json"
  export CEL_INBOX_DIR="$RT/inbox" CEL_REGISTRY="$RT/registry.yaml" CEL_STEWARD_STATE="$RT/steward-state"
  export CEL_REX_RESUME_SETTLE_SECS=0 CEL_REX_RESUME_RETRY_SECS=0 CEL_REX_ADMIT_POLLS=100 CEL_REX_SERVER_WAIT_TENTHS=20 REXT_LOG="$RT/relaunched" CEL_INBOX_NOTIFY=0
  export REXT_SRV="$RT/srv" REXT_CALLS="$RT/calls"
  _STEWARD_STATE="$CEL_STEWARD_STATE"
  mkdir -p "$RT/bin" "$RT/celroot/bin" "$RT/ws" "$CEL_REX_STATE" "$CEL_INBOX_DIR" "$REXT_SRV/sess"
  # The plane as installed, except `cel` itself (below).
  local e
  for e in "$CEL_ROOT"/*; do [ "${e##*/}" = bin ] || ln -s "$e" "$RT/celroot/${e##*/}"; done
  printf 'name: alpha\nrepos: [{name: widget}]\n' > "$RT/ws/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/ws"}\n' "$RT" > "$CEL_REGISTRY"
  printf '{}' > "$CEL_ORCH_SESSIONS"
  # The old server: tailnet on, API revision 0, persistent.
  printf instance-A > "$REXT_SRV/instance"; printf running > "$REXT_SRV/tailscale"
  printf 0 > "$REXT_SRV/api"; printf v1 > "$REXT_SRV/version"; printf false > "$REXT_SRV/exit_empty"
  # The Rex server. Sessions are files <id>: "<label>\t<block>\t<runtime pid|>".
  # An --exit-empty server exits when its last session closes.
  cat > "$RT/bin/rex" <<'SH'
#!/bin/bash
[ "$1" = --autostart=false ] || { echo "autostart was not refused: $*" >&2; exit 9; }
shift
S="$REXT_SRV"
[ -s "$S/instance" ] || exit 1
case "$*" in
  'server status --json')
    jq -n --arg i "$(cat "$S/instance")" --arg t "$(cat "$S/tailscale")" --argjson a "$(cat "$S/api")" \
      --arg v "$(cat "$S/version")" --argjson e "$(cat "$S/exit_empty")" \
      '{instance_id:$i, rex_version:$v, api_revision:$a, exit_empty:$e, tailscale:{state:$t}}' ;;
  'server tailscale on') echo 'tailscale on' >> "$REXT_CALLS"; printf running > "$S/tailscale" ;;
  'ls --json')
    for f in "$S"/sess/*; do [ -f "$f" ] || continue
      IFS=$'\t' read -r l b p < "$f"; jq -nc --arg s "${f##*/}" --arg l "$l" '{session_id:$s,label:$l}'
    done | jq -sc '{sessions: .}' ;;
  'session inspect '*' --json')
    f="$S/sess/$3"; [ -f "$f" ] || exit 1
    IFS=$'\t' read -r l b p < "$f"
    # block "none": a session whose topology shows no block at all
    if [ "$b" = none ]; then jq -n --arg s "$3" '{session_id:$s, windows:[{window_id:"w", layers:[{blocks:[]}]}]}'
    else jq -n --arg s "$3" --arg b "$b" '{session_id:$s, windows:[{window_id:"w", layers:[{blocks:[{block_id:$b}]}]}]}'; fi ;;
  'block call process {} -s '*)
    f="$S/sess/$6"; [ -f "$f" ] || exit 1
    IFS=$'\t' read -r l b p < "$f"
    # blocks "omits"/"errors": reports that do not name child and foreground
    # as null, or carry an error
    if [ "$b" = omits ]; then printf '{"last_exit":{"exit_code":0}}\n'
    elif [ "$b" = errors ]; then printf '{"child":null,"foreground":null,"error":{"code":"internal"}}\n'
    elif [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then jq -n --argjson p "$p" '{child:{pid:$p},foreground:{pid:$p},last_exit:null}'
    else printf '{"child":null,"foreground":null,"last_exit":{"exit_code":0}}\n'; fi ;;
  # What the terminal last showed (an OpenCode launcher's refusal line).
  'capture -s '*) cat "$S/capture" 2>/dev/null ;;
  'kill '*)
    echo "kill $2" >> "$REXT_CALLS"; [ ! -e "$S/kill-fails" ] || exit 1; rm -f "$S/sess/$2"
    if [ "$(cat "$S/exit_empty")" = true ] && [ -z "$(ls "$S/sess")" ]; then : > "$S/instance"; fi ;;
  *) exit 1 ;;
esac
SH
  # `cel agent start ...`: the canonical launch, played: a NEW runtime in a new Rex
  # session under the same receipt, as _rex_launch would publish it. It needs a
  # running server (REX_AUTOSTART=false). Product "broken" is refused. A
  # product's attempts file scripts its next launches, one line each:
  #   refuse:<line>  the launch prints <line> and fails, starting nothing
  #   raced:<line>   it fails so, but the agent is up anyway (another launch)
  #   dies:<line>    an OpenCode launch: it returns, then its launcher refuses
  #                  with <line> (its terminal shows it) and the runtime exits
  cat > "$RT/celroot/bin/cel" <<'SH'
#!/bin/bash
printf '%s|%s\n' "${REX_AUTOSTART:-}" "$*" >> "$REXT_LOG"
product="" lane=""
while [ $# -gt 0 ]; do
  case "$1" in --product) product="$2"; shift 2 ;; --lane) lane="$2"; shift 2 ;; *) shift ;; esac
done
[ -s "$REXT_SRV/instance" ] || { echo 'Error: no Rex server is running' >&2; exit 1; }
[ "$product" != broken ] || { echo 'cel agent start: the launch was refused' >&2; exit 1; }
name="$product-${lane:-orch}"
attempt=""
if [ -s "$REXT_SRV/attempts-$product" ]; then
  attempt="$(head -n 1 "$REXT_SRV/attempts-$product")"; sed -i 1d "$REXT_SRV/attempts-$product"
fi
case "$attempt" in refuse:*) echo "${attempt#refuse:}" >&2; exit 1 ;; esac
# stopfail:<line>: the restart path - the dead launch's terminal is stopped
# through rex_agent_stop - and then the relaunch fails with <line>
case "$attempt" in stopfail:*)
  [ -f "$REXT_SRV/receipt-$name" ] || cp "$CEL_REX_STATE/$name.json" "$REXT_SRV/receipt-$name"
  . "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/run.sh"
  rex_agent_stop "$(jq -r .pane_id "$CEL_REX_STATE/$name.json")"
  echo "${attempt#stopfail:}" >&2; exit 1 ;;
esac
# A launch writes its whole receipt: the one it replaces may be gone.
[ -f "$REXT_SRV/receipt-$name" ] || cp "$CEL_REX_STATE/$name.json" "$REXT_SRV/receipt-$name"
agent=omp
case "$attempt" in
  dies:*|stuck:*) agent=opencode; printf '%s\n' "${attempt#*:}" > "$REXT_SRV/capture"
    case "$attempt" in stuck:*) : > "$REXT_SRV/kill-fails" ;; esac
    sleep 1 >/dev/null 2>&1 & ;;
  *) sleep 300 >/dev/null 2>&1 & ;;
esac
pid=$!
printf '%s\tblock:new\t%s\n' "$name" "$pid" > "$REXT_SRV/sess/session:new-$name"
s="$(cat "/proc/$pid/stat")"; s="${s##*) }"; set -- $s
jq --argjson p "$pid" --arg s "${20}" --arg a "$agent" --arg n "$name" \
  '.pid=$p | .pid_start=$s | .agent_status="working" | .agent=$a
   | if $a == "opencode" then .rex_session=("session:new-" + $n) | .rex_block="block:new" | .pane_id=("rex/session:new-" + $n + "/block:new") else . end' \
  "$REXT_SRV/receipt-$name" > "$CEL_REX_STATE/$name.tmp" && mv "$CEL_REX_STATE/$name.tmp" "$CEL_REX_STATE/$name.json"
case "$attempt" in raced:*) echo "${attempt#raced:}" >&2; exit 1 ;; esac
SH
  chmod +x "$RT/bin/rex" "$RT/celroot/bin/cel"
  # A server cel starts: persistent, a new instance, the newer API, and (to
  # prove the fallback) without the tailnet. It restores what was saved.
  _rex_server_start() {
    echo "start ${1:-}" >> "$REXT_CALLS"
    printf off > "$REXT_SRV/tailscale"; printf 10 > "$REXT_SRV/api"; printf v2 > "$REXT_SRV/version"
    printf false > "$REXT_SRV/exit_empty"; printf 'instance-cel%s' "$RANDOM" > "$REXT_SRV/instance"
  }
}

_rg_down() {
  local f
  for f in "$CEL_REX_STATE"/*.json; do
    if [ -f "$f" ] && _rex_live "$f"; then kill "$(jq -r .pid "$f")" 2>/dev/null || true; fi
  done
  [ -z "${RG_PIDS:-}" ] || kill $RG_PIDS 2>/dev/null || true
  unset CEL_REX_STATE CEL_REX_BIN CEL_ORCH_SESSIONS CEL_INBOX_DIR CEL_REGISTRY CEL_STEWARD_STATE REXT_LOG REXT_SRV REXT_CALLS
  rm -rf "$RT"
}

_rg_detached_sleep() { sleep 300 >/dev/null 2>&1 & printf '%s' "$!"; }

# A live managed launch in its own Rex session: a real process, its receipt
# and (when resumable) its relaunch line and saved session.
_rg_agent() { # <name> <role> <status> [relaunch-json]
  local name="$1" role="$2" status="$3" relaunch="${4:-null}" cwd="$RT/ws/products/${1%-*}" pid start
  mkdir -p "$cwd"
  # Detached (reparented), as a runtime under a Rex server is: nothing here
  # has to reap it, so a killed one is gone rather than a lingering zombie.
  pid="$(_rg_detached_sleep)"
  RG_PIDS="${RG_PIDS:-} $pid"
  start="$(_rex_pid_start "$pid")"
  printf '%s\tblock:%s\t%s\n' "$name" "$name" "$pid" > "$REXT_SRV/sess/session:$name"
  jq -n --arg n "$name" --arg role "$role" --arg st "$status" --arg cwd "$cwd" --arg ws "$RT/ws" \
    --argjson pid "$pid" --arg start "$start" --argjson relaunch "$relaunch" --arg sess "$RT/sessions/$name.jsonl" \
    '{name:$n,agent:"omp",cwd:$cwd,role:$role,workspace:$ws,repo:"widget",pr:"7",backend:"rex",
      rex_session:("session:" + $n),rex_block:("block:" + $n),pane_id:("rex/session:" + $n + "/block:" + $n),pid:$pid,pid_start:$start,
      agent_status:$st,agent_session:{value:$sess}}
     | if $relaunch != null then .relaunch=$relaunch else . end' > "$CEL_REX_STATE/$name.json"
  _run_sessions_record "$cwd" "$RT/sessions/$name.jsonl" omp
}
_rg_line() { printf '%s\0' run orchestrator --product "$1" --workspace alpha --session-backend rex --model m1 | jq -Rsc 'split("\u0000") | .[:-1]'; }

# Everything the server ran ends with it. The server that answers next is a
# client autostart: --exit-empty, no tailnet, API revision 10, and its old
# sessions restored as empty shells under the same labels. "" = none answers.
_rg_server_restart() { # <new-instance|"">
  local f i l b p
  for f in "$CEL_REX_STATE"/*.json; do
    if [ -f "$f" ]; then kill "$(jq -r .pid "$f")" 2>/dev/null || true; fi
  done
  for f in "$CEL_REX_STATE"/*.json; do
    for ((i = 0; i < 100; i++)); do { [ -f "$f" ] && _rex_live "$f"; } || break; sleep 0.05; done
  done
  for f in "$REXT_SRV"/sess/*; do
    [ -f "$f" ] || continue
    IFS=$'\t' read -r l b p < "$f"
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then kill "$p"; fi
    printf '%s\t%s\t\n' "$l" "$b" > "$f"
  done
  printf off > "$REXT_SRV/tailscale"; printf 10 > "$REXT_SRV/api"; printf v2 > "$REXT_SRV/version"
  printf true > "$REXT_SRV/exit_empty"; printf '%s' "$1" > "$REXT_SRV/instance"
}

test_rex_server_restart_resumes_each_previously_live_agent_exactly_once() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent broken-orch orchestrator idle "$(_rg_line broken)"
  _rg_agent stopped-orch solo idle "$(_rg_line stopped)"
  _rg_agent retiring-orch solo idle "$(_rg_line retiring)"
  _rg_agent widget-pr-7-review reviewer idle
  local out
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$out" ""   # the first observation has nothing to compare with
  # Deliberate ends before the restart: a stop removes the receipt, a
  # retirement writes its prepared packet first.
  kill "$(jq -r .pid "$CEL_REX_STATE/stopped-orch.json")"; rm -f "$CEL_REX_STATE/stopped-orch.json"
  mkdir -p "$CEL_REX_STATE/retirements"
  : > "$CEL_REX_STATE/retirements/retiring-orch-$(jq -r .pid "$CEL_REX_STATE/retiring-orch.json")-$(jq -r .pid_start "$CEL_REX_STATE/retiring-orch.json")-u.json"
  _rg_server_restart instance-B

  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'generation\tinstance-A\tinstance-B')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s\t%s' "$RT/ws" "$RT/sessions/alpha-orch.jsonl")"
  assert_contains "$out" "$(printf 'failed\tbroken-orch\t%s\tcel agent start: the launch was refused' "$RT/ws")"
  assert_contains "$out" "$(printf 'skipped\tstopped-orch\t\tstopped or retired since')"
  assert_contains "$out" "$(printf 'skipped\tretiring-orch\t%s\tits retirement had begun' "$RT/ws")"
  assert_contains "$out" "$(printf 'held\twidget-pr-7-review\t%s\treviewers never resume' "$RT/ws")"
  # The server is described before and after; the API revision was 0.
  assert_contains "$out" "$(printf 'server\tversion\t\trex v1, API revision 0 -> rex v2, API revision 10')"
  # Only the two with a canonical line were run, through their own line,
  # and never allowed to start a Rex server inside the caller's cgroup.
  assert_eq "$(cat "$REXT_LOG")" "$(printf 'false|agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1\nfalse|agent start orchestrator --product broken --workspace alpha --session-backend rex --model m1')"
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'resumed agent is not alive'; _rg_down; return 1; }

  # ONCE for what came back: later ticks never resume alpha again. The failed
  # one is owed, and each later tick tries it through its own line again.
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"$'\n'"$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(grep -c '^owed' <<<"$out")" 2
  assert_eq "$(grep -c "$(printf '^failed\tbroken-orch')" <<<"$out")" 2
  ! grep -q 'alpha-orch' <<<"$out" || { echo "a resumed agent was touched again: $out"; _rg_down; return 1; }
  assert_eq "$(grep -c 'product alpha' "$REXT_LOG")" 1
  assert_eq "$(grep -c 'product broken' "$REXT_LOG")" 3
  _rg_down
}

# ── a resume that ran out of time is retried once ───────────────────────────
# A restart that resumes <product>-orch, its launches scripted by the given
# attempts (see the fake cel). Prints the restore's rows.
_rg_resume_with_attempts() { # <product> <attempt>...
  local p="$1"; shift
  _rg_agent "$p-orch" solo idle "$(_rg_line "$p")"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf '%s\n' "$@" > "$REXT_SRV/attempts-$p"
  _rg_server_restart instance-B
  CEL_ROOT="$RT/celroot" rex_generation_tick
}
_RG_TIMEOUT='OpenCode guarded private launch refused (reason=plugin_request_timeout)'

test_rex_resume_that_timed_out_is_retried_once_and_resumed_without_a_failure() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "refuse:$_RG_TIMEOUT")"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s\t%s' "$RT/ws" "$RT/sessions/alpha-orch.jsonl")"
  case "$out" in *failed*) echo "a resumed retry was reported as a failure: $out"; _rg_down; return 1 ;; esac
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'retried agent is not alive'; _rg_down; return 1; }
  _rg_down
}

# The real shape: `cel agent start` returns, then the OpenCode launcher refuses on
# its timeout. The restore waits for it, takes the refusal from its terminal
# (which it closes), and retries through the line recorded before.
test_rex_resume_retries_an_opencode_launcher_that_timed_out_after_cel_run_returned() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "dies:OpenCode guarded private launch refused (reason=models_not_admitted)")"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")"
  case "$out" in *failed*) echo "a resumed retry was reported as a failure: $out"; _rg_down; return 1 ;; esac
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  assert_contains "$(cat "$REXT_CALLS")" 'kill session:new-alpha-orch'
  _rg_down
}

test_rex_resume_that_times_out_twice_is_reported_once_saying_it_was_retried() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "refuse:$_RG_TIMEOUT" "refuse:$_RG_TIMEOUT")"
  assert_eq "$(grep -c '^failed' <<<"$out")" 1
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\t%s - retried once, 0s after its first attempt also failed (%s)' "$RT/ws" "$_RG_TIMEOUT" "$_RG_TIMEOUT")"
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  # Still owed: the next tick tries it a third time, through the same line,
  # and (the launcher answering now) it comes back; nothing is owed after.
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")"
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 3
  assert_eq "$(rex_resume_owed)" ""
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  _rg_down
}

test_rex_resume_refused_for_a_reason_other_than_time_is_not_retried() {
  local out reason
  for reason in guard_inactive session_identity model_unscoped; do
    _rg_setup
    out="$(_rg_resume_with_attempts alpha "refuse:OpenCode guarded private launch refused (reason=$reason)")"
    assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\tOpenCode guarded private launch refused (reason=%s)' "$RT/ws" "$reason")"
    case "$out" in *retried*) echo "a $reason refusal was retried: $out"; _rg_down; return 1 ;; esac
    assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 1
    _rg_down
  done
}

# Never a duplicate: an agent that is up again by the time of the retry
# (another launch brought it back) is left alone.
test_rex_resume_retry_never_relaunches_an_agent_live_by_then() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "raced:$_RG_TIMEOUT")"
  assert_contains "$out" "$(printf 'skipped\talpha-orch\t%s\trunning again before its retry, so not relaunched' "$RT/ws")"
  case "$out" in *failed*) echo "a live agent was reported as failed: $out"; _rg_down; return 1 ;; esac
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 1
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'the live agent did not survive'; _rg_down; return 1; }
  _rg_down
}

# A first attempt whose dead terminal could not be closed is not retried (a
# retry would open a second terminal); the failure names the open one.
test_rex_resume_with_an_unclosed_dead_terminal_is_not_retried() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "stuck:$_RG_TIMEOUT")"
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\t%s; its Rex terminal rex/session:new-alpha-orch/block:new could not be closed' "$RT/ws" "$_RG_TIMEOUT")"
  case "$out" in *retried*) echo "retried with a terminal open: $out"; rm -f "$REXT_SRV/kill-fails"; _rg_down; return 1 ;; esac
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 1
  rm -f "$REXT_SRV/kill-fails"
  _rg_down
}

# A manual relaunch that lands during the wait (and has since exited) means
# no retry: the receipt is no longer the failed attempt's.
test_rex_resume_retry_skips_an_agent_relaunched_during_the_wait() {
  _rg_setup
  local out pid
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf '%s\n' "refuse:$_RG_TIMEOUT" > "$REXT_SRV/attempts-alpha"
  _rg_server_restart instance-B
  CEL_ROOT="$RT/celroot" CEL_REX_RESUME_RETRY_SECS=3 rex_generation_tick > "$RT/out" &
  local tick=$!
  for ((i = 0; i < 50; i++)); do [ "$(wc -l < "$REXT_LOG" 2>/dev/null | tr -d ' ')" = 1 ] && break; sleep 0.1; done
  sleep 0.5
  REX_AUTOSTART=false "$RT/celroot/bin/cel" agent start orchestrator --product alpha 2>/dev/null
  pid="$(jq -r .pid "$CEL_REX_STATE/alpha-orch.json")"; kill "$pid"
  wait "$tick"
  out="$(cat "$RT/out")"
  assert_contains "$out" "$(printf 'skipped\talpha-orch\t%s\trelaunched or stopped since its failed attempt, so not retried' "$RT/ws")"
  ! grep -q '^failed' <<<"$out" || { echo "reported as failed: $out"; _rg_down; return 1; }
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2   # the first attempt and the manual one
  _rg_down
}

# The retries in one pass are capped; one past the cap is reported, not run.
test_rex_resume_retries_past_the_cap_are_reported_not_run() {
  _rg_setup
  local out
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent beta-orch solo idle "$(_rg_line beta)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf '%s\n' "refuse:$_RG_TIMEOUT" "refuse:$_RG_TIMEOUT" > "$REXT_SRV/attempts-alpha"
  printf '%s\n' "refuse:$_RG_TIMEOUT" "refuse:$_RG_TIMEOUT" > "$REXT_SRV/attempts-beta"
  _rg_server_restart instance-B
  out="$(CEL_ROOT="$RT/celroot" CEL_REX_RESUME_RETRY_MAX=1 rex_generation_tick)"
  assert_eq "$(grep -c 'retry skipped: restore time cap' <<<"$out")" 1
  assert_eq "$(grep -c 'retried once' <<<"$out")" 1
  assert_eq "$(grep -c '^failed' <<<"$out")" 2
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 3
  _rg_down
}

# The restarted server serves the tailnet again because the old one did, and
# the restored shells of the agents being resumed are closed - only the dead
# ones: a session under the same label still running a program is kept.
test_rex_restart_restores_tailnet_and_closes_only_dead_restored_shells() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent widget-pr-7-review reviewer idle
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  # A second restored shell, and a same-label session somebody is running.
  printf 'alpha-orch\tblock:2\t\n' > "$REXT_SRV/sess/session:shell2"
  local other; other="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $other"
  printf 'alpha-orch\tblock:3\t%s\n' "$other" > "$REXT_SRV/sess/session:busy"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'server\tshells\t\tclosed dead restored sessions: alpha-orch (2)')"
  assert_contains "$out" "$(printf 'server\ttailscale\t\ttailnet serving restored (the new server came up off)')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch')"
  assert_eq "$(cat "$REXT_CALLS")" "$(printf 'kill session:alpha-orch\nkill session:shell2\ntailscale on')"
  assert_eq "$(cat "$REXT_SRV/tailscale")" running
  [ -f "$REXT_SRV/sess/session:busy" ] || { echo 'closed a session running a program'; _rg_down; return 1; }
  # The held reviewer's restored shell is evidence, not ours to close.
  [ -f "$REXT_SRV/sess/session:widget-pr-7-review" ] || { echo 'closed a held agent'"'"'s shell'; _rg_down; return 1; }
  _rg_down
}

# Closing the last restored shell ends an --exit-empty server; the restore
# starts a persistent one (serving the tailnet) before any resume.
test_rex_restart_never_resumes_into_an_exited_exit_empty_server() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(cat "$REXT_CALLS")" "$(printf 'kill session:alpha-orch\nstart running\ntailscale on')"
  assert_contains "$out" "$(printf 'server\trex\t\tstarted a persistent Rex server')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch')"
  assert_eq "$(cat "$REXT_SRV/exit_empty")" false
  assert_eq "$(cat "$REXT_LOG")" 'false|agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1'
  # The generation now is the server cel started: the next tick is quiet.
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  _rg_down
}

# A product's team is one session group: its reviewer and team member are
# windows in the product agent's session. After a restart the product agent
# resumes through its own line; the window-scoped guests are held with the
# door that brings them back (which opens them as windows in the resumed
# session), never relaunched from their receipts, and nothing closes a guest
# by name.
test_rex_restart_resumes_the_product_and_holds_its_window_guests() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  local name role pid
  for name in alpha-pr-7-review alpha-login-qa; do
    role=reviewer; [ "$name" = alpha-login-qa ] && role=member
    pid="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $pid"
    jq -n --arg n "$name" --arg role "$role" --arg ws "$RT/ws" --argjson pid "$pid" --arg start "$(_rex_pid_start "$pid")" \
      '{name:$n,agent:"pi",cwd:$ws,role:$role,workspace:$ws,repo:"widget",pr:"7",backend:"rex",team:"login",
        rex_scope:"window",rex_host:"alpha-orch",rex_window:("window:" + $n),
        rex_session:"session:alpha-orch",rex_block:("block:" + $n),pane_id:("rex/session:alpha-orch/block:" + $n),
        pid:$pid,pid_start:$start,agent_status:"idle"}' > "$CEL_REX_STATE/$name.json"
  done
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'resumed\talpha-orch')"
  assert_contains "$out" "$(printf 'held\talpha-pr-7-review\t%s\treviewers never resume' "$RT/ws")"
  assert_contains "$out" "$(printf 'held\talpha-login-qa\t%s\tteam members never resume - its lead retires and adds it again: cel team retire login alpha-login-qa' "$RT/ws")"
  assert_eq "$(cat "$REXT_LOG")" 'false|agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1'
  # only the product agent's own dead restored session was closed
  assert_eq "$(grep -c '^kill' "$REXT_CALLS")" 1
  assert_contains "$(cat "$REXT_CALLS")" 'kill session:alpha-orch'
  _rg_down
}

# A receipt whose saved session disagrees, or that never reported one, is
# held rather than relaunched into a different or fresh conversation.
test_rex_restart_never_resumes_into_another_conversation() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent beta-orch solo idle "$(_rg_line beta)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _run_sessions_record "$RT/ws/products/alpha" "$RT/sessions/someone-else.jsonl" omp
  jq 'del(.agent_session)' "$CEL_REX_STATE/beta-orch.json" > "$RT/b" && mv "$RT/b" "$CEL_REX_STATE/beta-orch.json"
  _rg_server_restart instance-B
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'held\talpha-orch\t%s\tthe saved session' "$RT/ws")"
  assert_contains "$out" "$(printf 'held\tbeta-orch\t%s\tits runtime never reported a native session' "$RT/ws")"
  [ ! -e "$REXT_LOG" ] || { echo "relaunched: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  _rg_down
}

# ONCE needs its record: if the new generation cannot be written, nothing is
# relaunched (a later tick would resume it a second time) and it is held.
test_rex_restart_resumes_nothing_when_the_generation_cannot_be_recorded() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  _rex_generation_commit() { return 1; }
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'held\talpha-orch\t%s\tthe new Rex server generation could not be recorded' "$RT/ws")"
  if grep -q '^resumed' <<<"$out"; then echo "resumed without a record: $out"; _rg_down; return 1; fi
  [ ! -e "$REXT_LOG" ] || { echo "relaunched: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  _rg_down
}

# Only a report that NAMES child and foreground as null, for at least one
# block, is a dead shell. Omitted keys, an error, an empty topology, a live
# child or an unreadable session are all alive - never closed.
test_rex_dead_session_check_fails_closed() {
  _rg_setup
  local live; live="$(_rg_detached_sleep)"; RG_PIDS="$live"
  printf 'a\tblock:1\t\n' > "$REXT_SRV/sess/s-dead"
  printf 'a\tomits\t\n' > "$REXT_SRV/sess/s-omits"
  printf 'a\terrors\t\n' > "$REXT_SRV/sess/s-errors"
  printf 'a\tnone\t\n' > "$REXT_SRV/sess/s-empty"
  printf 'a\tblock:2\t%s\n' "$live" > "$REXT_SRV/sess/s-live"
  _rex_session_dead s-dead || { echo 'a named-null report was not dead'; _rg_down; return 1; }
  local s
  for s in s-omits s-errors s-empty s-live s-missing; do
    if _rex_session_dead "$s"; then echo "$s counted as dead"; _rg_down; return 1; fi
  done
  assert_eq "$(_rex_close_dead_duplicates a)" 1
  assert_eq "$(cat "$REXT_CALLS")" 'kill s-dead'
  _rg_down
}

# The steward's own step (`cel steward --step <name>`, native Rust) against
# this fake box: its bridge sources the seams _rg_setup replaced in this shell
# (CEL_BRIDGE_TEST_STUBS), resumes run through the fake `cel`, and the tick
# finds a herdr and a gh of its own on PATH.
_rg_steward() { # <step>
  printf '#!/bin/sh\necho %s\n' "'{\"result\":{\"agents\":[]}}'" > "$RT/bin/herdr"
  printf '#!/bin/sh\nexit 0\n' > "$RT/bin/gh"
  chmod +x "$RT/bin/herdr" "$RT/bin/gh"
  { declare -f _rex_server_start
    declare -f _rex_relaunch | sed 's#"\$CEL_ROOT/bin/cel"#"$RT/celroot/bin/cel"#'; } > "$RT/stubs.sh"
  RT="$RT" CEL_STEWARD_LOCK="$RT/tick.lock" CEL_BRIDGE_TEST_STUBS="$RT/stubs.sh" PATH="$RT/bin:$PATH" \
    "$CEL_ROOT/bin/cel" steward --step "$1"
}

# The steward says it once: one summary to root, one note per resumed agent.
test_steward_reports_a_rex_restart_once_to_root_and_notes_resumed_agents() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent widget-pr-7-review reviewer idle
  _rg_steward rex_generation >/dev/null 2>&1
  _rg_server_restart instance-B
  _rg_steward rex_generation >/dev/null 2>&1
  _rg_steward rex_generation >/dev/null 2>&1
  local f="$CEL_INBOX_DIR/alpha.jsonl" msg
  assert_eq "$(jq -s '[.[] | select(.to == "root")] | length' "$f")" 1
  assert_eq "$(jq -rs '.[] | select(.to == "root") | .kind' "$f")" blocked
  msg="$(jq -rs '.[] | select(.to == "root") | .message' "$f")"
  assert_contains "$msg" 'Resumed in their saved sessions and alive: alpha-orch.'
  assert_contains "$msg" 'Not resumed: widget-pr-7-review (reviewers never resume'
  assert_contains "$msg" 'Rex server: '
  assert_contains "$msg" 'API revision 0 -> rex v2, API revision 10'
  assert_eq "$(jq -s '[.[] | select(.to == "alpha-orch")] | length' "$f")" 1
  assert_eq "$(jq -s '[.[] | select(.to == "widget-pr-7-review")] | length' "$f")" 0
  _rg_down
}

# A restart that brought every agent back is news, not a question: one
# routine notice for the owner (cel decide notice restart), none to root.
test_steward_files_a_clean_rex_restart_as_a_routine_notice_not_root_mail() {
  _rg_setup
  # the steward is known by its unit (cel-steward.service), never a flag
  export CEL_NOTICE_CGROUP=/user.slice/user@1000.service/app.slice/cel-steward.service
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" _steward_rex_generation >/dev/null 2>&1
  _rg_server_restart instance-B
  CEL_ROOT="$RT/celroot" _steward_rex_generation >/dev/null 2>&1
  CEL_ROOT="$RT/celroot" _steward_rex_generation >/dev/null 2>&1
  local f="$CEL_INBOX_DIR/alpha.jsonl" n
  assert_eq "$(jq -s '[.[] | select(.to == "root")] | length' "$f")" 0 || { _rg_down; return 1; }
  n="$(jq -cs '[.[] | select(.to == "owner" and .kind == "decision")]' "$f")"
  assert_eq "$(jq -c '[length, .[0].routine, .[0].notice, .[0].asker, (.[0].options | length)]' <<< "$n")" '[1,true,"restart","steward",0]' || { echo "$n"; _rg_down; return 1; }
  assert_contains "$(jq -r '.[0].happened' <<< "$n")" 'Resumed in their saved sessions and alive: alpha-orch.' || { _rg_down; return 1; }
  assert_eq "$(jq -s '[.[] | select(.to == "alpha-orch")] | length' "$f")" 1 || { _rg_down; return 1; }
  _rg_down
}

# ── the managed upgrade ──────────────────────────────────────────────────────
_rg_apt() { # installed candidate [origin]
  printf '%s\t%s\t%s\n' "$1" "$2" "${3:-https://pkgs.superlogical.com/rex/apt}" > "$RT/apt"
  _rex_apt_policy() {
    local i c o; IFS=$'\t' read -r i c o < "$RT/apt"
    printf 'rex:\n  Installed: %s\n  Candidate: %s\n  Version table:\n' "$i" "$c"
    printf '     1.16.1-1 -1\n        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages\n'
    printf '     %s 1001\n        500 %s snapshot/main amd64 Packages\n' "$c" "$o"
    printf ' *** %s 1001\n        100 /var/lib/dpkg/status\n' "$i"
  }
  _rex_apt_upgrade() {
    echo "apt $1" >> "$REXT_CALLS"
    local i c o; IFS=$'\t' read -r i c o < "$RT/apt"
    printf '%s\t%s\t%s\n' "$c" "$c" "$o" > "$RT/apt"
    [ -z "${RG_PACKAGE_RESTARTS:-}" ] || _rg_server_restart instance-pkg
  }
  # `rex server stop` ends everything; the saved sessions come back as shells.
  _rex_server_stop() { echo stop >> "$REXT_CALLS"; _rg_server_restart ""; }
}

test_rex_upgrade_waits_for_idle_agents_then_upgrades_restarts_and_resumes_once() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo working "$(_rg_line alpha)"
  local out
  # A busy agent: the round is skipped within its bound and nothing happens.
  out="$(CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_contains "$out" "$(printf 'waiting\t0.0.2-gbbb\tnot every Rex agent went idle')"
  # the steward acts on the reason code, the 4th field, never on the words
  assert_eq "$(sed -n 1p <<<"$out" | cut -f1,4)" "$(printf 'waiting\tbusy')"
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box with a busy agent: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'busy agent was stopped'; _rg_down; return 1; }

  jq '.agent_status="idle"' "$CEL_REX_STATE/alpha-orch.json" > "$RT/a" && mv "$RT/a" "$CEL_REX_STATE/alpha-orch.json"
  out="$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb\tcel restarted the server')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")"
  assert_contains "$out" "$(printf 'server\tversion\t\trex v1, API revision 0 -> rex v2, API revision 10')"
  # stop, a persistent server asked to serve the tailnet, the restored shell
  # closed, the tailnet verified (and turned on when the flag did not take).
  assert_eq "$(cat "$REXT_CALLS")" "$(printf 'apt 0.0.2-gbbb\nstop\nstart running\nkill session:alpha-orch\ntailscale on')"
  assert_eq "$(cat "$REXT_SRV/tailscale")" running
  assert_eq "$(cat "$REXT_LOG")" 'false|agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1'
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'resumed agent is not alive'; _rg_down; return 1; }
  # The safety net sees the planned restart as already handled, and the
  # next round finds nothing newer: one resume, one upgrade.
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$out" ""
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 1
  assert_eq "$(wc -l < "$REXT_CALLS" | tr -d ' ')" 5
  _rg_down
}

# The package (or anything) restarted the server into a client autostart:
# not restarted again, but its last restored shell closing ends it, so a
# persistent one is started before the resume.
test_rex_upgrade_after_a_package_restart_keeps_a_server_up_for_the_resume() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  local out; out="$(RG_PACKAGE_RESTARTS=1 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb\tthe server had already restarted')"
  assert_eq "$(cat "$REXT_CALLS")" "$(printf 'apt 0.0.2-gbbb\nkill session:alpha-orch\nstart running\ntailscale on')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch')"
  _rg_down
}

# An agent the restart could not bring back blocks the round before anything
# changes; so does a live reviewer, and any doubt about the candidate.
test_rex_upgrade_refuses_unresumable_agents_and_foreign_or_older_candidates() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent widget-pr-7-review reviewer idle
  local out; out="$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  # F1: a live reviewer is not an agent that failed to resume - it would be
  # lost, and it retires when its PR merges; the code says that is all
  assert_eq "$out" "$(printf 'blocked\t0.0.2-gbbb\ta restart would end these live reviewers: widget-pr-7-review (would be lost; retires when its PR merges)\treviewers')" \
    || { _rg_down; return 1; }
  # one that cannot be resumed is what blocks it then; the reviewer is still named
  _rg_agent alpha-orch solo idle
  out="$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_contains "$out" "$(printf 'blocked\t0.0.2-gbbb\tthese Rex agents could not be resumed after a server restart: alpha-orch: its launch predates recorded relaunch lines')" \
    || { _rg_down; return 1; }
  assert_contains "$out" '; and these live reviewers: widget-pr-7-review (would be lost; retires when its PR merges)' || { _rg_down; return 1; }
  assert_eq "$(sed -n 1p <<<"$out" | cut -f4)" "" || { _rg_down; return 1; }
  local check; check="$(cmd_sessions rex-upgrade --check)"
  assert_contains "$check" 'not resumable: alpha-orch: its launch predates recorded relaunch lines' || { _rg_down; return 1; }
  assert_contains "$check" 'live reviewers a restart would end: widget-pr-7-review (would be lost; retires when its PR merges)' || { _rg_down; return 1; }
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  local a
  for a in widget-pr-7-review alpha-orch; do
    kill "$(jq -r .pid "$CEL_REX_STATE/$a.json")"; rm -f "$CEL_REX_STATE/$a.json"
  done
  _rg_apt 0.0.1-gaaa 1.16.1-1 http://archive.ubuntu.com/ubuntu
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" ""
  # The origin is the exact https host, not a name that merely contains it.
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb https://pkgs.superlogical.com.lookalike.example/rex/apt
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" ""
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb http://pkgs.superlogical.com/rex/apt
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" ""
  _rg_apt 0.0.2-gbbb 0.0.1-gaaa
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" ""
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rg_down
}

# A server stop ends EVERY session. One the owner opened outside Celestial
# would not come back, so the round is skipped and says which.
test_rex_upgrade_refuses_while_the_server_holds_unmanaged_sessions() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  local owner; owner="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $owner"
  printf 'notes\tblock:n\t%s\n' "$owner" > "$REXT_SRV/sess/session:owner"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$out" "$(printf 'blocked\t0.0.2-gbbb\tthe Rex server holds sessions Celestial does not manage, which a restart would end: notes (session:owner)')"
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'managed agent was stopped'; _rg_down; return 1; }
  # Once it is gone, the same round goes ahead.
  rm -f "$REXT_SRV/sess/session:owner"
  assert_contains "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb')"
  _rg_down
}

# The line recorded at launch is the one a resume runs: role, product,
# workspace, Rex, and only the choices the owner named.
test_rex_receipt_records_its_canonical_relaunch_line() {
  local T; T="$(mktemp -d)"
  export CEL_REX_STATE="$T/state" CEL_REX_BIN="$T/bin/rex" CEL_MANIFEST="$T/agents.yaml" CEL_MANIFEST_CACHE="$T/cache"
  mkdir -p "$T/bin" "$T/ws/repos/widget" "$CEL_REX_STATE"
  cat > "$CEL_MANIFEST" <<YAML
agents:
  omp:
    bin: "$T/bin/runtime"
    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }
    model_flag: --model
    resume: { flag: --resume, value: path }
YAML
  cat > "$T/ws/workspace.yaml" <<'YAML'
name: alpha
runtime: { orchestrator: omp, worker: omp }
repos:
  - name: widget
    url: git@github.com:acme/widget.git
policy: { merge: self, pr: required }
YAML
  cat > "$T/bin/rex" <<'SH'
#!/bin/bash
[ "$1" = new ] || exit 1
while [ "$1" != -- ]; do shift; done; shift
"$@" >/dev/null 2>&1 &
printf '{"session_id":"session:t","initial_windows":[{"block_ids":["block:t"]}]}'
SH
  printf '#!/bin/bash\nexec sleep 300\n' > "$T/bin/runtime"
  printf '#!/bin/bash\nprintf %s\n' "'{\"result\":{\"agents\":[]}}'" > "$T/bin/herdr"
  chmod +x "$T/bin/"*
  local out rc=0 line
  out="$(cd "$T/ws" && PATH="$T/bin:$PATH" cmd_run orchestrator --repo widget --session-backend rex --fresh --model m1 2>&1)" || rc=$?
  line="$(jq -c '.relaunch' "$CEL_REX_STATE/widget-orch.json" 2>/dev/null)"
  kill "$(jq -r .pid "$CEL_REX_STATE/widget-orch.json" 2>/dev/null)" 2>/dev/null
  unset CEL_REX_STATE CEL_REX_BIN CEL_MANIFEST CEL_MANIFEST_CACHE
  rm -rf "$T"
  [ "$rc" = 0 ] || { echo "$out"; return 1; }
  assert_eq "$line" '["agent","start","orchestrator","--product","widget","--workspace","alpha","--session-backend","rex","--model","m1"]'
}

# ── resumes still owed (29-30 Nov 2026) ─────────────────────────────────────
_RG_INV='cel agent start: agent inventory is unreadable; refusing duplicate admission'

# Every Rex agent's resume was refused once, on the one tick after a reboot,
# and nothing tried again: 15 hours down. A refused resume is owed: tried each
# tick for the first 10 minutes, then every 30, until it comes back - and once
# back never relaunched again.
test_rex_resume_refused_for_an_unreadable_inventory_is_retried_with_backoff_until_it_comes_back() {
  _rg_setup
  local out
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_REX_NOW=1000 CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf 'refuse:%s\n' "$_RG_INV" "$_RG_INV" "$_RG_INV" > "$REXT_SRV/attempts-alpha"
  _rg_server_restart instance-B
  out="$(CEL_REX_NOW=1000 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\t%s' "$RT/ws" "$_RG_INV")"
  assert_eq "$(rex_resume_owed | cut -f1,3,5,6)" "$(printf 'alpha-orch\t1000\t1\t%s' "$_RG_INV")"
  # inside the first 10 minutes: every tick
  out="$(CEL_REX_NOW=1300 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(sed -n 1p <<<"$out" | cut -f1,3)" "$(printf 'owed\t-')"
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\t%s' "$RT/ws" "$_RG_INV")"
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  # past them: not until 30 minutes after the last try
  assert_eq "$(CEL_REX_NOW=1700 CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  assert_eq "$(CEL_REX_NOW=3099 CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  out="$(CEL_REX_NOW=3100 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'failed\talpha-orch')"
  assert_eq "$(rex_resume_owed | cut -f1,3,4,5)" "$(printf 'alpha-orch\t1000\t3100\t3')"
  # the inventory reads again: it comes back through its own line
  out="$(CEL_REX_NOW=4900 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s\t%s' "$RT/ws" "$RT/sessions/alpha-orch.jsonl")"
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'not alive after its retry'; _rg_down; return 1; }
  assert_eq "$(rex_resume_owed)" ""
  assert_eq "$(CEL_REX_NOW=9000 CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  assert_eq "$(grep -c 'product alpha' "$REXT_LOG")" 4
  _rg_down
}

# Never a duplicate: one brought back by hand meanwhile is settled, not run again.
test_rex_owed_resume_is_settled_not_relaunched_when_the_agent_is_back_by_hand() {
  _rg_setup
  local out
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_REX_NOW=1000 CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf 'refuse:%s\n' "$_RG_INV" > "$REXT_SRV/attempts-alpha"
  _rg_server_restart instance-B
  CEL_REX_NOW=1000 CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  REX_AUTOSTART=false "$RT/celroot/bin/cel" agent start orchestrator --product alpha 2>/dev/null
  out="$(CEL_REX_NOW=1100 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'skipped\talpha-orch\t%s\trunning again, so its owed resume is settled' "$RT/ws")"
  assert_eq "$(grep -c 'product alpha' "$REXT_LOG")" 2   # the failed resume and the hand's, nothing more
  assert_eq "$(rex_resume_owed)" ""
  _rg_down
}

# A reboot that nothing started Rex after: no server answers, and every
# launch the last one ran is dead. A server is started, then they resume.
test_rex_reboot_with_no_rex_server_starts_one_then_resumes() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart ""
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'generation\tinstance-A\t-')"
  assert_contains "$(cat "$REXT_CALLS")" 'start running'
  assert_contains "$out" "$(printf 'server\trex\t\tstarted a persistent Rex server')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch')"
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'not resumed'; _rg_down; return 1; }
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  _rg_down
}

# No answer while its launches are live is a client that cannot reach a
# running server, not a reboot: nothing is started, nothing relaunched.
test_rex_no_answering_server_with_live_agents_starts_nothing() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  : > "$REXT_SRV/instance"
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  [ ! -e "$REXT_CALLS" ] || { echo "acted: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  [ ! -e "$REXT_LOG" ] || { echo "relaunched: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  _rg_down
}

# A restart that was the box booting is said as one.
test_rex_restart_after_a_reboot_is_reported_as_the_box_restarting() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out; out="$(CEL_REX_BTIME="$(( $(date +%s) + 60 ))" CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'generation\tinstance-A\tinstance-B\tboot')"
  _rg_down
}

_rg_root_items() { # <fp> -> the open/updated root items under it, as JSON lines
  jq -c --arg fp "$1" 'select(.to == "root" and (.fp // "") == $fp)' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null
}

# ONE root item once an agent has stayed down 10 minutes - who, why, since
# when, the line that brings it back - unchanged ticks add nothing, and it
# comes down with a `cleared:` line when the agent is back.
test_steward_alerts_root_once_when_an_agent_stays_down_and_clears_when_back() {
  _rg_setup
  export CEL_NOTICE_CGROUP=/user.slice/user@1000.service/app.slice/cel-steward.service
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_REX_NOW=1000 _rg_steward rex_generation >/dev/null 2>&1
  printf 'refuse:%s\n' "$_RG_INV" > "$REXT_SRV/attempts-alpha"
  _rg_server_restart instance-B
  CEL_REX_NOW=1000 _rg_steward rex_generation >/dev/null 2>&1
  CEL_REX_NOW=1300 _rg_steward rex_agents_down >/dev/null 2>&1
  assert_eq "$(_rg_root_items rex-agents-down)" ""   # not yet 10 minutes
  CEL_REX_NOW=1600 _rg_steward rex_agents_down >/dev/null 2>&1
  CEL_REX_NOW=1601 _rg_steward rex_agents_down >/dev/null 2>&1
  CEL_REX_NOW=1900 _rg_steward rex_agents_down >/dev/null 2>&1
  # past the fast retry window, with the retries still failing, it stays open
  # and unchanged - root is not told again, the agent is not forgotten
  CEL_REX_NOW=2500 _rg_steward rex_generation >/dev/null 2>&1
  CEL_REX_NOW=2500 _rg_steward rex_agents_down >/dev/null 2>&1
  assert_eq "$(jq -s '[.[] | select(.kind == "resolution")] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 0
  assert_eq "$(_rg_root_items rex-agents-down | wc -l | tr -d ' ')" 1
  local item; item="$(_rg_root_items rex-agents-down)"
  assert_eq "$(jq -r .kind <<<"$item")" blocked
  assert_contains "$(jq -r .message <<<"$item")" "alpha-orch (down since"
  assert_contains "$(jq -r .message <<<"$item")" "$_RG_INV"
  assert_contains "$(jq -r .message <<<"$item")" 'by hand: cel agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1'
  # doctor says the same
  source "$CEL_ROOT/lib/doctor.sh"
  local doc rc=0; doc="$(doctor_rex_owed_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$doc" 'alpha-orch is down since a Rex restart'
  # it comes back on its next due try (the launcher admits it now)
  CEL_REX_NOW=3200 _rg_steward rex_generation >/dev/null 2>&1
  CEL_REX_NOW=3200 _rg_steward rex_agents_down >/dev/null 2>&1
  CEL_REX_NOW=3300 _rg_steward rex_agents_down >/dev/null 2>&1
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  assert_eq "$(jq -s --arg id "$(jq -r .id <<<"$item")" '[.[] | select(.kind == "resolution" and .ref == $id)] | length' "$f")" 1
  assert_eq "$(jq -s '[.[] | select(.to == "root" and (.message | startswith("cleared: every agent whose resume")))] | length' "$f")" 1
  # the later try that brought it back asks nobody anything: a routine notice
  assert_contains "$(jq -rs '[.[] | select(.to == "owner" and .routine == true and .notice == "restart")] | last | .happened' "$f")" 'Resumed in their saved sessions and alive: alpha-orch.'
  assert_eq "$(jq -s '[.[] | select(.to == "alpha-orch")] | length' "$f")" 1
  doc="$(doctor_rex_owed_lines 2>&1)" || { echo "doctor still fails: $doc"; _rg_down; return 1; }
  _rg_down
}

# ── an agent running twice (30 Nov 2026) ────────────────────────────────────
_rg_fake_proc() { # <pid> <ppid> <cwd> <environ-nul-separated|""> <argv...>
  local pid="$1" ppid="$2" cwd="$3" env="$4" d; shift 4
  d="$CEL_PROC_ROOT/$pid"; mkdir -p "$d"
  printf '%s\0' "$@" > "$d/cmdline"
  printf 'Name:\tx\nPPid:\t%s\n' "$ppid" > "$d/status"
  ln -sfn "$cwd" "$d/cwd"
  printf '%b' "$env" > "$d/environ"
}

# `claude -c`, typed into the shell Rex had restored in a lane's old session,
# ran for hours beside the lane's registered runtime. A runtime Celestial did
# not start in a managed agent's directory is named - once, to root, by the
# doctor - and nothing under the registered one, nothing that is no agent,
# nothing elsewhere, and none of the copy's own children is.
test_steward_and_doctor_name_an_agent_running_twice_once_and_clear_it() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local reg cwd="$RT/ws/products/alpha"
  reg="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  export CEL_PROC_ROOT="$RT/proc"
  _rg_fake_proc "$reg" 1 "$cwd" '' /home/u/.local/bin/claude --resume 6b90062c-f7b9-4cf4-859c-6bba6e90df1d
  _rg_fake_proc 4300 2090 "$cwd" 'REX_SESSION=session:old\0REX_BLOCK=block:old\0' claude -c
  _rg_fake_proc 4301 4300 "$cwd" '' node /x/cli.js          # the copy's own child
  _rg_fake_proc 4302 "$reg" "$cwd" '' pi --mode rpc        # under the registered runtime
  _rg_fake_proc 4303 1 "$RT/elsewhere" '' claude -c       # another directory
  _rg_fake_proc 4304 1 "$cwd" '' vim notes.md              # no agent
  local rows; rows="$(run_lane_duplicates)"
  assert_eq "$rows" "$(printf 'alpha-lane\t%s\t%s\t4300\trex/session:old/block:old\tclaude -c' "$cwd" "$reg")"
  source "$CEL_ROOT/lib/doctor.sh"
  local doc rc=0; doc="$(doctor_lane_duplicate_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$doc" "alpha-lane runs twice: registered pid $reg, and pid 4300 (claude -c) in rex/session:old/block:old"
  _steward_lane_duplicates >/dev/null 2>&1; _steward_lane_duplicates >/dev/null 2>&1
  assert_eq "$(_rg_root_items agent-duplicate | wc -l | tr -d ' ')" 1
  assert_eq "$(_rg_root_items agent-duplicate | jq -r .kind)" blocked
  assert_contains "$(_rg_root_items agent-duplicate | jq -r .message)" 'never the registered one'
  # the copy is closed: the item comes down
  rm -rf "$CEL_PROC_ROOT/4300" "$CEL_PROC_ROOT/4301"
  assert_eq "$(run_lane_duplicates)" ""
  _steward_lane_duplicates >/dev/null 2>&1
  assert_eq "$(jq -s '[.[] | select(.to == "root" and (.message | startswith("cleared: no managed agent has a second runtime")))] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 1
  doctor_lane_duplicate_lines >/dev/null 2>&1 || { echo 'doctor still fails'; unset CEL_PROC_ROOT; _rg_down; return 1; }
  unset CEL_PROC_ROOT
  _rg_down
}

# omp's shared headless Chrome (5 Dec 2026) was named every tick as a second
# runtime of the lane it was opened from: the browser runs under omp's
# systemd-user worker daemon (`omp __omp_worker_daemon`), in the lane's
# directory, and Chrome's helpers rewrite their argv into one string whose
# last path ends in `omp.browser.headless.profile`. A runtime is its main
# process, named by argv[0] (or a node/bun script); nothing a runtime's
# internal helper starts is one. Two real omp mains in a lane still are.
test_lane_duplicates_skip_the_omp_daemons_browser_but_not_a_second_omp() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local reg cwd="$RT/ws/products/alpha" chrome="/home/u/.omp/puppeteer/chrome/linux-157/chrome-linux64/chrome"
  local prof="--user-data-dir=/home/u/.omp/run/daemons/e10a/omp.browser.headless.profile"
  reg="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  export CEL_PROC_ROOT="$RT/proc"
  _rg_fake_proc "$reg" 1 "$cwd" '' /home/u/.local/bin/omp --resume /s/a.jsonl
  _rg_fake_proc 4400 1 /home/u '' /home/u/.local/bin/omp __omp_worker_daemon
  _rg_fake_proc 4401 4400 "$cwd" '' "$chrome" --headless=new "$prof"
  _rg_fake_proc 4402 4401 "$cwd" '' "$chrome --type=zygote --no-sandbox --headless=new $prof"
  _rg_fake_proc 4403 4401 "$cwd" '' "$chrome --type=utility --utility-sub-type=network.mojom.NetworkService $prof"
  _rg_fake_proc 4404 4400 "$cwd" '' pi --mode rpc          # anything else the daemon runs
  local rows; rows="$(run_lane_duplicates)"
  assert_eq "$rows" "" || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  # a second omp main in the lane is still a second runtime
  _rg_fake_proc 4405 2090 "$cwd" '' /home/u/.local/bin/omp --resume /s/a.jsonl
  rows="$(run_lane_duplicates)"
  assert_eq "$rows" "$(printf 'alpha-lane\t%s\t%s\t4405\t-\t/home/u/.local/bin/omp --resume /s/a.jsonl' "$cwd" "$reg")" \
    || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  # and so is one whose argv was rewritten into a single string
  rm -rf "$CEL_PROC_ROOT/4405"
  _rg_fake_proc 4406 2090 "$cwd" '' "omp --continue"
  rows="$(run_lane_duplicates)"
  assert_eq "$rows" "$(printf 'alpha-lane\t%s\t%s\t4406\t-\tomp --continue' "$cwd" "$reg")" \
    || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  rm -rf "$CEL_PROC_ROOT/4406"
  # an option is never a runtime, wherever it points: a Chrome whose first
  # flag is the profile, outside the daemon, as one string and NUL-separated
  _rg_fake_proc 4407 1 "$cwd" '' "/opt/chrome --user-data-dir=/x/omp.browser.headless.profile"
  _rg_fake_proc 4408 1 "$cwd" '' chrome --user-data-dir=/x/omp
  _rg_fake_proc 4409 1 "$cwd" '' /opt/chrome --user-data-dir=/x/omp.browser.headless.profile --headless=new
  rows="$(run_lane_duplicates)"
  assert_eq "$rows" "" || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  # only the named daemon's subtree is skipped: an omp main under any other
  # `omp __x` process is still a second runtime
  _rg_fake_proc 4410 1 /home/u '' /home/u/.local/bin/omp __something_else
  _rg_fake_proc 4411 4410 "$cwd" '' /home/u/.local/bin/omp --resume /s/a.jsonl
  rows="$(run_lane_duplicates)"
  assert_eq "$rows" "$(printf 'alpha-lane\t%s\t%s\t4411\t-\t/home/u/.local/bin/omp --resume /s/a.jsonl' "$cwd" "$reg")" \
    || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  unset CEL_PROC_ROOT
  _rg_down
}

# Herdr resumes its own saved agents when its server starts again (0.9.1,
# `resume_agents_on_restore`, on by default): an `omp --resume=` in a herdr
# pane, in the directory of an agent that now runs in Rex, is a second copy.
test_lane_duplicates_name_an_agent_herdr_resumed_beside_its_rex_launch() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local reg cwd="$RT/ws/products/alpha"
  reg="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  export CEL_PROC_ROOT="$RT/proc"
  _rg_fake_proc 4400 50 "$cwd" 'HERDR_PANE_ID=w2:p1\0' omp --resume="$RT/sessions/alpha-lane.jsonl"
  assert_eq "$(run_lane_duplicates)" "$(printf 'alpha-lane\t%s\t%s\t4400\tw2:p1\tomp --resume=%s' "$cwd" "$reg" "$RT/sessions/alpha-lane.jsonl")"
  unset CEL_PROC_ROOT
  _rg_down
}

# An owed entry for a dead launch, made as the restore makes it.
_rg_owed() { # <name> [gone]: gone = its receipt removed (a closed dead terminal)
  local f="$CEL_REX_STATE/$1.json" snap="$RT/snap"
  _rg_agent "$1" solo idle "$(_rg_line "${1%-orch}")"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  kill "$(jq -r .pid "$f")"
  for ((i = 0; i < 50; i++)); do _rex_live "$f" || break; sleep 0.05; done
  mkdir -p "$snap"; cp "$f" "$snap/"
  [ "${2:-}" != gone ] || rm -f "$f"
  _rex_owed_note "$(printf 'failed\t%s\t%s\tcel agent start: the launch was refused' "$1" "$RT/ws")" "$snap"
}

# One live launch, no server answering (a server this client cannot reach),
# a resume owed: no second server is started, nothing is relaunched, the debt
# is held, still owed.
test_rex_owed_retry_never_starts_a_server_beside_a_live_launch() {
  _rg_setup
  _rg_owed beta-orch
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  : > "$REXT_SRV/instance"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'held\tbeta-orch\t%s\tno Rex server answered, but a managed launch is still live' "$RT/ws")"
  ! grep -q '^start' "$REXT_CALLS" 2>/dev/null || { echo "started a server: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  [ ! -e "$REXT_LOG" ] || { echo "relaunched: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  assert_eq "$(rex_resume_owed | cut -f1)" beta-orch
  _rg_down
}

# A deliberate stop cancels the debt, even when the failed attempt left no
# receipt (after "-", which a retry cannot tell from a stop): the operator
# drops it by name, and no tick relaunches it. A stop of a receipt still on
# disk (cel ws down, a restart) drops it too.
test_rex_owed_resume_is_cancelled_by_a_drop_or_a_stop() {
  _rg_setup
  _rg_owed alpha-orch gone
  assert_eq "$(rex_resume_owed | cut -f1)" alpha-orch
  assert_eq "$(cut -f4 "$CEL_REX_STATE/resume-owed/alpha-orch.tsv")" -
  local out; out="$(cmd_sessions owed)"
  assert_contains "$out" 'stop retrying: cel agent owed --drop alpha-orch'
  cmd_sessions owed --drop alpha-orch >/dev/null 2>&1
  assert_eq "$(rex_resume_owed)" ""
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  [ ! -e "$REXT_LOG" ] || { echo "relaunched after a drop: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  if (cmd_sessions owed --drop alpha-orch) >/dev/null 2>&1; then echo 'dropped a debt that is not owed'; _rg_down; return 1; fi
  # `cel ws down` cancels its workspace's debts (rex_owed_names_in +
  # rex_owed_cancel, under the generation lock); nothing is relaunched after
  _rg_owed beta-orch
  assert_eq "$(rex_owed_names_in "$RT/ws")" beta-orch
  assert_eq "$(rex_owed_names_in "$RT/other")" ""
  rex_owed_cancel $(rex_owed_names_in "$RT/ws")
  assert_eq "$(rex_resume_owed)" ""
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  [ ! -e "$REXT_LOG" ] || { echo "relaunched after a stop: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  _rg_down
}

# A retry's own relaunch line stops the dead launch's terminal (rex_agent_stop,
# as `cel agent start --restart` does) before it relaunches. If that relaunch then
# fails, the debt stands - one more try, the same since - and a later try
# brings the agent back. Only an operator's stop cancels a debt.
test_rex_owed_debt_survives_its_own_retry_stopping_the_dead_launch() {
  _rg_setup
  _rg_owed alpha-orch
  local since; since="$(cut -f1 "$CEL_REX_STATE/resume-owed/alpha-orch.tsv")"
  printf 'stopfail:cel agent start: the relaunch failed after stopping its terminal\n' > "$REXT_SRV/attempts-alpha"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\tcel agent start: the relaunch failed after stopping its terminal' "$RT/ws")"
  [ ! -e "$CEL_REX_STATE/alpha-orch.json" ] || { echo 'the relaunch did not stop the dead launch'; _rg_down; return 1; }
  assert_eq "$(rex_resume_owed | cut -f1,3,5)" "$(printf 'alpha-orch\t%s\t2' "$since")"
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")"
  assert_eq "$(rex_resume_owed)" ""
  _rg_down
}
