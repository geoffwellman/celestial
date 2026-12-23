# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/lib/serve.sh"   # _serve_dir_owner, as the steward asks it
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"
source "$CEL_ROOT/tests/lib/ports.sh"
# The last commit whose process steps were bash.
SP_BASE=adc99449d2f84182f76ebd1a0e7a397c7413efdd

# THE PROCESS STEPS (rust/crates/cel-steward/src/steps/memory.rs, procs.rs),
# run as `cel steward --step memory|orphans|orphan_servers|suite_lock|
# build_daemons` against a fixture box. What other bash decides is a fixture
# here, through the bridge's suite seam (CEL_BRIDGE_TEST_STUBS); the /proc the
# steps read is a fixture tree (CEL_SERVE_PROC_ROOT, CEL_PROC); what was said
# is read back from the mailboxes.
_step() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step "$1"; }
_rows() { jq -c 'select(.from == "steward")' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null | wc -l | tr -d ' '; }
# Every message the steward left, one line each: "<to> <workspace>\t<message>".
_sent() {
  local f w
  for f in "$CEL_INBOX_DIR"/*.jsonl; do
    [ -f "$f" ] || continue
    w="${f##*/}"; w="${w%.jsonl}"
    jq -r --arg w "$w" 'select(.from == "steward") | "\(.to) \($w)\t\(.message)"' "$f"
  done
}
_sent_to() { _sent | grep -c "^$1 " || true; }
_refuse() { # <ws> - its mailbox refuses every send
  [ -e "$CEL_INBOX_DIR/$1.jsonl" ] || : > "$CEL_INBOX_DIR/$1.jsonl"
  chmod 444 "$CEL_INBOX_DIR/$1.jsonl"
}
_accept() { chmod 644 "$CEL_INBOX_DIR/$1.jsonl"; }

# --- memory --------------------------------------------------------------------
# The walk itself is proved in tests/memory.test.sh against a real process,
# the box guard's line and sentence in tests/boxguard.test.sh; here the
# question is what the steward says about them, and to whom.
_mb_box() { # <total-kb> <available-kb>
  sp_setup || return 1
  mkdir -p "$SP_FX/alpha/products/bundle" "$SP_FX/alpha/.cel"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}, {name: gadget}]\nproducts:\n  - name: bundle\n    repos: [widget, gadget]\n' \
    > "$SP_FX/alpha/workspace.yaml"
  export CEL_MEMINFO="$SP_FX/meminfo" CEL_GC_IDLE_STOP_LAST="$SP_FX/gc-idle-stop-last.txt"
  _mb_mem "$1" "$2"
  # The bundle orchestrator's tree: one process of 800M PSS in its directory,
  # as the step sums it; the bash side of a parity case is told the same by
  # its mem_tree_rss_mb stub.
  export CEL_PROC="$SP_FX/proc"
  local u; u="$(id -u)"
  mkdir -p "$CEL_PROC/4100"
  printf 'Name:\tomp\nUid:\t%s\t%s\t%s\t%s\nVmRSS:\t2097152 kB\n' "$u" "$u" "$u" "$u" > "$CEL_PROC/4100/status"
  printf 'Rss:\t2097152 kB\nPss:\t819200 kB\n' > "$CEL_PROC/4100/smaps_rollup"
  ln -s "$SP_FX/alpha/products/bundle" "$CEL_PROC/4100/cwd"
  cat > "$SP_STUBS" <<'EOF'
mem_tree_snapshot() { :; }
mem_tree_snapshot_clear() { :; }
mem_tree_rss_mb() { case "$1" in *products/bundle*) printf 800 ;; *) printf 0 ;; esac; }
serve_list_json() { cat "$SP_FX/servers.json" 2>/dev/null || printf '[]'; }
serve_adopt_json() { cat "$SP_FX/unledgered.json" 2>/dev/null || printf '[]'; }
orphans_list() { cat "$SP_FX/orphans.tsv" 2>/dev/null; return 0; }
boxguard_pressure() { [ -e "$SP_FX/pressure" ]; }
boxguard_top_trees() { cat "$SP_FX/top.tsv" 2>/dev/null; return 0; }
boxguard_warning_text() { printf 'box memory under the warning line: 1.0 GB free, swap 90%% (fixture) - %s.\n' "${1:-no idle agent was stoppable}"; }
EOF
}
_mb_mem() { printf 'MemTotal:       %s kB\nMemAvailable:   %s kB\n' "$1" "$2" > "$CEL_MEMINFO"; }
_mb_said_to() { # <mailbox> -> how many words about pressure it got
  jq -s --arg t "$1" '[.[] | select(.from == "steward" and .to == $t and ((.message // "") | startswith("steward: box memory under")))] | length' \
    "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null || echo 0
}

# 1.2 GB of 24 available is minutes from the kernel choosing what dies. One
# blocked item, naming the trees and the servers worth doing something about.
test_steward_raises_one_blocker_when_the_box_runs_out_of_memory() {
  _mb_box 25165824 1258291 || { sp_teardown; return 1; }
  printf '%s\n' '[{"name":"preview-demo","unit":"cel-serve-preview-demo","owner":"bundle-orch","memory_mb":880}]' > "$SP_FX/servers.json"
  local i
  for i in 1 2 3; do _step memory >/dev/null 2>&1; done
  local open; open="$(cmd_inbox open --for root --workspace alpha)"
  assert_eq "$(printf '%s\n' "$open" | grep -c 'box memory low')" "1" || { sp_teardown; return 1; }
  assert_contains "$open" "1.2G of 24G available" || { sp_teardown; return 1; }
  assert_contains "$open" "bundle-orch 800M" || { sp_teardown; return 1; }
  assert_contains "$open" "Top servers: preview-demo 880M[bundle-orch]" || { sp_teardown; return 1; }
  sp_teardown
}

# HYSTERESIS, deliberately: raised under 10% and cleared at 15%, so a box
# hovering on one threshold does not post and resolve the same item every tick.
test_steward_clears_the_memory_blocker_only_when_headroom_really_returns() {
  _mb_box 25165824 1258291 || { sp_teardown; return 1; }
  _step memory >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "box memory low" || { sp_teardown; return 1; }
  _mb_mem 25165824 3019898      # 12%: the item stands
  _step memory >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "box memory low" || { sp_teardown; return 1; }
  _mb_mem 25165824 5033164      # 20%: gone, and said to have gone
  _step memory >/dev/null 2>&1
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" "" || { sp_teardown; return 1; }
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "cleared: box memory is back to 4.8G of 24G available" || { sp_teardown; return 1; }
  sp_teardown
}

# A box that cannot be measured is not a box in crisis.
test_steward_says_nothing_about_a_box_it_cannot_measure() {
  _mb_box 25165824 1258291 || { sp_teardown; return 1; }
  export CEL_MEMINFO=/nonexistent/meminfo
  : > "$SP_FX/pressure"
  local out; out="$(_step memory 2>/dev/null)"
  assert_eq "$out" "" || { sp_teardown; return 1; }
  assert_eq "$(cmd_inbox open --for root --workspace alpha)" "" || { sp_teardown; return 1; }
  sp_teardown
}

# Orphans have no pane to be named under, so the largest trees count them as
# one tree of their own.
test_steward_memory_names_the_orphans_as_one_tree() {
  _mb_box 25165824 1258291 || { sp_teardown; return 1; }
  printf 'watcher\t1\t8000\t10\t/w\tcel inbox watch\nfixture\t2\t400000\t10\t/w\tsh\n' > "$SP_FX/orphans.tsv"
  _step memory >/dev/null 2>&1
  assert_contains "$(cmd_inbox open --for root --workspace alpha)" "the largest trees: bundle-orch 800M, orphans 398M." || { sp_teardown; return 1; }
  sp_teardown
}

# THE WARNING LINE: every product's orchestrator hears it once on entering
# pressure, with what gc already stopped and the biggest worktrees, and not
# again until the box has recovered and fallen back in.
test_steward_tells_the_orchestrators_once_per_pressure_condition() {
  _mb_box 25165824 8000000 || { sp_teardown; return 1; }
  : > "$SP_FX/pressure"
  printf '2048\t%s/.herdr/worktrees/widget/WG-1\n' "$HOME" > "$SP_FX/top.tsv"
  printf 'bundle-pr-7-review\n' > "$CEL_GC_IDLE_STOP_LAST"
  local out; out="$(_step memory 2>/dev/null)"
  assert_contains "$out" "gc closed finished reviewers: bundle-pr-7-review. Biggest worktrees: widget/WG-1 2.0G." || { sp_teardown; return 1; }
  assert_eq "$(_mb_said_to bundle-orch)" 1 || { sp_teardown; return 1; }
  _step memory >/dev/null 2>&1
  assert_eq "$(_mb_said_to bundle-orch)" 1 || { sp_teardown; return 1; }
  rm -f "$SP_FX/pressure"; _step memory >/dev/null 2>&1
  [ ! -e "$SP_FX/steward/mem-pressure.on" ] || { echo "the condition outlived the pressure"; sp_teardown; return 1; }
  : > "$SP_FX/pressure"; _step memory >/dev/null 2>&1
  assert_eq "$(_mb_said_to bundle-orch)" 2 || { sp_teardown; return 1; }
  sp_teardown
}

