# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

# THE MEMORY RESTART (rust/crates/cel-steward/src/steps/mem_restart.rs), run
# as `cel steward --step mem_restart` against a fixture box. The roster is
# $SP_FX/roster.json; each agent's processes are a fixture /proc ($CEL_PROC:
# stat, status, smaps_rollup, cmdline); its native transcript a file under
# $SP_FX/sess; its terminal's screen what the fake rex prints ($SP_FX/screen,
# else an empty omp composer). The restart itself (lib/rex.sh
# rex_memory_restart) is stubbed: each call is logged to $SP_FX/restarts (its
# arguments: `<name>`, or `<name> fresh`) and answers $SP_FX/restart.out
# (default: restarted); with $SP_FX/freeze-state present it leaves the
# steward's state unwritable behind it. A runtime's age is read from
# $CEL_PROC/uptime, when a test writes one.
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
rex_memory_restart() { printf '%s\n' "$*" >> "$SP_FX/restarts"; [ ! -f "$SP_FX/freeze-state" ] || chmod a-w "${CEL_STEWARD_STATE%/*}"; if [ -f "$SP_FX/restart.out" ]; then cat "$SP_FX/restart.out"; else printf 'restarted\t/sess/%s.jsonl\n' "$1"; fi; }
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

# THE HARD CEILING (memory.ceiling_mb, default twice the limit): an agent
# over it that stays busy is never killed or restarted mid-turn; it is ASKED,
# once, to write a handoff to its own folder and stop at its turn's end, and
# root is told once - who, its memory, the limit, the ceiling, that it was
# asked. Ticks after say nothing more, and the restart window (it was
# restarted for memory an hour ago) does not hold the ask back. A busy agent
# over the limit but under the ceiling waits for its idle restart, as before.
_mr_set() { # <name> <jq update>: one roster row changed
  jq --arg n "$1" "(.[] | select(.name == \$n)) |= ($2)" "$SP_FX/agents.json" > "$SP_FX/a.tmp" && mv "$SP_FX/a.tmp" "$SP_FX/agents.json"
}
test_steward_asks_a_busy_agent_over_the_memory_ceiling_to_hand_off_once() {
  _mr_box || { sp_teardown; return 1; }
  local out handoff="$SP_FX/alpha/.cel/products/alpha/orchestrator/handoff.md"
  _mr_agent alpha-orch 4901 5767168 solo working
  printf 'mem-restart-alpha-orch %s\n' "$(( $(date +%s) - 3600 ))" > "$CEL_STEWARD_STATE"
  _mr_agent beta-orch 4902 3500000 solo working beta
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "alpha-orch" and .kind == "status" and .fp == "mem-ceiling-alpha-orch"')" 1 || { echo "$out"; sp_teardown; return 1; }
  local ask; ask="$(jq -rs '.[] | select(.to == "alpha-orch") | .message' "$CEL_INBOX_DIR/alpha.jsonl")"
  assert_contains "$ask" "you have grown to 5.5G of memory (PSS), over this box's hard ceiling of 5.0G (memory.ceiling_mb)" || { sp_teardown; return 1; }
  assert_contains "$ask" "finish the step in hand; write a handoff to $handoff" || { sp_teardown; return 1; }
  assert_contains "$ask" "start nothing new; then end your turn and stay stopped" || { sp_teardown; return 1; }
  assert_contains "$ask" "the steward restarts you in place, in your own Rex window and your saved session" || { sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "root" and .fp == "mem-ceiling-alpha-orch"')" 1 || { sp_teardown; return 1; }
  local root; root="$(jq -rs '.[] | select(.to == "root") | .message' "$CEL_INBOX_DIR/alpha.jsonl")"
  assert_contains "$root" "alpha-orch has grown to 5.5G of memory (PSS), over this box's hard ceiling of 5.0G (memory.ceiling_mb). Its restart limit is 2.5G (memory.restart_mb)" || { sp_teardown; return 1; }
  assert_contains "$root" "It has been asked, once, to finish the step in hand, write a handoff to $handoff and stop at the end of its turn" || { sp_teardown; return 1; }
  assert_contains "$root" "Nothing is killed" || { sp_teardown; return 1; }
  # under the ceiling: as before, waiting for its idle restart, nobody told
  assert_contains "$out" "beta-orch is at 3.3G of memory (limit 2.5G) - its restart waits until it is idle: it is working" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail beta 'true')" 0 || { sp_teardown; return 1; }
  # the second and third ticks: nothing more, still no restart
  _mr >/dev/null 2>&1
  out="$(_mr 2>&1)"
  assert_eq "$(_mail alpha 'true')" 2 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_restarts)" "" || { sp_teardown; return 1; }
  assert_contains "$out" "alpha-orch is at 5.5G of memory (limit 2.5G) - its restart waits until it is idle: it is working; it was asked to hand off and stop" || { echo "$out"; sp_teardown; return 1; }
  sp_teardown
}

