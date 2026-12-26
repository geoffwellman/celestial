# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

# AN AGENT THAT DIED (rust/crates/cel-steward/src/steps/dead.rs, lib/rex.sh
# rex_death_check / rex_death_restart / rex_oom_line), run as `cel steward
# --step dead_agents` against a fixture box. No real agent runs: a Rex launch
# is a terminal in the stateful fake Rex (tests/lib/fake-rex) running a real
# `sleep`, with the receipt a launch writes; it dies when that process is
# killed, and the fake Rex then reports the exit status the test names
# ($FAKE_REX_DIR/exit.<block>). The roster is the real one (those receipts,
# and the fake herdr's $SP_ROSTER); the workspace's products are real
# workspace.yaml; the clock is $SP_FX/now; journald is a fake journalctl
# answering $SP_FX/journal.kernel (-k) and $SP_FX/journal.user (--user), or
# refusing ($SP_FX/journal.denied). The restart's own launch (`cel agent
# start`, lib/rex.sh _rex_relaunch) is stubbed: each call is logged to
# $SP_FX/relaunches as "<recorded line> | <added arguments>" and brings up a
# new fixture launch, unless $SP_FX/relaunch-fails.
_da_start() { local s; s="$(cat "/proc/$1/stat")"; s="${s##*) }"; set -- $s; printf '%s' "${20}"; }
_da_live() { # <product|core> <workspace>: a live Rex launch and its receipt
  local p="$1" ws="$2" name role cwd wsdir line out s b w pid
  if [ "$p" = core ]; then
    name=core role=core wsdir="$SP_FX/core" cwd="$SP_FX/core"
    line='["agent","start","core","--session-backend","rex"]'
  else
    name="$p-orch" role=solo wsdir="$SP_FX/$ws" cwd="$SP_FX/$ws/repos/$p"
    line="$(jq -nc --arg p "$p" --arg w "$ws" '["agent","start","orchestrator","--product",$p,"--workspace",$w,"--session-backend","rex","--model","m1","--thinking","high"]')"
  fi
  mkdir -p "$cwd" "$SP_FX/sess" "$CEL_REX_STATE"
  out="$("$CEL_REX_BIN" new "$name" --cwd "$cwd" --json -- sleep 300)" || return 1
  s="$(jq -r .session_id <<<"$out")"; b="$(jq -r '.initial_windows[0].block_ids[0]' <<<"$out")"
  w="$(jq -r '.initial_windows[0].window_id' <<<"$out")"
  pid="$(jq -r --arg b "$b" '.pids[$b]' "$FAKE_REX_DIR/state.json")"
  jq -n --arg n "$name" --arg r "$role" --arg c "$cwd" --arg ws "$wsdir" --arg s "$s" --arg b "$b" --arg w "$w" \
    --argjson pid "$pid" --arg st "$(_da_start "$pid")" --argjson line "$line" --arg sess "$SP_FX/sess/$name.jsonl" \
    '{name: $n, agent: "omp", cwd: $c, role: $r, workspace: $ws, repo: "", pr: "", pane_id: ("rex/" + $s + "/" + $b),
      backend: "rex", rex_session: $s, rex_block: $b, rex_window: $w, rex_scope: "session", pid: $pid, pid_start: $st,
      agent_status: "idle", relaunch: $line, agent_session: {value: $sess}}' > "$CEL_REX_STATE/$name.json.new" \
    && mv -f "$CEL_REX_STATE/$name.json.new" "$CEL_REX_STATE/$name.json"
  [ -s "$CEL_ORCH_SESSIONS" ] || printf '{}' > "$CEL_ORCH_SESSIONS"
  jq --arg c "$cwd" --arg s "$SP_FX/sess/$name.jsonl" '.[$c] = {session: $s, runtime: "omp"}' "$CEL_ORCH_SESSIONS" \
    > "$CEL_ORCH_SESSIONS.new" && mv -f "$CEL_ORCH_SESSIONS.new" "$CEL_ORCH_SESSIONS"
}
_da_ws() { # <workspace> <orchestrator mode>: a workspace whose one product has its name
  mkdir -p "$SP_FX/$1/repos/$1"
  printf 'name: %s\nproducts:\n  - {name: %s, repos: [%s], orchestrator: %s}\nrepos:\n  - {name: %s, url: "git@github.com:someone/%s.git", prefix: %s}\n' \
    "$1" "$1" "$1" "$2" "$1" "$1" "$(printf '%s' "${1:0:2}" | tr '[:lower:]' '[:upper:]')" > "$SP_FX/$1/workspace.yaml"
}
_da_box() {
  sp_setup || return 1
  export TZ=UTC FAKE_REX_DIR="$T/fake-rex" CEL_REX_BIN="$CEL_ROOT/tests/lib/fake-rex" CEL_REX_RESUME_SETTLE_SECS=0
  export CEL_ORCH_SESSIONS="$SP_FX/sessions.json" CEL_SUITE_LOCK="$T/suite.lock"
  mkdir -p "$CEL_REX_STATE"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$SP_FX" "$SP_FX" > "$CEL_REGISTRY"
  _da_ws alpha manual; _da_ws beta manual
  printf '%s\n' 2000000000 > "$SP_FX/now"
  cat > "$T/bin/journalctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SP_FX/journal.calls"
if [ -e "$SP_FX/journal.denied" ]; then echo 'No journal files were opened due to insufficient permissions.' >&2; exit 1; fi
case " $* " in
  *" -k "*) cat "$SP_FX/journal.kernel" 2>/dev/null ;;
  *" --user "*) cat "$SP_FX/journal.user" 2>/dev/null ;;
esac
exit 0
SH
  chmod +x "$T/bin/journalctl"
  cat > "$SP_STUBS" <<'EOF'