test_memory_rust_matches_the_bash() {
  _mb_box 25165824 1258291 || { sp_teardown; return 1; }
  printf '%s\n' '[{"name":"preview-demo","owner":"bundle-orch","memory_mb":880},{"unit":"cel-serve-x","owner":"w","memory_mb":20}]' > "$SP_FX/servers.json"
  printf '%s\n' '[{"pid":4242,"memory_mb":1200},{"pid":4243,"memory_mb":5}]' > "$SP_FX/unledgered.json"
  printf 'watcher\t1\t8000\t10\t/w\tcel inbox watch\n' > "$SP_FX/orphans.tsv"
  sp_save; sp_case low memory
  sp_restore; _step memory >/dev/null 2>&1; _mb_mem 25165824 3019898
  sp_save; sp_case holding memory
  sp_restore; _step memory >/dev/null 2>&1; _mb_mem 25165824 5033164
  sp_save; sp_case recovered memory
  sp_restore; rm -f "$CEL_MEMINFO"; : > "$SP_FX/pressure"
  sp_save; sp_case unmeasured memory
  sp_restore; _mb_mem 25165824 8000000; : > "$SP_FX/pressure"
  printf '2048\t%s/.herdr/worktrees/widget/WG-1\n512\t/elsewhere/x\n' "$HOME" > "$SP_FX/top.tsv"
  printf 'bundle-pr-7-review\n\nwidget-pr-9-review\n' > "$CEL_GC_IDLE_STOP_LAST"
  sp_save; sp_case pressure memory
  sp_restore; _step memory >/dev/null 2>&1
  sp_save; sp_case pressure_again memory
  sp_restore; rm -f "$SP_FX/pressure"
  sp_save; sp_case calm memory
  local c
  for c in low holding recovered unmeasured pressure pressure_again calm; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_contains "$(sp_got low mail)" "Top servers: pid:4242 1200M[unledgered],preview-demo 880M[bundle-orch] cel-serve-x 20M[w],pid:4243 5M[unledgered]" || { sp_teardown; return 1; }
  assert_contains "$(sp_got recovered mail)" "cleared: box memory is back to" || { sp_teardown; return 1; }
  assert_contains "$(sp_got pressure mail)" "gc closed finished reviewers: bundle-pr-7-review;widget-pr-9-review" || { sp_teardown; return 1; }
  assert_contains "$(sp_got pressure state)" "== mem-pressure.on" || { sp_teardown; return 1; }
  sp_teardown
}

# --- orphans -------------------------------------------------------------------
# The memory sweep groups by pane, so watchers, fixtures and shells with no
# pane never appear in it. The orphan sweep reaps them and says so ONCE: one
# rolled-up line, to the box's first workspace, again only when it changes.
_or_box() {
  sp_setup || return 1
  mkdir -p "$SP_FX/alpha" "$SP_FX/proc"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}]\n' > "$SP_FX/alpha/workspace.yaml"
  export CEL_PROC="$SP_FX/proc" CEL_ORPHAN_GRACE=1
  OR_PIDS=()
}
_or_down() { [ "${#OR_PIDS[@]}" -eq 0 ] || kill -9 "${OR_PIDS[@]}" 2>/dev/null || true; sp_teardown; }
_or_proc() { # <cwd> <rss-kb> <argv...> - one live process the fixture /proc lists
  local w cwd="$1" rss="$2" d; shift 2
  sleep 60 & w=$!; OR_PIDS+=("$w")
  d="$SP_FX/proc/$w"; mkdir -p "$d"
  printf 'Name:\tbash\nPPid:\t1\nUid:\t%s\t%s\t%s\t%s\nVmRSS:\t%s kB\n' "$(id -u)" "$(id -u)" "$(id -u)" "$(id -u)" "$rss" > "$d/status"
  ln -sfn "$cwd" "$d/cwd"
  printf '%s\0' "$@" > "$d/cmdline"
}
_or_watcher() { _or_proc "$SP_FX" "${1:-8000}" cel inbox watch --for root; }

test_steward_reaps_orphans_and_reports_one_rolled_up_line() {
  _or_box || { _or_down; return 1; }
  _or_watcher
  _or_proc "$SP_FX/gone" 2000 /bin/sh "$SP_FX/gone/bin/long-running"
  local out; out="$(_step orphans 2>/dev/null)"
  assert_contains "$out" "reaped 2 orphans (1 watcher, 1 fixture)" || { _or_down; return 1; }
  assert_eq "$(_sent | grep -c 'reaped 2 orphans')" 1 || { _or_down; return 1; }
  local p alive=0; for p in "${OR_PIDS[@]}"; do wait "$p" 2>/dev/null || true; ! kill -0 "$p" 2>/dev/null || alive=1; done
  assert_eq "$alive" 0 || { _or_down; return 1; }
  _or_down
}

# NOTHING TO SAY IS SAID BY SAYING NOTHING.
test_steward_orphan_sweep_is_silent_when_it_reaped_nothing() {
  _or_box || { _or_down; return 1; }
  local out; out="$(_step orphans 2>/dev/null)"
  assert_eq "$out" "" || { _or_down; return 1; }
  assert_eq "$(_sent)" "" || { _or_down; return 1; }
  _or_down
}

# THE ORPHANS ARE THE BOX'S: the first registered workspace hears it, only.
test_steward_reports_orphan_reaps_once_per_box() {
  _or_box || { _or_down; return 1; }
  mkdir -p "$SP_FX/beta"
  printf 'name: beta\nrepos: [{name: gizmo}]\n' > "$SP_FX/beta/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$SP_FX" "$SP_FX" > "$CEL_REGISTRY"
  _or_watcher
  _step orphans >/dev/null 2>&1
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "reaped 1 orphan (1 watcher)" || { _or_down; return 1; }
  assert_eq "$(cmd_inbox read --for root --workspace beta --all)" "" || { _or_down; return 1; }
  _or_down
}

# AND ONLY WHEN IT CHANGES: another reap of the same shape - whatever its
# size - says nothing new; a reap of a different shape does.
test_steward_reports_an_unchanged_orphan_reap_once() {
  _or_box || { _or_down; return 1; }
  _or_watcher 8000; _step orphans >/dev/null 2>&1
  rm -rf "$SP_FX/proc"; mkdir -p "$SP_FX/proc"
  _or_watcher 3000; _step orphans >/dev/null 2>&1
  assert_eq "$(_rows)" 1 || { _or_down; return 1; }
  rm -rf "$SP_FX/proc"; mkdir -p "$SP_FX/proc"
  _or_watcher; _or_watcher; _step orphans >/dev/null 2>&1
  assert_eq "$(_rows)" 2 || { _or_down; return 1; }
  assert_contains "$(jq -r 'select(.from == "steward") | .message' "$CEL_INBOX_DIR/alpha.jsonl" | tail -n1)" "reaped 2 orphans (2 watchers) - " || { _or_down; return 1; }
  _or_down
}

# Parity: what is an orphan and how one is killed are lib/orphans.sh's (the
# fixture's list here, and a kill that only records), so both sides kill
# nothing real.
test_orphans_rust_matches_the_bash() {
  _or_box || { _or_down; return 1; }
  cat > "$SP_STUBS" <<'EOF'
orphans_list() { cat "$SP_FX/orphans.tsv" 2>/dev/null; return 0; }
_orphans_kill() { printf '%s %s\n' "$1" "$2" >> "$SP_FX/steward/killed"; }
EOF
  sp_save; sp_case none orphans
  printf 'watcher\t11\t8000\t10\t/w\tcel inbox watch\nfixture\t12\t400000\t10\t/gone\tsh x\nshell\t13\t100\t9\t/w\t-bash\n' > "$SP_FX/orphans.tsv"
  sp_save; sp_case reaped orphans
  sp_restore; _step orphans >/dev/null 2>&1; sed -i 's/400000/300000/' "$SP_FX/orphans.tsv"
  sp_save; sp_case same_shape orphans
  sp_restore; printf 'runner\t14\t9000\t10\t/w\tbun test\n' >> "$SP_FX/orphans.tsv"
  sp_save; sp_case new_shape orphans
  local c
  for c in none reaped same_shape new_shape; do sp_same "$c" || { _or_down; return 1; }; done
  assert_contains "$(sp_got reaped state)" "fixture 12" || { _or_down; return 1; }
  assert_contains "$(sp_got reaped mail)" "steward: reaped 3 orphans (1 watcher, 1 fixture, 1 shell) - processes with no owner" || { _or_down; return 1; }
  assert_contains "$(sp_got new_shape mail)" '"kind":"update"' || { _or_down; return 1; }
  _or_down
}

# --- orphaned test servers -------------------------------------------------------
# A pages or dash server in a worktree with no agent holds a port and memory
# while nothing names it: named with pid and port, reaped once over an hour
# old. A worktree with an agent keeps its servers; servers outside the
# worktree root are the box's own services; an unreadable roster reaps none.
_os_box() {
  sp_setup || return 1
  export CEL_WORKTREE_ROOT="$SP_FX/worktrees" CEL_SERVE_PROC_ROOT="$SP_FX/proc"
  OS_WT="$CEL_WORKTREE_ROOT/widget-WG-1-x"
  mkdir -p "$OS_WT" "$SP_FX/proc"
  printf '100000.00 1.00\n' > "$SP_FX/proc/uptime"
  OS_PID=""
}
_os_down() { [ -z "$OS_PID" ] || kill -9 "$OS_PID" 2>/dev/null || true; sp_teardown; }
_os_server() { # <pid> <age-seconds> <cwd> - a pages server in the fixture /proc
  local d="$SP_FX/proc/$1" u; u="$(id -u)"; mkdir -p "$d"
  printf 'Name:\tnode\nUid:\t%s\t%s\t%s\t%s\n' "$u" "$u" "$u" "$u" > "$d/status"
  printf '%s\0' node "$CEL_ROOT/tools/pages/server.mjs" --port 4319 > "$d/cmdline"
  ln -sfn "$3" "$d/cwd"
  printf '%s (node) S 1 %s 0 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 %s 0 0\n' "$1" "$1" "$(( (100000 - $2) * $(getconf CLK_TCK) ))" > "$d/stat"
  # what lib/steward.sh's pgrep and ps listed, for the bash side of a parity case
  printf '%s %s %s %s\n' "$1" "$2" 4319 "$3" >> "$SP_FX/server-procs"
}
_os_live() { sleep 60 & OS_PID=$!; _os_server "$OS_PID" "$@"; }
_os_roster() { # [cwd]: the agents herdr names
  if [ -n "${1:-}" ]; then printf '{"result":{"agents":[{"name":"w","pane_id":"p1","agent_status":"idle","cwd":"%s"}]}}\n' "$1"
  else printf '{"result":{"agents":[]}}\n'; fi > "$SP_ROSTER"
}

