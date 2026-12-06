# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/inbox.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

# THE MEMORY RESTART (rust/crates/cel-steward/src/steps/mem_restart.rs), run
# as `cel steward --step mem_restart` against a fixture box. The roster is
# $SP_FX/roster.json; each agent's processes are a fixture /proc ($CEL_PROC:
# stat, status, smaps_rollup, cmdline); its native transcript a file under
# $SP_FX/sess; its terminal's screen what the fake rex prints ($SP_FX/screen,
# else an empty omp composer). The restart itself (lib/rex.sh
# rex_memory_restart) is stubbed: each call is logged to $SP_FX/restarts and
# answers $SP_FX/restart.out (default: restarted).
_mr_box() {
  sp_setup || return 1
  printf 'workspaces:\n' > "$CEL_REGISTRY"
  local ws
  for ws in alpha beta; do
    mkdir -p "$SP_FX/$ws"
    printf 'name: %s\n' "$ws" > "$SP_FX/$ws/workspace.yaml"
    printf '  %s: {path: "%s/%s"}\n' "$ws" "$SP_FX" "$ws" >> "$CEL_REGISTRY"
  done
  export CEL_PROC="$SP_FX/proc" CEL_REX_BIN="$T/bin/rex"
  mkdir -p "$CEL_PROC" "$SP_FX/sess"
  printf '[]' > "$SP_FX/agents.json"
  cat > "$T/bin/rex" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SP_FX/rex.calls"
if [ -f "$SP_FX/screen" ]; then cat "$SP_FX/screen"; else printf '%s\n' 'Done.' '────────────' '> ' '────────────' 'status line'; fi
SH
  chmod +x "$T/bin/rex"
  cat > "$SP_STUBS" <<'EOF'
cel_agent_list() { jq -c '{result: {agents: .}}' "$SP_FX/agents.json"; }
ws_orchestrator_mode() { if [ -f "$SP_FX/mode.$2" ]; then cat "$SP_FX/mode.$2"; else printf 'manual\tdefault'; fi; }
ws_name() { printf '%s' "${1##*/}"; }
rex_memory_restart() { printf '%s\n' "$1" >> "$SP_FX/restarts"; if [ -f "$SP_FX/restart.out" ]; then cat "$SP_FX/restart.out"; else printf 'restarted\t/sess/%s.jsonl\n' "$1"; fi; }
EOF
}
_mr() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step mem_restart; }

# A fixture process: <pid> <ppid> <start, in clock ticks> <PSS kB> <argv...>.
_mr_proc() {
  local pid="$1" ppid="$2" start="$3" pss="$4" u; shift 4
  u="$(id -u)"
  mkdir -p "$CEL_PROC/$pid"
  printf '%s (x) S %s 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 %s\n' "$pid" "$ppid" "$start" > "$CEL_PROC/$pid/stat"
  printf 'Name:\tx\nUid:\t%s\t%s\t%s\t%s\n' "$u" "$u" "$u" "$u" > "$CEL_PROC/$pid/status"
  printf 'Rss:\t%s kB\nPss:\t%s kB\n' "$pss" "$pss" > "$CEL_PROC/$pid/smaps_rollup"
  printf '%s\0' "$@" > "$CEL_PROC/$pid/cmdline"
}

# A transcript whose last message is <stop> (omp's stopReason), quiet an hour.
_mr_sess() { # <name> [stopReason]
  local f="$SP_FX/sess/$1.jsonl"
  printf '%s\n' '{"type":"message","message":{"role":"user"}}' \
    "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"${2:-stop}\"}}" \
    '{"type":"model_usage"}' > "$f"
  touch -d '-1 hour' "$f"
}