# ONCE IT STOPS, IT IS RESTARTED IN PLACE IN ITS SAVED SESSION - the window
# does not hold it back, since it stopped for this - with the owner's routine
# restart notice; the agent is told once its new runtime has settled (this
# fixture's /proc has no uptime, so on the next tick), its memory saying the
# session gave it back, and pointed at its handoff. The episode is then
# over: a later climb over the ceiling asks again.
test_steward_restarts_an_asked_agent_in_its_session_once_it_stops() {
  _mr_box || { sp_teardown; return 1; }
  local out handoff="$SP_FX/alpha/.cel/products/alpha/orchestrator/handoff.md"
  _mr_agent alpha-orch 4911 5767168 solo working
  printf 'mem-restart-alpha-orch %s\n' "$(( $(date +%s) - 3600 ))" > "$CEL_STEWARD_STATE"
  _mr >/dev/null 2>&1
  _mr_set alpha-orch '.agent_status = "idle"'
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "owner" and .notice == "restart" and .routine == true and .group_key == "mem-restart"')" 1 || { sp_teardown; return 1; }
  assert_contains "$(jq -rs '.[] | select(.to == "owner") | .happened // .message' "$CEL_INBOX_DIR/alpha.jsonl")" "so it was asked to write a handoff and stop at the end of its turn. It stopped, and was restarted in place, in its own Rex window and its saved session (/sess/alpha-orch.jsonl)" || { echo "$out"; sp_teardown; return 1; }
  # told next tick, not yet
  assert_eq "$(_mail alpha '.to == "alpha-orch" and (.message | contains("you were restarted"))')" 0 || { sp_teardown; return 1; }
  # the next tick: its session gave the memory back
  _mr_proc 4911 1 100000 1000000 /usr/bin/omp --resume x
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "alpha-orch" and (.message | contains("you were restarted in place, in your own Rex window and your saved session, to free memory"))')" 1 || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$(jq -rs '.[] | select(.to == "alpha-orch") | .message' "$CEL_INBOX_DIR/alpha.jsonl")" "and are at 976M now. Read your handoff at $handoff if you wrote one" || { sp_teardown; return 1; }
  _mr >/dev/null 2>&1
  assert_eq "$(_mail alpha '.to == "alpha-orch"')" 2 || { sp_teardown; return 1; }
  # a new episode: over the ceiling and busy again, asked again
  _mr_proc 4911 1 100000 5767168 /usr/bin/omp --resume x
  _mr_set alpha-orch '.agent_status = "working"'
  _mr >/dev/null 2>&1
  assert_eq "$(jq -s '[.[] | select(.to == "alpha-orch" and (.message | contains("write a handoff to")))] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 2 || { sp_teardown; return 1; }
  sp_teardown
}

# STILL OVER THE LIMIT STRAIGHT AFTER ITS RESTART IN ITS SESSION: the next
# restart, once it is idle, is fresh, from the handoff it wrote since it was
# asked - the owner told, the agent pointed at the handoff. With no handoff
# written since the ask (an old one does not count) it is not restarted
# again: it is told so, and left to the window.
test_steward_restarts_an_asked_agent_fresh_from_its_handoff_when_its_session_holds_the_memory() {
  _mr_box || { sp_teardown; return 1; }
  local out a_off="$SP_FX/alpha/.cel/products/alpha/orchestrator/handoff.md" b_off="$SP_FX/beta/.cel/products/beta/orchestrator/handoff.md"
  _mr_agent alpha-orch 4921 5767168 solo working
  _mr_agent beta-orch 4922 5767168 solo working beta
  mkdir -p "${b_off%/*}"; echo 'an old handoff' > "$b_off"; touch -d '-1 hour' "$b_off"
  _mr >/dev/null 2>&1
  mkdir -p "${a_off%/*}"; echo 'open: widget#5, waits on its review' > "$a_off"
  _mr_set alpha-orch '.agent_status = "idle"'
  _mr_set beta-orch '.agent_status = "idle"'
  _mr >/dev/null 2>&1
  assert_eq "$(_restarts)" "alpha-orch beta-orch" || { sp_teardown; return 1; }
  # the next tick: both still over the limit
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch beta-orch alpha-orch fresh" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha-orch was restarted again to free memory: its saved session alone was still at 5.5G right after its restart in place" || { echo "$out"; sp_teardown; return 1; }
  local told; told="$(jq -rs '.[] | select(.to == "alpha-orch" and (.message | contains("restarted fresh"))) | .message' "$CEL_INBOX_DIR/alpha.jsonl")"
  assert_contains "$told" "This is a new session - your earlier conversation is not in it. Read your handoff at $a_off first" || { sp_teardown; return 1; }
  assert_contains "$(jq -rs '[.[] | select(.to == "owner") | .happened // .message] | join("\n")' "$CEL_INBOX_DIR/alpha.jsonl")" "so it was restarted fresh, in its own Rex window, and pointed at the handoff it wrote ($a_off)" || { sp_teardown; return 1; }
  # no handoff since the ask: not restarted again, told so
  assert_contains "$out" "beta-orch's saved session did not give the memory back (5.5G, limit 2.5G), and it wrote no handoff to $b_off since it was asked" || { sp_teardown; return 1; }
  assert_eq "$(_mail beta '.to == "beta-orch" and (.message | contains("there is no handoff from you"))')" 1 || { sp_teardown; return 1; }
  # and that was the end of both episodes
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch beta-orch alpha-orch fresh" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "beta-orch is at 5.5G of memory (limit 2.5G) - it was restarted for memory 0h ago" || { echo "$out"; sp_teardown; return 1; }
  sp_teardown
}