test_orphan_sweep_names_a_server_whose_worktree_has_no_agent() {
  _os_box || { _os_down; return 1; }
  _os_live 300 "$OS_WT"; _os_roster
  local out; out="$(_step orphan_servers 2>/dev/null)"
  assert_contains "$out" "orphaned test server pid $OS_PID (port 4319, 5m old) in $OS_WT - its worktree has no agent" || { _os_down; return 1; }
  kill -0 "$OS_PID" 2>/dev/null || { echo "a young server was killed"; _os_down; return 1; }
  _os_down
}

test_orphan_sweep_reaps_a_server_older_than_an_hour() {
  _os_box || { _os_down; return 1; }
  _os_live 7200 "$OS_WT"; _os_roster
  local out; out="$(_step orphan_servers 2>/dev/null)"
  wait "$OS_PID" 2>/dev/null || true
  assert_contains "$out" "reaped orphaned test server pid $OS_PID (port 4319, 120m old)" || { _os_down; return 1; }
  ! kill -0 "$OS_PID" 2>/dev/null || { echo "an orphaned server survived"; _os_down; return 1; }
  _os_down
}

test_orphan_sweep_leaves_a_server_whose_worktree_still_has_an_agent() {
  _os_box || { _os_down; return 1; }
  _os_live 7200 "$OS_WT/sub"; mkdir -p "$OS_WT/sub"; _os_roster "$OS_WT"
  assert_eq "$(_step orphan_servers 2>/dev/null)" "" || { _os_down; return 1; }
  kill -0 "$OS_PID" 2>/dev/null || { _os_down; return 1; }
  _os_down
}

test_orphan_sweep_never_touches_a_server_outside_the_worktree_root() {
  _os_box || { _os_down; return 1; }
  _os_live 7200 "$CEL_ROOT"; _os_roster
  assert_eq "$(_step orphan_servers 2>/dev/null)" "" || { _os_down; return 1; }
  kill -0 "$OS_PID" 2>/dev/null || { _os_down; return 1; }
  _os_down
}

test_steward_failed_roster_cannot_reap_orphan_servers() {
  _os_box || { _os_down; return 1; }
  _os_live 7200 "$OS_WT"
  printf '{}\n' > "$SP_ROSTER"
  # The tick's own roster load says it could not read the roster (as the bash
  # tick's agent_list did); the step itself, as the bash step, says nothing.
  local out; out="$(_step orphan_servers 2>/dev/null)"
  assert_eq "$(printf '%s\n' "$out" | grep -c 'orphaned\|reaped' || true)" 0 || { _os_down; return 1; }
  kill -0 "$OS_PID" 2>/dev/null || { echo 'reaped a server on unknown agent presence'; _os_down; return 1; }
  _os_down
}

test_orphan_servers_rust_matches_the_bash() {
  _os_box || { _os_down; return 1; }
  printf '_steward_server_procs() { cat "$SP_FX/server-procs" 2>/dev/null; }\n' > "$SP_STUBS"
  _os_server 4194201 300 "$OS_WT"; _os_server 4194202 900 "$CEL_ROOT"; _os_roster
  sp_save; sp_case young orphan_servers
  sp_restore; _os_roster "$OS_WT"
  sp_save; sp_case owned orphan_servers
  sp_restore; printf '{"result":{"agents":[{"cwd":3}]}}\n' > "$SP_ROSTER"
  sp_save; sp_case unreadable_cwd orphan_servers
  sp_restore; printf 'garbage\n' > "$SP_ROSTER"
  sp_save; sp_case no_roster orphan_servers
  local c
  for c in young owned unreadable_cwd no_roster; do sp_same "$c" || { _os_down; return 1; }; done
  assert_contains "$(sp_got young out)" "orphaned test server pid 4194201 (port 4319, 5m old)" || { _os_down; return 1; }
  _os_down
}

# --- the suite lock ----------------------------------------------------------------
# THE QUEUE IS VISIBLE OR IT IS A HANG. A suite held far longer than any takes
# is the one case worth a word to root; the steward never kills it. Who has it
# is the KERNEL's answer: /proc/locks and the holder's fdinfo, never the lock
# file's first line. A real process holds the real fixture lock (outside the
# saved box, so the hold survives a restore); a fixture /proc says who holds
# it, since when and where.
_sl_box() {
  sp_setup || return 1
  local X="$SP_FX"
  mkdir -p "$X/alpha/.cel" "$X/beta/.cel" "$X/proc" "$X/elsewhere"
  # two workspaces, alpha first: root of the FIRST hears about a box-wide lock
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$X" "$X" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}]\n' > "$X/alpha/workspace.yaml"
  printf 'name: beta\nrepos: [{name: gadget}]\n' > "$X/beta/workspace.yaml"
  export CEL_SUITE_LOCK="$T/suite.lock" CEL_SERVE_PROC_ROOT="$X/proc"
  printf 'cpu  1 2 3 4\nbtime %s\n' "$(( $(date +%s) - 864000 ))" > "$X/proc/stat"
  : > "$X/proc/locks"
  holder=""
}
_sl_down() { _sl_free; sp_teardown; }
_sl_hold() { # -> sets holder: a live process holding the real fixture lock
  # THE HOLDER IS A LIVE FLOCK PROCESS. The kernel lists a lock by its owner, and a fence's pid
  # namespace does not list one whose owner has exited (an fd-form `flock` takes the lock and ends
  # at once), so the fixture could not name its key. `flock -o` keeps the descriptor with the flock
  # process alone, so killing it frees the lock and what the sleep runs holds none of it.
  flock -o "$CEL_SUITE_LOCK" sleep 30 &
  holder=$!
  local i=0
  while flock -n "$CEL_SUITE_LOCK" -c true >/dev/null 2>&1; do sleep 0.1; i=$((i+1)); [ "$i" -lt 50 ] || break; done
}
_sl_free() { [ -z "$holder" ] || { kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; }; holder=""; return 0; }
# The lock as the kernel names it - "maj:min:inode" - from its own /proc/locks.
_sl_key() {
  local ino; ino="$(stat -c %i "$CEL_SUITE_LOCK")"
  awk -v i="$ino" '{ k = ($2 == "->") ? $7 : $6; n = split(k, a, ":"); if (n == 3 && a[3] == i) { print k; exit } }' /proc/locks
}
# SL_TYPE (default FLOCK) and SL_KEY (default the kernel's maj:min:ino)
# override the lock line the fixture fdinfo and /proc/locks carry.
_sl_proc() { # <pid> <started-secs-ago> <cwd> <argv...> - a fixture process holding the lock on fd 3
  local pid="$1" ago="$2" cwd="$3" d="$CEL_SERVE_PROC_ROOT/$1" clk btime; shift 3
  clk="$(getconf CLK_TCK)"
  btime="$(awk '/^btime/ {print $2}' "$CEL_SERVE_PROC_ROOT/stat")"
  mkdir -p "$d/fd" "$d/fdinfo"
  printf '%s (%s) S 1 %s 0 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 %s 0 0\n' \
    "$pid" "${1##*/}" "$pid" "$(( ($(date +%s) - ago - btime) * clk ))" > "$d/stat"
  printf '%s\n' "${1##*/}" > "$d/comm"
  printf '%s\0' "$@" > "$d/cmdline"
  ln -sfn "$cwd" "$d/cwd"
  ln -sfn "$(readlink -f "$CEL_SUITE_LOCK")" "$d/fd/3"
  printf 'pos:\t0\nflags:\t02102001\nlock:\t1: %s  ADVISORY  WRITE %s %s 0 EOF\n' "${SL_TYPE:-FLOCK}" "$pid" "${SL_KEY:-$(_sl_key)}" > "$d/fdinfo/3"
}
_sl_lists() { # <pid> [->] - a /proc/locks line for the lock, a waiter's with ->
  printf '1: %s%s  ADVISORY  WRITE %s %s 0 EOF\n' "${2:+$2 }" "${SL_TYPE:-FLOCK}" "$1" "${SL_KEY:-$(_sl_key)}" >> "$CEL_SERVE_PROC_ROOT/locks"
}
_sl_start_of() { # <pid> -> its start tick in the fixture /proc, as tests/run.sh records it
  local s; s="$(cat "$CEL_SERVE_PROC_ROOT/$1/stat")"; s="${s##*) }"
  printf '%s' "$(printf '%s\n' "$s" | awk '{print $20}')"
}
_sl_record() { # <pid> <start> [secs-ago] - the holder record tests/run.sh writes
  printf 'pid=%s\nstart=%s\nagent=beta-orch\nworkspace=beta\nworktree=/w/beta-checkout\nfiles=gc.test.sh steward.test.sh\nsince=%s\n' \
    "$1" "$2" "$(( $(date +%s) - ${3:-1860} ))" > "$CEL_SUITE_LOCK.holder"
}
_sl() { _step suite_lock >/dev/null 2>&1; }