# A Rex agent on the roster: <name> <pid> <PSS kB> [role] [status] [ws].
_mr_agent() {
  local name="$1" pid="$2" pss="$3" role="${4:-solo}" status="${5:-idle}" ws="${6:-alpha}"
  _mr_proc "$pid" 1 100000 "$pss" /usr/bin/omp --resume x
  _mr_sess "$name"
  jq --arg n "$name" --argjson p "$pid" --arg r "$role" --arg s "$status" --arg w "$SP_FX/$ws" --arg ws "$ws" \
     --arg f "$SP_FX/sess/$name.jsonl" \
     '. + [{backend: "rex", name: $n, role: $r, agent: "omp", agent_status: $s, workspace: $w, pid: $p,
            pane_id: ("rex/session:" + $n + "/block:" + $n), rex_session: ("session:" + $n), rex_block: ("block:" + $n),
            relaunch: (if $r == "core" then ["agent", "start", "core", "--session-backend", "rex"]
                       else ["agent", "start", "orchestrator", "--product", $ws, "--workspace", $ws, "--session-backend", "rex"] end),
            agent_session: {value: $f}}]' "$SP_FX/agents.json" > "$SP_FX/agents.tmp" && mv "$SP_FX/agents.tmp" "$SP_FX/agents.json"
}

_restarts() { cat "$SP_FX/restarts" 2>/dev/null | paste -sd' ' -; }
_mail() { # <ws> <jq filter>: matching records, as a count
  [ -f "$CEL_INBOX_DIR/$1.jsonl" ] || { echo 0; return; }
  jq -s "[.[] | select($2)] | length" "$CEL_INBOX_DIR/$1.jsonl"
}

# OVER THE LIMIT AND IDLE: restarted in place, once, the owner told in a
# routine `restart` notice and the agent told it was resumed. Its helpers -
# the inbox watcher started late, an MCP server started with it - do not make
# it busy, and their memory counts toward its own. An agent under the limit
# is left alone.
test_steward_restarts_an_idle_agent_over_the_memory_limit_in_place() {
  _mr_box || { sp_teardown; return 1; }
  _mr_agent alpha-orch 4242 2200000
  _mr_proc 4243 4242 100100 500000 node /usr/bin/rea mcp
  _mr_proc 4244 4242 900000 10000 /x/bin/cel inbox watch --for alpha-orch --parent 4242
  _mr_proc 4245 4242 950000 20000 /proc/self/exe __omp_worker_js_eval_process
  _mr_agent beta-orch 5252 1500000 solo idle beta
  local out rc=0; out="$(_mr 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha-orch had grown to 2.6G of memory (PSS), over the box limit of 2.5G" || { sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "owner" and .notice == "restart" and .routine == true and .group_key == "mem-restart" and .asker == "steward"')" 1 || { sp_teardown; return 1; }
  assert_contains "$(jq -rs '.[] | select(.to == "owner") | .title' "$CEL_INBOX_DIR/alpha.jsonl")" "alpha-orch was restarted to free memory" || { sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "alpha-orch" and .kind == "status" and (.message | contains("resumed in your saved session"))')" 1 || { sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "root"')" 0 || { sp_teardown; return 1; }
  assert_eq "$(_mail beta '.to == "owner"')" 0 || { sp_teardown; return 1; }
  # its composer was read through rex, in its own terminal
  assert_contains "$(cat "$SP_FX/rex.calls")" "capture -s session:alpha-orch -b block:alpha-orch" || { sp_teardown; return 1; }
  sp_teardown
}

# NEVER MID-TURN, NOR WITH ANYTHING IN FLIGHT: the receipt's own word
# (working), a transcript that ends in a tool call, a session written a
# moment ago (a background subagent reporting beside it, while the receipt
# reads idle), a process started under the runtime that is none of its
# helpers - even under an early wrapper, whose own early start hides nothing
# below it - and a composer holding a draft each keep the restart waiting.
test_steward_never_restarts_a_busy_agent_for_memory() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent a-working 4301 3000000 solo working
  _mr_agent a-tool 4302 3000000
  _mr_sess a-tool toolUse
  _mr_agent a-subagent 4303 3000000
  mkdir -p "$SP_FX/sess/a-subagent"; : > "$SP_FX/sess/a-subagent/Helper.jsonl"
  _mr_agent a-job 4304 3000000
  _mr_proc 4305 4304 900000 1000 bash -c 'cargo test'
  _mr_agent a-wrapped 4307 3000000
  _mr_proc 4308 4307 100100 1000 bash -l
  _mr_proc 4309 4308 900000 1000 cargo build --release
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "a-working is at 2.9G of memory (limit 2.5G) - its restart waits until it is idle: it is working" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "a-tool is at 2.9G of memory (limit 2.5G) - its restart waits until it is idle: its transcript ends inside a turn" || { sp_teardown; return 1; }
  assert_contains "$out" "a-subagent is at 2.9G of memory (limit 2.5G) - its restart waits until it is idle: its session was written" || { sp_teardown; return 1; }
  assert_contains "$out" "a-job is at 2.9G of memory (limit 2.5G) - its restart waits until it is idle: process 4305 (bash -c cargo test) runs under it" || { sp_teardown; return 1; }
  assert_contains "$out" "a-wrapped is at 2.9G of memory (limit 2.5G) - its restart waits until it is idle: process 4309 (cargo build --release) runs under it" || { echo "$out"; sp_teardown; return 1; }
  # a draft in the composer: the owner's typing is never lost
  printf '[]' > "$SP_FX/agents.json"
  _mr_agent a-draft 4306 3000000
  printf '%s\n' 'Done.' '────────────' '> half a thought' '────────────' > "$SP_FX/screen"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "its composer may hold a draft" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha 'true')" 0 || { sp_teardown; return 1; }
  sp_teardown
}