# A RUNTIME JUST RESUMED IN ITS SAVED SESSION IS NOT JUDGED until it has run
# five minutes: it may still be loading its transcript, and read small. Until
# then nothing is done - its episode kept, nobody told, no fresh restart;
# after, under the limit ends the episode and the agent is told, and over it
# the fresh restart from its handoff follows.
_mr_resumed() { # <name> <new pid> <PSS kB>: its runtime since its restart, started 2000s after boot
  _mr_proc "$2" 1 200000 "$3" /usr/bin/omp --resume x
  _mr_set "$1" ".pid = $2"
}
test_steward_judges_a_resumed_agent_only_once_its_new_runtime_has_settled() {
  _mr_box || { sp_teardown; return 1; }
  local out b_off="$SP_FX/beta/.cel/products/beta/orchestrator/handoff.md"
  _mr_agent alpha-orch 4951 5767168 solo working
  _mr_agent beta-orch 4952 5767168 solo working beta
  _mr >/dev/null 2>&1
  mkdir -p "${b_off%/*}"; echo 'open: gadget#7, waits on its review' > "$b_off"
  _mr_set alpha-orch '.agent_status = "idle"'
  _mr_set beta-orch '.agent_status = "idle"'
  _mr >/dev/null 2>&1
  assert_eq "$(_restarts)" "alpha-orch beta-orch" || { sp_teardown; return 1; }
  # a minute after: alpha reads small while it loads, beta still big - neither judged
  _mr_resumed alpha-orch 5951 1000000
  _mr_resumed beta-orch 5952 5767168
  printf '2060.00 1000.00\n' > "$CEL_PROC/uptime"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch beta-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "alpha-orch" and (.message | contains("you were restarted"))')" 0 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail beta '.to == "beta-orch" and (.message | contains("you were restarted"))')" 0 || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha-orch was restarted in its saved session 60s ago: its memory (976M) is judged once it has run 300s" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(grep -c '^mem-ceiling-alpha-orch resumed ' "$CEL_STEWARD_STATE")" 1 || { sp_teardown; return 1; }
  # settled: alpha's episode ends and it is told; beta is restarted fresh from its handoff
  printf '2400.00 1000.00\n' > "$CEL_PROC/uptime"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch beta-orch beta-orch fresh" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "alpha-orch" and (.message | contains("and are at 976M now"))')" 1 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(grep -c '^mem-ceiling-alpha-orch ' "$CEL_STEWARD_STATE")" 0 || { sp_teardown; return 1; }
  assert_contains "$out" "beta-orch was restarted again to free memory: its saved session alone was still at 5.5G" || { echo "$out"; sp_teardown; return 1; }
  sp_teardown
}

# A REFUSED IN-PLACE RESTART KEEPS THE ASK: root hears of the refusal, and the
# restart is tried again the next time the agent is idle - the agent is not
# asked again, root not told of the ceiling again, and the refused attempt
# does not hold the retry back to the window.
test_steward_retries_a_refused_restart_of_an_asked_agent_without_asking_again() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent alpha-orch 4961 5767168 solo working
  printf 'mem-restart-alpha-orch %s\n' "$(( $(date +%s) - 3600 ))" > "$CEL_STEWARD_STATE"
  _mr >/dev/null 2>&1
  # idle, but working again by the time its restart acts: refused
  _mr_set alpha-orch '.agent_status = "idle"'
  printf 'refused\tcel agent start orchestrator --restart: alpha-orch is working\n' > "$SP_FX/restart.out"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "root" and .kind == "escalation" and .fp == "mem-restart-alpha-orch"')" 1 || { echo "$out"; sp_teardown; return 1; }
  # working again: no second ask, no second word to root of the ceiling (a
  # second would roll up into the first item, so the messages are counted)
  _mr_set alpha-orch '.agent_status = "working"'
  out="$(_mr 2>&1)"
  assert_eq "$(_mail alpha '.to == "alpha-orch" and (.message | contains("write a handoff to"))')" 1 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "root" and (.message | contains("It has been asked, once"))')" 1 || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha-orch is at 5.5G of memory (limit 2.5G) - its restart waits until it is idle: it is working; it was asked to hand off and stop" || { echo "$out"; sp_teardown; return 1; }
  # idle again, its refused attempt 16 minutes ago: restarted in its saved
  # session, the window not holding it back
  _mr_tried alpha-orch 960
  _mr_set alpha-orch '.agent_status = "idle"'
  rm -f "$SP_FX/restart.out"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "owner" and .notice == "restart" and .group_key == "mem-restart"')" 1 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(grep -c '^mem-ceiling-alpha-orch resumed ' "$CEL_STEWARD_STATE")" 1 || { sp_teardown; return 1; }
  # what root heard of the refusal: that it is tried again, not held for the window
  assert_contains "$(jq -rs '.[] | select(.fp == "mem-restart-alpha-orch") | .message' "$CEL_INBOX_DIR/alpha.jsonl")" \
    "It was not stopped and still runs. It was asked to stop for this restart, so the steward tries again the next time it finds it idle, once 15 minutes have passed; by hand: cel agent start orchestrator --product alpha --workspace alpha --session-backend rex --restart" || { sp_teardown; return 1; }
  sp_teardown
}