test_steward_reports_a_suite_lock_held_past_the_warning_and_clears_it() {
  _sl_box || { _sl_down; return 1; }
  _sl_hold
  _sl_proc "$holder" $((31 * 60)) "$SP_FX/elsewhere" sleep 30
  _sl_lists "$holder"
  # three ticks, one item: a suite that takes an hour is still there in five minutes
  _sl; _sl; _sl
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'suite lock held' || true)" "1" || { _sl_down; return 1; }
  assert_contains "$mail" "by pid $holder (sleep 30) in $SP_FX/elsewhere" || { _sl_down; return 1; }
  assert_contains "$mail" "31m" || { _sl_down; return 1; }
  # no holder record, in no workspace: root of the first workspace only
  assert_eq "$(cmd_inbox read --for root --workspace beta --all)" "" || { _sl_down; return 1; }
  _sl_free; _sl; _sl
  mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_contains "$mail" "cleared: the suite lock is free again" || { _sl_down; return 1; }
  # one word for one change, however many ticks see it free
  assert_eq "$(printf '%s\n' "$mail" | grep -c 'cleared: ' || true)" "1" || { _sl_down; return 1; }
  assert_eq "$(cmd_inbox open --fp suite-lock --from steward --for root --workspace alpha | tail -n1)" "" || { _sl_down; return 1; }
  _sl_down
}

# A suite running four minutes is a suite, however old the lock file's own
# contents and mtime are.
test_steward_says_nothing_about_a_suite_lock_held_for_a_normal_run() {
  _sl_box || { _sl_down; return 1; }
  _sl_hold
  printf '4194303 06:45 /w/old-checkout\n' > "$CEL_SUITE_LOCK"
  touch -d '18 hours ago' "$CEL_SUITE_LOCK"
  _sl_proc "$holder" $((4 * 60)) "$SP_FX/elsewhere" bash tests/run.sh
  _sl_lists "$holder"
  _sl
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all)" "" || { _sl_down; return 1; }
  _sl_down
}

# WHO, WHERE, DOING WHAT - AND TOLD TO THEM. The runner's holder record names
# the agent, its worktree and what it runs; that agent's own mailbox hears it,
# and root of the box's first workspace once. The clear goes to the same two.
# The runner takes the lock with a `flock` child that exits at once, so
# /proc/locks lists that dead pid: the runner is found by its descriptor.
test_steward_names_the_suite_lock_holder_and_tells_it_and_root_once() {
  _sl_box || { _sl_down; return 1; }
  _sl_hold
  _sl_proc "$holder" $((32 * 60)) /w/beta-checkout bash tests/run.sh gc.test.sh steward.test.sh
  _sl_lists 4194302
  _sl_record "$holder" "$(_sl_start_of "$holder")"
  _sl; _sl; _sl
  local own root_a
  own="$(cmd_inbox read --for beta-orch --workspace beta --all)"
  root_a="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$own" | grep -c 'suite lock held' || true)" "1" || { _sl_down; return 1; }
  assert_contains "$own" "beta-orch (pid $holder)" || { _sl_down; return 1; }
  assert_contains "$own" "/w/beta-checkout" || { _sl_down; return 1; }
  assert_contains "$own" "gc.test.sh steward.test.sh" || { _sl_down; return 1; }
  # the record's own word for when it took the lock: it queued first
  assert_contains "$own" "31m" || { _sl_down; return 1; }
  assert_eq "$(printf '%s\n' "$root_a" | grep -c 'suite lock held' || true)" "1" || { _sl_down; return 1; }
  assert_eq "$(cmd_inbox read --for root --workspace beta --all)" "" || { _sl_down; return 1; }
  _sl_free; _sl; _sl
  own="$(cmd_inbox read --for beta-orch --workspace beta --all)"
  root_a="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$own" | grep -c 'cleared: the suite lock is free again' || true)" "1" || { _sl_down; return 1; }
  assert_eq "$(printf '%s\n' "$root_a" | grep -c 'cleared: the suite lock is free again' || true)" "1" || { _sl_down; return 1; }
  assert_eq "$(cmd_inbox open --fp suite-lock --from steward --for beta-orch --workspace beta | tail -n1)" "" || { _sl_down; return 1; }
  _sl_down
}

# A RECORD FOR A DIFFERENT PROCESS NAMES NOBODY: a killed run's record whose
# pid the kernel reused for the holder disagrees on start time; the alert
# falls back to the process itself, and the record is dropped.
test_steward_ignores_a_suite_lock_holder_record_for_a_reused_pid() {
  _sl_box || { _sl_down; return 1; }
  _sl_hold
  _sl_proc "$holder" $((31 * 60)) "$SP_FX/elsewhere" sleep 30
  _sl_lists "$holder"
  _sl_record "$holder" 1
  _sl
  local root_a; root_a="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_contains "$root_a" "by pid $holder (sleep 30)" || { _sl_down; return 1; }
  case "$root_a" in *beta-orch*) echo "a stale record named an agent"; _sl_down; return 1;; esac
  assert_eq "$(cmd_inbox read --for beta-orch --workspace beta --all)" "" || { _sl_down; return 1; }
  [ ! -e "$CEL_SUITE_LOCK.holder" ] || { echo "a record for a gone run was kept"; _sl_down; return 1; }
  _sl_down
}

# THE FILE IS NOT THE HOLDER (2026-11-19): the alert names the live holder,
# dated from its start; the dead pid's record is dropped and a waiter in
# /proc/locks is not taken for the holder.
test_steward_names_the_live_suite_lock_holder_not_the_stale_pid_in_the_file() {
  _sl_box || { _sl_down; return 1; }
  _sl_hold
  printf '4194303 06:45 /w/old-checkout\n' > "$CEL_SUITE_LOCK"
  touch -d '18 hours ago' "$CEL_SUITE_LOCK"
  _sl_record 4194303 777
  _sl_proc "$holder" $((40 * 60)) "$SP_FX/elsewhere" flock "$CEL_SUITE_LOCK" bun test
  _sl_lists 4194301 '->'
  _sl_lists "$holder"
  _sl
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_contains "$mail" "by pid $holder (flock $CEL_SUITE_LOCK bun test) in $SP_FX/elsewhere" || { _sl_down; return 1; }
  assert_contains "$mail" "held 40m" || { _sl_down; return 1; }
  case "$mail" in *4194303*|*4194301*|*old-checkout*|*beta-orch*) echo "named a holder that is not holding: $mail"; _sl_down; return 1;; esac
  [ ! -e "$CEL_SUITE_LOCK.holder" ] || { echo "a record for a gone run was kept"; _sl_down; return 1; }
  _sl_down
}

# ONLY A FLOCK BLOCKS `flock -n`: a POSIX lock on the inode, listed first and
# older, is still not the holder.
test_steward_ignores_a_posix_lock_on_the_suite_lock_inode() {
  _sl_box || { _sl_down; return 1; }
  _sl_hold
  SL_TYPE=POSIX _sl_proc 4194300 $((90 * 60)) "$SP_FX/elsewhere" python3 fcntl-locker
  SL_TYPE=POSIX _sl_lists 4194300
  _sl_proc "$holder" $((35 * 60)) "$SP_FX/elsewhere" flock "$CEL_SUITE_LOCK" bun test
  _sl_lists "$holder"
  _sl
  local mail; mail="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_contains "$mail" "held 35m by pid $holder (flock" || { _sl_down; return 1; }
  case "$mail" in *4194300*|*fcntl-locker*) echo "a POSIX lock was taken for the holder: $mail"; _sl_down; return 1;; esac
  _sl_down
}

# THE FILE IS ITS INODE AND ITS PATH, NOT stat's st_dev: with the kernel's
# own device in the lines, the holder is found all the same.
test_steward_finds_the_suite_lock_holder_when_st_dev_differs_from_the_kernels() {
  _sl_box || { _sl_down; return 1; }
  _sl_hold
  local key="fd:07:$(stat -c %i "$CEL_SUITE_LOCK")"
  SL_KEY="$key" _sl_proc "$holder" $((33 * 60)) "$SP_FX/elsewhere" flock "$CEL_SUITE_LOCK" bun test
  SL_KEY="$key" _sl_lists "$holder"
  _sl
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "held 33m by pid $holder (flock" || { _sl_down; return 1; }
  _sl_down
}

# A HOLDER THAT IS NOT A SUITE STILL HAS AN OWNER: the agent whose directory
# it runs in (_serve_dir_owner), told alongside root.
test_steward_tells_the_owner_of_a_foreign_suite_lock_holders_directory() {
  _sl_box || { _sl_down; return 1; }
  mkdir -p "$SP_FX/beta/repos/gadget"
  assert_eq "$(_serve_dir_owner "$SP_FX/beta/repos/gadget")" "beta gadget-orch" || { _sl_down; return 1; }
  _sl_hold
  _sl_proc "$holder" $((35 * 60)) "$SP_FX/beta/repos/gadget" flock "$CEL_SUITE_LOCK" bun test
  _sl_lists "$holder"
  _sl; _sl
  local own root_a
  own="$(cmd_inbox read --for gadget-orch --workspace beta --all)"
  root_a="$(cmd_inbox read --for root --workspace alpha --all)"
  assert_eq "$(printf '%s\n' "$own" | grep -c 'suite lock held' || true)" "1" || { _sl_down; return 1; }
  assert_contains "$own" "by pid $holder (flock $CEL_SUITE_LOCK bun test) in $SP_FX/beta/repos/gadget" || { _sl_down; return 1; }
  assert_contains "$own" "no tests/run.sh holder record" || { _sl_down; return 1; }
  assert_eq "$(printf '%s\n' "$root_a" | grep -c 'suite lock held' || true)" "1" || { _sl_down; return 1; }
  assert_eq "$(cmd_inbox read --for root --workspace beta --all)" "" || { _sl_down; return 1; }
  _sl_free; _sl
  assert_contains "$(cmd_inbox read --for gadget-orch --workspace beta --all)" "cleared: the suite lock is free again" || { _sl_down; return 1; }
  assert_eq "$(cmd_inbox open --fp suite-lock --from steward --for gadget-orch --workspace beta | tail -n1)" "" || { _sl_down; return 1; }
  _sl_down
}