_rex_now() { cat "$SP_FX/now"; }
_steward_launch_orch() { printf '%s %s\n' "$1" "$2" >> "$SP_FX/ensured"; }
_rex_relaunch() {
  local f="$1" name; shift
  name="$(jq -r .name "$f")"
  printf '%s | %s\n' "$(jq -r '.relaunch | join(" ")' "$f")" "$*" >> "$SP_FX/relaunches"
  if [ -e "$SP_FX/relaunch-fails" ]; then echo "cel agent start: box memory is low - $name was not started"; return 1; fi
  _da_live "${name%-orch}" "$(basename "$(jq -r .workspace "$f")")" >/dev/null
}
EOF
  declare -f _da_start _da_live >> "$SP_STUBS"
}
_da_down() {
  local p
  for p in $(jq -r '.pids[]?' "$FAKE_REX_DIR/state.json" 2>/dev/null); do kill "$p" 2>/dev/null || true; done
  sp_teardown
}
_da_kill() { # <name> [exit status]: its runtime ends, and its terminal says how (default 137: SIGKILL)
  local f="$CEL_REX_STATE/$1.json" pid b i=0
  pid="$(jq -r .pid "$f")"; b="$(jq -r .rex_block "$f")"
  printf '%s' "${2:-137}" > "$FAKE_REX_DIR/exit.$b"
  kill -9 "$pid" 2>/dev/null
  while [ -e "/proc/$pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
}
_da_clock() { printf '%s\n' "$(( $(cat "$SP_FX/now") + $1 ))" > "$SP_FX/now"; } # <seconds forward>
_da_when() { date -d "@$1" '+%d %b %H:%M'; }
_da() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step "${1:-dead_agents}"; }
_mail() { # <ws> <jq filter>: matching records, as a count
  [ -f "$CEL_INBOX_DIR/$1.jsonl" ] || { echo 0; return; }
  jq -s "[.[] | select($2)] | length" "$CEL_INBOX_DIR/$1.jsonl"
}
_said() { jq -rs "[.[] | select($2) | .message] | last // \"\"" "$CEL_INBOX_DIR/$1.jsonl" 2>/dev/null; } # <ws> <jq filter>
_relaunches() { cat "$SP_FX/relaunches" 2>/dev/null; }
_DEAD='.to == "root" and .kind == "blocked" and .fp == "agent-dead-alpha-orch"'

# a1, a2, a4 (a manual product): THE INCIDENT. A product agent whose runtime
# the kernel killed for memory is noticed on the next tick; root gets ONE
# message - who, when it was last seen alive and found dead, how it ended,
# the kernel's out-of-memory line, why it was not restarted, the line that
# resumes it - and no second one while it stays down. Back on the roster, the
# item comes down, and the next death is said again.
test_steward_reports_a_dead_agent_once_with_the_oom_line_and_rearms() {
  _da_box || { _da_down; return 1; }
  local out pid
  _da_live alpha alpha; _da_live beta beta
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha 'true')" 0 || { echo "$out"; _da_down; return 1; }   # the first tick only records
  pid="$(jq -r .pid "$CEL_REX_STATE/alpha-orch.json")"
  # the kernel killed a child of the runtime, in the agent's own scope; an
  # agent whose name only starts the same way was killed too
  cat > "$SP_FX/journal.kernel" <<EOF
2033-05-18T03:35:01+00:00 box kernel: oom-kill:constraint=CONSTRAINT_MEMCG,oom_memcg=/user.slice/cel.slice/cel-agents.slice/cel-agent-alpha-orch-1796609669-1684263.scope,task=omp,pid=777001,uid=1000
2033-05-18T03:35:01+00:00 box kernel: Memory cgroup out of memory: Killed process 777001 (omp) total-vm:27891516kB, anon-rss:9328236kB, file-rss:53516kB
2033-05-18T03:36:00+00:00 box kernel: oom-kill:constraint=CONSTRAINT_MEMCG,oom_memcg=/user.slice/cel.slice/cel-agents.slice/cel-agent-alpha-orch-two-1796609669-99.scope,task=omp,pid=777002,uid=1000
2033-05-18T03:36:00+00:00 box kernel: Memory cgroup out of memory: Killed process 777002 (omp) total-vm:1kB
EOF
  _da_kill alpha-orch; _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha "$_DEAD")" 1 || { echo "$out"; _da_down; return 1; }
  local msg; msg="$(_said alpha "$_DEAD")"
  assert_contains "$msg" "steward: alpha-orch is not running: its runtime ended with exit status 137 (killed by signal 9)." || { _da_down; return 1; }
  assert_contains "$msg" "It was last seen alive $(_da_when 2000000000) and found dead $(_da_when 2000000300)." || { _da_down; return 1; }
  assert_contains "$msg" "The journal's out-of-memory record: 2033-05-18T03:35:01+00:00 kernel: Memory cgroup out of memory: Killed process 777001 (omp) total-vm:27891516kB, anon-rss:9328236kB, file-rss:53516kB." || { _da_down; return 1; }
  assert_contains "$msg" "The steward did not restart it: alpha/alpha is set to orchestrator: manual (via product)" || { _da_down; return 1; }
  assert_contains "$msg" "Resume it in its saved session with: cel agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1 --thinking high" || { _da_down; return 1; }
  # the journal was asked from just before it was last seen alive
  assert_contains "$(cat "$SP_FX/journal.calls")" "-k --no-pager -o short-iso --since @1999999940" || { _da_down; return 1; }
  assert_eq "$(_relaunches)" "" || { _da_down; return 1; }
  # still down: nothing more is said, to anyone
  _da_clock 300; _da >/dev/null 2>&1; _da_clock 300; _da >/dev/null 2>&1
  assert_eq "$(_mail alpha 'true')" 1 || { _da_down; return 1; }
  assert_eq "$(_mail beta 'true')" 0 || { _da_down; return 1; }
  # back: the item comes down, and its next death is news again
  _da_live alpha alpha; _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(cmd_inbox open --fp agent-dead-alpha-orch --from steward --for root --workspace alpha | tail -n1)" "" || { echo "$out"; _da_down; return 1; }
  assert_contains "$(_said alpha '.to == "root" and .kind == "status"')" "cleared: alpha-orch is running again" || { _da_down; return 1; }
  : > "$SP_FX/journal.kernel"
  _da_kill alpha-orch 1; _da_clock 300; _da >/dev/null 2>&1
  assert_eq "$(_mail alpha "$_DEAD")" 2 || { _da_down; return 1; }
  msg="$(_said alpha "$_DEAD")"
  assert_contains "$msg" "its runtime ended with exit status 1." || { _da_down; return 1; }
  if printf '%s' "$msg" | grep -q 'out-of-memory'; then echo "an out-of-memory record was invented: $msg"; _da_down; return 1; fi
  _da_down
}

