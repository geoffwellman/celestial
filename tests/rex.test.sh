# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/run.sh"

_rext_setup() {
  RT="$(mktemp -d)"
  export CEL_REX_STATE="$RT/state" CEL_REX_BIN="$RT/bin/rex" CEL_MANIFEST="$RT/agents.yaml" CEL_MANIFEST_CACHE="$RT/cache"
  mkdir -p "$RT/bin" "$RT/ws/repos/widget" "$CEL_REX_STATE"
  cat > "$CEL_MANIFEST" <<YAML
agents:
  omp:
    bin: "$RT/bin/runtime"
    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }
    model_flag: --model
    resume: { flag: --resume, value: path }
YAML
  cat > "$RT/ws/workspace.yaml" <<'YAML'
name: alpha
runtime: { orchestrator: omp, worker: omp }
env: { REX_FIXTURE_SETTING: "declared workspace value" }
repos:
  - name: widget
    url: git@github.com:acme/widget.git
policy: { merge: self, pr: required }
YAML
  printf 'REX_LOCAL_SETTING="local workspace value"\n' > "$RT/ws/env.local"
  cat > "$RT/bin/rex" <<'SH'
#!/bin/bash
[ "$1" = --autostart=false ] && shift
case "$1" in
  new)
    shift
    cwd=""
    while [ "$1" != -- ]; do
      if [ "$1" = --cwd ]; then cwd="$2"; shift 2; else shift; fi
    done; shift
    (cd "$cwd" && exec "$@") >/dev/null 2>&1 &
    printf '{"session_id":"session:test","initial_windows":[{"window_id":"window:test","block_ids":["block:test"]}]}' ;;
  block)
    # tests create exactly one runtime under this fixture root
    for f in "$CEL_REX_STATE"/*.json; do [ -f "$f" ] || continue; kill "$(jq -r .pid "$f")"; done ;;
  ls)
    # one terminal at a time: an earlier launch's session is gone
    printf '{"sessions":[]}' ;;
  *) exit 1 ;;
esac
SH
  cat > "$RT/bin/runtime" <<'SH'
#!/bin/bash
printf '%s\n' "$CEL_ROLE" "$CEL_INBOX_ME" "$CEL_SESSION_BACKEND" "$PWD" > "$CEL_REX_STATE/observed"
printf '%s\n' "$@" > "$CEL_REX_STATE/args"
printf '%s\n' "$REX_FIXTURE_SETTING" "$REX_LOCAL_SETTING" > "$CEL_REX_STATE/workspace-env"
printf '%s' "$PATH" > "$CEL_REX_STATE/path.tmp" && mv "$CEL_REX_STATE/path.tmp" "$CEL_REX_STATE/path"
exec sleep 300
SH
  cat > "$RT/bin/herdr" <<'SH'
#!/bin/bash
[ "$*" = 'agent list' ] || { echo 'unexpected Herdr action' >&2; exit 1; }
printf '{"result":{"agents":[]}}'
SH
  chmod +x "$RT/bin/"*
  REX_OLD_PATH="$PATH"; export PATH="$RT/bin:$PATH"
}
_rext_down() {
  local f
  for f in "$CEL_REX_STATE"/*.json; do
    [ -f "$f" ] && _rex_live "$f" || continue
    [ "$(jq -r .pid "$f")" = "$$" ] || kill "$(jq -r .pid "$f")" 2>/dev/null
  done
  export PATH="$REX_OLD_PATH"
  unset CEL_REX_STATE CEL_REX_BIN CEL_MANIFEST CEL_MANIFEST_CACHE CEL_REX_RECORD \
    CEL_AGENT_SYSTEMD_RUN CEL_AGENT_SYSTEMCTL CEL_MEMINFO CEL_CONFIG_FILE
  rm -rf "$RT"
}

test_rex_run_preserves_role_inbox_args_and_working_directory() {
  _rext_setup
  local out rc=0
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; _rext_down; return 1; }
  local i
  for ((i=0;i<50;i++)); do [ -f "$CEL_REX_STATE/observed" ] && break; sleep 0.1; done
  assert_eq "$(cat "$CEL_REX_STATE/observed")" "$(printf 'solo\nwidget-orch\nrex\n%s' "$RT/ws/repos/widget")"
  assert_contains "$(cat "$CEL_REX_STATE/args")" '--append-system-prompt'
  assert_eq "$(cat "$CEL_REX_STATE/workspace-env")" "$(printf 'declared workspace value\nlocal workspace value')"
  assert_eq "$(cel_agent_list | jq -r '.result.agents[0].pane_id')" 'rex/session:test/block:test'
  # Admission is shared: a Rex agent blocks a duplicate Herdr launch too.
  if (cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend herdr --dry-run >/dev/null 2>&1); then
    echo 'duplicate admitted across terminal backends'; _rext_down; return 1
  fi
  _rext_down
}

test_rex_idle_stopped_lane_needs_a_complete_save_for_upgrade() {
  _rext_setup
  export XDG_DATA_HOME="$RT/data"
  local dir="$XDG_DATA_HOME/cel/sandbox/receipts" f="$CEL_REX_STATE/widget-orch.json" saved
  mkdir -p "$dir"
  _rex_launch widget-orch omp "$RT/ws/repos/widget" widget 'env CEL_ROLE=orchestrator' >/dev/null || { _rext_down; return 1; }
  jq '.sandbox="lane" | .agent_status="unknown"' "$f" > "$RT/new" && mv "$RT/new" "$f"
  _rex_server_status() { return 1; }
  for saved in '{"complete":true}' '{"complete":false}' null; do
    jq -n --argjson saved "$saved" '{id:"lane",state:"stopped",agent:"widget-orch",purpose:"agent",note:"stopped while idle (by cel)",life:{stopped_by:"host",saved:$saved}}' > "$dir/lane.json"
    _rex_upgrade_plan || { _rext_down; return 1; }
    if [[ "$saved" == *true* ]]; then
      assert_eq "$(rex_agent_list | jq -r '.result.agents[0].agent_status')" idle &&
        assert_eq "$_REX_BUSY$_REX_HELD" '' || { _rext_down; return 1; }
    else
      [[ "$_REX_BUSY" == *widget-orch*save* && -z "$_REX_HELD" ]] || { echo "$_REX_BUSY $_REX_HELD"; _rext_down; return 1; }
    fi
  done
  _rext_down
}

test_rex_native_state_updates_only_the_same_launched_process() {
  _rext_setup
  _rex_launch widget-orch omp "$RT/ws/repos/widget" widget 'env CEL_ROLE=orchestrator' >/dev/null
  export CEL_REX_RECORD="$CEL_REX_STATE/widget-orch.json"
  local pid original self="${BASHPID:-$$}" start
  pid="$(jq -r .pid "$CEL_REX_RECORD")"
  original="$(cat "$CEL_REX_RECORD")"
  if rex_session_note "$pid" idle /tmp/forged.jsonl; then
    echo 'parent could impersonate its runtime by knowing the PID'; _rext_down; return 1
  fi
  # A receipt naming this test shell lets its real child hook report, without
  # replacing the ancestry check or inventing an unrelated reporter process.
  start="$(_rex_pid_start "$self")"
  jq --argjson p "$self" --arg s "$start" '.pid=$p | .pid_start=$s' <<<"$original" > "$CEL_REX_RECORD"
  rex_session_note "$self" idle /tmp/native-session.jsonl
  assert_eq "$(rex_agent_list | jq -r '.result.agents[0].agent_status')" idle
  assert_eq "$(rex_agent_list | jq -r '.result.agents[0].agent_session.value')" /tmp/native-session.jsonl
  if rex_session_note 1 working; then echo 'other process updated the record'; return 1; fi
  printf '%s\n' "$original" > "$CEL_REX_RECORD"
  rex_agent_stop rex/session:test/block:test
  assert_eq "$(rex_agent_list | jq '.result.agents|length')" 0
  _rext_down
}

# omp runs task subagents in the lane's own process, so the hook can report a
# subagent's transcript - a file inside the parent session's own directory.
# The receipt must never record that as the lane's session.
test_rex_omp_subagent_transcript_is_never_captured_as_the_session() {
  _rext_setup
  local self="${BASHPID:-$$}" parent sub cwd="$RT/ws/repos/widget"
  parent="$RT/sessions/2026-11-02T00-00-00-000Z_01abc.jsonl"
  sub="${parent%.jsonl}/WidgetSyncTask.jsonl"
  mkdir -p "${parent%.jsonl}"; : > "$parent"; : > "$sub"
  export CEL_REX_RECORD="$CEL_REX_STATE/widget-solo.json" CEL_ORCH_SESSIONS="$RT/sessions.json"
  jq -n --argjson pid "$self" --arg start "$(_rex_pid_start "$self")" --arg w "$cwd" \
    '{name:"widget-solo",pid:$pid,pid_start:$start,cwd:$w,workspace:$w,role:"solo",agent:"omp",backend:"rex",rex_session:"session:test",rex_block:"block:test",pane_id:"rex/session:test/block:test",agent_status:"idle"}' > "$CEL_REX_RECORD"
  cmd_sessions note "$self" working "$parent" || { rm -f "$CEL_REX_RECORD"; _rext_down; return 1; }
  cmd_sessions note "$self" idle "$sub" || { rm -f "$CEL_REX_RECORD"; _rext_down; return 1; }
  local value status last
  value="$(jq -r .agent_session.value "$CEL_REX_RECORD")"; status="$(jq -r .agent_status "$CEL_REX_RECORD")"
  last="$(_run_sessions_last "$cwd")"
  rm -f "$CEL_REX_RECORD"; unset CEL_ORCH_SESSIONS; _rext_down
  assert_eq "$value" "$parent"
  # the subagent finishing is not the lane going idle
  assert_eq "$status" working
  assert_eq "$last" "$parent"
}

test_rex_dead_pid_receipt_does_not_claim_a_live_session() {
  _rext_setup
  jq -n --argjson p "$$" '{name:"widget-orch",pid:$p,pid_start:"incorrect",pane_id:"rex/session:test/block:test"}' > "$CEL_REX_STATE/widget-orch.json"
  assert_eq "$(rex_agent_list | jq '.result.agents|length')" 0
  _rext_down
}

test_rex_workspace_default_and_explicit_override_are_independent_of_runtime() {
  _rext_setup
  printf '\nsession_backend: rex\n' >> "$RT/ws/workspace.yaml"
  local out
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --dry-run --fresh 2>&1)"
  assert_contains "$out" 'rex new widget --window widget-orch'
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend herdr --dry-run --fresh 2>&1)"
  assert_contains "$out" 'herdr agent start widget-orch --kind omp'
  if (cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend typo --dry-run >/dev/null 2>&1); then
    echo 'unknown terminal backend accepted'; _rext_down; return 1
  fi
  _rext_down
}

test_rex_reviewer_identity_is_bound_to_workspace_repo_and_pr() {
  _rext_setup
  local pid="$$" start; start="$(_rex_pid_start "$pid")"
  jq -n --argjson pid "$pid" --arg s "$start" --arg w "$RT/ws" \
    '{name:"widget-pr-7-review",role:"reviewer",workspace:$w,repo:"widget",pr:"7",pid:$pid,pid_start:$s}' > "$CEL_REX_STATE/widget-pr-7-review.json"
  CEL_SESSION_BACKEND=rex cel_assert_reviewer_identity widget-pr-7-review "$RT/ws" widget 7
  if (CEL_SESSION_BACKEND=rex cel_assert_reviewer_identity widget-pr-7-review "$RT/ws" widget 8 >/dev/null 2>&1); then
    echo 'reviewer admitted for another PR'; _rext_down; return 1
  fi
  if (CEL_SESSION_BACKEND=rex cel_assert_reviewer_identity widget-pr-7-review "$RT/other" widget 7 >/dev/null 2>&1); then
    echo 'reviewer admitted for another workspace'; _rext_down; return 1
  fi
  # Do not signal this test process during fixture teardown.
  rm -f "$CEL_REX_STATE/widget-pr-7-review.json"
  _rext_down
}

test_rex_native_session_map_keeps_concurrent_product_updates() {
  local d; d="$(mktemp -d)"
  export CEL_ORCH_SESSIONS="$d/sessions.json"
  local i; local -a children=()
  for i in 1 2 3 4 5 6 7 8; do
    _run_sessions_record "/product/$i" "/session/$i" & children+=("$!")
  done
  for i in "${children[@]}"; do wait "$i" || return 1; done
  for i in 1 2 3 4 5 6 7 8; do assert_eq "$(_run_sessions_last "/product/$i")" "/session/$i"; done
  unset CEL_ORCH_SESSIONS; rm -rf "$d"
}

_rext_wait_file() { # bounded barrier for the concurrent launch fixture
  local i
  for ((i=0;i<500;i++)); do [ -f "$1" ] && return 0; sleep 0.01; done
  return 1
}

test_rex_concurrent_herdr_start_waits_for_publication_then_refuses_duplicate() (
  _rext_setup
  first=""; second=""
  trap 'kill "${first:-}" "${second:-}" 2>/dev/null || true; _rext_down' EXIT
  export REXT_REAL_REX="$CEL_REX_BIN"
  cat > "$RT/bin/paused-rex" <<'SH'
#!/bin/bash
if [ "$1" = new ]; then
  : > "$CEL_REX_STATE/new-entered"
  for ((i=0;i<500;i++)); do [ -f "$CEL_REX_STATE/release-new" ] && break; sleep 0.01; done
  [ -f "$CEL_REX_STATE/release-new" ] || exit 1
fi
exec "$REXT_REAL_REX" "$@"
SH
  chmod +x "$RT/bin/paused-rex"
  export CEL_REX_BIN="$RT/bin/paused-rex"
  cd "$RT/ws" || return 1
  cmd_run orchestrator --repo widget --session-backend rex --fresh > "$RT/first.out" 2>&1 &
  first=$!
  _rext_wait_file "$CEL_REX_STATE/new-entered" || { echo 'Rex launch never reached the publication barrier'; return 1; }
  [ ! -f "$CEL_REX_STATE/widget-orch.json" ] || { echo 'fixture did not hold the pre-publication window'; return 1; }

  # Observe the second command reaching the real lock, without replacing the
  # lock or admission decision. The first child predates this wrapper.
  flock() {
    : > "$CEL_REX_STATE/second-attempt"
    command flock "$@" || return $?
    : > "$CEL_REX_STATE/second-granted"
  }
  cmd_run orchestrator --repo widget --session-backend herdr --fresh > "$RT/second.out" 2>&1 &
  second=$!
  _rext_wait_file "$CEL_REX_STATE/second-attempt" || { echo 'Herdr start did not attempt admission'; return 1; }
  [ ! -f "$CEL_REX_STATE/second-granted" ] || { echo 'Herdr start crossed admission before Rex publication'; return 1; }
  kill -0 "$second" 2>/dev/null || { echo 'Herdr start exited instead of waiting for publication'; return 1; }

  : > "$CEL_REX_STATE/release-new"
  wait "$first" || { cat "$RT/first.out"; return 1; }
  first=""
  _rext_wait_file "$CEL_REX_STATE/second-granted" || { echo 'launch lock stayed held after Rex publication'; return 1; }
  if wait "$second"; then echo 'concurrent Herdr duplicate was admitted'; return 1; fi
  second=""
  assert_contains "$(cat "$RT/second.out")" 'already live'
  assert_eq "$(rex_agent_list | jq '.result.agents | length')" 1
)

test_rex_unknown_inventory_refuses_launch_and_preserves_corrupt_receipts() {
  _rext_setup
  printf '#!/bin/bash\nprintf "{}"\n' > "$RT/bin/herdr"
  chmod +x "$RT/bin/herdr"
  if cel_agent_list >/dev/null 2>&1; then echo 'invalid Herdr response became empty roster'; _rext_down; return 1; fi
  if (cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend rex --fresh >/dev/null 2>&1); then
    echo 'launched with unknown Herdr inventory'; _rext_down; return 1
  fi
  printf '{broken' > "$CEL_REX_STATE/widget-orch.json"
  if rex_agent_list >/dev/null 2>&1; then echo 'corrupt Rex receipt became absent agent'; _rext_down; return 1; fi
  if (_rex_launch widget-orch omp "$RT/ws/repos/widget" widget 'env CEL_ROLE=orchestrator' >/dev/null 2>&1); then
    echo 'replaced corrupt receipt'; _rext_down; return 1
  fi
  assert_eq "$(cat "$CEL_REX_STATE/widget-orch.json")" '{broken'
  rm -f "$CEL_REX_STATE/widget-orch.json"
  _rext_down
}

# ── the inventory after a reboot ────────────────────────────────────────────
# A receipt of a launch that died with its server, as every receipt is after
# a reboot or a Rex restart.
_rext_dead_receipt() { # <name> <cwd>
  local pid start
  sleep 300 & pid=$!; start="$(_rex_pid_start "$pid")"; kill "$pid"; wait "$pid" 2>/dev/null || true
  jq -n --arg n "$1" --arg c "$2" --argjson pid "$pid" --arg start "$start" \
    '{name:$n,agent:"omp",cwd:$c,role:"orchestrator",workspace:$c,backend:"rex",rex_session:"session:old",rex_block:"block:old",
      pane_id:"rex/session:old/block:old",pid:$pid,pid_start:$start,agent_status:"idle"}' > "$CEL_REX_STATE/$1.json"
}
# herdr with no server, word for word as herdr 0.9.1 says it
_rext_herdr_down() {
  cat > "$RT/bin/herdr" <<'SH'
#!/bin/bash
printf '{"id":"cli:agent:list","error":{"code":"server_not_running","message":"no herdr server is running at /fixture/herdr.sock; run `herdr` to start or attach it"}}\n'
exit 1
SH
  chmod +x "$RT/bin/herdr"
}

# EVERY AGENT ON THE LIST HAS A CLASS, read from what it is (docs/sessions-
# herdr-and-rex.md "Agent classes"): core; a product's own agent, which keeps
# its resumable session - the product agent, its lead, a lane the owner
# started; a recurring job's agent (lane job-<id>), long-lived with a fresh
# session per job, standing in its folder or below it; and an agent made for
# one piece of work - a pipeline step's lane, a PR's reviewer, a direct pane.
test_rex_agent_list_says_each_agents_class() {
  _rext_setup
  local W="$RT/ws" out
  cat > "$RT/bin/herdr" <<SH
#!/bin/bash
[ "\$*" = 'agent list' ] || exit 1
jq -cn '{result: {agents: [
  {name: "core", cwd: "$RT/core", pane_id: "w1:p1", agent: "omp", agent_status: "idle"},
  {name: "widget-orch", cwd: "$W/repos/widget", pane_id: "w1:p2", agent: "omp", agent_status: "idle"},
  {name: "widget-lead", cwd: "$W/.cel/leads/widget", pane_id: "w1:p3", agent: "omp", agent_status: "idle"},
  {name: "widget-ui", cwd: "$W/.cel/solo/widget/lane-ui", pane_id: "w1:p4", agent: "omp", agent_status: "working"},
  {name: "widget-job-reviewer", cwd: "$W/.cel/solo/widget/lane-job-reviewer/wt", pane_id: "w1:p5", agent: "omp", agent_status: "idle"},
  {name: "widget-a1b2-build-r1", cwd: "$W/.cel/solo/widget/lane-a1b2-build-r1", pane_id: "w1:p6", agent: "omp", agent_status: "working"},
  {name: "widget-pr-3-review", cwd: "$RT/reviews/widget-pr-3", pane_id: "w1:p7", agent: "omp", agent_status: "idle"},
  {name: "widget-direct", cwd: "$W/repos/widget", pane_id: "w1:p8", agent: "omp", agent_status: "idle"}]}}'
SH
  out="$(cd "$W" && "$CEL_ROOT/bin/cel" agent list --json 2>&1)" || { echo "$out"; _rext_down; return 1; }
  assert_eq "$(jq -c '[.result.agents[] | "\(.name)=\(.class)"]' <<<"$out")" \
    '["core=core","widget-orch=product","widget-lead=product","widget-ui=product","widget-job-reviewer=long-lived","widget-a1b2-build-r1=one-time","widget-pr-3-review=one-time","widget-direct=one-time"]' \
    || { _rext_down; return 1; }
  # the table says it beside each name
  out="$(cd "$W" && "$CEL_ROOT/bin/cel" agent list 2>&1)" || { echo "$out"; _rext_down; return 1; }
  assert_contains "$out" $'widget-job-reviewer\tlong-lived\therdr\tomp\tidle\tw1:p5' || { echo "$out"; _rext_down; return 1; }
  assert_contains "$out" $'core\tcore\therdr\tomp\tidle\tw1:p1' || { echo "$out"; _rext_down; return 1; }
  _rext_down
}

# THE ROSTER AS JSON SAYS WHAT EACH AGENT COSTS THE BOX, ON REQUEST: `--resources` gives each row its memory, its
# start and its gateway pool. Memory is its folder's whole process tree (a process in a sibling folder that merely shares
# its name's prefix is not its memory); it is null when no process of its folder is found, never zero. The plain list
# carries none of these fields, so every screen that polls it stays fast.
test_rex_agent_list_json_says_each_agents_memory_and_pool() {
  _rext_setup
  local W="$RT/ws" out
  mkdir -p "$RT/proc/101" "$RT/proc/102" "$RT/proc/103"
  ln -s "$W/repos/widget" "$RT/proc/101/cwd"
  ln -s "$W/repos/widget/sub" "$RT/proc/102/cwd"
  ln -s "$RT/elsewhere" "$RT/proc/103/cwd"
  printf 'Pss:          204800 kB\n' > "$RT/proc/101/smaps_rollup"
  printf 'Pss:          102400 kB\n' > "$RT/proc/102/smaps_rollup"
  printf 'Pss:          999999 kB\n' > "$RT/proc/103/smaps_rollup"
  cat > "$RT/bin/herdr" <<SH
#!/bin/bash
[ "\$*" = 'agent list' ] || exit 1
jq -cn '{result: {agents: [
  {name: "widget-orch", cwd: "$W/repos/widget", pane_id: "w1:p2", agent: "omp", agent_status: "idle"},
  {name: "widget-ui", cwd: "$W/repos/widget/sub", pane_id: "w1:p4", agent: "omp", agent_status: "working"},
  {name: "widget-idle", cwd: "$RT/nowhere", pane_id: "w1:p5", agent: "omp", agent_status: "idle"}]}}'
SH
  out="$(cd "$W" && CEL_PROC="$RT/proc" "$CEL_ROOT/bin/cel" agent list --json --resources 2>&1)" || { echo "$out"; _rext_down; return 1; }
  assert_eq "$(jq -c '[.result.agents[] | [.name, .memory_mb, .pool, .pool_applied]]' <<<"$out")" \
    '[["widget-orch",300,null,false],["widget-ui",100,null,false],["widget-idle",null,null,false]]' || { echo "$out"; _rext_down; return 1; }
  out="$(cd "$W" && CEL_PROC="$RT/proc" "$CEL_ROOT/bin/cel" agent list --json 2>&1)" || { echo "$out"; _rext_down; return 1; }
  assert_eq "$(jq -c '[.result.agents[] | (has("memory_mb") or has("started") or has("pool"))] | any' <<<"$out")" "false" || { echo "$out"; _rext_down; return 1; }
  _rext_down
}

# A SANDBOXED AGENT'S MEMORY IS NOT REPORTED: its box-side shells are not its memory, so its row says null even where
# a process of its folder is found. A folder under 1 MB reports 1, never 0: a sum of real memory is never shown as none.
test_rex_agent_list_json_nulls_a_sandboxed_agents_memory_and_rounds_a_small_sum_up() {
  _rext_setup
  local W="$RT/ws" out
  mkdir -p "$RT/proc/201" "$RT/proc/202" "$W/repos/tiny"
  ln -s "$W/repos/widget" "$RT/proc/201/cwd"
  ln -s "$W/repos/tiny" "$RT/proc/202/cwd"
  printf 'Pss:          204800 kB\n' > "$RT/proc/201/smaps_rollup"
  printf 'Pss:          512 kB\n' > "$RT/proc/202/smaps_rollup"
  cat > "$RT/bin/herdr" <<SH
#!/bin/bash
[ "\$*" = 'agent list' ] || exit 1
jq -cn '{result: {agents: [
  {name: "widget-boxed", cwd: "$W/repos/widget", pane_id: "w1:p2", agent: "omp", agent_status: "idle", sandbox: "sbx-7"},
  {name: "widget-tiny", cwd: "$W/repos/tiny", pane_id: "w1:p3", agent: "omp", agent_status: "idle"}]}}'
SH
  out="$(cd "$W" && CEL_PROC="$RT/proc" "$CEL_ROOT/bin/cel" agent list --json --resources 2>&1)" || { echo "$out"; _rext_down; return 1; }
  assert_eq "$(jq -c '[.result.agents[] | [.name, .memory_mb]]' <<<"$out")" '[["widget-boxed",null],["widget-tiny",1]]' || { echo "$out"; _rext_down; return 1; }
  _rext_down
}


# THE ROSTER LISTS EVERY AGENT OF ONE SHARED SESSION. A product's agents are
# windows of one Rex session; each receipt is read on its own, by its own window
# and terminal, so every one is a row. (Passes before and after the readers
# change: kept as a guard.)
test_rex_agent_list_lists_every_agent_of_one_shared_session() {
  _rext_setup
  local name pid start out
  for name in widget-orch widget-pr-7-review widget-login-qa; do
    sleep 300 & pid=$!
    start="$(_rex_pid_start "$pid")"
    jq -n --arg n "$name" --arg cwd "$RT/ws/repos/widget" --arg ws "$RT/ws" --arg b "block:$name" --arg w "window:$name" \
      --argjson pid "$pid" --arg start "$start" \
      '{name:$n,agent:"omp",cwd:$cwd,role:"member",workspace:$ws,backend:"rex",rex_session:"session:widget",rex_block:$b,
        rex_window:$w,rex_scope:"window",rex_host:"widget-orch",pane_id:("rex/session:widget/" + $b),
        pid:$pid,pid_start:$start,agent_status:"idle"}' > "$CEL_REX_STATE/$name.json"
  done
  out="$(rex_agent_list)" || { echo "$out"; _rext_down; return 1; }
  assert_eq "$(jq -r '[.result.agents[].name] | sort | join(" ")' <<<"$out")" "widget-login-qa widget-orch widget-pr-7-review" \
    || { _rext_down; return 1; }
  assert_eq "$(jq -r '[.result.agents[].pane_id] | unique | length' <<<"$out")" 3 || { _rext_down; return 1; }
  _rext_down
}

# Nothing starts the herdr server after a reboot. Its "no server" is no herdr
# agent, not an unreadable inventory: on 29-30 Nov 2026 reading it as
# unreadable refused every Rex agent's resume for 15 hours.
test_rex_inventory_reads_no_herdr_server_as_no_herdr_agents() {
  _rext_setup
  _rext_herdr_down
  export CEL_PROC_ROOT="$RT/proc"; mkdir -p "$CEL_PROC_ROOT"
  _rext_dead_receipt widget-orch "$RT/ws/repos/widget"
  local inv rc=0 out
  inv="$(cel_agent_list)" || rc=$?
  assert_eq "$rc" 0 || { unset CEL_PROC_ROOT; _rext_down; return 1; }
  assert_eq "$(jq -c '.result.agents' <<<"$inv")" '[]' || { unset CEL_PROC_ROOT; _rext_down; return 1; }
  # and the admission a resume goes through admits it
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "refused with no herdr server: $out"; unset CEL_PROC_ROOT; _rext_down; return 1; }
  case "$out" in *'inventory is unreadable'*) echo "$out"; unset CEL_PROC_ROOT; _rext_down; return 1 ;; esac
  unset CEL_PROC_ROOT
  _rext_down
}

# ...but a runtime still carrying a herdr pane identity (a server mid-handoff,
# a pane process that outlived its server) may be a live herdr agent: unknown,
# and admission stays refused. Inside a Rex terminal the identity is Rex's.
test_rex_inventory_stays_unreadable_while_a_herdr_pane_runtime_survives_its_server() {
  _rext_setup
  _rext_herdr_down
  export CEL_PROC_ROOT="$RT/proc"
  mkdir -p "$CEL_PROC_ROOT/4100"
  printf '%s\0' /usr/local/bin/omp --resume /s.jsonl > "$CEL_PROC_ROOT/4100/cmdline"
  printf 'HOME=/h\0HERDR_PANE_ID=w1:p1\0' > "$CEL_PROC_ROOT/4100/environ"
  if cel_agent_list >/dev/null 2>&1; then echo 'a surviving herdr pane runtime read as no herdr agent'; unset CEL_PROC_ROOT; _rext_down; return 1; fi
  local out rc=0
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" != 0 ] || { echo 'admitted beside a possibly live herdr agent'; unset CEL_PROC_ROOT; _rext_down; return 1; }
  assert_contains "$out" 'agent inventory is unreadable; refusing duplicate admission' || { unset CEL_PROC_ROOT; _rext_down; return 1; }
  # the same identity inside a Rex terminal, on a process that is no agent, or
  # on a runtime's internal helper (omp's worker daemon outlives its pane) is not one
  printf 'HERDR_PANE_ID=w1:p1\0REX_SESSION=session:x\0' > "$CEL_PROC_ROOT/4100/environ"
  mkdir -p "$CEL_PROC_ROOT/4101" "$CEL_PROC_ROOT/4102"
  printf '%s\0' /usr/bin/zsh > "$CEL_PROC_ROOT/4101/cmdline"
  printf 'HERDR_PANE_ID=w1:p2\0' > "$CEL_PROC_ROOT/4101/environ"
  printf '%s\0' /home/u/.local/bin/omp __omp_worker_daemon > "$CEL_PROC_ROOT/4102/cmdline"
  printf 'HERDR_PANE_ID=w1:p3\0' > "$CEL_PROC_ROOT/4102/environ"
  cel_agent_list >/dev/null 2>&1 || { echo 'a Rex terminal, a shell or a daemon made herdr unreadable'; unset CEL_PROC_ROOT; _rext_down; return 1; }
  unset CEL_PROC_ROOT
  _rext_down
}

# A herdr agent whose environment was cleared carries no pane identity, but
# it still stands where an agent works: a runtime not started by a live Rex
# launch in a managed agent's directory, or a directory with a recorded
# session, keeps the inventory unreadable. Anywhere else, or under a live
# managed launch (its subagents, its tools), it is no herdr agent.
test_rex_inventory_stays_unreadable_while_an_env_cleared_runtime_stands_in_an_agent_directory() {
  _rext_setup
  _rext_herdr_down
  export CEL_PROC_ROOT="$RT/proc" CEL_ORCH_SESSIONS="$RT/sessions.json"
  local lane="$RT/ws/lane" rec="$RT/ws/recorded" d="$RT/proc/4200" dir live
  mkdir -p "$lane" "$rec" "$RT/elsewhere" "$d"
  _rext_dead_receipt widget-orch "$lane"
  jq -n --arg r "$rec" '{($r): {session: "s-1", runtime: "claude"}}' > "$CEL_ORCH_SESSIONS"
  printf '%s\0' node /opt/claude/cli.js --resume s-1 > "$d/cmdline"
  printf 'Name:\tnode\nPPid:\t1\n' > "$d/status"
  : > "$d/environ"
  ln -sfn "$RT/elsewhere" "$d/cwd"
  cel_agent_list >/dev/null 2>&1 || { echo 'a runtime elsewhere made herdr unreadable'; unset CEL_PROC_ROOT CEL_ORCH_SESSIONS; _rext_down; return 1; }
  for dir in "$lane" "$rec"; do
    ln -sfn "$dir" "$d/cwd"
    if cel_agent_list >/dev/null 2>&1; then echo "an env-cleared runtime in $dir read as no herdr agent"; unset CEL_PROC_ROOT CEL_ORCH_SESSIONS; _rext_down; return 1; fi
  done
  # the same process under a live managed launch in that directory is that launch's
  sleep 300 & live=$!
  jq -n --arg c "$lane" --argjson pid "$live" --arg start "$(_rex_pid_start "$live")" \
    '{name:"widget-orch",agent:"claude",cwd:$c,role:"orchestrator",workspace:$c,backend:"rex",rex_session:"session:l",rex_block:"block:l",
      pane_id:"rex/session:l/block:l",pid:$pid,pid_start:$start,agent_status:"idle"}' > "$CEL_REX_STATE/widget-orch.json"
  ln -sfn "$lane" "$d/cwd"; printf 'Name:\tnode\nPPid:\t%s\n' "$live" > "$d/status"
  local rc=0; cel_agent_list >/dev/null 2>&1 || rc=$?
  kill "$live" 2>/dev/null; wait "$live" 2>/dev/null || true
  assert_eq "$rc" 0 || { echo 'a managed launch'"'"'s own child read as a herdr survivor'; unset CEL_PROC_ROOT CEL_ORCH_SESSIONS; _rext_down; return 1; }
  unset CEL_PROC_ROOT CEL_ORCH_SESSIONS
  _rext_down
}

# Any other herdr failure is still unreadable.
test_rex_inventory_stays_unreadable_on_any_other_herdr_failure() {
  _rext_setup
  export CEL_PROC_ROOT="$RT/proc"; mkdir -p "$CEL_PROC_ROOT"
  local body
  for body in '{"error":{"code":"timeout"}}' 'garbage' ''; do
    printf '#!/bin/bash\nprintf %%s %q\nexit 1\n' "$body" > "$RT/bin/herdr"
    if cel_agent_list >/dev/null 2>&1; then echo "herdr failure '$body' read as a roster"; unset CEL_PROC_ROOT; _rext_down; return 1; fi
  done
  unset CEL_PROC_ROOT
  _rext_down
}

# The inventory never asks the Rex server: whether it is not running, still
# starting, lists nothing, or errors, receipts of launches that died with it
# read as absent (and so admissible), never as unreadable. Only a receipt that
# does not parse is unknown.
test_rex_inventory_is_independent_of_the_rex_server_state() {
  _rext_setup
  _rext_dead_receipt widget-orch "$RT/ws/repos/widget"
  local mode rc
  for mode in down starting empty error; do
    cat > "$RT/bin/rex" <<SH
#!/bin/bash
printf '%s\n' "\$*" >> "$RT/rex.calls"
case "$mode" in
  down) echo 'Error: no Rex server is running' >&2; exit 1 ;;
  starting) sleep 0.2; echo 'Error: server is starting' >&2; exit 1 ;;
  empty) [ "\$1 \$2" = 'ls --json' ] && { printf '{"sessions":[]}'; exit 0; }; exit 1 ;;
  error) echo 'Error: internal' >&2; exit 2 ;;
esac
SH
    chmod +x "$RT/bin/rex"
    rc=0; cel_agent_list >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" 0 || { echo "inventory unreadable with Rex $mode"; _rext_down; return 1; }
    rc=0; _run_live_agent_in_cwd "$RT/ws/repos/widget" >/dev/null || rc=$?
    assert_eq "$rc" 0 || { echo "admission refused with Rex $mode"; _rext_down; return 1; }
  done
  [ ! -s "$RT/rex.calls" ] || { echo "the inventory asked Rex: $(cat "$RT/rex.calls")"; _rext_down; return 1; }
  printf '{broken' > "$CEL_REX_STATE/widget-orch.json"
  if cel_agent_list >/dev/null 2>&1; then echo 'a receipt that does not parse read as absent'; _rext_down; return 1; fi
  rm -f "$CEL_REX_STATE/widget-orch.json"
  _rext_down
}

test_rex_live_receipt_without_turn_state_is_unknown_not_absent() {
  _rext_setup
  jq -n --argjson pid "$$" --arg start "$(_rex_pid_start "$$")" --arg w "$RT/ws" \
    '{name:"widget-orch",pid:$pid,pid_start:$start,cwd:$w,workspace:$w,role:"orchestrator",agent:"omp",backend:"rex",rex_session:"session:test",rex_block:"block:test",pane_id:"rex/session:test/block:test"}' > "$CEL_REX_STATE/widget-orch.json"
  if rex_agent_list >/dev/null 2>&1; then
    echo 'incomplete live record was treated as a trustworthy inventory'; _rext_down; return 1
  fi
  rm -f "$CEL_REX_STATE/widget-orch.json"
  _rext_down
}

# The model an agent runs on, pool and all, is on its receipt whatever its runtime is.
test_rex_receipt_keeps_the_pooled_model_of_any_runtime() {
  _rext_setup
  _REX_GATEWAY_MODEL=celgw/work/claude-opus-5-5 _rex_launch widget-orch omp "$RT/ws/repos/widget" widget \
    'env CEL_ROLE=orchestrator' --model celgw/work/claude-opus-5-5 >/dev/null
  assert_eq "$(cel_agent_list | jq -r '.result.agents[] | select(.name == "widget-orch") | .gateway_model')" celgw/work/claude-opus-5-5 || { _rext_down; return 1; }
  _rext_down
}

test_rex_claude_receipt_captures_only_an_explicit_native_resume_uuid() {
  _rext_setup
  cat >> "$CEL_MANIFEST" <<YAML
  claude:
    bin: "$RT/bin/runtime"
YAML
  local native=6b90062c-f7b9-4cf4-859c-6bba6e90df1d
  _REX_GATEWAY_MODEL=work/claude-opus-5-5 _rex_launch widget-orch claude "$RT/ws/repos/widget" widget \
    'env CEL_ROLE=orchestrator' --resume "$native" --model work/claude-opus-5-5 >/dev/null
  assert_eq "$(cel_agent_list | jq -r '.result.agents[] | select(.name == "widget-orch") | .gateway_model')" work/claude-opus-5-5 || { _rext_down; return 1; }
  assert_eq "$(jq -r .agent_session.value "$CEL_REX_STATE/widget-orch.json")" "$native"
  rex_agent_stop rex/session:test/block:test
  _rex_launch widget-orch claude "$RT/ws/repos/widget" widget 'env CEL_ROLE=orchestrator' >/dev/null
  assert_eq "$(jq 'has("agent_session")' "$CEL_REX_STATE/widget-orch.json")" false
  assert_eq "$(jq 'has("gateway_model")' "$CEL_REX_STATE/widget-orch.json")" false || { _rext_down; return 1; }
  _rext_down
}

# THE AGENT'S PATH IS THE PLANE'S, whoever launches it. The steward is a
# systemd user unit: its PATH is a login shell's plus mise and ~/.local/bin,
# never the owner's rc and its `cel shellenv`, so $CEL_ROOT/bin is not on it.
# ~/.local/bin is where a box keeps yq (cel setup); the suite's HOME is a
# scratch one, so the yq this run uses stands in there, as the box's does.
_rext_steward_path() {
  mkdir -p "$HOME/.local/bin" && { [ -e "$HOME/.local/bin/yq" ] || ln -s "$(command -v yq)" "$HOME/.local/bin/yq"; }
  printf '%s' "$RT/bin:$HOME/.local/bin:/usr/bin:/bin"
}
_rext_path_of_runtime() { # -> the launched runtime's PATH, once it has started
  local i
  for ((i=0;i<50;i++)); do [ -f "$CEL_REX_STATE/path" ] && break; sleep 0.1; done
  cat "$CEL_REX_STATE/path" 2>/dev/null
}
_rext_assert_plane_path() { # <runtime PATH>
  assert_eq "${1%%:*}" "$CEL_ROOT/bin" || return 1
  assert_contains ":$1:" ":$HOME/.local/bin:" || return 1
  assert_contains ":$1:" ":$RT/bin:" || return 1
  local dup; dup="$(tr : '\n' <<<"$1" | sort | uniq -d)"
  [ -z "$dup" ] || { echo "duplicated on the agent's PATH: $dup"; return 1; }
}

test_rex_launch_from_a_caller_without_the_plane_on_path_puts_it_first() {
  _rext_setup
  local out rc=0
  out="$(cd "$RT/ws" && PATH="$(_rext_steward_path)" cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; _rext_down; return 1; }
  _rext_assert_plane_path "$(_rext_path_of_runtime)" || { _rext_down; return 1; }
  _rext_down
}

# A RESUME IS A LAUNCH: after a Rex restart or the managed upgrade the steward
# runs the receipt's recorded line (_rex_relaunch, the real `cel`), and the
# agent it brings back gets its PATH from the same builder as any `cel agent start`.
test_rex_resume_by_the_steward_puts_the_plane_on_path_first() {
  _rext_setup
  export CEL_REGISTRY="$RT/registry.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/ws"}\n' "$RT" > "$CEL_REGISTRY"
  local out rc=0 f="$CEL_REX_STATE/widget-orch.json" old i
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; unset CEL_REGISTRY; _rext_down; return 1; }
  _rext_path_of_runtime >/dev/null
  assert_eq "$(jq -r '.relaunch | length > 1' "$f")" true || { unset CEL_REGISTRY; _rext_down; return 1; }
  # The server went away and took the runtime with it.
  old="$(jq -r .pid "$f")"; kill "$old"
  for ((i=0;i<50;i++)); do _rex_live "$f" || break; sleep 0.1; done
  rm -f "$CEL_REX_STATE/path"
  out="$(cd / && PATH="$(_rext_steward_path)" _rex_relaunch "$f" 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; unset CEL_REGISTRY; _rext_down; return 1; }
  _rext_assert_plane_path "$(_rext_path_of_runtime)" || { unset CEL_REGISTRY; _rext_down; return 1; }
  [ "$(jq -r .pid "$f")" != "$old" ] || { echo 'the resume did not relaunch the agent'; unset CEL_REGISTRY; _rext_down; return 1; }
  unset CEL_REGISTRY
  _rext_down
}

# ── each agent in a scope of its own ─────────────────────────────────────────
# 2026-11-21: one agent's test binary grew to 18 GB inside the Rex server's
# scope; the kernel killed it, and systemd then stopped that whole scope - the
# server and every agent. These stand in for systemd-run and systemctl, so the
# suite never reaches the live user manager.
# The systemctl stand-in answers show-environment with <rc>; a file
# `setprop.rc` in the state dir makes set-property exit with its contents, and
# `systemctl.hang` makes show-environment never answer.
_rext_scope_stubs() { # <rc of `systemctl --user show-environment`>
  cat > "$RT/bin/fake-systemd-run" <<'SH'
#!/bin/bash
printf '%s\n' "$@" > "$CEL_REX_STATE/systemd-run.args"
printf '%s' "$$" > "$CEL_REX_STATE/systemd-run.pid"
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do shift; done
shift
exec "$@"
SH
  cat > "$RT/bin/fake-systemctl" <<SH
#!/bin/bash
printf '%s\n' "\$*" >> "\$CEL_REX_STATE/systemctl.calls"
case "\$*" in
  *show-environment*) [ ! -e "\$CEL_REX_STATE/systemctl.hang" ] || exec sleep 30; exit ${1:-0} ;;
  *set-property*) [ ! -e "\$CEL_REX_STATE/setprop.rc" ] || exit "\$(cat "\$CEL_REX_STATE/setprop.rc")" ;;
esac
exit 0
SH
  chmod +x "$RT/bin/fake-systemd-run" "$RT/bin/fake-systemctl"
  printf 'MemTotal:       16777216 kB\nMemAvailable:    8388608 kB\nSwapTotal:       4194304 kB\n' > "$RT/meminfo"
  export CEL_AGENT_SYSTEMD_RUN="$RT/bin/fake-systemd-run" CEL_AGENT_SYSTEMCTL="$RT/bin/fake-systemctl" \
    CEL_MEMINFO="$RT/meminfo" CEL_CONFIG_FILE="$RT/config.yaml"
}
_rext_wait_runtime() {
  local i
  for ((i=0;i<50;i++)); do [ -f "$CEL_REX_STATE/observed" ] && return 0; sleep 0.1; done
  return 1
}

# Defaults from the box's RAM (16 GiB) and swap (4 GiB): one agent 40% of RAM
# and 25% of swap, every agent together 85% (hard) and 75% (throttle).
test_rex_launch_runs_the_agent_in_a_scope_of_its_own_under_cel_agents_slice() {
  _rext_setup
  _rext_scope_stubs 0
  local out rc=0 args
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; _rext_down; return 1; }
  _rext_wait_runtime || { echo 'the scoped runtime never started'; _rext_down; return 1; }
  args="$(cat "$CEL_REX_STATE/systemd-run.args" 2>/dev/null)"
  assert_contains "$args" "$(printf -- '--user\n--scope\n')" || { _rext_down; return 1; }
  assert_contains "$args" "$(printf -- '--slice\ncel-agents.slice\n')" || { _rext_down; return 1; }
  assert_contains "$args" "$(printf -- '--unit\ncel-agent-widget-orch-')" || { _rext_down; return 1; }
  assert_contains "$args" "$(printf -- '-p\nOOMPolicy=continue\n')" || { _rext_down; return 1; }
  assert_contains "$args" "$(printf -- '-p\nMemoryMax=6553M\n')" || { _rext_down; return 1; }
  assert_contains "$args" "$(printf -- '-p\nMemorySwapMax=1024M\n--\n/bin/bash\n')" || { _rext_down; return 1; }
  # The whole box's agents share one parent with its own ceiling.
  assert_contains "$(cat "$CEL_REX_STATE/systemctl.calls")" \
    '--user set-property --runtime cel-agents.slice MemoryMax=13926M MemoryHigh=12288M' || { _rext_down; return 1; }
  # systemd-run --scope execs in place: the process it put in the scope IS
  # the runtime the receipt names, so PID identity is unchanged.
  assert_eq "$(cat "$CEL_REX_STATE/systemd-run.pid")" "$(jq -r .pid "$CEL_REX_STATE/widget-orch.json")" || { _rext_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo 'receipt does not name the live runtime'; _rext_down; return 1; }
  _rext_down
}

test_rex_launch_without_a_user_manager_falls_back_to_the_server_cgroup_with_a_warning() {
  _rext_setup
  _rext_scope_stubs 1
  local out rc=0
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; _rext_down; return 1; }
  _rext_wait_runtime || { echo 'the fallback launch never started its runtime'; _rext_down; return 1; }
  assert_contains "$out" "widget-orch runs inside the Rex server's own cgroup (no systemd user manager answers)" || { _rext_down; return 1; }
  [ ! -e "$CEL_REX_STATE/systemd-run.args" ] || { echo 'systemd-run ran without a user manager'; _rext_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo 'fallback receipt does not name the live runtime'; _rext_down; return 1; }
  _rext_down
  # No systemd-run at all: the same fallback, saying so.
  _rext_setup
  _rext_scope_stubs 0
  export CEL_AGENT_SYSTEMD_RUN="$RT/bin/no-such-systemd-run"
  _rex_agent_scope widget-orch > "$RT/scope.out" 2>&1
  assert_eq "${#_REX_SCOPE[@]}" 0 || { _rext_down; return 1; }
  assert_contains "$(cat "$RT/scope.out")" '(systemd-run is not installed)' || { _rext_down; return 1; }
  _rext_down
}

test_rex_agent_scope_limits_and_oom_policy_follow_box_config() {
  _rext_setup
  _rext_scope_stubs 0
  cat > "$CEL_CONFIG_FILE" <<'YAML'
agent_memory:
  max_mb: 2048
  swap_max_mb: 0
  slice_max_mb: 8192
  slice_high_mb: 7168
  oom_policy: kill
YAML
  _rex_agent_scope widget-orch > "$RT/scope.out" 2>&1
  local words; words="$(printf '%s\n' "${_REX_SCOPE[@]}")"
  assert_contains "$words" "$(printf -- '-p\nOOMPolicy=kill\n-p\nMemoryMax=2048M\n-p\nMemorySwapMax=0M\n--')" || { _rext_down; return 1; }
  assert_contains "$(cat "$CEL_REX_STATE/systemctl.calls")" 'set-property --runtime cel-agents.slice MemoryMax=8192M MemoryHigh=7168M' || { _rext_down; return 1; }
  # A value that is not a whole number of MB, or an unknown policy, is the default.
  cat > "$CEL_CONFIG_FILE" <<'YAML'
agent_memory:
  max_mb: lots
  oom_policy: explode
YAML
  _rex_agent_scope widget-orch > "$RT/scope.out" 2>&1
  words="$(printf '%s\n' "${_REX_SCOPE[@]}")"
  assert_contains "$words" "$(printf -- '-p\nOOMPolicy=continue\n-p\nMemoryMax=6553M\n')" || { _rext_down; return 1; }
  # A throttle above the ceiling is no pair: both slice values are the defaults.
  cat > "$CEL_CONFIG_FILE" <<'YAML'
agent_memory:
  slice_max_mb: 8000
  slice_high_mb: 9000
YAML
  : > "$CEL_REX_STATE/systemctl.calls"
  _rex_agent_scope widget-orch > "$RT/scope.out" 2>&1
  assert_contains "$(cat "$CEL_REX_STATE/systemctl.calls")" 'set-property --runtime cel-agents.slice MemoryMax=13926M MemoryHigh=12288M' || { _rext_down; return 1; }
  _rext_down
}

# The box-wide ceiling is a second line of defence: a manager that refuses it
# (a bad value, no memory controller) still gives the agent its own scope.
test_rex_refused_slice_limits_warn_and_the_agent_still_gets_its_own_scope() {
  _rext_setup
  _rext_scope_stubs 0
  printf 1 > "$CEL_REX_STATE/setprop.rc"
  local out rc=0 args
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; _rext_down; return 1; }
  _rext_wait_runtime || { echo 'the scoped runtime never started'; _rext_down; return 1; }
  assert_contains "$out" "refused cel-agents.slice's limits (MemoryMax=13926M MemoryHigh=12288M) - widget-orch still gets a scope of its own" || { _rext_down; return 1; }
  args="$(cat "$CEL_REX_STATE/systemd-run.args" 2>/dev/null)"
  assert_contains "$args" "$(printf -- '--scope\n')" || { _rext_down; return 1; }
  assert_contains "$args" "$(printf -- '-p\nOOMPolicy=continue\n-p\nMemoryMax=6553M\n')" || { _rext_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-orch.json" || { echo 'receipt does not name the live runtime'; _rext_down; return 1; }
  _rext_down
}

# A wedged user manager cannot hang a launch: the call is bounded, and no
# answer is no manager.
test_rex_hung_user_manager_times_out_and_the_launch_still_goes_through() {
  _rext_setup
  _rext_scope_stubs 0
  : > "$CEL_REX_STATE/systemctl.hang"
  local out rc=0 started=$SECONDS
  out="$(cd "$RT/ws" && CEL_AGENT_MANAGER_TIMEOUT=1 cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; _rext_down; return 1; }
  [ $((SECONDS - started)) -lt 20 ] || { echo "the launch waited $((SECONDS - started))s on a hung manager"; _rext_down; return 1; }
  _rext_wait_runtime || { echo 'the launch never started its runtime'; _rext_down; return 1; }
  assert_contains "$out" "widget-orch runs inside the Rex server's own cgroup (no systemd user manager answers)" || { _rext_down; return 1; }
  [ ! -e "$CEL_REX_STATE/systemd-run.args" ] || { echo 'systemd-run ran against a hung manager'; _rext_down; return 1; }
  _rext_down
}

# A RESUME IS A LAUNCH: the steward's relaunch after a server restart puts the
# agent in a scope of its own too.
test_rex_resume_by_the_steward_runs_the_agent_in_its_own_scope() {
  _rext_setup
  _rext_scope_stubs 0
  export CEL_REGISTRY="$RT/registry.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/ws"}\n' "$RT" > "$CEL_REGISTRY"
  local out rc=0 f="$CEL_REX_STATE/widget-orch.json" old i
  out="$(cd "$RT/ws" && cmd_run orchestrator --repo widget --session-backend rex --fresh 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; unset CEL_REGISTRY; _rext_down; return 1; }
  _rext_wait_runtime || { unset CEL_REGISTRY; _rext_down; return 1; }
  old="$(jq -r .pid "$f")"; kill "$old"
  for ((i=0;i<50;i++)); do _rex_live "$f" || break; sleep 0.1; done
  rm -f "$CEL_REX_STATE/systemd-run.args" "$CEL_REX_STATE/systemd-run.pid" "$CEL_REX_STATE/observed"
  out="$(cd / && PATH="$(_rext_steward_path)" _rex_relaunch "$f" 2>&1)" || rc=$?
  [ "$rc" = 0 ] || { echo "$out"; unset CEL_REGISTRY; _rext_down; return 1; }
  _rext_wait_runtime || { echo 'the resume never started its runtime'; unset CEL_REGISTRY; _rext_down; return 1; }
  [ "$(jq -r .pid "$f")" != "$old" ] || { echo 'the resume did not relaunch the agent'; unset CEL_REGISTRY; _rext_down; return 1; }
  assert_contains "$(cat "$CEL_REX_STATE/systemd-run.args" 2>/dev/null)" "$(printf -- '--slice\ncel-agents.slice\n')" || { unset CEL_REGISTRY; _rext_down; return 1; }
  assert_eq "$(cat "$CEL_REX_STATE/systemd-run.pid")" "$(jq -r .pid "$f")" || { unset CEL_REGISTRY; _rext_down; return 1; }
  unset CEL_REGISTRY
  _rext_down
}

# The server's own scope keeps running when the kernel kills a process in it:
# a scope's default OOMPolicy is `stop`, which ended every agent on 2026-11-21.
test_rex_server_starts_in_its_own_scope_with_oom_policy_continue() {
  local words d
  d="$(mktemp -d)"
  export CEL_CONFIG_FILE="$d/none.yaml"
  words="$(_rex_server_start_argv running)"
  assert_contains "$words" "$(printf 'systemd-run\n--user\n--scope\n')" || return 1
  assert_contains "$words" "$(printf -- '--unit\ncel-rex-server-')" || return 1
  assert_contains "$words" "$(printf -- '-p\nOOMPolicy=continue\n--\n')" || return 1
  assert_contains "$words" "$(printf 'server\nstart\n--tailscale')" || return 1
  words="$(_rex_server_start_argv off)"
  case "$words" in *--tailscale*) echo 'a server that did not serve the tailnet came back serving it'; return 1 ;; esac
}

# rex.extra_listen in the box config: every server cel starts also listens on
# each endpoint, in order, after --tailscale.
test_rex_server_start_argv_appends_each_extra_listen() {
  local d words
  d="$(mktemp -d)"
  export CEL_CONFIG_FILE="$d/config.yaml"
  printf 'update:\n  channel: stable\n' > "$CEL_CONFIG_FILE"
  words="$(_rex_server_start_argv running)" || return 1
  assert_eq "$(tail -n 3 <<<"$words")" "$(printf 'server\nstart\n--tailscale')" || return 1
  printf 'rex:\n  extra_listen:\n    - tailnet://:7878\n' > "$CEL_CONFIG_FILE"
  words="$(_rex_server_start_argv running)" || return 1
  assert_eq "$(tail -n 5 <<<"$words")" "$(printf 'server\nstart\n--tailscale\n--extra-listen\ntailnet://:7878')" || return 1
  printf 'rex:\n  extra_listen:\n    - tailnet://:7878\n    - "http://[::1]:7979"\n' > "$CEL_CONFIG_FILE"
  words="$(_rex_server_start_argv off)" || return 1
  assert_eq "$(tail -n 6 <<<"$words")" "$(printf 'server\nstart\n--extra-listen\ntailnet://:7878\n--extra-listen\nhttp://[::1]:7979')"
}

# A value that is not one endpoint word refuses the start with a plain line,
# and a restore that finds no server starts none.
test_rex_server_start_refuses_a_bad_extra_listen() {
  local d out err rc bad
  d="$(mktemp -d)"
  export CEL_CONFIG_FILE="$d/config.yaml"
  for bad in '"tailnet://:7878; touch /tmp/x"' '"tailnet:// :7878"' '"$(id)"' '7878' '"tailnet://:7878`id`"'; do
    printf 'rex:\n  extra_listen:\n    - tailnet://:7878\n    - %s\n' "$bad" > "$CEL_CONFIG_FILE"
    rc=0; out="$(_rex_server_start_argv running 2>"$d/err")" || rc=$?
    assert_eq "$rc" 1 || { echo "accepted $bad"; return 1; }
    assert_eq "$out" "" || return 1
    assert_contains "$(cat "$d/err")" "Rex server start refused: rex.extra_listen in $CEL_CONFIG_FILE has" || return 1
  done
  printf 'rex:\n  extra_listen: tailnet://:7878\n' > "$CEL_CONFIG_FILE"
  rc=0; _rex_server_start_argv running >/dev/null 2>"$d/err" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$(cat "$d/err")" 'must be a list of Rex endpoints' || return 1
  _rex_server_status() { return 1; }
  _rex_server_start() { echo started >> "$d/calls"; }
  rc=0; out="$(_rex_server_ready running)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "$(printf 'server-failed\trex\t\tRex server start refused: rex.extra_listen')" || return 1
  [ ! -e "$d/calls" ] || { echo 'a refused start still started a server'; return 1; }
}

# cel doctor names each configured extra listener the running server has and
# warns, with the restart that applies it, for one it lacks.
test_rex_doctor_reports_extra_listeners_from_server_status() {
  local d out rc=0
  d="$(mktemp -d)"
  export CEL_CONFIG_FILE="$d/config.yaml"
  printf 'rex:\n  extra_listen:\n    - tailnet://:7878\n    - http://127.0.0.1:7979\n' > "$CEL_CONFIG_FILE"
  cat > "$d/status" <<'TXT'
you: uid 1000 over unix
endpoint: unix:///run/user/1000/rex/server.sock
listener: unix:///run/user/1000/rex/server.sock (unix, peer_credentials, primary)
listener: tailnet://:7878 at 192.0.2.10:7878, [2001:db8::10]:7878 (tailscale, tailscale_owner)
listener: login-server:///run/user/1000/rex/login-server.sock (unix, login_server)
sessions: 2
tailscale: running · rex.example.ts.net
TXT
  source "$CEL_ROOT/lib/doctor.sh"
  _rex_server_status_text() { cat "$d/status"; }
  out="$(doctor_rex_extra_listen_lines 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; return 1; }
  assert_contains "$out" 'Rex extra listener: tailnet://:7878 at 192.0.2.10:7878, [2001:db8::10]:7878 (tailscale, tailscale_owner)' || return 1
  assert_contains "$out" 'the Rex server is not listening on http://127.0.0.1:7979 (rex.extra_listen)' || return 1
  assert_contains "$out" "server stop && systemd-run --user --scope --quiet --collect --unit cel-rex-server-\$(date +%s) -p OOMPolicy=continue --" || return 1
  assert_contains "$out" 'server start --tailscale --extra-listen tailnet://:7878 --extra-listen http://127.0.0.1:7979' || return 1
  case "$out" in *'not listening on tailnet://'*) echo 'warned about a listener the server has'; return 1 ;; esac
  printf 'rex:\n  extra_listen:\n    - "tailnet://:7878 --exit-empty"\n' > "$CEL_CONFIG_FILE"
  rc=0; out="$(doctor_rex_extra_listen_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" 'Rex server start refused' || return 1
}

# A sandbox named for one launch (cel agent start --sandbox, in _REX_SANDBOX) is that
# launch's alone: the launch clears it, so the next launch from the same shell
# - even with the value left global and exported - runs its runtime here.
test_rex_launch_clears_the_sandbox_it_was_given() {
  _rext_setup
  local fr="$RT/fakeroot" rc=0 i
  mkdir -p "$fr/bin"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" > "$CEL_REX_STATE/attached"\nexec sleep 300\n' > "$fr/bin/cel"
  chmod +x "$fr/bin/cel"
  export _REX_SANDBOX=sb-one
  CEL_ROOT="$fr" _rex_launch sb-agent omp "$RT/ws/repos/widget" sb-agent "" > "$RT/out" 2>&1 || rc=$?
  [ "$rc" = 0 ] || { cat "$RT/out"; unset _REX_SANDBOX; _rext_down; return 1; }
  [ -z "${_REX_SANDBOX+set}" ] || { echo "the launch left _REX_SANDBOX=$_REX_SANDBOX behind"; unset _REX_SANDBOX; _rext_down; return 1; }
  ! env | grep -q '^_REX_SANDBOX=' || { echo 'the launch left _REX_SANDBOX in the environment'; _rext_down; return 1; }
  for ((i=0;i<50;i++)); do [ -s "$CEL_REX_STATE/attached" ] && break; sleep 0.1; done
  assert_eq "$(cat "$CEL_REX_STATE/attached" 2>/dev/null)" "sandbox attach sb-one --window" || { _rext_down; return 1; }
  _rex_launch plain-agent omp "$RT/ws/repos/widget" plain-agent "" > "$RT/out" 2>&1 || rc=$?
  [ "$rc" = 0 ] || { cat "$RT/out"; _rext_down; return 1; }
  _rext_wait_runtime || { echo 'the next launch did not start its runtime here'; _rext_down; return 1; }
  _rext_down
}

# THE MODEL OF EACH AGENT, as cel knows it: the model its conversation's newest assistant message names (what it
# runs now), else the --model its launch was given (its receipt's relaunch line), else none. An agent with neither
# says null, never a guess.
test_rex_agent_list_json_says_each_agents_model() {
  _rext_setup
  _rext_herdr_down
  local out pid start S="$RT/sessions"
  mkdir -p "$S"
  printf '%s\n' '{"type":"message","message":{"role":"user","content":"hi"}}' \
    '{"type":"message","message":{"role":"assistant","model":"claude-opus-5-5","content":[{"type":"text","text":"ok"}]}}' \
    > "$S/orch.jsonl"
  sleep 300 & pid=$!; start="$(_rex_pid_start "$pid")"
  jq -n --arg n widget-orch --arg cwd "$RT/ws/repos/widget" --arg ws "$RT/ws" --arg s "$S/orch.jsonl" \
    --argjson pid "$pid" --arg start "$start" \
    '{name:$n,agent:"omp",cwd:$cwd,role:"solo",workspace:$ws,backend:"rex",rex_session:"session:w",rex_block:"block:w",
      rex_scope:"session",pane_id:"rex/session:w/block:w",pid:$pid,pid_start:$start,agent_status:"idle",
      agent_session:{value:$s},relaunch:["agent","start","orchestrator","--model","celgw/omp/claude-sonnet-5-5"]}' \
    > "$CEL_REX_STATE/widget-orch.json"
  sleep 300 & pid=$!; start="$(_rex_pid_start "$pid")"
  jq -n --arg n widget-lane --arg cwd "$RT/ws/repos/widget" --arg ws "$RT/ws" \
    --argjson pid "$pid" --arg start "$start" \
    '{name:$n,agent:"omp",cwd:$cwd,role:"solo",workspace:$ws,backend:"rex",rex_session:"session:l",rex_block:"block:l",
      rex_scope:"session",pane_id:"rex/session:l/block:l",pid:$pid,pid_start:$start,agent_status:"idle",
      relaunch:["agent","start","solo","--lane","l","--model","celgw/omp/claude-sonnet-5-5"]}' \
    > "$CEL_REX_STATE/widget-lane.json"
  sleep 300 & pid=$!; start="$(_rex_pid_start "$pid")"
  jq -n --arg n widget-idle --arg cwd "$RT/ws/repos/widget" --arg ws "$RT/ws" \
    --argjson pid "$pid" --arg start "$start" \
    '{name:$n,agent:"omp",cwd:$cwd,role:"solo",workspace:$ws,backend:"rex",rex_session:"session:i",rex_block:"block:i",
      rex_scope:"session",pane_id:"rex/session:i/block:i",pid:$pid,pid_start:$start,agent_status:"idle"}' \
    > "$CEL_REX_STATE/widget-idle.json"
  sleep 300 & pid=$!; start="$(_rex_pid_start "$pid")"
  jq -n --arg n widget-sbx --arg cwd "$RT/ws/repos/widget" --arg ws "$RT/ws" \
    --argjson pid "$pid" --arg start "$start" \
    '{name:$n,agent:"omp",cwd:$cwd,role:"solo",workspace:$ws,backend:"rex",rex_session:"session:s",rex_block:"block:s",
      rex_scope:"session",pane_id:"rex/session:s/block:s",pid:$pid,pid_start:$start,agent_status:"idle",sandbox:"sbx-1",
      relaunch:["agent","start","solo","--sandbox","sbx-1","--sandbox-models","celgw/omp/claude-haiku-5-5,celgw/omp/gpt-x"]}' \
    > "$CEL_REX_STATE/widget-sbx.json"
  sleep 300 & pid=$!; start="$(_rex_pid_start "$pid")"
  jq -n --arg n widget-prof --arg cwd "$RT/ws/repos/widget" --arg ws "$RT/ws" \
    --argjson pid "$pid" --arg start "$start" \
    '{name:$n,agent:"omp",cwd:$cwd,role:"solo",workspace:$ws,backend:"rex",rex_session:"session:p",rex_block:"block:p",
      rex_scope:"session",pane_id:"rex/session:p/block:p",pid:$pid,pid_start:$start,agent_status:"idle",
      relaunch:["agent","start","solo","--profile","astra"]}' \
    > "$CEL_REX_STATE/widget-prof.json"
  printf 'profiles:\n  astra: {runtime: omp, model: "celgw/omp/gpt-6-astra"}\n' >> "$RT/ws/workspace.yaml"
  out="$(cd "$RT/ws" && "$CEL_ROOT/bin/cel" agent list --json --resources 2>&1)" || { echo "$out"; _rext_down; return 1; }
  # every row shows the bare id: the gateway prefix a launch names is not part of it
  assert_eq "$(jq -c '[.result.agents[] | [.name, .model]] | sort' <<<"$out")" \
    '[["widget-idle",null],["widget-lane","claude-sonnet-5-5"],["widget-orch","claude-opus-5-5"],["widget-prof","gpt-6-astra"],["widget-sbx","claude-haiku-5-5"]]' \
    || { echo "$out"; _rext_down; return 1; }
  _rext_down
}