# NEVER CORE, AN AGENT WITH NO RELAUNCH LINE (a reviewer) OR ONE NAMING NO
# PRODUCT (only core's lacks one, so it cannot be proven product-scoped), AN
# AGENT WHOSE RETIREMENT HAS BEGUN (the owner is stopping it), NOR A PRODUCT
# THIS BOX'S OWNER SWITCHED OFF (workspace.local.yaml manual, or none) - and
# nothing at all with memory.restart: false in the box config.
test_steward_never_restarts_core_or_a_switched_off_agent_for_memory() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent core 4401 3000000 core
  _mr_agent alpha-orch 4402 3000000
  printf 'manual\tworkspace.local.yaml' > "$SP_FX/mode.alpha"
  _mr_agent beta-orch 4403 3000000 solo idle beta
  printf 'none\tproduct' > "$SP_FX/mode.beta"
  _mr_agent alpha-pr-7-review 4404 3000000 reviewer
  jq '(.[] | select(.role == "reviewer")) |= del(.relaunch)' "$SP_FX/agents.json" > "$SP_FX/a.tmp" && mv "$SP_FX/a.tmp" "$SP_FX/agents.json"
  _mr_agent gamma-orch 4405 3000000
  jq '(.[] | select(.name == "gamma-orch") | .relaunch) |= ["agent", "start", "solo", "--workspace", "alpha", "--session-backend", "rex"]' \
    "$SP_FX/agents.json" > "$SP_FX/a.tmp" && mv "$SP_FX/a.tmp" "$SP_FX/agents.json"
  _mr_agent delta-orch 4406 3000000 solo idle beta
  mkdir -p "$CEL_REX_STATE/retirements"; : > "$CEL_REX_STATE/retirements/delta-orch-4406-100000-1.json"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "" || { echo "$out"; sp_teardown; return 1; }
  # the same agent, its product back on: restarted - unless the box says no
  rm -f "$SP_FX/mode.alpha"
  printf 'memory:\n  restart: false\n' > "$CEL_CONFIG_FILE"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "" || { echo "$out"; sp_teardown; return 1; }
  printf 'memory:\n  restart: true\n' > "$CEL_CONFIG_FILE"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  sp_teardown
}