# A REFUSAL THAT PERSISTS IS NOT RETRIED EVERY TICK: after a refused restart
# of an asked agent the next attempt waits until 15 minutes have passed since
# it (recorded in its episode), however often the agent reads idle - no
# attempt and no word to root in between, and no second ask.
_mr_tried() { # <name> <seconds ago>: its last refused or failed restart
  local f="$CEL_STEWARD_STATE"
  awk -v k="mem-ceiling-$1" -v t="$(( $(date +%s) - $2 ))" '$1 == k && $2 == "asked" { $5 = t } { print }' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}
test_steward_waits_before_retrying_a_refused_restart_of_an_asked_agent() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent alpha-orch 4971 5767168 solo working
  printf 'mem-restart-alpha-orch %s\n' "$(( $(date +%s) - 3600 ))" > "$CEL_STEWARD_STATE"
  _mr >/dev/null 2>&1
  _mr_set alpha-orch '.agent_status = "idle"'
  printf 'refused\tits receipt names no Rex terminal (pane_id), so it cannot be restarted in place\n' > "$SP_FX/restart.out"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  # idle 5 minutes later: no attempt, nothing more to root
  _mr_tried alpha-orch 300
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  # the attempt is backdated 300s, then the steward reads the clock: a second can pass in between
  [[ "$out" =~ "alpha-orch is at 5.5G of memory (limit 2.5G) - its restart was refused or failed "30[0-2]"s ago, and is tried again once 900s have passed" ]] || { echo "no 'refused or failed 300-302s ago' line in: $out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "root" and .fp == "mem-restart-alpha-orch"')" 1 || { echo "$out"; sp_teardown; return 1; }
  # 16 minutes later: tried again, and once it works the agent is resumed
  _mr_tried alpha-orch 960
  rm -f "$SP_FX/restart.out"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "alpha-orch alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(grep -c '^mem-ceiling-alpha-orch resumed ' "$CEL_STEWARD_STATE")" 1 || { sp_teardown; return 1; }
  # never a second ask
  assert_eq "$(_mail alpha '.to == "alpha-orch" and (.message | contains("write a handoff to"))')" 1 || { echo "$out"; sp_teardown; return 1; }
  sp_teardown
}

# A RESTART WHOSE FOLLOW-UP CANNOT BE RECORDED (the steward's state could not
# be written for a moment, as it ran) is said so on the steward's output, the
# agent told at once, and the agent held to the window like any other: idle
# and still over the limit, it is not restarted again each time it goes idle.
_mr_thaw() { chmod u+w "${CEL_STEWARD_STATE%/*}"; rm -f "$SP_FX/freeze-state"; }
test_steward_holds_an_asked_agent_to_the_window_when_its_restart_cannot_be_followed_up() {
  _mr_box || { sp_teardown; return 1; }
  local out said
  _mr_agent alpha-orch 4971 5767168 solo working
  _mr >/dev/null 2>&1
  _mr_set alpha-orch '.agent_status = "idle"'
  : > "$SP_FX/freeze-state"
  said="$(_mr 2>&1)"
  _mr_thaw
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$said"; sp_teardown; return 1; }
  # the state writable again: idle and over the limit, held to the window
  out="$(_mr 2>&1)"
  _mr_thaw
  assert_eq "$(_restarts)" "alpha-orch" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "alpha-orch is at 5.5G of memory (limit 2.5G) - it was restarted for memory 0h ago, and is not again within 12h" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$said" "alpha-orch was restarted in place, but the steward's state ($CEL_STEWARD_STATE) cannot be written to follow it up: it is told now" || { echo "$said"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "alpha-orch" and (.message | contains("you were restarted in place, in your own Rex window and your saved session"))')" 1 || { sp_teardown; return 1; }
  sp_teardown
}