# NOBODY HOLDING IT IS NOTHING TO SAY, whatever the file still says.
test_steward_says_nothing_when_nobody_holds_the_suite_lock() {
  _sl_box || { _sl_down; return 1; }
  printf '4194303 06:45 /w/old-checkout\n' > "$CEL_SUITE_LOCK"
  touch -d '18 hours ago' "$CEL_SUITE_LOCK"
  _sl_record 4194303 777
  _sl
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all)" "" || { _sl_down; return 1; }
  assert_eq "$(cmd_inbox read --for beta-orch --workspace beta --all)" "" || { _sl_down; return 1; }
  [ ! -e "$CEL_STEWARD_STATE.suite-lock" ] || { echo "a free lock left an alert marker"; _sl_down; return 1; }
  [ ! -e "$CEL_SUITE_LOCK.holder" ] || { echo "a record for a gone run was kept"; _sl_down; return 1; }
  _sl_down
}

# A HOLDER THAT STARTED BEFORE THE LOCK WAS FREE did not hold it then: dated
# from when the steward first saw it holding, not from its start.
test_steward_dates_a_suite_lock_hold_from_first_sight_when_the_holder_queued() {
  _sl_box || { _sl_down; return 1; }
  : > "$CEL_SUITE_LOCK"
  _sl                                  # a tick that saw the lock free
  _sl_hold
  _sl_proc "$holder" $((120 * 60)) "$SP_FX/elsewhere" flock "$CEL_SUITE_LOCK" bun test
  _sl_lists "$holder"
  _sl
  assert_eq "$(cmd_inbox read --for root --workspace alpha --all)" "" || { _sl_down; return 1; }
  # with no earlier look, its start is the best word there is
  rm -f "$CEL_STEWARD_STATE.suite-holder"
  _sl
  assert_contains "$(cmd_inbox read --for root --workspace alpha --all)" "held 120m by pid $holder" || { _sl_down; return 1; }
  _sl_down
}

# AN OLDER STEWARD told root in every workspace and left an empty marker: a
# raise while it is still held must not forget those recipients.
test_steward_clears_every_workspace_an_older_steward_told_about_the_suite_lock() {
  _sl_box || { _sl_down; return 1; }
  _sl_hold
  _sl_proc "$holder" $((31 * 60)) "$SP_FX/elsewhere" sleep 30
  _sl_lists "$holder"
  local ws
  for ws in alpha beta; do
    cmd_inbox send root "steward: suite lock held 31m by pid 1 (worktree x)" --from steward --workspace "$ws" --kind status --fp suite-lock >/dev/null 2>&1
  done
  : > "$CEL_STEWARD_STATE.suite-lock"
  _sl
  _sl_free; _sl
  for ws in alpha beta; do
    assert_eq "$(cmd_inbox open --fp suite-lock --from steward --for root --workspace "$ws" | tail -n1)" "" || { _sl_down; return 1; }
    assert_contains "$(cmd_inbox read --for root --workspace "$ws" --all)" "cleared: the suite lock is free again" || { _sl_down; return 1; }
  done
  _sl_down
}

# Both sides from the same saved box; the holder record (beside the lock,
# outside the box) is put back before each.
_sl_case() { # <name>
  sp_restore; _sl_put; sp_old "$T/old.r/$1" suite_lock
  sp_restore; _sl_put; sp_new "$T/new.r/$1" suite_lock
}
_sl_put() { if [ -f "$SP_FX/holder.saved" ]; then cp "$SP_FX/holder.saved" "$CEL_SUITE_LOCK.holder"; else rm -f "$CEL_SUITE_LOCK.holder"; fi; }
_sl_keep() { if [ -f "$CEL_SUITE_LOCK.holder" ]; then cp "$CEL_SUITE_LOCK.holder" "$SP_FX/holder.saved"; else rm -f "$SP_FX/holder.saved"; fi; }

test_suite_lock_rust_matches_the_bash() {
  _sl_box || { _sl_down; return 1; }
  # free, with a dead run's record
  : > "$CEL_SUITE_LOCK"; _sl_record 4194303 777; _sl_keep
  sp_save; _sl_case free
  # held by a process with no record: named by its pid, told to its directory's owner too
  _sl_hold
  mkdir -p "$SP_FX/beta/repos/gadget"
  # (ages half a minute past the minute, so the two sides' clocks name the same one)
  _sl_proc "$holder" $((35 * 60 + 30)) "$SP_FX/beta/repos/gadget" flock "$CEL_SUITE_LOCK" bun test
  _sl_lists 4194301 '->'; _sl_lists "$holder"
  rm -f "$CEL_SUITE_LOCK.holder" "$CEL_STEWARD_STATE.suite-holder"; _sl_keep
  sp_save; _sl_case foreign
  # held by a run with its record, seen once already
  sp_restore; _sl_record "$holder" "$(_sl_start_of "$holder")" 1890; _sl_keep; _sl_put; _sl
  sp_save; _sl_case recorded
  # an older steward's empty marker, while still held
  sp_restore; : > "$CEL_STEWARD_STATE.suite-lock"; CEL_STEWARD_WINDOW=0
  export CEL_STEWARD_WINDOW
  sp_save; _sl_case marker
  unset CEL_STEWARD_WINDOW
  # freed: the recipients are told
  sp_restore; _sl_put; _sl; _sl_free; _sl_keep
  sp_save; _sl_case cleared
  local c
  for c in free foreign recorded marker cleared; do sp_same "$c" || { _sl_down; return 1; }; done
  assert_contains "$(sp_got foreign mail)" "no tests/run.sh holder record" || { _sl_down; return 1; }
  assert_contains "$(sp_got foreign mail)" '"to":"gadget-orch"' || { _sl_down; return 1; }
  assert_contains "$(sp_got cleared mail)" "cleared: the suite lock is free again" || { _sl_down; return 1; }
  _sl_down
}

# --- idle build-tool daemons ---------------------------------------------------------
# A /proc fixture: uptime, and per pid stat (state, ppid, utime, stime,
# starttime), cmdline, status (VmRSS), cwd and environ. Nothing is signalled:
# kill shims on PATH record any attempt.
_bd_box() {
  sp_setup || return 1
  local X="$SP_FX"
  export CEL_SERVE_PROC_ROOT="$X/proc" CEL_SERVE_STATE="$X/serve"
  mkdir -p "$X/proc" "$X/serve" "$X/gradle/daemon/8.10" "$X/alpha/repos/widget/app" "$X/alpha/products/bundle" "$X/beta/notes" \
    "$X/alpha/.cel/solo/bundle" "$X/elsewhere" "$X/beta"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$X" "$X" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}, {name: slots, lane: builder}]\nproducts:\n  - {name: bundle, repos: [widget, slots]}\n' \
    > "$X/alpha/workspace.yaml"
  printf 'name: beta\n' > "$X/beta/workspace.yaml"
  # the lane-owned repo is a checkout elsewhere, symlinked into repos/, with a
  # review checkout beside it
  git init -q "$X/elsewhere/slots" && git -C "$X/elsewhere/slots" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  ln -s "$X/elsewhere/slots" "$X/alpha/repos/slots"
  git -C "$X/alpha/repos/slots" worktree add -q -b review-x "$X/elsewhere/slots-worktrees/review" 2>/dev/null
  mkdir -p "$X/elsewhere/slots/web" "$X/elsewhere/slots-worktrees/review/web"
  printf '#!/usr/bin/env bash\necho "$@" >> "%s/signalled"\n' "$T" > "$T/bin/kill"
  cp "$T/bin/kill" "$T/bin/pkill"; chmod +x "$T/bin/kill" "$T/bin/pkill"
  _bd_uptime 10000
}
_bd_down() { # asserts nothing was signalled, then tears down
  chmod -R u+w "$SP_FX" 2>/dev/null
  [ ! -e "$T/signalled" ] || { echo "a process was signalled: $(cat "$T/signalled")"; sp_teardown; return 1; }
  sp_teardown
}
_bd_uptime() { printf '%s.00 1.00\n' "$1" > "$SP_FX/proc/uptime"; }
_bd_proc() { # <pid> <ppid> <cputicks> <start-s> <cwd> <state> <argv...>
  local pid="$1" ppid="$2" cpu="$3" start="$4" cwd="$5" st="$6" d; shift 6; d="$SP_FX/proc/$pid"
  mkdir -p "$d"
  printf '%s (%s) %s %s 1 1 0 -1 0 0 0 0 0 %s 0 0 0 20 0 40 0 %s 0 0\n' "$pid" "${BD_COMM:-java}" "$st" "$ppid" "$cpu" "$((start * $(getconf CLK_TCK)))" > "$d/stat"
  printf '%s\0' "$@" > "$d/cmdline"
  printf 'Name:\tjava\nPPid:\t%s\nVmRSS:\t  819200 kB\n' "$ppid" > "$d/status"
  [ -e "$d/environ" ] || : > "$d/environ"
  rm -f "$d/cwd"; ln -s "$cwd" "$d/cwd"
}
_bd_env() { printf '%s\0' "$2" "PATH=/usr/bin" > "$SP_FX/proc/$1/environ"; }
_bd_gradle() { # <pid> <ppid> <cputicks> [start-s]
  _bd_proc "$1" "$2" "$3" "${4:-100}" "$SP_FX/gradle/daemon/8.10" S /usr/bin/java -Xmx2g -cp /g/gradle-launcher.jar \
    org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.10
}
_bd_kotlin() { # <pid> <ppid> <cputicks> [start-s] [cwd]
  _bd_proc "$1" "$2" "$3" "${4:-100}" "${5:-$SP_FX/alpha/repos/widget/app}" S /usr/bin/java -cp /k/kotlin-daemon.jar \
    org.jetbrains.kotlin.daemon.KotlinCompileDaemon --daemon-runFilesPath /tmp/k
}
_bd_tick() { _step build_daemons >/dev/null 2>&1; }
_bd_n() { _sent | grep -c . || true; }