# a3: AN orchestrator: auto PRODUCT'S AGENT IS RESTARTED - through its own
# recorded line with --restart (its saved session, the model the line names),
# and root and the agent are told. At most once per agent per hour: a second
# death inside the hour is reported and left down, and the ensure step does
# not start it either. Brought back by a person, and dead again after the
# hour, it is restarted again.
test_steward_restarts_a_dead_auto_agent_once_an_hour_then_leaves_it_down() {
  _da_box || { _da_down; return 1; }
  local out old msg
  _da_ws alpha auto
  _da_live alpha alpha; _da_live beta beta
  _da >/dev/null 2>&1
  old="$(jq -r .pid "$CEL_REX_STATE/alpha-orch.json")"
  _da_kill alpha-orch; _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_relaunches)" "agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1 --thinking high | --restart" || { echo "$out"; _da_down; return 1; }
  [ "$(jq -r .pid "$CEL_REX_STATE/alpha-orch.json")" != "$old" ] && kill -0 "$(jq -r .pid "$CEL_REX_STATE/alpha-orch.json")" \
    || { echo "no new runtime is live: $out"; _da_down; return 1; }
  assert_eq "$(_mail alpha '.to == "root"')" 1 || { echo "$out"; _da_down; return 1; }
  msg="$(_said alpha '.to == "root" and .kind == "escalation"')"
  assert_contains "$msg" "steward: alpha-orch died and was restarted: its runtime ended with exit status 137 (killed by signal 9)." || { _da_down; return 1; }
  assert_contains "$msg" "alpha/alpha is set to orchestrator: auto (via product), so the steward restarted it in place - back in its own Rex session, in its saved conversation ($SP_FX/sess/alpha-orch.jsonl), on the model its launch line names." || { _da_down; return 1; }
  assert_contains "$msg" "at most once an hour" || { _da_down; return 1; }
  assert_eq "$(_mail alpha '.to == "alpha-orch" and .kind == "status" and (.message | contains("restarted you in your saved session"))')" 1 || { _da_down; return 1; }
  # alive: nothing more; then dead again ten minutes after that restart
  _da_clock 300; _da >/dev/null 2>&1
  assert_eq "$(_mail alpha '.to == "root"')" 1 || { _da_down; return 1; }
  _da_kill alpha-orch; _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_relaunches | wc -l | tr -d ' ')" 1 || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha "$_DEAD")" 1 || { echo "$out"; _da_down; return 1; }
  assert_contains "$(_said alpha "$_DEAD")" "The steward did not restart it: it restarted it after a death 10m ago, and restarts a dead agent at most once an hour - a second death inside the hour is left for a person." || { _da_down; return 1; }
  # left down for a person: the ensure step does not start it either
  out="$(_da orchestrators 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_contains "$out" "alpha-orch died and was left down for a person" || { echo "$out"; _da_down; return 1; }
  [ ! -e "$SP_FX/ensured" ] || { echo "the ensure step started it: $(cat "$SP_FX/ensured")"; _da_down; return 1; }
  # a person brings it back; over an hour after the restart it dies again
  _da_live alpha alpha; _da_clock 300; _da >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --fp agent-dead-alpha-orch --from steward --for root --workspace alpha | tail -n1)" "" || { _da_down; return 1; }
  _da_kill alpha-orch; _da_clock 3600
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_relaunches | wc -l | tr -d ' ')" 2 || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha '.to == "root" and .kind == "escalation"')" 2 || { _da_down; return 1; }
  _da_down
}

# THE DAY IT HAPPENED: the same agent died twice, fourteen and a half hours
# apart (00:49 and 15:24). Each death is its own news. In an orchestrator:
# auto product each is restarted (they are over an hour apart) and told; in
# a manual one each is reported, the second once a person had brought it
# back in between. A third death ten minutes after the second restart is
# reported and left down.
test_steward_says_both_of_two_deaths_hours_apart_and_restarts_neither_inside_the_hour() {
  _da_box || { _da_down; return 1; }
  local out
  _da_ws alpha auto
  _da_live alpha alpha; _da_live beta beta
  _da >/dev/null 2>&1
  # 00:49
  _da_kill alpha-orch; _da_kill beta-orch; _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_relaunches | wc -l | tr -d ' ')" 1 || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha '.to == "root" and .kind == "escalation"')" 1 || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail beta '.to == "root" and .fp == "agent-dead-beta-orch"')" 1 || { echo "$out"; _da_down; return 1; }
  # 05:29: a person resumes the manual one
  _da_live beta beta; _da_clock 16800
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(cmd_inbox open --fp agent-dead-beta-orch --from steward --for root --workspace beta | tail -n1)" "" || { echo "$out"; _da_down; return 1; }
  # 15:24: both die again
  _da_kill alpha-orch; _da_kill beta-orch; _da_clock 35700
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_relaunches | wc -l | tr -d ' ')" 2 || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha '.to == "root" and .kind == "escalation"')" 2 || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail beta '.to == "root" and .kind == "blocked" and .fp == "agent-dead-beta-orch"')" 2 || { echo "$out"; _da_down; return 1; }
  assert_contains "$(_said beta '.kind == "blocked" and .fp == "agent-dead-beta-orch"')" "It was last seen alive $(_da_when 2000017100) and found dead $(_da_when 2000052800)." || { _da_down; return 1; }
  # ten minutes after that restart it dies a third time: said, not restarted
  _da_clock 300; _da >/dev/null 2>&1
  _da_kill alpha-orch; _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_relaunches | wc -l | tr -d ' ')" 2 || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha "$_DEAD")" 1 || { echo "$out"; _da_down; return 1; }
  assert_contains "$(_said alpha "$_DEAD")" "restarts a dead agent at most once an hour - a second death inside the hour is left for a person." || { _da_down; return 1; }
  _da_down
}