# AN ASKED AGENT ALWAYS HEARS HOW IT ENDED. It stopped because it was asked to: when its memory falls back under the limit there
# is no restart, and it is told so, with its memory now and its handoff, and told to carry on; root, who heard of the ask,
# hears it is over. Once each. (2026-12-24: the steward said it on its own output alone, and the agent sat stopped an hour.)
_mr_told() { _mail "${2:-alpha}" ".to == \"$1\" and (.message | contains(\"${3:-no restart is coming}\"))"; }
test_steward_tells_an_asked_agent_back_under_the_limit_to_carry_on() {
  _mr_box || { sp_teardown; return 1; }
  local out msg handoff="$SP_FX/alpha/.cel/products/alpha/orchestrator/handoff.md"
  _mr_agent alpha-orch 4981 5767168 solo working
  _mr >/dev/null 2>&1
  _mr_set alpha-orch '.agent_status = "idle"'
  # its processes cannot be read for a moment: no reading, so nothing is over
  mv "$CEL_PROC/4981" "$CEL_PROC/gone"; _mr >/dev/null 2>&1; mv "$CEL_PROC/gone" "$CEL_PROC/4981"
  assert_eq "$(_mr_told alpha-orch)" 0 || { sp_teardown; return 1; }
  _mr_proc 4981 1 100000 1800000 /usr/bin/omp --resume x
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mr_told alpha-orch)" 1 || { echo "$out"; sp_teardown; return 1; }
  msg="$(jq -rs '[.[] | select(.to == "alpha-orch")] | last | .message' "$CEL_INBOX_DIR/alpha.jsonl")"
  assert_contains "$msg" "you are at 1.7G now, under the restart limit of 2.5G (memory.restart_mb). Carry on from where you stopped" || { sp_teardown; return 1; }
  assert_contains "$msg" "your handoff is at $handoff if you wrote one" || { sp_teardown; return 1; }
  assert_contains "$(jq -rs '[.[] | select(.to == "root")] | last | .message' "$CEL_INBOX_DIR/alpha.jsonl")" \
    "alpha-orch is not restarted after all. It was asked to hand off and stop at 5.5G of memory; it is at 1.7G now" || { echo "$out"; sp_teardown; return 1; }
  _mr >/dev/null 2>&1
  assert_eq "$(_mr_told alpha-orch)" 1 || { sp_teardown; return 1; }
  assert_eq "$(grep -cE '^mem-(ceiling|idle)-alpha-orch ' "$CEL_STEWARD_STATE")" 0 || { cat "$CEL_STEWARD_STATE"; sp_teardown; return 1; }
  sp_teardown
}

# A MESSAGE THAT CANNOT BE SENT KEEPS THE EPISODE: tried again next tick, and sent once. The same for the word that it was
# restarted, and for root, who alone is mailed when the agent has already been told.
_mr_mailbox() { # <ws> closed|open: its mailbox cannot be written, or can again
  local d="$CEL_INBOX_DIR" w=a-w; [ "$2" = closed ] || w=u+w
  [ "$2" = closed ] || chmod u+w "$d"
  find "$d" -name "$1*" -exec chmod "$w" {} +
  [ "$2" = open ] || chmod a-w "$d"
}
test_steward_tells_an_asked_agent_again_when_the_message_could_not_be_sent() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent alpha-orch 4982 5767168 solo working
  _mr >/dev/null 2>&1
  _mr_set alpha-orch '.agent_status = "idle"'
  _mr_proc 4982 1 100000 1800000 /usr/bin/omp --resume x
  _mr_mailbox alpha closed; out="$(_mr 2>&1)"; _mr_mailbox alpha open
  assert_eq "$(_mr_told alpha-orch)" 0 || { echo "the mailbox was not closed: $out"; sp_teardown; return 1; }
  assert_contains "$out" "could not be mailed to it in alpha: it is told next tick" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(grep -c '^mem-ceiling-alpha-orch asked ' "$CEL_STEWARD_STATE")" 1 || { sp_teardown; return 1; }
  out="$(_mr 2>&1)"; _mr >/dev/null 2>&1
  assert_eq "$(_mr_told alpha-orch)" 1 || { echo "$out"; sp_teardown; return 1; }
  # told already, root not yet
  printf 'mem-ceiling-alpha-orch over 5632 under\n' > "$CEL_STEWARD_STATE"
  local n; n="$(jq -s '[.[] | select(.to == "root" and (.message | contains("is not restarted after all")))] | length' "$CEL_INBOX_DIR/alpha.jsonl")"
  jq -c 'select(.to != "root")' "$CEL_INBOX_DIR/alpha.jsonl" > "$T/box" && cat "$T/box" > "$CEL_INBOX_DIR/alpha.jsonl"
  _mr >/dev/null 2>&1; _mr >/dev/null 2>&1
  assert_eq "$n $(_mr_told alpha-orch) $(_mr_told root alpha 'is not restarted after all')" "1 1 1" || { sp_teardown; return 1; }
  # restarted in its session, and that word could not be mailed
  printf 'mem-ceiling-alpha-orch resumed 1000 5632\n' > "$CEL_STEWARD_STATE"
  _mr_mailbox alpha closed; _mr >/dev/null 2>&1; _mr_mailbox alpha open
  assert_eq "$(_mr_told alpha-orch alpha 'you were restarted in place')" 0 || { sp_teardown; return 1; }
  _mr >/dev/null 2>&1; _mr >/dev/null 2>&1
  assert_eq "$(_mr_told alpha-orch alpha 'you were restarted in place')" 1 || { sp_teardown; return 1; }
  sp_teardown
}