test_steward_idle_gradle_daemon_is_reported_once_to_its_cel_inbox_me_ancestor() {
  _bd_box || { _bd_down; return 1; }
  # an agent shell (carries CEL_INBOX_ME) ran ./gradlew in the repo; the
  # daemon still runs under it
  _bd_proc 500 1 0 50 "$SP_FX/alpha/repos/widget" S bash
  _bd_env 500 CEL_INBOX_ME=bundle-orch
  _bd_proc 510 500 0 90 "$SP_FX/alpha/repos/widget" S /bin/sh ./gradlew build
  _bd_gradle 4242 510 5000
  _bd_tick
  # one sample is no CPU history: nothing yet
  assert_eq "$(_bd_n)" 0 || { _sent; _bd_down; return 1; }
  _bd_uptime 10300; _bd_gradle 4242 510 5050
  _bd_tick
  assert_eq "$(_bd_n)" 1 || { _sent; _bd_down; return 1; }
  local line; line="$(_sent)"
  assert_contains "$line" "bundle-orch alpha" || { _bd_down; return 1; }
  assert_contains "$line" "idle Gradle daemon pid 4242, 800 MB, idle 5 min, cwd $SP_FX/gradle/daemon/8.10: stop it with ./gradlew --stop in $SP_FX/alpha/repos/widget or kill 4242" || { _bd_down; return 1; }
  # idle on: said once; busy (CPU) then idle again: still not again
  _bd_uptime 10600; _bd_gradle 4242 510 5060; _bd_tick
  _bd_uptime 10900; _bd_gradle 4242 510 9000; _bd_tick
  _bd_uptime 11200; _bd_gradle 4242 510 9001; _bd_tick
  assert_eq "$(_bd_n)" 1 || { _sent; _bd_down; return 1; }
  _bd_down
}

test_steward_busy_build_daemon_is_not_reported() {
  _bd_box || { _bd_down; return 1; }
  _bd_kotlin 4300 1 1000
  _bd_env 4300 CEL_INBOX_ME=bundle-orch
  _bd_gradle 4301 1 1000
  _bd_env 4301 CEL_INBOX_ME=bundle-orch
  _bd_proc 4302 4301 10 5000 /tmp S /usr/bin/java -cp /g/w.jar worker.org.gradle.process.internal.worker.GradleWorkerMain 'Gradle Worker 1'
  _bd_tick
  # 4300 burns CPU; 4301 has a live worker child; neither is idle
  _bd_uptime 10300; _bd_kotlin 4300 1 9000; _bd_gradle 4301 1 1000
  _bd_tick
  assert_eq "$(_bd_n)" 0 || { _sent; _bd_down; return 1; }
  # the worker is a zombie: no longer a live child, so 4301 is idle; a
  # GradleWorkerMain itself is never reported
  _bd_proc 4302 4301 10 5000 /tmp Z /usr/bin/java -cp /g/w.jar worker.org.gradle.process.internal.worker.GradleWorkerMain
  _bd_uptime 10600; _bd_kotlin 4300 1 9001; _bd_gradle 4301 1 1000
  _bd_tick
  assert_eq "$(_bd_n)" 2 || { _sent; _bd_down; return 1; }
  assert_contains "$(_sent)" "idle Gradle daemon pid 4301" || { _bd_down; return 1; }
  assert_contains "$(_sent)" "stop it with ./gradlew --stop in its project or kill 4301" || { _bd_down; return 1; }
  assert_contains "$(_sent)" "idle Kotlin daemon pid 4300" || { _bd_down; return 1; }
  case "$(_sent)" in *"pid 4302"*) echo "a worker was reported"; _bd_down; return 1 ;; esac
  _bd_down
}

test_steward_build_daemon_under_the_idle_minimum_is_not_reported() {
  _bd_box || { _bd_down; return 1; }
  # started at 9000s, now 10000s: 16 min old
  _bd_kotlin 4400 1 100 9000
  _bd_env 4400 CEL_INBOX_ME=bundle-orch
  _bd_tick
  _bd_uptime 10300; _bd_tick
  assert_eq "$(_bd_n)" 0 || { _sent; _bd_down; return 1; }
  # the minimum is configurable
  _bd_uptime 10600; CEL_BUILD_DAEMON_IDLE_MIN=10 _bd_tick
  assert_eq "$(_bd_n)" 1 || { _sent; _bd_down; return 1; }
  _bd_down
}

test_steward_build_daemon_reused_pid_with_a_new_start_is_a_new_daemon() {
  _bd_box || { _bd_down; return 1; }
  _bd_kotlin 4500 1 100 100
  _bd_env 4500 CEL_INBOX_ME=bundle-orch
  _bd_tick; _bd_uptime 10300; _bd_tick
  assert_eq "$(_bd_n)" 1 || { _sent; _bd_down; return 1; }
  # the daemon died and its pid came back as another daemon: no history yet,
  # then reported afresh
  _bd_kotlin 4500 1 50 200
  _bd_uptime 10600; _bd_tick
  assert_eq "$(_bd_n)" 1 || { _sent; _bd_down; return 1; }
  _bd_uptime 10900; _bd_tick
  assert_eq "$(_bd_n)" 2 || { _sent; _bd_down; return 1; }
  # state holds only live daemons: the old start is pruned, and a dead pid too
  assert_eq "$(awk '{print $1}' "$CEL_STEWARD_STATE.build-daemons")" "4500:$((200 * $(getconf CLK_TCK)))" || { _bd_down; return 1; }
  rm -rf "$SP_FX/proc/4500"; _bd_uptime 11200; _bd_tick
  assert_eq "$(grep -c . "$CEL_STEWARD_STATE.build-daemons" || true)" 0 || { _bd_down; return 1; }
  _bd_down
}

# No CEL_INBOX_ME anywhere: the daemon's directory decides, through the
# resolver the unledgered-server report uses - a checkout of a lane's repo is
# the lane's; a Gradle daemon's own dir, outside every workspace, is root's.
test_steward_build_daemon_without_cel_inbox_me_is_routed_by_its_cwd() {
  _bd_box || { _bd_down; return 1; }
  _bd_kotlin 4600 1 100 100 "$SP_FX/elsewhere/slots/web"
  _bd_gradle 4601 1 100 100
  _bd_tick; _bd_uptime 10300; _bd_tick
  assert_eq "$(_sent_to bundle-builder)" 1 || { _sent; _bd_down; return 1; }
  assert_contains "$(_sent | grep '^bundle-builder ')" "bundle-builder alpha" || { _bd_down; return 1; }
  assert_contains "$(_sent | grep '^bundle-builder ')" "idle Kotlin daemon pid 4600, 800 MB, idle 5 min, cwd $SP_FX/elsewhere/slots/web: stop it with kill 4600" || { _bd_down; return 1; }
  assert_eq "$(_sent_to root)" 1 || { _sent; _bd_down; return 1; }
  assert_contains "$(_sent | grep '^root ')" "root alpha" || { _bd_down; return 1; }
  assert_contains "$(_sent | grep '^root ')" "idle Gradle daemon pid 4601" || { _bd_down; return 1; }
  _bd_down
}

# The daemon note reads the repos and their common dirs once per tick,
# however many daemons it routes.
test_steward_build_daemon_owners_read_repo_common_dirs_once_per_tick() {
  _bd_box || { _bd_down; return 1; }
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/git.log"\nexec %s "$@"\n' "$T" "$(command -v git)" > "$T/bin/git"; chmod +x "$T/bin/git"
  _bd_kotlin 4900 1 100 100 "$SP_FX/elsewhere/slots/web"
  _bd_kotlin 4901 1 100 150 "$SP_FX/elsewhere/slots-worktrees/review/web"
  _bd_tick; _bd_uptime 10300; : > "$T/git.log"; _bd_tick
  assert_eq "$(_sent_to bundle-builder)" 2 || { _sent; _bd_down; return 1; }
  assert_eq "$(grep -c "$SP_FX/alpha/repos/slots " "$T/git.log")" 1 || { cat "$T/git.log"; _bd_down; return 1; }
  _bd_down
}

# A send that fails everywhere (root too) is not a report: offered again.
test_steward_idle_build_daemon_undelivered_is_retried() {
  _bd_box || { _bd_down; return 1; }
  _bd_kotlin 4700 1 100
  _bd_env 4700 CEL_INBOX_ME=bundle-orch
  _bd_tick
  _refuse alpha; _bd_uptime 10300
  local out; out="$(_step build_daemons 2>/dev/null)"
  assert_contains "$out" "idle Kotlin daemon pid 4700: note not delivered to bundle-orch (alpha) or root - retried next tick" || { _bd_down; return 1; }
  _accept alpha; _bd_uptime 10600; _bd_tick
  _bd_uptime 10900; _bd_tick
  assert_eq "$(_sent_to bundle-orch)" 1 || { _sent; _bd_down; return 1; }
  assert_contains "$(_sent | grep '^bundle-orch ')" "idle 10 min" || { _sent; _bd_down; return 1; }
  _bd_down
}