# MANUAL MEANS NOT AUTO-STARTED, NOT DO-NOT-TOUCH (the orchestrator's ruling):
# a running agent of a product committed as manual is restarted - an
# in-place restart keeps it running; the owner's local off switch (manual in
# workspace.local.yaml) is the one manual that keeps it from its restart.
test_steward_restarts_a_running_manual_agent_but_not_one_switched_off_locally() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent alpha-orch 4701 3000000
  printf 'manual\tproduct' > "$SP_FX/mode.alpha"
  _mr_agent beta-orch 4702 3000000 solo idle beta
  printf 'manual\tworkspace.local.yaml' > "$SP_FX/mode.beta"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "owner" and .notice == "restart"')" 1 || { sp_teardown; return 1; }
  assert_eq "$(_mail beta 'true')" 0 || { sp_teardown; return 1; }
  sp_teardown
}

# A RESTART THAT CANNOT BE COUNTED DOES NOT RUN: with the steward's state
# unwritable, the window could not hold it back, and it would run every tick.
test_steward_skips_a_memory_restart_it_cannot_record() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent alpha-orch 4801 3000000
  : > "$SP_FX/not-a-dir"
  out="$(CEL_STEWARD_STATE="$SP_FX/not-a-dir/state" _mr 2>&1)"
  assert_eq "$(_restarts)" "" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha-orch is at 2.9G of memory (limit 2.5G) - not restarting it: the steward's state ($SP_FX/not-a-dir/state) cannot be written" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha 'true')" 0 || { sp_teardown; return 1; }
  sp_teardown
}

# ONE RESTART PER AGENT PER WINDOW (memory.restart_every_hours, default 12):
# an agent that grows straight back is not restarted again until the window
# has passed. The box's limit is its own (memory.restart_mb).
test_steward_restarts_an_agent_for_memory_at_most_once_per_window() {
  _mr_box || { sp_teardown; return 1; }
  local out
  printf 'memory:\n  restart_mb: 4096\n  restart_every_hours: 2\n' > "$CEL_CONFIG_FILE"
  _mr_agent alpha-orch 4501 4000000
  _mr >/dev/null 2>&1
  assert_eq "$(_restarts)" "" || { sp_teardown; return 1; }   # 3.8G is under a 4.0G limit
  _mr_proc 4501 1 100000 4500000 /usr/bin/omp
  _mr >/dev/null 2>&1
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha-orch is at 4.3G of memory (limit 4.0G) - it was restarted for memory 0h ago, and is not again within 2h" || { echo "$out"; sp_teardown; return 1; }
  # the window passed: once more
  sed -i -E "s/^(mem-restart-alpha-orch) [0-9]+/\1 $(( $(date +%s) - 7300 ))/" "$CEL_STEWARD_STATE"
  _mr >/dev/null 2>&1
  assert_eq "$(_restarts)" "alpha-orch alpha-orch" || { sp_teardown; return 1; }
  sp_teardown
}

# A RESTART THAT FAILED IS ROOT'S: a blocker when nothing of the agent runs,
# an escalation when it was refused and the agent still runs untouched - with
# the line that does it by hand; the owner gets no notice, and the attempt
# still counts toward the window, so it is not retried every tick.
test_steward_escalates_a_failed_memory_restart_to_root() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent alpha-orch 4601 3000000
  printf 'failed\tit started, then exited within 15s\n' > "$SP_FX/restart.out"
  out="$(_mr 2>&1)"
  assert_eq "$(_mail alpha '.to == "root" and .kind == "blocked" and .fp == "mem-restart-alpha-orch"')" 1 || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$(jq -rs '.[] | select(.to == "root") | .message' "$CEL_INBOX_DIR/alpha.jsonl")" \
    "its in-place restart failed: it started, then exited within 15s. Nothing of it is running now. The steward will not try again for 12h; by hand: cel agent start orchestrator --product alpha --workspace alpha --session-backend rex --restart" || { sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "owner" or .to == "alpha-orch"')" 0 || { sp_teardown; return 1; }
  _mr >/dev/null 2>&1
  assert_eq "$(_restarts)" "alpha-orch" || { sp_teardown; return 1; }
  # refused: it still runs, so root is told, not blocked
  _mr_agent beta-orch 4602 3000000 solo idle beta
  printf 'refused\tcel agent start orchestrator --restart: beta-orch is working\n' > "$SP_FX/restart.out"
  _mr >/dev/null 2>&1
  assert_eq "$(_mail beta '.to == "root" and .kind == "escalation" and (.message | contains("It was not stopped and still runs"))')" 1 || { sp_teardown; return 1; }
  sp_teardown
}