# a4: A STOP IS NOT A DEATH. A runtime closed from its own terminal (exit
# status 0, or 130 for Ctrl-C), a terminal that was closed, a receipt `cel ws
# down` removed and a retirement that had begun are each said to nobody and
# restarted by nobody, in an orchestrator: auto product too; a launch whose
# resume after a Rex restart is owed is the Rex steps' to say.
test_steward_never_reports_or_restarts_an_agent_that_was_stopped() {
  _da_box || { _da_down; return 1; }
  local out p f
  printf 'workspaces:\n' > "$CEL_REGISTRY"
  for p in exited ctrlc closed down retiring owed; do
    printf '  %s: {path: "%s/%s"}\n' "$p" "$SP_FX" "$p" >> "$CEL_REGISTRY"
    _da_ws "$p" auto; _da_live "$p" "$p"
  done
  _da >/dev/null 2>&1
  _da_kill exited-orch 0
  _da_kill ctrlc-orch 130
  _da_kill closed-orch
  "$CEL_REX_BIN" block close -s "$(jq -r .rex_session "$CEL_REX_STATE/closed-orch.json")" "$(jq -r .rex_block "$CEL_REX_STATE/closed-orch.json")"
  _da_kill down-orch; rm -f "$CEL_REX_STATE/down-orch.json"
  f="$CEL_REX_STATE/retiring-orch.json"
  mkdir -p "$CEL_REX_STATE/retirements" "$CEL_REX_STATE/resume-owed"
  : > "$CEL_REX_STATE/retirements/retiring-orch-$(jq -r .pid "$f")-$(jq -r .pid_start "$f")-1.json"
  _da_kill retiring-orch
  _da_kill owed-orch
  cp "$CEL_REX_STATE/owed-orch.json" "$CEL_REX_STATE/resume-owed/owed-orch.json"
  printf '2000000100\t2000000100\t1\t-\tits relaunch was refused\n' > "$CEL_REX_STATE/resume-owed/owed-orch.tsv"
  _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  for p in exited ctrlc closed down retiring owed; do
    assert_eq "$(_mail "$p" 'true')" 0 || { echo "$p: $out"; _da_down; return 1; }
  done
  assert_eq "$(_relaunches)" "" || { echo "$out"; _da_down; return 1; }
  assert_contains "$out" "exited-orch is off the agent list: stopped, not dead - its runtime exited cleanly (exit status 0)" || { echo "$out"; _da_down; return 1; }
  assert_contains "$out" "ctrlc-orch is off the agent list: stopped, not dead - its runtime was interrupted from its own terminal" || { _da_down; return 1; }
  assert_contains "$out" "closed-orch is off the agent list: stopped, not dead - its Rex terminal was closed" || { _da_down; return 1; }
  assert_contains "$out" "down-orch is off the agent list: stopped, not dead - its receipt is gone" || { _da_down; return 1; }
  assert_contains "$out" "retiring-orch is off the agent list: stopped, not dead - its retirement had begun" || { _da_down; return 1; }
  # a stop forgets the agent; what is owed stays the Rex steps'
  assert_eq "$(cut -f1 "$CEL_STEWARD_STATE.agents" | paste -sd' ' -)" "owed-orch" || { cat "$CEL_STEWARD_STATE.agents"; _da_down; return 1; }
  _da_down
}

# a4: REPORTED, NEVER RESTARTED: core; a product switched off on this box
# (orchestrator: manual in workspace.local.yaml over a committed auto); a
# product set to none. Core's death is told in the box's first workspace,
# with core's own line.
test_steward_reports_but_never_restarts_core_or_a_switched_off_product() {
  _da_box || { _da_down; return 1; }
  local out
  _da_ws alpha auto; _da_ws beta none
  printf 'products:\n  - name: alpha\n    orchestrator: manual\n' > "$SP_FX/alpha/workspace.local.yaml"
  _da_live core -; _da_live alpha alpha; _da_live beta beta
  _da >/dev/null 2>&1
  _da_kill core; _da_kill alpha-orch; _da_kill beta-orch; _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_relaunches)" "" || { echo "$out"; _da_down; return 1; }
  assert_contains "$(_said alpha '.fp == "agent-dead-core"')" "steward: core is not running: its runtime ended with exit status 137 (killed by signal 9)." || { echo "$out"; _da_down; return 1; }
  assert_contains "$(_said alpha '.fp == "agent-dead-core"')" "The steward does not restart core. Resume it in its saved session with: cel agent start core --session-backend rex" || { _da_down; return 1; }
  assert_contains "$(_said alpha "$_DEAD")" "The steward did not restart it: alpha/alpha is switched off on this box (orchestrator: manual in workspace.local.yaml)." || { echo "$out"; _da_down; return 1; }
  assert_contains "$(_said beta '.fp == "agent-dead-beta-orch"')" "The steward did not restart it: beta/beta is set to orchestrator: none" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha '.to == "root" and .kind == "blocked"')" 2 || { _da_down; return 1; }
  assert_eq "$(_mail beta '.to == "root" and .kind == "blocked"')" 1 || { _da_down; return 1; }
  _da_down
}