# ITS FRESH RESTART REFUSED (the agent still runs, in its resumed session): it is told that no more is coming, and to carry on.
# A word that cannot be mailed is owed, and sent next tick with no second restart; the same after a fresh restart that worked.
test_steward_tells_an_asked_agent_whose_fresh_restart_was_refused_to_carry_on() {
  _mr_box || { sp_teardown; return 1; }
  local out off="$SP_FX/alpha/.cel/products/alpha/orchestrator/handoff.md" said='a fresh restart from your handoff was refused'
  _mr_agent alpha-orch 4988 5767168 solo idle
  mkdir -p "${off%/*}"; echo 'open: widget#5' > "$off"
  printf 'mem-ceiling-alpha-orch resumed 1000 5632\n' > "$CEL_STEWARD_STATE"
  printf 'refused\tits receipt names no Rex terminal\n' > "$SP_FX/restart.out"
  _mr_mailbox alpha closed; out="$(_mr 2>&1)"; _mr_mailbox alpha open
  assert_eq "$(_restarts) $(_mr_told alpha-orch alpha "$said")" "alpha-orch fresh 0" || { echo "$out"; sp_teardown; return 1; }
  out="$(_mr 2>&1)"; _mr >/dev/null 2>&1
  assert_eq "$(_restarts) $(_mr_told alpha-orch alpha "$said")" "alpha-orch fresh 1" || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$(jq -rs '.[] | select(.to == "alpha-orch") | .message' "$CEL_INBOX_DIR/alpha.jsonl")" "Carry on from where you stopped; your handoff is at $off" || { sp_teardown; return 1; }
  assert_eq "$(grep -c '^mem-ceiling-alpha-orch ' "$CEL_STEWARD_STATE")" 0 || { sp_teardown; return 1; }
  # the fresh restart worked, and its word could not be mailed
  printf 'mem-ceiling-alpha-orch resumed 1000 5632\n' > "$CEL_STEWARD_STATE"; rm -f "$SP_FX/restart.out"
  _mr_mailbox alpha closed; _mr >/dev/null 2>&1; _mr_mailbox alpha open
  assert_eq "$(_mr_told alpha-orch alpha 'This is a new session')" 0 || { sp_teardown; return 1; }
  _mr >/dev/null 2>&1; _mr >/dev/null 2>&1
  assert_eq "$(_restarts) $(_mr_told alpha-orch alpha 'This is a new session')" "alpha-orch fresh alpha-orch fresh 1" || { sp_teardown; return 1; }
  # memory restarts turned off before that word was sent: it still says a fresh session, and root no "not restarted"
  printf 'mem-ceiling-alpha-orch owed 5632 fresh\n' > "$CEL_STEWARD_STATE"; printf 'memory:\n  restart: false\n' > "$CEL_CONFIG_FILE"
  _mr >/dev/null 2>&1; rm -f "$CEL_CONFIG_FILE"
  assert_eq "$(_mr_told alpha-orch alpha 'This is a new session') $(_mr_told alpha-orch) $(_mr_told root alpha 'is not restarted after all')" "2 0 0" || { sp_teardown; return 1; }
  # being stopped by its owner: nothing is said, and nothing kept
  printf 'mem-ceiling-alpha-orch owed 5632 fresh\n' > "$CEL_STEWARD_STATE"
  mkdir -p "$CEL_REX_STATE/retirements"; : > "$CEL_REX_STATE/retirements/alpha-orch-4988-100000-1.json"; _mr >/dev/null 2>&1
  assert_eq "$(_mr_told alpha-orch alpha 'This is a new session') $(grep -c '^mem-ceiling-alpha-orch ' "$CEL_STEWARD_STATE")" "2 0" || { sp_teardown; return 1; }
  rm -rf "$CEL_REX_STATE/retirements"
  # the steward's state cannot be written: not told, or it would be told on every tick
  printf 'mem-ceiling-alpha-orch asked 1000 5632\n' > "$CEL_STEWARD_STATE"
  _mr_proc 4988 1 100000 1800000 /usr/bin/omp --resume x
  chmod a-w "${CEL_STEWARD_STATE%/*}"; out="$(_mr 2>&1)"; chmod u+w "${CEL_STEWARD_STATE%/*}"
  assert_eq "$(_mr_told alpha-orch)" 0 || { echo "$out"; sp_teardown; return 1; }
  assert_contains "$out" "cannot be written, so it could not be recorded as told" || { echo "$out"; sp_teardown; return 1; }
  _mr >/dev/null 2>&1; assert_eq "$(_mr_told alpha-orch)" 1 || { sp_teardown; return 1; }
  sp_teardown
}