# lib/rex.sh rex_memory_restart: the agent's own recorded line with
# `--restart --pane <its terminal>`, and what became of it - restarted (a new
# live runtime under the receipt), refused (the old one still runs; or its
# receipt names no terminal, so nothing is run), failed (nothing runs) or
# gone (stopped since: nothing is run).
test_rex_memory_restart_runs_the_recorded_line_in_place() {
  local T; T="$(mktemp -d)"
  (
    export CEL_REX_STATE="$T/rex" CEL_REX_RESUME_SETTLE_SECS=0
    mkdir -p "$CEL_REX_STATE"
    source "$CEL_ROOT/lib/rex.sh"
    _receipt() { # <pid> [pane]: a live receipt for that process
      jq -n --argjson p "$1" --arg s "$(_rex_pid_start "$1")" --arg f "$T/s.jsonl" --arg pane "${2-rex/session:1/block:1}" \
        '{name: "alpha-orch", pid: $p, pid_start: $s, agent: "omp", workspace: "/w/alpha", pane_id: $pane,
          relaunch: ["run", "orchestrator", "--product", "alpha", "--workspace", "alpha"], agent_session: {value: $f}}' \
        > "$CEL_REX_STATE/alpha-orch.json"
    }
    # not our children: a killed runtime is reaped at once, not left a zombie
    _spawn() { sh -c 'sleep 300 </dev/null >/dev/null 2>&1 & echo $!'; }
    old="$(_spawn)"
    _receipt "$old"
    # restarted: the line ran with --restart --pane, and a new runtime is live
    _rex_relaunch() { printf '%s\n' "$*" > "$T/argv"; _receipt "$(_spawn)"; }
    out="$(rex_memory_restart alpha-orch)"
    assert_eq "$(cat "$T/argv")" "$CEL_REX_STATE/alpha-orch.json --restart --pane rex/session:1/block:1" || exit 1
    assert_eq "$out" "$(printf 'restarted\t%s/s.jsonl' "$T")" || exit 1
    kill "$(jq -r .pid "$CEL_REX_STATE/alpha-orch.json")" 2>/dev/null
    # refused: the old runtime is untouched
    _receipt "$old"
    _rex_relaunch() { echo 'cel agent start orchestrator --restart: alpha-orch is working - pass --force'; return 1; }
    out="$(rex_memory_restart alpha-orch)"
    assert_eq "$out" "$(printf 'refused\tcel agent start orchestrator --restart: alpha-orch is working - pass --force')" || exit 1
    # no terminal on the receipt: refused before anything runs - never a bare --pane
    _receipt "$old" ""
    _rex_relaunch() { : > "$T/ran"; }
    out="$(rex_memory_restart alpha-orch)"
    assert_eq "$out" "$(printf 'refused\tits receipt names no Rex terminal (pane_id), so it cannot be restarted in place')" || exit 1
    [ ! -e "$T/ran" ] || { echo "the relaunch ran with no pane"; exit 1; }
    _receipt "$old"
    # failed: the old one was stopped and nothing came back
    _rex_relaunch() { kill "$old"; sleep 0.3; echo 'its relaunch failed during startup'; return 1; }
    out="$(rex_memory_restart alpha-orch)"
    assert_eq "$out" "$(printf 'failed\tits relaunch failed during startup')" || exit 1
    # gone: its runtime stopped since the steward looked - nothing runs
    _rex_relaunch() { : > "$T/ran"; }
    out="$(rex_memory_restart alpha-orch)"
    assert_eq "$out" "$(printf 'gone\tit was stopped since (no live receipt)')" || exit 1
    [ ! -e "$T/ran" ] || { echo "the relaunch ran for a stopped agent"; exit 1; }
  )
  local rc=$?
  rm -rf "$T"
  return "$rc"
}