# Two idle daemons, one owner: two inbox items, never folded into one.
test_steward_two_idle_build_daemons_to_one_owner_are_two_items() {
  _bd_box || { _bd_down; return 1; }
  _bd_kotlin 4800 1 100 100
  _bd_kotlin 4801 1 100 150
  _bd_env 4800 CEL_INBOX_ME=bundle-orch; _bd_env 4801 CEL_INBOX_ME=bundle-orch
  _bd_tick; _bd_uptime 10300; _bd_tick
  local clk; clk="$(getconf CLK_TCK)"
  assert_eq "$(jq -r 'select(.from == "steward") | "\(.to) \(.fp)"' "$CEL_INBOX_DIR/alpha.jsonl" | sort -u | tr '\n' ' ')" \
    "bundle-orch idle-build-daemon-4800-$((100 * clk)) bundle-orch idle-build-daemon-4801-$((150 * clk)) " || { _sent; _bd_down; return 1; }
  assert_eq "$(_sent_to bundle-orch)" 2 || { _sent; _bd_down; return 1; }
  assert_contains "$(_sent)" "kill 4800 (check it is still a GradleDaemon / KotlinCompileDaemon first)" || { _bd_down; return 1; }
  _bd_down
}

# A Gradle daemon whose only live child is the Kotlin daemon is idle; a
# process whose stat comm is not java is never read as a daemon.
test_steward_gradle_daemon_with_a_kotlin_daemon_child_is_idle() {
  _bd_box || { _bd_down; return 1; }
  _bd_gradle 4900 1 100
  _bd_env 4900 CEL_INBOX_ME=bundle-orch
  _bd_kotlin 4901 4900 100
  BD_COMM=bash _bd_kotlin 4902 1 100
  _bd_env 4902 CEL_INBOX_ME=bundle-orch
  _bd_tick; _bd_uptime 10300; _bd_tick
  assert_contains "$(_sent)" "idle Gradle daemon pid 4900" || { _sent; _bd_down; return 1; }
  assert_contains "$(_sent)" "idle Kotlin daemon pid 4901" || { _sent; _bd_down; return 1; }
  case "$(_sent)" in *"pid 4902"*) echo "a non-java comm was read as a daemon"; _bd_down; return 1 ;; esac
  _bd_down
}

# An owner whose mailbox refuses: root is told once, and never again.
test_steward_idle_build_daemon_for_a_refusing_mailbox_goes_to_root_once() {
  _bd_box || { _bd_down; return 1; }
  _bd_kotlin 5000 1 100 100 "$SP_FX/beta/notes"
  _bd_env 5000 CEL_INBOX_ME=ghost-orch
  _refuse beta
  _bd_tick
  _bd_uptime 10300; _bd_tick
  _bd_uptime 10600; _bd_tick
  _bd_uptime 10900; _bd_tick
  assert_eq "$(_sent_to ghost-orch)" 0 || { _sent; _bd_down; return 1; }
  assert_eq "$(_sent_to root)" 1 || { _sent; _bd_down; return 1; }
  assert_contains "$(_sent | grep '^root ')" "root alpha" || { _bd_down; return 1; }
  assert_contains "$(_sent | grep '^root ')" "Not delivered to ghost-orch, so sent to root." || { _bd_down; return 1; }
  _bd_down
}

test_build_daemons_rust_matches_the_bash() {
  _bd_box || { _bd_down; return 1; }
  # first sight: no CPU history, nothing said, every daemon recorded
  _bd_proc 500 1 0 50 "$SP_FX/alpha/repos/widget" S bash
  _bd_env 500 CEL_INBOX_ME=bundle-orch
  _bd_proc 510 500 0 90 "$SP_FX/alpha/repos/widget" S /bin/sh ./gradlew build
  _bd_gradle 4242 510 5000
  _bd_kotlin 4600 1 100 100 "$SP_FX/elsewhere/slots/web"
  _bd_gradle 4601 1 100 100
  _bd_kotlin 4300 1 1000; _bd_env 4300 CEL_INBOX_ME=bundle-orch
  _bd_kotlin 5000 1 100 100 "$SP_FX/beta/notes"; _bd_env 5000 CEL_INBOX_ME=ghost-orch
  sp_save; sp_case first build_daemons
  # idle: to an ancestor's mailbox, by directory, root's fallback; 4300 busy
  sp_restore; _bd_tick; _bd_uptime 10300; _bd_gradle 4242 510 5050; _bd_kotlin 4300 1 9000; _refuse beta
  sp_save; sp_case idle build_daemons
  # said already; and one that went away
  sp_restore; _bd_tick; _bd_uptime 10600; rm -rf "$SP_FX/proc/4601"
  sp_save; sp_case said build_daemons
  # nothing left: the record empties
  sp_restore; rm -rf "$SP_FX"/proc/[0-9]*; _bd_uptime 10900
  sp_save; sp_case gone build_daemons
  local c
  for c in first idle said gone; do sp_same "$c" || { _bd_down; return 1; }; done
  assert_contains "$(sp_got idle mail)" "idle Gradle daemon pid 4242" || { _bd_down; return 1; }
  assert_contains "$(sp_got idle mail)" "Not delivered to ghost-orch, so sent to root." || { _bd_down; return 1; }
  assert_contains "$(sp_got idle state)" "== state.build-daemons" || { _bd_down; return 1; }
  _bd_down
}

# --- the server steps: parity ---------------------------------------------------
# rust/crates/cel-steward/src/steps/servers.rs against the bash it replaced,
# from the same saved box. What other bash decides (a service's restart and
# log, the dash and pages commands, a preview's PR state and teardown) is a
# stub on both sides; what each side said, mailed and recorded is compared.
# A service's port here must have nothing on it: reserved (tests/lib/ports.sh).

test_services_rust_matches_the_bash() {
  sp_setup || { sp_teardown; return 1; }
  local port; port_reserve port || { sp_teardown; return 1; }
  mkdir -p "$SP_FX/alpha/.cel" "$SP_FX/services.d"
  export CEL_SERVICES_D="$SP_FX/services.d" CEL_SERVICES_STATE="$SP_FX/services-state"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  printf 'name: alpha\nservices:\n  - {name: builder, url: "http://127.0.0.1:%s", health: "/", cmd: "x", cwd: "%s/alpha", restart: auto}\n' \
    "$port" "$SP_FX" > "$SP_FX/alpha/workspace.yaml"
  printf '{"name":"broker","port":%s,"cmd":"x","cwd":"%s","health":"/"}\n' "$port" "$SP_FX" > "$CEL_SERVICES_D/broker.json"
  cat > "$SP_STUBS" <<'EOF'
svc_restart() { printf 'restart %s\n' "$2" >> "$SP_FX/restarts"; }
svc_logs() { printf 'EADDRINUSE 4322\n\n'; }
EOF
  sp_save; sp_case first services
  sp_restore; _step services >/dev/null 2>&1
  sp_save; sp_case second services
  sp_restore; _step services >/dev/null 2>&1
  sp_save; sp_case third services
  local c
  for c in first second third; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_eq "$(sp_got first mail)" "" || { sp_teardown; return 1; }
  assert_contains "$(sp_got second mail)" "service builder (alpha) is down" || { sp_teardown; return 1; }
  assert_contains "$(sp_got second mail)" "Last line of its pane: EADDRINUSE 4322" || { sp_teardown; return 1; }
  assert_contains "$(sp_got second mail)" "service broker (box) is down" || { sp_teardown; return 1; }
  sp_teardown
}

test_servers_rust_matches_the_bash() {
  sp_setup || { sp_teardown; return 1; }
  printf 'workspaces: {}\n' > "$CEL_REGISTRY"
  export CEL_PAGES_PUBLIC_ROOT="$SP_FX/pub"
  mkdir -p "$SP_FX/pub/old" "$SP_FX/pub/new" "$SP_FX/pub/plain"
  printf '{"expires":"2020-01-01T00:00:00Z"}\n' > "$SP_FX/pub/old/.share.json"
  printf '{"expires":"2999-01-01T00:00:00Z"}\n' > "$SP_FX/pub/new/.share.json"
  cat > "$SP_STUBS" <<'EOF'
cmd_dash() { [ ! -e "$SP_FX/dash-down" ]; }
cmd_pages() { [ ! -e "$SP_FX/pages-down" ]; }
dash_port() { printf 7770; }
EOF
  sp_save; sp_case up servers
  [ ! -e "$SP_FX/pub/old" ] && [ -e "$SP_FX/pub/new" ] && [ -e "$SP_FX/pub/plain" ] \
    || { echo "the share sweep took the wrong shares"; sp_teardown; return 1; }
  sp_restore; : > "$SP_FX/dash-down"; : > "$SP_FX/pages-down"
  sp_save; sp_case down servers
  local c
  for c in up down; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_contains "$(sp_got up out)" "swept 1 expired public share(s)" || { sp_teardown; return 1; }
  assert_contains "$(sp_got down out)" "dash (port 7770) is down" || { sp_teardown; return 1; }
  sp_teardown
}

# --- the server steps: what they cannot read or write -----------------------------
# A step's own failure warns and the tick goes on (b50): one bad file must not
# stop every later step on every tick. Each warning is said once per file and
# cause, again when the cause changes, and again after it was fixed and broke.
_said() { grep -cF -- "$2" <<<"$1" || true; } # <out> <text> -> how many lines say it