# A RESTART THAT FAILED, AND A JOURNAL THAT CANNOT BE READ. The failure is
# root's, with the line; the agent is left down and the ensure step leaves it
# too. A login that may not read the journal still gets the message, with no
# out-of-memory record in it. Stopped since (its terminal closed), the item
# comes down saying so.
test_steward_reports_a_failed_restart_and_tolerates_an_unreadable_journal() {
  _da_box || { _da_down; return 1; }
  local out msg
  _da_ws alpha auto
  _da_live alpha alpha; _da_live beta beta
  _da >/dev/null 2>&1
  : > "$SP_FX/relaunch-fails"; : > "$SP_FX/journal.denied"
  _da_kill alpha-orch; _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha "$_DEAD")" 1 || { echo "$out"; _da_down; return 1; }
  msg="$(_said alpha "$_DEAD")"
  assert_contains "$msg" "The steward tried to restart it in place, and that failed: cel agent start: box memory is low - alpha-orch was not started. Resume it in its saved session with: cel agent start orchestrator --product alpha" || { echo "$msg"; _da_down; return 1; }
  if printf '%s' "$msg" | grep -q 'out-of-memory'; then echo "an out-of-memory record without a journal: $msg"; _da_down; return 1; fi
  [ -s "$SP_FX/journal.calls" ] || { echo "the journal was never asked"; _da_down; return 1; }
  # not tried again, by this step or the ensure step
  _da_clock 300; _da >/dev/null 2>&1; _da orchestrators >/dev/null 2>&1
  assert_eq "$(_relaunches | wc -l | tr -d ' ')" 1 || { _da_down; return 1; }
  [ ! -e "$SP_FX/ensured" ] || { echo "the ensure step started it"; _da_down; return 1; }
  assert_eq "$(_mail alpha '.to == "root"')" 1 || { _da_down; return 1; }
  # its receipt gone since (a relaunch that dies starting up removes it):
  # it is as down as it was - the item stays, and nothing starts it
  mv "$CEL_REX_STATE/alpha-orch.json" "$SP_FX/receipt.kept"
  _da_clock 300; _da >/dev/null 2>&1; _da orchestrators >/dev/null 2>&1
  [ -n "$(cmd_inbox open --fp agent-dead-alpha-orch --from steward --for root --workspace alpha | tail -n1)" ] || { echo "a vanished receipt took the item down"; _da_down; return 1; }
  [ ! -e "$SP_FX/ensured" ] || { echo "the ensure step started it once its receipt was gone"; _da_down; return 1; }
  mv "$SP_FX/receipt.kept" "$CEL_REX_STATE/alpha-orch.json"
  # a person closes its dead terminal: stopped, the item comes down
  "$CEL_REX_BIN" block close -s "$(jq -r .rex_session "$CEL_REX_STATE/alpha-orch.json")" "$(jq -r .rex_block "$CEL_REX_STATE/alpha-orch.json")"
  _da_clock 300; _da >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --fp agent-dead-alpha-orch --from steward --for root --workspace alpha | tail -n1)" "" || { _da_down; return 1; }
  assert_contains "$(_said alpha '.to == "root" and .kind == "status"')" "cleared: alpha-orch was stopped since its death was reported (its Rex terminal was closed)" || { _da_down; return 1; }
  _da_down
}

# a5: A LOCK THE DEAD AGENT STILL HOLDS IS NAMED. The suite lock's live
# holder (the kernel's answer, from a fixture /proc) is a run whose record
# names the dead agent's mailbox: the message names the lock, the process and
# the run. A lock another agent's run holds is not this one's.
_da_lock() { # <agent>: a real process holds the real fixture lock; the fixture /proc and the holder record say whose run it is
  local X="$SP_FX" ino key clk btime d start
  export CEL_SERVE_PROC_ROOT="$X/proc"
  mkdir -p "$X/proc"
  btime="$(( $(date +%s) - 864000 ))"
  printf 'cpu  1 2 3 4\nbtime %s\n' "$btime" > "$X/proc/stat"
  flock -o "$CEL_SUITE_LOCK" sleep 30 &
  holder=$!
  local i=0
  while flock -n "$CEL_SUITE_LOCK" -c true >/dev/null 2>&1; do sleep 0.1; i=$((i+1)); [ "$i" -lt 50 ] || break; done
  ino="$(stat -c %i "$CEL_SUITE_LOCK")"
  key="$(awk -v i="$ino" '{ k = ($2 == "->") ? $7 : $6; n = split(k, a, ":"); if (n == 3 && a[3] == i) { print k; exit } }' /proc/locks)"
  clk="$(getconf CLK_TCK)"; d="$X/proc/$holder"; start="$(( ($(date +%s) - 600 - btime) * clk ))"
  mkdir -p "$d/fd" "$d/fdinfo"
  printf '%s (bash) S 1 %s 0 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 %s 0 0\n' "$holder" "$holder" "$start" > "$d/stat"
  printf 'bash\0tests/run.sh\0' > "$d/cmdline"
  ln -sfn "$(readlink -f "$CEL_SUITE_LOCK")" "$d/fd/3"
  printf 'pos:\t0\nflags:\t02102001\nlock:\t1: FLOCK  ADVISORY  WRITE %s %s 0 EOF\n' "$holder" "$key" > "$d/fdinfo/3"
  printf '1: FLOCK  ADVISORY  WRITE %s %s 0 EOF\n' "$holder" "$key" > "$X/proc/locks"
  printf 'pid=%s\nstart=%s\nagent=%s\nworkspace=alpha\nworktree=/w/alpha-checkout\nfiles=gc.test.sh steward.test.sh\nsince=%s\n' \
    "$holder" "$start" "$1" "$(( $(date +%s) - 600 ))" > "$CEL_SUITE_LOCK.holder"
}
test_steward_names_the_suite_lock_a_dead_agent_still_holds() {
  _da_box || { _da_down; return 1; }
  local out holder=""
  _da_live alpha alpha; _da_live beta beta
  _da >/dev/null 2>&1
  _da_lock alpha-orch
  _da_kill alpha-orch; _da_kill beta-orch; _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; kill "$holder" 2>/dev/null; _da_down; return 1; }
  kill "$holder" 2>/dev/null || true
  assert_contains "$(_said alpha "$_DEAD")" "It still holds the suite lock ($CEL_SUITE_LOCK): pid $holder, a test run it started in /w/alpha-checkout (running gc.test.sh steward.test.sh), outlived it, and every other test run on this box queues behind that process until it ends." || { echo "$out"; _da_down; return 1; }
  if _said beta '.fp == "agent-dead-beta-orch"' | grep -q 'suite lock'; then echo "another agent's lock was pinned on beta-orch"; _da_down; return 1; fi
  assert_contains "$(_said beta '.fp == "agent-dead-beta-orch"')" "steward: beta-orch is not running" || { echo "$out"; _da_down; return 1; }
  _da_down
}