# MEMORY RESTARTS TURNED OFF, or its product switched off on this box, while an asked agent waits: no restart will come, so it is told.
test_steward_tells_an_asked_agent_when_memory_restarts_are_turned_off() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent alpha-orch 4983 5767168 solo working
  _mr_agent beta-orch 4984 5767168 solo working beta
  _mr >/dev/null 2>&1
  _mr_set alpha-orch '.agent_status = "idle"'; _mr_set beta-orch '.agent_status = "idle"'
  printf 'none\tproduct' > "$SP_FX/mode.beta"
  printf 'memory:\n  restart: false\n' > "$CEL_CONFIG_FILE"
  _mr_agent gamma-orch 4985 5767168 solo working   # never asked: not a word
  _mr_set beta-orch '.pid = 4984'
  out="$(_mr 2>&1)"; _mr >/dev/null 2>&1
  assert_eq "$(_restarts)" "" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mr_told alpha-orch alpha 'memory restarts have been turned off on this box')" 1 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "gamma-orch"')" 0 || { sp_teardown; return 1; }
  # one restarted in its session and owed its word hears that, and root no "not restarted"; one being stopped hears nothing
  _mr_agent delta-orch 4989 1800000 solo idle; _mr_agent eta-orch 4990 1800000 solo idle
  mkdir -p "$CEL_REX_STATE/retirements"; : > "$CEL_REX_STATE/retirements/eta-orch-4990-100000-1.json"
  printf 'mem-ceiling-delta-orch resumed 1000 5632\nmem-ceiling-eta-orch asked 1000 5632\n' >> "$CEL_STEWARD_STATE"
  out="$(_mr 2>&1)"
  assert_eq "$(_mr_told delta-orch alpha 'you were restarted in place') $(_mr_told root alpha 'delta-orch is not restarted') $(_mail alpha '.to == "eta-orch"')" "1 0 0" || { echo "$out"; sp_teardown; return 1; }
  rm -f "$CEL_CONFIG_FILE"
  # on again, and beta asked anew: its product's switch is what ends it
  _mr_set beta-orch '.agent_status = "working"'; rm -f "$SP_FX/mode.beta"; _mr >/dev/null 2>&1
  _mr_set beta-orch '.agent_status = "idle"'; printf 'none\tproduct' > "$SP_FX/mode.beta"
  out="$(_mr 2>&1)"; _mr >/dev/null 2>&1
  assert_eq "$(_mr_told beta-orch beta 'product beta has been switched off on this box')" 1 || { echo "$out"; sp_teardown; return 1; }
  sp_teardown
}

# IDLE FOR HALF AN HOUR AND STILL NOT RESTARTED: root is told once, with what the restart waits on. Working in between starts the
# half hour again.
_mr_idle() { # <name> <seconds>: it has read idle that long
  local f="$CEL_STEWARD_STATE"
  awk -v k="mem-idle-$1" -v t="$(( $(date +%s) - $2 ))" '$1 == k { $2 = t } { print }' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}
test_steward_names_an_asked_agent_whose_restart_still_waits_after_half_an_hour_idle() {
  _mr_box || { sp_teardown; return 1; }
  local out why='was asked to hand off and stop for a memory restart, and has been idle for'
  _mr_agent alpha-orch 4986 5767168 solo working
  _mr >/dev/null 2>&1
  _mr_set alpha-orch '.agent_status = "idle"'
  _mr_proc 4987 4986 900000 1000 python3 -m http.server   # its own server, started late: it reads busy
  _mr >/dev/null 2>&1
  _mr_idle alpha-orch 1700; _mr >/dev/null 2>&1
  assert_eq "$(_mr_told root alpha "$why")" 0 || { sp_teardown; return 1; }
  # a turn in between: the half hour starts again
  _mr_set alpha-orch '.agent_status = "working"'; _mr >/dev/null 2>&1
  _mr_set alpha-orch '.agent_status = "idle"'; _mr >/dev/null 2>&1
  assert_eq "$(_mr_told root alpha "$why")" 0 || { sp_teardown; return 1; }
  _mr_idle alpha-orch 1860; out="$(_mr 2>&1)"; _mr >/dev/null 2>&1
  assert_eq "$(_mail alpha ".to == \"root\" and .kind == \"escalation\" and .fp == \"mem-idle-alpha-orch\"")" 1 || { echo "$out"; sp_teardown; return 1; }
  out="$(jq -rs '.[] | select(.fp == "mem-idle-alpha-orch") | .message' "$CEL_INBOX_DIR/alpha.jsonl")"
  assert_contains "$out" "$why 31 minutes without it. It is at 5.5G of memory (limit 2.5G), and its restart still waits: process 4987 (python3 -m http.server) runs under it" || { sp_teardown; return 1; }
  case "$out" in *"×"*) echo "said twice: $out"; sp_teardown; return 1 ;; esac
  assert_eq "$(_restarts)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# CORE IS TOLD, NOT ASKED (root's mailbox is its own, in the box's first