test_steward_unreadable_share_record_warns_once_and_the_step_goes_on() {
  sp_setup || { sp_teardown; return 1; }
  printf 'workspaces: {}\n' > "$CEL_REGISTRY"
  export CEL_PAGES_PUBLIC_ROOT="$SP_FX/pub"
  local m="$SP_FX/pub/bad/.share.json" w out rc=0
  w="public share record $m cannot be read"
  mkdir -p "$SP_FX/pub/bad" "$SP_FX/pub/old"
  printf '{"expires":' > "$m"
  printf '{"expires":"2020-01-01T00:00:00Z"}\n' > "$SP_FX/pub/old/.share.json"
  cat > "$SP_STUBS" <<'EOF'
cmd_dash() { :; }
cmd_pages() { printf '%s\n' "$*" >> "$SP_FX/pages"; }
dash_port() { printf 7770; }
EOF
  out="$(_step servers 2>/dev/null)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_said "$out" "$w")" 1 || { echo "$out"; sp_teardown; return 1; }
  # the rest of the step ran: the expired share went, both pages tiers were asked
  assert_contains "$out" "swept 1 expired public share(s)" || { sp_teardown; return 1; }
  [ -e "$SP_FX/pub/bad" ] && [ ! -e "$SP_FX/pub/old" ] || { echo "the sweep took the wrong shares"; sp_teardown; return 1; }
  assert_eq "$(grep -c -- '--ensure' "$SP_FX/pages")" 2 || { sp_teardown; return 1; }
  # the next tick, the same cause: not said again
  out="$(_step servers 2>/dev/null)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_said "$out" "$w")" 0 || { echo "said again: $out"; sp_teardown; return 1; }
  # another cause: said
  printf 'not json\n' > "$m"
  assert_eq "$(_said "$(_step servers 2>/dev/null)" "$w")" 1 || { sp_teardown; return 1; }
  # it reads again: nothing said, nothing kept; broken again: said again
  printf '{"expires":"2999-01-01T00:00:00Z"}\n' > "$m"
  assert_eq "$(_said "$(_step servers 2>/dev/null)" "$w")" 0 || { sp_teardown; return 1; }
  ! grep -q '^warned-share:' "$CEL_STEWARD_STATE" || { echo "the warning outlived its cause"; sp_teardown; return 1; }
  printf 'not json\n' > "$m"
  assert_eq "$(_said "$(_step servers 2>/dev/null)" "$w")" 1 || { sp_teardown; return 1; }
  sp_teardown
}

test_steward_unwritable_services_state_warns_once_and_the_step_goes_on() {
  sp_setup || { sp_teardown; return 1; }
  local port out rc=0 w
  port_reserve port || { sp_teardown; return 1; }
  mkdir -p "$SP_FX/alpha/.cel" "$SP_FX/services.d"
  export CEL_SERVICES_D="$SP_FX/services.d" CEL_SERVICES_STATE="$SP_FX/services-state"
  # a directory where the down counts go: no write to it can succeed
  export CEL_STEWARD_SVC_STATE="$SP_FX/svc-counts"
  mkdir "$CEL_STEWARD_SVC_STATE"
  w="could not record the services' down counts in $CEL_STEWARD_SVC_STATE (Is a directory"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  printf 'name: alpha\nservices:\n  - {name: builder, url: "http://127.0.0.1:%s", health: "/", cmd: "x", cwd: "%s/alpha"}\n' \
    "$port" "$SP_FX" > "$SP_FX/alpha/workspace.yaml"
  printf '{"name":"broker","port":%s,"cmd":"x","cwd":"%s","health":"/"}\n' "$port" "$SP_FX" > "$CEL_SERVICES_D/broker.json"
  out="$(_step services 2>/dev/null)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_said "$out" "$w")" 1 || { echo "$out"; sp_teardown; return 1; }
  # every service was still probed: the workspace's, then the box's own
  assert_contains "$out" "alpha: builder did not answer on :$port (first miss)" || { sp_teardown; return 1; }
  assert_contains "$out" "box: broker did not answer on :$port (first miss)" || { sp_teardown; return 1; }
  # the next tick, the same cause: not said again
  out="$(_step services 2>/dev/null)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; sp_teardown; return 1; }
  assert_eq "$(_said "$out" "$w")" 0 || { echo "said again: $out"; sp_teardown; return 1; }
  # it can be written again: nothing said, nothing kept; broken again: said again
  rmdir "$CEL_STEWARD_SVC_STATE"
  assert_eq "$(_said "$(_step services 2>/dev/null)" "$w")" 0 || { sp_teardown; return 1; }
  assert_contains "$(cat "$CEL_STEWARD_SVC_STATE")" "alpha/builder 1 0" || { sp_teardown; return 1; }
  ! grep -q '^warned-services-state:' "$CEL_STEWARD_STATE" || { echo "the warning outlived its cause"; sp_teardown; return 1; }
  rm -f "$CEL_STEWARD_SVC_STATE"; mkdir "$CEL_STEWARD_SVC_STATE"
  assert_eq "$(_said "$(_step services 2>/dev/null)" "$w")" 1 || { sp_teardown; return 1; }
  sp_teardown
}

test_serve_sweep_rust_matches_the_bash() {
  sp_setup || { sp_teardown; return 1; }
  mkdir -p "$SP_FX/alpha" "$CEL_SERVE_STATE" "$SP_FX/wt"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SP_FX/systemctl.log"\nexit 0\n' > "$T/bin/systemctl-fx"
  chmod +x "$T/bin/systemctl-fx"
  export CEL_SERVE_SYSTEMCTL="$T/bin/systemctl-fx" CEL_SERVE_PROC_DATA='' CEL_SERVE_ADOPT_DATA='[]' \
    CEL_SERVE_NOW=5000 CEL_SERVE_IDLE_SECONDS=3600 CEL_SERVE_PRESSURE_IDLE_SECONDS=600 CEL_SERVE_GONE_GRACE_SECONDS=900
  local r='"owner":"worker","workspace":"alpha","port":0,"command":"bun dev"'
  printf '{"name":"ttl","unit":"cel-serve-ttl",%s,"worktree":"%s/wt","started_at":100,"ttl_seconds":60,"last_request_at":4990}\n' "$r" "$SP_FX" > "$CEL_SERVE_STATE/ttl.json"
  printf '{"name":"idle","unit":"cel-serve-idle",%s,"worktree":"%s/wt","started_at":4000,"ttl_seconds":99999,"last_request_at":1000}\n' "$r" "$SP_FX" > "$CEL_SERVE_STATE/idle.json"
  printf '{"name":"keep","unit":"cel-serve-keep",%s,"worktree":"%s/wt","started_at":4900,"ttl_seconds":99999,"last_request_at":4000}\n' "$r" "$SP_FX" > "$CEL_SERVE_STATE/keep.json"
  printf '{"name":"gone","unit":"cel-serve-gone",%s,"worktree":"/nowhere/gone","started_at":4900,"ttl_seconds":99999,"last_request_at":4990}\n' "$r" > "$CEL_SERVE_STATE/gone.json"
  printf '{"name":"pid-4194300","kind":"pid","pid":4194300,"pid_start":"1",%s,"worktree":"%s/wt","started_at":4900,"ttl_seconds":99999}\n' "$r" "$SP_FX" > "$CEL_SERVE_STATE/pid-4194300.json"
  printf 'boxguard_pressure() { [ -e "$SP_FX/pressure" ]; }\n' > "$SP_STUBS"
  sp_save; sp_case calm serve_sweep
  sp_restore; : > "$SP_FX/pressure"
  sp_save; sp_case pressure serve_sweep
  local c
  for c in calm pressure; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_contains "$(sp_got calm mail)" "registered server pid-4194300 is gone" || { sp_teardown; return 1; }
  assert_contains "$(sp_got calm state)" "== keep.json" || { sp_teardown; return 1; }
  sp_teardown
}

test_preview_sweep_rust_matches_the_bash() {
  sp_setup || { sp_teardown; return 1; }
  local p="$CEL_SERVE_STATE/previews" n
  mkdir -p "$p"
  printf 'workspaces: {}\n' > "$CEL_REGISTRY"
  _pv_rec() { # <name> <pr> [extra json]
    printf '{"name":"%s","slug":"acme/widget","pr":%s,"head":"abc"%s}\n' "$1" "$2" "${3:-}" > "$p/$1.json"
    touch -d '-20 minutes' "$p/$1.json"
  }
  _pv_srv() { printf '{"name":"%s","owner":"%s"%s}\n' "$1" "${2:-widget-orch}" "${3:-}" > "$CEL_SERVE_STATE/$1.json"; }
  _pv_rec p-merged 7; _pv_srv p-merged
  _pv_rec p-open 8; _pv_srv p-open
  _pv_rec p-reaped 9
  _pv_rec p-qa 10 ',"qa":true'; _pv_srv p-qa widget-pr-10-qa
  _pv_rec p-perm 11; _pv_srv p-perm shop-orch ',"permanent":true'
  printf '{"name":"p-starting"}\n' > "$p/p-starting.json"
  printf 'MERGED\n' > "$SP_FX/pr-7"; printf 'CLOSED\n' > "$SP_FX/pr-11"
  cat > "$SP_STUBS" <<'EOF'
_preview_pr_state() { cat "$SP_FX/pr-$3" 2>/dev/null || echo OPEN; }
_preview_gh() { cat "$SP_FX/pr-$3" 2>/dev/null || echo OPEN; }   # the kept old side asks this one
_preview_teardown() { rm -f "$CEL_SERVE_STATE/previews/$1.json" "$CEL_SERVE_STATE/$1.json"; echo "tore down $1"; }
EOF
  sp_save; sp_case nobody preview_sweep
  sp_restore; printf '{"result":{"agents":[{"name":"widget-pr-10-qa","pane_id":"w1:p1"}]}}\n' > "$SP_ROSTER"
  sp_save; sp_case qa_live preview_sweep
  for n in nobody qa_live; do sp_same "$n" || { sp_teardown; return 1; }; done
  assert_contains "$(sp_got nobody out)" "stopped preview of acme/widget#7 - the PR is MERGED" || { sp_teardown; return 1; }
  assert_contains "$(sp_got nobody out)" "its QA agent widget-pr-10-qa is gone" || { sp_teardown; return 1; }
  assert_contains "$(sp_got nobody state)" "== p-starting.json" || { sp_teardown; return 1; }
  assert_contains "$(sp_got nobody state)" "== p-perm.json" || { sp_teardown; return 1; }
  assert_contains "$(sp_got qa_live state)" "== p-qa.json" || { sp_teardown; return 1; }
  sp_teardown
}