# a1 (herdr): A HERDR AGENT THAT DROPPED OFF THE LIST IT WAS ON. herdr keeps
# no receipt and no exit status: gone from a pane that is still open, it is
# reported as no longer running there, once, with the line that starts it;
# its pane closed, it was stopped and nothing is said. A reviewer is not
# watched.
test_steward_reports_a_herdr_agent_gone_from_an_open_pane_but_not_a_closed_one() {
  _da_box || { _da_down; return 1; }
  local out
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "agent list") cat "$SP_ROSTER" ;;
  "workspace list") awk '{ print $1 }' "$SP_FX/panes" | sort -u | jq -Rn '{result: {workspaces: [inputs | {workspace_id: .}]}}' ;;
  "pane list") awk -v w="$4" '$1 == w { print $2 }' "$SP_FX/panes" | jq -Rn '{result: {panes: [inputs | {pane_id: .}]}}' ;;
  *) echo '{}' ;;
esac
SH
  _roster() { # <name:pane:workspace>...
    local e a=""
    for e in "$@"; do
      IFS=: read -r n w p ws <<<"$e"
      a+="${a:+,}{\"name\":\"$n\",\"agent_status\":\"idle\",\"pane_id\":\"$w:$p\",\"cwd\":\"$SP_FX/$ws/repos/$ws\"}"
    done
    printf '{"result":{"agents":[%s]}}\n' "$a" > "$SP_ROSTER"
  }
  printf 'w1 w1:p1\nw2 w2:p1\nw3 w3:p1\nw4 w4:p1\n' > "$SP_FX/panes"
  _roster alpha-orch:w1:p1:alpha beta-orch:w2:p1:beta alpha-pr-7-review:w3:p1:alpha other:w4:p1:alpha
  _da >/dev/null 2>&1
  # alpha-orch's pane is still open; beta-orch's was closed; the reviewer went too
  printf 'w1 w1:p1\nw4 w4:p1\n' > "$SP_FX/panes"
  _roster other:w4:p1:alpha
  _da_clock 300
  out="$(_da 2>&1)" || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail alpha "$_DEAD")" 1 || { echo "$out"; _da_down; return 1; }
  assert_contains "$(_said alpha "$_DEAD")" "steward: alpha-orch is not running: it no longer runs in its herdr pane w1:p1, which is still open" || { _da_down; return 1; }
  assert_contains "$(_said alpha "$_DEAD")" "Resume it in its saved session with: cel agent start orchestrator --product alpha --workspace alpha" || { _da_down; return 1; }
  assert_eq "$(_mail alpha 'true')" 1 || { echo "$out"; _da_down; return 1; }
  assert_eq "$(_mail beta 'true')" 0 || { echo "$out"; _da_down; return 1; }
  assert_contains "$out" "beta-orch is off the agent list: stopped, not dead - its herdr pane w2:p1 was closed" || { echo "$out"; _da_down; return 1; }
  _da_clock 300; _da >/dev/null 2>&1
  assert_eq "$(_mail alpha 'true')" 1 || { _da_down; return 1; }
  _da_down
}

# lib/rex.sh rex_oom_line: the kernel's "Killed process" line that names the
# launch's pid, or follows an oom-kill line naming the agent's own scope;
# else the user manager's word on that scope; nothing - and no failure - when
# the journal has none, cannot be read, or is not there.
test_rex_oom_line_reads_the_kernels_line_then_the_scopes_and_tolerates_none() {
  local T; T="$(mktemp -d)"
  (
    mkdir -p "$T/bin"
    cat > "$T/bin/journalctl" <<SH
#!/usr/bin/env bash
[ ! -e "$T/denied" ] || exit 1
case " \$* " in *" -k "*) cat "$T/kernel" 2>/dev/null ;; *" --user "*) printf '%s\n' "\$*" > "$T/user.args"; cat "$T/user" 2>/dev/null ;; esac
SH
    chmod +x "$T/bin/journalctl"
    export PATH="$T/bin:$PATH"
    source "$CEL_ROOT/lib/rex.sh"
    cat > "$T/kernel" <<'EOF'