# workspace): once per episode, never restarted. AN AGENT ITS OWNER STOPPED
# OR SWITCHED OFF IS LEFT ALONE: its retirement begun, its product `none` or
# switched off on this box - no ask, no word to root.
test_steward_tells_core_and_leaves_an_owner_stopped_agent_alone_at_the_memory_ceiling() {
  _mr_box || { sp_teardown; return 1; }
  local out
  _mr_agent core 4931 5767168 core working
  _mr_agent alpha-orch 4932 5767168 solo working
  printf 'manual\tworkspace.local.yaml' > "$SP_FX/mode.alpha"
  _mr_agent beta-orch 4933 5767168 solo working beta
  printf 'none\tproduct' > "$SP_FX/mode.beta"
  _mr_agent delta-orch 4934 5767168 solo working beta
  _mr_set delta-orch '.relaunch[4] = "delta"'
  mkdir -p "$CEL_REX_STATE/retirements"; : > "$CEL_REX_STATE/retirements/delta-orch-4934-100000-1.json"
  out="$(_mr 2>&1)"
  assert_eq "$(_restarts)" "" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to == "root" and .fp == "mem-ceiling-core"')" 1 || { echo "$out"; sp_teardown; return 1; }
  local msg; msg="$(jq -rs '.[] | select(.to == "root") | .message' "$CEL_INBOX_DIR/alpha.jsonl")"
  assert_contains "$msg" "core has grown to 5.5G of memory (PSS), over this box's hard ceiling of 5.0G (memory.ceiling_mb; the restart limit is 2.5G, memory.restart_mb). The steward never restarts core and does not ask it to stop" || { sp_teardown; return 1; }
  assert_eq "$(_mail alpha '.to != "root"')" 0 || { sp_teardown; return 1; }
  assert_eq "$(_mail beta 'true')" 0 || { sp_teardown; return 1; }
  _mr >/dev/null 2>&1
  assert_eq "$(_mail alpha 'true')" 1 || { sp_teardown; return 1; }
  # back under the limit and over the ceiling again: told again
  _mr_proc 4931 1 100000 1000000 /usr/bin/omp --resume x
  _mr >/dev/null 2>&1
  _mr_proc 4931 1 100000 5767168 /usr/bin/omp --resume x
  _mr >/dev/null 2>&1
  assert_eq "$(jq -s '[.[] | select(.to == "root" and (.message | contains("core has grown")))] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 2 || { sp_teardown; return 1; }
  assert_eq "$(_restarts)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# A CEILING NOT ABOVE THE LIMIT IS REFUSED, said once: the ceiling is then
# twice the limit. A ceiling above it is the box's own.
test_steward_refuses_a_memory_ceiling_below_the_limit() {
  _mr_box || { sp_teardown; return 1; }
  local out
  printf 'memory:\n  restart_mb: 2048\n  ceiling_mb: 1024\n' > "$CEL_CONFIG_FILE"
  _mr_agent alpha-orch 4941 3700000 solo working
  out="$(_mr 2>&1)"
  assert_contains "$out" "memory.ceiling_mb in the box config is 1024, which is not a number of megabytes above memory.restart_mb (2048): it is ignored, and the hard memory ceiling is twice the limit, 4.0G" || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_mail alpha 'true')" 0 || { sp_teardown; return 1; }   # 3.5G is under 4.0G
  _mr_proc 4941 1 100000 4500000 /usr/bin/omp --resume x
  out="$(_mr 2>&1)"
  case "$out" in *"memory.ceiling_mb in the box config"*) echo "said again: $out"; sp_teardown; return 1 ;; esac
  assert_contains "$(jq -rs '.[] | select(.to == "root") | .message' "$CEL_INBOX_DIR/alpha.jsonl")" "alpha-orch has grown to 4.3G of memory (PSS), over this box's hard ceiling of 4.0G" || { echo "$out"; sp_teardown; return 1; }
  # the box's own ceiling, above the limit
  printf '[]' > "$SP_FX/agents.json"
  printf 'memory:\n  restart_mb: 2048\n  ceiling_mb: 3072\n' > "$CEL_CONFIG_FILE"
  _mr_agent beta-orch 4942 3300000 solo working beta
  out="$(_mr 2>&1)"
  assert_contains "$(jq -rs '.[] | select(.to == "root") | .message' "$CEL_INBOX_DIR/beta.jsonl")" "over this box's hard ceiling of 3.0G" || { echo "$out"; sp_teardown; return 1; }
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
    # fresh: the same line, a new session in the same terminal
    _receipt "$old"
    out="$(rex_memory_restart alpha-orch fresh)"
    assert_eq "$(cat "$T/argv")" "$CEL_REX_STATE/alpha-orch.json --restart --fresh --pane rex/session:1/block:1" || exit 1
    assert_eq "${out%%$'\t'*}" restarted || exit 1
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