2026-12-08T00:49:09+11:00 box kernel: oom-kill:constraint=CONSTRAINT_MEMCG,oom_memcg=/user.slice/cel-agents.slice/cel-agent-widget-orch-1796609669-1684263.scope,task=omp,pid=1689154,uid=1000
2026-12-08T00:49:09+11:00 box kernel: Memory cgroup out of memory: Killed process 1689154 (omp) total-vm:27891516kB, anon-rss:9328236kB
2026-12-08T00:50:00+11:00 box kernel: oom-kill:constraint=CONSTRAINT_NONE,nodemask=(null),task=rustc,pid=5
2026-12-08T00:50:00+11:00 box kernel: Out of memory: Killed process 5 (rustc) total-vm:1kB
EOF
    # by its scope, whatever pid the kernel chose
    assert_eq "$(rex_oom_line widget-orch 4242 1796609000)" \
      "2026-12-08T00:49:09+11:00 kernel: Memory cgroup out of memory: Killed process 1689154 (omp) total-vm:27891516kB, anon-rss:9328236kB" || exit 1
    # by its pid, with no scope named
    assert_eq "$(rex_oom_line other-orch 5 1796609000)" \
      "2026-12-08T00:50:00+11:00 kernel: Out of memory: Killed process 5 (rustc) total-vm:1kB" || exit 1
    # neither: nothing - a scope whose name only starts the same is not its own
    assert_eq "$(rex_oom_line widget 4242 1796609000)" "" || exit 1
    # the kernel's log unreadable: the user manager's word on the scope
    : > "$T/kernel"
    cat > "$T/user" <<'EOF'
2026-12-08T00:49:09+11:00 box systemd[1305]: cel-agent-widget-orch-two-1796609669-7.scope: The kernel OOM killer killed some processes in this unit.
2026-12-08T00:49:09+11:00 box systemd[1305]: cel-agent-widget-orch-1796609669-1684263.scope: The kernel OOM killer killed some processes in this unit.
EOF
    assert_eq "$(rex_oom_line widget-orch 4242 1796609000)" \
      "2026-12-08T00:49:09+11:00 systemd[1305]: cel-agent-widget-orch-1796609669-1684263.scope: The kernel OOM killer killed some processes in this unit." || exit 1
    assert_contains "$(cat "$T/user.args")" "--since @1796609000 -u cel-agent-widget-orch-*.scope" || exit 1
    # no access at all, and a clock that is no number: nothing, and no failure
    : > "$T/denied"
    out="$(rex_oom_line widget-orch 4242 1796609000)" || { echo "rex_oom_line failed without a journal"; exit 1; }
    assert_eq "$out" "" || exit 1
    rm -f "$T/denied"
    assert_eq "$(rex_oom_line widget-orch 4242 yesterday)" "" || exit 1
  )
  local rc=$?
  rm -rf "$T"
  return "$rc"
}

# omp's worker daemon sits in an agent's old scope and starts its services
# there, so a kill for memory in that scope can be a service's another agent
# started. The record is kept and says so - it can as well be the agent's own
# child - and the launch's own pid needs no such word.
test_rex_oom_line_says_when_a_kill_may_be_another_agents_server() {
  local T; T="$(mktemp -d)"
  (
    mkdir -p "$T/bin" "$T/proc/7001"
    cat > "$T/bin/journalctl" <<SH
#!/usr/bin/env bash
case " \$* " in *" -k "*) cat "$T/kernel" 2>/dev/null ;; *" --user "*) cat "$T/user" 2>/dev/null ;; esac
SH
    chmod +x "$T/bin/journalctl"
    export PATH="$T/bin:$PATH" CEL_PROC_DIR="$T/proc"
    source "$CEL_ROOT/lib/rex.sh"
    printf 'omp\0__omp_worker_daemon\0' > "$T/proc/7001/cmdline"
    printf '0::/user.slice/cel.slice/cel-agents.slice/cel-agent-widget-orch-1796609669-1684263.scope\n' > "$T/proc/7001/cgroup"
    cat > "$T/kernel" <<'EOF'
2026-12-08T00:49:09+11:00 box kernel: oom-kill:constraint=CONSTRAINT_MEMCG,oom_memcg=/user.slice/cel.slice/cel-agents.slice/cel-agent-widget-orch-1796609669-1684263.scope,task=omp,pid=1689154,uid=1000
2026-12-08T00:49:09+11:00 box kernel: Memory cgroup out of memory: Killed process 1689154 (omp) total-vm:27891516kB, anon-rss:9328236kB
EOF
    local kill="2026-12-08T00:49:09+11:00 kernel: Memory cgroup out of memory: Killed process 1689154 (omp) total-vm:27891516kB, anon-rss:9328236kB"
    local maybe=" (omp's shared services run in that scope too: it may have been a server another agent started)"
    assert_eq "$(rex_oom_line widget-orch 4242 1796609000)" "$kill$maybe" || exit 1
    assert_eq "$(rex_oom_line widget-orch 1689154 1796609000)" "$kill" || exit 1
    # a service killed after the runtime does not take its place
    sed 's/00:49:09/00:51:00/; s/1689154/1690000/; s/(omp)/(node)/' "$T/kernel" >> "$T/kernel.2"
    cat "$T/kernel.2" >> "$T/kernel"
    assert_eq "$(rex_oom_line widget-orch 1689154 1796609000)" "$kill" || exit 1
    : > "$T/kernel"
    cat > "$T/user" <<'EOF'
2026-12-08T00:49:09+11:00 box systemd[1305]: cel-agent-widget-orch-1796609669-1684263.scope: The kernel OOM killer killed some processes in this unit.
EOF
    assert_eq "$(rex_oom_line widget-orch 4242 1796609000)" \
      "2026-12-08T00:49:09+11:00 systemd[1305]: cel-agent-widget-orch-1796609669-1684263.scope: The kernel OOM killer killed some processes in this unit.$maybe" || exit 1
    # the agent's scope of today holds no daemon: a kill there, of a child of its runtime, is its own, without a doubt
    sed -i 's/1796609669-1684263/1796700000-99/' "$T/user"
    assert_eq "$(rex_oom_line widget-orch 4242 1796609000)" \
      "2026-12-08T00:49:09+11:00 systemd[1305]: cel-agent-widget-orch-1796700000-99.scope: The kernel OOM killer killed some processes in this unit." || exit 1
    cat > "$T/kernel" <<'EOF'
2026-12-09T00:49:09+11:00 box kernel: oom-kill:constraint=CONSTRAINT_MEMCG,oom_memcg=/user.slice/cel.slice/cel-agents.slice/cel-agent-widget-orch-1796700000-99.scope,task=node,pid=501,uid=100
2026-12-09T00:49:09+11:00 box kernel: Memory cgroup out of memory: Killed process 501 (node) total-vm:278kB, anon-rss:93kB
EOF
    assert_eq "$(rex_oom_line widget-orch 4242 1796609000)" \
      "2026-12-09T00:49:09+11:00 kernel: Memory cgroup out of memory: Killed process 501 (node) total-vm:278kB, anon-rss:93kB" || exit 1
  )
  local rc=$?
  rm -rf "$T"
  return "$rc"
}

# lib/rex.sh rex_death_restart: the restart the memory restart runs - the
# launch's own recorded line with --restart, and no --pane (nothing live is
# replaced) - and only for the dead launch the steward judged: never one that
# runs again, was stopped, or would come back into another conversation. The
# line is run as recorded: `cel` is given the model and thinking it names,
# so the restart never comes back on a workspace profile's default.
test_rex_death_restart_runs_the_recorded_line_and_never_another_conversation() {
  local T; T="$(mktemp -d)"
  (
    export CEL_REX_STATE="$T/rex" CEL_REX_RESUME_SETTLE_SECS=0
    mkdir -p "$CEL_REX_STATE"
    source "$CEL_ROOT/lib/rex.sh"
    _run_sessions_last() { cat "$T/last" 2>/dev/null; }
    printf '%s' "$T/s.jsonl" > "$T/last"
    f="$CEL_REX_STATE/alpha-orch.json"
    _receipt() { # <pid> <pid-start>
      jq -n --argjson p "$1" --arg s "$2" --arg sess "$T/s.jsonl" \
        '{name: "alpha-orch", pid: $p, pid_start: $s, agent: "omp", cwd: "/w/alpha/repos/alpha", workspace: "/w/alpha",
          relaunch: ["agent", "start", "orchestrator", "--product", "alpha", "--workspace", "alpha", "--model", "m1", "--thinking", "high"],
          agent_session: {value: $sess}}' > "$f"
    }
    # a dead launch: a pid that is no process. The real relaunch runs `cel`
    # (here a stand-in that records its arguments and brings a launch up)
    _receipt 4194000 123
    mkdir -p "$T/root/bin"
    cat > "$T/root/bin/cel" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$DA_T/argv"
sleep 300 </dev/null >/dev/null 2>&1 &
p=$!; s="$(cat "/proc/$p/stat")"; s="${s##*) }"; set -- $s
jq --argjson p "$p" --arg s "${20}" '.pid = $p | .pid_start = $s' "$DA_F" > "$DA_F.new" && mv -f "$DA_F.new" "$DA_F"
SH
    chmod +x "$T/root/bin/cel"
    out="$(CEL_ROOT="$T/root" DA_T="$T" DA_F="$f" rex_death_restart alpha-orch 4194000 123)"
    _rex_relaunch() { : > "$T/argv"; }   # from here on nothing may launch
    assert_eq "$(cat "$T/argv")" "agent start orchestrator --product alpha --workspace alpha --model m1 --thinking high --restart" || exit 1
    new="$(jq -r .pid "$f")"
    assert_eq "$out" "$(printf 'restarted\t%s/s.jsonl\t%s\t%s' "$T" "$new" "$(_rex_pid_start "$new")")" || { kill "$new"; exit 1; }
    # running again: nothing is run
    rm -f "$T/argv"
    out="$(rex_death_restart alpha-orch "$new" "$(_rex_pid_start "$new")")"
    kill "$new" 2>/dev/null
    assert_eq "$out" "$(printf 'gone\tstill running')" || exit 1
    # the saved session is no longer its receipt's: held, and nothing is run
    _receipt 4194000 123
    printf '%s' "$T/other.jsonl" > "$T/last"
    out="$(rex_death_restart alpha-orch 4194000 123)"
    assert_contains "$out" "$(printf 'held\tthe saved session for /w/alpha/repos/alpha is %s/other.jsonl, not its receipt' "$T")" || exit 1
    # a relaunch that leaves nothing running: failed, with its last word
    printf '%s' "$T/s.jsonl" > "$T/last"
    _rex_relaunch() { echo 'cel agent start: agent inventory is unreadable'; return 1; }
    out="$(rex_death_restart alpha-orch 4194000 123)"
    assert_eq "$out" "$(printf 'failed\tcel agent start: agent inventory is unreadable')" || exit 1
    # stopped since: nothing is run
    rm -f "$f"
    _rex_relaunch() { : > "$T/argv"; }
    out="$(rex_death_restart alpha-orch 4194000 123)"
    assert_eq "$out" "$(printf 'gone\tstopped or retired since (its receipt is gone)')" || exit 1
    [ ! -e "$T/argv" ] || { echo "a relaunch ran when none should"; exit 1; }
  )
  local rc=$?
  rm -rf "$T"
  return "$rc"
}
